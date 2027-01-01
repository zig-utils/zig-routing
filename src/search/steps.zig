//! One step of the search at a time, without a departure time.
//!
//! What can follow a label then depends only on its edge and on the
//! restrictions that are under way there. A trip can start in a zone that the
//! vehicle may only drive to, but the steps do not lead into one. The tables
//! of the cells are built from these steps, so apart from the ends of a trip
//! they price and forbid what the search does.
const std = @import("std");
const graph = @import("../graph/root.zig");
const compiled = @import("../costing/compiled.zig");
const core = @import("search.zig");
const Cost = compiled.Cost;
const EdgeId = graph.format.EdgeId;
const NodeId = graph.format.NodeId;
const View = graph.reader.View;

/// A directed edge that has been driven to its end.
pub const State = extern struct {
    edge: u32,
    /// The restriction context, in the top bit whether it is an alias, and in
    /// the next one whether the edge is a link after half of a U-turn.
    history: u32 = 0,

    const alias: u32 = 1 << 31;
    const half_uturn: u32 = 1 << 30;

    fn of(edge: u32, turns: core.TurnContext, half: bool) State {
        std.debug.assert(turns.value < half_uturn);
        return .{ .edge = edge, .history = turns.value | (if (turns.alias) alias else 0) | if (half) half_uturn else 0 };
    }

    fn context(self: State) core.TurnContext {
        return .{ .value = self.history & (half_uturn - 1), .alias = self.history & alias != 0 };
    }

    pub fn key(self: State) u64 {
        return @as(u64, self.edge) << 32 | self.history;
    }
};

pub const Step = struct {
    to: State,
    turn: Cost,
    /// The whole edge.
    edge: Cost,
    metres: u32,
};

pub fn Stepper(comptime K: type) type {
    comptime {
        // These would make a step depend on more than its state.
        std.debug.assert(!@hasDecl(K, "closed") and !@hasDecl(K, "slowAllowed"));
    }
    return struct {
        const Self = @This();

        view: *const View,
        kernel: K,
        tracker: core.Restrictions,

        pub fn init(view: *const View, kernel: K, control: core.Control) !Self {
            // An edge and an alias share a word with the top bits.
            if (view.edges.len >= State.half_uturn) return error.GraphTooLarge;
            const permission = kernel.restrictionPermission();
            // A label then carries the exemptions of its earlier edges.
            if (!permission.allow_destination_only) return error.UnsupportedCosting;
            return .{
                .view = view,
                .kernel = kernel,
                .tracker = .{
                    .access = .{
                        .view = view,
                        .permission = permission,
                        .direction = .forward,
                        .timing = .{},
                        .control = control,
                        .check_access = !permission.flags.contains(.ignore_restrictions),
                        .zones = true,
                    },
                    .states = view.restriction_automaton orelse &.{},
                    .modes = permission.restrictionModes(),
                    .has_exclusions = false,
                    .keep_time = false,
                },
            };
        }

        /// The state of a path that starts on an edge.
        pub fn start(self: *const Self, id: EdgeId) !State {
            const head: NodeId = @fromBackingInt((try self.view.edge(id)).head);
            return .of(@backingInt(id), try self.tracker.advance(.{}, .{}, head, id), false);
        }

        /// Append every step that may follow a state.
        pub fn after(self: *const Self, a: std.mem.Allocator, state: State, out: *std.ArrayList(Step)) !void {
            const view = self.view;
            const limits = if (comptime @hasDecl(K, "restrictionDimensions")) self.kernel.restrictionDimensions() else null;
            const incoming_id: EdgeId = @fromBackingInt(state.edge);
            const incoming = try view.edge(incoming_id);
            const incoming_class = try view.class(incoming.cls.class_id);
            const at: NodeId = @fromBackingInt(incoming.head);
            const node = try view.node(at);
            const exits = try view.outEdgeRange(at);
            const row = try view.turnRowAt(node, exits.count(), incoming.cls.opp_local);
            const context = state.context();
            var last: core.Label = .{ .edge = state.edge };
            const driven = try core.priceEdge(view, self.kernel, incoming_id, incoming, .forward, .{}, false);
            last.setTraversal(.{
                .destination_only = self.tracker.access.permission.destinationOnly(incoming_class),
                .vehicle_exceptions = try self.tracker.access.exceededOn(incoming_id, incoming, limits),
            }, driven);
            if (state.history & State.half_uturn != 0) last.setHalfUTurn(0);
            for (view.edges[exits.first..exits.end], exits.first.., row) |*next, index, turn| {
                const id: EdgeId = @fromBackingInt(@as(u32, @intCast(index)));
                const following = try self.tracker.advance(context, last, at, id);
                if (following.blocked()) continue;
                const access = try self.tracker.access.evaluateWith(id, next, at, last, .middle, limits);
                if (!access.allowed) continue;
                const movement: core.Transition = .{
                    .node = at,
                    .incoming = incoming_id,
                    .incoming_edge = incoming,
                    .outgoing = id,
                    .outgoing_edge = next,
                    .row = turn,
                    .incoming_access = last.accessState(),
                    .outgoing_access = access.state,
                    .measured_speed = last.measuredSpeed(),
                    .predecessor_dead_end = incoming_class.flags.dead_end or exits.count() == 1,
                    .node_record = node,
                    .edge_range = exits,
                    .incoming_class = incoming_class,
                    .outgoing_class = try view.class(next.cls.class_id),
                };
                if (!try self.kernel.allowedTurn(view, movement, last, .forward)) continue;
                const edge = (try core.priceEdge(view, self.kernel, id, next, .forward, .{}, false)).cost;
                if (edge.cost == std.math.inf(f32)) continue;
                const delay = try core.priceTurn(view, self.kernel, movement, last, .forward, .{});
                if (delay.cost == std.math.inf(f32)) continue;
                const half = if (comptime @hasDecl(K, "halfUTurn")) self.kernel.halfUTurn(node, next, movement.outgoing_class.?, turn) else false;
                try out.append(a, .{ .to = .of(@backingInt(id), following, half), .turn = delay, .edge = edge, .metres = next.geom.len_m });
            }
        }
    };
}
