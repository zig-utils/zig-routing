//! The C library. include/zig_routing.h is written from this file by
//! `zig build c-header`, with the comments of every exported name.
//!
//! An engine holds what all threads share, and an actor what one request at a
//! time needs. Upstream's counterpart is src/tyr/actor.cc.
const std = @import("std");
const routing = @import("routing");
const io = routing.infra.io;
const http = routing.server.http;
const config = routing.infra.config;
const Arena = routing.infra.arena.Arena;
const Action = routing.api.service.Action;
const gpa = std.heap.c_allocator;

/// The calling program owns stderr.
pub const std_options: std.Options = .{ .log_level = .err };

/// Goes up with every change that breaks programs built with an older header.
/// Compare it with `zr_abi_version()`.
pub const abi_version = 1;

/// What came of a call.
pub const Result = enum(c_int) {
    /// There is a response. Its status tells whether it is an answer or an
    /// error of the request.
    ok = 0,
    /// The actor is cancelled.
    cancelled = 1,
    out_of_memory = 2,
    /// `zr_last_error()` says which.
    invalid_argument = 3,
};

/// How a request is written.
pub const Format = enum(c_int) {
    json = 0,
    /// A `valhalla.Api` message.
    protobuf = 1,
    _,
};

/// The graph and all that is derived from it. Any number of threads may use
/// one at once.
pub const Engine = struct {
    runtime: routing.api.runtime.Runtime,
    settings: http.Config,
    memory: std.heap.ArenaAllocator,
    /// The numbers that actors have.
    taken: []std.atomic.Value(bool),
    /// The owner and each actor.
    users: std.atomic.Value(usize) = .init(1),

    fn create(text: []const u8, path: []const u8, max_actors: u32) !*Engine {
        const self = try gpa.create(Engine);
        errdefer gpa.destroy(self);
        var memory: std.heap.ArenaAllocator = .init(gpa);
        errdefer memory.deinit();
        const a = memory.allocator();
        var diagnostic: config.Diagnostic = .{};
        const loaded = config.decode(a, try a.dupe(u8, text), path, null, &diagnostic) catch |err| {
            if (diagnostic.message().len != 0) complain("{s}", .{diagnostic.message()});
            return err;
        };
        const taken = try a.alloc(std.atomic.Value(bool), max_actors);
        @memset(taken, .init(false));
        self.* = .{
            .runtime = .{ .svc = loaded.config.serviceConfig() },
            .settings = try loaded.config.httpConfig(),
            .memory = memory,
            .taken = taken,
        };
        self.runtime.stop = &self.runtime.stopping;
        errdefer self.runtime.close();
        try self.runtime.open(loaded.config.additional_data.elevation);
        const settings = loaded.config.zig_routing;
        // One more than the actors, for the warm-up.
        try self.runtime.openGraph(settings, @as(usize, max_actors) + 1, true);
        try self.runtime.openGeocoder(settings.geocode_path);
        try self.runtime.preload(settings.metric_preload);
        self.runtime.startWarmup(max_actors, settings.mlock_hot);
        return self;
    }

    fn release(self: *Engine) void {
        if (self.users.fetchSub(1, .acq_rel) != 1) return;
        self.runtime.close();
        var memory = self.memory;
        gpa.destroy(self);
        memory.deinit();
    }
};

/// Answers one request at a time. Threads that ask at the same time need one
/// each. It keeps the memory of its largest request.
pub const Actor = struct {
    engine: *Engine,
    number: usize,
    arena: Arena,
    scratch: Arena,
    caller: io.Client = .{ .stream = null },
};

/// An answer. The memory belongs to the library until `zr_response_free()`.
pub const Response = extern struct {
    /// The body. A zero byte follows it, which is not counted. Null if there
    /// is no response.
    data: ?[*]u8 = null,
    length: usize = 0,
    /// The status that the server would answer with, such as 200 or 400.
    status: c_int = 0,
    content_type: ?[*:0]const u8 = null,
};

threadlocal var last_error: [512:0]u8 = @splat(0);

fn complain(comptime format: []const u8, args: anytype) void {
    var writer: std.Io.Writer = .fixed(&last_error);
    // A longer message is cut off.
    writer.print(format, args) catch {};
    last_error[writer.end] = 0;
}

/// The `ZR_ABI_VERSION` that the library was built with.
pub export fn zr_abi_version() u32 {
    return abi_version;
}

/// The version of zig-routing, such as "0.1.0".
pub export fn zr_version() [*:0]const u8 {
    return std.fmt.comptimePrint("{s}", .{routing.version});
}

/// Why the last call of this thread failed, or an empty text. It stays until
/// the next failure.
pub export fn zr_last_error() [*:0]const u8 {
    return &last_error;
}

/// Open the graph that a configuration names. `config_json` is the text of a
/// valhalla.json, and `max_actors` how many actors there can be at once.
/// Environment variables are not read. Null if it fails.
pub export fn zr_engine_create(config_json: ?[*]const u8, length: usize, max_actors: u32) ?*Engine {
    const text = if (config_json) |bytes| bytes[0..length] else {
        complain("config_json is null", .{});
        return null;
    };
    return open(text, "", max_actors);
}

/// The same with the path of the configuration file.
pub export fn zr_engine_open(config_path: ?[*:0]const u8, max_actors: u32) ?*Engine {
    const path = std.mem.span(config_path orelse {
        complain("config_path is null", .{});
        return null;
    });
    const text = io.readFileAlloc(gpa, path, 8 * 1024 * 1024) catch |err| {
        complain("cannot read {s} ({t})", .{ path, err });
        return null;
    };
    defer gpa.free(text);
    return open(text, path, max_actors);
}

fn open(text: []const u8, path: []const u8, max_actors: u32) ?*Engine {
    last_error[0] = 0;
    return Engine.create(text, path, max_actors) catch |err| {
        if (last_error[0] == 0) complain("cannot open the engine ({t})", .{err});
        return null;
    };
}

/// Give up an engine. It closes once its actors are gone too. Null does
/// nothing.
pub export fn zr_engine_free(engine: ?*Engine) void {
    if (engine) |self| self.release();
}

/// An actor for one thread at a time. Null if there are `max_actors` already.
pub export fn zr_actor_create(engine: ?*Engine) ?*Actor {
    const shared = engine orelse {
        complain("engine is null", .{});
        return null;
    };
    const number = for (shared.taken, 0..) |*taken, i| {
        if (!taken.swap(true, .acq_rel)) break i;
    } else {
        complain("all {d} actors are in use", .{shared.taken.len});
        return null;
    };
    const self = gpa.create(Actor) catch {
        shared.taken[number].store(false, .release);
        complain("out of memory", .{});
        return null;
    };
    _ = shared.users.fetchAdd(1, .monotonic);
    self.* = .{
        .engine = shared,
        .number = number,
        .arena = .init(gpa, .{ .cap_bytes = shared.settings.arena_cap_bytes }),
        .scratch = .init(gpa, .{ .cap_bytes = shared.settings.arena_cap_bytes }),
    };
    return self;
}

/// Null does nothing. No call may be under way.
pub export fn zr_actor_free(actor: ?*Actor) void {
    const self = actor orelse return;
    self.arena.deinit();
    self.scratch.deinit();
    self.engine.taken[self.number].store(false, .release);
    self.engine.release();
    gpa.destroy(self);
}

/// Have the call that is under way end soon, and further ones at once, until
/// `zr_actor_resume()`. Any thread may do this.
pub export fn zr_actor_cancel(actor: ?*Actor) void {
    if (actor) |self| self.caller.gone.store(true, .release);
}

/// Let a cancelled actor answer again.
pub export fn zr_actor_resume(actor: ?*Actor) void {
    if (actor) |self| self.caller.gone.store(false, .release);
}

/// Give back the memory of a response, which is empty afterwards.
pub export fn zr_response_free(response: ?*Response) void {
    const self = response orelse return;
    std.c.free(self.data);
    self.* = .{};
}

fn answer(actor: ?*Actor, comptime action: Action, request: ?[*]const u8, length: usize, format: Format, response: ?*Response) Result {
    const out = response orelse return refuse("response is null");
    out.* = .{};
    const self = actor orelse return refuse("actor is null");
    const body = if (request) |bytes| bytes[0..length] else if (length == 0) "" else return refuse("request is null");
    const settings = &self.engine.settings;
    if (body.len > settings.max_body_bytes) return refuse("the request is larger than httpd.service.max_body_bytes");
    const encoded: []const http.Header = &.{.{ .name = "Content-Type", .value = routing.api.pbf.mime_type }};
    const headers: []const http.Header = switch (format) {
        .json => &.{},
        .protobuf => encoded,
        _ => return refuse("unknown format"),
    };
    if (self.caller.gone.load(.acquire)) return .cancelled;
    defer self.arena.reset();
    defer self.scratch.reset();
    const path = "/" ++ @tagName(action);
    const req: http.Request = .{ .method = .POST, .target = path, .path = path, .query = &.{}, .headers = headers, .body = body, .keep_alive = false };
    var ctx: http.Ctx = .{
        .worker_id = self.number,
        .arena = &self.arena,
        .scratch = &self.scratch,
        .client = &self.caller,
        .deadline = if (settings.request_timeout_ms) |ms| .fromNowMs(ms) else .none,
        .record = .{ .last_ns = io.monotonicNs() },
    };
    var res: http.Response = .{ .gpa = self.arena.allocator() };
    self.engine.runtime.svc.handle(&ctx, &req, &res);
    defer if (res.held) |held| held.release(held.context);
    if (self.caller.gone.load(.acquire)) return .cancelled;
    const content = res.content();
    const total = content.len + 1 + res.content_type.len + 1;
    const memory: [*]u8 = @ptrCast(std.c.malloc(total) orelse {
        complain("out of memory", .{});
        return .out_of_memory;
    });
    @memcpy(memory[0..content.len], content);
    memory[content.len] = 0;
    const kind = memory[content.len + 1 .. total];
    @memcpy(kind[0..res.content_type.len], res.content_type);
    kind[res.content_type.len] = 0;
    out.* = .{ .data = memory, .length = content.len, .status = res.status, .content_type = kind[0..res.content_type.len :0].ptr };
    return .ok;
}

fn refuse(comptime reason: []const u8) Result {
    complain(reason, .{});
    return .invalid_argument;
}

/// A route with its directions. `request` is what a client would post to
/// `/route`, and `length` its size in bytes. The actions below work the same.
pub export fn zr_route(actor: ?*Actor, request: ?[*]const u8, length: usize, format: Format, response: ?*Response) Result {
    return answer(actor, .route, request, length, format, response);
}

/// The streets and nodes near places.
pub export fn zr_locate(actor: ?*Actor, request: ?[*]const u8, length: usize, format: Format, response: ?*Response) Result {
    return answer(actor, .locate, request, length, format, response);
}

/// Heights along a line.
pub export fn zr_height(actor: ?*Actor, request: ?[*]const u8, length: usize, format: Format, response: ?*Response) Result {
    return answer(actor, .height, request, length, format, response);
}

/// Times and distances between many places.
pub export fn zr_sources_to_targets(actor: ?*Actor, request: ?[*]const u8, length: usize, format: Format, response: ?*Response) Result {
    return answer(actor, .sources_to_targets, request, length, format, response);
}

/// A route through places in the best order.
pub export fn zr_optimized_route(actor: ?*Actor, request: ?[*]const u8, length: usize, format: Format, response: ?*Response) Result {
    return answer(actor, .optimized_route, request, length, format, response);
}

/// What can be reached within a time or a distance.
pub export fn zr_isochrone(actor: ?*Actor, request: ?[*]const u8, length: usize, format: Format, response: ?*Response) Result {
    return answer(actor, .isochrone, request, length, format, response);
}

/// The route that a recorded track followed.
pub export fn zr_trace_route(actor: ?*Actor, request: ?[*]const u8, length: usize, format: Format, response: ?*Response) Result {
    return answer(actor, .trace_route, request, length, format, response);
}

/// The streets of a recorded track.
pub export fn zr_trace_attributes(actor: ?*Actor, request: ?[*]const u8, length: usize, format: Format, response: ?*Response) Result {
    return answer(actor, .trace_attributes, request, length, format, response);
}

/// Whether there is public transport near places.
pub export fn zr_transit_available(actor: ?*Actor, request: ?[*]const u8, length: usize, format: Format, response: ?*Response) Result {
    return answer(actor, .transit_available, request, length, format, response);
}

/// The streets that a search looks at.
pub export fn zr_expansion(actor: ?*Actor, request: ?[*]const u8, length: usize, format: Format, response: ?*Response) Result {
    return answer(actor, .expansion, request, length, format, response);
}

/// Where to meet, coming from several places.
pub export fn zr_centroid(actor: ?*Actor, request: ?[*]const u8, length: usize, format: Format, response: ?*Response) Result {
    return answer(actor, .centroid, request, length, format, response);
}

/// What the engine is and has.
pub export fn zr_status(actor: ?*Actor, request: ?[*]const u8, length: usize, format: Format, response: ?*Response) Result {
    return answer(actor, .status, request, length, format, response);
}

/// The graph as a vector tile.
pub export fn zr_tile(actor: ?*Actor, request: ?[*]const u8, length: usize, format: Format, response: ?*Response) Result {
    return answer(actor, .tile, request, length, format, response);
}
