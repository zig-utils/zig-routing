//! Score and format forward geocoder results from immutable bundle rows.
const std = @import("std");
const io = @import("../infra/io.zig");
const geo = @import("../geo/point.zig");
const constants = @import("../geo/constants.zig");
const address_format = @import("address_format.zig");
const bundle = @import("bundle.zig");
const format = @import("index_model.zig");
const model = @import("model.zig");
const place = @import("place.zig");
const retrieve = @import("query_retrieve.zig");
const Allocator = std.mem.Allocator;
const weights = retrieve.weights;

pub const Bounds = struct {
    west: f64,
    south: f64,
    east: f64,
    north: f64,

    pub fn valid(self: Bounds) bool {
        return geo.PointLL.init(self.west, self.south).inRange() and
            geo.PointLL.init(self.east, self.north).inRange() and self.south <= self.north;
    }

    pub fn contains(self: Bounds, point: geo.PointLL) bool {
        if (point.lat < self.south or point.lat > self.north) return false;
        return if (self.west <= self.east)
            self.west <= point.lng and point.lng <= self.east
        else
            self.west <= point.lng or point.lng <= self.east;
    }

    /// Whether it has a point from `low` to `high`, which do not span the
    /// antimeridian.
    pub fn meets(self: Bounds, low: geo.PointLL, high: geo.PointLL) bool {
        if (high.lat < self.south or low.lat > self.north) return false;
        return if (self.west <= self.east)
            self.west <= high.lng and low.lng <= self.east
        else
            self.west <= high.lng or low.lng <= self.east;
    }
};

/// How `near` weighs against the importance of a place. Neither can be more
/// than by default, which the bounds of a search rely on.
pub const Pull = struct {
    near: f32 = weights.near,
    scale_m: f64 = weights.near_scale_m,
    importance: f32 = 1,
};

pub const Filters = struct {
    language: []const u8 = "",
    near: ?geo.PointLL = null,
    pull: Pull = .{},
    bounds: ?Bounds = null,
    layers: std.EnumSet(format.Kind) = .full,
    rules: ?*const place.Rules = null,
};

pub const Result = struct {
    document: format.Document,
    osm_id: i64,
    source: model.Source,
    kind: []const u8,
    name: []const u8,
    formatted_address: []const u8,
    city: []const u8,
    country: []const u8,
    country_code: []const u8,
    postcode: []const u8,
    coordinate: geo.PointLL,
    bounds: Bounds,
    score: u32,
};

pub const Ranked = struct {
    hit: retrieve.Hit,
    document: format.Document,
    score: u32,

    pub fn before(self: Ranked, other: Ranked) bool {
        if (self.score != other.score) return self.score > other.score;
        if (self.hit.importance != other.hit.importance) return self.hit.importance > other.hit.importance;
        return self.hit.id < other.hit.id;
    }
};

pub const Top = struct {
    entries: []Ranked,
    len: usize = 0,

    pub fn add(self: *Top, ranked: Ranked) void {
        for (self.entries[0..self.len], 0..) |prior, i| {
            if (prior.hit.id != ranked.hit.id) continue;
            if (!ranked.before(prior)) return;
            std.mem.copyForwards(Ranked, self.entries[i .. self.len - 1], self.entries[i + 1 .. self.len]);
            self.len -= 1;
            break;
        }
        var at = self.len;
        while (at > 0 and ranked.before(self.entries[at - 1])) : (at -= 1) {}
        if (at == self.entries.len) return;
        const end = @min(self.len, self.entries.len - 1);
        std.mem.copyBackwards(Ranked, self.entries[at + 1 .. end + 1], self.entries[at..end]);
        self.entries[at] = ranked;
        self.len = @min(self.entries.len, self.len + 1);
    }

    /// The least score of a place that may still get in.
    pub fn floor(self: Top) u32 {
        return if (self.len < self.entries.len) 0 else self.entries[self.len - 1].score;
    }

    pub fn canImprove(self: Top, upper: u32) bool {
        return upper >= self.floor();
    }
};

pub fn importance(raw: u16) u32 {
    return @min(raw, weights.importance_cap) / weights.importance_divisor;
}

pub fn maxBonus(filters: Filters) u32 {
    return weights.max_layer + @as(u32, if (filters.near != null) weights.near else 0) + languageBonus(filters);
}

pub fn languageBonus(filters: Filters) u32 {
    return if (filters.language.len != 0) weights.language else 0;
}

/// The score of the words of a query, by how much of the place they are.
/// Hauptstraße comes before Alte Hauptstraße for who asks for it. A street in
/// Utrecht comes before the shop FC Utrecht on it, and before its houses.
pub fn textScore(data: bundle.Data, document: format.Document, text: u32, asked: retrieve.Asked) !u32 {
    const names = retrieve.record(data, document).names;
    if (document.kind == .address and data.addresses[document.row].street.len != 0 and asked.name == 0) {
        if (asked.street == 0) return text;
        const words = countWords(try data.addresses[document.row].street.get(data.text));
        // Its number is a word too, if nobody asked for it.
        return wholeness(text, weights.street, asked.street, words + @intFromBool(!asked.number));
    }
    // The kind of a street and its direction count as words of a street.
    const own = if (document.kind == .street) asked.name + asked.street else asked.name;
    if (own == 0) return text;
    return wholeness(text, weights.name, own, countWords(try ownName(data, names)));
}

/// The score `text` when `asked` words of a name with so many were asked for,
/// each worth `weight` as part of the whole name and a city's word otherwise.
fn wholeness(text: u32, weight: u32, asked: u32, words: u32) u32 {
    const surplus = (weight - weights.city) * asked;
    return text - @min(text, surplus - share(surplus, asked, words)) + share(weights.whole_name, asked, words);
}

/// The part of `whole` that `asked` of so many words are worth.
fn share(whole: u32, asked: u32, words: u32) u32 {
    return if (words <= asked) whole else whole * asked / words;
}

fn countWords(name: []const u8) u32 {
    var words: u32 = 0;
    var parts = std.mem.tokenizeAny(u8, name, " -/.,()'&:");
    while (parts.next()) |_| words += 1;
    return words;
}

fn ownName(data: bundle.Data, span: model.Span) ![]const u8 {
    for (try span.get(data.names)) |label| if (label.language.len == 0) return label.text.get(data.text);
    return "";
}

pub fn nearBonus(pull: Pull, distance: f64) u32 {
    return @intFromFloat(pull.near / (1.0 + distance / pull.scale_m));
}

/// Tells which places are too far away for a bonus, without the distance.
pub const Reach = struct {
    near: geo.PointLL,
    pull: Pull,
    /// For every bonus, once it was asked for.
    boxes: [weights.near + 1]?Box = @splat(null),

    /// Half the sides, in units of 1e-7 degrees.
    const Box = struct { lat: i64, lng: i64 };
    const unit = 1e7;
    const circle = 360 * unit;

    pub fn init(near: geo.PointLL, pull: Pull) Reach {
        return .{ .near = near, .pull = pull };
    }

    /// False only if the bonus at `point` is less than `bonus`.
    pub fn mayGet(self: *Reach, bonus: u32, point: model.Coordinate) bool {
        return self.someMayGet(bonus, point, point);
    }

    /// False only if the bonus is less than `bonus` everywhere from `low` to
    /// `high`, which do not span the antimeridian.
    pub fn someMayGet(self: *Reach, bonus: u32, low: model.Coordinate, high: model.Coordinate) bool {
        if (bonus == 0) return true;
        if (bonus > weights.near) return false;
        if (self.boxes[bonus] == null) self.boxes[bonus] = self.around(bonus);
        const box = self.boxes[bonus].?;
        const lat = self.near.lat * unit;
        const lng = self.near.lng * unit;
        const south: f64 = @floatFromInt(low.lat);
        const north: f64 = @floatFromInt(high.lat);
        const west: f64 = @floatFromInt(low.lng);
        const east: f64 = @floatFromInt(high.lng);
        if (@max(0, south - lat, lat - north) > @as(f64, @floatFromInt(box.lat))) return false;
        // To the nearer end, or the other way round the earth to the other one.
        const aside = @max(west - lng, lng - east);
        const around_earth = circle - @max(east - lng, lng - west);
        return @min(aside, around_earth) <= @as(f64, @floatFromInt(box.lng));
    }

    fn around(self: Reach, bonus: u32) Box {
        // With some room for how the distance is rounded.
        const metres = self.pull.scale_m * (self.pull.near / @as(f64, @floatFromInt(bonus)) - 1) * 1.001 + 1;
        if (metres < 0) return .{ .lat = -1, .lng = -1 };
        const angle = metres / constants.rad_earth_meters_d;
        const widest = @sin(@min(angle, std.math.pi / 2.0));
        const parallel = @cos(self.near.lat * std.math.rad_per_deg);
        const lng = if (widest >= parallel) 180 else std.math.asin(widest / parallel) * std.math.deg_per_rad;
        return .{ .lat = @intFromFloat(@ceil(@min(angle * std.math.deg_per_rad, 180) * unit)), .lng = @intFromFloat(@ceil(lng * unit)) };
    }
};

fn weighed(pull: Pull, raw: u16) u32 {
    const full = importance(raw);
    return if (pull.importance == 1) full else @intFromFloat(pull.importance * @as(f32, @floatFromInt(full)));
}

pub fn evaluate(
    data: bundle.Data,
    counts: format.RecordCounts,
    hit: retrieve.Hit,
    text_score: u32,
    country: model.AdminId,
    filters: Filters,
    deadline: io.Deadline,
) !?Ranked {
    const document = counts.document(hit.id).?;
    if (!filters.layers.contains(document.kind)) return null;
    const feature = retrieve.record(data, document);
    if (country != .unknown and feature.hierarchy.country != country) return null;
    const point = feature.coordinate.toPoint();
    if (filters.bounds) |bounds| if (!bounds.contains(point)) return null;
    if (filters.rules) |rules| if (!try rules.allow(data, document)) return null;
    var score = text_score + weighed(filters.pull, hit.importance) + weights.layers[@backingInt(document.kind)];
    if (filters.near) |near| score += nearBonus(filters.pull, near.distance(point));
    if (filters.language.len != 0 and (try selectName(data, feature.names, filters.language, deadline)).preferred)
        score += weights.language;
    return .{ .hit = hit, .document = document, .score = score };
}

const Name = struct {
    text: []const u8 = "",
    preferred: bool = false,
};

fn selectName(data: bundle.Data, span: model.Span, language: []const u8, deadline: io.Deadline) !Name {
    const base = baseLanguage(language);
    var fallback: []const u8 = "";
    var localized: []const u8 = "";
    for (try span.get(data.names), 0..) |label, i| {
        if (i % 32 == 0 and deadline.expired()) return error.DeadlineExceeded;
        if (fallback.len == 0 or label.language.len == 0) fallback = try label.text.get(data.text);
        if (label.language.len == 0 or language.len == 0) continue;
        const tag = try label.language.get(data.text);
        if (std.ascii.eqlIgnoreCase(language, tag)) return .{ .text = try label.text.get(data.text), .preferred = true };
        if (localized.len == 0 and std.ascii.eqlIgnoreCase(base, baseLanguage(tag))) localized = try label.text.get(data.text);
    }
    return if (localized.len != 0) .{ .text = localized, .preferred = true } else .{ .text = fallback };
}

fn baseLanguage(tag: []const u8) []const u8 {
    return tag[0 .. std.mem.indexOfScalar(u8, tag, '-') orelse tag.len];
}

pub fn nameOf(data: bundle.Data, span: model.Span, language: []const u8, deadline: io.Deadline) ![]const u8 {
    return (try selectName(data, span, language, deadline)).text;
}

pub fn adminName(data: bundle.Data, id: model.AdminId, language: []const u8, deadline: io.Deadline) ![]const u8 {
    const admin = try data.admin(id) orelse return "";
    return nameOf(data, admin.names, language, deadline);
}

pub fn assembleAll(a: Allocator, data: bundle.Data, top: Top, language: []const u8, deadline: io.Deadline) ![]Result {
    const results = try a.alloc(Result, top.len);
    for (top.entries[0..top.len], results) |candidate, *result| {
        if (deadline.expired()) return error.DeadlineExceeded;
        result.* = try assemble(a, data, candidate, language, deadline);
    }
    return results;
}

pub fn assemble(a: Allocator, data: bundle.Data, candidate: Ranked, language: []const u8, deadline: io.Deadline) !Result {
    const doc = candidate.document;
    const feature = retrieve.record(data, doc);
    const detail = try describe(a, data, doc, language, deadline);
    return .{
        .document = doc,
        .osm_id = feature.osm_id,
        .source = feature.attr.source,
        .kind = detail.kind,
        .name = detail.name,
        .formatted_address = detail.formatted_address,
        .city = detail.city,
        .country = detail.country,
        .country_code = detail.country_code,
        .postcode = detail.postcode,
        .coordinate = feature.coordinate.toPoint(),
        .bounds = try extent(data, doc, feature.coordinate.toPoint(), deadline),
        .score = candidate.score,
    };
}

pub const Description = struct {
    kind: []const u8,
    name: []const u8,
    formatted_address: []const u8,
    city: []const u8,
    country: []const u8,
    country_code: []const u8,
    postcode: []const u8,
};

pub fn describe(a: Allocator, data: bundle.Data, doc: format.Document, language: []const u8, deadline: io.Deadline) !Description {
    const feature = retrieve.record(data, doc);
    const subject = feature.hierarchy;
    const country = try adminName(data, subject.country, language, deadline);
    const iso = try data.countryIso(subject.country);
    const postcode_text = try subject.postcode.get(data.text);
    var city = try adminName(data, subject.city, language, deadline);
    var name = (try selectName(data, feature.names, language, deadline)).text;
    var components: address_format.Components = .{ .locality = city, .postcode = postcode_text };
    const kind: []const u8 = switch (doc.kind) {
        .place => try data.places[doc.row].kind.get(data.text),
        .street => street: {
            components.street = name;
            break :street try data.streets[doc.row].kind.get(data.text);
        },
        .poi => try data.pois[doc.row].kind.get(data.text),
        .address => address: {
            const row = data.addresses[doc.row];
            if (name.len == 0) name = try row.house_name.get(data.text);
            components.street = try row.street.get(data.text);
            components.number = try row.number.get(data.text);
            components.unit = try row.unit.get(data.text);
            if (city.len == 0) {
                city = try row.place.get(data.text);
                components.locality = city;
            }
            break :address "address";
        },
    };
    return .{
        .kind = kind,
        .name = name,
        .formatted_address = try formatAddress(a, iso, name, country, components),
        .city = city,
        .country = country,
        .country_code = iso,
        .postcode = postcode_text,
    };
}

pub fn formatAddress(a: Allocator, iso: []const u8, name: []const u8, country: []const u8, components: address_format.Components) ![]const u8 {
    const street_buffer = try a.alloc(u8, components.street.len + components.number.len + components.unit.len + 8);
    const locality_buffer = try a.alloc(u8, components.postcode.len + components.locality.len + 8);
    const lines = try address_format.render(iso, components, street_buffer, locality_buffer);
    var display: [4][]const u8 = undefined;
    var count: usize = 0;
    for ([_][]const u8{ name, lines.street, lines.locality, country }) |part| {
        if (part.len == 0) continue;
        for (display[0..count]) |prior| {
            if (std.mem.eql(u8, part, prior)) break;
        } else {
            display[count] = part;
            count += 1;
        }
    }
    return std.mem.join(a, ", ", display[0..count]);
}

fn extent(data: bundle.Data, doc: format.Document, center: geo.PointLL, deadline: io.Deadline) !Bounds {
    var result: Bounds = .{ .west = center.lng, .east = center.lng, .south = center.lat, .north = center.lat };
    const addresses = data.address_data orelse return result;
    if (doc.kind != .street) return result;
    const members = try data.streets[doc.row].ways.get(addresses.street_shapes);
    for (members) |member| {
        for (try member.get(addresses.address_coordinates), 0..) |coordinate, i| {
            if (i % 1024 == 0 and deadline.expired()) return error.DeadlineExceeded;
            const point = coordinate.toPoint();
            const longitude = center.lng + geo.wrappedLongitudeDelta(point.lng, center.lng);
            result.west = @min(result.west, longitude);
            result.east = @max(result.east, longitude);
            result.south = @min(result.south, point.lat);
            result.north = @max(result.north, point.lat);
        }
    }
    if (result.west < -180) result.west += 360;
    if (result.east > 180) result.east -= 360;
    return result;
}

test "a place outside the box of a bonus does not get it" {
    const t = std.testing;
    var rng = std.Random.DefaultPrng.init(227);
    const random = rng.random();
    var inside: usize = 0;
    var outside: usize = 0;
    for (0..400) |round| {
        const lat: f64 = switch (round % 4) {
            0 => 89.99,
            1 => -90,
            else => random.float(f64) * 180 - 90,
        };
        const near: geo.PointLL = .init(if (round % 3 == 0) 179.999 else random.float(f64) * 360 - 180, lat);
        const pull: Pull = .{ .near = if (round % 5 == 0) 40.5 else weights.near, .scale_m = if (round % 7 == 0) 2e6 else weights.near_scale_m };
        var reach: Reach = .init(near, pull);
        for (0..400) |i| {
            const spread = std.math.pow(f64, 10, @as(f64, @floatFromInt(i % 9)) - 6);
            const at: geo.PointLL = .init(
                @mod(near.lng + (random.float(f64) - 0.5) * spread + 180, 360) - 180,
                std.math.clamp(near.lat + (random.float(f64) - 0.5) * spread, -90, 90),
            );
            const point: model.Coordinate = .{ .lng = @intFromFloat(at.lng * 1e7), .lat = @intFromFloat(at.lat * 1e7) };
            const bonus = nearBonus(pull, near.distance(point.toPoint()));
            try t.expect(reach.mayGet(bonus, point));
            if (reach.mayGet(bonus + 1, point)) inside += 1 else outside += 1;
        }
    }
    // Most places are told apart by the box alone.
    try t.expect(outside > inside);
}
