// Ported from src/tyr/route_serializer_osrm.cc, src/tyr/route_summary_cache.cc
// and src/tyr/serializers.cc (Valhalla 3.9.3).
//! Routes in the format of the OSRM HTTP API, for clients that speak it.
const std = @import("std");
const Deadline = @import("../infra/io.zig").Deadline;
const geo = @import("../geo/root.zig");
const lanes = @import("../graph/lanes.zig");
const turn = @import("../graph/turn.zig");
const datetime = @import("../graph/datetime.zig");
const unlimited_speed_limit = @import("../graph/constants.zig").unlimited_speed_limit;
const enhanced = @import("../narrative/enhanced.zig");
const verbal_instructions = @import("../narrative/verbal_instructions.zig");
const request = @import("request.zig");
const model = @import("trip.zig");
const directions = @import("directions.zig");
const country = @import("country.zig");
const shape = @import("shape.zig");
const linear_references = @import("linear_references.zig");
const recosts = @import("recosts.zig");
const attributes = @import("attributes.zig");
const elapsedAt = @import("route_serializer.zig").elapsedAt;
const matrix = @import("../search/matrix.zig");
const Writer = @import("json_writer.zig").Writer;
const Warning = @import("proto/info.zig").CodedDescription.Values;
const Allocator = std.mem.Allocator;
const Maneuver = directions.Maneuver;

/// The place in a banner from which on its lanes show, in metres.
const lane_banner_distance = 400;

const Step = struct {
    maneuver: *const Maneuver,
    departs: bool,
    arrives: bool,
    /// In metres.
    distance: f64 = 0,
    name: []const u8 = "",
    ref: []const u8 = "",
    pronunciation: []const u8 = "",
    mode: []const u8 = "",
    drive_on_right: bool = true,
    rotary: bool = false,
    bearing_before: u32 = 0,
    modifier: []const u8 = "",
    type: []const u8 = "",
    destinations: []const u8 = "",
    exits: []const u8 = "",

    fn sign(self: *const Step) model.Sign {
        return self.maneuver.sign orelse .{};
    }
};

/// A road at an intersection.
const Arm = struct {
    bearing: u32,
    entry: bool,
    way: enum { in, out, crossing },

    fn before(_: void, a: Arm, b: Arm) bool {
        return a.bearing < b.bearing;
    }
};

const Encoder = struct {
    a: Allocator,
    writer: Writer,
    options: *const request.Options,
    attrs: attributes.Controller,
    deadline: Deadline,
    arms: std.ArrayList(Arm) = .empty,

    fn check(self: *const Encoder) error{DeadlineExceeded}!void {
        if (self.deadline.expired()) return error.DeadlineExceeded;
    }

    fn number(self: *Encoder, name: []const u8, value: f64, comptime decimals: u8) !void {
        try self.writer.key(name);
        try self.writer.fixed(value, decimals);
    }

    /// What the other vehicles need, or null for those that may not go.
    fn others(self: *Encoder, span: recosts.Span) !void {
        const w = &self.writer;
        for (self.options.recostings, 0..) |recosting, i| {
            if (self.deadline.expired()) return error.DeadlineExceeded;
            const cost = try span.cost(i);
            inline for (.{ .{ "duration_", "seconds" }, .{ "weight_", "cost" } }) |part| {
                try w.key(try std.mem.concat(self.a, u8, &.{ part[0], recosting.name }));
                if (cost) |known| try w.fixed(@field(known, part[1]), 3) else try w.null_();
            }
        }
    }

    fn position(self: *Encoder, name: []const u8, point: geo.PointLL) !void {
        return pointField(&self.writer, name, point);
    }

    /// The lengths of directions are in the units of the request, and OSRM
    /// always answers in metres.
    fn metres(self: *const Encoder, length: f32) f64 {
        return 1000 * (if (self.options.units == .miles) length * geo.constants.km_per_mile else length);
    }

    fn waypoints(self: *Encoder, legs: []const model.TripLeg) !void {
        const w = &self.writer;
        try w.beginArrayField("waypoints");
        for (legs, 0..) |leg, index| {
            if (leg.location.len == 0) continue;
            // A leg starts where the one before it ended.
            for (leg.location[@intFromBool(index != 0)..]) |location| {
                try self.check();
                const correlation: model.Correlation = location.correlation orelse .{};
                if (correlation.edges.len == 0) {
                    try w.null_();
                    continue;
                }
                try waypoint(w, placeOf(location, correlation.edges[0]));
            }
        }
        try w.endArray();
    }

    fn placeOf(location: model.Location, edge: anytype) Place {
        return .{ .asked = pointOf(location.ll), .snapped = pointOf(edge.ll), .name = if (edge.names.len == 0) "" else edge.names[0] };
    }

    const Stop = struct { location: model.Location, correlation: model.Correlation, at: usize };

    /// The waypoints of /optimized_route in the order of the request, each
    /// with its place in the trip.
    fn visited(self: *Encoder, a: Allocator, legs: []const model.TripLeg) !void {
        var stops: std.ArrayList(Stop) = .empty;
        for (legs, 0..) |leg, index| {
            if (leg.location.len == 0) continue;
            for (leg.location[@intFromBool(index != 0)..]) |location|
                try stops.append(a, .{ .location = location, .correlation = location.correlation orelse .{}, .at = stops.items.len });
        }
        std.mem.sort(Stop, stops.items, {}, struct {
            fn lessThan(_: void, x: Stop, y: Stop) bool {
                return x.correlation.original_index < y.correlation.original_index;
            }
        }.lessThan);
        const w = &self.writer;
        try w.beginArrayField("waypoints");
        for (stops.items) |stop| {
            try self.check();
            if (stop.correlation.edges.len == 0) {
                try w.null_();
                continue;
            }
            try openWaypoint(w, placeOf(stop.location, stop.correlation.edges[0]));
            try w.field("trips_index", @as(u32, 0));
            try w.field("waypoint_index", stop.at);
            try w.endObject();
        }
        try w.endArray();
    }

    fn tracepoints(self: *Encoder, points: []const ?Tracepoint) !void {
        const w = &self.writer;
        try w.beginArrayField("tracepoints");
        for (points, 0..) |maybe, i| {
            if (i % 256 == 0) try self.check();
            const found = maybe orelse {
                try w.null_();
                continue;
            };
            try w.beginObject();
            try self.position("location", found.snapped);
            try w.field("name", found.name);
            try self.number("distance", found.distance, 3);
            try w.field("alternatives_count", found.alternatives);
            try w.field("waypoint_index", found.waypoint);
            try w.field("matchings_index", found.matching);
            try w.endObject();
        }
        try w.endArray();
    }

    fn route(self: *Encoder, trip_legs: []const model.TripLeg, described: []const directions.DirectionsLeg, summaries: []const []const u8, traced: bool) !void {
        const w = &self.writer;
        try w.beginObject();
        if (traced) try self.number("confidence", 1, 1);
        if (self.options.linear_references) try linear_references.write(self.a, w, trip_legs, self.deadline);
        try self.routeGeometry(described);
        var length: f64 = 0;
        var duration: f64 = 0;
        var weight: f64 = 0;
        for (trip_legs, described) |trip_leg, leg| {
            try self.check();
            const summary: model.Summary = leg.summary orelse .{};
            length += summary.length;
            duration += summary.time;
            weight += lastCost(&trip_leg).cost;
        }
        try self.number("distance", self.metres(@floatCast(length)), 3);
        try self.number("duration", duration, 3);
        try self.number("weight", weight, 3);
        try self.others(.{ .legs = trip_legs });
        try w.field("weight_name", @tagName(self.options.costing));
        try w.beginArrayField("legs");
        for (trip_legs, described, summaries) |*trip_leg, *leg, summary| try self.writeLeg(trip_leg, leg, summary);
        try w.endArray();
        if (self.options.voice_instructions) try w.field("voiceLocale", self.options.language);
        try w.endObject();
    }

    fn routeGeometry(self: *Encoder, legs: []const directions.DirectionsLeg) !void {
        const w = &self.writer;
        const format = self.options.shape_format;
        if (format == .no_shape) return;
        const generalize = self.options.generalize orelse 1;
        try w.key("geometry");
        if (legs.len == 1 and generalize > 0) return shape.write(self.a, w, legs[0].shape, format, self.deadline);

        var points: std.ArrayList(geo.PointLL) = .empty;
        defer points.deinit(self.a);
        var corners: std.ArrayList(usize) = .empty;
        defer corners.deinit(self.a);
        if (generalize >= 0) for (legs) |leg| {
            const line = try shape.decode(self.a, leg.shape, self.deadline);
            defer self.a.free(line);
            const first = points.items.len -| 1;
            for (leg.maneuver) |maneuver| try corners.append(self.a, first + maneuver.begin_shape_index);
            try points.appendSlice(self.a, if (points.items.len == 0 or line.len == 0) line else line[1..]);
        };
        if (generalize == 0 and points.items.len != 0) {
            const keep = try self.a.alloc(bool, points.items.len);
            defer self.a.free(keep);
            @memset(keep, false);
            for (corners.items) |index| {
                if (index >= keep.len) return error.InvalidRoute;
                keep[index] = true;
            }
            const tolerance = overview_tolerances[try fittedZoom(points.items, self.deadline)];
            try geo.line.douglasPeucker(self.a, &points, tolerance, keep);
        }
        try shape.writePoints(self.a, w, points.items, format, self.deadline);
    }

    fn writeLeg(self: *Encoder, trip_leg: *const model.TripLeg, described: *const directions.DirectionsLeg, summary: []const u8) !void {
        const w = &self.writer;
        try self.check();
        const totals: model.Summary = described.summary orelse .{};
        try w.beginObject();
        try w.field("summary", summary);
        try self.number("distance", self.metres(totals.length), 3);
        try self.number("duration", totals.time, 3);
        try self.number("weight", lastCost(trip_leg).cost, 3);
        try self.others(.{ .legs = trip_leg[0..1] });
        try w.beginArrayField("admins");
        for (trip_leg.admin) |admin| {
            try w.beginObject();
            if (admin.country_code.len != 0) {
                try w.field("iso_3166_1", admin.country_code);
                if (country.alpha3(admin.country_code)) |code| try w.field("iso_3166_1_alpha3", code);
            }
            try w.endObject();
        }
        try w.endArray();
        try self.steps(.{ .value = trip_leg, .deadline = self.deadline }, described);
        if (trip_leg.shape_attributes) |*values| {
            try w.key("annotation");
            try self.annotations(values);
        }
        try self.viaWaypoints(trip_leg.location);
        try self.incidents(trip_leg.incidents);
        if (trip_leg.closures.len != 0) {
            try w.beginArrayField("closures");
            for (trip_leg.closures) |closure| {
                try self.check();
                try w.beginObject();
                try w.field("geometry_index_start", closure.begin_shape_index orelse 0);
                try w.field("geometry_index_end", closure.end_shape_index orelse 0);
                try w.endObject();
            }
            try w.endArray();
        }
        try w.endObject();
    }

    /// What a step says about the road, and how the turn onto it is called.
    fn describe(self: *Encoder, leg_of: enhanced.Leg, list: []const Maneuver) ![]const Step {
        const out = try self.a.alloc(Step, list.len);
        for (list, out, 0..) |*maneuver, *step, i| {
            try self.check();
            const at = maneuver.begin_path_index;
            if (at >= leg_of.value.node.len or maneuver.end_path_index >= leg_of.value.node.len or at > maneuver.end_path_index)
                return error.InvalidRoute;
            const previous: ?*const Step = if (i == 0) null else &out[i - 1];
            const arrives = i + 1 == list.len;
            step.* = .{
                .maneuver = maneuver,
                .departs = i == 0,
                .arrives = arrives,
                .distance = self.metres(maneuver.length),
                .rotary = maneuver.type == .kRoundaboutEnter and maneuver.street_name.len != 0,
            };
            if (!arrives) {
                const edge = leg_of.currEdge(at) orelse return error.InvalidRoute;
                const names = roadNames(maneuver);
                step.name = try self.joinNames(names, false);
                step.ref = try self.joinNames(names, true);
                step.pronunciation = try self.joinPronunciations(names);
                step.mode = modeOf(maneuver, edge.value);
                step.drive_on_right = !edge.value.drive_on_left;
            } else if (previous) |before| {
                step.name = before.name;
                step.ref = before.ref;
                step.pronunciation = before.pronunciation;
                step.mode = before.mode;
                step.drive_on_right = before.drive_on_right;
            }
            if (leg_of.prevEdge(at, 1)) |edge| step.bearing_before = edge.value.end_heading;
            if (i != 0) step.modifier = modifierOf(maneuver, step.bearing_before, arrives);
            step.type = try typeOf(leg_of, step, previous);
            step.destinations = try self.destinations(step.sign());
            step.exits = try self.join(step.sign().exit_numbers, .all, "; ");
        }
        return out;
    }

    fn steps(self: *Encoder, leg_of: enhanced.Leg, described: *const directions.DirectionsLeg) !void {
        const w = &self.writer;
        const line = try shape.decode(self.a, described.shape, self.deadline);
        // The arrival is a line of two equal points, so the end counts twice.
        const points = try self.a.realloc(line, line.len + 1);
        if (line.len == 0) return error.InvalidRoute;
        points[points.len - 1] = points[points.len - 2];
        const list = try self.describe(leg_of, described.maneuver);
        try w.beginArrayField("steps");
        for (list, 0..) |*step, i| {
            try self.check();
            try self.writeStep(leg_of, step, if (i + 1 < list.len) &list[i + 1] else null, i, points);
        }
        try w.endArray();
    }

    fn writeStep(self: *Encoder, leg_of: enhanced.Leg, at: *const Step, next: ?*const Step, index: usize, points: []const geo.PointLL) !void {
        const w = &self.writer;
        const maneuver = at.maneuver;
        const first = maneuver.begin_shape_index;
        const end = @as(usize, maneuver.end_shape_index) + 1 + @intFromBool(at.arrives);
        if (first >= end or end > points.len) return error.InvalidRoute;
        try w.beginObject();
        try w.key("geometry");
        // Upstream leaves out only the geometry of the route for no_shape.
        try shape.writePoints(self.a, w, points[first..end], if (self.options.shape_format == .no_shape) .polyline5 else self.options.shape_format, self.deadline);
        try w.field("mode", at.mode);
        try w.field("driving_side", side(at.drive_on_right));
        try self.number("distance", at.distance, 3);
        try self.number("duration", maneuver.time, 3);
        const nodes = leg_of.value.node;
        try self.number("weight", elapsedAt(nodes[maneuver.end_path_index]).cost - elapsedAt(nodes[maneuver.begin_path_index]).cost, 3);
        try self.others(.{ .nodes = .{ &nodes[maneuver.begin_path_index], &nodes[maneuver.end_path_index] } });
        try w.field("name", at.name);
        if (at.ref.len != 0) try w.field("ref", at.ref);
        if (at.pronunciation.len != 0) try w.field("pronunciation", at.pronunciation);
        if (leg_of.value.shape_attributes) |values| if (values.speed_limit.len != 0) {
            const limit = country.speedLimit(leg_of.countryCode(maneuver.begin_path_index));
            try w.field("speedLimitSign", limit.sign);
            try w.field("speedLimitUnit", limit.unit);
        };
        if (at.rotary) try w.field("rotary_name", maneuver.street_name[0].value);

        try w.beginObjectField("maneuver");
        try self.position("location", points[first]);
        try w.field("bearing_before", at.bearing_before);
        try w.field("bearing_after", maneuver.begin_heading);
        try w.field("type", at.type);
        if (self.options.directions_type == .instructions) try w.field("instruction", maneuver.text_instruction);
        if (at.modifier.len != 0) try w.field("modifier", at.modifier);
        if (maneuver.type == .kRoundaboutEnter and maneuver.roundabout_exit_count != 0) try w.field("exit", maneuver.roundabout_exit_count);
        try w.endObject();

        // The way into a roundabout leads where its exit does.
        const leaving = next != null and maneuver.type == .kRoundaboutEnter and next.?.maneuver.type == .kRoundaboutExit;
        const leads_to = if (at.destinations.len == 0 and leaving) next.?.destinations else at.destinations;
        if (leads_to.len != 0) try w.field("destinations", leads_to);
        if (at.exits.len != 0) try w.field("exits", at.exits);
        // A step announces the maneuver at its end.
        if (self.options.banner_instructions) {
            try w.beginArrayField("bannerInstructions");
            if (next) |following| try self.banners(leg_of, at, following);
            try w.endArray();
        }
        if (self.options.voice_instructions) {
            try w.beginArrayField("voiceInstructions");
            if (next) |following| try self.voice(leg_of, at, following, index + 1);
            try w.endArray();
        }
        if (!at.departs) {
            const junction = try self.join(at.sign().junction_names, .all, ", ");
            if (junction.len != 0) try w.field("junction_name", junction);
            if (self.options.guidance_views and maneuver.guidance_views.len != 0) try self.guidanceViews(maneuver.guidance_views);
        }
        try self.intersections(leg_of, at, points);
        try w.endObject();
    }

    fn guidanceViews(self: *Encoder, views: []const directions.GuidanceView) !void {
        const w = &self.writer;
        try w.beginArrayField("guidance_views");
        for (views) |view| {
            try w.beginObject();
            try w.field("data_id", view.data_id);
            try w.field("type", switch (view.type) {
                .kJunction => "jct",
                .kSapa => "sapa",
                .kTollbranch => "tollbranch",
                .kAftertoll => "aftertoll",
                .kEnt => "ent",
                .kExit => "exit",
                .kCityreal => "cityreal",
                .kDirectionboard => "directionboard",
                .kSignboard => "signboard",
                _ => "",
            });
            try w.field("base_id", view.base_id);
            try w.beginArrayField("overlay_ids");
            for (view.overlay_ids) |id| try w.string(id);
            try w.endArray();
            try w.endObject();
        }
        try w.endArray();
    }

    fn intersections(self: *Encoder, leg_of: enhanced.Leg, at: *const Step, points: []const geo.PointLL) !void {
        const w = &self.writer;
        const nodes = leg_of.value.node;
        const end = @as(usize, at.maneuver.end_path_index) + @intFromBool(at.arrives);
        try w.beginArrayField("intersections");
        for (at.maneuver.begin_path_index..end) |i| {
            try self.check();
            const node = &nodes[i];
            const leaving: ?*const model.Edge = if (at.arrives) null else if (node.edge) |*edge| edge else return error.InvalidRoute;
            const arriving = leg_of.prevEdge(i, 1);
            const place = if (leaving) |edge| edge.begin_shape_index else points.len - 2;
            if (place >= points.len) return error.InvalidRoute;
            try w.beginObject();
            try self.position("location", points[place]);
            try w.field("geometry_index", place);
            if (self.attrs.has(.@"node.admin_index")) try w.field("admin_index", node.admin_index);
            if (leaving) |edge| if (self.attrs.has(.@"edge.is_urban")) try w.field("is_urban", edge.is_urban);
            const toll: ?[]const u8 = switch (node.type) {
                .kTollBooth => "toll_booth",
                .kTollGantry => "toll_gantry",
                else => null,
            };
            if (toll) |kind| {
                try w.beginObjectField("toll_collection");
                try w.field("type", kind);
                try w.endObject();
            }
            const costs: model.PathCost = node.cost orelse .{};
            const turning: model.Cost = costs.transition_cost orelse .{};
            if (turning.seconds > 0) try self.number("turn_duration", turning.seconds, 3);
            if (turning.cost > 0) try self.number("turn_weight", turning.cost, 3);
            if (i + 1 < end) {
                const from = elapsedAt(node.*);
                const to = elapsedAt(nodes[i + 1]);
                if (to.seconds > from.seconds) try self.number("duration", to.seconds - from.seconds, 3);
                if (to.cost > from.cost) try self.number("weight", to.cost - from.cost, 3);
            }
            if (leaving) |edge| if (i > 0) try self.restStop(leg_of.node(i).?, edge.travel_mode);
            try self.roads(leg_of.node(i).?, leaving, if (arriving) |edge| edge.value else null);
            if (leaving) |edge| {
                if (edge.tunnel) for (edge.tagged_value) |tag| if (tag.type == .kTunnel) {
                    try w.field("tunnel_name", tag.value);
                    break;
                };
                try self.classes(at.maneuver, edge);
            }
            if (arriving) |edge| if (try showsLanes(edge)) {
                try w.beginArrayField("lanes");
                for (edge.value.turn_lanes) |lane| {
                    try w.beginObject();
                    try w.field("active", lane.state == .kActive);
                    try w.field("valid", lane.state == .kActive or lane.state == .kValid);
                    if (lane.state != .kInvalid) try w.field("valid_indication", laneDirection(lane.active_direction));
                    try w.key("indications");
                    try laneIndications(w, !edge.value.drive_on_left, lane.directions_mask);
                    try w.endObject();
                }
                try w.endArray();
            };
            try w.endObject();
        }
        try w.endArray();
    }

    /// A rest or service area beside the road.
    fn restStop(self: *Encoder, node: enhanced.Node, mode: model.TravelMode) !void {
        const w = &self.writer;
        for (0..node.value.intersecting_edge.len) |i| {
            const crossing = node.intersection(i).?;
            const kind = switch (crossing.value.use) {
                .kRestAreaUse => "rest_area",
                .kServiceAreaUse => "service_area",
                else => continue,
            };
            if (!crossing.isTraversableOutbound(mode)) continue;
            try w.beginObjectField("rest_stop");
            try w.field("type", kind);
            const name = try self.destinations(crossing.value.sign orelse .{});
            if (name.len != 0) try w.field("name", name);
            try w.endObject();
            return;
        }
    }

    /// The roads that meet, clockwise from north, and which of them the
    /// route comes from and goes to.
    fn roads(self: *Encoder, node: enhanced.Node, leaving: ?*const model.Edge, arriving: ?*const model.Edge) !void {
        const w = &self.writer;
        self.arms.clearRetainingCapacity();
        if (leaving) |edge| {
            try self.arms.append(self.a, .{ .bearing = edge.begin_heading, .entry = true, .way = .out });
            if (arriving != null) for (0..node.value.intersecting_edge.len) |i| {
                const crossing = node.intersection(i).?;
                try self.arms.append(self.a, .{ .bearing = crossing.value.begin_heading, .entry = crossing.isTraversableOutbound(edge.travel_mode), .way = .crossing });
            };
        }
        if (arriving) |edge| try self.arms.append(self.a, .{ .bearing = (edge.end_heading + 180) % 360, .entry = leaving == null, .way = .in });
        std.sort.insertion(Arm, self.arms.items, {}, Arm.before);
        for (self.arms.items, 0..) |arm, i| switch (arm.way) {
            .in => try w.field("in", i),
            .out => try w.field("out", i),
            .crossing => {},
        };
        try w.beginArrayField("entry");
        for (self.arms.items) |arm| try w.boolean(arm.entry);
        try w.endArray();
        try w.beginArrayField("bearings");
        for (self.arms.items) |arm| try w.uint(arm.bearing);
        try w.endArray();
    }

    fn classes(self: *Encoder, maneuver: *const Maneuver, edge: *const model.Edge) !void {
        const w = &self.writer;
        const applies = [_]struct { bool, []const u8 }{
            .{ edge.tunnel, "tunnel" },
            .{ maneuver.portions_toll or edge.toll, "toll" },
            .{ edge.road_class == .kMotorway, "motorway" },
            .{ edge.use == .kFerryUse, "ferry" },
            .{ edge.destination_only, "restricted" },
        };
        var any = false;
        for (applies) |class| {
            if (!class[0]) continue;
            if (!any) try w.beginArrayField("classes");
            any = true;
            try w.string(class[1]);
        }
        if (any) try w.endArray();
    }

    const Banner = struct {
        primary: []const u8,
        secondary: []const u8,
        ref: []const u8,
        degrees: ?u32,
        step: *const Step,
    };

    /// What to show on the way to the maneuver that ends this step.
    fn banners(self: *Encoder, leg_of: enhanced.Leg, at: *const Step, next: *const Step) !void {
        var banner: Banner = .{
            .primary = next.name,
            .secondary = next.destinations,
            .ref = next.ref,
            .degrees = try roundaboutDegrees(leg_of, at.maneuver, next.maneuver),
            .step = next,
        };
        if (banner.primary.len == 0 and banner.secondary.len != 0) {
            banner.primary = banner.secondary;
            banner.secondary = "";
        }
        if (banner.primary.len == 0 and banner.ref.len != 0) {
            banner.primary = banner.ref;
            banner.ref = "";
        }
        if (next.arrives or banner.primary.len == 0) banner.primary = next.maneuver.text_instruction;
        const approach = leg_of.prevEdge(next.maneuver.begin_path_index, 1);
        const lane_edge: ?*const model.Edge = if (approach) |edge| if (try showsLanes(edge)) edge.value else null else null;
        const apart = lane_edge != null and at.distance > lane_banner_distance;
        try self.writeBanner(&banner, at.distance, if (apart) null else lane_edge);
        if (apart) try self.writeBanner(&banner, lane_banner_distance, lane_edge);
    }

    fn writeBanner(self: *Encoder, shown: *const Banner, distance: f64, lane_edge: ?*const model.Edge) !void {
        const w = &self.writer;
        const next = shown.step;
        try w.beginObject();
        try self.number("distanceAlongGeometry", distance, 3);
        try w.beginObjectField("primary");
        try w.field("text", shown.primary);
        try w.beginArrayField("components");
        if (next.exits.len != 0 and !next.arrives) {
            try self.component("exit", "Exit");
            try self.component("exit-number", next.exits);
        }
        try self.component("text", shown.primary);
        if (shown.ref.len != 0 and !next.arrives) {
            try self.component("delimiter", "/");
            try self.component("text", shown.ref);
        }
        try w.endArray();
        if (next.type.len != 0) try w.field("type", next.type);
        if (next.modifier.len != 0) try w.field("modifier", next.modifier);
        if (shown.degrees) |degrees| {
            try w.field("degrees", degrees);
            try w.field("driving_side", side(next.drive_on_right));
        }
        try w.endObject();
        if (shown.secondary.len != 0) {
            try w.beginObjectField("secondary");
            try w.field("text", shown.secondary);
            try w.beginArrayField("components");
            try self.component("text", shown.secondary);
            try w.endArray();
            try w.endObject();
        }
        if (lane_edge) |edge| {
            try w.beginObjectField("sub");
            try w.field("text", "");
            try w.beginArrayField("components");
            for (edge.turn_lanes) |lane| {
                try w.beginObject();
                try w.field("type", "lane");
                try w.field("text", "");
                try w.field("active", lane.state == .kActive);
                if (lane.state != .kInvalid) try w.field("active_direction", laneDirection(lane.active_direction));
                try w.key("directions");
                try laneIndications(w, !edge.drive_on_left, lane.directions_mask);
                try w.endObject();
            }
            try w.endArray();
            try w.endObject();
        }
        try w.endObject();
    }

    fn component(self: *Encoder, kind: []const u8, text: []const u8) !void {
        const w = &self.writer;
        try w.beginObject();
        try w.field("type", kind);
        try w.field("text", text);
        try w.endObject();
    }

    /// What to say during a step. The distances count from its end.
    fn voice(self: *Encoder, leg_of: enhanced.Leg, at: *const Step, next: *const Step, index: usize) !void {
        const seconds_before_alert = 35;
        const seconds_before_transition = 10;
        const seconds_of_transition = 3;
        const min_transition_distance = 40;
        const post_transition_distance = 110;
        const step_distance = at.distance;
        const maneuver = next.maneuver;
        var alert: ?f32 = try distanceBefore(leg_of, at, seconds_before_alert);
        var transition = try distanceBefore(leg_of, at, seconds_before_transition);
        if (transition < min_transition_distance and step_distance > min_transition_distance) transition = min_transition_distance;
        if (alert.? < min_transition_distance) alert = null;

        // The way starts with the first instruction, however short it is.
        if (index == 1 and at.maneuver.verbal_pre_transition_instruction.len != 0) {
            try self.say(at.maneuver.verbal_pre_transition_instruction, step_distance);
        } else if (alert) |distance| {
            if (step_distance > distance + post_transition_distance and at.maneuver.verbal_post_transition_instruction.len != 0)
                try self.say(at.maneuver.verbal_post_transition_instruction, step_distance - 10);
        }
        if (alert) |found| if (maneuver.verbal_transition_alert_instruction.len != 0 and at.maneuver.time > seconds_before_alert + seconds_of_transition) {
            const distance = if (index == 1 and found == step_distance) found / 2 else found;
            // Upstream reads out the kilometres as if they were miles.
            const km = distance / 1000;
            const spoken = if (self.options.units == .miles) km * geo.constants.mile_per_km else km;
            const text = try verbal_instructions.approachAlert(self.a, .{
                .language = self.options.language,
                .units = self.options.units,
            }, spoken, maneuver.verbal_transition_alert_instruction, self.deadline);
            try self.say(text, distance);
        };
        if (maneuver.verbal_pre_transition_instruction.len != 0) {
            if (index == 1 and transition >= step_distance / 2) transition = @floatCast(step_distance / 4);
            try self.say(maneuver.verbal_pre_transition_instruction, transition);
        }
    }

    fn say(self: *Encoder, text: []const u8, distance: f64) !void {
        const w = &self.writer;
        try w.beginObject();
        try self.number("distanceAlongGeometry", distance, 1);
        try w.field("announcement", text);
        var speech: std.ArrayList(u8) = .empty;
        defer speech.deinit(self.a);
        try speech.ensureTotalCapacity(self.a, text.len + 32);
        try speech.appendSlice(self.a, "<speak>");
        // A bare ampersand in a street name is not valid SSML.
        for (text) |c| switch (c) {
            '&' => try speech.appendSlice(self.a, "&amp;"),
            '<' => try speech.appendSlice(self.a, "&lt;"),
            '>' => try speech.appendSlice(self.a, "&gt;"),
            else => try speech.append(self.a, c),
        };
        try speech.appendSlice(self.a, "</speak>");
        try w.field("ssmlAnnouncement", speech.items);
        try w.endObject();
    }

    fn annotations(self: *Encoder, values: *const model.ShapeAttributes) !void {
        const w = &self.writer;
        try w.beginObject();
        // Milliseconds, decimetres and decimetres per second.
        if (values.time.len != 0) try self.scaled("duration", values.time, 1000, 3);
        if (values.length.len != 0) try self.scaled("distance", values.length, 10, 1);
        if (values.congestion.len != 0) {
            try w.beginArrayField("congestion");
            for (values.congestion, 0..) |value, i| {
                if (i % 1024 == 0) try self.check();
                try w.uint(value);
            }
            try w.endArray();
        }
        if (values.speed.len != 0) try self.scaled("speed", values.speed, 10, 1);
        if (values.speed_limit.len != 0) {
            try w.beginArrayField("maxspeed");
            for (values.speed_limit, 0..) |limit, i| {
                if (i % 1024 == 0) try self.check();
                try w.beginObject();
                if (limit == unlimited_speed_limit) {
                    try w.field("none", true);
                } else if (limit != 0) {
                    try w.field("unit", "km/h");
                    try w.field("speed", limit);
                } else try w.field("unknown", true);
                try w.endObject();
            }
            try w.endArray();
        }
        try w.endObject();
    }

    fn scaled(self: *Encoder, name: []const u8, values: []const u32, divisor: f64, comptime decimals: u8) !void {
        const w = &self.writer;
        try w.beginArrayField(name);
        for (values, 0..) |value, i| {
            if (i % 1024 == 0) try self.check();
            try w.fixed(@as(f64, @floatFromInt(value)) / divisor, decimals);
        }
        try w.endArray();
    }

    fn viaWaypoints(self: *Encoder, locations: []const model.Location) !void {
        const w = &self.writer;
        try w.beginArrayField("via_waypoints");
        for (locations) |location| {
            if (location.type != .kVia and location.type != .kThrough) continue;
            const correlation: model.Correlation = location.correlation orelse .{};
            try w.beginObject();
            try w.field("geometry_index", correlation.leg_shape_index);
            try self.number("distance_from_start", correlation.distance_from_leg_origin, 3);
            try w.field("waypoint_index", correlation.original_index);
            try w.endObject();
        }
        try w.endArray();
    }

    fn incidents(self: *Encoder, list: []const model.Incident) !void {
        if (list.len == 0) return;
        const w = &self.writer;
        try w.beginArrayField("incidents");
        for (list) |incident| {
            try self.check();
            const meta: model.IncidentMetadata = incident.metadata orelse .{};
            try w.beginObject();
            var id: [20]u8 = undefined;
            try w.field("id", @as([]const u8, std.fmt.bufPrint(&id, "{d}", .{meta.id}) catch unreachable));
            inline for (.{ "type", "impact" }) |key| {
                // An unknown impact is not worth a word.
                const unknown = if (comptime std.mem.eql(u8, key, "impact")) meta.impact == .UNKNOWN else false;
                if (!unknown) {
                    var text: [32]u8 = undefined;
                    const name = std.enums.tagName(@TypeOf(@field(meta, key)), @field(meta, key)) orelse return error.InvalidRoute;
                    try w.field(key, @as([]const u8, std.ascii.lowerString(&text, name)));
                }
            }
            inline for (.{ "iso_3166_1_alpha2", "iso_3166_1_alpha3", "description", "long_description", "sub_type", "sub_type_description", "clear_lanes" }) |key| {
                if (@field(meta, key).len != 0) try w.field(key, @field(meta, key));
            }
            inline for (.{ "creation_time", "start_time", "end_time" }) |key| {
                const at: u64 = @field(meta, key);
                if (at != 0) try self.moment(key, at);
            }
            if (meta.alertc_codes.len != 0) {
                try w.beginArrayField("alertc_codes");
                for (meta.alertc_codes) |code| try w.uint(code);
                try w.endArray();
            }
            try w.beginArrayField("lanes_blocked");
            for (meta.lanes_blocked) |lane| try w.string(lane);
            try w.endArray();
            if (meta.num_lanes_blocked != 0) try w.field("num_lanes_blocked", meta.num_lanes_blocked);
            if (meta.length != 0) try w.field("length", meta.length);
            if (meta.road_closed) try w.field("closed", true);
            if (meta.congestion) |congestion| {
                try w.beginObjectField("congestion");
                try w.field("value", congestion.value);
                try w.endObject();
            }
            try w.field("geometry_index_start", incident.begin_shape_index);
            try w.field("geometry_index_end", incident.end_shape_index);
            if (meta.display_ll) |shown| if (shown.lat != null and shown.lng != null) {
                try w.beginObjectField("display_ll");
                try self.number("lat", shown.lat.?, shape.precision);
                try self.number("lon", shown.lng.?, shape.precision);
                try w.endObject();
            };
            try w.endObject();
        }
        try w.endArray();
    }

    fn moment(self: *Encoder, comptime name: []const u8, seconds: u64) !void {
        const instant = std.math.cast(i64, seconds) orelse return error.InvalidRoute;
        var text: [20]u8 = undefined;
        const minutes = datetime.formatIso(text[0..16], instant, 0, false) catch return error.InvalidRoute;
        std.debug.assert(minutes.len == 16);
        const second: u8 = @intCast(seconds % 60);
        text[16..20].* = .{ ':', '0' + second / 10, '0' + second % 10, 'Z' };
        try self.writer.field(name, @as([]const u8, &text));
    }

    const Which = enum { all, refs, names };

    fn join(self: *Encoder, list: []const model.SignElement, which: Which, comptime delimiter: []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (list) |element| {
            switch (which) {
                .all => {},
                .refs => if (!element.is_route_number) continue,
                .names => if (element.is_route_number) continue,
            }
            if (out.items.len != 0) try out.appendSlice(self.a, delimiter);
            try out.appendSlice(self.a, element.text);
        }
        return out.items;
    }

    fn joinNames(self: *Encoder, list: []const model.StreetName, refs: bool) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (list) |name| {
            if (name.is_route_number != refs) continue;
            if (out.items.len != 0) try out.appendSlice(self.a, "; ");
            try out.appendSlice(self.a, name.value);
        }
        return out.items;
    }

    fn joinPronunciations(self: *Encoder, list: []const model.StreetName) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (list) |name| {
            const spoken = name.pronunciation orelse continue;
            if (name.is_route_number) continue;
            if (out.items.len != 0) try out.appendSlice(self.a, "; ");
            try out.appendSlice(self.a, spoken.value);
        }
        return out.items;
    }

    /// The places on a sign as "refs: names", such as
    /// "I 99, US 220, US 30: Altoona, Johnstown".
    fn destinations(self: *Encoder, sign: model.Sign) ![]const u8 {
        const exit = sign.exit_onto_streets.len != 0 or sign.exit_toward_locations.len != 0 or sign.exit_names.len != 0;
        const onto = if (exit) sign.exit_onto_streets else sign.guide_onto_streets;
        const toward = if (exit) sign.exit_toward_locations else sign.guide_toward_locations;
        const refs = try self.pair(try self.join(onto, .refs, ", "), try self.join(toward, .refs, ", "), ", ");
        var names = try self.pair(try self.join(onto, .names, ", "), try self.join(toward, .names, ", "), ", ");
        if (exit and names.len == 0) names = try self.join(sign.exit_names, .names, ", ");
        return self.pair(refs, names, ": ");
    }

    fn pair(self: *Encoder, first: []const u8, second: []const u8, delimiter: []const u8) ![]const u8 {
        if (first.len == 0) return second;
        if (second.len == 0) return first;
        return std.mem.concat(self.a, u8, &.{ first, delimiter, second });
    }
};

fn pointOf(ll: ?model.LatLng) geo.PointLL {
    const value: model.LatLng = ll orelse .{};
    return .init(value.lng orelse 0, value.lat orelse 0);
}

fn side(right: bool) []const u8 {
    return if (right) "right" else "left";
}

fn lastCost(trip_leg: *const model.TripLeg) model.Cost {
    return if (trip_leg.node.len == 0) .{} else elapsedAt(trip_leg.node[trip_leg.node.len - 1]);
}

/// A roundabout goes by the names of the road that leaves it.
fn roadNames(maneuver: *const Maneuver) []const model.StreetName {
    if (maneuver.type == .kRoundaboutEnter) return maneuver.roundabout_exit_street_names;
    return if (maneuver.begin_street_name.len != 0) maneuver.begin_street_name else maneuver.street_name;
}

fn modeOf(maneuver: *const Maneuver, edge: *const model.Edge) []const u8 {
    if (edge.use == .kFerryUse) return "ferry";
    return switch (maneuver.travel_mode) {
        .kDrive => "driving",
        .kPedestrian => "walking",
        .kBicycle => "cycling",
        .kTransit => "transit",
        else => "",
    };
}

fn turnModifier(kind: turn.Type) []const u8 {
    return switch (kind) {
        .straight => "straight",
        .slight_right => "slight right",
        .right => "right",
        .sharp_right => "sharp right",
        .reverse => "uturn",
        .sharp_left => "sharp left",
        .left => "left",
        .slight_left => "slight left",
    };
}

fn modifierOf(maneuver: *const Maneuver, bearing_before: u32, arrives: bool) []const u8 {
    const kind = turn.classify(turn.degree(bearing_before, maneuver.begin_heading));
    return switch (maneuver.type) {
        .kStart, .kDestination => "",
        .kSlightRight, .kStayRight, .kExitRight, .kMergeRight => "slight right",
        .kRight, .kStartRight, .kDestinationRight => "right",
        .kSharpRight => "sharp right",
        .kUturnRight, .kUturnLeft => if (arrives) "" else "uturn",
        .kSharpLeft => "sharp left",
        .kLeft, .kStartLeft, .kDestinationLeft => "left",
        .kSlightLeft, .kStayLeft, .kExitLeft, .kMergeLeft => "slight left",
        .kRampRight => if (kind == .right) "right" else "slight right",
        .kRampLeft => if (kind == .left) "left" else "slight left",
        .kRoundaboutEnter, .kRoundaboutExit, .kFerryEnter, .kFerryExit => turnModifier(kind),
        else => "straight",
    };
}

fn typeOf(leg_of: enhanced.Leg, step: *const Step, previous: ?*const Step) ![]const u8 {
    if (step.departs) return "depart";
    if (step.arrives) return "arrive";
    const prior = previous.?;
    const maneuver = step.maneuver;
    if (prior.mode.len != 0 and !std.mem.eql(u8, step.mode, prior.mode)) return "notification";
    switch (maneuver.type) {
        .kRoundaboutEnter => return if (step.rotary) "rotary" else "roundabout",
        .kRoundaboutExit => return if (prior.rotary) "exit rotary" else "exit roundabout",
        .kMerge, .kMergeLeft, .kMergeRight => return "merge",
        .kStayStraight, .kStayRight, .kStayLeft => return "fork",
        .kExitRight, .kExitLeft => return "off ramp",
        .kRampStraight, .kRampRight, .kRampLeft => return if (maneuver.turn_degree > 329 or maneuver.turn_degree < 31) "on ramp" else "turn",
        .kContinue, .kBecomes => return "new name",
        else => {},
    }
    const node = &leg_of.value.node[maneuver.begin_path_index];
    const arriving = (leg_of.prevEdge(maneuver.begin_path_index, 1) orelse return error.InvalidRoute).value;
    const leaving = (leg_of.currEdge(maneuver.begin_path_index) orelse return error.InvalidRoute).value;
    const passed = prior.maneuver.end_path_index - prior.maneuver.begin_path_index;
    if (passed > 1 and arriving.use != .kRampUse and node.intersecting_edge.len == 1 and !node.intersecting_edge[0].prev_name_consistency) {
        // A road ends where one can only turn right or left.
        const taken = turn.classify(turn.degree(arriving.end_heading, leaving.begin_heading));
        const other = turn.classify(turn.degree(arriving.end_heading, node.intersecting_edge[0].begin_heading));
        if ((taken == .right and other == .left) or (taken == .left and other == .right)) return "end of road";
    }
    const renamed = arriving.name.len != 0 and arriving.name.len == leaving.name.len and
        !std.mem.eql(u8, arriving.name[0].value, leaving.name[0].value);
    if (node.intersecting_edge.len == 0 and renamed) return "new name";
    return if (maneuver.to_stay_on or std.mem.eql(u8, step.modifier, "uturn")) "continue" else "turn";
}

/// How far a maneuver goes around a roundabout: 180 is straight on. Compares
/// the roads before and after it, and is null for any other maneuver.
fn roundaboutDegrees(leg_of: enhanced.Leg, previous: *const Maneuver, maneuver: *const Maneuver) !?u32 {
    const enters = maneuver.type == .kRoundaboutEnter;
    if (!enters and maneuver.type != .kRoundaboutExit) return null;
    const begin = if (enters) maneuver.begin_path_index else previous.begin_path_index;
    const before = if (leg_of.prevEdge(begin, 1)) |edge| edge.value.end_heading else (leg_of.currEdge(begin) orelse return error.InvalidRoute).value.begin_heading;
    const after = if (!enters) maneuver.begin_heading else if (leg_of.currEdge(maneuver.end_path_index)) |edge| edge.value.begin_heading else 0;
    const degrees = turn.degree(after, before + 180);
    const edge = leg_of.currEdge(maneuver.begin_path_index) orelse return error.InvalidRoute;
    return if (edge.value.drive_on_left) 360 - degrees else degrees;
}

/// The distance to the end of a step at which so many seconds are left,
/// from the time that each of its edges takes.
fn distanceBefore(leg_of: enhanced.Leg, step: *const Step, seconds: f64) !f32 {
    const nodes = leg_of.value.node;
    const begin = step.maneuver.begin_path_index;
    var at: usize = step.maneuver.end_path_index;
    const whole: f32 = @floatCast(step.distance);
    const arrival = elapsedAt(nodes[at]).seconds;
    if (arrival - elapsedAt(nodes[begin]).seconds < seconds) return whole;
    var km: f32 = 0;
    var previous_km: f32 = 0;
    var passed: f64 = 0;
    var previous_passed: f64 = 0;
    while (passed < seconds and at > begin) {
        if (at % 256 == 0 and leg_of.deadline.expired()) return error.DeadlineExceeded;
        at -= 1;
        previous_passed = passed;
        previous_km = km;
        passed = arrival - elapsedAt(nodes[at]).seconds;
        km += (nodes[at].edge orelse return error.InvalidRoute).length_km;
    }
    // Leave out the part of the last edge that takes the surplus time.
    const surplus = (passed - seconds) / (passed - previous_passed);
    km -= @floatCast((km - previous_km) * surplus);
    return @min(whole, km * 1000);
}

fn showsLanes(edge: enhanced.Edge) !bool {
    return edge.value.turn_lanes.len != 0 and try edge.hasActiveTurnLane() and !try edge.hasNonDirectionalTurnLane();
}

const directed = [_]struct { lanes.Mask, []const u8 }{
    .{ lanes.sharp_left, "sharp left" },
    .{ lanes.left, "left" },
    .{ lanes.slight_left, "slight left" },
    .{ lanes.through, "straight" },
    .{ lanes.slight_right, "slight right" },
    .{ lanes.right, "right" },
    .{ lanes.sharp_right, "sharp right" },
};

fn laneDirection(mask: u32) []const u8 {
    if (mask == lanes.reverse) return "uturn";
    for (directed) |entry| if (entry[0] == mask) return entry[1];
    return "";
}

/// The arrows of a lane from left to right.
fn laneIndications(w: *Writer, drive_on_right: bool, mask: u32) !void {
    const reverses = mask & lanes.reverse != 0;
    try w.beginArray();
    if (reverses and drive_on_right) try w.string("uturn");
    for (directed) |entry| if (mask & entry[0] != 0) try w.string(entry[1]);
    if (reverses and !drive_on_right) try w.string("uturn");
    try w.endArray();
}

const max_overview_zoom = 18;

/// What the overview of a route may be off by at each zoom level, in metres.
const overview_tolerances = [max_overview_zoom + 1]f64{
    703125.0, 351562.5, 175781.2, 87890.6, 43945.3, 21972.6, 10986.3, 5493.1, 2746.5, 1373.2,
    686.6,    343.3,    171.6,    85.8,    42.9,    21.4,    10.7,    5.3,    2.6,
};

/// The zoom level at which a line fills a large screen.
fn fittedZoom(points: []const geo.PointLL, deadline: Deadline) !usize {
    const tile = 256.0;
    const world = tile * @as(f64, 1 << max_overview_zoom);
    var west: f64 = std.math.inf(f64);
    var south: f64 = std.math.inf(f64);
    var east: f64 = -std.math.inf(f64);
    var north: f64 = -std.math.inf(f64);
    for (points, 0..) |p, i| {
        if (i % 1024 == 0 and deadline.expired()) return error.DeadlineExceeded;
        west = @min(west, p.lng);
        east = @max(east, p.lng);
        south = @min(south, p.lat);
        north = @max(north, p.lat);
    }
    const width = (east - west) / 360 * world / (8 * tile);
    const height = (mercator(north) - mercator(south)) / 360 * world / (5 * tile);
    const zoom = max_overview_zoom - @max(@log(width), @log(height)) / @log(2.0);
    if (!std.math.isFinite(zoom)) return 1;
    return @intFromFloat(std.math.clamp(zoom, 1, max_overview_zoom));
}

/// The latitude on a map in the web Mercator projection, in degrees.
fn mercator(lat: f64) f64 {
    const limit = 85.051128779806592378;
    const sine = @sin(std.math.degreesToRadians(std.math.clamp(lat, -limit, limit)));
    return std.math.radiansToDegrees(0.5 * @log((1 + sine) / (1 - sine)));
}

/// How far a leg goes on a road of some name.
const Segment = struct {
    name: []const u8,
    first: u32,
    distance: f32,

    fn longer(_: void, a: Segment, b: Segment) bool {
        return a.distance > b.distance;
    }

    fn earlier(_: void, a: Segment, b: Segment) bool {
        return a.first < b.first;
    }
};

/// Name the longest roads of every leg: two of them, or as many as it takes
/// to tell the leg from the same leg of the other routes.
fn summarize(a: Allocator, routes: []const directions.DirectionsRoute, deadline: Deadline) ![]const []const []const u8 {
    const usual = 2;
    const segments = try a.alloc([]const []const Segment, routes.len);
    for (routes, segments) |route, *out| {
        const legs = try a.alloc([]const Segment, route.legs.len);
        for (route.legs, legs) |leg, *list| list.* = try namedSegments(a, leg.maneuver, deadline);
        out.* = legs;
    }
    const summaries = try a.alloc([]const []const u8, routes.len);
    for (segments, summaries, 0..) |legs, *out, i| {
        const texts = try a.alloc([]const u8, legs.len);
        for (legs, texts, 0..) |mine, *text, leg| {
            var needed = @min(usual, mine.len);
            for (segments, 0..) |others, j| {
                if (deadline.expired()) return error.DeadlineExceeded;
                if (i == j or leg >= others.len) continue;
                const comparable = @min(mine.len, others[leg].len);
                var count = @min(needed, comparable);
                while (count < comparable and std.mem.eql(u8, try summaryOf(a, mine, count), try summaryOf(a, others[leg], count))) count += 1;
                needed = @max(needed, count);
            }
            text.* = try summaryOf(a, mine, needed);
        }
        out.* = texts;
    }
    return summaries;
}

fn namedSegments(a: Allocator, maneuvers: []const Maneuver, deadline: Deadline) ![]const Segment {
    var found: std.StringArrayHashMapUnmanaged(Segment) = .empty;
    defer found.deinit(a);
    for (maneuvers, 0..) |maneuver, i| {
        if (i % 256 == 0 and deadline.expired()) return error.DeadlineExceeded;
        if (maneuver.street_name.len == 0) continue;
        const name = maneuver.street_name[0].value;
        const entry = try found.getOrPut(a, name);
        if (entry.found_existing) entry.value_ptr.distance += maneuver.length else entry.value_ptr.* = .{ .name = name, .first = @intCast(i), .distance = maneuver.length };
    }
    const list = try a.dupe(Segment, found.values());
    std.mem.sort(Segment, list, {}, Segment.longer);
    return list;
}

/// The names of the `count` longest segments in travel order.
fn summaryOf(a: Allocator, longest: []const Segment, count: usize) ![]const u8 {
    if (count == 0 or count > longest.len) return "";
    const chosen = try a.dupe(Segment, longest[0..count]);
    defer a.free(chosen);
    std.mem.sort(Segment, chosen, {}, Segment.earlier);
    var out: std.ArrayList(u8) = .empty;
    for (chosen, 0..) |segment, i| {
        if (i != 0) try out.appendSlice(a, ", ");
        try out.appendSlice(a, segment.name);
    }
    return out.items;
}

fn pointField(w: *Writer, name: []const u8, point: geo.PointLL) !void {
    try w.beginArrayField(name);
    try w.fixed(point.lng, shape.precision);
    try w.fixed(point.lat, shape.precision);
    try w.endArray();
}

/// A place of a request, and the nearest point on a road.
pub const Place = struct { asked: geo.PointLL, snapped: geo.PointLL, name: []const u8 };

fn waypoint(w: *Writer, place: Place) !void {
    try openWaypoint(w, place);
    try w.endObject();
}

/// The caller may add fields before it ends the object.
fn openWaypoint(w: *Writer, place: Place) !void {
    try w.beginObject();
    try pointField(w, "location", place.snapped);
    try w.field("name", place.name);
    try w.key("distance");
    try w.fixed(place.asked.distance(place.snapped), 3);
}

/// Write a matrix as OSRM's table. `cells` has a row for every source.
pub fn table(a: Allocator, out: *std.ArrayList(u8), sources: []const Place, targets: []const Place, cells: []const matrix.Cell, algorithm: []const u8, deadline: Deadline) !void {
    var writer: Writer = .init(a, out);
    const w = &writer;
    try w.beginObject();
    try w.field("code", "Ok");
    for ([_][]const u8{ "sources", "destinations" }, [_][]const Place{ sources, targets }) |name, places| {
        try w.beginArrayField(name);
        for (places) |place| {
            if (deadline.expired()) return error.DeadlineExceeded;
            try waypoint(w, place);
        }
        try w.endArray();
    }
    for ([_][]const u8{ "durations", "distances" }, [_]bool{ true, false }) |name, timed| {
        try w.beginArrayField(name);
        for (0..sources.len) |source| {
            if (deadline.expired()) return error.DeadlineExceeded;
            try w.beginArray();
            for (cells[source * targets.len ..][0..targets.len]) |cell| {
                if (!cell.found) {
                    try w.null_();
                } else if (timed) {
                    try w.uint(@intFromFloat(cell.secs));
                } else try w.fixed(@floatFromInt(cell.metres), 1);
            }
            try w.endArray();
        }
        try w.endArray();
    }
    try w.field("algorithm", algorithm);
    try w.endObject();
}

/// Where a point of a trace is on the network.
pub const Tracepoint = struct {
    snapped: geo.PointLL,
    name: []const u8 = "",
    /// From the point as given, in metres.
    distance: f64 = 0,
    /// How many other roads the point could have been on.
    alternatives: usize = 0,
    /// The stop that the point is on its route, if it is one.
    waypoint: ?u32 = null,
    /// The route that the point is a part of.
    matching: u32 = 0,
};

/// Write the routes of a request, or the matchings of a trace if its points
/// are given. `a` is the request arena.
pub fn json(a: Allocator, out: *std.ArrayList(u8), trip: model.Trip, result: directions.Directions, options: *const request.Options, warnings: []const Warning, traced: ?[]const ?Tracepoint, deadline: Deadline) !void {
    if (trip.routes.len == 0 or trip.routes.len != result.routes.len) return error.InvalidRoute;
    var enc: Encoder = .{
        .a = a,
        .writer = .init(a, out),
        .options = options,
        .attrs = try options.tripAttributes(false, deadline),
        .deadline = deadline,
    };
    const w = &enc.writer;
    try w.beginObject();
    try w.field("code", "Ok");
    if (traced) |points| try enc.tracepoints(points) else if (options.action == .optimized_route)
        try enc.visited(a, trip.routes[0].legs)
    else
        try enc.waypoints(trip.routes[0].legs);
    const summaries = try summarize(a, result.routes, deadline);
    try w.key(if (traced != null) "matchings" else "routes");
    try w.beginArray();
    for (trip.routes, result.routes, summaries) |route, described, texts| {
        if (route.legs.len == 0 or route.legs.len != described.legs.len) return error.InvalidRoute;
        try enc.route(route.legs, described.legs, texts, traced != null);
    }
    try w.endArray();
    if (warnings.len != 0) {
        try w.beginArrayField("warnings");
        for (warnings) |warning| {
            try w.beginObject();
            try w.field("code", warning.code);
            try w.field("text", warning.description);
            try w.endObject();
        }
        try w.endArray();
    }
    try w.endObject();
}

const testing = std.testing;

fn testEncoder(arena: *std.heap.ArenaAllocator, out: *std.ArrayList(u8), options: *const request.Options) !Encoder {
    const a = arena.allocator();
    return .{ .a = a, .writer = .init(a, out), .options = options, .attrs = try options.tripAttributes(false, .none), .deadline = .none };
}

fn expectJson(a: Allocator, expected: []const u8, actual: []const u8) !void {
    const want = try std.json.parseFromSliceLeaky(std.json.Value, a, expected, .{});
    const got = try std.json.parseFromSliceLeaky(std.json.Value, a, actual, .{});
    try expectValue(want, got);
}

fn expectValue(want: std.json.Value, got: std.json.Value) !void {
    switch (want) {
        .object => |fields| {
            if (got != .object) return error.TestUnexpectedResult;
            try testing.expectEqual(fields.count(), got.object.count());
            for (fields.keys(), fields.values()) |key, value| try expectValue(value, got.object.get(key) orelse return error.TestUnexpectedResult);
        },
        .array => |items| {
            if (got != .array) return error.TestUnexpectedResult;
            try testing.expectEqual(items.items.len, got.array.items.len);
            for (items.items, got.array.items) |value, item| try expectValue(value, item);
        },
        .string => |text| try testing.expectEqualStrings(text, got.string),
        else => try testing.expectEqual(want, got),
    }
}

// Ported from the inline tests of src/tyr/route_serializer_osrm.cc.
test "incidents of a leg" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const created = 1597241829;
    const list = [_]model.Incident{
        .{ .begin_shape_index = 42, .end_shape_index = 42, .metadata = .{
            .id = std.math.maxInt(u64),
            .creation_time = created,
            .start_time = created + 100,
            .end_time = created + 1800,
            .type = .WEATHER,
            .impact = .MAJOR,
            .description = "fooing foo",
            .long_description = "long fooing foo",
            .sub_type = "foo",
            .sub_type_description = "foobar",
            .road_closed = true,
            .num_lanes_blocked = 2,
            .length = 1337,
            .clear_lanes = "many lanes clear",
            .congestion = .{ .value = 33 },
            .alertc_codes = &.{11},
            .iso_3166_1_alpha2 = "AU",
            .iso_3166_1_alpha3 = "AUS",
        } },
        .{ .begin_shape_index = 87, .end_shape_index = 92, .metadata = .{
            .id = 1337,
            .description = "Fooo",
            .creation_time = created,
            .type = .WEATHER,
            .iso_3166_1_alpha2 = "SE",
            .iso_3166_1_alpha3 = "SWE",
        } },
    };
    var out: std.ArrayList(u8) = .empty;
    const options: request.Options = .{};
    var enc = try testEncoder(&arena, &out, &options);
    try enc.writer.beginObject();
    try enc.incidents(&.{});
    try enc.incidents(&list);
    try enc.writer.endObject();
    try expectJson(a,
        \\{"incidents":[{"id":"18446744073709551615","type":"weather","iso_3166_1_alpha2":"AU","iso_3166_1_alpha3":"AUS",
        \\"creation_time":"2020-08-12T14:17:09Z","start_time":"2020-08-12T14:18:49Z","end_time":"2020-08-12T14:47:09Z",
        \\"impact":"major","description":"fooing foo","long_description":"long fooing foo","sub_type":"foo",
        \\"sub_type_description":"foobar","alertc_codes":[11],"lanes_blocked":[],"num_lanes_blocked":2,
        \\"clear_lanes":"many lanes clear","length":1337,"closed":true,"congestion":{"value":33},
        \\"geometry_index_start":42,"geometry_index_end":42},
        \\{"id":"1337","description":"Fooo","creation_time":"2020-08-12T14:17:09Z","type":"weather",
        \\"iso_3166_1_alpha2":"SE","iso_3166_1_alpha3":"SWE","lanes_blocked":[],"geometry_index_start":87,"geometry_index_end":92}]}
    , out.items);
}

test "annotations of a leg" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const options: request.Options = .{};
    const Case = struct { values: model.ShapeAttributes, expected: []const u8 };
    for ([_]Case{
        .{ .values = .{}, .expected = "{}" },
        .{ .values = .{ .time = &.{1}, .length = &.{2}, .speed = &.{3} }, .expected = "{\"duration\":[0.001],\"distance\":[0.2],\"speed\":[0.3]}" },
        .{ .values = .{ .speed_limit = &.{ 30, 255, 0 } }, .expected = "{\"maxspeed\":[{\"unit\":\"km/h\",\"speed\":30},{\"none\":true},{\"unknown\":true}]}" },
        .{ .values = .{ .congestion = &.{ 1, 63 } }, .expected = "{\"congestion\":[1,63]}" },
    }) |case| {
        var out: std.ArrayList(u8) = .empty;
        var enc = try testEncoder(&arena, &out, &options);
        try enc.annotations(&case.values);
        try expectJson(a, case.expected, out.items);
    }
}

test "lane arrows go from left to right" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Case = struct { right: bool = true, mask: u32, expected: []const u8 };
    for ([_]Case{
        .{ .mask = lanes.reverse | lanes.sharp_left, .expected = "[\"uturn\",\"sharp left\"]" },
        .{ .mask = lanes.through | lanes.right | lanes.sharp_right, .expected = "[\"straight\",\"right\",\"sharp right\"]" },
        .{ .right = false, .mask = lanes.reverse | lanes.through, .expected = "[\"straight\",\"uturn\"]" },
    }) |case| {
        var out: std.ArrayList(u8) = .empty;
        var w: Writer = .init(arena.allocator(), &out);
        try laneIndications(&w, case.right, case.mask);
        try testing.expectEqualStrings(case.expected, out.items);
    }
    try testing.expectEqualStrings("uturn", laneDirection(lanes.reverse));
    try testing.expectEqualStrings("slight left", laneDirection(lanes.slight_left));
    try testing.expectEqualStrings("", laneDirection(lanes.left | lanes.right));
}

test "a sign lists its road numbers before its places" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: std.ArrayList(u8) = .empty;
    const options: request.Options = .{};
    var enc = try testEncoder(&arena, &out, &options);
    const ref: model.SignElement = .{ .text = "I 99", .is_route_number = true };
    const other: model.SignElement = .{ .text = "US 30", .is_route_number = true };
    const place: model.SignElement = .{ .text = "Altoona" };
    const second: model.SignElement = .{ .text = "Johnstown" };
    const Case = struct { sign: model.Sign, expected: []const u8 };
    for ([_]Case{
        .{ .sign = .{}, .expected = "" },
        .{ .sign = .{ .exit_onto_streets = &.{ref}, .exit_toward_locations = &.{ other, place, second }, .exit_names = &.{second} }, .expected = "I 99, US 30: Altoona, Johnstown" },
        .{ .sign = .{ .exit_onto_streets = &.{ref}, .exit_names = &.{second} }, .expected = "I 99: Johnstown" },
        .{ .sign = .{ .guide_onto_streets = &.{ref}, .guide_toward_locations = &.{place} }, .expected = "I 99: Altoona" },
        .{ .sign = .{ .exit_names = &.{place}, .guide_onto_streets = &.{ref} }, .expected = "Altoona" },
    }) |case| try testing.expectEqualStrings(case.expected, try enc.destinations(case.sign));
}

test "summaries name enough roads to tell routes apart" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Road = struct { []const u8, f32 };
    const build = struct {
        fn build(alloc: Allocator, roads: []const Road) !directions.DirectionsRoute {
            const list = try alloc.alloc(Maneuver, roads.len);
            for (roads, list) |road, *maneuver| {
                const names = try alloc.alloc(model.StreetName, 1);
                names[0] = .{ .value = road[0] };
                maneuver.* = .{ .street_name = if (road[0].len == 0) &.{} else names, .length = road[1] };
            }
            const legs = try alloc.alloc(directions.DirectionsLeg, 1);
            legs[0] = .{ .maneuver = list };
            return .{ .legs = legs };
        }
    }.build;
    const alone = [_]directions.DirectionsRoute{try build(a, &.{ .{ "R0", 8.8 }, .{ "R1", 5.5 }, .{ "R2", 10 }, .{ "", 50 }, .{ "R3", 9 } })};
    try testing.expectEqualStrings("R2, R3", (try summarize(a, &alone, .none))[0][0]);
    const several = [_]directions.DirectionsRoute{
        try build(a, &.{ .{ "R0", 4 }, .{ "R2", 10 }, .{ "R0", 5 }, .{ "R3", 9.5 } }),
        try build(a, &.{ .{ "R1", 9 }, .{ "R2", 10 }, .{ "R3", 9.5 } }),
        try build(a, &.{.{ "R2", 10 }}),
        try build(a, &.{}),
    };
    const summaries = try summarize(a, &several, .none);
    try testing.expectEqualStrings("R0, R2, R3", summaries[0][0]);
    try testing.expectEqualStrings("R1, R2, R3", summaries[1][0]);
    try testing.expectEqualStrings("R2", summaries[2][0]);
    try testing.expectEqualStrings("", summaries[3][0]);
}

test "an overview gets coarser with the size of the route" {
    const at = struct {
        fn at(size: f64) !usize {
            return fittedZoom(&.{ .init(5, 52), .init(5 + size, 52 + size) }, .none);
        }
    }.at;
    try testing.expectEqual(1, try at(0));
    try testing.expectEqual(18, try at(0.001));
    try testing.expect(try at(1) < try at(0.1));
    try testing.expect(try at(20) < try at(1));
    try testing.expectEqual(3, try fittedZoom(&.{ .init(-180, 0), .init(180, 0.1) }, .none));
}
