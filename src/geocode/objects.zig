//! Find records by the OSM object that they come from.
const std = @import("std");
const io = @import("../infra/io.zig");
const bundle = @import("bundle.zig");
const format = @import("index_model.zig");
const model = @import("model.zig");
const retrieve = @import("query_retrieve.zig");
const sort = @import("sort_runs.zig").sort;
const Allocator = std.mem.Allocator;

pub const Object = struct {
    source: model.Source,
    id: i64,

    fn order(self: Object, other: Object) std.math.Order {
        const sources = std.math.order(@backingInt(self.source), @backingInt(other.source));
        return if (sources == .eq) std.math.order(self.id, other.id) else sources;
    }
};

/// Positions in the order of the OSM objects.
pub const Order = struct {
    /// Record IDs of all places, addresses and POIs.
    objects: []const u32 = &.{},
    /// Rows of `street_ways`.
    way_order: []const u32 = &.{},

    pub fn validate(self: Order, data: bundle.Data, deadline: io.Deadline) !void {
        const counts = countsOf(data);
        if (self.objects.len != counts.total() - counts.street or self.way_order.len != data.street_ways.len)
            return error.InvalidGeocodeObjectOrder;
        var previous: ?Entry = null;
        for (self.objects, 0..) |record, i| {
            if (i % 1024 == 0 and deadline.expired()) return error.DeadlineExceeded;
            const document = counts.document(record) orelse return error.InvalidGeocodeObjectOrder;
            if (document.kind == .street) return error.InvalidGeocodeObjectOrder;
            const entry: Entry = .{ .object = objectOf(data, document), .row = record };
            // No record comes twice in a strict order, so all are there.
            if (previous) |before| if (!Entry.less({}, before, entry)) return error.InvalidGeocodeObjectOrder;
            previous = entry;
        }
        previous = null;
        for (self.way_order, 0..) |row, i| {
            if (i % 1024 == 0 and deadline.expired()) return error.DeadlineExceeded;
            if (row >= data.street_ways.len) return error.InvalidGeocodeObjectOrder;
            const entry: Entry = .{ .object = .{ .source = .way, .id = data.street_ways[row] }, .row = row };
            if (previous) |before| if (!Entry.less({}, before, entry)) return error.InvalidGeocodeObjectOrder;
            previous = entry;
        }
    }
};

const Entry = struct {
    object: Object,
    row: u32,

    fn less(_: void, a: Entry, b: Entry) bool {
        return switch (a.object.order(b.object)) {
            .lt => true,
            .gt => false,
            .eq => a.row < b.row,
        };
    }
};

fn countsOf(data: bundle.Data) format.RecordCounts {
    return .{
        .place = @intCast(data.places.len),
        .street = @intCast(data.streets.len),
        .address = @intCast(data.addresses.len),
        .poi = @intCast(data.pois.len),
    };
}

fn objectOf(data: bundle.Data, document: format.Document) Object {
    const record = retrieve.record(data, document);
    return .{ .source = record.attr.source, .id = record.osm_id };
}

/// `owned` keeps the result, `a` is for the work.
pub fn build(a: Allocator, owned: Allocator, data: bundle.Data, deadline: io.Deadline) !Order {
    const counts = countsOf(data);
    if (counts.total() > std.math.maxInt(u32)) return error.GeocodeSectionTooLarge;
    const total: usize = @intCast(counts.total() - counts.street);
    const entries = try a.alloc(Entry, @max(total, data.street_ways.len));
    defer a.free(entries);
    var scratch: std.ArrayList(Entry) = .empty;
    defer scratch.deinit(a);

    var next: usize = 0;
    for ([_]format.Kind{ .place, .address, .poi }) |kind| {
        const rows = switch (kind) {
            .place => counts.place,
            .address => counts.address,
            .poi => counts.poi,
            .street => unreachable,
        };
        for (0..rows) |row| {
            if (row % 1024 == 0 and deadline.expired()) return error.DeadlineExceeded;
            const document: format.Document = .{ .kind = kind, .row = @intCast(row) };
            entries[next] = .{ .object = objectOf(data, document), .row = counts.id(document).? };
            next += 1;
        }
    }
    const records = try sorted(a, owned, entries[0..total], &scratch, deadline);
    for (data.street_ways, entries[0..data.street_ways.len], 0..) |way, *entry, row| {
        if (row % 1024 == 0 and deadline.expired()) return error.DeadlineExceeded;
        entry.* = .{ .object = .{ .source = .way, .id = way }, .row = @intCast(row) };
    }
    return .{ .objects = records, .way_order = try sorted(a, owned, entries[0..data.street_ways.len], &scratch, deadline) };
}

fn sorted(a: Allocator, owned: Allocator, entries: []Entry, scratch: *std.ArrayList(Entry), deadline: io.Deadline) ![]const u32 {
    try sort(Entry, a, entries, scratch, Entry.less, deadline);
    const rows = try owned.alloc(u32, entries.len);
    for (entries, rows) |entry, *row| row.* = entry.row;
    return rows;
}

/// The record of an object: a place, an address, a POI or the street that a
/// way belongs to, in this order if it is several of them.
pub fn find(data: bundle.Data, object: Object) !?format.Document {
    const order = data.object_order orelse return error.MissingGeocodeObjectOrder;
    const counts = countsOf(data);
    var low: usize = 0;
    var high = order.objects.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (objectOf(data, counts.document(order.objects[middle]).?).order(object) == .lt) low = middle + 1 else high = middle;
    }
    if (low < order.objects.len) {
        const document = counts.document(order.objects[low]).?;
        if (objectOf(data, document).order(object) == .eq) return document;
    }
    if (object.source != .way) return null;
    low = 0;
    high = order.way_order.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (data.street_ways[order.way_order[middle]] < object.id) low = middle + 1 else high = middle;
    }
    if (low == order.way_order.len or data.street_ways[order.way_order[low]] != object.id) return null;
    const row = order.way_order[low];
    // The ways of the streets follow each other.
    low = 0;
    high = data.streets.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        const ways = data.streets[middle].ways;
        if (ways.first + ways.len <= row) low = middle + 1 else high = middle;
    }
    if (low == data.streets.len or data.streets[low].ways.first > row) return null;
    return .{ .kind = .street, .row = @intCast(low) };
}

/// The region of a boundary relation. There are few regions, so it looks at
/// all of them.
pub fn findRegion(data: bundle.Data, relation: i64) ?model.AdminId {
    for (data.admins, 1..) |region, id| if (region.osm_id == relation and !region.attr.is_point) return @fromBackingInt(@intCast(id));
    return null;
}

test "an object is found by its type and its ID" {
    const t = std.testing;
    var storage: std.heap.ArenaAllocator = .init(t.allocator);
    defer storage.deinit();
    const at: model.Coordinate = .{ .lat = 0, .lng = 0 };
    const Make = struct {
        fn record(source: model.Source, id: i64) model.Record {
            return .{ .osm_id = id, .coordinate = at, .attr = .{ .source = source, .importance = 0 } };
        }
    };
    var data: bundle.Data = .{
        .places = &.{.{ .record = Make.record(.relation, 7), .kind = .{} }},
        .streets = &.{
            .{ .record = Make.record(.way, 9), .kind = .{}, .ways = .{ .first = 0, .len = 2 } },
            .{ .record = Make.record(.way, 3), .kind = .{}, .ways = .{ .first = 2, .len = 1 } },
        },
        .addresses = &.{ .{ .record = Make.record(.way, 7) }, .{ .record = Make.record(.node, 7) } },
        .pois = &.{ .{ .record = Make.record(.node, 7), .category = .{}, .kind = .{} }, .{ .record = Make.record(.node, 2), .category = .{}, .kind = .{} } },
        .street_ways = &.{ 9, 12, 3 },
        .admins = &.{ .{ .osm_id = 4, .names = .{}, .attr = .{ .division = .city, .level = 8 } }, .{ .osm_id = 40, .names = .{}, .attr = .{ .division = .city, .level = 8 } } },
    };
    try t.expectError(error.MissingGeocodeObjectOrder, find(data, .{ .source = .node, .id = 7 }));
    data.object_order = try build(t.allocator, storage.allocator(), data, .none);
    try data.object_order.?.validate(data, .none);
    const Case = struct { model.Source, i64, ?format.Document };
    for ([_]Case{
        .{ .node, 7, .{ .kind = .address, .row = 1 } },   .{ .node, 2, .{ .kind = .poi, .row = 1 } },   .{ .way, 7, .{ .kind = .address, .row = 0 } },
        .{ .relation, 7, .{ .kind = .place, .row = 0 } }, .{ .way, 9, .{ .kind = .street, .row = 0 } }, .{ .way, 12, .{ .kind = .street, .row = 0 } },
        .{ .way, 3, .{ .kind = .street, .row = 1 } },     .{ .way, 4, null },                           .{ .way, 13, null },
        .{ .node, 1, null },                              .{ .node, 9, null },                          .{ .relation, 8, null },
    }) |case| try t.expectEqual(case[2], try find(data, .{ .source = case[0], .id = case[1] }));
    try t.expectEqual(2, @backingInt(findRegion(data, 40).?));
    try t.expectEqual(null, findRegion(data, 5));

    const right = data.object_order.?;
    data.object_order = .{ .objects = right.objects[1..], .way_order = right.way_order };
    try t.expectError(error.InvalidGeocodeObjectOrder, data.object_order.?.validate(data, .none));
    data.object_order = .{ .objects = right.objects, .way_order = &.{ 0, 1, 2 } };
    try t.expectError(error.InvalidGeocodeObjectOrder, data.object_order.?.validate(data, .none));
}
