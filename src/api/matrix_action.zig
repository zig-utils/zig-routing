// Ported from src/loki/matrix_action.cc, src/thor/matrix_action.cc,
// src/tyr/matrix_serializer.cc and valhalla/thor/matrixalgorithm.h
// (Valhalla 3.9.3).
//! The /sources_to_targets endpoint for the street costings.
const std = @import("std");
const costing = @import("../costing/root.zig");
const geo = @import("../geo/root.zig");
const graph = @import("../graph/root.zig");
const guide = @import("../accel/guide.zig");
const snap = @import("../snap/root.zig");
const candidates = @import("../snap/search.zig");
const linear_snap = @import("../snap/linear.zig");
const http = @import("../server/http.zig");
const io = @import("../infra/io.zig");
const Arena = @import("../infra/arena.zig").Arena;
const search = @import("../search/search.zig");
const Recorder = @import("../search/record.zig").Recorder;
const matrix = @import("../search/matrix.zig");
const share = @import("../search/share.zig");
const endpoints = @import("../search/endpoints.zig");
const sweep = @import("../search/sweep.zig");
const service = @import("service.zig");
const request = @import("request.zig");
const errors = @import("errors.zig");
const shape = @import("shape.zig");
const osrm = @import("osrm.zig");
const pbf = @import("pbf.zig");
const proto = @import("proto/matrix.zig");
const street_route = @import("street_route.zig");
const Writer = @import("json_writer.zig").Writer;
const Warning = @import("proto/info.zig").CodedDescription.Values;
const Share = @import("../infra/crew.zig").Share;
const Allocator = std.mem.Allocator;
const View = graph.reader.View;

pub const Query = struct {
    share: Share,
    /// Every source, then every target. Filled by the search.
    correlated: *[]const candidates.PathLocation,
};

pub fn handle(svc: *service.Service, ctx: *http.Ctx, options: *request.Options, res: *http.Response) Allocator.Error!?errors.Failure {
    const view = svc.graph orelse return .{ .code = 171 };
    return run(svc, view, ctx, options, res, null) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Cancelled, error.DeadlineExceeded => blk: {
            res.body.clearRetainingCapacity();
            res.status = 504;
            break :blk null;
        },
        error.InvalidClassFactor => errors.negative_cost,
        error.NoCandidates => .{ .code = 171 },
        else => blk: {
            std.log.err("/sources_to_targets failed ({t})", .{err});
            break :blk .{ .code = 499 };
        },
    };
}

pub fn run(svc: *const service.Service, view: *const View, ctx: *http.Ctx, options: *request.Options, res: *http.Response, recorder: ?*Recorder) !?errors.Failure {
    const a = ctx.arena.allocator();
    const control: search.Control = .{ .deadline = ctx.deadline, .client = ctx.client };
    if (try validate(a, options, svc.limits, control)) |failure| return failure;
    if (!street_route.served(options.costing) and options.costing != .bikeshare) return .{ .code = 107, .extra = @tagName(options.costing) };
    switch (options.format) {
        .json, .osrm, .pbf => {},
        else => return .{ .code = 107, .extra = @tagName(options.format) },
    }

    var found = switch (try compute(svc, view, ctx, options, recorder, control)) {
        .ok => |found| found,
        .failure => |failure| return failure,
    };
    const correlated = found.correlated;
    const result = &found.matrix;
    defer result.deinit();

    const algorithm = Algorithm.of(options);
    if (options.matrix_locations) |count| {
        if (algorithm == .costmatrix) {
            try options.warnings.append(a, 211);
        } else try nearest(a, result.cells, count);
    }
    if (!svc.limits.allow_hard_exclusions and street_route.hardExclusion(options.costing_options orelse .null)) try options.warnings.append(a, 208);
    const warnings = try street_route.responseWarnings(a, options.warnings.items, found.clamped, found.failed_lines, control);
    switch (options.format) {
        .osrm => {
            const from = try places(a, view, options.sources, correlated[0..options.sources.len], control);
            const to = try places(a, view, options.targets, correlated[options.sources.len..], control);
            try osrm.table(a, &res.body, from, to, result.cells, @tagName(algorithm), control.deadline);
        },
        .pbf => try pbf.respond(a, res, options, .{ .matrix = try message(a, options, result.cells, correlated, algorithm, control), .warnings = warnings }, control.deadline),
        else => try json(a, &res.body, options, result.cells, correlated, algorithm, warnings, control),
    }
    return null;
}

pub const Computed = struct {
    /// The caller frees it.
    matrix: matrix.Matrix,
    /// Every source, then every target.
    correlated: []const candidates.PathLocation,
    clamped: []const costing.base.Warning,
    failed_lines: []const u8,
};

/// Fill the matrix of a request that keeps to its limits.
pub fn compute(svc: *const service.Service, view: *const View, ctx: *http.Ctx, options: *request.Options, recorder: ?*Recorder, control: search.Control) !union(enum) { ok: Computed, failure: errors.Failure } {
    const a = ctx.arena.allocator();
    var local_scratch = Arena.init(ctx.arena.backing, ctx.arena.options);
    defer local_scratch.deinit();
    const scratch = ctx.scratch orelse &local_scratch;
    const resolved: linear_snap.Resolved = if (options.linear_cost_factors.len == 0)
        .{}
    else switch (try linear_snap.resolve(view, a, scratch, options.linear_cost_factors, svc.limits.linear_costs, control)) {
        .ok => |features| features,
        .failure => |failure| return .{ .failure = failure },
    };
    var clamped: std.ArrayList(costing.base.Warning) = .empty;
    var correlated: []const candidates.PathLocation = &.{};
    const result = switch (try street_route.dispatch(.{
        .view = view,
        .arena = ctx.arena,
        .scratch = scratch,
        .options = options,
        .features = if (options.linear_cost_factors.len == 0) null else &resolved.costs,
        .metrics = svc.metrics,
        .control = control,
        .defaults = svc.limits.places,
        .record = &ctx.record,
        .recorder = recorder,
        .matrix = .{ .share = svc.share(ctx), .correlated = &correlated },
    }, &clamped)) {
        .matrix => |found| found,
        .failure => |failure| return .{ .failure = failure },
        .routes, .reach, .prepared => unreachable,
    };
    ctx.record.mark(.search);
    return .{ .ok = .{ .matrix = result, .correlated = correlated, .clamped = clamped.items, .failed_lines = resolved.failed } };
}

/// Called with the kernel of the request's costing.
pub fn fill(call: street_route.Call, kernel: anytype, query: Query, settings: guide.Settings, prices: ?sweep.Prices, metric: ?guide.Weights) !street_route.Outcome {
    const a = call.arena.allocator();
    const options = call.options;
    const defaults = call.defaults;
    const all = try std.mem.concat(a, request.Location, &.{ options.sources, options.targets });
    const correlated = switch (try snap.location.each(call.view, a, all, defaults, kernel, call.control.deadline)) {
        .ok => |found| found,
        .failure => |failure| return .{ .failure = failure },
    };
    query.correlated.* = correlated;
    try street_route.noteIgnoredFilters(a, options, correlated);
    const from = correlated[0..options.sources.len];
    const to = correlated[options.sources.len..];
    const excluded = try snap.exclusions.resolve(call.view, a, options, &.{}, defaults, kernel, call.control.deadline);
    const apart = try snap.location.apart(call.view, a, from, to, call.control.deadline);
    call.mark(.locate);
    return .{
        .matrix = try matrix.fill(call.arena.backing, call.arena.options, call.view, kernel, .{
            .sources = options.sources,
            .targets = options.targets,
            .from = from,
            .to = to,
            .settings = .{
                .search = .{
                    .costing = options.costing,
                    .excluded = excluded,
                },
                .defaults = defaults,
                .date_time_type = options.date_time_type,
                // Every cell leaves at the same moment.
                .now = io.wallSeconds(),
            },
            .guidance = settings,
            .metric = metric,
            .prices = prices,
            .apart = apart,
            .share = if (call.recorder == null) query.share else .{},
            .recorder = call.recorder,
            .shapes = options.shape_format != .no_shape,
        }, call.control),
    };
}

/// The cells of trips with bicycles of a bike share scheme. `walk` and `ride`
/// are parts as in `park.part`.
pub fn fillShared(call: street_route.Call, walk: anytype, ride: anytype, correlated: []const candidates.PathLocation) !matrix.Matrix {
    const a = call.arena.allocator();
    const options = call.options;
    const columns = options.targets.len;
    const from = correlated[0..options.sources.len];
    const to = correlated[options.sources.len..];
    const apart = try snap.location.apart(call.view, a, from, to, call.control.deadline);
    var result = try matrix.Matrix.init(call.arena.backing, options.sources.len * columns);
    errdefer result.deinit();
    const targets = try a.alloc(endpoints.Ranked, columns);
    for (to, targets) |place, *ranked| ranked.* = try endpoints.rank(a, place, .pedestrian, call.control);
    const row = try a.alloc(?endpoints.Ranked, columns);
    for (options.sources, from, 0..) |source, place, i| {
        var metres: f64 = 0;
        for (options.targets, targets, row, 0..) |target, ranked, *cell, j| {
            cell.* = if (apart) |pairs| (if (pairs[i * columns + j]) null else ranked) else ranked;
            metres = @max(metres, geo.PointLL.init(source.lng, source.lat).distance(.init(target.lng, target.lat)));
        }
        if (call.recorder) |recorder| recorder.tree = @intCast(i);
        try share.fill(call.arena, walk, ride, .{
            .from = try endpoints.rank(a, place, .pedestrian, call.control),
            .to = row,
            .metres = @floatCast(metres),
            .recorder = call.recorder,
        }, result.cells[i * columns ..][0..columns], call.control);
    }
    return result;
}

fn validate(a: Allocator, options: *request.Options, limits: service.Limits, control: search.Control) !?errors.Failure {
    if (options.sources.len == 0 or options.targets.len == 0) return .{ .code = 112 };
    if (options.costing == .none) return .{ .code = 124 };
    if (options.costing == .multimodal) return .{ .code = 140, .extra = @tagName(options.action) };
    const limit = limits.route.of(options.costing);
    if (try std.math.mul(usize, options.sources.len, options.targets.len) > limit.max_matrix_location_pairs)
        return .{ .code = 150, .extra = try std.fmt.allocPrint(a, "{d}.000000", .{limit.max_matrix_location_pairs}) };
    var furthest: f64 = 0;
    for (options.sources) |source| {
        try control.check();
        for (options.targets) |target| {
            const apart: f64 = @floatCast(@as(f32, @floatCast(geo.PointLL.init(source.lng, source.lat).distance(.init(target.lng, target.lat)))));
            if (apart > limit.max_matrix_distance)
                return .{ .code = 154, .extra = try std.fmt.allocPrint(a, "{d} meters", .{@trunc(limit.max_matrix_distance)}) };
            furthest = @max(furthest, apart);
        }
    }
    try settleTime(a, options, limits, furthest);
    // As in /route nothing has to reach a source or to leave a target.
    for (options.sources) |*source| {
        source.minimum_outbound_reachability = candidates.thresholds(source.*, limits.places).outbound;
        source.minimum_inbound_reachability = 0;
        source.minimum_reachability = null;
    }
    for (options.targets) |*target| {
        target.minimum_inbound_reachability = candidates.thresholds(target.*, limits.places).inbound;
        target.minimum_outbound_reachability = 0;
        target.minimum_reachability = null;
    }
    return null;
}

/// Decide whether the matrix depends on the time of day. The times come
/// with the sources, or with the targets for an arrival.
fn settleTime(a: Allocator, options: *request.Options, limits: service.Limits, furthest: f64) !void {
    var departs = false;
    var arrives = false;
    for (options.sources) |source| departs = departs or source.date_time != null;
    for (options.targets) |target| arrives = arrives or target.date_time != null;
    if (!departs and !arrives) {
        options.date_time_type = .no_time;
        return;
    }
    const limit: f64 = @floatFromInt(limits.max_timedep_distance_matrix);
    if (@trunc(furthest) > limit) {
        for (options.sources) |*source| source.date_time = null;
        for (options.targets) |*target| target.date_time = null;
        options.date_time_type = .no_time;
        if (limits.max_timedep_distance_matrix != 0) try options.warnings.append(a, 200);
        return;
    }
    if (departs) {
        if (options.date_time_type == .no_time or options.date_time_type == .arrive_by) options.date_time_type = .depart_at;
    } else options.date_time_type = .arrive_by;
}

/// The name that Valhalla would answer with. It also decides which fields
/// a verbose cell has. The cells come from the same search either way.
const Algorithm = enum {
    costmatrix,
    timedistancematrix,
    timedistancebssmatrix,

    fn of(options: *const request.Options) Algorithm {
        if (options.costing == .bikeshare) return .timedistancebssmatrix;
        if (options.date_time_type != .no_time) return .timedistancematrix;
        return switch (options.costing) {
            .pedestrian, .bicycle => if (options.sources.len <= 5 or options.targets.len <= 5) .timedistancematrix else .costmatrix,
            else => .costmatrix,
        };
    }
};

/// Keep the `count` cells of a single row or column that cost least.
fn nearest(a: Allocator, cells: []matrix.Cell, count: usize) !void {
    if (count >= cells.len) return;
    const order = try a.alloc(u32, cells.len);
    for (order, 0..) |*index, i| index.* = @intCast(i);
    std.sort.heap(u32, order, cells, struct {
        fn lessThan(all: []matrix.Cell, x: u32, y: u32) bool {
            if (all[x].found != all[y].found) return all[x].found;
            if (all[x].cost != all[y].cost) return all[x].cost < all[y].cost;
            return x < y;
        }
    }.lessThan);
    for (order[count..]) |index| cells[index] = .{};
}

const coordinate_precision = 6;
const default_precision = 3;

fn json(a: Allocator, out: *std.ArrayList(u8), options: *const request.Options, cells: []const matrix.Cell, correlated: []const candidates.PathLocation, algorithm: Algorithm, warnings: []const Warning, control: search.Control) !void {
    var writer: Writer = .init(a, out);
    const w = &writer;
    const scale: f64 = if (options.units == .miles) @as(f32, 0.000621371) else @as(f32, 0.001);
    const columns = options.targets.len;
    const shapes = options.shape_format != .no_shape and algorithm == .costmatrix;
    w.setPrecision(default_precision);
    try w.beginObject();
    if (options.verbose) {
        try w.beginArrayField("sources_to_targets");
        for (0..options.sources.len) |source| {
            try control.check();
            try w.beginArray();
            for (cells[source * columns ..][0..columns], 0..) |cell, target| {
                try w.beginObject();
                try w.field("from_index", source);
                try w.field("to_index", target);
                if (cell.found) {
                    try w.field("time", @as(u64, @intFromFloat(cell.secs)));
                    try w.field("distance", @as(f64, @floatFromInt(cell.metres)) * scale);
                    try w.field("cost", @as(f64, cell.cost));
                    if (cell.date_time) |text| try w.field("date_time", text);
                    if (cell.time_zone_offset) |text| try w.field("time_zone_offset", text);
                    if (cell.time_zone_name) |text| try w.field("time_zone_name", text);
                    if (algorithm == .costmatrix) {
                        const begin = try snapped(correlated[source], cell.begin);
                        const end = try snapped(correlated[options.sources.len + target], cell.end);
                        w.setPrecision(1);
                        try w.field("begin_heading", @as(f64, begin.heading));
                        try w.field("end_heading", @as(f64, end.heading));
                        w.setPrecision(coordinate_precision);
                        try w.field("begin_lat", begin.projected.lat);
                        try w.field("begin_lon", begin.projected.lng);
                        try w.field("end_lat", end.projected.lat);
                        try w.field("end_lon", end.projected.lng);
                        w.setPrecision(default_precision);
                    }
                    if (shapes) {
                        try w.key("shape");
                        try shape.write(a, w, cell.shape, options.shape_format, control.deadline);
                        w.setPrecision(default_precision);
                    }
                } else {
                    inline for (.{ "time", "distance", "cost" }) |name| {
                        try w.key(name);
                        try w.null_();
                    }
                }
                try w.endObject();
            }
            try w.endArray();
        }
        try w.endArray();
        w.setPrecision(coordinate_precision);
        try locations(w, "sources", options.sources, correlated[0..options.sources.len]);
        try locations(w, "targets", options.targets, correlated[options.sources.len..]);
    } else {
        try w.beginObjectField("sources_to_targets");
        inline for (.{ "durations", "distances", "shapes" }) |part| {
            if (comptime std.mem.eql(u8, part, "shapes")) if (!shapes) break;
            try w.beginArrayField(part);
            for (0..options.sources.len) |source| {
                try control.check();
                try w.beginArray();
                for (cells[source * columns ..][0..columns]) |cell| {
                    if (!cell.found) {
                        try w.null_();
                    } else if (comptime std.mem.eql(u8, part, "durations")) {
                        try w.uint(@intFromFloat(cell.secs));
                    } else if (comptime std.mem.eql(u8, part, "distances")) {
                        try w.float(@as(f64, @floatFromInt(cell.metres)) * scale);
                    } else try shape.write(a, w, cell.shape, options.shape_format, control.deadline);
                }
                try w.endArray();
            }
            try w.endArray();
        }
        try w.endObject();
    }
    try w.field("units", @tagName(options.units));
    try w.field("algorithm", @tagName(algorithm));
    if (options.id) |id| try w.field("id", id);
    if (warnings.len != 0) {
        try w.beginArrayField("warnings");
        for (warnings) |warning| {
            try w.beginObject();
            try w.field("code", warning.code);
            try w.field("text", warning.description);
            try w.endObject();
        }
        try w.endArray();
    }
    try w.endObject();
}

fn places(a: Allocator, view: *const View, asked: []const request.Location, found: []const candidates.PathLocation, control: search.Control) ![]const osrm.Place {
    const out = try a.alloc(osrm.Place, asked.len);
    for (asked, found, out) |location, correlation, *place| {
        try control.check();
        const edge = nearestEdge(correlation);
        const names = try view.namesWithOptions(edge.id, .{ .deadline = control.deadline });
        place.* = .{
            .asked = .init(location.lng, location.lat),
            .snapped = edge.projected,
            .name = if (names.count() != 0) (try names.valueAt(0)).text else "",
        };
    }
    return out;
}

/// What a protobuf matrix has for a pair that no street connects.
const no_cost: f32 = 99999999.9999;

fn message(a: Allocator, options: *const request.Options, cells: []const matrix.Cell, correlated: []const candidates.PathLocation, algorithm: Algorithm, control: search.Control) !proto.Matrix.Values {
    const Numbers = struct { distances: []u32, times: []f32, costs: []f32, from_indices: []u32, to_indices: []u32, second_pass: []bool };
    const Texts = struct { date_times: [][]const u8, time_zone_offsets: [][]const u8, time_zone_names: [][]const u8, shapes: [][]const u8 };
    const Ends = struct { begin_heading: []f32, end_heading: []f32, begin_lat: []f64, begin_lon: []f64, end_lat: []f64, end_lon: []f64 };
    const numbers = try columnsOf(Numbers, a, cells.len);
    const texts = try columnsOf(Texts, a, cells.len);
    // Only a verbose request gets where the cells start and end.
    const ends = try columnsOf(Ends, a, if (options.verbose) cells.len else 0);
    const columns = options.targets.len;
    for (cells, 0..) |cell, i| {
        if (i % 1024 == 0) try control.check();
        const source = i / columns;
        const target = i % columns;
        numbers.from_indices[i] = @intCast(source);
        numbers.to_indices[i] = @intCast(target);
        numbers.distances[i] = if (cell.found) cell.metres else @intFromFloat(no_cost);
        numbers.times[i] = if (cell.found) cell.secs else no_cost;
        numbers.costs[i] = if (cell.found) cell.cost else no_cost;
        numbers.second_pass[i] = !cell.found and algorithm == .costmatrix;
        texts.date_times[i] = cell.date_time orelse "";
        texts.time_zone_offsets[i] = cell.time_zone_offset orelse "";
        texts.time_zone_names[i] = cell.time_zone_name orelse "";
        texts.shapes[i] = if (algorithm != .costmatrix) "" else if (options.shape_format == .polyline5) try shape.polyline5(a, cell.shape, control.deadline) else cell.shape;
        if (!options.verbose) continue;
        ends.begin_heading[i] = std.math.floatMax(f32);
        ends.end_heading[i] = std.math.floatMax(f32);
        var begin: geo.PointLL = .invalid;
        var end: geo.PointLL = .invalid;
        if (cell.found and algorithm == .costmatrix) {
            const first = try snapped(correlated[source], cell.begin);
            const last = try snapped(correlated[options.sources.len + target], cell.end);
            ends.begin_heading[i] = first.heading;
            ends.end_heading[i] = last.heading;
            begin = first.projected;
            end = last.projected;
        }
        ends.begin_lat[i] = begin.lat;
        ends.begin_lon[i] = begin.lng;
        ends.end_lat[i] = end.lat;
        ends.end_lon[i] = end.lng;
    }
    return .{
        .algorithm = switch (algorithm) {
            .costmatrix => .CostMatrix,
            .timedistancematrix => .TimeDistanceMatrix,
            .timedistancebssmatrix => .TimeDistanceBSSMatrix,
        },
        .distances = numbers.distances,
        .times = numbers.times,
        .costs = numbers.costs,
        .from_indices = numbers.from_indices,
        .to_indices = numbers.to_indices,
        .second_pass = numbers.second_pass,
        .date_times = texts.date_times,
        .time_zone_offsets = texts.time_zone_offsets,
        .time_zone_names = texts.time_zone_names,
        .shapes = texts.shapes,
        .begin_heading = ends.begin_heading,
        .end_heading = ends.end_heading,
        .begin_lat = ends.begin_lat,
        .begin_lon = ends.begin_lon,
        .end_lat = ends.end_lat,
        .end_lon = ends.end_lon,
    };
}

fn columnsOf(comptime Columns: type, a: Allocator, count: usize) !Columns {
    var out: Columns = undefined;
    inline for (@typeInfo(Columns).@"struct".field_names) |name| {
        const column = &@field(out, name);
        column.* = try a.alloc(std.meta.Elem(@TypeOf(column.*)), count);
    }
    return out;
}

fn nearestEdge(correlation: candidates.PathLocation) candidates.PathEdge {
    return (if (correlation.edges.len != 0) correlation.edges else correlation.filtered_edges)[0];
}

fn snapped(location: candidates.PathLocation, edge: graph.format.EdgeId) !candidates.PathEdge {
    for ([_][]const candidates.PathEdge{ location.edges, location.filtered_edges }) |edges| {
        for (edges) |candidate| if (candidate.id == edge) return candidate;
    }
    return error.InvalidRoute;
}

fn locations(w: *Writer, comptime name: []const u8, asked: []const request.Location, found: []const candidates.PathLocation) !void {
    try w.beginArrayField(name);
    for (asked, found) |location, correlation| {
        const point = nearestEdge(correlation).projected;
        try w.beginObject();
        try w.field("lat", point.lat);
        try w.field("lon", point.lng);
        if (location.name) |text| if (text.len != 0) try w.field("name", text);
        try w.endObject();
    }
    try w.endArray();
}
