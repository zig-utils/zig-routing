//! Guides the exact search with potentials over the contraction hierarchy.
const std = @import("std");
const graph = @import("../graph/root.zig");
const memory = @import("../infra/arena.zig");
const compiled = @import("../costing/compiled.zig");
const search = @import("../search/search.zig");
const endpoints = @import("../search/endpoints.zig");
const cch = @import("cch.zig");
const metric = @import("metric.zig");
const metric_file = @import("metric_file.zig");
const potential = @import("potential.zig");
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
    /// Add the cheapest turn into an edge to its weight.
    fold_turns: bool = true,
};

/// A share says no more than this, however much dearer the asked options are.
const greatest_share = 1024;

/// How much of the known options' bound the asked ones pay at least for every
/// edge and the turn into it. Zero if they may use a road, a node or a way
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
    return @min(greatest_share, Model.Kernel.boundShare(asked.profile, known.profile, prices, classes, turns) * (1 - 0x1p-18));
}

fn forecastHash(kernel: anytype) u64 {
    return if (kernel.traffic.forecasts) |forecasts| forecasts.payload_hash else 0;
}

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
            return ticks +| self.turnBound(id);
        }

        /// Whether a route may have this edge in its middle. No turn is
        /// allowed at a bollard or a closed gate, not even back, so an edge
        /// that touches one can only be where a route starts or ends.
        fn leadsThrough(self: Self, id: EdgeId) bool {
            const inner = self.view.oppEdge(id) catch return true;
            for ([_]EdgeId{ id, inner }) |towards| {
                const edge = self.view.edge(towards) catch return true;
                const node = self.view.node(@fromBackingInt(edge.head)) catch return true;
                if (!self.kernel.tables.allowedNode(node)) return false;
            }
            return true;
        }

        /// An edge that cannot be read is free, which is always a bound.
        fn edgeBound(self: Self, id: EdgeId) compiled.Tick {
            return self.kernel.edgeLowerBound(self.view, id, self.settings.speeds) catch 0;
        }

        /// The cheapest way onto an edge from another one. Forbidden if there
        /// is none, as a route can then only start there.
        fn turnBound(self: Self, id: EdgeId) compiled.Tick {
            // Without stored headings a turn reads both shapes from disk.
            if (!self.settings.fold_turns or self.view.headings == null) return 0;
            return self.cheapestTurn(id) catch 0;
        }

        fn cheapestTurn(self: Self, id: EdgeId) !compiled.Tick {
            const view = self.view;
            const outgoing = try view.edge(id);
            const at: NodeId = @fromBackingInt((try view.edge(try view.oppEdge(id))).head);
            const node = try view.node(at);
            const range = try view.outEdgeRange(at);
            const outgoing_class = try view.class(outgoing.cls.class_id);
            var least = std.math.inf(f64);
            for (range.first..range.end) |back| {
                const incoming = try view.oppEdge(@fromBackingInt(@as(u32, @intCast(back))));
                const incoming_edge = try view.edge(incoming);
                if (!self.kernel.tables.allowed(.{ .hot = incoming_edge })) continue;
                if (back == @backingInt(id) and !try self.turnsBack(incoming_edge, range.count())) continue;
                const row = try view.turnRowAt(node, range.count(), incoming_edge.cls.opp_local);
                // A measured speed on the edge before changes the penalty.
                for ([_]bool{ false, true }) |measured| {
                    const cost = try self.kernel.turnCost(view, .{
                        .node = at,
                        .incoming = incoming,
                        .incoming_edge = incoming_edge,
                        .outgoing = id,
                        .outgoing_edge = outgoing,
                        .row = row[outgoing.cls.local],
                        .measured_speed = measured,
                        .node_record = node,
                        .edge_range = range,
                        .outgoing_class = outgoing_class,
                    }, .{}, .forward);
                    least = @min(least, cost.cost);
                }
                if (least <= 0) return 0;
            }
            if (least != std.math.inf(f64)) return compiled.floorTicks(least);
            // A request may open single edges that the tables forbid.
            return if (self.kernel.profile.may_allow_edges) 0 else compiled.forbidden_tick;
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
        /// to the end of the route.
        fn seed(self: Self, candidate: endpoints.Candidate, direction: search.Direction) !?potential.Seed {
            const whole = self.edgeBound(candidate.edge);
            if (whole == compiled.forbidden_tick) return null;
            const forward = direction == .forward;
            // The search has to pass the node in front of the last edge.
            const inner = if (forward) try self.view.oppEdge(candidate.edge) else candidate.edge;
            const node = (try self.view.edge(inner)).head;
            if (!self.kernel.tables.allowedNode(try self.view.node(@fromBackingInt(node)))) return null;
            const share: f64 = if (forward) candidate.fraction else 1 - candidate.fraction;
            var ticks = compiled.floorTicks(compiled.costUnits(whole) * share);
            // The search turns into a destination edge but not into an
            // origin edge.
            if (forward) {
                const turn = self.turnBound(candidate.edge);
                if (turn == compiled.forbidden_tick) return null;
                ticks +|= turn;
            }
            ticks +|= compiled.floorTicks(candidate.score);
            return .{
                .node = node,
                .ticks = @intCast(@min(ticks -| (metric.slack_ticks + metric.addition_ticks), metric.greatest)),
            };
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
        straight: Straight = .{},
        current: potential.Potential = undefined,

        /// The potential the search core runs with.
        pub const Aimed = struct {
            estimator: ?potential.Estimator,
            straight: *const Straight,
            bounds: *const Bounds(K),
            direction: search.Direction,

            pub fn estimate(self: Aimed, node: NodeId) f32 {
                return self.estimateAt(node, 0);
            }

            pub fn estimateAt(self: Aimed, node: NodeId, cost: f32) f32 {
                const estimator = self.estimator orelse return self.straight.estimateAt(node, cost);
                return estimator.estimateAt(node, cost);
            }

            /// Debug searches check every step they take. A reverse search
            /// pays the turn into an edge one step after the edge itself, so
            /// there the potential may drop by that much more. It is still
            /// admissible, and the search reopens a label where it has to.
            pub fn consistent(self: Aimed, from: NodeId, next: ?NodeId, edge: EdgeId, cost: f64, floor: f32) bool {
                const estimator = self.estimator orelse return true;
                const turn: f64 = if (self.direction == .forward) 0 else @floatFromInt(self.bounds.turnBound(edge));
                return estimator.consistent(from, next, cost * compiled.ticks_per_cost + turn, floor);
            }
        };

        pub fn init(arena: *memory.Arena, weights: ?Weights, bounds: Bounds(K)) Self {
            return .{ .arena = arena, .start = arena.mark(), .metric = weights, .bounds = bounds };
        }

        /// `goal` holds every place where a search in this direction may end.
        pub fn aim(self: *Self, direction: search.Direction, goal: []const endpoints.Candidate, control: search.Control) !Aimed {
            self.arena.rewind(self.start);
            var seeds: std.ArrayList(potential.Seed) = .empty;
            try seeds.ensureTotalCapacityPrecise(self.arena.allocator(), goal.len);
            for (goal) |candidate| {
                try control.check();
                if (try self.bounds.seed(candidate, direction)) |seed| seeds.appendAssumeCapacity(seed);
            }
            const weights = self.metric orelse {
                self.straight = try .init(self.bounds.view, seeds.items, self.bounds.kernel.metreLowerBound());
                return .{ .estimator = null, .straight = &self.straight, .bounds = &self.bounds, .direction = direction };
            };
            // The ends are priced for this request, so they take the scale of
            // the metric first.
            if (weights.share != 1) {
                for (seeds.items) |*seed| seed.ticks = @intFromFloat(@min(@as(f64, @floatFromInt(seed.ticks)) / weights.share, metric.greatest));
            }
            self.current = try .init(self.arena, weights.topology, weights.view, if (direction == .forward) .to_target else .from_source, seeds.items);
            return .{ .estimator = self.current.estimator(weights.share), .straight = &self.straight, .bounds = &self.bounds, .direction = direction };
        }
    };
}
