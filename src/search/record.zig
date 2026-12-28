// Ported from the expansion callbacks of src/thor/unidirectional_astar.cc,
// src/thor/dijkstras.cc and src/thor/costmatrix.cc (Valhalla 3.9.3).
//! Which edges the searches of a request looked at, for /expansion.
//!
//! A search keeps a label for every edge it reaches, so it only has to tell
//! which label it settles. Without a recorder that is one branch per settled
//! label.
const std = @import("std");
const search = @import("search.zig");
const Flow = @import("../graph/speed.zig").Flow;

pub const Event = struct {
    edge: u32,
    /// `search.no_index` where a path begins.
    previous: u32,
    cost: f32,
    secs: f32,
    metres: u32,
    /// The source or target that a matrix searched from.
    tree: u32,
    settled: bool,
    reverse: bool,
    sources: Flow,
};

/// Its memory must outlive the searches, which rewind their own.
pub const Recorder = struct {
    a: std.mem.Allocator,
    events: std.ArrayList(Event) = .empty,
    /// Leave out the edges that were only reached.
    settled_only: bool = false,
    tree: u32 = 0,
    reverse: bool = false,
    /// How many labels of the running search are in `events`.
    seen: usize = 0,

    pub fn begin(self: *Recorder, direction: search.Direction) void {
        self.reverse = direction == .reverse;
        self.seen = 0;
    }

    /// Every label is made before a later one is settled, so none is missed.
    pub noinline fn settle(self: *Recorder, labels: []const search.Label, index: u32) !void {
        if (!self.settled_only) for (labels[self.seen..]) |label| try self.add(labels, label, false);
        self.seen = labels.len;
        try self.add(labels, labels[index], true);
    }

    fn add(self: *Recorder, labels: []const search.Label, label: search.Label, settled: bool) !void {
        // The first label can be a placeholder for excluded edges.
        if (label.edge == search.no_index) return;
        try self.events.append(self.a, .{
            .edge = label.edge,
            .previous = if (label.pred == search.no_index) search.no_index else labels[label.pred].edge,
            .cost = label.cost,
            .secs = label.secs,
            .metres = label.dist_m,
            .tree = self.tree,
            .settled = settled,
            .reverse = self.reverse,
            .sources = label.speedSources(),
        });
    }
};
