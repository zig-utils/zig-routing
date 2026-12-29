//! Guides that are kept for the places that many routes go to.
//!
//! What a search learns about the way to its destination holds for every
//! other search that goes there with the same options. A destination that is
//! asked for again gets a guide of its own, which all later routes to it fill
//! in further. A guide serves one route at a time. If it is busy, the other
//! route aims anew, so nobody waits.
//!
//! A destination is known by the edges it was matched to and the exact prices
//! on them, so routes and costs are the same with a kept guide and without.
const std = @import("std");
const io = @import("../infra/io.zig");
const memory = @import("../infra/arena.zig");
const search = @import("../search/search.zig");
const MetricKey = @import("../costing/compiled.zig").MetricKey;
const near = @import("near.zig");
const Potential = @import("potential.zig").Potential;

/// All that a guide depends on.
pub const Key = struct {
    /// Of the prices that were asked for, and of the metric.
    options: [2]MetricKey,
    direction: search.Direction,
    /// How many edges around the ends are priced exactly.
    reach: usize,
    ends: []const near.End,

    fn hash(self: Key) u64 {
        var state: std.hash.Wyhash = .init(self.reach *% 2 +% @intFromBool(self.direction == .reverse));
        for (&self.options) |*key| state.update(key);
        for (self.ends) |end| {
            const words = [2]u64{ @backingInt(end.edge), end.ticks };
            state.update(std.mem.asBytes(&words));
        }
        // Zero is no place.
        return @max(1, state.final());
    }

    fn eql(self: Key, other: Key) bool {
        if (self.direction != other.direction or self.reach != other.reach or self.ends.len != other.ends.len) return false;
        for (self.options, other.options) |a, b| if (!std.mem.eql(u8, &a, &b)) return false;
        for (self.ends, other.ends) |a, b| if (a.edge != b.edge or a.ticks != b.ticks) return false;
        return true;
    }
};

/// A guide with its memory. It belongs to whoever acquired it.
pub const Slot = struct {
    busy: bool = false,
    last_use: u64 = 0,
    /// What the cache counts for it.
    bytes: usize = 0,

    arena: memory.Arena,
    /// Whether the fields below hold a guide.
    filled: bool = false,
    key: Key = undefined,
    potential: Potential = undefined,
    prices: near.Prices = .empty,
};

pub const Counters = struct {
    hits: std.atomic.Value(u64) = .init(0),
    /// Destinations that got a guide of their own.
    kept: std.atomic.Value(u64) = .init(0),
    evicted: std.atomic.Value(u64) = .init(0),
};

pub const Cache = struct {
    const slot_count = 128;
    const seen_count = 4096;

    /// For the guides that nobody uses at the moment.
    max_bytes: usize,
    counters: Counters = .{},

    mutex: io.Mutex = .{},
    // Everything below is guarded by the mutex, but not what is in a busy slot.
    slots: [slot_count]Slot,
    /// Of the keys in the slots, zero for none.
    hashes: [slot_count]u64 = @splat(0),
    /// Destinations that were asked for before. Another one in the same place
    /// makes it forget the first.
    seen: [seen_count]u64 = @splat(0),
    clock: u64 = 0,
    bytes: usize = 0,

    /// Each guide may use as much memory as `options` allow a request.
    pub fn init(gpa: std.mem.Allocator, max_bytes: usize, options: memory.ArenaOptions) Cache {
        return .{ .max_bytes = max_bytes, .slots = @splat(.{ .arena = .init(gpa, options) }) };
    }

    /// Call when nobody has a slot any more.
    pub fn deinit(self: *Cache) void {
        for (&self.slots) |*slot| {
            std.debug.assert(!slot.busy);
            slot.arena.deinit();
        }
        self.* = undefined;
    }

    /// The guide for this destination, or an empty one to fill in. Null if it
    /// is the first route there or another one is on its way.
    pub fn acquire(self: *Cache, key: Key) ?*Slot {
        const hash = key.hash();
        const slot = found: {
            self.mutex.lock();
            defer self.mutex.unlock();
            for (self.hashes, &self.slots) |other, *slot| {
                if (other != hash) continue;
                if (slot.busy or !slot.key.eql(key)) return null;
                slot.busy = true;
                _ = self.counters.hits.fetchAdd(1, .monotonic);
                return slot;
            }
            const before = &self.seen[@intCast(hash % seen_count)];
            if (before.* != hash) {
                before.* = hash;
                return null;
            }
            // An empty slot comes first, then the one not used for longest.
            var oldest: ?usize = null;
            for (self.hashes, &self.slots, 0..) |other, *slot, i| {
                if (slot.busy) continue;
                if (other == 0) slot.last_use = 0;
                if (oldest == null or slot.last_use < self.slots[oldest.?].last_use) oldest = i;
            }
            const i = oldest orelse return null;
            if (self.hashes[i] != 0) _ = self.counters.evicted.fetchAdd(1, .monotonic);
            self.hashes[i] = hash;
            self.slots[i].busy = true;
            break :found &self.slots[i];
        };
        slot.filled = false;
        slot.prices = .empty;
        slot.arena.reset();
        slot.key = key;
        slot.key.ends = slot.arena.allocator().dupe(near.End, key.ends) catch {
            self.release(slot);
            return null;
        };
        _ = self.counters.kept.fetchAdd(1, .monotonic);
        return slot;
    }

    /// Give a slot back. Its guide stays unless it was not filled in, ran out
    /// of memory, or takes most of what there is for all of them.
    pub fn release(self: *Cache, slot: *Slot) void {
        if (!slot.filled or slot.arena.cap_exceeded or slot.arena.reserved > self.max_bytes / 2) free(slot);
        var excess: [slot_count]?*Slot = @splat(null);
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.clock += 1;
            slot.last_use = self.clock;
            self.bytes = self.bytes - slot.bytes + slot.arena.reserved;
            slot.bytes = slot.arena.reserved;
            if (!slot.filled) self.forget(slot);
            slot.busy = false;
            for (&excess) |*place| {
                if (self.bytes <= self.max_bytes) break;
                var oldest: ?*Slot = null;
                for (&self.slots) |*other| {
                    if (other.busy or other.bytes == 0) continue;
                    if (oldest == null or other.last_use < oldest.?.last_use) oldest = other;
                }
                const last = oldest orelse break;
                last.busy = true;
                self.bytes -= last.bytes;
                last.bytes = 0;
                self.forget(last);
                place.* = last;
            }
        }
        // Giving back much memory takes a while, so nobody waits for it.
        for (excess) |place| {
            const last = place orelse break;
            _ = self.counters.evicted.fetchAdd(1, .monotonic);
            free(last);
            self.mutex.lock();
            defer self.mutex.unlock();
            last.busy = false;
        }
    }

    fn free(slot: *Slot) void {
        slot.arena.reset();
        slot.arena.trim(0);
        slot.filled = false;
    }

    /// Only under the mutex.
    fn forget(self: *Cache, slot: *const Slot) void {
        self.hashes[(@intFromPtr(slot) - @intFromPtr(&self.slots)) / @sizeOf(Slot)] = 0;
    }

    /// What the guides take that nobody uses at the moment.
    pub fn used(self: *Cache) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.bytes;
    }
};

const testing = std.testing;

fn keyOf(place: u32, ends: *[1]near.End) Key {
    ends[0] = .{ .edge = @fromBackingInt(place), .ticks = @as(u64, place) * 3 };
    return .{ .options = @splat(@splat(7)), .direction = .forward, .reach = 256, .ends = ends };
}

test "a place gets a guide when it is asked for again" {
    const cache = try testing.allocator.create(Cache);
    defer testing.allocator.destroy(cache);
    cache.* = .init(testing.allocator, 1 << 20, .{});
    defer cache.deinit();
    var ends: [1]near.End = undefined;
    const key = keyOf(5, &ends);
    try testing.expect(cache.acquire(key) == null);
    const slot = cache.acquire(key).?;
    try testing.expect(!slot.filled);
    // Another route comes at the same time.
    try testing.expect(cache.acquire(key) == null);
    slot.filled = true;
    cache.release(slot);
    try testing.expectEqual(slot, cache.acquire(key).?);
    try testing.expect(slot.filled);
    cache.release(slot);
    try testing.expectEqual(slot.arena.reserved, cache.used());
    try testing.expectEqual(1, cache.counters.hits.load(.monotonic));

    // Everything in the key counts.
    var others: [4]Key = @splat(key);
    var moved: [1]near.End = .{.{ .edge = ends[0].edge, .ticks = ends[0].ticks + 1 }};
    others[0].ends = &moved;
    others[1].direction = .reverse;
    others[2].options[0][15] ^= 1;
    others[3].options[1][0] ^= 1;
    for (others) |other| try testing.expect(cache.acquire(other) == null);

    // One that was not filled in is not kept.
    const failed = cache.acquire(others[0]).?;
    cache.release(failed);
    try testing.expectEqual(0, failed.arena.reserved);
    try testing.expect(!cache.acquire(others[0]).?.filled);
    for (&cache.slots) |*busy| if (busy.busy) cache.release(busy);
}

test "kept guides stay within their memory while threads use them" {
    const cache = try testing.allocator.create(Cache);
    defer testing.allocator.destroy(cache);
    cache.* = .init(testing.allocator, 2 << 20, .{ .first_chunk_bytes = 16 << 10 });
    defer cache.deinit();
    const Client = struct {
        fn run(shared: *Cache, seed: u64, wrong: *std.atomic.Value(usize)) void {
            var random = std.Random.DefaultPrng.init(seed);
            const rng = random.random();
            for (0..5000) |i| {
                // Some are asked for often, most hardly ever.
                const place = rng.uintLessThan(u32, if (i % 2 == 0) 30 else 3000);
                var ends: [1]near.End = undefined;
                const slot = shared.acquire(keyOf(place, &ends)) orelse continue;
                defer shared.release(slot);
                if (slot.filled) {
                    const known = slot.prices.get(place);
                    if (known == null or known.?.ticks != place) _ = wrong.fetchAdd(1, .monotonic);
                } else {
                    slot.prices.put(slot.arena.allocator(), place, .{ .ticks = place }) catch continue;
                    slot.filled = true;
                }
                // Guides grow with every use.
                _ = slot.arena.allocator().alloc(u8, rng.uintLessThan(usize, 8 << 10)) catch {};
                if (i % 64 == 0 and shared.used() > shared.max_bytes) _ = wrong.fetchAdd(1, .monotonic);
            }
        }
    };
    var wrong: std.atomic.Value(usize) = .init(0);
    var threads: [4]std.Thread = undefined;
    for (&threads, 1..) |*thread, seed| thread.* = try std.Thread.spawn(.{}, Client.run, .{ cache, seed, &wrong });
    for (threads) |thread| thread.join();
    try testing.expectEqual(0, wrong.load(.monotonic));
    try testing.expect(cache.counters.hits.load(.monotonic) > 1000);
    try testing.expect(cache.counters.evicted.load(.monotonic) > 0);
    var sum: usize = 0;
    for (&cache.slots) |*slot| sum += slot.arena.reserved;
    try testing.expectEqual(sum, cache.used());
    try testing.expect(sum <= cache.max_bytes);
}
