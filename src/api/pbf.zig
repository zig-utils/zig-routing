// Ported from serializePbf in src/tyr/serializers.cc and from the protobuf
// branches of from_json in src/worker.cc (Valhalla 3.9.3).
//! Requests and responses as an `Api` protobuf message.
const std = @import("std");
const protobuf = @import("protobuf");
const http = @import("../server/http.zig");
const io = @import("../infra/io.zig");
const json = @import("json.zig");
const mirror = @import("model_schema.zig");
const model = @import("trip.zig");
const directions = @import("directions.zig");
const request = @import("request.zig");
const wire = @import("proto/options.zig");
const common = @import("proto/common.zig");
const Isochrone = @import("proto/isochrone.zig").Isochrone;
const Matrix = @import("proto/matrix.zig").Matrix;
const Status = @import("proto/status.zig").Status;
const Expansion = @import("proto/expansion.zig").Expansion;
const Warning = @import("proto/info.zig").CodedDescription.Values;
const Api = @import("proto/api.zig").Api;
const Allocator = std.mem.Allocator;
const Object = std.json.ObjectMap;

pub const mime_type = "application/x-protobuf";

/// The parts of the message that a request wants back.
pub const Fields = struct {
    options: bool = false,
    trip: bool = false,
    directions: bool = false,
    matrix: bool = false,
    isochrone: bool = false,
    status: bool = false,
    expansion: bool = false,

    fn usual(action: request.Action) Fields {
        return switch (action) {
            .trace_attributes => .{ .trip = true },
            .sources_to_targets => .{ .matrix = true },
            .isochrone => .{ .isochrone = true },
            .status => .{ .status = true },
            .expansion => .{ .expansion = true },
            else => .{ .directions = true },
        };
    }
};

/// What an endpoint found.
pub const Parts = struct {
    trip: ?model.Trip = null,
    directions: ?directions.Directions = null,
    matrix: ?Matrix.Values = null,
    isochrone: ?Isochrone.Values = null,
    status: ?Status.Values = null,
    expansion: ?Expansion.Values = null,
    warnings: []const Warning = &.{},
};

pub fn respond(a: Allocator, res: *http.Response, options: *const request.Options, parts: Parts, deadline: io.Deadline) !void {
    const fields = options.pbf_fields orelse Fields.usual(options.action);
    const message: Api.Values = .{
        .trip = if (fields.trip) if (parts.trip) |trip| try mirror.values(a, trip, deadline) else null else null,
        .directions = if (fields.directions) if (parts.directions) |found| try mirror.values(a, found, deadline) else null else null,
        .matrix = if (fields.matrix) parts.matrix else null,
        .isochrone = if (fields.isochrone) parts.isochrone else null,
        .status = if (fields.status) parts.status else null,
        .expansion = if (fields.expansion) parts.expansion else null,
        .info = if (parts.warnings.len != 0) .{ .warnings = parts.warnings } else null,
    };
    const size = try Api.encodedSize(message, deadline);
    // The options are the first field of the message. They go back in the
    // bytes they came in.
    var head: [16]u8 = undefined;
    var start: protobuf.wire.BufferWriter = .init(&head);
    if (fields.options) {
        try protobuf.wire.writeVarint(&start, protobuf.wire.tagValue(1, .length_delimited));
        try protobuf.wire.writeVarint(&start, options.pbf_options.len);
    }
    const prefix = head[0..start.written];
    const own = if (fields.options) options.pbf_options else "";
    const body = try a.alloc(u8, prefix.len + own.len + size);
    @memcpy(body[0..prefix.len], prefix);
    @memcpy(body[prefix.len..][0..own.len], own);
    _ = try Api.encode(body[prefix.len + own.len ..], message, deadline);
    res.body = .fromOwnedSlice(body);
    res.content_type = mime_type;
}

pub const Request = struct {
    action: request.Action,
    /// The options as the document of a JSON request.
    document: json.Value,
    fields: ?Fields,
    /// The options as they were sent.
    options: []const u8,
};

/// Read the options of an `Api` message. A field that JSON requests do not
/// have is left out: it is one that Valhalla fills in itself.
pub fn read(a: Allocator, from_path: ?request.Action, body: []const u8, deadline: io.Deadline) !Request {
    const message = try Api.decode(body, deadline);
    const reader: Reader = .{ .a = a, .deadline = deadline };
    var sent: std.ArrayList(u8) = .empty;
    var records = message.records();
    while (try records.next(deadline)) |record| {
        if (record.number == 1 and record.value == .length_delimited) try sent.appendSlice(a, record.value.length_delimited);
    }
    const options = (try message.get("options", deadline)) orelse
        return .{ .action = from_path orelse .no_action, .document = .{ .object = .empty }, .fields = null, .options = "" };
    const action = from_path orelse actionOf(try options.get("action", deadline));
    var fields: ?Fields = null;
    if (try options.get("pbf_field_selector", deadline)) |selected| fields = .{
        .options = try selected.get("options", deadline),
        .trip = try selected.get("trip", deadline),
        .directions = try selected.get("directions", deadline),
        .matrix = try selected.get("matrix", deadline),
        .isochrone = try selected.get("isochrone", deadline),
        .status = try selected.get("status", deadline),
        .expansion = try selected.get("expansion", deadline),
    };
    return .{
        .action = action,
        .document = .{ .object = try reader.document(options, action) },
        .fields = fields,
        .options = sent.items,
    };
}

fn actionOf(value: wire.Options_Action) request.Action {
    const name = std.enums.tagName(wire.Options_Action, value) orelse return .no_action;
    return std.meta.stringToEnum(request.Action, name) orelse .no_action;
}

/// How one scalar field is spelled in JSON.
const Rule = struct {
    number: protobuf.wire.FieldNumber,
    kind: enum { boolean, unsigned, signed, float, double, text, name },
    /// Zero, false and "" say something only if the message can tell them
    /// from an absent field.
    explicit: bool,
    key: []const u8,
    names: []const []const u8 = &.{},
};

const Spelling = struct { []const u8, []const u8, ?type };

fn same(comptime name: []const u8) Spelling {
    return .{ name, name, null };
}

/// The JSON names of an enum are those of `Names`, in the same order.
fn rulesOf(comptime Message: type, comptime fields: []const Spelling) [fields.len]Rule {
    @setEvalBranchQuota(200_000);
    var result: [fields.len]Rule = undefined;
    for (fields, &result) |spelling, *rule| {
        const field = for (Message.schema) |field| {
            if (std.mem.eql(u8, field.name, spelling[0])) break field;
        } else @compileError("no field " ++ spelling[0]);
        rule.* = .{
            .number = field.number,
            .kind = switch (field.kind) {
                .bool => .boolean,
                .uint32 => .unsigned,
                .int32 => .signed,
                .float => .float,
                .double => .double,
                .string => .text,
                .enumeration => .name,
                else => @compileError("no rule for " ++ spelling[0]),
            },
            .explicit = field.presence == .optional,
            .key = spelling[1],
            .names = if (field.kind == .enumeration) namesOf(spelling[2] orelse field.enum_type) else &.{},
        };
    }
    return result;
}

fn namesOf(comptime E: type) []const []const u8 {
    const tags = std.meta.fieldNames(E);
    var names: [tags.len][]const u8 = undefined;
    // A trailing underscore keeps a name apart from a C++ or Zig keyword.
    for (tags, &names) |tag, *name| name.* = std.mem.trimEnd(u8, tag, "_");
    const result = names;
    return &result;
}

/// Every costing option is spelled as its field, except the type of bicycle
/// or pedestrian.
fn costingFields() []const Spelling {
    var result: []const Spelling = &.{};
    for (wire.Costing_Options.schema) |field| {
        if (field.presence == .repeated or field.kind == .message or std.mem.startsWith(u8, field.name, "filter_")) continue;
        result = result ++ [_]Spelling{.{ field.name, if (std.mem.eql(u8, field.name, "transport_type")) "type" else field.name, null }};
    }
    return result;
}

const option_rules = rulesOf(wire.Options, &.{
    same("units"),
    same("language"),
    same("directions_type"),
    same("format"),
    same("id"),
    same("jsonp"),
    same("encoded_polyline"),
    same("range"),
    same("verbose"),
    .{ "costing_type", "costing", null },
    same("resample_distance"),
    same("polygons"),
    same("denoise"),
    same("generalize"),
    same("show_locations"),
    same("shape_match"),
    same("use_timestamps"),
    same("shape_format"),
    same("alternates"),
    same("guidance_views"),
    same("height_precision"),
    same("roundabout_exits"),
    same("linear_references"),
    same("prioritize_bidirectional"),
    same("skip_opposites"),
    .{ "expansion_action", "action", null },
    same("reverse"),
    same("matrix_locations"),
    same("banner_instructions"),
    same("elevation_interval"),
    same("voice_instructions"),
    same("dedupe"),
    same("admin_crossings"),
    same("turn_lanes"),
});
const trace_rules = rulesOf(wire.Options, &.{
    same("gps_accuracy"),
    same("search_radius"),
    same("turn_penalty_factor"),
    same("breakage_distance"),
    same("interpolation_distance"),
});
const costing_rules = blk: {
    @setEvalBranchQuota(200_000);
    break :blk rulesOf(wire.Costing_Options, costingFields());
};
const limit_rules = rulesOf(wire.HierarchyLimits, &.{ same("max_up_transitions"), .{ "expand_within_dist", "expand_within_distance", null } });
const contour_rules = rulesOf(wire.Contour, &.{ same("time"), same("color"), same("distance") });
const tile_rules = rulesOf(wire.Tile, &.{ same("x"), same("y"), same("z") });
const place_rules = rulesOf(common.LatLng, &.{ same("lat"), .{ "lng", "lon", null } });
const display_rules = rulesOf(common.LatLng, &.{ .{ "lat", "display_lat", null }, .{ "lng", "display_lon", null } });
const location_rules = rulesOf(common.Location, &.{
    same("heading"),
    same("name"),
    same("street"),
    same("date_time"),
    same("heading_tolerance"),
    same("node_snap_tolerance"),
    same("minimum_reachability"),
    same("minimum_inbound_reachability"),
    same("minimum_outbound_reachability"),
    same("radius"),
    same("accuracy"),
    same("time"),
    same("search_cutoff"),
    same("street_side_tolerance"),
    same("street_side_max_distance"),
    same("preferred_layer"),
    .{ "preferred_side", "preferred_side", request.PreferredSide },
    .{ "street_side_cutoff", "street_side_cutoff", request.RoadClass },
    .{ "waiting_secs", "waiting", null },
});
const filter_rules = rulesOf(common.SearchFilter, &.{
    .{ "min_road_class", "min_road_class", request.RoadClass },
    .{ "max_road_class", "max_road_class", request.RoadClass },
    same("exclude_tunnel"),
    same("exclude_bridge"),
    same("exclude_ramp"),
    same("exclude_closures"),
    same("exclude_toll"),
    same("exclude_ferry"),
    same("level"),
    same("exclude_steps"),
    same("exclude_restricted"),
});

const Reader = struct {
    a: Allocator,
    deadline: io.Deadline,

    fn document(self: *const Reader, options: wire.Options.View, action: request.Action) !Object {
        const a = self.a;
        var doc: Object = .empty;
        try self.scalars(&doc, options, &option_rules);

        var trace: Object = .empty;
        try self.scalars(&trace, options, &trace_rules);
        if (trace.count() != 0) try doc.put(a, "trace_options", .{ .object = trace });

        const time = @backingInt(try options.get("date_time_type", self.deadline));
        if (time > 0) {
            var when: Object = .empty;
            try when.put(a, "type", .{ .integer = time - 1 });
            if (try options.get("date_time", self.deadline)) |value| try when.put(a, "value", .{ .string = value });
            try doc.put(a, "date_time", .{ .object = when });
        }

        const filter = try options.get("filter_action", self.deadline);
        if (filter != .no_action) {
            var filters: Object = .empty;
            if (std.enums.tagName(wire.FilterAction, filter)) |name| try filters.put(a, "action", .{ .string = name });
            try filters.put(a, "attributes", try self.texts(try options.get("filter_attributes", self.deadline)));
            try doc.put(a, "filters", .{ .object = filters });
        }

        inline for (.{ "locations", "sources", "targets", "exclude_locations", "shape", "trace" }) |key| {
            var places = self.list();
            var all = try options.get(key, self.deadline);
            while (try all.next(self.deadline)) |place| try places.append(.{ .object = try self.location(place, action) });
            if (places.items.len != 0) try doc.put(a, key, .{ .array = places });
        }

        var contours = self.list();
        var lines = try options.get("contours", self.deadline);
        while (try lines.next(self.deadline)) |line| {
            var contour: Object = .empty;
            try self.scalars(&contour, line, &contour_rules);
            try contours.append(.{ .object = contour });
        }
        if (contours.items.len != 0) try doc.put(a, "contours", .{ .array = contours });

        var properties = self.list();
        var asked = try options.get("expansion_properties", self.deadline);
        while (try asked.next(self.deadline)) |property| {
            if (std.enums.tagName(wire.Options_ExpansionProperties, property)) |name| try properties.append(.{ .string = name });
        }
        if (properties.items.len != 0) try doc.put(a, "expansion_properties", .{ .array = properties });

        if (try options.get("tile_xyz", self.deadline)) |tile| {
            var square: Object = .empty;
            try self.scalars(&square, tile, &tile_rules);
            try doc.put(a, "tile", .{ .object = square });
        }
        if (try options.get("tile_options", self.deadline)) |tile| {
            var layers: Object = .empty;
            try layers.put(a, "exclude_layers", try self.texts(try tile.get("exclude_layers", self.deadline)));
            try doc.put(a, "tile_options", .{ .object = layers });
        }

        var modes: Object = .empty;
        var costings = try options.get("costings", self.deadline);
        while (try costings.next(self.deadline)) |entry| {
            const mode: wire.Costing_Type = @fromBackingInt(try entry.get("key", self.deadline));
            const name = modeName(mode) orelse continue;
            const costing = (try entry.get("value", self.deadline)) orelse continue;
            const chosen = (try costing.get("options", self.deadline)) orelse continue;
            try modes.put(a, name, .{ .object = try self.costingOptions(chosen) });
        }
        if (modes.count() != 0) try doc.put(a, "costing_options", .{ .object = modes });

        var recostings = self.list();
        var others = try options.get("recostings", self.deadline);
        while (try others.next(self.deadline)) |costing| {
            var item: Object = if (try costing.get("options", self.deadline)) |chosen| try self.costingOptions(chosen) else .empty;
            if (modeName(try costing.get("type", self.deadline))) |name| try item.put(a, "costing", .{ .string = name });
            if (try costing.get("name", self.deadline)) |name| try item.put(a, "name", .{ .string = name });
            try recostings.append(.{ .object = item });
        }
        if (recostings.items.len != 0) try doc.put(a, "recostings", .{ .array = recostings });

        try self.polygons(&doc, options);
        try self.costLines(&doc, options);
        return doc;
    }

    fn costingOptions(self: *const Reader, options: wire.Costing_Options.View) !Object {
        const a = self.a;
        var result: Object = .empty;
        try self.scalars(&result, options, &costing_rules);

        var limits: Object = .empty;
        var levels = try options.get("hierarchy_limits", self.deadline);
        while (try levels.next(self.deadline)) |entry| {
            const limit = (try entry.get("value", self.deadline)) orelse continue;
            var level: Object = .empty;
            try self.scalars(&level, limit, &limit_rules);
            const key = try std.fmt.allocPrint(a, "{d}", .{try entry.get("key", self.deadline)});
            try limits.put(a, key, .{ .object = level });
        }
        if (limits.count() != 0) try result.put(a, "hierarchy_limits", .{ .object = limits });

        var filters: Object = .empty;
        inline for (.{ "stop", "operator", "route" }) |kind| {
            const action = try options.get("filter_" ++ kind ++ "_action", self.deadline);
            if (action != .no_action) if (std.enums.tagName(wire.FilterAction, action)) |name| {
                var filter: Object = .empty;
                try filter.put(a, "action", .{ .string = name });
                try filter.put(a, "ids", try self.texts(try options.get("filter_" ++ kind ++ "_ids", self.deadline)));
                try filters.put(a, kind ++ "s", .{ .object = filter });
            };
        }
        if (filters.count() != 0) try result.put(a, "filters", .{ .object = filters });
        return result;
    }

    fn location(self: *const Reader, place: common.Location.View, action: request.Action) !Object {
        const a = self.a;
        var result: Object = .empty;
        if (try place.get("ll", self.deadline)) |point| try self.scalars(&result, point, &place_rules);
        try self.scalars(&result, place, &location_rules);
        if (try place.get("display_ll", self.deadline)) |point| try self.scalars(&result, point, &display_rules);
        if (try place.get("skip_ranking_candidates", self.deadline)) try result.put(a, "rank_candidates", .{ .bool = false });
        if (try place.get("search_filter", self.deadline)) |chosen| {
            var filter: Object = .empty;
            try self.scalars(&filter, chosen, &filter_rules);
            try result.put(a, "search_filter", .{ .object = filter });
        }
        // The message cannot tell a break from an unset type. The points of
        // a trace are breaks only if they have a time, as in Valhalla.
        const kind = @backingInt(try place.get("type", self.deadline));
        if (action != .trace_route or result.contains("time")) {
            if (std.enums.fromInt(request.LocationType, kind)) |stop| if (stop != .@"break" or action == .trace_route)
                try result.put(a, "type", .{ .string = @tagName(stop) });
        }
        return result;
    }

    fn polygons(self: *const Reader, doc: *Object, options: wire.Options.View) !void {
        const a = self.a;
        var levels = try options.get("exclude_levels", self.deadline);
        var rings = self.list();
        var all = try options.get("exclude_polygons", self.deadline);
        while (try all.next(self.deadline)) |ring| {
            var points = self.list();
            var coords = try ring.get("coords", self.deadline);
            while (try coords.next(self.deadline)) |point| try points.append(try self.pair(point));
            var floors = self.list();
            if (try levels.next(self.deadline)) |chosen| {
                var each = try chosen.get("levels", self.deadline);
                while (try each.next(self.deadline)) |level| try floors.append(.{ .float = try finite(level) });
            }
            if (floors.items.len == 0) {
                try rings.append(.{ .array = points });
                continue;
            }
            var outer = self.list();
            try outer.append(.{ .array = points });
            var properties: Object = .empty;
            try properties.put(a, "levels", .{ .array = floors });
            try rings.append(try self.feature("Polygon", outer, properties));
        }
        if (rings.items.len != 0) try doc.put(a, "exclude_polygons", .{ .array = rings });
    }

    fn costLines(self: *const Reader, doc: *Object, options: wire.Options.View) !void {
        const a = self.a;
        var features = self.list();
        var all = try options.get("cost_factor_lines", self.deadline);
        while (try all.next(self.deadline)) |line| {
            var points = self.list();
            var shape = try line.get("shape", self.deadline);
            while (try shape.next(self.deadline)) |place| {
                const point = (try place.get("ll", self.deadline)) orelse return error.InvalidOptions;
                try points.append(try self.pair(point));
            }
            var properties: Object = .empty;
            try properties.put(a, "factor", .{ .float = try finite(try line.get("cost_factor", self.deadline)) });
            if (try line.get("allow_types", self.deadline) != 0) {
                var kinds = self.list();
                try kinds.append(.{ .string = "all" });
                try properties.put(a, "allow_types", .{ .array = kinds });
            }
            try features.append(try self.feature("LineString", points, properties));
        }
        if (features.items.len != 0) try doc.put(a, "linear_cost_factors", .{ .array = features });
    }

    fn feature(self: *const Reader, kind: []const u8, coordinates: std.json.Array, properties: Object) !json.Value {
        var geometry: Object = .empty;
        try geometry.put(self.a, "type", .{ .string = kind });
        try geometry.put(self.a, "coordinates", .{ .array = coordinates });
        var result: Object = .empty;
        try result.put(self.a, "type", .{ .string = "Feature" });
        try result.put(self.a, "geometry", .{ .object = geometry });
        try result.put(self.a, "properties", .{ .object = properties });
        return .{ .object = result };
    }

    fn pair(self: *const Reader, point: common.LatLng.View) !json.Value {
        var result = self.list();
        try result.append(.{ .float = try finite((try point.get("lng", self.deadline)) orelse 0) });
        try result.append(.{ .float = try finite((try point.get("lat", self.deadline)) orelse 0) });
        return .{ .array = result };
    }

    fn texts(self: *const Reader, all: anytype) !json.Value {
        var values = all;
        var result = self.list();
        while (try values.next(self.deadline)) |text| try result.append(.{ .string = text });
        return .{ .array = result };
    }

    fn list(self: *const Reader) std.json.Array {
        return .init(self.a);
    }

    fn scalars(self: *const Reader, object: *Object, view: anytype, rules: []const Rule) !void {
        var records = view.records();
        while (try records.next(self.deadline)) |record| {
            for (rules) |*rule| {
                if (rule.number == record.number) break try self.scalar(object, rule, record.value);
            }
        }
    }

    noinline fn scalar(self: *const Reader, object: *Object, rule: *const Rule, value: protobuf.wire.Value) !void {
        const found: json.Value = switch (rule.kind) {
            .boolean => .{ .bool = switch (value) {
                .varint => |bits| bits != 0,
                else => return,
            } },
            .unsigned => .{ .integer = switch (value) {
                .varint => |bits| @as(u32, @truncate(bits)),
                else => return,
            } },
            .signed, .name => .{ .integer = switch (value) {
                .varint => |bits| @as(i32, @bitCast(@as(u32, @truncate(bits)))),
                else => return,
            } },
            .float => .{ .float = switch (value) {
                .fixed32 => |bits| try finite(@as(f32, @bitCast(bits))),
                else => return,
            } },
            .double => .{ .float = switch (value) {
                .fixed64 => |bits| try finite(@as(f64, @bitCast(bits))),
                else => return,
            } },
            .text => .{ .string = switch (value) {
                .length_delimited => |text| text,
                else => return,
            } },
        };
        const unset = !rule.explicit and switch (found) {
            .bool => |set| !set,
            .integer => |number| number == 0,
            .float => |number| number == 0,
            .string => |text| text.len == 0,
            else => unreachable,
        };
        const spelled: ?json.Value = if (unset)
            null
        else if (rule.kind != .name)
            found
        else if (found.integer >= 0 and found.integer < rule.names.len)
            .{ .string = rule.names[@intCast(found.integer)] }
        else
            null;
        if (spelled) |set| try object.put(self.a, rule.key, set) else _ = object.orderedRemove(rule.key);
    }
};

fn modeName(mode: wire.Costing_Type) ?[]const u8 {
    return std.mem.trimEnd(u8, std.enums.tagName(wire.Costing_Type, mode) orelse return null, "_");
}

/// JSON has no way to say infinity or not-a-number, and nothing after this
/// expects them.
fn finite(value: f64) error{InvalidOptions}!f64 {
    return if (std.math.isFinite(value)) value else error.InvalidOptions;
}

const testing = std.testing;

fn encoded(a: Allocator, options: wire.Options.Values) ![]u8 {
    const message: Api.Values = .{ .options = options };
    return Api.encode(try a.alloc(u8, try Api.encodedSize(message, io.Deadline.none)), message, io.Deadline.none);
}

fn expectDocument(expected: []const u8, path: []const u8, options: wire.Options.Values) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const found = try read(a, request.Action.fromPath(path), try encoded(a, options), .none);
    try testing.expectEqualStrings(expected, try std.json.Stringify.valueAlloc(a, found.document, .{}));
}

test "the options of a message as a JSON request" {
    try expectDocument(
        \\{"units":"miles","language":"de-DE","costing":"auto","alternates":0,"date_time":{"type":1,"value":"2026-12-28T08:00"},"filters":{"action":"include","attributes":["edge.names"]},"locations":[{"lat":52.5,"lon":5.25,"heading":90,"name":"Home","radius":0,"preferred_side":"opposite","display_lat":52.25,"display_lon":5.5,"rank_candidates":false,"search_filter":{"max_road_class":"primary","exclude_tunnel":true,"exclude_closures":false}},{"lat":52,"lon":5,"waiting":60,"type":"via"}],"costing_options":{"auto":{"use_tolls":0,"shortest":true,"hierarchy_limits":{"1":{"max_up_transitions":8}}},"bicycle":{"type":"road"}}}
    , "/route", .{
        .units = .miles,
        .language = "de-DE",
        .costing_type = .auto_,
        .alternates = 0,
        .date_time_type = .depart_at,
        .date_time = "2026-12-28T08:00",
        .filter_action = .include,
        .filter_attributes = &.{"edge.names"},
        .locations = &.{
            .{
                .ll = .{ .lat = 52.5, .lng = 5.25 },
                .heading = 90,
                .name = "Home",
                .radius = 0,
                .preferred_side = .opposite,
                .display_ll = .{ .lat = 52.25, .lng = 5.5 },
                .skip_ranking_candidates = true,
                .search_filter = .{ .max_road_class = .kPrimary, .exclude_tunnel = true, .exclude_closures = false },
            },
            .{ .ll = .{ .lat = 52, .lng = 5 }, .waiting_secs = 60, .type = .kVia },
        },
        .costings = &.{
            .{ .key = 10, .value = .{ .type = .auto_, .options = .{ .use_tolls = 0, .shortest = true, .hierarchy_limits = &.{.{ .key = 1, .value = .{ .max_up_transitions = 8 } }} } } },
            .{ .key = 1, .value = .{ .type = .bicycle, .options = .{ .transport_type = "road" } } },
        },
    });
}

test "the points of a trace, areas, lines and other costings as a JSON request" {
    try expectDocument(
        \\{"costing":"pedestrian","shape_match":"map_snap","trace_options":{"gps_accuracy":4},"shape":[{"lat":1,"lon":2},{"lat":1,"lon":3,"time":5,"type":"break"}],"recostings":[{"walking_speed":2,"costing":"pedestrian","name":"slow"}],"exclude_polygons":[[[1,2],[3,4]],{"type":"Feature","geometry":{"type":"Polygon","coordinates":[[[5,6]]]},"properties":{"levels":[1.5]}}],"linear_cost_factors":[{"type":"Feature","geometry":{"type":"LineString","coordinates":[[1,2]]},"properties":{"factor":0.5,"allow_types":["all"]}}]}
    , "/trace_route", .{
        .costing_type = .pedestrian,
        .shape_match = .map_snap,
        .gps_accuracy = 4,
        .shape = &.{ .{ .ll = .{ .lat = 1, .lng = 2 } }, .{ .ll = .{ .lat = 1, .lng = 3 }, .time = 5 } },
        .recostings = &.{.{ .type = .pedestrian, .name = "slow", .options = .{ .walking_speed = 2 } }},
        .exclude_polygons = &.{
            .{ .coords = &.{ .{ .lng = 1, .lat = 2 }, .{ .lng = 3, .lat = 4 } } },
            .{ .coords = &.{.{ .lng = 5, .lat = 6 }} },
        },
        .exclude_levels = &.{ .{}, .{ .levels = &.{1.5} } },
        .cost_factor_lines = &.{.{ .shape = &.{.{ .ll = .{ .lng = 1, .lat = 2 } }}, .cost_factor = 0.5, .allow_types = 1 }},
    });
}

test "a protobuf request is checked like a JSON one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The path names the action, and the message does when it does not.
    const sent = try encoded(a, .{
        .action = .isochrone,
        .costing_type = .auto_,
        .format = .pbf,
        .locations = &.{.{ .ll = .{ .lat = 52, .lng = 185 } }},
        .contours = &.{.{ .time = 10 }},
        .pbf_field_selector = .{ .options = true, .trip = true },
    });
    const options = (try request.parseProtobuf(a, "/", sent, .none)).ok;
    try testing.expectEqual(request.Action.isochrone, options.action);
    try testing.expectEqual(request.Format.pbf, options.format);
    try testing.expectEqual(-175, options.locations[0].lng);
    try testing.expectEqual(10, options.contours[0].minutes.?);
    try testing.expectEqual(Fields{ .options = true, .trip = true }, options.pbf_fields.?);
    try testing.expectEqualSlices(u8, sent[sent.len - options.pbf_options.len ..], options.pbf_options);
    try testing.expectEqual(request.Action.route, (try request.parseProtobuf(a, "/route", sent, .none)).ok.action);

    const invalid = [_]struct { []const u8, u16 }{
        .{ "\x0a", 103 },
        .{ try encoded(a, .{ .elevation_interval = std.math.nan(f32) }), 103 },
        .{ try encoded(a, .{ .locations = &.{.{ .ll = .{ .lat = 1 } }} }), 130 },
        .{ try encoded(a, .{ .locations = &.{.{ .ll = .{ .lat = 91, .lng = 0 } }} }), 130 },
    };
    for (invalid) |case| try testing.expectEqual(case[1], (try request.parseProtobuf(a, "/route", case[0], .none)).failure.code);
    const failed = (try request.parseProtobuf(a, "/route", try encoded(a, .{ .format = .pbf, .locations = &.{.{}} }), .none)).failure;
    try testing.expectEqual(.pbf, failed.format);
    // A message without options is a request without any.
    try testing.expectEqual(request.Action.route, (try request.parseProtobuf(a, "/route", "", .none)).ok.action);
}
