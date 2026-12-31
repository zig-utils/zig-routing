//! Time, distance and cost from every source to every target.
//!
//! Every pair is an ordinary exact route. The potential of a target is
//! shared by all sources, and threads take the targets one by one. This
//! replaces src/thor/costmatrix.cc and src/thor/timedistancematrix.cc of
//! Valhalla 3.9.3, whose cells can differ from the route between the pair.

const std = @import("std");
const api = @import("../api/request.zig");
const graph = @import("../graph/root.zig");
const guide = @import("../accel/guide.zig");
const memory = @import("../infra/arena.zig");
const Share = @import("../infra/crew.zig").Share;
const snap = @import("../snap/search.zig");
const core = @import("search.zig");
const Recorder = @import("record.zig").Recorder;
const endpoints = @import("endpoints.zig");
const queue = @import("queue.zig");
const multi = @import("multi.zig");
const legs = @import("legs.zig");
const alternates = @import("alternates.zig");
const sweep = @import("sweep.zig");
const EdgeId = graph.format.EdgeId;
const View = graph.reader.View;

pub const Cell = struct {
    found: bool = false,
    cost: f32 = 0,
    secs: f32 = 0,
    metres: u32 = 0,
    /// The first and the last edge of the route.
    begin: EdgeId = @fromBackingInt(@as(u32, 0)),
    end: EdgeId = @fromBackingInt(@as(u32, 0)),
    date_time: ?[]const u8 = null,
    time_zone_offset: ?[]const u8 = null,
    time_zone_name: ?[]const u8 = null,
    /// Encoded with six decimals when shapes were asked for.
    shape: []const u8 = "",
};

pub const Query = struct {
    sources: []const api.Location,
    targets: []const api.Location,
    from: []const snap.PathLocation,
    to: []const snap.PathLocation,
    settings: multi.Options,
    guidance: guide.Settings,
    metric: ?guide.Weights = null,
    /// Pairs, by source and then by target, that no street connects. They
    /// are not searched.
    apart: ?[]const bool = null,
    /// Tables of the costing. They serve requests without a time, shapes or
    /// exclusions, and find the same cells.
    prices: ?sweep.Prices = null,
    share: Share = .{},
    shapes: bool = false,
    /// Only for a single thread without `prices`.
    recorder: ?*Recorder = null,
};

/// Whether tables can fill the cells of a request.
pub fn fitsTables(kernel: anytype, settings: *const multi.Options, shapes: bool) bool {
    return !shapes and settings.date_time_type == .no_time and settings.search.excluded.len == 0 and core.linearCosts(kernel) == null;
}

/// Cells by source, then by target.
pub const Matrix = struct {
    cells: []Cell,
    gpa: std.mem.Allocator,
    /// Holds the shapes and times that one thread found.
    results: []memory.Arena,
    budget: *memory.Budget,

    /// Cells that are filled by other means.
    pub fn init(gpa: std.mem.Allocator, count: usize) !Matrix {
        const budget = try gpa.create(memory.Budget);
        errdefer gpa.destroy(budget);
        budget.* = .{ .limit = 0 };
        const cells = try gpa.alloc(Cell, count);
        errdefer gpa.free(cells);
        @memset(cells, .{});
        return .{ .cells = cells, .gpa = gpa, .results = try gpa.alloc(memory.Arena, 0), .budget = budget };
    }

    pub fn deinit(self: *Matrix) void {
        for (self.results) |*arena| arena.deinit();
        self.gpa.free(self.results);
        self.gpa.free(self.cells);
        self.gpa.destroy(self.budget);
        self.* = undefined;
    }
};

/// Fill the matrix with memory from `gpa`, which all threads use. Together
/// they take at most what `most` allows.
pub fn fill(gpa: std.mem.Allocator, most: memory.ArenaOptions, view: *const View, kernel: anytype, query: Query, control: core.Control) !Matrix {
    if (query.apart) |apart| if (apart.len != query.sources.len * query.targets.len) return error.InvalidLocations;
    if (query.sources.len == 0 or query.targets.len == 0 or query.sources.len != query.from.len or query.targets.len != query.to.len)
        return error.InvalidLocations;
    const count = try std.math.mul(usize, query.sources.len, query.targets.len);
    const budget = try gpa.create(memory.Budget);
    errdefer gpa.destroy(budget);
    budget.* = .{ .limit = most.cap_bytes };
    if (!budget.take(try std.math.mul(usize, count, @sizeOf(Cell)))) return error.OutOfMemory;
    var limits = most;
    limits.budget = budget;
    const cells = try gpa.alloc(Cell, count);
    errdefer gpa.free(cells);
    @memset(cells, .{});
    var swept = memory.Arena.init(gpa, limits);
    defer swept.deinit();
    const known = if (query.prices) |prices| try sweepAll(gpa, &swept, limits, view, kernel, query, prices, cells, control) else null;
    var job: Job(@TypeOf(kernel)) = .{
        .gpa = gpa,
        .limits = limits,
        .view = view,
        .kernel = kernel,
        .query = query,
        .cells = cells,
        .known = known,
        .deadline = control.deadline,
        .outer = control.cancel,
        .client = control.client,
    };
    const left = if (known) |done| std.mem.indexOfScalar(bool, done, false) != null else true;
    const workers = if (left) std.math.clamp(query.share.most, 1, job.goals()) else 1;
    const results = try gpa.alloc(memory.Arena, workers);
    for (results) |*arena| arena.* = memory.Arena.init(gpa, limits);
    var matrix: Matrix = .{ .cells = cells, .gpa = gpa, .results = results, .budget = budget };
    errdefer {
        for (results) |*arena| arena.deinit();
        gpa.free(results);
    }
    {
        const threads = try gpa.alloc(std.Thread, workers - 1);
        defer gpa.free(threads);
        var started: usize = 0;
        defer for (threads[0..started]) |thread| thread.join();
        const helpers = query.share.borrow(threads.len);
        for (threads[0..helpers], results[1..][0..helpers]) |*thread, *arena| {
            // With fewer threads the others take more of the work.
            thread.* = std.Thread.spawn(.{}, Job(@TypeOf(kernel)).help, .{ &job, arena }) catch break;
            started += 1;
        }
        for (started..helpers) |_| query.share.done();
        if (left) _ = job.work(&results[0], false);
    }
    if (job.failure) |err| return err;
    try control.check();
    _ = &matrix;
    return matrix;
}

/// Fill the cells from the tables, and tell which ones are done. The others
/// need a search of their own.
fn sweepAll(gpa: std.mem.Allocator, arena: *memory.Arena, limits: memory.ArenaOptions, view: *const View, kernel: anytype, query: Query, prices: sweep.Prices, cells: []Cell, control: core.Control) !?[]const bool {
    const settings = &query.settings;
    if (!fitsTables(kernel, settings, query.shapes)) return null;
    const a = arena.allocator();
    const from = try a.alloc(endpoints.Ranked, query.from.len);
    for (query.from, from) |place, *ranked| ranked.* = try endpoints.rank(a, place, settings.search.costing, control);
    const to = try a.alloc(endpoints.Ranked, query.to.len);
    for (query.to, to) |place, *ranked| ranked.* = try endpoints.rank(a, place, settings.search.costing, control);
    const answers = try a.alloc(sweep.Answer, cells.len);
    try sweep.fill(gpa, limits, view, kernel, prices, from, to, query.apart, answers, query.share, control);
    const known = try a.alloc(bool, cells.len);
    // The tables keep a large vehicle off some streets that a search lets it
    // use at the end of a trip, or if there is no other way.
    const beyond = try a.alloc(bool, to.len);
    for (to, beyond) |ranked, *own| own.* = for (ranked.all) |candidate| {
        if (try core.exceedsAtEnd(view, kernel, candidate.edge, control)) break true;
    } else false;
    const lenient = @hasDecl(@TypeOf(kernel), "restrictionDimensions");
    for (answers, cells, known, 0..) |answer, *cell, *done, i| {
        done.* = answer.state != .unsure and !beyond[i % to.len] and !(lenient and answer.state != .found);
        if (!done.*) continue;
        if (answer.state != .found) continue;
        cell.* = .{ .found = true, .cost = answer.cost, .secs = answer.secs, .metres = @intFromFloat(@round(answer.metres)), .begin = answer.begin, .end = answer.end };
    }
    return known;
}

fn Job(comptime K: type) type {
    return struct {
        const Self = @This();
        const Aimed = guide.Guide(K).Aimed;

        /// Gives every search towards one place the same potential.
        const Shared = struct {
            aimed: Aimed,

            pub fn aim(self: Shared, _: core.Direction, _: []const endpoints.Candidate, _: core.Control) !Aimed {
                return self.aimed;
            }
        };

        gpa: std.mem.Allocator,
        limits: memory.ArenaOptions,
        view: *const View,
        kernel: K,
        query: Query,
        cells: []Cell,
        /// Pairs whose cells are filled in already.
        known: ?[]const bool,
        deadline: @FieldType(core.Control, "deadline"),
        outer: ?*const std.atomic.Value(bool),
        client: @FieldType(core.Control, "client"),
        next: std.atomic.Value(usize) = .init(0),
        stopped: std.atomic.Value(bool) = .init(false),
        /// Written by the thread that sets `stopped` first.
        failure: ?anyerror = null,

        /// Searches run backwards from the targets when those have the time.
        fn reverse(self: *const Self) bool {
            return self.query.settings.date_time_type == .arrive_by;
        }

        /// The places that searches end at, which share a potential each.
        fn goals(self: *const Self) usize {
            return if (self.reverse()) self.query.sources.len else self.query.targets.len;
        }

        fn help(self: *Self, results: *memory.Arena) void {
            if (!self.work(results, true)) self.query.share.done();
        }

        /// True if a helper had to leave early.
        fn work(self: *Self, results: *memory.Arena, helper: bool) bool {
            return self.run(results, helper) catch |err| {
                if (!self.stopped.swap(true, .acq_rel)) self.failure = err;
                return false;
            };
        }

        fn run(self: *Self, results: *memory.Arena, helper: bool) !bool {
            const query = &self.query;
            const control: core.Control = .{ .deadline = self.deadline, .cancel = &self.stopped, .client = self.client };
            var arena = memory.Arena.init(self.gpa, self.limits);
            defer arena.deinit();
            var scratch = memory.Arena.init(self.gpa, self.limits);
            defer scratch.deinit();
            var kernel = self.kernel;
            if (@hasField(K, "arena")) kernel.arena = arena.allocator();
            if (@hasField(K, "control")) kernel.control = control;
            var engine = try core.Search(K, queue.Heap).init(scratch.allocator(), self.view);
            defer engine.deinit();
            if (query.recorder) |recorder| engine.watch = .{ .recording = recorder };
            var aim: guide.Guide(K) = .init(&scratch, query.metric, .{ .view = self.view, .kernel = kernel, .settings = query.guidance });
            const backwards = self.reverse();
            const starts = if (backwards) query.targets.len else query.sources.len;
            while (true) {
                if (helper and query.share.left()) return true;
                const goal = self.next.fetchAdd(1, .monotonic);
                if (goal >= self.goals()) return false;
                arena.reset();
                const place = if (backwards) query.from[goal] else query.to[goal];
                const ranked = try endpoints.rank(arena.allocator(), place, query.settings.search.costing, control);
                const shared: Shared = .{ .aimed = try aim.aim(if (backwards) .reverse else .forward, ranked.all, control) };
                for (0..starts) |start| {
                    if (self.outer) |flag| if (flag.load(.monotonic)) return error.Cancelled;
                    arena.reset();
                    const source = if (backwards) goal else start;
                    const target = if (backwards) start else goal;
                    if (self.known) |known| if (known[source * query.targets.len + target]) continue;
                    if (query.recorder) |recorder| recorder.tree = @intCast(start);
                    self.cells[source * query.targets.len + target] = try self.cell(&engine, &arena, results, kernel, source, target, shared, control);
                }
            }
        }

        fn cell(self: *Self, engine: anytype, arena: *memory.Arena, results: *memory.Arena, kernel: K, source: usize, target: usize, shared: Shared, control: core.Control) !Cell {
            const query = &self.query;
            if (query.apart) |apart| if (apart[source * query.targets.len + target]) return .{};
            const a = arena.allocator();
            var locations = [_]api.Location{ query.sources[source], query.targets[target] };
            for (&locations) |*location| location.type = .@"break";
            const correlations = [_]snap.PathLocation{ query.from[source], query.to[target] };
            const route = multi.guidedRoute(engine, arena, kernel, &locations, &correlations, query.settings, shared, control) catch |err| switch (err) {
                error.NoPath => return .{},
                else => return err,
            };
            // The same prices as in the answer to /route.
            const priced = try alternates.price(a, self.view, kernel, route, .{ .start = route.waypoints[0].clock, .invariant = route.invariant_time }, control);
            var metres: f64 = 0;
            for (priced.steps) |step| metres += step.length_m;
            const elapsed = priced.steps[priced.steps.len - 1].elapsed;
            var out: Cell = .{
                .found = true,
                .cost = elapsed.cost,
                .secs = elapsed.secs,
                .metres = @intFromFloat(@round(metres)),
                .begin = priced.segments[0].edge,
                .end = priced.segments[priced.segments.len - 1].edge,
            };
            const keep = results.allocator();
            if (query.settings.date_time_type != .no_time) {
                const arrival = route.waypoints[1];
                if (arrival.date_time) |text| out.date_time = try keep.dupe(u8, text);
                if (arrival.time_zone_offset.len != 0) out.time_zone_offset = try keep.dupe(u8, arrival.time_zone_offset);
                if (arrival.time_zone_name.len != 0) out.time_zone_name = try keep.dupe(u8, arrival.time_zone_name);
            }
            if (query.shapes) {
                const trip = try legs.build(a, self.view, kernel, route, &correlations, control);
                out.shape = try keep.dupe(u8, trip.legs[0].encoded_shape);
            }
            return out;
        }
    };
}
