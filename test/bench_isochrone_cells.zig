//! Time isochrones from the tables between cells against the search over all
//! streets, and count the grid cells that come out differently.
//!
//! bench-isochrone-cells <bundle>
const std = @import("std");
const routing = @import("routing");
const io = routing.infra.io;
const memory = routing.infra.arena;
const graph = routing.graph;
const costing = routing.costing;
const kernels = routing.match.kernel;
const iso = routing.search.isochrone;
const spread = routing.search.spread;
const overlay = routing.accel.overlay;
const View = graph.reader.View;
const Candidate = routing.search.endpoints.Candidate;

const places = 5;
const rounds = 5;
const threads = [_]usize{ 1, 2, 4 };

pub fn main(init: std.process.Init) !void {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.skip();
    const path = args.next() orelse return error.MissingBundle;
    if (args.next() != null) return error.TooManyArguments;
    const a = init.arena.allocator();
    const gpa = std.heap.smp_allocator;
    var bundle = try graph.reader.Bundle.open(path);
    defer bundle.close();
    const view = &bundle.view;
    const topology = try overlay.build(a, gpa, view, &(view.contraction orelse return error.MissingContraction), .{}, .{});
    std.debug.print("| {d} nodes | {d} edges |\n", .{ view.nodes.len, view.edges.len });
    var warnings: std.ArrayList(costing.base.Warning) = .empty;
    try measure(costing.auto, kernels.Motor(costing.auto), a, gpa, view, &topology, try costing.auto.parse(a, .auto, .null, &warnings, .none), .motor, &.{ 10, 30, 60 });
    try measure(costing.pedestrian, kernels.Active(costing.pedestrian), a, gpa, view, &topology, try costing.pedestrian.parse(a, .null, &warnings, .none), .pedestrian, &.{ 15, 60 });
}

fn measure(comptime model: type, comptime Kernel: type, a: std.mem.Allocator, gpa: std.mem.Allocator, view: *const View, topology: *const overlay.Topology, options: model.Model.Options, mode: @FieldType(iso.Request, "mode"), minutes: []const f32) !void {
    const profile = try model.Model.canonicalize(options);
    const classes = view.classes orelse return error.MissingClasses;
    const compiled = try costing.compiled.compileInto(model.Model, profile, classes, try a.alloc(f32, classes.len), .none);
    var kernel: Kernel = undefined;
    if (@hasField(Kernel, "arena"))
        kernel = .{ .profile = &profile, .tables = &compiled, .arena = a, .control = .{} }
    else
        kernel = .{ .profile = &profile, .tables = &compiled };
    var tables = try overlay.customise(gpa, topology, view, kernel, 4, .{});
    defer tables.deinit(gpa);
    var engine = try iso.Isochrone(Kernel).init(gpa, view);
    defer engine.deinit();
    var arena: memory.Arena = .init(gpa, .{ .cap_bytes = 4 << 30 });
    defer arena.deinit();
    var random = std.Random.DefaultPrng.init(262);
    const rng = random.random();
    std.debug.print("| costing | minutes | all streets | cells, 1 thread | 2 threads | 4 threads | grid cells reached | over 1 s apart | largest gap |\n", .{});
    for (0..places) |_| {
        const seeds = try somewhere(a, view, &compiled, rng);
        const at = view.coordinates.?[view.edges[@backingInt(seeds[0].edge)].head].toOsmPoint();
        for (minutes) |most| {
            const query: iso.Request = .{
                .origins = &.{.{ .location = .init(at.lng, at.lat), .seed = .{ .edges = seeds } }},
                .contours = &.{.{ .metric = iso.time_metric, .value = most }},
                .mode = mode,
            };
            const outer = arena.mark();
            defer arena.rewind(outer);
            const plain = (try engine.run(&arena, kernel, query, .{})).grid;
            var full: [rounds]u64 = undefined;
            for (&full) |*one| {
                const spot = arena.mark();
                defer arena.rewind(spot);
                const timer = io.Timer.start();
                _ = try engine.run(&arena, kernel, query, .{});
                one.* = timer.read();
            }
            std.debug.print("| {t} | {d} | {d:.2} ms |", .{ mode, most, ms(median(&full)) });
            var reached: usize = 0;
            var apart: usize = 0;
            var gap: f32 = 0;
            for (threads) |count| {
                var spent: [rounds]u64 = undefined;
                reached = 0;
                apart = 0;
                gap = 0;
                for (&spent, 0..) |*one, round| {
                    const spot = arena.mark();
                    defer arena.rewind(spot);
                    const timer = io.Timer.start();
                    const result = (try spread.run(gpa, &arena, view, kernel, .{ .topology = topology, .tables = &tables }, query, .{ .most = count }, .{})) orelse return error.NeedsSearch;
                    one.* = timer.read();
                    if (round != 0) continue;
                    for (plain.data, result.grid.data) |old, new| {
                        if (@min(old[0], new[0]) > most) continue;
                        reached += 1;
                        gap = @max(gap, @abs(old[0] - new[0]) * 60);
                        apart += @intFromBool(@abs(old[0] - new[0]) * 60 > 1);
                    }
                }
                std.debug.print(" {d:.2} ms |", .{ms(median(&spent))});
            }
            std.debug.print(" {d} | {d} | {d:.3} s |\n", .{ reached, apart, gap });
        }
    }
}

fn median(values: []u64) u64 {
    std.mem.sort(u64, values, {}, std.sort.asc(u64));
    return values[values.len / 2];
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

/// Both directions of a street that the costing may use.
fn somewhere(a: std.mem.Allocator, view: *const View, compiled: *const costing.compiled.Compiled, rng: std.Random) ![]const Candidate {
    for (0..1_000_000) |_| {
        const id = rng.uintLessThan(u32, @intCast(view.edges.len));
        const back = try view.oppEdge(@fromBackingInt(id));
        const edge = view.edges[id];
        if (edge.geom.len_m < 20 or !std.math.isFinite(compiled.class_factor[edge.cls.class_id]) or !std.math.isFinite(compiled.class_factor[view.edges[@backingInt(back)].cls.class_id])) continue;
        const one: Candidate = .{ .edge = @fromBackingInt(id), .fraction = 0.5, .score = 0, .begin_node = false, .end_node = false };
        const two: Candidate = .{ .edge = back, .fraction = 0.5, .score = 0, .begin_node = false, .end_node = false };
        return a.dupe(Candidate, &.{ one, two });
    }
    return error.NoStreets;
}
