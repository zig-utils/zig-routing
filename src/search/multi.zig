// Ported from src/thor/route_action.cc (Valhalla 3.9.3).

const std = @import("std");
const graph = @import("../graph/root.zig");
const io = @import("../infra/io.zig");
const scratch = @import("../infra/arena.zig");
const api = @import("../api/request.zig");
const snap = @import("../snap/search.zig");
const Reach = @import("../snap/reach.zig").Counts;
const Cost = @import("../costing/compiled.zig").Cost;
const endpoints = @import("endpoints.zig");
const search = @import("search.zig");
const EdgeId = graph.format.EdgeId;
const TimeInfo = graph.time_info.TimeInfo;

pub const Waypoint = struct {
    elapsed_secs: f32,
    waiting_secs: f32,
    date_time: ?[]const u8,
    time_zone_offset: []const u8 = "",
    time_zone_name: []const u8 = "",
    ignored_filter: bool,
    clock: TimeInfo = .{},
};

pub const SegmentContext = struct {
    pair: usize,
    starts_pair: bool,
};

pub const Leg = struct {
    origin: usize,
    destination: usize,
    segments: []const endpoints.Segment,
    segment_contexts: []const SegmentContext,
    length_km: f32,
    cost: Cost,
};

pub const Route = struct {
    legs: []const Leg,
    waypoints: []const Waypoint,
    total: Cost,
    retried: bool,
    invariant_time: bool = false,
    /// Searched backwards from the clock of the last waypoint.
    arrive_by: bool = false,
};

pub const Options = struct {
    search: endpoints.Options,
    defaults: snap.Defaults = .{},
    date_time_type: api.DateTimeType = .no_time,
    now: ?i64 = null,
};

const PairPaths = struct {
    paths: []const endpoints.Path,
    times: []const TimeInfo,
};

/// Find consecutive paths, keeping the arriving edge when the stop
/// forbids reversing. Return legs and waypoints in physical travel order.
pub fn route(engine: anytype, arena: *scratch.Arena, kernel: anytype, locations: []const api.Location, correlations: []const snap.PathLocation, settings: Options, control: search.Control) !Route {
    return guidedRoute(engine, arena, kernel, locations, correlations, settings, Unguided{}, control);
}

const Unguided = struct {
    pub fn aim(_: Unguided, _: search.Direction, _: []const endpoints.Candidate, _: search.Control) !search.Zero {
        return .{};
    }
};

/// `guide.aim` returns the potential for a search that ends at any of the
/// candidates. It must not take its memory from `arena`.
pub fn guidedRoute(engine: anytype, arena: *scratch.Arena, kernel: anytype, locations: []const api.Location, correlations: []const snap.PathLocation, settings: Options, guide: anytype, control: search.Control) !Route {
    try control.check();
    if (locations.len < 2 or locations.len != correlations.len) return error.InvalidLocations;
    const a = arena.allocator();
    const ranked = try a.alloc(endpoints.Ranked, locations.len);
    for (correlations, ranked) |location, *out| {
        out.* = try endpoints.rank(a, location, settings.search.costing, control);
    }
    var options = settings;
    if (options.date_time_type != .no_time) {
        options.search.direction = if (options.date_time_type == .arrive_by) .reverse else .forward;
        options.search.timing.invariant = options.date_time_type == .invariant;
        // Freeze the request clock for the whole search and a reachability retry.
        if (options.now == null) options.now = io.wallSeconds();
    }
    const point = arena.mark();
    var retried = false;
    const paths = findPairs(engine, arena, kernel, locations, ranked, options, true, guide, control) catch |err| blk: {
        if (err != error.RetryReachability) return err;
        arena.rewind(point);
        const reachable = try a.dupe(endpoints.Ranked, ranked);
        for (locations[1 .. locations.len - 1], reachable[1 .. reachable.len - 1]) |location, *ranked_location| {
            const minimum = snap.thresholds(location, options.defaults);
            ranked_location.* = try filter(a, ranked_location.*, .{ .reach = minimum }, control);
            if (ranked_location.preferred_count == 0) return error.NoPath;
        }
        retried = true;
        break :blk try findPairs(engine, arena, kernel, locations, reachable, options, false, guide, control);
    };
    var found = try assemble(a, engine.view, locations, ranked, paths, retried, options.search.timing.invariant, control);
    found.arrive_by = options.date_time_type == .arrive_by;
    return found;
}

/// The route of a path that was found by other means, between two locations.
/// `clock` starts at the first one.
pub fn single(a: std.mem.Allocator, view: *const graph.reader.View, locations: []const api.Location, ranked: []const endpoints.Ranked, path: endpoints.Path, clock: search.Timing, control: search.Control) !Route {
    if (locations.len != 2 or ranked.len != 2) return error.InvalidLocations;
    var times: []TimeInfo = &.{};
    if (clock.start.valid) {
        times = try a.alloc(TimeInfo, 2);
        times[0] = clock.start;
        times[1] = try clock.at(view, try edgeHead(view, path.segments[path.segments.len - 1].edge), @floor(path.secs + 0.5), .forward);
    }
    return assemble(a, view, locations, ranked, .{ .paths = &.{path}, .times = times }, false, clock.invariant, control);
}

/// The route of a path that was priced without a time. The clock of the
/// place that has one tells that of the other.
pub fn untimed(a: std.mem.Allocator, view: *const graph.reader.View, locations: []const api.Location, ranked: []const endpoints.Ranked, path: endpoints.Path, kind: api.DateTimeType, now: i64, control: search.Control) !Route {
    const first = path.segments[0].edge;
    const last = path.segments[path.segments.len - 1].edge;
    if (kind != .arrive_by) return single(a, view, locations, ranked, path, try startTiming(view, first, kind, locations[0].date_time, now, control), control);
    const arrival = try startTiming(view, last, kind, locations[1].date_time, now, control);
    if (!arrival.start.valid) return single(a, view, locations, ranked, path, .{}, control);
    const times = try a.dupe(TimeInfo, &.{ try arrival.at(view, try edgeHead(view, first), @ceil(path.secs - 0.5), .reverse), arrival.start });
    return assemble(a, view, locations, ranked, .{ .paths = &.{path}, .times = times }, false, false, control);
}

fn isThrough(kind: api.LocationType) bool {
    return kind == .through or kind == .break_through;
}

/// Whether the turns of a trip are checked, also at its start. Nothing is
/// known of an engine that has kernels of its own, which all do.
fn turnsAreChecked(comptime K: type) bool {
    return K == void or @hasDecl(K, "allowedTurn");
}

fn isBreak(kind: api.LocationType) bool {
    return kind == .@"break" or kind == .break_through;
}

const Filter = union(enum) {
    edge: EdgeId,
    reach: Reach,
};

fn filter(a: std.mem.Allocator, input: endpoints.Ranked, condition: Filter, control: search.Control) !endpoints.Ranked {
    const kept = try a.alloc(endpoints.Candidate, input.all.len);
    var count: usize = 0;
    var preferred: usize = 0;
    for (input.all, 0..) |candidate, i| {
        if (i % 64 == 0) try control.check();
        const keep = switch (condition) {
            .edge => |edge| candidate.edge == edge,
            .reach => |minimum| candidate.reach.satisfies(minimum),
        };
        if (!keep) continue;
        kept[count] = candidate;
        count += 1;
        preferred += @intFromBool(i < input.preferred_count);
    }
    return .{
        .all = kept[0..count],
        .preferred_count = preferred,
        .ignored_filter = input.ignored_filter,
    };
}

fn findPairs(engine: anytype, arena: *scratch.Arena, kernel: anytype, locations: []const api.Location, candidates: []const endpoints.Ranked, options: Options, allow_reach_retry: bool, guide: anytype, control: search.Control) !PairPaths {
    const a = arena.allocator();
    const paths = try a.alloc(endpoints.Path, candidates.len - 1);
    const reverse = options.search.direction == .reverse;
    const anchor = if (reverse) locations.len - 1 else 0;
    var clock = options.search.timing;
    if (!clock.start.valid and options.date_time_type != .no_time and candidates[anchor].all.len != 0) {
        clock = try startTiming(engine.view, candidates[anchor].all[0].edge, options.date_time_type, locations[anchor].date_time, options.now.?, control);
    }
    const times: []TimeInfo = if (clock.start.valid) try a.alloc(TimeInfo, locations.len) else &.{};
    var carried: ?EdgeId = null;
    for (0..paths.len) |step| {
        try control.check();
        const pair = if (reverse) paths.len - step - 1 else step;
        var from = candidates[pair];
        var to = candidates[pair + 1];
        const waypoint = if (reverse) pair + 1 else pair;
        var pair_options = options.search;
        pair_options.timing = clock;
        pair_options.forbid_initial_uturn = false;
        var restricted: ?endpoints.Ranked = null;
        if (carried) |edge| {
            if (isThrough(locations[waypoint].type)) {
                const passing = if (reverse) &to else &from;
                passing.* = try filter(a, passing.*, .{ .edge = edge }, control);
                restricted = passing.*;
                // The costings only turn round where the street ends, and
                // there the trip has no other way to go on.
                pair_options.forbid_initial_uturn = comptime !turnsAreChecked(@TypeOf(kernel));
            }
        }
        const potential = try guide.aim(pair_options.direction, if (reverse) from.all else to.all, control);
        const result = if (comptime @hasDecl(@typeInfo(@TypeOf(engine)).pointer.child, "routePair"))
            engine.routePair(arena, pair, from, to, pair_options, control)
        else
            endpoints.routeRanked(engine, arena, kernel, from, to, pair_options, potential, control);
        const path = result catch |err| {
            if (err != error.NoPath or !allow_reach_retry) return err;
            if (restricted) |choice| {
                if (choice.preferred_count != 0 and
                    !choice.all[0].reach.satisfies(snap.thresholds(locations[waypoint], options.defaults)))
                    return error.RetryReachability;
            }
            return err;
        };
        paths[pair] = path;
        carried = if (reverse) path.segments[0].edge else path.segments[path.segments.len - 1].edge;
        if (clock.start.valid) {
            const start_edge = if (reverse) path.segments[path.segments.len - 1].edge else path.segments[0].edge;
            if (step == 0)
                times[anchor] = try clock.at(engine.view, try edgeHead(engine.view, start_edge), 0, options.search.direction);
            const next_waypoint = if (reverse) pair else pair + 1;
            const waiting = waypointWait(locations, next_waypoint);
            const offset = if (reverse) @ceil(path.secs - 0.5) else @floor(path.secs + waiting + 0.5);
            const node = try edgeHead(engine.view, carried.?);
            const next = try clock.at(engine.view, node, offset, options.search.direction);
            times[next_waypoint] = next;
            clock.start = next;
            if (reverse and waiting != 0)
                clock.start = try clock.at(engine.view, node, @ceil(waiting - 0.5), .reverse);
        }
    }
    return .{ .paths = paths, .times = times };
}

pub fn startTiming(view: *const graph.reader.View, edge: EdgeId, mode: api.DateTimeType, date: ?[]const u8, now: i64, control: search.Control) !search.Timing {
    if (mode == .no_time) return .{};
    const text = date orelse if (mode == .current) "current" else "";
    return .{
        .start = try TimeInfo.fromNode(view, try edgeHead(view, edge), text, now, control.deadline),
        .invariant = mode == .invariant,
    };
}

fn edgeHead(view: *const graph.reader.View, edge: EdgeId) !graph.format.NodeId {
    return @fromBackingInt((try view.edge(edge)).head);
}

fn waypointWait(locations: []const api.Location, index: usize) f32 {
    const place = locations[index];
    if (index == 0 or index + 1 == locations.len or !isBreak(place.type)) return 0;
    return if (std.math.isFinite(place.waiting_secs)) @max(0, place.waiting_secs) else 0;
}

fn assemble(a: std.mem.Allocator, view: *const graph.reader.View, locations: []const api.Location, ranked: []const endpoints.Ranked, pairs: PairPaths, reach_retry: bool, invariant_time: bool, control: search.Control) !Route {
    const paths = pairs.paths;
    var leg_count: usize = 1;
    var segment_count: usize = 0;
    for (paths, 0..) |path, i| {
        if (i % 64 == 0) try control.check();
        segment_count = try std.math.add(usize, segment_count, path.segments.len);
        if (i + 1 < paths.len and isBreak(locations[i + 1].type)) leg_count += 1;
    }
    const legs = try a.alloc(Leg, leg_count);
    const segments = try a.alloc(endpoints.Segment, segment_count);
    const segment_contexts = try a.alloc(SegmentContext, segment_count);
    const waypoints = try a.alloc(Waypoint, locations.len);

    var total: Cost = .{};
    var leg_cost: Cost = .{};
    var length_km: f32 = 0;
    var leg_index: usize = 0;
    var leg_origin: usize = 0;
    var leg_start: usize = 0;
    var end: usize = 0;
    var retried = reach_retry;
    waypoints[0] = try timing(a, view, locations, ranked, pairs.times, 0, 0);
    for (paths, 0..) |path, i| {
        try control.check();
        const step: Cost = .{ .cost = path.cost, .secs = path.secs };
        total = total.add(step);
        leg_cost = leg_cost.add(step);
        retried = retried or path.retried;
        waypoints[i + 1] = try timing(a, view, locations, ranked, pairs.times, i + 1, total.secs);

        // Preserve both cuts at waypoints inside an edge. At a node, the
        // search may represent continuity with a repeated zero-length cut.
        for (path.segments, 0..) |segment, j| {
            if (j % 1024 == 0) try control.check();
            var starts_pair = j == 0;
            if (j == 0 and end > leg_start and segment.edge == segments[end - 1].edge) {
                if (atNode(segment)) continue;
                if (atNode(segments[end - 1])) {
                    // The previous search entered this edge at the node.
                    // Its transition still belongs to the stitched path.
                    starts_pair = segment_contexts[end - 1].starts_pair;
                    end -= 1;
                }
            }
            segments[end] = segment;
            segment_contexts[end] = .{ .pair = i, .starts_pair = starts_pair };
            end += 1;
            // TripLegBuilder stores the edge's fractional kilometres as
            // f32 and EnhancedTripLeg::GetLength sums those in path order.
            const metres: f32 = @floatFromInt((try view.edge(segment.edge)).geom.len_m);
            length_km += metres * 0.001 * (segment.end - segment.begin);
        }
        if (i + 1 == paths.len or isBreak(locations[i + 1].type)) {
            legs[leg_index] = .{
                .origin = leg_origin,
                .destination = i + 1,
                .segments = segments[leg_start..end],
                .segment_contexts = segment_contexts[leg_start..end],
                .length_km = length_km,
                .cost = leg_cost,
            };
            leg_index += 1;
            leg_origin = i + 1;
            leg_start = end;
            leg_cost = .{};
            length_km = 0;
        }
    }
    return .{ .legs = legs, .waypoints = waypoints, .total = total, .retried = retried, .invariant_time = invariant_time };
}

fn atNode(segment: endpoints.Segment) bool {
    return segment.begin == segment.end and (segment.begin == 0 or segment.begin == 1);
}

fn timing(a: std.mem.Allocator, view: *const graph.reader.View, locations: []const api.Location, ranked: []const endpoints.Ranked, times: []const TimeInfo, index: usize, elapsed: f32) !Waypoint {
    const location = locations[index];
    var result: Waypoint = .{
        .elapsed_secs = elapsed,
        .waiting_secs = location.waiting_secs,
        .date_time = location.date_time,
        .ignored_filter = ranked[index].ignored_filter,
    };
    if (times.len == 0) return result;
    result.clock = times[index];
    result.waiting_secs = waypointWait(locations, index);
    const buffer = try a.alloc(u8, 22);
    const rules = if (view.tz_rules) |*present| present else null;
    if (try result.clock.display(rules, buffer)) |formatted| {
        result.date_time = formatted.date_time;
        result.time_zone_offset = formatted.time_zone_offset;
        result.time_zone_name = formatted.time_zone_name;
    }
    return result;
}
