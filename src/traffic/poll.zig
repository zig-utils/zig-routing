//! Asks speed feeds again and again, and writes what they say to the live
//! overlay. A feed that fails is asked less often, and the others go on.
const std = @import("std");
const io = @import("../infra/io.zig");
const download = @import("../build/download.zig");
const adapter = @import("adapter.zig");
const feed = @import("feed.zig");
const gtfs = @import("gtfs_realtime.zig");
const keys = @import("../graph/edge_keys.zig");
const openlr = @import("openlr.zig");
const openlr_match = @import("openlr_match.zig");
const sheet = @import("sheet.zig");
const tracks = @import("tracks.zig");
const View = @import("../graph/reader.zig").View;
const Allocator = std.mem.Allocator;

/// The clock of a feed may be ahead of ours by this much.
const clock_slack_s = 120;
/// A feed that keeps failing is still asked this often, unless it is slower anyway.
const longest_pause_ms = 15 * std.time.ms_per_min;
const longest_wish_s = 24 * std.time.s_per_hour;
/// Lines that a feed is remembered to have. It says the same ones each time.
const most_known_lines = 500_000;
const most_examples = 5;

pub const Feed = struct {
    name: []const u8,
    /// HTTP(S), or the path of a file that something else writes.
    url: []const u8,
    /// `${NAME}` in a value stands for that environment variable.
    headers: []const std.http.Header = &.{},
    /// What the licence wants to be said, and which one it is. Both are
    /// needed: nobody should have to look for them later.
    attribution: []const u8,
    licence: []const u8,
    /// The pause between two requests, which is also the most often that the feed is asked.
    every_s: u32 = 60,
    timeout_s: u32 = 30,
    max_megabytes: u32 = 64,
    layout: adapter.Layout,
    /// Where the traces of vehicles are added, for GTFS-realtime.
    traces: ?[]const u8 = null,
    /// `stops.txt` of the timetable, for the trips that say when they were where.
    stops: ?[]const u8 = null,

    fn check(self: *const Feed) !void {
        if (self.name.len == 0 or self.url.len == 0 or self.attribution.len == 0 or self.licence.len == 0) return error.InvalidFeedConfig;
        if (self.every_s == 0 or self.timeout_s == 0 or self.max_megabytes == 0) return error.InvalidFeedConfig;
        try self.layout.check();
        if ((self.layout.format == .gtfs_realtime) != (self.traces != null)) return error.InvalidFeedConfig;
        if (self.stops != null and self.traces == null) return error.InvalidFeedConfig;
    }
};

pub const Config = struct {
    feeds: []const Feed,

    /// Everything is allocated in `a`, an arena. `env` gives the value of a
    /// variable with `get(name)`, or null.
    pub fn parse(a: Allocator, text: []const u8, env: anytype) !Config {
        const raw = std.json.parseFromSliceLeaky(Config, a, text, .{ .allocate = .alloc_always }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidFeedConfig;
        if (raw.feeds.len == 0) return error.InvalidFeedConfig;
        const feeds = try a.dupe(Feed, raw.feeds);
        for (feeds, 0..) |*one, i| {
            try one.check();
            for (feeds[0..i]) |other| if (std.mem.eql(u8, one.name, other.name)) return error.InvalidFeedConfig;
            const headers = try a.dupe(std.http.Header, one.headers);
            for (headers) |*header| header.value = try expand(a, header.value, env);
            one.headers = headers;
        }
        return .{ .feeds = feeds };
    }
};

fn expand(a: Allocator, text: []const u8, env: anytype) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = text;
    while (std.mem.indexOf(u8, rest, "${")) |begin| {
        const end = std.mem.indexOfScalarPos(u8, rest, begin, '}') orelse return error.InvalidFeedConfig;
        try out.appendSlice(a, rest[0..begin]);
        try out.appendSlice(a, env.get(rest[begin + 2 .. end]) orelse return error.MissingFeedVariable);
        rest = rest[end + 1 ..];
    }
    try out.appendSlice(a, rest);
    return out.items;
}

/// When to ask a feed the next time.
pub const Schedule = struct {
    every_ms: u64,
    next_ms: u64 = 0,
    failures: u32 = 0,

    /// `wish_s` is how long the server wants to be left alone. `chance` is any
    /// number: feeds that failed together do not come back together.
    fn plan(self: *Schedule, now_ms: u64, failed: bool, wish_s: ?u32, chance: u64) void {
        self.failures = if (failed) self.failures +| 1 else 0;
        var pause = self.every_ms;
        if (failed) {
            const longer = self.every_ms *| (@as(u64, 1) << @intCast(@min(self.failures - 1, 20)));
            pause = @max(self.every_ms, @min(longer, longest_pause_ms));
            pause += chance % (pause / 4 + 1);
        }
        if (wish_s) |seconds| pause = @max(pause, @as(u64, @min(seconds, longest_wish_s)) * std.time.ms_per_s);
        self.next_ms = now_ms +| pause;
    }
};

/// What one round of a feed came to. Written as a line of JSON.
pub const Report = struct {
    feed: []const u8,
    at: u64,
    result: enum { fresh, unchanged, failed } = .fresh,
    failure: ?[]const u8 = null,
    rows: usize = 0,
    invalid: usize = 0,
    matched: usize = 0,
    unmatched: Unmatched = .{},
    /// Of the rows with a location that can be read.
    match_rate: ?f64 = null,
    /// Some that were not found, to look at.
    examples: []const []const u8 = &.{},
    streets: usize = 0,
    applied: usize = 0,
    older_observations: usize = 0,
    not_drivable: usize = 0,
    traces: tracks.Counts = .{},
    failures_in_a_row: u32 = 0,
    next_in_s: u64 = 0,

    pub const Unmatched = struct {
        unknown_key: usize = 0,
        invalid_code: usize = 0,
        no_street: usize = 0,
        no_way: usize = 0,
        doubtful: usize = 0,
        empty: usize = 0,

        pub fn total(self: Unmatched) usize {
            var sum: usize = 0;
            inline for (comptime std.meta.fieldNames(Unmatched)) |name| sum += @field(self, name);
            return sum;
        }

        fn count(self: *Unmatched, failure: openlr_match.Failure) void {
            switch (failure) {
                inline else => |tag| @field(self, @tagName(tag)) += 1,
            }
        }
    };
};

/// How a document is fetched, so that tests can stand in for the network.
pub const Fetcher = struct {
    context: *anyopaque,
    get: *const fn (context: *anyopaque, a: Allocator, one: *const Feed, ask: *const download.Ask, told: *download.Told) anyerror!?[]const u8,

    pub const network: Fetcher = .{ .context = undefined, .get = fetch };

    fn fetch(_: *anyopaque, a: Allocator, one: *const Feed, ask: *const download.Ask, told: *download.Told) anyerror!?[]const u8 {
        const most = @as(u64, one.max_megabytes) * 1024 * 1024;
        if (std.mem.indexOf(u8, one.url, "://") == null) {
            const file = try io.File.open(one.url, .read_only);
            defer file.close();
            const size = try file.size();
            if (size > most) return error.FeedTooLarge;
            const body = try a.alloc(u8, @intCast(size));
            try file.preadAll(body, 0);
            return body;
        }
        const time = @as(u64, one.timeout_s) * std.time.ms_per_s;
        return download.fetchDocument(a, one.url, ask, told, .{ .deadline = .fromNowMs(time), .idle_ms = time, .max_bytes = most });
    }
};

/// What all feeds share.
pub const Shared = struct {
    view: *const View,
    feeder: *feed.Feeder,
    options: openlr_match.Options = .{},
    /// Of the feeder.
    mutex: io.Mutex = .{},

    pub fn expire(self: *Shared, now: u64, deadline: io.Deadline) !usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.feeder.expire(now, deadline);
    }
};

pub const Source = struct {
    gpa: Allocator,
    feed: *const Feed,
    schedule: Schedule,
    random: std.Random.DefaultPrng,
    /// What the server said about the last document that was taken.
    etag: std.ArrayList(u8) = .empty,
    modified: std.ArrayList(u8) = .empty,
    /// What that document said about our streets.
    updates: []const sheet.Update = &.{},
    lines: std.StringHashMapUnmanaged(openlr_match.Match) = .empty,
    lines_arena: std.heap.ArenaAllocator,
    vehicles: tracks.Tracks,
    stops: tracks.Stops = .{},
    stops_arena: std.heap.ArenaAllocator,

    pub fn open(gpa: Allocator, one: *const Feed, seed: u64, deadline: io.Deadline) !Source {
        var self: Source = .{
            .gpa = gpa,
            .feed = one,
            .schedule = .{ .every_ms = @as(u64, one.every_s) * std.time.ms_per_s },
            .random = .init(seed),
            .lines_arena = .init(gpa),
            .vehicles = .{ .gpa = gpa },
            .stops_arena = .init(gpa),
        };
        errdefer self.close();
        if (one.stops) |path| {
            const map = try io.Mapping.mapFile(path, .read_only);
            defer map.unmap();
            self.stops = try tracks.Stops.read(self.stops_arena.allocator(), map.bytes, deadline);
        }
        return self;
    }

    pub fn close(self: *Source) void {
        self.etag.deinit(self.gpa);
        self.modified.deinit(self.gpa);
        self.gpa.free(self.updates);
        self.lines.deinit(self.gpa);
        self.lines_arena.deinit();
        self.vehicles.deinit();
        self.stops_arena.deinit();
    }

    /// Forget what is about the graph, which another one replaces. The next
    /// turn asks for the whole document again.
    pub fn forget(self: *Source) void {
        self.etag.clearRetainingCapacity();
        self.modified.clearRetainingCapacity();
        self.gpa.free(self.updates);
        self.updates = &.{};
        self.lines.clearRetainingCapacity();
        _ = self.lines_arena.reset(.retain_capacity);
    }

    /// Asks once. A feed that cannot be had or read is no error but a report.
    /// `now` is the time of day and `now_ms` a clock that only goes on. The
    /// report is allocated in `a`, an arena, with everything else.
    pub fn turn(self: *Source, a: Allocator, shared: *Shared, fetcher: Fetcher, now: u64, now_ms: u64, deadline: io.Deadline) !Report {
        var report: Report = .{ .feed = self.feed.name, .at = now };
        var told: download.Told = .{ .a = a };
        self.take(a, shared, fetcher, &told, now, &report, deadline) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                report.result = .failed;
                report.failure = @errorName(err);
            },
        };
        self.schedule.plan(now_ms, report.result == .failed, told.retry_after_s, self.random.random().int(u64));
        report.failures_in_a_row = self.schedule.failures;
        report.next_in_s = (self.schedule.next_ms - now_ms) / std.time.ms_per_s;
        return report;
    }

    fn take(self: *Source, a: Allocator, shared: *Shared, fetcher: Fetcher, told: *download.Told, now: u64, report: *Report, deadline: io.Deadline) !void {
        const ask: download.Ask = .{
            .headers = self.feed.headers,
            .etag = if (self.etag.items.len == 0) null else self.etag.items,
            .modified = if (self.modified.items.len == 0) null else self.modified.items,
        };
        if (try fetcher.get(fetcher.context, a, self.feed, &ask, told)) |body| {
            if (self.feed.layout.format == .gtfs_realtime) {
                try self.follow(a, body, now, report, deadline);
            } else {
                const updates = try self.gpa.dupe(sheet.Update, try self.read(a, shared, body, now, report, deadline));
                self.gpa.free(self.updates);
                self.updates = updates;
            }
            // Only now: a document that could not be read has to come again.
            try keep(self.gpa, &self.etag, told.etag);
            try keep(self.gpa, &self.modified, told.modified);
        } else report.result = .unchanged;
        if (self.feed.layout.format == .gtfs_realtime) return;

        // Without a time of its own, a document that did not change is true again.
        shared.mutex.lock();
        defer shared.mutex.unlock();
        const applied = try shared.feeder.applyUpdates(self.updates, now, deadline);
        report.streets = self.updates.len;
        report.applied = applied.applied;
        report.older_observations = applied.older_observations;
        report.not_drivable = applied.not_drivable;
    }

    fn read(self: *Source, a: Allocator, shared: *Shared, body: []const u8, now: u64, report: *Report, deadline: io.Deadline) ![]const sheet.Update {
        var rows = try adapter.Reader.init(a, &self.feed.layout, body, deadline);
        var streets: sheet.Sheet = .{ .a = a };
        var examples: std.ArrayList([]const u8) = .empty;
        while (try rows.next(deadline)) |item| {
            report.rows += 1;
            const row = switch (item) {
                .row => |row| row,
                .invalid => {
                    report.invalid += 1;
                    continue;
                },
            };
            const observed_at: ?u64 = if (row.observed_at) |time| blk: {
                if (time > now +| clock_slack_s) {
                    report.invalid += 1;
                    continue;
                }
                break :blk @min(time, now);
            } else null;
            const pieces: []const openlr_match.Piece = switch (row.location) {
                .key => |key| if (try shared.feeder.index.find(key)) |edge| try a.dupe(openlr_match.Piece, &.{.{ .edge = edge }}) else missing: {
                    report.unmatched.unknown_key += 1;
                    if (examples.items.len < most_examples) try examples.append(a, try std.fmt.allocPrint(a, "{d},{d},{d}", .{ key.way_id, key.begin_node, key.end_node }));
                    break :missing &.{};
                },
                .openlr => |code| missing: {
                    if (try self.find(a, shared, code, deadline)) |found| switch (found) {
                        .pieces => |pieces| break :missing pieces,
                        .failure => |failure| report.unmatched.count(failure),
                    } else report.unmatched.invalid_code += 1;
                    if (examples.items.len < most_examples) try examples.append(a, code[0..@min(code.len, 200)]);
                    break :missing &.{};
                },
            };
            if (pieces.len == 0) continue;
            report.matched += 1;
            for (pieces) |piece| try streets.add(shared.view, piece.edge, piece.begin, piece.end, row.state, observed_at);
        }
        report.examples = examples.items;
        const located = report.matched + report.unmatched.total();
        if (located != 0) report.match_rate = @as(f64, @floatFromInt(report.matched)) / @as(f64, @floatFromInt(located));
        // A document in which nothing can be read is another one than was described.
        if (report.rows != 0 and report.invalid == report.rows) return error.InvalidFeed;
        return streets.updates(shared.view, deadline);
    }

    fn find(self: *Source, a: Allocator, shared: *Shared, code: []const u8, deadline: io.Deadline) !?openlr_match.Match {
        if (self.lines.get(code)) |known| return known;
        var points: [openlr.max_points]openlr.Point = undefined;
        const line = openlr.decodeText(code, &points) catch return null;
        const found = try openlr_match.match(a, shared.view, line, shared.options, deadline);
        if (self.lines.count() >= most_known_lines) {
            self.lines.clearRetainingCapacity();
            _ = self.lines_arena.reset(.retain_capacity);
        }
        const kept = self.lines_arena.allocator();
        const match: openlr_match.Match = switch (found) {
            .pieces => |pieces| .{ .pieces = try kept.dupe(openlr_match.Piece, pieces) },
            .failure => found,
        };
        try self.lines.put(self.gpa, try kept.dupe(u8, code), match);
        return match;
    }

    /// Vehicles say where they are, not how fast a street is. That takes the
    /// map matching of `zr traffic learn-predicted`, which reads their traces.
    fn follow(self: *Source, a: Allocator, body: []const u8, now: u64, report: *Report, deadline: io.Deadline) !void {
        var fixes: std.ArrayList(gtfs.Fix) = .empty;
        var hops: std.ArrayList(gtfs.Hop) = .empty;
        const counts = try gtfs.read(a, body, &fixes, &hops, deadline);
        report.rows = counts.entities;
        report.invalid = counts.invalid;
        var output: std.Io.Writer.Allocating = .init(a);
        for (fixes.items) |fix| {
            if (fix.time > now +| clock_slack_s) {
                report.invalid += 1;
                continue;
            }
            try self.vehicles.see(fix, &output.writer, &report.traces);
        }
        for (hops.items) |hop| try self.vehicles.hop(hop, &self.stops, now, &output.writer, &report.traces);
        try self.vehicles.sweep(now, &output.writer, &report.traces);
        if (output.written().len == 0) return;
        const file = try io.File.open(self.feed.traces.?, .append);
        defer file.close();
        try file.writeAll(output.written());
    }
};

fn keep(gpa: Allocator, own: *std.ArrayList(u8), text: ?[]const u8) !void {
    own.clearRetainingCapacity();
    try own.appendSlice(gpa, text orelse "");
}

const testing = std.testing;

const Variables = struct {
    pub fn get(_: Variables, name: []const u8) ?[]const u8 {
        return if (std.mem.eql(u8, name, "FEED_KEY")) "abc" else null;
    }
};

test "a configuration says what a feed is, and what its licence wants" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config = try Config.parse(a,
        \\{"feeds":[{"name":"city","url":"https://example.org/speeds","headers":[{"name":"Authorization","value":"Bearer ${FEED_KEY}!"}],
        \\"attribution":"City of Example","licence":"CC0-1.0","every_s":120,
        \\"layout":{"format":"json","rows":"items","openlr":"line","speed":"kmh","closed":"state","closed_values":["closed"]}}]}
    , Variables{});
    try testing.expectEqual(1, config.feeds.len);
    try testing.expectEqualStrings("Bearer abc!", config.feeds[0].headers[0].value);
    try testing.expectEqual(120, config.feeds[0].every_s);
    try testing.expectEqual(adapter.Format.json, config.feeds[0].layout.format);
    const fine = "\"name\":\"a\",\"url\":\"b\",\"attribution\":\"c\",\"licence\":\"d\",\"layout\":{\"format\":\"csv\",\"edge_key\":\"k\",\"speed\":\"s\"}";
    _ = try Config.parse(a, "{\"feeds\":[{" ++ fine ++ "}]}", Variables{});
    for ([_][]const u8{
        "",
        "{}",
        "{\"feeds\":[]}",
        // Not a setting.
        "{\"feeds\":[{" ++ fine ++ ",\"evry_s\":1}]}",
        "{\"feeds\":[{" ++ fine ++ ",\"every_s\":0}]}",
        // The same name twice, and no licence.
        "{\"feeds\":[{" ++ fine ++ "},{" ++ fine ++ "}]}",
        "{\"feeds\":[{\"name\":\"a\",\"url\":\"b\",\"attribution\":\"c\",\"layout\":{\"format\":\"csv\",\"edge_key\":\"k\",\"speed\":\"s\"}}]}",
        // Vehicles need a place for their traces, and only they do.
        "{\"feeds\":[{" ++ fine ++ ",\"traces\":\"t\"}]}",
        "{\"feeds\":[{\"name\":\"a\",\"url\":\"b\",\"attribution\":\"c\",\"licence\":\"d\",\"layout\":{\"format\":\"gtfs_realtime\"}}]}",
    }) |text| {
        errdefer std.debug.print("{s}\n", .{text});
        try testing.expectError(error.InvalidFeedConfig, Config.parse(a, text, Variables{}));
    }
    try testing.expectError(error.MissingFeedVariable, Config.parse(a, "{\"feeds\":[{" ++ fine ++ ",\"headers\":[{\"name\":\"X\",\"value\":\"${OTHER}\"}]}]}", Variables{}));
}

test "a feed that fails is asked less often, and never more often than it allows" {
    var schedule: Schedule = .{ .every_ms = 60_000 };
    schedule.plan(1000, false, null, 7);
    try testing.expectEqual(61_000, schedule.next_ms);
    for ([_]u64{ 60_000, 120_000, 240_000, 480_000, 900_000, 900_000 }) |least| {
        schedule.plan(0, true, null, 12_345_678_901);
        try testing.expect(schedule.next_ms >= least and schedule.next_ms <= least + least / 4);
    }
    // The server may want more, but not for ever.
    schedule.plan(0, true, 7200, 0);
    try testing.expectEqual(7_200_000, schedule.next_ms);
    schedule.plan(0, false, std.math.maxInt(u32), 0);
    try testing.expectEqual(longest_wish_s * 1000, schedule.next_ms);
    schedule.plan(0, false, 5, 0);
    try testing.expectEqual(60_000, schedule.next_ms);
    try testing.expectEqual(0, schedule.failures);
    // One that is slower than the longest pause stays as slow as it is.
    var slow: Schedule = .{ .every_ms = 3_600_000 };
    for (0..100) |_| slow.plan(0, true, null, 0);
    try testing.expectEqual(3_600_000, slow.next_ms);
}
