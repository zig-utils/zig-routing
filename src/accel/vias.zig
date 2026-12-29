//! Nodes that another good route may lead over, with the best way over each.
//!
//! Every path has one node that the contraction puts above all its others.
//! That node is an ancestor of both ends in the elimination tree, so a sweep
//! up the tree from each end prices the ways over all of them. The prices are
//! the lower bounds of a metric, which leave out what a turn costs beyond the
//! cheapest one into a street.
//!
//! Reference: Abraham, Delling, Goldberg and Werneck, Alternative Routes in
//! Road Networks.
const std = @import("std");
const cch = @import("cch.zig");
const metric = @import("metric.zig");
const metric_file = @import("metric_file.zig");
const potential = @import("potential.zig");
const graph = @import("../graph/root.zig");
const compiled = @import("../costing/compiled.zig");
const memory = @import("../infra/arena.zig");
const paged = @import("../search/paged.zig");
const search = @import("../search/search.zig");
const EdgeId = graph.format.EdgeId;
const Weight = metric.Weight;
const Small = metric_file.Small;

pub const Via = struct {
    node: u32,
    /// Cost of the best way over the node, at least.
    ticks: Weight,

    fn before(_: void, a: Via, b: Via) bool {
        return if (a.ticks == b.ticks) a.node < b.node else a.ticks < b.ticks;
    }
};

/// The edges of a way over a node, in the order of travel.
pub const Way = struct {
    edges: []const EdgeId,
    /// How many of them lead to the node.
    before: usize,
    /// Which of the given ends it joins.
    from: usize,
    to: usize,
};

/// Prices of the ways up from one end, or down to it, for every ancestor.
const Sweep = struct {
    const Reached = struct {
        node: u32,
        ticks: Weight = metric.no_path,
        /// The place in the list this one was reached from, or the seed.
        from: u32 = 0,
        /// The arc between them. A seed has none.
        arc: u32 = cch.no_arc,
    };

    /// By node, so in the order from the leaves to the root.
    list: []Reached,
    /// Place of a node in the list, plus one.
    places: paged.EdgeStatus(u32),

    fn init(a: std.mem.Allocator, pool: *memory.PagePool(16 * 1024), topology: *const cch.View, weights: []const Small, seeds: []const potential.Seed, control: search.Control) !Sweep {
        const nodes = topology.header.node_count;
        var places: paged.EdgeStatus(u32) = try .init(a, nodes);
        var ids: std.ArrayList(u32) = .empty;
        for (seeds) |seed| {
            if (seed.node >= nodes) return error.InvalidNode;
            var next: ?u32 = seed.node;
            while (next) |node| : (next = topology.parent(node)) {
                const place = try places.at(pool, node);
                if (place.* != 0) break;
                place.* = 1;
                try ids.append(a, node);
            }
        }
        std.mem.sortUnstable(u32, ids.items, {}, std.sort.asc(u32));
        const list = try a.alloc(Reached, ids.items.len);
        for (ids.items, list, 1..) |node, *reached, place| {
            reached.* = .{ .node = node };
            (try places.at(pool, node)).* = @intCast(place);
        }
        for (seeds, 0..) |seed, i| {
            const reached = &list[places.get(seed.node) - 1];
            if (seed.ticks < reached.ticks) reached.* = .{ .node = seed.node, .ticks = seed.ticks, .from = @intCast(i) };
        }
        // Heads are ancestors, so a node is final when its turn comes.
        for (list, 0..) |here, i| {
            if (i % 64 == 0) try control.check();
            if (here.ticks == metric.no_path) continue;
            const first = topology.first_up[here.node];
            const end = topology.first_up[here.node + 1];
            for (topology.heads[first..end], weights[first..end], first..) |head, weight, arc| {
                const ticks = metric.add(here.ticks, metric_file.unpack(weight));
                const above = &list[places.get(head) - 1];
                if (ticks < above.ticks) above.* = .{ .node = head, .ticks = ticks, .from = @intCast(i), .arc = @intCast(arc) };
            }
        }
        return .{ .list = list, .places = places };
    }

    fn get(self: *const Sweep, node: u32) ?*const Reached {
        const place = self.places.get(node);
        return if (place == 0) null else &self.list[place - 1];
    }
};

/// An arc still to be replaced by the streets below it.
const Step = struct {
    low: u32,
    high: u32,
    arc: u32,
    up: bool,

    fn key(self: Step) u64 {
        return @as(u64, self.arc) << 1 | @intFromBool(self.up);
    }
};

/// What an arc stands for: a street, or a way over a node below both ends.
const Meaning = union(enum) {
    street: EdgeId,
    corner: struct { node: u32, first: u32, second: u32 },
    nothing,
};

/// All memory comes from the arena and is gone when it rewinds.
pub const Vias = struct {
    topology: *const cch.View,
    weights: metric_file.View,
    there: Sweep,
    back: Sweep,
    /// The cheapest first.
    list: []const Via,
    a: std.mem.Allocator,
    /// Ways over different nodes have most of their arcs in common.
    known: std.AutoHashMapUnmanaged(u64, Meaning) = .empty,

    /// Ways over a node are only kept up to `stretch` times the best one.
    pub fn init(arena: *memory.Arena, topology: *const cch.View, weights: metric_file.View, starts: []const potential.Seed, goals: []const potential.Seed, stretch: f64, control: search.Control) !Vias {
        if (weights.topology_hash != topology.header.topology_hash or weights.up.len != topology.heads.len or
            weights.down.len != topology.heads.len) return error.MetricMismatch;
        const a = arena.allocator();
        var pool: memory.PagePool(16 * 1024) = .init(arena);
        const there: Sweep = try .init(a, &pool, topology, weights.up, starts, control);
        const back: Sweep = try .init(a, &pool, topology, weights.down, goals, control);
        var list: std.ArrayList(Via) = .empty;
        var least: Weight = metric.no_path;
        for (there.list) |up| {
            const down = back.get(up.node) orelse continue;
            const ticks = metric.add(up.ticks, down.ticks);
            if (ticks >= metric.greatest) continue;
            least = @min(least, ticks);
            try list.append(a, .{ .node = up.node, .ticks = ticks });
        }
        const limit = @as(f64, @floatFromInt(least)) * stretch;
        var kept: usize = 0;
        for (list.items) |via| {
            if (@as(f64, @floatFromInt(via.ticks)) > limit) continue;
            list.items[kept] = via;
            kept += 1;
        }
        std.mem.sortUnstable(Via, list.items[0..kept], {}, Via.before);
        return .{ .topology = topology, .weights = weights, .there = there, .back = back, .list = list.items[0..kept], .a = a };
    }

    /// The streets of the best way over a node. Null if the prices of
    /// `bounds` forbid one that the metric counted on.
    pub fn way(self: *Vias, a: std.mem.Allocator, view: anytype, bounds: anytype, node: u32, control: search.Control) !?Way {
        const top = [2]*const Sweep.Reached{ self.there.get(node) orelse return null, self.back.get(node) orelse return null };
        if (top[0].ticks == metric.no_path or top[1].ticks == metric.no_path) return null;
        var edges: std.ArrayList(EdgeId) = .empty;
        var ends: [2]usize = undefined;
        var before: usize = 0;
        for ([_]*const Sweep{ &self.there, &self.back }, top, 0..) |sweep, last, side| {
            // From the node to the end. That is how the way back runs, and
            // the reverse of the way there.
            var chain: std.ArrayList(Step) = .empty;
            var at = last;
            while (at.arc != cch.no_arc) {
                const below = &sweep.list[at.from];
                try chain.append(a, .{ .low = below.node, .high = at.node, .arc = at.arc, .up = side == 0 });
                at = below;
            }
            ends[side] = at.from;
            if (side == 1) std.mem.reverse(Step, chain.items);
            if (!try self.unpack(a, view, bounds, &chain, &edges, control)) return null;
            if (side == 0) before = edges.items.len;
        }
        return .{ .edges = edges.items, .before = before, .from = ends[0], .to = ends[1] };
    }

    /// Replace the arcs on the stack, of which the last is travelled first.
    fn unpack(self: *Vias, a: std.mem.Allocator, view: anytype, bounds: anytype, stack: *std.ArrayList(Step), edges: *std.ArrayList(EdgeId), control: search.Control) !bool {
        var steps: usize = 0;
        while (stack.pop()) |step| : (steps += 1) {
            if (steps % 64 == 0) try control.check();
            const slot = try self.known.getOrPut(self.a, step.key());
            if (!slot.found_existing) {
                errdefer _ = self.known.remove(step.key());
                slot.value_ptr.* = try self.meaning(view, bounds, step);
            }
            switch (slot.value_ptr.*) {
                .street => |street| try edges.append(a, street),
                .corner => |corner| {
                    const low: Step = .{ .low = corner.node, .high = step.low, .arc = corner.first, .up = !step.up };
                    const high: Step = .{ .low = corner.node, .high = step.high, .arc = corner.second, .up = step.up };
                    // Up it goes down to the corner first, down it ends there.
                    try stack.append(a, if (step.up) high else low);
                    try stack.append(a, if (step.up) low else high);
                },
                .nothing => return false,
            }
        }
        return true;
    }

    fn meaning(self: *const Vias, view: anytype, bounds: anytype, step: Step) !Meaning {
        const t = self.topology;
        var least: Weight = metric.no_path;
        var found: Meaning = .nothing;
        const tail, const head = if (step.up) .{ step.low, step.high } else .{ step.high, step.low };
        const range = try view.outEdgeRange(@fromBackingInt(tail));
        for (range.first..range.end) |i| {
            const id: EdgeId = @fromBackingInt(@as(u32, @intCast(i)));
            if ((try view.edge(id)).head != head) continue;
            const ticks = bounds.lowerBound(@as(u32, @intCast(i)));
            if (ticks == compiled.forbidden_tick) continue;
            const weight: Weight = @intCast(@min(ticks -| metric.slack_ticks, metric.greatest));
            if (found != .nothing and weight >= least) continue;
            least = weight;
            found = .{ .street = id };
        }
        // Or the way over a node below both. Weights in the file have lost
        // their last bits, so it is the cheapest and not an equal.
        const from = t.first_down[step.low];
        const end = t.first_down[step.low + 1];
        for (t.down_tails[from..end], t.down_arcs[from..end]) |below, first| {
            const near = metric_file.unpack(if (step.up) self.weights.down[first] else self.weights.up[first]);
            if (near >= least) continue;
            const second = t.arc(below, step.high) orelse continue;
            const ticks = metric.add(near, metric_file.unpack(if (step.up) self.weights.up[second] else self.weights.down[second]));
            if (ticks >= least) continue;
            least = ticks;
            found = .{ .corner = .{ .node = below, .first = first, .second = second } };
        }
        return found;
    }
};
