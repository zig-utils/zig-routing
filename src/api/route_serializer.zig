// Ported from src/tyr/route_serializer_valhalla.cc (Valhalla 3.9.3).
const std = @import("std");
const Deadline = @import("../infra/io.zig").Deadline;
const geo = @import("../geo/root.zig");
const request = @import("request.zig");
const model = @import("trip.zig");
const directions = @import("directions.zig");
const Writer = @import("json_writer.zig").Writer;
const Warning = @import("proto/info.zig").CodedDescription.Values;

const coordinate_precision = 6;
const default_precision = 3;

const Encoder = struct {
    writer: Writer,
    options: *const request.Options,
    deadline: Deadline,

    fn check(self: *const Encoder) error{DeadlineExceeded}!void {
        if (self.deadline.expired()) return error.DeadlineExceeded;
    }

    fn lengthPrecision(self: *const Encoder) u16 {
        return if (self.options.units == .miles) 4 else 3;
    }

    /// Every leg starts at the location where the previous one ended, so
    /// only the first leg writes its origin.
    fn locations(self: *Encoder, described: []const directions.DirectionsLeg) !void {
        const w = &self.writer;
        w.setPrecision(coordinate_precision);
        try w.beginArrayField("locations");
        for (described, 0..) |leg, index| {
            if (leg.location.len == 0) continue;
            for (leg.location[@intFromBool(index != 0)..]) |location| {
                try self.check();
                const ll: model.LatLng = location.ll orelse .{};
                try w.beginObject();
                try w.field("type", switch (location.type) {
                    .kBreak => "break",
                    .kThrough => "through",
                    .kVia => "via",
                    .kBreakThrough => "break_through",
                    _ => return error.InvalidRoute,
                });
                try w.field("lat", ll.lat orelse 0);
                try w.field("lon", ll.lng orelse 0);
                if (location.name.len != 0) try w.field("name", location.name);
                if (location.street.len != 0) try w.field("street", location.street);
                if (location.heading) |heading| try w.field("heading", heading);
                if (location.date_time.len != 0) try w.field("date_time", location.date_time);
                if (location.time_zone_offset.len != 0) try w.field("time_zone_offset", location.time_zone_offset);
                if (location.time_zone_name.len != 0) try w.field("time_zone_name", location.time_zone_name);
                if (location.waiting_secs != 0) try w.field("waiting", @as(u64, @intFromFloat(@max(0, location.waiting_secs))));
                switch (location.side_of_street) {
                    .kNone, _ => {},
                    .kLeft => try w.field("side_of_street", "left"),
                    .kRight => try w.field("side_of_street", "right"),
                }
                const correlation: model.Correlation = location.correlation orelse .{};
                try w.field("original_index", correlation.original_index);
                try w.endObject();
            }
        }
        try w.endArray();
    }

    fn bounds(self: *Encoder, box: geo.AABB) !void {
        const w = &self.writer;
        w.setPrecision(coordinate_precision);
        try w.field("min_lat", box.miny);
        try w.field("min_lon", box.minx);
        try w.field("max_lat", box.maxy);
        try w.field("max_lon", box.maxx);
    }

    fn legs(self: *Encoder, trip_legs: []const model.TripLeg, directions_legs: []const directions.DirectionsLeg) !void {
        const w = &self.writer;
        try w.beginArrayField("legs");
        for (trip_legs, directions_legs) |trip_leg, leg| {
            try self.check();
            const summary: model.Summary = leg.summary orelse .{};
            try w.beginObject();
            try w.beginObjectField("summary");
            if (leg.level_changes.len != 0) {
                try w.beginArrayField("level_changes");
                for (leg.level_changes) |change| {
                    try self.check();
                    try w.beginArray();
                    try w.value(change.shape_index);
                    w.setPrecision(@intCast(std.math.clamp(change.precision, 1, 15)));
                    try w.value(change.level);
                    w.setPrecision(default_precision);
                    try w.endArray();
                }
                try w.endArray();
            }
            try w.field("has_time_restrictions", false);
            try w.field("has_toll", summary.has_toll);
            try w.field("has_highway", summary.has_highway);
            try w.field("has_ferry", summary.has_ferry);
            try self.bounds(boxOf(summary));
            w.setPrecision(default_precision);
            try w.field("time", summary.time);
            w.setPrecision(self.lengthPrecision());
            try w.field("length", summary.length);
            w.setPrecision(default_precision);
            try w.field("cost", elapsed(trip_leg).cost);
            try w.endObject();
            try w.field("shape", leg.shape);
            try w.endObject();
        }
        try w.endArray();
    }

    fn summaryOf(self: *Encoder, trip_legs: []const model.TripLeg, directions_legs: []const directions.DirectionsLeg) !void {
        const w = &self.writer;
        var time: f64 = 0;
        var length: f64 = 0;
        var cost: f64 = 0;
        var total: model.Summary = .{};
        var box: ?geo.AABB = null;
        for (trip_legs, directions_legs) |trip_leg, leg| {
            try self.check();
            const summary: model.Summary = leg.summary orelse .{};
            time += summary.time;
            length += summary.length;
            cost += elapsed(trip_leg).cost;
            const area = boxOf(summary);
            if (box) |*all| all.expand(area) else box = area;
            total.has_time_restrictions = total.has_time_restrictions or summary.has_time_restrictions;
            total.has_toll = total.has_toll or summary.has_toll;
            total.has_highway = total.has_highway or summary.has_highway;
            total.has_ferry = total.has_ferry or summary.has_ferry;
        }
        try w.beginObjectField("summary");
        try w.field("has_time_restrictions", total.has_time_restrictions);
        try w.field("has_toll", total.has_toll);
        try w.field("has_highway", total.has_highway);
        try w.field("has_ferry", total.has_ferry);
        try self.bounds(box orelse return error.InvalidRoute);
        w.setPrecision(default_precision);
        try w.field("time", time);
        w.setPrecision(self.lengthPrecision());
        try w.field("length", length);
        w.setPrecision(default_precision);
        try w.field("cost", cost);
        try w.endObject();
        try w.field("status_message", "Found route between points");
        try w.field("status", 0);
        try w.field("units", @tagName(self.options.units));
        try w.field("language", self.options.language);
    }
};

fn elapsed(leg: model.TripLeg) model.Cost {
    if (leg.node.len == 0) return .{};
    const cost = leg.node[leg.node.len - 1].cost orelse return .{};
    return cost.elapsed_cost orelse .{};
}

fn boxOf(summary: model.Summary) geo.AABB {
    const box: model.BoundingBox = summary.bbox orelse .{};
    const low: model.LatLng = box.min_ll orelse .{};
    const high: model.LatLng = box.max_ll orelse .{};
    return .{ .minx = low.lng orelse 0, .miny = low.lat orelse 0, .maxx = high.lng orelse 0, .maxy = high.lat orelse 0 };
}

/// Write the routes in Valhalla's own format. The first route is the trip
/// and the others are its alternates.
pub fn json(a: std.mem.Allocator, out: *std.ArrayList(u8), trip: model.Trip, result: directions.Directions, options: *const request.Options, warnings: []const Warning, deadline: Deadline) !void {
    if (trip.routes.len == 0 or trip.routes.len != result.routes.len) return error.InvalidRoute;
    var enc: Encoder = .{ .writer = .init(a, out), .options = options, .deadline = deadline };
    const w = &enc.writer;
    for (trip.routes, result.routes, 0..) |route, described, index| {
        if (route.legs.len == 0 or route.legs.len != described.legs.len) return error.InvalidRoute;
        if (index == 1) try w.beginArrayField("alternates");
        try w.beginObject();
        try w.beginObjectField("trip");
        try enc.locations(described.legs);
        try enc.legs(route.legs, described.legs);
        try enc.summaryOf(route.legs, described.legs);
        if (warnings.len != 0) {
            try w.beginArrayField("warnings");
            for (warnings) |warning| {
                try enc.check();
                try w.beginObject();
                try w.field("code", warning.code);
                try w.field("text", warning.description);
                try w.endObject();
            }
            try w.endArray();
        }
        try w.endObject();
        if (index > 0) try w.endObject();
    }
    if (trip.routes.len > 1) try w.endArray();
    if (options.id) |id| try w.field("id", id);
    try w.endObject();
}
