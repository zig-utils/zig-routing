//! Experiments E2, E3 and E7. How many labels a guided search settles, and how
//! long it takes, with bounds
//! - of the same prices, with and without the cheapest turn into each edge,
//! - of the default prices, scaled down for other options,
//! - that allow for a time of day or for live traffic, where 30% of the streets
//!   have half their speed.
//! `repeated` measures instead what it saves to keep the guides.
//!
//! bench-potentials <bundle> [routes per row] [threads] [pedestrian|bicycle|auto|traffic|jams|repeated]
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
const live = routing.traffic.live;
const Arena = routing.infra.arena.Arena;
const Mode = routing.api.request.Costing;
const Place = routing.snap.candidates.PathLocation;
const PathEdge = routing.snap.candidates.PathEdge;
const View = graph.reader.View;

const Part = enum { pedestrian, bicycle, auto, traffic, jams, repeated };

/// A search that takes this long is on its way through the whole country.
const longest_ms = 5000;

pub fn main(init: std.process.Init) !void {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.skip();
    const path = args.next() orelse return error.MissingBundle;
    const routes = if (args.next()) |arg| try std.fmt.parseInt(usize, arg, 10) else 200;
    const threads = if (args.next()) |arg| try std.fmt.parseInt(usize, arg, 10) else 4;
    const only = if (args.next()) |arg| std.meta.stringToEnum(Part, arg) orelse return error.UnknownPart else null;
    if (args.next() != null) return error.TooManyArguments;
    if (routes == 0 or threads == 0) return error.InvalidArguments;
    const a = init.arena.allocator();
    var bundle = try graph.reader.Bundle.open(path);
    defer bundle.close();
    const view = &bundle.view;
    const setup: Setup = .{ .a = a, .gpa = std.heap.smp_allocator, .view = view, .routes = routes, .threads = threads };
    std.debug.print("| {d} nodes | {d} edges | {d} routes a row | seed {d} |\n\n", .{ view.nodes.len, view.edges.len, routes, seed });
    std.debug.print("| mode | km | bounds | edges | labels p50 | labels p95 | labels per edge p50 | per edge p95 | aim us p50 | ms p50 | ms p95 | other cost | no route |\n|---|---|---|---|---|---|---|---|---|---|---|---|---|\n", .{});

    var warnings: std.ArrayList(costing.base.Warning) = .empty;
    for (std.enums.values(Part)) |part| {
        if (only) |wanted| if (part != wanted) continue;
        switch (part) {
            .pedestrian => {
                const walker = try costing.pedestrian.parse(a, .null, &warnings, .none);
                const walkways = try routing.api.json.parse(a, "{\"walkway_factor\":0.6}");
                try setup.measure(costing.pedestrian, kernels.Active(costing.pedestrian), .pedestrian, walker, null, &.{ 1, 5, 10 });
                try setup.measure(costing.pedestrian, kernels.Active(costing.pedestrian), .pedestrian, try costing.pedestrian.parse(a, walkways, &warnings, .none), walker, &.{ 1, 5, 10 });
            },
            .bicycle => try setup.measure(costing.bicycle, kernels.Active(costing.bicycle), .bicycle, try costing.bicycle.parse(a, .null, &warnings, .none), null, &.{ 5, 25, 100 }),
            .auto => try setup.measure(costing.auto, kernels.Motor(costing.auto), .auto, try costing.auto.parse(a, .auto, .null, &warnings, .none), null, &.{ 10, 100, 500 }),
            .traffic, .jams => try setup.congested(try costing.auto.parse(a, .auto, .null, &warnings, .none), &.{ 10, 100, 350 }, part == .jams),
            .repeated => {
                std.debug.print("\n| mode | km | % to 20 places | % guided by others | p50 new (ms) | p50 kept | p95 new | p95 kept | MB |\n|---|---|---|---|---|---|---|---|---|\n", .{});
                try setup.repeated(costing.pedestrian, kernels.Active(costing.pedestrian), .pedestrian, try costing.pedestrian.parse(a, .null, &warnings, .none), &.{ 1, 5 });
                try setup.repeated(costing.auto, kernels.Motor(costing.auto), .auto, try costing.auto.parse(a, .auto, .null, &warnings, .none), &.{ 10, 100 });
            },
        }
    }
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
            std.debug.print("| | | the default prices count {d:.4} times | | | | | | | | | | |\n", .{share});
            try list.append(a, .{ .name = "default, scaled", .bounds = .{ .view = self.view, .kernel = kernel, .settings = settings }, .stored = try self.price(accel.guide.Bounds(Kernel){ .view = self.view, .kernel = other, .settings = settings }), .share = share });
        }

        var runner: Runner(Kernel) = undefined;
        try runner.init(self);
        defer runner.deinit();
        var random = std.Random.DefaultPrng.init(seed);
        for (distances) |km| {
            const pairs = try a.alloc([2]Place, self.routes);
            for (pairs) |*pair| pair.* = try self.apart(kernel.tables, random.random(), km);
            const costs = try a.alloc(?f64, pairs.len);
            @memset(costs, 0);
            for (list.items, 0..) |*bound, which| {
                try runner.row(.{
                    .mode = mode,
                    .label = if (known == null) "" else ", walkways",
                    .km = km,
                    .name = bound.name,
                    .weights = .{ .topology = &self.view.contraction.?, .view = bound.stored.view, .share = bound.share },
                    .bounds = bound.bounds,
                    .pairs = pairs,
                    .costs = costs,
                    .first = which == 0,
                });
            }
        }
    }

    /// What it saves to keep the guides of places that are asked for again.
    fn repeated(self: *const Setup, comptime model: type, comptime Kernel: type, mode: Mode, options: model.Model.Options, distances: []const f64) !void {
        const kernel = try self.compile(model, Kernel, options);
        const bounds: accel.guide.Bounds(Kernel) = .{ .view = self.view, .kernel = kernel };
        var stored = try self.price(bounds);
        defer stored.deinit();
        var runner: Runner(Kernel) = undefined;
        try runner.init(self);
        defer runner.deinit();
        var random = std.Random.DefaultPrng.init(seed);
        for (distances) |km| try runner.repeated(mode, km, .{ .topology = &self.view.contraction.?, .view = stored.view }, bounds, random.random());
    }

    /// Cars with no time, at a time of day, and now with live speeds.
    fn congested(self: *const Setup, options: costing.auto.Model.Options, distances: []const f64, jams: bool) !void {
        const a = self.a;
        const Kernel = kernels.Motor(costing.auto);
        const view = self.view;
        const plain = try self.compile(costing.auto, Kernel, options);
        const parent = try io.Directory.open(".");
        defer parent.close();
        const temp = try parent.temporaryChild();
        defer {
            temp.dir.deleteFile(live.filename) catch {};
            temp.dir.close();
            parent.deleteDir(&temp.name) catch {};
        }
        const streets = try view.liveTrafficGraph();
        var writer = try live.Writer.create(temp.dir, streets, .none);
        defer writer.close();
        const now: u64 = @intCast(io.wallSeconds());
        const slowed = try if (jams) slowPlaces(&writer, view, now) else slowDown(&writer, view, now);
        var jammed = plain;
        jammed.traffic.observations = .init(writer.view, now, std.math.maxInt(u32));
        std.debug.print("| | | {d} of {d} streets slowed down | | | | | | | | | | |\n", .{ slowed, view.edges.len });

        const fastest = try self.gpa.alloc(u8, view.edges.len);
        defer self.gpa.free(fastest);
        for (view.edges, fastest, 0..) |edge, *kph, i| kph.* = graph.speed.fastestNow(edge, jammed.traffic.observations.live(@fromBackingInt(@as(u32, @intCast(i)))));
        const Until = struct {
            fn speeds(known: []const u8, seconds: u32) graph.speed.Ceiling {
                return .{ .until = .{ .now = known, .epoch = 1, .seconds = seconds } };
            }
        };
        const seconds = [_]u32{ 300, 600, 1200, 2400 };
        var stored: [seconds.len]accel.metric_file.Stored = undefined;
        var windows: [seconds.len]accel.fading.Window = undefined;
        const timer = io.Timer.start();
        for (&stored, &windows, seconds) |*kept, *window, until| {
            kept.* = try self.price(accel.guide.Bounds(Kernel){ .view = view, .kernel = jammed, .settings = .{ .speeds = Until.speeds(fastest, until) } });
            window.* = .{ .weights = kept.view, .seconds = until };
        }
        defer for (&stored) |*kept| kept.deinit();
        std.debug.print("| | | {d} windows in {d} ms | | | | | | | | | | |\n", .{ seconds.len, timer.read() / std.time.ns_per_ms });

        const Case = struct { name: []const u8, kernel: Kernel, speeds: graph.speed.Ceiling, time: routing.api.request.DateTimeType, stored: accel.metric_file.Stored };
        var cases = [_]Case{
            .{ .name = "no time", .kernel = plain, .speeds = .untimed, .time = .no_time, .stored = undefined },
            .{ .name = "at 8:00", .kernel = plain, .speeds = .timed, .time = .depart_at, .stored = undefined },
            .{ .name = "now, with windows", .kernel = jammed, .speeds = Until.speeds(fastest, graph.speed.live_seconds), .time = .current, .stored = undefined },
            .{ .name = "now, known speeds", .kernel = jammed, .speeds = Until.speeds(fastest, graph.speed.live_seconds), .time = .current, .stored = undefined },
            .{ .name = "now, any speeds", .kernel = jammed, .speeds = .traffic, .time = .current, .stored = undefined },
        };
        for (&cases) |*case| case.stored = try self.price(accel.guide.Bounds(Kernel){ .view = view, .kernel = case.kernel, .settings = .{ .speeds = case.speeds } });
        defer for (&cases) |*case| case.stored.deinit();
        var runner: Runner(Kernel) = undefined;
        try runner.init(self);
        defer runner.deinit();
        var random = std.Random.DefaultPrng.init(seed);
        for (distances) |km| {
            const pairs = try a.alloc([2]Place, self.routes);
            for (pairs) |*pair| pair.* = try self.apart(plain.tables, random.random(), km);
            const costs = try a.alloc(?f64, pairs.len);
            for (&cases, 0..) |*case, i| {
                // The last three have to agree.
                if (i < 3) @memset(costs, 0);
                try runner.row(.{
                    .mode = .auto,
                    .label = ", traffic",
                    .km = km,
                    .name = case.name,
                    .weights = .{ .topology = &view.contraction.?, .view = case.stored.view },
                    .bounds = .{ .view = view, .kernel = case.kernel, .settings = .{ .speeds = case.speeds } },
                    .pairs = pairs,
                    .costs = costs,
                    .first = i < 3,
                    .windows = if (i == 2) &windows else null,
                    .time = case.time,
                    .now = @intCast(now),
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

/// Half the speed for three streets in ten that cars may use.
fn slowDown(writer: *live.Writer, view: *const View, now: u64) !usize {
    var random = std.Random.DefaultPrng.init(seed);
    var batch = try writer.begin(now);
    var count: usize = 0;
    for (view.edges, 0..) |edge, i| {
        const id: graph.format.EdgeId = @fromBackingInt(@as(u32, @intCast(i)));
        if (writer.view.slot(id) == null or edge.speed[0] == 0 or random.random().uintLessThan(u8, 10) >= 3) continue;
        // Speeds are stored in steps of 2 km/h.
        const encoded: u7 = @intCast(std.math.clamp(edge.speed[0] / 4, 1, 125));
        _ = try batch.put(id, .{ .overall = encoded, .speed1 = encoded, .breakpoint1 = 255 });
        count += 1;
    }
    _ = batch.finish();
    return count;
}

/// A third of the speed for the larger streets around 300 places, as in the
/// cities at the end of a working day.
fn slowPlaces(writer: *live.Writer, view: *const View, now: u64) !usize {
    const coordinates = view.coordinates orelse return error.MissingCoordinates;
    const classes = view.classes orelse return error.MissingClasses;
    var random = std.Random.DefaultPrng.init(seed);
    var cells: std.AutoHashMapUnmanaged([2]i32, void) = .empty;
    defer cells.deinit(std.heap.smp_allocator);
    const cellOf = struct {
        // About 7 by 5 km.
        fn cellOf(at_node: graph.format.Coordinate) [2]i32 {
            const place = at_node.toPoint();
            return .{ @intFromFloat(@floor(place.lng * 10)), @intFromFloat(@floor(place.lat * 20)) };
        }
    }.cellOf;
    for (0..300) |_| {
        const middle = cellOf(coordinates[random.random().uintLessThan(usize, coordinates.len)]);
        for ([_]i32{ -1, 0, 1 }) |x| for ([_]i32{ -1, 0, 1 }) |y| try cells.put(std.heap.smp_allocator, .{ middle[0] + x, middle[1] + y }, {});
    }
    var batch = try writer.begin(now);
    var count: usize = 0;
    for (view.edges, 0..) |edge, i| {
        const id: graph.format.EdgeId = @fromBackingInt(@as(u32, @intCast(i)));
        if (writer.view.slot(id) == null or edge.speed[0] == 0) continue;
        if (classes[edge.cls.class_id].category.road_class > @backingInt(graph.constants.RoadClass.tertiary)) continue;
        if (!cells.contains(cellOf(coordinates[edge.head]))) continue;
        const encoded: u7 = @intCast(std.math.clamp(edge.speed[0] / 6, 1, 125));
        _ = try batch.put(id, .{ .overall = encoded, .speed1 = encoded, .breakpoint1 = 255 });
        count += 1;
    }
    _ = batch.finish();
    return count;
}

/// Searches one row after another with the same memory.
fn Runner(comptime Kernel: type) type {
    return struct {
        const Self = @This();
        const Engine = core.Search(Kernel, queue.Heap);

        setup: *const Setup,
        arena: Arena,
        scratch: Arena,
        engine: Engine,

        const Row = struct {
            mode: Mode,
            label: []const u8,
            km: f64,
            name: []const u8,
            weights: accel.guide.Weights,
            bounds: accel.guide.Bounds(Kernel),
            pairs: []const [2]Place,
            /// Written by the first of the rows that have to agree.
            costs: []?f64,
            first: bool,
            time: routing.api.request.DateTimeType = .no_time,
            now: i64 = 0,
            windows: ?[]const accel.fading.Window = null,
        };

        fn init(self: *Self, setup: *const Setup) !void {
            const limits: routing.infra.arena.ArenaOptions = .{ .cap_bytes = 4 << 30 };
            self.setup = setup;
            self.arena = .init(setup.gpa, limits);
            self.scratch = .init(setup.gpa, limits);
            self.engine = try .init(setup.gpa, setup.view);
        }

        fn deinit(self: *Self) void {
            self.engine.deinit();
            self.scratch.deinit();
            self.arena.deinit();
        }

        /// Routes of which some share go to one of a few popular places, with
        /// guides that are kept and without.
        fn repeated(self: *Self, mode: Mode, km: f64, weights: accel.guide.Weights, bounds: accel.guide.Bounds(Kernel), rng: std.Random) !void {
            const popular_count = 20;
            const a = self.setup.a;
            var kernel = bounds.kernel;
            if (@hasField(Kernel, "arena")) kernel.arena = self.arena.allocator();
            var popular: [popular_count]Place = undefined;
            for (&popular) |*goal| goal.* = (try self.setup.apart(kernel.tables, rng, km))[1];
            const pairs = try a.alloc([2]Place, self.setup.routes);
            const costs = try a.alloc(?f64, pairs.len);
            for ([_]usize{ 0, 5, 10, 20, 50, 100 }) |percent| {
                for (pairs) |*pair| {
                    pair.* = try self.setup.apart(kernel.tables, rng, km);
                    if (rng.uintLessThan(usize, 100) >= percent) continue;
                    const goal = popular[rng.uintLessThan(usize, popular.len)];
                    pair.* = .{ try self.setup.near(kernel.tables, rng, goal.edges[0].id, km) orelse continue, goal };
                }
                var times: [2]std.ArrayList(f64) = .{ .empty, .empty };
                const cache = try self.setup.gpa.create(accel.kept.Cache);
                defer self.setup.gpa.destroy(cache);
                cache.* = .init(self.setup.gpa, 256 << 20, .{ .cap_bytes = 4 << 30 });
                defer cache.deinit();
                // The first round reads the streets from the disk.
                for (0..3) |round| {
                    self.scratch.reset();
                    var guide: accel.guide.Guide(Kernel) = .init(&self.scratch, weights, bounds);
                    defer guide.deinit();
                    if (round == 2) guide.source = .{ .cache = cache, .options = @splat(@splat(0)) };
                    for (pairs, costs) |pair, *cost| {
                        self.arena.reset();
                        const from = try endpoints.rank(self.arena.allocator(), pair[0], mode, .{});
                        const to = try endpoints.rank(self.arena.allocator(), pair[1], mode, .{});
                        const clock = try routing.search.multi.startTiming(self.setup.view, pair[0].edges[0].id, .no_time, null, 0, .{});
                        const timer = io.Timer.start();
                        const aimed = try guide.aim(.forward, to.all, .{});
                        const found = endpoints.routeRanked(&self.engine, &self.arena, kernel, from, to, .{ .costing = mode, .timing = clock }, aimed, .{}) catch |err|
                            if (err == error.NoPath) null else return err;
                        const took = timer.read();
                        const price: ?f64 = if (found) |route| route.cost else null;
                        if (round == 0) cost.* = price else if (!std.meta.eql(cost.*, price)) return error.AnswersDiffer;
                        if (round != 0) try times[round - 1].append(a, @as(f64, @floatFromInt(took)) / std.time.ns_per_ms);
                    }
                }
                const hits: f64 = @floatFromInt(cache.counters.hits.load(.monotonic));
                std.debug.print("| {t} | {d} | {d} | {d:.1} | {d:.2} | {d:.2} | {d:.2} | {d:.2} | {d:.1} |\n", .{
                    mode,                                              km,
                    percent,                                           100 * hits / @as(f64, @floatFromInt(pairs.len)),
                    at(times[0], 0.5),                                 at(times[1], 0.5),
                    at(times[0], 0.95),                                at(times[1], 0.95),
                    @as(f64, @floatFromInt(cache.used())) / (1 << 20),
                });
            }
        }

        fn row(self: *Self, given: Row) !void {
            const a = self.setup.a;
            const view = self.setup.view;
            self.scratch.reset();
            var kernel = given.bounds.kernel;
            if (@hasField(Kernel, "arena")) kernel.arena = self.arena.allocator();
            var guide: accel.guide.Guide(Kernel) = .init(&self.scratch, given.weights, given.bounds);
            const tables = kernel.tables;
            var least_factor = std.math.inf(f64);
            for (tables.class_factor) |factor| least_factor = @min(least_factor, factor);
            const second_cost = @min(1, least_factor * tables.floors.edge_factor);
            var rows: Rows = .{};
            var differ: usize = 0;
            var unanswered: usize = 0;
            // The first round reads the streets from the disk.
            for (0..2) |round| for (given.pairs, given.costs) |pair, *cost| {
                if (cost.* == null and (round == 1 or !given.first)) {
                    unanswered += round;
                    continue;
                }
                self.arena.reset();
                const from = try endpoints.rank(self.arena.allocator(), pair[0], given.mode, .{});
                const to = try endpoints.rank(self.arena.allocator(), pair[1], given.mode, .{});
                const clock = try routing.search.multi.startTiming(view, pair[0].edges[0].id, given.time, if (given.time == .depart_at) "2026-12-29T08:00" else null, given.now, .{});
                const timer = io.Timer.start();
                var known: ?endpoints.Path = null;
                if (given.windows) |list| {
                    // The speeds of the first minutes lead to a good route.
                    guide.windows = null;
                    guide.guess = true;
                    guide.metric.?.view = list[0].weights;
                    const first = try guide.aim(.forward, to.all, .{});
                    known = endpoints.routeRanked(&self.engine, &self.arena, kernel, from, to, .{ .costing = given.mode, .timing = clock }, first, .{ .deadline = .fromNowMs(longest_ms) }) catch |err| switch (err) {
                        error.NoPath, error.Cancelled, error.DeadlineExceeded => null,
                        else => return err,
                    };
                    guide.guess = false;
                    guide.metric.?.view = given.weights.view;
                    const windows: accel.fading.Windows = .{ .list = list, .second_cost = second_cost, .limit = if (known) |route| @as(f64, route.cost) * (1 + 0x1p-16) + 0.01 else std.math.inf(f64) };
                    guide.windows = windows;
                    guide.bounds.settings.speeds.until.seconds = @intFromFloat(@ceil(@min(graph.speed.live_seconds, windows.end())));
                }
                const aimed = try guide.aim(.forward, to.all, .{});
                const aiming = timer.read();
                var cut_off = false;
                const found = endpoints.routeRanked(&self.engine, &self.arena, kernel, from, to, .{ .costing = given.mode, .timing = clock }, aimed, .{ .deadline = .fromNowMs(longest_ms) }) catch |err| switch (err) {
                    // At 8:00 a destination may be closed. Within the limit
                    // there may be no other route.
                    error.NoPath => known,
                    error.Cancelled, error.DeadlineExceeded => blk: {
                        cut_off = true;
                        break :blk null;
                    },
                    else => return err,
                };
                const took = timer.read();
                if (given.first) cost.* = if (found) |route| route.cost else null;
                // Slow answers that nobody waited for belong to the times.
                if (cut_off and (given.first or round == 1)) try rows.ms.append(a, longest_ms);
                if (round == 0) continue;
                const route = found orelse {
                    unanswered += 1;
                    differ += @intFromBool(!cut_off);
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
            std.debug.print("| {t}{s} | {d} | {s} | {d:.0} | {d:.0} | {d:.0} | {d:.1} | {d:.1} | {d:.0} | {d:.2} | {d:.2} | {d} | {d} |\n", .{
                given.mode,              given.label,
                given.km,                given.name,
                at(rows.edges, 0.5),     at(rows.labels, 0.5),
                at(rows.labels, 0.95),   at(rows.per_edge, 0.5),
                at(rows.per_edge, 0.95), at(rows.aim_us, 0.5),
                at(rows.ms, 0.5),        at(rows.ms, 0.95),
                differ,                  unanswered,
            });
        }
    };
}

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
