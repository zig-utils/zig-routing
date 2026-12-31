// Ported from src/loki/route_action.cc and src/baldr/connectivity_map.cc (Valhalla 3.9.3).
const std = @import("std");
const candidates = @import("search.zig");
const reach = @import("reach.zig");
const request = @import("../api/request.zig");
const errors = @import("../api/errors.zig");
const graph = @import("../graph/root.zig");
const paged = @import("../search/paged.zig");
const io = @import("../infra/io.zig");
const Deadline = io.Deadline;
const Allocator = std.mem.Allocator;

/// Places share what is known about the reach of streets until it takes more
/// than this.
const kept_bytes = 4 * 1024 * 1024;

pub const Result = union(enum) {
    ok: []const candidates.PathLocation,
    failure: errors.Failure,
};

/// Prepare route locations with a shared reach cache. Matching a weak
/// component is a necessary condition. Directional routing still depends on
/// costing, restrictions and the path search. `blocks` tells apart the two
/// errors for places that no street connects.
pub fn route(view: *const graph.reader.View, arena: Allocator, locations: []const request.Location, defaults: candidates.Defaults, costing: anytype, blocks: ?*graph.blocks.Blocks, deadline: Deadline) !Result {
    const result = try correlate(view, arena, locations, defaults, costing, deadline);
    if (result == .ok) if (try separate(view, arena, result.ok, blocks, deadline)) |failure| return .{ .failure = failure };
    return result;
}

/// What a request answers with if no street connects its places.
pub fn separate(view: *const graph.reader.View, arena: Allocator, found: []const candidates.PathLocation, blocks: ?*graph.blocks.Blocks, deadline: Deadline) !?errors.Failure {
    if (view.components == null or try connected(view, arena, found, deadline)) return null;
    return .{ .code = if (try neighbours(view, arena, found, blocks, deadline)) 442 else 170 };
}

/// Whether one block of tiles with streets holds an edge of every location.
fn neighbours(view: *const graph.reader.View, arena: Allocator, locations: []const candidates.PathLocation, blocks: ?*graph.blocks.Blocks, deadline: Deadline) !bool {
    const known = blocks orelse return false;
    const lookup = try known.of(view.coordinates orelse return false, deadline);
    var shared: std.ArrayList(u32) = .empty;
    for (locations, 0..) |location, index| {
        var here: std.ArrayList(u32) = .empty;
        for ([_][]const candidates.PathEdge{ location.edges, location.filtered_edges }) |edges| {
            for (edges) |candidate| {
                if (deadline.expired()) return error.DeadlineExceeded;
                const block = lookup.at(candidate.projected.toFixed()) orelse continue;
                if (index > 0 and std.mem.indexOfScalar(u32, shared.items, block) == null) continue;
                if (std.mem.indexOfScalar(u32, here.items, block) == null) try here.append(arena, block);
            }
        }
        if (here.items.len == 0) return false;
        shared = here;
    }
    return true;
}

/// Correlate locations for searches that can reach a different street
/// component through a scheduled service.
pub fn correlate(view: *const graph.reader.View, arena: Allocator, locations: []const request.Location, defaults: candidates.Defaults, costing: anytype, deadline: Deadline) !Result {
    if (locations.len < 2) return .{ .failure = .{ .code = 120 } };
    return each(view, arena, locations, defaults, costing, deadline);
}

/// Correlate any number of locations, which need not reach each other.
pub fn each(view: *const graph.reader.View, arena: Allocator, locations: []const request.Location, defaults: candidates.Defaults, costing: anytype, deadline: Deadline) !Result {
    var limit: u32 = 0;
    for (locations) |location| {
        if (deadline.expired()) return error.DeadlineExceeded;
        const limits = candidates.thresholds(location, defaults);
        limit = @max(limit, limits.inbound, limits.outbound);
    }
    const results = try arena.alloc(candidates.PathLocation, locations.len);
    // A place far from any street looks through tens of thousands of cells,
    // so what the search for a place leaves behind is taken back.
    var scratch: std.heap.ArenaAllocator = .init(arena);
    defer scratch.deinit();
    var finder: reach.Finder = .{ .view = view, .arena = scratch.allocator(), .limit = limit, .deadline = deadline };
    for (locations, results) |location, *result| {
        if (scratch.queryCapacity() > kept_bytes) {
            _ = scratch.reset(.retain_capacity);
            finder = .{ .view = view, .arena = scratch.allocator(), .limit = limit, .deadline = deadline };
        }
        result.* = candidates.searchWithReach(&finder, location, defaults, costing) catch |err| switch (err) {
            error.InvalidCoordinate => return .{ .failure = .{ .code = 171 } },
            else => return err,
        };
        if (result.edges.len == 0 and result.filtered_edges.len == 0)
            return .{ .failure = .{ .code = 171 } };
        if (view.recent) |recent| recent.note(view.edges[@backingInt((if (result.edges.len != 0) result.edges else result.filtered_edges)[0].id)].head, now());
        result.edges = try arena.dupe(candidates.PathEdge, result.edges);
        result.filtered_edges = try arena.dupe(candidates.PathEdge, result.filtered_edges);
    }
    return .{ .ok = results };
}

/// In minutes since 1970, which is all that a list of recent places needs.
fn now() u32 {
    return std.math.lossyCast(u32, @divFloor(io.wallSeconds(), std.time.s_per_min));
}

/// Tell for every pair of a source and a target whether no street leads from
/// one to the other, by source, then by target. Null when the graph does not
/// say.
pub fn apart(view: *const graph.reader.View, arena: Allocator, sources: []const candidates.PathLocation, targets: []const candidates.PathLocation, deadline: Deadline) !?[]const bool {
    if (view.components == null) return null;
    const out = try arena.alloc(bool, try std.math.mul(usize, sources.len, targets.len));
    const ends = try arena.alloc([]const u32, targets.len);
    for (targets, ends) |location, *end| end.* = try componentsOf(view, arena, location, deadline);
    for (sources, 0..) |location, source| {
        const start = try componentsOf(view, arena, location, deadline);
        for (ends, out[source * targets.len ..][0..targets.len]) |end, *cell| {
            if (deadline.expired()) return error.DeadlineExceeded;
            cell.* = std.mem.indexOfAny(u32, start, end) == null;
        }
    }
    return out;
}

/// The street components that a location was matched to, each once.
fn componentsOf(view: *const graph.reader.View, arena: Allocator, location: candidates.PathLocation, deadline: Deadline) ![]const u32 {
    var found: std.ArrayList(u32) = .empty;
    for ([_][]const candidates.PathEdge{ location.edges, location.filtered_edges }) |edges| {
        for (edges) |candidate| {
            if (deadline.expired()) return error.DeadlineExceeded;
            const component = try view.component(@fromBackingInt((try view.edge(candidate.id)).head));
            if (std.mem.indexOfScalar(u32, found.items, component) == null) try found.append(arena, component);
        }
    }
    return found.items;
}

fn connected(view: *const graph.reader.View, arena: Allocator, locations: []const candidates.PathLocation, deadline: Deadline) !bool {
    var marks: paged.Array(usize, 0) = .{};
    for (locations, 0..) |location, index| {
        var matched = false;
        for ([_][]const candidates.PathEdge{ location.edges, location.filtered_edges }) |edges| {
            for (edges) |candidate| {
                if (deadline.expired()) return error.DeadlineExceeded;
                const arc = try view.edge(candidate.id);
                const component = try view.component(@fromBackingInt(arc.head));
                if (marks.get(component) != index) continue;
                (try marks.at(arena, component)).* = index + 1;
                matched = true;
            }
        }
        if (!matched) return false;
    }
    return true;
}
