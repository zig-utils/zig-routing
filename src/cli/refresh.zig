//! Newer data without downtime: download, build, check, swap, and a way back.
//!
//! One directory holds everything. `bundles` has a graph per state of the
//! sources, `current` is a link to the one in use, and `previous` to the one
//! before. A server opens `current`, and looks it up again when it reloads.
//! Whatever fails, `current` still leads to a graph that was served before.
const std = @import("std");
const io = @import("../infra/io.zig");
const http = @import("../server/http.zig");
const Arena = @import("../infra/arena.zig").Arena;
const Checksum = @import("../infra/config.zig").Config.Checksum;
const dataset = @import("../api/dataset.zig");
const Service = @import("../api/service.zig").Service;
const driver = @import("../build/driver.zig");
const download = @import("../build/download.zig");
const format = @import("../graph/format.zig");
const reader = @import("../graph/reader.zig");
const bench = @import("bench.zig");
const diff = @import("diff.zig");
const version = @import("build_options").version;
const Allocator = std.mem.Allocator;

/// A server may need this long to open a large graph and read it into memory.
const reload_timeout_ms = 30 * std.time.ms_per_min;
const request_timeout_ms = 60 * std.time.ms_per_s;
const max_checksum_bytes = 4096;
const max_corpus_bytes = 256 * 1024 * 1024;

pub const Settings = struct {
    directory: []const u8,
    sources: []const []const u8,
    checksum: Checksum = .md5,
    idle_ms: u64 = 60 * std.time.ms_per_s,
    /// Inputs, output and work directory are set here.
    build: driver.Options = .{ .work_dir = "" },
    /// Whatever else the graph depends on. When it changes, the graph is built again.
    fingerprint: []const u8 = "",
    /// How the server keeps its metrics. The path is set here.
    graph: dataset.Settings = .{ .path = "" },
    corpus: ?[]const u8 = null,
    corpus_share: f64 = 0.9,
    /// The operator's listener of the server. Without it the server goes on
    /// with the old graph until it is told to reload in another way.
    reload: ?bench.Target = null,
    /// Names the bundle to a server with several.
    reload_path: []const u8 = "/reload",
};

pub const Outcome = enum {
    /// The sources have nothing new.
    unchanged,
    /// They still have what was rolled back.
    rejected,
    published,
    /// The graph before is in use again.
    rolled_back,
};

pub const Step = enum { setup, checksum, download, build, verify, metrics, compare, reload };

pub const Diagnostic = struct {
    step: Step = .setup,
    /// The address or the file that the step was about.
    subject: ?[]const u8 = null,
    build: driver.Diagnostic = .{},
    /// How many of the corpus's answers were as they should be.
    share: ?f64 = null,
};

/// `arena` gets what the diagnostic points to. `svc` has the handlers for the
/// corpus.
pub fn run(arena: Allocator, gpa: Allocator, settings: Settings, svc: *const Service, progress: ?*io.Writer, diagnostic: *Diagnostic) !Outcome {
    const task: Task = try .begin(arena, gpa, settings, progress, diagnostic);
    defer task.root.close();
    return task.refresh(svc);
}

/// Go back to the graph before, and stay there until the sources change.
pub fn rollback(arena: Allocator, gpa: Allocator, settings: Settings, progress: ?*io.Writer, diagnostic: *Diagnostic) !Outcome {
    const task: Task = try .begin(arena, gpa, settings, progress, diagnostic);
    defer task.root.close();
    const now = try task.linked("current") orelse return error.NoGraph;
    const before = try task.linked("previous") orelse return error.NoPreviousGraph;
    const uuid = try task.verify(before);
    try task.publish(before, now, uuid);
    try task.root.link(try task.relative(now), "previous");
    try task.root.writeAtomic("rejected", now);
    task.say("back to {s}, and {s} stays out of use\n", .{ before, now });
    return .rolled_back;
}

const Task = struct {
    a: Allocator,
    gpa: Allocator,
    settings: Settings,
    progress: ?*io.Writer,
    diagnostic: *Diagnostic,
    root: io.Directory,

    fn begin(a: Allocator, gpa: Allocator, settings: Settings, progress: ?*io.Writer, diagnostic: *Diagnostic) !Task {
        diagnostic.* = .{ .subject = settings.directory };
        const root = try io.Directory.open(settings.directory);
        errdefer root.close();
        root.lockExclusive() catch |err| return if (err == error.WouldBlock) error.RefreshInProgress else err;
        return .{ .a = a, .gpa = gpa, .settings = settings, .progress = progress, .diagnostic = diagnostic, .root = root };
    }

    fn refresh(self: *const Task, svc: *const Service) !Outcome {
        if (self.settings.sources.len == 0) return error.MissingSources;
        const old = try self.linked("current");
        const digests = try self.a.alloc(download.Digest, self.settings.sources.len);
        const name = try self.identify(digests);
        if (old) |serving| if (std.mem.eql(u8, serving, name)) {
            self.say("{s} is up to date\n", .{name});
            return .unchanged;
        };
        const refused: []const u8 = io.readFileAlloc(self.a, try self.path("rejected"), 64) catch |err| if (err == error.FileNotFound) "" else return err;
        if (std.mem.eql(u8, refused, name)) {
            self.say("{s} was rolled back, waiting for newer data\n", .{name});
            return .rejected;
        }
        const bundles = try self.root.ensureChild("bundles");
        defer bundles.close();
        const built = if (bundles.child(name)) |dir| blk: {
            // An earlier run got this far. Its bundle has the name only when complete.
            dir.close();
            break :blk true;
        } else |err| if (err == error.FileNotFound) false else return err;
        if (!built) {
            const previous = try self.linked("previous");
            try sweep(bundles, self.a, &.{ old, previous });
            try self.build(name, digests);
        }
        const uuid = try self.verify(name);
        try self.tryOut(svc, name, old);
        try self.publish(name, old, uuid);
        if (old) |serving| try self.root.link(try self.relative(serving), "previous");
        try sweep(bundles, self.a, &.{ name, old });
        self.say("{s} is in use\n", .{name});
        return .published;
    }

    /// The name of the graph that the sources and settings of now lead to.
    fn identify(self: *const Task, digests: []download.Digest) ![:0]const u8 {
        self.at(.checksum, null);
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update(std.fmt.comptimePrint("{s} {d}\n", .{ version, format.version }));
        hash.update(self.settings.fingerprint);
        for (self.settings.sources, digests) |source, *digest| {
            const url = try std.fmt.allocPrint(self.a, "{s}.{t}", .{ source, self.settings.checksum });
            self.at(.checksum, url);
            digest.* = try download.Digest.parse(try download.fetchText(self.a, url, .{ .idle_ms = self.settings.idle_ms, .max_bytes = max_checksum_bytes }));
            if (std.meta.activeTag(digest.*) != @as(std.meta.Tag(download.Digest), switch (self.settings.checksum) {
                .md5 => .md5,
                .sha256 => .sha256,
            })) return error.InvalidChecksum;
            hash.update("\n");
            hash.update(digest.slice());
        }
        var bytes: [32]u8 = undefined;
        hash.final(&bytes);
        return self.a.dupeSentinel(u8, &std.fmt.bytesToHex(bytes[0..8].*, .lower), 0);
    }

    fn build(self: *const Task, name: []const u8, digests: []const download.Digest) !void {
        const downloads = try self.root.ensureChild("downloads");
        defer downloads.close();
        const files = try self.a.alloc(?[]const u8, digests.len);
        const inputs = try self.a.alloc([]const u8, digests.len);
        for (digests, files, inputs) |digest, *file, *input| {
            file.* = try std.fmt.allocPrint(self.a, "{x}.osm.pbf", .{digest.slice()});
            input.* = try std.fs.path.join(self.a, &.{ self.settings.directory, "downloads", file.*.? });
        }
        try sweep(downloads, self.a, files);
        for (self.settings.sources, digests, files) |source, digest, file| {
            self.at(.download, source);
            const terminated = try self.a.dupeSentinel(u8, file.?, 0);
            if (downloads.readFile(terminated)) |present| {
                present.close();
                continue;
            } else |err| if (err != error.FileNotFound) return err;
            const timer = io.Timer.start();
            const size = try download.fetchFile(self.gpa, source, downloads, terminated, digest, .{ .idle_ms = self.settings.idle_ms });
            self.say("downloaded {s} ({d} bytes) in {d} s\n", .{ source, size, timer.read() / std.time.ns_per_s });
        }

        self.at(.build, null);
        try self.root.deleteTree("work");
        var options = self.settings.build;
        options.inputs = inputs;
        options.work_dir = try self.path("work");
        options.output = try std.fs.path.join(self.a, &.{ self.settings.directory, "bundles", name });
        const result = try driver.run(self.gpa, options, self.progress, &self.diagnostic.build);
        result.deinit(self.gpa);
        try self.root.deleteTree("work");
        try sweep(downloads, self.a, &.{});
    }

    /// Check every byte of a bundle. Returns what a server calls it.
    fn verify(self: *const Task, name: []const u8) !format.DatasetUuid {
        self.at(.verify, name);
        var found: reader.Diagnostic = .{};
        var bundle = reader.Bundle.openVerified(try self.target(name), .none, &found) catch |err| {
            if (found.section) |section| self.diagnostic.subject = section.filename();
            return err;
        };
        defer bundle.close();
        return bundle.view.dataset_uuid;
    }

    /// Have the metrics of the new graph on disk, and compare its answers
    /// with those of the old one.
    fn tryOut(self: *const Task, svc: *const Service, name: []const u8, old: ?[]const u8) !void {
        self.at(.metrics, name);
        const new_graph = try self.open(name);
        defer new_graph.close();
        const running: std.atomic.Value(bool) = .init(false);
        try new_graph.prepare(svc, self.settings.graph.metric_preload, &running);
        if (new_graph.metrics) |metrics| if (metrics.counters.failed.load(.monotonic) != 0) return error.MetricFailed;

        const corpus = self.settings.corpus orelse return;
        self.at(.compare, corpus);
        const lines = try diff.parseCorpus(self.a, try io.readFileAlloc(self.a, corpus, max_corpus_bytes), "/route");
        // A graph of an earlier version of this program cannot be opened.
        const old_graph: ?*dataset.Dataset = if (old) |serving| self.open(serving) catch null else null;
        defer if (old_graph) |graph| graph.close();
        const share = if (old_graph) |graph| try self.compare(svc, graph, new_graph, lines) else try self.answered(svc, new_graph, lines);
        self.diagnostic.share = share;
        if (share < self.settings.corpus_share) return error.AnswersChanged;
    }

    fn open(self: *const Task, name: []const u8) !*dataset.Dataset {
        var settings = self.settings.graph;
        settings.path = try self.target(name);
        settings.response_bytes = 0;
        settings.guide_bytes = 0;
        return dataset.Dataset.open(self.gpa, settings, null);
    }

    /// Speed limits and streets change from one day to the next, so a way may
    /// differ by more than between two programs that read the same map.
    const summary_tolerance = 0.05;

    const scorers = [_]diff.Scorer{
        .{ .name = "status", .gate = "", .min_rate = 0, .score = diff.scoreStatus },
        .{ .name = "length", .gate = "", .min_rate = 0, .score = sameLength },
        .{ .name = "time", .gate = "", .min_rate = 0, .score = sameTime },
    };

    fn sameLength(a: Allocator, ex: *const diff.Exchange) Allocator.Error!diff.Verdict {
        return diff.scoreSummary(a, ex, "/trip/summary/length", summary_tolerance);
    }

    fn sameTime(a: Allocator, ex: *const diff.Exchange) Allocator.Error!diff.Verdict {
        return diff.scoreSummary(a, ex, "/trip/summary/time", summary_tolerance);
    }

    /// The least share over what is compared: the status, the length and the time.
    fn compare(self: *const Task, svc: *const Service, old: *const dataset.Dataset, new: *const dataset.Dataset, lines: []const diff.Line) !f64 {
        var tallies: [scorers.len]diff.Tally = @splat(.{});
        var report: diff.Report = .{ .scorers = &scorers, .tallies = &tallies };
        defer for (&tallies) |*tally| tally.deinit(self.gpa);
        var before: Asker = .init(self.gpa, svc, old);
        defer before.deinit();
        var after: Asker = .init(self.gpa, svc, new);
        defer after.deinit();
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        for (lines) |line| {
            _ = scratch.reset(.retain_capacity);
            try diff.scorePair(self.gpa, scratch.allocator(), &report, 0, line, before.ask(line), after.ask(line), null, null);
        }
        var least: f64 = 1;
        for (scorers, &tallies) |scorer, *tally| {
            least = @min(least, tally.rate());
            self.say("the {s} is as before in {d:.1}% of {d} answers\n", .{ scorer.name, 100 * tally.rate(), tally.passed + tally.failed });
        }
        return least;
    }

    fn answered(self: *const Task, svc: *const Service, graph: *const dataset.Dataset, lines: []const diff.Line) !f64 {
        var asker: Asker = .init(self.gpa, svc, graph);
        defer asker.deinit();
        var good: usize = 0;
        for (lines) |line| good += @intFromBool(asker.ask(line).status == 200);
        const share = @as(f64, @floatFromInt(good)) / @as(f64, @floatFromInt(lines.len));
        self.say("{d:.1}% of {d} requests have an answer\n", .{ 100 * share, lines.len });
        return share;
    }

    /// Lead `current` to another graph and have the server open it. If it
    /// does not, everything is as before.
    fn publish(self: *const Task, name: []const u8, old: ?[]const u8, uuid: format.DatasetUuid) !void {
        self.at(.reload, name);
        try self.root.link(try self.relative(name), "current");
        const serving = old orelse return;
        const address = self.settings.reload orelse {
            self.say("no admin_listen is set, so tell the server to reload\n", .{});
            return;
        };
        self.askReload(address, uuid) catch |err| {
            try self.root.link(try self.relative(serving), "current");
            // Without a clear answer it may have the new one after all.
            if (err != error.ReloadRefused) self.askReload(address, null) catch {};
            return err;
        };
    }

    fn askReload(self: *const Task, address: bench.Target, uuid: ?format.DatasetUuid) !void {
        var client: diff.Client = try .init(address, reload_timeout_ms);
        defer client.deinit(self.gpa);
        // Without a body it would be a GET.
        const response = try client.exchange(self.gpa, .{ .path = self.settings.reload_path, .body = "{}", .number = 0 });
        if (response.status != 200) return error.ReloadRefused;
        const expected = std.fmt.bytesToHex(uuid orelse return, .lower);
        if (std.mem.indexOf(u8, response.body, &expected) == null) return error.OtherGraphServed;
    }

    /// What a link of ours leads to, by its name in `bundles`.
    fn linked(self: *const Task, name: [:0]const u8) !?[:0]const u8 {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const text = try self.root.readLink(name, &buf) orelse return null;
        if (!std.mem.startsWith(u8, text, prefix) or std.mem.indexOfScalarPos(u8, text, prefix.len, '/') != null) return error.ForeignLink;
        return try self.a.dupeSentinel(u8, text[prefix.len..], 0);
    }

    const prefix = "bundles/";

    /// Where the link to a bundle leads, seen from the directory.
    fn relative(self: *const Task, name: []const u8) ![:0]const u8 {
        return std.fmt.allocPrintSentinel(self.a, prefix ++ "{s}", .{name}, 0);
    }

    fn target(self: *const Task, name: []const u8) ![:0]const u8 {
        return std.fmt.allocPrintSentinel(self.a, "{s}/" ++ prefix ++ "{s}", .{ self.settings.directory, name }, 0);
    }

    fn path(self: *const Task, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.a, &.{ self.settings.directory, name });
    }

    fn at(self: *const Task, step: Step, subject: ?[]const u8) void {
        self.diagnostic.step = step;
        self.diagnostic.subject = subject;
    }

    fn say(self: *const Task, comptime text: []const u8, args: anytype) void {
        const out = self.progress orelse return;
        out.print(text, args) catch return;
        out.flush() catch {};
    }
};

/// Delete everything in a directory but these.
fn sweep(dir: io.Directory, a: Allocator, keep: []const ?[]const u8) !void {
    const Names = struct {
        a: Allocator,
        keep: []const ?[]const u8,
        list: std.ArrayList([:0]const u8) = .empty,

        fn visit(self: *@This(), name: []const u8) !void {
            for (self.keep) |kept| if (kept) |wanted| if (std.mem.eql(u8, wanted, name)) return;
            try self.list.append(self.a, try self.a.dupeSentinel(u8, name, 0));
        }
    };
    var names: Names = .{ .a = a, .keep = keep };
    try dir.eachEntry(&names, Names.visit);
    for (names.list.items) |name| try dir.deleteTree(name);
}

/// Puts requests to a graph in this process.
const Asker = struct {
    svc: Service,
    arena: Arena,
    scratch: Arena,

    fn init(gpa: Allocator, base: *const Service, graph: *const dataset.Dataset) Asker {
        var svc = base.*;
        svc.graphs = &.{};
        graph.apply(&svc);
        return .{ .svc = svc, .arena = .init(gpa, .{}), .scratch = .init(gpa, .{}) };
    }

    fn deinit(self: *Asker) void {
        self.arena.deinit();
        self.scratch.deinit();
    }

    /// Valid until the next request.
    fn ask(self: *Asker, line: diff.Line) diff.Response {
        self.arena.reset();
        self.scratch.reset();
        var ctx: http.Ctx = .{ .worker_id = 0, .arena = &self.arena, .scratch = &self.scratch, .deadline = .fromNowMs(request_timeout_ms) };
        const split = std.mem.indexOfScalar(u8, line.path, '?');
        const req: http.Request = .{
            .method = if (line.body.len == 0) .GET else .POST,
            .target = line.path,
            .path = line.path[0 .. split orelse line.path.len],
            .query = if (split) |mark| http.parseQuery(self.arena.allocator(), line.path[mark + 1 ..]) catch &.{} else &.{},
            .headers = &.{},
            .body = line.body,
            .keep_alive = false,
        };
        var res: http.Response = .{ .gpa = self.arena.allocator() };
        self.svc.handle(&ctx, &req, &res);
        return .{ .status = res.status, .body = res.body.items };
    }
};
