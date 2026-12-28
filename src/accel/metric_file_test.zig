const std = @import("std");
const cch = @import("cch.zig");
const metric = @import("metric.zig");
const file = @import("metric_file.zig");
const potential = @import("potential.zig");
const fixtures = @import("metric_test.zig");
const memory = @import("../infra/arena.zig");
const io = @import("../infra/io.zig");
const costing = @import("../costing/root.zig");
const kernels = @import("../match/kernel.zig");
const json = @import("../api/json.zig");
const EdgeClass = @import("../graph/class_table.zig").EdgeClass;
const testing = std.testing;

fn checkWeight(weight: metric.Weight) !void {
    const back = file.unpack(file.pack(weight));
    if (weight == metric.no_path) return testing.expectEqual(weight, back);
    try testing.expect(back <= weight);
    if (weight < 4096) try testing.expectEqual(weight, back);
    if (weight <= file.greatest) try testing.expect(@as(f64, back) >= @as(f64, weight) * file.kept_share);
}

test "compact weights round down by less than 0.03% and keep their order" {
    for (0..1 << 16) |i| {
        const small: file.Small = @intCast(i);
        try testing.expectEqual(small, file.pack(file.unpack(small)));
        if (i != 0) try testing.expect(file.unpack(small - 1) < file.unpack(small));
    }
    for (0..32) |bit| for ([_]i64{ -1, 0, 1 }) |step| {
        try checkWeight(std.math.cast(u32, (@as(i64, 1) << @intCast(bit)) + step) orelse continue);
    };
    var random = std.Random.DefaultPrng.init(94);
    for (0..100_000) |_| try checkWeight(random.random().int(u32) >> random.random().int(u5));
    try testing.expectEqual(file.greatest, file.unpack(file.pack(metric.no_path - 1)));
}

test "a stored metric gives the same potentials and refuses another graph or damage" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var random = std.Random.DefaultPrng.init(4);
    const fixture = try fixtures.Fixture.init(a, random.random(), 24, 60);
    var topology = try cch.build(testing.allocator, fixture.first_edge, fixture.edges, 0, .none);
    defer topology.deinit();
    var weights = try metric.customise(testing.allocator, &topology.view, fixture.first_edge, fixture.edges, fixtures.Bounds{ .ticks = fixture.ticks }, 1, .{});
    defer weights.deinit(testing.allocator);
    const key: [16]u8 = @splat(7);
    var built = try file.Stored.compress(testing.allocator, &weights, key, .none);
    defer built.deinit();

    const parent = try io.Directory.open(".");
    defer parent.close();
    const scratch = try parent.temporaryChild();
    defer parent.deleteDir(&scratch.name) catch {};
    defer scratch.dir.close();
    const name = file.filename(key);
    defer scratch.dir.deleteFile(&name) catch {};
    try built.save(scratch.dir);
    try built.save(scratch.dir);
    const hash = topology.view.header.topology_hash;
    {
        var mapped = try file.Stored.open(scratch.dir, key, hash, .none);
        defer mapped.deinit();
        try testing.expectEqualSlices(u8, built.bytes, mapped.bytes);
        var arena = memory.Arena.init(testing.allocator, .{});
        defer arena.deinit();
        var one = try potential.Potential.init(&arena, &topology.view, built.view, .to_target, &.{.{ .node = 3 }});
        var two = try potential.Potential.init(&arena, &topology.view, mapped.view, .to_target, &.{.{ .node = 3 }});
        for (0..24) |node| try testing.expectEqual(try one.get(@intCast(node)), try two.get(@intCast(node)));
    }
    try testing.expectError(error.MetricMismatch, file.Stored.open(scratch.dir, key, hash +% 1, .none));
    try testing.expectError(error.FileNotFound, file.Stored.open(scratch.dir, @splat(8), hash, .none));

    // Every damaged header field and any damaged weight is refused.
    const damaged = try a.alignedAlloc(u8, .fromByteUnits(io.page_size), built.bytes.len);
    for ([_]usize{ 0, 8, 12, 16, 32, 40, 48, 52, @sizeOf(file.Header), built.bytes.len - 1 }) |at| {
        @memcpy(damaged, built.bytes);
        damaged[at] ^= 1;
        const target = try scratch.dir.temporaryFile();
        defer target.file.close();
        try target.file.writeAll(damaged);
        try scratch.dir.replaceFile(&target.name, &name);
        if (file.Stored.open(scratch.dir, key, hash, .none)) |stored| {
            var opened = stored;
            opened.deinit();
            return error.DamageAccepted;
        } else |_| {}
    }
    try testing.expectError(error.InvalidMetricHeader, file.parse(damaged[0..32]));
}

test "metric files are listed with what a server would make of them" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var random = std.Random.DefaultPrng.init(5);
    const fixture = try fixtures.Fixture.init(a, random.random(), 24, 60);
    var topology = try cch.build(testing.allocator, fixture.first_edge, fixture.edges, 0, .none);
    defer topology.deinit();
    var weights = try metric.customise(testing.allocator, &topology.view, fixture.first_edge, fixture.edges, fixtures.Bounds{ .ticks = fixture.ticks }, 1, .{});
    defer weights.deinit(testing.allocator);
    const hash = topology.view.header.topology_hash;

    const parent = try io.Directory.open(".");
    defer parent.close();
    const scratch = try parent.temporaryChild();
    defer parent.deleteDir(&scratch.name) catch {};
    defer scratch.dir.close();
    try testing.expectEqual(0, (try file.list(a, &scratch.name, hash, true, .none)).len);

    // In key order: sound, a damaged weight, another costing, another name.
    var names: [4]file.Filename = undefined;
    defer for (&names) |*name| scratch.dir.deleteFile(name) catch {};
    for (&names, 0..) |*name, i| {
        const key: file.Key = @splat(@intCast(9 - i));
        var built = try file.Stored.compress(testing.allocator, &weights, key, .none);
        defer built.deinit();
        const bytes = try a.dupe(u8, built.bytes);
        switch (i) {
            0 => {},
            1 => bytes[bytes.len - 1] ^= 1,
            2 => bytes[12] ^= 1,
            else => bytes[16] ^= 1,
        }
        name.* = file.filename(key);
        const target = try scratch.dir.createFile(name);
        defer target.close();
        try target.writeAll(bytes);
    }
    const other = try scratch.dir.createFile("metric-notes.txt");
    other.close();
    defer scratch.dir.deleteFile("metric-notes.txt") catch {};

    const Case = struct { payload: bool, hash: u64, states: [4]file.State };
    for ([_]Case{
        .{ .payload = true, .hash = hash, .states = .{ .damaged, .other_costing, .damaged, .usable } },
        .{ .payload = false, .hash = hash, .states = .{ .damaged, .other_costing, .usable, .usable } },
        .{ .payload = true, .hash = hash +% 1, .states = .{ .damaged, .other_costing, .damaged, .other_graph } },
    }) |case| {
        const path = try std.fmt.allocPrint(a, "{s}/", .{&scratch.name});
        const found = try file.list(a, path, case.hash, case.payload, .none);
        try testing.expectEqual(4, found.len);
        for (found, case.states, 6..) |entry, wanted, first| {
            try testing.expectEqual(first, entry.key[0]);
            try testing.expectEqual(wanted, entry.state);
            try testing.expectEqual(@sizeOf(file.Header) + weights.up.len * 4, entry.bytes);
        }
    }

    const key: file.Key = @splat(0xab);
    try testing.expectEqual(key, file.keyOfName(&file.filename(key)).?);
    for ([_][]const u8{ "", "metric-", "metric-abababababababababababababababab.bim", "metric-ABABABABABABABABABABABABABABABAB.bin", "metric-ababababababababababababababab.bin" }) |name|
        try testing.expectEqual(null, file.keyOfName(name));
}

test "potentials over rounded weights stay admissible and drop within the rounding" {
    var random = std.Random.DefaultPrng.init(98);
    const rng = random.random();
    var arena = memory.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    var steeper: usize = 0;
    for (0..60) |_| {
        var state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer state.deinit();
        const a = state.allocator();
        const n = rng.intRangeAtMost(usize, 4, 30);
        var fixture = try fixtures.Fixture.init(a, rng, n, n * 3);
        // Weights past 4095 lose their last bits when they are stored.
        const ticks = try a.dupe(costing.compiled.Tick, fixture.ticks);
        for (ticks) |*tick| if (tick.* != costing.compiled.forbidden_tick) {
            tick.* = rng.intRangeAtMost(costing.compiled.Tick, 5_000, 400_000);
        };
        fixture.ticks = ticks;
        var topology = try cch.build(testing.allocator, fixture.first_edge, fixture.edges, 0, .none);
        defer topology.deinit();
        var weights = try metric.customise(testing.allocator, &topology.view, fixture.first_edge, fixture.edges, fixtures.Bounds{ .ticks = ticks }, 1, .{});
        defer weights.deinit(testing.allocator);
        var small = try file.Stored.compress(testing.allocator, &weights, @splat(0), .none);
        defer small.deinit();
        const distance = try fixture.distances(a);
        const target = rng.uintLessThan(u32, @intCast(n));
        arena.reset();
        var guide = try potential.Potential.init(&arena, &topology.view, small.view, .to_target, &.{.{ .node = target }});
        const estimator = guide.estimator(1);
        for (0..n) |tail| {
            const bound = try guide.get(@intCast(tail));
            try testing.expect(bound <= distance[tail * n + target]);
            for (fixture.first_edge[tail]..fixture.first_edge[tail + 1]) |i| {
                if (ticks[i] == costing.compiled.forbidden_tick) continue;
                const weight = ticks[i] -| metric.slack_ticks;
                const head = fixture.edges[i].head;
                try testing.expect(estimator.consistent(@fromBackingInt(@as(u32, @intCast(tail))), @fromBackingInt(head), @floatFromInt(weight), 1));
                if (bound > @as(u64, weight) + try guide.get(head)) steeper += 1;
            }
        }
        // A drop past the rounding is still caught.
        for (0..n) |node| {
            const here = try guide.get(@intCast(node));
            if (here < 5_000 or here >= file.greatest) continue;
            try testing.expect(!estimator.consistent(@fromBackingInt(@as(u32, @intCast(node))), null, @floatFromInt(here - 1), 1));
        }
    }
    // The rounding does make some steps steeper than their price.
    try testing.expect(steeper > 0);
}

fn autoKey(a: std.mem.Allocator, text: []const u8, settings: @import("guide.zig").Settings) !file.Key {
    const auto = costing.auto;
    var warnings: std.ArrayList(costing.base.Warning) = .empty;
    const profile = try auto.Model.canonicalize(try auto.parse(a, .auto, try json.parse(a, text), &warnings, .none));
    const classes = [_]EdgeClass{.{ .access = .{ .forward = 0xfff, .reverse = 0xfff } }};
    const tables = try costing.compiled.compileInto(auto.Model, profile, &classes, try a.alloc(f32, 1), .none);
    return file.keyOf(kernels.Motor(auto){ .profile = &profile, .tables = &tables, .arena = a, .control = .{} }, settings);
}

test "metric keys follow the prices and nothing else" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const plain = try autoKey(a, "{}", .{});
    // The default spelled out, and a limit that only forbids roads.
    for ([_][]const u8{ "{\"use_highways\":0.5}", "{\"height\":3.5}", "{\"width\":2.2,\"length\":9}" }) |same| {
        try testing.expectEqual(plain, try autoKey(a, same, .{}));
    }
    for ([_][]const u8{
        "{\"use_highways\":0.4}",
        "{\"use_tolls\":0.1}",
        "{\"top_speed\":90}",
        "{\"maneuver_penalty\":9}",
        "{\"gate_cost\":45}",
        "{\"shortest\":true}",
        "{\"service_penalty\":3}",
        "{\"speed_types\":[\"freeflow\"]}",
    }) |other| {
        errdefer std.debug.print("{s}\n", .{other});
        try testing.expect(!std.mem.eql(u8, &plain, &try autoKey(a, other, .{})));
    }
    try testing.expect(!std.mem.eql(u8, &plain, &try autoKey(a, "{}", .{ .speeds = .traffic })));
    try testing.expect(!std.mem.eql(u8, &plain, &try autoKey(a, "{}", .{ .fold_turns = false })));
}
