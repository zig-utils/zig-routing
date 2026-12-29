// Ported from SetElevation in src/thor/triplegbuilder.cc,
// valhalla/midgard/elevation_encoding.h and get_elevation in
// valhalla/tyr/serializers.h (Valhalla 3.9.3).
//! The height of the ground along a route.
const std = @import("std");
const dem = @import("../elevation/root.zig");
const geo = @import("../geo/root.zig");
const graph = @import("../graph/root.zig");
const io = @import("../infra/io.zig");
const model = @import("../api/trip.zig");
const legs = @import("legs.zig");
const search = @import("search.zig");
const Segment = @import("endpoints.zig").Segment;
const Allocator = std.mem.Allocator;
const View = graph.reader.View;

/// What stands for an unknown height.
pub const unknown: f32 = @floatFromInt(graph.cold.no_elevation);
/// The most metres between two heights of an edge.
const longest_step = 32;

fn steps(metres: f64) u32 {
    return @as(u32, @intFromFloat(@min(metres, 1e9) / longest_step)) + 1;
}

/// Give every street edge of a leg its heights, at equal steps from its first
/// to its last point. Bridges, tunnels and ferries go straight from one end
/// to the other, whatever lies below or above them.
pub fn annotate(a: Allocator, view: *const View, source: ?dem.Source, segments: []const Segment, geometry: *const legs.Leg, nodes: []model.Node, control: search.Control) !void {
    if (segments.len != geometry.edges.len or nodes.len < segments.len) return error.InvalidRoute;
    var sampler: ?dem.Sampler = if (source) |tiles| tiles.sampler() else null;
    defer if (sampler) |*open| open.deinit();
    var points: std.ArrayList(geo.PointLL) = .empty;
    defer points.deinit(a);
    for (segments, geometry.edges, nodes[0..segments.len]) |segment, edge, *node| {
        try control.check();
        if (edge.ride != null) continue;
        const out = if (node.edge) |*found| found else return error.InvalidRoute;
        const shape = geometry.shape[edge.shape_begin .. edge.shape_end + 1];
        const metres = geo.line.length(shape);
        const count = steps(metres);
        const heights = try a.alloc(f32, count + 1);
        const directed = try view.edge(segment.edge);
        const class = try view.class(directed.cls.class_id);
        if (class.flags.bridge or class.flags.tunnel or class.category.use == @backingInt(graph.constants.Use.ferry) or class.category.use == @backingInt(graph.constants.Use.rail_ferry)) {
            const tail = (try view.edge(try view.oppEdge(segment.edge))).head;
            const from = try heightAt(&sampler, try place(view, tail), control.deadline);
            const to = try heightAt(&sampler, try place(view, directed.head), control.deadline);
            for (heights, 0..) |*height, i| {
                const share: f32 = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(count));
                height.* = between(from, to, segment.begin + (segment.end - segment.begin) * share);
            }
        } else {
            points.clearRetainingCapacity();
            try geo.line.uniformResampleSpherical(a, shape, metres, count + 1, &points);
            for (heights, 0..) |*height, i| {
                if (i % 256 == 0) try control.check();
                height.* = try heightAt(&sampler, points.items[@min(i, points.items.len - 1)], control.deadline);
            }
        }
        out.elevation = heights;
        out.elevation_sampling_interval = @floatCast(metres / @as(f64, @floatFromInt(count)));
    }
}

fn place(view: *const View, node: u32) !geo.PointLL {
    const coordinates = view.coordinates orelse return error.MissingCoordinates;
    if (node >= coordinates.len) return error.InvalidNode;
    return coordinates[node].toOsmPoint();
}

fn heightAt(sampler: *?dem.Sampler, point: geo.PointLL, deadline: io.Deadline) !f32 {
    const open = if (sampler.*) |*found| found else return unknown;
    const height = try open.getUntil(point, deadline);
    return if (height == dem.hgt.no_data_value) unknown else @floatCast(height);
}

fn between(from: f32, to: f32, share: f64) f32 {
    if (from == unknown or to == unknown) return if (share <= 0) from else if (share >= 1) to else unknown;
    return @floatCast(from * (1 - share) + to * share);
}

/// The heights of a whole leg at every `interval` metres, and at its end.
pub fn along(a: Allocator, nodes: []const model.Node, interval: f32, deadline: io.Deadline) ![]const f32 {
    if (!(interval > 0)) return error.InvalidInterval;
    const spacing: f64 = interval;
    var out: std.ArrayList(f32) = .empty;
    errdefer out.deinit(a);
    var prior: ?f32 = null;
    var remaining: f64 = 0;
    var spans: std.ArrayList([2]usize) = .empty;
    defer spans.deinit(a);
    var bridges: u32 = 0;
    var first_bridge: usize = 0;
    for (nodes) |*node| {
        if (deadline.expired()) return error.DeadlineExceeded;
        const edge = if (node.edge) |*found| found else continue;
        if (edge.elevation.len == 0) continue;
        if (prior == null) {
            prior = edge.elevation[0];
            try out.append(a, edge.elevation[0]);
        }
        if (edge.bridge or edge.tunnel) {
            if (bridges == 0) first_bridge = out.items.len;
            bridges += 1;
        } else {
            if (bridges > 1) try spans.append(a, .{ first_bridge, out.items.len - 1 });
            bridges = 0;
        }
        const step: f64 = edge.elevation_sampling_interval;
        for (edge.elevation[1..]) |height| {
            var distance = spacing - remaining;
            remaining += step;
            while (remaining > spacing) {
                if (out.items.len % 256 == 0 and deadline.expired()) return error.DeadlineExceeded;
                try out.append(a, between(prior.?, height, distance / step));
                remaining -= spacing;
                distance += spacing;
            }
            prior = height;
        }
    }
    const last = prior orelse return &.{};
    try out.append(a, last);
    if (bridges > 1) try spans.append(a, .{ first_bridge, out.items.len - 1 });
    for (spans.items) |span| try straighten(out.items, span, deadline);
    return out.toOwnedSlice(a);
}

/// A bridge or tunnel of several edges goes straight from the height before
/// it to the one behind it.
fn straighten(heights: []f32, span: [2]usize, deadline: io.Deadline) !void {
    const first, const last = span;
    if (first >= heights.len or last >= heights.len or first >= last) return;
    const before = first -| 1;
    const behind = @min(last + 1, heights.len - 1);
    const from = heights[before];
    const to = heights[behind];
    for (heights[first .. last + 1], first..) |*height, i| {
        if (i % 256 == 0 and deadline.expired()) return error.DeadlineExceeded;
        height.* = between(from, to, @as(f64, @floatFromInt(i - before)) / @as(f64, @floatFromInt(behind - before)));
    }
}

test "heights at equal steps along a leg" {
    const t = std.testing;
    var storage: std.heap.ArenaAllocator = .init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const nodes = [_]model.Node{
        .{ .edge = .{ .elevation = &.{ 0, 10 }, .elevation_sampling_interval = 25 } },
        .{ .edge = .{ .elevation = &.{ 10, 20, 0 }, .elevation_sampling_interval = 20 } },
        .{},
    };
    const heights = try along(a, &nodes, 10, .none);
    // 65 metres: 0, 10, ..., 60, and the end.
    try t.expectEqual(8, heights.len);
    for ([_]f32{ 0, 4, 8, 12.5, 17.5, 15, 5, 0 }, heights) |expected, height| try t.expectApproxEqAbs(expected, height, 1e-4);
    try t.expectEqual(0, (try along(a, &.{}, 10, .none)).len);
    try t.expectError(error.InvalidInterval, along(a, &nodes, 0, .none));
}

test "a bridge of two edges is straight and an unknown height stays unknown" {
    const t = std.testing;
    var storage: std.heap.ArenaAllocator = .init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var nodes = [_]model.Node{
        .{ .edge = .{ .elevation = &.{ 50, 50 }, .elevation_sampling_interval = 10 } },
        .{ .edge = .{ .elevation = &.{ 50, 0 }, .elevation_sampling_interval = 20, .bridge = true } },
        .{ .edge = .{ .elevation = &.{ 0, 50 }, .elevation_sampling_interval = 20, .bridge = true } },
        .{ .edge = .{ .elevation = &.{ 50, 50 }, .elevation_sampling_interval = 10 } },
    };
    for (try along(a, &nodes, 5, .none)) |height| try t.expectApproxEqAbs(50, height, 1e-4);
    nodes[3].edge.?.elevation = &.{ unknown, unknown };
    const heights = try along(a, &nodes, 5, .none);
    try t.expectEqual(unknown, heights[heights.len - 1]);
    try t.expectEqual(50, heights[0]);
}
