//! Lower bounds for trips that start among live speeds, which fade within an
//! hour. There is a metric for each of a few windows: what an edge costs at
//! least until so many seconds from now. A shorter window knows more of the
//! traffic.
//!
//! A route that costs no more than a known limit passes a node early, if much
//! of the way is still ahead of it. An arc may take the shortest window that
//! ends after the last moment at which such a route can be at the end of the
//! arc. What the arc stands for was then driven within the window.
//!
//! This is an experiment and no proven bound: the last moment follows from
//! what a second costs at least, but a turn also takes seconds that cost
//! nothing. A route with many of those can be later.
//!
//! Reference: Werner and Zeitz, Combining Predicted and Live Traffic with
//! Time-Dependent A* Potentials. There the windows are the same everywhere.
const std = @import("std");
const cch = @import("cch.zig");
const metric = @import("metric.zig");
const metric_file = @import("metric_file.zig");
const potential = @import("potential.zig");
const compiled = @import("../costing/compiled.zig");
const memory = @import("../infra/arena.zig");
const paged = @import("../search/paged.zig");

pub const Window = struct {
    weights: metric_file.View,
    /// It holds until so long from now.
    seconds: u32,
};

pub const Windows = struct {
    /// From the shortest to the longest. The metric for any time comes on top.
    list: []const Window,
    /// How long after now the trip starts.
    offset: f64 = 0,
    /// What a second on an edge costs at least. Turns may take more time.
    second_cost: f64,
    /// What the best route costs at most. Others may get any bound.
    limit: f64 = std.math.inf(f64),

    /// When a route within the limit is at the latest at a place from where
    /// it pays at least `ahead`.
    fn latest(self: Windows, ahead: f64) f64 {
        return self.offset + @max(0, self.limit - ahead) / self.second_cost;
    }

    /// The end of the trip, for the edges around it.
    pub fn end(self: Windows) f64 {
        return self.latest(0);
    }
};

pub const Fading = struct {
    const Memo = paged.EdgeStatus(u32);

    topology: *const cch.View,
    /// The bound for any time.
    usual: potential.Potential,
    windows: Windows,
    pool: memory.PagePool(16 * 1024),
    /// As in `potential.Potential`.
    swept: Memo,
    known: Memo,
    /// Which window the arcs to a node take, plus one. The last is `usual`.
    choices: Memo,
    stack: []u32,

    pub fn init(arena: *memory.Arena, topology: *const cch.View, usual: metric_file.View, windows: Windows, seeds: []const potential.Seed) !Fading {
        for (windows.list) |window| {
            if (window.weights.topology_hash != topology.header.topology_hash or window.weights.up.len != topology.heads.len or
                window.weights.down.len != topology.heads.len) return error.MetricMismatch;
        }
        const a = arena.allocator();
        const nodes = topology.header.node_count;
        var self: Fading = .{
            .topology = topology,
            .usual = try .init(arena, topology, usual, .to_target, seeds),
            .windows = windows,
            .pool = .init(arena),
            .swept = try .init(a, nodes),
            .known = try .init(a, nodes),
            .choices = try .init(a, nodes),
            .stack = try a.alloc(u32, topology.header.level_count),
        };
        var path: std.ArrayList(u32) = .empty;
        for (seeds) |seed| {
            var next: ?u32 = seed.node;
            while (next) |node| : (next = topology.parent(node)) {
                const slot = try self.swept.at(&self.pool, node);
                if (slot.* != 0) break;
                slot.* = metric.no_path;
                try path.append(a, node);
            }
        }
        for (seeds) |seed| try self.improve(seed.node, seed.ticks);
        std.mem.sortUnstable(u32, path.items, {}, std.sort.asc(u32));
        for (path.items) |node| {
            const here = potential.Potential.load(self.swept.get(node));
            if (here == metric.no_path) continue;
            const first = topology.first_up[node];
            const end = topology.first_up[node + 1];
            const weights = self.weightsFor(try self.choose(node), .down)[first..end];
            for (topology.heads[first..end], weights) |head, weight| {
                const ticks = metric_file.unpack(weight);
                if (ticks != metric.no_path) try self.improve(head, metric.add(here, ticks));
            }
        }
        return self;
    }

    fn improve(self: *Fading, node: u32, ticks: metric.Weight) !void {
        const slot = try self.swept.at(&self.pool, node);
        slot.* = @min(slot.*, potential.Potential.store(@min(ticks, metric.greatest)));
    }

    fn weightsFor(self: *const Fading, choice: usize, comptime way: enum { up, down }) []const metric_file.Small {
        if (choice < self.windows.list.len) return @field(self.windows.list[choice].weights, @tagName(way));
        return if (way == .up) self.usual.climb else self.usual.descend;
    }

    fn choose(self: *Fading, node: u32) !usize {
        const slot = try self.choices.at(&self.pool, node);
        if (slot.* == 0) {
            const ticks = try self.usual.get(node);
            const latest = self.windows.latest(@as(f64, @floatFromInt(ticks)) / compiled.ticks_per_cost);
            const choice = for (self.windows.list, 0..) |window, i| {
                if (@as(f64, @floatFromInt(window.seconds)) >= latest) break i;
            } else self.windows.list.len;
            slot.* = @intCast(choice + 1);
        }
        return slot.* - 1;
    }

    /// The least cost in ticks, or `metric.no_path`.
    pub fn get(self: *Fading, node: u32) !metric.Weight {
        const Plain = potential.Potential;
        const stored = self.known.get(node);
        if (stored != 0) return Plain.load(stored);
        var depth: usize = 0;
        var next: ?u32 = node;
        while (next) |unknown| : (next = self.topology.parent(unknown)) {
            if (self.known.get(unknown) != 0) break;
            self.stack[depth] = unknown;
            depth += 1;
        }
        var result: metric.Weight = metric.no_path;
        while (depth > 0) {
            depth -= 1;
            const at = self.stack[depth];
            const first = self.topology.first_up[at];
            const end = self.topology.first_up[at + 1];
            const swept = self.swept.get(at);
            result = if (swept == 0) metric.no_path else Plain.load(swept);
            for (self.topology.heads[first..end], first..) |head, arc| {
                const weights = self.weightsFor(try self.choose(head), .up);
                result = @min(result, metric.add(metric_file.unpack(weights[arc]), Plain.load(self.known.get(head))));
            }
            (try self.known.at(&self.pool, at)).* = Plain.store(result);
        }
        return result;
    }
};
