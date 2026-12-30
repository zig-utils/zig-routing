// Ported from src/thor/expansion_action.cc and src/tyr/expansion_serializer.cc
// (Valhalla 3.9.3).
//! The /expansion endpoint: the edges that a route, an isochrone or a matrix
//! looked at.
const std = @import("std");
const geo = @import("../geo/root.zig");
const graph = @import("../graph/root.zig");
const http = @import("../server/http.zig");
const Arena = @import("../infra/arena.zig").Arena;
const search = @import("../search/search.zig");
const record = @import("../search/record.zig");
const service = @import("service.zig");
const request = @import("request.zig");
const errors = @import("errors.zig");
const street_route = @import("street_route.zig");
const isochrone_action = @import("isochrone_action.zig");
const matrix_action = @import("matrix_action.zig");
const proto = @import("proto/expansion.zig");
const TravelMode = @import("proto/common.zig").TravelMode;
const pbf = @import("pbf.zig");
const Writer = @import("json_writer.zig").Writer;
const Allocator = std.mem.Allocator;
const EdgeId = graph.format.EdgeId;
const View = graph.reader.View;
const Event = record.Event;
const Status = proto.Expansion_EdgeStatus;

/// Metres that a line may be off by, about a pixel at zoom level 15.
const default_generalization = 10;

/// Valhalla's invalid edge ID, before the first edge of a path.
const no_edge: u64 = 0x3fffffffffff;

pub fn handle(svc: *service.Service, ctx: *http.Ctx, options: *request.Options, res: *http.Response) Allocator.Error!?errors.Failure {
    const view = svc.graph orelse return .{ .code = 171 };
    return run(svc, view, ctx, options, res) catch |err| street_route.failed("/expansion", err, res);
}

fn run(svc: *const service.Service, view: *const View, ctx: *http.Ctx, options: *request.Options, res: *http.Response) !?errors.Failure {
    const a = ctx.arena.allocator();
    const control: search.Control = .{ .deadline = ctx.deadline, .client = ctx.client };
    var storage = Arena.init(ctx.arena.backing, ctx.arena.options);
    defer storage.deinit();
    // An isochrone settles every edge that it can reach.
    var recorder: record.Recorder = .{ .a = storage.allocator(), .settled_only = options.expansion_action == .isochrone };
    if (try watch(svc, view, ctx, options, &recorder)) |failure| return failure;

    const events = try chosen(a, view, recorder.events.items, options, control);
    const mode: TravelMode = switch (options.costing) {
        .pedestrian => .kPedestrian,
        .bicycle, .bikeshare => .kBicycle,
        else => .kDrive,
    };
    var shapes: Shapes = .{ .a = a, .view = view, .tolerance = options.generalize orelse default_generalization, .control = control };
    if (options.format == .pbf) {
        try pbf.respond(a, res, options, .{ .expansion = try message(a, events, options, mode, &shapes) }, control.deadline);
    } else try json(a, &res.body, events, options, mode, &shapes);
    return null;
}

/// Answer the request that is wrapped, and keep only what it looked at. As in
/// Valhalla a search that finds nothing is no failure here.
fn watch(svc: *const service.Service, view: *const View, ctx: *http.Ctx, options: *request.Options, recorder: *record.Recorder) !?errors.Failure {
    const asked = options.*;
    defer {
        options.action = asked.action;
        options.format = asked.format;
        options.directions_type = asked.directions_type;
        options.generalize = asked.generalize;
    }
    options.action = options.expansion_action;
    options.format = .json;
    options.directions_type = .none;
    options.generalize = null;
    var unused: http.Response = .{ .gpa = ctx.arena.allocator() };
    const result = switch (options.action) {
        .route => street_route.run(svc, view, ctx, options, &unused, recorder),
        .isochrone => isochrone_action.run(svc, view, ctx, options, &unused, recorder),
        .sources_to_targets => matrix_action.run(svc, view, ctx, options, &unused, recorder),
        else => unreachable,
    };
    return result catch |err| if (err == error.NoPath) null else err;
}

/// The events to show, in the order of the searches.
fn chosen(a: Allocator, view: *const View, events: []const Event, options: *const request.Options, control: search.Control) ![]const Event {
    if (!options.skip_opposites and !options.dedupe) return events;
    var kept: std.ArrayList(Event) = .empty;
    var added: std.AutoHashMapUnmanaged(u32, void) = .empty;
    var places: std.AutoHashMapUnmanaged(u32, usize) = .empty;
    for (events, 0..) |event, i| {
        if (i % 1024 == 0) try control.check();
        if (options.skip_opposites) {
            // The direction that comes first costs less.
            if (added.contains(@backingInt(try view.oppEdge(@fromBackingInt(event.edge))))) continue;
            try added.put(a, event.edge, {});
        }
        if (options.dedupe) {
            const place = try places.getOrPut(a, event.edge);
            if (place.found_existing) {
                const known = &kept.items[place.value_ptr.*];
                if (event.settled or !known.settled) known.* = event;
                continue;
            }
            place.value_ptr.* = kept.items.len;
        }
        try kept.append(a, event);
    }
    return kept.items;
}

/// Reads one shape at a time.
const Shapes = struct {
    a: Allocator,
    view: *const View,
    tolerance: f32,
    control: search.Control,
    fixed: std.ArrayList(geo.FixedLL) = .empty,
    line: std.ArrayList(geo.PointLL) = .empty,
    coords: std.ArrayList(i32) = .empty,

    /// Longitude before latitude, in millionths of a degree.
    fn read(self: *Shapes, edge: u32) ![]const i32 {
        try self.control.check();
        const found = try self.view.coldRecordWithDeadline(@fromBackingInt(edge), self.control.deadline);
        try self.fixed.resize(self.a, found.header.point_count);
        try found.decodeShape(self.fixed.items, self.control.deadline);
        self.line.clearRetainingCapacity();
        for (self.fixed.items) |vertex| try self.line.append(self.a, vertex.toTilePoint());
        if (self.tolerance > 0) try geo.line.douglasPeucker(self.a, &self.line, self.tolerance, null);
        self.coords.clearRetainingCapacity();
        for (self.line.items) |point| try self.coords.appendSlice(self.a, &.{ @intFromFloat(@round(point.lng * 1e6)), @intFromFloat(@round(point.lat * 1e6)) });
        return self.coords.items;
    }
};

fn whole(value: f32) u32 {
    return std.math.lossyCast(u32, value);
}

fn idOf(edge: u32) u64 {
    return if (edge == search.no_index) no_edge else edge;
}

fn statusOf(event: Event) Status {
    return if (event.settled) .settled else .reached;
}

fn modeOf(event: Event, mode: TravelMode) TravelMode {
    return if (event.on_foot) .kPedestrian else mode;
}

fn message(a: Allocator, events: []const Event, options: *const request.Options, mode: TravelMode, shapes: *Shapes) !proto.Expansion.Values {
    const wanted = options.expansion_properties;
    const Property = request.ExpansionProperty;
    const column = struct {
        fn of(gpa: Allocator, comptime T: type, asked: std.EnumSet(Property), property: Property, count: usize) ![]T {
            return gpa.alloc(T, if (asked.contains(property)) count else 0);
        }
    }.of;
    const geometries = try a.alloc(proto.Expansion_Geometry.Values, events.len);
    const costs = try column(a, u32, wanted, .cost, events.len);
    const durations = try column(a, u32, wanted, .duration, events.len);
    const distances = try column(a, u32, wanted, .distance, events.len);
    const statuses = try column(a, Status, wanted, .edge_status, events.len);
    const ids = try column(a, u64, wanted, .edge_id, events.len);
    const previous = try column(a, u64, wanted, .pred_edge_id, events.len);
    const types = try column(a, proto.Expansion_ExpansionType, wanted, .expansion_type, events.len);
    const sources = try column(a, u32, wanted, .flow_sources, events.len);
    const modes = try column(a, TravelMode, wanted, .travel_mode, events.len);
    const trees = try column(a, u32, wanted, .expansion_index, events.len);
    for (events, geometries, 0..) |event, *geometry, i| {
        geometry.* = .{ .coords = try a.dupe(i32, try shapes.read(event.edge)) };
        if (costs.len != 0) costs[i] = whole(event.cost);
        if (durations.len != 0) durations[i] = whole(event.secs);
        if (distances.len != 0) distances[i] = event.metres;
        if (statuses.len != 0) statuses[i] = statusOf(event);
        if (ids.len != 0) ids[i] = event.edge;
        if (previous.len != 0) previous[i] = idOf(event.previous);
        if (types.len != 0) types[i] = if (event.reverse) .reverse else .forward;
        if (sources.len != 0) sources[i] = @as(u8, @bitCast(event.sources));
        if (modes.len != 0) modes[i] = modeOf(event, mode);
        if (trees.len != 0) trees[i] = event.tree;
    }
    return .{
        .costs = costs,
        .durations = durations,
        .distances = distances,
        .edge_status = statuses,
        .edge_id = ids,
        .pred_edge_id = previous,
        .expansion_type = types,
        .geometries = geometries,
        .flow_sources = sources,
        .travel_modes = modes,
        .expansion_index = trees,
    };
}

fn json(a: Allocator, out: *std.ArrayList(u8), events: []const Event, options: *const request.Options, mode: TravelMode, shapes: *Shapes) !void {
    const wanted = options.expansion_properties;
    var writer: Writer = .init(a, out);
    const w = &writer;
    try w.beginObject();
    try w.field("type", "FeatureCollection");
    try w.beginArrayField("features");
    w.setPrecision(6);
    for (events) |event| {
        try w.beginObject();
        try w.field("type", "Feature");
        try w.beginObjectField("geometry");
        try w.field("type", "LineString");
        try w.beginArrayField("coordinates");
        const coords = try shapes.read(event.edge);
        for (0..coords.len / 2) |i| {
            try w.beginArray();
            for (coords[i * 2 ..][0..2]) |coord| try w.float(@as(f64, @floatFromInt(coord)) / 1e6);
            try w.endArray();
        }
        try w.endArray();
        try w.endObject();
        try w.beginObjectField("properties");
        if (wanted.contains(.duration)) try w.field("duration", whole(event.secs));
        if (wanted.contains(.distance)) try w.field("distance", event.metres);
        if (wanted.contains(.cost)) try w.field("cost", whole(event.cost));
        if (wanted.contains(.edge_status)) try w.field("edge_status", @as([]const u8, if (event.settled) "s" else "r"));
        if (wanted.contains(.edge_id)) try w.field("edge_id", event.edge);
        if (wanted.contains(.pred_edge_id)) try w.field("pred_edge_id", idOf(event.previous));
        if (wanted.contains(.expansion_type)) try w.field("expansion_type", @as(u32, @intFromBool(event.reverse)));
        if (wanted.contains(.flow_sources)) {
            try w.field("flow_mask_current", event.sources.current);
            try w.field("flow_mask_predicted", event.sources.predicted);
            try w.field("flow_mask_free_flow", event.sources.freeflow);
            try w.field("flow_mask_constrained", event.sources.constrained);
        }
        if (wanted.contains(.travel_mode)) try w.field("travel_mode", @as([]const u8, switch (modeOf(event, mode)) {
            .kPedestrian => "pedestrian",
            .kBicycle => "bicycle",
            else => "drive",
        }));
        if (wanted.contains(.expansion_index)) try w.field("expansion_index", event.tree);
        try w.endObject();
        try w.endObject();
    }
    try w.endArray();
    try w.beginObjectField("properties");
    try w.field("algorithm", @as([]const u8, if (events.len == 0) "" else if (options.expansion_action == .isochrone) "dijkstras" else if (options.costing == .auto_pedestrian) "multimodal_a*" else "unidirectional_astar"));
    try w.endObject();
    try w.endObject();
}
