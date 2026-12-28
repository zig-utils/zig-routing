//! Price the tables between cells for a graph bundle, then compare matrices
//! from them with a guided search per pair.
//!
//! bench-matrix <bundle> [threads] [cell sizes, such as 128,1024,8192]
const std = @import("std");
const routing = @import("routing");
const io = routing.infra.io;
const graph = routing.graph;
const accel = routing.accel;
const costing = routing.costing;
const kernels = routing.match.kernel;
const matrix = routing.search.matrix;
const Place = routing.snap.candidates.PathLocation;
const PathEdge = routing.snap.candidates.PathEdge;
const View = graph.reader.View;

const Shape = struct { side: usize, km: f64, rounds: usize, compare: bool = true };
const sample = 10;
const shapes = [_]Shape{
    .{ .side = 25, .km = 5, .rounds = 6 },
    .{ .side = 50, .km = 10, .rounds = 4 },
    .{ .side = 100, .km = 50, .rounds = 2 },
    .{ .side = 200, .km = 100, .rounds = 1 },
    .{ .side = 1000, .km = 1000, .rounds = 1, .compare = false },
};

pub fn main(init: std.process.Init) !void {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.skip();
    const path = args.next() orelse return error.MissingBundle;
    const threads = if (args.next()) |arg| try std.fmt.parseInt(usize, arg, 10) else 4;
    const a = init.arena.allocator();
    var options: accel.cells.Options = .{};
    if (args.next()) |arg| {
        var sizes: std.ArrayList(u32) = .empty;
        var parts = std.mem.splitScalar(u8, arg, ',');
        while (parts.next()) |part| try sizes.append(a, try std.fmt.parseInt(u32, part, 10));
        options.sizes = sizes.items;
    }
    if (args.next() != null) return error.TooManyArguments;
    const gpa = std.heap.smp_allocator;
    var bundle = try graph.reader.Bundle.open(path);
    defer bundle.close();
    const view = &bundle.view;
    const contraction = &(view.contraction orelse return error.MissingContraction);

    const start = io.Timer.start();
    const topology = try accel.overlay.build(a, gpa, view, contraction, options, .{});
    std.debug.print("| {d} nodes | {d} edges | {d} ports | {d} entries | cells built in {d} ms |\n", .{ view.nodes.len, view.edges.len, topology.ports.len, topology.entries(), start.read() / std.time.ns_per_ms });
    for (topology.borders, 0..) |border, level| {
        const count = topology.partition.count(level);
        std.debug.print("| level {d} | {d} cells | {d:.1} ports in each | {d} MB |\n", .{ level, count, @as(f64, @floatFromInt(border.in.len)) / @as(f64, @floatFromInt(count)), border.first_entry[count] * 12 / 1_000_000 });
    }
    var warnings: std.ArrayList(costing.base.Warning) = .empty;
    try measure(costing.auto, kernels.Motor(costing.auto), a, gpa, view, &topology, try costing.auto.parse(a, .auto, .null, &warnings, .none), .auto, threads);
    try measure(costing.pedestrian, kernels.Active(costing.pedestrian), a, gpa, view, &topology, try costing.pedestrian.parse(a, .null, &warnings, .none), .pedestrian, threads);
}

fn measure(comptime model: type, comptime Kernel: type, a: std.mem.Allocator, gpa: std.mem.Allocator, view: *const View, topology: *const accel.overlay.Topology, options: model.Model.Options, mode: routing.api.request.Costing, threads: usize) !void {
    const profile = try model.Model.canonicalize(options);
    const classes = view.classes orelse return error.MissingClasses;
    const compiled = try costing.compiled.compileInto(model.Model, profile, classes, try a.alloc(f32, classes.len), .none);
    var kernel: Kernel = undefined;
    if (@hasField(Kernel, "arena"))
        kernel = .{ .profile = &profile, .tables = &compiled, .arena = a, .control = .{} }
    else
        kernel = .{ .profile = &profile, .tables = &compiled };

    const priced = io.Timer.start();
    var tables = try accel.overlay.customise(gpa, topology, view, kernel, threads, .{});
    defer tables.deinit(gpa);
    std.debug.print("| {t} | tables priced in {d} ms on {d} threads |\n", .{ mode, priced.read() / std.time.ns_per_ms, threads });
    const bounds: accel.guide.Bounds(Kernel) = .{ .view = view, .kernel = kernel, .settings = .{} };
    var weights = try accel.metric.customise(gpa, &view.contraction.?, view.first_edge, view.edges, bounds, threads, .{});
    defer weights.deinit(gpa);
    var small = try accel.metric_file.Stored.compress(gpa, &weights, accel.metric_file.keyOf(kernel, bounds.settings), .none);
    defer small.deinit();

    var random = std.Random.DefaultPrng.init(162);
    const rng = random.random();
    std.debug.print("| {t} | cells | search ms | tables ms | peak MB | found | differ |\n", .{mode});
    for (shapes) |shape| for (0..shape.rounds) |_| {
        // Nobody walks across a country.
        const km = if (mode == .pedestrian) @min(shape.km, 10) else shape.km;
        const from = try near(a, view, &compiled, rng, rng.uintLessThan(u32, @intCast(view.edges.len)), km, shape.side);
        const to = try near(a, view, &compiled, rng, @backingInt(from[0].edges[0].id), km, shape.side);
        const locations = try a.alloc(routing.api.request.Location, shape.side);
        @memset(locations, .{ .lat = 0, .lng = 0 });
        var query: matrix.Query = .{
            .sources = locations,
            .targets = locations,
            .from = from,
            .to = to,
            .settings = .{ .search = .{ .costing = mode } },
            .guidance = bounds.settings,
            .metric = .{ .topology = &view.contraction.?, .view = small.view },
            .prices = .{ .topology = topology, .tables = &tables },
            .share = .{ .most = threads },
        };
        const limits: routing.infra.arena.ArenaOptions = .{ .cap_bytes = 4 << 30 };
        const swept_in = io.Timer.start();
        var swept = try matrix.fill(gpa, limits, view, kernel, query, .{});
        defer swept.deinit();
        const swept_ns = swept_in.read();
        var found: usize = 0;
        for (swept.cells) |cell| found += @intFromBool(cell.found);
        const side = shape.side;
        query.prices = null;
        // A few rows tell enough of a large one.
        if (!shape.compare) {
            query.sources = locations[0..sample];
            query.from = from[0..sample];
        }
        const plain_in = io.Timer.start();
        var plain = try matrix.fill(gpa, limits, view, kernel, query, .{});
        defer plain.deinit();
        const plain_ns = plain_in.read();
        var differ: usize = 0;
        for (plain.cells, swept.cells[0..plain.cells.len], 0..) |one, other, i| {
            if (one.found == other.found and (!one.found or @abs(one.cost - other.cost) <= 0.05 + one.cost * 2e-5)) continue;
            differ += 1;
            if (differ <= 3) std.debug.print("pair {d}: {any}\n{any}\n", .{ i, one, other });
        }
        std.debug.print("| {t} | {d}x{d} | {d:.1} | {d:.1} | {d} | {d} | {d} |\n", .{ mode, side, side, ms(plain_ns), ms(swept_ns), swept.budget.peak.load(.monotonic) / 1_000_000, found, differ });
    };
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

/// Places on streets of the costing around an edge, both directions of each.
fn near(a: std.mem.Allocator, view: *const View, compiled: *const costing.compiled.Compiled, rng: std.Random, centre: u32, km: f64, count: usize) ![]Place {
    const coordinates = view.coordinates orelse return error.MissingCoordinates;
    const middle = coordinates[view.edges[centre].head].toOsmPoint();
    const places = try a.alloc(Place, count);
    for (places) |*place| {
        const id = for (0..50_000_000) |_| {
            const id = rng.uintLessThan(u32, @intCast(view.edges.len));
            const edge = view.edges[id];
            const factor = compiled.class_factor[edge.cls.class_id];
            // Dead ends in a car park are no places to compare speed with.
            if (!std.math.isFinite(factor) or edge.geom.len_m < 20) continue;
            if (view.components) |of| if (of[edge.head] != of[view.edges[centre].head]) continue;
            if (coordinates[edge.head].toOsmPoint().distance(middle) <= km * 1000) break id;
        } else return error.NoStreetsNear;
        const share = rng.float(f32);
        const there = try snapped(view, @fromBackingInt(id), share);
        const back = try snapped(view, try view.oppEdge(@fromBackingInt(id)), 1 - share);
        const both = std.math.isFinite(compiled.class_factor[view.edges[@backingInt(back.id)].cls.class_id]);
        place.* = .{ .edges = try a.dupe(PathEdge, if (both) &.{ there, back } else &.{there}), .filtered_edges = &.{}, .rank_candidates = true };
    }
    return places;
}

fn snapped(view: *const View, id: graph.format.EdgeId, share: f32) !PathEdge {
    return .{ .id = id, .percent_along = share, .projected = view.coordinates.?[view.edges[@backingInt(id)].head].toOsmPoint(), .distance = 0, .heading = 0 };
}
