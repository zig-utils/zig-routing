//! Several graphs behind one server, and which of them a request is about.
//! Each is replaced on its own, with metrics and answers of its own.
const std = @import("std");
const candidates = @import("../snap/search.zig");
const View = @import("../graph/reader.zig").View;
const Bounds = @import("../graph/format.zig").Bounds;
const PointLL = @import("../geo/point.zig").PointLL;
const Arena = @import("../infra/arena.zig").Arena;
const Deadline = @import("../infra/io.zig").Deadline;
const request = @import("request.zig");
const errors = @import("errors.zig");
const Current = @import("dataset.zig").Current;
const Set = u64;

/// The most graphs that a server can have.
pub const most = @bitSizeOf(Set);
/// How much closer a street of another graph may be, in metres. The same
/// street is not in quite the same place in data from different days.
const tolerance = 10;
/// How many points of a trace are looked up where graphs overlap.
const trace_samples = 8;

pub const Region = struct {
    /// Empty for the only graph of a server that does not name it.
    name: []const u8 = "",
    datasets: *Current,
};

pub const Choice = union(enum) {
    /// Released by the caller.
    graph: Current.Pinned,
    failure: errors.Failure,
};

/// The first graph that has all places of the request. A place is matched to
/// streets up to `reach` metres away if it does not say how far.
pub fn choose(regions: []const Region, worker: usize, arena: *Arena, options: *const request.Options, reach: u32, deadline: Deadline) !Choice {
    var pins: [most]Current.Pinned = undefined;
    const held = pins[0..regions.len];
    for (regions, held) |region, *pinned| pinned.* = region.datasets.pin(worker);
    var chosen: ?usize = null;
    defer for (held, 0..) |pinned, i| if (chosen != i) pinned.release();

    var common: Set = every(regions.len);
    var known = true;
    var it: Places = .{ .options = options };
    while (it.next()) |place| {
        if (deadline.expired()) return error.DeadlineExceeded;
        const home = try homes(held, arena, place.*, reach, it.sampled(), deadline);
        known = known and home != 0;
        common &= home;
    }
    if (common == 0) return .{ .failure = if (known) .{ .code = 170, .extra = "locations span multiple graph bundles" } else .{ .code = 171 } };
    chosen = @ctz(common);
    return .{ .graph = held[chosen.?] };
}

fn every(count: usize) Set {
    return if (count >= most) std.math.maxInt(Set) else (@as(Set, 1) << @intCast(count)) - 1;
}

/// The graphs with a street that a place can be matched to. If those of
/// several are near enough, the ones count that have the closest.
fn homes(held: []const Current.Pinned, arena: *Arena, place: request.Location, reach: u32, exact: bool, deadline: Deadline) !Set {
    const point: PointLL = .init(place.lng, place.lat);
    if (!point.inRange()) return 0;
    const cutoff: f64 = @floatFromInt(place.search_cutoff orelse reach);
    var away: [most]f64 = undefined;
    var near: Set = 0;
    for (held, away[0..held.len], 0..) |pinned, *metres, i| {
        metres.* = distanceTo(pinned.dataset.bounds orelse continue, point);
        if (metres.* <= cutoff) near |= @as(Set, 1) << @intCast(i);
    }
    if (!exact or @popCount(near) < 2) return near;

    // The streets of a graph are no closer than its bounds, so most graphs
    // next to the right one need no look.
    var distances: [most]f64 = @splat(std.math.inf(f64));
    var least = std.math.inf(f64);
    var left = near;
    while (left != 0) {
        var next: usize = @ctz(left);
        var others = left;
        while (others != 0) : (others &= others - 1) {
            const i = @ctz(others);
            if (away[i] < away[next]) next = i;
        }
        if (away[next] > least + tolerance) break;
        left &= ~(@as(Set, 1) << @intCast(next));
        distances[next] = try toStreet(&held[next].dataset.bundle.view, arena, point, @intFromFloat(cutoff), deadline);
        least = @min(least, distances[next]);
    }
    var home: Set = 0;
    for (distances[0..held.len], 0..) |distance, i| {
        if (distance <= least + tolerance and distance != std.math.inf(f64)) home |= @as(Set, 1) << @intCast(i);
    }
    // Far from all streets, which the action has its own error for.
    return if (home != 0) home else near;
}

/// How far a point is from the box around a graph.
fn distanceTo(bounds: Bounds, point: PointLL) f64 {
    const fixed = point.toFixed();
    const lat = std.math.clamp(fixed.lat, bounds.south, bounds.north);
    if (bounds.contains(.{ .lng = fixed.lng, .lat = lat })) return point.distance((@TypeOf(fixed){ .lng = fixed.lng, .lat = lat }).toPoint());
    var least = std.math.inf(f64);
    for ([_]i32{ bounds.west, bounds.east }) |lng| least = @min(least, point.distance((@TypeOf(fixed){ .lng = lng, .lat = lat }).toPoint()));
    return least;
}

fn toStreet(view: *const View, arena: *Arena, point: PointLL, cutoff: u32, deadline: Deadline) !f64 {
    const mark = arena.mark();
    defer arena.rewind(mark);
    const found = try candidates.search(view, arena.allocator(), .{ .lat = point.lat, .lng = point.lng, .search_cutoff = cutoff }, .{ .minimum_reachability = 0 }, candidates.NoCost{}, deadline);
    var least = std.math.inf(f64);
    for (found.edges) |edge| least = @min(least, edge.distance);
    return least;
}

/// Everything in a request that has to be on the same graph.
const Places = struct {
    options: *const request.Options,
    list: usize = 0,
    index: usize = 0,

    fn next(self: *Places) ?*const request.Location {
        const lists = self.all();
        while (self.list < lists.len) : (self.list += 1) {
            if (self.index < lists[self.list].len) {
                defer self.index += 1;
                return &lists[self.list][self.index];
            }
            self.index = 0;
        }
        return null;
    }

    fn all(self: *const Places) [4][]const request.Location {
        return .{ self.options.locations, self.options.sources, self.options.targets, self.options.shape };
    }

    /// Whether to look for streets around the place that came last. The
    /// points of a trace are close together.
    fn sampled(self: *const Places) bool {
        const len = self.options.shape.len;
        if (self.list != 3 or len <= trace_samples) return true;
        const last = self.index - 1;
        return last == len - 1 or last % (len / trace_samples) == 0;
    }
};

/// The graphs of a server held at once, for what is not about one of them.
pub const Held = struct {
    pins: []const Current.Pinned,

    pub fn init(a: std.mem.Allocator, regions: []const Region, worker: usize) !Held {
        const pins = try a.alloc(Current.Pinned, regions.len);
        for (regions, pins) |region, *pinned| pinned.* = region.datasets.pin(worker);
        return .{ .pins = pins };
    }

    pub fn release(self: Held) void {
        for (self.pins) |pinned| pinned.release();
    }
};

/// A name that can stand in a path, a query and a label.
pub fn isName(text: []const u8) bool {
    if (text.len == 0 or text.len > 64) return false;
    for (text) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
    return true;
}

test "how far a point is from a graph" {
    const testing = std.testing;
    const box: Bounds = .{ .west = 100_000_000, .south = 500_000_000, .east = 110_000_000, .north = 510_000_000 };
    try testing.expectEqual(0, distanceTo(box, .init(10.5, 50.5)));
    try testing.expectApproxEqAbs(1112, distanceTo(box, .init(10.5, 49.99)), 3);
    try testing.expectApproxEqAbs(708, distanceTo(box, .init(11.01, 50.5)), 3);
    // Across the line where longitudes begin again.
    const pacific: Bounds = .{ .west = 1_799_000_000, .south = 0, .east = -1_799_000_000, .north = 10_000_000 };
    try testing.expectEqual(0, distanceTo(pacific, .init(180, 0.5)));
    try testing.expectApproxEqAbs(1113, distanceTo(pacific, .init(-179.89, 0.5)), 3);
}

test "places of a request" {
    const testing = std.testing;
    const place: request.Location = .{ .lat = 1, .lng = 2 };
    var sources: [2]request.Location = @splat(place);
    var targets: [3]request.Location = @splat(place);
    var options: request.Options = .{ .sources = &sources, .targets = &targets };
    var it: Places = .{ .options = &options };
    var count: usize = 0;
    while (it.next()) |_| count += 1;
    try testing.expectEqual(5, count);

    var trace: [1000]request.Location = @splat(place);
    options = .{ .shape = &trace };
    it = .{ .options = &options };
    var looked: usize = 0;
    count = 0;
    while (it.next()) |_| {
        count += 1;
        looked += @intFromBool(it.sampled());
    }
    try testing.expectEqual(1000, count);
    try testing.expectEqual(trace_samples + 1, looked);
    try testing.expectEqual(0b111, every(3));
    try testing.expectEqual(std.math.maxInt(Set), every(most));
    try testing.expect(isName("us-west_2") and !isName("") and !isName("a b") and !isName("a/../b"));
}
