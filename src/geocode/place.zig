//! What a record is in the terms of other geocoders: its kind, its OSM tag
//! and the parts of its address, with the filters on them.
const std = @import("std");
const io = @import("../infra/io.zig");
const geo = @import("../geo/point.zig");
const bundle = @import("bundle.zig");
const format = @import("index_model.zig");
const model = @import("model.zig");
const rank = @import("query_rank.zig");
const retrieve = @import("query_retrieve.zig");
const reverse = @import("reverse.zig");
const eql = std.mem.eql;

/// From a single place up to a whole country.
pub const Type = enum { house, street, locality, district, city, county, state, country, other };

const place_types = std.StaticStringMap(Type).initComptime(.{
    .{ "country", .country },     .{ "state", .state },                .{ "region", .state },           .{ "province", .state },
    .{ "county", .county },       .{ "district", .county },            .{ "city", .city },              .{ "town", .city },
    .{ "village", .city },        .{ "municipality", .city },          .{ "borough", .district },       .{ "suburb", .district },
    .{ "hamlet", .district },     .{ "quarter", .locality },           .{ "neighbourhood", .locality }, .{ "locality", .locality },
    .{ "city_block", .locality }, .{ "isolated_dwelling", .locality }, .{ "farm", .locality },          .{ "allotments", .locality },
    .{ "house", .house },
});

pub const Tag = struct {
    /// Empty for any.
    key: []const u8 = "",
    value: []const u8 = "",

    fn covers(self: Tag, own: Tag) bool {
        return (self.key.len == 0 or eql(u8, self.key, own.key)) and (self.value.len == 0 or eql(u8, self.value, own.value));
    }
};

const address_tag: Tag = .{ .key = "place", .value = "house" };
const admin_tag: Tag = .{ .key = "boundary", .value = "administrative" };

pub fn tagOf(data: bundle.Data, document: format.Document) !Tag {
    return switch (document.kind) {
        .place => .{ .key = "place", .value = try data.places[document.row].kind.get(data.text) },
        .street => .{ .key = "highway", .value = try data.streets[document.row].kind.get(data.text) },
        .poi => .{ .key = try data.pois[document.row].category.get(data.text), .value = try data.pois[document.row].kind.get(data.text) },
        .address => address_tag,
    };
}

pub fn typeOf(kind: format.Kind, tag: Tag) Type {
    return switch (kind) {
        .place => place_types.get(tag.value) orelse .other,
        .street => .street,
        .poi => if (eql(u8, tag.key, "natural")) .other else .house,
        .address => .house,
    };
}

/// What a record is about, by its main tag.
pub const Theme = enum { address, poi, railway, natural, manmade };

const themes_by_key = std.StaticStringMap(Theme).initComptime(.{
    .{ "railway", .railway }, .{ "natural", .natural }, .{ "man_made", .manmade },
});

fn themeOf(kind: format.Kind, tag: Tag) Theme {
    return if (kind == .poi) themes_by_key.get(tag.key) orelse .poi else .address;
}

fn divisionType(division: model.Division) Type {
    return switch (division) {
        .country => .country,
        .state => .state,
        .county => .county,
        .city => .city,
        .district => .district,
        _ => .other,
    };
}

pub const Within = struct { division: model.Division, name: []const u8 };

/// Which records may answer a request.
pub const Rules = struct {
    types: std.EnumSet(Type) = .full,
    themes: std.EnumSet(Theme) = .full,
    /// Upper-case ISO codes. Empty for all countries.
    countries: []const []const u8 = &.{},
    within: []const Within = &.{},
    /// One tag of every group has to apply.
    wanted: []const []const Tag = &.{},
    /// A group that applies as a whole rules a record out.
    unwanted: []const []const Tag = &.{},

    pub fn isEmpty(self: *const Rules) bool {
        return self.types.eql(.full) and self.themes.eql(.full) and self.countries.len == 0 and self.within.len == 0 and self.wanted.len == 0 and self.unwanted.len == 0;
    }

    pub fn allow(self: *const Rules, data: bundle.Data, document: format.Document) !bool {
        const tag = try tagOf(data, document);
        if (!self.themes.contains(themeOf(document.kind, tag))) return false;
        return self.allowTagged(data, tag, typeOf(document.kind, tag), retrieve.record(data, document).hierarchy);
    }

    pub fn allowAddress(self: *const Rules, data: bundle.Data, hierarchy: model.Hierarchy) !bool {
        return self.themes.contains(.address) and try self.allowTagged(data, address_tag, .house, hierarchy);
    }

    pub fn allowRegion(self: *const Rules, data: bundle.Data, division: model.Division, hierarchy: model.Hierarchy) !bool {
        return self.themes.contains(.address) and try self.allowTagged(data, admin_tag, divisionType(division), hierarchy);
    }

    fn allowTagged(self: *const Rules, data: bundle.Data, own: Tag, kind: Type, hierarchy: model.Hierarchy) !bool {
        if (!self.types.contains(kind)) return false;
        for (self.wanted) |group| {
            for (group) |tag| {
                if (tag.covers(own)) break;
            } else return false;
        }
        for (self.unwanted) |group| {
            for (group) |tag| {
                if (!tag.covers(own)) break;
            } else return false;
        }
        if (self.countries.len != 0) {
            const iso = try data.countryIso(hierarchy.country);
            for (self.countries) |country| {
                if (std.ascii.eqlIgnoreCase(country, iso)) break;
            } else return false;
        }
        for (self.within) |region| if (!try isIn(data, hierarchy, region)) return false;
        return true;
    }
};

fn isIn(data: bundle.Data, hierarchy: model.Hierarchy, region: Within) !bool {
    const id = switch (region.division) {
        inline .country, .state, .county, .city, .district => |division| @field(hierarchy, @tagName(division)),
        _ => return false,
    };
    const admin = try data.admin(id) orelse return false;
    for (try admin.names.get(data.names)) |label| {
        if (std.ascii.eqlIgnoreCase(try label.text.get(data.text), region.name)) return true;
    }
    return false;
}

/// The record kinds that can be of one of these types.
pub fn layersOf(types: std.EnumSet(Type)) std.EnumSet(format.Kind) {
    var layers: std.EnumSet(format.Kind) = .empty;
    if (types.contains(.house)) {
        layers.insert(.address);
        layers.insert(.poi);
    }
    if (types.contains(.other)) layers.insert(.poi);
    if (types.contains(.street)) layers.insert(.street);
    var places = types;
    places.remove(.street);
    if (places.count() != 0) layers.insert(.place);
    return layers;
}

/// The record, the region or the range of houses that a place comes from.
pub const Origin = union(enum) { record: format.Document, region: model.AdminId, range: u32 };

/// A result with every part of its address. Texts are empty if unknown.
pub const Details = struct {
    origin: Origin,
    type: Type,
    tag: Tag,
    osm_id: i64,
    source: model.Source,
    name: []const u8 = "",
    street: []const u8 = "",
    number: []const u8 = "",
    postcode: []const u8 = "",
    locality: []const u8 = "",
    district: []const u8 = "",
    city: []const u8 = "",
    county: []const u8 = "",
    state: []const u8 = "",
    country: []const u8 = "",
    country_code: []const u8 = "",
    coordinate: geo.PointLL,
    /// Null for a point.
    bounds: ?rank.Bounds = null,

    pub fn found(data: bundle.Data, result: rank.Result, language: []const u8, deadline: io.Deadline) !Details {
        var self = try ofRecord(data, result.document, language, deadline);
        self.coordinate = result.coordinate;
        const box = result.bounds;
        if (box.west != box.east or box.south != box.north) self.bounds = box;
        return self;
    }

    pub fn near(data: bundle.Data, result: reverse.Result, language: []const u8, deadline: io.Deadline) !Details {
        if (result.document) |document| {
            var self = try ofRecord(data, document, language, deadline);
            self.coordinate = result.coordinate;
            return self;
        }
        const region = result.division != null;
        var self: Details = .{
            .origin = if (region) .{ .region = result.region } else .{ .range = result.range },
            .type = if (result.division) |division| divisionType(division) else .house,
            .tag = if (region) admin_tag else address_tag,
            .osm_id = result.osm_id,
            .source = result.source,
            .name = result.name,
            .street = result.street,
            .number = result.number,
            .postcode = if (region) "" else result.hierarchy.postcode,
            .country_code = result.hierarchy.country_code,
            .coordinate = result.coordinate,
        };
        inline for (levels) |level| {
            if (@field(result.hierarchy, @tagName(level))) |one| @field(self, @tagName(level)) = one.name;
        }
        self.dropOwnLevel();
        return self;
    }

    /// A region by itself, with the middle of its extent. Null if its outline
    /// is not in the dataset.
    pub fn ofRegion(data: bundle.Data, id: model.AdminId, language: []const u8, deadline: io.Deadline) !?Details {
        const row = try data.admin(id) orelse return null;
        const box = try boundsOf(data, id, deadline) orelse return null;
        var self: Details = .{
            .origin = .{ .region = id },
            .type = divisionType(row.attr.division),
            .tag = admin_tag,
            .osm_id = row.osm_id,
            .source = .relation,
            .name = try rank.adminName(data, id, language, deadline),
            .coordinate = .init((box.west + box.east) / 2, (box.south + box.north) / 2),
            .bounds = box,
        };
        // A parent is of a larger division, so this ends.
        var above = id;
        while (try data.admin(above)) |region| : (above = region.parent) {
            inline for (levels) |level| {
                if (region.attr.division == level) @field(self, @tagName(level)) = try rank.adminName(data, above, language, deadline);
            }
            if (region.attr.division == .country) self.country_code = try data.countryIso(above);
        }
        self.dropOwnLevel();
        return self;
    }

    /// Gives a town that OSM has as a point the extent of its boundary: that
    /// of the region of the same name around it.
    pub fn widen(self: *Details, data: bundle.Data, deadline: io.Deadline) !void {
        if (self.bounds != null) return;
        const document = switch (self.origin) {
            .record => |document| document,
            else => return,
        };
        if (document.kind != .place) return;
        const record = retrieve.record(data, document);
        inline for (levels) |level| if (self.type == divisionType(level)) {
            const id = @field(record.hierarchy, @tagName(level));
            const own = try rank.nameOf(data, record.names, "", deadline);
            if (!eql(u8, own, try rank.adminName(data, id, "", deadline))) return;
            const box = try boundsOf(data, id, deadline) orelse return;
            if (box.contains(self.coordinate)) self.bounds = box;
        };
    }

    pub fn ofRecord(data: bundle.Data, document: format.Document, language: []const u8, deadline: io.Deadline) !Details {
        const record = retrieve.record(data, document);
        const tag = try tagOf(data, document);
        var self: Details = .{
            .origin = .{ .record = document },
            .type = typeOf(document.kind, tag),
            .tag = tag,
            .osm_id = record.osm_id,
            .source = record.attr.source,
            .name = try rank.nameOf(data, record.names, language, deadline),
            .postcode = try record.hierarchy.postcode.get(data.text),
            .country_code = try data.countryIso(record.hierarchy.country),
            .coordinate = record.coordinate.toPoint(),
        };
        inline for (levels) |level|
            @field(self, @tagName(level)) = try rank.adminName(data, @field(record.hierarchy, @tagName(level)), language, deadline);
        if (document.kind == .address) {
            const row = data.addresses[document.row];
            if (self.name.len == 0) self.name = try row.house_name.get(data.text);
            self.number = try row.number.get(data.text);
            self.street = try row.street.get(data.text);
            const place = try row.place.get(data.text);
            if (self.city.len == 0) self.city = place else if (!eql(u8, place, self.city)) self.locality = place;
        }
        self.dropOwnLevel();
        return self;
    }

    const levels = [_]model.Division{ .district, .city, .county, .state, .country };

    /// A city is not in itself, nor in one of its districts.
    fn dropOwnLevel(self: *Details) void {
        switch (self.type) {
            .house, .street, .locality, .other => return,
            else => {},
        }
        inline for (levels) |level| {
            // A country has its name in both.
            if (level != .country and @backingInt(divisionType(level)) <= @backingInt(self.type)) @field(self, @tagName(level)) = "";
        }
    }

    /// Whether both are the same thing for a reader, like a street that OSM
    /// has in pieces.
    pub fn same(self: Details, other: Details) bool {
        inline for (.{ "name", "street", "number", "postcode", "district", "city", "country_code" }) |field| {
            if (!eql(u8, @field(self, field), @field(other, field))) return false;
        }
        return eql(u8, self.tag.value, other.tag.value);
    }
};

/// The extent of the outlines of a region.
fn boundsOf(data: bundle.Data, id: model.AdminId, deadline: io.Deadline) !?rank.Bounds {
    const geometry = data.admin_geometry orelse return null;
    if (id == .unknown) return null;
    var box: ?rank.Bounds = null;
    for (geometry.admin_polygons, 0..) |polygon, i| {
        if (i % 1024 == 0 and deadline.expired()) return error.DeadlineExceeded;
        if (polygon.admin != id) continue;
        for (try polygon.outer.get(geometry.admin_coordinates), 0..) |coordinate, j| {
            if (j % 1024 == 0 and deadline.expired()) return error.DeadlineExceeded;
            const point = coordinate.toPoint();
            const so_far = box orelse rank.Bounds{ .west = point.lng, .east = point.lng, .south = point.lat, .north = point.lat };
            box = .{
                .west = @min(so_far.west, point.lng),
                .east = @max(so_far.east, point.lng),
                .south = @min(so_far.south, point.lat),
                .north = @max(so_far.north, point.lat),
            };
        }
    }
    return box;
}

test "tags and types filter records" {
    const t = std.testing;
    const museum: Tag = .{ .key = "tourism", .value = "museum" };
    const rules: Rules = .{ .types = .initMany(&.{ .house, .city }), .wanted = &.{&.{ .{ .key = "tourism" }, .{ .value = "town" } }}, .unwanted = &.{&.{ .{ .key = "tourism" }, .{ .value = "hotel" } }} };
    try t.expect(try rules.allowTagged(.{}, museum, .house, .{}));
    try t.expect(try rules.allowTagged(.{}, .{ .key = "place", .value = "town" }, .city, .{}));
    try t.expect(!try rules.allowTagged(.{}, .{ .key = "tourism", .value = "hotel" }, .house, .{}));
    try t.expect(!try rules.allowTagged(.{}, .{ .key = "shop", .value = "bakery" }, .house, .{}));
    try t.expect(!try rules.allowTagged(.{}, museum, .other, .{}));
    try t.expectEqual(Type.district, typeOf(.place, .{ .key = "place", .value = "suburb" }));
    try t.expectEqual(Type.other, typeOf(.poi, .{ .key = "natural", .value = "peak" }));
    try t.expect(layersOf(.initOne(.street)).eql(.initOne(.street)));
    try t.expect(layersOf(.initOne(.city)).eql(.initOne(.place)));
    try t.expect(layersOf(.initOne(.house)).eql(.initMany(&.{ .place, .address, .poi })));
}
