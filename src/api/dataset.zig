//! The graph that requests are served from, and how a newer one replaces it
//! while the server runs.
//!
//! A worker pins the dataset for each request by naming it in a slot of its
//! own, so pinning takes no lock and shares no cache line with other workers.
//! A replaced dataset is closed once no slot names it any more.
const std = @import("std");
const io = @import("../infra/io.zig");
const reader = @import("../graph/reader.zig");
const live = @import("../traffic/live.zig");
const Limits = @import("../traffic/limits.zig").Limits;
const Blocks = @import("../graph/blocks.zig").Blocks;
const transit_coverage = @import("../graph/transit_coverage.zig");
const coverage = @import("../graph/coverage.zig");
const recent_places = @import("../graph/recent.zig");
const Coordinate = @import("../graph/format.zig").Coordinate;
const candidates = @import("../snap/search.zig");
const cache = @import("../accel/cache.zig");
const kept_guides = @import("../accel/kept.zig");
const service = @import("service.zig");
const street_route = @import("street_route.zig");
const responses = @import("responses.zig");
const ArenaOptions = @import("../infra/arena.zig").ArenaOptions;
const Allocator = std.mem.Allocator;
const Flag = std.atomic.Value(bool);

pub const Settings = struct {
    /// The bundle directory, looked up again at each reload.
    path: []const u8,
    /// Memory for metrics that are in no file and for building one. Zero
    /// serves without them.
    metric_bytes: u64 = 0,
    /// Disk space for metrics and tables.
    metric_file_bytes: u64 = (cache.Settings{}).max_file_bytes,
    /// Where metrics are kept. The default is the bundle.
    metric_dir: ?[]const u8 = null,
    metric_threads: usize = 1,
    /// Costing options to have metrics for before the dataset is served.
    metric_preload: []const []const u8 = &.{},
    lock_hot: bool = false,
    /// How many places to read ahead at the next start, those that were asked
    /// for last. They are kept beside the metrics. Zero keeps none.
    recent_places: usize = 0,
    /// Memory for answers to requests that come again. Zero keeps none.
    response_bytes: usize = 0,
    /// Memory for guides to places that many routes go to. Zero keeps none.
    guide_bytes: usize = 0,
    /// The most that the search of one route may use.
    search_bytes: usize = (ArenaOptions{}).cap_bytes,
};

/// A graph with everything that is derived from it. It does not move,
/// because the metrics point into it.
pub const Dataset = struct {
    gpa: Allocator,
    /// The bundle's, also when the path leads to another one by now.
    directory: io.Directory,
    bundle: reader.Bundle,
    /// What requests see. It is replaced when live speeds are found.
    serving: std.atomic.Value(*const reader.View) = undefined,
    found: ?struct { view: *reader.View, speeds: live.Reader } = null,
    /// The live speeds could not be read, which is not tried again.
    refused: bool = false,
    transit: ?*transit_coverage.Index = null,
    metrics: ?*cache.Cache = null,
    /// Only with metrics, and with live or predicted speeds.
    limits: ?*Limits = null,
    responses: ?*responses.Cache = null,
    guides: ?*kept_guides.Cache = null,
    blocks: *Blocks,
    /// Only for a graph whose nodes are in the order of cells.
    recent: ?*recent_places.Recent = null,
    /// The latest minute in the list that was written, or the end of time
    /// after it could not be.
    written: u32 = 0,
    last_modified: u32,
    /// Where it has streets, unless it has none.
    bounds: ?coverage.Bounds = null,

    pub fn open(gpa: Allocator, settings: Settings, diagnostic: ?*reader.Diagnostic) !*Dataset {
        const self = try gpa.create(Dataset);
        errdefer gpa.destroy(self);
        const blocks = try gpa.create(Blocks);
        errdefer gpa.destroy(blocks);
        blocks.* = .{ .gpa = gpa };
        if (diagnostic) |d| d.section = null;
        const directory = try io.Directory.open(settings.path);
        errdefer directory.close();
        self.* = .{
            .gpa = gpa,
            .blocks = blocks,
            .directory = directory,
            .bundle = try reader.Bundle.openInDir(directory, diagnostic),
            .last_modified = io.lastModifiedSeconds(settings.path),
        };
        errdefer self.bundle.close();
        self.serving = .init(&self.bundle.view);
        // The sections are fine. Later errors are not about one of them.
        if (diagnostic) |d| d.section = null;
        self.bounds = if (self.bundle.view.coverage) |records| records[0] else try boundsOf(&self.bundle.view);
        self.transit = try transit_coverage.Index.init(gpa, self.bundle.view.transit_index, .none);
        errdefer if (self.transit) |transit| gpa.destroy(transit);
        if (settings.response_bytes != 0) {
            const kept = try gpa.create(responses.Cache);
            kept.* = .{ .gpa = gpa, .max_bytes = settings.response_bytes };
            self.responses = kept;
        }
        errdefer if (self.responses) |kept| gpa.destroy(kept);
        // They need the metrics.
        if (settings.guide_bytes != 0 and settings.metric_bytes != 0 and self.bundle.view.contraction != null) {
            const guides = try gpa.create(kept_guides.Cache);
            guides.* = .init(gpa, settings.guide_bytes, .{ .cap_bytes = settings.search_bytes });
            self.guides = guides;
        }
        errdefer if (self.guides) |guides| gpa.destroy(guides);
        errdefer self.dropRecent();
        if (settings.recent_places != 0 and self.bundle.view.coordinates != null) if (self.bundle.view.dissection_cells) |cells| {
            const recent = try gpa.create(recent_places.Recent);
            errdefer gpa.destroy(recent);
            recent.* = try .init(gpa, cells);
            self.recent = recent;
            self.bundle.view.recent = recent;
        };
        errdefer self.dropLimits();
        if (settings.metric_bytes != 0 and (self.bundle.view.live_traffic != null or self.bundle.view.predicted_traffic != null))
            try self.limitSpeeds(&self.bundle.view);
        try self.openMetrics(settings);
        return self;
    }

    /// For a graph from before its bounds were stored.
    pub fn boundsOf(view: *const reader.View) !?coverage.Bounds {
        var builder: coverage.Builder = .{};
        try builder.add(view.coordinates orelse return null, .none);
        return builder.finish();
    }

    /// Before requests see the view.
    fn limitSpeeds(self: *Dataset, view: *reader.View) !void {
        if (view.contraction == null) return;
        if (self.limits == null) {
            const limits = try self.gpa.create(Limits);
            errdefer self.gpa.destroy(limits);
            limits.* = try .init(self.gpa, view.edges, view.predicted_traffic);
            self.limits = limits;
        }
        if (view.live_traffic) |speeds| self.limits.?.follow(speeds);
        view.speed_limits = self.limits;
    }

    fn dropLimits(self: *Dataset) void {
        const limits = self.limits orelse return;
        limits.deinit();
        self.gpa.destroy(limits);
    }

    fn dropRecent(self: *Dataset) void {
        const recent = self.recent orelse return;
        recent.deinit(self.gpa);
        self.gpa.destroy(recent);
    }

    /// The places that were asked for last.
    fn recentPlaces(self: *const Dataset, settings: Settings) ![]recent_places.Place {
        const recent = self.recent orelse return self.gpa.alloc(recent_places.Place, 0);
        return recent.places(self.gpa, self.bundle.view.coordinates.?, settings.recent_places);
    }

    /// Write the list for the next start, if somebody asked for anything since
    /// it was last written. One caller at a time.
    fn keepRecent(self: *Dataset, settings: Settings) !void {
        // Before that the old list has places that this one lacks.
        if (self.recent) |recent| if (!recent.complete.load(.acquire)) return;
        const places = try self.recentPlaces(settings);
        defer self.gpa.free(places);
        if (places.len == 0 or places[0].minute <= self.written) return;
        errdefer self.written = std.math.maxInt(u32);
        const directory = if (settings.metric_dir) |path| try io.Directory.open(path) else self.directory;
        defer if (settings.metric_dir != null) directory.close();
        try recent_places.write(self.gpa, directory, places);
        self.written = places[0].minute;
    }

    /// Read the data around some places, the first of them first. The search
    /// for the street of each reads the index that a request will need too.
    fn warmPlaces(self: *const Dataset, places: []const recent_places.Place, stopping: *const Flag) !void {
        const recent = self.recent orelse return;
        defer if (!stopping.load(.acquire)) recent.complete.store(true, .release);
        const view = &self.bundle.view;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        var done: std.DynamicBitSetUnmanaged = try .initEmpty(self.gpa, view.dissection_cells.?.len);
        defer done.deinit(self.gpa);
        for (places) |place| {
            if (stopping.load(.acquire)) return;
            _ = arena.reset(.retain_capacity);
            const point = (Coordinate{ .lng = place.lng, .lat = place.lat }).toPoint();
            // A newer graph may have no street there any more.
            const found = candidates.search(view, arena.allocator(), .{ .lat = point.lat, .lng = point.lng, .search_cutoff = 1000 }, .{ .minimum_reachability = 0 }, candidates.NoCost{}, .fromNowMs(1000)) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            if (found.edges.len == 0) continue;
            const node = view.edges[@backingInt(found.edges[0].id)].head;
            recent.note(node, place.minute);
            self.bundle.warmCell(recent.cellOf(node) orelse return, &done, stopping);
        }
    }

    /// Read what the last requests needed, then what most of them need. The
    /// first is small, and would wait behind the other on a slow disk.
    pub fn warm(self: *const Dataset, settings: Settings, stopping: *const Flag) !void {
        defer self.bundle.warm(settings.lock_hot, stopping);
        // Every request needs them, and a slow disk does one thing at a time.
        if (self.metrics) |metrics| metrics.settleKept();
        self.bundle.warmTurns(stopping);
        const recent = self.recent orelse return;
        if (stopping.load(.acquire)) return;
        // Also if the old list cannot be read, so that a new one is written.
        errdefer recent.complete.store(true, .release);
        const directory = if (settings.metric_dir) |path| try io.Directory.open(path) else self.directory;
        defer if (settings.metric_dir != null) directory.close();
        const places = try recent_places.read(self.gpa, directory) orelse try self.gpa.alloc(recent_places.Place, 0);
        defer self.gpa.free(places);
        try self.warmPlaces(places[0..@min(places.len, settings.recent_places)], stopping);
    }

    fn openMetrics(self: *Dataset, settings: Settings) !void {
        const topology = if (self.bundle.view.contraction) |*topology| topology else return;
        if (settings.metric_bytes == 0) return;
        const metrics = try self.gpa.create(cache.Cache);
        errdefer self.gpa.destroy(metrics);
        metrics.* = .{
            .gpa = self.gpa,
            .topology = topology,
            .settings = .{ .max_bytes = settings.metric_bytes, .max_file_bytes = settings.metric_file_bytes, .threads = settings.metric_threads },
            .graph_hash = self.bundle.view.contentHash(),
            .directory = try io.Directory.open(settings.metric_dir orelse settings.path),
        };
        errdefer metrics.directory.?.close();
        try metrics.start();
        self.metrics = metrics;
    }

    /// Call when no request can use the dataset any more.
    pub fn close(self: *Dataset) void {
        if (self.metrics) |metrics| {
            metrics.deinit();
            self.gpa.destroy(metrics);
        }
        self.dropLimits();
        self.dropRecent();
        if (self.responses) |kept| {
            kept.deinit();
            self.gpa.destroy(kept);
        }
        if (self.guides) |guides| {
            guides.deinit();
            self.gpa.destroy(guides);
        }
        if (self.transit) |transit| self.gpa.destroy(transit);
        self.blocks.deinit();
        self.gpa.destroy(self.blocks);
        if (self.found) |found| {
            found.speeds.close();
            self.gpa.destroy(found.view);
        }
        self.bundle.close();
        self.directory.close();
        self.gpa.destroy(self);
    }

    pub fn apply(self: *const Dataset, svc: *service.Service) void {
        svc.graph = self.served();
        svc.metrics = self.metrics;
        svc.responses = self.responses;
        svc.guides = self.guides;
        svc.blocks = self.blocks;
        svc.transit_coverage = self.transit;
        svc.tileset_last_modified = self.last_modified;
    }

    /// The graph as requests see it.
    pub fn served(self: *const Dataset) *const reader.View {
        return self.serving.load(.acquire);
    }

    /// Look for live speeds that somebody began to write after the bundle was
    /// opened, and at new ones from whoever writes them. True if there are any
    /// now that were not there before. One caller at a time.
    fn findSpeeds(self: *Dataset) !bool {
        if (self.limits) |limits| if (self.served().live_traffic) |speeds| limits.follow(speeds);
        const known = &self.bundle.view;
        if (known.live_traffic != null or self.found != null or self.refused) return false;
        errdefer self.refused = true;
        const speeds = try live.Reader.open(self.directory, known.dataset_uuid, known.edges.len, .none) orelse return false;
        errdefer speeds.close();
        // Requests may be reading the view that there is.
        const next = try self.gpa.create(reader.View);
        errdefer self.gpa.destroy(next);
        next.* = known.*;
        next.live_traffic = speeds.view;
        next.incidents = .{ .dir = self.directory, .uuid = known.dataset_uuid, .edge_count = known.edges.len };
        if (self.metrics != null) try self.limitSpeeds(next);
        self.found = .{ .view = next, .speeds = speeds };
        self.serving.store(next, .release);
        return true;
    }

    /// Have the metrics of all preloaded options, or give up on `stopping`.
    pub fn prepare(self: *const Dataset, base: *const service.Service, preload: []const []const u8, stopping: *const Flag) !void {
        const metrics = self.metrics orelse return;
        var svc = base.*;
        self.apply(&svc);
        for (preload) |body| {
            try street_route.prepare(&svc, self.gpa, body);
            // One at a time, so that the queue cannot overflow.
            while (!metrics.idle()) {
                if (stopping.load(.acquire)) return error.Cancelled;
                io.sleepMs(10);
            }
        }
    }
};

/// What a reload did, for the log and for whoever asked for it.
pub const Report = struct {
    /// The section file that was refused, if it was one.
    section: ?[]const u8 = null,
};

pub const Current = struct {
    const Pin = struct {
        dataset: std.atomic.Value(?*const Dataset) align(std.atomic.cache_line) = .init(null),
    };

    pub const Pinned = struct {
        dataset: *const Dataset,
        slot: *Pin,

        pub fn release(self: Pinned) void {
            self.slot.dataset.store(null, .release);
        }
    };

    gpa: Allocator,
    settings: Settings,
    active: std.atomic.Value(*Dataset),
    pins: []Pin,
    /// Replaced, but possibly still in use when the server began to stop.
    retired: ?*Dataset = null,
    reloading: Flag = .init(false),
    /// Held while the active dataset is replaced or gets live speeds.
    mutex: io.Mutex = .{},
    /// Makes a reload that is under way give up soon.
    stopping: *const Flag,
    reloads: std.atomic.Value(u64) = .init(0),

    /// `workers` is how many callers can hold a pin at once, each with its
    /// own number below that.
    pub fn init(gpa: Allocator, settings: Settings, workers: usize, stopping: *const Flag, diagnostic: ?*reader.Diagnostic) !Current {
        const pins = try gpa.alloc(Pin, workers);
        errdefer gpa.free(pins);
        @memset(pins, .{});
        const first = try Dataset.open(gpa, settings, diagnostic);
        return .{ .gpa = gpa, .settings = settings, .active = .init(first), .pins = pins, .stopping = stopping };
    }

    /// Call when all workers and reloads have ended.
    pub fn deinit(self: *Current) void {
        for (self.pins) |*slot| std.debug.assert(slot.dataset.load(.acquire) == null);
        if (self.retired) |dataset| dataset.close();
        self.active.raw.close();
        self.gpa.free(self.pins);
        self.* = undefined;
    }

    /// Keep the dataset of this moment open until `release`. A worker holds
    /// one pin at a time.
    pub fn pin(self: *Current, worker: usize) Pinned {
        const slot = &self.pins[worker];
        std.debug.assert(slot.dataset.load(.monotonic) == null);
        var dataset = self.active.load(.seq_cst);
        while (true) {
            slot.dataset.store(dataset, .seq_cst);
            // Either the swap comes later and sees the slot, or it came
            // before and this sees the new dataset.
            const now = self.active.load(.seq_cst);
            if (now == dataset) return .{ .dataset = dataset, .slot = slot };
            dataset = now;
        }
    }

    /// Use live speeds that are written since the bundle was opened. True if
    /// there are any now that were not there before. Cheap enough for every
    /// second.
    pub fn findSpeeds(self: *Current) !bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.active.load(.acquire).findSpeeds();
    }

    /// Write down where requests went lately, for the next start.
    pub fn keepRecent(self: *Current) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.active.load(.acquire).keepRecent(self.settings);
    }

    /// Open the bundle again, prepare it beside the one in use, and swap. On
    /// an error the old one goes on serving. Requests never wait for this.
    /// `svc` names the settings to prepare metrics with.
    pub fn reload(self: *Current, svc: *const service.Service, report: *Report) !void {
        report.* = .{};
        if (self.reloading.swap(true, .acq_rel)) return error.ReloadInProgress;
        defer self.reloading.store(false, .release);
        if (self.stopping.load(.acquire)) return error.Cancelled;

        var diagnostic: reader.Diagnostic = .{};
        const next = Dataset.open(self.gpa, self.settings, &diagnostic) catch |err| {
            if (diagnostic.section) |kind| report.section = kind.filename();
            return err;
        };
        {
            errdefer next.close();
            try next.prepare(svc, self.settings.metric_preload, self.stopping);
            next.bundle.warm(self.settings.lock_hot, self.stopping);
            // Only a reload replaces the active one, and this is it.
            const places = try self.active.load(.acquire).recentPlaces(self.settings);
            defer self.gpa.free(places);
            try next.warmPlaces(places, self.stopping);
            if (self.stopping.load(.acquire)) return error.Cancelled;
        }
        self.mutex.lock();
        const old = self.active.swap(next, .seq_cst);
        self.mutex.unlock();
        _ = self.reloads.fetchAdd(1, .monotonic);
        for (self.pins) |*slot| while (slot.dataset.load(.seq_cst) == old) {
            if (self.stopping.load(.acquire)) {
                // The workers finish first, then `deinit` closes it.
                self.retired = old;
                return;
            }
            io.sleepMs(1);
        };
        old.close();
    }
};

test "each worker pins in its own cache line" {
    try std.testing.expect(@sizeOf(Current.Pin) >= std.atomic.cache_line);
    try std.testing.expectEqual(0, @sizeOf(Current.Pin) % std.atomic.cache_line);
}
