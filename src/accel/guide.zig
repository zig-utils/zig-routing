//! Guides the exact search with potentials over the contraction hierarchy.
const std = @import("std");
const graph = @import("../graph/root.zig");
const memory = @import("../infra/arena.zig");
const compiled = @import("../costing/compiled.zig");
const search = @import("../search/search.zig");
const endpoints = @import("../search/endpoints.zig");
const cch = @import("cch.zig");
const metric = @import("metric.zig");
const potential = @import("potential.zig");
const EdgeId = graph.format.EdgeId;
const NodeId = graph.format.NodeId;

pub const Settings = struct {
    /// The fastest speeds the metric has to allow for.
    speeds: graph.speed.Ceiling = .untimed,
    /// Add the cheapest turn into an edge to its weight.
    fold_turns: bool = true,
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
            return if (ticks == compiled.forbidden_tick) ticks else ticks +| self.turnBound(id);
        }

        /// An edge that cannot be read is free, which is always a bound.
        fn edgeBound(self: Self, id: EdgeId) compiled.Tick {
            return self.kernel.edgeLowerBound(self.view, id, self.settings.speeds) catch 0;
        }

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
            return if (least == std.math.inf(f64)) 0 else compiled.floorTicks(least);
        }

        /// Where the search ends, priced from the node before the last edge
        /// to the end of the route.
        fn seed(self: Self, candidate: endpoints.Candidate, direction: search.Direction) !?potential.Seed {
            const whole = self.edgeBound(candidate.edge);
            if (whole == compiled.forbidden_tick) return null;
            const forward = direction == .forward;
            const share: f64 = if (forward) candidate.fraction else 1 - candidate.fraction;
            var ticks = compiled.floorTicks(compiled.costUnits(whole) * share);
            // The search turns into a destination edge but not into an
            // origin edge.
            if (forward) ticks +|= self.turnBound(candidate.edge);
            ticks +|= compiled.floorTicks(candidate.score);
            const inner = if (forward) try self.view.oppEdge(candidate.edge) else candidate.edge;
            return .{
                .node = (try self.view.edge(inner)).head,
                .ticks = @intCast(@min(ticks -| (metric.slack_ticks + metric.addition_ticks), metric.no_path - 1)),
            };
        }
    };
}

/// Potentials for one route after another. The memory of the last one is
/// taken back when the next is aimed, so nothing else may stay in `arena`.
pub fn Guide(comptime K: type) type {
    return struct {
        const Self = @This();

        arena: *memory.Arena,
        start: memory.Arena.Mark,
        topology: *const cch.View,
        weights: *const metric.Metric,
        bounds: Bounds(K),
        current: potential.Potential = undefined,

        /// The potential the search core runs with.
        pub const Aimed = struct {
            estimator: potential.Estimator,
            bounds: *const Bounds(K),
            direction: search.Direction,

            pub fn estimate(self: Aimed, node: NodeId) f32 {
                return self.estimator.estimate(node);
            }

            pub fn estimateAt(self: Aimed, node: NodeId, cost: f32) f32 {
                return self.estimator.estimateAt(node, cost);
            }

            /// Debug searches check every step they take. A reverse search
            /// pays the turn into an edge one step after the edge itself, so
            /// there the potential may drop by that much more. It is still
            /// admissible, and the search reopens a label where it has to.
            pub fn consistent(self: Aimed, from: NodeId, next: ?NodeId, edge: EdgeId, cost: f64, floor: f32) bool {
                const turn: f64 = if (self.direction == .forward) 0 else @floatFromInt(self.bounds.turnBound(edge));
                return self.estimator.consistent(from, next, cost * compiled.ticks_per_cost + turn, floor);
            }
        };

        pub fn init(arena: *memory.Arena, topology: *const cch.View, weights: *const metric.Metric, bounds: Bounds(K)) Self {
            return .{ .arena = arena, .start = arena.mark(), .topology = topology, .weights = weights, .bounds = bounds };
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
            self.current = try .init(self.arena, self.topology, self.weights, if (direction == .forward) .to_target else .from_source, seeds.items);
            return .{ .estimator = self.current.estimator(), .bounds = &self.bounds, .direction = direction };
        }
    };
}
