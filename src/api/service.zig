//! The Valhalla-compatible service: routes HTTP requests to actions and
//! answers errors exactly as upstream does.
//!
//! Ported from src/worker.cc (`ParseApi`, `serialize_error`, `to_response`)
//! and the action check in src/loki/worker.cc (Valhalla 3.9.3). Actions
//! register a handler; an action without one answers error 107 (Not
//! Implemented) until its issue lands.

const std = @import("std");
const Share = @import("../infra/crew.zig").Share;
const http = @import("../server/http.zig");
const request = @import("request.zig");
const errors = @import("errors.zig");
const json_writer = @import("json_writer.zig");
const mvt = @import("../tiles/mvt.zig");
const pbf = @import("pbf.zig");
const regions = @import("regions.zig");
const responses_mod = @import("responses.zig");
const traffic_live = @import("../traffic/live.zig");
const Allocator = std.mem.Allocator;

pub const Action = request.Action;
pub const Options = request.Options;
const exclusions = @import("exclusions.zig");
const photon = @import("photon.zig");
const nominatim = @import("nominatim.zig");

/// Service limits from `service_limits` in valhalla.json (defaults as in
/// scripts/valhalla_build_config).
pub const Limits = struct {
    skadi_max_shape: usize = 750_000,
    skadi_min_resample: f32 = 10.0,
    exclusions: exclusions.Limits = .{},
    linear_costs: @import("../snap/linear.zig").Limits = .{},
    tile: TileLimits = .{},
    trace: TraceLimits = .{},
    route: RouteLimits = .{},
    isochrone: IsochroneLimits = .{},
    centroid: CentroidLimits = .{},
    /// A request for more alternates gets this many.
    max_alternates: u32 = 2,
    /// A matrix with a pair further apart than this many metres ignores
    /// the time of day. Upstream's default turns timed matrices off.
    max_timedep_distance_matrix: u32 = 0,
    allow_hard_exclusions: bool = false,
    /// How to find the streets of a place that does not say.
    places: @import("../snap/search.zig").Defaults = .{},
};

pub const CostingLimits = struct { max_distance: f32, max_locations: usize, max_matrix_distance: f32 = 0, max_matrix_location_pairs: usize = 0 };

/// Limits with a costing's own defaults, which apply to every key its
/// configuration leaves out.
pub fn CostingDefaults(comptime max_distance: f32, comptime max_locations: usize, comptime max_matrix_distance: f32, comptime max_pairs: usize) type {
    return struct {
        max_distance: f32 = max_distance,
        max_locations: usize = max_locations,
        max_matrix_distance: f32 = max_matrix_distance,
        max_matrix_location_pairs: usize = max_pairs,
    };
}

/// Metres that a trip with other parts may walk at its ends or between them.
pub const PedestrianLimits = struct {
    const defaults: CostingDefaults(250_000, 50, 200_000, 2500) = .{};
    max_distance: f32 = defaults.max_distance,
    max_locations: usize = defaults.max_locations,
    max_matrix_distance: f32 = defaults.max_matrix_distance,
    max_matrix_location_pairs: usize = defaults.max_matrix_location_pairs,
    min_multimodal_walking_distance: u32 = 1,
    max_multimodal_walking_distance: u32 = 10_000,
};

pub const RouteLimits = struct {
    auto: CostingDefaults(5_000_000, 20, 400_000, 2500) = .{},
    bus: CostingDefaults(5_000_000, 50, 400_000, 2500) = .{},
    taxi: CostingDefaults(5_000_000, 20, 400_000, 2500) = .{},
    truck: CostingDefaults(5_000_000, 20, 400_000, 2500) = .{},
    pedestrian: PedestrianLimits = .{},
    bicycle: CostingDefaults(500_000, 50, 200_000, 2500) = .{},
    motor_scooter: CostingDefaults(500_000, 50, 200_000, 2500) = .{},
    motorcycle: CostingDefaults(500_000, 50, 200_000, 2500) = .{},
    transit: CostingDefaults(500_000, 50, 200_000, 2500) = .{},
    multimodal: CostingDefaults(500_000, 50, 0, 0) = .{},
    bikeshare: CostingDefaults(500_000, 50, 200_000, 2500) = .{},

    pub fn of(self: RouteLimits, costing: request.Costing) CostingLimits {
        return switch (costing) {
            .none => .{ .max_distance = 0, .max_locations = 0 },
            .auto_pedestrian => .{ .max_distance = 5_000_000, .max_locations = 2 },
            inline else => |mode| .{
                .max_distance = @field(self, @tagName(mode)).max_distance,
                .max_locations = @field(self, @tagName(mode)).max_locations,
                .max_matrix_distance = @field(self, @tagName(mode)).max_matrix_distance,
                .max_matrix_location_pairs = @field(self, @tagName(mode)).max_matrix_location_pairs,
            },
        };
    }
};

pub const TileLimits = struct {
    min_zoom: [8]u8 = .{ 7, 7, 8, 11, 11, 12, 13, 14 },
    max_age: []const u8 = "1800",
    allow_verbose: bool = false,
};

pub const IsochroneLimits = struct {
    max_contours: usize = 4,
    /// Minutes.
    max_time_contour: u32 = 120,
    /// Kilometres.
    max_distance_contour: u32 = 200,
    /// Metres between any two locations.
    max_distance: f32 = 25_000,
    max_locations: usize = 1,
};

pub const CentroidLimits = struct {
    /// Metres between any two locations.
    max_distance: f32 = 200_000,
    max_locations: usize = 5,
};

pub const TraceLimits = struct {
    max_distance: f32 = 200_000,
    max_gps_accuracy: f32 = 100,
    max_search_radius: f32 = 100,
    max_shape: usize = 16_000,
    max_alternates: u32 = 3,
    max_alternates_shape: usize = 100,
};

pub const TraceDefaults = struct {
    sigma_z: f32 = @import("../match/emission.zig").Model.default_sigma_z,
    gps_accuracy: f32 = 5,
    beta: f32 = 3,
    max_route_distance_factor: f32 = 5,
    max_route_time_factor: f32 = 5,
    max_search_radius: f32 = 100,
    breakage_distance: f32 = 2000,
    interpolation_distance: f32 = 10,
    search_radius: f32 = 50,
    turn_penalty_factor: f32 = 0,
};

pub const TraceSettings = struct {
    default: TraceDefaults = .{},
    customizable: []const []const u8 = &.{ "search_radius", "turn_penalty_factor", "gps_accuracy", "interpolation_distance" },

    pub fn value(self: TraceSettings, comptime name: []const u8, override: ?f32) f32 {
        if (override) |set| {
            for (self.customizable) |key| {
                if (std.mem.eql(u8, key, name)) return set;
            }
        }
        return @field(self.default, name);
    }
};

pub const Reply = struct {
    status: u16 = 200,
    content_type: []const u8 = "application/json;charset=utf-8",
};

/// An action handler writes its successful response body and returns, or
/// returns a failure that the service serializes.
pub const ActionFn = *const fn (svc: *Service, ctx: *http.Ctx, options: *Options, res: *http.Response) Allocator.Error!?errors.Failure;

/// Actions in the order upstream's default `loki.actions` lists them; this
/// order is visible in error 106's message.
pub const action_order = [_]Action{ .locate, .route, .height, .sources_to_targets, .optimized_route, .isochrone, .trace_route, .trace_attributes, .transit_available, .expansion, .centroid, .status, .tile };

/// The names of all actions by their number, for the log and `/metrics`.
pub const action_names = blk: {
    var names: [std.enums.values(Action).len + 2][]const u8 = undefined;
    for (std.enums.values(Action)) |action| names[@backingInt(action)] = if (action == .no_action) "none" else @tagName(action);
    names[photon_number] = "photon";
    names[nominatim_number] = "nominatim";
    break :blk names;
};
const photon_number = std.enums.values(Action).len;
const nominatim_number = photon_number + 1;

/// From where on a request is heavy. Routes, heights and tiles never are,
/// while isochrones, centroids and expansions always are.
pub const Heaviness = struct {
    /// Pairs of a matrix, also of the one behind `/optimized_route`.
    matrix_pairs: usize = 100,
    /// Points of a trace. An encoded one counts as a point for each four
    /// characters.
    trace_points: usize = 1000,
};

/// The live speeds of a graph that are new enough to count.
pub fn liveSpeedsOf(view: *const @import("../graph/reader.zig").View) ?traffic_live.View {
    return view.speedOverlays(@intCast(@max(0, io.wallSeconds())), traffic_live.default_max_age_seconds).view;
}

pub const Service = struct {
    limits: Limits = .{},
    heaviness: Heaviness = .{},
    /// Answers to requests that may come again.
    responses: ?*responses_mod.Cache = null,
    actions: []const Action = &action_order,
    handlers: [14]?ActionFn = @splat(null),
    /// The source of heights, an `elevation.Source`.
    state: ?*anyopaque = null,
    graph: ?*const @import("../graph/reader.zig").View = null,
    /// Metrics that guide searches, for graphs with a hierarchy.
    metrics: ?*@import("../accel/cache.zig").Cache = null,
    /// Guides to places that many routes go to.
    guides: ?*@import("../accel/kept.zig").Cache = null,
    blocks: ?*@import("../graph/blocks.zig").Blocks = null,
    /// Answers under `/photon` and `/nominatim`.
    geocoder: ?*const @import("../geocode/root.zig").Geocoder = null,
    transit_coverage: ?*const @import("../graph/transit_coverage.zig").Index = null,
    tileset_last_modified: u32 = 0,
    /// The graphs that can be replaced. The fields above are then filled in
    /// for each request, once it is known which of them it is about.
    graphs: []const regions.Region = &.{},
    /// The one that this request uses.
    held: ?@import("dataset.zig").Current.Pinned = null,
    allow_status_verbose: bool = false,
    trace: TraceSettings = .{},
    /// Threads that one matrix request may use.
    matrix_threads: usize = 1,

    /// Requests that can be answered with what an earlier one got. The ones
    /// left out take no longer than looking for them.
    fn keyOf(self: *const Service, req: *const http.Request) ?responses_mod.Key {
        switch (Action.fromPath(req.path) orelse return null) {
            .route, .sources_to_targets, .optimized_route, .isochrone, .trace_route, .trace_attributes, .centroid, .expansion => {},
            else => return null,
        }
        if (req.method != .GET and req.method != .POST) return null;
        return .{ .target = req.target, .body = req.body, .encoded = isEncoded(req), .traffic = self.trafficState() orelse return null };
    }

    /// A number for the observations that searches use now and for the
    /// incidents, zero without any. Null while they are being changed.
    fn trafficState(self: *const Service) ?u64 {
        const view = self.graph orelse return 0;
        const live = view.live_traffic orelse return 0;
        const state = live.metadata() orelse return null;
        // Old speeds count no more, but the incidents do.
        return state.epoch *| 2 | @intFromBool(self.liveSpeeds() != null);
    }

    /// The live speeds that are new enough to count.
    pub fn liveSpeeds(self: *const Service) ?traffic_live.View {
        return liveSpeedsOf(self.graph orelse return null);
    }

    /// Whether the answer stays the same while the traffic does. It does not
    /// if it depends on the time of day.
    fn isRepeatable(self: *const Service, options: *const request.Options) bool {
        var timed = options.date_time_type != .no_time;
        if (options.date_time_type == .current) return false;
        for ([_][]const request.Location{ options.locations, options.sources, options.targets, options.shape }) |places| for (places) |place| {
            const text = place.date_time orelse continue;
            if (std.mem.eql(u8, text, "current")) return false;
            timed = true;
        };
        // Live speeds count less the further away the departure is.
        return !timed or (self.trafficState() != null and self.liveSpeeds() == null);
    }

    /// The threads for a matrix or an isochrone of this request.
    pub fn share(self: *const Service, ctx: *const http.Ctx) Share {
        const given = ctx.share orelse return .{ .most = self.matrix_threads };
        return .{ .most = @min(given.most, self.matrix_threads), .crew = given.crew };
    }

    fn isHeavy(self: *const Service, options: *const request.Options) bool {
        return switch (options.action) {
            .sources_to_targets => options.sources.len *| options.targets.len > self.heaviness.matrix_pairs,
            .optimized_route => options.locations.len *| options.locations.len > self.heaviness.matrix_pairs,
            .trace_route, .trace_attributes => @max(options.shape.len, if (options.encoded_polyline) |text| text.len / 4 else 0) > self.heaviness.trace_points,
            .isochrone, .centroid, .expansion => true,
            else => false,
        };
    }

    /// The heights that `state` leads to, if the server has any.
    pub fn elevation(self: *const Service) ?@import("../elevation/root.zig").Source {
        const source: *const @import("../elevation/root.zig").Source = @ptrCast(@alignCast(self.state orelse return null));
        return source.*;
    }

    pub fn register(self: *Service, action: Action, f: ActionFn) void {
        self.handlers[@backingInt(action)] = f;
    }

    pub fn handler(self: *Service) http.Handler {
        return .{ .context = self, .handle = handleHttp };
    }

    fn handleHttp(context: *anyopaque, ctx: *http.Ctx, req: *const http.Request, res: *http.Response) void {
        const self: *Service = @ptrCast(@alignCast(context));
        self.handle(ctx, req, res);
    }

    /// Dispatch the same request and error handling for HTTP and the one-shot CLI.
    pub fn handle(self: *Service, ctx: *http.Ctx, req: *const http.Request, res: *http.Response) void {
        if (self.geocoder) |places| {
            const apis = .{ .{ photon, photon_number }, .{ nominatim, nominatim_number } };
            inline for (apis) |api| if (std.mem.startsWith(u8, req.path, api[0].prefix ++ "/")) {
                ctx.record.action = api[1];
                defer ctx.record.mark(.answer);
                return api[0].handle(places, ctx, req, res) catch {
                    res.status = 413;
                    res.body.clearRetainingCapacity();
                };
            };
        }
        if (self.graphs.len == 0) return self.answer(ctx, req, res);
        var bound = self.*;
        defer if (bound.held) |pinned| pinned.release();
        if (self.graphs.len == 1) bound.use(self.graphs[0].datasets.pin(ctx.worker_id));
        bound.answer(ctx, req, res);
    }

    fn use(self: *Service, pinned: @import("dataset.zig").Current.Pinned) void {
        self.held = pinned;
        pinned.dataset.apply(self);
    }

    /// What decides whether an answer may be kept.
    const Seen = struct {
        repeatable: bool = false,
        /// The state of the traffic before the search.
        traffic: ?u64 = null,
    };

    fn answer(self: *Service, ctx: *http.Ctx, req: *const http.Request, res: *http.Response) void {
        if (self.responses == null and self.graphs.len < 2) return self.compute(ctx, req, res, null);
        if (self.wasAnswered(ctx, req, res)) {
            ctx.record.action = @backingInt(Action.fromPath(req.path).?);
            ctx.record.cached = true;
            return ctx.record.mark(.answer);
        }
        const began = io.monotonicNs();
        var seen: Seen = .{};
        self.compute(ctx, req, res, &seen);
        const cache = self.responses orelse return;
        if (ctx.deferred or !seen.repeatable) return;
        const key = self.keyOf(req) orelse return;
        _ = cache.counters.misses.fetchAdd(1, .monotonic);
        // Other statuses are about the server or the time that was left.
        if ((res.status != 200 and res.status != 400) or ctx.arena.cap_exceeded) return;
        if (io.monotonicNs() - began < cache.least_ns) return;
        // The search may have seen both the old and the new speeds.
        if (seen.traffic == key.traffic) cache.keep(key, res);
    }

    /// Send an answer that was kept, from whichever graph it is.
    fn wasAnswered(self: *const Service, ctx: *http.Ctx, req: *const http.Request, res: *http.Response) bool {
        if (self.responses) |cache| return cache.answer(self.keyOf(req) orelse return false, res) catch false;
        for (self.graphs) |region| {
            const pinned = region.datasets.pin(ctx.worker_id);
            defer pinned.release();
            var bound = self.*;
            pinned.dataset.apply(&bound);
            if (bound.responses != null and bound.wasAnswered(ctx, req, res)) return true;
        }
        return false;
    }

    fn compute(self: *Service, ctx: *http.Ctx, req: *const http.Request, res: *http.Response, seen: ?*Seen) void {
        self.dispatch(ctx, req, res, seen) catch {
            // Out of request memory: a plain 413 (the arena cap was hit).
            res.status = 413;
            res.body.clearRetainingCapacity();
        };
    }

    fn dispatch(self: *Service, ctx: *http.Ctx, req: *const http.Request, res: *http.Response, seen: ?*Seen) Allocator.Error!void {
        const a = res.gpa;
        defer ctx.record.mark(.answer);
        ctx.record.action = @backingInt(request.Action.fromPath(req.path) orelse .no_action);
        if (req.method != .GET and req.method != .POST) return writeError(a, res, .{ .code = 101 }, .json);

        const encoded = isEncoded(req);
        var query: std.ArrayList(request.QueryParam) = .empty;
        for (req.query) |q| try query.append(a, .{ .key = q.key, .value = q.value });
        const native_height = self.handlers[@backingInt(Action.height)] == &@import("height_action.zig").handle;
        const attempt = if (encoded)
            request.parseProtobuf(a, req.path, req.body, ctx.deadline)
        else
            request.parseHttpWithin(a, req.path, query.items, req.body, native_height, ctx.deadline);
        // A request that is refused spent its time here too.
        ctx.record.mark(.parse);
        const parsed = attempt catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.DeadlineExceeded => {
                res.status = 504;
                return;
            },
        };
        var options = switch (parsed) {
            .failure => |f| return switch (f.format) {
                .json => writeError(a, res, f, .json),
                .osrm => writeError(a, res, f, .osrm),
                .pbf => writePbfError(a, res, f, request.Action.fromPath(req.path) orelse .no_action),
            },
            .ok => |o| o,
        };
        ctx.record.action = @backingInt(options.action);
        if (std.mem.indexOfScalar(Action, self.actions, options.action) == null)
            return writeError(a, res, .{ .code = 106, .extra = try supportedList(a, self.actions) }, options.format);
        if ((options.exclude_polygons.len != 0 or options.exclude_locations.len != 0) and usesGraphCosting(options.action)) {
            const failure = exclusions.validate(a, self.limits.exclusions, options.exclude_polygons, options.exclude_locations.len, ctx.deadline) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.DeadlineExceeded => {
                    res.status = 504;
                    return;
                },
            };
            if (failure) |f| return writeFailure(a, res, f, &options);
        }
        const f = self.handlers[@backingInt(options.action)] orelse
            return writeFailure(a, res, .{ .code = 107, .extra = @tagName(options.action) }, &options);
        // Monitors have to hear from a busy server.
        const place: http.Place = if (self.isHeavy(&options)) ctx.place() else if (ctx.overdue and options.action != .status) .refused else .now;
        switch (place) {
            .now => {},
            .later => return,
            .refused => {
                try writeFailure(a, res, .{ .code = 198 }, &options);
                return res.addHeader("Retry-After: 1");
            },
        }
        if (self.graphs.len > 1 and isOnOneGraph(options.action)) {
            const choice = regions.choose(self.graphs, ctx.worker_id, ctx.arena, &options, self.limits.places.search_cutoff, ctx.deadline) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.DeadlineExceeded => {
                    res.status = 504;
                    return;
                },
                else => return writeFailure(a, res, .{ .code = 199 }, &options),
            };
            switch (choice) {
                .graph => |pinned| self.use(pinned),
                .failure => |failure| return writeFailure(a, res, failure, &options),
            }
        }
        if (seen) |before| before.* = .{ .repeatable = self.isRepeatable(&options), .traffic = self.trafficState() };
        if (try f(self, ctx, &options, res)) |failure| {
            res.body.clearRetainingCapacity();
            res.extra_headers.clearRetainingCapacity();
            return writeFailure(a, res, failure, &options);
        }
        if (options.action == .tile and res.status == 200 and std.mem.eql(u8, res.content_type, mvt.mime_type)) {
            try res.addHeader("Vary: Accept-Encoding");
            if (res.body.items.len != 0 and acceptsGzip(req.header("Accept-Encoding") orelse "")) {
                const zipped = mvt.gzip(a, res.body.items, ctx.deadline) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.DeadlineExceeded => {
                        res.body.clearRetainingCapacity();
                        res.status = 504;
                        return;
                    },
                };
                res.body.deinit(a);
                res.body = .fromOwnedSlice(zipped);
                try res.addHeader("Content-Encoding: gzip");
            }
        }
    }
};

/// The others need no graph, or look at all of them.
fn isOnOneGraph(action: Action) bool {
    return switch (action) {
        .status, .height, .tile, .transit_available => false,
        else => true,
    };
}

fn isEncoded(req: *const http.Request) bool {
    return std.mem.eql(u8, req.header("Content-Type") orelse return false, pbf.mime_type);
}

fn acceptsGzip(header: []const u8) bool {
    var encodings = std.mem.splitScalar(u8, header, ',');
    var wildcard = false;
    while (encodings.next()) |encoding| {
        var parts = std.mem.splitScalar(u8, encoding, ';');
        const token = std.mem.trim(u8, parts.first(), " \t");
        const explicit = std.ascii.eqlIgnoreCase(token, "gzip");
        if (!explicit and !std.mem.eql(u8, token, "*")) continue;
        var acceptable = true;
        if (parts.next()) |parameter| {
            var quality = std.mem.splitScalar(u8, parameter, '=');
            const key = std.mem.trim(u8, quality.first(), " \t");
            const value = std.mem.trim(u8, quality.next() orelse "", " \t");
            const q = std.fmt.parseFloat(f32, value) catch 0;
            acceptable = std.ascii.eqlIgnoreCase(key, "q") and quality.next() == null and q > 0 and q <= 1;
        }
        if (explicit) return acceptable;
        wildcard = acceptable;
    }
    return wildcard;
}

fn usesGraphCosting(action: Action) bool {
    return switch (action) {
        .route, .locate, .sources_to_targets, .optimized_route, .isochrone, .trace_route, .trace_attributes, .expansion, .centroid => true,
        else => false,
    };
}

fn supportedList(a: Allocator, actions: []const Action) Allocator.Error![]const u8 {
    var s: std.ArrayList(u8) = .empty;
    for (actions) |act| try s.print(a, "'/{s}' ", .{@tagName(act)});
    return s.items;
}

/// `serialize_error`: JSON {error_code, error, status_code, status} (the
/// key order upstream's output has), the OSRM error body for format=osrm.
pub fn writeError(a: Allocator, res: *http.Response, failure: errors.Failure, format: request.Format) Allocator.Error!void {
    const e = errors.lookup(failure.code);
    res.status = e.http_code;
    res.content_type = "application/json;charset=utf-8";
    res.body.clearRetainingCapacity();
    if (format == .osrm) return res.body.appendSlice(a, e.osrm);
    const message = if (failure.extra.len > 0) try std.fmt.allocPrint(a, "{s}: {s}", .{ e.message, failure.extra }) else e.message;
    var w = json_writer.Writer.init(a, &res.body);
    try w.beginObject();
    try w.field("error_code", @as(u64, e.code));
    try w.field("error", message);
    try w.field("status_code", @as(u64, e.http_code));
    try w.field("status", errors.httpReason(e.http_code));
    try w.endObject();
}

fn writeFailure(a: Allocator, res: *http.Response, failure: errors.Failure, options: *const request.Options) Allocator.Error!void {
    if (options.format == .pbf) return writePbfError(a, res, failure, options.action);
    return writeError(a, res, failure, options.format);
}

fn writePbfError(a: Allocator, res: *http.Response, failure: errors.Failure, action: Action) Allocator.Error!void {
    const api = @import("proto/api.zig").Api;
    const e = failure.entry();
    const message = if (failure.extra.len > 0) try std.fmt.allocPrint(a, "{s}: {s}", .{ e.message, failure.extra }) else e.message;
    const level = if (e.http_code >= 500) "error" else "warn";
    const worker = switch (e.code) {
        0...199, 300...399 => "loki",
        400...500 => "thor",
        else => "odin",
    };
    const key = try std.fmt.allocPrint(a, "{t}.{s}.{s}.{s}", .{ action, level, worker, e.statsd_key });
    const wire: api.Values = .{ .info = .{
        .errors = &.{.{ .code = e.code, .description = message }},
        .statistics = &.{.{ .key = key, .value = 1 }},
    } };
    const need = api.encodedSize(wire, io.Deadline.none) catch unreachable;
    const buffer = try a.alloc(u8, need);
    res.body = .fromOwnedSlice(api.encode(buffer, wire, io.Deadline.none) catch unreachable);
    res.status = e.http_code;
    res.content_type = pbf.mime_type;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const io = @import("../infra/io.zig");
const memory = @import("../infra/arena.zig");
const metrics = @import("../server/metrics.zig");

fn get(port: u16, raw: []const u8, buf: []u8) ![]const u8 {
    const s = try io.Stream.connect(io.Address.loopback(port));
    defer s.close();
    try s.writeAll(raw);
    var got: usize = 0;
    while (true) {
        const n = try s.read(buf[got..]);
        if (n == 0) break;
        got += n;
    }
    return buf[0..got];
}

fn body(resp: []const u8) []const u8 {
    return resp[std.mem.indexOf(u8, resp, "\r\n\r\n").? + 4 ..];
}

test "every action path is reachable by GET and POST; errors match upstream" {
    var svc: Service = .{};
    var server = http.Server.init(testing.allocator, .{ .address = .loopback_any_port, .threads = 1 }, svc.handler());
    try server.start();
    defer server.stop();
    var buf: [8192]u8 = undefined;

    for (action_order) |act| {
        const query_json = switch (act) {
            .tile => "%7B%22tile%22%3A%7B%22x%22%3A0%2C%22y%22%3A0%2C%22z%22%3A0%7D%7D",
            .expansion => "%7B%22action%22%3A%22route%22%7D",
            else => "%7B%7D",
        };
        const g = try std.fmt.bufPrint(buf[4096..], "GET /{s}?json={s} HTTP/1.1\r\nConnection: close\r\n\r\n", .{ @tagName(act), query_json });
        const r = try get(server.port, g, buf[0..4096]);
        try testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 501"));
        try testing.expect(std.mem.indexOf(u8, body(r), "\"error_code\":107") != null);
        const body_json = switch (act) {
            .tile => "{\"tile\":{\"x\":0,\"y\":0,\"z\":0}}",
            .expansion => "{\"action\":\"route\"}",
            else => "{}",
        };
        const p = try std.fmt.bufPrint(buf[4096..], "POST /{s} HTTP/1.1\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ @tagName(act), body_json.len, body_json });
        try testing.expect(std.mem.startsWith(u8, try get(server.port, p, buf[0..4096]), "HTTP/1.1 501"));
    }

    const unknown = try get(server.port, "GET /nope HTTP/1.1\r\nConnection: close\r\n\r\n", &buf);
    try testing.expect(std.mem.startsWith(u8, unknown, "HTTP/1.1 404"));
    try testing.expectEqualStrings(
        "{\"error_code\":106,\"error\":\"Try any of: '/locate' '/route' '/height' '/sources_to_targets' '/optimized_route' '/isochrone' '/trace_route' '/trace_attributes' '/transit_available' '/expansion' '/centroid' '/status' '/tile' \",\"status_code\":404,\"status\":\"Not Found\"}",
        body(unknown),
    );

    const bad_json = try get(server.port, "POST /route HTTP/1.1\r\nContent-Length: 5\r\nConnection: close\r\n\r\n{nope", &buf);
    try testing.expect(std.mem.startsWith(u8, bad_json, "HTTP/1.1 400"));
    try testing.expectEqualStrings("{\"error_code\":100,\"error\":\"Failed to parse json request\",\"status_code\":400,\"status\":\"Bad Request\"}", body(bad_json));

    const method = try get(server.port, "DELETE /route HTTP/1.1\r\nConnection: close\r\n\r\n", &buf);
    try testing.expect(std.mem.startsWith(u8, method, "HTTP/1.1 405"));

    const costing = try get(server.port, "GET /route?json=%7B%22costing%22%3A%22rocket%22%7D HTTP/1.1\r\nConnection: close\r\n\r\n", &buf);
    try testing.expectEqualStrings("{\"error_code\":125,\"error\":\"No costing method found: 'rocket'\",\"status_code\":400,\"status\":\"Bad Request\"}", body(costing));
}

test "a refused request tells where its time went" {
    var arena: memory.Arena = .init(testing.allocator, .{});
    defer arena.deinit();
    var scratch: memory.Arena = .init(testing.allocator, .{});
    defer scratch.deinit();
    var svc: Service = .{};
    var spaces: [64 * 1024]u8 = @splat(' ');
    spaces[spaces.len - 1] = '{';
    const Refusal = struct { body: []const u8, status: u16 };
    for ([_]Refusal{
        .{ .body = &spaces, .status = 400 },
        .{ .body = "{\"costing\":\"rocket\"}", .status = 400 },
        .{ .body = "{}", .status = 501 },
    }) |refusal| {
        arena.reset();
        var ctx: http.Ctx = .{ .worker_id = 0, .arena = &arena, .scratch = &scratch, .deadline = .none, .record = .{ .last_ns = io.monotonicNs() } };
        const req: http.Request = .{ .method = .POST, .target = "/route", .path = "/route", .query = &.{}, .headers = &.{}, .body = refusal.body, .keep_alive = false };
        var res: http.Response = .{ .gpa = arena.allocator() };
        const began = ctx.record.last_ns;
        svc.handle(&ctx, &req, &res);
        try testing.expectEqual(refusal.status, res.status);
        const parse = ctx.record.phase_ns[@backingInt(metrics.Phase.parse)];
        const answer = ctx.record.phase_ns[@backingInt(metrics.Phase.answer)];
        try testing.expect(parse > 0);
        // Together they are all of the time.
        try testing.expectEqual(ctx.record.last_ns - began, parse + answer);
    }
}

test "osrm format errors use the OSRM body" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var res: http.Response = .{ .gpa = testing.allocator, .body = out };
    defer res.body.deinit(testing.allocator);
    try writeError(testing.allocator, &res, .{ .code = 171 }, .osrm);
    try testing.expectEqual(@as(u16, 400), res.status);
    try testing.expect(std.mem.indexOf(u8, res.body.items, "\"code\":\"NoSegment\"") != null);
}

test "transit availability returns false without a timetable and validates locations" {
    var svc: Service = .{};
    svc.register(.transit_available, @import("transit_available_action.zig").handle);
    var server = http.Server.init(testing.allocator, .{ .address = .loopback_any_port, .threads = 1 }, svc.handler());
    try server.start();
    defer server.stop();
    var buf: [2048]u8 = undefined;
    var raw: [1024]u8 = undefined;
    const payload =
        \\{"locations":[{"lat":42.0803851,"lon":-71.0390241},{"lat":42.1,"lon":-71.1,"radius":-1},{"lat":42.1,"lon":-71.1,"radius":2.6}]}
    ;
    const post = try std.fmt.bufPrint(&raw, "POST /transit_available HTTP/1.1\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ payload.len, payload });
    const response = try get(server.port, post, &buf);
    try testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 200"));
    try testing.expectEqualStrings(
        \\[{"input_lat":42.080385,"input_lon":-71.039024,"radius":0,"istransit":false},{"input_lat":42.1,"input_lon":-71.1,"radius":4294967295,"istransit":false},{"input_lat":42.1,"input_lon":-71.1,"radius":2,"istransit":false}]
    , body(response));
    const missing = try get(server.port, "GET /transit_available?json=%7B%7D HTTP/1.1\r\nConnection: close\r\n\r\n", &buf);
    try testing.expect(std.mem.startsWith(u8, missing, "HTTP/1.1 400"));
    try testing.expect(std.mem.indexOf(u8, body(missing), "\"error_code\":120") != null);
}
