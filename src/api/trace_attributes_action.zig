// Ported from src/loki/trace_route_action.cc and
// src/thor/trace_attributes_action.cc (Valhalla 3.9.3).
const std = @import("std");
const costing = @import("../costing/root.zig");
const graph = @import("../graph/root.zig");
const geo = @import("../geo/root.zig");
const match = @import("../match/root.zig");
const kernels = @import("../match/kernel.zig");
const snap = @import("../snap/search.zig");
const linear = @import("../costing/linear.zig");
const linear_snap = @import("../snap/linear.zig");
const http = @import("../server/http.zig");
const Arena = @import("../infra/arena.zig").Arena;
const io = @import("../infra/io.zig");
const traffic_live = @import("../traffic/live.zig");
const search = @import("../search/search.zig");
const endpoints = @import("../search/endpoints.zig");
const legs = @import("../search/legs.zig");
const live_cuts = @import("../search/live_cuts.zig");
const live = @import("../traffic/live.zig");
const tripleg = @import("../search/tripleg.zig");
const service = @import("service.zig");
const model = @import("trip.zig");
const request = @import("request.zig");
const serializer = @import("trace_serializer.zig");
const errors = @import("errors.zig");
const Attributes = @import("attributes.zig").Controller;
const pbf = @import("pbf.zig");
const recosts = @import("recosts.zig");
const Warning = @import("proto/info.zig").CodedDescription.Values;
const Tracepoint = @import("osrm.zig").Tracepoint;
const Allocator = std.mem.Allocator;
const View = graph.reader.View;

pub fn handle(svc: *service.Service, ctx: *http.Ctx, options: *request.Options, res: *http.Response) Allocator.Error!?errors.Failure {
    const view = svc.graph orelse return .{ .code = 171 };
    return run(svc, view, ctx, options, res) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Cancelled, error.DeadlineExceeded => blk: {
            res.body.clearRetainingCapacity();
            res.status = 504;
            break :blk null;
        },
        error.InvalidClassFactor => errors.negative_cost,
        error.NoEdgeWalk => .{ .code = 443, .extra = "edge_walk algorithm failed to find exact route match.  Try using shape_match:'walk_or_snap' to fallback to map-matching algorithm" },
        error.NoCandidates => .{ .code = 443 },
        error.NoMatch, error.InvalidTraceRoute, error.InvalidTracePath, error.DisconnectedPath, error.TransitionMemoryLimit => .{ .code = 444, .extra = switch (options.trace.shape_match) {
            .map_snap => "map_snap algorithm failed to snap the shape points to the correct shape.",
            else => "walk_or_snap algorithm failed to snap the shape points to the correct shape.",
        } },
        error.InvalidMeasurement, error.InvalidSigmaZ => .{ .code = 424 },
        error.InvalidInterpolationDistance, error.InvalidTransitionOption => .{ .code = 158 },
        else => .{ .code = 171 },
    };
}

/// A trace on the network, with the warnings that belong in the answer.
pub const Matched = union(enum) {
    trip: struct { trip: model.Trip, warnings: []const Warning, points: ?[]const ?Tracepoint = null },
    failure: errors.Failure,
};

/// What an answer has beside the way itself.
const Extras = struct {
    vehicles: []const recosts.Vehicle,
    elevation: ?@import("../elevation/root.zig").Source,
    speeds: ?live.View,
};

const Matching = struct {
    trip: model.Trip,
    /// Every point of the trace, for the format that lists them.
    points: ?[]const ?Tracepoint = null,
    /// From the options of the vehicles that price the trace again.
    warnings: []const costing.base.Warning = &.{},
};

/// Match the trace of a request. /trace_attributes gets one leg for every
/// path, with its gaps, and /trace_route gets routes with their legs.
pub fn matched(svc: *const service.Service, view: *const View, ctx: *http.Ctx, options: *request.Options) !Matched {
    const a = ctx.arena.allocator();
    const control: search.Control = .{ .deadline = ctx.deadline, .client = ctx.client };
    if (try validate(a, options, svc.limits.trace, svc.trace.default.breakage_distance, control)) |failure| return .{ .failure = failure };
    const resolved: linear_snap.Resolved = if (options.linear_cost_factors.len == 0)
        .{}
    else blk: {
        var local_scratch = Arena.init(ctx.arena.backing, ctx.arena.options);
        defer local_scratch.deinit();
        const scratch = ctx.scratch orelse &local_scratch;
        switch (try linear_snap.resolve(view, a, scratch, options.linear_cost_factors, svc.limits.linear_costs, control)) {
            .ok => |features| break :blk features,
            .failure => |failure| return .{ .failure = failure },
        }
    };
    const features: ?*const linear.Table = if (options.linear_cost_factors.len == 0) null else &resolved.costs;
    const attrs = try options.tripAttributes(options.action == .trace_attributes, control.deadline);
    const values = options.costing_options orelse .null;
    const object = if (values == .object) values.object.get(@tagName(options.costing)) orelse .null else .null;
    var warnings: std.ArrayList(costing.base.Warning) = .empty;
    const matching = switch (options.costing) {
        .auto, .bus, .taxi, .auto_pedestrian => |mode| try motorTrip(
            costing.auto,
            view,
            ctx,
            options,
            attrs,
            svc,
            try costing.auto.parse(a, switch (mode) {
                .bus => .bus,
                .taxi => .taxi,
                else => .auto,
            }, object, &warnings, control.deadline),
            if (mode == .bus) .kAutoBus else .kCar,
            features,
            control,
        ),
        .truck => try motorTrip(costing.truck, view, ctx, options, attrs, svc, try costing.truck.parse(a, object, &warnings, control.deadline), .kTruck, features, control),
        .motorcycle, .motor_scooter => |mode| try motorTrip(costing.motorcycle, view, ctx, options, attrs, svc, try costing.motorcycle.parse(a, if (mode == .motorcycle) .motorcycle else .motor_scooter, object, &warnings, control.deadline), if (mode == .motorcycle) .kMotorcycle else .kMotorScooter, features, control),
        .bicycle => blk: {
            var raw = try costing.bicycle.parse(a, object, &warnings, control.deadline);
            if (features) |costs| raw.may_allow_edges = costs.has_allow;
            const profile = try costing.bicycle.Model.canonicalize(raw);
            const tables = try compile(costing.bicycle, view, a, profile, control);
            const kernel: kernels.Active(costing.bicycle) = .{ .profile = &profile, .tables = &tables, .features = features };
            const travel: model.BicycleType = @fromBackingInt(@backingInt(profile.bicycle_type));
            break :blk try matchTrip(view, ctx, options, attrs, svc, kernel, .{ .bicycle = travel }, control);
        },
        .pedestrian, .bikeshare, .transit => |mode| blk: {
            const walk_opts = if (values == .object) values.object.get("pedestrian") orelse .null else .null;
            var raw = try costing.pedestrian.parse(a, walk_opts, &warnings, control.deadline);
            if (features) |costs| raw.may_allow_edges = costs.has_allow;
            const profile = try costing.pedestrian.Model.canonicalize(raw);
            const tables = try compile(costing.pedestrian, view, a, profile, control);
            const kernel: kernels.Active(costing.pedestrian) = .{ .profile = &profile, .tables = &tables, .bikeshare = mode == .bikeshare, .features = features };
            const travel: model.PedestrianType = @fromBackingInt(@backingInt(profile.transport));
            break :blk try matchTrip(view, ctx, options, attrs, svc, kernel, .{ .pedestrian = travel }, control);
        },
        .multimodal => return .{ .failure = .{ .code = 140, .extra = @tagName(options.action) } },
        .none => unreachable,
    };
    ctx.record.mark(.search);
    try warnings.appendSlice(a, matching.warnings);
    const standard_warnings = options.warnings.items.len + warnings.items.len;
    const failed_lines = resolved.failed.len != 0;
    const response_warnings = try a.alloc(Warning, standard_warnings + @intFromBool(failed_lines));
    for (options.warnings.items, response_warnings[0..options.warnings.items.len]) |code, *out| {
        try control.check();
        out.* = .{ .code = code, .description = errors.warningText(code) orelse "" };
    }
    for (warnings.items, response_warnings[options.warnings.items.len..standard_warnings]) |warning, *out| {
        try control.check();
        out.* = .{ .code = costing.base.Warning.code, .description = try warning.description(a) };
    }
    if (failed_lines) response_warnings[standard_warnings] = .{
        .code = 216,
        .description = try std.fmt.allocPrint(a, "{s}{s}", .{ errors.warningText(216).?, resolved.failed }),
    };
    return .{ .trip = .{ .trip = matching.trip, .warnings = response_warnings, .points = matching.points } };
}

fn run(svc: *const service.Service, view: *const View, ctx: *http.Ctx, options: *request.Options, res: *http.Response) !?errors.Failure {
    const a = ctx.arena.allocator();
    const control: search.Control = .{ .deadline = ctx.deadline, .client = ctx.client };
    const trip, const response_warnings = switch (try matched(svc, view, ctx, options)) {
        .trip => |found| .{ found.trip, found.warnings },
        .failure => |failure| return failure,
    };
    const attrs = try options.tripAttributes(true, control.deadline);
    if (options.format == .pbf) {
        try pbf.respond(a, res, options, .{ .trip = trip, .warnings = response_warnings }, control.deadline);
    } else {
        try serializer.json(a, &res.body, trip, options, attrs, response_warnings, control.deadline);
    }
    return null;
}

fn motorTrip(comptime m: type, view: *const View, ctx: *http.Ctx, options: *const request.Options, attrs: Attributes, svc: *const service.Service, options_raw: m.Model.Options, vehicle: model.VehicleType, features: ?*const linear.Table, control: search.Control) !Matching {
    const a = ctx.arena.allocator();
    var raw = options_raw;
    if (features) |costs| raw.may_allow_edges = costs.has_allow;
    const profile = try m.Model.canonicalize(raw);
    const tables = try compile(m, view, a, profile, control);
    const kernel: kernels.Motor(m) = .{
        .profile = &profile,
        .tables = &tables,
        .arena = a,
        .control = control,
        .features = features,
        .traffic = .{
            .observations = view.speedOverlays(@intCast(@max(0, io.wallSeconds())), traffic_live.default_max_age_seconds),
            .forecasts = view.predicted_traffic,
        },
    };
    return matchTrip(view, ctx, options, attrs, svc, kernel, .{ .drive = vehicle }, control);
}

fn compile(comptime m: type, view: *const View, a: Allocator, profile: m.Profile, control: search.Control) !costing.compiled.Compiled {
    const classes = view.classes orelse return error.MissingClassTable;
    const factors = try a.alloc(f32, classes.len);
    return costing.compiled.compileInto(m.Model, profile, classes, factors, control.deadline);
}

fn validate(a: Allocator, options: *request.Options, limits: service.TraceLimits, default_breakage: f32, control: search.Control) !?errors.Failure {
    if (options.costing == .none) return .{ .code = 124 };
    const size = options.shape.len;
    if (size == 0) return .{ .code = 114 };
    if (size == 1) return .{ .code = 123 };
    const max_shape = limits.max_shape;
    if (size > max_shape)
        return .{ .code = 153, .extra = try std.fmt.allocPrint(a, "({d}). The limit is {d}", .{ size, max_shape }) };
    const max_distance = limits.max_distance * @as(f32, if (options.trace.shape_match == .edge_walk) 5 else 1);
    const breakage = options.trace.breakage_distance orelse default_breakage;
    var crow_distance: f32 = 0;
    var can_match = false;
    for (options.shape[0 .. size - 1], options.shape[1..], 0..) |start, end, i| {
        if (i % 256 == 0) try control.check();
        const from = geo.PointLL.init(start.lng, start.lat);
        const to = geo.PointLL.init(end.lng, end.lat);
        const distance: f32 = @floatCast(from.distance(to));
        crow_distance += distance;
        can_match = can_match or distance <= breakage;
        if (crow_distance > max_distance)
            return .{ .code = 154, .extra = try std.fmt.allocPrint(a, "{d} meters", .{@trunc(max_distance)}) };
    }
    if (!can_match) return .{ .code = 172, .extra = try std.fmt.allocPrint(a, "{d} meters", .{@trunc(@max(0, breakage))}) };
    options.trace.alternates = @min(options.trace.alternates, @min(limits.max_alternates, std.math.maxInt(u32) - 1));
    const max_alternate_shape = limits.max_alternates_shape;
    if (options.trace.shape_match == .map_snap and options.trace.alternates != 0 and size > max_alternate_shape)
        return .{ .code = 153, .extra = try std.fmt.allocPrint(a, "({d}). The best paths shape limit is {d}", .{ size, max_alternate_shape }) };
    const gps = options.trace.gps_accuracy orelse 0;
    const radius = options.trace.search_radius orelse 0;
    const turn = options.trace.turn_penalty_factor orelse 0;
    if (!(gps >= 0 and gps <= limits.max_gps_accuracy and radius >= 0 and radius <= limits.max_search_radius and turn >= 0))
        return .{ .code = 158 };
    return null;
}

fn matchTrip(view: *const View, ctx: *http.Ctx, options: *const request.Options, attrs: Attributes, svc: *const service.Service, kernel: anytype, travel: tripleg.Travel, control: search.Control) !Matching {
    const a = ctx.arena.allocator();
    const settings = svc.trace;
    const trace = options.trace;
    const len = options.shape.len;
    const measurements = try a.alloc(match.candidates.Measurement, len);
    const accuracy = settings.value("gps_accuracy", trace.gps_accuracy);
    const radius = settings.value("search_radius", trace.search_radius);
    for (options.shape, measurements, 0..) |location, *measurement, i| {
        if (i % 256 == 0) try control.check();
        measurement.* = .{
            .point = .init(location.lng, location.lat),
            .gps_accuracy = if (location.accuracy) |m| @floatFromInt(m) else accuracy,
            .search_radius = if (location.radius) |m| @floatFromInt(m) else radius,
            .epoch_time = location.time,
            .stop_type = location.type,
        };
    }
    const origin = try snap.search(view, a, match.route.endpoint(options.shape[0]), .{}, kernel, control.deadline);
    const target = try snap.search(view, a, match.route.endpoint(options.shape[len - 1]), .{}, kernel, control.deadline);
    if (origin.edges.len == 0 or target.edges.len == 0) return error.MissingTraceCorrelation;

    // Transit costing starts at pedestrian correlations for an exact walk.
    // Street transition searches cannot traverse scheduled transit rides.
    const transit_walk = options.costing == .transit;
    if (transit_walk and trace.shape_match == .map_snap) return error.NoMatch;

    // Router searches rewind the result arena between candidate columns.
    // Their retained pages and the shape cache have a separate lifetime.
    var local_scratch = Arena.init(ctx.arena.backing, ctx.arena.options);
    defer local_scratch.deinit();
    const workspace = (ctx.scratch orelse &local_scratch).allocator();
    var finder = match.candidates.Finder.init(view, workspace, .{ .max_search_radius = settings.default.max_search_radius });
    defer finder.deinit();
    const Router = match.routing.Router(@TypeOf(kernel));
    var router = try Router.init(workspace, view, Router.default_scratch_bytes);
    defer router.deinit();
    const emission = try match.emission.Model.init(settings.default.sigma_z);
    const transition = try match.transition.Model.init(.{
        .beta = settings.default.beta,
        .breakage_distance_m = settings.value("breakage_distance", trace.breakage_distance),
        .max_route_distance_factor = settings.default.max_route_distance_factor,
        .max_route_time_factor = settings.default.max_route_time_factor,
        .turn_penalty_factor = settings.value("turn_penalty_factor", trace.turn_penalty_factor),
    });
    const results = match.route.resolve(ctx.arena, &finder, &router, kernel, measurements, emission, transition, .{
        .shape_match = if (transit_walk) .edge_walk else trace.shape_match,
        .use_timestamps = trace.use_timestamps,
        .require_timestamps = false,
        // A route breaks up at gaps, which leaves no room for others.
        .best_paths = if (options.action == .trace_route) 1 else trace.alternates + 1,
        .interpolation_distance = settings.value("interpolation_distance", trace.interpolation_distance),
        .correlated = .{ .origin = origin.edges, .target = target.edges },
        .timing = .{ .invariant = options.date_time_type == .invariant },
        .start_clock = .{
            .date = options.shape[0].date_time orelse if (options.date_time_type != .arrive_by) options.date_time else null,
            .timestamp = options.shape[0].time,
            .now = io.wallSeconds(),
        },
    }, control) catch |err| {
        if (err == error.NoEdgeWalk and transit_walk and trace.shape_match == .walk_or_snap) return error.NoMatch;
        return err;
    };
    if (results.len == 0 or results[0].segments.len == 0) return error.NoMatch;
    var recost_warnings: std.ArrayList(costing.base.Warning) = .empty;
    const extras: Extras = .{
        .vehicles = try recosts.prepare(a, view, options.recostings, &recost_warnings, control),
        .elevation = svc.elevation(),
        .speeds = live_cuts.priced(kernel),
    };
    if (options.action == .trace_route) return .{
        .warnings = recost_warnings.items,
        .trip = .{ .routes = try splitRoutes(a, view, results[0], attrs, travel, extras, options, control) },
        .points = if (options.format == .osrm) try tracepoints(a, view, results[0], options.shape, control) else null,
    };
    const routes = try a.alloc(model.TripRoute, results.len);
    const best: f32 = @floatCast(results[0].score);
    for (results, routes, 0..) |result, *out, index| {
        try control.check();
        if (result.segments.len == 0) return error.NoMatch;
        out.* = try project(a, view, result, attrs, travel, if (index == 0) 1 else best / @as(f32, @floatCast(result.score)), extras, options, control);
    }
    return .{ .trip = .{ .routes = routes }, .warnings = recost_warnings.items };
}

/// Where every point of a trace is on the routes made of it. A leg starts
/// at a stop and ends at the next one.
fn tracepoints(a: Allocator, view: *const View, result: match.route.Result, shape: []const request.Location, control: search.Control) ![]const ?Tracepoint {
    if (result.matches.len != shape.len or result.segments.len == 0) return error.InvalidTraceRoute;
    const points = try a.alloc(?Tracepoint, shape.len);
    var named: ?graph.format.EdgeId = null;
    var name: []const u8 = "";
    for (result.matches, shape, points, 0..) |found, given, *out, i| {
        if (i % 256 == 0) try control.check();
        out.* = null;
        const edge = found.edge orelse continue;
        if (named != edge) {
            const names = try view.namesWithOptions(edge, .{ .deadline = control.deadline });
            name = if (names.count() == 0) "" else (try names.valueAt(0)).text;
            named = edge;
        }
        out.* = .{
            .snapped = found.point,
            .name = name,
            .distance = geo.PointLL.init(given.lng, given.lat).distance(found.point),
            .alternatives = found.choices -| 1,
        };
    }
    const walked = result.segments[0].shape_end != null;
    var matching: u32 = 0;
    var waypoint: u32 = 0;
    var last_segment: usize = 0;
    for (result.legs) |leg| {
        try control.check();
        if (leg.last_match >= points.len or leg.first_match > leg.last_match) return error.InvalidTraceRoute;
        for (points[leg.first_match .. leg.last_match + 1]) |*point| if (point.*) |*found| {
            found.matching = matching;
            found.waypoint = null;
        };
        if (points[leg.first_match]) |*found| found.waypoint = waypoint;
        waypoint += 1;
        if (points[leg.last_match]) |*found| found.waypoint = waypoint;
        last_segment += leg.segments.len;
        if (last_segment > result.segments.len or leg.segments.len == 0) return error.InvalidTraceRoute;
        if (walked or result.segments[last_segment - 1].discontinuity) {
            matching += 1;
            waypoint = 0;
        }
    }
    return points;
}

/// One leg between any two stops. A gap in the trace starts another route,
/// and so does every leg of an exact walk, as in Valhalla.
fn splitRoutes(a: Allocator, view: *const View, result: match.route.Result, attrs: Attributes, travel: tripleg.Travel, extras: Extras, options: *const request.Options, control: search.Control) ![]const model.TripRoute {
    if (result.legs.len == 0) return error.InvalidTraceRoute;
    const walked = result.segments[0].shape_end != null;
    const built = try a.alloc(model.TripLeg, result.legs.len);
    var routes: std.ArrayList(model.TripRoute) = .empty;
    var first_leg: usize = 0;
    var offset: usize = 0;
    for (result.legs, built, 0..) |leg, *out, index| {
        try control.check();
        const n = leg.segments.len;
        if (n == 0 or n > result.segments.len - offset) return error.InvalidTraceRoute;
        const segments = result.segments[offset..][0..n];
        offset += n;
        const cuts = try a.alloc(legs.ShapeCut, n);
        for (segments, cuts, 0..) |segment, *cut, i| {
            if (i % 256 == 0) try control.check();
            cut.* = .{};
            // Inside a leg only a turn on the street leaves an edge early.
            const enters = i == 0 or (segments[i - 1].path.edge != segment.path.edge and segments[i - 1].path.end < 1);
            const leaves = i + 1 == n or (segments[i + 1].path.edge != segment.path.edge and segment.path.end < 1);
            if (enters) if (segment.first_match) |found| {
                cut.start = result.matches[found].point;
            };
            if (leaves) if (segment.last_match) |found| {
                cut.end = result.matches[found].point;
            };
        }
        var geometry = try legs.buildTrace(a, view, leg.segments, leg.steps, cuts, leg.first_match, leg.last_match, control);
        const notes = try live_cuts.annotate(a, view, leg.segments, &geometry, attrs, extras.speeds, control);
        out.* = try tripleg.build(a, view, .{
            .segments = leg.segments,
            .geometry = &geometry,
            .notes = notes,
            .attributes = attrs,
            .travel = travel,
            .algorithms = if (walked) &.{"edge_walk"} else &.{"map_snap"},
            .leg_id = @intCast(index - first_leg),
            .recosts = try recosts.price(a, view, extras.vehicles, .{ .segments = leg.segments, .timing = leg.timing }, control),
            .elevation = extras.elevation,
        }, control);
        const stop: u32 = @intCast(index - first_leg);
        const ends = try tripleg.traceEndpoints(a, view, &geometry, options.shape, leg.segments, result.matches[leg.first_match].distance, result.matches[leg.last_match].distance, .{ .route = @intCast(routes.items.len), .origin = stop, .destination = stop + 1 }, control);
        try startTimes(a, view, ends, result.legs, index);
        out.location = ends;
        if (walked or segments[n - 1].discontinuity or index + 1 == result.legs.len) {
            try routes.append(a, .{ .legs = built[first_leg .. index + 1] });
            first_leg = index + 1;
        }
    }
    return routes.items;
}

/// A leg starts at the time of the request and what the ones before it took.
/// As in Valhalla, where it ends has the time that the next one starts there.
fn startTimes(a: Allocator, view: *const View, ends: *[2]model.Location, all: []const match.route.Leg, index: usize) !void {
    const rules = if (view.tz_rules) |*present| present else null;
    for (ends, index..) |*end, i| {
        if (i == all.len or (i != index and all[i].first_match != all[index].last_match)) continue;
        const text = try a.alloc(u8, 22);
        if (try all[i].timing.start.display(rules, text)) |shown| end.date_time = shown.date_time;
    }
}

fn project(a: Allocator, view: *const View, result: match.route.Result, attrs: Attributes, travel: tripleg.Travel, confidence: f32, extras: Extras, options: *const request.Options, control: search.Control) !model.TripRoute {
    if (result.legs.len == 0) return error.InvalidTraceRoute;
    const n = result.segments.len;
    const walked = result.segments[0].shape_end != null;
    const path = try a.alloc(endpoints.Segment, n);
    const steps = try a.alloc(legs.Recost.Step, n);
    const cuts = try a.alloc(legs.ShapeCut, n);
    const points = try a.alloc(model.MatchedPoint, if (walked) 0 else result.matches.len);
    const indices = if (!walked and attrs.has(.@"matched.edge_index")) try match.route.segmentIndices(a, result, control) else &.{};
    for (points, result.matches[0..points.len], 0..) |*point, m, i| {
        if (i % 256 == 0) try control.check();
        point.* = .{
            .type = if (attrs.has(.@"matched.type")) switch (m.kind) {
                .matched => .kMatched,
                .interpolated => .kInterpolated,
                .unmatched => .kUnmatched,
            } else .kUnmatched,
            .edge_index = if (indices.len != 0 and m.edge != null) indices[i] else null,
            .begins_discontinuity = attrs.has(.@"matched.begin_route_discontinuity") and m.begins_discontinuity,
            .ends_discontinuity = attrs.has(.@"matched.end_route_discontinuity") and m.ends_discontinuity,
            .distance_along_edge = if (attrs.has(.@"matched.distance_along_edge") and m.kind != .unmatched) m.fraction else null,
            .distance_from_trace_point = if (attrs.has(.@"matched.distance_from_trace_point") and m.kind != .unmatched) m.distance else null,
            .latlng = if (attrs.has(.@"matched.point")) .{ .lat = m.point.lat, .lng = m.point.lng } else null,
        };
    }
    for (result.segments, path, cuts, 0..) |segment, *edge, *cut, i| {
        try control.check();
        edge.* = segment.path;
        cut.* = .{ .disconnected = i != 0 and result.segments[i - 1].discontinuity };
        if (i == 0 or cut.disconnected)
            if (segment.first_match) |first| {
                cut.start = result.matches[first].point;
            };
        if (i + 1 == n or segment.discontinuity)
            if (segment.last_match) |last| {
                cut.end = result.matches[last].point;
            };
    }

    const starts = try a.alloc(bool, n);
    @memset(starts, false);
    var offset: usize = 0;
    for (result.legs) |leg| {
        try control.check();
        if (leg.steps.len == 0 or leg.steps.len > n - offset) return error.InvalidTraceRoute;
        starts[offset] = true;
        @memcpy(steps[offset..][0..leg.steps.len], leg.steps);
        offset += leg.steps.len;
    }
    if (offset != n) return error.InvalidTraceRoute;
    const first = result.legs[0].first_match;
    const last = result.legs[result.legs.len - 1].last_match;
    var geometry = try legs.buildTrace(a, view, path, steps, cuts, first, last, control);
    const notes = try live_cuts.annotate(a, view, path, &geometry, attrs, extras.speeds, control);
    const built = try a.alloc(model.TripLeg, 1);
    built[0] = try tripleg.build(a, view, .{
        .segments = path,
        .geometry = &geometry,
        .notes = notes,
        .attributes = attrs,
        .travel = travel,
        .trace = true,
        .recosts = try recosts.price(a, view, extras.vehicles, .{ .segments = path, .starts = starts, .timing = result.legs[0].timing }, control),
        .elevation = extras.elevation,
        .algorithms = if (walked) &.{"edge_walk"} else &.{"map_snap"},
    }, control);
    const ends = try tripleg.traceEndpoints(a, view, &geometry, options.shape, path, result.matches[first].distance, result.matches[last].distance, .{}, control);
    try startTimes(a, view, ends, result.legs[0..1], 0);
    built[0].location = ends;
    return .{
        .legs = built,
        .matched_points = points,
        .confidence_score = if (attrs.has(.confidence_score)) confidence else 0,
        .raw_score = if (attrs.has(.raw_score)) @floatCast(result.score) else 0,
    };
}
