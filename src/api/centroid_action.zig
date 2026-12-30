// Ported from src/loki/route_action.cc and src/thor/route_action.cc
// (Valhalla 3.9.3).
//! The /centroid endpoint: where several places can meet, and a route from
//! each of them to there.
const std = @import("std");
const geo = @import("../geo/root.zig");
const graph = @import("../graph/root.zig");
const http = @import("../server/http.zig");
const candidates = @import("../snap/search.zig");
const search = @import("../search/search.zig");
const centroid = @import("../search/centroid.zig");
const endpoints = @import("../search/endpoints.zig");
const multi = @import("../search/multi.zig");
const tripleg = @import("../search/tripleg.zig");
const service = @import("service.zig");
const request = @import("request.zig");
const errors = @import("errors.zig");
const model = @import("trip.zig");
const street_route = @import("street_route.zig");
const Allocator = std.mem.Allocator;
const EdgeId = graph.format.EdgeId;
const View = graph.reader.View;

pub fn handle(svc: *service.Service, ctx: *http.Ctx, options: *request.Options, res: *http.Response) Allocator.Error!?errors.Failure {
    const view = svc.graph orelse return .{ .code = 171 };
    return run(svc, view, ctx, options, res) catch |err| street_route.failed("/centroid", err, res);
}

fn run(svc: *const service.Service, view: *const View, ctx: *http.Ctx, options: *request.Options, res: *http.Response) !?errors.Failure {
    if (try validate(ctx.arena.allocator(), options, svc.limits.centroid, svc.limits.places, .{ .deadline = ctx.deadline })) |failure| return failure;
    return street_route.answer(svc, view, ctx, options, res, null);
}

fn validate(a: Allocator, options: *request.Options, limits: service.CentroidLimits, defaults: candidates.Defaults, control: search.Control) !?errors.Failure {
    const locations = options.locations;
    if (locations.len == 0) return .{ .code = 110 };
    if (locations.len < 2) return .{ .code = 120 };
    if (options.costing == .none) return .{ .code = 124 };
    if (!street_route.served(options.costing)) return .{ .code = 107, .extra = @tagName(options.costing) };
    if (locations.len > limits.max_locations)
        return .{ .code = 150, .extra = try std.fmt.allocPrint(a, "{d}", .{limits.max_locations}) };
    for (locations, 0..) |from, i| {
        try control.check();
        for (locations[i + 1 ..]) |to| if (apart(from, to) > limits.max_distance)
            return .{ .code = 154, .extra = try std.fmt.allocPrint(a, "{d} meters", .{@trunc(limits.max_distance)}) };
    }
    // Where to be at that time is what we are asked for.
    if (options.date_time_type == .arrive_by) return .{ .code = 107, .extra = "arrive_by" };
    for (locations) |*location| {
        // They all leave, and nothing has to reach them.
        location.minimum_outbound_reachability = candidates.thresholds(location.*, defaults).outbound;
        location.minimum_inbound_reachability = 0;
        location.minimum_reachability = null;
        location.date_time = location.date_time orelse locations[0].date_time;
    }
    return null;
}

fn apart(from: request.Location, to: request.Location) f32 {
    return @floatCast(geo.PointLL.init(from.lng, from.lat).distance(.init(to.lng, to.lat)));
}

/// Called with the kernel of the request's costing. The routes are in the
/// order of the places.
pub fn meet(call: street_route.Call, kernel: anytype, travel: tripleg.Travel, engine: anytype, aim: anytype, correlated: []const candidates.PathLocation, settings: multi.Options) !street_route.Outcome {
    const a = call.arena.allocator();
    const options = call.options;
    const control = call.control;
    const origins = try a.alloc(centroid.Origin, correlated.len);
    var furthest: f32 = 0;
    for (options.locations, correlated, origins, 0..) |location, found, *origin, i| {
        const ranked = try endpoints.rank(a, found, options.costing, control);
        origin.* = .{
            .seeds = ranked.candidates(ranked.preferred_count == 0),
            .timing = try multi.startTiming(call.view, ranked.all[0].edge, options.date_time_type, location.date_time, settings.now.?, control),
        };
        for (options.locations[0..i]) |other| furthest = @max(furthest, apart(location, other));
    }
    // Nobody can meet sooner than halfway between the two furthest places.
    const edge = try centroid.find(engine, call.arena, kernel, origins, settings.search.excluded, furthest / 2 * kernel.metreLowerBound(), aim.unaimed(), control);

    const middle = try midpoint(a, call.view, edge, control);
    const ends = try a.alloc(candidates.PathEdge, 2);
    var count: usize = 0;
    for ([_]EdgeId{ edge, try call.view.oppEdge(edge) }) |id| {
        const price = try search.priceEdge(call.view, kernel, id, try call.view.edge(id), .forward, .{}, true);
        if (price.cost.cost == std.math.inf(f32)) continue;
        ends[count] = .{ .id = id, .projected = middle, .distance = 0, .percent_along = 0.5, .heading = 0 };
        count += 1;
    }
    const goal: candidates.PathLocation = .{ .edges = ends[0..count], .filtered_edges = &.{}, .rank_candidates = false };
    const routes = try a.alloc(model.TripRoute, correlated.len);
    for (options.locations, correlated, routes) |location, found, *out| {
        const pair = try a.create(request.Options);
        pair.* = options.*;
        pair.locations = try a.dupe(request.Location, &.{ location, .{ .lat = middle.lat, .lng = middle.lng } });
        const places = try a.dupe(candidates.PathLocation, &.{ found, goal });
        var one = call;
        one.options = pair;
        const path = try multi.guidedRoute(engine, call.arena, kernel, pair.locations, places, settings, aim, control);
        out.* = try street_route.describe(one, kernel, travel, path, places);
    }
    call.mark(.search);
    return .{ .routes = routes };
}

fn midpoint(a: Allocator, view: *const View, edge: EdgeId, control: search.Control) !geo.PointLL {
    const shape = try view.shapeWithDeadline(edge, a, control.deadline);
    if (shape.len < 2) return error.IncompleteShape;
    var length: f64 = 0;
    for (shape[0 .. shape.len - 1], shape[1..]) |from, to| length += from.toTilePoint().distance(to.toTilePoint());
    var left = length / 2;
    for (shape[0 .. shape.len - 1], shape[1..]) |from, to| {
        const begin = from.toTilePoint();
        const end = to.toTilePoint();
        const step = begin.distance(end);
        if (step >= left and step != 0) return begin.pointAlongSegment(end, left / step);
        left -= step;
    }
    return shape[shape.len - 1].toTilePoint();
}
