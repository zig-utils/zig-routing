//! Startup configuration compatible with Valhalla 3.9.3.

const std = @import("std");
const zig_config = @import("zig_config");
const io = @import("io.zig");
const http = @import("../server/http.zig");
const service = @import("../api/service.zig");
const regions = @import("../api/regions.zig");
const OrderingKind = @import("../graph/format.zig").OrderingKind;

pub const Diagnostic = zig_config.Diagnostic;
pub const env_prefix = "ZR";
const places = (service.Limits{}).places;

pub const Config = struct {
    service_limits: ServiceLimits = .{},
    httpd: struct { service: HttpService = .{} } = .{},
    additional_data: struct { elevation: ?[]const u8 = null } = .{},
    loki: struct {
        actions: []const service.Action = &service.action_order,
        service_defaults: struct {
            radius: u32 = places.radius,
            minimum_reachability: u32 = places.minimum_reachability,
            search_cutoff: u32 = places.search_cutoff,
            node_snap_tolerance: f32 = places.node_snap_tolerance,
            street_side_tolerance: u32 = places.street_side_tolerance,
            street_side_max_distance: u32 = places.street_side_max_distance,
            heading_tolerance: u31 = places.heading_tolerance,
            mvt_min_zoom_road_class: [8]u8 = (service.TileLimits{}).min_zoom,
            mvt_max_age: []const u8 = (service.TileLimits{}).max_age,
        } = .{},
    } = .{},
    mjolnir: Mjolnir = .{},
    meili: service.TraceSettings = .{},
    zig_routing: ZigRouting = .{},

    pub const Mjolnir = struct {
        dataset_id: ?u64 = null,
        reclassify_links: ?bool = null,
        include_driveways: ?bool = null,
        include_construction: ?bool = null,
        include_platforms: ?bool = null,
        include_driving: ?bool = null,
        include_bicycle: ?bool = null,
        include_pedestrian: ?bool = null,
        keep_osm_node_ids: ?bool = null,
        keep_all_osm_node_ids: ?bool = null,
        import_bike_share_stations: ?bool = null,
        pedestrian_areas: ?bool = null,
        default_speeds_config: ?[]const u8 = null,
        data_processing: struct {
            infer_turn_channels: ?bool = null,
            infer_internal_intersections: ?bool = null,
            apply_country_overrides: ?bool = null,
            use_admin_db: ?bool = null,
            allow_alt_name: ?bool = null,
            use_direction_on_ways: ?bool = null,
            use_rest_area: ?bool = null,
            use_urban_tag: ?bool = null,
        } = .{},
    };

    pub const ServiceLimits = struct {
        max_timedep_distance: f32 = 500_000,
        max_radius: u32 = places.max_radius,
        max_reachability: u32 = places.max_reachability,
        max_exclude_locations: usize = 50,
        max_exclude_polygons_length: f32 = 10_000,
        max_exclude_polygons_vertices: usize = 100,
        min_linear_cost_factor: f32 = (service.Limits{}).linear_costs.min_factor,
        max_linear_cost_edges: usize = (service.Limits{}).linear_costs.max_edges,
        skadi: struct {
            max_shape: usize = (service.Limits{}).skadi_max_shape,
            min_resample: f32 = (service.Limits{}).skadi_min_resample,
        } = .{},
        tile: struct { allow_verbose: bool = false } = .{},
        trace: service.TraceLimits = .{},
        isochrone: service.IsochroneLimits = .{},
        centroid: service.CentroidLimits = .{},
        status: struct { allow_verbose: bool = false } = .{},
        allow_hard_exclusions: bool = false,
        max_alternates: u32 = (service.Limits{}).max_alternates,
        max_timedep_distance_matrix: u32 = (service.Limits{}).max_timedep_distance_matrix,
        auto: @FieldType(service.RouteLimits, "auto") = .{},
        bus: @FieldType(service.RouteLimits, "bus") = .{},
        taxi: @FieldType(service.RouteLimits, "taxi") = .{},
        truck: @FieldType(service.RouteLimits, "truck") = .{},
        pedestrian: @FieldType(service.RouteLimits, "pedestrian") = .{},
        bicycle: @FieldType(service.RouteLimits, "bicycle") = .{},
        motor_scooter: @FieldType(service.RouteLimits, "motor_scooter") = .{},
        motorcycle: @FieldType(service.RouteLimits, "motorcycle") = .{},
        transit: @FieldType(service.RouteLimits, "transit") = .{},
        multimodal: @FieldType(service.RouteLimits, "multimodal") = .{},
        bikeshare: @FieldType(service.RouteLimits, "bikeshare") = .{},
    };

    pub const HttpService = struct {
        listen: []const u8 = "tcp://*:8002",
        timeout_seconds: i64 = -1,
        drain_seconds: u32 = 28,
    };

    pub const Build = struct {
        inputs: []const []const u8 = &.{},
        gtfs_inputs: []const []const u8 = &.{},
        edge_key_hash: ?bool = null,
        dem_dir: ?[]const u8 = null,
        timezone_geojson: ?[]const u8 = null,
        timezone_rules: ?[]const u8 = null,
        work_dir: ?[]const u8 = null,
        bundle_path: ?[]const u8 = null,
        threads: ?usize = null,
        pbf_buffer_bytes: ?usize = null,
        order: ?OrderingKind = null,
    };

    /// Where `zr refresh` gets newer data, and what it asks of it.
    pub const Refresh = struct {
        /// Holds the bundles, and the link `current` to the one in use.
        directory: ?[]const u8 = null,
        /// OSM PBF files to download. Each has its checksum beside it, under
        /// the same address with `.md5` or `.sha256` behind it.
        sources: []const []const u8 = &.{},
        checksum: Checksum = .md5,
        /// Requests to put to the old and the new graph, as `zr diff` reads them.
        corpus: ?[]const u8 = null,
        /// The share of them that must be answered alike.
        corpus_share: f32 = 0.9,
        /// Which of the server's `bundles` this one is.
        bundle: ?[]const u8 = null,
        /// How long the servers with the sources may stay silent.
        idle_seconds: u32 = 60,
    };

    pub const Checksum = enum { md5, sha256 };

    /// One of several graphs that a server has.
    pub const Bundle = struct {
        name: []const u8,
        path: []const u8,
        /// As `bundle_origin` and `bundle_manifest`, for this one.
        origin: ?[]const u8 = null,
        manifest: ?[]const u8 = null,
    };

    pub const ZigRouting = struct {
        build: Build = .{},
        refresh: Refresh = .{},
        bundle_path: ?[]const u8 = null,
        /// An address with the files of the bundle, which are then fetched
        /// into `bundle_path`. The server answers as soon as it has what the
        /// searches need, and fetches names and shapes meanwhile.
        bundle_origin: ?[]const u8 = null,
        /// The file that `zr bundle-manifest` wrote for that bundle. A reload
        /// reads it again.
        bundle_manifest: ?[]const u8 = null,
        /// A folder of `zr geocode build` and `zr geocode index`, to search
        /// places in.
        geocode_path: ?[]const u8 = null,
        /// Instead of `bundle_path`, graphs of several regions. A request goes
        /// to the first that has all of its places.
        bundles: []const Bundle = &.{},
        /// Where an operator can ask for a reload, in the form of
        /// `httpd.service.listen`, and read `/metrics`. Off by default.
        admin_listen: ?[]const u8 = null,
        /// "stdout", "stderr" or a file that lines are added to.
        log_destination: []const u8 = "stderr",
        /// The share of requests that get a line in the log. Zero writes none.
        log_requests: f32 = 0,
        /// Tell every client in a `Server-Timing` header where the time of
        /// its request went.
        server_timing: bool = false,
        mlock_hot: bool = false,
        /// Places to read ahead when the server starts, those that requests
        /// asked for last. The list is kept in `metric_dir`. Zero keeps none.
        recent_places: usize = 64,
        threads: usize = 0,
        request_memory_bytes: usize = (http.Config{}).arena_cap_bytes,
        /// Unused memory that is kept for later requests, which saves
        /// getting it from the system for every matrix.
        spare_memory_bytes: usize = (http.Config{}).spare_memory_bytes,
        max_header_bytes: usize = (http.Config{}).max_header_bytes,
        max_body_bytes: usize = (http.Config{}).max_body_bytes,
        /// Memory for building metrics, and for those that cannot be put in
        /// a file. Zero turns the hierarchy off.
        metric_cache_bytes: ?usize = null,
        /// Disk space for the files in `metric_dir`.
        metric_disk_bytes: ?u64 = null,
        /// Where metrics are kept between runs. The default is the bundle.
        metric_dir: ?[]const u8 = null,
        /// Threads that build a metric. Zero takes half of the CPUs.
        metric_threads: usize = 0,
        /// Costing options to have metrics for from the start, each the JSON
        /// of a request without locations, like {"costing":"auto"}.
        metric_preload: []const []const u8 = &.{},
        /// Memory for answers to requests that come again. Zero keeps none.
        response_cache_bytes: usize = 0,
        /// Memory for guides to places that many routes go to. Zero keeps
        /// none.
        guide_cache_bytes: usize = 256 << 20,
        /// Threads that one matrix may use. Zero takes half of the CPUs.
        matrix_threads: usize = 0,
        /// Threads for heavy requests, all of their helpers included. Null
        /// leaves a quarter of the CPUs to others. With zero there are no
        /// classes, and each worker runs what it gets.
        heavy_threads: ?usize = null,
        /// Heavy requests that may wait before others are refused.
        heavy_queue: usize = (http.Config{}).heavy_queue,
        /// How long others may wait for their worker while it has too much
        /// to do. Null is half of what the slowest of them take, zero lets
        /// them wait.
        max_wait_ms: ?u32 = null,
        /// From where on a request is heavy.
        heavy: service.Heaviness = .{},
    };

    pub fn httpConfig(self: Config) !http.Config {
        const httpd = self.httpd.service;
        if (httpd.timeout_seconds < -1) return error.InvalidRequestTimeout;
        const timeout_ms = if (httpd.timeout_seconds == -1) null else std.math.mul(u64, @intCast(httpd.timeout_seconds), std.time.ms_per_s) catch return error.InvalidRequestTimeout;
        return .{
            .address = try parseListen(httpd.listen),
            .threads = self.zig_routing.threads,
            .request_timeout_ms = timeout_ms,
            .drain_timeout_ms = @as(u64, httpd.drain_seconds) * std.time.ms_per_s,
            .arena_cap_bytes = self.zig_routing.request_memory_bytes,
            .spare_memory_bytes = self.zig_routing.spare_memory_bytes,
            .max_header_bytes = self.zig_routing.max_header_bytes,
            .max_body_bytes = self.zig_routing.max_body_bytes,
            .heavy_threads = self.zig_routing.heavy_threads orelse heavyThreads(std.Thread.getCpuCount() catch 2),
            .heavy_queue = self.zig_routing.heavy_queue,
            .max_wait_ms = self.zig_routing.max_wait_ms,
            .server_timing = self.zig_routing.server_timing,
        };
    }

    /// The operator's listener. One thread, so that reloads take turns.
    pub fn adminConfig(self: Config) !?http.Config {
        var settings = try self.httpConfig();
        settings.address = try parseListen(self.zig_routing.admin_listen orelse return null);
        settings.threads = 1;
        settings.heavy_threads = 0;
        return settings;
    }

    fn heavyThreads(cpus: usize) usize {
        return @max(1, cpus - @max(1, cpus / 4));
    }

    pub fn serviceConfig(self: Config) service.Service {
        return .{
            .limits = .{
                .skadi_max_shape = self.service_limits.skadi.max_shape,
                .skadi_min_resample = self.service_limits.skadi.min_resample,
                .exclusions = .{
                    .max_exclude_locations = self.service_limits.max_exclude_locations,
                    .max_exclude_polygons_length = self.service_limits.max_exclude_polygons_length,
                    .max_exclude_polygons_vertices = self.service_limits.max_exclude_polygons_vertices,
                },
                .linear_costs = .{
                    .min_factor = self.service_limits.min_linear_cost_factor,
                    .max_edges = self.service_limits.max_linear_cost_edges,
                },
                .trace = self.service_limits.trace,
                .isochrone = self.service_limits.isochrone,
                .centroid = self.service_limits.centroid,
                .route = .{
                    .auto = self.service_limits.auto,
                    .bus = self.service_limits.bus,
                    .taxi = self.service_limits.taxi,
                    .truck = self.service_limits.truck,
                    .pedestrian = self.service_limits.pedestrian,
                    .bicycle = self.service_limits.bicycle,
                    .motor_scooter = self.service_limits.motor_scooter,
                    .motorcycle = self.service_limits.motorcycle,
                    .transit = self.service_limits.transit,
                    .multimodal = self.service_limits.multimodal,
                    .bikeshare = self.service_limits.bikeshare,
                },
                .max_alternates = self.service_limits.max_alternates,
                .max_timedep_distance_matrix = self.service_limits.max_timedep_distance_matrix,
                .allow_hard_exclusions = self.service_limits.allow_hard_exclusions,
                .places = .{
                    .radius = self.loki.service_defaults.radius,
                    .max_radius = self.service_limits.max_radius,
                    .minimum_reachability = self.loki.service_defaults.minimum_reachability,
                    .max_reachability = self.service_limits.max_reachability,
                    .search_cutoff = self.loki.service_defaults.search_cutoff,
                    .heading_tolerance = self.loki.service_defaults.heading_tolerance,
                    .node_snap_tolerance = self.loki.service_defaults.node_snap_tolerance,
                    .street_side_tolerance = self.loki.service_defaults.street_side_tolerance,
                    .street_side_max_distance = self.loki.service_defaults.street_side_max_distance,
                },
                .tile = .{
                    .min_zoom = self.loki.service_defaults.mvt_min_zoom_road_class,
                    .max_age = self.loki.service_defaults.mvt_max_age,
                    .allow_verbose = self.service_limits.tile.allow_verbose,
                },
            },
            .heaviness = self.zig_routing.heavy,
            .actions = self.loki.actions,
            .trace = self.meili,
            .matrix_threads = if (self.zig_routing.matrix_threads != 0) self.zig_routing.matrix_threads else @max(1, (std.Thread.getCpuCount() catch 2) / 2),
            .allow_status_verbose = self.service_limits.status.allow_verbose,
        };
    }
};

pub const Loaded = struct {
    config: Config,
    ignored_keys: []const []const u8,
};

/// Allocates config data and diagnostics' key list in the caller's startup arena.
pub fn load(arena: std.mem.Allocator, path: ?[]const u8, env: *const std.process.Environ.Map, diagnostic: *Diagnostic) !Loaded {
    const bytes = if (path) |file| try io.readFileAlloc(arena, file, 8 * 1024 * 1024) else "{}";
    return decode(arena, bytes, path orelse "", env, diagnostic);
}

pub fn decode(arena: std.mem.Allocator, bytes: []const u8, path: []const u8, env: ?*const std.process.Environ.Map, diagnostic: ?*Diagnostic) !Loaded {
    var ignored: std.ArrayList([]const u8) = .empty;
    const config = try zig_config.decodeJson(Config, arena, bytes, .{
        .path = path,
        .env_prefix = env_prefix,
        .environ = env,
        .diagnostic = diagnostic,
        .ignored_keys = &ignored,
    });
    _ = try config.httpConfig();
    if (!(config.zig_routing.log_requests >= 0 and config.zig_routing.log_requests <= 1)) return error.InvalidLogShare;
    if (!(config.zig_routing.refresh.corpus_share >= 0 and config.zig_routing.refresh.corpus_share <= 1)) return error.InvalidCorpusShare;
    const bundles = config.zig_routing.bundles;
    if (bundles.len > regions.most or (bundles.len != 0 and config.zig_routing.bundle_path != null)) return error.InvalidBundles;
    const single = config.zig_routing;
    if ((single.bundle_origin == null) != (single.bundle_manifest == null) or (single.bundle_origin != null and single.bundle_path == null))
        return error.InvalidBundleOrigin;
    for (bundles, 0..) |bundle, i| {
        if (!regions.isName(bundle.name)) return error.InvalidBundleName;
        if ((bundle.origin == null) != (bundle.manifest == null)) return error.InvalidBundleOrigin;
        for (bundles[0..i]) |other| if (std.mem.eql(u8, bundle.name, other.name)) return error.InvalidBundleName;
    }
    if (config.zig_routing.refresh.bundle) |name| if (!regions.isName(name)) return error.InvalidBundleName;
    if (config.loki.actions.len == 0 or std.mem.indexOfScalar(service.Action, config.loki.actions, .no_action) != null)
        return error.InvalidLokiActions;
    if (!std.math.isFinite(config.service_limits.skadi.min_resample) or config.service_limits.skadi.min_resample <= 0)
        return error.InvalidSkadiMinResample;
    if (!std.math.isFinite(config.service_limits.max_exclude_polygons_length) or config.service_limits.max_exclude_polygons_length < 0)
        return error.InvalidExcludePolygonsLength;
    if (!std.math.isFinite(config.service_limits.min_linear_cost_factor) or config.service_limits.min_linear_cost_factor < 0)
        return error.InvalidLinearCostFactor;
    inline for (comptime std.meta.fieldNames(service.RouteLimits)) |mode| {
        const distance = @field(config.service_limits, mode).max_distance;
        if (!std.math.isFinite(distance) or distance < 0) return error.InvalidRouteDistance;
    }
    const reach = config.service_limits.isochrone.max_distance;
    if (!std.math.isFinite(reach) or reach < 0) return error.InvalidIsochroneDistance;
    const spread = config.service_limits.centroid.max_distance;
    if (!std.math.isFinite(spread) or spread < 0) return error.InvalidCentroidDistance;
    const trace = config.service_limits.trace;
    const matcher = config.meili.default;
    for ([_]f32{ trace.max_distance, matcher.max_search_radius, matcher.sigma_z, matcher.beta, matcher.breakage_distance, matcher.max_route_distance_factor, matcher.max_route_time_factor }) |value| {
        if (!(value > 0 and std.math.isFinite(value))) return error.InvalidTraceConfiguration;
    }
    for ([_]f32{ trace.max_gps_accuracy, trace.max_search_radius, matcher.gps_accuracy, matcher.search_radius, matcher.turn_penalty_factor, matcher.interpolation_distance }) |value| {
        if (!(value >= 0 and std.math.isFinite(value))) return error.InvalidTraceConfiguration;
    }
    const snap_tolerance = config.loki.service_defaults.node_snap_tolerance;
    if (!std.math.isFinite(snap_tolerance) or snap_tolerance < 0) return error.InvalidNodeSnapTolerance;
    const min_zoom = config.loki.service_defaults.mvt_min_zoom_road_class;
    if (min_zoom[7] > 30 or !std.sort.isSorted(u8, &min_zoom, {}, std.sort.asc(u8))) return error.InvalidTileMinZoom;
    const cache_age = config.loki.service_defaults.mvt_max_age;
    if (cache_age.len == 0 or std.mem.findNone(u8, cache_age, "0123456789") != null) return error.InvalidTileMaxAge;
    // Equal keys have the same diagnostic text, so stability has no effect.
    std.sort.heap([]const u8, ignored.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    return .{ .config = config, .ignored_keys = ignored.items };
}

fn parseListen(s: []const u8) !io.Address {
    const prefix = "tcp://";
    if (!std.mem.startsWith(u8, s, prefix)) return error.InvalidListenAddress;
    const split = std.mem.lastIndexOfScalar(u8, s, ':') orelse return error.InvalidListenAddress;
    if (split < prefix.len) return error.InvalidListenAddress;
    const port = std.fmt.parseInt(u16, s[split + 1 ..], 10) catch return error.InvalidListenAddress;
    const host = s[prefix.len..split];
    if (std.mem.eql(u8, host, "*")) return io.Address.any(port);
    if (std.mem.eql(u8, host, "localhost")) return io.Address.loopback(port);
    return .{ .ip = try parseIp4(host), .port = port };
}

pub fn parseIp4(s: []const u8) ![4]u8 {
    var ip: [4]u8 = undefined;
    var parts = std.mem.splitScalar(u8, s, '.');
    for (&ip) |*octet| octet.* = std.fmt.parseInt(u8, parts.next() orelse return error.InvalidListenAddress, 10) catch
        return error.InvalidListenAddress;
    if (parts.next() != null) return error.InvalidListenAddress;
    return ip;
}

const testing = std.testing;

test "configuration defaults match Valhalla's generated service limits" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const defaults = try decode(arena, "{}", "", null, null);
    // Generated by scripts/valhalla_build_config in Valhalla 3.9.3 with no arguments.
    const generated = try decode(arena, @embedFile("fixtures/valhalla-3.9.3-default.json"), "valhalla.json", null, null);
    try testing.expectEqualDeep(defaults.config.service_limits, generated.config.service_limits);
    try testing.expectEqualDeep(defaults.config.httpd.service, generated.config.httpd.service);
    try testing.expectEqualDeep(defaults.config.loki, generated.config.loki);
    try testing.expect(generated.config.additional_data.elevation != null);
    try testing.expectEqual(null, generated.config.mjolnir.default_speeds_config);
    try testing.expectEqual(true, generated.config.mjolnir.data_processing.infer_turn_channels.?);
    try testing.expectEqual(true, generated.config.mjolnir.data_processing.infer_internal_intersections.?);
}

test "environment overrides file, which overrides typed defaults" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("ZR_SERVICE_LIMITS_SKADI_MAX_SHAPE", "200");
    try env.put("ZR_ZIG_ROUTING_THREADS", "4");
    try env.put("ZR_LOKI_ACTIONS", "status,height");
    const loaded = try decode(state.allocator(),
        \\{"service_limits":{"max_timedep_distance":1,"skadi":{"max_shape":100,"min_resample":15},"auto":{"max_locations":3},"centroid":{"max_locations":4},"unknown":{}},"httpd":{"service":{
        \\"listen":"tcp://127.0.0.1:0","timeout_seconds":3,"drain_seconds":5,"loopback":"ipc://x"}}}
    , "valhalla.json", &env, null);
    const svc = loaded.config.serviceConfig();
    const server = try loaded.config.httpConfig();
    try testing.expectEqual(@as(f32, 1), loaded.config.service_limits.max_timedep_distance);
    try testing.expectEqual(200, svc.limits.skadi_max_shape);
    try testing.expectEqual(15.0, svc.limits.skadi_min_resample);
    try testing.expectEqualSlices(service.Action, &.{ .status, .height }, svc.actions);
    try testing.expectEqual(io.Address.loopback_any_port, server.address);
    try testing.expectEqual(4, server.threads);
    try testing.expectEqual(@as(?u64, 3000), server.request_timeout_ms);
    try testing.expectEqual(5000, server.drain_timeout_ms);
    try testing.expectEqual(512 * 1024 * 1024, server.arena_cap_bytes);
    try testing.expectEqual(2, loaded.ignored_keys.len);
    try testing.expectEqualStrings("httpd.service.loopback", loaded.ignored_keys[0]);
    try testing.expectEqualStrings("service_limits.unknown", loaded.ignored_keys[1]);
    try testing.expectEqual(4, svc.limits.centroid.max_locations);
    try testing.expectEqual(200_000, svc.limits.centroid.max_distance);
    try testing.expectEqual(3, svc.limits.route.of(.auto).max_locations);
    try testing.expectEqual(5_000_000, svc.limits.route.of(.auto).max_distance);
    var diagnostic: Diagnostic = .{};
    try env.put("ZR_SERVICE_LIMITS_SKADI_MAX_SHAPE", "invalid");
    try testing.expectError(error.ConfigSchemaViolation, decode(state.allocator(), "{}", "valhalla.json", &env, &diagnostic));
    try testing.expectEqualStrings("service_limits.skadi.max_shape", diagnostic.key());
    try testing.expectEqualStrings("ZR_SERVICE_LIMITS_SKADI_MAX_SHAPE", diagnostic.origin());
    for ([_][]const u8{ "-0.1", "1.5" }) |share| {
        const text = try std.fmt.allocPrint(state.allocator(), "{{\"zig_routing\":{{\"log_requests\":{s}}}}}", .{share});
        try testing.expectError(error.InvalidLogShare, decode(state.allocator(), text, "", null, null));
    }
    // Zero measures at every point of a trace, as in a request.
    const every_point = try decode(state.allocator(), "{\"meili\":{\"default\":{\"interpolation_distance\":0}}}", "", null, null);
    try testing.expectEqual(0, every_point.config.meili.default.interpolation_distance);
    try testing.expectError(error.InvalidTraceConfiguration, decode(state.allocator(), "{\"meili\":{\"default\":{\"interpolation_distance\":-1}}}", "", null, null));
    const places_set = try decode(state.allocator(),
        \\{"service_limits":{"max_radius":7,"max_reachability":8},"loki":{"service_defaults":{"radius":1,"minimum_reachability":2,"search_cutoff":3,
        \\"node_snap_tolerance":4,"street_side_tolerance":5,"street_side_max_distance":6,"heading_tolerance":9}}}
    , "", null, null);
    try testing.expectEqualDeep(@TypeOf(places){
        .radius = 1,
        .max_radius = 7,
        .minimum_reachability = 2,
        .max_reachability = 8,
        .search_cutoff = 3,
        .heading_tolerance = 9,
        .node_snap_tolerance = 4,
        .street_side_tolerance = 5,
        .street_side_max_distance = 6,
    }, places_set.config.serviceConfig().limits.places);
    try testing.expectError(error.InvalidNodeSnapTolerance, decode(state.allocator(),
        \\{"loki":{"service_defaults":{"node_snap_tolerance":-1}}}
    , "", null, null));
    for ([_][]const u8{
        "\"bundle_path\":\"a\",\"bundles\":[{\"name\":\"us\",\"path\":\"b\"}]",
        "\"bundles\":[{\"name\":\"us\",\"path\":\"a\"},{\"name\":\"us\",\"path\":\"b\"}]",
        "\"bundles\":[{\"name\":\"../us\",\"path\":\"a\"}]",
        "\"refresh\":{\"bundle\":\"a&b\"}",
        "\"bundle_path\":\"a\",\"bundle_origin\":\"http://a\"",
        "\"bundle_path\":\"a\",\"bundle_manifest\":\"a\"",
        "\"bundle_origin\":\"http://a\",\"bundle_manifest\":\"a\"",
        "\"bundles\":[{\"name\":\"us\",\"path\":\"a\",\"origin\":\"http://a\"}]",
    }, [_]anyerror{ error.InvalidBundles, error.InvalidBundleName, error.InvalidBundleName, error.InvalidBundleName, error.InvalidBundleOrigin, error.InvalidBundleOrigin, error.InvalidBundleOrigin, error.InvalidBundleOrigin }) |text, expected| {
        const whole = try std.fmt.allocPrint(state.allocator(), "{{\"zig_routing\":{{{s}}}}}", .{text});
        try testing.expectError(expected, decode(state.allocator(), whole, "", null, null));
    }
    try testing.expectError(error.InvalidSkadiMinResample, decode(state.allocator(),
        \\{"service_limits":{"skadi":{"min_resample":0}}}
    , "", null, null));
}
