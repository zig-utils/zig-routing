// Ported from src/thor/alternates.cc (Valhalla 3.9.3): the limits on
// stretch, sharing and detours. Upstream takes its candidates from the
// connections of a bidirectional search and leaves local optimality open.
// Here a candidate is the best route once the routes so far cost more.

const std = @import("std");
const api = @import("../api/request.zig");
const geo = @import("../geo/root.zig");
const graph = @import("../graph/root.zig");
const Arena = @import("../infra/arena.zig").Arena;
const snap = @import("../snap/search.zig");
const core = @import("search.zig");
const endpoints = @import("endpoints.zig");
const multi = @import("multi.zig");
const Recost = @import("legs.zig").Recost;
const EdgeId = graph.format.EdgeId;
const Segment = endpoints.Segment;
const View = graph.reader.View;

/// A detour may cost this many times the part of the best route it replaces.
pub const max_detour: f64 = 2;
/// Every piece of a detour up to half this share of the best route's cost
/// is itself a best route between its ends.
pub const optimal_share: f64 = 0.2;
/// Search costs are sums of f32 prices, in another order than a recost.
const rounding: f64 = 1e-4;

/// Share of a route's length that an alternate may have in common with it,
/// by the straight distance between the endpoints in metres.
pub fn maxSharing(metres: f64) f64 {
    if (metres < 10_000) return 0.6;
    if (metres < 100_000) return 0.6 + (0.75 - 0.6) * (metres - 10_000) / (100_000 - 10_000);
    return 0.75;
}

/// How many times the best cost an alternate may cost.
pub fn maxStretch(cost: f64) f64 {
    if (cost < 10 * 60) return 2;
    if (cost < 5 * 3600) {
        // Upstream's fit through 2.0 at 10 minutes, 1.75 at 20, 1.5 at 30,
        // 1.4 at an hour, 1.3 at two hours and 1.25 at five.
        return 1.21067994e+00 + 7.22941576e+02 / cost + -1.45726221e+05 / (cost * cost);
    }
    return 1.25;
}

/// A route with the plain price of each of its edges.
pub const Priced = struct {
    segments: []const Segment,
    steps: []const Recost.Step,

    pub fn cost(self: Priced) f64 {
        return self.steps[self.steps.len - 1].elapsed.cost;
    }

    /// Cost of the edges from `first` up to `end`, without the turn onto
    /// the first of them.
    fn between(self: Priced, first: usize, end: usize) f64 {
        if (first == end) return 0;
        const before: f64 = if (first == 0) 0 else self.steps[first - 1].elapsed.cost;
        return self.steps[end - 1].elapsed.cost - before - self.steps[first].transition.cost;
    }

    fn length(self: Priced) f64 {
        var metres: f64 = 0;
        for (self.steps) |step| metres += step.length_m;
        return metres;
    }
};

/// Where a candidate leaves the best route and comes back to it.
pub const Detour = struct { best: [2]usize, candidate: [2]usize };

const Position = std.AutoHashMapUnmanaged(EdgeId, u32);

fn positions(a: std.mem.Allocator, segments: []const Segment) !Position {
    var map: Position = .empty;
    try map.ensureTotalCapacity(a, @intCast(segments.len));
    for (segments, 0..) |segment, i| map.putAssumeCapacity(segment.edge, @intCast(i));
    return map;
}

/// Every maximal part of `candidate` that is not on `best`, in order.
pub fn detours(a: std.mem.Allocator, best: Priced, candidate: Priced) ![]const Detour {
    const on_best = try positions(a, best.segments);
    var list: std.ArrayList(Detour) = .empty;
    var left: usize = 0;
    var start: usize = 0;
    for (candidate.segments, 0..) |segment, i| {
        const at = on_best.get(segment.edge) orelse continue;
        // A shared edge that is out of order belongs to the detour.
        if (at < left) continue;
        if (i > start or at > left) try list.append(a, .{ .best = .{ left, at }, .candidate = .{ start, i } });
        left = at + 1;
        start = i + 1;
    }
    if (start < candidate.segments.len or left < best.segments.len)
        try list.append(a, .{ .best = .{ left, best.segments.len }, .candidate = .{ start, candidate.segments.len } });
    return list.items;
}

/// The limits that need no search: total stretch, sharing with each chosen
/// route, and the cost and size of every detour.
pub fn viable(a: std.mem.Allocator, chosen: []const Priced, candidate: Priced, sharing: f64, control: core.Control) !bool {
    const best = chosen[0];
    if (candidate.cost() >= best.cost() * maxStretch(best.cost())) return false;
    for (chosen) |route| {
        try control.check();
        const on_route = try positions(a, route.segments);
        var shared: f64 = 0;
        for (candidate.segments, candidate.steps) |segment, step| {
            if (on_route.contains(segment.edge)) shared += step.length_m;
        }
        if (shared > sharing * route.length()) return false;
    }
    const found = try detours(a, best, candidate);
    if (found.len == 0) return false;
    for (found) |detour| {
        const replaced = best.between(detour.best[0], detour.best[1]);
        const taken = candidate.between(detour.candidate[0], detour.candidate[1]);
        if (taken > max_detour * replaced) return false;
        // The best route is a cheaper way past all of a short detour.
        if (taken < optimal_share * best.cost() and taken > replaced * (1 + rounding)) return false;
    }
    return true;
}

pub const Query = struct {
    locations: []const api.Location,
    correlations: []const snap.PathLocation,
    settings: multi.Options,
    count: usize,
};

/// Up to `count` routes besides `best`, which joins the first and the last
/// of two locations. Fewer when no other route passes the limits.
pub fn find(engine: anytype, arena: *Arena, kernel: anytype, best: multi.Route, query: Query, guide: anytype, control: core.Control) ![]const multi.Route {
    if (query.count == 0) return &.{};
    if (query.locations.len != 2 or best.legs.len != 1) return error.InvalidLocations;
    const a = arena.allocator();
    const view = engine.view;
    const chosen = try a.alloc(Priced, query.count + 1);
    const routes = try a.alloc(multi.Route, query.count);
    const timing: core.Timing = .{ .start = best.waypoints[0].clock, .invariant = best.invariant_time };
    chosen[0] = try price(a, view, kernel, best, timing, control);
    const total = chosen[0].cost();
    if (!(total > 0)) return &.{};
    const sharing = maxSharing(try apart(query.correlations));

    // At this share the first candidate stays within the stretch limit.
    const share: f32 = @floatCast((maxStretch(total) - 1) / 2);
    var penalties: core.Penalties = .{};
    var settings = query.settings;
    settings.search.penalties = &penalties;
    var largest: f32 = 0;
    var latest = chosen[0].segments;
    var count: usize = 0;
    // A candidate that fails a limit is penalised too, and the search
    // tries again. This bounds the work when no other route is good.
    for (0..2 * query.count) |_| {
        try control.check();
        for (latest) |segment| {
            const slot = try penalties.shares.at(a, @backingInt(segment.edge));
            slot.* += share;
            largest = @max(largest, slot.*);
        }
        // Leaving a route saves at most its penalties. With this much to
        // pay on the way back, a detour shorter than the share never pays.
        penalties.rejoin = @floatCast(@as(f64, largest) * optimal_share * total);
        const candidate = multi.guidedRoute(engine, arena, kernel, query.locations, query.correlations, settings, guide, control) catch |err| switch (err) {
            error.NoPath => break,
            else => return err,
        };
        const priced = try price(a, view, kernel, candidate, timing, control);
        latest = priced.segments;
        if (!try viable(a, chosen[0 .. count + 1], priced, sharing, control)) continue;
        if (!try locallyOptimal(engine, arena, kernel, chosen[0], priced, query.settings, timing, guide, control)) continue;
        routes[count] = candidate;
        routes[count].total = priced.steps[priced.steps.len - 1].elapsed;
        count += 1;
        chosen[count] = priced;
        if (count == query.count) break;
    }
    return routes[0..count];
}

pub fn price(a: std.mem.Allocator, view: *const View, kernel: anytype, route: multi.Route, timing: core.Timing, control: core.Control) !Priced {
    const segments = route.legs[0].segments;
    const steps = try a.alloc(Recost.Step, segments.len);
    _ = try Recost.walk(view, kernel, segments, steps, .forward, .{ .timing = timing, .control = control });
    return .{ .segments = segments, .steps = steps };
}

fn apart(correlations: []const snap.PathLocation) !f64 {
    var points: [2]geo.PointLL = undefined;
    for (correlations, &points) |location, *point| {
        const edges = if (location.edges.len != 0) location.edges else location.filtered_edges;
        if (edges.len == 0) return error.NoCandidates;
        point.* = edges[0].projected;
    }
    return points[0].distance(points[1]);
}

/// Look for a cheaper way between the ends of overlapping pieces of each
/// detour. With pieces of the given share that start half a piece apart,
/// every part up to half a piece lies within one of them.
pub fn locallyOptimal(engine: anytype, arena: *Arena, kernel: anytype, best: Priced, candidate: Priced, settings: multi.Options, timing: core.Timing, guide: anytype, control: core.Control) !bool {
    const a = arena.allocator();
    const piece = optimal_share * best.cost();
    for (try detours(a, best, candidate)) |detour| {
        // Start on the edge before the detour, so the turns count as well.
        var first = detour.candidate[0] -| 1;
        const last = @min(detour.candidate[1], candidate.segments.len - 1);
        while (first < last) {
            try control.check();
            var end = first + 1;
            while (end < last and candidate.between(first + 1, end + 2) <= piece) end += 1;
            const point = arena.mark();
            const better = try cheaper(engine, arena, kernel, candidate, first, end, settings, timing, guide, control);
            arena.rewind(point);
            if (better) return false;
            if (end == last) break;
            const from = first;
            while (first + 1 < end and candidate.between(from + 1, first + 2) <= piece / 2) first += 1;
            if (first == from) first += 1;
        }
    }
    return true;
}

/// Whether another way from the end of one edge to the end of a later one
/// costs less than the candidate does.
fn cheaper(engine: anytype, arena: *Arena, kernel: anytype, candidate: Priced, first: usize, last: usize, settings: multi.Options, timing: core.Timing, guide: anytype, control: core.Control) !bool {
    const begin = candidate.segments[first];
    const end = candidate.segments[last];
    const start = [_]endpoints.Candidate{.{ .edge = begin.edge, .fraction = begin.end, .score = 0, .begin_node = false, .end_node = begin.end == 1 }};
    const goal = [_]endpoints.Candidate{.{ .edge = end.edge, .fraction = end.end, .score = 0, .begin_node = false, .end_node = end.end == 1 }};
    var options = settings.search;
    options.direction = .forward;
    options.penalties = null;
    options.timing = timing;
    if (timing.start.valid) {
        const node: graph.format.NodeId = @fromBackingInt((try engine.view.edge(begin.edge)).head);
        options.timing.start = try timing.at(engine.view, node, candidate.steps[first].elapsed.secs, .forward);
    }
    const potential = try guide.aim(.forward, &goal, control);
    const from: endpoints.Ranked = .{ .all = &start, .preferred_count = 1, .ignored_filter = false };
    const to: endpoints.Ranked = .{ .all = &goal, .preferred_count = 1, .ignored_filter = false };
    const other = endpoints.routeRanked(engine, arena, kernel, from, to, options, potential, control) catch |err| switch (err) {
        // A restriction that began earlier can close the way for a search
        // that starts here. Then there is nothing cheaper either.
        error.NoPath => return false,
        else => return err,
    };
    const taken = @as(f64, candidate.steps[last].elapsed.cost) - candidate.steps[first].elapsed.cost;
    return other.cost < taken * (1 - rounding) - 0.01;
}

const testing = std.testing;

test "limits follow upstream's thresholds" {
    try testing.expectEqual(0.6, maxSharing(9_999));
    try testing.expectApproxEqAbs(0.675, maxSharing(55_000), 1e-9);
    try testing.expectEqual(0.75, maxSharing(100_000));
    try testing.expectEqual(2, maxStretch(599));
    try testing.expectApproxEqAbs(1.75, maxStretch(1200), 0.05);
    try testing.expectApproxEqAbs(1.3, maxStretch(7200), 0.02);
    try testing.expectEqual(1.25, maxStretch(18_000));
}

fn fake(a: std.mem.Allocator, edges: []const u32, costs: []const f32) !Priced {
    const segments = try a.alloc(Segment, edges.len);
    const steps = try a.alloc(Recost.Step, edges.len);
    var sum: f32 = 0;
    for (edges, costs, segments, steps) |edge, cost, *segment, *step| {
        sum += cost;
        segment.* = .{ .edge = @fromBackingInt(edge), .begin = 0, .end = 1 };
        step.* = .{ .length_m = cost, .transition = .{}, .elapsed = .{ .cost = sum, .secs = sum } };
    }
    return .{ .segments = segments, .steps = steps };
}

test "a candidate is compared with the best route detour by detour" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const best = try fake(a, &.{ 1, 2, 3, 4, 5 }, &.{ 100, 100, 100, 100, 100 });
    try testing.expectEqual(0, (try detours(a, best, best)).len);

    const good = try fake(a, &.{ 1, 12, 13, 14, 5 }, &.{ 100, 120, 120, 120, 100 });
    const found = try detours(a, best, good);
    try testing.expectEqualDeep(&[_]Detour{.{ .best = .{ 1, 4 }, .candidate = .{ 1, 4 } }}, found);
    try testing.expect(try viable(a, &.{best}, good, 0.6, .{}));
    try testing.expect(!try viable(a, &.{best}, best, 1, .{}));
    // It shares two fifths of the best route.
    try testing.expect(!try viable(a, &.{best}, good, 0.39, .{}));
    // The same route again shares everything with the first alternate.
    try testing.expect(!try viable(a, &.{ best, good }, good, 0.6, .{}));
    // Twice the cost is the limit in total.
    try testing.expect(!try viable(a, &.{best}, try fake(a, &.{ 21, 22 }, &.{ 500, 500 }), 0.6, .{}));
    // One detour costs too much for the part it replaces.
    try testing.expect(!try viable(a, &.{best}, try fake(a, &.{ 1, 12, 3, 4, 5 }, &.{ 100, 201, 100, 100, 100 }), 1, .{}));
    // A detour below a fifth of the route is never the best way past itself.
    const short = try fake(a, &.{ 1, 2, 3, 4, 5, 6 }, &.{ 100, 100, 100, 100, 100, 100 });
    try testing.expect(!try viable(a, &.{short}, try fake(a, &.{ 1, 12, 3, 4, 5, 6 }, &.{ 100, 110, 100, 100, 100, 100 }), 1, .{}));
}
