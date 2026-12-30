// Ported from src/tyr/serializers.cc (Valhalla 3.9.3).
//! An incident as the OSRM format and `/locate` write it.
const std = @import("std");
const datetime = @import("../graph/datetime.zig");
const model = @import("trip.zig");
const shape = @import("shape.zig");
const Writer = @import("json_writer.zig").Writer;

/// The points of a line that an incident is between.
pub const Span = struct { begin: u32, end: u32 };

pub fn write(w: *Writer, meta: model.IncidentMetadata, line: ?Span) !void {
    try w.beginObject();
    var id: [20]u8 = undefined;
    try w.field("id", @as([]const u8, std.fmt.bufPrint(&id, "{d}", .{meta.id}) catch unreachable));
    inline for (.{ "type", "impact" }) |key| {
        // An unknown impact is not worth a word.
        const unknown = if (comptime std.mem.eql(u8, key, "impact")) meta.impact == .UNKNOWN else false;
        if (!unknown) {
            var text: [32]u8 = undefined;
            const name = std.enums.tagName(@TypeOf(@field(meta, key)), @field(meta, key)) orelse return error.InvalidIncident;
            try w.field(key, @as([]const u8, std.ascii.lowerString(&text, name)));
        }
    }
    inline for (.{ "iso_3166_1_alpha2", "iso_3166_1_alpha3", "description", "long_description", "sub_type", "sub_type_description", "clear_lanes" }) |key| {
        if (@field(meta, key).len != 0) try w.field(key, @field(meta, key));
    }
    inline for (.{ "creation_time", "start_time", "end_time" }) |key| {
        const at: u64 = @field(meta, key);
        if (at != 0) try moment(w, key, at);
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
    if (line) |at| {
        try w.field("geometry_index_start", at.begin);
        try w.field("geometry_index_end", at.end);
    }
    if (meta.display_ll) |shown| if (shown.lat != null and shown.lng != null) {
        try w.beginObjectField("display_ll");
        try w.key("lat");
        try w.fixed(shown.lat.?, shape.precision);
        try w.key("lon");
        try w.fixed(shown.lng.?, shape.precision);
        try w.endObject();
    };
    try w.endObject();
}

fn moment(w: *Writer, comptime name: []const u8, seconds: u64) !void {
    const instant = std.math.cast(i64, seconds) orelse return error.InvalidIncident;
    var text: [20]u8 = undefined;
    const minutes = datetime.formatIso(text[0..16], instant, 0, false) catch return error.InvalidIncident;
    std.debug.assert(minutes.len == 16);
    const second: u8 = @intCast(seconds % 60);
    text[16..20].* = .{ ':', '0' + second / 10, '0' + second % 10, 'Z' };
    try w.field(name, @as([]const u8, &text));
}
