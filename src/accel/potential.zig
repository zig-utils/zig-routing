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
            for (topology.heads[first..end], self.descend[first..end]) |head, weight| {
                const ticks = metric_file.unpack(weight);
                if (ticks != metric.no_path) try self.improve(head, metric.add(here, ticks));
            }
        }
        return self;
    }

    fn improve(self: *Potential, node: u32, ticks: metric.Weight) !void {
        const slot = try self.swept.at(&self.pool, node);
        slot.* = @min(slot.*, store(@min(ticks, metric.greatest)));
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
            for (self.topology.heads[first..end], self.climb[first..end]) |head, weight| {
                result = @min(result, metric.add(metric_file.unpack(weight), load(self.known.get(head))));
            }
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

    /// The metric bounds label sums only up to `exact_cost`. A path beyond
    /// it still costs at least what is left up to there. Without a path the
    /// estimate is infinite, and the search does not go there.
    pub fn estimateAt(self: Estimator, node: NodeId, cost: f32) f32 {
        // Without memory for the memo, zero is still a valid estimate.
        const ticks = self.potential.get(@backingInt(node)) catch return 0;
        if (ticks == metric.no_path) return std.math.inf(f32);
        const units = @as(f64, @floatFromInt(ticks)) / compiled.ticks_per_cost * self.share;
        const bound = @min(units, @max(0, self.exact_cost - cost));
        return search.roundedDown(bound);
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
