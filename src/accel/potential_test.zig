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
        var small = try metric_file.Stored.compress(testing.allocator, &weights, @splat(0), 0, .none);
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
    var small = try metric_file.Stored.compress(testing.allocator, &weights, @splat(0), 0, .none);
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

test "a long way costs at least its bound however the sums round" {
    const exact: f64 = metric.exact_cost;
    try testing.expectEqual(1000, metric.remaining(1000, 0, exact));
    try testing.expectEqual(1000, metric.remaining(1000, exact - 1000, exact));
    try testing.expectEqual(0, metric.remaining(1, 300_000, exact));
    // Far beyond the exact sums most of the way still counts.
    try testing.expect(metric.remaining(300_000, 0, exact) > 295_000);
    try testing.expect(metric.remaining(300_000, 300_000, exact) > 290_000);

    var random = std.Random.DefaultPrng.init(18);
    const rng = random.random();
    const slack = @as(f64, metric.slack_ticks) / compiled.ticks_per_cost;
    for ([_]f32{ 0, 200_000, 262_143, 3_000_000, 200_000_000 }) |start| for ([_]f64{ 0.02, 3, 700 }) |price| {
        // Label sums as a search adds them up, and the stored prices.
        var sums: [4097]f32 = undefined;
        var stored: [4096]f64 = undefined;
        sums[0] = start;
        for (&stored, sums[0..4096], sums[1..]) |*bound, before, *after| {
            const step: f32 = @floatCast(price * (0.5 + rng.float(f64)));
            after.* = before + step;
            bound.* = @max(0, step - slack);
        }
        var ahead: f64 = 0;
        var i = stored.len;
        while (i != 0) {
            i -= 1;
            ahead += stored[i];
            try testing.expect(sums[i] + metric.remaining(ahead, sums[i], exact) <= sums[4096]);
        }
    };
}
