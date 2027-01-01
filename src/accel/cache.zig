//! Metrics and tables between cells that requests share: built in the
//! background when an option set repeats, and evicted under a memory bound.
//! With a directory they are files that are mapped. The kernel can take the
//! pages of those back, so they have a bound of their own.
const std = @import("std");
const io = @import("../infra/io.zig");
const graph = @import("../graph/root.zig");
const compiled = @import("../costing/compiled.zig");
const cch = @import("cch.zig");
const metric = @import("metric.zig");
const overlay = @import("overlay.zig");
const metric_file = @import("metric_file.zig");
const files = @import("files.zig");
const overlay_file = @import("overlay_file.zig");
const guide = @import("guide.zig");
const Key = compiled.MetricKey;

pub const Settings = struct {
    /// Memory for metrics and tables that are in no file, and for building
    /// one. What needs more is not built.
    max_bytes: u64 = 8 * 1024 * 1024 * 1024,
    /// All files in the directory together.
    max_file_bytes: u64 = 64 * 1024 * 1024 * 1024,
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

/// What a slot can hold.
const Content = union(enum) {
    metric: metric_file.Stored,
    tables: overlay.Tables,

    fn bytes(self: *const Content) u64 {
        return switch (self.*) {
            .metric => |*stored| stored.bytes.len,
            .tables => |*tables| tables.size(),
        };
    }

    fn mapped(self: *const Content) bool {
        return switch (self.*) {
            .metric => |*stored| stored.source == .mapping,
            .tables => |*tables| tables.source == .mapping,
        };
    }

    fn deinit(self: *Content) void {
        switch (self.*) {
            .metric => |*stored| stored.deinit(),
            .tables => |*tables| tables.deinit(),
        }
    }
};

pub const Cache = struct {
    const slot_count = 64;
    const seen_count = 256;
    /// An option set can ask for a metric and for tables.
    const max_queued = 16;
    /// Below this share the straight line guides about as well.
    const least_share = 0.25;
    /// For a request that waits for a file. Without one it may fail.
    const longest_wait_ms = 5000;

    /// A slot is free to use while `ready` is set. The low bits count the
    /// requests reading it, and only a slot that nobody reads is replaced.
    const Slot = struct {
        const ready: u32 = 1 << 31;
        state: std.atomic.Value(u32) = .init(0),
        /// The first half of the key, to pass over other slots cheaply.
        prefix: std.atomic.Value(u64) = .init(0),
        last_use: std.atomic.Value(u64) = .init(0),
        key: Key = undefined,
        content: Content = undefined,
        /// The options it was built for.
        origin: *Job = undefined,
    };

    pub const Lease = struct {
        slot: *Slot,
        /// Scales the metric down to a bound for the options it was asked
        /// for, or one if it was built for them.
        share: f64 = 1,

        pub fn weights(self: Lease) metric_file.View {
            return self.slot.content.metric.view;
        }

        pub fn tables(self: Lease) *const overlay.Tables {
            return &self.slot.content.tables;
        }

        pub fn release(self: Lease) void {
            _ = self.slot.state.fetchSub(1, .release);
        }
    };

    const Job = struct {
        key: Key,
        /// Tells the kernels apart.
        kind: *const u8,
        content: std.meta.Tag(Content),
        view: *const graph.reader.View,
        run: *const fn (*Job, *Cache) anyerror!Content,
        discard: *const fn (*Job, std.mem.Allocator) void,
        /// There was a file with it, so it only has to be opened.
        kept: bool = false,
    };

    gpa: std.mem.Allocator,
    topology: *const cch.View,
    settings: Settings,
    /// Where metrics and tables are kept. Without one they are only in memory.
    directory: ?io.Directory,
    /// Of the graph, by `View.contentHash`. Files of another are not used.
    graph_hash: u64 = 0,
    slots: [slot_count]Slot = @splat(.{}),
    counters: Counters = .{},
    /// Set before the first tables are ready, and kept.
    cells: ?overlay.Topology = null,
    cells_arena: ?std.heap.ArenaAllocator = null,
    /// The file that `cells` is in, if it is in one.
    borders: ?overlay_file.Borders = null,
    /// What the log was told once. Only the building thread uses it.
    told: std.EnumSet(std.meta.Tag(Content)) = .empty,

    mutex: io.Mutex = .{},
    changed: io.Condition = .{},
    // Everything below is guarded by the mutex. Requests take it only after
    // a miss, and nobody holds it while a metric is read or built.
    seen: [seen_count]struct { key: Key, at_ns: u64 } = @splat(.{ .key = @splat(0), .at_ns = 0 }),
    queue: [max_queued]*Job = undefined,
    queued: usize = 0,
    building: ?Key = null,
    /// What is being built is read from its file, so it does not take long.
    opening: bool = false,
    /// The last one whose file was of no use.
    refused: ?Key = null,
    bytes: u64 = 0,
    file_bytes: u64 = 0,
    stopping: std.atomic.Value(bool) = .init(false),
    /// Counts what the building thread began or finished.
    progress: std.atomic.Value(u32) = .init(0),
    thread: ?std.Thread = null,

    /// The cache must not move after this.
    pub fn start(self: *Cache) !void {
        self.thread = try std.Thread.spawn(.{}, work, .{self});
    }

    /// Call when no request can hold a lease any more.
    pub fn deinit(self: *Cache) void {
        self.mutex.lock();
        self.stopping.store(true, .release);
        self.advance();
        self.mutex.unlock();
        if (self.thread) |thread| thread.join();
        for (self.queue[0..self.queued]) |job| job.discard(job, self.gpa);
        for (&self.slots) |*slot| {
            const state = slot.state.load(.acquire);
            std.debug.assert(state & ~Slot.ready == 0);
            if (state & Slot.ready != 0) self.empty(slot);
        }
        if (self.borders) |borders| borders.mapping.unmap();
        if (self.cells_arena) |*arena| arena.deinit();
        if (self.directory) |directory| directory.close();
        self.* = undefined;
    }

    /// Hold a metric or tables that are in memory. Never waits.
    pub fn acquire(self: *Cache, key: Key) ?Lease {
        const lease = self.find(key);
        _ = (if (lease == null) &self.counters.misses else &self.counters.hits).fetchAdd(1, .monotonic);
        return lease;
    }

    fn find(self: *Cache, key: Key) ?Lease {
        for (&self.slots) |*slot| {
            if (slot.prefix.load(.monotonic) != prefix(key)) continue;
            const lease = hold(slot) orelse continue;
            if (!std.mem.eql(u8, &slot.key, &key)) {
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
            lease.share = if (slot.content == .metric and slot.origin.kind == &Origin.kind) blk: {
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

    /// Wait after a miss for what is only read from its file, such as the
    /// metrics of the last run after a start. A search without them can take
    /// far longer. Null at once for what has to be built.
    pub fn await(self: *Cache, key: Key, deadline: io.Deadline) ?Lease {
        const until = deadline.min(.fromNowMs(longest_wait_ms));
        while (true) {
            const before = self.progress.load(.acquire);
            if (!self.arriving(key)) return self.find(key);
            if (until.expired()) return null;
            io.waitAtomic(&self.progress, before, until);
        }
    }

    /// Whether it is read from its file now or next.
    fn arriving(self: *Cache, key: Key) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.stopping.load(.monotonic) or (self.building != null and !self.opening)) return false;
        if (self.building) |current| if (std.mem.eql(u8, &current, &key)) return true;
        for (self.queue[0..self.queued]) |job| if (std.mem.eql(u8, &job.key, &key)) return job.kept;
        return false;
    }

    fn advance(self: *Cache) void {
        _ = self.progress.fetchAdd(1, .release);
        io.wakeAtomic(&self.progress);
        self.changed.broadcast();
    }

    /// Ask for a metric after a miss. It is built once the same key was
    /// asked for before within the window, or right away if `now` is set or
    /// there is a file with it.
    /// The kernel's profile and tables are copied.
    pub fn want(self: *Cache, view: *const graph.reader.View, kernel: anytype, settings: guide.Settings, key: Key, now: bool) !void {
        return self.order(.metric, view, kernel, settings, key, now);
    }

    /// The same for the tables between cells, by `tablesKeyOf`.
    pub fn wantTables(self: *Cache, view: *const graph.reader.View, kernel: anytype, key: Key, now: bool) !void {
        return self.order(.tables, view, kernel, .{}, key, now);
    }

    fn order(self: *Cache, content: std.meta.Tag(Content), view: *const graph.reader.View, kernel: anytype, settings: guide.Settings, key: Key, now: bool) !void {
        const kept = self.isKept(content, key);
        if (!self.admit(key, now or kept)) return;
        const job = try Build(@TypeOf(kernel)).create(self.gpa, content, view, kernel, settings, key);
        job.kept = kept;
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.queued == max_queued or self.known(key)) return job.discard(job, self.gpa);
        // What takes long waits for what does not.
        var at = self.queued;
        if (kept) {
            at = 0;
            while (at < self.queued and self.queue[at].kept) at += 1;
        }
        std.mem.copyBackwards(*Job, self.queue[at + 1 .. self.queued + 1], self.queue[at..self.queued]);
        self.queue[at] = job;
        self.queued += 1;
        self.advance();
    }

    fn isKept(self: *Cache, content: std.meta.Tag(Content), key: Key) bool {
        const directory = self.directory orelse return false;
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.refused) |other| if (std.mem.eql(u8, &other, &key)) return false;
        }
        const file = directory.readFile(&files.filename(switch (content) {
            .metric => .metric,
            .tables => .tables,
        }, key)) catch return false;
        file.close();
        return true;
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

    /// Wait until nothing is read from its file now or next.
    pub fn settleKept(self: *Cache) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (!self.stopping.load(.monotonic)) {
            if (if (self.building != null) !self.opening else self.queued == 0 or !self.queue[0].kept) return;
            self.changed.wait(&self.mutex);
        }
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
            self.opening = job.kept;
            self.mutex.unlock();
            const result = self.make(job);
            self.mutex.lock();
            if (result) |content| {
                self.insert(content, job);
            } else |err| {
                self.tell(job.content, err);
                job.discard(job, self.gpa);
                _ = self.counters.failed.fetchAdd(1, .monotonic);
            }
            self.building = null;
            self.opening = false;
            self.advance();
        }
    }

    fn tell(self: *Cache, content: std.meta.Tag(Content), err: anyerror) void {
        switch (err) {
            error.Cancelled => {},
            // It is the same for every option set of a graph.
            error.NeedsMoreMemory => {
                if (self.told.contains(content)) return;
                self.told.insert(content);
                std.log.warn("no {t} can be built within {d} bytes of memory, so only finished files are used", .{ content, self.settings.max_bytes });
            },
            else => std.log.warn("no {t} built ({t})", .{ content, err }),
        }
    }

    fn make(self: *Cache, job: *Job) !Content {
        if (self.directory) |directory| {
            if (self.open(directory, job)) |content| {
                _ = self.counters.opened.fetchAdd(1, .monotonic);
                return content;
            } else |err| switch (err) {
                error.FileNotFound => {},
                error.Cancelled => return err,
                else => std.log.warn("a file with {t} is made again ({t})", .{ job.content, err }),
            }
        }
        {
            // Nobody should wait for the file any more.
            self.mutex.lock();
            defer self.mutex.unlock();
            self.opening = false;
            if (job.kept) self.refused = job.key;
            self.advance();
        }
        const content = try job.run(job, self);
        _ = self.counters.built.fetchAdd(1, .monotonic);
        return content;
    }

    fn open(self: *Cache, directory: io.Directory, job: *const Job) !Content {
        switch (job.content) {
            .metric => return .{ .metric = try self.openMetric(directory, job.key) },
            .tables => {
                _ = try self.cellsOf(job.view);
                const borders = if (self.borders) |*borders| borders else return error.FileNotFound;
                return .{ .tables = try overlay_file.openTables(directory, borders, self.graph_hash, job.key) };
            },
        }
    }

    /// Refuse to build what the memory bound has no room for.
    fn afford(self: *const Cache, bytes: u64) error{NeedsMoreMemory}!void {
        if (bytes > self.settings.max_bytes) return error.NeedsMoreMemory;
    }

    /// Keep a new metric in a file if possible. A mapped one can leave memory
    /// under pressure, a copy cannot.
    fn keep(self: *Cache, stored: metric_file.Stored) metric_file.Stored {
        const directory = self.directory orelse return stored;
        const mapped = self.saveMetric(directory, &stored) catch |err| {
            std.log.warn("a metric stays in memory only ({t})", .{err});
            return stored;
        };
        var copy = stored;
        copy.deinit();
        return mapped;
    }

    fn saveMetric(self: *Cache, directory: io.Directory, stored: *const metric_file.Stored) !metric_file.Stored {
        try self.makeRoom(directory, stored.bytes.len);
        try stored.save(directory);
        return self.openMetric(directory, stored.view.key);
    }

    fn openMetric(self: *const Cache, directory: io.Directory, key: Key) !metric_file.Stored {
        var stored = try metric_file.Stored.open(directory, key, self.graph_hash, .none);
        errdefer stored.deinit();
        // The potentials insist on it.
        if (stored.view.topology_hash != self.topology.header.topology_hash) return error.MetricMismatch;
        return stored;
    }

    fn priceTables(self: *Cache, view: *const graph.reader.View, kernel: anytype, key: Key) !overlay.Tables {
        const topology = try self.cellsOf(view);
        const threads = self.settings.threads;
        const control: @import("../search/search.zig").Control = .{ .cancel = &self.stopping };
        const scratch = overlay.scratchBytes(topology, threads);
        try self.afford(scratch);
        if (self.borders) |*borders| {
            const directory = self.directory.?;
            const bytes = overlay_file.tablesBytes(topology);
            if (self.makeRoom(directory, bytes)) {
                if (overlay_file.createTables(self.gpa, directory, borders, view, kernel, self.graph_hash, key, threads, control)) {
                    return overlay_file.openTables(directory, borders, self.graph_hash, key);
                } else |err| switch (err) {
                    error.Cancelled, error.OutOfMemory => return err,
                    else => std.log.warn("tables stay in memory only ({t})", .{err}),
                }
            } else |err| std.log.warn("tables stay in memory only ({t})", .{err});
        }
        try self.afford(scratch + overlay.priceCount(topology) * @sizeOf(f32));
        return overlay.customise(self.gpa, topology, view, kernel, threads, control);
    }

    /// Delete files until `bytes` more fit: first those that nobody has open
    /// here, then the ones that were not used for longest.
    fn makeRoom(self: *Cache, directory: io.Directory, bytes: u64) !void {
        const bound = self.settings.max_file_bytes;
        if (bytes > bound) return error.NoSpaceLeft;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const entries = try files.list(arena.allocator(), directory, self.graph_hash, false, .none);
        var sum = bytes;
        for (entries) |entry| sum += entry.bytes;
        for (entries) |entry| {
            if (sum <= bound) return;
            if (self.uses(entry.id)) continue;
            try remove(directory, entry.id);
            sum -= entry.bytes;
        }
        while (sum > bound) {
            const freed = blk: {
                self.mutex.lock();
                defer self.mutex.unlock();
                break :blk self.evict(true) orelse return error.NoSpaceLeft;
            };
            try remove(directory, freed.id);
            sum -|= freed.bytes;
        }
    }

    /// A process that has it open can go on reading it.
    fn remove(directory: io.Directory, id: files.Id) !void {
        directory.deleteFile(&files.filename(id.kind, id.key)) catch |err| if (err != error.FileNotFound) return err;
    }

    fn uses(self: *Cache, id: files.Id) bool {
        if (id.kind == .borders) return std.mem.eql(u8, &id.key, &overlay_file.bordersKey(self.graph_hash));
        // `find` would make it look recently used.
        for (&self.slots) |*slot| {
            const lease = hold(slot) orelse continue;
            defer lease.release();
            if (std.mem.eql(u8, &slot.key, &id.key)) return true;
        }
        return false;
    }

    /// The cells of the graph, found once by the thread that builds.
    fn cellsOf(self: *Cache, view: *const graph.reader.View) !*const overlay.Topology {
        if (self.cells == null) {
            self.cells_arena = .init(self.gpa);
            errdefer {
                self.cells_arena.?.deinit();
                self.cells_arena = null;
            }
            if (self.directory) |directory| self.borders = try self.bordersIn(directory, view);
            self.cells = if (self.borders) |borders| borders.topology else try self.findCells(self.cells_arena.?.allocator(), view);
        }
        return &self.cells.?;
    }

    fn findCells(self: *Cache, a: std.mem.Allocator, view: *const graph.reader.View) !overlay.Topology {
        return overlay.build(a, self.gpa, view, self.topology, .{}, .{ .cancel = &self.stopping });
    }

    /// The file with the cells, written first if there is none.
    fn bordersIn(self: *Cache, directory: io.Directory, view: *const graph.reader.View) !?overlay_file.Borders {
        const kept = self.cells_arena.?.allocator();
        if (overlay_file.Borders.open(kept, directory, self.graph_hash, .none)) |borders| return borders else |err| {
            if (err != error.FileNotFound) std.log.warn("a file with borders is made again ({t})", .{err});
        }
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const topology = try self.findCells(a, view);
        overlay_file.saveBorders(a, directory, &topology, self.graph_hash, .none) catch |err| {
            std.log.warn("borders and tables stay in memory only ({t})", .{err});
            return null;
        };
        return try overlay_file.Borders.open(kept, directory, self.graph_hash, .none);
    }

    /// Put a metric in a slot, taking out the longest unused ones first when
    /// it does not fit. Metrics in use stay, so the bound can be passed.
    fn insert(self: *Cache, content: Content, origin: *Job) void {
        const mapped = content.mapped();
        const size = content.bytes();
        if (!mapped) while (self.bytes + size > self.settings.max_bytes) {
            _ = self.evict(false) orelse break;
        };
        const slot = self.vacant() orelse blk: {
            _ = self.evict(null);
            break :blk self.vacant() orelse {
                var unused = content;
                unused.deinit();
                origin.discard(origin, self.gpa);
                return;
            };
        };
        slot.content = content;
        slot.key = origin.key;
        slot.origin = origin;
        slot.last_use.store(io.monotonicNs(), .monotonic);
        slot.prefix.store(prefix(origin.key), .monotonic);
        (if (mapped) &self.file_bytes else &self.bytes).* += size;
        slot.state.store(Slot.ready, .release);
    }

    fn empty(self: *Cache, slot: *Slot) void {
        slot.content.deinit();
        slot.origin.discard(slot.origin, self.gpa);
    }

    fn vacant(self: *Cache) ?*Slot {
        for (&self.slots) |*slot| if (slot.state.load(.acquire) == 0) return slot;
        return null;
    }

    const Freed = struct { id: files.Id, bytes: u64 };

    /// Take out what was not used for longest, of all or only of what is or
    /// is not `mapped`. Null if everything is in use.
    fn evict(self: *Cache, mapped: ?bool) ?Freed {
        while (true) {
            var oldest: ?*Slot = null;
            for (&self.slots) |*slot| {
                if (slot.state.load(.acquire) != Slot.ready) continue;
                // Only the holder of the mutex changes what is in a slot.
                if (mapped) |wanted| if (slot.content.mapped() != wanted) continue;
                if (oldest == null or slot.last_use.load(.monotonic) < oldest.?.last_use.load(.monotonic)) oldest = slot;
            }
            const slot = oldest orelse return null;
            // A request may have taken it since. Then look again.
            if (slot.state.cmpxchgStrong(Slot.ready, 0, .acquire, .monotonic) != null) continue;
            slot.prefix.store(0, .monotonic);
            const freed: Freed = .{
                .id = .{ .kind = if (slot.content == .metric) .metric else .tables, .key = slot.key },
                .bytes = slot.content.bytes(),
            };
            (if (slot.content.mapped()) &self.file_bytes else &self.bytes).* -= freed.bytes;
            self.empty(slot);
            _ = self.counters.evicted.fetchAdd(1, .monotonic);
            return freed;
        }
    }

    /// Bytes in memory and in mapped files.
    pub fn held(self: *Cache) struct { u64, u64 } {
        self.mutex.lock();
        defer self.mutex.unlock();
        return .{ self.bytes, self.file_bytes };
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
        kernel: K,
        settings: guide.Settings,
        profile: Profile,
        tables: compiled.Compiled,

        fn create(gpa: std.mem.Allocator, content: std.meta.Tag(Content), view: *const graph.reader.View, kernel: K, settings: guide.Settings, key: Key) !*Cache.Job {
            const self = try gpa.create(Self);
            errdefer gpa.destroy(self);
            self.* = .{
                .job = .{ .key = key, .kind = &kind, .content = content, .view = view, .run = run, .discard = discard },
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

        fn run(job: *Cache.Job, cache: *Cache) anyerror!Content {
            const self: *Self = @fieldParentPtr("job", job);
            const view = job.view;
            if (job.content == .tables) {
                const start = io.Timer.start();
                const tables = try cache.priceTables(view, self.kernel, job.key);
                std.log.info("tables of {s} priced in {d} ms, {d} bytes", .{ std.fmt.bytesToHex(job.key, .lower), start.read() / std.time.ns_per_ms, tables.size() });
                return .{ .tables = tables };
            }
            try cache.afford(metric_file.buildBytes(cache.topology.heads.len));
            const bounds: guide.Bounds(K) = .{ .view = view, .kernel = self.kernel, .settings = self.settings };
            var stored = blk: {
                var weights = try metric.customise(cache.gpa, cache.topology, view.first_edge, view.edges, bounds, cache.settings.threads, .{ .cancel = &cache.stopping });
                defer weights.deinit(cache.gpa);
                break :blk try metric_file.Stored.compress(cache.gpa, &weights, job.key, cache.graph_hash, .none);
            };
            stored = cache.keep(stored);
            return .{ .metric = stored };
        }

        fn discard(job: *Cache.Job, gpa: std.mem.Allocator) void {
            const self: *Self = @fieldParentPtr("job", job);
            gpa.free(self.tables.class_factor);
            gpa.destroy(self);
        }
    };
}
