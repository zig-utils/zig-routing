//! Sparse, content-addressed local storage for an immutable remote bundle.
//! The bitmap is a restart hint. A previously downloaded extent is checked
//! before any reader can observe it in a new process.
const std = @import("std");
const io = @import("../infra/io.zig");
const format = @import("format.zig");
const manifests = @import("range_manifest.zig");
const Pages = @import("cold.zig").Pages;
const Allocator = std.mem.Allocator;
const Kind = format.SectionKind;
const kinds = std.enums.values(Kind);
const Word = std.atomic.Value(u32);

const Stat = enum(u32) { missing, fetching, present };

/// In the directory as long as some extents are missing. Their bytes are
/// zeros until then, which nobody may take for data.
pub const incomplete_marker = "range-incomplete";
/// The most extents of one transfer in `fetchAll`.
const run_extents = 64;
const run_bytes = run_extents * manifests.extent_size;
/// The same for `fetchNext`. A request may have to wait for one of them.
pub const next_extents = 16;
pub const next_bytes = next_extents * manifests.extent_size;

/// The sections that a server can do without at its start. Names and shapes
/// are read through `cold.View`, which fetches what it reads. The keys of
/// edges are only for those who write speeds.
pub const later = std.EnumSet(Kind).initMany(&.{ .cold, .edge_keys, .edge_key_inverse, .edge_key_hash_header, .edge_key_hash_buckets, .edge_key_hash_slots });

pub const Source = struct {
    context: *const anyopaque,
    fetch: *const fn (*const anyopaque, Kind, usize, usize, []u8, io.Deadline) anyerror!void,
};

pub const Options = struct {
    attempts: u8 = 3,
    /// Upper bound for one transfer, even outside a request.
    transfer_timeout_ms: u32 = 2_000,
    /// The same for a long run of extents in `fetchAll`.
    run_timeout_ms: u32 = 15_000,
    /// The same for a run in `fetchNext`. Whoever stops the worker may have to
    /// wait as long.
    next_timeout_ms: u32 = 5_000,
};

pub const Progress = struct { present: u64, total: u64 };

pub const Range = struct {
    kind: Kind,
    offset: usize,
    len: usize,
};

const Local = struct {
    file: io.File,
    mapping: io.Mapping,
    bitmap: io.Mapping,
    extents: []Word,

    fn open(a: Allocator, dir: io.Directory, kind: Kind, section: manifests.Section) !Local {
        const file = try dir.openOrCreateFile(kind.filename());
        errdefer file.close();
        try sizeFile(file, section.size);
        const mapping = try io.Mapping.mapFd(file, .read_only);
        errdefer mapping.unmap();

        var name_buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrintSentinel(&name_buf, "{s}.fill", .{kind.filename()}, 0);
        const bits = try dir.openOrCreateFile(name);
        defer bits.close();
        try sizeFile(bits, (section.extents.len - 1) / 8 + 1);
        const bitmap = try io.Mapping.mapFd(bits, .shared_writable);
        errdefer bitmap.unmap();
        const extents = try a.alloc(Word, section.extents.len);
        @memset(extents, .init(@backingInt(Stat.missing)));
        return .{ .file = file, .mapping = mapping, .bitmap = bitmap, .extents = extents };
    }

    fn close(self: Local, a: Allocator) void {
        a.free(self.extents);
        self.bitmap.unmap();
        self.mapping.unmap();
        self.file.close();
    }

    fn sizeFile(file: io.File, size: usize) !void {
        const current = try file.size();
        if (current == 0) {
            try file.truncate(size);
        } else if (current != size) {
            return error.RangeCacheSizeMismatch;
        }
    }

    fn bit(index: usize) u8 {
        return @as(u8, 1) << @as(u3, @truncate(index));
    }

    fn remembered(self: Local, index: usize) bool {
        return @atomicLoad(u8, &self.bitmap.bytes[index / 8], .monotonic) & bit(index) != 0;
    }

    fn forget(self: Local, index: usize) void {
        _ = @atomicRmw(u8, &self.bitmap.bytes[index / 8], .And, ~bit(index), .monotonic);
    }

    fn remember(self: Local, index: usize) void {
        _ = @atomicRmw(u8, &self.bitmap.bytes[index / 8], .Or, bit(index), .monotonic);
    }
};

pub const Cache = struct {
    a: Allocator,
    dir: io.Directory,
    key: [64]u8,
    manifest: manifests.Manifest,
    files: std.EnumArray(Kind, ?Local) = .initFill(null),
    source: Source,
    options: Options,
    /// Milliseconds of the last complaint about the source.
    complained: std.atomic.Value(u64) = .init(0),
    /// Nobody waits any more, so that a transfer that failed is not repeated.
    abandoned: std.atomic.Value(bool) = .init(false),

    /// `manifest_bytes` and `source.context` must outlive the cache. Each
    /// manifest owns a separate directory, locked until its workers finish.
    pub fn open(a: Allocator, parent: io.Directory, manifest_bytes: []const u8, source: Source, options: Options, deadline: io.Deadline) !Cache {
        if (options.attempts == 0 or options.transfer_timeout_ms == 0) return error.InvalidRangeCacheOptions;
        const manifest = try manifests.Manifest.parse(manifest_bytes, deadline);
        var name: [65]u8 = @splat(0);
        name[0..64].* = std.fmt.bytesToHex(try manifests.digestFile(manifest_bytes, deadline), .lower);
        const cache_name: [:0]const u8 = name[0..64 :0];
        const dir = parent.createChild(cache_name) catch |err| switch (err) {
            error.PathAlreadyExists => try parent.child(cache_name),
            else => return err,
        };
        var self: Cache = .{ .a = a, .dir = dir, .key = name[0..64].*, .manifest = manifest, .source = source, .options = options };
        errdefer self.close();
        try dir.lockExclusive();
        for (kinds) |kind| {
            if (deadline.expired()) return error.DeadlineExceeded;
            const section = manifest.sections.get(kind) orelse continue;
            self.files.set(kind, try Local.open(a, dir, kind, section));
        }
        if (!self.rememberedAll()) (try dir.openOrCreateFile(incomplete_marker)).close();
        return self;
    }

    fn rememberedAll(self: *const Cache) bool {
        for (self.files.values) |entry| if (entry) |local| {
            for (0..local.extents.len) |index| if (!local.remembered(index)) return false;
        };
        return true;
    }

    /// Bytes that are here and checked, and those of the whole bundle.
    pub fn progress(self: *const Cache) Progress {
        var present: u64 = 0;
        var total: u64 = 0;
        for (kinds) |kind| {
            const section = self.manifest.sections.get(kind) orelse continue;
            total += section.size;
            for (self.files.get(kind).?.extents, 0..) |*state, index| {
                if (state.load(.monotonic) == @backingInt(Stat.present)) present += section.extent(index).?.len;
            }
        }
        return .{ .present = present, .total = total };
    }

    /// Call when every extent is present. Others can open the directory then.
    pub fn finish(self: *const Cache) !void {
        self.dir.deleteFile(incomplete_marker) catch |err| if (err != error.FileNotFound) return err;
    }

    /// For the names and shapes of a graph that is served from here.
    pub fn pages(self: *Cache) Pages {
        return .{ .context = self, .need = need };
    }

    fn need(context: *anyopaque, offset: usize, len: usize, deadline: io.Deadline) error{DeadlineExceeded}!void {
        const self: *Cache = @ptrCast(@alignCast(context));
        _ = self.read(.{ .kind = .cold, .offset = format.payload_offset + offset, .len = len }, deadline) catch |err| {
            // To the client it is the same as a server that is too slow.
            if (err != error.DeadlineExceeded) self.complain(err);
            return error.DeadlineExceeded;
        };
    }

    /// At most every ten seconds, since many requests can need one extent.
    fn complain(self: *Cache, err: anyerror) void {
        const now = io.monotonicNs() / std.time.ns_per_ms;
        const last = self.complained.load(.monotonic);
        if (last != 0 and now - last < 10_000) return;
        if (self.complained.cmpxchgStrong(last, now, .monotonic, .monotonic) == null)
            std.log.warn("a part of the graph could not be fetched for a request ({t})", .{err});
    }

    /// Workers and borrowed slices must be quiescent before close.
    pub fn close(self: *Cache) void {
        for (self.files.values) |entry| if (entry) |local| local.close(self.a);
        self.dir.close();
        self.* = undefined;
    }

    /// Return a borrowed byte range only after every covering extent has
    /// passed verification. An already present extent only needs an atomic load.
    pub fn read(self: *const Cache, range: Range, deadline: io.Deadline) ![]const u8 {
        if (deadline.expired()) return error.DeadlineExceeded;
        const section = self.manifest.sections.get(range.kind) orelse return error.MissingSection;
        const local = self.files.get(range.kind).?;
        if (range.offset > section.size or range.len > section.size - range.offset) return error.OutOfBounds;
        if (range.len == 0) return &.{};
        const end = range.offset + range.len;
        for (range.offset / manifests.extent_size..(end - 1) / manifests.extent_size + 1) |index| {
            if (local.extents[index].load(.acquire) == @backingInt(Stat.present)) continue;
            try self.ensure(range.kind, section, local, index, deadline);
        }
        return local.mapping.bytes[range.offset..end];
    }

    /// Run on a background worker. Recent ranges use the same single-flight
    /// read path as queries. Hot sections lead, then recent ranges, then the rest.
    pub fn fill(self: *const Cache, recent: []const Range, deadline: io.Deadline) !void {
        for (kinds) |kind| {
            if (kind.placement() != .hot) continue;
            if (self.manifest.sections.get(kind)) |section| _ = try self.read(.{ .kind = kind, .offset = 0, .len = section.size }, deadline);
        }
        for (recent) |range| _ = try self.read(range, deadline);
        for (kinds) |kind| {
            const section = self.manifest.sections.get(kind) orelse continue;
            const bytes = try self.read(.{ .kind = kind, .offset = 0, .len = section.size }, deadline);
            const hash = try manifests.digestFile(bytes, deadline);
            if (!std.mem.eql(u8, &hash, &section.digest)) return error.RangeSectionHashMismatch;
        }
        try self.finish();
    }

    /// Fetch whole sections with several connections, in long runs. What was
    /// fetched before an error stays.
    pub fn fetchAll(self: *const Cache, wanted: std.EnumSet(Kind), threads: usize, stopping: *const std.atomic.Value(bool)) !void {
        var job: Job = .{ .cache = self, .stopping = stopping };
        for (kinds) |kind| {
            if (!wanted.contains(kind)) continue;
            const local = self.files.get(kind) orelse continue;
            job.ends.set(kind, local.extents.len);
        }
        const buffers = try self.a.alloc(u8, @max(1, threads) * run_bytes);
        defer self.a.free(buffers);
        const helpers = try self.a.alloc(std.Thread, @max(1, threads) - 1);
        defer self.a.free(helpers);
        var started: usize = 0;
        for (helpers, 1..) |*helper, i| {
            helper.* = std.Thread.spawn(.{}, Job.work, .{ &job, buffers[i * run_bytes ..][0..run_bytes] }) catch break;
            started += 1;
        }
        job.work(buffers[0..run_bytes]);
        for (helpers[0..started]) |helper| helper.join();
        if (job.failure) |err| return err;
        if (stopping.load(.acquire)) return error.Cancelled;
    }

    const Job = struct {
        cache: *const Cache,
        stopping: *const std.atomic.Value(bool),
        mutex: io.Mutex = .{},
        ends: std.EnumArray(Kind, usize) = .initFill(0),
        kind: usize = 0,
        next: usize = 0,
        failure: ?anyerror = null,

        fn take(self: *Job) ?Run {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.failure != null or self.stopping.load(.acquire)) return null;
            while (self.kind < kinds.len) : ({
                self.kind += 1;
                self.next = 0;
            }) {
                const end = self.ends.get(kinds[self.kind]);
                if (self.next >= end) continue;
                defer self.next += run_extents;
                return .{ .kind = kinds[self.kind], .first = self.next, .end = @min(end, self.next + run_extents) };
            }
            return null;
        }

        fn work(self: *Job, buffer: []u8) void {
            while (self.take()) |run| self.cache.fetchRange(run, buffer, self.cache.options.run_timeout_ms) catch |err| {
                self.mutex.lock();
                defer self.mutex.unlock();
                if (self.failure == null) self.failure = err;
                return;
            };
        }
    };

    const Run = struct { kind: Kind, first: usize, end: usize };

    /// Where a background worker is.
    pub const Position = struct { kind: usize = 0, next: usize = 0 };

    /// Fetch the next run that is missing. False when there is none. After an
    /// error the same run is next. `buffer` has `next_bytes`.
    pub fn fetchNext(self: *const Cache, at: *Position, buffer: []u8) !bool {
        while (at.kind < kinds.len) : (at.* = .{ .kind = at.kind + 1 }) {
            const local = self.files.get(kinds[at.kind]) orelse continue;
            while (at.next < local.extents.len) : (at.next += 1) {
                if (local.extents[at.next].load(.acquire) == @backingInt(Stat.present)) continue;
                const end = @min(local.extents.len, at.next + next_extents);
                try self.fetchRange(.{ .kind = kinds[at.kind], .first = at.next, .end = end }, buffer, self.options.next_timeout_ms);
                at.next = end;
                return true;
            }
        }
        return false;
    }

    fn fetchRange(self: *const Cache, run: Run, buffer: []u8, timeout_ms: u32) !void {
        const section = self.manifest.sections.get(run.kind).?;
        const local = self.files.get(run.kind).?;
        var next = run.first;
        while (next < run.end) {
            const start = next;
            while (next < run.end and self.claim(section, local, next)) next += 1;
            if (next != start) {
                try self.fetch(run.kind, section, local, start, next, buffer, timeout_ms, .none);
            } else {
                // Present, or a request is about to have it.
                try self.ensure(run.kind, section, local, next, .fromNowMs(timeout_ms));
                next += 1;
            }
        }
    }

    /// True if this caller has to fetch an extent. What an earlier process
    /// fetched is present after a look at it.
    fn claim(_: *const Cache, section: manifests.Section, local: Local, index: usize) bool {
        const state = &local.extents[index];
        if (state.cmpxchgStrong(@backingInt(Stat.missing), @backingInt(Stat.fetching), .acq_rel, .acquire) != null) return false;
        if (!local.remembered(index)) return true;
        const target = section.extent(index).?;
        if (std.mem.eql(u8, &manifests.digest(local.mapping.bytes[target.offset..][0..target.len]), &target.digest)) {
            publish(state, .present);
            return false;
        }
        local.forget(index);
        return true;
    }

    fn publish(state: *Word, stat: Stat) void {
        state.store(@backingInt(stat), .release);
        io.wakeAtomic(state);
    }

    fn ensure(self: *const Cache, kind: Kind, section: manifests.Section, local: Local, index: usize, deadline: io.Deadline) !void {
        const state = &local.extents[index];
        while (true) {
            if (deadline.expired()) return error.DeadlineExceeded;
            switch (@as(Stat, @fromBackingInt(state.load(.acquire)))) {
                .present => return,
                .fetching => io.waitAtomic(state, @backingInt(Stat.fetching), deadline),
                .missing => if (self.claim(section, local, index)) return self.fetchOne(kind, section, local, index, deadline),
            }
        }
    }

    noinline fn fetchOne(self: *const Cache, kind: Kind, section: manifests.Section, local: Local, index: usize, deadline: io.Deadline) !void {
        var buffer: [manifests.extent_size]u8 = undefined;
        return self.fetch(kind, section, local, index, index + 1, &buffer, self.options.transfer_timeout_ms, deadline);
    }

    /// Fetch extents that the caller has claimed, and publish each when it is
    /// checked. Those that did not come are missing again.
    fn fetch(self: *const Cache, kind: Kind, section: manifests.Section, local: Local, first: usize, end: usize, buffer: []u8, timeout_ms: u32, deadline: io.Deadline) !void {
        var next = first;
        errdefer for (local.extents[next..end]) |*state| publish(state, .missing);
        var failure: anyerror = error.RangeExtentUnavailable;
        for (0..self.options.attempts) |attempt| {
            if (deadline.expired()) return error.DeadlineExceeded;
            if (attempt > 0) {
                if (self.abandoned.load(.acquire)) return error.Cancelled;
                const delay = @as(u64, 10) << @as(u3, @intCast(@min(attempt - 1, 5)));
                io.sleepMs(@min(delay, deadline.remainingNs() / std.time.ns_per_ms));
                if (deadline.expired()) return error.DeadlineExceeded;
            }
            const budget = deadline.min(.fromNowMs(timeout_ms));
            const offset = next * manifests.extent_size;
            const bytes = buffer[0 .. @min(end * manifests.extent_size, section.size) - offset];
            self.source.fetch(self.source.context, kind, offset, section.size, bytes, budget) catch |err| {
                failure = err;
                continue;
            };
            while (next < end) : (next += 1) {
                const target = section.extent(next).?;
                const part = bytes[target.offset - offset ..][0..target.len];
                if (!std.mem.eql(u8, &manifests.digest(part), &target.digest)) {
                    failure = error.RangeExtentHashMismatch;
                    break;
                }
                try local.file.pwriteAll(part, target.offset);
                local.remember(next);
                publish(&local.extents[next], .present);
            } else return;
        }
        if (deadline.expired()) return error.DeadlineExceeded;
        return failure;
    }
};
