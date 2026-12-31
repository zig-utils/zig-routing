// Ported from src/thor/optimized_route_action.cc and src/loki/matrix_action.cc
// (Valhalla 3.9.3).
//! The /optimized_route endpoint: a route through all places in the order that
//! takes least time. The first and the last place stay where they are.
//!
//! The travel times between all places give the order. Then it is a request to
//! /route, with all of its options and formats.
const std = @import("std");
const geo = @import("../geo/root.zig");
const graph = @import("../graph/root.zig");
const http = @import("../server/http.zig");
const optimizer = @import("../search/optimizer.zig");
const Control = @import("../search/search.zig").Control;
const service = @import("service.zig");
const request = @import("request.zig");
const errors = @import("errors.zig");
const matrix_action = @import("matrix_action.zig");
const street_route = @import("street_route.zig");
const Allocator = std.mem.Allocator;

pub fn handle(svc: *service.Service, ctx: *http.Ctx, options: *request.Options, res: *http.Response) Allocator.Error!?errors.Failure {
    const view = svc.graph orelse return .{ .code = 171 };
    return run(svc, view, ctx, options, res) catch |err| street_route.failed("/optimized_route", err, res);
}

fn run(svc: *const service.Service, view: *const graph.reader.View, ctx: *http.Ctx, options: *request.Options, res: *http.Response) !?errors.Failure {
    const a = ctx.arena.allocator();
    const control: Control = .{ .deadline = ctx.deadline, .client = ctx.client };
    if (try validate(a, options, svc.limits, control)) |failure| return failure;
    if (options.locations.len > 3) {
        const costs = switch (try times(svc, view, ctx, options, control)) {
            .ok => |costs| costs,
            .failure => |failure| return failure,
        };
        const order = try optimizer.solve(a, options.locations.len, costs, control);
        const sorted = try a.alloc(request.Location, order.len);
        for (order, sorted) |place, *location| location.* = options.locations[place];
        options.locations = sorted;
    }
    return street_route.answer(svc, view, ctx, options, res, null);
}

/// The limits are those of a matrix, since the route is one of its tours.
fn validate(a: Allocator, options: *request.Options, limits: service.Limits, control: Control) !?errors.Failure {
    const locations = options.locations;
    if (locations.len == 0) return .{ .code = 112 };
    if (locations.len < 2) return .{ .code = 120 };
    if (options.costing == .none) return .{ .code = 124 };
    if (options.costing == .multimodal) return .{ .code = 140, .extra = @tagName(options.action) };
    if (!street_route.served(options.costing) and options.costing != .bikeshare) return .{ .code = 107, .extra = @tagName(options.costing) };
    const limit = limits.route.of(options.costing);
    if (try std.math.mul(usize, locations.len, locations.len) > limit.max_matrix_location_pairs)
        return .{ .code = 150, .extra = try std.fmt.allocPrint(a, "{d}.000000", .{limit.max_matrix_location_pairs}) };
    // From and to the places with a time.
    var furthest: f64 = 0;
    for (locations, 0..) |from, i| {
        try control.check();
        for (locations[i + 1 ..]) |to| {
            const apart: f64 = @floatCast(@as(f32, @floatCast(geo.PointLL.init(from.lng, from.lat).distance(.init(to.lng, to.lat)))));
            if (apart > limit.max_matrix_distance)
                return .{ .code = 154, .extra = try std.fmt.allocPrint(a, "{d} meters", .{@trunc(limit.max_matrix_distance)}) };
            if (from.date_time != null or to.date_time != null) furthest = @max(furthest, apart);
        }
    }
    if (options.date_time_type != .no_time and @trunc(furthest) > @as(f64, @floatFromInt(limits.max_timedep_distance_matrix))) {
        for (locations) |*location| location.date_time = null;
        options.date_time_type = .no_time;
        if (limits.max_timedep_distance_matrix != 0) try options.warnings.append(a, 200);
    }
    street_route.openEnds(locations, limits.places);
    return null;
}

/// Seconds from every place to every other.
fn times(svc: *const service.Service, view: *const graph.reader.View, ctx: *http.Ctx, options: *const request.Options, control: Control) !union(enum) { ok: []const f32, failure: errors.Failure } {
    const a = ctx.arena.allocator();
    const places = options.locations;
    const count = places.len;
    const costs = try a.alloc(f32, count * count);
    // The route repeats what there is to warn about.
    var grid = options.*;
    grid.warnings = .empty;
    grid.locations = &.{};
    grid.shape_format = .no_shape;
    grid.matrix_locations = null;
    grid.sources = places;
    grid.targets = places;
    const one: ?usize = switch (options.date_time_type) {
        .no_time, .invariant => null,
        .current, .depart_at => 0,
        .arrive_by => count - 1,
    };
    if (one != null) {
        // Only the first or the last leg has a time that is known ahead.
        const untimed = try a.dupe(request.Location, places);
        for (untimed) |*place| place.date_time = null;
        grid.sources = untimed;
        grid.targets = untimed;
        grid.date_time_type = .no_time;
    }
    if (try fill(svc, view, ctx, &grid, control, costs, 1)) |failure| return .{ .failure = failure };
    if (one) |place| {
        grid.warnings = .empty;
        grid.date_time_type = options.date_time_type;
        if (place == 0) {
            grid.sources = places[0..1];
            if (try fill(svc, view, ctx, &grid, control, costs[0..count], 1)) |failure| return .{ .failure = failure };
        } else {
            grid.targets = places[place..];
            if (try fill(svc, view, ctx, &grid, control, costs[place..], count)) |failure| return .{ .failure = failure };
        }
    }
    return .{ .ok = costs };
}

/// Write the times of a matrix into every `stride`th of `out`.
fn fill(svc: *const service.Service, view: *const graph.reader.View, ctx: *http.Ctx, grid: *request.Options, control: Control, out: []f32, stride: usize) !?errors.Failure {
    var found = switch (try matrix_action.compute(svc, view, ctx, grid, null, control)) {
        .ok => |found| found,
        .failure => |failure| return failure,
    };
    defer found.matrix.deinit();
    for (found.matrix.cells, 0..) |cell, i| out[i * stride] = if (cell.found) cell.secs else optimizer.unreachable_cost;
    return null;
}
