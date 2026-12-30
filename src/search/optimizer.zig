// Ported from src/thor/optimizer.cc and valhalla/thor/optimizer.h (Valhalla 3.9.3).
//! The order in which to visit places, by simulated annealing. The first and
//! the last place stay where they are.
//!
//! Valhalla starts from a random order. We start from the one that was asked
//! for, so an answer repeats, and it never costs more than that order.

const std = @import("std");
const Control = @import("search.zig").Control;

/// What a pair without a route costs. Valhalla's 99,999,999 is no `f32` and becomes this.
pub const unreachable_cost: f32 = 100_000_000;

/// How fast the temperature falls between two steps.
const cooling_rate: f32 = 0.93;
const most_steps = 100;

/// Three places inside of the tour, in its order.
const Alteration = struct {
    start: usize,
    mid: usize,
    end: usize,
    /// Reverse all from `start` to `end`, or else rotate them so that `mid` comes first.
    reverse: bool,
};

/// `costs` has a row for each place with the costs to all places. Returns the
/// places by their index in the order to visit them. `a` is an arena.
pub fn solve(a: std.mem.Allocator, count: usize, costs: []const f32, control: Control) error{ OutOfMemory, Cancelled }![]u32 {
    std.debug.assert(costs.len == count * count);
    const tour = try a.alloc(u32, count);
    for (tour, 0..) |*place, i| place.* = @intCast(i);
    if (count < 4) return tour;
    const best = try a.dupe(u32, tour);
    var solver: Solver = .{ .costs = costs, .tour = tour, .best = best, .best_cost = 0, .random = .init(0) };
    solver.best_cost = solver.cost(tour);
    if (count == 4) {
        // The only other order.
        std.mem.swap(u32, &tour[1], &tour[2]);
        return if (solver.cost(tour) < solver.best_cost) tour else best;
    }
    var temperature = solver.best_cost / @as(f32, @floatFromInt(count));
    for (0..most_steps) |_| {
        if (try solver.anneal(temperature, control) == 0) break;
        temperature *= cooling_rate;
    }
    return best;
}

const Solver = struct {
    costs: []const f32,
    tour: []u32,
    best: []u32,
    best_cost: f32,
    random: std.Random.DefaultPrng,

    /// Returns how many alterations were made.
    fn anneal(self: *Solver, temperature: f32, control: Control) error{Cancelled}!usize {
        const count = self.tour.len;
        var successes: usize = 0;
        for (0..400 * count) |i| {
            if (i % 1024 == 0) try control.check();
            const alteration = self.pick();
            const difference = self.differenceOf(alteration);
            // A worse tour is taken now and then, and more rarely as it gets
            // colder, to find a way out of a local optimum.
            if (difference >= 0 and !(self.chance() < @exp(-difference / temperature))) continue;
            const range = self.tour[alteration.start .. alteration.end + 1];
            if (alteration.reverse) std.mem.reverse(u32, range) else std.mem.rotate(u32, range, alteration.mid - alteration.start);
            successes += 1;
            const total = self.cost(self.tour);
            if (total < self.best_cost) {
                self.best_cost = total;
                @memcpy(self.best, self.tour);
            }
            if (successes >= 40 * count) break;
        }
        return successes;
    }

    /// At least 0 and less than 1.
    fn chance(self: *Solver) f32 {
        return self.random.random().float(f32);
    }

    fn pick(self: *Solver) Alteration {
        var at: [3]usize = undefined;
        while (true) {
            for (&at) |*place| place.* = 1 + self.random.random().uintLessThan(usize, self.tour.len - 2);
            if (at[0] != at[1] and at[0] != at[2] and at[1] != at[2]) break;
        }
        std.mem.sort(usize, &at, {}, std.sort.asc(usize));
        return .{ .start = at[0], .mid = at[1], .end = at[2], .reverse = self.chance() < 0.5 };
    }

    fn between(self: *const Solver, from: u32, to: u32) f32 {
        return self.costs[from * self.tour.len + to];
    }

    fn cost(self: *const Solver, tour: []const u32) f32 {
        var total: f32 = 0;
        for (tour[0 .. tour.len - 1], tour[1..]) |from, to| total += self.between(from, to);
        return total;
    }

    /// By how much an alteration changes the cost, over the number of places.
    fn differenceOf(self: *const Solver, alteration: Alteration) f32 {
        const tour = self.tour;
        const start = alteration.start;
        const end = alteration.end;
        var change: f32 = 0;
        if (alteration.reverse) {
            for (start - 1..end + 1) |i| change -= self.between(tour[i], tour[i + 1]);
            change += self.between(tour[start - 1], tour[end]) + self.between(tour[start], tour[end + 1]);
            for (start..end) |i| change += self.between(tour[i + 1], tour[i]);
        } else {
            const mid = alteration.mid;
            change -= self.between(tour[start - 1], tour[start]) + self.between(tour[end], tour[end + 1]) + self.between(tour[mid - 1], tour[mid]);
            change += self.between(tour[start - 1], tour[mid]) + self.between(tour[end], tour[start]) + self.between(tour[mid - 1], tour[end + 1]);
        }
        return change / @as(f32, @floatFromInt(tour.len));
    }
};

const testing = std.testing;

// test/optimizer.cc: Basic.
test "eleven places" {
    const costs = [_]f32{
        0,    3036, 707,  956,  318,  1934, 355,  1170, 1286, 3171, 2133,
        2978, 0,    2664, 3613, 3102, 2011, 3139, 3846, 1764, 2050, 1143,
        638,  2638, 0,    1295, 763,  1536, 800,  1528, 888,  2773, 1735,
        940,  3457, 1281, 0,    582,  2450, 630,  655,  1796, 3681, 2643,
        357,  3037, 708,  637,  0,    1935, 47,   851,  1286, 3171, 2133,
        1839, 2004, 1525, 2480, 1963, 0,    2000, 2713, 690,  2578, 1100,
        387,  3066, 737,  715,  77,   1964, 0,    928,  1316, 3201, 2163,
        1129, 3803, 1537, 682,  769,  2707, 819,  0,    2052, 3230, 2899,
        1214, 1750, 900,  1849, 1338, 634,  1375, 2082, 0,    1907, 846,
        3128, 2036, 2814, 3763, 3252, 2549, 3290, 3228, 1914, 0,    2010,
        2068, 1133, 1754, 2704, 2193, 1102, 2230, 2937, 854,  2000, 0,
    };
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const order = try solve(storage.allocator(), 11, &costs, .{});
    try testing.expectEqualSlices(u32, &.{ 0, 3, 7, 4, 6, 2, 8, 5, 9, 1, 10 }, order);
}

/// The least cost of all orders of `tour[from..]` but its last place.
fn cheapest(solver: *const Solver, tour: []u32, from: usize) f32 {
    if (from + 1 == tour.len) return solver.cost(tour);
    var least = std.math.inf(f32);
    for (from..tour.len - 1) |i| {
        std.mem.swap(u32, &tour[from], &tour[i]);
        least = @min(least, cheapest(solver, tour, from + 1));
        std.mem.swap(u32, &tour[from], &tour[i]);
    }
    return least;
}

test "no order of a few places is cheaper" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var random: std.Random.DefaultPrng = .init(168);
    const r = random.random();
    for (0..150) |round| {
        _ = storage.reset(.retain_capacity);
        const count = 2 + round % 7;
        const costs = try a.alloc(f32, count * count);
        // Places in a plane where the ways differ by direction, and any costs at all.
        const points = try a.alloc([2]f32, count);
        for (points) |*point| point.* = .{ r.float(f32) * 1000, r.float(f32) * 1000 };
        for (costs, 0..) |*cost, i| {
            const from = points[i / count];
            const to = points[i % count];
            cost.* = if (i / count == i % count) 0 else if (round % 2 == 0)
                @round(std.math.hypot(from[0] - to[0], from[1] - to[1]) * (1 + r.float(f32) / 4))
            else if (r.uintLessThan(u8, 10) == 0) unreachable_cost else @floatFromInt(r.uintLessThan(u32, 5000));
        }
        const order = try solve(a, count, costs, .{});
        try testing.expectEqual(0, order[0]);
        try testing.expectEqual(count - 1, order[count - 1]);
        const seen = try a.alloc(bool, count);
        @memset(seen, false);
        for (order) |place| {
            try testing.expect(!seen[place]);
            seen[place] = true;
        }
        const tour = try a.dupe(u32, order);
        const solver: Solver = .{ .costs = costs, .tour = tour, .best = tour, .best_cost = 0, .random = .init(0) };
        const found = solver.cost(order);
        const again = try solve(a, count, costs, .{});
        try testing.expectEqualSlices(u32, order, again);
        errdefer std.debug.print("round {d}, {d} places, {d}\n", .{ round, count, found });
        try testing.expectApproxEqRel(cheapest(&solver, tour, 1), found, 1e-6);
    }
}

test "an expired request stops the search" {
    const costs: [36]f32 = @splat(1);
    const stop: std.atomic.Value(bool) = .init(true);
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    try testing.expectError(error.Cancelled, solve(storage.allocator(), 6, &costs, .{ .cancel = &stop }));
}
