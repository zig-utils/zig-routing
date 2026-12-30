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

/// The first graph that has all places of the request.
pub fn choose(regions: []const Region, worker: usize, arena: *Arena, options: *const request.Options, deadline: Deadline) !Choice {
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
        const home = try homes(held, arena, .init(place.lng, place.lat), it.sampled(), deadline);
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

/// The graphs that have the streets around a point. Their bounds often
/// overlap, and then those count that have the street next to it.
fn homes(held: []const Current.Pinned, arena: *Arena, point: PointLL, exact: bool, deadline: Deadline) !Set {
    if (!point.inRange()) return 0;
    var covering: Set = 0;
    for (held, 0..) |pinned, i| {
        const bounds = pinned.dataset.bounds orelse continue;
        if (bounds.contains(point.toFixed())) covering |= @as(Set, 1) << @intCast(i);
    }
    if (!exact or @popCount(covering) < 2) return covering;

    var distances: [most]f64 = @splat(std.math.inf(f64));
    var least = std.math.inf(f64);
    for (held, distances[0..held.len], 0..) |pinned, *distance, i| {
        if (covering >> @intCast(i) & 1 == 0) continue;
        distance.* = try toStreet(&pinned.dataset.bundle.view, arena, point, deadline);
        least = @min(least, distance.*);
    }
    var home: Set = 0;
    for (distances, 0..) |distance, i| {
        if (distance <= least + tolerance and distance != std.math.inf(f64)) home |= @as(Set, 1) << @intCast(i);
    }
    // Far from all streets, which the action has its own error for.
    return if (home != 0) home else covering;
}

fn toStreet(view: *const View, arena: *Arena, point: PointLL, deadline: Deadline) !f64 {
    const mark = arena.mark();
    defer arena.rewind(mark);
    const found = try candidates.search(view, arena.allocator(), .{ .lat = point.lat, .lng = point.lng }, .{ .minimum_reachability = 0 }, candidates.NoCost{}, deadline);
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
