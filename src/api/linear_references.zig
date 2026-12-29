// Ported from openlr_edges and openlr in src/tyr/serializers.cc (Valhalla 3.9.3).
//! An OpenLR line reference for every edge of a route.
const std = @import("std");
const openlr = @import("../graph/openlr.zig");
const io = @import("../infra/io.zig");
const model = @import("trip.zig");
const shape = @import("shape.zig");
const Writer = @import("json_writer.zig").Writer;

pub fn write(a: std.mem.Allocator, w: *Writer, legs: []const model.TripLeg, deadline: io.Deadline) !void {
    try w.beginArrayField("linear_references");
    for (legs) |*leg| {
        const points = try shape.decode(a, leg.shape, deadline);
        defer a.free(points);
        for (leg.node) |node| {
            if (deadline.expired()) return error.DeadlineExceeded;
            // The last node has no edge.
            const edge = node.edge orelse break;
            if (edge.begin_shape_index > edge.end_shape_index or edge.end_shape_index >= points.len) return error.InvalidRoute;
            const class = std.math.cast(u3, @backingInt(edge.road_class)) orelse return error.InvalidRoute;
            var text: [openlr.max_encoded_bytes]u8 = undefined;
            try w.string(try openlr.line(&text, points[edge.begin_shape_index .. edge.end_shape_index + 1], class, formOfWay(&edge), @as(f64, edge.length_km) * 1000, deadline));
        }
    }
    try w.endArray();
}

fn formOfWay(edge: *const model.Edge) u8 {
    if (edge.roundabout) return 4;
    if (edge.use == .kRampUse or edge.use == .kTurnChannelUse) return 6;
    if (edge.road_class == .kMotorway) return 1;
    return switch (edge.traversability) {
        .kBoth => 2,
        .kNone => 7,
        else => 3,
    };
}

test "the form of a road" {
    try std.testing.expectEqual(4, formOfWay(&.{ .roundabout = true, .road_class = .kPrimary }));
    try std.testing.expectEqual(6, formOfWay(&.{ .use = .kRampUse, .road_class = .kMotorway }));
    try std.testing.expectEqual(1, formOfWay(&.{ .road_class = .kMotorway }));
    try std.testing.expectEqual(2, formOfWay(&.{ .road_class = .kPrimary, .traversability = .kBoth }));
    try std.testing.expectEqual(3, formOfWay(&.{ .road_class = .kPrimary, .traversability = .kForward }));
    try std.testing.expectEqual(7, formOfWay(&.{ .road_class = .kPrimary }));
}
