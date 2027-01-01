//! The city and the quarter of features that no boundary gives them, from the
//! points of towns and villages around them and from their own address tags.
const std = @import("std");
const io = @import("../infra/io.zig");
const geo = @import("../geo/point.zig");
const analysis = @import("analyze.zig");
const model = @import("model.zig");
const tags = @import("tags.zig");
const Allocator = std.mem.Allocator;
const PointLL = geo.PointLL;

/// Each reaches about as far as such a place does with the land around it.
const Kind = enum {
    city,
    town,
    village,
    suburb,
    hamlet,
    quarter,
    neighbourhood,

    fn reach(self: Kind) f64 {
        return switch (self) {
            .city => 12_000,
            .town => 6_000,
            .village => 3_000,
            .suburb => 2_000,
            .hamlet => 1_500,
            .quarter => 1_200,
            .neighbourhood => 800,
        };
    }

    fn can(self: Kind, role: Role) bool {
        return switch (role) {
            .city => self == .city or self == .town or self == .village,
            .district => self != .city,
        };
    }
};

pub const Role = enum {
    city,
    district,

    /// So many times its reach away a place still counts. Every address is in
    /// a city, but not in a quarter.
    fn furthest(self: Role) f64 {
        return if (self == .city) 2 else 1;
    }

    fn cell(self: Role) f64 {
        return if (self == .city) 0.25 else 0.06;
    }

    fn radius(self: Role) f64 {
        return self.furthest() * (if (self == .city) Kind.city else Kind.town).reach();
    }
};

/// Postal towns are further away than that at times.
const named_radius = 40_000.0;
const metres_per_degree = 111_195.0;

const Spot = struct {
    point: PointLL,
    kind: Kind,
    osm_id: i64,
    names: model.Span,
    /// The smallest region around it that is larger than a city.
    parent: model.AdminId,
    /// Its rows among the regions, once something is in it.
    regions: [2]model.AdminId = @splat(.unknown),
};

const Cell = struct { role: Role, lat: i32, lng: i32 };

pub const Settlements = struct {
    a: Allocator,
    pool: *tags.Pool,
    /// The regions with a boundary come first.
    boundaries: []const model.Admin,
    deadline: io.Deadline,
    added: std.ArrayList(model.Admin) = .empty,
    spots: std.ArrayList(Spot) = .empty,
    cells: std.AutoHashMapUnmanaged(Cell, std.ArrayList(u32)) = .empty,
    named: std.AutoHashMapUnmanaged(u32, std.ArrayList(u32)) = .empty,
    /// Towns that only addresses name, by text and role.
    unmapped: std.AutoHashMapUnmanaged([2]u32, model.AdminId) = .empty,
    /// The number of a name as it is searched for, by its text and by its words.
    keys: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    words: std.StringHashMapUnmanaged(u32) = .empty,
    known: std.AutoHashMapUnmanaged([2]u32, bool) = .empty,
    scratch: analysis.Scratch = .{},
    memory: std.heap.ArenaAllocator,

    pub fn init(a: Allocator, pool: *tags.Pool, boundaries: []const model.Admin, deadline: io.Deadline) Settlements {
        return .{ .a = a, .pool = pool, .boundaries = boundaries, .deadline = deadline, .memory = .init(a) };
    }

    pub fn deinit(self: *Settlements) void {
        self.scratch.deinit(self.a);
        self.added.deinit(self.a);
        self.memory.deinit();
    }

    /// All places have to be known before the first `settle`.
    pub fn add(self: *Settlements, place: model.Place) !void {
        const kind = std.meta.stringToEnum(Kind, try self.pool.stableText(place.kind)) orelse return;
        const record = place.record;
        if (record.names.len == 0) return;
        const owned = self.memory.allocator();
        const id = std.math.cast(u32, self.spots.items.len) orelse return error.GeocodeSectionTooLarge;
        const h = record.hierarchy;
        const point = record.coordinate.toPoint();
        try self.spots.append(owned, .{
            .point = point,
            .kind = kind,
            .osm_id = record.osm_id,
            .names = record.names,
            .parent = if (h.county != .unknown) h.county else if (h.state != .unknown) h.state else h.country,
        });
        for (std.enums.values(Role)) |role| if (kind.can(role)) {
            const list = try self.cells.getOrPutValue(owned, cellOf(role, point), .empty);
            try list.value_ptr.append(owned, id);
        };
        const names = try record.names.get(@as([]const model.Name, self.pool.names.items));
        for (names) |name| {
            const list = try self.named.getOrPutValue(owned, try self.keyOf(name.text), .empty);
            const ids = list.value_ptr;
            if (ids.items.len == 0 or ids.items[ids.items.len - 1] != id) try ids.append(owned, id);
        }
    }

    pub fn hasBoundary(self: *const Settlements, id: model.AdminId) bool {
        return id != .unknown and @backingInt(id) <= self.boundaries.len;
    }

    /// Fills in what the boundaries leave open. `said` is the city in the
    /// address of the feature itself, which goes before what is near.
    pub fn settle(self: *Settlements, record: *model.Record, said: model.Span) !void {
        const h = &record.hierarchy;
        const point = record.coordinate.toPoint();
        const bounded = h.city != .unknown;
        if (!bounded) {
            if (try self.nearest(point, .city)) |spot| h.city = try self.regionOf(spot, .city);
        }
        const quarter = if (h.district == .unknown) try self.nearest(point, .district) else null;
        if (said.len != 0) {
            const key = try self.keyOf(said);
            const known = try self.goesBy(h.city, key) or try self.goesBy(h.district, key) or
                (if (quarter) |spot| try self.isNamed(self.spots.items[spot].names, key) else false);
            if (!known) {
                const role: Role = if (bounded) .district else .city;
                const town = if (try self.nearestNamed(point, key)) |spot| try self.regionOf(spot, role) else try self.unmappedTown(said, role, h.country);
                if (role == .city) h.city = town else h.district = town;
            }
        }
        if (h.district == .unknown) if (quarter) |spot| {
            if (!try self.sameName(h.city, self.spots.items[spot].names)) h.district = try self.regionOf(spot, .district);
        };
        if (self.region(h.district)) |row| {
            if (try self.sameName(h.city, row.names)) h.district = .unknown;
        }
    }

    pub fn region(self: *const Settlements, id: model.AdminId) ?*const model.Admin {
        const row = @backingInt(id);
        if (row == 0) return null;
        if (row <= self.boundaries.len) return &self.boundaries[row - 1];
        return &self.added.items[row - 1 - self.boundaries.len];
    }

    fn cellOf(role: Role, point: PointLL) Cell {
        return .{ .role = role, .lat = @intFromFloat(@floor(point.lat / role.cell())), .lng = @intFromFloat(@floor(point.lng / role.cell())) };
    }

    fn nearest(self: *Settlements, point: PointLL, role: Role) !?u32 {
        const own = cellOf(role, point);
        const around: i32 = @intFromFloat(@round(360 / role.cell()));
        const up: i32 = @intFromFloat(@ceil(role.radius() / metres_per_degree / role.cell()));
        const narrow = @max(0.05, @cos(std.math.degreesToRadians(point.lat)));
        const across: i32 = @intFromFloat(@ceil(role.radius() / metres_per_degree / narrow / role.cell()));
        var best: ?u32 = null;
        var least = role.furthest();
        var lat = own.lat - up;
        while (lat <= own.lat + up) : (lat += 1) {
            if (self.deadline.expired()) return error.DeadlineExceeded;
            var lng = own.lng - across;
            while (lng <= own.lng + across) : (lng += 1) {
                const wrapped = if (lng < -@divExact(around, 2)) lng + around else if (lng >= @divExact(around, 2)) lng - around else lng;
                const list = self.cells.get(.{ .role = role, .lat = lat, .lng = wrapped }) orelse continue;
                for (list.items) |id| {
                    const spot = &self.spots.items[id];
                    const share = apart(point, spot.point) / spot.kind.reach();
                    if (share > least or (share == least and best != null)) continue;
                    best = id;
                    least = share;
                }
            }
        }
        return best;
    }

    fn nearestNamed(self: *Settlements, point: PointLL, key: u32) !?u32 {
        const list = self.named.get(key) orelse return null;
        var best: ?u32 = null;
        var least: f64 = named_radius;
        for (list.items, 0..) |id, i| {
            if (i % 256 == 0 and self.deadline.expired()) return error.DeadlineExceeded;
            const metres = apart(point, self.spots.items[id].point);
            if (metres >= least) continue;
            best = id;
            least = metres;
        }
        return best;
    }

    /// Good enough over a few kilometres.
    fn apart(a: PointLL, b: PointLL) f64 {
        const north = (b.lat - a.lat) * metres_per_degree;
        const east = geo.wrappedLongitudeDelta(b.lng, a.lng) * metres_per_degree * @cos(std.math.degreesToRadians((a.lat + b.lat) / 2));
        return @sqrt(north * north + east * east);
    }

    fn regionOf(self: *Settlements, id: u32, role: Role) !model.AdminId {
        const spot = &self.spots.items[id];
        const slot = &spot.regions[@backingInt(role)];
        if (slot.* == .unknown) slot.* = try self.addRegion(role, .{ .osm_id = spot.osm_id, .names = spot.names, .parent = spot.parent, .attr = undefined });
        return slot.*;
    }

    fn unmappedTown(self: *Settlements, said: model.Span, role: Role, country: model.AdminId) !model.AdminId {
        const entry = try self.unmapped.getOrPut(self.memory.allocator(), .{ said.first, @as(u32, @backingInt(country)) << 1 | @backingInt(role) });
        if (!entry.found_existing) {
            const first = self.pool.names.items.len;
            try self.pool.addName("", try self.pool.stableText(said));
            entry.value_ptr.* = try self.addRegion(role, .{ .osm_id = 0, .names = try .init(first, 1), .parent = country, .attr = undefined });
        }
        return entry.value_ptr.*;
    }

    fn addRegion(self: *Settlements, role: Role, row: model.Admin) !model.AdminId {
        var added = row;
        added.attr = switch (role) {
            .city => .{ .division = .city, .level = 8, .is_point = true },
            .district => .{ .division = .district, .level = 10, .is_point = true },
        };
        try self.added.append(self.a, added);
        return @fromBackingInt(std.math.cast(u32, self.boundaries.len + self.added.items.len) orelse return error.GeocodeSectionTooLarge);
    }

    fn keyOf(self: *Settlements, text: model.Span) !u32 {
        // The pool has every text once.
        if (self.keys.get(text.first)) |key| return key;
        const owned = self.memory.allocator();
        const parsed = try self.scratch.analyze(self.a, try self.pool.stableText(text), .{}, self.deadline);
        var joined: std.ArrayList(u8) = .empty;
        for (parsed.tokens) |token| {
            const latin = parsed.latin(token);
            try joined.appendSlice(owned, if (latin.len != 0) latin else parsed.text(token));
            try joined.append(owned, ' ');
        }
        const entry = try self.words.getOrPut(owned, joined.items);
        if (!entry.found_existing) entry.value_ptr.* = std.math.cast(u32, self.words.count()) orelse return error.GeocodeSectionTooLarge;
        try self.keys.put(owned, text.first, entry.value_ptr.*);
        return entry.value_ptr.*;
    }

    fn goesBy(self: *Settlements, id: model.AdminId, key: u32) !bool {
        const row = self.region(id) orelse return false;
        const entry = [2]u32{ @backingInt(id), key };
        if (self.known.get(entry)) |answer| return answer;
        const answer = try self.isNamed(row.names, key);
        try self.known.put(self.memory.allocator(), entry, answer);
        return answer;
    }

    fn isNamed(self: *Settlements, names: model.Span, key: u32) !bool {
        for (0..names.len) |i| if (try self.keyOf(self.pool.names.items[names.first + i].text) == key) return true;
        return false;
    }

    /// Whether the region has the proper name among `names` too.
    fn sameName(self: *Settlements, id: model.AdminId, names: model.Span) !bool {
        for (0..names.len) |i| {
            const name = self.pool.names.items[names.first + i];
            if (name.language.len == 0 and try self.goesBy(id, try self.keyOf(name.text))) return true;
        }
        return false;
    }
};

test "places get their city from the points around them and from their own address" {
    const t = std.testing;
    var storage: std.heap.ArenaAllocator = .init(t.allocator);
    defer storage.deinit();
    var pool: tags.Pool = .{ .a = t.allocator, .owned = storage.allocator() };
    defer pool.deinit();
    const Make = struct {
        fn record(lng: f64, lat: f64, hierarchy: model.Hierarchy) model.Record {
            return .{ .osm_id = 1, .coordinate = PointLL.init(lng, lat).toFixed(), .hierarchy = hierarchy, .attr = .{ .source = .node, .importance = 0 } };
        }

        fn place(out: *tags.Pool, id: i64, kind: []const u8, name: []const u8, lng: f64, lat: f64) !model.Place {
            var own = record(lng, lat, .{ .country = @fromBackingInt(1) });
            own.osm_id = id;
            own.names = try .init(out.names.items.len, 1);
            try out.addName("", name);
            return .{ .record = own, .kind = try out.text(kind) };
        }
    };
    try pool.addName("", "Land");
    try pool.addName("", "Gemeinde");
    const boundaries = [_]model.Admin{
        .{ .osm_id = 100, .names = .{ .first = 0, .len = 1 }, .attr = .{ .division = .country, .level = 2 } },
        .{ .osm_id = 101, .names = .{ .first = 1, .len = 1 }, .parent = @fromBackingInt(1), .attr = .{ .division = .city, .level = 8 } },
    };
    var all: Settlements = .init(t.allocator, &pool, &boundaries, .none);
    defer all.deinit();
    try all.add(try Make.place(&pool, 11, "city", "Großstadt", 7, 47));
    try all.add(try Make.place(&pool, 12, "village", "Dorf", 7.1, 47));
    try all.add(try Make.place(&pool, 13, "suburb", "Vorstadt", 7.01, 47));
    try all.add(try Make.place(&pool, 14, "locality", "Nowhere", 7.02, 47));
    const country: model.Hierarchy = .{ .country = @fromBackingInt(1) };
    const inside: model.Hierarchy = .{ .country = @fromBackingInt(1), .city = @fromBackingInt(2) };
    const Case = struct { lng: f64, hierarchy: model.Hierarchy = country, said: []const u8 = "", city: i64, district: i64 };
    for ([_]Case{
        .{ .lng = 7.001, .city = 11, .district = 13 },
        .{ .lng = 7.099, .city = 12, .district = 0 },
        // Too far from everything.
        .{ .lng = 8.5, .city = 0, .district = 0 },
        // The address knows better than the distance.
        .{ .lng = 7.05, .said = "GROSSSTADT", .city = 11, .district = 0 },
        .{ .lng = 7.099, .said = "Großstadt", .city = 11, .district = 12 },
        // A boundary goes before both, and the other name is still found.
        .{ .lng = 7.099, .hierarchy = inside, .city = 101, .district = 12 },
        .{ .lng = 7.099, .hierarchy = inside, .said = "Gemeinde", .city = 101, .district = 12 },
        .{ .lng = 7.099, .hierarchy = inside, .said = "Großstadt", .city = 101, .district = 11 },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case});
        var record = Make.record(case.lng, 47.001, case.hierarchy);
        try all.settle(&record, try pool.text(case.said));
        try t.expectEqual(case.city, if (all.region(record.hierarchy.city)) |row| row.osm_id else 0);
        try t.expectEqual(case.district, if (all.region(record.hierarchy.district)) |row| row.osm_id else 0);
    }
    // A town that is not on the map is one region, however many houses say so.
    var first = Make.record(8.5, 47, country);
    var second = Make.record(8.51, 47, country);
    try all.settle(&first, try pool.text("Elsewhere"));
    try all.settle(&second, try pool.text("Elsewhere"));
    try t.expect(first.hierarchy.city != .unknown);
    try t.expectEqual(first.hierarchy.city, second.hierarchy.city);
}
