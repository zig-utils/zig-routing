// Ported from test/gurka/test_loops.cc (Valhalla 3.9.3), with native CSR and split tests.
const std = @import("std");
const routing = @import("routing");
const io = routing.infra.io;
const build = routing.build;
const graph = routing.graph;
const format = graph.format;
const gurka = @import("gurka.zig");
const pbf = @import("pbf.zig");
const testing = std.testing;

/// The order for bundles whose test does not ask for one (-Dtest-order).
pub const test_order = std.meta.stringToEnum(format.OrderingKind, @import("gurka_options").order).?;

const Built = struct {
    parent: io.Directory,
    root: io.Directory,
    name: io.Directory.TempName,
    bundle: graph.reader.Bundle,
    stats: build.assemble.Stats,

    fn assemble(dataset: gurka.Dataset, workers: usize) !Built {
        return assembleWithOptions(dataset, .{ .scratch_dir = "", .workers = workers });
    }

    /// A test that leaves the ordering at its default gets the test order.
    fn assembleWithOptions(dataset: gurka.Dataset, options: build.assemble.Options) !Built {
        var input = options;
        if (std.meta.eql(input.ordering, build.order.Ordering{})) input.ordering.kind = test_order;
        return assembleExactly(dataset, input);
    }

    /// Build with exactly these options, for tests that depend on the order.
    fn assembleExactly(dataset: gurka.Dataset, options: build.assemble.Options) !Built {
        const parent = try io.Directory.open(".");
        errdefer parent.close();
        const root = try parent.temporaryChild();
        errdefer {
            root.dir.close();
            parent.deleteDir(&root.name) catch {};
        }
        var path: [80]u8 = undefined;
        const output = try std.fmt.bufPrint(&path, "{s}/bundle", .{root.name});
        var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
        defer scratch.deinit();
        const file = try io.File.temporary(&root.name);
        defer file.close();
        try file.pwriteAll(try pbf.encode(scratch.allocator(), dataset), 0);
        var writer = try format.BundleWriter.init(output, @splat(42), .none);
        defer writer.deinit();
        var input = options;
        input.scratch_dir = &root.name;
        const stats = try build.assemble.build(testing.allocator, try build.pbf.file.Stream.init(file), &writer, input);
        try writer.commit();
        errdefer deleteBundle(root.dir);
        const bundle = try graph.reader.Bundle.open(output);
        return .{ .parent = parent, .root = root.dir, .name = root.name, .bundle = bundle, .stats = stats };
    }

    fn deinit(self: *Built) void {
        self.bundle.close();
        deleteBundle(self.root);
        self.root.close();
        self.parent.deleteDir(&self.name) catch {};
        self.parent.close();
    }
};

fn deleteBundle(root: io.Directory) void {
    const dir = root.child("bundle") catch return;
    for (std.enums.values(format.SectionKind)) |kind| dir.deleteFile(kind.filename()) catch {};
    dir.close();
    root.deleteDir("bundle") catch {};
}

fn at(view: *const graph.reader.View, point: format.Coordinate) !format.NodeId {
    for (view.coordinates.?, 0..) |candidate, i| {
        if (std.meta.eql(candidate, point)) return @fromBackingInt(@as(u32, @intCast(i)));
    }
    return error.MissingTestNode;
}

fn checkOpposites(view: *const graph.reader.View, directed_edges: usize) !void {
    try testing.expectEqual(directed_edges, view.edges.len);
    try view.verify(.none, null);
    try build.assemble.validate(view.first_edge, view.edges, view.coordinates.?, view.classes.?, .none);
    for (0..view.edges.len) |i| {
        const id: format.EdgeId = @fromBackingInt(@as(u32, @intCast(i)));
        try testing.expectEqual(id, try view.oppEdge(try view.oppEdge(id)));
    }
}

test "explicit internal-intersection tags survive builds with inference disabled" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("A---B", 20), &.{
        .{ .label = "AB", .tags = &.{ .{ .key = "highway", .value = "primary" }, .{ .key = "internal_intersection", .value = "true" } } },
    }, &.{}, &.{});
    for ([_]bool{ false, true }) |infer| {
        var built = try Built.assembleWithOptions(fixture.osm, .{ .scratch_dir = "", .workers = 1, .infer_internal_intersections = infer });
        defer built.deinit();
        const view = &built.bundle.view;
        const edge = try view.edge(try directedBetween(view, &fixture, "A", "B"));
        try testing.expectEqual(!infer, (try view.class(edge.cls.class_id)).flags.internal);
    }
}

// Ported from the opposing edge pass in src/mjolnir/graphvalidator.cc.
test "a road that is internal in one direction is internal in the other" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const oneway: gurka.Tags = &.{ .{ .key = "highway", .value = "primary" }, .{ .key = "oneway", .value = "yes" } };
    const crossing: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
    // Only the direction from B to E meets a one-way road at both ends: no
    // one-way road leaves B.
    const fixture = try gurka.Map.init(arena.allocator(), try gurka.mapToCoordinates("D---E---F\n    |\nA---B\n    |\n    G", 10), &.{
        .{ .label = "FED", .tags = oneway },
        .{ .label = "AB", .tags = oneway },
        .{ .label = "EB", .tags = crossing },
        .{ .label = "BG", .tags = crossing },
    }, &.{}, &.{});
    var built = try Built.assembleWithOptions(fixture.osm, .{ .scratch_dir = "", .workers = 1 });
    defer built.deinit();
    const view = &built.bundle.view;
    for ([_][2][]const u8{ .{ "B", "E" }, .{ "E", "B" } }) |pair| {
        const edge = try view.edge(try directedBetween(view, &fixture, pair[0], pair[1]));
        try testing.expect((try view.class(edge.cls.class_id)).flags.internal);
    }
    const outside = try view.edge(try directedBetween(view, &fixture, "B", "G"));
    try testing.expect(!(try view.class(outside.cls.class_id)).flags.internal);
}

test "valhalla loop fixtures retain edge counts and opposing involution" {
    const motorway: gurka.Tags = &.{.{ .key = "highway", .value = "motorway" }};
    const cases = [_]struct { map: []const u8, way: []const u8, directed: usize }{
        .{ .map = "A-----B", .way = "ABA", .directed = 2 },
        .{ .map = "A--B--C--D--E", .way = "ABCDEDCBA", .directed = 8 },
        .{ .map = "  C----D\nA-B    |\n  F----E", .way = "ABCDEFBA", .directed = 6 },
        .{ .map = "F--E\n    \\\n     C---D\n    /\nA--B", .way = "ABCDCEF", .directed = 6 },
        .{ .map = "K--J         I----H\n     C--D--E       |\nA--B         F----G", .way = "ABCDEFGHIEDCJK", .directed = 12 },
        .{ .map = "        J----I\nA--B--C        F--G--H\n        D----E", .way = "ABCDEFGHGFIJC", .directed = 10 },
        .{ .map = "        H----G\nA--B--C--------D--E--F", .way = "ABCDEFEDGHC", .directed = 10 },
        .{ .map = "        C----D\nA-----B--------E\n        G----F", .way = "ABCDEFGBE", .directed = 10 },
        .{ .map = "  B   F\nA   C   E\n  G   D", .way = "ABCDEFCGA", .directed = 8 },
        .{ .map = "        F----G\nE--D--C---B----A\n     I-------H", .way = "ABCDEDCFGAHID", .directed = 12 },
    };
    for (cases) |case| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const fixture = try gurka.Map.init(arena.allocator(), try gurka.mapToCoordinates(case.map, 10), &.{
            .{ .label = case.way, .tags = motorway },
        }, &.{}, &.{});
        var result = try Built.assemble(fixture.osm, 1);
        defer result.deinit();
        try checkOpposites(&result.bundle.view, case.directed);
    }
}

test "stable road keys distinguish repeated endpoints by source segment order" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("    C   D   E\nA---------------B---F", 20), &.{
        .{ .label = "ACBDAEBF", .tags = &.{.{ .key = "highway", .value = "residential" }} },
    }, &.{}, &.{});
    var result = try Built.assemble(fixture.osm, 2);
    defer result.deinit();
    const view = &result.bundle.view;
    const keys = view.edge_key_index.?;
    const refs = fixture.osm.ways[0].refs;
    const way_id = fixture.osm.ways[0].id;
    for (0..2) |occurrence| {
        const key: graph.edge_keys.Key = .{
            .way_id = way_id,
            .begin_node = refs[0],
            .end_node = refs[2],
            .flags = .{ .occurrence = @intCast(occurrence) },
        };
        const edge = (try keys.find(key)) orelse return error.MissingRepeatedEdge;
        const path = try view.shape(edge, a);
        const intermediate = fixture.findNode(if (occurrence == 0) "C" else "E").?.location.toFixed();
        try testing.expectEqualDeep(intermediate, path[1]);
        const reverse = try keys.key(try view.oppEdge(edge));
        try testing.expectEqualDeep(graph.edge_keys.Key{
            .way_id = way_id,
            .begin_node = key.end_node,
            .end_node = key.begin_node,
            .flags = .{ .reversed = true, .occurrence = @intCast(occurrence) },
        }, reverse);
    }
}

test "assemble directs speed and access and preserves node attributes and coordinates" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
    const fixture = try gurka.Map.init(arena.allocator(), try gurka.mapToCoordinates("A---B---C\n    |\n    D", 20), &.{
        .{ .label = "AB", .tags = &.{
            .{ .key = "highway", .value = "residential" },
            .{ .key = "maxspeed:forward", .value = "45" },
            .{ .key = "maxspeed:backward", .value = "25" },
            .{ .key = "maxspeed:hgv", .value = "20" },
            .{ .key = "maxspeed:hgv:backward", .value = "15" },
            .{ .key = "oneway", .value = "yes" },
        } },
        .{ .label = "BC", .tags = road },
        .{ .label = "BD", .tags = road },
    }, &.{.{ .label = "B", .tags = &.{
        .{ .key = "barrier", .value = "gate" },
        .{ .key = "highway", .value = "traffic_signals" },
        .{ .key = "bicycle", .value = "no" },
    } }}, &.{});
    var result = try Built.assemble(fixture.osm, 4);
    defer result.deinit();
    const view = &result.bundle.view;
    try checkOpposites(view, 6);
    const a = try at(view, fixture.findNode("A").?.location.toFixed());
    const b = try at(view, fixture.findNode("B").?.location.toFixed());
    try testing.expectEqual(4, view.nodes.len);
    try testing.expectEqual(3, (try view.outEdges(b)).len);
    const attrs = (try view.node(b)).attr;
    try testing.expectEqual(@backingInt(graph.constants.NodeType.gate), attrs.type);
    try testing.expectEqual(1, attrs.signal);
    try testing.expect(!(@as(graph.constants.AccessMask, @bitCast(attrs.access))).bicycle);
    try testing.expectEqual(fixture.findNode("B").?.location.toFixed(), try view.coordinate(b));

    const edge_id: format.EdgeId = @fromBackingInt((try view.outEdgeRange(a)).first);
    const edge = try view.edge(edge_id);
    const reverse = try view.edge(try view.oppEdge(edge_id));
    try testing.expectEqual(@backingInt(b), edge.head);
    try testing.expectEqual(@backingInt(a), reverse.head);
    try testing.expectEqualSlices(u8, &.{ 45, 0, 0, 20 }, &edge.speed);
    try testing.expectEqualSlices(u8, &.{ 25, 0, 0, 15 }, &reverse.speed);
    try testing.expect((try view.class(edge.cls.class_id)).forwardAccess().auto);
    try testing.expect(!(try view.class(reverse.cls.class_id)).forwardAccess().auto);
}

test "duration sets a ferry's speed across all segments of its OSM way" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const fixture = try gurka.Map.init(arena.allocator(), try gurka.mapToCoordinates("A---B---C\n    |\n    D", 250), &.{
        .{ .label = "ABC", .tags = &.{ .{ .key = "route", .value = "ferry" }, .{ .key = "duration", .value = "00:03:07" } } },
        .{ .label = "BD", .tags = &.{.{ .key = "highway", .value = "residential" }} },
    }, &.{}, &.{});
    var result = try Built.assemble(fixture.osm, 4);
    defer result.deinit();
    const view = &result.bundle.view;
    try checkOpposites(view, 6);
    const a = fixture.findNode("A").?.location.toFixed().toPoint();
    const b = fixture.findNode("B").?.location.toFixed().toPoint();
    const c = fixture.findNode("C").?.location.toFixed().toPoint();
    const expected: u8 = @intFromFloat((a.distance(b) + b.distance(c)) * 3.6 / 187);
    try testing.expect(expected > 20);
    var ferry_edges: usize = 0;
    for (view.edges) |edge| {
        const class = try view.class(edge.cls.class_id);
        if (class.category.use != @backingInt(graph.constants.Use.ferry)) continue;
        try testing.expectEqual(expected, edge.speed[0]);
        try testing.expect(!class.flags.tagged_speed);
        ferry_edges += 1;
    }
    try testing.expectEqual(4, ferry_edges);
}

// Ported from test/gurka/test_config_speed.cc (DefaultSpeedConfig and AdminFallback).
test "configured link speeds use directed signs and the destination admin" {
    const table =
        \\{"way":[26,26,26,26,26,26,26,26],"link_exiting":[77,76,75,74,73],"link_turning":[51,50,49,48,47],
        \\"roundabout":[20,20,20,20,20,20,20,20],"driveway":10,"alley":11,"parking_aisle":12,"drive-through":13}
    ;
    const config = "[{\"iso3166-1\":\"JP\",\"rural\":" ++ table ++
        ",\"suburban\":" ++ table ++ ",\"urban\":" ++ table ++ "}]";
    var rules = try build.speeds.Config.parse(testing.allocator, config, .none);
    defer rules.deinit(testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const fixture = try @import("examples.zig").signs(arena.allocator());
    var result = try Built.assembleWithOptions(fixture.osm, .{
        .scratch_dir = "",
        .workers = 4,
        .speed_rules = &rules,
        .reclassify_links = false,
    });
    defer result.deinit();
    const view = &result.bundle.view;
    const ramp = try directedBetween(view, &fixture, "B", "J");
    try testing.expectEqual(95, (try view.coldRecord(ramp)).speedLimit());
    const cases = [_]struct { from: []const u8, to: []const u8, speed: u8, signed: bool }{
        .{ .from = "B", .to = "J", .speed = 77, .signed = true },
        .{ .from = "J", .to = "B", .speed = 51, .signed = false },
        .{ .from = "C", .to = "E", .speed = 77, .signed = true },
        .{ .from = "G", .to = "H", .speed = 26, .signed = true },
        .{ .from = "A", .to = "B", .speed = 26, .signed = false },
    };
    for (cases) |case| {
        const id = try directedBetween(view, &fixture, case.from, case.to);
        const edge = try view.edge(id);
        try testing.expectEqual(case.signed, try graph.signs.hasSigns(view, id));
        try testing.expectEqual(case.speed, edge.speed[0]);
        try testing.expect(!(try view.class(edge.cls.class_id)).flags.tagged_speed);
        try testing.expectEqualStrings("JP", (try view.nodeAdmin(@fromBackingInt(edge.head))).country_iso);
    }
}

test "country and state speed rules follow the destination across the same way" {
    const table =
        \\{"way":[39,39,39,39,39,39,39,39],"link_exiting":[null,null,null,null,null],"link_turning":[null,null,null,null,null],
        \\"roundabout":[null,null,null,null,null,null,null,null],"driveway":null,"alley":null,"parking_aisle":null,"drive-through":null}
    ;
    const state =
        \\{"way":[63,63,63,63,63,63,63,63],"link_exiting":[null,null,null,null,null],"link_turning":[null,null,null,null,null],
        \\"roundabout":[null,null,null,null,null,null,null,null],"driveway":null,"alley":null,"parking_aisle":null,"drive-through":null}
    ;
    const country =
        \\{"way":[48,48,48,48,48,48,48,48],"link_exiting":[null,null,null,null,null],"link_turning":[null,null,null,null,null],
        \\"roundabout":[null,null,null,null,null,null,null,null],"driveway":null,"alley":null,"parking_aisle":null,"drive-through":null}
    ;
    const config = "[{\"rural\":" ++ table ++ ",\"suburban\":" ++ table ++ ",\"urban\":" ++ table ++
        "},{\"iso3166-1\":\"NL\",\"iso3166-2\":\"TST\",\"rural\":" ++ state ++
        ",\"suburban\":" ++ state ++ ",\"urban\":" ++ state ++
        "},{\"iso3166-1\":\"BE\",\"rural\":" ++ country ++ ",\"suburban\":" ++ country ++ ",\"urban\":" ++ country ++ "}]";
    var rules = try build.speeds.Config.parse(testing.allocator, config, .none);
    defer rules.deinit(testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const fixture = try @import("examples.zig").countryAccess(arena.allocator());
    var built = try Built.assembleWithOptions(fixture.osm, .{ .scratch_dir = "", .speed_rules = &rules, .workers = 4 });
    defer built.deinit();
    const view = &built.bundle.view;
    const toward_country = try directedBetween(view, &fixture, "R", "S");
    const toward_state = try view.oppEdge(toward_country);
    try testing.expectEqual(48, (try view.edge(toward_country)).speed[0]);
    try testing.expectEqual(63, (try view.edge(toward_state)).speed[0]);
    const fallback = try directedBetween(view, &fixture, "W", "X");
    try testing.expectEqual(39, (try view.edge(fallback)).speed[0]);
}

test "assembled turn rows use opposing locals, shared names and class-based stops" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const fixture = try gurka.Map.init(arena.allocator(), try gurka.mapToCoordinates("    D\n    |\nA---B---C\n    |\n    E", 20), &.{
        .{ .label = "AB", .tags = &.{
            .{ .key = "highway", .value = "primary" },
            .{ .key = "name", .value = "Main;Old Main" },
        } },
        .{ .label = "BC", .tags = &.{
            .{ .key = "highway", .value = "primary" },
            .{ .key = "name", .value = "Old Main" },
        } },
        .{ .label = "BD", .tags = &.{.{ .key = "highway", .value = "residential" }} },
        .{ .label = "BE", .tags = &.{.{ .key = "highway", .value = "residential" }} },
    }, &.{.{ .label = "B", .tags = &.{.{ .key = "highway", .value = "traffic_signals" }} }}, &.{});

    var result = try Built.assembleWithOptions(fixture.osm, .{ .scratch_dir = "", .workers = 4, .drive_side = .right });
    defer result.deinit();
    const view = &result.bundle.view;
    try checkOpposites(view, 8);
    const a = try at(view, fixture.findNode("A").?.location.toFixed());
    const b = try at(view, fixture.findNode("B").?.location.toFixed());
    const ab: format.EdgeId = @fromBackingInt((try view.outEdgeRange(a)).first);
    const row = try view.turnRow(b, (try view.edge(ab)).cls.opp_local);
    // Reverse (3, same name), straight (0, shared name), left (5), right (3).
    for ([_][]const u8{ "A", "C", "D", "E" }, [_]u8{ 0x5c, 0x40, 0x2e, 0x1a }) |label, expected| {
        const target = try at(view, fixture.findNode(label).?.location.toFixed());
        for (try view.outEdges(b)) |edge| {
            if (edge.head != @backingInt(target)) continue;
            try testing.expectEqual(expected, row[edge.cls.local]);
            break;
        } else return error.MissingTestEdge;
    }
    try testing.expectEqualSlices(u8, &.{0x44}, try view.turnRow(a, 0));
    const c = try at(view, fixture.findNode("C").?.location.toFixed());
    try testing.expectEqual((try view.node(a)).turn_off, (try view.node(c)).turn_off);
    const bd = try directedBetween(view, &fixture, "B", "D");
    const Turn = routing.costing.auto.Turn;
    const stored = try Turn.read(view, b, ab, bd, testing.allocator, .none);
    var old_bundle = view.*;
    old_bundle.headings = null;
    try testing.expectEqualDeep(stored, try Turn.read(&old_bundle, b, ab, bd, testing.allocator, .none));
}

test "cold records share names and round trip exact E7 shapes in either direction" {
    const points: [4]format.Coordinate = .{
        .{ .lng = 10000117, .lat = 10000220 },
        .{ .lng = 10000488, .lat = 10000673 },
        .{ .lng = 10000901, .lat = 10000234 },
        .{ .lng = 10001903, .lat = 10000613 },
    };
    var nodes: [points.len]gurka.OsmNode = undefined;
    for (points, &nodes, 1..) |point, *node, id| {
        node.* = .{ .id = @intCast(id), .label = "", .location = point.toPoint(), .tags = &.{} };
    }
    const way_id: i64 = 0x1_0123_4567;
    const ways: []const gurka.OsmWay = &.{
        .{ .id = way_id, .label = "ABC", .refs = &.{ 1, 2, 3 }, .tags = &.{
            .{ .key = "highway", .value = "secondary" },
            .{ .key = "name", .value = "Main;Old Main" },
            .{ .key = "ref", .value = "L 17" },
            .{ .key = "maxspeed", .value = "35" },
        } },
        .{ .id = way_id + 1, .label = "CD", .refs = &.{ 3, 4 }, .tags = &.{
            .{ .key = "highway", .value = "secondary" },
            .{ .key = "name", .value = "Main" },
        } },
    };
    var result = try Built.assemble(.{ .nodes = &nodes, .ways = ways, .relations = &.{} }, 4);
    defer result.deinit();
    const view = &result.bundle.view;
    try checkOpposites(view, 4);
    const a = try at(view, points[0]);
    const c = try at(view, points[2]);
    const d = try at(view, points[3]);
    const ac: format.EdgeId = @fromBackingInt((try view.outEdgeRange(a)).first);
    const ca = try view.oppEdge(ac);
    const dc: format.EdgeId = @fromBackingInt((try view.outEdgeRange(d)).first);
    try testing.expectEqual(@backingInt(c), (try view.edge(dc)).head);
    try testing.expectEqual(2, view.cold_data.?.header.record_count);
    try testing.expectEqual(3, view.cold_data.?.header.name_count);
    try testing.expect(!result.stats.elevation.dem_configured);
    try testing.expectEqual(2, result.stats.elevation.total_edges);
    try testing.expectEqual(6, (try view.edge(ac)).geom.grade);
    try testing.expectEqual(format.Slopes.flat, try view.edgeSlopes(ac));
    try testing.expectEqual(graph.cold.no_elevation, (try view.coldRecord(ac)).meanElevation());
    try testing.expectEqual(@as(u64, @intCast(way_id)), try view.wayId(ac));
    try testing.expectEqual(try view.wayId(ac), try view.wayId(ca));
    try testing.expectEqual(35, (try view.coldRecord(ca)).speedLimit());
    const names = try view.names(ac);
    try testing.expectEqual(3, names.count());
    try testing.expectEqualStrings("Main", (try names.at(0)).text);
    try testing.expectEqualStrings("Old Main", (try names.at(1)).text);
    const ref = try names.at(2);
    try testing.expectEqualStrings("L 17", ref.text);
    try testing.expect(ref.route);
    try testing.expectEqual((try names.at(0)).text.ptr, (try (try view.names(dc)).at(0)).text.ptr);
    const forward = try view.shape(ac, testing.allocator);
    defer testing.allocator.free(forward);
    const backward = try view.shape(ca, testing.allocator);
    defer testing.allocator.free(backward);
    try testing.expectEqualSlices(format.Coordinate, points[0..3], forward);
    try testing.expectEqualSlices(format.Coordinate, &.{ points[2], points[1], points[0] }, backward);
}

test "high-degree node aliases reserve both directions and preserve connectivity" {
    const leaves = 63;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const nodes = try a.alloc(gurka.OsmNode, leaves + 1);
    const ways = try a.alloc(gurka.OsmWay, leaves);
    nodes[0] = .{ .id = 1, .label = "", .location = .{ .lat = 0, .lng = 0 }, .tags = &.{} };
    for (ways, 0..) |*way, i| {
        const node = &nodes[i + 1];
        node.* = .{
            .id = @intCast(i + 2),
            .label = "",
            .location = .{ .lat = 0, .lng = @as(f64, @floatFromInt(i + 1)) * 0.001 },
            .tags = &.{},
        };
        way.* = .{
            .id = @intCast(i + 1),
            .label = "",
            .refs = try a.dupe(i64, &.{ 1, node.id }),
            .tags = &.{.{ .key = "highway", .value = "residential" }},
        };
    }
    var result = try Built.assemble(.{ .nodes = nodes, .ways = ways, .relations = &.{} }, 4);
    defer result.deinit();
    const view = &result.bundle.view;
    try checkOpposites(view, 2 * leaves + 4);
    const keys = view.edge_key_index.?;
    try testing.expectEqual(1, result.stats.split_nodes);
    try testing.expectEqual(2, result.stats.connectors);
    try testing.expectEqual(leaves + 3, view.nodes.len);
    try testing.expectEqual(leaves + 2, view.cold_data.?.header.record_count);
    var aliases: usize = 0;
    var real: usize = 0;
    var connectors: usize = 0;
    for (view.coordinates.?, 0..) |point, i| {
        if (point.lat != 0 or point.lng != 0) continue;
        aliases += 1;
        const id: format.NodeId = @fromBackingInt(@as(u32, @intCast(i)));
        const outgoing = try view.outEdges(id);
        try testing.expect(outgoing.len <= 32);
        for (outgoing) |edge| {
            const alias = (try view.class(edge.cls.class_id)).flags.node_connector;
            try testing.expectEqual(alias, edge.geom.len_m == 0);
            if (alias) {
                connectors += 1;
                const directed: format.EdgeId = @fromBackingInt((try view.outEdgeRange(id)).first + edge.cls.local);
                const key = try keys.key(directed);
                const opposite = try keys.key(try view.oppEdge(directed));
                try testing.expectEqual(.node_connector, key.flags.kind);
                try testing.expectEqual(1, key.begin_node);
                try testing.expectEqual(1, key.end_node);
                try testing.expectEqual(key.flags.occurrence, opposite.flags.occurrence);
                try testing.expect(key.flags.reversed != opposite.flags.reversed);
                for (try view.turnRow(id, edge.cls.local)) |entry| {
                    try testing.expectEqual(build.turns.encode(.straight, 0, true), entry);
                }
            } else real += 1;
        }
    }
    try testing.expectEqual(3, aliases);
    try testing.expectEqual(leaves, real);
    try testing.expectEqual(4, connectors);
    const snap = routing.snap.candidates;
    const access: snap.Access = .{ .mask = .{ .auto = true } };
    const correlated = try snap.search(view, a, .{ .lat = 0, .lng = 0 }, .{}, access, .none);
    try testing.expectEqual(2 * leaves, correlated.edges.len);
    for (correlated.edges) |edge| try testing.expect(edge.node != .none);
    var finder: routing.snap.reach.Finder = .{ .view = view, .arena = a, .limit = 100, .deadline = .none };
    const reach = try finder.counts(correlated.edges[0].id, access);
    try testing.expectEqual(leaves + 1, reach.outbound);
    try testing.expectEqual(leaves + 1, reach.inbound);
}

test "enhancer marks dead-end approaches and directed not-thru branches" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const main: gurka.Tags = &.{.{ .key = "highway", .value = "primary" }};
    const local: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
    const layout = try gurka.mapToCoordinatesAt("A---B---C---D\n    |\n    E---F", 25, .{ .lng = 9.6, .lat = 47.1 });
    const fixture = try gurka.Map.init(arena.allocator(), layout, &.{
        .{ .label = "AB", .tags = main },
        .{ .label = "BC", .tags = main },
        .{ .label = "CD", .tags = main },
        .{ .label = "BE", .tags = local },
        .{ .label = "EF", .tags = local },
    }, &.{}, &.{});
    var result = try Built.assemble(fixture.osm, 4);
    defer result.deinit();
    const view = &result.bundle.view;
    const b = try at(view, fixture.findNode("B").?.location.toFixed());
    const e = try at(view, fixture.findNode("E").?.location.toFixed());
    const f = try at(view, fixture.findNode("F").?.location.toFixed());
    try testing.expectEqual(graph.constants.IntersectionType.regular, (try view.node(b)).attr.intersection);
    try testing.expectEqual(graph.constants.IntersectionType.false_intersection, (try view.node(e)).attr.intersection);
    try testing.expectEqual(graph.constants.IntersectionType.dead_end, (try view.node(f)).attr.intersection);

    const cases = [_]struct { tail: format.NodeId, head: format.NodeId, not_thru: bool, dead_end: bool }{
        .{ .tail = b, .head = e, .not_thru = true, .dead_end = false },
        .{ .tail = e, .head = b, .not_thru = false, .dead_end = false },
        .{ .tail = e, .head = f, .not_thru = true, .dead_end = true },
        .{ .tail = f, .head = e, .not_thru = false, .dead_end = false },
    };
    for (cases) |case| {
        for (try view.outEdges(case.tail)) |edge| {
            if (edge.head != @backingInt(case.head)) continue;
            const class = try view.class(edge.cls.class_id);
            try testing.expectEqual(case.not_thru, class.flags.not_thru);
            try testing.expectEqual(case.dead_end, class.flags.dead_end);
            const tail_density = (try view.node(case.tail)).attr.density;
            const head_density = (try view.node(case.head)).attr.density;
            try testing.expectEqual((@as(u8, tail_density) + head_density) / 2, class.category.density);
            break;
        } else return error.MissingTestEdge;
    }
}

test "enhancer recognizes a motorway-link fork and resolves node driving side" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const link: gurka.Tags = &.{
        .{ .key = "highway", .value = "motorway_link" },
        .{ .key = "oneway", .value = "yes" },
    };
    const fixture = try gurka.Map.init(arena.allocator(), try gurka.mapToCoordinates("A---B---C\n    |\n    D", 30), &.{
        .{ .label = "AB", .tags = link },
        .{ .label = "BC", .tags = link },
        .{ .label = "BD", .tags = link },
    }, &.{}, &.{});
    const junction = fixture.findNode("B").?.location.toFixed();
    const Hook = struct {
        fn driveSide(context: *const anyopaque, point: format.Coordinate) ?build.edge_class.DriveSide {
            const left: *const format.Coordinate = @ptrCast(@alignCast(context));
            return if (std.meta.eql(left.*, point)) .left else null;
        }
    };
    var result = try Built.assembleWithOptions(fixture.osm, .{
        .scratch_dir = "",
        .workers = 2,
        .drive_side = .right,
        .admin_drive_side = .{ .context = &junction, .resolve = Hook.driveSide },
    });
    defer result.deinit();
    const view = &result.bundle.view;
    const b = try at(view, junction);
    const a = try at(view, fixture.findNode("A").?.location.toFixed());
    try testing.expectEqual(graph.constants.IntersectionType.fork, (try view.node(b)).attr.intersection);
    try testing.expect((try view.node(b)).attr.drive_on_left);
    try testing.expect(!(try view.node(a)).attr.drive_on_left);
}

test "cul-de-sac loop classification counts only contacts with other roads" {
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
    const cycleway: gurka.Tags = &.{.{ .key = "highway", .value = "cycleway" }};
    for ([_]bool{ false, true }) |second_road| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const layout = try gurka.mapToCoordinatesAt("A---B---C---D\n    |   |\n    E---F", 25, .{ .lng = 9.6, .lat = 47.1 });
        const fixture = try gurka.Map.init(arena.allocator(), layout, &.{
            .{ .label = "AB", .tags = road },
            .{ .label = "BCFEB", .tags = road },
            .{ .label = "CD", .tags = if (second_road) road else cycleway },
        }, &.{}, &.{});
        var result = try Built.assemble(fixture.osm, 1);
        defer result.deinit();
        const view = &result.bundle.view;
        const loop_id: u64 = @intCast(fixture.findWay("BCFEB").?.id);
        const expected: graph.constants.Use = if (second_road) .road else .culdesac;
        var count: usize = 0;
        for (view.edges, 0..) |edge, i| {
            const id: format.EdgeId = @fromBackingInt(@as(u32, @intCast(i)));
            if (try view.wayId(id) != loop_id) continue;
            count += 1;
            try testing.expectEqual(@backingInt(expected), (try view.class(edge.cls.class_id)).category.use);
        }
        try testing.expect(count >= 4);
    }
}

test "mapped spatial index covers the curve and enumerates occupied cells by distance" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const layout = try gurka.mapToCoordinatesAt("A-----B\n      |\n      |\n      C", 260, .{ .lng = 9.6, .lat = 47.1 });
    const fixture = try gurka.Map.init(gpa, layout, &.{
        .{ .label = "ABC", .tags = &.{.{ .key = "highway", .value = "residential" }} },
    }, &.{}, &.{});
    var result = try Built.assemble(fixture.osm, 4);
    defer result.deinit();
    const view = &result.bundle.view;
    const spatial = view.spatial_index.?;
    const geo = routing.geo;
    const representative: format.EdgeId = @fromBackingInt(@as(u32, 0));
    const shape = try view.shape(representative, gpa);
    try testing.expectEqual(3, shape.len);
    for (shape[0..2], shape[1..3]) |previous, point| {
        const a = previous.toPoint();
        const b = point.toPoint();
        const along = try spatial.cellsAlong(gpa, a, b, .none);
        try testing.expect(along.len >= 2);
        for (0..257) |sample| {
            const t = @as(f64, @floatFromInt(sample)) / 256;
            const p: geo.PointLL = .{ .lng = a.lng + (b.lng - a.lng) * t, .lat = a.lat + (b.lat - a.lat) * t };
            const cell = (try spatial.lookup(geo.grid.snapCell(p))) orelse return error.MissingTestCell;
            var edges = cell.edges();
            try testing.expectEqual(@as(?format.EdgeId, representative), try edges.next());
            try testing.expectEqual(null, try edges.next());
        }
    }

    var rings = try spatial.rings(gpa, shape[1].toPoint(), 2500, .none);
    defer rings.deinit();
    var count: usize = 0;
    var previous: f64 = 0;
    while (rings.next()) |hit| {
        try testing.expect(hit.distance >= previous);
        try testing.expect(hit.distance <= 2500);
        previous = hit.distance;
        count += 1;
    }
    try testing.expectEqual(spatial.directory.len, count);
}

test "Hilbert and encounter bundles preserve the graph and the same shortest route" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const layout = try gurka.mapToCoordinatesAt("A---B-------C\n|           |\n|           |\nD-----------E", 115, .{ .lng = 9.6, .lat = 47.1 });
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
    const fixture = try gurka.Map.init(gpa, layout, &.{
        .{ .label = "DE", .tags = road },
        .{ .label = "CE", .tags = road },
        .{ .label = "BC", .tags = road },
        .{ .label = "AD", .tags = road },
        .{ .label = "AB", .tags = road },
    }, &.{}, &.{});
    var original = try Built.assembleWithOptions(fixture.osm, .{ .scratch_dir = "", .workers = 1, .ordering = .{ .kind = .encounter } });
    defer original.deinit();
    var reordered = try Built.assembleExactly(fixture.osm, .{ .scratch_dir = "", .workers = 4 });
    defer reordered.deinit();
    const before = &original.bundle.view;
    const after = &reordered.bundle.view;
    try checkOpposites(before, 10);
    try checkOpposites(after, 10);
    try testing.expectEqual(format.OrderingKind.encounter, before.metadata.?[0].ordering().?);
    try testing.expectEqual(format.OrderingKind.hilbert, after.metadata.?[0].ordering().?);
    try testing.expect(before.metadata.?[0].order_hash != after.metadata.?[0].order_hash);
    try expectSameGraph(gpa, before, after);
    const start = fixture.findNode("B").?.location.toFixed();
    const end = fixture.findNode("E").?.location.toFixed();
    const route1 = try fixtureRoute(gpa, before, try at(before, start), try at(before, end));
    const route2 = try fixtureRoute(gpa, after, try at(after, start), try at(after, end));
    try testing.expectEqualSlices(u64, route1, route2);
    try testing.expectEqualSlices(u64, &.{
        @intCast(fixture.findWay("BC").?.id), @intCast(fixture.findWay("CE").?.id),
    }, route2);
}

/// Both bundles hold the same graph up to node and edge renumbering: every
/// node, its out edges in local order, their heads, attributes, turn rows,
/// way IDs and shapes. Nodes are matched by coordinate, so no two may share one.
fn expectSameGraph(gpa: std.mem.Allocator, before: *const graph.reader.View, after: *const graph.reader.View) !void {
    try testing.expectEqual(before.nodes.len, after.nodes.len);
    try testing.expectEqual(before.edges.len, after.edges.len);
    for (before.coordinates.?, 0..) |point, i| {
        const old: format.NodeId = @fromBackingInt(@as(u32, @intCast(i)));
        const new = try at(after, point);
        try testing.expectEqual((try before.node(old)).attr, (try after.node(new)).attr);
        const a = try before.outEdgeRange(old);
        const b = try after.outEdgeRange(new);
        try testing.expectEqual(a.count(), b.count());
        for (0..a.count()) |local| {
            const id1: format.EdgeId = @fromBackingInt(@as(u32, @intCast(a.first + local)));
            const id2: format.EdgeId = @fromBackingInt(@as(u32, @intCast(b.first + local)));
            const e1 = try before.edge(id1);
            const e2 = try after.edge(id2);
            const old_head = try before.coordinate(@fromBackingInt(e1.head));
            try testing.expectEqual(old_head, try after.coordinate(@fromBackingInt(e2.head)));
            try testing.expectEqual(e1.geom, e2.geom);
            try testing.expectEqual(e1.speed, e2.speed);
            try testing.expectEqual((try before.class(e1.cls.class_id)).*, (try after.class(e2.cls.class_id)).*);
            try testing.expectEqualSlices(u8, try before.turnRow(old, @intCast(local)), try after.turnRow(new, @intCast(local)));
            try testing.expectEqual(try before.wayId(id1), try after.wayId(id2));
            const way1 = try before.shape(id1, gpa);
            const way2 = try after.shape(id2, gpa);
            try testing.expectEqualSlices(format.Coordinate, way1, way2);
        }
    }
}

fn fixtureRoute(arena: std.mem.Allocator, view: *const graph.reader.View, source: format.NodeId, target: format.NodeId) ![]u64 {
    const limit = std.math.maxInt(u64);
    const distances = try arena.alloc(u64, view.nodes.len);
    @memset(distances, limit);
    const visited = try arena.alloc(bool, view.nodes.len);
    @memset(visited, false);
    const parents = try arena.alloc(?format.EdgeId, view.nodes.len);
    @memset(parents, null);
    distances[@backingInt(source)] = 0;
    while (true) {
        var best: u64 = limit;
        var next: usize = 0;
        for (distances, visited, 0..) |d, done, i| {
            if (!done and d < best) {
                next = i;
                best = d;
            }
        }
        if (best == limit) return error.MissingFixtureRoute;
        if (next == @backingInt(target)) break;
        visited[next] = true;
        const node: format.NodeId = @fromBackingInt(@as(u32, @intCast(next)));
        const range = try view.outEdgeRange(node);
        for (view.edges[range.first..range.end], range.first..range.end) |edge, i| {
            const candidate = best + edge.geom.len_m;
            if (candidate >= distances[edge.head]) continue;
            distances[edge.head] = candidate;
            parents[edge.head] = @fromBackingInt(@as(u32, @intCast(i)));
        }
    }

    var way_ids: std.ArrayList(u64) = .empty;
    var node = target;
    while (node != source) {
        const step = parents[@backingInt(node)] orelse return error.MissingFixtureRoute;
        try way_ids.append(arena, try view.wayId(step));
        node = @fromBackingInt((try view.edge(try view.oppEdge(step))).head);
    }
    std.mem.reverse(u64, way_ids.items);
    return try way_ids.toOwnedSlice(arena);
}

// Ported from test/gurka/test_locate.cc and test/gurka/test_search_side_of_street.cc.
test "locate correlates junctions, projects mid-edge, and preserves heading and side fallbacks" {
    var backing = std.testing.FailingAllocator.init(testing.allocator, .{});
    var arena: std.heap.ArenaAllocator = .init(backing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "living_street" }};
    // AD crosses a local tile boundary and spans several native snap cells.
    const layout = try gurka.mapToCoordinatesAt("B      \n|  4   \nA--3--D\n|     /\nC----/ ", 100, .{ .lng = 9.495, .lat = 47.1 });
    const fixture = try gurka.Map.init(a, layout, &.{
        .{ .label = "AB", .tags = road },
        .{ .label = "AC", .tags = road },
        .{ .label = "AD", .tags = road },
        .{ .label = "CD", .tags = road },
    }, &.{}, &.{});
    var built = try Built.assembleWithOptions(fixture.osm, .{ .scratch_dir = "", .workers = 1, .drive_side = .right });
    defer built.deinit();
    const view = &built.bundle.view;
    const snap = routing.snap.candidates;
    const auto: snap.Access = .{ .mask = .{ .auto = true } };
    const node_a = fixture.findNode("A").?.location;
    const node_d = fixture.findNode("D").?.location;
    const midpoint = layout.points['3'].?;

    var location: routing.api.request.Location = .{ .lat = node_a.lat, .lng = node_a.lng };
    const at_node = try snap.search(view, a, location, .{}, auto, .none);
    try testing.expectEqual(6, at_node.edges.len);
    for (at_node.edges) |edge| {
        try testing.expect(edge.node != .none);
        try testing.expect(edge.projected.distance(node_a) < 0.02);
        try testing.expectEqual(snap.Side.none, edge.side);
        try testing.expectEqual(@as(f32, if (edge.node == .begin) 0 else 1), edge.percent_along);
    }
    location.heading = 180;
    location.type = .through;
    const through = try snap.search(view, a, location, .{}, auto, .none);
    try testing.expectEqual(1, through.edges.len);
    try testing.expectEqual(.begin, through.edges[0].node);
    try testing.expectEqual(5, through.filtered_edges.len);
    try testing.expectEqual(.end, through.filtered_edges[through.filtered_edges.len - 1].node);

    location = .{ .lat = node_a.lat + 0.0004, .lng = node_a.lng + 0.00008, .search_cutoff = 20, .node_snap_tolerance = 80 };
    const near_a = try snap.search(view, a, location, .{}, auto, .none);
    try testing.expectEqual(6, near_a.edges.len);
    try testing.expect(near_a.edges[0].distance > 20);
    location.search_cutoff = 1;
    try testing.expectEqual(0, (try snap.search(view, a, location, .{}, auto, .none)).edges.len);

    location = .{ .lat = midpoint.lat, .lng = midpoint.lng, .heading = 90, .skip_ranking_candidates = true };
    const east = try snap.search(view, a, location, .{}, auto, .none);
    try testing.expectEqual(1, east.edges.len);
    try testing.expectEqual(1, east.filtered_edges.len);
    try testing.expect(!east.rank_candidates);
    try testing.expectEqual(.none, east.edges[0].node);
    try testing.expectApproxEqAbs(@as(f32, 0.5), east.edges[0].percent_along, 0.002);
    try testing.expectApproxEqAbs(@as(f32, 90), east.edges[0].heading, 0.01);
    try testing.expectEqual(try view.oppEdge(east.edges[0].id), east.filtered_edges[0].id);
    location.heading = 270;
    const west = try snap.search(view, a, location, .{}, auto, .none);
    try testing.expectEqual(east.filtered_edges[0].id, west.edges[0].id);

    location.heading = null;
    location.display_lat = midpoint.lat - 0.0001;
    location.display_lng = midpoint.lng;
    location.preferred_side = .same;
    const same = try snap.search(view, a, location, .{}, auto, .none);
    try testing.expectEqual(east.edges[0].id, same.edges[0].id);
    try testing.expectEqual(.right, same.edges[0].side);
    location.preferred_side = .opposite;
    const opposite = try snap.search(view, a, location, .{}, auto, .none);
    try testing.expectEqual(west.edges[0].id, opposite.edges[0].id);
    try testing.expectEqual(.left, opposite.edges[0].side);
    location.street_side_max_distance = 3;
    try testing.expectEqual(2, (try snap.search(view, a, location, .{}, auto, .none)).edges.len);

    location = .{ .lat = node_d.lat, .lng = node_d.lng + 0.0001 };
    const past_d = try snap.search(view, a, location, .{}, auto, .none);
    try testing.expectEqual(4, past_d.edges.len);
    for (past_d.edges) |edge| try testing.expect(edge.projected.distance(node_d) < 0.02);

    location = .{ .lat = midpoint.lat, .lng = midpoint.lng, .radius = 5000 };
    const normal = try snap.search(view, a, location, .{}, auto, .none);
    const wide: snap.Defaults = .{ .max_radius = 5000 };
    const radius = try snap.search(view, a, location, wide, auto, .none);
    try testing.expect(radius.edges.len > normal.edges.len);
    try testing.expectEqual(8, radius.edges.len);
    try testing.expectError(error.DeadlineExceeded, snap.search(view, a, location, .{}, auto, .{ .at_ns = 0 }));

    try testing.expect(arena.reset(.retain_capacity));
    _ = try snap.search(view, a, location, wide, auto, .none);
    const allocations = backing.allocations;
    const resizes = backing.resize_index;
    for (0..64) |_| {
        try testing.expect(arena.reset(.retain_capacity));
        _ = try snap.search(view, a, location, wide, auto, .none);
    }
    try testing.expectEqual(allocations, backing.allocations);
    try testing.expectEqual(resizes, backing.resize_index);
}

// Ported from test/gurka/test_search_filter.cc.
test "location search filters levels, classes, steps and mode access and honors preferred layer" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const layout = try gurka.mapToCoordinatesAt("A----B\nC----D\nE----F", 30, .{ .lng = 9.6, .lat = 47.1 });
    const fixture = try gurka.Map.init(a, layout, &.{
        .{ .label = "AB", .tags = &.{
            .{ .key = "highway", .value = "steps" },
            .{ .key = "level", .value = "-2;-1;0.5;2-4" },
            .{ .key = "layer", .value = "-1" },
        } },
        .{ .label = "CD", .tags = &.{
            .{ .key = "highway", .value = "residential" },
            .{ .key = "level", .value = "0" },
        } },
        .{ .label = "EF", .tags = &.{
            .{ .key = "highway", .value = "primary" },
            .{ .key = "bridge", .value = "yes" },
            .{ .key = "layer", .value = "1" },
            .{ .key = "level", .value = "1" },
        } },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    const snap = routing.snap.candidates;
    const foot: snap.Access = .{ .mask = .{ .pedestrian = true } };
    const auto: snap.Access = .{ .mask = .{ .auto = true } };
    const point = fixture.findNode("A").?.location;
    var location: routing.api.request.Location = .{ .lat = point.lat, .lng = point.lng + 0.001, .radius = 100 };
    const all = try snap.search(view, a, location, .{}, foot, .none);
    try testing.expectEqual(6, all.edges.len);
    try testing.expectEqual(4, (try snap.search(view, a, location, .{}, auto, .none)).edges.len);

    const TimedCost = struct {
        access: snap.Access,
        blocked_way: u64,

        pub fn allowed(self: @This(), edge: snap.DirectedEdge) bool {
            return self.access.allowed(edge);
        }

        pub fn closed(self: @This(), edge: snap.DirectedEdge) bool {
            return (edge.graph_view.wayId(edge.id) catch unreachable) == self.blocked_way;
        }

        pub fn meetsAccessRestrictions(self: @This(), edge: snap.DirectedEdge) bool {
            return !self.closed(edge);
        }
    };
    const timed: TimedCost = .{ .access = foot, .blocked_way = try view.wayId(all.edges[0].id) };
    try testing.expectEqual(4, (try snap.search(view, a, location, .{}, timed, .none)).edges.len);
    location.search_filter.exclude_closures = false;
    try testing.expectEqual(6, (try snap.search(view, a, location, .{}, timed, .none)).edges.len);
    location.search_filter.exclude_restricted = true;
    try testing.expectEqual(4, (try snap.search(view, a, location, .{}, timed, .none)).edges.len);
    location.search_filter = .{};

    location.preferred_layer = 1;
    const layer = try snap.search(view, a, location, .{}, foot, .none);
    try testing.expectEqual(2, layer.edges.len);
    try testing.expectEqual(4, layer.filtered_edges.len);
    const way = try view.wayId(layer.edges[0].id);
    try testing.expectEqual(try view.wayId(all.edges[4].id), way);

    location.preferred_layer = null;
    location.search_filter.exclude_steps = true;
    location.search_filter.exclude_bridge = true;
    try testing.expectEqual(2, (try snap.search(view, a, location, .{}, foot, .none)).edges.len);
    location.search_filter.max_road_class = .service_other;
    try testing.expectEqual(0, (try snap.search(view, a, location, .{ .search_cutoff = 100 }, foot, .none)).edges.len);

    location.search_filter = .{ .level = -1 };
    const level = try snap.search(view, a, location, .{}, foot, .none);
    try testing.expectEqual(2, level.edges.len);
    try testing.expectEqual(try view.wayId(all.edges[0].id), try view.wayId(level.edges[0].id));
    location.search_filter.level = 3.5;
    try testing.expectEqual(2, (try snap.search(view, a, location, .{}, foot, .none)).edges.len);
    location.search_filter.level = 1.5;
    try testing.expectEqual(0, (try snap.search(view, a, location, .{}, foot, .none)).edges.len);
}

fn directedBetween(view: *const graph.reader.View, fixture: *const gurka.Map, first: []const u8, last: []const u8) !format.EdgeId {
    const source = try at(view, fixture.findNode(first).?.location.toFixed());
    const target = try at(view, fixture.findNode(last).?.location.toFixed());
    const outgoing = try view.outEdgeRange(source);
    for (outgoing.first..outgoing.end) |i| {
        const id: format.EdgeId = @fromBackingInt(@as(u32, @intCast(i)));
        if ((try view.edge(id)).head == @backingInt(target)) return id;
    }
    return error.TestEdgeNotFound;
}

fn restrictedMovement(view: *const graph.reader.View, incoming: format.EdgeId, outgoing: format.EdgeId) !bool {
    const entry = try view.edge(incoming);
    const exit = try view.edge(outgoing);
    const row = try view.turnRow(@fromBackingInt(entry.head), entry.cls.opp_local);
    return row[exit.cls.local] & 0x80 != 0;
}

test "Gurka no turn and only turn restrictions follow travel direction" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const fixture = try @import("examples.zig").simpleTurns(storage.allocator());
    var built = try Built.assemble(fixture.osm, 2);
    defer built.deinit();
    const view = &built.bundle.view;
    try view.verify(.none, null);
    const cb = try directedBetween(view, &fixture, "C", "B");
    const be = try directedBetween(view, &fixture, "B", "E");
    const ab = try directedBetween(view, &fixture, "A", "B");
    try testing.expect(try restrictedMovement(view, cb, be));
    try testing.expect(!try restrictedMovement(view, try view.oppEdge(be), try view.oppEdge(cb)));
    try testing.expect(!try restrictedMovement(view, ab, be));
    const kl = try directedBetween(view, &fixture, "K", "L");
    const lm = try directedBetween(view, &fixture, "L", "M");
    const ln = try directedBetween(view, &fixture, "L", "N");
    try testing.expect(!try restrictedMovement(view, kl, lm));
    try testing.expect(try restrictedMovement(view, kl, ln));
    try testing.expect(try restrictedMovement(view, kl, try view.oppEdge(kl)));

    const ad = try directedBetween(view, &fixture, "A", "D");
    const de = try directedBetween(view, &fixture, "D", "E");
    const bike = view.turnRestrictionModes(try view.oppEdge(de), try view.oppEdge(ad));
    try testing.expectEqual(@as(u16, @bitCast(graph.constants.AccessMask{ .bicycle = true })), bike);
    const except: graph.constants.AccessMask = @bitCast(view.turnRestrictionModes(ad, de));
    try testing.expect(except.auto and except.truck and !except.bus and !except.taxi and !except.bicycle);
    try testing.expect(!try restrictedMovement(view, ad, de));
    try testing.expect((try view.node(@fromBackingInt((try view.edge(ad)).head))).attr.has_turn_restrictions);
    try testing.expectEqual(5, built.stats.simple_turns.parsed);
    try testing.expectEqual(4, built.stats.simple_turns.resolved);
    try testing.expectEqual(0, built.stats.simple_turns.deferred);
    try testing.expectEqual(1, built.stats.simple_turns.complex);

    const from = try at(view, fixture.findNode("C").?.location.toFixed());
    const to = try at(view, fixture.findNode("F").?.location.toFixed());
    var engine = try SearchTest.init(testing.allocator, view);
    defer engine.deinit();
    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    for ([_]search.Direction{ .forward, .reverse }) |direction| {
        const request: search.Request = .{ .origin = from, .destination = to, .direction = direction };
        const potential = try search.L2.init(view, if (direction == .forward) to else from, 1);
        const limited = try engine.run(&arena, .{ .seed = 1 }, request, potential, .{});
        const limited_cost = limited.best().cost;
        arena.reset();
        const ignored = try engine.run(&arena, .{ .seed = 1, .ignore_turn_restrictions = true }, request, potential, .{});
        try testing.expect(limited_cost > ignored.best().cost);
        arena.reset();
    }
}

const ClosureCost = struct {
    edges: [2]format.EdgeId,
    ignore: bool = false,
    current: bool = true,
    filter: bool = false,

    pub fn restrictionPermission(self: ClosureCost) routing.costing.base.Permission {
        var permission = (RestrictionMotor{}).restrictionPermission();
        permission.flow.current = self.current;
        permission.filter_closures = self.filter;
        if (self.ignore) permission.flags.insert(.ignore_closures);
        return permission;
    }

    pub fn closed(self: ClosureCost, edge: routing.snap.candidates.DirectedEdge) bool {
        return self.restrictionPermission().usesClosures() and (edge.id == self.edges[0] or edge.id == self.edges[1]);
    }

    pub fn allowed(self: ClosureCost, edge: routing.snap.candidates.DirectedEdge) bool {
        return self.restrictionPermission().allowedCandidate(edge.class, .{ .closed = self.closed(edge) }, .{});
    }

    pub fn edgeCost(_: ClosureCost, view: *const graph.reader.View, edge: format.EdgeId, hot: *const format.EdgeHot, direction: search.Direction) !Cost {
        return (RestrictionMotor{}).edgeCost(view, edge, hot, direction);
    }

    pub fn allowedTurn(_: ClosureCost, view: *const graph.reader.View, turn: search.Transition, previous: search.Label, direction: search.Direction) !bool {
        return (RestrictionMotor{}).allowedTurn(view, turn, previous, direction);
    }

    pub fn turnCost(_: ClosureCost, _: *const graph.reader.View, _: search.Transition, _: search.Label, _: search.Direction) !Cost {
        return .{};
    }
};

// Ported from test_search_filter.cc's closure filtering and costing cases.
fn checkGurkaClosure(view: *const graph.reader.View, fixture: *const gurka.Map, middle: routing.geo.point.PointLL, from: format.NodeId, to: format.NodeId, edges: [2]format.EdgeId) !void {
    const snap = routing.snap.candidates;
    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    var engine = try search.Search(ClosureCost, routing.search.queue.Heap).init(testing.allocator, view);
    defer engine.deinit();
    var cost: ClosureCost = .{ .edges = edges };
    var location: routing.api.request.Location = .{ .lat = middle.lat, .lng = middle.lng, .minimum_reachability = 0 };
    const filtered = try snap.search(view, arena.allocator(), location, .{}, cost, .none);
    for (filtered.edges) |edge| try testing.expect(edge.id != edges[0] and edge.id != edges[1]);
    location.search_filter.exclude_closures = false;
    const unfiltered = try snap.search(view, arena.allocator(), location, .{}, cost, .none);
    try testing.expectEqual(2, unfiltered.edges.len);
    for (unfiltered.edges) |edge| try testing.expect(edge.id == edges[0] or edge.id == edges[1]);
    arena.reset();

    cost.filter = true;
    const detour = try engine.run(&arena, cost, .{ .origin = from, .destination = to }, search.Zero{}, .{});
    try expectWayPath(view, fixture, detour, .forward, &.{ "AB", "BD", "DE", "EC" });
    arena.reset();
    const b = try at(view, fixture.findNode("B").?.location.toFixed());
    cost.filter = false;
    const from_closed = try engine.run(&arena, cost, .{ .origin = b, .destination = to }, search.Zero{}, .{});
    try expectWayPath(view, fixture, from_closed, .forward, &.{"BC"});
    arena.reset();
    for ([_]ClosureCost{ .{ .edges = edges, .ignore = true }, .{ .edges = edges, .current = false } }) |disabled| {
        const open = try engine.run(&arena, disabled, .{ .origin = from, .destination = to }, search.Zero{}, .{});
        try expectWayPath(view, fixture, open, .forward, &.{ "AB", "BC" });
        arena.reset();
    }
}

const RestrictionMotor = struct {
    modes: u16 = 1,
    probability: u8 = 0,
    ignore: bool = false,
    ignore_access: bool = false,
    allow_destination_only: bool = true,
    destination_penalty: f32 = 0,

    pub fn allowed(self: RestrictionMotor, edge: routing.snap.candidates.DirectedEdge) bool {
        return self.restrictionPermission().allowedClass(edge.class);
    }

    pub fn allowedNode(self: RestrictionMotor, node: *const format.NodeHot) bool {
        return self.restrictionPermission().allowedNode(node);
    }

    pub fn restrictionPermission(self: RestrictionMotor) routing.costing.base.Permission {
        var permission: routing.costing.base.Permission = .{ .flags = .empty, .flow = .{}, .access_mask = @bitCast(self.modes), .filter_closures = false };
        if (self.ignore) permission.flags.insert(.ignore_restrictions);
        if (self.ignore_access) permission.flags.insert(.ignore_access);
        permission.allow_destination_only = self.allow_destination_only;
        permission.restriction_probability = self.probability;
        return permission;
    }

    pub fn edgeCost(self: RestrictionMotor, view: *const graph.reader.View, _: format.EdgeId, edge: *const format.EdgeHot, _: search.Direction) !Cost {
        if (!self.restrictionPermission().allowedClass(try view.class(edge.cls.class_id))) return .forbidden;
        return .{ .cost = @floatFromInt(edge.geom.len_m), .secs = @floatFromInt(edge.geom.len_m) };
    }

    pub fn allowedTurn(self: RestrictionMotor, view: *const graph.reader.View, turn: search.Transition, _: search.Label, direction: search.Direction) !bool {
        if (!self.restrictionPermission().allowedNode(try view.node(turn.node))) return false;
        const backtrack = turn.incoming_edge.cls.opp_local == turn.outgoing_edge.cls.local;
        if (backtrack) {
            const previous = if (direction == .forward) turn.incoming_edge else turn.outgoing_edge;
            if (!try turn.predecessorAtDeadEnd(view, try view.class(previous.cls.class_id))) return false;
        }
        return self.ignore or turn.row & 0x80 == 0;
    }

    pub fn turnCost(self: RestrictionMotor, _: *const graph.reader.View, turn: search.Transition, _: search.Label, direction: search.Direction) !Cost {
        const previous = if (direction == .forward) turn.incoming_access else turn.outgoing_access;
        const next = if (direction == .forward) turn.outgoing_access else turn.incoming_access;
        return .{ .cost = if (!previous.destination_only and next.destination_only) self.destination_penalty else 0 };
    }
};

const RestrictionSearch = search.Search(RestrictionMotor, routing.search.queue.Heap);

// Ported from test/gurka/test_locate.cc for the public locate action.
test "Gurka locate reports directed shapes, snapped nodes and missing matches" {
    const http = routing.server.http;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("A----B", 50), &.{
        .{ .label = "AB", .tags = &.{
            .{ .key = "highway", .value = "primary" },
            .{ .key = "name", .value = "Market St" },
            .{ .key = "oneway", .value = "yes" },
            .{ .key = "maxheight", .value = "3.8" },
            .{ .key = "maxspeed", .value = "50" },
            .{ .key = "maxspeed:conditional", .value = "30 @ (Mo-Fr 07:00-16:00; Sa 09:00-16:00)" },
        } },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    var svc: routing.api.service.Service = .{ .graph = &built.bundle.view };
    svc.register(.locate, routing.api.locate_action.handle);
    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    var ctx: http.Ctx = .{ .worker_id = 0, .arena = &arena, .deadline = .none };
    const end = fixture.findNode("B").?.location;
    const start = fixture.findNode("A").?.location;
    const middle = start.midpoint(end);
    const encoded = try std.fmt.allocPrint(a,
        \\{{"locations":[{{"lat":{d},"lon":{d}}},{{"lat":{d},"lon":{d}}},{{"lat":86,"lon":2}}],
        \\"verbose":true,"costing":"auto"}}
    , .{ middle.lat, middle.lng, end.lat, end.lng });
    var req: http.Request = .{
        .method = .POST,
        .target = "/locate",
        .path = "/locate",
        .query = &.{},
        .headers = &.{},
        .body = encoded,
        .keep_alive = false,
    };
    var res: http.Response = .{ .gpa = arena.allocator() };
    svc.handle(&ctx, &req, &res);
    try testing.expectEqual(200, res.status);
    const verbose = try std.json.parseFromSliceLeaky(std.json.Value, res.gpa, res.body.items, .{});
    const first = verbose.array.items[0].object;
    const edges = first.get("edges").?.array.items;
    try testing.expectEqual(1, edges.len);
    const edge = edges[0].object;
    try testing.expectApproxEqAbs(@as(f64, 0.5), edge.get("percent_along").?.float, 1e-5);
    try testing.expect(edge.get("linear_reference").?.string.len >= 20);
    const info = edge.get("edge_info").?.object;
    try testing.expectEqualStrings("Market St", info.get("names").?.array.items[0].string);
    const by_time = info.get("conditional_speed_limits").?.object;
    try testing.expectEqual(2, by_time.count());
    for ([_][]const u8{ "Mo-Fr 07:00-16:00", "Sa 09:00-16:00" }) |when| try testing.expectEqual(30, by_time.get(when).?.integer);
    const restriction = edge.get("access_restrictions").?.array.items[0].object;
    try testing.expectEqualStrings("max_height", restriction.get("type").?.string);
    try testing.expectApproxEqAbs(@as(f64, 3.8), restriction.get("value").?.float, 0.01);
    const nodes = verbose.array.items[1].object.get("nodes").?.array.items;
    try testing.expectEqual(1, nodes.len);
    try testing.expect(nodes[0].object.get("node_id") != null);
    try testing.expectEqual(0, verbose.array.items[2].object.get("edges").?.array.items.len);
    try testing.expectEqual(0, verbose.array.items[2].object.get("nodes").?.array.items.len);

    arena.reset();
    req.body = try std.fmt.allocPrint(a,
        \\{{"locations":[{{"lat":{d},"lon":{d}}}],"format":"osrm","costing":"auto"}}
    , .{ middle.lat, middle.lng });
    res = .{ .gpa = arena.allocator() };
    svc.handle(&ctx, &req, &res);
    try testing.expectEqual(200, res.status);
    const nearest = try std.json.parseFromSliceLeaky(std.json.Value, res.gpa, res.body.items, .{});
    try testing.expectEqualStrings("Ok", nearest.object.get("code").?.string);
    const waypoint = nearest.object.get("waypoints").?.array.items[0].object;
    try testing.expectEqualStrings("Market St", waypoint.get("name").?.string);
    try testing.expectEqual(2, waypoint.get("location").?.array.items.len);
    try testing.expectEqual(2, waypoint.get("nodes").?.array.items.len);

    arena.reset();
    req.body = try std.fmt.allocPrint(a,
        \\{{"locations":[{{"lat":{d},"lon":{d},"search_filter":{{"exclude_restricted":true}}}}],
        \\"format":"osrm","costing":"auto","costing_options":{{"auto":{{"height":4.0}}}}}}
    , .{ middle.lat, middle.lng });
    res = .{ .gpa = arena.allocator() };
    svc.handle(&ctx, &req, &res);
    try testing.expectEqual(400, res.status);
    const missing = try std.json.parseFromSliceLeaky(std.json.Value, res.gpa, res.body.items, .{});
    try testing.expectEqualStrings("NoSegment", missing.object.get("code").?.string);

    for ([_][]const u8{ "{}", "{\"locations\":[]}" }) |body| {
        arena.reset();
        req.body = body;
        res = .{ .gpa = arena.allocator() };
        svc.handle(&ctx, &req, &res);
        try testing.expectEqual(400, res.status);
        const failure = try std.json.parseFromSliceLeaky(std.json.Value, res.gpa, res.body.items, .{});
        try testing.expectEqual(110, failure.object.get("error_code").?.integer);
    }
}

test "Gurka measurements group opposing directions and deduplicate junctions" {
    const match = routing.match.candidates;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("A----B----C", 50), &.{
        .{ .label = "AB", .tags = &.{
            .{ .key = "highway", .value = "primary" },
            .{ .key = "oneway", .value = "yes" },
        } },
        .{ .label = "BC", .tags = &.{.{ .key = "highway", .value = "primary" }} },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    var backing = routing.infra.arena.CountingAllocator.init(testing.allocator);
    var request_memory = routing.infra.arena.Arena.init(backing.allocator(), .{});
    defer request_memory.deinit();
    var finder = match.Finder.init(view, request_memory.allocator(), .{});
    defer finder.deinit();
    const access: routing.snap.candidates.Access = .{ .mask = .{ .auto = true } };
    const start = fixture.findNode("A").?.location;
    const junction = fixture.findNode("B").?.location;
    const end = fixture.findNode("C").?.location;
    const middle = start.midpoint(junction);
    const forward = try directedBetween(view, &fixture, "A", "B");
    const first = try finder.query(.{ .point = middle }, access, .none);
    try testing.expectEqual(1, first.len);
    try testing.expectEqual(1, first[0].arcs().len);
    try testing.expectEqual(forward, first[0].arcs()[0].edge);
    try testing.expectApproxEqAbs(@as(f32, 0.5), first[0].arcs()[0].percent_along, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 90), first[0].arcs()[0].heading, 1);

    const pair = try finder.query(.{ .point = junction.midpoint(end) }, access, .none);
    try testing.expectEqual(1, pair.len);
    try testing.expectEqual(2, pair[0].arcs().len);
    try testing.expectEqual(try view.oppEdge(pair[0].arcs()[0].edge), pair[0].arcs()[1].edge);
    const at_node = try finder.query(.{ .point = junction, .search_radius = 2 }, access, .none);
    try testing.expectEqual(1, at_node.len);
    try testing.expectEqual(try at(view, junction.toFixed()), at_node[0].node.?);

    var uncached = match.Finder.init(view, a, .{ .shape_cache_bytes = 1, .max_search_radius = 5 });
    defer uncached.deinit();
    var offset = match.Measurement{
        .point = .init(middle.lng, middle.lat + 0.00008),
        .search_radius = 2,
        .gps_accuracy = 12,
    };
    try testing.expectEqual(1, (try finder.query(offset, access, .none)).len);
    try testing.expectEqual(0, (try uncached.query(offset, access, .none)).len);
    offset.point = middle;
    const from_scratch = try uncached.query(offset, access, .none);
    try testing.expectEqual(forward, from_scratch[0].arcs()[0].edge);
    try testing.expect(uncached.storage.reserved <= 1);
    backing.resetCounts();
    for (0..8) |_| {
        try testing.expectEqual(forward, (try finder.query(offset, access, .none))[0].arcs()[0].edge);
    }
    try testing.expectEqual(0, backing.calls());
}

// Ported from test/gurka/test_vector_tiles.cc for the edges and nodes layers.
test "Gurka tile emits graph features and applies zoom and layer filters" {
    const http = routing.server.http;
    const wire = @import("protobuf").wire;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const layout = try gurka.mapToCoordinatesAt("A----B----C", 50, .init(0.0002, -0.0002));
    const fixture = try gurka.Map.init(a, layout, &.{
        .{ .label = "AB", .tags = &.{
            .{ .key = "highway", .value = "primary" },
            .{ .key = "name:forward", .value = "East Street" },
            .{ .key = "name:backward", .value = "West Street" },
        } },
        .{ .label = "BC", .tags = &.{
            .{ .key = "highway", .value = "primary" },
            .{ .key = "maxspeed", .value = "40" },
        } },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    var svc: routing.api.service.Service = .{ .graph = &built.bundle.view };
    svc.register(.tile, routing.api.tile_action.handle);
    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    var ctx: http.Ctx = .{ .worker_id = 0, .arena = &arena, .deadline = .none };
    var req: http.Request = .{
        .method = .POST,
        .target = "/tile",
        .path = "/tile",
        .query = &.{},
        .headers = &.{},
        .body =
        \\{"tile":{"x":8192,"y":8192,"z":14},
        \\"filters":{"action":"include","attributes":["edge.speed_forward"]}}
        ,
        .keep_alive = false,
    };
    var res: http.Response = .{ .gpa = arena.allocator() };
    svc.handle(&ctx, &req, &res);
    try testing.expectEqual(200, res.status);
    try testing.expectEqualStrings("application/vnd.mapbox-vector-tile", res.content_type);
    try testing.expectEqualStrings("Cache-Control: public, max-age=1800", res.extra_headers.items[0]);
    var tile = wire.Reader.init(res.body.items);
    var layer = wire.Reader.init((try tile.next(ctx.deadline)).?.value.length_delimited);
    var edge_features: usize = 0;
    var have_speed = false;
    while (try layer.next(ctx.deadline)) |field| switch (field.number) {
        1 => try testing.expectEqualStrings("edges", field.value.length_delimited),
        2 => edge_features += 1,
        3 => if (std.mem.eql(u8, field.value.length_delimited, "speed:fwd")) {
            have_speed = true;
        },
        else => {},
    };
    try testing.expectEqual(3, edge_features);
    try testing.expect(have_speed);
    layer = .init((try tile.next(ctx.deadline)).?.value.length_delimited);
    var node_features: usize = 0;
    while (try layer.next(ctx.deadline)) |field| switch (field.number) {
        1 => try testing.expectEqualStrings("nodes", field.value.length_delimited),
        2 => node_features += 1,
        else => {},
    };
    try testing.expectEqual(3, node_features);
    try testing.expectEqual(null, try tile.next(ctx.deadline));

    arena.reset();
    svc.limits.tile.allow_verbose = true;
    req.body = "{\"tile\":{\"x\":8192,\"y\":8192,\"z\":14},\"verbose\":true}";
    res = .{ .gpa = arena.allocator() };
    svc.handle(&ctx, &req, &res);
    try testing.expectEqual(200, res.status);
    try testing.expect(std.mem.indexOf(u8, res.body.items, "live_speed:bwd:congestion3") != null);

    const cases = [_]struct { body: []const u8, status: u16, code: u16 = 0 }{
        .{ .body = "{\"tile\":{\"x\":64,\"y\":64,\"z\":7}}", .status = 200 },
        .{ .body = "{\"tile\":{\"x\":16384,\"y\":16384,\"z\":15}}", .status = 400, .code = 175 },
        .{ .body = "{\"tile\":{\"x\":16384,\"y\":8192,\"z\":14}}", .status = 400, .code = 174 },
        .{ .body = "{\"tile\":{\"x\":8192,\"y\":8192,\"z\":14},\"tile_options\":{\"exclude_layers\":[\"edges\",\"nodes\"]}}", .status = 200 },
    };
    for (cases) |case| {
        arena.reset();
        req.body = case.body;
        res = .{ .gpa = arena.allocator() };
        svc.handle(&ctx, &req, &res);
        try testing.expectEqual(case.status, res.status);
        if (case.code == 0) {
            try testing.expectEqual(0, res.body.items.len);
        } else {
            const failure = try std.json.parseFromSliceLeaky(std.json.Value, res.gpa, res.body.items, .{});
            try testing.expectEqual(case.code, failure.object.get("error_code").?.integer);
        }
    }
}

// Ported from test/gurka/test_vector_tiles.cc for the access restrictions layer.
test "Gurka tile shows what restricts access to a street" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const layout = try gurka.mapToCoordinatesAt("A----B----C----D", 50, .init(0.0002, -0.0002));
    const fixture = try gurka.Map.init(a, layout, &.{
        .{ .label = "AB", .tags = &.{ .{ .key = "highway", .value = "primary" }, .{ .key = "maxheight:forward", .value = "3.5" } } },
        .{ .label = "BC", .tags = &.{ .{ .key = "highway", .value = "residential" }, .{ .key = "motor_vehicle:conditional", .value = "no @ (Mo-Fr 07:00-09:00)" } } },
        .{ .label = "CD", .tags = &.{.{ .key = "highway", .value = "primary" }} },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    var svc: routing.api.service.Service = .{ .graph = view };
    svc.register(.tile, routing.api.tile_action.handle);
    var endpoint: Endpoint = .init(&svc);
    defer endpoint.deinit();

    const Case = struct { z: u5 = 14, excluded: []const u8 = "", features: usize, layers: usize };
    for ([_]Case{
        .{ .features = 3, .layers = 3 },
        // The layer does not need the streets themselves.
        .{ .excluded = "\"edges\"", .features = 3, .layers = 2 },
        .{ .excluded = "\"edges\",\"nodes\"", .features = 3, .layers = 1 },
        .{ .excluded = "\"access_restrictions\"", .features = 0, .layers = 2 },
        // Residential streets come later than primary ones.
        .{ .z = 11, .features = 1, .layers = 3 },
    }) |case| {
        const middle = @as(u32, 1) << (case.z - 1);
        const ask = try std.fmt.allocPrint(a, "{{\"tile\":{{\"x\":{d},\"y\":{d},\"z\":{d}}},\"tile_options\":{{\"exclude_layers\":[{s}]}}}}", .{ middle, middle, case.z, case.excluded });
        const bytes = (try endpoint.send("/tile", &.{}, ask, 200)).body.items;
        var tile = try routing.tiles.mvt_decode.parse(testing.allocator, bytes, .none);
        defer tile.deinit();
        try testing.expectEqual(case.layers, tile.layers.len);
        const layer = for (tile.layers) |layer| {
            if (std.mem.eql(u8, layer.name, "access_restrictions")) break layer;
        } else {
            try testing.expectEqual(0, case.features);
            continue;
        };
        try testing.expectEqual(case.features, layer.features.len);
        try testing.expectEqual(5, layer.keys.len);
        var heights: usize = 0;
        for (layer.features) |feature| {
            try testing.expectEqual(.linestring, feature.kind.?);
            var values: [5]routing.tiles.mvt.Value = undefined;
            for ([_][]const u8{ "edge_id", "type", "modes", "except_destination", "value" }, &values, 0..) |name, *value, i| {
                try testing.expectEqualStrings(name, layer.keys[feature.tags[2 * i]]);
                value.* = layer.values[feature.tags[2 * i + 1]];
            }
            const id: routing.graph.format.EdgeId = @fromBackingInt(@as(u32, @intCast(values[0].unsigned)));
            try testing.expectEqual(values[0].unsigned, feature.id.? >> 16);
            const record = try view.coldRecord(id);
            var limits = record.restrictions();
            const stored = limits.next().?;
            try testing.expectEqual(stored.modes(), values[2].unsigned);
            try testing.expect(!values[3].boolean);
            if (values[1].unsigned == 1) {
                heights += 1;
                try testing.expectEqual(try directedBetween(view, &fixture, "A", "B"), id);
                try testing.expectEqual(3.5, values[4].float);
            } else {
                try testing.expectEqual(7, values[1].unsigned);
                try testing.expectEqual(stored.value, values[4].unsigned);
            }
        }
        try testing.expectEqual(1, heights);
    }
}

// Ported from the Dijkstra cases in test/gurka/test_expansion.cc.
test "Gurka Dijkstra expansion settles the one-way branch only forward" {
    const expansion = routing.search.expand;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const road: gurka.Tag = .{ .key = "highway", .value = "primary" };
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates(
        \\   B  F--G
        \\   |  |
        \\E--A--C--H
        \\   |
        \\   D
    , 10), &.{
        .{ .label = "DAB", .tags = &.{road} },
        .{ .label = "EACH", .tags = &.{road} },
        .{ .label = "CFG", .tags = &.{ road, .{ .key = "oneway", .value = "yes" } } },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    const start = try at(view, fixture.findNode("A").?.location.toFixed());
    const one_way = try directedBetween(view, &fixture, "C", "G");
    const opposing = try view.oppEdge(one_way);
    const Observer = struct {
        view: *const graph.reader.View,
        edges: u16 = 0,
        pairs: u16 = 0,
        previous_cost: f32 = 0,

        pub fn visit(self: *@This(), event: expansion.Visit) !expansion.Decision {
            try testing.expect(event.label.cost >= self.previous_cost);
            self.previous_cost = event.label.cost;
            const edge = event.label.edgeId();
            const reverse_edge = try self.view.oppEdge(edge);
            const bit = @as(u16, 1) << @intCast(@backingInt(edge));
            try testing.expect(self.edges & bit == 0);
            self.edges |= bit;
            self.pairs |= @as(u16, 1) << @intCast(@min(@backingInt(edge), @backingInt(reverse_edge)));
            return .expand;
        }
    };
    var engine = try expansion.Expansion(RestrictionMotor, routing.search.queue.BucketQueue).init(testing.allocator, view);
    defer engine.deinit();
    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    for ([_]search.Direction{ .forward, .reverse }) |direction| {
        var seen: Observer = .{ .view = view };
        const stats = try engine.run(&arena, .{}, .{ .origins = &.{start}, .direction = direction }, &seen, .{});
        const forward = direction == .forward;
        try testing.expectEqual(@as(usize, if (forward) 11 else 10), stats.settled);
        try testing.expectEqual(@as(u16, if (forward) 6 else 5), @popCount(seen.pairs));
        try testing.expectEqual(forward, seen.edges & (@as(u16, 1) << @intCast(@backingInt(one_way))) != 0);
        try testing.expect(seen.edges & (@as(u16, 1) << @intCast(@backingInt(opposing))) == 0);
        arena.reset();
    }
}

// Ported from Isochrones.OriginEdge and Isochrones.LongEdge in test/isochrone.cc.
test "Gurka isochrone paints clipped origins and reaches partway along a long edge" {
    const iso = routing.search.isochrone;
    const Candidate = routing.search.endpoints.Candidate;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "primary" }};
    var counting = routing.infra.arena.CountingAllocator.init(testing.allocator);
    var arena = routing.infra.arena.Arena.init(counting.allocator(), .{});
    defer arena.deinit();
    {
        var layout = try gurka.mapToCoordinates("A-B-C", 2000);
        layout.points['D'] = layout.points['C'];
        layout.points['C'] = layout.points['B'];
        const fixture = try gurka.Map.init(a, layout, &.{
            .{ .label = "ABCD", .tags = road },
        }, &.{}, &.{});
        var built = try Built.assemble(fixture.osm, 1);
        defer built.deinit();
        const view = &built.bundle.view;
        const left = fixture.findNode("A").?.location;
        const middle = fixture.findNode("B").?.location;
        const right = fixture.findNode("D").?.location;
        const east = try directedBetween(view, &fixture, "A", "D");
        const stored = try view.shape(east, a);
        try testing.expectEqual(4, stored.len);
        try testing.expectEqualDeep(stored[1], stored[2]);
        const west = try view.oppEdge(east);
        const seeds = [_]Candidate{
            .{ .edge = east, .fraction = 0.5, .score = 0, .begin_node = false, .end_node = false },
            .{ .edge = west, .fraction = 0.5, .score = 0, .begin_node = false, .end_node = false },
        };
        var engine = try iso.Isochrone(RestrictionMotor).init(counting.allocator(), view);
        defer engine.deinit();
        const result = try engine.run(&arena, .{}, .{
            .origins = &.{.{ .location = middle, .seed = .{ .edges = &seeds } }},
            .contours = &.{.{ .metric = iso.time_metric, .value = 10 }},
            .mode = .pedestrian,
        }, .{});
        const grid = result.grid;
        try testing.expectEqual(@as(f32, 0), grid.dataAt(grid.tiles.tileIdOf(middle), iso.time_metric).?);
        for ([_]routing.geo.PointLL{ left, right }) |end| {
            const nearby = middle.pointAlongSegment(end, 0.1);
            const value = grid.dataAt(grid.tiles.tileIdOf(nearby), iso.time_metric).?;
            try testing.expect(value > 0 and value < 10);
            try testing.expect((grid.dataAt(grid.tiles.tileIdOf(end), iso.time_metric) orelse iso.nodata) > 10);
        }
        arena.reset();

        const GeometryProbe = struct {
            layout: *const iso.GeometryLayout,

            pub fn rasterGeometry(self: @This()) *const iso.GeometryLayout {
                return self.layout;
            }

            pub fn observe(_: @This(), _: routing.search.expand.Visit) !void {}
        };
        const cached = try iso.GeometryLayout.init(testing.allocator, view, .samples, .none);
        defer cached.deinit(testing.allocator);
        const cached_distances = try iso.GeometryLayout.init(testing.allocator, view, .distances, .none);
        defer cached_distances.deinit(testing.allocator);
        try testing.expectEqual(1, cached.rows.len);
        try testing.expectEqual(1, cached_distances.rows.len);
        const cuts = [_]Candidate{
            .{ .edge = east, .fraction = 0.999, .score = 0, .begin_node = false, .end_node = false },
            .{ .edge = west, .fraction = 0.001, .score = 0, .begin_node = false, .end_node = false },
        };
        const origins: []const iso.Origin = &.{
            .{ .location = middle, .seed = .{ .edges = &seeds } },
            .{ .location = left.pointAlongSegment(right, 0.999), .seed = .{ .edges = &cuts } },
        };
        for ([_]f32{ 1, 57, 90, 124, 157 }, 1..) |distance, cell| {
            for ([_]search.Direction{ .forward, .reverse }) |direction| {
                const request: iso.Request = .{
                    .origins = origins,
                    .direction = direction,
                    .contours = &.{.{ .metric = iso.distance_metric, .value = distance }},
                    .mode = .pedestrian,
                };
                const expected = try engine.run(&arena, .{}, request, .{});
                try testing.expectEqual(@as(f32, @floatFromInt(cell)) * 0.001, expected.grid.tiles.tilesize);
                const mark = arena.mark();
                for ([_]*const iso.GeometryLayout{ &cached, &cached_distances }) |geometry| {
                    const probe: GeometryProbe = .{ .layout = geometry };
                    const computed = try engine.runObserved(&arena, .{}, request, probe, .{});
                    try testing.expectEqualDeep(expected.stats, computed.stats);
                    try testing.expectEqualDeep(expected.grid.tiles, computed.grid.tiles);
                    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(expected.grid.data), std.mem.sliceAsBytes(computed.grid.data));
                    arena.rewind(mark);
                    counting.resetCounts();
                    _ = try engine.runObserved(&arena, .{}, request, probe, .{});
                    try testing.expectEqual(0, counting.calls());
                    arena.rewind(mark);
                }
                arena.reset();
            }
        }
        try testing.expectError(error.Cancelled, iso.GeometryLayout.init(testing.allocator, view, .samples, .{ .at_ns = 0 }));
    }
    {
        const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates(
            \\   C----D
            \\  /
            \\A-B--------------F
        , 100), &.{
            .{ .label = "AB", .tags = road },
            .{ .label = "BC", .tags = road },
            .{ .label = "CD", .tags = road },
            .{ .label = "BF", .tags = road },
        }, &.{}, &.{});
        var built = try Built.assemble(fixture.osm, 1);
        defer built.deinit();
        const view = &built.bundle.view;
        const origin = fixture.findNode("A").?.location;
        const start = try at(view, origin.toFixed());
        const branch = fixture.findNode("B").?.location;
        const far = fixture.findNode("F").?.location;
        var engine = try iso.Isochrone(RestrictionMotor).init(counting.allocator(), view);
        defer engine.deinit();
        const result = try engine.run(&arena, .{}, .{
            .origins = &.{.{ .location = origin, .seed = .{ .node = start } }},
            .contours = &.{ .{ .metric = iso.time_metric, .value = 16 }, .{ .metric = iso.distance_metric, .value = 2 } },
            .mode = .pedestrian,
        }, .{});
        const grid = result.grid;
        const far_cell = grid.tiles.tileIdOf(far);
        const partway = grid.tiles.tileIdOf(branch.pointAlongSegment(far, 0.4));
        try testing.expect(grid.dataAt(partway, iso.time_metric).? < 16);
        try testing.expect(grid.dataAt(far_cell, iso.time_metric).? > 16);
        try testing.expect(grid.dataAt(far_cell, iso.distance_metric).? < 2);
        arena.reset();

        const other = fixture.findNode("D").?.location;
        const target = try at(view, other.toFixed());
        const origins: []const iso.Origin = &.{
            .{ .location = origin, .seed = .{ .node = start } },
            .{ .location = other, .seed = .{ .node = target } },
        };
        var reverse: iso.Request = .{
            .origins = origins,
            .contours = &.{.{ .metric = iso.distance_metric, .value = 1 }},
            .direction = .reverse,
            .mode = .pedestrian,
        };
        const return_grid = (try engine.run(&arena, .{}, reverse, .{})).grid;
        for (origins) |entry| {
            const cell = return_grid.tiles.tileIdOf(entry.location);
            try testing.expectEqual(@as(f32, 0), return_grid.dataAt(cell, iso.distance_metric).?);
            try testing.expectEqual(std.math.floatMin(f32), return_grid.dataAt(cell, iso.time_metric).?);
        }
        const branch_cell = return_grid.tiles.tileIdOf(branch);
        try testing.expect(return_grid.dataAt(branch_cell, iso.distance_metric).? < 1);
        arena.reset();
        counting.resetCounts();
        _ = try engine.run(&arena, .{}, reverse, .{});
        try testing.expectEqual(0, counting.calls());
        arena.reset();
        try testing.expectError(error.Cancelled, engine.run(&arena, .{}, reverse, .{ .deadline = .{ .at_ns = 0 } }));
        reverse.mode = .multimodal;
        try testing.expectError(error.UnsupportedMultimodalIsochrone, engine.run(&arena, .{}, reverse, .{}));
    }
}

// Ported from the polygon and location detours in test_avoids.cc.
test "Gurka exclusions detour around polygon and snapped directed edges" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates(
        \\A---B---C
        \\    |   |
        \\    D---E
    , 30), &.{
        .{ .label = "AB", .tags = road }, .{ .label = "BC", .tags = &.{ road[0], .{ .key = "level", .value = "2" } } },
        .{ .label = "BD", .tags = road }, .{ .label = "DE", .tags = road },
        .{ .label = "EC", .tags = road },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 2);
    defer built.deinit();
    const view = &built.bundle.view;
    const middle = fixture.findNode("B").?.location.midpoint(fixture.findNode("C").?.location);
    const delta = 0.00005;
    const ring: routing.api.exclusions.Ring = .{ .points = &.{
        .init(middle.lng - delta, middle.lat - delta),
        .init(middle.lng + delta, middle.lat - delta),
        .init(middle.lng + delta, middle.lat + delta),
        .init(middle.lng - delta, middle.lat + delta),
    } };
    const bc = try directedBetween(view, &fixture, "B", "C");
    const cb = try view.oppEdge(bc);
    const from = try at(view, fixture.findNode("A").?.location.toFixed());
    const to = try at(view, fixture.findNode("C").?.location.toFixed());
    var engine = try RestrictionSearch.init(testing.allocator, view);
    defer engine.deinit();
    var counting = routing.infra.arena.CountingAllocator.init(testing.allocator);
    var arena = routing.infra.arena.Arena.init(counting.allocator(), .{});
    defer arena.deinit();
    const Cases = routing.api.request.Options;
    const correct = &.{ "AB", "BD", "DE", "EC" };
    var avoid = [_]routing.api.request.Location{.{ .lat = middle.lat, .lng = middle.lng, .minimum_reachability = 0 }};
    const inputs = [_]Cases{
        .{ .exclude_polygons = &.{ring} },
        .{ .exclude_polygons = &.{.{ .points = ring.points, .levels = &.{2} }} },
        .{ .exclude_locations = &avoid },
    };
    for (inputs) |options| {
        const excluded = try routing.snap.exclusions.resolve(view, a, &options, &.{}, .{}, routing.snap.candidates.Access{ .mask = .{ .auto = true } }, .none);
        try testing.expectEqual(2, excluded.len);
        for (excluded) |edge| try testing.expect(edge.id == bc or edge.id == cb);
        for ([_]search.Direction{ .forward, .reverse }) |direction| {
            const result = try engine.run(&arena, .{}, .{ .origin = from, .destination = to, .direction = direction, .excluded = excluded }, search.Zero{}, .{});
            try expectWayPath(view, &fixture, result, direction, correct);
            arena.reset();
        }
    }
    const other_level: Cases = .{ .exclude_polygons = &.{.{ .points = ring.points, .levels = &.{3} }} };
    const kept = try routing.snap.exclusions.resolve(view, a, &other_level, &.{}, .{}, routing.snap.candidates.Access{ .mask = .{ .auto = true } }, .none);
    try testing.expectEqual(0, kept.len);
    const result = try engine.run(&arena, .{}, .{ .origin = from, .destination = to }, search.Zero{}, .{});
    try expectWayPath(view, &fixture, result, .forward, &.{ "AB", "BC" });
    arena.reset();

    const endpoints = routing.search.endpoints;
    const ab = try directedBetween(view, &fixture, "A", "B");
    const ce = try directedBetween(view, &fixture, "C", "E");
    const start = snapLocation(&.{snapEdge(ab, 0.25, 0)}, &.{});
    const before = snapLocation(&.{snapEdge(bc, 0.25, 0)}, &.{});
    const after = snapLocation(&.{snapEdge(bc, 0.75, 0)}, &.{});
    const finish = snapLocation(&.{snapEdge(ce, 0.5, 0)}, &.{});
    const excluded = &[_]search.ExcludedEdge{.{ .id = bc, .percent_along = 0.5 }};
    const same_node = try engine.run(&arena, .{}, .{ .origin = from, .destination = from, .excluded = excluded }, search.Zero{}, .{});
    try testing.expectEqual(@as(f32, 0), same_node.best().cost);
    arena.reset();
    for ([_]search.Direction{ .forward, .reverse }) |direction| {
        const opts: endpoints.Options = .{ .costing = .auto, .direction = direction, .excluded = excluded };
        const arrives = try endpoints.route(&engine, &arena, RestrictionMotor{}, start, before, opts, search.Zero{}, .{});
        try testing.expectEqual(@as(f32, 0.25), arrives.segments[arrives.segments.len - 1].end);
        arena.reset();
        try testing.expectError(error.NoPath, endpoints.route(&engine, &arena, RestrictionMotor{}, start, after, opts, search.Zero{}, .{}));
        arena.reset();
        const leaves = try endpoints.route(&engine, &arena, RestrictionMotor{}, after, finish, opts, search.Zero{}, .{});
        try testing.expectEqual(@as(f32, 0.75), leaves.segments[0].begin);
        arena.reset();
        try testing.expectError(error.NoPath, endpoints.route(&engine, &arena, RestrictionMotor{}, before, finish, opts, search.Zero{}, .{}));
        arena.reset();
    }
    counting.resetCounts();
    _ = try endpoints.route(&engine, &arena, RestrictionMotor{}, start, before, .{ .costing = .auto, .excluded = excluded }, search.Zero{}, .{});
    try testing.expectEqual(0, counting.calls());
    arena.reset();
    try checkGurkaClosure(view, &fixture, middle, from, to, .{ bc, cb });
}

fn restrictionTiming(text: []const u8, invariant: bool) !search.Timing {
    return .{ .start = try graph.time_info.TimeInfo.fromLocal(null, text, graph.timezone.utc, graph.timezone.utc, 0, .none), .invariant = invariant };
}

fn expectWayPath(view: *const graph.reader.View, fixture: *const gurka.Map, result: search.Result, direction: search.Direction, expected: []const []const u8) !void {
    var index = result.index;
    for (0..expected.len) |i| {
        try testing.expect(index != search.no_index);
        const label = result.labels[index];
        const position = if (direction == .forward) expected.len - 1 - i else i;
        try testing.expectEqual(@as(u64, @intCast(fixture.findWay(expected[position]).?.id)), try view.wayId(label.edgeId()));
        index = label.pred;
    }
    try testing.expectEqual(search.no_index, index);
}

// Ported from test/gurka/test_time_dependent_restrictions.cc (Valhalla 3.9.3).
test "Gurka timed turn conditions switch the legal movement only within the window" {
    for ([_]bool{ false, true }) |only| {
        var storage: std.heap.ArenaAllocator = .init(testing.allocator);
        defer storage.deinit();
        const fixture = try @import("examples.zig").timedTurns(storage.allocator(), only);
        var built = try Built.assemble(fixture.osm, 2);
        defer built.deinit();
        const view = &built.bundle.view;
        try view.verify(.none, null);
        try testing.expect(view.restriction_conditions != null);
        try testing.expectEqual(1, built.stats.simple_turns.resolved);
        try testing.expectEqual(0, built.stats.simple_turns.deferred);
        const layout = try LayoutExpansionProbe.Layout.init(testing.allocator, view, .none);
        defer layout.deinit(testing.allocator);
        const a = try at(view, fixture.findNode("A").?.location.toFixed());
        const finish = try at(view, fixture.findNode(if (only) "D" else "F").?.location.toFixed());
        const first = try directedBetween(view, &fixture, "A", "B");
        const last = try directedBetween(view, &fixture, if (only) "B" else "C", if (only) "D" else "F");
        var engine = try RestrictionSearch.init(testing.allocator, view);
        defer engine.deinit();
        const CompactSearch = search.Search(RestrictionMotor, routing.search.queue.CompactQueue);
        var compact = try CompactSearch.init(testing.allocator, view);
        defer compact.deinit();
        var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
        defer arena.deinit();
        const cases = [_]struct { text: []const u8, active: bool }{
            .{ .text = "", .active = false },
            .{ .text = "2021-04-02T06:30", .active = false },
            .{ .text = "2021-04-02T14:00", .active = true },
            .{ .text = "2021-04-02T19:20", .active = false },
        };
        for (cases) |case| {
            for ([_]search.Direction{ .forward, .reverse }) |direction| {
                for ([_]bool{ false, true }) |invariant| {
                    errdefer std.debug.print("\nonly={any} date={s} direction={s} invariant={any}\n", .{ only, case.text, @tagName(direction), invariant });
                    const request: search.Request = .{ .origin = a, .destination = finish, .direction = direction, .timing = try restrictionTiming(case.text, invariant) };
                    const result = try engine.run(&arena, .{}, request, search.Zero{}, .{});
                    const path: []const []const u8 = if (only)
                        (if (case.active) &.{ "AB", "BC", "EC", "DE" } else &.{ "AB", "BD" })
                    else if (case.active)
                        &.{ "AB", "BD", "DE", "EC", "CF" }
                    else
                        &.{ "AB", "BC", "CF" };
                    try expectWayPath(view, &fixture, result, direction, path);
                    const expected_cost = result.best().cost;
                    arena.reset();
                    if (!invariant and request.timing.start.valid) {
                        const forward = direction == .forward;
                        const sweep: search.ExpansionRequest = .{
                            .origins = &.{if (forward) a else finish},
                            .direction = direction,
                            .timing = request.timing,
                            .limit = 128,
                        };
                        var probe: ExpansionProbe = .{ .target = if (forward) finish else a };
                        const baseline = try engine.expand(&arena, .{}, sweep, &probe, .{});
                        try testing.expectEqual(@as(?f32, expected_cost), probe.cost);
                        arena.reset();
                        var cached: LayoutExpansionProbe = .{ .layout = &layout, .probe = .{ .target = probe.target } };
                        try testing.expectEqualDeep(baseline, try engine.expand(&arena, .{}, sweep, &cached, .{}));
                        try testing.expectEqualDeep(probe, cached.probe);
                        arena.reset();
                        const candidate: routing.search.endpoints.Candidate = .{
                            .edge = if (forward) first else last,
                            .fraction = 0.4,
                            .score = 0,
                            .begin_node = false,
                            .end_node = false,
                        };
                        var from_cut = sweep;
                        from_cut.partial_origins = &.{&.{candidate}};
                        var expected: SettledTrace = .{};
                        var actual: SettledTrace = .{};
                        const expected_stats = try engine.expand(&arena, .{}, from_cut, &expected, .{});
                        arena.reset();
                        const actual_stats = try compact.expand(&arena, .{}, from_cut, &actual, .{});
                        try testing.expectEqualDeep(expected_stats, actual_stats);
                        try testing.expectEqualDeep(expected.events[0..expected.count], actual.events[0..actual.count]);
                        arena.reset();
                    }
                    if (!only) {
                        const endpoints = routing.search.endpoints;
                        const options: endpoints.Options = .{ .costing = .auto, .direction = direction, .timing = request.timing };
                        const from = snapLocation(&.{snapEdge(first, 0.25, 0)}, &.{});
                        const to = snapLocation(&.{snapEdge(last, 0.75, 0)}, &.{});
                        const partial = try endpoints.route(&engine, &arena, RestrictionMotor{}, from, to, options, search.Zero{}, .{});
                        try testing.expectEqual(path.len, partial.segments.len);
                        for (partial.segments, path) |segment, way| {
                            try testing.expectEqual(@as(u64, @intCast(fixture.findWay(way).?.id)), try view.wayId(segment.edge));
                        }
                        try testing.expectEqual(@as(f32, 0.25), partial.segments[0].begin);
                        try testing.expectEqual(@as(f32, 0.75), partial.segments[partial.segments.len - 1].end);
                        arena.reset();
                    }
                    if (only and case.active) {
                        const bicycle = try engine.run(&arena, .{ .modes = 4 }, request, search.Zero{}, .{});
                        try expectWayPath(view, &fixture, bicycle, direction, &.{ "AB", "BD" });
                        arena.reset();
                    }
                }
            }
        }
        if (!only) {
            const memory = storage.allocator();
            const bytes = try io.readFileAlloc(memory, "src/graph/timezones/iana-2026f.ztz", 4 << 20);
            const aligned = try memory.alignedAlloc(u8, .@"8", bytes.len);
            @memcpy(aligned, bytes);
            const rules = try graph.timezone.Rules.parse(aligned);
            const zones = try memory.alloc(graph.timezone.Id, view.nodes.len);
            @memset(zones, graph.timezone.utc);
            zones[(try view.edge(first)).head] = try rules.id("America/Los_Angeles");
            var zoned = view.*;
            zoned.node_timezones = zones;
            zoned.tz_rules = rules;
            var zoned_engine = try RestrictionSearch.init(testing.allocator, &zoned);
            defer zoned_engine.deinit();
            const zoned_cases = [_]struct { utc: []const u8, path: []const []const u8 }{
                .{ .utc = "2021-04-02T11:00", .path = &.{ "AB", "BC", "CF" } }, // 04:00 at B
                .{ .utc = "2021-04-02T17:00", .path = &.{ "AB", "BD", "DE", "EC", "CF" } }, // 10:00 at B
                .{ .utc = "2021-04-03T03:00", .path = &.{ "AB", "BC", "CF" } }, // 20:00 at B
            };
            for (zoned_cases) |case| {
                for ([_]search.Direction{ .forward, .reverse }) |direction| {
                    const result = try zoned_engine.run(&arena, .{}, .{
                        .origin = a,
                        .destination = finish,
                        .direction = direction,
                        .timing = try restrictionTiming(case.utc, false),
                    }, search.Zero{}, .{});
                    try expectWayPath(&zoned, &fixture, result, direction, case.path);
                    arena.reset();
                }
            }
        }
    }
}

// Ported from test/gurka/test_time_dependent_tags.cc (Valhalla 3.9.3).
test "Gurka legacy turn windows support hours, weekdays and wrapping dates" {
    const cases = [_]struct { tags: gurka.Tags, active: [5]bool = @splat(false) }{
        .{
            .tags = &.{ .{ .key = "restriction", .value = "no_left_turn" }, .{ .key = "hour_on", .value = "07:00" }, .{ .key = "hour_off", .value = "19:00" } },
            .active = .{ false, true, false, true, false },
        },
        .{
            .tags = &.{ .{ .key = "restriction", .value = "no_left_turn" }, .{ .key = "day_on", .value = "Monday" }, .{ .key = "day_off", .value = "Friday" } },
            .active = .{ true, true, true, false, false },
        },
        .{
            .tags = &.{
                .{ .key = "restriction", .value = "no_left_turn" }, .{ .key = "day_on", .value = "Monday" },  .{ .key = "day_off", .value = "Friday" },
                .{ .key = "hour_on", .value = "07:00" },            .{ .key = "hour_off", .value = "19:00" },
            },
            .active = .{ false, true, false, false, false },
        },
        .{
            .tags = &.{.{ .key = "restriction:conditional", .value = "no_left_turn @ (Apr 24-Apr 21 7:00-19:00)" }},
            .active = .{ false, false, false, true, false },
        },
        .{ .tags = &.{ .{ .key = "restriction", .value = "no_left_turn" }, .{ .key = "day_on", .value = "Thursday" } } },
        .{ .tags = &.{ .{ .key = "restriction", .value = "no_left_turn" }, .{ .key = "day_off", .value = "Thursday" } } },
        .{ .tags = &.{ .{ .key = "restriction", .value = "no_left_turn" }, .{ .key = "hour_on", .value = "07:00" } } },
        .{ .tags = &.{ .{ .key = "restriction", .value = "no_left_turn" }, .{ .key = "hour_off", .value = "19:00" } } },
    };
    const dates = [_][]const u8{ "2021-04-22T06:30", "2021-04-22T14:00", "2021-04-22T23:00", "2021-04-25T14:00", "2021-04-25T23:00" };
    for (cases) |case| {
        var storage: std.heap.ArenaAllocator = .init(testing.allocator);
        defer storage.deinit();
        const a = storage.allocator();
        const motorway: gurka.Tags = &.{.{ .key = "highway", .value = "motorway" }};
        const layout = try gurka.mapToCoordinates("D----B----A\n|    |\n|    |\nE----C----F", 10);
        const tags = try a.alloc(gurka.Tag, case.tags.len + 1);
        tags[0] = .{ .key = "type", .value = "restriction" };
        @memcpy(tags[1..], case.tags);
        const fixture = try gurka.Map.init(a, layout, &.{
            .{ .label = "AB", .tags = motorway }, .{ .label = "BC", .tags = motorway }, .{ .label = "BD", .tags = motorway },
            .{ .label = "CF", .tags = motorway }, .{ .label = "DE", .tags = motorway }, .{ .label = "EC", .tags = motorway },
        }, &.{}, &.{.{
            .tags = tags,
            .members = &.{ .{ .kind = .way, .ref = "AB", .role = "from" }, .{ .kind = .node, .ref = "B", .role = "via" }, .{ .kind = .way, .ref = "BC", .role = "to" } },
        }});
        var built = try Built.assemble(fixture.osm, 1);
        defer built.deinit();
        const view = &built.bundle.view;
        const from = try at(view, fixture.findNode("A").?.location.toFixed());
        const to = try at(view, fixture.findNode("F").?.location.toFixed());
        var engine = try RestrictionSearch.init(testing.allocator, view);
        defer engine.deinit();
        var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
        defer arena.deinit();
        for (dates, case.active) |date, active| {
            const clock = try restrictionTiming(date, false);
            for ([_]search.Direction{ .forward, .reverse }) |direction| {
                const path = try engine.run(&arena, .{}, .{ .origin = from, .destination = to, .direction = direction, .timing = clock }, search.Zero{}, .{});
                try expectWayPath(view, &fixture, path, direction, if (active) &.{ "AB", "BD", "DE", "EC", "CF" } else &.{ "AB", "BC", "CF" });
                arena.reset();
            }
        }
    }
}

test "time-dependent search keeps distinct arrival times in both directions" {
    const Detour = struct {
        shortcut: format.EdgeId,
        around: [2]u64,

        pub fn edgeCost(self: @This(), view: *const graph.reader.View, id: format.EdgeId, edge: *const format.EdgeHot, _: search.Direction) !Cost {
            if (!(try view.class(edge.cls.class_id)).forwardAccess().auto) return .forbidden;
            if (id == self.shortcut) return .{ .cost = 1, .secs = 10 };
            const way = try view.wayId(id);
            return .{ .cost = 2, .secs = if (way == self.around[0] or way == self.around[1]) 80 else 20 };
        }

        pub fn turnCost(_: @This(), _: *const graph.reader.View, _: search.Transition, _: search.Label, _: search.Direction) !Cost {
            return .{};
        }
    };
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const road: gurka.Tags = &.{ .{ .key = "highway", .value = "residential" }, .{ .key = "oneway", .value = "yes" } };
    const layout = try gurka.mapToCoordinates(
        \\A--V--W-----X--Y--Z
        \\      |    /
        \\      B----
    , 10);
    const early: gurka.Tags = &.{ road[0], road[1], .{ .key = "motor_vehicle:conditional", .value = "no @ (Tu 11:57-11:59)" } };
    const late: gurka.Tags = &.{ road[0], road[1], .{ .key = "motor_vehicle:conditional", .value = "no @ (Mo 12:00-12:02)" } };
    const fixture = try gurka.Map.init(a, layout, &.{
        .{ .label = "AV", .tags = early },
        .{ .label = "VW", .tags = road },
        .{ .label = "WX", .tags = road },
        .{ .label = "WB", .tags = road },
        .{ .label = "BX", .tags = road },
        .{ .label = "XY", .tags = road },
        .{ .label = "YZ", .tags = late },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    const from = try at(view, fixture.findNode("A").?.location.toFixed());
    const to = try at(view, fixture.findNode("Z").?.location.toFixed());
    const kernel: Detour = .{
        .shortcut = try directedBetween(view, &fixture, "W", "X"),
        .around = .{ @intCast(fixture.findWay("WB").?.id), @intCast(fixture.findWay("BX").?.id) },
    };
    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    var engine = try search.Search(Detour, routing.search.queue.Heap).init(testing.allocator, view);
    defer engine.deinit();
    for ([_]search.Direction{ .forward, .reverse }) |direction| {
        var request: search.Request = .{ .origin = from, .destination = to, .direction = direction };
        const untimed = try engine.run(&arena, kernel, request, search.Zero{}, .{});
        try expectWayPath(view, &fixture, untimed, direction, &.{ "AV", "VW", "WX", "XY", "YZ" });
        arena.reset();
        // The short way comes to the last gate 70 seconds after noon, or to
        // the first one as long before it. The long way takes 220 seconds.
        request.timing = try restrictionTiming(if (direction == .forward) "2026-11-02T12:00" else "2026-11-03T12:00", false);
        const timed = try engine.run(&arena, kernel, request, search.Zero{}, .{});
        try expectWayPath(view, &fixture, timed, direction, &.{ "AV", "VW", "WB", "BX", "XY", "YZ" });
        try testing.expectEqual(@as(f32, 12), timed.best().cost);
        arena.reset();
        request.timing.invariant = true;
        const invariant = engine.run(&arena, kernel, request, search.Zero{}, .{});
        if (direction == .forward) try testing.expectError(error.NoPath, invariant) else try expectWayPath(view, &fixture, try invariant, direction, &.{ "AV", "VW", "WX", "XY", "YZ" });
        arena.reset();
    }
}

test "via-way relation annotations follow the pinned untimed representation" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var fixture = try @import("examples.zig").multiViaTurns(a);
    const relations = try a.dupe(gurka.OsmRelation, fixture.osm.relations);
    const tags = try a.alloc(gurka.Tag, relations[0].tags.len + 1);
    @memcpy(tags[0 .. tags.len - 1], relations[0].tags);
    tags[tags.len - 1] = .{ .key = "restriction:conditional", .value = "no_straight_on @ (Mo-Fr 07:00-19:00)" };
    relations[0].tags = tags;
    fixture.osm.relations = relations;
    var built = try Built.assemble(fixture.osm, 2);
    defer built.deinit();
    const view = &built.bundle.view;
    try testing.expect(view.restriction_conditions == null);
    const states = view.restriction_automaton orelse return error.MissingTestRestriction;
    var ordinary: usize = 0;
    for (states) |state| {
        if (state.attr.forbidden & 1 != 0) ordinary += 1;
    }
    try testing.expectEqual(2, ordinary);
}

test "probable via ways use the mode mask and threshold without a clock" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var fixture = try @import("examples.zig").multiViaTurns(a);
    const relations = try a.dupe(gurka.OsmRelation, fixture.osm.relations);
    relations[0].tags = &.{
        .{ .key = "type", .value = "restriction" },
        .{ .key = "restriction:probable", .value = "no_straight_on @ probability=75" },
        .{ .key = "except", .value = "bus" },
    };
    fixture.osm.relations = relations;
    var built = try Built.assemble(fixture.osm, 2);
    defer built.deinit();
    const view = &built.bundle.view;
    try view.verify(.none, null);
    const conditions = view.restriction_conditions orelse return error.MissingTestRestriction;
    try testing.expectEqual(2, conditions.len);
    const bus: u16 = @bitCast(graph.constants.AccessMask{ .bus = true });
    for (conditions) |condition| {
        try testing.expectEqual(75, condition.attr.probability);
        try testing.expectEqual(0, condition.domain);
        try testing.expectEqual(0, condition.attr.modes & bus);
    }
    const from = try at(view, fixture.findNode("A").?.location.toFixed());
    const to = try at(view, fixture.findNode("E").?.location.toFixed());
    var engine = try RestrictionSearch.init(testing.allocator, view);
    defer engine.deinit();
    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    for ([_]search.Direction{ .forward, .reverse }) |direction| {
        const request: search.Request = .{ .origin = from, .destination = to, .direction = direction };
        for ([_]RestrictionMotor{ .{ .probability = 0 }, .{ .probability = 75 }, .{ .probability = 76 }, .{ .probability = 75, .modes = bus } }) |kernel| {
            const result = try engine.run(&arena, kernel, request, search.Zero{}, .{});
            const blocked = kernel.modes != bus and kernel.probability == 75;
            try expectWayPath(view, &fixture, result, direction, if (blocked)
                &.{ "AX", "XY", "YC", "CD", "DE" }
            else
                &.{ "AB", "BMC", "BMC", "CD", "DE" });
            arena.reset();
        }
    }
}

// Ported from test/gurka/test_conditional_restrictions.cc.
test "Gurka conditional access distinguishes unknown time, modes and destination traffic" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const fixture = try @import("examples.zig").conditionalAccess(storage.allocator());
    var built = try Built.assemble(fixture.osm, 2);
    defer built.deinit();
    const view = &built.bundle.view;
    try view.verify(.none, null);
    const ab = try directedBetween(view, &fixture, "A", "B");
    try testing.expect((try view.coldRecord(ab)).access_limits.len > 17);
    const all = try directedBetween(view, &fixture, "S", "T");
    const all_class = try view.class((try view.edge(all)).cls.class_id);
    try testing.expectEqual(4095, all_class.detail.access_restriction);
    try testing.expectEqual(1, (try view.edge(all)).cls.cold_checks);
    var engine = try RestrictionSearch.init(testing.allocator, view);
    defer engine.deinit();
    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();

    const cases = [_]struct {
        from: []const u8,
        to: []const u8,
        date: []const u8,
        modes: u16 = 1,
        path: ?[]const []const u8,
        forward_only: bool = false,
    }{
        .{ .from = "A", .to = "E", .date = "", .path = &.{ "AB", "BC", "CE" } },
        .{ .from = "A", .to = "E", .date = "2020-04-15T06:00", .path = &.{ "AB", "BC", "CE" } },
        .{ .from = "A", .to = "E", .date = "2020-04-02T12:00", .path = &.{ "AB", "BC", "CE" }, .forward_only = true },
        .{ .from = "A", .to = "E", .date = "", .modes = 4, .path = &.{ "AD", "DE" } },
        .{ .from = "A", .to = "E", .date = "2020-04-02T12:00", .modes = 4, .path = &.{ "AD", "DE" }, .forward_only = true },
        .{ .from = "A", .to = "E", .date = "2020-04-02T20:00", .modes = 4, .path = null, .forward_only = true },
        .{ .from = "A", .to = "E", .date = "", .modes = 2, .path = &.{ "AD", "DE" } },
        .{ .from = "A", .to = "E", .date = "2020-04-02T20:00", .modes = 2, .path = &.{ "AD", "DE" }, .forward_only = true },
        .{ .from = "A", .to = "E", .date = "2020-04-02T12:00", .modes = 2, .path = null, .forward_only = true },
        .{ .from = "F", .to = "I", .date = "2020-04-04T20:00", .path = &.{ "FG", "GH", "HI" } },
        .{ .from = "F", .to = "I", .date = "2020-04-04T12:00", .path = &.{ "FG", "GH", "HI" } },
        .{ .from = "F", .to = "J", .date = "2020-04-04T20:00", .path = &.{ "FG", "GH", "HI", "IJ" } },
        .{ .from = "F", .to = "J", .date = "2020-04-04T12:00", .path = &.{ "FG", "GH", "HI", "IJ" } },
        .{ .from = "I", .to = "L", .date = "2020-04-04T20:00", .path = &.{ "IJ", "JM", "MN", "NK", "KL" } },
        .{ .from = "I", .to = "L", .date = "2020-04-04T12:00", .path = &.{ "IJ", "JK", "KL" } },
    };
    for (cases) |case| {
        errdefer std.debug.print("\n{s} to {s}, {s}, mode {d}\n", .{ case.from, case.to, case.date, case.modes });
        const origin = try at(view, fixture.findNode(case.from).?.location.toFixed());
        const destination = try at(view, fixture.findNode(case.to).?.location.toFixed());
        for ([_]search.Direction{ .forward, .reverse }) |direction| {
            // These pinned cases supply departure time. The other cases exercise both directions.
            if (case.forward_only and direction == .reverse) continue;
            const request: search.Request = .{ .origin = origin, .destination = destination, .direction = direction, .timing = try restrictionTiming(case.date, false) };
            const kernel: RestrictionMotor = .{ .modes = case.modes, .destination_penalty = if (case.modes == 1) 2000 else 0 };
            const result = engine.run(&arena, kernel, request, search.Zero{}, .{});
            if (case.path) |expected| {
                try expectWayPath(view, &fixture, try result, direction, expected);
            } else try testing.expectError(error.NoPath, result);
            arena.reset();
        }
    }
    const r = try at(view, fixture.findNode("R").?.location.toFixed());
    const u = try at(view, fixture.findNode("U").?.location.toFixed());
    for ([_]u16{ 1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 1024 }) |mode| {
        for ([_]search.Direction{ .forward, .reverse }) |direction| {
            var request: search.Request = .{ .origin = r, .destination = u, .direction = direction };
            const kernel: RestrictionMotor = .{ .modes = mode, .ignore_access = true };
            const expected = &.{ "RS", "ST", "TU" };
            const unknown = try engine.run(&arena, kernel, request, search.Zero{}, .{});
            try expectWayPath(view, &fixture, unknown, direction, expected);
            arena.reset();
            request.timing = try restrictionTiming("2020-04-02T12:00", false);
            const outside = try engine.run(&arena, kernel, request, search.Zero{}, .{});
            try expectWayPath(view, &fixture, outside, direction, expected);
            arena.reset();
            request.timing = try restrictionTiming("2020-04-02T20:00", false);
            try testing.expectError(error.NoPath, engine.run(&arena, kernel, request, search.Zero{}, .{}));
            arena.reset();
            const ignored = try engine.run(&arena, .{ .modes = mode, .ignore = true, .ignore_access = true }, request, search.Zero{}, .{});
            try expectWayPath(view, &fixture, ignored, direction, expected);
            arena.reset();
        }
    }
    try checkTimedDeadEnd(view, &fixture);
}

const SettledTrace = struct {
    events: [128]search.ExpansionVisit = undefined,
    count: usize = 0,

    pub fn visit(self: *SettledTrace, event: search.ExpansionVisit) !search.ExpansionDecision {
        if (self.count == self.events.len) return error.TestSweepLimit;
        self.events[self.count] = event;
        self.count += 1;
        return .expand;
    }
};

const ExpansionProbe = struct {
    target: format.NodeId,
    edge: ?format.EdgeId = null,
    cost: ?f32 = null,
    arrivals: usize = 0,

    pub fn visit(self: *ExpansionProbe, event: search.ExpansionVisit) !search.ExpansionDecision {
        if (event.node == self.target and self.cost == null) self.cost = event.label.cost;
        if (self.edge != null and self.edge.? == event.label.edgeId()) self.arrivals += 1;
        return .expand;
    }
};

const LayoutExpansionProbe = struct {
    const Layout = routing.search.isochrone.MovementLayout;
    layout: *const Layout,
    probe: ExpansionProbe,

    pub fn movementLayout(self: *@This()) *const Layout {
        return self.layout;
    }

    pub fn visit(self: *@This(), event: search.ExpansionVisit) !search.ExpansionDecision {
        return self.probe.visit(event);
    }
};

fn checkTimedDeadEnd(view: *const graph.reader.View, fixture: *const gurka.Map) !void {
    const tu = try directedBetween(view, fixture, "T", "U");
    const ut = try view.oppEdge(tu);
    try testing.expect((try view.class((try view.edge(tu)).cls.class_id)).flags.dead_end);
    try testing.expect(!(try view.class((try view.edge(ut)).cls.class_id)).flags.dead_end);

    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    var engine = try RestrictionSearch.init(testing.allocator, view);
    defer engine.deinit();
    const layout = try LayoutExpansionProbe.Layout.init(testing.allocator, view, .none);
    defer layout.deinit(testing.allocator);
    const origin = try at(view, fixture.findNode("R").?.location.toFixed());
    const destination = try at(view, fixture.findNode("U").?.location.toFixed());
    for ([_]search.Direction{ .forward, .reverse }) |direction| {
        var request: search.Request = .{ .origin = origin, .destination = destination, .direction = direction };
        const from = if (direction == .forward) origin else destination;
        const to = if (direction == .forward) destination else origin;
        request.timing = try restrictionTiming("2026-03-09T06:00", false);
        try testing.expectError(error.NoPath, engine.run(&arena, .{}, request, search.Zero{}, .{}));
        arena.reset();
        var blocked: ExpansionProbe = .{ .target = to };
        const expansion_request: search.ExpansionRequest = .{ .origins = &.{from}, .direction = direction, .timing = request.timing };
        const closed_stats = try engine.expand(&arena, .{}, expansion_request, &blocked, .{});
        try testing.expectEqual(@as(?f32, null), blocked.cost);
        arena.reset();
        var compact_blocked: LayoutExpansionProbe = .{ .layout = &layout, .probe = .{ .target = to } };
        try testing.expectEqualDeep(closed_stats, try engine.expand(&arena, .{}, expansion_request, &compact_blocked, .{}));
        try testing.expectEqualDeep(blocked, compact_blocked.probe);
        arena.reset();
        request.timing = try restrictionTiming("2026-01-12T08:00", false);
        const open = try engine.run(&arena, .{}, request, search.Zero{}, .{});
        try expectWayPath(view, fixture, open, direction, &.{ "RS", "ST", "TU" });
        const expected = open.best().cost;
        arena.reset();
        var reachable: ExpansionProbe = .{ .target = to };
        var timed = expansion_request;
        timed.timing = request.timing;
        const open_stats = try engine.expand(&arena, .{}, timed, &reachable, .{});
        try testing.expectEqual(expected, reachable.cost.?);
        arena.reset();
        var compact_reachable: LayoutExpansionProbe = .{ .layout = &layout, .probe = .{ .target = to } };
        try testing.expectEqualDeep(open_stats, try engine.expand(&arena, .{}, timed, &compact_reachable, .{}));
        try testing.expectEqualDeep(reachable, compact_reachable.probe);
        arena.reset();
        try testing.expectError(error.Cancelled, engine.expand(&arena, .{}, timed, &reachable, .{ .deadline = .{ .at_ns = 0 } }));
    }
}

// Ported from test/gurka/test_only_restrictions.cc (Valhalla 3.9.3).
test "Gurka complex only turns forbid leaving every prefix in both searches" {
    const examples = @import("examples.zig");
    for (std.enums.values(examples.OnlyTurns)) |scenario| {
        var storage: std.heap.ArenaAllocator = .init(testing.allocator);
        defer storage.deinit();
        const fixture = try examples.onlyTurns(storage.allocator(), scenario);
        var built = try Built.assemble(fixture.osm, 2);
        defer built.deinit();
        const view = &built.bundle.view;
        try view.verify(.none, null);
        try testing.expect(view.restriction_automaton != null);
        var engine = try RestrictionSearch.init(testing.allocator, view);
        defer engine.deinit();
        var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
        defer arena.deinit();
        const cases = switch (scenario) {
            .straight => "ABCDEF",
            .one_neighbour => "BCDE1",
            .many_neighbours => "ABCDEF12345",
        };
        for (cases) |from| {
            for (cases) |to| {
                if (from == to) continue;
                const blocked = switch (scenario) {
                    .straight => false,
                    .one_neighbour => from == 'B' and to == '1',
                    .many_neighbours => (from == 'A' or from == 'B') and std.ascii.isDigit(to),
                };
                if (!blocked and scenario != .straight and to != 'E') continue;
                const origin = try at(view, fixture.findNode(&.{from}).?.location.toFixed());
                const destination = try at(view, fixture.findNode(&.{to}).?.location.toFixed());
                for ([_]search.Direction{ .forward, .reverse }) |direction| {
                    const request: search.Request = .{ .origin = origin, .destination = destination, .direction = direction };
                    const result = engine.run(&arena, .{}, request, search.Zero{}, .{});
                    if (blocked) {
                        try testing.expectError(error.NoPath, result);
                        _ = try engine.run(&arena, .{ .ignore = true }, request, search.Zero{}, .{});
                    } else {
                        try testing.expect((try result).best().cost > 0);
                    }
                    arena.reset();
                }
            }
        }
    }
}

test "Gurka split via ways preserve a more expensive legal label on the same edge" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const fixture = try @import("examples.zig").multiViaTurns(storage.allocator());
    var built = try Built.assemble(fixture.osm, 2);
    defer built.deinit();
    const view = &built.bundle.view;
    try view.verify(.none, null);
    const states = view.restriction_automaton orelse return error.MissingTestRestriction;
    const ab = try directedBetween(view, &fixture, "A", "B");
    const ax = try directedBetween(view, &fixture, "A", "X");
    const bm = try directedBetween(view, &fixture, "B", "M");
    const mc = try directedBetween(view, &fixture, "M", "C");
    const cd = try directedBetween(view, &fixture, "C", "D");
    const de = try directedBetween(view, &fixture, "D", "E");
    const first = try view.class((try view.edge(ab)).cls.class_id);
    const last = try view.class((try view.edge(de)).cls.class_id);
    try testing.expect(first.restrictions.start & 1 != 0 and last.restrictions.end & 1 != 0);
    try testing.expect(first.restrictions.start & 4 == 0 and last.restrictions.end & 4 == 0);
    var complete: usize = 0;
    for (states) |state| {
        if (state.attr.forbidden & 1 != 0) {
            try testing.expectEqual(5, state.attr.depth);
            complete += 1;
        }
    }
    try testing.expectEqual(2, complete);
    const origin = try at(view, fixture.findNode("A").?.location.toFixed());
    const destination = try at(view, fixture.findNode("E").?.location.toFixed());
    var engine = try RestrictionSearch.init(testing.allocator, view);
    defer engine.deinit();
    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    const endpoints = routing.search.endpoints;
    const from = snapLocation(&.{snapEdge(ab, 0.25, 0)}, &.{});
    const midway = snapLocation(&.{snapEdge(cd, 0.75, 0)}, &.{});
    const after = snapLocation(&.{snapEdge(de, 0.75, 0)}, &.{});
    for ([_]search.Direction{ .forward, .reverse }) |direction| {
        const request: search.Request = .{ .origin = origin, .destination = destination, .direction = direction };
        const limited = try engine.run(&arena, .{}, request, search.Zero{}, .{});
        const cost = limited.best().cost;
        var at_label = limited.best();
        while (at_label.pred != search.no_index and direction == .forward) at_label = &limited.labels[at_label.pred];
        try testing.expectEqual(ax, at_label.edgeId());
        arena.reset();
        var probe: ExpansionProbe = .{
            .target = if (direction == .forward) destination else origin,
            .edge = if (direction == .forward) cd else null,
        };
        _ = try engine.expand(&arena, .{}, .{
            .origins = &.{if (direction == .forward) origin else destination},
            .direction = direction,
        }, &probe, .{});
        try testing.expectEqual(cost, probe.cost.?);
        if (direction == .forward) try testing.expect(probe.arrivals >= 2);
        arena.reset();
        const ignored = try engine.run(&arena, .{ .ignore = true }, request, search.Zero{}, .{});
        try testing.expect(ignored.best().cost < cost);
        arena.reset();
        const bicycle = try engine.run(&arena, .{ .modes = 4 }, request, search.Zero{}, .{});
        try testing.expect(bicycle.best().cost < cost);
        arena.reset();
        const options: endpoints.Options = .{ .costing = .auto, .direction = direction };
        const partial = try endpoints.route(&engine, &arena, RestrictionMotor{}, from, midway, options, search.Zero{}, .{});
        try testing.expectEqualSlices(endpoints.Segment, &.{
            .{ .edge = ab, .begin = 0.25, .end = 1 },
            .{ .edge = bm, .begin = 0, .end = 1 },
            .{ .edge = mc, .begin = 0, .end = 1 },
            .{ .edge = cd, .begin = 0, .end = 0.75 },
        }, partial.segments);
        arena.reset();
        try testing.expectError(error.NoPath, endpoints.route(&engine, &arena, RestrictionMotor{}, from, after, options, search.Zero{}, .{}));
        arena.reset();
    }
}

test "turn restriction history crosses junction aliases without steady-state heap calls" {
    const leaf_count = 34;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const nodes = try a.alloc(gurka.OsmNode, leaf_count + 2);
    for (nodes, 0..) |*node, i| {
        node.* = .{
            .id = @intCast(i + 1),
            .label = "",
            .location = .{ .lat = 0, .lng = @as(f64, @floatFromInt(i)) * 0.001 },
            .tags = &.{},
        };
    }
    const tags: gurka.Tags = &.{ .{ .key = "highway", .value = "primary" }, .{ .key = "oneway", .value = "yes" } };
    const ways = try a.alloc(gurka.OsmWay, leaf_count + 1);
    for (ways[0..leaf_count], nodes[1 .. leaf_count + 1], 0..) |*way, node, i| {
        const refs: [2]i64 = if (i == 0) .{ node.id, nodes[0].id } else .{ nodes[0].id, node.id };
        way.* = .{ .id = @intCast(i + 1), .label = "", .tags = tags, .refs = try a.dupe(i64, &refs) };
    }
    ways[leaf_count] = .{ .id = leaf_count + 1, .label = "", .tags = tags, .refs = &.{ leaf_count + 1, leaf_count + 2 } };
    for ([_]bool{ false, true }) |node_via| {
        var built = try Built.assemble(.{ .nodes = nodes, .ways = ways, .relations = &.{.{
            .id = 1,
            .members = &.{
                .{ .kind = .way, .id = 1, .role = "from" },
                .{ .kind = if (node_via) .node else .way, .id = if (node_via) 1 else leaf_count, .role = "via" },
                .{ .kind = .way, .id = if (node_via) leaf_count else leaf_count + 1, .role = "to" },
            },
            .tags = &.{ .{ .key = "type", .value = "restriction" }, .{ .key = if (node_via) "restriction:motorcar" else "restriction", .value = "no_right_turn" } },
        }} }, 2);
        defer built.deinit();
        const view = &built.bundle.view;
        try testing.expectEqual(1, built.stats.connectors);
        try testing.expect(if (node_via) view.turn_restrictions != null else view.restriction_automaton != null);
        const layout = try LayoutExpansionProbe.Layout.init(testing.allocator, view, .none);
        defer layout.deinit(testing.allocator);
        const origin = try at(view, nodes[1].location.toFixed());
        const destination = try at(view, nodes[nodes.len - 1].location.toFixed());
        var counting = routing.infra.arena.CountingAllocator.init(testing.allocator);
        var engine = try RestrictionSearch.init(counting.allocator(), view);
        defer engine.deinit();
        var arena = routing.infra.arena.Arena.init(counting.allocator(), .{});
        defer arena.deinit();
        for (0..3) |round| {
            if (round == 1) counting.resetCounts();
            for ([_]search.Direction{ .forward, .reverse }) |direction| {
                const request: search.Request = .{ .origin = origin, .destination = destination, .direction = direction };
                try testing.expectError(error.NoPath, engine.run(&arena, .{}, request, search.Zero{}, .{}));
                arena.reset();
                const expansion_request: search.ExpansionRequest = .{
                    .origins = &.{if (direction == .forward) origin else destination},
                    .direction = direction,
                };
                var probe: ExpansionProbe = .{ .target = if (direction == .forward) destination else origin };
                const normal = try engine.expand(&arena, .{}, expansion_request, &probe, .{});
                try testing.expectEqual(@as(?f32, null), probe.cost);
                arena.reset();
                var compact_probe: LayoutExpansionProbe = .{ .layout = &layout, .probe = .{ .target = probe.target } };
                try testing.expectEqualDeep(normal, try engine.expand(&arena, .{}, expansion_request, &compact_probe, .{}));
                try testing.expectEqualDeep(probe, compact_probe.probe);
                arena.reset();
                _ = try engine.expand(&arena, .{ .ignore = true }, expansion_request, &probe, .{});
                try testing.expect(probe.cost != null);
                arena.reset();
                const path = try engine.run(&arena, .{ .ignore = true }, request, search.Zero{}, .{});
                var label = path.best();
                var crossed = false;
                while (label.pred != search.no_index) : (label = &path.labels[label.pred]) {
                    const edge = try view.edge(label.edgeId());
                    crossed = crossed or (try view.class(edge.cls.class_id)).flags.node_connector;
                }
                try testing.expect(crossed);
                arena.reset();
            }
        }
        try testing.expectEqual(0, counting.calls());
    }
}

test "pedestrian streets and roads only walkers may use end up as footways" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const layout = try gurka.mapToCoordinates("A---B---C---D", 100);
    const fixture = try gurka.Map.init(arena.allocator(), layout, &.{
        .{ .label = "AB", .tags = &.{.{ .key = "highway", .value = "pedestrian" }} },
        .{ .label = "BC", .tags = &.{
            .{ .key = "highway", .value = "residential" }, .{ .key = "motor_vehicle", .value = "no" },
            .{ .key = "bicycle", .value = "no" },          .{ .key = "foot", .value = "yes" },
        } },
        .{ .label = "CD", .tags = &.{.{ .key = "highway", .value = "residential" }} },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    for ([_][2][]const u8{ .{ "A", "B" }, .{ "B", "C" }, .{ "C", "D" } }, [_]graph.constants.Use{ .footway, .footway, .road }) |ends, use| {
        const class = try view.class((try view.edge(try directedBetween(view, &fixture, ends[0], ends[1]))).cls.class_id);
        try testing.expectEqual(@as(u8, @backingInt(use)), @as(u8, class.category.use));
    }
}

test "country defaults apply within borders and preserve explicitly tagged modes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const fixture = try @import("examples.zig").countryAccess(arena.allocator());
    var built = try Built.assembleWithOptions(fixture.osm, .{ .scratch_dir = "", .workers = 2, .drive_side = .left });
    defer built.deinit();
    const view = &built.bundle.view;
    const qr = try directedBetween(view, &fixture, "Q", "R");
    const uv = try directedBetween(view, &fixture, "U", "V");
    const st = try directedBetween(view, &fixture, "S", "T");
    const rs = try directedBetween(view, &fixture, "R", "S");
    const wx = try directedBetween(view, &fixture, "W", "X");
    const cycleway = try view.class((try view.edge(qr)).cls.class_id);
    try testing.expectEqual(774, cycleway.access.forward);
    try testing.expectEqual(774, cycleway.access.reverse);
    const oneway = try view.class((try view.edge(uv)).cls.class_id);
    try testing.expectEqual(774, oneway.access.forward);
    try testing.expectEqual(258, oneway.access.reverse);

    const trunk = try view.class((try view.edge(st)).cls.class_id);
    const trunk_access: graph.constants.AccessMask = @bitCast(trunk.access.forward);
    try testing.expect(trunk_access.pedestrian and trunk_access.wheelchair and !trunk_access.bicycle and !trunk_access.moped);
    try testing.expect(!trunk.flags.country_crossing);
    const crossing = try view.class((try view.edge(rs)).cls.class_id);
    const opposing = try view.class((try view.edge(try view.oppEdge(rs))).cls.class_id);
    const crossing_access: graph.constants.AccessMask = @bitCast(crossing.access.forward);
    try testing.expect(crossing.flags.country_crossing and opposing.flags.country_crossing and crossing_access.bicycle);
    const motorroad = try view.class((try view.edge(wx)).cls.class_id);
    const motorroad_access: graph.constants.AccessMask = @bitCast(motorroad.access.forward);
    try testing.expect(!motorroad_access.pedestrian and !motorroad_access.bicycle and !motorroad_access.moped);
    const q = try at(view, fixture.findNode("Q").?.location.toFixed());
    try testing.expect(!(try view.node(q)).attr.drive_on_left);

    var disabled = try Built.assembleWithOptions(fixture.osm, .{ .scratch_dir = "", .apply_country_overrides = false });
    defer disabled.deinit();
    const other = &disabled.bundle.view;
    const other_cycleway = try other.class((try other.edge(try directedBetween(other, &fixture, "Q", "R"))).cls.class_id);
    try testing.expectEqual(516, other_cycleway.access.forward);
    const other_border = try other.class((try other.edge(try directedBetween(other, &fixture, "R", "S"))).cls.class_id);
    try testing.expect(other_border.flags.country_crossing);
}

test "assembled admin assignments follow stitched boundaries, holes and islands" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const fixture = try @import("examples.zig").adminBoundaries(arena.allocator());
    var result = try Built.assemble(fixture.osm, 4);
    defer result.deinit();
    const view = &result.bundle.view;
    try view.verify(.none, null);
    try testing.expectEqual(3, view.admin_index.?.regions.len);
    const cases = [_]struct { label: []const u8, iso: []const u8, state: []const u8, left: bool }{
        .{ .label = "Q", .iso = "GB", .state = "TST", .left = true },
        .{ .label = "S", .iso = "BE", .state = "", .left = false },
        .{ .label = "U", .iso = "GB", .state = "", .left = true },
        .{ .label = "W", .iso = "GB", .state = "", .left = true },
    };
    for (cases) |case| {
        const point = fixture.findNode(case.label).?.location;
        const id = try at(view, point.toFixed());
        const area = try view.nodeAdmin(id);
        try testing.expectEqualStrings(case.iso, area.country_iso);
        try testing.expectEqualStrings(case.state, area.state_iso);
        // Valhalla gives W its tile's sole region. The point is outside the polygon.
        const at_point = try view.adminAt(point, .none);
        if (std.mem.eql(u8, case.label, "W"))
            try testing.expectEqualStrings("", at_point.country_iso)
        else
            try testing.expectEqualDeep(area, at_point);
        try testing.expectEqual(case.left, (try view.node(id)).attr.drive_on_left);
    }
    try testing.expectEqualStrings("TST", (try view.adminAt(.init(2, 44.6), .none)).state_iso);
    try testing.expectEqualStrings("GB", (try view.adminAt(.init(4, 44.6), .none)).country_iso);
    try testing.expectEqualStrings("", (try view.adminAt(.init(4, 45.1), .none)).country_iso);
}

// Ported from test/gurka/test_build_admin.cc (Valhalla 3.9.3).
test "borders with states, enclaves, rings that cross and rings that do not close" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const primary: gurka.Tags = &.{.{ .key = "highway", .value = "primary" }};
    const Border = struct { name: []const u8, level: []const u8 = "2", outer: []const []const u8, inner: []const []const u8 = &.{} };
    const borders = [_]Border{
        .{ .name = "Colorado", .level = "4", .outer = &.{ "AB", "EB", "EF", "AF" } },
        .{ .name = "Utah", .level = "4", .outer = &.{ "BCDE", "EB" } },
        .{ .name = "USA", .outer = &.{ "AB", "BCDE", "EF", "AF" } },
        .{ .name = "Hyogo", .level = "4", .outer = &.{"CILDC"} },
        .{ .name = "Kyoto", .level = "4", .outer = &.{"IJKLI"} },
        .{ .name = "Japan", .outer = &.{"CIJKLDC"} },
        // The hole is wound the wrong way.
        .{ .name = "Germany", .outer = &.{"MNOPRQM"}, .inner = &.{"STVUS"} },
        .{ .name = "Austria", .outer = &.{"STVUS"} },
        .{ .name = "Mexico", .outer = &.{ "de", "ef" } },
        .{ .name = "Madagasgar", .outer = &.{ "gh", "hi", "ij" } },
        .{ .name = "Netherlands", .outer = &.{"klmnk"}, .inner = &.{"opqrpso"} },
        .{ .name = "Belgium", .outer = &.{"opso"} },
    };
    const relations = try a.alloc(gurka.Relation, borders.len);
    for (borders, relations) |border, *relation| {
        var members: std.ArrayList(gurka.Member) = .empty;
        for (border.outer) |way| try members.append(a, .{ .kind = .way, .ref = way, .role = "outer" });
        for (border.inner) |way| try members.append(a, .{ .kind = .way, .ref = way, .role = "inner" });
        relation.* = .{ .members = members.items, .tags = try a.dupe(gurka.Tag, &.{
            .{ .key = "type", .value = "boundary" },
            .{ .key = "boundary", .value = "administrative" },
            .{ .key = "admin_level", .value = border.level },
            .{ .key = "name", .value = border.name },
        }) };
    }
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates(
        \\A-------B-------C-------I-------J
        \\|       |       |   W   |       |
        \\|       |       |   |   |       |
        \\|   G---|---H---|---X---|---Y   |
        \\|       |       |   |   |       |
        \\|       |       |   Z   |       |
        \\F-------E-------D-------L-------K
        \\
        \\
        \\
        \\M-------N-------O           d
        \\|    S-----T    |           |
        \\|    |     |    |           |
        \\|  a-|--b--|-c  |           |
        \\|    |     |    |           |
        \\|    U-----V    |           |
        \\Q-------R-------P           e-----f
        \\
        \\g----h----i
        \\ \       /
        \\  \     /
        \\   \   /
        \\    \ /
        \\     j
        \\
        \\
        \\k-------------l
        \\|             |
        \\|   o     q   |
        \\|   |\   /|   |
        \\|   |0\ /1|   |
        \\|   || p ||   |
        \\|   |2/ \3|   |
        \\|   |/   \|   |
        \\|   s     r   |
        \\|             |
        \\n-------------m
    , 100_000), &.{
        .{ .label = "AB" },                  .{ .label = "AF" },                  .{ .label = "EF" },
        .{ .label = "EB" },                  .{ .label = "BCDE" },                .{ .label = "CIJKLDC" },
        .{ .label = "CILDC" },               .{ .label = "IJKLI" },               .{ .label = "MNOPRQM" },
        .{ .label = "STVUS" },               .{ .label = "de" },                  .{ .label = "ef" },
        .{ .label = "gh" },                  .{ .label = "hi" },                  .{ .label = "ij" },
        .{ .label = "klmnk" },               .{ .label = "opqrpso" },             .{ .label = "opso" },
        .{ .label = "GH", .tags = primary }, .{ .label = "HX", .tags = primary }, .{ .label = "XY", .tags = primary },
        .{ .label = "WX", .tags = primary }, .{ .label = "XZ", .tags = primary }, .{ .label = "ab", .tags = primary },
        .{ .label = "bc", .tags = primary }, .{ .label = "02", .tags = primary }, .{ .label = "13", .tags = primary },
    }, &.{
        .{ .label = "X", .tags = &.{ .{ .key = "junction", .value = "named" }, .{ .key = "name", .value = "namae wa nan desu ka" } } },
        .{ .label = "Y", .tags = &.{ .{ .key = "junction", .value = "yes" }, .{ .key = "name", .value = "" } } },
    }, relations);
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    const cases = [_]struct { label: []const u8, country: []const u8, state: []const u8 = "", left: bool = false }{
        .{ .label = "H", .country = "USA", .state = "Utah" },
        .{ .label = "G", .country = "USA", .state = "Colorado" },
        .{ .label = "Y", .country = "Japan", .state = "Kyoto", .left = true },
        .{ .label = "X", .country = "Japan", .state = "Hyogo", .left = true },
        .{ .label = "a", .country = "Germany" },
        .{ .label = "c", .country = "Germany" },
        .{ .label = "b", .country = "Austria" },
        .{ .label = "0", .country = "Belgium" },
        // In a hole of the Netherlands that nobody claims.
        .{ .label = "1", .country = "", .left = true },
    };
    for (cases) |case| {
        errdefer std.debug.print("at {s}\n", .{case.label});
        const id = try at(view, fixture.layout.get(case.label).?.toFixed());
        const area = try view.nodeAdmin(id);
        try testing.expectEqualStrings(case.country, area.country);
        try testing.expectEqualStrings(case.state, area.state);
        try testing.expectEqual(case.left, (try view.node(id)).attr.drive_on_left);
        // Crossings have names in Japan.
        const signs = try graph.signs.signsForNode(view, id);
        try testing.expectEqual(@as(usize, @intFromBool(case.label[0] == 'X')), signs.len);
        if (signs.len != 0) try testing.expectEqualStrings("namae wa nan desu ka", try signs[0].text(view.cold_data.?));
    }
}

// Ported from test/gurka/test_admin_sidewalk_crossing_override.cc (Valhalla 3.9.3).
test "a country's rules for footways hold for sidewalks and crossings" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const fixture = try gurka.Map.init(arena.allocator(), try gurka.mapToCoordinates(
        \\A-------B-------C
        \\|               |
        \\|  G--------H   |
        \\|               |
        \\|  I--------J   |
        \\|               |
        \\|  K--------L   |
        \\|               |
        \\F-------E-------D
    , 10), &.{
        .{ .label = "ABCDEFA" },
        .{ .label = "GH", .tags = &.{.{ .key = "highway", .value = "footway" }} },
        .{ .label = "IJ", .tags = &.{ .{ .key = "highway", .value = "footway" }, .{ .key = "footway", .value = "sidewalk" } } },
        .{ .label = "KL", .tags = &.{ .{ .key = "highway", .value = "footway" }, .{ .key = "crossing", .value = "zebra" }, .{ .key = "footway", .value = "crossing" } } },
    }, &.{}, &.{.{ .members = &.{.{ .kind = .way, .ref = "ABCDEFA", .role = "outer" }}, .tags = &.{
        .{ .key = "type", .value = "boundary" }, .{ .key = "boundary", .value = "administrative" },
        .{ .key = "admin_level", .value = "2" }, .{ .key = "name", .value = "Belarus" },
    } }});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    const allowed: u16 = @bitCast(graph.constants.AccessMask{ .pedestrian = true, .wheelchair = true, .bicycle = true });
    for ([_][2][]const u8{ .{ "G", "H" }, .{ "I", "J" }, .{ "K", "L" } }) |ends| {
        const class = try view.class((try view.edge(try directedBetween(view, &fixture, ends[0], ends[1]))).cls.class_id);
        try testing.expectEqual(allowed, class.access.forward);
        try testing.expectEqual(allowed, class.access.reverse);
    }
}

test "driving side follows admin mode, tagged ways and the configured fallback" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const fixture = try @import("examples.zig").drivingSide(arena.allocator());
    const cases = [_]struct { options: build.assemble.Options, left: [3]bool, forward_left: bool }{
        .{ .options = .{ .scratch_dir = "" }, .left = .{ true, true, true }, .forward_left = true },
        .{ .options = .{ .scratch_dir = "", .drive_side = .right }, .left = .{ false, false, false }, .forward_left = false },
        .{ .options = .{ .scratch_dir = "", .use_admin_db = false }, .left = .{ true, false, false }, .forward_left = true },
    };
    for (cases) |case| {
        var result = try Built.assembleWithOptions(fixture.osm, case.options);
        defer result.deinit();
        const view = &result.bundle.view;
        for ([_][]const u8{ "A", "B", "C" }, case.left) |label, expected| {
            const node = try at(view, fixture.findNode(label).?.location.toFixed());
            try testing.expectEqual(expected, (try view.node(node)).attr.drive_on_left);
        }
        const arc = try view.edge(try directedBetween(view, &fixture, "A", "B"));
        const forward = try view.class(arc.cls.class_id);
        const cycle_lane: graph.constants.CycleLane = if (case.forward_left) .separated else .dedicated;
        try testing.expectEqual(@backingInt(cycle_lane), forward.category.cycle_lane);
        try testing.expectEqual(!case.forward_left, forward.flags.shoulder);
    }
}

// Ported from test/gurka/test_hov.cc (HOV2Test, HOV3Test and HOTTest).
test "decoded motorway classes admit the requested HOV or toll variant" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const motorway = [_]gurka.Tag{
        .{ .key = "highway", .value = "motorway" },
        .{ .key = "oneway", .value = "yes" },
    };
    const hov = motorway ++ [_]gurka.Tag{.{ .key = "hov", .value = "designated" }};
    const fixture = try gurka.Map.init(arena, try gurka.mapToCoordinates(
        \\A-------------------C
        \\D-------------------F
        \\G-------------------I
        \\J-------------------L
    , 10), &.{
        .{ .label = "AC", .tags = &motorway },
        .{ .label = "DF", .tags = &(hov ++ [_]gurka.Tag{.{ .key = "hov:minimum", .value = "2" }}) },
        .{ .label = "GI", .tags = &(hov ++ [_]gurka.Tag{.{ .key = "hov:minimum", .value = "3" }}) },
        .{ .label = "JL", .tags = &(hov ++ [_]gurka.Tag{
            .{ .key = "hov:minimum", .value = "3" },
            .{ .key = "toll", .value = "yes" },
        }) },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 4);
    defer built.deinit();
    const view = &built.bundle.view;
    const auto = routing.costing.auto;
    const cases = [_]struct { body: []const u8, allowed: [4]bool }{
        .{ .body = "{\"costing\":\"auto\"}", .allowed = .{ true, false, false, false } },
        .{ .body = "{\"costing\":\"auto\",\"costing_options\":{\"auto\":{\"include_hov2\":true}}}", .allowed = .{ true, true, false, false } },
        .{ .body = "{\"costing\":\"auto\",\"costing_options\":{\"auto\":{\"include_hov3\":true}}}", .allowed = .{ true, true, true, true } },
        .{ .body = "{\"costing\":\"auto\",\"costing_options\":{\"auto\":{\"include_hot\":true}}}", .allowed = .{ true, false, false, true } },
        .{ .body = "{\"costing\":\"hov\",\"costing_options\":{\"hov\":{\"include_hov2\":false}}}", .allowed = .{ true, true, false, false } },
    };
    for (cases) |case| {
        const request = (try routing.api.request.parseHttp(arena, "/route", &.{}, case.body)).ok;
        try testing.expectEqual(.auto, request.costing);
        const config = if (request.costing_options) |settings| routing.api.json.pointer(settings, "/auto") orelse .null else .null;
        var warnings: std.ArrayList(routing.costing.base.Warning) = .empty;
        const profile = try auto.Model.canonicalize(try auto.parse(arena, .auto, config, &warnings, .none));
        for ([_][]const u8{ "AC", "DF", "GI", "JL" }, case.allowed) |labels, allowed| {
            const id = try directedBetween(view, &fixture, labels[0..1], labels[1..2]);
            const edge = try view.edge(id);
            const class = try view.class(edge.cls.class_id);
            try testing.expectEqual(allowed, profile.allowedCandidate(class, .{}, .{}, false));
        }
    }
}

test "assembled motor vehicle limits follow the original way direction" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const fixture = try @import("examples.zig").motorVehicle(arena.allocator());
    var result = try Built.assemble(fixture.osm, 2);
    defer result.deinit();
    const view = &result.bundle.view;
    try view.verify(.none, null);
    const ab = try directedBetween(view, &fixture, "A", "B");
    const ba = try view.oppEdge(ab);
    try testing.expectEqual(1, (try view.edge(ab)).cls.cold_checks);
    try testing.expectEqual(0, (try view.edge(ba)).cls.cold_checks);
    var ba_limits = (try view.coldRecord(ba)).restrictions();
    try testing.expectEqual(null, ba_limits.next());

    const Kind = graph.cold.access_restriction.Kind;
    const bc = try directedBetween(view, &fixture, "B", "C");
    const cb = try view.oppEdge(bc);
    for ([_]format.EdgeId{ bc, cb }) |id| {
        const edge = try view.edge(id);
        const class = try view.class(edge.cls.class_id);
        try testing.expectEqual(1, edge.cls.cold_checks);
        try testing.expectEqual(Kind.maxheight.modes(), class.detail.access_restriction);
        try testing.expect(class.flags.truck_route and class.flags.toll);
        const record = try view.coldRecord(id);
        try testing.expectEqual(1, record.indoor.layer);
        try testing.expectEqualStrings("Restricted Street", (try (try view.names(id)).at(0)).text);
        var limits = record.restrictions();
        const expected = [_]struct { kind: Kind, value: u64 }{
            .{ .kind = .hazmat, .value = 0 },
            .{ .kind = .maxheight, .value = 500 },
            .{ .kind = .maxwidth, .value = 300 },
            .{ .kind = .maxlength, .value = 2500 },
            .{ .kind = .maxweight, .value = 600 },
            .{ .kind = .maxaxleload, .value = 1000 },
            .{ .kind = .maxaxles, .value = 8 },
            if (id == bc) .{ .kind = .maxheight, .value = 411 } else .{ .kind = .hazmat, .value = 1 },
        };
        for (expected) |want| {
            const limit = limits.next().?;
            try testing.expectEqual(want.kind, limit.attr.kind);
            try testing.expectEqual(want.value, limit.value);
            try testing.expectEqual(want.kind == .maxweight, limit.attr.except_destination);
        }
        try testing.expectEqual(null, limits.next());
    }
    const cd = try directedBetween(view, &fixture, "C", "D");
    const hov = try view.class((try view.edge(cd)).cls.class_id);
    const access: graph.constants.AccessMask = @bitCast(hov.access.forward);
    try testing.expect(hov.flags.hov3 and hov.flags.destination_only_hgv);
    try testing.expect(access.hov and !access.auto and access.motorcycle and access.moped);
    const booth = try view.node(try at(view, fixture.findNode("C").?.location.toFixed()));
    try testing.expect(booth.attr.cash_only_toll);
}

const LiveClosures = struct {
    edges: []const format.EdgeId = &.{},

    pub fn live(self: LiveClosures, id: format.EdgeId) ?graph.speed.Live {
        if (std.mem.indexOfScalar(format.EdgeId, self.edges, id) == null) return null;
        return .{ .overall = 0, .segments = @splat(0), .breakpoints = .{ 255, 0 } };
    }

    pub fn predicted(_: LiveClosures, _: format.EdgeId, _: graph.speed.Bucket) ?f32 {
        return null;
    }
};

fn MotorTestCost(comptime model: type) type {
    const compiled = routing.costing.compiled;
    const truck = model == routing.costing.truck;
    return struct {
        const Self = @This();
        profile: *const model.Profile,
        tables: *const compiled.Compiled,
        closures: LiveClosures = .{},

        pub fn restrictionPermission(self: Self) routing.costing.base.Permission {
            return self.profile.permission;
        }

        pub fn edgeCost(self: Self, view: *const graph.reader.View, edge_id: format.EdgeId, edge: *const format.EdgeHot, direction: search.Direction) !Cost {
            return (try self.edgeTraversal(view, edge_id, edge, direction)).cost;
        }

        pub fn closed(self: Self, edge: routing.snap.candidates.DirectedEdge) bool {
            return self.closures.live(edge.id) != null;
        }

        pub fn edgeTraversal(self: Self, view: *const graph.reader.View, edge_id: format.EdgeId, edge: *const format.EdgeHot, _: search.Direction) !search.Traversal {
            return self.traversal(view, edge, self.profile.resolvedSpeed(edge.*, edge_id, null, self.closures));
        }

        pub fn edgeCostAt(self: Self, view: *const graph.reader.View, edge_id: format.EdgeId, edge: *const format.EdgeHot, _: search.Direction, time: graph.time_info.TimeInfo) !search.Traversal {
            const speed = self.profile.resolvedSpeed(edge.*, edge_id, graph.speed.Time.fromTimeInfo(time), self.closures);
            return self.traversal(view, edge, speed);
        }

        fn traversal(self: Self, view: *const graph.reader.View, edge: *const format.EdgeHot, speed: model.Speed) !search.Traversal {
            const class = try view.class(edge.cls.class_id);
            const cost = model.Kernel.edgeCost(self.profile, self.tables, class, edge.*, speed, .{});
            return .{ .cost = cost, .measured_speed = @as(u8, @bitCast(speed.sources)) != 0 };
        }

        pub fn slowAllowed(self: Self, view: *const graph.reader.View, id: format.EdgeId, _: *const format.EdgeHot, previous: ?search.Label, _: search.Direction) !bool {
            // Full-edge seeds have no turn on which to check dimensional limits.
            if (previous != null) return true;
            const vehicle = if (truck) self.profile.vehicle else if (model == routing.costing.auto) self.profile.dimensions else return true;
            const record = try view.coldRecord(id);
            const admission = try self.profile.permission.evaluateRestrictions(record.access_limits, !record.reverse, null, .{}, vehicle, .none);
            return admission.allowed;
        }

        pub fn allowedTurn(self: Self, view: *const graph.reader.View, movement: search.Transition, _: search.Label, direction: search.Direction) !bool {
            const backtrack = movement.incoming_edge.cls.opp_local == movement.outgoing_edge.cls.local;
            const barrier = !self.profile.permission.allowedNode(try view.node(movement.node));
            // A denied node still permits a return along the edge used to reach it.
            if (barrier and !backtrack) return false;
            const from = try view.class(movement.incoming_edge.cls.class_id);
            const to = try view.class(movement.outgoing_edge.cls.class_id);
            const previous = if (direction == .forward) from else to;
            var check: model.PathCheck = .{
                .backtrack = backtrack,
                .previous_dead_end = barrier or previous.flags.dead_end or (try view.outEdgeRange(movement.node)).count() == 1,
                .previous_access = if (direction == .forward) movement.incoming_access else movement.outgoing_access,
            };
            if (!truck) {
                const edge = if (direction == .forward) movement.outgoing_edge else movement.incoming_edge;
                if (edge.cls.cold_checks != 0) {
                    const id = if (direction == .forward) movement.outgoing else movement.incoming;
                    const record = try view.coldRecord(id);
                    check.limits = record.access_limits;
                    check.original_forward = !record.reverse;
                }
            }
            const turn: routing.costing.base.Turn = .{ .row = movement.row };
            const admission = if (truck) switch (direction) {
                .forward => try model.Kernel.allowed(self.profile, view, movement.outgoing, from, to, turn, check, .none),
                .reverse => try model.Kernel.allowedReverse(self.profile, view, movement.incoming, from, to, turn, check, .none),
            } else switch (direction) {
                .forward => try model.Kernel.allowed(self.profile, from, to, turn, check, .none),
                .reverse => try model.Kernel.allowedReverse(self.profile, from, to, turn, check, .none),
            };
            return admission.allowed;
        }

        pub fn turnCost(self: Self, view: *const graph.reader.View, movement: search.Transition, _: search.Label, direction: search.Direction) !Cost {
            const from = try view.class(movement.incoming_edge.cls.class_id);
            const to = try view.class(movement.outgoing_edge.cls.class_id);
            var turn = try model.Turn.read(view, movement.node, movement.incoming, movement.outgoing, testing.allocator, .none);
            turn.movement.base_turn.previous_destination_only = movement.incoming_access.destination_only;
            turn.movement.base_turn.next_destination_only = movement.outgoing_access.destination_only;
            turn.measured_speed = movement.measured_speed;
            const node = try view.node(movement.node);
            return switch (direction) {
                .forward => model.Kernel.turnCost(self.profile, node, from, to, turn),
                .reverse => model.Kernel.turnCostReverse(self.profile, node, from, to, turn),
            };
        }
    };
}

// Ported from test/gurka/test_probable_restrictions.cc (Valhalla 3.9.3).
test "Gurka probable turn restrictions respect thresholds and timed precedence" {
    const auto = routing.costing.auto;
    const Adapter = MotorTestCost(auto);
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const fixture = try @import("examples.zig").probableTurns(a);
    var built = try Built.assemble(fixture.osm, 2);
    defer built.deinit();
    const view = &built.bundle.view;
    try view.verify(.none, null);
    try testing.expectEqual(1, built.stats.simple_turns.invalid_probability);
    try testing.expectEqual(0, built.stats.simple_turns.deferred);
    try testing.expectEqual(4, built.stats.simple_turns.resolved);
    const Condition = format.SectionKind.restriction_conditions.Record();
    const section = built.bundle.mappings.get(.restriction_conditions).bytes;
    const corrupt = try a.alignedAlloc(u8, .of(Condition), section.len);
    @memcpy(corrupt, section);
    for (std.mem.bytesAsSlice(Condition, corrupt[format.payload_offset..])) |*row| {
        if (row.domain != 0) continue;
        row.attr.probability = 101;
        break;
    } else return error.MissingTestRestriction;
    var files: graph.reader.Files = .initFill(null);
    for (std.enums.values(format.SectionKind)) |kind| {
        const bytes = built.bundle.mappings.get(kind).bytes;
        if (bytes.len != 0) files.set(kind, bytes);
    }
    files.set(.restriction_conditions, corrupt);
    try testing.expectError(error.InvalidRestrictionConditions, graph.reader.View.parse(files, null));

    const from = try at(view, fixture.findNode("A").?.location.toFixed());
    const to = try at(view, fixture.findNode("F").?.location.toFixed());
    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    var engine = try search.Search(Adapter, routing.search.queue.Heap).init(testing.allocator, view);
    defer engine.deinit();

    const direct: []const []const u8 = &.{ "AB", "BC", "CF" };
    const via_g: []const []const u8 = &.{ "AB", "BD", "DG", "GH", "HE", "EC", "CF" };
    const via_i: []const []const u8 = &.{ "AB", "BD", "DG", "GI", "IJ", "JH", "HE", "EC", "CF" };
    const Case = struct { date: []const u8, options: []const u8 = "{}", threshold: u8 = 100, path: []const []const u8 };
    for ([_]Case{
        .{ .date = "2021-04-02T06:30", .path = direct },
        .{ .date = "2021-04-02T14:00", .path = via_g },
        .{ .date = "2021-04-02T14:00", .options = "{\"restriction_probability\":40}", .threshold = 40, .path = via_i },
        .{ .date = "2021-04-02T14:00", .options = "{\"restriction_probability\":1040}", .path = via_g },
        .{ .date = "2021-04-02T06:30", .options = "{\"restriction_probability\":0}", .threshold = 0, .path = direct },
        .{ .date = "2021-04-02T19:20", .path = direct },
        .{ .date = "", .options = "{\"restriction_probability\":40}", .threshold = 40, .path = direct },
    }) |case| {
        const options = try std.json.parseFromSliceLeaky(std.json.Value, a, case.options, .{});
        var warnings: std.ArrayList(routing.costing.base.Warning) = .empty;
        const profile = try auto.Model.canonicalize(try auto.parse(a, .auto, options, &warnings, .none));
        try testing.expectEqual(case.threshold, profile.permission.restriction_probability);
        const classes = view.classes.?;
        const tables = try routing.costing.compiled.compileInto(auto.Model, profile, classes, try a.alloc(f32, classes.len), .none);
        const cost: Adapter = .{ .profile = &profile, .tables = &tables };
        for ([_]search.Direction{ .forward, .reverse }) |direction| {
            for ([_]bool{ false, true }) |invariant| {
                errdefer std.debug.print("\ndate={s} threshold={d} direction={s} invariant={any}\n", .{ case.date, case.threshold, @tagName(direction), invariant });
                const req: search.Request = .{
                    .origin = from,
                    .destination = to,
                    .direction = direction,
                    .timing = try restrictionTiming(case.date, invariant),
                };
                const result = try engine.run(&arena, cost, req, search.Zero{}, .{});
                try expectWayPath(view, &fixture, result, direction, case.path);
                arena.reset();
            }
        }
    }
}

test "a timed search does not follow every way to spend a minute" {
    // Every rung doubles the number of paths, and no two take equally long.
    const Uneven = struct {
        pub fn edgeCost(_: @This(), view: *const graph.reader.View, id: format.EdgeId, edge: *const format.EdgeHot, _: search.Direction) !Cost {
            if (!(try view.class(edge.cls.class_id)).forwardAccess().auto) return .forbidden;
            const secs = @as(f32, @floatFromInt(edge.geom.len_m)) * 0.1 + @as(f32, @floatFromInt(@backingInt(id))) * 0.001;
            return .{ .cost = secs, .secs = secs };
        }

        pub fn turnCost(_: @This(), _: *const graph.reader.View, _: search.Transition, _: search.Label, _: search.Direction) !Cost {
            return .{};
        }
    };
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const top = "ABCDEFGHIJKLMNOPQRST";
    const bottom = "abcdefghijklmnopqrst";
    var rows: [2][top.len * 6]u8 = @splat(@splat('-'));
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
    var ways: [top.len + 2]gurka.Way = undefined;
    ways[0] = .{ .label = top, .tags = road };
    ways[1] = .{ .label = bottom, .tags = road };
    for (top, bottom, ways[2..], 0..) |over, under, *way, i| {
        rows[0][i * 6] = over;
        rows[1][i * 6] = under;
        way.* = .{ .label = try a.dupe(u8, &.{ over, under }), .tags = road };
    }
    // A closed gate on the way makes the search tell minutes apart.
    ways[ways.len / 2].tags = &.{ road[0], .{ .key = "motor_vehicle:conditional", .value = "no @ (Mo 08:00-18:00)" } };
    const layout = try gurka.mapToCoordinates(try std.fmt.allocPrint(a, "{s}\n{s}", .{ rows[0], rows[1] }), 10);
    const fixture = try gurka.Map.init(a, layout, &ways, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    const from = try at(view, fixture.findNode("A").?.location.toFixed());
    const to = try at(view, fixture.findNode("t").?.location.toFixed());
    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    var engine = try search.Search(Uneven, routing.search.queue.Heap).init(testing.allocator, view);
    defer engine.deinit();
    for ([_]search.Direction{ .forward, .reverse }) |direction| {
        var request: search.Request = .{ .origin = from, .destination = to, .direction = direction };
        request.timing = try restrictionTiming("2026-11-03T12:00", false);
        const open = (try engine.run(&arena, Uneven{}, request, search.Zero{}, .{})).best().cost;
        arena.reset();
        request.timing = try restrictionTiming("2026-11-02T12:00", false);
        const timed = try engine.run(&arena, Uneven{}, request, search.Zero{}, .{ .deadline = .fromNowMs(60_000) });
        try testing.expectApproxEqRel(open, timed.best().cost, 1e-6);
        arena.reset();
    }
}

test "Gurka timed motor routes use free flow at night and constrained flow by day" {
    const auto = routing.costing.auto;
    const Adapter = MotorTestCost(auto);
    const Recost = routing.search.legs.Recost;
    const Segment = routing.search.endpoints.Segment;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const tags: gurka.Tags = &.{ .{ .key = "highway", .value = "residential" }, .{ .key = "oneway", .value = "yes" } };
    const layout = try gurka.mapToCoordinates(
        \\A---B
        \\|   |
        \\D---C
    , 10);
    const fixture = try gurka.Map.init(a, layout, &.{
        .{ .label = "AB", .tags = tags },
        .{ .label = "BC", .tags = tags },
        .{ .label = "AD", .tags = tags },
        .{ .label = "DC", .tags = tags },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    var view = built.bundle.view;
    const edges = try a.dupe(format.EdgeHot, view.edges);
    view.edges = edges;
    for (edges, 0..) |*edge, i| {
        const id: format.EdgeId = @fromBackingInt(@as(u32, @intCast(i)));
        const way = try view.wayId(id);
        const upper = way == fixture.findWay("AB").?.id or way == fixture.findWay("BC").?.id;
        edge.speed = if (upper) .{ 50, 100, 10, 0 } else .{ 20, 10, 100, 0 };
    }

    var warnings: std.ArrayList(routing.costing.base.Warning) = .empty;
    const profile = try auto.Model.canonicalize(try auto.parse(a, .auto, .null, &warnings, .none));
    const classes = view.classes.?;
    const tables = try routing.costing.compiled.compileInto(auto.Model, profile, classes, try a.alloc(f32, classes.len), .none);
    const cost: Adapter = .{ .profile = &profile, .tables = &tables };
    const from = try at(&view, fixture.findNode("A").?.location.toFixed());
    const to = try at(&view, fixture.findNode("C").?.location.toFixed());
    var counting = routing.infra.arena.CountingAllocator.init(testing.allocator);
    var arena = routing.infra.arena.Arena.init(counting.allocator(), .{});
    defer arena.deinit();
    var engine = try search.Search(Adapter, routing.search.queue.Heap).init(counting.allocator(), &view);
    defer engine.deinit();
    const cases = [_]struct { time: search.Timing, path: []const []const u8 }{
        .{ .time = .{}, .path = &.{ "AD", "DC" } },
        .{ .time = try restrictionTiming("2026-11-02T06:00", false), .path = &.{ "AB", "BC" } },
        .{ .time = try restrictionTiming("2026-11-02T12:00", false), .path = &.{ "AD", "DC" } },
        .{ .time = try restrictionTiming("2026-11-02T20:00", true), .path = &.{ "AB", "BC" } },
    };
    for (0..2) |round| {
        if (round == 1) counting.resetCounts();
        for ([_]search.Direction{ .forward, .reverse }) |direction| {
            for (cases) |case| {
                const result = try engine.run(&arena, cost, .{ .origin = from, .destination = to, .direction = direction, .timing = case.time }, search.Zero{}, .{});
                try expectWayPath(&view, &fixture, result, direction, case.path);
                var segments: [2]Segment = undefined;
                var index = result.index;
                for (0..segments.len) |i| {
                    const label = result.labels[index];
                    segments[if (direction == .forward) segments.len - 1 - i else i] = .{ .edge = label.edgeId(), .begin = 0, .end = 1 };
                    index = label.pred;
                }
                var steps: [segments.len]Recost.Step = undefined;
                const recosted = switch (direction) {
                    .forward => try Recost.walk(&view, cost, &segments, &steps, .forward, .{ .timing = case.time, .ignore_access = false }),
                    .reverse => try Recost.walk(&view, cost, &segments, &steps, .reverse, .{ .timing = case.time, .ignore_access = false }),
                };
                try testing.expectApproxEqRel(result.best().cost, recosted.cost, 1e-4);
                try testing.expectApproxEqRel(result.best().secs, recosted.secs, 1e-4);
                try testing.expectEqual(recosted, steps[if (direction == .forward) 1 else 0].elapsed);
                arena.reset();
            }
        }
    }
    try testing.expectEqual(0, counting.calls());
}

fn checkMotorTrip(comptime model: type, mode: if (model == routing.costing.truck) void else model.Mode, a: std.mem.Allocator, view: *const graph.reader.View, fixture: *const gurka.Map, origin: []const u8, destination: []const u8, settings: []const u8, expected: ?[]const []const u8) !void {
    const Adapter = MotorTestCost(model);
    var warnings: std.ArrayList(routing.costing.base.Warning) = .empty;
    const input = try routing.api.json.parse(a, settings);
    const options = if (model == routing.costing.truck) try model.parse(a, input, &warnings, .none) else try model.parse(a, mode, input, &warnings, .none);
    try testing.expectEqual(0, warnings.items.len);
    const profile = try model.Model.canonicalize(options);
    const classes = view.classes orelse return error.MissingClasses;
    const tables = try routing.costing.compiled.compileInto(model.Model, profile, classes, try a.alloc(f32, classes.len), .none);
    const cost: Adapter = .{ .profile = &profile, .tables = &tables };
    const from = try at(view, fixture.findNode(origin).?.location.toFixed());
    const to = try at(view, fixture.findNode(destination).?.location.toFixed());
    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    var engine = try search.Search(Adapter, routing.search.queue.Heap).init(testing.allocator, view);
    defer engine.deinit();
    for ([_]search.Direction{ .forward, .reverse }) |direction| {
        errdefer std.debug.print("{s} to {s}, {s}, {s}\n", .{ origin, destination, @tagName(direction), settings });
        const result = engine.run(&arena, cost, .{ .origin = from, .destination = to, .direction = direction }, search.Zero{}, .{});
        if (expected) |ways| {
            try expectWayPath(view, fixture, try result, direction, ways);
        } else {
            try testing.expectError(error.NoPath, result);
        }
        arena.reset();
    }
}

fn checkTruckTrip(a: std.mem.Allocator, view: *const graph.reader.View, fixture: *const gurka.Map, origin: []const u8, destination: []const u8, settings: []const u8, expected: ?[]const []const u8) !void {
    return checkMotorTrip(routing.costing.truck, {}, a, view, fixture, origin, destination, settings, expected);
}

// Ported from test/gurka/test_barrier_uturns.cc (Valhalla 3.9.3).
test "barriers permit the forced return without admitting through traffic" {
    const auto = routing.costing.auto;
    const Adapter = MotorTestCost(auto);
    const endpoints = routing.search.endpoints;
    const multi = routing.search.multi;
    const api = routing.api.request;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "primary" }};
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("A---B---C\n    |   |\n    D   |\n    |   |\n    E---F", 25), &.{
        .{ .label = "AB", .tags = road }, .{ .label = "BC", .tags = road }, .{ .label = "BD", .tags = road },
        .{ .label = "DE", .tags = road }, .{ .label = "EF", .tags = road }, .{ .label = "CF", .tags = road },
    }, &.{.{ .label = "D", .tags = &.{ .{ .key = "barrier", .value = "fence" }, .{ .key = "access", .value = "no" } } }}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    const ab = try directedBetween(view, &fixture, "A", "B");
    const bc = try directedBetween(view, &fixture, "B", "C");
    const bd = try directedBetween(view, &fixture, "B", "D");
    const db = try view.oppEdge(bd);
    const cf = try directedBetween(view, &fixture, "C", "F");
    var warnings: std.ArrayList(routing.costing.base.Warning) = .empty;
    const profile = try auto.Model.canonicalize(try auto.parse(a, .auto, .null, &warnings, .none));
    const classes = view.classes.?;
    const tables = try routing.costing.compiled.compileInto(auto.Model, profile, classes, try a.alloc(f32, classes.len), .none);
    const motor: Adapter = .{ .profile = &profile, .tables = &tables };
    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    var engine = try search.Search(Adapter, routing.search.queue.Heap).init(testing.allocator, view);
    defer engine.deinit();
    const correlations = [_]routing.snap.candidates.PathLocation{
        snapLocation(&.{snapEdge(ab, 0, 0)}, &.{}),
        snapLocation(&.{ snapEdge(bd, 0.5, 0), snapEdge(db, 0.5, 0) }, &.{}),
        snapLocation(&.{snapEdge(cf, 1, 0)}, &.{}),
    };
    var locations: [3]api.Location = @splat(.{ .lat = 0, .lng = 0 });
    for ([_]api.LocationType{ .@"break", .break_through }) |kind| {
        locations[1].type = kind;
        const route = try multi.route(&engine, &arena, motor, &locations, &correlations, .{ .search = .{ .costing = .auto } }, .{});
        try testing.expectEqual(2, route.legs.len);
        try testing.expectEqual(2, route.legs[0].segments.len);
        try testing.expectEqual(ab, route.legs[0].segments[0].edge);
        try testing.expectEqual(bd, route.legs[0].segments[1].edge);
        const second: []const format.EdgeId = if (kind == .@"break") &.{ db, bc, cf } else &.{ bd, db, bc, cf };
        try testing.expectEqual(second.len, route.legs[1].segments.len);
        for (second, route.legs[1].segments) |id, segment| try testing.expectEqual(id, segment.edge);
        arena.reset();
    }
    const forced_heading = snapLocation(&.{snapEdge(bd, 0.5, 0)}, &.{});
    for ([_]search.Direction{ .forward, .reverse }) |direction| {
        const route = try endpoints.route(&engine, &arena, motor, forced_heading, correlations[2], .{
            .costing = .auto,
            .direction = direction,
            .timing = try restrictionTiming("2020-10-30T09:00", false),
        }, search.Zero{}, .{});
        const expected = [_]format.EdgeId{ bd, db, bc, cf };
        try testing.expectEqual(expected.len, route.segments.len);
        for (expected, route.segments) |id, segment| try testing.expectEqual(id, segment.edge);
        arena.reset();
    }
}

// Ported from test/gurka/test_barrier_uturns.cc and test_deadend.cc (Valhalla 3.9.3).
test "a request turns round at a closed gate and nobody drives through it" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "primary" }};
    var town: OsrmTown = undefined;
    try town.start(a, try gurka.mapToCoordinates(
        \\A----B----C
        \\     1    |
        \\     D    /
        \\     |   /
        \\     E--F
    , 25), &.{
        .{ .label = "AB", .tags = road }, .{ .label = "BC", .tags = road }, .{ .label = "BD", .tags = road },
        .{ .label = "DE", .tags = road }, .{ .label = "EF", .tags = road }, .{ .label = "CF", .tags = road },
    }, &.{.{ .label = "D", .tags = &.{ .{ .key = "barrier", .value = "fence" }, .{ .key = "access", .value = "no" } } }}, &.{});
    defer town.deinit();
    const place = struct {
        fn of(from: *OsrmTown, label: []const u8) routing.geo.PointLL {
            return if (from.fixture.findNode(label)) |node| node.location else from.fixture.layout.get(label).?;
        }
    }.of;
    const from = place(&town, "A");
    const stop = place(&town, "1");
    const to = place(&town, "F");
    const gate = place(&town, "D");
    // The street past the stop, there and back.
    const detour = 2 * stop.distance(gate);
    for ([_][]const u8{ "auto", "truck", "motorcycle", "bicycle", "pedestrian" }) |costing| {
        var metres: [2]f64 = undefined;
        for (&metres, [_][]const u8{ "break", "break_through" }) |*length, kind| {
            const body = try std.fmt.allocPrint(a, "{{\"costing\":\"{s}\",\"directions_type\":\"none\",\"locations\":[{{\"lat\":{d},\"lon\":{d}}},{{\"lat\":{d},\"lon\":{d},\"type\":\"{s}\"}},{{\"lat\":{d},\"lon\":{d}}}]}}", .{ costing, from.lat, from.lng, stop.lat, stop.lng, kind, to.lat, to.lng });
            const root = try town.endpoint.post(a, "/route", body, 200);
            const trip = root.get("trip").?;
            try testing.expectEqual(2, (try dig(trip, .{"legs"})).array.items.len);
            length.* = number(try dig(trip, .{ "summary", "length" })) * 1000;
        }
        try testing.expectApproxEqAbs(metres[0] + detour, metres[1], 3);
    }
    // Who starts towards the gate has to come back, whether or not the clock
    // counts, and nobody comes through.
    for ([_][]const u8{ "", ",\"date_time\":{\"type\":1,\"value\":\"2020-10-30T09:00\"}", ",\"date_time\":{\"type\":2,\"value\":\"2020-10-30T09:00\"}" }) |clock| {
        const body = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"directions_type\":\"none\",\"locations\":[{{\"lat\":{d},\"lon\":{d},\"heading\":180,\"heading_tolerance\":45}},{{\"lat\":{d},\"lon\":{d}}}]{s}}}", .{ stop.lat, stop.lng, to.lat, to.lng, clock });
        const root = try town.endpoint.post(a, "/route", body, 200);
        const corner = place(&town, "C");
        const start = place(&town, "B");
        const expected = detour + stop.distance(start) + start.distance(corner) + corner.distance(to);
        try testing.expectApproxEqAbs(expected, number(try dig(root.get("trip").?, .{ "summary", "length" })) * 1000, 4);
    }
}

// Ported from test_closure_penalty.cc and test_search_filter.cc using a pinned
// live closure observation on each directed edge (Valhalla 3.9.3).
test "live closure penalties find the earliest exit from a closed stretch" {
    const auto = routing.costing.auto;
    const Adapter = MotorTestCost(auto);
    const endpoints = routing.search.endpoints;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("A---B---C---D---E\n    |       |\n    F-------G", 100), &.{
        .{ .label = "AB", .tags = road }, .{ .label = "BC", .tags = road }, .{ .label = "CD", .tags = road },
        .{ .label = "DE", .tags = road }, .{ .label = "BF", .tags = road }, .{ .label = "FG", .tags = road },
        .{ .label = "GD", .tags = road },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    const ab = try directedBetween(view, &fixture, "A", "B");
    const bc = try directedBetween(view, &fixture, "B", "C");
    const cd = try directedBetween(view, &fixture, "C", "D");
    const de = try directedBetween(view, &fixture, "D", "E");
    const bf = try directedBetween(view, &fixture, "B", "F");
    const start = snapLocation(&.{snapEdge(ab, 0.5, 0)}, &.{});
    const goal = snapLocation(&.{snapEdge(de, 0.5, 0)}, &.{});
    const closures = [_]format.EdgeId{ ab, bc, cd };
    const classes = view.classes.?;
    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    var engine = try search.Search(Adapter, routing.search.queue.Heap).init(testing.allocator, view);
    defer engine.deinit();
    const cases = [_]struct { profile: []const u8, next: format.EdgeId }{
        .{ .profile = "{\"closure_factor\":1}", .next = bc },
        .{ .profile = "{\"closure_factor\":9}", .next = bf },
        .{ .profile = "{\"closure_factor\":9,\"ignore_closures\":true}", .next = bc },
        .{ .profile = "{\"closure_factor\":9,\"speed_types\":[\"constrained\"]}", .next = bc },
    };
    const options: endpoints.Options = .{ .costing = .auto, .timing = try restrictionTiming("2026-11-02T12:00", true) };
    for (cases) |case| {
        var warnings: std.ArrayList(routing.costing.base.Warning) = .empty;
        const input = try routing.api.json.parse(a, case.profile);
        var profile = try auto.Model.canonicalize(try auto.parse(a, .auto, input, &warnings, .none));
        profile.permission.filter_closures = false;
        const tables = try routing.costing.compiled.compileInto(auto.Model, profile, classes, try a.alloc(f32, classes.len), .none);
        const cost: Adapter = .{ .profile = &profile, .tables = &tables, .closures = .{ .edges = &closures } };
        const route = try endpoints.route(&engine, &arena, cost, start, goal, options, search.Zero{}, .{});
        try testing.expectEqual(ab, route.segments[0].edge);
        try testing.expectEqual(case.next, route.segments[1].edge);
        try testing.expectEqual(de, route.segments[route.segments.len - 1].edge);
        arena.reset();
    }
}

fn closureSnap(edges: []const routing.snap.candidates.PathEdge, exclude: bool) routing.snap.candidates.PathLocation {
    var location = snapLocation(edges, &.{});
    location.exclude_closures = exclude;
    return location;
}

fn expectClosurePath(view: *const graph.reader.View, fixture: *const gurka.Map, path: routing.search.endpoints.Path, names: []const []const u8) !void {
    errdefer {
        std.debug.print("\nActual ways", .{});
        for (path.segments) |segment| {
            const id = view.wayId(segment.edge) catch continue;
            for (fixture.osm.ways) |way| {
                if (way.id == id) std.debug.print(" {s}", .{way.label});
            }
        }
        std.debug.print("\n", .{});
    }
    try testing.expectEqual(names.len, path.segments.len);
    for (path.segments, names) |segment, name| {
        const way = fixture.findWay(name).?;
        try testing.expectEqual(@as(u64, @intCast(way.id)), try view.wayId(segment.edge));
    }
}

fn checkClosurePenalty(comptime model: type, a: std.mem.Allocator, view: *const graph.reader.View, fixture: *const gurka.Map, mode: anytype, costing: routing.api.request.Costing, edges: []const format.EdgeId) !void {
    const endpoints = routing.search.endpoints;
    const Adapter = MotorTestCost(model);
    const qt = try directedBetween(view, fixture, "T", "Q");
    const be = try directedBetween(view, fixture, "B", "E");
    const fc = try directedBetween(view, fixture, "F", "C");
    const da = try directedBetween(view, fixture, "D", "A");
    const from = closureSnap(&.{ snapEdge(qt, 1.0 / 3.0, 0), snapEdge(try view.oppEdge(qt), 2.0 / 3.0, 0) }, false);
    const closed_goal = closureSnap(&.{ snapEdge(be, 1.0 / 3.0, 0), snapEdge(try view.oppEdge(be), 2.0 / 3.0, 0) }, false);
    const cases = [_]struct {
        factor: []const u8,
        goal: routing.snap.candidates.PathLocation,
        path: []const []const u8,
    }{
        .{ .factor = "1", .goal = closed_goal, .path = &.{ "QT", "NQ", "KN", "HK", "EH", "BE" } },
        .{ .factor = "9", .goal = closed_goal, .path = &.{ "QT", "TU", "RU", "OR", "LO", "IL", "FI", "CF", "BC", "BE" } },
        .{ .factor = "9", .goal = closureSnap(&.{snapEdge(fc, 1, 0)}, true), .path = &.{ "QT", "TU", "RU", "OR", "LO", "IL", "FI", "CF" } },
        .{ .factor = "9", .goal = closureSnap(&.{snapEdge(da, 1, 0)}, true), .path = &.{ "QT", "ST", "PS", "MP", "JM", "GJ", "DG", "AD" } },
    };
    var engine = try search.Search(Adapter, routing.search.queue.Heap).init(testing.allocator, view);
    defer engine.deinit();
    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    for (cases) |case| {
        const json = try std.fmt.allocPrint(a, "{{\"closure_factor\":{s},\"speed_types\":[\"freeflow\",\"constrained\",\"predicted\",\"current\"]}}", .{case.factor});
        const input = try routing.api.json.parse(a, json);
        var warnings: std.ArrayList(routing.costing.base.Warning) = .empty;
        const request = if (comptime model == routing.costing.truck)
            try model.parse(a, input, &warnings, .none)
        else
            try model.parse(a, mode, input, &warnings, .none);
        const profile = try model.Model.canonicalize(request);
        const classes = view.classes.?;
        const tables = try routing.costing.compiled.compileInto(model.Model, profile, classes, try a.alloc(f32, classes.len), .none);
        const adapter: Adapter = .{ .profile = &profile, .tables = &tables, .closures = .{ .edges = edges } };
        for ([_]search.Direction{ .forward, .reverse }) |direction| {
            errdefer std.debug.print("\nclosure costing={s} factor={s} direction={s} goal={s}\n", .{ @tagName(costing), case.factor, @tagName(direction), case.path[case.path.len - 1] });
            const options: endpoints.Options = .{
                .costing = costing,
                .direction = direction,
                .timing = try restrictionTiming("2026-11-02T12:00", true),
            };
            const path = try endpoints.route(&engine, &arena, adapter, from, case.goal, options, search.Zero{}, .{});
            try expectClosurePath(view, fixture, path, case.path);
            arena.reset();
        }
    }
}

// Ported from test/gurka/test_closure_penalty.cc (Valhalla 3.9.3).
test "closure penalties choose between a closed road and an open bypass in six motor modes" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const fixture = try @import("examples.zig").closurePenalty(a);
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    var closed: [12]format.EdgeId = undefined;
    for ([_][]const u8{ "BE", "EH", "HK", "NQ", "QT", "KN" }, 0..) |name, i| {
        closed[2 * i] = try directedBetween(view, &fixture, name[0..1], name[1..2]);
        closed[2 * i + 1] = try view.oppEdge(closed[2 * i]);
    }
    // The upstream test leaves KN open. Also close it to exercise a fully
    // closed route between the admitted endpoints.
    for ([_][]const format.EdgeId{ closed[0..10], &closed }) |edges| {
        for (std.enums.values(routing.costing.auto.Mode)) |mode| {
            const costing = std.meta.stringToEnum(routing.api.request.Costing, @tagName(mode)).?;
            try checkClosurePenalty(routing.costing.auto, a, view, &fixture, mode, costing, edges);
        }
        for (std.enums.values(routing.costing.motorcycle.Mode)) |mode| {
            const costing = std.meta.stringToEnum(routing.api.request.Costing, @tagName(mode)).?;
            try checkClosurePenalty(routing.costing.motorcycle, a, view, &fixture, mode, costing, edges);
        }
        try checkClosurePenalty(routing.costing.truck, a, view, &fixture, {}, .truck, edges);
    }
}

// Extends the closure waypoint cases in test/gurka/test_search_filter.cc.
test "waypoint closure filters admit adjacent terminal closures and reject intermediate closures" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const one_way: gurka.Tags = &.{ .{ .key = "highway", .value = "primary" }, .{ .key = "oneway", .value = "yes" } };
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("A---B---C---D---E---F\n    |       |\n    X-------Y", 100), &.{
        .{ .label = "AB", .tags = one_way }, .{ .label = "BC", .tags = one_way }, .{ .label = "CD", .tags = one_way },
        .{ .label = "DE", .tags = one_way }, .{ .label = "EF", .tags = one_way }, .{ .label = "BX", .tags = one_way },
        .{ .label = "XY", .tags = one_way }, .{ .label = "YD", .tags = one_way },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    const ab = try directedBetween(view, &fixture, "A", "B");
    const bc = try directedBetween(view, &fixture, "B", "C");
    const de = try directedBetween(view, &fixture, "D", "E");
    const ef = try directedBetween(view, &fixture, "E", "F");
    const Auto = routing.costing.auto;
    const Adapter = MotorTestCost(Auto);
    const endpoints = routing.search.endpoints;
    const input = try routing.api.json.parse(a, "{\"closure_factor\":1}");
    var warnings: std.ArrayList(routing.costing.base.Warning) = .empty;
    const profile = try Auto.Model.canonicalize(try Auto.parse(a, .auto, input, &warnings, .none));
    const classes = view.classes.?;
    const tables = try routing.costing.compiled.compileInto(Auto.Model, profile, classes, try a.alloc(f32, classes.len), .none);
    const adapter: Adapter = .{ .profile = &profile, .tables = &tables, .closures = .{ .edges = &.{ bc, de, ef } } };
    var counting = routing.infra.arena.CountingAllocator.init(testing.allocator);
    var engine = try search.Search(Adapter, routing.search.queue.Heap).init(counting.allocator(), view);
    defer engine.deinit();
    var arena = routing.infra.arena.Arena.init(counting.allocator(), .{});
    defer arena.deinit();
    const from = closureSnap(&.{snapEdge(ab, 0.5, 0)}, true);
    const finish = closureSnap(&.{snapEdge(ef, 0.75, 0)}, false);
    var denied_finish = finish;
    denied_finish.exclude_closures = true;
    const on_finish = closureSnap(&.{snapEdge(ef, 0.25, 0)}, false);
    var denied_start = on_finish;
    denied_start.exclude_closures = true;

    const point = fixture.findNode("E").?.location.midpoint(fixture.findNode("F").?.location);
    const snap = routing.snap.candidates;
    const snap_cost: ClosureCost = .{ .edges = .{ ef, try view.oppEdge(ef) } };
    const correlated = try snap.search(view, a, .{
        .lat = point.lat,
        .lng = point.lng,
        .minimum_reachability = 0,
        .search_filter = .{ .exclude_closures = false },
    }, .{}, snap_cost, .none);
    const ranked = try endpoints.rank(a, correlated, .auto, .{});
    for (ranked.all) |candidate| {
        if (candidate.edge != ef) continue;
        try testing.expect(candidate.allowsClosure(true));
        break;
    } else return error.MissingTestEdge;

    for ([_]search.Direction{ .forward, .reverse }) |direction| {
        const options: endpoints.Options = .{ .costing = .auto, .direction = direction };
        const path = try endpoints.route(&engine, &arena, adapter, from, finish, options, search.Zero{}, .{});
        try expectClosurePath(view, &fixture, path, &.{ "AB", "BX", "XY", "YD", "DE", "EF" });
        arena.reset();
        try testing.expectError(error.NoPath, endpoints.route(&engine, &arena, adapter, from, denied_finish, options, search.Zero{}, .{}));
        arena.reset();
        const same = try endpoints.route(&engine, &arena, adapter, on_finish, finish, options, search.Zero{}, .{});
        try expectClosurePath(view, &fixture, same, &.{"EF"});
        try testing.expectEqual(@as(f32, 0.25), same.segments[0].begin);
        try testing.expectEqual(@as(f32, 0.75), same.segments[0].end);
        arena.reset();
        try testing.expectError(error.NoPath, endpoints.route(&engine, &arena, adapter, denied_start, finish, options, search.Zero{}, .{}));
        arena.reset();
        try testing.expectError(error.NoPath, endpoints.route(&engine, &arena, adapter, on_finish, denied_finish, options, search.Zero{}, .{}));
        arena.reset();
    }
    counting.resetCounts();
    _ = try endpoints.route(&engine, &arena, adapter, from, finish, .{ .costing = .auto }, search.Zero{}, .{});
    try testing.expectEqual(0, counting.calls());
}

test "closed edge labels retain whether they can still leave the origin closure" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const primary: gurka.Tag = .{ .key = "highway", .value = "primary" };
    const one_way: gurka.Tag = .{ .key = "oneway", .value = "yes" };
    const usual: gurka.Tags = &.{ primary, one_way, .{ .key = "maxspeed", .value = "45" } };
    const bypass: gurka.Tags = &.{ primary, one_way, .{ .key = "maxspeed", .value = "90" } };
    const layout = try gurka.mapToCoordinates("S---A---B---C---D---T\n\n      X       Y", 100);
    const fixture = try gurka.Map.init(a, layout, &.{
        .{ .label = "SA", .tags = usual },
        .{ .label = "AB", .tags = &.{ primary, one_way, .{ .key = "maxspeed", .value = "25" } } },
        .{ .label = "AXB", .tags = bypass },
        .{ .label = "BC", .tags = usual },
        .{ .label = "CD", .tags = &.{ primary, one_way, .{ .key = "maxspeed", .value = "10" } } },
        .{ .label = "CYD", .tags = bypass },
        .{ .label = "DT", .tags = usual },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    var closed: [5]format.EdgeId = undefined;
    for ([_][]const u8{ "SA", "AB", "BC", "CD", "DT" }, &closed) |name, *id| {
        id.* = try directedBetween(view, &fixture, name[0..1], name[1..2]);
    }
    const Auto = routing.costing.auto;
    const Adapter = MotorTestCost(Auto);
    const endpoints = routing.search.endpoints;
    var warnings: std.ArrayList(routing.costing.base.Warning) = .empty;
    const profile = try Auto.Model.canonicalize(try Auto.parse(a, .auto, .null, &warnings, .none));
    const classes = view.classes.?;
    const tables = try routing.costing.compiled.compileInto(Auto.Model, profile, classes, try a.alloc(f32, classes.len), .none);
    const adapter: Adapter = .{ .profile = &profile, .tables = &tables, .closures = .{ .edges = &closed } };
    var engine = try search.Search(Adapter, routing.search.queue.Heap).init(testing.allocator, view);
    defer engine.deinit();
    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    const from = closureSnap(&.{snapEdge(closed[0], 0.5, 0)}, false);
    const to = closureSnap(&.{snapEdge(closed[4], 0.5, 0)}, false);
    for ([_]search.Direction{ .forward, .reverse }) |direction| {
        const options: endpoints.Options = .{ .costing = .auto, .direction = direction, .timing = try restrictionTiming("2026-11-02T12:00", true) };
        const result = try endpoints.route(&engine, &arena, adapter, from, to, options, search.Zero{}, .{});
        // AXB reaches BC more cheaply, but that label entered a terminal
        // closure and cannot take CYD. The more expensive arrival can.
        try expectClosurePath(view, &fixture, result, &.{ "SA", "AB", "BC", "CYD", "DT" });
        arena.reset();
    }
}

// Ported from test/gurka/test_exclude_cash_only_tolls.cc (Valhalla 3.9.3).
test "cash-only toll exclusions route around the booth or reject the gravel alternative" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const primary: gurka.Tags = &.{.{ .key = "highway", .value = "primary" }};
    const layout = try gurka.mapToCoordinates(
        \\A-----------B-------------C-------------D-------------E
        \\            |                           |
        \\            |                           |
        \\            |                           |
        \\            F---------------------------G
    , 10);
    const fixture = try gurka.Map.init(a, layout, &.{
        .{ .label = "AB", .tags = primary },                                                                                       .{ .label = "BC", .tags = primary }, .{ .label = "CD", .tags = primary },
        .{ .label = "DE", .tags = primary },                                                                                       .{ .label = "BF", .tags = primary }, .{ .label = "GD", .tags = primary },
        .{ .label = "FG", .tags = &.{ .{ .key = "highway", .value = "residential" }, .{ .key = "surface", .value = "gravel" } } },
    }, &.{.{ .label = "C", .tags = &.{ .{ .key = "barrier", .value = "toll_booth" }, .{ .key = "payment:coins", .value = "true" } } }}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    const cases = [_]struct { settings: []const u8, path: ?[]const []const u8 }{
        .{ .settings = "{}", .path = &.{ "AB", "BC", "CD", "DE" } },
        .{ .settings = "{\"exclude_cash_only_tolls\":false}", .path = &.{ "AB", "BC", "CD", "DE" } },
        .{ .settings = "{\"exclude_cash_only_tolls\":true}", .path = &.{ "AB", "BF", "FG", "GD", "DE" } },
        .{ .settings = "{\"exclude_cash_only_tolls\":true,\"exclude_unpaved\":true}", .path = null },
    };
    for (cases) |case| {
        for ([_]routing.costing.auto.Mode{ .auto, .bus, .taxi }) |mode| {
            try checkMotorTrip(routing.costing.auto, mode, a, view, &fixture, "A", "E", case.settings, case.path);
        }
        try checkTruckTrip(a, view, &fixture, "A", "E", case.settings, case.path);
    }
}

// Ported from the routed cases in test_hard_exclusions_highways.cc and
// test_hard_exclusions_bridge_tunnel_tolls.cc (Valhalla 3.9.3).
test "hard edge exclusions permit leaving an excluded stretch and forbid entering it" {
    const ordinary = gurka.Tag{ .key = "highway", .value = "residential" };
    const cases = [_]struct { tags: gurka.Tags, options: []const u8 }{
        .{ .tags = &.{.{ .key = "highway", .value = "motorway" }}, .options = "{\"shortest\":true,\"exclude_highways\":true}" },
        .{ .tags = &.{ ordinary, .{ .key = "bridge", .value = "yes" } }, .options = "{\"shortest\":true,\"exclude_bridges\":true}" },
        .{ .tags = &.{ ordinary, .{ .key = "tunnel", .value = "yes" } }, .options = "{\"shortest\":true,\"exclude_tunnels\":true}" },
        .{ .tags = &.{ ordinary, .{ .key = "toll", .value = "yes" } }, .options = "{\"shortest\":true,\"exclude_tolls\":true}" },
    };
    for (cases) |case| {
        var storage: std.heap.ArenaAllocator = .init(testing.allocator);
        defer storage.deinit();
        const a = storage.allocator();
        const road: gurka.Tags = &.{ordinary};
        const layout = try gurka.mapToCoordinates("E----F----G----H----I----A----J----K----L\n                              |    |\n                              M----N", 100);
        const fixture = try gurka.Map.init(a, layout, &.{
            .{ .label = "EF", .tags = case.tags }, .{ .label = "FG", .tags = case.tags }, .{ .label = "GH", .tags = road },
            .{ .label = "HI", .tags = road },      .{ .label = "IA", .tags = road },      .{ .label = "AJ", .tags = road },
            .{ .label = "JK", .tags = case.tags }, .{ .label = "KL", .tags = road },      .{ .label = "JM", .tags = road },
            .{ .label = "MN", .tags = road },      .{ .label = "NK", .tags = road },
        }, &.{}, &.{});
        var built = try Built.assemble(fixture.osm, 1);
        defer built.deinit();
        const view = &built.bundle.view;
        for ([_]routing.costing.auto.Mode{ .auto, .bus, .taxi }) |mode| {
            const model = routing.costing.auto;
            try checkMotorTrip(model, mode, a, view, &fixture, "I", "L", "{\"shortest\":true}", &.{ "IA", "AJ", "JK", "KL" });
            try checkMotorTrip(model, mode, a, view, &fixture, "I", "L", case.options, &.{ "IA", "AJ", "JM", "MN", "NK", "KL" });
            try checkMotorTrip(model, mode, a, view, &fixture, "E", "H", case.options, &.{ "EF", "FG", "GH" });
            try checkMotorTrip(model, mode, a, view, &fixture, "H", "E", case.options, null);
        }
        try checkTruckTrip(a, view, &fixture, "I", "L", case.options, &.{ "IA", "AJ", "JM", "MN", "NK", "KL" });
        try checkMotorTrip(routing.costing.motorcycle, .motorcycle, a, view, &fixture, "I", "L", case.options, &.{ "IA", "AJ", "JM", "MN", "NK", "KL" });
    }
}

// Ported from the interior exclusions and smoothness cases in
// test/gurka/test_exclude_unpaved_smoothness.cc (Valhalla 3.9.3).
test "smoothness adds an unpaved exclusion unless a surface or track grade takes precedence" {
    const road = gurka.Tag{ .key = "highway", .value = "residential" };
    const layout = try gurka.mapToCoordinates("A---B---C---D\n    |   |\n    E---F", 100);
    const cases = [_]struct { tags: gurka.Tags, ordinary: bool = true, excluded: bool }{
        .{ .tags = &.{ road, .{ .key = "smoothness", .value = "bad" } }, .excluded = true },
        .{ .tags = &.{ road, .{ .key = "smoothness", .value = "bad" }, .{ .key = "surface", .value = "asphalt" } }, .excluded = false },
        .{ .tags = &.{ road, .{ .key = "smoothness", .value = "bad" }, .{ .key = "tracktype", .value = "grade1" } }, .excluded = false },
        .{ .tags = &.{ road, .{ .key = "smoothness", .value = "impassable" } }, .ordinary = false, .excluded = true },
    };
    const direct: []const []const u8 = &.{ "AB", "BC", "CD" };
    const detour: []const []const u8 = &.{ "AB", "BE", "EF", "FC", "CD" };
    for (cases) |case| {
        var storage: std.heap.ArenaAllocator = .init(testing.allocator);
        defer storage.deinit();
        const a = storage.allocator();
        const fixture = try gurka.Map.init(a, layout, &.{
            .{ .label = "AB", .tags = &.{road} }, .{ .label = "BC", .tags = case.tags }, .{ .label = "CD", .tags = &.{road} },
            .{ .label = "BE", .tags = &.{road} }, .{ .label = "EF", .tags = &.{road} },  .{ .label = "FC", .tags = &.{road} },
        }, &.{}, &.{});
        var built = try Built.assemble(fixture.osm, 1);
        defer built.deinit();
        const view = &built.bundle.view;
        for ([_]routing.costing.auto.Mode{ .auto, .bus, .taxi }) |mode| {
            try checkMotorTrip(routing.costing.auto, mode, a, view, &fixture, "A", "D", "{}", if (case.ordinary) direct else detour);
            try checkMotorTrip(routing.costing.auto, mode, a, view, &fixture, "A", "D", "{\"exclude_unpaved\":true}", if (case.excluded) detour else direct);
        }
        try checkTruckTrip(a, view, &fixture, "A", "D", "{\"exclude_unpaved\":true}", if (case.excluded) detour else direct);
    }
}

// Ported from test/gurka/test_construction.cc (Valhalla 3.9.3).
test "construction edges require build inclusion and a routing override" {
    const auto = routing.costing.auto;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const construction: gurka.Tag = .{ .key = "highway", .value = "construction" };
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("A---------B--------C\n                   |\n                   D", 100), &.{
        .{ .label = "AB", .tags = &.{.{ .key = "highway", .value = "primary" }} },
        .{ .label = "BC", .tags = &.{ construction, .{ .key = "construction", .value = "primary" } } },
        .{ .label = "CD", .tags = &.{construction} },
    }, &.{}, &.{});
    var excluded = try Built.assemble(fixture.osm, 1);
    defer excluded.deinit();
    try testing.expectEqual(2, excluded.bundle.view.edges.len);

    var included = try Built.assembleWithOptions(fixture.osm, .{ .scratch_dir = "", .workers = 1, .content = .{ .include_construction = true } });
    defer included.deinit();
    const view = &included.bundle.view;
    try testing.expectEqual(4, view.edges.len);
    const bc = try directedBetween(view, &fixture, "B", "C");
    const attributes = try view.class((try view.edge(bc)).cls.class_id);
    try testing.expectEqual(@backingInt(graph.constants.Use.construction), attributes.category.use);
    try testing.expectEqual(0, attributes.access.forward);
    try testing.expectEqual(0, attributes.access.reverse);
    try checkMotorTrip(auto, .auto, a, view, &fixture, "A", "C", "{}", null);
    try checkMotorTrip(auto, .auto, a, view, &fixture, "A", "C", "{\"ignore_construction\":true}", &.{ "AB", "BC" });
}

// As in test/gurka/test_conditional_restrictions.cc, test_crosswalk.cc and
// test_route.cc (Valhalla 3.9.3).
test "a route tells of opening hours, calls a sidewalk a walkway and passes over a small island" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const road: gurka.Tag = .{ .key = "highway", .value = "secondary" };
    const footway: gurka.Tag = .{ .key = "highway", .value = "footway" };
    var town: OsrmTown = undefined;
    try town.start(a, try gurka.mapToCoordinates(
        \\G---H---A---B---C---D
        \\
        \\
        \\        E---F
    , 100), &.{
        .{ .label = "GHAB", .tags = &.{road} },
        .{ .label = "BC", .tags = &.{ road, .{ .key = "hgv:conditional", .value = "yes @ (09:00-12:00)" }, .{ .key = "access:conditional", .value = "no @ (13:00-14:00)" } } },
        .{ .label = "CD", .tags = &.{ footway, .{ .key = "footway", .value = "sidewalk" }, .{ .key = "name", .value = "" } } },
        .{ .label = "EF", .tags = &.{road} },
    }, &.{}, &.{});
    defer town.deinit();
    var blocks: graph.blocks.Blocks = .{ .gpa = testing.allocator };
    defer blocks.deinit();
    town.svc.blocks = &blocks;
    const Case = struct { from: []const u8, to: []const u8, costing: []const u8, minimum: u32 = 50, timed: bool = false, instruction: []const u8 = "", status: u16 = 200 };
    for ([_]Case{
        .{ .from = "A", .to = "C", .costing = "auto", .timed = true },
        .{ .from = "A", .to = "C", .costing = "truck", .timed = true },
        .{ .from = "A", .to = "B", .costing = "auto" },
        .{ .from = "C", .to = "D", .costing = "pedestrian", .instruction = "Walk east on the walkway." },
        // Nothing leads to the island. With streets nearby that lead further, the
        // place is on those.
        .{ .from = "G", .to = "E", .costing = "auto", .minimum = 0, .status = 400 },
        .{ .from = "G", .to = "E", .costing = "auto", .minimum = 3 },
    }) |case| {
        town.svc.limits.places.minimum_reachability = case.minimum;
        const points = [_]routing.geo.PointLL{ town.fixture.findNode(case.from).?.location, town.fixture.findNode(case.to).?.location };
        const body = try std.fmt.allocPrint(a, "{{\"costing\":\"{s}\",\"locations\":{s}}}", .{ case.costing, try placesJson(a, &points) });
        const root: std.json.Value = .{ .object = try town.endpoint.post(a, "/route", body, case.status) };
        if (case.status != 200) {
            try testing.expectEqual(442, (try dig(root, .{"error_code"})).integer);
            continue;
        }
        try testing.expectEqual(case.timed, (try dig(root, .{ "trip", "summary", "has_time_restrictions" })).bool);
        try testing.expectEqual(case.timed, (try dig(root, .{ "trip", "legs", 0, "summary", "has_time_restrictions" })).bool);
        const maneuver = try dig(root, .{ "trip", "legs", 0, "maneuvers", 0 });
        try testing.expectEqual(case.timed, maneuver.object.get("has_time_restrictions") != null);
        if (case.instruction.len != 0) try testing.expectEqualStrings(case.instruction, (try dig(maneuver, .{"instruction"})).string);
    }
}

// As in test/gurka/test_graphfilter.cc, test_use_platforms.cc and test_rest_area.cc (Valhalla 3.9.3).
test "a build leaves out the kinds of streets that its options name" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const service: gurka.Tag = .{ .key = "highway", .value = "service" };
    const rest: gurka.Tag = .{ .key = "service", .value = "rest_area" };
    const ways = [_]gurka.Way{
        .{ .label = "AB", .tags = &.{.{ .key = "highway", .value = "primary" }} },
        .{ .label = "BC", .tags = &.{ .{ .key = "highway", .value = "cycleway" }, .{ .key = "foot", .value = "no" } } },
        .{ .label = "CD", .tags = &.{.{ .key = "highway", .value = "footway" }} },
        .{ .label = "DE", .tags = &.{ service, .{ .key = "service", .value = "driveway" }, .{ .key = "access", .value = "private" } } },
        .{ .label = "EF", .tags = &.{ service, .{ .key = "service", .value = "driveway" } } },
        .{ .label = "FG", .tags = &.{ service, rest } },
        .{ .label = "GH", .tags = &.{ service, rest, .{ .key = "amenity", .value = "yes" } } },
        .{ .label = "HI", .tags = &.{.{ .key = "highway", .value = "motorway" }} },
        .{ .label = "IJ", .tags = &.{.{ .key = "highway", .value = "platform" }} },
        .{ .label = "JK", .tags = &.{ .{ .key = "highway", .value = "construction" }, .{ .key = "construction", .value = "primary" } } },
    };
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("A--B--C--D--E--F--G--H--I--J--K", 100), &ways, &.{
        .{ .label = "A", .tags = &.{.{ .key = "urban", .value = "true" }} },
    }, &.{});
    const Content = build.edges.Content;
    const cases = [_]struct { content: Content, missing: []const []const u8 }{
        .{ .content = .{}, .missing = &.{ "IJ", "JK" } },
        .{ .content = .{ .include_platforms = true, .include_construction = true }, .missing = &.{} },
        .{ .content = .{ .include_driveways = false }, .missing = &.{ "DE", "IJ", "JK" } },
        .{ .content = .{ .include_driving = false }, .missing = &.{ "HI", "IJ", "JK" } },
        .{ .content = .{ .include_bicycle = false }, .missing = &.{ "BC", "IJ", "JK" } },
        .{ .content = .{ .include_pedestrian = false }, .missing = &.{ "CD", "IJ", "JK" } },
        .{ .content = .{ .use_rest_area = true, .use_urban_tag = true }, .missing = &.{ "IJ", "JK" } },
    };
    for (cases) |case| {
        var built = try Built.assembleWithOptions(fixture.osm, .{ .scratch_dir = "", .workers = 1, .content = case.content });
        defer built.deinit();
        const view = &built.bundle.view;
        try testing.expectEqual(2 * (ways.len - case.missing.len), view.edges.len);
        for (ways) |way| {
            const edge = directedBetween(view, &fixture, way.label[0..1], way.label[1..2]);
            for (case.missing) |label| {
                if (std.mem.eql(u8, label, way.label)) break;
            } else {
                const use: graph.constants.Use = @fromBackingInt((try view.class((try view.edge(try edge)).cls.class_id)).category.use);
                if (way.label[0] == 'F') try testing.expectEqual(@as(@TypeOf(use), if (case.content.use_rest_area) .rest_area else .service_road), use);
                if (way.label[0] == 'G') try testing.expectEqual(@as(@TypeOf(use), if (case.content.use_rest_area) .service_area else .service_road), use);
                continue;
            }
            try testing.expect(std.meta.isError(edge));
        }
        if (case.content.use_urban_tag) {
            const tail = (try view.edge(try directedBetween(view, &fixture, "B", "A"))).head;
            const head = (try view.edge(try directedBetween(view, &fixture, "A", "B"))).head;
            try testing.expectEqual(15, (try view.node(@fromBackingInt(tail))).attr.density);
            try testing.expectEqual(0, (try view.node(@fromBackingInt(head))).attr.density);
        }
    }
}

// Ported from TaggedValuesStandalone in test/gurka/test_tagged_values.cc
// (Valhalla 3.9.3).
test "a graph keeps the ids of OSM nodes if the build asks for them" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const primary: gurka.Tags = &.{.{ .key = "highway", .value = "primary" }};
    const ways = [_]gurka.Way{
        .{ .label = "ABCDEFG", .tags = primary }, .{ .label = "GH", .tags = primary },     .{ .label = "HIJKLMNOP", .tags = primary },
        .{ .label = "PQ", .tags = primary },      .{ .label = "QRSTUV", .tags = primary }, .{ .label = "VW", .tags = primary },
        .{ .label = "WXYZ", .tags = primary },
    };
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("ABCDEFG---HIJKLMNOP---QRSTUV---WXYZ", 50), &ways, &.{}, &.{});
    const ids = [26]i64{
        987_653,    987_654,    987_655,    987_656, 987_657, 3,   789,     98_765_432, 98_765_431,
        98_765_430, 98_765_429, 98_765_428, 300,     987_661, 400, 987_662, 500_000,    987_663,
        600,        987_664,    700,        987_665, 800_000, -2,  -1,      1,
    };
    const nodes = try a.dupe(gurka.OsmNode, fixture.osm.nodes);
    for (nodes) |*node| node.id = ids[node.label[0] - 'A'];
    const lines = try a.dupe(gurka.OsmWay, fixture.osm.ways);
    for (lines) |*line| {
        const refs = try a.alloc(i64, line.label.len);
        for (refs, line.label) |*ref, letter| ref.* = ids[letter - 'A'];
        line.refs = refs;
    }
    const dataset: gurka.Dataset = .{ .nodes = nodes, .ways = lines, .relations = &.{} };

    for ([_]build.edges.NodeIds{ .none, .ends, .all }) |kept| {
        var built = try Built.assembleWithOptions(dataset, .{ .scratch_dir = "", .workers = 2, .node_ids = kept });
        defer built.deinit();
        const view = &built.bundle.view;
        for (ways) |way| {
            const label = way.label;
            const ends = [_][]const u8{ label[0..1], label[label.len - 1 ..] };
            for ([_]bool{ false, true }) |back| {
                const id = try directedBetween(view, &fixture, ends[@intFromBool(back)], ends[@intFromBool(!back)]);
                const record = try view.coldRecord(id);
                var stored = record.osmNodes();
                switch (kept) {
                    .none => {},
                    .ends => for (ends) |end| try testing.expectEqual(@as(u64, @bitCast(ids[end[0] - 'A'])), (try stored.next()).?),
                    .all => for (label) |letter| try testing.expectEqual(@as(u64, @bitCast(ids[letter - 'A'])), (try stored.next()).?),
                }
                try testing.expectEqual(null, try stored.next());
            }
        }

        var svc: routing.api.service.Service = .{ .graph = view };
        svc.register(.locate, routing.api.locate_action.handle);
        svc.register(.trace_attributes, routing.api.trace_attributes_action.handle);
        var endpoint = Endpoint.init(&svc);
        defer endpoint.deinit();
        var points: [5]routing.geo.PointLL = undefined;
        for (&points, "EGHKM") |*point, letter| point.* = fixture.findNode(&.{letter}).?.location;
        const located = try endpoint.send("/locate", &.{}, try std.fmt.allocPrint(a, "{{\"verbose\":true,\"costing\":\"auto\",\"locations\":{s}}}", .{try placesJson(a, points[3..4])}), 200);
        const places = (try std.json.parseFromSliceLeaky(std.json.Value, a, located.body.items, .{ .allocate = .alloc_always })).array.items;
        for (places[0].object.get("edges").?.array.items) |edge| {
            const listed = edge.object.get("edge_info").?.object.get("osm_node_ids");
            try testing.expectEqual(kept == .none, listed == null);
            if (listed) |list| {
                const expected: []const u8 = if (kept == .all) "HIJKLMNOP" else "HP";
                try testing.expectEqual(expected.len, list.array.items.len);
                for (expected, list.array.items) |letter, id| try testing.expectEqual(ids[letter - 'A'], id.integer);
            }
        }

        for ([_]bool{ false, true }) |back| {
            if (back) std.mem.reverse(routing.geo.PointLL, &points);
            const traced = try endpoint.post(a, "/trace_attributes", try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"shape_match\":\"map_snap\",\"shape\":{s}}}", .{try placesJson(a, &points)}), 200);
            const edges = traced.get("edges").?.array.items;
            const along: []const u8 = if (back) "PHGA" else "AGHP";
            try testing.expectEqual(along.len - 1, edges.len);
            for (edges, along[0 .. along.len - 1], along[1..]) |edge, from, to| {
                const begin = edge.object.get("node_id");
                const end = edge.object.get("end_node").?.object.get("node_id");
                try testing.expectEqual(kept == .none, begin == null);
                try testing.expectEqual(kept == .none, end == null);
                if (kept == .none) continue;
                try testing.expectEqual(ids[from - 'A'], begin.?.integer);
                try testing.expectEqual(ids[to - 'A'], end.?.integer);
            }
        }
    }
}

// Ported from test/gurka/test_ferry_connections.cc (Valhalla 3.9.3).
test "streets for customers on the way to a ferry are open to all" {
    const trunk: gurka.Tags = &.{.{ .key = "highway", .value = "trunk" }};
    const open: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
    const customers: gurka.Tags = &.{ .{ .key = "highway", .value = "residential" }, .{ .key = "access", .value = "customers" } };
    const ferry: gurka.Tags = &.{
        .{ .key = "motor_vehicle", .value = "yes" }, .{ .key = "motorcar", .value = "yes" },   .{ .key = "bicycle", .value = "yes" },
        .{ .key = "moped", .value = "yes" },         .{ .key = "bus", .value = "yes" },        .{ .key = "hov", .value = "yes" },
        .{ .key = "taxi", .value = "yes" },          .{ .key = "motorcycle", .value = "yes" }, .{ .key = "route", .value = "ferry" },
    };
    // The street at the ferry decides: only one that is for customers opens
    // the streets behind it. A crossing of 1.4 km opens none.
    for ([_]f64{ 500, 200 }) |grid| {
        var storage: std.heap.ArenaAllocator = .init(testing.allocator);
        defer storage.deinit();
        const a = storage.allocator();
        const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates(
            \\A--B--C--D------E--F---G--H--M
            \\   |  |            |   |
            \\   I--J            K---L
        , grid), &.{
            .{ .label = "AB", .tags = trunk },     .{ .label = "BC", .tags = customers },
            .{ .label = "BIJC", .tags = open },    .{ .label = "CD", .tags = customers },
            .{ .label = "DE", .tags = ferry },     .{ .label = "EF", .tags = open },
            .{ .label = "FG", .tags = customers }, .{ .label = "FKLG", .tags = open },
            .{ .label = "GH", .tags = open },      .{ .label = "HM", .tags = trunk },
        }, &.{}, &.{});
        var built = try Built.assemble(fixture.osm, 1);
        defer built.deinit();
        const view = &built.bundle.view;
        const long = grid == 500;
        for ([_]struct { []const u8, []const u8, bool }{ .{ "B", "C", !long }, .{ "C", "D", !long }, .{ "F", "G", true } }) |street| {
            for ([_][2][]const u8{ .{ street[0], street[1] }, .{ street[1], street[0] } }) |ends| {
                const edge = try view.edge(try directedBetween(view, &fixture, ends[0], ends[1]));
                try testing.expectEqual(street[2], (try view.class(edge.cls.class_id)).flags.destination_only);
            }
        }
        if (!long) continue;
        const expected: []const []const u8 = &.{ "AB", "BC", "CD", "DE", "EF", "FKLG", "GH", "HM" };
        for ([_]routing.costing.auto.Mode{ .auto, .bus, .taxi }) |mode|
            try checkMotorTrip(routing.costing.auto, mode, a, view, &fixture, "A", "M", "{}", expected);
        try checkTruckTrip(a, view, &fixture, "A", "M", "{}", expected);
        try checkMotorTrip(routing.costing.motorcycle, .motorcycle, a, view, &fixture, "A", "M", "{}", expected);
    }
}

// Ported from test/gurka/test_sump_buster.cc (Valhalla 3.9.3).
test "sump buster barriers respect the mode mask and explicit access" {
    const barrier: gurka.Tags = &.{.{ .key = "barrier", .value = "sump_buster" }};
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
    const defaults: []const gurka.Node = &.{ .{ .label = "F", .tags = barrier }, .{ .label = "G", .tags = barrier } };
    const overrides: []const gurka.Node = &.{
        .{ .label = "F", .tags = &.{
            barrier[0],                              .{ .key = "bus", .value = "no" },   .{ .key = "hgv", .value = "no" },
            .{ .key = "motorcycle", .value = "no" }, .{ .key = "moped", .value = "no" }, .{ .key = "foot", .value = "no" },
            .{ .key = "bicycle", .value = "no" },
        } },
        .{ .label = "G", .tags = &.{ barrier[0], .{ .key = "motorcar", .value = "yes" } } },
    };
    for ([_]bool{ false, true }) |override| {
        var storage: std.heap.ArenaAllocator = .init(testing.allocator);
        defer storage.deinit();
        const a = storage.allocator();
        const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates(
            \\A----B----C----D------------E
            \\     |         |            |
            \\     F         G            H
            \\     |         |            |
            \\     I----J----K------------L
        , 100), &.{
            .{ .label = "AB", .tags = road }, .{ .label = "BC", .tags = road }, .{ .label = "CD", .tags = road }, .{ .label = "DE", .tags = road },
            .{ .label = "BF", .tags = road }, .{ .label = "DG", .tags = road }, .{ .label = "EH", .tags = road }, .{ .label = "FI", .tags = road },
            .{ .label = "GK", .tags = road }, .{ .label = "HL", .tags = road }, .{ .label = "IJ", .tags = road }, .{ .label = "JK", .tags = road },
            .{ .label = "KL", .tags = road },
        }, if (override) overrides else defaults, &.{});
        var built = try Built.assemble(fixture.osm, 1);
        defer built.deinit();
        const view = &built.bundle.view;
        const short: []const []const u8 = &.{ "AB", "BF", "FI" };
        const long: []const []const u8 = &.{ "AB", "BC", "CD", "DE", "EH", "HL", "KL", "JK", "IJ" };
        const through: []const []const u8 = &.{ "AB", "BC", "CD", "DG", "GK", "JK", "IJ" };
        const unrestricted = if (override) through else short;
        for ([_]routing.costing.auto.Mode{ .auto, .bus, .taxi }) |mode| {
            try checkMotorTrip(routing.costing.auto, mode, a, view, &fixture, "A", "I", "{}", if (override or mode == .bus) unrestricted else long);
        }
        try checkTruckTrip(a, view, &fixture, "A", "I", "{}", unrestricted);
        for ([_]routing.costing.motorcycle.Mode{ .motorcycle, .motor_scooter }) |mode| {
            try checkMotorTrip(routing.costing.motorcycle, mode, a, view, &fixture, "A", "I", "{}", unrestricted);
        }
        const from = try at(view, fixture.findNode("A").?.location.toFixed());
        const to = try at(view, fixture.findNode("I").?.location.toFixed());
        var engine = try RestrictionSearch.init(testing.allocator, view);
        defer engine.deinit();
        var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
        defer arena.deinit();
        for ([_]graph.constants.AccessMask{ .{ .pedestrian = true }, .{ .bicycle = true } }) |access| {
            const path = try engine.run(&arena, .{ .modes = @bitCast(access) }, .{ .origin = from, .destination = to }, search.Zero{}, .{});
            try expectWayPath(view, &fixture, path, .forward, unrestricted);
            arena.reset();
        }
    }
}

// Ported from AccessPsvWay, AccessPsvNode and the directional overrides in
// test/gurka/test_access.cc (Valhalla 3.9.3).
test "public-service access applies on both ways and barrier nodes" {
    const auto = routing.costing.auto;
    const road = gurka.Tag{ .key = "highway", .value = "residential" };
    const denied = gurka.Tag{ .key = "access", .value = "no" };
    const psv = gurka.Tag{ .key = "psv", .value = "yes" };
    const layout = try gurka.mapToCoordinates("A---B---C---D---E\n    |       |\n    F-------G", 100);
    for ([_]bool{ false, true }) |node_restriction| {
        var storage: std.heap.ArenaAllocator = .init(testing.allocator);
        defer storage.deinit();
        const a = storage.allocator();
        const fixture = try gurka.Map.init(a, layout, &.{
            .{ .label = "AB", .tags = &.{road} },
            .{ .label = "BC", .tags = if (node_restriction) &.{road} else &.{ road, denied, psv } },
            .{ .label = "CD", .tags = &.{road} },
            .{ .label = "DE", .tags = &.{road} },
            .{ .label = "BF", .tags = &.{road} },
            .{ .label = "FG", .tags = &.{road} },
            .{ .label = "GD", .tags = &.{road} },
        }, if (node_restriction) &.{.{ .label = "C", .tags = &.{ .{ .key = "barrier", .value = "gate" }, denied, psv } }} else &.{}, &.{});
        var built = try Built.assemble(fixture.osm, 1);
        defer built.deinit();
        const view = &built.bundle.view;
        try checkMotorTrip(auto, .auto, a, view, &fixture, "A", "E", "{}", &.{ "AB", "BF", "FG", "GD", "DE" });
        for ([_]auto.Mode{ .bus, .taxi }) |mode| {
            try checkMotorTrip(auto, mode, a, view, &fixture, "A", "E", "{}", &.{ "AB", "BC", "CD", "DE" });
        }
    }
}

// Ported from the access and oneway cases in test_access.cc, test_oneways.cc
// and test_route.cc (Valhalla 3.9.3).
test "motorcar access overrides for each direction remain distinct from oneways" {
    const auto = routing.costing.auto;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const road = gurka.Tag{ .key = "highway", .value = "residential" };
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("A---B---C---D---E\n            |\n            F", 10), &.{
        .{ .label = "AB", .tags = &.{road} },
        .{ .label = "BC", .tags = &.{
            road,                                           .{ .key = "motor_vehicle:forward", .value = "no" }, .{ .key = "motorcar:forward", .value = "yes" },
            .{ .key = "motorcar:backward", .value = "no" },
        } },
        .{ .label = "CD", .tags = &.{road} },
        .{ .label = "DE", .tags = &.{ road, .{ .key = "oneway", .value = "yes" } } },
        .{ .label = "DF", .tags = &.{road} },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    try checkMotorTrip(auto, .auto, a, view, &fixture, "A", "D", "{}", &.{ "AB", "BC", "CD" });
    try checkMotorTrip(auto, .auto, a, view, &fixture, "D", "A", "{}", null);
    try checkMotorTrip(auto, .auto, a, view, &fixture, "D", "A", "{\"ignore_access\":true}", &.{ "CD", "BC", "AB" });
    try checkMotorTrip(auto, .auto, a, view, &fixture, "D", "E", "{}", &.{"DE"});
    try checkMotorTrip(auto, .auto, a, view, &fixture, "E", "D", "{}", null);
    try checkMotorTrip(auto, .auto, a, view, &fixture, "E", "D", "{\"ignore_oneways\":true}", &.{"DE"});
    try checkMotorTrip(auto, .bus, a, view, &fixture, "A", "D", "{}", null);
    try checkMotorTrip(auto, .bus, a, view, &fixture, "D", "A", "{}", &.{ "CD", "BC", "AB" });
}

// Ported from test/gurka/test_oneways_foot_bike.cc (Valhalla 3.9.3).
test "foot and bicycle one-ways keep their own direction on shared roads and paths" {
    const road = gurka.Tag{ .key = "highway", .value = "unclassified" };
    const layout = try gurka.mapToCoordinates("A---B---C---D\n    |   |\n    E---F", 100);
    const cases = [_]struct { highway: []const u8, oneway: []const u8, forward: bool, backward: bool, motor: bool }{
        .{ .highway = "unclassified", .oneway = "yes", .forward = true, .backward = false, .motor = true },
        .{ .highway = "footway", .oneway = "yes", .forward = true, .backward = false, .motor = false },
        .{ .highway = "footway", .oneway = "-1", .forward = false, .backward = true, .motor = false },
    };
    for (cases) |case| {
        var storage: std.heap.ArenaAllocator = .init(testing.allocator);
        defer storage.deinit();
        const fixture = try gurka.Map.init(storage.allocator(), layout, &.{
            .{ .label = "AB", .tags = &.{road} }, .{ .label = "CD", .tags = &.{road} },
            .{ .label = "BE", .tags = &.{road} }, .{ .label = "EF", .tags = &.{road} },
            .{ .label = "FC", .tags = &.{road} },
            .{ .label = "BC", .tags = &.{
                .{ .key = "highway", .value = case.highway },
                .{ .key = "oneway", .value = "yes" },
                .{ .key = "bicycle", .value = "yes" },
                .{ .key = "oneway:bicycle", .value = case.oneway },
                .{ .key = "oneway:foot", .value = case.oneway },
            } },
        }, &.{}, &.{});
        var built = try Built.assemble(fixture.osm, 1);
        defer built.deinit();
        const view = &built.bundle.view;
        const left = try at(view, fixture.findNode("A").?.location.toFixed());
        const right = try at(view, fixture.findNode("D").?.location.toFixed());
        var engine = try RestrictionSearch.init(testing.allocator, view);
        defer engine.deinit();
        var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
        defer arena.deinit();
        for ([_]graph.constants.AccessMask{ .{ .auto = true }, .{ .bicycle = true }, .{ .pedestrian = true } }) |mask| {
            const costing: RestrictionMotor = .{ .modes = @bitCast(mask) };
            const shortcut_forward = if (mask.auto) case.motor else case.forward;
            const shortcut_backward = !mask.auto and case.backward;
            for ([_]search.Direction{ .forward, .reverse }) |direction| {
                const outbound = try engine.run(&arena, costing, .{ .origin = left, .destination = right, .direction = direction }, search.Zero{}, .{});
                try expectWayPath(view, &fixture, outbound, direction, if (shortcut_forward) &.{ "AB", "BC", "CD" } else &.{ "AB", "BE", "EF", "FC", "CD" });
                arena.reset();
                const inbound = try engine.run(&arena, costing, .{ .origin = right, .destination = left, .direction = direction }, search.Zero{}, .{});
                try expectWayPath(view, &fixture, inbound, direction, if (shortcut_backward) &.{ "CD", "BC", "AB" } else &.{ "CD", "FC", "EF", "BE", "AB" });
                arena.reset();
            }
        }
    }
}

// Ported from test/gurka/test_permissible_dimensions.cc and the dimensional
// cases in test_ignore_restrictions.cc (Valhalla 3.9.3).
test "motor dimensions select roads at their inclusive limits" {
    const dimensions = [_]struct { tag: []const u8, option: []const u8, unit: []const u8 }{
        .{ .tag = "maxwidth", .option = "width", .unit = "m" },
        .{ .tag = "maxheight", .option = "height", .unit = "m" },
        .{ .tag = "maxlength", .option = "length", .unit = "m" },
        .{ .tag = "maxweight", .option = "weight", .unit = "t" },
    };
    const road = gurka.Tag{ .key = "highway", .value = "residential" };
    const layout = try gurka.mapToCoordinates("A----B----C----D----E\n     |         |    |\n     |         |    |\n     I----H----G----F", 100);
    for (dimensions) |dimension| {
        var storage: std.heap.ArenaAllocator = .init(testing.allocator);
        defer storage.deinit();
        const a = storage.allocator();
        const upper = try std.fmt.allocPrint(a, "2.0{s}", .{dimension.unit});
        const lower = try std.fmt.allocPrint(a, "1.9{s}", .{dimension.unit});
        const fixture = try gurka.Map.init(a, layout, &.{
            .{ .label = "AB", .tags = &.{road} },
            .{ .label = "BC", .tags = &.{ road, .{ .key = dimension.tag, .value = "2.0" } } },
            .{ .label = "CD", .tags = &.{ road, .{ .key = dimension.tag, .value = upper } } },
            .{ .label = "DE", .tags = &.{road} },
            .{ .label = "EF", .tags = &.{road} },
            .{ .label = "FG", .tags = &.{road} },
            .{ .label = "GH", .tags = &.{road} },
            .{ .label = "HI", .tags = &.{road} },
            .{ .label = "DG", .tags = &.{ road, .{ .key = dimension.tag, .value = "1.9" } } },
            .{ .label = "BI", .tags = &.{ road, .{ .key = dimension.tag, .value = lower } } },
        }, &.{}, &.{});
        var built = try Built.assemble(fixture.osm, 1);
        defer built.deinit();
        const view = &built.bundle.view;
        const cases = [_]struct { value: []const u8, path: ?[]const []const u8 }{
            .{ .value = "1.8", .path = &.{ "AB", "BI" } },
            .{ .value = "1.9", .path = &.{ "AB", "BI" } },
            .{ .value = "2.0", .path = &.{ "AB", "BC", "CD", "DE", "EF", "FG", "GH", "HI" } },
            .{ .value = "2.1", .path = null },
        };
        for (cases) |case| {
            // The non-vehicular override leaves vehicle dimensions active.
            const settings = try std.fmt.allocPrint(a, "{{\"{s}\":{s},\"ignore_non_vehicular_restrictions\":true}}", .{ dimension.option, case.value });
            for ([_]routing.costing.auto.Mode{ .auto, .bus, .taxi }) |mode| {
                try checkMotorTrip(routing.costing.auto, mode, a, view, &fixture, "A", "I", settings, case.path);
            }
            try checkTruckTrip(a, view, &fixture, "A", "I", settings, case.path);
        }
        for ([_]routing.costing.motorcycle.Mode{ .motorcycle, .motor_scooter }) |mode| {
            try checkMotorTrip(routing.costing.motorcycle, mode, a, view, &fixture, "A", "I", "{}", &.{ "AB", "BI" });
        }
    }
}

// Ported from test/gurka/test_destination_only.cc.
test "destination-only shortcuts compete at their entry cost in both directions" {
    const auto = routing.costing.auto;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const road = gurka.Tag{ .key = "highway", .value = "unclassified" };
    const layout = try gurka.mapToCoordinates(
        \\A----B----C----D----E
        \\     |         |    |
        \\     |         |    |
        \\     I----H----G----F
    , 100);
    const regular: []const []const u8 = &.{ "AB", "BC", "CD", "DE", "EF", "FG", "GH", "HI" };
    for ([_][]const u8{ "motor_vehicle", "hgv" }) |mode_tag| {
        const fixture = try gurka.Map.init(a, layout, &.{
            .{ .label = "AB", .tags = &.{road} },
            .{ .label = "BC", .tags = &.{road} },
            .{ .label = "CD", .tags = &.{road} },
            .{ .label = "DE", .tags = &.{road} },
            .{ .label = "EF", .tags = &.{road} },
            .{ .label = "FG", .tags = &.{road} },
            .{ .label = "GH", .tags = &.{road} },
            .{ .label = "HI", .tags = &.{road} },
            .{ .label = "DG", .tags = &.{ road, .{ .key = mode_tag, .value = "destination" } } },
            .{ .label = "BI", .tags = &.{ road, .{ .key = "access", .value = "private" } } },
        }, &.{}, &.{});
        var built = try Built.assemble(fixture.osm, 1);
        defer built.deinit();
        const view = &built.bundle.view;
        const hgv = std.mem.eql(u8, mode_tag, "hgv");
        try checkMotorTrip(auto, .auto, a, view, &fixture, "A", "I", "{}", if (hgv) &.{ "AB", "BC", "CD", "DG", "GH", "HI" } else regular);
        try checkMotorTrip(auto, .auto, a, view, &fixture, "A", "I", "{\"destination_only_penalty\":0}", &.{ "AB", "BI" });
        if (hgv) try checkTruckTrip(a, view, &fixture, "A", "I", "{}", regular);
    }
}

test "consecutive destination-only edges charge one entry in either direction" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const fixture = try @import("examples.zig").accessRegions(storage.allocator());
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    const from = try at(view, fixture.findNode("A").?.location.toFixed());
    const to = try at(view, fixture.findNode("F").?.location.toFixed());
    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    var engine = try RestrictionSearch.init(testing.allocator, view);
    defer engine.deinit();
    for ([_]search.Direction{ .forward, .reverse }) |direction| {
        const request: search.Request = .{ .origin = from, .destination = to, .direction = direction };
        const baseline = (try engine.run(&arena, RestrictionMotor{}, request, search.Zero{}, .{})).best().*;
        arena.reset();
        const priced = try engine.run(&arena, RestrictionMotor{ .destination_penalty = 17 }, request, search.Zero{}, .{});
        try expectWayPath(view, &fixture, priced, direction, &.{ "AB", "BC", "CD", "DE", "EF" });
        try testing.expectEqual(baseline.cost + 17, priced.best().cost);
        try testing.expectEqual(baseline.secs, priced.best().secs);
        arena.reset();
    }
}

// Ported from test/gurka/test_access.cc and test/gurka/test_deadend_barrier.cc.
test "private driveways admit their endpoints while tagged barriers retain access" {
    const auto = routing.costing.auto;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "primary" }};
    const layout = try gurka.mapToCoordinates("A---B---C\n    |   |\n    D   E", 10);
    for ([_][]const u8{ "private", "no" }) |access| {
        const fixture = try gurka.Map.init(a, layout, &.{
            .{ .label = "AB", .tags = road },
            .{ .label = "BC", .tags = road },
            .{ .label = "BD", .tags = &.{ .{ .key = "highway", .value = "service" }, .{ .key = "service", .value = "driveway" }, .{ .key = "access", .value = "private" } } },
            .{ .label = "CE", .tags = road },
        }, &.{.{ .label = "C", .tags = &.{ .{ .key = "barrier", .value = "gate" }, .{ .key = "access", .value = access } } }}, &.{});
        var built = try Built.assemble(fixture.osm, 1);
        defer built.deinit();
        const view = &built.bundle.view;
        try checkMotorTrip(auto, .auto, a, view, &fixture, "A", "D", "{}", &.{ "AB", "BD" });
        try checkMotorTrip(auto, .auto, a, view, &fixture, "D", "A", "{}", &.{ "BD", "AB" });
        try checkMotorTrip(auto, .auto, a, view, &fixture, "A", "E", "{}", if (std.mem.eql(u8, access, "private")) &.{ "AB", "BC", "CE" } else null);
    }
}

// As in test/gurka/test_not_thru_pruning.cc, mark directed edges to model
// existing bundles with not-thru regions whose only entrance is required.
test "not-thru labels do not remove routes through a required entrance" {
    const auto = routing.costing.auto;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("A---B---C---D---E", 25), &.{
        .{ .label = "AB", .tags = road },
        .{ .label = "BC", .tags = road },
        .{ .label = "CD", .tags = road },
        .{ .label = "DE", .tags = road },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    var view = built.bundle.view;
    const base_classes = view.classes.?;
    const classes = try a.alloc(graph.class_table.EdgeClass, base_classes.len + 1);
    @memcpy(classes[0..base_classes.len], base_classes);
    view.classes = classes;
    const edges = try a.dupe(format.EdgeHot, view.edges);
    view.edges = edges;
    const bc = try directedBetween(&view, &fixture, "B", "C");
    const bc_edge = &edges[@backingInt(bc)];
    classes[base_classes.len] = base_classes[bc_edge.cls.class_id];
    classes[base_classes.len].flags.not_thru = true;
    bc_edge.cls.class_id = @intCast(base_classes.len);
    try checkMotorTrip(auto, .auto, a, &view, &fixture, "A", "E", "{}", &.{ "AB", "BC", "CD", "DE" });
    try checkMotorTrip(auto, .auto, a, &view, &fixture, "A", "C", "{}", &.{ "AB", "BC" });
    try checkMotorTrip(auto, .auto, a, &view, &fixture, "B", "E", "{}", &.{ "BC", "CD", "DE" });

    const loop = try @import("examples.zig").accessRegions(a);
    var built_loop = try Built.assemble(loop.osm, 1);
    defer built_loop.deinit();
    const loop_view = &built_loop.bundle.view;
    const lp = try directedBetween(loop_view, &loop, "L", "P");
    try testing.expect((try loop_view.class((try loop_view.edge(lp)).cls.class_id)).flags.not_thru);
    try checkMotorTrip(auto, .auto, a, loop_view, &loop, "K", "N", "{}", &.{ "KL", "LP", "PQRSP", "PQRSP", "LP", "LM", "MN" });
}

test "a destination-only endpoint still respects a timed access denial" {
    const endpoints = routing.search.endpoints;
    const Recost = routing.search.legs.Recost;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const road = gurka.Tag{ .key = "highway", .value = "residential" };
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("A---B---C", 10), &.{
        .{ .label = "AB", .tags = &.{road} },
        .{ .label = "BC", .tags = &.{
            road,
            .{ .key = "access", .value = "private" },
            .{ .key = "motor_vehicle:conditional", .value = "no @ (Mo-Fr 07:00-09:00)" },
        } },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    const ab = try directedBetween(view, &fixture, "A", "B");
    const bc = try directedBetween(view, &fixture, "B", "C");
    const origin = snapLocation(&.{snapEdge(ab, 0.5, 0)}, &.{});
    const target = snapLocation(&.{snapEdge(bc, 0.5, 0)}, &.{});
    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    var engine = try RestrictionSearch.init(testing.allocator, view);
    defer engine.deinit();
    var options: endpoints.Options = .{ .costing = .auto, .timing = try restrictionTiming("2026-11-02T06:00", false) };
    const open = try endpoints.route(&engine, &arena, RestrictionMotor{}, origin, target, options, search.Zero{}, .{});
    try testing.expectEqual(bc, open.segments[open.segments.len - 1].edge);
    try testing.expect(!open.retried);
    const open_cost = try Recost.walk(view, RestrictionMotor{}, open.segments, null, .forward, .{ .timing = options.timing, .ignore_access = false });
    try testing.expectApproxEqRel(open.cost, open_cost.cost, 1e-4);
    const sections = [2]endpoints.Segment{ open.segments[0], open.segments[1] };
    arena.reset();
    options.timing = try restrictionTiming("2026-11-02T08:00", false);
    try testing.expectError(error.NoPath, endpoints.route(&engine, &arena, RestrictionMotor{}, origin, target, options, search.Zero{}, .{}));
    try testing.expectError(error.InvalidRouteAccess, Recost.walk(view, RestrictionMotor{}, &sections, null, .forward, .{ .timing = options.timing, .ignore_access = false }));
}

// Ported from test/gurka/test_truck.cc.
test "Gurka truck dimension and hazmat limits in both search directions" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const road = gurka.Tag{ .key = "highway", .value = "residential" };
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("A---B---C---D", 10), &.{
        .{ .label = "AB", .tags = &.{road} },
        .{ .label = "BC", .tags = &.{
            road,
            .{ .key = "maxheight:forward", .value = "5" },
            .{ .key = "maxwidth", .value = "3" },
            .{ .key = "maxlength", .value = "25" },
            .{ .key = "maxweight", .value = "35" },
            .{ .key = "maxaxleload", .value = "10" },
            .{ .key = "maxaxles", .value = "8" },
            .{ .key = "hazmat", .value = "destination" },
        } },
        .{ .label = "CD", .tags = &.{road} },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 2);
    defer built.deinit();
    const view = &built.bundle.view;
    try checkTruckTrip(a, view, &fixture, "A", "D", "{}", &.{ "AB", "BC", "CD" });
    for ([_][]const u8{
        "{\"height\":6}",    "{\"width\":4}",      "{\"length\":30}",     "{\"weight\":36}",
        "{\"hazmat\":true}", "{\"axle_load\":11}", "{\"axle_count\":10}",
    }) |options| {
        try checkTruckTrip(a, view, &fixture, "A", "D", options, null);
    }
    try checkTruckTrip(a, view, &fixture, "D", "A", "{\"height\":6}", &.{ "CD", "BC", "AB" });
    try checkTruckTrip(a, view, &fixture, "A", "D", "{\"height\":6,\"ignore_restrictions\":true}", &.{ "AB", "BC", "CD" });
    try checkTruckTrip(a, view, &fixture, "A", "D", "{\"height\":5,\"width\":3,\"length\":25,\"weight\":35,\"axle_load\":10,\"axle_count\":8}", &.{ "AB", "BC", "CD" });
}

// Ported from test/gurka/test_truck.cc.
test "Gurka truck route preference selects the designated detour" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const road = gurka.Tag{ .key = "highway", .value = "residential" };
    const layout = try gurka.mapToCoordinates(
        \\A------B
        \\|      |
        \\|      |
        \\|      |
        \\|      |
        \\|      C
        \\|      |
        \\E------D
    , 500);
    const fixture = try gurka.Map.init(a, layout, &.{
        .{ .label = "AB", .tags = &.{road} },
        .{ .label = "AE", .tags = &.{ road, .{ .key = "hgv", .value = "designated" } } },
        .{ .label = "BC", .tags = &.{road} },
        .{ .label = "CD", .tags = &.{road} },
        .{ .label = "ED", .tags = &.{road} },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 2);
    defer built.deinit();
    const view = &built.bundle.view;
    try checkTruckTrip(a, view, &fixture, "A", "C", "{}", &.{ "AB", "BC" });
    try checkTruckTrip(a, view, &fixture, "A", "C", "{\"use_truck_route\":1}", &.{ "AE", "ED", "CD" });
}

// Ported from the low-road-class detours in test/gurka/test_truck.cc.
test "Gurka truck low class entry penalty selects the higher class detour" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const speed = gurka.Tag{ .key = "maxspeed", .value = "30" };
    const primary: gurka.Tags = &.{ .{ .key = "highway", .value = "primary" }, speed };
    const local: gurka.Tags = &.{ .{ .key = "highway", .value = "residential" }, speed };
    const detour: gurka.Tags = &.{ .{ .key = "highway", .value = "unclassified" }, speed };
    const layout = try gurka.mapToCoordinates(
        \\    D---E
        \\    |   |
        \\S---A-B-C---T
    , 10);
    const fixture = try gurka.Map.init(a, layout, &.{
        .{ .label = "SA", .tags = primary },
        .{ .label = "AB", .tags = local },
        .{ .label = "BC", .tags = local },
        .{ .label = "CT", .tags = primary },
        .{ .label = "AD", .tags = detour },
        .{ .label = "DE", .tags = detour },
        .{ .label = "EC", .tags = detour },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 2);
    defer built.deinit();
    const view = &built.bundle.view;
    try checkTruckTrip(a, view, &fixture, "S", "T", "{\"low_class_factor\":1,\"low_class_penalty\":0}", &.{ "SA", "AB", "BC", "CT" });
    try checkTruckTrip(a, view, &fixture, "S", "T", "{\"low_class_factor\":1,\"low_class_penalty\":120}", &.{ "SA", "AD", "DE", "EC", "CT" });
}

// Ported from the motorcycle cases in test/gurka/test_use_options.cc.
test "Gurka motorcycle curvature preference takes the twisty road" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const layout = try gurka.mapToCoordinates(
        \\A---------G
        \\|        /
        \\B     E-F
        \\ \   /
        \\  C-D
    , 50);
    const road = gurka.Tag{ .key = "highway", .value = "primary" };
    const fixture = try gurka.Map.init(a, layout, &.{
        .{ .label = "AG", .tags = &.{ road, .{ .key = "name", .value = "Straight Road" } } },
        .{ .label = "ABCDEFG", .tags = &.{ road, .{ .key = "name", .value = "Twisty Road" } } },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 2);
    defer built.deinit();
    const view = &built.bundle.view;
    const model = routing.costing.motorcycle;
    try checkMotorTrip(model, .motorcycle, a, view, &fixture, "A", "G", "{}", &.{"AG"});
    try checkMotorTrip(model, .motorcycle, a, view, &fixture, "A", "G", "{\"use_curvature\":1}", &.{"ABCDEFG"});
    try checkMotorTrip(model, .motorcycle, a, view, &fixture, "A", "G", "{\"use_curvature\":0.75}", &.{"ABCDEFG"});
}

// Ported from ScooterTopSpeed and MotorcycleTopSpeed in test/gurka/test_speeds.cc.
test "Gurka motorcycle and scooter top speed switch the selected road" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const layout = try gurka.mapToCoordinates(
        \\B------C
        \\|      |
        \\|      |
        \\A      D
        \\|      |
        \\E------F
    , 10);
    const road = gurka.Tag{ .key = "highway", .value = "residential" };
    const fixture = try gurka.Map.init(a, layout, &.{
        .{ .label = "ABCD", .tags = &.{ road, .{ .key = "maxspeed", .value = "45" } } },
        .{ .label = "AEFD", .tags = &.{ road, .{ .key = "maxspeed", .value = "20" } } },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 2);
    defer built.deinit();
    const view = &built.bundle.view;
    const model = routing.costing.motorcycle;
    for ([_]model.Mode{ .motorcycle, .motor_scooter }) |mode| {
        try checkMotorTrip(model, mode, a, view, &fixture, "A", "D", "{}", &.{"ABCD"});
        try checkMotorTrip(model, mode, a, view, &fixture, "A", "D", "{\"top_speed\":20}", &.{"AEFD"});
    }
}

test "assembled gates and tolls retain shared costing attributes" {
    const base = routing.costing.base;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("A--G--B--T--C", 20), &.{
        .{ .label = "AG", .tags = road },
        .{ .label = "GB", .tags = road },
        .{ .label = "BT", .tags = &.{ road[0], .{ .key = "toll", .value = "yes" } } },
        .{ .label = "TC", .tags = road },
    }, &.{
        .{ .label = "G", .tags = &.{
            .{ .key = "barrier", .value = "gate" },
            .{ .key = "access", .value = "private" },
        } },
        .{ .label = "T", .tags = &.{
            .{ .key = "barrier", .value = "toll_booth" },
            .{ .key = "payment:notes", .value = "yes" },
            .{ .key = "payment:credit_cards", .value = "no" },
        } },
    }, &.{});
    var result = try Built.assemble(fixture.osm, 1);
    defer result.deinit();
    const view = &result.bundle.view;
    const gate = try view.node(try at(view, fixture.findNode("G").?.location.toFixed()));
    const booth = try view.node(try at(view, fixture.findNode("T").?.location.toFixed()));
    try testing.expect(gate.attr.tagged_access);
    try testing.expect(gate.attr.private_access);
    try testing.expect(booth.attr.cash_only_toll);

    const approach = try view.class((try view.edge(try directedBetween(view, &fixture, "A", "G"))).cls.class_id);
    const exit = try view.class((try view.edge(try directedBetween(view, &fixture, "G", "B"))).cls.class_id);
    const toll_id = try directedBetween(view, &fixture, "B", "T");
    const toll = try view.class((try view.edge(toll_id)).cls.class_id);
    const toll_reverse = try view.class((try view.edge(try view.oppEdge(toll_id))).cls.class_id);
    try testing.expect(!approach.flags.toll);
    try testing.expect(toll.flags.toll);
    try testing.expect(toll_reverse.flags.toll);

    var warnings: std.ArrayList(base.Warning) = .empty;
    const object = try routing.api.json.parse(a,
        \\{"exclude_cash_only_tolls":true,"exclude_tolls":true}
    );
    const options = try base.parse(a, object, .{}, &warnings, .none);
    const shared: base.Shared = .init(options);
    const turn: base.Turn = .{ .row = 0x40 };
    const gate_cost = shared.transition(gate, approach, exit, turn);
    try testing.expectEqual(@as(f32, 480), gate_cost.cost);
    try testing.expectEqual(@as(f32, 30), gate_cost.secs);
    const junction = try view.node(try at(view, fixture.findNode("B").?.location.toFixed()));
    const toll_cost = shared.transition(junction, exit, toll, turn);
    try testing.expectEqual(@as(f32, 15), toll_cost.cost);
    try testing.expectEqual(@as(f32, 15), toll_cost.secs);
    const permission: base.Permission = .init(options, .{ .auto = true }, true);
    try testing.expect(!permission.allowedNode(booth));
    try testing.expect(!permission.allowedTransition(exit, toll, turn));
}

// Ported from test/gurka/test_reach.cc.
test "bounded reach matches the nine-node grid and upstream live closure cases" {
    const snap = routing.snap;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const layout = try gurka.mapToCoordinatesAt("A---B---C\n|   |   |\nD---E---F\n|   |   |\nG---H---I\n\nK--L--M--N--O", 10, .{ .lng = 0.05, .lat = 0.2 });
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "primary" }};
    var ways: [16]gurka.Way = undefined;
    for ([_][]const u8{ "AB", "BC", "AD", "BE", "CF", "DE", "EF", "DG", "EH", "FI", "GH", "HI", "KL", "LM", "MN", "NO" }, &ways) |label, *way| {
        way.* = .{ .label = label, .tags = road };
    }
    const fixture = try gurka.Map.init(a, layout, &ways, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    const ab = try directedBetween(view, &fixture, "A", "B");
    const hi = try directedBetween(view, &fixture, "H", "I");
    const auto: snap.candidates.Access = .{ .mask = .{ .auto = true } };

    var finder: snap.reach.Finder = .{ .view = view, .arena = a, .limit = 50, .deadline = .none };
    try testing.expectEqual(snap.reach.Counts{ .inbound = 9, .outbound = 9 }, try finder.counts(ab, auto));
    try testing.expectEqual(snap.reach.Counts{ .inbound = 9, .outbound = 9 }, try finder.counts(hi, auto));

    const Traffic = struct {
        base: snap.candidates.Access,
        ids: [4]u64,
        filter_closures: bool,

        pub fn allowed(self: @This(), arc: snap.candidates.DirectedEdge) bool {
            return self.base.allowed(arc) and (!self.filter_closures or !self.closed(arc));
        }

        pub fn closed(self: @This(), arc: snap.candidates.DirectedEdge) bool {
            const way = arc.graph_view.wayId(arc.id) catch unreachable;
            return std.mem.indexOfScalar(u64, &self.ids, way) != null;
        }
    };

    var traffic: Traffic = .{ .base = auto, .ids = undefined, .filter_closures = true };
    for ([_][]const u8{ "AB", "BC", "AD", "BE" }, &traffic.ids) |label, *way| {
        way.* = @intCast(fixture.findWay(label).?.id);
    }
    finder = .{ .view = view, .arena = a, .limit = 50, .deadline = .none };
    try testing.expectEqual(snap.reach.Counts{}, try finder.counts(ab, traffic));
    try testing.expectEqual(snap.reach.Counts{ .inbound = 7, .outbound = 7 }, try finder.counts(hi, traffic));

    traffic.filter_closures = false;
    finder = .{ .view = view, .arena = a, .limit = 50, .deadline = .none };
    try testing.expectEqual(snap.reach.Counts{ .inbound = 8, .outbound = 8 }, try finder.counts(ab, traffic));
    try testing.expectEqual(snap.reach.Counts{ .inbound = 7, .outbound = 7 }, try finder.counts(hi, traffic));

    finder = .{ .view = view, .arena = a, .limit = 3, .deadline = .none };
    try testing.expectEqual(snap.reach.Counts{ .inbound = 3, .outbound = 3 }, try finder.counts(ab, auto));
    finder.deadline = .{ .at_ns = 0 };
    try testing.expectError(error.DeadlineExceeded, finder.counts(ab, auto));
}

test "location correlation counts one-way reach and reports unconnected and unsnappable locations" {
    const snap = routing.snap;
    const Location = routing.api.request.Location;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one_way: gurka.Tags = &.{
        .{ .key = "highway", .value = "residential" },
        .{ .key = "oneway", .value = "yes" },
        .{ .key = "bicycle", .value = "no" },
    };
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
    const layout = try gurka.mapToCoordinatesAt("A--B--C\n\nK--L--M", 40, .{ .lng = 9.6, .lat = 47.1 });
    const fixture = try gurka.Map.init(a, layout, &.{
        .{ .label = "AB", .tags = one_way },
        .{ .label = "BC", .tags = one_way },
        .{ .label = "KL", .tags = road },
        .{ .label = "LM", .tags = road },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    const auto: snap.candidates.Access = .{ .mask = .{ .auto = true } };
    const bike: snap.candidates.Access = .{ .mask = .{ .bicycle = true } };
    const end = try directedBetween(view, &fixture, "B", "C");
    var finder: snap.reach.Finder = .{ .view = view, .arena = a, .limit = 10, .deadline = .none };
    try testing.expectEqual(snap.reach.Counts{ .inbound = 2, .outbound = 1 }, try finder.counts(end, auto));
    try testing.expectEqual(snap.reach.Counts{}, try finder.counts(try view.oppEdge(end), auto));

    const start = fixture.findNode("A").?.location;
    const dead_end = fixture.findNode("C").?.location;
    const island = fixture.findNode("K").?.location;
    const start_input: Location = .{ .lat = start.lat, .lng = start.lng, .search_cutoff = 5 };
    const dead_end_input: Location = .{ .lat = dead_end.lat, .lng = dead_end.lng, .search_cutoff = 5 };
    const island_input: Location = .{ .lat = island.lat, .lng = island.lng, .search_cutoff = 5 };
    const correlated = try snap.candidates.search(view, a, dead_end_input, .{}, auto, .none);
    try testing.expectEqual(1, correlated.edges.len);
    try testing.expectEqual(end, correlated.edges[0].id);
    try testing.expectEqual(1, correlated.edges[0].reach.outbound);

    const route = try snap.location.route(view, a, &.{ start_input, dead_end_input }, .{}, auto, null, .none);
    try testing.expectEqual(2, route.ok.len);
    const disconnected = try snap.location.route(view, a, &.{ start_input, island_input }, .{}, auto, null, .none);
    try testing.expectEqual(170, disconnected.failure.code);
    // Both streets lie in one tile, so there it is a route that was not found.
    var blocks: graph.blocks.Blocks = .{ .gpa = testing.allocator };
    defer blocks.deinit();
    const unmatched = try snap.location.route(view, a, &.{ start_input, island_input }, .{}, auto, &blocks, .none);
    try testing.expectEqual(442, unmatched.failure.code);
    try testing.expectEqualStrings("Locations are in unconnected regions. Go check/edit the map at osm.org", disconnected.failure.entry().message);
    const no_edge = try snap.location.route(view, a, &.{ island_input, dead_end_input }, .{}, bike, null, .none);
    try testing.expectEqual(171, no_edge.failure.code);
    try testing.expectEqualStrings("No suitable edges near location", no_edge.failure.entry().message);
    var nearby = island_input;
    nearby.search_cutoff = 120;
    nearby.radius = 120;
    nearby.minimum_reachability = 3;
    const ranked = try snap.candidates.search(view, a, nearby, .{}, auto, .none);
    try testing.expect(ranked.edges.len >= 2);
    for (ranked.edges) |candidate| {
        try testing.expectEqual(snap.reach.Counts{ .inbound = 3, .outbound = 3 }, candidate.reach);
    }
    var inbound_only = dead_end_input;
    inbound_only.minimum_inbound_reachability = 2;
    try testing.expectEqual(snap.reach.Counts{ .inbound = 2, .outbound = 0 }, snap.candidates.thresholds(inbound_only, .{}));
    const one_direction = try snap.candidates.search(view, a, inbound_only, .{}, auto, .none);
    try testing.expectEqual(snap.reach.Counts{ .inbound = 2, .outbound = 1 }, one_direction.edges[0].reach);

    const missing = try snap.location.route(view, a, &.{start_input}, .{}, auto, null, .none);
    try testing.expectEqual(120, missing.failure.code);
}

test "matching many places does not keep the memory of each search" {
    const snap = routing.snap;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
    const layout = try gurka.mapToCoordinatesAt("A---B---C", 100, .{ .lng = 9.6, .lat = 47.1 });
    const fixture = try gurka.Map.init(arena.allocator(), layout, &.{ .{ .label = "AB", .tags = road }, .{ .label = "BC", .tags = road } }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const auto: snap.candidates.Access = .{ .mask = .{ .auto = true } };
    const at_a = fixture.findNode("A").?.location;
    // Together the searches for so many places take more than this request
    // may use.
    var request_memory = routing.infra.arena.Arena.init(testing.allocator, .{ .cap_bytes = 32 * 1024 * 1024 });
    defer request_memory.deinit();
    const locations = try arena.allocator().alloc(routing.api.request.Location, 8000);
    @memset(locations, .{ .lat = at_a.lat + 0.001, .lng = at_a.lng });
    const found = try snap.location.each(&built.bundle.view, request_memory.allocator(), locations, .{}, auto, .none);
    try testing.expectEqual(locations.len, found.ok.len);
    const alone = try snap.candidates.search(&built.bundle.view, arena.allocator(), locations[0], .{}, auto, .none);
    try testing.expect(alone.edges.len != 0);
    for (found.ok) |place| try testing.expectEqualDeep(alone, place);
}

test "places in blocks of tiles that do not touch are in unconnected regions" {
    const snap = routing.snap;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
    // A column is about 0.13 degrees, and a tile 0.25.
    const layout = try gurka.mapToCoordinatesAt("AB    CD", 10_000, .{ .lng = 9.6, .lat = 47.1 });
    const fixture = try gurka.Map.init(a, layout, &.{ .{ .label = "AB", .tags = road }, .{ .label = "CD", .tags = road } }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    var blocks: graph.blocks.Blocks = .{ .gpa = testing.allocator };
    defer blocks.deinit();
    const auto: snap.candidates.Access = .{ .mask = .{ .auto = true } };
    const from = fixture.findNode("A").?.location;
    const to = fixture.findNode("D").?.location;
    const result = try snap.location.route(&built.bundle.view, a, &.{ .{ .lat = from.lat, .lng = from.lng }, .{ .lat = to.lat, .lng = to.lng } }, .{}, auto, &blocks, .none);
    try testing.expectEqual(170, result.failure.code);
}

test "leased compiled classes drive graph-based snapping and the cold permission hook" {
    const costing = routing.costing.compiled;
    const snap = routing.snap;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const layout = try gurka.mapToCoordinatesAt("A--B--C", 50, .{ .lng = 9.6, .lat = 47.1 });
    const fixture = try gurka.Map.init(a, layout, &.{
        .{ .label = "AB", .tags = &.{.{ .key = "highway", .value = "residential" }} },
        .{ .label = "BC", .tags = &.{.{ .key = "highway", .value = "footway" }} },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    const Driver = struct {
        pub const Options = void;
        pub const Canonical = void;
        pub fn canonicalize(_: Options) !Canonical {}
        pub fn rules(_: Canonical) !costing.Rules {
            return .{ .node_access_mask = @bitCast(graph.constants.AccessMask{ .auto = true }) };
        }
        pub fn classFactor(_: Canonical, class: graph.class_table.EdgeClass) !f32 {
            return if (class.forwardAccess().auto) 1 else std.math.inf(f32);
        }
    };
    var cache = try costing.Cache(Driver).init(a, view.classes.?, 1);
    defer cache.deinit();
    var lease = try cache.acquire({}, .none);
    defer lease.release();
    const coordinate = fixture.findNode("B").?.location;
    const location: routing.api.request.Location = .{ .lat = coordinate.lat, .lng = coordinate.lng, .search_cutoff = 10 };
    const result = try snap.candidates.search(view, a, location, .{}, lease.tables(), .none);
    try testing.expectEqual(2, result.edges.len);
    const ab = try directedBetween(view, &fixture, "A", "B");
    const bc = try directedBetween(view, &fixture, "B", "C");
    const Cold = struct {
        blocked: ?format.EdgeId = null,
        pub fn allowed(self: @This(), _: *const graph.reader.View, id: format.EdgeId, _: *const format.EdgeHot) bool {
            return self.blocked != id;
        }
    };
    try testing.expect(costing.Kernel.slowAllowed(lease.tables(), view, ab, Cold{}));
    try testing.expect(!costing.Kernel.slowAllowed(lease.tables(), view, ab, Cold{ .blocked = ab }));
    try testing.expect(!costing.Kernel.slowAllowed(lease.tables(), view, bc, Cold{}));
}

/// The row-read pedestrian turn cost, which reads crossing sides and
/// elevator levels only when needed, must match the eager turn at every
/// movement through the node.
fn expectPedestrianRowTurns(view: *const routing.graph.reader.View, profile: *const routing.costing.pedestrian.Profile, tables: *const routing.costing.compiled.Compiled, node: routing.graph.format.NodeId) !void {
    const pedestrian = routing.costing.pedestrian;
    const record = try view.node(node);
    const range = try view.outEdgeRange(node);
    const degree = range.count();
    var checked: usize = 0;
    for (0..degree) |from_local| {
        const incoming = try view.opposingId(&view.edges[range.first + from_local]);
        const incoming_edge = try view.edge(incoming);
        const row = try view.turnRowAt(record, degree, incoming_edge.cls.opp_local);
        for (0..degree) |to_local| {
            const outgoing: routing.graph.format.EdgeId = @fromBackingInt(@as(u32, @intCast(range.first + to_local)));
            const outgoing_edge = try view.edge(outgoing);
            const from = try view.class(incoming_edge.cls.class_id);
            const to = try view.class(outgoing_edge.cls.class_id);
            const eager = pedestrian.Kernel.turnCost(profile, record, from, to, try pedestrian.Turn.read(view, node, incoming, outgoing));
            const lazy = try pedestrian.Kernel.turnCostRow(profile, record, from, to, .{
                .view = view,
                .node = node,
                .degree = degree,
                .incoming = incoming,
                .outgoing = outgoing,
                .from = incoming_edge.cls.opp_local,
                .to = outgoing_edge.cls.local,
                .row = row[outgoing_edge.cls.local],
            });
            try testing.expectEqual(@as(u32, @bitCast(eager.cost)), @as(u32, @bitCast(lazy.cost)));
            try testing.expectEqual(@as(u32, @bitCast(eager.secs)), @as(u32, @bitCast(lazy.secs)));
            if (!profile.pathClassAllowed(&routing.costing.base.smooth(to))) try testing.expectEqual(Cost.forbidden, pedestrian.Kernel.edgeCost(profile, tables, to, outgoing_edge.*, 0, .{}));
            checked += 1;
        }
    }
    try testing.expect(checked > 0);
    for (view.classes.?, 0..) |*class, id| {
        if (!profile.pathClassAllowed(&routing.costing.base.smooth(class))) try testing.expectEqual(std.math.inf(f32), tables.factor(@intCast(id)));
    }
}

test "pedestrian and bicycle turns use assembled crossing and elevator metadata" {
    const pedestrian = routing.costing.pedestrian;
    const bicycle = routing.costing.bicycle;
    const base = routing.costing.base;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const footway: gurka.Tags = &.{
        .{ .key = "highway", .value = "footway" },
        .{ .key = "name", .value = "Crossing path" },
        .{ .key = "bicycle", .value = "yes" },
    };
    const primary: gurka.Tags = &.{.{ .key = "highway", .value = "primary" }};
    const map = try gurka.mapToCoordinates("    N\n    |\nW---X---E\n    |\n    S", 20);
    const fixture = try gurka.Map.init(a, map, &.{
        .{ .label = "NX", .tags = footway },
        .{ .label = "XS", .tags = footway },
        .{ .label = "WX", .tags = primary },
        .{ .label = "XE", .tags = primary },
    }, &.{}, &.{});
    var bundle = try Built.assemble(fixture.osm, 1);
    defer bundle.deinit();
    const view = &bundle.bundle.view;
    const x = try at(view, fixture.findNode("X").?.location.toFixed());
    const in = try directedBetween(view, &fixture, "N", "X");
    const out = try directedBetween(view, &fixture, "X", "S");
    const from = try view.class((try view.edge(in)).cls.class_id);
    const to = try view.class((try view.edge(out)).cls.class_id);
    const turn = try pedestrian.Turn.read(view, x, in, out);
    try testing.expect(turn.sides.left and turn.sides.right);
    try testing.expectEqual(6, turn.base_turn.stopImpact());

    var warnings: std.ArrayList(base.Warning) = .empty;
    const options = try pedestrian.parse(a, .null, &warnings, .none);
    var cache = try pedestrian.Cache.init(testing.allocator, view.classes.?, 1);
    defer cache.deinit();
    var lease = try cache.acquire(options, .none);
    defer lease.release();
    const crossing = pedestrian.Kernel.turnCost(lease.profile(), try view.node(x), from, to, turn);
    for (0..view.nodes.len) |node| try expectPedestrianRowTurns(view, lease.profile(), lease.tables(), @fromBackingInt(@as(u32, @intCast(node))));
    try testing.expectEqual(@as(f32, 5), crossing.secs);
    try testing.expectEqual(@as(f32, 5), crossing.cost);
    try testing.expect(pedestrian.Kernel.allowed(lease.profile(), from, to, (try view.edge(out)).*, .{}));
    const walk = pedestrian.Kernel.edgeCost(lease.profile(), lease.tables(), to, (try view.edge(out)).*, 0, .{});
    try testing.expect(walk.cost > 0 and walk.secs > 0);
    var bike_cache = try bicycle.Cache.init(testing.allocator, view.classes.?, 1);
    defer bike_cache.deinit();
    var bike = try bike_cache.acquire(try bicycle.parse(a, .null, &warnings, .none), .none);
    defer bike.release();
    const bike_turn = try bicycle.Turn.read(view, x, in, out);
    try testing.expect(bicycle.Kernel.allowed(bike.profile(), from, to, bike_turn.base_turn, .{}));
    const bicycle_crossing = bicycle.Kernel.turnCost(bike.profile(), try view.node(x), from, to, bike_turn);
    try testing.expectEqual(@as(f32, 4.5), bicycle_crossing.secs);
    try testing.expectApproxEqAbs(@as(f32, 10.4625), bicycle_crossing.cost, 1e-5);

    const elevator = try gurka.Map.init(a, try gurka.mapToCoordinates("A--K--B", 20), &.{
        .{ .label = "AK", .tags = &.{ footway[0], .{ .key = "level", .value = "2" } } },
        .{ .label = "KB", .tags = &.{ footway[0], .{ .key = "level", .value = "5" } } },
    }, &.{.{ .label = "K", .tags = &.{.{ .key = "highway", .value = "elevator" }} }}, &.{});
    var building = try Built.assemble(elevator.osm, 1);
    defer building.deinit();
    const lift_view = &building.bundle.view;
    const k = try at(lift_view, elevator.findNode("K").?.location.toFixed());
    const entry = try directedBetween(lift_view, &elevator, "A", "K");
    const exit = try directedBetween(lift_view, &elevator, "K", "B");
    const elevator_turn = try pedestrian.Turn.read(lift_view, k, entry, exit);
    try testing.expectEqual(3, elevator_turn.levels);
    var lift_cache = try pedestrian.Cache.init(testing.allocator, lift_view.classes.?, 1);
    defer lift_cache.deinit();
    var lift_lease = try lift_cache.acquire(options, .none);
    defer lift_lease.release();
    for (0..lift_view.nodes.len) |node| try expectPedestrianRowTurns(lift_view, lift_lease.profile(), lift_lease.tables(), @fromBackingInt(@as(u32, @intCast(node))));
    const elevator_cost = pedestrian.Kernel.turnCost(lease.profile(), try lift_view.node(k), from, to, elevator_turn);
    try testing.expectEqual(@as(f32, 15), elevator_cost.cost);
    try testing.expectEqual(@as(f32, 0), elevator_cost.secs);
}

const search = routing.search.search;
const Cost = routing.costing.compiled.Cost;
const SearchTestCost = struct {
    seed: u32,
    omit: bool = false,
    ignore_turn_restrictions: bool = false,

    fn lengthCost(kernel: SearchTestCost, edge: format.EdgeId, len: u24) Cost {
        const weight = (@backingInt(edge) *% 2_654_435_761 +% kernel.seed) % 43;
        if (kernel.omit and weight < 6) return .forbidden;
        return .{ .cost = @floatFromInt(@as(u32, len) + weight), .secs = @floatFromInt(len) };
    }

    fn transitionCost(kernel: SearchTestCost, first: format.EdgeId, second: format.EdgeId, row: format.TurnEntry) Cost {
        const a = @backingInt(first);
        const b = @backingInt(second);
        const penalty = (a *% 951_177 +% b *% 37_157 +% kernel.seed) % 103;
        return .{ .cost = @floatFromInt(penalty), .secs = @floatFromInt((row >> 3) & 7) };
    }

    pub fn edgeCost(kernel: SearchTestCost, _: *const graph.reader.View, edge: format.EdgeId, hot: *const format.EdgeHot, _: search.Direction) !Cost {
        return kernel.lengthCost(edge, hot.geom.len_m);
    }

    pub fn allowedTurn(kernel: SearchTestCost, _: *const graph.reader.View, turn: search.Transition, _: search.Label, _: search.Direction) !bool {
        return kernel.ignore_turn_restrictions or turn.row & 0x80 == 0;
    }

    pub fn restrictionModes(kernel: SearchTestCost) u16 {
        return if (kernel.ignore_turn_restrictions) 0 else @bitCast(graph.constants.AccessMask{ .auto = true });
    }

    pub fn turnCost(kernel: SearchTestCost, _: *const graph.reader.View, turn: search.Transition, _: search.Label, _: search.Direction) !Cost {
        return kernel.transitionCost(turn.incoming, turn.outgoing, turn.row);
    }
};

const SearchTest = search.Search(SearchTestCost, routing.search.queue.Heap);

/// Array-scan Dijkstra over explicit directed-edge states. The reference
/// precomputes transitions by checking endpoints of every edge pair.
fn referenceSearch(a: std.mem.Allocator, view: *const graph.reader.View, kernel: SearchTestCost, request: search.Request) !?f32 {
    const reverse = request.direction == .reverse;
    const origin = @backingInt(if (reverse) request.destination else request.origin);
    const destination = @backingInt(if (reverse) request.origin else request.destination);
    if (origin == destination) return 0;
    const starts = try a.alloc(u32, view.edges.len);
    defer a.free(starts);
    for (0..view.nodes.len) |i| {
        const range = try view.outEdgeRange(@fromBackingInt(@as(u32, @intCast(i))));
        @memset(starts[range.first..range.end], @intCast(i));
    }
    const weights = try a.alloc(f32, view.edges.len);
    defer a.free(weights);
    const done = try a.alloc(bool, view.edges.len);
    defer a.free(done);
    @memset(done, false);
    const infinity = std.math.inf(f32);
    for (view.edges, starts, weights, 0..) |edge, start, *weight, i| {
        const begins_at = if (reverse) edge.head else start;
        weight.* = if (begins_at == origin) kernel.lengthCost(@fromBackingInt(@as(u32, @intCast(i))), edge.geom.len_m).cost else infinity;
    }
    while (true) {
        var best: ?usize = null;
        var distance = infinity;
        for (weights, done, 0..) |cost, settled, i| {
            if (!settled and cost < distance) {
                best = i;
                distance = cost;
            }
        }
        const index = best orelse return null;
        const current = view.edges[index];
        const node = if (reverse) starts[index] else current.head;
        if (node == destination) return distance;
        done[index] = true;
        for (view.edges, starts, weights, done, 0..) |next, start, *weight, settled, j| {
            if (settled or node != (if (reverse) next.head else start)) continue;
            const from = if (reverse) next else current;
            const to = if (reverse) current else next;
            const row = try view.turnRow(@fromBackingInt(node), from.cls.opp_local);
            if (row[to.cls.local] & 0x80 != 0) continue;
            const incoming: format.EdgeId = @fromBackingInt(@as(u32, @intCast(if (reverse) j else index)));
            const outgoing: format.EdgeId = @fromBackingInt(@as(u32, @intCast(if (reverse) index else j)));
            const candidate: format.EdgeId = @fromBackingInt(@as(u32, @intCast(j)));
            const delay = kernel.transitionCost(incoming, outgoing, row[to.cls.local]);
            const step = kernel.lengthCost(candidate, next.geom.len_m);
            weight.* = @min(weight.*, distance + (step.cost + delay.cost));
        }
    }
}

test "forward and reverse A* match reference Dijkstra on random ASCII maps" {
    const map_memory = routing.infra.arena;
    const template = "A---B---C\n|   |   |\nD---E---F\n|   |   |\nG---H---I";
    const links = [_][]const u8{ "AB", "BC", "AD", "BE", "CF", "DE", "EF", "DG", "EH", "FI", "GH", "HI" };
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
    var prng = std.Random.DefaultPrng.init(0x320f1c6a);
    const random = prng.random();
    for (0..24) |_| {
        var fixture_arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer fixture_arena.deinit();
        const a = fixture_arena.allocator();
        var ways: [links.len]gurka.Way = undefined;
        var count: usize = 0;
        for (links) |link| {
            if (count > 0 and random.uintLessThan(u8, 4) == 0) continue;
            ways[count] = .{ .label = link, .tags = road };
            count += 1;
        }
        const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates(template, 20), ways[0..count], &.{}, &.{});
        var built = try Built.assemble(fixture.osm, 1);
        defer built.deinit();
        const view = &built.bundle.view;
        var engine = try SearchTest.init(testing.allocator, view);
        defer engine.deinit();
        var arena = map_memory.Arena.init(testing.allocator, .{});
        defer arena.deinit();
        for (0..8) |_| {
            const from: format.NodeId = @fromBackingInt(random.uintLessThan(u32, @intCast(view.nodes.len)));
            const to: format.NodeId = @fromBackingInt(random.uintLessThan(u32, @intCast(view.nodes.len)));
            const kernel: SearchTestCost = .{ .seed = random.int(u32), .omit = true };
            for ([_]search.Direction{ .forward, .reverse }) |direction| {
                const request: search.Request = .{ .origin = from, .destination = to, .direction = direction };
                const target = if (direction == .forward) to else from;
                const potential = try search.L2.init(view, target, 1);
                const expected = try referenceSearch(a, view, kernel, request);
                const actual = engine.run(&arena, kernel, request, potential, .{});
                if (expected) |cost| {
                    const result = try actual;
                    try testing.expectEqual(cost, result.best().cost);
                    var label = result.best();
                    while (label.pred != search.no_index) {
                        const predecessor = &result.labels[label.pred];
                        const before = if (direction == .forward) predecessor else label;
                        const after = if (direction == .forward) label else predecessor;
                        const before_edge = try view.edge(before.edgeId());
                        const after_opp = try view.edge(try view.oppEdge(after.edgeId()));
                        try testing.expectEqual(before_edge.head, after_opp.head);
                        label = predecessor;
                    }
                } else {
                    try testing.expectError(error.NoPath, actual);
                }
                arena.reset();
            }
        }
    }
}

const RestrictionPath = struct {
    edges: [4]u32 = undefined,
    len: usize,

    fn blocks(self: RestrictionPath, suffix: [3]u32, next: u32, reverse: bool) bool {
        if (next != self.edges[if (reverse) 0 else self.len - 1]) return false;
        for (suffix[0 .. self.len - 1], 0..) |edge, i| {
            if (edge != self.edges[if (reverse) i + 1 else self.len - i - 2]) return false;
        }
        return true;
    }
};

// Brute-force Dijkstra on the graph expanded by the last three physical
// edges. It compares literal sequences and never reads the compiled automaton.
fn referenceRestricted(a: std.mem.Allocator, view: *const graph.reader.View, patterns: []const RestrictionPath, starts: []const u32, kernel: SearchTestCost, request: search.Request) !?f32 {
    const reverse = request.direction == .reverse;
    const source = @backingInt(if (reverse) request.destination else request.origin);
    const target = @backingInt(if (reverse) request.origin else request.destination);
    if (source == target) return 0;
    const Suffix = [3]u32;
    const Entry = struct { suffix: Suffix, cost: f32, settled: bool = false };
    var queue: std.ArrayList(Entry) = .empty;
    defer queue.deinit(a);
    var index: std.AutoHashMapUnmanaged(Suffix, usize) = .empty;
    defer index.deinit(a);
    for (view.edges, starts, 0..) |edge, start, i| {
        if (source != (if (reverse) edge.head else start)) continue;
        const id: u32 = @intCast(i);
        const weight = kernel.lengthCost(@fromBackingInt(id), edge.geom.len_m).cost;
        const suffix: Suffix = .{ id, search.no_index, search.no_index };
        try index.put(a, suffix, queue.items.len);
        try queue.append(a, .{ .suffix = suffix, .cost = weight });
    }
    while (true) {
        var best: ?usize = null;
        var distance = std.math.inf(f32);
        for (queue.items, 0..) |row, i| {
            if (row.settled or row.cost >= distance) continue;
            best = i;
            distance = row.cost;
        }
        const chosen = best orelse return null;
        queue.items[chosen].settled = true;
        const suffix = queue.items[chosen].suffix;
        const current = suffix[0];
        const node = if (reverse) starts[current] else view.edges[current].head;
        if (node == target) return distance;
        for (view.edges, starts, 0..) |edge, start, i| {
            if (node != (if (reverse) edge.head else start)) continue;
            const next: u32 = @intCast(i);
            for (patterns) |rule| {
                if (rule.blocks(suffix, next, reverse)) break;
            } else {
                const incoming = if (reverse) next else current;
                const outgoing = if (reverse) current else next;
                const row = try view.turnRow(@fromBackingInt(node), view.edges[incoming].cls.opp_local);
                const turn = row[view.edges[outgoing].cls.local];
                const delay = kernel.transitionCost(@fromBackingInt(incoming), @fromBackingInt(outgoing), turn);
                const step = kernel.lengthCost(@fromBackingInt(next), edge.geom.len_m);
                const cost = distance + (step.cost + delay.cost);
                if (!std.math.isFinite(cost)) continue;
                const key: Suffix = .{ next, suffix[0], suffix[1] };
                const entry = try index.getOrPutValue(a, key, queue.items.len);
                if (entry.value_ptr.* == queue.items.len) {
                    try queue.append(a, .{ .suffix = key, .cost = cost });
                } else {
                    const row_cost = &queue.items[entry.value_ptr.*].cost;
                    row_cost.* = @min(row_cost.*, cost);
                }
            }
        }
    }
}

test "complex restriction search matches explicit state expansion on random graphs" {
    const template = "A---B---C\n|   |   |\nD---E---F\n|   |   |\nG---H---I";
    const links = [_][]const u8{ "AB", "BC", "AD", "BE", "CF", "DE", "EF", "DG", "EH", "FI", "GH", "HI" };
    const tags: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
    var prng = std.Random.DefaultPrng.init(0x5685849e);
    const random = prng.random();
    for (0..16) |_| {
        var fixture_arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer fixture_arena.deinit();
        const a = fixture_arena.allocator();
        var ways: std.ArrayList(gurka.Way) = .empty;
        for (links) |link| {
            if (ways.items.len != 0 and random.uintLessThan(u8, 4) == 0) continue;
            try ways.append(a, .{ .label = link, .tags = tags });
        }
        const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates(template, 20), ways.items, &.{}, &.{});
        var built = try Built.assemble(fixture.osm, 1);
        defer built.deinit();
        var view = built.bundle.view;
        const edges = try a.dupe(format.EdgeHot, view.edges);
        const classes = try a.alloc(graph.class_table.EdgeClass, edges.len);
        for (edges, classes, 0..) |*edge, *class, i| {
            class.* = (try view.class(edge.cls.class_id)).*;
            edge.cls.class_id = @intCast(i);
        }
        const starts = try a.alloc(u32, edges.len);
        for (view.first_edge[0..view.nodes.len], view.first_edge[1..], 0..) |first, end, i| {
            @memset(starts[first..end], @intCast(i));
        }
        var builder: build.restriction_automaton.Builder = .{ .a = a, .deadline = .none };
        defer builder.deinit();
        var patterns: [12]RestrictionPath = undefined;
        for (&patterns) |*path| {
            path.len = random.intRangeAtMost(usize, 2, path.edges.len);
            var edge = random.uintLessThan(u32, @intCast(edges.len));
            for (path.edges[0..path.len]) |*step| {
                step.* = edge;
                const outbound = try view.outEdgeRange(@fromBackingInt(edges[edge].head));
                edge = outbound.first + random.uintLessThan(u32, outbound.count());
            }
            try builder.forbid(path.edges[0..path.len], 1);
            classes[path.edges[0]].restrictions.start = 1;
            classes[path.edges[path.len - 1]].restrictions.end = 1;
        }
        view.edges = edges;
        view.classes = classes;
        const program = try builder.finish(edges.len);
        defer program.deinit(a);
        view.restriction_automaton = program.states;
        var engine = try SearchTest.init(testing.allocator, &view);
        defer engine.deinit();
        var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
        defer arena.deinit();
        for (0..12) |_| {
            const origin: format.NodeId = @fromBackingInt(random.uintLessThan(u32, @intCast(view.nodes.len)));
            const destination: format.NodeId = @fromBackingInt(random.uintLessThan(u32, @intCast(view.nodes.len)));
            const kernel: SearchTestCost = .{ .seed = random.int(u32), .omit = true };
            for ([_]search.Direction{ .forward, .reverse }) |direction| {
                const request: search.Request = .{ .origin = origin, .destination = destination, .direction = direction };
                const cost = try referenceRestricted(testing.allocator, &view, &patterns, starts, kernel, request);
                const actual = engine.run(&arena, kernel, request, search.Zero{}, .{});
                if (cost) |expected| {
                    try testing.expectEqual(expected, (try actual).best().cost);
                } else {
                    try testing.expectError(error.NoPath, actual);
                }
                arena.reset();
            }
        }
    }
}

test "edge search reuses worker request memory and observes cancellation" {
    const mem = routing.infra.arena;
    var fixture_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer fixture_arena.deinit();
    const a = fixture_arena.allocator();
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("A---B---C", 20), &.{
        .{ .label = "AB", .tags = road },
        .{ .label = "BC", .tags = road },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    const origin = try at(view, fixture.findNode("A").?.location.toFixed());
    const destination = try at(view, fixture.findNode("C").?.location.toFixed());
    var counting = mem.CountingAllocator.init(testing.allocator);
    var engine = try SearchTest.init(counting.allocator(), view);
    defer engine.deinit();
    var arena = mem.Arena.init(counting.allocator(), .{});
    defer arena.deinit();
    const request: search.Request = .{ .origin = origin, .destination = destination };
    const potential = try search.L2.init(view, destination, 1);
    const result = try engine.run(&arena, .{ .seed = 42 }, request, potential, .{});
    const cost = result.best().cost;
    arena.reset();
    counting.resetCounts();
    for (0..8) |_| {
        const label = (try engine.run(&arena, .{ .seed = 42 }, request, potential, .{})).best();
        try testing.expectEqual(cost, label.cost);
        arena.reset();
    }
    try testing.expectEqual(0, counting.calls());
    const cancel: std.atomic.Value(bool) = .init(true);
    try testing.expectError(error.Cancelled, engine.run(&arena, .{ .seed = 42 }, request, potential, .{ .cancel = &cancel }));
    try testing.expectError(error.Cancelled, engine.run(&arena, .{ .seed = 42 }, request, potential, .{ .deadline = .{ .at_ns = 0 } }));
}

fn snapEdge(edge: format.EdgeId, fraction: f32, distance: f64) routing.snap.candidates.PathEdge {
    return .{
        .id = edge,
        .percent_along = fraction,
        .projected = .init(0, 0),
        .distance = distance,
        .heading = 0,
        .node = if (fraction == 0) .begin else if (fraction == 1) .end else .none,
    };
}

fn snapLocation(edges: []const routing.snap.candidates.PathEdge, filtered: []const routing.snap.candidates.PathEdge) routing.snap.candidates.PathLocation {
    return .{ .edges = edges, .filtered_edges = filtered, .rank_candidates = true };
}

test "partial routes retain the travel fractions for direct and out-and-back paths" {
    const endpoints = routing.search.endpoints;
    var fixture_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer fixture_arena.deinit();
    const a = fixture_arena.allocator();
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("A---B", 20), &.{
        .{ .label = "AB", .tags = road },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    const ab = try directedBetween(view, &fixture, "A", "B");
    const ba = try view.oppEdge(ab);
    var searcher = try SearchTest.init(testing.allocator, view);
    defer searcher.deinit();
    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    const kernel: SearchTestCost = .{ .seed = 47 };
    const start = snapLocation(&.{snapEdge(ab, 0.25, 0)}, &.{});
    const stop = snapLocation(&.{snapEdge(ab, 0.75, 0)}, &.{});
    const len: f32 = @floatFromInt((try view.edge(ab)).geom.len_m);
    for ([_]search.Direction{ .forward, .reverse }) |direction| {
        const options: endpoints.Options = .{ .costing = .pedestrian, .direction = direction };
        const direct = try endpoints.route(&searcher, &arena, kernel, start, stop, options, search.Zero{}, .{});
        try testing.expectEqualSlices(endpoints.Segment, &.{.{ .edge = ab, .begin = 0.25, .end = 0.75 }}, direct.segments);
        try testing.expectEqual(len * 0.5, direct.secs);
        arena.reset();

        const alternatives = snapLocation(&.{ snapEdge(ab, 0.75, 6), snapEdge(ab, 0.5, 0) }, &.{});
        const ranked = try endpoints.route(&searcher, &arena, kernel, start, alternatives, options, search.Zero{}, .{});
        try testing.expectEqualSlices(endpoints.Segment, &.{.{ .edge = ab, .begin = 0.25, .end = 0.5 }}, ranked.segments);
        arena.reset();

        const back = try endpoints.route(&searcher, &arena, kernel, stop, start, options, search.Zero{}, .{});
        try testing.expectEqualSlices(endpoints.Segment, &.{
            .{ .edge = ab, .begin = 0.75, .end = 1 },
            .{ .edge = ba, .begin = 0, .end = 1 },
            .{ .edge = ab, .begin = 0, .end = 0.25 },
        }, back.segments);
        arena.reset();

        const begin_node = snapLocation(&.{ snapEdge(ba, 1, 0), snapEdge(ab, 0, 0) }, &.{});
        const end_node = snapLocation(&.{ snapEdge(ba, 0, 0), snapEdge(ab, 1, 0) }, &.{});
        const whole = try endpoints.route(&searcher, &arena, kernel, begin_node, end_node, options, search.Zero{}, .{});
        try testing.expectEqualSlices(endpoints.Segment, &.{.{ .edge = ab, .begin = 0, .end = 1 }}, whole.segments);
        arena.reset();
        const still = try endpoints.route(&searcher, &arena, kernel, end_node, end_node, options, search.Zero{}, .{});
        try testing.expectEqual(1, still.segments.len);
        try testing.expectEqual(still.segments[0].begin, still.segments[0].end);
        try testing.expectEqual(0, still.distance);
        arena.reset();
    }
}

test "ranked endpoint candidates choose between connected alternatives and filtered retries" {
    const endpoints = routing.search.endpoints;
    var fixture_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer fixture_arena.deinit();
    const a = fixture_arena.allocator();
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("A---B   C---D---E", 20), &.{
        .{ .label = "AB", .tags = road },
        .{ .label = "CD", .tags = road },
        .{ .label = "DE", .tags = road },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    const ab = try directedBetween(view, &fixture, "A", "B");
    const cd = try directedBetween(view, &fixture, "C", "D");
    const de = try directedBetween(view, &fixture, "D", "E");
    var searcher = try SearchTest.init(testing.allocator, view);
    defer searcher.deinit();
    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    const kernel: SearchTestCost = .{ .seed = 47 };
    const end = snapLocation(&.{snapEdge(de, 0.75, 0)}, &.{});
    const starts = [_]routing.snap.candidates.PathEdge{ snapEdge(ab, 0, 0), snapEdge(cd, 0.5, 0), snapEdge(de, 0.5, 100) };
    const path = try endpoints.route(&searcher, &arena, kernel, snapLocation(&starts, &.{}), end, .{ .costing = .pedestrian }, search.Zero{}, .{});
    try testing.expectEqualSlices(endpoints.Segment, &.{
        .{ .edge = cd, .begin = 0.5, .end = 1 },
        .{ .edge = de, .begin = 0, .end = 0.75 },
    }, path.segments);
    try testing.expect(!path.retried);
    arena.reset();

    const filtered = snapLocation(starts[0..1], starts[2..3]);
    const relaxed = try endpoints.route(&searcher, &arena, kernel, filtered, end, .{ .costing = .pedestrian }, search.Zero{}, .{});
    try testing.expectEqualSlices(endpoints.Segment, &.{.{ .edge = de, .begin = 0.5, .end = 0.75 }}, relaxed.segments);
    try testing.expect(relaxed.retried);
    const full = kernel.lengthCost(de, (try view.edge(de)).geom.len_m);
    try testing.expectApproxEqAbs(full.cost * 0.25 + 7200, relaxed.cost, 1e-3);
    arena.reset();
    try testing.expectError(error.NoPath, endpoints.route(&searcher, &arena, kernel, filtered, end, .{ .costing = .bicycle }, search.Zero{}, .{}));
    arena.reset();
    const promoted = try endpoints.route(&searcher, &arena, kernel, snapLocation(&.{}, starts[2..3]), end, .{ .costing = .bicycle }, search.Zero{}, .{});
    try testing.expectEqualDeep([2]bool{ true, false }, promoted.ignored_filter);
    try testing.expectApproxEqAbs(full.cost * 0.25, promoted.cost, 1e-5);
}

// Ported from the route clock and waiting cases in test/gurka/test_time_tracking.cc.
test "timed routes price each leg at its clock, apply break waiting and report local zones" {
    const multi = routing.search.multi;
    const api = routing.api.request;
    const FixedCost = struct {
        expected_times: [2]i64,
        seen: *[2]bool,

        pub fn edgeCost(_: @This(), _: *const graph.reader.View, _: format.EdgeId, _: *const format.EdgeHot, _: search.Direction) !Cost {
            return .{ .cost = 240, .secs = 240 };
        }

        pub fn edgeCostAt(self: @This(), view: *const graph.reader.View, id: format.EdgeId, edge: *const format.EdgeHot, direction: search.Direction, time: graph.time_info.TimeInfo) !search.Traversal {
            for (self.expected_times, self.seen) |instant, *seen| seen.* = seen.* or instant == time.unix_time;
            return .{ .cost = try self.edgeCost(view, id, edge, direction) };
        }

        pub fn turnCost(_: @This(), _: *const graph.reader.View, _: search.Transition, _: search.Label, _: search.Direction) !Cost {
            return .{};
        }
    };
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("A---B---C", 20), &.{
        .{ .label = "AB", .tags = road },
        .{ .label = "BC", .tags = road },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    const ab = try directedBetween(view, &fixture, "A", "B");
    const correlations = [_]routing.snap.candidates.PathLocation{
        snapLocation(&.{snapEdge(ab, 0, 0)}, &.{}),
        snapLocation(&.{snapEdge(ab, 0.5, 0)}, &.{}),
        snapLocation(&.{snapEdge(ab, 1, 0)}, &.{}),
    };
    const origin = "2026-11-02T12:00";
    const departure = (try restrictionTiming(origin, false)).start.unix_time;
    var locations = [_]api.Location{
        .{ .lat = 0, .lng = 0, .date_time = origin, .waiting_secs = 90 },
        .{ .lat = 0, .lng = 0, .waiting_secs = 60 },
        .{ .lat = 0, .lng = 0, .date_time = "2026-11-02T12:05", .waiting_secs = 120 },
    };
    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    var engine = try search.Search(FixedCost, routing.search.queue.Heap).init(testing.allocator, view);
    defer engine.deinit();
    for ([_]api.DateTimeType{ .depart_at, .arrive_by, .current, .invariant }) |mode| {
        var seen = [2]bool{ false, false };
        const expected: [2]i64 = switch (mode) {
            .arrive_by => .{ departure + 300, departure + 120 },
            .invariant => .{ departure, departure },
            else => .{ departure, departure + 180 },
        };
        locations[0].date_time = if (mode == .current) "current" else origin;
        const route = try multi.route(&engine, &arena, FixedCost{ .expected_times = expected, .seen = &seen }, &locations, &correlations, .{
            .search = .{ .costing = .auto },
            .date_time_type = mode,
            .now = departure + 12,
        }, .{});
        try testing.expectEqual([2]bool{ true, true }, seen);
        try testing.expectEqual(@as(f32, 240), route.total.secs);
        try testing.expectEqualStrings(origin, route.waypoints[0].date_time.?);
        try testing.expectEqualStrings(if (mode == .invariant) origin else "2026-11-02T12:03", route.waypoints[1].date_time.?);
        try testing.expectEqualStrings(if (mode == .invariant) origin else "2026-11-02T12:05", route.waypoints[2].date_time.?);
        try testing.expectEqualStrings("+00:00", route.waypoints[1].time_zone_offset);
        try testing.expectEqual([3]f32{ 0, 60, 0 }, .{ route.waypoints[0].waiting_secs, route.waypoints[1].waiting_secs, route.waypoints[2].waiting_secs });
        try testing.expectEqual(@as(usize, 2), route.legs.len);
        for (route.legs) |leg| {
            try testing.expectEqual(@as(usize, 1), leg.segments.len);
            try testing.expectEqual(ab, leg.segments[0].edge);
        }
        seen = .{ false, false };
        const leg_clocks: [2]i64 = if (mode == .arrive_by) expected else .{ departure, if (mode == .invariant) departure else departure + 180 };
        const trip = try routing.search.legs.build(arena.allocator(), view, FixedCost{ .expected_times = leg_clocks, .seen = &seen }, route, &correlations, .{});
        try testing.expectEqual([2]bool{ true, true }, seen);
        try testing.expectEqual(@as(f64, route.total.secs), trip.summary.time);
        arena.reset();
    }

    locations[0].date_time = origin;
    locations[1].type = .through;
    var seen = [2]bool{ false, false };
    const through = try multi.route(&engine, &arena, FixedCost{ .expected_times = .{ departure, departure + 120 }, .seen = &seen }, &locations, &correlations, .{
        .search = .{ .costing = .auto },
        .date_time_type = .depart_at,
        .now = departure,
    }, .{});
    try testing.expectEqual([2]bool{ true, true }, seen);
    try testing.expectEqual(1, through.legs.len);
    try testing.expectEqual(0, through.waypoints[1].waiting_secs);
    try testing.expectEqualStrings("2026-11-02T12:02", through.waypoints[1].date_time.?);
    try testing.expectEqualStrings("2026-11-02T12:04", through.waypoints[2].date_time.?);
    arena.reset();

    const bytes = try io.readFileAlloc(a, "src/graph/timezones/iana-2026f.ztz", 4 << 20);
    const aligned = try a.alignedAlloc(u8, .@"8", bytes.len);
    @memcpy(aligned, bytes);
    const rules = try graph.timezone.Rules.parse(aligned);
    const ny = try rules.id("America/New_York");
    const la = try rules.id("America/Los_Angeles");
    const bc = try directedBetween(view, &fixture, "B", "C");
    var zoned = view.*;
    const zones = try a.alloc(graph.timezone.Id, view.nodes.len);
    @memset(zones, ny);
    zones[(try view.edge(bc)).head] = la;
    zoned.node_timezones = zones;
    zoned.tz_rules = rules;
    var zoned_engine = try search.Search(FixedCost, routing.search.queue.Heap).init(testing.allocator, &zoned);
    defer zoned_engine.deinit();
    const cross_zone = [_]routing.snap.candidates.PathLocation{
        snapLocation(&.{snapEdge(ab, 0.25, 0)}, &.{}),
        snapLocation(&.{snapEdge(bc, 0.75, 0)}, &.{}),
    };
    const local_start = "2016-03-13T01:57";
    const local_end = "2016-03-12T23:03";
    const start = try graph.time_info.TimeInfo.fromLocal(&rules, local_start, ny, graph.timezone.utc, 0, .none);
    const stops: [2]api.Location = .{
        .{ .lat = 0, .lng = 0, .date_time = local_start },
        .{ .lat = 0, .lng = 0, .date_time = local_end },
    };
    for ([_]api.DateTimeType{ .depart_at, .arrive_by }) |mode| {
        seen = .{ false, false };
        const anchor_time = if (mode == .depart_at) start.unix_time else start.unix_time + 360;
        const route = try multi.route(&zoned_engine, &arena, FixedCost{ .expected_times = .{ anchor_time, start.unix_time + 180 }, .seen = &seen }, &stops, &cross_zone, .{
            .search = .{ .costing = .auto },
            .date_time_type = mode,
            .now = start.unix_time,
        }, .{});
        try testing.expectEqual([2]bool{ true, true }, seen);
        try testing.expectEqual(@as(f32, 360), route.total.secs);
        try testing.expectEqualStrings(local_start, route.waypoints[0].date_time.?);
        try testing.expectEqualStrings("-05:00", route.waypoints[0].time_zone_offset);
        try testing.expectEqualStrings("America/New_York", route.waypoints[0].time_zone_name);
        try testing.expectEqualStrings(local_end, route.waypoints[1].date_time.?);
        try testing.expectEqualStrings("-08:00", route.waypoints[1].time_zone_offset);
        try testing.expectEqualStrings("America/Los_Angeles", route.waypoints[1].time_zone_name);
        arena.reset();
    }
}

test "a leg that was searched from its arrival takes as long as its departure says" {
    const multi = routing.search.multi;
    const RushHour = struct {
        begins: i64,

        pub fn edgeCost(_: @This(), _: *const graph.reader.View, _: format.EdgeId, _: *const format.EdgeHot, _: search.Direction) !Cost {
            return .{ .cost = 100, .secs = 100 };
        }

        pub fn edgeCostAt(self: @This(), _: *const graph.reader.View, _: format.EdgeId, _: *const format.EdgeHot, _: search.Direction, time: graph.time_info.TimeInfo) !search.Traversal {
            const secs: f32 = if (time.unix_time < self.begins) 100 else 200;
            return .{ .cost = .{ .cost = secs, .secs = secs } };
        }

        pub fn turnCost(_: @This(), _: *const graph.reader.View, _: search.Transition, _: search.Label, _: search.Direction) !Cost {
            return .{ .cost = 12, .secs = 10 };
        }
    };
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("A---B---C", 20), &.{
        .{ .label = "AB", .tags = road },
        .{ .label = "BC", .tags = road },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    const ab = try directedBetween(view, &fixture, "A", "B");
    const bc = try directedBetween(view, &fixture, "B", "C");
    const correlations = [_]routing.snap.candidates.PathLocation{
        snapLocation(&.{snapEdge(ab, 0, 0)}, &.{}),
        snapLocation(&.{snapEdge(bc, 1, 0)}, &.{}),
    };
    const arrival = "2026-11-02T12:00";
    const arrives = (try restrictionTiming(arrival, false)).start.unix_time;
    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    var engine = try search.Search(RushHour, routing.search.queue.Heap).init(testing.allocator, view);
    defer engine.deinit();
    // It begins on the way through BC, which is left at the arrival.
    const kernel: RushHour = .{ .begins = arrives - 50 };
    const route = try multi.route(&engine, &arena, kernel, &.{ .{ .lat = 0, .lng = 0 }, .{ .lat = 0, .lng = 0, .date_time = arrival } }, &correlations, .{
        .search = .{ .costing = .auto },
        .date_time_type = .arrive_by,
        .now = arrives,
    }, .{});
    try testing.expectEqual(@as(f32, 310), route.total.secs);
    try testing.expectEqual(arrives - 310, route.waypoints[0].clock.unix_time);
    const trip = try routing.search.legs.build(arena.allocator(), view, kernel, route, &correlations, .{});
    try testing.expectEqual(@as(f64, 310), trip.summary.time);
    try testing.expectEqual(@as(f64, 312), trip.summary.cost);
    const edges = trip.legs[0].edges;
    try testing.expectEqual(2, edges.len);
    try testing.expectEqual(Cost{ .cost = 100, .secs = 100 }, edges[0].elapsed);
    try testing.expectEqual(Cost{}, edges[0].transition);
    try testing.expectEqual(Cost{ .cost = 312, .secs = 310 }, edges[1].elapsed);
    try testing.expectEqual(Cost{ .cost = 12, .secs = 10 }, edges[1].transition);
}

test "multi-location route types split legs and preserve through direction" {
    const multi = routing.search.multi;
    var fixture_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer fixture_arena.deinit();
    const a = fixture_arena.allocator();
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("A---B", 20), &.{
        .{ .label = "AB", .tags = &.{.{ .key = "highway", .value = "residential" }} },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    const ab = try directedBetween(view, &fixture, "A", "B");
    const ba = try view.oppEdge(ab);
    const len: f64 = @floatFromInt((try view.edge(ab)).geom.len_m);
    var engine = try SearchTest.init(testing.allocator, view);
    defer engine.deinit();
    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();

    const correlations = [_]routing.snap.candidates.PathLocation{
        snapLocation(&.{ snapEdge(ab, 0.1, 0), snapEdge(ba, 0.9, 0) }, &.{}),
        snapLocation(&.{ snapEdge(ab, 0.5, 0), snapEdge(ba, 0.5, 0) }, &.{}),
        snapLocation(&.{ snapEdge(ab, 0.2, 0), snapEdge(ba, 0.8, 0) }, &.{}),
    };
    var locations = [_]routing.api.request.Location{
        .{ .lat = 0, .lng = 0 },
        .{ .lat = 0, .lng = 0, .waiting_secs = 25, .date_time = "2026-10-02T12:00" },
        .{ .lat = 0, .lng = 0 },
    };
    const cases = [_]struct { kind: routing.api.request.LocationType, legs: usize, distance: f64 }{
        .{ .kind = .@"break", .legs = 2, .distance = 0.7 },
        .{ .kind = .via, .legs = 1, .distance = 0.7 },
        .{ .kind = .through, .legs = 1, .distance = 1.7 },
        .{ .kind = .break_through, .legs = 2, .distance = 1.7 },
    };
    const kernel: SearchTestCost = .{ .seed = 47 };
    for ([_]search.Direction{ .forward, .reverse }) |direction| {
        for (cases) |item| {
            locations[1].type = item.kind;
            const route = try multi.route(&engine, &arena, kernel, &locations, &correlations, .{
                .search = .{ .costing = .pedestrian, .direction = direction },
            }, .{});
            try testing.expectEqual(item.legs, route.legs.len);
            try testing.expectEqual(0, route.legs[0].origin);
            try testing.expectEqual(2, route.legs[route.legs.len - 1].destination);
            var distance: f64 = 0;
            for (route.legs) |leg| distance += @as(f64, leg.length_km) * 1000;
            try testing.expectApproxEqAbs(item.distance * len, distance, 1e-4);
            try testing.expectEqual(@as(f32, 25), route.waypoints[1].waiting_secs);
            try testing.expectEqualStrings("2026-10-02T12:00", route.waypoints[1].date_time.?);
            try testing.expect(route.waypoints[1].elapsed_secs > 0);
            try testing.expect(route.waypoints[1].elapsed_secs < route.waypoints[2].elapsed_secs);
            try testing.expectEqual(route.total.secs, route.waypoints[2].elapsed_secs);
            arena.reset();
        }

        const at_end = [_]routing.snap.candidates.PathLocation{
            correlations[0],
            snapLocation(&.{ snapEdge(ab, 1, 0), snapEdge(ba, 0, 0) }, &.{}),
            correlations[2],
        };
        const options: multi.Options = .{ .search = .{ .costing = .pedestrian, .direction = direction } };
        // The street ends there, so both turn back.
        for ([_]routing.api.request.LocationType{ .through, .via }) |kind| {
            locations[1].type = kind;
            const turned = try multi.route(&engine, &arena, kernel, &locations, &at_end, options, .{});
            try testing.expectEqual(1, turned.legs.len);
            try testing.expectEqual(2, turned.legs[0].segments.len);
            try testing.expectEqual(ab, turned.legs[0].segments[0].edge);
            try testing.expectEqual(ba, turned.legs[0].segments[1].edge);
            arena.reset();
        }
    }
}

test "route leg recost preserves the intersection turn at a stitched node" {
    const multi = routing.search.multi;
    const legs = routing.search.legs;
    const point = routing.geo.PointLL;
    var fixture_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer fixture_arena.deinit();
    const a = fixture_arena.allocator();
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("A   B\n  X |\n    C", 20), &.{
        .{ .label = "AXB", .tags = &.{ .{ .key = "highway", .value = "motorway" }, .{ .key = "toll", .value = "yes" } } },
        .{ .label = "BC", .tags = &.{.{ .key = "route", .value = "ferry" }} },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    const ab = try directedBetween(view, &fixture, "A", "B");
    const bc = try directedBetween(view, &fixture, "B", "C");
    const first = fixture.findNode("A").?.location.toFixed().toTilePoint();
    const bend = fixture.findNode("X").?.location.toFixed().toTilePoint();
    const joint = fixture.findNode("B").?.location.toFixed().toTilePoint();
    const last = fixture.findNode("C").?.location.toFixed().toTilePoint();
    var origin = snapEdge(ab, 0.25, 0);
    origin.projected = first.pointAlongSegment(bend, 0.5);
    var destination = snapEdge(bc, 0.75, 0);
    destination.projected = joint.pointAlongSegment(last, 0.75);
    const correlations = [_]routing.snap.candidates.PathLocation{
        snapLocation(&.{origin}, &.{}),
        snapLocation(&.{ snapEdge(ab, 1, 0), snapEdge(bc, 0, 0) }, &.{}),
        snapLocation(&.{destination}, &.{}),
    };
    const locations = [_]routing.api.request.Location{
        .{ .lng = origin.projected.lng, .lat = origin.projected.lat },
        .{ .lng = joint.lng, .lat = joint.lat, .type = .through },
        .{ .lng = destination.projected.lng, .lat = destination.projected.lat },
    };

    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    var engine = try SearchTest.init(testing.allocator, view);
    defer engine.deinit();
    const kernel: SearchTestCost = .{ .seed = 47 };
    const ab_hot = try view.edge(ab);
    const bc_hot = try view.edge(bc);
    const row = try view.turnRow(@fromBackingInt(ab_hot.head), ab_hot.cls.opp_local);
    const delay = kernel.transitionCost(ab, bc, row[bc_hot.cls.local]);
    const first_cost = kernel.lengthCost(ab, ab_hot.geom.len_m);
    const last_cost = kernel.lengthCost(bc, bc_hot.geom.len_m);
    try testing.expect(delay.cost > 0);
    for ([_]search.Direction{ .forward, .reverse }) |direction| {
        const found = try multi.route(&engine, &arena, kernel, &locations, &correlations, .{
            .search = .{ .costing = .pedestrian, .direction = direction },
        }, .{});
        const trip = try legs.build(arena.allocator(), view, kernel, found, &correlations, .{});
        try testing.expectEqual(@as(usize, 1), trip.legs.len);
        const leg = trip.legs[0];
        const expected: []const point = &.{ origin.projected, bend, joint, destination.projected };
        try testing.expectEqualSlices(point, expected, leg.shape);
        const encoded = try routing.geo.polyline.encodeAlloc(arena.allocator(), .polyline, 6, expected);
        try testing.expectEqualStrings(encoded, leg.encoded_shape);
        try testing.expectEqual(routing.geo.AABB.of(expected), trip.summary.bounds);
        try testing.expect(trip.summary.has_toll and trip.summary.has_highway and trip.summary.has_ferry);
        try testing.expectEqual(@as(usize, 2), leg.edges.len);
        try testing.expectEqual(leg.edges[0].shape_end, leg.edges[1].shape_begin);
        try testing.expectEqual(delay, leg.edges[1].transition);
        try testing.expectEqual(first_cost.secs * 0.75, leg.edges[0].elapsed.secs);
        try testing.expectApproxEqAbs(@as(f64, (first_cost.secs + last_cost.secs) * 0.75), trip.summary.length_m, 1e-4);
        try testing.expectEqual(@as(f64, first_cost.secs * 0.75 + (last_cost.secs * 0.75 + delay.secs)), trip.summary.time);
        try testing.expectEqual(@as(f64, first_cost.cost * 0.75 + (last_cost.cost * 0.75 + delay.cost)), trip.summary.cost);
        try testing.expectError(error.Cancelled, legs.build(arena.allocator(), view, kernel, found, &correlations, .{ .deadline = .{ .at_ns = 0 } }));
        arena.reset();
    }

    const ba = try view.oppEdge(ab);
    var from_node = snapEdge(ba, 0, 0);
    from_node.projected = joint;
    var to_node = snapEdge(ba, 1, 0);
    to_node.projected = first;
    const opposing = [_]routing.snap.candidates.PathLocation{
        snapLocation(&.{from_node}, &.{}),
        snapLocation(&.{to_node}, &.{}),
    };
    const from_b: routing.api.request.Location = .{ .lng = joint.lng, .lat = joint.lat };
    const to_a: routing.api.request.Location = .{ .lng = first.lng, .lat = first.lat };
    const reversed = try multi.route(&engine, &arena, kernel, &.{ from_b, to_a }, &opposing, .{
        .search = .{ .costing = .pedestrian },
    }, .{});
    const trip = try legs.build(arena.allocator(), view, kernel, reversed, &opposing, .{});
    try testing.expectEqualSlices(point, &.{ joint, bend, first }, trip.legs[0].shape);
}

test "multi-location continuation retries the route with reachable waypoint candidates" {
    const multi = routing.search.multi;
    var fixture_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer fixture_arena.deinit();
    const a = fixture_arena.allocator();
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("A---B   C---D---E", 20), &.{
        .{ .label = "AB", .tags = road },
        .{ .label = "CD", .tags = road },
        .{ .label = "DE", .tags = road },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    const ab = try directedBetween(view, &fixture, "A", "B");
    const cd = try directedBetween(view, &fixture, "C", "D");
    const de = try directedBetween(view, &fixture, "D", "E");
    var engine = try SearchTest.init(testing.allocator, view);
    defer engine.deinit();
    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();

    var high = snapEdge(cd, 0.5, 20);
    high.reach = .{ .inbound = 50, .outbound = 50 };
    const correlations = [_]routing.snap.candidates.PathLocation{
        snapLocation(&.{ snapEdge(ab, 0.25, 0), snapEdge(cd, 0.25, 10) }, &.{}),
        snapLocation(&.{ snapEdge(ab, 0.5, 0), high }, &.{}),
        snapLocation(&.{snapEdge(de, 0.75, 0)}, &.{}),
    };
    const locations = [_]routing.api.request.Location{
        .{ .lat = 0, .lng = 0 },
        .{ .lat = 0, .lng = 0, .type = .through },
        .{ .lat = 0, .lng = 0 },
    };
    const route = try multi.route(&engine, &arena, SearchTestCost{ .seed = 47 }, &locations, &correlations, .{
        .search = .{ .costing = .pedestrian },
    }, .{});
    try testing.expect(route.retried);
    try testing.expectEqual(1, route.legs.len);
    try testing.expectEqual(cd, route.legs[0].segments[0].edge);
    try testing.expectEqual(de, route.legs[0].segments[route.legs[0].segments.len - 1].edge);
}

test "several graphs behind one server" {
    const Current = routing.api.dataset.Current;
    const Region = routing.api.regions.Region;
    const Service = routing.api.service.Service;
    const Point = routing.geo.PointLL;
    const http = routing.server.http;
    const street = [_]gurka.Tag{.{ .key = "highway", .value = "residential" }};
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const line = [_]gurka.Way{ .{ .label = "AB", .tags = &street }, .{ .label = "BC", .tags = &street } };
    // The street in the east lies inside the ring, without a connection.
    const ring = try gurka.Map.init(a, try gurka.mapToCoordinatesAt(
        \\A-------B
        \\|       |
        \\|       |
        \\|       |
        \\C-------D
    , 200, Point.init(9.995, 51.005)), &.{
        .{ .label = "AB", .tags = &street },
        .{ .label = "AC", .tags = &street },
        .{ .label = "BD", .tags = &street },
        .{ .label = "CD", .tags = &street },
    }, &.{}, &.{});
    const east = try gurka.Map.init(a, try gurka.mapToCoordinatesAt("A---B---C", 20, Point.init(10, 51)), &line, &.{}, &.{});
    const west = try gurka.Map.init(a, try gurka.mapToCoordinatesAt("A---B---C", 20, Point.init(-105, 40)), &line, &.{}, &.{});
    const longer = try gurka.Map.init(a, try gurka.mapToCoordinatesAt("A---B---C---D", 20, Point.init(10, 51)), &(line ++ .{gurka.Way{ .label = "CD", .tags = &street }}), &.{}, &.{});

    var built: [4]Built = undefined;
    var ready: usize = 0;
    defer for (built[0..ready]) |*one| one.deinit();
    var paths: [built.len][]const u8 = undefined;
    for ([_]gurka.Map{ ring, east, west, longer }, &built, &paths) |map, *one, *path| {
        one.* = try Built.assemble(map.osm, 1);
        ready += 1;
        path.* = try std.fmt.allocPrint(a, "{s}/bundle", .{one.name});
    }
    var stopping: std.atomic.Value(bool) = .init(false);
    const names = [_][]const u8{ "ring", "east", "west" };
    var currents: [names.len]Current = undefined;
    var opened: usize = 0;
    defer for (currents[0..opened]) |*current| current.deinit();
    var graphs: [names.len]Region = undefined;
    for (names, paths[0..names.len], &currents, &graphs) |name, path, *current, *region| {
        current.* = try Current.init(testing.allocator, .{ .path = path, .response_bytes = 1 << 20 }, 3, &stopping, null);
        opened += 1;
        current.active.raw.responses.?.least_ns = 0;
        region.* = .{ .name = name, .datasets = current };
    }

    // One server with all of them, and one for each.
    var services: [1 + names.len]Service = @splat(.{ .allow_status_verbose = true });
    services[0].graphs = &graphs;
    for (services[1..], 0..) |*svc, i| svc.graphs = graphs[i..][0..1];
    var endpoints: [services.len]Endpoint = undefined;
    for (&services, &endpoints) |*svc, *endpoint| {
        svc.register(.status, routing.api.status_action.handle);
        svc.register(.route, routing.api.street_route.handle);
        svc.register(.locate, routing.api.locate_action.handle);
        svc.register(.sources_to_targets, routing.api.matrix_action.handle);
        svc.register(.isochrone, routing.api.isochrone_action.handle);
        svc.register(.trace_route, routing.api.trace_route_action.handle);
        svc.register(.transit_available, routing.api.transit_available_action.handle);
        svc.register(.tile, routing.api.tile_action.handle);
        endpoint.* = .init(svc);
    }
    defer for (&endpoints) |*endpoint| endpoint.deinit();
    const all = &endpoints[0];

    // A request inside one region has the answer of its graph alone.
    const Place = struct {
        fn of(map: gurka.Map, label: []const u8) Point {
            const node = map.findNode(label).?.location;
            return .init(node.lng, node.lat);
        }
    };
    for ([_]struct { map: gurka.Map, ends: [2][]const u8 }{
        .{ .map = ring, .ends = .{ "A", "D" } },
        .{ .map = east, .ends = .{ "A", "C" } },
        .{ .map = west, .ends = .{ "C", "A" } },
    }, endpoints[1..], &currents) |case, *alone, *current| {
        const ends = [2]Point{ Place.of(case.map, case.ends[0]), Place.of(case.map, case.ends[1]) };
        const both = try placesJson(a, &ends);
        const one = try placesJson(a, ends[0..1]);
        const other = try placesJson(a, ends[1..]);
        for ([_][2][]const u8{
            .{ "/route", try std.fmt.allocPrint(a, "{{\"locations\":{s},\"costing\":\"auto\"}}", .{both}) },
            .{ "/locate", try std.fmt.allocPrint(a, "{{\"locations\":{s},\"costing\":\"auto\"}}", .{both}) },
            .{ "/sources_to_targets", try std.fmt.allocPrint(a, "{{\"sources\":{s},\"targets\":{s},\"costing\":\"bicycle\"}}", .{ one, other }) },
            .{ "/isochrone", try std.fmt.allocPrint(a, "{{\"locations\":{s},\"costing\":\"pedestrian\",\"contours\":[{{\"time\":1}}]}}", .{one}) },
            .{ "/trace_route", try std.fmt.allocPrint(a, "{{\"shape\":{s},\"costing\":\"auto\",\"shape_match\":\"map_snap\"}}", .{both}) },
        }) |call| {
            const expected = try a.dupe(u8, (try alone.send(call[0], &.{}, call[1], 200)).body.items);
            const answer = try all.send(call[0], &.{}, call[1], 200);
            try testing.expectEqualStrings(expected, answer.body.items);
        }
        // The second server got all of them but /locate from the first one's cache.
        try testing.expectEqual(4, current.active.raw.responses.?.counters.hits.load(.monotonic));
    }

    // A place a kilometre outside of all graphs still has a street in reach.
    for ([_]gurka.Map{ ring, east, west }, endpoints[1..], [_]f64{ 0.015, -0.0001, -0.01 }) |map, *alone, aside| {
        const node = Place.of(map, "A");
        const places = try placesJson(a, &.{ .init(node.lng, node.lat + aside), Place.of(map, "B") });
        const body = try std.fmt.allocPrint(a, "{{\"locations\":{s},\"costing\":\"auto\"}}", .{places});
        const expected = try a.dupe(u8, (try alone.send("/route", &.{}, body, 200)).body.items);
        try testing.expectEqualStrings(expected, (try all.send("/route", &.{}, body, 200)).body.items);
    }

    // Places of two graphs, and one far from all of them.
    const far: Point = .init(100, -20);
    for ([_]struct { places: [2]Point, code: f64 }{
        .{ .places = .{ Place.of(west, "A"), Place.of(east, "A") }, .code = 170 },
        .{ .places = .{ Place.of(east, "A"), Place.of(ring, "D") }, .code = 170 },
        .{ .places = .{ Place.of(east, "A"), far }, .code = 171 },
    }) |case| {
        const places = try placesJson(a, &case.places);
        for ([_][]const u8{
            try std.fmt.allocPrint(a, "{{\"locations\":{s},\"costing\":\"auto\"}}", .{places}),
            try std.fmt.allocPrint(a, "{{\"sources\":{s},\"targets\":{s},\"costing\":\"auto\"}}", .{ places, places }),
        }, [_][]const u8{ "/route", "/sources_to_targets" }) |body, path| {
            const refused = try all.post(a, path, body, 400);
            try testing.expectEqual(case.code, number(refused.get("error_code").?));
            if (case.code == 170) try testing.expect(std.mem.indexOf(u8, refused.get("error").?.string, "locations span multiple graph bundles") != null);
        }
    }
    // As without any graph to ask.
    const empty = try all.post(a, "/route", "{\"locations\":[],\"costing\":\"auto\"}", 400);
    try testing.expectEqual(number((try endpoints[1].post(a, "/route", "{\"locations\":[],\"costing\":\"auto\"}", 400)).get("error_code").?), number(empty.get("error_code").?));

    // A map tile has the streets of both graphs around it.
    const tile = "{\"tile\":{\"z\":14,\"x\":8647,\"y\":5484}}";
    var lines: [3]usize = undefined;
    for (endpoints[0..3], &lines) |*endpoint, *count| {
        const answer = try endpoint.send("/tile", &.{}, tile, 200);
        const decoded = try routing.tiles.mvt_decode.parse(a, answer.body.items, .none);
        count.* = 0;
        for (decoded.layers) |layer| if (std.mem.eql(u8, layer.name, "edges")) {
            count.* += layer.features.len;
        };
    }
    try testing.expect(lines[1] > 0 and lines[2] > 0);
    try testing.expectEqual(lines[1] + lines[2], lines[0]);
    try testing.expectEqual(1, (try std.json.parseFromSliceLeaky(std.json.Value, a, (try all.send("/transit_available", &.{}, "{\"locations\":[{\"lat\":51,\"lon\":10}]}", 200)).body.items, .{ .allocate = .alloc_always })).array.items.len);

    const status = try all.post(a, "/status", "{\"verbose\":true}", 200);
    try testing.expectEqual(true, status.get("has_tiles").?.bool);
    try testing.expectEqual(3, (try dig(status.get("bbox").?, .{"features"})).array.items.len);
    for (names, status.get("bundles").?.array.items) |name, bundle| {
        try testing.expectEqualStrings(name, bundle.object.get("name").?.string);
        try testing.expectEqual(1, (try dig(bundle, .{ "bbox", "features" })).array.items.len);
        // The routes above have read these.
        try testing.expect(number(try dig(bundle, .{ "resident_bytes", "nodes" })) > 0);
        try testing.expect(number(try dig(bundle, .{ "resident_bytes", "edges" })) > 0);
    }

    // One graph is replaced again and again while another answers.
    const Load = struct {
        svc: *Service,
        body: []const u8,
        expected: []const u8,
        done: std.atomic.Value(bool) = .init(false),
        asked: std.atomic.Value(u64) = .init(0),
        wrong: std.atomic.Value(u64) = .init(0),

        fn run(self: *@This()) void {
            var arena: routing.infra.arena.Arena = .init(testing.allocator, .{});
            defer arena.deinit();
            var scratch: routing.infra.arena.Arena = .init(testing.allocator, .{});
            defer scratch.deinit();
            while (!self.done.load(.acquire)) {
                arena.reset();
                scratch.reset();
                var ctx: http.Ctx = .{ .worker_id = 2, .arena = &arena, .scratch = &scratch, .deadline = .none };
                const req: http.Request = .{ .method = .POST, .target = "/route", .path = "/route", .query = &.{}, .headers = &.{}, .body = self.body, .keep_alive = false };
                var res: http.Response = .{ .gpa = arena.allocator() };
                self.svc.handle(&ctx, &req, &res);
                const body = if (res.held) |held| held.body else res.body.items;
                if (res.status != 200 or !std.mem.eql(u8, self.expected, body)) _ = self.wrong.fetchAdd(1, .monotonic);
                if (res.held) |held| held.release(held.context);
                _ = self.asked.fetchAdd(1, .monotonic);
            }
        }
    };
    const around = try std.fmt.allocPrint(a, "{{\"locations\":{s},\"costing\":\"truck\"}}", .{try placesJson(a, &.{ Place.of(ring, "A"), Place.of(ring, "D") })});
    var load: Load = .{ .svc = &services[0], .body = around, .expected = try a.dupe(u8, (try endpoints[1].send("/route", &.{}, around, 200)).body.items) };
    const thread = try std.Thread.spawn(.{}, Load.run, .{&load});
    const kept = currents[0].active.raw;
    var report: routing.api.dataset.Report = .{};
    {
        defer {
            load.done.store(true, .release);
            thread.join();
        }
        while (load.asked.load(.monotonic) == 0) io.sleepMs(1);
        for (0..6) |i| {
            currents[1].settings.path = paths[if (i % 2 == 0) 3 else 1];
            try currents[1].reload(&services[0], &report);
        }
        currents[1].settings.path = paths[3];
        try currents[1].reload(&services[0], &report);
    }
    try testing.expectEqual(0, load.wrong.load(.monotonic));
    try testing.expectEqual(kept, currents[0].active.raw);
    const extended = try std.fmt.allocPrint(a, "{{\"locations\":{s},\"costing\":\"auto\"}}", .{try placesJson(a, &.{ Place.of(longer, "A"), Place.of(longer, "D") })});
    _ = try all.send("/route", &.{}, extended, 200);

    // The operator sees each of them, and replaces one or all.
    var counters: routing.server.metrics.Counters = try .init(testing.allocator, 1, &routing.api.service.action_names);
    defer counters.deinit(testing.allocator);
    var admin: routing.api.admin.Admin = .{ .graphs = &graphs, .svc = &services[0], .worker = 1, .counters = &counters };
    const handler = admin.handler();
    var arena: routing.infra.arena.Arena = .init(testing.allocator, .{});
    defer arena.deinit();
    for ([_]struct { method: http.Method = .GET, path: []const u8, bundle: ?[]const u8 = null, status: u16 = 200, reloads: [3]f64 = .{ 0, 7, 0 } }{
        .{ .path = "/status" },
        .{ .path = "/status", .bundle = "nowhere", .status = 404 },
        .{ .method = .POST, .path = "/reload", .bundle = "west", .reloads = .{ 0, 7, 1 } },
        .{ .method = .POST, .path = "/reload", .reloads = .{ 1, 8, 2 } },
        .{ .path = "/metrics", .reloads = .{ 1, 8, 2 } },
    }) |call| {
        arena.reset();
        var ctx: http.Ctx = .{ .worker_id = 0, .arena = &arena, .scratch = null, .deadline = .none };
        const query: []const http.QueryParam = if (call.bundle) |name| &.{.{ .key = "bundle", .value = name }} else &.{};
        const req: http.Request = .{ .method = call.method, .target = call.path, .path = call.path, .query = query, .headers = &.{}, .body = "", .keep_alive = false };
        var res: http.Response = .{ .gpa = arena.allocator() };
        handler.handle(handler.context, &ctx, &req, &res);
        errdefer std.debug.print("{s}: {d} {s}\n", .{ call.path, res.status, res.body.items });
        try testing.expectEqual(call.status, res.status);
        if (call.status != 200) continue;
        if (std.mem.eql(u8, call.path, "/metrics")) {
            const samples = try routing.server.metrics.parseText(a, res.body.items);
            for (names, call.reloads) |name, expected| {
                try testing.expectEqual(expected, samples.get(try std.fmt.allocPrint(a, "zr_dataset_reloads_total{{bundle=\"{s}\"}}", .{name})).?);
                try testing.expect(samples.get(try std.fmt.allocPrint(a, "zr_response_cache_bytes{{bundle=\"{s}\"}}", .{name})) != null);
            }
            continue;
        }
        const root = try std.json.parseFromSliceLeaky(std.json.Value, a, res.body.items, .{ .allocate = .alloc_always });
        if (call.bundle) |name| {
            try testing.expectEqualStrings(name, root.object.get("name").?.string);
            try testing.expectEqual(call.reloads[2], number(root.object.get("reloads").?));
        } else for (names, call.reloads, root.object.get("bundles").?.array.items) |name, expected, bundle| {
            try testing.expectEqualStrings(name, bundle.object.get("name").?.string);
            try testing.expectEqual(expected, number(bundle.object.get("reloads").?));
            try testing.expect(bundle.object.get("error") == null);
        }
    }
}

test "a graph without stored bounds gets them from its junctions" {
    const Dataset = routing.api.dataset.Dataset;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const map = try gurka.Map.init(a, try gurka.mapToCoordinatesAt("A---B---C", 20, .init(-105, 40)), &.{
        .{ .label = "AB", .tags = &.{.{ .key = "highway", .value = "residential" }} },
        .{ .label = "BC", .tags = &.{.{ .key = "highway", .value = "residential" }} },
    }, &.{}, &.{});
    var built = try Built.assemble(map.osm, 1);
    defer built.deinit();
    var view = built.bundle.view;
    const stored = view.coverage.?[0];
    view.coverage = null;
    try testing.expectEqual(stored, (try Dataset.boundsOf(&view)).?);
}

test "Gurka multilingual direction names and phonemes share the cold string table" {
    const linguistic = graph.linguistics;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const fixture = try @import("examples.zig").streetLinguistics(storage.allocator());
    var built = try Built.assemble(fixture.osm, 2);
    defer built.deinit();
    const view = &built.bundle.view;
    try view.verify(.none, null);
    const ab = try directedBetween(view, &fixture, "A", "B");
    const bc = try directedBetween(view, &fixture, "B", "C");
    const bd = try directedBetween(view, &fixture, "B", "D");
    for ([_]format.EdgeId{ ab, try view.oppEdge(ab) }) |edge| {
        const bilingual = try view.names(edge);
        try testing.expectEqual(2, bilingual.count());
        const fr = try bilingual.at(0);
        const nl = try bilingual.at(1);
        try testing.expectEqualStrings("Rive droite", fr.text);
        try testing.expectEqual(linguistic.Language.fr, fr.language);
        try testing.expectEqualStrings("riv dʁwat", fr.pronunciation.?.text);
        try testing.expectEqualStrings("Rechteroever", nl.text);
        try testing.expectEqual(linguistic.Language.nl, nl.language);
        try testing.expectEqual(linguistic.Alphabet.nt_sampa, nl.pronunciation.?.alphabet);
        try testing.expectEqualStrings("rExt@ruv@r", nl.pronunciation.?.text);
    }
    const east = try (try view.names(bc)).at(0);
    const west = try (try view.names(try view.oppEdge(bc))).at(0);
    try testing.expectEqualStrings("Place Est", east.text);
    try testing.expectEqual(linguistic.Language.fr, east.language);
    try testing.expectEqualStrings("plas ɛst", east.pronunciation.?.text);
    try testing.expectEqualStrings("Westplein", west.text);
    try testing.expectEqual(linguistic.Language.nl, west.language);
    try testing.expectEqualStrings("ʋɛstplɛin", west.pronunciation.?.text);

    const ce = try directedBetween(view, &fixture, "C", "E");
    for ([_]struct {
        edge: format.EdgeId,
        name: []const u8,
        language: linguistic.Language,
        ref: []const u8,
        phoneme: []const u8,
    }{
        .{ .edge = ce, .name = "Rue Orient", .language = .fr, .ref = "R 12", .phoneme = "ɛʁ duz" },
        .{ .edge = try view.oppEdge(ce), .name = "Weststraat", .language = .nl, .ref = "R 13", .phoneme = "ɛr dɛrtin" },
    }) |expected| {
        const names = try view.names(expected.edge);
        try testing.expectEqual(2, names.count());
        const name = try names.at(0);
        try testing.expectEqualStrings(expected.name, name.text);
        try testing.expectEqual(expected.language, name.language);
        try testing.expectEqual(null, name.pronunciation);
        const ref = try names.at(1);
        try testing.expect(ref.route);
        try testing.expectEqualStrings(expected.ref, ref.text);
        try testing.expectEqual(linguistic.Alphabet.ipa, ref.pronunciation.?.alphabet);
        try testing.expectEqualStrings(expected.phoneme, ref.pronunciation.?.text);
    }

    try testing.expectEqual(2, (try view.names(bd)).count());
    const tags = try view.namesWithOptions(bd, .{ .include_tagged = true });
    try testing.expectEqual(8, tags.count());
    try testing.expectEqualStrings("BD", (try tags.at(0)).text);
    const ref = try tags.at(1);
    try testing.expect(ref.route);
    try testing.expectEqualStrings("N 1", ref.text);
    const first_tunnel = try tags.at(2);
    try testing.expectEqual(linguistic.Tag.tunnel, first_tunnel.tagged.?);
    try testing.expectEqualStrings("Tunnel du Pont", first_tunnel.text);
    try testing.expectEqualStrings("tynɛl dy pɔ̃", first_tunnel.pronunciation.?.text);
    try testing.expectEqualStrings("Brug Tunnel", (try tags.at(3)).text);
    try testing.expectEqual(linguistic.Tag.layer, (try tags.at(4)).tagged.?);
    try testing.expectEqualStrings("\xfe", (try tags.at(4)).text);
    try testing.expectEqual(linguistic.Tag.levels, (try tags.at(5)).tagged.?);
    try testing.expectEqualStrings("\x0e\x02\x00\x28\xfe\xff\x7f\x46", (try tags.at(5)).text);
    try testing.expectEqual(linguistic.Tag.level_ref, (try tags.at(6)).tagged.?);
    try testing.expectEqualStrings("B2", (try tags.at(6)).text);
    try testing.expectEqualStrings("G", (try tags.at(7)).text);
}

test "Gurka lane masks follow directed tags and keep connectivity on each target edge" {
    const lanes = graph.lanes;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const fixture = try @import("examples.zig").turnLanes(storage.allocator());
    var built = try Built.assemble(fixture.osm, 2);
    defer built.deinit();
    const view = &built.bundle.view;
    try view.verify(.none, null);
    const cases = [_]struct {
        from: []const u8,
        to: []const u8,
        count: u4,
        masks: []const lanes.Mask,
        connection: bool,
    }{
        .{ .from = "A", .to = "B", .count = 2, .masks = &.{ lanes.left, lanes.through, lanes.through, lanes.right }, .connection = true },
        .{ .from = "B", .to = "A", .count = 2, .masks = &.{}, .connection = true },
        .{ .from = "B", .to = "C", .count = 2, .masks = &.{ lanes.left, lanes.through, lanes.through, lanes.right }, .connection = true },
        .{ .from = "C", .to = "B", .count = 2, .masks = &.{}, .connection = true },
        .{ .from = "B", .to = "D", .count = 1, .masks = &.{}, .connection = false },
        .{ .from = "D", .to = "B", .count = 3, .masks = &.{ lanes.left, lanes.through, lanes.through | lanes.right }, .connection = false },
    };
    for (cases) |case| {
        const edge = try directedBetween(view, &fixture, case.from, case.to);
        const class = try view.class((try view.edge(edge)).cls.class_id);
        try testing.expectEqual(case.count, class.category.lanes);
        try testing.expectEqual(case.masks.len != 0, class.flags.turnlanes);
        try testing.expectEqual(case.connection, class.flags.lane_conn);
        try testing.expectEqualSlices(lanes.Mask, case.masks, try lanes.turnLanes(view, edge));
        const connectivity = try lanes.laneConnectivity(view, edge);
        try testing.expectEqual(@intFromBool(case.connection), connectivity.len);
        if (case.connection) {
            try testing.expectEqual(@as(u64, @intCast(fixture.findWay("DB").?.id)), connectivity[0].from_way);
            try testing.expectEqual(0x221, connectivity[0].to_lanes);
            try testing.expectEqual(0x321, connectivity[0].from_lanes);
        }
    }
}

test "directional lane tags override general tags and inferred indications honor no turns" {
    const lanes = graph.lanes;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const road = gurka.Tag{ .key = "highway", .value = "primary" };
    const from_ab = gurka.Member{ .kind = .way, .ref = "AB", .role = "from" };
    const from_db = gurka.Member{ .kind = .way, .ref = "DB", .role = "from" };
    const to_bc = gurka.Member{ .kind = .way, .ref = "BC", .role = "to" };
    const fixture = try gurka.Map.init(storage.allocator(), try gurka.mapToCoordinates("A----B----C\n     |\n     D", 100), &.{
        .{ .label = "AB", .tags = &.{
            road,
            .{ .key = "oneway", .value = "-1" },
            .{ .key = "turn:lanes", .value = "through|through" },
            .{ .key = "turn:lanes:forward", .value = "left|right" },
            .{ .key = "turn:lanes:backward", .value = "reverse|merge_to_left" },
        } },
        .{ .label = "BC", .tags = &.{
            road,
            .{ .key = "turn:lanes:backward", .value = "left|right" },
        } },
        .{ .label = "DB", .tags = &.{ road, .{ .key = "turn:lanes", .value = "left|none|none" } } },
    }, &.{}, &.{
        .{
            .members = &.{ from_db, .{ .kind = .node, .ref = "B", .role = "via" }, to_bc },
            .tags = &.{ .{ .key = "type", .value = "restriction" }, .{ .key = "restriction", .value = "no_right_turn" } },
        },
        .{
            .members = &.{ from_ab, to_bc },
            .tags = &.{ .{ .key = "type", .value = "connectivity" }, .{ .key = "from", .value = "1" }, .{ .key = "to", .value = "1" } },
        },
        .{
            .members = &.{ from_db, to_bc },
            .tags = &.{ .{ .key = "type", .value = "connectivity" }, .{ .key = "from", .value = "1|16" }, .{ .key = "to", .value = "1|2" } },
        },
    });
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    try view.verify(.none, null);
    const ab = try directedBetween(view, &fixture, "A", "B");
    const bc = try directedBetween(view, &fixture, "B", "C");
    const db = try directedBetween(view, &fixture, "D", "B");
    try testing.expectEqualSlices(lanes.Mask, &.{ lanes.left, lanes.right }, try lanes.turnLanes(view, ab));
    try testing.expectEqualSlices(lanes.Mask, &.{}, try lanes.turnLanes(view, try view.oppEdge(ab)));
    try testing.expectEqualSlices(lanes.Mask, &.{}, try lanes.turnLanes(view, bc));
    try testing.expectEqualSlices(lanes.Mask, &.{ lanes.left, lanes.right }, try lanes.turnLanes(view, try view.oppEdge(bc)));
    try testing.expectEqualSlices(lanes.Mask, &.{ lanes.left, lanes.through, lanes.through }, try lanes.turnLanes(view, db));
    try testing.expectEqual(0, (try lanes.laneConnectivity(view, bc)).len);
    try testing.expect(view.lane_connectivity == null);
}

test "signs preserve exits, forks, directions and named nodes from PBF" {
    const sign = graph.signs;
    const Expected = struct { kind: sign.Type, text: []const u8, route: bool = false };
    const cases: []const struct { from: []const u8, to: []const u8, signs: []const Expected } = &.{
        .{ .from = "B", .to = "J", .signs = &.{
            .{ .kind = .exit_number, .text = "5" },
            .{ .kind = .exit_branch, .text = "I 95" },
            .{ .kind = .exit_toward, .text = "I 695" },
            .{ .kind = .exit_toward, .text = "Airport" },
            .{ .kind = .exit_toward, .text = "Downtown" },
            .{ .kind = .exit_name, .text = "West Exit" },
        } },
        .{ .from = "J", .to = "B", .signs = &.{} },
        .{ .from = "B", .to = "C", .signs = &.{} },
        .{ .from = "C", .to = "E", .signs = &.{
            .{ .kind = .exit_number, .text = "9A" },
            .{ .kind = .exit_number, .text = "9B" },
            .{ .kind = .exit_branch, .text = "A 1", .route = true },
            .{ .kind = .exit_branch, .text = "A 2", .route = true },
            .{ .kind = .exit_branch, .text = "West Road" },
            .{ .kind = .exit_branch, .text = " West Spur" },
            .{ .kind = .exit_toward, .text = "B 7", .route = true },
            .{ .kind = .exit_toward, .text = "East Road" },
            .{ .kind = .exit_toward, .text = "Harbour" },
            .{ .kind = .exit_toward, .text = "Parks" },
            .{ .kind = .exit_toward, .text = "Harbour" },
            .{ .kind = .exit_name, .text = "East Exit" },
            .{ .kind = .exit_name, .text = "Clover Junction" },
        } },
        .{ .from = "D", .to = "F", .signs = &.{.{ .kind = .guide_toward, .text = "Museum" }} },
        .{ .from = "F", .to = "D", .signs = &.{.{ .kind = .guide_toward, .text = "Old Town" }} },
        .{ .from = "G", .to = "H", .signs = &.{
            .{ .kind = .exit_branch, .text = "M 2", .route = true },
            .{ .kind = .exit_toward, .text = "Coast" },
        } },
        .{ .from = "G", .to = "I", .signs = &.{.{ .kind = .exit_toward, .text = "Hills" }} },
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const fixture = try @import("examples.zig").signs(arena.allocator());
    var result = try Built.assemble(fixture.osm, 4);
    defer result.deinit();
    const view = &result.bundle.view;
    try view.verify(.none, null);
    for (cases) |case| {
        const from = try at(view, fixture.findNode(case.from).?.location.toFixed());
        const to = try at(view, fixture.findNode(case.to).?.location.toFixed());
        const range = try view.outEdgeRange(from);
        const id: format.EdgeId = for (range.first..range.end) |slot| {
            if (view.edges[slot].head == @backingInt(to)) break @fromBackingInt(@as(u32, @intCast(slot)));
        } else return error.MissingTestEdge;
        try testing.expectEqual(case.signs.len != 0, try sign.hasSigns(view, id));
        const rows = try sign.signsForEdge(view, id);
        try testing.expectEqual(case.signs.len, rows.len);
        for (rows, case.signs) |row, expected| {
            try testing.expectEqual(expected.kind, row.attr.sign_type);
            try testing.expectEqual(expected.route, row.attr.route_number);
            try testing.expect(!row.attr.tagged);
            try testing.expectEqualStrings(expected.text, try row.text(view.cold_data.?));
        }
    }
    const junction = try at(view, fixture.findNode("D").?.location.toFixed());
    const junction_signs = try sign.signsForNode(view, junction);
    try testing.expectEqual(2, junction_signs.len);
    for (junction_signs, [_][]const u8{ "Central Crossing", "North Crossing" }) |row, expected| {
        try testing.expectEqual(sign.Type.junction_name, row.attr.sign_type);
        try testing.expectEqualStrings(expected, try row.text(view.cold_data.?));
    }
    const toll = try at(view, fixture.findNode("F").?.location.toFixed());
    const toll_signs = try sign.signsForNode(view, toll);
    try testing.expectEqual(1, toll_signs.len);
    try testing.expectEqual(sign.Type.toll_name, toll_signs[0].attr.sign_type);
    try testing.expectEqualStrings("River Toll", try toll_signs[0].text(view.cold_data.?));
    const exit = try at(view, fixture.findNode("B").?.location.toFixed());
    try testing.expectEqual(0, (try sign.signsForNode(view, exit)).len);
}

// Ported from test/gurka/test_stopimpact.cc (Valhalla 3.9.3).
test "stop impact follows crossings and way changes" {
    const motorway: gurka.Tags = &.{ .{ .key = "highway", .value = "motorway" }, .{ .key = "oneway", .value = "yes" } };
    const primary: gurka.Tags = &.{.{ .key = "highway", .value = "primary" }};
    const residence: gurka.Tag = .{ .key = "highway", .value = "residential" };
    const cycleway: gurka.Tags = &.{.{ .key = "highway", .value = "cycleway" }};
    const crossing = "         D\n         |\nA--------B--------C\n         |\n         E";
    const Movement = struct { from: []const u8, via: []const u8, to: []const u8, stopped: bool };
    const straight: Movement = .{ .from = "A", .via = "B", .to = "C", .stopped = false };
    const straight_with_stop: Movement = .{ .from = "A", .via = "B", .to = "C", .stopped = true };
    const cross: Movement = .{ .from = "D", .via = "B", .to = "E", .stopped = true };
    const cases: []const struct { map: []const u8, ways: []const gurka.Way, turns: []const Movement } = &.{
        .{
            .map = "A-----------B-----------C",
            .ways = &.{ .{ .label = "AB", .tags = motorway }, .{ .label = "BC", .tags = motorway } },
            .turns = &.{straight},
        },
        .{
            .map = "A-----------B-----------C",
            .ways = &.{ .{ .label = "AB", .tags = &.{residence} }, .{ .label = "BC", .tags = &.{residence} } },
            .turns = &.{straight},
        },
        .{
            .map = "         D        F\n         |        |\nA--------B--------C\n         |        |\n         E        G",
            .ways = &.{
                .{ .label = "AB", .tags = primary },       .{ .label = "BC", .tags = primary },
                .{ .label = "BD", .tags = cycleway },      .{ .label = "BE", .tags = cycleway },
                .{ .label = "CF", .tags = &.{residence} }, .{ .label = "CG", .tags = &.{residence} },
            },
            .turns = &.{ straight, cross, .{ .from = "F", .via = "C", .to = "G", .stopped = true } },
        },
        .{
            .map = crossing,
            .ways = &.{
                .{ .label = "AB", .tags = &.{residence} }, .{ .label = "BC", .tags = &.{residence} },
                .{ .label = "BD", .tags = &.{residence} }, .{ .label = "BE", .tags = &.{residence} },
            },
            .turns = &.{ straight_with_stop, cross },
        },
        .{
            .map = "A-----------B-----------C\n            |\n            D",
            .ways = &.{
                .{ .label = "AB", .tags = &.{residence} },
                .{ .label = "BC", .tags = &.{residence} },
                .{ .label = "BD", .tags = &.{ residence, .{ .key = "oneway", .value = "yes" } } },
            },
            .turns = &.{straight_with_stop},
        },
    };
    for (cases) |case| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const fixture = try gurka.Map.init(arena.allocator(), try gurka.mapToCoordinates(case.map, 100), case.ways, &.{}, &.{});
        var built = try Built.assemble(fixture.osm, 4);
        defer built.deinit();
        const view = &built.bundle.view;
        for (case.turns) |movement| {
            const incoming = try view.edge(try directedBetween(view, &fixture, movement.from, movement.via));
            const outgoing = try view.edge(try directedBetween(view, &fixture, movement.via, movement.to));
            const row = try view.turnRow(@fromBackingInt(incoming.head), incoming.cls.opp_local);
            const stop: u3 = @truncate(row[outgoing.cls.local] >> 3);
            try testing.expectEqual(movement.stopped, stop != 0);
        }
    }
}

// Ported from test/gurka/test_ramps_tc.cc (Valhalla 3.9.3).
test "link classes follow references, branches, and merging paths" {
    const Class = graph.constants.RoadClass;
    const Expected = struct { nodes: []const u8, class: Class };
    const refs: []const Expected = &.{
        .{ .nodes = "BJ", .class = .trunk }, .{ .nodes = "JF", .class = .trunk },
        .{ .nodes = "FK", .class = .trunk }, .{ .nodes = "KC", .class = .trunk },
    };
    const cases: []const struct { fixture: @import("examples.zig").LinkCase, expected: []const Expected } = &.{
        .{ .fixture = .refs, .expected = refs },
        .{ .fixture = .destination_refs, .expected = refs },
        .{ .fixture = .branches, .expected = &.{
            .{ .nodes = "BG", .class = .trunk }, .{ .nodes = "GJ", .class = .secondary },
            .{ .nodes = "GH", .class = .trunk }, .{ .nodes = "HM", .class = .tertiary },
            .{ .nodes = "HE", .class = .trunk },
        } },
        .{ .fixture = .merge, .expected = &.{
            .{ .nodes = "BJ", .class = .primary },   .{ .nodes = "JK", .class = .primary },
            .{ .nodes = "KL", .class = .primary },   .{ .nodes = "KM", .class = .primary },
            .{ .nodes = "ML", .class = .primary },   .{ .nodes = "LN", .class = .primary },
            .{ .nodes = "NH", .class = .primary },   .{ .nodes = "NP", .class = .tertiary },
            .{ .nodes = "EJ", .class = .secondary },
        } },
    };
    for (cases) |case| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const fixture = try @import("examples.zig").links(arena.allocator(), case.fixture);
        var result = try Built.assemble(fixture.osm, 4);
        defer result.deinit();
        const view = &result.bundle.view;
        for (case.expected) |expected| {
            const id = try directedBetween(view, &fixture, expected.nodes[0..1], expected.nodes[1..2]);
            const edge = try view.edge(id);
            const reverse = try view.edge(try view.oppEdge(id));
            try testing.expectEqual(@backingInt(expected.class), (try view.class(edge.cls.class_id)).category.road_class);
            try testing.expectEqual(@backingInt(expected.class), (try view.class(reverse.cls.class_id)).category.road_class);
        }
    }
}

test "turn channels are inferred independently of link reclassification" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const fixture = try @import("examples.zig").links(arena.allocator(), .inferred_channels);
    for ([_]bool{ false, true }) |reclassify| {
        var result = try Built.assembleWithOptions(fixture.osm, .{ .scratch_dir = "", .reclassify_links = reclassify });
        defer result.deinit();
        const view = &result.bundle.view;
        for ([_][]const u8{ "BE", "EG", "EH", "GK", "KN", "LN", "NC" }) |labels| {
            const id = try directedBetween(view, &fixture, labels[0..1], labels[1..2]);
            const class = try view.class((try view.edge(id)).cls.class_id);
            if (!reclassify) try testing.expectEqual(@backingInt(graph.constants.RoadClass.motorway), class.category.road_class);
            if (std.mem.eql(u8, labels, "GK")) {
                try testing.expectEqual(@backingInt(graph.constants.Use.turn_channel), class.category.use);
            } else if (std.mem.eql(u8, labels, "BE") or std.mem.eql(u8, labels, "EG")) {
                try testing.expectEqual(@backingInt(graph.constants.Use.ramp), class.category.use);
            }
        }
    }
}

test "manual turn channel tags follow upstream use when inference is disabled" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const fixture = try @import("examples.zig").links(arena.allocator(), .tagged_channels);
    var result = try Built.assembleWithOptions(fixture.osm, .{
        .scratch_dir = "",
        .reclassify_links = false,
        .infer_turn_channels = false,
    });
    defer result.deinit();
    const view = &result.bundle.view;
    for ([_][]const u8{ "MN", "OP", "QR", "MB" }, [_]graph.constants.Use{ .ramp, .turn_channel, .ramp, .road }) |labels, expected| {
        const id = try directedBetween(view, &fixture, labels[0..1], labels[1..2]);
        const class = try view.class((try view.edge(id)).cls.class_id);
        try testing.expectEqual(@backingInt(expected), class.category.use);
    }
}

test "long slip lanes become turn channels when inference is enabled" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const fixture = try @import("examples.zig").links(arena.allocator(), .slip_lane);
    for ([_]bool{ false, true }) |infer| {
        var result = try Built.assembleWithOptions(fixture.osm, .{ .scratch_dir = "", .infer_turn_channels = infer });
        defer result.deinit();
        const view = &result.bundle.view;
        for ([_][]const u8{ "AE", "XM" }) |labels| {
            const id = try directedBetween(view, &fixture, labels[0..1], labels[1..2]);
            const edge = try view.edge(id);
            try testing.expect(edge.geom.len_m >= 200);
            const class = try view.class(edge.cls.class_id);
            const expected: graph.constants.Use = if (infer) .turn_channel else .ramp;
            try testing.expectEqual(@backingInt(expected), class.category.use);
        }
    }
}

test "turn name consistency uses the admin country at the shared node" {
    for ([_]bool{ true, false }) |us| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const fixture = try @import("examples.zig").turnNames(arena.allocator(), us);
        var result = try Built.assemble(fixture.osm, 4);
        defer result.deinit();
        const view = &result.bundle.view;
        const from = try view.edge(try directedBetween(view, &fixture, "A", "B"));
        const to = try view.edge(try directedBetween(view, &fixture, "B", "C"));
        const crossing = try view.edge(try directedBetween(view, &fixture, "B", "D"));
        const via: format.NodeId = @fromBackingInt(from.head);
        try testing.expectEqualStrings(if (us) "US" else "CA", (try view.nodeAdmin(via)).country_iso);
        const row = try view.turnRow(via, from.cls.opp_local);
        try testing.expectEqual(us, row[to.cls.local] & 0x40 != 0);
        try testing.expect(row[crossing.cls.local] & 0x40 == 0);
    }
}

// Ported from test/gurka/test_trimming.cc (Valhalla 3.9.3).
test "Gurka trip leg retains a near-end trim, an interior via and the physical intersection" {
    const api = routing.api.request;
    const multi = routing.search.multi;
    const tripleg = routing.search.tripleg;
    const mem = routing.infra.arena;
    var fixture_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer fixture_arena.deinit();
    const a = fixture_arena.allocator();
    const motorway: gurka.Tag = .{ .key = "highway", .value = "motorway" };
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinatesAt(
        \\AB----C
        \\ |
        \\ D
    , 90.857, .{ .lat = 52.0981145, .lng = 5.1309431 }), &.{
        .{ .label = "AB", .tags = &.{
            motorway,
            .{ .key = "ref", .value = "A 1" },
            .{ .key = "maxspeed", .value = "100" },
            .{ .key = "lanes", .value = "2" },
            .{ .key = "turn:lanes:forward", .value = "through|through;right" },
        } },
        .{ .label = "BC", .tags = &.{
            motorway,
            .{ .key = "name", .value = "Rue Orient" },
            .{ .key = "name:pronunciation", .value = "ʁy ɔʁjɑ̃" },
            .{ .key = "tunnel", .value = "yes" },
            .{ .key = "tunnel:name", .value = "East Tunnel" },
            .{ .key = "bicycle", .value = "dismount" },
            .{ .key = "level", .value = "1.2" },
            .{ .key = "maxspeed:conditional", .value = "20 @ (Dec Fr[-1]-Jan Mo[2])" },
        } },
        .{ .label = "BD", .tags = &.{
            .{ .key = "highway", .value = "motorway_link" },
            .{ .key = "oneway", .value = "yes" },
            .{ .key = "junction:ref", .value = "9A" },
            .{ .key = "destination", .value = "Harbour" },
        } },
    }, &.{}, &.{.{
        .members = &.{
            .{ .kind = .way, .ref = "AB", .role = "from" },
            .{ .kind = .node, .ref = "B", .role = "via" },
            .{ .kind = .way, .ref = "BC", .role = "to" },
        },
        .tags = &.{ .{ .key = "type", .value = "connectivity" }, .{ .key = "from", .value = "2|1" }, .{ .key = "to", .value = "1|2" } },
    }});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    const ab = try directedBetween(view, &fixture, "A", "B");
    const bc = try directedBetween(view, &fixture, "B", "C");
    const p = fixture.findNode("A").?.location.toFixed().toTilePoint();
    const b = fixture.findNode("B").?.location.toFixed().toTilePoint();
    const c = fixture.findNode("C").?.location.toFixed().toPoint();
    const from = routing.geo.PointLL.init(b.lng - 0.0000005, b.lat);
    const via = routing.geo.PointLL.init((b.lng + c.lng) / 2, (b.lat + c.lat) / 2);
    const fraction: f32 = @floatCast(p.distance(from) / p.distance(b));
    var start = snapEdge(ab, fraction, 0);
    start.projected = from;
    var middle = snapEdge(bc, 0.5, 0);
    middle.projected = via;
    var last = snapEdge(bc, 1, 0);
    last.projected = c;
    const correlations = [_]routing.snap.candidates.PathLocation{
        snapLocation(&.{start}, &.{}),
        snapLocation(&.{middle}, &.{}),
        snapLocation(&.{last}, &.{}),
    };
    const locations = [_]api.Location{
        .{ .lat = from.lat, .lng = from.lng },
        .{ .lat = via.lat, .lng = via.lng, .type = .via, .original_index = 1 },
        .{ .lat = c.lat, .lng = c.lng, .original_index = 2 },
    };
    const path: multi.Leg = .{
        .origin = 0,
        .destination = 2,
        .segments = &.{
            .{ .edge = ab, .begin = fraction, .end = 1 },
            .{ .edge = bc, .begin = 0, .end = 0.5 },
            .{ .edge = bc, .begin = 0.5, .end = 1 },
        },
        .segment_contexts = &.{ .{ .pair = 0, .starts_pair = true }, .{ .pair = 0, .starts_pair = false }, .{ .pair = 1, .starts_pair = true } },
        .length_km = @floatCast(from.distance(b) * 0.001 + b.distance(c) * 0.001),
        .cost = .{},
    };
    const waypoints: [3]multi.Waypoint = @splat(.{
        .elapsed_secs = 0,
        .waiting_secs = 0,
        .date_time = null,
        .ignored_filter = false,
    });
    const route: multi.Route = .{ .legs = &.{path}, .waypoints = &waypoints, .total = .{}, .retried = false };

    var counting = mem.CountingAllocator.init(testing.allocator);
    var arena = mem.Arena.init(counting.allocator(), .{});
    defer arena.deinit();
    const geometry = try routing.search.legs.build(arena.allocator(), view, SearchTestCost{ .seed = 5 }, route, &correlations, .{});
    const saved = arena.mark();
    const input: tripleg.Input = .{
        .segments = path.segments,
        .geometry = &geometry.legs[0],
        .locations = .{
            .requested = &locations,
            .correlations = &correlations,
            .waypoints = &waypoints,
            .segment_contexts = path.segment_contexts,
        },
    };
    const leg = try tripleg.build(arena.allocator(), view, input, .{});
    try testing.expectEqual(@as(?u64, 1001), view.datasetId());
    try testing.expectEqual(1001, leg.osm_changeset);
    // As in test/gurka/test_speeds.cc (Valhalla 3.9.3).
    try testing.expectEqual(0, leg.node[0].edge.?.conditional_speed_limits.len);
    try testing.expectEqualDeep(@as([]const routing.api.trip.ConditionalSpeedLimit, &.{.{ .speed_limit = 20, .condition = .{
        .day_dow_type = .kNthDayOfWeek,
        .dow_mask = 0x7f,
        .begin_month = 12,
        .begin_day_dow = 6,
        .begin_week = 5,
        .end_month = 1,
        .end_day_dow = 2,
        .end_week = 2,
    } }}), leg.node[1].edge.?.conditional_speed_limits);
    var legacy = view.*;
    legacy.dataset_id = null;
    const legacy_leg = try tripleg.build(arena.allocator(), &legacy, input, .{});
    try testing.expectEqual(0, legacy_leg.osm_changeset);
    try testing.expectEqual(4, leg.node.len);
    try testing.expectEqual(3, leg.location.len);
    try testing.expectEqual(routing.api.trip.LocationType.kVia, leg.location[1].type);
    const via_index = leg.location[1].correlation.?.leg_shape_index;
    try testing.expect(geometry.legs[0].shape[via_index].eql(via));
    try testing.expect(geometry.legs[0].shape[0].eql(from));
    try testing.expect(geometry.legs[0].shape[geometry.legs[0].shape.len - 1].eql(c));
    try testing.expect(!c.eql(c.toFixed().toTilePoint()));
    try testing.expectApproxEqAbs(b.distance(c), routing.geo.line.length(geometry.legs[0].shape), 1);
    const clipped = leg.node[0].edge.?;
    try testing.expectEqualStrings("A 1", clipped.name[0].value);
    try testing.expect(clipped.name[0].is_route_number);
    try testing.expectEqual(100, clipped.speed_limit);
    try testing.expect(clipped.length_km > 0 and clipped.length_km < 0.001);
    try testing.expectEqual(1, leg.node[1].intersecting_edge.len);
    try testing.expectEqualStrings("BD", leg.node[1].intersecting_edge[0].name[0].value);
    const signs = leg.node[1].intersecting_edge[0].sign.?;
    try testing.expectEqualStrings("9A", signs.exit_numbers[0].text);
    try testing.expectEqualStrings("Harbour", signs.exit_toward_locations[0].text);
    try testing.expectEqual(2, clipped.turn_lanes.len);
    const tunnel = leg.node[1].edge.?;
    try testing.expectEqualStrings("Rue Orient", tunnel.name[0].value);
    try testing.expectEqual(routing.api.trip.Alphabet.kIpa, tunnel.name[0].pronunciation.?.alphabet);
    try testing.expectEqualStrings("ʁy ɔʁjɑ̃", tunnel.name[0].pronunciation.?.value);
    try testing.expectEqualStrings("East Tunnel", tunnel.tunnel_name[0].value);
    try testing.expectEqual(10, tunnel.level_precision);
    try testing.expectEqual(@as(f32, 1.2), tunnel.levels[0].start);
    try testing.expectEqual(@as(f32, 1.2), leg.level_changes[0].level);
    try testing.expectEqual(1, tunnel.lane_connectivity.len);
    try testing.expectEqualStrings("2|1", tunnel.lane_connectivity[0].from_lanes);
    try testing.expectEqualStrings("1|2", tunnel.lane_connectivity[0].to_lanes);
    try testing.expectEqual(@as(f64, geometry.legs[0].edges[2].elapsed.secs), leg.node[3].cost.?.elapsed_cost.?.seconds);

    const parsed = try api.parseHttp(a, "/route", &.{},
        \\{"locations":[{"lat":52.1,"lon":5.1},{"lat":52.2,"lon":5.2}],"costing":"auto",
        \\ "filters":{"action":"include","attributes":["shape","edge.length","shape_attributes.length"]}}
    );
    try testing.expect(parsed == .ok);
    var bike_input = input;
    bike_input.travel = .{ .bicycle = .kMountain };
    const bike_leg = try tripleg.build(arena.allocator(), view, bike_input, .{});
    try testing.expectEqual(.kBicycle, bike_leg.node[0].edge.?.travel_mode);
    try testing.expectEqual(.kMountain, bike_leg.node[0].edge.?.bicycle_type);
    try testing.expectEqual(.kPedestrian, bike_leg.node[1].edge.?.travel_mode);
    try testing.expectEqual(.kFoot, bike_leg.node[1].edge.?.pedestrian_type);

    var narrowed = input;
    narrowed.attributes = try parsed.ok.tripAttributes(true, .none);
    var without_cold = view.*;
    without_cold.cold_data = null;
    const projected = try tripleg.build(arena.allocator(), &without_cold, narrowed, .{});
    try testing.expectEqual(0, projected.osm_changeset);
    try testing.expectEqual(0, projected.node[0].edge.?.name.len);
    try testing.expectEqual(0, projected.node[0].edge.?.speed_limit);
    try testing.expectEqual(0, projected.node[1].intersecting_edge.len);
    try testing.expectEqual(null, projected.node[0].cost);
    try testing.expectEqualStrings(leg.shape, projected.shape);
    try testing.expectEqual(geometry.legs[0].shape.len - 1, projected.shape_attributes.?.length.len);
    try testing.expectEqual(0, projected.shape_attributes.?.time.len);

    arena.rewind(saved);
    counting.resetCounts();
    for (0..4) |_| {
        const replay = try tripleg.build(arena.allocator(), view, input, .{});
        try testing.expectEqual(via_index, replay.location[1].correlation.?.leg_shape_index);
        arena.rewind(saved);
    }
    try testing.expectEqual(0, counting.calls());
    try testing.expectError(error.Cancelled, tripleg.build(arena.allocator(), view, input, .{ .deadline = .{ .at_ns = 0 } }));
}

// Ported from the edge walk and walk-or-snap cases in test/mapmatch.cc.
test "Gurka trace follows an exact shape and falls back after a geometric mismatch" {
    const match = routing.match;
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "primary" }};
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const fixture = try gurka.Map.init(storage.allocator(), try gurka.mapToCoordinates("A---B---C", 30), &.{
        .{ .label = "AB", .tags = road },
        .{ .label = "BC", .tags = road },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    var trace = [_]match.candidates.Measurement{
        .{ .point = fixture.findNode("A").?.location, .epoch_time = 0, .stop_type = .@"break" },
        .{ .point = fixture.findNode("B").?.location, .epoch_time = 8 },
        .{ .point = fixture.findNode("C").?.location, .epoch_time = 31, .stop_type = .@"break" },
    };
    const east = [_]format.EdgeId{
        try directedBetween(view, &fixture, "A", "B"),
        try directedBetween(view, &fixture, "B", "C"),
    };
    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    var finder = match.candidates.Finder.init(view, testing.allocator, .{});
    defer finder.deinit();
    const Router = match.routing.Router(RestrictionMotor);
    var router = try Router.init(testing.allocator, view, Router.default_scratch_bytes);
    defer router.deinit();
    const emission = try match.emission.Model.init(match.emission.Model.default_sigma_z);
    const transition = try match.transition.Model.init(.{});
    const kernel: RestrictionMotor = .{};
    const walked = try match.route.resolve(&arena, &finder, &router, kernel, &trace, emission, transition, .{ .shape_match = .edge_walk, .use_timestamps = true }, .{});
    try testing.expectEqual(@as(usize, 1), walked[0].legs.len);
    const leg = walked[0].legs[0];
    try testing.expectEqual(east.len, leg.segments.len);
    for (east, leg.segments) |edge, segment| try testing.expectEqual(edge, segment.edge);
    try testing.expectEqual(@as(f32, 8), leg.steps[0].elapsed.secs);
    try testing.expectEqual(@as(f32, 31), leg.steps[1].elapsed.secs);

    arena.reset();
    trace[1].point.lat += 0.0001;
    trace[1].epoch_time = 90;
    trace[2].epoch_time = 181;
    try testing.expectError(error.NoEdgeWalk, match.route.resolve(&arena, &finder, &router, kernel, &trace, emission, transition, .{ .shape_match = .edge_walk }, .{}));
    const snapped = try match.route.resolve(&arena, &finder, &router, kernel, &trace, emission, transition, .{ .shape_match = .walk_or_snap }, .{});
    try testing.expectEqual(@as(usize, 1), snapped[0].legs.len);
    try testing.expectEqual(east.len, snapped[0].segments.len);
    for (east, snapped[0].segments) |edge, segment| try testing.expectEqual(edge, segment.path.edge);
    try testing.expect(snapped[0].matches[1].distance > 1);
}

// Ported from Mapmatch.interpolation and test_discontinuity_on_same_edge.
test "Gurka trace splits interpolated breaks and preserves discontinuities on the same edge" {
    const match = routing.match;
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "primary" }};
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const fixture = try gurka.Map.init(storage.allocator(), try gurka.mapToCoordinates("A-------------------Z", 25), &.{
        .{ .label = "AZ", .tags = road },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    const a = fixture.findNode("A").?.location;
    const z = fixture.findNode("Z").?.location;
    const edge = try directedBetween(view, &fixture, "A", "Z");
    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    var finder = match.candidates.Finder.init(view, testing.allocator, .{});
    defer finder.deinit();
    const Router = match.routing.Router(RestrictionMotor);
    var router = try Router.init(testing.allocator, view, Router.default_scratch_bytes);
    defer router.deinit();
    const emission = try match.emission.Model.init(match.emission.Model.default_sigma_z);
    const transition = try match.transition.Model.init(.{});
    const kernel: RestrictionMotor = .{};
    const timed = [_]match.candidates.Measurement{
        .{ .point = a.pointAlongSegment(z, 0.1), .epoch_time = 10 },
        .{ .point = a.pointAlongSegment(z, 0.112), .epoch_time = 15, .stop_type = .@"break" },
        .{ .point = a.pointAlongSegment(z, 0.2), .epoch_time = 80 },
    };
    const interpolated = (try match.route.resolve(&arena, &finder, &router, kernel, &timed, emission, transition, .{ .shape_match = .map_snap, .use_timestamps = true }, .{}))[0];
    try testing.expectEqual(.interpolated, interpolated.matches[1].kind);
    try testing.expectEqual(@as(usize, 2), interpolated.legs.len);
    try testing.expectEqual(edge, interpolated.segments[0].path.edge);
    try testing.expectEqual(interpolated.segments[0].path.end, interpolated.segments[1].path.begin);
    try testing.expectEqual(@as(f32, 5), interpolated.legs[0].steps[0].elapsed.secs);
    try testing.expectEqual(@as(f32, 65), interpolated.legs[1].steps[0].elapsed.secs);

    arena.reset();
    const disjoint = [_]match.candidates.Measurement{
        .{ .point = a.pointAlongSegment(z, 0.1), .epoch_time = 0 },
        .{ .point = a.pointAlongSegment(z, 0.2), .epoch_time = 60 },
        .{ .point = .init(a.lng, a.lat + 0.2), .epoch_time = 120 },
        .{ .point = a.pointAlongSegment(z, 0.7), .epoch_time = 180 },
        .{ .point = a.pointAlongSegment(z, 0.8), .epoch_time = 280 },
    };
    const broken = (try match.route.resolve(&arena, &finder, &router, kernel, &disjoint, emission, transition, .{ .shape_match = .map_snap, .use_timestamps = true }, .{}))[0];
    try testing.expectEqual(.unmatched, broken.matches[2].kind);
    try testing.expectEqual(@as(usize, 2), broken.legs.len);
    try testing.expectEqual(edge, broken.segments[0].path.edge);
    try testing.expectEqual(edge, broken.segments[1].path.edge);
    try testing.expect(broken.segments[0].discontinuity);
    try testing.expect(broken.matches[1].begins_discontinuity);
    try testing.expect(broken.matches[3].ends_discontinuity);
    for (broken.legs) |part| try testing.expectApproxEqAbs(part.steps[0].length_m, part.steps[0].elapsed.secs, 0.0001);
}

// Ported from Mapmatch.test_loop_matching_walk_or_snap.
test "Gurka exact trace revisits the same intersection later in the shape" {
    const match = routing.match;
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "primary" }};
    const oneway: gurka.Tags = &.{ .{ .key = "highway", .value = "primary" }, .{ .key = "oneway", .value = "yes" } };
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const fixture = try gurka.Map.init(storage.allocator(), try gurka.mapToCoordinates(
        \\A---B---C
        \\    |   |
        \\    D---E
    , 30), &.{
        .{ .label = "AB", .tags = road },
        .{ .label = "BC", .tags = oneway },
        .{ .label = "CE", .tags = oneway },
        .{ .label = "ED", .tags = oneway },
        .{ .label = "DB", .tags = oneway },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    var finder = match.candidates.Finder.init(view, testing.allocator, .{});
    defer finder.deinit();
    const Router = match.routing.Router(RestrictionMotor);
    var router = try Router.init(testing.allocator, view, Router.default_scratch_bytes);
    defer router.deinit();
    const emission = try match.emission.Model.init(match.emission.Model.default_sigma_z);
    const transition = try match.transition.Model.init(.{});
    const kernel: RestrictionMotor = .{};
    const points = [_][]const u8{ "A", "B", "C", "E", "D", "B", "A" };
    var trace: [points.len]match.candidates.Measurement = undefined;
    for (&trace, points) |*sample, point| sample.* = .{ .point = fixture.findNode(point).?.location };
    try testing.expectError(error.MissingTraceTimestamps, match.route.resolve(&arena, &finder, &router, kernel, &trace, emission, transition, .{ .use_timestamps = true }, .{}));
    const result = (try match.route.resolve(&arena, &finder, &router, kernel, &trace, emission, transition, .{ .shape_match = .edge_walk }, .{}))[0];
    try testing.expectEqual(points.len - 1, result.segments.len);
    for (result.segments, points[0 .. points.len - 1], points[1..]) |segment, from, to| {
        try testing.expectEqual(try directedBetween(view, &fixture, from, to), segment.path.edge);
    }
}

// Ported from test/gurka/test_trace_attributes.cc (Valhalla 3.9.3).
test "Gurka trace attributes filters edge and match fields in JSON and PBF" {
    const http = routing.server.http;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("A----B----C", 10), &.{
        .{ .label = "AB", .tags = &.{
            .{ .key = "highway", .value = "primary" },
            .{ .key = "name", .value = "Main Street" },
            .{ .key = "shoulder", .value = "both" },
        } },
        .{ .label = "BC", .tags = &.{
            .{ .key = "highway", .value = "primary" },
            .{ .key = "name", .value = "High Street" },
        } },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const start = fixture.findNode("A").?.location;
    const middle = fixture.findNode("B").?.location;
    const end = fixture.findNode("C").?.location;
    const measurements = [_]routing.geo.PointLL{ start.midpoint(middle), middle, middle.midpoint(end) };
    var body: std.ArrayList(u8) = .empty;
    var svc: routing.api.service.Service = .{ .graph = &built.bundle.view };
    svc.register(.trace_attributes, routing.api.trace_attributes_action.handle);

    var counting = routing.infra.arena.CountingAllocator.init(testing.allocator);
    var arena = routing.infra.arena.Arena.init(counting.allocator(), .{});
    defer arena.deinit();
    var workspace = routing.infra.arena.Arena.init(counting.allocator(), .{});
    defer workspace.deinit();
    var ctx: http.Ctx = .{ .worker_id = 0, .arena = &arena, .scratch = &workspace, .deadline = .none };
    var req: http.Request = .{
        .method = .POST,
        .target = "/trace_attributes",
        .path = "/trace_attributes",
        .query = &.{},
        .headers = &.{},
        .body = "",
        .keep_alive = false,
    };

    const variants = [_]struct { format: []const u8, filters: []const u8 }{
        .{ .format = "json", .filters = "" },
        .{ .format = "osrm", .filters =
        \\,"filters":{"action":"include","attributes":["edge.shoulder","edge.names","matched.type"]}
        },
        .{ .format = "json", .filters =
        \\,"filters":{"action":"exclude","attributes":["edge.names","matched.distance_along_edge"]}
        },
        .{ .format = "pbf", .filters =
        \\,"best_paths":2,"filters":{"action":"include","attributes":["matched.distance_from_trace_point"]}
        },
    };
    for (variants, 0..) |variant, i| {
        body.clearRetainingCapacity();
        try body.print(a, "{{\"shape_match\":\"map_snap\",\"costing\":\"bicycle\",\"format\":\"{s}\",\"shape\":[", .{variant.format});
        for (measurements, 0..) |location, j| {
            if (j != 0) try body.append(a, ',');
            try body.print(a, "{{\"lat\":{d},\"lon\":{d}}}", .{ location.lat + 0.00002, location.lng });
        }
        try body.print(a, "]{s}}}", .{variant.filters});
        req.body = body.items;
        arena.reset();
        workspace.reset();
        var res: http.Response = .{ .gpa = arena.allocator() };
        svc.handle(&ctx, &req, &res);
        try testing.expectEqual(200, res.status);
        if (i == 3) {
            try testing.expectEqualStrings("application/x-protobuf", res.content_type);
            const api = try routing.api.proto.Api.decode(res.body.items, ctx.deadline);
            const info = (try api.get("info", ctx.deadline)).?;
            var warnings = try info.get("warnings", ctx.deadline);
            const warning = (try warnings.next(ctx.deadline)).?;
            try testing.expectEqual(103, try warning.get("code", ctx.deadline));
            const trip = (try api.get("trip", ctx.deadline)).?;
            var routes = try trip.get("routes", ctx.deadline);
            const route = (try routes.next(ctx.deadline)).?;
            var leg_list = try route.get("legs", ctx.deadline);
            const leg = (try leg_list.next(ctx.deadline)).?;
            var location_list = try leg.get("location", ctx.deadline);
            const origin = (try location_list.next(ctx.deadline)).?;
            const correlation = (try origin.get("correlation", ctx.deadline)).?;
            var path_edges = try correlation.get("edges", ctx.deadline);
            try testing.expect((try path_edges.next(ctx.deadline)) != null);
            var points = try route.get("matched_points", ctx.deadline);
            for (measurements) |_| {
                const point = (try points.next(ctx.deadline)).?;
                try testing.expectApproxEqAbs(2.22, (try point.get("distance_from_trace_point", ctx.deadline)).?, 0.05);
                try testing.expectEqual(null, try point.get("latlng", ctx.deadline));
            }
            try testing.expectEqual(null, try points.next(ctx.deadline));
            continue;
        }
        const result = (try std.json.parseFromSliceLeaky(std.json.Value, res.gpa, res.body.items, .{})).object;
        const edges = result.get("edges").?.array.items;
        const points = result.get("matched_points").?.array.items;
        try testing.expectEqual(2, edges.len);
        try testing.expectEqual(3, points.len);
        try testing.expectEqual(true, edges[0].object.get("shoulder").?.bool);
        try testing.expectEqual(false, edges[1].object.get("shoulder").?.bool);
        if (i == 0) {
            try testing.expectEqual(0, points[0].object.get("edge_index").?.integer);
            try testing.expectEqual(1, points[2].object.get("edge_index").?.integer);
        } else if (i == 1) {
            try testing.expectEqualStrings("Main Street", edges[0].object.get("names").?.array.items[0].string);
            try testing.expectEqual(null, edges[0].object.get("way_id"));
            try testing.expectEqual(null, points[0].object.get("edge_index"));
        } else {
            try testing.expectEqual(null, edges[0].object.get("names"));
            try testing.expectEqual(null, points[0].object.get("distance_along_edge"));
        }
    }

    counting.resetCounts();
    for (0..8) |_| {
        arena.reset();
        workspace.reset();
        var res: http.Response = .{ .gpa = arena.allocator() };
        svc.handle(&ctx, &req, &res);
        try testing.expectEqual(200, res.status);
    }
    try testing.expectEqual(0, counting.calls());
}

test "Gurka route endpoint serves street costings without directions" {
    const http = routing.server.http;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("A----B----C", 100), &.{
        .{ .label = "AB", .tags = &.{.{ .key = "highway", .value = "primary" }} },
        .{ .label = "BC", .tags = &.{.{ .key = "highway", .value = "primary" }} },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    var svc: routing.api.service.Service = .{ .graph = &built.bundle.view };
    svc.register(.route, routing.api.street_route.handle);

    var counting = routing.infra.arena.CountingAllocator.init(testing.allocator);
    var arena = routing.infra.arena.Arena.init(counting.allocator(), .{});
    defer arena.deinit();
    var workspace = routing.infra.arena.Arena.init(counting.allocator(), .{});
    defer workspace.deinit();
    var ctx: http.Ctx = .{ .worker_id = 0, .arena = &arena, .scratch = &workspace, .deadline = .none };
    var req: http.Request = .{
        .method = .POST,
        .target = "/route",
        .path = "/route",
        .query = &.{},
        .headers = &.{},
        .body = "",
        .keep_alive = false,
    };
    const points = [_]routing.geo.PointLL{
        fixture.findNode("A").?.location,
        fixture.findNode("B").?.location,
        fixture.findNode("C").?.location,
    };
    const Case = struct { costing: []const u8, stops: usize, extra: []const u8 = "", status: u16 = 200, code: i64 = 0 };
    const cases = [_]Case{
        .{ .costing = "auto", .stops = 0, .status = 400, .code = 110 },
        .{ .costing = "auto", .stops = 1, .status = 400, .code = 120 },
        .{ .costing = "multimodal", .stops = 3, .status = 501, .code = 107 },
        // Without stations there is only the walk.
        .{ .costing = "bikeshare", .stops = 3 },
        .{ .costing = "auto", .stops = 3, .extra = ",\"costing_options\":{\"auto\":{\"exclude_tolls\":true}}" },
        .{ .costing = "bus", .stops = 3 },
        .{ .costing = "taxi", .stops = 3 },
        .{ .costing = "truck", .stops = 3 },
        .{ .costing = "motorcycle", .stops = 3 },
        .{ .costing = "motor_scooter", .stops = 3 },
        .{ .costing = "bicycle", .stops = 3 },
        .{ .costing = "pedestrian", .stops = 3 },
    };
    var body: std.ArrayList(u8) = .empty;
    for (cases) |case| {
        body.clearRetainingCapacity();
        try body.print(a, "{{\"id\":\"trip\",\"directions_type\":\"none\",\"costing\":\"{s}\"{s},\"locations\":[", .{ case.costing, case.extra });
        for (points[0..case.stops], 0..) |point, i| {
            if (i != 0) try body.append(a, ',');
            try body.print(a, "{{\"lat\":{d},\"lon\":{d}}}", .{ point.lat, point.lng });
        }
        try body.appendSlice(a, "]}");
        req.body = body.items;
        arena.reset();
        workspace.reset();
        var res: http.Response = .{ .gpa = arena.allocator() };
        svc.handle(&ctx, &req, &res);
        try testing.expectEqual(case.status, res.status);
        const root = (try std.json.parseFromSliceLeaky(std.json.Value, a, res.body.items, .{})).object;
        if (case.code != 0) {
            try testing.expectEqual(case.code, root.get("error_code").?.integer);
            continue;
        }
        try testing.expectEqualStrings("trip", root.get("id").?.string);
        const trip = root.get("trip").?.object;
        try testing.expectEqual(0, trip.get("status").?.integer);
        const stops = trip.get("locations").?.array.items;
        try testing.expectEqual(points.len, stops.len);
        for (stops, 0..) |stop, i| try testing.expectEqual(@as(i64, @intCast(i)), stop.object.get("original_index").?.integer);
        const trip_legs = trip.get("legs").?.array.items;
        try testing.expectEqual(points.len - 1, trip_legs.len);
        for (trip_legs, points[0 .. points.len - 1], points[1..]) |leg, from, to| {
            try testing.expect(leg.object.get("shape").?.string.len > 0);
            try testing.expectEqual(null, leg.object.get("maneuvers"));
            const length = leg.object.get("summary").?.object.get("length").?.float;
            try testing.expectApproxEqAbs(from.distance(to) / 1000, length, 0.005);
        }
        const summary = trip.get("summary").?.object;
        try testing.expectApproxEqAbs(points[0].distance(points[2]) / 1000, summary.get("length").?.float, 0.01);
        try testing.expect(summary.get("time").?.float > 0);
        const warnings = trip.get("warnings");
        if (case.extra.len == 0) {
            try testing.expectEqual(null, warnings);
        } else {
            try testing.expectEqual(208, warnings.?.array.items[0].object.get("code").?.integer);
        }
    }

    counting.resetCounts();
    for (0..8) |_| {
        arena.reset();
        workspace.reset();
        var res: http.Response = .{ .gpa = arena.allocator() };
        svc.handle(&ctx, &req, &res);
        try testing.expectEqual(200, res.status);
    }
    try testing.expectEqual(0, counting.calls());
}

test "Gurka route endpoint writes turn-by-turn directions" {
    const http = routing.server.http;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates(
        \\A----B----D
        \\     |
        \\     |
        \\     C
    , 100), &.{
        .{ .label = "AB", .tags = &.{ .{ .key = "highway", .value = "primary" }, .{ .key = "name", .value = "Main Street" } } },
        .{ .label = "BD", .tags = &.{ .{ .key = "highway", .value = "primary" }, .{ .key = "name", .value = "Main Street" } } },
        .{ .label = "BC", .tags = &.{ .{ .key = "highway", .value = "primary" }, .{ .key = "name", .value = "Mill Road" } } },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    var svc: routing.api.service.Service = .{ .graph = &built.bundle.view };
    svc.register(.route, routing.api.street_route.handle);
    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    var workspace = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer workspace.deinit();
    var ctx: http.Ctx = .{ .worker_id = 0, .arena = &arena, .scratch = &workspace, .deadline = .none };
    const from = fixture.findNode("A").?.location;
    const to = fixture.findNode("C").?.location;
    const variants = [_]struct { costing: []const u8, extra: []const u8, mode: []const u8, kind: []const u8, turn: []const u8 }{
        .{ .costing = "auto", .extra = "", .mode = "drive", .kind = "car", .turn = "Turn right onto Mill Road." },
        .{ .costing = "truck", .extra = ",\"language\":\"de-DE\"", .mode = "drive", .kind = "truck", .turn = "Rechts auf Mill Road abbiegen." },
        .{ .costing = "pedestrian", .extra = ",\"directions_type\":\"maneuvers\"", .mode = "pedestrian", .kind = "foot", .turn = "" },
        .{ .costing = "bicycle", .extra = ",\"units\":\"miles\"", .mode = "bicycle", .kind = "hybrid", .turn = "Turn right onto Mill Road." },
    };
    for (variants) |variant| {
        arena.reset();
        workspace.reset();
        var body: std.ArrayList(u8) = .empty;
        try body.print(a, "{{\"costing\":\"{s}\"{s},\"admin_crossings\":true,\"turn_lanes\":true,\"locations\":[{{\"lat\":{d},\"lon\":{d}}},{{\"lat\":{d},\"lon\":{d}}}]}}", .{ variant.costing, variant.extra, from.lat, from.lng, to.lat, to.lng });
        const req: http.Request = .{
            .method = .POST,
            .target = "/route",
            .path = "/route",
            .query = &.{},
            .headers = &.{},
            .body = body.items,
            .keep_alive = false,
        };
        var res: http.Response = .{ .gpa = arena.allocator() };
        svc.handle(&ctx, &req, &res);
        try testing.expectEqual(200, res.status);
        const trip = (try std.json.parseFromSliceLeaky(std.json.Value, a, res.body.items, .{})).object.get("trip").?.object;
        const leg = trip.get("legs").?.array.items[0].object;
        const list = leg.get("maneuvers").?.array.items;
        try testing.expectEqual(3, list.len);
        var time: f64 = 0;
        for (list, 0..) |item, i| {
            const maneuver = item.object;
            try testing.expectEqualStrings(variant.mode, maneuver.get("travel_mode").?.string);
            try testing.expectEqualStrings(variant.kind, maneuver.get("travel_type").?.string);
            try testing.expectEqual(i == 0, maneuver.get("bearing_before") == null);
            try testing.expectEqual(i == 2, maneuver.get("bearing_after") == null);
            time += maneuver.get("time").?.float;
        }
        const turn = list[1].object;
        try testing.expectEqual(10, turn.get("type").?.integer);
        try testing.expectEqualStrings(variant.turn, turn.get("instruction").?.string);
        try testing.expectEqualStrings("Mill Road", turn.get("street_names").?.array.items[0].string);
        try testing.expectApproxEqAbs(180, @as(f64, @floatFromInt(turn.get("bearing_after").?.integer)), 1);
        const summary = leg.get("summary").?.object;
        try testing.expectApproxEqAbs(summary.get("time").?.float, time, 0.01);
        try testing.expect(summary.get("admins") != null);
    }
}

test "Gurka historical traffic learns an interior edge and publishes an anonymous overlay" {
    const history = routing.traffic.history;
    const a = testing.allocator;
    var storage: std.heap.ArenaAllocator = .init(a);
    defer storage.deinit();
    const raw = storage.allocator();
    const road: gurka.Tags = &.{
        .{ .key = "highway", .value = "primary" },
        .{ .key = "maxspeed", .value = "40" },
    };
    const layout = try gurka.mapToCoordinates("A----B----C----D", 20);
    const fixture = try gurka.Map.init(raw, layout, &.{
        .{ .label = "AB", .tags = road },
        .{ .label = "BC", .tags = road },
        .{ .label = "CD", .tags = road },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;

    const ids = [_]format.EdgeId{
        try directedBetween(view, &fixture, "A", "B"),
        try directedBetween(view, &fixture, "B", "C"),
        try directedBetween(view, &fixture, "C", "D"),
    };
    const labels = [_][]const u8{ "A", "B", "C", "D" };
    const start_time: f64 = 1_767_484_800;
    var input: std.ArrayList(u8) = .empty;
    const ground_truth: f64 = 40;
    for ([_]f64{ ground_truth, ground_truth, ground_truth, ground_truth, 110 }) |interior_speed| {
        var instant = start_time;
        try input.appendSlice(raw, "{\"id\":\"discarded\",\"shape\":[");
        for (labels, 0..) |label, i| {
            if (i != 0) {
                const hot = try view.edge(ids[i - 1]);
                const speed = if (i == 2) interior_speed else ground_truth;
                instant += @as(f64, @floatFromInt(hot.geom.len_m)) * 3.6 / speed;
                try input.append(raw, ',');
            }
            const p = fixture.findNode(label).?.location;
            try input.print(raw, "{{\"lat\":{d},\"lon\":{d},\"time\":{d}}}", .{ p.lat, p.lng, instant });
        }
        try input.appendSlice(raw, "]}\n");
    }
    try input.appendSlice(raw, "{\"id\":\"ignored\",\"shape\":[null]}\n");
    const batch = try routing.traffic.history_trace.collect(a, view, input.items, 3, .none);
    defer batch.deinit(a);
    const serial = try routing.traffic.history_trace.collect(a, view, input.items, 1, .none);
    defer serial.deinit(a);
    try testing.expectEqualDeep(serial.report, batch.report);
    try testing.expectEqualSlices(history.Sample, serial.samples, batch.samples);
    try testing.expectEqual(6, batch.report.traces);
    try testing.expectEqual(1, batch.report.malformed_traces);
    try testing.expectEqual(5, batch.report.contributing_traces);
    try testing.expectEqual(5, batch.samples.len);
    var outliers: usize = 0;
    for (batch.samples) |sample| {
        try testing.expectEqual(ids[1], sample.edge);
        if (sample.kph > 100) {
            outliers += 1;
            try testing.expectApproxEqAbs(110, sample.kph, 0.01);
        } else {
            try testing.expectApproxEqAbs(ground_truth, sample.kph, 0.01);
        }
    }
    try testing.expectEqual(1, outliers);
    const fit = try history.fit(a, view, batch.samples, 3, .none);
    defer fit.deinit(a);
    try testing.expectEqual(1, fit.profiles.len);
    try testing.expectEqual(ids[1], fit.profiles[0].edge);
    const primary = fit.coverage[@backingInt(graph.constants.RoadClass.primary)];
    try testing.expectEqual(1, primary.supported_buckets);
    try testing.expectEqual(4, primary.retained_samples);

    const dir = try built.root.child("bundle");
    defer dir.close();
    defer dir.deleteFile(routing.traffic.predicted.filename) catch {};
    const applied = try routing.traffic.predicted_ingest.applyGenerated(a, dir, view.dataset_uuid, @intCast(view.edges.len), fit.profiles, .none);
    try testing.expectEqual(1, applied.edges_with_profiles);
    const reader = (try routing.traffic.predicted.Reader.open(dir, view.dataset_uuid, view.edges.len, .none)).?;
    defer reader.close();
    try testing.expect(reader.view.entry(ids[0]) == null);
    try testing.expect(reader.view.entry(ids[2]) == null);
    const observed = reader.view.speed(ids[1], @as(u64, batch.samples[0].bucket) * routing.traffic.predicted_codec.bucket_seconds).?;
    try testing.expectApproxEqAbs(ground_truth, observed, ground_truth * 0.05);

    // Verify actual DCT round-trip errors on a full synthetic weekly pattern.
    const codec = routing.traffic.predicted_codec;
    const full = try a.alloc(history.Sample, codec.bucket_count * 6);
    defer a.free(full);
    const perturbation = [_]f32{ -0.8, -0.4, 0, 0.4, 0.8, 0 };
    var expected: [codec.bucket_count]f32 = undefined;
    for (&expected, 0..) |*target, bucket| {
        const phase: f32 = @as(f32, @floatFromInt(bucket)) * (@as(f32, 2 * std.math.pi) / codec.bucket_count);
        target.* = 45 + 8 * @cos(7 * phase) + 3 * @sin(phase);
        for (full[bucket * 6 ..][0..6], perturbation, 0..) |*sample, noise, i| {
            sample.* = .{ .edge = ids[1], .bucket = @intCast(bucket), .kph = if (i == 5) 115 else target.* + noise };
        }
    }
    const full_fit = try history.fit(a, view, full, 5, .none);
    defer full_fit.deinit(a);
    try testing.expectEqual(1, full_fit.profiles.len);
    try testing.expectEqual(codec.bucket_count, full_fit.coverage[@backingInt(graph.constants.RoadClass.primary)].supported_buckets);
    const decode = try codec.Codec.init(.none);
    const profile = codec.StoredProfile.init(full_fit.profiles[0].coefficients);
    for (expected, 0..) |target, bucket|
        try testing.expectApproxEqAbs(target, decode.decodeBucket(&profile, @intCast(bucket)), 0.05 * target);
}

// Ported from test/gurka/test_linear_feature_factors.cc (Valhalla 3.9.3).
test "Gurka linear features resolve directed cuts and price search and recost identically" {
    const linear = routing.snap.linear;
    const endpoints = routing.search.endpoints;
    const Recost = routing.search.legs.Recost;
    const auto = routing.costing.auto;
    const Kernel = routing.match.kernel.Motor(auto);
    const point = routing.geo.PointLL;
    var storage = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer storage.deinit();
    var workspace = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer workspace.deinit();
    const a = storage.allocator();
    const fixture = try @import("examples.zig").accessRegions(a);
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const view = &built.bundle.view;
    const ab = try directedBetween(view, &fixture, "A", "B");

    const parsed = try routing.api.request.parseHttp(a, "/route", &.{},
        \\{"costing":"auto","linear_cost_factors":[{"type":"Feature","geometry":{
        \\"type":"LineString","coordinates":[[0.0008983120447446023,0],[0.002694936134233807,0]]},
        \\"properties":{"factor":0.5}}]}
    );
    const features = parsed.ok.linear_cost_factors;
    const resolved = (try linear.resolve(view, a, &workspace, features, .{}, .{})).ok;
    try testing.expectEqualStrings("", resolved.failed);
    const range = resolved.costs.get(ab).?.ranges.items[0];
    try testing.expectApproxEqAbs(0.25, range.begin, 1e-4);
    try testing.expectApproxEqAbs(0.75, range.end, 1e-4);
    try testing.expectEqual(@as(f64, 0.5), range.factor);
    try testing.expectEqual(@as(?*const routing.costing.linear.Edge, null), resolved.costs.get(try view.oppEdge(ab)));
    try testing.expectApproxEqAbs(0.5, resolved.costs.floor, 1e-6);

    var warnings: std.ArrayList(routing.costing.base.Warning) = .empty;
    const raw = try auto.parse(a, .auto, .null, &warnings, .none);
    const profile = try auto.Model.canonicalize(raw);
    const classes = view.classes.?;
    const tables = try routing.costing.compiled.compileInto(auto.Model, profile, classes, try a.alloc(f32, classes.len), .none);
    const baseline: Kernel = .{ .profile = &profile, .tables = &tables, .arena = a, .control = .{} };
    var kernel = baseline;
    kernel.features = &resolved.costs;
    var engine = try search.Search(Kernel, routing.search.queue.Heap).init(testing.allocator, view);
    defer engine.deinit();

    // Valhalla 3.9.3 reports -25% of the baseline on this cut.
    // The actual overlap is 75% of the cut, so the result is 62.5%.
    const plain = try baseline.edgeCost(view, ab, try view.edge(ab), .forward);
    for ([_]search.Direction{ .forward, .reverse }) |direction| {
        const begin: endpoints.Candidate = .{ .edge = ab, .fraction = 0.2, .score = 0, .begin_node = false, .end_node = false };
        const end: endpoints.Candidate = .{ .edge = ab, .fraction = 0.4, .score = 0, .begin_node = false, .end_node = false };
        const starts = if (direction == .forward) &.{begin} else &.{end};
        const targets = try endpoints.Targets.init(a, if (direction == .forward) &.{end} else &.{begin}, direction, .{});
        const result = try engine.runPartial(&workspace, kernel, .{ .direction = direction, .starts = starts, .targets = &targets }, search.Zero{}, .{});
        const result_cut = result.best().cut(result.cuts);
        try testing.expectApproxEqAbs(plain.cost * 0.125, result.best().cost, 1e-4);
        try testing.expectApproxEqAbs(plain.secs * 0.125, result.best().secs, 1e-4);
        const path: []const endpoints.Segment = &.{.{ .edge = ab, .begin = result_cut.begin, .end = result_cut.end }};
        const priced = switch (direction) {
            .forward => try Recost.walk(view, kernel, path, null, .forward, .{}),
            .reverse => try Recost.walk(view, kernel, path, null, .reverse, .{}),
        };
        try testing.expectApproxEqAbs(priced.cost, result.best().cost, 1e-4);
        try testing.expectApproxEqAbs(priced.secs, result.best().secs, 1e-4);
        workspace.reset();
    }

    // Encoded polyline6, a tiny sliver before the first vertex, and the
    // configured floor on a line that spans more than one path edge.
    const b = fixture.findNode("B").?.location;
    const c = fixture.findNode("C").?.location;
    const near_b: point = .init(b.lng - 0.000004, b.lat);
    var encoded: [84]u8 = undefined;
    const n = try routing.geo.polyline.encode(.polyline, 6, &.{ near_b, b, c }, &encoded);
    const body = try std.fmt.allocPrint(a, "{{\"linear_cost_factors\":[{{\"shape\":{f},\"factor\":0.25,\"allow_types\":[\"ignored\",\"all\"]}}]}}", .{std.json.fmt(encoded[0..n], .{})});
    const encoded_features = (try routing.api.request.parseHttp(a, "/route", &.{}, body)).ok.linear_cost_factors;
    const spanning = (try linear.resolve(view, a, &workspace, encoded_features, .{ .min_factor = 0.6 }, .{})).ok;
    const bc = try directedBetween(view, &fixture, "B", "C");
    try testing.expectEqualStrings("", spanning.failed);
    try testing.expect(spanning.costs.allows(bc));
    try testing.expect(!spanning.costs.allows(ab));
    try testing.expectApproxEqAbs(0.6, spanning.costs.get(bc).?.full, 1e-6);

    const exclude = (try linear.resolve(view, a, &workspace, &.{.{ .points = features[0].points, .factor = 0, .allow = true }}, .{}, .{})).ok;
    try testing.expectEqual(1, exclude.costs.exclusions.items.len);
    try testing.expectApproxEqAbs(0.25, exclude.costs.exclusionAt(ab).?, 1e-4);
    try testing.expect(!exclude.costs.allows(ab));
    kernel.features = &exclude.costs;
    const from = try at(view, fixture.findNode("A").?.location.toFixed());
    const to = try at(view, b.toFixed());
    try testing.expectError(error.NoPath, engine.run(&workspace, kernel, .{ .origin = from, .destination = to }, search.Zero{}, .{}));
    workspace.reset();
    const cd = try directedBetween(view, &fixture, "C", "D");
    const d = fixture.findNode("D").?.location;
    const permission = (try linear.resolve(view, a, &workspace, &.{.{ .points = &.{ c, d }, .allow = true }}, .{}, .{})).ok;
    try testing.expectEqualStrings("", permission.failed);
    try testing.expect(permission.costs.allows(cd));
    try testing.expectEqual(@as(f32, 0), permission.costs.floor);
    var permissive_options = raw;
    permissive_options.may_allow_edges = true;
    const permissive_profile = try auto.Model.canonicalize(permissive_options);
    const permissive_tables = try routing.costing.compiled.compileInto(auto.Model, permissive_profile, classes, try a.alloc(f32, classes.len), .none);
    kernel = .{ .profile = &permissive_profile, .tables = &permissive_tables, .arena = a, .control = .{}, .features = &permission.costs };
    const private_from = try at(view, c.toFixed());
    const private_to = try at(view, d.toFixed());
    const thru = try engine.run(&workspace, kernel, .{ .origin = private_from, .destination = private_to }, search.Zero{}, .{});
    try testing.expectEqual(cd, thru.best().edgeId());
    const recosted = try Recost.walk(view, kernel, &.{.{ .edge = cd, .begin = 0, .end = 1 }}, null, .forward, .{ .ignore_access = false });
    try testing.expectApproxEqAbs(recosted.cost, thru.best().cost, 1e-4);

    workspace.reset();
    const de = try directedBetween(view, &fixture, "D", "E");
    const ef = try directedBetween(view, &fixture, "E", "F");
    const e = fixture.findNode("E").?.location;
    const f = fixture.findNode("F").?.location;
    const span = (try linear.resolve(view, a, &workspace, &.{
        .{ .points = &.{ d.midpoint(e), e, e.midpoint(f) }, .factor = 0.5 },
        .{ .points = &.{ d, e }, .factor = 2 },
    }, .{ .min_factor = 0.001 }, .{})).ok;
    try testing.expectEqualStrings("", span.failed);
    try testing.expectApproxEqAbs(1.75, span.costs.get(de).?.full, 1e-4);
    kernel = baseline;
    kernel.features = &span.costs;
    const begin: endpoints.Candidate = .{ .edge = de, .fraction = 0.2, .score = 0, .begin_node = false, .end_node = false };
    const end: endpoints.Candidate = .{ .edge = ef, .fraction = 0.4, .score = 0, .begin_node = false, .end_node = false };
    for ([_]search.Direction{ .forward, .reverse }) |direction| {
        const rank_begin: endpoints.Ranked = .{ .all = &.{begin}, .preferred_count = 1, .ignored_filter = false };
        const rank_end: endpoints.Ranked = .{ .all = &.{end}, .preferred_count = 1, .ignored_filter = false };
        const result = try endpoints.routeRanked(&engine, &workspace, kernel, rank_begin, rank_end, .{ .direction = direction, .costing = .auto }, search.Zero{}, .{});
        const path = result.segments;
        try testing.expectEqual(2, path.len);
        try testing.expectEqual(de, path[0].edge);
        try testing.expectEqual(ef, path[1].edge);
        const priced = switch (direction) {
            .forward => try Recost.walk(view, kernel, path, null, .forward, .{}),
            .reverse => try Recost.walk(view, kernel, path, null, .reverse, .{}),
        };
        try testing.expectApproxEqAbs(priced.cost, result.cost, 1e-4);
        try testing.expectApproxEqAbs(priced.secs, result.secs, 1e-4);
        workspace.reset();
    }

    const empty = try routing.api.request.parseHttp(a, "/route", &.{}, "{\"linear_cost_factors\":[{\"shape\":\"\"}]}");
    try testing.expectEqual(@as(u16, 173), empty.failure.code);
    try testing.expectEqualStrings("feature coordinates are empty", empty.failure.extra);
    const wrong_type = try routing.api.request.parseHttp(a, "/route", &.{}, "{\"linear_cost_factors\":2}");
    try testing.expectEqualSlices(u16, &.{212}, wrong_type.ok.warnings.items);
    const missing = try linear.resolve(view, a, &workspace, &.{.{ .points = &.{ b, .init(9, 9) } }}, .{}, .{});
    try testing.expectEqual(@as(u16, 173), missing.failure.code);
    const failed = (try linear.resolve(view, a, &workspace, &.{.{ .points = &.{b} }}, .{}, .{})).ok;
    try testing.expectEqualStrings("0", failed.failed);
    try testing.expectEqual(@as(u16, 234), (try linear.resolve(view, a, &workspace, &.{.{ .points = &.{ b, c, d }, .factor = 2 }}, .{ .max_edges = 0 }, .{})).failure.code);
}

/// A grid of residential streets, optionally with a hub of `spokes` dead ends
/// joined to one grid corner, so the hub splits into alias nodes.
fn gridDataset(a: std.mem.Allocator, width: usize, height: usize, spokes: usize) !gurka.Dataset {
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
    var nodes: std.ArrayList(gurka.OsmNode) = .empty;
    var ways: std.ArrayList(gurka.OsmWay) = .empty;
    for (0..height) |y| for (0..width) |x| {
        // Uneven spacing keeps every coordinate distinct and the cuts unambiguous.
        const lng = 9.6 + @as(f64, @floatFromInt(x)) * 0.002 + @as(f64, @floatFromInt(y)) * 0.0001;
        const lat = 47.1 + @as(f64, @floatFromInt(y)) * 0.0017;
        try nodes.append(a, .{ .id = @intCast(1 + y * width + x), .label = "", .location = .{ .lat = lat, .lng = lng }, .tags = &.{} });
    };
    const link = struct {
        fn add(list: *std.ArrayList(gurka.OsmWay), alloc: std.mem.Allocator, from: i64, to: i64, tags: gurka.Tags) !void {
            try list.append(alloc, .{ .id = @intCast(list.items.len + 1), .label = "", .refs = try alloc.dupe(i64, &.{ from, to }), .tags = tags });
        }
    }.add;
    for (0..height) |y| for (0..width) |x| {
        const id: i64 = @intCast(1 + y * width + x);
        if (x + 1 < width) try link(&ways, a, id, id + 1, road);
        if (y + 1 < height) try link(&ways, a, id, id + @as(i64, @intCast(width)), road);
    };
    if (spokes != 0) {
        const hub: i64 = @intCast(width * height + 1);
        try nodes.append(a, .{ .id = hub, .label = "", .location = .{ .lat = 47.09, .lng = 9.59 }, .tags = &.{} });
        try link(&ways, a, hub, 1, road);
        for (0..spokes) |i| {
            const id: i64 = hub + 1 + @as(i64, @intCast(i));
            const angle = @as(f64, @floatFromInt(i)) * 0.15;
            try nodes.append(a, .{ .id = id, .label = "", .location = .{ .lat = 47.09 - 0.0006 * @cos(angle), .lng = 9.59 - 0.0006 * @sin(angle) }, .tags = &.{} });
            try link(&ways, a, hub, id, road);
        }
    }
    return .{ .nodes = nodes.items, .ways = ways.items, .relations = &.{} };
}

test "nested-dissection bundles store each cell as one contiguous ID range" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const dataset = try gridDataset(arena.allocator(), 9, 8, 40);
    const nested: build.order.Ordering = .{ .kind = .nested_dissection, .leaf_edges = 24 };
    var single = try Built.assembleWithOptions(dataset, .{ .scratch_dir = "", .workers = 1, .ordering = nested });
    defer single.deinit();
    var parallel = try Built.assembleWithOptions(dataset, .{ .scratch_dir = "", .workers = 8, .ordering = nested });
    defer parallel.deinit();
    const view = &single.bundle.view;
    try checkOpposites(view, view.edges.len);
    try testing.expectEqual(format.OrderingKind.nested_dissection, view.metadata.?[0].ordering().?);
    try testing.expect(single.stats.split_nodes == 1 and single.stats.connectors >= 1);

    // Every section is identical with one and eight workers.
    for (std.enums.values(format.SectionKind)) |kind| {
        const one = view.header(kind);
        const eight = parallel.bundle.view.header(kind);
        try testing.expectEqual(one == null, eight == null);
        if (one) |header| try testing.expectEqual(header.payload_hash, eight.?.payload_hash);
    }

    // The contraction covers every road and joins only nodes of one branch.
    const contraction = &view.contraction.?;
    try contraction.verify(view.first_edge, view.edges, .none);
    try testing.expect(contraction.header.arc_count >= view.edges.len / 2);
    try testing.expect(contraction.header.level_count < view.nodes.len);

    // Opening the bundle verified the tree, its cold ranges and that no
    // boundary splits the hub's aliases. Check the separators really separate.
    const cells = view.dissection_cells.?;
    try testing.expect(cells.len >= 7);
    try testing.expectEqual(@as(u32, @intCast(view.nodes.len)), cells[0].end);
    var splits: usize = 0;
    for (cells) |cell| {
        if (cell.left == graph.dissection_cells.no_cell or cell.right == graph.dissection_cells.no_cell) continue;
        splits += 1;
        const left = cells[cell.left];
        const right = cells[cell.right];
        for (left.begin..left.end) |id| {
            for (try view.outEdges(@fromBackingInt(@as(u32, @intCast(id))))) |edge| {
                try testing.expect(edge.head < right.begin or edge.head >= right.end);
            }
        }
    }
    try testing.expect(splits >= 3);
    // The hub's aliases share a coordinate and sit at consecutive IDs.
    var hub_ids: std.ArrayList(usize) = .empty;
    for (view.coordinates.?, 0..) |point, i| {
        if (std.meta.eql(point, dataset.nodes[9 * 8].location.toFixed())) try hub_ids.append(arena.allocator(), i);
    }
    try testing.expect(hub_ids.items.len >= 2);
    for (hub_ids.items[1..], hub_ids.items[0 .. hub_ids.items.len - 1]) |next, previous| try testing.expectEqual(previous + 1, next);
}

test "nested-dissection and Hilbert bundles hold the same graph" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const dataset = try gridDataset(gpa, 7, 6, 0);
    var hilbert = try Built.assembleExactly(dataset, .{ .scratch_dir = "", .workers = 2 });
    defer hilbert.deinit();
    var nested = try Built.assembleWithOptions(dataset, .{ .scratch_dir = "", .workers = 2, .ordering = .{ .kind = .nested_dissection, .leaf_edges = 16 } });
    defer nested.deinit();
    const before = &hilbert.bundle.view;
    const after = &nested.bundle.view;
    try checkOpposites(after, before.edges.len);
    try testing.expectEqual(null, before.dissection_cells);
    try testing.expect(after.dissection_cells.?.len > 1);
    try testing.expect(before.metadata.?[0].order_hash != after.metadata.?[0].order_hash);
    try testing.expect(!std.mem.eql(u8, std.mem.sliceAsBytes(before.coordinates.?), std.mem.sliceAsBytes(after.coordinates.?)));
    try expectSameGraph(gpa, before, after);
    // Component labels partition the nodes the same way.
    for (before.coordinates.?, 0..) |point, i| {
        const old: format.NodeId = @fromBackingInt(@as(u32, @intCast(i)));
        const new = try at(after, point);
        for (before.coordinates.?, 0..) |other, j| {
            const old_other: format.NodeId = @fromBackingInt(@as(u32, @intCast(j)));
            const new_other = try at(after, other);
            try testing.expectEqual(try before.component(old) == try before.component(old_other), try after.component(new) == try after.component(new_other));
        }
    }
    try expectSameEdges(gpa, before, after);
    const corner = (try at(before, dataset.nodes[0].location.toFixed()));
    const far = (try at(before, dataset.nodes[dataset.nodes.len - 1].location.toFixed()));
    const route1 = try fixtureRoute(gpa, before, corner, far);
    const route2 = try fixtureRoute(gpa, after, try at(after, dataset.nodes[0].location.toFixed()), try at(after, dataset.nodes[dataset.nodes.len - 1].location.toFixed()));
    try testing.expectEqualSlices(u64, route1, route2);
}

fn deleteNamedBundle(root: io.Directory, name: [:0]const u8) void {
    const dir = root.child(name) catch return;
    for (std.enums.values(format.SectionKind)) |kind| dir.deleteFile(kind.filename()) catch {};
    dir.close();
    root.deleteDir(name) catch {};
}

fn deleteStagedWork(root: io.Directory, name: [:0]const u8) void {
    const work = root.child(name) catch return;
    defer work.close();
    for (std.enums.values(build.driver.Stage)) |stage| {
        const dir = work.child(stage.folder()) catch continue;
        var buffer: [96]u8 = undefined;
        for (std.enums.values(build.checkpoint.Artifact)) |artifact| {
            const filename = std.fmt.bufPrint(&buffer, "{s}.bin\x00", .{@tagName(artifact)}) catch unreachable;
            dir.deleteFile(filename[0 .. filename.len - 1 :0]) catch {};
        }
        dir.deleteFile("manifest.json") catch {};
        dir.close();
        work.deleteDir(stage.folder()) catch {};
    }
    work.deleteFile("build-stats.json") catch {};
    root.deleteDir(name) catch {};
}

/// Match every directed edge, connector arcs included, through its edge key,
/// and check it carries the same attributes, local slot, turn row, opposite,
/// cold record and endpoints. Unlike expectSameGraph this works when alias
/// nodes share a coordinate.
fn expectSameEdges(gpa: std.mem.Allocator, before: *const graph.reader.View, after: *const graph.reader.View) !void {
    const keys1 = before.edge_key_index.?;
    const keys2 = after.edge_key_index.?;
    try testing.expectEqual(before.edges.len, after.edges.len);
    try testing.expectEqual(before.nodes.len, after.nodes.len);
    var tails1: std.ArrayList(u32) = .empty;
    var tails2: std.ArrayList(u32) = .empty;
    for ([_]*const graph.reader.View{ before, after }, [_]*std.ArrayList(u32){ &tails1, &tails2 }) |view, tails| {
        try tails.resize(gpa, view.edges.len);
        for (0..view.nodes.len) |node| {
            const range = try view.outEdgeRange(@fromBackingInt(@as(u32, @intCast(node))));
            for (range.first..range.end) |edge| tails.items[edge] = @intCast(node);
        }
    }
    for (0..before.edges.len) |i| {
        const id1: format.EdgeId = @fromBackingInt(@as(u32, @intCast(i)));
        const key = try keys1.key(id1);
        const id2 = (try keys2.find(key)) orelse return error.MissingTestEdge;
        const e1 = try before.edge(id1);
        const e2 = try after.edge(id2);
        try testing.expectEqual(e1.geom, e2.geom);
        try testing.expectEqual(e1.speed, e2.speed);
        try testing.expectEqual(e1.cls.local, e2.cls.local);
        try testing.expectEqual(e1.cls.opp_local, e2.cls.opp_local);
        try testing.expectEqual((try before.class(e1.cls.class_id)).*, (try after.class(e2.cls.class_id)).*);
        try testing.expectEqual(try keys2.find(try keys1.key(try before.oppEdge(id1))), try after.oppEdge(id2));
        const tail1: format.NodeId = @fromBackingInt(tails1.items[i]);
        const tail2: format.NodeId = @fromBackingInt(tails2.items[@backingInt(id2)]);
        try testing.expectEqual(try before.coordinate(tail1), try after.coordinate(tail2));
        try testing.expectEqual(try before.coordinate(@fromBackingInt(e1.head)), try after.coordinate(@fromBackingInt(e2.head)));
        try testing.expectEqual((try before.node(tail1)).attr, (try after.node(tail2)).attr);
        try testing.expectEqualSlices(u8, try before.turnRow(tail1, e1.cls.local), try after.turnRow(tail2, e2.cls.local));
        try testing.expectEqual(try before.wayId(id1), try after.wayId(id2));
        try testing.expectEqualSlices(format.Coordinate, try before.shape(id1, gpa), try after.shape(id2, gpa));
        try testing.expectEqual(try before.edgeSlopes(id1), try after.edgeSlopes(id2));
    }
}

test "nested-dissection and Hilbert bundles match edge for edge across alias groups" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const dataset = try gridDataset(gpa, 9, 8, 40);
    var hilbert = try Built.assembleExactly(dataset, .{ .scratch_dir = "", .workers = 2 });
    defer hilbert.deinit();
    var nested = try Built.assembleWithOptions(dataset, .{ .scratch_dir = "", .workers = 2, .ordering = .{ .kind = .nested_dissection, .leaf_edges = 24 } });
    defer nested.deinit();
    try testing.expect(hilbert.stats.split_nodes == 1 and hilbert.stats.connectors == nested.stats.connectors);
    try expectSameEdges(gpa, &hilbert.bundle.view, &nested.bundle.view);
    try testing.expectEqualDeep(hilbert.bundle.view.coverage, nested.bundle.view.coverage);
    try testing.expectEqual(hilbert.bundle.view.cold_data.?.header.record_count, nested.bundle.view.cold_data.?.header.record_count);
}

test "staged nested-dissection builds resume after the order stage with identical sections" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const parent = try io.Directory.open(".");
    defer parent.close();
    const scratch = try parent.temporaryChild();
    defer parent.deleteDir(&scratch.name) catch {};
    defer scratch.dir.close();
    const names = [_][:0]const u8{ "full", "resumed", "empty" };
    defer {
        for (names) |name| deleteNamedBundle(scratch.dir, name);
        for ([_][:0]const u8{ "work-full", "work-resumed", "work-empty" }) |name| deleteStagedWork(scratch.dir, name);
        for ([_][:0]const u8{ "grid.osm.pbf", "empty.osm.pbf" }) |name| scratch.dir.deleteFile(name) catch {};
    }
    const path = struct {
        fn join(alloc: std.mem.Allocator, dir: []const u8, name: []const u8) ![]const u8 {
            return std.fs.path.join(alloc, &.{ dir, name });
        }
    }.join;
    const grid = try path(a, &scratch.name, "grid.osm.pbf");
    var streets = try gridDataset(a, 8, 7, 40);
    const ways = try a.dupe(@typeInfo(@TypeOf(streets.ways)).pointer.child, streets.ways);
    for (ways[0..3]) |*way| way.tags = try std.mem.concat(a, gurka.Tag, &.{ way.tags, &.{.{ .key = "maxspeed:conditional", .value = "30 @ (Mo-Fr 07:00-16:00; Sa 09:00-16:00)" }} });
    streets.ways = ways;
    try streets.writePbf(a, grid);
    var diagnostic: build.driver.Diagnostic = .{};
    const full = try build.driver.run(testing.allocator, .{
        .inputs = &.{grid},
        .work_dir = try path(a, &scratch.name, "work-full"),
        .output = try path(a, &scratch.name, "full"),
        .workers = 4,
        .order = .nested_dissection,
        .node_ids = .all,
    }, null, &diagnostic);
    defer full.deinit(testing.allocator);
    const ordered = try build.driver.run(testing.allocator, .{
        .inputs = &.{grid},
        .work_dir = try path(a, &scratch.name, "work-resumed"),
        .output = try path(a, &scratch.name, "resumed"),
        .workers = 1,
        .order = .nested_dissection,
        .node_ids = .all,
        .to = .order,
    }, null, &diagnostic);
    defer ordered.deinit(testing.allocator);
    const resumed = try build.driver.run(testing.allocator, .{
        .work_dir = try path(a, &scratch.name, "work-resumed"),
        .output = try path(a, &scratch.name, "resumed"),
        .workers = 4,
        .from = .assemble,
    }, null, &diagnostic);
    defer resumed.deinit(testing.allocator);

    var first = try graph.reader.Bundle.openVerified(try path(a, &scratch.name, "full"), .none, null);
    defer first.close();
    var second = try graph.reader.Bundle.openVerified(try path(a, &scratch.name, "resumed"), .none, null);
    defer second.close();
    try testing.expectEqual(format.OrderingKind.nested_dissection, first.view.metadata.?[0].ordering().?);
    try testing.expect(first.view.dissection_cells.?.len >= 1);
    try testing.expectEqualSlices(u8, &first.view.dataset_uuid, &second.view.dataset_uuid);
    for (std.enums.values(format.SectionKind)) |kind| {
        const one = first.view.header(kind);
        const two = second.view.header(kind);
        try testing.expectEqual(one == null, two == null);
        if (one) |header| try testing.expectEqual(header.payload_hash, two.?.payload_hash);
    }

    // A graph with no roads still carries its (empty) cell table.
    const empty = try path(a, &scratch.name, "empty.osm.pbf");
    try (gurka.Dataset{ .nodes = &.{.{ .id = 1, .label = "", .location = .{ .lat = 47.1, .lng = 9.6 }, .tags = &.{} }}, .ways = &.{}, .relations = &.{} }).writePbf(a, empty);
    const nothing = try build.driver.run(testing.allocator, .{
        .inputs = &.{empty},
        .work_dir = try path(a, &scratch.name, "work-empty"),
        .output = try path(a, &scratch.name, "empty"),
        .workers = 1,
        .order = .nested_dissection,
    }, null, &diagnostic);
    defer nothing.deinit(testing.allocator);
    var blank = try graph.reader.Bundle.openVerified(try path(a, &scratch.name, "empty"), .none, null);
    defer blank.close();
    try testing.expectEqual(@as(usize, 0), blank.view.dissection_cells.?.len);
}

// The networks of graphbuilder.cc's loop over bike_relations (Valhalla 3.9.3).
test "a road is on the bike networks of its cycle routes, also after a resumed build" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const parent = try io.Directory.open(".");
    defer parent.close();
    const scratch = try parent.temporaryChild();
    defer parent.deleteDir(&scratch.name) catch {};
    defer scratch.dir.close();
    defer {
        for ([_][:0]const u8{ "full", "resumed" }) |name| deleteNamedBundle(scratch.dir, name);
        for ([_][:0]const u8{ "work-full", "work-resumed" }) |name| deleteStagedWork(scratch.dir, name);
        scratch.dir.deleteFile("town.osm.pbf") catch {};
    }
    const road: gurka.Tag = .{ .key = "highway", .value = "residential" };
    const route: gurka.Tag = .{ .key = "type", .value = "route" };
    const layout = try gurka.mapToCoordinates("A---B---C---D---E", 100);
    const fixture = try gurka.Map.init(a, layout, &.{
        .{ .label = "AB", .tags = &.{road} },
        .{ .label = "BC", .tags = &.{ road, .{ .key = "lcn", .value = "yes" } } },
        .{ .label = "CD", .tags = &.{road} },
        .{ .label = "DE", .tags = &.{road} },
    }, &.{}, &.{
        .{
            .members = &.{ .{ .kind = .way, .ref = "AB", .role = "" }, .{ .kind = .way, .ref = "BC", .role = "forward" } },
            .tags = &.{ route, .{ .key = "route", .value = "bicycle" }, .{ .key = "network", .value = "ncn" } },
        },
        .{
            .members = &.{ .{ .kind = .way, .ref = "BC", .role = "" }, .{ .kind = .way, .ref = "CD", .role = "" } },
            .tags = &.{ route, .{ .key = "route", .value = "mtb" }, .{ .key = "network", .value = "lcn" } },
        },
        .{
            .members = &.{.{ .kind = .way, .ref = "DE", .role = "" }},
            .tags = &.{ route, .{ .key = "route", .value = "road" }, .{ .key = "network", .value = "ncn" } },
        },
    });
    const input = try std.fs.path.join(a, &.{ &scratch.name, "town.osm.pbf" });
    try fixture.osm.writePbf(a, input);
    const full = try std.fs.path.join(a, &.{ &scratch.name, "full" });
    const resumed = try std.fs.path.join(a, &.{ &scratch.name, "resumed" });
    const work = try std.fs.path.join(a, &.{ &scratch.name, "work-resumed" });
    var diagnostic: build.driver.Diagnostic = .{};
    for ([_]build.driver.Options{
        .{ .inputs = &.{input}, .work_dir = try std.fs.path.join(a, &.{ &scratch.name, "work-full" }), .output = full, .workers = 2 },
        .{ .inputs = &.{input}, .work_dir = work, .output = resumed, .workers = 1, .to = .node_store },
        .{ .inputs = &.{input}, .work_dir = work, .output = resumed, .workers = 2, .from = .edges },
    }) |options| {
        const stats = try build.driver.run(testing.allocator, options, null, &diagnostic);
        stats.deinit(testing.allocator);
    }
    const Network = graph.constants.BikeNetwork;
    const expected = [_]struct { from: []const u8, to: []const u8, network: Network }{
        .{ .from = "A", .to = "B", .network = .{ .ncn = true } },
        .{ .from = "B", .to = "C", .network = .{ .ncn = true, .lcn = true, .mtb = true } },
        .{ .from = "C", .to = "D", .network = .{ .mtb = true } },
        .{ .from = "D", .to = "E", .network = .{} },
    };
    for ([_][]const u8{ full, resumed }) |path| {
        var bundle = try graph.reader.Bundle.openVerified(path, .none, null);
        defer bundle.close();
        const view = &bundle.view;
        for (expected) |edge| {
            for ([_]format.EdgeId{ try directedBetween(view, &fixture, edge.from, edge.to), try directedBetween(view, &fixture, edge.to, edge.from) }) |id| {
                const class = try view.class((try view.edge(id)).cls.class_id);
                try testing.expectEqual(edge.network, @as(Network, @bitCast(@as(u8, class.category.bike_network))));
                try testing.expectEqual(@as(u8, @bitCast(edge.network)) != 0, class.onBikeNetwork());
            }
        }
    }
}

test "Gurka bundles follow the requested test order" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var built = try Built.assemble(try gridDataset(arena.allocator(), 3, 3, 0), 1);
    defer built.deinit();
    const view = &built.bundle.view;
    try testing.expectEqual(test_order, view.metadata.?[0].ordering().?);
    try testing.expectEqual(test_order == .nested_dissection, view.dissection_cells != null);
    try testing.expectEqual(test_order == .nested_dissection, view.contraction != null);
}

/// A town of mixed streets, some of them one-way, with signals and crossings.
fn townDataset(a: std.mem.Allocator, rng: std.Random, width: usize, height: usize) !gurka.Dataset {
    const kinds = [_][]const u8{ "primary", "secondary", "tertiary", "residential", "residential", "service", "cycleway", "footway", "motorway" };
    const names = [_][]const u8{ "Mill Lane", "High Street", "Station Road" };
    var nodes: std.ArrayList(gurka.OsmNode) = .empty;
    var ways: std.ArrayList(gurka.OsmWay) = .empty;
    for (0..height) |y| for (0..width) |x| {
        const jitter = rng.float(f64) * 0.0004;
        try nodes.append(a, .{
            .id = @intCast(1 + y * width + x),
            .label = "",
            .location = .{ .lat = 47.1 + @as(f64, @floatFromInt(y)) * 0.0017 + jitter, .lng = 9.6 + @as(f64, @floatFromInt(x)) * 0.002 + jitter / 2 },
            .tags = switch (rng.uintLessThan(u8, 8)) {
                0 => &.{.{ .key = "highway", .value = "traffic_signals" }},
                1 => &.{.{ .key = "highway", .value = "crossing" }},
                2 => &.{.{ .key = "barrier", .value = "gate" }},
                else => &.{},
            },
        });
    };
    for (0..height) |y| for (0..width) |x| for ([_][2]usize{ .{ 1, 0 }, .{ 0, 1 } }) |step| {
        if (x + step[0] >= width or y + step[1] >= height) continue;
        const from: i64 = @intCast(1 + y * width + x);
        const to: i64 = @intCast(1 + (y + step[1]) * width + x + step[0]);
        var tags: std.ArrayList(gurka.Tag) = .empty;
        // Rows and columns keep their class so that some roads lead through.
        const kind = if (rng.uintLessThan(u8, 3) == 0) kinds[rng.uintLessThan(usize, kinds.len)] else kinds[(if (step[0] == 1) y else x) % 5];
        try tags.append(a, .{ .key = "highway", .value = kind });
        if (rng.boolean()) try tags.append(a, .{ .key = "name", .value = names[(if (step[0] == 1) y else x) % names.len] });
        if (rng.uintLessThan(u8, 6) == 0) try tags.append(a, .{ .key = "oneway", .value = "yes" });
        if (rng.uintLessThan(u8, 9) == 0) try tags.append(a, .{ .key = "toll", .value = "yes" });
        try ways.append(a, .{
            .id = @intCast(ways.items.len + 1),
            .label = "",
            .refs = try a.dupe(i64, if (rng.boolean()) &.{ from, to } else &.{ to, from }),
            .tags = tags.items,
        });
    };
    return .{ .nodes = nodes.items, .ways = ways.items, .relations = &.{} };
}

/// Let only traffic with a destination there into some of the streets.
fn withDestinationStreets(a: std.mem.Allocator, rng: std.Random, town: gurka.Dataset) !gurka.Dataset {
    var out = town;
    const ways = try a.dupe(@TypeOf(town.ways[0]), town.ways);
    for (ways, 0..) |*way, i| if (rng.uintLessThan(u8, 9) == 0) {
        way.tags = try std.mem.concat(a, gurka.Tag, &.{ way.tags, &.{.{ .key = if (i % 3 == 0) "hgv" else "access", .value = "destination" }} });
    };
    out.ways = ways;
    return out;
}

/// Some streets that nobody can ride or drive over, and more that only some
/// can.
fn withBadSurfaces(a: std.mem.Allocator, rng: std.Random, town: gurka.Dataset) !gurka.Dataset {
    var out = town;
    const ways = try a.dupe(@TypeOf(town.ways[0]), town.ways);
    for (ways) |*way| {
        const tags: gurka.Tags = switch (rng.uintLessThan(u8, 24)) {
            0, 1 => &.{ .{ .key = "smoothness", .value = "impassable" }, .{ .key = "motor_vehicle", .value = "yes" }, .{ .key = "bicycle", .value = "yes" } },
            2 => &.{.{ .key = "surface", .value = "rock" }},
            3 => &.{.{ .key = "surface", .value = "gravel" }},
            else => continue,
        };
        way.tags = try std.mem.concat(a, gurka.Tag, &.{ way.tags, tags });
    }
    out.ways = ways;
    return out;
}

/// Take the hard surface off about one in so many streets.
fn withUnpaved(a: std.mem.Allocator, rng: std.Random, town: gurka.Dataset, one_in: u8) !gurka.Dataset {
    var out = town;
    const ways = try a.dupe(@TypeOf(town.ways[0]), town.ways);
    for (ways) |*way| if (rng.uintLessThan(u8, one_in) == 0) {
        way.tags = try std.mem.concat(a, gurka.Tag, &.{ way.tags, &.{.{ .key = "surface", .value = "compacted" }} });
    };
    out.ways = ways;
    return out;
}

/// Limits on some of the streets. Most of them exempt destinations.
fn withLimits(a: std.mem.Allocator, rng: std.Random, town: gurka.Dataset, plain: bool) !gurka.Dataset {
    var out = town;
    const ways = try a.dupe(@TypeOf(town.ways[0]), town.ways);
    for (ways) |*way| switch (rng.uintLessThan(u8, 12)) {
        0, 1 => way.tags = try std.mem.concat(a, gurka.Tag, &.{ way.tags, &.{ .{ .key = "maxweight", .value = "7.5" }, .{ .key = "maxweight:conditional", .value = "none @ destination" } } }),
        2 => way.tags = try std.mem.concat(a, gurka.Tag, &.{ way.tags, &.{ .{ .key = "maxheight", .value = "3.5" }, .{ .key = "maxheight:conditional", .value = "none @ delivery" } } }),
        3 => if (plain) {
            way.tags = try std.mem.concat(a, gurka.Tag, &.{ way.tags, &.{.{ .key = "maxweight", .value = "12" }} });
        },
        else => {},
    };
    out.ways = ways;
    return out;
}

/// Route between random places with and without the hierarchy. The searches
/// also check every step they take in a debug build.
/// Labels that the same routes settled, by what led the search.
const Settled = struct {
    routes: usize = 0,
    plain: usize = 0,
    guided: usize = 0,
    straight: usize = 0,
    /// Routes led by the metric of other options, and what they settled.
    scaled_routes: usize = 0,
    scaled: usize = 0,
    /// The straight line on the same routes.
    scaled_straight: usize = 0,

    fn add(self: *Settled, other: Settled) void {
        self.scaled_routes += other.scaled_routes;
        self.scaled += other.scaled;
        self.scaled_straight += other.scaled_straight;
        self.routes += other.routes;
        self.plain += other.plain;
        self.guided += other.guided;
        self.straight += other.straight;
    }
};

fn checkGuided(comptime model: type, comptime Kernel: type, a: std.mem.Allocator, view: *const graph.reader.View, rng: std.Random, options: model.Model.Options, mode: routing.api.request.Costing, fold_turns: bool) !void {
    const settled = try compareGuided(model, Kernel, a, view, rng, options, null, mode, fold_turns, 120);
    errdefer std.debug.print("{t}: {any}\n", .{ mode, settled });
    try testing.expect(settled.routes > 40);
    // Without the turns the bound misses most of what a drive through this
    // town costs, so there it only has to help.
    try testing.expect(if (fold_turns) settled.guided * 2 < settled.plain else settled.guided < settled.plain);
    try testing.expect(settled.guided < settled.straight and settled.straight <= settled.plain + settled.routes);
}

/// Every route has to cost the same whatever leads the search. The metric of
/// the `known` options leads another one where it says anything.
fn compareGuided(comptime model: type, comptime Kernel: type, a: std.mem.Allocator, view: *const graph.reader.View, rng: std.Random, options: model.Model.Options, known: ?model.Model.Options, mode: routing.api.request.Costing, fold_turns: bool, pairs: usize) !Settled {
    const accel = routing.accel;
    const endpoints = routing.search.endpoints;
    const Arena = routing.infra.arena.Arena;
    const profile = try model.Model.canonicalize(options);
    const classes = view.classes.?;
    const tables = try routing.costing.compiled.compileInto(model.Model, profile, classes, try a.alloc(f32, classes.len), .none);
    var kernel: Kernel = undefined;
    if (@hasField(Kernel, "arena"))
        kernel = .{ .profile = &profile, .tables = &tables, .arena = a, .control = .{} }
    else
        kernel = .{ .profile = &profile, .tables = &tables };
    const bounds: accel.guide.Bounds(Kernel) = .{ .view = view, .kernel = kernel, .settings = .{ .fold_turns = fold_turns } };
    const topology = &view.contraction.?;
    var weights = try accel.metric.customise(testing.allocator, topology, view.first_edge, view.edges, bounds, 4, .{});
    defer weights.deinit(testing.allocator);
    var small = try accel.metric_file.Stored.compress(testing.allocator, &weights, accel.metric_file.keyOf(kernel, bounds.settings), 0, .none);
    defer small.deinit();

    var arena = Arena.init(testing.allocator, .{});
    defer arena.deinit();
    var scratch = Arena.init(testing.allocator, .{});
    defer scratch.deinit();
    var engine = try search.Search(Kernel, routing.search.queue.Heap).init(testing.allocator, view);
    defer engine.deinit();
    var guide: accel.guide.Guide(Kernel) = .init(&scratch, .{ .topology = topology, .view = small.view }, bounds);
    var straight_scratch = Arena.init(testing.allocator, .{});
    defer straight_scratch.deinit();
    var straight: accel.guide.Guide(Kernel) = .init(&straight_scratch, null, bounds);

    var known_profile: model.Profile = undefined;
    var known_tables: routing.costing.compiled.Compiled = undefined;
    var known_small: ?accel.metric_file.Stored = null;
    defer if (known_small) |*stored| stored.deinit();
    var known_scratch = Arena.init(testing.allocator, .{});
    defer known_scratch.deinit();
    var scaled: ?accel.guide.Guide(Kernel) = null;
    if (known) |other| {
        known_profile = try model.Model.canonicalize(other);
        known_tables = try routing.costing.compiled.compileInto(model.Model, known_profile, classes, try a.alloc(f32, classes.len), .none);
        var neighbour = kernel;
        neighbour.profile = &known_profile;
        neighbour.tables = &known_tables;
        const share = accel.guide.boundShare(view, kernel, neighbour, .{ bounds.settings, bounds.settings });
        // Any share above zero has to be sound, however little it helps.
        if (share > 0) {
            var others = try accel.metric.customise(testing.allocator, topology, view.first_edge, view.edges, accel.guide.Bounds(Kernel){ .view = view, .kernel = neighbour, .settings = bounds.settings }, 4, .{});
            defer others.deinit(testing.allocator);
            known_small = try accel.metric_file.Stored.compress(testing.allocator, &others, accel.metric_file.keyOf(neighbour, bounds.settings), 0, .none);
            scaled = .init(&known_scratch, .{ .topology = topology, .view = known_small.?.view, .share = share }, bounds);
        }
    }
    var settled: Settled = .{};
    for (0..pairs) |_| {
        defer arena.reset();
        var places: [2][2]routing.snap.candidates.PathEdge = undefined;
        for (&places) |*place| for (place, 0..) |*edge, i| {
            const share: f32 = switch (rng.uintLessThan(u8, 4)) {
                0 => 0,
                1 => 1,
                else => rng.float(f32),
            };
            edge.* = snapEdge(@fromBackingInt(rng.uintLessThan(u32, @intCast(view.edges.len))), share, @floatFromInt(i * 12));
        };
        const from = try endpoints.rank(arena.allocator(), snapLocation(&places[0], &.{}), mode, .{});
        const to = try endpoints.rank(arena.allocator(), snapLocation(&places[1], &.{}), mode, .{});
        for ([_]search.Direction{ .forward, .reverse }) |direction| {
            const settings: endpoints.Options = .{ .costing = mode, .direction = direction };
            // With a small reach the rim runs through the town, with a large
            // one there is no rim.
            guide.reach = ([_]usize{ 0, 1, 4, 20, 100, 1024 })[rng.uintLessThan(usize, 6)];
            const aimed = try guide.aim(direction, if (direction == .forward) to.all else from.all, .{});
            const actual = endpoints.routeRanked(&engine, &arena, kernel, from, to, settings, aimed, .{});
            const expected = endpoints.routeRanked(&engine, &arena, kernel, from, to, settings, search.Zero{}, .{}) catch |err| {
                try testing.expectEqual(error.NoPath, err);
                try testing.expectError(error.NoPath, actual);
                continue;
            };
            const path = try actual;
            try testing.expectEqual(expected.cost, path.cost);
            // Without a metric the straight line leads to the same route.
            const line = try straight.aim(direction, if (direction == .forward) to.all else from.all, .{});
            const other = try endpoints.routeRanked(&engine, &arena, kernel, from, to, settings, line, .{});
            try testing.expectEqual(expected.cost, other.cost);
            settled.add(.{ .routes = 1, .plain = expected.settled, .guided = path.settled, .straight = other.settled });
            if (scaled) |*neighbour| {
                neighbour.reach = guide.reach;
                const far = try neighbour.aim(direction, if (direction == .forward) to.all else from.all, .{});
                const near = try endpoints.routeRanked(&engine, &arena, kernel, from, to, settings, far, .{});
                try testing.expectEqual(expected.cost, near.cost);
                // The server leaves metrics with a smaller share alone.
                if (neighbour.metric.?.share >= 0.25) settled.add(.{ .scaled_routes = 1, .scaled = near.settled, .scaled_straight = other.settled });
            }
        }
    }
    return settled;
}

test "a guided search costs the same as an unguided one and settles fewer labels" {
    const costing = routing.costing;
    const kernels = routing.match.kernel;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var random = std.Random.DefaultPrng.init(96);
    const rng = random.random();
    var built = try Built.assembleWithOptions(try withBollards(a, rng, try withDestinationStreets(a, rng, try townDataset(a, rng, 18, 16))), .{ .scratch_dir = "", .workers = 2, .ordering = .{ .kind = .nested_dissection, .leaf_edges = 24 } });
    defer built.deinit();
    const view = &built.bundle.view;
    var warnings: std.ArrayList(costing.base.Warning) = .empty;
    const steady = try routing.api.json.parse(a, "{\"use_highways\":0.2,\"use_tolls\":0.1,\"maneuver_penalty\":20}");
    for ([_]bool{ true, false }) |fold| {
        try checkGuided(costing.auto, kernels.Motor(costing.auto), a, view, rng, try costing.auto.parse(a, .auto, .null, &warnings, .none), .auto, fold);
        try checkGuided(costing.bicycle, kernels.Active(costing.bicycle), a, view, rng, try costing.bicycle.parse(a, .null, &warnings, .none), .bicycle, fold);
        try checkGuided(costing.pedestrian, kernels.Active(costing.pedestrian), a, view, rng, try costing.pedestrian.parse(a, .null, &warnings, .none), .pedestrian, fold);
    }
    try checkGuided(costing.auto, kernels.Motor(costing.auto), a, view, rng, try costing.auto.parse(a, .auto, steady, &warnings, .none), .auto, true);
    try checkGuided(costing.truck, kernels.Motor(costing.truck), a, view, rng, try costing.truck.parse(a, .null, &warnings, .none), .truck, true);
    try checkGuided(costing.motorcycle, kernels.Motor(costing.motorcycle), a, view, rng, try costing.motorcycle.parse(a, .motor_scooter, .null, &warnings, .none), .motor_scooter, true);
}

test "the bound charges for the only ways into a destination street" {
    const costing = routing.costing;
    const auto = costing.auto;
    const Kernel = routing.match.kernel.Motor(auto);
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var random = std.Random.DefaultPrng.init(98);
    var built = try Built.assembleWithOptions(try withDestinationStreets(a, random.random(), try townDataset(a, random.random(), 12, 10)), .{ .scratch_dir = "", .workers = 2 });
    defer built.deinit();
    const view = &built.bundle.view;
    var warnings: std.ArrayList(costing.base.Warning) = .empty;
    const profile = try auto.Model.canonicalize(try auto.parse(a, .auto, .null, &warnings, .none));
    const classes = view.classes.?;
    const tables = try costing.compiled.compileInto(auto.Model, profile, classes, try a.alloc(f32, classes.len), .none);
    const kernel: Kernel = .{ .profile = &profile, .tables = &tables, .arena = a, .control = .{} };
    const bounds: routing.accel.guide.Bounds(Kernel) = .{ .view = view, .kernel = kernel };
    const penalty = 600 * costing.compiled.ticks_per_cost;
    var entrances: usize = 0;
    for (view.edges, 0..) |*edge, i| {
        const id: format.EdgeId = @fromBackingInt(@as(u32, @intCast(i)));
        if (!tables.allowed(.{ .hot = edge }) or !(try view.class(edge.cls.class_id)).flags.destination_only) continue;
        const start: format.NodeId = @fromBackingInt((try view.edge(try view.oppEdge(id))).head);
        const range = try view.outEdgeRange(start);
        var ways_in: usize = 0;
        const charged = for (range.first..range.end) |back| {
            const incoming = try view.edge(try view.oppEdge(@fromBackingInt(@as(u32, @intCast(back)))));
            if (!tables.allowed(.{ .hot = incoming })) continue;
            const flags = (try view.class(incoming.cls.class_id)).flags;
            if (back == i and !flags.dead_end and range.count() > 1) continue;
            if (flags.destination_only) break false;
            ways_in += 1;
        } else ways_in > 0;
        if (!charged) continue;
        entrances += 1;
        try testing.expect(bounds.lowerBound(@intCast(i)) > penalty);
    }
    try testing.expect(entrances > 10);
}

test "pricing the ends exactly charges for private streets with several ways in" {
    const costing = routing.costing;
    const auto = costing.auto;
    const accel = routing.accel;
    const endpoints = routing.search.endpoints;
    const Arena = routing.infra.arena.Arena;
    const Kernel = routing.match.kernel.Motor(auto);
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var random = std.Random.DefaultPrng.init(159);
    const rng = random.random();
    var built = try Built.assembleWithOptions(try withDestinationStreets(a, rng, try townDataset(a, rng, 24, 20)), .{ .scratch_dir = "", .workers = 2, .ordering = .{ .kind = .nested_dissection, .leaf_edges = 24 } });
    defer built.deinit();
    const view = &built.bundle.view;
    var warnings: std.ArrayList(costing.base.Warning) = .empty;
    const profile = try auto.Model.canonicalize(try auto.parse(a, .auto, .null, &warnings, .none));
    const classes = view.classes.?;
    const tables = try costing.compiled.compileInto(auto.Model, profile, classes, try a.alloc(f32, classes.len), .none);
    const kernel: Kernel = .{ .profile = &profile, .tables = &tables, .arena = a, .control = .{} };
    const bounds: accel.guide.Bounds(Kernel) = .{ .view = view, .kernel = kernel };
    const topology = &view.contraction.?;
    var weights = try accel.metric.customise(testing.allocator, topology, view.first_edge, view.edges, bounds, 2, .{});
    defer weights.deinit(testing.allocator);
    var small = try accel.metric_file.Stored.compress(testing.allocator, &weights, accel.metric_file.keyOf(kernel, bounds.settings), 0, .none);
    defer small.deinit();
    var arena = Arena.init(testing.allocator, .{});
    defer arena.deinit();
    var scratch = Arena.init(testing.allocator, .{});
    defer scratch.deinit();
    var engine = try search.Search(Kernel, routing.search.queue.Heap).init(testing.allocator, view);
    defer engine.deinit();
    var guide: accel.guide.Guide(Kernel) = .init(&scratch, .{ .topology = topology, .view = small.view }, bounds);

    var private: std.ArrayList(format.EdgeId) = .empty;
    for (view.edges, 0..) |*edge, i| {
        if (tables.allowed(.{ .hot = edge }) and (try view.class(edge.cls.class_id)).flags.destination_only)
            try private.append(a, @fromBackingInt(@as(u32, @intCast(i))));
    }
    // Labels settled and the part of the cost that the bound knew at the
    // start, without and with exact ends.
    var settled: [2]usize = @splat(0);
    var known: [2]f64 = @splat(0);
    var total: f64 = 0;
    for (0..150) |_| {
        defer arena.reset();
        const start: format.EdgeId = @fromBackingInt(rng.uintLessThan(u32, @intCast(view.edges.len)));
        const from = try endpoints.rank(arena.allocator(), snapLocation(&.{snapEdge(start, 0.5, 0)}, &.{}), .auto, .{});
        const to = try endpoints.rank(arena.allocator(), snapLocation(&.{snapEdge(private.items[rng.uintLessThan(usize, private.items.len)], 0.5, 0)}, &.{}), .auto, .{});
        var costs: [2]f32 = undefined;
        for (&costs, [_]usize{ 0, 1024 }, 0..) |*cost, reach, i| {
            guide.reach = reach;
            const aimed = try guide.aim(.forward, to.all, .{});
            const path = endpoints.routeRanked(&engine, &arena, kernel, from, to, .{ .costing = .auto }, aimed, .{}) catch |err| {
                try testing.expectEqual(error.NoPath, err);
                cost.* = -1;
                continue;
            };
            cost.* = path.cost;
            settled[i] += path.settled;
            const head: format.NodeId = @fromBackingInt((try view.edge(start)).head);
            const estimate = aimed.estimateOn(start, head, 0);
            try testing.expect(start == to.all[0].edge or estimate <= path.cost);
            known[i] += @min(estimate, path.cost);
            if (i == 0) total += path.cost;
        }
        try testing.expectEqual(costs[0], costs[1]);
    }
    try testing.expect(total > 0);
    try testing.expect(settled[1] * 4 < settled[0] * 3);
    try testing.expect(known[1] > known[0] and known[1] > total * 0.8);
}

/// Close some of the crossings to cars.
fn withBollards(a: std.mem.Allocator, rng: std.Random, town: gurka.Dataset) !gurka.Dataset {
    var out = town;
    const nodes = try a.dupe(gurka.OsmNode, town.nodes);
    for (nodes) |*node| if (rng.uintLessThan(u8, 7) == 0) {
        node.tags = &.{.{ .key = "barrier", .value = "bollard" }};
    };
    out.nodes = nodes;
    return out;
}

test "the bound knows where a car cannot pass" {
    const costing = routing.costing;
    const auto = costing.auto;
    const Kernel = routing.match.kernel.Motor(auto);
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var random = std.Random.DefaultPrng.init(99);
    var built = try Built.assembleWithOptions(try withBollards(a, random.random(), try townDataset(a, random.random(), 12, 10)), .{ .scratch_dir = "", .workers = 2 });
    defer built.deinit();
    const view = &built.bundle.view;
    var keys: [2]costing.compiled.MetricKey = undefined;
    for ([_][]const u8{ "{}", "{\"ignore_access\":true}" }, &keys, 0..) |text, *key, ignored| {
        var warnings: std.ArrayList(costing.base.Warning) = .empty;
        const profile = try auto.Model.canonicalize(try auto.parse(a, .auto, try routing.api.json.parse(a, text), &warnings, .none));
        const classes = view.classes.?;
        const tables = try costing.compiled.compileInto(auto.Model, profile, classes, try a.alloc(f32, classes.len), .none);
        const kernel: Kernel = .{ .profile = &profile, .tables = &tables, .arena = a, .control = .{} };
        const bounds: routing.accel.guide.Bounds(Kernel) = .{ .view = view, .kernel = kernel };
        key.* = tables.metric_key;
        var closed: usize = 0;
        var unentered: usize = 0;
        for (view.edges, 0..) |*edge, i| {
            if (!tables.allowed(.{ .hot = edge })) continue;
            const start: format.NodeId = @fromBackingInt((try view.edge(try view.oppEdge(@fromBackingInt(@as(u32, @intCast(i)))))).head);
            const passable = kernel.allowedNode(try view.node(start)) and kernel.allowedNode(try view.node(@fromBackingInt(edge.head)));
            closed += @intFromBool(!passable);
            // A route can also only start on a street that no other leads to.
            const range = try view.outEdgeRange(start);
            var entered = false;
            for (range.first..range.end) |back| {
                const incoming = try view.edge(try view.oppEdge(@fromBackingInt(@as(u32, @intCast(back)))));
                if (!tables.allowed(.{ .hot = incoming })) continue;
                entered = entered or back != i or range.count() == 1 or (try view.class(incoming.cls.class_id)).flags.dead_end;
            }
            unentered += @intFromBool(passable and !entered);
            try testing.expectEqual(!passable or !entered, bounds.lowerBound(@intCast(i)) == costing.compiled.forbidden_tick);
        }
        try testing.expect((closed > 10) == (ignored == 0));
        try testing.expect(ignored != 0 or unentered != 0);
    }
    try testing.expect(!std.mem.eql(u8, &keys[0], &keys[1]));
}

test "a metric cache builds a repeated option set once and keeps metrics in use" {
    const accel = routing.accel;
    const auto = routing.costing.auto;
    const Kernel = routing.match.kernel.Motor(auto);
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var random = std.Random.DefaultPrng.init(97);
    var built = try Built.assembleWithOptions(try townDataset(a, random.random(), 9, 8), .{ .scratch_dir = "", .workers = 2, .ordering = .{ .kind = .nested_dissection, .leaf_edges = 24 } });
    defer built.deinit();
    const view = &built.bundle.view;
    const topology = &view.contraction.?;

    const Setup = struct {
        profile: auto.Profile,
        tables: routing.costing.compiled.Compiled,
        key: accel.metric_file.Key,

        fn kernel(self: *const @This(), alloc: std.mem.Allocator) Kernel {
            return .{ .profile = &self.profile, .tables = &self.tables, .arena = alloc, .control = .{} };
        }
    };
    var setups: [4]Setup = undefined;
    for (&setups, 0..) |*setup, i| {
        var warnings: std.ArrayList(routing.costing.base.Warning) = .empty;
        const text = try std.fmt.allocPrint(a, "{{\"maneuver_penalty\":{d}}}", .{i + 1});
        setup.profile = try auto.Model.canonicalize(try auto.parse(a, .auto, try routing.api.json.parse(a, text), &warnings, .none));
        setup.tables = try routing.costing.compiled.compileInto(auto.Model, setup.profile, view.classes.?, try a.alloc(f32, view.classes.?.len), .none);
        setup.key = accel.metric_file.keyOf(setup.kernel(a), .{});
    }
    const size = @sizeOf(accel.metric_file.Header) + topology.heads.len * 4;
    const scratch: Kept = try .init();
    defer scratch.deinit();
    {
        // Room for two of these metrics.
        var cache: accel.cache.Cache = .{ .gpa = testing.allocator, .topology = topology, .settings = .{ .max_file_bytes = size * 2, .threads = 2 }, .directory = try io.Directory.open(&scratch.name) };
        try cache.start();
        defer cache.deinit();
        const first = &setups[0];
        try testing.expect(cache.acquire(first.key) == null);
        try cache.want(view, first.kernel(a), .{}, first.key, false);
        cache.settle();
        // Seen once, so nothing was built for it.
        try testing.expectEqual(0, cache.counters.built.load(.monotonic));
        const Client = struct {
            fn run(shared: *accel.cache.Cache, graph_view: *const graph.reader.View, setup: *const Setup) void {
                for (0..50) |_| {
                    const lease = shared.acquire(setup.key) orelse {
                        shared.want(graph_view, setup.kernel(testing.allocator), .{}, setup.key, false) catch unreachable;
                        continue;
                    };
                    std.debug.assert(std.mem.eql(u8, &lease.weights().key, &setup.key));
                    lease.release();
                }
            }
        };
        var threads: [8]std.Thread = undefined;
        for (&threads) |*thread| thread.* = try std.Thread.spawn(.{}, Client.run, .{ &cache, view, first });
        for (threads) |thread| thread.join();
        cache.settle();
        try testing.expectEqual(1, cache.counters.built.load(.monotonic));

        // A metric in use survives while others come and go.
        const lease = cache.acquire(first.key).?;
        const sum = checksum(lease.weights());
        for (setups[1..]) |*setup| {
            try cache.want(view, setup.kernel(a), .{}, setup.key, true);
            cache.settle();
            try testing.expectEqual(0, cache.held()[0]);
            try testing.expect(cache.held()[1] <= size * 2);
        }
        try testing.expectEqual(2, cache.counters.evicted.load(.monotonic));
        try testing.expectEqual(sum, checksum(lease.weights()));
        lease.release();
        try testing.expect(cache.acquire(setups[1].key) == null);
    }
    // After a restart the two files that were left are read, as soon as
    // somebody asks and before anything is built. That is worth a wait.
    {
        var again: accel.cache.Cache = .{ .gpa = testing.allocator, .topology = topology, .settings = .{}, .directory = try io.Directory.open(&scratch.name) };
        defer again.deinit();
        for (setups[1..3]) |*setup| {
            try again.want(view, setup.kernel(a), .{}, setup.key, true);
            try testing.expect(again.await(setup.key, .none) == null);
        }
        for ([_]usize{ 0, 3 }) |i| try again.want(view, setups[i].kernel(a), .{}, setups[i].key, false);
        try testing.expect(again.await(setups[3].key, .fromNowMs(1)) == null);
        try again.start();
        again.settleKept();
        try testing.expectEqual(2, again.counters.opened.load(.monotonic));
        for ([_]usize{ 3, 0 }) |i| again.await(setups[i].key, .none).?.release();
        again.settle();
        try testing.expectEqual(2, again.counters.built.load(.monotonic));
        try testing.expectEqual(2, again.counters.opened.load(.monotonic));
        for (setups) |setup| again.acquire(setup.key).?.release();
    }
    // A damaged one is made again.
    try scratch.dir.writeAtomic(&accel.files.filename(.metric, setups[0].key), "ZR");
    var last: accel.cache.Cache = .{ .gpa = testing.allocator, .topology = topology, .settings = .{}, .directory = try io.Directory.open(&scratch.name) };
    defer last.deinit();
    try last.want(view, setups[0].kernel(a), .{}, setups[0].key, false);
    try last.start();
    last.settle();
    try testing.expectEqual(1, last.counters.built.load(.monotonic));
    try testing.expectEqual(0, last.counters.opened.load(.monotonic));
    last.acquire(setups[0].key).?.release();
}

/// A directory for the files of a cache.
const Kept = struct {
    parent: io.Directory,
    dir: io.Directory,
    name: io.Directory.TempName,

    fn init() !Kept {
        const parent = try io.Directory.open(".");
        errdefer parent.close();
        const scratch = try parent.temporaryChild();
        return .{ .parent = parent, .dir = scratch.dir, .name = scratch.name };
    }

    fn list(self: *const Kept, a: std.mem.Allocator, view: *const graph.reader.View) ![]routing.accel.files.Entry {
        return routing.accel.files.list(a, self.dir, view.contentHash(), true, .none);
    }

    fn deinit(self: Kept) void {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const files = routing.accel.files;
        const left = files.list(arena.allocator(), self.dir, 0, false, .none) catch &.{};
        for (left) |entry| self.dir.deleteFile(&files.filename(entry.id.kind, entry.id.key)) catch {};
        self.dir.close();
        self.parent.deleteDir(&self.name) catch {};
        self.parent.close();
    }
};

test "tables between cells are kept in files within bounds of memory and disk" {
    const cache_mod = routing.accel.cache;
    const files = routing.accel.files;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var random = std.Random.DefaultPrng.init(303);
    var built = try Built.assembleWithOptions(try townDataset(a, random.random(), 12, 12), .{ .scratch_dir = "", .workers = 2, .ordering = .{ .kind = .nested_dissection, .leaf_edges = 24 } });
    defer built.deinit();
    const view = &built.bundle.view;
    const kept: Kept = try .init();
    defer kept.deinit();

    const Server = struct {
        /// Ask for metrics and tables, and tell what the cache did.
        fn run(directory: []const u8, graph_view: *const graph.reader.View, settings: cache_mod.Settings, graph_hash: u64, modes: []const []const u8) !struct { built: u64, opened: u64, failed: u64, evicted: u64, memory: u64, mapped: u64 } {
            var cache: cache_mod.Cache = .{ .gpa = testing.allocator, .topology = &graph_view.contraction.?, .settings = settings, .graph_hash = graph_hash, .directory = try io.Directory.open(directory) };
            try cache.start();
            defer cache.deinit();
            const svc: routing.api.service.Service = .{ .graph = graph_view, .metrics = &cache };
            for (modes) |mode| {
                var body: [64]u8 = undefined;
                try routing.api.street_route.prepare(&svc, testing.allocator, try std.fmt.bufPrint(&body, "{{\"costing\":\"{s}\"}}", .{mode}));
                cache.settle();
            }
            const memory, const mapped = cache.held();
            const counters = &cache.counters;
            return .{
                .built = counters.built.load(.monotonic),
                .opened = counters.opened.load(.monotonic),
                .failed = counters.failed.load(.monotonic),
                .evicted = counters.evicted.load(.monotonic),
                .memory = memory,
                .mapped = mapped,
            };
        }
    };
    const modes = [_][]const u8{ "auto", "pedestrian" };
    const own = view.contentHash();
    const first = try Server.run(&kept.name, view, .{ .threads = 2 }, own, &modes);
    try testing.expectEqual(4, first.built);
    try testing.expectEqual(0, first.memory);
    const written = try kept.list(a, view);
    // Two metrics, two sets of tables and the borders that these share.
    try testing.expectEqual(5, written.len);
    var total: u64 = 0;
    for (written, [_]files.Kind{ .metric, .metric, .tables, .tables, .borders }) |entry, kind| {
        try testing.expectEqual(kind, entry.id.kind);
        try testing.expectEqual(files.State.usable, entry.state);
        total += entry.bytes;
    }
    // The headers of tables are not counted.
    try testing.expectEqual(total - written[4].bytes, first.mapped + 2 * @sizeOf(routing.accel.overlay_file.TablesHeader));

    // A restart prices nothing again, even without memory to build in.
    for ([_]cache_mod.Settings{ .{ .threads = 2 }, .{ .threads = 1, .max_bytes = 1 } }) |settings| {
        const again = try Server.run(&kept.name, view, settings, own, &modes);
        try testing.expectEqual(0, again.built);
        try testing.expectEqual(4, again.opened);
        try testing.expectEqual(0, again.failed);
    }
    const refused = try Server.run(&kept.name, view, .{ .threads = 1, .max_bytes = 1 }, own, &.{ "auto", "bicycle" });
    try testing.expectEqual(2, refused.opened);
    try testing.expectEqual(2, refused.failed);

    // A file of another release or with a damaged header is written again.
    for (written[2..], [_]usize{ 8, 32, 0 }, [_]files.State{ .other_release, .other_graph, .damaged }) |entry, offset, state| {
        const name = files.filename(entry.id.kind, entry.id.key);
        const source = try kept.dir.readFile(&name);
        const bytes = try a.alloc(u8, @intCast(entry.bytes));
        {
            defer source.close();
            try source.preadAll(bytes, 0);
        }
        bytes[offset] ^= 1;
        try kept.dir.writeAtomic(&name, bytes);
        const found = try files.inspect(kept.dir, entry.id, own, true, .none);
        try testing.expectEqual(state, found.state);
        const mended = try Server.run(&kept.name, view, .{ .threads = 2 }, own, &modes);
        // The same borders come out again, so tables that name them stay.
        try testing.expectEqual(@as(u64, if (entry.id.kind == .borders) 0 else 1), mended.built);
        for (try kept.list(a, view)) |file| try testing.expectEqual(files.State.usable, file.state);
    }

    // Prices that are damaged are only found by reading them all.
    {
        const name = files.filename(written[2].id.kind, written[2].id.key);
        const source = try kept.dir.readFile(&name);
        const bytes = try a.alloc(u8, @intCast(written[2].bytes));
        {
            defer source.close();
            try source.preadAll(bytes, 0);
        }
        bytes[bytes.len - 1] ^= 1;
        try kept.dir.writeAtomic(&name, bytes);
        try testing.expectEqual(files.State.usable, (try files.inspect(kept.dir, written[2].id, own, false, .none)).state);
        try testing.expectEqual(files.State.damaged, (try files.inspect(kept.dir, written[2].id, own, true, .none)).state);
        try kept.dir.deleteFile(&name);
    }

    // Nothing of another graph is used, though its streets are the same.
    const other = try Server.run(&kept.name, view, .{ .threads = 2 }, own ^ 1, &modes);
    try testing.expectEqual(4, other.built);
    try testing.expectEqual(0, other.opened);

    // Files give way to newer ones once they fill their space.
    const bound = total + 200;
    const crowded = try Server.run(&kept.name, view, .{ .threads = 2, .max_file_bytes = bound }, own, &.{ "auto", "pedestrian", "bicycle", "truck" });
    try testing.expectEqual(8, crowded.built + crowded.opened);
    try testing.expectEqual(0, crowded.memory);
    try testing.expect(crowded.evicted != 0);
    var left: u64 = 0;
    for (try kept.list(a, view)) |entry| left += entry.bytes;
    try testing.expect(left <= bound);

    // Without room for a file, what there is stays in memory.
    const homeless = try Server.run(&kept.name, view, .{ .threads = 2, .max_file_bytes = 1 }, own, &.{"motor_scooter"});
    try testing.expectEqual(2, homeless.built);
    try testing.expect(homeless.memory != 0);
    try testing.expectEqual(0, homeless.mapped);
}

fn checksum(weights: routing.accel.metric_file.View) u64 {
    var hash = std.hash.XxHash3.init(0);
    hash.update(std.mem.sliceAsBytes(weights.up));
    hash.update(std.mem.sliceAsBytes(weights.down));
    return hash.final();
}

test "Gurka route endpoint costs the same with and without a metric" {
    const http = routing.server.http;
    const Arena = routing.infra.arena.Arena;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var random = std.Random.DefaultPrng.init(98);
    const rng = random.random();
    const dataset = try townDataset(a, rng, 12, 12);
    var built = try Built.assembleWithOptions(dataset, .{ .scratch_dir = "", .workers = 2, .ordering = .{ .kind = .nested_dissection, .leaf_edges = 24 } });
    defer built.deinit();
    const view = &built.bundle.view;
    var cache: routing.accel.cache.Cache = .{ .gpa = testing.allocator, .topology = &view.contraction.?, .settings = .{ .threads = 2 }, .directory = null };
    try cache.start();
    defer cache.deinit();
    var plain: routing.api.service.Service = .{ .graph = view };
    plain.register(.route, routing.api.street_route.handle);
    var guided: routing.api.service.Service = .{ .graph = view, .metrics = &cache };
    guided.register(.route, routing.api.street_route.handle);

    const modes = [_][]const u8{ "auto", "truck", "motor_scooter", "bicycle", "pedestrian" };
    for (modes) |mode| try routing.api.street_route.prepare(&guided, testing.allocator, try std.fmt.allocPrint(a, "{{\"costing\":\"{s}\"}}", .{mode}));
    cache.settle();
    // A metric for routes and tables for matrices.
    try testing.expectEqual(modes.len * 2, cache.counters.built.load(.monotonic));
    try testing.expectError(error.InvalidPreloadOptions, routing.api.street_route.prepare(&guided, testing.allocator, "{\"costing\":\"bikeshare\"}"));

    var arena = Arena.init(testing.allocator, .{});
    defer arena.deinit();
    var workspace = Arena.init(testing.allocator, .{});
    defer workspace.deinit();
    var ctx: http.Ctx = .{ .worker_id = 0, .arena = &arena, .scratch = &workspace, .deadline = .none };
    var found: usize = 0;
    const unseen = 20;
    for (0..60 + unseen) |round| {
        const mode = modes[round % modes.len];
        // Once each, so that no metric is built for them.
        const extra = if (round < 60) "" else try std.fmt.allocPrint(a, "\"costing_options\":{{\"{s}\":{{\"maneuver_penalty\":{d}}}}},", .{ mode, round });
        const stops = [3]gurka.OsmNode{ dataset.nodes[rng.uintLessThan(usize, dataset.nodes.len)], dataset.nodes[rng.uintLessThan(usize, dataset.nodes.len)], dataset.nodes[rng.uintLessThan(usize, dataset.nodes.len)] };
        const body = try std.fmt.allocPrint(a, "{{\"costing\":\"{s}\",{s}\"locations\":[{{\"lat\":{d},\"lon\":{d}}},{{\"lat\":{d},\"lon\":{d}}},{{\"lat\":{d},\"lon\":{d}}}]}}", .{
            mode,
            extra,
            stops[0].location.lat,
            stops[0].location.lng,
            stops[1].location.lat,
            stops[1].location.lng,
            stops[2].location.lat,
            stops[2].location.lng,
        });
        const req: http.Request = .{ .method = .POST, .target = "/route", .path = "/route", .query = &.{}, .headers = &.{}, .body = body, .keep_alive = false };
        var costs: [2]?f64 = undefined;
        for ([_]*routing.api.service.Service{ &plain, &guided }, &costs) |svc, *cost| {
            arena.reset();
            workspace.reset();
            var res: http.Response = .{ .gpa = arena.allocator() };
            svc.handle(&ctx, &req, &res);
            if (res.status != 200) {
                try testing.expectEqual(400, res.status);
                cost.* = null;
                continue;
            }
            const root = (try std.json.parseFromSliceLeaky(std.json.Value, a, res.body.items, .{})).object;
            const summary = root.get("trip").?.object.get("summary").?.object;
            cost.* = switch (summary.get("cost").?) {
                .float => |value| value,
                .integer => |value| @floatFromInt(value),
                else => return error.UnexpectedCost,
            };
            found += 1;
        }
        errdefer std.debug.print("{s}\n", .{body});
        try testing.expectEqual(costs[0], costs[1]);
    }
    try testing.expect(found > 40);
    // Every guided request had its metric, or that of the default options.
    try testing.expect(cache.counters.misses.load(.monotonic) <= unseen);
    try testing.expect(cache.counters.scaled.load(.monotonic) > unseen / 2);
    try testing.expectEqual(cache.counters.misses.load(.monotonic), cache.counters.scaled.load(.monotonic));

    // A worker that has seen its largest request takes no more memory.
    var counting = routing.infra.arena.CountingAllocator.init(testing.allocator);
    var own = Arena.init(counting.allocator(), .{});
    defer own.deinit();
    var own_scratch = Arena.init(counting.allocator(), .{});
    defer own_scratch.deinit();
    ctx.arena = &own;
    ctx.scratch = &own_scratch;
    for ([_]*routing.api.service.Service{ &plain, &guided }) |svc| for (modes) |mode| {
        const last = dataset.nodes.len - 1;
        const stops = [_]routing.geo.PointLL{ dataset.nodes[0].location, dataset.nodes[last].location, dataset.nodes[last / 2].location };
        const bodies = [_][]const u8{
            try std.fmt.allocPrint(a, "{{\"costing\":\"{s}\",\"alternates\":1,\"locations\":{s}}}", .{ mode, try placesJson(a, stops[0..2]) }),
            try std.fmt.allocPrint(a, "{{\"costing\":\"{s}\",\"locations\":{s}}}", .{ mode, try placesJson(a, &stops) }),
        };
        for (bodies) |body| {
            const req: http.Request = .{ .method = .POST, .target = "/route", .path = "/route", .query = &.{}, .headers = &.{}, .body = body, .keep_alive = false };
            for (0..6) |round| {
                if (round == 2) counting.resetCounts();
                own.reset();
                own_scratch.reset();
                var res: http.Response = .{ .gpa = own.allocator() };
                svc.handle(&ctx, &req, &res);
                try testing.expectEqual(200, res.status);
            }
            errdefer std.debug.print("{s}\n", .{body});
            try testing.expectEqual(0, counting.calls());
        }
    };
}

test "matrices and isochrones take no memory from the heap once a server is warm" {
    const http = routing.server.http;
    const memory = routing.infra.arena;
    const api = routing.api;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var random = std.Random.DefaultPrng.init(160);
    const dataset = try townDataset(a, random.random(), 12, 12);
    var built = try Built.assembleWithOptions(dataset, .{ .scratch_dir = "", .workers = 2, .ordering = .{ .kind = .nested_dissection, .leaf_edges = 24 } });
    defer built.deinit();
    const view = &built.bundle.view;
    var cache: routing.accel.cache.Cache = .{ .gpa = testing.allocator, .topology = &view.contraction.?, .settings = .{ .threads = 2 }, .directory = null };
    try cache.start();
    defer cache.deinit();
    var plain: api.service.Service = .{ .graph = view };
    var guided: api.service.Service = .{ .graph = view, .metrics = &cache };
    for ([_]*api.service.Service{ &plain, &guided }) |svc| {
        svc.register(.sources_to_targets, api.matrix_action.handle);
        svc.register(.isochrone, api.isochrone_action.handle);
        svc.register(.centroid, api.centroid_action.handle);
        svc.register(.expansion, api.expansion_action.handle);
        svc.register(.optimized_route, api.optimized_route_action.handle);
    }
    try api.street_route.prepare(&guided, testing.allocator, "{\"costing\":\"auto\"}");
    cache.settle();

    var places: [6]routing.geo.PointLL = undefined;
    for (&places, 0..) |*place, i| place.* = dataset.nodes[i * (dataset.nodes.len - 1) / (places.len - 1)].location;
    const all = try placesJson(a, &places);
    const pair = try placesJson(a, places[2..4]);
    const Case = struct { path: []const u8, body: []const u8 };
    const cases = [_]Case{
        .{ .path = "/sources_to_targets", .body = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"sources\":{s},\"targets\":{s}}}", .{ all, all }) },
        .{ .path = "/sources_to_targets", .body = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"shape_format\":\"polyline6\",\"sources\":{s},\"targets\":{s}}}", .{ all, pair }) },
        .{ .path = "/isochrone", .body = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"contours\":[{{\"time\":3}},{{\"time\":6}}],\"locations\":{s}}}", .{try placesJson(a, places[2..3])}) },
        .{ .path = "/centroid", .body = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"locations\":{s}}}", .{pair}) },
        .{ .path = "/expansion", .body = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"action\":\"route\",\"locations\":{s}}}", .{pair}) },
        .{ .path = "/optimized_route", .body = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"locations\":{s}}}", .{all}) },
    };
    for ([_]*api.service.Service{ &plain, &guided }) |svc| {
        // As in a server: the memory of all threads comes from one stock.
        var counting = memory.CountingAllocator.init(testing.allocator);
        var stock: memory.Stock = .{ .backing = counting.allocator(), .limit = 128 * 1024 * 1024 };
        defer stock.deinit();
        var arena = memory.Arena.init(stock.allocator(), .{});
        defer arena.deinit();
        var workspace = memory.Arena.init(stock.allocator(), .{});
        defer workspace.deinit();
        var ctx: http.Ctx = .{ .worker_id = 0, .arena = &arena, .scratch = &workspace, .deadline = .none };
        for (0..4) |round| {
            if (round == 2) counting.resetCounts();
            for (cases) |case| {
                arena.reset();
                workspace.reset();
                var res: http.Response = .{ .gpa = arena.allocator() };
                const req: http.Request = .{ .method = .POST, .target = case.path, .path = case.path, .query = &.{}, .headers = &.{}, .body = case.body, .keep_alive = false };
                svc.handle(&ctx, &req, &res);
                errdefer std.debug.print("{s} {s}\n{d} {s}\n", .{ case.path, case.body, res.status, res.body.items });
                try testing.expectEqual(200, res.status);
                if (round >= 2) try testing.expectEqual(0, counting.calls());
            }
        }
    }
}

test "zr diff prices the routes of the other server" {
    const http = routing.server.http;
    const diff = routing.cli.diff;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var random = std.Random.DefaultPrng.init(242);
    const rng = random.random();
    const dataset = try townDataset(a, rng, 12, 12);
    var built = try Built.assemble(dataset, 1);
    defer built.deinit();
    var svc: routing.api.service.Service = .{ .graph = &built.bundle.view };
    svc.register(.route, routing.api.street_route.handle);
    svc.register(.trace_route, routing.api.trace_route_action.handle);
    // Answers with the shortest route instead of the best one.
    const Short = struct {
        fn handle(context: *anyopaque, ctx: *http.Ctx, req: *const http.Request, res: *http.Response) void {
            const inner: *routing.api.service.Service = @ptrCast(@alignCast(context));
            var changed = req.*;
            changed.body = std.mem.replaceOwned(u8, ctx.arena.allocator(), req.body, "\"shortest\":false", "\"shortest\":true") catch return;
            inner.handle(ctx, &changed, res);
        }
    };
    var best = http.Server.init(testing.allocator, .{ .address = .loopback(0), .threads = 2 }, svc.handler());
    try best.start();
    defer best.stop();
    var short = http.Server.init(testing.allocator, .{ .address = .loopback(0), .threads = 2 }, .{ .context = &svc, .handle = Short.handle });
    try short.start();
    defer short.stop();

    var corpus: std.ArrayList(u8) = .empty;
    for (0..90) |i| {
        const mode = ([_][]const u8{ "auto", "bicycle", "pedestrian" })[i % 3];
        var places: [3]routing.geo.PointLL = undefined;
        for (&places) |*place| place.* = dataset.nodes[rng.uintLessThan(usize, dataset.nodes.len)].location;
        try corpus.print(a, "/route\t{{\"costing\":\"{s}\",\"costing_options\":{{\"{s}\":{{\"shortest\":false}}}},\"locations\":{s}}}\n", .{ mode, mode, try placesJson(a, places[0 .. 2 + i % 2]) });
    }
    const lines = try diff.parseCorpus(a, corpus.items, "/route");
    const targets = [2]routing.cli.bench.Target{
        try routing.cli.bench.parseTarget(try std.fmt.allocPrint(a, "127.0.0.1:{d}", .{best.port})),
        try routing.cli.bench.parseTarget(try std.fmt.allocPrint(a, "127.0.0.1:{d}", .{short.port})),
    };
    for (targets, [_]bool{ true, false }) |other, equal| {
        var report = try diff.run(testing.allocator, .{ .a = targets[0], .b = other, .threads = 2, .costs = .both }, lines, &diff.cost_scorers);
        defer report.deinit(testing.allocator);
        const optimality = report.tallies[diff.default_scorers.len];
        const ratio = report.tallies[diff.default_scorers.len + 1];
        errdefer std.debug.print("optimality {d}/{d}, ratio {d}/{d}, {s}\n", .{
            optimality.passed, optimality.applied, ratio.passed, ratio.applied, if (optimality.worst.items.len == 0) "" else optimality.worst.items[0].detail,
        });
        try testing.expectEqual(0, report.transport_errors);
        try testing.expect(optimality.passed + optimality.failed > 50);
        try testing.expectEqual(0, optimality.failed);
        try testing.expectEqual(equal, ratio.failed == 0);
    }
}

test "requests are refused with the errors of Valhalla" {
    const api = routing.api;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var town: OsrmTown = undefined;
    try town.start(a, try gurka.mapToCoordinates("A----B", 100), &.{.{ .label = "AB", .tags = &.{.{ .key = "highway", .value = "primary" }} }}, &.{}, &.{});
    defer town.deinit();
    var svc: api.service.Service = .{ .graph = town.endpoint.svc.graph };
    svc.register(.height, api.height_action.handle);
    svc.register(.status, api.status_action.handle);
    svc.register(.locate, api.locate_action.handle);
    svc.register(.tile, api.tile_action.handle);
    svc.register(.transit_available, api.transit_available_action.handle);
    svc.register(.trace_attributes, api.trace_attributes_action.handle);
    svc.register(.trace_route, api.trace_route_action.handle);
    svc.register(.route, api.street_route.handle);
    svc.register(.sources_to_targets, api.matrix_action.handle);
    svc.register(.optimized_route, api.optimized_route_action.handle);
    svc.register(.isochrone, api.isochrone_action.handle);
    svc.register(.expansion, api.expansion_action.handle);
    svc.register(.centroid, api.centroid_action.handle);
    var endpoint: Endpoint = .init(&svc);
    defer endpoint.deinit();

    const recorded = try io.readFileAlloc(a, "oracle/corpora/refused.codes", 1 << 16);
    var codes = std.mem.tokenizeAny(u8, recorded[std.mem.indexOfScalar(u8, recorded, '\n').?..], " \n");
    for (try routing.cli.diff.parseCorpus(a, try io.readFileAlloc(a, "oracle/corpora/refused.txt", 1 << 20), "/route")) |line| {
        const code = try std.fmt.parseInt(u16, codes.next().?, 10);
        const res = try endpoint.ask(line.path, &.{}, line.body);
        errdefer std.debug.print("{d}: {s} {s}\nnot {d} but {d} {s}\n", .{ line.number, line.path, line.body, code, res.status, res.body.items });
        try testing.expect(res.status >= 400);
        // The OSRM format has no numbers.
        if (code == 0) continue;
        const root = (try std.json.parseFromSliceLeaky(std.json.Value, a, res.body.items, .{ .allocate = .alloc_always })).object;
        const got = root.get("error_code").?.integer;
        // Valhalla looked for these on the streets of Utrecht, which are not here.
        try testing.expect(got == code or (code >= 400 and got == 171));
    }
    try testing.expect(codes.next() == null);
}

test "a route past the limits is refused with the error for that limit" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "primary" }};
    var town: OsrmTown = undefined;
    try town.start(a, try gurka.mapToCoordinates("A----B----C", 100), &.{ .{ .label = "AB", .tags = road }, .{ .label = "BC", .tags = road } }, &.{}, &.{});
    defer town.deinit();
    var points: [3]routing.geo.PointLL = undefined;
    for ([_][]const u8{ "A", "B", "C" }, &points) |label, *point| point.* = town.fixture.findNode(label).?.location;
    const modes = [_][]const u8{ "auto", "bus", "taxi", "truck", "motorcycle", "motor_scooter", "bicycle", "pedestrian" };
    inline for (modes) |mode| {
        const body = try std.fmt.allocPrint(a, "{{\"costing\":\"{s}\",\"locations\":{s}}}", .{ mode, try placesJson(a, &points) });
        const limits = &@field(town.svc.limits.route, mode);
        const usual = limits.*;
        defer limits.* = usual;
        const Case = struct { stops: usize = 3, metres: f32 = 1100, code: ?i64 = null };
        for ([_]Case{ .{}, .{ .stops = 2, .code = 150 }, .{ .metres = 900, .code = 154 } }) |case| {
            limits.max_locations = case.stops;
            limits.max_distance = case.metres;
            errdefer std.debug.print("{s} with {any}\n", .{ mode, case });
            const answer = try town.endpoint.post(a, "/route", body, if (case.code == null) 200 else 400);
            if (case.code) |code| try testing.expectEqual(code, answer.get("error_code").?.integer);
        }
    }
}

test "a route follows the live speeds from the first request after a batch" {
    const traffic = routing.traffic;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const none = routing.infra.io.Deadline.none;
    const road: gurka.Tags = &.{ .{ .key = "highway", .value = "primary" }, .{ .key = "maxspeed", .value = "80" } };
    var town: OsrmTown = undefined;
    // The way past D is the longer one.
    try town.start(a, try gurka.mapToCoordinates(
        \\A----B----C
        \\|         |
        \\D---------E
    , 200), &.{ .{ .label = "ABC", .tags = road }, .{ .label = "ADEC", .tags = road } }, &.{}, &.{});
    defer town.deinit();
    const dir = try town.built.root.child("bundle");
    defer dir.close();
    defer dir.deleteFile(traffic.live.filename) catch {};
    defer dir.deleteFile("traffic-expiry.bin") catch {};
    const base = &town.built.bundle.view;
    var feeder = try traffic.feed.Feeder.open(testing.allocator, dir, try base.liveTrafficGraph(), base.edge_key_index.?, 300, none);
    defer feeder.close();
    // One server with the graph and its speeds, open all the time.
    var path: [80]u8 = undefined;
    var served = try graph.reader.Bundle.open(try std.fmt.bufPrint(&path, "{s}/bundle", .{town.built.name}));
    defer served.close();
    town.svc.graph = &served.view;

    const points = [_]routing.geo.PointLL{ town.fixture.findNode("A").?.location, town.fixture.findNode("C").?.location };
    const body = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"date_time\":{{\"type\":0}},\"locations\":{s}}}", .{try placesJson(a, &points)});
    const Trip = struct { secs: f64, km: f64 };
    var trips: [4]Trip = undefined;
    // Free, slower, closed and free again.
    for ([_]?u8{ null, 40, 0, 80 }, &trips) |speed, *trip| {
        if (speed) |kph| {
            var batch: std.ArrayList(u8) = .empty;
            try batch.appendSlice(a, "edge_key,speed\n");
            var changed: usize = 0;
            for (0..base.edges.len) |i| {
                const key = try base.edge_key_index.?.key(@fromBackingInt(@as(u32, @intCast(i))));
                if (key.way_id != town.fixture.osm.ways[0].id) continue;
                try batch.print(a, "\"{d},{d},{d},{s}\",{d}\n", .{ key.way_id, key.begin_node, key.end_node, if (key.flags.reversed) "reverse" else "forward", kph });
                changed += 1;
            }
            try testing.expect(changed != 0);
            const report = try feeder.apply(testing.allocator, batch.items, .csv, @intCast(routing.infra.io.wallSeconds()), none);
            defer report.deinit(testing.allocator);
            try testing.expectEqual(changed, report.applied);
        }
        const summary: std.json.Value = try dig(.{ .object = try town.endpoint.post(a, "/route", body, 200) }, .{ "trip", "summary" });
        trip.* = .{ .secs = number(try dig(summary, .{"time"})), .km = number(try dig(summary, .{"length"})) };
    }
    errdefer std.debug.print("{any}\n", .{trips});
    // 2 km at 40 km/h take longer than the 2.8 km around at 80 km/h.
    try testing.expectApproxEqAbs(2.0, trips[0].km, 0.02);
    for (trips[1..3]) |trip| {
        try testing.expectApproxEqAbs(2.8, trip.km, 0.03);
        try testing.expect(trip.secs > trips[0].secs * 1.2);
    }
    try testing.expectApproxEqAbs(2.0, trips[3].km, 0.02);
    try testing.expectApproxEqAbs(trips[0].secs, trips[3].secs, trips[0].secs * 0.2);
}

/// Cost and length of every edge of a route by its plain prices.
fn plainSteps(a: std.mem.Allocator, view: *const graph.reader.View, kernel: anytype, segments: []const routing.search.endpoints.Segment) ![]const routing.search.legs.Recost.Step {
    const steps = try a.alloc(routing.search.legs.Recost.Step, segments.len);
    _ = try routing.search.legs.Recost.walk(view, kernel, segments, steps, .forward, .{ .ignore_access = false });
    return steps;
}

test "alternates keep to the limits on stretch, sharing and local optimality" {
    const alternates = routing.search.alternates;
    const endpoints = routing.search.endpoints;
    const multi = routing.search.multi;
    const model = routing.costing.auto;
    const Kernel = routing.match.kernel.Motor(model);
    const Arena = routing.infra.arena.Arena;
    const accel = routing.accel;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var random = std.Random.DefaultPrng.init(134);
    const rng = random.random();
    var built = try Built.assembleWithOptions(try withLongRestrictions(a, rng, try townDataset(a, rng, 14, 14)), .{ .scratch_dir = "", .workers = 2, .ordering = .{ .kind = .nested_dissection, .leaf_edges = 24 } });
    defer built.deinit();
    const view = &built.bundle.view;
    var warnings: std.ArrayList(routing.costing.base.Warning) = .empty;
    const profile = try model.Model.canonicalize(try model.parse(a, .auto, .null, &warnings, .none));
    const tables = try routing.costing.compiled.compileInto(model.Model, profile, view.classes.?, try a.alloc(f32, view.classes.?.len), .none);
    const kernel: Kernel = .{ .profile = &profile, .tables = &tables, .arena = a, .control = .{} };

    var arena = Arena.init(testing.allocator, .{});
    defer arena.deinit();
    var scratch = Arena.init(testing.allocator, .{});
    defer scratch.deinit();
    var engine = try search.Search(Kernel, routing.search.queue.Heap).init(testing.allocator, view);
    defer engine.deinit();
    const bounds: accel.guide.Bounds(Kernel) = .{ .view = view, .kernel = kernel, .settings = .{} };
    const topology = &view.contraction.?;
    var weights = try accel.metric.customise(testing.allocator, topology, view.first_edge, view.edges, bounds, 2, .{});
    defer weights.deinit(testing.allocator);
    var small = try accel.metric_file.Stored.compress(testing.allocator, &weights, accel.metric_file.keyOf(kernel, bounds.settings), 0, .none);
    defer small.deinit();
    // Without a metric every second request searches again and again, and
    // with one it takes the ways over single nodes.
    var guides = [2]accel.guide.Guide(Kernel){
        .init(&scratch, null, bounds),
        .init(&scratch, .{ .topology = topology, .view = small.view }, bounds),
    };
    var found_by: [2]usize = @splat(0);
    var requests: usize = 0;
    var forbidden: usize = 0;
    for (0..120) |round| {
        const guide = &guides[round % 2];
        defer arena.reset();
        const w = arena.allocator();
        var places: [2][1]routing.snap.candidates.PathEdge = undefined;
        for (&places) |*place| place[0] = snapEdge(@fromBackingInt(rng.uintLessThan(u32, @intCast(view.edges.len))), rng.float(f32), 0);
        const correlations = [_]routing.snap.candidates.PathLocation{ snapLocation(&places[0], &.{}), snapLocation(&places[1], &.{}) };
        const locations = [_]routing.api.request.Location{ .{ .lat = 0, .lng = 0 }, .{ .lat = 0, .lng = 0 } };
        const settings: multi.Options = .{ .search = .{ .costing = .auto } };
        const best = multi.guidedRoute(&engine, &arena, kernel, &locations, &correlations, settings, guide, .{}) catch |err| {
            try testing.expectEqual(error.NoPath, err);
            continue;
        };
        requests += 1;
        const others = try alternates.find(&engine, &arena, kernel, best, .{ .locations = &locations, .correlations = &correlations, .settings = settings, .count = 2 }, guide, .{});
        try testing.expect(others.len <= 2);
        found_by[round % 2] += others.len;

        var routes: std.ArrayList([]const endpoints.Segment) = .empty;
        try routes.append(w, best.legs[0].segments);
        for (others) |other| try routes.append(w, other.legs[0].segments);
        const best_cost = (try plainSteps(w, view, kernel, routes.items[0]))[routes.items[0].len - 1].elapsed.cost;
        for (routes.items[1..], others, 1..) |segments, other, index| {
            const steps = try plainSteps(w, view, kernel, segments);
            const cost = steps[steps.len - 1].elapsed.cost;
            // The cost in the answer is free of penalties.
            try testing.expectEqual(cost, other.total.cost);
            try testing.expect(cost >= best_cost * 0.9999);
            try testing.expect(cost < best_cost * @as(f32, @floatCast(alternates.maxStretch(best_cost))));
            for (routes.items[0..index]) |earlier| {
                var length: f64 = 0;
                var shared: f64 = 0;
                for (earlier, try plainSteps(w, view, kernel, earlier)) |segment, step| {
                    length += step.length_m;
                    for (segments, steps) |own, own_step| {
                        if (own.edge == segment.edge) shared += own_step.length_m;
                    }
                }
                try testing.expect(shared <= alternates.maxSharing(0) * length);
            }
            // With every other street closed the search takes the same route,
            // so no restriction forbids it.
            const point_before = arena.mark();
            var closed: std.ArrayList(search.ExcludedEdge) = .empty;
            for (0..view.edges.len) |id| {
                for (segments) |segment| {
                    if (@backingInt(segment.edge) == id) break;
                } else try closed.append(w, .{ .id = @fromBackingInt(@as(u32, @intCast(id))) });
            }
            var alone = settings;
            alone.search.excluded = closed.items;
            const again = try multi.route(&engine, &arena, kernel, &locations, &correlations, alone, .{});
            try testing.expectApproxEqRel(other.total.cost, again.total.cost, 1e-4);
            arena.rewind(point_before);
            // No short piece has a cheaper way around it.
            const short = alternates.optimal_share / 2 * best_cost;
            for (0..segments.len - 1) |first| for (first + 1..segments.len) |last| {
                const taken = @as(f64, steps[last].elapsed.cost) - steps[first].elapsed.cost;
                if (taken - steps[first + 1].transition.cost > short) break;
                const point = arena.mark();
                defer arena.rewind(point);
                const start = [_]endpoints.Candidate{.{ .edge = segments[first].edge, .fraction = segments[first].end, .score = 0, .begin_node = false, .end_node = segments[first].end == 1 }};
                const goal = [_]endpoints.Candidate{.{ .edge = segments[last].edge, .fraction = segments[last].end, .score = 0, .begin_node = false, .end_node = segments[last].end == 1 }};
                const shortest = try endpoints.routeRanked(
                    &engine,
                    &arena,
                    kernel,
                    .{ .all = &start, .preferred_count = 1, .ignored_filter = false },
                    .{ .all = &goal, .preferred_count = 1, .ignored_filter = false },
                    settings.search,
                    search.Zero{},
                    .{},
                );
                if (shortest.cost >= taken * 0.9998 - 0.02) continue;
                // A restriction that began before the piece may close the
                // cheaper way for the route.
                errdefer std.debug.print("edges {d} to {d} cost {d}, at best {d}\n", .{ first, last, taken, shortest.cost });
                const whole = try std.mem.concat(w, endpoints.Segment, &.{ segments[0 .. first + 1], shortest.segments[1..], segments[last + 1 ..] });
                try testing.expect(!try search.restrictionsAllow(view, kernel, whole, try plainSteps(w, view, kernel, whole), .{}, .{}));
                forbidden += 1;
            };
        }
    }
    errdefer std.debug.print("{any} alternates for {d} requests, {d} pieces\n", .{ found_by, requests, forbidden });
    try testing.expect(requests > 60);
    // Nodes above both ends find about as many as whole searches.
    for (found_by) |found| try testing.expect(found > requests / 6);
}

/// Forbid some ways over three streets in a row, as if a sign said so.
fn withLongRestrictions(a: std.mem.Allocator, rng: std.Random, town: gurka.Dataset) !gurka.Dataset {
    var relations: std.ArrayList(gurka.OsmRelation) = .empty;
    for (town.ways) |middle| {
        if (rng.boolean()) continue;
        var sides: [2]std.ArrayList(i64) = .{ .empty, .empty };
        for (town.ways) |other| if (other.id != middle.id) {
            for ([_]i64{ middle.refs[0], middle.refs[middle.refs.len - 1] }, &sides) |node, *side| {
                if (other.refs[0] == node or other.refs[other.refs.len - 1] == node) try side.append(a, other.id);
            }
        };
        if (rng.boolean()) std.mem.swap(std.ArrayList(i64), &sides[0], &sides[1]);
        if (sides[0].items.len == 0 or sides[1].items.len == 0) continue;
        try relations.append(a, .{
            .id = @intCast(relations.items.len + 1),
            .members = try a.dupe(gurka.OsmMember, &.{
                .{ .kind = .way, .id = sides[0].items[rng.uintLessThan(usize, sides[0].items.len)], .role = "from" },
                .{ .kind = .way, .id = middle.id, .role = "via" },
                .{ .kind = .way, .id = sides[1].items[rng.uintLessThan(usize, sides[1].items.len)], .role = "to" },
            }),
            .tags = &.{ .{ .key = "type", .value = "restriction" }, .{ .key = "restriction", .value = "no_straight_on" } },
        });
    }
    var out = town;
    out.relations = relations.items;
    return out;
}

test "Gurka route endpoint returns alternates between two places only" {
    const http = routing.server.http;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    // The way over B is the fastest, the one over D takes a little longer.
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates(
        \\    B
        \\
        \\A       C
        \\
        \\
        \\    D
    , 500), &.{
        .{ .label = "AB", .tags = &.{.{ .key = "highway", .value = "primary" }} },
        .{ .label = "BC", .tags = &.{.{ .key = "highway", .value = "primary" }} },
        .{ .label = "AD", .tags = &.{.{ .key = "highway", .value = "primary" }} },
        .{ .label = "DC", .tags = &.{.{ .key = "highway", .value = "primary" }} },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    var svc: routing.api.service.Service = .{ .graph = &built.bundle.view };
    svc.register(.route, routing.api.street_route.handle);
    var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer arena.deinit();
    var workspace = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer workspace.deinit();
    var ctx: http.Ctx = .{ .worker_id = 0, .arena = &arena, .scratch = &workspace, .deadline = .none };

    const Case = struct { stops: []const []const u8, extra: []const u8, limit: u32 = 2, alternates: usize, warnings: usize = 0 };
    const cases = [_]Case{
        .{ .stops = &.{ "A", "C" }, .extra = "", .alternates = 0 },
        .{ .stops = &.{ "A", "C" }, .extra = ",\"alternates\":1", .alternates = 1 },
        // There are only two ways to go.
        .{ .stops = &.{ "A", "C" }, .extra = ",\"alternates\":9", .alternates = 1 },
        .{ .stops = &.{ "A", "C" }, .extra = ",\"alternates\":1", .limit = 0, .alternates = 0 },
        .{ .stops = &.{ "A", "C" }, .extra = ",\"best_paths\":2", .alternates = 1, .warnings = 1 },
        .{ .stops = &.{ "A", "B", "C" }, .extra = ",\"alternates\":1", .alternates = 0 },
    };
    for (cases) |case| {
        svc.limits.max_alternates = case.limit;
        var body: std.ArrayList(u8) = .empty;
        try body.print(a, "{{\"costing\":\"auto\"{s},\"locations\":[", .{case.extra});
        for (case.stops, 0..) |stop, i| {
            const point = fixture.findNode(stop).?.location;
            try body.print(a, "{s}{{\"lat\":{d},\"lon\":{d}}}", .{ if (i == 0) "" else ",", point.lat, point.lng });
        }
        try body.appendSlice(a, "]}");
        const req: http.Request = .{ .method = .POST, .target = "/route", .path = "/route", .query = &.{}, .headers = &.{}, .body = body.items, .keep_alive = false };
        arena.reset();
        workspace.reset();
        var res: http.Response = .{ .gpa = arena.allocator() };
        svc.handle(&ctx, &req, &res);
        try testing.expectEqual(200, res.status);
        const root = (try std.json.parseFromSliceLeaky(std.json.Value, a, res.body.items, .{})).object;
        const trip = root.get("trip").?.object;
        try testing.expectEqual(case.warnings, if (trip.get("warnings")) |list| list.array.items.len else 0);
        const others = root.get("alternates") orelse {
            try testing.expectEqual(0, case.alternates);
            continue;
        };
        try testing.expectEqual(case.alternates, others.array.items.len);
        for (others.array.items) |other| {
            const alternate = other.object.get("trip").?.object;
            const leg = alternate.get("legs").?.array.items[0].object;
            try testing.expect(leg.get("maneuvers").?.array.items.len >= 2);
            try testing.expect(!std.mem.eql(u8, leg.get("shape").?.string, trip.get("legs").?.array.items[0].object.get("shape").?.string));
            try testing.expect(number(alternate.get("summary").?.object.get("time").?) > number(trip.get("summary").?.object.get("time").?));
        }
    }
}

pub fn number(value: std.json.Value) f64 {
    return switch (value) {
        .integer => |whole| @floatFromInt(whole),
        .float => |real| real,
        else => std.math.nan(f64),
    };
}

const Endpoint = struct {
    svc: *routing.api.service.Service,
    arena: routing.infra.arena.Arena,
    scratch: routing.infra.arena.Arena,
    client: ?*io.Client = null,

    fn init(svc: *routing.api.service.Service) Endpoint {
        return .{ .svc = svc, .arena = .init(testing.allocator, .{}), .scratch = .init(testing.allocator, .{}) };
    }

    fn deinit(self: *Endpoint) void {
        self.arena.deinit();
        self.scratch.deinit();
    }

    /// Post a request and parse the answer into `a`.
    fn post(self: *Endpoint, a: std.mem.Allocator, path: []const u8, body: []const u8, status: u16) !std.json.ObjectMap {
        const res = try self.send(path, &.{}, body, status);
        return (try std.json.parseFromSliceLeaky(std.json.Value, a, res.body.items, .{ .allocate = .alloc_always })).object;
    }

    /// Post a request. The answer stays valid until the next one.
    pub fn send(self: *Endpoint, path: []const u8, headers: []const routing.server.http.Header, body: []const u8, status: u16) !routing.server.http.Response {
        const res = try self.ask(path, headers, body);
        errdefer std.debug.print("{s} {s}\n{d} {s}\n", .{ path, body, res.status, res.body.items });
        try testing.expectEqual(status, res.status);
        return res;
    }

    fn ask(self: *Endpoint, path: []const u8, headers: []const routing.server.http.Header, body: []const u8) !routing.server.http.Response {
        self.arena.reset();
        self.scratch.reset();
        var ctx: routing.server.http.Ctx = .{ .worker_id = 0, .arena = &self.arena, .scratch = &self.scratch, .client = self.client, .deadline = .none };
        const req: routing.server.http.Request = .{ .method = .POST, .target = path, .path = path, .query = &.{}, .headers = headers, .body = body, .keep_alive = false };
        var res: routing.server.http.Response = .{ .gpa = self.arena.allocator() };
        self.svc.handle(&ctx, &req, &res);
        if (res.held) |held| {
            defer held.release(held.context);
            try res.body.appendSlice(res.gpa, held.body);
            res.held = null;
        }
        return res;
    }
};

fn placesJson(a: std.mem.Allocator, points: []const routing.geo.PointLL) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (points, 0..) |point, i| try out.print(a, "{s}{{\"lat\":{d},\"lon\":{d}}}", .{ if (i == 0) "[" else ",", point.lat, point.lng });
    try out.append(a, ']');
    return out.items;
}

test "a guide that earlier routes filled in changes no answer" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var random = std.Random.DefaultPrng.init(112);
    const rng = random.random();
    const dataset = try townDataset(a, rng, 12, 12);
    var built = try Built.assembleWithOptions(dataset, .{ .scratch_dir = "", .workers = 2, .ordering = .{ .kind = .nested_dissection, .leaf_edges = 24 } });
    defer built.deinit();
    const view = &built.bundle.view;
    // Options without a metric never get one, so both ask with the same one.
    var metrics: routing.accel.cache.Cache = .{ .gpa = testing.allocator, .topology = &view.contraction.?, .settings = .{ .threads = 2, .window_ns = 0 }, .directory = null };
    try metrics.start();
    defer metrics.deinit();
    var services: [2]routing.api.service.Service = @splat(.{ .graph = view, .metrics = &metrics });
    var endpoints: [2]Endpoint = undefined;
    for (&services, &endpoints) |*svc, *endpoint| {
        svc.register(.route, routing.api.street_route.handle);
        endpoint.* = .init(svc);
    }
    defer for (&endpoints) |*endpoint| endpoint.deinit();
    const modes = [_][]const u8{ "auto", "truck", "bicycle", "pedestrian" };
    for (modes) |mode| try routing.api.street_route.prepare(&services[0], testing.allocator, try std.fmt.allocPrint(a, "{{\"costing\":\"{s}\"}}", .{mode}));
    metrics.settle();

    var goals: [6]routing.geo.PointLL = undefined;
    for (&goals) |*goal| goal.* = dataset.nodes[rng.uintLessThan(usize, dataset.nodes.len)].location;
    const extras = [_][]const u8{
        "",
        "\"alternates\":2,",
        "\"costing_options\":{\"auto\":{\"maneuver_penalty\":9},\"pedestrian\":{\"walkway_factor\":0.7}},",
        "\"date_time\":{\"type\":1,\"value\":\"2026-12-29T08:00\"},",
        "\"date_time\":{\"type\":2,\"value\":\"2026-12-29T08:00\"},",
    };
    // With room for all guides, and for a few of them.
    for ([_]usize{ 64 << 20, 1 << 20 }) |bytes| {
        const guides = try testing.allocator.create(routing.accel.kept.Cache);
        defer testing.allocator.destroy(guides);
        guides.* = .init(testing.allocator, bytes, .{});
        defer guides.deinit();
        services[1].guides = guides;
        defer services[1].guides = null;
        var found: usize = 0;
        for (0..500) |_| {
            const start = dataset.nodes[rng.uintLessThan(usize, dataset.nodes.len)].location;
            const goal = goals[rng.uintLessThan(usize, goals.len)];
            const stops = [3]routing.geo.PointLL{ start, goals[0], goal };
            const body = try std.fmt.allocPrint(a, "{{\"costing\":\"{s}\",{s}\"locations\":{s}}}", .{
                modes[rng.uintLessThan(usize, modes.len)],
                extras[rng.uintLessThan(usize, extras.len)],
                try placesJson(a, if (rng.uintLessThan(u8, 4) == 0) &stops else &.{ start, goal }),
            });
            const fresh = try endpoints[0].ask("/route", &.{}, body);
            const guided = try endpoints[1].send("/route", &.{}, body, fresh.status);
            errdefer std.debug.print("{s}\n", .{body});
            try testing.expectEqualStrings(fresh.body.items, guided.body.items);
            found += @intFromBool(fresh.status == 200);
        }
        try testing.expect(found > 300);
        try testing.expect(guides.counters.hits.load(.monotonic) > 100);
        try testing.expectEqual(bytes == 1 << 20, guides.counters.evicted.load(.monotonic) != 0);
        try testing.expect(guides.used() <= bytes);
    }
}

test "an answer that was kept has the bytes of a new one" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var random = std.Random.DefaultPrng.init(173);
    const rng = random.random();
    const dataset = try townDataset(a, rng, 8, 8);
    var built = try Built.assembleWithOptions(dataset, .{ .scratch_dir = "", .workers = 2 });
    defer built.deinit();
    const view = &built.bundle.view;
    var kept: routing.api.responses.Cache = .{ .gpa = testing.allocator, .max_bytes = 64 << 20, .least_ns = 0 };
    defer kept.deinit();
    var services: [2]routing.api.service.Service = @splat(.{ .graph = view, .matrix_threads = 2 });
    services[1].responses = &kept;
    var endpoints: [2]Endpoint = undefined;
    for (&services, &endpoints) |*svc, *endpoint| {
        svc.register(.route, routing.api.street_route.handle);
        svc.register(.isochrone, routing.api.isochrone_action.handle);
        svc.register(.sources_to_targets, routing.api.matrix_action.handle);
        svc.register(.trace_route, routing.api.trace_route_action.handle);
        svc.register(.locate, routing.api.locate_action.handle);
        endpoint.* = .init(svc);
    }
    defer for (&endpoints) |*endpoint| endpoint.deinit();

    const Asked = struct { path: []const u8, body: []const u8, kept: bool = true };
    var asked: std.ArrayList(Asked) = .empty;
    for (0..12) |i| {
        var places: [4]routing.geo.PointLL = undefined;
        for (&places) |*place| place.* = (try view.coordinate(@fromBackingInt(rng.uintLessThan(u32, @intCast(view.nodes.len))))).toPoint();
        const two = try placesJson(a, places[0..2]);
        const all = try placesJson(a, &places);
        const written = ([_][]const u8{ "json", "osrm", "pbf", "gpx" })[i % 4];
        try asked.append(a, .{ .path = "/route", .body = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"locations\":{s},\"format\":\"{s}\",\"id\":\"{d}\"}}", .{ two, written, i }) });
        try asked.append(a, .{ .path = "/route", .body = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"locations\":{s},\"date_time\":{{\"type\":1,\"value\":\"2026-12-28T08:{d:0>2}\"}}}}", .{ two, i }) });
        try asked.append(a, .{ .path = "/sources_to_targets", .body = try std.fmt.allocPrint(a, "{{\"costing\":\"pedestrian\",\"sources\":{s},\"targets\":{s}}}", .{ two, all }) });
        try asked.append(a, .{ .path = "/isochrone", .body = try std.fmt.allocPrint(a, "{{\"costing\":\"bicycle\",\"locations\":{s},\"contours\":[{{\"time\":{d}}}]}}", .{ try placesJson(a, places[0..1]), i + 1 }) });
        // A refusal.
        try asked.append(a, .{ .path = "/route", .body = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"locations\":{s}}}", .{try placesJson(a, places[0..1])}) });
        // The time of day changes these, and the last one is not worth it.
        try asked.append(a, .{ .kept = false, .path = "/route", .body = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"locations\":{s},\"date_time\":{{\"type\":0}}}}", .{two}) });
        try asked.append(a, .{ .kept = false, .path = "/locate", .body = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"locations\":{s}}}", .{two}) });
    }
    const seen = try a.alloc(bool, asked.items.len);
    @memset(seen, false);
    for (0..500) |_| {
        const i = rng.uintLessThan(usize, asked.items.len);
        const one = asked.items[i];
        const hits = kept.counters.hits.load(.monotonic);
        const fresh = try endpoints[0].ask(one.path, &.{}, one.body);
        const again = try endpoints[1].send(one.path, &.{}, one.body, fresh.status);
        try testing.expect(fresh.status == 200 or fresh.status == 400);
        const found = kept.counters.hits.load(.monotonic) != hits;
        try testing.expectEqual(one.kept and seen[i], found);
        seen[i] = true;
        // The same minute may have passed between the two.
        if (!one.kept) continue;
        try testing.expectEqualStrings(fresh.body.items, again.body.items);
        try testing.expectEqualStrings(fresh.content_type, again.content_type);
        try testing.expectEqual(fresh.extra_headers.items.len, again.extra_headers.items.len);
        for (fresh.extra_headers.items, again.extra_headers.items) |x, y| try testing.expectEqualStrings(x, y);
    }
}

test "searches stop once their client has left" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var random = std.Random.DefaultPrng.init(114);
    var built = try Built.assembleWithOptions(try townDataset(a, random.random(), 24, 24), .{ .scratch_dir = "", .workers = 2 });
    defer built.deinit();
    const view = &built.bundle.view;
    var svc: routing.api.service.Service = .{ .graph = view, .matrix_threads = 3 };
    svc.register(.route, routing.api.street_route.handle);
    svc.register(.isochrone, routing.api.isochrone_action.handle);
    svc.register(.sources_to_targets, routing.api.matrix_action.handle);
    var endpoint: Endpoint = .init(&svc);
    defer endpoint.deinit();
    const corners = [_]routing.geo.PointLL{
        (try view.coordinate(@fromBackingInt(@as(u32, 0)))).toPoint(),
        (try view.coordinate(@fromBackingInt(@as(u32, @intCast(view.nodes.len - 1))))).toPoint(),
    };
    const places = try placesJson(a, &corners);
    const listener = try io.Listener.listen(.loopback_any_port, .{});
    defer listener.close();
    const there = try io.Stream.connect(.loopback(try listener.port()));
    const here = try listener.accept();
    defer here.close();
    for ([_]struct { path: []const u8, body: []const u8 }{
        .{ .path = "/route", .body = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"locations\":{s}}}", .{places}) },
        .{ .path = "/isochrone", .body = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"locations\":{s},\"contours\":[{{\"time\":30}}]}}", .{try placesJson(a, corners[0..1])}) },
        .{ .path = "/sources_to_targets", .body = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"sources\":{s},\"targets\":{s}}}", .{ places, places }) },
    }, 0..) |asked, i| {
        // The first look is due at once.
        var client: io.Client = .{ .stream = here, .look_ns = .init(1) };
        endpoint.client = &client;
        if (i == 0) {
            _ = try endpoint.send(asked.path, &.{}, asked.body, 200);
            there.close();
            client.look_ns.store(1, .monotonic);
        }
        _ = try endpoint.send(asked.path, &.{}, asked.body, 504);
        try testing.expect(client.gone.load(.monotonic));
    }
}

test "every matrix cell is the route between its pair" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var random = std.Random.DefaultPrng.init(159);
    const rng = random.random();
    const dataset = try withLimits(a, rng, try townDataset(a, rng, 12, 12), true);
    var built = try Built.assembleWithOptions(dataset, .{ .scratch_dir = "", .workers = 2, .ordering = .{ .kind = .nested_dissection, .leaf_edges = 24 } });
    defer built.deinit();
    const view = &built.bundle.view;
    var cache: routing.accel.cache.Cache = .{ .gpa = testing.allocator, .topology = &view.contraction.?, .settings = .{ .threads = 2 }, .directory = null };
    try cache.start();
    defer cache.deinit();
    var svc: routing.api.service.Service = .{ .graph = view, .matrix_threads = 3 };
    svc.register(.route, routing.api.street_route.handle);
    svc.register(.isochrone, routing.api.isochrone_action.handle);
    svc.register(.sources_to_targets, routing.api.matrix_action.handle);
    var endpoint: Endpoint = .init(&svc);
    defer endpoint.deinit();

    var points: [13]routing.geo.PointLL = undefined;
    for (&points) |*point| point.* = dataset.nodes[rng.uintLessThan(usize, dataset.nodes.len)].location;
    const sources = points[0..6];
    const targets = points[6..];
    var found: usize = 0;
    var isochrones: [2]std.json.Value = undefined;
    svc.limits.isochrone.max_locations = 2;
    for ([_][]const u8{ "auto", "truck", "motor_scooter", "bicycle", "pedestrian" }) |mode| for ([_]bool{ false, true }) |with_metric| {
        svc.metrics = if (with_metric) &cache else null;
        if (with_metric) {
            try routing.api.street_route.prepare(&svc, testing.allocator, try std.fmt.allocPrint(a, "{{\"costing\":\"{s}\"}}", .{mode}));
            cache.settle();
        }
        const head = try std.fmt.allocPrint(a, "{{\"costing\":\"{s}\",\"id\":\"m\",\"sources\":{s},\"targets\":{s}", .{ mode, try placesJson(a, sources), try placesJson(a, targets) });
        const full = try endpoint.post(a, "/sources_to_targets", try std.fmt.allocPrint(a, "{s},\"shape_format\":\"polyline6\"}}", .{head}), 200);
        const slim = try endpoint.post(a, "/sources_to_targets", try std.fmt.allocPrint(a, "{s},\"verbose\":false}}", .{head}), 200);
        // The second one asks for no shapes, so tables fill it.
        if (with_metric) try testing.expect(cache.cells.?.ports.len != 0);
        try testing.expectEqualStrings("costmatrix", full.get("algorithm").?.string);
        try testing.expectEqualStrings("kilometers", full.get("units").?.string);
        for ([_][]const u8{ "polyline5", "geojson" }) |style| {
            const other = try endpoint.post(a, "/sources_to_targets", try std.fmt.allocPrint(a, "{s},\"shape_format\":\"{s}\"}}", .{ head, style }), 200);
            for (full.get("sources_to_targets").?.array.items, other.get("sources_to_targets").?.array.items) |lines, others| for (lines.array.items, others.array.items) |line, same| {
                const expected = try routing.geo.polyline.decodeAlloc(a, .polyline, 6, (line.object.get("shape") orelse continue).string);
                const written = same.object.get("shape").?;
                if (written == .string) {
                    for (expected, try routing.geo.polyline.decodeAlloc(a, .polyline, 5, written.string)) |x, y| try testing.expect(@abs(x.lng - y.lng) < 1.1e-5 and @abs(x.lat - y.lat) < 1.1e-5);
                } else for (expected, written.object.get("coordinates").?.array.items) |x, y| {
                    try testing.expect(@abs(x.lng - number(y.array.items[0])) < 1.1e-6 and @abs(x.lat - number(y.array.items[1])) < 1.1e-6);
                }
            };
        }
        try testing.expectEqualStrings("m", slim.get("id").?.string);
        // Tables fill isochrones as well, and the lines stay where they are.
        isochrones[@intFromBool(with_metric)] = (try endpoint.post(a, "/isochrone", try std.fmt.allocPrint(a, "{{\"costing\":\"{s}\",\"locations\":{s},\"polygons\":true,\"denoise\":0,\"generalize\":0,\"contours\":[{{\"time\":1}},{{\"time\":3}},{{\"distance\":0.6}}]}}", .{ mode, try placesJson(a, sources[0..2]) }), 200)).get("features").?;
        if (with_metric) for (isochrones[0].array.items, isochrones[1].array.items) |one, other| for (points) |point| {
            try testing.expectEqual(covers(one.object.get("geometry").?.object, point), covers(other.object.get("geometry").?.object, point));
        };
        try testing.expectEqual(sources.len, full.get("sources").?.array.items.len);
        try testing.expectEqual(targets.len, full.get("targets").?.array.items.len);
        const rows = full.get("sources_to_targets").?.array.items;
        const parts = slim.get("sources_to_targets").?.object;
        try testing.expectEqual(sources.len, rows.len);
        try testing.expect(parts.get("shapes") == null);
        for (rows, sources, 0..) |row, from, i| for (row.array.items, targets, 0..) |value, to, j| {
            const cell = value.object;
            try testing.expectEqual(@as(i64, @intCast(i)), cell.get("from_index").?.integer);
            try testing.expectEqual(@as(i64, @intCast(j)), cell.get("to_index").?.integer);
            const duration = parts.get("durations").?.array.items[i].array.items[j];
            const distance = parts.get("distances").?.array.items[i].array.items[j];
            const body = try std.fmt.allocPrint(a, "{{\"costing\":\"{s}\",\"directions_type\":\"none\",\"locations\":{s}}}", .{ mode, try placesJson(a, &.{ from, to }) });
            if (cell.get("time").? == .null) {
                try testing.expect(cell.get("cost").? == .null and duration == .null and distance == .null);
                _ = try endpoint.post(a, "/route", body, 400);
                continue;
            }
            const trip = (try endpoint.post(a, "/route", body, 200)).get("trip").?.object;
            const summary = trip.get("summary").?.object;
            try testing.expectEqual(number(summary.get("cost").?), number(cell.get("cost").?));
            try testing.expectEqual(@floor(number(summary.get("time").?)), number(cell.get("time").?));
            try testing.expectApproxEqAbs(number(summary.get("length").?), number(cell.get("distance").?), 0.0021);
            try testing.expectEqual(number(cell.get("time").?), number(duration));
            try testing.expectEqual(number(cell.get("distance").?), number(distance));
            try testing.expectEqualStrings(trip.get("legs").?.array.items[0].object.get("shape").?.string, cell.get("shape").?.string);
            try testing.expect(cell.get("begin_heading") != null and cell.get("end_lon") != null);
            found += 1;
        };
    };
    try testing.expect(found > 200);
}

test "a server reads ahead at its start where requests went before" {
    const Current = routing.api.dataset.Current;
    const recent_places = routing.graph.recent;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var random = std.Random.DefaultPrng.init(104);
    const town = try townDataset(a, random.random(), 12, 12);
    var built = try Built.assembleWithOptions(town, .{ .scratch_dir = "", .workers = 2, .ordering = .{ .kind = .nested_dissection, .leaf_edges = 24 } });
    defer built.deinit();
    const path = try std.fmt.allocPrint(a, "{s}/bundle", .{built.name});
    const directory = try io.Directory.open(path);
    defer directory.close();
    defer directory.deleteFile(recent_places.filename) catch {};

    var stopping: std.atomic.Value(bool) = .init(false);
    const settings: routing.api.dataset.Settings = .{ .path = path, .recent_places = 3 };
    const corners = [_]routing.geo.PointLL{ town.nodes[0].location, town.nodes[town.nodes.len - 1].location };
    const places = try placesJson(a, &corners);
    const body = try std.fmt.allocPrint(a, "{{\"costing\":\"pedestrian\",\"sources\":{s},\"targets\":{s}}}", .{ places, places });
    var before: []const recent_places.Place = undefined;
    {
        var current = try Current.init(testing.allocator, settings, 1, &stopping, null);
        defer current.deinit();
        const graphs = [_]routing.api.regions.Region{.{ .datasets = &current }};
        var svc: routing.api.service.Service = .{ .graphs = &graphs };
        svc.register(.sources_to_targets, routing.api.matrix_action.handle);
        var endpoint = Endpoint.init(&svc);
        defer endpoint.deinit();
        _ = try endpoint.post(a, "/sources_to_targets", body, 200);
        // It has not read the list of the run before, so it keeps that one.
        try current.keepRecent();
        try testing.expectEqual(@as(?[]recent_places.Place, null), try recent_places.read(a, directory));
        try current.active.raw.warm(settings, &stopping);
        try current.keepRecent();
        before = (try recent_places.read(a, directory)).?;
        try testing.expectEqual(2, before.len);
        // Nobody asked for anything since, so there is nothing to write.
        try directory.deleteFile(recent_places.filename);
        try current.keepRecent();
        try testing.expectEqual(@as(?[]recent_places.Place, null), try recent_places.read(a, directory));
        try recent_places.write(a, directory, before);
    }

    var current = try Current.init(testing.allocator, settings, 1, &stopping, null);
    defer current.deinit();
    try current.active.raw.warm(settings, &stopping);
    const view = &current.active.raw.bundle.view;
    const after = try current.active.raw.recent.?.places(a, view.coordinates.?, 3);
    try testing.expectEqual(before.len, after.len);
    for (before, after) |one, other| try testing.expectEqual(one.minute, other.minute);
    const nodes = current.active.raw.bundle.recordSpan(.nodes, 1, 3).?;
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(view.nodes[1..3]), current.active.raw.bundle.mappings.get(.nodes).bytes[nodes.offset..][0..nodes.len]);
    // Every cell can be read, whatever the list says.
    var done: std.DynamicBitSetUnmanaged = try .initEmpty(a, view.dissection_cells.?.len);
    for (0..view.dissection_cells.?.len + 1) |cell| current.active.raw.bundle.warmCell(@intCast(cell), &done, &stopping);
    try testing.expectEqual(done.bit_length, done.count());

    // A new graph gets the places from the old one, not from the file.
    try directory.writeAtomic(recent_places.filename, "broken");
    var svc: routing.api.service.Service = .{};
    var report: routing.api.dataset.Report = .{};
    try current.reload(&svc, &report);
    const later = try current.active.raw.recent.?.places(a, current.active.raw.bundle.view.coordinates.?, 3);
    try testing.expectEqual(before.len, later.len);
    // A broken list is replaced by the next one.
    try current.keepRecent();
    try testing.expectEqual(before.len, (try recent_places.read(a, directory)).?.len);
}

/// Serves the files of a bundle in ranges, as a store of objects does.
const SectionServer = struct {
    bundle: std.atomic.Value(*const routing.graph.reader.Bundle),
    calls: std.atomic.Value(u32) = .init(0),
    down: std.atomic.Value(bool) = .init(false),
    /// Refuse the long ranges of the worker that fetches the rest.
    short_only: std.atomic.Value(bool) = .init(false),

    fn handle(context: *anyopaque, _: *routing.server.http.Ctx, req: *const routing.server.http.Request, res: *routing.server.http.Response) void {
        const self: *SectionServer = @ptrCast(@alignCast(context));
        self.reply(req, res) catch {
            res.status = 503;
            res.body.clearRetainingCapacity();
        };
    }

    fn reply(self: *SectionServer, req: *const routing.server.http.Request, res: *routing.server.http.Response) !void {
        if (self.down.load(.acquire)) return error.Down;
        const kind = for (std.enums.values(format.SectionKind)) |kind| {
            if (std.mem.eql(u8, kind.filename(), std.fs.path.basename(req.path))) break kind;
        } else return error.UnknownFile;
        const bytes = self.bundle.load(.acquire).mappings.get(kind).bytes;
        const range = (req.header("range") orelse return error.MissingRange)["bytes=".len..];
        const dash = std.mem.indexOfScalar(u8, range, '-') orelse return error.InvalidRange;
        const first = try std.fmt.parseUnsigned(usize, range[0..dash], 10);
        const last = try std.fmt.parseUnsigned(usize, range[dash + 1 ..], 10);
        if (first > last or last >= bytes.len) return error.InvalidRange;
        if (routing.graph.range_cache.later.contains(kind) and self.short_only.load(.acquire) and last - first >= routing.graph.range_manifest.extent_size) return error.Refused;
        _ = self.calls.fetchAdd(1, .monotonic);
        res.status = 206;
        res.content_type = "application/octet-stream";
        try res.addHeader(try std.fmt.allocPrint(res.gpa, "Content-Range: bytes {d}-{d}/{d}", .{ first, last, bytes.len }));
        try res.writeBody(bytes[first .. last + 1]);
    }
};

test "a graph is served while it is being fetched" {
    const Current = routing.api.dataset.Current;
    const range_manifest = routing.graph.range_manifest;
    const Bundle = routing.graph.reader.Bundle;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var random = std.Random.DefaultPrng.init(105);
    // Every street has a long name of its own, so that they fill many extents.
    var town = try townDataset(a, random.random(), 36, 36);
    const ways = try a.dupe(gurka.OsmWay, town.ways);
    for (ways, 0..) |*way, i| {
        var tags: std.ArrayList(gurka.Tag) = .empty;
        for (way.tags) |tag| if (!std.mem.eql(u8, tag.key, "name")) try tags.append(a, tag);
        var name: [200]u8 = undefined;
        for (&name) |*letter| letter.* = random.random().intRangeAtMost(u8, 'a', 'z');
        try tags.append(a, .{ .key = "name", .value = try std.fmt.allocPrint(a, "Street {d} {s}", .{ i, name }) });
        way.tags = tags.items;
    }
    town.ways = ways;
    const options: build.assemble.Options = .{ .scratch_dir = "", .workers = 2, .ordering = .{ .kind = .nested_dissection, .leaf_edges = 24 } };
    var built = try Built.assembleWithOptions(town, options);
    defer built.deinit();
    var newer = try Built.assembleWithOptions(try townDataset(a, random.random(), 6, 6), options);
    defer newer.deinit();
    try testing.expect(built.bundle.mappings.get(.cold).bytes.len > 6 * range_manifest.extent_size);

    const copy = try built.root.createChild("copy");
    defer built.root.deleteTree("copy") catch {};
    defer copy.close();
    const manifest = try range_manifest.encode(a, &built.bundle, .none);
    try copy.writeAtomic("manifest", manifest);
    const root = try std.fmt.allocPrint(a, "{s}/copy", .{built.name});

    var sections: SectionServer = .{ .bundle = .init(&built.bundle), .short_only = .init(true) };
    var server = routing.server.http.Server.init(testing.allocator, .{ .address = .loopback_any_port, .threads = 2 }, .{ .context = &sections, .handle = SectionServer.handle });
    try server.start();
    defer server.stop();

    var stopping: std.atomic.Value(bool) = .init(false);
    const settings: routing.api.dataset.Settings = .{
        .path = root,
        .recent_places = 3,
        .origin = .{
            .url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/graph", .{server.port}),
            .manifest = try std.fmt.allocPrint(a, "{s}/manifest", .{root}),
            .retry_ms = 50,
        },
    };
    const kept = try std.fmt.allocPrint(a, "{s}/{s}", .{ root, std.fmt.bytesToHex(range_manifest.digest(manifest), .lower) });
    var whole: routing.api.service.Service = .{ .graph = &built.bundle.view };
    var svc: routing.api.service.Service = .{};
    for ([_]*routing.api.service.Service{ &whole, &svc }) |each| {
        each.register(.route, routing.api.street_route.handle);
        each.register(.locate, routing.api.locate_action.handle);
        each.register(.isochrone, routing.api.isochrone_action.handle);
        each.register(.trace_route, routing.api.trace_route_action.handle);
        each.register(.trace_attributes, routing.api.trace_attributes_action.handle);
    }
    var asked: std.ArrayList([2][]const u8) = .empty;
    for (0..40) |i| {
        const ends = [_]routing.geo.PointLL{ town.nodes[random.random().uintLessThan(usize, town.nodes.len)].location, town.nodes[random.random().uintLessThan(usize, town.nodes.len)].location };
        const costing = ([_][]const u8{ "auto", "bicycle", "pedestrian" })[i % 3];
        const places = try placesJson(a, &ends);
        try asked.append(a, .{ "/route", try std.fmt.allocPrint(a, "{{\"costing\":\"{s}\",\"locations\":{s}}}", .{ costing, places }) });
        if (i % 4 == 0) {
            try asked.append(a, .{ "/locate", try std.fmt.allocPrint(a, "{{\"costing\":\"{s}\",\"verbose\":true,\"locations\":{s}}}", .{ costing, places }) });
            try asked.append(a, .{ "/isochrone", try std.fmt.allocPrint(a, "{{\"costing\":\"{s}\",\"locations\":{s},\"contours\":[{{\"time\":3}}]}}", .{ costing, try placesJson(a, ends[0..1]) }) });
            for ([_][]const u8{ "/trace_route", "/trace_attributes" }) |path|
                try asked.append(a, .{ path, try std.fmt.allocPrint(a, "{{\"costing\":\"{s}\",\"shape_match\":\"map_snap\",\"trace_options\":{{\"breakage_distance\":9000}},\"shape\":{s}}}", .{ costing, places }) });
        }
    }
    var local = Endpoint.init(&whole);
    defer local.deinit();
    {
        var current = try Current.init(testing.allocator, settings, 1, &stopping, null);
        defer current.deinit();
        const graphs = [_]routing.api.regions.Region{.{ .datasets = &current }};
        svc.graphs = &graphs;
        var endpoint = Endpoint.init(&svc);
        defer endpoint.deinit();
        const start = current.active.raw.fetched().?;
        try testing.expect(start.present < start.total);
        try testing.expectError(error.IncompleteBundle, Bundle.open(kept));

        // A request that needs more than what is here waits no longer than
        // for the attempts, and the next one works again.
        sections.down.store(true, .release);
        var late: usize = 0;
        for (asked.items) |request| {
            const expected = try local.ask(request[0], &.{}, request[1]);
            const found = try endpoint.ask(request[0], &.{}, request[1]);
            if (found.status == 504) {
                late += 1;
            } else try testing.expectEqualStrings(expected.body.items, found.body.items);
        }
        try testing.expect(late > asked.items.len / 2);
        sections.down.store(false, .release);

        var routes: usize = 0;
        for (asked.items) |request| {
            const expected = try local.ask(request[0], &.{}, request[1]);
            const found = try endpoint.send(request[0], &.{}, request[1], expected.status);
            try testing.expectEqualStrings(expected.body.items, found.body.items);
            if (expected.status == 200) routes += 1;
        }
        try testing.expect(routes > asked.items.len / 2);
        const used = current.active.raw.fetched().?;
        try testing.expect(used.present > start.present and used.present < used.total);

        // The same manifest is the same graph.
        var report: routing.api.dataset.Report = .{};
        try current.reload(&svc, &report);
        try testing.expect(report.unchanged);
        try testing.expectEqual(0, current.reloads.load(.monotonic));

        sections.short_only.store(false, .release);
        const marker = routing.graph.range_cache.incomplete_marker;
        for (0..600) |_| {
            (current.active.raw.directory.readFile(marker) catch break).close();
            io.sleepMs(50);
        } else return error.StillIncomplete;
        const all = current.active.raw.fetched().?;
        try testing.expectEqual(all.total, all.present);
        sections.down.store(true, .release);
        for (asked.items) |request| {
            const expected = try local.ask(request[0], &.{}, request[1]);
            try testing.expectEqualStrings(expected.body.items, (try endpoint.ask(request[0], &.{}, request[1])).body.items);
        }
    }

    // Now it is a bundle like any other, and the server starts without the
    // origin.
    {
        var bundle = try Bundle.openVerified(kept, .none, null);
        defer bundle.close();
        for (std.enums.values(format.SectionKind)) |kind| try testing.expectEqualSlices(u8, built.bundle.mappings.get(kind).bytes, bundle.mappings.get(kind).bytes);
    }
    const calls = sections.calls.load(.acquire);
    var current = try Current.init(testing.allocator, settings, 1, &stopping, null);
    defer current.deinit();
    try testing.expectEqual(calls, sections.calls.load(.acquire));

    // A new manifest that cannot be fetched leaves the old graph in place.
    const next = try range_manifest.encode(a, &newer.bundle, .none);
    try copy.writeAtomic("manifest", next);
    var report: routing.api.dataset.Report = .{};
    try testing.expect(std.meta.isError(current.reload(&svc, &report)));
    try testing.expectEqualSlices(u8, &built.bundle.view.dataset_uuid, &current.active.raw.bundle.view.dataset_uuid);
    sections.bundle.store(&newer.bundle, .release);
    sections.down.store(false, .release);
    try current.reload(&svc, &report);
    try testing.expect(!report.unchanged);
    try testing.expectEqual(newer.bundle.view.edges.len, current.active.raw.bundle.view.edges.len);
}

test "a new graph takes over without an error, and a broken one is refused" {
    const Current = routing.api.dataset.Current;
    const http = routing.server.http;
    const Arena = routing.infra.arena.Arena;
    const worker_count = 4;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var random = std.Random.DefaultPrng.init(106);
    const rng = random.random();
    const towns = [2]gurka.Dataset{ try townDataset(a, rng, 12, 12), try townDataset(a, rng, 12, 12) };
    const order: build.assemble.Options = .{ .scratch_dir = "", .workers = 2, .ordering = .{ .kind = .nested_dissection, .leaf_edges = 24 } };
    var first = try Built.assembleWithOptions(towns[0], order);
    defer first.deinit();
    var second = try Built.assembleWithOptions(towns[1], order);
    defer second.deinit();
    var broken = try Built.assembleWithOptions(towns[1], order);
    defer broken.deinit();
    const paths = [2][]const u8{ try std.fmt.allocPrint(a, "{s}/bundle", .{first.name}), try std.fmt.allocPrint(a, "{s}/bundle", .{second.name}) };

    const parent = try io.Directory.open(".");
    defer parent.close();
    const kept = try parent.temporaryChild();
    defer parent.deleteDir(&kept.name) catch {};
    defer kept.dir.close();
    defer io.walkFiles(&kept.name, kept.dir, struct {
        fn visit(dir: io.Directory, path: []const u8) void {
            const name = testing.allocator.dupeSentinel(u8, std.fs.path.basename(path), 0) catch return;
            defer testing.allocator.free(name);
            dir.deleteFile(name) catch {};
        }
    }.visit);

    var stopping: std.atomic.Value(bool) = .init(false);
    var current = try Current.init(testing.allocator, .{
        .path = paths[1],
        .metric_bytes = 1 << 30,
        .metric_dir = &kept.name,
        .metric_threads = 2,
        .metric_preload = &.{"{\"costing\":\"auto\"}"},
    }, worker_count + 2, &stopping, null);
    defer current.deinit();
    const graphs = [_]routing.api.regions.Region{.{ .datasets = &current }};
    var svc: routing.api.service.Service = .{ .graphs = &graphs };
    svc.register(.route, routing.api.street_route.handle);
    var report: routing.api.dataset.Report = .{};

    const Client = struct {
        svc: *routing.api.service.Service,
        worker: usize,
        body: []const u8,
        expected: *const [2][]const u8,
        done: *const std.atomic.Value(bool),
        answers: *[2]std.atomic.Value(u64),
        wrong: *std.atomic.Value(u64),

        fn ask(service: *routing.api.service.Service, worker: usize, arena: *Arena, scratch: *Arena, body: []const u8) http.Response {
            arena.reset();
            scratch.reset();
            var ctx: http.Ctx = .{ .worker_id = worker, .arena = arena, .scratch = scratch, .deadline = .none };
            const req: http.Request = .{ .method = .POST, .target = "/route", .path = "/route", .query = &.{}, .headers = &.{}, .body = body, .keep_alive = false };
            var res: http.Response = .{ .gpa = arena.allocator() };
            service.handle(&ctx, &req, &res);
            return res;
        }

        fn run(self: @This()) void {
            var arena = Arena.init(testing.allocator, .{});
            defer arena.deinit();
            var scratch = Arena.init(testing.allocator, .{});
            defer scratch.deinit();
            while (!self.done.load(.acquire)) {
                const res = ask(self.svc, self.worker, &arena, &scratch, self.body);
                const which: ?usize = for (self.expected, 0..) |text, i| {
                    if (res.status == 200 and std.mem.eql(u8, text, res.body.items)) break i;
                } else null;
                _ = (if (which) |i| &self.answers[i] else self.wrong).fetchAdd(1, .monotonic);
            }
        }
    };

    var arena = Arena.init(testing.allocator, .{});
    defer arena.deinit();
    var scratch = Arena.init(testing.allocator, .{});
    defer scratch.deinit();
    // A drive that both towns allow, but not in the same way.
    var expected: [2][]const u8 = undefined;
    const body = for (0..40) |_| {
        const ends = [2]routing.geo.PointLL{ towns[0].nodes[rng.uintLessThan(usize, 72)].location, towns[0].nodes[72 + rng.uintLessThan(usize, 72)].location };
        const text = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"locations\":{s}}}", .{try placesJson(a, &ends)});
        var statuses: [2]u16 = undefined;
        for (paths, &expected, &statuses) |path, *answer, *status| {
            current.settings.path = path;
            try current.reload(&svc, &report);
            // The metric was ready before the graph was.
            try testing.expect(current.active.raw.metrics.?.idle());
            try testing.expectEqual(0, current.active.raw.metrics.?.counters.failed.load(.monotonic));
            const res = Client.ask(&svc, worker_count, &arena, &scratch, text);
            status.* = res.status;
            answer.* = try a.dupe(u8, res.body.items);
        }
        if (statuses[0] == 200 and statuses[1] == 200 and !std.mem.eql(u8, expected[0], expected[1])) break text;
    } else return error.MissingTestRoute;

    var done: std.atomic.Value(bool) = .init(false);
    var answers: [2]std.atomic.Value(u64) = @splat(.init(0));
    var wrong: std.atomic.Value(u64) = .init(0);
    var threads: [worker_count]std.Thread = undefined;
    for (&threads, 0..) |*thread, worker| thread.* = try std.Thread.spawn(.{}, Client.run, .{Client{
        .svc = &svc,
        .worker = worker,
        .body = body,
        .expected = &expected,
        .done = &done,
        .answers = &answers,
        .wrong = &wrong,
    }});
    {
        defer {
            done.store(true, .release);
            for (threads) |thread| thread.join();
        }
        const before = current.reloads.load(.monotonic);
        for (0..50) |round| {
            const which = round % 2;
            current.settings.path = paths[which];
            try current.reload(&svc, &report);
            // Let some requests start on it before the next one.
            const seen = answers[which].load(.monotonic);
            const patience: io.Deadline = .fromNowMs(60_000);
            while (answers[which].load(.monotonic) < seen + worker_count and !patience.expired()) io.sleepMs(1);
        }
        try testing.expectEqual(before + 50, current.reloads.load(.monotonic));

        // A bundle that is cut short, then one with a section of another.
        const file = try std.fmt.allocPrint(a, "{s}/bundle/{s}", .{ broken.name, format.SectionKind.edges.filename() });
        const whole = try io.readFileAlloc(a, file, std.math.maxInt(u32));
        const active = current.active.raw;
        current.settings.path = try std.fmt.allocPrint(a, "{s}/bundle", .{broken.name});
        // Files that are mapped are replaced, not written to.
        const dir = try broken.root.child("bundle");
        defer dir.close();
        try dir.deleteFile(format.SectionKind.edges.filename());
        try io.writeFile(file, whole[0 .. whole.len / 2]);
        try testing.expect(std.meta.isError(current.reload(&svc, &report)));
        try testing.expectEqualStrings(format.SectionKind.edges.filename(), report.section.?);
        const foreign = try a.dupe(u8, whole);
        foreign[@offsetOf(format.SectionHeader, "dataset_uuid")] ^= 0xff;
        try io.writeFile(file, foreign);
        try testing.expect(std.meta.isError(current.reload(&svc, &report)));
        try io.writeFile(file, whole);
        const good = current.settings.path;
        current.settings.path = "missing-bundle";
        try testing.expectError(error.FileNotFound, current.reload(&svc, &report));
        try testing.expectEqual(null, report.section);
        try testing.expectEqual(active, current.active.raw);

        // The operator's side of the same.
        var admin: routing.api.admin.Admin = .{ .graphs = &graphs, .svc = &svc, .worker = worker_count + 1 };
        const handler = admin.handler();
        const Call = struct { method: http.Method, path: []const u8, bundle: []const u8, status: u16 };
        for ([_]Call{
            .{ .method = .POST, .path = "/reload", .bundle = "missing-bundle", .status = 500 },
            .{ .method = .GET, .path = "/reload", .bundle = good, .status = 405 },
            .{ .method = .GET, .path = "/route", .bundle = good, .status = 404 },
            .{ .method = .GET, .path = "/status", .bundle = good, .status = 200 },
            .{ .method = .POST, .path = "/reload", .bundle = paths[0], .status = 200 },
        }) |call| {
            current.settings.path = call.bundle;
            arena.reset();
            var ctx: http.Ctx = .{ .worker_id = 0, .arena = &arena, .scratch = null, .deadline = .none };
            const req: http.Request = .{ .method = call.method, .target = call.path, .path = call.path, .query = &.{}, .headers = &.{}, .body = "", .keep_alive = false };
            var res: http.Response = .{ .gpa = arena.allocator() };
            handler.handle(handler.context, &ctx, &req, &res);
            errdefer std.debug.print("{t} {s}: {d} {s}\n", .{ call.method, call.path, res.status, res.body.items });
            try testing.expectEqual(call.status, res.status);
            if (res.body.items.len == 0) continue;
            const root = (try std.json.parseFromSliceLeaky(std.json.Value, a, res.body.items, .{ .allocate = .alloc_always })).object;
            try testing.expectEqual(32, root.get("dataset").?.string.len);
            if (call.status == 500) try testing.expectEqualStrings("FileNotFound", root.get("error").?.string) else try testing.expect(root.get("error") == null);
        }

        // The counters of the graph that is served come with the server's own.
        const metrics = routing.server.metrics;
        var counters: metrics.Counters = try .init(testing.allocator, 1, &routing.api.service.action_names);
        defer counters.deinit(testing.allocator);
        admin.counters = &counters;
        arena.reset();
        var ctx: http.Ctx = .{ .worker_id = 0, .arena = &arena, .scratch = null, .deadline = .none };
        const req: http.Request = .{ .method = .GET, .target = "/metrics", .path = "/metrics", .query = &.{}, .headers = &.{}, .body = "", .keep_alive = false };
        var res: http.Response = .{ .gpa = arena.allocator() };
        handler.handle(handler.context, &ctx, &req, &res);
        try testing.expectEqual(200, res.status);
        const samples = try metrics.parseText(a, res.body.items);
        try testing.expect(samples.get("zr_dataset_reloads_total").? > 0);
    }
    try testing.expectEqual(0, wrong.load(.monotonic));
    for (&answers) |*count| try testing.expect(count.load(.monotonic) >= 25 * worker_count);

    stopping.store(true, .release);
    try testing.expectError(error.Cancelled, current.reload(&svc, &report));
}

/// Serves the map data that `zr refresh` downloads.
const Publisher = struct {
    data: []const u8 = "",
    checksum: []const u8 = "",
    downloads: std.atomic.Value(u32) = .init(0),

    fn put(self: *Publisher, a: std.mem.Allocator, data: []const u8) !void {
        var digest: [16]u8 = undefined;
        std.crypto.hash.Md5.hash(data, &digest, .{});
        self.data = data;
        self.checksum = try std.fmt.allocPrint(a, "{s}  town-latest.osm.pbf\n", .{std.fmt.bytesToHex(digest, .lower)});
    }

    fn handle(context: *anyopaque, _: *routing.server.http.Ctx, req: *const routing.server.http.Request, res: *routing.server.http.Response) void {
        const self: *Publisher = @ptrCast(@alignCast(context));
        self.answer(req, res) catch {
            res.status = 500;
        };
    }

    fn answer(self: *Publisher, req: *const routing.server.http.Request, res: *routing.server.http.Response) !void {
        if (std.mem.eql(u8, req.path, "/town-latest.osm.pbf.md5")) return res.body.appendSlice(res.gpa, self.checksum);
        if (std.mem.eql(u8, req.path, "/town-latest.osm.pbf")) {
            res.status = 302;
            return res.addHeader("Location: /town-261228.osm.pbf");
        }
        if (!std.mem.eql(u8, req.path, "/town-261228.osm.pbf")) {
            res.status = 404;
            return;
        }
        _ = self.downloads.fetchAdd(1, .monotonic);
        try res.body.appendSlice(res.gpa, self.data);
    }
};

test "newer data takes over while requests go on, and goes away again" {
    const http = routing.server.http;
    const refresh = routing.cli.refresh;
    const Current = routing.api.dataset.Current;
    const worker_count = 3;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const parent = try io.Directory.open(".");
    defer parent.close();
    const scratch = try parent.temporaryChild();
    defer parent.deleteTree(&scratch.name) catch {};
    defer scratch.dir.close();

    var random = std.Random.DefaultPrng.init(237);
    var towns: [3][]const u8 = undefined;
    var places: [2]routing.geo.PointLL = undefined;
    // The second town ends halfway, so the way to the other place is shorter there.
    for (&towns, [_]usize{ 10, 5, 10 }, 0..) |*bytes, height, i| {
        const town = try townDataset(a, random.random(), 10, height);
        if (height == 10) places = .{ town.nodes[11].location, town.nodes[88].location };
        const name = try std.fmt.allocPrint(a, "{s}/town-{d}.osm.pbf", .{ scratch.name, i });
        try town.writePbf(a, name);
        bytes.* = try io.readFileAlloc(a, name, 1 << 26);
    }
    // On foot every street of a town is open, so all of them have an answer.
    const body = try std.fmt.allocPrint(a, "{{\"costing\":\"pedestrian\",\"locations\":{s}}}", .{try placesJson(a, &places)});
    const corpus = try std.fmt.allocPrint(a, "{s}/corpus.jsonl", .{scratch.name});
    try io.writeFile(corpus, body);

    var publisher: Publisher = .{};
    try publisher.put(a, towns[0]);
    var origin = http.Server.init(testing.allocator, .{ .address = .loopback(0), .threads = 1 }, .{ .context = &publisher, .handle = Publisher.handle });
    try origin.start();
    defer origin.stop();
    const source = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/town-latest.osm.pbf", .{origin.port});

    var svc: routing.api.service.Service = .{};
    svc.register(.route, routing.api.street_route.handle);
    const graph_settings: routing.api.dataset.Settings = .{
        .path = "",
        .metric_bytes = 1 << 30,
        .metric_threads = 2,
        .metric_preload = &.{"{\"costing\":\"auto\"}"},
    };
    var settings: refresh.Settings = .{
        .directory = &scratch.name,
        .sources = &.{source},
        .build = .{ .work_dir = "", .workers = 2, .order = .nested_dissection },
        .graph = graph_settings,
        .corpus = corpus,
        .corpus_share = 1,
    };
    var found: refresh.Diagnostic = .{};
    // The first graph is checked by itself, and there is no server to tell.
    try testing.expectEqual(refresh.Outcome.published, try refresh.run(a, testing.allocator, settings, &svc, null, &found));
    try testing.expectEqual(1, found.share.?);
    try testing.expectEqual(refresh.Outcome.unchanged, try refresh.run(a, testing.allocator, settings, &svc, null, &found));
    try testing.expectEqual(1, publisher.downloads.load(.monotonic));
    try testing.expectError(error.NoPreviousGraph, refresh.rollback(a, testing.allocator, settings, null, &found));

    var stopping: std.atomic.Value(bool) = .init(false);
    var served = graph_settings;
    served.path = try std.fmt.allocPrint(a, "{s}/current", .{scratch.name});
    var current = try Current.init(testing.allocator, served, worker_count + 1, &stopping, null);
    defer current.deinit();
    var public_svc = svc;
    const graphs = [_]routing.api.regions.Region{.{ .datasets = &current }};
    public_svc.graphs = &graphs;
    var server = http.Server.init(testing.allocator, .{ .address = .loopback(0), .threads = worker_count }, public_svc.handler());
    try server.start();
    defer server.stop();
    var admin: routing.api.admin.Admin = .{ .graphs = &graphs, .svc = &public_svc, .worker = worker_count };
    var operator = http.Server.init(testing.allocator, .{ .address = .loopback(0), .threads = 1 }, admin.handler());
    try operator.start();
    defer operator.stop();
    settings.reload = .{ .address = .loopback(operator.port), .host = "localhost" };
    const first = current.active.raw.bundle.view.dataset_uuid;

    const Load = struct {
        port: u16,
        body: []const u8,
        done: std.atomic.Value(bool) = .init(false),
        good: std.atomic.Value(u64) = .init(0),
        bad: std.atomic.Value(u64) = .init(0),

        fn run(self: *@This()) void {
            var client = routing.cli.diff.Client.init(.{ .address = .loopback(self.port), .host = "localhost" }, 60_000) catch return;
            defer client.deinit(testing.allocator);
            while (!self.done.load(.acquire)) {
                const response = client.exchange(testing.allocator, .{ .path = "/route", .body = self.body, .number = 0 }) catch |err| {
                    std.debug.print("a request failed with {t}\n", .{err});
                    _ = self.bad.fetchAdd(1, .monotonic);
                    continue;
                };
                if (response.status != 200) std.debug.print("{d} {s}\n", .{ response.status, response.body });
                _ = (if (response.status == 200) &self.good else &self.bad).fetchAdd(1, .monotonic);
            }
        }
    };
    var load: Load = .{ .port = server.port, .body = body };
    var threads: [2]std.Thread = undefined;
    for (&threads) |*thread| thread.* = try std.Thread.spawn(.{}, Load.run, .{&load});
    {
        defer {
            load.done.store(true, .release);
            for (threads) |thread| thread.join();
        }
        // The data arrives damaged.
        try publisher.put(a, towns[1]);
        const damaged = try a.dupe(u8, towns[1]);
        damaged[damaged.len / 2] ^= 1;
        publisher.data = damaged;
        try testing.expectError(error.ChecksumMismatch, refresh.run(a, testing.allocator, settings, &svc, null, &found));
        try testing.expectEqual(refresh.Step.download, found.step);
        // It arrives whole, but the ways are no longer as long as they were.
        publisher.data = towns[1];
        try testing.expectError(error.AnswersChanged, refresh.run(a, testing.allocator, settings, &svc, null, &found));
        try testing.expectEqual(refresh.Step.compare, found.step);
        try testing.expect(found.share.? < 1);
        const listening = settings.reload;
        settings.corpus_share = 0;
        // The operator's listener is not there.
        settings.reload = .{ .address = .loopback(1), .host = "localhost" };
        try testing.expect(std.meta.isError(refresh.run(a, testing.allocator, settings, &svc, null, &found)));
        try testing.expectEqual(refresh.Step.reload, found.step);
        settings.reload = listening;
        try testing.expectEqual(0, current.reloads.load(.monotonic));
        try testing.expectEqualSlices(u8, &first, &current.active.raw.bundle.view.dataset_uuid);

        // Built and checked before, so that it only has to be swapped in.
        const fetched = publisher.downloads.load(.monotonic);
        try testing.expectEqual(refresh.Outcome.published, try refresh.run(a, testing.allocator, settings, &svc, null, &found));
        try testing.expectEqual(fetched, publisher.downloads.load(.monotonic));
        try testing.expectEqual(1, current.reloads.load(.monotonic));
        const second = current.active.raw.bundle.view.dataset_uuid;
        try testing.expect(!std.mem.eql(u8, &first, &second));

        try testing.expectEqual(refresh.Outcome.rolled_back, try refresh.rollback(a, testing.allocator, settings, null, &found));
        try testing.expectEqualSlices(u8, &first, &current.active.raw.bundle.view.dataset_uuid);
        try testing.expectEqual(refresh.Outcome.rejected, try refresh.run(a, testing.allocator, settings, &svc, null, &found));

        try publisher.put(a, towns[2]);
        try testing.expectEqual(refresh.Outcome.published, try refresh.run(a, testing.allocator, settings, &svc, null, &found));
        try testing.expectEqual(3, current.reloads.load(.monotonic));
        const seen = load.good.load(.monotonic);
        const patience: io.Deadline = .fromNowMs(60_000);
        while (load.good.load(.monotonic) < seen + 10 and !patience.expired()) io.sleepMs(1);
    }
    try testing.expectEqual(0, load.bad.load(.monotonic));
    try testing.expect(load.good.load(.monotonic) > 10);

    // The graph in use and the one before it are kept, and nothing else.
    const Count = struct {
        fn entries(total: *usize, _: []const u8) !void {
            total.* += 1;
        }
    };
    for ([_][:0]const u8{ "bundles", "downloads" }, [_]usize{ 2, 0 }) |name, expected| {
        const dir = try scratch.dir.child(name);
        defer dir.close();
        var total: usize = 0;
        try dir.eachEntry(&total, Count.entries);
        try testing.expectEqual(expected, total);
    }
    try testing.expectError(error.FileNotFound, scratch.dir.child("work"));
}

test "a matrix answers for the pairs that streets connect" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const map =
        \\A----B
        \\
        \\
        \\C----D
        \\
        \\
        \\E----F
    ;
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates(map, 100), &.{
        .{ .label = "AB", .tags = &.{.{ .key = "highway", .value = "primary" }} },
        .{ .label = "CD", .tags = &.{.{ .key = "highway", .value = "primary" }} },
        .{ .label = "EF", .tags = &.{ .{ .key = "highway", .value = "primary" }, .{ .key = "oneway", .value = "yes" } } },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    try testing.expect(built.bundle.view.components != null);
    var svc: routing.api.service.Service = .{ .graph = &built.bundle.view, .matrix_threads = 2 };
    svc.register(.sources_to_targets, routing.api.matrix_action.handle);
    svc.register(.route, routing.api.street_route.handle);
    var endpoint: Endpoint = .init(&svc);
    defer endpoint.deinit();
    var places: std.ArrayList(u8) = .empty;
    for ("ABCDEF", 0..) |name, i| {
        const spot = fixture.findNode(&.{name}).?.location;
        try places.print(a, "{s}{{\"lat\":{d},\"lon\":{d},\"minimum_reachability\":0}}", .{ if (i == 0) "" else ",", spot.lat, spot.lng });
    }
    const rows = (try endpoint.post(a, "/sources_to_targets", try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"sources\":[{s}],\"targets\":[{s}]}}", .{ places.items, places.items }), 200)).get("sources_to_targets").?.array.items;
    for (rows, 0..) |row, i| for (row.array.items, 0..) |cell, j| {
        // F to E would have to go against the one-way street.
        const reachable = i / 2 == j / 2 and !(i == 5 and j == 4);
        try testing.expectEqual(reachable, cell.object.get("time").? != .null);
        try testing.expectEqual(reachable, cell.object.get("distance").? != .null);
    };
    // No pair at all is an answer too, but a route has none to give.
    const ends = try placesJson(a, &.{ fixture.findNode("A").?.location, fixture.findNode("C").?.location });
    const none = (try endpoint.post(a, "/sources_to_targets", try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"sources\":{s},\"targets\":{s}}}", .{
        try placesJson(a, &.{fixture.findNode("A").?.location}), try placesJson(a, &.{fixture.findNode("C").?.location}),
    }), 200)).get("sources_to_targets").?.array.items;
    try testing.expect(none[0].array.items[0].object.get("time").? == .null);
    try testing.expectEqual(170, (try endpoint.post(a, "/route", try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"locations\":{s}}}", .{ends}), 400)).get("error_code").?.integer);
}

test "a matrix keeps to its limits and to the time of each source" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("A----B----C", 100), &.{
        .{ .label = "AB", .tags = &.{.{ .key = "highway", .value = "primary" }} },
        .{ .label = "BC", .tags = &.{.{ .key = "highway", .value = "primary" }} },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    var svc: routing.api.service.Service = .{ .graph = &built.bundle.view, .matrix_threads = 2 };
    svc.register(.sources_to_targets, routing.api.matrix_action.handle);
    var endpoint: Endpoint = .init(&svc);
    defer endpoint.deinit();
    const points = [_]routing.geo.PointLL{ fixture.findNode("A").?.location, fixture.findNode("B").?.location, fixture.findNode("C").?.location };
    const all = try placesJson(a, &points);
    const one = try placesJson(a, points[0..1]);

    const Failure = struct { body: []const u8, code: i64, status: u16 = 400 };
    for ([_]Failure{
        .{ .body = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"targets\":{s}}}", .{all}), .code = 112 },
        .{ .body = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"sources\":{s}}}", .{all}), .code = 112 },
        .{ .body = try std.fmt.allocPrint(a, "{{\"costing\":\"multimodal\",\"sources\":{s},\"targets\":{s}}}", .{ all, all }), .code = 140 },
    }) |case| {
        const root = try endpoint.post(a, "/sources_to_targets", case.body, case.status);
        try testing.expectEqual(case.code, root.get("error_code").?.integer);
    }
    const square = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"sources\":{s},\"targets\":{s}}}", .{ all, all });
    svc.limits.route.auto.max_matrix_location_pairs = 8;
    try testing.expectEqual(150, (try endpoint.post(a, "/sources_to_targets", square, 400)).get("error_code").?.integer);
    svc.limits.route.auto.max_matrix_location_pairs = 9;
    svc.limits.route.auto.max_matrix_distance = 900;
    try testing.expectEqual(154, (try endpoint.post(a, "/sources_to_targets", square, 400)).get("error_code").?.integer);
    svc.limits.route.auto.max_matrix_distance = 400_000;
    const rows = (try endpoint.post(a, "/sources_to_targets", square, 200)).get("sources_to_targets").?.array.items;
    for (rows, 0..) |row, i| for (row.array.items, 0..) |cell, j| {
        try testing.expectApproxEqAbs(@as(f64, @floatFromInt(@max(i, j) - @min(i, j))) * 0.5, number(cell.object.get("distance").?), 0.005);
    };

    // On foot from one place only the two nearest targets are kept.
    const near = try endpoint.post(a, "/sources_to_targets", try std.fmt.allocPrint(a, "{{\"costing\":\"pedestrian\",\"matrix_locations\":2,\"sources\":{s},\"targets\":{s}}}", .{ one, all }), 200);
    try testing.expectEqualStrings("timedistancematrix", near.get("algorithm").?.string);
    const cells = near.get("sources_to_targets").?.array.items[0].array.items;
    try testing.expect(cells[0].object.get("time").? != .null and cells[1].object.get("time").? != .null);
    try testing.expect(cells[2].object.get("time").? == .null);
    try testing.expect(cells[1].object.get("begin_lat") == null);

    // The default limit ignores times, as Valhalla does.
    const timed = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"date_time\":{{\"type\":1,\"value\":\"2026-12-28T08:00\"}},\"sources\":{s},\"targets\":{s}}}", .{ all, all });
    try testing.expectEqualStrings("costmatrix", (try endpoint.post(a, "/sources_to_targets", timed, 200)).get("algorithm").?.string);
    svc.limits.max_timedep_distance_matrix = 500;
    const beyond = try endpoint.post(a, "/sources_to_targets", timed, 200);
    try testing.expectEqual(200, beyond.get("warnings").?.array.items[0].object.get("code").?.integer);
    svc.limits.max_timedep_distance_matrix = 5_000;
    const within = try endpoint.post(a, "/sources_to_targets", timed, 200);
    try testing.expectEqualStrings("timedistancematrix", within.get("algorithm").?.string);
    try testing.expect(within.get("warnings") == null);
}

test "the status tells what the graph has data for" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("A----B----C", 100), &.{
        .{ .label = "ABC", .tags = &.{.{ .key = "highway", .value = "primary" }} },
    }, &.{}, &.{});
    var built = try Built.assembleWithOptions(fixture.osm, .{ .scratch_dir = "", .workers = 1, .use_admin_db = false, .dataset_id = 1001 });
    defer built.deinit();
    var plain = built.bundle.view;
    plain.admin_index = null;
    plain.tz_rules = null;
    var svc: routing.api.service.Service = .{ .graph = &plain, .tileset_last_modified = 1_700_000_000 };
    svc.register(.status, routing.api.status_action.handle);
    svc.register(.route, routing.api.street_route.handle);
    var endpoint: Endpoint = .init(&svc);
    defer endpoint.deinit();

    // Only the three facts, unless the server allows more.
    const verbose = "{\"verbose\":true}";
    for ([_][]const u8{ "{}", verbose }) |body| {
        const short = try endpoint.post(a, "/status", body, 200);
        try testing.expectEqual(3, short.count());
        try testing.expectEqualStrings(routing.version, short.get("version").?.string);
        try testing.expectEqual(1_700_000_000, short.get("tileset_last_modified").?.integer);
        try testing.expectEqual(2, short.get("available_actions").?.array.items.len);
    }
    svc.allow_status_verbose = true;
    try testing.expectEqual(3, (try endpoint.post(a, "/status", "{}", 200)).count());

    const flags = [_][]const u8{ "has_tiles", "has_admins", "has_timezones", "has_live_traffic", "has_transit_tiles" };
    const bare = try endpoint.post(a, "/status", verbose, 200);
    for (flags, 0..) |flag, i| try testing.expectEqual(i == 0, bare.get(flag).?.bool);
    try testing.expectEqual(1001, bare.get("osm_changeset").?.integer);
    try testing.expect(bare.get("attributions") == null);
    const ring = bare.get("bbox").?.object.get("features").?.array.items[0].object.get("geometry").?.object.get("coordinates").?.array.items[0].array.items;
    const first = fixture.findNode("A").?.location;
    const last = fixture.findNode("C").?.location;
    try testing.expectEqual(5, ring.len);
    try testing.expectApproxEqAbs(first.lng, number(ring[0].array.items[0]), 1e-6);
    try testing.expectApproxEqAbs(first.lat, number(ring[0].array.items[1]), 1e-6);
    try testing.expectApproxEqAbs(last.lng, number(ring[2].array.items[0]), 1e-6);

    // The same graph with the other data.
    var rich = plain;
    rich.dataset_id = null;
    rich.coverage = null;
    rich.tz_rules = try routing.graph.timezone.Rules.parse(&routing.graph.timezone.bundled_rules);
    rich.live_traffic = @as(@typeInfo(@TypeOf(rich.live_traffic)).optional.child, undefined);
    rich.transit_stops = &.{undefined};
    svc.graph = &rich;
    const full = try endpoint.post(a, "/status", verbose, 200);
    for (flags) |flag| try testing.expectEqual(!std.mem.eql(u8, flag, "has_admins"), full.get(flag).?.bool);
    for ([_][]const u8{ "osm_changeset", "bbox" }) |missing| try testing.expect(full.get(missing) == null);
    try testing.expectEqualStrings(routing.graph.timezone.attribution, full.get("attributions").?.array.items[0].string);

    // As protobuf, and without a graph.
    svc.graph = &plain;
    const none: io.Deadline = .none;
    const res = try endpoint.send("/status", &.{}, "{\"verbose\":true,\"format\":\"pbf\"}", 200);
    try testing.expectEqualStrings("application/x-protobuf", res.content_type);
    const status = (try (try routing.api.proto.Api.decode(res.body.items, none)).get("status", none)).?;
    try testing.expectEqualStrings(routing.version, try status.get("version", none));
    try testing.expectEqual(@as(?bool, true), try status.get("has_tiles", none));
    try testing.expectEqual(@as(?bool, false), try status.get("has_transit_tiles", none));
    try testing.expectEqual(@as(?u64, 1001), try status.get("osm_changeset", none));
    try testing.expect(std.mem.startsWith(u8, (try status.get("bbox", none)).?, "{\"type\":\"FeatureCollection\""));
    svc.graph = null;
    const empty = try endpoint.post(a, "/status", verbose, 200);
    for (flags) |flag| try testing.expect(!empty.get(flag).?.bool);
    try testing.expectEqual(3 + flags.len, empty.count());
}

test "a centroid is the street that the last of several places reaches first" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var random = std.Random.DefaultPrng.init(167);
    const rng = random.random();
    var built = try Built.assemble(try townDataset(a, rng, 10, 10), 2);
    defer built.deinit();
    const view = &built.bundle.view;
    const core = routing.search.search;
    var engine = try core.Search(SearchTestCost, routing.search.queue.Heap).init(testing.allocator, view);
    defer engine.deinit();
    var workspace = routing.infra.arena.Arena.init(testing.allocator, .{});
    defer workspace.deinit();
    const Reached = struct {
        view: *const routing.graph.reader.View,
        costs: []f32,

        pub fn visit(self: *@This(), event: core.ExpansionVisit) !core.ExpansionDecision {
            if (event.cut.begin > 0.5) return .expand;
            const opposite = @backingInt(try self.view.oppEdge(@fromBackingInt(event.label.edge)));
            const known = &self.costs[@min(event.label.edge, opposite)];
            known.* = @min(known.*, event.label.cost);
            return .expand;
        }
    };
    var met: usize = 0;
    for (0..60) |round| {
        workspace.reset();
        const kernel: SearchTestCost = .{ .seed = @intCast(round) };
        const origins = try a.alloc(routing.search.centroid.Origin, 2 + round % 4);
        // The most that any of the places pays for a street, by its smaller edge.
        const most = try a.alloc(f32, view.edges.len);
        @memset(most, 0);
        for (origins) |*origin| {
            origin.* = .{ .seeds = try a.dupe(routing.search.endpoints.Candidate, &.{.{
                .edge = @fromBackingInt(rng.uintLessThan(u32, @intCast(view.edges.len))),
                .fraction = rng.float(f32),
                .score = 0,
                .begin_node = false,
                .end_node = false,
            }}) };
            var reached: Reached = .{ .view = view, .costs = try a.alloc(f32, view.edges.len) };
            @memset(reached.costs, std.math.inf(f32));
            _ = try engine.expand(&workspace, kernel, .{ .partial_origins = &.{origin.seeds} }, &reached, .{});
            workspace.reset();
            for (most, reached.costs) |*highest, cost| highest.* = @max(highest.*, cost);
        }
        const least = std.mem.indexOfMin(f32, most);
        const guess: f32 = ([_]f32{ 0, 500, 1e9 })[round % 3];
        errdefer std.debug.print("round {d}, edge {d}\n", .{ round, least });
        const found = routing.search.centroid.find(&engine, &workspace, kernel, origins, &.{}, guess, core.Zero{}, .{});
        if (most[least] == std.math.inf(f32)) {
            try testing.expectError(error.NoPath, found);
            continue;
        }
        met += 1;
        // The two searches add up in a different order.
        try testing.expectApproxEqRel(most[least], most[@backingInt(try found)], 1e-5);
    }
    try testing.expect(met > 30);
}

test "places meet in the middle and get a route each" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    // test/gurka/test_centroid.cc: minimal, with another road and a third place.
    const map =
        \\A-----B--1--C-----D
        \\
        \\
        \\X--Y
    ;
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates(map, 10), &.{
        .{ .label = "AB", .tags = &.{.{ .key = "highway", .value = "residential" }} },
        .{ .label = "BC", .tags = &.{.{ .key = "highway", .value = "residential" }} },
        .{ .label = "CD", .tags = &.{.{ .key = "highway", .value = "residential" }} },
        .{ .label = "XY", .tags = &.{.{ .key = "highway", .value = "residential" }} },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    var svc: routing.api.service.Service = .{ .graph = &built.bundle.view };
    svc.register(.centroid, routing.api.centroid_action.handle);
    var endpoint: Endpoint = .init(&svc);
    defer endpoint.deinit();
    const spot = struct {
        fn body(gpa: std.mem.Allocator, from: anytype, names: []const u8, head: []const u8) ![]const u8 {
            const points = try gpa.alloc(routing.geo.PointLL, names.len);
            for (names, points) |*name, *point| point.* = from.layout.get(name[0..1]).?;
            return std.fmt.allocPrint(gpa, "{{{s},\"locations\":{s}}}", .{ head, try placesJson(gpa, points) });
        }
    }.body;
    const middle = fixture.layout.get("1").?;
    for ([_][]const u8{ "pedestrian", "bicycle", "auto" }) |costing| for ([_][]const u8{ "AD", "ADB" }) |names| {
        errdefer std.debug.print("{s} {s}\n", .{ costing, names });
        const root = try endpoint.post(a, "/centroid", try spot(a, fixture, names, try std.fmt.allocPrint(a, "\"costing\":\"{s}\"", .{costing})), 200);
        const others = root.get("alternates").?.array.items;
        try testing.expectEqual(names.len - 1, others.len);
        for (names, 0..) |*name, i| {
            const trip = (if (i == 0) root else others[i - 1].object).get("trip").?.object;
            const stops = trip.get("locations").?.array.items;
            const begin = fixture.findNode(name[0..1]).?.location;
            try testing.expectEqual(2, stops.len);
            try testing.expectEqual(1, trip.get("legs").?.array.items.len);
            try testing.expectEqual(@as(i64, @intCast(i)), stops[0].object.get("original_index").?.integer);
            try testing.expectApproxEqAbs(begin.lng, number(stops[0].object.get("lon").?), 1e-6);
            try testing.expectApproxEqAbs(middle.lng, number(stops[1].object.get("lon").?), 1e-6);
            try testing.expectApproxEqAbs(middle.lat, number(stops[1].object.get("lat").?), 1e-6);
            const straight = begin.distance(middle) / 1000;
            try testing.expectApproxEqAbs(straight, number(trip.get("summary").?.object.get("length").?), 0.002);
        }
    };

    const walk = "\"costing\":\"pedestrian\"";
    for ([_]struct { names: []const u8, head: []const u8 = walk, code: i64, status: u16 = 400 }{
        .{ .names = "A", .code = 120 },
        .{ .names = "ABCDAB", .code = 150 },
        .{ .names = "AD", .head = "\"costing\":\"multimodal\"", .code = 107, .status = 501 },
        .{ .names = "AD", .head = walk ++ ",\"date_time\":{\"type\":2,\"value\":\"2026-12-28T08:00\"}", .code = 107, .status = 501 },
        .{ .names = "AX", .code = 170 },
    }) |case| {
        const root = try endpoint.post(a, "/centroid", try spot(a, fixture, case.names, case.head), case.status);
        try testing.expectEqual(case.code, root.get("error_code").?.integer);
    }
    svc.limits.centroid.max_distance = 50;
    try testing.expectEqual(154, (try endpoint.post(a, "/centroid", try spot(a, fixture, "AD", walk), 400)).get("error_code").?.integer);
}

test "an expansion shows the edges that a search looked at" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    // test/gurka/test_expansion.cc: five streets for both directions and a
    // oneway, so eleven edges.
    const map =
        \\        B  F--G
        \\        |  |
        \\     E--A--C--H
        \\        |
        \\        D
    ;
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates(map, 10), &.{
        .{ .label = "DAB", .tags = &.{.{ .key = "highway", .value = "primary" }} },
        .{ .label = "EACH", .tags = &.{.{ .key = "highway", .value = "primary" }} },
        .{ .label = "CFG", .tags = &.{ .{ .key = "highway", .value = "primary" }, .{ .key = "oneway", .value = "yes" } } },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    var svc: routing.api.service.Service = .{ .graph = &built.bundle.view, .matrix_threads = 4 };
    svc.register(.expansion, routing.api.expansion_action.handle);
    var endpoint: Endpoint = .init(&svc);
    defer endpoint.deinit();
    const spots = struct {
        fn of(gpa: std.mem.Allocator, from: anytype, names: []const u8) ![]const u8 {
            const points = try gpa.alloc(routing.geo.PointLL, names.len);
            for (names, points) |*name, *point| point.* = from.findNode(name[0..1]).?.location;
            return placesJson(gpa, points);
        }
    }.of;
    const watched = [_]struct { name: []const u8, body: []const u8, algorithm: []const u8 }{
        .{ .name = "isochrone", .algorithm = "dijkstras", .body = try std.fmt.allocPrint(a, "\"locations\":{s},\"contours\":[{{\"time\":10}},{{\"time\":20}}]", .{try spots(a, fixture, "A")}) },
        .{ .name = "route", .algorithm = "unidirectional_astar", .body = try std.fmt.allocPrint(a, "\"locations\":{s}", .{try spots(a, fixture, "EH")}) },
        .{ .name = "sources_to_targets", .algorithm = "unidirectional_astar", .body = try std.fmt.allocPrint(a, "\"sources\":{s},\"targets\":{s}", .{ try spots(a, fixture, "EB"), try spots(a, fixture, "HD") }) },
    };
    const none: io.Deadline = .none;
    for (watched) |asked| for ([_]bool{ false, true }) |skip| for ([_]bool{ false, true }) |dedupe| {
        errdefer std.debug.print("{s}, skip {}, dedupe {}\n", .{ asked.name, skip, dedupe });
        const head = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"action\":\"{s}\",\"skip_opposites\":{},\"dedupe\":{},{s}", .{ asked.name, skip, dedupe, asked.body });
        const bare = try endpoint.post(a, "/expansion", try std.fmt.allocPrint(a, "{s}}}", .{head}), 200);
        try testing.expectEqualStrings("FeatureCollection", bare.get("type").?.string);
        try testing.expectEqualStrings(asked.algorithm, bare.get("properties").?.object.get("algorithm").?.string);
        const lines = bare.get("features").?.array.items;
        // Only the search of an isochrone is the same as Valhalla's.
        if (lines.len == 0 or (asked.algorithm[0] == 'd' and lines.len != @as(usize, if (skip) 6 else 11))) return error.WrongEdgeCount;
        for (lines) |line| {
            const geometry = line.object.get("geometry").?.object;
            try testing.expectEqualStrings("LineString", geometry.get("type").?.string);
            try testing.expect(geometry.get("coordinates").?.array.items.len >= 2);
            try testing.expectEqual(0, line.object.get("properties").?.object.count());
        }

        for ([_][]const []const u8{
            &.{"edge_status"},
            &.{ "distance", "duration", "pred_edge_id", "expansion_type" },
            &.{ "edge_id", "cost" },
            &.{ "edge_id", "travel_mode" },
            &.{ "expansion_index", "expansion_type" },
            &.{"flow_sources"},
        }) |properties| {
            const list = try std.mem.join(a, "\",\"", properties);
            const root = try endpoint.post(a, "/expansion", try std.fmt.allocPrint(a, "{s},\"expansion_properties\":[\"{s}\"]}}", .{ head, list }), 200);
            const features = root.get("features").?.array.items;
            try testing.expectEqual(lines.len, features.len);
            for (features) |feature| {
                const found = feature.object.get("properties").?.object;
                if (std.mem.eql(u8, properties[0], "flow_sources")) {
                    try testing.expectEqual(4, found.count());
                    for ([_][]const u8{ "current", "predicted", "free_flow", "constrained" }) |source|
                        try testing.expect(!found.get(try std.fmt.allocPrint(a, "flow_mask_{s}", .{source})).?.bool);
                    continue;
                }
                try testing.expectEqual(properties.len, found.count());
                for (properties) |property| try testing.expect(found.contains(property));
            }
            const res = try endpoint.send("/expansion", &.{}, try std.fmt.allocPrint(a, "{s},\"format\":\"pbf\",\"expansion_properties\":[\"{s}\"]}}", .{ head, list }), 200);
            const expansion = (try (try routing.api.proto.Api.decode(res.body.items, none)).get("expansion", none)).?;
            var shapes = try expansion.get("geometries", none);
            for (lines) |_| try testing.expect((try shapes.next(none)) != null);
            try testing.expect((try shapes.next(none)) == null);
            inline for (.{
                .{ "costs", "cost" },
                .{ "durations", "duration" },
                .{ "distances", "distance" },
                .{ "edge_status", "edge_status" },
                .{ "edge_id", "edge_id" },
                .{ "pred_edge_id", "pred_edge_id" },
                .{ "expansion_type", "expansion_type" },
                .{ "flow_sources", "flow_sources" },
                .{ "travel_modes", "travel_mode" },
                .{ "expansion_index", "expansion_index" },
            }) |pair| {
                var wanted: usize = 0;
                for (properties) |property| if (std.mem.eql(u8, property, pair[1])) {
                    wanted = lines.len;
                };
                var values = try expansion.get(pair[0], none);
                var count: usize = 0;
                while (try values.next(none)) |_| count += 1;
                try testing.expectEqual(wanted, count);
            }
        }

        const root = try endpoint.post(a, "/expansion", try std.fmt.allocPrint(a, "{s},\"expansion_properties\":[\"edge_id\",\"pred_edge_id\",\"edge_status\",\"cost\",\"expansion_index\"]}}", .{head}), 200);
        const view = &built.bundle.view;
        var known: std.AutoHashMapUnmanaged(u32, void) = .empty;
        var settled: usize = 0;
        for (root.get("features").?.array.items) |feature| {
            const found = feature.object.get("properties").?.object;
            const edge: u32 = @intCast(found.get("edge_id").?.integer);
            const before = found.get("pred_edge_id").?.integer;
            // An edge that two searches of a matrix looked at is shown once,
            // at its first place and as the later search left it.
            if (!skip and !dedupe) try testing.expect(before == 0x3fffffffffff or known.contains(@intCast(before)));
            if (skip) try testing.expect(!known.contains(@backingInt(try view.oppEdge(@fromBackingInt(edge)))));
            if (dedupe) try testing.expect(!known.contains(edge));
            try known.put(a, edge, {});
            settled += @intFromBool(found.get("edge_status").?.string[0] == 's');
            const tree = found.get("expansion_index").?.integer;
            try testing.expect(tree == 0 or (tree == 1 and asked.name[0] == 's'));
        }
        try testing.expect(settled != 0);
    };

    // From the end of a oneway nothing leads back. The route fails, and what
    // it looked at is still shown.
    svc.register(.route, routing.api.street_route.handle);
    const stuck = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"action\":\"route\",\"locations\":{s}}}", .{try spots(a, fixture, "GE")});
    try testing.expectEqual(442, (try endpoint.post(a, "/route", stuck, 400)).get("error_code").?.integer);
    try testing.expectEqualStrings("FeatureCollection", (try endpoint.post(a, "/expansion", stuck, 200)).get("type").?.string);

    const place = try spots(a, fixture, "A");
    for ([_]struct { head: []const u8, code: i64 }{
        .{ .head = "\"contours\":[{\"distance\":0.05}]", .code = 115 },
        .{ .head = "\"action\":\"status\"", .code = 144 },
        .{ .head = "\"action\":\"route\",\"expansion_properties\":[\"foo\",\"bar\"]", .code = 168 },
        // The limits are those of the endpoint that is watched.
        .{ .head = "\"action\":\"route\"", .code = 120 },
        .{ .head = "\"action\":\"isochrone\"", .code = 113 },
    }) |case| {
        const root = try endpoint.post(a, "/expansion", try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"locations\":{s},{s}}}", .{ place, case.head }), 400);
        try testing.expectEqual(case.code, root.get("error_code").?.integer);
    }
}

test "an optimized route visits its places in the best order" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const map =
        \\A----B----C----D----E----F
        \\
        \\
        \\X----Y
    ;
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates(map, 100), &.{
        .{ .label = "ABCDEF", .tags = &.{ .{ .key = "highway", .value = "primary" }, .{ .key = "name", .value = "Main" } } },
        .{ .label = "XY", .tags = &.{.{ .key = "highway", .value = "primary" }} },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    var svc: routing.api.service.Service = .{ .graph = &built.bundle.view, .matrix_threads = 2 };
    svc.register(.optimized_route, routing.api.optimized_route_action.handle);
    svc.register(.route, routing.api.street_route.handle);
    var endpoint: Endpoint = .init(&svc);
    defer endpoint.deinit();
    const spots = struct {
        fn json(gpa: std.mem.Allocator, from: anytype, names: []const u8) ![]const u8 {
            const points = try gpa.alloc(routing.geo.PointLL, names.len);
            for (names, points) |*name, *point| point.* = from.findNode(name[0..1]).?.location;
            return placesJson(gpa, points);
        }
    }.json;

    // Asked as A E C B D F, and there is a round trip too.
    const Case = struct { names: []const u8, costing: []const u8 = "auto", extra: []const u8 = "", order: []const i64 };
    const cases = [_]Case{
        .{ .names = "AECBDF", .order = &.{ 0, 3, 2, 4, 1, 5 } },
        .{ .names = "AECBDF", .costing = "pedestrian", .order = &.{ 0, 3, 2, 4, 1, 5 } },
        .{ .names = "ACBD", .costing = "bicycle", .order = &.{ 0, 2, 1, 3 } },
        .{ .names = "ACB", .order = &.{ 0, 1, 2 } },
        .{ .names = "AF", .order = &.{ 0, 1 } },
        .{ .names = "AECBDF", .extra = ",\"date_time\":{\"type\":1,\"value\":\"2026-12-28T08:00\"}", .order = &.{ 0, 3, 2, 4, 1, 5 } },
        .{ .names = "AECBDF", .extra = ",\"date_time\":{\"type\":2,\"value\":\"2026-12-28T08:00\"}", .order = &.{ 0, 3, 2, 4, 1, 5 } },
        .{ .names = "AECBDF", .extra = ",\"date_time\":{\"type\":3,\"value\":\"2026-12-28T08:00\"}", .order = &.{ 0, 3, 2, 4, 1, 5 } },
    };
    // The default limit ignores times, and this one does not.
    for ([_]u32{ 0, 50_000 }) |limit| {
        svc.limits.max_timedep_distance_matrix = limit;
        for (cases) |case| {
            errdefer std.debug.print("{s} {s}{s}\n", .{ case.names, case.costing, case.extra });
            const sorted = try a.alloc(u8, case.order.len);
            for (case.order, sorted) |visit, *name| name.* = case.names[@intCast(visit)];
            const form = "{{\"costing\":\"{s}\"{s},\"locations\":{s}}}";
            const trip = (try endpoint.post(a, "/optimized_route", try std.fmt.allocPrint(a, form, .{ case.costing, case.extra, try spots(a, fixture, case.names) }), 200)).get("trip").?.object;
            for (trip.get("locations").?.array.items, case.order) |stop, visit| try testing.expectEqual(visit, stop.object.get("original_index").?.integer);
            // It is the route through the places in that order.
            const plain = (try endpoint.post(a, "/route", try std.fmt.allocPrint(a, form, .{ case.costing, if (limit == 0) "" else case.extra, try spots(a, fixture, sorted) }), 200)).get("trip").?.object;
            for (trip.get("legs").?.array.items, plain.get("legs").?.array.items) |leg, same|
                try testing.expectEqualStrings(same.object.get("shape").?.string, leg.object.get("shape").?.string);
            for ([_][]const u8{ "length", "time" }) |field|
                try testing.expectApproxEqAbs(number(plain.get("summary").?.object.get(field).?), number(trip.get("summary").?.object.get(field).?), 0.002);
            const times = if (trip.get("locations").?.array.items[0].object.get("date_time")) |_| true else false;
            if (limit != 0 and case.extra.len != 0) try testing.expect(times);
        }
    }

    // OSRM keeps the order of the request and tells where each place went.
    const osrm = try endpoint.post(a, "/optimized_route", try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"format\":\"osrm\",\"locations\":{s}}}", .{try spots(a, fixture, "AECBDF")}), 200);
    const waypoints = osrm.get("waypoints").?.array.items;
    try testing.expectEqual(6, waypoints.len);
    for (waypoints, "AECBDF", [_]i64{ 0, 4, 2, 1, 3, 5 }) |waypoint, name, visit| {
        try testing.expectEqual(visit, waypoint.object.get("waypoint_index").?.integer);
        try testing.expectEqual(0, waypoint.object.get("trips_index").?.integer);
        try testing.expectApproxEqAbs(fixture.findNode(&.{name}).?.location.lng, number(waypoint.object.get("location").?.array.items[0]), 1e-5);
    }

    const good = try spots(a, fixture, "AECF");
    const Failure = struct { costing: []const u8 = "auto", places: []const u8, code: i64, status: u16 = 400 };
    for ([_]Failure{
        .{ .places = "[]", .code = 112 },
        .{ .places = try spots(a, fixture, "A"), .code = 120 },
        .{ .costing = "multimodal", .places = good, .code = 140 },
        .{ .costing = "auto_pedestrian", .places = good, .code = 107, .status = 501 },
        .{ .places = try spots(a, fixture, "ACXF"), .code = 170 },
    }) |case| {
        const root = try endpoint.post(a, "/optimized_route", try std.fmt.allocPrint(a, "{{\"costing\":\"{s}\",\"locations\":{s}}}", .{ case.costing, case.places }), case.status);
        try testing.expectEqual(case.code, root.get("error_code").?.integer);
    }
    const body = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"locations\":{s}}}", .{good});
    svc.limits.route.auto.max_matrix_location_pairs = 15;
    try testing.expectEqual(150, (try endpoint.post(a, "/optimized_route", body, 400)).get("error_code").?.integer);
    svc.limits.route.auto.max_matrix_location_pairs = 16;
    svc.limits.route.auto.max_matrix_distance = 2_000;
    try testing.expectEqual(154, (try endpoint.post(a, "/optimized_route", body, 400)).get("error_code").?.integer);
}

/// Whether `point` lies in a GeoJSON polygon or multipolygon geometry.
fn covers(geometry: std.json.ObjectMap, point: routing.geo.PointLL) bool {
    const several = std.mem.eql(u8, geometry.get("type").?.string, "MultiPolygon");
    const items = geometry.get("coordinates").?.array.items;
    if (!several) return coversRings(items, point);
    for (items) |polygon| if (coversRings(polygon.array.items, point)) return true;
    return false;
}

/// Outlines run between the centres of cells, so a place on a lone road can
/// lie up to one cell outside.
fn coversCell(geometry: std.json.ObjectMap, point: routing.geo.PointLL, cell: f64) bool {
    for ([_]f64{ 0, -cell, cell }) |lat| for ([_]f64{ 0, -cell, cell }) |lng| {
        if (covers(geometry, .init(point.lng + lng, point.lat + lat))) return true;
    };
    return false;
}

fn coversRings(rings: []const std.json.Value, point: routing.geo.PointLL) bool {
    var inside = false;
    for (rings) |ring| {
        const points = ring.array.items;
        const last = points[points.len - 1].array.items;
        for (points[0].array.items, last) |first, end| std.debug.assert(number(first) == number(end));
        for (points[0 .. points.len - 1], points[1..]) |from, to| {
            const x1 = number(from.array.items[0]);
            const y1 = number(from.array.items[1]);
            const x2 = number(to.array.items[0]);
            const y2 = number(to.array.items[1]);
            if ((y1 > point.lat) != (y2 > point.lat) and point.lng < x1 + (point.lat - y1) / (y2 - y1) * (x2 - x1)) inside = !inside;
        }
    }
    return inside;
}

test "isochrones hold the places that a route reaches in time" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    // A straight road and a side road, long enough for several cells.
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates(
        \\A----B----C----D----E
        \\          |
        \\          |
        \\          |
        \\          F
    , 200), &.{
        .{ .label = "ABCDE", .tags = &.{ .{ .key = "highway", .value = "residential" }, .{ .key = "maxspeed", .value = "30" } } },
        .{ .label = "CF", .tags = &.{ .{ .key = "highway", .value = "residential" }, .{ .key = "oneway", .value = "yes" } } },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    var svc: routing.api.service.Service = .{ .graph = &built.bundle.view };
    svc.register(.route, routing.api.street_route.handle);
    svc.register(.isochrone, routing.api.isochrone_action.handle);
    svc.register(.sources_to_targets, routing.api.matrix_action.handle);
    var endpoint: Endpoint = .init(&svc);
    defer endpoint.deinit();
    const names = "ABCDEF";
    var points: [names.len]routing.geo.PointLL = undefined;
    for (names, &points) |_, *point| point.* = undefined;
    inline for (names, 0..) |letter, i| points[i] = fixture.findNode(&.{letter}).?.location;

    for ([_]bool{ false, true }) |reverse| for ([_][]const u8{ "auto", "bicycle", "pedestrian" }) |mode| {
        for (points[0..5]) |start| {
            const here = try placesJson(a, &.{start});
            const body = try std.fmt.allocPrint(a, "{{\"costing\":\"{s}\",\"locations\":{s},\"reverse\":{},\"polygons\":true,\"denoise\":0,\"generalize\":0,\"id\":\"i\",\"contours\":[{{\"time\":2}},{{\"distance\":1.5,\"color\":\"ff0000\"}},{{\"time\":5}}]}}", .{ mode, here, reverse });
            const root = try endpoint.post(a, "/isochrone", body, 200);
            try testing.expectEqualStrings("FeatureCollection", root.get("type").?.string);
            try testing.expectEqualStrings("i", root.get("id").?.string);
            const features = root.get("features").?.array.items;
            try testing.expectEqual(3, features.len);
            // By metric and then by value, the largest first.
            for (features, [_][]const u8{ "distance", "time", "time" }, [_]f64{ 1.5, 5, 2 }, 0..) |feature, metric, value, i| {
                const properties = feature.object.get("properties").?.object;
                try testing.expectEqualStrings(metric, properties.get("metric").?.string);
                try testing.expectEqual(value, number(properties.get("contour").?));
                try testing.expectEqual(0.33, number(properties.get("fill-opacity").?));
                if (i == 0) try testing.expectEqualStrings("#ff0000", properties.get("color").?.string);
            }
            const to = try placesJson(a, &points);
            const matrix = try std.fmt.allocPrint(a, "{{\"costing\":\"{s}\",\"sources\":{s},\"targets\":{s}}}", .{ mode, if (reverse) to else here, if (reverse) here else to });
            const rows = (try endpoint.post(a, "/sources_to_targets", matrix, 200)).get("sources_to_targets").?.array.items;
            for (points, 0..) |point, i| {
                const cell = (if (reverse) rows[i].array.items[0] else rows[0].array.items[i]).object;
                if (cell.get("time").? == .null) {
                    try testing.expect(!covers(features[2].object.get("geometry").?.object, point));
                    continue;
                }
                const minutes = number(cell.get("time").?) / 60;
                const km = number(cell.get("distance").?);
                // Places near a line are left out.
                for (features, [_]f64{ km / 1.5, minutes / 5, minutes / 2 }) |feature, share| {
                    if (share > 0.7 and share < 1.4) continue;
                    errdefer std.debug.print("{s} from {d},{d} (reverse {}): {c} is at {d} of the contour\n", .{ mode, start.lat, start.lng, reverse, names[i], share });
                    const outline = feature.object.get("geometry").?.object;
                    try testing.expect(if (share < 1) coversCell(outline, point, 0.001) else !covers(outline, point));
                }
            }
        }
    };
}

test "an isochrone starts on the nearest street, not on every street around" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    // The lower road is close to the place, and nine minutes away by car.
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates(
        \\A--1--------------------E
        \\                        |
        \\F--D--------------------G
        \\   |
        \\   |
        \\   |
        \\   |
        \\   |
        \\   H
    , 90), &.{
        .{ .label = "AEGDF", .tags = &.{ .{ .key = "highway", .value = "residential" }, .{ .key = "maxspeed", .value = "30" } } },
        .{ .label = "DH", .tags = &.{ .{ .key = "highway", .value = "residential" }, .{ .key = "maxspeed", .value = "30" } } },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    var svc: routing.api.service.Service = .{ .graph = &built.bundle.view };
    svc.register(.isochrone, routing.api.isochrone_action.handle);
    var endpoint: Endpoint = .init(&svc);
    defer endpoint.deinit();
    const start = fixture.layout.get("1").?;
    for ([_]u32{ 0, 190 }) |radius| {
        const body = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"locations\":[{{\"lat\":{d},\"lon\":{d},\"radius\":{d}}}],\"polygons\":true,\"denoise\":0,\"generalize\":0,\"contours\":[{{\"time\":2}}]}}", .{ start.lat, start.lng, radius });
        const root = try endpoint.post(a, "/isochrone", body, 200);
        const outline = root.get("features").?.array.items[0].object.get("geometry").?.object;
        errdefer std.debug.print("radius {d}\n", .{radius});
        try testing.expect(coversCell(outline, fixture.findNode("A").?.location, 0.001));
        try testing.expect(!covers(outline, fixture.findNode("H").?.location));
    }
}

test "an isochrone keeps to its limits and writes lines, places and protobuf" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("A----B----C", 200), &.{
        .{ .label = "ABC", .tags = &.{.{ .key = "highway", .value = "residential" }} },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    var svc: routing.api.service.Service = .{ .graph = &built.bundle.view };
    svc.register(.isochrone, routing.api.isochrone_action.handle);
    var endpoint: Endpoint = .init(&svc);
    defer endpoint.deinit();
    const points = [_]routing.geo.PointLL{ fixture.findNode("A").?.location, fixture.findNode("B").?.location, fixture.findNode("C").?.location };
    const one = try placesJson(a, points[1..2]);
    const two = try placesJson(a, &.{ points[0], points[2] });

    const Failure = struct { places: []const u8, rest: []const u8, code: i64 };
    for ([_]Failure{
        .{ .places = "[]", .rest = "\"contours\":[{\"time\":2}]", .code = 110 },
        .{ .places = one, .rest = "\"polygons\":true", .code = 113 },
        .{ .places = one, .rest = "\"contours\":[{\"color\":\"ff0000\"}]", .code = 111 },
        .{ .places = one, .rest = "\"contours\":[{\"time\":1},{\"time\":2},{\"time\":3},{\"time\":4},{\"time\":5}]", .code = 152 },
        .{ .places = one, .rest = "\"contours\":[{\"time\":121}]", .code = 151 },
        .{ .places = one, .rest = "\"contours\":[{\"distance\":201}]", .code = 166 },
        .{ .places = two, .rest = "\"contours\":[{\"time\":2}]", .code = 150 },
    }) |case| {
        const root = try endpoint.post(a, "/isochrone", try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"locations\":{s},{s}}}", .{ case.places, case.rest }), 400);
        try testing.expectEqual(case.code, root.get("error_code").?.integer);
    }
    svc.limits.isochrone.max_locations = 2;
    svc.limits.isochrone.max_distance = 500;
    const pair = try std.fmt.allocPrint(a, "{{\"costing\":\"pedestrian\",\"locations\":{s},\"show_locations\":true,\"denoise\":0,\"contours\":[{{\"time\":3}}]}}", .{two});
    try testing.expectEqual(154, (try endpoint.post(a, "/isochrone", pair, 400)).get("error_code").?.integer);
    svc.limits.isochrone.max_distance = 25_000;

    // Two walks that do not meet give a line each, then two features for
    // each place.
    const features = (try endpoint.post(a, "/isochrone", pair, 200)).get("features").?.array.items;
    try testing.expectEqual(6, features.len);
    for (features, [_][]const u8{ "LineString", "LineString", "MultiPoint", "Point", "MultiPoint", "Point" }) |feature, kind|
        try testing.expectEqualStrings(kind, feature.object.get("geometry").?.object.get("type").?.string);
    try testing.expectEqualStrings("snapped", features[4].object.get("properties").?.object.get("type").?.string);
    try testing.expectEqual(1, features[5].object.get("properties").?.object.get("location_index").?.integer);
    try testing.expectEqual(1, features[2].object.get("geometry").?.object.get("coordinates").?.array.items.len);

    // The same contour as protobuf.
    endpoint.arena.reset();
    endpoint.scratch.reset();
    var ctx: routing.server.http.Ctx = .{ .worker_id = 0, .arena = &endpoint.arena, .scratch = &endpoint.scratch, .deadline = .none };
    const body = try std.fmt.allocPrint(a, "{{\"costing\":\"pedestrian\",\"locations\":{s},\"format\":\"pbf\",\"polygons\":true,\"denoise\":0,\"contours\":[{{\"time\":3}}]}}", .{two});
    const req: routing.server.http.Request = .{ .method = .POST, .target = "/isochrone", .path = "/isochrone", .query = &.{}, .headers = &.{}, .body = body, .keep_alive = false };
    var res: routing.server.http.Response = .{ .gpa = endpoint.arena.allocator() };
    svc.handle(&ctx, &req, &res);
    try testing.expectEqual(200, res.status);
    try testing.expectEqualStrings("application/x-protobuf", res.content_type);
    try testing.expect(res.body.items.len > 40);
}

test "a trace of a route gives the route back with its maneuvers" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates(
        \\A----B----C
        \\     |    |
        \\     |    |
        \\     D----E----F
    , 60), &.{
        .{ .label = "ABC", .tags = &.{ .{ .key = "highway", .value = "primary" }, .{ .key = "name", .value = "High Street" } } },
        .{ .label = "BD", .tags = &.{ .{ .key = "highway", .value = "residential" }, .{ .key = "name", .value = "Mill Lane" } } },
        .{ .label = "CE", .tags = &.{ .{ .key = "highway", .value = "residential" }, .{ .key = "name", .value = "School Lane" } } },
        .{ .label = "DEF", .tags = &.{ .{ .key = "highway", .value = "secondary" }, .{ .key = "name", .value = "Station Road" } } },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    var svc: routing.api.service.Service = .{ .graph = &built.bundle.view };
    svc.register(.route, routing.api.street_route.handle);
    svc.register(.trace_route, routing.api.trace_route_action.handle);
    svc.register(.trace_attributes, routing.api.trace_attributes_action.handle);
    var endpoint: Endpoint = .init(&svc);
    defer endpoint.deinit();
    const ends = [_]routing.geo.PointLL{ fixture.findNode("A").?.location, fixture.findNode("F").?.location };
    const via = fixture.findNode("D").?.location;
    const wanted = (try endpoint.post(a, "/route", try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"locations\":[{{\"lat\":{d},\"lon\":{d}}},{{\"lat\":{d},\"lon\":{d},\"type\":\"through\"}},{{\"lat\":{d},\"lon\":{d}}}]}}", .{ ends[0].lat, ends[0].lng, via.lat, via.lng, ends[1].lat, ends[1].lng }), 200)).get("trip").?.object;
    const leg = wanted.get("legs").?.array.items[0].object;
    const maneuvers = leg.get("maneuvers").?.array.items;
    try testing.expect(maneuvers.len >= 4);
    const line = leg.get("shape").?.string;
    const escaped = try std.json.Stringify.valueAlloc(a, line, .{});

    for ([_][]const u8{ "edge_walk", "map_snap", "walk_or_snap" }) |mode| {
        const root = try endpoint.post(a, "/trace_route", try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"shape_match\":\"{s}\",\"encoded_polyline\":{s},\"id\":\"t\"}}", .{ mode, escaped }), 200);
        try testing.expectEqualStrings("t", root.get("id").?.string);
        try testing.expect(root.get("alternates") == null);
        const trip = root.get("trip").?.object;
        try testing.expectEqual(1, trip.get("legs").?.array.items.len);
        const actual = trip.get("legs").?.array.items[0].object;
        try testing.expectEqualStrings(line, actual.get("shape").?.string);
        try testing.expectApproxEqAbs(number(leg.get("summary").?.object.get("length").?), number(actual.get("summary").?.object.get("length").?), 0.002);
        const steps = actual.get("maneuvers").?.array.items;
        try testing.expectEqual(maneuvers.len, steps.len);
        for (maneuvers, steps) |expected, step| {
            try testing.expectEqual(expected.object.get("type").?.integer, step.object.get("type").?.integer);
            try testing.expectEqualStrings(expected.object.get("instruction").?.string, step.object.get("instruction").?.string);
        }
        try testing.expectEqual(2, trip.get("locations").?.array.items.len);
    }

    // Points a few metres beside the streets, with a stop at D.
    var shape: std.ArrayList(u8) = .empty;
    const corners = [_]routing.geo.PointLL{ ends[0], fixture.findNode("B").?.location, via, fixture.findNode("E").?.location, ends[1] };
    for (corners[0 .. corners.len - 1], corners[1..], 0..) |from, to, part| for (0..4) |i| {
        const share = (@as(f64, @floatFromInt(i)) + 0.5) / 4;
        const stop = part == 1 and i == 3;
        try shape.print(a, "{s}{{\"lat\":{d},\"lon\":{d},\"type\":\"{s}\"}}", .{ if (shape.items.len == 0) "" else ",", from.lat + (to.lat - from.lat) * share + 0.00002, from.lng + (to.lng - from.lng) * share, if (stop) "break" else "via" });
    };
    const stopped = (try endpoint.post(a, "/trace_route", try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"shape_match\":\"map_snap\",\"shape\":[{s}]}}", .{shape.items}), 200)).get("trip").?.object;
    const legs = stopped.get("legs").?.array.items;
    try testing.expectEqual(2, legs.len);
    try testing.expectEqual(3, stopped.get("locations").?.array.items.len);
    var length: f64 = 0;
    for (legs) |part| length += number(part.object.get("summary").?.object.get("length").?);
    try testing.expectApproxEqAbs(number(stopped.get("summary").?.object.get("length").?), length, 0.002);

    // The start of each leg has its time. When it has to arrive is known only
    // of the last point.
    for (stopped.get("locations").?.array.items) |location| try testing.expect(location.object.get("date_time") == null);
    const timed = try endpoint.post(a, "/trace_route", try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"shape_match\":\"map_snap\",\"date_time\":{{\"type\":1,\"value\":\"2026-12-28T08:00\"}},\"shape\":[{s}]}}", .{shape.items}), 200);
    const starts = timed.get("trip").?.object.get("locations").?.array.items;
    try testing.expectEqualStrings("2026-12-28T08:00", starts[0].object.get("date_time").?.string);
    try testing.expect(std.mem.startsWith(u8, starts[1].object.get("date_time").?.string, "2026-12-28T08:0"));
    try testing.expect(starts[2].object.get("date_time") == null);
    const arriving = try endpoint.post(a, "/trace_route", try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"shape_match\":\"map_snap\",\"date_time\":{{\"type\":2,\"value\":\"2026-12-28T08:00\"}},\"shape\":[{s}]}}", .{shape.items}), 200);
    try testing.expect(arriving.get("trip").?.object.get("locations").?.array.items[0].object.get("date_time") == null);

    // Every point may be a measurement, and all may be at one place.
    const all = (try endpoint.post(a, "/trace_route", try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"shape_match\":\"map_snap\",\"trace_options\":{{\"interpolation_distance\":0}},\"shape\":[{s}]}}", .{shape.items}), 200)).get("trip").?.object;
    try testing.expectApproxEqAbs(number(stopped.get("summary").?.object.get("length").?), number(all.get("summary").?.object.get("length").?), 0.002);
    const still = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"shape_match\":\"map_snap\",\"trace_options\":{{\"interpolation_distance\":0}},\"shape\":[{{\"lat\":{d},\"lon\":{d}}},{{\"lat\":{d},\"lon\":{d}}}]}}", .{ via.lat, via.lng, via.lat, via.lng });
    try testing.expectEqual(0, number((try endpoint.post(a, "/trace_route", still, 200)).get("trip").?.object.get("summary").?.object.get("length").?));

    // Too few points, an unknown walk and another format are refused.
    const Failure = struct { body: []const u8, code: i64 };
    for ([_]Failure{
        .{ .body = "{\"costing\":\"auto\"}", .code = 114 },
        .{ .body = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"shape\":[{{\"lat\":{d},\"lon\":{d}}}]}}", .{ via.lat, via.lng }), .code = 123 },
        .{ .body = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"shape_match\":\"edge_walk\",\"shape\":[{{\"lat\":{d},\"lon\":{d}}},{{\"lat\":{d},\"lon\":{d}}}]}}", .{ ends[0].lat, ends[0].lng, ends[1].lat, ends[1].lng }), .code = 443 },
    }) |case| try testing.expectEqual(case.code, (try endpoint.post(a, "/trace_route", case.body, 400)).get("error_code").?.integer);

    // With no street near any point there is nothing to match. With one near
    // some of them there is no path.
    for ([_]struct { lat: f64, route: i64, attributes: i64 }{
        .{ .lat = via.lat + 0.011, .route = 443, .attributes = 443 },
        .{ .lat = via.lat, .route = 442, .attributes = 444 },
    }) |case| {
        const body = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"shape_match\":\"map_snap\",\"shape\":[{{\"lat\":{d},\"lon\":{d},\"radius\":15}},{{\"lat\":{d},\"lon\":{d},\"radius\":15}}]}}", .{ case.lat, via.lng, via.lat + 0.01, via.lng });
        try testing.expectEqual(case.route, (try endpoint.post(a, "/trace_route", body, 400)).get("error_code").?.integer);
        try testing.expectEqual(case.attributes, (try endpoint.post(a, "/trace_attributes", body, 400)).get("error_code").?.integer);
    }
}

test "a gap in a trace starts another route" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    // Two streets that do not meet.
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("A------B      C------D", 40), &.{
        .{ .label = "AB", .tags = &.{.{ .key = "highway", .value = "residential" }} },
        .{ .label = "CD", .tags = &.{.{ .key = "highway", .value = "residential" }} },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    var svc: routing.api.service.Service = .{ .graph = &built.bundle.view };
    svc.register(.trace_route, routing.api.trace_route_action.handle);
    var endpoint: Endpoint = .init(&svc);
    defer endpoint.deinit();
    var shape: std.ArrayList(u8) = .empty;
    for ([_][2][]const u8{ .{ "A", "B" }, .{ "C", "D" } }) |street| {
        const from = fixture.findNode(street[0]).?.location;
        const to = fixture.findNode(street[1]).?.location;
        for (0..5) |i| {
            const share = (@as(f64, @floatFromInt(i)) + 0.5) / 5;
            try shape.print(a, "{s}{{\"lat\":{d},\"lon\":{d}}}", .{ if (shape.items.len == 0) "" else ",", from.lat + (to.lat - from.lat) * share, from.lng + (to.lng - from.lng) * share });
        }
    }
    const root = try endpoint.post(a, "/trace_route", try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"shape_match\":\"map_snap\",\"shape\":[{s}]}}", .{shape.items}), 200);
    try testing.expectEqual(1, root.get("trip").?.object.get("legs").?.array.items.len);
    try testing.expectEqual(1, root.get("alternates").?.array.items.len);
    const second = root.get("alternates").?.array.items[0].object.get("trip").?.object;
    try testing.expectApproxEqAbs(0.23, number(second.get("summary").?.object.get("length").?), 0.04);
}

/// Streets with every tag that a costing model gives a price below or above
/// the ordinary one, so that few option sets leave the bounds untested.
fn oddTownDataset(a: std.mem.Allocator, rng: std.Random, width: usize, height: usize) !gurka.Dataset {
    const Tag = gurka.Tag;
    const kinds = [_][]const Tag{
        &.{.{ .key = "highway", .value = "motorway" }},
        &.{.{ .key = "highway", .value = "motorway_link" }},
        &.{.{ .key = "highway", .value = "trunk" }},
        &.{.{ .key = "highway", .value = "primary" }},
        &.{.{ .key = "highway", .value = "secondary" }},
        &.{.{ .key = "highway", .value = "tertiary" }},
        &.{.{ .key = "highway", .value = "residential" }},
        &.{.{ .key = "highway", .value = "living_street" }},
        &.{.{ .key = "highway", .value = "service" }},
        &.{ .{ .key = "highway", .value = "service" }, .{ .key = "service", .value = "alley" } },
        &.{ .{ .key = "highway", .value = "service" }, .{ .key = "service", .value = "driveway" } },
        &.{.{ .key = "highway", .value = "track" }},
        &.{ .{ .key = "highway", .value = "path" }, .{ .key = "sac_scale", .value = "mountain_hiking" } },
        &.{.{ .key = "highway", .value = "cycleway" }},
        &.{.{ .key = "highway", .value = "footway" }},
        &.{ .{ .key = "highway", .value = "footway" }, .{ .key = "footway", .value = "sidewalk" } },
        &.{.{ .key = "highway", .value = "steps" }},
        &.{ .{ .key = "route", .value = "ferry" }, .{ .key = "motor_vehicle", .value = "yes" }, .{ .key = "foot", .value = "yes" }, .{ .key = "bicycle", .value = "yes" } },
    };
    const extras = [_]Tag{
        .{ .key = "name", .value = "Mill Lane" },
        .{ .key = "name", .value = "High Street" },
        .{ .key = "oneway", .value = "yes" },
        .{ .key = "toll", .value = "yes" },
        .{ .key = "surface", .value = "gravel" },
        .{ .key = "surface", .value = "asphalt" },
        .{ .key = "maxspeed", .value = "30" },
        .{ .key = "maxspeed", .value = "100" },
        .{ .key = "bridge", .value = "yes" },
        .{ .key = "tunnel", .value = "yes" },
        .{ .key = "lit", .value = "yes" },
        .{ .key = "access", .value = "destination" },
        .{ .key = "access", .value = "private" },
        .{ .key = "sidewalk", .value = "both" },
        .{ .key = "shoulder", .value = "yes" },
        .{ .key = "cycleway", .value = "lane" },
        .{ .key = "cycleway", .value = "track" },
        .{ .key = "hgv", .value = "designated" },
        .{ .key = "hgv", .value = "no" },
        .{ .key = "maxweight", .value = "7.5" },
        .{ .key = "junction", .value = "roundabout" },
        .{ .key = "hov", .value = "designated" },
    };
    const spots = [_][]const Tag{
        &.{.{ .key = "highway", .value = "traffic_signals" }},
        &.{.{ .key = "highway", .value = "crossing" }},
        &.{.{ .key = "highway", .value = "elevator" }},
        &.{.{ .key = "barrier", .value = "gate" }},
        &.{.{ .key = "barrier", .value = "toll_booth" }},
        &.{.{ .key = "barrier", .value = "bollard" }},
        &.{.{ .key = "barrier", .value = "border_control" }},
    };
    var nodes: std.ArrayList(gurka.OsmNode) = .empty;
    var ways: std.ArrayList(gurka.OsmWay) = .empty;
    for (0..height) |y| for (0..width) |x| {
        const jitter = rng.float(f64) * 0.0006;
        try nodes.append(a, .{
            .id = @intCast(1 + y * width + x),
            .label = "",
            .location = .{ .lat = 47.1 + @as(f64, @floatFromInt(y)) * 0.0017 + jitter, .lng = 9.6 + @as(f64, @floatFromInt(x)) * 0.002 + jitter / 2 },
            .tags = if (rng.uintLessThan(u8, 3) == 0) spots[rng.uintLessThan(usize, spots.len)] else &.{},
        });
    };
    for (0..height) |y| for (0..width) |x| for ([_][2]usize{ .{ 1, 0 }, .{ 0, 1 } }) |step| {
        if (x + step[0] >= width or y + step[1] >= height) continue;
        const from: i64 = @intCast(1 + y * width + x);
        const to: i64 = @intCast(1 + (y + step[1]) * width + x + step[0]);
        var tags: std.ArrayList(Tag) = .empty;
        // Half of the streets are ordinary, which keeps the town connected.
        try tags.appendSlice(a, if (rng.boolean()) &.{.{ .key = "highway", .value = "residential" }} else kinds[rng.uintLessThan(usize, kinds.len)]);
        for (0..rng.uintLessThan(usize, 4)) |_| {
            const extra = extras[rng.uintLessThan(usize, extras.len)];
            for (tags.items) |tag| {
                if (std.mem.eql(u8, tag.key, extra.key)) break;
            } else try tags.append(a, extra);
        }
        try ways.append(a, .{
            .id = @intCast(ways.items.len + 1),
            .label = "",
            .refs = try a.dupe(i64, if (rng.boolean()) &.{ from, to } else &.{ to, from }),
            .tags = tags.items,
        });
    };
    return .{ .nodes = nodes.items, .ways = ways.items, .relations = &.{} };
}

/// Costing options as a client sends them, one byte for each. The parser
/// puts any value outside an option's range back to its default, so every
/// set is legal.
fn OptionSet(comptime model: type) type {
    return struct {
        const Self = @This();
        const base = routing.costing.base;
        const Kind = enum { number, flag, pedestrian, bicycle };
        const Name = struct { text: []const u8, kind: Kind };

        const names: []const Name = blk: {
            @setEvalBranchQuota(20_000);
            var list: []const Name = &.{.{ .text = "fixed_speed", .kind = .number }};
            for (std.enums.values(base.FloatOption)) |option| list = list ++ [_]Name{.{ .text = @tagName(option), .kind = .number }};
            for (std.enums.values(base.Flag)) |flag| list = list ++ [_]Name{.{ .text = @tagName(flag), .kind = .flag }};
            if (model == routing.costing.pedestrian) list = list ++ [_]Name{.{ .text = "type", .kind = .pedestrian }};
            if (model == routing.costing.bicycle) list = list ++ [_]Name{.{ .text = "bicycle_type", .kind = .bicycle }};
            const fields = @typeInfo(model.Options).@"struct";
            for (fields.field_names, fields.field_types) |name, Field| switch (@typeInfo(Field)) {
                .float, .int => list = list ++ [_]Name{.{ .text = name, .kind = .number }},
                .bool => list = list ++ [_]Name{.{ .text = name, .kind = .flag }},
                else => {},
            };
            break :blk list;
        };
        const count = names.len;
        /// Limits of the ranges, and values that a model treats specially.
        const special = [_]f32{ 0, 0.1, 0.5, 1, 5, 10, 20, 50, 100, 120, 252, 600, 43_200, 100_000 };

        bytes: [count]u8,

        fn random(rng: std.Random) Self {
            var self: Self = undefined;
            rng.bytes(&self.bytes);
            return self;
        }

        /// The same set but for one option.
        fn neighbour(self: *const Self, pick: u32) Self {
            var other = self.*;
            const byte = &other.bytes[pick % count];
            byte.* = if (absent(byte.*)) @truncate(128 | pick >> 8) else 0;
            return other;
        }

        /// The option keeps its default.
        fn absent(byte: u8) bool {
            return byte < 128;
        }

        fn valueOf(byte: u8) f32 {
            const step = byte - 128;
            if (step < special.len) return special[step];
            const rest = step - special.len;
            // Half of the others lie between zero and one, the rest above.
            const share = @as(f32, @floatFromInt(rest)) / 57;
            return if (rest < 57) share else std.math.pow(f32, 10, (share - 1) * 4);
        }

        fn json(self: *const Self, a: std.mem.Allocator) ![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            try out.append(a, '{');
            for (names, self.bytes) |name, byte| {
                if (absent(byte)) continue;
                if (out.items.len > 1) try out.append(a, ',');
                try out.print(a, "\"{s}\":", .{name.text});
                switch (name.kind) {
                    .number => try out.print(a, "{d}", .{valueOf(byte)}),
                    .flag => try out.appendSlice(a, if (byte & 1 == 0) "true" else "false"),
                    .pedestrian => try out.print(a, "\"{s}\"", .{([_][]const u8{ "foot", "wheelchair", "blind" })[byte % 3]}),
                    .bicycle => try out.print(a, "\"{s}\"", .{([_][]const u8{ "road", "cross", "hybrid", "mountain" })[byte % 4]}),
                }
            }
            try out.append(a, '}');
            return out.items;
        }

        fn parse(self: *const Self, a: std.mem.Allocator, mode: anytype) !model.Options {
            var warnings: std.ArrayList(base.Warning) = .empty;
            const input = try routing.api.json.parse(a, try self.json(a));
            return if (@TypeOf(mode) == void)
                model.parse(a, input, &warnings, .none)
            else
                model.parse(a, mode, input, &warnings, .none);
        }
    };
}

/// A price that lies below the bound it was promised to keep.
const BrokenBound = struct {
    rule: enum { price, bound, timed_bound, metre_bound, turn_price, turn_bound, exit_bound, recent_bound, shared_bound, scaled_bound },
    edge: u32,
    /// The edge before, where a turn is part of the price.
    from: ?u32 = null,
    bound: f64,
    price: f64,
};

fn BoundCheck(comptime model: type, comptime Kernel: type) type {
    return struct {
        const Self = @This();
        const Set = OptionSet(model);
        const compiled = routing.costing.compiled;
        const guide = routing.accel.guide;

        view: *const graph.reader.View,
        arena: *std.heap.ArenaAllocator,
        cases: usize = 0,
        /// Option sets that differ but share a metric.
        shared: usize = 0,
        /// Option sets that another one's metric could lead.
        scaled: usize = 0,

        const Compiled = struct { profile: model.Profile, tables: compiled.Compiled };

        fn compile(self: *Self, set: *const Set, mode: anytype) !?*Compiled {
            const a = self.arena.allocator();
            const classes = self.view.classes.?;
            const out = try a.create(Compiled);
            out.profile = try model.Model.canonicalize(try set.parse(a, mode));
            out.tables = compiled.compileInto(model.Model, out.profile, classes, try a.alloc(f32, classes.len), .none) catch |err| switch (err) {
                // Truck factors can multiply to less than nothing. A request
                // with such options is refused.
                error.InvalidClassFactor => return null,
                else => return err,
            };
            return out;
        }

        fn kernelOf(self: *Self, setup: *const Compiled) Kernel {
            if (@hasField(Kernel, "arena")) return .{ .profile = &setup.profile, .tables = &setup.tables, .arena = self.arena.allocator(), .control = .{} };
            return .{ .profile = &setup.profile, .tables = &setup.tables };
        }

        /// The first promise that an option set breaks. `time` is a second
        /// of the week for the models whose speeds depend on it.
        fn find(self: *Self, set: *const Set, mode: anytype, time: u32) !?BrokenBound {
            defer _ = self.arena.reset(.retain_capacity);
            const view = self.view;
            const kernel = self.kernelOf((try self.compile(set, mode)) orelse return null);
            // The same set with other permissions and vehicle sizes. Where
            // that leads to the same metric, its bounds have to hold too.
            var twin_set = set.*;
            for (Set.names, &twin_set.bytes) |name, *byte| {
                for ([_][]const u8{ "exclude", "ignore", "include", "height", "width", "length", "weight", "max_distance", "restriction_probability", "axle", "hazmat" }) |prefix| {
                    if (std.mem.startsWith(u8, name.text, prefix)) byte.* ^= 0x81;
                }
            }
            const twin: ?Kernel = blk: {
                const other = self.kernelOf((try self.compile(&twin_set, mode)) orelse break :blk null);
                const settings: guide.Settings = .{};
                if (!std.mem.eql(u8, &routing.accel.metric_file.keyOf(kernel, settings), &routing.accel.metric_file.keyOf(other, settings))) break :blk null;
                self.shared += 1;
                break :blk other;
            };
            const bounds: guide.Bounds(Kernel) = .{ .view = view, .kernel = kernel };
            const metre: f64 = kernel.metreLowerBound();
            var recent: guide.Recent = .{};
            for (view.edges, 0..) |*edge, index| {
                const id: format.EdgeId = @fromBackingInt(@as(u32, @intCast(index)));
                const slot: u32 = @intCast(index);
                self.cases += 1;
                const alone = bounds.lowerBound(slot);
                const together = bounds.lowerBoundNear(&recent, slot);
                if (alone != together) return .{ .rule = .recent_bound, .edge = slot, .bound = compiled.costUnits(together), .price = compiled.costUnits(alone) };
                const price: f64 = (try kernel.edgeCost(view, id, edge, .forward)).cost;
                // Written so that a NaN fails too.
                if (!(price >= 0)) return .{ .rule = .price, .edge = slot, .bound = 0, .price = price };
                const bound = compiled.costUnits(try kernel.edgeLowerBound(view, id, .untimed));
                if (bound > price) return .{ .rule = .bound, .edge = slot, .bound = bound, .price = price };
                const line = metre * @as(f64, @floatFromInt(edge.geom.len_m));
                if (line > price) return .{ .rule = .metre_bound, .edge = slot, .bound = line, .price = price };
                if (twin) |other| {
                    const dearer: f64 = (try other.edgeCost(view, id, edge, .forward)).cost;
                    if (bound > dearer) return .{ .rule = .shared_bound, .edge = slot, .bound = bound, .price = dearer };
                    // Seeds take the turns of one and weights those of the
                    // other, so these have to be the same.
                    const others: guide.Bounds(Kernel) = .{ .view = view, .kernel = other };
                    if (bounds.turnBound(id) != others.turnBound(id) or bounds.exitBound(id) != others.exitBound(id))
                        return .{ .rule = .shared_bound, .edge = slot, .bound = compiled.costUnits(bounds.turnBound(id)), .price = compiled.costUnits(others.turnBound(id)) };
                }
                if (@hasDecl(Kernel, "edgeCostAt")) {
                    const timed: f64 = (try kernel.edgeCostAt(view, id, edge, .forward, .{ .valid = true, .second_of_week = time })).cost.cost;
                    const floor = compiled.costUnits(try kernel.edgeLowerBound(view, id, .timed));
                    if (floor > timed) return .{ .rule = .timed_bound, .edge = slot, .bound = floor, .price = timed };
                }
                if (price == std.math.inf(f64)) continue;
                const whole = bounds.lowerBound(slot);
                const exit = bounds.exitBound(id);
                const folded = compiled.costUnits(if (whole == compiled.forbidden_tick) whole else whole - exit);
                const node: format.NodeId = @fromBackingInt((try view.edge(try view.oppEdge(id))).head);
                const record = try view.node(node);
                const range = try view.outEdgeRange(node);
                const head = try view.node(@fromBackingInt(edge.head));
                if (!kernel.tables.allowedNode(record) or !kernel.tables.allowedNode(head)) {
                    // The bound leaves this edge out, so no route may lead
                    // through it.
                    if (@hasDecl(Kernel, "allowedNode") and kernel.allowedNode(record) and kernel.allowedNode(head))
                        return .{ .rule = .turn_bound, .edge = slot, .bound = folded, .price = price };
                    continue;
                }
                for (range.first..range.end) |back| {
                    const incoming = try view.oppEdge(@fromBackingInt(@as(u32, @intCast(back))));
                    const incoming_edge = try view.edge(incoming);
                    if (!kernel.tables.allowed(.{ .hot = incoming_edge })) continue;
                    const row = try view.turnRowAt(record, range.count(), incoming_edge.cls.opp_local);
                    // The bound leaves out the way back where no kernel takes it.
                    if (back == index and !try mayTurnBack(kernel, view, .{
                        .node = node,
                        .incoming = incoming,
                        .incoming_edge = incoming_edge,
                        .outgoing = id,
                        .outgoing_edge = edge,
                        .row = row[edge.cls.local],
                    })) continue;
                    for ([_]bool{ false, true }) |measured| {
                        self.cases += 1;
                        const turn: f64 = (try kernel.turnCost(view, .{
                            .node = node,
                            .incoming = incoming,
                            .incoming_edge = incoming_edge,
                            .outgoing = id,
                            .outgoing_edge = edge,
                            .row = row[edge.cls.local],
                            .measured_speed = measured,
                        }, .{}, .forward)).cost;
                        if (!(turn >= 0)) return .{ .rule = .turn_price, .edge = slot, .from = @backingInt(incoming), .bound = 0, .price = turn };
                        if (folded > price + turn) return .{ .rule = .turn_bound, .edge = slot, .from = @backingInt(incoming), .bound = folded, .price = price + turn };
                        // The edge before counts its part of the turn too.
                        const both = compiled.costUnits(bounds.exitBound(incoming) +| bounds.turnBound(id));
                        if (both > turn) return .{ .rule = .exit_bound, .edge = slot, .from = @backingInt(incoming), .bound = both, .price = turn };
                    }
                }
            }
            for ([_]Set{ .{ .bytes = @splat(0) }, set.neighbour(time) }) |known_set| {
                const other = self.kernelOf((try self.compile(&known_set, mode)) orelse continue);
                const known: guide.Bounds(Kernel) = .{ .view = view, .kernel = other };
                for ([_][2]*const guide.Bounds(Kernel){ .{ &bounds, &known }, .{ &known, &bounds } }) |pair| {
                    const share = guide.boundShare(view, pair[0].kernel, pair[1].kernel, .{ .{}, .{} });
                    if (share == 0) continue;
                    self.scaled += 1;
                    for (0..view.edges.len) |index| {
                        self.cases += 1;
                        const slot: u32 = @intCast(index);
                        const id: format.EdgeId = @fromBackingInt(slot);
                        if (pair[0].lowerBound(slot) == compiled.forbidden_tick) continue;
                        // Prices are rounded down to a tick.
                        const tick = 1.0 / @as(f64, compiled.ticks_per_cost);
                        const own = compiled.costUnits(pair[0].edgeBound(id));
                        const scaled = compiled.costUnits(pair[1].edgeBound(id)) * share;
                        if (pair[1].lowerBound(slot) == compiled.forbidden_tick or scaled > own + tick)
                            return .{ .rule = .scaled_bound, .edge = slot, .bound = scaled, .price = own };
                        // Every turn into it, with the part that the edge
                        // before counts.
                        const node: format.NodeId = @fromBackingInt((try view.edge(try view.oppEdge(id))).head);
                        const range = try view.outEdgeRange(node);
                        for (range.first..range.end) |back| {
                            const incoming = try view.oppEdge(@fromBackingInt(@as(u32, @intCast(back))));
                            if (!pair[0].kernel.tables.allowed(.{ .hot = try view.edge(incoming) })) continue;
                            const turn = compiled.costUnits(try pair[0].turnTicks(node, try view.node(node), range, incoming, id) orelse continue);
                            const parts = compiled.costUnits(pair[1].exitBound(incoming) +| pair[1].turnBound(id)) * share;
                            if (parts > turn + tick) return .{ .rule = .scaled_bound, .edge = slot, .from = @backingInt(incoming), .bound = parts, .price = turn };
                        }
                    }
                }
            }
            return null;
        }

        fn mayTurnBack(kernel: Kernel, view: *const graph.reader.View, movement: search.Transition) !bool {
            if (@hasDecl(Kernel, "allowedTurn")) return kernel.allowedTurn(view, movement, .{}, .forward);
            return movement.predecessorAtDeadEnd(view, try movement.incomingClass(view));
        }

        /// Drop every option that the failure does not need.
        fn shrink(self: *Self, set: *Set, mode: anytype, time: u32) !void {
            for (&set.bytes) |*byte| {
                const kept = byte.*;
                byte.* = 0;
                if (try self.find(set, mode, time) == null) byte.* = kept;
            }
        }

        fn expectSound(self: *Self, set: Set, mode: anytype, time: u32) !void {
            _ = (try self.find(&set, mode, time)) orelse return;
            var least = set;
            try self.shrink(&least, mode, time);
            const broken = (try self.find(&least, mode, time)).?;
            std.debug.print("{t} at {d} s of the week, edge {d} after {?d}: {d} is above {d} for {s}\n", .{ broken.rule, time, broken.edge, broken.from, broken.bound, broken.price, try least.json(self.arena.allocator()) });
            return error.BoundAbovePrice;
        }

        /// Change one option after another. Where a bound moves, the metric
        /// has to get another key, or it would be used for the wrong prices.
        fn expectOwnKeys(self: *Self, mode: anytype) !void {
            defer _ = self.arena.reset(.retain_capacity);
            const usual = (try self.compile(&.{ .bytes = @splat(0) }, mode)).?;
            const before: guide.Bounds(Kernel) = .{ .view = self.view, .kernel = self.kernelOf(usual) };
            const key = routing.accel.metric_file.keyOf(before.kernel, before.settings);
            var moved: usize = 0;
            for (Set.names, 0..) |name, option| {
                var moves = false;
                // The special values, and one between zero and one.
                for (0..Set.special.len + 1) |step| {
                    var set: Set = .{ .bytes = @splat(0) };
                    set.bytes[option] = @intCast(if (step < Set.special.len) 128 + step else 128 + Set.special.len + 20);
                    const changed = (try self.compile(&set, mode)) orelse continue;
                    const after: guide.Bounds(Kernel) = .{ .view = self.view, .kernel = self.kernelOf(changed) };
                    const apart = for (0..self.view.edges.len) |index| {
                        const slot: u32 = @intCast(index);
                        if (before.lowerBound(slot) != after.lowerBound(slot)) break true;
                    } else false;
                    if (!apart) continue;
                    moves = true;
                    errdefer std.debug.print("{s} moves a bound but not the key\n", .{name.text});
                    try testing.expect(!std.mem.eql(u8, &key, &routing.accel.metric_file.keyOf(after.kernel, after.settings)));
                }
                moved += @intFromBool(moves);
            }
            // The town has most of what the options are about.
            errdefer std.debug.print("{d} of {d} options move a bound\n", .{ moved, Set.count });
            try testing.expect(moved >= 5);
        }

        fn fuzz(self: *Self, smith: *testing.Smith) !void {
            var bytes: [4 + Set.count]u8 = @splat(0);
            _ = smith.sliceWithHash(&bytes, 0x626f_756e);
            // The other modes of a model are covered by the random sets.
            const mode = if (@hasDecl(model, "Mode")) std.enums.values(model.Mode)[0] else {};
            try self.expectSound(.{ .bytes = bytes[4..].* }, mode, std.mem.readInt(u32, bytes[0..4], .little) % (7 * 86_400));
        }
    };
}

/// 10^6 cases for a model take the release build a few seconds.
const bound_cases: usize = if (@import("builtin").mode == .debug) 100_000 else 1_000_000;

fn checkBounds(comptime model: type, comptime Kernel: type, view: *const graph.reader.View, rng: std.Random, mode: anytype) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Check = BoundCheck(model, Kernel);
    var check: Check = .{ .view = view, .arena = &arena };
    try check.expectOwnKeys(mode);
    // Only defaults first, then random sets.
    try check.expectSound(.{ .bytes = @splat(0) }, mode, 0);
    while (check.cases < bound_cases) try check.expectSound(.random(rng), mode, rng.uintLessThan(u32, 7 * 86_400));
    try testing.expect(check.shared > 0);
    try testing.expect(check.scaled > 0);

    // Seeds in the encoding of `Smith.slice`: no options, and the least and
    // the greatest value of all of them.
    var corpus: [4][4 + 4 + Check.Set.count]u8 = undefined;
    var seeds: [corpus.len][]const u8 = undefined;
    for (&corpus, &seeds, [_]u8{ 0, 128, 128 + Check.Set.special.len - 1, 131 }) |*bytes, *seed, value| {
        @memset(bytes, value);
        std.mem.writeInt(u32, bytes[0..4], 4 + Check.Set.count, .little);
        seed.* = bytes;
    }
    try testing.fuzz(&check, Check.fuzz, .{ .corpus = &seeds });
}

test "no option set that a client can send prices a road below its bound" {
    const costing = routing.costing;
    const kernels = routing.match.kernel;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    var random = std.Random.DefaultPrng.init(99);
    const rng = random.random();
    var built = try Built.assemble(try oddTownDataset(storage.allocator(), rng, 12, 10), 2);
    defer built.deinit();
    const view = &built.bundle.view;
    for (std.enums.values(costing.auto.Mode)) |mode| try checkBounds(costing.auto, kernels.Motor(costing.auto), view, rng, mode);
    for (std.enums.values(costing.motorcycle.Mode)) |mode| try checkBounds(costing.motorcycle, kernels.Motor(costing.motorcycle), view, rng, mode);
    try checkBounds(costing.truck, kernels.Motor(costing.truck), view, rng, {});
    try checkBounds(costing.bicycle, kernels.Active(costing.bicycle), view, rng, {});
    try checkBounds(costing.pedestrian, kernels.Active(costing.pedestrian), view, rng, {});
}

test "the metric of other options does not charge twice for the last turn" {
    const costing = routing.costing;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    // The way along Side turns into the yard for the price of a new name, and
    // the way around for the price of a service road. That is cheap with the
    // known options, so their metric counts most of the first turn for Side.
    // The asked ones charge as much for both turns.
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates(
        \\    K
        \\    |
        \\A-B-M---N---D
        \\  |     |
        \\  |     |
        \\  C-----E
    , 50), &.{
        .{ .label = "ABMN", .tags = &.{ .{ .key = "highway", .value = "service" }, .{ .key = "name", .value = "Side" }, .{ .key = "maxspeed", .value = "30" } } },
        .{ .label = "BCEN", .tags = &.{ .{ .key = "highway", .value = "residential" }, .{ .key = "name", .value = "Main;Side" }, .{ .key = "maxspeed", .value = "30" }, .{ .key = "oneway", .value = "yes" } } },
        .{ .label = "ND", .tags = &.{ .{ .key = "highway", .value = "service" }, .{ .key = "name", .value = "Main" }, .{ .key = "maxspeed", .value = "30" } } },
        .{ .label = "KM", .tags = &.{ .{ .key = "highway", .value = "residential" }, .{ .key = "name", .value = "Cross" }, .{ .key = "maxspeed", .value = "30" } } },
    }, &.{}, &.{});
    var built = try Built.assembleWithOptions(fixture.osm, .{ .scratch_dir = "", .workers = 1, .ordering = .{ .kind = .nested_dissection, .leaf_edges = 24 } });
    defer built.deinit();
    var random = std.Random.DefaultPrng.init(328);
    var warnings: std.ArrayList(costing.base.Warning) = .empty;
    const options = [2]costing.auto.Model.Options{
        try costing.auto.parse(a, .auto, try routing.api.json.parse(a, "{\"maneuver_penalty\":500,\"service_penalty\":500}"), &warnings, .none),
        try costing.auto.parse(a, .auto, try routing.api.json.parse(a, "{\"maneuver_penalty\":500,\"service_penalty\":5}"), &warnings, .none),
    };
    const settled = try compareGuided(costing.auto, routing.match.kernel.Motor(costing.auto), a, &built.bundle.view, random.random(), options[0], options[1], .auto, true, 400);
    try testing.expect(settled.scaled_routes > 200);
}

/// Routes with random option sets, half of them with the turns in the bound.
fn checkGuidedSets(comptime model: type, comptime Kernel: type, view: *const graph.reader.View, rng: std.Random, mode: anytype, costing: routing.api.request.Costing) !Settled {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var settled: Settled = .{};
    for (0..guided_sets) |i| {
        defer _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const set: OptionSet(model) = .random(rng);
        const other = set.neighbour(rng.int(u32));
        settled.add(compareGuided(model, Kernel, a, view, rng, try set.parse(a, mode), try other.parse(a, mode), costing, i % 2 == 0, 6) catch |err| switch (err) {
            error.InvalidClassFactor => continue,
            else => {
                std.debug.print("{t} with {s}\n", .{ costing, try set.json(a) });
                return err;
            },
        });
    }
    return settled;
}

const guided_sets: usize = if (@import("builtin").mode == .debug) 40 else 400;

test "routes cost the same guided and unguided with any option set" {
    const costing = routing.costing;
    const kernels = routing.match.kernel;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    var random = std.Random.DefaultPrng.init(101);
    const rng = random.random();
    var built = try Built.assembleWithOptions(try withBadSurfaces(storage.allocator(), rng, try oddTownDataset(storage.allocator(), rng, 12, 10)), .{ .scratch_dir = "", .workers = 2, .ordering = .{ .kind = .nested_dissection, .leaf_edges = 24 } });
    defer built.deinit();
    const view = &built.bundle.view;
    for ([_]Settled{
        try checkGuidedSets(costing.auto, kernels.Motor(costing.auto), view, rng, costing.auto.Mode.auto, .auto),
        try checkGuidedSets(costing.motorcycle, kernels.Motor(costing.motorcycle), view, rng, costing.motorcycle.Mode.motor_scooter, .motor_scooter),
        try checkGuidedSets(costing.truck, kernels.Motor(costing.truck), view, rng, {}, .truck),
        try checkGuidedSets(costing.bicycle, kernels.Active(costing.bicycle), view, rng, {}, .bicycle),
        try checkGuidedSets(costing.pedestrian, kernels.Active(costing.pedestrian), view, rng, {}, .pedestrian),
    }) |settled| {
        errdefer std.debug.print("{any}\n", .{settled});
        try testing.expect(settled.routes > guided_sets);
        try testing.expect(settled.guided < settled.plain);
        try testing.expect(settled.scaled_routes > guided_sets);
        try testing.expect(settled.scaled < settled.scaled_straight);
    }
}

test "routes among live speeds cost the same under the limits that are known" {
    const accel = routing.accel;
    const auto = routing.costing.auto;
    const endpoints = routing.search.endpoints;
    const live = routing.traffic.live;
    const Kernel = routing.match.kernel.Motor(auto);
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var random = std.Random.DefaultPrng.init(201);
    const rng = random.random();
    var built = try Built.assembleWithOptions(try oddTownDataset(a, rng, 14, 12), .{ .scratch_dir = "", .workers = 2, .ordering = .{ .kind = .nested_dissection, .leaf_edges = 24 } });
    defer built.deinit();
    const view = &built.bundle.view;
    const topology = &view.contraction.?;
    const parent = try io.Directory.open(".");
    defer parent.close();
    const temp = try parent.temporaryChild();
    defer {
        temp.dir.deleteFile(live.filename) catch {};
        temp.dir.close();
        parent.deleteDir(&temp.name) catch {};
    }
    var writer = try live.Writer.create(temp.dir, try view.liveTrafficGraph(), .none);
    defer writer.close();
    var limits: routing.traffic.limits.Limits = try .init(testing.allocator, view.edges, null);
    defer limits.deinit();

    var warnings: std.ArrayList(routing.costing.base.Warning) = .empty;
    const profile = try auto.Model.canonicalize(try auto.parse(a, .auto, .null, &warnings, .none));
    const classes = view.classes.?;
    const tables = try routing.costing.compiled.compileInto(auto.Model, profile, classes, try a.alloc(f32, classes.len), .none);
    var arena: routing.infra.arena.Arena = .init(testing.allocator, .{});
    defer arena.deinit();
    var engine = try search.Search(Kernel, routing.search.queue.Heap).init(testing.allocator, view);
    defer engine.deinit();
    const now: u64 = 1_798_675_200;
    var routes: usize = 0;
    var settled: [3]usize = @splat(0);
    var hashes: [6]u64 = undefined;
    for (&hashes, 0..) |*hash, round| {
        // Jams, closed streets, and some that are faster than usual.
        var batch = try writer.begin(now + round);
        for (view.edges, 0..) |edge, i| {
            const id: format.EdgeId = @fromBackingInt(@as(u32, @intCast(i)));
            if (writer.view.slot(id) == null or rng.boolean()) continue;
            const usual = edge.speed[0] / 2;
            const kph: u7 = @intCast(switch (rng.uintLessThan(u8, 16)) {
                0 => 0,
                1 => @min(126, usual + rng.uintLessThan(u8, 20)),
                else => rng.intRangeAtMost(u8, 1, @max(1, usual)),
            });
            _ = try batch.put(id, .{ .overall = kph, .speed1 = kph, .breakpoint1 = 255 });
        }
        _ = batch.finish();
        try testing.expectEqual(null, limits.known(writer.view));
        limits.follow(writer.view);
        const known = limits.known(writer.view).?;
        hash.* = known.hash;

        const kernel: Kernel = .{ .profile = &profile, .tables = &tables, .arena = a, .control = .{}, .traffic = .{ .observations = .init(writer.view, now + round, 300) } };
        var stored: [2]accel.metric_file.Stored = undefined;
        var made: usize = 0;
        defer for (stored[0..made]) |*one| one.deinit();
        var scratch: [2]routing.infra.arena.Arena = @splat(.init(testing.allocator, .{}));
        defer for (&scratch) |*one| one.deinit();
        var guides: [2]accel.guide.Guide(Kernel) = undefined;
        for (&stored, &scratch, &guides, [_]graph.speed.Ceiling{ .{ .known = known }, .traffic }) |*one, *memory, *guide, speeds| {
            const bounds: accel.guide.Bounds(Kernel) = .{ .view = view, .kernel = kernel, .settings = .{ .speeds = speeds } };
            var weights = try accel.metric.customise(testing.allocator, topology, view.first_edge, view.edges, bounds, 2, .{});
            defer weights.deinit(testing.allocator);
            one.* = try .compress(testing.allocator, &weights, accel.metric_file.keyOf(kernel, bounds.settings), 0, .none);
            made += 1;
            guide.* = .init(memory, .{ .topology = topology, .view = one.view }, bounds);
        }
        try testing.expect(!std.mem.eql(u8, &stored[0].view.key, &stored[1].view.key));
        for (0..60) |_| {
            defer arena.reset();
            var ends: [2][1]routing.snap.candidates.PathEdge = undefined;
            for (&ends) |*end| end[0] = snapEdge(@fromBackingInt(rng.uintLessThan(u32, @intCast(view.edges.len))), rng.float(f32), 0);
            const from = try endpoints.rank(arena.allocator(), snapLocation(&ends[0], &.{}), .auto, .{});
            const to = try endpoints.rank(arena.allocator(), snapLocation(&ends[1], &.{}), .auto, .{});
            var clock = try routing.search.multi.startTiming(view, ends[0][0].id, .current, null, @intCast(now + round), .{});
            // With a clock that moves on, which of two ways to a crossing is
            // kept can depend on the order in which they are found.
            clock.invariant = true;
            const settings: endpoints.Options = .{ .costing = .auto, .timing = clock };
            const plain: ?endpoints.Path = endpoints.routeRanked(&engine, &arena, kernel, from, to, settings, search.Zero{}, .{}) catch |err| if (err == error.NoPath) null else return err;
            if (plain) |path| settled[2] += path.settled;
            routes += @intFromBool(plain != null);
            for (&guides, settled[0..2]) |*guide, *count| {
                const aimed = try guide.aim(.forward, to.all, .{});
                const path = endpoints.routeRanked(&engine, &arena, kernel, from, to, settings, aimed, .{}) catch |err| {
                    if (err != error.NoPath or plain != null) return err;
                    continue;
                };
                try testing.expectEqual((plain orelse return error.TestUnexpectedResult).cost, path.cost);
                count.* += path.settled;
            }
        }
    }
    errdefer std.debug.print("{d} routes, settled {any}, hashes {any}\n", .{ routes, settled, hashes });
    try testing.expect(routes > 100);
    try testing.expect(settled[0] < settled[1] and settled[1] < settled[2]);
    try testing.expect(hashes[0] != hashes[5]);
}

test "a bound that is too high is found and shrunk to the option at fault" {
    const auto = routing.costing.auto;
    // Ferries get a bound one part in a hundred too high at a fixed speed.
    const Broken = struct {
        const Self = @This();
        const Sound = routing.match.kernel.Motor(auto);
        pub const Model = auto;
        profile: *const auto.Profile,
        tables: *const routing.costing.compiled.Compiled,
        arena: std.mem.Allocator,
        control: search.Control,

        fn sound(self: Self) Sound {
            return .{ .profile = self.profile, .tables = self.tables, .arena = self.arena, .control = self.control };
        }

        pub fn edgeCost(self: Self, view: *const graph.reader.View, id: format.EdgeId, edge: *const format.EdgeHot, direction: search.Direction) !routing.costing.compiled.Cost {
            return self.sound().edgeCost(view, id, edge, direction);
        }

        pub fn turnCost(self: Self, view: *const graph.reader.View, movement: search.Transition, previous: search.Label, direction: search.Direction) !routing.costing.compiled.Cost {
            return self.sound().turnCost(view, movement, previous, direction);
        }

        pub fn metreLowerBound(self: Self) f32 {
            return self.sound().metreLowerBound();
        }

        pub fn edgeLowerBound(self: Self, view: *const graph.reader.View, id: format.EdgeId, ceiling: graph.speed.Ceiling) !routing.costing.compiled.Tick {
            const ticks = try self.sound().edgeLowerBound(view, id, ceiling);
            const class = try view.class((try view.edge(id)).cls.class_id);
            if (self.profile.fixed_speed == 0 or class.category.use != @backingInt(graph.constants.Use.ferry)) return ticks;
            return ticks +| ticks / 100 +| 1;
        }
    };
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    var random = std.Random.DefaultPrng.init(100);
    const rng = random.random();
    var built = try Built.assemble(try oddTownDataset(storage.allocator(), rng, 12, 10), 2);
    defer built.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Check = BoundCheck(auto, Broken);
    var check: Check = .{ .view = &built.bundle.view, .arena = &arena };
    for (0..200) |_| {
        var set: Check.Set = .random(rng);
        if (try check.find(&set, auto.Mode.auto, 0) == null) continue;
        try check.shrink(&set, auto.Mode.auto, 0);
        const broken = (try check.find(&set, auto.Mode.auto, 0)).?;
        try testing.expectEqual(.bound, broken.rule);
        const text = try set.json(storage.allocator());
        try testing.expect(std.mem.startsWith(u8, text, "{\"fixed_speed\":"));
        try testing.expect(std.mem.indexOfScalar(u8, text, ',') == null);
        return;
    }
    return error.BrokenBoundNotFound;
}

/// A copy of the graph in which some paths of two to four edges are closed
/// to every mode.
fn restrictPaths(a: std.mem.Allocator, view: *const graph.reader.View, rng: std.Random, count: usize) !graph.reader.View {
    if (count == 0) return view.*;
    const modes = 0x7ff;
    var out = view.*;
    const edges = try a.dupe(format.EdgeHot, view.edges);
    const classes = try a.alloc(graph.class_table.EdgeClass, edges.len);
    for (edges, classes, 0..) |*edge, *class, i| {
        class.* = (try view.class(edge.cls.class_id)).*;
        class.restrictions = .{};
        edge.cls.class_id = @intCast(i);
    }
    var builder: build.restriction_automaton.Builder = .{ .a = a, .deadline = .none };
    for (0..count) |_| {
        var path: [4]u32 = undefined;
        const len = rng.intRangeAtMost(usize, 2, path.len);
        var edge = rng.uintLessThan(u32, @intCast(edges.len));
        for (path[0..len]) |*step| {
            step.* = edge;
            const outbound = try view.outEdgeRange(@fromBackingInt(edges[edge].head));
            edge = outbound.first + rng.uintLessThan(u32, outbound.count());
        }
        try builder.forbid(path[0..len], modes);
        classes[path[0]].restrictions.start = modes;
        classes[path[len - 1]].restrictions.end = modes;
    }
    out.edges = edges;
    out.classes = classes;
    out.restriction_automaton = (try builder.finish(edges.len)).states;
    return out;
}

/// Make some of the streets short links between the halves of a road. Unless
/// links may follow each other, the ends of each move together, so that no
/// street is shorter than the straight line.
fn withLinks(a: std.mem.Allocator, view: *const graph.reader.View, rng: std.Random, one_in: u8, chains: bool) !graph.reader.View {
    var out = view.*;
    const edges = try a.dupe(format.EdgeHot, view.edges);
    const coordinates = try a.dupe(format.Coordinate, view.coordinates.?);
    const linked = try a.alloc(bool, view.nodes.len);
    @memset(linked, false);
    const classes = try a.alloc(graph.class_table.EdgeClass, edges.len);
    for (edges, classes, 0..) |*edge, *class, i| {
        class.* = (try view.class(edge.cls.class_id)).*;
        edge.cls.class_id = @intCast(i);
    }
    for (0..edges.len) |i| {
        const other = @backingInt(try view.oppEdge(@fromBackingInt(@as(u32, @intCast(i)))));
        if (other < i or rng.uintLessThan(u8, one_in) != 0) continue;
        if (!chains) {
            const from = edges[other].head;
            const to = edges[i].head;
            if (from == to or linked[from] or linked[to]) continue;
            linked[from] = true;
            linked[to] = true;
            coordinates[to] = coordinates[from];
        }
        for ([_]usize{ i, other }) |edge| {
            edges[edge].geom.len_m = 6;
            classes[edge].flags.internal = true;
        }
    }
    if (!chains) for (0..edges.len) |i| {
        const other = @backingInt(try view.oppEdge(@fromBackingInt(@as(u32, @intCast(i)))));
        const metres = coordinates[edges[other].head].toPoint().distance(coordinates[edges[i].head].toPoint());
        edges[i].geom.len_m = @max(edges[i].geom.len_m, @as(u24, @intFromFloat(metres)) + 1);
    };
    // Lengths of their own, so that few ways round a block cost the same.
    // With speeds of their own none do for a vehicle that goes at them.
    for (0..edges.len) |i| {
        const other = @backingInt(try view.oppEdge(@fromBackingInt(@as(u32, @intCast(i)))));
        if (i > other or classes[i].flags.internal) continue;
        const extra = rng.uintLessThan(u24, 64);
        edges[i].geom.len_m += extra;
        if (other != i) edges[other].geom.len_m += extra;
        if (!chains) for ([_]usize{ i, other }) |edge| {
            edges[edge].speed[0] = rng.intRangeAtMost(u8, 15, 90);
        };
    }
    out.coordinates = coordinates;
    out.edges = edges;
    out.classes = classes;
    return out;
}

const Swept = struct { found: usize = 0, none: usize = 0, direct: usize = 0, tied: usize = 0, painted: usize = 0, apart: usize = 0, beside: usize = 0 };

/// Another request that asks for a thread again and again, so that the
/// helpers of the one at hand keep leaving.
const Rival = struct {
    crew: routing.infra.crew.Crew = .{ .size = 3 },
    over: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn start(self: *Rival) !routing.infra.crew.Share {
        self.crew.enter();
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return .{ .most = 3, .crew = &self.crew };
    }

    fn run(self: *Rival) void {
        while (!self.over.load(.acquire)) {
            self.crew.enter();
            self.crew.exit();
            std.Thread.yield() catch {};
        }
    }

    fn stop(self: *Rival) !void {
        self.over.store(true, .release);
        if (self.thread) |thread| thread.join();
        self.thread = null;
        self.crew.exit();
        // All places were given back.
        try testing.expectEqual(0, self.crew.busy);
    }
};

/// Every cell has to be the same whether it comes from the tables or from a
/// search of its own.
fn compareSwept(comptime model: type, comptime Kernel: type, a: std.mem.Allocator, view: *const graph.reader.View, rng: std.Random, options: model.Model.Options, mode: routing.api.request.Costing, sizes: []const u32) !Swept {
    const accel = routing.accel;
    const matrix = routing.search.matrix;
    const profile = try model.Model.canonicalize(options);
    const classes = view.classes.?;
    const compiled = try routing.costing.compiled.compileInto(model.Model, profile, classes, try a.alloc(f32, classes.len), .none);
    var kernel: Kernel = undefined;
    if (@hasField(Kernel, "arena"))
        kernel = .{ .profile = &profile, .tables = &compiled, .arena = a, .control = .{} }
    else
        kernel = .{ .profile = &profile, .tables = &compiled };
    const topology = try accel.overlay.build(a, testing.allocator, view, &view.contraction.?, .{ .sizes = sizes }, .{});
    try testing.expect(topology.ports.len != 0);
    const prices = try testing.allocator.alloc(f32, accel.overlay.priceCount(&topology));
    defer testing.allocator.free(prices);
    try accel.overlay.fill(testing.allocator, &topology, view, kernel, 3, prices, .{});

    // Prices that are wrong in every cell around two edges come out as they
    // were.
    {
        const before = try a.dupe(f32, prices);
        var changed: [2]u32 = undefined;
        for (&changed) |*edge| {
            edge.* = rng.uintLessThan(u32, @intCast(view.edges.len));
            const lowest = topology.partition.of_node[view.edges[edge.*].head];
            for (topology.borders, 0..) |*border, level| {
                const cell = topology.partition.up(lowest, level);
                for (border.into(cell), 0..) |_, i| @memset(accel.overlay.Table([]f32).rowOf(prices, border, cell, i).cost, 0);
            }
        }
        try accel.overlay.update(testing.allocator, &topology, view, kernel, 2, prices, &changed, .{});
        try testing.expectEqualSlices(f32, before, prices);
    }

    // Everything below reads them from files, where they are the same.
    const kept: Kept = try .init();
    defer kept.deinit();
    const named = view.contentHash();
    try accel.overlay_file.saveBorders(a, kept.dir, &topology, named, .none);
    const borders = try accel.overlay_file.Borders.open(a, kept.dir, named, .none);
    defer borders.mapping.unmap();
    const key: accel.metric_file.Key = @splat(3);
    try accel.overlay_file.createTables(testing.allocator, kept.dir, &borders, view, kernel, named, key, 3, .{});
    var tables = try accel.overlay_file.openTables(kept.dir, &borders, named, key);
    defer tables.deinit();
    try testing.expectEqualSlices(f32, prices, tables.prices);

    var places: [30]routing.snap.candidates.PathLocation = undefined;
    for (&places) |*place| {
        const near = try a.alloc(routing.snap.candidates.PathEdge, rng.intRangeAtMost(usize, 1, 3));
        for (near, 0..) |*edge, i| {
            const id: format.EdgeId = @fromBackingInt(rng.uintLessThan(u32, @intCast(view.edges.len)));
            // Both directions of a street, as a real place has them.
            edge.* = if (i == 1)
                snapEdge(try view.oppEdge(near[0].id), 1 - near[0].percent_along, near[0].distance)
            else
                snapEdge(id, switch (rng.uintLessThan(u8, 5)) {
                    0 => 0,
                    1 => 1,
                    else => rng.float(f32),
                }, @floatFromInt(i * 12));
        }
        place.* = .{ .edges = near, .filtered_edges = &.{}, .rank_candidates = true };
    }
    // Some places are both a source and a target.
    const from = places[0..16];
    const to = places[10..];
    const locations = try a.alloc(routing.api.request.Location, places.len);
    @memset(locations, .{ .lat = 0, .lng = 0 });
    var query: matrix.Query = .{
        .sources = locations[0..from.len],
        .targets = locations[0..to.len],
        .from = from,
        .to = to,
        .settings = .{ .search = .{ .costing = mode } },
        .guidance = .{},
        .share = .{ .most = 2 },
    };
    var plain = try matrix.fill(testing.allocator, .{}, view, kernel, query, .{});
    defer plain.deinit();
    query.prices = .{ .topology = &borders.topology, .tables = &tables };
    var swept = try matrix.fill(testing.allocator, .{}, view, kernel, query, .{});
    defer swept.deinit();
    var rival: Rival = .{};
    query.share = try rival.start();
    const pressed = matrix.fill(testing.allocator, .{}, view, kernel, query, .{});
    try rival.stop();
    var hurried = try pressed;
    defer hurried.deinit();
    for (swept.cells, hurried.cells) |calm, other| {
        try testing.expectEqual(calm.found, other.found);
        try testing.expectEqual(calm.cost, other.cost);
        try testing.expectEqual(calm.end, other.end);
    }
    query.share = .{ .most = 2 };
    // All threads share one limit.
    try testing.expect(swept.budget.peak.load(.monotonic) > 0);
    try testing.expectError(error.OutOfMemory, matrix.fill(testing.allocator, .{ .cap_bytes = 40_000 }, view, kernel, query, .{}));
    var stats: Swept = .{};
    for (plain.cells, swept.cells, 0..) |one, other, i| {
        errdefer std.debug.print("{t} pair {d}: {any}\n{any}\n", .{ mode, i, one, other });
        try testing.expectEqual(one.found, other.found);
        if (!one.found) {
            stats.none += 1;
            continue;
        }
        stats.found += 1;
        stats.direct += @intFromBool(one.begin == one.end);
        try testing.expectApproxEqAbs(one.cost, other.cost, 0.01 + one.cost * 1e-5);
        // Streets are whole metres long, so two ways round a block can still
        // cost the same. Their times count the angles of the turns.
        stats.tied += @intFromBool(@abs(one.secs - other.secs) > 0.01 + one.secs * 1e-5);
        try testing.expect(@max(one.metres, other.metres) - @min(one.metres, other.metres) <= 1);
        try testing.expectEqual(one.begin, other.begin);
        try testing.expectEqual(one.end, other.end);
    }
    try compareSpread(a, view, rng, kernel, mode, &borders.topology, &tables, &places, &stats);
    return stats;
}

/// Whether a grid has an arrival at about the same time in or next to a cell.
fn hasBeside(grid: routing.search.isochrone.Grid, index: usize, minutes: f32, most: f32) bool {
    const row: usize = @intCast(grid.tiles.ncolumns);
    for ([_]usize{ 0, row, 2 * row }) |down| for ([_]usize{ 0, 1, 2 }) |right| {
        const cell = index + down + right;
        if (cell < row + 1 or cell - row - 1 >= grid.data.len) continue;
        if (@abs(grid.data[cell - row - 1][0] - minutes) <= most) return true;
    };
    return false;
}

/// An isochrone from the tables is the same however the graph is cut into
/// cells, down to a single one that a plain search goes through.
fn compareSpread(a: std.mem.Allocator, view: *const graph.reader.View, rng: std.Random, kernel: anytype, mode: routing.api.request.Costing, topology: *const routing.accel.overlay.Topology, tables: *const routing.accel.overlay.Tables, places: []const routing.snap.candidates.PathLocation, stats: *Swept) !void {
    const overlay = routing.accel.overlay;
    const iso = routing.search.isochrone;
    const spread = routing.search.spread;
    const whole = try overlay.build(a, testing.allocator, view, &view.contraction.?, .{ .sizes = &.{std.math.maxInt(u32)} }, .{});
    try testing.expectEqual(1, whole.partition.count(0));
    var nothing = try overlay.customise(testing.allocator, &whole, view, kernel, 1, .{});
    defer nothing.deinit();
    var engine = try iso.Isochrone(@TypeOf(kernel)).init(testing.allocator, view);
    defer engine.deinit();
    var arena: routing.infra.arena.Arena = .init(testing.allocator, .{});
    defer arena.deinit();
    for ([_]f32{ 0.5, 2, 8, 30 }) |minutes| {
        arena.reset();
        var origins: [2]iso.Origin = undefined;
        for (&origins) |*origin| {
            const place = places[rng.uintLessThan(usize, places.len)];
            const seeds = try a.alloc(routing.search.endpoints.Candidate, place.edges.len);
            for (place.edges, seeds) |edge, *seed| seed.* = .{ .edge = edge.id, .fraction = edge.percent_along, .score = @floatCast(edge.distance), .begin_node = false, .end_node = false };
            const spot = view.coordinates.?[view.edges[@backingInt(seeds[0].edge)].head].toOsmPoint();
            origin.* = .{ .location = .init(spot.lng, spot.lat), .seed = .{ .edges = seeds } };
        }
        const query: iso.Request = .{
            .origins = origins[0..rng.intRangeAtMost(usize, 1, 2)],
            .contours = &.{.{ .metric = iso.time_metric, .value = minutes }},
            .mode = if (@hasField(@TypeOf(kernel), "arena")) .motor else .pedestrian,
        };
        const plain = (try engine.run(&arena, kernel, query, .{})).grid;
        const single = (try spread.run(testing.allocator, &arena, view, kernel, .{ .topology = &whole, .tables = &nothing }, query, .{}, .{})).?.grid;
        const cells = (try spread.run(testing.allocator, &arena, view, kernel, .{ .topology = topology, .tables = tables }, query, .{ .most = 3 }, .{})).?.grid;
        var rival: Rival = .{};
        const share = try rival.start();
        const pressed = spread.run(testing.allocator, &arena, view, kernel, .{ .topology = topology, .tables = tables }, query, share, .{});
        try rival.stop();
        for (cells.data, (try pressed).?.grid.data) |calm, hurried| try testing.expectApproxEqAbs(calm[0], hurried[0], 0.001);
        for (plain.data, single.data, cells.data, 0..) |old, one, other, i| {
            if (@min(one[0], other[0], old[0]) > minutes) continue;
            errdefer std.debug.print("{t} {d} minutes, grid cell {d}: search {any}, one cell {any}, cells {any}\n", .{ mode, minutes, i, old, one, other });
            if (@abs(one[0] - other[0]) > 0.001) {
                // Rounding decides from which end a street is painted if both
                // are reached at the same price. That moves its rim.
                stats.beside += 1;
                // Only bicycles and people keep one speed, so that prices tie.
                try testing.expect(!@hasField(@TypeOf(kernel), "arena"));
                try testing.expect(hasBeside(if (one[0] < other[0]) cells else single, i, @min(one[0], other[0]), 1.5));
            }
            // Only a turn at the end of a path sets the ordinary search apart.
            stats.painted += 1;
            stats.apart += @intFromBool(@abs(old[0] - other[0]) > 0.001);
        }
        // The grid takes all that the request may hold, so nothing is left for the threads.
        const all = std.mem.sliceAsBytes(cells.data).len + 64 * 1024;
        var tight: routing.infra.arena.Arena = .init(testing.allocator, .{ .cap_bytes = all, .first_chunk_bytes = all });
        defer tight.deinit();
        try testing.expectError(error.OutOfMemory, spread.run(testing.allocator, &tight, view, kernel, .{ .topology = topology, .tables = tables }, query, .{ .most = 3 }, .{}));
    }
}

test "a matrix from tables between cells has the same cells as a search per pair" {
    const costing = routing.costing;
    const kernels = routing.match.kernel;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var random = std.Random.DefaultPrng.init(163);
    const rng = random.random();
    var warnings: std.ArrayList(costing.base.Warning) = .empty;
    for ([_]bool{ false, true }) |odd| {
        const town = try withBadSurfaces(a, rng, if (odd) try oddTownDataset(a, rng, 14, 12) else try withBollards(a, rng, try withDestinationStreets(a, rng, try townDataset(a, rng, 14, 13))));
        var built = try Built.assembleWithOptions(town, .{ .scratch_dir = "", .workers = 2, .ordering = .{ .kind = .nested_dissection, .leaf_edges = 24 } });
        defer built.deinit();
        for ([_]usize{ 0, 150 }, [_][]const u32{ &.{ 8, 40 }, &.{ 5, 15, 45 } }) |closed, sizes| {
            const restricted = try restrictPaths(a, &built.bundle.view, rng, closed);
            const view = try withLinks(a, &restricted, rng, 6, false);
            for ([_]Swept{
                try compareSwept(costing.auto, kernels.Motor(costing.auto), a, &view, rng, try costing.auto.parse(a, .auto, .null, &warnings, .none), .auto, sizes),
                try compareSwept(costing.truck, kernels.Motor(costing.truck), a, &view, rng, try costing.truck.parse(a, .null, &warnings, .none), .truck, sizes),
                try compareSwept(costing.motorcycle, kernels.Motor(costing.motorcycle), a, &view, rng, try costing.motorcycle.parse(a, .motor_scooter, .null, &warnings, .none), .motor_scooter, sizes),
                try compareSwept(costing.bicycle, kernels.Active(costing.bicycle), a, &view, rng, try costing.bicycle.parse(a, .null, &warnings, .none), .bicycle, sizes),
                try compareSwept(costing.pedestrian, kernels.Active(costing.pedestrian), a, &view, rng, try costing.pedestrian.parse(a, .null, &warnings, .none), .pedestrian, sizes),
            }, 0..) |stats, mode| {
                errdefer std.debug.print("{d}: {any}\n", .{ mode, stats });
                // Bicycles and people keep one speed, so whole metres can tie.
                const ties = mode > 2;
                try testing.expect(stats.found > 100);
                // A tie on a stretch that many routes share is in all their cells.
                try testing.expect(if (ties) stats.tied * 25 <= stats.found else stats.tied == 0);
                try testing.expect(stats.painted > 50);
                try testing.expect(stats.apart * 50 < stats.painted);
                // One tie moves a cell or two, which is much of a small area.
                try testing.expect(stats.beside <= 3 + stats.painted / 500);
            }
        }
    }
}

/// Follow object names and array indices into parsed JSON.
fn dig(value: std.json.Value, path: anytype) !std.json.Value {
    var here = value;
    inline for (path) |part| {
        if (@typeInfo(@TypeOf(part)) == .comptime_int or @TypeOf(part) == usize) {
            if (here != .array or part >= here.array.items.len) return error.TestUnexpectedResult;
            here = here.array.items[part];
        } else {
            if (here != .object) return error.TestUnexpectedResult;
            here = here.object.get(part) orelse return error.TestUnexpectedResult;
        }
    }
    return here;
}

/// A town that answers in the OSRM format.
pub const OsrmTown = struct {
    fixture: gurka.Map,
    built: Built,
    svc: routing.api.service.Service,
    endpoint: Endpoint,

    fn start(self: *OsrmTown, a: std.mem.Allocator, layout: gurka.NodeLayout, ways: []const gurka.Way, nodes: []const gurka.Node, relations: []const gurka.Relation) !void {
        return self.startWith(a, layout, ways, nodes, relations, .{ .scratch_dir = "", .workers = 1 });
    }

    pub fn startWith(self: *OsrmTown, a: std.mem.Allocator, layout: gurka.NodeLayout, ways: []const gurka.Way, nodes: []const gurka.Node, relations: []const gurka.Relation, options: routing.build.assemble.Options) !void {
        self.fixture = try gurka.Map.init(a, layout, ways, nodes, relations);
        self.built = try Built.assembleWithOptions(self.fixture.osm, options);
        self.svc = .{ .graph = &self.built.bundle.view };
        self.svc.register(.route, routing.api.street_route.handle);
        self.svc.register(.trace_route, routing.api.trace_route_action.handle);
        self.endpoint = .init(&self.svc);
    }

    pub fn deinit(self: *OsrmTown) void {
        self.endpoint.deinit();
        self.built.deinit();
    }

    /// `extra` is more of the request, such as `,"id":"x"`.
    fn route(self: *OsrmTown, a: std.mem.Allocator, stops: []const []const u8, costing: []const u8, extra: []const u8) !std.json.Value {
        const points = try a.alloc(routing.geo.PointLL, stops.len);
        for (stops, points) |label, *point| point.* = if (self.fixture.findNode(label)) |node| node.location else self.fixture.layout.get(label).?;
        const body = try std.fmt.allocPrint(a, "{{\"format\":\"osrm\",\"costing\":\"{s}\",\"locations\":{s}{s}}}", .{ costing, try placesJson(a, points), extra });
        const root = try self.endpoint.post(a, "/route", body, 200);
        try testing.expectEqualStrings("Ok", root.get("code").?.string);
        return .{ .object = root };
    }

    fn steps(self: *OsrmTown, a: std.mem.Allocator, from: []const u8, to: []const u8, extra: []const u8) !std.json.Value {
        return dig(try self.route(a, &.{ from, to }, "auto", extra), .{ "routes", 0, "legs", 0, "steps" });
    }
};

fn metresOf(town: *OsrmTown, a: std.mem.Allocator, stops: []const []const u8, costing: []const u8, options: []const u8) !?f64 {
    const points = try a.alloc(routing.geo.PointLL, stops.len);
    for (stops, points) |label, *point| point.* = town.fixture.findNode(label).?.location;
    const places = try placesJson(a, points);
    const settings = try std.fmt.allocPrint(a, "\"costing\":\"{s}\",\"costing_options\":{{\"{s}\":{{{s}}}}}", .{ costing, costing, options });
    // A cell of a matrix is the route between its places.
    const table = try town.endpoint.post(a, "/sources_to_targets", try std.fmt.allocPrint(a, "{{{s},\"sources\":{s},\"targets\":{s}}}", .{ settings, places, places }), 200);
    const cell = try dig(.{ .object = table }, .{ "sources_to_targets", 0, stops.len - 1, "distance" });
    const root = try town.endpoint.post(a, "/route", try std.fmt.allocPrint(a, "{{{s},\"locations\":{s}}}", .{ settings, places }), if (cell == .null) 400 else 200);
    if (cell == .null) return null;
    const length = number(try dig(.{ .object = root }, .{ "trip", "summary", "length" }));
    try testing.expectApproxEqAbs(length, number(cell), 0.0021);
    return length * 1000;
}

const lorry_limits = [_]struct { tag: []const u8, value: []const u8, option: []const u8 }{
    .{ .tag = "maxheight", .value = "3", .option = "\"height\":5" },
    .{ .tag = "maxlength", .value = "3", .option = "\"length\":5" },
    .{ .tag = "maxwidth", .value = "3", .option = "\"width\":5" },
    .{ .tag = "maxweight", .value = "3", .option = "\"weight\":5" },
    .{ .tag = "maxaxles", .value = "3", .option = "\"axle_count\":5" },
    .{ .tag = "hazmat", .value = "no", .option = "\"hazmat\":true" },
};

test "a zone that is only for destinations is paid for once" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const lorries: gurka.Tag = .{ .key = "hgv", .value = "destination" };
    const always: gurka.Tag = .{ .key = "access", .value = "destination" };
    const by_day: gurka.Tag = .{ .key = "motor_vehicle:conditional", .value = "destination @ (Mo 08:00-18:00)" };
    const by_night: gurka.Tag = .{ .key = "motor_vehicle:conditional", .value = "destination @ (Mo 20:00-22:00)" };
    // 2026-12-28 is a Monday.
    const departs = ",\"date_time\":{\"type\":1,\"value\":\"2026-12-28T12:00\"}";
    const arrives = ",\"date_time\":{\"type\":2,\"value\":\"2026-12-28T12:00\"}";
    const both: []const []const u8 = &.{ departs, arrives };
    for ([_]struct { zone: [3]?gurka.Tag, costing: []const u8, clocks: []const []const u8 = &.{""}, times: f64 = 1 }{
        .{ .zone = .{ lorries, lorries, lorries }, .costing = "truck" },
        .{ .zone = .{ lorries, always, lorries }, .costing = "truck" },
        .{ .zone = .{ always, lorries, always }, .costing = "truck" },
        .{ .zone = .{ lorries, null, lorries }, .costing = "truck", .times = 2 },
        .{ .zone = .{ lorries, lorries, lorries }, .costing = "auto", .times = 0 },
        .{ .zone = .{ always, always, always }, .costing = "auto" },
        .{ .zone = .{ by_day, by_day, by_day }, .costing = "auto", .clocks = both },
        .{ .zone = .{ by_day, by_day, by_day }, .costing = "truck", .clocks = both },
        .{ .zone = .{ by_day, always, by_day }, .costing = "auto", .clocks = both },
        .{ .zone = .{ always, by_day, always }, .costing = "auto", .clocks = both },
        .{ .zone = .{ by_day, null, by_day }, .costing = "auto", .clocks = both, .times = 2 },
        .{ .zone = .{ by_night, by_night, by_night }, .costing = "auto", .clocks = both, .times = 0 },
        // Without a time nobody knows whether it holds.
        .{ .zone = .{ by_day, by_day, by_day }, .costing = "auto", .times = 0 },
    }, 0..) |case, i| for (case.clocks) |clock| {
        errdefer std.debug.print("case {d}{s}\n", .{ i, clock });
        var costs: [2]f64 = undefined;
        for (&costs, [_]bool{ false, true }) |*cost, tagged| {
            var ways: [4]gurka.Way = undefined;
            for (&ways, [_][]const u8{ "AB", "BC", "CD", "DE" }, 0..) |*way, label, j| {
                const road: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
                const zone: ?gurka.Tag = if (tagged and j > 0) case.zone[j - 1] else null;
                way.* = .{ .label = label, .tags = if (zone) |tag| try std.mem.concat(a, gurka.Tag, &.{ road, &.{tag} }) else road };
            }
            var town: OsrmTown = undefined;
            try town.start(a, try gurka.mapToCoordinates("A-----B-----C-----D-----E", 50), &ways, &.{}, &.{});
            defer town.deinit();
            const points = [_]routing.geo.PointLL{ town.fixture.findNode("A").?.location, town.fixture.findNode("E").?.location };
            const body = try std.fmt.allocPrint(a, "{{\"costing\":\"{s}\",\"locations\":{s}{s}}}", .{ case.costing, try placesJson(a, &points), clock });
            const root = try town.endpoint.post(a, "/route", body, 200);
            cost.* = number(try dig(.{ .object = root }, .{ "trip", "summary", "cost" }));
        }
        try testing.expectApproxEqAbs(case.times * 600, costs[1] - costs[0], 0.01);
    };
}

// Ported from test/gurka/test_avoid_uturns_on_internals.cc (Valhalla 3.9.3).
test "cars and lorries do not turn back over the link of a dual carriageway" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var ways: std.ArrayList(gurka.Way) = .empty;
    for ([_][3][]const u8{
        .{ "CEJOSW", "tertiary", "Rijkerstreek" }, .{ "XTPKFD", "tertiary", "Rijkerstreek" }, .{ "JK", "tertiary", "" },
        .{ "OP", "tertiary", "" },                 .{ "ST", "tertiary", "" },                 .{ "FGH", "unclassified", "Toekanweg" },
        .{ "GI", "unclassified", "Maraboeweg" },   .{ "KLN", "unclassified", "" },            .{ "PQ", "unclassified", "Valkweg" },
        .{ "TU", "unclassified", "Valkweg" },      .{ "QRVU", "service", "" },                .{ "QU", "unclassified", "" },
    }) |way| {
        var tags: std.ArrayList(gurka.Tag) = .empty;
        try tags.append(a, .{ .key = "highway", .value = way[1] });
        if (way[2].len != 0) try tags.append(a, .{ .key = "name", .value = way[2] });
        if (way[0].len == 6) try tags.append(a, .{ .key = "oneway", .value = "yes" });
        try ways.append(a, .{ .label = way[0], .tags = tags.items });
    }
    // A column is 3 metres wide here, as it is upstream so far north.
    var town: OsrmTown = undefined;
    try town.startWith(a, try gurka.mapToCoordinates(
        \\             C D
        \\             | |
        \\             | |
        \\             | |
        \\             E-F-------G-------H
        \\            1| |       |
        \\             | |       |
        \\             | |2      |3
        \\             | |       I
        \\             J-K--L
        \\             | |  |
        \\             | |  N
        \\             | |
        \\             O-P---Q-------R
        \\             | |   |       |
        \\             S-T---U-------V
        \\             | |
        \\             | |
        \\             | |
        \\             W X
    , 3), ways.items, &.{}, &.{}, .{ .scratch_dir = "", .workers = 1, .use_admin_db = false });
    defer town.deinit();
    town.svc.register(.sources_to_targets, routing.api.matrix_action.handle);
    for ([_][]const u8{ "auto", "taxi", "bus", "truck", "bicycle", "motor_scooter", "motorcycle", "pedestrian" }) |costing| {
        errdefer std.debug.print("{s}\n", .{costing});
        const here = (try metresOf(&town, a, &.{ "C", "H" }, costing, "")).?;
        const turns = std.mem.startsWith(u8, costing, "motor") or std.mem.eql(u8, costing, "bicycle") or std.mem.eql(u8, costing, "pedestrian");
        // Down to the link, over it, and back up, or first round by the
        // Valkweg, where the roads are farther apart.
        if (turns) try testing.expect(here < 120) else try testing.expect(here > 140);
    }
}

// Ported from the DestinationAccessRestriction tests in
// test/gurka/test_ignore_restrictions.cc (Valhalla 3.9.3).
test "lorries keep out of streets for destinations unless a trip ends there" {
    const road: gurka.Tag = .{ .key = "highway", .value = "residential" };
    const layout =
        \\A----B-----C----D------E------F
        \\     |          |
        \\     |          |
        \\     |          |
        \\     |          |
        \\     G----------H
    ;
    for (lorry_limits) |limit| for ([_][]const u8{ "", ":forward", ":backward" }) |way| {
        if (way.len != 0 and std.mem.eql(u8, limit.tag, "maxaxles")) continue;
        const back = std.mem.eql(u8, way, ":backward");
        var storage: std.heap.ArenaAllocator = .init(testing.allocator);
        defer storage.deinit();
        const a = storage.allocator();
        const tag = try std.mem.concat(a, u8, &.{ limit.tag, way });
        const zone: gurka.Tags = &.{ road, .{ .key = tag, .value = limit.value }, .{ .key = try std.mem.concat(a, u8, &.{ tag, ":conditional" }), .value = "none @ destination" } };
        errdefer std.debug.print("{s}\n", .{tag});
        for ([_]bool{ true, false }) |simple| {
            var town: OsrmTown = undefined;
            try town.start(a, try gurka.mapToCoordinates(layout, 100), &.{
                .{ .label = "AB", .tags = &.{road} }, .{ .label = "BC", .tags = zone },     .{ .label = "CD", .tags = if (simple) &.{road} else zone },
                .{ .label = "BG", .tags = &.{road} }, .{ .label = "GH", .tags = &.{road} }, .{ .label = "HD", .tags = &.{road} },
                .{ .label = "DE", .tags = &.{road} }, .{ .label = "EF", .tags = &.{road} },
            }, &.{}, &.{});
            defer town.deinit();
            town.svc.register(.sources_to_targets, routing.api.matrix_action.handle);
            const through: []const []const u8 = if (back) &.{ "F", "A" } else &.{ "A", "F" };
            try testing.expectApproxEqAbs(4000, (try metresOf(&town, a, through, "truck", limit.option)).?, 10);
            // Both ends of a zone may be the end of a trip.
            const inside: []const []const u8 = if (back) &.{ "F", "C" } else &.{ "C", "F" };
            try testing.expectApproxEqAbs(1900, (try metresOf(&town, a, inside, "truck", limit.option)).?, 10);
            const into: []const []const u8 = if (back) &.{ "C", "A" } else &.{ "A", "C" };
            try testing.expectApproxEqAbs(1100, (try metresOf(&town, a, into, "truck", limit.option)).?, 10);
            // Without another way the lorry passes after all.
            var line: OsrmTown = undefined;
            try line.start(a, try gurka.mapToCoordinates("A----B-----C----D", 100), &.{ .{ .label = "AB", .tags = &.{road} }, .{ .label = "BC", .tags = zone }, .{ .label = "CD", .tags = &.{road} } }, &.{}, &.{});
            defer line.deinit();
            line.svc.register(.sources_to_targets, routing.api.matrix_action.handle);
            try testing.expectApproxEqAbs(1600, (try metresOf(&line, a, if (back) &.{ "D", "A" } else &.{ "A", "D" }, "truck", limit.option)).?, 10);
        }
    };
}

// Ported from MultipleDestinationAccessRestrictions in the same file.
test "a lorry leaves a zone only through streets with no other limits" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const road: gurka.Tag = .{ .key = "highway", .value = "residential" };
    const limits = [_]gurka.Tag{
        road,
        .{ .key = "maxheight", .value = "2" },
        .{ .key = "maxheight:conditional", .value = "no @ destination" },
        .{ .key = "maxweight", .value = "2" },
        .{ .key = "maxweight:conditional", .value = "no @ destination" },
        .{ .key = "maxwidth", .value = "2" },
        .{ .key = "maxwidth:conditional", .value = "no @ destination" },
    };
    var town: OsrmTown = undefined;
    try town.start(a, try gurka.mapToCoordinates(
        \\A----B-----C----D------E------F
        \\     |                 |
        \\     |                 |
        \\     G-----------------H
    , 100), &.{
        .{ .label = "AB", .tags = &.{road} },     .{ .label = "BC", .tags = &limits },  .{ .label = "CD", .tags = limits[0..5] },
        .{ .label = "DE", .tags = limits[0..3] }, .{ .label = "BG", .tags = &.{road} }, .{ .label = "GH", .tags = &.{road} },
        .{ .label = "HE", .tags = &.{road} },     .{ .label = "EF", .tags = &.{road} },
    }, &.{}, &.{});
    defer town.deinit();
    town.svc.register(.sources_to_targets, routing.api.matrix_action.handle);
    const options = "\"height\":4,\"weight\":4,\"width\":4";
    try testing.expectApproxEqAbs(3600, (try metresOf(&town, a, &.{ "A", "F" }, "truck", options)).?, 10);
    try testing.expectApproxEqAbs(2500, (try metresOf(&town, a, &.{ "B", "F" }, "truck", options)).?, 10);
    try testing.expectApproxEqAbs(2900, (try metresOf(&town, a, &.{ "E", "A" }, "truck", options)).?, 10);
}

test "a trip can start and end on a street with a limit that the vehicle exceeds" {
    const road: gurka.Tag = .{ .key = "highway", .value = "residential" };
    for (lorry_limits) |limit| for ([_][]const u8{ "truck", "auto" }) |costing| {
        const car = std.mem.eql(u8, costing, "auto");
        if (car and (std.mem.eql(u8, limit.tag, "maxaxles") or std.mem.eql(u8, limit.tag, "hazmat"))) continue;
        var storage: std.heap.ArenaAllocator = .init(testing.allocator);
        defer storage.deinit();
        const a = storage.allocator();
        errdefer std.debug.print("{s} {s}\n", .{ costing, limit.tag });
        var town: OsrmTown = undefined;
        try town.start(a, try gurka.mapToCoordinates("A----B-----C----D", 100), &.{
            .{ .label = "AB", .tags = &.{road} },
            .{ .label = "BC", .tags = &.{ road, .{ .key = limit.tag, .value = limit.value } } },
            .{ .label = "CD", .tags = &.{road} },
        }, &.{}, &.{});
        defer town.deinit();
        town.svc.register(.sources_to_targets, routing.api.matrix_action.handle);
        try testing.expectApproxEqAbs(1100, (try metresOf(&town, a, &.{ "A", "C" }, costing, limit.option)).?, 10);
        try testing.expectApproxEqAbs(1100, (try metresOf(&town, a, &.{ "C", "A" }, costing, limit.option)).?, 10);
        // No trip leads through it.
        try testing.expectEqual(null, try metresOf(&town, a, &.{ "A", "D" }, costing, limit.option));
    };
}

/// Every way from one edge to another that costs less than `bound` and keeps
/// to the zones of a lorry.
const Cheaper = struct {
    const Kernel = routing.match.kernel.Motor(routing.costing.truck);

    view: *const graph.reader.View,
    kernel: Kernel,
    goal: format.EdgeId,
    bound: f32,
    looked: usize = 0,
    found: bool = false,
    path: std.ArrayList(routing.search.endpoints.Segment) = .empty,

    fn look(self: *Cheaper, a: std.mem.Allocator) anyerror!void {
        self.looked += 1;
        if (self.found or self.looked > 20_000) return;
        const last = self.path.items[self.path.items.len - 1];
        const cost = routing.search.legs.Recost.walk(self.view, self.kernel, self.path.items, null, .forward, .{ .ignore_access = false }) catch |err| switch (err) {
            error.InvalidRouteAccess, error.InvalidRouteCost => return,
            else => return err,
        };
        if (cost.cost >= self.bound) return;
        if (last.edge == self.goal) {
            self.found = try search.keepsToZones(self.view, self.kernel, self.path.items, .{});
            return;
        }
        const range = try self.view.outEdgeRange(@fromBackingInt((try self.view.edge(last.edge)).head));
        next: for (range.first..range.end) |index| {
            const id: format.EdgeId = @fromBackingInt(@as(u32, @intCast(index)));
            for (self.path.items) |taken| if (taken.edge == id) continue :next;
            try self.path.append(a, .{ .edge = id, .begin = 0, .end = 1 });
            try self.look(a);
            _ = self.path.pop();
        }
    }
};

test "no way that keeps to the zones is cheaper than the route, also over short links" {
    const truck = routing.costing.truck;
    const endpoints = routing.search.endpoints;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    var random = std.Random.DefaultPrng.init(359);
    const rng = random.random();
    var kept: usize = 0;
    var passed: usize = 0;
    var longer: usize = 0;
    var arrived: usize = 0;
    for (0..24) |round| {
        _ = storage.reset(.retain_capacity);
        const a = storage.allocator();
        const paved = round % 2 != 0;
        const town = try withLimits(a, rng, try townDataset(a, rng, 4, 3), false);
        var built = try Built.assemble(if (paved) try withUnpaved(a, rng, town, 3) else town, 1);
        defer built.deinit();
        const linked = try withLinks(a, &built.bundle.view, rng, 4, true);
        const view = &linked;
        const classes = view.classes.?;
        var warnings: std.ArrayList(routing.costing.base.Warning) = .empty;
        const options = try std.json.parseFromSliceLeaky(std.json.Value, a, if (paved) "{\"exclude_unpaved\":true}" else "{}", .{});
        const profile = try truck.Model.canonicalize(try truck.parse(a, options, &warnings, .none));
        const tables = try routing.costing.compiled.compileInto(truck.Model, profile, classes, try a.alloc(f32, classes.len), .none);
        const kernel: Cheaper.Kernel = .{ .profile = &profile, .tables = &tables, .arena = a, .control = .{} };
        var engine = try search.Search(Cheaper.Kernel, routing.search.queue.Heap).init(testing.allocator, view);
        defer engine.deinit();
        var arena = routing.infra.arena.Arena.init(testing.allocator, .{});
        defer arena.deinit();
        for (0..20) |_| {
            arena.reset();
            const start: format.EdgeId = @fromBackingInt(rng.uintLessThan(u32, @intCast(view.edges.len)));
            const goal: format.EdgeId = @fromBackingInt(rng.uintLessThan(u32, @intCast(view.edges.len)));
            if (start == goal or !tables.allowed(.{ .hot = try view.edge(start) }) or !tables.allowed(.{ .hot = try view.edge(goal) })) continue;
            const from = try endpoints.rank(a, snapLocation(try a.dupe(routing.snap.candidates.PathEdge, &.{snapEdge(start, 0, 0)}), &.{}), .truck, .{});
            const to = try endpoints.rank(a, snapLocation(try a.dupe(routing.snap.candidates.PathEdge, &.{snapEdge(goal, 1, 0)}), &.{}), .truck, .{});
            const path = endpoints.routeRanked(&engine, &arena, kernel, from, to, .{ .costing = .truck }, search.Zero{}, .{}) catch |err| {
                try testing.expectEqual(error.NoPath, err);
                try testing.expectError(error.NoPath, endpoints.routeRanked(&engine, &arena, kernel, from, to, .{ .costing = .truck, .direction = .reverse }, search.Zero{}, .{}));
                continue;
            };
            const legal = try search.keepsToZones(view, kernel, path.segments, .{});
            const back = try endpoints.routeRanked(&engine, &arena, kernel, from, to, .{ .costing = .truck, .direction = .reverse }, search.Zero{}, .{});
            try testing.expectApproxEqAbs(path.cost, back.cost, 0.01 + path.cost * 1e-5);
            try testing.expectEqual(legal, try search.keepsToZones(view, kernel, back.segments, .{}));
            // Both may be driven, from the first street to the last one.
            for ([_][]const endpoints.Segment{ path.segments, back.segments }) |segments| {
                _ = try routing.search.legs.Recost.walk(view, kernel, segments, null, .forward, .{ .ignore_access = false });
                _ = try routing.search.legs.Recost.walk(view, kernel, segments, null, .reverse, .{ .ignore_access = false });
            }
            var turns: usize = 0;
            for (path.segments[1..], path.segments[0 .. path.segments.len - 1]) |next, last| {
                const here = routing.costing.base.unpaved(try view.class((try view.edge(last.edge)).cls.class_id));
                const there = routing.costing.base.unpaved(try view.class((try view.edge(next.edge)).cls.class_id));
                turns += @intFromBool(there and !here);
            }
            if (paved) {
                try testing.expect(turns <= 1);
                arrived += turns;
            }
            var cheaper: Cheaper = .{ .view = view, .kernel = kernel, .goal = goal, .bound = if (legal) path.cost * (1 - 1e-5) - 0.01 else std.math.inf(f32) };
            try cheaper.path.append(a, .{ .edge = start, .begin = 0, .end = 1 });
            try cheaper.look(a);
            errdefer std.debug.print("{d} to {d}, {any}\n", .{ @backingInt(start), @backingInt(goal), cheaper.path.items });
            try testing.expect(!cheaper.found);
            if (legal) kept += 1 else passed += 1;
            // Trips past a zone.
            const limits = kernel.restrictionDimensions();
            const access: search.PathAccess = .{ .view = view, .permission = profile.permission, .direction = .forward, .timing = .{}, .control = .{}, .check_access = true };
            for (path.segments) |segment| {
                if (try access.exceededOn(segment.edge, try view.edge(segment.edge), limits) != 0) break;
            } else longer += @intFromBool(engine.kept_out);
        }
    }
    errdefer std.debug.print("{d} kept, {d} passed, {d} longer, {d} came onto unpaved streets\n", .{ kept, passed, longer, arrived });
    try testing.expect(kept > 100 and passed > 2 and longer > 5 and arrived > 10);
}

// Ported from test/gurka/test_osrm_serializer.cc (Valhalla 3.9.3).
test "OSRM routes give the whole line or an overview of it" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "primary" }};
    var town: OsrmTown = undefined;
    try town.start(a, try gurka.mapToCoordinatesAt(
        \\B---C---D
        \\|
        \\A
    , 10, .{ .lng = 40.7351162, .lat = -73.985719 }), &.{ .{ .label = "AB", .tags = road }, .{ .label = "BC", .tags = road }, .{ .label = "CD", .tags = road } }, &.{}, &.{});
    defer town.deinit();
    const whole = try town.route(a, &.{ "A", "D" }, "auto", ",\"shape_format\":\"geojson\"");
    try testing.expectEqual(4, (try dig(whole, .{ "routes", 0, "geometry", "coordinates" })).array.items.len);
    try testing.expectEqualStrings("auto", (try dig(whole, .{ "routes", 0, "weight_name" })).string);
    try testing.expectEqual(2, (try dig(whole, .{"waypoints"})).array.items.len);
    try testing.expectEqualStrings("AB", (try dig(whole, .{ "waypoints", 0, "name" })).string);
    try testing.expectEqualStrings("CD", (try dig(whole, .{ "waypoints", 1, "name" })).string);
    // The overview leaves out C and keeps the turn at B.
    const overview = try town.route(a, &.{ "A", "D" }, "auto", ",\"generalize\":0,\"shape_format\":\"geojson\"");
    try testing.expectEqual(3, (try dig(overview, .{ "routes", 0, "geometry", "coordinates" })).array.items.len);
    const without = try town.route(a, &.{ "A", "D" }, "auto", ",\"shape_format\":\"no_shape\"");
    try testing.expect((try dig(without, .{ "routes", 0 })).object.get("geometry") == null);

    // Every leg adds its line once and its stop to the waypoints.
    const stops = try town.route(a, &.{ "A", "C", "D" }, "auto", ",\"shape_format\":\"geojson\"");
    try testing.expectEqual(3, (try dig(stops, .{"waypoints"})).array.items.len);
    try testing.expectEqual(2, (try dig(stops, .{ "routes", 0, "legs" })).array.items.len);
    try testing.expectEqual(4, (try dig(stops, .{ "routes", 0, "geometry", "coordinates" })).array.items.len);
    try testing.expectApproxEqAbs(number(try dig(whole, .{ "routes", 0, "distance" })), number(try dig(stops, .{ "routes", 0, "distance" })), 2);

    const refused = try town.endpoint.post(a, "/route", "{\"format\":\"osrm\",\"costing\":\"auto\",\"locations\":[]}", 400);
    try testing.expect(refused.get("message") != null);
    try testing.expect(!std.mem.eql(u8, "Ok", refused.get("code").?.string));
}

test "OSRM intersections list the roads that meet" {
    // Per intersection of the route, in travel order: how many roads, and
    // which of them the route leaves by and comes in by.
    const Meeting = struct { roads: usize, out: ?usize = null, in: ?usize = null };
    const Journey = struct { from: []const u8, to: []const u8, costing: []const u8 = "pedestrian", meetings: []const Meeting };
    const Case = struct { map: []const u8, ways: []const []const u8, side: []const []const u8 = &.{}, journeys: []const Journey };
    for ([_]Case{
        .{ .map =
        \\B---D
        \\|
        \\A
        , .ways = &.{ "AB", "BD" }, .journeys = &.{.{ .from = "A", .to = "D", .meetings = &.{ .{ .roads = 1 }, .{ .roads = 2 }, .{ .roads = 1 } } }} },
        .{ .map =
        \\C----B---F
        \\     |
        \\     A
        , .ways = &.{ "AB", "BC", "BF" }, .journeys = &.{.{ .from = "A", .to = "F", .meetings = &.{ .{ .roads = 1 }, .{ .roads = 3 }, .{ .roads = 1 } } }} },
        .{ .map =
        \\A---B----------C-----D
        \\     \        /
        \\      E------F
        , .ways = &.{ "ABCD", "BE", "FC", "EF" }, .journeys = &.{.{ .from = "A", .to = "D", .meetings = &.{ .{ .roads = 1 }, .{ .roads = 3 }, .{ .roads = 3 }, .{ .roads = 1 } } }} },
        .{ .map =
        \\     E
        \\     |
        \\C----B---F
        \\     |
        \\     A
        , .ways = &.{ "AB", "BC", "BF", "BE" }, .journeys = &.{.{ .from = "A", .to = "F", .meetings = &.{ .{ .roads = 1 }, .{ .roads = 4 }, .{ .roads = 1 } } }} },
        .{ .map =
        \\     E   I
        \\     |   |
        \\C----B---F----G
        \\     |   |
        \\     A   D
        , .ways = &.{ "AB", "BE", "BC", "BF", "FG" }, .side = &.{ "FI", "FD" }, .journeys = &.{
            .{ .from = "C", .to = "G", .meetings = &.{ .{ .roads = 1 }, .{ .roads = 4 }, .{ .roads = 4 }, .{ .roads = 1 } } },
            .{ .from = "A", .to = "G", .meetings = &.{ .{ .roads = 1 }, .{ .roads = 4 }, .{ .roads = 4 }, .{ .roads = 1 } } },
            .{ .from = "C", .to = "G", .costing = "auto", .meetings = &.{ .{ .roads = 1, .out = 0 }, .{ .roads = 4, .out = 1, .in = 3 }, .{ .roads = 4, .out = 1, .in = 3 }, .{ .roads = 1, .in = 0 } } },
            .{ .from = "A", .to = "G", .costing = "auto", .meetings = &.{ .{ .roads = 1, .out = 0 }, .{ .roads = 4, .out = 1, .in = 2 }, .{ .roads = 4, .out = 1, .in = 3 }, .{ .roads = 1, .in = 0 } } },
        } },
    }) |case| {
        var storage: std.heap.ArenaAllocator = .init(testing.allocator);
        defer storage.deinit();
        const a = storage.allocator();
        var ways: std.ArrayList(gurka.Way) = .empty;
        for (case.ways) |label| try ways.append(a, .{ .label = label, .tags = &.{.{ .key = "highway", .value = "primary" }} });
        for (case.side) |label| try ways.append(a, .{ .label = label, .tags = &.{.{ .key = "highway", .value = "service" }} });
        var town: OsrmTown = undefined;
        try town.start(a, try gurka.mapToCoordinates(case.map, 100), ways.items, &.{}, &.{});
        defer town.deinit();
        for (case.journeys) |journey| {
            errdefer std.debug.print("{s} from {s} to {s}\n", .{ journey.costing, journey.from, journey.to });
            const answer = try town.route(a, &.{ journey.from, journey.to }, journey.costing, "");
            var passed: usize = 0;
            for ((try dig(answer, .{ "routes", 0, "legs", 0, "steps" })).array.items) |step| {
                for ((try dig(step, .{"intersections"})).array.items) |place| {
                    try testing.expect(passed < journey.meetings.len);
                    const wanted = journey.meetings[passed];
                    const bearings = (try dig(place, .{"bearings"})).array.items;
                    try testing.expectEqual(wanted.roads, bearings.len);
                    try testing.expectEqual(wanted.roads, (try dig(place, .{"entry"})).array.items.len);
                    try testing.expectEqual(passed == 0, place.object.get("in") == null);
                    try testing.expectEqual(passed + 1 == journey.meetings.len, place.object.get("out") == null);
                    if (wanted.out) |out| try testing.expectEqual(@as(i64, @intCast(out)), (try dig(place, .{"out"})).integer);
                    if (wanted.in) |in| try testing.expectEqual(@as(i64, @intCast(in)), (try dig(place, .{"in"})).integer);
                    passed += 1;
                }
            }
            try testing.expectEqual(journey.meetings.len, passed);
        }
    }
}

test "OSRM steps along ramps and restrictions" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const primary: gurka.Tags = &.{.{ .key = "highway", .value = "primary" }};
    const secondary: gurka.Tags = &.{.{ .key = "highway", .value = "secondary" }};
    const ramp: gurka.Tags = &.{.{ .key = "highway", .value = "motorway_link" }};
    var town: OsrmTown = undefined;
    try town.start(a, try gurka.mapToCoordinates(
        \\      I                    L
        \\      |                   /
        \\      |                  /
        \\E-----F-----------------G-----K
        \\      |                /
        \\      |               /
        \\      |              /
        \\ A----B-------------C
        \\ |    |
        \\ J    D
    , 100), &.{
        .{ .label = "AB", .tags = primary },   .{ .label = "BC", .tags = primary },
        .{ .label = "EF", .tags = secondary }, .{ .label = "FG", .tags = secondary },
        .{ .label = "GK", .tags = secondary }, .{ .label = "JA", .tags = secondary },
        .{ .label = "DB", .tags = secondary }, .{ .label = "BF", .tags = secondary },
        .{ .label = "FI", .tags = secondary }, .{ .label = "CG", .tags = ramp },
        .{ .label = "GL", .tags = ramp },
    }, &.{}, &.{
        .{ .members = &.{ .{ .kind = .way, .ref = "AB", .role = "from" }, .{ .kind = .way, .ref = "BC", .role = "to" }, .{ .kind = .node, .ref = "C", .role = "via" } }, .tags = &.{ .{ .key = "type", .value = "restriction" }, .{ .key = "restriction", .value = "only_straight_on" } } },
        .{ .members = &.{ .{ .kind = .way, .ref = "CG", .role = "from" }, .{ .kind = .way, .ref = "GK", .role = "to" }, .{ .kind = .node, .ref = "G", .role = "via" } }, .tags = &.{ .{ .key = "type", .value = "restriction" }, .{ .key = "restriction", .value = "only_right_turn" } } },
    });
    defer town.deinit();
    const steps = try town.steps(a, "J", "K", "");
    const names = [_][]const u8{ "JA", "AB", "CG", "GK", "GK" };
    try testing.expectEqual(names.len, steps.array.items.len);
    const Meeting = struct { roads: usize, out: ?i64 = null, leaves: i64 = 0, in: ?i64 = null, comes: i64 = 0 };
    const meetings = [_]Meeting{
        .{ .roads = 1, .out = 0, .leaves = 0 },
        .{ .roads = 2, .out = 0, .leaves = 90, .in = 1, .comes = 180 },
        .{ .roads = 4, .out = 1, .leaves = 90, .in = 3, .comes = 270 },
        .{ .roads = 2, .out = 0, .leaves = 45, .in = 1, .comes = 270 },
        .{ .roads = 4, .out = 1, .leaves = 90, .in = 2, .comes = 225 },
        .{ .roads = 1, .in = 0, .comes = 270 },
    };
    var passed: usize = 0;
    for (steps.array.items, names) |step, name| {
        try testing.expectEqualStrings(name, (try dig(step, .{"name"})).string);
        for ((try dig(step, .{"intersections"})).array.items) |place| {
            errdefer std.debug.print("intersection {d}\n", .{passed});
            const wanted = meetings[passed];
            const bearings = (try dig(place, .{"bearings"})).array.items;
            try testing.expectEqual(wanted.roads, bearings.len);
            inline for (.{ .{ "out", wanted.out, wanted.leaves }, .{ "in", wanted.in, wanted.comes } }) |end| {
                const index = place.object.get(end[0]);
                try testing.expectEqual(end[1], if (index) |found| found.integer else null);
                if (index) |found| try testing.expectEqual(end[2], @mod(bearings[@intCast(found.integer)].integer, 360));
            }
            passed += 1;
        }
    }
    try testing.expectEqual(meetings.len, passed);
}

test "OSRM voice instructions come some seconds ahead" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const street = struct {
        fn street(name: []const u8, comptime speed: []const u8) [3]gurka.Tag {
            return .{ .{ .key = "highway", .value = "primary" }, .{ .key = "maxspeed", .value = speed }, .{ .key = "name", .value = name } };
        }
    }.street;
    var town: OsrmTown = undefined;
    try town.start(a, try gurka.mapToCoordinates(
        \\         X   Y
        \\          \  |           --M--N
        \\           \ |     --
        \\A----------BCD
        \\             |     --
        \\             |           --E--F
        \\             Z
    , 50), &.{
        .{ .label = "AB", .tags = &street("10th Avenue SE", "80") },
        .{ .label = "BC", .tags = &street("10th Avenue SE", "50") },
        .{ .label = "CD", .tags = &street("10th Avenue SE", "30") },
        .{ .label = "CX", .tags = &street("Sidestreet", "30") },
        .{ .label = "DMN", .tags = &street("Heinrich Street", "30") },
        .{ .label = "DEF", .tags = &street("Alfred Street", "30") },
        .{ .label = "YDZ", .tags = &.{ .{ .key = "highway", .value = "primary" }, .{ .key = "name", .value = "Market Street" }, .{ .key = "oneway", .value = "yes" } } },
    }, &.{}, &.{});
    defer town.deinit();
    const Cue = struct { text: []const u8, distance: f64, tolerance: f64 = 0.55 };
    const Case = struct { from: []const u8, to: []const u8, step: usize, cues: []const Cue };
    const extra = ",\"voice_instructions\":true";
    for ([_]Case{
        .{ .from = "A", .to = "D", .step = 0, .cues = &.{
            .{ .text = "Drive east on 10th Avenue SE. Then, in 700 meters, You will arrive at your destination.", .distance = 650 },
            .{ .text = "You have arrived at your destination.", .distance = 109 },
        } },
        .{ .from = "C", .to = "F", .step = 0, .cues = &.{
            .{ .text = "Drive east on 10th Avenue SE. Then Bear right onto Alfred Street.", .distance = 50 },
            .{ .text = "Bear right onto Alfred Street.", .distance = 12.5 },
        } },
        .{ .from = "X", .to = "Z", .step = 1, .cues = &.{
            .{ .text = "Turn right onto Market Street. Then You will arrive at your destination.", .distance = 50 },
        } },
        .{ .from = "A", .to = "F", .step = 0, .cues = &.{
            .{ .text = "Drive east on 10th Avenue SE. Then Bear right onto Alfred Street.", .distance = 650 },
            .{ .text = "Bear right onto Alfred Street.", .distance = 109 },
        } },
        .{ .from = "A", .to = "F", .step = 1, .cues = &.{
            .{ .text = "Continue for 900 meters.", .distance = 847, .tolerance = 1.05 },
            .{ .text = "In 300 meters, You will arrive at your destination.", .distance = 291.5 },
            .{ .text = "You have arrived at your destination.", .distance = 83.5 },
        } },
        .{ .from = "A", .to = "F", .step = 2, .cues = &.{} },
    }) |case| {
        errdefer std.debug.print("step {d} from {s} to {s}\n", .{ case.step, case.from, case.to });
        const steps = (try town.steps(a, case.from, case.to, extra)).array.items;
        const spoken = (try dig(steps[case.step], .{"voiceInstructions"})).array.items;
        for (spoken) |cue| std.log.debug("{s} at {d}", .{ (try dig(cue, .{"announcement"})).string, number(try dig(cue, .{"distanceAlongGeometry"})) });
        try testing.expectEqual(case.cues.len, spoken.len);
        for (case.cues, spoken) |wanted, cue| {
            try testing.expectEqualStrings(wanted.text, (try dig(cue, .{"announcement"})).string);
            try testing.expectEqualStrings(try std.fmt.allocPrint(a, "<speak>{s}</speak>", .{wanted.text}), (try dig(cue, .{"ssmlAnnouncement"})).string);
            try testing.expectApproxEqAbs(wanted.distance, number(try dig(cue, .{"distanceAlongGeometry"})), wanted.tolerance);
        }
    }
    try testing.expectEqualStrings("en-US", (try dig(try town.route(a, &.{ "A", "F" }, "auto", extra), .{ "routes", 0, "voiceLocale" })).string);
    try testing.expectEqualStrings("de-DE", (try dig(try town.route(a, &.{ "A", "F" }, "auto", extra ++ ",\"language\":\"de-DE\""), .{ "routes", 0, "voiceLocale" })).string);
    // Without the option there is nothing to say, and distances read out in
    // miles are miles.
    try testing.expect((try dig(try town.steps(a, "A", "F", ""), .{0})).object.get("voiceInstructions") == null);
    const miles = try town.steps(a, "A", "F", extra ++ ",\"units\":\"miles\"");
    try testing.expectApproxEqAbs(650, number(try dig(miles, .{ 0, "distance" })), 2);
    try testing.expect(std.mem.indexOf(u8, (try dig(miles, .{ 1, "voiceInstructions", 1, "announcement" })).string, "feet") != null);
}

fn expectTexts(value: std.json.Value, comptime key: []const u8, expected: []const []const u8) !void {
    try testing.expectEqual(expected.len, value.array.items.len);
    for (value.array.items, expected) |item, text| try testing.expectEqualStrings(text, (try dig(item, .{key})).string);
}

test "OSRM banners name the exit, the road and the lanes" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const Tag = gurka.Tag;
    var town: OsrmTown = undefined;
    try town.start(a, try gurka.mapToCoordinates(
        \\A-------------1-B---X
        \\                 \
        \\                  \-2
        \\                    |
        \\Y-------------------C---D
        \\                    Z
    , 50), &.{
        .{ .label = "A1", .tags = &.{ .{ .key = "name", .value = "Alley Broadway" }, .{ .key = "highway", .value = "motorway" } } },
        .{ .label = "1B", .tags = &.{ .{ .key = "name", .value = "Alley Broadway" }, .{ .key = "highway", .value = "motorway" }, .{ .key = "lanes", .value = "2" }, .{ .key = "turn:lanes", .value = "through|through;slight_right" } } },
        .{ .label = "B2", .tags = &.{ .{ .key = "name", .value = "Broadway Course" }, .{ .key = "highway", .value = "motorway_link" }, .{ .key = "destination", .value = "Destiny Town" } } },
        .{ .label = "2C", .tags = &.{ .{ .key = "name", .value = "Broadway Course" }, .{ .key = "highway", .value = "motorway_link" }, .{ .key = "destination", .value = "Destiny Town" }, .{ .key = "lanes", .value = "2" }, .{ .key = "turn:lanes", .value = "left|right" } } },
        .{ .label = "CD", .tags = &.{ .{ .key = "name", .value = "Course Drive" }, .{ .key = "highway", .value = "primary" }, .{ .key = "ref", .value = "R2" } } },
        .{ .label = "BX", .tags = &.{Tag{ .key = "highway", .value = "motorway" }} },
        .{ .label = "CY", .tags = &.{Tag{ .key = "highway", .value = "primary" }} },
        .{ .label = "CZ", .tags = &.{Tag{ .key = "highway", .value = "primary" }} },
    }, &.{.{ .label = "B", .tags = &.{ .{ .key = "highway", .value = "motorway_junction" }, .{ .key = "ref", .value = "10" } } }}, &.{});
    defer town.deinit();
    const steps = try town.steps(a, "A", "D", ",\"banner_instructions\":true");
    try testing.expectEqual(4, steps.array.items.len);
    try testing.expectEqual(0, (try dig(steps, .{ 3, "bannerInstructions" })).array.items.len);
    try testing.expectEqualStrings("10", (try dig(steps, .{ 1, "exits" })).string);
    try testing.expectEqualStrings("Destiny Town", (try dig(steps, .{ 1, "destinations" })).string);

    // The lanes come with a second banner, 400 metres before the exit.
    const first = try dig(steps, .{ 0, "bannerInstructions" });
    try testing.expectEqual(2, first.array.items.len);
    try testing.expectApproxEqAbs(800, number(try dig(first, .{ 0, "distanceAlongGeometry" })), 0.6);
    try testing.expectEqual(400, number(try dig(first, .{ 1, "distanceAlongGeometry" })));
    try testing.expect((try dig(first, .{0})).object.get("sub") == null);
    for (first.array.items) |banner| {
        try testing.expectEqualStrings("off ramp", (try dig(banner, .{ "primary", "type" })).string);
        try testing.expectEqualStrings("slight right", (try dig(banner, .{ "primary", "modifier" })).string);
        try testing.expectEqualStrings("Broadway Course", (try dig(banner, .{ "primary", "text" })).string);
        const parts = try dig(banner, .{ "primary", "components" });
        try expectTexts(parts, "type", &.{ "exit", "exit-number", "text" });
        try expectTexts(parts, "text", &.{ "Exit", "10", "Broadway Course" });
        try testing.expectEqualStrings("Destiny Town", (try dig(banner, .{ "secondary", "text" })).string);
        try expectTexts(try dig(banner, .{ "secondary", "components" }), "text", &.{"Destiny Town"});
    }
    const Lane = struct { active: bool, direction: ?[]const u8, arrows: []const []const u8 };
    const expectLanes = struct {
        fn expectLanes(value: std.json.Value, expected: []const Lane) !void {
            try testing.expectEqual(expected.len, value.array.items.len);
            for (value.array.items, expected) |lane, wanted| {
                try testing.expectEqualStrings("lane", (try dig(lane, .{"type"})).string);
                try testing.expectEqual(wanted.active, (try dig(lane, .{"active"})).bool);
                if (wanted.direction) |direction| try testing.expectEqualStrings(direction, (try dig(lane, .{"active_direction"})).string);
                const arrows = (try dig(lane, .{"directions"})).array.items;
                try testing.expectEqual(wanted.arrows.len, arrows.len);
                for (arrows, wanted.arrows) |arrow, text| try testing.expectEqualStrings(text, arrow.string);
            }
        }
    }.expectLanes;
    try expectLanes(try dig(first, .{ 1, "sub", "components" }), &.{
        .{ .active = false, .direction = null, .arrows = &.{"straight"} },
        .{ .active = true, .direction = "slight right", .arrows = &.{ "straight", "slight right" } },
    });

    const second = try dig(steps, .{ 1, "bannerInstructions" });
    try testing.expectEqual(1, second.array.items.len);
    try testing.expectApproxEqAbs(325, number(try dig(second, .{ 0, "distanceAlongGeometry" })), 15);
    try testing.expectEqualStrings("turn", (try dig(second, .{ 0, "primary", "type" })).string);
    try testing.expectEqualStrings("left", (try dig(second, .{ 0, "primary", "modifier" })).string);
    const road = try dig(second, .{ 0, "primary", "components" });
    try expectTexts(road, "type", &.{ "text", "delimiter", "text" });
    try expectTexts(road, "text", &.{ "Course Drive", "/", "R2" });
    try expectLanes(try dig(second, .{ 0, "sub", "components" }), &.{
        .{ .active = true, .direction = "left", .arrows = &.{"left"} },
        .{ .active = false, .direction = null, .arrows = &.{"right"} },
    });
    // The same lanes are at the intersection where the step begins.
    try testing.expectEqual(2, (try dig(steps, .{ 2, "intersections", 0, "lanes" })).array.items.len);
    try testing.expectEqual(true, (try dig(steps, .{ 2, "intersections", 0, "lanes", 0, "valid" })).bool);
    try testing.expectEqual(false, (try dig(steps, .{ 2, "intersections", 0, "lanes", 1, "valid" })).bool);

    try testing.expectEqualStrings("arrive", (try dig(steps, .{ 2, "bannerInstructions", 0, "primary", "type" })).string);
    try testing.expectEqualStrings("You have arrived at your destination.", (try dig(steps, .{ 2, "bannerInstructions", 0, "primary", "text" })).string);
}

test "OSRM banners show how far to go around" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const road = struct {
        fn road(comptime name: []const u8, comptime oneway: bool, comptime junction: []const u8) gurka.Tags {
            return comptime (&[_]gurka.Tag{ .{ .key = "highway", .value = "primary" }, .{ .key = "name", .value = name } } ++
                (if (oneway) &[_]gurka.Tag{.{ .key = "oneway", .value = "yes" }} else &[_]gurka.Tag{}) ++
                (if (junction.len != 0) &[_]gurka.Tag{.{ .key = "junction", .value = junction }} else &[_]gurka.Tag{}));
        }
    }.road;
    const yields: gurka.Tags = &.{ .{ .key = "highway", .value = "give_way" }, .{ .key = "direction", .value = "forward" } };
    const signs: []const gurka.Node = &.{ .{ .label = "1", .tags = yields }, .{ .label = "2", .tags = yields }, .{ .label = "3", .tags = yields } };
    const extra = ",\"banner_instructions\":true";
    // Outside of every known country people would drive on the left.
    const no_areas: routing.build.assemble.Options = .{ .scratch_dir = "", .workers = 1, .use_admin_db = false };
    {
        var town: OsrmTown = undefined;
        try town.startWith(a, try gurka.mapToCoordinates(
            \\       B
            \\      3|
            \\     J-I-H
            \\    /K   |
            \\A---1D   |
            \\     |   |
            \\     E-F-G
            \\      \2
            \\       L
        , 20), &.{
            .{ .label = "A1D", .tags = road("Road Name", true, "") },
            .{ .label = "DEFGHIJKD", .tags = road("Small Roundabout", false, "roundabout") },
            .{ .label = "B3J", .tags = road("Other", true, "") },
            .{ .label = "IB", .tags = road("Other", true, "") },
            .{ .label = "L2F", .tags = road("Other", true, "") },
            .{ .label = "EL", .tags = road("Other", true, "") },
        }, signs, &.{}, no_areas);
        defer town.deinit();
        const steps = try town.steps(a, "A", "B", extra);
        const shown = try dig(steps, .{ 0, "bannerInstructions", 0, "primary" });
        try testing.expectEqualStrings("rotary", (try dig(shown, .{"type"})).string);
        try testing.expectEqual(270, (try dig(shown, .{"degrees"})).integer);
        try testing.expectEqualStrings("Other", (try dig(shown, .{"text"})).string);
        try testing.expectEqualStrings("Small Roundabout", (try dig(steps, .{ 1, "rotary_name" })).string);
    }
    var town: OsrmTown = undefined;
    try town.startWith(a, try gurka.mapToCoordinatesAt(
        \\                        V
        \\                        |
        \\                        |
        \\                        |
        \\                        U
        \\                       / \
        \\                      3   |
        \\                      K---J
        \\                 L---/     \---I
        \\              --/               \--
        \\             /                     \
        \\            M                       H
        \\            |                       |
        \\      /----N                         G-2--\
        \\Q----R     |                         |     S------T
        \\      \--1-A                         F----/
        \\            |                       |
        \\            B                       E
        \\             \                     /
        \\              --\               /--
        \\                 C---\     /---D
        \\                      Y---Z
    , 10, .{ .lng = 13.34792, .lat = 52.51585 }), &.{
        .{ .label = "ABCYZDEFG", .tags = road("Grand Rotary", false, "circular") },
        .{ .label = "GHIJK", .tags = road("Grand Rotary", false, "circular") },
        .{ .label = "KLMNA", .tags = road("Grand Rotary", false, "circular") },
        .{ .label = "QR", .tags = road("Western Road", false, "") },
        .{ .label = "R1A", .tags = road("Western Road", true, "") },
        .{ .label = "NR", .tags = road("Western Road", true, "") },
        .{ .label = "TS", .tags = road("Eastern Road", false, "") },
        .{ .label = "S2G", .tags = road("Eastern Road", true, "") },
        .{ .label = "FS", .tags = road("Eastern Road", true, "") },
        .{ .label = "UV", .tags = road("Northern Road", false, "") },
        .{ .label = "U3K", .tags = road("Northern Road", true, "") },
        .{ .label = "JU", .tags = road("Northern Road", true, "") },
    }, signs, &.{}, no_areas);
    defer town.deinit();
    const Case = struct { from: []const u8, to: []const u8, road: []const u8, degrees: i64 };
    for ([_]Case{
        .{ .from = "Q", .to = "V", .road = "Northern Road", .degrees = 270 },
        .{ .from = "T", .to = "V", .road = "Northern Road", .degrees = 90 },
        .{ .from = "Q", .to = "T", .road = "Eastern Road", .degrees = 180 },
    }) |case| {
        errdefer std.debug.print("from {s} to {s}\n", .{ case.from, case.to });
        const steps = try town.steps(a, case.from, case.to, extra);
        inline for (.{ "rotary", "exit rotary" }, 0..) |kind, i| {
            const shown = try dig(steps, .{ i, "bannerInstructions", 0, "primary" });
            try testing.expectEqualStrings(kind, (try dig(shown, .{"type"})).string);
            try testing.expect(@abs((try dig(shown, .{"degrees"})).integer - case.degrees) < 45);
            try testing.expectEqualStrings("right", (try dig(shown, .{"driving_side"})).string);
            try testing.expectEqualStrings(case.road, (try dig(shown, .{"text"})).string);
        }
    }
    const inside = try dig(try town.steps(a, "A", "V", extra), .{ 0, "bannerInstructions", 0, "primary" });
    try testing.expectEqualStrings("exit roundabout", (try dig(inside, .{"type"})).string);
    try testing.expectEqualStrings("Northern Road", (try dig(inside, .{"text"})).string);
    try testing.expect(inside.object.get("degrees") != null);
    const ends = try dig(try town.steps(a, "Q", "F", extra), .{ 0, "bannerInstructions", 0, "primary" });
    try testing.expectEqualStrings("rotary", (try dig(ends, .{"type"})).string);
    try testing.expect(ends.object.get("degrees") != null);
}

test "OSRM matchings list every point of the trace" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const residential: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
    var town: OsrmTown = undefined;
    try town.start(a, try gurka.mapToCoordinates("A------B      C------D", 40), &.{
        .{ .label = "AB", .tags = residential }, .{ .label = "CD", .tags = residential },
    }, &.{}, &.{});
    defer town.deinit();
    var trace: std.ArrayList(u8) = .empty;
    for ([_][2][]const u8{ .{ "A", "B" }, .{ "C", "D" } }) |street| {
        const from = town.fixture.findNode(street[0]).?.location;
        const to = town.fixture.findNode(street[1]).?.location;
        for (0..5) |i| {
            const share = (@as(f64, @floatFromInt(i)) + 0.5) / 5;
            try trace.print(a, "{s}{{\"lat\":{d},\"lon\":{d}}}", .{ if (trace.items.len == 0) "" else ",", from.lat + (to.lat - from.lat) * share + 0.00002, from.lng + (to.lng - from.lng) * share });
        }
    }
    const root: std.json.Value = .{ .object = try town.endpoint.post(a, "/trace_route", try std.fmt.allocPrint(a, "{{\"format\":\"osrm\",\"costing\":\"auto\",\"shape_match\":\"map_snap\",\"shape\":[{s}]}}", .{trace.items}), 200) };
    try testing.expectEqualStrings("Ok", (try dig(root, .{"code"})).string);
    try testing.expect(root.object.get("routes") == null and root.object.get("waypoints") == null);
    const matchings = (try dig(root, .{"matchings"})).array.items;
    try testing.expectEqual(2, matchings.len);
    for (matchings) |matching| {
        try testing.expectEqual(1, number(try dig(matching, .{"confidence"})));
        try testing.expectEqual(1, (try dig(matching, .{"legs"})).array.items.len);
    }
    const points = (try dig(root, .{"tracepoints"})).array.items;
    try testing.expectEqual(10, points.len);
    for (points, 0..) |point, i| {
        errdefer std.debug.print("point {d}\n", .{i});
        const second = i >= 5;
        try testing.expectEqualStrings(if (second) "CD" else "AB", (try dig(point, .{"name"})).string);
        try testing.expectEqual(@intFromBool(second), (try dig(point, .{"matchings_index"})).integer);
        try testing.expectApproxEqAbs(2.2, number(try dig(point, .{"distance"})), 0.2);
        const waypoint = try dig(point, .{"waypoint_index"});
        switch (i % 5) {
            0 => try testing.expectEqual(0, waypoint.integer),
            4 => try testing.expectEqual(1, waypoint.integer),
            else => try testing.expect(waypoint == .null),
        }
    }
}

const Api = routing.api.proto.Api;
const protobuf_header: []const routing.server.http.Header = &.{.{ .name = "Content-Type", .value = "application/x-protobuf" }};

/// The options of a route or trace through `points` as an `Api` message.
fn wirePlaces(a: std.mem.Allocator, comptime Options: type, comptime field: []const u8, points: []const routing.geo.PointLL) !@FieldType(Options, field) {
    const places = try a.alloc(std.meta.Elem(@FieldType(Options, field)), points.len);
    for (points, places) |point, *place| place.* = .{ .ll = .{ .lat = point.lat, .lng = point.lng } };
    return places;
}

fn wireRequest(a: std.mem.Allocator, points: []const routing.geo.PointLL, options: routing.api.proto.options.Options.Values, comptime field: []const u8) ![]u8 {
    var message: Api.Values = .{ .options = options };
    @field(message.options.?, field) = try wirePlaces(a, routing.api.proto.options.Options.Values, field, points);
    const none = routing.infra.io.Deadline.none;
    return Api.encode(try a.alloc(u8, try Api.encodedSize(message, none)), message, none);
}

test "routes and traces as GPX and protobuf" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const none = routing.infra.io.Deadline.none;
    const road: gurka.Tags = &.{ .{ .key = "highway", .value = "primary" }, .{ .key = "name", .value = "A & B" } };
    var town: OsrmTown = undefined;
    try town.start(a, try gurka.mapToCoordinates(
        \\A----B----C
        \\          |
        \\          D
    , 100), &.{ .{ .label = "AB", .tags = road }, .{ .label = "BC", .tags = road }, .{ .label = "CD", .tags = road } }, &.{}, &.{});
    defer town.deinit();
    var points: [3]routing.geo.PointLL = undefined;
    for ([_][]const u8{ "A", "B", "D" }, &points) |label, *point| point.* = town.fixture.findNode(label).?.location;
    const places = try placesJson(a, &points);

    inline for (.{ .{ "/route", "locations", "" }, .{ "/trace_route", "shape", ",\"shape_match\":\"map_snap\"" } }) |case| {
        const path, const field, const extra = case;
        const request = try std.fmt.allocPrint(a, "\"costing\":\"auto\",\"{s}\":{s}{s}}}", .{ field, places, extra });
        const plain = try a.dupe(u8, (try town.endpoint.send(path, &.{}, try std.fmt.allocPrint(a, "{{{s}", .{request}), 200)).body.items);
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, plain, .{});
        const legs = (try dig(parsed, .{ "trip", "legs" })).array.items;

        // Every leg gives its whole line and then its intersections.
        const gpx = try town.endpoint.send(path, &.{}, try std.fmt.allocPrint(a, "{{\"format\":\"gpx\",{s}", .{request}), 200);
        try testing.expectEqualStrings("application/gpx+xml;charset=utf-8", gpx.content_type);
        try testing.expectEqualStrings("Content-Disposition: attachment; filename=route.gpx", gpx.extra_headers.items[0]);
        var rest: []const u8 = gpx.body.items;
        try expectNext(&rest, "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"no\"?><gpx version=\"1.1\" creator=\"libvalhalla\"><metadata/>");
        for (legs) |leg| {
            const line = try routing.api.shape.decode(a, leg.object.get("shape").?.string, none);
            for (line) |point| try expectNext(&rest, try std.fmt.allocPrint(a, "<wpt lon=\"{d:.6}\" lat=\"{d:.6}\"></wpt>", .{ point.lng, point.lat }));
            try expectNext(&rest, "<rte>");
            const end = std.mem.indexOf(u8, rest, "</rte>").?;
            const first = try std.fmt.allocPrint(a, "<rtept lon=\"{d:.6}\" lat=\"{d:.6}\"><name>", .{ line[0].lng, line[0].lat });
            try testing.expect(std.mem.startsWith(u8, rest, first));
            const last = line[line.len - 1];
            const final = try std.fmt.allocPrint(a, "<rtept lon=\"{d:.6}\" lat=\"{d:.6}\"><name>", .{ last.lng, last.lat });
            const at_end = std.mem.lastIndexOf(u8, rest[0..end], "<rtept").?;
            try testing.expect(std.mem.startsWith(u8, rest[at_end..], final));
            rest = rest[end + "</rte>".len ..];
        }
        try testing.expectEqualStrings("</gpx>", rest);

        // The same request as a message gives the same answer.
        const sent: routing.api.proto.options.Options.Values = .{ .costing_type = .auto_, .shape_match = if (extra.len == 0) .walk_or_snap else .map_snap };
        const answer = try town.endpoint.send(path, protobuf_header, try wireRequest(a, &points, sent, field), 200);
        try testing.expectEqualStrings(plain, answer.body.items);

        // As a message, the answer has the directions unless others are chosen.
        var wanted = sent;
        wanted.format = .pbf;
        const usual = try town.endpoint.send(path, protobuf_header, try wireRequest(a, &points, wanted, field), 200);
        try testing.expectEqualStrings("application/x-protobuf", usual.content_type);
        const message = try Api.decode(usual.body.items, none);
        try testing.expect(try message.get("trip", none) == null and try message.get("options", none) == null);
        var routes = try (try message.get("directions", none)).?.get("routes", none);
        var described = try (try routes.next(none)).?.get("legs", none);
        for (legs) |leg| {
            const found = (try described.next(none)).?;
            try testing.expectEqualStrings(leg.object.get("shape").?.string, try found.get("shape", none));
            var maneuvers = try found.get("maneuver", none);
            for (leg.object.get("maneuvers").?.array.items) |maneuver| {
                const step = (try maneuvers.next(none)).?;
                try testing.expectEqualStrings(maneuver.object.get("instruction").?.string, try step.get("text_instruction", none));
            }
            try testing.expect(try maneuvers.next(none) == null);
        }
        try testing.expect(try described.next(none) == null);

        wanted.pbf_field_selector = .{ .options = true, .trip = true };
        const body = try wireRequest(a, &points, wanted, field);
        const chosen = try Api.decode((try town.endpoint.send(path, protobuf_header, body, 200)).body.items, none);
        try testing.expect(try chosen.get("directions", none) == null);
        var trips = try (try chosen.get("trip", none)).?.get("routes", none);
        // The ends of a matched leg say which stops of the trace they are.
        var parts = try (try trips.next(none)).?.get("legs", none);
        for (0..legs.len) |i| {
            var ends = try (try parts.next(none)).?.get("location", none);
            for ([_]usize{ i, i + 1 }) |stop| {
                const place = (try (try ends.next(none)).?.get("correlation", none)).?;
                try testing.expectEqual(if (extra.len == 0) 0 else stop, try place.get("waypoint_index", none));
            }
        }
        try testing.expect(try parts.next(none) == null);
        const own = (try chosen.get("options", none)).?;
        try testing.expectEqual(.auto_, try own.get("costing_type", none));
        var stops = try own.get(field, none);
        for (points) |point| try testing.expectEqual(point.lat, (try (try (try stops.next(none)).?.get("ll", none)).?.get("lat", none)).?);
    }
}

test "a matrix as an OSRM table and as protobuf" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const none = routing.infra.io.Deadline.none;
    const road: gurka.Tags = &.{ .{ .key = "highway", .value = "primary" }, .{ .key = "name", .value = "High Street" } };
    var town: OsrmTown = undefined;
    try town.start(a, try gurka.mapToCoordinates(
        \\A----B----C
        \\          |
        \\          D    X----Y
    , 100), &.{ .{ .label = "ABCD", .tags = road }, .{ .label = "XY", .tags = &.{.{ .key = "highway", .value = "primary" }} } }, &.{}, &.{});
    defer town.deinit();
    town.svc.register(.sources_to_targets, routing.api.matrix_action.handle);
    const names = [_][]const u8{ "A", "B", "D", "X" };
    var points: [names.len]routing.geo.PointLL = undefined;
    for (names, &points) |label, *point| point.* = town.fixture.findNode(label).?.location;
    const sources = points[0..3];
    const targets = points[1..];
    const request = try std.fmt.allocPrint(a, "\"costing\":\"auto\",\"units\":\"miles\",\"sources\":{s},\"targets\":{s}}}", .{ try placesJson(a, sources), try placesJson(a, targets) });
    const plain: std.json.Value = .{ .object = try town.endpoint.post(a, "/sources_to_targets", try std.fmt.allocPrint(a, "{{\"shape_format\":\"polyline5\",{s}", .{request}), 200) };

    // OSRM's table is in metres whatever the units.
    const table: std.json.Value = .{ .object = try town.endpoint.post(a, "/sources_to_targets", try std.fmt.allocPrint(a, "{{\"format\":\"osrm\",{s}", .{request}), 200) };
    try testing.expectEqualStrings("Ok", (try dig(table, .{"code"})).string);
    try testing.expectEqualStrings("costmatrix", (try dig(table, .{"algorithm"})).string);
    for ([_][]const u8{ "sources", "destinations" }, [_][]const routing.geo.PointLL{ sources, targets }) |side, asked| {
        const found = table.object.get(side).?.array.items;
        try testing.expectEqual(asked.len, found.len);
        for (asked, found) |point, place| {
            const location = place.object.get("location").?.array.items;
            try testing.expectApproxEqAbs(point.lng, number(location[0]), 2e-6);
            try testing.expectApproxEqAbs(point.lat, number(location[1]), 2e-6);
            try testing.expect(number(place.object.get("distance").?) < 0.2);
        }
    }
    try testing.expectEqualStrings("High Street", (try dig(table, .{ "sources", 0, "name" })).string);
    try testing.expectEqualStrings("XY", (try dig(table, .{ "destinations", 2, "name" })).string);

    const chosen: routing.api.proto.options.Options.Values = .{
        .format = .pbf,
        .costing_type = .auto_,
        .verbose = true,
        .shape_format = .polyline5,
        .targets = try wirePlaces(a, routing.api.proto.options.Options.Values, "targets", targets),
    };
    const sent = try town.endpoint.send("/sources_to_targets", protobuf_header, try wireRequest(a, sources, chosen, "sources"), 200);
    try testing.expectEqualStrings("application/x-protobuf", sent.content_type);
    const answer = try Api.decode(sent.body.items, none);
    try testing.expect(try answer.get("options", none) == null);
    const message = (try answer.get("matrix", none)).?;
    try testing.expectEqual(.CostMatrix, try message.get("algorithm", none));
    var distances = try message.get("distances", none);
    var times = try message.get("times", none);
    var costs = try message.get("costs", none);
    var from = try message.get("from_indices", none);
    var to = try message.get("to_indices", none);
    var shapes = try message.get("shapes", none);
    var heading = try message.get("begin_heading", none);
    var lat = try message.get("end_lat", none);
    for (0..sources.len) |i| for (0..targets.len) |j| {
        const cell = try dig(plain, .{ "sources_to_targets", i, j });
        const metres = (try distances.next(none)).?;
        const secs = (try times.next(none)).?;
        const cost = (try costs.next(none)).?;
        const line = (try shapes.next(none)).?;
        const start = (try heading.next(none)).?;
        const end = (try lat.next(none)).?;
        try testing.expectEqual(i, (try from.next(none)).?);
        try testing.expectEqual(j, (try to.next(none)).?);
        const duration = try dig(table, .{ "durations", i, j });
        const distance = try dig(table, .{ "distances", i, j });
        const apart = j == 2;
        try testing.expectEqual(apart, cell.object.get("time").? == .null);
        if (apart) {
            try testing.expect(duration == .null and distance == .null);
            try testing.expectEqual(@as(f32, 99999999.9999), secs);
            try testing.expectEqual(secs, cost);
            try testing.expectEqualStrings("", line);
            continue;
        }
        try testing.expectEqual(number(cell.object.get("time").?), number(duration));
        try testing.expectEqual(number(duration), @trunc(secs));
        try testing.expectEqual(number(distance), @as(f64, @floatFromInt(metres)));
        // JSON cuts numbers off after three decimals, as RapidJSON does.
        try testing.expectApproxEqAbs(number(cell.object.get("distance").?), number(distance) * 0.000621371, 0.001);
        try testing.expectApproxEqAbs(number(cell.object.get("cost").?), cost, 0.001);
        try testing.expectApproxEqAbs(number(cell.object.get("begin_heading").?), start, 0.1);
        try testing.expectApproxEqAbs(number(cell.object.get("end_lat").?), end, 2e-6);
        try testing.expectEqualStrings(cell.object.get("shape").?.string, line);
    };
    try testing.expect(try distances.next(none) == null);
}

test "a failed request answers in the format it asked for" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const none = routing.infra.io.Deadline.none;
    var town: OsrmTown = undefined;
    try town.start(a, try gurka.mapToCoordinates("A----B", 100), &.{.{ .label = "AB", .tags = &.{.{ .key = "highway", .value = "primary" }} }}, &.{}, &.{});
    defer town.deinit();
    // One fails while the options are read, the other one afterwards.
    for ([_]struct { []const u8, u64, []const u8 }{
        .{ "{\"format\":\"pbf\",\"costing\":\"auto\",\"locations\":[{\"lat\":91,\"lon\":0}]}", 130, "route.warn.loki.location_parse_failed" },
        .{ "{\"format\":\"pbf\",\"costing\":\"auto\",\"locations\":[]}", 110, "route.warn.loki." },
    }) |case| {
        const res = try town.endpoint.send("/route", &.{}, case[0], 400);
        try testing.expectEqualStrings("application/x-protobuf", res.content_type);
        const info = (try (try Api.decode(res.body.items, none)).get("info", none)).?;
        var failures = try info.get("errors", none);
        try testing.expectEqual(case[1], try (try failures.next(none)).?.get("code", none));
        var counts = try info.get("statistics", none);
        try testing.expectStringStartsWith(try (try counts.next(none)).?.get("key", none), case[2]);
    }
    const osrm = try town.endpoint.post(a, "/route", "{\"format\":\"osrm\",\"costing\":\"auto\",\"locations\":[{\"lat\":91,\"lon\":0}]}", 400);
    try testing.expect(osrm.get("code").? == .string);
    // GPX has no way to describe a failure.
    const gpx = try town.endpoint.post(a, "/route", "{\"format\":\"gpx\",\"costing\":\"auto\",\"locations\":[]}", 400);
    try testing.expectEqual(110, gpx.get("error_code").?.integer);
    const broken = try town.endpoint.send("/route", protobuf_header, "\x0a\x05", 400);
    try testing.expect(std.mem.indexOf(u8, broken.body.items, "\"error_code\":103") != null);
}

fn expectNext(rest: *[]const u8, expected: []const u8) !void {
    try testing.expectStringStartsWith(rest.*, expected);
    rest.* = rest.*[expected.len..];
}

test "routes describe their edges in OpenLR" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var town: OsrmTown = undefined;
    try town.start(a, try gurka.mapToCoordinates(
        \\A----B----C
    , 100), &.{
        .{ .label = "AB", .tags = &.{.{ .key = "highway", .value = "primary" }} },
        .{ .label = "BC", .tags = &.{ .{ .key = "highway", .value = "secondary" }, .{ .key = "oneway", .value = "yes" } } },
    }, &.{}, &.{});
    defer town.deinit();
    const from = town.fixture.findNode("A").?.location;
    const to = town.fixture.findNode("C").?.location;
    const request = try std.fmt.allocPrint(a, "\"costing\":\"auto\",\"linear_references\":true,\"locations\":{s}}}", .{try placesJson(a, &.{ from, to })});
    const plain: std.json.Value = .{ .object = try town.endpoint.post(a, "/route", try std.fmt.allocPrint(a, "{{{s}", .{request}), 200) };
    const osrm: std.json.Value = .{ .object = try town.endpoint.post(a, "/route", try std.fmt.allocPrint(a, "{{\"format\":\"osrm\",{s}", .{request}), 200) };
    const references = (try dig(plain, .{ "trip", "linear_references" })).array.items;
    const same = (try dig(osrm, .{ "routes", 0, "linear_references" })).array.items;
    try testing.expectEqual(2, references.len);
    try testing.expectEqual(2, same.len);
    // A primary road for both directions, and a secondary one for one.
    for (references, same, [_]u8{ 2 << 3 | 2, 3 << 3 | 3 }) |reference, other, attributes| {
        try testing.expectEqualStrings(reference.string, other.string);
        var bytes: [16]u8 = undefined;
        try std.base64.standard.Decoder.decode(&bytes, reference.string);
        try testing.expectEqual(attributes, bytes[7]);
        try testing.expectEqual(attributes, bytes[14]);
        // Eastwards, and back.
        try testing.expect(bytes[8] & 0x1f == 7 or bytes[8] & 0x1f == 8);
        try testing.expect(bytes[15] == 23 or bytes[15] == 24);
    }
}

// Ported from the api case in test/gurka/test_recost.cc (Valhalla 3.9.3).
test "a route tells what other vehicles need for it" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var town: OsrmTown = undefined;
    const trunk: []const gurka.Tag = &.{ .{ .key = "highway", .value = "trunk" }, .{ .key = "hgv", .value = "no" } };
    try town.start(a, try gurka.mapToCoordinates(
        \\A--1--B-2-3-C
        \\      |     |
        \\      |     |
        \\      4     5
        \\      |     |
        \\      |     |
        \\      D--6--E--7--F
    , 10), &.{
        .{ .label = "A1B23C", .tags = trunk },
        .{ .label = "D6E7F", .tags = trunk },
        .{ .label = "B4D", .tags = &.{ .{ .key = "highway", .value = "residential" }, .{ .key = "hgv", .value = "no" } } },
        .{ .label = "C5E", .tags = trunk },
    }, &.{}, &.{});
    defer town.deinit();
    const names = [_][]const u8{ "auto", "avoid_highways", "slower", "slower_still", "slowest", "nope" };
    const vehicles =
        \\"recostings":[{"costing":"auto"},
        \\{"costing":"auto","name":"avoid_highways","use_highways":0.1},
        \\{"costing":"bicycle","name":"slower"},
        \\{"costing":"pedestrian","name":"slower_still"},
        \\{"costing":"pedestrian","name":"slowest","walking_speed":2},
        \\{"costing":"truck","name":"nope"}]
    ;
    // The same way in one leg, past a place on it, and with a stop there.
    for ([_][]const u8{ "", "through", "via", "break" }) |middle| {
        var places: std.ArrayList(u8) = .empty;
        const stops: []const []const u8 = if (middle.len == 0) &.{ "1", "7" } else &.{ "1", "2", "7" };
        for (stops, 0..) |label, i| {
            const point = town.fixture.findNode(label).?.location;
            try places.print(a, "{s}{{\"lat\":{d},\"lon\":{d},\"type\":\"{s}\"}}", .{ if (i == 0) "" else ",", point.lat, point.lng, if (i == 1 and middle.len != 0) middle else "break" });
        }
        const request = try std.fmt.allocPrint(a, "\"costing\":\"auto\",\"locations\":[{s}],{s}}}", .{ places.items, vehicles });
        const plain: std.json.Value = .{ .object = try town.endpoint.post(a, "/route", try std.fmt.allocPrint(a, "{{{s}", .{request}), 200) };
        const osrm: std.json.Value = .{ .object = try town.endpoint.post(a, "/route", try std.fmt.allocPrint(a, "{{\"format\":\"osrm\",{s}", .{request}), 200) };
        const legs: usize = if (std.mem.eql(u8, middle, "break")) 2 else 1;

        var parts: std.ArrayList(std.json.Value) = .empty;
        try parts.append(a, try dig(plain, .{ "trip", "summary" }));
        const plain_legs = (try dig(plain, .{ "trip", "legs" })).array.items;
        try testing.expectEqual(legs, plain_legs.len);
        for (plain_legs) |leg| {
            try parts.append(a, try dig(leg, .{"summary"}));
            var sums: [names.len]f64 = @splat(0);
            for ((try dig(leg, .{"maneuvers"})).array.items) |maneuver| {
                try parts.append(a, maneuver);
                for (names[0..5], sums[0..5]) |name, *sum| sum.* += number(maneuver.object.get(try std.mem.concat(a, u8, &.{ "time_", name })).?);
            }
            for (names[0..5], sums[0..5]) |name, sum|
                try testing.expectApproxEqAbs(sum, number((try dig(leg, .{"summary"})).object.get(try std.mem.concat(a, u8, &.{ "time_", name })).?), 0.01);
        }
        for (parts.items, 0..) |part, i| try expectSlower(a, part.object, "time", "time_", &names, i == 0);

        // As a message every node has them, and the first are those of the route.
        if (middle.len == 0 or legs == 2) {
            const Costing = routing.api.proto.options.Costing.Values;
            const others = [names.len]Costing{
                .{ .type = .auto_ },
                .{ .type = .auto_, .name = names[1], .options = .{ .use_highways = 0.1 } },
                .{ .type = .bicycle, .name = names[2] },
                .{ .type = .pedestrian, .name = names[3] },
                .{ .type = .pedestrian, .name = names[4], .options = .{ .walking_speed = 2 } },
                .{ .type = .truck, .name = names[5] },
            };
            const points = try a.alloc(routing.geo.PointLL, stops.len);
            for (stops, points) |label, *point| point.* = town.fixture.findNode(label).?.location;
            const sent = try town.endpoint.send("/route", protobuf_header, try wireRequest(a, points, .{
                .costing_type = .auto_,
                .format = .pbf,
                .recostings = &others,
                .pbf_field_selector = .{ .trip = true },
            }, "locations"), 200);
            const none = routing.infra.io.Deadline.none;
            var trips = try (try (try Api.decode(sent.body.items, none)).get("trip", none)).?.get("routes", none);
            var rest = try (try trips.next(none)).?.get("legs", none);
            for (plain_legs) |leg| {
                const summary = (try dig(leg, .{"summary"})).object;
                var nodes = try (try rest.next(none)).?.get("node", none);
                var count: usize = 0;
                var final: [names.len]?f64 = @splat(null);
                while (try nodes.next(none)) |node| : (count += 1) {
                    const own = (try node.get("cost", none)).?;
                    var recosts = try node.get("recosts", none);
                    for (&final, 0..) |*secs, i| {
                        const recost = (try recosts.next(none)).?;
                        const elapsed = try recost.get("elapsed_cost", none);
                        secs.* = if (elapsed) |cost| try cost.get("seconds", none) else null;
                        if (i != 0) continue;
                        inline for (.{ "elapsed_cost", "transition_cost" }) |part| {
                            const found = try recost.get(part, none);
                            if (try own.get(part, none)) |expected| {
                                inline for (.{ "seconds", "cost" }) |field|
                                    try testing.expectApproxEqAbs(try expected.get(field, none), try found.?.get(field, none), 0.0001);
                            } else try testing.expect(found == null);
                        }
                    }
                    try testing.expect(try recosts.next(none) == null);
                }
                try testing.expect(count > 1);
                for (names, final) |name, secs| {
                    const value = summary.get(try std.mem.concat(a, u8, &.{ "time_", name })).?;
                    if (secs) |known| try testing.expectApproxEqAbs(number(value), known, 0.002) else try testing.expect(value == .null);
                }
            }
            try testing.expect(try rest.next(none) == null);
        }

        const routes = (try dig(osrm, .{"routes"})).array.items;
        try testing.expectEqual(1, routes.len);
        for (routes) |route| {
            try expectSlower(a, route.object, "duration", "duration_", &names, true);
            try testing.expectApproxEqAbs(number(route.object.get("weight").?), number(route.object.get("weight_auto").?), 0.01);
            try testing.expect(route.object.get("weight_nope").? == .null);
            // Without the wish for highways the same way is dearer.
            try testing.expect(number(route.object.get("weight_avoid_highways").?) > number(route.object.get("weight_auto").?));
            for ((try dig(route, .{"legs"})).array.items) |leg| {
                try expectSlower(a, leg.object, "duration", "duration_", &names, false);
                for ((try dig(leg, .{"steps"})).array.items) |step| {
                    try expectSlower(a, step.object, "duration", "duration_", &names, false);
                    try testing.expect(step.object.get("weight_nope").? == .null);
                }
            }
        }
    }

    // A matched trace is priced the same way.
    var trace: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ "1", "B", "4", "D", "6" }, 0..) |label, i| {
        const point = town.fixture.findNode(label).?.location;
        try trace.print(a, "{s}{{\"lat\":{d},\"lon\":{d}}}", .{ if (i == 0) "" else ",", point.lat, point.lng });
    }
    for ([_][]const u8{ "map_snap", "edge_walk" }) |how| {
        const matched: std.json.Value = .{ .object = try town.endpoint.post(a, "/trace_route", try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"shape_match\":\"{s}\",\"shape\":[{s}],{s}}}", .{ how, trace.items, vehicles }), 200) };
        try expectSlower(a, (try dig(matched, .{ "trip", "summary" })).object, "time", "time_", &names, true);
    }
}

test "a walk finds the end of its first street among points that are close together" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var town: OsrmTown = undefined;
    const street: []const gurka.Tag = &.{.{ .key = "highway", .value = "residential" }};
    // The bend P is a metre before the crossing N.
    try town.start(a, try gurka.mapToCoordinates(
        \\X---------1-------------------------P
        \\                                    N-------------------------E--------2---------F
        \\                                    |                         |
        \\                                    S                         T
    , 1), &.{
        .{ .label = "XPN", .tags = street },
        .{ .label = "NE", .tags = street },
        .{ .label = "EF", .tags = street },
        .{ .label = "NS", .tags = street },
        .{ .label = "ET", .tags = street },
    }, &.{}, &.{});
    defer town.deinit();
    for ([_][2][]const u8{ .{ "1", "2" }, .{ "2", "1" } }) |trip| {
        const points = try placesJson(a, &.{ town.fixture.layout.get(trip[0]).?, town.fixture.layout.get(trip[1]).? });
        const route: std.json.Value = .{ .object = try town.endpoint.post(a, "/route", try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"locations\":{s}}}", .{points}), 200) };
        const leg = (try dig(route, .{ "trip", "legs" })).array.items[0];
        const line = (try dig(leg, .{"shape"})).string;
        const walked: std.json.Value = .{ .object = try town.endpoint.post(a, "/trace_route", try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"shape_match\":\"edge_walk\",\"encoded_polyline\":{f}}}", .{std.json.fmt(line, .{})}), 200) };
        const found = (try dig(walked, .{ "trip", "legs" })).array.items[0];
        try testing.expectEqualStrings(line, (try dig(found, .{"shape"})).string);
        try testing.expectApproxEqAbs(number(try dig(leg, .{ "summary", "length" })), number(try dig(found, .{ "summary", "length" })), 0.0011);
    }
}

/// The first vehicle is the one of the route, and the last one may not take
/// it. For a whole route the others are slower one after another.
fn expectSlower(a: std.mem.Allocator, part: std.json.ObjectMap, own: []const u8, prefix: []const u8, names: []const []const u8, whole: bool) !void {
    var least = number(part.get(own).?);
    for (names, 0..) |name, i| {
        const value = part.get(try std.mem.concat(a, u8, &.{ prefix, name })).?;
        if (i + 1 == names.len) return testing.expect(value == .null);
        if (i == 0) try testing.expectApproxEqAbs(least, number(value), 0.002);
        try testing.expect(std.math.isFinite(number(value)));
        if (whole) try testing.expect(number(value) >= least - 0.002);
        least = number(value);
    }
}

// Ported from ElevationCompareToSkadi in test/gurka/test_elevation.cc
// (Valhalla 3.9.3).
test "the heights along a route are those that /height gives for its line" {
    const hgt = routing.elevation.hgt;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var dir_buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, "/tmp/zig-routing-heights-{d}", .{std.c.getpid()});
    hgt.mkdir(dir);
    defer hgt.rmTree(dir);
    // A slope to the south-east.
    try hgt.writeTile(testing.allocator, dir, "N47E008.hgt", .raw);
    var tiles = try hgt.Tiles.init(testing.allocator, dir);
    defer tiles.deinit();
    var source: routing.elevation.Source = .{ .tiles = &tiles };

    var town: OsrmTown = undefined;
    const street: []const gurka.Tag = &.{.{ .key = "highway", .value = "secondary" }};
    try town.start(a, try gurka.mapToCoordinatesAt(
        \\A---B----E-----F
        \\    |          |
        \\    C----D     |
        \\         |     |
        \\         H-----G
    , 97, .{ .lng = 8.2, .lat = 47.5 }), &.{
        .{ .label = "ABEF", .tags = street },
        .{ .label = "BCD", .tags = street },
        .{ .label = "DH", .tags = street },
        .{ .label = "FGH", .tags = &.{ .{ .key = "highway", .value = "secondary" }, .{ .key = "bridge", .value = "yes" } } },
    }, &.{}, &.{});
    defer town.deinit();
    town.svc.register(.height, routing.api.height_action.handle);

    const Case = struct { stops: []const []const u8, middle: []const u8 = "break", legs: usize = 1 };
    for ([_]Case{
        .{ .stops = &.{ "A", "E" } },
        .{ .stops = &.{ "A", "D" } },
        .{ .stops = &.{ "E", "H" }, .legs = 1 },
        .{ .stops = &.{ "D", "A" } },
        .{ .stops = &.{ "A", "C", "H" }, .legs = 2 },
        .{ .stops = &.{ "A", "C", "H" }, .middle = "through" },
    }) |case| {
        var places: std.ArrayList(u8) = .empty;
        for (case.stops, 0..) |label, i| {
            const point = town.fixture.findNode(label).?.location;
            try places.print(a, "{s}{{\"lat\":{d},\"lon\":{d},\"type\":\"{s}\"}}", .{ if (i == 0) "" else ",", point.lat, point.lng, if (i == 0 or i + 1 == case.stops.len) "break" else case.middle });
        }
        const request = try std.fmt.allocPrint(a, "{{\"costing\":\"bicycle\",\"elevation_interval\":30,\"locations\":[{s}]}}", .{places.items});
        town.svc.state = null;
        const blind: std.json.Value = .{ .object = try town.endpoint.post(a, "/route", request, 200) };
        for ((try dig(blind, .{ "trip", "legs", 0, "elevation" })).array.items) |height| try testing.expectEqual(-500, number(height));
        town.svc.state = &source;
        const root: std.json.Value = .{ .object = try town.endpoint.post(a, "/route", request, 200) };
        const legs = (try dig(root, .{ "trip", "legs" })).array.items;
        try testing.expectEqual(case.legs, legs.len);
        for (legs) |leg| {
            try testing.expectEqual(30, number((try dig(leg, .{"elevation_interval"}))));
            const found = (try dig(leg, .{"elevation"})).array.items;
            const line = try std.json.Stringify.valueAlloc(a, .{
                .encoded_polyline = (try dig(leg, .{"shape"})).string,
                .resample_distance = 30,
                .height_precision = 1,
            }, .{});
            const heights = (try town.endpoint.post(a, "/height", line, 200)).get("height").?.array.items;
            try testing.expectEqual(heights.len, found.len);
            try testing.expect(found.len > 5);
            for (found, heights) |height, expected| try testing.expectApproxEqAbs(number(expected), number(height), 0.5);
        }
    }

    // The bridge has a bend, but goes evenly from one end to the other.
    const ends = [_]routing.geo.PointLL{ town.fixture.findNode("F").?.location, town.fixture.findNode("H").?.location };
    const over: std.json.Value = .{ .object = try town.endpoint.post(a, "/route", try std.fmt.allocPrint(a, "{{\"costing\":\"bicycle\",\"units\":\"miles\",\"elevation_interval\":30,\"locations\":{s}}}", .{try placesJson(a, &ends)}), 200) };
    const leg = try dig(over, .{ "trip", "legs", 0 });
    try testing.expectApproxEqAbs(30 * 3.28084, number(try dig(leg, .{"elevation_interval"})), 0.06);
    const heights = (try dig(leg, .{"elevation"})).array.items;
    try testing.expect(heights.len > 10);
    try testing.expectApproxEqAbs(source.get(ends[0]) * 3.28084, number(heights[0]), 0.5);
    try testing.expectApproxEqAbs(source.get(ends[1]) * 3.28084, number(heights[heights.len - 1]), 0.5);
    const step = number(heights[1]) - number(heights[0]);
    // The last step is a shorter one.
    for (heights[0 .. heights.len - 2], heights[1 .. heights.len - 1]) |from, to| try testing.expectApproxEqAbs(step, number(to) - number(from), 0.21);
}

test "options that make a road cost less than nothing are refused" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const road: []const gurka.Tag = &.{.{ .key = "highway", .value = "residential" }};
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("A----B----C", 40), &.{
        .{ .label = "AB", .tags = road }, .{ .label = "BC", .tags = road },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    const api = routing.api;
    var svc: api.service.Service = .{ .graph = &built.bundle.view };
    svc.register(.route, api.street_route.handle);
    svc.register(.optimized_route, api.optimized_route_action.handle);
    svc.register(.sources_to_targets, api.matrix_action.handle);
    svc.register(.isochrone, api.isochrone_action.handle);
    svc.register(.expansion, api.expansion_action.handle);
    svc.register(.centroid, api.centroid_action.handle);
    svc.register(.trace_route, api.trace_route_action.handle);
    svc.register(.trace_attributes, api.trace_attributes_action.handle);
    var endpoint: Endpoint = .init(&svc);
    defer endpoint.deinit();
    var points: [3]routing.geo.PointLL = undefined;
    for ([_][]const u8{ "A", "B", "C" }, &points) |label, *point| point.* = fixture.findNode(label).?.location;
    const all = try placesJson(a, &points);
    const one = try placesJson(a, points[0..1]);
    const requests = [_]struct { []const u8, []const u8 }{
        .{ "/route", try std.fmt.allocPrint(a, "\"locations\":{s}", .{all}) },
        .{ "/optimized_route", try std.fmt.allocPrint(a, "\"locations\":{s}", .{all}) },
        .{ "/sources_to_targets", try std.fmt.allocPrint(a, "\"sources\":{s},\"targets\":{s}", .{ one, all }) },
        .{ "/isochrone", try std.fmt.allocPrint(a, "\"locations\":{s},\"contours\":[{{\"time\":5}}]", .{one}) },
        .{ "/expansion", try std.fmt.allocPrint(a, "\"action\":\"route\",\"locations\":{s}", .{all}) },
        .{ "/centroid", try std.fmt.allocPrint(a, "\"locations\":{s}", .{all}) },
        .{ "/trace_route", try std.fmt.allocPrint(a, "\"shape_match\":\"edge_walk\",\"shape\":{s}", .{all}) },
        .{ "/trace_attributes", try std.fmt.allocPrint(a, "\"shape_match\":\"map_snap\",\"shape\":{s}", .{all}) },
    };
    for (requests) |request| {
        const path, const places = request;
        errdefer std.debug.print("{s}\n", .{path});
        for ([_]struct { f32, u16 }{ .{ 0.5, 200 }, .{ 0.1, 400 } }) |case| {
            const factor, const status = case;
            const body = try std.fmt.allocPrint(a, "{{\"costing\":\"truck\",\"costing_options\":{{\"truck\":{{\"low_class_factor\":{d},\"use_tolls\":1}}}},{s}}}", .{ factor, places });
            const root = try endpoint.post(a, path, body, status);
            if (status == 400) try testing.expectEqual(197, root.get("error_code").?.integer);
        }
    }
}

test "a trace with recorded times takes as long as it did" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const road: []const gurka.Tag = &.{ .{ .key = "highway", .value = "primary" }, .{ .key = "name", .value = "High Street" } };
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates("A----B----C----D", 40), &.{
        .{ .label = "AB", .tags = road }, .{ .label = "BC", .tags = road }, .{ .label = "CD", .tags = road },
    }, &.{}, &.{});
    var built = try Built.assemble(fixture.osm, 1);
    defer built.deinit();
    var svc: routing.api.service.Service = .{ .graph = &built.bundle.view };
    svc.register(.trace_route, routing.api.trace_route_action.handle);
    svc.register(.trace_attributes, routing.api.trace_attributes_action.handle);
    var endpoint: Endpoint = .init(&svc);
    defer endpoint.deinit();
    var points: [4]routing.geo.PointLL = undefined;
    for ([_][]const u8{ "A", "B", "C", "D" }, &points) |label, *point| point.* = fixture.findNode(label).?.location;
    const shape = try placesJson(a, &points);
    var stamped: std.ArrayList(u8) = .empty;
    for (points, [_]u32{ 1_700_000_000, 1_700_000_100, 1_700_000_150, 1_700_000_225 }) |point, time|
        try stamped.print(a, "{s}{{\"lat\":{d},\"lon\":{d},\"time\":{d}}}", .{ if (stamped.items.len == 0) "" else ",", point.lat, point.lng, time });

    for ([_][]const u8{ "edge_walk", "map_snap" }) |mode| for ([_][]const u8{
        try std.fmt.allocPrint(a, "[{s}]", .{stamped.items}),
        try std.fmt.allocPrint(a, "{s},\"begin_time\":1700000000,\"durations\":[100,50,75]", .{shape}),
    }) |trace| {
        const body = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"shape_match\":\"{s}\",\"use_timestamps\":true,\"shape\":{s}}}", .{ mode, trace });
        const trip = (try endpoint.post(a, "/trace_route", body, 200)).get("trip").?.object;
        try testing.expectApproxEqAbs(225, number(trip.get("summary").?.object.get("time").?), 0.001);
        const edges = (try endpoint.post(a, "/trace_attributes", body, 200)).get("edges").?.array.items;
        try testing.expectEqual(3, edges.len);
        for (edges, [_]f64{ 100, 150, 225 }) |edge, until|
            try testing.expectApproxEqAbs(until, number(edge.object.get("end_node").?.object.get("elapsed_time").?), 0.001);
    };
    // Otherwise the times only help to match, and the roads tell how long
    // it takes.
    const plain = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"shape_match\":\"map_snap\",\"shape\":[{s}]}}", .{stamped.items});
    try testing.expect(number((try endpoint.post(a, "/trace_route", plain, 200)).get("trip").?.object.get("summary").?.object.get("time").?) < 100);
    const uneven = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"use_timestamps\":true,\"durations\":[100,50],\"shape\":{s}}}", .{shape});
    try testing.expectEqual(136, (try endpoint.post(a, "/trace_route", uneven, 400)).get("error_code").?.integer);
}

/// The code of a line, as a sender with another map would write it.
fn lineCode(out: *[graph.openlr.max_encoded_bytes]u8, view: *const graph.reader.View, a: std.mem.Allocator, edges: []const format.EdgeId, shift: routing.geo.PointLL) ![]const u8 {
    var shape: std.ArrayList(routing.geo.PointLL) = .empty;
    var metres: f64 = 0;
    for (edges, 0..) |id, i| {
        const points = try view.shape(id, a);
        for (points[@intFromBool(i != 0)..]) |c| try shape.append(a, .init(c.toPoint().lng + shift.lng, c.toPoint().lat + shift.lat));
        metres += @floatFromInt((try view.edge(id)).geom.len_m);
    }
    const class = (try view.class((try view.edge(edges[0])).cls.class_id)).category.road_class;
    return graph.openlr.line(out, shape.items, class, 3, metres, .none);
}

test "the streets of a town are found by their OpenLR lines" {
    const feeds = routing.traffic;
    var random = std.Random.DefaultPrng.init(203);
    const rng = random.random();
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var built = try Built.assemble(try townDataset(a, rng, 12, 12), 2);
    defer built.deinit();
    const view = &built.bundle.view;
    // On the sender's map everything lies somewhere else by a few metres.
    for ([_]f64{ 0, 0.00004 }) |off| {
        var asked: usize = 0;
        var right: usize = 0;
        for (view.edges, 0..) |edge, i| {
            const id: format.EdgeId = @fromBackingInt(@as(u32, @intCast(i)));
            const class = try view.class(edge.cls.class_id);
            if (!class.forwardAccess().auto or edge.geom.len_m < 15) continue;
            asked += 1;
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            var text: [graph.openlr.max_encoded_bytes]u8 = undefined;
            const code = try lineCode(&text, view, arena.allocator(), &.{id}, .init((rng.float(f64) * 2 - 1) * off, (rng.float(f64) * 2 - 1) * off));
            var points: [feeds.openlr.max_points]feeds.openlr.Point = undefined;
            const found = try feeds.openlr_match.match(arena.allocator(), view, try feeds.openlr.decodeText(code, &points), .{}, .none);
            if (found != .pieces) continue;
            // The rounded ends may reach a metre or so into the next streets.
            var covered: f64 = 0;
            var other: f64 = 0;
            for (found.pieces) |piece| {
                const metres = (piece.end - piece.begin) * @as(f64, @floatFromInt((try view.edge(piece.edge)).geom.len_m));
                if (piece.edge == id) covered += metres else other += metres;
            }
            const slack = 3 + 2 * off * 111_195;
            if (covered >= @as(f64, @floatFromInt(edge.geom.len_m)) - slack and other <= slack) right += 1;
        }
        errdefer std.debug.print("{d} of {d} streets with the map off by {d}\n", .{ right, asked, off });
        try testing.expect(asked > 300);
        try testing.expect(right * 100 >= asked * @as(usize, if (off == 0) 99 else 95));
    }
}

test "a line with offsets, a one-way street and lines that are nowhere" {
    const feeds = routing.traffic;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "primary" }};
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates(
        \\A-----B-----C-----D
        \\            |
        \\            E
    , 50), &.{
        .{ .label = "AB", .tags = &.{ .{ .key = "highway", .value = "primary" }, .{ .key = "oneway", .value = "yes" } } },
        .{ .label = "BC", .tags = road },
        .{ .label = "CD", .tags = road },
        .{ .label = "CE", .tags = &.{.{ .key = "highway", .value = "residential" }} },
    }, &.{}, &.{});
    var built = try Built.assembleWithOptions(fixture.osm, .{ .scratch_dir = "", .workers = 1, .use_admin_db = false });
    defer built.deinit();
    const view = &built.bundle.view;
    const way = [_]format.EdgeId{ try directedBetween(view, &fixture, "A", "B"), try directedBetween(view, &fixture, "B", "C"), try directedBetween(view, &fixture, "C", "D") };
    var text: [graph.openlr.max_encoded_bytes]u8 = undefined;
    var points: [feeds.openlr.max_points]feeds.openlr.Point = undefined;
    var line = try feeds.openlr.decodeText(try lineCode(&text, view, a, &way, .init(0, 0)), &points);
    const whole = (try feeds.openlr_match.match(a, view, line, .{}, .none)).pieces;
    try testing.expectEqual(3, whole.len);
    for (way, whole) |id, piece| {
        try testing.expectEqual(id, piece.edge);
        try testing.expectApproxEqAbs(0, piece.begin, 0.01);
        try testing.expectApproxEqAbs(1, piece.end, 0.01);
    }
    // Each street has a third of the length.
    line.start = .{ .share = 0.5 };
    line.end = .{ .metres = 60 };
    const middle = (try feeds.openlr_match.match(a, view, line, .{}, .none)).pieces;
    try testing.expectEqual(2, middle.len);
    try testing.expectEqual(way[1], middle[0].edge);
    try testing.expectApproxEqAbs(0.5, middle[0].begin, 0.02);
    try testing.expectEqual(way[2], middle[1].edge);
    try testing.expectApproxEqAbs(0.8, middle[1].end, 0.02);
    line.start = .{ .share = 0.7 };
    line.end = .{ .share = 0.4 };
    try testing.expectEqual(.empty, (try feeds.openlr_match.match(a, view, line, .{}, .none)).failure);
    line.start = .{ .metres = 0 };
    line.end = .{ .metres = 0 };

    // The sender says that the way is twice as long.
    points[0].metres *= 2;
    try testing.expectEqual(.no_way, (try feeds.openlr_match.match(a, view, line, .{}, .none)).failure);
    points[0].metres /= 2;
    // Nobody drives it the other way round, because it begins with a one-way street.
    std.mem.swap(feeds.openlr.Point, &points[0], &points[1]);
    points[0].metres = points[1].metres;
    points[0].lowest_class = points[1].lowest_class;
    try testing.expectEqual(.no_street, (try feeds.openlr_match.match(a, view, line, .{}, .none)).failure);
    std.mem.swap(feeds.openlr.Point, &points[0], &points[1]);
    points[0].at.lat += 0.01;
    try testing.expectEqual(.no_street, (try feeds.openlr_match.match(a, view, line, .{}, .none)).failure);
}

/// A server that has a new document every few minutes, and trouble in between.
const MockFeed = struct {
    codes: []const []const u8,
    rng: std.Random,
    now: u64 = 0,
    /// Of the document that it has now.
    version: u64 = 0,
    asked: usize = 0,
    unchanged: usize = 0,
    failed: usize = 0,
    last_ms: u64 = 0,
    now_ms: u64 = 0,
    /// The least time between two requests that it saw.
    least_ms: u64 = std.math.maxInt(u64),
    /// Nobody answers at all in this time.
    outage: [2]u64,
    /// The first street of the last document that was read, and its speed.
    speed: u32 = 0,
    observed_at: u64 = 0,

    const Self = @This();

    fn get(context: *anyopaque, a: std.mem.Allocator, _: *const routing.traffic.poll.Feed, ask: *const routing.build.download.Ask, told: *routing.build.download.Told) anyerror!?[]const u8 {
        const self: *Self = @ptrCast(@alignCast(context));
        if (self.asked != 0) self.least_ms = @min(self.least_ms, self.now_ms - self.last_ms);
        self.last_ms = self.now_ms;
        self.asked += 1;
        errdefer self.failed += 1;
        if (self.now >= self.outage[0] and self.now < self.outage[1]) return error.ConnectionRefused;
        switch (self.rng.uintLessThan(u8, 40)) {
            0 => return error.DeadlineExceeded,
            1 => {
                told.retry_after_s = 300;
                return error.SourceBusy;
            },
            2 => return error.SourceRefused,
            else => {},
        }
        const version = self.now / 180;
        const etag = try std.fmt.allocPrint(a, "\"{d}\"", .{version});
        told.etag = etag;
        if (ask.etag) |known| if (std.mem.eql(u8, known, etag)) {
            told.unchanged = true;
            self.unchanged += 1;
            return null;
        };
        var out: std.ArrayList(u8) = .empty;
        const speed = 5 + self.rng.uintLessThan(u32, 40);
        const observed_at = version * 180;
        try out.print(a, "{{\"made\":{d},\"parts\":[", .{observed_at});
        for (self.codes, 0..) |code, i| {
            if (i != 0) try out.append(a, ',');
            try out.print(a, "{{\"where\":\"{s}\",\"kmh\":{d},\"at\":{d}}}", .{ code, if (i == 0) speed else 5 + self.rng.uintLessThan(u32, 40), observed_at });
        }
        // Rows that nobody can use, in every document.
        try out.print(a, ",{{\"where\":\"nonsense\",\"kmh\":10,\"at\":{d}}},{{\"kmh\":10}}]}}", .{observed_at});
        switch (self.rng.uintLessThan(u8, 30)) {
            // It broke off, or it is the page of a proxy.
            0 => return self.broken(out.items[0..self.rng.uintLessThan(usize, out.items.len)]),
            1 => return self.broken("<html><body>Bad Gateway</body></html>"),
            2 => return self.broken(""),
            else => {},
        }
        self.speed = speed;
        self.observed_at = observed_at;
        return out.items;
    }

    fn broken(self: *Self, body: []const u8) []const u8 {
        self.failed += 1;
        return body;
    }
};

test "a feed is asked for a day in which much goes wrong" {
    const feeds = routing.traffic;
    var random = std.Random.DefaultPrng.init(24);
    const rng = random.random();
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var built = try Built.assemble(try townDataset(a, rng, 8, 8), 2);
    defer built.deinit();
    const view = &built.bundle.view;
    const dir = try built.root.child("bundle");
    defer dir.close();
    defer dir.deleteFile(feeds.live.filename) catch {};
    defer dir.deleteFile("traffic-expiry.bin") catch {};
    var feeder = try feeds.feed.Feeder.open(testing.allocator, dir, try view.liveTrafficGraph(), view.edge_key_index.?, 900, .none);
    defer feeder.close();

    var codes: std.ArrayList([]const u8) = .empty;
    var first: ?format.EdgeId = null;
    for (view.edges, 0..) |edge, i| {
        const id: format.EdgeId = @fromBackingInt(@as(u32, @intCast(i)));
        if (!(try view.class(edge.cls.class_id)).forwardAccess().auto or edge.geom.len_m < 60) continue;
        if (first == null) first = id;
        var text: [graph.openlr.max_encoded_bytes]u8 = undefined;
        try codes.append(a, try a.dupe(u8, try lineCode(&text, view, a, &.{id}, .init(0, 0))));
        if (codes.items.len == 50) break;
    }
    try testing.expectEqual(50, codes.items.len);

    const config = try feeds.poll.Config.parse(a,
        \\{"feeds":[{"name":"mock","url":"https://example.org/","attribution":"Nobody","licence":"CC0-1.0","every_s":60,
        \\"layout":{"format":"json","rows":"parts","openlr":"where","speed":"kmh","observed_at":"at","clock":"unix"}}]}
    , struct {
        pub fn get(_: @This(), _: []const u8) ?[]const u8 {
            return null;
        }
    }{});
    const begin: u64 = 1_798_675_200;
    var mock: MockFeed = .{ .codes = codes.items, .rng = rng, .outage = .{ begin + 10 * 3600, begin + 12 * 3600 } };
    const fetcher: feeds.poll.Fetcher = .{ .context = &mock, .get = MockFeed.get };
    var shared: feeds.poll.Shared = .{ .view = view, .feeder = &feeder };
    var source = try feeds.poll.Source.open(testing.allocator, &config.feeds[0], 7, .none);
    defer source.close();

    var fresh: usize = 0;
    var failures: usize = 0;
    var known: usize = 0;
    var seconds: u64 = 0;
    while (seconds < 24 * 3600) : (seconds += 5) {
        const now = begin + seconds;
        const now_ms = seconds * 1000;
        _ = try shared.expire(now, .none);
        if (now_ms >= source.schedule.next_ms) {
            var round: std.heap.ArenaAllocator = .init(testing.allocator);
            defer round.deinit();
            mock.now = now;
            mock.now_ms = now_ms;
            const report = try source.turn(round.allocator(), &shared, fetcher, now, now_ms, .none);
            switch (report.result) {
                .fresh => {
                    fresh += 1;
                    try testing.expectEqual(52, report.rows);
                    try testing.expectEqual(1, report.invalid);
                    try testing.expectEqual(50, report.matched);
                    try testing.expectEqual(1, report.unmatched.invalid_code);
                    try testing.expectEqualStrings("nonsense", report.examples[0]);
                },
                .unchanged => {},
                .failed => failures += 1,
            }
        }
        // What the overlay says is what the last good document said, until that is too old.
        const speed = feeder.writer.view.record(first.?).?.overallKph();
        if (mock.observed_at != 0 and now <= mock.observed_at + 900) {
            known += 1;
            try testing.expectApproxEqAbs(@as(f64, @floatFromInt(mock.speed)), @as(f64, @floatFromInt(speed)), 2);
        } else try testing.expectEqual(feeds.live.Record.unknown, feeder.writer.view.record(first.?).?);
    }
    errdefer std.debug.print("asked {d}, fresh {d}, unchanged {d}, failed {d} and {d}, least {d} ms, known {d}\n", .{ mock.asked, fresh, mock.unchanged, failures, mock.failed, mock.least_ms, known });
    try testing.expectEqual(mock.failed, failures);
    try testing.expectEqual(mock.asked, fresh + mock.unchanged + failures);
    // Never more often than once a minute, and about once in three for nothing new.
    try testing.expect(mock.least_ms >= 60_000);
    try testing.expect(mock.asked > 1000 and mock.asked < 1441);
    try testing.expect(fresh > 380 and failures > 60 and mock.unchanged > 500);
    // Unknown is only what it has to be, about the two hours without an answer.
    try testing.expect(known * 5 > 21 * 3600 and known * 5 < 23 * 3600);
}

test "live speeds reach a server that began before the feed, and move on to a new graph" {
    const feeds = routing.traffic;
    const OwnedFeeder = routing.cli.traffic.OwnedFeeder;
    const Current = routing.api.dataset.Current;
    var random = std.Random.DefaultPrng.init(31);
    const rng = random.random();
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var built: [2]Built = undefined;
    var ready: usize = 0;
    defer for (built[0..ready]) |*one| one.deinit();
    for (&built) |*one| {
        one.* = try Built.assembleWithOptions(try townDataset(a, rng, 5, 5), .{ .scratch_dir = "", .workers = 1, .ordering = .{ .kind = .nested_dissection, .leaf_edges = 24 } });
        ready += 1;
    }
    const parent = try io.Directory.open(".");
    defer parent.close();
    const links = try parent.temporaryChild();
    defer parent.deleteDir(&links.name) catch {};
    defer links.dir.close();
    defer links.dir.deleteFile("current") catch {};
    var bundles: [2]io.Directory = undefined;
    var targets: [2][:0]const u8 = undefined;
    for (&built, &bundles, &targets) |*one, *dir, *target| {
        dir.* = try one.root.child("bundle");
        target.* = try std.fmt.allocPrintSentinel(a, "../{s}/bundle", .{one.name}, 0);
    }
    defer for (bundles) |dir| {
        dir.deleteFile(feeds.live.filename) catch {};
        dir.deleteFile("traffic-expiry.bin") catch {};
        dir.close();
    };
    try links.dir.link(targets[0], "current");
    const path = try std.fmt.allocPrint(a, "{s}/current", .{links.name});

    var stopping: std.atomic.Value(bool) = .init(false);
    var current = try Current.init(testing.allocator, .{ .path = path, .metric_bytes = 64 << 20 }, 1, &stopping, null);
    defer current.deinit();
    try testing.expect(!try current.findSpeeds());
    const begin: u64 = 1_798_675_200;
    // A request holds on to the graph that it started with.
    const early = current.active.load(.acquire).served();
    try testing.expectEqual(null, early.speedOverlays(begin, 300).view);

    var owned = try OwnedFeeder.open(testing.allocator, path, 900, .none);
    defer owned.close();
    try testing.expectEqual(null, owned.newer(testing.allocator));
    try testing.expect(try current.findSpeeds());
    try testing.expect(!try current.findSpeeds());
    const Fed = struct {
        fn first(view: *const graph.reader.View) !format.EdgeId {
            for (view.edges, 0..) |edge, i| {
                if ((try view.class(edge.cls.class_id)).forwardAccess().auto) return @fromBackingInt(@as(u32, @intCast(i)));
            }
            return error.TestUnexpectedResult;
        }

        fn tell(feeder: *feeds.feed.Feeder, view: *const graph.reader.View, kph: u32, now: u64) !format.EdgeId {
            const edge = try first(view);
            const key = try view.edge_key_index.?.key(edge);
            var text: [256]u8 = undefined;
            const line = try std.fmt.bufPrint(&text, "edge_key,speed\n\"{d},{d},{d},{s}\",{d}\n", .{ key.way_id, key.begin_node, key.end_node, if (key.flags.reversed) "reverse" else "forward", kph });
            const report = try feeder.apply(testing.allocator, line, .csv, now, .none);
            defer report.deinit(testing.allocator);
            try testing.expectEqual(1, report.applied);
            return edge;
        }
    };
    const edge = try Fed.tell(&owned.feeder, &owned.bundle.view, 24, begin);
    const served = current.active.load(.acquire).served();
    try testing.expectEqual(24, served.speedOverlays(begin, 300).live(edge).?.overall * 2);
    // The feed says how long its speeds count, whatever the server would do.
    try testing.expectEqual(24, served.speedOverlays(begin + 900, 300).live(edge).?.overall * 2);
    try testing.expectEqual(null, served.speedOverlays(begin + 901, 300).view);
    try testing.expectEqual(null, early.speedOverlays(begin, 300).view);
    // Bounds need another look at each update.
    const limits = served.speed_limits.?;
    try testing.expectEqual(null, limits.known(served.live_traffic));
    try testing.expect(!try current.findSpeeds());
    const usual = limits.known(served.live_traffic).?;
    _ = try Fed.tell(&owned.feeder, &owned.bundle.view, 200, begin + 10);
    try testing.expectEqual(null, limits.known(served.live_traffic));
    try testing.expect(!try current.findSpeeds());
    const raised = limits.known(served.live_traffic).?;
    try testing.expect(raised.hash != usual.hash);
    try testing.expectEqual(225, raised.kph[@backingInt(edge)]);

    // A refresh replaces the graph. Both follow it, in either order.
    try links.dir.link(targets[1], "current");
    var report: routing.api.dataset.Report = .{};
    try current.reload(&.{}, &report);
    try testing.expect(!try current.findSpeeds());
    var next = owned.newer(testing.allocator) orelse return error.TestUnexpectedResult;
    std.mem.swap(OwnedFeeder, &owned, &next);
    next.close();
    try testing.expectEqual(null, owned.newer(testing.allocator));
    try testing.expect(try current.findSpeeds());
    const other = try Fed.tell(&owned.feeder, &owned.bundle.view, 36, begin + 60);
    try testing.expectEqual(36, current.active.load(.acquire).served().speedOverlays(begin + 60, 300).live(other).?.overall * 2);
    // Its incidents are found with it.
    try testing.expect(current.active.load(.acquire).served().incidents != null);
}

const traffic_incidents = routing.traffic.incidents;

/// A town whose server reads the live speeds and incidents of a feeder.
const LiveTown = struct {
    town: OsrmTown,
    dir: io.Directory,
    feeder: routing.traffic.feed.Feeder,
    served: graph.reader.Bundle,

    /// The streets of upstream's incidents, with C, B, E and H one after the other.
    fn startWithIncidents(self: *LiveTown, a: std.mem.Allocator, relations: []const gurka.Relation) !void {
        const kinds = [_][2][]const u8{
            .{ "AB", "tertiary" },  .{ "BC", "service" },   .{ "DEF", "primary" }, .{ "GHI", "primary" },
            .{ "ADG", "motorway" }, .{ "BE", "secondary" }, .{ "EH", "tertiary" },
        };
        var ways: [kinds.len + 1]gurka.Way = undefined;
        for (kinds, ways[0..kinds.len]) |kind, *way| way.* = .{ .label = kind[0], .tags = try a.dupe(gurka.Tag, &.{ .{ .key = "highway", .value = kind[1] }, .{ .key = "driving_side", .value = "left" } }) };
        ways[kinds.len] = .{ .label = "WXYZW", .tags = &.{} };
        return self.start(a, try gurka.mapToCoordinatesAt(
            \\A----------0----------B----------1----------C
            \\|                     |
            \\|                     |
            \\W---------------------|-------------------------X
            \\|                     |
            \\D----------4----------E----------5----------F
            \\|                     |
            \\6                     7
            \\|                     |
            \\G----------8----------H----------9----------I
            \\
            \\Z-----------------------------------------------Y
        , 100, .{ .lng = -111.962238354, .lat = 49.003392362 }), &ways, relations);
    }

    fn start(self: *LiveTown, a: std.mem.Allocator, layout: gurka.NodeLayout, ways: []const gurka.Way, relations: []const gurka.Relation) !void {
        try self.town.start(a, layout, ways, &.{}, relations);
        errdefer self.town.deinit();
        self.dir = try self.town.built.root.child("bundle");
        errdefer self.dir.close();
        const base = &self.town.built.bundle.view;
        self.feeder = try .open(testing.allocator, self.dir, try base.liveTrafficGraph(), base.edge_key_index.?, 300, .none);
        errdefer self.feeder.close();
        var path: [80]u8 = undefined;
        self.served = try .open(try std.fmt.bufPrint(&path, "{s}/bundle", .{self.town.built.name}));
        self.town.svc.graph = &self.served.view;
        self.town.svc.register(.locate, routing.api.locate_action.handle);
        self.town.svc.register(.tile, routing.api.tile_action.handle);
        self.town.svc.register(.trace_attributes, routing.api.trace_attributes_action.handle);
    }

    fn stop(self: *LiveTown) void {
        self.served.close();
        self.feeder.close();
        for ([_][:0]const u8{ routing.traffic.live.filename, "traffic-expiry.bin", traffic_incidents.filename }) |name| self.dir.deleteFile(name) catch {};
        self.dir.close();
        self.town.deinit();
    }

    fn key(self: *LiveTown, a: std.mem.Allocator, street: []const u8) ![]const u8 {
        const base = &self.town.built.bundle.view;
        const known = try base.edge_key_index.?.key(try directedBetween(base, &self.town.fixture, street[0..1], street[1..2]));
        return std.fmt.allocPrint(a, "{d},{d},{d},{s}", .{ known.way_id, known.begin_node, known.end_node, if (known.flags.reversed) "reverse" else "forward" });
    }

    fn incidents(self: *LiveTown, input: []const u8) !traffic_incidents.Report {
        return self.feeder.setIncidents(testing.allocator, input, @intCast(io.wallSeconds()), .none);
    }

    fn speeds(self: *LiveTown, input: []const u8) !void {
        const report = try self.feeder.apply(testing.allocator, input, .jsonl, @intCast(io.wallSeconds()), .none);
        defer report.deinit(testing.allocator);
        try testing.expectEqual(report.rows, report.applied);
    }
};

const IncidentPlace = struct { []const u8, f64, f64, u64 };
/// The incident, its leg, and the street and the part where it begins and ends.
const IncidentSpan = struct { u64, usize, []const u8, f64, []const u8, f64 };

// Ported from test/gurka/test_incidents.cc (Valhalla 3.9.3).
test "incidents of the streets of a route become spans of its line" {
    const Case = struct { stops: []const []const u8, places: []const IncidentPlace, spans: []const IncidentSpan };
    const down = [_][]const u8{ "C", "H" };
    const cases = [_]Case{
        .{ .stops = &.{ "C", "B" }, .places = &.{.{ "CB", 0.25, 0.75, 1234 }}, .spans = &.{.{ 1234, 0, "CB", 0.25, "CB", 0.75 }} },
        .{ .stops = &.{ "C", "B" }, .places = &.{.{ "CB", 0, 1, 1234 }}, .spans = &.{.{ 1234, 0, "CB", 0, "CB", 1 }} },
        .{ .stops = &.{ "C", "B" }, .places = &.{.{ "CB", 0, 0.5, 1234 }}, .spans = &.{.{ 1234, 0, "CB", 0, "CB", 0.5 }} },
        .{ .stops = &.{ "C", "B" }, .places = &.{.{ "CB", 0.5, 1, 1234 }}, .spans = &.{.{ 1234, 0, "CB", 0.5, "CB", 1 }} },
        .{ .stops = &down, .places = &.{ .{ "CB", 0.5, 1, 1234 }, .{ "BE", 0, 1, 8888 }, .{ "EH", 0, 0.5, 5555 } }, .spans = &.{ .{ 1234, 0, "CB", 0.5, "CB", 1 }, .{ 8888, 0, "BE", 0, "BE", 1 }, .{ 5555, 0, "EH", 0, "EH", 0.5 } } },
        // One incident on three streets.
        .{ .stops = &down, .places = &.{ .{ "CB", 0.25, 0.4, 123 }, .{ "CB", 0.5, 1, 456 }, .{ "BE", 0, 1, 456 }, .{ "EH", 0, 0.5, 456 }, .{ "EH", 0.75, 0.9, 789 } }, .spans = &.{ .{ 123, 0, "CB", 0.25, "CB", 0.4 }, .{ 456, 0, "CB", 0.5, "EH", 0.5 }, .{ 789, 0, "EH", 0.75, "EH", 0.9 } } },
        .{ .stops = &down, .places = &.{ .{ "CB", 0.25, 0.75, 123 }, .{ "CB", 0.5, 1, 456 }, .{ "BE", 0, 1, 456 }, .{ "EH", 0, 0.5, 456 }, .{ "EH", 0.25, 0.9, 789 } }, .spans = &.{ .{ 123, 0, "CB", 0.25, "CB", 0.75 }, .{ 456, 0, "CB", 0.5, "EH", 0.5 }, .{ 789, 0, "EH", 0.25, "EH", 0.9 } } },
        .{ .stops = &down, .places = &.{ .{ "CB", 0.25, 0.5, 123 }, .{ "CB", 0.5, 1, 456 }, .{ "BE", 0, 1, 456 }, .{ "EH", 0, 0.5, 456 }, .{ "EH", 0.5, 0.9, 789 } }, .spans = &.{ .{ 123, 0, "CB", 0.25, "CB", 0.5 }, .{ 456, 0, "CB", 0.5, "EH", 0.5 }, .{ 789, 0, "EH", 0.5, "EH", 0.9 } } },
        .{ .stops = &down, .places = &.{ .{ "CB", 0.5, 1, 123 }, .{ "CB", 0.5, 1, 456 } }, .spans = &.{ .{ 123, 0, "CB", 0.5, "CB", 1 }, .{ 456, 0, "CB", 0.5, "CB", 1 } } },
        .{ .stops = &.{ "C", "B", "E", "H" }, .places = &.{ .{ "CB", 0.25, 0.75, 123 }, .{ "CB", 0.5, 1, 456 }, .{ "BE", 0, 1, 456 }, .{ "BE", 0, 1, 789 }, .{ "EH", 0, 0.5, 456 }, .{ "EH", 0, 0.9, 789 } }, .spans = &.{ .{ 123, 0, "CB", 0.25, "CB", 0.75 }, .{ 456, 0, "CB", 0.5, "CB", 1 }, .{ 456, 1, "BE", 0, "BE", 1 }, .{ 789, 1, "BE", 0, "BE", 1 }, .{ 456, 2, "EH", 0, "EH", 0.5 }, .{ 789, 2, "EH", 0, "EH", 0.9 } } },
        // The route begins and ends in the middle of a street.
        .{ .stops = &.{ "1", "9" }, .places = &.{ .{ "CB", 0.25, 0.75, 123 }, .{ "HI", 0.25, 0.75, 456 } }, .spans = &.{ .{ 123, 0, "CB", 0.5, "CB", 0.75 }, .{ 456, 0, "HI", 0.25, "HI", 0.5 } } },
        .{ .stops = &.{ "1", "9" }, .places = &.{ .{ "CB", 0.1, 0.2, 123 }, .{ "HI", 0.6, 0.7, 456 } }, .spans = &.{} },
        // Points.
        .{ .stops = &.{ "C", "B" }, .places = &.{.{ "CB", 0.25, 0.25, 123 }}, .spans = &.{.{ 123, 0, "CB", 0.25, "CB", 0.25 }} },
        .{ .stops = &down, .places = &.{.{ "CB", 0, 0, 123 }}, .spans = &.{.{ 123, 0, "CB", 0, "CB", 0 }} },
        .{ .stops = &.{ "C", "B" }, .places = &.{.{ "CB", 1, 1, 123 }}, .spans = &.{.{ 123, 0, "CB", 1, "CB", 1 }} },
        .{ .stops = &down, .places = &.{ .{ "CB", 0.5, 0.5, 123 }, .{ "BE", 0, 0, 456 }, .{ "EH", 0.2, 0.2, 789 } }, .spans = &.{ .{ 123, 0, "CB", 0.5, "CB", 0.5 }, .{ 456, 0, "BE", 0, "BE", 0 }, .{ 789, 0, "EH", 0.2, "EH", 0.2 } } },
        .{ .stops = &down, .places = &.{ .{ "CB", 0.5, 0.5, 123 }, .{ "CB", 0.5, 0.5, 456 }, .{ "BE", 1, 1, 789 }, .{ "BE", 1, 1, 987 }, .{ "EH", 0.9, 0.9, 654 }, .{ "EH", 0.9, 0.9, 321 } }, .spans = &.{ .{ 123, 0, "CB", 0.5, "CB", 0.5 }, .{ 456, 0, "CB", 0.5, "CB", 0.5 }, .{ 789, 0, "BE", 1, "BE", 1 }, .{ 987, 0, "BE", 1, "BE", 1 }, .{ 654, 0, "EH", 0.9, "EH", 0.9 }, .{ 321, 0, "EH", 0.9, "EH", 0.9 } } },
        .{ .stops = &down, .places = &.{ .{ "CB", 1, 1, 123 }, .{ "BE", 0, 0, 123 }, .{ "BE", 1, 1, 456 }, .{ "EH", 0, 0, 456 } }, .spans = &.{ .{ 123, 0, "CB", 1, "CB", 1 }, .{ 456, 0, "BE", 1, "BE", 1 } } },
        .{ .stops = &.{ "1", "B", "E", "9" }, .places = &.{
            .{ "CB", 0.25, 0.75, 123 }, .{ "CB", 0.6, 1, 456 },   .{ "CB", 1, 1, 666 },   .{ "BE", 0, 0, 666 },      .{ "BE", 0, 1, 456 },    .{ "BE", 0, 1, 789 },
            .{ "BE", 0.6, 0.6, 321 },   .{ "EH", 0, 0.5, 456 },   .{ "EH", 0, 0.6, 789 }, .{ "EH", 0.65, 0.65, 10 }, .{ "EH", 0.7, 1, 2 },    .{ "HI", 0, 0.1, 2 },
            .{ "HI", 0, 0.7, 3 },       .{ "CB", 0.3, 0.3, 654 }, .{ "CB", 0.1, 0.3, 5 }, .{ "HI", 0.9, 0.9, 6 },    .{ "HI", 0.6, 0.95, 7 },
        }, .spans = &.{
            .{ 123, 0, "CB", 0.5, "CB", 0.75 }, .{ 456, 0, "CB", 0.6, "CB", 1 }, .{ 666, 0, "CB", 1, "CB", 1 },
            .{ 666, 1, "BE", 0, "BE", 0 },      .{ 456, 1, "BE", 0, "BE", 1 },   .{ 789, 1, "BE", 0, "BE", 1 },
            .{ 321, 1, "BE", 0.6, "BE", 0.6 },  .{ 456, 2, "EH", 0, "EH", 0.5 }, .{ 789, 2, "EH", 0, "EH", 0.6 },
            .{ 10, 2, "EH", 0.65, "EH", 0.65 }, .{ 2, 2, "EH", 0.7, "HI", 0.1 }, .{ 3, 2, "HI", 0, "HI", 0.5 },
        } },
    };
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var live: LiveTown = undefined;
    try live.startWithIncidents(a, &.{});
    defer live.stop();
    const fixture = &live.town.fixture;
    for (cases, 0..) |case, nth| {
        errdefer std.debug.print("case {d}\n", .{nth});
        var ids: std.AutoArrayHashMapUnmanaged(u64, std.ArrayList(u8)) = .empty;
        for (case.places) |place| {
            const street, const begin, const end, const id = place;
            const entry = try ids.getOrPutValue(a, id, .empty);
            try entry.value_ptr.print(a, "{s}{{\"edge_key\":\"{s}\",\"begin\":{d},\"end\":{d}}}", .{ if (entry.found_existing) "," else "", try live.key(a, street), begin, end });
        }
        var input: std.ArrayList(u8) = .empty;
        for (ids.keys(), ids.values()) |id, places| try input.print(a, "{{\"id\":{d},\"type\":\"weather\",\"locations\":[{s}]}}\n", .{ id, places.items });
        const report = try live.incidents(input.items);
        defer report.deinit(testing.allocator);
        try testing.expectEqual(case.places.len, report.places);

        const extra = ",\"shape_format\":\"geojson\",\"filters\":{\"action\":\"include\",\"attributes\":[\"incidents\"]}";
        const answer = try live.town.route(a, case.stops, "auto", extra);
        const line = (try dig(answer, .{ "routes", 0, "geometry", "coordinates" })).array.items;
        var first: usize = 0;
        var seen: usize = 0;
        for ((try dig(answer, .{ "routes", 0, "legs" })).array.items, 0..) |leg, i| {
            // The indices count from the first point of the leg.
            if (i != 0) while (pointOf(line[first]).distance(fixture.findNode(case.stops[i]).?.location) > 1) : (first += 1) {};
            var before: i64 = 0;
            for (if (leg.object.get("incidents")) |list| list.array.items else &.{}) |incident| {
                const id = try std.fmt.parseInt(u64, incident.object.get("id").?.string, 10);
                const span = for (case.spans) |span| {
                    if (span[0] == id and span[1] == i) break span;
                } else return error.UnexpectedIncident;
                seen += 1;
                const begin = incident.object.get("geometry_index_start").?.integer;
                const end = incident.object.get("geometry_index_end").?.integer;
                errdefer std.debug.print("incident {d} on leg {d} from {d} to {d}\n", .{ id, i, begin, end });
                try testing.expect(before <= begin and begin <= end);
                before = begin;
                for ([_]i64{ begin, end }, [_][]const u8{ span[2], span[4] }, [_]f64{ span[3], span[5] }) |index, street, part| {
                    const tail = fixture.findNode(street[0..1]).?.location;
                    const head = fixture.findNode(street[1..2]).?.location;
                    const point = pointOf(line[first + @as(usize, @intCast(index))]);
                    try testing.expect(point.distance(tail.pointAlongSegment(head, part)) < 3);
                }
            }
        }
        try testing.expectEqual(case.spans.len, seen);
        // Nobody else hears of them.
        const quiet = try live.town.route(a, case.stops, "auto", "");
        try testing.expect((try dig(quiet, .{ "routes", 0, "legs", 0 })).object.get("incidents") == null);
    }
}

fn pointOf(pair: std.json.Value) routing.geo.PointLL {
    return .init(number(pair.array.items[0]), number(pair.array.items[1]));
}

// Ported from test/gurka/test_incidents.cc (Valhalla 3.9.3).
test "routes, places and tiles say the same about an incident" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var live: LiveTown = undefined;
    try live.startWithIncidents(a, &.{.{ .members = &.{.{ .kind = .way, .ref = "WXYZW", .role = "outer" }}, .tags = &.{
        .{ .key = "type", .value = "boundary" },       .{ .key = "boundary", .value = "administrative" },
        .{ .key = "admin_level", .value = "2" },       .{ .key = "name", .value = "United States" },
        .{ .key = "ISO3166-1:alpha2", .value = "US" }, .{ .key = "ISO3166-1", .value = "US" },
    } }});
    defer live.stop();
    const street = try live.key(a, "BE");
    const include = ",\"shape_format\":\"geojson\",\"filters\":{\"action\":\"include\",\"attributes\":[\"incidents\",\"shape_attributes.congestion\",\"shape_attributes.closure\"]}";
    {
        const report = try live.incidents(try std.fmt.allocPrint(a,
            \\{{"id":1234,"type":"accident","impact":"major","description":"fender bender","long_description":"two cars, right lane","sub_type":"collision","sub_type_description":"rear end","creation_time":1600000000,"start_time":1600000000,"end_time":33600003600,"num_lanes_blocked":1,"length":120,"clear_lanes":"left lane open","road_closed":true,"alertc_codes":[201],"lanes_blocked":["right"],"congestion":42,"display_ll":{{"lat":48.999,"lon":-111.94}},"locations":[{{"edge_key":"{s}","begin":0.25,"end":0.5}}]}}
        , .{street}));
        defer report.deinit(testing.allocator);
        try testing.expectEqual(1, report.places);
    }
    var on_route = try dig(try live.town.route(a, &.{ "C", "H" }, "auto", include), .{ "routes", 0, "legs", 0, "incidents", 0 });
    const from = live.town.fixture.findNode("B").?.location;
    const to = live.town.fixture.findNode("E").?.location;
    const place = from.pointAlongSegment(to, 0.4);
    const body = try std.fmt.allocPrint(a, "{{\"verbose\":true,\"costing\":\"auto\",\"locations\":{s}}}", .{try placesJson(a, &.{place})});
    const located = (try std.json.parseFromSliceLeaky(std.json.Value, a, (try live.town.endpoint.send("/locate", &.{}, body, 200)).body.items, .{ .allocate = .alloc_always }));
    var found: usize = 0;
    for ((try dig(located, .{ 0, "edges" })).array.items) |edge| {
        try testing.expectEqual(0, edge.object.get("live_speed").?.object.count());
        const list = edge.object.get("incidents") orelse continue;
        found += 1;
        try testing.expectEqual(1, list.array.items.len);
        const known = list.array.items[0].object;
        try testing.expectEqualStrings("2020-09-13T12:26:40Z", known.get("start_time").?.string);
        // Only the route knows where on its line this is, and in which country.
        try testing.expectEqualStrings("US", on_route.object.get("iso_3166_1_alpha2").?.string);
        try testing.expectEqualStrings("USA", on_route.object.get("iso_3166_1_alpha3").?.string);
        for ([_][]const u8{ "geometry_index_start", "geometry_index_end", "iso_3166_1_alpha2", "iso_3166_1_alpha3" }) |name| try testing.expect(on_route.object.orderedRemove(name));
        try testing.expectEqualStrings(try std.json.Stringify.valueAlloc(a, on_route, .{}), try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = known }, .{}));
    }
    try testing.expectEqual(1, found);

    // A tile has the line and the point to show the incident at.
    const scale: f64 = 1 << 14;
    const x: u32 = @intFromFloat((place.lng + 180) / 360 * scale);
    const y: u32 = @intFromFloat((1 - std.math.asinh(@tan(std.math.degreesToRadians(place.lat))) / std.math.pi) / 2 * scale);
    for ([_]bool{ true, false }) |shown| {
        const ask = try std.fmt.allocPrint(a, "{{\"tile\":{{\"x\":{d},\"y\":{d},\"z\":14}},\"filters\":{{\"action\":\"include\",\"attributes\":[\"incident.id\",\"incident.type\",\"incident.iso_3166_1_alpha3\"]}}{s}}}", .{ x, y, if (shown) "" else ",\"tile_options\":{\"exclude_layers\":[\"incidents\"]}" });
        const bytes = (try live.town.endpoint.send("/tile", &.{}, ask, 200)).body.items;
        var tile = try routing.tiles.mvt_decode.parse(testing.allocator, bytes, .none);
        defer tile.deinit();
        const layer = for (tile.layers) |layer| {
            if (std.mem.eql(u8, layer.name, "incidents")) break layer;
        } else {
            try testing.expect(!shown);
            continue;
        };
        try testing.expect(shown);
        try testing.expectEqual(2, layer.features.len);
        try testing.expectEqual(.point, layer.features[0].kind.?);
        try testing.expectEqual(.linestring, layer.features[1].kind.?);
        try testing.expectEqual(1234, layer.features[1].id.?);
        try testing.expectEqual(3, layer.keys.len);
        try testing.expectEqualStrings("accident", layer.values[0].string);
        try testing.expectEqual(1234, layer.values[1].unsigned);
        try testing.expectEqualStrings("USA", layer.values[2].string);
    }

    // Speeds come and expire without the incidents. The first half of the
    // street is slow, and nobody gets through the rest.
    try live.speeds(try std.fmt.allocPrint(a, "{{\"edge_key\":\"{s}\",\"speed\":40,\"speed1\":20,\"breakpoint1\":127,\"congestion1\":32,\"speed2\":0,\"congestion2\":63}}", .{street}));
    const leg = try dig(try live.town.route(a, &.{ "C", "H" }, "auto", include ++ ",\"date_time\":{\"type\":0},\"costing_options\":{\"auto\":{\"ignore_closures\":true}}"), .{ "routes", 0, "legs", 0 });
    try testing.expectEqual(1, leg.object.get("incidents").?.array.items.len);
    // C, B, a quarter, almost half, half, E, H.
    const busy = (try dig(leg, .{ "annotation", "congestion" })).array.items;
    try testing.expectEqual(6, busy.len);
    for (busy, [_]i64{ 0, 32, 32, 63, 63, 0 }) |value, expected| try testing.expectEqual(expected, value.integer);
    const closed = (try dig(leg, .{"closures"})).array.items;
    try testing.expectEqual(1, closed.len);
    try testing.expectEqual(3, closed[0].object.get("geometry_index_start").?.integer);
    try testing.expectEqual(5, closed[0].object.get("geometry_index_end").?.integer);
    const slowed = try std.json.parseFromSliceLeaky(std.json.Value, a, (try live.town.endpoint.send("/locate", &.{}, body, 200)).body.items, .{ .allocate = .alloc_always });
    for ((try dig(slowed, .{ 0, "edges" })).array.items) |edge| {
        if (edge.object.get("incidents") == null) continue;
        const speed = edge.object.get("live_speed").?.object;
        try testing.expectEqual(40, speed.get("overall_speed").?.integer);
        try testing.expectEqual(20, speed.get("speed_0").?.integer);
        try testing.expectEqual(0.5, number(speed.get("congestion_0").?));
        try testing.expectEqual(0, speed.get("speed_1").?.integer);
        try testing.expectEqual(.null, std.meta.activeTag(speed.get("speed_2").?));
    }

    // The next list replaces the last one, and so does an empty one.
    for ([_]usize{ 1, 0 }) |count| {
        const input = if (count == 0) "" else try std.fmt.allocPrint(a, "{{\"id\":7,\"type\":\"planned_event\",\"locations\":[{{\"edge_key\":\"{s}\"}}]}}", .{try live.key(a, "CB")});
        const report = try live.incidents(input);
        defer report.deinit(testing.allocator);
        try testing.expectEqual(count, report.places);
        const later = try dig(try live.town.route(a, &.{ "C", "H" }, "auto", include), .{ "routes", 0, "legs", 0 });
        if (count == 0) {
            try testing.expect(later.object.get("incidents") == null);
        } else {
            try testing.expectEqualStrings("7", (try dig(later, .{ "incidents", 0, "id" })).string);
        }
    }
    // A file that is broken costs the incidents and not the route.
    {
        const report = try live.incidents(try std.fmt.allocPrint(a, "{{\"id\":7,\"type\":\"planned_event\",\"locations\":[{{\"edge_key\":\"{s}\"}}]}}", .{street}));
        defer report.deinit(testing.allocator);
        try live.dir.writeAtomic(traffic_incidents.filename, "broken");
        const plain = ",\"id\":\"again\"" ++ include;
        try testing.expect((try dig(try live.town.route(a, &.{ "C", "H" }, "auto", plain), .{ "routes", 0, "legs", 0 })).object.get("incidents") == null);
    }
}

// Ported from test/gurka/test_closure_annotations.cc (Valhalla 3.9.3).
test "a leg lists the parts of its line that are closed" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const road: gurka.Tags = &.{ .{ .key = "highway", .value = "primary" }, .{ .key = "maxspeed", .value = "36" } };
    var live: LiveTown = undefined;
    try live.start(a, try gurka.mapToCoordinatesAt(
        \\A-1----2-B
        \\         |
        \\         3
        \\         |
        \\         C
        \\         |
        \\         4
        \\         |
        \\         D-5---E
    , 100, .{ .lng = 0.05, .lat = 0.2 }), &.{
        .{ .label = "AB", .tags = road }, .{ .label = "BC", .tags = road },
        .{ .label = "CD", .tags = road }, .{ .label = "DE", .tags = road },
    }, &.{});
    defer live.stop();
    var speeds: std.ArrayList(u8) = .empty;
    for ([_][2][]const u8{
        .{ "AB", "\"speed\":36,\"breakpoint1\":127,\"speed2\":0" }, .{ "BC", "\"speed\":0" },                                                 .{ "CB", "\"speed\":0" },
        .{ "CD", "\"speed\":36" },                                  .{ "DE", "\"speed\":36,\"speed1\":0,\"breakpoint1\":127,\"speed2\":36" },
    }) |row| try speeds.print(a, "{{\"edge_key\":\"{s}\",{s}}}\n", .{ try live.key(a, row[0]), row[1] });
    try live.speeds(speeds.items);
    const Case = struct { from: []const u8, to: []const u8, points: usize, closures: []const [2]i64 };
    for ([_]Case{
        .{ .from = "1", .to = "2", .points = 3, .closures = &.{.{ 1, 2 }} },
        .{ .from = "1", .to = "3", .points = 4, .closures = &.{.{ 1, 3 }} },
        .{ .from = "1", .to = "4", .points = 5, .closures = &.{.{ 1, 3 }} },
        .{ .from = "2", .to = "4", .points = 4, .closures = &.{.{ 0, 2 }} },
        .{ .from = "2", .to = "3", .points = 3, .closures = &.{.{ 0, 2 }} },
        .{ .from = "A", .to = "E", .points = 7, .closures = &.{ .{ 1, 3 }, .{ 4, 5 } } },
    }) |case| {
        errdefer std.debug.print("{s} to {s}\n", .{ case.from, case.to });
        const options = ",\"shape_format\":\"geojson\",\"date_time\":{\"type\":3,\"value\":\"current\"},\"costing_options\":{\"auto\":{\"ignore_closures\":true}}";
        const answer = try live.town.route(a, &.{ case.from, case.to }, "auto", options ++ ",\"filters\":{\"action\":\"include\",\"attributes\":[\"shape_attributes.closure\"]}");
        try testing.expectEqual(case.points, (try dig(answer, .{ "routes", 0, "geometry", "coordinates" })).array.items.len);
        const closures = (try dig(answer, .{ "routes", 0, "legs", 0, "closures" })).array.items;
        try testing.expectEqual(case.closures.len, closures.len);
        for (closures, case.closures) |closure, expected| {
            try testing.expectEqual(expected[0], closure.object.get("geometry_index_start").?.integer);
            try testing.expectEqual(expected[1], closure.object.get("geometry_index_end").?.integer);
        }
        const plain = try live.town.route(a, &.{ case.from, case.to }, "auto", options);
        try testing.expect((try dig(plain, .{ "routes", 0, "legs", 0 })).object.get("closures") == null);
    }
}

fn parkingTown(town: *OsrmTown, a: std.mem.Allocator, map: []const u8, ways: []const gurka.Way, parks: []const []const u8) !void {
    const nodes = try a.alloc(gurka.Node, parks.len);
    for (parks, nodes) |label, *node| node.* = .{ .label = label, .tags = &.{.{ .key = "amenity", .value = "parking" }} };
    try town.startWith(a, try gurka.mapToCoordinates(map, 100), ways, nodes, &.{}, .{ .scratch_dir = "", .workers = 1, .use_admin_db = false });
    town.svc.register(.expansion, routing.api.expansion_action.handle);
    town.svc.register(.sources_to_targets, routing.api.matrix_action.handle);
}

fn parkingBody(town: *OsrmTown, a: std.mem.Allocator, stops: []const []const u8, extra: []const u8) ![]const u8 {
    const points = try a.alloc(routing.geo.PointLL, stops.len);
    for (stops, points) |label, *point| point.* = if (town.fixture.findNode(label)) |node| node.location else town.fixture.layout.get(label).?;
    return std.fmt.allocPrint(a, "{{\"costing\":\"auto_pedestrian\",\"locations\":{s}{s}}}", .{ try placesJson(a, points), extra });
}

/// The types of the maneuvers, the way that each part is travelled, and the
/// streets of the whole trip.
fn checkParked(town: *OsrmTown, a: std.mem.Allocator, stops: []const []const u8, extra: []const u8, types: []const i64, driven: usize, streets: ?[]const []const u8) !std.json.Value {
    const body = try parkingBody(town, a, stops, extra);
    const root: std.json.Value = .{ .object = try town.endpoint.post(a, "/route", body, 200) };
    const maneuvers = (try dig(root, .{ "trip", "legs", 0, "maneuvers" })).array.items;
    errdefer for (maneuvers) |m| std.debug.print("{d} {s} {s}\n", .{ m.object.get("type").?.integer, m.object.get("travel_mode").?.string, m.object.get("instruction").?.string });
    try testing.expectEqual(types.len, maneuvers.len);
    var seen: std.ArrayList([]const u8) = .empty;
    for (types, maneuvers, 0..) |kind, m, i| {
        try testing.expectEqual(kind, m.object.get("type").?.integer);
        try testing.expectEqualStrings(if (i < driven) "drive" else "pedestrian", m.object.get("travel_mode").?.string);
        if (m.object.get("street_names")) |names| try seen.append(a, names.array.items[0].string);
    }
    if (streets) |wanted| {
        try testing.expectEqual(wanted.len, seen.items.len);
        for (wanted, seen.items) |street, name| try testing.expectEqualStrings(street, name);
    }
    return root;
}

// Ported from test/gurka/test_multimodal_astar.cc (Valhalla 3.9.3).
test "drive to a car park and walk on" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
    const path: gurka.Tags = &.{.{ .key = "highway", .value = "footway" }};
    {
        var town: OsrmTown = undefined;
        try parkingTown(&town, a, "A--1----2---3---B-----------C-----------D", &.{
            .{ .label = "AB", .tags = road }, .{ .label = "BC", .tags = road }, .{ .label = "CD", .tags = road },
        }, &.{"B"});
        defer town.deinit();
        const root = try checkParked(&town, a, &.{ "A", "D" }, "", &.{ 1, 45, 4 }, 1, &.{ "AB", "BC" });
        // The walk takes as long as one by itself.
        const maneuvers = (try dig(root, .{ "trip", "legs", 0, "maneuvers" })).array.items;
        const alone = try town.endpoint.post(a, "/route", try std.fmt.allocPrint(a, "{{\"costing\":\"pedestrian\",\"locations\":{s}}}", .{
            try placesJson(a, &.{ town.fixture.findNode("B").?.location, town.fixture.findNode("D").?.location }),
        }), 200);
        const walked = number(try dig(.{ .object = alone }, .{ "trip", "summary", "time" }));
        try testing.expectApproxEqAbs(walked, number(maneuvers[1].object.get("time").?), 2);
        const summary = try dig(root, .{ "trip", "summary" });
        try testing.expectApproxEqAbs(number(summary.object.get("time").?), number(maneuvers[0].object.get("time").?) + number(maneuvers[1].object.get("time").?), 0.01);
        try testing.expectApproxEqAbs(4, number(summary.object.get("length").?), 0.05);

        // The destination is a street back, so the driver walks back.
        _ = try checkParked(&town, a, &.{ "3", "1" }, "", &.{ 1, 45, 4 }, 1, &.{ "AB", "AB" });
        // Nothing to drive, and nothing to walk.
        _ = try checkParked(&town, a, &.{ "A", "B" }, "", &.{ 1, 45, 4 }, 1, null);
        // As in Valhalla it goes by the usual speeds, and starts when it is told to.
        for ([_][]const u8{ "1", "2" }) |kind| {
            const timed = try checkParked(&town, a, &.{ "A", "D" }, try std.fmt.allocPrint(a, ",\"date_time\":{{\"type\":{s},\"value\":\"2026-12-28T12:00\"}}", .{kind}), &.{ 1, 45, 4 }, 1, &.{ "AB", "BC" });
            const places = (try dig(timed, .{ "trip", "locations" })).array.items;
            const known = places[if (kind[0] == '1') 0 else 1].object.get("date_time").?.string;
            try testing.expectEqualStrings("2026-12-28T12:00", known[0..16]);
            try testing.expect(!std.mem.eql(u8, places[0].object.get("date_time").?.string, places[1].object.get("date_time").?.string));
        }

        for ([_]struct { body: []const u8, code: i64, text: []const u8 = "" }{
            .{ .body = try parkingBody(&town, a, &.{ "A", "D", "B" }, ""), .code = 150 },
            // The car park is 2.4 km from D.
            .{ .body = try parkingBody(&town, a, &.{ "A", "D" }, ",\"costing_options\":{\"pedestrian\":{\"transit_start_end_max_distance\":2000}}"), .code = 442 },
            .{ .body = try parkingBody(&town, a, &.{ "A", "D" }, ",\"costing_options\":{\"pedestrian\":{\"multimodal_start_end_max_distance\":2000}}"), .code = 442 },
            .{ .body = try parkingBody(&town, a, &.{ "A", "D" }, ",\"costing_options\":{\"pedestrian\":{\"transit_start_end_max_distance\":20000}}"), .code = 155, .text = " Min: 1 Max: 10000 (Meters)" },
            .{ .body = try parkingBody(&town, a, &.{ "A", "D" }, ",\"costing_options\":{\"pedestrian\":{\"transit_transfer_max_distance\":0}}"), .code = 156, .text = " Min: 1 Max: 10000 (Meters)" },
        }) |case| {
            const refused = try town.endpoint.post(a, "/route", case.body, 400);
            try testing.expectEqual(case.code, refused.get("error_code").?.integer);
            try testing.expect(std.mem.indexOf(u8, refused.get("error").?.string, case.text) != null);
        }
        // Only a route changes from the car to the feet.
        const place = try placesJson(a, &.{town.fixture.findNode("A").?.location});
        const table = try town.endpoint.post(a, "/sources_to_targets", try std.fmt.allocPrint(a, "{{\"costing\":\"auto_pedestrian\",\"sources\":{s},\"targets\":{s}}}", .{ place, place }), 400);
        try testing.expect(table.get("error_code") != null);

        const seen = try town.endpoint.post(a, "/expansion", try parkingBody(&town, a, &.{ "A", "D" }, ",\"action\":\"route\",\"expansion_properties\":[\"travel_mode\",\"edge_status\"]"), 200);
        try testing.expectEqualStrings("multimodal_a*", (try dig(.{ .object = seen }, .{ "properties", "algorithm" })).string);
        var modes: [2]usize = @splat(0);
        for (seen.get("features").?.array.items) |feature| {
            const mode = (try dig(feature, .{ "properties", "travel_mode" })).string;
            modes[@intFromBool(std.mem.eql(u8, mode, "pedestrian"))] += 1;
        }
        try testing.expect(modes[0] != 0 and modes[1] != 0);

        // It takes no memory from the heap once a server is warm, and stops
        // when its time is up.
        const http = routing.server.http;
        var counting = routing.infra.arena.CountingAllocator.init(testing.allocator);
        var own = routing.infra.arena.Arena.init(counting.allocator(), .{});
        defer own.deinit();
        var workspace = routing.infra.arena.Arena.init(counting.allocator(), .{});
        defer workspace.deinit();
        const body = try parkingBody(&town, a, &.{ "A", "D" }, "");
        for (0..5) |turn| {
            if (turn == 2) counting.resetCounts();
            own.reset();
            workspace.reset();
            var ctx: http.Ctx = .{ .worker_id = 0, .arena = &own, .scratch = &workspace, .deadline = if (turn == 4) .{ .at_ns = 1 } else .none };
            const req: http.Request = .{ .method = .POST, .target = "/route", .path = "/route", .query = &.{}, .headers = &.{}, .body = body, .keep_alive = false };
            var res: http.Response = .{ .gpa = own.allocator() };
            town.svc.handle(&ctx, &req, &res);
            try testing.expectEqual(@as(u16, if (turn == 4) 504 else 200), res.status);
        }
        try testing.expectEqual(0, counting.calls());
    }
    {
        var town: OsrmTown = undefined;
        try parkingTown(&town, a,
            \\A--------------B-----------C-----------D
            \\               |           |
            \\               |           |
            \\               |     Z     |
            \\               |     |     |
            \\               E-1---X     |
            \\                     |     |
            \\                     Y--2--F
            \\                     |
            \\                     U
        , &.{
            .{ .label = "AB", .tags = road }, .{ .label = "BC", .tags = road },     .{ .label = "CD", .tags = road },
            .{ .label = "BE", .tags = road }, .{ .label = "E1XY2F", .tags = road }, .{ .label = "FC", .tags = road },
            .{ .label = "XZ", .tags = road }, .{ .label = "YU", .tags = road },
        }, &.{ "1", "2" });
        defer town.deinit();
        // The second car park is nearer to the destination.
        _ = try checkParked(&town, a, &.{ "A", "D" }, "", &.{ 1, 10, 15, 10, 15, 45, 15, 10, 4 }, 5, &.{ "AB", "BE", "E1XY2F", "E1XY2F", "E1XY2F", "E1XY2F", "FC", "CD" });
    }
    {
        // The start is matched to a street, and the end to a path.
        var town: OsrmTown = undefined;
        try parkingTown(&town, a, "A--1----B----C---D---2---E", &.{
            .{ .label = "AB", .tags = road }, .{ .label = "BC", .tags = road }, .{ .label = "CD", .tags = path }, .{ .label = "DE", .tags = path },
        }, &.{"B"});
        defer town.deinit();
        const root = try town.endpoint.post(a, "/route", try parkingBody(&town, a, &.{ "1", "2" }, ""), 200);
        const maneuvers = (try dig(.{ .object = root }, .{ "trip", "legs", 0, "maneuvers" })).array.items;
        try testing.expectEqualStrings("pedestrian", maneuvers[maneuvers.len - 1].object.get("travel_mode").?.string);
        try testing.expectApproxEqAbs(1.8, number(try dig(.{ .object = root }, .{ "trip", "summary", "length" })), 0.03);
    }
}

/// Every nth crossing becomes a car park.
fn withCarParks(a: std.mem.Allocator, rng: std.Random, town: gurka.Dataset, one_in: u8) !gurka.Dataset {
    var out = town;
    const nodes = try a.dupe(gurka.OsmNode, town.nodes);
    for (nodes) |*node| if (rng.uintLessThan(u8, one_in) == 0) {
        node.tags = &.{.{ .key = "amenity", .value = "parking" }};
    };
    out.nodes = nodes;
    return out;
}

test "no other car park makes the trip cheaper" {
    const costing = routing.costing;
    const kernels = routing.match.kernel;
    const park = routing.search.park;
    const endpoints = routing.search.endpoints;
    const Car = kernels.Motor(costing.auto);
    const Foot = kernels.Active(costing.pedestrian);
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var random = std.Random.DefaultPrng.init(263);
    const rng = random.random();
    var warnings: std.ArrayList(costing.base.Warning) = .empty;
    const car_profile = try costing.auto.Model.canonicalize(try costing.auto.parse(a, .auto, .null, &warnings, .none));
    const foot_profile = try costing.pedestrian.Model.canonicalize(try costing.pedestrian.parse(a, .null, &warnings, .none));
    var compared: usize = 0;
    var walked_farther: usize = 0;
    for (0..4) |round| {
        var built = try Built.assembleWithOptions(try withCarParks(a, rng, try townDataset(a, rng, 12, 12), if (round % 2 == 0) 6 else 30), .{ .scratch_dir = "", .workers = 2 });
        defer built.deinit();
        const view = &built.bundle.view;
        const classes = view.classes.?;
        const car_tables = try costing.compiled.compileInto(costing.auto.Model, car_profile, classes, try a.alloc(f32, classes.len), .none);
        const foot_tables = try costing.compiled.compileInto(costing.pedestrian.Model, foot_profile, classes, try a.alloc(f32, classes.len), .none);
        const car: Car = .{ .profile = &car_profile, .tables = &car_tables, .arena = a, .control = .{} };
        const foot: Foot = .{ .profile = &foot_profile, .tables = &foot_tables, .mode_factor = 1.5 };
        var arena: routing.infra.arena.Arena = .init(testing.allocator, .{});
        defer arena.deinit();
        var guides: routing.infra.arena.Arena = .init(testing.allocator, .{});
        defer guides.deinit();
        var drives = try search.Search(Car, routing.search.queue.Heap).init(testing.allocator, view);
        defer drives.deinit();
        var walks = try search.Search(Foot, routing.search.queue.Heap).init(testing.allocator, view);
        defer walks.deinit();
        var to_park: routing.accel.guide.Guide(Car) = .init(&guides, null, .{ .view = view, .kernel = car });
        defer to_park.deinit();
        var to_door: routing.accel.guide.Guide(Foot) = .init(&guides, null, .{ .view = view, .kernel = foot });
        defer to_door.deinit();
        const drive = park.part(&drives, car, &to_park, .{ .costing = .auto });
        const walk = park.part(&walks, foot, &to_door, .{ .costing = .pedestrian });

        var spots: std.ArrayList(routing.geo.PointLL) = .empty;
        for (view.nodes, 0..) |*node, i| {
            if (node.attr.type == @backingInt(routing.graph.constants.NodeType.parking)) try spots.append(a, (try view.coordinate(@fromBackingInt(@as(u32, @intCast(i))))).toPoint());
        }
        for (0..40) |_| {
            // Any place on a street that is open to the one who starts or ends there.
            var ends: [2]endpoints.Ranked = undefined;
            for (&ends, 0..) |*end, side| while (true) {
                const id: routing.graph.format.EdgeId = @fromBackingInt(rng.uintLessThan(u32, @intCast(view.edges.len)));
                const edge = try view.edge(id);
                const price = if (side == 0)
                    try search.priceEdge(view, car, id, edge, .forward, .{}, true)
                else
                    try search.priceEdge(view, foot, id, edge, .forward, .{}, true);
                if (price.cost.cost == std.math.inf(f32)) continue;
                const place: endpoints.Candidate = .{ .edge = id, .fraction = 0.1 + 0.8 * rng.float(f32), .score = rng.float(f32) * 20, .begin_node = false, .end_node = false };
                end.* = .{ .all = try a.dupe(endpoints.Candidate, &.{place}), .preferred_count = 1, .ignored_filter = false };
                break;
            };
            const center = (try view.coordinate(@fromBackingInt((try view.edge(ends[1].all[0].edge)).head))).toPoint();
            const metres: f32 = if (rng.boolean()) 800 else 2415;
            // One car park at a time.
            var least: f32 = std.math.inf(f32);
            const near: routing.geo.DistanceApproximator = .init(center);
            for (spots.items) |spot| {
                if (near.distanceSquared(spot) > @as(f64, metres) * metres) continue;
                arena.reset();
                const only = park.find(&arena, drive, walk, .{ .from = ends[0], .to = ends[1], .center = spot, .metres = 1 }, .{}) catch |err| if (err == error.NoPath) continue else return err;
                least = @min(least, only.cost);
            }
            arena.reset();
            const found = park.find(&arena, drive, walk, .{ .from = ends[0], .to = ends[1], .center = center, .metres = metres }, .{}) catch |err| {
                try testing.expectEqual(error.NoPath, err);
                try testing.expectEqual(std.math.inf(f32), least);
                continue;
            };
            try testing.expectApproxEqRel(least, found.cost, 1e-4);
            const steps = try park.price(arena.allocator(), view, car, foot, found, .{});
            try testing.expectApproxEqRel(found.cost, steps[steps.len - 1].elapsed.cost + ends[0].all[0].score + ends[1].all[0].score, 1e-4);
            const node: routing.graph.format.NodeId = @fromBackingInt((try view.edge(found.segments[found.driven - 1].edge)).head);
            try testing.expectEqual(@backingInt(routing.graph.constants.NodeType.parking), (try view.node(node)).attr.type);
            try testing.expectEqual(1, found.segments[found.driven - 1].end);
            try testing.expectEqual(0, found.segments[found.driven].begin);
            compared += 1;

            // How often the nearest car park is not the best.
            var nearest: f64 = std.math.inf(f64);
            for (spots.items) |spot| nearest = @min(nearest, near.distanceSquared(spot));
            if (near.distanceSquared((try view.coordinate(node)).toPoint()) > nearest + 1) walked_farther += 1;
        }
    }
    errdefer std.debug.print("{d} trips, {d} to another car park than the nearest\n", .{ compared, walked_farther });
    try testing.expect(compared > 80 and walked_farther > 10);
}

const station_tags: gurka.Tags = &.{
    .{ .key = "amenity", .value = "bicycle_rental" },
    .{ .key = "name", .value = "Central" },
    .{ .key = "ref", .value = "7" },
    .{ .key = "capacity", .value = "12 docks" },
    .{ .key = "network", .value = "City" },
    .{ .key = "operator", .value = "Ops" },
};

/// The station's message with its fields in the order of their numbers.
const station_message = "\x0a\x07Central\x12\x017\x18\x0c\x22\x04City\x2a\x03Ops";

fn stationNode(view: *const graph.reader.View) !format.NodeId {
    for (0..view.coordinates.?.len) |i| {
        const id: format.NodeId = @fromBackingInt(@as(u32, @intCast(i)));
        if ((try view.node(id)).attr.type == @backingInt(graph.constants.NodeType.bike_share)) return id;
    }
    return error.TestStationNotFound;
}

// The connections of src/mjolnir/bssbuilder.cc (Valhalla 3.9.3).
test "a bike share station is connected to a street for walking and one for cycling" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const parent = try io.Directory.open(".");
    defer parent.close();
    const scratch = try parent.temporaryChild();
    defer parent.deleteDir(&scratch.name) catch {};
    defer scratch.dir.close();
    defer {
        for ([_][:0]const u8{ "plain", "full", "resumed" }) |name| deleteNamedBundle(scratch.dir, name);
        for ([_][:0]const u8{ "work-plain", "work-full", "work-resumed" }) |name| deleteStagedWork(scratch.dir, name);
        scratch.dir.deleteFile("town.osm.pbf") catch {};
    }
    const road: gurka.Tag = .{ .key = "highway", .value = "residential" };
    const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates(
        \\A----B----C
        \\     |
        \\     |
        \\     |
        \\     |  S
        \\     |
        \\D----E----F
    , 20), &.{
        .{ .label = "AB", .tags = &.{road} },
        .{ .label = "BC", .tags = &.{road} },
        .{ .label = "DE", .tags = &.{road} },
        .{ .label = "BE", .tags = &.{ .{ .key = "highway", .value = "footway" }, .{ .key = "bicycle", .value = "no" } } },
        .{ .label = "EF", .tags = &.{ .{ .key = "highway", .value = "cycleway" }, .{ .key = "foot", .value = "no" }, .{ .key = "layer", .value = "1" } } },
    }, &.{.{ .label = "S", .tags = station_tags }}, &.{});
    const input = try std.fs.path.join(a, &.{ &scratch.name, "town.osm.pbf" });
    try fixture.osm.writePbf(a, input);
    const child = struct {
        fn path(alloc: std.mem.Allocator, dir: []const u8, name: []const u8) ![]const u8 {
            return std.fs.path.join(alloc, &.{ dir, name });
        }
    }.path;
    const with: build.edges.Content.Choice = .{ .import_bike_share_stations = true };
    var diagnostic: build.driver.Diagnostic = .{};
    for ([_]build.driver.Options{
        .{ .inputs = &.{input}, .work_dir = try child(a, &scratch.name, "work-plain"), .output = try child(a, &scratch.name, "plain"), .workers = 1 },
        .{ .inputs = &.{input}, .work_dir = try child(a, &scratch.name, "work-full"), .output = try child(a, &scratch.name, "full"), .workers = 2, .content = with },
        .{ .inputs = &.{input}, .work_dir = try child(a, &scratch.name, "work-resumed"), .output = try child(a, &scratch.name, "resumed"), .workers = 1, .content = with, .to = .edges },
        .{ .inputs = &.{input}, .work_dir = try child(a, &scratch.name, "work-resumed"), .output = try child(a, &scratch.name, "resumed"), .workers = 2, .content = with, .from = .order },
    }) |options| {
        const stats = try build.driver.run(testing.allocator, options, null, &diagnostic);
        stats.deinit(testing.allocator);
    }
    // The steps before were made with stations.
    try testing.expectError(error.CheckpointInputMismatch, build.driver.run(testing.allocator, .{ .inputs = &.{input}, .work_dir = try child(a, &scratch.name, "work-resumed"), .output = try child(a, &scratch.name, "other"), .workers = 1, .content = .{ .import_bike_share_stations = false }, .from = .order }, null, &diagnostic));
    var plain = try graph.reader.Bundle.openVerified(try child(a, &scratch.name, "plain"), .none, null);
    defer plain.close();
    try testing.expectError(error.TestStationNotFound, stationNode(&plain.view));
    var full = try graph.reader.Bundle.openVerified(try child(a, &scratch.name, "full"), .none, null);
    defer full.close();
    var resumed = try graph.reader.Bundle.openVerified(try child(a, &scratch.name, "resumed"), .none, null);
    defer resumed.close();
    for (std.enums.values(format.SectionKind)) |kind| {
        const one = full.view.header(kind);
        const two = resumed.view.header(kind);
        try testing.expectEqual(one == null, two == null);
        if (one) |header| try testing.expectEqual(header.payload_hash, two.?.payload_hash);
    }

    const view = &full.view;
    const station = try stationNode(view);
    const spot = fixture.layout.get("S").?;
    try testing.expectEqual(spot.toFixed(), try view.coordinate(station));
    const exits = try view.outEdgeRange(station);
    try testing.expectEqual(4, exits.count());
    const Leg = struct { to: []const u8, metres: u24, walk: bool, way: []const u8 };
    for ([_]Leg{
        .{ .to = "B", .metres = 140, .walk = true, .way = "BE" },
        .{ .to = "E", .metres = 100, .walk = true, .way = "BE" },
        .{ .to = "E", .metres = 100, .walk = false, .way = "EF" },
        .{ .to = "F", .metres = 80, .walk = false, .way = "EF" },
    }) |leg| {
        const target = try at(view, fixture.findNode(leg.to).?.location.toFixed());
        const id = for (exits.first..exits.end) |i| {
            const id: format.EdgeId = @fromBackingInt(@as(u32, @intCast(i)));
            const edge = try view.edge(id);
            if (edge.head == @backingInt(target) and (try view.class(edge.cls.class_id)).forwardAccess().pedestrian == leg.walk) break id;
        } else return error.TestEdgeNotFound;
        const street = if (std.mem.eql(u8, leg.way, "BE")) try directedBetween(view, &fixture, "B", "E") else try directedBetween(view, &fixture, "E", "F");
        for ([_]format.EdgeId{ id, try view.oppEdge(id) }) |direction| {
            const edge = try view.edge(direction);
            const class = try view.class(edge.cls.class_id);
            try testing.expect(class.flags.bike_share_connection);
            const access = class.forwardAccess();
            try testing.expectEqual(leg.walk, access.pedestrian);
            try testing.expectEqual(!leg.walk, access.bicycle);
            try testing.expect(!access.auto and !access.truck);
            try testing.expectApproxEqAbs(@as(f64, @floatFromInt(leg.metres)), @as(f64, @floatFromInt(edge.geom.len_m)), 1.5);
            const beside = try view.edge(street);
            try testing.expectEqual((try view.class(beside.cls.class_id)).category.use, class.category.use);
            try testing.expectEqual(beside.speed[0], edge.speed[0]);
            try testing.expectEqual(try view.wayId(street), try view.wayId(direction));
            // The name of the street, what else is known of it, and the station.
            const names = try view.namesWithOptions(direction, .{ .include_tagged = true });
            const own = try view.namesWithOptions(street, .{ .include_tagged = true });
            try testing.expectEqual(own.count() + 1, names.count());
            for (0..own.count()) |i| try testing.expectEqualStrings((try own.at(i)).text, (try names.at(i)).text);
            const last = try names.at(own.count());
            try testing.expectEqual(graph.linguistics.Tag.bike_share_station, last.tagged.?);
            try testing.expectEqualStrings(station_message, last.text);
        }
    }

    // The crossings and streets are as they are without the station.
    const pairs = [_][2][]const u8{ .{ "A", "B" }, .{ "B", "C" }, .{ "B", "E" }, .{ "D", "E" }, .{ "E", "F" } };
    for (pairs) |pair| for ([_][2][]const u8{ pair, .{ pair[1], pair[0] } }) |one| {
        const before = try plain.view.edge(try directedBetween(&plain.view, &fixture, one[0], one[1]));
        const after = try view.edge(try directedBetween(view, &fixture, one[0], one[1]));
        try testing.expectEqual(before.geom, after.geom);
        try testing.expectEqual(before.speed, after.speed);
        try testing.expectEqual((try plain.view.class(before.cls.class_id)).*, (try view.class(after.cls.class_id)).*);
        for (pairs) |next| for ([_][2][]const u8{ next, .{ next[1], next[0] } }) |two| {
            if (!std.mem.eql(u8, one[1], two[0])) continue;
            const exit = try plain.view.edge(try directedBetween(&plain.view, &fixture, two[0], two[1]));
            const same = try view.edge(try directedBetween(view, &fixture, two[0], two[1]));
            const row = try plain.view.turnRow(@fromBackingInt(before.head), before.cls.opp_local);
            const other = try view.turnRow(@fromBackingInt(after.head), after.cls.opp_local);
            try testing.expectEqual(row[exit.cls.local], other[same.cls.local]);
        };
    };
}

test "a bike share station needs a street for each part close by" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const station: gurka.Tags = &.{.{ .key = "amenity", .value = "bicycle_rental" }};
    const only_feet: gurka.Tags = &.{ .{ .key = "highway", .value = "footway" }, .{ .key = "bicycle", .value = "no" } };
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
    const Case = struct { map: []const u8, ways: []const gurka.Way, metres: f64, connected: u64, edges: u64 };
    for ([_]Case{
        // One street for both needs two connections.
        .{ .map = "A-1-B", .ways = &.{.{ .label = "AB", .tags = road }}, .metres = 50, .connected = 1, .edges = 3 },
        // Nobody may cycle here.
        .{ .map = "A-1-B", .ways = &.{.{ .label = "AB", .tags = only_feet }}, .metres = 50, .connected = 0, .edges = 1 },
        // The street for cycling is 600 m away.
        .{ .map = "A-1-B  C-D", .ways = &.{ .{ .label = "AB", .tags = only_feet }, .{ .label = "CD", .tags = road } }, .metres = 120, .connected = 0, .edges = 2 },
        // The station is a crossing itself.
        .{ .map = "A-1-B", .ways = &.{ .{ .label = "A1", .tags = road }, .{ .label = "1B", .tags = road } }, .metres = 50, .connected = 1, .edges = 4 },
    }) |case| {
        const fixture = try gurka.Map.init(a, try gurka.mapToCoordinates(case.map, case.metres), case.ways, &.{.{ .label = "1", .tags = station }}, &.{});
        var built = try Built.assembleWithOptions(fixture.osm, .{ .scratch_dir = "", .workers = 1, .content = .{ .import_bike_share_stations = true } });
        defer built.deinit();
        try testing.expectEqual(case.connected, built.stats.source.bike_share_stations);
        try testing.expectEqual(1 - case.connected, built.stats.source.unconnected_bike_share_stations);
        try testing.expectEqual(case.edges, built.stats.source.edges);
        if (case.connected != 0) _ = try stationNode(&built.bundle.view) else try testing.expectError(error.TestStationNotFound, stationNode(&built.bundle.view));
    }
}

/// A straight road with a station near each end.
fn stationTown(town: *OsrmTown, a: std.mem.Allocator) !void {
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
    try town.startWith(a, try gurka.mapToCoordinates(
        \\    S                                T
        \\A---B------------------C-------------D---E
        \\                       |
        \\                       F
    , 100), &.{
        .{ .label = "AB", .tags = road }, .{ .label = "BC", .tags = road }, .{ .label = "CD", .tags = road },
        .{ .label = "DE", .tags = road }, .{ .label = "CF", .tags = road },
    }, &.{
        .{ .label = "S", .tags = station_tags },
        .{ .label = "T", .tags = &.{ .{ .key = "amenity", .value = "bicycle_rental" }, .{ .key = "name", .value = "" }, .{ .key = "ref", .value = "8" } } },
    }, &.{}, .{ .scratch_dir = "", .workers = 1, .use_admin_db = false, .content = .{ .import_bike_share_stations = true } });
    town.svc.register(.expansion, routing.api.expansion_action.handle);
    town.svc.register(.sources_to_targets, routing.api.matrix_action.handle);
    town.svc.register(.optimized_route, routing.api.optimized_route_action.handle);
}

const Part = struct { mode: []const u8, change: enum { none, rent, @"return" } = .none };

/// How each part of a trip is travelled, without the maneuvers that change
/// nothing.
fn partsOf(a: std.mem.Allocator, leg: std.json.Value) ![]const Part {
    var out: std.ArrayList(Part) = .empty;
    for ((try dig(leg, .{"maneuvers"})).array.items) |m| {
        const mode = m.object.get("travel_mode").?.string;
        const text = m.object.get("instruction").?.string;
        const part: Part = .{ .mode = mode, .change = if (std.mem.startsWith(u8, text, "Then rent a bike at BSS. ")) .rent else if (std.mem.startsWith(u8, text, "Then return the bike to BSS. ")) .@"return" else .none };
        if (part.change == .none and out.items.len != 0 and std.mem.eql(u8, mode, out.items[out.items.len - 1].mode)) continue;
        try out.append(a, part);
    }
    return out.items;
}

// Ported from TruckRegression in test/gurka/test_route.cc (Valhalla 3.9.3).
test "a trip turns round at a through stop only where the street ends" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const service: gurka.Tags = &.{.{ .key = "highway", .value = "service" }};
    var town: OsrmTown = undefined;
    try town.start(a, try gurka.mapToCoordinates(
        \\A---1---m-------B
        \\
        \\
        \\
        \\C---3-------G-------D
    , 10), &.{ .{ .label = "AB", .tags = service }, .{ .label = "CGD", .tags = service } }, &.{
        .{ .label = "G", .tags = &.{ .{ .key = "barrier", .value = "gate" }, .{ .key = "access", .value = "no" } } },
    }, &.{});
    defer town.deinit();
    const Case = struct { from: []const u8, stop: []const u8, metres: f64 };
    for ([_]Case{
        .{ .from = "1", .stop = "B", .metres = 240 },
        // It goes on to the end of the street first.
        .{ .from = "1", .stop = "m", .metres = 240 },
        .{ .from = "3", .stop = "G", .metres = 160 },
    }) |case| for ([_][]const u8{ "auto", "truck", "bicycle", "pedestrian" }) |costing| for ([_][]const u8{ "through", "break_through" }) |kind| for ([_]bool{ false, true }) |arrive| {
        errdefer std.debug.print("{s} from {s} by {s} {s}, arriving {}\n", .{ kind, case.from, case.stop, costing, arrive });
        const start = town.fixture.layout.get(case.from).?;
        const stop = town.fixture.layout.get(case.stop).?;
        const body = try std.fmt.allocPrint(a, "{{\"costing\":\"{s}\"{s},\"locations\":[{{\"lat\":{d},\"lon\":{d}}},{{\"lat\":{d},\"lon\":{d},\"type\":\"{s}\"}},{{\"lat\":{d},\"lon\":{d}}}]}}", .{
            costing, if (arrive) ",\"date_time\":{\"type\":2,\"value\":\"2026-12-01T12:00\"}" else "", start.lat, start.lng, stop.lat, stop.lng, kind, start.lat, start.lng,
        });
        const root = try town.endpoint.post(a, "/route", body, 200);
        const trip: std.json.Value = .{ .object = root };
        try testing.expectEqual(@as(usize, if (kind[0] == 'b') 2 else 1), (try dig(trip, .{ "trip", "legs" })).array.items.len);
        try testing.expectApproxEqAbs(case.metres, 1000 * number(try dig(trip, .{ "trip", "summary", "length" })), 4);
    };
}

// Ported from ExcludeUnpavedTest in
// test/gurka/test_exclude_unpaved_smoothness.cc (Valhalla 3.9.3).
test "with exclude_unpaved a trip may start and end on unpaved streets" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const road: gurka.Tag = .{ .key = "highway", .value = "residential" };
    const loose: gurka.Tags = &.{ road, .{ .key = "surface", .value = "compacted" } };
    const paved: gurka.Tags = &.{road};
    var town: OsrmTown = undefined;
    try town.start(a, try gurka.mapToCoordinates(
        \\E----F----G----H----I----A----J----K----L
        \\                              |    |
        \\                              |    |
        \\                              |    |
        \\                              |    |
        \\                              M----N
    , 100), &.{
        .{ .label = "EF", .tags = loose }, .{ .label = "FG", .tags = loose }, .{ .label = "GH", .tags = paved },
        .{ .label = "HI", .tags = loose }, .{ .label = "IA", .tags = loose }, .{ .label = "IJ", .tags = paved },
        .{ .label = "JK", .tags = loose }, .{ .label = "KL", .tags = paved }, .{ .label = "JM", .tags = paved },
        .{ .label = "MN", .tags = paved }, .{ .label = "NK", .tags = paved },
    }, &.{}, &.{});
    defer town.deinit();
    town.svc.register(.sources_to_targets, routing.api.matrix_action.handle);
    for ([_]struct { stops: [2][]const u8, any: f64, kept: ?f64 }{
        .{ .stops = .{ "I", "L" }, .any = 2000, .kept = 3000 },
        .{ .stops = .{ "E", "H" }, .any = 1500, .kept = 1500 },
        .{ .stops = .{ "G", "A" }, .any = 1500, .kept = 1500 },
        .{ .stops = .{ "E", "A" }, .any = 2500, .kept = 2500 },
        .{ .stops = .{ "A", "L" }, .any = 2500, .kept = 3500 },
        // The middle of the only way is unpaved.
        .{ .stops = .{ "G", "L" }, .any = 3000, .kept = null },
    }) |case| {
        for ([_][]const u8{ "auto", "taxi", "bus", "truck" }) |costing| {
            errdefer std.debug.print("{s} from {s} to {s}\n", .{ costing, case.stops[0], case.stops[1] });
            try testing.expectApproxEqAbs(case.any, try metresOf(&town, a, &case.stops, costing, "") orelse return error.NoPath, 4);
            const kept = try metresOf(&town, a, &case.stops, costing, "\"exclude_unpaved\":true");
            errdefer std.debug.print("{any} metres\n", .{kept});
            try testing.expectEqual(case.kept == null, kept == null);
            if (case.kept) |metres| try testing.expectApproxEqAbs(metres, kept.?, 4);
        }
        // Others do not have the option.
        for ([_][]const u8{ "bicycle", "pedestrian" }) |costing| {
            try testing.expectEqual(try metresOf(&town, a, &case.stops, costing, ""), try metresOf(&town, a, &case.stops, costing, "\"exclude_unpaved\":true"));
        }
    }
}

// The first two are the maps of SmoothnessAccess in
// test/gurka/test_exclude_unpaved_smoothness.cc and of the surfaces in
// test/gurka/test_parse_osm.cc (Valhalla 3.9.3).
test "a trip may start and end on a surface that no route leads over" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    {
        const road: gurka.Tag = .{ .key = "highway", .value = "primary" };
        const impassable: gurka.Tag = .{ .key = "smoothness", .value = "impassable" };
        var town: OsrmTown = undefined;
        try town.start(a, try gurka.mapToCoordinates("A--------B-----1--C-------D", 100), &.{
            .{ .label = "AB", .tags = &.{ road, impassable } },
            .{ .label = "B1C", .tags = &.{ road, .{ .key = "smoothness", .value = "great" } } },
        }, &.{.{ .label = "1", .tags = &.{ .{ .key = "barrier", .value = "gate" }, impassable } }}, &.{});
        defer town.deinit();
        town.svc.register(.sources_to_targets, routing.api.matrix_action.handle);
        for ([_]struct { stops: [2][]const u8, metres: f64 }{
            .{ .stops = .{ "A", "B" }, .metres = 900 },
            .{ .stops = .{ "B", "A" }, .metres = 900 },
            .{ .stops = .{ "A", "1" }, .metres = 1500 },
            .{ .stops = .{ "A", "C" }, .metres = 1800 },
            .{ .stops = .{ "C", "A" }, .metres = 1800 },
        }) |case| {
            errdefer std.debug.print("{s} to {s}\n", .{ case.stops[0], case.stops[1] });
            try testing.expectApproxEqAbs(case.metres, try metresOf(&town, a, &case.stops, "pedestrian", "") orelse return error.NoPath, 3);
        }
    }
    {
        const road: gurka.Tag = .{ .key = "highway", .value = "residential" };
        var town: OsrmTown = undefined;
        try town.start(a, try gurka.mapToCoordinates("A-B-C-D", 100), &.{
            .{ .label = "AB", .tags = &.{road} },
            .{ .label = "BC", .tags = &.{ road, .{ .key = "surface", .value = "rock" } } },
            .{ .label = "CD", .tags = &.{road} },
        }, &.{}, &.{});
        defer town.deinit();
        town.svc.register(.sources_to_targets, routing.api.matrix_action.handle);
        try testing.expectApproxEqAbs(400, try metresOf(&town, a, &.{ "A", "C" }, "motor_scooter", "") orelse return error.NoPath, 3);
        try testing.expectEqual(null, try metresOf(&town, a, &.{ "A", "D" }, "motor_scooter", ""));
        try testing.expectApproxEqAbs(600, try metresOf(&town, a, &.{ "A", "D" }, "auto", "") orelse return error.NoPath, 3);
    }
    // Every way to travel, with a detour round the middle.
    const road: gurka.Tag = .{ .key = "highway", .value = "residential" };
    const bad: gurka.Tags = &.{ road, .{ .key = "smoothness", .value = "impassable" }, .{ .key = "motor_vehicle", .value = "yes" }, .{ .key = "bicycle", .value = "yes" } };
    var town: OsrmTown = undefined;
    try town.start(a, try gurka.mapToCoordinates(
        \\A--1--B--2--C--3--D
        \\      |     |
        \\      E-----F
    , 50), &.{
        .{ .label = "A1B", .tags = bad },      .{ .label = "B2C", .tags = bad },
        .{ .label = "C3D", .tags = &.{road} }, .{ .label = "BE", .tags = &.{road} },
        .{ .label = "EF", .tags = &.{road} },  .{ .label = "FC", .tags = &.{road} },
    }, &.{}, &.{});
    defer town.deinit();
    town.svc.register(.sources_to_targets, routing.api.matrix_action.handle);
    for ([_][]const u8{ "auto", "taxi", "truck", "motor_scooter", "bicycle", "pedestrian" }) |costing| {
        for ([_]struct { stops: [2][]const u8, metres: f64 }{
            .{ .stops = .{ "A", "D" }, .metres = 1100 },
            .{ .stops = .{ "D", "A" }, .metres = 1100 },
            .{ .stops = .{ "2", "D" }, .metres = 450 },
            .{ .stops = .{ "D", "2" }, .metres = 450 },
            // The street in between may not be passed, so it is come to from
            // its other end.
            .{ .stops = .{ "E", "2" }, .metres = 250 },
            .{ .stops = .{ "1", "2" }, .metres = 300 },
        }) |case| {
            errdefer std.debug.print("{s} from {s} to {s}\n", .{ costing, case.stops[0], case.stops[1] });
            const metres = try metresOf(&town, a, &case.stops, costing, "") orelse return error.NoPath;
            errdefer std.debug.print("{d} metres\n", .{metres});
            try testing.expectApproxEqAbs(case.metres, metres, 4);
        }
    }
}

// The cases of test/multimodal_astar.cc (Valhalla 3.9.3) on a map of our own.
test "walk to a station, ride to another one and walk on" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var town: OsrmTown = undefined;
    try stationTown(&town, a);
    defer town.deinit();
    const walk: Part = .{ .mode = "pedestrian" };
    const there: []const Part = &.{ walk, .{ .mode = "bicycle", .change = .rent }, .{ .mode = "pedestrian", .change = .@"return" } };
    const place = struct {
        fn place(of: *const OsrmTown, gpa: std.mem.Allocator, labels: []const []const u8, extra: []const u8) ![]const u8 {
            const points = try gpa.alloc(routing.geo.PointLL, labels.len);
            for (labels, points) |label, *point| point.* = of.fixture.findNode(label).?.location;
            return std.fmt.allocPrint(gpa, "{{\"costing\":\"bikeshare\",\"locations\":{s}{s}}}", .{ try placesJson(gpa, points), extra });
        }
    }.place;
    const settings = struct {
        fn settings(gpa: std.mem.Allocator, cost: f32, penalty: f32) ![]const u8 {
            return std.fmt.allocPrint(gpa, ",\"costing_options\":{{\"pedestrian\":{{\"bss_rent_cost\":{d},\"bss_rent_penalty\":{d}}},\"bicycle\":{{\"bss_return_cost\":{d},\"bss_return_penalty\":{d}}}}}", .{ cost, penalty, cost, penalty });
        }
    }.settings;
    for ([_]struct { stops: []const []const u8, extra: []const u8, parts: []const Part }{
        .{ .stops = &.{ "A", "E" }, .extra = "", .parts = there },
        .{ .stops = &.{ "A", "E" }, .extra = try settings(a, 0, 0), .parts = there },
        .{ .stops = &.{ "A", "E" }, .extra = try settings(a, 1800, 0), .parts = &.{walk} },
        .{ .stops = &.{ "A", "E" }, .extra = try settings(a, 0, 1800), .parts = &.{walk} },
        // The nearest station is behind, and it is not worth it.
        .{ .stops = &.{ "C", "F" }, .extra = "", .parts = &.{walk} },
    }) |case| {
        const root: std.json.Value = .{ .object = try town.endpoint.post(a, "/route", try place(&town, a, case.stops, case.extra), 200) };
        const parts = try partsOf(a, try dig(root, .{ "trip", "legs", 0 }));
        errdefer std.debug.print("{s} to {s}{s}: {any}\n", .{ case.stops[0], case.stops[1], case.extra, parts });
        try testing.expectEqualDeep(case.parts, parts);
    }

    // The time is that of the parts and of what renting and returning takes.
    const free = try town.endpoint.post(a, "/route", try place(&town, a, &.{ "A", "E" }, try settings(a, 0, 0)), 200);
    const paid = try town.endpoint.post(a, "/route", try place(&town, a, &.{ "A", "E" }, ""), 200);
    const summary = .{ "trip", "summary", "time" };
    try testing.expectApproxEqAbs(240, number(try dig(.{ .object = paid }, summary)) - number(try dig(.{ .object = free }, summary)), 0.01);

    // Protobuf tells what is known about the stations.
    {
        const none: io.Deadline = .none;
        const ends = [_]routing.geo.PointLL{ town.fixture.findNode("A").?.location, town.fixture.findNode("E").?.location };
        const res = try town.endpoint.send("/route", protobuf_header, try wireRequest(a, &ends, .{ .costing_type = .bikeshare, .format = .pbf, .pbf_field_selector = .{ .trip = true, .directions = true } }, "locations"), 200);
        const api = try routing.api.proto.Api.decode(res.body.items, none);
        const wanted = [_]struct { kind: []const u8, name: []const u8, ref: []const u8, capacity: u32 }{
            .{ .kind = "kRentBikeAtBikeShare", .name = "Central", .ref = "7", .capacity = 12 },
            .{ .kind = "kReturnBikeAtBikeShare", .name = "", .ref = "8", .capacity = 0 },
        };
        var routes = try (try api.get("directions", none)).?.get("routes", none);
        var directed = try (try routes.next(none)).?.get("legs", none);
        var maneuvers = try (try directed.next(none)).?.get("maneuver", none);
        var count: usize = 0;
        while (try maneuvers.next(none)) |m| {
            const kind = @tagName(try m.get("bss_maneuver_type", none));
            if (std.mem.eql(u8, kind, "kNoneAction")) continue;
            const info = (try m.get("bss_info", none)).?;
            try testing.expect(count < wanted.len);
            try testing.expectEqualStrings(wanted[count].kind, kind);
            try testing.expectEqualStrings(wanted[count].name, try info.get("name", none));
            try testing.expectEqualStrings(wanted[count].ref, try info.get("ref", none));
            try testing.expectEqual(wanted[count].capacity, try info.get("capacity", none));
            try testing.expectEqual(120, try info.get("rent_cost", none));
            try testing.expectEqual(120, try info.get("return_cost", none));
            count += 1;
        }
        try testing.expectEqual(wanted.len, count);
        var trips = try (try api.get("trip", none)).?.get("routes", none);
        var legs = try (try trips.next(none)).?.get("legs", none);
        var nodes = try (try legs.next(none)).?.get("node", none);
        count = 0;
        while (try nodes.next(none)) |node| {
            const station = try node.get("bss_info", none) orelse continue;
            try testing.expectEqualStrings(wanted[count].ref, try station.get("ref", none));
            count += 1;
        }
        try testing.expectEqual(wanted.len, count);
    }

    // Each leg starts on foot.
    const stops = try town.endpoint.post(a, "/route", try place(&town, a, &.{ "A", "E", "A" }, ""), 200);
    const all_legs = (try dig(.{ .object = stops }, .{ "trip", "legs" })).array.items;
    try testing.expectEqual(2, all_legs.len);
    var seconds: f64 = 0;
    for (all_legs) |leg| {
        try testing.expectEqualDeep(there, try partsOf(a, leg));
        seconds += number(try dig(leg, .{ "summary", "time" }));
    }
    try testing.expectApproxEqAbs(seconds, number(try dig(.{ .object = stops }, summary)), 0.01);

    // A matrix has the trips of the routes, and the best order of places
    // counts the rides.
    const labels = [_][]const u8{ "A", "E", "F" };
    var points: [labels.len]routing.geo.PointLL = undefined;
    for (labels, &points) |label, *point| point.* = town.fixture.findNode(label).?.location;
    const all = try placesJson(a, &points);
    for ([_][]const u8{ "false", "true" }) |verbose| {
        const table = try town.endpoint.post(a, "/sources_to_targets", try std.fmt.allocPrint(a, "{{\"costing\":\"bikeshare\",\"verbose\":{s},\"sources\":{s},\"targets\":{s}}}", .{ verbose, all, all }), 200);
        try testing.expectEqualStrings("timedistancebssmatrix", table.get("algorithm").?.string);
        for (labels, 0..) |from, i| for (labels, 0..) |to, j| {
            if (i == j) continue;
            const root = try town.endpoint.post(a, "/route", try place(&town, a, &.{ from, to }, ""), 200);
            const seconds_there = number(try dig(.{ .object = root }, summary));
            const cell = if (verbose[0] == 't')
                try dig(.{ .object = table }, .{ "sources_to_targets", i, j, "time" })
            else
                try dig(.{ .object = table }, .{ "sources_to_targets", "durations", i, j });
            errdefer std.debug.print("{s} to {s}: {d} on the route\n", .{ from, to, seconds_there });
            try testing.expectApproxEqAbs(seconds_there, number(cell), 1.01);
        };
    }
    const tour = try town.endpoint.post(a, "/optimized_route", try place(&town, a, &.{ "A", "F", "E", "A" }, ""), 200);
    try testing.expectEqual(3, (try dig(.{ .object = tour }, .{ "trip", "legs" })).array.items.len);
    const cells_seen = try town.endpoint.post(a, "/expansion", try std.fmt.allocPrint(a, "{{\"costing\":\"bikeshare\",\"action\":\"sources_to_targets\",\"sources\":{s},\"targets\":{s}}}", .{ all, all }), 200);
    try testing.expect(cells_seen.get("features").?.array.items.len != 0);

    // Nobody is matched to the way to a station who does not rent there.
    const near = town.fixture.findNode("S").?.location;
    for ([_][]const u8{ "pedestrian", "bicycle", "auto" }) |mode| {
        const root = try town.endpoint.post(a, "/route", try std.fmt.allocPrint(a, "{{\"costing\":\"{s}\",\"locations\":{s}}}", .{ mode, try placesJson(a, &.{ near, town.fixture.findNode("E").?.location }) }), 200);
        for ((try dig(.{ .object = root }, .{ "trip", "legs", 0, "maneuvers" })).array.items) |m|
            try testing.expect(m.object.get("travel_mode").?.string.len != 0 and std.mem.indexOf(u8, m.object.get("instruction").?.string, "BSS") == null);
    }

    // The search shows what it looked at on foot and by bicycle.
    const seen = try town.endpoint.post(a, "/expansion", try place(&town, a, &.{ "A", "E" }, ",\"action\":\"route\",\"expansion_properties\":[\"travel_mode\"]"), 200);
    var modes = [2]usize{ 0, 0 };
    for (seen.get("features").?.array.items) |feature| {
        const mode = (try dig(feature, .{ "properties", "travel_mode" })).string;
        modes[if (std.mem.eql(u8, mode, "bicycle")) 1 else 0] += 1;
    }
    try testing.expect(modes[0] != 0 and modes[1] != 0);
}

test "a place on the street of a station is on the street and on the way to the station" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const road: gurka.Tags = &.{.{ .key = "highway", .value = "residential" }};
    var town: OsrmTown = undefined;
    try town.startWith(a, try gurka.mapToCoordinates(
        \\          S                    T
        \\A--------------------B-------------------C
        \\|                                        |
        \\D----------------------------------------E
    , 50), &.{
        .{ .label = "AB", .tags = road }, .{ .label = "BC", .tags = road },
        .{ .label = "AD", .tags = road }, .{ .label = "DE", .tags = road },
        .{ .label = "CE", .tags = road },
    }, &.{ .{ .label = "S", .tags = station_tags }, .{ .label = "T", .tags = station_tags } }, &.{}, .{ .scratch_dir = "", .workers = 1, .use_admin_db = false, .content = .{ .import_bike_share_stations = true } });
    defer town.deinit();
    town.svc.register(.sources_to_targets, routing.api.matrix_action.handle);
    const west = town.fixture.findNode("A").?.location;
    const middle = town.fixture.findNode("B").?.location;
    const east = town.fixture.findNode("C").?.location;
    const far = town.fixture.findNode("E").?.location;
    const cost = .{ "trip", "summary", "cost" };
    const dear = "\"costing_options\":{\"pedestrian\":{\"mode_factor\":1,\"bss_rent_penalty\":3600}}";
    const free = "\"costing_options\":{\"pedestrian\":{\"mode_factor\":1,\"bss_rent_cost\":0,\"bss_rent_penalty\":0},\"bicycle\":{\"bss_return_cost\":0,\"bss_return_penalty\":0}}";
    // On both sides of the first station, which is half way.
    for ([_]f64{ 0.1, 0.3, 0.45, 0.55, 0.7, 0.9 }) |share| {
        const there: routing.geo.PointLL = .init(west.lng + share * (middle.lng - west.lng), west.lat);
        errdefer std.debug.print("{d} of the street\n", .{share});
        for ([_]routing.geo.PointLL{ west, middle, far }) |end| for ([_][2]routing.geo.PointLL{ .{ there, end }, .{ end, there } }) |trip| {
            var found: [2]f64 = undefined;
            for ([_][]const u8{ "pedestrian", "bikeshare" }, &found) |mode, *out| {
                const root = try town.endpoint.post(a, "/route", try std.fmt.allocPrint(a, "{{\"costing\":\"{s}\",{s},\"locations\":{s}}}", .{ mode, dear, try placesJson(a, &trip) }), 200);
                out.* = number(try dig(.{ .object = root }, cost));
            }
            // Each part of a street has a length in whole metres.
            try testing.expectApproxEqAbs(found[0], found[1], 2);
        };
        // The walk to the station does not go by a junction. It costs twice as
        // much as one along the street, so further on it is not worth it.
        if (share > 0.6) continue;
        const ride = try town.endpoint.post(a, "/route", try std.fmt.allocPrint(a, "{{\"costing\":\"bikeshare\",{s},\"locations\":{s}}}", .{ free, try placesJson(a, &.{ there, east }) }), 200);
        var walked: f64 = 0;
        for ((try dig(.{ .object = ride }, .{ "trip", "legs", 0, "maneuvers" })).array.items) |m| {
            if (!std.mem.eql(u8, m.object.get("travel_mode").?.string, "pedestrian")) break;
            walked += 1000 * number(m.object.get("length").?);
        } else return error.TestNoRide;
        try testing.expect(walked < @abs(share - 0.476) * west.distance(middle) + 80);
    }

    // At a station the bicycle is right there, and so is the place to leave it.
    const ends = [_]routing.geo.PointLL{ town.fixture.findNode("S").?.location, town.fixture.findNode("T").?.location };
    for ([_][2]routing.geo.PointLL{ ends, .{ ends[1], ends[0] } }) |trip| {
        const ride = try town.endpoint.post(a, "/route", try std.fmt.allocPrint(a, "{{\"costing\":\"bikeshare\",{s},\"locations\":{s}}}", .{ free, try placesJson(a, &trip) }), 200);
        var metres = [2]f64{ 0, 0 };
        for ((try dig(.{ .object = ride }, .{ "trip", "legs", 0, "maneuvers" })).array.items) |m|
            metres[@intFromBool(std.mem.eql(u8, m.object.get("travel_mode").?.string, "bicycle"))] += 1000 * number(m.object.get("length").?);
        try testing.expectApproxEqAbs(0, metres[0], 1);
        try testing.expect(metres[1] > 900);
        const table = try town.endpoint.post(a, "/sources_to_targets", try std.fmt.allocPrint(a, "{{\"costing\":\"bikeshare\",{s},\"sources\":{s},\"targets\":{s}}}", .{ free, try placesJson(a, trip[0..1]), try placesJson(a, trip[1..]) }), 200);
        try testing.expectApproxEqAbs(metres[1], 1000 * number(try dig(.{ .object = table }, .{ "sources_to_targets", 0, 0, "distance" })), 3);
    }
}

/// Add stations beside the streets of a town.
fn withStations(a: std.mem.Allocator, rng: std.Random, town: gurka.Dataset, count: usize) !gurka.Dataset {
    var out = town;
    const nodes = try a.alloc(gurka.OsmNode, town.nodes.len + count);
    @memcpy(nodes[0..town.nodes.len], town.nodes);
    for (nodes[town.nodes.len..], 0..) |*node, i| {
        const near = town.nodes[rng.uintLessThan(usize, town.nodes.len)].location;
        node.* = .{
            .id = @intCast(1_000_000 + i),
            .label = "",
            .location = .{ .lat = near.lat + (rng.float(f64) - 0.5) * 0.001, .lng = near.lng + (rng.float(f64) - 0.5) * 0.001 },
            .tags = &.{.{ .key = "amenity", .value = "bicycle_rental" }},
        };
    }
    out.nodes = nodes;
    return out;
}

/// Close about one in so many streets to bicycles.
fn withFootways(a: std.mem.Allocator, rng: std.Random, town: gurka.Dataset, one_in: u8) !gurka.Dataset {
    const ways = try a.dupe(@TypeOf(town.ways[0]), town.ways);
    for (ways) |*way| if (rng.uintLessThan(u8, one_in) == 0) {
        way.tags = try std.mem.concat(a, gurka.Tag, &.{ way.tags, &.{.{ .key = "bicycle", .value = "no" }} });
    };
    var out = town;
    out.ways = ways;
    return out;
}

test "a bicycle that nobody has to take makes no trip dearer" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var random = std.Random.DefaultPrng.init(421);
    const rng = random.random();
    var cheaper: usize = 0;
    var same: usize = 0;
    for (0..4) |round| {
        const dataset = try withStations(a, rng, try withFootways(a, rng, try townDataset(a, rng, 12, 12), 3), 40);
        var built = try Built.assembleWithOptions(dataset, .{ .scratch_dir = "", .workers = 2, .content = .{ .import_bike_share_stations = true } });
        defer built.deinit();
        const view = &built.bundle.view;
        var svc: routing.api.service.Service = .{ .graph = view };
        svc.register(.route, routing.api.street_route.handle);
        var endpoint: Endpoint = .init(&svc);
        defer endpoint.deinit();
        for (0..60) |i| {
            // Along a street, and every other time close to a station.
            var ends: [2]routing.geo.PointLL = undefined;
            for (&ends) |*end| {
                const near = if (i % 2 == 0) dataset.nodes[dataset.nodes.len - 1 - rng.uintLessThan(usize, 40)].location else dataset.nodes[rng.uintLessThan(usize, dataset.nodes.len - 40)].location;
                end.* = .init(near.lng + (rng.float(f64) - 0.5) * 0.0004, near.lat + (rng.float(f64) - 0.5) * 0.0004);
            }
            const places = try placesJson(a, &ends);
            var found: [2]?f64 = undefined;
            for ([_][]const u8{ "pedestrian", "bikeshare" }, &found) |mode, *out| {
                const body = try std.fmt.allocPrint(a, "{{\"costing\":\"{s}\",\"costing_options\":{{\"pedestrian\":{{\"mode_factor\":1,\"bss_rent_cost\":{d},\"bss_rent_penalty\":0}}}},\"locations\":{s}}}", .{ mode, 60 * (round % 2), places });
                const res = try endpoint.ask("/route", &.{}, body);
                const root = try std.json.parseFromSliceLeaky(std.json.Value, a, res.body.items, .{});
                out.* = if (res.status == 200) number(try dig(root, .{ "trip", "summary", "cost" })) else null;
            }
            const on_foot = found[0] orelse continue;
            errdefer std.debug.print("round {d}, trip {d}: {d} on foot and {any} with the stations, {s}\n", .{ round, i, on_foot, found[1], places });
            const shared = found[1] orelse return error.TestNoTrip;
            try testing.expect(shared <= on_foot + 0.5);
            if (shared < on_foot - 2) cheaper += 1 else same += 1;
        }
    }
    errdefer std.debug.print("{d} trips are cheaper and {d} are not\n", .{ cheaper, same });
    try testing.expect(cheaper > 20 and same > 20);
}

/// What the ways between all stations cost in one way to travel. An arrival
/// is a street into a station, and an exit a street out of one.
fn StationWays(comptime Part_: type) type {
    return struct {
        const Self = @This();
        const endpoints = routing.search.endpoints;
        arena: *routing.infra.arena.Arena,
        part: Part_,

        fn cost(self: Self, from: endpoints.Ranked, to: endpoints.Ranked) !f32 {
            self.arena.reset();
            const path = endpoints.routeRanked(self.part.engine, self.arena, self.part.kernel, from, to, self.part.options, self.part.aim.unaimed(), .{}) catch |err|
                return if (err == error.NoPath) std.math.inf(f32) else err;
            return path.cost;
        }
    };
}

fn placeOn(edge: format.EdgeId, fraction: f32, score: f32) routing.search.endpoints.Candidate {
    return .{ .edge = edge, .fraction = fraction, .score = score, .begin_node = fraction == 0, .end_node = fraction == 1 };
}

test "no other stations make the trip cheaper" {
    const costing = routing.costing;
    const kernels = routing.match.kernel;
    const share = routing.search.share;
    const park = routing.search.park;
    const endpoints = routing.search.endpoints;
    const Foot = kernels.Active(costing.pedestrian);
    const Bicycle = kernels.Active(costing.bicycle);
    const inf = std.math.inf(f32);
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var random = std.Random.DefaultPrng.init(192);
    const rng = random.random();
    var warnings: std.ArrayList(costing.base.Warning) = .empty;
    var ridden: [3]usize = @splat(0);
    var none: usize = 0;
    var rows: usize = 0;
    for (0..4) |round| {
        // With free bicycles and half of the streets closed to them, it is
        // worth it to change more than once.
        const options = if (round % 2 == 0) "{\"bss_rent_cost\":0,\"bss_return_cost\":0}" else "{\"bss_rent_cost\":60,\"bss_return_cost\":30}";
        const asked = try std.json.parseFromSliceLeaky(std.json.Value, a, options, .{});
        const foot_profile = try costing.pedestrian.Model.canonicalize(try costing.pedestrian.parse(a, asked, &warnings, .none));
        const bicycle_profile = try costing.bicycle.Model.canonicalize(try costing.bicycle.parse(a, asked, &warnings, .none));
        var built = try Built.assembleWithOptions(try withStations(a, rng, try withFootways(a, rng, try townDataset(a, rng, 12, 12), if (round % 2 == 0) 2 else 4), if (round % 2 == 0) 30 else 14), .{ .scratch_dir = "", .workers = 2, .content = .{ .import_bike_share_stations = true } });
        defer built.deinit();
        const view = &built.bundle.view;
        const classes = view.classes.?;
        const foot_tables = try costing.compiled.compileInto(costing.pedestrian.Model, foot_profile, classes, try a.alloc(f32, classes.len), .none);
        const bicycle_tables = try costing.compiled.compileInto(costing.bicycle.Model, bicycle_profile, classes, try a.alloc(f32, classes.len), .none);
        const foot: Foot = .{ .profile = &foot_profile, .tables = &foot_tables, .mode_factor = if (round % 2 == 0) 4 else 1.5 };
        const bicycle: Bicycle = .{ .profile = &bicycle_profile, .tables = &bicycle_tables };
        var arena: routing.infra.arena.Arena = .init(testing.allocator, .{});
        defer arena.deinit();
        var guides: routing.infra.arena.Arena = .init(testing.allocator, .{});
        defer guides.deinit();
        var more: routing.infra.arena.Arena = .init(testing.allocator, .{});
        defer more.deinit();
        var walks = try search.Search(Foot, routing.search.queue.Heap).init(testing.allocator, view);
        defer walks.deinit();
        var rides = try search.Search(Bicycle, routing.search.queue.Heap).init(testing.allocator, view);
        defer rides.deinit();
        var to_door: routing.accel.guide.Guide(Foot) = .init(&guides, null, .{ .view = view, .kernel = foot });
        defer to_door.deinit();
        var to_station: routing.accel.guide.Guide(Bicycle) = .init(&more, null, .{ .view = view, .kernel = bicycle });
        defer to_station.deinit();
        const walk = park.part(&walks, foot, &to_door, .{ .costing = .pedestrian });
        const ride = park.part(&rides, bicycle, &to_station, .{ .costing = .bicycle });
        const on_foot: StationWays(@TypeOf(walk)) = .{ .arena = &arena, .part = walk };
        const riding: StationWays(@TypeOf(ride)) = .{ .arena = &arena, .part = ride };

        // The streets into the stations, and the price to go on from each in
        // the other way to travel.
        const Street = struct { edge: format.EdgeId, turns: [2][]const endpoints.Candidate };
        var streets: std.ArrayList(Street) = .empty;
        for (view.edges, 0..) |*edge, i| {
            const node: format.NodeId = @fromBackingInt(edge.head);
            if ((try view.node(node)).attr.type != @backingInt(graph.constants.NodeType.bike_share)) continue;
            const id: format.EdgeId = @fromBackingInt(@as(u32, @intCast(i)));
            var turns: [2][]const endpoints.Candidate = undefined;
            const range = try view.outEdgeRange(node);
            const row = try view.turnRow(node, edge.cls.opp_local);
            inline for (.{ foot, bicycle }, 0..) |kernel, mode| {
                var exits: std.ArrayList(endpoints.Candidate) = .empty;
                for (range.first..range.end) |k| {
                    const out: format.EdgeId = @fromBackingInt(@as(u32, @intCast(k)));
                    const outgoing = try view.edge(out);
                    if ((try search.priceEdge(view, kernel, out, outgoing, .forward, .{}, true)).cost.cost == inf) continue;
                    const turn = try search.priceTurn(view, kernel, .{ .node = node, .incoming = id, .incoming_edge = edge, .outgoing = out, .outgoing_edge = outgoing, .row = row[outgoing.cls.local] }, .{}, .forward, .{});
                    try exits.append(a, placeOn(out, 0, turn.cost));
                }
                turns[mode] = exits.items;
            }
            try streets.append(a, .{ .edge = id, .turns = turns });
        }
        const count = streets.items.len;
        // From a street into a station, on in the other way, to another one.
        const between = [2][]f32{ try a.alloc(f32, count * count), try a.alloc(f32, count * count) };
        for (streets.items, 0..) |from, i| for (streets.items, 0..) |to, j| {
            const end: endpoints.Ranked = .{ .all = &.{placeOn(to.edge, 1, 0)}, .preferred_count = 1, .ignored_filter = false };
            between[0][i * count + j] = if (from.turns[0].len == 0) inf else try on_foot.cost(.{ .all = from.turns[0], .preferred_count = from.turns[0].len, .ignored_filter = false }, end);
            between[1][i * count + j] = if (from.turns[1].len == 0) inf else try riding.cost(.{ .all = from.turns[1], .preferred_count = from.turns[1].len, .ignored_filter = false }, end);
        };

        for (0..25) |_| {
            var ends: [2]endpoints.Ranked = undefined;
            for (&ends) |*end| while (true) {
                const id: format.EdgeId = @fromBackingInt(rng.uintLessThan(u32, @intCast(view.edges.len)));
                if ((try search.priceEdge(view, foot, id, try view.edge(id), .forward, .{}, true)).cost.cost == inf) continue;
                end.* = .{ .all = try a.dupe(endpoints.Candidate, &.{placeOn(id, 0.1 + 0.8 * rng.float(f32), rng.float(f32) * 20)}), .preferred_count = 1, .ignored_filter = false };
                break;
            };
            // What it costs at least to come to each station on foot (0) and
            // by bicycle (1), improved until nothing changes.
            const known = [2][]f32{ try a.alloc(f32, count), try a.alloc(f32, count) };
            @memset(known[1], inf);
            for (streets.items, known[0]) |street, *cost| cost.* = try on_foot.cost(ends[0], .{ .all = &.{placeOn(street.edge, 1, 0)}, .preferred_count = 1, .ignored_filter = false });
            var better = true;
            while (better) {
                better = false;
                for (0..2) |mode| for (0..count) |i| for (0..count) |j| {
                    const cost = known[1 - mode][i] + between[mode][i * count + j];
                    if (cost < known[mode][j]) {
                        known[mode][j] = cost;
                        better = true;
                    }
                };
            }
            var least = try on_foot.cost(ends[0], ends[1]);
            for (streets.items, known[1]) |street, cost| {
                if (cost == inf or street.turns[0].len == 0) continue;
                least = @min(least, cost + try on_foot.cost(.{ .all = street.turns[0], .preferred_count = street.turns[0].len, .ignored_filter = false }, ends[1]));
            }

            arena.reset();
            const found = share.find(&arena, walk, ride, .{ .from = ends[0], .to = ends[1] }, .{}) catch |err| {
                try testing.expectEqual(error.NoPath, err);
                try testing.expectEqual(inf, least);
                none += 1;
                continue;
            };
            errdefer std.debug.print("round {d}: {d} stretches cost {d}, and all stations tried {d}\n", .{ round, found.stretches.len, found.cost, least });
            try testing.expectApproxEqRel(least, found.cost, 1e-4);
            const steps = try share.price(arena.allocator(), view, foot, bicycle, found, .{});
            try testing.expectApproxEqRel(found.cost, steps[steps.len - 1].elapsed.cost + ends[0].all[0].score + ends[1].all[0].score, 1e-4);
            try testing.expect(!found.stretches[0].ride and !found.stretches[found.stretches.len - 1].ride);
            for (found.stretches[0 .. found.stretches.len - 1], found.stretches[1..]) |before, after| {
                try testing.expect(before.ride != after.ride);
                const node: format.NodeId = @fromBackingInt((try view.edge(before.segments[before.segments.len - 1].edge)).head);
                try testing.expectEqual(@backingInt(graph.constants.NodeType.bike_share), (try view.node(node)).attr.type);
            }
            ridden[@min(found.stretches.len / 2, 2)] += 1;
        }

        // A row of a matrix has the same trips.
        var places: [9]endpoints.Ranked = undefined;
        for (&places) |*place| while (true) {
            const id: format.EdgeId = @fromBackingInt(rng.uintLessThan(u32, @intCast(view.edges.len)));
            if ((try search.priceEdge(view, foot, id, try view.edge(id), .forward, .{}, true)).cost.cost == inf) continue;
            place.* = .{ .all = try a.dupe(endpoints.Candidate, &.{placeOn(id, 0.1 + 0.8 * rng.float(f32), rng.float(f32) * 20)}), .preferred_count = 1, .ignored_filter = false };
            break;
        };
        // A short line makes it look again for stations farther away.
        for ([_]f32{ 0, 3000 }) |metres| {
            var row: [8]?endpoints.Ranked = undefined;
            for (&row, places[1..]) |*to, place| to.* = place;
            row[3] = null;
            var cells: [8]routing.search.matrix.Cell = undefined;
            arena.reset();
            try share.fill(&arena, walk, ride, .{ .from = places[0], .to = &row, .metres = metres }, &cells, .{});
            for (cells, places[1..], 0..) |cell, to, i| {
                arena.reset();
                const found: ?share.Found = share.find(&arena, walk, ride, .{ .from = places[0], .to = to }, .{}) catch |err| if (err == error.NoPath) null else return err;
                try testing.expectEqual(found != null and i != 3, cell.found);
                if (!cell.found) continue;
                const steps = try share.price(arena.allocator(), view, foot, bicycle, found.?, .{});
                const last = steps[steps.len - 1].elapsed;
                try testing.expectApproxEqRel(last.cost, cell.cost, 1e-4);
                try testing.expectApproxEqRel(last.secs, cell.secs, 1e-4);
                var length: f64 = 0;
                for (steps) |step| length += step.length_m;
                try testing.expectApproxEqAbs(length, @as(f64, @floatFromInt(cell.metres)), 0.01 * length + 3);
                rows += 1;
            }
        }
    }
    errdefer std.debug.print("{any} trips without, with one and with more rides, {d} without a way\n", .{ ridden, none });
    try testing.expect(ridden[0] > 5 and ridden[1] > 20 and ridden[2] > 0);
    try testing.expect(rows > 30);
}

const square_tags: gurka.Tags = &.{ .{ .key = "highway", .value = "pedestrian" }, .{ .key = "area", .value = "yes" }, .{ .key = "name", .value = "square" } };
const square_relation: gurka.Tags = &.{ .{ .key = "type", .value = "multipolygon" }, .{ .key = "highway", .value = "pedestrian" }, .{ .key = "area", .value = "yes" }, .{ .key = "name", .value = "plaza" } };
const across_areas: build.edges.Content = .{ .pedestrian_areas = true };

fn namedFootway(comptime name: []const u8) gurka.Tags {
    return &.{ .{ .key = "highway", .value = "footway" }, .{ .key = "name", .value = name } };
}

// Ported from test/gurka/test_area_routing.cc (Valhalla 3.9.3). Our ways
// across an area are straight and not along its middle line, and a small
// area has them too instead of a walkable edge.
test "walks cross squares that are mapped as areas" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const around =
        \\F--------G
        \\|        |
        \\A----B   |
        \\|    |   |
        \\D----C   |
        \\     |   |
        \\     E---H
    ;
    const streets = comptime [_]gurka.Way{
        .{ .label = "FG", .tags = namedFootway("top") },
        .{ .label = "GH", .tags = namedFootway("right") },
        .{ .label = "EH", .tags = namedFootway("bottom") },
        .{ .label = "FA", .tags = namedFootway("entry") },
        .{ .label = "CE", .tags = namedFootway("exit") },
    };
    const fountain =
        \\F------------G
        \\|            |
        \\A------------B
        \\|            |
        \\|   I----J   |
        \\|   |    |   |
        \\|   L----K   |
        \\|            |
        \\D------------C
        \\|            |
        \\E------------H
    ;
    const beside = comptime [_]gurka.Way{
        .{ .label = "ABCDA" },
        .{ .label = "IJKLI" },
        .{ .label = "FG", .tags = namedFootway("top") },
        .{ .label = "EH", .tags = namedFootway("bottom") },
        .{ .label = "FA", .tags = namedFootway("entry") },
        .{ .label = "DE", .tags = namedFootway("exit") },
    };
    const with_hole: gurka.Relation = .{ .members = &.{
        .{ .kind = .way, .ref = "ABCDA", .role = "outer" },
        .{ .kind = .way, .ref = "IJKLI", .role = "inner" },
    }, .tags = square_relation };
    const Case = struct {
        map: []const u8,
        grid: f64,
        ways: []const gurka.Way,
        relations: []const gurka.Relation = &.{},
        trip: [2][]const u8 = .{ "F", "E" },
        metres: f64,
        names: []const []const u8,
        areas: u64 = 1,
        lines: u64 = 1,
    };
    const cases = comptime [_]Case{
        // square_skipped_routes_around_and_statsd
        .{ .map = around, .grid = 100, .ways = &([1]gurka.Way{.{ .label = "ABCDA", .tags = square_tags }} ++ streets), .metres = 200 + 538.5 + 200, .names = &.{ "entry", "square", "exit" } },
        // tiny_area_keeps_perimeter
        .{
            .map =
            \\F---G
            \\A-B |
            \\| | |
            \\D-C |
            \\E---H
            ,
            .grid = 2,
            .ways = &([1]gurka.Way{.{ .label = "ABCDA", .tags = square_tags }} ++ streets),
            .trip = .{ "A", "C" },
            .metres = 5.7,
            .names = &.{"square"},
        },
        // mapped_paths_inside_skip_generation
        .{
            .map =
            \\F--------G
            \\|        |
            \\A----B   |
            \\| \  |   |
            \\|  M |   |
            \\|   \|   |
            \\D----C   |
            \\     |   |
            \\     E---H
            ,
            .grid = 100,
            .ways = &([2]gurka.Way{ .{ .label = "ABCDA", .tags = square_tags }, .{ .label = "AMC", .tags = namedFootway("shortcut") } } ++ streets),
            .metres = 200 + 360.6 + 282.8 + 200,
            .names = &.{ "entry", "shortcut", "exit" },
            .areas = 0,
            .lines = 0,
        },
        // relation_routes_through
        .{
            .map =
            \\W---------X------Y---------Z
            \\|         |      |         |
            \\A---------B      M---------N
            \\|         |      |         |
            \\|  E---F  |      |  Q---R  |
            \\|  |   |  |      |  |   |  |
            \\|  G---H  |      |  S---T  |
            \\|         |      |         |
            \\D---------C      P---------O
            ,
            .grid = 10,
            .ways = &.{
                .{ .label = "ABCDA" },                          .{ .label = "EFHGE" },                          .{ .label = "MNO" },
                .{ .label = "OPM" },                            .{ .label = "QRTSQ" },                          .{ .label = "WX", .tags = namedFootway("wx") },
                .{ .label = "XY", .tags = namedFootway("xy") }, .{ .label = "YZ", .tags = namedFootway("yz") }, .{ .label = "WA", .tags = namedFootway("wa") },
                .{ .label = "XB", .tags = namedFootway("xb") }, .{ .label = "YM", .tags = namedFootway("ym") }, .{ .label = "ZN", .tags = namedFootway("zn") },
            },
            .relations = &.{.{ .members = &.{
                .{ .kind = .way, .ref = "ABCDA", .role = "outer" },
                .{ .kind = .way, .ref = "EFHGE", .role = "inner" },
                .{ .kind = .way, .ref = "MNO", .role = "outer" },
                .{ .kind = .way, .ref = "OPM", .role = "outer" },
                .{ .kind = .way, .ref = "QRTSQ", .role = "inner" },
            }, .tags = square_relation }},
            .trip = .{ "A", "B" },
            .metres = 100,
            .names = &.{"plaza"},
            .lines = 2,
        },
        // hole_is_avoided
        .{ .map = fountain, .grid = 20, .ways = &beside, .relations = &.{with_hole}, .metres = 200, .names = &.{ "entry", "plaza", "exit" } },
        // way_shared_by_relations. Both areas have the nodes of the inner
        // ring, so they meet there.
        .{
            .map = fountain,
            .grid = 20,
            .ways = &(beside ++ [1]gurka.Way{.{ .label = "IJ", .tags = namedFootway("inner_entry") }}),
            .relations = &.{ with_hole, .{ .members = &.{.{ .kind = .way, .ref = "IJKLI", .role = "outer" }}, .tags = square_relation } },
            .metres = 200,
            .names = &.{ "entry", "plaza", "exit" },
            .areas = 2,
            .lines = 0,
        },
        // Two squares side by side without a street between them.
        .{
            .map =
            \\F--A----B----C
            \\   |    |    |
            \\   |    |    |
            \\   D----I----J---E
            ,
            .grid = 50,
            .ways = &.{ .{ .label = "ABIDA", .tags = square_tags }, .{ .label = "BCJIB", .tags = square_tags }, .{ .label = "FA", .tags = namedFootway("entry") }, .{ .label = "JE", .tags = namedFootway("exit") } },
            .metres = 150 + 250 + 291.5 + 200,
            .names = &.{ "entry", "square", "exit" },
            .areas = 2,
            .lines = 0,
        },
    };
    for (cases, 0..) |case, number_of_case| {
        errdefer std.debug.print("case {d}\n", .{number_of_case});
        var town: OsrmTown = undefined;
        try town.startWith(a, try gurka.mapToCoordinates(case.map, case.grid), case.ways, &.{}, case.relations, .{ .scratch_dir = "", .workers = 1, .content = across_areas, .node_ids = .all });
        defer town.deinit();
        town.svc.register(.trace_attributes, routing.api.trace_attributes_action.handle);
        const view = &town.built.bundle.view;
        try view.verify(.none, null);
        try testing.expectEqual(case.areas, town.built.stats.source.pedestrian_areas);
        if (case.lines != 0 or case.areas == 0) try testing.expectEqual(case.lines, town.built.stats.source.pedestrian_area_ways);

        const route = (try dig(try town.route(a, &case.trip, "pedestrian", ""), .{ "routes", 0 })).object;
        try testing.expectApproxEqAbs(case.metres, number(route.get("distance").?), 3);
        // The streets walked. Going straight on needs no step of its own, so
        // the steps do not name them all.
        var names: std.ArrayList([]const u8) = .empty;
        const walked = try town.endpoint.post(a, "/trace_attributes", try std.fmt.allocPrint(a, "{{\"costing\":\"pedestrian\",\"shape_match\":\"edge_walk\",\"encoded_polyline\":{f}}}", .{std.json.fmt(route.get("geometry").?, .{})}), 200);
        for (walked.get("edges").?.array.items) |edge| {
            const name = (try dig(edge, .{ "names", 0 })).string;
            if (names.items.len == 0 or !std.mem.eql(u8, names.items[names.items.len - 1], name)) try names.append(a, name);
        }
        try testing.expectEqual(case.names.len, names.items.len);
        for (case.names, names.items) |expected, name| try testing.expectEqualStrings(expected, name);

        // synthetic_node_ids_are_not_stored
        for (view.edges, 0..) |_, i| {
            const id: format.EdgeId = @fromBackingInt(@as(u32, @intCast(i)));
            if ((try view.class((try view.edge(id)).cls.class_id)).flags.node_connector) continue;
            const record = try view.coldRecord(id);
            const way = for (town.fixture.osm.ways) |way| {
                if (way.id == @as(i64, @bitCast(record.wayId()))) break way;
            } else return error.TestUnexpectedResult;
            const area = for (way.tags) |tag| {
                if (std.mem.eql(u8, tag.key, "highway") and !std.mem.eql(u8, tag.value, "pedestrian")) break false;
            } else true;
            var stored = record.osmNodes();
            try testing.expectEqual(area, try stored.next() == null);
        }
        // Without the option there is no way across, and a walk goes round
        // or has no route.
        var plain = try Built.assembleWithOptions(town.fixture.osm, .{ .scratch_dir = "", .workers = 1 });
        defer plain.deinit();
        try testing.expectEqual(0, plain.stats.source.pedestrian_area_ways);
        try testing.expect(plain.stats.source.edges < town.built.stats.source.edges or case.lines == 0);
    }
}

test "the ways across areas are the same with more workers and after a pause" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const parent = try io.Directory.open(".");
    defer parent.close();
    const scratch = try parent.temporaryChild();
    defer parent.deleteDir(&scratch.name) catch {};
    defer scratch.dir.close();
    defer {
        for ([_][:0]const u8{ "one", "many", "resumed" }) |name| deleteNamedBundle(scratch.dir, name);
        for ([_][:0]const u8{ "work-one", "work-many", "work-resumed" }) |name| deleteStagedWork(scratch.dir, name);
        scratch.dir.deleteFile("town.osm.pbf") catch {};
    }
    var random = std.Random.DefaultPrng.init(385);
    const rng = random.random();
    const dataset = try withSquares(a, rng, try townDataset(a, rng, 14, 14), 14, 14);
    const input = try std.fs.path.join(a, &.{ &scratch.name, "town.osm.pbf" });
    try dataset.writePbf(a, input);
    const child = struct {
        fn path(alloc: std.mem.Allocator, dir: []const u8, name: []const u8) ![]const u8 {
            return std.fs.path.join(alloc, &.{ dir, name });
        }
    }.path;
    const with: build.edges.Content.Choice = .{ .pedestrian_areas = true };
    var diagnostic: build.driver.Diagnostic = .{};
    for ([_]build.driver.Options{
        .{ .inputs = &.{input}, .work_dir = try child(a, &scratch.name, "work-one"), .output = try child(a, &scratch.name, "one"), .workers = 1, .content = with },
        .{ .inputs = &.{input}, .work_dir = try child(a, &scratch.name, "work-many"), .output = try child(a, &scratch.name, "many"), .workers = 3, .content = with },
        .{ .inputs = &.{input}, .work_dir = try child(a, &scratch.name, "work-resumed"), .output = try child(a, &scratch.name, "resumed"), .workers = 1, .content = with, .to = .edges },
        .{ .inputs = &.{input}, .work_dir = try child(a, &scratch.name, "work-resumed"), .output = try child(a, &scratch.name, "resumed"), .workers = 2, .content = with, .from = .order },
    }) |options| {
        const stats = try build.driver.run(testing.allocator, options, null, &diagnostic);
        stats.deinit(testing.allocator);
    }
    try testing.expectError(error.CheckpointInputMismatch, build.driver.run(testing.allocator, .{ .inputs = &.{input}, .work_dir = try child(a, &scratch.name, "work-resumed"), .output = try child(a, &scratch.name, "other"), .workers = 1, .content = .{ .pedestrian_areas = false }, .from = .order }, null, &diagnostic));
    var one = try graph.reader.Bundle.openVerified(try child(a, &scratch.name, "one"), .none, null);
    defer one.close();
    for ([_][]const u8{ "many", "resumed" }) |name| {
        var other = try graph.reader.Bundle.openVerified(try child(a, &scratch.name, name), .none, null);
        defer other.close();
        for (std.enums.values(format.SectionKind)) |kind| {
            const first = one.view.header(kind);
            const second = other.view.header(kind);
            try testing.expectEqual(first == null, second == null);
            if (first) |header| try testing.expectEqual(header.payload_hash, second.?.payload_hash);
        }
    }

    // Across a square every corner with a street reaches every other one.
    var svc: routing.api.service.Service = .{ .graph = &one.view };
    svc.register(.sources_to_targets, routing.api.matrix_action.handle);
    var endpoint = Endpoint.init(&svc);
    defer endpoint.deinit();
    var crossed: usize = 0;
    for (dataset.ways) |way| {
        if (!std.mem.eql(u8, way.tags[0].value, "pedestrian")) continue;
        var corners: std.ArrayList(routing.geo.PointLL) = .empty;
        for (way.refs[0 .. way.refs.len - 1]) |ref| {
            const point = dataset.nodes[@intCast(ref - 1)].location;
            if (at(&one.view, point.toFixed())) |_| try corners.append(a, point) else |_| {}
        }
        const places = try placesJson(a, corners.items);
        const table = try endpoint.post(a, "/sources_to_targets", try std.fmt.allocPrint(a, "{{\"costing\":\"pedestrian\",\"sources\":{s},\"targets\":{s}}}", .{ places, places }), 200);
        for (table.get("sources_to_targets").?.array.items, corners.items) |row, from| for (row.array.items, corners.items) |cell, to| {
            const metres = cell.object.get("distance").?;
            if (metres == .null) continue;
            crossed += 1;
            // The squares are close to convex.
            try testing.expect(number(metres) * 1000 <= 1.3 * from.distance(to) + 30);
        };
    }
    try testing.expect(crossed > 200);
}

/// Map some blocks of the town as squares, with the crossings around them
/// as the corners.
fn withSquares(a: std.mem.Allocator, rng: std.Random, town: gurka.Dataset, width: usize, height: usize) !gurka.Dataset {
    var out = town;
    var ways: std.ArrayList(gurka.OsmWay) = .empty;
    try ways.appendSlice(a, town.ways);
    var y: usize = 0;
    while (y + 3 < height) : (y += 3) {
        var x: usize = 0;
        while (x + 3 < width) : (x += 3) {
            if (rng.uintLessThan(u8, 4) == 0) continue;
            const right = x + 1 + rng.uintLessThan(usize, 2);
            const up = y + 1 + rng.uintLessThan(usize, 2);
            var refs: std.ArrayList(i64) = .empty;
            for (x..right) |i| try refs.append(a, @intCast(1 + y * width + i));
            for (y..up) |i| try refs.append(a, @intCast(1 + i * width + right));
            var i = right;
            while (i > x) : (i -= 1) try refs.append(a, @intCast(1 + up * width + i));
            i = up;
            while (i > y) : (i -= 1) try refs.append(a, @intCast(1 + i * width + x));
            try refs.append(a, refs.items[0]);
            try ways.append(a, .{ .id = @intCast(ways.items.len + 1), .label = "", .refs = refs.items, .tags = square_tags });
        }
    }
    out.ways = ways.items;
    return out;
}

test "traces need no more memory once the server is warm" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const ways = comptime [_]gurka.Way{
        .{ .label = "ABC", .tags = &.{.{ .key = "highway", .value = "primary" }} },
        .{ .label = "DEF", .tags = &.{.{ .key = "highway", .value = "residential" }} },
        .{ .label = "AD", .tags = &.{.{ .key = "highway", .value = "residential" }} },
        .{ .label = "BE", .tags = &.{.{ .key = "highway", .value = "residential" }} },
        .{ .label = "CF", .tags = &.{.{ .key = "highway", .value = "residential" }} },
    };
    var town: OsrmTown = undefined;
    try town.start(a, try gurka.mapToCoordinates(
        \\A----B----C
        \\|    |    |
        \\D----E----F
    , 100), &ways, &.{}, &.{});
    defer town.deinit();
    town.svc.register(.trace_attributes, routing.api.trace_attributes_action.handle);
    var backing = std.testing.FailingAllocator.init(testing.allocator, .{});
    var endpoint: Endpoint = .{ .svc = &town.svc, .arena = .init(backing.allocator(), .{}), .scratch = .init(backing.allocator(), .{}) };
    defer endpoint.deinit();

    const points = try a.alloc(routing.geo.PointLL, 4);
    for (points, [_][]const u8{ "A", "B", "E", "F" }) |*point, label| point.* = town.fixture.findNode(label).?.location;
    const places = try placesJson(a, points);
    var bodies: [2][]const u8 = undefined;
    for (&bodies, [_][]const u8{ "map_snap", "edge_walk" }) |*body, mode| body.* = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"shape_match\":\"{s}\",\"shape\":{s}}}", .{ mode, places });
    var warm: usize = 0;
    for (0..23) |round| {
        for ([_][]const u8{ "/trace_route", "/trace_attributes" }) |path| {
            for (bodies) |body| _ = try endpoint.send(path, &.{}, body, 200);
        }
        if (round == 2) warm = backing.allocations;
    }
    try testing.expect(warm != 0);
    try testing.expectEqual(warm, backing.allocations);
}
