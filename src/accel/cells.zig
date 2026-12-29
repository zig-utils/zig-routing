//! Nested cells of the graph for a multilevel overlay.
//!
//! Every node lies in one cell of the lowest level, and every cell in one of
//! the next. Edges are cut, never nodes, so a turn always happens inside a
//! cell. The cells follow the separators of the nested dissection: a cell is
//! the largest part of the elimination tree within the level's size, and the
//! separator nodes above join the cell they have most edges to.
//!
//! Reference: Delling, Goldberg, Pajor and Werneck, Customizable Route Planning.
const std = @import("std");
const cch = @import("cch.zig");
const Control = @import("../search/search.zig").Control;

pub const none = std.math.maxInt(u32);

pub const Options = struct {
    /// The most nodes per cell, from the lowest level up. A cell can grow to
    /// twice this by taking in separator nodes and scraps.
    sizes: []const u32 = &.{ 128, 1024, 8192, 65_536, 524_288, 4_194_304 },
};

/// The cells below that each cell of a level holds. They are numbered so that
/// those are neighbours: [first[cell], first[cell + 1]).
pub const Level = struct {
    first: []const u32,
    /// The cell of each cell one level below.
    parent: []const u32,

    pub fn count(self: Level) usize {
        return self.first.len - 1;
    }
};

pub const Partition = struct {
    /// The lowest cell of every node.
    of_node: []const u32,
    lowest: u32,
    /// Levels above the lowest one.
    above: []const Level,

    /// Levels in all, with the lowest one.
    pub fn levels(self: *const Partition) usize {
        return self.above.len + 1;
    }

    pub fn count(self: *const Partition, level: usize) usize {
        return if (level == 0) self.lowest else self.above[level - 1].count();
    }

    /// The cell at `level` that holds a cell of the lowest level.
    pub fn up(self: *const Partition, cell: u32, level: usize) u32 {
        var at = cell;
        for (self.above[0..level]) |one| at = one.parent[at];
        return at;
    }

    /// How many levels, from the lowest up, tell two lowest cells apart.
    pub fn apart(self: *const Partition, a: u32, b: u32) u8 {
        var left = a;
        var right = b;
        var found: u8 = 0;
        while (left != right) {
            found += 1;
            if (found > self.above.len) break;
            const parent = self.above[found - 1].parent;
            left = parent[left];
            right = parent[right];
        }
        return found;
    }
};

/// `joined.connects(edge index)` tells which edges must not be cut. The
/// result lives in `a`, and `gpa` holds what is only needed on the way.
pub fn build(a: std.mem.Allocator, gpa: std.mem.Allocator, topology: *const cch.View, first_edge: []const u32, edges: anytype, joined: anytype, options: Options, control: Control) !Partition {
    const nodes = topology.header.node_count;
    if (first_edge.len != @as(usize, nodes) + 1 or edges.len != topology.header.edge_count or options.sizes.len == 0) return error.ContractionMismatch;
    var storage: std.heap.ArenaAllocator = .init(gpa);
    defer storage.deinit();
    const s = storage.allocator();

    // Nodes in each part of the elimination tree. A parent has a higher ID.
    const size = try s.alloc(u32, nodes);
    @memset(size, 1);
    for (0..nodes) |i| {
        if (i % 4096 == 0) try control.check();
        if (topology.parent(@intCast(i))) |parent| size[parent] += size[i];
    }

    const heads = try s.alloc(u32, edges.len);
    for (edges, heads) |edge, *head| head.* = edge.head;
    const own = try s.alloc(u32, nodes);
    const ones = try s.alloc(u32, nodes);
    @memset(ones, 1);
    for (own, 0..) |*node, i| node.* = @intCast(i);
    var graph: Items = .{ .first = first_edge, .links = heads, .anchor = own, .nodes = ones };

    const Raw = struct { of: []u32, count: u32 };
    var raw: std.ArrayList(Raw) = .empty;
    const top = try s.alloc(u32, nodes);
    for (options.sizes, 0..) |limit, level| {
        // One cell for all is no use to a search.
        if (level != 0 and (graph.anchor.len <= 2 or nodes / 2 < limit)) break;
        try control.check();
        tops(topology, size, limit, top);
        const grouped = try group(s, graph, top, limit, if (level == 0) @as(?@TypeOf(joined), joined) else null, control);
        try raw.append(s, .{ .of = grouped.of, .count = @intCast(grouped.items.anchor.len) });
        graph = grouped.items;
    }

    // Number the cells from the top, so that each one's parts are neighbours.
    const levels = raw.items;
    const above = try a.alloc(Level, levels.len - 1);
    var names = try s.alloc(u32, levels[levels.len - 1].count);
    for (names, 0..) |*name, i| name.* = @intCast(i);
    var at = levels.len;
    while (at > 1) {
        at -= 1;
        const below = levels[at - 1].count;
        const first = try a.alloc(u32, @as(usize, levels[at].count) + 1);
        @memset(first, 0);
        for (levels[at].of) |cell| first[names[cell] + 1] += 1;
        for (first[0 .. first.len - 1], first[1..]) |before, *next| next.* += before;
        const place = try s.dupe(u32, first);
        const parent = try a.alloc(u32, below);
        const renamed = try s.alloc(u32, below);
        for (levels[at].of, renamed) |cell, *name| {
            name.* = place[names[cell]];
            place[names[cell]] += 1;
            parent[name.*] = names[cell];
        }
        above[at - 1] = .{ .first = first, .parent = parent };
        names = renamed;
    }
    const of_node = try a.alloc(u32, nodes);
    for (levels[0].of, of_node) |cell, *out| out.* = names[cell];
    return .{ .of_node = of_node, .lowest = levels[0].count, .above = above };
}

/// The nodes, or the cells of a level, as a graph.
const Items = struct {
    first: []const u32,
    links: []const u32,
    /// A node that stands for the item in the elimination tree.
    anchor: []const u32,
    nodes: []const u32,
};

/// The root of the largest part of the elimination tree with at most `limit`
/// nodes around each node, or none for the separator nodes above.
fn tops(topology: *const cch.View, size: []const u32, limit: u32, top: []u32) void {
    var i = top.len;
    while (i != 0) {
        i -= 1;
        const node: u32 = @intCast(i);
        if (size[node] > limit) {
            top[node] = none;
            continue;
        }
        const parent = topology.parent(node);
        top[node] = if (parent != null and top[parent.?] != none) top[parent.?] else node;
    }
}

const Grouped = struct { of: []u32, items: Items };

fn group(s: std.mem.Allocator, graph: Items, top: []const u32, limit: u32, joined: anytype, control: Control) !Grouped {
    const count = graph.anchor.len;
    const cell_at = try s.alloc(u32, top.len);
    defer s.free(cell_at);
    @memset(cell_at, none);
    const of = try s.alloc(u32, count);
    var anchor: std.ArrayList(u32) = .empty;
    var nodes: std.ArrayList(u32) = .empty;
    for (of, graph.anchor, graph.nodes) |*cell, node, held| {
        cell.* = none;
        if (top[node] == none) continue;
        const slot = &cell_at[top[node]];
        if (slot.* == none) {
            slot.* = @intCast(anchor.items.len);
            try anchor.append(s, node);
            try nodes.append(s, 0);
        }
        cell.* = slot.*;
        nodes.items[slot.*] += held;
    }

    // Separators from the lowest up, each to the cell that it touches most.
    var tally: Tally = .{};
    for (0..count) |i| {
        if (i % 1024 == 0) try control.check();
        if (of[i] != none) continue;
        tally.clear();
        for (graph.links[graph.first[i]..graph.first[i + 1]]) |other| {
            const cell = of[other];
            if (cell != none and nodes.items[cell] + graph.nodes[i] <= 2 * limit) try tally.add(s, cell);
        }
        of[i] = tally.most() orelse blk: {
            try anchor.append(s, graph.anchor[i]);
            try nodes.append(s, 0);
            break :blk @intCast(anchor.items.len - 1);
        };
        nodes.items[of[i]] += graph.nodes[i];
    }

    if (joined) |uncut| {
        // Nodes that a connector joins share the cell of the first of them.
        var stack: std.ArrayList(u32) = .empty;
        const seen = try s.alloc(bool, count);
        defer s.free(seen);
        @memset(seen, false);
        for (0..count) |i| {
            if (i % 1024 == 0) try control.check();
            if (seen[i]) continue;
            try stack.append(s, @intCast(i));
            seen[i] = true;
            while (stack.pop()) |node| {
                for (graph.first[node]..graph.first[node + 1]) |edge| {
                    const other = graph.links[edge];
                    if (seen[other] or !uncut.connects(edge)) continue;
                    seen[other] = true;
                    nodes.items[of[other]] -= graph.nodes[other];
                    of[other] = of[i];
                    nodes.items[of[i]] += graph.nodes[other];
                    try stack.append(s, other);
                }
            }
        }
    }

    // Scraps go to the neighbour with most edges to them.
    const members = try listed(s, of, anchor.items.len);
    const into = try s.alloc(u32, anchor.items.len);
    for (into, 0..) |*cell, i| cell.* = @intCast(i);
    for (0..into.len) |i| {
        if (i % 256 == 0) try control.check();
        if (nodes.items[i] == 0 or nodes.items[i] >= @max(1, limit / 4)) continue;
        tally.clear();
        for (members.items[members.first[i]..members.first[i + 1]]) |item| {
            for (graph.links[graph.first[item]..graph.first[item + 1]]) |other| {
                const cell = find(into, of[other]);
                if (cell != i and nodes.items[cell] + nodes.items[i] <= 2 * limit) try tally.add(s, cell);
            }
        }
        const cell = tally.most() orelse continue;
        into[i] = cell;
        nodes.items[cell] += nodes.items[i];
        nodes.items[i] = 0;
    }

    // Close the gaps, then find the edges between the cells.
    const name = try s.alloc(u32, into.len);
    var kept: u32 = 0;
    for (into, name, 0..) |cell, *out, i| {
        if (cell != i or nodes.items[i] == 0) continue;
        out.* = kept;
        anchor.items[kept] = anchor.items[i];
        nodes.items[kept] = nodes.items[i];
        kept += 1;
    }
    for (of) |*cell| cell.* = name[find(into, cell.*)];

    const first = try s.alloc(u32, @as(usize, kept) + 1);
    @memset(first, 0);
    for (0..count) |i| for (graph.links[graph.first[i]..graph.first[i + 1]]) |other| {
        if (of[other] != of[i]) first[of[i] + 1] += 1;
    };
    for (first[0..kept], first[1..]) |before, *next| next.* += before;
    const links = try s.alloc(u32, first[kept]);
    const place = try s.dupe(u32, first);
    for (0..count) |i| {
        if (i % 4096 == 0) try control.check();
        for (graph.links[graph.first[i]..graph.first[i + 1]]) |other| {
            if (of[other] == of[i]) continue;
            links[place[of[i]]] = of[other];
            place[of[i]] += 1;
        }
    }
    return .{ .of = of, .items = .{ .first = first, .links = links, .anchor = anchor.items[0..kept], .nodes = nodes.items[0..kept] } };
}

fn find(into: []u32, cell: u32) u32 {
    var at = cell;
    while (into[at] != at) {
        into[at] = into[into[at]];
        at = into[at];
    }
    return at;
}

pub const Lists = struct { first: []u32, items: []u32 };

/// The items of each group, in order.
pub fn listed(a: std.mem.Allocator, of: []const u32, groups: usize) !Lists {
    const first = try a.alloc(u32, groups + 1);
    @memset(first, 0);
    for (of) |item| first[item + 1] += 1;
    for (first[0..groups], first[1..]) |before, *next| next.* += before;
    const items = try a.alloc(u32, of.len);
    const place = try a.dupe(u32, first);
    defer a.free(place);
    for (of, 0..) |item, i| {
        items[place[item]] = @intCast(i);
        place[item] += 1;
    }
    return .{ .first = first, .items = items };
}

/// Counts edges per cell. A node or a scrap touches few cells.
const Tally = struct {
    const Entry = struct { cell: u32, edges: u32 };
    entries: std.ArrayList(Entry) = .empty,

    fn clear(self: *Tally) void {
        self.entries.clearRetainingCapacity();
    }

    fn add(self: *Tally, a: std.mem.Allocator, cell: u32) !void {
        for (self.entries.items) |*entry| if (entry.cell == cell) {
            entry.edges += 1;
            return;
        };
        try self.entries.append(a, .{ .cell = cell, .edges = 1 });
    }

    /// The first cell with the most edges.
    fn most(self: *const Tally) ?u32 {
        var best: ?Entry = null;
        for (self.entries.items) |entry| if (best == null or entry.edges > best.?.edges) {
            best = entry;
        };
        return if (best) |entry| entry.cell else null;
    }
};

const testing = std.testing;
const Edge = struct { head: u32 };

/// Marks an edge and the one back between two nodes.
const Pair = struct {
    first_edge: []const u32,
    edges: []const Edge,
    a: u32 = none,
    b: u32 = none,

    pub fn connects(self: Pair, edge: usize) bool {
        const head = self.edges[edge].head;
        if (head != self.a and head != self.b) return false;
        const other = if (head == self.a) self.b else self.a;
        return self.first_edge[other] <= edge and edge < self.first_edge[other + 1];
    }
};

test "cells are nested, hold every node and never cut a connector" {
    var random = std.Random.DefaultPrng.init(162);
    const rng = random.random();
    for (0..60) |round| {
        var storage: std.heap.ArenaAllocator = .init(testing.allocator);
        defer storage.deinit();
        const a = storage.allocator();
        // A grid in row order, with some streets left out.
        const width = rng.intRangeAtMost(usize, 1, 20);
        const n = width * rng.intRangeAtMost(usize, 1, 20);
        const open = try a.alloc([2]bool, n);
        for (open) |*sides| sides.* = .{ rng.uintLessThan(u8, 8) != 0, rng.uintLessThan(u8, 8) != 0 };
        const first_edge = try a.alloc(u32, n + 1);
        var edges: std.ArrayList(Edge) = .empty;
        for (0..n) |i| {
            first_edge[i] = @intCast(edges.items.len);
            if (i >= width and open[i - width][0]) try edges.append(a, .{ .head = @intCast(i - width) });
            if (i % width != 0 and open[i - 1][1]) try edges.append(a, .{ .head = @intCast(i - 1) });
            if ((i + 1) % width != 0 and open[i][1]) try edges.append(a, .{ .head = @intCast(i + 1) });
            if (i + width < n and open[i][0]) try edges.append(a, .{ .head = @intCast(i + width) });
        }
        first_edge[n] = @intCast(edges.items.len);
        var topology = try cch.build(testing.allocator, first_edge, edges.items, round, .none);
        defer topology.deinit();
        var pair: Pair = .{ .first_edge = first_edge, .edges = edges.items };
        const node = rng.uintLessThan(u32, @intCast(n));
        if (first_edge[node] != first_edge[node + 1]) {
            pair.a = node;
            pair.b = edges.items[first_edge[node]].head;
        }
        const partition = try build(a, testing.allocator, &topology.view, first_edge, edges.items, pair, .{ .sizes = &.{ 4, 16, 64 } }, .{});

        const held = try a.alloc(u32, partition.lowest);
        @memset(held, 0);
        for (partition.of_node) |cell| held[cell] += 1;
        // A connector can add one node to a full cell.
        for (held) |nodes| try testing.expect(nodes >= 1 and nodes <= 9);
        if (pair.a != none) try testing.expectEqual(partition.of_node[pair.a], partition.of_node[pair.b]);
        var below: usize = partition.lowest;
        for (partition.above) |level| {
            try testing.expectEqual(below, level.parent.len);
            try testing.expectEqual(0, level.first[0]);
            try testing.expectEqual(below, level.first[level.count()]);
            for (0..level.count()) |cell| {
                try testing.expect(level.first[cell] < level.first[cell + 1]);
                for (level.parent[level.first[cell]..level.first[cell + 1]]) |parent| try testing.expectEqual(cell, parent);
            }
            below = level.count();
        }
        for (0..20) |_| {
            const one = partition.of_node[rng.uintLessThan(usize, n)];
            const other = partition.of_node[rng.uintLessThan(usize, n)];
            var expected: u8 = 0;
            for (0..partition.levels()) |level| expected += @intFromBool(partition.up(one, level) != partition.up(other, level));
            try testing.expectEqual(expected, partition.apart(one, other));
        }
    }
}
