const std = @import("std");
const cch = @import("cch.zig");
const metric = @import("metric.zig");
const compiled = @import("../costing/compiled.zig");
const testing = std.testing;

const Edge = struct { head: u32 };

pub const Bounds = struct {
    ticks: []const compiled.Tick,

    pub fn lowerBound(self: Bounds, edge: u32) compiled.Tick {
        return self.ticks[edge];
    }
};

pub const Fixture = struct {
    n: usize,
    first_edge: []u32,
    edges: []Edge,
    ticks: []compiled.Tick,

    /// Random roads with a price per direction, some of them one-way. No path
    /// reaches 4096 ticks, below which compact weights are exact.
    pub fn init(a: std.mem.Allocator, rng: std.Random, n: usize, roads: usize) !Fixture {
        const degree = try a.alloc(u32, n);
        @memset(degree, 0);
        const pairs = try a.alloc([2]u32, roads);
        for (pairs) |*pair| {
            pair.* = .{ rng.uintLessThan(u32, @intCast(n)), rng.uintLessThan(u32, @intCast(n)) };
            for (pair) |node| degree[node] += 1;
        }
        const first_edge = try a.alloc(u32, n + 1);
        first_edge[0] = 0;
        for (degree, 0..) |count, i| first_edge[i + 1] = first_edge[i] + count;
        const edges = try a.alloc(Edge, roads * 2);
        const ticks = try a.alloc(compiled.Tick, roads * 2);
        const next = try a.dupe(u32, first_edge[0..n]);
        for (pairs) |pair| for ([_]usize{ 0, 1 }) |side| {
            const slot = next[pair[side]];
            next[pair[side]] += 1;
            edges[slot] = .{ .head = pair[1 - side] };
            ticks[slot] = if (rng.uintLessThan(u8, 8) == 0) compiled.forbidden_tick else rng.uintLessThan(compiled.Tick, 140);
        };
        return .{ .n = n, .first_edge = first_edge, .edges = edges, .ticks = ticks };
    }

    /// All-pairs distances over the same edge weights.
    pub fn distances(self: *const Fixture, a: std.mem.Allocator) ![]u64 {
        const n = self.n;
        const unset = std.math.maxInt(u32);
        const table = try a.alloc(u64, n * n);
        @memset(table, unset);
        for (0..n) |i| table[i * n + i] = 0;
        for (0..n) |tail| for (self.first_edge[tail]..self.first_edge[tail + 1]) |i| {
            if (self.ticks[i] == compiled.forbidden_tick) continue;
            const slot = &table[tail * n + self.edges[i].head];
            slot.* = @min(slot.*, self.ticks[i] -| metric.slack_ticks);
        };
        for (0..n) |via| for (0..n) |from| for (0..n) |to| {
            const slot = &table[from * n + to];
            slot.* = @min(slot.*, table[from * n + via] + table[via * n + to]);
        };
        for (table) |*value| value.* = @min(value.*, unset);
        return table;
    }
};

/// The cheapest way over arcs that first go up and then come down.
fn upDown(a: std.mem.Allocator, view: *const cch.View, weights: *const metric.Metric, from: u32, to: u32) !u32 {
    const n = view.header.node_count;
    const sides = [_][]u32{ try a.alloc(u32, n), try a.alloc(u32, n) };
    for (sides, [_]u32{ from, to }, [_][]const u32{ weights.up, weights.down }) |side, start, arcs| {
        @memset(side, metric.no_path);
        side[start] = 0;
        for (start..n) |node| {
            if (side[node] == metric.no_path) continue;
            for (view.first_up[node]..view.first_up[node + 1]) |arc| {
                const head = view.heads[arc];
                side[head] = @min(side[head], side[node] +| arcs[arc]);
            }
        }
    }
    var best: u32 = metric.no_path;
    for (sides[0], sides[1]) |forward, backward| best = @min(best, forward +| backward);
    return best;
}

test "customised distances equal the shortest paths, with any number of threads" {
    var random = std.Random.DefaultPrng.init(93);
    const rng = random.random();
    for (0..60) |_| {
        var state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer state.deinit();
        const a = state.allocator();
        const n = rng.intRangeAtMost(usize, 2, 30);
        const fixture = try Fixture.init(a, rng, n, rng.uintLessThan(usize, n * 3) + 1);
        var topology = try cch.build(testing.allocator, fixture.first_edge, fixture.edges, 0, .none);
        defer topology.deinit();
        var one = try metric.customise(testing.allocator, &topology.view, fixture.first_edge, fixture.edges, Bounds{ .ticks = fixture.ticks }, 1, .{});
        defer one.deinit(testing.allocator);
        for ([_]usize{ 2, 8 }) |threads| {
            var many = try metric.customise(testing.allocator, &topology.view, fixture.first_edge, fixture.edges, Bounds{ .ticks = fixture.ticks }, threads, .{});
            defer many.deinit(testing.allocator);
            try testing.expectEqualSlices(u32, one.up, many.up);
            try testing.expectEqualSlices(u32, one.down, many.down);
        }
        const expected = try fixture.distances(a);
        for (0..n) |from| for (0..n) |to| {
            try testing.expectEqual(expected[from * n + to], try upDown(a, &topology.view, &one, @intCast(from), @intCast(to)));
        };
    }
}

test "customisation stops at its deadline and refuses another graph" {
    const first_edge = [_]u32{ 0, 1, 2 };
    const edges = [_]Edge{ .{ .head = 1 }, .{ .head = 0 } };
    var topology = try cch.build(testing.allocator, &first_edge, &edges, 0, .none);
    defer topology.deinit();
    const bounds: Bounds = .{ .ticks = &.{ 100, std.math.maxInt(u64) - 1 } };
    try testing.expectError(error.Cancelled, metric.customise(testing.allocator, &topology.view, &first_edge, &edges, bounds, 2, .{ .deadline = .{ .at_ns = 0 } }));
    try testing.expectError(error.ContractionMismatch, metric.customise(testing.allocator, &topology.view, first_edge[0..2], &edges, bounds, 1, .{}));
    // A price that does not fit stays below the value for no path.
    var weights = try metric.customise(testing.allocator, &topology.view, &first_edge, &edges, bounds, 1, .{});
    defer weights.deinit(testing.allocator);
    try testing.expectEqual(100 - metric.slack_ticks, weights.up[0]);
    try testing.expectEqual(metric.greatest, weights.down[0]);
}

test "sums that do not fit still differ from no path" {
    try testing.expectEqual(5, metric.add(2, 3));
    for ([_]metric.Weight{ 0, 1, metric.greatest }) |cost| {
        try testing.expectEqual(metric.greatest, metric.add(metric.greatest, cost));
        try testing.expectEqual(metric.no_path, metric.add(metric.no_path, cost));
        try testing.expectEqual(metric.no_path, metric.add(cost, metric.no_path));
    }
    // Two dear edges in a row, with nothing the other way.
    const first_edge = [_]u32{ 0, 1, 2, 2 };
    const edges = [_]Edge{ .{ .head = 1 }, .{ .head = 2 } };
    var topology = try cch.build(testing.allocator, &first_edge, &edges, 0, .none);
    defer topology.deinit();
    var weights = try metric.customise(testing.allocator, &topology.view, &first_edge, &edges, Bounds{ .ticks = &.{ 1 << 40, 1 << 40 } }, 1, .{});
    defer weights.deinit(testing.allocator);
    for (weights.up, weights.down) |up, down| try testing.expect(up == metric.greatest and down == metric.no_path);
}
