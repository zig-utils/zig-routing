//! For each edge the fastest that a car can be on it at any time, from the
//! usual speeds, the predicted ones and the live ones that were seen so far.
//! Metrics made from these are much closer to what a route costs among live
//! speeds than those that allow for any speed that may ever arrive.
//!
//! A limit is only ever raised. A metric that was made from lower ones has
//! another key, so nobody takes it for the new limits, and one that is being
//! made while a limit is raised only gets a lower bound.
const std = @import("std");
const io = @import("../infra/io.zig");
const speed = @import("../graph/speed.zig");
const format = @import("../graph/format.zig");
const live = @import("live.zig");
const predicted = @import("predicted.zig");
const codec = @import("predicted_codec.zig");

/// No update of a feed has this number, see `live.Header.sequence`.
const never: u64 = 1;

pub const Limits = struct {
    gpa: std.mem.Allocator,
    kph: []u8,
    /// Of all limits. Written before `sequence`.
    hash: std.atomic.Value(u64),
    /// The update of the live speeds that the limits hold for.
    sequence: std.atomic.Value(u64) = .init(never),
    /// Limits were raised that the hash does not have yet.
    raised: bool = false,

    pub fn init(gpa: std.mem.Allocator, edges: []const format.EdgeHot, forecasts: ?predicted.View) !Limits {
        const kph = try gpa.alloc(u8, edges.len);
        for (edges, kph, 0..) |edge, *limit, i| limit.* = without(edge, @fromBackingInt(@as(u32, @intCast(i))), forecasts);
        return .{ .gpa = gpa, .kph = kph, .hash = .init(hashOf(kph)) };
    }

    pub fn deinit(self: *Limits) void {
        self.gpa.free(self.kph);
        self.* = undefined;
    }

    /// The limit of an edge with no live speed.
    pub fn without(edge: format.EdgeHot, id: format.EdgeId, forecasts: ?predicted.View) u8 {
        const overlay = forecasts orelse return speed.staticBound(edge);
        const usual = speed.staticBound(overlay.applyStatic(id, edge));
        const entry = overlay.entry(id) orelse return usual;
        const profile = overlay.profile(entry) orelse return usual;
        // `speed.resolve` rounds a predicted speed to the nearest whole one
        // and ignores those above what a car can drive.
        const peak = @ceil(codec.greatest(&profile.coefficients) + 0.5);
        return @max(usual, @as(u8, @intFromFloat(@min(peak, speed.max_traffic_kph))));
    }

    /// Look at the live speeds, if there are new ones. One caller at a time.
    pub fn follow(self: *Limits, speeds: live.View) void {
        const sequence = @atomicLoad(u64, &speeds.header.sequence, .seq_cst);
        if (sequence & 1 != 0 or sequence == self.sequence.load(.monotonic)) return;
        for (speeds.blocks, 0..) |block, i| {
            var left = block.mask;
            var row = block.first;
            while (left != 0) : (row += 1) {
                const edge = i * 64 + @ctz(left);
                left &= left - 1;
                const record = speeds.load(@fromBackingInt(row)) orelse continue;
                if (!record.validSpeed()) continue;
                const kph = record.overallKph();
                if (kph <= self.kph[edge]) continue;
                // A little more, so that the next updates raise few of them.
                @atomicStore(u8, &self.kph[edge], @min(speed.max_traffic_kph, kph +| kph / 8), .monotonic);
                self.raised = true;
            }
        }
        // Another update has begun, so some of its speeds may be missing.
        if (@atomicLoad(u64, &speeds.header.sequence, .seq_cst) != sequence) return;
        if (self.raised) {
            self.hash.store(hashOf(self.kph), .monotonic);
            self.raised = false;
        }
        self.sequence.store(sequence, .release);
    }

    /// The limits, unless the live speeds have changed since the last look.
    pub fn known(self: *const Limits, speeds: ?live.View) ?speed.Known {
        if (speeds) |view| {
            const sequence = self.sequence.load(.acquire);
            if (@atomicLoad(u64, &view.header.sequence, .seq_cst) != sequence) return null;
        }
        return .{ .kph = self.kph, .hash = self.hash.load(.monotonic) };
    }

    fn hashOf(kph: []const u8) u64 {
        return std.hash.XxHash3.hash(0, kph);
    }
};

const testing = std.testing;

const Feed = struct {
    header: live.Header = .{ .dataset_uuid = @splat(0), .version = 1, .edge_count = 70, .record_count = 3 },
    blocks: [2]live.RankBlock = .{ .{ .mask = 0b1001, .first = 0 }, .{ .mask = 0b10, .first = 2 } },
    records: [3]u64 = @splat(@bitCast(live.Record.unknown)),

    fn view(self: *const Feed) live.View {
        return .{ .header = &self.header, .blocks = &self.blocks, .records = &self.records };
    }

    fn tell(self: *Feed, row: usize, kph: u8) void {
        self.records[row] = @bitCast(live.Record{ .overall = @intCast(kph / 2), .speed1 = @intCast(kph / 2), .breakpoint1 = 255 });
    }
};

test "limits follow the live speeds and only go up" {
    var edges: [70]format.EdgeHot = @splat(.{
        .head = 0,
        .geom = .{ .len_m = 100, .grade = 6, .curvature = 0 },
        .cls = .{ .class_id = 0, .local = 0, .opp_local = 0, .cold_checks = 0, .pred_speed = 0 },
        .speed = .{ 40, 60, 30, 20 },
    });
    edges[3].speed = .{ 0, 0, 0, 0 };
    var limits: Limits = try .init(testing.allocator, &edges, null);
    defer limits.deinit();
    var feed: Feed = .{};
    const usual = limits.known(null).?;
    try testing.expectEqual(60, usual.kph[0]);
    try testing.expectEqual(0, usual.kph[3]);
    // Nobody has looked at this feed yet.
    try testing.expectEqual(null, limits.known(feed.view()));
    limits.follow(feed.view());
    try testing.expectEqual(usual.hash, limits.known(feed.view()).?.hash);

    // Slower than usual changes nothing.
    feed.tell(0, 20);
    feed.header.sequence = 2;
    try testing.expectEqual(null, limits.known(feed.view()));
    limits.follow(feed.view());
    try testing.expectEqual(usual.hash, limits.known(feed.view()).?.hash);

    // An update that is under way is left for later.
    feed.tell(1, 48);
    feed.tell(2, 80);
    feed.header.sequence = 3;
    limits.follow(feed.view());
    try testing.expectEqual(null, limits.known(feed.view()));
    try testing.expectEqual(0, limits.kph[3]);
    feed.header.sequence = 4;
    limits.follow(feed.view());
    const raised = limits.known(feed.view()).?;
    try testing.expectEqual(54, raised.kph[3]);
    try testing.expectEqual(90, raised.kph[65]);
    try testing.expectEqual(60, raised.kph[0]);
    try testing.expect(raised.hash != usual.hash);

    // Within what was added on top, and back down.
    feed.tell(2, 88);
    feed.header.sequence = 6;
    limits.follow(feed.view());
    try testing.expectEqual(raised.hash, limits.known(feed.view()).?.hash);
    feed.tell(2, 10);
    feed.header.sequence = 8;
    limits.follow(feed.view());
    try testing.expectEqual(90, limits.known(feed.view()).?.kph[65]);
}
