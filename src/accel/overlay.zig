//! Tables between the borders of cells, exact with turns and restrictions.
//!
//! A port is an edge that enters a cell, with the restrictions that can be
//! under way on it. A table holds the cheapest way from every port into a
//! cell to every port out of it, inside that cell. A search can then cross a
//! cell in one step, and the sum is the price of a path in the graph. A
//! node-based hierarchy cannot do that, as it has no turns.
//!
//! Reference: Delling, Goldberg, Pajor and Werneck, Customizable Route Planning.
const std = @import("std");
const io = @import("../infra/io.zig");
const graph = @import("../graph/root.zig");
const compiled = @import("../costing/compiled.zig");
const link_length = @import("../costing/motor.zig").link_length;
const automaton = @import("../graph/restriction_automaton.zig");
const core = @import("../search/search.zig");
const steps = @import("../search/steps.zig");
const cch = @import("cch.zig");
const cells = @import("cells.zig");
const Cost = compiled.Cost;
const State = steps.State;
const View = graph.reader.View;

/// The ports of the cells of one level, by cell. A table has a row for each
/// port in and a column for each port out.
pub const Borders = struct {
    first_in: []const u32,
    in: []const u32,
    first_out: []const u32,
    out: []const u32,
    /// Where the table of each cell begins, counted over all levels.
    first_entry: []const u64,

    pub fn into(self: *const Borders, cell: u32) []const u32 {
        return self.in[self.first_in[cell]..self.first_in[cell + 1]];
    }

    pub fn from(self: *const Borders, cell: u32) []const u32 {
        return self.out[self.first_out[cell]..self.first_out[cell + 1]];
    }

    /// Where a port into the cell has its row.
    pub fn row(self: *const Borders, cell: u32, port: u32) usize {
        return std.sort.lowerBound(u32, self.into(cell), port, order);
    }

    /// Where a port out of the cell has its column.
    pub fn column(self: *const Borders, cell: u32, port: u32) usize {
        return std.sort.lowerBound(u32, self.from(cell), port, order);
    }
};

/// What all costings share.
pub const Topology = struct {
    partition: cells.Partition,
    /// By the cell that each port enters, then by edge.
    ports: []const State,
    enters: []const u32,
    leaves: []const u32,
    borders: []const Borders,

    /// Of the tables of all levels.
    pub fn entries(self: *const Topology) u64 {
        const highest = self.borders[self.borders.len - 1].first_entry;
        return highest[highest.len - 1];
    }
};

/// Which edges must stay inside a cell. A restriction on a connector can
/// belong to the edge before it, and what a turn from a short link costs
/// depends on the turn before.
const Connectors = struct {
    view: *const View,

    pub fn connects(self: Connectors, edge: usize) bool {
        const hot = &self.view.edges[edge];
        if (hot.geom.len_m > link_length) return false;
        const class = self.view.class(hot.cls.class_id) catch return false;
        return class.flags.internal or (hot.geom.len_m == 0 and class.flags.node_connector);
    }
};

/// The result lives in `a`, and `gpa` holds what is only needed on the way.
pub fn build(a: std.mem.Allocator, gpa: std.mem.Allocator, view: *const View, contraction: *const cch.View, options: cells.Options, control: core.Control) !Topology {
    const partition = try cells.build(a, gpa, contraction, view.first_edge, view.edges, Connectors{ .view = view }, options, control);
    const of = partition.of_node;
    const Found = struct {
        state: State,
        enters: u32,
        leaves: u32,

        fn lessThan(_: void, left: @This(), right: @This()) bool {
            if (left.enters != right.enters) return left.enters < right.enters;
            return left.state.key() < right.state.key();
        }
    };
    var found: std.ArrayList(Found) = .empty;
    defer found.deinit(gpa);
    for (0..view.nodes.len) |node| {
        if (node % 4096 == 0) try control.check();
        for (view.first_edge[node]..view.first_edge[node + 1]) |edge| {
            const enters = of[view.edges[edge].head];
            if (enters == of[node]) continue;
            try found.append(gpa, .{ .state = .{ .edge = @intCast(edge) }, .enters = enters, .leaves = of[node] });
        }
    }
    for (view.restriction_automaton orelse &.{}, 0..) |state, i| {
        if (i % 4096 == 0) try control.check();
        if (i < automaton.first_context or state.attr.reverse) continue;
        const enters = of[(try view.edge(@fromBackingInt(state.edge))).head];
        const leaves = of[(try view.edge(try view.oppEdge(@fromBackingInt(state.edge)))).head];
        if (enters != leaves) try found.append(gpa, .{ .state = .{ .edge = state.edge, .history = @intCast(i) }, .enters = enters, .leaves = leaves });
    }
    if (found.items.len >= cells.none) return error.GraphTooLarge;
    std.mem.sortUnstable(Found, found.items, {}, Found.lessThan);
    try control.check();

    const ports = try a.alloc(State, found.items.len);
    const enters = try a.alloc(u32, ports.len);
    const leaves = try a.alloc(u32, ports.len);
    for (found.items, ports, enters, leaves) |item, *port, *into, *out| {
        port.* = item.state;
        into.* = item.enters;
        out.* = item.leaves;
    }
    const borders = try a.alloc(Borders, partition.levels());
    const into = try gpa.dupe(u32, enters);
    defer gpa.free(into);
    const out = try gpa.dupe(u32, leaves);
    defer gpa.free(out);
    var entry: u64 = 0;
    for (borders, 0..) |*border, level| {
        try control.check();
        if (level != 0) {
            const parent = partition.above[level - 1].parent;
            for (into, out) |*one, *other| {
                one.* = parent[one.*];
                other.* = parent[other.*];
            }
        }
        const count = partition.count(level);
        const inward = try crossing(a, gpa, into, out, into, count);
        const outward = try crossing(a, gpa, into, out, out, count);
        const first = try a.alloc(u64, count + 1);
        first[0] = entry;
        for (0..count) |cell| {
            const rows: u64 = inward.first[cell + 1] - inward.first[cell];
            entry += rows * (outward.first[cell + 1] - outward.first[cell]);
            first[cell + 1] = entry;
        }
        border.* = .{ .first_in = inward.first, .in = inward.items, .first_out = outward.first, .out = outward.items, .first_entry = first };
    }
    return .{ .partition = partition, .ports = ports, .enters = enters, .leaves = leaves, .borders = borders };
}

/// The ports between two cells of a level, listed by `cell`.
fn crossing(a: std.mem.Allocator, gpa: std.mem.Allocator, into: []const u32, out: []const u32, cell: []const u32, count: usize) !cells.Lists {
    const first = try a.alloc(u32, count + 1);
    @memset(first, 0);
    for (into, out, cell) |one, other, at| {
        if (one != other) first[at + 1] += 1;
    }
    for (first[0..count], first[1..]) |before, *next| next.* += before;
    const items = try a.alloc(u32, first[count]);
    const place = try gpa.dupe(u32, first);
    defer gpa.free(place);
    for (into, out, cell, 0..) |one, other, at, port| {
        if (one == other) continue;
        items[place[at]] = @intCast(port);
        place[at] += 1;
    }
    return .{ .first = first, .items = items };
}

fn order(context: u32, item: u32) std.math.Order {
    return std.math.order(context, item);
}

/// The prices of one costing. The table of a cell has all of its costs, then
/// all times, then all lengths, so what a search reads lies together. An
/// entry without a way has an infinite cost.
pub const Tables = struct {
    prices: []const f32,
    source: union(enum) { memory: std.mem.Allocator, mapping: io.Mapping },

    /// Prices per entry.
    pub const width = 3;

    pub fn deinit(self: *Tables) void {
        switch (self.source) {
            .memory => |gpa| gpa.free(self.prices),
            .mapping => |mapping| mapping.unmap(),
        }
        self.* = undefined;
    }

    pub fn size(self: *const Tables) u64 {
        return std.mem.sliceAsBytes(self.prices).len;
    }

    pub fn of(self: *const Tables, borders: *const Borders, cell: u32) Table([]const f32) {
        return .of(self.prices, borders, cell);
    }

    pub fn row(self: *const Tables, borders: *const Borders, cell: u32, index: usize) Table([]const f32) {
        return .rowOf(self.prices, borders, cell, index);
    }
};

/// The prices of one cell, or one row of them.
pub fn Table(comptime Prices: type) type {
    return struct {
        cost: Prices,
        secs: Prices,
        metres: Prices,

        fn of(prices: Prices, borders: *const Borders, cell: u32) @This() {
            const begin: usize = @intCast(borders.first_entry[cell]);
            const count = @as(usize, @intCast(borders.first_entry[cell + 1])) - begin;
            const all = prices[begin * Tables.width ..][0 .. count * Tables.width];
            return .{ .cost = all[0..count], .secs = all[count..][0..count], .metres = all[count * 2 ..] };
        }

        pub fn rowOf(prices: Prices, borders: *const Borders, cell: u32, index: usize) @This() {
            const table = of(prices, borders, cell);
            const columns = borders.first_out[cell + 1] - borders.first_out[cell];
            const begin = index * columns;
            return .{ .cost = table.cost[begin..][0..columns], .secs = table.secs[begin..][0..columns], .metres = table.metres[begin..][0..columns] };
        }
    };
}

pub const Way = struct {
    cost: f32 = std.math.inf(f32),
    secs: f32 = 0,
    metres: f32 = 0,

    pub fn found(self: Way) bool {
        return self.cost != std.math.inf(f32);
    }

    pub inline fn plus(self: Way, cost: f32, secs: f32, metres: f32) Way {
        return .{ .cost = self.cost + cost, .secs = self.secs + secs, .metres = self.metres + metres };
    }
};

pub const Pending = struct {
    cost: f32,
    at: u32,

    fn before(_: void, left: Pending, right: Pending) std.math.Order {
        return std.math.order(left.cost, right.cost);
    }

    pub const Queue = std.PriorityQueue(Pending, void, before);
};

/// The steps inside one cell of the lowest level.
pub const Inside = struct {
    pub const Arc = struct { to: u32, turn: Cost, edge: Cost, metres: f32 };

    index: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    states: std.ArrayList(State) = .empty,
    /// The arcs of a state. One that has left the cell has none.
    first: std.ArrayList(u32) = .empty,
    arcs: std.ArrayList(Arc) = .empty,
    after: std.ArrayList(steps.Step) = .empty,

    /// Find every state that can follow the given ones. They get the first
    /// places, in their order. The same memory serves every cell.
    fn explore(self: *Inside, a: std.mem.Allocator, stepper: anytype, partition: *const cells.Partition, cell: u32, roots: []const State, control: core.Control) !void {
        self.index.clearRetainingCapacity();
        self.states.clearRetainingCapacity();
        self.first.clearRetainingCapacity();
        self.arcs.clearRetainingCapacity();
        for (roots) |root| _ = try self.place(a, root);
        var i: usize = 0;
        while (i < self.states.items.len) : (i += 1) {
            if (i % 256 == 0) try control.check();
            try self.first.append(a, @intCast(self.arcs.items.len));
            const state = self.states.items[i];
            if (partition.of_node[stepper.view.edges[state.edge].head] != cell) continue;
            self.after.clearRetainingCapacity();
            try stepper.after(a, state, &self.after);
            for (self.after.items) |step| {
                try self.arcs.append(a, .{ .to = try self.place(a, step.to), .turn = step.turn, .edge = step.edge, .metres = @floatFromInt(step.metres) });
            }
        }
        try self.first.append(a, @intCast(self.arcs.items.len));
    }

    noinline fn place(self: *Inside, a: std.mem.Allocator, state: State) !u32 {
        const slot = try self.index.getOrPut(a, state.key());
        if (!slot.found_existing) {
            slot.value_ptr.* = @intCast(self.states.items.len);
            try self.states.append(a, state);
        }
        return slot.value_ptr.*;
    }

    pub fn find(self: *const Inside, state: State) ?u32 {
        return self.index.get(state.key());
    }

    pub fn from(self: *const Inside, state: usize) []const Arc {
        return self.arcs.items[self.first.items[state]..self.first.items[state + 1]];
    }

    /// The cheapest way to every state from what `queue` starts with.
    /// `ways` holds the prices of those starts.
    pub fn drive(self: *const Inside, a: std.mem.Allocator, queue: *Pending.Queue, ways: []Way, control: core.Control) !void {
        var popped: usize = 0;
        while (queue.pop()) |top| {
            popped += 1;
            if (popped % 1024 == 0) try control.check();
            const way = ways[top.at];
            if (top.cost != way.cost) continue;
            for (self.from(top.at)) |arc| {
                const next = way.plus(arc.turn.cost + arc.edge.cost, arc.turn.secs + arc.edge.secs, arc.metres);
                if (next.cost >= ways[arc.to].cost) continue;
                ways[arc.to] = next;
                try queue.push(a, .{ .cost = next.cost, .at = arc.to });
            }
        }
    }
};

/// Looks at the streets of a cell for one costing. Only this is compiled for
/// every costing: what follows works on the prices that it finds. It is
/// called once per cell, so the pointer costs nothing.
pub const Explorer = struct {
    view: *const View,
    partition: *const cells.Partition,
    kernel: *const anyopaque,
    call: *const fn (self: *const Explorer, a: std.mem.Allocator, scratch: std.mem.Allocator, inside: *Inside, cell: u32, roots: []const State, control: core.Control) anyerror!void,
    price_edge: *const fn (self: *const Explorer, scratch: std.mem.Allocator, edge: graph.format.EdgeId, control: core.Control) anyerror!Cost,

    /// `kernel` points to the kernel, which has to outlive the explorer.
    pub fn init(view: *const View, partition: *const cells.Partition, kernel: anytype) Explorer {
        const K = std.meta.Child(@TypeOf(kernel));
        return .{
            .view = view,
            .partition = partition,
            .kernel = kernel,
            .call = struct {
                fn call(self: *const Explorer, a: std.mem.Allocator, scratch: std.mem.Allocator, inside: *Inside, cell: u32, roots: []const State, control: core.Control) anyerror!void {
                    var own: K = @as(*const K, @ptrCast(@alignCast(self.kernel))).*;
                    if (@hasField(K, "arena")) own.arena = scratch;
                    if (@hasField(K, "control")) own.control = control;
                    const stepper: steps.Stepper(K) = try .init(self.view, own, control);
                    return inside.explore(a, &stepper, self.partition, cell, roots, control);
                }
            }.call,
            .price_edge = struct {
                fn priceEdge(self: *const Explorer, scratch: std.mem.Allocator, edge: graph.format.EdgeId, control: core.Control) anyerror!Cost {
                    var own: K = @as(*const K, @ptrCast(@alignCast(self.kernel))).*;
                    if (@hasField(K, "arena")) own.arena = scratch;
                    if (@hasField(K, "control")) own.control = control;
                    return (try core.priceEdge(self.view, own, edge, try self.view.edge(edge), .forward, .{}, false)).cost;
                }
            }.priceEdge,
        };
    }

    /// What the kernel reads for the cell goes to `scratch`.
    pub fn explore(self: *const Explorer, a: std.mem.Allocator, scratch: std.mem.Allocator, inside: *Inside, cell: u32, roots: []const State, control: core.Control) !void {
        return self.call(self, a, scratch, inside, cell, roots, control);
    }
};

/// Price the tables of a costing, from the lowest level up. Memory for them
/// comes from `gpa`, which every thread uses.
pub fn customise(gpa: std.mem.Allocator, topology: *const Topology, view: *const View, kernel: anytype, threads: usize, control: core.Control) !Tables {
    const prices = try gpa.alloc(f32, priceCount(topology));
    errdefer gpa.free(prices);
    try fill(gpa, topology, view, kernel, threads, prices, control);
    return .{ .prices = prices, .source = .{ .memory = gpa } };
}

/// How many prices the tables of a costing have.
pub fn priceCount(topology: *const Topology) usize {
    return @intCast(topology.entries() * Tables.width);
}

/// The same into memory of the caller.
pub fn fill(gpa: std.mem.Allocator, topology: *const Topology, view: *const View, kernel: anytype, threads: usize, prices: []f32, control: core.Control) !void {
    return price(gpa, topology, .init(view, &topology.partition, &kernel), threads, prices, null, control);
}

/// The memory that pricing needs besides the tables.
pub fn scratchBytes(topology: *const Topology, threads: usize) u64 {
    return @as(u64, topology.ports.len) * @sizeOf(Way) * std.math.clamp(threads, 1, Job.most);
}

/// Price the tables again that a change of these edges can reach. The rest
/// keep their prices, and nobody may read `prices` meanwhile. After an
/// error they are not fit for use.
pub fn update(gpa: std.mem.Allocator, topology: *const Topology, view: *const View, kernel: anytype, threads: usize, prices: []f32, edges: []const u32, control: core.Control) !void {
    const partition = &topology.partition;
    const stale = try gpa.alloc([]bool, partition.levels());
    defer gpa.free(stale);
    var held: usize = 0;
    defer for (stale[0..held]) |one| gpa.free(one);
    while (held < stale.len) : (held += 1) {
        stale[held] = try gpa.alloc(bool, partition.count(held));
        @memset(stale[held], false);
    }
    for (edges, 0..) |edge, i| {
        if (i % 4096 == 0) try control.check();
        // An edge is priced in the cell that it begins in, and the turns off
        // it in the cell that it ends in.
        const id: graph.format.EdgeId = @fromBackingInt(edge);
        for ([_]u32{ (try view.edge(id)).head, (try view.edge(try view.oppEdge(id))).head }) |node| {
            var cell = partition.of_node[node];
            for (stale, 0..) |one, level| {
                if (level != 0) cell = partition.above[level - 1].parent[cell];
                one[cell] = true;
            }
        }
    }
    return price(gpa, topology, .init(view, partition, &kernel), threads, prices, stale, control);
}

fn price(gpa: std.mem.Allocator, topology: *const Topology, explorer: Explorer, threads: usize, prices: []f32, stale: ?[]const []const bool, control: core.Control) !void {
    const workers = std.math.clamp(threads, 1, Job.most);
    for (0..topology.borders.len) |level| {
        var job: Job = .{ .gpa = gpa, .topology = topology, .explorer = explorer, .prices = prices, .level = level, .stale = if (stale) |all| all[level] else null, .deadline = control.deadline, .outer = control.cancel };
        {
            var spawned: [Job.most - 1]std.Thread = undefined;
            var started: usize = 0;
            defer for (spawned[0..started]) |thread| thread.join();
            while (started + 1 < workers) : (started += 1) {
                // With fewer threads the others take more of the work.
                spawned[started] = std.Thread.spawn(.{}, Job.work, .{&job}) catch break;
            }
            job.work();
        }
        if (job.failure) |err| return err;
        try control.check();
    }
}

const Job = struct {
    const most = 64;

    gpa: std.mem.Allocator,
    topology: *const Topology,
    explorer: Explorer,
    prices: []f32,
    level: usize,
    /// The cells to price, or all.
    stale: ?[]const bool,
    deadline: @FieldType(core.Control, "deadline"),
    outer: ?*const std.atomic.Value(bool),
    next: std.atomic.Value(usize) = .init(0),
    stopped: std.atomic.Value(bool) = .init(false),
    /// Written by the thread that sets `stopped` first.
    failure: ?anyerror = null,

    fn work(self: *Job) void {
        self.run() catch |err| {
            if (self.stopped.swap(true, .acq_rel)) return;
            self.failure = err;
        };
    }

    fn run(self: *Job) !void {
        // What a kernel reads for one cell goes when the next begins.
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        var kept: std.heap.ArenaAllocator = .init(self.gpa);
        defer kept.deinit();
        const a = kept.allocator();
        const control: core.Control = .{ .deadline = self.deadline, .cancel = &self.stopped };
        const partition = &self.topology.partition;
        var inside: Inside = .{};
        var queue: Pending.Queue = .initContext({});
        var roots: std.ArrayList(State) = .empty;
        var places: std.ArrayList(u32) = .empty;
        var ways: std.ArrayList(Way) = .empty;
        if (self.level != 0) {
            try ways.resize(a, self.topology.ports.len);
            @memset(ways.items, .{});
        }
        const border = &self.topology.borders[self.level];
        while (true) {
            const i = self.next.fetchAdd(1, .monotonic);
            if (i >= partition.count(self.level)) return;
            if (self.stale) |stale| if (!stale[i]) continue;
            if (self.outer) |flag| if (flag.load(.monotonic)) return error.Cancelled;
            try control.check();
            _ = arena.reset(.retain_capacity);
            const cell: u32 = @intCast(i);
            if (self.level != 0) {
                for (border.into(cell), 0..) |port, index| try self.cross(a, border, cell, port, index, ways.items, &places, &queue);
                continue;
            }
            roots.clearRetainingCapacity();
            for (border.into(cell)) |port| try roots.append(a, self.topology.ports[port]);
            try self.explorer.explore(a, arena.allocator(), &inside, cell, roots.items, control);
            places.clearRetainingCapacity();
            for (border.from(cell)) |port| try places.append(a, inside.find(self.topology.ports[port]) orelse cells.none);
            try ways.resize(a, inside.states.items.len);
            for (roots.items, 0..) |_, index| {
                @memset(ways.items, .{});
                ways.items[index] = .{ .cost = 0 };
                try queue.push(a, .{ .cost = 0, .at = @intCast(index) });
                try inside.drive(a, &queue, ways.items, control);
                const row: Table([]f32) = .rowOf(self.prices, border, cell, index);
                for (places.items, row.cost, row.secs, row.metres) |place, *cost, *secs, *metres| {
                    const way: Way = if (place == cells.none) .{} else ways.items[place];
                    cost.* = way.cost;
                    secs.* = way.secs;
                    metres.* = way.metres;
                }
            }
        }
    }

    /// One row of a higher cell, over the tables of the cells in it.
    fn cross(self: *Job, a: std.mem.Allocator, border: *const Borders, cell: u32, start: u32, index: usize, ways: []Way, touched: *std.ArrayList(u32), queue: *Pending.Queue) !void {
        const topology = self.topology;
        const below = &topology.borders[self.level - 1];
        touched.clearRetainingCapacity();
        ways[start] = .{ .cost = 0 };
        try touched.append(a, start);
        try queue.push(a, .{ .cost = 0, .at = start });
        while (queue.pop()) |top| {
            const way = ways[top.at];
            if (top.cost != way.cost) continue;
            const child = topology.partition.up(topology.enters[top.at], self.level - 1);
            if (topology.partition.above[self.level - 1].parent[child] != cell) continue;
            const row: Table([]f32) = .rowOf(self.prices, below, child, below.row(child, top.at));
            for (below.from(child), row.cost, row.secs, row.metres) |port, cost, secs, metres| {
                const next = way.plus(cost, secs, metres);
                // An entry without a way is never cheaper.
                if (next.cost >= ways[port].cost) continue;
                if (!ways[port].found()) try touched.append(a, port);
                ways[port] = next;
                try queue.push(a, .{ .cost = next.cost, .at = port });
            }
        }
        const row: Table([]f32) = .rowOf(self.prices, border, cell, index);
        for (border.from(cell), row.cost, row.secs, row.metres) |port, *cost, *secs, *metres| {
            cost.* = ways[port].cost;
            secs.* = ways[port].secs;
            metres.* = ways[port].metres;
        }
        for (touched.items) |port| ways[port] = .{};
    }
};
