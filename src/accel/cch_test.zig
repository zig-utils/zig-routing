const std = @import("std");
const cch = @import("cch.zig");
const testing = std.testing;

const Edge = struct { head: u32 };

/// A symmetric graph over `n` nodes with an edge for every set matrix cell.
const Graph = struct {
    n: usize,
    linked: []bool,
    first_edge: []u32,
    edges: []Edge,

    fn init(a: std.mem.Allocator, n: usize, pairs: []const [2]u32) !Graph {
        const linked = try a.alloc(bool, n * n);
        @memset(linked, false);
        for (pairs) |pair| {
            linked[pair[0] * n + pair[1]] = true;
            linked[pair[1] * n + pair[0]] = true;
        }
        const first_edge = try a.alloc(u32, n + 1);
        var edges: std.ArrayList(Edge) = .empty;
        for (0..n) |tail| {
            first_edge[tail] = @intCast(edges.items.len);
            for (0..n) |head| if (linked[tail * n + head]) try edges.append(a, .{ .head = @intCast(head) });
        }
        first_edge[n] = @intCast(edges.items.len);
        return .{ .n = n, .linked = linked, .first_edge = first_edge, .edges = edges.items };
    }

    /// Join the higher neighbours of each node in turn.
    fn complete(self: *const Graph, a: std.mem.Allocator) ![]bool {
        const n = self.n;
        const filled = try a.dupe(bool, self.linked);
        for (0..n) |node| for (node + 1..n) |left| {
            if (!filled[node * n + left]) continue;
            for (left + 1..n) |right| {
                if (!filled[node * n + right]) continue;
                filled[left * n + right] = true;
                filled[right * n + left] = true;
            }
        };
        return filled;
    }
};

const Words = struct {
    list: std.ArrayList(u32) = .empty,
    a: std.mem.Allocator,

    pub fn append(self: *Words, words: []const u32) !void {
        try self.list.appendSlice(self.a, words);
    }
};

test "contraction matches a brute-force chordal completion" {
    var random = std.Random.DefaultPrng.init(92);
    const rng = random.random();
    for (0..200) |round| {
        var state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer state.deinit();
        const a = state.allocator();
        const n = rng.intRangeAtMost(usize, 1, 24);
        const pairs = try a.alloc([2]u32, rng.uintLessThan(usize, n * 2 + 1));
        for (pairs) |*pair| pair.* = .{ rng.uintLessThan(u32, @intCast(n)), rng.uintLessThan(u32, @intCast(n)) };
        const graph = try Graph.init(a, n, pairs);
        const filled = try graph.complete(a);

        var topology = try cch.build(testing.allocator, graph.first_edge, graph.edges, round, .none);
        defer topology.deinit();
        const view = &topology.view;
        try view.verify(graph.first_edge, graph.edges, .none);
        for (0..n) |tail| {
            for (tail + 1..n) |head| {
                const id = view.arc(@intCast(head), @intCast(tail));
                try testing.expectEqual(filled[tail * n + head], id != null);
            }
            // Every higher neighbour is an ancestor in the elimination tree.
            for (view.upward(@intCast(tail))) |head| {
                var above = view.parent(@intCast(tail));
                while (above != null and above.? != head) above = view.parent(above.?);
                try testing.expect(above != null);
            }
        }

        var words: Words = .{ .a = a };
        try view.write(&words);
        const parsed = try cch.View.parse(words.list.items);
        try testing.expectEqualDeep(view.*, parsed);
        try testing.expectError(error.InvalidContraction, cch.View.parse(words.list.items[0 .. words.list.items.len - 1]));
    }
}

test "contraction rejects a missing opposing edge and an expired deadline" {
    const edges = [_]Edge{.{ .head = 0 }};
    try testing.expectError(error.MissingOpposingEdge, cch.build(testing.allocator, &.{ 0, 0, 1 }, &edges, 0, .none));
    try testing.expectError(error.InvalidGraph, cch.build(testing.allocator, &.{ 0, 1 }, &[_]Edge{.{ .head = 1 }}, 0, .none));
    try testing.expectError(error.DeadlineExceeded, cch.build(testing.allocator, &.{ 0, 0 }, &[_]Edge{}, 0, .{ .at_ns = 0 }));
    var empty = try cch.build(testing.allocator, &.{0}, &[_]Edge{}, 0, .none);
    defer empty.deinit();
    try empty.view.verify(&.{0}, &[_]Edge{}, .none);
}

test "a changed word never passes verification and never reads out of bounds" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const graph = try Graph.init(a, 7, &.{ .{ 0, 2 }, .{ 1, 2 }, .{ 0, 5 }, .{ 1, 4 }, .{ 3, 6 }, .{ 2, 6 }, .{ 4, 5 }, .{ 3, 3 } });
    var topology = try cch.build(testing.allocator, graph.first_edge, graph.edges, 1, .none);
    defer topology.deinit();
    var words: Words = .{ .a = a };
    try topology.view.write(&words);
    // Skip the two hashes, which the bundle's reader compares.
    for (words.list.items, 0..) |*word, i| {
        if (i >= 6 and i < 10) continue;
        const original = word.*;
        defer word.* = original;
        for ([_]u32{ original +% 1, original -% 1, 0, std.math.maxInt(u32) }) |changed| {
            if (changed == original) continue;
            word.* = changed;
            const view = cch.View.parse(words.list.items) catch continue;
            try testing.expectError(error.InvalidContraction, view.verify(graph.first_edge, graph.edges, .none));
        }
    }
}
