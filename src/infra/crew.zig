//! The threads that heavy requests may use together.
//!
//! A request holds one place while it runs. Its helpers take places that
//! nobody else needs at the moment, and give them back at the end of a piece
//! of work once another request waits for one. So a large matrix has all
//! places while it is alone, and no more threads run than there are places.
const std = @import("std");
const io = @import("io.zig");

pub const Crew = struct {
    /// How many threads may run.
    size: usize,
    mutex: io.Mutex = .{},
    changed: io.Condition = .{},
    // Guarded by the mutex. `waiting` is also read without it.
    busy: usize = 0,
    waiting: std.atomic.Value(usize) = .init(0),

    /// Take a place for a request, once there is one.
    pub fn enter(self: *Crew) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        _ = self.waiting.fetchAdd(1, .monotonic);
        while (self.busy >= self.size) self.changed.wait(&self.mutex);
        _ = self.waiting.fetchSub(1, .monotonic);
        self.busy += 1;
    }

    pub fn exit(self: *Crew) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.busy -= 1;
        self.changed.broadcast();
    }
};

/// The threads that one request may use, its own among them. Without a crew
/// they are always there.
pub const Share = struct {
    most: usize = 1,
    crew: ?*Crew = null,

    /// Take up to `wanted` places for helpers, but none that a request waits
    /// for. Each helper then calls `left` until it has to stop, and otherwise
    /// `done` at its end.
    pub fn borrow(self: Share, wanted: usize) usize {
        const some = @min(wanted, self.most -| 1);
        const crew = self.crew orelse return some;
        crew.mutex.lock();
        defer crew.mutex.unlock();
        const got = @min(some, crew.size -| crew.busy -| crew.waiting.load(.monotonic));
        crew.busy += got;
        return got;
    }

    /// Whether a helper has to stop here. It has given its place back then.
    pub fn left(self: Share) bool {
        const crew = self.crew orelse return false;
        if (crew.waiting.load(.monotonic) == 0) return false;
        crew.mutex.lock();
        defer crew.mutex.unlock();
        // Others may have made room already.
        if (crew.waiting.load(.monotonic) <= crew.size -| crew.busy) return false;
        crew.busy -= 1;
        crew.changed.broadcast();
        return true;
    }

    pub fn done(self: Share) void {
        if (self.crew) |crew| crew.exit();
    }
};

const testing = std.testing;

test "helpers make room for a request that waits" {
    var crew: Crew = .{ .size = 3 };
    const share: Share = .{ .most = 8, .crew = &crew };
    crew.enter();
    try testing.expectEqual(2, share.borrow(7));
    try testing.expectEqual(0, share.borrow(7));
    try testing.expect(!share.left());
    const other = try std.Thread.spawn(.{}, Crew.enter, .{&crew});
    while (crew.waiting.load(.monotonic) == 0) io.sleepMs(1);
    // One of them is enough.
    try testing.expect(share.left());
    try testing.expect(!share.left());
    other.join();
    try testing.expectEqual(3, crew.busy);
    share.done();
    try testing.expectEqual(1, share.borrow(1));
    share.done();
    crew.exit();
    crew.exit();
    try testing.expectEqual(0, crew.busy);
    const alone: Share = .{ .most = 4 };
    try testing.expectEqual(3, alone.borrow(9));
    try testing.expect(!alone.left());
    alone.done();
}
