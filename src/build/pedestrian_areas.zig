// Ported from the area ways and relations of src/mjolnir/pbfgraphparser.cc
// (Valhalla 3.9.3). The ways across an area are laid out in areas.zig, and
// not along its middle line as upstream does.
const std = @import("std");
const geo = @import("../geo/root.zig");
const math = @import("../geo/build_math.zig");
const polygon = @import("../geo/polygon.zig");
const io = @import("../infra/io.zig");
const areas = @import("areas.zig");
const edges = @import("edges.zig");
const node_store = @import("node_store.zig");
const usage = @import("node_store/usage.zig");
const pbf = @import("pbf/root.zig");
const tags = @import("tags/root.zig");
const way_shape = @import("way_shape.zig");
const Allocator = std.mem.Allocator;
const Point = geo.FixedLL;

/// A square or another area for pedestrians.
pub const Area = struct {
    /// A made-up id for the ways across it, below those of all OSM ways.
    id: i64,
    /// The OSM way that bounds it: of a relation the first outer one.
    source: i64,
    first_member: u32,
    members: u32,
};

const Member = struct { way: i64, role: polygon.Role };

const Line = struct {
    first: u32 = 0,
    count: u32 = 0,
    /// Whether the boundary is a street as well.
    street: bool = false,
    found: bool = false,
};

pub const Catalog = struct {
    gpa: Allocator,
    areas: std.ArrayList(Area) = .empty,
    members: std.ArrayList(Member) = .empty,
    lines: std.AutoHashMapUnmanaged(i64, Line) = .empty,
    refs: std.ArrayList(i64) = .empty,

    pub fn deinit(self: *Catalog) void {
        self.areas.deinit(self.gpa);
        self.members.deinit(self.gpa);
        self.lines.deinit(self.gpa);
        self.refs.deinit(self.gpa);
    }

    fn line(self: *const Catalog, way: i64) ?[]const i64 {
        const found = self.lines.get(way) orelse return null;
        return if (found.found) self.refs.items[found.first..][0..found.count] else null;
    }

    fn membersOf(self: *const Catalog, area: Area) []const Member {
        return self.members.items[area.first_member..][0..area.members];
    }
};

/// Find the areas of the source in two passes: first the relations, whose
/// member ways need not have tags, and then the ways. `describe` is told
/// the id and the tags of each area. Ids count down from `lowest`.
pub fn collect(gpa: Allocator, source: anytype, content: edges.Content, lowest: i64, deadline: io.Deadline, context: anytype, comptime describe: ?fn (@TypeOf(context), i64, tags.WayAttrs, pbf.block.TagIterator) anyerror!void) !Catalog {
    const Pass = struct {
        const Self = @This();
        catalog: *Catalog,
        content: edges.Content,
        next_id: i64,
        deadline: io.Deadline,
        target: @TypeOf(context),
        decoded: pbf.block.Scratch = .{},
        scratch: tags.Scratch = .{},
        relations: std.AutoHashMapUnmanaged(i64, void) = .empty,
        /// Outer ways of relations. Tags on them describe the same area.
        outer: std.AutoHashMapUnmanaged(i64, void) = .empty,

        fn readRelations(self: *Self, _: usize, bytes: []const u8) !void {
            const a = self.catalog.gpa;
            const block = try self.decoded.decode(a, bytes, self.deadline);
            var relations = block.relations();
            while (try relations.next()) |relation| {
                if (!try pedestrian(relation.tags, .relation)) continue;
                const attrs = try self.permitted(relation.tags) orelse continue;
                if ((try self.relations.getOrPut(a, relation.id)).found_existing) continue;
                const first = self.catalog.members.items.len;
                var bounding: ?i64 = null;
                var members = relation.members;
                while (try members.next()) |member| {
                    if (member.type != .way) continue;
                    const inner = std.mem.eql(u8, member.role, "inner");
                    if (!inner and member.role.len != 0 and !std.mem.eql(u8, member.role, "outer")) continue;
                    try self.catalog.members.append(a, .{ .way = member.ref, .role = if (inner) .inner else .outer });
                    _ = try self.catalog.lines.getOrPutValue(a, member.ref, .{});
                    if (inner) continue;
                    bounding = bounding orelse member.ref;
                    try self.outer.put(a, member.ref, {});
                }
                const way = bounding orelse {
                    self.catalog.members.shrinkRetainingCapacity(first);
                    continue;
                };
                try self.add(way, first, attrs, relation.tags);
            }
        }

        fn readWays(self: *Self, _: usize, bytes: []const u8) !void {
            const a = self.catalog.gpa;
            const block = try self.decoded.decode(a, bytes, self.deadline);
            var ways = block.ways();
            while (try ways.next()) |way| {
                const member = self.catalog.lines.get(way.id);
                if (member) |known| if (known.found) continue;
                const shape = try way_shape.inspect(way.refs);
                const street = if (member == null) false else if (try tags.transformWay(&self.scratch, way.tags, self.deadline)) |own|
                    self.content.holds(&own) and try way_shape.accepts(shape, way.tags)
                else
                    false;
                const attrs = if (shape == .closed and !self.outer.contains(way.id) and
                    try pedestrian(way.tags, .way) and try way_shape.accepts(shape, way.tags)) try self.permitted(way.tags) else null;
                if (attrs == null and member == null) continue;
                const first = self.catalog.refs.items.len;
                var refs = way.refs;
                while (try refs.next()) |id| try self.catalog.refs.append(a, id);
                try self.catalog.lines.put(a, way.id, .{
                    .first = try count32(first),
                    .count = try count32(self.catalog.refs.items.len - first),
                    .street = street,
                    .found = true,
                });
                if (attrs) |known| {
                    const index = self.catalog.members.items.len;
                    try self.catalog.members.append(a, .{ .way = way.id, .role = .outer });
                    try self.add(way.id, index, known, way.tags);
                }
            }
        }

        fn add(self: *Self, way: i64, first: usize, attrs: tags.WayAttrs, raw: pbf.block.TagIterator) !void {
            self.next_id = std.math.sub(i64, self.next_id, 1) catch return error.TooManyAreas;
            try self.catalog.areas.append(self.catalog.gpa, .{
                .id = self.next_id,
                .source = way,
                .first_member = try count32(first),
                .members = try count32(self.catalog.members.items.len - first),
            });
            if (describe) |func| try func(self.target, self.next_id, attrs, raw);
        }

        /// The attributes of the ways across an area that is open to
        /// pedestrians and that the graph is to hold.
        fn permitted(self: *Self, raw: pbf.block.TagIterator) !?tags.WayAttrs {
            var attrs = try tags.transformWay(&self.scratch, raw, self.deadline) orelse return null;
            attrs.flags.pedestrian_area = false;
            if (!self.content.holds(&attrs)) return null;
            return if (attrs.forward_access.pedestrian and attrs.backward_access.pedestrian) attrs else null;
        }
    };
    var catalog: Catalog = .{ .gpa = gpa };
    errdefer catalog.deinit();
    var pass: Pass = .{ .catalog = &catalog, .content = content, .next_id = lowest, .deadline = deadline, .target = context };
    defer pass.decoded.deinit(gpa);
    defer pass.relations.deinit(gpa);
    defer pass.outer.deinit(gpa);
    try source.forEach(gpa, deadline, &pass, Pass.readRelations);
    try source.forEach(gpa, deadline, &pass, Pass.readWays);
    return catalog;
}

fn count32(n: usize) error{TooManyAreas}!u32 {
    return std.math.cast(u32, n) orelse error.TooManyAreas;
}

/// A way is an area only if it says so. A multipolygon is one in any case.
fn pedestrian(input: pbf.block.TagIterator, kind: enum { way, relation }) !bool {
    var all = input;
    var street = false;
    var area = false;
    var multipolygon = false;
    while (try all.next()) |tag| {
        if (std.mem.eql(u8, tag.key, "highway")) {
            street = std.mem.eql(u8, tag.value, "pedestrian");
            if (!street) return false;
        } else if (std.mem.eql(u8, tag.key, "area")) {
            area = std.mem.eql(u8, tag.value, "yes");
            if (!area) return false;
        } else if (std.mem.eql(u8, tag.key, "type")) {
            multipolygon = std.mem.eql(u8, tag.value, "multipolygon");
        }
    }
    return street and if (kind == .way) area else multipolygon;
}

/// Ask for the positions of the nodes on all boundaries. A street is cut
/// where it shares a node with one.
pub fn mark(gpa: Allocator, source: anytype, used: *usage.Usage, options: edges.Options) !void {
    var catalog = try collect(gpa, source, options.content, 0, options.deadline, {}, null);
    defer catalog.deinit();
    var lines = catalog.lines.iterator();
    while (lines.next()) |entry| {
        // The nodes of a street are asked for already. Counting them twice
        // would cut it at every one.
        if (entry.value_ptr.street) continue;
        const refs = catalog.line(entry.key_ptr.*) orelse continue;
        for (refs, 0..) |id, i| {
            try checkAt(options.deadline, i);
            if (i + 1 == refs.len and id == refs[0]) break;
            try used.mark(usage.keyFor(id));
        }
    }
}

pub const Stats = struct { areas: u64 = 0, ways: u64 = 0, nodes: u64 = 0 };

/// A node of a boundary.
const Place = struct {
    /// The last area that has it.
    area: u32,
    shared: bool = false,
    /// Whether a street ends here, and one that pedestrians may use.
    crossing: bool = false,
    open: bool = false,
};

/// One connected part of an area.
const Part = struct {
    area: u32,
    /// The outer boundary and the holes, without repeated corners.
    rings: []const []const Point,
    low: Point,
    high: Point,
    links: std.ArrayList(Link) = .empty,

    fn holds(self: *const Part, point: Point) bool {
        return point.lng >= self.low.lng and point.lng <= self.high.lng and point.lat >= self.low.lat and point.lat <= self.high.lat;
    }
};

/// A street inside an area, with the nodes at its ends.
const Link = struct { nodes: [2]i64, points: [2]Point, metres: f64 };

const Cell = struct { key: u64, part: u32 };
/// About a kilometre, in units of 1e-7 degrees.
const cell_size = 100_000;

fn cellKey(x: i32, y: i32) u64 {
    return @as(u64, @as(u32, @bitCast(x))) << 32 | @as(u32, @bitCast(y));
}

/// Lay ways across the areas and give them to `sink.add(area, from, to,
/// shape, metres)`. `streets` has `segments`, `shape(i)` and `walkable(i)`,
/// which tells for both directions whether pedestrians may use a street.
/// New junctions have ids below `lowest` and those of all streets.
pub fn connect(gpa: Allocator, catalog: *const Catalog, store: node_store.Store, streets: anytype, lowest: i64, sink: anytype, deadline: io.Deadline) !Stats {
    var stats: Stats = .{};
    if (catalog.areas.items.len == 0) return stats;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const positions = try a.alloc(?node_store.Location, catalog.refs.items.len);
    try store.lookupBatch(catalog.refs.items, positions, 1, deadline);
    var places: std.AutoHashMapUnmanaged(i64, Place) = .empty;
    var parts: std.ArrayList(Part) = .empty;
    var cells: std.ArrayList(Cell) = .empty;
    for (catalog.areas.items, 0..) |area, i| {
        if (deadline.expired()) return error.DeadlineExceeded;
        for (catalog.membersOf(area)) |member| for (catalog.line(member.way) orelse &.{}) |id| {
            const entry = try places.getOrPutValue(a, id, .{ .area = @intCast(i) });
            if (entry.value_ptr.area != i) entry.value_ptr.* = .{ .area = @intCast(i), .shared = true };
        };
        try addParts(gpa, a, catalog, positions, @intCast(i), &parts, deadline);
    }
    for (parts.items, 0..) |part, i| {
        if (deadline.expired()) return error.DeadlineExceeded;
        var x = @divFloor(part.low.lng, cell_size);
        while (x <= @divFloor(part.high.lng, cell_size)) : (x += 1) {
            var y = @divFloor(part.low.lat, cell_size);
            while (y <= @divFloor(part.high.lat, cell_size)) : (y += 1) try cells.append(a, .{ .key = cellKey(x, y), .part = @intCast(i) });
        }
    }
    std.mem.sortUnstable(Cell, cells.items, {}, struct {
        fn before(_: void, one: Cell, two: Cell) bool {
            return if (one.key != two.key) one.key < two.key else one.part < two.part;
        }
    }.before);
    var starts: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    for (cells.items, 0..) |cell, i| {
        const entry = try starts.getOrPut(a, cell.key);
        if (!entry.found_existing) entry.value_ptr.* = @intCast(i);
    }

    var next_node = lowest;
    for (streets.segments, 0..) |segment, i| {
        try checkAt(deadline, i);
        next_node = @min(next_node, segment.from, segment.to);
        const open = try streets.walkable(@intCast(i));
        for ([_]i64{ segment.from, segment.to }) |id| if (places.getPtr(id)) |place| {
            place.crossing = true;
            place.open = place.open or open[0] or open[1];
        };
        if (!open[0] or !open[1]) continue;
        const shape = try streets.shape(@intCast(i));
        const start = shape[0];
        const first = starts.get(cellKey(@divFloor(start.lng, cell_size), @divFloor(start.lat, cell_size))) orelse continue;
        for (cells.items[first..]) |cell| {
            if (cell.key != cells.items[first].key) break;
            const part = &parts.items[cell.part];
            if (!part.holds(start) or !part.holds(shape[shape.len - 1])) continue;
            if (!try areas.holds(gpa, part.rings, shape, deadline)) continue;
            try part.links.append(a, .{
                .nodes = .{ segment.from, segment.to },
                .points = .{ start, shape[shape.len - 1] },
                .metres = segment.length_m,
            });
        }
    }

    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var previous: ?u32 = null;
    for (parts.items) |*part| {
        _ = scratch.reset(.retain_capacity);
        const area = catalog.areas.items[part.area];
        const t = scratch.allocator();
        // Of nodes at the same position one that has a street counts.
        var nodes: std.AutoHashMapUnmanaged(Point, i64) = .empty;
        for (catalog.membersOf(area)) |member| {
            const line = catalog.lines.get(member.way).?;
            for (catalog.refs.items[line.first..][0..line.count], positions[line.first..][0..line.count]) |id, position| {
                const place = places.get(id).?;
                if (!place.open and !place.shared) continue;
                const entry = try nodes.getOrPut(t, pointOf(position.?));
                if (!entry.found_existing or (place.open and !places.get(entry.value_ptr.*).?.open)) entry.value_ptr.* = id;
            }
        }
        var ids: std.ArrayList(i64) = .empty;
        var points: std.ArrayList(Point) = .empty;
        var indices: std.AutoHashMapUnmanaged(Point, u32) = .empty;
        const rings = try t.alloc([]const areas.Corner, part.rings.len);
        for (rings, part.rings) |*ring, source| {
            const corners = try t.alloc(areas.Corner, source.len);
            for (corners, source) |*corner, point| {
                corner.* = .{ .point = point };
                const id = nodes.get(point) orelse continue;
                corner.entrance = try addPoint(t, &ids, &points, &indices, id, point);
            }
            ring.* = corners;
        }
        const entrances: u32 = @intCast(ids.items.len);
        if (entrances < 2) continue;
        const links = try t.alloc(areas.Link, part.links.items.len);
        for (links, part.links.items) |*link, street| link.* = .{
            .from = try addPoint(t, &ids, &points, &indices, street.nodes[0], street.points[0]),
            .to = try addPoint(t, &ids, &points, &indices, street.nodes[1], street.points[1]),
            .metres = street.metres,
        };
        const output = try areas.plan(t, .{ .rings = rings, .places = points.items, .entrances = entrances, .links = links }, deadline);
        if (output.lines.len == 0) continue;
        const first_junction = next_node;
        next_node = std.math.sub(i64, next_node, @intCast(output.junctions.len)) catch return error.TooManyAreas;
        stats.nodes += output.junctions.len;
        for (output.lines) |line| {
            var ends: [2]i64 = undefined;
            for (&ends, [_]u32{ line.from, line.to }) |*end, index| {
                if (index >= ids.items.len) {
                    end.* = first_junction - 1 - @as(i64, index - @as(u32, @intCast(ids.items.len)));
                    continue;
                }
                end.* = ids.items[index];
                // Two areas may meet where no street is.
                const place = places.getPtr(end.*) orelse continue;
                stats.nodes += @intFromBool(!place.crossing);
                place.crossing = true;
            }
            var metres: f64 = 0;
            for (line.shape[0 .. line.shape.len - 1], line.shape[1..]) |p, q| metres += p.toPoint().distanceWith(q.toPoint(), math);
            try sink.add(area, ends[0], ends[1], line.shape, metres);
            stats.ways += 1;
        }
        stats.areas += @intFromBool(previous != part.area);
        previous = part.area;
    }
    return stats;
}

fn addPoint(a: Allocator, ids: *std.ArrayList(i64), points: *std.ArrayList(Point), indices: *std.AutoHashMapUnmanaged(Point, u32), id: i64, point: Point) !u32 {
    const entry = try indices.getOrPut(a, point);
    if (!entry.found_existing) {
        entry.value_ptr.* = @intCast(ids.items.len);
        try ids.append(a, id);
        try points.append(a, point);
    }
    return entry.value_ptr.*;
}

fn pointOf(position: node_store.Location) Point {
    return .{ .lng = position.lon, .lat = position.lat };
}

/// Join the ways of an area to rings. An area at the edge of an extract,
/// where a way or a node is missing, is left out.
fn addParts(gpa: Allocator, a: Allocator, catalog: *const Catalog, positions: []const ?node_store.Location, index: u32, parts: *std.ArrayList(Part), deadline: io.Deadline) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const t = arena.allocator();
    const members = catalog.membersOf(catalog.areas.items[index]);
    const fragments = try t.alloc(polygon.Fragment, members.len);
    for (fragments, members) |*fragment, member| {
        const line = catalog.lines.get(member.way) orelse return;
        if (!line.found) return;
        const points = try t.alloc(geo.PointLL, line.count);
        for (points, positions[line.first..][0..line.count]) |*point, position| point.* = pointOf(position orelse return).toPoint();
        fragment.* = .{ .points = points, .role = member.role };
    }
    var shapes = try polygon.assemble(t, fragments, deadline);
    defer shapes.deinit();
    for (shapes.polygons) |shape| {
        const rings = try a.alloc([]const Point, 1 + shape.holes.len);
        rings[0] = try ringOf(a, shape.outer);
        for (rings[1..], shape.holes) |*ring, hole| ring.* = try ringOf(a, hole);
        var part: Part = .{ .area = index, .rings = rings, .low = rings[0][0], .high = rings[0][0] };
        for (rings[0]) |point| {
            part.low = .{ .lng = @min(part.low.lng, point.lng), .lat = @min(part.low.lat, point.lat) };
            part.high = .{ .lng = @max(part.high.lng, point.lng), .lat = @max(part.high.lat, point.lat) };
        }
        if (areas.fits(part.low, part.high)) try parts.append(a, part);
    }
}

fn ringOf(a: Allocator, source: []const geo.PointLL) ![]const Point {
    const ring = try a.alloc(Point, source.len);
    for (ring, source) |*point, from| point.* = from.toFixed();
    const closed = ring.len > 1 and std.meta.eql(ring[0], ring[ring.len - 1]);
    return ring[0 .. ring.len - @intFromBool(closed)];
}

fn checkAt(deadline: io.Deadline, i: usize) error{DeadlineExceeded}!void {
    if (i % 1024 == 0 and deadline.expired()) return error.DeadlineExceeded;
}
