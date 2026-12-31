//! Finds a line location of OpenLR on our graph. The sender has another map,
//! so every point may lie on several streets. A chain of streets, one for each
//! point, is rated by how well they fit the points and by how well the ways
//! between them have the length that the sender measured.
const std = @import("std");
const io = @import("../infra/io.zig");
const geo = @import("../geo/root.zig");
const graph = @import("../graph/root.zig");
const constants = graph.constants;
const snap = @import("../snap/search.zig");
const openlr = @import("openlr.zig");
const Allocator = std.mem.Allocator;
const EdgeId = graph.format.EdgeId;
const NodeId = graph.format.NodeId;
const View = graph.reader.View;

pub const Options = struct {
    /// How far a street may be from its point.
    radius_m: u32 = 50,
    /// Streets to try for each point.
    streets: usize = 8,
    /// Between the bearing of a point and that of a street.
    most_degrees: f64 = 60,
    /// A way may be longer or shorter than the sender says by this share of
    /// it, and by `slack_m` where that is more.
    share: f64 = 0.25,
    slack_m: f64 = 100,
    /// How many classes below the lowest one of the sender a street may be.
    class_slack: u8 = 3,
    /// A chain that is rated worse is no match. In metres, per point.
    worst: f64 = 120,
};

/// What a mismatch counts for, in metres that the street would be further away.
const metres_per_degree = 0.7;
const metres_per_class = 10;
const metres_per_form = 15;
/// For each metre that a way is longer or shorter than it should be.
const per_metre = 0.25;

/// A street, or the part of it from `begin` to `end`.
pub const Piece = struct {
    edge: EdgeId,
    begin: f32 = 0,
    end: f32 = 1,
};

pub const Failure = enum {
    /// A point has no street near it that looks like its own.
    no_street,
    /// No way between two points has the right length.
    no_way,
    /// The streets that were found are too unlike the ones of the sender.
    doubtful,
    /// The offsets leave nothing of the line.
    empty,
};

pub const Match = union(enum) { pieces: []const Piece, failure: Failure };

const vehicles: snap.Access = .{ .mask = .{ .auto = true } };

const Street = struct {
    edge: snap.DirectedEdge,
    along: f64,
    metres: f64,
    rating: f64,

    fn before(_: void, a: Street, b: Street) bool {
        if (a.rating != b.rating) return a.rating < b.rating;
        return @backingInt(a.edge.id) < @backingInt(b.edge.id);
    }
};

/// Everything is allocated in `arena`, also what is only needed for a while.
pub fn match(arena: Allocator, view: *const View, line: openlr.Line, options: Options, deadline: io.Deadline) !Match {
    const points = line.points;
    if (points.len < 2) return error.InvalidOpenLr;
    const choices = try arena.alloc([]const Street, points.len);
    for (points, choices, 0..) |point, *streets, i| {
        streets.* = try streetsAt(arena, view, point, i + 1 == points.len, options, deadline);
        if (streets.len == 0) return .{ .failure = .no_street };
    }

    // The best chain that ends with each street of the point at hand.
    const Chain = struct { rating: f64, before: u32 = 0, way: []const EdgeId = &.{} };
    const chains = try arena.alloc([]Chain, points.len);
    chains[0] = try arena.alloc(Chain, choices[0].len);
    for (choices[0], chains[0]) |street, *chain| chain.* = .{ .rating = street.rating };
    for (points[0 .. points.len - 1], 0..) |point, i| {
        const next = choices[i + 1];
        chains[i + 1] = try arena.alloc(Chain, next.len);
        @memset(chains[i + 1], .{ .rating = std.math.inf(f64) });
        const slack = @max(options.slack_m, options.share * point.metres);
        for (choices[i], chains[i], 0..) |from, chain, index| {
            if (chain.rating == std.math.inf(f64)) continue;
            const ways = try waysFrom(arena, view, from, next, point.metres + slack, @as(u8, point.lowest_class) + options.class_slack, deadline);
            for (ways, next, chains[i + 1]) |way, to, *best| {
                const found = way orelse continue;
                const off = @abs(found.metres - point.metres);
                if (off > slack) continue;
                // The length is only known to half an interval.
                const rating = chain.rating + to.rating + per_metre * @max(0, off - openlr.interval_m * 0.5);
                if (rating < best.rating) best.* = .{ .rating = rating, .before = @intCast(index), .way = found.edges };
            }
        }
    }

    const ends = chains[points.len - 1];
    var last: usize = 0;
    for (ends, 0..) |chain, i| if (chain.rating < ends[last].rating) {
        last = i;
    };
    if (ends[last].rating == std.math.inf(f64)) return .{ .failure = .no_way };
    if (ends[last].rating > options.worst * @as(f64, @floatFromInt(points.len))) return .{ .failure = .doubtful };

    const picked = try arena.alloc(u32, points.len);
    var pick: u32 = @intCast(last);
    var i = points.len;
    while (i > 0) {
        i -= 1;
        picked[i] = pick;
        pick = chains[i][pick].before;
    }
    var pieces: std.ArrayList(Piece) = .empty;
    var first_metres: f64 = 0;
    var last_metres: f64 = 0;
    for (1..points.len) |to| {
        const a = choices[to - 1][picked[to - 1]];
        const b = choices[to][picked[to]];
        const metres = try addWay(arena, view, &pieces, a, chains[to][picked[to]].way, b);
        if (to == 1) first_metres = metres;
        if (to + 1 == points.len) last_metres = metres;
    }
    try trim(view, &pieces, line.start.along(first_metres), .start);
    try trim(view, &pieces, line.end.along(last_metres), .end);
    if (pieces.items.len == 0) return .{ .failure = .empty };
    return .{ .pieces = pieces.items };
}

/// The streets that may be the one of a point, the best first.
fn streetsAt(arena: Allocator, view: *const View, point: openlr.Point, arrives: bool, options: Options, deadline: io.Deadline) ![]const Street {
    const near = try snap.search(view, arena, .{
        .lat = point.at.lat,
        .lng = point.at.lng,
        .radius = options.radius_m,
        .search_cutoff = options.radius_m,
        .minimum_reachability = 0,
    }, .{ .max_radius = options.radius_m }, vehicles, deadline);
    var streets: std.ArrayList(Street) = .empty;
    for (near.edges) |candidate| {
        const edge: snap.DirectedEdge = try .read(view, candidate.id);
        const length: f64 = @floatFromInt(edge.hot.geom.len_m);
        const along: f64 = candidate.percent_along;
        // The line leaves here, or it arrives here.
        if ((if (arrives) along else 1 - along) * length < 1) continue;
        const turned = angleBetween(try bearingAt(arena, edge, along, arrives, deadline), point.bearing);
        if (turned > options.most_degrees) continue;
        const class: f64 = @floatFromInt(@min(edge.class.category.road_class, 7));
        const other_class = @abs(class - @as(f64, @floatFromInt(point.class)));
        const other_form = !fits(edge.class.*, point.form);
        try streets.append(arena, .{
            .edge = edge,
            .along = along,
            .metres = along * length,
            .rating = candidate.distance + metres_per_degree * turned + metres_per_class * other_class + @as(f64, if (other_form) metres_per_form else 0),
        });
    }
    std.mem.sortUnstable(Street, streets.items, {}, Street.before);
    return streets.items[0..@min(streets.items.len, options.streets)];
}

/// Maps do not agree on whether the lanes of a street are apart, so only a
/// clear difference counts.
fn fits(class: graph.class_table.EdgeClass, form: openlr.FormOfWay) bool {
    const use = class.category.use;
    const slip = use == @backingInt(constants.Use.ramp) or use == @backingInt(constants.Use.turn_channel);
    return switch (form) {
        .undefined, .other, .traffic_square => true,
        .motorway => !slip and class.category.road_class <= @backingInt(constants.RoadClass.trunk),
        .multiple_carriageway, .single_carriageway => !slip and !class.flags.roundabout,
        .roundabout => class.flags.roundabout,
        .slip_road => slip,
    };
}

fn angleBetween(a: f64, b: f64) f64 {
    const difference = @mod(a - b, 360);
    return @min(difference, 360 - difference);
}

/// From a place on a street 20 metres on, or back where the line arrives.
fn bearingAt(arena: Allocator, edge: snap.DirectedEdge, along: f64, back: bool, deadline: io.Deadline) !f64 {
    const view = edge.graph_view;
    const shape = try view.shapeWithDeadline(edge.id, arena, deadline);
    var total: f64 = 0;
    for (shape[0 .. shape.len - 1], shape[1..]) |a, b| total += a.toPoint().distance(b.toPoint());
    const from = along * total;
    return placeAt(shape, from).heading(placeAt(shape, if (back) @max(0, from - openlr.bearing_m) else @min(total, from + openlr.bearing_m)));
}

fn placeAt(shape: []const graph.format.Coordinate, metres: f64) geo.PointLL {
    var rest = metres;
    for (shape[0 .. shape.len - 1], shape[1..]) |a, b| {
        const length = a.toPoint().distance(b.toPoint());
        if (rest <= length and length > 0) return a.toPoint().pointAlongSegment(b.toPoint(), rest / length);
        rest -= length;
    }
    return shape[shape.len - 1].toPoint();
}

const Way = struct {
    metres: f64,
    /// Between the two streets, without them.
    edges: []const EdgeId = &.{},
    /// It stays on one street.
    same: bool = false,
};

const Label = struct { metres: u32, edge: ?EdgeId, before: u32, node: NodeId };
const Open = struct {
    metres: u32,
    label: u32,

    fn order(_: void, a: Open, b: Open) std.math.Order {
        const by_metres = std.math.order(a.metres, b.metres);
        return if (by_metres == .eq) std.math.order(a.label, b.label) else by_metres;
    }
};

/// The shortest way to each of the streets, no longer than `most`.
fn waysFrom(arena: Allocator, view: *const View, from: Street, to: []const Street, most: f64, lowest_class: u8, deadline: io.Deadline) ![]const ?Way {
    const ways = try arena.alloc(?Way, to.len);
    @memset(ways, null);
    var missing: usize = 0;
    for (to, ways) |street, *way| {
        if (street.edge.id == from.edge.id and street.along >= from.along) {
            way.* = .{ .metres = street.metres - from.metres, .same = true };
        } else missing += 1;
    }
    const rest = @as(f64, @floatFromInt(from.edge.hot.geom.len_m)) - from.metres;
    if (missing == 0 or rest > most) return ways;
    const budget: u32 = @intFromFloat(most - rest);

    var labels: std.ArrayList(Label) = .empty;
    var queue: std.PriorityQueue(Open, void, Open.order) = .initContext({});
    var seen: std.AutoHashMapUnmanaged(NodeId, void) = .empty;
    try labels.append(arena, .{ .metres = 0, .edge = null, .before = 0, .node = @fromBackingInt(from.edge.hot.head) });
    try queue.push(arena, .{ .metres = 0, .label = 0 });
    var steps: usize = 0;
    while (queue.pop()) |open| : (steps += 1) {
        if (steps % 256 == 0 and deadline.expired()) return error.DeadlineExceeded;
        const label = labels.items[open.label];
        if ((try seen.getOrPut(arena, label.node)).found_existing) continue;
        const arrived = label.edge orelse from.edge.id;
        const range = try view.outEdgeRange(label.node);
        for (range.first..range.end) |index| {
            const id: EdgeId = @fromBackingInt(@as(u32, @intCast(index)));
            // Nobody turns round on the way.
            if (id == try view.oppEdge(arrived)) continue;
            for (to, ways) |street, *way| {
                if (way.* != null or street.edge.id != id) continue;
                way.* = .{ .metres = rest + @as(f64, @floatFromInt(label.metres)) + street.metres, .edges = try trace(arena, labels.items, open.label) };
                missing -= 1;
            }
            const edge: snap.DirectedEdge = try .read(view, id);
            if (edge.class.category.road_class > lowest_class or !vehicles.allowed(edge)) continue;
            const metres = label.metres +| edge.hot.geom.len_m;
            const head: NodeId = @fromBackingInt(edge.hot.head);
            if (metres > budget or seen.contains(head)) continue;
            try labels.append(arena, .{ .metres = metres, .edge = id, .before = open.label, .node = head });
            try queue.push(arena, .{ .metres = metres, .label = @intCast(labels.items.len - 1) });
        }
        if (missing == 0) break;
    }
    return ways;
}

fn trace(arena: Allocator, labels: []const Label, end: u32) ![]const EdgeId {
    var count: usize = 0;
    var at = end;
    while (labels[at].edge != null) : (at = labels[at].before) count += 1;
    const edges = try arena.alloc(EdgeId, count);
    at = end;
    while (labels[at].edge) |edge| : (at = labels[at].before) {
        count -= 1;
        edges[count] = edge;
    }
    return edges;
}

/// Returns how long the way is.
fn addWay(arena: Allocator, view: *const View, pieces: *std.ArrayList(Piece), from: Street, between: []const EdgeId, to: Street) !f64 {
    if (from.edge.id == to.edge.id and between.len == 0 and to.along >= from.along) {
        try add(arena, pieces, .{ .edge = to.edge.id, .begin = @floatCast(from.along), .end = @floatCast(to.along) });
        return to.metres - from.metres;
    }
    var metres = @as(f64, @floatFromInt(from.edge.hot.geom.len_m)) - from.metres + to.metres;
    try add(arena, pieces, .{ .edge = from.edge.id, .begin = @floatCast(from.along) });
    for (between) |edge| {
        metres += @floatFromInt((try view.edge(edge)).geom.len_m);
        try add(arena, pieces, .{ .edge = edge });
    }
    try add(arena, pieces, .{ .edge = to.edge.id, .end = @floatCast(to.along) });
    return metres;
}

fn add(arena: Allocator, pieces: *std.ArrayList(Piece), piece: Piece) !void {
    // Two ways meet at a point in the middle of a street.
    if (pieces.items.len != 0) {
        const last = &pieces.items[pieces.items.len - 1];
        if (last.edge == piece.edge and last.end == piece.begin) {
            last.end = piece.end;
            return;
        }
    }
    if (piece.end > piece.begin) try pieces.append(arena, piece);
}

fn trim(view: *const View, pieces: *std.ArrayList(Piece), metres: f64, comptime side: enum { start, end }) !void {
    var rest = metres;
    while (pieces.items.len != 0) {
        const piece = &pieces.items[if (side == .start) 0 else pieces.items.len - 1];
        const length: f64 = @floatFromInt((try view.edge(piece.edge)).geom.len_m);
        const covered = (piece.end - piece.begin) * length;
        // Less than half a metre of a street is a matter of rounding.
        if (rest + 0.5 < covered) {
            const share: f32 = @floatCast(rest / length);
            if (side == .start) piece.begin += share else piece.end -= share;
            return;
        }
        rest = @max(0, rest - covered);
        _ = if (side == .start) pieces.orderedRemove(0) else pieces.pop();
    }
}
