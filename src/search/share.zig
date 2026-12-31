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
const matrix = @import("matrix.zig");
const multi = @import("multi.zig");
const tripleg = @import("tripleg.zig");
const Recorder = @import("record.zig").Recorder;
const Allocator = std.mem.Allocator;
const EdgeId = graph.format.EdgeId;
const NodeId = graph.format.NodeId;
const View = graph.reader.View;

const Arrival = struct {
    edge: EdgeId,
    cost: f32,
    secs: f32,
    metres: u32,
    /// Where the search came from.
    first: EdgeId,
};

/// Watches a search and notes the stations that it comes to.
pub const Stations = struct {
    a: Allocator,
    view: *const View,
    arrivals: std.ArrayList(Arrival) = .empty,
    /// The least that is left from a node, or null if nothing is known.
    left: ?*const anyopaque = null,
    estimate: *const fn (?*const anyopaque, EdgeId, NodeId, f32) f32 = nothingLeft,
    /// What a search counts the estimates for, see `linearCosts`.
    share: f32 = 1,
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
        if (label.cost + self.share * self.estimate(self.left, label.edgeId(), head, label.cost) > self.limit) {
            self.cut = true;
            return error.Stopped;
        }
        if (self.recorder) |recorder| try recorder.settle(labels, index);
        if ((try self.view.node(head)).attr.type == @backingInt(graph.constants.NodeType.bike_share))
            try self.arrivals.append(self.a, .{ .edge = label.edgeId(), .cost = label.cost, .secs = label.secs, .metres = label.dist_m, .first = firstOf(labels, index) });
    }
};

fn firstOf(labels: []const core.Label, index: u32) EdgeId {
    var at = index;
    while (labels[at].pred != core.no_index) at = labels[at].pred;
    return labels[at].edgeId();
}

fn nothingLeft(_: ?*const anyopaque, _: EdgeId, _: NodeId, _: f32) f32 {
    return 0;
}

/// How a street that leaves a station is come to in the other way to travel.
const Exit = struct {
    cost: f32,
    from: EdgeId,
    turn: Cost,
    /// Whether the stretch before it starts at a station.
    returned: bool,
    /// Of the trip up to here, with the turn.
    trip: Trip,
};

/// What a trip takes, without the scores of its places.
const Trip = struct {
    cost: f32 = 0,
    secs: f32 = 0,
    metres: u32 = 0,

    fn on(self: Trip, cost: f32, secs: f32, metres: u32) Trip {
        return .{ .cost = self.cost + cost, .secs = self.secs + secs, .metres = self.metres +| metres };
    }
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

/// The score of a place on one of its streets.
fn scoreOf(places: []const endpoints.Candidate, edge: EdgeId) f32 {
    var least = std.math.inf(f32);
    for (places) |place| if (place.edge == edge) {
        least = @min(least, place.score);
    };
    return if (least == std.math.inf(f32)) 0 else least;
}

fn ranked(places: []const endpoints.Candidate) endpoints.Ranked {
    return .{ .all = places, .preferred_count = places.len, .ignored_filter = false };
}

const Side = enum { from, to };

/// A search leaves out the streets that end where a trip starts and those that
/// start where it ends. At a station they are the ones where a bicycle can be
/// had or returned at once. Valhalla leaves them out here too, and goes round
/// to the next junction and back.
fn atStation(a: Allocator, view: *const View, places: endpoints.Ranked, comptime side: Side) !endpoints.Ranked {
    const out = try a.dupe(endpoints.Candidate, places.all);
    for (out) |*place| {
        const flag = if (side == .from) &place.end_node else &place.begin_node;
        if (!flag.*) continue;
        const id = if (side == .from) place.edge else try view.oppEdge(place.edge);
        const node: NodeId = @fromBackingInt((try view.edge(id)).head);
        if ((try view.node(node)).attr.type == @backingInt(graph.constants.NodeType.bike_share)) flag.* = false;
    }
    return .{ .all = out, .preferred_count = places.preferred_count, .ignored_filter = places.ignored_filter };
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
    forbid_initial_uturn: bool = false,
    recorder: ?*Recorder = null,
};

/// The least cost of a trip on foot and with bicycles of the stations. `walk`
/// and `ride` are parts as in `park.part`.
pub fn find(arena: *memory.Arena, walk: anytype, ride: anytype, request: Request, control: core.Control) !Found {
    const start = arena.mark();
    return among(arena, walk, ride, request, false, control) catch |err| {
        const filtered = request.from.preferred_count < request.from.all.len or request.to.preferred_count < request.to.all.len;
        // As on foot, a heading or a side only counts if there is a way.
        if (err != error.NoPath or !filtered) return err;
        arena.rewind(start);
        return among(arena, walk, ride, request, true, control);
    };
}

fn among(arena: *memory.Arena, walk: anytype, ride: anytype, asked: Request, filtered: bool, control: core.Control) !Found {
    var request = asked;
    request.from = try atStation(arena.allocator(), walk.engine.view, ranked(asked.from.candidates(filtered)), .from);
    request.to = try atStation(arena.allocator(), walk.engine.view, ranked(asked.to.candidates(filtered)), .to);
    std.debug.assert(walk.engine.watch == null and ride.engine.watch == null);
    const ahead = try walk.aim.aim(.forward, request.to.all, control);
    // What is left of the way may be ridden.
    walk.aim.limitTo(ride.kernel.metreLowerBound());
    const Aimed = @TypeOf(ahead);
    const Left = struct {
        fn estimate(context: ?*const anyopaque, edge: EdgeId, node: NodeId, cost: f32) f32 {
            const aimed: *const Aimed = @ptrCast(@alignCast(context.?));
            return aimed.estimateOn(edge, node, cost);
        }
    };
    const start = arena.mark();
    var limit: f32 = 0;
    for (request.from.all) |candidate| {
        const node: NodeId = @fromBackingInt((try walk.engine.view.edge(candidate.edge)).head);
        limit = @max(limit, ahead.estimate(node));
    }
    limit = 2 * limit + 900;
    const seen = if (request.recorder) |recorder| recorder.events.items.len else 0;
    defer if (request.recorder) |recorder| {
        recorder.on_foot = false;
    };
    while (true) : (arena.rewind(start)) {
        if (request.recorder) |recorder| {
            recorder.events.shrinkRetainingCapacity(seen);
            recorder.on_foot = true;
        }
        var tour: Tour = .{ .stations = .{ .a = arena.allocator(), .view = walk.engine.view, .left = &ahead, .estimate = Left.estimate, .limit = limit, .recorder = request.recorder } };
        const targets = try endpoints.Targets.init(arena.allocator(), request.to.all, .forward, control);
        try tour.explore(arena, walk, ride, ahead, request, &targets, control);
        // If no search stopped early, nothing is cheaper.
        if (tour.best) |best| if (best.cost <= limit or !tour.stations.cut) return tour.trace(arena, walk, ride, ahead, request, control);
        if (!tour.stations.cut) return error.NoPath;
        limit = if (tour.best) |best| best.cost else 2 * limit;
    }
}

const Best = struct {
    cost: f32,
    /// Whether the last stretch starts at a station.
    returned: bool,
};

/// Where a search came from.
const Before = union(enum) { places: []const endpoints.Candidate, stations: *const Exits };

const Tour = struct {
    stations: Stations,
    walks: Exits = .{},
    rides: Exits = .{},
    best: ?Best = null,

    fn explore(self: *Tour, arena: *memory.Arena, walk: anytype, ride: anytype, ahead: anytype, request: Request, targets: *const endpoints.Targets, control: core.Control) !void {
        const a = arena.allocator();
        const none: endpoints.Targets = .{};
        var places = try endpoints.starts(a, request.from.all, targets, .forward, control);
        var returned = false;
        while (true) : (returned = true) {
            if (try self.look(arena, walk, places, targets, ahead, request.forbid_initial_uturn and !returned, control)) |cost| {
                if (self.best == null or cost < self.best.?.cost) self.best = .{ .cost = cost, .returned = returned };
                self.stations.limit = @min(self.stations.limit, self.best.?.cost);
            }
            try self.change(a, ride.kernel, &self.rides, if (returned) .{ .stations = &self.walks } else .{ .places = request.from.all }, control);
            if (self.rides.changed.count() == 0) return;
            if (self.stations.recorder) |recorder| recorder.on_foot = false;
            _ = try self.look(arena, ride, try self.rides.starts(a), &none, ride.aim.beside(ahead), false, control);
            if (self.stations.recorder) |recorder| recorder.on_foot = true;
            try self.change(a, walk.kernel, &self.walks, .{ .stations = &self.rides }, control);
            if (self.walks.changed.count() == 0) return;
            places = try self.walks.starts(a);
        }
    }

    /// Search from `places` and return what it costs to come to the target.
    fn look(self: *Tour, arena: *memory.Arena, part: anytype, places: []const endpoints.Candidate, targets: *const endpoints.Targets, ahead: anytype, forbid_initial_uturn: bool, control: core.Control) !?f32 {
        self.stations.arrivals.clearRetainingCapacity();
        self.stations.share = if (core.linearCosts(part.kernel)) |features| features.floor else 1;
        part.engine.watch = .{ .renting = &self.stations };
        defer part.engine.watch = null;
        const result = part.engine.runPartial(arena, part.kernel, .{
            .starts = places,
            .targets = targets,
            .forbid_initial_uturn = forbid_initial_uturn,
            .excluded = part.options.excluded,
        }, ahead, control) catch |err| switch (err) {
            error.Stopped, error.NoPath => return null,
            else => return err,
        };
        return result.best().cost;
    }

    /// Go on in the other way to travel from the stations that were noted.
    fn change(self: *Tour, a: Allocator, kernel: anytype, exits: *Exits, before: Before, control: core.Control) !void {
        const view = self.stations.view;
        for (self.stations.arrivals.items) |arrival| {
            try control.check();
            const incoming = try view.edge(arrival.edge);
            const node: NodeId = @fromBackingInt(incoming.head);
            if (!kernel.allowedNode(try view.node(node))) continue;
            const trip: Trip = switch (before) {
                .stations => |known| known.known.get(arrival.first).?.trip.on(arrival.cost - known.known.get(arrival.first).?.cost, arrival.secs, arrival.metres),
                .places => |places| (Trip{}).on(arrival.cost - scoreOf(places, arrival.first), arrival.secs, arrival.metres),
            };
            const row = try view.turnRow(node, incoming.cls.opp_local);
            const range = try view.outEdgeRange(node);
            for (range.first..range.end) |index| {
                const id: EdgeId = @fromBackingInt(@as(u32, @intCast(index)));
                const outgoing = try view.edge(id);
                const street = try core.priceEdge(view, kernel, id, outgoing, .forward, .{}, false);
                if (street.cost.cost == std.math.inf(f32) or !try core.leadsOver(view, kernel, id)) continue;
                const turn = try core.priceTurn(view, kernel, .{
                    .node = node,
                    .incoming = arrival.edge,
                    .incoming_edge = incoming,
                    .outgoing = id,
                    .outgoing_edge = outgoing,
                    .row = row[outgoing.cls.local],
                }, .{}, .forward, .{});
                const cost = arrival.cost + turn.cost;
                if (cost > self.stations.limit) {
                    self.stations.cut = true;
                    continue;
                }
                const known = try exits.known.getOrPut(a, id);
                if (known.found_existing and known.value_ptr.cost <= cost) continue;
                known.value_ptr.* = .{ .cost = cost, .from = arrival.edge, .turn = turn, .returned = before == .stations, .trip = trip.on(turn.cost, turn.secs, 0) };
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
            var options = walk.options;
            options.forbid_initial_uturn = request.forbid_initial_uturn and !returned;
            const path = if (on_foot)
                try endpoints.routeRanked(walk.engine, arena, walk.kernel, if (returned) walks else request.from, to, options, if (stretches.items.len == 0) ahead else walk.aim.unaimed(), control)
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
            returned = exit.returned;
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

/// One row of a matrix. The stations are searched once for all targets, and
/// each target then takes two walks: the whole way, and from the stations.
pub const Row = struct {
    from: endpoints.Ranked,
    /// Null where no street leads.
    to: []const ?endpoints.Ranked,
    /// The straight line to the farthest target.
    metres: f32,
    recorder: ?*Recorder = null,
};

pub fn fill(arena: *memory.Arena, walk: anytype, ride: anytype, row: Row, cells: []matrix.Cell, control: core.Control) !void {
    std.debug.assert(row.to.len == cells.len);
    const start = arena.mark();
    const a = arena.allocator();
    const State = struct { done: bool, total: f32 = std.math.inf(f32) };
    const states = try a.alloc(State, cells.len);
    for (row.to, states) |to, *state| state.* = .{ .done = to == null };
    @memset(cells, .{});
    defer arena.rewind(start);
    const from = try atStation(a, walk.engine.view, ranked(row.from.candidates(false)), .from);
    const targets = try a.alloc(?endpoints.Ranked, row.to.len);
    for (row.to, targets) |to, *target| target.* = if (to) |places| try atStation(a, walk.engine.view, ranked(places.candidates(false)), .to) else null;
    {
        const room = arena.mark();
        for (targets, states, cells) |to, *state, *cell| if (!state.done) {
            arena.rewind(room);
            const places = to.?.all;
            const path = try finish(arena, walk, from, ranked(places), row.recorder, control) orelse continue;
            state.total = path.cost;
            cell.* = cellOf(path, .{}, scoreOf(from.all, path.segments[0].edge), places);
        };
        arena.rewind(room);
    }
    const none: endpoints.Targets = .{};
    const ahead = walk.aim.unaimed();
    const room = arena.mark();
    var limit = 900 + 2 * row.metres * @min(walk.kernel.metreLowerBound(), ride.kernel.metreLowerBound());
    while (true) : (arena.rewind(room)) {
        var tour: Tour = .{ .stations = .{ .a = arena.allocator(), .view = walk.engine.view, .limit = limit, .recorder = row.recorder } };
        if (row.recorder) |recorder| recorder.on_foot = true;
        try tour.explore(arena, walk, ride, ahead, .{ .from = from, .to = undefined }, &none, control);
        const stations = ranked(try tour.walks.all(arena.allocator()));
        const each = arena.mark();
        var next: f32 = 0;
        for (targets, states, cells) |to, *state, *cell| if (!state.done) {
            arena.rewind(each);
            const places = to.?.all;
            if (stations.all.len != 0) if (try finish(arena, walk, stations, ranked(places), row.recorder, control)) |path| if (path.cost < state.total) {
                const exit = tour.walks.known.get(path.segments[0].edge).?;
                state.total = path.cost;
                cell.* = cellOf(path, exit.trip, exit.cost, places);
            };
            // A trip over a station that was not reached costs more.
            state.done = state.total <= limit or !tour.stations.cut;
            if (!state.done) next = @max(next, if (cell.found) state.total else 2 * limit);
        };
        if (next == 0) break;
        limit = next;
    }
    // A heading or a side that leaves no way does not count.
    for (row.to, cells) |target, *cell| {
        const to = target orelse continue;
        if (cell.found or (row.from.preferred_count == row.from.all.len and to.preferred_count == to.all.len)) continue;
        arena.rewind(room);
        const found = find(arena, walk, ride, .{ .from = row.from, .to = to, .recorder = row.recorder }, control) catch |err| if (err == error.NoPath) continue else return err;
        const steps = try price(arena.allocator(), walk.engine.view, walk.kernel, ride.kernel, found, control);
        const last = steps[steps.len - 1].elapsed;
        var metres: f64 = 0;
        for (steps) |step| metres += step.length_m;
        cell.* = .{ .found = true, .cost = last.cost, .secs = last.secs, .metres = @intFromFloat(@round(metres)), .begin = found.segments[0].edge, .end = found.segments[found.segments.len - 1].edge };
    }
}

fn finish(arena: *memory.Arena, walk: anytype, from: endpoints.Ranked, to: endpoints.Ranked, recorder: ?*Recorder, control: core.Control) !?endpoints.Path {
    if (recorder) |watching| {
        watching.on_foot = true;
        walk.engine.watch = .{ .recording = watching };
    }
    defer {
        if (recorder) |watching| watching.on_foot = false;
        walk.engine.watch = null;
    }
    return endpoints.routeRanked(walk.engine, arena, walk.kernel, from, to, walk.options, try walk.aim.aim(.forward, to.all, control), control) catch |err|
        if (err == error.NoPath) null else err;
}

/// `known` is the cost that the search started with.
fn cellOf(path: endpoints.Path, before: Trip, known: f32, places: []const endpoints.Candidate) matrix.Cell {
    const last = path.segments[path.segments.len - 1].edge;
    const trip = before.on(path.cost - known - scoreOf(places, last), path.secs, path.distance);
    return .{ .found = true, .cost = trip.cost, .secs = trip.secs, .metres = trip.metres, .begin = path.segments[0].edge, .end = last };
}

/// Trips between the stops of a request, for `multi.route`.
pub fn Engine(comptime Walk: type, comptime Ride: type) type {
    return struct {
        view: *const View,
        walk: Walk,
        ride: Ride,
        recorder: ?*Recorder = null,
        /// One for the way from each stop to the next.
        pairs: []Pair,

        pub fn routePair(self: *@This(), arena: *memory.Arena, index: usize, from: endpoints.Ranked, to: endpoints.Ranked, options: endpoints.Options, control: core.Control) !endpoints.Path {
            const found = try find(arena, self.walk, self.ride, .{
                .from = from,
                .to = to,
                .forbid_initial_uturn = options.forbid_initial_uturn,
                .recorder = self.recorder,
            }, control);
            const steps = try price(arena.allocator(), self.view, self.walk.kernel, self.ride.kernel, found, control);
            self.pairs[index] = .{ .found = found, .steps = steps };
            return .{
                .segments = found.segments,
                .cost = found.cost,
                .secs = steps[steps.len - 1].elapsed.secs,
                .distance = 0,
                .ignored_filter = .{ from.ignored_filter, to.ignored_filter },
                .retried = false,
                .settled = 0,
            };
        }
    };
}

pub const Pair = struct {
    found: Found,
    steps: []const legs.Recost.Step,
};

/// The prices of trips that were found, for `legs.build`.
pub const Prices = struct {
    pairs: []const Pair,

    /// Where the streets of a pair are in a leg. `multi.route` leaves out a
    /// street at a stop that is only there to turn into the next one.
    const Part = struct { pair: *const Pair, first: usize, count: usize, skipped: usize };

    fn part(self: Prices, leg: multi.Leg, index: usize, first: usize) Part {
        const pair = &self.pairs[index];
        var count: usize = 0;
        for (leg.segment_contexts[first..]) |context| {
            if (context.pair != index) break;
            count += 1;
        }
        const skipped = count != 0 and !std.meta.eql(leg.segments[first], pair.found.segments[0]);
        return .{ .pair = pair, .first = first, .count = count, .skipped = @intFromBool(skipped) };
    }

    pub fn legSteps(self: Prices, a: Allocator, leg: multi.Leg) ![]const legs.Recost.Step {
        const out = try a.alloc(legs.Recost.Step, leg.segments.len);
        var before: Cost = .{};
        var carried: ?Cost = null;
        var first: usize = 0;
        for (leg.origin..leg.destination) |index| {
            const here = self.part(leg, index, first);
            const steps = here.pair.steps;
            for (out[first..][0..here.count], steps[here.skipped..][0..here.count]) |*to, step| {
                to.* = step;
                to.elapsed = before.add(step.elapsed);
            }
            if (here.count != 0) {
                // The way into the street belongs to the trip before.
                if (carried) |turn| out[first].transition = turn;
                const end = here.skipped + here.count;
                carried = if (end < steps.len) steps[end].transition else null;
            }
            before = before.add(steps[steps.len - 1].elapsed);
            first += here.count;
        }
        if (first != out.len) return error.InvalidRoute;
        return out;
    }

    /// Where a leg goes on by bicycle, and where on foot.
    pub fn changes(self: Prices, a: Allocator, leg: multi.Leg, walk: tripleg.Travel, ride: tripleg.Travel) ![]const tripleg.Change {
        var out: std.ArrayList(tripleg.Change) = .empty;
        var first: usize = 0;
        for (leg.origin..leg.destination) |index| {
            const here = self.part(leg, index, first);
            var passed: usize = 0;
            for (here.pair.found.stretches) |stretch| {
                try out.append(a, .{ .from = first + (passed -| here.skipped), .travel = if (stretch.ride) ride else walk });
                passed += stretch.segments.len;
            }
            first += here.count;
        }
        return out.items;
    }
};
