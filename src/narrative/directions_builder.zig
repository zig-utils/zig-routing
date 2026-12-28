// Ported from src/odin/directionsbuilder.cc (Valhalla 3.9.3).
const std = @import("std");
const io = @import("../infra/io.zig");
const request = @import("../api/request.zig");
const trip = @import("../api/trip.zig");
const directions = @import("../api/directions.zig");
const enhanced = @import("enhanced.zig");
const maneuvers = @import("maneuvers.zig");
const verbal_instructions = @import("verbal_instructions.zig");
const Maneuver = @import("maneuver.zig").Maneuver;

pub const Options = struct {
    type: request.DirectionsType = .instructions,
    language: []const u8 = "en-US",
    roundabout_exits: bool = true,
    units: request.Units = .kilometers,
};

pub const Described = struct {
    /// The leg with corrected headings and the lanes to use.
    trip_leg: trip.TripLeg,
    directions: directions.DirectionsLeg,
};

/// Describe a leg with as much guidance as the request asked for.
pub fn build(arena: std.mem.Allocator, leg: *const trip.TripLeg, options: Options, deadline: io.Deadline) !Described {
    if (options.type == .none) return .{ .trip_leg = leg.*, .directions = try summarize(leg, options.units, deadline) };
    const corrected = try updateHeadings(arena, leg, deadline);
    const built: maneuvers.BuildResult = if (options.type == .maneuvers)
        try maneuvers.buildAnnotated(arena, &corrected, .{ .roundabout_exits = options.roundabout_exits }, deadline)
    else
        try verbal_instructions.build(arena, &corrected, .{
            .language = options.language,
            .roundabout_exits = options.roundabout_exits,
            .units = options.units,
        }, deadline);
    var out = try summarize(&built.trip_leg, options.units, deadline);
    const list = try arena.alloc(directions.Maneuver, built.maneuvers.len);
    for (built.maneuvers, list) |*from, *to| {
        if (deadline.expired()) return error.DeadlineExceeded;
        to.* = convert(from, options.units);
    }
    out.maneuver = list;
    return .{ .trip_leg = built.trip_leg, .directions = out };
}

/// Edges too short to have a heading take it from the next edge, or from
/// the previous one. Nodes are copied only when an edge needs this.
fn updateHeadings(arena: std.mem.Allocator, leg: *const trip.TripLeg, deadline: io.Deadline) !trip.TripLeg {
    const min_length_km: f32 = 0.001;
    var out = leg.*;
    var copied: ?[]trip.Node = null;
    for (leg.node, 0..) |node, i| {
        if (i % 1024 == 0 and deadline.expired()) return error.DeadlineExceeded;
        const edge = node.edge orelse continue;
        if (edge.length_km > min_length_km or edge.begin_heading != 0 or edge.end_heading != 0) continue;
        const next = if (i + 1 < out.node.len) out.node[i + 1].edge else null;
        const previous = if (i > 0) out.node[i - 1].edge else null;
        const heading = if (next != null and next.?.length_km > min_length_km)
            next.?.begin_heading
        else if (previous != null and previous.?.length_km > min_length_km)
            previous.?.end_heading
        else
            continue;
        const nodes = copied orelse blk: {
            const fresh = try arena.dupe(trip.Node, leg.node);
            copied = fresh;
            out.node = fresh;
            break :blk fresh;
        };
        nodes[i].edge.?.begin_heading = heading;
        nodes[i].edge.?.end_heading = heading;
    }
    return out;
}

fn convert(from: *const Maneuver, units: request.Units) directions.Maneuver {
    const drive = from.travel_mode == .kDrive;
    return .{
        .type = from.type,
        .text_instruction = from.instruction,
        .street_name = from.street_names,
        .length = from.length(units),
        .time = from.time,
        .begin_cardinal_direction = from.begin_cardinal_direction,
        .begin_heading = from.begin_heading,
        .begin_shape_index = from.begin_shape_index,
        .end_shape_index = from.end_shape_index,
        .portions_toll = from.portions_toll,
        .portions_unpaved = from.portions_unpaved,
        .verbal_transition_alert_instruction = from.verbal_transition_alert_instruction,
        .verbal_pre_transition_instruction = from.verbal_pre_transition_instruction,
        .verbal_post_transition_instruction = from.verbal_post_transition_instruction,
        .begin_street_name = from.begin_street_names,
        .sign = if (from.hasSigns()) .{
            .exit_numbers = from.signs.exit_numbers,
            .exit_onto_streets = from.signs.exit_onto_streets,
            .exit_toward_locations = from.signs.exit_toward_locations,
            .exit_names = from.signs.exit_names,
            .guide_onto_streets = from.signs.guide_onto_streets,
            .guide_toward_locations = from.signs.guide_toward_locations,
            .junction_names = from.signs.junction_names,
        } else null,
        .roundabout_exit_count = from.roundabout_exit_count,
        .depart_instruction = from.depart_instruction,
        .verbal_depart_instruction = from.verbal_depart_instruction,
        .arrive_instruction = from.arrive_instruction,
        .verbal_arrive_instruction = from.verbal_arrive_instruction,
        .transit_info = if (from.isTransit()) from.transit_info else null,
        .verbal_multi_cue = from.hasVerbalMultiCue(),
        .travel_mode = from.travel_mode,
        .vehicle_type = if (drive) from.vehicle_type else .kCar,
        .pedestrian_type = if (from.travel_mode == .kPedestrian) from.pedestrian_type else .kFoot,
        .bicycle_type = if (from.travel_mode == .kBicycle) from.bicycle_type else .kRoad,
        .transit_type = if (from.travel_mode == .kTransit) from.transit_type else .kTram,
        .begin_path_index = from.begin_node_index,
        .end_path_index = from.end_node_index,
        .to_stay_on = from.to_stay_on,
        .roundabout_exit_street_names = from.roundabout_exit_street_names,
        .turn_degree = from.turn_degree,
        .has_time_restrictions = from.has_time_restrictions,
        .guidance_views = from.guidance_views,
        .bss_maneuver_type = from.bss_maneuver_type,
        .verbal_succinct_transition_instruction = from.verbal_succinct_transition_instruction,
        .bss_info = from.bss_info,
        .portions_highway = from.portions_highway,
        .portions_ferry = from.ferry,
        .landmarks = from.landmarks,
    };
}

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

test "an edge without a heading takes it from its neighbour" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const long: trip.Edge = .{ .length_km = 1, .begin_heading = 90, .end_heading = 100 };
    const nodes = [_]trip.Node{ .{ .edge = .{} }, .{ .edge = long }, .{ .edge = .{} }, .{} };
    const result = try updateHeadings(state.allocator(), &.{ .node = &nodes }, .none);
    try std.testing.expectEqual(90, result.node[0].edge.?.begin_heading);
    try std.testing.expectEqual(90, result.node[0].edge.?.end_heading);
    try std.testing.expectEqual(100, result.node[2].edge.?.begin_heading);
    const untouched = try updateHeadings(std.testing.failing_allocator, &.{ .node = nodes[1..2] }, .none);
    try std.testing.expectEqual(90, untouched.node[0].edge.?.begin_heading);
}
