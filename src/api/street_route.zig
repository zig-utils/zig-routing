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
const traffic_live = @import("../traffic/live.zig");
const search = @import("../search/search.zig");
const queue = @import("../search/queue.zig");
const multi = @import("../search/multi.zig");
const legs = @import("../search/legs.zig");
const tripleg = @import("../search/tripleg.zig");
const directions_builder = @import("../narrative/directions_builder.zig");
const directions = @import("directions.zig");
const service = @import("service.zig");
const model = @import("trip.zig");
const request = @import("request.zig");
const json = @import("json.zig");
const serializer = @import("route_serializer.zig");
const errors = @import("errors.zig");
const Warning = @import("proto/info.zig").CodedDescription.Values;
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
        error.NoPath, error.NoCandidates => .{ .code = 442 },
        else => blk: {
            std.log.err("/route failed ({t})", .{err});
            break :blk .{ .code = 499 };
        },
    };
}

const Call = struct {
    view: *const View,
    arena: *Arena,
    scratch: *Arena,
    options: *request.Options,
    features: ?*const linear.Table,
    control: search.Control,
};

const Outcome = union(enum) { route: model.TripRoute, failure: errors.Failure };

fn run(svc: *const service.Service, view: *const View, ctx: *http.Ctx, options: *request.Options, res: *http.Response) !?errors.Failure {
    const a = ctx.arena.allocator();
    const control: search.Control = .{ .deadline = ctx.deadline };
    if (try validate(a, options, svc.limits.route, control)) |failure| return failure;
    // Bikeshare changes mode at stations and auto_pedestrian at parking.
    // Scheduled routes need the transit narrative before they are served.
    switch (options.costing) {
        .bikeshare, .auto_pedestrian, .transit, .multimodal => return .{ .code = 107, .extra = @tagName(options.costing) },
        else => {},
    }
    if (options.format != .json) return .{ .code = 107, .extra = @tagName(options.format) };

    var local_scratch = Arena.init(ctx.arena.backing, ctx.arena.options);
    defer local_scratch.deinit();
    const scratch = ctx.scratch orelse &local_scratch;
    const resolved: linear_snap.Resolved = if (options.linear_cost_factors.len == 0)
        .{}
    else switch (try linear_snap.resolve(view, a, scratch, options.linear_cost_factors, svc.limits.linear_costs, control)) {
        .ok => |features| features,
        .failure => |failure| return failure,
    };
    const call: Call = .{
        .view = view,
        .arena = ctx.arena,
        .scratch = scratch,
        .options = options,
        .features = if (options.linear_cost_factors.len == 0) null else &resolved.costs,
        .control = control,
    };
    const values = options.costing_options orelse .null;
    const object = if (values == .object) values.object.get(@tagName(options.costing)) orelse .null else .null;
    var clamped: std.ArrayList(costing.base.Warning) = .empty;
    const outcome: Outcome = switch (options.costing) {
        .auto, .bus, .taxi => |mode| try motor(costing.auto, call, try costing.auto.parse(a, switch (mode) {
            .bus => .bus,
            .taxi => .taxi,
            else => .auto,
        }, object, &clamped, control.deadline), if (mode == .bus) .kAutoBus else .kCar),
        .truck => try motor(costing.truck, call, try costing.truck.parse(a, object, &clamped, control.deadline), .kTruck),
        .motorcycle, .motor_scooter => |mode| try motor(
            costing.motorcycle,
            call,
            try costing.motorcycle.parse(a, if (mode == .motorcycle) .motorcycle else .motor_scooter, object, &clamped, control.deadline),
            if (mode == .motorcycle) .kMotorcycle else .kMotorScooter,
        ),
        .bicycle => try active(costing.bicycle, call, try costing.bicycle.parse(a, object, &clamped, control.deadline)),
        .pedestrian => try active(costing.pedestrian, call, try costing.pedestrian.parse(a, object, &clamped, control.deadline)),
        .none, .bikeshare, .auto_pedestrian, .transit, .multimodal => unreachable,
    };
    const route = switch (outcome) {
        .route => |route| route,
        .failure => |failure| return failure,
    };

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
    // Upstream clears the flags on a copy of the options, so a hard
    // exclusion still applies and the response only carries the warning.
    if (!svc.limits.allow_hard_exclusions and hardExclusion(values)) try options.warnings.append(a, 208);
    try serializer.json(
        a,
        &res.body,
        .{ .routes = &.{.{ .legs = guided }} },
        .{ .routes = &.{.{ .legs = described }} },
        options,
        try responseWarnings(a, options.warnings.items, clamped.items, resolved.failed, control),
        control.deadline,
    );
    return null;
}

fn validate(a: Allocator, options: *request.Options, limits: service.RouteLimits, control: search.Control) !?errors.Failure {
    const locations = options.locations;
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
    // Nothing has to reach the origin, and nothing leaves the destination.
    const first = &locations[0];
    first.minimum_outbound_reachability = candidates.thresholds(first.*, .{}).outbound;
    first.minimum_inbound_reachability = 0;
    first.minimum_reachability = null;
    const last = &locations[locations.len - 1];
    last.minimum_inbound_reachability = candidates.thresholds(last.*, .{}).inbound;
    last.minimum_outbound_reachability = 0;
    last.minimum_reachability = null;
    return null;
}

fn hardExclusion(values: json.Value) bool {
    if (values != .object) return false;
    for (values.object.values()) |mode| {
        inline for (.{ "/exclude_bridges", "/exclude_tolls", "/exclude_tunnels", "/exclude_highways", "/exclude_ferries" }) |key| {
            if (json.get(bool, mode, key, false)) return true;
        }
    }
    return false;
}

fn responseWarnings(a: Allocator, codes: []const u16, clamped: []const costing.base.Warning, failed_lines: []const u8, control: search.Control) ![]const Warning {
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
    var raw = parsed;
    if (call.features) |costs| raw.may_allow_edges = costs.has_allow;
    const profile = try m.Model.canonicalize(raw);
    const tables = try compile(m, call, profile);
    const kernel: kernels.Motor(m) = .{
        .profile = &profile,
        .tables = &tables,
        .arena = call.arena.allocator(),
        .control = call.control,
        .features = call.features,
        .traffic = .{
            .observations = call.view.speedOverlays(@intCast(@max(0, io.wallSeconds())), traffic_live.default_max_age_seconds),
            .forecasts = call.view.predicted_traffic,
        },
    };
    return find(call, kernel, .{ .drive = vehicle });
}

fn active(comptime m: type, call: Call, parsed: m.Model.Options) !Outcome {
    var raw = parsed;
    if (call.features) |costs| raw.may_allow_edges = costs.has_allow;
    const profile = try m.Model.canonicalize(raw);
    const tables = try compile(m, call, profile);
    const kernel: kernels.Active(m) = .{ .profile = &profile, .tables = &tables, .features = call.features };
    return find(call, kernel, if (m == costing.bicycle)
        .{ .bicycle = @fromBackingInt(@backingInt(profile.bicycle_type)) }
    else
        .{ .pedestrian = @fromBackingInt(@backingInt(profile.transport)) });
}

fn find(call: Call, kernel: anytype, travel: tripleg.Travel) !Outcome {
    const a = call.arena.allocator();
    const view = call.view;
    const options = call.options;
    const control = call.control;
    const defaults: candidates.Defaults = .{};
    const correlated = switch (try snap.location.route(view, a, options.locations, defaults, kernel, control.deadline)) {
        .ok => |found| found,
        .failure => |failure| return .{ .failure = failure },
    };
    const excluded = try snap.exclusions.resolve(view, a, options, &.{}, defaults, kernel, control.deadline);
    var engine = try search.Search(@TypeOf(kernel), queue.Heap).init(call.scratch.allocator(), view);
    defer engine.deinit();
    const path = try multi.route(&engine, call.arena, kernel, options.locations, correlated, .{
        .search = .{ .costing = options.costing, .excluded = excluded },
        .defaults = defaults,
        .date_time_type = options.date_time_type,
    }, control);
    const geometry = try legs.build(a, view, kernel, path, correlated, control);
    const attributes = try options.tripAttributes(true, control.deadline);
    const output = try a.alloc(model.TripLeg, path.legs.len);
    for (path.legs, geometry.legs, output, 0..) |leg, *shape, *out, i| {
        try control.check();
        out.* = try tripleg.build(a, view, .{
            .segments = leg.segments,
            .geometry = shape,
            .attributes = attributes,
            .travel = travel,
            .locations = .{
                .requested = options.locations,
                .correlations = correlated,
                .waypoints = path.waypoints,
                .segment_contexts = leg.segment_contexts,
            },
            .leg_id = @intCast(i),
            .leg_count = @intCast(path.legs.len),
        }, control);
    }
    return .{ .route = .{ .legs = output } };
}
