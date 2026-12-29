// Ported from valhalla/baldr/openlr.h and src/tyr/locate_serializer.cc
// (Valhalla 3.9.3).
const std = @import("std");
const geo = @import("../geo/root.zig");
const Deadline = @import("../infra/io.zig").Deadline;
const EdgeClass = @import("class_table.zig").EdgeClass;
const constants = @import("constants.zig");

pub const max_encoded_bytes = 24;
const full_circle: f64 = 16777216;
const Encoder = std.base64.standard.Encoder;

/// Two location reference points for a position along a directed edge.
/// The caller supplies the shape in travel order.
pub fn pointAlongEdge(out: *[max_encoded_bytes]u8, shape: []const geo.PointLL, class: EdgeClass, length: u24, fraction: f32, deadline: Deadline) ![]const u8 {
    if (shape.len < 2) return error.IncompleteShape;
    var bytes: [17]u8 = undefined;
    try references(bytes[0..16], shape, class.category.road_class, formOfWay(class), @floatFromInt(length), deadline);
    bytes[0] |= 0x20;
    bytes[7] |= 0x40;
    const offset: u8 = @intFromFloat(@min(255, fraction * 255 + 0.5));
    if (offset != 0) bytes[15] |= 0x40;
    bytes[16] = offset;
    return Encoder.encode(out, bytes[0 .. 16 + @as(usize, @intFromBool(offset != 0))]);
}

/// A line from the first to the last point of a shape in travel order.
pub fn line(out: *[max_encoded_bytes]u8, shape: []const geo.PointLL, road_class: u3, form_of_way: u8, metres: f64, deadline: Deadline) ![]const u8 {
    if (shape.len == 0) return error.IncompleteShape;
    var bytes: [16]u8 = undefined;
    try references(&bytes, shape, road_class, form_of_way, metres, deadline);
    return Encoder.encode(out, &bytes);
}

/// Version 3 of the binary format, with attributes and without offsets.
fn references(bytes: *[16]u8, shape: []const geo.PointLL, road_class: u3, form_of_way: u8, metres: f64, deadline: Deadline) !void {
    const first = shape[0];
    const last = shape[shape.len - 1];
    const frc: u8 = road_class;
    const forward = if (shape.len < 2) 0 else try geo.line.tangentAngle(shape, 0, first, 20, true, deadline);
    const reverse = if (shape.len < 2) 0 else try geo.line.tangentAngle(shape, shape.len - 2, last, 20, false, deadline);
    bytes[0] = 0x0b;
    const lng = roundTripCoordinate(first.lng);
    const lat = roundTripCoordinate(first.lat);
    std.mem.writeInt(i24, bytes[1..4], @truncate(absoluteCoordinate(lng)), .big);
    std.mem.writeInt(i24, bytes[4..7], @truncate(absoluteCoordinate(lat)), .big);
    bytes[7] = (frc << 3) | form_of_way;
    bytes[8] = (frc << 5) | bearing(forward);
    const dnp = @trunc(metres / 58.6) * 58.6;
    bytes[9] = @truncate(@as(u32, @intFromFloat(dnp / 58.6)));
    std.mem.writeInt(i16, bytes[10..12], relativeCoordinate(lng, last.lng), .big);
    std.mem.writeInt(i16, bytes[12..14], relativeCoordinate(lat, last.lat), .big);
    bytes[14] = (frc << 3) | form_of_way;
    bytes[15] = bearing(reverse);
}

fn absoluteCoordinate(value: f64) i32 {
    return @intFromFloat(value * full_circle / 360 + sign(value) * 0.5);
}

fn roundTripCoordinate(value: f64) f64 {
    const quantized: f64 = @floatFromInt(absoluteCoordinate(value));
    return (quantized - sign(quantized) * 0.5) * 360 / full_circle;
}

fn relativeCoordinate(from: f64, to: f64) i16 {
    const normalized = from + @round((to - from) * 100_000) / 100_000;
    return @truncate(@as(i32, @intFromFloat(@round((normalized - from) * 100_000))));
}

fn sign(value: f64) f64 {
    return if (value > 0) 1 else if (value < 0) -1 else 0;
}

fn bearing(value: f32) u8 {
    return @as(u8, @truncate(@as(u32, @intFromFloat(@as(f64, value) / 11.25)))) & 0x1f;
}

fn formOfWay(class: EdgeClass) u8 {
    if (class.category.road_class == @backingInt(constants.RoadClass.motorway)) return 1;
    if (class.flags.roundabout) return 4;
    if (class.category.use == @backingInt(constants.Use.ramp) or class.category.use == @backingInt(constants.Use.turn_channel)) return 6;
    const vehicles: u16 = @bitCast(constants.AccessMask{ .auto = true, .truck = true, .moped = true, .motorcycle = true, .taxi = true, .bus = true, .hov = true });
    const forward = class.access.forward & vehicles != 0;
    const reverse = class.access.reverse & vehicles != 0;
    return if (forward and reverse) 2 else if (forward or reverse) 3 else 7;
}

test "Utrecht point-along-line matches the pinned locate reference" {
    const shape = [_]geo.PointLL{
        .init(5.113830, 52.080620),
        .init(5.113823, 52.080556),
        .init(5.115404, 52.078858),
    };
    const class: EdgeClass = .{
        .category = .{ .road_class = @backingInt(constants.RoadClass.residential) },
        .access = .{ .forward = 1 },
    };
    var encoded: [max_encoded_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(
        "KwOi8iUI/XPOAwCe/1AzXfM=",
        try pointAlongEdge(&encoded, &shape, class, 225, 0.95318586, .none),
    );
}

// Ported from test/openlr.cc (Valhalla 3.9.3).
test "a line reference holds its ends, bearings and length" {
    var encoded: [max_encoded_bytes]u8 = undefined;
    const shape = [_]geo.PointLL{ .init(5.08531221, 52.0938563), .init(5.0865867, 52.0930211) };
    const text = try line(&encoded, &shape, 2, 3, 127, .none);
    var bytes: [16]u8 = undefined;
    try std.base64.standard.Decoder.decode(&bytes, text);
    try std.testing.expectEqual(0x0b, bytes[0]);
    const lng: f64 = @floatFromInt(std.mem.readInt(i24, bytes[1..4], .big));
    const lat: f64 = @floatFromInt(std.mem.readInt(i24, bytes[4..7], .big));
    try std.testing.expectApproxEqAbs(5.08531221, (lng - 0.5) * 360 / full_circle, 1e-5);
    try std.testing.expectApproxEqAbs(52.0938563, (lat - 0.5) * 360 / full_circle, 1e-5);
    try std.testing.expectEqual((2 << 3) | 3, bytes[7]);
    // South-east and back: 137 and 317 degrees, in steps of 11.25.
    try std.testing.expectEqual((2 << 5) | 12, bytes[8]);
    try std.testing.expectEqual(28, bytes[15]);
    try std.testing.expectEqual(2, bytes[9]);
    // The first point is rounded, and the other one is relative to it.
    try std.testing.expect(@abs(std.mem.readInt(i16, bytes[10..12], .big) - 127) <= 2);
    try std.testing.expect(@abs(std.mem.readInt(i16, bytes[12..14], .big) + 84) <= 2);
}
