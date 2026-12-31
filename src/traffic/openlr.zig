//! Reads line locations in the binary format of OpenLR, as traffic feeds send
//! them. Versions 2 and 3 of the format; the writer in graph/openlr.zig makes
//! version 3. Written from the OpenLR white paper (1.5, revision 2).
const std = @import("std");
const PointLL = @import("../geo/point.zig").PointLL;

/// One interval of the distance to the next point.
pub const interval_m = 58.6;
/// One of the 32 sectors of a bearing, in degrees.
pub const sector = 11.25;
/// How far along the line a bearing is measured.
pub const bearing_m = 20;
/// Of a location. A longer one is no line that somebody drives.
pub const max_points = 64;
/// Of a line with that many points and both offsets.
const max_bytes = 16 + 7 * (max_points - 2) + 2;

/// What a road looks like, so that the right one of two is found.
pub const FormOfWay = enum(u3) {
    undefined,
    motorway,
    multiple_carriageway,
    single_carriageway,
    roundabout,
    traffic_square,
    slip_road,
    other,
};

/// A location reference point.
pub const Point = struct {
    at: PointLL,
    /// Of the road that leaves here, or that arrives at the last point:
    /// 0 is the most important class and 7 the least.
    class: u3,
    form: FormOfWay,
    /// Along the road, in degrees from north. At the last point it looks back.
    bearing: f64,
    /// The least important class on the way to the next point.
    lowest_class: u3 = 7,
    /// To the next point, on the road. Within half an interval.
    metres: f64 = 0,
};

/// What is cut off at an end of the line.
pub const Offset = union(enum) {
    metres: f64,
    /// Of the way between the first two points, or the last two.
    share: f64,

    pub fn along(self: Offset, length: f64) f64 {
        return switch (self) {
            .metres => |metres| metres,
            .share => |share| share * length,
        };
    }
};

pub const Line = struct {
    points: []const Point,
    start: Offset = .{ .metres = 0 },
    end: Offset = .{ .metres = 0 },
};

pub const Error = error{ InvalidOpenLr, UnsupportedOpenLrVersion, UnsupportedOpenLrLocation };

/// The points are kept in `storage`.
pub fn decodeText(text: []const u8, storage: *[max_points]Point) Error!Line {
    var bytes: [max_bytes]u8 = undefined;
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(text) catch return error.InvalidOpenLr;
    if (size > bytes.len) return error.InvalidOpenLr;
    decoder.decode(bytes[0..size], text) catch return error.InvalidOpenLr;
    return decode(bytes[0..size], storage);
}

pub fn decode(bytes: []const u8, storage: *[max_points]Point) Error!Line {
    if (bytes.len == 0) return error.InvalidOpenLr;
    const Status = packed struct(u8) { version: u3, attributes: bool, area_low: bool, point: bool, area_high: bool, reserved: bool };
    const status: Status = @bitCast(bytes[0]);
    if (status.version != 2 and status.version != 3) return error.UnsupportedOpenLrVersion;
    if (status.point or status.area_low or status.area_high or !status.attributes) return error.UnsupportedOpenLrLocation;
    // The header, the first and the last point, and seven bytes for each between.
    if (bytes.len < 16) return error.InvalidOpenLr;
    const between = (bytes.len - 16) / 7;
    const offsets = (bytes.len - 16) % 7;
    const count = between + 2;
    if (offsets > 2 or count > max_points) return error.InvalidOpenLr;

    var lng = absolute(bytes[1..4]);
    var lat = absolute(bytes[4..7]);
    for (0..between + 1) |i| {
        if (i != 0) {
            const from = bytes[10 + 7 * (i - 1) ..];
            lng += relative(from[0..2]);
            lat += relative(from[2..4]);
        }
        const at = 7 + 7 * i;
        storage[i] = try point(lng, lat, bytes[at], bytes[at + 1]);
        storage[i].lowest_class = @intCast(bytes[at + 1] >> 5);
        storage[i].metres = (@as(f64, @floatFromInt(bytes[at + 2])) + 0.5) * interval_m;
    }
    const last = bytes[10 + 7 * between ..];
    storage[count - 1] = try point(lng + relative(last[0..2]), lat + relative(last[2..4]), last[4], last[5]);
    const has_start = last[5] & 0x40 != 0;
    const has_end = last[5] & 0x20 != 0;
    if (@as(usize, @intFromBool(has_start)) + @intFromBool(has_end) != offsets) return error.InvalidOpenLr;
    var line: Line = .{ .points = storage[0..count] };
    if (has_start) line.start = offset(status.version, last[6]);
    if (has_end) line.end = offset(status.version, last[last.len - 1]);
    return line;
}

fn point(lng: f64, lat: f64, road: u8, direction: u8) Error!Point {
    const at: PointLL = .init(lng, lat);
    if (!at.inRange()) return error.InvalidOpenLr;
    return .{
        .at = at,
        .class = @intCast(road >> 3 & 7),
        .form = @fromBackingInt(@as(u3, @truncate(road))),
        .bearing = (@as(f64, @floatFromInt(direction & 0x1f)) + 0.5) * sector,
    };
}

fn absolute(bytes: *const [3]u8) f64 {
    const value: f64 = @floatFromInt(std.mem.readInt(i24, bytes, .big));
    const half: f64 = if (value > 0) 0.5 else if (value < 0) -0.5 else 0;
    return (value - half) * 360.0 / (1 << 24);
}

fn relative(bytes: *const [2]u8) f64 {
    return @as(f64, @floatFromInt(std.mem.readInt(i16, bytes, .big))) / 100_000;
}

fn offset(version: u3, value: u8) Offset {
    const middle = @as(f64, @floatFromInt(value)) + 0.5;
    return if (version == 2) .{ .metres = middle * interval_m } else .{ .share = middle / 256 };
}

const testing = std.testing;

const Expected = struct { lng: f64, lat: f64, class: u3, form: FormOfWay, sector: u5, lowest: u3 = 7, interval: ?u8 = null };

fn expectPoints(expected: []const Expected, found: []const Point) !void {
    try testing.expectEqual(expected.len, found.len);
    for (expected, found, 0..) |want, got, i| {
        errdefer std.debug.print("point {d}\n", .{i});
        try testing.expectApproxEqAbs(want.lng, got.at.lng, 1e-7);
        try testing.expectApproxEqAbs(want.lat, got.at.lat, 1e-7);
        try testing.expectEqual(want.class, got.class);
        try testing.expectEqual(want.form, got.form);
        try testing.expectApproxEqAbs((@as(f64, @floatFromInt(want.sector)) + 0.5) * sector, got.bearing, 1e-9);
        try testing.expectEqual(want.lowest, got.lowest_class);
        const metres = if (want.interval) |count| (@as(f64, @floatFromInt(count)) + 0.5) * interval_m else 0;
        try testing.expectApproxEqAbs(metres, got.metres, 1e-9);
    }
}

// The white paper gives the coordinates of its version 2 example for this
// one too. These are the ones that its bytes hold.
test "the line of the white paper" {
    var storage: [max_points]Point = undefined;
    const line = try decodeText("CwRbWyNG9RpsCQCb/jsbtAT/6/+jK1lE", &storage);
    try expectPoints(&.{
        .{ .lng = 6.1268198, .lat = 49.6085179, .class = 3, .form = .multiple_carriageway, .sector = 12, .lowest = 3, .interval = 9 },
        .{ .lng = 6.1283698, .lat = 49.6039879, .class = 3, .form = .single_carriageway, .sector = 20, .lowest = 5, .interval = 4 },
        .{ .lng = 6.1281598, .lat = 49.6030579, .class = 5, .form = .single_carriageway, .sector = 25 },
    }, line.points);
    // 26.76% of the 557 m between the first two points.
    try testing.expectApproxEqAbs(149, line.start.along(557), 0.1);
    try testing.expectEqual(0, line.end.along(557));
}

test "the same line in version 2, whose offsets are metres" {
    var storage: [max_points]Point = undefined;
    const line = try decodeText("CgRbWyNG9BpsCQCb/jsbtAT/6/+jK1kC", &storage);
    try testing.expectEqual(3, line.points.len);
    try testing.expectApproxEqAbs(49.6084964, line.points[0].at.lat, 1e-7);
    try testing.expectApproxEqAbs(49.6039664, line.points[1].at.lat, 1e-7);
    try testing.expectApproxEqAbs(49.6030364, line.points[2].at.lat, 1e-7);
    // Between 117.2 and 175.8 m, however long the line is.
    try testing.expectApproxEqAbs(146.5, line.start.along(557), 1e-9);
    try testing.expectApproxEqAbs(146.5, line.start.along(5570), 1e-9);
}

test "a line with two points and no offsets" {
    var storage: [max_points]Point = undefined;
    const line = try decodeText("CwNhbCU+jzPLAwD0/34zGw==", &storage);
    try expectPoints(&.{
        .{ .lng = 4.7538936137926395, .lat = 52.374883889902236, .class = 6, .form = .single_carriageway, .sector = 11, .lowest = 6, .interval = 3 },
        .{ .lng = 4.7563336137926395, .lat = 52.373583889902235, .class = 6, .form = .single_carriageway, .sector = 27 },
    }, line.points);
    try testing.expectEqual(0, line.start.along(205));
    try testing.expectEqual(0, line.end.along(205));
}

test "offsets at the end, at both ends, and the longest line" {
    // The line of the white paper with the flags and offsets changed.
    var bytes: [25]u8 = undefined;
    try std.base64.standard.Decoder.decode(bytes[0..24], "CwRbWyNG9RpsCQCb/jsbtAT/6/+jK1lE");
    var storage: [max_points]Point = undefined;
    bytes[22] = bytes[22] & 0x1f | 0x20;
    var line = try decode(bytes[0..24], &storage);
    try testing.expectEqual(0, line.start.along(100));
    try testing.expectApproxEqAbs(26.7578125, line.end.along(100), 1e-9);
    bytes[22] |= 0x40;
    bytes[24] = 255;
    line = try decode(&bytes, &storage);
    try testing.expectApproxEqAbs(26.7578125, line.start.along(100), 1e-9);
    try testing.expectApproxEqAbs(99.8046875, line.end.along(100), 1e-9);
    // The flags and the number of bytes do not agree.
    try testing.expectError(error.InvalidOpenLr, decode(bytes[0..24], &storage));

    var longest: [max_bytes]u8 = @splat(0);
    longest[0] = 0x0b;
    longest[longest.len - 3] = 0x60;
    var text: [std.base64.standard.Encoder.calcSize(max_bytes)]u8 = undefined;
    line = try decodeText(std.base64.standard.Encoder.encode(&text, &longest), &storage);
    try testing.expectEqual(max_points, line.points.len);
    const more: [max_bytes + 7]u8 = @splat(0x0b);
    try testing.expectError(error.InvalidOpenLr, decode(&more, &storage));
}

test "the other locations of the white paper are no lines" {
    var storage: [max_points]Point = undefined;
    // A place, a point along a line, one with access, a circle, a rectangle, a
    // grid, a polygon and a closed line.
    for ([_][]const u8{
        "IwRbYyNGuw==",     "KwRboCNGfhJRAf/O/7SSQ00=", "KwRboCNGfhJRAf/O/7SSQ03/fgCD",     "AwRbYyNGu6o=",
        "QwRbICNGeQFAAH0=", "QwRbICNGeQBKAB8ABQAD",     "EwRbHSNGdQFiAA//XADz/64AJP9b/7U=", "WwRboCNGfhJrBAAJ/zkb9AgTFQ==",
    }) |text| try testing.expectError(error.UnsupportedOpenLrLocation, decodeText(text, &storage));
    try testing.expectError(error.UnsupportedOpenLrVersion, decode(&.{0x0c}, &storage));
    for ([_][]const u8{ "", "Cw==", "not base64", "CwNhbCU+jzPLAwD0/34z", "CwNhbCU+jzPLAwD0/34zGw=" }) |bad|
        try testing.expectError(error.InvalidOpenLr, decodeText(bad, &storage));
    // A latitude of 107 degrees.
    try testing.expectError(error.InvalidOpenLr, decode(&(.{ 0x0b, 0, 0, 0, 0x4c, 0, 0 } ++ @as([9]u8, @splat(0))), &storage));
}
