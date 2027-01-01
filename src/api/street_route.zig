// Ported from src/loki/route_action.cc, src/thor/route_action.cc and
// src/odin/worker.cc (Valhalla 3.9.3).
//! The /route endpoint for the street costings.
const std = @import("std");
const costing = @import("../costing/root.zig");
const graph = @import("../graph/root.zig");
const geo = @import("../geo/root.zig");
const kernels = @import("../match/kernel.zig");
const snap = @import("../snap/root.zig");
const candidates = @import("../snap/search.zig");
const linear = @import("../costing/linear.zig");
const linear_snap = @import("../snap/linear.zig");
const http = @import("../server/http.zig");
const io = @import("../infra/io.zig");
const Arena = @import("../infra/arena.zig").Arena;
const guide = @import("../accel/guide.zig");
const kept = @import("../accel/kept.zig");
const metric_file = @import("../accel/metric_file.zig");
const Cache = @import("../accel/cache.zig").Cache;
const traffic_live = @import("../traffic/live.zig");
const search = @import("../search/search.zig");
const Recorder = @import("../search/record.zig").Recorder;
const queue = @import("../search/queue.zig");
const multi = @import("../search/multi.zig");
const park = @import("../search/park.zig");
const share = @import("../search/share.zig");
const endpoints = @import("../search/endpoints.zig");
const alternates = @import("../search/alternates.zig");
const matrix = @import("../search/matrix.zig");
const sweep = @import("../search/sweep.zig");
const matrix_action = @import("matrix_action.zig");
const isochrone_action = @import("isochrone_action.zig");
const centroid_action = @import("centroid_action.zig");
const legs = @import("../search/legs.zig");
const live_cuts = @import("../search/live_cuts.zig");
const tripleg = @import("../search/tripleg.zig");
const directions_builder = @import("../narrative/directions_builder.zig");
const directions = @import("directions.zig");
const service = @import("service.zig");
const Record = @import("../server/metrics.zig").Record;
const Phase = @import("../server/metrics.zig").Phase;
const Guided = @import("../server/metrics.zig").Guide;
const model = @import("trip.zig");
const request = @import("request.zig");
const json = @import("json.zig");
const serializer = @import("route_serializer.zig");
const osrm = @import("osrm.zig");
const recosts = @import("recosts.zig");
const pbf = @import("pbf.zig");
const gpx = @import("gpx.zig");
const errors = @import("errors.zig");
const Warning = @import("proto/info.zig").CodedDescription.Values;
const Allocator = std.mem.Allocator;
const View = graph.reader.View;

pub fn handle(svc: *service.Service, ctx: *http.Ctx, options: *request.Options, res: *http.Response) Allocator.Error!?errors.Failure {
    const view = svc.graph orelse return .{ .code = 171 };
    return run(svc, view, ctx, options, res, null) catch |err| failed("/route", err, res);
}

/// What a request answers with when `path` could not find its route.
pub fn failed(path: []const u8, err: anyerror, res: *http.Response) Allocator.Error!?errors.Failure {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Cancelled, error.DeadlineExceeded => blk: {
            res.body.clearRetainingCapacity();
            res.status = 504;
            break :blk null;
        },
        error.InvalidClassFactor => errors.negative_cost,
        error.NoPath, error.NoCandidates => .{ .code = 442 },
        else => blk: {
            std.log.err("{s} failed ({t})", .{ path, err });
            break :blk .{ .code = 499 };
        },
    };
}

pub const Call = struct {
    view: *const View,
    arena: *Arena,
    scratch: *Arena,
    options: *request.Options,
    features: ?*const linear.Table = null,
    metrics: ?*Cache,
    guides: ?*kept.Cache = null,
    blocks: ?*graph.blocks.Blocks = null,
    control: search.Control = .{},
    defaults: candidates.Defaults = .{},
    record: ?*Record = null,
    /// Only have the metric for these options built.
    prepare: bool = false,
    max_alternates: u32 = 0,
    /// Those that price the routes again.
    vehicles: []const recosts.Vehicle = &.{},
    elevation: ?@import("../elevation/root.zig").Source = null,
    /// Fill a matrix in place of finding a route.
    matrix: ?matrix_action.Query = null,
    /// Find what is within reach in place of a route.
    reach: ?isochrone_action.Query = null,
    /// Told of the edges that the searches look at.
    recorder: ?*Recorder = null,

    pub fn mark(self: Call, phase: Phase) void {
        if (self.record) |record| record.mark(phase);
    }

    fn guidedBy(self: Call, guided: Guided) void {
        if (self.record) |record| record.guide = guided;
    }
};

/// The first route is the best one, the others are its alternates. A centroid
/// has a route from each place.
pub const Outcome = union(enum) { routes: []const model.TripRoute, matrix: matrix.Matrix, reach: isochrone_action.Reach, failure: errors.Failure, prepared };

/// Build the metric for a request's costing options ahead of the first
/// request that uses them. `body` is request JSON without the locations.
pub fn prepare(svc: *const service.Service, a: Allocator, body: []const u8) !void {
    const view = svc.graph orelse return;
    const cache = svc.metrics orelse return;
    var arena = Arena.init(a, .{});
    defer arena.deinit();
    var scratch = Arena.init(a, .{});
    defer scratch.deinit();
    var options = switch (try request.parseHttpWithin(arena.allocator(), "/route", &.{}, body, false, .none)) {
        .ok => |options| options,
        .failure => return error.InvalidPreloadOptions,
    };
    if (!served(options.costing)) return error.InvalidPreloadOptions;
    var clamped: std.ArrayList(costing.base.Warning) = .empty;
    _ = try dispatch(.{ .view = view, .arena = &arena, .scratch = &scratch, .options = &options, .metrics = cache, .prepare = true }, &clamped);
}

/// The costings with one way to travel. Bikeshare changes it at stations, and
/// auto_pedestrian at car parks, which only some actions do. Scheduled
/// routes need the transit narrative before they are served.
pub fn served(mode: request.Costing) bool {
    return switch (mode) {
        .auto, .bus, .taxi, .truck, .motorcycle, .motor_scooter, .bicycle, .pedestrian => true,
        .none, .bikeshare, .auto_pedestrian, .transit, .multimodal => false,
    };
}

pub fn run(svc: *const service.Service, view: *const View, ctx: *http.Ctx, options: *request.Options, res: *http.Response, recorder: ?*Recorder) !?errors.Failure {
    if (try validate(ctx.arena.allocator(), options, svc.limits.route, svc.limits.places, .{ .deadline = ctx.deadline })) |failure| return failure;
    if (options.costing == .auto_pedestrian) {
        if (try walkingDistances(ctx.arena.allocator(), options, svc.limits.route.pedestrian)) |failure| return failure;
    } else if (!served(options.costing) and options.costing != .bikeshare) return .{ .code = 107, .extra = @tagName(options.costing) };
    return answer(svc, view, ctx, options, res, recorder);
}

/// Find the route of a request that keeps to its limits, and write it.
pub fn answer(svc: *const service.Service, view: *const View, ctx: *http.Ctx, options: *request.Options, res: *http.Response, recorder: ?*Recorder) !?errors.Failure {
    const a = ctx.arena.allocator();
    const control: search.Control = .{ .deadline = ctx.deadline, .client = ctx.client };
    var local_scratch = Arena.init(ctx.arena.backing, ctx.arena.options);
    defer local_scratch.deinit();
    const scratch = ctx.scratch orelse &local_scratch;
    const resolved: linear_snap.Resolved = if (options.linear_cost_factors.len == 0)
        .{}
    else switch (try linear_snap.resolve(view, a, scratch, options.linear_cost_factors, svc.limits.linear_costs, control)) {
        .ok => |features| features,
        .failure => |failure| return failure,
    };
    var others: std.ArrayList(costing.base.Warning) = .empty;
    const vehicles = try recosts.prepare(a, view, options.recostings, &others, control);
    const call: Call = .{
        .view = view,
        .vehicles = vehicles,
        .elevation = svc.elevation(),
        .arena = ctx.arena,
        .scratch = scratch,
        .options = options,
        .features = if (options.linear_cost_factors.len == 0) null else &resolved.costs,
        .metrics = svc.metrics,
        .guides = svc.guides,
        .blocks = svc.blocks,
        .control = control,
        .record = &ctx.record,
        .max_alternates = svc.limits.max_alternates,
        .defaults = svc.limits.places,
        .recorder = recorder,
    };
    var clamped: std.ArrayList(costing.base.Warning) = .empty;
    const routes = switch (try dispatch(call, &clamped)) {
        .routes => |routes| routes,
        .failure => |failure| return failure,
        .matrix, .reach, .prepared => unreachable,
    };
    try clamped.appendSlice(a, others.items);
    // Upstream clears the flags on a copy of the options, so a hard
    // exclusion still applies and the response only carries the warning.
    const values = options.costing_options orelse .null;
    if (!svc.limits.allow_hard_exclusions and hardExclusion(values)) try options.warnings.append(a, 208);
    try respond(a, res, routes, options, try responseWarnings(a, options.warnings.items, clamped.items, resolved.failed, control), null, control);
    return null;
}

/// Add the maneuvers to routes and write them in the format asked for. The
/// OSRM format lists the points of a trace too.
pub fn respond(a: Allocator, res: *http.Response, routes: []const model.TripRoute, options: *const request.Options, warnings: []const Warning, traced: ?[]const ?osrm.Tracepoint, control: search.Control) !void {
    if (options.format == .gpx) {
        // The lines of the best route need no maneuvers.
        try gpx.write(a, &res.body, routes[0], control.deadline);
        res.content_type = gpx.mime_type;
        return res.addHeader(gpx.attachment);
    }
    const trips = try a.alloc(model.TripRoute, routes.len);
    const guidance = try a.alloc(directions.DirectionsRoute, routes.len);
    for (routes, trips, guidance) |route, *trip, *described_route| {
        const described = try a.alloc(directions.DirectionsLeg, route.legs.len);
        const guided = try a.alloc(model.TripLeg, route.legs.len);
        for (route.legs, guided, described) |*leg, *trip_leg, *out| {
            try control.check();
            const result = try directions_builder.build(a, leg, .{
                .type = options.directions_type,
                .language = options.language,
                .roundabout_exits = options.roundabout_exits,
                .units = options.units,
            }, control.deadline);
            trip_leg.* = result.trip_leg;
            out.* = result.directions;
        }
        trip.* = .{ .legs = guided };
        described_route.* = .{ .legs = described };
    }
    const trip: model.Trip = .{ .routes = trips };
    const result: directions.Directions = .{ .routes = guidance };
    switch (options.format) {
        .osrm => try osrm.json(a, &res.body, trip, result, options, warnings, traced, control.deadline),
        .pbf => try pbf.respond(a, res, options, .{ .trip = trip, .directions = result, .warnings = warnings }, control.deadline),
        else => try serializer.json(a, &res.body, trip, result, options, warnings, control.deadline),
    }
}

pub fn dispatch(call: Call, clamped: *std.ArrayList(costing.base.Warning)) !Outcome {
    const a = call.arena.allocator();
    const options = call.options;
    const values = options.costing_options orelse .null;
    const object = if (values == .object) values.object.get(@tagName(options.costing)) orelse .null else .null;
    return switch (options.costing) {
        .auto, .bus, .taxi => |mode| try motor(costing.auto, call, try costing.auto.parse(a, switch (mode) {
            .bus => .bus,
            .taxi => .taxi,
            else => .auto,
        }, object, clamped, call.control.deadline), if (mode == .bus) .kAutoBus else .kCar),
        .truck => try motor(costing.truck, call, try costing.truck.parse(a, object, clamped, call.control.deadline), .kTruck),
        .motorcycle, .motor_scooter => |mode| try motor(
            costing.motorcycle,
            call,
            try costing.motorcycle.parse(a, if (mode == .motorcycle) .motorcycle else .motor_scooter, object, clamped, call.control.deadline),
            if (mode == .motorcycle) .kMotorcycle else .kMotorScooter,
        ),
        .bicycle => try active(costing.bicycle, call, try costing.bicycle.parse(a, object, clamped, call.control.deadline)),
        .pedestrian => try active(costing.pedestrian, call, try costing.pedestrian.parse(a, object, clamped, call.control.deadline)),
        .auto_pedestrian => try parked(call, values, clamped),
        .bikeshare => try shared(call, values, clamped),
        .none, .transit, .multimodal => unreachable,
    };
}

fn optionsOf(values: json.Value, name: []const u8) json.Value {
    return if (values == .object) values.object.get(name) orelse .null else .null;
}

/// Whether the walks that a request allows are ones that the server does.
fn walkingDistances(a: Allocator, options: *const request.Options, limits: service.PedestrianLimits) !?errors.Failure {
    var unused: std.ArrayList(costing.base.Warning) = .empty;
    const walking = try costing.pedestrian.parse(a, optionsOf(options.costing_options orelse .null, "pedestrian"), &unused, .none);
    for ([_]u32{ walking.furthestWalk(), walking.transit_transfer_max_distance }, [_]u16{ 155, 156 }) |metres, code| {
        if (metres < limits.min_multimodal_walking_distance or metres > limits.max_multimodal_walking_distance) return .{
            .code = code,
            .extra = try std.fmt.allocPrint(a, " Min: {d} Max: {d} (Meters)", .{ limits.min_multimodal_walking_distance, limits.max_multimodal_walking_distance }),
        };
    }
    return null;
}

fn validate(a: Allocator, options: *request.Options, limits: service.RouteLimits, defaults: candidates.Defaults, control: search.Control) !?errors.Failure {
    const locations = options.locations;
    if (locations.len == 0) return .{ .code = 110 };
    if (locations.len < 2) return .{ .code = 120 };
    if (options.costing == .none) return .{ .code = 124 };
    const limit = limits.of(options.costing);
    if (locations.len > limit.max_locations)
        return .{ .code = 150, .extra = try std.fmt.allocPrint(a, "{d}", .{limit.max_locations}) };
    var total: f32 = 0;
    for (locations[0 .. locations.len - 1], locations[1..]) |from, to| {
        try control.check();
        total += @floatCast(geo.PointLL.init(from.lng, from.lat).distance(.init(to.lng, to.lat)));
        if (total > limit.max_distance)
            return .{ .code = 154, .extra = try std.fmt.allocPrint(a, "{d} meters", .{@trunc(limit.max_distance)}) };
    }
    openEnds(locations, defaults);
    return null;
}

/// Nothing has to reach the origin, and nothing leaves the destination.
pub fn openEnds(locations: []request.Location, defaults: candidates.Defaults) void {
    const first = &locations[0];
    first.minimum_outbound_reachability = candidates.thresholds(first.*, defaults).outbound;
    first.minimum_inbound_reachability = 0;
    first.minimum_reachability = null;
    const last = &locations[locations.len - 1];
    last.minimum_inbound_reachability = candidates.thresholds(last.*, defaults).inbound;
    last.minimum_outbound_reachability = 0;
    last.minimum_reachability = null;
}

pub fn hardExclusion(values: json.Value) bool {
    if (values != .object) return false;
    for (values.object.values()) |mode| {
        inline for (.{ "/exclude_bridges", "/exclude_tolls", "/exclude_tunnels", "/exclude_highways", "/exclude_ferries" }) |key| {
            if (json.get(bool, mode, key, false)) return true;
        }
    }
    return false;
}

pub fn responseWarnings(a: Allocator, codes: []const u16, clamped: []const costing.base.Warning, failed_lines: []const u8, control: search.Control) ![]const Warning {
    var out: std.ArrayList(Warning) = .empty;
    try out.ensureTotalCapacityPrecise(a, codes.len + clamped.len + 1);
    for (codes) |code| {
        try control.check();
        out.appendAssumeCapacity(.{ .code = code, .description = errors.warningText(code) orelse "" });
    }
    for (clamped) |warning| {
        try control.check();
        out.appendAssumeCapacity(.{ .code = costing.base.Warning.code, .description = try warning.description(a) });
    }
    if (failed_lines.len != 0) out.appendAssumeCapacity(.{
        .code = 216,
        .description = try std.fmt.allocPrint(a, "{s}{s}", .{ errors.warningText(216).?, failed_lines }),
    });
    return out.items;
}

fn compile(comptime m: type, call: Call, profile: m.Profile) !costing.compiled.Compiled {
    const classes = call.view.classes orelse return error.MissingClassTable;
    const factors = try call.arena.allocator().alloc(f32, classes.len);
    return costing.compiled.compileInto(m.Model, profile, classes, factors, call.control.deadline);
}

fn motor(comptime m: type, call: Call, parsed: m.Model.Options, vehicle: model.VehicleType) !Outcome {
    return find(call, try motorKernel(m, call, parsed), .{ .drive = vehicle });
}

fn motorKernel(comptime m: type, call: Call, parsed: m.Model.Options) !kernels.Motor(m) {
    var raw = parsed;
    if (call.features) |costs| raw.may_allow_edges = costs.has_allow;
    const profile = try call.arena.allocator().create(m.Profile);
    profile.* = try m.Model.canonicalize(raw);
    const tables = try call.arena.allocator().create(costing.compiled.Compiled);
    tables.* = try compile(m, call, profile.*);
    return .{
        .profile = profile,
        .tables = tables,
        .arena = call.arena.allocator(),
        .control = call.control,
        .features = call.features,
        .traffic = .{
            .observations = call.view.speedOverlays(@intCast(@max(0, io.wallSeconds())), traffic_live.default_max_age_seconds),
            .forecasts = call.view.predicted_traffic,
        },
    };
}

fn active(comptime m: type, call: Call, parsed: m.Model.Options) !Outcome {
    const kernel = try activeKernel(m, call, parsed);
    return find(call, kernel, if (m == costing.bicycle)
        .{ .bicycle = @fromBackingInt(@backingInt(kernel.profile.bicycle_type)) }
    else
        .{ .pedestrian = @fromBackingInt(@backingInt(kernel.profile.transport)) });
}

fn activeKernel(comptime m: type, call: Call, parsed: m.Model.Options) !kernels.Active(m) {
    var raw = parsed;
    if (call.features) |costs| raw.may_allow_edges = costs.has_allow;
    const profile = try call.arena.allocator().create(m.Profile);
    profile.* = try m.Model.canonicalize(raw);
    const tables = try call.arena.allocator().create(costing.compiled.Compiled);
    tables.* = try compile(m, call, profile.*);
    return .{ .profile = profile, .tables = tables, .features = call.features };
}

/// Drive to a car park near the destination and walk on from there. As in
/// Valhalla the time of day does not change the way.
fn parked(call: Call, values: json.Value, clamped: *std.ArrayList(costing.base.Warning)) !Outcome {
    const a = call.arena.allocator();
    const view = call.view;
    const options = call.options;
    const control = call.control;
    const walking = try costing.pedestrian.parse(a, optionsOf(values, "pedestrian"), clamped, control.deadline);
    const car = try motorKernel(costing.auto, call, try costing.auto.parse(a, .auto, optionsOf(values, "auto"), clamped, control.deadline));
    var foot = try activeKernel(costing.pedestrian, call, walking);
    foot.mode_factor = walking.mode_factor;

    var places: [2]candidates.PathLocation = undefined;
    for (&places, 0..) |*place, i| {
        const one = options.locations[i..][0..1];
        const found = if (i == 0)
            try snap.location.each(view, a, one, call.defaults, car, control.deadline)
        else
            try snap.location.each(view, a, one, call.defaults, foot, control.deadline);
        place.* = switch (found) {
            .ok => |places_found| places_found[0],
            .failure => |failure| return .{ .failure = failure },
        };
    }
    const correlated = try a.dupe(candidates.PathLocation, &places);
    if (try snap.location.separate(view, a, correlated, call.blocks, control.deadline)) |failure| return .{ .failure = failure };
    try noteIgnoredFilters(a, options, correlated);
    const kept_out = [_][]const search.ExcludedEdge{
        try snap.exclusions.resolve(view, a, options, &.{}, call.defaults, car, control.deadline),
        try snap.exclusions.resolve(view, a, options, &.{}, call.defaults, foot, control.deadline),
    };
    call.mark(.locate);

    var drives = try search.Search(@TypeOf(car), queue.Heap).init(call.scratch.allocator(), view);
    defer drives.deinit();
    if (call.recorder) |recorder| drives.watch = .{ .recording = recorder };
    var walks = try search.Search(@TypeOf(foot), queue.Heap).init(call.scratch.allocator(), view);
    defer walks.deinit();
    const settings: guide.Settings = .{ .speeds = .untimed };
    const lease = hold(call, car, settings, if (call.metrics != null) metric_file.keyOf(car, settings) else undefined);
    defer if (lease) |held| held.release();
    var to_park: guide.Guide(@TypeOf(car)) = .init(
        call.scratch,
        if (lease) |held| .{ .topology = call.metrics.?.topology, .view = held.weights(), .share = held.share } else null,
        .{ .view = view, .kernel = car, .settings = settings },
    );
    defer to_park.deinit();
    // The walk is short enough for a straight line.
    var to_door: guide.Guide(@TypeOf(foot)) = .init(call.scratch, null, .{ .view = view, .kernel = foot, .settings = settings });
    defer to_door.deinit();

    const ranked = try a.alloc(endpoints.Ranked, 2);
    for (correlated, ranked) |place, *out| out.* = try endpoints.rank(a, place, options.costing, control);
    const destination = correlated[1];
    const nearest = if (destination.edges.len != 0) destination.edges[0] else destination.filtered_edges[0];
    const found = try park.find(
        call.arena,
        park.part(&drives, car, &to_park, .{ .costing = .auto, .excluded = kept_out[0] }),
        park.part(&walks, foot, &to_door, .{ .costing = .pedestrian, .excluded = kept_out[1] }),
        .{ .from = ranked[0], .to = ranked[1], .center = nearest.projected, .metres = @floatFromInt(walking.furthestWalk()), .recorder = call.recorder },
        control,
    );
    call.mark(.search);

    const steps = try park.price(a, view, car, foot, found, control);
    const path = try multi.untimed(a, view, options.locations, ranked, .{
        .segments = found.segments,
        .cost = found.cost,
        .secs = steps[steps.len - 1].elapsed.secs,
        .distance = 0,
        .ignored_filter = .{ ranked[0].ignored_filter, ranked[1].ignored_filter },
        .retried = false,
        .settled = 0,
    }, options.date_time_type, io.wallSeconds(), control);
    const cuts = try a.alloc(legs.ShapeCut, steps.len);
    @memset(cuts, .{});
    const last = found.segments[found.segments.len - 1];
    cuts[0].start = try legs.projected(correlated[0], found.segments[0].edge, found.segments[0].begin, control);
    cuts[cuts.len - 1].end = try legs.projected(correlated[1], last.edge, last.end, control);
    var shape = try legs.buildTrace(a, view, found.segments, steps, cuts, 0, 1, control);
    shape.summary.length_m = @as(f64, path.legs[0].length_km) * 1000;
    const output = try a.alloc(model.TripRoute, 1);
    output[0] = try outline(call, path, correlated, &.{shape}, live_cuts.priced(car), .{ .drive = .kCar }, .{ .changes = &.{&.{.{
        .from = found.driven,
        .travel = .{ .pedestrian = @fromBackingInt(@backingInt(foot.profile.transport)) },
    }}} });
    return .{ .routes = output };
}

/// Walk, and ride a bicycle of a bike share scheme from one of its stations
/// to another where that is worth it. As in Valhalla the time of day does not
/// change the way.
fn shared(call: Call, values: json.Value, clamped: *std.ArrayList(costing.base.Warning)) !Outcome {
    const a = call.arena.allocator();
    const view = call.view;
    const options = call.options;
    const control = call.control;
    const walking = try costing.pedestrian.parse(a, optionsOf(values, "pedestrian"), clamped, control.deadline);
    const cycling = try costing.bicycle.parse(a, optionsOf(values, "bicycle"), clamped, control.deadline);
    var foot = try activeKernel(costing.pedestrian, call, walking);
    foot.mode_factor = walking.mode_factor;
    foot.bikeshare = true;
    const bicycle = try activeKernel(costing.bicycle, call, cycling);

    const all = if (call.matrix == null) options.locations else try std.mem.concat(a, request.Location, &.{ options.sources, options.targets });
    const correlated = switch (try if (call.matrix == null)
        snap.location.route(view, a, all, call.defaults, foot, call.blocks, control.deadline)
    else
        snap.location.each(view, a, all, call.defaults, foot, control.deadline)) {
        .ok => |found| found,
        .failure => |failure| return .{ .failure = failure },
    };
    try noteIgnoredFilters(a, options, correlated);
    const kept_out = [_][]const search.ExcludedEdge{
        try snap.exclusions.resolve(view, a, options, &.{}, call.defaults, foot, control.deadline),
        try snap.exclusions.resolve(view, a, options, &.{}, call.defaults, bicycle, control.deadline),
    };
    call.mark(.locate);

    var walks = try search.Search(@TypeOf(foot), queue.Heap).init(call.scratch.allocator(), view);
    defer walks.deinit();
    var rides = try search.Search(@TypeOf(bicycle), queue.Heap).init(call.scratch.allocator(), view);
    defer rides.deinit();
    const settings: guide.Settings = .{ .speeds = .untimed };
    const lease = hold(call, bicycle, settings, if (call.metrics != null) metric_file.keyOf(bicycle, settings) else undefined);
    defer if (lease) |held| held.release();
    // Neither knows what the other way to travel costs, so all of the trip
    // together is guided by the straight line. A guide takes back all of its
    // memory when it aims again, and here they take turns.
    const rooms = try a.alloc(Arena, 2);
    for (rooms) |*room| room.* = Arena.init(call.scratch.allocator(), .{});
    var to_door: guide.Guide(@TypeOf(foot)) = .init(&rooms[0], null, .{ .view = view, .kernel = foot, .settings = settings });
    defer to_door.deinit();
    var to_station: guide.Guide(@TypeOf(bicycle)) = .init(
        &rooms[1],
        if (lease) |held| .{ .topology = call.metrics.?.topology, .view = held.weights(), .share = held.share } else null,
        .{ .view = view, .kernel = bicycle, .settings = settings },
    );
    defer to_station.deinit();

    const walk = park.part(&walks, foot, &to_door, .{ .costing = .pedestrian, .excluded = kept_out[0] });
    const ride = park.part(&rides, bicycle, &to_station, .{ .costing = .bicycle, .excluded = kept_out[1] });
    if (call.matrix) |query| {
        query.correlated.* = correlated;
        return .{ .matrix = try matrix_action.fillShared(call, walk, ride, correlated) };
    }
    var engine: share.Engine(@TypeOf(walk), @TypeOf(ride)) = .{
        .view = view,
        .walk = walk,
        .ride = ride,
        .recorder = call.recorder,
        .pairs = try a.alloc(share.Pair, options.locations.len - 1),
    };
    const path = try multi.route(&engine, call.arena, {}, options.locations, correlated, .{
        .search = .{ .costing = options.costing },
        .defaults = call.defaults,
        .date_time_type = options.date_time_type,
        .now = io.wallSeconds(),
    }, control);
    call.mark(.search);

    const prices: share.Prices = .{ .pairs = engine.pairs };
    const geometry = try legs.build(a, view, prices, path, correlated, control);
    const on_foot: tripleg.Travel = .{ .pedestrian = @fromBackingInt(@backingInt(foot.profile.transport)) };
    const riding: tripleg.Travel = .{ .bicycle = @fromBackingInt(@backingInt(bicycle.profile.bicycle_type)) };
    const changes = try a.alloc([]const tripleg.Change, path.legs.len);
    for (path.legs, changes) |leg, *out| out.* = try prices.changes(a, leg, on_foot, riding);
    const output = try a.alloc(model.TripRoute, 1);
    output[0] = try outline(call, path, correlated, geometry.legs, live_cuts.priced(foot), on_foot, .{
        .changes = changes,
        .station_secs = .{ foot.profile.shared.bike_share.secs, bicycle.profile.shared.bike_share.secs },
    });
    return .{ .routes = output };
}

/// Where a trip changes the way to travel, for each leg.
const Plan = struct {
    changes: []const []const tripleg.Change = &.{},
    station_secs: ?[2]f32 = null,
};

fn find(call: Call, kernel: anytype, travel: tripleg.Travel) !Outcome {
    const a = call.arena.allocator();
    const view = call.view;
    const options = call.options;
    const control = call.control;
    const K = @TypeOf(kernel);
    if (call.reach) |query| return isochrone_action.expand(call, kernel, query);
    const settings: guide.Settings = .{ .speeds = ceiling(view, kernel, options) };
    const key = if (call.metrics != null) metric_file.keyOf(kernel, settings) else undefined;
    if (call.prepare) {
        try call.metrics.?.want(view, kernel, settings, key, true);
        try call.metrics.?.wantTables(view, kernel, metric_file.tablesKeyOf(kernel), true);
        return .prepared;
    }
    const defaults = call.defaults;
    if (call.matrix) |query| {
        const lease = hold(call, kernel, settings, key);
        defer if (lease) |held| held.release();
        const tables = if (call.recorder == null and options.date_time_type == .no_time and options.shape_format == .no_shape and call.features == null) holdTables(call, kernel) else null;
        defer if (tables) |held| held.release();
        const prices: ?sweep.Prices = if (tables) |held| .{ .topology = &call.metrics.?.cells.?, .tables = held.tables() } else null;
        return matrix_action.fill(call, kernel, query, settings, prices, if (lease) |held| .{ .topology = call.metrics.?.topology, .view = held.weights(), .share = held.share } else null);
    }
    const correlated = switch (try snap.location.route(view, a, options.locations, defaults, kernel, call.blocks, control.deadline)) {
        .ok => |found| found,
        .failure => |failure| return .{ .failure = failure },
    };
    try noteIgnoredFilters(a, options, correlated);
    const excluded = try snap.exclusions.resolve(view, a, options, &.{}, defaults, kernel, control.deadline);
    call.mark(.locate);
    var engine = try search.Search(@TypeOf(kernel), queue.Heap).init(call.scratch.allocator(), view);
    defer engine.deinit();
    if (call.recorder) |recorder| engine.watch = .{ .recording = recorder };
    const lease = hold(call, kernel, settings, key);
    defer if (lease) |held| held.release();
    var aim: guide.Guide(K) = .init(
        call.scratch,
        if (lease) |held| .{ .topology = call.metrics.?.topology, .view = held.weights(), .share = held.share } else null,
        .{ .view = view, .kernel = kernel, .settings = settings },
    );
    defer aim.deinit();
    // Prices of single edges are this request's own.
    if (lease) |held| if (call.features == null) if (call.guides) |cache| {
        aim.source = .{ .cache = cache, .options = .{ metric_file.tablesKeyOf(kernel), held.slot.key } };
    };
    const path_options: multi.Options = .{
        .search = .{ .costing = options.costing, .excluded = excluded },
        .defaults = defaults,
        .date_time_type = options.date_time_type,
        // The alternates leave at the same moment.
        .now = io.wallSeconds(),
    };
    if (options.action == .centroid) return centroid_action.meet(call, kernel, travel, &engine, &aim, correlated, path_options);
    const best = try multi.guidedRoute(&engine, call.arena, kernel, options.locations, correlated, path_options, &aim, control);
    const others = try alternates.find(&engine, call.arena, kernel, best, .{
        .locations = options.locations,
        .correlations = correlated,
        .settings = path_options,
        .count = @min(options.alternates, call.max_alternates),
    }, &aim, control);
    call.mark(.search);
    const output = try a.alloc(model.TripRoute, 1 + others.len);
    output[0] = try describe(call, kernel, travel, best, correlated);
    for (others, output[1..]) |other, *out| out.* = try describe(call, kernel, travel, other, correlated);
    return .{ .routes = output };
}

/// Warn about every location whose heading or side left no street, so that
/// it was matched without them.
pub fn noteIgnoredFilters(a: Allocator, options: *request.Options, correlated: []const candidates.PathLocation) !void {
    for (correlated) |location| {
        if (location.edges.len == 0 and location.filtered_edges.len != 0) try options.warnings.append(a, 215);
    }
}

fn hold(call: Call, kernel: anytype, settings: guide.Settings, key: metric_file.Key) ?Cache.Lease {
    const cache = call.metrics orelse return null;
    if (cache.acquire(key)) |lease| {
        call.guidedBy(.metric);
        return lease;
    }
    // This request makes do with another metric or none, and the next ones
    // may not have to.
    cache.want(call.view, kernel, settings, key, false) catch |err| std.log.warn("a metric was not queued ({t})", .{err});
    if (cache.await(key, call.control.deadline)) |lease| {
        call.guidedBy(.metric);
        return lease;
    }
    const lease = cache.nearest(call.view, kernel, settings) orelse return null;
    call.guidedBy(.scaled);
    return lease;
}

pub fn holdTables(call: Call, kernel: anytype) ?Cache.Lease {
    const cache = call.metrics orelse return null;
    const key = metric_file.tablesKeyOf(kernel);
    if (cache.acquire(key)) |lease| {
        call.guidedBy(.tables);
        return lease;
    }
    cache.wantTables(call.view, kernel, key, false) catch |err| std.log.warn("tables were not queued ({t})", .{err});
    const lease = cache.await(key, call.control.deadline) orelse return null;
    call.guidedBy(.tables);
    return lease;
}

pub fn describe(call: Call, kernel: anytype, travel: tripleg.Travel, path: multi.Route, correlated: []const candidates.PathLocation) !model.TripRoute {
    const geometry = try legs.build(call.arena.allocator(), call.view, kernel, path, correlated, call.control);
    return outline(call, path, correlated, geometry.legs, live_cuts.priced(kernel), travel, .{});
}

fn outline(call: Call, path: multi.Route, correlated: []const candidates.PathLocation, shapes: []const legs.Leg, speeds: ?traffic_live.View, travel: tripleg.Travel, plan: Plan) !model.TripRoute {
    const a = call.arena.allocator();
    const view = call.view;
    const options = call.options;
    const control = call.control;
    const attributes = try options.tripAttributes(false, control.deadline);
    const output = try a.alloc(model.TripLeg, path.legs.len);
    for (path.legs, shapes, output, 0..) |leg, plain, *out, i| {
        try control.check();
        var shape = plain;
        const notes = try live_cuts.annotate(a, view, leg.segments, &shape, attributes, speeds, control);
        out.* = try tripleg.build(a, view, .{
            .segments = leg.segments,
            .geometry = &shape,
            .notes = notes,
            .attributes = attributes,
            .travel = travel,
            .changes = if (plan.changes.len == 0) &.{} else plan.changes[i],
            .station_secs = plan.station_secs,
            .locations = .{
                .requested = options.locations,
                .correlations = correlated,
                .waypoints = path.waypoints,
                .segment_contexts = leg.segment_contexts,
            },
            .leg_id = @intCast(i),
            .leg_count = @intCast(path.legs.len),
            .recosts = try recosted(call, path, leg),
            .elevation = call.elevation,
        }, control);
    }
    return .{ .legs = output };
}

fn recosted(call: Call, path: multi.Route, leg: multi.Leg) ![]const []const model.PathCost {
    if (call.vehicles.len == 0) return &.{};
    const a = call.arena.allocator();
    const starts = try a.alloc(bool, leg.segment_contexts.len);
    for (leg.segment_contexts, starts) |context, *out| out.* = context.starts_pair;
    return recosts.price(a, call.view, call.vehicles, .{
        .segments = leg.segments,
        .starts = starts,
        .timing = .{ .start = path.waypoints[leg.origin].clock, .invariant = path.invariant_time },
    }, call.control);
}

/// The fastest speeds this request can see on an edge.
fn ceiling(view: *const graph.reader.View, kernel: anytype, options: *const request.Options) graph.speed.Ceiling {
    // Walking and cycling do not follow traffic.
    if (!@hasField(@TypeOf(kernel), "traffic") or options.date_time_type == .no_time) return .untimed;
    const speeds = kernel.traffic.observations.view;
    if (speeds == null and kernel.traffic.forecasts == null) return .timed;
    if (view.speed_limits) |limits| if (limits.known(speeds)) |known| return .{ .known = known };
    return .traffic;
}
