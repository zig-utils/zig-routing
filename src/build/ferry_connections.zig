// Ported from src/mjolnir/ferry_connections.cc (Valhalla 3.9.3).
//
// The way to a ferry often leads over streets that say `access=customers`,
// although everybody who takes the ferry has to use them. Upstream looks for
// the way from the ferry to a primary road and no longer treats its streets
// as private. It moves them up a level of its hierarchy as well, which this
// graph does not have.
const std = @import("std");
const graph = @import("../graph/constants.zig");
const io = @import("../infra/io.zig");
const Allocator = std.mem.Allocator;

pub const vehicular: u16 = @bitCast(graph.AccessMask{ .auto = true, .truck = true, .moped = true, .motorcycle = true, .taxi = true, .bus = true, .hov = true });
const no_label = std.math.maxInt(u32);
/// A road of this class or above ends the search.
const main_road = @backingInt(graph.RoadClass.primary);
const private_seconds = 300;
const short_ferry_m = 2000;
const enough_nodes = 400;

/// A street as seen from one of its two junctions.
pub const Arc = struct {
    ref: u32,
    head: u32,
    way: i64,
    road_class: graph.RoadClass,
    /// A ferry or a car train that takes a vehicle.
    ferry: bool,
    link: bool,
    /// An ordinary road, ramp or service road.
    road: bool,
    private: bool,
    /// Vehicles that may leave the junction and arrive at it.
    outbound: u16,
    inbound: u16,
    kph: u8,
    metres: f64,

    fn segment(self: Arc) u32 {
        return self.ref / 2;
    }
};

pub const Streets = std.AutoHashMapUnmanaged(u32, void);

const Label = struct {
    node: u32,
    /// The label before it, and the way between the two.
    before: u32,
    way: i64,
    seconds: f32,
    private: bool,
    access: u16,
};

const Pending = struct {
    seconds: f32,
    label: u32,

    fn before(_: void, a: Pending, b: Pending) std.math.Order {
        const order = std.math.order(a.seconds, b.seconds);
        return if (order == .eq) std.math.order(a.label, b.label) else order;
    }
};

/// The segments that no longer count as private. `source` has
/// `ferryArcs(node, list, a)` with every street at a junction, and
/// `nodeAccess(node)`. `ends` are the junctions at which ferries land.
pub fn open(a: Allocator, source: anytype, ends: []const u32, deadline: io.Deadline) !Streets {
    var self: Search(@TypeOf(source)) = .{ .a = a, .source = source, .deadline = deadline };
    defer self.deinit();
    errdefer self.opened.deinit(a);
    for (ends) |node| {
        if (deadline.expired()) return error.DeadlineExceeded;
        try self.landing(node);
    }
    return self.opened;
}

fn Search(comptime Source: type) type {
    return struct {
        const Self = @This();
        const State = struct { label: u32, settled: bool = false };

        a: Allocator,
        source: Source,
        deadline: io.Deadline,
        opened: Streets = .empty,
        here: std.ArrayList(Arc) = .empty,
        arcs: std.ArrayList(Arc) = .empty,
        labels: std.ArrayList(Label) = .empty,
        states: std.AutoHashMapUnmanaged(u32, State) = .empty,
        pending: std.PriorityQueue(Pending, void, Pending.before) = .initContext({}),

        fn deinit(self: *Self) void {
            self.here.deinit(self.a);
            self.arcs.deinit(self.a);
            self.labels.deinit(self.a);
            self.states.deinit(self.a);
            self.pending.deinit(self.a);
        }

        fn look(self: *Self, node: u32, out: *std.ArrayList(Arc)) !void {
            out.clearRetainingCapacity();
            try self.source.ferryArcs(node, out, self.a);
        }

        fn landing(self: *Self, node: u32) !void {
            try self.look(node, &self.here);
            const here = self.here.items;
            if (!onLand(here) or reachesMainRoad(here) or try self.shortFerry(here)) return;
            for (here) |arc| {
                if (arc.ferry or (arc.outbound | arc.inbound) == 0) continue;
                const upgrade = arc.private and @backingInt(arc.road_class) > main_road;
                if (arc.outbound == arc.inbound) {
                    const arriving = try self.path(node, arc, true);
                    const leaving = try self.path(node, arc, false);
                    if (upgrade and arriving and leaving) try self.opened.put(self.a, arc.segment(), {});
                } else if (try self.path(node, arc, arc.inbound != 0) and upgrade) {
                    try self.opened.put(self.a, arc.segment(), {});
                }
            }
        }

        fn onLand(arcs: []const Arc) bool {
            for (arcs) |arc| if (!arc.ferry and (arc.outbound | arc.inbound) != 0) return true;
            return false;
        }

        fn reachesMainRoad(arcs: []const Arc) bool {
            for (arcs) |arc| {
                if (!arc.ferry and !arc.link and (arc.outbound | arc.inbound) != 0 and @backingInt(arc.road_class) <= main_road) return true;
            }
            return false;
        }

        /// One crossing of a river, without another ferry at either side.
        fn shortFerry(self: *Self, here: []const Arc) !bool {
            var short = false;
            for (here) |ferry| {
                if (!ferry.ferry) continue;
                for (here) |other| if (other.ferry and other.segment() != ferry.segment()) return false;
                try self.look(ferry.head, &self.arcs);
                for (self.arcs.items) |other| if (other.ferry and other.segment() != ferry.segment()) return false;
                if (!onLand(self.arcs.items)) short = false else if (ferry.metres < short_ferry_m) short = true;
            }
            return short;
        }

        /// Opens the quickest way between the far end of `first` and a main
        /// road, for one kind of vehicle after the other until each has one.
        /// False if some kind of vehicle that is left has none at all.
        fn path(self: *Self, start: u32, first: Arc, inbound: bool) !bool {
            var before: u16 = vehicular;
            var after: u16 = 0;
            while (after != vehicular and before != after) {
                before = after;
                var last = try self.search(start, first, inbound, vehicular ^ before) orelse return false;
                after |= self.labels.items[last].access;
                while (self.labels.items[last].node != first.head) {
                    if (self.deadline.expired()) return error.DeadlineExceeded;
                    const label = self.labels.items[last];
                    const previous = self.labels.items[label.before].node;
                    try self.look(label.node, &self.arcs);
                    for (self.arcs.items) |arc| {
                        if (arc.way == label.way and arc.head == previous and @backingInt(arc.road_class) > main_road)
                            try self.opened.put(self.a, arc.segment(), {});
                    }
                    last = label.before;
                }
            }
            return true;
        }

        /// The label of the last junction with a main road among the first few
        /// hundred. The road at the ferry itself is often one, with small
        /// streets behind it.
        fn search(self: *Self, start: u32, first: Arc, inbound: bool, wanted: u16) !?u32 {
            self.labels.clearRetainingCapacity();
            self.states.clearRetainingCapacity();
            self.pending.clearRetainingCapacity();
            try self.reach(.{ .node = first.head, .before = no_label, .way = 0, .seconds = 0, .private = first.private, .access = vehicular });
            var found: ?u32 = null;
            var settled: usize = 0;
            while (self.pending.pop()) |next| {
                if (settled % 64 == 0 and self.deadline.expired()) return error.DeadlineExceeded;
                const label = self.labels.items[next.label];
                if (self.states.get(label.node).?.settled) continue;
                const access = label.access & self.source.nodeAccess(label.node);
                if (access & wanted == 0) continue;
                try self.look(label.node, &self.arcs);
                if (reachesMainRoad(self.arcs.items)) {
                    found = next.label;
                    if (settled > enough_nodes) break;
                }
                settled += 1;
                try self.states.put(self.a, label.node, .{ .label = next.label, .settled = true });
                for (self.arcs.items) |arc| {
                    if (arc.ferry or !arc.road or arc.head == start or arc.head == label.node) continue;
                    const through = access & if (inbound) arc.inbound else arc.outbound;
                    if (through & wanted == 0) continue;
                    const penalty: f32 = if (arc.private and !(first.private and label.private)) private_seconds else 0;
                    const seconds = label.seconds + @as(f32, @floatCast(arc.metres * 3.6)) / @as(f32, @floatFromInt(@max(arc.kph, 1))) + penalty;
                    if (self.states.get(arc.head)) |state| {
                        if (state.settled or self.labels.items[state.label].seconds < seconds) continue;
                    }
                    try self.reach(.{ .node = arc.head, .before = next.label, .way = arc.way, .seconds = seconds, .private = arc.private, .access = through });
                }
            }
            return found;
        }

        fn reach(self: *Self, label: Label) !void {
            const index = std.math.cast(u32, self.labels.items.len) orelse return error.TooManySearchLabels;
            try self.labels.append(self.a, label);
            try self.states.put(self.a, label.node, .{ .label = index });
            try self.pending.push(self.a, .{ .seconds = label.seconds, .label = index });
        }
    };
}
