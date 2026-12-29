//! Time the production kernels on inputs that are the same for every build.
const std = @import("std");
const builtin = @import("builtin");
const routing = @import("routing");
const geo = routing.geo;
const io = routing.infra.io;
const snap = routing.snap.candidates;
const polyline = geo.polyline;
const accel = routing.accel;
const Tick = routing.costing.compiled.Tick;
const predicted = routing.traffic.predicted_codec;

const samples = 9;
const warmups = 2;
const max_vertices = 65;
const Buffer = [polyline.maxEncodedLen(.polyline, max_vertices)]u8;
const Shape = struct {
    points: [max_vertices]geo.PointLL,
    len: usize,
    approx: geo.DistanceApproximator,

    fn vertices(self: *const Shape) []const geo.PointLL {
        return self.points[0..self.len];
    }
};

fn makeShapes() [64]Shape {
    var prng = std.Random.DefaultPrng.init(110);
    const random = prng.random();
    var shapes: [64]Shape = undefined;
    const lengths = [_]usize{ 3, 9, 33, max_vertices };
    for (&shapes, 0..) |*shape, i| {
        const center: geo.PointLL = .init(
            -170.0 + 340.0 * random.float(f64),
            -75.0 + 150.0 * random.float(f64),
        );
        shape.len = lengths[i % lengths.len];
        shape.approx = .init(center);
        for (&shape.points, 0..) |*point, j| {
            const along = @as(f64, @floatFromInt(j)) - @as(f64, @floatFromInt(shape.len)) * 0.5;
            point.* = .init(
                center.lng + along * 0.00009,
                center.lat + (random.float(f64) - 0.5) * 0.001,
            );
        }
    }
    return shapes;
}

/// Closest segments, per segment.
const Snap = struct {
    const repeats = 4000;
    shapes: []const Shape,

    fn items(self: Snap) usize {
        var count: usize = 0;
        for (self.shapes) |*shape| count += shape.len - 1;
        return count;
    }

    fn check(self: Snap, hash: *std.hash.Wyhash) !void {
        for (self.shapes) |*shape| {
            const result = try snap.project(shape.approx, shape.vertices(), .none);
            hash.update(std.mem.asBytes(&result.point.lng));
            hash.update(std.mem.asBytes(&result.point.lat));
            hash.update(std.mem.asBytes(&result.squared));
            hash.update(std.mem.asBytes(&@as(u32, @intCast(result.segment))));
        }
    }

    fn run(self: Snap) !void {
        for (self.shapes) |*shape| std.mem.doNotOptimizeAway(try snap.project(shape.approx, shape.vertices(), .none));
    }
};

/// Precision-6 polylines, per point.
const Encode = struct {
    const repeats = 4000;
    shapes: []const Shape,

    fn items(self: Encode) usize {
        var count: usize = 0;
        for (self.shapes) |*shape| count += shape.len;
        return count;
    }

    fn check(self: Encode, hash: *std.hash.Wyhash) !void {
        for (self.shapes) |*shape| {
            var out: Buffer = undefined;
            hash.update(out[0..try polyline.encode(.polyline, 6, shape.vertices(), &out)]);
        }
    }

    fn run(self: Encode) !void {
        for (self.shapes) |*shape| {
            var out: Buffer = undefined;
            std.mem.doNotOptimizeAway(out[0..try polyline.encode(.polyline, 6, shape.vertices(), &out)]);
        }
    }
};

/// Predicted speeds, per five-minute bucket of a week.
const Dct = struct {
    const repeats = 400;
    codec: predicted.Codec,
    profile: *const predicted.StoredProfile,

    fn items(_: Dct) usize {
        return predicted.bucket_count;
    }

    fn check(self: Dct, hash: *std.hash.Wyhash) !void {
        for (0..predicted.bucket_count) |bucket| {
            const kph = self.codec.decodeBucket(self.profile, @intCast(bucket));
            hash.update(std.mem.asBytes(&kph));
        }
    }

    fn run(self: Dct) !void {
        for (0..predicted.bucket_count) |bucket|
            std.mem.doNotOptimizeAway(self.codec.decodeBucket(self.profile, @intCast(bucket)));
    }
};

const Edge = struct { head: u32 };

const Graph = struct {
    first_edge: []u32,
    edges: []Edge,
    ticks: []Tick,

    /// Every pair is a road that is open both ways.
    fn init(a: std.mem.Allocator, nodes: usize, pairs: []const [2]u32) !Graph {
        const first_edge = try a.alloc(u32, nodes + 1);
        @memset(first_edge, 0);
        for (pairs) |pair| for (pair) |node| {
            first_edge[node + 1] += 1;
        };
        for (first_edge[0..nodes], first_edge[1..]) |before, *count| count.* += before;
        const next = try a.dupe(u32, first_edge[0..nodes]);
        const edges = try a.alloc(Edge, pairs.len * 2);
        const ticks = try a.alloc(Tick, pairs.len * 2);
        var prng = std.Random.DefaultPrng.init(93);
        for (pairs) |pair| for (pair, [_]u32{ pair[1], pair[0] }) |tail, head| {
            edges[next[tail]] = .{ .head = head };
            ticks[next[tail]] = prng.random().intRangeAtMost(Tick, 100, 2000);
            next[tail] += 1;
        };
        return .{ .first_edge = first_edge, .edges = edges, .ticks = ticks };
    }

    /// Dead ends, 16 at each crossing. Nothing passes through a dead end, so
    /// the contraction has no triangles.
    fn deadEnds(a: std.mem.Allocator) !Graph {
        const leaves = 1 << 16;
        const pairs = try a.alloc([2]u32, leaves);
        for (pairs, 0..) |*pair, i| pair.* = .{ @intCast(i), @intCast(leaves + i / 16) };
        return init(a, leaves + leaves / 16, pairs);
    }

    /// Square blocks in the order of a nested dissection.
    fn blocks(a: std.mem.Allocator) !Graph {
        const side = 256;
        const Part = struct { x: usize, y: usize, w: usize, h: usize };
        const place = try a.alloc(u32, side * side);
        var left: u32 = side * side;
        var parts: std.ArrayList(Part) = .empty;
        try parts.append(a, .{ .x = 0, .y = 0, .w = side, .h = side });
        while (parts.pop()) |part| {
            if (part.w == 0 or part.h == 0) continue;
            // The line in the middle comes after both sides of it.
            const wide = part.w >= part.h;
            const middle = (if (wide) part.w else part.h) / 2;
            for (0..if (wide) part.h else part.w) |i| {
                left -= 1;
                const x = part.x + if (wide) middle else i;
                const y = part.y + if (wide) i else middle;
                place[y * side + x] = left;
            }
            const rest = (if (wide) part.w else part.h) - middle - 1;
            if (wide) {
                try parts.append(a, .{ .x = part.x, .y = part.y, .w = middle, .h = part.h });
                try parts.append(a, .{ .x = part.x + middle + 1, .y = part.y, .w = rest, .h = part.h });
            } else {
                try parts.append(a, .{ .x = part.x, .y = part.y, .w = part.w, .h = middle });
                try parts.append(a, .{ .x = part.x, .y = part.y + middle + 1, .w = part.w, .h = rest });
            }
        }
        std.debug.assert(left == 0);
        var pairs: std.ArrayList([2]u32) = .empty;
        for (0..side) |y| for (0..side) |x| {
            const here = place[y * side + x];
            if (x + 1 < side) try pairs.append(a, .{ here, place[y * side + x + 1] });
            if (y + 1 < side) try pairs.append(a, .{ here, place[(y + 1) * side + x] });
        };
        return init(a, side * side, pairs.items);
    }
};

/// Pricing a contraction on one thread, per edge or per triangle. The memory
/// for the prices is kept between runs.
const Price = struct {
    const repeats = 4;
    graph: *const Graph,
    topology: *const accel.cch.View,
    memory: *std.heap.ArenaAllocator,
    per: enum { edge, triangle },

    pub fn lowerBound(self: Price, edge: u32) Tick {
        return self.graph.ticks[edge];
    }

    fn items(self: Price) usize {
        if (self.per == .edge) return self.graph.edges.len;
        var count: usize = 0;
        const first = self.topology.first_up;
        for (first[0..self.topology.header.node_count], first[1..]) |begin, end| {
            const arcs: usize = end - begin;
            count += arcs * (arcs -| 1) / 2;
        }
        return count;
    }

    fn weights(self: Price) !accel.metric.Metric {
        _ = self.memory.reset(.retain_capacity);
        return accel.metric.customise(self.memory.allocator(), self.topology, self.graph.first_edge, self.graph.edges, self, 1, .{});
    }

    fn check(self: Price, hash: *std.hash.Wyhash) !void {
        const result = try self.weights();
        hash.update(std.mem.sliceAsBytes(result.up));
        hash.update(std.mem.sliceAsBytes(result.down));
    }

    fn run(self: Price) !void {
        const result = try self.weights();
        std.mem.doNotOptimizeAway(result.up.ptr);
        std.mem.doNotOptimizeAway(result.down.ptr);
    }
};

const Measurement = struct {
    ns_per_item: f64,
    items: usize,
    repeats: usize,
    digest: [16]u8,
};

fn measure(kernel: anytype, deadline: io.Deadline) !Measurement {
    const repeats = @TypeOf(kernel).repeats;
    const items = kernel.items();
    var hash = std.hash.Wyhash.init(0);
    try kernel.check(&hash);

    var elapsed: [samples]u64 = undefined;
    for (0..samples + warmups) |sample| {
        const timer = io.Timer.start();
        for (0..repeats) |iteration| {
            if (iteration % 256 == 0 and deadline.expired()) return error.DeadlineExceeded;
            try kernel.run();
        }
        if (sample >= warmups) elapsed[sample - warmups] = timer.read();
    }
    std.mem.sortUnstable(u64, &elapsed, {}, std.sort.asc(u64));
    var digest: [8]u8 = undefined;
    std.mem.writeInt(u64, &digest, hash.final(), .little);
    return .{
        .ns_per_item = @as(f64, @floatFromInt(elapsed[samples / 2])) /
            @as(f64, @floatFromInt(repeats * items)),
        .items = items,
        .repeats = repeats,
        .digest = std.fmt.bytesToHex(digest, .lower),
    };
}

fn price(a: std.mem.Allocator, graph: *const Graph, per: @FieldType(Price, "per"), deadline: io.Deadline) !Measurement {
    var topology = try accel.cch.build(a, graph.first_edge, graph.edges, 0, deadline);
    defer topology.deinit();
    var memory: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer memory.deinit();
    return measure(Price{ .graph = graph, .topology = &topology.view, .memory = &memory, .per = per }, deadline);
}

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const shapes = makeShapes();
    const deadline = io.Deadline.fromNowMs(120_000);
    var profile: predicted.Profile = undefined;
    profile[0] = 2245;
    for (profile[1..], 1..) |*value, i| value.* = @as(i16, @intCast((i * 29 + 31) % 227)) - 112;
    const stored = predicted.StoredProfile.init(profile);
    const dead_ends = try Graph.deadEnds(a);
    const blocks = try Graph.blocks(a);

    const projection = try measure(Snap{ .shapes = &shapes }, deadline);
    const encode = try measure(Encode{ .shapes = &shapes }, deadline);
    const weights = try price(a, &dead_ends, .edge, deadline);
    const triangles = try price(a, &blocks, .triangle, deadline);
    const speeds = try measure(Dct{ .codec = try .init(deadline), .profile = &stored }, deadline);
    var buffer: [4096]u8 = undefined;
    var stdout = io.stdoutWriter(init.io, &buffer);
    try std.json.Stringify.value(.{
        .benchmark = "cpu_kernels",
        .arch = @tagName(builtin.cpu.arch),
        .os = @tagName(builtin.os.tag),
        .cpu = builtin.cpu.model.name,
        .samples = samples,
        .kernels = .{
            .snap_projection = projection,
            .polyline_encode = encode,
            .metric_weights = weights,
            .metric_triangles = triangles,
            .predicted_speed = speeds,
        },
    }, .{}, &stdout.interface);
    try stdout.interface.writeByte('\n');
    try stdout.interface.flush();
    return 0;
}
