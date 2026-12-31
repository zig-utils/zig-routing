//! The search API of Photon over our geocoder, so that its clients work with
//! this server. Written from its public documentation
//! (https://github.com/komoot/photon/blob/master/docs/api-v1.md).
//! docs/api/photon.md tells what it takes and where the documentation leaves
//! a choice.

const std = @import("std");
const http = @import("../server/http.zig");
const io = @import("../infra/io.zig");
const geo = @import("../geo/point.zig");
const geocode = @import("../geocode/root.zig");
const place = geocode.place;
const query = geocode.query;
const Writer = @import("json_writer.zig").Writer;
const Allocator = std.mem.Allocator;

pub const prefix = "/photon";
pub const max_limit = 50;
pub const max_radius_km = 5000;

/// A request that cannot be answered, with a sentence for who sent it.
pub const Refused = struct { status: u16 = 400, message: []const u8 };

pub const Params = struct {
    q: []const u8 = "",
    lang: []const u8 = "",
    limit: ?usize = null,
    lat: ?f64 = null,
    lon: ?f64 = null,
    zoom: f64 = 12,
    location_bias_scale: f64 = 0.4,
    radius: f64 = 1,
    bbox: ?query.Bounds = null,
    dedupe: bool = true,
    // The parts of an address, for /structured.
    state: []const u8 = "",
    county: []const u8 = "",
    city: []const u8 = "",
    district: []const u8 = "",
    street: []const u8 = "",
    housenumber: []const u8 = "",
    postcode: []const u8 = "",
    rules: place.Rules = .{},

    fn text(self: *Params, key: []const u8) ?*[]const u8 {
        inline for (.{ "q", "lang", "state", "county", "city", "district", "street", "housenumber", "postcode" }) |name| {
            if (std.mem.eql(u8, key, name)) return &@field(self, name);
        }
        return null;
    }
};

pub fn handle(places: *const geocode.Geocoder, ctx: *http.Ctx, req: *const http.Request, res: *http.Response) Allocator.Error!void {
    const refused = answer(places, ctx, req, res) catch |err| switch (err) {
        error.InvalidGeocodePostcode => return writeFeatures(res, &.{}),
        else => |other| try refusalFor(other),
    } orelse return;
    res.body.clearRetainingCapacity();
    res.status = refused.status;
    var w: Writer = .init(res.gpa, &res.body);
    try w.beginObject();
    try w.field("message", refused.message);
    try w.endObject();
}

/// What to say about an error of the geocoder.
pub fn refusalFor(err: anyerror) Allocator.Error!Refused {
    switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.DeadlineExceeded => return .{ .status = 504, .message = "The request took too long." },
        error.GeocodeQueryTooLong, error.TooManyGeocodeTokens => return .{ .message = "The text to search for is too long." },
        error.InvalidUtf8 => return .{ .message = "The text to search for is not valid UTF-8." },
        else => {
            std.log.err("geocoding failed ({t})", .{err});
            return .{ .status = 500, .message = "The search failed." };
        },
    }
}

fn answer(places: *const geocode.Geocoder, ctx: *http.Ctx, req: *const http.Request, res: *http.Response) !?Refused {
    const a = res.gpa;
    const Endpoint = enum { api, structured, reverse, status };
    const name = std.mem.trim(u8, req.path[prefix.len..], "/");
    const endpoint = std.meta.stringToEnum(Endpoint, name) orelse return .{ .status = 404, .message = "There are /api, /structured, /reverse and /status." };
    if (req.method != .GET) return .{ .status = 405, .message = "Only GET is supported." };
    if (endpoint == .status) {
        try res.writeBody("{\"status\":\"Ok\"}");
        return null;
    }
    if (ctx.overdue) {
        try res.addHeader("Retry-After: 1");
        return .{ .status = 503, .message = "The server is busy." };
    }
    var params: Params = .{};
    const refused = try read(a, req, &params);
    ctx.record.mark(.parse);
    if (refused) |why| return why;
    const point: ?geo.PointLL = if (params.lat != null and params.lon != null) .init(params.lon.?, params.lat.?) else null;
    if (point == null and (params.lat != null or params.lon != null)) return .{ .message = "'lat' and 'lon' belong together." };
    const details = switch (endpoint) {
        .api => try search(a, places, params, point, null, ctx.deadline),
        .structured => try search(a, places, params, point, structure(a, &params) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoAddress => return .{ .message = "Give at least one of 'countrycode', 'state', 'county', 'city', 'district', 'postcode', 'street' and 'housenumber'." },
        }, ctx.deadline),
        .reverse => try around(a, places, params, point orelse return .{ .message = "'lat' and 'lon' are needed." }, ctx.deadline),
        .status => unreachable,
    } orelse return .{ .message = "Give the text to search for as 'q', or filter with 'include', 'exclude' or 'osm_tag'." };
    ctx.record.mark(.search);
    try writeFeatures(res, details);
    return null;
}

/// What a request asks for. The texts belong to the request.
pub fn read(a: Allocator, req: *const http.Request, params: *Params) Allocator.Error!?Refused {
    var types: std.EnumSet(place.Type) = .empty;
    var countries: std.ArrayList([]const u8) = .empty;
    var tags: std.ArrayList(place.Tag) = .empty;
    var wanted: std.ArrayList([]const place.Tag) = .empty;
    var unwanted: std.ArrayList([]const place.Tag) = .empty;
    const Key = enum { limit, lat, lon, zoom, location_bias_scale, radius, bbox, dedupe, countrycode, layer, osm_tag, include, exclude };
    for (req.query) |param| {
        const value = std.mem.trim(u8, param.value, " \t\r\n");
        if (params.text(param.key)) |field| {
            field.* = value;
            continue;
        }
        // An empty one says nothing, as a form sends it.
        if (value.len == 0) continue;
        switch (std.meta.stringToEnum(Key, param.key) orelse continue) {
            .limit => params.limit = std.math.clamp(std.fmt.parseInt(u32, value, 10) catch return .{ .message = "'limit' has to be a whole number." }, 1, max_limit),
            .lat => params.lat = number(value, -90, 90) orelse return .{ .message = "'lat' has to be a number from -90 to 90." },
            .lon => params.lon = number(value, -180, 180) orelse return .{ .message = "'lon' has to be a number from -180 to 180." },
            .zoom => params.zoom = number(value, 0, 30) orelse return .{ .message = "'zoom' has to be a number from 0 to 30." },
            .location_bias_scale => params.location_bias_scale = std.math.clamp(number(value, -1e9, 1e9) orelse return .{ .message = "'location_bias_scale' has to be a number." }, 0, 1),
            .radius => params.radius = number(value, 0, max_radius_km) orelse return .{ .message = "'radius' has to be a number of kilometres from 0 to 5000." },
            .bbox => params.bbox = box(value) orelse return .{ .message = "'bbox' has to be minLon,minLat,maxLon,maxLat." },
            .dedupe => params.dedupe = !std.mem.eql(u8, value, "0"),
            .countrycode => {
                if (value.len != 2 or !std.ascii.isAlphabetic(value[0]) or !std.ascii.isAlphabetic(value[1])) return .{ .message = "'countrycode' has to have two letters, like DE." };
                try countries.append(a, value);
            },
            .layer => types.insert(std.meta.stringToEnum(place.Type, value) orelse
                return .{ .message = "'layer' has to be house, street, locality, district, city, county, state, country or other." }),
            .osm_tag => {
                const tag, const excluded = osmTag(value) orelse return .{ .message = "'osm_tag' has to be like key:value, key, :value, !key:value, !key or :!value." };
                if (excluded) {
                    try unwanted.append(a, try a.dupe(place.Tag, &.{tag}));
                } else try tags.append(a, tag);
            },
            .include, .exclude => |key| {
                const list = try categories(a, value) orelse return .{ .message = "A category has to be like osm.tourism or osm.tourism.museum." };
                try (if (key == .include) &wanted else &unwanted).append(a, list);
            },
        }
    }
    if (tags.items.len != 0) try wanted.append(a, tags.items);
    if (types.count() != 0) params.rules.types = types;
    params.rules.countries = countries.items;
    params.rules.wanted = wanted.items;
    params.rules.unwanted = unwanted.items;
    if (params.lang.len == 0) params.lang = preferred(req.header("Accept-Language") orelse "");
    // Every record has a name of its own, which is what `default` asks for.
    if (std.mem.eql(u8, params.lang, "default")) params.lang = "";
    if (params.lang.len > 63) return .{ .message = "'lang' has to be the code of one language." };
    return null;
}

pub fn number(text: []const u8, least: f64, most: f64) ?f64 {
    const value = std.fmt.parseFloat(f64, text) catch return null;
    return if (value >= least and value <= most) value else null;
}

fn box(text: []const u8) ?query.Bounds {
    var parts = std.mem.splitScalar(u8, text, ',');
    var values: [4]f64 = undefined;
    for (&values) |*value| value.* = number(std.mem.trim(u8, parts.next() orelse return null, " "), -180, 180) orelse return null;
    const bounds: query.Bounds = .{ .west = values[0], .south = values[1], .east = values[2], .north = values[3] };
    return if (parts.next() == null and bounds.valid()) bounds else null;
}

fn osmTag(text: []const u8) ?struct { place.Tag, bool } {
    const negated = text[0] == '!';
    const body = if (negated) text[1..] else text;
    const colon = std.mem.indexOfScalar(u8, body, ':') orelse body.len;
    const key = body[0..colon];
    var value = if (colon == body.len) "" else body[colon + 1 ..];
    var excluded = negated;
    if (std.mem.startsWith(u8, value, "!")) {
        // Only the value of a key that is not named can be ruled out so.
        if (negated or key.len != 0) return null;
        excluded = true;
        value = value[1..];
    }
    if (key.len == 0 and value.len == 0 or colon != body.len and value.len == 0) return null;
    return .{ .{ .key = key, .value = value }, excluded };
}

/// No tag has this key, so a category that we do not have fits nothing.
const no_tag: place.Tag = .{ .key = "\x00" };

fn categories(a: Allocator, text: []const u8) !?[]const place.Tag {
    var tags: std.ArrayList(place.Tag) = .empty;
    var names = std.mem.splitScalar(u8, text, ',');
    while (names.next()) |raw| {
        const name = std.mem.trim(u8, raw, " ");
        var labels: [4][]const u8 = @splat("");
        var count: usize = 0;
        var parts = std.mem.splitScalar(u8, name, '.');
        while (parts.next()) |label| : (count += 1) {
            if (count == labels.len or label.len == 0) return null;
            labels[count] = label;
        }
        if (count < 2) return null;
        try tags.append(a, if (count < 4 and std.mem.eql(u8, labels[0], "osm")) .{ .key = labels[1], .value = labels[2] } else no_tag);
    }
    return tags.items;
}

/// The first language of an `Accept-Language` header.
pub fn preferred(header: []const u8) []const u8 {
    const end = std.mem.indexOfAny(u8, header, ",;") orelse header.len;
    const tag = std.mem.trim(u8, header[0..end], " \t");
    return if (std.mem.eql(u8, tag, "*")) "" else tag;
}

/// The parts of an address as a query. The parts that only narrow it down
/// become rules.
fn structure(a: Allocator, params: *Params) error{ OutOfMemory, NoAddress }!query.Structured {
    var within: std.ArrayList(place.Within) = .empty;
    var fields: query.Structured = .{ .country = if (params.rules.countries.len == 1) params.rules.countries[0] else "" };
    var named = params.street.len != 0 or params.housenumber.len != 0 or params.postcode.len != 0;
    if (named) {
        fields.street = params.street;
        fields.house_number = params.housenumber;
        fields.postcode = params.postcode;
        fields.city = params.city;
    }
    const regions = [_]struct { []const u8, @FieldType(place.Within, "division") }{
        .{ params.district, .district }, .{ params.city, .city }, .{ params.county, .county }, .{ params.state, .state },
    };
    for (regions) |region| {
        const name, const division = region;
        if (name.len == 0) continue;
        if (!named) {
            // The smallest region is what the request looks for.
            fields.name = name;
            named = true;
        } else if (division != .city or fields.city.len == 0) try within.append(a, .{ .division = division, .name = name });
    }
    if (!named and params.rules.countries.len == 0) return error.NoAddress;
    params.rules.within = within.items;
    return fields;
}

fn filtersOf(params: *const Params, near: ?geo.PointLL) query.Filters {
    const full: query.Pull = .{};
    const share: f32 = @floatCast(params.location_bias_scale);
    return .{
        .language = params.lang,
        .near = near,
        .bounds = params.bbox,
        .layers = place.layersOf(params.rules.types),
        .rules = if (params.rules.isEmpty()) null else &params.rules,
        // At a scale of 0.4 both weigh what they do without this API. At 1
        // the place counts for as much as the importance.
        .pull = if (near == null) .{} else .{
            .near = if (share > 0.4) full.near * 0.4 / share else full.near,
            .importance = if (share < 0.4) share / 0.4 else 1,
            .scale_m = full.scale_m * std.math.pow(f64, 2, 12 - params.zoom),
        },
    };
}

/// Null if the request asks for nothing.
fn search(a: Allocator, places: *const geocode.Geocoder, params: Params, near: ?geo.PointLL, address: ?query.Structured, deadline: io.Deadline) !?[]const place.Details {
    const limit = params.limit orelse 15;
    const filters = filtersOf(&params, near);
    const fetched = if (params.dedupe) @min(limit * 3, query.max_results) else limit;
    const engine = &places.typing.search;
    const results = if (address) |fields|
        try engine.search(a, .{ .text = .{ .structured = fields }, .filters = filters, .limit = fetched }, deadline)
    else if (params.q.len != 0)
        try places.search(a, params.q, filters, fetched, deadline)
    else if (params.rules.wanted.len != 0 or params.rules.unwanted.len != 0)
        try engine.list(a, filters, fetched, deadline)
    else
        return null;
    const out = try a.alloc(place.Details, results.len);
    var count: usize = 0;
    for (results) |result| {
        if (count == limit) break;
        out[count] = try .found(places.data(), result, params.lang, deadline);
        if (!params.dedupe or isNew(out[0..count], out[count])) count += 1;
    }
    return out[0..count];
}

fn around(a: Allocator, places: *const geocode.Geocoder, params: Params, point: geo.PointLL, deadline: io.Deadline) !?[]const place.Details {
    const limit = params.limit orelse 1;
    const response = try places.nearby.lookup(a, .{
        .point = point,
        .radius_m = params.radius * 1000,
        .limit = if (params.dedupe) @min(limit * 3, geocode.reverse.max_results) else limit,
        .language = params.lang,
        .rules = if (params.rules.isEmpty()) null else &params.rules,
    }, deadline);
    const out = try a.alloc(place.Details, response.results.len);
    var count: usize = 0;
    for (response.results) |result| {
        if (count == limit) break;
        out[count] = try .near(places.data(), result, params.lang, deadline);
        if (!params.dedupe or isNew(out[0..count], out[count])) count += 1;
    }
    return out[0..count];
}

pub fn isNew(earlier: []const place.Details, one: place.Details) bool {
    for (earlier) |other| if (one.same(other)) return false;
    return true;
}

fn writeFeatures(res: *http.Response, details: []const place.Details) Allocator.Error!void {
    var w: Writer = .init(res.gpa, &res.body);
    w.setPrecision(7);
    try w.beginObject();
    try w.field("type", "FeatureCollection");
    try w.beginArrayField("features");
    for (details) |one| {
        try w.beginObject();
        try w.field("type", "Feature");
        try w.beginObjectField("properties");
        try w.field("osm_type", switch (one.source) {
            .node => "N",
            .way => "W",
            .relation => "R",
            _ => "",
        });
        try w.field("osm_id", one.osm_id);
        try w.field("osm_key", one.tag.key);
        try w.field("osm_value", one.tag.value);
        try w.field("type", @as([]const u8, @tagName(one.type)));
        const texts = .{
            .{ "name", "name" },         .{ "housenumber", "number" }, .{ "street", "street" },            .{ "locality", "locality" },
            .{ "district", "district" }, .{ "postcode", "postcode" },  .{ "city", "city" },                .{ "county", "county" },
            .{ "state", "state" },       .{ "country", "country" },    .{ "countrycode", "country_code" },
        };
        inline for (texts) |text| if (@field(one, text[1]).len != 0) try w.field(text[0], @field(one, text[1]));
        if (one.bounds) |bounds| {
            try w.beginArrayField("extent");
            for ([_]f64{ bounds.west, bounds.north, bounds.east, bounds.south }) |value| try w.float(value);
            try w.endArray();
        }
        try w.endObject();
        try w.beginObjectField("geometry");
        try w.field("type", "Point");
        try w.beginArrayField("coordinates");
        try w.float(one.coordinate.lng);
        try w.float(one.coordinate.lat);
        try w.endArray();
        try w.endObject();
        try w.endObject();
    }
    try w.endArray();
    try w.endObject();
}

const testing = std.testing;

test "osm_tag has six forms" {
    const Case = struct { []const u8, []const u8, []const u8, bool };
    for ([_]Case{
        .{ "tourism:museum", "tourism", "museum", false }, .{ "!tourism:museum", "tourism", "museum", true },
        .{ "tourism", "tourism", "", false },              .{ "!tourism", "tourism", "", true },
        .{ ":museum", "", "museum", false },               .{ ":!museum", "", "museum", true },
    }) |case| {
        const tag, const excluded = osmTag(case[0]).?;
        try testing.expectEqualStrings(case[1], tag.key);
        try testing.expectEqualStrings(case[2], tag.value);
        try testing.expectEqual(case[3], excluded);
    }
    for ([_][]const u8{ "!", ":", "tourism:", "!tourism:!museum", "tourism:!museum", ":!" }) |wrong| try testing.expectEqual(null, osmTag(wrong));
}

test "categories name OSM tags" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const list = (try categories(a, "osm.shop.bakery, osm.tourism,food.shop")).?;
    try testing.expectEqualStrings("bakery", list[0].value);
    try testing.expectEqualStrings("tourism", list[1].key);
    try testing.expectEqualStrings("", list[1].value);
    try testing.expectEqualStrings("\x00", list[2].key);
    for ([_][]const u8{ "osm", "osm.", "a.b.c.d.e", "osm.shop," }) |wrong| try testing.expectEqual(null, try categories(a, wrong));
    try testing.expectEqualStrings("de-CH", preferred("de-CH, en;q=0.5"));
    try testing.expectEqualStrings("", preferred("*"));
    try testing.expectEqual(null, box("9.5,51.5,11.5"));
    try testing.expectEqual(null, box("9.5,53.5,11.5,51.5"));
    try testing.expectEqual(51.5, box("9.5,51.5,11.5,53.5").?.south);
}
