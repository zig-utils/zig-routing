// Ported from src/mjolnir/bssbuilder.cc and the pass over the stations in
// src/mjolnir/pbfgraphparser.cc (Valhalla 3.9.3).
const std = @import("std");
const geo = @import("../geo/point.zig");
const io = @import("../infra/io.zig");
const graph = @import("../graph/constants.zig");
const snap = @import("../snap/search.zig");
const pbf = @import("pbf/root.zig");
const names = @import("tags/names.zig");
const edges = @import("edges.zig");
const transit_connections = @import("transit_connections.zig");
const Allocator = std.mem.Allocator;
const Access = graph.AccessMask;

pub const Station = struct {
    id: i64,
    point: geo.FixedLL,
    /// The station's BikeShareStationInfo message, as Valhalla stores it.
    info: names.Id,
};

/// The stations of the source in the order of their ids.
pub fn collect(gpa: Allocator, source: anytype, strings: *names.StringTable, deadline: io.Deadline) !std.ArrayList(Station) {
    const Pass = struct {
        gpa: Allocator,
        strings: *names.StringTable,
        deadline: io.Deadline,
        scratch: pbf.block.Scratch = .{},
        message: std.ArrayList(u8) = .empty,
        found: std.ArrayList(Station) = .empty,

        fn consume(self: *@This(), _: usize, bytes: []const u8) !void {
            const block = try self.scratch.decode(self.gpa, bytes, self.deadline);
            var nodes = block.nodes();
            while (try nodes.next()) |node| {
                const point: geo.FixedLL = .{ .lng = node.lon, .lat = node.lat };
                if (!point.inRange() or !try self.describe(node.tags)) continue;
                try self.found.append(self.gpa, .{ .id = node.id, .point = point, .info = try self.strings.intern(self.message.items) });
            }
        }

        /// Whether the tags belong to a station. Its message is kept.
        fn describe(self: *@This(), input: pbf.block.TagIterator) !bool {
            var tags = input;
            var station = false;
            var info: Info = .{};
            while (try tags.next()) |tag| {
                if (std.mem.eql(u8, tag.key, "amenity")) {
                    station = std.mem.eql(u8, tag.value, "bicycle_rental");
                    if (!station) return false;
                } else if (std.mem.eql(u8, tag.key, "capacity")) {
                    info.capacity = leadingNumber(tag.value);
                } else inline for (.{ "name", "ref", "network", "operator" }) |key| {
                    if (std.mem.eql(u8, tag.key, key)) @field(info, key) = tag.value;
                }
            }
            if (station) try info.write(self.gpa, &self.message);
            return station;
        }
    };
    var pass: Pass = .{ .gpa = gpa, .strings = strings, .deadline = deadline };
    defer pass.scratch.deinit(gpa);
    defer pass.message.deinit(gpa);
    errdefer pass.found.deinit(gpa);
    try source.forEach(gpa, deadline, &pass, Pass.consume);
    std.mem.sortUnstable(Station, pass.found.items, {}, struct {
        fn before(_: void, a: Station, b: Station) bool {
            if (a.id != b.id) return a.id < b.id;
            return @backingInt(a.info) < @backingInt(b.info);
        }
    }.before);
    // Extracts that touch hold the same station twice.
    var kept: usize = 0;
    for (pass.found.items) |station| {
        if (kept != 0 and pass.found.items[kept - 1].id == station.id) continue;
        pass.found.items[kept] = station;
        kept += 1;
    }
    pass.found.shrinkRetainingCapacity(kept);
    return pass.found;
}

const Info = struct {
    name: []const u8 = "",
    ref: []const u8 = "",
    capacity: u32 = 0,
    network: []const u8 = "",
    operator: []const u8 = "",

    fn write(self: Info, gpa: Allocator, out: *std.ArrayList(u8)) !void {
        out.clearRetainingCapacity();
        try writeText(gpa, out, 1, self.name);
        try writeText(gpa, out, 2, self.ref);
        if (self.capacity != 0) {
            try out.append(gpa, 3 << 3);
            try writeNumber(gpa, out, self.capacity);
        }
        try writeText(gpa, out, 4, self.network);
        try writeText(gpa, out, 5, self.operator);
    }

    fn writeText(gpa: Allocator, out: *std.ArrayList(u8), field: u8, text: []const u8) !void {
        if (text.len == 0) return;
        try out.append(gpa, field << 3 | 2);
        try writeNumber(gpa, out, text.len);
        try out.appendSlice(gpa, text);
    }

    fn writeNumber(gpa: Allocator, out: *std.ArrayList(u8), value: u64) !void {
        var rest = value;
        while (rest >= 0x80) : (rest >>= 7) try out.append(gpa, @as(u8, @truncate(rest)) | 0x80);
        try out.append(gpa, @intCast(rest));
    }
};

/// The number that the text starts with, or zero.
fn leadingNumber(text: []const u8) u32 {
    const start = std.mem.trimStart(u8, text, &std.ascii.whitespace);
    var end: usize = 0;
    while (end < start.len and std.ascii.isDigit(start[end])) end += 1;
    return std.fmt.parseInt(u32, start[0..end], 10) catch 0;
}

/// The way from one end of a street to a station next to it.
pub const Connection = struct {
    station: u32,
    street: u32,
    projection: snap.Projection,
    end: transit_connections.Endpoint,
};

const cutoff = transit_connections.snap_cutoff_m;

const Nearest = struct {
    street: ?u32 = null,
    projection: snap.Projection = .{ .point = .invalid, .squared = cutoff * cutoff, .segment = 0 },
};

/// The nearest street for walking and the nearest for cycling.
const Site = struct {
    approx: geo.DistanceApproximator,
    next: ?u32,
    foot: Nearest = .{},
    bicycle: Nearest = .{},
};

const cell_size = 100_000; // A hundredth of a degree.

const Range = struct {
    min: i64,
    max: i64,

    fn init(low: i64, high: i64) Range {
        return .{ .min = @divFloor(low, cell_size), .max = @divFloor(high, cell_size) };
    }

    fn count(self: Range) u64 {
        return @intCast(self.max - self.min + 1);
    }
};

fn cellKey(lng: i64, lat: i64) u64 {
    return @as(u64, @bitCast(lng)) << 32 | @as(u32, @bitCast(@as(i32, @intCast(lat))));
}

/// Find the streets that each station is connected to. A station without a
/// street to walk on or without one to cycle on stays out, as in Valhalla,
/// but the street may lie in another tile here. `road.access` gives what may
/// use a street in both directions where the station is, or null.
pub fn match(gpa: Allocator, stations: []const Station, road: anytype, deadline: io.Deadline) !std.ArrayList(Connection) {
    var result: std.ArrayList(Connection) = .empty;
    errdefer result.deinit(gpa);
    if (stations.len > std.math.maxInt(u32)) return error.TooManyStations;
    const sites = try gpa.alloc(Site, stations.len);
    defer gpa.free(sites);
    var cells: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    defer cells.deinit(gpa);
    for (stations, sites, 0..) |station, *site, i| {
        if (i % 256 == 0 and deadline.expired()) return error.DeadlineExceeded;
        const cell = try cells.getOrPut(gpa, cellKey(@divFloor(station.point.lng, cell_size), @divFloor(station.point.lat, cell_size)));
        site.* = .{ .approx = .init(station.point.toPoint()), .next = if (cell.found_existing) cell.value_ptr.* else null };
        cell.value_ptr.* = @intCast(i);
    }

    var coordinates: std.ArrayList(geo.PointLL) = .empty;
    defer coordinates.deinit(gpa);
    for (0..road.count()) |i| {
        if (i % 256 == 0 and deadline.expired()) return error.DeadlineExceeded;
        const street: u32 = @intCast(i);
        const shape = try road.shape(street);
        coordinates.clearRetainingCapacity();
        const bounds = reach(shape);
        if (bounds[0].count() * bounds[1].count() > stations.len) {
            for (0..sites.len) |at| try consider(gpa, sites, @intCast(at), street, shape, road, &coordinates, deadline);
            continue;
        }
        var lat = bounds[1].min;
        while (lat <= bounds[1].max) : (lat += 1) {
            var lng = bounds[0].min;
            while (lng <= bounds[0].max) : (lng += 1) {
                var at = cells.get(cellKey(lng, lat));
                while (at) |index| : (at = sites[index].next) try consider(gpa, sites, index, street, shape, road, &coordinates, deadline);
            }
        }
    }

    for (sites, 0..) |site, i| {
        if (i % 256 == 0 and deadline.expired()) return error.DeadlineExceeded;
        const foot = site.foot.street orelse continue;
        const bicycle = site.bicycle.street orelse continue;
        for ([_]Nearest{ site.foot, site.bicycle }, [_]u32{ foot, bicycle }, 0..) |near, street, turn| {
            // One street for both needs its two ways only once.
            if (turn == 1 and street == foot) break;
            for ([_]transit_connections.Endpoint{ .from, .to }) |end|
                try result.append(gpa, .{ .station = @intCast(i), .street = street, .projection = near.projection, .end = end });
        }
    }
    return result;
}

fn consider(gpa: Allocator, sites: []Site, index: u32, street: u32, shape: []const geo.FixedLL, road: anytype, coordinates: *std.ArrayList(geo.PointLL), deadline: io.Deadline) !void {
    const access: [2]Access = try road.access(street, index) orelse return;
    const foot = access[0].pedestrian or access[1].pedestrian;
    const bicycle = access[0].bicycle or access[1].bicycle;
    if (!foot and !bicycle) return;
    if (coordinates.items.len == 0) {
        try coordinates.ensureTotalCapacity(gpa, shape.len);
        for (shape) |point| coordinates.appendAssumeCapacity(point.toPoint());
    }
    const site = &sites[index];
    const projection = try snap.project(site.approx, coordinates.items, deadline);
    // Streets come in one order, so the first of two at one distance stays.
    if (foot and projection.squared < site.foot.projection.squared) site.foot = .{ .street = street, .projection = projection };
    if (bicycle and projection.squared < site.bicycle.projection.squared) site.bicycle = .{ .street = street, .projection = projection };
}

/// The cells that hold every station within the cutoff of a street.
fn reach(shape: []const geo.FixedLL) [2]Range {
    var low = shape[0];
    var high = shape[0];
    for (shape[1..]) |point| {
        low = .{ .lng = @min(low.lng, point.lng), .lat = @min(low.lat, point.lat) };
        high = .{ .lng = @max(high.lng, point.lng), .lat = @max(high.lat, point.lat) };
    }
    const north = cutoff / @import("../geo/constants.zig").meters_per_degree_lat * 1e7;
    const widest: f64 = @floatFromInt(@max(@abs(low.lat), @abs(high.lat)));
    // Close to the poles a few cells more do no harm.
    const east = north / @max(0.01, @cos((widest + north) / 1e7 * std.math.rad_per_deg));
    const dx: i64 = @intFromFloat(@ceil(east * 1.01));
    const dy: i64 = @intFromFloat(@ceil(north * 1.01));
    return .{ .init(low.lng - dx, high.lng + dx), .init(low.lat - dy, high.lat + dy) };
}
