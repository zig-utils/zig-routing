//! An isochrone from tables between cell borders.
//!
//! Arrivals first climb the levels of cells around the origins. Then they
//! come down again: a search over the tables of the cells within a larger
//! one tells when each of them is entered, from the whole graph down to the
//! lowest cells. Cells of one level do not wait for each other, so threads
//! share them. Only within the lowest cells every street is looked at, and
//! painted into the grid of the thread at hand.
//!
//! The arrivals are those of the search over all streets, up to rounding.
//! One rule differs: that search follows Valhalla and turns around only
//! where a single drivable street ends. The tables also turn around at the
//! end of a path, as routes do.
const std = @import("std");
const io = @import("../infra/io.zig");
const graph = @import("../graph/root.zig");
const memory = @import("../infra/arena.zig");
const overlay = @import("../accel/overlay.zig");
const core = @import("search.zig");
const steps = @import("steps.zig");
const sweep = @import("sweep.zig");
const isochrone = @import("isochrone.zig");
const Share = @import("../infra/crew.zig").Share;
const View = graph.reader.View;
const Way = overlay.Way;
const Pending = overlay.Pending;
const Grid = isochrone.Grid;

const none = std.math.maxInt(u32);

/// The grid lives in `arena`. Null if the rules of the costing need the
/// search over all streets. The caller makes sure that nothing depends on
/// the time and that no edge is excluded. All threads together take at most
/// what `arena` may hold.
pub fn run(gpa: std.mem.Allocator, arena: *memory.Arena, view: *const View, kernel: anytype, prices: sweep.Prices, request: isochrone.Request, share: Share, control: core.Control) !?isochrone.Result {
    const K = @TypeOf(kernel);
    std.debug.assert(request.direction == .forward and !request.timing.start.valid and request.excluded.len == 0);
    const limits: isochrone.Limits = try .fromContours(request.contours, control);
    const point = arena.mark();
    errdefer arena.rewind(point);
    var grid = try isochrone.constructGrid(arena.allocator(), request, limits, control);

    var budget: memory.Budget = .{ .limit = arena.options.cap_bytes };
    if (!budget.take(arena.reserved)) return error.OutOfMemory;
    var most = arena.options;
    most.budget = &budget;
    var shared = memory.Arena.init(gpa, most);
    defer shared.deinit();
    const a = shared.allocator();
    const stepper: steps.Stepper(K) = try .init(view, kernel, control);
    var groups: sweep.Groups = .{};
    var starts: std.ArrayList(sweep.Start) = .empty;
    for (request.origins) |origin| {
        const seeds = switch (origin.seed) {
            .edges => |edges| edges,
            .node => return needsSearch(arena, point),
        };
        if (seeds.len == 0) return error.NoCandidates;
        try starts.appendSlice(a, try sweep.startsOf(a, &stepper, prices.topology.partition.of_node, .{ .all = seeds, .preferred_count = seeds.len, .ignored_filter = false }, &groups, control));
    }

    var job: Job = .{
        .view = view,
        .explorer = .init(view, &prices.topology.partition, &kernel),
        .certain = if (@hasDecl(K, "certainCost")) kernel.certainCost() else std.math.inf(f32),
        .prices = prices,
        .bounds = limits.bounds(),
        .starts = starts.items,
        .groups = groups.list.items,
        .fronts = try a.alloc([]const Front, prices.topology.partition.levels()),
        .grid = &grid,
        .share = share,
        .deadline = control.deadline,
        .outer = control.cancel,
        .client = control.client,
    };
    const workers = std.math.clamp(share.most, 1, Job.most);
    const every = try a.alloc(Worker, workers);
    for (every) |*worker| worker.* = .{ .kept = .init(gpa, most), .scratch = .init(gpa, most), .grid = null };
    defer for (every) |*worker| {
        worker.kept.deinit();
        worker.scratch.deinit();
    };
    every[0].grid = grid;
    var stats: @FieldType(isochrone.Result, "stats") = .{};
    job.depart(&every[0], control) catch |err| return if (err == error.Uncertain) needsSearch(arena, point) else err;
    try job.tasks.append(a, .{ .level = prices.topology.partition.levels(), .cell = 0, .entries = &.{} });
    job.open = 1;
    job.a = a;
    {
        var spawned: [Job.most - 1]std.Thread = undefined;
        var started: usize = 0;
        defer for (spawned[0..started]) |thread| thread.join();
        const helpers = share.borrow(workers - 1);
        while (started < helpers) : (started += 1) {
            // With fewer threads the others take more of the work.
            spawned[started] = std.Thread.spawn(.{}, Job.help, .{ &job, &every[started + 1] }) catch break;
        }
        for (started..helpers) |_| share.done();
        _ = job.work(&every[0], false);
    }
    if (job.failure) |err| return if (err == error.Uncertain) needsSearch(arena, point) else err;
    try control.check();
    for (every) |*worker| {
        stats.popped += worker.popped;
        stats.settled += worker.settled;
    }
    for (every[1..]) |*worker| if (worker.grid) |part| try grid.setManyIfLess(0, part.data, control.deadline);
    return .{ .grid = grid, .stats = stats };
}

fn needsSearch(arena: *memory.Arena, point: anytype) ?isochrone.Result {
    arena.rewind(point);
    return null;
}

/// The ways of the origins out of a cell around one of them.
const Front = struct { cell: u32, ways: []const Way };

/// When a cell is entered through one of its ports.
const Entry = struct { port: u32, way: Way };

/// A cell whose entries are known, and with them those of the cells in it.
const Task = struct { level: usize, cell: u32, entries: []const Entry };

const Worker = struct {
    /// What later tasks and later cells use again.
    kept: memory.Arena,
    scratch: memory.Arena,
    /// Made when the first task comes in.
    grid: ?Grid,
    ports: sweep.Ports = .{},
    inside: overlay.Inside = .{},
    queue: Pending.Queue = .initContext({}),
    children: std.ArrayList(Task) = .empty,
    popped: usize = 0,
    settled: usize = 0,
};

const Job = struct {
    const most = 64;

    view: *const View,
    explorer: overlay.Explorer,
    /// Up to this cost the prices are sure to be those of a search.
    certain: f32,
    prices: sweep.Prices,
    bounds: isochrone.Bounds,
    starts: []const sweep.Start,
    groups: []const sweep.Group,
    /// By level.
    fronts: [][]const Front,
    grid: *const Grid,
    deadline: @FieldType(core.Control, "deadline"),
    outer: ?*const std.atomic.Value(bool),
    client: @FieldType(core.Control, "client"),
    share: Share,
    stopped: std.atomic.Value(bool) = .init(false),

    mutex: io.Mutex = .{},
    changed: io.Condition = .{},
    // Guarded by the mutex.
    a: std.mem.Allocator = undefined,
    tasks: std.ArrayList(Task) = .empty,
    /// Tasks that wait or are being worked on.
    open: usize = 0,
    failure: ?anyerror = null,

    /// Find the ways out of every cell around an origin, and paint the first
    /// edges.
    fn depart(self: *Job, worker: *Worker, control: core.Control) !void {
        const topology = self.prices.topology;
        const partition = &topology.partition;
        const a = worker.kept.allocator();
        const lowest = try a.alloc(Front, self.groups.len);
        for (self.groups, lowest, 0..) |*group, *front, index| {
            worker.scratch.reset();
            const ways, _ = try self.within(worker, group.cell, &.{}, @intCast(index), control);
            const outward = topology.borders[0].from(group.cell);
            const out = try a.alloc(Way, outward.len);
            for (outward, out) |port, *way| way.* = if (worker.inside.find(topology.ports[port])) |place| ways[place] else .{};
            front.* = .{ .cell = group.cell, .ways = out };
        }
        self.fronts[0] = lowest;
        for (self.fronts[1..], 1..) |*fronts, level| {
            const parent = partition.above[level - 1].parent;
            var list: std.ArrayList(Front) = .empty;
            for (self.fronts[level - 1]) |below| {
                const cell = parent[below.cell];
                const seen = for (list.items) |one| {
                    if (one.cell == cell) break true;
                } else false;
                if (seen) continue;
                defer worker.ports.clear(a);
                try self.across(worker, .{ .level = level, .cell = cell, .entries = &.{} }, control);
                const outward = topology.borders[level].from(cell);
                const out = try a.alloc(Way, outward.len);
                for (outward, out) |port, *way| way.* = worker.ports.reached.get(port).way;
                try list.append(a, .{ .cell = cell, .ways = out });
            }
            fronts.* = list.items;
        }

        worker.scratch.reset();
        var painter: isochrone.Rasterizer = .plain(self.view, worker.scratch.allocator(), &worker.grid.?, self.bounds, control);
        for (self.starts) |start| {
            const id = start.state.edge;
            const metres: f32 = @floatFromInt(self.view.edges[id].geom.len_m);
            const label: core.Label = .{ .cost = start.way.cost, .secs = start.way.secs, .edge = id, .dist_m = @intFromFloat(start.way.metres + 0.5) };
            const begin = if (metres == 0) 0 else 1 - start.way.metres / metres;
            _ = try painter.paint(.{
                .node = @fromBackingInt(self.view.edges[id].head),
                .index = 0,
                .label = label,
                .previous = null,
                .cut = .{ .begin = begin },
                .time = .{},
            }, @fromBackingInt(id), try self.view.oppEdge(@fromBackingInt(id)), {}, {});
        }
    }

    fn help(self: *Job, worker: *Worker) void {
        if (!self.work(worker, true)) self.share.done();
    }

    /// True if a helper had to leave early.
    fn work(self: *Job, worker: *Worker, helper: bool) bool {
        const control: core.Control = .{ .deadline = self.deadline, .cancel = &self.stopped, .client = self.client };
        while (true) {
            if (helper and self.share.left()) {
                self.leave();
                return true;
            }
            const task = self.take() orelse return false;
            worker.children.clearRetainingCapacity();
            self.handle(worker, task, control) catch |err| self.fail(err);
            self.give(worker.children.items) catch |err| self.fail(err);
        }
    }

    fn take(self: *Job) ?Task {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (self.tasks.items.len == 0 and self.open != 0) self.changed.wait(&self.mutex);
        if (self.open == 0) return null;
        return self.tasks.pop();
    }

    /// Call when a thread stops while there may be tasks left. Whoever hands
    /// in a single one wakes nobody, since it goes on with that one itself.
    fn leave(self: *Job) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.tasks.items.len != 0) self.changed.broadcast();
    }

    /// Hand in a finished task with those that come from it.
    fn give(self: *Job, children: []const Task) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        // After a failure there is nothing left to wait for.
        if (self.open == 0) return;
        self.open -= 1;
        try self.tasks.appendSlice(self.a, children);
        self.open += children.len;
        if (self.open == 0 or children.len > 1) self.changed.broadcast();
    }

    fn fail(self: *Job, err: anyerror) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.stopped.store(true, .monotonic);
        if (self.failure == null) self.failure = err;
        self.open = 0;
        self.tasks.clearRetainingCapacity();
        self.changed.broadcast();
    }

    fn handle(self: *Job, worker: *Worker, task: Task, control: core.Control) !void {
        if (self.outer) |flag| if (flag.load(.monotonic)) return error.Cancelled;
        try control.check();
        const topology = self.prices.topology;
        const a = worker.kept.allocator();
        if (worker.grid == null) {
            var part = self.grid.*;
            part.data = try a.alloc(Grid.Value, part.data.len);
            @memset(part.data, part.max_value);
            worker.grid = part;
        }
        defer worker.ports.clear(a);
        try self.across(worker, task, control);

        const below = task.level - 1;
        // Ports are numbered by the cell that they enter.
        std.mem.sortUnstable(u32, worker.ports.touched.items, {}, std.sort.asc(u32));
        var entries: std.ArrayList(Entry) = .empty;
        for (worker.ports.touched.items) |port| {
            if (self.holds(task, topology.enters[port])) try entries.append(a, .{ .port = port, .way = worker.ports.reached.get(port).way });
        }
        var begin: usize = 0;
        while (begin < entries.items.len) {
            const cell = topology.partition.up(topology.enters[entries.items[begin].port], below);
            // Who comes in too late still counts: the street was painted from
            // the other side.
            var live = self.starting(below, cell);
            var end = begin;
            while (end < entries.items.len and topology.partition.up(topology.enters[entries.items[end].port], below) == cell) : (end += 1) {
                live = live or !self.ends(entries.items[end].way);
            }
            if (live) try self.enter(worker, .{ .level = below, .cell = cell, .entries = entries.items[begin..end] }, control);
            begin = end;
        }
        // A cell with an origin counts even if no way comes back into it.
        for (self.fronts[below]) |front| {
            if (!self.contains(task, front.cell)) continue;
            const entered = for (entries.items) |entry| {
                if (topology.partition.up(topology.enters[entry.port], below) == front.cell) break true;
            } else false;
            if (!entered) try self.enter(worker, .{ .level = below, .cell = front.cell, .entries = &.{} }, control);
        }
    }

    /// Whether an origin lies in a cell.
    fn starting(self: *const Job, level: usize, cell: u32) bool {
        for (self.fronts[level]) |front| if (front.cell == cell) return true;
        return false;
    }

    fn enter(self: *Job, worker: *Worker, task: Task, control: core.Control) !void {
        if (task.level == 0) return self.finish(worker, task, control);
        try worker.children.append(worker.kept.allocator(), task);
    }

    /// Whether a cell one level down lies in the cell of a task.
    fn contains(self: *const Job, task: Task, cell: u32) bool {
        // Above the largest cells there is only the whole graph.
        const above = self.prices.topology.partition.above;
        return task.level > above.len or above[task.level - 1].parent[cell] == task.cell;
    }

    fn holds(self: *const Job, task: Task, lowest: u32) bool {
        const partition = &self.prices.topology.partition;
        return task.level > partition.above.len or partition.up(lowest, task.level) == task.cell;
    }

    fn ends(self: *const Job, way: Way) bool {
        return self.bounds.prunes(labelOf(way, 0));
    }

    /// Search the tables of the cells in a larger one. The arrivals at their
    /// ports stay in `worker.ports`.
    fn across(self: *Job, worker: *Worker, task: Task, control: core.Control) !void {
        const topology = self.prices.topology;
        const a = worker.kept.allocator();
        const below = task.level - 1;
        const border = &topology.borders[below];
        const ports = &worker.ports;
        for (task.entries) |entry| try ports.offer(a, entry.port, .{ .way = entry.way });
        for (self.fronts[below]) |front| {
            if (!self.contains(task, front.cell)) continue;
            for (border.from(front.cell), front.ways) |port, way| if (way.found()) try ports.offer(a, port, .{ .way = way });
        }
        var popped: usize = 0;
        while (ports.queue.pop()) |top| {
            const known = ports.reached.get(top.at).way;
            if (top.cost != known.cost) continue;
            if (popped % 32 == 0) try control.check();
            popped += 1;
            if (known.cost > self.certain) return error.Uncertain;
            if (self.ends(known)) continue;
            const child = topology.partition.up(topology.enters[top.at], below);
            if (!self.contains(task, child)) continue;
            const table = self.prices.tables.row(border, child, border.row(child, top.at));
            for (border.from(child), table.cost, table.secs, table.metres) |port, cost, secs, metres| {
                if (cost == std.math.inf(f32)) continue;
                try ports.offer(a, port, .{ .way = known.plus(cost, secs, metres) });
            }
        }
        worker.popped += popped;
    }

    /// Look at every street of a lowest cell. The result has the way to each
    /// state of `worker.inside` and the state before it.
    fn within(self: *Job, worker: *Worker, cell: u32, entries: []const Entry, group: u32, control: core.Control) !struct { []const Way, []const u32 } {
        const topology = self.prices.topology;
        const a = worker.scratch.allocator();
        const kept = worker.kept.allocator();
        const inside = &worker.inside;
        const queue = &worker.queue;
        const own: []const steps.State = if (group == none) &.{} else self.groups[group].roots.items;
        const roots = try a.alloc(steps.State, entries.len + own.len);
        for (entries, roots[0..entries.len]) |entry, *root| root.* = topology.ports[entry.port];
        @memcpy(roots[entries.len..], own);
        try self.explorer.explore(kept, a, inside, cell, roots, control);
        const ways = try a.alloc(Way, inside.states.items.len);
        const before = try a.alloc(u32, ways.len);
        @memset(ways, .{});
        @memset(before, none);
        const start = struct {
            fn start(into: *Pending.Queue, gpa: std.mem.Allocator, to: []Way, at: u32, way: Way) !void {
                if (way.cost >= to[at].cost) return;
                to[at] = way;
                try into.push(gpa, .{ .cost = way.cost, .at = at });
            }
        }.start;
        queue.items.len = 0;
        for (entries, roots[0..entries.len]) |entry, root| try start(queue, kept, ways, inside.find(root).?, entry.way);
        if (group != none) for (self.starts) |one| if (one.group == group) try start(queue, kept, ways, inside.find(one.state).?, one.way);
        var popped: usize = 0;
        while (queue.pop()) |top| {
            const way = ways[top.at];
            if (top.cost != way.cost) continue;
            popped += 1;
            if (popped % 1024 == 0) try control.check();
            if (way.cost > self.certain) return error.Uncertain;
            if (self.ends(way)) continue;
            for (inside.from(top.at)) |arc| {
                const next = way.plus(arc.turn.cost + arc.edge.cost, arc.turn.secs + arc.edge.secs, arc.metres);
                if (next.cost >= ways[arc.to].cost) continue;
                ways[arc.to] = next;
                before[arc.to] = top.at;
                try queue.push(kept, .{ .cost = next.cost, .at = arc.to });
            }
        }
        worker.popped += popped;
        worker.settled += popped;
        return .{ ways, before };
    }

    /// Whether the way to the end of a street has passed the limits before the
    /// street. The search stops there, so the street is not painted. The way
    /// can be the cheaper one even so, if it takes more time.
    fn beginsLate(self: *const Job, a: std.mem.Allocator, edge: graph.format.EdgeId, way: Way, control: core.Control) !bool {
        if (!self.ends(way)) return false;
        const own = try self.explorer.price_edge(&self.explorer, a, edge, control);
        const metres: f32 = @floatFromInt(self.view.edges[@backingInt(edge)].geom.len_m);
        return self.ends(way.plus(-own.cost, -own.secs, -metres));
    }

    /// Paint the streets that begin in a lowest cell.
    fn finish(self: *Job, worker: *Worker, task: Task, control: core.Control) !void {
        worker.scratch.reset();
        const group: u32 = for (self.groups, 0..) |one, i| {
            if (one.cell == task.cell) break @intCast(i);
        } else none;
        const ways, const before = try self.within(worker, task.cell, task.entries, group, control);
        const states = worker.inside.states.items;
        const a = worker.scratch.allocator();
        // The cheapest way to the end of every street.
        const First = struct { way: Way, origin: bool };
        var first: std.AutoHashMapUnmanaged(u32, First) = .empty;
        try first.ensureTotalCapacity(a, @intCast(states.len));
        for (states, ways) |state, way| {
            const slot = first.getOrPutAssumeCapacity(state.edge);
            if (!slot.found_existing or way.cost < slot.value_ptr.way.cost) slot.value_ptr.* = .{ .way = way, .origin = false };
        }
        // A street at the edge of the cell can have an origin that leads into
        // the next one, and is painted from there.
        for (self.starts) |start| {
            const slot = try first.getOrPut(a, start.state.edge);
            if (!slot.found_existing or start.way.cost <= slot.value_ptr.way.cost) slot.value_ptr.* = .{ .way = start.way, .origin = true };
        }
        var painter: isochrone.Rasterizer = .plain(self.view, a, &worker.grid.?, self.bounds, control);
        for (states, ways, before) |state, way, from| {
            if (from == none) continue;
            // An origin on the street has counted it as done, as in a search
            // without cells, even if the way comes round to its other end.
            const own = first.get(state.edge).?;
            if (own.origin and own.way.cost < way.cost) continue;
            const id: graph.format.EdgeId = @fromBackingInt(state.edge);
            const opposite = try self.view.oppEdge(id);
            // Who came the other way has painted the street already.
            if (first.get(@backingInt(opposite))) |other| {
                const earlier = other.way.cost < way.cost or (other.way.cost == way.cost and @backingInt(opposite) < state.edge);
                if (earlier and (other.origin or !try self.beginsLate(a, opposite, other.way, control))) continue;
            }
            _ = try painter.paint(.{
                .node = @fromBackingInt(self.view.edges[state.edge].head),
                .index = 0,
                .label = labelOf(way, state.edge),
                .previous = labelOf(ways[from], states[from].edge),
                .cut = .{},
                .time = .{},
            }, id, opposite, {}, {});
        }
    }
};

fn labelOf(way: Way, edge: u32) core.Label {
    return .{ .cost = way.cost, .secs = way.secs, .edge = edge, .dist_m = @intFromFloat(@max(0, way.metres) + 0.5) };
}

const testing = std.testing;

test "a helper that leaves passes its last task on" {
    const Waiter = struct {
        job: *Job,
        found: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            if (self.job.take() != null) self.found.store(true, .release);
        }
    };
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    // Only the queue is used.
    var job: Job = undefined;
    job.stopped = .init(false);
    job.mutex = .{};
    job.changed = .{};
    job.a = storage.allocator();
    job.tasks = .empty;
    job.failure = null;
    // The helper is at work on the only task.
    job.open = 1;
    var waiter: Waiter = .{ .job = &job };
    const thread = try std.Thread.spawn(.{}, Waiter.run, .{&waiter});
    defer thread.join();
    defer job.fail(error.Cancelled);
    io.sleepMs(20);
    try job.give(&.{.{ .level = 1, .cell = 0, .entries = &.{} }});
    job.leave();
    for (0..500) |_| {
        if (waiter.found.load(.acquire)) return;
        io.sleepMs(10);
    }
    return error.NobodyTookTheTask;
}
