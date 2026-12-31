//! Reads the rows of a speed feed as its configuration describes them, so
//! that a new source needs no code: where the rows are, and which field has
//! the location, the speed and the time.
const std = @import("std");
const io = @import("../infra/io.zig");
const csv = @import("../build/gtfs/csv.zig");
const datetime = @import("../graph/datetime.zig");
const keys = @import("../graph/edge_keys.zig");
const sheet = @import("sheet.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Format = enum { json, jsonl, csv, gtfs_realtime };
pub const Unit = enum {
    kph,
    mph,
    mps,

    fn toKph(self: Unit, value: f64) f64 {
        return switch (self) {
            .kph => value,
            .mph => value * 1.609344,
            .mps => value * 3.6,
        };
    }
};
pub const Clock = enum { iso8601, unix, unix_ms };

/// What a feed is like. Fields are column names, or in JSON the way to them
/// from the row, such as `location.openlr` or `parts.0.speed`.
pub const Layout = struct {
    format: Format,
    /// Between the columns of a table.
    separator: []const u8 = ",",
    /// The way to the array with the rows. The whole document if empty.
    rows: []const u8 = "",
    /// Either a line in OpenLR, in base64, or a stable edge key.
    openlr: ?[]const u8 = null,
    edge_key: ?[]const u8 = null,
    speed: ?[]const u8 = null,
    unit: Unit = .kph,
    /// How much of the road's own speed is lost: 0 is a free road and `congestion_full` a full one.
    congestion: ?[]const u8 = null,
    congestion_full: f64 = 1,
    /// A field that says whether the road is closed, and what it says then.
    closed: ?[]const u8 = null,
    closed_values: []const []const u8 = &.{"true"},
    observed_at: ?[]const u8 = null,
    clock: Clock = .iso8601,

    pub fn check(self: *const Layout) error{InvalidFeedLayout}!void {
        if (self.separator.len != 1 or std.mem.indexOfScalar(u8, "\r\n\"", self.separator[0]) != null) return error.InvalidFeedLayout;
        if (!(self.congestion_full > 0)) return error.InvalidFeedLayout;
        if (self.format == .gtfs_realtime) return;
        if ((self.openlr == null) == (self.edge_key == null)) return error.InvalidFeedLayout;
        if (self.speed == null and self.closed == null) return error.InvalidFeedLayout;
    }
};

pub const Location = union(enum) { openlr: []const u8, key: keys.Key };

pub const Row = struct {
    location: Location,
    state: sheet.State,
    observed_at: ?u64,
};

/// The next row, or that there was one which makes no sense.
pub const Item = union(enum) { row: Row, invalid };

const columns = [_][]const u8{ "openlr", "edge_key", "speed", "congestion", "closed", "observed_at" };
/// The text of each field, or null if the row has none.
const Fields = struct {
    openlr: ?[]const u8 = null,
    edge_key: ?[]const u8 = null,
    speed: ?[]const u8 = null,
    congestion: ?[]const u8 = null,
    closed: ?[]const u8 = null,
    observed_at: ?[]const u8 = null,
};

/// Everything is allocated in `a`, which has to be an arena.
pub const Reader = struct {
    a: Allocator,
    layout: *const Layout,
    source: union(enum) {
        rows: []const Value,
        lines: std.mem.SplitIterator(u8, .scalar),
        table: Table,
    },
    read: usize = 0,

    const Table = struct {
        reader: csv.Reader,
        fields: std.ArrayList(csv.Field) = .empty,
        at: [columns.len]?usize = @splat(null),
        width: usize,
    };

    pub fn init(a: Allocator, layout: *const Layout, body: []const u8, deadline: io.Deadline) !Reader {
        try layout.check();
        var self: Reader = .{ .a = a, .layout = layout, .source = undefined };
        const text = if (std.mem.startsWith(u8, body, "\xef\xbb\xbf")) body[3..] else body;
        switch (layout.format) {
            .json => {
                const root = std.json.parseFromSliceLeaky(Value, a, text, .{}) catch |err| return if (err == error.OutOfMemory) err else error.InvalidFeed;
                const found = dig(root, layout.rows) orelse return error.InvalidFeed;
                if (found != .array) return error.InvalidFeed;
                self.source = .{ .rows = found.array.items };
            },
            .jsonl => self.source = .{ .lines = std.mem.splitScalar(u8, text, '\n') },
            .csv => {
                var table: Table = .{ .reader = .init(text, ""), .width = 0 };
                table.reader.delimiter = layout.separator[0];
                var diagnostic: csv.Diagnostic = .{};
                const header = (table.reader.next(a, &table.fields, &diagnostic, deadline) catch |err| return if (err == error.InvalidQuote) error.InvalidFeed else err) orelse return error.InvalidFeed;
                table.width = header.len;
                inline for (columns, &table.at) |name, *at| if (@field(layout, name)) |wanted| {
                    at.* = for (header, 0..) |field, i| {
                        if (std.mem.eql(u8, std.mem.trim(u8, field.raw, " \t"), wanted)) break i;
                    } else null;
                };
                self.source = .{ .table = table };
            },
            .gtfs_realtime => return error.InvalidFeedLayout,
        }
        return self;
    }

    pub fn next(self: *Reader, deadline: io.Deadline) !?Item {
        self.read += 1;
        if (self.read % 256 == 0 and deadline.expired()) return error.DeadlineExceeded;
        switch (self.source) {
            .rows => |*rest| {
                if (rest.len == 0) return null;
                defer rest.* = rest.*[1..];
                return try self.fromJson(rest.*[0]);
            },
            .lines => |*lines| {
                while (lines.next()) |line| {
                    const text = std.mem.trim(u8, line, " \t\r");
                    if (text.len == 0) continue;
                    const row = std.json.parseFromSliceLeaky(Value, self.a, text, .{}) catch |err| return if (err == error.OutOfMemory) err else .invalid;
                    return try self.fromJson(row);
                }
                return null;
            },
            .table => |*table| {
                var diagnostic: csv.Diagnostic = .{};
                // Where a quote is never closed, nobody knows where the next row begins.
                const values = (table.reader.next(self.a, &table.fields, &diagnostic, deadline) catch |err| return if (err == error.InvalidQuote) error.InvalidFeed else err) orelse return null;
                if (values.len != table.width) return .invalid;
                var fields: Fields = .{};
                inline for (columns, table.at) |name, at| if (at) |i| {
                    var text: std.ArrayList(u8) = .empty;
                    @field(fields, name) = try values[i].text(self.a, &text, deadline);
                };
                return self.item(fields);
            },
        }
    }

    fn fromJson(self: *Reader, row: Value) !Item {
        var fields: Fields = .{};
        inline for (columns) |name| if (@field(self.layout, name)) |path| {
            if (dig(row, path)) |value| @field(fields, name) = switch (value) {
                .string, .number_string => |text| text,
                .integer => |whole| try std.fmt.allocPrint(self.a, "{d}", .{whole}),
                .float => |real| try std.fmt.allocPrint(self.a, "{d}", .{real}),
                .bool => |flag| if (flag) "true" else "false",
                .null => null,
                .array, .object => return .invalid,
            };
        };
        return self.item(fields);
    }

    fn item(self: *const Reader, raw: Fields) Item {
        const layout = self.layout;
        var fields = raw;
        inline for (columns) |name| if (@field(fields, name)) |text| {
            const trimmed = std.mem.trim(u8, text, " \t\r\n");
            @field(fields, name) = if (trimmed.len == 0) null else trimmed;
        };
        const location: Location = if (fields.openlr) |text|
            .{ .openlr = text }
        else if (fields.edge_key) |text|
            .{ .key = keys.Key.parse(text) catch return .invalid }
        else
            return .invalid;
        var state: sheet.State = .{};
        if (fields.closed) |text| for (layout.closed_values) |value| {
            state.closed = state.closed or std.ascii.eqlIgnoreCase(text, value);
        };
        if (fields.speed) |text| {
            const kph = layout.unit.toKph(number(text) orelse return .invalid);
            if (!(kph >= 0 and kph <= 300)) return .invalid;
            state.kph = @floatCast(kph);
        }
        if (fields.congestion) |text| {
            const share = (number(text) orelse return .invalid) / layout.congestion_full;
            if (!(share >= 0 and share <= 1)) return .invalid;
            state.congestion = @floatCast(share);
        }
        const observed_at = if (fields.observed_at) |text| instant(text, layout.clock) orelse return .invalid else null;
        return .{ .row = .{ .location = location, .state = state, .observed_at = observed_at } };
    }
};

/// The value at `path`, or null if there is none.
fn dig(root: Value, path: []const u8) ?Value {
    var at = root;
    if (path.len == 0) return at;
    var names = std.mem.splitScalar(u8, path, '.');
    while (names.next()) |name| at = switch (at) {
        .object => |object| object.get(name) orelse return null,
        .array => |array| blk: {
            const i = std.fmt.parseInt(usize, name, 10) catch return null;
            if (i >= array.items.len) return null;
            break :blk array.items[i];
        },
        else => return null,
    };
    return at;
}

/// Some tables have a comma before the fraction.
fn number(text: []const u8) ?f64 {
    var buffer: [40]u8 = undefined;
    if (text.len > buffer.len) return null;
    const plain = buffer[0..text.len];
    @memcpy(plain, text);
    if (std.mem.indexOfScalar(u8, plain, '.') == null) if (std.mem.indexOfScalar(u8, plain, ',')) |comma| {
        plain[comma] = '.';
    };
    const value = std.fmt.parseFloat(f64, plain) catch return null;
    return if (std.math.isFinite(value)) value else null;
}

fn instant(text: []const u8, clock: Clock) ?u64 {
    return switch (clock) {
        .iso8601 => iso(text),
        .unix, .unix_ms => {
            const value = number(text) orelse return null;
            const seconds = if (clock == .unix) value else value / 1000;
            return if (seconds >= 0 and seconds < 253_402_300_800) @intFromFloat(seconds) else null;
        },
    };
}

/// `2026-12-31T18:45:07.25+01:00`. Without an offset it is UTC.
fn iso(text: []const u8) ?u64 {
    if (text.len < 16) return null;
    var minutes: [16]u8 = undefined;
    @memcpy(&minutes, text[0..16]);
    if (minutes[10] == ' ' or minutes[10] == 't') minutes[10] = 'T';
    var seconds = (datetime.Local.parse(&minutes) orelse return null).seconds();
    var rest = text[16..];
    if (rest.len >= 3 and rest[0] == ':') {
        const own = std.fmt.parseInt(u8, rest[1..3], 10) catch return null;
        // 60 is a leap second.
        if (own > 60) return null;
        seconds += own;
        rest = rest[3..];
        if (rest.len != 0 and (rest[0] == '.' or rest[0] == ',')) {
            var end: usize = 1;
            while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
            if (end == 1) return null;
            rest = rest[end..];
        }
    }
    if (rest.len != 0 and !std.mem.eql(u8, rest, "Z") and !std.mem.eql(u8, rest, "z")) {
        const digits = rest[1..];
        if (rest[0] != '+' and rest[0] != '-') return null;
        const hours = if (digits.len >= 2) std.fmt.parseInt(u8, digits[0..2], 10) catch return null else return null;
        const tail = if (digits.len > 2 and digits[2] == ':') digits[3..] else digits[2..];
        const mins = if (tail.len == 0) 0 else if (tail.len == 2) std.fmt.parseInt(u8, tail, 10) catch return null else return null;
        if (hours > 23 or mins > 59) return null;
        const offset = @as(i64, hours) * 3600 + @as(i64, mins) * 60;
        seconds += if (rest[0] == '+') -offset else offset;
    }
    return std.math.cast(u64, seconds);
}

const testing = std.testing;

fn expectRow(expected: Row, item: ?Item) !void {
    const got = item.?.row;
    switch (expected.location) {
        .openlr => |text| try testing.expectEqualStrings(text, got.location.openlr),
        .key => |key| try testing.expectEqual(key, got.location.key),
    }
    try testing.expectEqual(expected.state.closed, got.state.closed);
    if (expected.state.kph) |kph| try testing.expectApproxEqAbs(kph, got.state.kph.?, 0.01) else try testing.expectEqual(null, got.state.kph);
    if (expected.state.congestion) |share| try testing.expectApproxEqAbs(share, got.state.congestion.?, 0.001) else try testing.expectEqual(null, got.state.congestion);
    try testing.expectEqual(expected.observed_at, got.observed_at);
}

test "rows deep in a JSON document" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const layout: Layout = .{
        .format = .json,
        .rows = "data.0.segments",
        .openlr = "location.openlr",
        .speed = "traffic.speed",
        .unit = .mph,
        .congestion = "traffic.jam",
        .congestion_full = 10,
        .closed = "status",
        .closed_values = &.{ "closed", "blocked" },
        .observed_at = "time",
    };
    var reader = try Reader.init(arena.allocator(), &layout,
        \\{"data":[{"segments":[
        \\ {"location":{"openlr":"CwNh"},"traffic":{"speed":30,"jam":2.5},"status":"open","time":"2026-12-31T19:45:07+01:00"},
        \\ {"location":{"openlr":"CwNi"},"traffic":{"speed":"12.5"},"status":"Blocked"},
        \\ {"location":{"openlr":"CwNi"},"traffic":{"speed":null}},
        \\ {"traffic":{"speed":30}},
        \\ {"location":{"openlr":"CwNh"},"traffic":{"speed":-1}},
        \\ {"location":{"openlr":["CwNh"]},"traffic":{"speed":1}}
        \\]}]}
    , .none);
    try expectRow(.{ .location = .{ .openlr = "CwNh" }, .state = .{ .kph = 48.28, .congestion = 0.25 }, .observed_at = 1798742707 }, try reader.next(.none));
    try expectRow(.{ .location = .{ .openlr = "CwNi" }, .state = .{ .kph = 20.12, .closed = true }, .observed_at = null }, try reader.next(.none));
    try expectRow(.{ .location = .{ .openlr = "CwNi" }, .state = .{}, .observed_at = null }, try reader.next(.none));
    for (0..3) |_| try testing.expectEqual(.invalid, (try reader.next(.none)).?);
    try testing.expectEqual(null, try reader.next(.none));
}

test "a table with semicolons, decimal commas and edge keys" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const layout: Layout = .{ .format = .csv, .separator = ";", .edge_key = "strecke", .speed = "tempo", .unit = .mps, .observed_at = "zeit", .clock = .unix_ms };
    var reader = try Reader.init(arena.allocator(), &layout, "\xef\xbb\xbfzeit;strecke;name;tempo\r\n1798742707250;12,42,43,forward;\"a;b\";12,5\r\n;12,43,42,reverse;;8\r\n1;2\r\n;12;;8\r\n", .none);
    try expectRow(.{ .location = .{ .key = try keys.Key.parse("12,42,43,forward") }, .state = .{ .kph = 45 }, .observed_at = 1798742707 }, try reader.next(.none));
    try expectRow(.{ .location = .{ .key = try keys.Key.parse("12,43,42,reverse") }, .state = .{ .kph = 28.8 }, .observed_at = null }, try reader.next(.none));
    for (0..2) |_| try testing.expectEqual(.invalid, (try reader.next(.none)).?);
    try testing.expectEqual(null, try reader.next(.none));
}

test "lines of JSON go on after a broken one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const layout: Layout = .{ .format = .jsonl, .openlr = "o", .closed = "c" };
    var reader = try Reader.init(arena.allocator(), &layout, "{\"o\":\"A\",\"c\":true}\n\n{\"o\":\n{\"o\":\"B\",\"c\":false}", .none);
    try testing.expect((try reader.next(.none)).?.row.state.closed);
    try testing.expectEqual(.invalid, (try reader.next(.none)).?);
    try testing.expect(!(try reader.next(.none)).?.row.state.closed);
    try testing.expectEqual(null, try reader.next(.none));
}

test "a layout or a document that makes no sense" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (&[_]Layout{
        .{ .format = .json, .speed = "s" },
        .{ .format = .json, .openlr = "o", .edge_key = "k", .speed = "s" },
        .{ .format = .json, .openlr = "o" },
        .{ .format = .csv, .openlr = "o", .speed = "s", .separator = "" },
        .{ .format = .csv, .openlr = "o", .speed = "s", .separator = "\"" },
        .{ .format = .json, .openlr = "o", .speed = "s", .congestion_full = 0 },
    }) |*layout| try testing.expectError(error.InvalidFeedLayout, Reader.init(a, layout, "[]", .none));
    const layout: Layout = .{ .format = .json, .rows = "a", .openlr = "o", .speed = "s" };
    for ([_][]const u8{ "", "<html>", "[]", "{}", "{\"a\":{}}" }) |body| try testing.expectError(error.InvalidFeed, Reader.init(a, &layout, body, .none));
}

test "points in time" {
    for ([_]struct { []const u8, ?u64 }{
        .{ "2026-12-31T18:45:07Z", 1798742707 },
        .{ "2026-12-31 18:45:07", 1798742707 },
        .{ "2026-12-31T18:45", 1798742700 },
        .{ "2026-12-31T18:45:07.999999Z", 1798742707 },
        .{ "2026-12-31T19:45:07+01:00", 1798742707 },
        .{ "2026-12-31T19:45:07+0100", 1798742707 },
        .{ "2026-12-31T13:15:07-05:30", 1798742707 },
        .{ "2027-01-01T00:45:07+06", 1798742707 },
        .{ "2026-12-31T18:45:07+", null },
        .{ "2026-12-31T18:45:07.Z", null },
        .{ "2026-12-31T18:45:7Z", null },
        .{ "2026-12-31T18:45:07Zulu", null },
        .{ "2026-13-31T18:45:07Z", null },
        .{ "2026-12-31", null },
        .{ "1950-01-01T00:00:00Z", null },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try testing.expectEqual(case[1], instant(case[0], .iso8601));
    }
    try testing.expectEqual(1798742707, instant("1798742707", .unix));
    try testing.expectEqual(null, instant("-1", .unix));
    try testing.expectEqual(null, instant("nan", .unix));
}
