// Ported from lua/graph.lua, src/mjolnir/pbfgraphparser.cc and
// src/mjolnir/graphbuilder.cc (Valhalla 3.9.3).
//! Cycle routes that are mapped as relations. Every way in one belongs to its network.
const std = @import("std");
const io = @import("../infra/io.zig");
const checkpoint = @import("checkpoint.zig");
const BikeNetwork = @import("../graph/constants.zig").BikeNetwork;
const Relation = @import("pbf/block.zig").Relation;
const Allocator = std.mem.Allocator;

const Row = extern struct {
    way: i64,
    network: BikeNetwork,
    padding: [7]u8 = @splat(0),
};

comptime {
    std.debug.assert(@import("builtin").target.cpu.arch.endian() == .little);
    std.debug.assert(@sizeOf(Row) == 16 and @offsetOf(Row, "way") == 0 and @offsetOf(Row, "network") == 8);
}

pub const Catalog = struct {
    a: Allocator,
    deadline: io.Deadline,
    ways: std.AutoHashMapUnmanaged(i64, BikeNetwork) = .empty,

    pub fn deinit(self: *Catalog) void {
        self.ways.deinit(self.a);
    }

    pub fn addRelation(self: *Catalog, relation: Relation) !void {
        var is_route = false;
        var kind: []const u8 = "";
        var name: []const u8 = "";
        var tags = relation.tags;
        while (try tags.next()) |tag| {
            if (std.mem.eql(u8, tag.key, "type")) {
                is_route = std.mem.eql(u8, tag.value, "route");
            } else if (std.mem.eql(u8, tag.key, "route")) {
                kind = tag.value;
            } else if (std.mem.eql(u8, tag.key, "network")) {
                name = tag.value;
            }
        }
        if (!is_route) return;
        const network = networkOf(kind, name) orelse return;
        var members = relation.members;
        var i: usize = 0;
        while (try members.next()) |member| : (i += 1) {
            if (i % 256 == 0 and self.deadline.expired()) return error.DeadlineExceeded;
            // Valhalla also files the IDs of nodes and relations, as if they were ways.
            if (member.type != .way) continue;
            const entry = try self.ways.getOrPutValue(self.a, member.ref, .{});
            entry.value_ptr.* = entry.value_ptr.merge(network);
        }
    }

    pub fn of(self: *const Catalog, way: i64) BikeNetwork {
        return self.ways.get(way) orelse .{};
    }

    pub fn save(self: *const Catalog, tx: *checkpoint.Transaction) !void {
        if (self.ways.count() == 0) return;
        const rows = try self.a.alloc(Row, self.ways.count());
        defer self.a.free(rows);
        var entries = self.ways.iterator();
        for (rows, 0..) |*row, i| {
            if (i % 256 == 0 and self.deadline.expired()) return error.DeadlineExceeded;
            const entry = entries.next().?;
            row.* = .{ .way = entry.key_ptr.*, .network = entry.value_ptr.* };
        }
        try tx.writeArray(rows, .bike_routes);
    }

    pub fn load(self: *Catalog, saved: *const checkpoint.Existing) !void {
        if (saved.manifest.files.get(.bike_routes) == null) return;
        const map = try saved.map(.bike_routes, self.deadline);
        defer map.unmap();
        for (try checkpoint.array(Row, map), 0..) |row, i| {
            if (i % 256 == 0 and self.deadline.expired()) return error.DeadlineExceeded;
            const entry = try self.ways.getOrPut(self.a, row.way);
            if (entry.found_existing or row.network.reserved != 0) return error.InvalidCheckpoint;
            entry.value_ptr.* = row.network;
        }
    }
};

/// A mountain bike route only counts as one, whatever network it names.
fn networkOf(route: []const u8, name: []const u8) ?BikeNetwork {
    const mountain = std.mem.eql(u8, route, "mtb");
    if (name.len == 0 or !(mountain or std.mem.eql(u8, route, "bicycle"))) return null;
    if (mountain or std.mem.eql(u8, name, "mtb")) return .{ .mtb = true };
    if (std.mem.eql(u8, name, "ncn")) return .{ .ncn = true };
    if (std.mem.eql(u8, name, "rcn")) return .{ .rcn = true };
    if (std.mem.eql(u8, name, "lcn")) return .{ .lcn = true };
    return null;
}

test "a cycle route counts by its network, a mountain bike route by its kind" {
    const testing = std.testing;
    try testing.expectEqual(@as(?BikeNetwork, .{ .ncn = true }), networkOf("bicycle", "ncn"));
    try testing.expectEqual(@as(?BikeNetwork, .{ .rcn = true }), networkOf("bicycle", "rcn"));
    try testing.expectEqual(@as(?BikeNetwork, .{ .lcn = true }), networkOf("bicycle", "lcn"));
    try testing.expectEqual(@as(?BikeNetwork, .{ .mtb = true }), networkOf("bicycle", "mtb"));
    try testing.expectEqual(@as(?BikeNetwork, .{ .mtb = true }), networkOf("mtb", "lcn"));
    try testing.expectEqual(@as(?BikeNetwork, null), networkOf("mtb", ""));
    try testing.expectEqual(@as(?BikeNetwork, null), networkOf("bicycle", "icn"));
    try testing.expectEqual(@as(?BikeNetwork, null), networkOf("bicycle", ""));
    try testing.expectEqual(@as(?BikeNetwork, null), networkOf("road", "ncn"));
}
