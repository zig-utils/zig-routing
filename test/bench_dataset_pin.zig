//! What a request pays to keep its graph open, alone and beside other workers.
const std = @import("std");
const routing = @import("routing");
const io = routing.infra.io;
const dataset = routing.api.dataset;

const rounds = 20_000_000;

fn work(current: *dataset.Current, worker: usize, start: *std.atomic.Value(bool), ns: *u64) void {
    while (!start.load(.acquire)) std.atomic.spinLoopHint();
    const timer = io.Timer.start();
    for (0..rounds) |_| {
        const pinned = current.pin(worker);
        std.mem.doNotOptimizeAway(pinned.dataset);
        pinned.release();
    }
    ns.* = timer.read();
}

fn measure(gpa: std.mem.Allocator, current: *dataset.Current, workers: usize) !f64 {
    const threads = try gpa.alloc(std.Thread, workers);
    defer gpa.free(threads);
    const times = try gpa.alloc(u64, workers);
    defer gpa.free(times);
    var start: std.atomic.Value(bool) = .init(false);
    for (threads, times, 0..) |*thread, *ns, worker| thread.* = try std.Thread.spawn(.{}, work, .{ current, worker, &start, ns });
    start.store(true, .release);
    for (threads) |thread| thread.join();
    std.mem.sort(u64, times, {}, std.sort.asc(u64));
    return @as(f64, @floatFromInt(times[times.len / 2])) / rounds;
}

pub fn main() !void {
    const gpa = std.heap.c_allocator;
    const workers = @max(2, try std.Thread.getCpuCount());
    const pins = try gpa.alloc(@typeInfo(@FieldType(dataset.Current, "pins")).pointer.child, workers);
    defer gpa.free(pins);
    @memset(pins, .{});
    // Pinning only passes the address on.
    var graph: dataset.Dataset = undefined;
    const never: std.atomic.Value(bool) = .init(false);
    var current: dataset.Current = .{ .gpa = gpa, .settings = .{ .path = "" }, .active = .init(&graph), .pins = pins, .stopping = &never };
    const alone = try measure(gpa, &current, 1);
    const beside = try measure(gpa, &current, workers);
    std.debug.print("pin and release: {d:.2} ns alone, {d:.2} ns beside {d} other workers\n", .{ alone, beside, workers - 1 });
    // A shared line would cost each worker many times more.
    if (beside > alone * 4) return error.PinsContend;
}
