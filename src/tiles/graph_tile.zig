// Ported from src/loki/tile_action.cc (Valhalla 3.9.3).
const std = @import("std");
const attributes = @import("../api/attributes.zig");
const request = @import("../api/request.zig");
const geo = @import("../geo/root.zig");
const graph = @import("../graph/root.zig");
const Deadline = @import("../infra/io.zig").Deadline;
const mvt = @import("mvt.zig");
const props = @import("graph_tile_attributes.zig");
const incidents_file = @import("../traffic/incidents.zig");
const live = @import("../traffic/live.zig");
const country = @import("../api/country.zig");
const Allocator = std.mem.Allocator;
const Point = geo.PointLL;
const EdgeId = graph.format.EdgeId;
const NodeId = graph.format.NodeId;
const View = graph.reader.View;

const buffer = 128;
const clip_box = geo.AABB.init(-buffer, -buffer, mvt.extent + buffer, mvt.extent + buffer);
const earth_radius = 6_378_137.0;
const pi: f64 = std.math.pi;
const half_world = pi * earth_radius;
const tolerances = [_]f64{ 9781, 4891, 2445, 1223, 611, 306, 153, 76, 38, 19, 10, 5, 2, 1, 0.6, 0.3, 0.15 };

const Projection = struct {
    bounds: geo.AABB,
    west: f64,
    north: f64,
    pixel: f64,

    fn init(tile: request.Tile) Projection {
        const count: f64 = @floatFromInt(@as(u32, 1) << tile.z);
        const x: f64 = @floatFromInt(tile.x);
        const y: f64 = @floatFromInt(tile.y);
        const width = 2 * half_world / count;
        return .{
            .bounds = geo.AABB.init(x / count * 360 - 180, latitude(y + 1, count), (x + 1) / count * 360 - 180, latitude(y, count)),
            .west = -half_world + x * width,
            .north = half_world - y * width,
            .pixel = width / mvt.extent,
        };
    }

    fn latitude(y: f64, count: f64) f64 {
        return std.math.atan(std.math.sinh(pi * (1 - 2 * y / count))) * (180 / pi);
    }

    fn mercator(p: Point) Point {
        const lat = std.math.clamp(p.lat, -89.999999, 89.999999);
        return .{
            .lng = earth_radius * (p.lng * pi / 180),
            .lat = earth_radius * @log(@tan(pi / 4 + lat * pi / 360)),
        };
    }

    fn project(self: Projection, p: Point) Point {
        return .{
            .lng = @round((p.lng - self.west) / self.pixel),
            .lat = @round((self.north - p.lat) / self.pixel),
        };
    }
};

/// `speeds` are the live speeds of each graph that count now.
pub fn render(
    a: Allocator,
    views: []const *const View,
    speeds: []const ?live.View,
    tile: request.Tile,
    zoom: [8]u8,
    filters: attributes.Controller,
    generalize: f32,
    out: *std.ArrayList(u8),
    deadline: Deadline,
) !void {
    if (deadline.expired()) return error.DeadlineExceeded;
    if (tile.z < zoom[0] or (tile.exclude_nodes and tile.exclude_edges and tile.exclude_restrictions and tile.exclude_incidents)) return;
    const projection: Projection = .init(tile);
    const tolerance = tolerances[@min(tile.z, tolerances.len - 1)] * @exp2(-@as(f64, @floatFromInt(tile.z -| (tolerances.len - 1))));
    const epsilon = @as(f64, generalize) * tolerance;
    var edges: mvt.Layer = .init(a, "edges");
    defer edges.deinit();
    var nodes: mvt.Layer = .init(a, "nodes");
    defer nodes.deinit();
    var restrictions: mvt.Layer = .init(a, "access_restrictions");
    defer restrictions.deinit();
    var incidents: Incidents = .{ .layer = .init(a, "incidents"), .texts = .init(a) };
    defer incidents.deinit(a);
    var geometry: Geometry = .{};
    defer geometry.deinit(a);

    for (views, speeds) |view, live_speeds| {
        const index = view.spatial_index orelse continue;
        incidents.begin();
        var seen_edges: std.AutoHashMapUnmanaged(EdgeId, void) = .empty;
        defer seen_edges.deinit(a);
        var seen_nodes: std.AutoHashMapUnmanaged(NodeId, void) = .empty;
        defer seen_nodes.deinit(a);
        var cells = index.cellsInBox(.init(projection.bounds.minx, projection.bounds.miny), .init(projection.bounds.maxx, projection.bounds.maxy));
        while (try cells.next(deadline)) |cell| {
            var candidates = cell.edges();
            while (try candidates.next()) |id| {
                if (deadline.expired()) return error.DeadlineExceeded;
                if ((try seen_edges.getOrPut(a, id)).found_existing) continue;
                const edge = try view.edge(id);
                const class = try view.class(edge.cls.class_id);
                if (tile.z < zoom[class.category.road_class]) continue;
                const record = try view.coldRecordWithDeadline(id, deadline);
                try geometry.prepare(a, projection, record, epsilon, deadline);
                if (geometry.parts.items.len == 0) continue;
                const twin_id = try view.oppEdge(id);
                const twin = try view.edge(twin_id);
                if (!tile.exclude_incidents) if (view.live_traffic) |marks| {
                    for ([_]EdgeId{ id, twin_id }) |one| {
                        const known = marks.record(one) orelse continue;
                        if (known.has_incidents) try incidents.add(a, view, one, projection, epsilon, filters, deadline);
                    }
                };
                var has_line = false;
                const limited = !tile.exclude_restrictions and record.access_limits.len != 0;
                const drawn = limited or !tile.exclude_edges;
                const edge_values = if (tile.exclude_edges) null else try props.edgeProperties(view, filters, id, edge, class, twin_id, twin, record, live_speeds);
                // A shared shape can have separate directional edge info.
                // Valhalla bins one feature per distinct name record.
                const separate = record.reverse_references != null;
                const reverse_values = if (tile.exclude_edges or !separate)
                    null
                else
                    try props.edgeProperties(view, filters, twin_id, twin, try view.class(twin.cls.class_id), id, edge, record, live_speeds);
                for (geometry.parts.items) |part| {
                    if (deadline.expired()) return error.DeadlineExceeded;
                    const points = try geometry.quantize(a, part, deadline);
                    if (points.len < 2) continue;
                    has_line = true;
                    if (!drawn) break;
                    if (edge_values) |known| try edges.addLine(@backingInt(id), points, known.slice(), deadline);
                    if (limited) try addRestrictions(&restrictions, points, record, .{ id, twin_id }, record.reverse, deadline);
                    if (!separate) continue;
                    for (0..points.len / 2) |i| {
                        if (i % 256 == 0 and deadline.expired()) return error.DeadlineExceeded;
                        std.mem.swap(mvt.Point, &points[i], &points[points.len - 1 - i]);
                    }
                    if (reverse_values) |known| try edges.addLine(@backingInt(twin_id), points, known.slice(), deadline);
                    if (limited) try addRestrictions(&restrictions, points, record, .{ twin_id, id }, !record.reverse, deadline);
                }
                if (!tile.exclude_nodes and has_line) {
                    for ([_]u32{ edge.head, twin.head }) |raw_node| {
                        const node: NodeId = @fromBackingInt(raw_node);
                        if ((try seen_nodes.getOrPut(a, node)).found_existing) continue;
                        const location = (try view.coordinate(node)).toTilePoint();
                        const position = projection.project(Projection.mercator(location));
                        if (!clip_box.covers(position)) continue;
                        const values = try props.nodeProperties(view, filters, node);
                        try nodes.addPoint(raw_node, try mvt.roundPoint(position.lng, position.lat), values.slice(), deadline);
                    }
                }
            }
        }
    }
    try edges.write(out, deadline);
    try nodes.write(out, deadline);
    try restrictions.write(out, deadline);
    try incidents.layer.write(out, deadline);
}

/// One feature for each restriction of a street, first those of `ids[0]`,
/// which runs along `points`, then those of the opposite direction.
fn addRestrictions(layer: *mvt.Layer, points: []const mvt.Point, record: graph.cold.Record, ids: [2]EdgeId, reverse: bool, deadline: Deadline) !void {
    for (ids, [_]bool{ !reverse, reverse }) |id, forward| {
        var limits: graph.cold.Record.Limits = .{ .remaining = record.access_limits, .forward = forward };
        var index: u64 = 0;
        while (limits.next()) |limit| : (index += 1) {
            if (deadline.expired()) return error.DeadlineExceeded;
            const values = [_]mvt.Property{
                .{ .key = "edge_id", .value = .{ .unsigned = @backingInt(id) } },
                .{ .key = "type", .value = .{ .unsigned = @backingInt(limit.attr.kind) } },
                .{ .key = "modes", .value = .{ .unsigned = limit.modes() } },
                .{ .key = "except_destination", .value = .{ .boolean = limit.attr.except_destination } },
                .{ .key = "value", .value = switch (limit.attr.kind) {
                    .hazmat, .destination_allowed => .{ .boolean = limit.value != 0 },
                    .maxheight, .maxwidth, .maxlength, .maxweight, .maxaxleload => .{ .float = @as(f32, @floatFromInt(limit.value)) * 0.01 },
                    else => .{ .unsigned = limit.value },
                } },
            };
            try layer.addLine(@as(u64, @backingInt(id)) << 16 | index, points, &values, deadline);
        }
    }
}

const Incidents = struct {
    layer: mvt.Layer,
    opened: ?incidents_file.Source.Opened = null,
    missing: bool = false,
    part: std.ArrayList(Point) = .empty,
    geometry: Geometry = .{},
    /// The layer keeps its texts by reference.
    texts: std.heap.ArenaAllocator,

    /// Each graph has a file of its own.
    fn begin(self: *Incidents) void {
        if (self.opened) |file| file.close();
        self.opened = null;
        self.missing = false;
    }

    fn deinit(self: *Incidents, a: Allocator) void {
        self.layer.deinit();
        if (self.opened) |file| file.close();
        self.part.deinit(a);
        self.geometry.deinit(a);
        self.texts.deinit();
    }

    fn add(self: *Incidents, a: Allocator, view: *const View, id: EdgeId, projection: Projection, epsilon: f64, filters: attributes.Controller, deadline: Deadline) !void {
        if (self.missing) return;
        if (self.opened == null) self.opened = incidents_file.open(view.incidents);
        const file = (self.opened orelse {
            self.missing = true;
            return;
        }).view;
        const places = file.on(id);
        if (places.len == 0) return;
        const record = try view.coldRecordWithDeadline(id, deadline);
        const line = try self.texts.allocator().alloc(Point, record.header.point_count);
        try record.decodeTilePoints(line, deadline);
        for (places) |place| {
            if (deadline.expired()) return error.DeadlineExceeded;
            var meta = try file.read(self.texts.allocator(), place.incident);
            const names = try view.nodeAdmin(@fromBackingInt((try view.edge(id)).head));
            meta.iso_3166_1_alpha2 = names.country_iso;
            meta.iso_3166_1_alpha3 = country.alpha3(names.country_iso) orelse "";
            const values = try props.incidentProperties(self.texts.allocator(), filters, meta);
            self.part.clearRetainingCapacity();
            try self.part.appendSlice(a, line);
            geo.line.trimShapePct(place.begin, place.end, &self.part);
            const single = place.begin == place.end;
            const shown: ?Point = if (meta.display_ll) |at|
                (if (at.lat != null and at.lng != null) Point.init(at.lng.?, at.lat.?) else null)
            else if (single and self.part.items.len != 0) self.part.items[0] else null;
            if (shown) |point| {
                const position = projection.project(Projection.mercator(point));
                if (clip_box.covers(position)) try self.layer.addPoint(meta.id, try mvt.roundPoint(position.lng, position.lat), values.slice(), deadline);
            }
            if (single) continue;
            try self.geometry.lay(a, projection, self.part.items, epsilon, deadline);
            for (self.geometry.parts.items) |part| {
                const points = try self.geometry.quantize(a, part, deadline);
                if (points.len > 1) try self.layer.addLine(meta.id, points, values.slice(), deadline);
            }
        }
    }
};

const Geometry = struct {
    vertices: std.ArrayList(graph.format.Coordinate) = .empty,
    plane: std.ArrayList(Point) = .empty,
    clipped: std.ArrayList(Point) = .empty,
    parts: std.ArrayList(geo.polygon.LineRange) = .empty,
    points: std.ArrayList(mvt.Point) = .empty,

    fn deinit(self: *Geometry, a: Allocator) void {
        self.vertices.deinit(a);
        self.plane.deinit(a);
        self.clipped.deinit(a);
        self.parts.deinit(a);
        self.points.deinit(a);
    }

    fn prepare(self: *Geometry, a: Allocator, p: Projection, record: graph.cold.Record, epsilon: f64, deadline: Deadline) !void {
        try self.vertices.resize(a, record.header.point_count);
        try record.decodeShape(self.vertices.items, deadline);
        return self.lay(a, p, self.vertices.items, epsilon, deadline);
    }

    /// The parts of a line inside the tile.
    fn lay(self: *Geometry, a: Allocator, p: Projection, line: anytype, epsilon: f64, deadline: Deadline) !void {
        self.parts.clearRetainingCapacity();
        self.clipped.clearRetainingCapacity();
        if (line.len == 0) return;
        try self.plane.resize(a, line.len);
        var crosses = false;
        var previous = tilePoint(line[0]);
        for (line, self.plane.items, 0..) |vertex, *projected, i| {
            if (i % 256 == 0 and deadline.expired()) return error.DeadlineExceeded;
            const v = tilePoint(vertex);
            if (!crosses) crosses = p.bounds.covers(v) or geo.polygon.clipSegment(previous, v, p.bounds) != null;
            previous = v;
            projected.* = Projection.mercator(v);
        }
        if (!crosses) return;
        if (epsilon > 0.5) try geo.line.douglasPeuckerPlanar(a, &self.plane, epsilon, deadline);
        for (self.plane.items, 0..) |*v, i| {
            if (i % 256 == 0 and deadline.expired()) return error.DeadlineExceeded;
            v.* = p.project(v.*);
        }
        try geo.polygon.clipPolyline(a, self.plane.items, clip_box, &self.clipped, &self.parts, deadline);
    }

    fn tilePoint(vertex: anytype) Point {
        return if (@TypeOf(vertex) == Point) vertex else vertex.toTilePoint();
    }

    fn quantize(self: *Geometry, a: Allocator, part: geo.polygon.LineRange, deadline: Deadline) ![]mvt.Point {
        self.points.clearRetainingCapacity();
        for (self.clipped.items[part.start..part.end], 0..) |p, i| {
            if (i % 256 == 0 and deadline.expired()) return error.DeadlineExceeded;
            const point = try mvt.roundPoint(p.lng, p.lat);
            if (self.points.items.len != 0) {
                const prev = self.points.items[self.points.items.len - 1];
                if (point.x == prev.x and point.y == prev.y) continue;
            }
            try self.points.append(a, point);
        }
        return self.points.items;
    }
};
