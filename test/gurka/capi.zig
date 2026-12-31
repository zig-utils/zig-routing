//! Checks of the shared library, which this program links against.
//!
//!     fixture DIR                       write a graph, a configuration and a request
//!     check DIR EXAMPLE_OUTPUT          compare answers with those of the server
//!     soak DIR CALLS                    ask for routes and watch the memory
const std = @import("std");
const builtin = @import("builtin");
const routing = @import("routing");
const examples = @import("examples.zig");
const io = routing.infra.io;
const http = routing.server.http;
const diff = routing.cli.diff;

const Engine = opaque {};
const Actor = opaque {};
const Result = enum(c_int) { ok, cancelled, out_of_memory, invalid_argument };
const Response = extern struct { data: ?[*]u8 = null, length: usize = 0, status: c_int = 0, content_type: ?[*:0]const u8 = null };
const Call = fn (?*Actor, ?[*]const u8, usize, c_int, ?*Response) callconv(.c) Result;

extern fn zr_abi_version() u32;
extern fn zr_version() [*:0]const u8;
extern fn zr_last_error() [*:0]const u8;
extern fn zr_engine_create(?[*]const u8, usize, u32) ?*Engine;
extern fn zr_engine_open(?[*:0]const u8, u32) ?*Engine;
extern fn zr_engine_free(?*Engine) void;
extern fn zr_actor_create(?*Engine) ?*Actor;
extern fn zr_actor_free(?*Actor) void;
extern fn zr_actor_cancel(?*Actor) void;
extern fn zr_actor_resume(?*Actor) void;
extern fn zr_response_free(?*Response) void;

const actions = struct {
    extern fn zr_route(?*Actor, ?[*]const u8, usize, c_int, ?*Response) Result;
    extern fn zr_locate(?*Actor, ?[*]const u8, usize, c_int, ?*Response) Result;
    extern fn zr_height(?*Actor, ?[*]const u8, usize, c_int, ?*Response) Result;
    extern fn zr_sources_to_targets(?*Actor, ?[*]const u8, usize, c_int, ?*Response) Result;
    extern fn zr_optimized_route(?*Actor, ?[*]const u8, usize, c_int, ?*Response) Result;
    extern fn zr_isochrone(?*Actor, ?[*]const u8, usize, c_int, ?*Response) Result;
    extern fn zr_trace_route(?*Actor, ?[*]const u8, usize, c_int, ?*Response) Result;
    extern fn zr_trace_attributes(?*Actor, ?[*]const u8, usize, c_int, ?*Response) Result;
    extern fn zr_transit_available(?*Actor, ?[*]const u8, usize, c_int, ?*Response) Result;
    extern fn zr_expansion(?*Actor, ?[*]const u8, usize, c_int, ?*Response) Result;
    extern fn zr_centroid(?*Actor, ?[*]const u8, usize, c_int, ?*Response) Result;
    extern fn zr_status(?*Actor, ?[*]const u8, usize, c_int, ?*Response) Result;
    extern fn zr_tile(?*Actor, ?[*]const u8, usize, c_int, ?*Response) Result;
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.skip();
    const mode = args.next() orelse return error.MissingMode;
    const dir = args.next() orelse return error.MissingDirectory;
    if (std.mem.eql(u8, mode, "fixture")) return writeFixture(a, dir);
    const last = args.next() orelse return error.MissingArgument;
    if (std.mem.eql(u8, mode, "check")) return check(a, dir, last);
    if (std.mem.eql(u8, mode, "soak")) return soak(a, dir, try std.fmt.parseInt(usize, last, 10));
    return error.UnknownMode;
}

fn writeFixture(a: std.mem.Allocator, dir: []const u8) !void {
    const map = try examples.intersection(a);
    const streets = try std.fs.path.join(a, &.{ dir, "streets.osm.pbf" });
    const bundle = try std.fs.path.join(a, &.{ dir, "bundle" });
    try map.osm.writePbf(a, streets);
    var diagnostic: routing.build.driver.Diagnostic = .{};
    const built = try routing.build.driver.run(std.heap.c_allocator, .{
        .inputs = &.{streets},
        .work_dir = try std.fs.path.join(a, &.{ dir, "work" }),
        .output = bundle,
        .workers = 1,
    }, null, &diagnostic);
    built.deinit(std.heap.c_allocator);
    try io.writeFile(try std.fs.path.join(a, &.{ dir, "config.json" }), try std.json.Stringify.valueAlloc(a, .{
        .zig_routing = .{ .bundle_path = bundle },
        .service_limits = .{ .isochrone = .{ .max_locations = 2 } },
    }, .{}));
    const from = map.findNode("A").?.location;
    const to = map.findNode("C").?.location;
    try io.writeFile(try std.fs.path.join(a, &.{ dir, "request.json" }), try std.fmt.allocPrint(
        a,
        "{{\"costing\":\"auto\",\"locations\":[{{\"lat\":{d:.6},\"lon\":{d:.6}}},{{\"lat\":{d:.6},\"lon\":{d:.6}}}]}}",
        .{ from.lat, from.lng, to.lat, to.lng },
    ));
}

const Fixture = struct {
    config: []const u8,
    path: [:0]const u8,
    request: []const u8,

    fn read(a: std.mem.Allocator, dir: []const u8) !Fixture {
        const path = try std.fs.path.join(a, &.{ dir, "config.json" });
        return .{
            .config = try io.readFileAlloc(a, path, 1 << 20),
            .path = try a.dupeSentinel(u8, path, 0),
            .request = try io.readFileAlloc(a, try std.fs.path.join(a, &.{ dir, "request.json" }), 1 << 20),
        };
    }
};

fn check(a: std.mem.Allocator, dir: []const u8, example: []const u8) !void {
    const fixture = try Fixture.read(a, dir);
    try expect(zr_abi_version() == 1);
    try expect(std.mem.eql(u8, std.mem.span(zr_version()), routing.version));

    // What cannot work says why.
    try expect(zr_engine_create("{", 1, 1) == null);
    try expect(std.mem.span(zr_last_error()).len != 0);
    try expect(zr_engine_create(null, 0, 1) == null);
    try expect(zr_engine_open("no/such/file.json", 1) == null);
    try expect(std.mem.indexOf(u8, std.mem.span(zr_last_error()), "no/such/file.json") != null);
    const nowhere = "{\"zig_routing\":{\"bundle_path\":\"no/such/bundle\"}}";
    try expect(zr_engine_create(nowhere, nowhere.len, 1) == null);
    try expect(zr_actor_create(null) == null);

    const engine = zr_engine_create(fixture.config.ptr, fixture.config.len, 5) orelse return failed();
    const actor = zr_actor_create(engine) orelse return failed();
    var response: Response = .{};
    try expect(actions.zr_route(null, fixture.request.ptr, fixture.request.len, 0, &response) == .invalid_argument);
    try expect(actions.zr_route(actor, null, 3, 0, &response) == .invalid_argument);
    try expect(actions.zr_route(actor, fixture.request.ptr, fixture.request.len, 7, &response) == .invalid_argument);
    try expect(actions.zr_route(actor, fixture.request.ptr, fixture.request.len, 0, null) == .invalid_argument);

    try compareWithServer(a, fixture, actor, example);

    // The same text is no message.
    try expect(actions.zr_route(actor, fixture.request.ptr, fixture.request.len, 1, &response) == .ok);
    try expect(response.status == 400);
    zr_response_free(&response);
    try expect(response.data == null and response.length == 0);
    zr_response_free(&response);

    zr_actor_cancel(actor);
    for (0..2) |_| try expect(actions.zr_route(actor, fixture.request.ptr, fixture.request.len, 0, &response) == .cancelled);
    try expect(response.data == null);
    zr_actor_resume(actor);
    try expect(actions.zr_route(actor, fixture.request.ptr, fixture.request.len, 0, &response) == .ok);
    const wanted = response.data.?[0..response.length];
    try expect(response.status == 200 and response.data.?[response.length] == 0);
    try expect(std.mem.startsWith(u8, std.mem.span(response.content_type.?), "application/json"));

    // A graph with a name, as one of several has.
    const several = try std.json.Stringify.valueAlloc(a, .{ .zig_routing = .{
        .bundles = .{.{ .name = "town", .path = try std.fs.path.join(a, &.{ std.fs.path.dirname(fixture.path).?, "bundle" }) }},
    } }, .{});
    const named = zr_engine_create(several.ptr, several.len, 1) orelse return failed();
    const local = zr_actor_create(named) orelse return failed();
    zr_engine_free(named);
    var again: Response = .{};
    try expect(actions.zr_route(local, fixture.request.ptr, fixture.request.len, 0, &again) == .ok);
    try expect(std.mem.eql(u8, wanted, again.data.?[0..again.length]));
    zr_response_free(&again);
    zr_actor_free(local);

    // An actor for each thread, and no more than were asked for.
    var others: [4]*Actor = undefined;
    for (&others) |*other| other.* = zr_actor_create(engine) orelse return failed();
    try expect(zr_actor_create(engine) == null);
    var wrong: std.atomic.Value(usize) = .init(0);
    var threads: [others.len]std.Thread = undefined;
    for (&threads, others) |*thread, other| thread.* = try std.Thread.spawn(.{}, repeat, .{ other, fixture.request, wanted, &wrong });
    // The engine stays open for its actors.
    zr_engine_free(engine);
    for (threads) |thread| thread.join();
    try expect(wrong.load(.monotonic) == 0);
    zr_response_free(&response);
    zr_actor_free(others[0]);
    others[0] = zr_actor_create(engine) orelse return failed();
    for (others) |other| zr_actor_free(other);
    zr_actor_free(actor);
}

fn repeat(actor: *Actor, request: []const u8, wanted: []const u8, wrong: *std.atomic.Value(usize)) void {
    for (0..200) |_| {
        var response: Response = .{};
        defer zr_response_free(&response);
        if (actions.zr_route(actor, request.ptr, request.len, 0, &response) == .ok and
            std.mem.eql(u8, response.data.?[0..response.length], wanted)) continue;
        _ = wrong.fetchAdd(1, .monotonic);
    }
}

/// Every action gives the bytes that the server sends.
fn compareWithServer(a: std.mem.Allocator, fixture: Fixture, actor: *Actor, example: []const u8) !void {
    const loaded = try routing.infra.config.decode(a, fixture.config, "", null, null);
    var runtime: routing.api.runtime.Runtime = .{ .svc = loaded.config.serviceConfig() };
    defer runtime.close();
    try runtime.open(null);
    try runtime.openGraph(loaded.config.zig_routing, 2, true);
    var server: http.Server = .init(std.heap.c_allocator, .{ .address = .loopback_any_port, .threads = 1, .heavy_threads = 1 }, runtime.svc.handler());
    try server.start();
    defer server.stop();
    var client: diff.Client = try .init(.{ .address = io.Address.loopback(server.port), .host = "localhost" }, 30_000);
    defer client.deinit(std.heap.c_allocator);

    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, fixture.request, .{});
    const places = try std.json.Stringify.valueAlloc(a, parsed.object.get("locations").?, .{});
    const both = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"locations\":{s}}}", .{places});
    const matrix = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"sources\":{s},\"targets\":{s}}}", .{ places, places });
    const reach = try std.fmt.allocPrint(a, "{{\"costing\":\"pedestrian\",\"contours\":[{{\"time\":1}}],\"locations\":{s}}}", .{places});
    const track = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"shape_match\":\"map_snap\",\"shape\":{s}}}", .{places});
    const message = try std.fmt.allocPrint(a, "{{\"costing\":\"auto\",\"format\":\"pbf\",\"locations\":{s}}}", .{places});
    const Case = struct { name: []const u8, call: *const Call, body: []const u8, status: u16 = 200 };
    for ([_]Case{
        .{ .name = "route", .call = actions.zr_route, .body = fixture.request },
        .{ .name = "route", .call = actions.zr_route, .body = message },
        .{ .name = "route", .call = actions.zr_route, .body = "{\"costing\":", .status = 400 },
        .{ .name = "route", .call = actions.zr_route, .body = "{}", .status = 400 },
        .{ .name = "locate", .call = actions.zr_locate, .body = both },
        .{ .name = "height", .call = actions.zr_height, .body = "{\"shape\":[{\"lat\":0,\"lon\":0}]}", .status = 501 },
        .{ .name = "sources_to_targets", .call = actions.zr_sources_to_targets, .body = matrix },
        .{ .name = "optimized_route", .call = actions.zr_optimized_route, .body = both },
        .{ .name = "isochrone", .call = actions.zr_isochrone, .body = reach },
        .{ .name = "trace_route", .call = actions.zr_trace_route, .body = track },
        .{ .name = "trace_attributes", .call = actions.zr_trace_attributes, .body = track },
        .{ .name = "transit_available", .call = actions.zr_transit_available, .body = both },
        .{ .name = "expansion", .call = actions.zr_expansion, .body = "{\"action\":\"isochrone\"}", .status = 400 },
        .{ .name = "centroid", .call = actions.zr_centroid, .body = both },
        .{ .name = "status", .call = actions.zr_status, .body = "{}" },
        .{ .name = "tile", .call = actions.zr_tile, .body = "{\"tile\":{\"z\":14,\"x\":8192,\"y\":8192}}" },
    }) |case| {
        const served = try client.exchange(std.heap.c_allocator, .{ .path = try std.fmt.allocPrint(a, "/{s}", .{case.name}), .body = case.body, .number = 0 });
        var response: Response = .{};
        defer zr_response_free(&response);
        const result = case.call(actor, case.body.ptr, case.body.len, 0, &response);
        errdefer std.debug.print("{s} {s}\nserver {d}: {s}\nlibrary {t} {d}: {s}\n", .{
            case.name, case.body, served.status, served.body, result, response.status, if (response.data) |data| data[0..response.length] else "",
        });
        try expect(result == .ok);
        try expect(served.status == case.status and response.status == case.status);
        try expect(std.mem.eql(u8, served.body, response.data.?[0..response.length]));
        if (case.body.ptr != fixture.request.ptr) continue;
        try expect(std.mem.eql(u8, served.body, try io.readFileAlloc(a, example, 1 << 20)));
    }
}

/// The memory may not grow once an actor has answered a few requests.
fn soak(a: std.mem.Allocator, dir: []const u8, calls: usize) !void {
    const fixture = try Fixture.read(a, dir);
    const engine = zr_engine_open(fixture.path.ptr, 2) orelse return failed();
    defer zr_engine_free(engine);
    var actor = zr_actor_create(engine) orelse return failed();
    defer zr_actor_free(actor);
    const warm = calls / 10;
    var before: usize = 0;
    const timer = io.Timer.start();
    for (0..calls) |i| {
        if (i == warm) before = try resident();
        // Actors come and go as well.
        if (i % 1000 == 999) {
            zr_actor_free(actor);
            actor = zr_actor_create(engine) orelse return failed();
        }
        var response: Response = .{};
        defer zr_response_free(&response);
        try expect(actions.zr_route(actor, fixture.request.ptr, fixture.request.len, 0, &response) == .ok and response.status == 200);
    }
    const spent = timer.read();
    const after = try resident();
    std.debug.print("{d} calls of {d} ns on average: {d} KB resident after {d}, {d} KB at the end\n", .{ calls, spent / calls, before / 1024, warm, after / 1024 });
    try expect(builtin.os.tag != .linux or before != 0);
    try expect(after <= before + 256 * 1024);
}

/// Bytes of this process that are in memory. Only Linux tells. A file there has no size before it is read.
fn resident() !usize {
    if (builtin.os.tag != .linux) return 0;
    const file = try io.File.open("/proc/self/statm", .read_only);
    defer file.close();
    var buffer: [256]u8 = undefined;
    var words = std.mem.tokenizeScalar(u8, buffer[0..try file.pread(&buffer, 0)], ' ');
    _ = words.next();
    return try std.fmt.parseInt(usize, words.next() orelse return error.InvalidStatm, 10) * std.heap.pageSize();
}

fn failed() error{LibraryFailed} {
    std.debug.print("{s}\n", .{zr_last_error()});
    return error.LibraryFailed;
}

fn expect(ok: bool) !void {
    if (!ok) return error.Unexpected;
}
