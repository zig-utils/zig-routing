//! A service with what it answers from: the graphs and the heights. The
//! server, the one-shot commands and the C library open it the same way.
const std = @import("std");
const io = @import("../infra/io.zig");
const config = @import("../infra/config.zig");
const cache = @import("../accel/cache.zig");
const elevation = @import("../elevation/root.zig");
const service = @import("service.zig");
const dataset = @import("dataset.zig");
const regions = @import("regions.zig");
const Geocoder = @import("../geocode/root.zig").Geocoder;
const centroid_action = @import("centroid_action.zig");
const expansion_action = @import("expansion_action.zig");
const height_action = @import("height_action.zig");
const isochrone_action = @import("isochrone_action.zig");
const locate_action = @import("locate_action.zig");
const matrix_action = @import("matrix_action.zig");
const optimized_route_action = @import("optimized_route_action.zig");
const status_action = @import("status_action.zig");
const street_route = @import("street_route.zig");
const tile_action = @import("tile_action.zig");
const trace_attributes_action = @import("trace_attributes_action.zig");
const trace_route_action = @import("trace_route_action.zig");
const transit_available_action = @import("transit_available_action.zig");

const gpa = std.heap.c_allocator;

pub const Runtime = struct {
    svc: service.Service,
    /// Gives up long work at the start and in a reload.
    stop: *const std.atomic.Value(bool) = &io.termination_requested,
    graphs: std.ArrayList(regions.Region) = .empty,
    /// The name of the graph that `openGraph` failed at, if it has one.
    failed: []const u8 = "",
    geocoder: ?Geocoder = null,
    warmup: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    tiles: ?elevation.hgt.Tiles = null,
    pack: ?elevation.@"packed".Pack = null,
    source: elevation.Source = undefined,
    paths: std.heap.ArenaAllocator = .init(gpa),

    /// `path` is where the heights are, if there are any.
    pub fn open(self: *Runtime, path: ?[]const u8) !void {
        self.svc.register(.status, status_action.handle);
        const place = path orelse return;
        if (std.mem.endsWith(u8, place, ".zdem")) {
            self.pack = try elevation.@"packed".Pack.open(place);
            self.source = .{ .pack = &self.pack.? };
        } else {
            self.tiles = try elevation.hgt.Tiles.init(gpa, place);
            self.source = .{ .tiles = &self.tiles.? };
        }
        self.svc.state = &self.source;
        self.svc.register(.height, height_action.handle);
    }

    pub fn close(self: *Runtime) void {
        self.stopping.store(true, .release);
        if (self.warmup) |worker| worker.join();
        for (self.graphs.items) |region| {
            region.datasets.deinit();
            gpa.destroy(region.datasets);
        }
        self.graphs.deinit(gpa);
        self.paths.deinit();
        if (self.geocoder) |*geocoder| geocoder.close();
        if (self.pack) |*pack| pack.close();
        if (self.tiles) |*tiles| tiles.deinit();
    }

    /// `path` has the places to search, if there are any.
    pub fn openGeocoder(self: *Runtime, path: ?[]const u8) !void {
        self.geocoder = try .open(gpa, path orelse return, .none);
        self.svc.geocoder = &self.geocoder.?;
    }

    /// `workers` is how many requests can be under way at once.
    pub fn openGraph(self: *Runtime, settings: config.Config.ZigRouting, workers: usize, with_metrics: bool) !void {
        const only: [1]config.Config.Bundle = .{.{ .name = "", .path = settings.bundle_path orelse "", .origin = settings.bundle_origin, .manifest = settings.bundle_manifest }};
        const bundles = if (settings.bundle_path != null) &only else settings.bundles;
        if (bundles.len == 0) return;
        try self.graphs.ensureTotalCapacity(gpa, bundles.len);
        for (bundles) |bundle| {
            const current = try gpa.create(dataset.Current);
            errdefer gpa.destroy(current);
            errdefer self.failed = bundle.name;
            current.* = try self.openBundle(settings, bundle, workers, with_metrics);
            self.graphs.appendAssumeCapacity(.{ .name = bundle.name, .datasets = current });
        }
        self.svc.graphs = self.graphs.items;
        self.registerGraph();
    }

    fn openBundle(self: *Runtime, settings: config.Config.ZigRouting, bundle: config.Config.Bundle, workers: usize, with_metrics: bool) !dataset.Current {
        var opened = graphSettings(settings);
        opened.path = bundle.path;
        if (bundle.origin) |url| opened.origin = .{ .url = url, .manifest = bundle.manifest.? };
        // They would take each other's metrics for old ones.
        if (with_metrics and bundle.name.len != 0) if (settings.metric_dir) |directory| {
            opened.metric_dir = try std.fs.path.join(self.paths.allocator(), &.{ directory, bundle.name });
            const parent = try io.Directory.open(directory);
            defer parent.close();
            const own = try parent.ensureChild(try self.paths.allocator().dupeSentinel(u8, bundle.name, 0));
            own.close();
        };
        if (!with_metrics) {
            opened.metric_bytes = 0;
            opened.response_bytes = 0;
            opened.guide_bytes = 0;
            opened.recent_places = 0;
        }
        return dataset.Current.init(gpa, opened, workers, self.stop, null);
    }

    pub fn registerGraph(self: *Runtime) void {
        self.svc.register(.locate, locate_action.handle);
        self.svc.register(.tile, tile_action.handle);
        self.svc.register(.transit_available, transit_available_action.handle);
        self.svc.register(.trace_attributes, trace_attributes_action.handle);
        self.svc.register(.trace_route, trace_route_action.handle);
        self.svc.register(.route, street_route.handle);
        self.svc.register(.sources_to_targets, matrix_action.handle);
        self.svc.register(.optimized_route, optimized_route_action.handle);
        self.svc.register(.isochrone, isochrone_action.handle);
        self.svc.register(.expansion, expansion_action.handle);
        self.svc.register(.centroid, centroid_action.handle);
    }

    /// Ask for the configured metrics. They are built while the server runs.
    pub fn preload(self: *Runtime, bodies: []const []const u8) !void {
        for (self.graphs.items) |region| {
            var svc = self.svc;
            region.datasets.active.raw.apply(&svc);
            for (bodies) |body| try street_route.prepare(&svc, gpa, body);
        }
    }

    pub fn startWarmup(self: *Runtime, worker: usize, lock_hot: bool) void {
        if (self.graphs.items.len == 0) return;
        self.warmup = std.Thread.spawn(.{}, warmBundle, .{ self, worker, lock_hot }) catch |err| {
            std.log.warn("could not start graph warm-up ({t})", .{err});
            return;
        };
    }

    fn warmBundle(self: *Runtime, worker: usize, lock_hot: bool) void {
        for (self.graphs.items) |region| {
            const pinned = region.datasets.pin(worker);
            defer pinned.release();
            var settings = region.datasets.settings;
            settings.lock_hot = lock_hot;
            pinned.dataset.warm(settings, &self.stopping) catch |err| std.log.warn("could not read ahead where the last requests went ({t})", .{err});
        }
    }

    /// Write down where requests went, to read that ahead at the next start.
    pub fn keepRecent(self: *Runtime) void {
        for (self.graphs.items) |region| region.datasets.keepRecent() catch |err| {
            const space = if (region.name.len == 0) "" else " ";
            std.log.warn("the last places of the graph{s}{s} are not kept for the next start ({t})", .{ space, region.name, err });
        };
    }

    /// Act on SIGHUP. A request that comes during a reload is kept.
    pub fn reload(self: *Runtime) void {
        if (self.graphs.items.len == 0 or !io.reload_requested.swap(false, .acq_rel)) return;
        for (self.graphs.items) |region| self.reloadGraph(region);
    }

    /// A feed may begin after the server, or move on to a new graph after it.
    pub fn findSpeeds(self: *Runtime) void {
        for (self.graphs.items) |region| {
            const space = if (region.name.len == 0) "" else " ";
            const found = region.datasets.findSpeeds() catch |err| {
                std.log.warn("the live speeds of the graph{s}{s} are not used ({t})", .{ space, region.name, err });
                continue;
            };
            if (found) std.log.info("the graph{s}{s} has live speeds now", .{ space, region.name });
        }
    }

    fn reloadGraph(self: *Runtime, region: regions.Region) void {
        var report: dataset.Report = .{};
        const space = if (region.name.len == 0) "" else " ";
        if (region.datasets.reload(&self.svc, &report)) |_| {
            std.log.info("the graph{s}{s} {s}", .{ space, region.name, if (report.unchanged) "is the newest one already" else "was reloaded" });
        } else |err| switch (err) {
            error.ReloadInProgress => io.reload_requested.store(true, .release),
            error.Cancelled => {},
            else => std.log.err("the graph{s}{s} was not reloaded, the old one is still served ({t}{s}{s})", .{
                space, region.name, err, if (report.section == null) "" else " in ", report.section orelse "",
            }),
        }
    }
};

/// How the server keeps a graph, without its path.
pub fn graphSettings(settings: config.Config.ZigRouting) dataset.Settings {
    const defaults: cache.Settings = .{};
    return .{
        .path = "",
        .metric_bytes = settings.metric_cache_bytes orelse defaults.max_bytes,
        .response_bytes = settings.response_cache_bytes,
        .guide_bytes = settings.guide_cache_bytes,
        .search_bytes = settings.request_memory_bytes,
        .metric_file_bytes = settings.metric_disk_bytes orelse defaults.max_file_bytes,
        .metric_dir = settings.metric_dir,
        .metric_threads = if (settings.metric_threads != 0) settings.metric_threads else @max(1, (std.Thread.getCpuCount() catch 2) / 2),
        .metric_preload = settings.metric_preload,
        .lock_hot = settings.mlock_hot,
        .recent_places = settings.recent_places,
    };
}
