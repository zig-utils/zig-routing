// Ported from pathToGPX in src/tyr/route_serializer.cc (Valhalla 3.9.3).
//! A route as GPX: every point of its line as a waypoint, and the
//! intersections of each leg as a route of points named after their way.
const std = @import("std");
const io = @import("../infra/io.zig");
const model = @import("trip.zig");
const shape = @import("shape.zig");
const Allocator = std.mem.Allocator;

pub const mime_type = "application/gpx+xml;charset=utf-8";
pub const attachment = "Content-Disposition: attachment; filename=route.gpx";

pub fn write(a: Allocator, out: *std.ArrayList(u8), route: model.TripRoute, deadline: io.Deadline) !void {
    try out.appendSlice(a, "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"no\"?><gpx version=\"1.1\" creator=\"libvalhalla\"><metadata/>");
    for (route.legs) |*leg| {
        const points = try shape.decode(a, leg.shape, deadline);
        defer a.free(points);
        for (points, 0..) |point, i| {
            if (i % 1024 == 0 and deadline.expired()) return error.DeadlineExceeded;
            try out.print(a, "<wpt lon=\"{d:.6}\" lat=\"{d:.6}\"></wpt>", .{ point.lng, point.lat });
        }
        try out.appendSlice(a, "<rte>");
        // The last intersection has no edge of its own.
        var way: u64 = std.math.maxInt(u64);
        for (leg.node, 0..) |node, i| {
            if (i % 1024 == 0 and deadline.expired()) return error.DeadlineExceeded;
            if (points.len == 0) break;
            var at = points.len - 1;
            if (node.edge) |edge| {
                way = edge.way_id;
                at = @min(at, edge.begin_shape_index);
            }
            try out.print(a, "<rtept lon=\"{d:.6}\" lat=\"{d:.6}\"><name>{d}</name></rtept>", .{ points[at].lng, points[at].lat, way });
        }
        try out.appendSlice(a, "</rte>");
    }
    try out.appendSlice(a, "</gpx>");
}
