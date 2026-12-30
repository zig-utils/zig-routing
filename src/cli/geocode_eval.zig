//! `zr geocode eval`: ask every query of a corpus and count how often the
//! right place comes first or among the first three (P12.10).
//!
//!   zr geocode eval BUNDLE --corpus FILE [--out report.json] [--misses FILE]
//!   zr geocode eval http://127.0.0.1:2322 --api photon --corpus FILE
//!   zr geocode eval http://127.0.0.1:8088 --api nominatim --corpus FILE
//!
//! A bundle is asked through our own Photon API in this process, so its times
//! have no network in them. Photon and Nominatim must run on a machine of your
//! own: their public servers do not allow bulk queries.
//!
//! A corpus has one JSON object per line, see bench/geocode/README.md. An
//! answer is right if it is one of the OSM objects in `osm`. Geocoders merge
//! the objects of one place in different ways, so it is right as well if it
//! has the name, or the street, house number and postcode, that the query is
//! for and lies within `within` metres of `box`.

const std = @import("std");
const io = @import("../infra/io.zig");
const http = @import("../server/http.zig");
const arena_mod = @import("../infra/arena.zig");
const json = @import("../api/json.zig");
const JsonWriter = @import("../api/json_writer.zig").Writer;
const photon = @import("../api/photon.zig");
const Geocoder = @import("../geocode/geocoder.zig").Geocoder;
const PointLL = @import("../geo/point.zig").PointLL;
const bench = @import("bench.zig");
const diff = @import("diff.zig");
const Allocator = std.mem.Allocator;
const Value = json.Value;

pub const Api = enum { photon, nominatim };

pub const Kind = enum { address, street, place, poi, postcode, misspelt, partial, hard };

/// How far down the list a right answer still counts for the mean reciprocal
/// rank.
pub const depth = 10;

pub const Case = struct {
    query: []const u8,
    kind: Kind,
    /// Like "N12": the type and the ID of each right object.
    osm: []const Value = &.{},
    name: []const u8 = "",
    street: []const u8 = "",
    number: []const u8 = "",
    postcode: []const u8 = "",
    /// West, south, east, north.
    box: [4]f64,
    within: f64 = 0,
};

/// One place of an answer.
const Found = struct {
    /// 'N', 'W' or 'R'.
    source: u8 = 0,
    osm_id: i64 = 0,
    point: PointLL,
    label: []const u8 = "",
    name: []const u8 = "",
    street: []const u8 = "",
    number: []const u8 = "",
    postcode: []const u8 = "",

    fn metres(self: Found, case: Case) f64 {
        const nearest: PointLL = .init(
            std.math.clamp(self.point.lng, case.box[0], case.box[2]),
            std.math.clamp(self.point.lat, case.box[1], case.box[3]),
        );
        return self.point.distance(nearest);
    }

    fn isRight(self: Found, case: Case) bool {
        for (case.osm) |object| {
            const id = object.string;
            if (id[0] == self.source and (std.fmt.parseInt(i64, id[1..], 10) catch unreachable) == self.osm_id) return true;
        }
        if (self.metres(case) > case.within) return false;
        const same = std.ascii.eqlIgnoreCase;
        if (case.number.len != 0) return same(self.number, case.number) and same(self.street, case.street);
        if (case.name.len != 0) return same(self.name, case.name);
        return case.postcode.len != 0 and same(self.postcode, case.postcode);
    }
};

pub const Tally = struct {
    asked: usize = 0,
    first: usize = 0,
    three: usize = 0,
    reciprocal: f64 = 0,
    /// Nothing was found, or the server refused.
    empty: usize = 0,
    refused: usize = 0,

    fn add(self: *Tally, rank: ?usize, answers: usize, status: u16) void {
        self.asked += 1;
        if (status != 200) self.refused += 1 else if (answers == 0) self.empty += 1;
        const place = rank orelse return;
        self.first += @intFromBool(place == 0);
        self.three += @intFromBool(place < 3);
        self.reciprocal += 1 / @as(f64, @floatFromInt(place + 1));
    }

    fn write(self: Tally, w: *JsonWriter) Allocator.Error!void {
        const asked: f64 = @floatFromInt(@max(self.asked, 1));
        try w.beginObject();
        try w.field("queries", self.asked);
        try w.field("top1", @as(f64, @floatFromInt(self.first)) / asked);
        try w.field("top3", @as(f64, @floatFromInt(self.three)) / asked);
        try w.field("mrr", self.reciprocal / asked);
        try w.field("empty", self.empty);
        try w.field("refused", self.refused);
        try w.endObject();
    }
};

pub const Report = struct {
    kinds: std.EnumArray(Kind, Tally) = .initFill(.{}),
    all: Tally = .{},
    /// From the first answer to the place that was meant.
    metres: []const f64,
    nanoseconds: []const u64,

    pub fn write(self: *const Report, gpa: Allocator, api: Api, target: []const u8, corpus: []const u8, out: *std.ArrayList(u8)) Allocator.Error!void {
        var w: JsonWriter = .init(gpa, out);
        w.setPrecision(4);
        try w.beginObject();
        try w.field("target", target);
        try w.field("api", @as([]const u8, @tagName(api)));
        try w.field("corpus", corpus);
        try w.key("all");
        try self.all.write(&w);
        try w.beginObjectField("kinds");
        for (std.enums.values(Kind)) |kind| {
            const tally = self.kinds.get(kind);
            if (tally.asked == 0) continue;
            try w.key(@tagName(kind));
            try tally.write(&w);
        }
        try w.endObject();
        try w.beginObjectField("first_answer_metres");
        inline for (shares) |share| try w.field(share[0], at(f64, self.metres, share[1]));
        try w.endObject();
        try w.beginObjectField("milliseconds");
        inline for (shares) |share| try w.field(share[0], @as(f64, @floatFromInt(at(u64, self.nanoseconds, share[1]))) / std.time.ns_per_ms);
        try w.endObject();
        try w.endObject();
        try out.append(gpa, '\n');
    }
};

const shares = .{ .{ "p50", 50 }, .{ "p95", 95 }, .{ "p99", 99 } };

fn at(comptime T: type, sorted: []const T, percent: usize) T {
    return if (sorted.len == 0) 0 else sorted[(sorted.len - 1) * percent / 100];
}

pub const Options = struct {
    /// A bundle, or the URL of a server with the path of its API.
    target: []const u8,
    api: Api = .photon,
    timeout_ms: u32 = 10_000,
};

/// `misses` gets a line for every query whose place is not in the first three.
pub fn run(a: Allocator, gpa: Allocator, options: Options, cases: []const Case, misses: ?*std.ArrayList(u8)) !Report {
    var asker: Asker = try .open(gpa, options);
    defer asker.close();
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const metres = try a.alloc(f64, cases.len);
    var answered: usize = 0;
    const times = try a.alloc(u64, cases.len);
    var report: Report = .{ .metres = &.{}, .nanoseconds = &.{} };
    // The first queries find a cold server. They do not count.
    for (cases[0..@min(cases.len, 50)]) |case| {
        _ = memory.reset(.retain_capacity);
        _ = try asker.ask(memory.allocator(), case.query);
    }
    for (cases, times) |case, *time| {
        _ = memory.reset(.retain_capacity);
        const timer = io.Timer.start();
        const answer = try asker.ask(memory.allocator(), case.query);
        time.* = timer.read();
        const found: []const Found = if (answer.status == 200) try read(memory.allocator(), options.api, answer.body) else &.{};
        const rank: ?usize = for (found, 0..) |one, i| {
            if (i == depth) break null;
            if (one.isRight(case)) break i;
        } else null;
        report.all.add(rank, found.len, answer.status);
        report.kinds.getPtr(case.kind).add(rank, found.len, answer.status);
        if (found.len != 0) {
            metres[answered] = if (rank == 0) 0 else found[0].metres(case);
            answered += 1;
        }
        if (misses) |out| if (rank == null or rank.? > 2) try writeMiss(gpa, out, case, rank, found, answer.status);
    }
    std.mem.sortUnstable(f64, metres[0..answered], {}, std.sort.asc(f64));
    std.mem.sortUnstable(u64, times, {}, std.sort.asc(u64));
    report.metres = metres[0..answered];
    report.nanoseconds = times;
    return report;
}

fn writeMiss(gpa: Allocator, out: *std.ArrayList(u8), case: Case, rank: ?usize, found: []const Found, status: u16) Allocator.Error!void {
    var w: JsonWriter = .init(gpa, out);
    w.setPrecision(0);
    try w.beginObject();
    try w.field("kind", @as([]const u8, @tagName(case.kind)));
    try w.field("q", case.query);
    if (rank) |place| try w.field("rank", place + 1);
    if (status != 200) try w.field("status", status);
    try w.beginArrayField("first");
    for (found[0..@min(found.len, 3)]) |one| {
        try w.beginObject();
        try w.field("label", one.label);
        try w.field("metres", one.metres(case));
        try w.endObject();
    }
    try w.endArray();
    try w.endObject();
    try out.append(gpa, '\n');
}

const Asker = struct {
    gpa: Allocator,
    api: Api,
    from: union(enum) {
        bundle: struct { geocoder: Geocoder, scratch: arena_mod.Arena },
        server: struct { client: diff.Client, path: []const u8 },
    },

    fn open(gpa: Allocator, options: Options) !Asker {
        if (!std.mem.startsWith(u8, options.target, "http://")) {
            if (options.api != .photon) return error.BundleAnswersAsPhoton;
            return .{ .gpa = gpa, .api = .photon, .from = .{ .bundle = .{
                .geocoder = try .open(gpa, options.target, .none),
                .scratch = .init(gpa, .{}),
            } } };
        }
        const host = options.target["http://".len..];
        const slash = std.mem.indexOfScalar(u8, host, '/') orelse host.len;
        return .{ .gpa = gpa, .api = options.api, .from = .{ .server = .{
            .client = try .init(try bench.parseTarget(options.target), options.timeout_ms),
            .path = std.mem.trimEnd(u8, host[slash..], "/"),
        } } };
    }

    fn close(self: *Asker) void {
        switch (self.from) {
            .bundle => |*own| {
                own.geocoder.close();
                own.scratch.deinit();
            },
            .server => |*other| other.client.deinit(self.gpa),
        }
    }

    /// The answer is valid until the next one.
    fn ask(self: *Asker, a: Allocator, text: []const u8) !diff.Response {
        switch (self.from) {
            .bundle => |*own| {
                own.scratch.reset();
                const params = [_]http.QueryParam{
                    .{ .key = "q", .value = text },
                    .{ .key = "limit", .value = std.fmt.comptimePrint("{d}", .{depth}) },
                };
                const req: http.Request = .{ .method = .GET, .target = photon.prefix ++ "/api", .path = photon.prefix ++ "/api", .query = &params, .headers = &.{}, .body = "", .keep_alive = false };
                var ctx: http.Ctx = .{ .worker_id = 0, .arena = &own.scratch, .deadline = .none };
                var res: http.Response = .{ .gpa = a };
                try photon.handle(&own.geocoder, &ctx, &req, &res);
                return .{ .status = res.status, .body = res.content() };
            },
            .server => |*other| {
                var path: std.ArrayList(u8) = .empty;
                try path.print(a, "{s}{s}", .{ other.path, switch (self.api) {
                    .photon => std.fmt.comptimePrint("/api?limit={d}&q=", .{depth}),
                    .nominatim => std.fmt.comptimePrint("/search?format=jsonv2&addressdetails=1&limit={d}&q=", .{depth}),
                } });
                for (text) |byte| {
                    if (std.ascii.isAlphanumeric(byte)) try path.append(a, byte) else try path.print(a, "%{X:0>2}", .{byte});
                }
                return other.client.exchange(self.gpa, .{ .path = path.items, .body = "", .number = 0 });
            },
        }
    }
};

fn textAt(object: Value, name: []const u8) []const u8 {
    const held = if (object == .object) object.object.get(name) orelse return "" else return "";
    return if (held == .string) held.string else "";
}

fn numberOf(held: ?Value) ?f64 {
    return switch (held orelse return null) {
        .float => |v| v,
        .integer => |v| @floatFromInt(v),
        .string => |v| std.fmt.parseFloat(f64, v) catch null,
        else => null,
    };
}

fn read(a: Allocator, api: Api, body: []const u8) ![]const Found {
    const root = try json.parse(a, body);
    const list = switch (api) {
        .photon => json.pointer(root, "/features") orelse return error.UnexpectedGeocoderAnswer,
        .nominatim => root,
    };
    if (list != .array) return error.UnexpectedGeocoderAnswer;
    const found = try a.alloc(Found, list.array.items.len);
    for (list.array.items, found) |one, *place| {
        const fields = switch (api) {
            .photon => json.pointer(one, "/properties") orelse return error.UnexpectedGeocoderAnswer,
            .nominatim => one,
        };
        if (fields != .object) return error.UnexpectedGeocoderAnswer;
        const address = if (api == .photon) fields else fields.object.get("address") orelse fields;
        const lng = numberOf(if (api == .photon) json.pointer(one, "/geometry/coordinates/0") else fields.object.get("lon"));
        const lat = numberOf(if (api == .photon) json.pointer(one, "/geometry/coordinates/1") else fields.object.get("lat"));
        const source = textAt(fields, "osm_type");
        place.* = .{
            .source = if (source.len == 0) 0 else std.ascii.toUpper(source[0]),
            .osm_id = if (fields.object.get("osm_id")) |id| (if (id == .integer) id.integer else 0) else 0,
            .point = .init(lng orelse return error.UnexpectedGeocoderAnswer, lat orelse return error.UnexpectedGeocoderAnswer),
            .name = textAt(fields, "name"),
            .street = textAt(address, if (api == .photon) "street" else "road"),
            .number = textAt(address, if (api == .photon) "housenumber" else "house_number"),
            .postcode = textAt(address, "postcode"),
        };
        place.label = if (api == .nominatim)
            textAt(fields, "display_name")
        else
            try std.mem.join(a, " ", &.{ place.name, place.street, place.number, place.postcode, textAt(fields, "city") });
    }
    return found;
}

/// The strings point into `text` or into `a`.
pub fn parseCorpus(a: Allocator, text: []const u8, bad_line: *usize) ![]const Case {
    var cases: std.ArrayList(Case) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    while (lines.next()) |raw| {
        number += 1;
        const line = std.mem.trim(u8, raw, " \r\t");
        if (line.len == 0) continue;
        bad_line.* = number;
        try cases.append(a, try parseCase(a, line));
    }
    if (cases.items.len == 0) return error.EmptyGeocodeCorpus;
    return cases.items;
}

fn parseCase(a: Allocator, line: []const u8) !Case {
    const root = try json.parse(a, line);
    const box = json.pointer(root, "/box") orelse return error.InvalidGeocodeCase;
    if (box != .array or box.array.items.len != 4) return error.InvalidGeocodeCase;
    var case: Case = .{
        .query = textAt(root, "q"),
        .kind = std.meta.stringToEnum(Kind, textAt(root, "kind")) orelse return error.InvalidGeocodeCase,
        .name = textAt(root, "name"),
        .street = textAt(root, "street"),
        .number = textAt(root, "number"),
        .postcode = textAt(root, "postcode"),
        .box = undefined,
        .within = numberOf(root.object.get("within")) orelse 0,
    };
    for (box.array.items, &case.box) |edge, *slot| slot.* = numberOf(edge) orelse return error.InvalidGeocodeCase;
    if (case.box[0] > case.box[2] or case.box[1] > case.box[3]) return error.InvalidGeocodeCase;
    if (root.object.get("osm")) |objects| {
        if (objects != .array) return error.InvalidGeocodeCase;
        case.osm = objects.array.items;
    }
    for (case.osm) |object| {
        if (object != .string or object.string.len < 2 or std.mem.indexOfScalar(u8, "NWR", object.string[0]) == null) return error.InvalidGeocodeCase;
        _ = std.fmt.parseInt(i64, object.string[1..], 10) catch return error.InvalidGeocodeCase;
    }
    if (case.query.len == 0 or case.osm.len == 0 and case.name.len == 0 and case.number.len == 0 and case.postcode.len == 0) return error.InvalidGeocodeCase;
    return case;
}

const testing = std.testing;

test "a corpus says what is right" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var line: usize = 0;
    const cases = try parseCorpus(a,
        \\{"q":"12 Rue Haute","kind":"address","osm":["N5","W7"],"street":"Rue Haute","number":"12a","box":[6.1,49.6,6.1,49.6],"within":50}
        \\
        \\{"q":"rue haute","kind":"street","osm":["W8"],"name":"Rue Haute","box":[6.1,49.6,6.2,49.7],"within":100}
        \\{"q":"1234","kind":"postcode","postcode":"1234","box":[6.1,49.6,6.2,49.7],"within":100}
    , &line);
    try testing.expectEqual(3, cases.len);
    const here: PointLL = .init(6.1, 49.6);
    const away: PointLL = .init(6.09, 49.6);
    const Check = struct { usize, Found, bool };
    for ([_]Check{
        .{ 0, .{ .source = 'W', .osm_id = 7, .point = away }, true },
        .{ 0, .{ .source = 'N', .osm_id = 7, .point = here }, false },
        .{ 0, .{ .source = 'R', .osm_id = 1, .point = here, .street = "Rue Haute", .number = "12A" }, true },
        .{ 0, .{ .source = 'R', .osm_id = 1, .point = here, .street = "Rue Basse", .number = "12a" }, false },
        .{ 0, .{ .source = 'R', .osm_id = 1, .point = away, .street = "Rue Haute", .number = "12a" }, false },
        .{ 1, .{ .point = .init(6.15, 49.65), .name = "Rue Haute" }, true },
        .{ 1, .{ .point = .init(6.15, 49.65), .name = "Rue Haut" }, false },
        .{ 1, .{ .point = away, .name = "Rue Haute" }, false },
        .{ 2, .{ .point = here, .postcode = "1234" }, true },
        .{ 2, .{ .point = here, .postcode = "" }, false },
    }) |check| try testing.expectEqual(check[2], check[1].isRight(cases[check[0]]));

    for ([_][]const u8{
        "{}",
        "[]",
        "{\"q\":\"a\",\"kind\":\"town\",\"name\":\"a\",\"box\":[0,0,1,1]}",
        "{\"q\":\"a\",\"kind\":\"place\",\"box\":[0,0,1,1]}",
        "{\"q\":\"a\",\"kind\":\"place\",\"name\":\"a\",\"box\":[1,0,0,1]}",
        "{\"q\":\"a\",\"kind\":\"place\",\"osm\":[\"X1\"],\"box\":[0,0,1,1]}",
        "{\"q\":\"a\",\"kind\":\"place\",\"osm\":[4],\"box\":[0,0,1,1]}",
    }) |bad| try testing.expectError(error.InvalidGeocodeCase, parseCorpus(a, bad, &line));
    try testing.expectError(error.InvalidJson, parseCorpus(a, "\n{", &line));
    try testing.expectEqual(2, line);
    try testing.expectError(error.EmptyGeocodeCorpus, parseCorpus(a, "\n", &line));
}

test "both APIs are read alike" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const answers = [_]struct { Api, []const u8 }{
        .{
            .photon,
            \\{"type":"FeatureCollection","features":[{"type":"Feature","geometry":{"type":"Point","coordinates":[6.1,49]},
            \\"properties":{"osm_type":"W","osm_id":7,"name":"Bäckerei","street":"Rue Haute","housenumber":"1","postcode":"1234","city":"Stadt"}}]}
        },
        .{
            .nominatim,
            \\[{"osm_type":"way","osm_id":7,"lat":"49.0","lon":"6.1","name":"Bäckerei","display_name":"Bäckerei, 1, Rue Haute",
            \\"address":{"road":"Rue Haute","house_number":"1","postcode":"1234"}}]
        },
    };
    for (answers) |answer| {
        const found = try read(a, answer[0], answer[1]);
        try testing.expectEqual(1, found.len);
        try testing.expectEqual('W', found[0].source);
        try testing.expectEqual(7, found[0].osm_id);
        try testing.expectApproxEqAbs(6.1, found[0].point.lng, 1e-9);
        try testing.expectApproxEqAbs(49, found[0].point.lat, 1e-9);
        for ([_][]const u8{ "Bäckerei", "Rue Haute", "1", "1234" }, [_][]const u8{ found[0].name, found[0].street, found[0].number, found[0].postcode }) |expected, actual|
            try testing.expectEqualStrings(expected, actual);
    }
    try testing.expectError(error.UnexpectedGeocoderAnswer, read(a, .photon, "{}"));
    try testing.expectError(error.UnexpectedGeocoderAnswer, read(a, .nominatim, "{}"));
    try testing.expectError(error.UnexpectedGeocoderAnswer, read(a, .nominatim, "[{}]"));
}

test "a report counts ranks" {
    var tally: Tally = .{};
    tally.add(0, 5, 200);
    tally.add(3, 5, 200);
    tally.add(null, 0, 200);
    tally.add(null, 0, 500);
    try testing.expectEqual(4, tally.asked);
    try testing.expectEqual(1, tally.first);
    try testing.expectEqual(1, tally.three);
    try testing.expectEqual(1, tally.empty);
    try testing.expectEqual(1, tally.refused);
    try testing.expectApproxEqAbs(1.25, tally.reciprocal, 1e-12);
}
