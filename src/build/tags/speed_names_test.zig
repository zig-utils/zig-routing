const std = @import("std");
const osm = @import("../osm.zig");
const build = @import("root.zig");
const CountingAllocator = @import("../../infra/arena.zig").CountingAllocator;

test "limits for lorries can differ by direction" {
    const testing = std.testing;
    var scratch: build.Scratch = .{};
    // General, forward, backward, and what holds each way.
    for ([_]struct { ?[]const u8, ?[]const u8, ?[]const u8, [2]u8 }{
        .{ null, null, null, .{ 0, 0 } },
        .{ "60", null, null, .{ 60, 60 } },
        .{ null, "15", null, .{ 15, 0 } },
        .{ null, null, "10 mph", .{ 0, 16 } },
        .{ "20", "15", "30", .{ 15, 20 } },
    }) |case| {
        var tagged: [4]osm.Tag = undefined;
        tagged[0] = .{ .key = "highway", .value = "residential" };
        var count: usize = 1;
        for ([_]?[]const u8{ case[0], case[1], case[2] }, [_][]const u8{ "maxspeed:hgv", "maxspeed:hgv:forward", "maxspeed:hgv:backward" }) |value, key| {
            tagged[count] = .{ .key = key, .value = value orelse continue };
            count += 1;
        }
        const way = (try build.transformWay(&scratch, @as([]const osm.Tag, tagged[0..count]), .none)).?;
        try testing.expectEqual(case[3], [2]u8{ way.truckSpeed(.forward), way.truckSpeed(.backward) });
    }
}

test "speed and lane tags retain Valhalla's priority and directional flags" {
    const testing = std.testing;
    var scratch: build.Scratch = .{};
    const tagged: []const osm.Tag = &.{
        .{ .key = "highway", .value = "residential" },
        .{ .key = "maxspeed", .value = "90" },
        .{ .key = "maxspeed:advisory", .value = "45 mph" },
        .{ .key = "maxspeed:practical", .value = "41" },
        .{ .key = "maxspeed:forward", .value = "30 mph" },
        .{ .key = "maxspeed:hgv", .value = "200" },
        .{ .key = "lanes", .value = "3" },
        .{ .key = "lanes:forward", .value = "2;3" },
        .{ .key = "lanes:backward", .value = "16" },
        .{ .key = "turn:lanes", .value = "through|right" },
        .{ .key = "turn:lanes:forward", .value = "left|through" },
        .{ .key = "turn:lanes:backward", .value = "right" },
    };
    const way = (try build.transformWay(&scratch, tagged, .none)).?;
    try testing.expectEqual(41, way.speed);
    try testing.expectEqual(90, way.speed_limit);
    try testing.expectEqual(48, way.forward_speed);
    try testing.expectEqual(48, way.backward_speed);
    try testing.expectEqual(140, way.truck_speed);
    try testing.expect(way.flags.tagged_speed and way.flags.forward_tagged_speed and way.flags.backward_tagged_speed);
    try testing.expectEqual(.tagged, way.speedType());
    try testing.expectEqual(3, way.lanes);
    try testing.expectEqual(2, way.forward_lanes);
    try testing.expectEqual(0, way.backward_lanes);
    try testing.expect(way.flags.tagged_lanes and way.flags.forward_tagged_lanes and !way.flags.backward_tagged_lanes);
    try testing.expectEqualStrings("through|right", way.turn_lanes.general.?);
    try testing.expectEqualStrings("left|through", way.turn_lanes.forward.?);
    try testing.expectEqualStrings("right", way.turn_lanes.backward.?);

    const reverse_only: []const osm.Tag = &.{
        .{ .key = "highway", .value = "residential" },
        .{ .key = "oneway", .value = "-1" },
        .{ .key = "maxspeed", .value = "none" },
        .{ .key = "maxspeed:backward", .value = "40" },
    };
    const reverse = (try build.transformWay(&scratch, reverse_only, .none)).?;
    try testing.expectEqual(35, reverse.speed);
    try testing.expectEqual(255, reverse.speed_limit);
    try testing.expectEqual(40, reverse.backward_speed);
    try testing.expectEqual(0, reverse.forward_speed);
    try testing.expect(reverse.flags.oneway_reverse and reverse.flags.backward_tagged_speed and !reverse.flags.forward_tagged_speed);

    const zone: []const osm.Tag = &.{
        .{ .key = "highway", .value = "residential" },
        .{ .key = "maxspeed", .value = "DE:urban" },
    };
    const classified = (try build.transformWay(&scratch, zone, .none)).?;
    try testing.expectEqual(35, classified.speed);
    try testing.expectEqual(0, classified.speed_limit);
    try testing.expectEqual(.classified, classified.speedType());
    try testing.expectEqualStrings("DE:urban", classified.speed_zone.?);

    for ([_][]const u8{ "grade1", "grade2", "grade3", "grade4", "grade5", "unknown" }, [_]u8{ 20, 15, 12, 10, 5, 5 }) |grade, expected| {
        const track: []const osm.Tag = &.{ .{ .key = "highway", .value = "track" }, .{ .key = "tracktype", .value = grade } };
        try testing.expectEqual(expected, (try build.transformWay(&scratch, track, .none)).?.speed);
    }
}

test "build string table joins localized names and refs, stores destination tags and reuses IDs" {
    const testing = std.testing;
    var counting = CountingAllocator.init(testing.allocator);
    var strings = build.names.StringTable.init(counting.allocator());
    defer strings.deinit();
    var scratch: build.Scratch = .{};
    var editable_name: [13]u8 = "Canal Road;A4".*;
    const raw: []const osm.Tag = &.{
        .{ .key = "highway", .value = "primary" },
        .{ .key = "name", .value = &editable_name },
        .{ .key = "name:nl", .value = "Oude Gracht;Gracht" },
        .{ .key = "name:qq", .value = "Unrecognised translation" },
        .{ .key = "alt_name", .value = "Market Road" },
        .{ .key = "official_name", .value = "East Canal Road" },
        .{ .key = "ref", .value = "A4;A5" },
        .{ .key = "int_ref", .value = "E8;A5" },
        .{ .key = "tunnel:name", .value = "Canal Tunnel" },
        .{ .key = "bridge:name", .value = "Canal Bridge" },
        .{ .key = "destination", .value = "Utrecht" },
        .{ .key = "destination:ref", .value = "N430" },
        .{ .key = "destination:street", .value = "Canal Road" },
        .{ .key = "junction:ref", .value = "15a" },
        .{ .key = "turn:lanes", .value = "left|through" },
    };
    const first = (try build.transformIndexedWay(&scratch, &strings, raw, .{}, .none)).?.names;
    try testing.expectEqualStrings("Canal Road;Oude Gracht;Gracht", strings.get(first.name.text).?);
    try testing.expectEqualStrings(";nl;nl", strings.get(first.name.language).?);
    try testing.expectEqual(.empty, first.alt_name.text);
    try testing.expectEqualStrings("East Canal Road", strings.get(first.official_name.text).?);
    try testing.expectEqualStrings("A4;A5;E8", strings.get(first.ref.text).?);
    try testing.expectEqualStrings("E8;A5", strings.get(first.int_ref.text).?);
    try testing.expectEqualStrings("Canal Tunnel", strings.get(first.tunnel_name.text).?);
    try testing.expectEqualStrings("Canal Bridge", strings.get(first.bridge_name).?);
    try testing.expectEqualStrings("Utrecht", strings.get(first.destination.text).?);
    try testing.expectEqualStrings("N430", strings.get(first.destination_ref.text).?);
    try testing.expectEqualStrings("Canal Road", strings.get(first.destination_street.text).?);
    try testing.expectEqualStrings("15a", strings.get(first.junction_ref.text).?);
    try testing.expectEqualStrings("left|through", strings.get(first.turn_lanes_forward).?);
    const prior_calls = counting.calls();
    const again = (try build.transformIndexedWay(&scratch, &strings, raw, .{}, .none)).?.names;
    try testing.expectEqual(first, again);
    try testing.expectEqual(prior_calls, counting.calls());
    const alt = (try build.transformIndexedWay(&scratch, &strings, raw, .{ .allow_alt_name = true }, .none)).?.names;
    try testing.expectEqualStrings("Market Road", strings.get(alt.alt_name.text).?);
    editable_name[0] = 'X';
    try testing.expectEqualStrings("Canal Road;Oude Gracht;Gracht", strings.get(first.name.text).?);
}

test "name normalization preserves unsigned refs, directions and language delimiters" {
    const testing = std.testing;
    var strings = build.names.StringTable.init(testing.allocator);
    defer strings.deinit();
    var scratch: build.Scratch = .{};
    const unnamed: []const osm.Tag = &.{ .{ .key = "highway", .value = "primary" }, .{ .key = "unsigned_ref", .value = "N43" } };
    const ref = (try build.transformIndexedWay(&scratch, &strings, unnamed, .{}, .none)).?.names.ref.text;
    try testing.expectEqualStrings("N43", strings.get(ref).?);

    const multilingual: []const osm.Tag = &.{
        .{ .key = "highway", .value = "primary" },
        .{ .key = "name", .value = "Canal / Straat" },
        .{ .key = "name:en", .value = "Canal / Straat" },
        .{ .key = "ref", .value = "A4;A5" },
        .{ .key = "direction", .value = "North;South" },
    };
    const result = (try build.transformIndexedWay(&scratch, &strings, multilingual, .{ .use_direction_on_ways = true }, .none)).?.names;
    try testing.expectEqualStrings("Canal;Straat;Canal;Straat", strings.get(result.name.text).?);
    try testing.expectEqualStrings(";;en;en", strings.get(result.name.language).?);
    try testing.expectEqualStrings("A4 North;A5 South", strings.get(result.ref.text).?);

    // As in RouteWithStreetnameAndSign_en_USMultiWithNameDash of
    // test/gurka/test_languages.cc (Valhalla 3.9.3).
    const dashed: osm.Tag = .{ .key = "name", .value = "Pamplona South - Airport" };
    const english: osm.Tag = .{ .key = "name:en", .value = dashed.value };
    const french: osm.Tag = .{ .key = "name:fr", .value = "Aéroport" };
    for ([_][]const osm.Tag{ &.{ unnamed[0], dashed, english }, &.{ unnamed[0], dashed, english, french }, &.{ unnamed[0], dashed } }, 0..) |tags, i| {
        const names = (try build.transformIndexedWay(&scratch, &strings, tags, .{ .capture_details = true }, .none)).?.names;
        const base = if (i == 0) "Pamplona South;Airport" else dashed.value;
        try testing.expectEqualStrings(base, names.base_name);
        // The name in its own language is split like the one it equals.
        if (i != 2) try testing.expectEqualStrings(base, for (names.detail_tags) |tag| {
            if (tag.key.language == .en) break tag.text;
        } else "");
    }
}
