//! Answers that are kept for requests that come again.
//!
//! An answer is found by all that was asked, byte for byte, and by the state
//! of the live traffic. The edges that the places are matched to would be too
//! little: answers name the places as they were asked for, so two places on
//! the same edge do not get the same bytes. A graph has a cache of its own,
//! which goes with it.
const std = @import("std");
const io = @import("../infra/io.zig");
const http = @import("../server/http.zig");
const Allocator = std.mem.Allocator;

/// What tells one request from another.
pub const Key = struct {
    /// The path and the query.
    target: []const u8,
    body: []const u8,
    /// The body is protobuf.
    encoded: bool = false,
    /// See `Service.trafficState`.
    traffic: u64 = 0,

    fn hash(self: Key) u64 {
        var hasher: std.hash.Wyhash = .init(self.traffic *% 2 +% @intFromBool(self.encoded));
        hasher.update(std.mem.asBytes(&self.target.len));
        hasher.update(self.target);
        hasher.update(self.body);
        return hasher.final();
    }

    fn eql(self: Key, other: Key) bool {
        return self.encoded == other.encoded and self.traffic == other.traffic and
            std.mem.eql(u8, self.target, other.target) and std.mem.eql(u8, self.body, other.body);
    }
};

/// One answer, in one piece of memory together with its request.
const Entry = struct {
    gpa: Allocator,
    memory: []align(alignment.toByteUnits()) u8,
    key: Key,
    hash: u64,
    status: u16,
    content_type: []const u8,
    headers: []const []const u8,
    body: []const u8,
    /// The cache, and every connection that the body is on its way to.
    holders: std.atomic.Value(usize) = .init(1),
    node: std.DoublyLinkedList.Node = .{},

    const alignment: std.mem.Alignment = .@"8";
    /// About what a place in the table takes.
    const overhead = 64;

    fn size(key: Key, res: *const http.Response) usize {
        var bytes = @sizeOf(Entry) + key.target.len + key.body.len + res.content_type.len + res.body.items.len;
        for (res.extra_headers.items) |line| bytes += @sizeOf([]const u8) + line.len;
        return bytes;
    }

    fn init(gpa: Allocator, key: Key, hash: u64, res: *const http.Response) Allocator.Error!*Entry {
        const memory = try gpa.alignedAlloc(u8, alignment, size(key, res));
        errdefer gpa.free(memory);
        var room: std.heap.FixedBufferAllocator = .init(memory);
        const a = room.allocator();
        // The aligned parts come first, so nothing is lost between them.
        const self = try a.create(Entry);
        const headers = try a.alloc([]const u8, res.extra_headers.items.len);
        for (headers, res.extra_headers.items) |*copy, line| copy.* = try a.dupe(u8, line);
        self.* = .{
            .gpa = gpa,
            .memory = memory,
            .key = .{ .target = try a.dupe(u8, key.target), .body = try a.dupe(u8, key.body), .encoded = key.encoded, .traffic = key.traffic },
            .hash = hash,
            .status = res.status,
            .content_type = try a.dupe(u8, res.content_type),
            .headers = headers,
            .body = try a.dupe(u8, res.body.items),
        };
        return self;
    }

    fn release(context: *anyopaque) void {
        const self: *Entry = @ptrCast(@alignCast(context));
        if (self.holders.fetchSub(1, .acq_rel) == 1) self.gpa.free(self.memory);
    }

    fn weight(self: *const Entry) usize {
        return self.memory.len + overhead;
    }
};

const Stripe = struct {
    mutex: io.Mutex = .{},
    entries: std.AutoHashMapUnmanaged(u64, *Entry) = .empty,
    /// The first was used last.
    order: std.DoublyLinkedList = .{},
    bytes: usize = 0,

    fn remove(self: *Stripe, entry: *Entry) void {
        _ = self.entries.remove(entry.hash);
        self.order.remove(&entry.node);
        self.bytes -= entry.weight();
    }
};

pub const Counters = struct {
    hits: std.atomic.Value(u64) = .init(0),
    misses: std.atomic.Value(u64) = .init(0),
    evicted: std.atomic.Value(u64) = .init(0),
};

pub const Cache = struct {
    gpa: Allocator,
    /// For all answers with their requests. What was given up while it is
    /// still being sent is not counted.
    max_bytes: usize,
    /// Answers that take less to compute are not worth their memory.
    least_ns: u64 = 200 * std.time.ns_per_us,
    stripes: [8]Stripe = @splat(.{}),
    counters: Counters = .{},

    /// Call when nobody asks any more. Answers under way stay valid.
    pub fn deinit(self: *Cache) void {
        for (&self.stripes) |*stripe| {
            while (stripe.order.pop()) |node| Entry.release(@as(*Entry, @fieldParentPtr("node", node)));
            stripe.entries.deinit(self.gpa);
        }
    }

    fn stripeOf(self: *Cache, hash: u64) *Stripe {
        // The table uses the low bits.
        return &self.stripes[@intCast(hash >> 61)];
    }

    /// Answer the request if the same one was answered before.
    pub fn answer(self: *Cache, key: Key, res: *http.Response) Allocator.Error!bool {
        const hash = key.hash();
        const stripe = self.stripeOf(hash);
        const entry = found: {
            stripe.mutex.lock();
            defer stripe.mutex.unlock();
            const entry = stripe.entries.get(hash) orelse return false;
            if (!entry.key.eql(key)) return false;
            stripe.order.remove(&entry.node);
            stripe.order.prepend(&entry.node);
            _ = entry.holders.fetchAdd(1, .monotonic);
            break :found entry;
        };
        errdefer Entry.release(entry);
        try res.extra_headers.appendSlice(res.gpa, entry.headers);
        res.status = entry.status;
        res.content_type = entry.content_type;
        res.held = .{ .body = entry.body, .context = entry, .release = Entry.release };
        _ = self.counters.hits.fetchAdd(1, .monotonic);
        return true;
    }

    /// Keep an answer, in place of those that nobody asked for the longest.
    pub fn keep(self: *Cache, key: Key, res: *const http.Response) void {
        const most = self.max_bytes / self.stripes.len;
        if (Entry.size(key, res) + Entry.overhead > most) return;
        const hash = key.hash();
        // It is only slower without.
        const entry = Entry.init(self.gpa, key, hash, res) catch return;
        const stripe = self.stripeOf(hash);
        var gone: std.DoublyLinkedList = .{};
        var evicted: u64 = 0;
        {
            stripe.mutex.lock();
            defer stripe.mutex.unlock();
            const place = stripe.entries.getOrPut(self.gpa, hash) catch return Entry.release(entry);
            if (place.found_existing) {
                const old = place.value_ptr.*;
                stripe.order.remove(&old.node);
                stripe.bytes -= old.weight();
                gone.append(&old.node);
            }
            place.value_ptr.* = entry;
            stripe.order.prepend(&entry.node);
            stripe.bytes += entry.weight();
            while (stripe.bytes > most) : (evicted += 1) {
                const last: *Entry = @fieldParentPtr("node", stripe.order.last.?);
                stripe.remove(last);
                gone.append(&last.node);
            }
        }
        while (gone.pop()) |node| Entry.release(@as(*Entry, @fieldParentPtr("node", node)));
        _ = self.counters.evicted.fetchAdd(evicted, .monotonic);
    }

    /// What all answers take now.
    pub fn used(self: *Cache) usize {
        var bytes: usize = 0;
        for (&self.stripes) |*stripe| {
            stripe.mutex.lock();
            defer stripe.mutex.unlock();
            bytes += stripe.bytes;
        }
        return bytes;
    }
};

const testing = std.testing;

/// An answer that can be told from its request alone.
fn writeExpected(a: Allocator, res: *http.Response, body: []const u8) !void {
    const n = try std.fmt.parseInt(usize, body, 10);
    res.status = if (n % 7 == 0) 400 else 200;
    res.content_type = if (n % 3 == 0) "text/plain" else "application/json";
    if (n % 5 == 0) try res.addHeader("X-Test: yes");
    for (0..n % 90 + 1) |_| try res.body.appendSlice(a, body);
}

test "an answer is only found by its whole request" {
    comptime std.debug.assert(@alignOf(Entry) == Entry.alignment.toByteUnits());
    var cache: Cache = .{ .gpa = testing.allocator, .max_bytes = 1 << 20 };
    defer cache.deinit();
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var kept: http.Response = .{ .gpa = a, .status = 400, .content_type = "text/plain" };
    try kept.addHeader("A: b");
    try kept.writeBody("the answer");
    const key: Key = .{ .target = "/route?json=", .body = "{}", .traffic = 4 };
    cache.keep(key, &kept);
    for ([_]Key{
        .{ .target = "/route?json", .body = "={}", .traffic = 4 },
        .{ .target = "/route?json=", .body = "{ }", .traffic = 4 },
        .{ .target = "/route?json=", .body = "{}", .traffic = 5 },
        .{ .target = "/route?json=", .body = "{}", .traffic = 4, .encoded = true },
    }) |other| {
        var res: http.Response = .{ .gpa = a };
        try testing.expect(!try cache.answer(other, &res));
    }
    var res: http.Response = .{ .gpa = a };
    try testing.expect(try cache.answer(key, &res));
    try testing.expectEqualStrings("the answer", res.content());
    try testing.expectEqual(400, res.status);
    try testing.expectEqualStrings("text/plain", res.content_type);
    try testing.expectEqualStrings("A: b", res.extra_headers.items[0]);
    // It stays valid for whoever has it, although others take its place.
    try kept.writeBody(" is new");
    cache.keep(key, &kept);
    try testing.expectEqualStrings("the answer", res.content());
    res.held.?.release(res.held.?.context);
    try testing.expectEqual(1, cache.counters.hits.load(.monotonic));
    // Too large for a stripe.
    try kept.body.appendNTimes(a, 'x', 1 << 18);
    const before = cache.used();
    cache.keep(.{ .target = "/isochrone", .body = "" }, &kept);
    try testing.expectEqual(before, cache.used());
}

test "the cache stays within its memory while threads use it" {
    var cache: Cache = .{ .gpa = testing.allocator, .max_bytes = 64 << 10 };
    defer cache.deinit();
    const Client = struct {
        fn run(shared: *Cache, seed: u64, failed: *std.atomic.Value(bool)) void {
            work(shared, seed) catch failed.store(true, .release);
        }

        fn work(shared: *Cache, seed: u64) !void {
            var random = std.Random.DefaultPrng.init(seed);
            var storage: std.heap.ArenaAllocator = .init(testing.allocator);
            defer storage.deinit();
            for (0..4000) |i| {
                _ = storage.reset(.retain_capacity);
                const a = storage.allocator();
                // Some are asked for often, most hardly ever.
                const n = random.random().uintLessThan(u32, if (i % 2 == 0) 20 else 2000);
                const key: Key = .{ .target = "/route", .body = try std.fmt.allocPrint(a, "{d}", .{n}) };
                var expected: http.Response = .{ .gpa = a };
                try writeExpected(a, &expected, key.body);
                var res: http.Response = .{ .gpa = a };
                if (try shared.answer(key, &res)) {
                    defer res.held.?.release(res.held.?.context);
                    try testing.expectEqualStrings(expected.body.items, res.content());
                    try testing.expectEqual(expected.status, res.status);
                    try testing.expectEqualStrings(expected.content_type, res.content_type);
                    try testing.expectEqual(expected.extra_headers.items.len, res.extra_headers.items.len);
                } else shared.keep(key, &expected);
                if (i % 64 == 0) try testing.expect(shared.used() <= shared.max_bytes);
            }
        }
    };
    var failed: std.atomic.Value(bool) = .init(false);
    var threads: [4]std.Thread = undefined;
    for (&threads, 1..) |*thread, seed| thread.* = try std.Thread.spawn(.{}, Client.run, .{ &cache, seed, &failed });
    for (threads) |thread| thread.join();
    try testing.expect(!failed.load(.acquire));
    try testing.expect(cache.counters.hits.load(.monotonic) > 1000);
    try testing.expect(cache.counters.evicted.load(.monotonic) > 1000);
}
