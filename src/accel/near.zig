//! What the last stretch of a route costs exactly.
//!
//! The hierarchy knows one price for each road and its cheapest turns.
//! That leaves out what a route pays to enter a private street from outside,
//! if the street can also be reached from inside, and what its last turns
//! cost. A small search from the places where the guided search may end runs
//! outwards over roads and turns instead. It stops after a number of roads,
//! and the hierarchy then only has to bound the way to its rim.
//!
//! Let the rim be the roads that were reached but not settled. A route from
//! anywhere outside has a last rim road, passes it as a whole, and pays the
//! price found for the way behind it at least.
const std = @import("std");
const graph = @import("../graph/root.zig");
const compiled = @import("../costing/compiled.zig");
const search = @import("../search/search.zig");
const metric = @import("metric.zig");
const potential = @import("potential.zig");
const EdgeId = graph.format.EdgeId;
const NodeId = graph.format.NodeId;
const Tick = compiled.Tick;

/// An edge where the search may end, with the price from the node in front of
/// it to that place.
pub const End = struct {
    edge: EdgeId,
    ticks: Tick,
};

pub const Known = struct {
    /// Price of everything behind the edge. It is final once `settled`, and
    /// the price of one of several ways before.
    ticks: Tick,
    settled: bool = false,
};

/// By the directed edge a route travels on.
pub const Prices = std.AutoHashMapUnmanaged(u32, Known);

const Reached = struct {
    ticks: Tick,
    edge: u32,

    fn order(_: void, a: Reached, b: Reached) std.math.Order {
        return if (a.ticks == b.ticks) std.math.order(a.edge, b.edge) else std.math.order(a.ticks, b.ticks);
    }
};

/// Settle up to `limit` edges around the ends, and append the places on the
/// rim to `seeds`. `bounds` is a `guide.Bounds`. `own` if the weights that
/// lead to the rim are its own: those of other options split the price of a
/// turn between two edges in another way, so the parts do not add up.
pub fn explore(arena: std.mem.Allocator, bounds: anytype, direction: search.Direction, ends: []const End, limit: usize, own: bool, seeds: *std.ArrayList(potential.Seed), control: search.Control) !Prices {
    var state: Explorer(@TypeOf(bounds)) = .{ .arena = arena, .bounds = bounds, .direction = direction };
    for (ends) |end| {
        try control.check();
        try state.reach(end.edge, end.ticks);
    }
    var settled: usize = 0;
    while (settled < limit) {
        const next = state.queue.pop() orelse break;
        const slot = state.prices.getPtr(next.edge).?;
        if (slot.settled) continue;
        slot.settled = true;
        settled += 1;
        if (settled % 64 == 0) try control.check();
        const edge: EdgeId = @fromBackingInt(next.edge);
        const price = state.whole(edge) orelse continue;
        try state.reach(edge, next.ticks +| price);
    }
    var rim = state.prices.iterator();
    while (rim.next()) |entry| {
        if (entry.value_ptr.settled) continue;
        const edge: EdgeId = @fromBackingInt(entry.key_ptr.*);
        var ticks = entry.value_ptr.ticks +| (state.whole(edge) orelse continue);
        // The search pays for the turn into the edge on the way to it, but a
        // search against the traffic pays when it leaves the edge.
        if (direction == .forward and own) {
            const turn = bounds.turnBound(edge);
            if (turn == compiled.forbidden_tick) continue;
            ticks +|= turn;
        }
        try seeds.append(arena, .{ .node = try bounds.front(edge, direction), .ticks = @intCast(@min(ticks, metric.greatest)) });
    }
    return state.prices;
}

fn Explorer(comptime Bounds: type) type {
    return struct {
        const Self = @This();

        arena: std.mem.Allocator,
        bounds: Bounds,
        direction: search.Direction,
        prices: Prices = .empty,
        queue: std.PriorityQueue(Reached, void, Reached.order) = .initContext({}),

        /// The least price of an edge in the middle of a route, without what
        /// the sums of a label lose to rounding.
        fn whole(self: *const Self, edge: EdgeId) ?Tick {
            const ticks = self.bounds.edgeBound(edge);
            if (ticks == compiled.forbidden_tick or !self.bounds.leadsThrough(edge)) return null;
            return ticks -| metric.slack_ticks;
        }

        /// Price every edge from which the search can turn into `edge`.
        /// `ticks` is the price from the start of that edge to the end.
        fn reach(self: *Self, edge: EdgeId, ticks: Tick) !void {
            const view = self.bounds.view;
            const forward = self.direction == .forward;
            const at: NodeId = @fromBackingInt(try self.bounds.front(edge, self.direction));
            const node = try view.node(at);
            if (!self.bounds.kernel.tables.allowedNode(node)) return;
            const range = try view.outEdgeRange(at);
            for (range.first..range.end) |index| {
                const out: EdgeId = @fromBackingInt(@as(u32, @intCast(index)));
                const other = if (forward) try view.oppEdge(out) else out;
                const turn = try self.bounds.turnTicks(at, node, range, if (forward) other else edge, if (forward) edge else other) orelse continue;
                const total = turn +| ticks;
                const slot = try self.prices.getOrPut(self.arena, @backingInt(other));
                if (slot.found_existing and (slot.value_ptr.settled or slot.value_ptr.ticks <= total)) continue;
                slot.value_ptr.* = .{ .ticks = total };
                try self.queue.push(self.arena, .{ .ticks = total, .edge = @backingInt(other) });
            }
        }
    };
}
