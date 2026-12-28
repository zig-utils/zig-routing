//! Time, distance and cost from every source to every target.
//!
//! Every pair is an ordinary exact route. First one search from each source
//! collects all targets that are not too far apart from each other. A search
//! for the pair alone finds each cell that is still open, where all sources
//! share the potential of a target. Threads take the searches one by one.
//! With fewer sources than targets the other way round is quicker, so then
//! searches run backwards. This replaces src/thor/costmatrix.cc and src/thor/timedistancematrix.cc of
//! Valhalla 3.9.3, whose cells can differ from the route between the pair.

const std = @import("std");
const api = @import("../api/request.zig");
const graph = @import("../graph/root.zig");
const guide = @import("../accel/guide.zig");
const memory = @import("../infra/arena.zig");
const snap = @import("../snap/search.zig");
const core = @import("search.zig");
const endpoints = @import("endpoints.zig");
const queue = @import("queue.zig");
const multi = @import("multi.zig");
const legs = @import("legs.zig");
const alternates = @import("alternates.zig");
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
    threads: usize = 1,
    shapes: bool = false,
    /// How many labels a search for several places may settle for each of
    /// them, and for each one that it reached. The second is about what a
    /// search for one pair in a city costs. So the search goes on for as long
    /// as it is worth it, and little is lost where places are far apart.
    labels_per_place: usize = 512,
    labels_per_arrival: usize = 2048,
};

/// Cells by source, then by target.
pub const Matrix = struct {
    cells: []Cell,
    gpa: std.mem.Allocator,
    /// Holds the shapes and times that one thread found.
    results: []memory.Arena,

    pub fn deinit(self: *Matrix) void {
        for (self.results) |*arena| arena.deinit();
        self.gpa.free(self.results);
        self.gpa.free(self.cells);
        self.* = undefined;
    }
};

/// Fill the matrix with memory from `gpa`, which all threads use. Each
/// thread takes at most `limits` for its searches.
pub fn fill(gpa: std.mem.Allocator, limits: memory.ArenaOptions, view: *const View, kernel: anytype, query: Query, control: core.Control) !Matrix {
    if (query.apart) |apart| if (apart.len != query.sources.len * query.targets.len) return error.InvalidLocations;
    if (query.sources.len == 0 or query.targets.len == 0 or query.sources.len != query.from.len or query.targets.len != query.to.len)
        return error.InvalidLocations;
    const cells = try gpa.alloc(Cell, try std.math.mul(usize, query.sources.len, query.targets.len));
    errdefer gpa.free(cells);
    @memset(cells, .{});
    var places = memory.Arena.init(gpa, limits);
    defer places.deinit();
    const a = places.allocator();
    const states = try a.alloc(State, cells.len);
    for (states, 0..) |*state, i| state.* = if (query.apart != null and query.apart.?[i]) .done else .open;
    const from = try a.alloc(endpoints.Ranked, query.from.len);
    const to = try a.alloc(endpoints.Ranked, query.to.len);
    for (query.from, from) |place, *out| out.* = try endpoints.rank(a, place, query.settings.search.costing, control);
    for (query.to, to) |place, *out| out.* = try endpoints.rank(a, place, query.settings.search.costing, control);
    var job: Job(@TypeOf(kernel)) = .{
        .gpa = gpa,
        .limits = limits,
        .view = view,
        .kernel = kernel,
        .query = query,
        .cells = cells,
        .states = states,
        .from = from,
        .to = to,
        .deadline = control.deadline,
        .outer = control.cancel,
    };
    job.query.settings = multi.settled(query.settings);
    // Without times a pair costs the same from either end.
    job.backwards = if (query.settings.date_time_type == .no_time) from.len > to.len else job.reverse();
    if (std.c.getenv("ZR_LABELS")) |text| {
        var parts = std.mem.splitScalar(u8, std.mem.span(text), ',');
        job.query.labels_per_place = try std.fmt.parseUnsigned(usize, parts.next().?, 10);
        job.query.labels_per_arrival = try std.fmt.parseUnsigned(usize, parts.next().?, 10);
    }
    const ends = if (job.backwards) from else to;
    const collects = ends.len > 1 and job.query.labels_per_place != 0;
    if (collects) {
        const candidates = try a.alloc([]const endpoints.Candidate, ends.len);
        for (ends, candidates) |place, *out| out.* = place.candidates(false);
        job.targets = try .initAll(a, candidates, if (job.backwards) .reverse else .forward, control);
        job.candidates = try std.mem.concat(a, endpoints.Candidate, candidates);
    }
    const workers = std.math.clamp(query.threads, 1, @max(from.len, to.len));
    const results = try gpa.alloc(memory.Arena, workers);
    for (results) |*arena| arena.* = memory.Arena.init(gpa, limits);
    var matrix: Matrix = .{ .cells = cells, .gpa = gpa, .results = results };
    errdefer {
        for (results) |*arena| arena.deinit();
        gpa.free(results);
    }
    if (collects) try job.work(.together, results);
    if (std.mem.indexOfScalar(State, states, .open) != null) try job.work(.alone, results);
    try control.check();
    _ = &matrix;
    return matrix;
}

const State = enum(u8) { open, done };

const Phase = enum {
    /// One search from each start to all places at the other side.
    together,
    /// A search for each pair that is still open.
    alone,
};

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
        states: []State,
        from: []const endpoints.Ranked,
        to: []const endpoints.Ranked,
        /// The first phase searches from the targets.
        backwards: bool = false,
        targets: endpoints.Targets = .{},
        candidates: []const endpoints.Candidate = &.{},
        deadline: @FieldType(core.Control, "deadline"),
        outer: ?*const std.atomic.Value(bool),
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

        /// Run a phase with a thread for each arena.
        fn work(self: *Self, comptime phase: Phase, results: []memory.Arena) !void {
            self.next.store(0, .monotonic);
            const threads = try self.gpa.alloc(std.Thread, results.len - 1);
            defer self.gpa.free(threads);
            {
                var started: usize = 0;
                defer for (threads[0..started]) |thread| thread.join();
                for (threads, results[1..]) |*thread, *arena| {
                    // With fewer threads the others take more of the work.
                    thread.* = std.Thread.spawn(.{}, attempt, .{ self, phase, arena }) catch break;
                    started += 1;
                }
                self.attempt(phase, &results[0]);
            }
            if (self.failure) |err| return err;
        }

        fn attempt(self: *Self, comptime phase: Phase, results: *memory.Arena) void {
            self.run(phase, results) catch |err| {
                if (self.stopped.swap(true, .acq_rel)) return;
                self.failure = err;
            };
        }

        fn run(self: *Self, comptime phase: Phase, results: *memory.Arena) !void {
            const query = &self.query;
            const control: core.Control = .{ .deadline = self.deadline, .cancel = &self.stopped };
            var arena = memory.Arena.init(self.gpa, self.limits);
            defer arena.deinit();
            var scratch = memory.Arena.init(self.gpa, self.limits);
            defer scratch.deinit();
            var kernel = self.kernel;
            if (@hasField(K, "arena")) kernel.arena = arena.allocator();
            if (@hasField(K, "control")) kernel.control = control;
            var engine = try core.Search(K, queue.Heap).init(scratch.allocator(), self.view);
            defer engine.deinit();
            var aim: guide.Guide(K) = .init(&scratch, query.metric, .{ .view = self.view, .kernel = kernel, .settings = query.guidance });
            if (phase == .together) return self.collectAll(&engine, &arena, results, kernel, &aim, control);
            const backwards = self.reverse();
            const starts = if (backwards) query.targets.len else query.sources.len;
            while (true) {
                const goal = self.next.fetchAdd(1, .monotonic);
                if (goal >= self.goals()) return;
                const open = for (0..starts) |start| {
                    if (self.states[self.at(backwards, start, goal)] == .open) break true;
                } else false;
                if (!open) continue;
                arena.reset();
                const ranked = if (backwards) self.from[goal] else self.to[goal];
                const shared: Shared = .{ .aimed = try aim.aim(if (backwards) .reverse else .forward, ranked.all, control) };
                for (0..starts) |start| {
                    const index = self.at(backwards, start, goal);
                    if (self.states[index] != .open) continue;
                    if (self.outer) |flag| if (flag.load(.monotonic)) return error.Cancelled;
                    arena.reset();
                    self.cells[index] = try self.cell(&engine, &arena, results, kernel, index, shared, control);
                    self.states[index] = .done;
                }
            }
        }

        fn at(self: *const Self, backwards: bool, start: usize, goal: usize) usize {
            const columns = self.query.targets.len;
            return if (backwards) goal * columns + start else start * columns + goal;
        }

        fn collectAll(self: *Self, engine: anytype, arena: *memory.Arena, results: *memory.Arena, kernel: K, aim: *guide.Guide(K), control: core.Control) !void {
            const query = &self.query;
            const a = arena.allocator();
            const direction: core.Direction = if (self.backwards) .reverse else .forward;
            const starts, const ends = if (self.backwards) .{ self.to, self.from } else .{ self.from, self.to };
            const places = if (self.backwards) query.targets else query.sources;
            var options = query.settings.search;
            options.direction = direction;
            // Every start uses it, so knowing more about the ends pays off.
            aim.reach = @as(usize, guide.default_reach) * @min(ends.len, 64);
            const potential = try aim.aim(direction, self.candidates, control);
            while (true) {
                const start = self.next.fetchAdd(1, .monotonic);
                if (start >= starts.len) return;
                if (self.outer) |flag| if (flag.load(.monotonic)) return error.Cancelled;
                arena.reset();
                var wanted: core.Goals = try .init(a, ends.len);
                for (0..ends.len) |goal| if (self.states[self.at(self.backwards, start, goal)] != .open) wanted.skip(goal);
                if (wanted.open < 2) continue;
                wanted.limit = std.math.mul(usize, query.labels_per_place, wanted.open) catch std.math.maxInt(usize);
                wanted.earned = query.labels_per_arrival;
                options.timing = try multi.clockAt(self.view, starts[start], places[start].date_time, query.settings, control);
                const found = endpoints.collect(engine, arena, kernel, starts[start], &self.targets, &wanted, options, potential, control) catch |err| {
                    // Costings without closures never give this error.
                    if (@as(anyerror, err) == error.SeparateGoals) return;
                    return err;
                };
                {
                    var arrived: usize = 0;
                    for (0..ends.len) |goal| arrived += @intFromBool(wanted.arrival(goal) != null);
                    std.debug.print("GAP collect labels {d} found {d} of {d}\n", .{ found.settled, arrived, ends.len });
                }
                const point = arena.mark();
                for (0..ends.len) |goal| {
                    const index = self.at(self.backwards, start, goal);
                    if (wanted.arrival(goal)) |label| {
                        try control.check();
                        arena.rewind(point);
                        const locations = self.pair(index);
                        const ranked = [_]endpoints.Ranked{ self.from[index / query.targets.len], self.to[index % query.targets.len] };
                        const path = try endpoints.pathTo(a, found, label, ranked[0], ranked[1], direction, control);
                        const route = try multi.alongPath(a, self.view, &locations, &ranked, path, options.timing, direction, control);
                        self.cells[index] = try self.price(arena, results, kernel, index, route, control);
                    } else if (!wanted.exhausted or wanted.isSkipped(goal) or endpoints.retries(options, starts[start], ends[goal])) continue;
                    self.states[index] = .done;
                }
            }
        }

        fn pair(self: *const Self, index: usize) [2]api.Location {
            const columns = self.query.targets.len;
            var locations = [_]api.Location{ self.query.sources[index / columns], self.query.targets[index % columns] };
            for (&locations) |*location| location.type = .@"break";
            return locations;
        }

        fn cell(self: *Self, engine: anytype, arena: *memory.Arena, results: *memory.Arena, kernel: K, index: usize, shared: Shared, control: core.Control) !Cell {
            const query = &self.query;
            const locations = self.pair(index);
            const correlations = self.correlated(index);
            const route = multi.guidedRoute(engine, arena, kernel, &locations, &correlations, query.settings, shared, control) catch |err| switch (err) {
                error.NoPath => return .{},
                else => return err,
            };
            return self.price(arena, results, kernel, index, route, control);
        }

        fn correlated(self: *const Self, index: usize) [2]snap.PathLocation {
            const columns = self.query.targets.len;
            return .{ self.query.from[index / columns], self.query.to[index % columns] };
        }

        fn price(self: *const Self, arena: *memory.Arena, results: *memory.Arena, kernel: K, index: usize, route: multi.Route, control: core.Control) !Cell {
            const query = &self.query;
            const a = arena.allocator();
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
                const trip = try legs.build(a, self.view, kernel, route, &self.correlated(index), control);
                out.shape = try keep.dupe(u8, trip.legs[0].encoded_shape);
            }
            return out;
        }
    };
}
