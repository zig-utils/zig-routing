//! Fuzz targets for the parsers that read untrusted input (P1.20).
//!
//!   zig build fuzz                                  run every target's seeds once
//!   zig build fuzz -Dfuzz-target=lz4 --fuzz         fuzz one target until stopped
//!   zig build fuzz -Dfuzz-target=lz4 --fuzz=50M     ... for a number of runs
//!
//! Targets: `motor-costing` (admissible edge and turn bounds),
//! `request` (the API request parser), `api-message` (the same request as a
//! protobuf message), `http` (request head, query
//! string, percent decoding), `polyline` (polyline 5/6/7 and varint
//! decoders), `lz4` (block and frame decoders, plus a compress round trip),
//! `dem` (the packed elevation block decoder), and `protobuf` (wire records
//! and generated message views), `config` (Valhalla JSON settings), and
//! `osm-pbf` (file framing and block inflation), `osm-primitives` and
//! `osm-dense` (PrimitiveBlock and DenseNodes decoding), and
//! `node-store` (the build-time coordinate index format) and `graph-bundle`
//! (section headers, checksums and typed topology access), `live-traffic`
//! (mutable traffic header, bitmap and records), `traffic-feed` (CSV,
//! JSON lines and the observation age sidecar), `openlr` (line locations in
//! binary and base64), `speed-feed` (JSON and tables of any layout, and the
//! description of the feeds), `gtfs-realtime` (vehicle positions and trip
//! updates), and
//! `build-checkpoint` (restart manifests), `valhalla-tile` (offline tile import),
//! `costing-reference` (gate A samples and paths), `speed-config` (default speed tables),
//! `motor-tags` (motor vehicle access and unit normalization), `admin-index`
//! (stored administrative boundaries), `timezone-geojson`, `timezone-rules`,
//! `datetime`, `time-domain`, `lane-tags`, `name-tags`, `geocode-bundle` and
//! `geocode-address`, `geocode-analysis`, `geocode-index` and `geocode-query`,
//! `dissection-cells` (the nested-dissection cell table), `recent-places` (where
//! requests went before a restart), and `metric-files`
//! (cached metrics, borders of cells and tables between them).
//!
//! The contract for every parser: malformed input returns an error, never
//! panics, overflows or reads out of bounds. The fuzz step builds ReleaseSafe
//! so bounds and overflow checks stay on at full speed. A crasher becomes a
//! test in `test/fuzz/regressions.zig`, committed with its fix.
//!
//! Each target draws one byte slice. A seed is that slice prefixed with its
//! length as a little-endian u32, which is how `std.testing.Smith` reads it.

const std = @import("std");
const routing = @import("routing");
const lz4 = @import("lz4");
const protobuf = @import("protobuf");
const http = routing.server.http;
const request = routing.api.request;
const polyline = routing.geo.polyline;
const dem = routing.elevation.@"packed";
const Smith = std.testing.Smith;

pub fn fuzzGtfsCsv(_: void, smith: *Smith) !void {
    var input: [max_input]u8 = undefined;
    const bytes = draw(smith, &input, 0x67746673);
    const csv = routing.build.gtfs.csv;
    const a = std.testing.allocator;
    var fields: std.ArrayList(csv.Field) = .empty;
    defer fields.deinit(a);
    var storage: std.ArrayList(u8) = .empty;
    defer storage.deinit(a);
    var diagnostic: csv.Diagnostic = .{};
    var reader = csv.Reader.init(bytes, "stops.txt");
    while (reader.next(a, &fields, &diagnostic, .none) catch |err| switch (err) {
        error.InvalidQuote => {
            try std.testing.expect(diagnostic.row > 0 and diagnostic.column > 0);
            return;
        },
        else => return err,
    }) |record| {
        for (record) |field| {
            const decoded = try field.text(a, &storage, .none);
            try std.testing.expect(decoded.len <= field.raw.len);
        }
    }
}

test "fuzz gtfs-csv" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const inputs = &.{
        "stop_id,stop_name\n1,East Street\n2,",
        "\xef\xbb\xbfstop_id,stop_name\r\n1,\"North, West\"\r\n2,\"line1\r\nline2\"",
        "a,b\nx,\"closed\"unquoted",
        "a,b\nx,\"unterminated",
        "\"\"\"double\"\"\nquote\",\",\r\n\",\r\n",
    };
    try std.testing.fuzz({}, fuzzGtfsCsv, .{ .corpus = try seeds(arena_state.allocator(), inputs) });
}

/// Largest input a target draws.
const max_input = 64 * 1024;

fn draw(s: *Smith, buf: []u8, comptime hash: u32) []u8 {
    return buf[0..s.sliceWithHash(buf, hash)];
}

/// A seed in Smith's encoding for one slice draw.
fn seed(gpa: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const out = try gpa.alloc(u8, 4 + bytes.len);
    std.mem.writeInt(u32, out[0..4], @intCast(bytes.len), .little);
    @memcpy(out[4..], bytes);
    return out;
}

fn seeds(gpa: std.mem.Allocator, raw: []const []const u8) ![]const []const u8 {
    const out = try gpa.alloc([]const u8, raw.len);
    for (out, raw) |*o, r| o.* = try seed(gpa, r);
    return out;
}

const graph = routing.graph;
const graph_fixture = @import("graph_fixture.zig");
const graph_kinds = std.enums.values(graph.format.SectionKind);
const graph_header_size = @sizeOf(graph.format.SectionHeader);

fn fuzzGraphBundle(baseline: *const graph.reader.Files, s: *Smith) !void {
    var buf: [max_input]u8 = undefined;
    const input = draw(s, &buf, 0x6772_6170);
    if (input.len == 0) return;
    const kind = graph_kinds[input[0] % graph_kinds.len];
    const raw = input[1..];
    var files = baseline.*;
    var section: [graph.format.payload_offset + max_input]u8 align(8) = undefined;
    if (raw.len < graph_header_size) {
        files.set(kind, raw);
    } else {
        const payload = raw[graph_header_size..];
        @memcpy(section[0..graph_header_size], raw[0..graph_header_size]);
        @memcpy(section[graph.format.payload_offset..][0..payload.len], payload);
        files.set(kind, section[0 .. graph.format.payload_offset + payload.len]);
    }
    const view = graph.reader.View.parse(files, null) catch return;
    view.verify(.none, null) catch {};
    if (view.transit_index) |transit| transit.verify(view.nodes.len, .none) catch {};
    const gpa = std.testing.allocator;
    if (view.spatial_index) |spatial| {
        for (0..@min(4, spatial.directory.len)) |i| {
            const cell = spatial.at(i) catch continue;
            _ = spatial.lookup(cell.id) catch null;
            var list = cell.edges();
            while (list.next() catch null) |representative| {
                try std.testing.expect(@backingInt(representative) < view.edges.len);
            }
        }
    }
    const arbitrary = if (raw.len >= 4) std.mem.readInt(u32, raw[0..4], .little) else std.math.maxInt(u32);
    for ([_]u32{ 0, 1, arbitrary, std.math.maxInt(u32) }) |id| {
        if (view.transit_index) |transit| {
            _ = transit.scheduleActive(id, @bitCast(arbitrary), .sunday) catch false;
            if (transit.nextDeparture(id, 100 + arbitrary % 32) catch null) |next| {
                try expectBorrowed(std.mem.sliceAsBytes(transit.departures), std.mem.asBytes(next.departure));
                _ = transit.text(next.departure.headsign) catch null;
            }
        }
        _ = view.node(@fromBackingInt(@intCast(id))) catch null;
        _ = view.component(@fromBackingInt(id)) catch null;
        _ = view.coordinate(@fromBackingInt(id)) catch null;
        _ = view.edge(@fromBackingInt(@intCast(id))) catch null;
        _ = view.lbSpeed(@fromBackingInt(id)) catch null;
        if (view.outEdges(@fromBackingInt(id))) |edges| {
            try expectBorrowed(std.mem.sliceAsBytes(view.edges), std.mem.sliceAsBytes(edges));
        } else |_| {}
        if (view.turnRow(@fromBackingInt(id), @truncate(input[input.len - 1]))) |row| {
            try expectBorrowed(view.turns, row);
        } else |_| {}
        _ = view.turnSides(@fromBackingInt(id), @truncate(input[input.len - 1]), @truncate(id)) catch null;
        _ = view.class(@truncate(id)) catch null;
        const edge: graph.format.EdgeId = @fromBackingInt(id);
        if (view.edge_key_index) |keys| {
            if (keys.key(edge) catch null) |key| {
                if (keys.find(key) catch null) |found| try std.testing.expect(@backingInt(found) < view.edges.len);
            }
            _ = keys.find(.{ .way_id = @as(i32, @bitCast(id)), .begin_node = 42, .end_node = 43 }) catch null;
        }
        _ = view.wayId(edge) catch null;
        if (view.coldRecord(edge)) |record| {
            _ = try record.indoor.includes(0.5, .none);
            var limits = record.restrictions();
            while (limits.next()) |limit| try std.testing.expect(limit.valid());
        } else |_| {}
        if (view.signs) |sign_section| {
            const lists = [_][]const graph.signs.Entry{
                graph.signs.signsForEdge(&view, edge) catch &.{},
                graph.signs.signsForNode(&view, @fromBackingInt(id)) catch &.{},
            };
            for (lists) |list| {
                if (list.len == 0) continue;
                try expectBorrowed(std.mem.sliceAsBytes(sign_section), std.mem.sliceAsBytes(list));
                if (view.cold_data) |table| {
                    for (list) |entry| _ = entry.text(table) catch continue;
                }
            }
        }
        if (view.turnlanes) |lane_section| {
            const masks = graph.lanes.turnLanes(&view, edge) catch &.{};
            if (masks.len != 0) try expectBorrowed(std.mem.sliceAsBytes(lane_section), std.mem.sliceAsBytes(masks));
        }
        if (view.lane_connectivity) |connectivity_section| {
            const links = graph.lanes.laneConnectivity(&view, edge) catch &.{};
            if (links.len != 0) try expectBorrowed(std.mem.sliceAsBytes(connectivity_section), std.mem.sliceAsBytes(links));
        }
        _ = view.edgeSlopes(edge) catch null;
        if (view.shape(edge, gpa)) |shape| gpa.free(shape) else |_| {}
        if (view.namesWithOptions(edge, .{ .include_tagged = true })) |names| {
            for (0..names.count()) |i| {
                const entry = names.at(i) catch continue;
                if (entry.tagged != .levels) continue;
                var levels = graph.cold.EncodedLevels.parse(entry.text) catch continue;
                var count: usize = 0;
                while (levels.next(.none) catch break) |_| {
                    count += 1;
                    try std.testing.expect(count <= entry.text.len);
                }
            }
        } else |_| {}
        if (view.oppEdge(@fromBackingInt(@intCast(id)))) |other| {
            try std.testing.expect(@backingInt(other) < view.edges.len);
        } else |_| {}
    }
}

test "fuzz graph-bundle" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var baseline: graph.reader.Files = .initFill(null);
    var candidates: [graph_kinds.len + 1][]const u8 = undefined;
    candidates[0] = &.{};
    inline for (graph_kinds, 0..) |kind, i| {
        const data = std.mem.sliceAsBytes(graph_fixture.records(kind));
        const header = graph_fixture.header(kind);
        const prefix = std.mem.asBytes(&header);
        const section = try a.alignedAlloc(u8, .of(u64), graph.format.payload_offset + data.len);
        @memcpy(section[0..prefix.len], prefix);
        @memcpy(section[graph.format.payload_offset..], data);
        // The fixture is Hilbert ordered, so its baseline has no cell table.
        if (kind != .dissection_cells) baseline.set(kind, section);
        const raw = try a.alloc(u8, 1 + prefix.len + data.len);
        raw[0] = i;
        @memcpy(raw[1..][0..prefix.len], prefix);
        @memcpy(raw[1 + prefix.len ..], data);
        candidates[i + 1] = raw;
    }
    try std.testing.fuzz(&baseline, fuzzGraphBundle, .{ .corpus = try seeds(a, &candidates) });
}

/// The first eight bytes pick the node and cold record counts, the rest are cell records.
fn fuzzDissectionCells(_: void, s: *Smith) !void {
    var buf: [max_input]u8 align(8) = undefined;
    const bytes = draw(s, &buf, 0x6463_656c);
    if (bytes.len < 8) return;
    const Cell = graph.dissection_cells.Cell;
    const nodes = std.mem.readInt(u32, bytes[0..4], .little);
    const cold = std.mem.readInt(u32, bytes[4..8], .little);
    const body = bytes[8..];
    const cells: []const Cell = @alignCast(std.mem.bytesAsSlice(Cell, body[0 .. body.len - body.len % @sizeOf(Cell)]));
    const records: ?usize = if (cold == std.math.maxInt(u32)) null else cold;
    graph.dissection_cells.verify(cells, nodes, records, .none) catch return;
    // A table that verifies covers every node exactly once.
    var covered: u64 = 0;
    for (cells) |cell| {
        try std.testing.expect(cell.begin < cell.end and cell.end <= nodes);
        covered += if (cell.isLeaf()) cell.end - cell.begin else cell.end - cell.separator_begin;
    }
    try std.testing.expectEqual(@as(u64, nodes), covered);
}

test "fuzz dissection-cells" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const Cell = graph.dissection_cells.Cell;
    const tree = [_]Cell{
        .{ .begin = 0, .separator_begin = 6, .end = 7, .left = 1, .right = 2, .subtree_end = 5, .cold_separator = 5, .cold_end = 6 },
        .{ .begin = 0, .separator_begin = 2, .end = 2, .subtree_end = 2, .cold_separator = 1, .cold_end = 1 },
        .{ .begin = 2, .separator_begin = 5, .end = 6, .left = 3, .right = 4, .subtree_end = 5, .cold_begin = 1, .cold_separator = 4, .cold_end = 5 },
        .{ .begin = 2, .separator_begin = 3, .end = 3, .subtree_end = 4, .cold_begin = 1, .cold_separator = 2, .cold_end = 2 },
        .{ .begin = 3, .separator_begin = 5, .end = 5, .subtree_end = 5, .cold_begin = 2, .cold_separator = 4, .cold_end = 4 },
    };
    const leaf = [_]Cell{.{ .begin = 0, .separator_begin = 3, .end = 3, .subtree_end = 1 }};
    const tree_seed = try std.mem.concat(a, u8, &.{ &.{ 7, 0, 0, 0, 6, 0, 0, 0 }, std.mem.sliceAsBytes(&tree) });
    const leaf_seed = try std.mem.concat(a, u8, &.{ &.{ 3, 0, 0, 0, 0xff, 0xff, 0xff, 0xff }, std.mem.sliceAsBytes(&leaf) });
    try std.testing.fuzz({}, fuzzDissectionCells, .{ .corpus = try seeds(a, &.{ "", tree_seed, leaf_seed, tree_seed[0 .. tree_seed.len - 1] }) });
}

fn fuzzRecentPlaces(_: void, s: *Smith) !void {
    const recent = graph.recent;
    var buf: [max_input]u8 = undefined;
    const bytes = draw(s, &buf, 0x7265_6365);
    const places = recent.parse(std.testing.allocator, bytes) catch return;
    defer std.testing.allocator.free(places);
    try std.testing.expect(places.len <= recent.max_places);
    // Each is a point on the globe that a street can be looked for at.
    for (places) |place| try std.testing.expect((graph.format.Coordinate{ .lng = place.lng, .lat = place.lat }).toPoint().inRange());
}

test "fuzz recent-places" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const places = [_]graph.recent.Place{ .{ .minute = 7, .lat = 520_000_000, .lng = 50_000_000 }, .{ .minute = 6, .lat = -900_000_000, .lng = 1_800_000_000 } };
    const list = try std.mem.concat(a, u8, &.{ "ZRRECNT1", &.{ 2, 0, 0, 0, 0, 0, 0, 0 }, std.mem.sliceAsBytes(&places) });
    try std.testing.fuzz({}, fuzzRecentPlaces, .{ .corpus = try seeds(a, &.{ "", list[0..16], list, list[0 .. list.len - 1] }) });
}

fn fuzzMetricFiles(_: void, s: *Smith) !void {
    const accel = routing.accel;
    var buf: [max_input]u8 align(routing.infra.io.page_size) = undefined;
    const bytes: []align(routing.infra.io.page_size) const u8 = @alignCast(draw(s, &buf, 0x6d66_696c));
    if (accel.metric_file.parse(bytes)) |view| {
        try std.testing.expectEqual(view.up.len, view.down.len);
        _ = try accel.metric_file.identify(bytes);
    } else |_| {}
    if (accel.overlay_file.identifyTables(bytes)) |identity| {
        try std.testing.expect(identity.payload_at <= bytes.len);
    } else |_| {}
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const topology = accel.overlay_file.parseBorders(arena.allocator(), bytes) catch return;
    // Every array lies in the file, and together they fill it.
    var size: usize = @sizeOf(accel.overlay_file.BordersHeader) + topology.ports.len * 16 + topology.partition.of_node.len * 4;
    for (topology.borders) |border| {
        size += 16 + border.first_entry.len * 8 + (border.first_in.len + border.in.len + border.first_out.len + border.out.len) * 4;
    }
    for (topology.partition.above) |level| size += (level.first.len + level.parent.len) * 4;
    try std.testing.expectEqual(bytes.len, size);
}

test "fuzz metric-files" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const accel = routing.accel;
    const key: accel.metric_file.Key = @splat(5);
    const weights = [_]u8{ 1, 0, 2, 0 };
    const small = try std.mem.concat(a, u8, &.{ std.mem.asBytes(&accel.metric_file.Header{ .key = key, .topology_hash = 1, .payload_hash = 2, .arc_count = 1, .graph_hash = 3 }), &weights });
    const tables = try std.mem.concat(a, u8, &.{ std.mem.asBytes(&accel.overlay_file.TablesHeader{ .key = key, .graph_hash = 1, .borders_hash = 2, .payload_hash = 3, .price_count = 1 }), &weights });
    // One level with one cell and no port, over one node.
    const header: accel.overlay_file.BordersHeader = .{ .level_count = 1, .graph_hash = 1, .payload_hash = 2, .node_count = 1, .port_count = 0 };
    const body = [_]u32{ 1, 0, 0, 0 } ++ [_]u32{ 0, 0, 0, 0 } ++ [_]u32{0} ++ [_]u32{ 0, 0 } ++ [_]u32{ 0, 0 };
    const borders = try std.mem.concat(a, u8, &.{ std.mem.asBytes(&header), std.mem.asBytes(&body) });
    const image = try a.alignedAlloc(u8, .fromByteUnits(routing.infra.io.page_size), borders.len);
    @memcpy(image, borders);
    try std.testing.expectEqual(1, (try accel.overlay_file.parseBorders(a, image)).partition.count(0));
    try std.testing.fuzz({}, fuzzMetricFiles, .{ .corpus = try seeds(a, &.{ "", small, tables, borders, borders[0 .. borders.len - 4] }) });
}

const traffic = routing.traffic.live;
const traffic_uuid: graph.format.DatasetUuid = @splat(42);
const traffic_edges = 65;

fn fuzzLiveTraffic(_: void, s: *Smith) !void {
    var buf: [max_input]u8 align(8) = undefined;
    const bytes = draw(s, &buf, 0x6c697665);
    const view = traffic.View.parse(bytes, traffic_uuid, traffic_edges, .none) catch return;
    _ = view.metadata();
    for (0..traffic_edges + 1) |id| {
        const edge: graph.format.EdgeId = @fromBackingInt(@as(u32, @intCast(id)));
        if (view.record(edge)) |record| {
            try std.testing.expect(id < traffic_edges);
            _ = record.closed();
            _ = record.subsegmentKph(.third);
            _ = record.subsegmentClosed(.third);
        }
        _ = traffic.Overlays.init(view, 1000, 300).live(edge);
    }
    try std.testing.expectEqual(null, view.load(@fromBackingInt(std.math.maxInt(u32))));
}

test "fuzz live-traffic" {
    const Seed = extern struct {
        header: traffic.Header,
        bitmap: [2]traffic.RankBlock,
        records: [3]u64,
    };
    const record: traffic.Record = .{ .overall = 49, .speed1 = 49, .breakpoint1 = 255 };
    const sample: Seed = .{
        .header = .{ .dataset_uuid = traffic_uuid, .version = 1, .edge_count = traffic_edges, .record_count = 3, .sequence = 2, .last_update = 900 },
        .bitmap = .{ .{ .mask = 5, .first = 0 }, .{ .mask = 1, .first = 2 } },
        .records = .{ @bitCast(record), @bitCast(traffic.Record.unknown), @bitCast(record) },
    };
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const corpus = try seeds(state.allocator(), &.{ &.{}, std.mem.asBytes(&sample.header), std.mem.asBytes(&sample) });
    try std.testing.fuzz({}, fuzzLiveTraffic, .{ .corpus = corpus });
}

fn fuzzTrafficFeed(_: void, s: *Smith) !void {
    const feed = routing.traffic.feed;
    const expiry = routing.traffic.expiry;
    var buf: [max_input]u8 align(8) = undefined;
    const input = draw(s, &buf, 0x66656564);
    if (input.len < 8) return;
    if (input[0] % 3 == 2) {
        expiry.Ages.validate(input[8..], traffic_uuid, 2) catch return;
        return;
    }
    if (input[1] == 1) {
        const incidents = routing.traffic.incidents;
        if (incidents.View.parse(input[8..], traffic_uuid, 2)) |view| {
            var storage: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer storage.deinit();
            for (0..3) |edge| for (view.on(@fromBackingInt(@as(u32, @intCast(edge))))) |place| {
                _ = view.read(storage.allocator(), place.incident) catch continue;
            };
        } else |_| {}
        var report: incidents.Report = .{};
        defer report.deinit(std.testing.allocator);
        const bytes = try incidents.encode(std.testing.allocator, input[8..], struct {
            pub fn edge(_: @This(), key: routing.graph.edge_keys.Key) !?graph.format.EdgeId {
                return if (key.way_id == 12) @fromBackingInt(@as(u32, 1)) else null;
            }

            pub fn drivable(_: @This(), _: graph.format.EdgeId) bool {
                return true;
            }
        }{}, traffic_uuid, 2, 100, &report, .none);
        defer std.testing.allocator.free(bytes);
        try std.testing.expect(report.incidents <= report.rows);
        return;
    }
    var records = feed.Input.init(std.testing.allocator, input[8..], if (input[0] % 3 == 0) .csv else .jsonl);
    defer records.deinit();
    var seen: usize = 0;
    while (try records.next(.none)) |record| {
        seen += 1;
        try std.testing.expect(seen <= input.len);
        if (record == .observation) {
            try std.testing.expect(record.observation.key.valid());
            try std.testing.expect(record.observation.record.validSpeed());
            try std.testing.expect(record.observation.record.overallKph() <= 252);
        }
    }
}

test "fuzz traffic-feed" {
    const expiry = routing.traffic.expiry;
    const age_seed = extern struct { mode: u64 = 2, header: expiry.Header, times: [2]u64 }{
        .header = .{ .dataset_uuid = traffic_uuid, .count = 2, .epoch = 3 },
        .times = .{ 0, 546 },
    };
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const corpus = try seeds(state.allocator(), &.{
        &.{},
        "\x00\x00\x00\x00\x00\x00\x00\x00edge_key,speed\r\n\"12,42,43,forward\",98",
        "\x01\x00\x00\x00\x00\x00\x00\x00{\"edge_key\":\"12,43,42,reverse\",\"speed\":0}",
        std.mem.asBytes(&age_seed),
        "\x01\x01\x00\x00\x00\x00\x00\x00{\"id\":7,\"type\":\"weather\",\"locations\":[{\"edge_key\":\"12,42,43,forward\",\"begin\":0.5}]}",
    });
    try std.testing.fuzz({}, fuzzTrafficFeed, .{ .corpus = corpus });
}

fn fuzzOpenLr(_: void, s: *Smith) !void {
    const openlr = routing.traffic.openlr;
    var buf: [max_input]u8 = undefined;
    const input = draw(s, &buf, 0x6f6c_7221);
    var points: [openlr.max_points]openlr.Point = undefined;
    for ([_]openlr.Error!openlr.Line{ openlr.decode(input, &points), openlr.decodeText(input, &points) }) |result| {
        const line = result catch continue;
        try std.testing.expect(line.points.len >= 2);
        for (line.points) |point| {
            try std.testing.expect(point.at.inRange());
            try std.testing.expect(point.bearing >= 0 and point.bearing < 360);
        }
        try std.testing.expect(line.start.along(1000) >= 0 and line.end.along(1000) >= 0);
    }
}

test "fuzz openlr" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const text = "CwRbWyNG9RpsCQCb/jsbtAT/6/+jK1lE";
    var bytes: [24]u8 = undefined;
    try std.base64.standard.Decoder.decode(&bytes, text);
    const corpus = try seeds(a, &.{ text, &bytes, "", bytes[0..15] });
    try std.testing.fuzz({}, fuzzOpenLr, .{ .corpus = corpus });
}

fn fuzzSpeedFeed(_: void, s: *Smith) !void {
    const adapter = routing.traffic.adapter;
    var buf: [max_input]u8 = undefined;
    const input = draw(s, &buf, 0x7370_6664);
    if (input.len == 0) return;
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const body = input[1..];
    const layouts = [_]adapter.Layout{
        .{ .format = .json, .rows = "r", .openlr = "o", .speed = "s", .congestion = "j", .closed = "c", .observed_at = "t" },
        .{ .format = .jsonl, .edge_key = "k.0", .speed = "s", .unit = .mph, .observed_at = "t", .clock = .unix_ms },
        .{ .format = .csv, .separator = ";", .edge_key = "k", .speed = "s", .unit = .mps, .observed_at = "t", .clock = .unix },
    };
    if (input[0] % 4 == 3) {
        const Nothing = struct {
            pub fn get(_: @This(), _: []const u8) ?[]const u8 {
                return "x";
            }
        };
        const config = routing.traffic.poll.Config.parse(a, body, Nothing{}) catch return;
        for (config.feeds) |feed| try std.testing.expect(feed.licence.len != 0 and feed.every_s != 0);
        return;
    }
    var rows = adapter.Reader.init(a, &layouts[input[0] % 4], body, .none) catch return;
    while (rows.next(.none) catch return) |item| switch (item) {
        .invalid => {},
        .row => |row| {
            if (row.state.kph) |kph| try std.testing.expect(kph >= 0 and kph <= 300);
            if (row.state.congestion) |share| try std.testing.expect(share >= 0 and share <= 1);
        },
    };
}

test "fuzz speed-feed" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const corpus = try seeds(state.allocator(), &.{
        "\x00{\"r\":[{\"o\":\"CwNh\",\"s\":12.5,\"j\":0.5,\"c\":true,\"t\":\"2026-12-31T18:45:07.25+01:00\"}]}",
        "\x01{\"k\":[\"12,42,43,forward\"],\"s\":\"30\",\"t\":1798742707250}\n{",
        "\x02k;s;t\r\n12,42,43,forward;12,5;1798742707\r\n",
        "\x03{\"feeds\":[{\"name\":\"a\",\"url\":\"b\",\"attribution\":\"c\",\"licence\":\"d\",\"headers\":[{\"name\":\"X\",\"value\":\"${K}\"}],\"layout\":{\"format\":\"csv\",\"edge_key\":\"k\",\"speed\":\"s\"}}]}",
        "",
    });
    try std.testing.fuzz({}, fuzzSpeedFeed, .{ .corpus = corpus });
}

fn fuzzGtfsRealtime(_: void, s: *Smith) !void {
    const realtime = routing.traffic.gtfs_realtime;
    var buf: [max_input]u8 = undefined;
    const input = draw(s, &buf, 0x6774_7274);
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var fixes: std.ArrayList(realtime.Fix) = .empty;
    var hops: std.ArrayList(realtime.Hop) = .empty;
    _ = realtime.read(a, input, &fixes, &hops, .none) catch return;
    var output: std.Io.Writer.Allocating = .init(a);
    var counts: routing.traffic.tracks.Counts = .{};
    var tracks: routing.traffic.tracks.Tracks = .{ .gpa = std.testing.allocator };
    defer tracks.deinit();
    for (fixes.items) |fix| {
        try std.testing.expect(@abs(fix.lat) <= 90 and @abs(fix.lng) <= 180 and fix.id.len != 0);
        try tracks.see(fix, &output.writer, &counts);
    }
    for (hops.items) |hop| try std.testing.expect(hop.came > hop.left);
    try tracks.sweep(std.math.maxInt(u64), &output.writer, &counts);
}

test "fuzz gtfs-realtime" {
    const realtime = routing.traffic.gtfs_realtime;
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    var bytes: [512]u8 = undefined;
    const message = try realtime.FeedMessage.encode(&bytes, .{
        .header = .{ .gtfs_realtime_version = "2.0", .timestamp = 1000 },
        .entity = &.{
            .{ .id = "a", .vehicle = .{ .vehicle = .{ .id = "bus" }, .position = .{ .latitude = 52, .longitude = 5 }, .timestamp = 990 } },
            .{ .id = "b", .trip_update = .{ .trip = .{ .trip_id = "t" }, .stop_time_update = &.{
                .{ .stop_id = "A", .departure = .{ .time = 700 } },
                .{ .stop_id = "B", .arrival = .{ .time = 760 } },
            } } },
        },
    }, routing.infra.io.Deadline.none);
    const corpus = try seeds(state.allocator(), &.{ message, "", message[0 .. message.len - 3] });
    try std.testing.fuzz({}, fuzzGtfsRealtime, .{ .corpus = corpus });
}

fn fuzzPredictedSpeed(_: void, s: *Smith) !void {
    const predicted = routing.traffic.predicted;
    const codec = routing.traffic.predicted_codec;
    var buf: [max_input]u8 align(8) = undefined;
    const input = draw(s, &buf, 0x70726564);
    if (input.len < 8) return;
    const data = input[8..];
    switch (input[0] % 3) {
        0, 1 => {
            if (input[0] % 3 == 1 and data.len >= @sizeOf(predicted.Header)) {
                const offset = @offsetOf(predicted.Header, "payload_hash");
                std.mem.writeInt(u64, data[offset..][0..8], std.hash.XxHash3.hash(0, data[@sizeOf(predicted.Header)..]), .little);
            }
            const view = predicted.View.parse(data, traffic_uuid, 2, .none) catch return;
            for (0..3) |i| {
                const id: graph.format.EdgeId = @fromBackingInt(@as(u32, @intCast(i)));
                if (view.speed(id, 604799)) |speed| try std.testing.expect(std.math.isFinite(speed));
            }
        },
        else => {
            const csv = routing.build.gtfs.csv;
            var fields: std.ArrayList(csv.Field) = .empty;
            defer fields.deinit(std.testing.allocator);
            var source = csv.Reader.init(data, "traffic-pred");
            var diagnostic: csv.Diagnostic = .{};
            while (source.next(std.testing.allocator, &fields, &diagnostic, .none) catch |err| switch (err) {
                error.InvalidQuote => return,
                else => return err,
            }) |record| {
                const row = routing.traffic.predicted_ingest.parseRow(record, .none) catch continue;
                if (row.profile) |profile| try std.testing.expect(codec.StoredProfile.init(profile).valid());
            }
        },
    }
}

test "fuzz predicted-speed" {
    const predicted = routing.traffic.predicted;
    const codec = routing.traffic.predicted_codec;
    const Fixture = extern struct {
        mode: u64,
        header: predicted.Header,
        block: traffic.RankBlock,
        edge: predicted.EdgeData,
        profile: codec.StoredProfile,
    };
    var sample: Fixture = .{
        .mode = 0,
        .header = .{ .dataset_uuid = traffic_uuid, .version = 1, .edge_count = 2, .record_count = 1, .profile_count = 1, .payload_hash = 0 },
        .block = .{ .mask = 2, .first = 0 },
        .edge = .{ .profile = 0, .free_flow = 73 },
        .profile = codec.StoredProfile.init(@splat(600)),
    };
    const end = @offsetOf(Fixture, "profile") + @sizeOf(codec.StoredProfile);
    const start = @offsetOf(Fixture, "block");
    sample.header.payload_hash = std.hash.XxHash3.hash(0, std.mem.asBytes(&sample)[start..end]);
    var encoded: [codec.encoded_size]u8 = undefined;
    const text = codec.encode(&sample.profile.coefficients, &encoded);
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const row = try std.fmt.allocPrint(a, "\x02\x00\x00\x00\x00\x00\x00\x00\"12,42,43,forward\",72,39,{s}\n", .{text});
    const corpus = try seeds(a, &.{ &.{}, std.mem.asBytes(&sample)[0..end], row });
    try std.testing.fuzz({}, fuzzPredictedSpeed, .{ .corpus = corpus });
}

fn fuzzMvt(_: void, s: *Smith) !void {
    const io = routing.infra.io;
    const decoder = routing.tiles.mvt_decode;
    const a = std.testing.allocator;
    var buffer: [max_input]u8 = undefined;
    const input = draw(s, &buffer, 0x6d767432);
    const gzip = std.mem.startsWith(u8, input, "\x1f\x8b");
    const data = if (gzip) io.inflateGzip(a, input, 4 * max_input, .none) catch return else input;
    defer if (gzip) a.free(data);
    var tile = decoder.parse(a, data, .none) catch return;
    defer tile.deinit();
    for (tile.layers) |layer| {
        try std.testing.expect(layer.extent != 0);
        for (layer.features) |feature| {
            try std.testing.expectEqual(0, feature.tags.len % 2);
            var tag: usize = 0;
            while (tag < feature.tags.len) : (tag += 2) {
                try std.testing.expect(feature.tags[tag] < layer.keys.len);
                try std.testing.expect(feature.tags[tag + 1] < layer.values.len);
            }
        }
    }
}

test "fuzz mvt" {
    const mvt = routing.tiles.mvt;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var layer = mvt.Layer.init(a, "mixed");
    const props: []const mvt.Property = &.{.{ .key = "level", .value = .{ .zigzag = -4 } }};
    try layer.addPoint(0, .{ .x = -5, .y = 22 }, props, .none);
    try layer.addPolygon(1, &.{.{
        .points = &.{ .{ .x = 1, .y = 1 }, .{ .x = 15, .y = 2 }, .{ .x = 3, .y = 20 } },
        .winding = .exterior,
    }}, props, .none);
    var raw: std.ArrayList(u8) = .empty;
    try layer.write(&raw, .none);
    const gzip = try mvt.gzip(a, raw.items, .none);
    const corpus = try seeds(a, &.{ &.{}, raw.items, gzip, &.{ 31, 139 } });
    try std.testing.fuzz({}, fuzzMvt, .{ .corpus = corpus });
}

fn fuzzGeocodeBundle(_: void, s: *Smith) !void {
    const geocode = routing.geocode;
    const model = geocode.model;
    const sections = std.enums.values(model.Section);
    var input: [2048]u8 = undefined;
    const bytes = draw(s, &input, 0x67656f63);
    if (bytes.len < 3) return;
    const section = sections[bytes[0] % sections.len];
    var storage: [model.payload_offset + input.len]u8 align(@alignOf(model.Header)) = @splat(0);
    const payload = bytes[3..];
    @memcpy(storage[model.payload_offset..][0..payload.len], payload);
    inline for (sections) |kind| {
        if (section == kind) {
            const header: model.Header = .{
                .magic_tag = model.magic,
                .format_version = model.version,
                .kind = @backingInt(kind),
                .dataset_uuid = @splat(0),
                .record_size = @sizeOf(kind.Item()),
                .count = payload.len / @sizeOf(kind.Item()),
                .payload_hash = try model.checksum(payload, .none),
            };
            @memcpy(storage[0..@sizeOf(model.Header)], std.mem.asBytes(&header));
            if (bytes[1] != 0) storage[bytes[1] % @sizeOf(model.Header)] ^= bytes[2];
            const read = model.readSection(kind, storage[0 .. model.payload_offset + payload.len], @splat(0), .none) catch return;
            if (comptime kind.objectSection()) return checkObjectOrder(@tagName(kind), read.records);
            var data: geocode.bundle.Data = .{};
            if (comptime kind.addressSection()) {
                var addresses: geocode.bundle.AddressData = .{};
                @field(addresses, @tagName(kind)) = read.records;
                data.address_data = addresses;
            } else if (comptime kind.geometrySection()) {
                var geometry: geocode.bundle.AdminGeometry = .{
                    .admin_polygons = &.{.{ .admin = @fromBackingInt(1), .outer = .{ .len = 4 }, .holes = .{ .len = 1 } }},
                    .admin_rings = &.{.{ .first = 4, .len = 4 }},
                    .admin_coordinates = &.{
                        .{ .lng = 0, .lat = 0 }, .{ .lng = 4, .lat = 0 }, .{ .lng = 4, .lat = 4 }, .{ .lng = 0, .lat = 4 },
                        .{ .lng = 1, .lat = 1 }, .{ .lng = 2, .lat = 1 }, .{ .lng = 2, .lat = 2 }, .{ .lng = 1, .lat = 2 },
                    },
                };
                data.admins = &.{.{ .osm_id = 5, .names = .{}, .attr = .{ .division = .country, .level = 2 } }};
                @field(geometry, @tagName(kind)) = read.records;
                data.admin_geometry = geometry;
            } else {
                @field(data, @tagName(kind)) = read.records;
            }
            data.validate(.none) catch return;
            try std.testing.expectEqual(payload.len, read.records.len * @sizeOf(kind.Item()));
        }
    }
}

/// There is one right order of the objects, and nothing else may pass.
fn checkObjectOrder(comptime section: []const u8, rows: []const u32) !void {
    const objects = routing.geocode.objects;
    const Address = routing.geocode.model.Address;
    var addresses: [3]Address = undefined;
    for (&addresses, [_]i64{ 5, 2, 5 }) |*address, id| {
        address.* = .{ .record = .{ .osm_id = id, .coordinate = .{ .lat = 0, .lng = 0 }, .attr = .{ .source = .node, .importance = 0 } } };
    }
    const data: routing.geocode.bundle.Data = .{ .addresses = &addresses, .street_ways = &.{ 8, 4, 6 } };
    var storage: [1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&storage);
    const right = try objects.build(std.testing.allocator, fixed.allocator(), data, .none);
    var order = right;
    @field(order, section) = rows;
    order.validate(data, .none) catch return try std.testing.expect(!std.mem.eql(u32, @field(right, section), rows));
    try std.testing.expectEqualSlices(u32, @field(right, section), rows);
}

test "fuzz geocode-bundle" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var admin_row: [27]u8 = @splat(0);
    admin_row[0] = 4;
    const inputs = &.{ "", "\x06\x00\x00town", "\x00\x00\x00", "\x05\x08\x04", &admin_row, "\x12\x00\x00" ++ comptime std.mem.asBytes(&[_]u32{ 1, 0, 2 }), "\x13\x00\x00" ++ comptime std.mem.asBytes(&[_]u32{ 1, 2, 0 }) };
    try std.testing.fuzz({}, fuzzGeocodeBundle, .{ .corpus = try seeds(arena.allocator(), inputs) });
}

fn fuzzGeocodeAddress(_: void, s: *Smith) !void {
    var input: [256]u8 = undefined;
    const bytes = draw(s, &input, 0x686f7573);
    const split = std.mem.indexOfScalar(u8, bytes, 0) orelse bytes.len;
    const unit = if (split == bytes.len) "" else bytes[split + 1 ..];
    const Postcode = routing.geocode.postcode.Code;
    if (Postcode.normalize(bytes[0..split], unit)) |code| {
        try std.testing.expect(code.len > 0 and code.len <= code.storage.len);
        try std.testing.expectEqualStrings(code.bytes(), Postcode.normalize(code.bytes(), "").?.bytes());
    }
    const parsed = routing.geocode.house_number.parse(bytes[0..split], unit) catch return;
    try std.testing.expect(parsed.first.fraction.numerator < parsed.first.fraction.denominator);
    if (parsed.last) |last| {
        try std.testing.expect(last.fraction.numerator < last.fraction.denominator);
        try std.testing.expect(parsed.first.order(last) != .gt);
    }
}

test "fuzz geocode-address" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const inputs = &.{ "", "12a–16", "7 2/4", "25½", "17 #B", "012b\x00Flat 3", "4294967296", "3 1/0", "L-1240\x00LU", "sw1a 1aa", "12345-1234" };
    try std.testing.fuzz({}, fuzzGeocodeAddress, .{ .corpus = try seeds(arena.allocator(), inputs) });
}

fn fuzzGeocodeAnalysis(_: void, s: *Smith) !void {
    const analyzer = routing.geocode.analyze;
    var input: [max_input]u8 = undefined;
    const bytes = draw(s, &input, 0x616e616c);
    if (bytes.len < 2) return;
    const options: analyzer.Options = .{
        .language = std.enums.values(analyzer.Language)[(bytes[0] & 0x7f) % std.enums.values(analyzer.Language).len],
        .country = std.enums.values(analyzer.Country)[bytes[1] % std.enums.values(analyzer.Country).len],
        .prefix_last = bytes[0] & 0x80 != 0,
    };
    const a = std.testing.allocator;
    var scratch: analyzer.Scratch = .{};
    defer scratch.deinit(a);
    const result = scratch.analyze(a, bytes[2..], options, .none) catch |err| switch (err) {
        error.InvalidUtf8 => return,
        else => return err,
    };
    for (result.tokens, 0..) |token, i| {
        const text = try token.text.get(result.bytes);
        const latin = try token.latin.get(result.bytes);
        try std.testing.expect(text.len != 0 and std.unicode.utf8ValidateSlice(text));
        for (latin) |byte| try std.testing.expect(std.ascii.isAscii(byte));
        try std.testing.expectEqual(0, token.attr.reserved);
        if (token.attr.prefix) try std.testing.expect(options.prefix_last and i + 1 == result.tokens.len);
    }
}

test "fuzz geocode-analysis" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const inputs = &.{
        "",
        "\x01\x01" ++ "12½ St. John’s Rd, NW 84101-1234",
        "\x02\x05" ++ "42A Buchenstraße 10115",
        "\x00\x00" ++ "Αθήνα Москва 東京タワー 한글",
        "\x00\x00\xf0\x80",
        "\x01\x03" ++ "London SW1A 2AA",
        "\x81\x01" ++ "12 Main St",
        "\x80\x00" ++ "Αθήνα Μο",
    };
    try std.testing.fuzz({}, fuzzGeocodeAnalysis, .{ .corpus = try seeds(arena.allocator(), inputs) });
}

const GeocodeIndexHeader = @FieldType(routing.geocode.index.View, "header");
const GeocodeIndexBlock = @typeInfo(@FieldType(routing.geocode.index.View, "blocks")).pointer.child;

fn fuzzGeocodeIndex(_: void, s: *Smith) !void {
    const geocode = routing.geocode;
    var input: [2048]u8 = undefined;
    const bytes = draw(s, &input, 0x67696e64);
    if (bytes.len == 0) return;
    var storage: [input.len]u8 align(@alignOf(GeocodeIndexHeader)) = undefined;
    const file = storage[0 .. bytes.len - 1];
    @memcpy(file, bytes[1..]);
    if (bytes[0] & 1 == 0 and file.len >= @sizeOf(GeocodeIndexHeader)) {
        const hash = try geocode.model.checksum(file[@sizeOf(GeocodeIndexHeader)..], .none);
        std.mem.writeInt(u64, file[@offsetOf(GeocodeIndexHeader, "payload_hash")..][0..8], hash, .little);
    }
    const view = geocode.index.View.decode(file, @splat(0), .none) catch return;
    var scratch: [storage.len]u8 = undefined;
    try std.testing.expect(view.scratchBytes() <= scratch.len);
    var total: u64 = 0;
    for (std.enums.values(geocode.index.Field)) |field| {
        var cursor = try view.prefix(field, "", &scratch, .none);
        while (try cursor.next(.none)) |term| {
            var posting = term.list.iterator();
            var count: u32 = 0;
            while (try posting.next()) |id| : (count += 1) {
                try std.testing.expect(view.header.records.document(id) != null);
            }
            try std.testing.expectEqual(term.list.count, count);
            total += count;
        }
    }
    try std.testing.expectEqual(view.header.postings, total);
}

test "fuzz geocode-index" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const header: GeocodeIndexHeader = .{
        .dataset_uuid = @splat(0),
        .longest_term = 3,
        .terms = 2,
        .postings = 3,
        .analyzed_bytes = 9,
        .postings_bytes = 2,
        .dictionary_bytes = 12,
        .blocks = 1,
        .payload_hash = 0,
        .records = .{ .place = 64 },
        .field_blocks = .{
            .{ .first = 0, .len = 1 },
            .{ .first = 1 },
            .{ .first = 1 },
            .{ .first = 1 },
            .{ .first = 1 },
            .{ .first = 1 },
        },
    };
    const block: GeocodeIndexBlock = .{ .dictionary = 0, .postings = 0, .attr = .{ .terms = 2 } };
    const valid = "\x00" ++ std.mem.asBytes(&header).* ++
        "\x05\x03\x00\x03oak\x01\x09\x02\x01t\x02\x02\x00\x00" ++ std.mem.asBytes(&block).*;
    const inputs = &.{ "", "\x01ZRGIDX02", valid };
    try std.testing.fuzz({}, fuzzGeocodeIndex, .{ .corpus = try seeds(arena.allocator(), inputs) });
}

fn fuzzGeocodeQuery(engine: *const routing.geocode.query.Engine, s: *Smith) !void {
    const query = routing.geocode.query;
    var input: [query.max_input_bytes + 2]u8 = undefined;
    const bytes = draw(s, &input, 0x67717279);
    if (bytes.len == 0) return;
    const value = bytes[1..];
    const text: query.Text = if (bytes[0] & 1 == 0) .{ .free = value } else structured: {
        var parts = std.mem.splitScalar(u8, value, 0);
        break :structured .{ .structured = .{
            .name = parts.next() orelse "",
            .street = parts.next() orelse "",
            .city = parts.next() orelse "",
            .postcode = parts.next() orelse "",
            .house_number = parts.next() orelse "",
            .country = parts.next() orelse "",
        } };
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const results = engine.search(arena.allocator(), .{
        .text = text,
        .limit = 3,
        .typos = bytes[0] & 2 == 0,
    }, .none) catch |err| switch (err) {
        error.InvalidUtf8, error.InvalidGeocodePostcode, error.GeocodeQueryTooLong, error.TooManyGeocodeTokens => return,
        else => return err,
    };
    try std.testing.expect(results.len <= 1);
    for (results) |result| {
        try std.testing.expectEqual(123, result.osm_id);
        try std.testing.expect(result.bounds.contains(result.coordinate));
    }
}

test "fuzz geocode-query" {
    const geocode = routing.geocode;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data: geocode.bundle.Data = .{
        .text = "TestlandGardenTown",
        .admins = &.{.{ .osm_id = 321, .names = .{ .len = 1 }, .attr = .{ .division = .country, .level = 2 } }},
        .names = &.{ .{ .language = .{}, .text = .{ .len = 8 } }, .{ .language = .{}, .text = .{ .first = 8, .len = 6 } } },
        .places = &.{.{
            .record = .{
                .osm_id = 123,
                .coordinate = .{ .lng = 0, .lat = 0 },
                .names = .{ .first = 1, .len = 1 },
                .hierarchy = .{ .country = @fromBackingInt(1) },
                .attr = .{ .source = .node, .importance = 250 },
            },
            .kind = .{ .first = 14, .len = 4 },
        }},
    };
    const engine_index: geocode.index.View = .{
        .header = .{
            .dataset_uuid = @splat(2),
            .longest_term = 6,
            .terms = 1,
            .postings = 1,
            .analyzed_bytes = 6,
            .postings_bytes = 0,
            .dictionary_bytes = 10,
            .blocks = 1,
            .payload_hash = 0,
            .records = .{ .place = 1 },
            .field_blocks = .{
                .{ .len = 1 },
                .{ .first = 1 },
                .{ .first = 1 },
                .{ .first = 1 },
                .{ .first = 1 },
                .{ .first = 1 },
            },
        },
        .dictionary = "\x00\x06garden\x01\x00",
        .postings_bytes = &.{},
        .blocks = &.{.{ .dictionary = 0, .postings = 0, .attr = .{ .terms = 1 } }},
    };
    var engine: geocode.query.Engine = .{
        .bundle = .{ .uuid = @splat(2), .data = data, .mappings = @splat(null) },
        .index = .{ .view = engine_index, .mapping = .{ .bytes = &.{} } },
        .locales = &.{ .forIso("DE"), .forIso("US") },
        .country_memory = .init(a),
        .regions = &.{.{ .id = @fromBackingInt(1), .iso = "" }},
        .aliases = &.{.{
            .region = .{ .id = @fromBackingInt(1), .iso = "" },
            .terms = &.{.{ .text = "testland" }},
        }},
    };
    defer engine.close();
    const input = &.{
        "",
        "\x00Garden, Testland",
        "\x00Gadren",
        "\x01Garden\x00\x00\x00\x00\x00Testland",
        "\x01\x00Main Street\x00Town\x0001234\x0012A\x00US",
        "\x00Νέα Πόλη 12½",
        "\x00\xf0\xa0",
    };
    try std.testing.fuzz(@as(*const geocode.query.Engine, &engine), fuzzGeocodeQuery, .{ .corpus = try seeds(a, input) });
}

fn fuzzLaneTags(_: void, s: *Smith) !void {
    const lane_tags = routing.build.lanes;
    const allocator = std.testing.allocator;
    var buf: [max_input]u8 = undefined;
    const input = draw(s, &buf, 0x6c61_6e65);
    var masks: std.ArrayList(graph.lanes.Mask) = .empty;
    defer masks.deinit(allocator);
    try lane_tags.parseTurnLanes(allocator, &masks, input, .none);
    try std.testing.expectEqual(if (input.len == 0) 0 else 1 + std.mem.count(u8, input, "|"), masks.items.len);
    for (masks.items) |mask| try std.testing.expect(mask < graph.lanes.merge_to_right * 2);
    if (lane_tags.packConnection(input, .none)) |mask| {
        try std.testing.expect(mask >> 60 == 0);
    } else |err| try std.testing.expectEqual(error.InvalidLaneConnectivity, err);
}

test "fuzz lane-tags" {
    var storage: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer storage.deinit();
    try std.testing.fuzz({}, fuzzLaneTags, .{ .corpus = try seeds(storage.allocator(), &.{
        "", "left|through;right|", "merge_to_left||reverse|merge_to_right", "none||none||none|", "1|2|3|4|4", "1|16", "||", "\xff",
    }) });
}

fn fuzzNameTags(_: void, s: *Smith) !void {
    var buf: [max_input]u8 = undefined;
    const raw = draw(s, &buf, 0x6e616d65);
    if (routing.build.name_details.parseKey(raw)) |key| {
        try std.testing.expect(key.language.valid());
        try std.testing.expect(@backingInt(key.group) <= @backingInt(routing.build.name_details.Group.level_ref));
    }
}

test "fuzz name-tags" {
    var storage: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer storage.deinit();
    try std.testing.fuzz({}, fuzzNameTags, .{ .corpus = try seeds(storage.allocator(), &.{
        "",                                       "name",             "name:nl:pronunciation:nt-sampa", "name:backward:fr", "tunnel:name:left:fr:pronunciation",
        "name:forward:ja:pronunciation:katakana", "official_name:pt", "level:ref",                      "bridge:name",      "name:\xff",
    }) });
}

const valhalla_import = routing.cli.import_valhalla;
const valhalla_fixture = @import("valhalla_fixture.zig");

fn checkValhallaTile(tile: valhalla_import.tile_format.Tile) !void {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var points: std.ArrayList(routing.geo.FixedLL) = .empty;
    var levels: std.ArrayList(graph.cold.LevelRange) = .empty;
    for (tile.nodes) |node| _ = node.coordinate(tile.header.base_ll) catch continue;
    for (tile.edges) |edge| {
        const info = tile.info(edge.attributes.info_offset) catch continue;
        info.decodeShape(a, &points, .none) catch {};
        _ = info.indoor(a, &levels, .none) catch continue;
        for (0..info.names.len) |index| _ = info.name(index) catch continue;
    }
    for (tile.local_signs) |sign| {
        if (!sign.data.tagged) _ = tile.signText(sign.text_offset) catch continue;
    }
    for (0..tile.edges.len) |index| _ = tile.profile(@intCast(index)) catch continue;
    for (0..tile.header.bins.len) |bin| {
        const range = try tile.binRange(bin);
        _ = tile.bins[range.start..range.end];
        if (tile.bounding_circles.len != 0) _ = tile.bounding_circles[range.start..range.end];
    }
}

fn fuzzAdminIndex(_: void, s: *Smith) !void {
    var buf: [max_input]u8 align(8) = undefined;
    const input = draw(s, &buf, 0x6164_6d69);
    const admin = graph.admin.View.parse(input) catch return;
    admin.verify(.none) catch {};
    for ([_]routing.geo.PointLL{ .init(0.5, 0.5), .init(1, 1), .init(2, 2), .init(-180, -90) }) |point| {
        const id = admin.lookup(point, .none) catch continue;
        _ = admin.names(id) catch {};
        _ = admin.singleArea(.fromPoints(point, point), .none) catch {};
    }
}

test "fuzz admin-index" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const admin = graph.admin;
    const empty: admin.Span = .{ .first = 0, .count = 0 };
    const view: admin.View = .{
        .regions = &.{.{
            .osm_id = 8,
            .attr = .{ .level = 2, .drive_on_right = true, .allow_intersection_names = false },
            .name = .{ .first = 0, .count = 4 },
            .english_name = empty,
            .iso_code = .{ .first = 4, .count = 2 },
            .default_language = empty,
        }},
        .cells = &.{.{ .id = admin.cellId(.init(0.5, 0.5)), .pieces = .{ .first = 0, .count = 1 } }},
        .pieces = &.{.{ .attr = .{ .region = 1 }, .rings = .{ .first = 0, .count = 2 } }},
        .rings = &.{ .{ .first = 0, .count = 4 }, .{ .first = 4, .count = 4 } },
        .vertices = &.{
            .init(0, 0),       .init(2, 0),      .init(2, 2),     .init(0, 2),
            .init(0.75, 0.75), .init(0.75, 1.5), .init(1.5, 1.5), .init(1.5, 0.75),
        },
        .strings = "TestTS",
    };
    const Writer = struct {
        a: std.mem.Allocator,
        bytes: std.ArrayList(u8) = .empty,

        pub fn append(self: *@This(), bytes: []const u8) !void {
            try self.bytes.appendSlice(self.a, bytes);
        }
    };
    var writer: Writer = .{ .a = a };
    try view.write(&writer);
    const records = writer.bytes.items;
    try std.testing.fuzz({}, fuzzAdminIndex, .{ .corpus = try seeds(a, &.{ "", records, records[0 .. records.len - 1] }) });
}

const stored_timezone_rules = blk: {
    const data = @embedFile("fuzz/seeds/timezone-rules.bin");
    const Fixture = struct {
        const bytes: [data.len]u8 align(8) = data.*;
    };
    break :blk &Fixture.bytes;
};

fn fuzzTimezoneRules(_: void, s: *Smith) !void {
    var buf: [max_input]u8 align(8) = undefined;
    const bytes = draw(s, &buf, 0x747a_7275);
    const rules = graph.timezone.Rules.parse(bytes) catch return;
    rules.verify(.none) catch {};
    const zone = rules.id("Europe/Amsterdam") catch return;
    _ = rules.name(zone) catch null;
    for ([_]i64{ std.math.minInt(i64), -2717650800, 0, 1772953200, std.math.maxInt(i64) }) |stamp| {
        _ = rules.offsetAt(zone, stamp) catch null;
        _ = rules.toUtc(zone, stamp, .none) catch null;
    }
}

test "fuzz timezone-rules" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const records = stored_timezone_rules;
    try std.testing.fuzz({}, fuzzTimezoneRules, .{ .corpus = try seeds(state.allocator(), &.{ "", records, records[0 .. records.len - 1] }) });
}

const timezone_geojson_fixture =
    \\{"type":"FeatureCollection","features":[
    \\{"type":"Feature","properties":{"tzid":"Europe/Amsterdam"},"geometry":{
    \\"type":"Polygon","coordinates":[[[0.2,0.1],[0.7,0.1],[0.7,0.4],[0.2,0.4],[0.2,0.1]]]}},
    \\{"type":"Feature","geometry":{"coordinates":[[[[0,0.1],[0.2,0.1],[0.2,0.4],[0,0.4],[0,0.1]]]],
    \\"type":"MultiPolygon"},"properties":{"tzid":"Europe/London"}}]}
;

fn fuzzTimezoneGeoJson(rules: graph.timezone.Rules, s: *Smith) !void {
    var buf: [max_input]u8 = undefined;
    const bytes = draw(s, &buf, 0x747a_6765);
    const points = [_]graph.format.Coordinate{ (routing.geo.PointLL.init(0.125, 0.2)).toFixed(), (routing.geo.PointLL.init(0.225, 0.2)).toFixed() };
    var pending = routing.build.timezones.build(std.testing.allocator, bytes, rules, &points, .none) catch return;
    defer pending.deinit();
    var ids: [points.len]graph.timezone.Id = undefined;
    try routing.build.timezones.assign(pending.view, &points, &ids, .none);
    for (ids) |id| if (id != graph.timezone.unknown) try std.testing.expect((try rules.name(id)) != null);
}

test "fuzz timezone-geojson" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const rules = try graph.timezone.Rules.parse(stored_timezone_rules);
    try std.testing.fuzz(rules, fuzzTimezoneGeoJson, .{ .corpus = try seeds(state.allocator(), &.{ "", timezone_geojson_fixture }) });
}

test "timezone assignment reads shapes and properties in either order" {
    const rules = try graph.timezone.Rules.parse(stored_timezone_rules);
    const LL = routing.geo.PointLL;
    const points = [_]graph.format.Coordinate{ (LL.init(0.1, 0.2)).toFixed(), (LL.init(0.225, 0.2)).toFixed(), (LL.init(0.8, 0.2)).toFixed() };
    var pending = try routing.build.timezones.build(std.testing.allocator, timezone_geojson_fixture, rules, &points, .none);
    defer pending.deinit();
    try pending.view.verify(graph.timezone.max_id, .none);
    var ids: [points.len]graph.timezone.Id = undefined;
    try routing.build.timezones.assign(pending.view, &points, &ids, .none);
    try std.testing.expectEqualSlices(graph.timezone.Id, &.{ try rules.id("Europe/London"), try rules.id("Europe/Amsterdam"), 0 }, &ids);
}

fn fuzzDateTime(_: void, s: *Smith) !void {
    var buf: [64]u8 = undefined;
    const text = draw(s, &buf, 0x6461_7465);
    const datetime = graph.datetime;
    _ = datetime.secondsFromMidnight(text);
    _ = datetime.validRequest(text);
    const parsed = datetime.Local.parse(text) orelse return;
    const seconds = parsed.seconds();
    if (seconds == 0) return;
    var result: [16]u8 = undefined;
    const rendered = try datetime.formatIso(&result, seconds, 0, false);
    try std.testing.expectEqual(parsed, datetime.Local.parse(rendered).?);
}

test "fuzz datetime" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    try std.testing.fuzz({}, fuzzDateTime, .{ .corpus = try seeds(state.allocator(), &.{
        "", "2016-11-06T01:30", "2026-02-30T10:00", "2015-05-06T01:0A", "2015-05-06T26:16:01", "1901-01-01", "9999-12-31T23:59",
    }) });
}

fn fuzzTimeDomain(_: void, s: *Smith) !void {
    var buf: [max_input]u8 = undefined;
    const text = draw(s, &buf, 0x7464_6f6d);
    const a = std.testing.allocator;
    var parser: routing.build.time_parsing.Parser = .{ .a = a, .deadline = routing.infra.io.Deadline.fromNowMs(20) };
    defer parser.deinit();
    var values: std.ArrayList(u64) = .empty;
    defer values.deinit(a);
    parser.parse(text, &values) catch |err| switch (err) {
        error.DeadlineExceeded => return,
        else => return err,
    };
    const sample = graph.datetime.Local.parse("2026-11-16T09:30").?;
    for (values.items) |value| {
        const domain: graph.time_domain.TimeDomain = @bitCast(value);
        try std.testing.expect(domain.valid());
        _ = domain.active(sample);
    }
}

test "fuzz time-domain" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    try std.testing.fuzz({}, fuzzTimeDomain, .{ .corpus = try seeds(state.allocator(), &.{
        "", "Mo-Fr 07:00-09:30,15:30-18:30", "Oct Su[-1]-Mar Su[4] Su 09:00-16:00", "PH off; noon; 24/7", "Mo [1,-1]\xff 00:00-24:00",
    }) });
}

fn fuzzValhallaTile(_: void, s: *Smith) !void {
    const source = valhalla_import.tile_format;
    var buf: [max_input]u8 = undefined;
    const input = draw(s, &buf, 0x7661_6c68);
    if (source.Tile.parse(input)) |tile| {
        try checkValhallaTile(tile);
    } else |_| {
        const entries = source.archiveIndex(input, .none) catch return;
        for (entries) |entry| {
            const tile = source.archiveTile(input, entry) catch continue;
            try checkValhallaTile(tile);
        }
    }
}

test "fuzz valhalla-tile" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const raw = valhalla_fixture.tile(false);
    const restricted = valhalla_fixture.restrictedTile();
    const tar = valhalla_fixture.archive();
    const scheduled = valhalla_fixture.transitTile();
    const with_speeds = valhalla_fixture.trafficTile(false, &@splat(7));
    try std.testing.fuzz({}, fuzzValhallaTile, .{ .corpus = try seeds(state.allocator(), &.{ &.{}, &raw, &restricted, &tar, &scheduled, &with_speeds, raw[0 .. raw.len - 1] }) });
}

test "Valhalla transit tile decodes departure times and rejects invalid sections" {
    const source = valhalla_import.tile_format;
    const transit = source.transit_format;
    const fixture = valhalla_fixture.transitTile();
    const tile = try source.Tile.parse(&fixture);
    try std.testing.expectEqual(@as(usize, 2), tile.transit.departures.len);
    const first = tile.transit.departures[0];
    const second = tile.transit.departures[1];
    try std.testing.expectEqual(@as(u32, 25_200), first.start());
    try std.testing.expectEqual(@as(u32, 1200), first.elapsed());
    try std.testing.expectEqual(@as(u32, 25_320), second.start());
    try std.testing.expectEqual(@as(u32, 60), second.elapsed());
    try std.testing.expectEqual(@as(u13, 120), second.frequency().?.headway);
    try std.testing.expectEqualStrings("A", try tile.transitText(first.attrs.headsign));
    try std.testing.expectEqual(@as(u64, 31), tile.transit.schedules[0].days);

    var bytes = fixture;
    var header = tile.header;
    header.transit.departures = 3;
    @memcpy(bytes[0..@sizeOf(source.Header)], std.mem.asBytes(&header));
    try std.testing.expectError(error.TruncatedValhallaTransit, source.Tile.parse(&bytes));

    bytes = fixture;
    const record = bytes[@sizeOf(source.Header)..][0..@sizeOf(transit.Departure)];
    var wrong = first;
    wrong.attrs.schedule = 1;
    @memcpy(record, std.mem.asBytes(&wrong));
    try std.testing.expectError(error.InvalidValhallaTransitDeparture, source.Tile.parse(&bytes));

    wrong = first;
    wrong.attrs.headsign = 4;
    @memcpy(record, std.mem.asBytes(&wrong));
    try std.testing.expectError(error.InvalidValhallaTransitText, source.Tile.parse(&bytes));

    bytes = fixture;
    const frequency = bytes[@sizeOf(source.Header) + @sizeOf(transit.Departure) ..][0..@sizeOf(transit.Departure)];
    wrong = second;
    var times = second.frequency().?;
    times.headway = 0;
    wrong.times = @bitCast(times);
    @memcpy(frequency, std.mem.asBytes(&wrong));
    try std.testing.expectError(error.InvalidValhallaTransitDeparture, source.Tile.parse(&bytes));
}

test "Valhalla tile rejects truncated complex restrictions and out-of-range access edges" {
    const source = valhalla_import.tile_format;
    var truncated = valhalla_fixture.restrictedTile();
    var header = std.mem.bytesToValue(source.Header, truncated[0..@sizeOf(source.Header)]);
    header.reverse_restriction_offset -= 8;
    @memcpy(truncated[0..@sizeOf(source.Header)], std.mem.asBytes(&header));
    try std.testing.expectError(error.TruncatedValhallaComplexRestriction, source.Tile.parse(&truncated));

    var bad_access = valhalla_fixture.restrictedTile();
    const access_start = @sizeOf(source.Header) + @sizeOf(source.Node) + @sizeOf(source.Edge);
    bad_access[access_start] |= 1;
    try std.testing.expectError(error.InvalidValhallaAccessRestriction, source.Tile.parse(&bad_access));
}

test "Valhalla tile rejects descending bin offsets and incomplete bounding circles" {
    const source = valhalla_import.tile_format;
    var bytes = valhalla_fixture.restrictedTile();
    const header_bytes = bytes[0..@sizeOf(source.Header)];
    const original = std.mem.bytesToValue(source.Header, header_bytes);
    var bad = original;
    bad.bins[4] += 1;
    @memcpy(header_bytes, std.mem.asBytes(&bad));
    try std.testing.expectError(error.InvalidTileBinOffsets, source.Tile.parse(&bytes));

    bad = original;
    bad.bounding_circles_offset += 1;
    @memcpy(header_bytes, std.mem.asBytes(&bad));
    try std.testing.expectError(error.InvalidTileBinOffsets, source.Tile.parse(&bytes));
}

test "Valhalla importer retains restriction directions, predicates and access across tiles" {
    const io = routing.infra.io;
    const test_alloc = std.testing.allocator;
    const parent = try io.Directory.open(".");
    defer parent.close();
    const root = try parent.temporaryChild();
    defer parent.deleteDir(&root.name) catch {};
    defer root.dir.close();
    const first_tile = valhalla_fixture.restrictedTile();
    const second_tile = valhalla_fixture.tile(true);
    try root.dir.writeAtomic("first.gph", &first_tile);
    defer root.dir.deleteFile("first.gph") catch {};
    try root.dir.writeAtomic("second.gph", &second_tile);
    defer root.dir.deleteFile("second.gph") catch {};
    var first_path: [128]u8 = undefined;
    var second_path: [128]u8 = undefined;
    var bundle_path: [128]u8 = undefined;
    const first = try std.fmt.bufPrint(&first_path, "{s}/first.gph", .{root.name});
    const second = try std.fmt.bufPrint(&second_path, "{s}/second.gph", .{root.name});
    const output = try std.fmt.bufPrint(&bundle_path, "{s}/native", .{root.name});
    _ = try valhalla_import.run(test_alloc, &.{ second, first }, output, .none);
    defer {
        if (root.dir.child("native")) |dir| {
            for (graph_kinds) |kind| dir.deleteFile(kind.filename()) catch {};
            dir.close();
            root.dir.deleteDir("native") catch {};
        } else |_| {}
    }
    var bundle = try graph.reader.Bundle.open(output);
    defer bundle.close();
    try bundle.view.verify(.none, null);
    const zone = try bundle.view.nodeTimezone(@fromBackingInt(0));
    try std.testing.expectEqualStrings("America/Ciudad_Juarez", (try bundle.view.tz_rules.?.name(zone)).?);
    const bins = bundle.view.snap_bin_index.?;
    const entries = try bins.orderedEdgesIn(valhalla_fixture.first_tile, 4);
    try std.testing.expectEqual(1, entries.edges.len);
    try std.testing.expectEqual(1, entries.edges[0].edge);
    try std.testing.expectEqual(0, @as(u32, @bitCast(entries.edges[0].circle)));
    const source_id: valhalla_import.tile_format.GraphId = .{ .tile = valhalla_fixture.first_tile + 1 };
    try std.testing.expectEqual(graph.snap_bins.SourceHash.fromGraphId(@as(u46, @bitCast(source_id))).value(), entries.hashes[0].value());
    try std.testing.expectEqual(0, (try bins.edgesIn(valhalla_fixture.first_tile, 5)).len);

    const matcher = routing.match.candidates;
    const measurement: matcher.Measurement = .{ .point = valhalla_fixture.left.toTilePoint(), .search_radius = 10 };
    const access: routing.snap.candidates.Access = .{ .mask = .{ .auto = true } };
    var backed = std.testing.FailingAllocator.init(test_alloc, .{});
    var finder = matcher.Finder.init(&bundle.view, backed.allocator(), .{});
    defer finder.deinit();
    const candidates = try finder.query(measurement, access, .none);
    try std.testing.expectEqual(1, candidates.len);
    try std.testing.expectEqual(0, @backingInt(candidates[0].node.?));
    try std.testing.expectEqual(2, candidates[0].direction_count);
    try std.testing.expectEqual(1, @backingInt(candidates[0].arcs()[0].edge));
    try std.testing.expectEqual(0, @backingInt(candidates[0].arcs()[1].edge));
    const warmed = backed.alloc_index;
    _ = try finder.query(measurement, access, .none);
    try std.testing.expectEqual(warmed, backed.alloc_index);
    const states = bundle.view.restriction_automaton.?;
    const conditions = bundle.view.restriction_conditions.?;
    try std.testing.expectEqual(2, conditions.len);
    for (conditions) |condition| {
        const state = states[condition.state];
        try std.testing.expectEqual(4, state.attr.depth);
        if (state.attr.reverse) {
            try std.testing.expectEqual(1, state.edge);
            try std.testing.expectEqual(4, condition.attr.modes);
            try std.testing.expectEqual(75, condition.attr.probability);
            try std.testing.expectEqual(0, condition.domain);
        } else {
            try std.testing.expectEqual(0, state.edge);
            try std.testing.expectEqual(1, condition.attr.modes);
            try std.testing.expectEqual(0, condition.attr.probability);
            const time: graph.time_domain.TimeDomain = @bitCast(condition.domain);
            try std.testing.expectEqual(62, time.dow);
            try std.testing.expectEqual(8, time.begin_hour);
            try std.testing.expectEqual(15, time.begin_minute);
            try std.testing.expectEqual(9, time.end_hour);
            try std.testing.expectEqual(30, time.end_minute);
        }
    }
    const first_edge = try bundle.view.coldRecord(@fromBackingInt(0));
    const second_edge = try bundle.view.coldRecord(@fromBackingInt(1));
    var forward_limits = first_edge.restrictions();
    var reverse_limits = second_edge.restrictions();
    const limit = forward_limits.next().?;
    try std.testing.expectEqual(.timed_denied, limit.attr.kind);
    try std.testing.expectEqual(1, limit.modes());
    try std.testing.expectEqual(null, forward_limits.next());
    try std.testing.expectEqual(null, reverse_limits.next());
    const start = try bundle.view.edge(@fromBackingInt(1));
    const class = try bundle.view.class(start.cls.class_id);
    try std.testing.expectEqual(1, class.restrictions.start);
    const end = try bundle.view.edge(@fromBackingInt(0));
    try std.testing.expectEqual(4, (try bundle.view.class(end.cls.class_id)).restrictions.end);
}

test "Valhalla importer preserves cross-tile edge pairs and cold data" {
    const io = routing.infra.io;
    const test_alloc = std.testing.allocator;
    const fixture = valhalla_fixture;
    const parent = try io.Directory.open(".");
    defer parent.close();
    const root = try parent.temporaryChild();
    defer parent.deleteDir(&root.name) catch {};
    defer root.dir.close();
    const raw = fixture.archive();
    try root.dir.writeAtomic("tiles.tar", &raw);
    defer root.dir.deleteFile("tiles.tar") catch {};
    var source_buf: [128]u8 = undefined;
    var bundle_buf: [128]u8 = undefined;
    const archive = try std.fmt.bufPrint(&source_buf, "{s}/tiles.tar", .{root.name});
    const output = try std.fmt.bufPrint(&bundle_buf, "{s}/native", .{root.name});
    const stats = try valhalla_import.run(test_alloc, &.{archive}, output, .none);
    defer {
        if (root.dir.child("native")) |dir| {
            for (graph_kinds) |kind| dir.deleteFile(kind.filename()) catch {};
            dir.close();
            root.dir.deleteDir("native") catch {};
        } else |_| {}
    }
    try std.testing.expectEqual(valhalla_import.Stats{ .tiles = 2, .nodes = 2, .edges = 2, .source_edges = 2 }, stats);
    var b = try graph.reader.Bundle.open(output);
    defer b.close();
    try b.view.verify(.none, null);
    try std.testing.expectEqual(fixture.left, try b.view.coordinate(@fromBackingInt(0)));
    try std.testing.expectEqual(fixture.right, try b.view.coordinate(@fromBackingInt(1)));
    const first: graph.format.EdgeId = @fromBackingInt(0);
    const other: graph.format.EdgeId = @fromBackingInt(1);
    try std.testing.expectEqual(other, try b.view.oppEdge(first));
    try std.testing.expectEqual(first, try b.view.oppEdge(other));
    var points: [2]routing.geo.FixedLL = undefined;
    const record = try b.view.coldRecord(other);
    try record.decodeShape(&points, .none);
    try std.testing.expectEqualSlices(routing.geo.FixedLL, &.{ fixture.right, fixture.left }, &points);
    try std.testing.expectEqual(fixture.way, record.wayId());
    try std.testing.expectEqual(@as(u8, 42), record.speedLimit());
    try std.testing.expectEqual(@as(i16, 120), record.meanElevation());
    const name = try (try b.view.names(first)).at(0);
    try std.testing.expectEqualStrings(fixture.name, name.text);
    try std.testing.expect(name.route);
    const reverse_name = try (try b.view.names(other)).at(0);
    try std.testing.expectEqualStrings(fixture.reverse_name, reverse_name.text);
    try std.testing.expect(reverse_name.route);
    const edge_signs = try graph.signs.signsForEdge(&b.view, first);
    const node_signs = try graph.signs.signsForNode(&b.view, @fromBackingInt(0));
    try std.testing.expectEqual(@as(usize, 1), edge_signs.len);
    try std.testing.expectEqual(@as(usize, 1), node_signs.len);
    try std.testing.expectEqual(.exit_number, edge_signs[0].attr.sign_type);
    try std.testing.expect(edge_signs[0].attr.route_number);
    try std.testing.expectEqualStrings(fixture.exit_name, try edge_signs[0].text(b.view.cold_data.?));
    try std.testing.expectEqual(.junction_name, node_signs[0].attr.sign_type);
    try std.testing.expectEqualStrings(fixture.junction, try node_signs[0].text(b.view.cold_data.?));
    try std.testing.expectEqual(@as(usize, 0), (try graph.signs.signsForEdge(&b.view, other)).len);
    try std.testing.expectEqual(@as(i8, 2), record.indoor.layer);
    try std.testing.expect(try record.indoor.includes(2.5, .none));
    try std.testing.expectEqual(@as(u8, 4 | (3 << 3) | (1 << 6)), (try b.view.turnRow(@fromBackingInt(0), 0))[0]);
    try std.testing.expectEqual(graph.turn_sides.Sides{ .right = true }, try b.view.turnSides(@fromBackingInt(0), 0, 0));
    try std.testing.expectEqual(@as(usize, 0), std.mem.indexOfScalar(u32, b.view.components.?, 0).?);
    try std.testing.expectEqual(@as(u32, 0), try b.view.component(@fromBackingInt(1)));
}

test "Valhalla importer keeps the weekly speeds of an edge" {
    const io = routing.infra.io;
    const codec = routing.traffic.predicted_codec;
    const source = valhalla_import.tile_format;
    const parent = try io.Directory.open(".");
    defer parent.close();
    const root = try parent.temporaryChild();
    defer parent.deleteDir(&root.name) catch {};
    defer root.dir.close();
    const day: u64 = 24 * 60 * 60;
    var coefficients: codec.Profile = @splat(0);
    coefficients[0] = 3143;
    coefficients[1] = 400;
    const stored: codec.StoredProfile = .init(coefficients);
    const decoder: codec.Codec = try .init(.none);
    const tiles = [2][1316]u8{ valhalla_fixture.trafficTile(false, &coefficients), valhalla_fixture.trafficTile(true, &coefficients) };
    const names = [2][:0]const u8{ "first.gph", "second.gph" };
    defer for (names) |name| root.dir.deleteFile(name) catch {};
    var buffers: [3][128]u8 = undefined;
    var inputs: [2][]const u8 = undefined;
    for (names, &tiles, &inputs, buffers[0..2]) |name, *bytes, *path, *buffer| {
        try root.dir.writeAtomic(name, bytes);
        path.* = try std.fmt.bufPrint(buffer, "{s}/{s}", .{ root.name, name });
    }
    const output = try std.fmt.bufPrint(&buffers[2], "{s}/native", .{root.name});
    const stats = try valhalla_import.run(std.testing.allocator, &inputs, output, .none);
    defer {
        if (root.dir.child("native")) |dir| {
            for (graph_kinds) |kind| dir.deleteFile(kind.filename()) catch {};
            dir.deleteFile(routing.traffic.predicted.filename) catch {};
            dir.close();
            root.dir.deleteDir("native") catch {};
        } else |_| {}
    }
    try std.testing.expectEqual(2, stats.predicted_edges);
    try std.testing.expectEqual(1, stats.predicted_profiles);
    var bundle = try graph.reader.Bundle.open(output);
    defer bundle.close();
    const speeds = bundle.view.predicted_traffic.?;
    for (0..2) |i| {
        const id: graph.format.EdgeId = @fromBackingInt(@as(u32, @intCast(i)));
        const edge = try bundle.view.edgeWithPredictedTraffic(id);
        try std.testing.expectEqual([4]u8{ 27, 61, 34, 0 }, edge.speed);
        try std.testing.expectEqual(1, edge.cls.pred_speed);
        for ([_]u64{ 0, 2 * day, 6 * day }) |time|
            try std.testing.expectEqual(decoder.speed(&stored, time), speeds.speed(id, time).?);
    }
    try std.testing.expect(speeds.speed(@fromBackingInt(0), 0).? > speeds.speed(@fromBackingInt(0), 6 * day).? + 1);

    // A profile that starts behind the last one, and an edge that is marked
    // in a tile without any.
    var bad = tiles[0];
    std.mem.writeInt(u32, bad[512..][0..4], codec.coefficient_count + 1, .little);
    const parsed: source.Tile = try .parse(&bad);
    try std.testing.expectError(error.InvalidValhallaPredictedSpeeds, parsed.profile(0));
    var header = std.mem.bytesToValue(source.Header, bad[0..@sizeOf(source.Header)]);
    header.counts.predicted_speeds = 3;
    @memcpy(bad[0..@sizeOf(source.Header)], std.mem.asBytes(&header));
    try std.testing.expectError(error.InvalidValhallaPredictedSpeeds, source.Tile.parse(&bad));
    header.counts.predicted_speeds = 0;
    header.bounding_circles_offset = 0;
    @memcpy(bad[0..@sizeOf(source.Header)], std.mem.asBytes(&header));
    try std.testing.expectError(error.InvalidValhallaPredictedSpeeds, (try source.Tile.parse(&bad)).profile(0));
}

const costing_reference = routing.cli.parity_costing.Reference;

fn fuzzCostingReference(_: void, s: *Smith) !void {
    var buf: [max_input]u8 = undefined;
    const input = draw(s, &buf, 0x636f_7374);
    var reference = costing_reference.init(input) catch return;
    while (reference.nextProfile() catch return) |profile| {
        for (0..profile.paths) |_| _ = reference.nextPath() catch return;
    }
}

test "fuzz costing-reference" {
    var valid: [142]u8 = @splat(0);
    @memcpy(valid[0..8], "ZRCOST01");
    @memset(valid[8..40], '0');
    valid[40] = 2; // nodes
    valid[44] = 2; // directed edge IDs
    valid[68] = 1; // tuple count
    valid[72] = 1; // path count
    valid[76] = 2; // profile JSON length
    @memcpy(valid[80..82], "{}");
    valid[86] = 1; // outgoing edge
    valid[114] = 1; // one path segment
    var reference = try costing_reference.init(&valid);
    const profile = (try reference.nextProfile()).?;
    try std.testing.expectEqualStrings("{}", profile.options);
    try std.testing.expectEqual(@as(u32, 1), profile.calls[0].outgoing);
    try std.testing.expectEqual(@as(usize, 1), (try reference.nextPath()).segments.len);
    try std.testing.expectEqual(null, try reference.nextProfile());
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    try std.testing.fuzz({}, fuzzCostingReference, .{ .corpus = try seeds(state.allocator(), &.{ &.{}, &valid, valid[0..16], valid[0..131] }) });
}

fn fuzzBuildCheckpoint(_: void, smith: *Smith) !void {
    var buf: [max_input]u8 = undefined;
    const input = draw(smith, &buf, 0x6275_696c);
    var names: routing.build.tags.names.StoredNames = .{ .remaining = input };
    while (true) {
        const name = (names.next(.none) catch break) orelse break;
        try expectBorrowed(input, name);
    }
    _ = routing.build.checkpoint.Manifest.parse(std.testing.allocator, input) catch return;
}

test "fuzz build-checkpoint" {
    const gpa = std.testing.allocator;
    const checkpoint = routing.build.checkpoint;
    var files: std.EnumArray(checkpoint.Artifact, ?checkpoint.Fingerprint) = .initFill(null);
    files.set(.segments, .{ .bytes = 48, .xxh3 = 94132 });
    const fixture: checkpoint.Manifest = .{
        .identity = @splat(0x1f),
        .parent = 987654321,
        .metric = .{ .stage = .edges, .elapsed_ns = 100, .rows = 1, .bytes = 48, .peak_rss_bytes = 1000, .rows_per_second = 1e7 },
        .files = files,
    };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const encoded = try std.json.Stringify.valueAlloc(a, fixture, .{});
    const round_trip = try checkpoint.Manifest.parse(a, encoded);
    try std.testing.expectEqual(fixture.parent, round_trip.parent);
    try std.testing.fuzz({}, fuzzBuildCheckpoint, .{ .corpus = try seeds(a, &.{ "", "{}", encoded, "\x04\x00\x00\x00Main" }) });
}

const pbf_fixtures = [_][]const u8{
    @embedFile("fuzz/seeds/liechtenstein.pbf"),
    @embedFile("fuzz/seeds/utrecht.pbf"),
};
const max_primitive_bytes = 2 * max_input;

const PbfStreamFuzz = struct {
    file: routing.infra.io.File,
    mutex: routing.infra.io.Mutex = .{},

    fn consume(_: void, _: usize, _: []const u8) !void {}
};

fn fuzzOsmPbf(ctx: *PbfStreamFuzz, s: *Smith) !void {
    var buf: [max_input]u8 = undefined;
    const input = draw(s, &buf, 0x6f73_6d70);
    try fuzzIndexedPbf(input);
    if (input.len == 0) return;
    ctx.mutex.lock();
    defer ctx.mutex.unlock();
    try ctx.file.truncate(input.len);
    try ctx.file.pwriteAll(input, 0);
    const stream = try routing.build.pbf.file.Stream.init(ctx.file);
    var memory: [384 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&memory);
    stream.forEach(fixed.allocator(), .none, {}, PbfStreamFuzz.consume) catch {};
}

fn fuzzIndexedPbf(input: []const u8) !void {
    var memory: [256 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&memory);
    var index = routing.build.pbf.file.Index.init(fixed.allocator(), input, .none) catch return;
    defer index.deinit();
    var scratch: [max_primitive_bytes]u8 = undefined;
    try std.testing.expectError(error.InvalidBlobIndex, index.inflateInto(index.blobs.len, &scratch, .none));
    for (index.blobs, 0..) |blob, i| {
        const decoded = index.inflateInto(i, &scratch, .none) catch continue;
        try std.testing.expectEqual(blob.raw_size, decoded.len);
        try expectBorrowed(if (blob.compression == .raw) input else &scratch, decoded);
    }
}

fn fuzzOsmPrimitives(_: void, s: *Smith) !void {
    var buf: [max_primitive_bytes]u8 = undefined;
    const input = draw(s, &buf, 0x7072_696d);
    var memory: [384 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&memory);
    var primitives: routing.build.pbf.block.Scratch = .{};
    defer primitives.deinit(fixed.allocator());
    const block = primitives.decode(fixed.allocator(), input, .none) catch return;
    visitPrimitives(block, fixed.allocator()) catch {};
}

fn fuzzOsmDense(_: void, s: *Smith) !void {
    var buf: [max_primitive_bytes]u8 = undefined;
    const input = draw(s, &buf, 0x6465_6e73);
    var memory: [384 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&memory);
    var primitives: routing.build.pbf.block.Scratch = .{};
    defer primitives.deinit(fixed.allocator());
    const block = primitives.decode(fixed.allocator(), input, .none) catch return;
    var nodes = block.nodes();
    while (nodes.next() catch return) |node| {
        try std.testing.expect(@abs(node.lon) <= 1_800_000_000 and @abs(node.lat) <= 900_000_000);
        var tags = node.tags;
        while (tags.next() catch return) |tag| {
            try expectBorrowed(input, tag.key);
            try expectBorrowed(input, tag.value);
        }
    }
}

fn visitTags(tags: routing.build.pbf.block.TagIterator) !void {
    var it = tags;
    while (try it.next()) |_| {}
}

fn visitPrimitives(block: routing.build.pbf.block.Block, gpa: std.mem.Allocator) !void {
    const tags = routing.build.tags;
    var tag_scratch: tags.Scratch = .{};
    var strings = tags.names.StringTable.init(gpa);
    defer strings.deinit();
    var nodes = block.nodes();
    while (try nodes.next()) |node| _ = try tags.transformNode(&tag_scratch, node.tags, .none);
    var ways = block.ways();
    while (try ways.next()) |item| {
        var way = item;
        _ = try tags.transformIndexedWay(&tag_scratch, &strings, way.tags, .{}, .none);
        while (try way.refs.next()) |_| {}
    }
    var relations = block.relations();
    var restrictions: routing.build.turn_restrictions.Catalog = .{ .a = gpa, .deadline = .none };
    defer restrictions.deinit();
    while (try relations.next()) |item| {
        var relation = item;
        try visitTags(relation.tags);
        _ = try routing.build.admin_tags.transform(relation.tags, .none);
        try restrictions.add(relation);
        while (try relation.members.next()) |_| {}
    }
    for (restrictions.entries.items) |row| _ = try row.kind();
    for (restrictions.complex.items) |row| {
        _ = try row.kind();
        for (try row.vias(restrictions.via_ways.items)) |via| try std.testing.expect(via != 0);
    }
    for (restrictions.simple_domains.items) |domain| try std.testing.expect(@as(graph.time_domain.TimeDomain, @bitCast(domain)).valid());
}

fn osmPrimitiveSeed(buffer: []u8) ![]const u8 {
    const pbf = routing.build.pbf.schema;
    const none = protobuf.no_deadline;
    var raw: [768]u8 = undefined;
    const data = try pbf.PrimitiveBlock.encode(&raw, .{
        .stringtable = .{ .s = &.{
            "",                              "name",        "A",            "highway", "residential", "maxspeed", "30 mph",                  "name:en",                                "Avenue",
            "type",                          "restriction", "no_left_turn", "from",    "via",         "to",       "restriction:conditional", "only_straight_on @ (Mo-Fr 08:00-19:00)", "restriction:probable",
            "no_left_turn @ probability=75",
        } },
        .primitivegroup = &.{
            .{ .dense = .{ .id = &.{1}, .lat = &.{-2}, .lon = &.{3}, .denseinfo = .{ .changeset = &.{42} }, .keys_vals = &.{ 1, 2, 0 } } },
            .{ .nodes = &.{.{ .id = 2, .lat = 0, .lon = 0, .info = .{ .changeset = 40 } }} },
            .{ .ways = &.{.{ .id = 3, .refs = &.{ 2, -1 }, .keys = &.{ 1, 3, 5, 7 }, .vals = &.{ 2, 4, 6, 8 }, .info = .{ .changeset = 41 } }} },
            .{ .relations = &.{
                .{
                    .id = 4,
                    .info = .{ .changeset = 43 },
                    .keys = &.{ 9, 10 },
                    .vals = &.{ 10, 11 },
                    .roles_sid = &.{ 12, 13, 14 },
                    .memids = &.{ 3, -1, 3 },
                    .types = &.{ 1, 0, 1 },
                },
                .{
                    .id = 5,
                    .keys = &.{ 9, 10 },
                    .vals = &.{ 10, 11 },
                    .roles_sid = &.{ 12, 13, 13, 14 },
                    .memids = &.{ 3, 1, 1, 1 },
                    .types = &.{ 1, 1, 1, 1 },
                },
                .{
                    .id = 6,
                    .keys = &.{ 9, 15 },
                    .vals = &.{ 10, 16 },
                    .roles_sid = &.{ 12, 13, 14 },
                    .memids = &.{ 3, -1, 3 },
                    .types = &.{ 1, 0, 1 },
                },
                .{
                    .id = 7,
                    .keys = &.{ 9, 17 },
                    .vals = &.{ 10, 18 },
                    .roles_sid = &.{ 12, 13, 14 },
                    .memids = &.{ 3, -1, 3 },
                    .types = &.{ 1, 0, 1 },
                },
            } },
        },
    }, none);
    const blob: pbf.Blob.Values = .{ .raw = data };
    const header = try pbf.BlobHeader.encode(buffer[4..], .{
        .type = "OSMData",
        .datasize = @intCast(try pbf.Blob.encodedSize(blob, none)),
    }, none);
    std.mem.writeInt(u32, buffer[0..4], @intCast(header.len), .big);
    const frame = try pbf.Blob.encode(buffer[4 + header.len ..], blob, none);
    return buffer[0 .. 4 + header.len + frame.len];
}

test "fuzz osm-pbf" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const header = "\x00\x00\x00\x0d\x0a\x09OSMHeader\x18\x12\x0a\x10\x22\x0eOsmSchema-V0.6";
    const raw = "\x00\x00\x00\x0b\x0a\x07OSMData\x18\x06\x0a\x04\x0a\x02\x0a\x00";
    const zlib = "\x00\x00\x00\x0b\x0a\x07OSMData\x18\x10\x1a\x0cx\x9c\xe3b\xe2b\x00\x00\x00F\x00\x17\x10\x04";
    const lz4_blob = "\x00\x00\x00\x0b\x0a\x07OSMData\x18\x09\x32\x05\x40\x0a\x02\x0a\x00\x10\x04";
    var primitive_frame: [768]u8 = undefined;
    const framed_primitives = try osmPrimitiveSeed(&primitive_frame);
    const primitive_file = try std.mem.concat(state.allocator(), u8, &.{ header, framed_primitives });
    var ctx: PbfStreamFuzz = .{ .file = try routing.infra.io.File.temporary(".") };
    defer ctx.file.close();
    try std.testing.fuzz(&ctx, fuzzOsmPbf, .{ .corpus = try seeds(state.allocator(), &.{
        "",
        header,
        header ++ raw,
        header ++ zlib,
        header ++ lz4_blob,
        header ++ raw ++ zlib ++ lz4_blob,
        primitive_file,
        pbf_fixtures[0],
        pbf_fixtures[1],
        header ++ "\x00\x01\x00\x00",
    }) });
}

fn unpackSeed(a: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    var index = try routing.build.pbf.file.Index.init(a, bytes, .none);
    defer index.deinit();
    try std.testing.expectEqual(@as(usize, 1), index.blobs.len);
    try std.testing.expect(index.blobs[0].raw_size <= max_primitive_bytes);
    const scratch = try a.alloc(u8, index.inflate_capacity);
    return index.inflateInto(0, scratch, .none);
}

test "fuzz osm-primitives" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const header = "\x00\x00\x00\x0d\x0a\x09OSMHeader\x18\x12\x0a\x10\x22\x0eOsmSchema-V0.6";
    var frame: [768]u8 = undefined;
    const sample = try std.mem.concat(a, u8, &.{ header, try osmPrimitiveSeed(&frame) });
    try std.testing.fuzz({}, fuzzOsmPrimitives, .{ .corpus = try seeds(a, &.{
        "", try unpackSeed(a, sample), try unpackSeed(a, pbf_fixtures[0]), try unpackSeed(a, pbf_fixtures[1]),
    }) });
}

test "fuzz osm-dense" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const block = try unpackSeed(a, pbf_fixtures[0]);
    try std.testing.fuzz({}, fuzzOsmDense, .{ .corpus = try seeds(a, &.{ "", block, block[0 .. block.len - 1] }) });
}

const NodeStoreFuzz = struct {
    file: routing.infra.io.File,
    mutex: routing.infra.io.Mutex = .{},
};

fn fuzzNodeStore(ctx: *NodeStoreFuzz, s: *Smith) !void {
    var buf: [max_input]u8 = undefined;
    const input = draw(s, &buf, 0x6e6f_6465);
    ctx.mutex.lock();
    defer ctx.mutex.unlock();
    const file = ctx.file;
    try file.truncate(input.len);
    try file.pwriteAll(input, 0);
    const nodes = routing.build.node_store;
    const store = nodes.Store.open(file) catch return;
    var cursor: nodes.Cursor = .{};
    for ([_]i64{ 0, 1, 2, -1 }) |id| _ = cursor.lookup(store, id, .none) catch return;
}

test "fuzz node-store" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    var ctx: NodeStoreFuzz = .{ .file = try routing.infra.io.File.temporary(".") };
    defer ctx.file.close();
    // One block with ID 1 at (0, 0) and ID 2 at (+1, -1).
    var record: [76]u8 = @splat(0);
    record[0..8].* = "ZRNODE01".*;
    std.mem.writeInt(u64, record[8..16], 44, .little);
    std.mem.writeInt(u64, record[16..24], 2, .little);
    std.mem.writeInt(u64, record[24..32], 1, .little);
    record[40..44].* = .{ 1, 2, 1, 9 };
    std.mem.writeInt(u64, record[44..52], 0x8000_0000_0000_0001, .little);
    std.mem.writeInt(u64, record[52..60], 0x8000_0000_0000_0002, .little);
    std.mem.writeInt(u64, record[60..68], 32, .little);
    std.mem.writeInt(u32, record[68..72], 12, .little);
    std.mem.writeInt(u16, record[72..74], 2, .little);
    try std.testing.fuzz(&ctx, fuzzNodeStore, .{ .corpus = try seeds(state.allocator(), &.{
        "",
        &record,
        record[0 .. record.len - 1],
    }) });
}

fn fuzzConfig(_: void, s: *Smith) !void {
    var buf: [max_input]u8 = undefined;
    const input = draw(s, &buf, 0x636f_6e66);
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const loaded = routing.infra.config.decode(state.allocator(), input, "", null, null) catch return;
    _ = try loaded.config.httpConfig();
    try std.testing.expect(loaded.config.loki.actions.len != 0);
}

test "fuzz config" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    try std.testing.fuzz({}, fuzzConfig, .{ .corpus = try seeds(state.allocator(), &.{
        "",
        "[]",
        "{}",
        \\{"httpd":{"service":{"listen":"tcp://*:0","timeout_seconds":5}},"loki":{"actions":["height"]}}
        ,
        \\{"service_limits":{"skadi":{"max_shape":18446744073709551616.0,"min_resample":1e100}}}
        ,
    }) });
}

fn fuzzSpeedConfig(_: void, s: *Smith) !void {
    const allocator = std.testing.allocator;
    var buf: [max_input]u8 = undefined;
    const input = draw(s, &buf, 0x7370_6564);
    _ = try routing.build.tags.speed.ferryDuration(input, .none);
    var config = routing.build.speeds.Config.parse(allocator, input, .none) catch return;
    defer config.deinit(allocator);
    const drive: routing.graph.constants.AccessMask = .{ .auto = true };
    const class: routing.graph.class_table.EdgeClass = .{ .access = .{ .forward = @bitCast(drive) } };
    for (0..16) |density| {
        if (config.speed(.{ .country = "US", .state = "PA" }, class, @intCast(density), false)) |speed| {
            try std.testing.expect(speed <= routing.graph.constants.max_assumed_speed);
        }
    }
}

test "fuzz speed-config" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const table =
        \\{"way":[89,73,57,49,40,35,30,null],"link_exiting":[9,10,11,12,13],"link_turning":[15,16,17,18,19],
        \\"roundabout":[21,22,23,24,25,26,27,28],"driveway":29,"alley":30,"parking_aisle":31,"drive-through":32}
    ;
    const good = "[{\"iso3166-1\":\"US\",\"iso3166-2\":\"PA\",\"rural\":" ++ table ++
        ",\"suburban\":" ++ table ++ ",\"urban\":" ++ table ++ "}]";
    const corpus = try seeds(state.allocator(), &.{ "", "[]", "00:01:30", good, good[0 .. good.len - 1] });
    try std.testing.fuzz({}, fuzzSpeedConfig, .{ .corpus = corpus });
}

fn fuzzMotorTags(_: void, s: *Smith) !void {
    var buf: [max_input]u8 = undefined;
    const input = draw(s, &buf, 0x6d6f_746f);
    var scratch: routing.build.tags.Scratch = .{};
    const tags: []const routing.build.osm.Tag = &.{
        .{ .key = "highway", .value = "residential" },
        .{ .key = "maxheight", .value = input },
        .{ .key = "maxheight:forward", .value = input },
        .{ .key = "maxaxles", .value = input },
        .{ .key = "maxweight", .value = input },
        .{ .key = "hazmat", .value = input },
        .{ .key = "hgv", .value = input },
    };
    const way = (try routing.build.tags.transformWay(&scratch, tags, .none)).?;
    for (way.motor_limits.entries()) |entry| try std.testing.expect(entry.valid());
}

test "fuzz motor-tags" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const corpus = try seeds(state.allocator(), &.{
        "",      "3,25",                       "13'6\"",        "3000 l b s",  "5m6feet", "0x1.2p1",
        "1e999", "99999999999999999999999.00", "no;designated", "destination",
    });
    try std.testing.fuzz({}, fuzzMotorTags, .{ .corpus = corpus });
}

const ProtoChild = protobuf.Message(&.{
    .{ .number = 1, .name = "id", .kind = .sint64, .presence = .required },
    .{ .number = 2, .name = "body", .kind = .bytes, .presence = .optional },
});
const ProtoInput = protobuf.Message(&.{
    .{ .number = 1, .name = "child", .kind = .message, .presence = .optional, .message = ProtoChild },
    .{ .number = 2, .name = "title", .kind = .string, .presence = .optional },
    .{ .number = 3, .name = "deltas", .kind = .sint32, .presence = .repeated, .packed_encoding = true },
    .{ .number = 4, .name = "fixed", .kind = .fixed32, .presence = .repeated },
    .{ .number = 5, .name = "children", .kind = .message, .presence = .repeated, .message = ProtoChild },
});

fn expectBorrowed(input: []const u8, field: []const u8) !void {
    const start = @intFromPtr(input.ptr);
    const address = @intFromPtr(field.ptr);
    try std.testing.expect(address >= start and address - start <= input.len);
    try std.testing.expect(field.len <= input.len - (address - start));
}

fn checkProtoChild(input: []const u8, child: ProtoChild.View) !void {
    _ = try child.get("id", protobuf.no_deadline);
    if (try child.get("body", protobuf.no_deadline)) |bytes| try expectBorrowed(input, bytes);
}

pub fn fuzzProtobuf(_: void, s: *Smith) !void {
    var buf: [max_input]u8 = undefined;
    const input = draw(s, &buf, 0x7072_6f74);
    const deadline = protobuf.no_deadline;
    var reader = protobuf.wire.Reader.init(input);
    while (reader.next(deadline) catch return) |field| {
        if (field.value == .length_delimited) try expectBorrowed(input, field.value.length_delimited);
    }
    const message = ProtoInput.decode(input, deadline) catch return;
    if (try message.get("title", deadline)) |title| try expectBorrowed(input, title);
    if (try message.get("child", deadline)) |child| try checkProtoChild(input, child);
    var children = try message.get("children", deadline);
    var count: usize = 0;
    while (try children.next(deadline)) |child| {
        try checkProtoChild(input, child);
        count += 1;
        try std.testing.expect(count <= input.len);
    }
    inline for (.{ "deltas", "fixed" }) |name| {
        var entries = try message.get(name, deadline);
        count = 0;
        while (try entries.next(deadline)) |_| {
            count += 1;
            try std.testing.expect(count <= input.len);
        }
    }
}

const protobuf_seeds = [_][]const u8{
    "",
    "\x0a\x02\x08\x07\x0a\x03\x12\x01A\x12\x02hi\x18\x01\x1a\x03\x00\x80\x01",
    "\x22\x04\x99\x88\x77\x66\x25\x01\x00\x00\x00\x2a\x02\x08\x04",
    "\x3b\x43\x08\x00\x44\x3c\x1a\x00",
    "\x1a\x01\x80",
    "\x12\x01\xff",
    "\x12\xff\xff\xff\xff\xff\xff\xff\xff\xff\x01",
    "\x08\x80\x80\x80\x80\x80\x80\x80\x80\x80\x02",
    "\x3b\x44",
};

test "fuzz protobuf" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.fuzz({}, fuzzProtobuf, .{ .corpus = try seeds(arena_state.allocator(), &protobuf_seeds) });
}

// ---------------------------------------------------------------------------
// request: the first byte picks the action path and whether the document
// comes from the body or a `?json=` query string; the rest is the document.

const paths = [_][]const u8{ "/route", "/height", "/locate", "/sources_to_targets", "/optimized_route", "/isochrone", "/trace_route", "/trace_attributes", "/status", "/expansion", "/centroid", "/tile", "/nope", "/" };

pub fn fuzzRequest(_: void, s: *Smith) !void {
    var buf: [max_input]u8 = undefined;
    const in = draw(s, &buf, 0x7265_7175);
    if (in.len == 0) return;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = if (in[0] & 0x7f == paths.len) "/transit_available" else paths[in[0] % paths.len];
    const doc = in[1..];
    const via_query = in[0] & 0x80 != 0;
    const query: []const request.QueryParam = if (via_query) &.{
        .{ .key = "json", .value = doc },
        .{ .key = "id", .value = "fuzz" },
    } else &.{};
    const body = if (via_query) "" else doc;
    const fast = try request.parseHttp(arena, path, query, body);
    if (fast == .ok) {
        _ = try fast.ok.tripAttributes(fast.ok.action == .trace_attributes, .none);
        _ = try routing.api.exclusions.validate(arena, .{}, fast.ok.exclude_polygons, fast.ok.exclude_locations.len, .none);
        if (fast.ok.costing_options) |options| {
            const base = routing.costing.base;
            var warnings: std.ArrayList(base.Warning) = .empty;
            const key = try std.fmt.allocPrint(arena, "/{s}", .{@tagName(fast.ok.costing)});
            const input = routing.api.json.pointer(options, key) orelse .null;
            const settings: ?base.Options = switch (fast.ok.costing) {
                .transit => blk: {
                    const parsed = try routing.costing.transit.parse(arena, input, &warnings, .none);
                    _ = routing.costing.transit.Profile.init(parsed) catch return;
                    break :blk null;
                },
                .multimodal => blk: {
                    const parsed = try routing.costing.multimodal.parse(arena, options, &warnings, .none);
                    _ = routing.costing.transit.Profile.init(parsed.transit) catch return;
                    break :blk parsed.pedestrian.shared;
                },
                .pedestrian => (try routing.costing.pedestrian.parse(arena, input, &warnings, .none)).shared,
                .bicycle => (try routing.costing.bicycle.parse(arena, input, &warnings, .none)).shared,
                .auto, .bus, .taxi => |mode| (try routing.costing.auto.parse(arena, std.meta.stringToEnum(routing.costing.auto.Mode, @tagName(mode)).?, input, &warnings, .none)).shared,
                .truck => (try routing.costing.truck.parse(arena, input, &warnings, .none)).shared,
                .motorcycle, .motor_scooter => |mode| (try routing.costing.motorcycle.parse(arena, std.meta.stringToEnum(routing.costing.motorcycle.Mode, @tagName(mode)).?, input, &warnings, .none)).shared,
                else => try base.parse(arena, input, .{}, &warnings, .none),
            };
            if (settings) |shared| try std.testing.expect(shared.fixed_speed <= base.fixed_speed_max);
            for (warnings.items) |warning| _ = try warning.description(arena);
        }
    }
    // The /height shape fast path must agree with the general parser.
    if (std.mem.eql(u8, path, "/height")) {
        const reference = try request.parseHttpReference(arena, path, query, body);
        try std.testing.expect(request.resultsEqual(fast, reference));
        try std.testing.expect(request.resultsEqual(try request.parseHttpForHeight(arena, path, query, body), reference));
    }
}

fn fraction(byte: u8) f32 {
    return @as(f32, @floatFromInt(byte)) / 255;
}

fn fuzzMotorCosting(_: void, s: *Smith) !void {
    const auto = routing.costing.auto;
    const motorcycle = routing.costing.motorcycle;
    const truck = routing.costing.truck;
    const base = routing.costing.base;
    const compiled = routing.costing.compiled;
    var raw: [43]u8 = undefined;
    const input = draw(s, &raw, 0x6d6f_746f);
    var bytes: [43]u8 = @splat(0);
    @memcpy(bytes[0..input.len], input);
    try fuzzLinearCosts(&bytes);
    var warnings: std.ArrayList(base.Warning) = .empty;
    defer warnings.deinit(std.testing.allocator);
    const model = bytes[0] % 6;
    const is_truck = model == 3;
    const is_cycle = model >= 4;
    const mode: auto.Mode = @fromBackingInt(@intCast(bytes[0] % 3));
    const cycle_mode: motorcycle.Mode = if (model == 5) .motor_scooter else .motorcycle;
    var auto_options = try auto.parse(std.testing.allocator, mode, .null, &warnings, .none);
    var truck_options = try truck.parse(std.testing.allocator, .null, &warnings, .none);
    var cycle_options = try motorcycle.parse(std.testing.allocator, cycle_mode, .null, &warnings, .none);
    const options = if (is_truck) &truck_options.shared else if (is_cycle) &cycle_options.shared else &auto_options.shared;
    options.fixed_speed = if (bytes[6] & 1 == 0) 0 else bytes[7] % 253;
    options.flags.setPresent(.shortest, bytes[6] & 2 != 0);
    options.flags.setPresent(.ignore_closures, bytes[6] & 4 != 0);
    options.flow.current = bytes[6] & 8 == 0;
    options.floats.set(.use_distance, fraction(bytes[8]));
    options.floats.set(.use_ferry, fraction(bytes[9]));
    options.floats.set(.use_rail_ferry, fraction(bytes[10]));
    options.floats.set(.use_tracks, fraction(bytes[11]));
    options.floats.set(.use_living_streets, fraction(bytes[12]));
    options.floats.set(.service_factor, 0.1 + fraction(bytes[13]) * 99_999.9);
    options.floats.set(.speed_penalty_factor, fraction(bytes[14]));
    options.floats.set(.closure_factor, 1 + fraction(bytes[15]) * 9);
    const uses = [_]graph.constants.Use{ .road, .ferry, .rail_ferry, .alley, .track, .living_street, .service_road, .turn_channel, .ramp };
    const class: graph.class_table.EdgeClass = .{
        .category = .{
            .use = @intCast(@backingInt(uses[bytes[16] % uses.len])),
            .road_class = @truncate(bytes[17]),
            .surface = @truncate(bytes[18]),
            .density = @truncate(bytes[19]),
        },
        .access = .{ .forward = @bitCast(@as(graph.constants.AccessMask, .{
            .auto = bytes[20] & 1 == 0 or mode != .taxi,
            .taxi = true,
            .bus = true,
            .truck = true,
            .motorcycle = bytes[40] & 1 == 0,
            .moped = bytes[40] & 2 == 0,
        })) },
        .flags = .{
            .toll = bytes[20] & 2 != 0,
            .named = bytes[20] & 4 != 0,
            .roundabout = bytes[20] & 8 != 0,
            .truck_route = bytes[20] & 64 != 0,
            .destination_only = bytes[20] & 128 != 0,
        },
    };
    const edge: graph.format.EdgeHot = .{
        .head = 0,
        .geom = .{
            .len_m = std.mem.readInt(u24, bytes[21..24], .little),
            .grade = if (is_cycle) @truncate(bytes[36]) else 6,
            .curvature = if (is_cycle) @truncate(bytes[37]) else 0,
        },
        .cls = .{ .class_id = 0, .local = 0, .opp_local = 0, .cold_checks = 0, .pred_speed = 0 },
        .speed = .{ 0, 0, 0, bytes[39] % 253 },
    };
    const speed: auto.Speed = .{
        .kph = bytes[24] % 253,
        .non_current_kph = bytes[25] % 253,
        .sources = @bitCast(bytes[26] & 0xf),
        .closed = bytes[26] & 16 != 0,
    };
    const min_linear_factor = fraction(bytes[3]);
    const effects: compiled.Effects = .{
        .factor = min_linear_factor + fraction(bytes[27]) * 15,
        .penalty = .{ .cost = fraction(bytes[28]) * 450, .secs = fraction(bytes[23]) * 30 },
    };
    const upper = @max(speed.kph, bytes[28] % 253);
    const node: graph.format.NodeHot = .{ .turn_off = 0, .attr = .{
        .access = 0,
        .type = @truncate(bytes[29]),
        .density = @truncate(bytes[19]),
        .signal = @truncate(bytes[20]),
        .drive_on_left = bytes[20] & 16 != 0,
    } };
    const previous: graph.class_table.EdgeClass = .{
        .category = .{ .use = @intCast(@backingInt(uses[bytes[15] % uses.len])) },
        .flags = .{ .toll = bytes[20] & 32 != 0 },
    };
    const movement: auto.Turn = .{
        .movement = .{ .base_turn = .{ .row = bytes[30] }, .sides = @bitCast(@as(u2, @truncate(bytes[29]))) },
        .degrees = (2 * @as(u16, bytes[31])) % 360,
        .more_than_two_roads = bytes[29] & 4 != 0,
        .measured_speed = bytes[26] & 0xf != 0,
        .internal_turn = @fromBackingInt(@intCast(bytes[28] % 3)),
    };
    var factors: [1]f32 = undefined;
    const turn = if (is_truck) blk: {
        truck_options.use_highways = fraction(bytes[1]);
        truck_options.use_tolls = fraction(bytes[2]);
        truck_options.min_linear_factor = min_linear_factor;
        truck_options.top_speed = @floatFromInt(10 + bytes[4] % 243);
        truck_options.use_truck_route = fraction(bytes[32]);
        truck_options.low_class_penalty = fraction(bytes[33]) * base.max_penalty;
        truck_options.low_class_factor = if (bytes[5] & 1 == 0) 0.1 + fraction(bytes[34]) * 0.9 else 1 + fraction(bytes[34]) * 99_999;
        truck_options.hgv_no_access_penalty = fraction(bytes[35]) * base.max_penalty;
        truck_options.axle_load = fraction(bytes[36]) * 40;
        truck_options.axle_count = 2 + bytes[37] % 19;
        truck_options.hazmat = bytes[38] & 1 != 0;
        for ([_]base.FloatOption{ .height, .width, .length, .weight }, [_]f32{ 10, 10, 50, 100 }, bytes[39..43]) |field, max, byte| {
            truck_options.shared.floats.set(field, fraction(byte) * max);
        }
        const profile = try truck.Profile.init(truck_options);
        const raw_cost = truck.Kernel.rawEdgeCost(&profile, &class, edge, speed, effects);
        if (compiled.compileInto(truck.Model, profile, &.{class}, &factors, .none)) |tables| {
            const cost = truck.Kernel.edgeCost(&profile, &tables, &class, edge, speed, effects);
            try std.testing.expectEqual(raw_cost, cost);
            try std.testing.expect(compiled.costUnits(truck.Kernel.edgeLowerBound(&profile, &tables, edge, upper)) <= cost.cost);
        } else |err| {
            try std.testing.expectEqual(error.InvalidClassFactor, err);
            try std.testing.expect((try truck.Model.classFactor(profile, class)) < 0);
        }
        const limit: graph.cold.access_restriction.Entry = .{
            .value = @as(u64, bytes[41]) * 5,
            .attr = .{ .kind = .maxaxleload, .direction = .both },
        };
        var lighter = profile.vehicle;
        lighter.axle_load *= fraction(bytes[40]);
        if (profile.vehicle.allowed(limit)) try std.testing.expect(lighter.allowed(limit));
        const transition = truck.Kernel.turnCost(&profile, &node, &previous, &class, movement);
        try std.testing.expect(compiled.costUnits(truck.Kernel.turnLowerBound()) <= transition.cost);
        break :blk transition;
    } else if (is_cycle) blk: {
        cycle_options.use_highways = fraction(bytes[1]);
        cycle_options.use_tolls = fraction(bytes[2]);
        cycle_options.min_linear_factor = min_linear_factor;
        cycle_options.top_speed = if (cycle_mode == .motor_scooter) 20 + bytes[4] % 101 else 10 + bytes[4] % 243;
        cycle_options.use_trails = fraction(bytes[5]);
        cycle_options.use_hills = fraction(bytes[32]);
        cycle_options.use_primary = fraction(bytes[33]);
        cycle_options.shared.floats.set(.use_curvature, fraction(bytes[34]));
        cycle_options.may_allow_edges = bytes[35] & 1 != 0;
        const profile = try motorcycle.Model.canonicalize(cycle_options);
        const tables = try compiled.compileInto(motorcycle.Model, profile, &.{class}, &factors, .none);
        const cost = motorcycle.Kernel.edgeCost(&profile, &tables, &class, edge, speed, effects);
        try std.testing.expect(compiled.costUnits(motorcycle.Kernel.edgeLowerBound(&profile, &tables, &class, edge, upper)) <= cost.cost);
        const transition = motorcycle.Kernel.turnCost(&profile, &node, &previous, &class, movement);
        try std.testing.expect(compiled.costUnits(motorcycle.Kernel.turnLowerBound()) <= transition.cost);
        break :blk transition;
    } else blk: {
        auto_options.use_highways = fraction(bytes[1]);
        auto_options.use_tolls = fraction(bytes[2]);
        auto_options.min_linear_factor = min_linear_factor;
        auto_options.top_speed = 10 + bytes[4] % 243;
        auto_options.alley_factor = 0.1 + fraction(bytes[5]) * 99_999.9;
        const profile = try auto.Model.canonicalize(auto_options);
        const tables = try compiled.compileInto(auto.Model, profile, &.{class}, &factors, .none);
        const cost = auto.Kernel.edgeCost(&profile, &tables, &class, edge, speed, effects);
        try std.testing.expect(compiled.costUnits(auto.Kernel.edgeLowerBound(&profile, &tables, &class, edge, upper)) <= cost.cost);
        const transition = auto.Kernel.turnCost(&profile, &node, &previous, &class, movement);
        try std.testing.expect(compiled.costUnits(auto.Kernel.turnLowerBound()) <= transition.cost);
        break :blk transition;
    };
    try std.testing.expect(std.math.isFinite(turn.secs) and turn.secs >= 0);
}

fn fuzzLinearCosts(bytes: []const u8) !void {
    const linear = routing.costing.linear;
    const search = routing.search.search;
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const id: routing.graph.format.EdgeId = @fromBackingInt(0);
    var table: linear.Table = .{};
    // Every endpoint lies on a cell boundary, so this independent sum
    // gives the exact integral even when all three ranges overlap.
    var grid: [16]f64 = @splat(1);
    for (0..3) |i| {
        const start = bytes[i * 3] % 16;
        const stop = bytes[i * 3 + 1] % 16;
        const begin = @min(start, stop);
        const end = @max(start, stop) + 1;
        const units: u16 = 1 + @as(u16, bytes[i * 3 + 2]);
        const factor = if (i == 1) 1 + @as(f64, @floatFromInt(units)) / 64 else @as(f64, @floatFromInt(units)) / 256;
        const range: linear.Range = .{ .begin = @as(f32, @floatFromInt(begin)) / 16, .end = @as(f32, @floatFromInt(end)) / 16, .factor = factor };
        try table.append(a, id, range, false);
        for (grid[begin..end]) |*cell| cell.* += factor - 1;
    }
    try table.finish(.none);
    const begin = @min(bytes[9] % 16, bytes[10] % 16);
    const end = @max(bytes[9] % 16, bytes[10] % 16) + 1;
    const cut: search.Cut = .{ .begin = @as(f32, @floatFromInt(begin)) / 16, .end = @as(f32, @floatFromInt(end)) / 16 };
    const portion = cut.end - cut.begin;
    var total: f64 = 0;
    for (grid[begin..end]) |cell| total += cell;
    const expected = @max(total / @as(f64, @floatFromInt(end - begin)), std.math.floatEps(f64));
    const scale = @as(f64, portion) * expected;
    const priced = try search.priceCut(.{ .cost = 1024, .secs = 64 }, table.get(id), cut, portion, false, .{});
    try std.testing.expectApproxEqRel(@as(f32, @floatCast(1024 * scale)), priced.cost, 1e-6);
    try std.testing.expect(priced.cost >= 1024 * portion * table.floor);
    try std.testing.expect(priced.secs >= 64 * portion * table.floor);
    try std.testing.expect(std.math.isFinite(priced.cost) and std.math.isFinite(priced.secs));
}

test "fuzz motor-costing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const zero: [32]u8 = @splat(0);
    const maximum: [43]u8 = @splat(255);
    var truck_minimum: [43]u8 = @splat(0);
    truck_minimum[0] = 3;
    truck_minimum[17] = 6;
    var scooter: [43]u8 = @splat(0);
    scooter[0] = 5;
    scooter[6] = 1;
    scooter[7] = 252;
    scooter[21] = 1;
    var motorcycle: [43]u8 = @splat(255);
    motorcycle[0] = 4;
    try std.testing.fuzz({}, fuzzMotorCosting, .{ .corpus = try seeds(arena.allocator(), &.{ &zero, &maximum, &truck_minimum, &scooter, &motorcycle }) });
}

const request_seeds = [_][]const u8{
    "\x00{\"costing\":\"auto\",\"linear_cost_factors\":[{\"type\":\"Feature\",\"geometry\":{\"coordinates\":[[0.0009,0],[0.0027,0]]},\"properties\":{\"factor\":0.5,\"allow_types\":[\"all\"]}},{\"shape\":\"???gE\",\"factor\":2}]}",
    "\x00{\"linear_cost_factors\":[{\"shape\":\"???~\",\"factor\":1e1000}]}",
    "\x00{\"linear_cost_factors\":[{\"type\":\"Feature\",\"geometry\":{\"coordinates\":[[]]}}]}",
    "\x07{\"costing\":\"auto\",\"trace\":[{\"lat\":52.09,\"lon\":5.1},{\"lat\":52.0901,\"lon\":5.1001}],\"durations\":[6.75],\"begin_time\":1,\"use_timestamps\":true,\"shape_match\":\"map_snap\",\"best_paths\":2,\"trace_options\":{\"gps_accuracy\":4,\"search_radius\":30},\"format\":\"pbf\"}",
    "\x0e{\"locations\":[{\"lat\":42.08,\"lon\":-71.04,\"radius\":-1},{\"lat\":90,\"lon\":180,\"radius\":2.6}]}",
    "\x8e{\"locations\":[{\"lat\":0,\"lon\":179.99,\"radius\":18446744073709551615},{\"lat\":0,\"lon\":-179.99,\"radius\":\"-2\"}]}",
    "\x00{\"costing\":\"multimodal\",\"costing_options\":{\"pedestrian\":{\"transit_transfer_max_distance\":805},\"transit\":{\"use_bus\":0.3,\"use_rail\":0.6,\"filters\":{\"stops\":{\"action\":\"include\",\"ids\":[\"x\",3,null]},\"operators\":{\"action\":\"exclude\",\"ids\":[\"op\"]}}}}}",
    "\x00{\"costing\":\"transit\",\"costing_options\":{\"transit\":{\"mode_factor\":\"nan\",\"use_transfers\":2,\"wheelchair\":true,\"bicycle\":\"1\"}}}",
    "\x00{\"locations\":[{\"lat\":47.066161,\"lon\":9.569393},{\"lat\":47.115521,\"lon\":9.63313}],\"costing\":\"pedestrian\",\"costing_options\":{\"pedestrian\":{\"walkway_factor\":0.6,\"sidewalk_factor\":1,\"use_tracks\":0.8,\"max_hiking_difficulty\":3}},\"directions_type\":\"none\"}",
    "\x00{\"locations\":[{\"lat\":52.09,\"lon\":5.1,\"type\":\"via\"},{\"lat\":52.1,\"lon\":5.12,\"heading\":90}],\"costing\":\"bicycle\",\"costing_options\":{\"bicycle\":{\"use_roads\":0.2,\"use_hills\":0.4}},\"units\":\"miles\",\"date_time\":{\"type\":1,\"value\":\"2026-11-17T08:00\"}}",
    "\x01{\"shape\":[{\"lat\":47.1,\"lon\":9.5},{\"lat\":47.2,\"lon\":9.6}],\"range\":true,\"height_precision\":2,\"resample_distance\":30}",
    "\x01{\"shape\":[{\"lat\":47.242754,\"lon\":9.574113},{\"lat\":47.244662,\"lon\":9.566932},{\"lon\":9.560015,\"lat\":47.246979},{\"lat\":-0,\"lon\":1.5e2},{\"lat\":47.254214, \"lon\" : 9.548967}],\"range\":false}",
    "\x81{\"encoded_polyline\":\"_p~iF~ps|U_ulLnnqC_mqNvxq`@\",\"shape_format\":\"polyline5\",\"range\":false}",
    "\x08{\"verbose\":true}",
    "\x0b{\"tile\":{\"x\":8424,\"y\":5406,\"z\":14},\"tile_options\":{\"exclude_layers\":[\"nodes\",3]},\"generalize\":4}",
    "\x0b{\"tile\":{\"x\":4294967295,\"y\":-1,\"z\":31}}",
    "\x07{\"shape\":[{\"lat\":52.09,\"lon\":5.1},{\"lat\":52.1,\"lon\":5.12}],\"costing\":\"auto\",\"filters\":{\"action\":\"include\",\"attributes\":[\"edge.tagged_names\",\"node.elapsed_time\",\"unknown\",7]},\"elevation_interval\":12}",
    "\x00{\"locations\":[]}",
    "\x00{\"costing\":\"auto\",\"recostings\":[{\"costing\":\"auto\"},{\"costing\":\"pedestrian\",\"name\":\"slow\",\"walking_speed\":2}]}",
    "\x00{\"costing\":\"auto\",\"recostings\":[{\"costing\":\"auto\"},{\"costing\":\"auto\"}]}",
    "\x00[1,2,3]",
    "\x00{\"locations\":[{\"lat\":\"x\",\"lon\":1e999}],\"costing\":7}",
    "\x00{\"costing\":\"auto\",\"avoid_polygons\":[[],[[1.01,2.01],[1.02,2.02],[1.03,2.03]]],\"exclude_locations\":[{\"lat\":2,\"lon\":1}]}",
    "\x00{\"exclude_polygons\":{\"type\":\"FeatureCollection\",\"features\":[{\"type\":\"Feature\",\"geometry\":{\"type\":\"Polygon\",\"coordinates\":[[[1,2],[3,4],[4,4],[1,2]]]},\"properties\":{\"levels\":[1.0,2.5]}}]}}",
    "\x00{\"exclude_polygons\":[[[179,5],[-179,6],[179,6]]]}",
    "\x82{\"costing\":\"auto\",\"costing_options\":{\"auto\":{\"ignore_closures\":false}},\"locations\":[{\"lat\":2,\"lon\":1,\"search_filter\":{\"exclude_closures\":false}}]}",
};

// ---------------------------------------------------------------------------
// api-message: the first byte picks the action path, the rest is the body of
// a protobuf request.

pub fn fuzzApiMessage(_: void, s: *Smith) !void {
    var buf: [max_input]u8 = undefined;
    const in = draw(s, &buf, 0x6170_696d);
    if (in.len == 0) return;
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const parsed = try request.parseProtobuf(a, paths[in[0] % paths.len], in[1..], .none);
    if (parsed != .ok) return;
    const options = parsed.ok;
    _ = try options.tripAttributes(options.action == .trace_attributes, .none);
    _ = try routing.api.exclusions.validate(a, .{}, options.exclude_polygons, options.exclude_locations.len, .none);
    // The options that go back are the ones that came.
    _ = try routing.api.proto.options.Options.decode(options.pbf_options, protobuf.no_deadline);
}

fn apiMessageSeed(a: std.mem.Allocator, action: u8, options: routing.api.proto.options.Options.Values) ![]const u8 {
    const Api = routing.api.proto.Api;
    const message: Api.Values = .{ .options = options };
    const bytes = try a.alloc(u8, 1 + try Api.encodedSize(message, protobuf.no_deadline));
    bytes[0] = action;
    _ = try Api.encode(bytes[1..], message, protobuf.no_deadline);
    return bytes;
}

test "fuzz api-message" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    try std.testing.fuzz({}, fuzzApiMessage, .{ .corpus = try seeds(a, &.{
        "\x00",
        "\x00\x0a\x02\x72",
        try apiMessageSeed(a, 0, .{
            .units = .miles,
            .format = .pbf,
            .costing_type = .auto_,
            .date_time_type = .depart_at,
            .date_time = "2026-12-28T08:00",
            .filter_action = .include,
            .filter_attributes = &.{"edge.names"},
            .locations = &.{ .{ .ll = .{ .lat = 52, .lng = 5 }, .heading = 90 }, .{ .ll = .{ .lat = 52.1, .lng = 5.1 }, .search_filter = .{ .max_road_class = .kPrimary } } },
            .costings = &.{.{ .key = 10, .value = .{ .type = .auto_, .options = .{ .use_tolls = 0, .hierarchy_limits = &.{.{ .key = 1, .value = .{ .max_up_transitions = 8 } }} } } }},
            .pbf_field_selector = .{ .options = true },
        }),
        try apiMessageSeed(a, 6, .{
            .costing_type = .pedestrian,
            .shape = &.{ .{ .ll = .{ .lat = 1, .lng = 2 } }, .{ .ll = .{ .lat = 1, .lng = 3 }, .time = 5 } },
            .exclude_polygons = &.{.{ .coords = &.{ .{ .lng = 1, .lat = 2 }, .{ .lng = 3, .lat = 4 } } }},
            .exclude_levels = &.{.{ .levels = &.{1.5} }},
            .cost_factor_lines = &.{.{ .shape = &.{.{ .ll = .{ .lng = 1, .lat = 2 } }}, .cost_factor = 0.5, .allow_types = 1 }},
            .recostings = &.{.{ .type = .truck, .name = "slow", .options = .{ .height = 4 } }},
        }),
        try apiMessageSeed(a, 5, .{ .contours = &.{.{ .time = std.math.inf(f32), .color = "ff0000" }}, .denoise = 0.5 }),
        try apiMessageSeed(a, 11, .{ .tile_xyz = .{ .x = 1, .y = 1, .z = 2 }, .tile_options = .{ .exclude_layers = &.{"nodes"} } }),
    }) });
}

test "fuzz request" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.fuzz({}, fuzzRequest, .{ .corpus = try seeds(arena_state.allocator(), &request_seeds) });
}

// ---------------------------------------------------------------------------
// http: the whole input is a request head; when it parses, its target is
// split into path and query and percent-decoded as the server does.

pub fn fuzzHttp(_: void, s: *Smith) !void {
    var buf: [max_input]u8 = undefined;
    const in = draw(s, &buf, 0x6874_7470);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = (http.parseHead(in, 16 * 1024, 1 << 20) catch return) orelse return;
    // Every slice the parser hands out lies inside the input.
    try std.testing.expect(head.head_len <= in.len);
    try std.testing.expect(head.headers_start <= head.head_len);
    const t0 = @intFromPtr(head.target.ptr) - @intFromPtr(in.ptr);
    try std.testing.expect(t0 + head.target.len <= head.head_len);
    try std.testing.expect(head.content_length <= 1 << 20);
    const q = std.mem.indexOfScalar(u8, head.target, '?');
    const path = try http.urlDecode(arena, if (q) |i| head.target[0..i] else head.target);
    try std.testing.expect(path.len <= head.target.len);
    if (q) |i| {
        for (try http.parseQuery(arena, head.target[i + 1 ..])) |p| {
            try std.testing.expect(p.key.len + p.value.len <= head.target.len);
        }
    }
}

const http_seeds = [_][]const u8{
    "POST /route HTTP/1.1\r\nHost: 127.0.0.1:8002\r\nContent-Type: application/json\r\nContent-Length: 14\r\n\r\n{\"range\":true}",
    "GET /height?json=%7B%22shape%22%3A%5B%5D%7D&id=a+b HTTP/1.1\r\nHost: h\r\nConnection: keep-alive\r\n\r\n",
    "GET /status HTTP/1.0\r\n\r\n",
    "POST /route HTTP/1.1\r\nExpect: 100-continue\r\nTransfer-Encoding: chunked\r\n\r\n",
    "GET /%zz%4?=%&&==%2 HTTP/1.1\r\nContent-Length: 99999999999999999999999\r\n\r\n",
    "GET  HTTP/1.1\r\n\r\n",
};

test "fuzz http" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.fuzz({}, fuzzHttp, .{ .corpus = try seeds(arena_state.allocator(), &http_seeds) });
}

// ---------------------------------------------------------------------------
// photon: the input is the query string of a search. What is accepted is
// within the limits that the geocoder relies on.

pub fn fuzzPhoton(_: void, s: *Smith) !void {
    const photon = routing.api.photon;
    var buf: [max_input]u8 = undefined;
    const in = draw(s, &buf, 0x7068_6f74);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const req: http.Request = .{ .method = .GET, .target = "/photon/api", .path = "/photon/api", .query = try http.parseQuery(arena, in), .headers = &.{}, .body = "", .keep_alive = false };
    var params: photon.Params = .{};
    if (try photon.read(arena, &req, &params)) |refused| {
        try std.testing.expect(refused.status == 400 and refused.message.len != 0);
        return;
    }
    if (params.limit) |limit| try std.testing.expect(limit >= 1 and limit <= photon.max_limit);
    if (params.lat) |lat| try std.testing.expect(lat >= -90 and lat <= 90);
    if (params.lon) |lon| try std.testing.expect(lon >= -180 and lon <= 180);
    if (params.bbox) |box| try std.testing.expect(box.valid());
    try std.testing.expect(params.radius >= 0 and params.radius <= photon.max_radius_km);
    try std.testing.expect(params.location_bias_scale >= 0 and params.location_bias_scale <= 1);
    try std.testing.expect(params.zoom >= 0 and params.zoom <= 30);
    try std.testing.expect(params.lang.len < 64);
    for (params.rules.countries) |country| try std.testing.expectEqual(2, country.len);
    for ([_][]const []const routing.geocode.place.Tag{ params.rules.wanted, params.rules.unwanted }) |groups| for (groups) |group| {
        try std.testing.expect(group.len != 0);
        for (group) |tag| try std.testing.expect(tag.key.len != 0 or tag.value.len != 0);
    };
}

const photon_seeds = [_][]const u8{
    "q=berlin&lat=52.52&lon=13.4&zoom=12&location_bias_scale=0.1&limit=5&lang=de",
    "q=museum&osm_tag=tourism:museum&osm_tag=!key:value&osm_tag=:!wind&osm_tag=:x&osm_tag=!y",
    "bbox=9.5,51.5,11.5,53.5&layer=city&layer=house&countrycode=DE&dedupe=0",
    "include=osm.tourism.museum,osm.shop&exclude=osm.amenity&radius=5000",
    "limit=99999999999999999999&lat=nan&lon=inf&bbox=,,,",
};

test "fuzz photon" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.fuzz({}, fuzzPhoton, .{ .corpus = try seeds(arena_state.allocator(), &photon_seeds) });
}

// ---------------------------------------------------------------------------
// nominatim: the input is the query string of a search, as for photon.

pub fn fuzzNominatim(_: void, s: *Smith) !void {
    const nominatim = routing.api.nominatim;
    var buf: [max_input]u8 = undefined;
    const in = draw(s, &buf, 0x6e6f_6d69);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const req: http.Request = .{ .method = .GET, .target = "/nominatim/search", .path = "/nominatim/search", .query = try http.parseQuery(arena, in), .headers = &.{}, .body = "", .keep_alive = false };
    var params: nominatim.Params = .{};
    if (try nominatim.read(arena, &req, &params)) |refused| {
        try std.testing.expect(refused.status == 400 and refused.message.len != 0);
        return;
    }
    try std.testing.expect(params.limit >= 1 and params.limit <= nominatim.max_limit);
    if (params.lat) |lat| try std.testing.expect(lat >= -90 and lat <= 90);
    if (params.lon) |lon| try std.testing.expect(lon >= -180 and lon <= 180);
    if (params.viewbox) |box| try std.testing.expect(box.valid());
    try std.testing.expect(params.zoom <= 18);
    try std.testing.expect(params.language.len < 64);
    try std.testing.expect(params.objects.len <= nominatim.max_objects);
    for (params.objects) |object| try std.testing.expect(object.id >= 0);
    for (params.rules.countries) |country| try std.testing.expectEqual(2, country.len);
    switch (try nominatim.wantedBy(arena, &params)) {
        .refused => |refused| try std.testing.expect(refused.status == 400),
        .text => |text| switch (text) {
            .free => |free| try std.testing.expect(free.len != 0),
            .structured => |fields| try std.testing.expect(fields.byteCount() != 0),
        },
        .all => try std.testing.expect(params.bounded and params.viewbox != null),
    }
}

const nominatim_seeds = [_][]const u8{
    "q=135+pilkington+avenue,+birmingham&format=geojson&addressdetails=1&limit=3&accept-language=en-GB,de;q=0.5",
    "street=135+pilkington+avenue&city=birmingham&county=west+midlands&state=england&country=uk&postalcode=B72+1LH",
    "q=%5Bpub%5D&viewbox=-1.9,52.4,-1.7,52.6&bounded=1&layer=poi,natural&countrycodes=gb,de&dedupe=0",
    "osm_ids=R146656,W104393803,N240109189&exclude_place_ids=125279639,N107775&featureType=settlement",
    "lat=52.5487429714954&lon=-1.81602098644987&zoom=18&format=jsonv2",
    "limit=99999999999999999999&lat=nan&lon=inf&viewbox=,,,&zoom=-1&osm_ids=N&street=,+",
};

test "fuzz nominatim" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.fuzz({}, fuzzNominatim, .{ .corpus = try seeds(arena_state.allocator(), &nominatim_seeds) });
}

// ---------------------------------------------------------------------------
// polyline: the first byte picks the decoder (polyline at 5, 6 or 7 digits,
// or varint), the rest is the encoded line. A decoded line re-encodes and
// decodes back to the same points.

pub fn fuzzPolyline(_: void, s: *Smith) !void {
    var buf: [max_input]u8 = undefined;
    const in = draw(s, &buf, 0x706f_6c79);
    if (in.len == 0) return;
    const gpa = std.testing.allocator;
    switch (in[0] % 5) {
        0 => try roundTrip(.polyline, 5, gpa, in[1..]),
        1 => try roundTrip(.polyline, 6, gpa, in[1..]),
        2 => try roundTrip(.polyline, 7, gpa, in[1..]),
        3 => try roundTrip(.varint, 6, gpa, in[1..]),
        else => {
            var d = polyline.IntDecoder(i32).init(in[1..]);
            var n: usize = 0;
            while (d.next() catch null) |_| n += 1;
            try std.testing.expect(n <= in.len);
        },
    }
}

fn roundTrip(comptime format: polyline.Format, comptime digits: u8, gpa: std.mem.Allocator, bytes: []const u8) !void {
    const pts = polyline.decodeAlloc(gpa, format, digits, bytes) catch return;
    defer gpa.free(pts);
    // Every point takes at least two bytes (two varints).
    try std.testing.expect(pts.len * 2 <= bytes.len);
    const encoded = polyline.encodeAlloc(gpa, format, digits, pts) catch return;
    defer gpa.free(encoded);
    const again = try polyline.decodeAlloc(gpa, format, digits, encoded);
    defer gpa.free(again);
    try std.testing.expectEqual(pts.len, again.len);
    const eps = 1.0 / polyline.factor(digits);
    for (pts, again) |p, q| {
        try std.testing.expect(@abs(p.lat - q.lat) <= eps and @abs(p.lng - q.lng) <= eps);
    }
}

const polyline_seeds = [_][]const u8{
    "\x00_p~iF~ps|U_ulLnnqC_mqNvxq`@",
    "\x01{c`|yAqfqoQhAz@",
    "\x02??",
    "\x03\x80\x01\x02\xff\xff\xff\xff\x0f\x01",
    "\x04\x02\x04\x06\x81\x80\x80\x80\x80\x01",
    "\x00~~~~~~~~",
    "\x01@",
};

test "fuzz polyline" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.fuzz({}, fuzzPolyline, .{ .corpus = try seeds(arena_state.allocator(), &polyline_seeds) });
}

// ---------------------------------------------------------------------------
// lz4: the first byte picks the mode and the output size; the rest is the
// compressed input (block or frame), or plain data for a compress round trip.

pub fn fuzzLz4(_: void, s: *Smith) !void {
    var buf: [max_input]u8 = undefined;
    const in = draw(s, &buf, 0x6c7a_3421);
    if (in.len == 0) return;
    const gpa = std.testing.allocator;
    const data = in[1..];
    // Output sizes from tiny (to hit every bound check) to generous.
    const sizes = [_]usize{ 0, 1, 7, 15, 64, 4096, 1 << 18 };
    const dst = try gpa.alloc(u8, sizes[(in[0] >> 2) % sizes.len]);
    defer gpa.free(dst);
    switch (in[0] & 3) {
        0 => {
            const out = lz4.decompressBlock(data, dst) catch return;
            try std.testing.expect(out.len <= dst.len);
        },
        1 => {
            const r = lz4.decompressFrames(data, dst) catch return;
            try std.testing.expect(r.written <= dst.len and r.consumed <= data.len);
        },
        2 => {
            const out = lz4.decompressAlloc(gpa, data, 1 << 20) catch return;
            defer gpa.free(out);
            try std.testing.expect(out.len <= 1 << 20);
        },
        else => {
            const packed_bytes = try lz4.compressAlloc(gpa, data, .{});
            defer gpa.free(packed_bytes);
            const back = try lz4.decompressAlloc(gpa, packed_bytes, data.len + 1);
            defer gpa.free(back);
            try std.testing.expectEqualSlices(u8, data, back);
        },
    }
}

fn lz4Seeds(gpa: std.mem.Allocator) ![]const []const u8 {
    const samples = [_][]const u8{
        "Valhalla tiles, polylines and elevation rows compress well when they repeat: repeat repeat repeat repeat.",
        &@as([300]u8, @splat(0)),
        "{\"height\":[512,513,514,515,516,517,518,519,520]}",
    };
    var list: std.ArrayList([]const u8) = .empty;
    for (samples) |sample| {
        const frame = try lz4.compressAlloc(gpa, sample, .{});
        // Frame decoders on a real frame (several output sizes).
        for ([_]u8{ 0x01, 0x15, 0x19 }) |mode| try list.append(gpa, try seed(gpa, try std.mem.concat(gpa, u8, &.{ &.{mode}, frame })));
        // The same bytes as plain data for the round trip.
        try list.append(gpa, try seed(gpa, try std.mem.concat(gpa, u8, &.{ &.{0x03}, sample })));
        // A raw block: the frame's first block, after the 7-byte header and 4-byte size.
        if (frame.len > 15) {
            const block_len = std.mem.readInt(u32, frame[7..11], .little) & 0x7fff_ffff;
            if (11 + block_len <= frame.len) try list.append(gpa, try seed(gpa, try std.mem.concat(gpa, u8, &.{ &.{0x18}, frame[11 .. 11 + block_len] })));
        }
    }
    try list.append(gpa, try seed(gpa, "\x00\xff\xff\xff\xff\x00"));
    try list.append(gpa, try seed(gpa, "\x01\x04\x22\x4d\x18\x64\x40\xa7"));
    return list.items;
}

test "fuzz lz4" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.fuzz({}, fuzzLz4, .{ .corpus = try lz4Seeds(arena_state.allocator()) });
}

// ---------------------------------------------------------------------------
// dem: the packed elevation block decoder on arbitrary payloads, at the
// first byte's block size and predictor. The vector decoder fails exactly
// where the scalar reference does and otherwise yields the same posts; so does
// the sampler's lazy decoder, asked for posts in an order drawn from the
// input; and a block that decodes re-encodes to a payload that decodes to the
// same posts.

pub fn fuzzDem(_: void, s: *Smith) !void {
    var buf: [max_input]u8 = undefined;
    const in = draw(s, &buf, 0x6465_6d21);
    if (in.len == 0) return;
    const sizes = [_]usize{ 64, 17, 1, 5 };
    const w = sizes[in[0] & 3];
    const h = sizes[(in[0] >> 2) & 3];
    const kind: dem.BlockKind = @fromBackingInt(@intCast((in[0] >> 4) & 3));
    var posts: [dem.block_dim * dem.block_dim]i16 = undefined;
    var want: [dem.block_dim * dem.block_dim]i16 = undefined;
    const want_ok = switch (kind) {
        .med => if (dem.decodeBlockScalar(.med, in[1..], w, h, &want)) |_| true else |_| false,
        .plane => if (dem.decodeBlockScalar(.plane, in[1..], w, h, &want)) |_| true else |_| false,
        else => false,
    };
    // The sampler's lazy decoder, asked for posts in an order drawn from the
    // input, then for the whole block: the same posts, or all no data.
    var lazy_posts: [dem.block_dim * dem.block_dim]i16 = undefined;
    var lazy: dem.LazyBlock = undefined;
    lazy.begin(kind, in[1..], w, h, &lazy_posts);
    var pick: usize = @truncate(std.hash.Wyhash.hash(0, in));
    for (0..6) |_| {
        pick = pick *% 1103515245 +% 12345;
        const row = (pick >> 8) % h;
        const col = (pick >> 20) % w;
        if (!lazy.done(row, col)) lazy.extend(kind, in[1..], w, h, row, col, &lazy_posts);
        try std.testing.expect(lazy.done(row, col));
    }
    if (!lazy.done(h - 1, w - 1)) lazy.extend(kind, in[1..], w, h, h - 1, w - 1, &lazy_posts);
    if (want_ok) {
        try std.testing.expectEqualSlices(i16, want[0 .. w * h], lazy_posts[0 .. w * h]);
    } else for (lazy_posts[0 .. w * h]) |v| try std.testing.expectEqual(std.math.minInt(i16), v);

    dem.decodeBlock(kind, in[1..], w, h, &posts) catch {
        try std.testing.expect(!want_ok);
        return;
    };
    try std.testing.expect(want_ok);
    try std.testing.expectEqualSlices(i16, want[0 .. w * h], posts[0 .. w * h]);
    var out: [dem.max_block_payload]u8 = undefined;
    const len = dem.encodeBlock(.med, posts[0 .. w * h], w, h, &out);
    var back: [dem.block_dim * dem.block_dim]i16 = undefined;
    try dem.decodeBlockWith(.med, out[0..len], w, h, &back);
    try std.testing.expectEqualSlices(i16, posts[0 .. w * h], back[0 .. w * h]);
}

fn demSeeds(gpa: std.mem.Allocator) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var posts: [dem.block_dim * dem.block_dim]i16 = undefined;
    for (&posts, 0..) |*p, i| p.* = @intCast(@as(i32, @intCast(i % 64)) * 3 + @as(i32, @intCast(i / 64)) * 2 + 400 + @as(i32, @intCast(i % 7)));
    var out: [dem.max_block_payload]u8 = undefined;
    const med = dem.encodeBlock(.med, &posts, 64, 64, &out);
    try list.append(gpa, try seed(gpa, try std.mem.concat(gpa, u8, &.{ &.{0x10}, out[0..med] })));
    const plane = dem.encodeBlock(.plane, &posts, 64, 64, &out);
    try list.append(gpa, try seed(gpa, try std.mem.concat(gpa, u8, &.{ &.{0x20}, out[0..plane] })));
    const small = dem.encodeBlock(.med, posts[0 .. 17 * 17], 17, 17, &out);
    try list.append(gpa, try seed(gpa, try std.mem.concat(gpa, u8, &.{ &.{0x15}, out[0..small] })));
    try list.append(gpa, try seed(gpa, "\x10\xff\xff\xff"));
    return list.items;
}

test "fuzz dem" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.fuzz({}, fuzzDem, .{ .corpus = try demSeeds(arena_state.allocator()) });
}

test {
    _ = @import("fuzz/regressions.zig");
}

fn fuzzRangeManifest(_: void, s: *Smith) !void {
    var buf: [max_input]u8 = undefined;
    const bytes = draw(s, &buf, 0x7261_6e67);
    const manifest = graph.range_manifest.Manifest.parse(bytes, .none) catch return;
    for (graph_kinds) |kind| {
        const section = manifest.sections.get(kind) orelse continue;
        try std.testing.expect(section.extent(section.extents.len) == null);
        const first = section.extent(0).?;
        const last = section.extent(section.extents.len - 1).?;
        try std.testing.expectEqual(@as(usize, 0), first.offset);
        try std.testing.expect(last.len > 0 and last.len <= graph.range_manifest.extent_size);
        try std.testing.expectEqual(section.size, last.offset + last.len);
    }
}

test "fuzz range-manifest" {
    var running: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer running.deinit();
    const good = @embedFile("fuzz/seeds/range-manifest.bin");
    const corpus = try seeds(running.allocator(), &.{ good, good[0..32], "" });
    try std.testing.fuzz({}, fuzzRangeManifest, .{ .corpus = corpus });
}

fn fuzzRangeResponse(_: void, s: *Smith) !void {
    var buf: [max_input]u8 = undefined;
    const raw = draw(s, &buf, 0x6874_7472);
    const head = graph.range_http.parseHead(raw, 0, 65_568, 65_536) catch return;
    try std.testing.expectEqual(std.http.Status.partial_content, head.status);
    try std.testing.expectEqual(std.http.ContentEncoding.identity, head.content_encoding);
}

fn fuzzDownload(_: void, s: *Smith) !void {
    const download = routing.build.download;
    const Wire = struct {
        left: []const u8,

        pub fn read(self: *@This(), out: []u8) !usize {
            const count = @min(self.left.len, out.len, 700);
            @memcpy(out[0..count], self.left[0..count]);
            self.left = self.left[count..];
            return count;
        }
    };
    const Sink = struct {
        size: u64 = 0,

        pub fn write(self: *@This(), bytes: []const u8) !void {
            self.size += bytes.len;
        }
    };
    var buf: [max_input]u8 = undefined;
    const raw = draw(s, &buf, 0x646f_776e);
    if (download.Digest.parse(raw)) |digest| {
        try std.testing.expect(digest.slice().len == 16 or digest.slice().len == 32);
    } else |_| {}
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var wire: Wire = .{ .left = raw };
    var sink: Sink = .{};
    var answer: download.Answer(*Sink) = .{ .a = arena.allocator(), .max_bytes = 4096, .sink = &sink };
    answer.receive(&wire) catch {};
    try std.testing.expect(sink.size <= 4096);
}

test "fuzz download" {
    var running: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer running.deinit();
    const corpus = try seeds(running.allocator(), &.{
        "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabc",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n",
        "HTTP/1.1 302 Found\r\nLocation: /dated\r\n\r\n",
        "900150983cd24fb0d6963f7d28e17f72  town.osm.pbf\n",
        "",
    });
    try std.testing.fuzz({}, fuzzDownload, .{ .corpus = corpus });
}

test "fuzz http-range" {
    var running: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer running.deinit();
    const good = "HTTP/1.1 206 Partial Content\r\nContent-Length: 65536\r\nContent-Range: bytes 0-65535/65568\r\n\r\n";
    const chunked = "HTTP/1.1 206 Partial Content\r\nTransfer-Encoding: chunked\r\nContent-Range: bytes 0-65535/65568\r\n\r\n";
    const corpus = try seeds(running.allocator(), &.{ good, chunked, "" });
    try std.testing.fuzz({}, fuzzRangeResponse, .{ .corpus = corpus });
}

fn fuzzUsageDirectory(_: void, s: *Smith) !void {
    const directory = routing.build.node_store.usage_directory;
    var buf: [max_input]u8 = undefined;
    const bytes = draw(s, &buf, 0x7573_6167);
    var reader = directory.DirectoryReader.init(bytes) catch return;
    const branches = reader.remaining;
    var count: usize = 0;
    var branch: directory.Branch = undefined;
    while (reader.next(&branch) catch return) count += 1;
    try std.testing.expectEqual(branches, count);
}

test "fuzz usage-directory" {
    var running: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer running.deinit();
    const good = "ZRUDIR01\x02\x00\x00\x00\x00\x00\x00\x00" ++
        "\x01\x01\x02" ++ "\x02\x80\x01\x01\x7e\x82\x01";
    const corpus = try seeds(running.allocator(), &.{ good, good[0..16], "" });
    try std.testing.fuzz({}, fuzzUsageDirectory, .{ .corpus = corpus });
}
