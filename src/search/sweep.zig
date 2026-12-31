//! A matrix from tables between cell borders.
//!
//! Prices climb the levels of cells from both sides. For a source they lead
//! to the ports out of the cell around it, for a target they come from the
//! ports into the cell around that. Where the two are in different cells of
//! a level, a small search over the tables of the cells between them joins
//! both. Each level so costs a search or two per place, however many places
//! there are on the other side.
const std = @import("std");
const io = @import("../infra/io.zig");
const graph = @import("../graph/root.zig");
const memory = @import("../infra/arena.zig");
const overlay = @import("../accel/overlay.zig");
const cells = @import("../accel/cells.zig");
const core = @import("search.zig");
const endpoints = @import("endpoints.zig");
const paged = @import("paged.zig");
const Share = @import("../infra/crew.zig").Share;
const steps = @import("steps.zig");
const EdgeId = graph.format.EdgeId;
const View = graph.reader.View;
const Way = overlay.Way;
const Cost = @import("../costing/compiled.zig").Cost;
const Pending = overlay.Pending;

pub const Prices = struct {
    topology: *const overlay.Topology,
    tables: *const overlay.Tables,
};

pub const Answer = struct {
    pub const State = enum { found, none, unsure };
    /// An unsure pair needs the rules of a search of its own.
    state: State = .none,
    cost: f32 = 0,
    secs: f32 = 0,
    metres: f32 = 0,
    begin: EdgeId = @fromBackingInt(@as(u32, 0)),
    end: EdgeId = @fromBackingInt(@as(u32, 0)),
};

const no_tag = std.math.maxInt(u32);

/// A way and the candidate that it began or ended with.
pub const Tagged = struct { way: Way = .{}, tag: u32 = no_tag };

/// Fill `answers` by source, then by target. The candidates are ranked.
pub fn fill(gpa: std.mem.Allocator, limits: memory.ArenaOptions, view: *const View, kernel: anytype, prices: Prices, from: []const endpoints.Ranked, to: []const endpoints.Ranked, apart: ?[]const bool, answers: []Answer, share: Share, control: core.Control) !void {
    const K = @TypeOf(kernel);
    std.debug.assert(answers.len == from.len * to.len);
    @memset(answers, .{});
    var shared = memory.Arena.init(gpa, limits);
    defer shared.deinit();
    const a = shared.allocator();

    var job: Job = .{
        .gpa = gpa,
        .limits = limits,
        .view = view,
        .explorer = .init(view, &prices.topology.partition, &kernel),
        .certain = if (@hasDecl(K, "certainCost")) kernel.certainCost() else std.math.inf(f32),
        .prices = prices,
        .from = from,
        .to = to,
        .apart = apart,
        .answers = answers,
        .share = share,
        .deadline = control.deadline,
        .outer = control.cancel,
        .client = control.client,
    };
    const stepper: steps.Stepper(K) = try .init(view, kernel, control);
    var groups: Groups = .{};
    const starts = try a.alloc([]const Start, from.len);
    for (from, starts) |ranked, *out| {
        try control.check();
        out.* = try startsOf(a, &stepper, prices.topology.partition.of_node, ranked, &groups, control);
    }
    for (to, 0..) |ranked, target| {
        try control.check();
        try job.endsOf(a, ranked, @intCast(target), &groups);
    }
    job.starts = starts;
    job.groups = groups.list.items;
    const pairs = try std.math.mul(usize, from.len, to.len);
    job.best = try a.alloc(Best, pairs);
    @memset(job.best, .{});
    job.fronts = try a.alloc([]const Front, from.len);
    @memset(job.fronts, &.{});
    job.worst = try a.alloc(f32, from.len);
    @memset(job.worst, std.math.inf(f32));
    job.live = try a.alloc(bool, from.len);
    @memset(job.live, true);
    job.opened = try a.alloc(usize, to.len);
    @memset(job.opened, 0);
    job.a = a;

    // Memory of the prices that one round finds for the next ones.
    const helpers = share.borrow(Job.most - 1);
    var kept: [Job.most]memory.Arena = undefined;
    for (kept[0 .. helpers + 1]) |*arena| arena.* = memory.Arena.init(gpa, limits);
    defer for (kept[0 .. helpers + 1]) |*arena| arena.deinit();
    var spawned: [Job.most - 1]std.Thread = undefined;
    var started: usize = 0;
    {
        defer for (spawned[0..started]) |thread| thread.join();
        while (started < helpers) : (started += 1) {
            // With fewer threads the others take more of the work.
            spawned[started] = std.Thread.spawn(.{}, Job.help, .{ &job, &kept[started + 1] }) catch break;
        }
        for (started..helpers) |_| share.done();
        job.admit(started + 1);
        _ = job.work(&kept[0], false);
    }
    if (job.failure) |err| return err;
    try control.check();
}

/// A way to begin: a place on an edge, driven to the edge's end.
pub const Start = struct {
    candidate: u32,
    state: steps.State,
    /// The price of the whole edge.
    full: Cost,
    way: Way,
    /// Its group and its place among that group's starts.
    group: u32,
    root: u32,
};

/// A way to end: a place on an edge that begins in a cell.
const End = struct { target: u32, candidate: u32, edge: u32, fraction: f32, score: f32 };

/// Everything that begins or ends in one of the lowest cells.
pub const Group = struct {
    cell: u32,
    roots: std.ArrayList(steps.State) = .empty,
    /// By target.
    ends: std.ArrayList(End) = .empty,
    /// The ways to each target, from every port in and then every start.
    goals: Goals = .{},
    /// The way from each start to every port out.
    outward: []const Way = &.{},
};

/// The ways to the targets in a cell, by port in and then by target.
const Goals = struct {
    targets: []const u32 = &.{},
    ways: []Tagged = &.{},

    fn row(self: *const Goals, index: usize) []const Tagged {
        return self.ways[index * self.targets.len ..][0..self.targets.len];
    }
};

/// The ways of a source to the ports out of a cell around it.
const Front = struct { cell: u32, ways: []const Tagged };

/// A target whose prices climb into `cell`, and the smaller cells that have
/// some of them.
const Climb = struct {
    const Part = struct { cell: u32, goals: *const Goals, column: u32 };

    cell: u32,
    goals: *Goals,
    column: u32,
    parts: []const Part,
};

const Best = struct {
    cost: f32 = std.math.inf(f32),
    secs: f32 = 0,
    metres: f32 = 0,
    begin: u32 = no_tag,
    end: u32 = no_tag,
    skip: bool = false,
    /// Nothing further on can improve it.
    closed: bool = false,
    unsure: bool = false,

    inline fn offer(self: *Best, way: Way, begin: u32, rest: Tagged) void {
        const cost = way.cost + rest.way.cost;
        if (cost >= self.cost) return;
        self.cost = cost;
        self.secs = way.secs + rest.way.secs;
        self.metres = way.metres + rest.way.metres;
        self.begin = begin;
        self.end = rest.tag;
    }
};

/// The ways to begin at a place, each to the end of its edge.
pub fn startsOf(a: std.mem.Allocator, stepper: anytype, of_node: []const u32, ranked: endpoints.Ranked, groups: *Groups, control: core.Control) ![]const Start {
    const candidates = ranked.candidates(false);
    const departs = for (candidates) |candidate| {
        if (!candidate.end_node) break true;
    } else false;
    var list: std.ArrayList(Start) = .empty;
    for (candidates, 0..) |candidate, i| {
        if (!candidate.valid()) return error.InvalidCandidate;
        if (departs and candidate.end_node) continue;
        const edge = try stepper.view.edge(candidate.edge);
        const full = (try core.priceEdge(stepper.view, stepper.kernel, candidate.edge, edge, .forward, .{}, true)).cost;
        if (full.cost == std.math.inf(f32)) continue;
        const portion = 1 - candidate.fraction;
        const part = try core.priceCut(full, null, .{ .begin = candidate.fraction }, @max(portion, std.math.floatEps(f32)), false, control);
        const state = try stepper.start(candidate.edge);
        const group = try groups.of(a, of_node[edge.head]);
        const home = &groups.list.items[group];
        try list.append(a, .{
            .candidate = @intCast(i),
            .state = state,
            .full = full,
            .way = .{ .cost = part.cost + candidate.score, .secs = part.secs, .metres = @as(f32, @floatFromInt(edge.geom.len_m)) * portion },
            .group = group,
            .root = @intCast(home.roots.items.len),
        });
        try home.roots.append(a, state);
    }
    return list.items;
}

/// The labels of one search, by port.
pub const Ports = struct {
    reached: paged.Array(Tagged, .{}) = .{},
    touched: std.ArrayList(u32) = .empty,
    queue: Pending.Queue = .initContext({}),

    pub fn clear(self: *Ports, a: std.mem.Allocator) void {
        for (self.touched.items) |port| (self.reached.at(a, port) catch unreachable).* = .{};
        self.touched.clearRetainingCapacity();
        self.queue.items.len = 0;
    }

    pub inline fn offer(self: *Ports, a: std.mem.Allocator, port: u32, way: Tagged) !void {
        const slot = try self.reached.at(a, port);
        if (way.way.cost >= slot.way.cost) return;
        if (!slot.way.found()) try self.touched.append(a, port);
        slot.* = way;
        try self.queue.push(a, .{ .cost = way.way.cost, .at = port });
    }
};

pub const Groups = struct {
    list: std.ArrayList(Group) = .empty,
    at: std.AutoHashMapUnmanaged(u32, u32) = .empty,

    pub fn of(self: *Groups, a: std.mem.Allocator, cell: u32) !u32 {
        const slot = try self.at.getOrPut(a, cell);
        if (!slot.found_existing) {
            slot.value_ptr.* = @intCast(self.list.items.len);
            try self.list.append(a, .{ .cell = cell });
        }
        return slot.value_ptr.*;
    }
};

const Job = struct {
    const most = 64;
    /// The lowest cells first. Then sources and targets take turns, a
    /// level higher each time.
    const Round = enum { cells, sources, targets, done };

    gpa: std.mem.Allocator,
    limits: memory.ArenaOptions,
    view: *const View,
    explorer: overlay.Explorer,
    /// Up to this cost the prices are sure to be those of a search.
    certain: f32,
    prices: Prices,
    from: []const endpoints.Ranked,
    to: []const endpoints.Ranked,
    apart: ?[]const bool,
    answers: []Answer,
    starts: []const []const Start = &.{},
    groups: []Group = &.{},
    /// By source, then by target.
    best: []Best = &.{},
    /// By source: its ways out of the cells below the level at hand, the
    /// price past which none of them matters, and whether one is left.
    fronts: [][]const Front = &.{},
    worst: []f32 = &.{},
    live: []bool = &.{},
    /// By target: the last level at which a way leads into the cell around
    /// it. Past that only sources in the cell reach it, and theirs are known.
    opened: []usize = &.{},
    /// Written between rounds only: the level that prices climb to, the
    /// targets in the cells below it, and the work of targets.
    a: std.mem.Allocator = undefined,
    round: Round = .cells,
    level: usize = 0,
    goals: std.AutoHashMapUnmanaged(u32, *Goals) = .empty,
    climbs: []const Climb = &.{},
    climbed: std.AutoHashMapUnmanaged(u32, *Goals) = .empty,
    /// No source looks further than this.
    limit: f32 = std.math.inf(f32),
    deadline: @FieldType(core.Control, "deadline"),
    outer: ?*const std.atomic.Value(bool),
    client: @FieldType(core.Control, "client"),
    share: Share,
    next: std.atomic.Value(usize) = .init(0),
    stopped: std.atomic.Value(bool) = .init(false),
    /// Written by the thread that sets `stopped` first.
    failure: ?anyerror = null,

    mutex: io.Mutex = .{},
    changed: io.Condition = .{},
    // Guarded by the mutex. Nobody is the last one before `admit`.
    workers: usize = std.math.maxInt(usize),
    arrived: usize = 0,
    turns: usize = 0,

    fn endsOf(self: *const Job, a: std.mem.Allocator, ranked: endpoints.Ranked, target: u32, groups: *Groups) !void {
        const candidates = ranked.candidates(false);
        for (candidates, 0..) |candidate, i| {
            if (!candidate.valid()) return error.InvalidCandidate;
            if (!usable(candidates, candidate)) continue;
            const tail = (try self.view.edge(try self.view.oppEdge(candidate.edge))).head;
            const group = try groups.of(a, self.prices.topology.partition.of_node[tail]);
            try groups.list.items[group].ends.append(a, .{ .target = target, .candidate = @intCast(i), .edge = @backingInt(candidate.edge), .fraction = candidate.fraction, .score = candidate.score });
        }
    }

    /// A path does not end by leaving a node if it can end by arriving.
    fn usable(candidates: []const endpoints.Candidate, candidate: endpoints.Candidate) bool {
        if (!candidate.begin_node) return true;
        for (candidates) |other| if (!other.begin_node) return false;
        return true;
    }

    /// Say how many threads there are, before the last of them works.
    fn admit(self: *Job, workers: usize) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        // Some may have left already.
        self.workers -= std.math.maxInt(usize) - workers;
    }

    fn help(self: *Job, kept: *memory.Arena) void {
        if (!self.work(kept, true)) self.share.done();
    }

    /// True if a helper had to leave early.
    fn work(self: *Job, kept: *memory.Arena, helper: bool) bool {
        var arena = memory.Arena.init(self.gpa, self.limits);
        defer arena.deinit();
        var ports: Ports = .{};
        while (self.round != .done) {
            const left = self.run(&arena, kept, &ports, helper) catch |err| left: {
                self.fail(err);
                break :left false;
            };
            self.meet(left);
            if (left) return true;
        }
        return false;
    }

    fn fail(self: *Job, err: anyerror) void {
        if (self.stopped.swap(true, .acq_rel)) return;
        self.failure = err;
    }

    /// Wait for the other threads. The last one prepares the next round.
    /// One that leaves does not wait, and is not waited for again.
    fn meet(self: *Job, left: bool) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (left) self.workers -= 1 else self.arrived += 1;
        if (self.arrived == self.workers) {
            // A round that was stopped leaves its work half done, and there may
            // be no level above it.
            if (!self.stopped.load(.acquire)) self.turn() catch |err| self.fail(err);
            if (self.stopped.load(.acquire)) self.round = .done;
            self.next.store(0, .monotonic);
            self.arrived = 0;
            self.turns += 1;
            return self.changed.broadcast();
        }
        if (left) return;
        const seen = self.turns;
        while (self.turns == seen) self.changed.wait(&self.mutex);
    }

    fn turn(self: *Job) !void {
        switch (self.round) {
            .cells => {
                for (self.groups) |*group| if (group.goals.targets.len != 0) try self.goals.put(self.a, group.cell, &group.goals);
                self.level = 1;
                self.round = .sources;
            },
            .sources => {
                self.limit = 0;
                var left = false;
                for (self.live, self.worst) |live, worst| if (live) {
                    left = true;
                    self.limit = @max(self.limit, worst);
                };
                if (!left) {
                    self.round = .done;
                    return;
                }
                try self.raise();
                self.round = .targets;
            },
            .targets => {
                self.goals = self.climbed;
                self.climbed = .empty;
                self.level += 1;
                self.round = .sources;
            },
            .done => {},
        }
    }

    /// List the targets of every cell of the level, with the cells below
    /// that have prices for them.
    fn raise(self: *Job) !void {
        const a = self.a;
        const parent = self.prices.topology.partition.above[self.level - 1].parent;
        const Item = struct {
            cell: u32,
            target: u32,
            part: Climb.Part,

            fn lessThan(_: void, left: @This(), right: @This()) bool {
                if (left.cell != right.cell) return left.cell < right.cell;
                if (left.target != right.target) return left.target < right.target;
                return left.part.cell < right.part.cell;
            }
        };
        var items: std.ArrayList(Item) = .empty;
        var known = self.goals.iterator();
        while (known.next()) |entry| {
            const child = entry.key_ptr.*;
            for (entry.value_ptr.*.targets, 0..) |target, column| if (self.opened[target] >= self.level)
                try items.append(a, .{ .cell = parent[child], .target = target, .part = .{ .cell = child, .goals = entry.value_ptr.*, .column = @intCast(column) } });
        }
        std.mem.sortUnstable(Item, items.items, {}, Item.lessThan);
        const parts = try a.alloc(Climb.Part, items.items.len);
        for (items.items, parts) |item, *part| part.* = item.part;
        var climbs: std.ArrayList(Climb) = .empty;
        var begin: usize = 0;
        while (begin < parts.len) {
            const cell = items.items[begin].cell;
            const goals = try a.create(Goals);
            var targets: std.ArrayList(u32) = .empty;
            while (begin < parts.len and items.items[begin].cell == cell) {
                const target = items.items[begin].target;
                var end = begin + 1;
                while (end < parts.len and items.items[end].cell == cell and items.items[end].target == target) end += 1;
                try climbs.append(a, .{ .cell = cell, .goals = goals, .column = @intCast(targets.items.len), .parts = parts[begin..end] });
                try targets.append(a, target);
                begin = end;
            }
            const ways = try a.alloc(Tagged, self.prices.topology.borders[self.level].into(cell).len * targets.items.len);
            goals.* = .{ .targets = targets.items, .ways = ways };
            try self.climbed.put(a, cell, goals);
        }
        self.climbs = climbs.items;
    }

    fn run(self: *Job, arena: *memory.Arena, kept: *memory.Arena, ports: *Ports, helper: bool) !bool {
        const control: core.Control = .{ .deadline = self.deadline, .cancel = &self.stopped, .client = self.client };
        while (true) {
            if (helper and self.share.left()) return true;
            const i = self.next.fetchAdd(1, .monotonic);
            const count = switch (self.round) {
                .cells => self.groups.len,
                .sources => self.from.len,
                .targets => self.climbs.len,
                .done => 0,
            };
            if (i >= count) return false;
            if (self.outer) |flag| if (flag.load(.monotonic)) return error.Cancelled;
            try control.check();
            switch (self.round) {
                .cells => {
                    arena.reset();
                    try self.within(arena.allocator(), kept.allocator(), &self.groups[i], control);
                },
                .sources => if (self.live[i]) try self.drive(arena.allocator(), kept.allocator(), ports, i, control),
                .targets => try self.climb(arena.allocator(), ports, &self.climbs[i], control),
                .done => unreachable,
            }
        }
    }

    /// Search one cell: back from each target in it, to all ports in and
    /// all starts, and on from the starts to all ports out.
    fn within(self: *Job, a: std.mem.Allocator, kept: std.mem.Allocator, group: *Group, control: core.Control) !void {
        const topology = self.prices.topology;
        const border = &topology.borders[0];
        const inward = border.into(group.cell);
        const roots = try a.alloc(steps.State, inward.len + group.roots.items.len);
        for (inward, roots[0..inward.len]) |port, *root| root.* = topology.ports[port];
        @memcpy(roots[inward.len..], group.roots.items);
        var inside: overlay.Inside = .{};
        try self.explorer.explore(a, a, &inside, group.cell, roots, control);
        const places = try kept.alloc(u32, roots.len);
        // Two starts can share a state, or start on a port in.
        for (roots, places) |root, *place| place.* = inside.find(root).?;

        const ways = try a.alloc(Tagged, inside.states.items.len);
        var queue: Pending.Queue = .initContext({});
        if (group.ends.items.len != 0) {
            const back: Back = try .init(a, inside.first.items, inside.arcs.items);
            var targets: std.ArrayList(u32) = .empty;
            for (group.ends.items) |end| {
                if (targets.items.len == 0 or targets.items[targets.items.len - 1] != end.target) try targets.append(kept, end.target);
            }
            const width = targets.items.len;
            const table = try kept.alloc(Tagged, places.len * width);
            var column: usize = 0;
            var begin: usize = 0;
            while (begin < group.ends.items.len) {
                var end = begin + 1;
                while (end < group.ends.items.len and group.ends.items[end].target == group.ends.items[begin].target) end += 1;
                @memset(ways, .{});
                for (group.ends.items[begin..end]) |goal| {
                    // Every turn onto the edge, whatever restrictions it
                    // begins: the path ends before they matter.
                    for (inside.states.items, 0..) |state, to| {
                        if (state.edge != goal.edge) continue;
                        for (back.first[to]..back.first[to + 1]) |at| {
                            const arc = back.arcs[at];
                            const way: Way = .{
                                .cost = arc.turn.cost + arc.edge.cost * goal.fraction + goal.score,
                                .secs = arc.turn.secs + arc.edge.secs * goal.fraction,
                                .metres = arc.metres * goal.fraction,
                            };
                            if (way.cost >= ways[arc.from].way.cost) continue;
                            ways[arc.from] = .{ .way = way, .tag = goal.candidate };
                            try queue.push(a, .{ .cost = way.cost, .at = arc.from });
                        }
                    }
                }
                while (queue.pop()) |top| {
                    const known = ways[top.at];
                    if (top.cost != known.way.cost) continue;
                    for (back.arcs[back.first[top.at]..back.first[top.at + 1]]) |arc| {
                        const way = known.way.plus(arc.turn.cost + arc.edge.cost, arc.turn.secs + arc.edge.secs, arc.metres);
                        if (way.cost >= ways[arc.from].way.cost) continue;
                        ways[arc.from] = .{ .way = way, .tag = known.tag };
                        try queue.push(a, .{ .cost = way.cost, .at = arc.from });
                    }
                }
                for (places, 0..) |place, row| {
                    table[row * width + column] = ways[place];
                    if (row < inward.len and ways[place].way.found()) self.open(targets.items[column], 1);
                }
                column += 1;
                begin = end;
            }
            group.goals = .{ .targets = targets.items, .ways = table };
        }

        try self.leave(a, kept, &inside, group, inward.len, places, ways, &queue, control);
    }

    /// From each start on to the ports out of its cell.
    fn leave(self: *Job, a: std.mem.Allocator, kept: std.mem.Allocator, inside: *const overlay.Inside, group: *Group, ports_in: usize, places: []const u32, ways: []Tagged, queue: *Pending.Queue, control: core.Control) !void {
        const topology = self.prices.topology;
        const outward = topology.borders[0].from(group.cell);
        const targets = try a.alloc(u32, outward.len);
        for (outward, targets) |port, *place| place.* = inside.find(topology.ports[port]) orelse no_tag;
        const table = try kept.alloc(Way, group.roots.items.len * outward.len);
        const plain = try a.alloc(Way, ways.len);
        for (0..group.roots.items.len) |root| {
            @memset(plain, .{});
            const start = places[ports_in + root];
            plain[start] = .{ .cost = 0 };
            try queue.push(a, .{ .cost = 0, .at = start });
            try inside.drive(a, queue, plain, control);
            for (table[root * outward.len ..][0..outward.len], targets) |*way, place| way.* = if (place == no_tag) .{} else plain[place];
        }
        group.outward = table;
    }

    /// Drive a source on through the cells of its next larger cell.
    fn drive(self: *Job, a: std.mem.Allocator, kept: std.mem.Allocator, ports: *Ports, source: usize, control: core.Control) !void {
        const topology = self.prices.topology;
        const best = self.best[source * self.to.len ..][0..self.to.len];
        if (self.level == 1 and !try self.depart(kept, source, best, control)) {
            self.live[source] = false;
            return;
        }
        for (best, self.opened) |*one, level| one.closed = level < self.level;
        const below = self.level - 1;
        const border = &topology.borders[below];
        // Above the largest cells there is only the whole graph.
        const parents: ?[]const u32 = if (self.level < topology.partition.levels()) topology.partition.above[below].parent else null;
        var next: std.ArrayList(Front) = .empty;
        const fronts = self.fronts[source];
        var worst = worstOf(best);
        for (fronts, 0..) |first, at| {
            const cell = if (parents) |of| of[first.cell] else 0;
            const seen = for (fronts[0..at]) |other| {
                if ((if (parents) |of| of[other.cell] else 0) == cell) break true;
            } else false;
            if (seen) continue;
            defer ports.clear(a);
            for (fronts[at..]) |front| {
                if ((if (parents) |of| of[front.cell] else 0) != cell) continue;
                for (border.from(front.cell), front.ways) |port, way| if (way.way.found()) try ports.offer(a, port, way);
            }
            var popped: usize = 0;
            while (ports.queue.pop()) |top| {
                const known = ports.reached.get(top.at);
                if (top.cost != known.way.cost) continue;
                if (popped % 32 == 0) {
                    try control.check();
                    worst = worstOf(best);
                }
                popped += 1;
                // Nothing further on can improve an answer.
                if (top.cost >= worst) break;
                const child = topology.partition.up(topology.enters[top.at], below);
                if (parents) |of| if (of[child] != cell) continue;
                const index = border.row(child, top.at);
                if (self.goals.get(child)) |goals| {
                    for (goals.targets, goals.row(index)) |target, rest| best[target].offer(known.way, known.tag, rest);
                }
                const table = self.prices.tables.row(border, child, index);
                for (border.from(child), table.cost, table.secs, table.metres) |port, cost, secs, metres| {
                    if (known.way.cost + cost >= worst) continue;
                    try ports.offer(a, port, .{ .way = known.way.plus(cost, secs, metres), .tag = known.tag });
                }
            }
            worst = worstOf(best);
            if (parents == null) continue;
            const outward = topology.borders[self.level].from(cell);
            const ways = try kept.alloc(Tagged, outward.len);
            var nearest = std.math.inf(f32);
            for (outward, ways) |port, *way| {
                way.* = ports.reached.get(port);
                nearest = @min(nearest, way.way.cost);
            }
            if (nearest < worst) try next.append(kept, .{ .cell = cell, .ways = ways });
        }
        self.fronts[source] = next.items;
        self.worst[source] = worst;
        self.live[source] = next.items.len != 0;
        if (self.live[source]) return;
        for (self.answers[source * self.to.len ..][0..self.to.len], best, self.to) |*answer, one, ranked| answer.* = self.settle(source, ranked, one);
    }

    /// The ways of a source within and out of its lowest cells. False if
    /// it has no target to find.
    fn depart(self: *Job, kept: std.mem.Allocator, source: usize, best: []Best, control: core.Control) !bool {
        const border = &self.prices.topology.borders[0];
        var awaited: usize = 0;
        for (best, 0..) |*one, target| {
            one.skip = if (self.apart) |apart| apart[source * self.to.len + target] else false;
            awaited += @intFromBool(!one.skip);
        }
        if (awaited == 0) return false;
        var fronts: std.ArrayList(Front) = .empty;
        const starts = self.starts[source];
        for (starts, 0..) |start, i| {
            const group = &self.groups[start.group];
            const outward = border.from(group.cell);
            for (group.goals.targets, if (group.goals.targets.len != 0) group.goals.row(border.into(group.cell).len + start.root) else &.{}) |target, rest|
                best[target].offer(start.way, start.candidate, rest);
            const front = for (starts[0..i]) |other| {
                if (other.group != start.group) continue;
                break for (fronts.items) |*one| {
                    if (one.cell == group.cell) break one;
                } else unreachable;
            } else blk: {
                const ways = try kept.alloc(Tagged, outward.len);
                @memset(ways, .{});
                try fronts.append(kept, .{ .cell = group.cell, .ways = ways });
                break :blk &fronts.items[fronts.items.len - 1];
            };
            for (@constCast(front.ways), group.outward[start.root * outward.len ..][0..outward.len]) |*known, way| {
                if (start.way.cost + way.cost >= known.way.cost) continue;
                known.* = .{ .way = start.way.plus(way.cost, way.secs, way.metres), .tag = start.candidate };
            }
        }
        for (self.to, best) |ranked, *one| try self.direct(source, ranked, one, control);
        self.fronts[source] = fronts.items;
        return true;
    }

    /// Several threads can find ways to one target, all at the same level.
    fn open(self: *Job, target: u32, level: usize) void {
        @atomicStore(usize, &self.opened[target], level, .monotonic);
    }

    /// Carry the prices of a target back to the ports into a larger cell.
    fn climb(self: *Job, a: std.mem.Allocator, ports: *Ports, task: *const Climb, control: core.Control) !void {
        const topology = self.prices.topology;
        const below = self.level - 1;
        const border = &topology.borders[below];
        const parent = topology.partition.above[below].parent;
        defer ports.clear(a);
        for (task.parts) |part| {
            for (border.into(part.cell), 0..) |port, row| {
                const way = part.goals.row(row)[part.column];
                if (way.way.found()) try ports.offer(a, port, way);
            }
        }
        var popped: usize = 0;
        while (ports.queue.pop()) |top| {
            const known = ports.reached.get(top.at);
            if (top.cost != known.way.cost) continue;
            if (popped % 32 == 0) try control.check();
            popped += 1;
            if (top.cost >= self.limit) break;
            const child = topology.partition.up(topology.leaves[top.at], below);
            if (parent[child] != task.cell) continue;
            const table = self.prices.tables.of(border, child);
            var entry = border.column(child, top.at);
            for (border.into(child)) |port| {
                try ports.offer(a, port, .{ .way = known.way.plus(table.cost[entry], table.secs[entry], table.metres[entry]), .tag = known.tag });
                entry += border.from(child).len;
            }
        }
        const width = task.goals.targets.len;
        for (topology.borders[self.level].into(task.cell), 0..) |port, row| {
            const way = ports.reached.get(port);
            task.goals.ways[row * width + task.column] = way;
            if (way.way.found()) self.open(task.goals.targets[task.column], self.level + 1);
        }
    }

    fn worstOf(best: []const Best) f32 {
        var worst: f32 = 0;
        for (best) |one| if (!one.skip and !one.closed) {
            worst = @max(worst, one.cost);
        };
        return worst;
    }

    /// Paths that never leave their first edge.
    fn direct(self: *Job, source: usize, ranked: endpoints.Ranked, best: *Best, control: core.Control) !void {
        const starts = self.from[source].candidates(false);
        const ends = ranked.candidates(false);
        for (starts, 0..) |start, i| for (ends, 0..) |end, j| {
            if (start.edge != end.edge or !usable(ends, end)) continue;
            if (start.end_node and start.fraction == end.fraction) {
                // The search then also departs from the end of this
                // edge, which it does for no other target.
                best.unsure = true;
                continue;
            }
            if (end.fraction < start.fraction) continue;
            const full = for (self.starts[source]) |one| {
                if (one.candidate == i) break one.full;
            } else continue;
            const edge = try self.view.edge(start.edge);
            const portion = end.fraction - start.fraction;
            const part = try core.priceCut(full, null, .{ .begin = start.fraction, .end = end.fraction }, @max(portion, std.math.floatEps(f32)), false, control);
            best.offer(
                .{ .cost = start.score, .secs = 0, .metres = 0 },
                @intCast(i),
                .{ .way = .{ .cost = part.cost + end.score, .secs = part.secs, .metres = @as(f32, @floatFromInt(edge.geom.len_m)) * portion }, .tag = @intCast(j) },
            );
        };
    }

    fn settle(self: *const Job, source: usize, ranked: endpoints.Ranked, best: Best) Answer {
        if (best.skip) return .{};
        const starts = self.from[source];
        // Only a search of its own tries the filtered candidates.
        const filtered = starts.preferred_count < starts.all.len or ranked.preferred_count < ranked.all.len;
        if (best.unsure or (best.cost != std.math.inf(f32) and best.cost > self.certain)) return .{ .state = .unsure };
        if (best.cost == std.math.inf(f32)) return .{ .state = if (filtered) .unsure else .none };
        const begin = starts.all[best.begin];
        const end = ranked.all[best.end];
        return .{
            .state = .found,
            .cost = @max(0, best.cost - begin.score - end.score),
            .secs = best.secs,
            .metres = best.metres,
            .begin = begin.edge,
            .end = end.edge,
        };
    }
};

/// The arcs of a cell by the state that they lead to.
const Back = struct {
    const Arc = struct { from: u32, turn: Cost, edge: Cost, metres: f32 };

    first: []const u32,
    arcs: []const Arc,

    fn init(a: std.mem.Allocator, first: []const u32, arcs: anytype) !Back {
        const states = first.len - 1;
        const begins = try a.alloc(u32, states + 1);
        @memset(begins, 0);
        for (arcs) |arc| begins[arc.to + 1] += 1;
        for (begins[0..states], begins[1..]) |before, *next| next.* += before;
        const place = try a.dupe(u32, begins);
        const out = try a.alloc(Arc, arcs.len);
        for (0..states) |from| for (arcs[first[from]..first[from + 1]]) |arc| {
            out[place[arc.to]] = .{ .from = @intCast(from), .turn = arc.turn, .edge = arc.edge, .metres = arc.metres };
            place[arc.to] += 1;
        };
        return .{ .first = begins, .arcs = out };
    }
};

test "a request that is given up at the highest level ends there" {
    const partition: cells.Partition = .{ .of_node = &.{}, .lowest = 1, .above = &.{} };
    const topology: overlay.Topology = .{ .partition = partition, .ports = &.{}, .enters = &.{}, .leaves = &.{}, .borders = &.{} };
    var live = [_]bool{true};
    var worst = [_]f32{1};
    var job: Job = .{
        .gpa = std.testing.allocator,
        .limits = .{},
        .view = undefined,
        .explorer = undefined,
        .certain = 0,
        .prices = .{ .topology = &topology, .tables = undefined },
        .from = &.{},
        .to = &.{},
        .apart = null,
        .answers = &.{},
        .live = &live,
        .worst = &worst,
        .a = std.testing.allocator,
        .round = .sources,
        .level = topology.partition.levels(),
        .deadline = .none,
        .outer = null,
        .client = null,
        .share = .{},
        .workers = 1,
    };
    // Its source still waits for an answer.
    job.fail(error.Cancelled);
    job.meet(false);
    try std.testing.expectEqual(.done, job.round);
    try std.testing.expectEqual(error.Cancelled, job.failure.?);
}
