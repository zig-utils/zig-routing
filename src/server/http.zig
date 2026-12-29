//! HTTP/1.1 server: one event loop per worker thread.
//!
//! A worker runs a request to its end and does nothing else meanwhile. So
//! that a large matrix holds up nobody, a handler can ask for a request to be
//! run by other threads. It waits in a queue then, together with its
//! connection, which comes back to the worker with the answer.
//!
//! Replaces prime_server + ZeroMQ. Every worker owns a SO_REUSEPORT
//! listener, a readiness poller and a request arena. The kernel picks who
//! accepts a connection, which is uneven for a few of them, so it goes to
//! the worker with the fewest. Requests are parsed in place from the
//! connection's read buffer, keep-alive and pipelining are supported, and
//! responses are written with writev straight from arena buffers. Partial
//! responses retain their arena until their last byte is sent. A read
//! deadline bounds the time allowed to finish a request.

const std = @import("std");
const io = @import("../infra/io.zig");
const arena_mod = @import("../infra/arena.zig");
const metrics = @import("metrics.zig");
const crew = @import("../infra/crew.zig");
const Log = @import("log.zig").Log;
const Allocator = std.mem.Allocator;

pub const Method = enum { GET, POST, PUT, DELETE, HEAD, OPTIONS, PATCH, other };

pub const Header = struct { name: []const u8, value: []const u8 };
pub const QueryParam = struct { key: []const u8, value: []const u8 };

pub const Request = struct {
    method: Method,
    /// The raw request target ("/route?json=...").
    target: []const u8,
    /// Path without the query string.
    path: []const u8,
    /// Query parameters, percent-decoded ('+' is a space), in order.
    query: []const QueryParam,
    headers: []const Header,
    body: []const u8,
    keep_alive: bool,

    /// Case-insensitive header lookup.
    pub fn header(self: *const Request, name: []const u8) ?[]const u8 {
        for (self.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }
};

/// A body that belongs to somebody else, who hears once it was sent.
pub const Held = struct {
    body: []const u8,
    context: *anyopaque,
    release: *const fn (*anyopaque) void,
};

pub const Response = struct {
    status: u16 = 200,
    content_type: []const u8 = "application/json;charset=utf-8",
    /// Extra header lines, each "Name: value" without CRLF.
    extra_headers: std.ArrayList([]const u8) = .empty,
    body: std.ArrayList(u8) = .empty,
    /// Sent instead of `body`, without a copy.
    held: ?Held = null,
    gpa: Allocator,

    /// What the client gets as the body.
    pub fn content(self: *const Response) []const u8 {
        return if (self.held) |held| held.body else self.body.items;
    }

    pub fn writeBody(self: *Response, bytes: []const u8) Allocator.Error!void {
        try self.body.appendSlice(self.gpa, bytes);
    }

    pub fn addHeader(self: *Response, line: []const u8) Allocator.Error!void {
        try self.extra_headers.append(self.gpa, line);
    }
};

pub const Place = enum { now, later, refused };

/// What a handler can see of the worker running it.
pub const Ctx = struct {
    worker_id: usize,
    arena: *arena_mod.Arena,
    /// Scratch retained by the worker even while response memory is queued.
    scratch: ?*arena_mod.Arena = null,
    /// Whoever waits for the answer, for long loops to look after.
    client: ?*io.Client = null,
    deadline: io.Deadline,
    /// What the handler says about the request, for the log and `/metrics`.
    record: metrics.Record = .{},
    /// The threads that the request may use. Null where nobody shares them.
    share: ?crew.Share = null,
    /// Where heavy requests go, if not here.
    heavy: ?*Heavy = null,
    /// The handler left the request to the threads for heavy ones.
    deferred: bool = false,
    /// The worker has had more to do than it can for a while, and this
    /// request waited for long. Better to refuse it than to keep others
    /// waiting.
    overdue: bool = false,

    /// Asked for a heavy request before any work on it. After `later` the
    /// handler returns. It is called again with the request, on a thread
    /// where the answer is `now`.
    pub fn place(self: *Ctx) Place {
        const heavy = self.heavy orelse return .now;
        self.deferred = heavy.admit(self.deadline);
        return if (self.deferred) .later else .refused;
    }

    /// True when the client disconnected or the deadline passed. Long loops
    /// call this every few thousand iterations.
    pub fn cancelled(self: *const Ctx) bool {
        return self.deadline.expired() or if (self.client) |client| client.left(io.monotonicNs()) else false;
    }
};

pub const Handler = struct {
    context: *anyopaque,
    handle: *const fn (context: *anyopaque, ctx: *Ctx, req: *const Request, res: *Response) void,
};

/// Told of every answer by the worker that gave it.
pub const Observer = struct {
    /// A shard for each worker of the server.
    counters: *metrics.Counters,
    log: ?*Log = null,
};

pub const Config = struct {
    address: io.Address = io.Address.loopback(8002),
    /// Worker threads; 0 means one per CPU.
    threads: usize = 0,
    max_header_bytes: usize = 16 * 1024,
    max_body_bytes: usize = 64 * 1024 * 1024,
    idle_timeout_ms: u32 = 60_000,
    /// Time to finish reading a request after its first byte. Zero disables it.
    read_timeout_ms: u32 = 30_000,
    /// Per-request processing budget handed to handlers as a deadline.
    request_timeout_ms: ?u64 = 120_000,
    /// Time to drain writes at shutdown. Null uses the idle timeout.
    drain_timeout_ms: ?u64 = null,
    arena_cap_bytes: usize = 512 * 1024 * 1024,
    /// Unused memory that is kept for the threads of later requests.
    spare_memory_bytes: usize = 128 * 1024 * 1024,
    max_connections_per_worker: usize = 8192,
    /// Threads for heavy requests. With none the workers run them.
    heavy_threads: usize = 0,
    /// How many heavy requests may wait for a thread.
    heavy_queue: usize = 64,
    /// How long a request may wait for its worker once there is too much to
    /// do. Null is half of what the slowest hundredth of the requests takes,
    /// so that waiting and being served stay within twice of it.
    /// Zero lets all of them wait.
    max_wait_ms: ?u32 = null,
    /// For how long a worker has to be busy without a break before it
    /// refuses anything. Shorter bursts are worked off. It goes on refusing
    /// until all that is asked for in as long would fit.
    patience_ms: u32 = 1000,
    /// Tell the client in a `Server-Timing` header where the time went.
    server_timing: bool = false,
};

// ---------------------------------------------------------------------------
// Request head parsing
// ---------------------------------------------------------------------------

pub const ParseError = error{ BadRequest, HeaderTooLarge, BodyTooLarge, LengthRequired, Unsupported };

pub const Head = struct {
    method: Method,
    target: []const u8,
    headers_start: usize,
    head_len: usize,
    content_length: usize,
    keep_alive: bool,
    expect_continue: bool,
};

/// Parses a request head from the start of `buf`. Returns null when the
/// head is not complete yet.
pub fn parseHead(buf: []const u8, max_header: usize, max_body: usize) ParseError!?Head {
    const end = std.mem.indexOf(u8, buf, "\r\n\r\n") orelse {
        if (buf.len > max_header) return error.HeaderTooLarge;
        return null;
    };
    if (end + 4 > max_header) return error.HeaderTooLarge;
    const line_end = std.mem.indexOf(u8, buf[0..end], "\r\n") orelse end;
    const line = buf[0..line_end];
    const sp1 = std.mem.indexOfScalar(u8, line, ' ') orelse return error.BadRequest;
    const sp2 = std.mem.lastIndexOfScalar(u8, line, ' ') orelse return error.BadRequest;
    if (sp2 <= sp1) return error.BadRequest;
    const version = line[sp2 + 1 ..];
    const http10 = std.mem.eql(u8, version, "HTTP/1.0");
    if (!http10 and !std.mem.eql(u8, version, "HTTP/1.1")) return error.BadRequest;
    const method = std.meta.stringToEnum(Method, line[0..sp1]) orelse .other;
    const target = line[sp1 + 1 .. sp2];
    if (target.len == 0) return error.BadRequest;

    var head: Head = .{ .method = method, .target = target, .headers_start = @min(line_end + 2, end), .head_len = end + 4, .content_length = 0, .keep_alive = !http10, .expect_continue = false };
    var it = std.mem.splitSequence(u8, buf[head.headers_start..end], "\r\n");
    while (it.next()) |h| {
        if (h.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, h, ':') orelse return error.BadRequest;
        const name = std.mem.trim(u8, h[0..colon], " \t");
        const value = std.mem.trim(u8, h[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            head.content_length = std.fmt.parseInt(usize, value, 10) catch return error.BadRequest;
            if (head.content_length > max_body) return error.BodyTooLarge;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            if (!std.ascii.eqlIgnoreCase(value, "identity")) return error.Unsupported;
        } else if (std.ascii.eqlIgnoreCase(name, "connection")) {
            if (std.ascii.eqlIgnoreCase(value, "close")) head.keep_alive = false;
            if (std.ascii.eqlIgnoreCase(value, "keep-alive")) head.keep_alive = true;
        } else if (std.ascii.eqlIgnoreCase(name, "expect")) {
            if (std.ascii.eqlIgnoreCase(value, "100-continue")) head.expect_continue = true;
        }
    }
    return head;
}

fn collectHeaders(arena: Allocator, buf: []const u8, head: Head) Allocator.Error![]Header {
    var list: std.ArrayList(Header) = .empty;
    var it = std.mem.splitSequence(u8, buf[head.headers_start .. head.head_len - 4], "\r\n");
    while (it.next()) |h| {
        const colon = std.mem.indexOfScalar(u8, h, ':') orelse continue;
        try list.append(arena, .{ .name = std.mem.trim(u8, h[0..colon], " \t"), .value = std.mem.trim(u8, h[colon + 1 ..], " \t") });
    }
    return list.items;
}

/// Percent-decodes `s` ('+' is a space) into memory from `arena`.
pub fn urlDecode(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfAny(u8, s, "%+") == null) return s;
    const out = try arena.alloc(u8, s.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '+') {
            out[n] = ' ';
        } else if (s[i] == '%' and i + 2 < s.len) {
            const hi = std.fmt.charToDigit(s[i + 1], 16) catch {
                out[n] = '%';
                n += 1;
                continue;
            };
            const lo = std.fmt.charToDigit(s[i + 2], 16) catch {
                out[n] = '%';
                n += 1;
                continue;
            };
            out[n] = hi * 16 + lo;
            i += 2;
        } else {
            out[n] = s[i];
        }
        n += 1;
    }
    return out[0..n];
}

pub fn parseQuery(arena: Allocator, qs: []const u8) Allocator.Error![]QueryParam {
    var list: std.ArrayList(QueryParam) = .empty;
    var it = std.mem.splitScalar(u8, qs, '&');
    while (it.next()) |pair| {
        if (pair.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, pair, '=');
        const k = if (eq) |e| pair[0..e] else pair;
        const v = if (eq) |e| pair[e + 1 ..] else "";
        try list.append(arena, .{ .key = try urlDecode(arena, k), .value = try urlDecode(arena, v) });
    }
    return list.items;
}

// ---------------------------------------------------------------------------
// Response serialization
// ---------------------------------------------------------------------------

pub fn reason(status: u16) []const u8 {
    return switch (status) {
        100 => "Continue",
        200 => "OK",
        204 => "No Content",
        400 => "Bad Request",
        404 => "Not Found",
        405 => "Method Not Allowed",
        408 => "Request Timeout",
        411 => "Length Required",
        413 => "Payload Too Large",
        431 => "Request Header Fields Too Large",
        499 => "Client Closed Request",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        503 => "Service Unavailable",
        504 => "Gateway Time-out",
        else => "Unknown",
    };
}

fn writeHead(arena: Allocator, res: *const Response, keep_alive: bool) Allocator.Error![]const u8 {
    var head: std.ArrayList(u8) = .empty;
    try head.print(arena, "HTTP/1.1 {d} {s}\r\nContent-Type: {s}\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: {d}\r\nConnection: {s}\r\n", .{
        res.status, reason(res.status), res.content_type, res.content().len, if (keep_alive) "keep-alive" else "close",
    });
    for (res.extra_headers.items) |h| {
        try head.appendSlice(arena, h);
        try head.appendSlice(arena, "\r\n");
    }
    try head.appendSlice(arena, "\r\n");
    return head.items;
}

noinline fn addTiming(arena: Allocator, res: *Response, record: *const metrics.Record) Allocator.Error!void {
    const name = "Server-Timing: ";
    var line: [name.len + 256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&line);
    w.writeAll(name) catch unreachable;
    record.writeTiming(&w) catch return;
    if (w.end != name.len) try res.addHeader(try arena.dupe(u8, w.buffered()));
}

// ---------------------------------------------------------------------------
// Server
// ---------------------------------------------------------------------------

const Pending = struct {
    // At most one interim response followed by one final header and body.
    parts: [3][]const u8 = undefined,
    count: usize = 0,
    arena: ?arena_mod.Arena = null,
    /// The arena comes from a thread for heavy requests.
    foreign: bool = false,
    held: ?Held = null,

    fn append(self: *Pending, buffers: []const []const u8) void {
        for (buffers) |bytes| {
            if (bytes.len == 0) continue;
            self.parts[self.count] = bytes;
            self.count += 1;
        }
    }

    fn consume(self: *Pending, bytes: usize) void {
        var remaining = bytes;
        var complete: usize = 0;
        while (complete < self.count and remaining >= self.parts[complete].len) : (complete += 1) {
            remaining -= self.parts[complete].len;
        }
        if (complete < self.count) self.parts[complete] = self.parts[complete][remaining..];
        self.count -= complete;
        std.mem.copyForwards([]const u8, self.parts[0..self.count], self.parts[complete..][0..self.count]);
    }
};

const Conn = struct {
    stream: io.Stream,
    in: std.ArrayList(u8) = .empty,
    pending: Pending = .{},
    last_active_ns: u64,
    /// Since when the first request may have waited, null after it.
    waiting: ?Moment = null,
    /// When everything that had been asked for was answered.
    answered: Moment = .{ .ns = 0 },
    read_deadline: io.Deadline = .none,
    close_after_flush: bool = false,
    /// The client had closed its side when its requests were read.
    half_closed: bool = false,
    /// What the request that is away asks for, as in `metrics.Record`.
    action: u8 = 0,
    sent_continue: bool = false,
    /// Set while the request at the start of `in` is with the threads for
    /// heavy ones. Then nobody else touches the connection.
    errand: ?Errand = null,
    /// The next one in a queue.
    next: ?*Conn = null,

    /// The earliest that its next request may have come. A client that waits
    /// for each answer before it asks again never waits for itself.
    fn arrival(self: *const Conn, queue: *const Queue) Moment {
        const came = self.waiting orelse queue.arrived;
        return if (self.answered.ns >= came.ns) self.answered else came;
    }
};

const Errand = struct {
    inbox: *Inbox,
    slot: usize,
    head: Head,
    began_ns: u64,
    deadline: io.Deadline,
    /// Its answer could not be made or sent.
    failed: bool = false,
};

/// What other threads have for a worker.
const Inbox = struct {
    pipe: io.Pipe,
    /// New connections, and those that come back from the heavy threads.
    first: std.atomic.Value(?*Conn) = .init(null),
    /// The connections of the worker, with the new ones in here.
    open: std.atomic.Value(usize) = .init(0),

    fn put(self: *Inbox, conn: *Conn) void {
        var first = self.first.load(.monotonic);
        while (true) {
            conn.next = first;
            first = self.first.cmpxchgWeak(first, conn, .release, .monotonic) orelse break;
        }
        self.pipe.write.writeAll("!") catch {};
    }
};

const listener_token: u64 = std.math.maxInt(u64);
const wake_token: u64 = listener_token - 1;

/// The queue of heavy requests and the threads that run them.
pub const Heavy = struct {
    crew: crew.Crew,
    depth: usize,
    load: metrics.Load = .{},
    mutex: io.Mutex = .{},
    changed: io.Condition = .{},
    // Guarded by the mutex.
    first: ?*Conn = null,
    last: ?*Conn = null,
    waiting: usize = 0,
    running: usize = 0,
    /// How long a request took of late.
    usual_ns: u64 = 0,
    stopping: bool = false,
    /// Nobody waits for the answers any more.
    abandoned: std.atomic.Value(bool) = .init(false),

    /// Reserve a place in the queue, unless it is full or the request would
    /// wait there past its deadline.
    fn admit(self: *Heavy, deadline: io.Deadline) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const size = self.crew.size;
        const rounds = if (self.running < size) 0 else self.waiting / size;
        if (self.waiting >= self.depth or deadline.remainingNs() < self.usual_ns *| rounds) {
            _ = self.load.refused.fetchAdd(1, .monotonic);
            return false;
        }
        self.waiting += 1;
        self.load.waiting.store(self.waiting, .monotonic);
        return true;
    }

    /// Into the place that `admit` reserved.
    fn put(self: *Heavy, conn: *Conn) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        conn.next = null;
        if (self.last) |last| last.next = conn else self.first = conn;
        self.last = conn;
        self.changed.broadcast();
    }

    /// Null once the server stops.
    fn take(self: *Heavy) ?*Conn {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (true) {
            if (self.first) |conn| {
                self.first = conn.next;
                if (conn.next == null) self.last = null;
                self.waiting -= 1;
                self.running += 1;
                self.load.waiting.store(self.waiting, .monotonic);
                self.load.running.store(self.running, .monotonic);
                return conn;
            }
            if (self.stopping) return null;
            self.changed.wait(&self.mutex);
        }
    }

    fn finish(self: *Heavy, took_ns: u64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.running -= 1;
        self.load.running.store(self.running, .monotonic);
        self.usual_ns = if (self.usual_ns == 0) took_ns else self.usual_ns - self.usual_ns / 8 + took_ns / 8;
    }

    fn stop(self: *Heavy) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.stopping = true;
        self.changed.broadcast();
    }
};

fn heavyMain(server: *Server, id: usize) void {
    const heavy = &server.heavy.?;
    var desk: Desk = .init(server, id, .{ .most = std.math.maxInt(usize), .crew = &heavy.crew }, null);
    defer desk.deinit();
    while (heavy.take()) |conn| {
        const errand = conn.errand.?;
        heavy.crew.enter();
        const began = io.monotonicNs();
        desk.run(conn, errand, heavy.abandoned.load(.acquire)) catch {
            conn.errand.?.failed = true;
        };
        heavy.crew.exit();
        heavy.finish(io.monotonicNs() - began);
        conn.pending.foreign = conn.pending.arena != null;
        errand.inbox.put(conn);
    }
}

pub const Server = struct {
    gpa: Allocator,
    config: Config,
    handler: Handler,
    observer: ?Observer = null,
    /// Where all memory of requests comes from.
    stock: arena_mod.Stock,
    stopping: std.atomic.Value(bool) = .init(false),
    threads: std.ArrayList(std.Thread) = .empty,
    heavy: ?Heavy = null,
    heavy_threads: std.ArrayList(std.Thread) = .empty,
    /// One for each worker.
    inboxes: std.ArrayList(Inbox) = .empty,
    /// The bound port (useful when listening on port 0).
    port: u16 = 0,

    pub fn init(gpa: Allocator, config: Config, handler: Handler) Server {
        return .{ .gpa = gpa, .config = config, .handler = handler, .stock = .{ .backing = gpa, .limit = config.spare_memory_bytes } };
    }

    /// Starts the workers. Each binds its own SO_REUSEPORT listener.
    pub fn start(self: *Server) !void {
        if (self.threads.items.len != 0) return error.AlreadyRunning;
        const n = if (self.config.threads == 0) std.Thread.getCpuCount() catch 1 else self.config.threads;
        try self.threads.ensureTotalCapacity(self.gpa, n);
        self.stopping.store(false, .release);
        errdefer self.stop();
        try self.inboxes.ensureTotalCapacity(self.gpa, n);
        for (0..n) |_| self.inboxes.appendAssumeCapacity(.{ .pipe = try io.Pipe.open() });
        const heavy = self.config.heavy_threads;
        if (heavy != 0) {
            self.heavy = .{ .crew = .{ .size = heavy }, .depth = self.config.heavy_queue };
            try self.heavy_threads.ensureTotalCapacity(self.gpa, heavy);
            for (0..heavy) |i| self.heavy_threads.appendAssumeCapacity(try std.Thread.spawn(.{}, heavyMain, .{ self, n + i }));
        }
        // Bind the first listener here so port 0 resolves to one port for all workers.
        var first: ?io.Listener = try io.Listener.listen(self.config.address, .{ .reuse_port = true, .nonblocking = true });
        defer if (first) |listener| listener.close();
        self.port = try first.?.port();
        var addr = self.config.address;
        addr.port = self.port;
        for (0..n) |i| {
            const listener = if (first) |initial| owned: {
                first = null;
                break :owned initial;
            } else try io.Listener.listen(addr, .{ .reuse_port = true, .nonblocking = true });
            var worker = Worker.init(self, i, listener) catch |err| {
                listener.close();
                return err;
            };
            errdefer worker.deinit();
            self.threads.appendAssumeCapacity(try std.Thread.spawn(.{}, workerMain, .{worker}));
        }
    }

    /// Stops accepting, finishes in-flight requests, closes connections.
    pub fn stop(self: *Server) void {
        self.stopping.store(true, .release);
        for (self.threads.items) |t| t.join();
        self.threads.deinit(self.gpa);
        self.threads = .empty;
        // No worker leaves while one of its connections is away.
        if (self.heavy) |*heavy| heavy.stop();
        for (self.heavy_threads.items) |t| t.join();
        self.heavy_threads.deinit(self.gpa);
        self.heavy_threads = .empty;
        for (self.inboxes.items) |*inbox| {
            // Its worker had gone when these came.
            var list = inbox.first.load(.acquire);
            while (list) |conn| {
                list = conn.next;
                conn.stream.close();
                self.gpa.destroy(conn);
            }
            inbox.pipe.read.close();
            inbox.pipe.write.close();
        }
        self.inboxes.deinit(self.gpa);
        self.inboxes = .empty;
        self.heavy = null;
        self.stock.deinit();
    }

    /// The worker with the fewest connections, `id` if none has fewer.
    fn leastBusy(self: *const Server, id: usize) usize {
        var least = id;
        var fewest = self.inboxes.items[id].open.load(.monotonic);
        for (self.inboxes.items, 0..) |*inbox, i| {
            const open = inbox.open.load(.monotonic);
            if (open < fewest) {
                least = i;
                fewest = open;
            }
        }
        return least;
    }
};

fn workerMain(initial: Worker) void {
    var worker = initial;
    defer worker.deinit();
    worker.run();
}

/// Where one thread answers requests: its number, its memory and its share
/// of the threads.
const Desk = struct {
    server: *Server,
    id: usize,
    share: ?crew.Share,
    heavy: ?*Heavy,
    arena: arena_mod.Arena,
    scratch: arena_mod.Arena,
    spare_arenas: std.ArrayList(arena_mod.Arena) = .empty,
    /// Requests that were answered here.
    answered: u64 = 0,

    fn init(server: *Server, id: usize, share: ?crew.Share, heavy: ?*Heavy) Desk {
        const memory: arena_mod.ArenaOptions = .{ .cap_bytes = server.config.arena_cap_bytes };
        return .{ .server = server, .id = id, .share = share, .heavy = heavy, .arena = .init(server.stock.allocator(), memory), .scratch = .init(server.stock.allocator(), memory) };
    }

    fn deinit(self: *Desk) void {
        self.arena.deinit();
        self.scratch.deinit();
        for (self.spare_arenas.items) |*arena| arena.deinit();
        self.spare_arenas.deinit(self.server.gpa);
    }

    noinline fn note(self: *Desk, record: *const metrics.Record, status: u16, bytes: usize, took_ns: u64) void {
        const observer = self.server.observer orelse return;
        const shard = &observer.counters.shards[self.id];
        shard.count(record, status, bytes, took_ns);
        shard.holds(self.arena.reserved + self.scratch.reserved);
        if (observer.log) |log| log.request(self.id, self.answered, observer.counters.actions[record.action], record, status, bytes, took_ns);
        self.answered += 1;
    }

    fn run(self: *Desk, conn: *Conn, errand: Errand, abandoned: bool) !void {
        if (abandoned) return self.respondStatic(conn, 503);
        // Nobody waited for it so long.
        if (!conn.close_after_flush and conn.stream.peerClosed()) return self.giveUp(&.{ .action = conn.action }, io.monotonicNs() - errand.began_ns);
        _ = try self.answer(conn, errand.head, errand.began_ns, errand.deadline, false);
    }

    /// The client closed its connection, so nothing can be sent.
    noinline fn giveUp(self: *Desk, record: *const metrics.Record, took_ns: u64) error{ClientLeft} {
        self.note(record, 499, 0, took_ns);
        return error.ClientLeft;
    }

    /// True if the handler left the request to the threads for heavy ones.
    fn answer(self: *Desk, conn: *Conn, head: Head, began: u64, deadline: io.Deadline, overdue: bool) !bool {
        defer self.arena.reset();
        defer self.scratch.reset();
        const a = self.arena.allocator();
        const buf = conn.in.items;
        const q = std.mem.indexOfScalar(u8, head.target, '?');
        const req: Request = .{
            .method = head.method,
            .target = head.target,
            .path = if (q) |i| head.target[0..i] else head.target,
            .query = try parseQuery(a, if (q) |i| head.target[i + 1 ..] else ""),
            .headers = try collectHeaders(a, buf, head),
            .body = buf[head.head_len .. head.head_len + head.content_length],
            .keep_alive = head.keep_alive,
        };
        var res: Response = .{ .gpa = a };
        var client: io.Client = .{ .stream = conn.stream };
        var ctx: Ctx = .{
            .worker_id = self.id,
            .arena = &self.arena,
            .scratch = &self.scratch,
            // Some close their side once they have asked, and still read. Later
            // on, that looks the same as leaving.
            .client = if (conn.close_after_flush or conn.half_closed) null else &client,
            .deadline = deadline,
            .overdue = overdue,
            .record = .{ .last_ns = began },
            .share = self.share,
            .heavy = self.heavy,
        };
        if (conn.errand != null) ctx.record.mark(.wait);
        self.server.handler.handle(self.server.handler.context, &ctx, &req, &res);
        if (ctx.deferred) {
            conn.action = ctx.record.action;
            return true;
        }
        // From here on it is released with the connection's other memory.
        conn.pending.held = res.held;
        if (client.gone.load(.monotonic)) return self.giveUp(&ctx.record, io.monotonicNs() - began);
        if (self.arena.cap_exceeded) {
            // The refusal needs memory as well, so give back what the request
            // filled. Nothing below reads it.
            self.arena.reset();
            res = .{ .gpa = a, .status = 413, .content_type = "text/plain" };
            try res.writeBody(reason(413));
        }
        if (self.server.config.server_timing) try addTiming(a, &res, &ctx.record);
        const keep = head.keep_alive and !self.server.stopping.load(.acquire);
        const head_bytes = try writeHead(a, &res, keep);
        const body = if (req.method == .HEAD) "" else res.content();
        // Before the answer is out, so that whoever has it finds it counted.
        self.note(&ctx.record, res.status, head_bytes.len + body.len, io.monotonicNs() - began);
        try self.queue(conn, &.{ head_bytes, body }, true);
        return false;
    }

    fn respondStatic(self: *Desk, conn: *Conn, status: u16) !void {
        defer self.arena.reset();
        const a = self.arena.allocator();
        var res: Response = .{ .gpa = a, .status = status, .content_type = "text/plain" };
        try res.writeBody(reason(status));
        const head_bytes = try writeHead(a, &res, false);
        self.note(&.{}, status, head_bytes.len + res.body.items.len, 0);
        try self.queue(conn, &.{ head_bytes, res.body.items }, true);
    }

    /// Keep the response slices themselves until the socket takes them.
    fn queue(self: *Desk, conn: *Conn, buffers: []const []const u8, from_arena: bool) !void {
        std.debug.assert(conn.pending.arena == null);
        conn.pending.append(buffers);
        if (!self.flush(conn)) {
            conn.pending.count = 0;
            return error.BrokenPipe;
        }
        if (from_arena and conn.pending.count != 0) {
            conn.pending.arena = self.arena;
            self.arena = self.spare_arenas.pop() orelse
                arena_mod.Arena.init(self.server.stock.allocator(), .{ .cap_bytes = self.server.config.arena_cap_bytes });
        }
    }

    /// Writes pending bytes. Returns false on a broken connection.
    fn flush(self: *Desk, conn: *Conn) bool {
        while (conn.pending.count != 0) {
            const n = conn.stream.writev(conn.pending.parts[0..conn.pending.count]) catch |e| switch (e) {
                error.WouldBlock => return true,
                else => return false,
            };
            if (n == 0) return true;
            conn.pending.consume(n);
        }
        self.recyclePending(conn);
        return true;
    }

    fn recyclePending(self: *Desk, conn: *Conn) void {
        if (conn.pending.held) |held| {
            conn.pending.held = null;
            held.release(held.context);
        }
        if (conn.pending.arena) |owned| {
            conn.pending.arena = null;
            var arena = owned;
            // Large, and of no use to short requests.
            if (conn.pending.foreign) {
                conn.pending.foreign = false;
                return arena.deinit();
            }
            arena.reset();
            if (self.arena.used == 0 and self.arena.reserved < arena.reserved)
                std.mem.swap(arena_mod.Arena, &self.arena, &arena);
            if (arena.reserved == 0) {
                arena.deinit();
                return;
            }
            self.spare_arenas.append(self.server.gpa, arena) catch arena.deinit();
        }
    }
};

/// How long a worker's requests take.
const Pace = struct {
    /// All but the slowest hundredth.
    slow_ns: u64 = 0,
    /// On average, over about the last hundred.
    mean_ns: u64 = 0,

    /// One slow request raises it as much as 99 others lower it, so it
    /// settles where one in a hundred is slower.
    fn add(self: *Pace, took_ns: u64) void {
        self.mean_ns = if (self.mean_ns == 0) took_ns else self.mean_ns - self.mean_ns / 100 + took_ns / 100;
        if (self.slow_ns == 0) {
            self.slow_ns = took_ns;
        } else if (took_ns > self.slow_ns) {
            self.slow_ns += @min(took_ns - self.slow_ns, self.slow_ns / 10 + 1);
        } else self.slow_ns -= self.slow_ns / 1000;
    }
};

const Moment = struct {
    ns: u64,
    /// The requests that the worker had answered by then.
    done: usize = 0,
};

/// Since when the requests of a worker may have waited, and whether it keeps
/// up with them.
const Queue = struct {
    /// When the poller last had an answer.
    last_poll: Moment,
    /// Whatever the poller tells of came after this.
    arrived: Moment,
    /// When there was nothing to do.
    idle_ns: u64,
    /// Set while requests that waited too long are refused.
    refusing: ?Demand = null,
    more: bool = false,
    /// Requests that were answered, refused ones included.
    done: usize = 0,

    /// `had_nothing` if the poller had to wait for an answer. How long it
    /// took does not tell: on a busy machine it may be slow without waiting.
    fn polled(self: *Queue, had_nothing: bool, now: u64, is_full: bool) void {
        const moment: Moment = .{ .ns = now, .done = self.done };
        if (had_nothing) {
            self.idle_ns = now;
            self.arrived = moment;
        } else if (!self.more) self.arrived = self.last_poll;
        // There may be others that the poller did not have room for.
        self.more = is_full;
        self.last_poll = moment;
    }

    /// The work that was asked for since `began_ns`, refused or not.
    const Demand = struct { began_ns: u64, work_ns: u64 = 0 };

    /// Whether a request that may have waited since `since` is refused. It
    /// waited longer than `most_ns`, and the worker has been busy for
    /// `patience_ns` or was refusing others already. It also takes three
    /// requests before it to make a queue. `since` may be a poll too early, so
    /// one other client can have been answered twice, and two clients that
    /// take turns only wait for each other.
    fn refuses(self: *Queue, now: u64, since: Moment, most_ns: u64, patience_ns: u64) bool {
        if (most_ns == 0 or now -| since.ns <= most_ns or self.done - since.done < 3) return false;
        if (self.refusing == null) {
            if (now -| self.idle_ns <= patience_ns) return false;
            self.refusing = .{ .began_ns = now };
        }
        return true;
    }

    /// Counts a request that took `work_ns`, or would have. Refusing takes no
    /// time, so there is soon nothing to do even under the highest load, and
    /// that is no reason to let the queue grow again. It ends once all that
    /// was asked for would have fitted in the time.
    fn count(self: *Queue, now: u64, work_ns: u64, patience_ns: u64) void {
        self.done += 1;
        const demand = if (self.refusing) |*demand| demand else return;
        const elapsed = now -| demand.began_ns;
        demand.work_ns +|= work_ns;
        if (elapsed < patience_ns) return;
        self.refusing = if (demand.work_ns < elapsed) null else .{ .began_ns = now };
        self.idle_ns = now;
    }

    /// Whether requests may have come while the worker did something else.
    fn isBehind(self: *const Queue) bool {
        return self.arrived.ns != self.last_poll.ns;
    }
};

const Worker = struct {
    server: *Server,
    desk: Desk,
    listener: ?io.Listener,
    poller: io.Poller,
    inbox: *Inbox,
    conns: std.ArrayList(?*Conn) = .empty,
    free_slots: std.ArrayList(usize) = .empty,
    live: usize = 0,
    /// Connections whose requests are with the threads for heavy ones.
    away: usize = 0,
    queue: Queue,
    pace: Pace = .{},

    fn init(server: *Server, id: usize, listener: io.Listener) !Worker {
        const poller = try io.Poller.init();
        errdefer poller.deinit();
        try poller.arm(listener.fd, listener_token, .read);
        const heavy: ?*Heavy = if (server.heavy) |*heavy| heavy else null;
        const now = io.monotonicNs();
        const inbox = &server.inboxes.items[id];
        try poller.arm(inbox.pipe.read.fd, wake_token, .read);
        return .{
            .server = server,
            // What stays here is short, so it needs no help.
            .desk = .init(server, id, if (heavy != null) .{} else null, heavy),
            .listener = listener,
            .poller = poller,
            .inbox = inbox,
            .queue = .{ .last_poll = .{ .ns = now }, .arrived = .{ .ns = now }, .idle_ns = now },
        };
    }

    fn deinit(self: *Worker) void {
        for (self.conns.items) |slot| if (slot) |c| self.closeConn(c);
        self.conns.deinit(self.server.gpa);
        self.free_slots.deinit(self.server.gpa);
        if (self.listener) |l| l.close();
        self.poller.deinit();
        self.desk.deinit();
    }

    const sweep_ms = 100;
    const sweep_ns = sweep_ms * std.time.ns_per_ms;

    fn run(self: *Worker) void {
        var events: [64]io.Event = undefined;
        var next_sweep = io.monotonicNs() +| sweep_ns;
        var shutdown: ?io.Deadline = null;
        while (true) {
            if (self.server.stopping.load(.acquire)) {
                if (shutdown == null) {
                    if (self.listener) |listener| listener.close();
                    self.listener = null;
                    self.closeAfterPending();
                    const config = self.server.config;
                    shutdown = io.Deadline.fromNowMs(config.drain_timeout_ms orelse config.idle_timeout_ms);
                }
                const expired = shutdown.?.expired();
                if (self.away == 0 and (self.live == 0 or expired)) return;
                if (expired) if (self.server.heavy) |*heavy| heavy.abandoned.store(true, .release);
            }
            var ready = self.poller.wait(&events, 0) catch continue;
            const had_nothing = ready.len == 0;
            if (had_nothing) ready = self.poller.wait(&events, sweep_ms) catch continue;
            var now = io.monotonicNs();
            self.queue.polled(had_nothing, now, ready.len == events.len);
            for (ready) |ev| {
                if (ev.token == listener_token) {
                    self.acceptAll();
                    continue;
                }
                if (ev.token == wake_token) {
                    self.takeIn();
                    continue;
                }
                const slot: usize = @intCast(ev.token);
                const conn = (if (slot < self.conns.items.len) self.conns.items[slot] else null) orelse continue;
                self.serviceTimed(slot, conn, ev);
            }
            now = io.monotonicNs();
            if (now >= next_sweep) {
                next_sweep = now +| sweep_ns;
                self.sweepConnections(now);
            }
        }
    }

    /// The most connections taken at a time.
    const accept_most = 64;

    fn acceptAll(self: *Worker) void {
        const l = self.listener orelse return;
        for (0..accept_most) |n| {
            if (self.server.stopping.load(.acquire)) break;
            const stream = l.accept() catch |e| switch (e) {
                error.WouldBlock => break,
                else => break,
            };
            stream.setNonblocking() catch {
                stream.close();
                continue;
            };
            const conn = self.server.gpa.create(Conn) catch {
                stream.close();
                continue;
            };
            conn.* = .{ .stream = stream, .last_active_ns = io.monotonicNs() };
            // Those that are left have waited as long.
            if (n + 1 == accept_most) self.queue.more = true;
            // It may have waited to be accepted with its request sent.
            if (self.queue.isBehind()) conn.waiting = self.queue.arrived;
            const home = self.server.leastBusy(self.desk.id);
            const inbox = &self.server.inboxes.items[home];
            _ = inbox.open.fetchAdd(1, .monotonic);
            if (home == self.desk.id) self.adopt(conn) else inbox.put(conn);
        }
        self.poller.arm(l.fd, listener_token, .read) catch {};
    }

    /// A new connection stays here until it is closed.
    fn adopt(self: *Worker, conn: *Conn) void {
        const stopping = self.server.stopping.load(.acquire);
        if (stopping or self.live >= self.server.config.max_connections_per_worker) return self.refuse(conn);
        const slot = self.free_slots.pop() orelse blk: {
            self.conns.append(self.server.gpa, null) catch return self.refuse(conn);
            break :blk self.conns.items.len - 1;
        };
        self.conns.items[slot] = conn;
        self.live += 1;
        self.noteOpen();
        // If the poller had to tell of its request, it would wait once more.
        if (conn.waiting) |*since| {
            // Another worker may have accepted it and counted its own.
            since.done = self.queue.arrived.done;
            self.serviceTimed(slot, conn, .{ .token = slot, .readable = true, .writable = false, .hangup = false });
        } else self.poller.arm(conn.stream.fd, slot, .read) catch self.drop(slot, conn);
    }

    fn refuse(self: *Worker, conn: *Conn) void {
        self.closeConn(conn);
        _ = self.inbox.open.fetchSub(1, .monotonic);
    }

    fn drop(self: *Worker, slot: usize, conn: *Conn) void {
        self.closeConn(conn);
        self.conns.items[slot] = null;
        self.free_slots.append(self.server.gpa, slot) catch {};
        self.live -= 1;
        _ = self.inbox.open.fetchSub(1, .monotonic);
        self.noteOpen();
    }

    fn noteOpen(self: *Worker) void {
        if (self.server.observer) |observer| observer.counters.shards[self.desk.id].setOpen(self.live);
    }

    fn closeConn(self: *Worker, conn: *Conn) void {
        conn.stream.close();
        conn.in.deinit(self.server.gpa);
        self.desk.recyclePending(conn);
        self.server.gpa.destroy(conn);
    }

    fn closeAfterPending(self: *Worker) void {
        for (self.conns.items, 0..) |slot_conn, slot| if (slot_conn) |c| {
            if (c.errand != null) continue;
            c.close_after_flush = true;
            if (c.pending.count == 0) self.drop(slot, c);
        };
    }

    /// While this worker answered a request it read and wrote nothing else.
    /// That time does not count against its connections.
    fn excuse(self: *Worker, busy_ns: u64, now: u64) void {
        for (self.conns.items) |slot_conn| if (slot_conn) |c| {
            if (c.errand != null) continue;
            c.last_active_ns = @min(now, c.last_active_ns +| busy_ns);
            c.read_deadline.at_ns +|= busy_ns;
        };
    }

    fn sweepConnections(self: *Worker, now: u64) void {
        const limit = @as(u64, self.server.config.idle_timeout_ms) * std.time.ns_per_ms;
        for (self.conns.items, 0..) |slot_conn, slot| if (slot_conn) |c| {
            if (c.errand != null) continue;
            if (!c.close_after_flush and c.pending.arena == null and now >= c.read_deadline.at_ns) {
                self.expireRead(slot, c);
            } else if (now -| c.last_active_ns > limit) {
                self.drop(slot, c);
            }
        };
    }

    noinline fn expireRead(self: *Worker, slot: usize, conn: *Conn) void {
        conn.read_deadline = .none;
        conn.in.clearRetainingCapacity();
        conn.close_after_flush = true;
        self.desk.respondStatic(conn, 408) catch return self.drop(slot, conn);
        if (conn.pending.count == 0) return self.drop(slot, conn);
        self.poller.arm(conn.stream.fd, slot, .write) catch self.drop(slot, conn);
    }

    fn serviceTimed(self: *Worker, slot: usize, conn: *Conn, ev: io.Event) void {
        const began = io.monotonicNs();
        self.service(slot, conn, ev);
        const now = io.monotonicNs();
        if (now - began > sweep_ns) self.excuse(now - began, now);
    }

    fn service(self: *Worker, slot: usize, conn: *Conn, ev: io.Event) void {
        conn.last_active_ns = io.monotonicNs();
        if (conn.pending.count != 0) {
            if (!self.desk.flush(conn)) return self.drop(slot, conn);
            if (conn.pending.count != 0) {
                self.poller.arm(conn.stream.fd, slot, .write) catch self.drop(slot, conn);
                return;
            }
            if (conn.close_after_flush) return self.drop(slot, conn);
        }
        if (conn.last_active_ns >= conn.read_deadline.at_ns) return self.expireRead(slot, conn);
        if (ev.readable or ev.hangup or !ev.writable) {
            if (!self.readAvailable(conn)) {
                // Peer closed: still answer what is already buffered, then close.
                conn.close_after_flush = true;
            } else if (ev.hangup or (conn.waiting != null and conn.stream.peerClosed())) {
                // The poller has told, or was not asked: see `acceptAll`.
                conn.half_closed = true;
            }
            // It had sent nothing yet, so it has not waited.
            if (conn.in.items.len == 0) conn.waiting = null;
        }
        self.proceed(slot, conn);
    }

    /// Answer what has been read, and see what to wait for next.
    fn proceed(self: *Worker, slot: usize, conn: *Conn) void {
        const away = self.processRequests(slot, conn) catch away: {
            conn.close_after_flush = true;
            break :away false;
        };
        if (away) return;
        if (conn.pending.count != 0) {
            self.poller.arm(conn.stream.fd, slot, .write) catch self.drop(slot, conn);
            return;
        }
        if (conn.close_after_flush) return self.drop(slot, conn);
        self.poller.arm(conn.stream.fd, slot, .read) catch self.drop(slot, conn);
    }

    noinline fn takeIn(self: *Worker) void {
        const pipe = self.inbox.pipe.read;
        var bytes: [64]u8 = undefined;
        _ = pipe.read(&bytes) catch {};
        // If that was not all of them, the poller tells of the rest.
        self.poller.arm(pipe.fd, wake_token, .read) catch {};
        var list = self.inbox.first.swap(null, .acquire);
        while (list) |conn| {
            list = conn.next;
            const errand = conn.errand orelse {
                self.adopt(conn);
                continue;
            };
            conn.errand = null;
            self.away -= 1;
            conn.last_active_ns = io.monotonicNs();
            if (!self.consume(conn, errand.head) or errand.failed) {
                conn.close_after_flush = true;
                conn.in.clearRetainingCapacity();
            }
            self.proceed(errand.slot, conn);
        }
    }

    /// Reads everything available. Returns false once the peer has closed.
    fn readAvailable(self: *Worker, conn: *Conn) bool {
        const cfg = self.server.config;
        const cap = cfg.max_header_bytes +| cfg.max_body_bytes +| 1;
        while (true) {
            const available = cap -| conn.in.items.len;
            if (available == 0) return true;
            conn.in.ensureUnusedCapacity(self.server.gpa, @min(16 * 1024, available)) catch return false;
            const unused = conn.in.allocatedSlice()[conn.in.items.len..];
            const room = unused[0..@min(available, unused.len)];
            const n = conn.stream.read(room) catch |e| switch (e) {
                error.WouldBlock => return true,
                else => return false,
            };
            if (n == 0) return false;
            if (conn.in.items.len == 0 and cfg.read_timeout_ms != 0)
                conn.read_deadline = .fromNowMs(cfg.read_timeout_ms);
            conn.in.items.len += n;
            // A short read drained the socket: skip the read that would only
            // return EAGAIN. Anything arriving later wakes the re-armed poller.
            if (n < room.len) return true;
        }
    }

    /// Answers every complete request in the read buffer (pipelining). True
    /// if the connection is away with one of them.
    fn processRequests(self: *Worker, slot: usize, conn: *Conn) !bool {
        const cfg = self.server.config;
        while (conn.in.items.len > 0 and conn.pending.count == 0) {
            const head = parseHead(conn.in.items, cfg.max_header_bytes, cfg.max_body_bytes) catch |e| {
                const status: u16 = switch (e) {
                    error.HeaderTooLarge => 431,
                    error.BodyTooLarge => 413,
                    error.LengthRequired => 411,
                    error.Unsupported => 501,
                    error.BadRequest => 400,
                };
                try self.desk.respondStatic(conn, status);
                conn.close_after_flush = true;
                conn.in.clearRetainingCapacity();
                return false;
            } orelse return false;
            const total = head.head_len + head.content_length;
            if (conn.in.items.len < total) {
                if (head.expect_continue and !conn.sent_continue) {
                    conn.sent_continue = true;
                    try self.desk.queue(conn, &.{"HTTP/1.1 100 Continue\r\n\r\n"}, false);
                }
                return false;
            }
            conn.sent_continue = false;
            const began = io.monotonicNs();
            const since = conn.arrival(&self.queue);
            conn.waiting = null;
            const deadline: io.Deadline = if (cfg.request_timeout_ms) |ms| .{ .at_ns = since.ns +| ms *| std.time.ns_per_ms } else .none;
            const overdue = self.isOverdue(began, since);
            const away = try self.desk.answer(conn, head, began, deadline, overdue);
            if (!away) {
                const now = io.monotonicNs();
                if (!overdue) self.pace.add(now - began);
                self.queue.count(now, if (overdue) self.pace.mean_ns else now - began, self.patienceNs());
            }
            if (away) {
                conn.errand = .{ .inbox = self.inbox, .slot = slot, .head = head, .began_ns = began, .deadline = deadline };
                self.away += 1;
                self.server.heavy.?.put(conn);
                return true;
            }
            if (!self.consume(conn, head)) return false;
        }
        return false;
    }

    fn isOverdue(self: *Worker, now: u64, since: Moment) bool {
        const config = self.server.config;
        const most_ns = if (config.max_wait_ms) |ms| @as(u64, ms) * std.time.ns_per_ms else @max(self.pace.slow_ns / 2, 10 * std.time.ns_per_ms);
        return self.queue.refuses(now, since, most_ns, self.patienceNs());
    }

    fn patienceNs(self: *const Worker) u64 {
        return @as(u64, self.server.config.patience_ms) * std.time.ns_per_ms;
    }

    /// Remove an answered request from the read buffer. False if it was the
    /// connection's last one.
    fn consume(self: *Worker, conn: *Conn, head: Head) bool {
        const cfg = self.server.config;
        const total = head.head_len + head.content_length;
        std.mem.copyForwards(u8, conn.in.items[0 .. conn.in.items.len - total], conn.in.items[total..]);
        conn.in.items.len -= total;
        conn.read_deadline = if (conn.in.items.len == 0 or cfg.read_timeout_ms == 0)
            .none
        else
            .fromNowMs(cfg.read_timeout_ms);
        if (conn.in.items.len == 0) conn.answered = .{ .ns = io.monotonicNs(), .done = self.queue.done };
        if (head.keep_alive and !self.server.stopping.load(.acquire)) return true;
        conn.close_after_flush = true;
        conn.in.clearRetainingCapacity();
        return false;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const Echo = struct {
    fn handle(_: *anyopaque, ctx: *Ctx, req: *const Request, res: *Response) void {
        if (std.mem.eql(u8, req.path, "/big")) {
            res.body.appendNTimes(res.gpa, 'x', 4 * 1024 * 1024) catch {};
            return;
        }
        if (std.mem.eql(u8, req.path, "/fill")) {
            while (res.gpa.alloc(u8, 64)) |_| {} else |_| {}
            while (res.gpa.alloc(u8, 1)) |_| {} else |_| {}
            return;
        }
        if (std.mem.eql(u8, req.path, "/forever")) {
            while (!ctx.deadline.expired()) std.atomic.spinLoopHint();
            res.status = 504;
            return;
        }
        if (std.mem.eql(u8, req.path, "/slow")) {
            io.sleepMs(600);
            res.body.appendNTimes(res.gpa, 'x', 4 * 1024 * 1024) catch {};
            return;
        }
        res.body.print(res.gpa, "{s} {s} q={d}", .{ @tagName(req.method), req.path, req.query.len }) catch {};
        for (req.query) |p| res.body.print(res.gpa, " {s}={s}", .{ p.key, p.value }) catch {};
        if (req.body.len > 0) res.body.print(res.gpa, " body={s}", .{req.body}) catch {};
    }
};

fn startEcho(server: *Server) !void {
    server.* = Server.init(testing.allocator, .{ .address = .loopback_any_port, .threads = 2, .max_header_bytes = 1024, .max_body_bytes = 1 << 20 }, .{ .context = server, .handle = Echo.handle });
    try server.start();
}

fn readResponse(stream: io.Stream, buf: []u8) ![]const u8 {
    const poller = try io.Poller.init();
    defer poller.deinit();
    const deadline = io.Deadline.fromNowMs(5000);
    var got: usize = 0;
    while (true) {
        if (deadline.expired()) return error.ResponseTimedOut;
        if (got == buf.len) return error.ResponseTooLarge;
        try poller.arm(stream.fd, 1, .read);
        var events: [1]io.Event = undefined;
        const wait_ms: u32 = @intCast(@max(1, deadline.remainingNs() / std.time.ns_per_ms));
        if ((try poller.wait(&events, wait_ms)).len == 0) continue;
        const n = try stream.read(buf[got..]);
        if (n == 0) return buf[0..got];
        got += n;
        if (std.mem.indexOf(u8, buf[0..got], "\r\n\r\n")) |he| {
            if (std.mem.startsWith(u8, buf[0..he], "HTTP/1.1 100 ")) return buf[0 .. he + 4];
            const cl_at = std.mem.indexOf(u8, buf[0..he], "Content-Length: ").?;
            const cl_end = std.mem.indexOfScalarPos(u8, buf, cl_at, '\r').?;
            const cl = try std.fmt.parseInt(usize, buf[cl_at + 16 .. cl_end], 10);
            if (got >= he + 4 + cl) return buf[0 .. he + 4 + cl];
        }
    }
}

test "head parsing" {
    const h = (try parseHead("POST /route?a=1 HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello", 1024, 1024)).?;
    try testing.expectEqual(Method.POST, h.method);
    try testing.expectEqualStrings("/route?a=1", h.target);
    try testing.expectEqual(@as(usize, 5), h.content_length);
    try testing.expect(!h.keep_alive);
    try testing.expectEqual(@as(?Head, null), try parseHead("GET / HTTP/1.1\r\nHost: x\r\n", 1024, 1024));
    try testing.expectError(error.HeaderTooLarge, parseHead("GET / HTTP/1.1\r\n" ++ "X: " ++ rep('y', 2000), 1024, 1024));
    try testing.expectError(error.BodyTooLarge, parseHead("POST / HTTP/1.1\r\nContent-Length: 999999\r\n\r\n", 1024, 1024));
    try testing.expectError(error.BadRequest, parseHead("GARBAGE\r\n\r\n", 1024, 1024));
    try testing.expectError(error.Unsupported, parseHead("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n", 1024, 1024));
    const h10 = (try parseHead("GET / HTTP/1.0\r\n\r\n", 1024, 1024)).?;
    try testing.expect(!h10.keep_alive);
}

test "query decoding" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const q = try parseQuery(arena_state.allocator(), "json=%7B%22a%22%3A1%7D&units=mi&flag&x=a+b&bad=%zz");
    try testing.expectEqual(@as(usize, 5), q.len);
    try testing.expectEqualStrings("{\"a\":1}", q[0].value);
    try testing.expectEqualStrings("a b", q[3].value);
    try testing.expectEqualStrings("%zz", q[4].value);
}

test "server: keep-alive, pipelining, partial writes, limits" {
    var server: Server = undefined;
    try startEcho(&server);
    defer server.stop();
    const addr = io.Address.loopback(server.port);
    var buf: [1 << 16]u8 = undefined;

    // Keep-alive: two requests on one connection.
    {
        const s = try io.Stream.connect(addr);
        defer s.close();
        try s.writeAll("GET /status?verbose=true HTTP/1.1\r\nHost: x\r\n\r\n");
        const r1 = try readResponse(s, &buf);
        try testing.expect(std.mem.startsWith(u8, r1, "HTTP/1.1 200 OK"));
        try testing.expect(std.mem.endsWith(u8, r1, "GET /status q=1 verbose=true"));
        try s.writeAll("POST /height HTTP/1.1\r\nContent-Length: 2\r\n\r\n{}");
        const r2 = try readResponse(s, &buf);
        try testing.expect(std.mem.endsWith(u8, r2, "POST /height q=0 body={}"));
    }
    // Pipelining and a request split across writes.
    {
        const s = try io.Stream.connect(addr);
        defer s.close();
        try s.writeAll("GET /a HTTP/1.1\r\n\r\nGET /b HTTP/1.1\r\n\r\nPOST /c HTTP/1.1\r\nContent-Le");
        try s.writeAll("ngth: 3\r\n\r\nab");
        try s.writeAll("c");
        var all: [1024]u8 = undefined;
        var got: usize = 0;
        while (std.mem.count(u8, all[0..got], "HTTP/1.1 200") < 3 or !std.mem.endsWith(u8, all[0..got], "body=abc")) got += try s.read(all[got..]);
        try testing.expect(std.mem.indexOf(u8, all[0..got], "GET /a").? < std.mem.indexOf(u8, all[0..got], "GET /b").?);
    }
    // A response much larger than the socket buffer.
    {
        const s = try io.Stream.connect(addr);
        defer s.close();
        try s.writeAll("GET /big HTTP/1.1\r\n\r\n");
        const big = try testing.allocator.alloc(u8, 5 << 20);
        defer testing.allocator.free(big);
        const r = try readResponse(s, big);
        try testing.expect(r.len > 4 * 1024 * 1024);
    }
    // Oversized header and body.
    inline for (.{ .{ "GET / HTTP/1.1\r\nX: " ++ rep('y', 1500) ++ "\r\n\r\n", "431" }, .{ "POST / HTTP/1.1\r\nContent-Length: 99999999\r\n\r\n", "413" }, .{ "BROKEN\r\n\r\n", "400" } }) |case| {
        const s = try io.Stream.connect(addr);
        defer s.close();
        try s.writeAll(case[0]);
        const r = try readResponse(s, &buf);
        try testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 " ++ case[1]));
        try testing.expect(std.mem.indexOf(u8, r, "Connection: close") != null);
    }
    // Connection: close is honoured.
    {
        const s = try io.Stream.connect(addr);
        defer s.close();
        try s.writeAll("GET /x HTTP/1.1\r\nConnection: close\r\n\r\n");
        _ = try readResponse(s, &buf);
        var tail: [16]u8 = undefined;
        try testing.expectEqual(@as(usize, 0), try s.read(&tail));
    }
}

test "server sends 100 Continue before reading the body" {
    var server: Server = undefined;
    try startEcho(&server);
    defer server.stop();
    const stream = try io.Stream.connect(.loopback(server.port));
    defer stream.close();
    try stream.writeAll("POST /echo HTTP/1.1\r\nContent-Length: 4\r\nExpect: 100-continue\r\n\r\n");
    var buf: [512]u8 = undefined;
    try testing.expectEqualStrings("HTTP/1.1 100 Continue\r\n\r\n", try readResponse(stream, &buf));
    try stream.writeAll("body");
    const response = try readResponse(stream, &buf);
    try testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 200"));
    try testing.expect(std.mem.endsWith(u8, response, "body=body"));
}

test "server gives incomplete bodies a read deadline even before idle timeout" {
    var server: Server = undefined;
    server = Server.init(testing.allocator, .{
        .threads = 1,
        .address = .loopback_any_port,
        .read_timeout_ms = 80,
        .idle_timeout_ms = 20_000,
    }, .{ .context = &server, .handle = Echo.handle });
    try server.start();
    defer server.stop();
    const stream = try io.Stream.connect(.loopback(server.port));
    defer stream.close();
    try stream.writeAll("POST /echo HTTP/1.1\r\nContent-Length: 5\r\n\r\na");
    var buf: [512]u8 = undefined;
    const response = try readResponse(stream, &buf);
    try testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 408"));
    try testing.expect(std.mem.indexOf(u8, response, "Connection: close") != null);
}

test "a request that fills its memory is told so" {
    var server: Server = undefined;
    server = Server.init(testing.allocator, .{
        .threads = 1,
        .address = .loopback_any_port,
        .arena_cap_bytes = 256 * 1024,
    }, .{ .context = &server, .handle = Echo.handle });
    try server.start();
    defer server.stop();
    const stream = try io.Stream.connect(.loopback(server.port));
    defer stream.close();
    var buf: [512]u8 = undefined;
    for (0..3) |_| {
        try stream.writeAll("GET /fill HTTP/1.1\r\n\r\n");
        try testing.expect(std.mem.startsWith(u8, try readResponse(stream, &buf), "HTTP/1.1 413"));
        try stream.writeAll("GET /echo HTTP/1.1\r\n\r\n");
        try testing.expect(std.mem.endsWith(u8, try readResponse(stream, &buf), "GET /echo q=0"));
    }
}

test "a handler that would go on for ever ends at the deadline" {
    var server: Server = undefined;
    server = Server.init(testing.allocator, .{
        .threads = 1,
        .address = .loopback_any_port,
        .request_timeout_ms = 100,
    }, .{ .context = &server, .handle = Echo.handle });
    try server.start();
    defer server.stop();
    const stream = try io.Stream.connect(.loopback(server.port));
    defer stream.close();
    var buf: [512]u8 = undefined;
    for (0..2) |_| {
        const began = io.monotonicNs();
        try stream.writeAll("GET /forever HTTP/1.1\r\n\r\n");
        try testing.expect(std.mem.startsWith(u8, try readResponse(stream, &buf), "HTTP/1.1 504"));
        // The time counts from when the worker last looked for requests, which
        // may be shortly before this one was sent.
        try testing.expect(io.monotonicNs() - began >= 50 * std.time.ns_per_ms);
        // The only worker is there for the next request.
        try stream.writeAll("GET /echo HTTP/1.1\r\n\r\n");
        try testing.expect(std.mem.endsWith(u8, try readResponse(stream, &buf), "GET /echo q=0"));
    }
}

test "the client is told where the time went if the operator wants it" {
    const Clerk = struct {
        fn handle(_: *anyopaque, ctx: *Ctx, req: *const Request, res: *Response) void {
            res.writeBody("done") catch {};
            if (std.mem.eql(u8, req.path, "/none")) return;
            ctx.record.phase_ns[@backingInt(metrics.Phase.parse)] = 61_250;
            ctx.record.phase_ns[@backingInt(metrics.Phase.search)] = 12_000_000;
        }
    };
    for ([_]bool{ true, false }) |told| {
        var server: Server = undefined;
        server = Server.init(testing.allocator, .{ .threads = 1, .address = .loopback_any_port, .server_timing = told }, .{ .context = &server, .handle = Clerk.handle });
        try server.start();
        defer server.stop();
        const stream = try io.Stream.connect(.loopback(server.port));
        defer stream.close();
        var buf: [512]u8 = undefined;
        try stream.writeAll("GET /some HTTP/1.1\r\n\r\n");
        const line = "\r\nServer-Timing: parse;dur=0.061250, search;dur=12.000000\r\n";
        try testing.expectEqual(told, std.mem.indexOf(u8, try readResponse(stream, &buf), line) != null);
        try stream.writeAll("GET /none HTTP/1.1\r\n\r\n");
        try testing.expect(std.mem.indexOf(u8, try readResponse(stream, &buf), "Server-Timing") == null);
    }
}

test "a slow answer counts as idle time for no connection" {
    var server: Server = undefined;
    server = Server.init(testing.allocator, .{
        .threads = 1,
        .address = .loopback_any_port,
        .idle_timeout_ms = 300,
        .read_timeout_ms = 300,
    }, .{ .context = &server, .handle = Echo.handle });
    try server.start();
    defer server.stop();
    const address = io.Address.loopback(server.port);
    const slow = try io.Stream.connect(address);
    defer slow.close();
    const waiting = try io.Stream.connect(address);
    defer waiting.close();
    const partial = try io.Stream.connect(address);
    defer partial.close();
    // The worker has half of this request when the slow one comes in.
    try partial.writeAll("POST /echo HTTP/1.1\r\nContent-Length: 4\r\n\r\nbo");
    io.sleepMs(50);
    try slow.writeAll("GET /slow HTTP/1.1\r\n\r\n");
    io.sleepMs(50);
    try waiting.writeAll("GET /echo HTTP/1.1\r\n\r\n");
    try partial.writeAll("dy");

    const storage = try testing.allocator.alloc(u8, 5 << 20);
    defer testing.allocator.free(storage);
    const response = try readResponse(slow, storage);
    const header_end = std.mem.indexOf(u8, response, "\r\n\r\n").? + 4;
    try testing.expectEqual(4 << 20, response.len - header_end);
    var buf: [512]u8 = undefined;
    try testing.expect(std.mem.endsWith(u8, try readResponse(waiting, &buf), "GET /echo q=0"));
    try testing.expect(std.mem.endsWith(u8, try readResponse(partial, &buf), "body=body"));
}

test "backpressure preserves arena bytes while the same worker serves another connection" {
    var server: Server = undefined;
    server = Server.init(testing.allocator, .{
        .threads = 1,
        .address = .loopback_any_port,
        .idle_timeout_ms = 5_000,
    }, .{ .context = &server, .handle = Echo.handle });
    try server.start();
    var draining = false;
    defer if (!draining) server.stop();
    const address = io.Address.loopback(server.port);
    const large = try io.Stream.connect(address);
    defer large.close();
    try large.writeAll("GET /big HTTP/1.1\r\n\r\n");

    // Let the large response begin without consuming its bytes.
    const poller = try io.Poller.init();
    defer poller.deinit();
    try poller.arm(large.fd, 1, .read);
    var events: [1]io.Event = undefined;
    try testing.expect((try poller.wait(&events, 5000)).len == 1);
    const small = try io.Stream.connect(address);
    defer small.close();
    try small.writeAll("GET /echo?worker=one HTTP/1.1\r\n\r\n");
    var buf: [512]u8 = undefined;
    try testing.expect(std.mem.endsWith(u8, try readResponse(small, &buf), "GET /echo q=1 worker=one"));
    const body_storage = try testing.allocator.alloc(u8, 5 << 20);
    defer testing.allocator.free(body_storage);
    const stop_thread = try std.Thread.spawn(.{}, Server.stop, .{&server});
    draining = true;
    defer stop_thread.join();
    const response = try readResponse(large, body_storage);
    const header_end = std.mem.indexOf(u8, response, "\r\n\r\n").? + 4;
    try testing.expectEqual(4 << 20, response.len - header_end);
    try testing.expect(std.mem.allEqual(u8, response[header_end..], 'x'));
}

test "worker serves warmed keep-alive requests with zero backing allocations" {
    const Check = struct {
        counter: *arena_mod.CountingAllocator,
        requests: usize = 0,
        warm_calls: usize = 0,
        stable: bool = true,
        locale_lookup_alloc_free: bool = false,

        fn handle(context: *anyopaque, ctx: *Ctx, req: *const Request, res: *Response) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.requests == 0) {
                const before_lookup = self.counter.calls();
                const locale = @import("../narrative/dictionary.zig").forLanguage(req.body);
                self.locale_lookup_alloc_free = self.counter.calls() == before_lookup and
                    std.mem.eql(u8, locale.language_tag, "pt-PT");
            }
            if (self.requests == 1) self.warm_calls = self.counter.calls();
            if (self.requests > 1) self.stable = self.stable and self.warm_calls == self.counter.calls();
            self.requests += 1;
            Echo.handle(context, ctx, req, res);
        }
    };
    var count = arena_mod.CountingAllocator.init(testing.allocator);
    var check: Check = .{ .counter = &count };
    var counters: metrics.Counters = try .init(testing.allocator, 1, &.{"none"});
    defer counters.deinit(testing.allocator);
    const pipe = try io.Pipe.open();
    defer pipe.read.close();
    var log: Log = try .over(testing.allocator, 1, .{ .requests = 1 }, pipe.write, true);
    defer log.deinit();
    try log.start();
    var server = Server.init(count.allocator(), .{ .threads = 1, .address = .loopback_any_port }, .{ .context = &check, .handle = Check.handle });
    server.observer = .{ .counters = &counters, .log = &log };
    try server.start();
    {
        defer server.stop();
        const stream = try io.Stream.connect(.loopback(server.port));
        defer stream.close();
        var buf: [512]u8 = undefined;
        for (0..20) |_| {
            try stream.writeAll("POST /echo?keep=1 HTTP/1.1\r\nContent-Length: 2\r\n\r\npt");
            try testing.expect(std.mem.endsWith(u8, try readResponse(stream, &buf), "POST /echo q=1 keep=1 body=pt"));
        }
    }
    // Check the worker's snapshots only after joining its thread.
    try testing.expectEqual(20, check.requests);
    try testing.expect(check.stable);
    try testing.expect(check.locale_lookup_alloc_free);
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try counters.write(&text.writer);
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const samples = try metrics.parseText(storage.allocator(), text.written());
    try testing.expectEqual(20, samples.get("zr_http_requests_total{action=\"none\",status=\"200\"}").?);
    try testing.expectEqual(0, samples.get("zr_http_open_connections").?);
    try testing.expect(samples.get("zr_request_memory_peak_bytes").? > 0);
}

fn rep(comptime ch: u8, comptime n: usize) *const [n]u8 {
    const a: [n]u8 = @splat(ch);
    return &a;
}

/// Requests to `/heavy` wait for the gate on the threads for heavy ones.
const Gated = struct {
    open: std.atomic.Value(bool) = .init(false),
    calls: std.atomic.Value(usize) = .init(0),

    fn handle(context: *anyopaque, ctx: *Ctx, req: *const Request, res: *Response) void {
        const self: *Gated = @ptrCast(@alignCast(context));
        if (!std.mem.startsWith(u8, req.path, "/heavy")) return Echo.handle(context, ctx, req, res);
        switch (ctx.place()) {
            .now => {},
            .later => return,
            .refused => {
                res.status = 503;
                return;
            },
        }
        _ = self.calls.fetchAdd(1, .monotonic);
        while (!self.open.load(.acquire)) io.sleepMs(1);
        if (std.mem.eql(u8, req.path, "/heavy/big")) return res.body.appendNTimes(res.gpa, 'x', 4 * 1024 * 1024) catch {};
        res.body.print(res.gpa, "{s} by {d} with {s}", .{ req.path, ctx.worker_id, req.body }) catch {};
    }

    fn until(counter: anytype, count: usize) !void {
        const deadline = io.Deadline.fromNowMs(5000);
        while (counter.load(.monotonic) != count) {
            if (deadline.expired()) return error.TimedOut;
            io.sleepMs(1);
        }
    }
};

test "a heavy request keeps nobody waiting" {
    var gated: Gated = .{};
    var server: Server = .init(testing.allocator, .{
        .address = .loopback_any_port,
        .threads = 1,
        .heavy_threads = 1,
        .heavy_queue = 1,
        .read_timeout_ms = 50,
        .drain_timeout_ms = 5000,
    }, .{ .context = &gated, .handle = Gated.handle });
    var counters: metrics.Counters = try .init(testing.allocator, 2, &.{"none"});
    defer counters.deinit(testing.allocator);
    server.observer = .{ .counters = &counters };
    try server.start();
    defer server.stop();
    // Whatever fails below, no thread waits for ever.
    defer gated.open.store(true, .release);
    const address = io.Address.loopback(server.port);
    const load = &server.heavy.?.load;
    var buf: [4096]u8 = undefined;

    // One runs, one waits, and a third is refused. A request behind the
    // first one on the same connection takes its turn.
    const first = try io.Stream.connect(address);
    defer first.close();
    try first.writeAll("POST /heavy/1 HTTP/1.1\r\nContent-Length: 3\r\n\r\noneGET /after HTTP/1.1\r\n\r\n");
    try Gated.until(&gated.calls, 1);
    const second = try io.Stream.connect(address);
    defer second.close();
    try second.writeAll("GET /heavy/big HTTP/1.1\r\n\r\n");
    try Gated.until(&load.waiting, 1);
    const third = try io.Stream.connect(address);
    defer third.close();
    try third.writeAll("GET /heavy/3 HTTP/1.1\r\n\r\n");
    try testing.expect(std.mem.startsWith(u8, try readResponse(third, &buf), "HTTP/1.1 503"));
    // The only worker still answers others, for longer than it lets anybody
    // take to send a request.
    for (0..20) |_| {
        try third.writeAll("GET /light HTTP/1.1\r\n\r\n");
        try testing.expect(std.mem.endsWith(u8, try readResponse(third, &buf), "GET /light q=0"));
        io.sleepMs(10);
    }
    gated.open.store(true, .release);
    var got: usize = 0;
    while (std.mem.indexOf(u8, buf[0..got], "GET /after q=0") == null) {
        const n = try first.read(buf[got..]);
        if (n == 0) return error.Closed;
        got += n;
    }
    try testing.expect(std.mem.indexOf(u8, buf[0..got], "/heavy/1 by 1 with oneHTTP/1.1 200 OK") != null);
    const big = try testing.allocator.alloc(u8, 5 << 20);
    defer testing.allocator.free(big);
    try testing.expect((try readResponse(second, big)).len > 4 * 1024 * 1024);
    // Its connection goes on as any other.
    try second.writeAll("GET /heavy/4 HTTP/1.1\r\nConnection: close\r\n\r\n");
    try testing.expect(std.mem.endsWith(u8, try readResponse(second, &buf), "/heavy/4 by 1 with "));
    try testing.expectEqual(0, try second.read(&buf));
    try testing.expectEqual(1, load.refused.load(.monotonic));
    try Gated.until(&load.running, 0);
}

test "a server that stops finishes its heavy requests" {
    var gated: Gated = .{};
    var server: Server = .init(testing.allocator, .{ .address = .loopback_any_port, .threads = 2, .heavy_threads = 1, .drain_timeout_ms = 50 }, .{ .context = &gated, .handle = Gated.handle });
    try server.start();
    var streams: [2]io.Stream = undefined;
    for (&streams, 0..) |*stream, i| {
        stream.* = try io.Stream.connect(.loopback(server.port));
        try stream.writeAll("GET /heavy HTTP/1.1\r\n\r\n");
        if (i == 0) try Gated.until(&gated.calls, 1) else try Gated.until(&server.heavy.?.load.waiting, 1);
    }
    defer for (streams) |stream| stream.close();
    const opener = try std.Thread.spawn(.{}, struct {
        fn run(gate: *std.atomic.Value(bool)) void {
            io.sleepMs(400);
            gate.store(true, .release);
        }
    }.run, .{&gated.open});
    defer opener.join();
    server.stop();
    // The one under way is answered. The time was up for the other.
    var buf: [512]u8 = undefined;
    try testing.expect(std.mem.startsWith(u8, try readResponse(streams[0], &buf), "HTTP/1.1 200"));
    try testing.expect(std.mem.startsWith(u8, try readResponse(streams[1], &buf), "HTTP/1.1 503"));
    try testing.expectEqual(1, gated.calls.load(.monotonic));
}

test "a request that would wait past its deadline is refused" {
    var heavy: Heavy = .{ .crew = .{ .size = 2 }, .depth = 10, .running = 2, .usual_ns = 3 * std.time.ns_per_s };
    for (0..4) |_| try testing.expect(heavy.admit(.fromNowMs(5000)));
    // Two rounds of two are before it.
    try testing.expect(!heavy.admit(.fromNowMs(5000)));
    try testing.expect(heavy.admit(.fromNowMs(9000)));
    heavy.running = 1;
    try testing.expect(heavy.admit(.fromNowMs(1)));
}

test "a body that belongs to others is sent whole and released once" {
    const Lender = struct {
        body: []const u8,
        released: std.atomic.Value(usize) = .init(0),

        fn handle(context: *anyopaque, _: *Ctx, req: *const Request, res: *Response) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            const small = std.mem.eql(u8, req.path, "/small");
            res.held = .{ .body = if (small) self.body[0..10] else self.body, .context = self, .release = release };
        }

        fn release(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            _ = self.released.fetchAdd(1, .monotonic);
        }
    };
    const body = try testing.allocator.alloc(u8, 32 << 20);
    defer testing.allocator.free(body);
    for (body, 0..) |*byte, i| byte.* = @intCast('a' + i % 23);
    var lender: Lender = .{ .body = body };
    var server: Server = .init(testing.allocator, .{ .address = .loopback_any_port, .threads = 1 }, .{ .context = &lender, .handle = Lender.handle });
    try server.start();
    defer server.stop();
    const address = io.Address.loopback(server.port);
    const buf = try testing.allocator.alloc(u8, 33 << 20);
    defer testing.allocator.free(buf);
    {
        const client = try io.Stream.connect(address);
        defer client.close();
        try client.writeAll("GET /large HTTP/1.1\r\n\r\n");
        // More than the socket takes at once, so it is still on its way.
        io.sleepMs(50);
        try testing.expectEqual(0, lender.released.load(.monotonic));
        const answer = try readResponse(client, buf);
        try testing.expect(std.mem.endsWith(u8, answer, body));
        try client.writeAll("GET /small HTTP/1.1\r\n\r\n");
        try testing.expect(std.mem.endsWith(u8, try readResponse(client, buf), "\r\n\r\nabcdefghij"));
        try Gated.until(&lender.released, 2);
    }
    // A client that leaves early.
    const client = try io.Stream.connect(address);
    try client.writeAll("GET /large HTTP/1.1\r\n\r\n");
    io.sleepMs(50);
    client.close();
    try Gated.until(&lender.released, 3);
}

test "work for a client that left is given up" {
    const Patient = struct {
        started: std.atomic.Value(usize) = .init(0),
        given_up: std.atomic.Value(usize) = .init(0),

        fn handle(context: *anyopaque, ctx: *Ctx, req: *const Request, res: *Response) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (req.path.len == 1) return Echo.handle(context, ctx, req, res);
            if (std.mem.eql(u8, req.path, "/heavy")) switch (ctx.place()) {
                .now => {},
                .later, .refused => return,
            };
            _ = self.started.fetchAdd(1, .monotonic);
            const most = io.Deadline.fromNowMs(if (std.mem.eql(u8, req.path, "/half")) 50 else 5000);
            while (!most.expired()) if (ctx.cancelled()) {
                _ = self.given_up.fetchAdd(1, .monotonic);
                return;
            };
            res.writeBody("done") catch {};
        }
    };
    var patient: Patient = .{};
    var server: Server = .init(testing.allocator, .{ .address = .loopback_any_port, .threads = 1, .heavy_threads = 1 }, .{ .context = &patient, .handle = Patient.handle });
    var counters: metrics.Counters = try .init(testing.allocator, 2, &.{"none"});
    defer counters.deinit(testing.allocator);
    server.observer = .{ .counters = &counters };
    try server.start();
    defer server.stop();
    const address = io.Address.loopback(server.port);
    const left = struct {
        fn count(all: *const metrics.Counters) !usize {
            var text: std.Io.Writer.Allocating = .init(testing.allocator);
            defer text.deinit();
            try all.write(&text.writer);
            const name = "status=\"499\"} ";
            const at = std.mem.indexOf(u8, text.written(), name) orelse return 0;
            const digits = text.written()[at + name.len ..];
            return std.fmt.parseInt(usize, digits[0..std.mem.indexOfScalar(u8, digits, '\n').?], 10);
        }
    }.count;
    // On a worker and on a thread for heavy requests.
    for ([_][]const u8{ "GET /light HTTP/1.1\r\n\r\n", "GET /heavy HTTP/1.1\r\n\r\n" }, 1..) |text, n| {
        const client = try io.Stream.connect(address);
        try client.writeAll(text);
        try Gated.until(&patient.started, n);
        client.close();
        const until = io.Deadline.fromNowMs(2000);
        while (patient.given_up.load(.monotonic) != n) {
            if (until.expired()) return error.TimedOut;
            io.sleepMs(1);
        }
    }
    // One that waits behind another is not begun.
    const ahead = try io.Stream.connect(address);
    try ahead.writeAll("GET /heavy HTTP/1.1\r\n\r\n");
    try Gated.until(&patient.started, 3);
    const behind = try io.Stream.connect(address);
    try behind.writeAll("GET /heavy HTTP/1.1\r\n\r\n");
    try Gated.until(&server.heavy.?.load.waiting, 1);
    behind.close();
    ahead.close();
    const until = io.Deadline.fromNowMs(2000);
    while (try left(&counters) != 4) {
        if (until.expired()) return error.TimedOut;
        io.sleepMs(1);
    }
    try testing.expectEqual(3, patient.started.load(.monotonic));
    // One that closed only its own side by the time its request is read gets
    // the answer. The worker is busy until both are there.
    const busy = try io.Stream.connect(address);
    defer busy.close();
    try busy.writeAll("GET /half HTTP/1.1\r\n\r\n");
    try Gated.until(&patient.started, 4);
    const half = try io.Stream.connect(address);
    defer half.close();
    try half.writeAll("GET /half HTTP/1.1\r\n\r\n");
    half.shutdownWrite();
    var buf: [512]u8 = undefined;
    for ([_]io.Stream{ busy, half }) |stream|
        try testing.expect(std.mem.endsWith(u8, try readResponse(stream, &buf), "done"));
    try testing.expectEqual(3, patient.given_up.load(.monotonic));
    try testing.expectEqual(4, try left(&counters));
}

test "a few connections are spread over all workers" {
    const Named = struct {
        fn handle(_: *anyopaque, ctx: *Ctx, _: *const Request, res: *Response) void {
            res.body.append(res.gpa, '0' + @as(u8, @intCast(ctx.worker_id))) catch {};
        }

        /// The worker that answers.
        fn ask(stream: io.Stream) !usize {
            var buf: [512]u8 = undefined;
            try stream.writeAll("GET / HTTP/1.1\r\n\r\n");
            const answer = try readResponse(stream, &buf);
            return answer[answer.len - 1] - '0';
        }
    };
    const workers = 3;
    var none: u8 = 0;
    var server: Server = .init(testing.allocator, .{ .address = .loopback_any_port, .threads = workers }, .{ .context = &none, .handle = Named.handle });
    try server.start();
    defer server.stop();
    const address: io.Address = .loopback(server.port);
    var streams: [2 * workers]?io.Stream = @splat(null);
    defer for (streams) |stream| if (stream) |open| open.close();
    var homes: [2 * workers]usize = undefined;
    var counts: [workers]usize = @splat(0);
    for (&streams, &homes) |*stream, *home| {
        stream.* = try .connect(address);
        home.* = try Named.ask(stream.*.?);
        counts[home.*] += 1;
    }
    for (counts) |count| try testing.expectEqual(2, count);
    // They stay where they are.
    for (streams, homes) |stream, home| try testing.expectEqual(home, try Named.ask(stream.?));

    // The next two go where two have left.
    const gone = homes[0];
    for (&streams, homes) |*stream, home| if (home == gone) {
        stream.*.?.close();
        stream.* = null;
    };
    for (0..500) |_| {
        if (server.inboxes.items[gone].open.load(.monotonic) == 0) break;
        io.sleepMs(10);
    }
    for (&streams) |*stream| if (stream.* == null) {
        stream.* = try .connect(address);
        try testing.expectEqual(gone, try Named.ask(stream.*.?));
    };
}

test "a connection that comes as the server stops is closed" {
    var none: u8 = 0;
    var server: Server = .init(testing.allocator, .{ .address = .loopback_any_port, .threads = 1 }, .{ .context = &none, .handle = Echo.handle });
    try server.start();
    const listener = try io.Listener.listen(.loopback_any_port, .{ .reuse_port = false, .nonblocking = false });
    defer listener.close();
    const client = try io.Stream.connect(.loopback(try listener.port()));
    defer client.close();
    const conn = try testing.allocator.create(Conn);
    conn.* = .{ .stream = try listener.accept(), .last_active_ns = io.monotonicNs() };
    // Whichever comes first, nobody keeps it.
    server.stopping.store(true, .release);
    _ = server.inboxes.items[0].open.fetchAdd(1, .monotonic);
    server.inboxes.items[0].put(conn);
    server.stop();
    var byte: [1]u8 = undefined;
    try testing.expectEqual(0, try client.read(&byte));
}

test "a request has not waited since before the last answer to its client" {
    const queue: Queue = .{ .last_poll = .{ .ns = 30 }, .arrived = .{ .ns = 20, .done = 2 }, .idle_ns = 10 };
    var conn: Conn = .{ .stream = undefined, .last_active_ns = 0 };
    try testing.expectEqual(Moment{ .ns = 20, .done = 2 }, conn.arrival(&queue));
    conn.waiting = .{ .ns = 15, .done = 1 };
    try testing.expectEqual(Moment{ .ns = 15, .done = 1 }, conn.arrival(&queue));
    conn.answered = .{ .ns = 25, .done = 3 };
    try testing.expectEqual(conn.answered, conn.arrival(&queue));
    conn.waiting = null;
    try testing.expectEqual(conn.answered, conn.arrival(&queue));
}

test "what waited too long is refused only while there is too much to do" {
    var queue: Queue = .{ .last_poll = .{ .ns = 1_000_000 }, .arrived = .{ .ns = 1_000_000 }, .idle_ns = 1_000_000 };
    // It waited for this one, which came just now.
    queue.polled(true, 9_000_000, false);
    try testing.expect(!queue.isBehind());
    try testing.expectEqual(9_000_000, queue.arrived.ns);
    // These were there already, and may have come since the last time.
    queue.polled(false, 20_001_000, true);
    try testing.expect(queue.isBehind());
    try testing.expectEqual(9_000_000, queue.arrived.ns);
    try testing.expectEqual(9_000_000, queue.idle_ns);
    // The poller had no room for all of them, so the rest is as old.
    queue.polled(false, 40_001_000, false);
    try testing.expectEqual(9_000_000, queue.arrived.ns);
    queue.polled(false, 41_001_000, false);
    try testing.expectEqual(40_001_000, queue.arrived.ns);

    // Too long, but the worker has been busy for less than its patience.
    const ms = std.time.ns_per_ms;
    var full: Queue = .{ .last_poll = .{ .ns = 100 * ms }, .arrived = .{ .ns = 100 * ms }, .idle_ns = 100 * ms, .done = 3 };
    try testing.expect(!full.refuses(900 * ms, .{ .ns = 800 * ms }, 50 * ms, 1000 * ms));
    try testing.expect(!full.refuses(1200 * ms, .{ .ns = 1180 * ms }, 50 * ms, 1000 * ms));
    // It only waited for one other.
    try testing.expect(!full.refuses(1200 * ms, .{ .ns = 1100 * ms, .done = 1 }, 50 * ms, 1000 * ms));
    try testing.expect(full.refuses(1200 * ms, .{ .ns = 1100 * ms }, 50 * ms, 1000 * ms));
    // Nothing to do for a moment, since the others were refused as well.
    full.polled(true, 1210 * ms, false);
    try testing.expect(!full.refuses(1240 * ms, .{ .ns = 1210 * ms }, 50 * ms, 1000 * ms));
    try testing.expect(full.refuses(1300 * ms, .{ .ns = 1210 * ms }, 50 * ms, 1000 * ms));
    // More was asked for than fits in a second, and then less.
    full.count(1400 * ms, 1500 * ms, 1000 * ms);
    full.count(2200 * ms, 10 * ms, 1000 * ms);
    try testing.expect(full.refuses(2300 * ms, .{ .ns = 2200 * ms }, 50 * ms, 1000 * ms));
    full.count(3200 * ms, 700 * ms, 1000 * ms);
    try testing.expect(!full.refuses(3300 * ms, .{ .ns = 3200 * ms }, 50 * ms, 1000 * ms));
    try testing.expect(!full.refuses(2600 * ms, .{ .ns = 2400 * ms }, 0, 0));

    var pace: Pace = .{};
    var random = std.Random.DefaultPrng.init(114);
    // Ten times as long for five in a hundred.
    for (0..20_000) |_| pace.add(if (random.random().uintLessThan(u32, 100) < 5) 50_000_000 else 5_000_000);
    try testing.expect(pace.slow_ns > 25_000_000 and pace.slow_ns <= 50_000_000);
    // 7.25 ms.
    try testing.expect(pace.mean_ns > 5_000_000 and pace.mean_ns < 15_000_000);

    const Slow = struct {
        fn handle(_: *anyopaque, ctx: *Ctx, _: *const Request, res: *Response) void {
            if (ctx.overdue) {
                res.status = 503;
                return;
            }
            io.sleepMs(10);
        }

        /// Asks for half a second, or until one of the eight was refused.
        fn ask(address: io.Address, until_refused: bool, counts: *[2]std.atomic.Value(usize)) void {
            const until = io.Deadline.fromNowMs(if (until_refused) 60_000 else 500);
            const stream = io.Stream.connect(address) catch return;
            defer stream.close();
            var buf: [512]u8 = undefined;
            while (!until.expired() and !(until_refused and counts[1].load(.monotonic) != 0)) {
                stream.writeAll("GET / HTTP/1.1\r\n\r\n") catch return;
                const answer = readResponse(stream, &buf) catch return;
                const refused = std.mem.startsWith(u8, answer, "HTTP/1.1 503");
                _ = counts[@intFromBool(refused)].fetchAdd(1, .monotonic);
                if (refused) io.sleepMs(1);
            }
        }
    };
    // Eight at a time wait 70 ms each: within the worker's patience, and until
    // it is over. How long that takes is up to the machine. Two of them wait
    // longer than they may, but only for each other.
    for ([_]struct { u32, u32, usize }{ .{ 600_000, 25, 8 }, .{ 300, 25, 8 }, .{ 100, 5, 2 } }) |given| {
        const patience_ms, const max_wait_ms, const clients = given;
        var none: u8 = 0;
        var server: Server = .init(testing.allocator, .{ .address = .loopback_any_port, .threads = 1, .max_wait_ms = max_wait_ms, .patience_ms = patience_ms }, .{ .context = &none, .handle = Slow.handle });
        try server.start();
        defer server.stop();
        const is_patient = patience_ms > 300 or clients == 2;
        var counts: [2]std.atomic.Value(usize) = @splat(.init(0));
        var threads: [8]std.Thread = undefined;
        for (threads[0..clients]) |*thread| thread.* = try std.Thread.spawn(.{}, Slow.ask, .{ io.Address.loopback(server.port), !is_patient, &counts });
        for (threads[0..clients]) |thread| thread.join();
        try testing.expect(counts[0].load(.monotonic) != 0);
        try testing.expectEqual(!is_patient, counts[1].load(.monotonic) != 0);
    }
}
