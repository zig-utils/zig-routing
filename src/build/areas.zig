//! Ways for walking across an area such as a square. They go in straight
//! lines from one entrance to another and round the corners in between.
//! Valhalla 3.9.3 follows the middle line of an area instead, which bends
//! where nothing is in the way.
//!
//! The lines are a selection: they are enough that no walk from entrance to
//! entrance is much longer than the shortest one inside the area. Where two
//! of them cross there is a junction. All decisions about which side of a
//! line a point is on are made with integers, so they are exact.
const std = @import("std");
const geo = @import("../geo/root.zig");
const math = @import("../geo/build_math.zig");
const io = @import("../infra/io.zig");
const Allocator = std.mem.Allocator;
const Point = geo.FixedLL;

pub const Corner = struct {
    point: Point,
    /// Its index among the entrances, if the boundary can be crossed here.
    entrance: ?u32 = null,
};

/// A way that is mapped already. It counts for how far apart two places are.
pub const Link = struct { from: u32, to: u32, metres: f64 };

pub const Input = struct {
    /// The outer boundary counterclockwise, and then the holes clockwise.
    /// The first corner is not repeated at the end.
    rings: []const []const Corner,
    /// The entrances, and after them the nodes of mapped ways inside.
    places: []const Point,
    entrances: u32,
    links: []const Link = &.{},
};

/// Ends are places, or from `places.len` on the junctions.
pub const Line = struct { from: u32, to: u32, shape: []const Point };

pub const Output = struct {
    junctions: []const Point = &.{},
    lines: []const Line = &.{},
};

/// How much longer than the shortest one a walk may be.
pub const stretch = 1.1;
pub const slack_m = 0.5;
/// With more entrances than that, the others lead along the boundary to the
/// closest ones that are connected across the area.
const max_entrances = 128;
/// With more inner corners than that the boundary is made simpler first.
const max_corners = 1024;
/// Larger areas are not squares, and the integers below hold this much.
const max_span = 1 << 27;

/// Units of 1e-7 degrees from the south-west end of the area.
const Spot = struct { x: i64, y: i64 };

const Area = struct {
    rings: []const []const Spot,
    /// Metres per unit in both directions.
    scale: [2]f64,
    deadline: io.Deadline,

    fn metres(self: Area, a: Spot, b: Spot) f64 {
        const x = @as(f64, @floatFromInt(b.x - a.x)) * self.scale[0];
        const y = @as(f64, @floatFromInt(b.y - a.y)) * self.scale[1];
        return @sqrt(x * x + y * y);
    }

    /// Whether the straight line stays in the area. Its boundary belongs to
    /// it, so a line may touch corners and follow walls.
    fn holds(self: Area, a: Allocator, stops: *std.ArrayList(Spot), p: Spot, q: Spot) !bool {
        stops.clearRetainingCapacity();
        for (self.rings) |ring| {
            var from = ring[ring.len - 1];
            for (ring, 0..) |to, i| {
                defer from = to;
                try checkAt(self.deadline, i);
                const left = side(p, q, from);
                const right = side(p, q, to);
                if (left != 0 and left == right) continue;
                if (left != 0 and right != 0 and side(from, to, p) * side(from, to, q) < 0) return false;
                if (right == 0 and between(p, q, to)) try stops.append(a, to);
            }
        }
        // Between two corners on the line it is either all inside or all
        // outside.
        sortAlong(stops.items, p, q);
        var start = p;
        for (stops.items) |stop| {
            if (!try self.covers(start, stop)) return false;
            start = stop;
        }
        return self.covers(start, q);
    }

    /// Whether the middle of the line is in the area.
    fn covers(self: Area, p: Spot, q: Spot) !bool {
        const middle: Spot = .{ .x = p.x + q.x, .y = p.y + q.y };
        var inside = false;
        for (self.rings) |ring| {
            var from = twice(ring[ring.len - 1]);
            for (ring, 0..) |corner, i| {
                try checkAt(self.deadline, i);
                const to = twice(corner);
                defer from = to;
                const turn = side(from, to, middle);
                if (turn == 0 and within(from, to, middle)) return true;
                if ((from.y > middle.y) == (to.y > middle.y)) continue;
                if ((turn > 0) == (to.y > from.y)) inside = !inside;
            }
        }
        return inside;
    }
};

fn twice(a: Spot) Spot {
    return .{ .x = 2 * a.x, .y = 2 * a.y };
}

/// 1 if `c` is left of the line from `a` to `b`, -1 if right, 0 if on it.
fn side(a: Spot, b: Spot, c: Spot) i2 {
    const turn = (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x);
    return if (turn > 0) 1 else if (turn < 0) -1 else 0;
}

/// Whether a point on the line through both is between them or one of them.
fn within(a: Spot, b: Spot, c: Spot) bool {
    return c.x >= @min(a.x, b.x) and c.x <= @max(a.x, b.x) and c.y >= @min(a.y, b.y) and c.y <= @max(a.y, b.y);
}

fn between(a: Spot, b: Spot, c: Spot) bool {
    return within(a, b, c) and !std.meta.eql(a, c) and !std.meta.eql(b, c);
}

fn along(p: Spot, q: Spot, c: Spot) i64 {
    return (c.x - p.x) * (q.x - p.x) + (c.y - p.y) * (q.y - p.y);
}

fn sortAlong(spots: []Spot, p: Spot, q: Spot) void {
    std.mem.sortUnstable(Spot, spots, [2]Spot{ p, q }, struct {
        fn before(line: [2]Spot, a: Spot, b: Spot) bool {
            const first = along(line[0], line[1], a);
            const second = along(line[0], line[1], b);
            if (first != second) return first < second;
            return if (a.x != b.x) a.x < b.x else a.y < b.y;
        }
    }.before);
}

/// A corner that juts into the area. Shortest walks bend only there.
const Inner = struct { spot: Spot, previous: Spot, next: Spot };

/// Whether a walk past the corner can follow this line. Otherwise it would
/// run into one of the two walls or could cut the corner.
fn touches(corner: Inner, other: Spot) bool {
    return side(other, corner.spot, corner.previous) * side(other, corner.spot, corner.next) >= 0;
}

const Sight = struct { to: u32, metres: f64 };

/// What can be seen from where: the entrances first, then the inner corners.
const Sights = struct {
    spots: []const Spot,
    from: []std.ArrayList(Sight),
    best: []f64,
    previous: []u32,
    done: []bool,

    fn init(a: Allocator, area: Area, entrances: []const Spot, corners: []const Inner) !Sights {
        const count = entrances.len + corners.len;
        const spots = try a.alloc(Spot, count);
        @memcpy(spots[0..entrances.len], entrances);
        for (spots[entrances.len..], corners) |*spot, corner| spot.* = corner.spot;
        const from = try a.alloc(std.ArrayList(Sight), count);
        @memset(from, .empty);
        var stops: std.ArrayList(Spot) = .empty;
        for (spots, 0..) |p, i| for (spots[i + 1 ..], i + 1..) |q, j| {
            if (j % 32 == 0 and area.deadline.expired()) return error.DeadlineExceeded;
            if (std.meta.eql(p, q)) continue;
            if (i >= entrances.len and !touches(corners[i - entrances.len], q)) continue;
            if (j >= entrances.len and !touches(corners[j - entrances.len], p)) continue;
            if (!try area.holds(a, &stops, p, q)) continue;
            const metres = area.metres(p, q);
            try from[i].append(a, .{ .to = @intCast(j), .metres = metres });
            try from[j].append(a, .{ .to = @intCast(i), .metres = metres });
        };
        return .{
            .spots = spots,
            .from = from,
            .best = try a.alloc(f64, count),
            .previous = try a.alloc(u32, count),
            .done = try a.alloc(bool, count),
        };
    }

    /// The shortest walks inside the area from one place to all others.
    fn walk(self: *const Sights, start: u32, deadline: io.Deadline) !void {
        @memset(self.best, std.math.inf(f64));
        @memset(self.done, false);
        self.best[start] = 0;
        self.previous[start] = start;
        for (0..self.spots.len) |_| {
            if (deadline.expired()) return error.DeadlineExceeded;
            var next: ?u32 = null;
            for (self.best, self.done, 0..) |metres, done, i| {
                if (!done and metres < (if (next) |found| self.best[found] else std.math.inf(f64))) next = @intCast(i);
            }
            const here = next orelse return;
            self.done[here] = true;
            for (self.from[here].items) |sight| {
                const metres = self.best[here] + sight.metres;
                if (metres >= self.best[sight.to]) continue;
                self.best[sight.to] = metres;
                self.previous[sight.to] = here;
            }
        }
    }
};

const Piece = struct {
    ends: [2]u32,
    metres: f64,
    /// Mapped ways are not drawn and have no junctions with the new ones.
    mapped: bool = false,
    gone: bool = false,
};

/// The ways that are chosen so far.
const Net = struct {
    a: Allocator,
    area: Area,
    spots: std.ArrayList(Spot) = .empty,
    at: std.AutoHashMapUnmanaged(Spot, u32) = .empty,
    pieces: std.ArrayList(Piece) = .empty,
    from: std.ArrayList(std.ArrayList(u32)) = .empty,
    best: std.ArrayList(f64) = .empty,
    stops: std.ArrayList(Spot) = .empty,
    cuts: std.ArrayList(Spot) = .empty,

    fn add(self: *Net, spot: Spot) !u32 {
        const entry = try self.at.getOrPut(self.a, spot);
        if (!entry.found_existing) {
            entry.value_ptr.* = @intCast(self.spots.items.len);
            try self.spots.append(self.a, spot);
            try self.from.append(self.a, .empty);
        }
        return entry.value_ptr.*;
    }

    fn connect(self: *Net, from: u32, to: u32, metres: ?f64) !void {
        if (from == to) return;
        for (self.from.items[from].items) |id| {
            const piece = self.pieces.items[id];
            if (piece.gone or piece.mapped or metres != null) continue;
            if (piece.ends[0] == to or piece.ends[1] == to) return;
        }
        const id: u32 = @intCast(self.pieces.items.len);
        try self.pieces.append(self.a, .{
            .ends = .{ from, to },
            .metres = metres orelse self.area.metres(self.spots.items[from], self.spots.items[to]),
            .mapped = metres != null,
        });
        try self.from.items[from].append(self.a, id);
        try self.from.items[to].append(self.a, id);
    }

    /// Draw a straight line, with junctions where it meets others.
    fn draw(self: *Net, p: Spot, q: Spot) !void {
        self.stops.clearRetainingCapacity();
        for (self.spots.items, 0..) |spot, i| {
            try checkAt(self.area.deadline, i);
            if (side(p, q, spot) == 0 and between(p, q, spot)) try self.stops.append(self.a, spot);
        }
        for (0..self.pieces.items.len) |id| {
            try checkAt(self.area.deadline, id);
            const piece = self.pieces.items[id];
            if (piece.gone or piece.mapped) continue;
            const a = self.spots.items[piece.ends[0]];
            const b = self.spots.items[piece.ends[1]];
            self.cuts.clearRetainingCapacity();
            const from = side(a, b, p);
            const to = side(a, b, q);
            if (from == 0 and between(a, b, p)) try self.cuts.append(self.a, p);
            if (to == 0 and between(a, b, q)) try self.cuts.append(self.a, q);
            if (from * to < 0 and side(p, q, a) * side(p, q, b) < 0) {
                const spot = crossing(p, q, a, b);
                if (!std.meta.eql(spot, a) and !std.meta.eql(spot, b)) try self.cuts.append(self.a, spot);
                if (!std.meta.eql(spot, p) and !std.meta.eql(spot, q)) try self.stops.append(self.a, spot);
            }
            if (self.cuts.items.len == 0) continue;
            sortAlong(self.cuts.items, a, b);
            self.pieces.items[id].gone = true;
            try self.chain(piece.ends[0], self.cuts.items, piece.ends[1]);
        }
        sortAlong(self.stops.items, p, q);
        try self.chain(try self.add(p), self.stops.items, try self.add(q));
    }

    fn chain(self: *Net, first: u32, stops: []const Spot, last: u32) !void {
        var from = first;
        for (stops) |stop| {
            const to = try self.add(stop);
            try self.connect(from, to, null);
            from = to;
        }
        try self.connect(from, last, null);
    }

    const Reached = struct { metres: f64, node: u32 };

    fn sooner(_: void, a: Reached, b: Reached) std.math.Order {
        const order = std.math.order(a.metres, b.metres);
        return if (order == .eq) std.math.order(a.node, b.node) else order;
    }

    /// Whether a walk of at most this length leads from one to the other.
    fn reaches(self: *Net, from: u32, to: u32, limit: f64) !bool {
        try self.best.resize(self.a, self.spots.items.len);
        @memset(self.best.items, std.math.inf(f64));
        self.best.items[from] = 0;
        var queue: std.PriorityQueue(Reached, void, sooner) = .initContext({});
        defer queue.deinit(self.a);
        try queue.push(self.a, .{ .metres = 0, .node = from });
        var count: usize = 0;
        while (queue.pop()) |here| : (count += 1) {
            try checkAt(self.area.deadline, count);
            if (here.metres > self.best.items[here.node]) continue;
            if (here.node == to) return true;
            for (self.from.items[here.node].items) |id| {
                const piece = self.pieces.items[id];
                if (piece.gone) continue;
                const next = piece.ends[@intFromBool(piece.ends[0] == here.node)];
                const metres = here.metres + piece.metres;
                if (metres > limit or metres >= self.best.items[next]) continue;
                self.best.items[next] = metres;
                try queue.push(self.a, .{ .metres = metres, .node = next });
            }
        }
        return false;
    }

    fn degree(self: *const Net, node: u32) usize {
        var count: usize = 0;
        for (self.from.items[node].items) |id| count += @intFromBool(!self.pieces.items[id].gone and !self.pieces.items[id].mapped);
        return count;
    }
};

/// Where two lines cross, to the nearest unit.
fn crossing(p: Spot, q: Spot, a: Spot, b: Spot) Spot {
    const dx: i128 = q.x - p.x;
    const dy: i128 = q.y - p.y;
    const ex: i128 = b.x - a.x;
    const ey: i128 = b.y - a.y;
    var below = dx * ey - dy * ex;
    var above = (a.x - p.x) * ey - (a.y - p.y) * ex;
    if (below < 0) {
        below = -below;
        above = -above;
    }
    return .{
        .x = p.x + @as(i64, @intCast(@divFloor(2 * above * dx + below, 2 * below))),
        .y = p.y + @as(i64, @intCast(@divFloor(2 * above * dy + below, 2 * below))),
    };
}

/// Whether the area is small enough to be walked across.
pub fn fits(low: Point, high: Point) bool {
    return @as(i64, high.lng) - low.lng <= max_span and @as(i64, high.lat) - low.lat <= max_span;
}

/// Whether a line stays in the area with these rings.
pub fn holds(gpa: Allocator, rings: []const []const Point, line: []const Point, deadline: io.Deadline) !bool {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const low = rings[0][0];
    const spots = try a.alloc([]const Spot, rings.len);
    for (spots, rings) |*ring, source| {
        const made = try a.alloc(Spot, source.len);
        for (made, source) |*spot, point| spot.* = spotAt(low, point);
        ring.* = made;
    }
    const area: Area = .{ .rings = spots, .scale = .{ 1, 1 }, .deadline = deadline };
    var stops: std.ArrayList(Spot) = .empty;
    for (line) |point| if (!fits(low, point) or !fits(point, low)) return false;
    for (line[0 .. line.len - 1], line[1..]) |p, q| {
        if (!try area.holds(a, &stops, spotAt(low, p), spotAt(low, q))) return false;
    }
    return true;
}

/// Everything is allocated in the arena of the caller.
pub fn plan(a: Allocator, input: Input, deadline: io.Deadline) !Output {
    if (input.entrances < 2) return .{};
    var low = input.rings[0][0].point;
    var high = low;
    for (input.rings) |ring| for (ring) |corner| {
        low = .{ .lng = @min(low.lng, corner.point.lng), .lat = @min(low.lat, corner.point.lat) };
        high = .{ .lng = @max(high.lng, corner.point.lng), .lat = @max(high.lat, corner.point.lat) };
    };
    for (input.places[input.entrances..]) |point| {
        low = .{ .lng = @min(low.lng, point.lng), .lat = @min(low.lat, point.lat) };
        high = .{ .lng = @max(high.lng, point.lng), .lat = @max(high.lat, point.lat) };
    }
    if (!fits(low, high)) return .{};

    const middle = (@as(f64, @floatFromInt(low.lat)) + @as(f64, @floatFromInt(high.lat))) * 0.5e-7;
    const unit = geo.constants.rad_earth_meters_d * std.math.rad_per_deg * 1e-7;
    const rings = try a.alloc([]const Spot, input.rings.len);
    const area: Area = .{ .rings = rings, .scale = .{ unit * math.cosF(middle * std.math.rad_per_deg), unit }, .deadline = deadline };

    const kept = try a.alloc(bool, input.entrances);
    try thin(input, kept);
    var entrances: std.ArrayList(u32) = .empty;
    var spots: std.ArrayList(Spot) = .empty;
    for (kept, 0..) |chosen, i| if (chosen) {
        try entrances.append(a, @intCast(i));
        try spots.append(a, spotAt(low, input.places[i]));
    };
    var corners: std.ArrayList(Inner) = .empty;
    var tolerance: f64 = 0;
    while (true) {
        corners.clearRetainingCapacity();
        for (rings, input.rings) |*ring, source| {
            ring.* = try simplify(a, source, low, area, tolerance);
            for (ring.*, 0..) |spot, i| {
                const previous = ring.*[(i + ring.len - 1) % ring.len];
                const next = ring.*[(i + 1) % ring.len];
                if (side(previous, spot, next) < 0) try corners.append(a, .{ .spot = spot, .previous = previous, .next = next });
            }
        }
        if (corners.items.len <= max_corners) break;
        tolerance = @max(0.1, 2 * tolerance);
    }

    var net: Net = .{ .a = a, .area = area };
    for (input.places) |point| _ = try net.add(spotAt(low, point));
    // Two places at one point would share a number.
    if (net.spots.items.len != input.places.len) return .{};
    for (input.links) |link| try net.connect(link.from, link.to, link.metres);

    const sights = try Sights.init(a, area, spots.items, corners.items);
    const Pair = struct { metres: f64, from: u32, to: u32 };
    var pairs: std.ArrayList(Pair) = .empty;
    const count: u32 = @intCast(entrances.items.len);
    const previous = try a.alloc(u32, count * sights.spots.len);
    for (0..count) |i| {
        try sights.walk(@intCast(i), deadline);
        @memcpy(previous[i * sights.spots.len ..][0..sights.spots.len], sights.previous);
        for (sights.best[i + 1 .. count], i + 1..) |metres, j| {
            if (metres != std.math.inf(f64)) try pairs.append(a, .{ .metres = metres, .from = @intCast(i), .to = @intCast(j) });
        }
    }
    std.mem.sortUnstable(Pair, pairs.items, {}, struct {
        fn before(_: void, x: Pair, y: Pair) bool {
            if (x.metres != y.metres) return x.metres < y.metres;
            return if (x.from != y.from) x.from < y.from else x.to < y.to;
        }
    }.before);
    for (pairs.items) |pair| {
        if (try net.reaches(entrances.items[pair.from], entrances.items[pair.to], stretch * pair.metres + slack_m)) continue;
        const back = previous[pair.from * sights.spots.len ..][0..sights.spots.len];
        var here = pair.to;
        while (here != pair.from) : (here = back[here]) try net.draw(sights.spots[back[here]], sights.spots[here]);
    }
    var output = try trace(a, &net, low, @intCast(input.places.len));
    if (count != input.entrances) output.lines = try alongBoundary(a, input, kept, output.lines);
    return output;
}

fn spotAt(low: Point, point: Point) Spot {
    return .{ .x = @as(i64, point.lng) - low.lng, .y = @as(i64, point.lat) - low.lat };
}

/// Choose the entrances that are connected across the area: all of them, or
/// some on every ring at even distances.
fn thin(input: Input, kept: []bool) !void {
    @memset(kept, kept.len <= max_entrances);
    if (kept.len <= max_entrances) return;
    const step = std.math.divCeil(usize, kept.len, max_entrances) catch unreachable;
    for (input.rings) |ring| {
        var seen: usize = 0;
        for (ring) |corner| if (corner.entrance) |entrance| {
            if (seen % step == 0) kept[entrance] = true;
            seen += 1;
        };
    }
}

/// Connect the entrances that were left out along the boundary.
fn alongBoundary(a: Allocator, input: Input, kept: []const bool, lines: []const Line) ![]const Line {
    var all: std.ArrayList(Line) = .empty;
    try all.appendSlice(a, lines);
    for (input.rings) |ring| {
        const first = for (ring, 0..) |corner, i| {
            if (corner.entrance != null) break i;
        } else continue;
        var start = first;
        var shape: std.ArrayList(Point) = .empty;
        for (1..ring.len + 1) |step| {
            const i = (first + step) % ring.len;
            const to = ring[i].entrance orelse continue;
            const from = ring[start].entrance.?;
            defer start = i;
            if (from == to or (kept[from] and kept[to])) continue;
            shape = .empty;
            var at = start;
            while (at != i) : (at = (at + 1) % ring.len) try shape.append(a, ring[at].point);
            try shape.append(a, ring[i].point);
            try all.append(a, .{ .from = from, .to = to, .shape = shape.items });
        }
    }
    return all.items;
}

/// Leave out corners that are closer than the tolerance to the line between
/// the ones that stay. Entrances stay.
fn simplify(a: Allocator, ring: []const Corner, low: Point, area: Area, tolerance: f64) ![]const Spot {
    var result: std.ArrayList(Spot) = .empty;
    try result.ensureTotalCapacity(a, ring.len);
    if (tolerance == 0) {
        for (ring) |corner| result.appendAssumeCapacity(spotAt(low, corner.point));
        return result.items;
    }
    var last: usize = 0;
    result.appendAssumeCapacity(spotAt(low, ring[0].point));
    for (1..ring.len) |i| {
        try checkAt(area.deadline, i);
        const next = spotAt(low, ring[(i + 1) % ring.len].point);
        const keep = ring[i].entrance != null or for (ring[last + 1 .. i + 1]) |corner| {
            if (distanceToLine(area, spotAt(low, ring[last].point), next, spotAt(low, corner.point)) > tolerance) break true;
        } else false;
        if (!keep and ring.len - i + result.items.len > 3) continue;
        result.appendAssumeCapacity(spotAt(low, ring[i].point));
        last = i;
    }
    return result.items;
}

fn distanceToLine(area: Area, a: Spot, b: Spot, c: Spot) f64 {
    const length = area.metres(a, b);
    if (length == 0) return area.metres(a, c);
    const dx = @as(f64, @floatFromInt(b.x - a.x)) * area.scale[0];
    const dy = @as(f64, @floatFromInt(b.y - a.y)) * area.scale[1];
    const ex = @as(f64, @floatFromInt(c.x - a.x)) * area.scale[0];
    const ey = @as(f64, @floatFromInt(c.y - a.y)) * area.scale[1];
    const share = std.math.clamp((ex * dx + ey * dy) / (length * length), 0, 1);
    const x = ex - share * dx;
    const y = ey - share * dy;
    return @sqrt(x * x + y * y);
}

/// Join the pieces into lines from place or junction to the next one.
fn trace(a: Allocator, net: *const Net, low: Point, places: u32) !Output {
    const numbers = try a.alloc(?u32, net.spots.items.len);
    var junctions: std.ArrayList(Point) = .empty;
    for (numbers, 0..) |*number, i| {
        number.* = if (i < places) @intCast(i) else null;
        if (i < places or net.degree(@intCast(i)) < 3) continue;
        number.* = places + @as(u32, @intCast(junctions.items.len));
        try junctions.append(a, pointAt(low, net.spots.items[i]));
    }
    const used = try a.alloc(bool, net.pieces.items.len);
    @memset(used, false);
    var lines: std.ArrayList(Line) = .empty;
    for (numbers, 0..) |number, i| {
        if (i % 256 == 0 and net.area.deadline.expired()) return error.DeadlineExceeded;
        const from = number orelse continue;
        for (net.from.items[i].items) |first| {
            if (used[first] or net.pieces.items[first].gone or net.pieces.items[first].mapped) continue;
            var shape: std.ArrayList(Point) = .empty;
            try shape.append(a, pointAt(low, net.spots.items[i]));
            var here: u32 = @intCast(i);
            var id = first;
            while (true) {
                used[id] = true;
                const ends = net.pieces.items[id].ends;
                here = ends[@intFromBool(ends[0] == here)];
                try shape.append(a, pointAt(low, net.spots.items[here]));
                if (numbers[here] != null) break;
                id = for (net.from.items[here].items) |other| {
                    const piece = net.pieces.items[other];
                    if (!used[other] and !piece.gone and !piece.mapped) break other;
                } else break;
            }
            const to = numbers[here] orelse continue;
            if (to != from) try lines.append(a, .{ .from = from, .to = to, .shape = shape.items });
        }
    }
    return .{ .junctions = junctions.items, .lines = lines.items };
}

fn pointAt(low: Point, spot: Spot) Point {
    return .{ .lng = @intCast(low.lng + spot.x), .lat = @intCast(low.lat + spot.y) };
}

fn checkAt(deadline: io.Deadline, i: usize) error{DeadlineExceeded}!void {
    if (i % 1024 == 1023 and deadline.expired()) return error.DeadlineExceeded;
}

const testing = std.testing;

/// Corners from coordinates in units of 1e-7 degrees. Entrances are numbered
/// in the order of their list.
fn testRing(a: Allocator, points: []const [2]i32, entrances: []const [2]i32) ![]const Corner {
    const ring = try a.alloc(Corner, points.len);
    for (ring, points) |*corner, point| {
        corner.* = .{ .point = .{ .lng = point[0], .lat = point[1] } };
        for (entrances, 0..) |entrance, i| {
            if (std.meta.eql(entrance, point)) corner.entrance = @intCast(i);
        }
    }
    return ring;
}

fn testPoints(a: Allocator, from: []const [2]i32) ![]const Point {
    const result = try a.alloc(Point, from.len);
    for (result, from) |*point, source| point.* = .{ .lng = source[0], .lat = source[1] };
    return result;
}

test "an open square is crossed in straight lines that meet" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const square = [_][2]i32{ .{ 0, 0 }, .{ 10000, 0 }, .{ 10000, 10000 }, .{ 0, 10000 } };
    for ([_]struct { entrances: []const [2]i32, lines: usize, junctions: usize }{
        .{ .entrances = square[0..1], .lines = 0, .junctions = 0 },
        .{ .entrances = &.{ square[0], square[2] }, .lines = 1, .junctions = 0 },
        .{ .entrances = &.{ square[0], square[1] }, .lines = 1, .junctions = 0 },
        // Four sides, and two lines from corner to corner.
        .{ .entrances = &square, .lines = 8, .junctions = 1 },
    }) |case| {
        const output = try plan(a, .{
            .rings = &.{try testRing(a, &square, case.entrances)},
            .places = try testPoints(a, case.entrances),
            .entrances = @intCast(case.entrances.len),
        }, .none);
        try testing.expectEqual(case.lines, output.lines.len);
        try testing.expectEqual(case.junctions, output.junctions.len);
        for (output.lines) |line| try testing.expectEqual(2, line.shape.len);
        if (case.junctions == 1) try testing.expectEqual(Point{ .lng = 5000, .lat = 5000 }, output.junctions[0]);
    }
}

test "a line goes round a hole, and a mapped way replaces it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entrances = [_][2]i32{ .{ 5000, 0 }, .{ 5000, 10000 } };
    const outer = try testRing(a, &.{ .{ 0, 0 }, entrances[0], .{ 10000, 0 }, .{ 10000, 10000 }, entrances[1], .{ 0, 10000 } }, &entrances);
    const hole = try testRing(a, &.{ .{ 4000, 4000 }, .{ 4000, 6000 }, .{ 9000, 6000 }, .{ 9000, 4000 } }, &entrances);
    var input: Input = .{ .rings = &.{ outer, hole }, .places = try testPoints(a, &entrances), .entrances = 2 };
    const round = try plan(a, input, .none);
    try testing.expectEqual(1, round.lines.len);
    const expected = try testPoints(a, &.{ entrances[0], .{ 4000, 4000 }, .{ 4000, 6000 }, entrances[1] });
    const shape = round.lines[0].shape;
    if (round.lines[0].from == 0) try testing.expectEqualSlices(Point, expected, shape) else for (shape, 0..) |point, i| {
        try testing.expectEqual(expected[expected.len - 1 - i], point);
    }
    // The shortest walk has about 114 metres.
    input.links = &.{.{ .from = 0, .to = 1, .metres = 120 }};
    try testing.expectEqual(0, (try plan(a, input, .none)).lines.len);
    input.links = &.{.{ .from = 0, .to = 1, .metres = 300 }};
    try testing.expectEqual(1, (try plan(a, input, .none)).lines.len);
}

test "a boundary with very many entrances or corners still connects them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { corners: usize, every: usize }{ .{ .corners = 600, .every = 2 }, .{ .corners = 6000, .every = 1000 } }) |case| {
        // A wheel with teeth.
        const ring = try a.alloc(Corner, case.corners);
        var places: std.ArrayList(Point) = .empty;
        for (ring, 0..) |*corner, i| {
            const angle = 2 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(case.corners));
            const radius: f64 = if (i % 2 == 0) 20000 else 19900;
            corner.* = .{ .point = .{ .lng = @intFromFloat(@round(radius * math.cosF(angle))), .lat = @intFromFloat(@round(radius * math.sinF(angle))) } };
            if (i % case.every != 0) continue;
            corner.entrance = @intCast(places.items.len);
            try places.append(a, corner.point);
        }
        const output = try plan(a, .{ .rings = &.{ring}, .places = places.items, .entrances = @intCast(places.items.len) }, .none);
        try expectConnected(a, places.items.len, output);
    }
}

fn expectConnected(a: Allocator, places: usize, output: Output) !void {
    const reached = try a.alloc(bool, places + output.junctions.len);
    @memset(reached, false);
    reached[0] = true;
    var grew = true;
    while (grew) {
        grew = false;
        for (output.lines) |line| {
            if (reached[line.from] == reached[line.to]) continue;
            reached[line.from] = true;
            reached[line.to] = true;
            grew = true;
        }
    }
    for (reached) |found| try testing.expect(found);
}

test "the lines of random areas stay inside, connect all entrances and are short" {
    var random = std.Random.DefaultPrng.init(385);
    const rng = random.random();
    for (0..80) |_| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var rings: std.ArrayList([]const Corner) = .empty;
        var places: std.ArrayList(Point) = .empty;
        const center: Point = .{ .lng = rng.intRangeAtMost(i32, -1_000_000_000, 1_000_000_000), .lat = rng.intRangeAtMost(i32, -600_000_000, 600_000_000) };
        // A jagged shell around a grid of holes.
        const corners = rng.intRangeAtMost(usize, 12, 40);
        const shell = try a.alloc(Corner, corners);
        for (shell, 0..) |*corner, i| {
            const angle = 2 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(corners));
            const radius: f64 = @floatFromInt(rng.intRangeAtMost(i32, 12000, 20000));
            corner.* = .{ .point = .{
                .lng = center.lng + @as(i32, @intFromFloat(@round(radius * math.cosF(angle)))),
                .lat = center.lat + @as(i32, @intFromFloat(@round(radius * math.sinF(angle)))),
            } };
        }
        try rings.append(a, shell);
        for (0..4) |x| for (0..4) |y| {
            if (rng.boolean()) continue;
            const left = center.lng - 5000 + @as(i32, @intCast(x)) * 2500 + rng.intRangeAtMost(i32, 0, 500);
            const down = center.lat - 5000 + @as(i32, @intCast(y)) * 2500 + rng.intRangeAtMost(i32, 0, 500);
            const right = left + rng.intRangeAtMost(i32, 1, 1900);
            const up = down + rng.intRangeAtMost(i32, 1, 1900);
            const hole = try a.alloc(Corner, 4);
            for (hole, [4][2]i32{ .{ left, down }, .{ left, up }, .{ right, up }, .{ right, down } }) |*corner, point|
                corner.* = .{ .point = .{ .lng = point[0], .lat = point[1] } };
            try rings.append(a, hole);
        };
        const share = rng.intRangeAtMost(u32, 3, 10);
        for (rings.items) |ring| for (@constCast(ring)) |*corner| {
            if (rng.uintLessThan(u32, share) != 0) continue;
            corner.entrance = @intCast(places.items.len);
            try places.append(a, corner.point);
        };
        const output = try plan(a, .{ .rings = rings.items, .places = places.items, .entrances = @intCast(places.items.len) }, .none);
        if (places.items.len < 2) {
            try testing.expectEqual(0, output.lines.len);
            continue;
        }
        try expectInside(rings.items, output.lines);
        try expectShort(a, rings.items, places.items, output);
    }
}

/// Crossings are rounded, so a line may be a few units outside.
fn expectInside(rings: []const []const Corner, lines: []const Line) !void {
    for (lines) |line| for (line.shape[0 .. line.shape.len - 1], line.shape[1..]) |p, q| {
        for (0..17) |step| {
            const share = @as(f64, @floatFromInt(step)) / 16;
            const x = @as(f64, @floatFromInt(p.lng)) + share * @as(f64, @floatFromInt(@as(i64, q.lng) - p.lng));
            const y = @as(f64, @floatFromInt(p.lat)) + share * @as(f64, @floatFromInt(@as(i64, q.lat) - p.lat));
            var inside = false;
            var nearest: f64 = std.math.inf(f64);
            for (rings) |ring| for (ring, 0..) |corner, i| {
                const next = ring[(i + 1) % ring.len].point;
                const ax: f64 = @floatFromInt(corner.point.lng);
                const ay: f64 = @floatFromInt(corner.point.lat);
                const bx: f64 = @floatFromInt(next.lng);
                const by: f64 = @floatFromInt(next.lat);
                if ((ay > y) != (by > y) and x < ax + (y - ay) * (bx - ax) / (by - ay)) inside = !inside;
                const along_wall = std.math.clamp(((x - ax) * (bx - ax) + (y - ay) * (by - ay)) / ((bx - ax) * (bx - ax) + (by - ay) * (by - ay)), 0, 1);
                nearest = @min(nearest, std.math.hypot(x - ax - along_wall * (bx - ax), y - ay - along_wall * (by - ay)));
            };
            try testing.expect(inside or nearest < 3);
        }
    };
}

/// Compare the ways with the shortest walks over all corners, which are
/// found here without leaving any sight out.
fn expectShort(a: Allocator, rings: []const []const Corner, places: []const Point, output: Output) !void {
    const low: Point = .{ .lng = places[0].lng - 100_000, .lat = places[0].lat - 100_000 };
    const spots = try a.alloc([]const Spot, rings.len);
    var all: std.ArrayList(Spot) = .empty;
    for (places) |point| try all.append(a, spotAt(low, point));
    for (spots, rings) |*ring, source| {
        const made = try a.alloc(Spot, source.len);
        for (made, source) |*spot, corner| {
            spot.* = spotAt(low, corner.point);
            if (corner.entrance == null) try all.append(a, spot.*);
        }
        ring.* = made;
    }
    const middle = @as(f64, @floatFromInt(places[0].lat)) * 1e-7 * std.math.rad_per_deg;
    const unit = geo.constants.rad_earth_meters_d * std.math.rad_per_deg * 1e-7;
    const area: Area = .{ .rings = spots, .scale = .{ unit * math.cosF(middle), unit }, .deadline = .none };
    const n = all.items.len;
    const direct = try a.alloc(f64, n * n);
    var stops: std.ArrayList(Spot) = .empty;
    for (all.items, 0..) |p, i| for (all.items, 0..) |q, j| {
        direct[i * n + j] = if (i == j) 0 else if (try area.holds(a, &stops, p, q)) area.metres(p, q) else std.math.inf(f64);
    };
    shortest(direct, n);
    const m = places.len + output.junctions.len;
    const made = try a.alloc(f64, m * m);
    for (made, 0..) |*metres, i| metres.* = if (i / m == i % m) 0 else std.math.inf(f64);
    for (output.lines) |line| {
        var metres: f64 = 0;
        for (line.shape[0 .. line.shape.len - 1], line.shape[1..]) |p, q| metres += area.metres(spotAt(low, p), spotAt(low, q));
        for ([_]usize{ line.from * m + line.to, line.to * m + line.from }) |at| made[at] = @min(made[at], metres);
    }
    shortest(made, m);
    for (0..places.len) |i| for (0..places.len) |j| {
        try testing.expect(direct[i * n + j] != std.math.inf(f64));
        // Rounded crossings add a little to both.
        try testing.expect(made[i * m + j] <= stretch * direct[i * n + j] + slack_m + 0.1);
        try testing.expect(made[i * m + j] >= direct[i * n + j] * 0.9999 - 0.1);
    };
}

fn shortest(metres: []f64, n: usize) void {
    for (0..n) |via| for (0..n) |from| for (0..n) |to| {
        metres[from * n + to] = @min(metres[from * n + to], metres[from * n + via] + metres[via * n + to]);
    };
}
