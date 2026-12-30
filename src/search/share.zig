// Ported from src/thor/multimodal_astar.cc (Valhalla 3.9.3).
//! Walk to a bike share station, ride to another one, and walk on.
//!
//! Valhalla searches with a label for each street and way to travel. Here one
//! search on foot and one by bicycle take turns. Each notes what it costs to
//! come to the stations, which are the starts of the next, until no station
//! is reached for less than before. No search goes on where a trip would
//! cost more than the limit, which grows until it holds the best trip.
const std = @import("std");
const graph = @import("../graph/root.zig");
const memory = @import("../infra/arena.zig");
const Cost = @import("../costing/compiled.zig").Cost;
const core = @import("search.zig");
const endpoints = @import("endpoints.zig");
const legs = @import("legs.zig");
const Recorder = @import("record.zig").Recorder;
const Allocator = std.mem.Allocator;
const EdgeId = graph.format.EdgeId;
const NodeId = graph.format.NodeId;
const View = graph.reader.View;

const Arrival = struct { edge: EdgeId, cost: f32 };

/// Watches a search and notes the stations that it comes to.
pub const Stations = struct {
    a: Allocator,
    view: *const View,
    arrivals: std.ArrayList(Arrival) = .empty,
    /// The least that is left from a node, or null if nothing is known.
    left: ?*const anyopaque = null,
    estimate: *const fn (?*const anyopaque, EdgeId, NodeId, f32) f32 = nothingLeft,
    limit: f32 = std.math.inf(f32),
    /// Whether a search stopped at the limit.
    cut: bool = false,
    recorder: ?*Recorder = null,

    pub fn begin(self: *Stations, direction: core.Direction) void {
        if (self.recorder) |recorder| recorder.begin(direction);
    }

    /// Labels come in the order of what their trips cost at least.
    pub fn settle(self: *Stations, labels: []const core.Label, index: u32) !void {
        const label = labels[index];
        // The end of the trip, which the search returns.
        if (label.flags & core.Label.target != 0) {
            if (self.recorder) |recorder| try recorder.settle(labels, index);
            return;
        }
        const head: NodeId = @fromBackingInt((try self.view.edge(label.edgeId())).head);
        if (label.cost + self.estimate(self.left, label.edgeId(), head, label.cost) > self.limit) {
            self.cut = true;
            return error.Stopped;
        }
        if (self.recorder) |recorder| try recorder.settle(labels, index);
        if ((try self.view.node(head)).attr.type == @backingInt(graph.constants.NodeType.bike_share))
            try self.arrivals.append(self.a, .{ .edge = label.edgeId(), .cost = label.cost });
    }
};

fn nothingLeft(_: ?*const anyopaque, _: EdgeId, _: NodeId, _: f32) f32 {
    return 0;
}

/// How a street that leaves a station is come to in the other way to travel.
const Exit = struct {
    cost: f32,
    from: EdgeId,
    turn: Cost,
};

/// The streets that leave the stations, for one way to travel.
const Exits = struct {
    known: std.AutoArrayHashMapUnmanaged(EdgeId, Exit) = .empty,
    changed: std.AutoArrayHashMapUnmanaged(EdgeId, void) = .empty,

    /// What there is to search from since the last time.
    fn starts(self: *Exits, a: Allocator) ![]const endpoints.Candidate {
        const out = try a.alloc(endpoints.Candidate, self.changed.count());
        for (out, self.changed.keys()) |*candidate, edge| candidate.* = place(edge, self.known.get(edge).?.cost);
        self.changed.clearRetainingCapacity();
        return out;
    }

    fn all(self: *const Exits, a: Allocator) ![]const endpoints.Candidate {
        const out = try a.alloc(endpoints.Candidate, self.known.count());
        for (out, self.known.keys(), self.known.values()) |*candidate, edge, exit| candidate.* = place(edge, exit.cost);
        return out;
    }

    fn place(edge: EdgeId, cost: f32) endpoints.Candidate {
        return .{ .edge = edge, .fraction = 0, .score = cost, .begin_node = true, .end_node = false };
    }
};

fn ranked(places: []const endpoints.Candidate) endpoints.Ranked {
    return .{ .all = places, .preferred_count = places.len, .ignored_filter = false };
}

/// A stretch in one way to travel.
pub const Stretch = struct {
    segments: []const endpoints.Segment,
    ride: bool,
    /// From the last stretch into this one.
    turn: Cost = .{},
};

pub const Found = struct {
    stretches: []const Stretch,
    segments: []const endpoints.Segment,
    /// With the scores of both places.
    cost: f32,
};

pub const Request = struct {
    from: endpoints.Ranked,
    to: endpoints.Ranked,
    recorder: ?*Recorder = null,
};

/// The least cost of a trip on foot and with bicycles of the stations. `walk`
/// and `ride` are parts as in `park.part`.
pub fn find(arena: *memory.Arena, walk: anytype, ride: anytype, request: Request, control: core.Control) !Found {
    std.debug.assert(walk.engine.watch == null and ride.engine.watch == null);
    const Aimed = @typeInfo(@typeInfo(@TypeOf(@TypeOf(walk.aim.*).aim)).@"fn".return_type.?).error_union.payload;
    var ahead = try walk.aim.aim(.forward, request.to.all, control);
    // Nothing about the way that is left tells whether it is ridden.
    walk.aim.limitTo(ride.kernel.metreLowerBound());
    ahead = walk.aim.along(ahead);
    const Left = struct {
        fn estimate(context: ?*const anyopaque, edge: EdgeId, node: NodeId, cost: f32) f32 {
            const aimed: *const Aimed = @ptrCast(@alignCast(context.?));
            return aimed.estimateOn(edge, node, cost);
        }
    };
    const start = arena.mark();
    var limit: f32 = 0;
    for (request.from.candidates(false)) |candidate| {
        const node: NodeId = @fromBackingInt((try walk.engine.view.edge(candidate.edge)).head);
        limit = @max(limit, ahead.estimate(node));
    }
    limit = 2 * limit + 900;
    while (true) : (arena.rewind(start)) {
        var tour: Tour = .{ .stations = .{ .a = arena.allocator(), .view = walk.engine.view, .left = &ahead, .estimate = Left.estimate, .limit = limit, .recorder = request.recorder } };
        try tour.explore(arena, walk, ride, ahead, request, control);
        if (tour.best) |best| if (best.cost <= limit) return tour.trace(arena, walk, ride, ahead, request, control);
        if (!tour.stations.cut) return error.NoPath;
        limit = if (tour.best) |best| best.cost else 2 * limit;
    }
}

const Best = struct {
    cost: f32,
    /// Whether the last stretch starts at a station.
    returned: bool,
};

const Tour = struct {
    stations: Stations,
    walks: Exits = .{},
    rides: Exits = .{},
    best: ?Best = null,

    fn explore(self: *Tour, arena: *memory.Arena, walk: anytype, ride: anytype, ahead: anytype, request: Request, control: core.Control) !void {
        const a = arena.allocator();
        const targets = try endpoints.Targets.init(a, request.to.candidates(false), .forward, control);
        const none: endpoints.Targets = .{};
        var places = try endpoints.starts(a, request.from.candidates(false), &targets, .forward, control);
        var returned = false;
        while (true) : (returned = true) {
            if (try self.look(arena, walk, places, &targets, ahead, control)) |cost| {
                if (self.best == null or cost < self.best.?.cost) self.best = .{ .cost = cost, .returned = returned };
                self.stations.limit = @min(self.stations.limit, self.best.?.cost);
            }
            try self.change(a, ride.kernel, &self.rides, control);
            if (self.rides.changed.count() == 0) return;
            if (self.stations.recorder) |recorder| recorder.on_foot = false;
            _ = try self.look(arena, ride, try self.rides.starts(a), &none, ride.aim.beside(ahead), control);
            if (self.stations.recorder) |recorder| recorder.on_foot = true;
            try self.change(a, walk.kernel, &self.walks, control);
            if (self.walks.changed.count() == 0) return;
            places = try self.walks.starts(a);
        }
    }

    /// Search from `places` and return what it costs to come to the target.
    fn look(self: *Tour, arena: *memory.Arena, part: anytype, places: []const endpoints.Candidate, targets: *const endpoints.Targets, ahead: anytype, control: core.Control) !?f32 {
        self.stations.arrivals.clearRetainingCapacity();
        part.engine.watch = .{ .renting = &self.stations };
        defer part.engine.watch = null;
        const result = part.engine.runPartial(arena, part.kernel, .{
            .starts = places,
            .targets = targets,
            .excluded = part.options.excluded,
        }, ahead, control) catch |err| switch (err) {
            error.Stopped, error.NoPath => return null,
            else => return err,
        };
        return result.best().cost;
    }

    /// Go on in the other way to travel from the stations that were noted.
    fn change(self: *Tour, a: Allocator, kernel: anytype, exits: *Exits, control: core.Control) !void {
        const view = self.stations.view;
        for (self.stations.arrivals.items) |arrival| {
            try control.check();
            const incoming = try view.edge(arrival.edge);
            const node: NodeId = @fromBackingInt(incoming.head);
            if (!kernel.allowedNode(try view.node(node))) continue;
            const row = try view.turnRow(node, incoming.cls.opp_local);
            const range = try view.outEdgeRange(node);
            for (range.first..range.end) |index| {
                const id: EdgeId = @fromBackingInt(@as(u32, @intCast(index)));
                const outgoing = try view.edge(id);
                const street = try core.priceEdge(view, kernel, id, outgoing, .forward, .{}, false);
                if (street.cost.cost == std.math.inf(f32)) continue;
                const turn = try core.priceTurn(view, kernel, .{
                    .node = node,
                    .incoming = arrival.edge,
                    .incoming_edge = incoming,
                    .outgoing = id,
                    .outgoing_edge = outgoing,
                    .row = row[outgoing.cls.local],
                }, .{}, .forward, .{});
                const cost = arrival.cost + turn.cost;
                if (cost > self.stations.limit) continue;
                const known = try exits.known.getOrPut(a, id);
                if (known.found_existing and known.value_ptr.cost <= cost) continue;
                known.value_ptr.* = .{ .cost = cost, .from = arrival.edge, .turn = turn };
                try exits.changed.put(a, id, {});
            }
        }
    }

    /// Find the streets of the best trip, from its end to its start. What the
    /// stations cost is known, so each stretch is a search by itself.
    fn trace(self: *Tour, arena: *memory.Arena, walk: anytype, ride: anytype, ahead: anytype, request: Request, control: core.Control) !Found {
        const a = arena.allocator();
        var stretches: std.ArrayList(Stretch) = .empty;
        var to = request.to;
        var on_foot = true;
        var returned = self.best.?.returned;
        const walks = ranked(try self.walks.all(a));
        const rides = ranked(try self.rides.all(a));
        while (true) {
            const path = if (on_foot)
                try endpoints.routeRanked(walk.engine, arena, walk.kernel, if (returned) walks else request.from, to, walk.options, if (stretches.items.len == 0) ahead else walk.aim.unaimed(), control)
            else
                try endpoints.routeRanked(ride.engine, arena, ride.kernel, rides, to, ride.options, try ride.aim.aim(.forward, to.all, control), control);
            if (on_foot and !returned) {
                try stretches.append(a, .{ .segments = path.segments, .ride = false });
                break;
            }
            const exits = if (on_foot) &self.walks else &self.rides;
            const exit = exits.known.get(path.segments[0].edge).?;
            try stretches.append(a, .{ .segments = path.segments, .ride = !on_foot, .turn = exit.turn });
            to = ranked(try a.dupe(endpoints.Candidate, &.{.{ .edge = exit.from, .fraction = 1, .score = 0, .begin_node = false, .end_node = true }}));
            on_foot = !on_foot;
            // A walk to a station started at the place, unless one from
            // another station is cheaper.
            if (on_foot) returned = try self.cameByBike(arena, walk, walks, request.from, to, control);
        }
        std.mem.reverse(Stretch, stretches.items);
        var count: usize = 0;
        for (stretches.items) |stretch| count += stretch.segments.len;
        const segments = try a.alloc(endpoints.Segment, count);
        count = 0;
        for (stretches.items) |stretch| {
            @memcpy(segments[count..][0..stretch.segments.len], stretch.segments);
            count += stretch.segments.len;
        }
        return .{ .stretches = stretches.items, .segments = segments, .cost = self.best.?.cost };
    }

    fn cameByBike(_: *Tour, arena: *memory.Arena, walk: anytype, walks: endpoints.Ranked, from: endpoints.Ranked, to: endpoints.Ranked, control: core.Control) !bool {
        if (walks.all.len == 0) return false;
        const kept = arena.mark();
        defer arena.rewind(kept);
        var least: [2]f32 = @splat(std.math.inf(f32));
        for (&least, [_]endpoints.Ranked{ from, walks }) |*cost, places| {
            const path = endpoints.routeRanked(walk.engine, arena, walk.kernel, places, to, walk.options, walk.aim.unaimed(), control) catch |err|
                if (err == error.NoPath) continue else return err;
            cost.* = path.cost;
        }
        return least[1] < least[0];
    }
};

/// Price the stretches, one after the other.
pub fn price(a: Allocator, view: *const View, walk: anytype, ride: anytype, found: Found, control: core.Control) ![]const legs.Recost.Step {
    const steps = try a.alloc(legs.Recost.Step, found.segments.len);
    const options: legs.Recost.Options = .{ .control = control };
    var first: usize = 0;
    var before: Cost = .{};
    for (found.stretches) |stretch| {
        const own = steps[first..][0..stretch.segments.len];
        const cost = if (stretch.ride)
            try legs.Recost.walk(view, ride, stretch.segments, own, .forward, options)
        else
            try legs.Recost.walk(view, walk, stretch.segments, own, .forward, options);
        before = before.add(stretch.turn);
        for (own) |*step| step.elapsed = before.add(step.elapsed);
        if (first != 0) own[0].transition = stretch.turn;
        before = before.add(cost);
        first += stretch.segments.len;
    }
    return steps;
}
