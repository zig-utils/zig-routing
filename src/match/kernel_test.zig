const std = @import("std");
const costing = @import("../costing/root.zig");
const graph = @import("../graph/root.zig");
const kernels = @import("kernel.zig");
const live = @import("../traffic/live.zig");
const predicted = @import("../traffic/predicted.zig");
const codec = @import("../traffic/predicted_codec.zig");
const Limits = @import("../traffic/limits.zig").Limits;
const testing = std.testing;

const sets = 4000;
const cases = 250;
const id: graph.format.EdgeId = @fromBackingInt(0);

/// Traffic for one road, as the readers of both files give it.
const Traffic = struct {
    header: live.Header,
    word: u64 = 0,
    blocks: [1]live.RankBlock = .{.{ .mask = 1, .first = 0 }},
    data: [1]predicted.EdgeData = .{.{}},
    profile: [1]codec.StoredProfile,
    decoder: codec.Codec,

    fn overlays(self: *const Traffic, with_live: bool, with_forecast: bool) kernels.Traffic {
        return .{
            .observations = if (with_live) .{ .view = .{ .header = &self.header, .blocks = &self.blocks, .records = @as(*const [1]u64, &self.word) } } else .{},
            .forecasts = if (with_forecast) .{ .blocks = &self.blocks, .records = &self.data, .profiles = &self.profile, .decoder = self.decoder } else null,
        };
    }

    fn draw(self: *Traffic, rng: std.Random) void {
        // Mostly a fast road, since only a speed above the bound is dangerous.
        const Part = struct {
            fn kph(random: std.Random) u7 {
                return if (random.boolean()) random.int(u7) else random.intRangeAtMost(u7, 100, 127);
            }
        };
        const record: live.Record = .{
            .overall = Part.kph(rng),
            .speed1 = Part.kph(rng),
            .speed2 = Part.kph(rng),
            .speed3 = Part.kph(rng),
            .breakpoint1 = if (rng.boolean()) 255 else rng.int(u8),
            .breakpoint2 = rng.int(u8),
            .congestion1 = rng.int(u6),
        };
        self.word = @bitCast(record);
        self.data[0] = .{
            .profile = if (rng.uintLessThan(u8, 4) == 0) predicted.no_profile else 0,
            .free_flow = rng.int(u8),
            .constrained = rng.int(u8),
        };
    }
};

fn drawProfile(rng: std.Random) codec.StoredProfile {
    var profile: codec.Profile = @splat(0);
    // Around a mean of 0 to 300 km/h, so that some buckets are out of range.
    profile[0] = rng.intRangeAtMost(i16, 0, 9500);
    for (profile[1..]) |*value| value.* = rng.intRangeAtMost(i16, -200, 200);
    return .init(profile);
}

fn drawShared(options: anytype, rng: std.Random) void {
    options.fixed_speed = if (rng.uintLessThan(u8, 4) == 0) rng.intRangeAtMost(u8, 1, 252) else 0;
    options.flags.setPresent(.shortest, rng.uintLessThan(u8, 8) == 0);
    options.flags.setPresent(.ignore_closures, rng.boolean());
    options.flow = @bitCast(@as(u8, rng.int(u4)));
    for ([_]costing.base.FloatOption{ .use_distance, .use_ferry, .use_rail_ferry, .use_tracks, .use_living_streets, .speed_penalty_factor }) |field|
        options.floats.set(field, rng.float(f32));
    options.floats.set(.service_factor, 0.1 + rng.float(f32) * 5);
    options.floats.set(.closure_factor, 1 + rng.float(f32) * 9);
}

/// Prices of random roads in random traffic, against what the search is told
/// that they cost at least (I1).
fn check(comptime model: type, profile: *const model.Profile, a: std.mem.Allocator, traffic: *Traffic, rng: std.Random, faster: *usize) !void {
    const uses = [_]graph.constants.Use{ .road, .ferry, .rail_ferry, .alley, .track, .living_street, .service_road, .turn_channel, .ramp };
    const everyone: graph.constants.AccessMask = .{ .auto = true, .taxi = true, .bus = true, .hov = true, .truck = true, .motorcycle = true, .moped = true };
    var classes: [16]graph.class_table.EdgeClass = undefined;
    for (&classes) |*class| class.* = .{
        .category = .{
            .use = @intCast(@backingInt(uses[rng.uintLessThan(usize, uses.len)])),
            .road_class = rng.int(u3),
            .surface = rng.int(u3),
            .density = rng.int(u4),
        },
        .access = .{ .forward = @bitCast(everyone), .reverse = @bitCast(everyone) },
        .flags = .{ .toll = rng.boolean(), .truck_route = rng.boolean(), .destination_only = rng.boolean() },
    };
    const tables = costing.compiled.compileInto(model.Model, profile.*, &classes, try a.alloc(f32, classes.len), .none) catch |err| switch (err) {
        // A truck may be given options under which a road costs less than nothing.
        error.InvalidClassFactor => return,
        else => return err,
    };
    var kernel: kernels.Motor(model) = .{ .profile = profile, .tables = &tables, .arena = a, .control = .{} };
    for (0..cases) |_| {
        const class_id = rng.uintLessThan(u16, classes.len);
        const edge: graph.format.EdgeHot = .{
            .head = 0,
            .geom = .{ .len_m = rng.intRangeAtMost(u24, 1, 20_000), .grade = rng.int(u4), .curvature = rng.int(u4) },
            .cls = .{ .class_id = @intCast(class_id), .local = 0, .opp_local = 0, .cold_checks = 0, .pred_speed = 0 },
            .speed = .{ rng.int(u8), rng.int(u8), rng.int(u8), rng.int(u8) },
        };
        traffic.draw(rng);
        const with_live = rng.boolean();
        const with_forecast = rng.boolean();
        kernel.traffic = traffic.overlays(with_live, with_forecast);
        const class = &classes[class_id];
        const timed = rng.uintLessThan(u8, 8) != 0;
        const paid = try kernel.edgeTraversalWithClass(undefined, id, &edge, class, .forward, if (timed) .{
            .valid = true,
            .second_of_week = rng.uintLessThan(u32, graph.speed.seconds_per_week),
            .seconds_from_now = if (rng.boolean()) 0 else rng.uintLessThan(u32, 7200),
        } else .{});
        // The ceiling that a route takes for such a request, and the widest.
        const ceiling: graph.speed.Ceiling = if (!timed) .untimed else if (with_live or with_forecast) .traffic else .timed;
        const bound = costing.compiled.costUnits(kernel.classLowerBound(id, &edge, class, ceiling));
        const widest = costing.compiled.costUnits(kernel.classLowerBound(id, &edge, class, .traffic));
        // What a server knows that has seen these live speeds.
        var limit = [1]u8{Limits.without(edge, id, kernel.traffic.forecasts)};
        const record: live.Record = @bitCast(traffic.word);
        if (with_live and record.validSpeed()) limit[0] = @max(limit[0], record.overallKph());
        const known = costing.compiled.costUnits(kernel.classLowerBound(id, &edge, class, .{ .known = .{ .kph = &limit, .hash = 0 } }));
        errdefer std.debug.print("limit {d} km/h, bound {d}\n", .{ limit[0], known });
        errdefer std.debug.print("{s}: {any} in {any} {any}, timed {}: paid {d}, bound {d} for {t}, {d} for any traffic\n", .{
            @typeName(model), edge, @as(live.Record, @bitCast(traffic.word)), traffic.data[0], timed, paid.cost.cost, bound, ceiling, widest,
        });
        try testing.expect(bound <= paid.cost.cost);
        try testing.expect(widest <= paid.cost.cost);
        try testing.expect(known <= paid.cost.cost);
        if (timed) try testing.expect(widest <= known);
        faster.* += @intFromBool(paid.sources.current or paid.sources.predicted);
    }
}

test "no traffic makes a road cheaper than its lower bound" {
    var random = std.Random.DefaultPrng.init(200);
    const rng = random.random();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var traffic: Traffic = .{
        .header = .{ .dataset_uuid = @splat(0), .version = 1, .edge_count = 1, .record_count = 1 },
        .profile = .{drawProfile(rng)},
        .decoder = try .init(.none),
    };
    var measured: usize = 0;
    for (0..sets) |set| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        var warnings: std.ArrayList(costing.base.Warning) = .empty;
        traffic.profile[0] = drawProfile(rng);
        const floor = if (rng.boolean()) 1 else rng.float(f32);
        switch (set % 4) {
            0, 1 => {
                const modes = [_]costing.auto.Mode{ .auto, .bus, .taxi };
                var options = try costing.auto.parse(a, modes[rng.uintLessThan(usize, modes.len)], .null, &warnings, .none);
                drawShared(&options.shared, rng);
                options.use_highways = rng.float(f32);
                options.use_tolls = rng.float(f32);
                options.min_linear_factor = floor;
                options.top_speed = rng.intRangeAtMost(u8, 10, 252);
                const profile = try costing.auto.Model.canonicalize(options);
                try check(costing.auto, &profile, a, &traffic, rng, &measured);
            },
            2 => {
                var options = try costing.truck.parse(a, .null, &warnings, .none);
                drawShared(&options.shared, rng);
                options.use_highways = rng.float(f32);
                options.use_tolls = rng.float(f32);
                options.use_truck_route = rng.float(f32);
                options.low_class_factor = 1 + rng.float(f32) * 4;
                options.min_linear_factor = floor;
                options.top_speed = @floatFromInt(rng.intRangeAtMost(u8, 10, 252));
                const profile = try costing.truck.Profile.init(options);
                try check(costing.truck, &profile, a, &traffic, rng, &measured);
            },
            else => {
                const mode: costing.motorcycle.Mode = if (rng.boolean()) .motorcycle else .motor_scooter;
                var options = try costing.motorcycle.parse(a, mode, .null, &warnings, .none);
                drawShared(&options.shared, rng);
                options.use_highways = rng.float(f32);
                options.use_trails = rng.float(f32);
                options.use_hills = rng.float(f32);
                options.use_primary = rng.float(f32);
                options.min_linear_factor = floor;
                options.top_speed = if (mode == .motor_scooter) rng.intRangeAtMost(u8, 20, 120) else rng.intRangeAtMost(u8, 10, 252);
                const profile = try costing.motorcycle.Model.canonicalize(options);
                try check(costing.motorcycle, &profile, a, &traffic, rng, &measured);
            },
        }
    }
    // The draw really has traffic on the road for many of the million cases.
    try testing.expect(measured > sets * cases / 8);
}
