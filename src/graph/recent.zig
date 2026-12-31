//! Where requests went lately, by the leaf cells of the graph's node order.
//! A server writes the places down for its next start, and reads those parts
//! of its files before anybody asks for them.
//!
//! The list has coordinates, so that it is as good for a newer graph.
const std = @import("std");
const io = @import("../infra/io.zig");
const format = @import("format.zig");
const Cell = @import("dissection_cells.zig").Cell;
const Allocator = std.mem.Allocator;

pub const filename = "recent-places.bin";
const magic = "ZRRECNT1".*;
/// More than a server is asked to keep, and still a small file.
pub const max_places = 1 << 16;

pub const Place = extern struct {
    /// Since 1970.
    minute: u32,
    lat: i32,
    lng: i32,
};

const Header = extern struct {
    magic_tag: [8]u8 = magic,
    count: u32,
    reserved: u32 = 0,
};

comptime {
    std.debug.assert(@import("builtin").target.cpu.arch.endian() == .little);
    std.debug.assert(@sizeOf(Place) == 12 and @offsetOf(Place, "minute") == 0 and @offsetOf(Place, "lat") == 4 and @offsetOf(Place, "lng") == 8);
    std.debug.assert(@sizeOf(Header) == 16 and @offsetOf(Header, "count") == 8 and @offsetOf(Header, "reserved") == 12);
}

const Leaf = struct { first: u32, cell: u32 };

pub const Recent = struct {
    /// In the order of their nodes.
    leaves: []const Leaf,
    /// For each leaf the minute that somebody last asked for it, and the node.
    seen: []std.atomic.Value(u64),
    /// It has the places of the run before, too.
    complete: std.atomic.Value(bool) = .init(false),

    pub fn init(gpa: Allocator, cells: []const Cell) !Recent {
        var leaves: std.ArrayList(Leaf) = .empty;
        errdefer leaves.deinit(gpa);
        for (cells, 0..) |cell, i| {
            if (cell.isLeaf()) try leaves.append(gpa, .{ .first = cell.begin, .cell = @intCast(i) });
        }
        const seen = try gpa.alloc(std.atomic.Value(u64), leaves.items.len);
        errdefer gpa.free(seen);
        @memset(seen, .init(0));
        return .{ .leaves = try leaves.toOwnedSlice(gpa), .seen = seen };
    }

    pub fn deinit(self: *Recent, gpa: Allocator) void {
        gpa.free(self.leaves);
        gpa.free(self.seen);
        self.* = undefined;
    }

    /// The leaf that has a node. One of a separator counts for the leaf before
    /// it, whose streets it ends.
    fn leafOf(self: Recent, node: u32) usize {
        const after = std.sort.upperBound(Leaf, self.leaves, node, struct {
            fn order(wanted: u32, leaf: Leaf) std.math.Order {
                return std.math.order(wanted, leaf.first);
            }
        }.order);
        return after -| 1;
    }

    /// From any thread. Writes at most once a minute for each leaf.
    pub fn note(self: Recent, node: u32, minute: u32) void {
        if (self.leaves.len == 0) return;
        const slot = &self.seen[self.leafOf(node)];
        if (slot.load(.monotonic) >> 32 >= minute) return;
        slot.store(@as(u64, minute) << 32 | node, .monotonic);
    }

    /// The cell that has a node, for reading it ahead.
    pub fn cellOf(self: Recent, node: u32) ?u32 {
        return if (self.leaves.len == 0) null else self.leaves[self.leafOf(node)].cell;
    }

    /// At most `limit` places, the latest first.
    pub fn places(self: Recent, gpa: Allocator, coordinates: []const format.Coordinate, limit: usize) ![]Place {
        var all: std.ArrayList(Place) = .empty;
        errdefer all.deinit(gpa);
        for (self.seen) |*slot| {
            const value = slot.load(.monotonic);
            const node: u32 = @truncate(value);
            if (value >> 32 == 0 or node >= coordinates.len) continue;
            try all.append(gpa, .{ .minute = @intCast(value >> 32), .lat = coordinates[node].lat, .lng = coordinates[node].lng });
        }
        std.mem.sortUnstable(Place, all.items, {}, later);
        all.shrinkRetainingCapacity(@min(all.items.len, limit, max_places));
        return all.toOwnedSlice(gpa);
    }

    fn later(_: void, a: Place, b: Place) bool {
        if (a.minute != b.minute) return a.minute > b.minute;
        return if (a.lat != b.lat) a.lat < b.lat else a.lng < b.lng;
    }
};

pub fn write(gpa: Allocator, directory: io.Directory, places: []const Place) !void {
    const header: Header = .{ .count = @intCast(places.len) };
    const bytes = try std.mem.concat(gpa, u8, &.{ std.mem.asBytes(&header), std.mem.sliceAsBytes(places) });
    defer gpa.free(bytes);
    try directory.writeAtomic(filename, bytes);
}

/// Null if there is no list yet.
pub fn read(gpa: Allocator, directory: io.Directory) !?[]Place {
    const file = directory.readFile(filename) catch |err| return if (err == error.FileNotFound) null else err;
    defer file.close();
    const size = try file.size();
    if (size < @sizeOf(Header) or size > @sizeOf(Header) + max_places * @sizeOf(Place)) return error.InvalidRecentPlaces;
    const bytes = try gpa.alloc(u8, @intCast(size));
    defer gpa.free(bytes);
    try file.preadAll(bytes, 0);
    return try parse(gpa, bytes);
}

/// Of a file that anybody may have written.
pub fn parse(gpa: Allocator, bytes: []const u8) ![]Place {
    if (bytes.len < @sizeOf(Header)) return error.InvalidRecentPlaces;
    const header = std.mem.bytesToValue(Header, bytes[0..@sizeOf(Header)]);
    const rest = bytes[@sizeOf(Header)..];
    if (!std.mem.eql(u8, &header.magic_tag, &magic) or header.reserved != 0 or header.count > max_places or
        rest.len != @as(usize, header.count) * @sizeOf(Place)) return error.InvalidRecentPlaces;
    const places = try gpa.alloc(Place, header.count);
    errdefer gpa.free(places);
    @memcpy(std.mem.sliceAsBytes(places), rest);
    for (places) |place| {
        if (place.minute == 0 or @abs(@as(i64, place.lat)) > 900_000_000 or @abs(@as(i64, place.lng)) > 1_800_000_000)
            return error.InvalidRecentPlaces;
    }
    return places;
}

const testing = std.testing;

/// Two leaves, [0, 2) and [2, 5), and node 5 between them.
const sample = [_]Cell{
    .{ .begin = 0, .separator_begin = 5, .end = 6, .left = 1, .right = 2, .subtree_end = 3 },
    .{ .begin = 0, .separator_begin = 2, .end = 2, .subtree_end = 2 },
    .{ .begin = 2, .separator_begin = 5, .end = 5, .subtree_end = 3 },
};

test "each cell keeps the last place that somebody asked for" {
    const a = testing.allocator;
    var recent: Recent = try .init(a, &sample);
    defer recent.deinit(a);
    const coordinates = [_]format.Coordinate{ .{ .lng = 0, .lat = 0 }, .{ .lng = 1, .lat = 10 }, .{ .lng = 2, .lat = 20 }, .{ .lng = 3, .lat = 30 }, .{ .lng = 4, .lat = 40 }, .{ .lng = 5, .lat = 50 } };
    recent.note(1, 100);
    recent.note(3, 90);
    // Within the same minute the first stays, and an old one changes nothing.
    recent.note(0, 100);
    recent.note(4, 80);
    try testing.expectEqual(@as(?u32, 1), recent.cellOf(1));
    try testing.expectEqual(@as(?u32, 2), recent.cellOf(2));
    try testing.expectEqual(@as(?u32, 2), recent.cellOf(5));
    const both = try recent.places(a, &coordinates, 10);
    defer a.free(both);
    try testing.expectEqualSlices(Place, &.{ .{ .minute = 100, .lat = 10, .lng = 1 }, .{ .minute = 90, .lat = 30, .lng = 3 } }, both);
    const one = try recent.places(a, &coordinates, 1);
    defer a.free(one);
    try testing.expectEqualSlices(Place, both[0..1], one);
    var none: Recent = try .init(a, &.{});
    defer none.deinit(a);
    none.note(0, 1);
    try testing.expectEqual(@as(?u32, null), none.cellOf(0));
}

test "a list of places survives a restart, and a broken one is refused" {
    const a = testing.allocator;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{temporary.sub_path});
    defer a.free(path);
    const directory = try io.Directory.open(path);
    defer directory.close();
    try testing.expectEqual(@as(?[]Place, null), try read(a, directory));
    const places = [_]Place{ .{ .minute = 7, .lat = 520_000_000, .lng = 50_000_000 }, .{ .minute = 6, .lat = -900_000_000, .lng = 1_800_000_000 } };
    try write(a, directory, &places);
    const kept = (try read(a, directory)).?;
    defer a.free(kept);
    try testing.expectEqualSlices(Place, &places, kept);

    var bytes: [@sizeOf(Header) + @sizeOf(Place)]u8 = undefined;
    @memcpy(bytes[0..@sizeOf(Header)], std.mem.asBytes(&Header{ .count = 1 }));
    @memcpy(bytes[@sizeOf(Header)..], std.mem.asBytes(&places[0]));
    a.free(try parse(a, &bytes));
    try testing.expectError(error.InvalidRecentPlaces, parse(a, bytes[0 .. bytes.len - 1]));
    for ([_]struct { usize, u8 }{ .{ 0, 'x' }, .{ 8, 2 }, .{ 12, 1 }, .{ 23, 0x7f } }) |change| {
        var broken = bytes;
        broken[change[0]] = change[1];
        try testing.expectError(error.InvalidRecentPlaces, parse(a, &broken));
    }
    try directory.writeAtomic(filename, "ZRRECNT1");
    try testing.expectError(error.InvalidRecentPlaces, read(a, directory));
}
