const std = @import("std");
const routing = @import("routing");
const gurka = @import("gurka.zig");
const io = routing.infra.io;
const geocode = routing.geocode;

fn node(id: i64, longitude: f64, latitude: f64, tags: gurka.Tags) gurka.OsmNode {
    return .{ .id = id, .label = "", .location = .init(longitude, latitude), .tags = tags };
}

fn way(id: i64, refs: []const i64, tags: gurka.Tags) gurka.OsmWay {
    return .{ .id = id, .label = "", .refs = refs, .tags = tags };
}

test "geocode bundle keeps multilingual labels and merges streets by municipality" {
    const testing = std.testing;
    const a = testing.allocator;
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    const source = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/source.osm.pbf", .{temp.sub_path});
    defer a.free(source);
    const admin_source = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/admins.osm.pbf", .{temp.sub_path});
    defer a.free(admin_source);
    const output = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/geocode", .{temp.sub_path});
    defer a.free(output);
    const primary: gurka.Tag = .{ .key = "name", .value = "Main Street" };
    const highway: gurka.Tag = .{ .key = "highway", .value = "residential" };
    const boundary: gurka.Tag = .{ .key = "boundary", .value = "administrative" };
    const dataset: gurka.Dataset = .{
        .nodes = &.{
            node(1, -1, -1, &.{}), node(2, 8, -1, &.{}), node(3, 8, 5, &.{}),                                        node(4, -1, 5, &.{}),
            node(5, 0, 0, &.{}),   node(6, 3, 0, &.{}),  node(7, 3, 4, &.{}),                                        node(8, 0, 4, &.{}),
            node(9, 7, 0, &.{}),   node(10, 7, 4, &.{}),
            node(11, 1, 1, &.{
                .{ .key = "place", .value = "town" },
                .{ .key = "name", .value = "West" },
                .{ .key = "name:fr", .value = "Ouest" },
                .{ .key = "population", .value = "1023" },
            }),
            node(12, 2, 1, &.{
                .{ .key = "addr:housenumber", .value = "10a" },
                .{ .key = "addr:street", .value = "Main Street" },
                .{ .key = "addr:postcode", .value = "1234" },
            }),
            node(13, 2, 2, &.{}),  node(14, 4, 1, &.{}), node(15, 5, 1, &.{}),                                       node(16, 1, 2, &.{}),
            node(17, 1, 3, &.{}),  node(18, 2, 3, &.{}), node(19, 9, 2, &.{.{ .key = "place", .value = "hamlet" }}),
        },
        .ways = &.{
            way(101, &.{ 1, 2, 3, 4, 1 }, &.{}),
            way(102, &.{ 5, 6, 7, 8, 5 }, &.{}),
            way(103, &.{ 6, 9, 10, 7, 6 }, &.{}),
            way(104, &.{ 11, 12 }, &.{ primary, highway }),
            way(105, &.{ 12, 13 }, &.{ primary, highway, .{ .key = "name:fr", .value = "Rue Principale" } }),
            way(106, &.{ 14, 15 }, &.{ primary, highway }),
            way(107, &.{ 16, 13, 18, 17, 16 }, &.{}),
        },
        .relations = &.{
            .{
                .id = 201,
                .members = &.{.{ .kind = .way, .id = 101, .role = "outer" }},
                .tags = &.{ boundary, .{ .key = "admin_level", .value = "2" }, .{ .key = "name", .value = "Land" } },
            },
            .{
                .id = 202,
                .members = &.{.{ .kind = .way, .id = 102, .role = "outer" }},
                .tags = &.{ boundary, .{ .key = "admin_level", .value = "8" }, .{ .key = "name", .value = "West" }, .{ .key = "name:fr", .value = "Ouest" } },
            },
            .{
                .id = 203,
                .members = &.{.{ .kind = .way, .id = 103, .role = "outer" }},
                .tags = &.{ boundary, .{ .key = "admin_level", .value = "8" }, .{ .key = "name", .value = "East" } },
            },
            .{
                .id = 204,
                .members = &.{
                    .{ .kind = .way, .id = 107, .role = "outer" },
                    .{ .kind = .relation, .id = 205, .role = "" },
                },
                .tags = &.{},
            },
            .{
                .id = 205,
                .members = &.{.{ .kind = .relation, .id = 204, .role = "" }},
                .tags = &.{
                    .{ .key = "type", .value = "multipolygon" },
                    .{ .key = "amenity", .value = "school" },
                    .{ .key = "name", .value = "Primary School" },
                    .{ .key = "addr:housename", .value = "The Schoolhouse" },
                },
            },
        },
    };
    const primary_extract: gurka.Dataset = .{
        .nodes = dataset.nodes,
        .ways = dataset.ways,
        .relations = &.{ dataset.relations[0], dataset.relations[1], dataset.relations[3], dataset.relations[4] },
    };
    const admin_extract: gurka.Dataset = .{
        .nodes = dataset.nodes,
        .ways = dataset.ways[2..3],
        .relations = dataset.relations[2..3],
    };
    try primary_extract.writePbf(a, source);
    try admin_extract.writePbf(a, admin_source);
    const options: geocode.extract.Options = .{ .workers = 2, .admin_sources = &.{admin_source} };
    try testing.expectError(error.DeadlineExceeded, geocode.extract.build(a, source, output, options, .fromNow(0)));
    const report = try geocode.extract.build(a, source, output, options, .none);
    try testing.expectEqual(geocode.extract.Counts{ .places = 2, .street_ways = 3, .addresses = 2, .pois = 1 }, report.tagged);
    try testing.expectEqual(report.tagged, report.located);
    try testing.expectEqual(2, report.streets);
    try testing.expectEqual(6, report.country_and_city);
    try testing.expectEqualStrings(geocode.model.attribution, report.attribution);
    var opened = try geocode.bundle.Bundle.open(output, .none);
    defer opened.close();
    const data = opened.data;
    try testing.expectEqual(3, data.admins.len);
    try testing.expectEqual(201, (try data.admin(data.admins[1].parent)).?.osm_id);
    try testing.expectEqual(1023, data.places[0].population);
    try testing.expectEqual(.unknown, data.places[1].record.hierarchy.country);
    try testing.expectEqual(.unknown, data.places[1].record.hierarchy.city);
    const place_names = try data.places[0].record.names.get(data.names);
    try testing.expectEqualStrings("fr", try place_names[1].language.get(data.text));
    try testing.expectEqualStrings("Ouest", try place_names[1].text.get(data.text));
    try testing.expectEqualSlices(i64, &.{ 104, 105 }, try data.streets[0].ways.get(data.street_ways));
    try testing.expectEqualSlices(i64, &.{106}, try data.streets[1].ways.get(data.street_ways));
    const street_names = try data.streets[0].record.names.get(data.names);
    try testing.expectEqual(2, street_names.len);
    try testing.expectEqualStrings("Rue Principale", try street_names[1].text.get(data.text));
    try testing.expectEqualStrings("1234", try data.addresses[0].record.hierarchy.postcode.get(data.text));
    try testing.expectEqualStrings("The Schoolhouse", try data.addresses[1].house_name.get(data.text));
    try testing.expectEqualStrings("school", try data.pois[0].kind.get(data.text));

    const dir = try io.Directory.open(output);
    defer dir.close();
    _ = try geocode.index_build.build(a, output, 1, .none);
    var serial = try geocode.index.Index.open(dir, opened.uuid, .none);
    defer serial.close();
    const built = try geocode.index_build.build(a, output, 2, .none);
    try testing.expectEqual(2, built.workers);
    var parallel = try geocode.index.Index.open(dir, opened.uuid, .none);
    defer parallel.close();
    try testing.expectEqualSlices(u8, serial.mapping.bytes, parallel.mapping.bytes);
    var index_scratch: [64]u8 = undefined;
    var streets = try parallel.view.prefix(.street, "ma", &index_scratch, .none);
    const main = (try streets.next(.none)).?;
    try testing.expectEqualStrings("main", main.text);
    try testing.expectEqual(3, main.list.count);
    var posted = main.list.iterator();
    for ([_]geocode.index.Document{
        .{ .kind = .street, .row = 0 },
        .{ .kind = .street, .row = 1 },
        .{ .kind = .address, .row = 0 },
    }) |expected| {
        const id = (try posted.next()).?;
        try testing.expectEqual(expected, parallel.view.header.records.document(id).?);
    }
    var postal = try parallel.view.prefix(.postcode, "123", &index_scratch, .none);
    try testing.expectEqualStrings("1234", (try postal.next(.none)).?.text);
    var house_number = try parallel.view.prefix(.house_number, "10", &index_scratch, .none);
    try testing.expectEqualStrings("10a", (try house_number.next(.none)).?.text);

    const query = geocode.query;
    var engine = try query.Engine.open(a, output, .none);
    defer engine.close();
    var requests: std.heap.ArenaAllocator = .init(a);
    defer requests.deinit();
    const request_memory = requests.allocator();
    const street_filter: query.Filters = .{ .layers = .initOne(.street) };
    const no_bias = try engine.search(request_memory, .{ .text = .{ .free = "Main Street" }, .filters = street_filter }, .none);
    try testing.expectEqual(2, no_bias.len);
    try testing.expectEqual(104, no_bias[0].osm_id);
    try testing.expectEqual(1.0, no_bias[0].bounds.west);
    try testing.expectEqual(2.0, no_bias[0].bounds.east);
    try testing.expectEqual(2.0, no_bias[0].bounds.north);
    var near_east = street_filter;
    near_east.near = .init(4.5, 1);
    const biased = try engine.search(request_memory, .{ .text = .{ .free = "Main Street" }, .filters = near_east }, .none);
    try testing.expectEqual(106, biased[0].osm_id);
    var bounded = street_filter;
    bounded.bounds = .{ .west = 3, .south = 0, .east = 6, .north = 2 };
    const inside = try engine.search(request_memory, .{ .text = .{ .free = "Main Street" }, .filters = bounded }, .none);
    try testing.expectEqual(1, inside.len);
    try testing.expectEqual(106, inside[0].osm_id);
    const address = try engine.search(request_memory, .{ .text = .{ .structured = .{
        .house_number = "10A",
        .street = "Main Street",
        .postcode = "1234",
        .city = "West",
        .country = "Land",
    } } }, .none);
    try testing.expectEqual(1, address.len);
    try testing.expectEqual(12, address[0].osm_id);
    try testing.expectEqualStrings("10a Main Street, 1234 West, Land", address[0].formatted_address);
    const localized = try engine.search(request_memory, .{ .text = .{ .free = "West" }, .filters = .{ .language = "fr" } }, .none);
    try testing.expectEqualStrings("Ouest", localized[0].name);
    const fuzzy = try engine.search(request_memory, .{ .text = .{ .free = "Prmiary School" } }, .none);
    try testing.expectEqual(205, fuzzy[0].osm_id);
    const exact = try engine.search(request_memory, .{ .text = .{ .free = "Prmiary School" }, .typos = false }, .none);
    try testing.expectEqual(0, exact.len);
    const trailing_country = try engine.search(request_memory, .{ .text = .{ .free = "Main Street West Land" }, .filters = street_filter }, .none);
    try testing.expectEqual(1, trailing_country.len);
    try testing.expectEqual(104, trailing_country[0].osm_id);
    try testing.expectError(error.DeadlineExceeded, engine.search(request_memory, .{ .text = .{ .free = "West" } }, .fromNow(0)));

    var autocomplete = try geocode.autocomplete.Engine.open(a, output, .none);
    defer autocomplete.close();
    var counted = routing.infra.arena.CountingAllocator.init(a);
    var typing = routing.infra.arena.Arena.init(counted.allocator(), .{});
    defer typing.deinit();
    const pass: []const []const u8 = &.{ "M", "Ma", "Main St", "Main Stre" };
    for (0..2) |round| {
        counted.resetCounts();
        for (pass) |prefix| {
            typing.reset();
            const suggestions = try autocomplete.suggest(typing.allocator(), .{ .text = prefix, .filters = street_filter }, .none);
            try testing.expectEqual(2, suggestions.len);
            try testing.expectEqual(104, suggestions[0].osm_id);
            try testing.expectEqual(106, suggestions[1].osm_id);
        }
        if (round == 1) try testing.expectEqual(0, counted.calls());
    }
    const near_prefix = try autocomplete.suggest(request_memory, .{ .text = "Ma", .filters = near_east }, .none);
    try testing.expectEqual(106, near_prefix[0].osm_id);
    const unfinished_first = try autocomplete.suggest(request_memory, .{ .text = "Mai Street", .filters = street_filter }, .none);
    try testing.expectEqual(0, unfinished_first.len);
    const french_prefix = try autocomplete.suggest(request_memory, .{ .text = "Ou", .filters = .{ .language = "fr" } }, .none);
    try testing.expectEqualStrings("Ouest", french_prefix[0].name);
    try testing.expectError(error.DeadlineExceeded, autocomplete.suggest(request_memory, .{ .text = "Ma" }, .fromNow(0)));

    var reverse = try geocode.reverse.Engine.open(a, output, .none);
    defer reverse.close();
    const at_address = try reverse.lookup(request_memory, .{ .point = .init(2, 1), .limit = 3, .language = "fr" }, .none);
    try testing.expectEqual(12, at_address.results[0].osm_id);
    try testing.expectEqual(0, at_address.results[0].distance_m);
    try testing.expectEqual(.address, at_address.results[0].layer);
    try testing.expectEqualStrings("Ouest", at_address.hierarchy.city.?.name);
    try testing.expectEqual(201, at_address.results[0].hierarchy.country.?.osm_id);
    try testing.expectEqual(.street, at_address.results[1].layer);
    const along_street = try reverse.lookup(request_memory, .{ .point = .init(1.5, 1.0001), .radius_m = 12, .layer = .street }, .none);
    try testing.expectEqual(104, along_street.results[0].osm_id);
    try testing.expectEqual(1.0, along_street.results[0].coordinate.lat);
    try testing.expect(along_street.results[0].distance_m > 11 and along_street.results[0].distance_m < 12);
    const outside_radius = try reverse.lookup(request_memory, .{ .point = .init(1.5, 1.0001), .radius_m = 10, .layer = .street }, .none);
    try testing.expectEqual(0, outside_radius.results.len);
    const by_poi = try reverse.lookup(request_memory, .{ .point = data.pois[0].record.coordinate.toPoint(), .layer = .poi }, .none);
    try testing.expectEqual(205, by_poi.results[0].osm_id);
    const batch = try reverse.batch(request_memory, &.{
        .{ .point = .init(6, 3.5), .radius_m = 0 },
        .{ .point = .init(-140, 0) },
        .{ .point = .init(1.5, 3.5), .layer = .country },
    }, .none);
    try testing.expectEqual(203, batch[0].results[0].osm_id);
    try testing.expectEqual(.city, batch[0].results[0].layer);
    try testing.expectEqual(null, batch[1].hierarchy.country);
    try testing.expectEqual(0, batch[1].results.len);
    try testing.expectEqual(201, batch[2].results[0].osm_id);
    try testing.expectError(error.InvalidCoordinate, reverse.lookup(request_memory, .{ .point = .init(0, 99) }, .none));
    try testing.expectError(error.DeadlineExceeded, reverse.lookup(request_memory, .{ .point = .init(2, 1) }, .fromNow(0)));
}

fn addressTags(allocator: std.mem.Allocator, number: []const u8) !gurka.Tags {
    return allocator.dupe(gurka.Tag, &.{
        .{ .key = "addr:housenumber", .value = number },
        .{ .key = "addr:street", .value = "Curve Road" },
        .{ .key = "addr:postcode", .value = "L-1234" },
    });
}

test "extract postcode areas and linked interpolation ranges from a PBF" {
    const testing = std.testing;
    const a = testing.allocator;
    var owned = std.heap.ArenaAllocator.init(a);
    defer owned.deinit();
    const arena = owned.allocator();
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const source = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/address.osm.pbf", .{temporary.sub_path});
    const output = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/geocode", .{temporary.sub_path});
    var nodes: std.ArrayList(gurka.OsmNode) = .empty;
    try nodes.appendSlice(arena, &.{
        node(1, 0, 0, &.{}),       node(2, 4, 0, &.{}),       node(3, 4, 4, &.{}),       node(4, 0, 4, &.{}),
        node(5, 1.01, 1.01, &.{}), node(6, 1.02, 1.01, &.{}), node(7, 1.02, 1.02, &.{}), node(8, 1.01, 1.02, &.{}),
    });
    var ways: std.ArrayList(gurka.OsmWay) = .empty;
    try ways.appendSlice(arena, &.{
        way(101, &.{ 1, 2, 3, 4, 1 }, &.{}),
        way(102, &.{ 5, 6, 7, 8, 5 }, &.{}),
    });
    const samples = [_]struct { scheme: []const u8, low: []const u8, high: []const u8, requested: []const u8 }{
        .{ .scheme = "all", .low = "1", .high = "5", .requested = "4" },
        .{ .scheme = "even", .low = "2", .high = "10", .requested = "8" },
        .{ .scheme = "odd", .low = "17", .high = "9", .requested = "11" },
        .{ .scheme = "alphabetic", .low = "25", .high = "25D", .requested = "25C" },
    };
    for (samples, 0..) |sample, i| {
        const start: i64 = @intCast(20 + i * 3);
        const refs = try arena.dupe(i64, &.{ start, start + 1, start + 2 });
        const tags = try arena.dupe(gurka.Tag, &.{.{ .key = "addr:interpolation", .value = sample.scheme }});
        try nodes.appendSlice(arena, &.{
            node(start, 1, 1, try addressTags(arena, sample.low)),
            node(start + 1, 1.001, 1, if (i == 0) try addressTags(arena, "3") else &.{}),
            node(start + 2, 1.001, 1.001, try addressTags(arena, sample.high)),
        });
        try ways.append(arena, way(@intCast(110 + i), refs, tags));
    }
    try ways.append(arena, way(120, &.{ 20, 21, 22 }, &.{
        .{ .key = "highway", .value = "residential" },
        .{ .key = "name", .value = "Curve Road" },
    }));
    const dataset: gurka.Dataset = .{
        .nodes = nodes.items,
        .ways = ways.items,
        .relations = &.{
            .{
                .id = 201,
                .members = &.{.{ .kind = .way, .id = 101, .role = "outer" }},
                .tags = &.{
                    .{ .key = "boundary", .value = "administrative" },
                    .{ .key = "admin_level", .value = "2" },
                    .{ .key = "ISO3166-1:alpha2", .value = "lu" },
                    .{ .key = "name", .value = "Land" },
                },
            },
            .{
                .id = 202,
                .members = &.{.{ .kind = .way, .id = 102, .role = "outer" }},
                .tags = &.{
                    .{ .key = "boundary", .value = "postal_code" },
                    .{ .key = "postal_code", .value = "2345" },
                },
            },
        },
    };
    try dataset.writePbf(a, source);
    const report = try geocode.extract.build(a, source, output, .{ .workers = 2 }, .none);
    try testing.expectEqual(5, report.interpolations);
    try testing.expectEqual(14, report.house_links);
    try testing.expectEqual(2, report.postcodes);
    var opened = try geocode.bundle.Bundle.open(output, .none);
    defer opened.close();
    const data = opened.data;
    const country: geocode.model.AdminId = @fromBackingInt(@intCast(1));
    try testing.expectEqualStrings("LU", try data.countryIso(country));
    const from_addresses = (try data.lookupPostcode(country, "L-1234")).?;
    try testing.expectEqual(9, from_addresses.address_count);
    try testing.expectEqual(routing.geo.PointLL.init(1.0005556, 1.0004444).toFixed(), from_addresses.center);
    try testing.expect(!from_addresses.attr.from_boundary);
    const from_area = (try data.lookupPostcode(country, "2345")).?;
    try testing.expectEqual(0, from_area.address_count);
    try testing.expectEqual(routing.geo.PointLL.init(1.015, 1.015).toFixed(), from_area.center);
    try testing.expectEqual(routing.geo.PointLL.init(1.01, 1.01).toFixed(), from_area.min);
    try testing.expectEqual(routing.geo.PointLL.init(1.02, 1.02).toFixed(), from_area.max);
    try testing.expect(from_area.attr.from_boundary);
    const extensions = data.address_data.?;
    try testing.expectEqual(14, extensions.street_houses[0].len);
    const expected = routing.geo.PointLL.init(1.001, 1.0005);
    for (samples) |sample| {
        const scheme = geocode.interpolation.Mode.fromTag(sample.scheme).?;
        var matches: usize = 0;
        for (extensions.interpolations, 0..) |row, i| {
            if (row.attr.mode != scheme) continue;
            const number = try geocode.house_number.parse(sample.requested, "");
            const estimate = try data.estimateInterpolation(@intCast(i), number, .none) orelse continue;
            try testing.expect(estimate.approximate);
            try testing.expect(estimate.coordinate.toPoint().distance(expected) < 10);
            matches += 1;
        }
        try testing.expectEqual(1, matches);
    }
    var reverse = try geocode.reverse.Engine.open(a, output, .none);
    defer reverse.close();
    const nearby = try reverse.lookup(arena, .{ .point = expected, .radius_m = 30, .layer = .address, .limit = 10 }, .none);
    try testing.expectEqual(4, nearby.results.len);
    for (nearby.results, 0..) |result, i| {
        try testing.expect(result.approximate);
        try testing.expect(result.distance_m < 10);
        try testing.expect(result.osm_id >= 110 and result.osm_id <= 113);
        try testing.expect(std.mem.indexOf(u8, result.address, "Curve Road") != null);
        if (i != 0) try testing.expect(nearby.results[i - 1].distance_m <= result.distance_m);
    }
    const folder = try io.Directory.open(output);
    defer folder.close();
    try folder.deleteFile(geocode.model.Section.admin_rings.filename());
    try testing.expectError(error.IncompleteGeocodeAdminGeometry, geocode.bundle.Bundle.open(output, .none));
    try folder.deleteFile(geocode.model.Section.postcodes.filename());
    try testing.expectError(error.IncompleteGeocodeAddressIndex, geocode.bundle.Bundle.open(output, .none));
}

/// Asks a server for places, by GET as map clients do.
const Asked = struct {
    svc: *routing.api.service.Service,
    arena: std.mem.Allocator,

    fn get(self: Asked, target: []const u8, language: []const u8, status: u16) ![]const u8 {
        const http = routing.server.http;
        const memory = try self.arena.create(routing.infra.arena.Arena);
        memory.* = .init(self.arena, .{});
        const split = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
        const req: http.Request = .{
            .method = .GET,
            .target = target,
            .path = target[0..split],
            .query = if (split == target.len) &.{} else try http.parseQuery(self.arena, target[split + 1 ..]),
            .headers = if (language.len == 0) &.{} else &.{.{ .name = "accept-language", .value = language }},
            .body = "",
            .keep_alive = false,
        };
        var ctx: http.Ctx = .{ .worker_id = 0, .arena = memory, .deadline = .none };
        var res: http.Response = .{ .gpa = self.arena };
        self.svc.handle(&ctx, &req, &res);
        errdefer std.debug.print("{s}\n{d} {s}\n", .{ target, res.status, res.body.items });
        try std.testing.expectEqual(status, res.status);
        return res.body.items;
    }

    fn json(self: Asked, target: []const u8) !std.json.Value {
        return std.json.parseFromSliceLeaky(std.json.Value, self.arena, try self.get(target, "", 200), .{});
    }

    /// The OSM IDs of a list of places, or of one place.
    fn expectPlaces(self: Asked, target: []const u8, ids: []const i64) !void {
        const found = try self.json(target);
        const list: []const std.json.Value = if (found == .array) found.array.items else &.{found};
        errdefer {
            std.debug.print("{s}\n", .{target});
            for (list) |one| std.debug.print("{d} {s}\n", .{ one.object.get("osm_id").?.integer, one.object.get("display_name").?.string });
        }
        try std.testing.expectEqual(ids.len, list.len);
        for (ids, list) |id, one| try std.testing.expectEqual(id, one.object.get("osm_id").?.integer);
    }

    /// The names of the fields of the first place.
    fn expectKeys(self: Asked, target: []const u8, names: []const u8) !void {
        const found = try self.json(target);
        const place = if (found == .array) found.array.items[0] else found;
        try std.testing.expectEqualStrings(names, try std.mem.join(self.arena, " ", place.object.keys()));
    }

    /// The OSM IDs of an answer, in order.
    fn expect(self: Asked, target: []const u8, ids: []const i64) !void {
        const body = try self.get(target, "", 200);
        errdefer std.debug.print("{s}\n{s}\n", .{ target, body });
        const answer = try std.json.parseFromSliceLeaky(std.json.Value, self.arena, body, .{});
        const features = answer.object.get("features").?.array.items;
        try std.testing.expectEqual(ids.len, features.len);
        for (ids, features) |id, feature| try std.testing.expectEqual(id, feature.object.get("properties").?.object.get("osm_id").?.integer);
    }
};

/// Two towns with a Main Street each, and some places in them.
fn writeTown(a: std.mem.Allocator, source: []const u8) !void {
    const residential: gurka.Tag = .{ .key = "highway", .value = "residential" };
    const main_street: gurka.Tag = .{ .key = "name", .value = "Main Street" };
    const boundary: gurka.Tag = .{ .key = "boundary", .value = "administrative" };
    const museum: gurka.Tags = &.{ .{ .key = "tourism", .value = "museum" }, .{ .key = "name", .value = "Town Museum" } };
    const dataset: gurka.Dataset = .{
        .nodes = &.{
            node(1, -1, -1, &.{}),    node(2, 8, -1, &.{}),        node(3, 8, 5, &.{}),                                                                                                                                                                 node(4, -1, 5, &.{}),
            node(5, 0, 0, &.{}),      node(6, 3, 0, &.{}),         node(7, 3, 4, &.{}),                                                                                                                                                                 node(8, 0, 4, &.{}),
            node(9, 7, 0, &.{}),      node(10, 7, 4, &.{}),        node(11, 1, 1, &.{ .{ .key = "place", .value = "town" }, .{ .key = "name", .value = "West" }, .{ .key = "name:fr", .value = "Ouest" }, .{ .key = "population", .value = "9000" } }), node(12, 2, 1, &.{ .{ .key = "addr:housenumber", .value = "10a" }, .{ .key = "addr:street", .value = "Main Street" }, .{ .key = "addr:postcode", .value = "12345" } }),
            node(13, 2, 2, &.{}),     node(14, 4, 1, &.{}),        node(15, 5, 1, &.{}),                                                                                                                                                                node(16, 6, 1, &.{ .{ .key = "place", .value = "town" }, .{ .key = "name", .value = "East" } }),
            node(17, 1.5, 3, museum), node(18, 1.5001, 3, museum), node(19, 5, 3, &.{ .{ .key = "shop", .value = "bakery" }, .{ .key = "name", .value = "Town Bakery" } }),                                                                             node(20, 6, 3, &.{ .{ .key = "natural", .value = "peak" }, .{ .key = "name", .value = "Town Peak" } }),
        },
        .ways = &.{
            way(101, &.{ 1, 2, 3, 4, 1 }, &.{}),
            way(102, &.{ 5, 6, 7, 8, 5 }, &.{}),
            way(103, &.{ 6, 9, 10, 7, 6 }, &.{}),
            way(104, &.{ 11, 12, 13 }, &.{ main_street, residential }),
            way(106, &.{ 14, 15 }, &.{ main_street, residential }),
        },
        .relations = &.{
            .{
                .id = 201,
                .members = &.{.{ .kind = .way, .id = 101, .role = "outer" }},
                .tags = &.{ boundary, .{ .key = "admin_level", .value = "2" }, .{ .key = "ISO3166-1:alpha2", .value = "DE" }, .{ .key = "name", .value = "Land" }, .{ .key = "name:fr", .value = "Pays" } },
            },
            .{
                .id = 202,
                .members = &.{.{ .kind = .way, .id = 102, .role = "outer" }},
                .tags = &.{ boundary, .{ .key = "admin_level", .value = "8" }, .{ .key = "name", .value = "West" }, .{ .key = "name:fr", .value = "Ouest" } },
            },
            .{
                .id = 203,
                .members = &.{.{ .kind = .way, .id = 103, .role = "outer" }},
                .tags = &.{ boundary, .{ .key = "admin_level", .value = "8" }, .{ .key = "name", .value = "East" } },
            },
        },
    };
    try dataset.writePbf(a, source);
}

test "the Photon API searches forward, by address and in reverse" {
    const testing = std.testing;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const source = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/photon.osm.pbf", .{temporary.sub_path});
    const output = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/photon", .{temporary.sub_path});
    try writeTown(a, source);
    _ = try geocode.extract.build(testing.allocator, source, output, .{ .workers = 2 }, .none);
    _ = try geocode.index_build.build(testing.allocator, output, 1, .none);
    var places = try geocode.Geocoder.open(testing.allocator, output, .none);
    defer places.close();
    var svc: routing.api.service.Service = .{ .geocoder = &places };
    const town: Asked = .{ .svc = &svc, .arena = a };

    try testing.expectEqualStrings("{\"type\":\"FeatureCollection\",\"features\":[{\"type\":\"Feature\",\"properties\":{\"osm_type\":\"N\",\"osm_id\":11,\"osm_key\":\"place\",\"osm_value\":\"town\",\"type\":\"city\",\"name\":\"West\",\"country\":\"Land\",\"countrycode\":\"DE\"},\"geometry\":{\"type\":\"Point\",\"coordinates\":[1.0,1.0]}}]}", try town.get("/photon/api?q=West&layer=city", "", 200));
    try testing.expectEqualStrings("{\"type\":\"FeatureCollection\",\"features\":[{\"type\":\"Feature\",\"properties\":{\"osm_type\":\"N\",\"osm_id\":12,\"osm_key\":\"place\",\"osm_value\":\"house\",\"type\":\"house\",\"housenumber\":\"10a\",\"street\":\"Main Street\",\"postcode\":\"12345\",\"city\":\"Ouest\",\"country\":\"Pays\",\"countrycode\":\"DE\"},\"geometry\":{\"type\":\"Point\",\"coordinates\":[2.0,1.0]}}]}", try town.get("/photon/reverse?lat=1&lon=2&lang=fr", "", 200));
    const streets = try town.get("/photon/api/?q=main+str&layer=street&limit=1", "", 200);
    try testing.expect(std.mem.indexOf(u8, streets, "\"extent\":[1.0,2.0,2.0,1.0]") != null);
    try testing.expect(std.mem.indexOf(u8, try town.get("/photon/api?q=ouest&layer=city", "fr-CH,en;q=0.5", 200), "\"name\":\"Ouest\"") != null);

    // Unfinished words, typing errors, and a country at the end.
    try town.expect("/photon/api?q=Main+Str&layer=street", &.{ 104, 106 });
    try town.expect("/photon/api?q=Bakrey", &.{19});
    try town.expect("/photon/api?q=Bakery,+Land", &.{19});
    try town.expect("/photon/api?q=Atlantis", &.{});
    // Near a place, in a box, in a country.
    try town.expect("/photon/api?q=Main+Street&layer=street&lat=1&lon=4.5", &.{ 106, 104 });
    try town.expect("/photon/api?q=Main+Street&layer=street&bbox=3,0,7,2", &.{106});
    try town.expect("/photon/api?q=Main+Street&layer=street&countrycode=de&countrycode=FR", &.{ 104, 106 });
    try town.expect("/photon/api?q=Main+Street&countrycode=FR", &.{});
    // Tags, and what is there twice.
    try town.expect("/photon/api?q=Town&osm_tag=tourism", &.{17});
    try town.expect("/photon/api?q=Town&osm_tag=:museum&dedupe=0", &.{ 17, 18 });
    try town.expect("/photon/api?q=Town&osm_tag=!tourism&osm_tag=:!peak", &.{19});
    try town.expect("/photon/api?q=Town&exclude=osm.tourism.museum&exclude=osm.shop", &.{20});
    try town.expect("/photon/api?q=Town&layer=other", &.{20});
    try town.expect("/photon/api?include=osm.shop,osm.natural.peak", &.{ 19, 20 });
    try town.expect("/photon/api?q=Town&include=food.shop", &.{});

    try town.expect("/photon/structured?city=West&street=Main+Street&housenumber=10a&countrycode=DE", &.{12});
    try town.expect("/photon/structured?city=East&street=Main+Street", &.{106});
    try town.expect("/photon/structured?city=West&layer=city", &.{11});
    try town.expect("/photon/structured?city=West&countrycode=FR", &.{});

    try town.expect("/photon/reverse?lat=1&lon=2&limit=2", &.{ 12, 104 });
    try town.expect("/photon/reverse?lat=1.001&lon=2.001&limit=2", &.{ 104, 12 });
    try town.expect("/photon/reverse?lat=1&lon=2&layer=street", &.{104});
    try town.expect("/photon/reverse?lat=1&lon=2&layer=country", &.{201});
    try town.expect("/photon/reverse?lat=3&lon=5.5&radius=100&osm_tag=natural", &.{20});
    try town.expect("/photon/reverse?lat=3.5&lon=0.5&radius=0.1", &.{202});
    try town.expect("/photon/reverse?lat=0&lon=-140", &.{});

    try testing.expectEqualStrings("{\"status\":\"Ok\"}", try town.get("/photon/status", "", 200));
    for ([_][]const u8{
        "/photon/api",                     "/photon/api?q=",                "/photon/api?q=West&lat=1",     "/photon/api?q=West&limit=many",
        "/photon/api?q=W&bbox=1,2,3",      "/photon/api?q=W&layer=village", "/photon/api?q=W&osm_tag=a:!b", "/photon/api?include=food",
        "/photon/reverse?lat=1",           "/photon/reverse?lat=91&lon=1",  "/photon/structured",           "/photon/reverse?lat=1&lon=1&radius=5001",
        "/photon/api?q=W&countrycode=DEU",
    }) |wrong| try testing.expect(std.mem.startsWith(u8, try town.get(wrong, "", 400), "{\"message\":\""));
    _ = try town.get("/photon/search?q=West", "", 404);
}

test "the Nominatim API searches, looks up and goes in reverse" {
    const testing = std.testing;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const source = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/nominatim.osm.pbf", .{temporary.sub_path});
    const output = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/nominatim", .{temporary.sub_path});
    try writeTown(a, source);
    _ = try geocode.extract.build(testing.allocator, source, output, .{ .workers = 2 }, .none);
    _ = try geocode.index_build.build(testing.allocator, output, 1, .none);
    var places = try geocode.Geocoder.open(testing.allocator, output, .none);
    defer places.close();
    var svc: routing.api.service.Service = .{ .geocoder = &places };
    const town: Asked = .{ .svc = &svc, .arena = a };

    // The fields of each format, as documented.
    const kept = "place_id licence osm_type osm_id lat lon ";
    try town.expectKeys("/nominatim/search?q=West&featureType=city&format=json", kept ++ "class type importance display_name boundingbox");
    try town.expectKeys("/nominatim/search?q=West&featureType=city&format=json&addressdetails=1", kept ++ "class type importance display_name address boundingbox");
    const second = kept ++ "category type place_rank importance addresstype name display_name ";
    try town.expectKeys("/nominatim/search?q=West&featureType=city", second ++ "boundingbox");
    try town.expectKeys("/nominatim/reverse?lat=1&lon=2", second ++ "address boundingbox");
    try town.expectKeys("/nominatim/reverse?lat=1&lon=2&addressdetails=0", second ++ "boundingbox");
    const west = try town.get("/nominatim/search?q=West&featureType=city&addressdetails=1", "", 200);
    for ([_][]const u8{
        "\"licence\":\"Data © OpenStreetMap contributors, ODbL 1.0. https://osm.org/copyright\"",
        "\"osm_type\":\"node\",\"osm_id\":11,\"lat\":\"1.0000000\"",
        "\"category\":\"place\",\"type\":\"town\",\"place_rank\":18,",
        "\"addresstype\":\"town\",\"name\":\"West\",\"display_name\":\"West, Land\"",
        "\"address\":{\"town\":\"West\",\"country\":\"Land\",\"country_code\":\"de\"}",
        // The extent of its boundary.
        "\"boundingbox\":[\"0.0000000\",\"4.0000000\",\"0.0000000\",\"3.0000000\"]",
    }) |part| try expectPart(west, part);
    const house = try town.get("/nominatim/reverse?format=geojson&lat=1&lon=2", "fr-CH, fr;q=0.9", 200);
    for ([_][]const u8{
        "{\"type\":\"FeatureCollection\",\"licence\":\"Data ©",
        "\"display_name\":\"10a Main Street, 12345 Ouest, Pays\",\"address\":{\"house_number\":\"10a\",\"road\":\"Main Street\",\"city\":\"Ouest\",\"postcode\":\"12345\",\"country\":\"Pays\",\"country_code\":\"de\"}}",
        "\"bbox\":[1.9999,0.9999,2.0001,1.0001],\"geometry\":{\"type\":\"Point\",\"coordinates\":[2.0,1.0]}",
    }) |part| try expectPart(house, part);

    try town.expectPlaces("/nominatim/search.php?q=Bakery", &.{19});
    try town.expectPlaces("/nominatim/search?q=Bakery,+Land&countrycodes=fr,de", &.{19});
    try town.expectPlaces("/nominatim/search?q=Bakery&countrycodes=fr", &.{});
    try town.expectPlaces("/nominatim/search?q=Main+Street&featureType=settlement", &.{});
    try town.expectPlaces("/nominatim/search?q=Town&layer=poi", &.{ 17, 19 });
    try town.expectPlaces("/nominatim/search?q=Town&layer=poi&limit=1", &.{17});
    try town.expectPlaces("/nominatim/search?q=Town&layer=poi&dedupe=0&exclude_place_ids=N17", &.{ 18, 19 });
    try town.expectPlaces("/nominatim/search?q=Town&layer=natural,railway", &.{20});
    const museum = (try town.json("/nominatim/lookup?osm_ids=N17")).array.items[0].object.get("place_id").?.integer;
    try town.expectPlaces(try std.fmt.allocPrint(a, "/nominatim/search?q=Town&layer=poi&dedupe=0&exclude_place_ids={d},W104", .{museum}), &.{ 18, 19 });
    // A box draws results near, or rules out the others.
    const near = try town.json("/nominatim/search?street=Main+Street&viewbox=6,0,4,2");
    try testing.expectEqual(106, near.array.items[0].object.get("osm_id").?.integer);
    try town.expectPlaces("/nominatim/search?street=Main+Street&viewbox=6,0,4,2&bounded=1", &.{106});
    try town.expectPlaces("/nominatim/search?q=[museum]&viewbox=1,2,2,4&bounded=1&dedupe=0", &.{ 17, 18 });

    try town.expectPlaces("/nominatim/search?street=10a+Main+Street&city=West", &.{12});
    try town.expectPlaces("/nominatim/search?street=Main+Street&city=East", &.{106});
    try town.expectPlaces("/nominatim/search?amenity=Town+Museum&city=West&country=Land", &.{17});
    try town.expectPlaces("/nominatim/search?city=West", &.{11});
    try town.expectPlaces("/nominatim/search?city=West&country=Atlantis", &.{});

    // The regions have no records of their own, but they can be looked up.
    try town.expectPlaces("/nominatim/lookup?osm_ids=R202,N11,w104,N12,W101,N999,R201", &.{ 202, 11, 104, 12, 201 });
    const region = try town.get("/nominatim/lookup?osm_ids=R203", "", 200);
    try expectPart(region, "\"lat\":\"2.0000000\",\"lon\":\"5.0000000\",\"category\":\"boundary\",\"type\":\"administrative\",\"place_rank\":16,");
    try expectPart(region, "\"addresstype\":\"city\",\"name\":\"East\",\"display_name\":\"East, Land\",\"address\":{\"city\":\"East\",\"country\":\"Land\",\"country_code\":\"de\"}");

    try town.expectPlaces("/nominatim/reverse?lat=1.001&lon=2.001", &.{104});
    try town.expectPlaces("/nominatim/reverse?lat=1.0001&lon=2&zoom=17", &.{104});
    try town.expectPlaces("/nominatim/reverse?lat=3&lon=5.0001&layer=poi", &.{19});
    try town.expectPlaces("/nominatim/reverse?lat=1&lon=1.001&zoom=15", &.{11});
    // No main road, no quarter and no building near by: the town.
    for ([_][]const u8{ "16", "14", "12", "10" }) |zoom|
        try town.expectPlaces(try std.fmt.allocPrint(a, "/nominatim/reverse?lat=1&lon=2&zoom={s}", .{zoom}), &.{202});
    try town.expectPlaces("/nominatim/reverse?lat=3.5&lon=0.5", &.{202});
    // There is no county and no state.
    try town.expectPlaces("/nominatim/reverse?lat=1&lon=2&zoom=8", &.{201});
    try town.expectPlaces("/nominatim/reverse?lat=1&lon=2&zoom=3", &.{201});
    try testing.expectEqualStrings("{\"error\":\"Unable to geocode\"}", try town.get("/nominatim/reverse?lat=0&lon=-140", "", 200));

    try testing.expectEqualStrings("OK", try town.get("/nominatim/status", "", 200));
    try testing.expect(std.mem.startsWith(u8, try town.get("/nominatim/status?format=json", "", 200), "{\"status\":0,\"message\":\"OK\","));
    for ([_][]const u8{
        "/nominatim/search",                   "/nominatim/search?q=",                   "/nominatim/search?q=West&city=West",        "/nominatim/search?q=West&format=xml",
        "/nominatim/search?q=West&limit=many", "/nominatim/search?q=West&viewbox=1,2,3", "/nominatim/search?q=West&layer=street",     "/nominatim/search?q=West&featureType=house",
        "/nominatim/search?q=[museum]",        "/nominatim/search?q=W&countrycodes=DEU", "/nominatim/search?q=W&exclude_place_ids=a", "/nominatim/search?q=W&json_callback=f",
        "/nominatim/reverse?lat=1",            "/nominatim/reverse?lat=91&lon=1",        "/nominatim/reverse?lat=1&lon=1&zoom=19",    "/nominatim/lookup",
        "/nominatim/lookup?osm_ids=12",        "/nominatim/status?format=xml",
    }) |wrong| try testing.expect(std.mem.startsWith(u8, try town.get(wrong, "", 400), "{\"error\":{\"code\":400,\"message\":\""));
    _ = try town.get("/nominatim/details?osmid=1", "", 404);
}

fn expectPart(body: []const u8, part: []const u8) !void {
    errdefer std.debug.print("{s}\nis not in\n{s}\n", .{ part, body });
    try std.testing.expect(std.mem.indexOf(u8, body, part) != null);
}

test "a place without a boundary is found by the towns around it and by its address" {
    const testing = std.testing;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const source = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/towns.osm.pbf", .{temporary.sub_path});
    const output = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/towns", .{temporary.sub_path});
    const residential: gurka.Tag = .{ .key = "highway", .value = "residential" };
    const boundary: gurka.Tag = .{ .key = "boundary", .value = "administrative" };
    const Make = struct {
        fn town(kind: []const u8, name: []const u8) [2]gurka.Tag {
            return .{ .{ .key = "place", .value = kind }, .{ .key = "name", .value = name } };
        }

        fn house(number: []const u8, street: []const u8, city: []const u8) [3]gurka.Tag {
            return .{ .{ .key = "addr:housenumber", .value = number }, .{ .key = "addr:street", .value = street }, .{ .key = "addr:city", .value = city } };
        }
    };
    const dataset: gurka.Dataset = .{
        .nodes = &.{
            node(1, 0, 0, &.{}),                                                                                                                                                  node(2, 2, 0, &.{}),                                                                                                                                                                                                     node(3, 2, 2, &.{}),                                                 node(4, 0, 2, &.{}),
            node(11, 1, 1, &Make.town("city", "Northfield")),                                                                                                                     node(12, 1.1, 1, &Make.town("village", "Millbrook")),                                                                                                                                                                    node(13, 1.01, 1, &Make.town("suburb", "Harbour")),                  node(21, 1.001, 1.001, &.{}),
            node(22, 1.002, 1.001, &.{}),                                                                                                                                         node(23, 1.1, 1.001, &.{}),                                                                                                                                                                                              node(24, 1.101, 1.001, &.{}),                                        node(25, 1.6, 1.6, &.{}),
            node(26, 1.601, 1.6, &.{}),                                                                                                                                           node(31, 1.0015, 1.0011, &Make.house("7", "Oak Lane", "Northfield")),                                                                                                                                                    node(32, 1.1005, 1.0011, &Make.house("7", "Oak Lane", "Millbrook")), node(33, 1.6005, 1.6001, &Make.house("9", "Elm Lane", "Faraway")),
            node(34, 1.0016, 1.0012, &.{ .{ .key = "tourism", .value = "museum" }, .{ .key = "name", .value = "Landmuseum" }, .{ .key = "short_name", .value = "LMN;Landes" } }), node(35, 1.0017, 1.0011, &.{ .{ .key = "shop", .value = "bicycle" }, .{ .key = "name", .value = "Northfield Bikes" }, .{ .key = "addr:street", .value = "Oak Lane" }, .{ .key = "addr:city", .value = "Northfield" } }),
        },
        .ways = &.{
            way(101, &.{ 1, 2, 3, 4, 1 }, &.{}),
            way(111, &.{ 21, 22 }, &.{ .{ .key = "name", .value = "Oak Lane" }, residential }),
            way(112, &.{ 23, 24 }, &.{ .{ .key = "name", .value = "Oak Lane" }, residential }),
            way(113, &.{ 25, 26 }, &.{ .{ .key = "name", .value = "Elm Lane" }, residential }),
            way(114, &.{ 22, 34 }, &.{ .{ .key = "name", .value = "Old Oak Lane" }, residential }),
        },
        .relations = &.{
            .{
                .id = 201,
                .members = &.{.{ .kind = .way, .id = 101, .role = "outer" }},
                .tags = &.{ boundary, .{ .key = "admin_level", .value = "2" }, .{ .key = "ISO3166-1:alpha2", .value = "US" }, .{ .key = "name", .value = "Land" } },
            },
            .{
                .id = 202,
                .members = &.{.{ .kind = .way, .id = 101, .role = "outer" }},
                .tags = &.{ boundary, .{ .key = "admin_level", .value = "4" }, .{ .key = "ISO3166-2", .value = "US-QX" }, .{ .key = "name", .value = "Quarrystate" } },
            },
        },
    };
    try dataset.writePbf(a, source);
    const report = try geocode.extract.build(testing.allocator, source, output, .{ .workers = 2 }, .none);
    // Northfield, Harbour, Millbrook and Faraway.
    try testing.expectEqual(4, report.settlements);
    _ = try geocode.index_build.build(testing.allocator, output, 1, .none);
    var places = try geocode.Geocoder.open(testing.allocator, output, .none);
    defer places.close();
    var svc: routing.api.service.Service = .{ .geocoder = &places };
    const town: Asked = .{ .svc = &svc, .arena = a };

    try town.expect("/photon/api?q=7+Oak+Lane+Northfield&layer=house", &.{31});
    try town.expect("/photon/api?q=7+Oak+Lane+Millbrook&layer=house", &.{32});
    // The streets have no address of their own.
    try town.expect("/photon/api?q=Oak+Lane+Millbrook&layer=street", &.{112});
    // A town that is only in addresses, and a state by its code and its name.
    try town.expect("/photon/api?q=9+Elm+Lane+Faraway&layer=house", &.{33});
    try town.expect("/photon/api?q=Elm+Lane+QX&layer=street", &.{113});
    try town.expect("/photon/api?q=Elm+Lane+Quarrystate&layer=street", &.{113});
    // Everything is in the state, which is no reason to list it.
    try town.expect("/photon/api?q=Quarrystate", &.{});
    // The whole name comes before a longer one.
    try town.expect("/photon/api?q=Oak+Lane+Northfield&layer=street", &.{ 111, 114 });
    // The street comes before the shop and the house on it, and the shop is
    // found by its own name.
    try town.expect("/photon/api?q=Oak+Lane+Northfield&limit=1", &.{111});
    try town.expect("/photon/api?q=Northfield+Bikes&limit=1", &.{35});
    try town.expect("/photon/api?q=7+Oak+Lane+Northfield&limit=1", &.{31});
    // One wrong word does not lose the rest.
    try town.expect("/photon/api?q=9+Elm+Lane+Zzyzx&layer=house", &.{33});
    try town.expect("/photon/api?q=Zzyzx+Qwerty+Lane", &.{});
    // Other names are found, and the proper one is shown.
    try testing.expect(std.mem.indexOf(u8, try town.get("/photon/api?q=landes", "", 200), "\"name\":\"Landmuseum\"") != null);
    // The number of the point of a town is not that of a relation.
    try testing.expectEqual(null, geocode.objects.findRegion(places.data(), 11));
}

test "the first answers do not depend on how many are asked for" {
    const testing = std.testing;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const source = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/many.osm.pbf", .{temporary.sub_path});
    const output = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/many", .{temporary.sub_path});
    // Few words, many of which begin like others, so that most places have some.
    const words: []const []const u8 = &.{ "Alder", "Alderley", "Alderman", "Birch", "Birchwood", "Cedar", "Cedarville", "Dale", "Lane", "Street", "Old", "Oldham", "Stateland" };
    var rng = std.Random.DefaultPrng.init(227);
    const random = rng.random();
    const Words = struct {
        fn some(arena: std.mem.Allocator, from: std.Random, all: []const []const u8, most: usize) ![]const u8 {
            const chosen = try arena.alloc([]const u8, from.intRangeAtMost(usize, 1, most));
            for (chosen) |*word| word.* = all[from.uintLessThan(usize, all.len)];
            return std.mem.join(arena, " ", chosen);
        }
    };
    var nodes: std.ArrayList(gurka.OsmNode) = .empty;
    try nodes.appendSlice(a, &.{ node(1, 0, 0, &.{}), node(2, 2, 0, &.{}), node(3, 2, 2, &.{}), node(4, 0, 2, &.{}) });
    var ways: std.ArrayList(gurka.OsmWay) = .empty;
    try ways.append(a, way(1, &.{ 1, 2, 3, 4, 1 }, &.{}));
    // No more than are asked for below, so that a search for as many sees all.
    for (0..85) |i| {
        const id: i64 = @intCast(10 + 2 * i);
        const x = 1 + (random.float(f64) - 0.5) * 0.1;
        const y = 1 + (random.float(f64) - 0.5) * 0.1;
        const name: gurka.Tag = .{ .key = "name", .value = try Words.some(a, random, words, 3) };
        const local: gurka.Tag = .{ .key = "name:fr", .value = try Words.some(a, random, words, 2) };
        const tags: []const gurka.Tag = switch (i % 5) {
            0 => &.{ .{ .key = "place", .value = if (i % 2 == 0) "town" else "hamlet" }, .{ .key = "population", .value = try std.fmt.allocPrint(a, "{d}", .{random.uintLessThan(u32, 90_000)}) }, name, local },
            1, 2 => &.{ .{ .key = "addr:housenumber", .value = try std.fmt.allocPrint(a, "{d}", .{random.intRangeAtMost(u32, 1, 12)}) }, .{ .key = "addr:street", .value = name.value } },
            3 => if (i % 2 == 0) &.{ .{ .key = "shop", .value = "bakery" }, name, local } else &.{ .{ .key = "shop", .value = "bakery" }, name, .{ .key = "addr:housenumber", .value = "7" }, .{ .key = "addr:street", .value = local.value } },
            else => &.{},
        };
        try nodes.append(a, node(id, x, y, try a.dupe(gurka.Tag, tags)));
        if (i % 5 != 4) continue;
        try nodes.append(a, node(id + 1, x + 0.001, y, &.{}));
        try ways.append(a, way(id, try a.dupe(i64, &.{ id, id + 1 }), try a.dupe(gurka.Tag, &.{ .{ .key = "highway", .value = "residential" }, name })));
    }
    const boundary: gurka.Tag = .{ .key = "boundary", .value = "administrative" };
    const members: []const gurka.OsmMember = &.{.{ .kind = .way, .id = 1, .role = "outer" }};
    const dataset: gurka.Dataset = .{ .nodes = nodes.items, .ways = ways.items, .relations = &.{
        .{ .id = 201, .members = members, .tags = &.{ boundary, .{ .key = "admin_level", .value = "2" }, .{ .key = "ISO3166-1:alpha2", .value = "GB" }, .{ .key = "name", .value = "Land" } } },
        .{ .id = 202, .members = members, .tags = &.{ boundary, .{ .key = "admin_level", .value = "4" }, .{ .key = "name", .value = "Stateland" } } },
    } };
    try dataset.writePbf(a, source);
    _ = try geocode.extract.build(testing.allocator, source, output, .{ .workers = 2 }, .none);
    _ = try geocode.index_build.build(testing.allocator, output, 1, .none);
    var typing = try geocode.autocomplete.Engine.open(testing.allocator, output, .none);
    defer typing.close();
    try testing.expect(typing.search.index.view.header.records.total() <= geocode.query.max_results);
    var found: usize = 0;
    for (0..1500) |i| {
        var memory: std.heap.ArenaAllocator = .init(testing.allocator);
        defer memory.deinit();
        const arena = memory.allocator();
        var text = try Words.some(arena, random, words, 3);
        if (i % 3 == 0) text = try std.fmt.allocPrint(arena, "{d} {s}", .{ random.intRangeAtMost(u32, 1, 12), text });
        if (i % 2 == 0) text = text[0..random.intRangeAtMost(usize, 1, text.len)];
        var filters: geocode.query.Filters = .{};
        if (i % 4 < 2) filters.near = .init(1 + (random.float(f64) - 0.5) * 0.1, 1 + (random.float(f64) - 0.5) * 0.1);
        if (i % 8 == 1) filters.pull = .{ .near = 90, .scale_m = 4000, .importance = 0.5 };
        if (i % 5 == 0) filters.language = "fr";
        if (i % 6 == 0) filters.bounds = .{ .west = 0.98, .south = 0.97, .east = 1.03, .north = 1.02 };
        if (i % 7 == 0) filters.layers = .init(.{ .street = true, .poi = true });
        for ([_]usize{ 1, 4, 10 }) |limit| {
            const few = try typing.suggest(arena, .{ .text = text, .filters = filters, .limit = limit }, .none);
            const all = try typing.suggest(arena, .{ .text = text, .filters = filters, .limit = geocode.query.max_results }, .none);
            try expectFirst(text, all, few, limit);
            const few_whole = try typing.search.search(arena, .{ .text = .{ .free = text }, .filters = filters, .limit = limit }, .none);
            const all_whole = try typing.search.search(arena, .{ .text = .{ .free = text }, .filters = filters, .limit = geocode.query.max_results }, .none);
            try expectFirst(text, all_whole, few_whole, limit);
            found += few.len + few_whole.len;
        }
    }
    try testing.expect(found > 10_000);
}

fn expectFirst(text: []const u8, all: []const geocode.query.Result, few: []const geocode.query.Result, limit: usize) !void {
    errdefer std.debug.print("asked for {d} of \"{s}\"\n", .{ limit, text });
    try std.testing.expectEqual(@min(all.len, limit), few.len);
    for (all[0..few.len], few) |expected, actual| {
        try std.testing.expectEqual(expected.document, actual.document);
        try std.testing.expectEqual(expected.score, actual.score);
    }
}

test "the code of a state says how its streets are written" {
    const testing = std.testing;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const source = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/state.osm.pbf", .{temporary.sub_path});
    const residential: gurka.Tag = .{ .key = "highway", .value = "residential" };
    const Case = struct { code: []const u8, streets: [2][]const u8, postcode: []const u8, first: []const []const u8, second: []const []const u8, house: []const []const u8 };
    const cases = [_]Case{
        .{
            .code = "US-QX",
            .streets = .{ "Main Street Northwest", "Oakgate Avenue" },
            .postcode = "20001-4217",
            .first = &.{ "Main+St+NW", "Main+Street+Northw", "Main+St" },
            .second = &.{ "Oakgate+Ave", "Oak+Gate+Avenue", "Oak+Gaet+Avenue" },
            .house = &.{ "20001", "20001-4217", "7+Main+St+NW+20001" },
        },
        .{
            .code = "DE-QY",
            .streets = .{ "Schulstraße", "Obere Landstraße" },
            .postcode = "12345",
            .first = &.{ "Schulstr.", "Schulstra", "Schulstrsse", "Schul+Strasse" },
            .second = &.{ "Obere+Landstr", "Obere+Landstras", "Landsrtasse" },
            .house = &.{ "12345", "Schulstr+7" },
        },
    };
    for (cases) |case| {
        const dataset: gurka.Dataset = .{
            .nodes = &.{
                node(1, 0, 0, &.{}),      node(2, 2, 0, &.{}),      node(3, 2, 2, &.{}),    node(4, 0, 2, &.{}),
                node(21, 1.001, 1, &.{}), node(22, 1.002, 1, &.{}), node(23, 1.1, 1, &.{}), node(24, 1.101, 1, &.{}),
                node(31, 1.0015, 1.0001, &.{
                    .{ .key = "addr:housenumber", .value = "7" },
                    .{ .key = "addr:street", .value = case.streets[0] },
                    .{ .key = "addr:postcode", .value = case.postcode },
                }),
            },
            .ways = &.{
                way(101, &.{ 1, 2, 3, 4, 1 }, &.{}),
                way(111, &.{ 21, 22 }, &.{ .{ .key = "name", .value = case.streets[0] }, residential }),
                way(112, &.{ 23, 24 }, &.{ .{ .key = "name", .value = case.streets[1] }, residential }),
            },
            .relations = &.{.{
                .id = 202,
                .members = &.{.{ .kind = .way, .id = 101, .role = "outer" }},
                .tags = &.{
                    .{ .key = "boundary", .value = "administrative" },
                    .{ .key = "admin_level", .value = "4" },
                    .{ .key = "ISO3166-2", .value = case.code },
                    .{ .key = "name", .value = "Quarrystate" },
                },
            }},
        };
        try dataset.writePbf(a, source);
        const output = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/{s}", .{ temporary.sub_path, case.code });
        _ = try geocode.extract.build(testing.allocator, source, output, .{ .workers = 2 }, .none);
        _ = try geocode.index_build.build(testing.allocator, output, 1, .none);
        var places = try geocode.Geocoder.open(testing.allocator, output, .none);
        defer places.close();
        var svc: routing.api.service.Service = .{ .geocoder = &places };
        const town: Asked = .{ .svc = &svc, .arena = a };
        for (case.first) |text| try town.expect(try std.fmt.allocPrint(a, "/photon/api?layer=street&q={s}", .{text}), &.{111});
        for (case.second) |text| try town.expect(try std.fmt.allocPrint(a, "/photon/api?layer=street&q={s}", .{text}), &.{112});
        for (case.house) |text| try town.expect(try std.fmt.allocPrint(a, "/photon/api?layer=house&q={s}", .{text}), &.{31});
        // The street comes before the house on it, and the language of the
        // answer changes nothing about how its name is read.
        for (case.first) |text| for ([_][]const u8{ "default", "en", "de" }) |language|
            try town.expect(try std.fmt.allocPrint(a, "/photon/api?limit=1&lang={s}&q={s}", .{ language, text }), &.{111});

        const data = places.data();
        const country = data.streets[0].record.hierarchy.country;
        try testing.expectEqualStrings(case.code[0..2], try data.countryIso(country));
        var view = (try geocode.admin_geometry.View.open(testing.allocator, data, .none)).?;
        defer view.close();
        try testing.expectEqual(country, (try view.lookup(a, .init(1, 1), .none)).country);
        try testing.expectEqual(null, geocode.objects.findRegion(data, 0));
    }
}

test "short words are known in each language of a country" {
    const testing = std.testing;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const source = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/languages.osm.pbf", .{temporary.sub_path});
    const Street = struct { name: []const u8, asked: []const []const u8 };
    const Country = struct { iso: []const u8, streets: []const Street };
    const countries = [_]Country{
        .{ .iso = "CH", .streets = &.{
            .{ .name = "Avenue de la Gare", .asked = &.{ "Av.+de+la+Gare", "Ave+de+la+Gare", "av+gare" } },
            .{ .name = "Via dell'Orso", .asked = &.{ "V.+dell'Orso", "Via+Orso", "via+dell'or" } },
            .{ .name = "Piazza San Carlo", .asked = &.{ "P.za+San+Carlo", "P.zza+S.+Carlo", "Pza+S+Carlo" } },
            .{ .name = "Bergstrasse", .asked = &.{ "Bergstr.", "Berg+Str." } },
        } },
        .{ .iso = "LU", .streets = &.{
            .{ .name = "Rue d'Itzig", .asked = &.{ "R.+d'Itzig", "rue+itzig", "rue+d'itz" } },
            .{ .name = "Haaptstrooss", .asked = &.{ "Haapt+Str.", "Haaptstr" } },
            .{ .name = "Boulevard Royal", .asked = &.{ "Bd+Royal", "Blvd.+Royal" } },
        } },
        .{ .iso = "BE", .streets = &.{
            .{ .name = "Kerkstraat", .asked = &.{ "Kerkstr.", "Kerk+str." } },
            .{ .name = "Chaussée de Gand", .asked = &.{ "Chée+de+Gand", "chaussee+gand" } },
        } },
        .{ .iso = "NL", .streets = &.{
            .{ .name = "Voorstraat", .asked = &.{ "voorstr", "Voorstr.", "voor+straat", "voorstrat" } },
            .{ .name = "Amsterdamsestraatweg", .asked = &.{ "amsterdamsestrweg", "Amsterdamse+Straatweg" } },
            .{ .name = "Burgemeester Reigerstraat", .asked = &.{ "Burg.+Reigerstr", "burg+reigerstraat" } },
        } },
    };
    var nodes: std.ArrayList(gurka.OsmNode) = .empty;
    var ways: std.ArrayList(gurka.OsmWay) = .empty;
    var relations: std.ArrayList(gurka.OsmRelation) = .empty;
    for (countries, 0..) |country, i| {
        const west: f64 = @floatFromInt(4 * i);
        const first: i64 = @intCast(100 * (i + 1));
        const corners = [_][2]f64{ .{ 0, 0 }, .{ 2, 0 }, .{ 2, 2 }, .{ 0, 2 } };
        for (corners, 0..) |corner, k| try nodes.append(a, node(first + @as(i64, @intCast(k)), west + corner[0], corner[1], &.{}));
        try ways.append(a, way(first, try a.dupe(i64, &.{ first, first + 1, first + 2, first + 3, first }), &.{}));
        try relations.append(a, .{
            .id = first,
            .members = try a.dupe(gurka.OsmMember, &.{.{ .kind = .way, .id = first, .role = "outer" }}),
            .tags = try a.dupe(gurka.Tag, &.{
                .{ .key = "boundary", .value = "administrative" },    .{ .key = "admin_level", .value = "2" },
                .{ .key = "ISO3166-1:alpha2", .value = country.iso }, .{ .key = "name", .value = country.iso },
            }),
        });
        for (country.streets, 1..) |street, k| {
            const id = first + 10 * @as(i64, @intCast(k));
            const lat = 0.5 + 0.1 * @as(f64, @floatFromInt(k));
            try nodes.append(a, node(id, west + 1, lat, &.{}));
            try nodes.append(a, node(id + 1, west + 1.001, lat, &.{}));
            try ways.append(a, way(id, try a.dupe(i64, &.{ id, id + 1 }), try a.dupe(gurka.Tag, &.{ .{ .key = "highway", .value = "residential" }, .{ .key = "name", .value = street.name } })));
        }
    }
    const dataset: gurka.Dataset = .{ .nodes = nodes.items, .ways = ways.items, .relations = relations.items };
    try dataset.writePbf(a, source);
    const output = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/languages", .{temporary.sub_path});
    _ = try geocode.extract.build(testing.allocator, source, output, .{ .workers = 2 }, .none);
    _ = try geocode.index_build.build(testing.allocator, output, 1, .none);
    var places = try geocode.Geocoder.open(testing.allocator, output, .none);
    defer places.close();
    var svc: routing.api.service.Service = .{ .geocoder = &places };
    const town: Asked = .{ .svc = &svc, .arena = a };
    for (countries, 0..) |country, i| for (country.streets, 1..) |street, k| for (street.asked) |text|
        try town.expect(try std.fmt.allocPrint(a, "/photon/api?layer=street&q={s}", .{text}), &.{@intCast(100 * (i + 1) + 10 * k)});
}

test "a text is read in the languages of all countries" {
    const testing = std.testing;
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const source = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/countries.osm.pbf", .{temporary.sub_path});
    const Make = struct {
        fn country(comptime iso: []const u8, comptime name: []const u8) [4]gurka.Tag {
            return .{ .{ .key = "boundary", .value = "administrative" }, .{ .key = "admin_level", .value = "2" }, .{ .key = "ISO3166-1:alpha2", .value = iso }, .{ .key = "name", .value = name } };
        }
        fn street(comptime name: []const u8) [2]gurka.Tag {
            return .{ .{ .key = "highway", .value = "residential" }, .{ .key = "name", .value = name } };
        }
    };
    const dataset: gurka.Dataset = .{
        .nodes = &.{
            node(1, 0, 0, &.{}),                                                                                    node(2, 2, 0, &.{}),                                                                                                      node(3, 2, 2, &.{}),  node(4, 0, 2, &.{}),
            node(5, 4, 0, &.{}),                                                                                    node(6, 6, 0, &.{}),                                                                                                      node(7, 6, 2, &.{}),  node(8, 4, 2, &.{}),
            node(21, 1, 1, &.{}),                                                                                   node(22, 1.001, 1, &.{}),                                                                                                 node(23, 5, 1, &.{}), node(24, 5.001, 1, &.{}),
            node(11, 5, 1.001, &.{ .{ .key = "place", .value = "town" }, .{ .key = "name", .value = "Steinau" } }), node(12, 5.0005, 1.0001, &.{ .{ .key = "tourism", .value = "museum" }, .{ .key = "name", .value = "Museum Bergland" } }),
            node(13, 5.0007, 1.0001, &.{ .{ .key = "addr:housenumber", .value = "7" }, .{ .key = "addr:street", .value = "Schulstraße" }, .{ .key = "addr:postcode", .value = "54321" }, .{ .key = "addr:city", .value = "Steinau" } }),
        },
        .ways = &.{
            way(101, &.{ 1, 2, 3, 4, 1 }, &.{}),
            way(102, &.{ 5, 6, 7, 8, 5 }, &.{}),
            way(111, &.{ 21, 22 }, &Make.street("Mill Street")),
            way(112, &.{ 23, 24 }, &Make.street("Schulstraße")),
        },
        .relations = &.{
            .{ .id = 201, .members = &.{.{ .kind = .way, .id = 101, .role = "outer" }}, .tags = &Make.country("US", "Quarryland") },
            .{ .id = 202, .members = &.{.{ .kind = .way, .id = 102, .role = "outer" }}, .tags = &Make.country("DE", "Bergland") },
        },
    };
    try dataset.writePbf(a, source);
    const output = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/countries", .{temporary.sub_path});
    _ = try geocode.extract.build(testing.allocator, source, output, .{ .workers = 2 }, .none);
    _ = try geocode.index_build.build(testing.allocator, output, 1, .none);
    var places = try geocode.Geocoder.open(testing.allocator, output, .none);
    defer places.close();
    var svc: routing.api.service.Service = .{ .geocoder = &places };
    const town: Asked = .{ .svc = &svc, .arena = a };
    for ([_][]const u8{ "Mill+St", "Mill+St.", "Mill+St+Quarryland", "Mill+St,+Quarryland", "Mill+St,+US" }) |text|
        try town.expect(try std.fmt.allocPrint(a, "/photon/api?q={s}", .{text}), &.{111});
    for ([_][]const u8{ "Schulstr", "Schulstr.", "Schul+Str.", "Schulstr+Bergland", "Schulstr.,+Bergland", "Schulstr,+DE", "Schulstrsse" }) |text|
        try town.expect(try std.fmt.allocPrint(a, "/photon/api?layer=street&lang=en&q={s}", .{text}), &.{112});
    try town.expectPlaces("/nominatim/search?q=Schulstr.&limit=1&format=json", &.{112});
    try testing.expectEqual(2, places.typing.search.locales.len);
    // A country may stand at the end, also while its name is that of a place.
    try town.expect("/photon/api?limit=1&q=Steinau+Bergland", &.{11});
    try town.expect("/photon/api?limit=1&q=Museum+Bergland", &.{12});
    try town.expect("/photon/api?limit=1&q=Steinau+Quarryland", &.{});
    for ([_][]const u8{ "D-54321", "DE-54321", "D-54321+Steinau", "54321" }) |text|
        try town.expect(try std.fmt.allocPrint(a, "/photon/api?limit=1&layer=house&q={s}", .{text}), &.{13});
}
