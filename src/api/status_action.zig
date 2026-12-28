// Ported from src/loki/status_action.cc and src/tyr/serializers.cc (Valhalla 3.9.3).
//! The /status endpoint: the version, the graph's age and the actions served.
//! Verbose, it also tells what the graph has data for. All of it comes from
//! the headers and from sections of a few bytes, so a health check stays cheap.
const std = @import("std");
const http = @import("../server/http.zig");
const graph = @import("../graph/root.zig");
const service = @import("service.zig");
const errors = @import("errors.zig");
const json_writer = @import("json_writer.zig");
const pbf = @import("pbf.zig");
const street_route = @import("street_route.zig");
const Status = @import("proto/status.zig").Status;
const version = @import("build_options").version;
const Allocator = std.mem.Allocator;

/// Zone boundaries are data of their own, with a licence that asks for this.
const attributions = [_][]const u8{graph.timezone.attribution};

pub fn handle(svc: *service.Service, ctx: *http.Ctx, options: *service.Options, res: *http.Response) Allocator.Error!?errors.Failure {
    const a = ctx.arena.allocator();
    var status: Status.Values = .{ .version = version, .tileset_last_modified = svc.tileset_last_modified };
    var actions: std.ArrayList([]const u8) = .empty;
    for (std.enums.values(service.Action)) |action| {
        if (svc.handlers[@backingInt(action)] == null or std.mem.indexOfScalar(service.Action, svc.actions, action) == null) continue;
        try actions.append(a, @tagName(action));
    }
    status.available_actions = actions.items;
    if (options.verbose and svc.allow_status_verbose) {
        status.has_tiles = svc.graph != null;
        status.has_admins = if (svc.graph) |view| if (view.admin_index) |index| index.regions.len != 0 else false else false;
        status.has_timezones = if (svc.graph) |view| view.tz_rules != null else false;
        status.has_live_traffic = if (svc.graph) |view| view.live_traffic != null else false;
        status.has_transit_tiles = if (svc.graph) |view| if (view.transit_stops) |stops| stops.len != 0 else false else false;
        if (svc.graph) |view| {
            // None is written as zero.
            if (view.datasetId()) |id| if (id != 0) {
                status.osm_changeset = id;
            };
            if (view.coverage) |bounds| status.bbox = try extent(a, bounds[0]);
        }
    }
    const warnings = street_route.responseWarnings(a, options.warnings.items, &.{}, "", .{ .deadline = ctx.deadline }) catch |err| return stopped(err, res);
    if (options.format == .pbf) {
        pbf.respond(a, res, options, .{ .status = status, .warnings = warnings }, ctx.deadline) catch |err| return stopped(err, res);
        return null;
    }

    var writer = json_writer.Writer.init(res.gpa, &res.body);
    try writer.beginObject();
    try writer.field("version", status.version);
    try writer.field("tileset_last_modified", status.tileset_last_modified);
    try writer.beginArrayField("available_actions");
    for (actions.items) |name| try writer.string(name);
    try writer.endArray();
    inline for (.{ "has_tiles", "has_admins", "has_timezones", "has_live_traffic", "has_transit_tiles", "osm_changeset" }) |name| {
        if (@field(status, name)) |value| try writer.field(name, value);
    }
    if (status.bbox) |bbox| {
        try writer.key("bbox");
        try writer.raw(bbox);
    }
    if (status.has_timezones orelse false) {
        try writer.beginArrayField("attributions");
        for (attributions) |text| try writer.string(text);
        try writer.endArray();
    }
    if (warnings.len != 0) {
        try writer.beginArrayField("warnings");
        for (warnings) |warning| {
            try writer.beginObject();
            try writer.field("code", warning.code);
            try writer.field("text", warning.description);
            try writer.endObject();
        }
        try writer.endArray();
    }
    try writer.endObject();
    return null;
}

fn stopped(err: anyerror, res: *http.Response) Allocator.Error!?errors.Failure {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    res.body.clearRetainingCapacity();
    if (err == error.Cancelled or err == error.DeadlineExceeded) {
        res.status = 504;
        return null;
    }
    return .{ .code = 199 };
}

/// The bounds as GeoJSON. Valhalla draws the outline of its tiles here, also
/// as a collection of features. Bounds across the antimeridian are two boxes.
fn extent(a: Allocator, bounds: graph.format.Bounds) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var writer = json_writer.Writer.init(a, &out);
    writer.setPrecision(7);
    try writer.beginObject();
    try writer.field("type", @as([]const u8, "FeatureCollection"));
    try writer.beginArrayField("features");
    const half_turn = 1_800_000_000;
    if (bounds.west <= bounds.east) {
        try box(&writer, bounds);
    } else {
        try box(&writer, .{ .west = bounds.west, .south = bounds.south, .east = half_turn, .north = bounds.north });
        try box(&writer, .{ .west = -half_turn, .south = bounds.south, .east = bounds.east, .north = bounds.north });
    }
    try writer.endArray();
    try writer.endObject();
    return out.items;
}

fn box(writer: *json_writer.Writer, bounds: graph.format.Bounds) Allocator.Error!void {
    try writer.beginObject();
    try writer.field("type", @as([]const u8, "Feature"));
    try writer.beginObjectField("properties");
    try writer.endObject();
    try writer.beginObjectField("geometry");
    try writer.field("type", @as([]const u8, "Polygon"));
    try writer.beginArrayField("coordinates");
    try writer.beginArray();
    // Counterclockwise, as the outline of an area is.
    for ([_][2]i32{
        .{ bounds.west, bounds.south },
        .{ bounds.east, bounds.south },
        .{ bounds.east, bounds.north },
        .{ bounds.west, bounds.north },
        .{ bounds.west, bounds.south },
    }) |corner| {
        try writer.beginArray();
        for (corner) |degrees| try writer.float(@as(f64, @floatFromInt(degrees)) / 1e7);
        try writer.endArray();
    }
    try writer.endArray();
    try writer.endArray();
    try writer.endObject();
    try writer.endObject();
}

test "bounds as GeoJSON" {
    var storage: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    try std.testing.expectEqualStrings(
        \\{"type":"FeatureCollection","features":[{"type":"Feature","properties":{},"geometry":{"type":"Polygon","coordinates":[[[5.1,52.0],[5.2000001,52.0],[5.2000001,52.25],[5.1,52.25],[5.1,52.0]]]}}]}
    , try extent(a, .{ .west = 51_000_000, .south = 520_000_000, .east = 52_000_001, .north = 522_500_000 }));
    try std.testing.expectEqualStrings(
        \\{"type":"FeatureCollection","features":[{"type":"Feature","properties":{},"geometry":{"type":"Polygon","coordinates":[[[177.0,-18.0],[180.0,-18.0],[180.0,-16.0],[177.0,-16.0],[177.0,-18.0]]]}},{"type":"Feature","properties":{},"geometry":{"type":"Polygon","coordinates":[[[-180.0,-18.0],[-179.0,-18.0],[-179.0,-16.0],[-180.0,-16.0],[-180.0,-18.0]]]}}]}
    , try extent(a, .{ .west = 1_770_000_000, .south = -180_000_000, .east = -1_790_000_000, .north = -160_000_000 }));
}
