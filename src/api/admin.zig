//! The operator's own listener: reload the graphs, see which ones are served, and
//! read the counters. It is separate from the public one, and off unless it is configured.
const std = @import("std");
const http = @import("../server/http.zig");
const json_writer = @import("json_writer.zig");
const service = @import("service.zig");
const Current = @import("dataset.zig").Current;
const Report = @import("dataset.zig").Report;
const Region = @import("regions.zig").Region;
const Held = @import("regions.zig").Held;
const metrics = @import("../server/metrics.zig");
const Log = @import("../server/log.zig").Log;

pub const Admin = struct {
    /// Empty for a server without a graph, which has only its counters.
    graphs: []const Region = &.{},
    svc: *const service.Service,
    /// The pin of the one thread that this listener has.
    worker: usize,
    counters: ?*const metrics.Counters = null,
    log: ?*const Log = null,

    pub fn handler(self: *Admin) http.Handler {
        return .{ .context = self, .handle = handle };
    }

    fn handle(context: *anyopaque, _: *http.Ctx, req: *const http.Request, res: *http.Response) void {
        const self: *Admin = @ptrCast(@alignCast(context));
        self.answer(req, res) catch {
            res.status = 500;
            res.body.clearRetainingCapacity();
        };
    }

    fn answer(self: *Admin, req: *const http.Request, res: *http.Response) !void {
        if (std.mem.eql(u8, req.path, "/metrics")) if (self.counters) |counters| {
            if (req.method != .GET) {
                res.status = 405;
                return res.addHeader("Allow: GET");
            }
            return self.writeMetrics(counters, res);
        };
        const reload = std.mem.eql(u8, req.path, "/reload");
        if (self.graphs.len == 0 or (!reload and !std.mem.eql(u8, req.path, "/status"))) {
            res.status = 404;
            return;
        }
        if (req.method != @as(http.Method, if (reload) .POST else .GET)) {
            res.status = 405;
            return res.addHeader(if (reload) "Allow: POST" else "Allow: GET");
        }
        var writer = json_writer.Writer.init(res.gpa, &res.body);
        for (req.query) |parameter| if (std.mem.eql(u8, parameter.key, "bundle")) {
            for (self.graphs) |region| if (std.mem.eql(u8, region.name, parameter.value)) {
                return self.writeGraph(region, reload, res, &writer);
            };
            res.status = 404;
            return;
        };
        if (self.graphs.len == 1) return self.writeGraph(self.graphs[0], reload, res, &writer);
        try writer.beginObject();
        try writer.beginArrayField("bundles");
        // Each goes on with the graph that it has if the new one is refused.
        for (self.graphs) |region| try self.writeGraph(region, reload, res, &writer);
        try writer.endArray();
        try writer.endObject();
    }

    /// Tell which graph is served, after a reload if one is asked for and
    /// whether or not that worked.
    fn writeGraph(self: *Admin, region: Region, reload: bool, res: *http.Response, writer: *json_writer.Writer) !void {
        var report: Report = .{};
        const failure: ?anyerror = if (reload) if (region.datasets.reload(self.svc, &report)) |_| null else |err| err else null;
        if (failure) |err| res.status = @max(res.status, switch (err) {
            error.ReloadInProgress, error.Cancelled => @as(u16, 503),
            else => 500,
        });

        const pinned = region.datasets.pin(self.worker);
        defer pinned.release();
        try writer.beginObject();
        if (region.name.len != 0) try writer.field("name", region.name);
        if (failure) |err| {
            try writer.field("error", @as([]const u8, @errorName(err)));
            if (report.section) |section| try writer.field("section", section);
        }
        if (report.unchanged) try writer.field("unchanged", true);
        const uuid = std.fmt.bytesToHex(pinned.dataset.bundle.view.dataset_uuid, .lower);
        try writer.field("dataset", @as([]const u8, &uuid));
        try writer.field("tileset_last_modified", @as(u64, pinned.dataset.last_modified));
        try writer.field("reloads", region.datasets.reloads.load(.monotonic));
        if (pinned.dataset.fetched()) |progress| {
            try writer.field("fetched_bytes", progress.present);
            try writer.field("total_bytes", progress.total);
        }
        try writer.endObject();
    }

    fn writeMetrics(self: *const Admin, counters: *const metrics.Counters, res: *http.Response) !void {
        var text: std.Io.Writer.Allocating = .fromArrayList(res.gpa, &res.body);
        defer res.body = text.toArrayList();
        const w = &text.writer;
        res.content_type = "text/plain; version=0.0.4; charset=utf-8";
        try counters.write(w);
        if (self.log) |log| try metrics.value(w, "zr_log_lines_dropped_total", "counter", "Lines that the log's destination did not take in time.", log.dropped.load(.monotonic));
        if (self.graphs.len == 0) return;
        const held: Held = try .init(res.gpa, self.graphs, self.worker);
        defer held.release();
        const graphs: Graphs = .{ .writer = w, .regions = self.graphs, .pins = held.pins };
        try metrics.family(w, "zr_dataset_reloads_total", "counter", "Changes to a newer graph.");
        for (self.graphs) |region| try metrics.sample(w, "zr_dataset_reloads_total", region.name, region.datasets.reloads.load(.monotonic));

        // Counters start again at zero with every graph, as they may.
        try graphs.counters("responses", "zr_response_cache", .{
            .{ "hits", "Requests answered with an earlier answer." },
            .{ "misses", "Requests that could have been, but came first." },
            .{ "evicted", "Answers given up for others." },
        });
        try graphs.used("responses", "zr_response_cache_bytes", "Memory of the kept answers and their requests.");
        try graphs.counters("guides", "zr_guide_cache", .{
            .{ "hits", "Searches guided by what earlier ones to the same place learned." },
            .{ "kept", "Places that got a guide of their own." },
            .{ "evicted", "Guides given up for others." },
        });
        try graphs.used("guides", "zr_guide_cache_bytes", "Memory of the kept guides that nobody uses at the moment.");
        try graphs.metricBytes(0, "zr_metric_cache_bytes", "Memory of metrics and tables that are in no file.");
        try graphs.metricBytes(1, "zr_metric_cache_file_bytes", "Metrics and tables that are mapped from files.");
        try graphs.counters("metrics", "zr_metric_cache", .{
            .{ "hits", "Requests that found their metric." },
            .{ "misses", "Requests that did not." },
            .{ "scaled", "Misses that another metric could guide." },
            .{ "built", "Metrics built." },
            .{ "opened", "Metrics read from their files." },
            .{ "evicted", "Metrics given up for others." },
            .{ "failed", "Metrics that could not be built." },
        });
    }
};

/// The counters of the caches that each graph has of its own.
const Graphs = struct {
    writer: *std.Io.Writer,
    regions: []const Region,
    pins: []const Current.Pinned,

    /// Whether any graph has this cache.
    fn has(self: *const Graphs, comptime cache: []const u8) bool {
        for (self.pins) |pinned| if (@field(pinned.dataset, cache) != null) return true;
        return false;
    }

    fn counters(self: *const Graphs, comptime cache: []const u8, comptime prefix: []const u8, comptime entries: anytype) !void {
        if (!self.has(cache)) return;
        inline for (entries) |entry| {
            const name = prefix ++ "_" ++ entry[0] ++ "_total";
            try metrics.family(self.writer, name, "counter", entry[1]);
            for (self.regions, self.pins) |region, pinned| {
                const kept = @field(pinned.dataset, cache) orelse continue;
                try metrics.sample(self.writer, name, region.name, @field(kept.counters, entry[0]).load(.monotonic));
            }
        }
    }

    fn used(self: *const Graphs, comptime cache: []const u8, name: []const u8, help: []const u8) !void {
        if (!self.has(cache)) return;
        try metrics.family(self.writer, name, "gauge", help);
        for (self.regions, self.pins) |region, pinned| {
            const kept = @field(pinned.dataset, cache) orelse continue;
            try metrics.sample(self.writer, name, region.name, kept.used());
        }
    }

    /// What `held` tells of the metrics: memory and mapped files.
    fn metricBytes(self: *const Graphs, comptime which: usize, name: []const u8, help: []const u8) !void {
        if (!self.has("metrics")) return;
        try metrics.family(self.writer, name, "gauge", help);
        for (self.regions, self.pins) |region, pinned| {
            const cache = pinned.dataset.metrics orelse continue;
            try metrics.sample(self.writer, name, region.name, cache.held()[which]);
        }
    }
};

const testing = std.testing;

test "a server without a graph has its counters" {
    var counters: metrics.Counters = try .init(testing.allocator, 1, &service.action_names);
    defer counters.deinit(testing.allocator);
    const svc: service.Service = .{};
    var admin: Admin = .{ .svc = &svc, .worker = 0, .counters = &counters };
    counters.shards[0].count(&.{ .action = 12 }, 200, 40, 1000);
    const Call = struct { method: http.Method = .GET, path: []const u8, status: u16 };
    for ([_]Call{
        .{ .path = "/metrics", .status = 200 },
        .{ .method = .POST, .path = "/metrics", .status = 405 },
        .{ .path = "/status", .status = 404 },
        .{ .method = .POST, .path = "/reload", .status = 404 },
    }) |call| {
        var storage: std.heap.ArenaAllocator = .init(testing.allocator);
        defer storage.deinit();
        var arena: @import("../infra/arena.zig").Arena = .init(testing.allocator, .{});
        defer arena.deinit();
        var ctx: http.Ctx = .{ .worker_id = 0, .arena = &arena, .deadline = .none };
        const req: http.Request = .{ .method = call.method, .target = call.path, .path = call.path, .query = &.{}, .headers = &.{}, .body = "", .keep_alive = false };
        var res: http.Response = .{ .gpa = arena.allocator() };
        const handler = admin.handler();
        handler.handle(handler.context, &ctx, &req, &res);
        try testing.expectEqual(call.status, res.status);
        if (call.status != 200) continue;
        const samples = try metrics.parseText(storage.allocator(), res.body.items);
        try testing.expectEqual(1, samples.get("zr_http_requests_total{action=\"status\",status=\"200\"}").?);
    }
}
