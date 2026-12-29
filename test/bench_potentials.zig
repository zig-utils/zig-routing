//! Experiments E2 and E3. How many labels a guided search settles, and how
//! long it takes, with bounds
//! - of the same prices, with and without the cheapest turn into each edge,
//! - of the default prices, scaled down for other options.
//!
//! bench-potentials <bundle> [routes per row] [threads]
const std = @import("std");
const routing = @import("routing");
const io = routing.infra.io;
const graph = routing.graph;
const accel = routing.accel;
const costing = routing.costing;
const kernels = routing.match.kernel;
const core = routing.search.search;
const endpoints = routing.search.endpoints;
const queue = routing.search.queue;
const Arena = routing.infra.arena.Arena;
const Mode = routing.api.request.Costing;
const Place = routing.snap.candidates.PathLocation;
const PathEdge = routing.snap.candidates.PathEdge;
const View = graph.reader.View;

pub fn main(init: std.process.Init) !void {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.skip();
    const path = args.next() orelse return error.MissingBundle;
    const routes = if (args.next()) |arg| try std.fmt.parseInt(usize, arg, 10) else 200;
    const threads = if (args.next()) |arg| try std.fmt.parseInt(usize, arg, 10) else 4;
    if (args.next() != null) return error.TooManyArguments;
    if (routes == 0 or threads == 0) return error.InvalidArguments;
    const a = init.arena.allocator();
    var bundle = try graph.reader.Bundle.open(path);
    defer bundle.close();
    const view = &bundle.view;
    const setup: Setup = .{ .a = a, .gpa = std.heap.smp_allocator, .view = view, .routes = routes, .threads = threads };
    std.debug.print("| {d} nodes | {d} edges | {d} routes a row | seed {d} |\n\n", .{ view.nodes.len, view.edges.len, routes, seed });
    std.debug.print("| mode | km | bounds | edges | labels p50 | labels p95 | labels per edge p50 | per edge p95 | aim us p50 | ms p50 | ms p95 | other cost |\n|---|---|---|---|---|---|---|---|---|---|---|---|\n", .{});

    var warnings: std.ArrayList(costing.base.Warning) = .empty;
    const walker = try costing.pedestrian.parse(a, .null, &warnings, .none);
    const walkways = try routing.api.json.parse(a, "{\"walkway_factor\":0.6}");
    try setup.measure(costing.pedestrian, kernels.Active(costing.pedestrian), .pedestrian, walker, null, &.{ 1, 5, 10 });
    try setup.measure(costing.pedestrian, kernels.Active(costing.pedestrian), .pedestrian, try costing.pedestrian.parse(a, walkways, &warnings, .none), walker, &.{ 1, 5, 10 });
    try setup.measure(costing.bicycle, kernels.Active(costing.bicycle), .bicycle, try costing.bicycle.parse(a, .null, &warnings, .none), null, &.{ 5, 25, 100 });
    try setup.measure(costing.auto, kernels.Motor(costing.auto), .auto, try costing.auto.parse(a, .auto, .null, &warnings, .none), null, &.{ 10, 100, 500 });
}

const seed = 100;

const Setup = struct {
    a: std.mem.Allocator,
    gpa: std.mem.Allocator,
    view: *const View,
    routes: usize,
    threads: usize,

    /// With `known` its prices make a further bound for `asked`.
    fn measure(self: *const Setup, comptime model: type, comptime Kernel: type, mode: Mode, asked: model.Model.Options, known: ?model.Model.Options, distances: []const f64) !void {
        const a = self.a;
        const kernel = try self.compile(model, Kernel, asked);
        const Bound = struct { name: []const u8, bounds: accel.guide.Bounds(Kernel), stored: accel.metric_file.Stored, share: f64 };
        var list: std.ArrayList(Bound) = .empty;
        defer for (list.items) |*bound| bound.stored.deinit();
        for ([_]bool{ true, false }) |fold| {
            const bounds: accel.guide.Bounds(Kernel) = .{ .view = self.view, .kernel = kernel, .settings = .{ .fold_turns = fold } };
            try list.append(a, .{ .name = if (fold) "with turns" else "without turns", .bounds = bounds, .stored = try self.price(bounds), .share = 1 });
        }
        if (known) |options| {
            const other = try self.compile(model, Kernel, options);
            const settings: accel.guide.Settings = .{};
            const share = accel.guide.boundShare(self.view, kernel, other, .{ settings, settings });
            if (share == 0) return error.NoBound;
            std.debug.print("| | | the default prices count {d:.4} times | | | | | | | | | |\n", .{share});
            try list.append(a, .{ .name = "default, scaled", .bounds = .{ .view = self.view, .kernel = kernel, .settings = settings }, .stored = try self.price(.{ .view = self.view, .kernel = other, .settings = settings }), .share = share });
        }

        var arena = Arena.init(self.gpa, .{ .cap_bytes = 4 << 30 });
        defer arena.deinit();
        var scratch = Arena.init(self.gpa, .{ .cap_bytes = 4 << 30 });
        defer scratch.deinit();
        var searcher = kernel;
        if (@hasField(Kernel, "arena")) searcher.arena = arena.allocator();
        var engine = try core.Search(Kernel, queue.Heap).init(scratch.allocator(), self.view);
        defer engine.deinit();
        const mark = scratch.mark();
        var random = std.Random.DefaultPrng.init(seed);
        for (distances) |km| {
            const pairs = try a.alloc([2]Place, self.routes);
            for (pairs) |*pair| pair.* = try self.apart(kernel.tables, random.random(), km);
            const costs = try a.alloc(?f64, pairs.len);
            for (list.items, 0..) |*bound, which| {
                scratch.rewind(mark);
                var guide: accel.guide.Guide(Kernel) = .init(&scratch, .{ .topology = &self.view.contraction.?, .view = bound.stored.view, .share = bound.share }, bound.bounds);
                var rows: Rows = .{};
                var differ: usize = 0;
                // The first round reads the streets from the disk.
                for (0..2) |round| for (pairs, costs) |pair, *cost| {
                    arena.reset();
                    const from = try endpoints.rank(arena.allocator(), pair[0], mode, .{});
                    const to = try endpoints.rank(arena.allocator(), pair[1], mode, .{});
                    const timer = io.Timer.start();
                    const aimed = try guide.aim(.forward, to.all, .{});
                    const aiming = timer.read();
                    const found = endpoints.routeRanked(&engine, &arena, searcher, from, to, .{ .costing = mode }, aimed, .{}) catch |err| switch (err) {
                        error.NoPath => null,
                        else => return err,
                    };
                    const took = timer.read();
                    if (round == 0) continue;
                    if (which == 0) cost.* = if (found) |route| route.cost else null;
                    const route = found orelse {
                        differ += @intFromBool(cost.* != null);
                        continue;
                    };
                    if (cost.* == null or @abs(cost.*.? - route.cost) > 0.01 + route.cost * 1e-5) differ += 1;
                    const edges: f64 = @floatFromInt(route.segments.len);
                    const labels: f64 = @floatFromInt(route.settled);
                    try rows.edges.append(a, edges);
                    try rows.labels.append(a, labels);
                    try rows.per_edge.append(a, labels / edges);
                    try rows.aim_us.append(a, @as(f64, @floatFromInt(aiming)) / std.time.ns_per_us);
                    try rows.ms.append(a, @as(f64, @floatFromInt(took)) / std.time.ns_per_ms);
                };
                std.debug.print("| {t}{s} | {d} | {s} | {d:.0} | {d:.0} | {d:.0} | {d:.1} | {d:.1} | {d:.0} | {d:.2} | {d:.2} | {d} |\n", .{
                    mode,                    if (known == null) "" else ", walkways", km,                    bound.name,
                    at(rows.edges, 0.5),     at(rows.labels, 0.5),                    at(rows.labels, 0.95), at(rows.per_edge, 0.5),
                    at(rows.per_edge, 0.95), at(rows.aim_us, 0.5),                    at(rows.ms, 0.5),      at(rows.ms, 0.95),
                    differ,
                });
            }
        }
    }

    fn compile(self: *const Setup, comptime model: type, comptime Kernel: type, options: model.Model.Options) !Kernel {
        const profile = try self.a.create(model.Profile);
        profile.* = try model.Model.canonicalize(options);
        const classes = self.view.classes orelse return error.MissingClasses;
        const tables = try self.a.create(costing.compiled.Compiled);
        tables.* = try costing.compiled.compileInto(model.Model, profile.*, classes, try self.a.alloc(f32, classes.len), .none);
        var kernel: Kernel = undefined;
        if (@hasField(Kernel, "arena"))
            kernel = .{ .profile = profile, .tables = tables, .arena = self.a, .control = .{} }
        else
            kernel = .{ .profile = profile, .tables = tables };
        return kernel;
    }

    fn price(self: *const Setup, bounds: anytype) !accel.metric_file.Stored {
        const view = self.view;
        var weights = try accel.metric.customise(self.gpa, &(view.contraction orelse return error.MissingContraction), view.first_edge, view.edges, bounds, self.threads, .{});
        defer weights.deinit(self.gpa);
        return .compress(self.gpa, &weights, accel.metric_file.keyOf(bounds.kernel, bounds.settings), 0, .none);
    }

    /// Two places on connected streets, `km` apart give or take a tenth.
    fn apart(self: *const Setup, tables: *const costing.compiled.Compiled, rng: std.Random, km: f64) ![2]Place {
        for (0..100) |_| {
            const from = try self.near(tables, rng, null, km) orelse continue;
            const to = try self.near(tables, rng, from.edges[0].id, km) orelse continue;
            return .{ from, to };
        }
        return error.NoStreetsNear;
    }

    fn near(self: *const Setup, tables: *const costing.compiled.Compiled, rng: std.Random, other: ?graph.format.EdgeId, km: f64) !?Place {
        const view = self.view;
        const coordinates = view.coordinates orelse return error.MissingCoordinates;
        const id = for (0..5_000_000) |_| {
            const id = rng.uintLessThan(u32, @intCast(view.edges.len));
            const edge = view.edges[id];
            // Dead ends in a car park are no places to compare speed with.
            if (!std.math.isFinite(tables.class_factor[edge.cls.class_id]) or edge.geom.len_m < 20) continue;
            const from = other orelse break id;
            const start = view.edges[@backingInt(from)].head;
            if (view.components) |of| if (of[edge.head] != of[start]) continue;
            const metres = coordinates[edge.head].toOsmPoint().distance(coordinates[start].toOsmPoint());
            if (@abs(metres - km * 1000) <= km * 100) break id;
        } else return null;
        const share = rng.float(f32);
        const there = try snapped(view, @fromBackingInt(id), share);
        const back = try snapped(view, try view.oppEdge(@fromBackingInt(id)), 1 - share);
        const both = std.math.isFinite(tables.class_factor[view.edges[@backingInt(back.id)].cls.class_id]);
        return .{ .edges = try self.a.dupe(PathEdge, if (both) &.{ there, back } else &.{there}), .filtered_edges = &.{}, .rank_candidates = true };
    }
};

const Rows = struct {
    edges: std.ArrayList(f64) = .empty,
    labels: std.ArrayList(f64) = .empty,
    per_edge: std.ArrayList(f64) = .empty,
    aim_us: std.ArrayList(f64) = .empty,
    ms: std.ArrayList(f64) = .empty,
};

fn at(values: std.ArrayList(f64), share: f64) f64 {
    if (values.items.len == 0) return std.math.nan(f64);
    std.mem.sortUnstable(f64, values.items, {}, std.sort.asc(f64));
    return values.items[@intFromFloat(share * @as(f64, @floatFromInt(values.items.len - 1)))];
}

fn snapped(view: *const View, id: graph.format.EdgeId, share: f32) !PathEdge {
    return .{ .id = id, .percent_along = share, .projected = view.coordinates.?[view.edges[@backingInt(id)].head].toOsmPoint(), .distance = 0, .heading = 0 };
}
