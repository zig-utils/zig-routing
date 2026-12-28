//! Measure what the tables between cells could save an isochrone, and what
//! it takes to get the arrivals inside those cells back.
//!
//! bench-isochrone-cells <bundle>
const std = @import("std");
const routing = @import("routing");
const io = routing.infra.io;
const memory = routing.infra.arena;
const graph = routing.graph;
const accel = routing.accel;
const costing = routing.costing;
const kernels = routing.match.kernel;
const iso = routing.search.isochrone;
const overlay = accel.overlay;
const core = routing.search.search;
const View = graph.reader.View;
const Visit = routing.search.expand.Visit;
const Candidate = routing.search.endpoints.Candidate;

const places = 3;
const rounds = 5;
/// The minutes that an isochrone goes on past its last contour.
const padding = 10;

pub fn main(init: std.process.Init) !void {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.skip();
    const path = args.next() orelse return error.MissingBundle;
    if (args.next() != null) return error.TooManyArguments;
    const a = init.arena.allocator();
    const gpa = std.heap.smp_allocator;
    var bundle = try graph.reader.Bundle.open(path);
    defer bundle.close();
    const view = &bundle.view;
    const built = io.Timer.start();
    const topology = try overlay.build(a, gpa, view, &(view.contraction orelse return error.MissingContraction), .{}, .{});
    std.debug.print("| {d} nodes | {d} edges | cells built in {d:.0} ms |\n", .{ view.nodes.len, view.edges.len, ms(built.read()) });
    var warnings: std.ArrayList(costing.base.Warning) = .empty;
    try measure(costing.auto, kernels.Motor(costing.auto), a, gpa, view, &topology, try costing.auto.parse(a, .auto, .null, &warnings, .none), .motor, &.{ 10, 30, 60 });
    try measure(costing.pedestrian, kernels.Active(costing.pedestrian), a, gpa, view, &topology, try costing.pedestrian.parse(a, .null, &warnings, .none), .pedestrian, &.{ 15, 60 });
}

const Collector = struct {
    a: std.mem.Allocator,
    events: *std.ArrayList(Visit),

    pub fn observe(self: @This(), event: Visit) !void {
        try self.events.append(self.a, event);
    }
};

const Region = struct { inside: overlay.Inside, ways: []overlay.Way, starts: []const Start };
const Start = struct { at: u32, way: overlay.Way };

fn measure(comptime model: type, comptime Kernel: type, a: std.mem.Allocator, gpa: std.mem.Allocator, view: *const View, topology: *const overlay.Topology, options: model.Model.Options, mode: @FieldType(iso.Request, "mode"), minutes: []const f32) !void {
    const profile = try model.Model.canonicalize(options);
    const classes = view.classes orelse return error.MissingClasses;
    const compiled = try costing.compiled.compileInto(model.Model, profile, classes, try a.alloc(f32, classes.len), .none);
    var kernel: Kernel = undefined;
    if (@hasField(Kernel, "arena"))
        kernel = .{ .profile = &profile, .tables = &compiled, .arena = a, .control = .{} }
    else
        kernel = .{ .profile = &profile, .tables = &compiled };
    const partition = &topology.partition;
    const priced = io.Timer.start();
    var tables = try overlay.customise(gpa, topology, view, kernel, 4, .{});
    defer tables.deinit(gpa);
    std.debug.print("| {t} | tables priced in {d:.0} ms on 4 threads | {d} MB |\n", .{ mode, ms(priced.read()), tables.size() / 1_000_000 });
    const explorer: overlay.Explorer = .init(view, partition, &kernel);
    try whole(gpa, topology, &explorer, mode);

    var engine = try iso.Isochrone(Kernel).init(gpa, view);
    defer engine.deinit();
    var arena: memory.Arena = .init(gpa, .{ .cap_bytes = 4 << 30 });
    defer arena.deinit();
    var random = std.Random.DefaultPrng.init(262);
    const rng = random.random();
    std.debug.print("| {t} | minutes | labels | full ms | search ms | paint ms | skipped | recover ms | same cost | same time | largest gap |\n", .{mode});
    for (0..places) |_| {
        const seeds = try somewhere(a, view, &compiled, rng);
        for (minutes) |most| {
            var kept: std.heap.ArenaAllocator = .init(gpa);
            defer kept.deinit();
            const k = kept.allocator();
            const at = view.coordinates.?[view.edges[@backingInt(seeds[0].edge)].head].toOsmPoint();
            const query: iso.Request = .{
                .origins = &.{.{ .location = .init(at.lng, at.lat), .seed = .{ .edges = seeds } }},
                .contours = &.{.{ .metric = iso.time_metric, .value = most }},
                .mode = mode,
            };
            var events: std.ArrayList(Visit) = .empty;
            {
                const spot = arena.mark();
                defer arena.rewind(spot);
                _ = try engine.runTraversal(&arena, kernel, query, Collector{ .a = k, .events = &events }, .{});
            }
            var full: [rounds]u64 = undefined;
            var searched: [rounds]u64 = undefined;
            var painted: [rounds]u64 = undefined;
            for (&full, &searched, &painted) |*one, *two, *three| {
                const spot = arena.mark();
                defer arena.rewind(spot);
                var timer = io.Timer.start();
                _ = try engine.run(&arena, kernel, query, .{});
                one.* = timer.read();
                timer = .start();
                _ = try engine.runTraversal(&arena, kernel, query, {}, .{});
                two.* = timer.read();
                timer = .start();
                _ = try iso.rasterize(view, &arena, query, events.items, .{});
                three.* = timer.read();
            }

            const limit = (most + padding) * 60;
            var labels: std.AutoHashMapUnmanaged(u64, u32) = .empty;
            for (events.items, 0..) |event, i| {
                const slot = try labels.getOrPut(k, keyOf(event));
                if (!slot.found_existing) slot.value_ptr.* = @intCast(i);
            }
            // A cell counts as inside if every arrival in it is within the
            // limit, and if no origin lies in it.
            const reached = try k.alloc([]Reached, partition.levels());
            for (reached, 0..) |*cells, level| {
                cells.* = try k.alloc(Reached, partition.count(level));
                @memset(cells.*, .untouched);
            }
            for (events.items) |event| for (reached, 0..) |cells, level| {
                const cell = partition.up(partition.of_node[view.edges[event.label.edge].head], level);
                if (event.previous == null or event.label.secs > limit) cells[cell] = .open;
                if (cells[cell] == .untouched) cells[cell] = .inside;
            };
            var skipped: usize = 0;
            for (events.items) |event| {
                const edge = view.edges[event.label.edge];
                const to = partition.of_node[edge.head];
                const from = partition.of_node[view.edges[@backingInt(try view.oppEdge(@fromBackingInt(event.label.edge)))].head];
                for (reached, 0..) |cells, level| {
                    const cell = partition.up(to, level);
                    if (cells[cell] != .inside or partition.up(from, level) != cell) continue;
                    skipped += 1;
                    break;
                }
            }

            // The arrivals inside: search every lowest cell from its ports.
            var regions: std.ArrayList(Region) = .empty;
            var scratch: std.heap.ArenaAllocator = .init(gpa);
            defer scratch.deinit();
            for (reached[0], 0..) |state, cell| {
                if (state != .inside) continue;
                _ = scratch.reset(.retain_capacity);
                const ports = topology.borders[0].into(@intCast(cell));
                const roots = try k.alloc(routing.search.steps.State, ports.len);
                for (ports, roots) |port, *root| root.* = topology.ports[port];
                var region: Region = .{ .inside = .{}, .ways = undefined, .starts = undefined };
                try explorer.explore(k, scratch.allocator(), &region.inside, @intCast(cell), roots, .{});
                region.ways = try k.alloc(overlay.Way, region.inside.states.items.len);
                var starts: std.ArrayList(Start) = .empty;
                for (roots, 0..) |root, i| {
                    const label = events.items[labels.get(root.key()) orelse continue].label;
                    try starts.append(k, .{ .at = @intCast(i), .way = .{ .cost = label.cost, .secs = label.secs, .metres = @floatFromInt(label.dist_m) } });
                }
                region.starts = starts.items;
                try regions.append(k, region);
            }
            var recovered: [rounds]u64 = undefined;
            var pending: overlay.Pending.Queue = .initContext({});
            defer pending.deinit(gpa);
            for (&recovered) |*one| {
                const timer = io.Timer.start();
                for (regions.items) |*region| {
                    @memset(region.ways, .{});
                    for (region.starts) |start| {
                        region.ways[start.at] = start.way;
                        try pending.push(gpa, .{ .cost = start.way.cost, .at = start.at });
                    }
                    try region.inside.drive(gpa, &pending, region.ways, .{});
                }
                one.* = timer.read();
            }
            var inner: Same = .{};
            var dearer: usize = 0;
            var cheaper: usize = 0;
            var tied: usize = 0;
            var missing: usize = 0;
            var shown: usize = 0;
            for (regions.items) |*region| for (region.inside.states.items, region.ways, 0..) |state, way, index| {
                const label = events.items[labels.get(state.key()) orelse continue].label;
                if (!way.found()) {
                    missing += 1;
                    continue;
                }
                inner.add(way.cost, way.secs, label.cost, label.secs);
                const apart = way.cost - label.cost;
                if (@abs(apart) > 0.05 + label.cost * 2e-5) {
                    if (apart > 0) dearer += 1 else cheaper += 1;
                } else if (@abs(way.secs - label.secs) > 1) tied += 1;
                if (shown < 4 and (@abs(apart) > 0.05 + label.cost * 2e-5 or @abs(way.secs - label.secs) > 60)) {
                    shown += 1;
                    std.debug.print("state {any} way {any} flags {x}\n", .{ state, way, label.flags });
                    // Go back to the first arrival that the search has dearer.
                    var to: usize = index;
                    back: for (0..200) |_| {
                        const arrival = region.ways[to];
                        for (region.inside.states.items, region.ways, 0..) |other, from, one| {
                            if (!from.found()) continue;
                            for (region.inside.from(one)) |arc| {
                                if (arc.to != to or from.cost + (arc.turn.cost + arc.edge.cost) != arrival.cost) continue;
                                const place = labels.get(other.key());
                                const native: f32 = if (place) |spot| events.items[spot].label.cost else -1;
                                const same = @abs(native - from.cost) <= 0.05 + from.cost * 2e-5;
                                std.debug.print("   {any} -> {any} turn {d} edge {d} | table {d} search {d}\n", .{ other, region.inside.states.items[to], arc.turn.cost, arc.edge.cost, from.cost, native });
                                if (same) {
                                    const next = labels.get(region.inside.states.items[to].key());
                                    const target: core.Label = if (next) |spot| events.items[spot].label else .{};
                                    const before: ?core.Label = if (next) |spot| events.items[spot].previous else null;
                                    std.debug.print("   PART {any}\n   FROM {any} {any}\n   INTO {any} {any}\n   EDGE {any}\n   NEXT {any}\n", .{ events.items[place.?].label, view.edges[other.edge], (view.class(view.edges[other.edge].cls.class_id) catch unreachable).*, view.edges[region.inside.states.items[to].edge], (view.class(view.edges[region.inside.states.items[to].edge].cls.class_id) catch unreachable).*, target, before });
                                    break :back;
                                }
                                to = one;
                                continue :back;
                            }
                        }
                        break;
                    }
                }
            };
            std.debug.print("|   inside | {d} dearer | {d} cheaper | {d} same price, other time | {d} not found |\n", .{ dearer, cheaper, tied, missing });
            std.debug.print("| {t} | {d} | {d} | {d:.2} | {d:.2} | {d:.2} | {d:.1}% | {d:.2} | {d:.1}% | {d:.1}% | {d:.4} s |\n", .{
                mode,                 most,                             events.items.len,       ms(median(&full)),            ms(median(&searched)),
                ms(median(&painted)), share(skipped, events.items.len), ms(median(&recovered)), share(inner.cost, inner.all), share(inner.secs, inner.all),
                inner.gap,
            });

            // One step over a cell instead of the streets in it.
            for (reached, 0..) |cells, level| {
                var step: Same = .{};
                const border = &topology.borders[level];
                for (cells, 0..) |state, index| {
                    if (state != .inside) continue;
                    const cell: u32 = @intCast(index);
                    for (border.from(cell), 0..) |port, column| {
                        const label = events.items[labels.get(topology.ports[port].key()) orelse continue].label;
                        var best: overlay.Way = .{};
                        for (border.into(cell), 0..) |start, line| {
                            const first = events.items[labels.get(topology.ports[start].key()) orelse continue].label;
                            const row = tables.row(border, level, cell, line);
                            const cost = first.cost + row.cost[column];
                            if (cost < best.cost) best = .{ .cost = cost, .secs = first.secs + row.secs[column] };
                        }
                        if (best.found()) step.add(best.cost, best.secs, label.cost, label.secs);
                    }
                }
                if (step.all != 0) std.debug.print("|   level {d} | {d} arrivals over cells | same cost {d:.1}% | same time {d:.1}% | largest gap {d:.4} s |\n", .{ level, step.all, share(step.cost, step.all), share(step.secs, step.all), step.gap });
            }
        }
    }
}

const Reached = enum(u8) { untouched, inside, open };

/// How many arrivals agree to the last bit.
const Same = struct {
    all: usize = 0,
    cost: usize = 0,
    secs: usize = 0,
    gap: f32 = 0,

    fn add(self: *Same, cost: f32, secs: f32, other_cost: f32, other_secs: f32) void {
        self.all += 1;
        self.cost += @intFromBool(cost == other_cost);
        self.secs += @intFromBool(secs == other_secs);
        self.gap = @max(self.gap, @abs(secs - other_secs));
    }
};

/// What it takes to keep the steps inside every cell of the graph at hand.
fn whole(gpa: std.mem.Allocator, topology: *const overlay.Topology, explorer: *const overlay.Explorer, mode: @FieldType(iso.Request, "mode")) !void {
    var kept: std.heap.ArenaAllocator = .init(gpa);
    defer kept.deinit();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var inside: overlay.Inside = .{};
    var roots: std.ArrayList(routing.search.steps.State) = .empty;
    var states: u64 = 0;
    var arcs: u64 = 0;
    const timer = io.Timer.start();
    for (0..topology.partition.count(0)) |cell| {
        _ = scratch.reset(.retain_capacity);
        roots.clearRetainingCapacity();
        for (topology.borders[0].into(@intCast(cell))) |port| try roots.append(kept.allocator(), topology.ports[port]);
        try explorer.explore(kept.allocator(), scratch.allocator(), &inside, @intCast(cell), roots.items, .{});
        states += inside.states.items.len;
        arcs += inside.arcs.items.len;
    }
    const bytes = states * (@sizeOf(routing.search.steps.State) + @sizeOf(u32)) + arcs * @sizeOf(overlay.Inside.Arc);
    std.debug.print("| {t} | steps inside all cells: {d} states | {d} steps | {d} MB | {d:.0} ms on one thread |\n", .{ mode, states, arcs, bytes / 1_000_000, ms(timer.read()) });
}

fn keyOf(event: Visit) u64 {
    return key(event.label);
}

fn key(label: routing.search.search.Label) u64 {
    return routing.search.steps.State.reached(label).key();
}

fn share(part: usize, all: usize) f64 {
    return if (all == 0) 0 else 100 * @as(f64, @floatFromInt(part)) / @as(f64, @floatFromInt(all));
}

fn median(values: []u64) u64 {
    std.mem.sort(u64, values, {}, std.sort.asc(u64));
    return values[values.len / 2];
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

/// Both directions of a street that the costing may use.
fn somewhere(a: std.mem.Allocator, view: *const View, compiled: *const costing.compiled.Compiled, rng: std.Random) ![]const Candidate {
    for (0..1_000_000) |_| {
        const id = rng.uintLessThan(u32, @intCast(view.edges.len));
        const back = try view.oppEdge(@fromBackingInt(id));
        const edge = view.edges[id];
        if (edge.geom.len_m < 20 or !std.math.isFinite(compiled.class_factor[edge.cls.class_id]) or !std.math.isFinite(compiled.class_factor[view.edges[@backingInt(back)].cls.class_id])) continue;
        const one: Candidate = .{ .edge = @fromBackingInt(id), .fraction = 0.5, .score = 0, .begin_node = false, .end_node = false };
        const two: Candidate = .{ .edge = back, .fraction = 0.5, .score = 0, .begin_node = false, .end_node = false };
        return a.dupe(Candidate, &.{ one, two });
    }
    return error.NoStreets;
}
