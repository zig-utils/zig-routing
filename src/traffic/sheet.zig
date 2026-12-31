//! What feeds say about stretches of streets, gathered into one live record
//! for each street. A location of a feed begins and ends anywhere, and more
//! than one of them may lie on a street.
const std = @import("std");
const io = @import("../infra/io.zig");
const live = @import("live.zig");
const EdgeId = @import("../graph/format.zig").EdgeId;
const View = @import("../graph/reader.zig").View;
const Allocator = std.mem.Allocator;

/// A stretch shorter than this is the end of one on the next street, unless
/// it is half of its street.
const least_metres = 10;
/// The same for a closed road. It would close the whole street.
const least_closed_metres = 30;
const full = 255;

pub const State = struct {
    /// Null if the feed does not know it.
    kph: ?f32 = null,
    closed: bool = false,
    /// From 0, a free road, to 1.
    congestion: ?f32 = null,
};

pub const Update = struct {
    edge: EdgeId,
    record: live.Record,
    /// Null if the feed does not tell the time.
    observed_at: ?u64,
};

const Stretch = struct { begin: u8, end: u8, state: State };

const Entry = struct {
    /// In their order, without overlaps.
    stretches: std.ArrayList(Stretch) = .empty,
    observed_at: ?u64 = null,

    fn put(self: *Entry, a: Allocator, new: Stretch) !void {
        var kept: std.ArrayList(Stretch) = .empty;
        for (self.stretches.items) |old| {
            if (old.begin < new.begin) try kept.append(a, .{ .begin = old.begin, .end = @min(old.end, new.begin), .state = old.state });
            if (old.end > new.end) try kept.append(a, .{ .begin = @max(old.begin, new.end), .end = old.end, .state = old.state });
        }
        try kept.append(a, new);
        std.mem.sortUnstable(Stretch, kept.items, {}, order);
        self.stretches = kept;
    }

    /// `own` is the speed of the street where no feed knows better.
    fn record(self: *const Entry, a: Allocator, own: f32) !live.Record {
        var parts: std.ArrayList(Stretch) = .empty;
        var at: u8 = 0;
        for (self.stretches.items) |stretch| {
            if (stretch.begin > at) try parts.append(a, .{ .begin = at, .end = stretch.begin, .state = .{} });
            try parts.append(a, stretch);
            at = stretch.end;
        }
        if (at < full) try parts.append(a, .{ .begin = at, .end = full, .state = .{} });
        // A record has room for three parts. The shortest pair becomes one.
        while (parts.items.len > 3) {
            var least: usize = 0;
            for (1..parts.items.len - 1) |i| {
                if (parts.items[i + 1].end - parts.items[i].begin < parts.items[least + 1].end - parts.items[least].begin) least = i;
            }
            parts.items[least] = joined(parts.items[least], parts.items[least + 1], own);
            _ = parts.orderedRemove(least + 1);
        }
        var out: live.Record = .{ .breakpoint1 = parts.items[0].end };
        if (parts.items.len > 1) out.breakpoint2 = parts.items[1].end;
        inline for (.{ "speed1", "speed2", "speed3" }, .{ "congestion1", "congestion2", "congestion3" }, 0..) |speed, congestion, i| {
            if (i < parts.items.len) {
                @field(out, speed) = encode(parts.items[i].state);
                @field(out, congestion) = encodeCongestion(parts.items[i].state);
            }
        }
        var hours: f32 = 0;
        var closed = false;
        for (parts.items) |part| {
            closed = closed or part.state.closed;
            hours += @as(f32, @floatFromInt(part.end - part.begin)) / @max(1, part.state.kph orelse own);
        }
        out.overall = if (closed) 0 else encode(.{ .kph = full / hours });
        return out;
    }
};

/// The time that both take together stays the same.
fn joined(a: Stretch, b: Stretch, own: f32) Stretch {
    var hours: f32 = 0;
    for ([_]Stretch{ a, b }) |part| hours += @as(f32, @floatFromInt(part.end - part.begin)) / @max(1, part.state.kph orelse own);
    const length: f32 = @floatFromInt(b.end - a.begin);
    const known = a.state.kph != null or b.state.kph != null;
    return .{ .begin = a.begin, .end = b.end, .state = .{
        .kph = if (known) length / hours else null,
        .closed = a.state.closed or b.state.closed,
        .congestion = if (a.state.congestion == null) b.state.congestion else @max(a.state.congestion.?, b.state.congestion orelse 0),
    } };
}

/// In steps of 2 km/h. A record says 0 for a closed road, so a queue that
/// stands still gets the lowest speed above it.
fn encode(state: State) u7 {
    if (state.closed) return 0;
    const kph = state.kph orelse return live.unknown_speed;
    return @intFromFloat(@round(std.math.clamp(kph / 2, 1, live.unknown_speed - 1)));
}

fn encodeCongestion(state: State) u6 {
    if (state.closed) return live.max_congestion;
    const share = state.congestion orelse return live.unknown_congestion;
    // 63 would say that it is closed.
    return @intFromFloat(@round(1 + std.math.clamp(share, 0, 1) * (live.max_congestion - 2)));
}

pub const Sheet = struct {
    a: Allocator,
    streets: std.AutoArrayHashMapUnmanaged(EdgeId, Entry) = .empty,

    /// `begin` and `end` are shares of the street. Where stretches overlap,
    /// the later one counts.
    pub fn add(self: *Sheet, view: *const View, edge: EdgeId, begin: f32, end: f32, state: State, observed_at: ?u64) !void {
        if (state.kph == null and !state.closed) return;
        const length: f32 = @floatFromInt((try view.edge(edge)).geom.len_m);
        const least: f32 = if (state.closed) least_closed_metres else least_metres;
        if ((end - begin) * length < @min(least, length / 2)) return;
        const first: u8 = @intFromFloat(@round(std.math.clamp(begin, 0, 1) * full));
        const last: u8 = @intFromFloat(@round(std.math.clamp(end, 0, 1) * full));
        if (last <= first) return;
        const known = try self.streets.getOrPut(self.a, edge);
        if (!known.found_existing) known.value_ptr.* = .{};
        const entry = known.value_ptr;
        // The oldest of them decides when the street is unknown again.
        if (observed_at) |time| entry.observed_at = @min(entry.observed_at orelse time, time);
        try entry.put(self.a, .{ .begin = first, .end = last, .state = state });
    }

    pub fn updates(self: *Sheet, view: *const View, deadline: io.Deadline) ![]const Update {
        const out = try self.a.alloc(Update, self.streets.count());
        for (out, self.streets.keys(), self.streets.values(), 0..) |*update, edge, *entry, i| {
            if (i % 1024 == 0 and deadline.expired()) return error.DeadlineExceeded;
            const own: f32 = @floatFromInt((try view.edge(edge)).speed[0]);
            update.* = .{ .edge = edge, .record = try entry.record(self.a, own), .observed_at = entry.observed_at };
        }
        return out;
    }
};

fn order(_: void, a: Stretch, b: Stretch) bool {
    return a.begin < b.begin;
}

const testing = std.testing;

fn recordOf(a: Allocator, stretches: []const Stretch, own: f32) !live.Record {
    var entry: Entry = .{};
    for (stretches) |stretch| try entry.put(a, stretch);
    return entry.record(a, own);
}

test "one speed for a whole street" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const record = try recordOf(arena.allocator(), &.{.{ .begin = 0, .end = 255, .state = .{ .kph = 47 } }}, 50);
    try testing.expectEqual(48, record.overallKph());
    try testing.expectEqual(48, record.subsegmentKph(.first));
    try testing.expectEqual(255, record.breakpoint1);
    try testing.expect(!record.closed());
}

test "a jam on a part of a street" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Half of the way at 10 km/h and half at 50 takes as long as 16.7 km/h.
    const record = try recordOf(a, &.{.{ .begin = 64, .end = 191, .state = .{ .kph = 10, .congestion = 1 } }}, 50);
    try testing.expectEqual(16, record.overallKph());
    try testing.expectEqual(live.unknown_speed, record.speed1);
    try testing.expectEqual(10, record.subsegmentKph(.second));
    try testing.expectEqual(live.unknown_speed, record.speed3);
    try testing.expectEqual(64, record.breakpoint1);
    try testing.expectEqual(191, record.breakpoint2);
    // As bad as it gets, but nobody closed it.
    try testing.expectEqual(live.max_congestion - 1, record.congestion2);
    try testing.expect(!record.subsegmentClosed(.second));
    // A queue that stands still is not a closed road either.
    try testing.expect(!(try recordOf(a, &.{.{ .begin = 0, .end = 255, .state = .{ .kph = 0 } }}, 50)).closed());
    const closed = try recordOf(a, &.{.{ .begin = 0, .end = 100, .state = .{ .closed = true } }}, 50);
    try testing.expect(closed.closed() and closed.subsegmentClosed(.first) and !closed.subsegmentClosed(.second));
}

test "a later stretch covers an earlier one, and five parts become three" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const covered = try recordOf(a, &.{
        .{ .begin = 0, .end = 255, .state = .{ .kph = 80 } },
        .{ .begin = 100, .end = 200, .state = .{ .kph = 20 } },
    }, 50);
    try testing.expectEqual(80, covered.subsegmentKph(.first));
    try testing.expectEqual(20, covered.subsegmentKph(.second));
    try testing.expectEqual(80, covered.subsegmentKph(.third));
    const many = try recordOf(a, &.{
        .{ .begin = 0, .end = 100, .state = .{ .kph = 80 } },
        .{ .begin = 100, .end = 110, .state = .{ .kph = 20 } },
        .{ .begin = 110, .end = 120, .state = .{ .kph = 40 } },
        .{ .begin = 120, .end = 130, .state = .{ .kph = 20 } },
        .{ .begin = 130, .end = 255, .state = .{ .kph = 60 } },
    }, 50);
    try testing.expectEqual(100, many.breakpoint1);
    try testing.expectEqual(130, many.breakpoint2);
    // 10 at 20, 10 at 40 and 10 at 20 take as long as 30 at 24.
    try testing.expectEqual(24, many.subsegmentKph(.second));
    try testing.expectEqual(60, many.subsegmentKph(.third));
}
