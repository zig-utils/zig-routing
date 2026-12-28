// Ported from src/loki/trace_route_action.cc and
// src/thor/trace_route_action.cc (Valhalla 3.9.3).
//! The /trace_route endpoint: a GPS trace as a route with maneuvers.
const std = @import("std");
const http = @import("../server/http.zig");
const graph = @import("../graph/root.zig");
const service = @import("service.zig");
const request = @import("request.zig");
const errors = @import("errors.zig");
const street_route = @import("street_route.zig");
const trace = @import("trace_attributes_action.zig");
const Allocator = std.mem.Allocator;

pub fn handle(svc: *service.Service, ctx: *http.Ctx, options: *request.Options, res: *http.Response) Allocator.Error!?errors.Failure {
    const view = svc.graph orelse return .{ .code = 171 };
    return run(svc, view, ctx, options, res) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Cancelled, error.DeadlineExceeded => blk: {
            res.body.clearRetainingCapacity();
            res.status = 504;
            break :blk null;
        },
        error.NoEdgeWalk => .{ .code = 443, .extra = "edge_walk algorithm failed to find exact route match.  Try using shape_match:'walk_or_snap' to fallback to map-matching algorithm" },
        error.NoMatch, error.InvalidTraceRoute, error.InvalidTracePath, error.DisconnectedPath, error.TransitionMemoryLimit => .{ .code = 442 },
        error.InvalidMeasurement, error.InvalidSigmaZ => .{ .code = 424 },
        error.InvalidInterpolationDistance, error.InvalidTransitionOption => .{ .code = 158 },
        error.MissingTraceCorrelation => .{ .code = 171 },
        else => blk: {
            std.log.err("/trace_route failed ({t})", .{err});
            break :blk .{ .code = 499 };
        },
    };
}

fn run(svc: *const service.Service, view: *const graph.reader.View, ctx: *http.Ctx, options: *request.Options, res: *http.Response) !?errors.Failure {
    if (options.format != .json and options.format != .osrm) return .{ .code = 107, .extra = @tagName(options.format) };
    const found = switch (try trace.matched(svc, view, ctx, options)) {
        .trip => |found| found,
        .failure => |failure| return failure,
    };
    try street_route.respond(ctx.arena.allocator(), res, found.trip.routes, options, found.warnings, found.points, .{ .deadline = ctx.deadline });
    return null;
}
