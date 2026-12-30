//! What the server counts, and `/metrics` in the Prometheus text format.
//!
//! Every worker thread writes to a shard of its own, so counting shares no
//! cache line with other threads. Reading adds the shards up. Values that are
//! read while a request is counted can be one request apart.

const std = @import("std");
const io = @import("../infra/io.zig");
const Writer = std.Io.Writer;

/// Where the time of a request goes, in order.
pub const Phase = enum {
    /// Wait for a thread for heavy requests, with what it took to find out
    /// that the request is one.
    wait,
    /// Read the request's JSON or protobuf.
    parse,
    /// Find the streets at its locations.
    locate,
    /// Search a route, fill a matrix or a grid, or match a trace.
    search,
    /// The rest: directions, contours, and writing the answer.
    answer,
};

/// What told the search how far the destination is.
pub const Guide = enum {
    /// The straight line, or an action that needs none.
    none,
    /// A metric of the very costing options.
    metric,
    /// The metric of similar options, scaled down.
    scaled,
    /// Tables between cells.
    tables,
};

/// Written by whoever handles a request, on the worker's thread.
pub const Record = struct {
    /// Index into `Counters.actions`. The first is for requests that name none.
    action: u8 = 0,
    guide: Guide = .none,
    /// The answer was kept from an earlier request.
    cached: bool = false,
    /// Zero outside of the server, where nothing is recorded.
    last_ns: u64 = 0,
    phase_ns: [std.enums.values(Phase).len]u64 = @splat(0),

    /// The time since the last mark was spent on `phase`.
    pub noinline fn mark(self: *Record, phase: Phase) void {
        if (self.last_ns == 0) return;
        const now = io.monotonicNs();
        self.phase_ns[@backingInt(phase)] += now -| self.last_ns;
        self.last_ns = now;
    }

    /// The value of a `Server-Timing` header, in milliseconds.
    pub fn writeTiming(self: *const Record, w: *Writer) Writer.Error!void {
        var separator: []const u8 = "";
        for (std.enums.values(Phase), self.phase_ns) |phase, ns| if (ns != 0) {
            try w.print("{s}{t};dur={d}.{d:0>6}", .{ separator, phase, ns / std.time.ns_per_ms, ns % std.time.ns_per_ms });
            separator = ", ";
        };
    }
};

/// Bucket bounds of the latency histograms, in milliseconds and as labels in seconds.
const bounds_ms = [_]u64{ 1, 2, 5, 10, 20, 50, 100, 200, 500, 1000, 2000, 5000, 10_000, 30_000, 120_000 };
const bounds_text = [bounds_ms.len][]const u8{ "0.001", "0.002", "0.005", "0.01", "0.02", "0.05", "0.1", "0.2", "0.5", "1", "2", "5", "10", "30", "120" };

/// Bucket bounds of the phases, many of which take microseconds.
const phase_bounds_us = [_]u64{ 10, 100, 1000, 10_000, 100_000, 1_000_000, 10_000_000 };
const phase_bounds_text = [phase_bounds_us.len][]const u8{ "0.00001", "0.0001", "0.001", "0.01", "0.1", "1", "10" };

/// Statuses with a counter of their own. All others share the last one.
const statuses = [_]u16{ 200, 204, 400, 404, 405, 408, 411, 413, 431, 499, 500, 501, 503, 504 };

/// The most actions a server can have.
pub const most_actions = 16;

/// Written by one thread, read by any.
const Counter = struct {
    value: std.atomic.Value(u64) = .init(0),

    fn add(self: *Counter, n: u64) void {
        // One writer, so the sum needs no locked instruction.
        self.value.store(self.value.raw +% n, .monotonic);
    }

    fn get(self: *const Counter) u64 {
        return self.value.load(.monotonic);
    }
};

const ByAction = struct {
    status: [statuses.len + 1]Counter = @splat(.{}),
    /// One more than the bounds, for what took longer.
    took: [bounds_ms.len + 1]Counter = @splat(.{}),
    took_ns: Counter = .{},
    phases: [std.enums.values(Phase).len]ByPhase = @splat(.{}),
};

const ByPhase = struct {
    took: [phase_bounds_us.len + 1]Counter = @splat(.{}),
    took_ns: Counter = .{},
};

pub const Shard = struct {
    actions: [most_actions]ByAction align(std.atomic.cache_line) = @splat(.{}),
    guides: [std.enums.values(Guide).len]Counter = @splat(.{}),
    bytes: Counter = .{},
    open: Counter = .{},
    memory_peak: Counter = .{},

    pub fn count(self: *Shard, record: *const Record, status: u16, bytes: u64, took_ns: u64) void {
        const action = &self.actions[@min(record.action, most_actions - 1)];
        action.status[std.mem.indexOfScalar(u16, &statuses, status) orelse statuses.len].add(1);
        const bucket = for (bounds_ms, 0..) |ms, i| {
            if (took_ns <= ms * std.time.ns_per_ms) break i;
        } else bounds_ms.len;
        action.took[bucket].add(1);
        action.took_ns.add(took_ns);
        for (&action.phases, record.phase_ns) |*phase, ns| if (ns != 0) {
            const slot = for (phase_bounds_us, 0..) |us, i| {
                if (ns <= us * std.time.ns_per_us) break i;
            } else phase_bounds_us.len;
            phase.took[slot].add(1);
            phase.took_ns.add(ns);
        };
        self.guides[@backingInt(record.guide)].add(1);
        self.bytes.add(bytes);
    }

    pub fn setOpen(self: *Shard, connections: usize) void {
        self.open.value.store(connections, .monotonic);
    }

    pub fn holds(self: *Shard, bytes: usize) void {
        if (bytes > self.memory_peak.value.raw) self.memory_peak.value.store(bytes, .monotonic);
    }
};

/// The requests that have threads of their own.
pub const Load = struct {
    waiting: std.atomic.Value(u64) = .init(0),
    running: std.atomic.Value(u64) = .init(0),
    refused: std.atomic.Value(u64) = .init(0),
};

pub const Counters = struct {
    /// One for each worker thread.
    shards: []Shard,
    /// Names by `Record.action`.
    actions: []const []const u8,
    load: ?*const Load = null,

    pub fn init(gpa: std.mem.Allocator, workers: usize, actions: []const []const u8) !Counters {
        std.debug.assert(actions.len <= most_actions);
        const shards = try gpa.alloc(Shard, workers);
        @memset(shards, .{});
        return .{ .shards = shards, .actions = actions };
    }

    pub fn deinit(self: *Counters, gpa: std.mem.Allocator) void {
        gpa.free(self.shards);
        self.* = undefined;
    }

    pub fn write(self: *const Counters, w: *Writer) Writer.Error!void {
        try family(w, "zr_http_requests_total", "counter", "Requests answered.");
        for (self.actions, 0..) |action, i| for (0..statuses.len + 1) |slot| {
            const n = self.sum(.{ "actions", "status" }, i, slot);
            if (n == 0) continue;
            try w.print("zr_http_requests_total{{action=\"{s}\",status=\"", .{action});
            if (slot < statuses.len) try w.print("{d}", .{statuses[slot]}) else try w.writeAll("other");
            try w.print("\"}} {d}\n", .{n});
        };

        try family(w, "zr_http_request_seconds", "histogram", "Time from the whole request to its answer.");
        for (self.actions, 0..) |action, i| {
            var buckets: [bounds_ms.len + 1]u64 = undefined;
            var total: u64 = 0;
            for (&buckets, 0..) |*bucket, slot| {
                total += self.sum(.{ "actions", "took" }, i, slot);
                bucket.* = total;
            }
            if (total == 0) continue;
            for (bounds_text, buckets[0..bounds_ms.len]) |bound, n|
                try w.print("zr_http_request_seconds_bucket{{action=\"{s}\",le=\"{s}\"}} {d}\n", .{ action, bound, n });
            try w.print("zr_http_request_seconds_bucket{{action=\"{s}\",le=\"+Inf\"}} {d}\n", .{ action, total });
            var ns: u64 = 0;
            for (self.shards) |*shard| ns += shard.actions[i].took_ns.get();
            try w.print("zr_http_request_seconds_sum{{action=\"{s}\"}} {d}\n", .{ action, seconds(ns) });
            try w.print("zr_http_request_seconds_count{{action=\"{s}\"}} {d}\n", .{ action, total });
        }

        try family(w, "zr_http_request_phase_seconds", "histogram", "Time by what a worker did.");
        for (self.actions, 0..) |action, i| for (std.enums.values(Phase)) |phase| {
            var buckets: [phase_bounds_us.len + 1]u64 = @splat(0);
            var ns: u64 = 0;
            for (self.shards) |*shard| {
                const counted = &shard.actions[i].phases[@backingInt(phase)];
                for (&buckets, &counted.took) |*bucket, *counter| bucket.* += counter.get();
                ns += counted.took_ns.get();
            }
            var total: u64 = 0;
            for (&buckets) |*bucket| {
                total += bucket.*;
                bucket.* = total;
            }
            if (total == 0) continue;
            for (phase_bounds_text ++ .{"+Inf"}, buckets) |bound, n|
                try w.print("zr_http_request_phase_seconds_bucket{{action=\"{s}\",phase=\"{t}\",le=\"{s}\"}} {d}\n", .{ action, phase, bound, n });
            try w.print("zr_http_request_phase_seconds_sum{{action=\"{s}\",phase=\"{t}\"}} {d}\n", .{ action, phase, seconds(ns) });
            try w.print("zr_http_request_phase_seconds_count{{action=\"{s}\",phase=\"{t}\"}} {d}\n", .{ action, phase, total });
        };

        try family(w, "zr_searches_total", "counter", "Requests by what guided their search.");
        for (std.enums.values(Guide)) |guide| if (guide != .none) {
            var n: u64 = 0;
            for (self.shards) |*shard| n += shard.guides[@backingInt(guide)].get();
            try w.print("zr_searches_total{{guide=\"{t}\"}} {d}\n", .{ guide, n });
        };

        var bytes: u64 = 0;
        var open: u64 = 0;
        var peak: u64 = 0;
        for (self.shards) |*shard| {
            bytes += shard.bytes.get();
            open += shard.open.get();
            peak = @max(peak, shard.memory_peak.get());
        }
        try value(w, "zr_http_response_bytes_total", "counter", "Bytes of all answers.", bytes);
        try value(w, "zr_http_open_connections", "gauge", "Connections open now.", open);
        if (self.load) |load| {
            try value(w, "zr_heavy_requests_waiting", "gauge", "Heavy requests that wait for a thread.", load.waiting.load(.monotonic));
            try value(w, "zr_heavy_requests_running", "gauge", "Heavy requests under way.", load.running.load(.monotonic));
            try value(w, "zr_heavy_requests_refused_total", "counter", "Heavy requests refused because too many waited.", load.refused.load(.monotonic));
        }
        try value(w, "zr_request_memory_peak_bytes", "gauge", "The most memory that one worker held for a request.", peak);
    }

    fn sum(self: *const Counters, comptime fields: [2][]const u8, action: usize, slot: usize) u64 {
        var total: u64 = 0;
        for (self.shards) |*shard| total += @field(@field(shard, fields[0])[action], fields[1])[slot].get();
        return total;
    }
};

fn seconds(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_s;
}

pub fn family(w: *Writer, name: []const u8, kind: []const u8, help: []const u8) Writer.Error!void {
    try w.print("# HELP {s} {s}\n# TYPE {s} {s}\n", .{ name, help, name, kind });
}

/// A metric without labels.
pub fn value(w: *Writer, name: []const u8, kind: []const u8, help: []const u8, n: u64) Writer.Error!void {
    try family(w, name, kind, help);
    try sample(w, name, "", n);
}

/// One value of a family. An empty bundle has no label.
pub fn sample(w: *Writer, name: []const u8, bundle: []const u8, n: u64) Writer.Error!void {
    if (bundle.len == 0) return w.print("{s} {d}\n", .{ name, n });
    try w.print("{s}{{bundle=\"{s}\"}} {d}\n", .{ name, bundle, n });
}

const testing = std.testing;

/// Reads the text format strictly: every sample belongs to the family
/// declared last, has quoted labels and a number, and appears once.
pub fn parseText(a: std.mem.Allocator, text: []const u8) !std.StringArrayHashMapUnmanaged(f64) {
    var samples: std.StringArrayHashMapUnmanaged(f64) = .empty;
    var families: std.StringArrayHashMapUnmanaged(void) = .empty;
    if (!std.mem.endsWith(u8, text, "\n")) return error.NoFinalNewline;
    var name: []const u8 = "";
    var kind: []const u8 = "";
    var lines = std.mem.splitScalar(u8, text[0 .. text.len - 1], '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "# HELP ")) {
            var words = std.mem.splitScalar(u8, line["# HELP ".len..], ' ');
            name = words.first();
            if ((try families.getOrPut(a, name)).found_existing) return error.FamilyTwice;
            const next = lines.next() orelse return error.NoType;
            if (!std.mem.startsWith(u8, next, "# TYPE ")) return error.NoType;
            var typed = std.mem.splitScalar(u8, next["# TYPE ".len..], ' ');
            if (!std.mem.eql(u8, typed.first(), name)) return error.OtherType;
            kind = typed.next() orelse return error.NoType;
            continue;
        }
        const space = std.mem.lastIndexOfScalar(u8, line, ' ') orelse return error.NoValue;
        const series = line[0..space];
        const brace = std.mem.indexOfScalar(u8, series, '{') orelse series.len;
        const base = series[0..brace];
        if (!std.mem.startsWith(u8, base, name)) return error.OtherFamily;
        const suffix = base[name.len..];
        const known = if (std.mem.eql(u8, kind, "histogram"))
            std.mem.eql(u8, suffix, "_bucket") or std.mem.eql(u8, suffix, "_sum") or std.mem.eql(u8, suffix, "_count")
        else
            suffix.len == 0;
        if (!known) return error.OtherFamily;
        if (brace < series.len) {
            if (series[series.len - 1] != '}') return error.OpenLabels;
            var labels = std.mem.splitScalar(u8, series[brace + 1 .. series.len - 1], ',');
            while (labels.next()) |label| {
                const equals = std.mem.indexOfScalar(u8, label, '=') orelse return error.InvalidLabel;
                const quoted = label[equals + 1 ..];
                if (equals == 0 or quoted.len < 2 or quoted[0] != '"' or quoted[quoted.len - 1] != '"') return error.InvalidLabel;
            }
        }
        const slot = try samples.getOrPut(a, series);
        if (slot.found_existing) return error.SampleTwice;
        slot.value_ptr.* = try std.fmt.parseFloat(f64, line[space + 1 ..]);
    }
    return samples;
}

test "counters of all workers add up in the text format" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var counters: Counters = try .init(testing.allocator, 3, &.{ "none", "route", "status" });
    defer counters.deinit(testing.allocator);
    for (counters.shards, 0..) |*shard, i| {
        var record: Record = .{ .action = 1, .guide = .tables };
        record.phase_ns[@backingInt(Phase.search)] = 500 * std.time.ns_per_ms;
        shard.count(&record, 200, 1000, 3 * std.time.ns_per_ms);
        shard.count(&record, 200, 1000, 90 * std.time.ns_per_ms);
        shard.count(&.{ .action = 1 }, 418, 10, std.time.ns_per_hour);
        shard.setOpen(5);
        shard.setOpen(2);
        shard.holds(100 * (i + 1));
        shard.holds(50);
    }
    const load: Load = .{ .waiting = .init(4), .refused = .init(7) };
    counters.load = &load;
    var text: Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try counters.write(&text.writer);
    const samples = try parseText(a, text.written());
    for ([_]struct { []const u8, f64 }{
        .{ "zr_http_requests_total{action=\"route\",status=\"200\"}", 6 },
        .{ "zr_http_requests_total{action=\"route\",status=\"other\"}", 3 },
        .{ "zr_http_request_seconds_bucket{action=\"route\",le=\"0.002\"}", 0 },
        .{ "zr_http_request_seconds_bucket{action=\"route\",le=\"0.005\"}", 3 },
        .{ "zr_http_request_seconds_bucket{action=\"route\",le=\"0.1\"}", 6 },
        .{ "zr_http_request_seconds_bucket{action=\"route\",le=\"120\"}", 6 },
        .{ "zr_http_request_seconds_bucket{action=\"route\",le=\"+Inf\"}", 9 },
        .{ "zr_http_request_seconds_count{action=\"route\"}", 9 },
        .{ "zr_http_request_phase_seconds_sum{action=\"route\",phase=\"search\"}", 3 },
        .{ "zr_http_request_phase_seconds_count{action=\"route\",phase=\"search\"}", 6 },
        .{ "zr_http_request_phase_seconds_bucket{action=\"route\",phase=\"search\",le=\"0.1\"}", 0 },
        .{ "zr_http_request_phase_seconds_bucket{action=\"route\",phase=\"search\",le=\"1\"}", 6 },
        .{ "zr_http_request_phase_seconds_bucket{action=\"route\",phase=\"search\",le=\"+Inf\"}", 6 },
        .{ "zr_searches_total{guide=\"tables\"}", 6 },
        .{ "zr_searches_total{guide=\"metric\"}", 0 },
        .{ "zr_http_response_bytes_total", 6030 },
        .{ "zr_http_open_connections", 6 },
        .{ "zr_request_memory_peak_bytes", 300 },
        .{ "zr_heavy_requests_waiting", 4 },
        .{ "zr_heavy_requests_running", 0 },
        .{ "zr_heavy_requests_refused_total", 7 },
    }) |expected| {
        errdefer std.debug.print("{s}\n", .{expected[0]});
        try testing.expectApproxEqAbs(expected[1], samples.get(expected[0]) orelse return error.NoSuchSample, 1e-9);
    }
    try testing.expectApproxEqAbs(3 * (3600 + 0.093), samples.get("zr_http_request_seconds_sum{action=\"route\"}").?, 1e-6);
    // Nobody asked for a status, so nothing is said about it.
    try testing.expectEqual(null, std.mem.indexOf(u8, text.written(), "action=\"status\""));
}
