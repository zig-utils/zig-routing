//! The operator's own listener: reload the graph, see which one is served, and
//! read the counters. It is separate from the public one, and off unless it is configured.
const std = @import("std");
const http = @import("../server/http.zig");
const json_writer = @import("json_writer.zig");
const service = @import("service.zig");
const Current = @import("dataset.zig").Current;
const Report = @import("dataset.zig").Report;
const metrics = @import("../server/metrics.zig");
const Log = @import("../server/log.zig").Log;
const CacheCounters = @import("../accel/cache.zig").Counters;

pub const Admin = struct {
    /// Null for a server without a graph, which has only its counters.
    datasets: ?*Current,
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
        const datasets = self.datasets orelse {
            res.status = 404;
            return;
        };
        if (!reload and !std.mem.eql(u8, req.path, "/status")) {
            res.status = 404;
            return;
        }
        if (req.method != @as(http.Method, if (reload) .POST else .GET)) {
            res.status = 405;
            return res.addHeader(if (reload) "Allow: POST" else "Allow: GET");
        }
        var report: Report = .{};
        const failure: ?anyerror = if (reload) if (datasets.reload(self.svc, &report)) |_| null else |err| err else null;
        if (failure) |err| res.status = switch (err) {
            error.ReloadInProgress, error.Cancelled => 503,
            else => 500,
        };

        // What is served now, whether or not the reload worked.
        const pinned = datasets.pin(self.worker);
        defer pinned.release();
        var writer = json_writer.Writer.init(res.gpa, &res.body);
        try writer.beginObject();
        if (failure) |err| {
            try writer.field("error", @as([]const u8, @errorName(err)));
            if (report.section) |section| try writer.field("section", section);
        }
        const uuid = std.fmt.bytesToHex(pinned.dataset.bundle.view.dataset_uuid, .lower);
        try writer.field("dataset", @as([]const u8, &uuid));
        try writer.field("tileset_last_modified", @as(u64, pinned.dataset.last_modified));
        try writer.field("reloads", datasets.reloads.load(.monotonic));
        try writer.endObject();
    }

    fn writeMetrics(self: *const Admin, counters: *const metrics.Counters, res: *http.Response) !void {
        var text: std.Io.Writer.Allocating = .fromArrayList(res.gpa, &res.body);
        defer res.body = text.toArrayList();
        const w = &text.writer;
        res.content_type = "text/plain; version=0.0.4; charset=utf-8";
        try counters.write(w);
        if (self.log) |log| try metrics.value(w, "zr_log_lines_dropped_total", "counter", "Lines that the log's destination did not take in time.", log.dropped.load(.monotonic));
        const datasets = self.datasets orelse return;
        try metrics.value(w, "zr_dataset_reloads_total", "counter", "Changes to a newer graph.", datasets.reloads.load(.monotonic));
        const pinned = datasets.pin(self.worker);
        defer pinned.release();
        var bound = self.svc.*;
        pinned.dataset.apply(&bound);
        // Counters start again at zero with every graph, as they may.
        if (bound.responses) |cache| {
            try metrics.value(w, "zr_response_cache_hits_total", "counter", "Requests answered with an earlier answer.", cache.counters.hits.load(.monotonic));
            try metrics.value(w, "zr_response_cache_misses_total", "counter", "Requests that could have been, but came first.", cache.counters.misses.load(.monotonic));
            try metrics.value(w, "zr_response_cache_evicted_total", "counter", "Answers given up for others.", cache.counters.evicted.load(.monotonic));
            try metrics.value(w, "zr_response_cache_bytes", "gauge", "Memory of the kept answers and their requests.", cache.used());
        }
        if (bound.guides) |cache| {
            try metrics.value(w, "zr_guide_cache_hits_total", "counter", "Searches guided by what earlier ones to the same place learned.", cache.counters.hits.load(.monotonic));
            try metrics.value(w, "zr_guide_cache_kept_total", "counter", "Places that got a guide of their own.", cache.counters.kept.load(.monotonic));
            try metrics.value(w, "zr_guide_cache_evicted_total", "counter", "Guides given up for others.", cache.counters.evicted.load(.monotonic));
            try metrics.value(w, "zr_guide_cache_bytes", "gauge", "Memory of the kept guides that nobody uses at the moment.", cache.used());
        }
        const cache = bound.metrics orelse return;
        const memory, const mapped = cache.held();
        try metrics.value(w, "zr_metric_cache_bytes", "gauge", "Memory of metrics and tables that are in no file.", memory);
        try metrics.value(w, "zr_metric_cache_file_bytes", "gauge", "Metrics and tables that are mapped from files.", mapped);
        inline for (.{
            .{ "hits", "Requests that found their metric." },
            .{ "misses", "Requests that did not." },
            .{ "scaled", "Misses that another metric could guide." },
            .{ "built", "Metrics built." },
            .{ "opened", "Metrics read from their files." },
            .{ "evicted", "Metrics given up for others." },
            .{ "failed", "Metrics that could not be built." },
        }) |entry| {
            const counter: *const @FieldType(CacheCounters, entry[0]) = &@field(cache.counters, entry[0]);
            try metrics.value(w, "zr_metric_cache_" ++ entry[0] ++ "_total", "counter", entry[1], counter.load(.monotonic));
        }
    }
};

const testing = std.testing;

test "a server without a graph has its counters" {
    var counters: metrics.Counters = try .init(testing.allocator, 1, &service.action_names);
    defer counters.deinit(testing.allocator);
    const svc: service.Service = .{};
    var admin: Admin = .{ .datasets = null, .svc = &svc, .worker = 0, .counters = &counters };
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
