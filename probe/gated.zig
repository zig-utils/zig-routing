//! Lazy A* potentials over the elimination tree.
//!
//! A sweep from the targets up the tree prices the way down to them from
//! every ancestor. The distance of any other node is then the least of that
//! and of its arcs up to nodes that are already known, and every head of a
//! node is one of its ancestors.
//!
//! Reference: Strasser and Zeitz, A Fast and Tight Heuristic for A* in Road Networks.
const std = @import("std");
const cch = @import("cch.zig");
const metric = @import("metric.zig");
const metric_file = @import("metric_file.zig");
const compiled = @import("../costing/compiled.zig");
const memory = @import("../infra/arena.zig");
const paged = @import("../search/paged.zig");
const search = @import("../search/search.zig");
const NodeId = @import("../graph/format.zig").NodeId;

pub const Direction = enum {
    /// Cost from a node to the nearest target, for a forward search.
    to_target,
    /// Cost from the nearest source to a node, for a reverse search.
    from_source,
};

pub const Seed = struct {
    node: u32,
    /// Cost between this node and the target itself, in ticks.
    ticks: metric.Weight = 0,
};

pub const Counters = struct {
    hits: usize = 0,
    nodes: usize = 0,
    arcs: usize = 0,
};

/// Near the root the nodes of a separator have consecutive IDs, and an arc to
/// each of them, so most arcs can be done several at a time.
const lanes = 8;
const Row = @Vector(lanes, u32);
const no_paths: Row = @splat(metric.no_path);
/// Low in the hierarchy a node has a few arcs to scattered nodes, where
/// looking for rows costs more than they save.
const few = 3 * lanes;

/// Whether the next heads follow one another in the same page. They ascend.
inline fn rowAt(heads: []const u32, i: usize) bool {
    if (heads.len - i < lanes) return false;
    const last = heads[i + lanes - 1];
    return last - heads[i] == lanes - 1 and Potential.Memo.samePage(heads[i], last);
}

/// `metric_file.unpack` for a row.
inline fn unpackRow(small: @Vector(lanes, metric_file.Small)) Row {
    const wide: Row = small;
    const one: Row = @splat(1);
    const shifts = @max(wide >> @splat(12), one) - one;
    const mantissas = wide & @as(Row, @splat(0xfff)) | @as(Row, @splat(0x1000));
    const shifted = mantissas << @as(@Vector(lanes, u5), @intCast(shifts));
    const values = @select(u32, wide < @as(Row, @splat(1 << 12)), wide, shifted);
    return @select(u32, wide == @as(Row, @splat(metric_file.no_path)), no_paths, values);
}

/// Distances for one set of targets. All memory comes from the request arena
/// and is gone when it rewinds.
pub const Potential = struct {
    const Memo = paged.EdgeStatus(u32);

    topology: *const cch.View,
    /// Weights towards the root and away from it, seen from the targets.
    climb: []const metric_file.Small,
    descend: []const metric_file.Small,
    pool: memory.PagePool(16 * 1024),
    /// Both store the distance plus one, so that zero is unknown. No path
    /// keeps the largest value, which no distance reaches.
    swept: Memo,
    known: Memo,
    stack: []u32,
    counters: Counters = .{},

    pub fn init(arena: *memory.Arena, topology: *const cch.View, weights: metric_file.View, direction: Direction, seeds: []const Seed) !Potential {
        if (weights.topology_hash != topology.header.topology_hash or weights.up.len != topology.heads.len or
            weights.down.len != topology.heads.len) return error.MetricMismatch;
        const a = arena.allocator();
        const nodes = topology.header.node_count;
        var self: Potential = .{
            .topology = topology,
            .climb = if (direction == .to_target) weights.up else weights.down,
            .descend = if (direction == .to_target) weights.down else weights.up,
            .pool = .init(arena),
            .swept = try .init(a, nodes),
            .known = try .init(a, nodes),
            .stack = try a.alloc(u32, topology.header.level_count),
        };
        // The seeds' ways to the root join sooner or later. IDs grow towards
        // the root, so in their order each node is final when its turn comes.
        var path: std.ArrayList(u32) = .empty;
        for (seeds) |seed| {
            if (seed.node >= nodes) return error.InvalidNode;
            var next: ?u32 = seed.node;
            while (next) |node| : (next = topology.parent(node)) {
                const slot = try self.swept.at(&self.pool, node);
                if (slot.* != 0) break;
                slot.* = metric.no_path;
                try path.append(a, node);
            }
        }
        for (seeds) |seed| try self.improve(seed.node, seed.ticks);
        std.mem.sortUnstable(u32, path.items, {}, std.sort.asc(u32));
        for (path.items) |node| {
            const here = load(self.swept.get(node));
            if (here == metric.no_path) continue;
            const first = topology.first_up[node];
            const end = topology.first_up[node + 1];
            self.counters.arcs += end - first;
            try self.improveAll(topology.heads[first..end], self.descend[first..end], here);
        }
        return self;
    }

    fn improve(self: *Potential, node: u32, ticks: metric.Weight) !void {
        const slot = try self.swept.at(&self.pool, node);
        slot.* = @min(slot.*, store(@min(ticks, metric.greatest)));
    }

    /// `improve` for the ends of all arcs of a node that costs `here`. All of
    /// them are on the way up from a seed, so they have a slot.
    fn improveAll(self: *Potential, heads: []const u32, weights: []const metric_file.Small, here: metric.Weight) !void {
        var i: usize = 0;
        while (i < heads.len) {
            if (rowAt(heads, i)) {
                const slots: *[lanes]u32 = @ptrCast(try self.swept.at(&self.pool, heads[i]));
                const ticks = unpackRow(weights[i..][0..lanes].*);
                const sums = @min(@as(Row, @splat(here)) +| ticks, @as(Row, @splat(metric.greatest))) + @as(Row, @splat(1));
                const before: Row = slots.*;
                slots.* = @select(u32, ticks == no_paths, before, @min(before, sums));
                i += lanes;
            } else {
                const ticks = metric_file.unpack(weights[i]);
                if (ticks != metric.no_path) try self.improve(heads[i], metric.add(here, ticks));
                i += 1;
            }
        }
    }

    /// The least cost over an arc to a node that is known.
    fn leastOver(self: *const Potential, heads: []const u32, weights: []const metric_file.Small) metric.Weight {
        var rest: metric.Weight = metric.no_path;
        if (heads.len < few) {
            for (heads, weights) |head, weight| rest = @min(rest, metric.add(metric_file.unpack(weight), load(self.known.get(head))));
            return rest;
        }
        var least = no_paths;
        var i: usize = 0;
        while (i < heads.len) {
            if (rowAt(heads, i)) {
                const slots: *const [lanes]u32 = @ptrCast(self.known.slot(heads[i]).?);
                const stored: Row = slots.*;
                const behind = @select(u32, stored == no_paths, no_paths, stored -% @as(Row, @splat(1)));
                const ticks = unpackRow(weights[i..][0..lanes].*);
                const sums = @min(ticks +| behind, @as(Row, @splat(metric.greatest)));
                least = @min(least, @select(u32, @max(ticks, behind) == no_paths, no_paths, sums));
                i += lanes;
            } else {
                rest = @min(rest, metric.add(metric_file.unpack(weights[i]), load(self.known.get(heads[i]))));
                i += 1;
            }
        }
        return @min(rest, @reduce(.Min, least));
    }

    fn read(memo: *const Memo, node: u32) ?metric.Weight {
        const stored = memo.get(node);
        return if (stored == 0) null else load(stored);
    }

    fn store(ticks: metric.Weight) u32 {
        return ticks +| 1;
    }

    fn load(stored: u32) metric.Weight {
        return if (stored == metric.no_path) metric.no_path else stored - 1;
    }

    /// The least cost in ticks, or `metric.no_path`.
    pub fn get(self: *Potential, node: u32) !metric.Weight {
        if (read(&self.known, node)) |ticks| {
            self.counters.hits += 1;
            return ticks;
        }
        // A known node has only known ancestors, so the unknown ones are the
        // lower end of this path. Price them from the top.
        var depth: usize = 0;
        var next: ?u32 = node;
        while (next) |unknown| : (next = self.topology.parent(unknown)) {
            if (self.known.get(unknown) != 0) break;
            self.stack[depth] = unknown;
            depth += 1;
        }
        var result: metric.Weight = metric.no_path;
        while (depth > 0) {
            depth -= 1;
            const at = self.stack[depth];
            const first = self.topology.first_up[at];
            const end = self.topology.first_up[at + 1];
            result = read(&self.swept, at) orelse metric.no_path;
            result = @min(result, self.leastOver(self.topology.heads[first..end], self.climb[first..end]));
            self.counters.nodes += 1;
            self.counters.arcs += end - first;
            (try self.known.at(&self.pool, at)).* = store(result);
        }
        return result;
    }

    /// The interface the search core expects of a potential.
    /// `share` scales the distances down to a bound for other prices.
    pub fn estimator(self: *Potential, share: f64) Estimator {
        std.debug.assert(share > 0);
        // Every weight leaves out what the label sums lose to rounding, but
        // scaling shrinks that slack too. Smaller sums lose less, half as
        // much for each halving, so the bound ends at a smaller sum.
        const exponent = std.math.frexp(@min(1, share)).exponent - 1;
        return .{ .potential = self, .share = share, .exact_cost = std.math.ldexp(@as(f64, metric.exact_cost), exponent) };
    }
};

pub const Estimator = struct {
    potential: *Potential,
    share: f64,
    exact_cost: f64,

    pub fn estimate(self: Estimator, node: NodeId) f32 {
        return self.estimateAt(node, 0);
    }

    /// Without a path the estimate is infinite, and the search does not go
    /// there.
    pub fn estimateAt(self: Estimator, node: NodeId, cost: f32) f32 {
        // Without memory for the memo, zero is still a valid estimate.
        const ticks = self.potential.get(@backingInt(node)) catch return 0;
        if (ticks == metric.no_path) return std.math.inf(f32);
        const units = @as(f64, @floatFromInt(ticks)) / compiled.ticks_per_cost * self.share;
        return search.roundedDown(metric.remaining(units, cost, self.exact_cost));
    }

    /// Whether the potential drops by no more than `ticks` over a step, which
    /// leads to `next` or ends the route. `floor` scales the potential.
    ///
    /// Weights are rounded down one by one when they are stored. The distance
    /// behind the step may have lost more than the one in front of it, so the
    /// drop is checked against what that distance was before. The potential
    /// stays admissible, and the search reopens a label where it has to.
    pub fn consistent(self: Estimator, from: NodeId, next: ?NodeId, ticks: f64, floor: f32) bool {
        const before = self.potential.get(@backingInt(from)) catch return true;
        const after = if (next) |node| self.potential.get(@backingInt(node)) catch return true else 0;
        // A weight that was capped can have lost any amount.
        if (after >= metric_file.greatest or before == metric.no_path) return true;
        const scale = floor * self.share;
        return @as(f64, before) * scale <= ticks + @as(f64, after) / metric_file.kept_share * scale;
    }
};

test "a row of weights unpacks like one after the other" {
    var small: u32 = 0;
    while (small < 1 << 16) : (small += lanes) {
        var row: [lanes]metric_file.Small = undefined;
        for (&row, 0..) |*weight, i| weight.* = @intCast(small + i);
        const values: [lanes]u32 = unpackRow(row);
        for (row, values) |weight, value| try std.testing.expectEqual(metric_file.unpack(weight), value);
    }
}

test "arcs in rows give what one arc after the other gives" {
    const t = std.testing;
    var arena: memory.Arena = .init(t.allocator, .{});
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(100);
    const random = prng.random();
    for (0..200) |round| {
        arena.reset();
        const a = arena.allocator();
        var self: Potential = undefined;
        self.pool = .init(&arena);
        self.swept = try .init(a, 3 * 4096);
        self.known = try .init(a, 3 * 4096);
        var heads: std.ArrayList(u32) = .empty;
        var weights: std.ArrayList(metric_file.Small) = .empty;
        // Rows of many lengths, some of them over the end of a page.
        var next: u32 = 4060 + random.uintLessThan(u32, 30);
        while (heads.items.len < 90) : (next += 1 + @as(u32, if (random.uintLessThan(u8, 12) == 0) random.uintLessThan(u32, 50) else 0)) {
            try heads.append(a, next);
            try weights.append(a, switch (random.uintLessThan(u8, 8)) {
                0 => metric_file.no_path,
                1 => metric_file.no_path - 1,
                else => random.int(metric_file.Small),
            });
            for ([_]*Potential.Memo{ &self.swept, &self.known }) |memo| (try memo.at(&self.pool, next)).* = Potential.store(switch (random.uintLessThan(u8, 6)) {
                0 => metric.no_path,
                1 => metric.greatest,
                else => random.int(u32) >> 4,
            });
        }
        var expected: metric.Weight = metric.no_path;
        for (heads.items, weights.items) |head, weight|
            expected = @min(expected, metric.add(metric_file.unpack(weight), Potential.load(self.known.get(head))));
        try t.expectEqual(expected, self.leastOver(heads.items, weights.items));

        const here: metric.Weight = if (round % 5 == 0) metric.greatest - 3 else random.int(u32) >> 3;
        var wanted: [128]u32 = undefined;
        for (heads.items, weights.items, wanted[0..heads.items.len]) |head, weight, *slot| {
            const ticks = metric_file.unpack(weight);
            slot.* = self.swept.get(head);
            if (ticks != metric.no_path) slot.* = @min(slot.*, Potential.store(metric.add(here, ticks)));
        }
        try self.improveAll(heads.items, weights.items, here);
        for (heads.items, wanted[0..heads.items.len]) |head, slot| try t.expectEqual(slot, self.swept.get(head));
    }
}
