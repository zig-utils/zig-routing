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
    var random = std.Random.DefaultPrng.init(162);
    const rng = random.random();
    const side = 1000;
    for ([_]f64{ if (mode == .pedestrian) 10 else 1000, if (mode == .pedestrian) 10 else 100 }) |km| {
        const from = try near(a, view, &compiled, rng, rng.uintLessThan(u32, @intCast(view.edges.len)), km, side);
        const to = try near(a, view, &compiled, rng, @backingInt(from[0].edges[0].id), km, side);
        const cells = try run(a, gpa, view, topology, &tables, kernel, mode, from, to, threads, "all places");
        // Leave out places that hardly anything is connected to.
        var good_from: std.ArrayList(Place) = .empty;
        var good_to: std.ArrayList(Place) = .empty;
        for (from, 0..) |place, i| {
            var found: usize = 0;
            for (0..side) |j| found += @intFromBool(cells[i * side + j]);
            if (found > side / 2) try good_from.append(a, place);
        }
        for (to, 0..) |place, j| {
            var found: usize = 0;
            for (0..side) |i| found += @intFromBool(cells[i * side + j]);
            if (found > side / 2) try good_to.append(a, place);
        }
        std.debug.print("{d} sources and {d} targets are connected\n", .{ good_from.items.len, good_to.items.len });
        if (good_from.items.len == 0 or good_to.items.len == 0) continue;
        _ = try run(a, gpa, view, topology, &tables, kernel, mode, good_from.items, good_to.items, threads, "connected places");
        {
            // What the first measurement held in memory besides the tables.
            const bounds: accel.guide.Bounds(Kernel) = .{ .view = view, .kernel = kernel, .settings = .{} };
            var weights = try accel.metric.customise(gpa, &view.contraction.?, view.first_edge, view.edges, bounds, threads, .{});
            defer weights.deinit(gpa);
            var small = try accel.metric_file.Stored.compress(gpa, &weights, accel.metric_file.keyOf(kernel, bounds.settings), .none);
            defer small.deinit();
            _ = try run(a, gpa, view, topology, &tables, kernel, mode, from, to, threads, "all places, metric held");
            _ = try run(a, gpa, view, topology, &tables, kernel, mode, from, to, threads, "all places, metric held, again");
        }
    }
}

fn run(a: std.mem.Allocator, gpa: std.mem.Allocator, view: *const View, topology: *const accel.overlay.Topology, tables: *const accel.overlay.Tables, kernel: anytype, mode: routing.api.request.Costing, from: []const Place, to: []const Place, threads: usize, name: []const u8) ![]bool {
    const sources = try a.alloc(routing.api.request.Location, from.len);
    @memset(sources, .{ .lat = 0, .lng = 0 });
    const targets = try a.alloc(routing.api.request.Location, to.len);
    @memset(targets, .{ .lat = 0, .lng = 0 });
    const bounds: accel.guide.Bounds(@TypeOf(kernel)) = .{ .view = view, .kernel = kernel, .settings = .{} };
    const query: matrix.Query = .{
        .sources = sources,
        .targets = targets,
        .from = from,
        .to = to,
        .settings = .{ .search = .{ .costing = mode } },
        .guidance = bounds.settings,
        .prices = .{ .topology = topology, .tables = tables },
        .threads = threads,
    };
    const before = usage();
    const start = io.Timer.start();
    var swept = try matrix.fill(gpa, .{ .cap_bytes = 4 << 30 }, view, kernel, query, .{});
    defer swept.deinit();
    const took = start.read();
    const after = usage();
    const found = try a.alloc(bool, swept.cells.len);
    var count: usize = 0;
    for (swept.cells, found) |cell, *one| {
        one.* = cell.found;
        count += @intFromBool(cell.found);
    }
    std.debug.print("RUN {t} | {s} | {d}x{d} | {d} threads | {d:.0} ms | peak {d} MB | {d} found | {d} major faults | {d} minor faults | {d} MB resident at most\n", .{ mode, name, from.len, to.len, threads, ms(took), swept.budget.peak.load(.monotonic) / 1_000_000, count, after.majflt - before.majflt, after.minflt - before.minflt, @divFloor(after.maxrss, 1000) });
    return found;
}

fn usage() std.c.rusage {
    var out: std.c.rusage = undefined;
    _ = std.c.getrusage(std.c.rusage.SELF, &out);
    return out;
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
