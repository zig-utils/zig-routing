//! Writes the shape of a route in the format a request asked for.
const std = @import("std");
const geo = @import("../geo/root.zig");
const io = @import("../infra/io.zig");
const request = @import("request.zig");
const Writer = @import("json_writer.zig").Writer;

/// Decimal places of a coordinate.
pub const precision = 6;

/// Write a line given as polyline6.
pub fn write(a: std.mem.Allocator, w: *Writer, line: []const u8, format: request.ShapeFormat, deadline: io.Deadline) !void {
    if (format == .polyline6 or format == .no_shape) return w.string(line);
    const points = try decode(a, line, deadline);
    defer a.free(points);
    return writePoints(a, w, points, format, deadline);
}

pub fn writePoints(a: std.mem.Allocator, w: *Writer, points: []const geo.PointLL, format: request.ShapeFormat, deadline: io.Deadline) !void {
    switch (format) {
        .geojson => {
            try w.beginObject();
            try w.field("type", "LineString");
            try w.beginArrayField("coordinates");
            for (points, 0..) |point, i| {
                if (i % 1024 == 0 and deadline.expired()) return error.DeadlineExceeded;
                try w.beginArray();
                try w.fixed(point.lng, precision);
                try w.fixed(point.lat, precision);
                try w.endArray();
            }
            try w.endArray();
            try w.endObject();
        },
        inline .polyline5, .polyline6, .no_shape => |kind| {
            const text = try a.alloc(u8, geo.polyline.maxEncodedLen(.polyline, points.len));
            defer a.free(text);
            const digits = if (kind == .polyline5) 5 else 6;
            try w.string(text[0..try geo.polyline.encodeWithDeadline(.polyline, digits, points, text, deadline)]);
        },
    }
}

/// The same line with five decimals.
pub fn polyline5(a: std.mem.Allocator, line: []const u8, deadline: io.Deadline) ![]const u8 {
    const points = try decode(a, line, deadline);
    defer a.free(points);
    const text = try a.alloc(u8, geo.polyline.maxEncodedLen(.polyline, points.len));
    errdefer a.free(text);
    return a.realloc(text, try geo.polyline.encodeWithDeadline(.polyline, 5, points, text, deadline));
}

pub fn decode(a: std.mem.Allocator, line: []const u8, deadline: io.Deadline) ![]geo.PointLL {
    var points: std.ArrayList(geo.PointLL) = .empty;
    errdefer points.deinit(a);
    var decoder = geo.polyline.Decoder(.polyline).init(line, precision);
    while (try decoder.next()) |point| {
        if (points.items.len % 1024 == 0 and deadline.expired()) return error.DeadlineExceeded;
        try points.append(a, point);
    }
    return points.toOwnedSlice(a);
}

test "a shape is the same line in every format" {
    const testing = std.testing;
    const a = testing.allocator;
    const points = [_]geo.PointLL{ .init(5.1, 52.05), .init(5.10025, 52.05125), .init(-0.5, -33.25) };
    const line = try geo.polyline.encodeAlloc(a, .polyline, 6, &points);
    defer a.free(line);
    const Case = struct { format: request.ShapeFormat, digits: ?u8 };
    inline for ([_]Case{ .{ .format = .polyline6, .digits = 6 }, .{ .format = .polyline5, .digits = 5 }, .{ .format = .geojson, .digits = null } }) |case| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);
        var w: Writer = .init(a, &out);
        try write(a, &w, line, case.format, .none);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, out.items, .{});
        defer parsed.deinit();
        if (case.digits) |digits| {
            const found = try geo.polyline.decodeAlloc(a, .polyline, digits, parsed.value.string);
            defer a.free(found);
            try testing.expectEqual(points.len, found.len);
            for (points, found) |expected, point| {
                try testing.expectApproxEqAbs(expected.lng, point.lng, 1e-9);
                try testing.expectApproxEqAbs(expected.lat, point.lat, 1e-9);
            }
        } else {
            const coordinates = parsed.value.object.get("coordinates").?.array.items;
            try testing.expectEqual(points.len, coordinates.len);
            for (points, coordinates) |expected, point| {
                try testing.expectApproxEqAbs(expected.lng, point.array.items[0].float, 1e-9);
                try testing.expectApproxEqAbs(expected.lat, point.array.items[1].float, 1e-9);
            }
        }
    }
    try testing.expectError(error.DeadlineExceeded, write(a, undefined, line, .geojson, .{ .at_ns = 0 }));
}
