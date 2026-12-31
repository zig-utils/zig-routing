// Ported from src/thor/multimodal_astar.cc (Valhalla 3.9.3).
//! Drive to a car park and walk on from there.
//!
//! Valhalla looks for both parts in one search. Here a search on foot goes
//! back from the destination first and prices the walk from every car park
//! around it. The drive is then an ordinary route to all of them at once, each
//! with its walk as an extra cost at the end. That finds the lowest cost of
//! both parts together.
const std = @import("std");
const geo = @import("../geo/root.zig");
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

/// A way to come to a car park by car.
const Arrival = struct {
    edge: EdgeId,
    /// What it costs to walk on from here by each street of the car park, before
    /// the walk along it.
    turns: []const Cost,
    /// The cost of the best walk so far, and the street that it begins with.
    walk: f32 = std.math.inf(f32),
    first: u32 = 0,
    /// The destination is at the car park.
    here: ?endpoints.Candidate = null,
};

const Spot = struct { first: u32, count: u32 };

/// Watches the search that walks back from the destination.
pub const Walks = struct {
    view: *const View,
    arrivals: []Arrival,
    spots: std.AutoHashMapUnmanaged(NodeId, Spot),
    /// Where to stop in any case.
    limit: f32 = 0,
    /// No walk of a higher cost is of use to anyone.
    enough: f32 = std.math.inf(f32),
    /// Whether the search stopped at the limit.
    cut: bool = false,
    recorder: ?*Recorder = null,

    pub fn begin(self: *Walks, direction: core.Direction) void {
        if (self.recorder) |recorder| recorder.begin(direction);
    }

    /// Labels come in the order of their costs.
    pub fn settle(self: *Walks, labels: []const core.Label, cuts: []const core.Cut, index: u32) !void {
        const label = labels[index];
        if (label.cost > self.enough) return error.Stopped;
        if (label.cost > self.limit) {
            self.cut = true;
            return error.Stopped;
        }
        if (self.recorder) |recorder| try recorder.settle(labels, index);
        // A walk that begins on the street does not come from its start.
        if (label.cut(cuts).begin != 0) return;
        const edge = try self.view.edge(label.edgeId());
        const spot = self.spots.get(@fromBackingInt((try self.view.edge(try self.view.oppEdge(label.edgeId()))).head)) orelse return;
        for (self.arrivals[spot.first..][0..spot.count]) |*arrival| offer(arrival, edge.cls.local, label.cost, null);
        self.enough = 0;
        for (self.arrivals) |arrival| self.enough = @max(self.enough, arrival.walk);
    }
};

fn offer(arrival: *Arrival, exit: u32, cost: f32, here: ?endpoints.Candidate) void {
    const total = arrival.turns[exit].cost + cost;
    if (total < arrival.walk) {
        arrival.walk = total;
        arrival.first = exit;
        arrival.here = here;
    }
}

pub const Found = struct {
    /// The drive, then the walk.
    segments: []const endpoints.Segment,
    /// How many of them are the drive.
    driven: usize,
    /// From the car into the first street on foot.
    turn: Cost,
    /// With the scores of both places.
    cost: f32,
};

pub const Request = struct {
    from: endpoints.Ranked,
    to: endpoints.Ranked,
    /// Car parks farther away than so many metres from here do not count.
    center: geo.PointLL,
    metres: f32,
    recorder: ?*Recorder = null,
};

/// One of the two parts. `engine` is a `core.Search` and `aim` a guide for
/// it. Their memory must not be the arena of the request, but both guides may
/// share theirs.
pub fn Part(comptime Engine: type, comptime Kernel: type, comptime Aim: type) type {
    return struct { engine: *Engine, kernel: Kernel, aim: *Aim, options: endpoints.Options };
}

pub fn part(engine: anytype, kernel: anytype, aim: anytype, options: endpoints.Options) Part(@typeInfo(@TypeOf(engine)).pointer.child, @TypeOf(kernel), @typeInfo(@TypeOf(aim)).pointer.child) {
    return .{ .engine = engine, .kernel = kernel, .aim = aim, .options = options };
}

pub fn find(arena: *memory.Arena, drive: anytype, walk: anytype, request: Request, control: core.Control) !Found {
    const a = arena.allocator();
    const view = drive.engine.view;
    std.debug.assert(walk.engine.watch == null);
    var walks = try around(a, view, drive.kernel, walk.kernel, request, control);
    if (walks.arrivals.len == 0) return error.NoPath;

    // The least that a walk from the edge of the circle can cost, and more.
    walks.limit = @max(60, 2 * request.metres * walk.kernel.metreLowerBound());
    const empty = arena.mark();
    const best = while (true) {
        try back(arena, walk, &walks, request, control);
        arena.rewind(empty);
        const found = try driveTo(arena, drive, request.from, walks.arrivals, null, control);
        if (!walks.cut) break found orelse return error.NoPath;
        // The walks from the other car parks cost more than the limit. They are
        // only worth it where the drive is that much shorter.
        const kept = arena.mark();
        const other = try driveTo(arena, drive, request.from, walks.arrivals, walks.limit, control) orelse
            break found orelse return error.NoPath;
        arena.rewind(kept);
        if (found) |path| {
            if (path.cost <= other.cost + walks.limit) break path;
            walks.limit = @max(walks.limit, path.cost - other.cost);
        }
        walks.limit *= 2;
        arena.rewind(empty);
    };

    const last = best.segments[best.segments.len - 1].edge;
    const arrival = for (walks.arrivals) |arrival| {
        if (arrival.edge == last) break arrival;
    } else unreachable;
    const node: NodeId = @fromBackingInt((try view.edge(last)).head);
    const exit: EdgeId = @fromBackingInt((try view.outEdgeRange(node)).first + arrival.first);
    const to: endpoints.Ranked = if (arrival.here) |place| .{ .all = try a.dupe(endpoints.Candidate, &.{place}), .preferred_count = 1, .ignored_filter = false } else request.to;
    const onward = try endpoints.routeRanked(walk.engine, arena, walk.kernel, .{
        .all = &.{.{ .edge = exit, .fraction = 0, .score = 0, .begin_node = true, .end_node = false }},
        .preferred_count = 1,
        .ignored_filter = false,
    }, to, walk.options, try walk.aim.aim(.forward, to.all, control), control);
    return .{
        .segments = try std.mem.concat(a, endpoints.Segment, &.{ best.segments, onward.segments }),
        .driven = best.segments.len,
        .turn = arrival.turns[arrival.first],
        .cost = best.cost,
    };
}

/// Price the walks up to the limit.
fn back(arena: *memory.Arena, walk: anytype, walks: *Walks, request: Request, control: core.Control) !void {
    const view = walk.engine.view;
    walks.cut = false;
    walks.enough = std.math.inf(f32);
    for (walks.arrivals) |*arrival| {
        arrival.walk = std.math.inf(f32);
        const node: NodeId = @fromBackingInt((try view.edge(arrival.edge)).head);
        const exits = try view.outEdgeRange(node);
        for (request.to.candidates(false)) |place| {
            const edge = @backingInt(place.edge);
            if (place.begin_node and edge >= exits.first and edge < exits.end) offer(arrival, edge - exits.first, place.score, place);
        }
    }
    if (request.recorder) |recorder| recorder.on_foot = true;
    defer if (request.recorder) |recorder| {
        recorder.on_foot = false;
    };
    walk.engine.watch = .{ .walking = walks };
    defer walk.engine.watch = null;
    const nowhere: endpoints.Targets = .{};
    const starts = try endpoints.starts(arena.allocator(), request.to.candidates(false), &nowhere, .reverse, control);
    _ = walk.engine.runPartial(arena, walk.kernel, .{
        .starts = starts,
        .targets = &nowhere,
        .direction = .reverse,
        .excluded = walk.options.excluded,
    }, walk.aim.unaimed(), control) catch |err| switch (err) {
        error.Stopped, error.NoPath => {},
        else => return err,
    };
}

/// The drive with the least cost to a car park that a walk is known from, or
/// without the walks to one whose walk costs more than `beyond`.
fn driveTo(arena: *memory.Arena, drive: anytype, from: endpoints.Ranked, arrivals: []const Arrival, beyond: ?f32, control: core.Control) !?endpoints.Path {
    const goals = try arena.allocator().alloc(endpoints.Candidate, arrivals.len);
    var count: usize = 0;
    for (arrivals) |arrival| {
        if (if (beyond) |limit| arrival.walk <= limit else arrival.walk == std.math.inf(f32)) continue;
        goals[count] = .{ .edge = arrival.edge, .fraction = 1, .score = if (beyond == null) arrival.walk else 0, .begin_node = false, .end_node = true };
        count += 1;
    }
    if (count == 0) return null;
    const to: endpoints.Ranked = .{ .all = goals[0..count], .preferred_count = count, .ignored_filter = false };
    const aimed = try drive.aim.aim(.forward, to.all, control);
    return endpoints.routeRanked(drive.engine, arena, drive.kernel, from, to, drive.options, aimed, control) catch |err|
        if (err == error.NoPath) null else err;
}

/// The car parks near the destination that are open to cars and on foot.
fn around(a: Allocator, view: *const View, drive: anytype, walk: anytype, request: Request, control: core.Control) !Walks {
    const spatial = view.spatial_index orelse return error.MissingSnapData;
    const near: geo.DistanceApproximator = .init(request.center);
    const up = request.metres / geo.constants.meters_per_degree_lat;
    const across = request.metres / near.m_per_lng_degree;
    var arrivals: std.ArrayList(Arrival) = .empty;
    var spots: std.AutoHashMapUnmanaged(NodeId, Spot) = .empty;
    var cells = spatial.cellsInBox(
        .init(@max(-180, request.center.lng - across), @max(-90, request.center.lat - up)),
        .init(@min(180, request.center.lng + across), @min(90, request.center.lat + up)),
    );
    var i: usize = 0;
    while (try cells.next(control.deadline)) |cell| {
        var edges = cell.edges();
        while (try edges.next()) |id| : (i += 1) {
            if (i % 256 == 0) try control.check();
            for ([_]EdgeId{ id, try view.oppEdge(id) }) |into| {
                const node: NodeId = @fromBackingInt((try view.edge(into)).head);
                const record = try view.node(node);
                if (record.attr.type != @backingInt(graph.constants.NodeType.parking) or spots.contains(node)) continue;
                if (near.distanceSquared((try view.coordinate(node)).toPoint()) > @as(f64, request.metres) * request.metres) continue;
                if (!drive.allowedNode(record) or !walk.allowedNode(record)) continue;
                const first: u32 = @intCast(arrivals.items.len);
                try arrive(a, view, drive, walk, node, &arrivals, control);
                try spots.put(a, node, .{ .first = first, .count = @intCast(arrivals.items.len - first) });
            }
        }
    }
    return .{ .view = view, .arrivals = arrivals.items, .spots = spots, .recorder = request.recorder };
}

fn arrive(a: Allocator, view: *const View, drive: anytype, walk: anytype, node: NodeId, arrivals: *std.ArrayList(Arrival), control: core.Control) !void {
    const exits = try view.outEdgeRange(node);
    for (exits.first..exits.end) |index| {
        try control.check();
        const into = try view.oppEdge(@fromBackingInt(@as(u32, @intCast(index))));
        const incoming = try view.edge(into);
        const street = try core.priceEdge(view, drive, into, incoming, .forward, .{}, false);
        if (street.cost.cost == std.math.inf(f32) or !try core.leadsOver(view, drive, into)) continue;
        const row = try view.turnRow(node, incoming.cls.opp_local);
        const turns = try a.alloc(Cost, exits.count());
        for (turns, exits.first..) |*turn, exit| {
            const out: EdgeId = @fromBackingInt(@as(u32, @intCast(exit)));
            const outgoing = try view.edge(out);
            turn.* = try core.priceTurn(view, walk, .{
                .node = node,
                .incoming = into,
                .incoming_edge = incoming,
                .outgoing = out,
                .outgoing_edge = outgoing,
                .row = row[outgoing.cls.local],
            }, .{}, .forward, .{});
        }
        try arrivals.append(a, .{ .edge = into, .turns = turns });
    }
}

/// Price both parts, one after the other.
pub fn price(a: Allocator, view: *const View, drive: anytype, walk: anytype, found: Found, control: core.Control) ![]const legs.Recost.Step {
    const steps = try a.alloc(legs.Recost.Step, found.segments.len);
    const options: legs.Recost.Options = .{ .control = control };
    const driven = try legs.Recost.walk(view, drive, found.segments[0..found.driven], steps[0..found.driven], .forward, options);
    const onward = steps[found.driven..];
    _ = try legs.Recost.walk(view, walk, found.segments[found.driven..], onward, .forward, options);
    const before = driven.add(found.turn);
    for (onward) |*step| step.elapsed = before.add(step.elapsed);
    onward[0].transition = found.turn;
    return steps;
}
