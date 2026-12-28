// Ported from src/odin/directionsbuilder.cc (Valhalla 3.9.3).
const std = @import("std");
const io = @import("../infra/io.zig");
const request = @import("../api/request.zig");
const trip = @import("../api/trip.zig");
const directions = @import("../api/directions.zig");
const enhanced = @import("enhanced.zig");

/// Describe a leg without maneuvers. Its locations, shape and bounds are
/// borrowed from the trip leg, and its length is in the requested units.
pub fn summarize(leg: *const trip.TripLeg, units: request.Units, deadline: io.Deadline) !directions.DirectionsLeg {
    if (leg.node.len == 0) return error.InvalidRoute;
    const source: trip.Summary = leg.summary orelse .{};
    const last: trip.PathCost = leg.node[leg.node.len - 1].cost orelse .{};
    const elapsed: trip.Cost = last.elapsed_cost orelse .{};
    var restricted = false;
    for (leg.node, 0..) |node, i| {
        if (i % 1024 == 0 and deadline.expired()) return error.DeadlineExceeded;
        if (node.edge) |edge| restricted = restricted or edge.has_time_restrictions;
    }
    return .{
        .trip_id = leg.trip_id,
        .leg_id = leg.leg_id,
        .leg_count = leg.leg_count,
        .location = leg.location,
        .shape = leg.shape,
        .level_changes = leg.level_changes,
        .summary = .{
            .length = try (enhanced.Leg{ .value = leg, .deadline = deadline }).length(units),
            .time = elapsed.seconds,
            .bbox = leg.bbox,
            .has_time_restrictions = restricted,
            .has_toll = source.has_toll,
            .has_highway = source.has_highway,
            .has_ferry = source.has_ferry,
        },
    };
}

test "a summarized leg takes its time from the last node and its length from the edges" {
    const nodes = [_]trip.Node{
        .{ .edge = .{ .length_km = 1.5 } },
        .{ .edge = .{ .length_km = 0.5, .has_time_restrictions = true } },
        .{ .cost = .{ .elapsed_cost = .{ .seconds = 90, .cost = 120 } } },
    };
    const leg: trip.TripLeg = .{ .leg_id = 1, .leg_count = 2, .node = &nodes, .shape = "abc", .summary = .{ .length = 99, .has_toll = true } };
    const metric = (try summarize(&leg, .kilometers, .none)).summary.?;
    try std.testing.expectEqual(2, metric.length);
    try std.testing.expectEqual(90, metric.time);
    try std.testing.expect(metric.has_toll and metric.has_time_restrictions and !metric.has_ferry);
    const imperial = (try summarize(&leg, .miles, .none)).summary.?;
    try std.testing.expectApproxEqAbs(1.242742, imperial.length, 0.000001);
    try std.testing.expectError(error.InvalidRoute, summarize(&.{}, .kilometers, .none));
}
