//! Whole answers to routes of every costing in many languages.
//!
//! After a change that is meant to change them, write them again with
//! `zig build test-goldens -Dupdate-goldens` and read the difference.
const std = @import("std");
const routing = @import("routing");
const gurka = @import("gurka.zig");
const assemble = @import("assemble.zig");
const testing = std.testing;
const Value = std.json.Value;

const update_path = @import("gurka_options").goldens;

const Case = struct { stops: []const u8, costing: []const u8, language: []const u8, extra: []const u8 = "" };

const cases = [_]Case{
    .{ .stops = "AV", .costing = "auto", .language = "en-US" },
    .{ .stops = "AX", .costing = "auto", .language = "de-DE" },
    .{ .stops = "VA", .costing = "auto", .language = "fr-FR" },
    .{ .stops = "AM", .costing = "truck", .language = "en-US", .extra = ",\"units\":\"miles\"" },
    .{ .stops = "QM", .costing = "pedestrian", .language = "en-US" },
    .{ .stops = "QM", .costing = "pedestrian", .language = "de-DE" },
    .{ .stops = "AV", .costing = "bicycle", .language = "nl-NL" },
    .{ .stops = "VG", .costing = "bicycle", .language = "es-ES" },
    .{ .stops = "MA", .costing = "pedestrian", .language = "it-IT" },
    .{ .stops = "LM", .costing = "auto", .language = "sv-SE" },
    .{ .stops = "ML", .costing = "auto", .language = "da-DK" },
    .{ .stops = "GX", .costing = "motorcycle", .language = "pt-PT" },
    .{ .stops = "HV", .costing = "motor_scooter", .language = "ja-JP" },
    .{ .stops = "AQ", .costing = "pedestrian", .language = "ru-RU" },
    .{ .stops = "VH", .costing = "bus", .language = "pl-PL" },
    .{ .stops = "GV", .costing = "taxi", .language = "cs-CZ" },
    .{ .stops = "AIV", .costing = "auto", .language = "hu-HU" },
    .{ .stops = "AV", .costing = "auto", .language = "en-US", .extra = ",\"format\":\"osrm\",\"banner_instructions\":true,\"voice_instructions\":true" },
    .{ .stops = "VQ", .costing = "pedestrian", .language = "de-DE", .extra = ",\"format\":\"osrm\",\"voice_instructions\":true" },
    .{ .stops = "AX", .costing = "auto", .language = "en-US", .extra = ",\"directions_type\":\"maneuvers\",\"shape_format\":\"geojson\",\"turn_lanes\":true" },
    .{ .stops = "AIV", .costing = "bicycle", .language = "en-US", .extra = ",\"directions_type\":\"none\",\"id\":\"two legs\",\"recostings\":[{\"costing\":\"pedestrian\",\"name\":\"walk\"},{\"costing\":\"auto\",\"name\":\"car\"}]" },
};

test "golden answers of whole routes" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const Tag = gurka.Tag;
    const harbour: []const Tag = &.{ .{ .key = "highway", .value = "primary" }, .{ .key = "name", .value = "Harbour Road" }, .{ .key = "ref", .value = "B 1" } };
    const station: []const Tag = &.{ .{ .key = "highway", .value = "residential" }, .{ .key = "name", .value = "Station Road" } };
    var town: assemble.OsrmTown = undefined;
    try town.startWith(a, try gurka.mapToCoordinatesAt(
        \\          P----Q
        \\          |
        \\A----B----C----D----E----F----W----X
        \\     |    |    |         |
        \\     |    |    |         O
        \\     G----H----I-------J   T----V
        \\          |              S
        \\          |              |
        \\          L--------------M
    , 40, .{ .lng = 13.3, .lat = 52.5 }), &.{
        .{ .label = "ABCD", .tags = harbour },
        .{ .label = "DEF", .tags = harbour ++ &[_]Tag{ .{ .key = "oneway", .value = "yes" }, .{ .key = "lanes", .value = "3" }, .{ .key = "turn:lanes", .value = "through|through|right" } } },
        .{ .label = "FW", .tags = &.{ .{ .key = "highway", .value = "motorway_link" }, .{ .key = "destination", .value = "Leipzig" }, .{ .key = "destination:ref", .value = "A 7" } } },
        .{ .label = "WX", .tags = &.{ .{ .key = "highway", .value = "motorway" }, .{ .key = "ref", .value = "A 7" } } },
        .{ .label = "FO", .tags = &.{ .{ .key = "highway", .value = "secondary" }, .{ .key = "name", .value = "Ring Street" } } },
        .{ .label = "JSTOJ", .tags = &.{ .{ .key = "highway", .value = "secondary" }, .{ .key = "junction", .value = "roundabout" }, .{ .key = "name", .value = "Market Circle" } } },
        .{ .label = "TV", .tags = &.{ .{ .key = "highway", .value = "secondary" }, .{ .key = "name", .value = "Valley Road" }, .{ .key = "cycleway", .value = "lane" } } },
        .{ .label = "SM", .tags = &.{ .{ .key = "highway", .value = "tertiary" }, .{ .key = "name", .value = "Quay Street" } } },
        .{ .label = "BG", .tags = &.{ .{ .key = "highway", .value = "residential" }, .{ .key = "name", .value = "Mill Lane" } } },
        .{ .label = "CH", .tags = &.{ .{ .key = "highway", .value = "secondary" }, .{ .key = "name", .value = "Church Street" } } },
        .{ .label = "DI", .tags = &.{ .{ .key = "highway", .value = "cycleway" }, .{ .key = "foot", .value = "yes" } } },
        .{ .label = "GHIJ", .tags = station },
        .{ .label = "HL", .tags = &.{ .{ .key = "highway", .value = "tertiary" }, .{ .key = "name", .value = "Pier Street" } } },
        .{ .label = "LM", .tags = &.{ .{ .key = "route", .value = "ferry" }, .{ .key = "name", .value = "Bay Ferry" }, .{ .key = "motor_vehicle", .value = "yes" }, .{ .key = "foot", .value = "yes" }, .{ .key = "bicycle", .value = "yes" } } },
        .{ .label = "CP", .tags = &.{.{ .key = "highway", .value = "steps" }} },
        .{ .label = "PQ", .tags = &.{ .{ .key = "highway", .value = "footway" }, .{ .key = "name", .value = "Castle Walk" } } },
    }, &.{.{ .label = "E", .tags = &.{.{ .key = "highway", .value = "traffic_signals" }} }}, &.{}, .{ .scratch_dir = "", .workers = 1, .use_admin_db = false });
    defer town.deinit();

    var written: std.ArrayList(u8) = .empty;
    var known = std.mem.splitScalar(u8, @embedFile("goldens.jsonl"), '\n');
    var differ: usize = 0;
    for (cases) |case| {
        var places: std.ArrayList(u8) = .empty;
        for (case.stops, 0..) |_, i| {
            const point = town.fixture.findNode(case.stops[i..][0..1]).?.location;
            try places.print(a, "{s}{{\"lat\":{d:.6},\"lon\":{d:.6}}}", .{ if (i == 0) "" else ",", point.lat, point.lng });
        }
        const request = try std.fmt.allocPrint(a, "{{\"costing\":\"{s}\",\"language\":\"{s}\",\"locations\":[{s}]{s}}}", .{ case.costing, case.language, places.items, case.extra });
        const answer = (try town.endpoint.send("/route", &.{}, request, 200)).body.items;
        try written.print(a, "{s}\n", .{answer});
        if (update_path.len != 0) continue;
        errdefer std.debug.print("{s}\ngave {s}\n", .{ request, answer });
        const line = known.next() orelse return error.MissingGolden;
        const wanted = try std.json.parseFromSliceLeaky(Value, a, line, .{});
        const found = try std.json.parseFromSliceLeaky(Value, a, try a.dupe(u8, answer), .{});
        var path: std.ArrayList(u8) = .empty;
        if (try same(a, &path, wanted, found)) continue;
        std.debug.print("{s}\ndiffers at {s}\n", .{ request, path.items });
        differ += 1;
    }
    if (update_path.len != 0) return routing.infra.io.writeFile(update_path, written.items);
    try testing.expectEqual(0, differ);
}

/// Whether two answers are the same up to the last digits of a number. If
/// not, `path` leads to the first difference.
fn same(a: std.mem.Allocator, path: *std.ArrayList(u8), wanted: Value, found: Value) !bool {
    const length = path.items.len;
    if (isNumber(wanted) and isNumber(found)) {
        const expected = assemble.number(wanted);
        const actual = assemble.number(found);
        if (@abs(expected - actual) <= 0.0011 + @abs(expected) * 1e-5) return true;
        try path.print(a, ": {d} became {d}", .{ expected, actual });
        return false;
    }
    if (std.meta.activeTag(wanted) != std.meta.activeTag(found)) {
        try path.print(a, ": {t} became {t}", .{ wanted, found });
        return false;
    }
    switch (wanted) {
        .object => |fields| {
            for (fields.keys(), fields.values()) |key, value| {
                try path.print(a, "/{s}", .{key});
                const other = found.object.get(key) orelse {
                    try path.appendSlice(a, " is missing");
                    return false;
                };
                if (!try same(a, path, value, other)) return false;
                path.shrinkRetainingCapacity(length);
            }
            for (found.object.keys()) |key| if (!fields.contains(key)) {
                try path.print(a, "/{s} is new", .{key});
                return false;
            };
        },
        .array => |items| {
            if (items.items.len != found.array.items.len) {
                try path.print(a, " has {d} items instead of {d}", .{ found.array.items.len, items.items.len });
                return false;
            }
            for (items.items, found.array.items, 0..) |value, other, i| {
                try path.print(a, "/{d}", .{i});
                if (!try same(a, path, value, other)) return false;
                path.shrinkRetainingCapacity(length);
            }
        },
        .string => |text| if (!std.mem.eql(u8, text, found.string)) {
            try path.print(a, ": \"{s}\" became \"{s}\"", .{ text, found.string });
            return false;
        },
        .bool => |value| if (value != found.bool) {
            try path.appendSlice(a, " changed");
            return false;
        },
        else => {},
    }
    return true;
}

fn isNumber(value: Value) bool {
    return value == .integer or value == .float;
}
