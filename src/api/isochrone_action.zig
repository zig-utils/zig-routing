// Ported from src/loki/isochrone_action.cc, src/thor/isochrone_action.cc and
// src/tyr/isochrone_serializer.cc (Valhalla 3.9.3).
//! The /isochrone endpoint for the street costings.
const std = @import("std");
const costing = @import("../costing/root.zig");
const geo = @import("../geo/root.zig");
const graph = @import("../graph/root.zig");
const snap = @import("../snap/root.zig");
const candidates = @import("../snap/search.zig");
const linear_snap = @import("../snap/linear.zig");
const http = @import("../server/http.zig");
const io = @import("../infra/io.zig");
const Arena = @import("../infra/arena.zig").Arena;
const search = @import("../search/search.zig");
const Recorder = @import("../search/record.zig").Recorder;
const endpoints = @import("../search/endpoints.zig");
const multi = @import("../search/multi.zig");
const isochrone = @import("../search/isochrone.zig");
const spread = @import("../search/spread.zig");
const sweep = @import("../search/sweep.zig");
const service = @import("service.zig");
const request = @import("request.zig");
const errors = @import("errors.zig");
const street_route = @import("street_route.zig");
const proto = @import("proto/isochrone.zig");
const pbf = @import("pbf.zig");
const Writer = @import("json_writer.zig").Writer;
const Warning = @import("proto/info.zig").CodedDescription.Values;
const Share = @import("../infra/crew.zig").Share;
const Allocator = std.mem.Allocator;
const View = graph.reader.View;
const Interval = isochrone.Interval;

pub const Query = struct { intervals: []const Interval, share: Share = .{} };

/// When and how far every cell around the locations is reached.
pub const Reach = struct {
    grid: isochrone.Grid,
    correlated: []const candidates.PathLocation,
};

pub fn handle(svc: *service.Service, ctx: *http.Ctx, options: *request.Options, res: *http.Response) Allocator.Error!?errors.Failure {
    const view = svc.graph orelse return .{ .code = 171 };
    return run(svc, view, ctx, options, res, null) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Cancelled, error.DeadlineExceeded => blk: {
            res.body.clearRetainingCapacity();
            res.status = 504;
            break :blk null;
        },
        error.InvalidClassFactor => errors.negative_cost,
        error.NoCandidates => .{ .code = 171 },
        else => blk: {
            std.log.err("/isochrone failed ({t})", .{err});
            break :blk .{ .code = 499 };
        },
    };
}

pub fn run(svc: *const service.Service, view: *const View, ctx: *http.Ctx, options: *request.Options, res: *http.Response, recorder: ?*Recorder) !?errors.Failure {
    const a = ctx.arena.allocator();
    const control: search.Control = .{ .deadline = ctx.deadline, .client = ctx.client };
    if (try validate(a, options, svc.limits.isochrone, control)) |failure| return failure;
    if (!street_route.served(options.costing)) return .{ .code = 107, .extra = @tagName(options.costing) };
    switch (options.format) {
        .json, .pbf => {},
        // The grid as an image needs a TIFF writer.
        else => |format| return .{ .code = 107, .extra = @tagName(format) },
    }

    var local_scratch = Arena.init(ctx.arena.backing, ctx.arena.options);
    defer local_scratch.deinit();
    const scratch = ctx.scratch orelse &local_scratch;
    const resolved: linear_snap.Resolved = if (options.linear_cost_factors.len == 0)
        .{}
    else switch (try linear_snap.resolve(view, a, scratch, options.linear_cost_factors, svc.limits.linear_costs, control)) {
        .ok => |features| features,
        .failure => |failure| return failure,
    };
    const intervals = try lines(a, options.contours);
    var clamped: std.ArrayList(costing.base.Warning) = .empty;
    const reach = switch (try street_route.dispatch(.{
        .view = view,
        .arena = ctx.arena,
        .scratch = scratch,
        .options = options,
        .features = if (options.linear_cost_factors.len == 0) null else &resolved.costs,
        .metrics = svc.metrics,
        .control = control,
        .record = &ctx.record,
        .recorder = recorder,
        .reach = .{ .intervals = intervals, .share = svc.share(ctx) },
    }, &clamped)) {
        .reach => |found| found,
        .failure => |failure| return failure,
        .routes, .matrix, .prepared => unreachable,
    };

    ctx.record.mark(.search);
    // Contours come back by metric and then by value, the largest first.
    const contours = try reach.grid.generateContours(a, intervals, .{
        .rings_only = options.polygons,
        .denoise = options.denoise,
        .generalize_m = if (options.generalize) |metres| @max(0, metres) else geo.gridded.optimal_generalization,
    }, control.deadline);
    if (!svc.limits.allow_hard_exclusions and street_route.hardExclusion(options.costing_options orelse .null)) try options.warnings.append(a, 208);
    const warnings = try street_route.responseWarnings(a, options.warnings.items, clamped.items, resolved.failed, control);
    if (options.format == .pbf) {
        try pbf.respond(a, res, options, .{ .isochrone = try encode(a, contours.items, control), .warnings = warnings }, control.deadline);
    } else try json(a, &res.body, options, contours.items, reach.correlated, warnings, control);
    return null;
}

/// Called with the kernel of the request's costing.
pub fn expand(call: street_route.Call, kernel: anytype, query: Query) !street_route.Outcome {
    const a = call.arena.allocator();
    const view = call.view;
    const options = call.options;
    const control = call.control;
    const defaults: candidates.Defaults = .{};
    const correlated = switch (try snap.location.each(view, a, options.locations, defaults, kernel, control.deadline)) {
        .ok => |found| found,
        .failure => |failure| return .{ .failure = failure },
    };
    try street_route.noteIgnoredFilters(a, options, correlated);
    const direction: search.Direction = if (options.reverse or options.date_time_type == .arrive_by) .reverse else .forward;
    const origins = try a.alloc(isochrone.Origin, correlated.len);
    var timing: search.Timing = .{};
    for (options.locations, correlated, origins) |location, found, *origin| {
        try control.check();
        const usable = if (found.edges.len != 0) found.edges else found.filtered_edges;
        const seeds = try a.alloc(endpoints.Candidate, usable.len);
        for (usable, seeds) |edge, *seed| seed.* = .{
            .edge = edge.id,
            .fraction = edge.percent_along,
            .score = @floatCast(edge.distance),
            .begin_node = edge.node == .begin,
            .end_node = edge.node == .end,
            .reach = edge.reach,
            .exclude_closures = found.exclude_closures,
        };
        origin.* = .{ .location = .init(location.lng, location.lat), .seed = .{ .edges = seeds } };
        if (!timing.start.valid and location.date_time != null)
            timing = try multi.startTiming(view, usable[0].id, options.date_time_type, location.date_time, io.wallSeconds(), control);
    }
    const wanted: isochrone.Request = .{
        .origins = origins,
        .contours = query.intervals,
        .mode = switch (options.costing) {
            .pedestrian => .pedestrian,
            .bicycle => .bicycle,
            else => .motor,
        },
        .direction = direction,
        .timing = timing,
        .excluded = try snap.exclusions.resolve(view, a, options, &.{}, defaults, kernel, control.deadline),
    };
    call.mark(.locate);
    // On one thread the tables save nothing, and short trips take longer.
    if (call.recorder == null and query.share.most > 1 and direction == .forward and !timing.start.valid and wanted.excluded.len == 0 and call.features == null) {
        if (street_route.holdTables(call, kernel)) |held| {
            defer held.release();
            const prices: sweep.Prices = .{ .topology = &call.metrics.?.cells.?, .tables = held.tables() };
            if (try spread.run(call.arena.backing, call.arena, view, kernel, prices, wanted, query.share, control)) |result|
                return .{ .reach = .{ .grid = result.grid, .correlated = correlated } };
        }
    }
    var engine = try isochrone.Isochrone(@TypeOf(kernel)).init(call.scratch.allocator(), view);
    defer engine.deinit();
    if (call.recorder) |recorder| engine.engine.search.watch = .{ .recording = recorder };
    const result = try engine.run(call.arena, kernel, wanted, control);
    return .{ .reach = .{ .grid = result.grid, .correlated = correlated } };
}

fn validate(a: Allocator, options: *request.Options, limits: service.IsochroneLimits, control: search.Control) !?errors.Failure {
    if (options.locations.len == 0) return .{ .code = 110 };
    for (options.locations) |*location| location.heading = null;
    if (options.contours.len == 0) return .{ .code = 113 };
    if (options.contours.len > limits.max_contours) return over(a, 152, limits.max_contours);
    for (options.contours) |contour| {
        if (contour.minutes) |minutes| if (minutes > @as(f32, @floatFromInt(limits.max_time_contour))) return over(a, 151, limits.max_time_contour);
        if (contour.km) |km| if (km > @as(f32, @floatFromInt(limits.max_distance_contour))) return over(a, 166, limits.max_distance_contour);
    }
    if (options.costing == .none) return .{ .code = 124 };
    if (options.locations.len > limits.max_locations) return over(a, 150, limits.max_locations);
    for (options.locations, 0..) |first, i| {
        try control.check();
        for (options.locations[i + 1 ..]) |second| {
            const apart: f32 = @floatCast(geo.PointLL.init(first.lng, first.lat).distance(.init(second.lng, second.lat)));
            if (apart > limits.max_distance)
                return .{ .code = 154, .extra = try std.fmt.allocPrint(a, "{d} meters", .{@trunc(limits.max_distance)}) };
        }
    }
    var timed = false;
    for (options.locations) |location| timed = timed or location.date_time != null;
    if (!timed) options.date_time_type = .no_time else if (options.date_time_type == .no_time) options.date_time_type = .depart_at;
    return null;
}

fn over(a: Allocator, code: u16, limit: u64) Allocator.Error!?errors.Failure {
    return .{ .code = code, .extra = try std.fmt.allocPrint(a, "{d}", .{limit}) };
}

/// A contour with a time and a distance asks for two lines.
fn lines(a: Allocator, contours: []const request.Contour) ![]const Interval {
    var out: std.ArrayList(Interval) = .empty;
    try out.ensureTotalCapacityPrecise(a, contours.len * 2);
    for (contours) |contour| {
        if (contour.minutes) |minutes| out.appendAssumeCapacity(.{ .metric = isochrone.time_metric, .value = minutes, .name = "time", .color = contour.color });
        if (contour.km) |km| out.appendAssumeCapacity(.{ .metric = isochrone.distance_metric, .value = km, .name = "distance", .color = contour.color });
    }
    return out.items;
}

/// The color asked for, or a step on the way from red over green to blue.
fn color(a: Allocator, contours: []const geo.gridded.Contour, index: usize) ![]const u8 {
    const wanted = contours[index].interval.color;
    if (wanted.len != 0) return std.fmt.allocPrint(a, "#{s}", .{wanted});
    const count: f32 = @floatFromInt(contours.len);
    const hue = @as(f32, @floatFromInt(index)) * (150 / count);
    const chroma: f32 = 0.5;
    const second = chroma * (1 - @abs(@mod(hue / 60, 2) - 1));
    const base: f32 = 0.25;
    const rgb: [3]f32 = if (hue < 60)
        .{ base + chroma, base + second, base }
    else if (hue < 120)
        .{ base + second, base + chroma, base }
    else
        .{ base, base + chroma, base + second };
    var bytes: [3]u8 = undefined;
    for (rgb, &bytes) |part, *byte| byte.* = @intFromFloat(part * 255 + 0.5);
    return std.fmt.allocPrint(a, "#{x}{x}{x}", .{ bytes[0], bytes[1], bytes[2] });
}

const coordinate_precision = 6;

fn json(a: Allocator, out: *std.ArrayList(u8), options: *const request.Options, contours: []const geo.gridded.Contour, correlated: []const candidates.PathLocation, warnings: []const Warning, control: search.Control) !void {
    var writer: Writer = .init(a, out);
    const w = &writer;
    try w.beginObject();
    try w.beginArrayField("features");
    for (contours, 0..) |contour, i| {
        const paint = try color(a, contours, i);
        switch (contour.geometry) {
            .lines => |paths| for (paths) |path| {
                try beginFeature(w, contour.interval, paint);
                try w.beginArrayField("coordinates");
                try coordinates(w, path, control);
                try w.endArray();
                try endFeature(w, "LineString");
            },
            // One feature holds all polygons of a contour, even none.
            .polygons => |polygons| {
                try beginFeature(w, contour.interval, paint);
                try w.beginArrayField("coordinates");
                for (polygons) |polygon| {
                    if (polygons.len > 1) try w.beginArray();
                    try ring(w, polygon.outer, control);
                    for (polygon.holes) |hole| try ring(w, hole, control);
                    if (polygons.len > 1) try w.endArray();
                }
                try w.endArray();
                try endFeature(w, if (polygons.len > 1) "MultiPolygon" else "Polygon");
            },
        }
    }
    if (options.show_locations) try places(w, options.locations, correlated, control);
    try w.endArray();
    try w.field("type", "FeatureCollection");
    if (options.id) |id| try w.field("id", id);
    if (warnings.len != 0) {
        try w.beginArrayField("warnings");
        for (warnings) |warning| {
            try w.beginObject();
            try w.field("code", warning.code);
            try w.field("text", warning.description);
            try w.endObject();
        }
        try w.endArray();
    }
    try w.endObject();
}

/// Opens a feature and its geometry. The several names of one property
/// serve different viewers.
fn beginFeature(w: *Writer, interval: Interval, paint: []const u8) !void {
    const opacity: f32 = 0.33;
    try w.beginObject();
    w.setPrecision(2);
    try w.beginObjectField("properties");
    try w.field("fill-opacity", opacity);
    try w.field("fillColor", paint);
    try w.field("opacity", opacity);
    try w.field("fill", paint);
    try w.field("fillOpacity", opacity);
    try w.field("color", paint);
    try w.field("contour", interval.value);
    try w.field("metric", interval.name);
    try w.endObject();
    try w.beginObjectField("geometry");
    w.setPrecision(coordinate_precision);
}

fn endFeature(w: *Writer, kind: []const u8) !void {
    try w.field("type", kind);
    try w.endObject();
    try w.field("type", "Feature");
    try w.endObject();
}

/// Polygons keep their rings open. GeoJSON repeats the first point.
fn ring(w: *Writer, points: []const geo.PointLL, control: search.Control) !void {
    try w.beginArray();
    try coordinates(w, points, control);
    if (points.len != 0) try position(w, points[0]);
    try w.endArray();
}

fn coordinates(w: *Writer, points: []const geo.PointLL, control: search.Control) !void {
    for (points, 0..) |point, i| {
        if (i % 1024 == 0) try control.check();
        try position(w, point);
    }
}

fn position(w: *Writer, point: geo.PointLL) !void {
    try w.beginArray();
    try w.float(point.lng);
    try w.float(point.lat);
    try w.endArray();
}

/// Where every location was matched, and where it was asked for.
fn places(w: *Writer, locations: []const request.Location, correlated: []const candidates.PathLocation, control: search.Control) !void {
    w.setPrecision(coordinate_precision);
    for (locations, correlated, 0..) |location, found, index| {
        try control.check();
        const edges = if (found.edges.len != 0) found.edges else found.filtered_edges;
        try w.beginObject();
        try w.beginObjectField("geometry");
        try w.beginArrayField("coordinates");
        for (edges, 0..) |edge, i| {
            // Every edge at a junction matches at the same point.
            const repeated = for (edges[0..i]) |earlier| {
                if (earlier.projected.eql(edge.projected)) break true;
            } else false;
            if (!repeated) try position(w, edge.projected);
        }
        try w.endArray();
        try endPlace(w, "MultiPoint", index, "snapped");
        try w.beginObject();
        try w.beginObjectField("geometry");
        try w.beginArrayField("coordinates");
        try w.float(location.lng);
        try w.float(location.lat);
        try w.endArray();
        try endPlace(w, "Point", index, "input");
    }
}

fn endPlace(w: *Writer, comptime geometry: []const u8, index: usize, comptime kind: []const u8) !void {
    try w.field("type", geometry);
    try w.endObject();
    try w.beginObjectField("properties");
    try w.field("location_index", index);
    try w.field("type", kind);
    try w.endObject();
    try w.field("type", "Feature");
    try w.endObject();
}

fn encode(a: Allocator, contours: []const geo.gridded.Contour, control: search.Control) !proto.Isochrone.Values {
    const intervals = try a.alloc(proto.Isochrone_Interval.Values, contours.len);
    for (contours, intervals) |contour, *interval| {
        const shapes = try a.alloc(proto.Isochrone_Contour.Values, switch (contour.geometry) {
            inline else => |items| items.len,
        });
        switch (contour.geometry) {
            .lines => |paths| for (paths, shapes) |path, *shape| {
                const line = try a.alloc(proto.Isochrone_Geometry.Values, 1);
                line[0] = .{ .coords = try fixed(a, path, false, control) };
                shape.* = .{ .geometries = line };
            },
            .polygons => |polygons| for (polygons, shapes) |polygon, *shape| {
                const rings = try a.alloc(proto.Isochrone_Geometry.Values, 1 + polygon.holes.len);
                rings[0] = .{ .coords = try fixed(a, polygon.outer, true, control) };
                for (polygon.holes, rings[1..]) |hole, *out| out.* = .{ .coords = try fixed(a, hole, true, control) };
                shape.* = .{ .geometries = rings };
            },
        }
        interval.* = .{
            .metric = if (contour.interval.metric == isochrone.time_metric) .time else .distance,
            .metric_value = contour.interval.value,
            .contours = shapes,
        };
    }
    return .{ .intervals = intervals };
}

/// Longitude before latitude, in millionths of a degree. A ring ends where
/// it starts.
fn fixed(a: Allocator, points: []const geo.PointLL, closed: bool, control: search.Control) ![]const i32 {
    const count = points.len + @intFromBool(closed and points.len != 0);
    const out = try a.alloc(i32, count * 2);
    for (0..count) |i| {
        if (i % 1024 == 0) try control.check();
        const point = points[i % points.len];
        out[i * 2] = @intFromFloat(@round(point.lng * 1e6));
        out[i * 2 + 1] = @intFromFloat(@round(point.lat * 1e6));
    }
    return out;
}

test "a ring ends where it starts" {
    const testing = std.testing;
    const corners = [_]geo.PointLL{ .init(1, 2), .init(3, 2), .init(3, 4) };
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    try testing.expectEqualSlices(i32, &.{ 1_000_000, 2_000_000, 3_000_000, 2_000_000, 3_000_000, 4_000_000, 1_000_000, 2_000_000 }, try fixed(a, &corners, true, .{}));
    try testing.expectEqual(6, (try fixed(a, &corners, false, .{})).len);
    try testing.expectEqual(0, (try fixed(a, &.{}, true, .{})).len);
}

test "contour colors run from red over green to blue" {
    var storage: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer storage.deinit();
    var contours: [4]geo.gridded.Contour = undefined;
    for (&contours) |*contour| contour.* = .{ .interval = .{ .metric = 0, .value = 1 }, .geometry = .{ .lines = &.{} } };
    // Worked out by hand from getIntervalColor in Valhalla 3.9.3.
    for ([_][]const u8{ "#bf4040", "#bf8f40", "#9fbf40", "#50bf40" }, 0..) |expected, i|
        try std.testing.expectEqualStrings(expected, try color(storage.allocator(), &contours, i));
    contours[2].interval.color = "ff00aa";
    try std.testing.expectEqualStrings("#ff00aa", try color(storage.allocator(), &contours, 2));
}
