//! The server's log, one JSON object a line.
//!
//! A worker puts its lines into a ring of its own and never waits. A thread
//! takes them out and writes them. When the destination takes no more, the
//! rings fill up, and lines that no longer fit are counted and dropped.
//!
//! Lines name the action, the status, sizes and times of a request. They have
//! nothing of its locations or its client.

const std = @import("std");
const builtin = @import("builtin");
const io = @import("../infra/io.zig");
const metrics = @import("metrics.zig");
const Level = std.log.Level;
const Writer = std.Io.Writer;

/// A pipe takes this much at once if it takes anything (PIPE_BUF).
const most_written = if (builtin.os.tag == .linux) 4096 else 512;
const most_line = 512;
const lines_kept = 512;

const Line = struct {
    len: u16 = 0,
    bytes: [most_line]u8 = undefined,
};

/// One thread puts lines in and another takes them out.
const Ring = struct {
    /// Lines ever put in, and ever taken out.
    put: std.atomic.Value(usize) align(std.atomic.cache_line) = .init(0),
    taken: std.atomic.Value(usize) align(std.atomic.cache_line) = .init(0),
    lines: []Line = &.{},

    fn free(self: *Ring) ?*Line {
        const at = self.put.raw;
        if (at -% self.taken.load(.acquire) == self.lines.len) return null;
        return &self.lines[at % self.lines.len];
    }

    fn push(self: *Ring) void {
        self.put.store(self.put.raw +% 1, .release);
    }

    fn first(self: *Ring) ?*const Line {
        const at = self.taken.raw;
        if (at == self.put.load(.acquire)) return null;
        return &self.lines[at % self.lines.len];
    }

    fn pop(self: *Ring) void {
        self.taken.store(self.taken.raw +% 1, .release);
    }
};

pub const Options = struct {
    /// "stdout", "stderr" or a file that lines are added to.
    destination: []const u8 = "stderr",
    level: Level = .info,
    /// Write a line for this share of the requests, and for every one that
    /// the server failed. Zero writes none.
    requests: f32 = 0,
};

pub const Log = struct {
    gpa: std.mem.Allocator,
    file: io.File,
    owned: bool,
    level: Level,
    requests: f32,
    /// One for each worker, and the last for all other threads.
    rings: []Ring,
    lines: []Line,
    /// Held by a thread that writes to the last ring.
    shared: std.atomic.Value(bool) = .init(false),
    dropped: std.atomic.Value(u64) = .init(0),
    stopping: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    pub fn init(gpa: std.mem.Allocator, workers: usize, options: Options) !Log {
        const named = std.mem.eql(u8, options.destination, "stdout") or std.mem.eql(u8, options.destination, "stderr");
        const file: io.File = if (!named)
            try io.File.open(options.destination, .append)
        else if (std.mem.eql(u8, options.destination, "stdout")) .stdout else .stderr;
        errdefer if (!named) file.close();
        return over(gpa, workers, options, file, !named);
    }

    /// For tests, which read what is written to `file`.
    pub fn over(gpa: std.mem.Allocator, workers: usize, options: Options, file: io.File, owned: bool) !Log {
        const rings = try gpa.alloc(Ring, workers + 1);
        errdefer gpa.free(rings);
        const lines = try gpa.alloc(Line, rings.len * lines_kept);
        for (rings, 0..) |*ring, i| ring.* = .{ .lines = lines[i * lines_kept ..][0..lines_kept] };
        return .{ .gpa = gpa, .file = file, .owned = owned, .level = options.level, .requests = options.requests, .rings = rings, .lines = lines };
    }

    pub fn start(self: *Log) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    /// Writes what is left, for at most a second.
    pub fn deinit(self: *Log) void {
        self.stopping.store(true, .release);
        if (self.thread) |thread| thread.join();
        if (self.owned) self.file.close();
        self.gpa.free(self.lines);
        self.gpa.free(self.rings);
        self.* = undefined;
    }

    fn enabled(self: *const Log, level: Level) bool {
        return @backingInt(level) <= @backingInt(self.level);
    }

    /// Called by worker `worker` for its `nth` request.
    pub fn request(self: *Log, worker: usize, nth: u64, action: []const u8, record: *const metrics.Record, status: u16, bytes: u64, took_ns: u64) void {
        const failed = status >= 500;
        if (self.requests <= 0 or !self.enabled(if (failed) .err else .info)) return;
        if (!failed and !sampled(nth, self.requests)) return;
        const ring = &self.rings[worker];
        const line = ring.free() orelse return self.drop();
        var w: Writer = .fixed(&line.bytes);
        writeRequest(&w, worker, action, record, status, bytes, took_ns) catch return self.drop();
        line.len = @intCast(w.end);
        ring.push();
    }

    /// From any thread. Long messages are cut off.
    pub fn message(self: *Log, level: Level, text: []const u8) void {
        if (!self.enabled(level)) return;
        for (0..1000) |_| {
            if (!self.shared.swap(true, .acquire)) break;
            std.atomic.spinLoopHint();
        } else return self.drop();
        defer self.shared.store(false, .release);
        const ring = &self.rings[self.rings.len - 1];
        const line = ring.free() orelse return self.drop();
        // The end of the line always fits.
        const tail = "\"}\n";
        var w: Writer = .fixed(line.bytes[0 .. most_line - tail.len]);
        writeStart(&w, level) catch unreachable;
        w.writeAll(",\"message\":\"") catch unreachable;
        for (text) |byte| {
            const end = w.end;
            writeEscaped(&w, byte) catch {
                w.end = end;
                break;
            };
        }
        // A character of several bytes is not cut in two.
        while (!std.unicode.utf8ValidateSlice(line.bytes[0..w.end])) w.end -= 1;
        @memcpy(line.bytes[w.end..][0..tail.len], tail);
        line.len = @intCast(w.end + tail.len);
        ring.push();
    }

    noinline fn drop(self: *Log) void {
        _ = self.dropped.fetchAdd(1, .monotonic);
    }

    fn run(self: *Log) void {
        var buffer: [most_written]u8 = undefined;
        var last: ?io.Deadline = null;
        // Short while there are lines, so that busy workers do not fill their rings.
        var idle_ms: u32 = 1;
        while (true) {
            const stopping = self.stopping.load(.acquire);
            if (stopping and last == null) last = .fromNowMs(1000);
            var len: usize = 0;
            var lines: u64 = 0;
            for (self.rings) |*ring| while (ring.first()) |line| {
                if (len + line.len > buffer.len) break;
                @memcpy(buffer[len..][0..line.len], line.bytes[0..line.len]);
                len += line.len;
                lines += 1;
                ring.pop();
            };
            if (len == 0) {
                if (stopping) return;
                io.sleepMs(idle_ms);
                idle_ms = @min(20, 2 * idle_ms);
                continue;
            }
            idle_ms = 1;
            while (!self.file.writable(100)) {
                if (last == null and self.stopping.load(.acquire)) last = .fromNowMs(1000);
                if (last) |deadline| if (deadline.expired()) {
                    _ = self.dropped.fetchAdd(lines, .monotonic);
                    return;
                };
            }
            // A full disk or a closed pipe loses the lines, not the server.
            self.file.writeAll(buffer[0..len]) catch {
                _ = self.dropped.fetchAdd(lines, .monotonic);
            };
        }
    }
};

/// Whether the `nth` of evenly picked requests is in a share of them.
fn sampled(nth: u64, share: f32) bool {
    if (share >= 1) return true;
    const n: f64 = @floatFromInt(nth);
    return @floor((n + 1) * share) > @floor(n * share);
}

fn writeStart(w: *Writer, level: Level) Writer.Error!void {
    const ns = @max(0, io.wallNs());
    const at: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@divFloor(ns, std.time.ns_per_s)) };
    const year = at.getEpochDay().calculateYearDay();
    const month = year.calculateMonthDay();
    const day = at.getDaySeconds();
    try w.print("{{\"time\":\"{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z\",\"level\":\"{s}\"", .{
        year.year,                                                                      month.month.numeric(), month.day_index + 1, day.getHoursIntoDay(), day.getMinutesIntoHour(), day.getSecondsIntoMinute(),
        @as(u64, @intCast(@divFloor(@mod(ns, std.time.ns_per_s), std.time.ns_per_ms))), name(level),
    });
}

fn writeRequest(w: *Writer, worker: usize, action: []const u8, record: *const metrics.Record, status: u16, bytes: u64, took_ns: u64) Writer.Error!void {
    try writeStart(w, if (status >= 500) .err else .info);
    try w.print(",\"worker\":{d},\"action\":\"{s}\",\"status\":{d},\"bytes\":{d},\"ms\":", .{ worker, action, status, bytes });
    try writeMs(w, took_ns);
    for (std.enums.values(metrics.Phase), record.phase_ns) |phase, ns| if (ns != 0) {
        try w.print(",\"{t}_ms\":", .{phase});
        try writeMs(w, ns);
    };
    if (record.guide != .none) try w.print(",\"guide\":\"{t}\"", .{record.guide});
    if (record.cached) try w.writeAll(",\"cached\":true");
    try w.writeAll("}\n");
}

fn writeMs(w: *Writer, ns: u64) Writer.Error!void {
    const us = ns / std.time.ns_per_us;
    try w.print("{d}.{d:0>3}", .{ us / 1000, us % 1000 });
}

fn writeEscaped(w: *Writer, byte: u8) Writer.Error!void {
    switch (byte) {
        '"', '\\' => try w.writeAll(&.{ '\\', byte }),
        '\n' => try w.writeAll("\\n"),
        0...9, 11...31 => try w.print("\\u{x:0>4}", .{byte}),
        else => try w.writeByte(byte),
    }
}

/// Where `write` sends messages while a server runs.
pub var active: std.atomic.Value(?*Log) = .init(null);
/// For messages while none is active.
pub var threshold: Level = .info;

/// For `std.Options.logFn`.
pub fn write(comptime level: Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    var text: [4096]u8 = undefined;
    var w: Writer = .fixed(&text);
    w.print(if (scope == .default) format else "(" ++ @tagName(scope) ++ ") " ++ format, args) catch {};
    send(level, text[0..w.end]);
}

/// Apart from `write`, which is compiled for every format.
noinline fn send(level: Level, text: []const u8) void {
    if (active.load(.acquire)) |log| return log.message(level, text);
    if (@backingInt(level) <= @backingInt(threshold)) std.debug.print("{s}: {s}\n", .{ name(level), text });
}

fn name(level: Level) []const u8 {
    return switch (level) {
        .err => "error",
        .warn => "warning",
        .info => "info",
        .debug => "debug",
    };
}

const testing = std.testing;

test "a stalled destination loses lines and holds up nobody" {
    const pipe = try io.Pipe.open();
    defer pipe.read.close();
    var log: Log = try .over(testing.allocator, 2, .{ .requests = 1 }, pipe.write, true);
    try log.start();
    var record: metrics.Record = .{ .guide = .tables };
    record.phase_ns[@backingInt(metrics.Phase.search)] = 1_234_567;
    // Nobody reads. More lines than the pipe and the ring can hold.
    const total = 20 * lines_kept;
    var slowest: u64 = 0;
    for (0..total) |i| {
        const timer = io.Timer.start();
        log.request(1, i, "route", &record, 200, 5000, 7_890_123);
        slowest = @max(slowest, timer.read());
    }
    const dropped = log.dropped.load(.monotonic);
    try testing.expect(dropped > 0 and dropped < total);
    try testing.expect(slowest < std.time.ns_per_s);

    // What was kept arrives in whole lines once somebody reads.
    var reader: Drain = .{ .file = pipe.read };
    const thread = try std.Thread.spawn(.{}, Drain.run, .{&reader});
    log.deinit();
    thread.join();
    try testing.expectEqual(total - dropped, reader.lines);
    try testing.expect(!reader.broken);
}

const Drain = struct {
    file: io.File,
    lines: usize = 0,
    broken: bool = false,

    fn run(self: *Drain) void {
        var storage: [2 * most_line]u8 = undefined;
        var held: usize = 0;
        while (true) {
            const n = self.file.read(storage[held..]) catch return;
            if (n == 0) break;
            held += n;
            while (std.mem.indexOfScalar(u8, storage[0..held], '\n')) |end| {
                const line = storage[0..end];
                self.broken = self.broken or !std.mem.startsWith(u8, line, "{\"time\":\"20") or !std.mem.endsWith(u8, line, ",\"search_ms\":1.234,\"guide\":\"tables\"}");
                self.lines += 1;
                std.mem.copyForwards(u8, storage[0 .. held - end - 1], storage[end + 1 .. held]);
                held -= end + 1;
            }
        }
        self.broken = self.broken or held != 0;
    }
};

test "log lines are JSON, filtered by level and sampled" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const pipe = try io.Pipe.open();
    defer pipe.read.close();
    var log: Log = try .over(testing.allocator, 1, .{ .requests = 0.25, .level = .warn }, pipe.write, true);
    // Below the level: only what the server failed, whatever the share.
    for (0..8) |i| log.request(0, i, "route", &.{}, if (i == 1) 504 else 200, 0, 0);
    log.message(.info, "not this");
    log.message(.warn, "a \"quoted\"\n\x01");
    var long: [800]u8 = undefined;
    for (0..400) |i| long[2 * i ..][0..2].* = "\u{e9}".*;
    log.message(.err, &long);
    log.level = .info;
    for (0..8) |i| log.request(0, i, "isochrone", &.{}, 200, 12, 1_000_000);
    try log.start();
    log.deinit();
    var bytes: [8192]u8 = undefined;
    var len: usize = 0;
    while (true) {
        const n = try pipe.read.read(bytes[len..]);
        if (n == 0) break;
        len += n;
    }
    var texts: std.ArrayList([]const u8) = .empty;
    var actions: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, bytes[0..len], '\n');
    while (lines.next()) |line| {
        errdefer std.debug.print("{s}\n", .{line});
        const root = (try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{})).object;
        try testing.expectEqual("2026-01-01T00:00:00.000Z".len, root.get("time").?.string.len);
        if (root.get("message")) |text| try texts.append(a, text.string);
        if (root.get("action")) |action| try actions.append(a, action.string);
    }
    try testing.expectEqual(2, texts.items.len);
    try testing.expectEqualStrings("a \"quoted\"\n\x01", texts.items[0]);
    try testing.expect(texts.items[1].len > 300 and std.mem.startsWith(u8, texts.items[1], "\u{e9}\u{e9}"));
    // One failure, and a quarter of eight.
    try testing.expectEqual(3, actions.items.len);
    try testing.expectEqualStrings("route", actions.items[0]);
    try testing.expectEqualStrings("isochrone", actions.items[2]);
}
