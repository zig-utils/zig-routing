//! Fetch build inputs over HTTP(S), and check them against the checksums
//! their publisher puts beside them.
const std = @import("std");
const io = @import("../infra/io.zig");
const range_http = @import("../graph/range_http.zig");
const Origin = range_http.Origin;
const Allocator = std.mem.Allocator;
const Head = std.http.Client.Response.Head;
const Md5 = std.crypto.hash.Md5;
const Sha256 = std.crypto.hash.sha2.Sha256;

const max_header = 16 * 1024;
const max_redirects = 5;

pub const Limits = struct {
    deadline: io.Deadline = .none,
    /// How long the server may stay silent.
    idle_ms: u64 = 60_000,
    max_bytes: u64 = std.math.maxInt(u64),
    /// How often to try, and the pause after the first time. Each one after is twice as long.
    attempts: u32 = 5,
    pause_ms: u64 = 2_000,
};

pub const Digest = union(enum) {
    md5: [Md5.digest_length]u8,
    sha256: [Sha256.digest_length]u8,

    /// The first word of what `md5sum` and `sha256sum` write.
    pub fn parse(text: []const u8) !Digest {
        var words = std.mem.tokenizeAny(u8, text, " \t\r\n*");
        const word = words.next() orelse return error.InvalidChecksum;
        inline for (.{ "md5", "sha256" }) |name| {
            var bytes: @FieldType(Digest, name) = undefined;
            if (word.len == 2 * bytes.len) {
                _ = std.fmt.hexToBytes(&bytes, word) catch return error.InvalidChecksum;
                return @unionInit(Digest, name, bytes);
            }
        }
        return error.InvalidChecksum;
    }

    pub fn slice(self: *const Digest) []const u8 {
        return switch (self.*) {
            inline else => |*bytes| bytes,
        };
    }
};

const Hasher = union(enum) {
    md5: Md5,
    sha256: Sha256,

    fn init(kind: std.meta.Tag(Digest)) Hasher {
        return switch (kind) {
            .md5 => .{ .md5 = .init(.{}) },
            .sha256 => .{ .sha256 = .init(.{}) },
        };
    }

    fn update(self: *Hasher, bytes: []const u8) void {
        switch (self.*) {
            inline else => |*hash| hash.update(bytes),
        }
    }

    fn final(self: *Hasher) Digest {
        switch (self.*) {
            inline else => |*hash, kind| {
                var bytes: @FieldType(Digest, @tagName(kind)) = undefined;
                hash.final(&bytes);
                return @unionInit(Digest, @tagName(kind), bytes);
            },
        }
    }
};

/// Read a small text, like a checksum.
pub fn fetchText(a: Allocator, url: []const u8, limits: Limits) ![]const u8 {
    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(a);
    const Memory = struct {
        a: Allocator,
        body: *std.ArrayList(u8),

        fn write(self: *const @This(), bytes: []const u8) !void {
            try self.body.appendSlice(self.a, bytes);
        }
    };
    const memory: Memory = .{ .a = a, .body = &body };
    var attempt: u32 = 1;
    while (true) : (attempt += 1) {
        get(a, url, limits, &memory) catch |err| {
            try pauseAfter(err, attempt, limits);
            body.clearRetainingCapacity();
            continue;
        };
        return body.toOwnedSlice(a);
    }
}

/// Waits, if it makes sense to try again. Otherwise returns the error.
fn pauseAfter(err: anyerror, attempt: u32, limits: Limits) !void {
    const passing = switch (err) {
        error.SourceBusy,
        error.DownloadTruncated,
        error.NetworkUnreachable,
        error.ConnectionRefused,
        error.ConnectionReset,
        error.BrokenPipe,
        error.EndOfStream,
        error.HttpConnectionClosing,
        error.HttpRequestTruncated,
        error.DeadlineExceeded,
        => true,
        else => false,
    };
    if (!passing or attempt >= limits.attempts or limits.deadline.expired()) return err;
    io.sleepMs(limits.pause_ms << @intCast(@min(attempt - 1, 10)));
}

/// Put a file under `name` in a directory. It gets that name only when it is
/// complete and has the expected checksum. Returns its size.
pub fn fetchFile(gpa: Allocator, url: []const u8, dir: io.Directory, name: [:0]const u8, expected: Digest, limits: Limits) !u64 {
    var attempt: u32 = 1;
    while (true) : (attempt += 1) {
        return fetchOnce(gpa, url, dir, name, expected, limits) catch |err| {
            try pauseAfter(err, attempt, limits);
            continue;
        };
    }
}

fn fetchOnce(gpa: Allocator, url: []const u8, dir: io.Directory, name: [:0]const u8, expected: Digest, limits: Limits) !u64 {
    const staged = try dir.temporaryFile();
    errdefer dir.deleteFile(&staged.name) catch {};
    defer staged.file.close();
    const Disk = struct {
        out: io.File,
        hash: Hasher,
        size: u64 = 0,

        fn write(self: *@This(), bytes: []const u8) !void {
            self.hash.update(bytes);
            self.size += bytes.len;
            try self.out.writeAll(bytes);
        }
    };
    var disk: Disk = .{ .out = staged.file, .hash = .init(expected) };
    try get(gpa, url, limits, &disk);
    const actual = disk.hash.final();
    if (!std.mem.eql(u8, actual.slice(), expected.slice())) return error.ChecksumMismatch;
    try staged.file.sync();
    try dir.replaceFile(&staged.name, name);
    try dir.sync();
    return disk.size;
}

/// Give the body of `url` to `sink.write`, after redirects.
fn get(gpa: Allocator, url: []const u8, limits: Limits, sink: anytype) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var next = url;
    for (0..max_redirects + 1) |_| {
        const uri = std.Uri.parse(next) catch return error.InvalidSourceAddress;
        const origin = Origin.openUri(a, uri) catch |err| return if (err == error.InvalidBundleOrigin) error.InvalidSourceAddress else err;
        const query = if (uri.query) |part| range_http.component(part) else "";
        for (query) |byte| if (byte <= ' ' or byte >= 0x7f) return error.InvalidSourceAddress;
        const request = try std.fmt.allocPrint(a, "GET {s}{s}{s} HTTP/1.1\r\nHost: {s}:{d}\r\nUser-Agent: zig-routing\r\nAccept-Encoding: identity\r\nConnection: close\r\n\r\n", .{
            if (origin.path.len == 0) "/" else origin.path, if (query.len == 0) "" else "?", query, origin.host, origin.port,
        });
        var socket = try origin.connect(limits.deadline.min(.fromNowMs(limits.idle_ms)));
        defer socket.close();
        socket.deadline = limits.deadline;
        socket.idle_ms = limits.idle_ms;
        var answer: Answer(@TypeOf(sink)) = .{ .a = a, .max_bytes = limits.max_bytes, .sink = sink };
        try origin.exchange(socket, request, &answer);
        const location = answer.location orelse return;
        const to = try resolve(a, uri, origin.port, location);
        // What was asked for in private stays private.
        if (origin.roots != null and !std.ascii.startsWithIgnoreCase(to, "https://")) return error.InsecureRedirect;
        next = to;
    }
    return error.TooManyRedirects;
}

/// Reads one answer. Its body goes to the sink, and where a redirect leads
/// goes to `location`.
pub fn Answer(comptime Sink: type) type {
    return struct {
        a: Allocator,
        max_bytes: u64,
        sink: Sink,
        location: ?[]const u8 = null,

        pub fn receive(self: *@This(), connection: anytype) !void {
            var buffer: [max_header]u8 = undefined;
            var input = io.BufferedReader(@TypeOf(connection)).init(connection, &buffer);
            var http: std.http.Reader = .{ .in = &input.interface, .interface = undefined, .state = .ready, .max_head_len = buffer.len };
            const raw = http.receiveHead() catch |err| return input.failure orelse err;
            const head = try Head.parse(raw);
            switch (head.status) {
                .ok => {},
                .moved_permanently, .found, .see_other, .temporary_redirect, .permanent_redirect => {
                    self.location = try self.a.dupe(u8, head.location orelse return error.InvalidRedirect);
                    return;
                },
                .not_found, .gone => return error.SourceNotFound,
                .request_timeout, .too_many_requests, .internal_server_error, .bad_gateway, .service_unavailable, .gateway_timeout => return error.SourceBusy,
                else => return error.SourceRefused,
            }
            if (head.content_encoding != .identity) return error.UnexpectedEncoding;
            const length = head.content_length;
            if (length) |size| if (size > self.max_bytes) return error.DownloadTooLarge;
            const chunk = try self.a.alloc(u8, 256 * 1024);
            var body_buffer: [1024]u8 = undefined;
            const body = http.bodyReader(&body_buffer, head.transfer_encoding, length);
            var size: u64 = 0;
            while (true) {
                const count = body.readSliceShort(chunk) catch |err| return input.failure orelse (http.body_err orelse err);
                size += count;
                if (size > self.max_bytes) return error.DownloadTooLarge;
                try self.sink.write(chunk[0..count]);
                if (count < chunk.len) break;
            }
            // A connection that ends early looks like the end of the body.
            if (length) |whole| if (size != whole) return error.DownloadTruncated;
        }
    };
}

fn resolve(a: Allocator, from: std.Uri, port: u16, location: []const u8) ![]const u8 {
    if (std.ascii.startsWithIgnoreCase(location, "http://") or std.ascii.startsWithIgnoreCase(location, "https://")) return location;
    if (location.len == 0 or location[0] != '/' or std.mem.startsWith(u8, location, "//")) return error.InvalidRedirect;
    return std.fmt.allocPrint(a, "{s}://{s}:{d}{s}", .{ from.scheme, range_http.component(from.host.?), port, location });
}

const testing = std.testing;

test "checksums are read from what md5sum and sha256sum write" {
    const md5 = try Digest.parse("900150983cd24fb0d6963f7d28e17f72  germany-latest.osm.pbf\n");
    var hash: Hasher = .init(.md5);
    hash.update("a");
    hash.update("bc");
    try testing.expectEqualSlices(u8, md5.slice(), hash.final().slice());
    const sha = try Digest.parse("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad *planet.osm.pbf");
    hash = .init(.sha256);
    hash.update("abc");
    try testing.expectEqualSlices(u8, sha.slice(), hash.final().slice());
    for ([_][]const u8{ "", "\n", "<html>", "900150983cd24fb0d6963f7d28e17f7", "900150983cd24fb0d6963f7d28e17fzz" }) |bad|
        try testing.expectError(error.InvalidChecksum, Digest.parse(bad));
}

test "a redirect may name a path or another server" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const from = try std.Uri.parse("https://maps.example/europe/latest.osm.pbf");
    try testing.expectEqualStrings("https://maps.example:443/europe/261228.osm.pbf", try resolve(a, from, 443, "/europe/261228.osm.pbf"));
    try testing.expectEqualStrings("https://other.example/x?y=1", try resolve(a, from, 443, "https://other.example/x?y=1"));
    for ([_][]const u8{ "", "261228.osm.pbf", "//other.example/x", "ftp://other.example/x" }) |bad|
        try testing.expectError(error.InvalidRedirect, resolve(a, from, 443, bad));
}

/// A server for one connection each time, which says what it is told to.
const Script = struct {
    listener: io.Listener,
    answers: []const []const u8,

    fn run(self: *const Script) void {
        for (self.answers) |answer| {
            const stream = self.listener.accept() catch return;
            defer stream.close();
            var request: [2048]u8 = undefined;
            var used: usize = 0;
            while (std.mem.indexOf(u8, request[0..used], "\r\n\r\n") == null) {
                const count = stream.read(request[used..]) catch return;
                if (count == 0) return;
                used += count;
            }
            stream.writeAll(answer) catch return;
        }
    }
};

test "a download keeps its name for complete files" {
    const parent = try io.Directory.open(".");
    defer parent.close();
    const scratch = try parent.temporaryChild();
    defer parent.deleteTree(&scratch.name) catch {};
    defer scratch.dir.close();
    const abc = try Digest.parse("900150983cd24fb0d6963f7d28e17f72");
    const Case = struct { answers: []const []const u8, result: anyerror!u64, attempts: u32 = 1 };
    const cases = [_]Case{
        .{ .answers = &.{"HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabc"}, .result = 3 },
        .{ .answers = &.{"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1\r\na\r\n2\r\nbc\r\n0\r\n\r\n"}, .result = 3 },
        .{ .answers = &.{ "HTTP/1.1 302 Found\r\nLocation: /dated\r\nContent-Length: 0\r\n\r\n", "HTTP/1.1 200 OK\r\n\r\nabc" }, .result = 3 },
        .{ .answers = &.{"HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabd"}, .result = error.ChecksumMismatch },
        .{ .answers = &.{"HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nabc"}, .result = error.DownloadTruncated },
        .{ .answers = &.{"HTTP/1.1 200 OK\r\nContent-Length: 40\r\n\r\nabc"}, .result = error.DownloadTooLarge },
        .{ .answers = &.{"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n"}, .result = error.SourceNotFound },
        .{ .answers = &.{"HTTP/1.1 503 Busy\r\nContent-Length: 0\r\n\r\n"}, .result = error.SourceBusy },
        .{ .answers = &.{ "HTTP/1.1 503 Busy\r\nContent-Length: 0\r\n\r\n", "HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nab", "", "HTTP/1.1 200 OK\r\n\r\nabc" }, .attempts = 4, .result = 3 },
        .{ .answers = &.{"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n"}, .attempts = 4, .result = error.SourceRefused },
        .{ .answers = &@as([max_redirects + 1][]const u8, @splat("HTTP/1.1 302 Found\r\nLocation: /again\r\n\r\n")), .result = error.TooManyRedirects },
    };
    for (cases, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const listener = try io.Listener.listen(io.Address.loopback(0), .{});
        defer listener.close();
        const script: Script = .{ .listener = listener, .answers = case.answers };
        const thread = try std.Thread.spawn(.{}, Script.run, .{&script});
        defer thread.join();
        var url: [64]u8 = undefined;
        const address = try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}/latest?x=1", .{try listener.port()});
        const got = fetchFile(testing.allocator, address, scratch.dir, "it", abc, .{ .idle_ms = 10_000, .max_bytes = 16, .attempts = case.attempts, .pause_ms = 1 });
        try testing.expectEqual(case.result, got);
        var left: usize = 0;
        try scratch.dir.eachEntry(&left, struct {
            fn count(total: *usize, _: []const u8) !void {
                total.* += 1;
            }
        }.count);
        if (got) |_| {
            try testing.expectEqual(1, left);
            try scratch.dir.deleteFile("it");
        } else |_| try testing.expectEqual(0, left);
    }
}
