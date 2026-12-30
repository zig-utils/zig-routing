// Ported from src/thor/triplegbuilder.cc (Valhalla 3.9.3).
//! What a leg says about the traffic on it: the line gets a point where the
//! live speed of a street changes and where an incident begins or ends.
const std = @import("std");
const country = @import("../api/country.zig");
const model = @import("../api/trip.zig");
const Attributes = @import("../api/attributes.zig").Controller;
const geo = @import("../geo/root.zig");
const graph = @import("../graph/root.zig");
const live = @import("../traffic/live.zig");
const incidents = @import("../traffic/incidents.zig");
const legs = @import("legs.zig");
const Control = @import("search.zig").Control;
const Segment = @import("endpoints.zig").Segment;
const View = graph.reader.View;

pub const Notes = struct {
    /// One for every piece of the line, or none at all.
    congestion: []const u32 = &.{},
    closures: []const model.Closure = &.{},
    incidents: []const model.Incident = &.{},
};

/// The live speeds that a costing drives by.
pub fn priced(kernel: anytype) ?live.View {
    if (!@hasField(@TypeOf(kernel), "traffic")) return null;
    return if (kernel.profile.permission.flow.current) kernel.traffic.observations.view else null;
}

/// The live speed up to a part of the street.
const Pace = struct { end: f64, congestion: u32, closed: bool };
const Mark = struct { begin: f64, end: f64, incident: u32 };

fn paces(record: live.Record, out: *[3]Pace) []const Pace {
    if (record.breakpoint1 == 0) return out[0..0];
    out[0] = .{ .end = @as(f64, @floatFromInt(record.breakpoint1)) / 255, .congestion = record.congestion1, .closed = record.subsegmentClosed(.first) };
    if (record.breakpoint2 == 0) return out[0..1];
    out[1] = .{ .end = @as(f64, @floatFromInt(record.breakpoint2)) / 255, .congestion = record.congestion2, .closed = record.subsegmentClosed(.second) };
    if (record.breakpoint2 == 255) return out[0..2];
    out[2] = .{ .end = 1, .congestion = record.congestion3, .closed = record.subsegmentClosed(.third) };
    return out[0..3];
}

/// Gives `leg` the points that its notes need. A leg without traffic to speak
/// of stays the same.
pub fn annotate(a: std.mem.Allocator, view: *const View, segments: []const Segment, leg: *legs.Leg, attributes: Attributes, speeds: ?live.View, control: Control) !Notes {
    const overlay = view.live_traffic orelse return .{};
    const by_speed = if (attributes.has(.@"shape_attributes.congestion") or attributes.has(.@"shape_attributes.closure")) speeds else null;
    const with_incidents = attributes.has(.incidents);
    if (by_speed == null and !with_incidents) return .{};
    if (segments.len != leg.edges.len or leg.shape.len == 0) return error.InvalidRoute;

    var marked = false;
    var moving = false;
    for (leg.edges, 0..) |edge, i| {
        if (i % 256 == 0) try control.check();
        if (edge.ride != null) continue;
        if (with_incidents) if (overlay.record(edge.id)) |record| {
            marked = marked or record.has_incidents;
        };
        if (by_speed) |known| if (known.record(edge.id)) |record| {
            moving = moving or record.breakpoint1 != 0;
        };
    }
    if (!marked and !moving) return .{};
    const opened = if (marked) incidents.open(view.incidents) else null;
    defer if (opened) |file| file.close();

    var work: Work = .{ .a = a, .edges = try a.dupe(legs.Edge, leg.edges) };
    for (leg.edges, segments, work.edges) |edge, segment, *out| {
        try control.check();
        work.paces = &.{};
        work.marks.clearRetainingCapacity();
        var storage: [3]Pace = undefined;
        if (edge.ride == null) {
            if (by_speed) |known| if (known.record(edge.id)) |record| {
                work.paces = paces(record, &storage);
            };
            if (opened) |file| if (overlay.record(edge.id)) |record| if (record.has_incidents) {
                for (file.view.on(edge.id)) |place| {
                    if (place.begin > segment.end or place.end < segment.begin) continue;
                    try work.marks.append(a, .{
                        .begin = @max(place.begin, segment.begin),
                        .end = @min(place.end, segment.end),
                        .incident = place.incident,
                    });
                }
            };
        }
        try work.addEdge(leg, edge, segment, out, control);
        for (work.marks.items) |mark| {
            const begin = work.indexOf(mark.begin, segment, out.*);
            const end = work.indexOf(mark.end, segment, out.*);
            try work.addIncident(view, opened.?.view, edge.id, mark.incident, begin, end);
        }
    }
    const last: u32 = @intCast(work.shape.items.len - 1);
    if (work.closures.items.len != 0) {
        const closure = &work.closures.items[work.closures.items.len - 1];
        if (closure.end_shape_index == null) closure.end_shape_index = last;
    }
    if (work.shape.items.len != leg.shape.len) {
        const encoded = try a.alloc(u8, geo.polyline.maxEncodedLen(.polyline, work.shape.items.len));
        const size = try geo.polyline.encodeWithDeadline(.polyline, 6, work.shape.items, encoded, control.deadline);
        leg.shape = work.shape.items;
        leg.encoded_shape = encoded[0..size];
        leg.edges = work.edges;
    }
    return .{
        .congestion = if (by_speed != null and attributes.has(.@"shape_attributes.congestion")) work.congestion.items else &.{},
        .closures = if (by_speed != null and attributes.has(.@"shape_attributes.closure")) work.closures.items else &.{},
        .incidents = work.incidents.items,
    };
}

const Work = struct {
    a: std.mem.Allocator,
    edges: []legs.Edge,
    shape: std.ArrayList(geo.PointLL) = .empty,
    congestion: std.ArrayList(u32) = .empty,
    closures: std.ArrayList(model.Closure) = .empty,
    incidents: std.ArrayList(model.Incident) = .empty,
    paces: []const Pace = &.{},
    marks: std.ArrayList(Mark) = .empty,
    /// The places inside the current street where the line needs a point, and
    /// the points they got.
    cuts: std.ArrayList(f64) = .empty,
    points: std.ArrayList(u32) = .empty,
    last_point: usize = 0,

    fn addEdge(self: *Work, leg: *const legs.Leg, edge: legs.Edge, segment: Segment, out: *legs.Edge, control: Control) !void {
        if (edge.shape_begin > edge.shape_end or edge.shape_end >= leg.shape.len) return error.InvalidRoute;
        self.cuts.clearRetainingCapacity();
        self.points.clearRetainingCapacity();
        for (self.paces) |pace| try self.cut(pace.end, segment);
        for (self.marks.items) |mark| {
            try self.cut(mark.begin, segment);
            try self.cut(mark.end, segment);
        }
        std.mem.sortUnstable(f64, self.cuts.items, {}, std.sort.asc(f64));

        // The first street, and one after a gap, bring their first point.
        const kept = if (self.shape.items.len == 0) null else self.last_point;
        if (kept == null or kept.? != edge.shape_begin) try self.shape.append(self.a, leg.shape[edge.shape_begin]);
        self.last_point = edge.shape_end;
        out.shape_begin = self.shape.items.len - 1;

        const line = leg.shape[edge.shape_begin .. edge.shape_end + 1];
        var metres: f64 = 0;
        for (line[1..], line[0 .. line.len - 1], 0..) |to, from, i| {
            if (i % 256 == 0) try control.check();
            metres += from.distance(to);
        }
        const span = @as(f64, segment.end) - segment.begin;
        var along: f64 = segment.begin;
        for (line[1..], line[0 .. line.len - 1], 0..) |to, from, i| {
            if (i % 256 == 0) try control.check();
            const next = if (i + 2 == line.len) segment.end else if (metres == 0) along else along + from.distance(to) / metres * span;
            var here = along;
            while (self.points.items.len < self.cuts.items.len) {
                const at = self.cuts.items[self.points.items.len];
                if (at >= next) break;
                const previous = if (self.points.items.len == 0) along else @max(along, self.cuts.items[self.points.items.len - 1]);
                if (at > previous) {
                    try self.shape.append(self.a, from.pointAlongSegment(to, (at - along) / (next - along)));
                    try self.describe(here, at);
                    here = at;
                }
                try self.points.append(self.a, @intCast(self.shape.items.len - 1));
            }
            try self.shape.append(self.a, to);
            try self.describe(here, next);
            along = next;
        }
        out.shape_end = self.shape.items.len - 1;
    }

    fn cut(self: *Work, at: f64, segment: Segment) !void {
        if (at > segment.begin and at < segment.end) try self.cuts.append(self.a, at);
    }

    /// The last piece of the line is the part of the street from `from` to `to`.
    fn describe(self: *Work, from: f64, to: f64) !void {
        const middle = from + (to - from) / 2;
        const pace: Pace = for (self.paces) |pace| {
            if (middle < pace.end) break pace;
        } else .{ .end = 1, .congestion = live.unknown_congestion, .closed = false };
        try self.congestion.append(self.a, pace.congestion);
        const start: u32 = @intCast(self.shape.items.len - 2);
        const open = if (self.closures.items.len == 0) null else blk: {
            const closure = &self.closures.items[self.closures.items.len - 1];
            break :blk if (closure.end_shape_index == null) closure else null;
        };
        if (pace.closed) {
            if (open == null) try self.closures.append(self.a, .{ .begin_shape_index = start });
        } else if (open) |closure| closure.end_shape_index = start;
    }

    /// The point of the line at a part of the street just added.
    fn indexOf(self: *const Work, at: f64, segment: Segment, edge: legs.Edge) u32 {
        if (at <= segment.begin) return @intCast(edge.shape_begin);
        for (self.cuts.items[0..self.points.items.len], self.points.items) |known, point| if (known == at) return point;
        return @intCast(edge.shape_end);
    }

    /// An incident that goes on over several streets is one.
    fn addIncident(self: *Work, view: *const View, known: incidents.View, edge: graph.format.EdgeId, index: u32, begin: u32, end: u32) !void {
        var metadata = try known.read(self.a, index);
        for (self.incidents.items) |*before| if (before.metadata.?.id == metadata.id) {
            before.end_shape_index = @max(before.end_shape_index, end);
            return;
        };
        const names = try view.nodeAdmin(@fromBackingInt((try view.edge(edge)).head));
        metadata.iso_3166_1_alpha2 = names.country_iso;
        metadata.iso_3166_1_alpha3 = country.alpha3(names.country_iso) orelse "";
        try self.incidents.append(self.a, .{ .metadata = metadata, .begin_shape_index = begin, .end_shape_index = end });
    }
};
