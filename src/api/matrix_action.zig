// Ported from src/loki/matrix_action.cc, src/thor/matrix_action.cc and
// src/tyr/matrix_serializer.cc (Valhalla 3.9.3).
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
const matrix = @import("../search/matrix.zig");
const sweep = @import("../search/sweep.zig");
const service = @import("service.zig");
const request = @import("request.zig");
const errors = @import("errors.zig");
const street_route = @import("street_route.zig");
const Writer = @import("json_writer.zig").Writer;
const Warning = @import("proto/info.zig").CodedDescription.Values;
const Allocator = std.mem.Allocator;
const View = graph.reader.View;

pub const Query = struct {
    threads: usize,
    /// Every source, then every target. Filled by the search.
    correlated: *[]const candidates.PathLocation,
};

pub fn handle(svc: *service.Service, ctx: *http.Ctx, options: *request.Options, res: *http.Response) Allocator.Error!?errors.Failure {
    const view = svc.graph orelse return .{ .code = 171 };
    return run(svc, view, ctx, options, res) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Cancelled, error.DeadlineExceeded => blk: {
            res.body.clearRetainingCapacity();
            res.status = 504;
            break :blk null;
        },
        error.NoCandidates => .{ .code = 171 },
        else => blk: {
            std.log.err("/sources_to_targets failed ({t})", .{err});
            break :blk .{ .code = 499 };
        },
    };
}

fn run(svc: *const service.Service, view: *const View, ctx: *http.Ctx, options: *request.Options, res: *http.Response) !?errors.Failure {
    const a = ctx.arena.allocator();
    const control: search.Control = .{ .deadline = ctx.deadline };
    if (try validate(a, options, svc.limits, control)) |failure| return failure;
    if (!street_route.served(options.costing)) return .{ .code = 107, .extra = @tagName(options.costing) };
    if (options.format != .json) return .{ .code = 107, .extra = @tagName(options.format) };

    var local_scratch = Arena.init(ctx.arena.backing, ctx.arena.options);
    defer local_scratch.deinit();
    const scratch = ctx.scratch orelse &local_scratch;
    const resolved: linear_snap.Resolved = if (options.linear_cost_factors.len == 0)
        .{}
    else switch (try linear_snap.resolve(view, a, scratch, options.linear_cost_factors, svc.limits.linear_costs, control)) {
        .ok => |features| features,
        .failure => |failure| return failure,
    };
    var clamped: std.ArrayList(costing.base.Warning) = .empty;
    var correlated: []const candidates.PathLocation = &.{};
    var result = switch (try street_route.dispatch(.{
        .view = view,
        .arena = ctx.arena,
        .scratch = scratch,
        .options = options,
        .features = if (options.linear_cost_factors.len == 0) null else &resolved.costs,
        .metrics = svc.metrics,
        .control = control,
        .matrix = .{ .threads = svc.matrix_threads, .correlated = &correlated },
    }, &clamped)) {
        .matrix => |found| found,
        .failure => |failure| return failure,
        .routes, .reach, .prepared => unreachable,
    };
    defer result.deinit();

    const algorithm = Algorithm.of(options);
    if (options.matrix_locations) |count| {
        if (algorithm == .costmatrix) {
            try options.warnings.append(a, 211);
        } else try nearest(a, result.cells, count);
    }
    if (!svc.limits.allow_hard_exclusions and street_route.hardExclusion(options.costing_options orelse .null)) try options.warnings.append(a, 208);
    try json(a, &res.body, options, result.cells, correlated, algorithm, try street_route.responseWarnings(a, options.warnings.items, clamped.items, resolved.failed, control), control);
    return null;
}

/// Called with the kernel of the request's costing.
pub fn fill(call: street_route.Call, kernel: anytype, query: Query, settings: guide.Settings, prices: ?sweep.Prices, metric: ?guide.Weights) !street_route.Outcome {
    const a = call.arena.allocator();
    const options = call.options;
    const defaults: candidates.Defaults = .{};
    const all = try std.mem.concat(a, request.Location, &.{ options.sources, options.targets });
    const correlated = switch (try snap.location.each(call.view, a, all, defaults, kernel, call.control.deadline)) {
        .ok => |found| found,
        .failure => |failure| return .{ .failure = failure },
    };
    query.correlated.* = correlated;
    try street_route.noteIgnoredFilters(a, options, correlated);
    const from = correlated[0..options.sources.len];
    const to = correlated[options.sources.len..];
    return .{
        .matrix = try matrix.fill(call.arena.backing, call.arena.options, call.view, kernel, .{
            .sources = options.sources,
            .targets = options.targets,
            .from = from,
            .to = to,
            .settings = .{
                .search = .{
                    .costing = options.costing,
                    .excluded = try snap.exclusions.resolve(call.view, a, options, &.{}, defaults, kernel, call.control.deadline),
                },
                .defaults = defaults,
                .date_time_type = options.date_time_type,
                // Every cell leaves at the same moment.
                .now = io.wallSeconds(),
            },
            .guidance = settings,
            .metric = metric,
            .prices = prices,
            .apart = try snap.location.apart(call.view, a, from, to, call.control.deadline),
            .threads = query.threads,
            .shapes = options.shape_format != .no_shape,
        }, call.control),
    };
}

fn validate(a: Allocator, options: *request.Options, limits: service.Limits, control: search.Control) !?errors.Failure {
    if (options.sources.len == 0) return .{ .code = 121 };
    if (options.targets.len == 0) return .{ .code = 122 };
    if (options.costing == .none) return .{ .code = 124 };
    if (options.costing == .multimodal) return .{ .code = 140, .extra = @tagName(options.action) };
    const limit = limits.route.of(options.costing);
    if (try std.math.mul(usize, options.sources.len, options.targets.len) > limit.max_matrix_location_pairs)
        return .{ .code = 150, .extra = try std.fmt.allocPrint(a, "{d}", .{limit.max_matrix_location_pairs}) };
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
        source.minimum_outbound_reachability = candidates.thresholds(source.*, .{}).outbound;
        source.minimum_inbound_reachability = 0;
        source.minimum_reachability = null;
    }
    for (options.targets) |*target| {
        target.minimum_inbound_reachability = candidates.thresholds(target.*, .{}).inbound;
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

    fn of(options: *const request.Options) Algorithm {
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
                        try writeShape(a, w, cell.shape, options.shape_format, control);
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
                    } else try writeShape(a, w, cell.shape, options.shape_format, control);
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

fn snapped(location: candidates.PathLocation, edge: graph.format.EdgeId) !candidates.PathEdge {
    for ([_][]const candidates.PathEdge{ location.edges, location.filtered_edges }) |edges| {
        for (edges) |candidate| if (candidate.id == edge) return candidate;
    }
    return error.InvalidRoute;
}

fn locations(w: *Writer, comptime name: []const u8, asked: []const request.Location, found: []const candidates.PathLocation) !void {
    try w.beginArrayField(name);
    for (asked, found) |location, correlation| {
        const edges = if (correlation.edges.len != 0) correlation.edges else correlation.filtered_edges;
        try w.beginObject();
        try w.field("lat", edges[0].projected.lat);
        try w.field("lon", edges[0].projected.lng);
        if (location.name) |text| if (text.len != 0) try w.field("name", text);
        try w.endObject();
    }
    try w.endArray();
}

fn writeShape(a: Allocator, w: *Writer, shape: []const u8, format: request.ShapeFormat, control: search.Control) !void {
    if (format == .polyline6 or format == .no_shape) return w.value(shape);
    var points: std.ArrayList(geo.PointLL) = .empty;
    defer points.deinit(a);
    var decoder = geo.polyline.Decoder(.polyline).initPrecision(shape, 6);
    while (try decoder.next()) |point| {
        if (points.items.len % 1024 == 0) try control.check();
        try points.append(a, .init(point.lng, point.lat));
    }
    if (format == .polyline5) {
        const text = try a.alloc(u8, geo.polyline.maxEncodedLen(.polyline, points.items.len));
        defer a.free(text);
        return w.value(text[0..try geo.polyline.encodeWithDeadline(.polyline, 5, points.items, text, control.deadline)]);
    }
    w.setPrecision(coordinate_precision);
    try w.beginObject();
    try w.field("type", "LineString");
    try w.beginArrayField("coordinates");
    for (points.items) |point| {
        try w.beginArray();
        try w.float(point.lng);
        try w.float(point.lat);
        try w.endArray();
    }
    try w.endArray();
    try w.endObject();
}
