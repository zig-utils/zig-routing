//! Guides the exact search with potentials over the contraction hierarchy.
const std = @import("std");
const graph = @import("../graph/root.zig");
const memory = @import("../infra/arena.zig");
const compiled = @import("../costing/compiled.zig");
const search = @import("../search/search.zig");
const endpoints = @import("../search/endpoints.zig");
const cch = @import("cch.zig");
const fading = @import("fading.zig");
const metric = @import("metric.zig");
const kept = @import("kept.zig");
const metric_file = @import("metric_file.zig");
const near = @import("near.zig");
const potential = @import("potential.zig");
const vias = @import("vias.zig");
const EdgeId = graph.format.EdgeId;
const NodeId = graph.format.NodeId;

pub const Weights = struct {
    topology: *const cch.View,
    view: metric_file.View,
    /// One for the metric of the same prices. Another metric is a bound once
    /// it is scaled by `boundShare`.
    share: f64 = 1,
};

pub const Settings = struct {
    /// The fastest speeds the metric has to allow for.
    speeds: graph.speed.Ceiling = .untimed,
    /// Add what the turns around an edge cost at least to its weight.
    fold_turns: bool = true,
};

/// Enough for the private streets around most doors. In Danish cities larger
/// ones saved too few labels to pay for themselves.
pub const default_reach = 256;

/// A share says no more than this, however much dearer the asked options are.
const greatest_share = 1024;

/// How much of what the known options charge the asked ones pay at least for
/// every edge and every turn. Zero if they may use a road, a node or a way
/// back that the known options' metric leaves out.
pub fn boundShare(view: *const graph.reader.View, asked: anytype, known: @TypeOf(asked), settings: [2]Settings) f64 {
    const classes = view.classes orelse return 0;
    const prices = [2]*const compiled.Compiled{ asked.tables, known.tables };
    if (!std.meta.eql(settings[0], settings[1]) or prices[0].class_factor.len != classes.len or prices[1].class_factor.len != classes.len) return 0;
    if (asked.profile.may_allow_edges and !known.profile.may_allow_edges) return 0;
    const masks = [2]u16{ prices[0].node_access_mask, prices[1].node_access_mask };
    if (masks[1] != 0 and (masks[0] == 0 or masks[0] & ~masks[1] != 0)) return 0;
    if (@hasField(@TypeOf(asked), "traffic")) {
        const forecasts = [2]u64{ forecastHash(asked), forecastHash(known) };
        if (forecasts[0] != forecasts[1]) return 0;
    }
    for (prices[0].class_factor, prices[1].class_factor) |first, second| {
        if (first != std.math.inf(f32) and second == std.math.inf(f32)) return 0;
    }
    const Model = @TypeOf(asked).Model;
    const turns = settings[0].fold_turns and view.headings != null;
    // The prices are f32 products and sums with a few roundings each.
    const rounding = 1 - 0x1p-18;
    const share = @min(greatest_share, Model.Kernel.boundShare(asked.profile, known.profile, prices, classes, turns) * rounding);
    // One is for the asked options themselves.
    return if (share == 1) rounding else share;
}

fn forecastHash(kernel: anytype) u64 {
    return if (kernel.traffic.forecasts) |forecasts| forecasts.payload_hash else 0;
}

/// What the turns at the last few nodes cost at least. All edges around a node
/// share them, so whoever prices one edge after another keeps one of these.
pub const Recent = struct {
    /// Nodes with more edges are rare enough to be worked out every time.
    const most_edges = 6;

    const Corner = struct {
        node: u32 = std.math.maxInt(u32),
        /// By edge that leaves the node, see `Bounds.turnBound`.
        on: [most_edges]compiled.Tick = undefined,
        /// By the way back of the edge that leads there, see
        /// `Bounds.exitBound`.
        off: [most_edges]compiled.Tick = undefined,
    };

    corners: [2048]Corner = @splat(.{}),
};

/// Lower bounds of a kernel's prices, for `metric.customise`. Several threads
/// may share one.
pub fn Bounds(comptime K: type) type {
    return struct {
        const Self = @This();

        view: *const graph.reader.View,
        kernel: K,
        settings: Settings = .{},

        pub fn lowerBound(self: Self, edge: u32) compiled.Tick {
            const id: EdgeId = @fromBackingInt(edge);
            const ticks = self.edgeBound(id);
            if (ticks == compiled.forbidden_tick or !self.leadsThrough(id)) return compiled.forbidden_tick;
            // Forbidden is the greatest tick, so it stays forbidden.
            return ticks +| self.turnBound(id) +| self.exitBound(id);
        }

        /// The same as `lowerBound`, for one edge after another.
        pub fn lowerBoundNear(self: Self, recent: *Recent, edge: u32) compiled.Tick {
            if (!self.settings.fold_turns or self.view.headings == null) return self.lowerBound(edge);
            const id: EdgeId = @fromBackingInt(edge);
            const ticks = self.edgeBound(id);
            if (ticks == compiled.forbidden_tick or !self.leadsThrough(id)) return compiled.forbidden_tick;
            const turns = self.turnsAround(recent, id) catch return ticks +| self.turnBound(id) +| self.exitBound(id);
            return ticks +| turns[0] +| turns[1];
        }

        fn turnsAround(self: Self, recent: *Recent, id: EdgeId) ![2]compiled.Tick {
            const inner = try self.view.oppEdge(id);
            const tail: NodeId = @fromBackingInt((try self.view.edge(inner)).head);
            const head: NodeId = @fromBackingInt((try self.view.edge(id)).head);
            const on = (try self.corner(recent, tail)).on[@backingInt(id) - (try self.view.outEdgeRange(tail)).first];
            const off = (try self.corner(recent, head)).off[@backingInt(inner) - (try self.view.outEdgeRange(head)).first];
            return .{ on, off };
        }

        fn corner(self: Self, recent: *Recent, at: NodeId) !*const Recent.Corner {
            const slot = &recent.corners[@backingInt(at) % recent.corners.len];
            if (slot.node == @backingInt(at)) return slot;
            const view = self.view;
            const node = try view.node(at);
            const range = try view.outEdgeRange(at);
            const count = range.count();
            if (count > Recent.most_edges) return error.TooManyEdges;
            slot.* = .{};
            var allowed: [Recent.most_edges][2]bool = undefined;
            for (allowed[0..count], 0..) |*ways, i| {
                const out: EdgeId = @fromBackingInt(range.first + @as(u32, @intCast(i)));
                for (ways, [_]EdgeId{ out, try view.oppEdge(out) }) |*way, edge| way.* = self.kernel.tables.allowed(.{ .hot = try view.edge(edge) });
            }
            var turns: [Recent.most_edges][Recent.most_edges]?compiled.Tick = undefined;
            const on = slot.on[0..count];
            @memset(on, compiled.forbidden_tick);
            for (turns[0..count], allowed[0..count], 0..) |*row, from, i| {
                const incoming = try view.oppEdge(@fromBackingInt(range.first + @as(u32, @intCast(i))));
                for (row[0..count], allowed[0..count], on, 0..) |*turn, to, *least, j| {
                    turn.* = if (from[1] and to[0]) try self.turnTicks(at, node, range, incoming, @fromBackingInt(range.first + @as(u32, @intCast(j)))) else null;
                    if (turn.*) |ticks| least.* = @min(least.*, ticks);
                }
            }
            if (self.kernel.profile.may_allow_edges) {
                for (on) |*least| if (least.* == compiled.forbidden_tick) {
                    least.* = 0;
                };
            }
            for (turns[0..count], slot.off[0..count]) |row, *off| {
                var least: compiled.Tick = compiled.forbidden_tick;
                for (row[0..count], on) |turn, counted| least = @min(least, (turn orelse continue) -| counted);
                off.* = if (least == compiled.forbidden_tick) 0 else least;
            }
            slot.node = @backingInt(at);
            return slot;
        }

        /// Whether a route may lead over this edge to somewhere else. At a
        /// bollard or a closed gate it can only turn back, so an edge that
        /// touches one leads nowhere that the route has not been before.
        /// `Aimed.estimateOn` and `seed` know the way back.
        pub fn leadsThrough(self: Self, id: EdgeId) bool {
            const inner = self.view.oppEdge(id) catch return true;
            for ([_]EdgeId{ id, inner }) |towards| {
                const edge = self.view.edge(towards) catch return true;
                const node = self.view.node(@fromBackingInt(edge.head)) catch return true;
                if (!self.kernel.tables.allowedNode(node)) return false;
            }
            return true;
        }

        /// An edge that cannot be read is free, which is always a bound.
        pub fn edgeBound(self: Self, id: EdgeId) compiled.Tick {
            return self.kernel.edgeLowerBound(self.view, id, self.settings.speeds) catch 0;
        }

        /// The cheapest way onto an edge from another one. Forbidden if there
        /// is none, as a route can then only start there.
        pub fn turnBound(self: Self, id: EdgeId) compiled.Tick {
            // Without stored headings a turn reads both shapes from disk.
            if (!self.settings.fold_turns or self.view.headings == null) return 0;
            return self.cheapestTurn(id) catch 0;
        }

        fn cheapestTurn(self: Self, id: EdgeId) !compiled.Tick {
            const view = self.view;
            const at: NodeId = @fromBackingInt((try view.edge(try view.oppEdge(id))).head);
            const node = try view.node(at);
            const range = try view.outEdgeRange(at);
            var least: compiled.Tick = compiled.forbidden_tick;
            for (range.first..range.end) |back| {
                const incoming = try view.oppEdge(@fromBackingInt(@as(u32, @intCast(back))));
                if (!self.kernel.tables.allowed(.{ .hot = try view.edge(incoming) })) continue;
                least = @min(least, try self.turnTicks(at, node, range, incoming, id) orelse continue);
                if (least == 0) return 0;
            }
            if (least != compiled.forbidden_tick) return least;
            // A request may open single edges that the tables forbid.
            return if (self.kernel.profile.may_allow_edges) 0 else compiled.forbidden_tick;
        }

        /// What the cheapest way off an edge costs beyond `turnBound` of the
        /// edge it leads to. A turn pays at least both: this for the edge
        /// before it, and `turnBound` for the one behind it.
        pub fn exitBound(self: Self, id: EdgeId) compiled.Tick {
            return self.cheapestExit(id, true);
        }

        /// The cheapest way off an edge. Zero if there is none, as a route
        /// can then only end there. `beyond` leaves out what the edges behind
        /// already count.
        fn cheapestExit(self: Self, id: EdgeId, beyond: bool) compiled.Tick {
            if (!self.settings.fold_turns or self.view.headings == null) return 0;
            const least = self.leastExit(id, beyond) catch return 0;
            return if (least == compiled.forbidden_tick) 0 else least;
        }

        fn leastExit(self: Self, id: EdgeId, beyond: bool) !compiled.Tick {
            const view = self.view;
            const at: NodeId = @fromBackingInt((try view.edge(id)).head);
            const node = try view.node(at);
            const range = try view.outEdgeRange(at);
            // Most edges have a free way off. That is found out before the
            // ways onto the next edges are looked at.
            var turns: [16]?compiled.Tick = undefined;
            if (range.count() > turns.len) return 0;
            for (range.first..range.end, turns[0..range.count()]) |index, *turn| {
                const next: EdgeId = @fromBackingInt(@as(u32, @intCast(index)));
                const allowed = self.kernel.tables.allowed(.{ .hot = try view.edge(next) });
                turn.* = if (allowed) try self.turnTicks(at, node, range, id, next) else null;
                if (turn.* == 0) return 0;
            }
            var least: compiled.Tick = compiled.forbidden_tick;
            for (range.first..range.end, turns[0..range.count()]) |index, turn| {
                const price = turn orelse continue;
                const counted = if (beyond) self.turnBound(@fromBackingInt(@as(u32, @intCast(index)))) else 0;
                if (counted == compiled.forbidden_tick) continue;
                least = @min(least, price -| counted);
                if (least == 0) return 0;
            }
            return least;
        }

        /// The least price of a turn, or null if no route may take it.
        pub fn turnTicks(self: Self, at: NodeId, node: *const graph.format.NodeHot, range: graph.reader.View.EdgeRange, incoming: EdgeId, outgoing: EdgeId) !?compiled.Tick {
            const view = self.view;
            const from = try view.edge(incoming);
            const to = try view.edge(outgoing);
            const back = from.cls.opp_local == to.cls.local;
            if (!self.kernel.tables.allowedNode(node)) {
                if (!back) return null;
            } else if (back and !try self.turnsBack(from, range.count())) return null;
            const row = try view.turnRowAt(node, range.count(), from.cls.opp_local);
            const outgoing_class = try view.class(to.cls.class_id);
            var least = std.math.inf(f64);
            // A measured speed on the edge before changes the penalty. So
            // does a limit there that lets in only destinations at the time
            // of the trip, if the next edge always lets in only them.
            const enters = outgoing_class.flags.destination_only or outgoing_class.flags.destination_only_hgv;
            for ([_]bool{ false, true }) |measured| for ([_]bool{ false, true }) |inside| {
                if (inside and !(enters and from.cls.cold_checks != 0)) continue;
                const cost = try self.kernel.turnCost(view, .{
                    .node = at,
                    .incoming = incoming,
                    .incoming_edge = from,
                    .outgoing = outgoing,
                    .outgoing_edge = to,
                    .row = row[to.cls.local],
                    .measured_speed = measured,
                    .incoming_access = .{ .destination_only = inside },
                    .node_record = node,
                    .edge_range = range,
                    .outgoing_class = outgoing_class,
                }, .{}, .forward);
                least = @min(least, cost.cost);
            };
            if (least == std.math.inf(f64)) return null;
            return compiled.floorTicks(@max(0, least));
        }

        /// The node that the search has to pass before the last edge.
        pub fn front(self: Self, edge: EdgeId, direction: search.Direction) !u32 {
            const inner = if (direction == .forward) try self.view.oppEdge(edge) else edge;
            return (try self.view.edge(inner)).head;
        }

        /// Whether a route may leave a node on the street it came by. Every
        /// kernel allows that at dead ends only, and a street never charges
        /// for the way onto itself, so counting it elsewhere would hide what
        /// every other way in has to pay.
        fn turnsBack(self: Self, incoming: *const graph.format.EdgeHot, degree: usize) !bool {
            if (degree == 1 or self.kernel.profile.may_allow_edges or self.view.classes == null) return true;
            return (try self.view.class(incoming.cls.class_id)).flags.dead_end;
        }

        /// Where the search ends, priced from the node before the last edge
        /// to the end of the route, without the turn into that edge.
        fn end(self: Self, candidate: endpoints.Candidate, direction: search.Direction) !?near.End {
            const whole = self.edgeBound(candidate.edge);
            if (whole == compiled.forbidden_tick) return null;
            const share: f64 = if (direction == .forward) candidate.fraction else 1 - candidate.fraction;
            const ticks = compiled.floorTicks(compiled.costUnits(whole) * share) +| compiled.floorTicks(candidate.score);
            return .{ .edge = candidate.edge, .ticks = ticks -| (metric.slack_ticks + metric.addition_ticks) };
        }

        /// Where the hierarchy meets the last stretch of a route, which
        /// starts with `last.edge` and costs `last.ticks`. `own` as in
        /// `near.explore`.
        pub fn seed(self: Self, last: near.End, direction: search.Direction, own: bool) !?potential.Seed {
            var edge = last.edge;
            var ticks = last.ticks +| (self.turnInto(edge, direction, own) orelse return null);
            if (try self.wayBack(edge, direction)) |back| {
                const whole = self.edgeBound(back);
                if (whole == compiled.forbidden_tick) return null;
                edge = back;
                ticks +|= (whole -| metric.slack_ticks) +| (self.turnInto(edge, direction, own) orelse return null);
                // Nobody comes onto a street between two closed gates.
                if (try self.wayBack(edge, direction) != null) return null;
            }
            return .{ .node = try self.front(edge, direction), .ticks = @intCast(@min(ticks, metric.greatest)) };
        }

        /// The search pays for the turn into an edge on the way to it, but a
        /// search against the traffic pays when it leaves the edge.
        fn turnInto(self: Self, edge: EdgeId, direction: search.Direction, own: bool) ?compiled.Tick {
            const turn = if (direction == .forward and own) self.turnBound(edge) else 0;
            return if (turn == compiled.forbidden_tick) null else turn;
        }

        /// The only edge by which the search can come to the node in front of
        /// this one, if that is a closed gate.
        fn wayBack(self: Self, edge: EdgeId, direction: search.Direction) !?EdgeId {
            const node = try self.view.node(@fromBackingInt(try self.front(edge, direction)));
            return if (self.kernel.tables.allowedNode(node)) null else try self.view.oppEdge(edge);
        }
    };
}

/// The bound without a metric: the straight line to the nearest place where
/// the search may end, at the least price of a metre.
const Straight = struct {
    /// Every destination lies within `radius` metres of the first one.
    line: ?search.L2 = null,
    radius: f64 = 0,

    fn init(view: *const graph.reader.View, seeds: []const potential.Seed, cost_per_metre: f32) !Straight {
        if (seeds.len == 0 or view.coordinates == null) return .{};
        const first: NodeId = @fromBackingInt(seeds[0].node);
        const centre = (try view.coordinate(first)).toPoint();
        var radius: f64 = 0;
        for (seeds[1..]) |seed| {
            const other = (try view.coordinate(@fromBackingInt(seed.node))).toPoint();
            radius = @max(radius, centre.distance(other));
        }
        return .{ .line = try .init(view, first, cost_per_metre), .radius = radius };
    }

    fn estimateAt(self: Straight, node: NodeId, cost: f32) f32 {
        const line = self.line orelse return 0;
        const spare = self.radius * line.cost_per_metre;
        return search.roundedDown(@max(0, line.estimateAt(node, cost) - spare) * (1 - 0x1p-20));
    }

    /// Whether the line gets no shorter over a step than the step costs. The
    /// allowance for rounding depends on the size of the bound and not on the
    /// step, so the bound is taken without it. `known` are prices to the end
    /// from either side of the step, where they are known.
    fn consistent(self: Straight, from: NodeId, next: ?NodeId, known: [2]?near.Known, cost: f64, floor: f32) bool {
        const line = self.line orelse return true;
        const before = self.nearest(line, from, known[0]);
        const after = if (next) |node| self.nearest(line, node, known[1]) else 0;
        return (before - after) * floor <= cost * (1 + 0x1p-20) + before * 0x1p-40;
    }

    fn nearest(self: Straight, line: search.L2, node: NodeId, known: ?near.Known) f64 {
        const ahead = self.exactly(line, node);
        return if (known) |price| @min(ahead, compiled.costUnits(price.ticks)) else ahead;
    }

    fn exactly(self: Straight, line: search.L2, node: NodeId) f64 {
        return @max(0, line.metresFrom(node) - self.radius) * line.cost_per_metre;
    }
};

const nowhere: Straight = .{};
const no_prices: near.Prices = .empty;

/// Ways over single nodes, and which candidates their ends are.
pub const Between = struct {
    vias: vias.Vias,
    starts: []const u32,
    goals: []const u32,
};

/// Where guides are kept, and for which prices.
pub const Source = struct {
    cache: *kept.Cache,
    /// See `kept.Key`.
    options: [2]compiled.MetricKey,
};

/// Potentials for one route after another. The memory of the last one is
/// taken back when the next is aimed, so nothing else may stay in `arena`.
/// Without a hierarchy or a metric the straight line is the bound, which
/// makes the search slower and the routes no different.
pub fn Guide(comptime K: type) type {
    return struct {
        const Self = @This();

        arena: *memory.Arena,
        start: memory.Arena.Mark,
        metric: ?Weights,
        bounds: Bounds(K),
        /// How many edges around the ends are priced exactly.
        reach: usize = default_reach,
        straight: Straight = .{},
        current: potential.Potential = undefined,
        prices: near.Prices = .empty,
        /// Set to use the guides that others filled in. Then `deinit` has to
        /// be called.
        source: ?Source = null,
        held: ?*kept.Slot = null,
        /// Set for trips among live speeds, with their greatest cost. Then
        /// `metric` is the one for any time. Only for forward searches.
        windows: ?fading.Windows = null,
        faded: fading.Fading = undefined,
        /// The metric may ask for too much, so the route is only a good one.
        guess: bool = false,

        /// The potential the search core runs with.
        pub const Aimed = struct {
            estimator: ?potential.Estimator,
            straight: *const Straight,
            bounds: *const Bounds(K),
            direction: search.Direction,
            prices: *const near.Prices,
            faded: ?*fading.Fading = null,
            guess: bool = false,

            pub fn estimate(self: Aimed, node: NodeId) f32 {
                return self.estimateAt(node, 0);
            }

            pub fn estimateAt(self: Aimed, node: NodeId, cost: f32) f32 {
                const estimator = self.estimator orelse return self.straight.estimateAt(node, cost);
                if (self.faded) |faded| {
                    const ticks = faded.get(@backingInt(node)) catch return 0;
                    if (ticks == metric.no_path) return std.math.inf(f32);
                    return search.roundedDown(metric.remaining(compiled.costUnits(ticks), cost, metric.exact_cost));
                }
                return estimator.estimateAt(node, cost);
            }

            /// The bound for a route that has just travelled `edge` to `node`.
            pub fn estimateOn(self: Aimed, edge: EdgeId, node: NodeId, cost: f32) f32 {
                const ahead = self.estimateBehind(edge, node, cost);
                const faded = self.faded orelse return ahead;
                // Bounds behind the limit mean nothing.
                return if (@as(f64, cost) + ahead > faded.windows.limit) std.math.inf(f32) else ahead;
            }

            fn estimateBehind(self: Aimed, edge: EdgeId, node: NodeId, cost: f32) f32 {
                const known = self.prices.get(@backingInt(edge));
                const exact = if (known) |price| self.priced(price, cost) else std.math.inf(f32);
                if (known) |price| if (price.settled) return exact;
                const ahead = self.estimateAt(node, cost);
                return @min(exact, if (ahead == std.math.inf(f32)) self.estimateBack(edge, node, cost) else ahead);
            }

            /// The hierarchy knows no way from a closed gate. The route can
            /// turn there, and what the way back costs is left out here.
            fn estimateBack(self: Aimed, edge: EdgeId, node: NodeId, cost: f32) f32 {
                const view = self.bounds.view;
                if (self.bounds.kernel.tables.allowedNode(view.node(node) catch return 0)) return std.math.inf(f32);
                const back = view.oppEdge(edge) catch return 0;
                const known = self.prices.get(@backingInt(back));
                const exact = if (known) |price| self.priced(price, cost) else std.math.inf(f32);
                if (known) |price| if (price.settled) return exact;
                const inner = if (self.direction == .forward) back else edge;
                return @min(exact, self.estimateAt(@fromBackingInt((view.edge(inner) catch return 0).head), cost));
            }

            fn priced(self: Aimed, price: near.Known, cost: f32) f32 {
                // One limit for both bounds keeps them comparable.
                const limit = if (self.estimator) |estimator| estimator.exact_cost else metric.exact_cost;
                return search.roundedDown(metric.remaining(compiled.costUnits(price.ticks), cost, limit));
            }

            /// The same bound in ticks, without the limit. Null if it is
            /// infinite or may have been cut short.
            fn remaining(self: Aimed, estimator: potential.Estimator, edge: EdgeId, node: NodeId) ?f64 {
                const known = self.prices.get(@backingInt(edge));
                const exact: f64 = if (known) |price| @floatFromInt(price.ticks) else std.math.inf(f64);
                if (known) |price| if (price.settled) return exact;
                const ticks = estimator.potential.get(@backingInt(node)) catch return null;
                if (ticks >= metric_file.greatest) return null;
                return @min(exact, @as(f64, @floatFromInt(ticks)) * estimator.share);
            }

            /// Debug searches check every step they take. The potential counts
            /// the way off an edge with the edge, but a search pays for it one
            /// step later. A search against the traffic does so for the turn
            /// into an edge. The potential may drop by that much more. It is
            /// still admissible, and the search reopens a label where it has
            /// to.
            pub fn consistent(self: Aimed, last: EdgeId, from: NodeId, next: ?NodeId, edge: EdgeId, cost: f64, floor: f32) bool {
                // Two arcs at a node may take different windows.
                if (self.guess or self.faded != null) return true;
                const known = [_]?near.Known{ self.prices.get(@backingInt(last)), self.prices.get(@backingInt(edge)) };
                const estimator = self.estimator orelse return self.straight.consistent(from, next, known, cost, floor);
                // Other options may count more of a turn for the way off an
                // edge than these do, but never more than the turn.
                const turn: f64 = @floatFromInt(if (self.direction == .reverse) self.bounds.turnBound(edge) else self.bounds.cheapestExit(edge, estimator.share == 1));
                const ticks = cost * compiled.ticks_per_cost + turn;
                if (self.prices.count() == 0) return estimator.consistent(from, next, ticks, floor);
                const before = self.remaining(estimator, last, from) orelse return true;
                const after = if (next) |node| self.remaining(estimator, edge, node) orelse return true else 0;
                // Seeds are rounded down to a tick of a metric that may be
                // scaled up, and stored weights lose their last bits.
                const rounding = 4 * @max(1, estimator.share);
                return before * floor <= ticks + (after / metric_file.kept_share + rounding) * floor;
            }
        };

        pub fn init(arena: *memory.Arena, weights: ?Weights, bounds: Bounds(K)) Self {
            return .{ .arena = arena, .start = arena.mark(), .metric = weights, .bounds = bounds };
        }

        pub fn deinit(self: *Self) void {
            self.release();
            self.* = undefined;
        }

        fn release(self: *Self) void {
            const slot = self.held orelse return;
            self.held = null;
            self.source.?.cache.release(slot);
        }

        /// For a search that ends nowhere in particular.
        pub fn unaimed(self: *const Self) Aimed {
            return .{ .estimator = null, .straight = &nowhere, .bounds = &self.bounds, .direction = .forward, .prices = &no_prices };
        }

        /// Ask no more than so much for each metre of the straight line. The
        /// last potential that was aimed without a metric follows.
        pub fn limitTo(self: *Self, cost_per_metre: f32) void {
            std.debug.assert(self.metric == null);
            if (self.straight.line) |*line| line.cost_per_metre = @min(line.cost_per_metre, cost_per_metre);
        }

        /// Along the straight line of another kernel's guide.
        pub fn beside(self: *const Self, other: anytype) Aimed {
            std.debug.assert(other.estimator == null);
            return .{ .estimator = null, .straight = other.straight, .bounds = &self.bounds, .direction = other.direction, .prices = &no_prices };
        }

        /// The ways over every node that both ends may lead over, with their
        /// memory in `arena`. Null without a metric. A way joins the seeds of
        /// `starts` and `goals`, which `Between` maps to the candidates.
        pub fn between(self: *const Self, arena: *memory.Arena, starts: []const endpoints.Candidate, goals: []const endpoints.Candidate, stretch: f64, control: search.Control) !?Between {
            const weights = self.metric orelse return null;
            const a = arena.allocator();
            var seeds: [2]std.ArrayList(potential.Seed) = .{ .empty, .empty };
            var places: [2]std.ArrayList(u32) = .{ .empty, .empty };
            for ([_][]const endpoints.Candidate{ starts, goals }, [_]search.Direction{ .reverse, .forward }, &seeds, &places) |candidates, direction, *list, *from| {
                for (candidates, 0..) |candidate, i| {
                    try control.check();
                    const last = try self.bounds.end(candidate, direction) orelse continue;
                    var seed = try self.bounds.seed(last, direction, weights.share == 1) orelse continue;
                    seed.ticks = @intFromFloat(@min(@as(f64, @floatFromInt(seed.ticks)) / weights.share, metric.greatest));
                    try list.append(a, seed);
                    try from.append(a, @intCast(i));
                }
            }
            return .{
                .vias = try .init(arena, weights.topology, weights.view, seeds[0].items, seeds[1].items, stretch, control),
                .starts = places[0].items,
                .goals = places[1].items,
            };
        }

        /// `goal` holds every place where a search in this direction may end.
        pub fn aim(self: *Self, direction: search.Direction, goal: []const endpoints.Candidate, control: search.Control) !Aimed {
            self.release();
            self.arena.rewind(self.start);
            self.prices = .empty;
            var ends: std.ArrayList(near.End) = .empty;
            try ends.ensureTotalCapacityPrecise(self.arena.allocator(), goal.len);
            for (goal) |candidate| {
                try control.check();
                if (try self.bounds.end(candidate, direction)) |end| ends.appendAssumeCapacity(end);
            }
            const weights = self.metric orelse {
                const seeds = try self.seedsOf(self.arena, &self.prices, direction, ends.items, control);
                self.straight = try .init(self.bounds.view, seeds, self.bounds.kernel.metreLowerBound());
                return .{ .estimator = null, .straight = &self.straight, .bounds = &self.bounds, .direction = direction, .prices = &self.prices };
            };
            if (self.windows) |windows| {
                std.debug.assert(direction == .forward and weights.share == 1);
                const seeds = try self.seedsOf(self.arena, &self.prices, direction, ends.items, control);
                self.faded = try .init(self.arena, weights.topology, weights.view, windows, seeds);
                var result = self.aimed(&self.faded.usual, &self.prices, weights, direction);
                result.faded = &self.faded;
                return result;
            }
            const towards: potential.Direction = if (direction == .forward) .to_target else .from_source;
            const source = self.source orelse return self.fill(self.arena, &self.current, &self.prices, weights, direction, ends.items, control);
            const slot = source.cache.acquire(.{ .options = source.options, .direction = direction, .reach = self.reach, .ends = ends.items }) orelse
                return self.fill(self.arena, &self.current, &self.prices, weights, direction, ends.items, control);
            self.held = slot;
            if (slot.filled) {
                slot.potential.use(weights.view, towards);
                return self.aimed(&slot.potential, &slot.prices, weights, direction);
            }
            const result = try self.fill(&slot.arena, &slot.potential, &slot.prices, weights, direction, ends.items, control);
            slot.filled = true;
            return result;
        }

        fn fill(self: *Self, arena: *memory.Arena, current: *potential.Potential, prices: *near.Prices, weights: Weights, direction: search.Direction, ends: []const near.End, control: search.Control) !Aimed {
            const seeds = try self.seedsOf(arena, prices, direction, ends, control);
            // The ends are priced for this request, so they take the scale of
            // the metric first.
            if (weights.share != 1) {
                for (seeds) |*seed| seed.ticks = @intFromFloat(@min(@as(f64, @floatFromInt(seed.ticks)) / weights.share, metric.greatest));
            }
            current.* = try .init(arena, weights.topology, weights.view, if (direction == .forward) .to_target else .from_source, seeds);
            return self.aimed(current, prices, weights, direction);
        }

        fn aimed(self: *const Self, current: *potential.Potential, prices: *const near.Prices, weights: Weights, direction: search.Direction) Aimed {
            return .{ .estimator = current.estimator(weights.share), .straight = &self.straight, .bounds = &self.bounds, .direction = direction, .prices = prices, .guess = self.guess };
        }

        /// Prices the edges around the ends, if that is worth it, and returns
        /// where the way up starts.
        fn seedsOf(self: *const Self, arena: *memory.Arena, prices: *near.Prices, direction: search.Direction, ends: []const near.End, control: search.Control) ![]potential.Seed {
            const a = arena.allocator();
            var seeds: std.ArrayList(potential.Seed) = .empty;
            // Without stored headings a turn reads both shapes from disk.
            const own = if (self.metric) |weights| weights.share == 1 else true;
            const exact = self.metric != null and self.reach != 0 and self.bounds.view.headings != null;
            if (exact) {
                prices.* = try near.explore(a, self.bounds, direction, ends, self.reach, own, &seeds, control);
            } else for (ends) |last| {
                if (try self.bounds.seed(last, direction, own)) |seed| try seeds.append(a, seed);
                // From a closed gate the end is nearer than the way back.
                const back = try self.bounds.wayBack(last.edge, direction) orelse continue;
                const ticks = last.ticks +| (self.bounds.turnInto(last.edge, direction, own) orelse continue);
                const slot = try prices.getOrPut(a, @backingInt(back));
                if (!slot.found_existing or slot.value_ptr.ticks > ticks) slot.value_ptr.* = .{ .ticks = ticks };
            }
            return seeds.items;
        }
    };
}

test "a straight line that promises too much is found" {
    const t = std.testing;
    // 111 m along the equator, which count as 74 m.
    const points = [_]graph.format.Coordinate{ .{ .lng = 0, .lat = 0 }, .{ .lng = 10_000, .lat = 0 } };
    const from: NodeId = @fromBackingInt(0);
    const goal: NodeId = @fromBackingInt(1);
    var straight: Straight = .{ .line = .{ .coordinates = &points, .goal = points[1], .cost_per_metre = 1 } };
    const unknown: [2]?near.Known = @splat(null);
    try t.expect(straight.consistent(from, goal, unknown, 75, 1));
    try t.expect(straight.consistent(from, null, unknown, 75, 1));
    try t.expect(!straight.consistent(from, goal, unknown, 73, 1));
    try t.expect(!straight.consistent(from, null, unknown, 73, 1));
    try t.expect(straight.consistent(from, goal, unknown, 73, 0.9));
    // Nothing is promised about a step away from the goal.
    try t.expect(straight.consistent(goal, from, unknown, 0, 1));
    straight.radius = 2;
    try t.expect(straight.consistent(from, goal, unknown, 73, 1));
    // From a closed gate the end can be nearer than the line says.
    straight.radius = 0;
    const near_end: near.Known = .{ .ticks = compiled.floorTicks(50) };
    try t.expect(straight.consistent(from, null, .{ near_end, null }, 51, 1));
    try t.expect(!straight.consistent(from, null, .{ near_end, null }, 49, 1));
}
