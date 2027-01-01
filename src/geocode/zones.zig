//! The areas that runs of records are in, so that a search near a point or
//! within a box passes over the runs that are somewhere else.
const std = @import("std");
const io = @import("../infra/io.zig");
const geo = @import("../geo/point.zig");
const grid = @import("../geo/grid.zig");
const bundle = @import("bundle.zig");
const format = @import("index_model.zig");
const model = @import("model.zig");
const rank = @import("query_rank.zig");
const record = @import("query_retrieve.zig").record;
const sort = @import("sort_runs.zig").sort;
const Allocator = std.mem.Allocator;

/// Without the antimeridian: a run on both of its sides is as wide as the world.
pub const Box = struct {
    low: model.Coordinate,
    high: model.Coordinate,

    fn at(point: model.Coordinate) Box {
        return .{ .low = point, .high = point };
    }

    fn join(self: *Box, other: Box) void {
        self.low = .{ .lng = @min(self.low.lng, other.low.lng), .lat = @min(self.low.lat, other.low.lat) };
        self.high = .{ .lng = @max(self.high.lng, other.high.lng), .lat = @max(self.high.lat, other.high.lat) };
    }
};

/// What a search asks of the position of a place.
pub const Limit = struct {
    reach: ?rank.Reach = null,
    bounds: ?rank.Bounds = null,
    /// The bonus for being near that a place has to get.
    bonus: u32 = 0,

    fn allows(self: *Limit, box: Box) bool {
        if (self.bounds) |bounds| if (!bounds.meets(box.low.toPoint(), box.high.toPoint())) return false;
        if (self.bonus == 0) return true;
        if (self.reach) |*reach| return reach.someMayGet(self.bonus, box.low, box.high);
        return false;
    }
};

pub const Zones = struct {
    /// Each box of a level is that of eight of the level before, and each of
    /// the first one that of 64 records with consecutive IDs.
    levels: []const []const Box = &.{},

    const first_shift = 6;
    const level_shift = 3;

    pub fn init(a: Allocator, data: bundle.Data, counts: format.RecordCounts, deadline: io.Deadline) !Zones {
        var levels: std.ArrayList([]const Box) = .empty;
        const total: usize = @intCast(counts.total());
        if (total == 0) return .{};
        const first = try a.alloc(Box, (total - 1 >> first_shift) + 1);
        for (0..total) |i| {
            if (i % 1024 == 0 and deadline.expired()) return error.DeadlineExceeded;
            const here: Box = .at(record(data, counts.document(@intCast(i)).?).coordinate);
            const box = &first[i >> first_shift];
            if (i % (1 << first_shift) == 0) box.* = here else box.join(here);
        }
        try levels.append(a, first);
        var below: []const Box = first;
        while (below.len > 1) {
            if (deadline.expired()) return error.DeadlineExceeded;
            const boxes = try a.alloc(Box, (below.len - 1 >> level_shift) + 1);
            for (below, 0..) |one, i| {
                const box = &boxes[i >> level_shift];
                if (i % (1 << level_shift) == 0) box.* = one else box.join(one);
            }
            try levels.append(a, boxes);
            below = boxes;
        }
        return .{ .levels = levels.items };
    }

    /// The first record from `id` on, and before `end`, that is in a run with
    /// a place for the limit, or `end`.
    pub fn next(self: Zones, limit: *Limit, id: format.RecordId, end: u64, deadline: io.Deadline) !u64 {
        if (self.levels.len == 0) return id;
        var at: u64 = id;
        var checks: usize = 0;
        search: while (at < end) : (checks += 1) {
            if (checks % 256 == 255 and deadline.expired()) return error.DeadlineExceeded;
            if (limit.allows(self.levels[0][@intCast(at >> first_shift)])) return at;
            // Past the largest run around it that has no place.
            var level = self.levels.len;
            while (true) {
                level -= 1;
                const shift: u6 = @intCast(first_shift + level_shift * level);
                if (level != 0 and limit.allows(self.levels[level][@intCast(at >> shift)])) continue;
                at = ((at >> shift) + 1) << shift;
                continue :search;
            }
        }
        return end;
    }
};

/// Puts records that are near each other next to each other.
pub fn arrange(comptime Row: type, a: Allocator, rows: []Row, deadline: io.Deadline) !void {
    const Key = struct {
        place: u64,
        id: i64,
        row: u32,
        source: model.Source,

        fn less(_: void, one: @This(), other: @This()) bool {
            if (one.place != other.place) return one.place < other.place;
            if (one.source != other.source) return @backingInt(one.source) < @backingInt(other.source);
            return if (one.id != other.id) one.id < other.id else one.row < other.row;
        }
    };
    if (rows.len > std.math.maxInt(u32)) return error.GeocodeSectionTooLarge;
    const keys = try a.alloc(Key, rows.len);
    defer a.free(keys);
    for (rows, keys, 0..) |row, *key, i| {
        if (i % 1024 == 0 and deadline.expired()) return error.DeadlineExceeded;
        const core = row.record;
        // Cells of two metres.
        key.* = .{ .place = grid.hilbertOfPoint(24, core.coordinate.toPoint()), .id = core.osm_id, .row = @intCast(i), .source = core.attr.source };
    }
    {
        var scratch: std.ArrayList(Key) = .empty;
        defer scratch.deinit(a);
        try sort(Key, a, keys, &scratch, Key.less, deadline);
    }
    // Each cycle of the new order takes one row aside. A row that is in its
    // place has its own number.
    for (0..rows.len) |start| {
        if (start % 1024 == 0 and deadline.expired()) return error.DeadlineExceeded;
        if (keys[start].row == start) continue;
        const aside = rows[start];
        var at = start;
        while (true) {
            const from = keys[at].row;
            keys[at].row = @intCast(at);
            if (from == start) break;
            rows[at] = rows[from];
            at = from;
        }
        rows[at] = aside;
    }
}

const Town = struct {
    addresses: [3000]model.Address = undefined,
    pois: [700]model.Poi = undefined,

    fn fill(self: *Town, random: std.Random, center: geo.PointLL) void {
        for (&self.addresses, 0..) |*address, i| address.* = .{ .record = somewhere(random, center, i) };
        for (&self.pois, 0..) |*poi, i| poi.* = .{ .record = somewhere(random, center, i), .category = .{}, .kind = .{} };
    }

    fn somewhere(random: std.Random, center: geo.PointLL, i: usize) model.Record {
        const spread: f64 = if (i % 10 == 0) 20 else 0.2;
        const lng = @mod(center.lng + (random.float(f64) - 0.5) * spread + 180, 360) - 180;
        const lat = std.math.clamp(center.lat + (random.float(f64) - 0.5) * spread, -90, 90);
        return .{
            .osm_id = @intCast(i),
            .coordinate = .{ .lng = @intFromFloat(lng * 1e7), .lat = @intFromFloat(lat * 1e7) },
            .attr = .{ .source = .node, .importance = 0 },
        };
    }

    fn data(self: *const Town) bundle.Data {
        return .{ .addresses = &self.addresses, .pois = &self.pois };
    }
};

test "records that are passed over are all too far away" {
    const t = std.testing;
    var memory: std.heap.ArenaAllocator = .init(t.allocator);
    defer memory.deinit();
    var rng = std.Random.DefaultPrng.init(227);
    const random = rng.random();
    const town = try memory.allocator().create(Town);
    const counts: format.RecordCounts = .{ .address = town.addresses.len, .poi = town.pois.len };
    for ([_]geo.PointLL{ .init(6.1, 49.6), .init(179.99, -16.5), .init(-180, 89.9) }) |center| {
        town.fill(random, center);
        var passed: [2]usize = @splat(0);
        for (&passed, 0..) |*count, round| {
            if (round == 1) {
                try arrange(model.Address, t.allocator, &town.addresses, .none);
                try arrange(model.Poi, t.allocator, &town.pois, .none);
            }
            const zones: Zones = try .init(memory.allocator(), town.data(), counts, .none);
            for (0..60) |i| {
                const near = Town.somewhere(random, center, 1).coordinate.toPoint();
                var limit: Limit = .{};
                if (i % 3 != 0) {
                    limit.reach = .init(near, .{});
                    limit.bonus = random.intRangeAtMost(u32, 1, 170);
                }
                if (i % 3 != 1) {
                    const other = Town.somewhere(random, center, 1).coordinate.toPoint();
                    limit.bounds = .{ .west = near.lng, .east = other.lng, .south = @min(near.lat, other.lat), .north = @max(near.lat, other.lat) };
                }
                const first = random.uintLessThan(u32, 1000);
                const end = random.intRangeAtMost(u32, first, @intCast(counts.total()));
                var at: u64 = first;
                while (at < end) : (at += 1) {
                    const next = try zones.next(&limit, @intCast(at), end, .none);
                    try t.expect(next >= at and next <= end);
                    const from: usize = @intCast(at);
                    const to: usize = @intCast(next);
                    for (from..to) |id| {
                        const point = record(town.data(), counts.document(@intCast(id)).?).coordinate;
                        const inside = if (limit.bounds) |bounds| bounds.contains(point.toPoint()) else true;
                        const close = if (limit.reach) |*reach| reach.mayGet(limit.bonus, point) else true;
                        try t.expect(!(inside and close));
                    }
                    count.* += @intCast(next - at);
                    at = next;
                }
            }
        }
        // Hardly any without an order of the records.
        try t.expect(passed[1] > 3 * passed[0] and passed[1] > 10_000);
    }
}

test "rows are only moved, and the same rows come in the same order" {
    const t = std.testing;
    var rng = std.Random.DefaultPrng.init(227);
    const random = rng.random();
    const town = try t.allocator.create(Town);
    defer t.allocator.destroy(town);
    town.fill(random, .init(6.1, 49.6));
    town.addresses[7].record.coordinate = town.addresses[1900].record.coordinate;
    const before = try t.allocator.dupe(model.Address, &town.addresses);
    defer t.allocator.free(before);
    try arrange(model.Address, t.allocator, &town.addresses, .none);
    var seen: std.StaticBitSet(town.addresses.len) = .empty;
    for (town.addresses) |address| {
        const id: usize = @intCast(address.record.osm_id);
        try t.expectEqual(before[id], address);
        seen.set(id);
    }
    try t.expectEqual(town.addresses.len, seen.count());
    random.shuffle(model.Address, before);
    try arrange(model.Address, t.allocator, before, .none);
    for (town.addresses, before) |expected, address| try t.expectEqual(expected, address);
    try t.expectError(error.DeadlineExceeded, arrange(model.Address, t.allocator, before, .fromNow(0)));
}
