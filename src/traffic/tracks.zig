//! Puts the positions of vehicles together into the traces that
//! `zr traffic learn-predicted` learns speeds from.
const std = @import("std");
const io = @import("../infra/io.zig");
const geo = @import("../geo/root.zig");
const csv = @import("../build/gtfs/csv.zig");
const gtfs = @import("gtfs_realtime.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// A vehicle that was not seen for so long starts again.
const longest_gap_s = 180;
const longest_track_s = 1800;
/// Shorter ones say more about the stop or the depot than about the street.
const least_metres = 300;
const least_points = 4;
/// Two positions as near as this are the same place, seen twice.
const least_move_m = 15;
/// No vehicle on a street is faster. In metres per second.
const top_speed = 60;

const Point = struct { at: geo.PointLL, time: u64 };

const Track = struct {
    points: std.ArrayList(Point) = .empty,
    metres: f64 = 0,
    /// When the vehicle was seen last, also in the same place.
    seen: u64 = 0,
};

pub const Counts = struct { traces: usize = 0, points: usize = 0 };

pub const Tracks = struct {
    gpa: Allocator,
    open: std.StringArrayHashMapUnmanaged(Track) = .empty,
    /// The last stop that each trip came to, and when.
    trips: std.StringArrayHashMapUnmanaged(struct { sequence: u32, came: u64 }) = .empty,

    pub fn deinit(self: *Tracks) void {
        for (self.open.keys(), self.open.values()) |id, *track| {
            self.gpa.free(id);
            track.points.deinit(self.gpa);
        }
        self.open.deinit(self.gpa);
        for (self.trips.keys()) |id| self.gpa.free(id);
        self.trips.deinit(self.gpa);
    }

    /// Writes the track that ends because of the new position.
    pub fn see(self: *Tracks, fix: gtfs.Fix, out: *Writer, counts: *Counts) !void {
        const at: geo.PointLL = .init(fix.lng, fix.lat);
        const known = try self.open.getOrPut(self.gpa, fix.id);
        if (!known.found_existing) {
            errdefer _ = self.open.swapRemove(fix.id);
            known.key_ptr.* = try self.gpa.dupe(u8, fix.id);
            known.value_ptr.* = .{};
        }
        const track = known.value_ptr;
        if (fix.time <= track.seen) return;
        if (track.points.items.len != 0) {
            const last = track.points.items[track.points.items.len - 1];
            const moved = last.at.distance(at);
            if (fix.time - track.seen > longest_gap_s or fix.time - track.points.items[0].time > longest_track_s or moved > top_speed * @as(f64, @floatFromInt(fix.time - last.time))) {
                try finish(track, out, counts);
            } else if (moved < least_move_m) {
                track.seen = fix.time;
                return;
            } else track.metres += moved;
        }
        track.seen = fix.time;
        try track.points.append(self.gpa, .{ .at = at, .time = fix.time });
    }

    /// Writes the tracks of vehicles that are gone.
    pub fn sweep(self: *Tracks, now: u64, out: *Writer, counts: *Counts) !void {
        var i: usize = 0;
        while (i < self.open.count()) {
            const track = &self.open.values()[i];
            if (now -| track.seen <= longest_gap_s) {
                i += 1;
                continue;
            }
            try finish(track, out, counts);
            track.points.deinit(self.gpa);
            const id = self.open.keys()[i];
            self.open.swapRemoveAt(i);
            self.gpa.free(id);
        }
        i = 0;
        while (i < self.trips.count()) {
            if (now -| self.trips.values()[i].came <= 6 * 3600) {
                i += 1;
                continue;
            }
            const id = self.trips.keys()[i];
            self.trips.swapRemoveAt(i);
            self.gpa.free(id);
        }
    }

    /// Writes the way between two stops, once and after it happened.
    pub fn hop(self: *Tracks, one: gtfs.Hop, stops: *const Stops, now: u64, out: *Writer, counts: *Counts) !void {
        if (one.came > now) return;
        const from = stops.places.get(one.from) orelse return;
        const to = stops.places.get(one.to) orelse return;
        const metres = from.distance(to);
        if (metres < least_metres or metres > top_speed * @as(f64, @floatFromInt(one.came - one.left))) return;
        const known = try self.trips.getOrPut(self.gpa, one.trip);
        if (!known.found_existing) {
            errdefer _ = self.trips.swapRemove(one.trip);
            known.key_ptr.* = try self.gpa.dupe(u8, one.trip);
        } else if (one.came <= known.value_ptr.came or one.sequence <= known.value_ptr.sequence) return;
        known.value_ptr.* = .{ .sequence = one.sequence, .came = one.came };
        try write(&.{ .{ .at = from, .time = one.left }, .{ .at = to, .time = one.came } }, out, counts);
    }

    fn finish(track: *Track, out: *Writer, counts: *Counts) !void {
        if (track.points.items.len >= least_points and track.metres >= least_metres) try write(track.points.items, out, counts);
        track.points.clearRetainingCapacity();
        track.metres = 0;
    }
};

/// One line, as `zr traffic learn-predicted` reads them.
fn write(points: []const Point, out: *Writer, counts: *Counts) !void {
    try out.writeAll("{\"costing\":\"auto\",\"shape_match\":\"map_snap\",\"shape\":[");
    for (points, 0..) |point, i| {
        if (i != 0) try out.writeByte(',');
        try out.print("{{\"lat\":{d:.6},\"lon\":{d:.6},\"time\":{d}}}", .{ point.at.lat, point.at.lng, point.time });
    }
    try out.writeAll("]}\n");
    counts.traces += 1;
    counts.points += points.len;
}

/// Where the stops of a timetable are.
pub const Stops = struct {
    places: std.StringHashMapUnmanaged(geo.PointLL) = .empty,

    /// From `stops.txt` of a GTFS feed. Everything is allocated in `a`, an arena.
    pub fn read(a: Allocator, text: []const u8, deadline: io.Deadline) !Stops {
        var self: Stops = .{};
        var fields: std.ArrayList(csv.Field) = .empty;
        var diagnostic: csv.Diagnostic = .{};
        var table = csv.Reader.init(text, "stops.txt");
        const header = (try table.next(a, &fields, &diagnostic, deadline)) orelse return error.InvalidStops;
        var at: [3]?usize = @splat(null);
        for (header, 0..) |field, i| {
            for ([_][]const u8{ "stop_id", "stop_lat", "stop_lon" }, &at) |name, *column| if (std.mem.eql(u8, std.mem.trim(u8, field.raw, " \t"), name)) {
                column.* = i;
            };
        }
        const id = at[0] orelse return error.InvalidStops;
        const lat = at[1] orelse return error.InvalidStops;
        const lng = at[2] orelse return error.InvalidStops;
        while (try table.next(a, &fields, &diagnostic, deadline)) |row| {
            if (@max(id, lat, lng) >= row.len) continue;
            const place: geo.PointLL = .init(degrees(row[lng]) orelse continue, degrees(row[lat]) orelse continue);
            if (!place.inRange()) continue;
            var name: std.ArrayList(u8) = .empty;
            try self.places.put(a, try a.dupe(u8, try row[id].text(a, &name, deadline)), place);
        }
        return self;
    }

    fn degrees(field: csv.Field) ?f64 {
        const value = std.fmt.parseFloat(f64, std.mem.trim(u8, field.raw, " \t")) catch return null;
        return if (std.math.isFinite(value)) value else null;
    }
};

const testing = std.testing;

test "a vehicle leaves one trace for each time that it was on the road" {
    var output: Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var tracks: Tracks = .{ .gpa = testing.allocator };
    defer tracks.deinit();
    var counts: Counts = .{};
    // About 111 m each 10 seconds, with a stop in between.
    for (0..8) |i| try tracks.see(.{ .id = "bus", .lat = 52 + 0.001 * @as(f64, @floatFromInt(@min(i, 5))), .lng = 5, .time = 1000 + 10 * i }, &output.writer, &counts);
    // An older message, and a vehicle that is only seen once.
    try tracks.see(.{ .id = "bus", .lat = 53, .lng = 5, .time = 1030 }, &output.writer, &counts);
    try tracks.see(.{ .id = "tram", .lat = 53, .lng = 5, .time = 1030 }, &output.writer, &counts);
    try testing.expectEqual(0, counts.traces);
    try tracks.sweep(1100, &output.writer, &counts);
    try testing.expectEqual(0, counts.traces);
    // It comes back an hour later.
    try tracks.see(.{ .id = "bus", .lat = 52, .lng = 5, .time = 4600 }, &output.writer, &counts);
    try testing.expectEqual(1, counts.traces);
    try testing.expectEqual(6, counts.points);
    try testing.expect(std.mem.startsWith(u8, output.written(), "{\"costing\":\"auto\",\"shape_match\":\"map_snap\",\"shape\":[{\"lat\":52.000000,\"lon\":5.000000,\"time\":1000},{\"lat\":52.001000,\"lon\":5.000000,\"time\":1010}"));
    try testing.expect(std.mem.endsWith(u8, output.written(), "\"time\":1050}]}\n"));
    try testing.expectEqual(2, tracks.open.count());
    try tracks.sweep(9000, &output.writer, &counts);
    try testing.expectEqual(0, tracks.open.count());
    try testing.expectEqual(1, counts.traces);
}

test "a position that no vehicle can come to begins another trace" {
    var output: Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var tracks: Tracks = .{ .gpa = testing.allocator };
    defer tracks.deinit();
    var counts: Counts = .{};
    for (0..5) |i| try tracks.see(.{ .id = "bus", .lat = 52 + 0.001 * @as(f64, @floatFromInt(i)), .lng = 5, .time = 1000 + 10 * i }, &output.writer, &counts);
    try tracks.see(.{ .id = "bus", .lat = 52.2, .lng = 5, .time = 1050 }, &output.writer, &counts);
    try testing.expectEqual(1, counts.traces);
    try testing.expectEqual(5, counts.points);
    try testing.expectEqual(1, tracks.open.get("bus").?.points.items.len);
}

test "the way between two stops counts once, when the trip is there" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const stops = try Stops.read(arena.allocator(), "stop_id,stop_name,stop_lat,stop_lon\nA,\"Here, there\",52,5\nB,There,52.01,5\nC,Nowhere,,\n", .none);
    try testing.expectEqual(2, stops.places.count());
    var output: Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var tracks: Tracks = .{ .gpa = testing.allocator };
    defer tracks.deinit();
    var counts: Counts = .{};
    const way: gtfs.Hop = .{ .trip = "t", .sequence = 2, .from = "A", .left = 1000, .to = "B", .came = 1100 };
    try tracks.hop(way, &stops, 1050, &output.writer, &counts);
    try testing.expectEqual(0, counts.traces);
    for (0..2) |_| try tracks.hop(way, &stops, 1150, &output.writer, &counts);
    try testing.expectEqual(1, counts.traces);
    try testing.expectEqualStrings("{\"costing\":\"auto\",\"shape_match\":\"map_snap\",\"shape\":[{\"lat\":52.000000,\"lon\":5.000000,\"time\":1000},{\"lat\":52.010000,\"lon\":5.000000,\"time\":1100}]}\n", output.written());
    try tracks.hop(.{ .trip = "u", .sequence = 2, .from = "A", .left = 1000, .to = "C", .came = 1100 }, &stops, 1150, &output.writer, &counts);
    try testing.expectError(error.InvalidStops, Stops.read(arena.allocator(), "stop_id,name\n", .none));
}
