//! Incidents on directed streets: a file beside the live speeds that is
//! replaced as a whole. The live record of a street with incidents says so,
//! and only then does a request open the file.
const std = @import("std");
const io = @import("../infra/io.zig");
const format = @import("../graph/format.zig");
const keys = @import("../graph/edge_keys.zig");
const trip = @import("../api/trip.zig");
const Allocator = std.mem.Allocator;
const EdgeId = format.EdgeId;
const Metadata = trip.IncidentMetadata;

pub const filename = "traffic-incidents.bin";
const magic = "ZRINCDT\x00".*;
const version: u32 = 1;
pub const max_line_bytes = 1 << 20;
/// The end of the year 9999.
const last_moment = 253_402_300_799;

pub const Header = extern struct {
    tag: [8]u8 = magic,
    dataset_uuid: format.DatasetUuid,
    version: u32 = version,
    edge_count: u32,
    place_count: u32,
    incident_count: u32,
    text_bytes: u64,
    reserved: [2]u64 = @splat(0),
};

/// The part of a street that an incident is on, sorted by street and begin.
pub const Place = extern struct {
    edge: u32,
    incident: u32,
    begin: f32,
    end: f32,

    fn before(_: void, a: Place, b: Place) bool {
        if (a.edge != b.edge) return a.edge < b.edge;
        if (a.begin != b.begin) return a.begin < b.begin;
        if (a.incident != b.incident) return a.incident < b.incident;
        return a.end < b.end;
    }
};

comptime {
    std.debug.assert(@sizeOf(Header) == 64 and @offsetOf(Header, "version") == 24 and @offsetOf(Header, "text_bytes") == 40);
    std.debug.assert(@sizeOf(Place) == 16 and @offsetOf(Place, "begin") == 8 and @offsetOf(Place, "end") == 12);
}

pub const View = struct {
    places: []const Place,
    /// Where the text of every incident begins, and the end of the last one.
    offsets: []const u64,
    text: []const u8,

    pub fn parse(bytes: []const u8, uuid: format.DatasetUuid, edge_count: usize) !View {
        const header = &(try io.typedSlice(Header, bytes, 0, 1))[0];
        if (!std.mem.eql(u8, &header.tag, &magic) or header.version != version or !std.mem.allEqual(u64, &header.reserved, 0))
            return error.InvalidIncidentFile;
        if (!std.mem.eql(u8, &header.dataset_uuid, &uuid) or header.edge_count != edge_count)
            return error.IncidentDatasetMismatch;
        const places_at: u64 = @sizeOf(Header);
        const offsets_at = places_at + @as(u64, header.place_count) * @sizeOf(Place);
        const text_at = offsets_at + (@as(u64, header.incident_count) + 1) * @sizeOf(u64);
        if (text_at > bytes.len or header.text_bytes != bytes.len - text_at) return error.InvalidIncidentFile;
        return .{
            .places = try io.typedSlice(Place, bytes, @intCast(places_at), header.place_count),
            .offsets = try io.typedSlice(u64, bytes, @intCast(offsets_at), @as(usize, header.incident_count) + 1),
            .text = bytes[@intCast(text_at)..],
        };
    }

    /// The places on a street, by where they begin.
    pub fn on(self: View, edge: EdgeId) []const Place {
        const first = std.sort.partitionPoint(Place, self.places, @backingInt(edge), isBefore);
        var last = first;
        while (last < self.places.len and self.places[last].edge == @backingInt(edge)) last += 1;
        return self.places[first..last];
    }

    fn isBefore(edge: u32, place: Place) bool {
        return place.edge < edge;
    }

    /// The incident with its text in `a`.
    pub fn read(self: View, a: Allocator, index: u32) !Metadata {
        if (@as(usize, index) + 1 >= self.offsets.len) return error.InvalidIncidentFile;
        const begin = self.offsets[index];
        const end = self.offsets[index + 1];
        if (begin > end or end > self.text.len) return error.InvalidIncidentFile;
        return std.json.parseFromSliceLeaky(Metadata, a, self.text[@intCast(begin)..@intCast(end)], .{ .allocate = .alloc_always }) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidIncidentFile;
    }
};

/// Where a running server finds the incidents of its graph.
pub const Source = struct {
    dir: io.Directory,
    uuid: format.DatasetUuid,
    edge_count: usize,

    pub const Opened = struct {
        mapping: io.Mapping,
        view: View,

        pub fn close(self: Opened) void {
            self.mapping.unmap();
        }
    };

    pub fn open(self: Source) !?Opened {
        const file = self.dir.readFile(filename) catch |err| return if (err == error.FileNotFound) null else err;
        defer file.close();
        const mapping = try io.Mapping.mapFd(file, .read_only);
        errdefer mapping.unmap();
        return .{ .mapping = mapping, .view = try View.parse(mapping.bytes, self.uuid, self.edge_count) };
    }
};

/// A file that cannot be read is no reason to refuse a route.
pub fn open(source: ?Source) ?Source.Opened {
    const found = source orelse return null;
    return found.open() catch |err| {
        std.log.warn("the incidents cannot be read ({t})", .{err});
        return null;
    };
}

/// One line of the input: an incident and the streets that it is on.
const Row = struct {
    id: u64,
    type: []const u8,
    impact: []const u8 = "unknown",
    description: []const u8 = "",
    long_description: []const u8 = "",
    sub_type: []const u8 = "",
    sub_type_description: []const u8 = "",
    alertc_codes: []const u32 = &.{},
    creation_time: u64 = 0,
    start_time: u64 = 0,
    end_time: u64 = 0,
    road_closed: bool = false,
    congestion: ?u32 = null,
    lanes_blocked: []const []const u8 = &.{},
    num_lanes_blocked: u64 = 0,
    clear_lanes: []const u8 = "",
    length: u32 = 0,
    display_ll: ?struct { lat: f64, lon: f64 } = null,
    locations: []const struct { edge_key: []const u8, begin: f32 = 0, end: f32 = 1 },
};

pub const Report = struct {
    rows: usize = 0,
    invalid_rows: usize = 0,
    duplicate_ids: usize = 0,
    /// Incidents that were over already.
    ended: usize = 0,
    incidents: usize = 0,
    places: usize = 0,
    unknown: usize = 0,
    unknown_keys: []const keys.Key = &.{},
    not_drivable: usize = 0,

    pub fn deinit(self: Report, a: Allocator) void {
        a.free(self.unknown_keys);
    }
};

/// The file for `input`, one JSON object a line. `lookup.edge(key)` gives the
/// street of a key and `lookup.drivable(edge)` whether it has a live record.
pub fn encode(gpa: Allocator, input: []const u8, lookup: anytype, uuid: format.DatasetUuid, edge_count: usize, now: u64, report: *Report, deadline: io.Deadline) ![]u8 {
    var places: std.ArrayList(Place) = .empty;
    defer places.deinit(gpa);
    var offsets: std.ArrayList(u64) = .empty;
    defer offsets.deinit(gpa);
    var text: io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    var ids: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer ids.deinit(gpa);
    var missing: std.AutoArrayHashMapUnmanaged(keys.Key, void) = .empty;
    defer missing.deinit(gpa);
    var storage: std.heap.ArenaAllocator = .init(gpa);
    defer storage.deinit();

    const bom = "\xef\xbb\xbf";
    var lines = std.mem.tokenizeAny(u8, if (std.mem.startsWith(u8, input, bom)) input[bom.len..] else input, "\r\n");
    while (lines.next()) |line| {
        if (deadline.expired()) return error.DeadlineExceeded;
        if (std.mem.trim(u8, line, " \t").len == 0) continue;
        report.rows += 1;
        _ = storage.reset(.retain_capacity);
        const row = parseRow(storage.allocator(), line) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            report.invalid_rows += 1;
            continue;
        };
        if (row.end_time != 0 and row.end_time <= now) {
            report.ended += 1;
            continue;
        }
        if ((try ids.getOrPut(gpa, row.id)).found_existing) {
            report.duplicate_ids += 1;
            continue;
        }
        const index = std.math.cast(u32, offsets.items.len) orelse return error.TooManyIncidents;
        const before = places.items.len;
        for (row.locations) |location| {
            const key = keys.Key.parse(location.edge_key) catch unreachable; // `parseRow` did
            const edge = (try lookup.edge(key)) orelse {
                report.unknown += 1;
                _ = try missing.getOrPut(gpa, key);
                continue;
            };
            if (!lookup.drivable(edge)) {
                report.not_drivable += 1;
                continue;
            }
            try places.append(gpa, .{ .edge = @backingInt(edge), .incident = index, .begin = location.begin, .end = location.end });
        }
        if (places.items.len == before) continue;
        try offsets.append(gpa, text.written().len);
        std.json.Stringify.value(metadata(row), .{ .emit_null_optional_fields = false }, &text.writer) catch return error.OutOfMemory;
    }
    try offsets.append(gpa, text.written().len);
    std.mem.sortUnstable(Place, places.items, {}, Place.before);
    report.incidents = offsets.items.len - 1;
    report.places = places.items.len;

    const header: Header = .{
        .dataset_uuid = uuid,
        .edge_count = std.math.cast(u32, edge_count) orelse return error.TooManyIncidents,
        .place_count = std.math.cast(u32, places.items.len) orelse return error.TooManyIncidents,
        .incident_count = @intCast(offsets.items.len - 1),
        .text_bytes = text.written().len,
    };
    const parts = [_][]const u8{ std.mem.asBytes(&header), std.mem.sliceAsBytes(places.items), std.mem.sliceAsBytes(offsets.items), text.written() };
    const bytes = try std.mem.concat(gpa, u8, &parts);
    errdefer gpa.free(bytes);
    report.unknown_keys = try gpa.dupe(keys.Key, missing.keys());
    return bytes;
}

fn parseRow(a: Allocator, line: []const u8) !Row {
    if (line.len > max_line_bytes) return error.InvalidIncident;
    const row = try std.json.parseFromSliceLeaky(Row, a, line, .{});
    if (tag(trip.IncidentType, row.type) == null or tag(trip.IncidentImpact, row.impact) == null) return error.InvalidIncident;
    if (row.locations.len == 0) return error.InvalidIncident;
    for ([_]u64{ row.creation_time, row.start_time, row.end_time }) |at| if (at > last_moment) return error.InvalidIncident;
    if (row.display_ll) |at| if (!(@abs(at.lat) <= 90 and @abs(at.lon) <= 180)) return error.InvalidIncident;
    for (row.locations) |location| {
        if (!(location.begin >= 0 and location.end >= location.begin and location.end <= 1)) return error.InvalidIncident;
        _ = try keys.Key.parse(location.edge_key);
    }
    return row;
}

/// The names are those of an OSRM response, such as `lane_restriction`.
fn tag(comptime Tag: type, name: []const u8) ?Tag {
    inline for (comptime std.meta.fieldNames(Tag)) |field| {
        if (std.ascii.eqlIgnoreCase(field, name)) return @field(Tag, field);
    }
    return null;
}

fn metadata(row: Row) Metadata {
    return .{
        .type = tag(trip.IncidentType, row.type).?,
        .impact = tag(trip.IncidentImpact, row.impact).?,
        .alertc_codes = row.alertc_codes,
        .description = row.description,
        .sub_type = row.sub_type,
        .sub_type_description = row.sub_type_description,
        .start_time = row.start_time,
        .end_time = row.end_time,
        .road_closed = row.road_closed,
        .congestion = if (row.congestion) |value| .{ .value = value } else null,
        .lanes_blocked = row.lanes_blocked,
        .creation_time = row.creation_time,
        .long_description = row.long_description,
        .clear_lanes = row.clear_lanes,
        .num_lanes_blocked = row.num_lanes_blocked,
        .length = row.length,
        .display_ll = if (row.display_ll) |at| .{ .lat = at.lat, .lng = at.lon } else null,
        .id = row.id,
    };
}

const testing = std.testing;
const TestStreets = struct {
    fn edge(_: TestStreets, key: keys.Key) !?EdgeId {
        return if (key.way_id < 5) @fromBackingInt(@as(u32, @intCast(key.way_id))) else null;
    }

    fn drivable(_: TestStreets, id: EdgeId) bool {
        return @backingInt(id) != 4;
    }
};

test "incidents are read back by street" {
    const uuid: format.DatasetUuid = @splat(7);
    const input =
        \\{"id":18446744073709551615,"type":"construction","impact":"major","description":"Ünal's \"bridge\"","road_closed":true,"congestion":9,"lanes_blocked":["LEFT"],"display_ll":{"lat":1.5,"lon":2.5},"locations":[{"edge_key":"3,1,2,forward","begin":0.5},{"edge_key":"1,1,2,forward"}]}
        \\{"id":2,"type":"ACCIDENT","locations":[{"edge_key":"3,1,2,forward","begin":0.25,"end":0.75},{"edge_key":"9,1,2,forward"},{"edge_key":"4,1,2,forward"}]}
        \\
        \\{"id":2,"type":"weather","locations":[{"edge_key":"1,1,2,forward"}]}
        \\{"id":3,"type":"weather","end_time":99,"locations":[{"edge_key":"1,1,2,forward"}]}
        \\{"id":4,"type":"flood","locations":[{"edge_key":"1,1,2,forward"}]}
        \\{"id":5,"type":"weather","locations":[{"edge_key":"1,1,2,forward","begin":0.5,"end":0.25}]}
        \\{"id":6,"type":"weather","locations":[]}
        \\{"id":8,"type":"weather","start_time":253402300800,"locations":[{"edge_key":"1,1,2,forward"}]}
        \\{"id":7,"type":"weather","locations":[{"edge_key":"9,1,2,forward"}]}
        \\nonsense
    ;
    var report: Report = .{};
    defer report.deinit(testing.allocator);
    const bytes = try encode(testing.allocator, input, TestStreets{}, uuid, 5, 100, &report, .none);
    defer testing.allocator.free(bytes);
    try testing.expectEqual(10, report.rows);
    try testing.expectEqual(5, report.invalid_rows);
    try testing.expectEqual(1, report.duplicate_ids);
    try testing.expectEqual(1, report.ended);
    try testing.expectEqual(2, report.incidents);
    try testing.expectEqual(3, report.places);
    try testing.expectEqual(2, report.unknown);
    try testing.expectEqual(1, report.unknown_keys.len);
    try testing.expectEqual(1, report.not_drivable);

    const aligned = try testing.allocator.alignedAlloc(u8, .of(Header), bytes.len);
    defer testing.allocator.free(aligned);
    @memcpy(aligned, bytes);
    const view = try View.parse(aligned, uuid, 5);
    try testing.expectEqual(0, view.on(@fromBackingInt(@as(u32, 0))).len);
    try testing.expectEqual(1, view.on(@fromBackingInt(@as(u32, 1))).len);
    const both = view.on(@fromBackingInt(@as(u32, 3)));
    try testing.expectEqual(2, both.len);
    try testing.expectEqual(0.25, both[0].begin);
    try testing.expectEqual(1, both[1].end);
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const works = try view.read(storage.allocator(), both[1].incident);
    try testing.expectEqual(std.math.maxInt(u64), works.id);
    try testing.expectEqual(.CONSTRUCTION, works.type);
    try testing.expectEqual(.MAJOR, works.impact);
    try testing.expectEqualStrings("Ünal's \"bridge\"", works.description);
    try testing.expect(works.road_closed);
    try testing.expectEqual(9, works.congestion.?.value);
    try testing.expectEqualStrings("LEFT", works.lanes_blocked[0]);
    try testing.expectEqual(2.5, works.display_ll.?.lng);
    try testing.expectError(error.InvalidIncidentFile, view.read(storage.allocator(), 2));

    try testing.expectError(error.IncidentDatasetMismatch, View.parse(aligned, @splat(8), 5));
    try testing.expectError(error.IncidentDatasetMismatch, View.parse(aligned, uuid, 6));
    try testing.expectError(error.InvalidIncidentFile, View.parse(aligned[0 .. aligned.len - 1], uuid, 5));
}
