//! Static street costing for candidate search, transitions and trace recosting.
const std = @import("std");
const costing = @import("../costing/root.zig");
const motor = @import("../costing/motor.zig");
const graph = @import("../graph/root.zig");
const search = @import("../search/search.zig");
const linear = @import("../costing/linear.zig");
const speeds = @import("../costing/motor.zig").speed_factors;
const snap = @import("../snap/search.zig");
const traffic_live = @import("../traffic/live.zig");
const traffic_predicted = @import("../traffic/predicted.zig");
const Cost = costing.compiled.Cost;
const View = graph.reader.View;
const Hot = graph.format.EdgeHot;
const EdgeId = graph.format.EdgeId;
const Class = graph.class_table.EdgeClass;

pub const Traffic = struct {
    observations: traffic_live.Overlays = .{},
    forecasts: ?traffic_predicted.View = null,

    pub fn live(self: Traffic, id: EdgeId) ?graph.speed.Live {
        return self.observations.live(id);
    }

    pub fn predicted(self: Traffic, id: EdgeId, bucket: graph.speed.Bucket) ?f32 {
        const forecasts = self.forecasts orelse return null;
        return forecasts.speed(id, @as(u64, bucket) * graph.speed.seconds_per_bucket);
    }
};

pub fn Motor(comptime model: type) type {
    return struct {
        const Self = @This();
        pub const Model = model;
        pub const UntimedEdge = struct {
            cost: Cost,
            flags: packed struct(u32) {
                measured_speed: bool,
                allowed: bool,
                allowed_turns: u30,
            },
        };

        comptime {
            std.debug.assert(@sizeOf(UntimedEdge) == 12);
        }

        profile: *const model.Profile,
        tables: *const costing.compiled.Compiled,
        arena: std.mem.Allocator,
        control: search.Control,
        traffic: Traffic = .{},
        features: ?*const linear.Table = null,
        untimed_edges: ?[]const UntimedEdge = null,

        pub fn linearCosts(self: Self) ?*const linear.Table {
            return self.features;
        }

        pub fn allowed(self: Self, directed: snap.DirectedEdge) bool {
            if (self.untimed_edges) |edges| return edges[@backingInt(directed.id)].flags.allowed;
            return self.profile.allowedCandidate(directed.class, .{}, .{}, self.linearAllows(directed.id));
        }

        /// Compile graph-only prices for a batch with a fixed profile.
        /// The caller keeps the graph, profile and static traffic data fixed.
        pub fn prepareUntimed(self: Self, allocator: std.mem.Allocator, view: *const View, control: search.Control) ![]UntimedEdge {
            const output = try allocator.alloc(UntimedEdge, view.edges.len);
            errdefer allocator.free(output);
            for (view.edges, output, 0..) |*edge, *entry, index| {
                if (index % 1024 == 0) try control.check();
                const id: EdgeId = @fromBackingInt(@as(u32, @intCast(index)));
                const class = try view.class(edge.cls.class_id);
                const traversal = self.priceClass(id, edge, class, null);
                entry.* = .{
                    .cost = traversal.cost,
                    .flags = .{
                        .allowed_turns = if (model == costing.auto) try self.prepareAllowedTurns(view, id, edge, class, control) else 0,
                        .measured_speed = traversal.measured_speed,
                        .allowed = self.profile.allowedCandidate(class, .{}, .{}, self.linearAllows(id)),
                    },
                };
            }
            return output;
        }

        fn prepareAllowedTurns(self: Self, view: *const View, incoming: EdgeId, edge: *const Hot, class: *const Class, control: search.Control) !u30 {
            const at: graph.format.NodeId = @fromBackingInt(edge.head);
            const node = try view.node(at);
            const range = try view.outEdgeRange(at);
            const row = try view.turnRowAt(node, range.count(), edge.cls.opp_local);
            var mask: u30 = 0;
            for (view.edges[range.first..range.end], range.first.., row) |*outgoing, i, turn| {
                try control.check();
                if (outgoing.cls.local >= @bitSizeOf(u30)) continue;
                const permitted = try self.allowedTurn(view, .{
                    .node = at,
                    .incoming = incoming,
                    .incoming_edge = edge,
                    .outgoing = @fromBackingInt(@as(u32, @intCast(i))),
                    .outgoing_edge = outgoing,
                    .row = turn,
                    .predecessor_dead_end = class.flags.dead_end,
                    .node_record = node,
                    .edge_range = range,
                    .incoming_class = class,
                    .outgoing_class = try view.class(outgoing.cls.class_id),
                }, .{}, .forward);
                if (permitted) mask |= @as(u30, 1) << outgoing.cls.local;
            }
            return mask;
        }

        pub fn allowedNode(self: Self, node: *const graph.format.NodeHot) bool {
            return self.profile.allowedNode(node);
        }

        /// Whether routes may lead over a street, and not only start or end
        /// there.
        pub fn leadsOver(self: Self, class: *const Class) bool {
            return self.profile.pathClassAllowed(class);
        }

        /// Whether trips keep to hard surfaces where they can.
        pub fn excludesUnpaved(self: Self) bool {
            return model != costing.motorcycle and self.profile.permission.flags.contains(.exclude_unpaved);
        }

        pub fn restrictionPermission(self: Self) costing.base.Permission {
            return self.profile.permission;
        }

        pub const restrictionDimensions = if (model == costing.auto) autoDimensions else if (model == costing.truck) truckDimensions else noDimensions;

        fn autoDimensions(self: Self) costing.auto.Dimensions {
            return self.profile.dimensions;
        }

        fn truckDimensions(self: Self) costing.truck.Vehicle {
            return self.profile.vehicle;
        }

        /// Whether the vehicle is larger than an ordinary car, so that streets
        /// may be closed to it.
        pub fn large(self: Self) bool {
            if (model == costing.motorcycle) return false;
            if (model == costing.truck) return true;
            const size = self.profile.dimensions;
            const ranges = costing.auto.auto_config.ranges;
            return size.height > ranges.get(.height).default or size.width > ranges.get(.width).default or
                size.length > ranges.get(.length).default or size.weight > ranges.get(.weight).default;
        }

        const NoVehicleLimits = struct {
            pub fn allowed(_: @This(), _: graph.cold.access_restriction.Entry) bool {
                return true;
            }
        };

        fn noDimensions(_: Self) NoVehicleLimits {
            return .{};
        }

        pub fn edgeCost(self: Self, view: *const View, id: EdgeId, edge: *const Hot, direction: search.Direction) !Cost {
            return (try self.edgeTraversal(view, id, edge, direction)).cost;
        }

        pub fn edgeTraversal(self: Self, view: *const View, id: EdgeId, edge: *const Hot, _: search.Direction) !search.Traversal {
            if (self.preparedTraversal(id)) |traversal| return traversal;
            return self.price(view, id, edge, null);
        }

        pub fn edgeCostAt(self: Self, view: *const View, id: EdgeId, edge: *const Hot, _: search.Direction, time: graph.time_info.TimeInfo) !search.Traversal {
            return self.price(view, id, edge, graph.speed.Time.fromTimeInfo(time));
        }

        fn linearAllows(self: Self, id: EdgeId) bool {
            return if (self.features) |features| features.allows(id) else false;
        }

        pub inline fn edgeTraversalWithClass(self: Self, _: *const View, id: EdgeId, edge: *const Hot, class: *const Class, _: search.Direction, time: graph.time_info.TimeInfo) !search.Traversal {
            if (!time.valid) if (self.preparedTraversal(id)) |traversal| return traversal;
            return self.priceClass(id, edge, class, if (time.valid) graph.speed.Time.fromTimeInfo(time) else null);
        }

        inline fn preparedTraversal(self: Self, id: EdgeId) ?search.Traversal {
            const edges = self.untimed_edges orelse return null;
            const entry = edges[@backingInt(id)];
            return .{ .cost = entry.cost, .measured_speed = entry.flags.measured_speed };
        }

        fn price(self: Self, view: *const View, id: EdgeId, edge: *const Hot, time: ?graph.speed.Time) !search.Traversal {
            return self.priceClass(id, edge, try view.class(edge.cls.class_id), time);
        }

        fn priceClass(self: Self, id: EdgeId, edge: *const Hot, class: *const Class, time: ?graph.speed.Time) search.Traversal {
            const permitted = self.linearAllows(id);
            if (!self.profile.allowedCandidate(class, .{}, .{}, permitted) or
                class.category.use == @backingInt(graph.constants.Use.transit_connection)) return .{ .cost = .forbidden };
            // A permissive table contains weights for classes that are only
            // routable on an explicitly permitted directed edge.
            if (model != costing.motorcycle and self.profile.may_allow_edges and
                !permitted and !self.profile.pathClassAllowed(&costing.base.smooth(class))) return .{ .cost = .forbidden };
            const hot = if (self.traffic.forecasts) |overlay| overlay.applyStatic(id, edge.*) else edge.*;
            const speed = if (time == null) self.profile.untimedSpeed(hot) else self.profile.resolvedSpeed(hot, id, time, self.traffic);
            return .{
                .cost = model.Kernel.edgeCost(self.profile, self.tables, class, hot, speed, .{}),
                .measured_speed = @as(u8, @bitCast(speed.sources)) != 0,
                .sources = speed.sources,
            };
        }

        /// The least price of a metre on any road, at any speed.
        pub fn metreLowerBound(self: Self) f32 {
            // A scooter pays for a ferry by its time, even on the shortest
            // route, and gains speed downhill.
            const ferries = model == costing.motorcycle;
            if (self.profile.shared.shortest and !ferries) return 1 - 0x1p-20;
            var factor = std.math.inf(f32);
            for (self.tables.class_factor) |value| factor = @min(factor, value);
            if (factor == std.math.inf(f32)) return 0;
            const fastest = if (ferries) speeds[speeds.len - 1] else self.tables.seconds_per_metre[255];
            return factor * self.tables.floors.edge_factor * fastest * (1 - 0x1p-20);
        }

        /// The least price of an edge in ticks, for speeds up to the ceiling.
        pub fn edgeLowerBound(self: Self, view: *const View, id: EdgeId, ceiling: graph.speed.Ceiling) !costing.compiled.Tick {
            const edge = try view.edge(id);
            return self.classLowerBound(id, edge, try view.class(edge.cls.class_id), ceiling);
        }

        pub fn classLowerBound(self: Self, id: EdgeId, edge: *const Hot, class: *const Class, ceiling: graph.speed.Ceiling) costing.compiled.Tick {
            const hot = if (self.traffic.forecasts) |overlay| overlay.applyStatic(id, edge.*) else edge.*;
            const upper = switch (ceiling) {
                .untimed => self.profile.untimedSpeed(hot).kph,
                .timed => graph.speed.staticBound(hot),
                .traffic => graph.speed.upperBound(hot),
                .until => |until| graph.speed.fastestUntil(hot, until.now[@backingInt(id)], until.seconds),
            };
            return if (model == costing.truck)
                model.Kernel.edgeLowerBound(self.profile, self.tables, hot, upper)
            else
                model.Kernel.edgeLowerBound(self.profile, self.tables, class, hot, upper);
        }

        pub fn allowedTurn(self: Self, view: *const View, movement: search.Transition, previous: search.Label, _: search.Direction) !bool {
            const backtrack = movement.incoming_edge.cls.opp_local == movement.outgoing_edge.cls.local;
            // A closed gate is the end of the street for whoever may not pass.
            const closed = !self.allowedNode(try movement.nodeRecord(view));
            if (closed and !backtrack) return false;
            const before = try movement.incomingClass(view);
            const from = if (movement.stays_unpaved) &costing.base.withoutPavement(before) else before;
            const next = try movement.outgoingClass(view);
            const to = if (movement.at_end) &costing.base.smooth(next) else next;
            const turn: costing.base.Turn = .{ .row = movement.row };
            var check: model.PathCheck = .{
                .backtrack = backtrack,
                .previous_dead_end = closed or try movement.predecessorAtDeadEnd(view, from),
                .previous_access = previous.accessState(),
            };
            if (model == costing.truck) check.limits = false;
            const access = if (model == costing.truck)
                try model.Kernel.allowed(self.profile, view, movement.outgoing, from, to, turn, check, self.control.deadline)
            else
                try model.Kernel.allowed(self.profile, from, to, turn, check, self.control.deadline);
            return access.allowed;
        }

        /// The forward distance sweep uses the local movement and dead-end
        /// rule compiled with the untimed batch prices. Search evaluates
        /// elapsed time and predecessor access separately.
        pub inline fn cachedExpansionTurn(self: Self, incoming: EdgeId, local: u5) ?bool {
            if (model == costing.auto and local < @bitSizeOf(u30)) {
                if (self.untimed_edges) |edges| {
                    return edges[@backingInt(incoming)].flags.allowed_turns & (@as(u30, 1) << local) != 0;
                }
            }
            return null;
        }

        /// Whether a turn between a road and a short link is half of a U-turn,
        /// so that the price of the other half depends on it.
        pub fn halfUTurn(_: Self, node: *const graph.format.NodeHot, link: *const Hot, class: *const Class, row: graph.format.TurnEntry) bool {
            if (model == costing.motorcycle) return false;
            return motor.internalTurn(node, class, link.*, .{ .row = row }) != .none;
        }

        pub fn turnCost(self: Self, view: *const View, movement: search.Transition, beside: search.Label, direction: search.Direction) !Cost {
            const from = try movement.incomingClass(view);
            const to = try movement.outgoingClass(view);
            var turn = try model.Turn.fromRange(view, movement.node, try movement.edgeRange(view), movement.incoming_edge.cls.opp_local, movement.outgoing_edge.cls.local, movement.row, self.arena, self.control.deadline);
            turn.measured_speed = movement.measured_speed;
            turn.movement.base_turn.previous_destination_only = movement.incoming_access.destination_only;
            turn.movement.base_turn.next_destination_only = movement.outgoing_access.destination_only;
            const node = try movement.nodeRecord(view);
            if (!beside.halfUTurn()) return model.Kernel.turnCost(self.profile, node, from, to, turn);
            if (direction == .forward) {
                turn.internal_turn = if (node.attr.drive_on_left) .right else .left;
                return model.Kernel.turnCost(self.profile, node, from, to, turn);
            }
            var cost = model.Kernel.turnCost(self.profile, node, from, to, turn);
            if (motor.internalTurn(node, to, movement.outgoing_edge.*, .{ .row = movement.row }) != .none)
                cost.cost += try self.uTurnCharge(view, movement.outgoing_edge, to, beside);
            return cost;
        }

        /// What a U-turn adds to the turn at the end of a link. A backward
        /// search has priced that turn before it knows the first one. The
        /// price depends on the junction there, so it cannot be put on the
        /// first one.
        noinline fn uTurnCharge(self: Self, view: *const View, link: *const Hot, class: *const Class, beside: search.Label) !f32 {
            const at: graph.format.NodeId = @fromBackingInt(link.head);
            const node = try view.node(at);
            const range = try view.outEdgeRange(at);
            const exit = beside.linkExit();
            const row = try view.turnRowAt(node, range.count(), link.cls.opp_local);
            if (exit >= row.len) return error.InvalidLocalEdge;
            const to = try view.class(view.edges[range.first + exit].cls.class_id);
            var turn = try model.Turn.fromRange(view, at, range, link.cls.opp_local, exit, row[exit], self.arena, self.control.deadline);
            turn.measured_speed = beside.measuredSpeed();
            const plain = model.Kernel.turnCost(self.profile, node, class, to, turn);
            turn.internal_turn = if (node.attr.drive_on_left) .right else .left;
            return model.Kernel.turnCost(self.profile, node, class, to, turn).cost - plain.cost;
        }
    };
}

pub fn Active(comptime model: type) type {
    return struct {
        const Self = @This();
        pub const Model = model;
        profile: *const model.Profile,
        tables: *const costing.compiled.Compiled,
        bikeshare: bool = false,
        /// How much more a street costs on foot as part of a drive.
        mode_factor: f32 = 1,
        features: ?*const linear.Table = null,

        pub fn linearCosts(self: Self) ?*const linear.Table {
            return self.features;
        }

        pub fn allowed(self: Self, directed: snap.DirectedEdge) bool {
            if (self.features) |features| if (features.allows(directed.id)) return true;
            return if (model == costing.pedestrian)
                self.profile.allowedCandidate(directed.class, .{}, .{}, self.bikeshare)
            else
                self.profile.allowed(directed);
        }

        pub fn allowedNode(self: Self, node: *const graph.format.NodeHot) bool {
            return self.profile.allowedNode(node);
        }

        /// Whether routes may lead over a street, and not only start or end
        /// there.
        pub fn leadsOver(self: Self, class: *const Class) bool {
            return self.profile.pathClassAllowed(class);
        }

        pub fn restrictionPermission(self: Self) costing.base.Permission {
            return self.profile.permission;
        }

        pub fn edgeCost(self: Self, view: *const View, id: EdgeId, edge: *const Hot, _: search.Direction) !Cost {
            return self.priceClass(id, edge, try view.class(edge.cls.class_id));
        }

        pub fn edgeTraversalWithClass(self: Self, _: *const View, id: EdgeId, edge: *const Hot, class: *const Class, _: search.Direction, _: graph.time_info.TimeInfo) !search.Traversal {
            return .{ .cost = self.priceClass(id, edge, class) };
        }

        fn priceClass(self: Self, id: EdgeId, edge: *const Hot, class: *const Class) Cost {
            if (self.profile.may_allow_edges and !self.profile.pathClassAllowed(&costing.base.smooth(class))) {
                const features = self.features orelse return .forbidden;
                if (!features.allows(id)) return .forbidden;
            }
            if (model != costing.pedestrian) return model.Kernel.edgeCost(self.profile, self.tables, class, edge.*, .{});
            var cost = model.Kernel.edgeCost(self.profile, self.tables, class, edge.*, self.profile.untimedFerrySpeed(edge.*), .{});
            cost.cost *= self.mode_factor;
            return cost;
        }

        /// A path that costs no more than this keeps to every limit on the
        /// length of a path, whatever its edges.
        pub fn certainCost(self: Self) f32 {
            return if (model == costing.pedestrian) @as(f32, @floatFromInt(self.profile.max_distance)) / 2 else std.math.inf(f32);
        }

        /// The least price of a metre on any road or ferry.
        pub fn metreLowerBound(self: Self) f32 {
            return self.profile.l2CostFactor(255) * self.mode_factor;
        }

        /// The least price of an edge in ticks. These modes keep one speed.
        pub fn edgeLowerBound(self: Self, view: *const View, id: EdgeId, _: graph.speed.Ceiling) !costing.compiled.Tick {
            const edge = try view.edge(id);
            const class = try view.class(edge.cls.class_id);
            if (model != costing.pedestrian) return model.Kernel.edgeLowerBound(self.profile, self.tables, class, edge.*);
            const ticks = model.Kernel.edgeLowerBound(self.profile, self.tables, class, edge.*, self.profile.untimedFerrySpeed(edge.*));
            if (self.mode_factor == 1 or ticks == costing.compiled.forbidden_tick) return ticks;
            return costing.compiled.floorTicks(costing.compiled.costUnits(ticks) * self.mode_factor);
        }

        pub fn allowedTurn(self: Self, view: *const View, movement: search.Transition, previous: search.Label, _: search.Direction) !bool {
            const backtrack = movement.incoming_edge.cls.opp_local == movement.outgoing_edge.cls.local;
            const closed = !self.allowedNode(try movement.nodeRecord(view));
            if (closed and !backtrack) return false;
            const from = try movement.incomingClass(view);
            const next = try movement.outgoingClass(view);
            const to = if (movement.at_end) &costing.base.smooth(next) else next;
            const deadend = closed or try movement.predecessorAtDeadEnd(view, from);
            return if (model == costing.pedestrian)
                model.Kernel.allowed(self.profile, from, to, movement.outgoing_edge.*, .{
                    .previous_distance = @intFromFloat(@min(@max(@as(f64, previous.cost), 0), @as(f64, std.math.maxInt(u32)))),
                    .previous_pedestrian = self.profile.permission.accessibleClass(from),
                    .previous_dead_end = deadend,
                    .backtrack = backtrack,
                })
            else
                model.Kernel.allowed(self.profile, from, to, .{ .row = movement.row }, .{
                    .previous_bicycle = self.profile.permission.accessibleClass(from),
                    .previous_dead_end = deadend,
                    .backtrack = backtrack,
                });
        }

        pub fn turnCost(self: Self, view: *const View, movement: search.Transition, _: search.Label, _: search.Direction) !Cost {
            const from = try movement.incomingClass(view);
            const to = try movement.outgoingClass(view);
            const node = try movement.nodeRecord(view);
            const degree = (try movement.edgeRange(view)).count();
            const from_local = movement.incoming_edge.cls.opp_local;
            const to_local = movement.outgoing_edge.cls.local;
            if (model == costing.pedestrian) return model.Kernel.turnCostRow(self.profile, node, from, to, .{
                .view = view,
                .node = movement.node,
                .degree = degree,
                .incoming = movement.incoming,
                .outgoing = movement.outgoing,
                .from = from_local,
                .to = to_local,
                .row = movement.row,
                .next_destination_only = movement.outgoing_access.destination_only,
                .previous_destination_only = movement.incoming_access.destination_only,
            });
            const turn: model.Turn = .{ .base_turn = .{
                .row = movement.row,
                .next_destination_only = movement.outgoing_access.destination_only,
                .previous_destination_only = movement.incoming_access.destination_only,
            }, .sides = try view.turnSidesAtDegree(movement.node, degree, from_local, to_local) };
            return model.Kernel.turnCost(self.profile, node, from, to, turn);
        }
    };
}
