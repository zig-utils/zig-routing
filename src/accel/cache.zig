//! Metrics that requests share: read from disk, built in the background when
//! an option set repeats, and evicted under a memory bound.
const std = @import("std");
const io = @import("../infra/io.zig");
const graph = @import("../graph/root.zig");
const compiled = @import("../costing/compiled.zig");
const cch = @import("cch.zig");
const metric = @import("metric.zig");
const metric_file = @import("metric_file.zig");
const guide = @import("guide.zig");
const Key = compiled.MetricKey;

pub const Settings = struct {
    /// Memory for metrics, counting mapped files whole.
    max_bytes: u64 = 8 * 1024 * 1024 * 1024,
    /// A new option set gets a metric once it is seen twice in this time.
    window_ns: u64 = 60 * std.time.ns_per_s,
    /// Threads that build one metric. Only one is built at a time.
    threads: usize = 4,
};

/// Read without locks. Each value only grows.
pub const Counters = struct {
    hits: std.atomic.Value(u64) = .init(0),
    misses: std.atomic.Value(u64) = .init(0),
    /// Misses that another metric could still guide.
    scaled: std.atomic.Value(u64) = .init(0),
    built: std.atomic.Value(u64) = .init(0),
    opened: std.atomic.Value(u64) = .init(0),
    evicted: std.atomic.Value(u64) = .init(0),
    failed: std.atomic.Value(u64) = .init(0),
};

pub const Cache = struct {
    const slot_count = 64;
    const seen_count = 256;
    const max_queued = 8;
    /// Below this share the straight line guides about as well.
    const least_share = 0.25;

    /// A slot is free to use while `ready` is set. The low bits count the
    /// requests reading it, and only a slot that nobody reads is replaced.
    const Slot = struct {
        const ready: u32 = 1 << 31;
        state: std.atomic.Value(u32) = .init(0),
        /// The first half of the key, to pass over other slots cheaply.
        prefix: std.atomic.Value(u64) = .init(0),
        last_use: std.atomic.Value(u64) = .init(0),
        stored: metric_file.Stored = undefined,
        /// The options it was built for.
        origin: *Job = undefined,
    };

    pub const Lease = struct {
        slot: *Slot,
        /// Scales the metric down to a bound for the options it was asked
        /// for, or one if it was built for them.
        share: f64 = 1,

        pub fn weights(self: Lease) metric_file.View {
            return self.slot.stored.view;
        }

        pub fn release(self: Lease) void {
            _ = self.slot.state.fetchSub(1, .release);
        }
    };

    const Job = struct {
        key: Key,
        /// Tells the kernels apart.
        kind: *const u8,
        /// Builds the metric, then frees the job's own copies.
        run: *const fn (*Job, *Cache) anyerror!metric_file.Stored,
        discard: *const fn (*Job, std.mem.Allocator) void,
    };

    gpa: std.mem.Allocator,
    topology: *const cch.View,
    settings: Settings,
    /// Where finished metrics are kept. Without one they are only in memory.
    directory: ?io.Directory,
    slots: [slot_count]Slot = @splat(.{}),
    counters: Counters = .{},

    mutex: io.Mutex = .{},
    changed: io.Condition = .{},
    // Everything below is guarded by the mutex. Requests take it only after
    // a miss, and nobody holds it while a metric is read or built.
    seen: [seen_count]struct { key: Key, at_ns: u64 } = @splat(.{ .key = @splat(0), .at_ns = 0 }),
    queue: [max_queued]*Job = undefined,
    queued: usize = 0,
    building: ?Key = null,
    bytes: u64 = 0,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    /// The cache must not move after this.
    pub fn start(self: *Cache) !void {
        self.thread = try std.Thread.spawn(.{}, work, .{self});
    }

    /// Call when no request can hold a lease any more.
    pub fn deinit(self: *Cache) void {
        self.mutex.lock();
        self.stopping.store(true, .release);
        self.changed.broadcast();
        self.mutex.unlock();
        if (self.thread) |thread| thread.join();
        for (self.queue[0..self.queued]) |job| job.discard(job, self.gpa);
        for (&self.slots) |*slot| {
            const state = slot.state.load(.acquire);
            std.debug.assert(state & ~Slot.ready == 0);
            if (state & Slot.ready != 0) self.empty(slot);
        }
        if (self.directory) |directory| directory.close();
        self.* = undefined;
    }

    /// Hold a metric that is in memory. Never waits.
    pub fn acquire(self: *Cache, key: Key) ?Lease {
        const lease = self.find(key);
        _ = (if (lease == null) &self.counters.misses else &self.counters.hits).fetchAdd(1, .monotonic);
        return lease;
    }

    fn find(self: *Cache, key: Key) ?Lease {
        for (&self.slots) |*slot| {
            if (slot.prefix.load(.monotonic) != prefix(key)) continue;
            const lease = hold(slot) orelse continue;
            if (!std.mem.eql(u8, &slot.stored.view.key, &key)) {
                lease.release();
                continue;
            }
            slot.last_use.store(io.monotonicNs(), .monotonic);
            return lease;
        }
        return null;
    }

    /// Nobody replaces a slot while it is held.
    fn hold(slot: *Slot) ?Lease {
        var state = slot.state.load(.acquire);
        while (state & Slot.ready != 0) {
            state = slot.state.cmpxchgWeak(state, state + 1, .acquire, .acquire) orelse return .{ .slot = slot };
        }
        return null;
    }

    /// Hold the metric of other options that bounds these ones best, after a
    /// miss. Never waits.
    pub fn nearest(self: *Cache, view: *const graph.reader.View, kernel: anytype, settings: guide.Settings) ?Lease {
        const Origin = Build(@TypeOf(kernel));
        var best: ?Lease = null;
        for (&self.slots) |*slot| {
            var lease = hold(slot) orelse continue;
            lease.share = if (slot.origin.kind == &Origin.kind) blk: {
                const origin: *const Origin = @fieldParentPtr("job", slot.origin);
                break :blk guide.boundShare(view, kernel, origin.kernel, .{ settings, origin.settings });
            } else 0;
            if (lease.share < if (best) |other| @max(least_share, other.share) else least_share) {
                lease.release();
                continue;
            }
            if (best) |other| other.release();
            best = lease;
        }
        const lease = best orelse return null;
        lease.slot.last_use.store(io.monotonicNs(), .monotonic);
        _ = self.counters.scaled.fetchAdd(1, .monotonic);
        return lease;
    }

    fn prefix(key: Key) u64 {
        return std.mem.readInt(u64, key[0..8], .little);
    }

    /// Ask for a metric after a miss. It is built once the same key was
    /// asked for before within the window, or right away if `now` is set.
    /// The kernel's profile and tables are copied.
    pub fn want(self: *Cache, view: *const graph.reader.View, kernel: anytype, settings: guide.Settings, key: Key, now: bool) !void {
        if (!self.admit(key, now)) return;
        const job = try Build(@TypeOf(kernel)).create(self.gpa, view, kernel, settings, key);
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.queued == max_queued or self.known(key)) return job.discard(job, self.gpa);
        self.queue[self.queued] = job;
        self.queued += 1;
        self.changed.broadcast();
    }

    fn admit(self: *Cache, key: Key, now: bool) bool {
        const time = io.monotonicNs();
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.queued == max_queued or self.known(key)) return false;
        if (now) return true;
        const row = &self.seen[@intCast(prefix(key) % seen_count)];
        const again = row.at_ns != 0 and std.mem.eql(u8, &row.key, &key) and time -| row.at_ns <= self.settings.window_ns;
        row.* = .{ .key = key, .at_ns = time };
        return again;
    }

    /// Queued, being built, or finished since the caller missed it.
    fn known(self: *Cache, key: Key) bool {
        if (self.building) |current| if (std.mem.eql(u8, &current, &key)) return true;
        for (self.queue[0..self.queued]) |job| if (std.mem.eql(u8, &job.key, &key)) return true;
        const lease = self.find(key) orelse return false;
        lease.release();
        return true;
    }

    /// Wait until nothing is queued or being built.
    pub fn settle(self: *Cache) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (self.queued != 0 or self.building != null) self.changed.wait(&self.mutex);
    }

    /// Whether nothing is queued or being built.
    pub fn idle(self: *Cache) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.queued == 0 and self.building == null;
    }

    fn work(self: *Cache) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (true) {
            while (self.queued == 0 and !self.stopping.load(.monotonic)) self.changed.wait(&self.mutex);
            if (self.stopping.load(.monotonic)) return;
            const job = self.queue[0];
            self.queued -= 1;
            std.mem.copyForwards(*Job, self.queue[0..self.queued], self.queue[1 .. self.queued + 1]);
            self.building = job.key;
            self.mutex.unlock();
            const result = self.make(job);
            self.mutex.lock();
            if (result) |stored| {
                self.insert(stored, job);
            } else |err| {
                job.discard(job, self.gpa);
                _ = self.counters.failed.fetchAdd(1, .monotonic);
                if (err != error.Cancelled) std.log.warn("a metric was not built ({t})", .{err});
            }
            self.building = null;
            self.changed.broadcast();
        }
    }

    fn make(self: *Cache, job: *Job) !metric_file.Stored {
        const directory = self.directory orelse {
            const stored = try job.run(job, self);
            _ = self.counters.built.fetchAdd(1, .monotonic);
            return stored;
        };
        if (metric_file.Stored.open(directory, job.key, self.topology.header.topology_hash, .none)) |stored| {
            _ = self.counters.opened.fetchAdd(1, .monotonic);
            return stored;
        } else |err| if (err != error.FileNotFound) std.log.warn("a metric file is built again ({t})", .{err});
        var stored = try job.run(job, self);
        _ = self.counters.built.fetchAdd(1, .monotonic);
        // A mapped file can leave memory under pressure, a copy cannot.
        stored.save(directory) catch |err| {
            std.log.warn("a metric stays in memory only ({t})", .{err});
            return stored;
        };
        const mapped = metric_file.Stored.open(directory, job.key, self.topology.header.topology_hash, .none) catch return stored;
        stored.deinit();
        return mapped;
    }

    /// Put a metric in a slot, taking out the longest unused ones first when
    /// it does not fit. Metrics in use stay, so the bound can be passed.
    fn insert(self: *Cache, stored: metric_file.Stored, origin: *Job) void {
        const size = stored.bytes.len;
        while (self.bytes + size > self.settings.max_bytes) if (!self.evict()) break;
        const slot = self.vacant() orelse blk: {
            _ = self.evict();
            break :blk self.vacant() orelse {
                var unused = stored;
                unused.deinit();
                origin.discard(origin, self.gpa);
                return;
            };
        };
        slot.stored = stored;
        slot.origin = origin;
        slot.last_use.store(io.monotonicNs(), .monotonic);
        slot.prefix.store(prefix(stored.view.key), .monotonic);
        self.bytes += size;
        slot.state.store(Slot.ready, .release);
    }

    fn empty(self: *Cache, slot: *Slot) void {
        slot.stored.deinit();
        slot.origin.discard(slot.origin, self.gpa);
    }

    fn vacant(self: *Cache) ?*Slot {
        for (&self.slots) |*slot| if (slot.state.load(.acquire) == 0) return slot;
        return null;
    }

    fn evict(self: *Cache) bool {
        while (true) {
            var oldest: ?*Slot = null;
            for (&self.slots) |*slot| {
                if (slot.state.load(.acquire) != Slot.ready) continue;
                if (oldest == null or slot.last_use.load(.monotonic) < oldest.?.last_use.load(.monotonic)) oldest = slot;
            }
            const slot = oldest orelse return false;
            // A request may have taken it since. Then look again.
            if (slot.state.cmpxchgStrong(Slot.ready, 0, .acquire, .monotonic) != null) continue;
            slot.prefix.store(0, .monotonic);
            self.bytes -= slot.stored.bytes.len;
            self.empty(slot);
            _ = self.counters.evicted.fetchAdd(1, .monotonic);
            return true;
        }
    }
};

/// One background build, with its own copy of the request's costing.
fn Build(comptime K: type) type {
    const Profile = @typeInfo(@FieldType(K, "profile")).pointer.child;
    return struct {
        const Self = @This();
        /// Only its address counts, so it has to stay a variable.
        var kind: u8 = 0;

        job: Cache.Job,
        view: *const graph.reader.View,
        kernel: K,
        settings: guide.Settings,
        profile: Profile,
        tables: compiled.Compiled,

        fn create(gpa: std.mem.Allocator, view: *const graph.reader.View, kernel: K, settings: guide.Settings, key: Key) !*Cache.Job {
            const self = try gpa.create(Self);
            errdefer gpa.destroy(self);
            self.* = .{
                .job = .{ .key = key, .kind = &kind, .run = run, .discard = discard },
                .view = view,
                .kernel = kernel,
                .settings = settings,
                .profile = kernel.profile.*,
                .tables = kernel.tables.*,
            };
            self.tables.class_factor = try gpa.dupe(f32, kernel.tables.class_factor);
            self.kernel.profile = &self.profile;
            self.kernel.tables = &self.tables;
            // Nothing of the request may outlive it.
            if (@hasField(K, "features")) self.kernel.features = null;
            if (@hasField(K, "untimed_edges")) self.kernel.untimed_edges = null;
            if (@hasField(K, "control")) self.kernel.control = .{};
            if (@hasField(K, "arena")) self.kernel.arena = gpa;
            if (@hasField(K, "traffic")) self.kernel.traffic.observations = .{};
            return &self.job;
        }

        fn run(job: *Cache.Job, cache: *Cache) anyerror!metric_file.Stored {
            const self: *Self = @fieldParentPtr("job", job);
            const bounds: guide.Bounds(K) = .{ .view = self.view, .kernel = self.kernel, .settings = self.settings };
            var weights = try metric.customise(cache.gpa, cache.topology, self.view.first_edge, self.view.edges, bounds, cache.settings.threads, .{ .cancel = &cache.stopping });
            defer weights.deinit(cache.gpa);
            return metric_file.Stored.compress(cache.gpa, &weights, job.key, .none);
        }

        fn discard(job: *Cache.Job, gpa: std.mem.Allocator) void {
            const self: *Self = @fieldParentPtr("job", job);
            gpa.free(self.tables.class_factor);
            gpa.destroy(self);
        }
    };
}
