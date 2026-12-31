//! Local authenticated traffic feeder command support.
const std = @import("std");
const io = @import("../infra/io.zig");
const format = @import("../graph/format.zig");
const graph = @import("../graph/reader.zig");
const http = @import("../server/http.zig");
const feed = @import("../traffic/feed.zig");
const incidents_file = @import("../traffic/incidents.zig");
const poll = @import("../traffic/poll.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const OwnedFeeder = struct {
    bundle: graph.Bundle,
    feeder: feed.Feeder,
    path: []const u8,
    /// Of a file of the bundle, before it was opened.
    number: ?u64,
    /// Of a bundle that could not be opened. It is not tried again.
    refused: ?u64 = null,

    /// `path` has to stay. It is looked up again to follow a graph that
    /// replaces this one.
    pub fn open(a: std.mem.Allocator, path: []const u8, max_age: u64, deadline: io.Deadline) !OwnedFeeder {
        const number = numberOf(path);
        const dir = try io.Directory.open(path);
        defer dir.close();
        var bundle = try graph.Bundle.openInDir(dir, null);
        errdefer bundle.close();
        const index = bundle.view.edge_key_index orelse return error.MissingEdgeKeys;
        try index.verify(bundle.view.edges.len, deadline);
        return .{
            .feeder = try feed.Feeder.open(a, dir, try bundle.view.liveTrafficGraph(), index, max_age, deadline),
            .bundle = bundle,
            .path = path,
            .number = number,
        };
    }

    pub fn close(self: *OwnedFeeder) void {
        self.feeder.close();
        self.bundle.close();
    }

    /// The graph that the path leads to now, if it is another one. Speeds for
    /// the old one are of no use to a server that has reloaded.
    pub fn newer(self: *OwnedFeeder, a: std.mem.Allocator) ?OwnedFeeder {
        const number = numberOf(self.path) orelse return null;
        if (number == self.number or number == self.refused) return null;
        const next = open(a, self.path, self.feeder.max_age, .none) catch |err| {
            std.log.err("the new graph at {s} gets no live speeds ({t})", .{ self.path, err });
            self.refused = number;
            return null;
        };
        std.log.info("the live speeds are for the new graph at {s} from now on", .{self.path});
        return next;
    }

    /// A bundle keeps its files open, so nothing else can get their numbers.
    fn numberOf(path: []const u8) ?u64 {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const file = std.fmt.bufPrint(&buffer, "{s}/{s}", .{ path, format.SectionKind.edges.filename() }) catch return null;
        return io.fileNumber(file);
    }
};

pub const Admin = struct {
    feeder: *feed.Feeder,
    token_hash: [Sha256.digest_length]u8,
    mutex: io.Mutex = .{},

    pub fn init(feeder: *feed.Feeder, token: []const u8) Admin {
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(token, &digest, .{});
        return .{ .feeder = feeder, .token_hash = digest };
    }

    pub fn handler(self: *Admin) http.Handler {
        return .{ .context = self, .handle = handle };
    }

    /// Go on with the graph that has replaced the one of `owned`, whose feeder
    /// this has.
    pub fn follow(self: *Admin, a: std.mem.Allocator, owned: *OwnedFeeder) void {
        const next = owned.newer(a) orelse return;
        self.mutex.lock();
        defer self.mutex.unlock();
        owned.close();
        owned.* = next;
    }

    pub fn expire(self: *Admin, now: u64, deadline: io.Deadline) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        _ = try self.feeder.expire(now, deadline);
    }

    fn authenticate(self: *const Admin, request: *const http.Request) bool {
        var bearer: ?[]const u8 = null;
        for (request.headers) |header| {
            if (!std.ascii.eqlIgnoreCase(header.name, "Authorization")) continue;
            if (bearer != null) return false;
            const prefix = "Bearer ";
            if (header.value.len <= prefix.len or !std.ascii.eqlIgnoreCase(header.value[0..prefix.len], prefix)) return false;
            bearer = header.value[prefix.len..];
        }
        const token = bearer orelse return false;
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(token, &digest, .{});
        return std.crypto.timing_safe.eql([Sha256.digest_length]u8, digest, self.token_hash);
    }

    fn handle(context: *anyopaque, ctx: *http.Ctx, req: *const http.Request, res: *http.Response) void {
        const self: *Admin = @ptrCast(@alignCast(context));
        const incidents = std.mem.eql(u8, req.path, "/incidents");
        if (!incidents and !std.mem.eql(u8, req.path, "/traffic")) return respond(res, 404, "unknown traffic endpoint");
        if (req.method != .POST) {
            res.addHeader("Allow: POST") catch {};
            return respond(res, 405, "POST is required");
        }
        if (!self.authenticate(req)) {
            res.addHeader("WWW-Authenticate: Bearer") catch {};
            return respond(res, 401, "invalid bearer token");
        }
        const kind = inputFormat(req.header("Content-Type") orelse "") orelse
            return respond(res, 415, "use text/csv or application/x-ndjson");
        if (!incidents) return self.publish(ctx, req.body, kind, res);
        if (kind != .jsonl) return respond(res, 415, "use application/x-ndjson");
        self.publish(ctx, req.body, null, res);
    }

    /// Speeds in a format, or incidents.
    fn publish(self: *Admin, ctx: *http.Ctx, body: []const u8, speeds: ?feed.Format, res: *http.Response) void {
        if (speeds) |kind| self.send(ctx, body, kind, feed.Report, res) else self.send(ctx, body, {}, incidents_file.Report, res);
    }

    fn send(self: *Admin, ctx: *http.Ctx, input: []const u8, kind: anytype, comptime Report: type, res: *http.Response) void {
        const a = ctx.arena.allocator();
        const report: Report = self.apply(ctx, a, input, kind) catch |err| {
            if (err == error.DeadlineExceeded) return respond(res, 504, "traffic update deadline exceeded");
            return respond(res, 500, "could not publish traffic batch");
        };
        defer report.deinit(a);
        var output: io.Writer.Allocating = .init(res.gpa);
        defer output.deinit();
        std.json.Stringify.value(report, .{}, &output.writer) catch return respond(res, 500, "could not write traffic report");
        const body = output.toOwnedSlice() catch return respond(res, 500, "could not write traffic report");
        res.body = .fromOwnedSlice(body);
    }

    fn apply(self: *Admin, ctx: *const http.Ctx, a: std.mem.Allocator, body: []const u8, kind: anytype) !if (@TypeOf(kind) == void) incidents_file.Report else feed.Report {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (ctx.cancelled()) return error.DeadlineExceeded;
        const now = std.math.cast(u64, io.wallSeconds()) orelse return error.InvalidLiveTrafficTime;
        return if (@TypeOf(kind) == void) self.feeder.setIncidents(a, body, now, ctx.deadline) else self.feeder.apply(a, body, kind, now, ctx.deadline);
    }
};

/// Runs the feeds of a configuration, each in a thread of its own.
pub const Poller = struct {
    shared: *poll.Shared,
    /// What `shared` points into.
    owned: *OwnedFeeder,
    out: *io.Writer,
    /// Of `out`.
    mutex: io.Mutex = .{},
    failed: std.atomic.Value(bool) = .init(false),
    pausing: std.atomic.Value(bool) = .init(false),

    /// Whether all of them could be read.
    pub fn once(self: *Poller, gpa: std.mem.Allocator, feeds: []const poll.Feed) !bool {
        var fine = true;
        for (feeds) |*one| {
            var source = try poll.Source.open(gpa, one, 0, .none);
            defer source.close();
            fine = (try self.turn(gpa, &source)).result != .failed and fine;
        }
        return fine;
    }

    /// Until the process is told to end. A graph that replaces the one at the
    /// same path gets the speeds from then on.
    pub fn run(self: *Poller, gpa: std.mem.Allocator, feeds: []const poll.Feed) !void {
        const sources = try gpa.alloc(poll.Source, feeds.len);
        defer gpa.free(sources);
        var opened: usize = 0;
        defer for (sources[0..opened]) |*source| source.close();
        for (sources, feeds) |*source, *one| {
            source.* = try .open(gpa, one, io.monotonicNs() +% opened, .none);
            opened += 1;
        }
        const threads = try gpa.alloc(std.Thread, feeds.len);
        defer gpa.free(threads);
        while (try self.untilReplaced(gpa, sources, threads)) |next| {
            self.owned.close();
            self.owned.* = next;
            for (sources) |*source| source.forget();
        }
        if (self.failed.load(.acquire)) return error.TrafficPollFailed;
    }

    /// Null if the process is told to end first.
    fn untilReplaced(self: *Poller, gpa: std.mem.Allocator, sources: []poll.Source, threads: []std.Thread) !?OwnedFeeder {
        self.pausing.store(false, .release);
        var started: usize = 0;
        defer {
            self.pausing.store(true, .release);
            for (threads[0..started]) |thread| thread.join();
        }
        for (threads, sources) |*thread, *source| {
            thread.* = try std.Thread.spawn(.{}, follow, .{ self, gpa, source });
            started += 1;
        }
        var round: usize = 0;
        while (!ending()) : (round += 1) {
            io.sleepMs(250);
            _ = self.shared.expire(try wallTime(), io.Deadline.fromNowMs(120_000)) catch |err| if (err != error.DeadlineExceeded) return err;
            if (round % 8 == 0) if (self.owned.newer(gpa)) |next| return next;
        }
        return null;
    }

    fn follow(self: *Poller, gpa: std.mem.Allocator, source: *poll.Source) void {
        while (!ending() and !self.pausing.load(.acquire)) {
            if (io.monotonicNs() / std.time.ns_per_ms < source.schedule.next_ms) {
                io.sleepMs(100);
                continue;
            }
            _ = self.turn(gpa, source) catch |err| {
                std.log.err("traffic feed {s}: {s}", .{ source.feed.name, @errorName(err) });
                self.failed.store(true, .release);
                io.termination_requested.store(true, .release);
            };
        }
    }

    fn turn(self: *Poller, gpa: std.mem.Allocator, source: *poll.Source) !poll.Report {
        var storage: std.heap.ArenaAllocator = .init(gpa);
        defer storage.deinit();
        const report = try source.turn(storage.allocator(), self.shared, .network, try wallTime(), io.monotonicNs() / std.time.ns_per_ms, .none);
        self.mutex.lock();
        defer self.mutex.unlock();
        try std.json.Stringify.value(report, .{ .emit_null_optional_fields = false }, self.out);
        try self.out.writeByte('\n');
        try self.out.flush();
        return report;
    }

    fn ending() bool {
        return io.termination_requested.load(.acquire);
    }
};

fn wallTime() !u64 {
    return std.math.cast(u64, io.wallSeconds()) orelse error.InvalidLiveTrafficTime;
}

fn inputFormat(content_type: []const u8) ?feed.Format {
    const end = std.mem.indexOfScalar(u8, content_type, ';') orelse content_type.len;
    const mime = std.mem.trim(u8, content_type[0..end], " \t");
    if (std.ascii.eqlIgnoreCase(mime, "text/csv")) return .csv;
    if (std.ascii.eqlIgnoreCase(mime, "application/x-ndjson") or
        std.ascii.eqlIgnoreCase(mime, "application/ndjson") or
        std.ascii.eqlIgnoreCase(mime, "application/json")) return .jsonl;
    return null;
}

fn respond(res: *http.Response, status: u16, comptime message: []const u8) void {
    res.status = status;
    res.writeBody("{\"error\":\"" ++ message ++ "\"}") catch {};
}
