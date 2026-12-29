//! Lower-bound weights for a contraction topology (basic customisation).
//!
//! Every edge gives its arc the cheapest cost of driving it in either
//! direction, in ticks. Arcs are then relaxed over their lower triangles from
//! the bottom of the elimination tree, after which an up-down path is as
//! cheap as the shortest path over the same edge weights.
//!
//! Reference: Dibbelt, Strasser and Wagner, Customizable Contraction Hierarchies.
const std = @import("std");
const cch = @import("cch.zig");
const compiled = @import("../costing/compiled.zig");
const Control = @import("../search/search.zig").Control;

/// Ticks. A search drops what has no path, so a path that only costs too much
/// to store must not look like one. It gets `greatest`, still a lower bound.
pub const Weight = u32;
pub const no_path = std.math.maxInt(Weight);
pub const greatest = no_path - 2;

pub inline fn add(a: Weight, b: Weight) Weight {
    const sum = @min(a +| b, greatest);
    return if (a == no_path or b == no_path) no_path else sum;
}

/// Label costs are f32 sums, and each addition can lose half a spacing. This
/// many ticks cover one addition for every total up to `exact_cost`.
pub const addition_ticks = 8;
pub const exact_cost: f32 = 0x1p18;
/// The search adds a turn and an edge per step.
pub const slack_ticks = 2 * addition_ticks;

/// Beyond `exact_cost` an addition can lose more than the slack. It never
/// loses more than a share of 2^-24 of the sum though, so this share covers
/// 2^18 additions, or a path of 131,072 more edges.
pub const rounding_share = 0x1p-6;

/// What a label that has cost `cost` still pays at least, if the prices ahead
/// add up to `units` without rounding. `exact` is where the slack of these
/// prices ends.
pub fn remaining(units: f64, cost: f64, exact: f64) f64 {
    const far = units - (cost + units) * rounding_share;
    return @min(units, @max(0, exact - cost, far));
}

comptime {
    // Below 2^18 an f32 has a spacing of at most 2^-6.
    std.debug.assert(addition_ticks >= 0x1p-7 * @as(comptime_float, compiled.ticks_per_cost));
}

pub const max_threads = 64;

pub const Metric = struct {
    /// Cost from an arc's tail up to its head, and back down.
    up: []Weight,
    down: []Weight,
    topology_hash: u64,

    pub fn deinit(self: *Metric, gpa: std.mem.Allocator) void {
        gpa.free(self.up);
        gpa.free(self.down);
        self.* = undefined;
    }
};

/// `bounds.lowerBound(edge index)` returns the least cost of a directed edge
/// in ticks, or `compiled.forbidden_tick`. It is called from every thread. If
/// there is a `lowerBoundNear`, that is called with a `guide.Recent` for each.
pub fn customise(gpa: std.mem.Allocator, topology: *const cch.View, first_edge: []const u32, edges: anytype, bounds: anytype, threads: usize, control: Control) !Metric {
    const nodes: usize = topology.header.node_count;
    if (first_edge.len != nodes + 1 or edges.len != topology.header.edge_count) return error.ContractionMismatch;
    try control.check();
    const up = try gpa.alloc(Weight, topology.header.arc_count);
    errdefer gpa.free(up);
    const down = try gpa.alloc(Weight, topology.header.arc_count);
    errdefer gpa.free(down);
    @memset(up, no_path);
    @memset(down, no_path);

    const Work = Job(@TypeOf(edges), @TypeOf(bounds));
    const wanted = std.math.clamp(threads, 1, max_threads);
    const levels: usize = topology.header.level_count;
    const positions = try gpa.alloc(u32, levels * wanted);
    defer gpa.free(positions);
    var job: Work = .{
        .topology = topology,
        .first_edge = first_edge,
        .edges = edges,
        .bounds = bounds,
        .up = up,
        .down = down,
        .positions = positions,
        .control = control,
    };
    var spawned: [max_threads - 1]std.Thread = undefined;
    var started: usize = 0;
    // With fewer threads than asked for the result is the same.
    while (started + 1 < wanted) : (started += 1) {
        spawned[started] = std.Thread.spawn(.{}, Work.run, .{ &job, started + 1 }) catch break;
    }
    job.team.open(@intCast(started + 1));
    job.work(0);
    for (spawned[0..started]) |thread| thread.join();
    if (job.stopped.load(.acquire)) return error.Cancelled;
    return .{ .up = up, .down = down, .topology_hash = topology.header.topology_hash };
}

/// A barrier for a fixed team, with a shared counter that starts each phase
/// at zero.
const Team = struct {
    size: std.atomic.Value(u32) = .init(0),
    waiting: std.atomic.Value(u32) = .init(0),
    phase: std.atomic.Value(u32) = .init(0),
    cursor: std.atomic.Value(usize) = .init(0),

    fn open(self: *Team, size: u32) void {
        self.size.store(size, .release);
    }

    fn join(self: *Team) usize {
        var spins: usize = 0;
        while (true) : (pause(&spins)) {
            const size = self.size.load(.acquire);
            if (size != 0) return size;
        }
    }

    fn sync(self: *Team, size: usize) void {
        const phase = self.phase.load(.acquire);
        if (self.waiting.fetchAdd(1, .acq_rel) + 1 == size) {
            self.waiting.store(0, .monotonic);
            self.cursor.store(0, .monotonic);
            self.phase.store(phase +% 1, .release);
            return;
        }
        var spins: usize = 0;
        while (self.phase.load(.acquire) == phase) pause(&spins);
    }

    fn pause(spins: *usize) void {
        spins.* += 1;
        if (spins.* < 256) std.atomic.spinLoopHint() else std.Thread.yield() catch {};
    }
};

fn Job(comptime Edges: type, comptime Bounds: type) type {
    return struct {
        const Self = @This();
        const batch = 1024;
        const Recent = if (@hasDecl(Bounds, "lowerBoundNear")) @import("guide.zig").Recent else void;

        topology: *const cch.View,
        first_edge: []const u32,
        edges: Edges,
        bounds: Bounds,
        up: []Weight,
        down: []Weight,
        /// One slot per tree level for each thread. The heads of a node are
        /// ancestors of each other, so their heights are distinct.
        positions: []u32,
        control: Control,
        team: Team = .{},
        stopped: std.atomic.Value(bool) = .init(false),

        fn run(self: *Self, index: usize) void {
            self.work(index);
        }

        fn work(self: *Self, index: usize) void {
            const size = self.team.join();
            const levels: usize = self.topology.header.level_count;
            const position = self.positions[index * levels ..][0..levels];
            const nodes: usize = self.topology.header.node_count;
            var recent: Recent = if (Recent == void) {} else .{};
            while (self.take(nodes, batch)) |range| {
                for (range[0]..range[1]) |node| self.weigh(node, &recent);
            }
            self.team.sync(size);

            const first = self.topology.first_level;
            for (first[0..levels], first[1..]) |begin, end| {
                const level = self.topology.level_nodes[begin..end];
                if (size == 1 or level.len >= size * 4) {
                    const share = std.math.clamp(level.len / (size * 8), 1, batch);
                    while (self.take(level.len, share)) |range| {
                        for (level[range[0]..range[1]]) |node| self.relax(node, 0, 1, position);
                    }
                } else if (self.alive()) {
                    // Near the root a level is a node or two with most of the
                    // triangles, so split each node's arcs instead.
                    for (level) |node| self.relax(node, index, size, position);
                }
                self.team.sync(size);
            }
        }

        fn alive(self: *Self) bool {
            self.control.check() catch self.stopped.store(true, .release);
            return !self.stopped.load(.acquire);
        }

        fn take(self: *Self, len: usize, share: usize) ?[2]usize {
            if (!self.alive()) return null;
            const begin = self.team.cursor.fetchAdd(share, .monotonic);
            return if (begin >= len) null else .{ begin, @min(begin + share, len) };
        }

        /// Only this node writes the upward weights of its own arcs and the
        /// downward weights of the arcs that lead to it.
        fn weigh(self: *Self, node: usize, recent: *Recent) void {
            for (self.first_edge[node]..self.first_edge[node + 1]) |i| {
                const arc = self.topology.edge_arcs[i];
                if (arc == cch.no_arc) continue;
                const edge: u32 = @intCast(i);
                const ticks = if (Recent == void) self.bounds.lowerBound(edge) else self.bounds.lowerBoundNear(recent, edge);
                if (ticks == compiled.forbidden_tick) continue;
                const weight: Weight = @intCast(@min(ticks -| slack_ticks, greatest));
                const slot = if (self.edges[i].head > node) &self.up[arc] else &self.down[arc];
                slot.* = @min(slot.*, weight);
            }
        }

        /// Relax part `index` of `parts` of a node's arcs over every lower
        /// neighbour, whose own arcs are final.
        fn relax(self: *Self, node: u32, index: usize, parts: usize, position: []u32) void {
            const t = self.topology;
            const first: usize = t.first_up[node];
            const count = t.first_up[node + 1] - first;
            const begin = first + count * index / parts;
            const end = first + count * (index + 1) / parts;
            if (begin == end) return;
            for (t.heads[begin..end], begin..) |head, arc| position[t.heights[head]] = @intCast(arc);
            const lowest = t.heads[begin];
            const highest = t.heads[end - 1];
            for (t.down_tails[t.first_down[node]..t.first_down[node + 1]], t.down_arcs[t.first_down[node]..t.first_down[node + 1]]) |tail, below| {
                const to_tail = self.down[below];
                const from_tail = self.up[below];
                if (to_tail == no_path and from_tail == no_path) continue;
                var side: usize = below + 1;
                const last: usize = t.first_up[tail + 1];
                if (parts != 1) side += std.sort.lowerBound(u32, t.heads[side..last], lowest, order);
                while (side < last) : (side += 1) {
                    const head = t.heads[side];
                    if (head > highest) break;
                    const arc = position[t.heights[head]];
                    self.up[arc] = @min(self.up[arc], add(to_tail, self.up[side]));
                    self.down[arc] = @min(self.down[arc], add(self.down[side], from_tail));
                }
            }
        }
    };
}

fn order(context: u32, item: u32) std.math.Order {
    return std.math.order(context, item);
}
