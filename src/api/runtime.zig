//! A service with what it answers from: the graph and the heights. The
//! server, the one-shot commands and the C library open it the same way.
const std = @import("std");
const io = @import("../infra/io.zig");
const config = @import("../infra/config.zig");
const cache = @import("../accel/cache.zig");
const elevation = @import("../elevation/root.zig");
const service = @import("service.zig");
const dataset = @import("dataset.zig");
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

pub const Runtime = struct {
    svc: service.Service,
    /// Gives up long work at the start and in a reload.
    stop: *const std.atomic.Value(bool) = &io.termination_requested,
    datasets: ?dataset.Current = null,
    warmup: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    tiles: ?elevation.hgt.Tiles = null,
    pack: ?elevation.@"packed".Pack = null,
    source: elevation.Source = undefined,

    /// `path` is where the heights are, if there are any.
    pub fn open(self: *Runtime, path: ?[]const u8) !void {
        self.svc.register(.status, status_action.handle);
        const place = path orelse return;
        if (std.mem.endsWith(u8, place, ".zdem")) {
            self.pack = try elevation.@"packed".Pack.open(place);
            self.source = .{ .pack = &self.pack.? };
        } else {
            self.tiles = try elevation.hgt.Tiles.init(std.heap.c_allocator, place);
            self.source = .{ .tiles = &self.tiles.? };
        }
        self.svc.state = &self.source;
        self.svc.register(.height, height_action.handle);
    }

    pub fn close(self: *Runtime) void {
        self.stopping.store(true, .release);
        if (self.warmup) |worker| worker.join();
        if (self.datasets) |*datasets| datasets.deinit();
        if (self.pack) |*pack| pack.close();
        if (self.tiles) |*tiles| tiles.deinit();
    }

    /// `workers` is how many requests can be under way at once.
    pub fn openGraph(self: *Runtime, settings: config.Config.ZigRouting, workers: usize, with_metrics: bool) !void {
        var opened = graphSettings(settings);
        opened.path = settings.bundle_path orelse return;
        if (!with_metrics) {
            opened.metric_bytes = 0;
            opened.response_bytes = 0;
            opened.guide_bytes = 0;
        }
        self.datasets = try dataset.Current.init(std.heap.c_allocator, opened, workers, self.stop, null);
        self.svc.datasets = &self.datasets.?;
        self.registerGraph();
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
        const datasets = if (self.datasets) |*datasets| datasets else return;
        var svc = self.svc;
        datasets.active.raw.apply(&svc);
        for (bodies) |body| try street_route.prepare(&svc, std.heap.c_allocator, body);
    }

    pub fn startWarmup(self: *Runtime, worker: usize, lock_hot: bool) void {
        if (self.datasets == null) return;
        self.warmup = std.Thread.spawn(.{}, warmBundle, .{ self, worker, lock_hot }) catch |err| {
            std.log.warn("could not start graph warm-up ({t})", .{err});
            return;
        };
    }

    fn warmBundle(self: *Runtime, worker: usize, lock_hot: bool) void {
        const pinned = self.datasets.?.pin(worker);
        defer pinned.release();
        pinned.dataset.bundle.warm(lock_hot, &self.stopping);
    }

    /// Act on SIGHUP. A request that comes during a reload is kept.
    pub fn reload(self: *Runtime) void {
        const datasets = if (self.datasets) |*datasets| datasets else return;
        if (!io.reload_requested.swap(false, .acq_rel)) return;
        var report: dataset.Report = .{};
        if (datasets.reload(&self.svc, &report)) |_| {
            std.log.info("the graph was reloaded", .{});
        } else |err| switch (err) {
            error.ReloadInProgress => io.reload_requested.store(true, .release),
            error.Cancelled => {},
            else => std.log.err("the graph was not reloaded, the old one is still served ({t}{s}{s})", .{
                err, if (report.section == null) "" else " in ", report.section orelse "",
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
    };
}
