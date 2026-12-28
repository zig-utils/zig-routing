// Ported from src/thor/centroid.cc and valhalla/thor/centroid.h (Valhalla 3.9.3).
//! The street where paths from several places meet: the first one that the
//! searches from all places have settled, in either direction. No other street
//! lets the last of them arrive at a lower cost.
//!
//! Valhalla runs all searches in one queue. We run them one after another up
//! to a common cost, which finds the same street with the labels of only one
//! search in memory. If none is found, the cost doubles.
const std = @import("std");
const graph = @import("../graph/root.zig");
const memory = @import("../infra/arena.zig");
const core = @import("search.zig");
const endpoints = @import("endpoints.zig");
const paged = @import("paged.zig");
const EdgeId = graph.format.EdgeId;
const View = graph.reader.View;

pub const Origin = struct {
    seeds: []const endpoints.Candidate,
    timing: core.Timing = .{},
};

/// Returns the smaller ID of the street's two edges. `guess` is a cost to try
/// first. `engine` is a `core.Search`, `potential` has to be zero everywhere,
/// and `arena` is left as it was.
pub fn find(engine: anytype, arena: *memory.Arena, kernel: anytype, origins: []const Origin, excluded: []const core.ExcludedEdge, guess: f32, potential: anytype, control: core.Control) !EdgeId {
    std.debug.assert(origins.len != 0 and engine.watch == null);
    defer engine.watch = null;
    var limit = @max(guess, 60);
    while (true) : (limit *= 2) {
        var storage = memory.Arena.init(arena.backing, arena.options);
        defer storage.deinit();
        var finder: Finder = .{ .view = engine.view, .a = storage.allocator(), .limit = limit, .last = origins.len - 1 };
        engine.watch = .{ .meeting = &finder };
        for (origins, 0..) |origin, turn| {
            const point = arena.mark();
            defer arena.rewind(point);
            finder.turn = @intCast(turn);
            _ = engine.runPartial(arena, kernel, .{
                .starts = origin.seeds,
                .targets = &.{},
                .timing = origin.timing,
                .excluded = excluded,
            }, potential, control) catch |err| switch (err) {
                // Either the watcher saw enough or there is nothing left.
                error.Stopped, error.NoPath => {},
                else => return err,
            };
        }
        if (finder.best) |edge| return edge;
        // Every place that can be reached was, and none of them by all.
        if (!finder.cut) return error.NoPath;
    }
}

pub const Finder = struct {
    /// How many of the searches came by so far, and the highest cost at which
    /// one of them did.
    const Meeting = struct { count: u32 = 0, cost: f32 = 0 };

    view: *const View,
    a: std.mem.Allocator,
    limit: f32,
    last: usize,
    turn: u32 = 0,
    streets: paged.Array(Meeting, .{}) = .{},
    best: ?EdgeId = null,
    cost: f32 = std.math.inf(f32),
    /// Whether a search stopped at the limit.
    cut: bool = false,

    /// Labels come in the order of their costs.
    pub fn settle(self: *Finder, label: core.Label, cuts: []const core.Cut) !void {
        if (label.cost > self.limit) {
            self.cut = true;
            return error.Stopped;
        }
        if (label.cost > self.cost) return error.Stopped;
        // A path that begins past the middle of its street does not lead there.
        if (label.cut(cuts).begin > 0.5) return;
        const street = @min(label.edge, @backingInt(try self.view.oppEdge(label.edgeId())));
        // Only streets that all earlier searches know can be the one.
        if (self.streets.get(street).count != self.turn) return;
        const meeting = try self.streets.at(self.a, street);
        meeting.count += 1;
        meeting.cost = @max(meeting.cost, label.cost);
        if (self.turn != self.last) return;
        const best = if (self.best) |known| @backingInt(known) else std.math.maxInt(u32);
        if (meeting.cost < self.cost or (meeting.cost == self.cost and street < best)) {
            self.best = @fromBackingInt(street);
            self.cost = meeting.cost;
        }
    }
};
