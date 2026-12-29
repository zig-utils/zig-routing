//! Contract the graph of a bundle again and price the contraction with one,
//! two and more threads.
//!
//! bench-contraction <bundle> [most threads]
const std = @import("std");
const routing = @import("routing");
const io = routing.infra.io;
const accel = routing.accel;
const costing = routing.costing;
const kernels = routing.match.kernel;
const View = routing.graph.reader.View;

pub fn main(init: std.process.Init) !void {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.skip();
    const path = args.next() orelse return error.MissingBundle;
    const most = if (args.next()) |arg| try std.fmt.parseInt(usize, arg, 10) else 4;
    if (args.next() != null) return error.TooManyArguments;
    const a = init.arena.allocator();
    const gpa = std.heap.smp_allocator;
    var bundle = try routing.graph.reader.Bundle.open(path);
    defer bundle.close();
    const view = &bundle.view;
    const stored = &(view.contraction orelse return error.MissingContraction);

    const start = io.Timer.start();
    {
        var topology = try accel.cch.build(gpa, view.first_edge, view.edges, 0, .none);
        defer topology.deinit();
        const took = start.read();
        if (!std.mem.eql(u32, topology.view.heads, stored.heads)) return error.ContractionMismatch;
        const nodes = view.nodes.len;
        const arcs = topology.view.heads.len;
        std.debug.print("| {d} nodes | {d} edges | {d} arcs | {d:.2} arcs per node | {d} levels | contracted in {d} ms |\n", .{
            nodes, view.edges.len, arcs, @as(f64, @floatFromInt(arcs)) / @as(f64, @floatFromInt(nodes)), topology.view.header.level_count, took / std.time.ns_per_ms,
        });
    }
    var warnings: std.ArrayList(costing.base.Warning) = .empty;
    try measure(costing.auto, kernels.Motor(costing.auto), a, gpa, view, try costing.auto.parse(a, .auto, .null, &warnings, .none), "auto", most);
    try measure(costing.pedestrian, kernels.Active(costing.pedestrian), a, gpa, view, try costing.pedestrian.parse(a, .null, &warnings, .none), "pedestrian", most);
}

fn measure(comptime model: type, comptime Kernel: type, a: std.mem.Allocator, gpa: std.mem.Allocator, view: *const View, options: model.Model.Options, name: []const u8, most: usize) !void {
    const profile = try model.Model.canonicalize(options);
    const classes = view.classes orelse return error.MissingClasses;
    const compiled = try costing.compiled.compileInto(model.Model, profile, classes, try a.alloc(f32, classes.len), .none);
    var kernel: Kernel = undefined;
    if (@hasField(Kernel, "arena"))
        kernel = .{ .profile = &profile, .tables = &compiled, .arena = a, .control = .{} }
    else
        kernel = .{ .profile = &profile, .tables = &compiled };
    const bounds: accel.guide.Bounds(Kernel) = .{ .view = view, .kernel = kernel, .settings = .{} };
    var expected: ?u64 = null;
    var threads: usize = 1;
    while (threads <= most) : (threads *= 2) {
        // The first round reads the graph from the disk.
        for (0..2) |round| {
            const start = io.Timer.start();
            var weights = try accel.metric.customise(gpa, &view.contraction.?, view.first_edge, view.edges, bounds, threads, .{});
            defer weights.deinit(gpa);
            const took = start.read();
            const sum = std.hash.XxHash3.hash(0, std.mem.sliceAsBytes(weights.up)) ^ std.hash.XxHash3.hash(1, std.mem.sliceAsBytes(weights.down));
            if (sum != expected orelse sum) return error.ThreadsDisagree;
            expected = sum;
            std.debug.print("| {s} | {d} threads | round {d} | priced in {d} ms |\n", .{ name, threads, round + 1, took / std.time.ns_per_ms });
        }
    }
}
