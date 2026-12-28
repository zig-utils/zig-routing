//! The metric-independent topology of a customizable contraction hierarchy.
//!
//! Nodes are contracted in ID order over the undirected, turn-free node graph.
//! Contracting a node joins all of its higher neighbours, so the result is a
//! chordal supergraph: every arc runs from a tail to a higher head, and the
//! lowest head of a node is its parent in the elimination tree. A
//! nested-dissection bundle keeps the number of added arcs small.
//!
//! Reference: Dibbelt, Strasser and Wagner, Customizable Contraction Hierarchies.
const std = @import("std");
const io = @import("../infra/io.zig");

pub const no_arc = std.math.maxInt(u32);
pub const version = 1;

/// The section is u32 words: this header, then the arrays of `View` in order.
pub const Header = extern struct {
    version: u32 = version,
    node_count: u32,
    arc_count: u32,
    edge_count: u32,
    level_count: u32,
    reserved: u32 = 0,
    /// Hash of the node order this topology was contracted in.
    order_hash: u64 align(4),
    /// Hash of the arrays below, named by every metric customised for them.
    topology_hash: u64 align(4),
};

const header_words = @sizeOf(Header) / @sizeOf(u32);

comptime {
    std.debug.assert(@import("builtin").target.cpu.arch.endian() == .little);
    std.debug.assert(@sizeOf(Header) == 40 and @alignOf(Header) == 4);
    std.debug.assert(@offsetOf(Header, "version") == 0 and @offsetOf(Header, "node_count") == 4);
    std.debug.assert(@offsetOf(Header, "arc_count") == 8 and @offsetOf(Header, "edge_count") == 12);
    std.debug.assert(@offsetOf(Header, "level_count") == 16 and @offsetOf(Header, "reserved") == 20);
    std.debug.assert(@offsetOf(Header, "order_hash") == 24 and @offsetOf(Header, "topology_hash") == 32);
}

pub const View = struct {
    header: Header,
    /// Arcs of tail v are [first_up[v], first_up[v + 1]), sorted by head.
    first_up: []const u32,
    heads: []const u32,
    /// Arcs into head v are down_arcs[first_down[v]..first_down[v + 1]], with
    /// their tails in down_tails, both in tail order. These are the lower
    /// triangles of v's own arcs.
    first_down: []const u32,
    down_tails: []const u32,
    down_arcs: []const u32,
    /// The arc each directed edge of the bundle maps to. A loop has none.
    edge_arcs: []const u32,
    /// Height of each node in the elimination tree. A leaf has height 0.
    heights: []const u32,
    /// Nodes by height. The arcs of one level depend only on lower levels, so
    /// a level can be customised in parallel.
    first_level: []const u32,
    level_nodes: []const u32,

    const arrays = [_][]const u8{ "first_up", "heads", "first_down", "down_tails", "down_arcs", "edge_arcs", "heights", "first_level", "level_nodes" };

    fn lengths(header: Header) [arrays.len]usize {
        const nodes: usize = header.node_count;
        return .{ nodes + 1, header.arc_count, nodes + 1, header.arc_count, header.arc_count, header.edge_count, nodes, @as(usize, header.level_count) + 1, nodes };
    }

    pub fn parse(words: []const u32) error{InvalidContraction}!View {
        if (words.len < header_words) return error.InvalidContraction;
        const header = std.mem.bytesToValue(Header, std.mem.sliceAsBytes(words[0..header_words]));
        if (header.version != version or header.reserved != 0 or header.arc_count == no_arc or
            header.node_count == no_arc or header.level_count > header.node_count) return error.InvalidContraction;
        var result: View = undefined;
        result.header = header;
        var rest = words[header_words..];
        inline for (arrays, 0..) |name, i| {
            const len = lengths(header)[i];
            if (rest.len < len) return error.InvalidContraction;
            @field(result, name) = rest[0..len];
            rest = rest[len..];
        }
        if (rest.len != 0) return error.InvalidContraction;
        return result;
    }

    pub fn upward(self: *const View, node: u32) []const u32 {
        return self.heads[self.first_up[node]..self.first_up[node + 1]];
    }

    /// The parent in the elimination tree. A root has none.
    pub fn parent(self: *const View, node: u32) ?u32 {
        const first = self.first_up[node];
        return if (first == self.first_up[node + 1]) null else self.heads[first];
    }

    /// The arc between two nodes, in either order.
    pub fn arc(self: *const View, a: u32, b: u32) ?u32 {
        const tail = @min(a, b);
        const head = @max(a, b);
        const list = self.upward(tail);
        const at = std.sort.lowerBound(u32, list, head, order);
        return if (at < list.len and list[at] == head) self.first_up[tail] + @as(u32, @intCast(at)) else null;
    }

    /// Emit the section. `out` appends u32 words.
    pub fn write(self: *const View, out: anytype) !void {
        const words: *const [header_words]u32 = @ptrCast(&self.header);
        try out.append(words);
        inline for (arrays) |name| try out.append(@field(self, name));
    }

    fn hash(self: *const View, deadline: io.Deadline) !u64 {
        var state = std.hash.XxHash3.init(0);
        inline for (arrays) |name| {
            var bytes: []const u8 = std.mem.sliceAsBytes(@field(self, name));
            while (bytes.len != 0) {
                if (deadline.expired()) return error.DeadlineExceeded;
                const chunk = bytes[0..@min(bytes.len, 1024 * 1024)];
                io.updateFileHash(&state, chunk);
                bytes = bytes[chunk.len..];
            }
        }
        return state.final();
    }

    /// Check every invariant customisation and queries rely on. `edges` are
    /// the bundle's directed edges, in the order `first_edge` indexes.
    pub fn verify(self: *const View, first_edge: []const u32, edges: anytype, deadline: io.Deadline) !void {
        const nodes = self.header.node_count;
        if (first_edge.len != @as(usize, nodes) + 1 or edges.len != self.header.edge_count) return error.InvalidContraction;
        for ([_][]const u32{ self.first_up, self.first_down }) |offsets| {
            if (offsets[0] != 0 or offsets[nodes] != self.header.arc_count) return error.InvalidContraction;
            for (offsets[0..nodes], offsets[1..], 0..) |begin, end, i| {
                try check(deadline, i);
                if (begin > end) return error.InvalidContraction;
            }
        }
        for (0..nodes) |i| {
            try check(deadline, i);
            const node: u32 = @intCast(i);
            const list = self.upward(node);
            var previous = node;
            for (list) |head| {
                if (head <= previous or head >= nodes) return error.InvalidContraction;
                previous = head;
            }
            var last_tail: ?u32 = null;
            for (self.first_down[node]..self.first_down[node + 1]) |at| {
                const tail = self.down_tails[at];
                const id = self.down_arcs[at];
                if (tail >= node or (last_tail != null and tail <= last_tail.?) or id >= self.header.arc_count or
                    id < self.first_up[tail] or id >= self.first_up[tail + 1] or self.heads[id] != node) return error.InvalidContraction;
                last_tail = tail;
            }
        }
        // Chordal: the remaining heads of a node are heads of its parent.
        for (0..nodes) |i| {
            try check(deadline, i);
            const list = self.upward(@intCast(i));
            if (list.len < 2) continue;
            const above = self.upward(list[0]);
            var at: usize = 0;
            for (list[1..]) |head| {
                while (at < above.len and above[at] < head) at += 1;
                if (at == above.len or above[at] != head) return error.InvalidContraction;
            }
        }
        for (0..nodes) |i| {
            if (first_edge[i] > first_edge[i + 1] or first_edge[i + 1] > edges.len) return error.InvalidContraction;
            for (edges[first_edge[i]..first_edge[i + 1]], self.edge_arcs[first_edge[i]..first_edge[i + 1]], 0..) |edge, id, n| {
                try check(deadline, n);
                const tail: u32 = @intCast(i);
                if (edge.head == tail) {
                    if (id != no_arc) return error.InvalidContraction;
                    continue;
                }
                const low = @min(tail, edge.head);
                if (edge.head >= nodes or id >= self.header.arc_count or id < self.first_up[low] or
                    id >= self.first_up[low + 1] or self.heads[id] != @max(tail, edge.head)) return error.InvalidContraction;
            }
        }
        try self.verifyLevels(deadline);
    }

    /// A node is one above its highest lower neighbour. The levels list the
    /// nodes of each height in ID order, which with their total makes them a
    /// permutation of all nodes.
    fn verifyLevels(self: *const View, deadline: io.Deadline) !void {
        const nodes = self.header.node_count;
        const levels = self.header.level_count;
        for (self.heights, 0..) |height, i| {
            try check(deadline, i);
            var expected: u32 = 0;
            for (self.down_tails[self.first_down[i]..self.first_down[i + 1]]) |tail| expected = @max(expected, self.heights[tail] + 1);
            if (height != expected or height >= levels) return error.InvalidContraction;
        }
        if (self.first_level[0] != 0 or self.first_level[levels] != nodes) return error.InvalidContraction;
        for (self.first_level[0..levels], self.first_level[1..], 0..) |begin, end, level| {
            if (begin >= end or end > nodes) return error.InvalidContraction;
            for (self.level_nodes[begin..end], begin..) |node, i| {
                try check(deadline, i);
                if (node >= nodes or self.heights[node] != level or (i > begin and self.level_nodes[i - 1] >= node)) return error.InvalidContraction;
            }
        }
    }
};

fn order(context: u32, item: u32) std.math.Order {
    return std.math.order(context, item);
}

fn check(deadline: io.Deadline, i: usize) error{DeadlineExceeded}!void {
    if (i % 4096 == 0 and deadline.expired()) return error.DeadlineExceeded;
}

/// Contract the graph in ID order. Every edge needs its opposing edge, as
/// bundles guarantee. Free the arrays with `deinit`.
pub fn build(gpa: std.mem.Allocator, first_edge: []const u32, edges: anytype, order_hash: u64, deadline: io.Deadline) !Topology {
    if (first_edge.len == 0 or first_edge.len - 1 >= no_arc or edges.len >= no_arc or first_edge[first_edge.len - 1] != edges.len)
        return error.InvalidGraph;
    const nodes: u32 = @intCast(first_edge.len - 1);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    const first_up = try a.alloc(u32, @as(usize, nodes) + 1);
    const edge_arcs = try a.alloc(u32, edges.len);
    const height = try a.alloc(u32, nodes);
    const level_nodes = try a.alloc(u32, nodes);
    var heads: std.ArrayList(u32) = .empty;
    defer heads.deinit(gpa);
    try heads.ensureTotalCapacity(gpa, edges.len);

    // Children of a node hang in a list, so each node merges its own higher
    // neighbours with the ones its children passed up.
    const scratch = try gpa.alloc(u32, @as(usize, nodes) * 3);
    defer gpa.free(scratch);
    const child = scratch[0..nodes];
    const sibling = scratch[nodes..][0..nodes];
    const seen = scratch[@as(usize, nodes) * 2 ..][0..nodes];
    @memset(child, no_arc);
    @memset(seen, no_arc);
    @memset(height, 0);

    var levels: u32 = 0;
    for (0..nodes) |i| {
        try check(deadline, i);
        const node: u32 = @intCast(i);
        const begin = heads.items.len;
        first_up[node] = @intCast(begin);
        if (first_edge[i] > first_edge[i + 1]) return error.InvalidGraph;
        for (edges[first_edge[i]..first_edge[i + 1]]) |edge| {
            if (edge.head >= nodes) return error.InvalidGraph;
            if (edge.head <= node or seen[edge.head] == node) continue;
            seen[edge.head] = node;
            try heads.append(gpa, edge.head);
        }
        var below = child[node];
        while (below != no_arc) : (below = sibling[below]) {
            height[node] = @max(height[node], height[below] + 1);
            const passed = first_up[below + 1] - first_up[below];
            try heads.ensureUnusedCapacity(gpa, passed);
            // The child's lowest head is this node itself.
            for (heads.items[first_up[below] + 1 .. first_up[below + 1]]) |head| {
                if (seen[head] == node) continue;
                seen[head] = node;
                heads.appendAssumeCapacity(head);
            }
        }
        if (heads.items.len >= no_arc) return error.TooManyArcs;
        const list = heads.items[begin..];
        std.mem.sortUnstable(u32, list, {}, std.sort.asc(u32));
        first_up[i + 1] = @intCast(heads.items.len);
        levels = @max(levels, height[node] + 1);
        if (list.len != 0) {
            sibling[node] = child[list[0]];
            child[list[0]] = node;
        }
    }
    if (nodes == 0) first_up[0] = 0;

    const arcs: u32 = @intCast(heads.items.len);
    const first_down = try a.alloc(u32, @as(usize, nodes) + 1);
    const down_tails = try a.alloc(u32, arcs);
    const down_arcs = try a.alloc(u32, arcs);
    @memset(first_down, 0);
    for (heads.items) |head| first_down[head + 1] += 1;
    for (first_down[0..nodes], first_down[1..]) |before, *count| count.* += before;
    const next = child;
    @memcpy(next, first_down[0..nodes]);
    for (0..nodes) |i| {
        try check(deadline, i);
        for (first_up[i]..first_up[i + 1]) |id| {
            const head = heads.items[id];
            down_tails[next[head]] = @intCast(i);
            down_arcs[next[head]] = @intCast(id);
            next[head] += 1;
        }
    }

    const first_level = try a.alloc(u32, @as(usize, levels) + 1);
    @memset(first_level, 0);
    for (height) |level| first_level[level + 1] += 1;
    for (first_level[0..levels], first_level[1..]) |before, *count| count.* += before;
    const place = try gpa.dupe(u32, first_level);
    defer gpa.free(place);
    for (height, 0..) |level, i| {
        level_nodes[place[level]] = @intCast(i);
        place[level] += 1;
    }

    var view: View = .{
        .header = .{
            .node_count = nodes,
            .arc_count = arcs,
            .edge_count = @intCast(edges.len),
            .level_count = levels,
            .order_hash = order_hash,
            .topology_hash = 0,
        },
        .first_up = first_up,
        .heads = try a.dupe(u32, heads.items),
        .first_down = first_down,
        .down_tails = down_tails,
        .down_arcs = down_arcs,
        .edge_arcs = edge_arcs,
        .heights = height,
        .first_level = first_level,
        .level_nodes = level_nodes,
    };
    for (0..nodes) |i| {
        try check(deadline, i);
        const tail: u32 = @intCast(i);
        for (edges[first_edge[i]..first_edge[i + 1]], edge_arcs[first_edge[i]..first_edge[i + 1]]) |edge, *id| {
            id.* = if (edge.head == tail) no_arc else view.arc(tail, edge.head) orelse return error.MissingOpposingEdge;
        }
    }
    view.header.topology_hash = try view.hash(deadline);
    return .{ .view = view, .arena = arena };
}

pub const Topology = struct {
    view: View,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Topology) void {
        self.arena.deinit();
        self.* = undefined;
    }
};
