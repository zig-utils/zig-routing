const std = @import("std");
const cch = @import("cch.zig");
const metric = @import("metric.zig");
const metric_file = @import("metric_file.zig");
const potential = @import("potential.zig");
const fixtures = @import("metric_test.zig");
const compiled = @import("../costing/compiled.zig");
const memory = @import("../infra/arena.zig");
const testing = std.testing;

test "lazy potentials equal the shortest distance to the nearest target" {
    var random = std.Random.DefaultPrng.init(95);
    const rng = random.random();
    var counting = memory.CountingAllocator.init(testing.allocator);
    var arena = memory.Arena.init(counting.allocator(), .{});
    defer arena.deinit();
    for (0..80) |_| {
        var state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer state.deinit();
        const a = state.allocator();
        const n = rng.intRangeAtMost(usize, 2, 30);
        const fixture = try fixtures.Fixture.init(a, rng, n, rng.uintLessThan(usize, n * 3) + 1);
        var topology = try cch.build(testing.allocator, fixture.first_edge, fixture.edges, 0, .none);
        defer topology.deinit();
        var weights = try metric.customise(testing.allocator, &topology.view, fixture.first_edge, fixture.edges, fixtures.Bounds{ .ticks = fixture.ticks }, 2, .{});
        defer weights.deinit(testing.allocator);
        var small = try metric_file.Stored.compress(testing.allocator, &weights, @splat(0), .none);
        defer small.deinit();
        const distance = try fixture.distances(a);

        const seeds = try a.alloc(potential.Seed, rng.intRangeAtMost(usize, 1, 8));
        for (seeds) |*seed| seed.* = .{ .node = rng.uintLessThan(u32, @intCast(n)), .ticks = rng.uintLessThan(u32, 3000) };
        for ([_]potential.Direction{ .to_target, .from_source }) |direction| {
            arena.reset();
            var guide = try potential.Potential.init(&arena, &topology.view, small.view, direction, seeds);
            for (0..n * 2) |_| {
                const node = rng.uintLessThan(u32, @intCast(n));
                var expected: u64 = metric.no_path;
                for (seeds) |seed| {
                    const way = if (direction == .to_target) distance[node * n + seed.node] else distance[seed.node * n + node];
                    expected = @min(expected, way + seed.ticks);
                }
                try testing.expectEqual(expected, try guide.get(node));
            }
            // Consistent on every edge, for both kinds of search.
            for (0..n) |tail| for (fixture.first_edge[tail]..fixture.first_edge[tail + 1]) |i| {
                if (fixture.ticks[i] == compiled.forbidden_tick) continue;
                const weight = fixture.ticks[i] -| metric.slack_ticks;
                const from: u64 = try guide.get(@intCast(tail));
                const to: u64 = try guide.get(fixture.edges[i].head);
                if (direction == .to_target) try testing.expect(from <= weight + to) else try testing.expect(to <= weight + from);
            };
            try testing.expect(guide.counters.nodes <= n);
            try testing.expect(guide.counters.hits > 0);
        }
    }
    // Every page is retained by the arena, so a repeat allocates nothing.
    const edges = [_]struct { head: u32 }{ .{ .head = 1 }, .{ .head = 0 } };
    var topology = try cch.build(testing.allocator, &.{ 0, 1, 2 }, &edges, 0, .none);
    defer topology.deinit();
    var weights = try metric.customise(testing.allocator, &topology.view, &.{ 0, 1, 2 }, &edges, fixtures.Bounds{ .ticks = &.{ 1000 + metric.slack_ticks, compiled.forbidden_tick } }, 1, .{});
    defer weights.deinit(testing.allocator);
    var small = try metric_file.Stored.compress(testing.allocator, &weights, @splat(0), .none);
    defer small.deinit();
    counting.resetCounts();
    for (0..4) |_| {
        arena.reset();
        var guide = try potential.Potential.init(&arena, &topology.view, small.view, .to_target, &.{.{ .node = 1 }});
        const estimator = guide.estimator(1);
        try testing.expectEqual(1, estimator.estimate(@fromBackingInt(@as(u32, 0))));
        try testing.expectEqual(0, estimator.estimate(@fromBackingInt(@as(u32, 1))));
        // Nothing past the last exact label sum may be promised.
        try testing.expectEqual(0.5, estimator.estimateAt(@fromBackingInt(@as(u32, 0)), metric.exact_cost - 0.5));
        try testing.expectEqual(0, estimator.estimateAt(@fromBackingInt(@as(u32, 0)), metric.exact_cost * 2));
        // The way back is forbidden, whatever the label has cost.
        arena.reset();
        var back = try potential.Potential.init(&arena, &topology.view, small.view, .to_target, &.{.{ .node = 0 }});
        try testing.expectEqual(std.math.inf(f32), back.estimator(1).estimateAt(@fromBackingInt(@as(u32, 1)), metric.exact_cost * 2));
    }
    try testing.expectEqual(0, counting.calls());
}

test "a potential refuses the metric of another topology" {
    const edges = [_]struct { head: u32 }{ .{ .head = 1 }, .{ .head = 0 } };
    var topology = try cch.build(testing.allocator, &.{ 0, 1, 2 }, &edges, 0, .none);
    defer topology.deinit();
    var weights = try metric.customise(testing.allocator, &topology.view, &.{ 0, 1, 2 }, &edges, fixtures.Bounds{ .ticks = &.{ 10, 10 } }, 1, .{});
    defer weights.deinit(testing.allocator);
    var small = try metric_file.Stored.compress(testing.allocator, &weights, @splat(0), .none);
    defer small.deinit();
    var arena = memory.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    try testing.expectError(error.InvalidNode, potential.Potential.init(&arena, &topology.view, small.view, .to_target, &.{.{ .node = 2 }}));
    small.view.topology_hash +%= 1;
    try testing.expectError(error.MetricMismatch, potential.Potential.init(&arena, &topology.view, small.view, .to_target, &.{}));
}
