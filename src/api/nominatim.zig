//! The search API of Nominatim over our geocoder, so that its clients work
//! with this server. Written from its public documentation
//! (https://nominatim.org/release-docs/latest/api/Overview/).
//! docs/api/nominatim.md tells what it takes and where the documentation
//! leaves a choice.

const std = @import("std");
const http = @import("../server/http.zig");
const io = @import("../infra/io.zig");
const geo = @import("../geo/point.zig");
const geocode = @import("../geocode/root.zig");
const photon = @import("photon.zig");
const place = geocode.place;
const query = geocode.query;
const model = geocode.model;
const Writer = @import("json_writer.zig").Writer;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const prefix = "/nominatim";
pub const max_limit = 40;
pub const max_objects = 50;
const licence = "Data © OpenStreetMap contributors, ODbL 1.0. https://osm.org/copyright";
/// How far the nearest thing may be from a point.
const reverse_radius_m = 1000;

const Refused = photon.Refused;
const Format = enum { json, jsonv2, geojson };
const Object = geocode.objects.Object;

pub const Skipped = union(enum) { place_id: u64, object: Object };

pub const Params = struct {
    format: ?Format = null,
    q: []const u8 = "",
    amenity: []const u8 = "",
    street: []const u8 = "",
    city: []const u8 = "",
    county: []const u8 = "",
    state: []const u8 = "",
    country: []const u8 = "",
    postalcode: []const u8 = "",
    language: []const u8 = "",
    limit: usize = 10,
    addressdetails: ?bool = null,
    dedupe: bool = true,
    viewbox: ?query.Bounds = null,
    bounded: bool = false,
    lat: ?f64 = null,
    lon: ?f64 = null,
    zoom: u8 = 18,
    skipped: []const Skipped = &.{},
    objects: []const Object = &.{},
    rules: place.Rules = .{},

    const parts = .{ "amenity", "street", "city", "county", "state", "country", "postalcode" };

    fn text(self: *Params, key: []const u8) ?*[]const u8 {
        if (eql(u8, key, "q")) return &self.q;
        if (eql(u8, key, "accept-language")) return &self.language;
        inline for (parts) |name| if (eql(u8, key, name)) return &@field(self, name);
        return null;
    }

    fn isStructured(self: *const Params) bool {
        inline for (parts) |name| if (@field(self, name).len != 0) return true;
        return false;
    }
};

pub fn handle(places: *const geocode.Geocoder, ctx: *http.Ctx, req: *const http.Request, res: *http.Response) Allocator.Error!void {
    const refused = answer(places, ctx, req, res) catch |err| try photon.refusalFor(err) orelse return;
    res.body.clearRetainingCapacity();
    res.status = refused.status;
    var w: Writer = .init(res.gpa, &res.body);
    try w.beginObject();
    try w.beginObjectField("error");
    try w.field("code", refused.status);
    try w.field("message", refused.message);
    try w.endObject();
    try w.endObject();
}

fn answer(places: *const geocode.Geocoder, ctx: *http.Ctx, req: *const http.Request, res: *http.Response) !?Refused {
    const a = res.gpa;
    const Endpoint = enum { search, reverse, lookup, status };
    var name = std.mem.trim(u8, req.path[prefix.len..], "/");
    if (std.mem.endsWith(u8, name, ".php")) name = name[0 .. name.len - ".php".len];
    const endpoint = std.meta.stringToEnum(Endpoint, name) orelse return .{ .status = 404, .message = "There are /search, /reverse, /lookup and /status." };
    if (req.method != .GET) return .{ .status = 405, .message = "Only GET is supported." };
    if (endpoint == .status) return writeStatus(req, res);
    if (ctx.overdue) {
        try res.addHeader("Retry-After: 1");
        return .{ .status = 503, .message = "The server is busy." };
    }
    var params: Params = .{};
    const refused = try read(a, req, &params);
    ctx.record.mark(.parse);
    if (refused) |why| return why;
    switch (endpoint) {
        .search => {
            const wanted: Wanted = try wantedBy(a, &params);
            if (wanted == .refused) return wanted.refused;
            const found: []const Found = search(a, places, &params, wanted, ctx.deadline) catch |err| switch (err) {
                // No place has a postcode like that.
                error.InvalidGeocodePostcode => &.{},
                else => return err,
            };
            ctx.record.mark(.search);
            try writeAll(res, places.data(), found, params.format orelse .jsonv2, params.addressdetails orelse false);
        },
        .lookup => {
            if (params.objects.len == 0) return .{ .message = "Give OSM objects as 'osm_ids', like R146656,W104393803,N240109189." };
            if (places.data().object_order == null) return .{ .status = 501, .message = "The geocoding dataset is too old for this. Build it again." };
            const found = try lookup(a, places.data(), &params, ctx.deadline);
            ctx.record.mark(.search);
            try writeAll(res, places.data(), found, params.format orelse .jsonv2, params.addressdetails orelse true);
        },
        .reverse => {
            if (params.lat == null or params.lon == null) return .{ .message = "'lat' and 'lon' are needed." };
            const found = try around(a, places, &params, .init(params.lon.?, params.lat.?), ctx.deadline);
            ctx.record.mark(.search);
            const one = found orelse {
                try res.writeBody("{\"error\":\"Unable to geocode\"}");
                return null;
            };
            const format = params.format orelse .jsonv2;
            const with_address = params.addressdetails orelse true;
            if (format == .geojson) {
                try writeAll(res, places.data(), &.{one}, format, with_address);
            } else {
                var w: Writer = .init(res.gpa, &res.body);
                try writePlace(&w, places.data(), one, format, with_address);
            }
        },
        .status => unreachable,
    }
    return null;
}

fn writeStatus(req: *const http.Request, res: *http.Response) !?Refused {
    const format: []const u8 = for (req.query) |param| {
        if (eql(u8, param.key, "format")) break param.value;
    } else "text";
    if (eql(u8, format, "text")) {
        try res.writeBody("OK");
        return null;
    }
    if (!eql(u8, format, "json")) return .{ .message = "'format' has to be text or json." };
    var w: Writer = .init(res.gpa, &res.body);
    try w.beginObject();
    try w.field("status", @as(u8, 0));
    try w.field("message", "OK");
    try w.field("software_version", @as([]const u8, @import("build_options").version));
    try w.field("database_version", std.fmt.comptimePrint("{d}", .{model.version}));
    try w.endObject();
    return null;
}

const feature_types = std.StaticStringMap(std.EnumSet(place.Type)).initComptime(.{
    .{ "country", std.EnumSet(place.Type).initOne(.country) },
    .{ "state", std.EnumSet(place.Type).initOne(.state) },
    .{ "city", std.EnumSet(place.Type).initOne(.city) },
    .{ "settlement", std.EnumSet(place.Type).initMany(&.{ .state, .county, .city, .district, .locality }) },
});

/// What a request asks for. The texts belong to the request.
pub fn read(a: Allocator, req: *const http.Request, params: *Params) Allocator.Error!?Refused {
    const Key = enum { format, limit, addressdetails, dedupe, viewbox, bounded, countrycodes, layer, featureType, exclude_place_ids, lat, lon, zoom, osm_ids, json_callback };
    for (req.query) |param| {
        const value = std.mem.trim(u8, param.value, " \t\r\n");
        if (params.text(param.key)) |field| {
            field.* = value;
            continue;
        }
        // An empty one says nothing, as a form sends it.
        if (value.len == 0) continue;
        switch (std.meta.stringToEnum(Key, param.key) orelse continue) {
            .format => params.format = std.meta.stringToEnum(Format, value) orelse return .{ .message = "'format' has to be json, jsonv2 or geojson." },
            .limit => params.limit = std.math.clamp(std.fmt.parseInt(u32, value, 10) catch return .{ .message = "'limit' has to be a whole number." }, 1, max_limit),
            .addressdetails => params.addressdetails = !eql(u8, value, "0"),
            .dedupe => params.dedupe = !eql(u8, value, "0"),
            .bounded => params.bounded = !eql(u8, value, "0"),
            .viewbox => params.viewbox = box(value) orelse return .{ .message = "'viewbox' has to be two corners as lon1,lat1,lon2,lat2." },
            .countrycodes => params.rules.countries = try countries(a, value) orelse return .{ .message = "'countrycodes' has to be a list of codes with two letters, like de,gb." },
            .layer => params.rules.themes = layers(value) orelse return .{ .message = "'layer' has to be a list of address, poi, railway, natural and manmade." },
            .featureType => params.rules.types = feature_types.get(value) orelse return .{ .message = "'featureType' has to be country, state, city or settlement." },
            .exclude_place_ids => params.skipped = try skipped(a, value) orelse return .{ .message = "'exclude_place_ids' has to be a list of place IDs or OSM IDs like N107775." },
            .osm_ids => params.objects = objects(a, value) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidObject => return .{ .message = "An OSM ID has to be like N240109189, W104393803 or R146656." },
                error.TooManyObjects => return .{ .message = "'osm_ids' can have 50 objects at most." },
            },
            .lat => params.lat = photon.number(value, -90, 90) orelse return .{ .message = "'lat' has to be a number from -90 to 90." },
            .lon => params.lon = photon.number(value, -180, 180) orelse return .{ .message = "'lon' has to be a number from -180 to 180." },
            .zoom => params.zoom = @intFromFloat(photon.number(value, 0, 18) orelse return .{ .message = "'zoom' has to be a number from 0 to 18." }),
            .json_callback => return .{ .message = "'json_callback' is not supported. The answers allow requests from other sites." },
        }
    }
    if (!params.rules.types.eql(.full)) params.rules.themes = .initOne(.address);
    params.language = photon.preferred(if (params.language.len != 0) params.language else req.header("Accept-Language") orelse "");
    if (params.language.len > 63) return .{ .message = "'accept-language' has to be a list of languages." };
    return null;
}

fn box(text: []const u8) ?query.Bounds {
    var parts = std.mem.splitScalar(u8, text, ',');
    var values: [4]f64 = undefined;
    for (&values) |*value| value.* = photon.number(std.mem.trim(u8, parts.next() orelse return null, " "), -180, 180) orelse return null;
    const bounds: query.Bounds = .{
        .west = @min(values[0], values[2]),
        .east = @max(values[0], values[2]),
        .south = @min(values[1], values[3]),
        .north = @max(values[1], values[3]),
    };
    return if (parts.next() == null and bounds.valid()) bounds else null;
}

fn countries(a: Allocator, text: []const u8) !?[]const []const u8 {
    var codes: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.splitScalar(u8, text, ',');
    while (parts.next()) |part| {
        const code = std.mem.trim(u8, part, " ");
        if (code.len != 2 or !std.ascii.isAlphabetic(code[0]) or !std.ascii.isAlphabetic(code[1])) return null;
        try codes.append(a, code);
    }
    return codes.items;
}

fn layers(text: []const u8) ?std.EnumSet(place.Theme) {
    var themes: std.EnumSet(place.Theme) = .empty;
    var parts = std.mem.splitScalar(u8, text, ',');
    while (parts.next()) |part| themes.insert(std.meta.stringToEnum(place.Theme, std.mem.trim(u8, part, " ")) orelse return null);
    return themes;
}

fn objectOf(text: []const u8) ?Object {
    if (text.len < 2) return null;
    const source: model.Source = switch (text[0]) {
        'N', 'n' => .node,
        'W', 'w' => .way,
        'R', 'r' => .relation,
        else => return null,
    };
    for (text[1..]) |digit| if (!std.ascii.isDigit(digit)) return null;
    return .{ .source = source, .id = std.fmt.parseInt(i64, text[1..], 10) catch return null };
}

fn objects(a: Allocator, text: []const u8) ![]const Object {
    var list: std.ArrayList(Object) = .empty;
    var parts = std.mem.splitScalar(u8, text, ',');
    while (parts.next()) |part| {
        if (list.items.len == max_objects) return error.TooManyObjects;
        try list.append(a, objectOf(std.mem.trim(u8, part, " ")) orelse return error.InvalidObject);
    }
    return list.items;
}

fn skipped(a: Allocator, text: []const u8) !?[]const Skipped {
    var list: std.ArrayList(Skipped) = .empty;
    var parts = std.mem.splitScalar(u8, text, ',');
    while (parts.next()) |part| {
        const one = std.mem.trim(u8, part, " ");
        try list.append(a, if (objectOf(one)) |object| .{ .object = object } else .{ .place_id = std.fmt.parseInt(u64, one, 10) catch return null });
    }
    return list.items;
}

pub const Wanted = union(enum) { refused: Refused, text: query.Text, all };

/// What to look for. The parts of an address that only narrow it down become
/// rules.
pub fn wantedBy(a: Allocator, params: *Params) Allocator.Error!Wanted {
    if (params.q.len != 0) {
        if (params.isStructured()) return .{ .refused = .{ .message = "'q' cannot be combined with the parts of an address." } };
        if (params.q.len < 3 or params.q[0] != '[' or params.q[params.q.len - 1] != ']') return .{ .text = .{ .free = params.q } };
        if (params.viewbox == null or !params.bounded) return .{ .refused = .{ .message = "Everything of a kind can only be listed with 'viewbox' and 'bounded=1'." } };
        const kind = std.mem.trim(u8, params.q[1 .. params.q.len - 1], " ");
        params.rules.wanted = try a.dupe([]const place.Tag, &.{try a.dupe(place.Tag, &.{.{ .value = kind }})});
        return .all;
    }
    if (!params.isStructured()) return .{ .refused = .{ .message = "Give the text to search for as 'q', or the parts of an address." } };

    var fields: query.Structured = .{ .name = params.amenity, .city = params.city, .postcode = params.postalcode };
    fields.house_number, fields.street = splitStreet(params.street);
    var within: std.ArrayList(place.Within) = .empty;
    var named = params.amenity.len != 0 or params.street.len != 0 or params.postalcode.len != 0;
    if (params.amenity.len == 0) params.rules.themes.setIntersection(.initOne(.address));
    const regions = [_]struct { []const u8, @FieldType(place.Within, "division"), place.Type }{
        .{ params.city, .city, .city }, .{ params.county, .county, .county }, .{ params.state, .state, .state }, .{ params.country, .country, .country },
    };
    for (regions) |level| {
        const name, const division, const kind = level;
        if (name.len == 0) continue;
        if (!named) {
            // The smallest region is what the request looks for.
            named = true;
            fields.name = name;
            fields.city = "";
            var types: std.EnumSet(place.Type) = .initOne(kind);
            // Many a village is part of a city by its boundary.
            if (kind == .city) types.insert(.district);
            params.rules.types.setIntersection(types);
        } else switch (division) {
            .city => {},
            .country => fields.country = name,
            else => try within.append(a, .{ .division = division, .name = name }),
        }
    }
    params.rules.within = within.items;
    return .{ .text = .{ .structured = fields } };
}

/// The number and the name of "12 Main Street" or "Hauptstraße 12".
fn splitStreet(text: []const u8) struct { []const u8, []const u8 } {
    const first = std.mem.indexOfScalar(u8, text, ' ') orelse return .{ "", text };
    if (isNumber(text[0..first])) return .{ std.mem.trimEnd(u8, text[0..first], ","), std.mem.trim(u8, text[first..], " ") };
    const last = std.mem.lastIndexOfScalar(u8, text, ' ').?;
    if (isNumber(text[last + 1 ..])) return .{ text[last + 1 ..], std.mem.trim(u8, text[0..last], " ") };
    return .{ "", text };
}

/// Like 12, 12a, 12-14 or 12/3, but not like 5th.
fn isNumber(raw: []const u8) bool {
    const text = std.mem.trimEnd(u8, raw, ",");
    if (text.len == 0 or !std.ascii.isDigit(text[0])) return false;
    var letters: usize = 0;
    for (text) |byte| {
        if (std.ascii.isDigit(byte) or byte == '-' or byte == '/') {
            letters = 0;
        } else {
            letters += 1;
            if (letters > 1 or !std.ascii.isAlphabetic(byte)) return false;
        }
    }
    return true;
}

const Found = struct { details: place.Details, label: []const u8 };

fn search(a: Allocator, places: *const geocode.Geocoder, params: *const Params, wanted: Wanted, deadline: io.Deadline) ![]const Found {
    const data = places.data();
    const engine = &places.typing.search;
    var filters: query.Filters = .{ .language = params.language, .rules = if (params.rules.isEmpty()) null else &params.rules };
    filters.layers = place.layersOf(params.rules.types);
    if (!params.rules.themes.contains(.address)) filters.layers.setIntersection(.initOne(.poi));
    if (params.rules.themes.eql(.initOne(.address))) filters.layers.remove(.poi);
    if (params.viewbox) |view| {
        if (params.bounded) {
            filters.bounds = view;
        } else {
            const corner: geo.PointLL = .init(view.west, view.south);
            const middle: geo.PointLL = .init((view.west + view.east) / 2, (view.south + view.north) / 2);
            filters.near = middle;
            filters.pull.scale_m = @max(1, corner.distance(middle));
        }
    }
    const fetched = @min(params.limit * 3 + params.skipped.len, query.max_results);
    const results = switch (wanted) {
        .text => |text| try engine.search(a, .{ .text = text, .filters = filters, .limit = fetched }, deadline),
        .all => try engine.list(a, filters, fetched, deadline),
        .refused => unreachable,
    };
    const skip = try a.dupe(Skipped, params.skipped);
    // Every way of a street stands for the whole street.
    if (data.object_order != null) for (skip) |*one| if (one.* == .object) {
        if (try geocode.objects.find(data, one.object)) |document| one.* = .{ .place_id = placeId(data, .{ .record = document }) };
    };
    var out: std.ArrayList(Found) = .empty;
    const seen = try a.alloc(place.Details, results.len);
    var count: usize = 0;
    for (results) |result| {
        if (count == params.limit) break;
        var one: place.Details = try .found(data, result, params.language, deadline);
        if (isSkipped(skip, data, one) or params.dedupe and !photon.isNew(seen[0..count], one)) continue;
        seen[count] = one;
        count += 1;
        try one.widen(data, deadline);
        try out.append(a, .{ .details = one, .label = result.formatted_address });
    }
    return out.items;
}

fn isSkipped(skip: []const Skipped, data: geocode.bundle.Data, one: place.Details) bool {
    for (skip) |other| switch (other) {
        .place_id => |id| if (placeId(data, one.origin) == id) return true,
        .object => |object| if (object.source == one.source and object.id == one.osm_id) return true,
    };
    return false;
}

fn lookup(a: Allocator, data: geocode.bundle.Data, params: *const Params, deadline: io.Deadline) ![]const Found {
    var out: std.ArrayList(Found) = .empty;
    for (params.objects) |object| {
        if (deadline.expired()) return error.DeadlineExceeded;
        const one = if (try geocode.objects.find(data, object)) |document|
            try record(a, data, document, params.language, deadline)
        else if (object.source == .relation)
            try region(a, data, geocode.objects.findRegion(data, object.id) orelse continue, params.language, deadline) orelse continue
        else
            continue;
        try out.append(a, one);
    }
    return out.items;
}

fn record(a: Allocator, data: geocode.bundle.Data, document: geocode.index.Document, language: []const u8, deadline: io.Deadline) !Found {
    var details: place.Details = try .ofRecord(data, document, language, deadline);
    try details.widen(data, deadline);
    return .{ .details = details, .label = (try query.describe(a, data, document, language, deadline)).formatted_address };
}

fn region(a: Allocator, data: geocode.bundle.Data, id: model.AdminId, language: []const u8, deadline: io.Deadline) !?Found {
    const details = try place.Details.ofRegion(data, id, language, deadline) orelse return null;
    if (details.type == .country) return .{ .details = details, .label = details.name };
    var names: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ details.name, details.city, details.county, details.state, details.country }) |name| {
        if (name.len != 0 and (names.items.len == 0 or !eql(u8, names.items[names.items.len - 1], name))) try names.append(a, name);
    }
    return .{ .details = details, .label = try std.mem.join(a, ", ", names.items) };
}

const major_streets = [_]place.Tag{
    .{ .value = "motorway" },     .{ .value = "trunk" },         .{ .value = "primary" },    .{ .value = "secondary" },
    .{ .value = "tertiary" },     .{ .value = "motorway_link" }, .{ .value = "trunk_link" }, .{ .value = "primary_link" },
    .{ .value = "unclassified" },
};

fn around(a: Allocator, places: *const geocode.Geocoder, params: *const Params, point: geo.PointLL, deadline: io.Deadline) !?Found {
    const data = places.data();
    var rules: place.Rules = .{ .themes = if (params.rules.themes.eql(.full)) .initMany(&.{ .address, .poi }) else params.rules.themes };
    var layer: geocode.reverse.Layer = .nearest;
    const with_address = rules.themes.contains(.address);
    // Places of interest have no part in how detailed an address is.
    const zoom = if (with_address) params.zoom else 18;
    switch (zoom) {
        18 => {
            rules.types = .initMany(&.{ .house, .street });
            if (rules.themes.contains(.natural)) rules.types.insert(.other);
        },
        16, 17 => {
            layer = .street;
            if (zoom == 16) rules.wanted = &.{&major_streets};
        },
        14, 15 => {
            layer = .place;
            rules.types = .initMany(&.{ .locality, .district });
            if (zoom == 15) rules.types.insert(.city);
        },
        else => {},
    }
    if (zoom >= 14) {
        const near = try places.nearby.lookup(a, .{ .point = point, .radius_m = reverse_radius_m, .layer = layer, .language = params.language, .rules = &rules }, deadline);
        if (near.results.len != 0) {
            const result = near.results[0];
            var details: place.Details = try .near(data, result, params.language, deadline);
            try details.widen(data, deadline);
            return .{ .details = details, .label = result.address };
        }
    }
    if (!with_address) return null;
    const at_point = try places.nearby.regionsAt(a, point, deadline);
    const wanted: model.Division = switch (zoom) {
        0...4 => .country,
        5...7 => .state,
        8, 9 => .county,
        10, 11 => .city,
        else => .district,
    };
    inline for (.{ .district, .city, .county, .state, .country }) |division| {
        if (@backingInt(@as(model.Division, division)) <= @backingInt(wanted)) {
            const id = @field(at_point, @tagName(division));
            if (id != .unknown) if (try region(a, data, id, params.language, deadline)) |found| return found;
        }
    }
    return null;
}

/// A number for every result, which stays the same until the dataset is
/// built again.
fn placeId(data: geocode.bundle.Data, origin: place.Origin) u64 {
    const counts = [_]u64{ data.places.len, data.streets.len, data.addresses.len, data.pois.len, data.admins.len };
    var before: u64 = 0;
    const kind: usize, const row: u64 = switch (origin) {
        .record => |document| .{ @backingInt(document.kind), document.row },
        // The IDs of regions begin with 1.
        .region => |id| .{ 4, @backingInt(id) - 1 },
        .range => |range| .{ 5, range },
    };
    for (counts[0..kind]) |count| before += count;
    return before + row + 1;
}

/// How large a place is, from 4 for a country to 30 for a house.
fn rankOf(details: place.Details) u8 {
    const kinds = std.StaticStringMap(u8).initComptime(.{
        .{ "city", 16 },              .{ "municipality", 16 }, .{ "town", 18 },    .{ "borough", 18 }, .{ "village", 19 },
        .{ "suburb", 19 },            .{ "hamlet", 20 },       .{ "quarter", 20 }, .{ "farm", 20 },    .{ "neighbourhood", 20 },
        .{ "isolated_dwelling", 22 }, .{ "city_block", 22 },
    });
    return switch (details.type) {
        .country => 4,
        .state => 8,
        .county => 12,
        .city, .district, .locality => kinds.get(details.tag.value) orelse switch (details.type) {
            .city => 16,
            .district => 18,
            else => 25,
        },
        .street => 26,
        .house, .other => 30,
    };
}

/// A point stands for an area of the size that places of its kind have.
fn extentOf(details: place.Details) query.Bounds {
    if (details.bounds) |bounds| return bounds;
    const reach: f64 = switch (rankOf(details)) {
        0...12 => 1,
        13...16 => 0.16,
        17, 18 => 0.04,
        19 => 0.02,
        20 => 0.01,
        21...25 => 0.005,
        else => 0.0001,
    };
    const at = details.coordinate;
    return .{ .west = @max(-180, at.lng - reach), .east = @min(180, at.lng + reach), .south = @max(-90, at.lat - reach), .north = @min(90, at.lat + reach) };
}

/// The name of the part of an address that a place itself is.
fn partOf(details: place.Details) []const u8 {
    if (details.type == .street) return "road";
    if (details.origin == .region) return if (details.type == .district) "suburb" else @tagName(details.type);
    return if (eql(u8, details.tag.key, "place") and details.type != .house) details.tag.value else details.tag.key;
}

fn importanceOf(data: geocode.bundle.Data, details: place.Details) f64 {
    return switch (details.origin) {
        .record => |document| @as(f64, @floatFromInt(geocode.query.importanceOf(data, document))) / std.math.maxInt(u16),
        else => 0.75 - @as(f64, @floatFromInt(rankOf(details))) / 40,
    };
}

fn writeAll(res: *http.Response, data: geocode.bundle.Data, found: []const Found, format: Format, with_address: bool) Allocator.Error!void {
    var w: Writer = .init(res.gpa, &res.body);
    if (format == .geojson) {
        try w.beginObject();
        try w.field("type", "FeatureCollection");
        try w.field("licence", @as([]const u8, licence));
        try w.key("features");
    }
    try w.beginArray();
    for (found) |one| {
        if (format == .geojson) try writeFeature(&w, data, one, with_address) else try writePlace(&w, data, one, format, with_address);
    }
    try w.endArray();
    if (format == .geojson) try w.endObject();
}

fn writePlace(w: *Writer, data: geocode.bundle.Data, one: Found, format: Format, with_address: bool) Allocator.Error!void {
    try w.beginObject();
    try w.field("place_id", placeId(data, one.details.origin));
    try w.field("licence", @as([]const u8, licence));
    try writeObject(w, one.details);
    try w.key("lat");
    try degrees(w, one.details.coordinate.lat);
    try w.key("lon");
    try degrees(w, one.details.coordinate.lng);
    try writeKind(w, data, one, format);
    if (with_address) try writeAddress(w, one.details);
    const bounds = extentOf(one.details);
    try w.beginArrayField("boundingbox");
    for ([_]f64{ bounds.south, bounds.north, bounds.west, bounds.east }) |value| try degrees(w, value);
    try w.endArray();
    try w.endObject();
}

fn writeFeature(w: *Writer, data: geocode.bundle.Data, one: Found, with_address: bool) Allocator.Error!void {
    w.setPrecision(7);
    try w.beginObject();
    try w.field("type", "Feature");
    try w.beginObjectField("properties");
    try w.field("place_id", placeId(data, one.details.origin));
    try writeObject(w, one.details);
    try writeKind(w, data, one, .geojson);
    if (with_address) try writeAddress(w, one.details);
    try w.endObject();
    const bounds = extentOf(one.details);
    try w.beginArrayField("bbox");
    for ([_]f64{ bounds.west, bounds.south, bounds.east, bounds.north }) |value| try w.float(value);
    try w.endArray();
    try w.beginObjectField("geometry");
    try w.field("type", "Point");
    try w.beginArrayField("coordinates");
    try w.float(one.details.coordinate.lng);
    try w.float(one.details.coordinate.lat);
    try w.endArray();
    try w.endObject();
    try w.endObject();
}

fn writeObject(w: *Writer, details: place.Details) Allocator.Error!void {
    try w.field("osm_type", @as([]const u8, switch (details.source) {
        .node => "node",
        .way => "way",
        .relation => "relation",
        _ => "",
    }));
    try w.field("osm_id", details.osm_id);
}

fn writeKind(w: *Writer, data: geocode.bundle.Data, one: Found, format: Format) Allocator.Error!void {
    const details = one.details;
    try w.key(if (format == .json) "class" else "category");
    try w.string(details.tag.key);
    try w.field("type", details.tag.value);
    if (format != .json) try w.field("place_rank", rankOf(details));
    try w.field("importance", importanceOf(data, details));
    if (format != .json) {
        try w.field("addresstype", partOf(details));
        try w.field("name", details.name);
    }
    try w.field("display_name", one.label);
}

fn writeAddress(w: *Writer, details: place.Details) Allocator.Error!void {
    try w.beginObjectField("address");
    if (details.name.len != 0 and details.type != .country) {
        const address = details.origin == .record and details.origin.record.kind == .address;
        try w.key(if (address) "house_name" else partOf(details));
        try w.string(details.name);
    }
    const parts = .{
        .{ "house_number", "number" }, .{ "road", "street" }, .{ "neighbourhood", "locality" }, .{ "suburb", "district" }, .{ "city", "city" },
        .{ "county", "county" },       .{ "state", "state" }, .{ "postcode", "postcode" },      .{ "country", "country" },
    };
    inline for (parts) |part| if (@field(details, part[1]).len != 0) try w.field(part[0], @field(details, part[1]));
    if (details.country_code.len != 0) {
        var code: [2]u8 = undefined;
        try w.field("country_code", @as([]const u8, std.ascii.lowerString(&code, details.country_code)));
    }
    try w.endObject();
}

/// Coordinates are texts in these formats.
fn degrees(w: *Writer, value: f64) Allocator.Error!void {
    var buffer: [32]u8 = undefined;
    try w.string(std.fmt.bufPrint(&buffer, "{d:.7}", .{value}) catch unreachable);
}

const testing = std.testing;

test "a street comes with its number before or after it" {
    const Case = struct { []const u8, []const u8, []const u8 };
    for ([_]Case{
        .{ "135 pilkington avenue", "135", "pilkington avenue" },
        .{ "Hauptstraße 12a", "12a", "Hauptstraße" },
        .{ "5th Avenue", "", "5th Avenue" },
        .{ "Straße des 17. Juni 135", "135", "Straße des 17. Juni" },
        .{ "Broadway", "", "Broadway" },
        .{ "12-14 High Street", "12-14", "High Street" },
        .{ "350 5th Avenue", "350", "5th Avenue" },
    }) |case| {
        const number, const name = splitStreet(case[0]);
        try testing.expectEqualStrings(case[1], number);
        try testing.expectEqualStrings(case[2], name);
    }
}

test "lists of the parameters" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    try testing.expectEqual(Object{ .source = .relation, .id = 146656 }, (try objects(a, "R146656, W104393803,N240109189"))[0]);
    for ([_][]const u8{ "", "146656", "X1", "N", "N-1", "N1,", "N99999999999999999999" }) |wrong| try testing.expectError(error.InvalidObject, objects(a, wrong));
    var many: std.ArrayList(u8) = .empty;
    for (0..max_objects) |_| try many.appendSlice(a, "N1,");
    try testing.expectError(error.TooManyObjects, objects(a, try std.mem.concat(a, u8, &.{ many.items, "N1" })));
    try testing.expectEqual(max_objects, (try objects(a, many.items[0 .. many.items.len - 1])).len);
    const skip = (try skipped(a, "125279639,N107775")).?;
    try testing.expectEqual(125279639, skip[0].place_id);
    try testing.expectEqual(107775, skip[1].object.id);
    try testing.expectEqual(null, try skipped(a, "abc"));
    // Any two corners.
    try testing.expectEqual(query.Bounds{ .west = -1, .south = 51, .east = 2, .north = 52 }, box("2,51,-1,52").?);
    try testing.expectEqual(null, box("2,51,-1"));
    try testing.expect(layers("address,poi").?.eql(.initMany(&.{ .address, .poi })));
    try testing.expectEqual(null, layers("address,"));
    try testing.expectEqual(2, (try countries(a, "gb,de")).?.len);
    try testing.expectEqual(null, try countries(a, "gbr"));
}
