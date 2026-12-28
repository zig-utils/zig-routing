// Ported from src/sif/recost.cc and AccumulateRecostingInfoForward in
// src/thor/triplegbuilder.cc (Valhalla 3.9.3).
//! What a finished path costs with other vehicles or other options.
const std = @import("std");
const costing = @import("../costing/root.zig");
const graph = @import("../graph/root.zig");
const io = @import("../infra/io.zig");
const kernels = @import("../match/kernel.zig");
const endpoints = @import("../search/endpoints.zig");
const legs = @import("../search/legs.zig");
const search = @import("../search/search.zig");
const traffic_live = @import("../traffic/live.zig");
const model = @import("trip.zig");
const request = @import("request.zig");
const Allocator = std.mem.Allocator;
const Segment = endpoints.Segment;
const View = graph.reader.View;
const Warnings = std.ArrayList(costing.base.Warning);

/// One of the vehicles a request asks about.
pub const Vehicle = union(enum) {
    auto: kernels.Motor(costing.auto),
    truck: kernels.Motor(costing.truck),
    motorcycle: kernels.Motor(costing.motorcycle),
    bicycle: kernels.Active(costing.bicycle),
    pedestrian: kernels.Active(costing.pedestrian),
    /// The costing that counts metres and may go anywhere.
    metres,
    /// Scheduled vehicles do not run on streets.
    transit,
};

/// A path in travel order. `starts` marks the segments that begin anew, at a
/// place on the way or behind a gap. All of it is on one clock.
pub const Path = struct {
    segments: []const Segment,
    starts: ?[]const bool = null,
    timing: search.Timing = .{},
};

pub fn prepare(a: Allocator, view: *const View, recostings: []const request.Recosting, warnings: *Warnings, control: search.Control) ![]const Vehicle {
    const vehicles = try a.alloc(Vehicle, recostings.len);
    for (recostings, vehicles) |recosting, *out| {
        try control.check();
        const object = recosting.options;
        const deadline = control.deadline;
        out.* = switch (recosting.costing) {
            .auto => .{ .auto = try motor(costing.auto, a, view, try costing.auto.parse(a, .auto, object, warnings, deadline), control) },
            .bus => .{ .auto = try motor(costing.auto, a, view, try costing.auto.parse(a, .bus, object, warnings, deadline), control) },
            .taxi => .{ .auto = try motor(costing.auto, a, view, try costing.auto.parse(a, .taxi, object, warnings, deadline), control) },
            .truck => .{ .truck = try motor(costing.truck, a, view, try costing.truck.parse(a, object, warnings, deadline), control) },
            .motorcycle => .{ .motorcycle = try motor(costing.motorcycle, a, view, try costing.motorcycle.parse(a, .motorcycle, object, warnings, deadline), control) },
            .motor_scooter => .{ .motorcycle = try motor(costing.motorcycle, a, view, try costing.motorcycle.parse(a, .motor_scooter, object, warnings, deadline), control) },
            .bicycle => .{ .bicycle = try active(costing.bicycle, a, view, try costing.bicycle.parse(a, object, warnings, deadline), control) },
            .pedestrian => .{ .pedestrian = try active(costing.pedestrian, a, view, try costing.pedestrian.parse(a, object, warnings, deadline), control) },
            .none => .metres,
            .transit => .transit,
            // The request parser refuses the ones that change vehicles.
            .bikeshare, .auto_pedestrian, .multimodal => unreachable,
        };
    }
    return vehicles;
}

fn motor(comptime m: type, a: Allocator, view: *const View, options: m.Model.Options, control: search.Control) !kernels.Motor(m) {
    const profile, const tables = try compile(m, a, view, options, control);
    return .{
        .profile = profile,
        .tables = tables,
        .arena = a,
        .control = control,
        .traffic = .{
            .observations = view.speedOverlays(@intCast(@max(0, io.wallSeconds())), traffic_live.default_max_age_seconds),
            .forecasts = view.predicted_traffic,
        },
    };
}

fn active(comptime m: type, a: Allocator, view: *const View, options: m.Model.Options, control: search.Control) !kernels.Active(m) {
    const profile, const tables = try compile(m, a, view, options, control);
    return .{ .profile = profile, .tables = tables };
}

fn compile(comptime m: type, a: Allocator, view: *const View, options: m.Model.Options, control: search.Control) !struct { *const m.Profile, *const costing.compiled.Compiled } {
    const classes = view.classes orelse return error.MissingClassTable;
    const profile = try a.create(m.Profile);
    profile.* = try m.Model.canonicalize(options);
    const tables = try a.create(costing.compiled.Compiled);
    tables.* = try costing.compiled.compileInto(m.Model, profile.*, classes, try a.alloc(f32, classes.len), control.deadline);
    return .{ profile, tables };
}

/// The costs at every node of a path, in the order of the vehicles. A vehicle
/// that may not take the path has none.
pub fn price(a: Allocator, view: *const View, vehicles: []const Vehicle, path: Path, control: search.Control) ![]const []const model.PathCost {
    if (vehicles.len == 0) return &.{};
    const segments = path.segments;
    if (segments.len == 0) return error.InvalidRoute;
    if (path.starts) |starts| if (starts.len != segments.len) return error.InvalidRoute;
    const count = segments.len + 1;
    const costs = try a.alloc(model.PathCost, count * vehicles.len);
    const steps = try a.alloc(legs.Recost.Step, segments.len);
    defer a.free(steps);
    for (vehicles, 0..) |*vehicle, which| {
        const possible = if (walk(view, vehicle, path, steps, control)) true else |err| switch (err) {
            error.OutOfMemory, error.Cancelled, error.DeadlineExceeded => return err,
            else => false,
        };
        var elapsed: model.Cost = .{};
        for (0..count) |node| {
            if (node % 256 == 0) try control.check();
            const out = &costs[node * vehicles.len + which];
            if (!possible) {
                out.* = .{};
                continue;
            }
            const last = node == segments.len;
            out.* = .{ .elapsed_cost = elapsed, .transition_cost = if (last) .{} else costOf(steps[node].transition) };
            if (!last) elapsed = costOf(steps[node].elapsed);
        }
    }
    const nodes = try a.alloc([]const model.PathCost, count);
    for (nodes, 0..) |*out, node| out.* = costs[node * vehicles.len ..][0..vehicles.len];
    return nodes;
}

fn costOf(cost: costing.compiled.Cost) model.Cost {
    return .{ .seconds = cost.secs, .cost = cost.cost };
}

fn walk(view: *const View, vehicle: *const Vehicle, path: Path, steps: []legs.Recost.Step, control: search.Control) !void {
    switch (vehicle.*) {
        .transit => return error.InvalidRouteAccess,
        .metres => {
            var metres: f32 = 0;
            for (path.segments, steps) |segment, *step| {
                try control.check();
                const length: f32 = @floatFromInt((try view.edge(segment.edge)).geom.len_m);
                metres += length * (segment.end - segment.begin);
                step.* = .{ .length_m = length, .transition = .{}, .elapsed = .{ .cost = metres, .secs = metres } };
            }
        },
        inline else => |kernel| {
            var recost: legs.Recost = .{};
            var timing = path.timing;
            for (path.segments, steps, 0..) |segment, *step, i| {
                if (i % 64 == 0) try control.check();
                const starts = if (path.starts) |starts| i != 0 and starts[i] else false;
                if (starts) {
                    recost.previous = .{};
                    if (timing.start.valid) {
                        const from: graph.format.NodeId = @fromBackingInt((try view.edge(try view.oppEdge(segment.edge))).head);
                        timing.start = try path.timing.at(view, from, recost.elapsed.secs, .forward);
                    }
                }
                step.* = try recost.addForward(view, kernel, segment, i + 1 == path.segments.len, .{
                    .timing = timing,
                    .control = control,
                    .ignore_access = false,
                });
            }
        },
    }
}

/// The part of an answer that a cost belongs to.
pub const Span = union(enum) {
    legs: []const model.TripLeg,
    nodes: struct { *const model.Node, *const model.Node },

    pub fn cost(self: Span, vehicle: usize) !?model.Cost {
        switch (self) {
            .legs => |all| {
                var sum: model.Cost = .{};
                for (all) |*leg| {
                    if (leg.node.len == 0) return error.InvalidRoute;
                    const step = try elapsedAt(&leg.node[leg.node.len - 1], vehicle) orelse return null;
                    sum = .{ .seconds = sum.seconds + step.seconds, .cost = sum.cost + step.cost };
                }
                return sum;
            },
            .nodes => |ends| {
                const begin = try elapsedAt(ends[0], vehicle) orelse return null;
                const end = try elapsedAt(ends[1], vehicle) orelse return null;
                return .{ .seconds = end.seconds - begin.seconds, .cost = end.cost - begin.cost };
            },
        }
    }
};

fn elapsedAt(node: *const model.Node, vehicle: usize) !?model.Cost {
    if (vehicle >= node.recosts.len) return error.InvalidRoute;
    return node.recosts[vehicle].elapsed_cost;
}

test "a vehicle that cannot take one leg cannot take the route" {
    const t = std.testing;
    const near = [_]model.PathCost{ .{ .elapsed_cost = .{ .seconds = 2, .cost = 3 } }, .{ .elapsed_cost = .{ .seconds = 1, .cost = 1 } } };
    const far = [_]model.PathCost{ .{ .elapsed_cost = .{ .seconds = 12, .cost = 23 } }, .{} };
    const nodes = [_]model.Node{ .{ .recosts = &near }, .{ .recosts = &far } };
    const route = [_]model.TripLeg{ .{ .node = nodes[0..1] }, .{ .node = &nodes } };
    try t.expectEqual(model.Cost{ .seconds = 14, .cost = 26 }, (try (Span{ .legs = &route }).cost(0)).?);
    try t.expectEqual(null, try (Span{ .legs = &route }).cost(1));
    try t.expectEqual(model.Cost{ .seconds = 10, .cost = 20 }, (try (Span{ .nodes = .{ &nodes[0], &nodes[1] } }).cost(0)).?);
    try t.expectEqual(null, try (Span{ .nodes = .{ &nodes[0], &nodes[1] } }).cost(1));
    try t.expectError(error.InvalidRoute, (Span{ .legs = &route }).cost(2));
}
