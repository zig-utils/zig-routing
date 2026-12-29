// Ported from src/tyr/route_serializer_valhalla.cc (Valhalla 3.9.3).
const std = @import("std");
const Deadline = @import("../infra/io.zig").Deadline;
const geo = @import("../geo/root.zig");
const request = @import("request.zig");
const model = @import("trip.zig");
const directions = @import("directions.zig");
const linear_references = @import("linear_references.zig");
const recosts = @import("recosts.zig");
const heights = @import("../search/heights.zig");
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

    /// The time the other vehicles need, or null for those that may not go.
    fn otherTimes(self: *Encoder, span: recosts.Span) !void {
        const w = &self.writer;
        for (self.options.recostings, 0..) |recosting, i| {
            try self.check();
            const name = try std.fmt.allocPrint(w.gpa, "time_{s}", .{recosting.name});
            defer w.gpa.free(name);
            try w.key(name);
            if (try span.cost(i)) |cost| try w.float(cost.seconds) else try w.null_();
        }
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
            const seen = try self.maneuvers(&trip_leg, leg.maneuver);
            if (self.options.elevation_interval > 0) try writeHeights(w, trip_leg.node, self.options, self.deadline);
            try w.beginObjectField("summary");
            if (self.options.admin_crossings) try self.admins(&trip_leg);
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
            try w.field("has_time_restrictions", seen.time_restrictions);
            try w.field("has_toll", seen.toll or summary.has_toll);
            try w.field("has_highway", seen.highway or summary.has_highway);
            try w.field("has_ferry", seen.ferry or summary.has_ferry);
            try self.bounds(boxOf(summary));
            w.setPrecision(default_precision);
            try w.field("time", summary.time);
            w.setPrecision(self.lengthPrecision());
            try w.field("length", summary.length);
            w.setPrecision(default_precision);
            try w.field("cost", elapsed(trip_leg).cost);
            try self.otherTimes(.{ .legs = &.{trip_leg} });
            try w.endObject();
            try w.field("shape", leg.shape);
            try w.endObject();
        }
        try w.endArray();
    }

    const Portions = struct { time_restrictions: bool = false, toll: bool = false, highway: bool = false, ferry: bool = false };

    fn maneuvers(self: *Encoder, trip_leg: *const model.TripLeg, list: []const directions.Maneuver) !Portions {
        var seen: Portions = .{};
        if (list.len == 0) return seen;
        const w = &self.writer;
        try w.beginArrayField("maneuvers");
        for (list, 0..) |*maneuver, index| {
            try self.check();
            if (maneuver.end_path_index >= trip_leg.node.len or maneuver.begin_path_index > maneuver.end_path_index) return error.InvalidRoute;
            try w.beginObject();
            try w.field("type", @as(u64, @intCast(@backingInt(maneuver.type))));
            try w.field("instruction", maneuver.text_instruction);
            try self.text("verbal_transition_alert_instruction", maneuver.verbal_transition_alert_instruction);
            try self.text("verbal_succinct_transition_instruction", maneuver.verbal_succinct_transition_instruction);
            try self.text("verbal_pre_transition_instruction", maneuver.verbal_pre_transition_instruction);
            try self.text("verbal_post_transition_instruction", maneuver.verbal_post_transition_instruction);
            try self.names("street_names", maneuver.street_name);
            try self.names("begin_street_names", maneuver.begin_street_name);
            if (index != 0) {
                if (maneuver.begin_path_index == 0) return error.InvalidRoute;
                const previous = trip_leg.node[maneuver.begin_path_index - 1].edge orelse return error.InvalidRoute;
                try w.field("bearing_before", previous.end_heading);
            }
            if (index + 1 != list.len) try w.field("bearing_after", maneuver.begin_heading);

            w.setPrecision(default_precision);
            try w.field("time", maneuver.time);
            w.setPrecision(self.lengthPrecision());
            try w.field("length", maneuver.length);
            w.setPrecision(default_precision);
            try w.field("cost", elapsedAt(trip_leg.node[maneuver.end_path_index]).cost - elapsedAt(trip_leg.node[maneuver.begin_path_index]).cost);
            try w.field("begin_shape_index", maneuver.begin_shape_index);
            try w.field("end_shape_index", maneuver.end_shape_index);
            try self.otherTimes(.{ .nodes = .{ &trip_leg.node[maneuver.begin_path_index], &trip_leg.node[maneuver.end_path_index] } });
            if (maneuver.portions_toll) try w.field("toll", true);
            if (maneuver.portions_highway) try w.field("highway", true);
            if (maneuver.portions_ferry) try w.field("ferry", true);
            if (maneuver.portions_unpaved) try w.field("rough", true);
            if (maneuver.has_time_restrictions) try w.field("has_time_restrictions", true);
            seen.toll = seen.toll or maneuver.portions_toll;
            seen.highway = seen.highway or maneuver.portions_highway;
            seen.ferry = seen.ferry or maneuver.portions_ferry;
            seen.time_restrictions = seen.time_restrictions or maneuver.has_time_restrictions;

            if (maneuver.sign) |sign| {
                try w.beginObjectField("sign");
                try self.signs("exit_number_elements", sign.exit_numbers);
                try self.signs("exit_branch_elements", sign.exit_onto_streets);
                try self.signs("exit_toward_elements", sign.exit_toward_locations);
                try self.signs("exit_name_elements", sign.exit_names);
                try w.endObject();
            }
            if (maneuver.roundabout_exit_count > 0) try w.field("roundabout_exit_count", maneuver.roundabout_exit_count);
            try self.text("depart_instruction", maneuver.depart_instruction);
            try self.text("verbal_depart_instruction", maneuver.verbal_depart_instruction);
            try self.text("arrive_instruction", maneuver.arrive_instruction);
            try self.text("verbal_arrive_instruction", maneuver.verbal_arrive_instruction);
            if (maneuver.transit_info) |*info| try self.transit(info);
            if (maneuver.verbal_multi_cue) try w.field("verbal_multi_cue", true);
            const travel = travelNames(maneuver);
            try w.field("travel_mode", travel[0]);
            try w.field("travel_type", travel[1]);
            if (self.options.turn_lanes) try self.lanes(trip_leg, maneuver);
            try w.endObject();
        }
        try w.endArray();
        return seen;
    }

    fn text(self: *Encoder, comptime name: []const u8, value: []const u8) !void {
        if (value.len != 0) try self.writer.field(name, value);
    }

    fn names(self: *Encoder, name: []const u8, list: []const model.StreetName) !void {
        if (list.len == 0) return;
        try self.writer.beginArrayField(name);
        for (list) |street| {
            try self.check();
            try self.writer.value(street.value);
        }
        try self.writer.endArray();
    }

    fn signs(self: *Encoder, name: []const u8, list: []const model.SignElement) !void {
        if (list.len == 0) return;
        const w = &self.writer;
        try w.beginArrayField(name);
        for (list) |element| {
            try self.check();
            try w.beginObject();
            try w.field("text", element.text);
            if (element.consecutive_count > 0) try w.field("consecutive_count", element.consecutive_count);
            try w.endObject();
        }
        try w.endArray();
    }

    fn transit(self: *Encoder, info: *const directions.TransitInfo) !void {
        const w = &self.writer;
        try w.beginObjectField("transit_info");
        try self.text("onestop_id", info.onestop_id);
        try self.text("short_name", info.short_name);
        try self.text("long_name", info.long_name);
        try self.text("headsign", info.headsign);
        try w.field("color", info.color);
        try w.field("text_color", info.text_color);
        try self.text("description", info.description);
        try self.text("operator_onestop_id", info.operator_onestop_id);
        try self.text("operator_name", info.operator_name);
        try self.text("operator_url", info.operator_url);
        if (info.transit_stops.len != 0) {
            try w.beginArrayField("transit_stops");
            for (info.transit_stops) |stop| {
                try self.check();
                try w.beginObject();
                try w.field("type", if (stop.type == .kStation) "station" else "stop");
                try self.text("onestop_id", stop.station_onestop_id);
                try self.text("name", stop.station_name);
                try self.text("arrival_date_time", stop.arrival_date_time);
                try self.text("departure_date_time", stop.departure_date_time);
                try w.field("assumed_schedule", stop.assumed_schedule);
                if (stop.ll) |ll| {
                    w.setPrecision(coordinate_precision);
                    try w.field("lat", ll.lat orelse 0);
                    try w.field("lon", ll.lng orelse 0);
                }
                try w.endObject();
            }
            try w.endArray();
        }
        try w.endObject();
    }

    /// The lanes are those of the edge that leads to the maneuver.
    fn lanes(self: *Encoder, trip_leg: *const model.TripLeg, maneuver: *const directions.Maneuver) !void {
        if (maneuver.begin_path_index == 0) return;
        const edge = trip_leg.node[maneuver.begin_path_index - 1].edge orelse return;
        if (edge.turn_lanes.len <= 1) return;
        const w = &self.writer;
        try w.beginArrayField("lanes");
        for (edge.turn_lanes) |lane| {
            try w.beginObject();
            try w.field("directions", lane.directions_mask);
            switch (lane.state) {
                .kActive => try w.field("active", lane.active_direction),
                .kValid => try w.field("valid", lane.active_direction),
                else => {},
            }
            try w.endObject();
        }
        try w.endArray();
    }

    fn admins(self: *Encoder, leg: *const model.TripLeg) !void {
        const w = &self.writer;
        try w.beginArrayField("admins");
        for (leg.admin) |admin| {
            try self.check();
            try w.beginObject();
            try w.field("country_code", admin.country_code);
            try w.field("country_text", admin.country_text);
            try w.field("state_code", admin.state_code);
            try w.field("state_text", admin.state_text);
            try w.endObject();
        }
        try w.endArray();
        if (leg.admin.len < 2 or leg.node.len < 2) return;
        try w.beginArrayField("admin_crossings");
        for (leg.node[0 .. leg.node.len - 1], leg.node[1..], 0..) |node, next, i| {
            if (i % 1024 == 0) try self.check();
            if (node.admin_index == next.admin_index) continue;
            const edge: model.Edge = node.edge orelse .{};
            try w.beginObject();
            try w.field("from_admin_index", node.admin_index);
            try w.field("to_admin_index", next.admin_index);
            try w.field("begin_shape_index", edge.begin_shape_index);
            try w.field("end_shape_index", edge.end_shape_index);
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
        try self.otherTimes(.{ .legs = trip_legs });
        try w.endObject();
        try w.field("status_message", "Found route between points");
        try w.field("status", 0);
        try w.field("units", @tagName(self.options.units));
        try w.field("language", self.options.language);
    }
};

/// The heights along a leg. An unknown one is -500 in both units.
pub fn writeHeights(w: *Writer, nodes: []const model.Node, options: *const request.Options, deadline: Deadline) !void {
    const factor: f32 = if (options.units == .miles) geo.constants.feet_per_meter else 1;
    const found = try heights.along(w.gpa, nodes, options.elevation_interval, deadline);
    defer w.gpa.free(found);
    w.setPrecision(1);
    defer w.setPrecision(default_precision);
    try w.field("elevation_interval", options.elevation_interval * factor);
    try w.beginArrayField("elevation");
    for (found, 0..) |height, i| {
        if (i % 256 == 0 and deadline.expired()) return error.DeadlineExceeded;
        try w.value(if (height == heights.unknown) height else height * factor);
    }
    try w.endArray();
}

fn elapsed(leg: model.TripLeg) model.Cost {
    return if (leg.node.len == 0) .{} else elapsedAt(leg.node[leg.node.len - 1]);
}

pub fn elapsedAt(node: model.Node) model.Cost {
    const cost = node.cost orelse return .{};
    return cost.elapsed_cost orelse .{};
}

/// Ported from travel_mode_type in src/proto_conversions.cc (Valhalla 3.9.3).
fn travelNames(maneuver: *const directions.Maneuver) [2][]const u8 {
    return switch (maneuver.travel_mode) {
        .kPedestrian => .{ "pedestrian", if (maneuver.pedestrian_type == .kWheelchair) "wheelchair" else "foot" },
        .kBicycle => .{ "bicycle", switch (maneuver.bicycle_type) {
            .kCross => "cross",
            .kHybrid => "hybrid",
            .kMountain => "mountain",
            else => "road",
        } },
        .kTransit => .{ "transit", switch (maneuver.transit_type) {
            .kTram => "tram",
            .kMetro => "metro",
            .kBus => "bus",
            .kFerry => "ferry",
            .kCableCar => "cable_car",
            .kGondola => "gondola",
            .kFunicular => "funicular",
            else => "rail",
        } },
        else => .{ "drive", switch (maneuver.vehicle_type) {
            .kMotorcycle => "motorcycle",
            .kAutoBus => "bus",
            .kTruck => "truck",
            .kMotorScooter => "motor_scooter",
            else => "car",
        } },
    };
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
        if (options.linear_references) try linear_references.write(a, w, route.legs, deadline);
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
