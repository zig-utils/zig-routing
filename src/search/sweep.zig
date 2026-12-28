//! A matrix from one search per source, over tables between cell borders.
//!
//! A search drives out of the source's cell once, then crosses whole cells
//! by their tables, each as large as it can be without a target in it. From
//! the ports of a target's cell the rest of the way is known from one small
//! search back from the target.
const std = @import("std");
const graph = @import("../graph/root.zig");
const memory = @import("../infra/arena.zig");
const overlay = @import("../accel/overlay.zig");
const cells = @import("../accel/cells.zig");
const core = @import("search.zig");
const endpoints = @import("endpoints.zig");
const paged = @import("paged.zig");
const steps = @import("steps.zig");
const EdgeId = graph.format.EdgeId;
const View = graph.reader.View;
const Way = overlay.Way;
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
const Tagged = struct { way: Way = .{}, tag: u32 = no_tag };

/// Fill `answers` by source, then by target. The candidates are ranked.
pub fn fill(gpa: std.mem.Allocator, limits: memory.ArenaOptions, view: *const View, kernel: anytype, prices: Prices, from: []const endpoints.Ranked, to: []const endpoints.Ranked, apart: ?[]const bool, answers: []Answer, threads: usize, control: core.Control) !void {
    const K = @TypeOf(kernel);
    std.debug.assert(answers.len == from.len * to.len);
    @memset(answers, .{});
    var shared = memory.Arena.init(gpa, limits);
    defer shared.deinit();
    const a = shared.allocator();
    const partition = &prices.topology.partition;

    var job: Job(K) = .{
        .gpa = gpa,
        .limits = limits,
        .view = view,
        .kernel = kernel,
        .prices = prices,
        .from = from,
        .to = to,
        .apart = apart,
        .answers = answers,
        .deadline = control.deadline,
        .outer = control.cancel,
    };
    const stepper: steps.Stepper(K) = try .init(view, kernel, control);
    var groups: Groups = .{};
    const starts = try a.alloc([]const Start, from.len);
    for (from, starts) |ranked, *out| {
        try control.check();
        out.* = try job.startsOf(a, &stepper, ranked, &groups, control);
    }
    for (to, 0..) |ranked, target| {
        try control.check();
        try job.endsOf(a, ranked, @intCast(target), &groups);
    }
    job.starts = starts;
    job.groups = groups.list.items;
    job.group_at = groups.at;
    const marks = try a.alloc([]bool, partition.levels());
    for (marks, 0..) |*mark, level| {
        mark.* = try a.alloc(bool, partition.count(level));
        @memset(mark.*, false);
    }
    for (job.groups) |group| if (group.ends.items.len != 0) {
        var cell = group.cell;
        for (marks, 0..) |mark, level| {
            if (level != 0) cell = partition.above[level - 1].parent[cell];
            mark[cell] = true;
        }
    };
    job.marks = marks;

    // What the threads find in the first round is read in the second.
    const workers = std.math.clamp(threads, 1, Job(K).most);
    var kept: [Job(K).most]memory.Arena = undefined;
    for (kept[0..workers]) |*arena| arena.* = memory.Arena.init(gpa, limits);
    defer for (kept[0..workers]) |*arena| arena.deinit();
    for ([_]Job(K).Round{ .cells, .sources }) |round| {
        job.next.store(0, .monotonic);
        var spawned: [Job(K).most - 1]std.Thread = undefined;
        var started: usize = 0;
        {
            defer for (spawned[0..started]) |thread| thread.join();
            const useful = @min(workers, if (round == .cells) job.groups.len else from.len);
            while (started + 1 < useful) : (started += 1) {
                spawned[started] = std.Thread.spawn(.{}, Job(K).work, .{ &job, round, &kept[started + 1] }) catch break;
            }
            job.work(round, &kept[0]);
        }
        if (job.failure) |err| return err;
        try control.check();
    }
}

/// A way to begin: a place on an edge, driven to the edge's end.
const Start = struct {
    candidate: u32,
    state: steps.State,
    way: Way,
    /// Its group and its place among that group's starts.
    group: u32,
    root: u32,
};

/// A way to end: a place on an edge that begins in a cell.
const End = struct { target: u32, candidate: u32, edge: u32, fraction: f32, score: f32 };

/// Everything that begins or ends in one of the lowest cells.
const Group = struct {
    cell: u32,
    roots: std.ArrayList(steps.State) = .empty,
    /// By target.
    ends: std.ArrayList(End) = .empty,
    /// The ways to each target, from every port in and then every start.
    goals: []const Goal = &.{},
    /// The way from each start to every port out.
    outward: []const Way = &.{},
};

const Goal = struct { target: u32, ways: []const Tagged };

const Groups = struct {
    list: std.ArrayList(Group) = .empty,
    at: std.AutoHashMapUnmanaged(u32, u32) = .empty,

    fn of(self: *Groups, a: std.mem.Allocator, cell: u32) !u32 {
        const slot = try self.at.getOrPut(a, cell);
        if (!slot.found_existing) {
            slot.value_ptr.* = @intCast(self.list.items.len);
            try self.list.append(a, .{ .cell = cell });
        }
        return slot.value_ptr.*;
    }
};

fn Job(comptime K: type) type {
    return struct {
        const Self = @This();
        const most = 64;
        const Round = enum { cells, sources };

        gpa: std.mem.Allocator,
        limits: memory.ArenaOptions,
        view: *const View,
        kernel: K,
        prices: Prices,
        from: []const endpoints.Ranked,
        to: []const endpoints.Ranked,
        apart: ?[]const bool,
        answers: []Answer,
        starts: []const []const Start = &.{},
        groups: []Group = &.{},
        group_at: std.AutoHashMapUnmanaged(u32, u32) = .empty,
        /// The cells of each level that have a target in them.
        marks: []const []const bool = &.{},
        deadline: @FieldType(core.Control, "deadline"),
        outer: ?*const std.atomic.Value(bool),
        next: std.atomic.Value(usize) = .init(0),
        stopped: std.atomic.Value(bool) = .init(false),
        /// Written by the thread that sets `stopped` first.
        failure: ?anyerror = null,

        fn startsOf(self: *const Self, a: std.mem.Allocator, stepper: *const steps.Stepper(K), ranked: endpoints.Ranked, groups: *Groups, control: core.Control) ![]const Start {
            const candidates = ranked.candidates(false);
            const departs = for (candidates) |candidate| {
                if (!candidate.end_node) break true;
            } else false;
            var list: std.ArrayList(Start) = .empty;
            for (candidates, 0..) |candidate, i| {
                if (!candidate.valid()) return error.InvalidCandidate;
                if (departs and candidate.end_node) continue;
                const edge = try self.view.edge(candidate.edge);
                const full = (try core.priceEdge(self.view, self.kernel, candidate.edge, edge, .forward, .{}, true)).cost;
                if (full.cost == std.math.inf(f32)) continue;
                const portion = 1 - candidate.fraction;
                const part = try core.priceCut(full, null, .{ .begin = candidate.fraction }, @max(portion, std.math.floatEps(f32)), false, control);
                const state = try stepper.start(candidate.edge);
                const group = try groups.of(a, self.prices.topology.partition.of_node[edge.head]);
                const home = &groups.list.items[group];
                try list.append(a, .{
                    .candidate = @intCast(i),
                    .state = state,
                    .way = .{ .cost = part.cost + candidate.score, .secs = part.secs, .metres = @as(f32, @floatFromInt(edge.geom.len_m)) * portion },
                    .group = group,
                    .root = @intCast(home.roots.items.len),
                });
                try home.roots.append(a, state);
            }
            return list.items;
        }

        fn endsOf(self: *const Self, a: std.mem.Allocator, ranked: endpoints.Ranked, target: u32, groups: *Groups) !void {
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

        fn work(self: *Self, round: Round, kept: *memory.Arena) void {
            self.run(round, kept) catch |err| {
                if (self.stopped.swap(true, .acq_rel)) return;
                self.failure = err;
            };
        }

        fn run(self: *Self, round: Round, kept: *memory.Arena) !void {
            const control: core.Control = .{ .deadline = self.deadline, .cancel = &self.stopped };
            var arena = memory.Arena.init(self.gpa, self.limits);
            defer arena.deinit();
            var kernel = self.kernel;
            if (@hasField(K, "arena")) kernel.arena = arena.allocator();
            if (@hasField(K, "control")) kernel.control = control;
            var ports: Ports = .{};
            while (true) {
                const i = self.next.fetchAdd(1, .monotonic);
                if (i >= if (round == .cells) self.groups.len else self.from.len) return;
                if (self.outer) |flag| if (flag.load(.monotonic)) return error.Cancelled;
                try control.check();
                switch (round) {
                    .cells => {
                        arena.reset();
                        try self.within(arena.allocator(), kept.allocator(), try .init(self.view, kernel, control), &self.groups[i]);
                    },
                    .sources => try self.sweep(arena.allocator(), &ports, i, control),
                }
            }
        }

        /// Search one cell: back from each target in it, to all ports in and
        /// all starts, and on from the starts to all ports out.
        fn within(self: *Self, a: std.mem.Allocator, kept: std.mem.Allocator, stepper: steps.Stepper(K), group: *Group) !void {
            const topology = self.prices.topology;
            const border = &topology.borders[0];
            const inward = border.into(group.cell);
            const roots = try a.alloc(steps.State, inward.len + group.roots.items.len);
            for (inward, roots[0..inward.len]) |port, *root| root.* = topology.ports[port];
            @memcpy(roots[inward.len..], group.roots.items);
            var inside: overlay.Inside(K) = .init(stepper, &topology.partition);
            try inside.explore(a, group.cell, roots);
            const places = try kept.alloc(u32, roots.len);
            // Two starts can share a state, or start on a port in.
            for (roots, places) |root, *place| place.* = inside.find(root).?;

            const ways = try a.alloc(Tagged, inside.states.items.len);
            var queue: Pending.Queue = .initContext({});
            if (group.ends.items.len != 0) {
                const back: Back = try .init(a, inside.first.items, inside.arcs.items);
                var goals: std.ArrayList(Goal) = .empty;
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
                    const out = try kept.alloc(Tagged, places.len);
                    for (places, out) |place, *way| way.* = ways[place];
                    try goals.append(kept, .{ .target = group.ends.items[begin].target, .ways = out });
                    begin = end;
                }
                group.goals = goals.items;
            }

            try self.leave(a, kept, &inside, group, inward.len, places, ways, &queue);
        }

        /// From each start on to the ports out of its cell.
        fn leave(self: *Self, a: std.mem.Allocator, kept: std.mem.Allocator, inside: *const overlay.Inside(K), group: *Group, ports_in: usize, places: []const u32, ways: []Tagged, queue: *Pending.Queue) !void {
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
                try inside.drive(a, queue, plain);
                for (table[root * outward.len ..][0..outward.len], targets) |*way, place| way.* = if (place == no_tag) .{} else plain[place];
            }
            group.outward = table;
        }

        /// The labels of one search, by port.
        const Ports = struct {
            reached: paged.Array(Tagged, .{}) = .{},
            touched: std.ArrayList(u32) = .empty,
            queue: Pending.Queue = .initContext({}),
            best: []Best = &.{},
        };

        fn sweep(self: *Self, a: std.mem.Allocator, ports: *Ports, source: usize, control: core.Control) !void {
            const topology = self.prices.topology;
            const partition = &topology.partition;
            const row = self.answers[source * self.to.len ..][0..self.to.len];
            if (ports.best.len == 0) ports.best = try a.alloc(Best, self.to.len);
            const best = ports.best;
            @memset(best, .{});
            var awaited: usize = 0;
            for (best, 0..) |*one, target| {
                one.skip = if (self.apart) |apart| apart[source * self.to.len + target] else false;
                awaited += @intFromBool(!one.skip);
            }
            if (awaited == 0) return;
            defer {
                for (ports.touched.items) |port| (ports.reached.at(a, port) catch unreachable).* = .{};
                ports.touched.clearRetainingCapacity();
                while (ports.queue.pop()) |_| {}
            }
            for (self.starts[source]) |start| {
                const group = &self.groups[start.group];
                const ports_in = topology.borders[0].into(group.cell).len;
                for (group.goals) |goal| best[goal.target].offer(start.way, start.candidate, goal.ways[ports_in + start.root]);
                const outward = topology.borders[0].from(group.cell);
                for (outward, group.outward[start.root * outward.len ..][0..outward.len]) |port, way| {
                    if (!way.found()) continue;
                    try self.reach(a, ports, port, .{ .way = start.way.plus(way.cost, way.secs, way.metres), .tag = start.candidate });
                }
            }
            for (self.to, best) |ranked, *one| try self.direct(source, ranked, one, control);

            var popped: usize = 0;
            var worst: f32 = std.math.inf(f32);
            while (ports.queue.pop()) |top| {
                const known = ports.reached.get(top.at);
                if (top.cost != known.way.cost) continue;
                if (popped % 32 == 0) {
                    try control.check();
                    worst = 0;
                    for (best) |one| if (!one.skip) {
                        worst = @max(worst, one.cost);
                    };
                }
                popped += 1;
                // Nothing further on can improve an answer.
                if (top.cost >= worst) break;
                const enters = topology.enters[top.at];
                if (self.marks[0][enters]) {
                    const group = &self.groups[self.group_at.get(enters).?];
                    const at = topology.borders[0].row(enters, top.at);
                    for (group.goals) |goal| best[goal.target].offer(known.way, known.tag, goal.ways[at]);
                }
                // The largest cell that this port enters and that has no
                // target in it.
                var level: usize = 0;
                var cell = enters;
                {
                    var next = enters;
                    var left = topology.leaves[top.at];
                    for (partition.above, 1..) |above, i| {
                        next = above.parent[next];
                        left = above.parent[left];
                        if (next == left or self.marks[i][next]) break;
                        level = i;
                        cell = next;
                    }
                }
                const border = &topology.borders[level];
                const table = self.prices.tables.row(border, level, cell, border.row(cell, top.at));
                for (border.from(cell), table.cost, table.secs, table.metres) |port, cost, secs, metres| {
                    if (known.way.cost + cost >= worst) continue;
                    try self.reach(a, ports, port, .{ .way = known.way.plus(cost, secs, metres), .tag = known.tag });
                }
            }
            for (row, best, self.to) |*answer, one, ranked| answer.* = self.settle(source, ranked, one);
        }

        inline fn reach(_: *Self, a: std.mem.Allocator, ports: *Ports, port: u32, way: Tagged) !void {
            const slot = try ports.reached.at(a, port);
            if (way.way.cost >= slot.way.cost) return;
            if (!slot.way.found()) try ports.touched.append(a, port);
            slot.* = way;
            try ports.queue.push(a, .{ .cost = way.way.cost, .at = port });
        }

        const Best = struct {
            cost: f32 = std.math.inf(f32),
            secs: f32 = 0,
            metres: f32 = 0,
            begin: u32 = no_tag,
            end: u32 = no_tag,
            skip: bool = false,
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

        /// Paths that never leave their first edge.
        fn direct(self: *Self, source: usize, ranked: endpoints.Ranked, best: *Best, control: core.Control) !void {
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
                const driven = for (self.starts[source]) |one| {
                    if (one.candidate == i) break true;
                } else false;
                if (!driven) continue;
                const edge = try self.view.edge(start.edge);
                const full = (try core.priceEdge(self.view, self.kernel, start.edge, edge, .forward, .{}, true)).cost;
                const portion = end.fraction - start.fraction;
                const part = try core.priceCut(full, null, .{ .begin = start.fraction, .end = end.fraction }, @max(portion, std.math.floatEps(f32)), false, control);
                best.offer(
                    .{ .cost = start.score, .secs = 0, .metres = 0 },
                    @intCast(i),
                    .{ .way = .{ .cost = part.cost + end.score, .secs = part.secs, .metres = @as(f32, @floatFromInt(edge.geom.len_m)) * portion }, .tag = @intCast(j) },
                );
            };
        }

        fn settle(self: *const Self, source: usize, ranked: endpoints.Ranked, best: Best) Answer {
            if (best.skip) return .{};
            const starts = self.from[source];
            // Only a search of its own tries the filtered candidates.
            const filtered = starts.preferred_count < starts.all.len or ranked.preferred_count < ranked.all.len;
            const limit = if (comptime @hasDecl(K, "certainCost")) self.kernel.certainCost() else std.math.inf(f32);
            if (best.unsure or (best.cost != std.math.inf(f32) and best.cost > limit)) return .{ .state = .unsure };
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
}

/// The arcs of a cell by the state that they lead to.
const Back = struct {
    const Arc = struct { from: u32, turn: Cost, edge: Cost, metres: f32 };
    const Cost = @import("../costing/compiled.zig").Cost;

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
