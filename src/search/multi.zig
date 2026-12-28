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
    const options = settled(settings);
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
    return assemble(a, engine.view, locations, ranked, paths, retried, options.search.timing.invariant, control);
}

/// Freeze the request clock for the whole search and a reachability retry.
pub fn settled(settings: Options) Options {
    var options = settings;
    if (options.date_time_type != .no_time) {
        options.search.direction = if (options.date_time_type == .arrive_by) .reverse else .forward;
        options.search.timing.invariant = options.date_time_type == .invariant;
        if (options.now == null) options.now = io.wallSeconds();
    }
    return options;
}

/// The clock of a search that starts at this place.
pub fn clockAt(view: *const graph.reader.View, place: endpoints.Ranked, date: ?[]const u8, options: Options, control: search.Control) !search.Timing {
    const clock = options.search.timing;
    if (clock.start.valid or options.date_time_type == .no_time or place.all.len == 0) return clock;
    return startTiming(view, place.all[0].edge, options.date_time_type, date, options.now.?, control);
}

/// The route along a path that a search has already found between two places.
/// `clock` belongs to the place where that search started.
pub fn alongPath(a: std.mem.Allocator, view: *const graph.reader.View, locations: *const [2]api.Location, ranked: *const [2]endpoints.Ranked, path: endpoints.Path, clock: search.Timing, direction: search.Direction, control: search.Control) !Route {
    const times: []TimeInfo = if (clock.start.valid) try a.alloc(TimeInfo, 2) else &.{};
    if (clock.start.valid) {
        var running = clock;
        try advance(view, locations, path, 0, true, direction, &running, times);
    }
    return assemble(a, view, locations, ranked, .{ .paths = &.{path}, .times = times }, false, clock.invariant, control);
}

/// Set the time at the far end of a path, and at its start if it is the first
/// one, and move the clock to where the next search starts.
fn advance(view: *const graph.reader.View, locations: []const api.Location, path: endpoints.Path, pair: usize, first: bool, direction: search.Direction, clock: *search.Timing, times: []TimeInfo) !void {
    const reverse = direction == .reverse;
    const segments = path.segments;
    const start_edge = segments[if (reverse) segments.len - 1 else 0].edge;
    const end_edge = segments[if (reverse) 0 else segments.len - 1].edge;
    if (first)
        times[if (reverse) pair + 1 else pair] = try clock.at(view, try edgeHead(view, start_edge), 0, direction);
    const next_waypoint = if (reverse) pair else pair + 1;
    const waiting = waypointWait(locations, next_waypoint);
    const offset = if (reverse) @ceil(path.secs - 0.5) else @floor(path.secs + waiting + 0.5);
    const node = try edgeHead(view, end_edge);
    const next = try clock.at(view, node, offset, direction);
    times[next_waypoint] = next;
    clock.start = next;
    if (reverse and waiting != 0)
        clock.start = try clock.at(view, node, @ceil(waiting - 0.5), .reverse);
}

fn isThrough(kind: api.LocationType) bool {
    return kind == .through or kind == .break_through;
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
    var clock = try clockAt(engine.view, candidates[anchor], locations[anchor].date_time, options, control);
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
                pair_options.forbid_initial_uturn = true;
            }
        }
        const potential = try guide.aim(pair_options.direction, if (reverse) from.all else to.all, control);
        const path = endpoints.routeRanked(engine, arena, kernel, from, to, pair_options, potential, control) catch |err| {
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
        if (clock.start.valid) try advance(engine.view, locations, path, pair, step == 0, options.search.direction, &clock, times);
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
