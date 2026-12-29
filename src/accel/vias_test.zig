const std = @import("std");
const cch = @import("cch.zig");
const metric = @import("metric.zig");
const metric_file = @import("metric_file.zig");
const potential = @import("potential.zig");
const vias = @import("vias.zig");
const fixtures = @import("metric_test.zig");
const compiled = @import("../costing/compiled.zig");
const memory = @import("../infra/arena.zig");
const graph = @import("../graph/root.zig");
const testing = std.testing;
const EdgeId = graph.format.EdgeId;
const NodeId = graph.format.NodeId;

/// What a view of a graph tells about the streets of a fixture.
const Streets = struct {
    fixture: *const fixtures.Fixture,

    const Edge = @typeInfo(@FieldType(fixtures.Fixture, "edges")).pointer.child;

    pub fn outEdgeRange(self: Streets, node: NodeId) !graph.reader.View.EdgeRange {
        const at = @backingInt(node);
        return .{ .first = self.fixture.first_edge[at], .end = self.fixture.first_edge[at + 1] };
    }

    pub fn edge(self: Streets, id: EdgeId) !Edge {
        return self.fixture.edges[@backingInt(id)];
    }
};

test "the best way over a node is one of its streets and costs what it says" {
    var random = std.Random.DefaultPrng.init(134);
    const rng = random.random();
    var arena = memory.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    var ways: usize = 0;
    var others: usize = 0;
    for (0..120) |_| {
        var state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer state.deinit();
        const a = state.allocator();
        const n = rng.intRangeAtMost(usize, 2, 30);
        const fixture = try fixtures.Fixture.init(a, rng, n, rng.uintLessThan(usize, n * 3) + 1);
        var topology = try cch.build(testing.allocator, fixture.first_edge, fixture.edges, 0, .none);
        defer topology.deinit();
        const bounds: fixtures.Bounds = .{ .ticks = fixture.ticks };
        var weights = try metric.customise(testing.allocator, &topology.view, fixture.first_edge, fixture.edges, bounds, 2, .{});
        defer weights.deinit(testing.allocator);
        var small = try metric_file.Stored.compress(testing.allocator, &weights, @splat(0), 0, .none);
        defer small.deinit();
        const distance = try fixture.distances(a);

        var ends: [2][3]potential.Seed = undefined;
        for (&ends) |*seeds| for (seeds) |*seed| {
            seed.* = .{ .node = rng.uintLessThan(u32, @intCast(n)), .ticks = rng.uintLessThan(u32, 200) };
        };
        var least: u64 = metric.no_path;
        for (ends[0]) |from| for (ends[1]) |to| {
            least = @min(least, distance[from.node * n + to.node] + from.ticks + to.ticks);
        };
        arena.reset();
        const found: vias.Vias = try .init(&arena, &topology.view, small.view, &ends[0], &ends[1], 1.5, .{});
        try testing.expectEqual(least >= metric.no_path, found.list.len == 0);
        if (found.list.len == 0) continue;
        try testing.expectEqual(least, found.list[0].ticks);
        for (found.list, 0..) |via, i| {
            if (i > 0) try testing.expect(found.list[i - 1].ticks <= via.ticks);
            try testing.expect(@as(f64, @floatFromInt(via.ticks)) <= 1.5 * @as(f64, @floatFromInt(least)));
            const way = (try found.way(a, Streets{ .fixture = &fixture }, bounds, via.node, .{})).?;
            const from = ends[0][way.from];
            const to = ends[1][way.to];
            var ticks: u64 = from.ticks + to.ticks;
            var node = from.node;
            for (way.edges, 0..) |id, at| {
                if (at == way.before) try testing.expectEqual(via.node, node);
                const edge = @backingInt(id);
                try testing.expect(fixture.first_edge[node] <= edge and edge < fixture.first_edge[node + 1]);
                ticks += fixture.ticks[edge] -| metric.slack_ticks;
                node = fixture.edges[edge].head;
            }
            if (way.before == way.edges.len) try testing.expectEqual(via.node, node);
            try testing.expectEqual(to.node, node);
            try testing.expectEqual(@as(u64, via.ticks), ticks);
            ways += 1;
            others += @intFromBool(via.ticks > least);
        }
    }
    errdefer std.debug.print("{d} ways, {d} of them no best one\n", .{ ways, others });
    try testing.expect(ways > 100 and others > 20);
}
