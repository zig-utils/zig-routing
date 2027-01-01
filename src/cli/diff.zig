//! `zr diff`: replay one corpus against two servers and score how closely the
//! responses agree (P0.07). Every parity gate in docs/PLAN.md (Verification)
//! is evaluated through it.
//!
//!   zr diff A_URL B_URL --corpus FILE [--costs|--costs-both] [--out report.json] [--worst DIR]
//!
//! Each request goes to A, then to B, over one keep-alive connection per
//! server per thread. The pair of responses is handed to every scorer that
//! applies; a scorer returns pass, fail (with a severity and the first
//! difference it found), skip, or a classification (a difference that is
//! explained rather than failed). A gate passes when its pass rate over the
//! requests it applies to reaches its threshold; the exit status is non-zero
//! otherwise.
//!
//! With `--costs` every route of B is also driven on A: its shape goes to
//! `/trace_route` as an edge walk with the costing of the request. That tells
//! what B's route costs by A's prices, for gates B and C.
//! With `--costs-both` they both drive the route of A if the answers cost
//! something else, or if only B found no route. When they charge the same for
//! it, the pair is counted apart. Valhalla 3.9.3 crashes on some of these walks
//! by car, so this is not the default.
//!
//! The gate for matrices counts cells, all others count requests. With
//! `--costs` every cell that differs is asked again from both servers as a
//! `/route`. It is counted apart if B's own route agrees with A, or if A's
//! costs no more, and fails otherwise. A's matrix has to agree with A's route.
//! Valhalla matches a place to other streets if another place of the request
//! has looked at them before, so a cheaper route of B is counted apart too if it
//! begins or ends where B matches none of its places when asked for each alone.
//!
//! Routes with maneuvers are also compared street by street and sentence by
//! sentence where both servers take the same way. Generated corpora ask for no
//! directions, so change `directions_type` for that.
//!
//! Scorers are plain entries in `default_scorers`; later phases append
//! isochrone IoU (gate F) and trace edges (G).
//! The worst failures of each scorer are written as one-line corpora with both
//! responses beside them, so `zr diff A B --corpus worst/x.tsv` reproduces one.

const std = @import("std");
const io = @import("../infra/io.zig");
const json = @import("../api/json.zig");
const JsonWriter = @import("../api/json_writer.zig").Writer;
const bench = @import("bench.zig");
const geo = @import("../geo/root.zig");
const maxScore = @import("../search/endpoints.zig").maxScore;
const Costing = @import("../api/request.zig").Costing;
const PointLL = geo.PointLL;
const Allocator = std.mem.Allocator;
const Value = json.Value;

// ---------------------------------------------------------------------------
// Corpus lines
// ---------------------------------------------------------------------------

pub const Line = struct {
    path: []const u8,
    /// Empty for a GET.
    body: []const u8,
    /// 1-based line number in the corpus file.
    number: usize,
};

/// Splits a corpus (`PATH<TAB>BODY` per line, or a bare body for
/// `default_endpoint`, as `zr bench` reads it). Slices point into `text`.
pub fn parseCorpus(gpa: Allocator, text: []const u8, default_endpoint: []const u8) ![]Line {
    var lines: std.ArrayList(Line) = .empty;
    errdefer lines.deinit(gpa);
    var it = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    while (it.next()) |raw| {
        number += 1;
        const line = std.mem.trim(u8, raw, " \r");
        if (line.len == 0 or line[0] == '#') continue;
        var l: Line = .{ .path = default_endpoint, .body = line, .number = number };
        if (line[0] == '/') {
            const tab = std.mem.indexOfScalar(u8, line, '\t') orelse line.len;
            l.path = line[0..tab];
            l.body = if (tab < line.len) line[tab + 1 ..] else "";
        }
        try lines.append(gpa, l);
    }
    if (lines.items.len == 0) return error.EmptyCorpus;
    return lines.toOwnedSlice(gpa);
}

fn renderRequest(gpa: Allocator, out: *std.ArrayList(u8), host: []const u8, line: Line) !void {
    out.clearRetainingCapacity();
    if (line.body.len == 0) {
        try out.print(gpa, "GET {s} HTTP/1.1\r\nHost: {s}\r\n\r\n", .{ line.path, host });
    } else {
        try out.print(gpa, "POST {s} HTTP/1.1\r\nHost: {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n", .{ line.path, host, line.body.len });
        try out.appendSlice(gpa, line.body);
    }
}

// ---------------------------------------------------------------------------
// Blocking keep-alive client
// ---------------------------------------------------------------------------

pub const Response = struct {
    status: u16,
    body: []const u8,
};

pub const Client = struct {
    target: bench.Target,
    timeout_ms: u32,
    stream: ?io.Stream = null,
    poller: io.Poller,
    buf: std.ArrayList(u8) = .empty,
    req: std.ArrayList(u8) = .empty,

    pub fn init(target: bench.Target, timeout_ms: u32) !Client {
        return .{ .target = target, .timeout_ms = timeout_ms, .poller = try io.Poller.init() };
    }

    pub fn deinit(self: *Client, gpa: Allocator) void {
        self.disconnect();
        self.poller.deinit();
        self.buf.deinit(gpa);
        self.req.deinit(gpa);
    }

    fn disconnect(self: *Client) void {
        if (self.stream) |s| s.close();
        self.stream = null;
    }

    /// Sends one request and reads the whole response. The body stays valid
    /// until the next call. A reused connection the server has closed in the
    /// meantime is retried once on a fresh one.
    pub fn exchange(self: *Client, gpa: Allocator, line: Line) !Response {
        try renderRequest(gpa, &self.req, self.target.host, line);
        const reused = self.stream != null;
        return self.attempt(gpa) catch |e| {
            self.disconnect();
            if (!reused or e == error.Timeout) return e;
            return self.attempt(gpa) catch |e2| {
                self.disconnect();
                return e2;
            };
        };
    }

    fn attempt(self: *Client, gpa: Allocator) !Response {
        if (self.stream == null) self.stream = try io.Stream.connect(self.target.address);
        const s = self.stream.?;
        try s.writeAll(self.req.items);

        self.buf.clearRetainingCapacity();
        var head_end: ?usize = null;
        var total: ?usize = null;
        var status: u16 = 0;
        var close_after = false;
        while (total == null or self.buf.items.len < total.?) {
            try self.buf.ensureUnusedCapacity(gpa, 64 * 1024);
            try self.poller.arm(s.fd, 0, .read);
            var events: [1]io.Event = undefined;
            if ((try self.poller.wait(&events, self.timeout_ms)).len == 0) return error.Timeout;
            const n = try s.read(self.buf.unusedCapacitySlice());
            if (n == 0) return error.ConnectionClosed;
            self.buf.items.len += n;
            if (head_end == null) {
                head_end = std.mem.indexOf(u8, self.buf.items, "\r\n\r\n") orelse continue;
                const head = self.buf.items[0..head_end.?];
                if (head.len < 12 or !std.mem.startsWith(u8, head, "HTTP/1.")) return error.BadResponse;
                status = std.fmt.parseInt(u16, head[9..12], 10) catch return error.BadResponse;
                var length: usize = 0;
                var hl = std.mem.splitSequence(u8, head, "\r\n");
                _ = hl.next();
                while (hl.next()) |h| {
                    const colon = std.mem.indexOfScalar(u8, h, ':') orelse continue;
                    const name = h[0..colon];
                    const value = std.mem.trim(u8, h[colon + 1 ..], " \t");
                    if (std.ascii.eqlIgnoreCase(name, "content-length")) {
                        length = std.fmt.parseInt(usize, value, 10) catch return error.BadResponse;
                    } else if (std.ascii.eqlIgnoreCase(name, "connection")) {
                        close_after = std.ascii.eqlIgnoreCase(value, "close");
                    } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
                        return error.ChunkedUnsupported;
                    }
                }
                total = head_end.? + 4 + length;
            }
        }
        if (close_after) self.disconnect();
        return .{ .status = status, .body = self.buf.items[head_end.? + 4 .. total.?] };
    }
};

// ---------------------------------------------------------------------------
// Scoring
// ---------------------------------------------------------------------------

pub const Side = struct {
    status: u16,
    body: []const u8,
    /// Parsed body, or null when it is not JSON.
    json: ?Value,
};

pub const Exchange = struct {
    path: []const u8,
    request: ?Value,
    a: Side,
    b: Side,
    /// What A says about the route of B, if it was asked.
    walked: ?Walked = null,
    /// What the routes say about the cells of a matrix that differ, in their
    /// order, if they were asked for.
    settled: ?[]const Verdict = null,

    fn bothOk(self: *const Exchange) bool {
        return self.a.status == 200 and self.b.status == 200 and self.a.json != null and self.b.json != null;
    }
};

/// The route of B as A sees it.
pub const Walked = struct {
    /// It is the route of A as well.
    same: bool = false,
    /// Null if A does not have these streets, or does not let the vehicle
    /// use them.
    cost: ?f64 = null,
    doubt: f64 = 0,
    /// Both charge the same for the route of A when they drive it again. Only
    /// tried if their answers cost something else or B has none.
    alike: bool = false,
};

pub const Cells = struct {
    passed: u64 = 0,
    failed: u64 = 0,
    /// Of the worst one that failed.
    severity: f64 = 0,
    detail: []const u8 = "",
    /// Cells that differ for a known cause.
    classified: std.StringArrayHashMapUnmanaged(u64) = .empty,
};

pub const Verdict = union(enum) {
    skip,
    pass,
    fail: struct {
        /// Larger is worse; used to pick the worst offenders.
        severity: f64,
        /// The first difference, for the report.
        detail: []const u8,
    },
    /// An answer with many values that count one by one.
    cells: Cells,
    /// A difference explained rather than failed (e.g. "cheaper"); counted
    /// apart and not against the gate.
    classified: []const u8,
};

pub const Scorer = struct {
    name: []const u8,
    /// The parity gate in docs/PLAN.md this scorer serves.
    gate: []const u8,
    /// Minimum pass rate over the requests the scorer applies to.
    min_rate: f64,
    score: *const fn (arena: Allocator, ex: *const Exchange) Allocator.Error!Verdict,
};

pub const default_scorers = [_]Scorer{
    .{ .name = "status", .gate = "H", .min_rate = 1.0, .score = scoreStatus },
    .{ .name = "json-schema", .gate = "H", .min_rate = 1.0, .score = scoreSchema },
    .{ .name = "errors", .gate = "H", .min_rate = 1.0, .score = scoreErrors },
    .{ .name = "height-values", .gate = "H", .min_rate = 1.0, .score = scoreHeight },
    .{ .name = "route-legs", .gate = "D", .min_rate = 1.0, .score = scoreRouteLegs },
    .{ .name = "route-length", .gate = "D", .min_rate = 0.95, .score = scoreRouteLength },
    .{ .name = "route-time", .gate = "D", .min_rate = 0.95, .score = scoreRouteTime },
    .{ .name = "route-shape", .gate = "D", .min_rate = 0.95, .score = scoreRouteShape },
    .{ .name = "maneuvers", .gate = "D", .min_rate = 0.95, .score = scoreManeuvers },
    .{ .name = "instructions", .gate = "D", .min_rate = 0.95, .score = scoreInstructions },
    .{ .name = "matrix-times", .gate = "E", .min_rate = 0.99, .score = scoreMatrix },
};

/// Gates that need `Options.costs`.
pub const cost_scorers = default_scorers ++ [_]Scorer{
    .{ .name = "optimality", .gate = "B", .min_rate = 1.0, .score = scoreOptimality },
    .{ .name = "cost-ratio", .gate = "C", .min_rate = 0.999, .score = scoreCostRatio },
};

/// Gate C (docs/PLAN.md). A shape has six decimals and a cost has three, so
/// the ends of a route that was walked again may be a few centimetres off.
pub const cost_tolerance = 1e-4;
pub const cost_rounding = 0.3;

/// Gate D tolerances (docs/PLAN.md): distance within 0.5%, time within 1%,
/// shape overlap at least 0.98, overlap measured within 5 m.
pub const route_length_tolerance = 0.005;
pub const route_time_tolerance = 0.01;
pub const route_min_overlap = 0.98;
pub const overlap_tolerance_m = 5.0;

const matrix_path = "/sources_to_targets";

/// Gate E (docs/PLAN.md): a cell is within 1% or within 5 seconds.
pub const matrix_tolerance = 0.01;
pub const matrix_seconds = 5.0;

fn fail(arena: Allocator, severity: f64, comptime fmt: []const u8, args: anytype) Allocator.Error!Verdict {
    return .{ .fail = .{ .severity = severity, .detail = try std.fmt.allocPrint(arena, fmt, args) } };
}

const missed = "B finds no route, but charges the same for that of A";

fn missedByB(ex: *const Exchange) bool {
    return ex.a.status == 200 and ex.b.status != 200 and if (ex.walked) |walked| walked.alike else false;
}

pub fn scoreStatus(arena: Allocator, ex: *const Exchange) Allocator.Error!Verdict {
    if (ex.a.status == ex.b.status) return .pass;
    if (missedByB(ex)) return .{ .classified = missed };
    return fail(arena, 1, "HTTP {d} vs {d}", .{ ex.a.status, ex.b.status });
}

/// String values that are enumerations in the API (compared by value), as
/// opposed to free text such as names and shapes (compared by type only).
const enum_keys = [_][]const u8{ "units", "language", "status", "travel_mode", "travel_type", "shape_format", "type", "side_of_street", "warnings" };

fn isEnumKey(key: []const u8) bool {
    for (enum_keys) |k| if (std.mem.eql(u8, k, key)) return true;
    return false;
}

fn kindName(v: Value) []const u8 {
    return switch (v) {
        .null => "null",
        .bool => "bool",
        .integer, .float, .number_string => "number",
        .string => "string",
        .array => "array",
        .object => "object",
    };
}

/// Walks both trees in step. Returns the pointer and description of the first
/// structural difference: a key present on one side only, a value of another
/// type, or an enumeration value that differs. Arrays are compared element by
/// element up to the shorter length (lengths legitimately differ between two
/// routes; counts that matter have their own scorers).
fn firstSchemaDiff(arena: Allocator, a: Value, b: Value, path: *std.ArrayList(u8), key: []const u8) Allocator.Error!?[]const u8 {
    const ka = kindName(a);
    const kb = kindName(b);
    if (!std.mem.eql(u8, ka, kb)) return try std.fmt.allocPrint(arena, "{s}: {s} vs {s}", .{ path.items, ka, kb });
    switch (a) {
        .string => |sa| if (isEnumKey(key) and !std.mem.eql(u8, sa, b.string))
            return try std.fmt.allocPrint(arena, "{s}: \"{s}\" vs \"{s}\"", .{ path.items, sa, b.string }),
        .object => |oa| {
            const ob = b.object;
            for (oa.keys()) |k| if (ob.get(k) == null) return try std.fmt.allocPrint(arena, "{s}/{s}: only in A", .{ path.items, k });
            for (ob.keys()) |k| if (oa.get(k) == null) return try std.fmt.allocPrint(arena, "{s}/{s}: only in B", .{ path.items, k });
            for (oa.keys(), oa.values()) |k, va| {
                const len = path.items.len;
                try path.print(arena, "/{s}", .{k});
                if (try firstSchemaDiff(arena, va, ob.get(k).?, path, k)) |d| return d;
                path.items.len = len;
            }
        },
        .array => |aa| {
            const n = @min(aa.items.len, b.array.items.len);
            for (aa.items[0..n], b.array.items[0..n], 0..) |va, vb, i| {
                const len = path.items.len;
                try path.print(arena, "/{d}", .{i});
                if (try firstSchemaDiff(arena, va, vb, path, key)) |d| return d;
                path.items.len = len;
            }
        },
        else => {},
    }
    return null;
}

fn scoreSchema(arena: Allocator, ex: *const Exchange) Allocator.Error!Verdict {
    const a = ex.a.json orelse return if (ex.b.json == null) .skip else fail(arena, 1, "A is not JSON", .{});
    const b = ex.b.json orelse return fail(arena, 1, "B is not JSON", .{});
    // An error and an answer have nothing in common, which is for the status.
    if (ex.a.status != ex.b.status) return .skip;
    var path: std.ArrayList(u8) = .empty;
    const other = try withoutSecondPass(arena, a, b);
    if (try firstSchemaDiff(arena, a, other orelse b, &path, "")) |d| {
        const plain = try withoutEitherSide(arena, a, other orelse b);
        path.clearRetainingCapacity();
        if (plain) |sides| if (try firstSchemaDiff(arena, sides[0], sides[1], &path, "") == null)
            return .{ .classified = "a route of no length goes either way" };
        return .{ .fail = .{ .severity = 1, .detail = d } };
    }
    return if (other != null) .{ .classified = "B had to search twice" } else .pass;
}

/// Valhalla leaves streets out at first and warns with 401 if it then finds no
/// route. An exact search has nothing to warn about, so if that is all B has
/// to say, return its answer without it.
fn withoutSecondPass(arena: Allocator, a: Value, b: Value) !?Value {
    const warnings = json.array(b, "/trip/warnings") orelse return null;
    if (json.pointer(a, "/trip/warnings") != null) return null;
    for (warnings) |warning| if (json.get(i64, warning, "/code", 0) != 401) return null;
    var root = try b.object.clone(arena);
    var trip = try root.get("trip").?.object.clone(arena);
    _ = trip.orderedRemove("warnings");
    try root.put(arena, "trip", .{ .object = trip });
    return .{ .object = root };
}

/// Both answers without the side of the street of places that a leg of no
/// length begins or ends at. Such a leg may lie on either direction of the
/// street, at the same cost. Null if there is none.
fn withoutEitherSide(arena: Allocator, a: Value, b: Value) !?[2]Value {
    var out: [2]Value = undefined;
    var found = false;
    for ([_]Value{ a, b }, &out) |answer, *plain| {
        const locations = json.array(answer, "/trip/locations") orelse return null;
        const copies = try std.json.Array.initCapacity(arena, locations.len);
        plain.* = .{ .array = copies };
        for (locations, 0..) |location, i| {
            var copy = location;
            for ([_]usize{ i -| 1, i }) |leg| {
                if (location != .object or !hasNoLength(a, leg) or !hasNoLength(b, leg)) continue;
                var object = try location.object.clone(arena);
                _ = object.orderedRemove("side_of_street");
                copy = .{ .object = object };
                found = true;
                break;
            }
            plain.array.appendAssumeCapacity(copy);
        }
        var root = try answer.object.clone(arena);
        var trip = try root.get("trip").?.object.clone(arena);
        try trip.put(arena, "locations", plain.*);
        try root.put(arena, "trip", .{ .object = trip });
        plain.* = .{ .object = root };
    }
    return if (found) out else null;
}

fn hasNoLength(answer: Value, leg: usize) bool {
    const legs = json.array(answer, "/trip/legs") orelse return false;
    return leg < legs.len and json.get(f64, legs[leg], "/summary/length", 1) == 0;
}

fn scoreErrors(arena: Allocator, ex: *const Exchange) Allocator.Error!Verdict {
    if (ex.a.status == 200 and ex.b.status == 200) return .skip;
    if (missedByB(ex)) return .{ .classified = missed };
    const a = ex.a.json orelse return fail(arena, 1, "A error body is not JSON", .{});
    const b = ex.b.json orelse return fail(arena, 1, "B error body is not JSON", .{});
    inline for (.{ "/error_code", "/status_code", "/status", "/error" }) |p| {
        const va = json.pointer(a, p);
        const vb = json.pointer(b, p);
        if ((va == null) != (vb == null) or (va != null and !valuesEqual(va.?, vb.?)))
            return fail(arena, 1, "{s}: {s} vs {s}", .{ p, try short(arena, va), try short(arena, vb) });
    }
    return .pass;
}

fn short(arena: Allocator, v: ?Value) Allocator.Error![]const u8 {
    const x = v orelse return "missing";
    return switch (x) {
        .string => |s| try std.fmt.allocPrint(arena, "\"{s}\"", .{s[0..@min(s.len, 80)]}),
        .integer => |i| try std.fmt.allocPrint(arena, "{d}", .{i}),
        .float => |f| try std.fmt.allocPrint(arena, "{d}", .{f}),
        else => kindName(x),
    };
}

fn numberOf(v: Value) ?f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

/// Deep equality; numbers compare by value whatever their spelling.
pub fn valuesEqual(a: Value, b: Value) bool {
    if (numberOf(a)) |x| return if (numberOf(b)) |y| x == y else false;
    return switch (a) {
        .null => b == .null,
        .bool => |x| b == .bool and b.bool == x,
        .string => |x| b == .string and std.mem.eql(u8, x, b.string),
        .array => |x| b == .array and x.items.len == b.array.items.len and for (x.items, b.array.items) |p, q| {
            if (!valuesEqual(p, q)) break false;
        } else true,
        .object => |x| b == .object and x.count() == b.object.count() and for (x.keys(), x.values()) |k, v| {
            const w = b.object.get(k) orelse break false;
            if (!valuesEqual(v, w)) break false;
        } else true,
        else => false,
    };
}

/// Largest absolute numeric difference between two equally shaped trees, and
/// the pointer where it occurs; infinity when the shapes differ.
fn maxNumericDiff(a: Value, b: Value, path: *std.ArrayList(u8), arena: Allocator, worst: *f64, at: *[]const u8) Allocator.Error!void {
    if (numberOf(a)) |x| {
        const y = numberOf(b) orelse {
            worst.* = std.math.inf(f64);
            at.* = try arena.dupe(u8, path.items);
            return;
        };
        if (@abs(x - y) > worst.*) {
            worst.* = @abs(x - y);
            at.* = try arena.dupe(u8, path.items);
        }
        return;
    }
    switch (a) {
        .array => |x| {
            if (b != .array or b.array.items.len != x.items.len) {
                worst.* = std.math.inf(f64);
                at.* = try arena.dupe(u8, path.items);
                return;
            }
            for (x.items, b.array.items, 0..) |p, q, i| {
                const len = path.items.len;
                try path.print(arena, "/{d}", .{i});
                try maxNumericDiff(p, q, path, arena, worst, at);
                path.items.len = len;
            }
        },
        .object => |x| for (x.keys(), x.values()) |k, v| {
            const len = path.items.len;
            try path.print(arena, "/{s}", .{k});
            if (b == .object) if (b.object.get(k)) |w| try maxNumericDiff(v, w, path, arena, worst, at);
            path.items.len = len;
        },
        else => {},
    }
}

fn scoreHeight(arena: Allocator, ex: *const Exchange) Allocator.Error!Verdict {
    if (!std.mem.eql(u8, ex.path, "/height") or !ex.bothOk()) return .skip;
    if (valuesEqual(ex.a.json.?, ex.b.json.?)) return .pass;
    var path: std.ArrayList(u8) = .empty;
    var worst: f64 = 0;
    var at: []const u8 = "";
    try maxNumericDiff(ex.a.json.?, ex.b.json.?, &path, arena, &worst, &at);
    if (worst == 0) return fail(arena, std.math.inf(f64), "values differ outside numbers", .{});
    if (std.math.isInf(worst)) return fail(arena, worst, "{s}: a number on one side only", .{at});
    return fail(arena, worst, "{s}: differs by {d}", .{ at, worst });
}

fn isRoute(ex: *const Exchange) bool {
    return std.mem.eql(u8, ex.path, "/route") and ex.bothOk() and json.pointer(ex.a.json.?, "/trip") != null and json.pointer(ex.b.json.?, "/trip") != null;
}

fn scoreRouteLegs(arena: Allocator, ex: *const Exchange) Allocator.Error!Verdict {
    if (!isRoute(ex)) return .skip;
    inline for (.{ "/trip/legs", "/trip/locations" }) |p| {
        const na = if (json.array(ex.a.json.?, p)) |x| x.len else 0;
        const nb = if (json.array(ex.b.json.?, p)) |x| x.len else 0;
        if (na != nb) return fail(arena, @floatFromInt(@max(na, nb) - @min(na, nb)), "{s}: {d} vs {d}", .{ p, na, nb });
    }
    return .pass;
}

fn relativeDiff(a: f64, b: f64) f64 {
    const m = @max(@abs(a), @abs(b));
    return if (m == 0) 0 else @abs(a - b) / m;
}

pub fn scoreSummary(arena: Allocator, ex: *const Exchange, comptime p: []const u8, tolerance: f64) Allocator.Error!Verdict {
    if (!isRoute(ex)) return .skip;
    const a = numberOf(json.pointer(ex.a.json.?, p) orelse return fail(arena, 1, "A has no {s}", .{p})) orelse return fail(arena, 1, "A {s} not a number", .{p});
    const b = numberOf(json.pointer(ex.b.json.?, p) orelse return fail(arena, 1, "B has no {s}", .{p})) orelse return fail(arena, 1, "B {s} not a number", .{p});
    const d = relativeDiff(a, b);
    if (d <= tolerance) return .pass;
    return fail(arena, d, "{s}: {d} vs {d} ({d:.2}%)", .{ p, a, b, d * 100 });
}

fn scoreRouteLength(arena: Allocator, ex: *const Exchange) Allocator.Error!Verdict {
    return scoreSummary(arena, ex, "/trip/summary/length", route_length_tolerance);
}

fn scoreRouteTime(arena: Allocator, ex: *const Exchange) Allocator.Error!Verdict {
    return scoreSummary(arena, ex, "/trip/summary/time", route_time_tolerance);
}

/// The times of a matrix, in rows of any form that `verbose` gives them.
fn matrixTimes(response: Value) ?[]const Value {
    return json.array(response, "/sources_to_targets/durations") orelse json.array(response, "/sources_to_targets");
}

fn matrixTime(cell: Value) ?f64 {
    return numberOf(json.pointer(cell, "/time") orelse cell);
}

fn sameTime(a: ?f64, b: ?f64) bool {
    const x = a orelse return b == null;
    const y = b orelse return false;
    return @abs(x - y) <= matrix_seconds or relativeDiff(x, y) <= matrix_tolerance;
}

const Cell = struct { from: usize, to: usize, a: ?f64, b: ?f64 };

/// The cells of two matrices that differ, or why they cannot be compared.
fn differingCells(arena: Allocator, a: Value, b: Value, same: *u64) Allocator.Error!union(enum) { cells: []const Cell, wrong: Verdict } {
    const inf = std.math.inf(f64);
    const ours = matrixTimes(a) orelse return .{ .wrong = try fail(arena, inf, "A has no matrix", .{}) };
    const theirs = matrixTimes(b) orelse return .{ .wrong = try fail(arena, inf, "B has no matrix", .{}) };
    if (ours.len != theirs.len) return .{ .wrong = try fail(arena, inf, "{d} rows vs {d}", .{ ours.len, theirs.len }) };
    var cells: std.ArrayList(Cell) = .empty;
    for (ours, theirs, 0..) |a_row, b_row, from| {
        const a_cells = json.array(a_row, "") orelse return .{ .wrong = try fail(arena, inf, "row {d} of A is no list", .{from}) };
        const b_cells = json.array(b_row, "") orelse return .{ .wrong = try fail(arena, inf, "row {d} of B is no list", .{from}) };
        if (a_cells.len != b_cells.len) return .{ .wrong = try fail(arena, inf, "row {d}: {d} cells vs {d}", .{ from, a_cells.len, b_cells.len }) };
        for (a_cells, b_cells, 0..) |a_cell, b_cell, to| {
            const cell: Cell = .{ .from = from, .to = to, .a = matrixTime(a_cell), .b = matrixTime(b_cell) };
            if (sameTime(cell.a, cell.b)) same.* += 1 else try cells.append(arena, cell);
        }
    }
    return .{ .cells = cells.items };
}

/// A matrix has no costs, so a time that differs may belong to a cheaper way.
/// The routes tell if they were asked for. Without them it is a failure.
fn scoreMatrix(arena: Allocator, ex: *const Exchange) Allocator.Error!Verdict {
    if (!std.mem.eql(u8, ex.path, matrix_path) or !ex.bothOk()) return .skip;
    var result: Cells = .{};
    const cells = switch (try differingCells(arena, ex.a.json.?, ex.b.json.?, &result.passed)) {
        .cells => |cells| cells,
        .wrong => |verdict| return verdict,
    };
    for (cells, 0..) |cell, i| {
        const verdict: Verdict = if (ex.settled) |settled| settled[i] else .skip;
        var severity = if (cell.a != null and cell.b != null) @abs(cell.a.? - cell.b.?) else std.math.inf(f64);
        var reason: []const u8 = "";
        switch (verdict) {
            .classified => |cause| {
                (try result.classified.getOrPutValue(arena, cause, 0)).value_ptr.* += 1;
                continue;
            },
            .fail => |f| {
                reason = f.detail;
                severity = f.severity;
            },
            else => {},
        }
        result.failed += 1;
        if (severity <= result.severity) continue;
        result.severity = severity;
        const sep: []const u8 = if (reason.len == 0) "" else ", ";
        result.detail = if (cell.a == null or cell.b == null)
            try std.fmt.allocPrint(arena, "from {d} to {d}: only {s} finds a way{s}{s}", .{ cell.from, cell.to, if (cell.a == null) "B" else "A", sep, reason })
        else
            try std.fmt.allocPrint(arena, "from {d} to {d}: {d} vs {d} seconds{s}{s}", .{ cell.from, cell.to, cell.a.?, cell.b.?, sep, reason });
    }
    return .{ .cells = result };
}

const agrees = "B's own route agrees with A";
const cheaper = "B's own route costs more than A's";
const other_streets = "B matches a place to other streets when asked for it alone";

/// Ask both servers for the route of every cell that differs. Null if there
/// are none, or if the answers are no matrices of one size.
fn settle(gpa: Allocator, arena: Allocator, routers: [2]*Client, walkers: [2]*Client, both: bool, line: Line, answers: [2]Response) !?[]const Verdict {
    if (!std.mem.eql(u8, line.path, matrix_path) or answers[0].status != 200 or answers[1].status != 200) return null;
    const request = json.parse(arena, line.body) catch return null;
    const sources = json.array(request, "/sources") orelse return null;
    const targets = json.array(request, "/targets") orelse return null;
    var same: u64 = 0;
    const cells = switch (try differingCells(arena, json.parse(arena, answers[0].body) catch return null, json.parse(arena, answers[1].body) catch return null, &same)) {
        .cells => |cells| cells,
        .wrong => return null,
    };
    if (cells.len == 0) return null;
    const verdicts = try arena.alloc(Verdict, cells.len);
    for (cells, verdicts) |cell, *verdict| {
        if (cell.from >= sources.len or cell.to >= targets.len) return null;
        var body: std.ArrayList(u8) = .empty;
        var w = JsonWriter.init(arena, &body);
        try w.beginObject();
        try w.beginArrayField("locations");
        for ([_]Value{ sources[cell.from], targets[cell.to] }) |place| try w.raw(try std.json.Stringify.valueAlloc(arena, place, .{}));
        try w.endArray();
        try w.field("directions_type", "none");
        inline for (.{ "costing", "costing_options", "date_time" }) |name| if (json.pointer(request, "/" ++ name)) |value| {
            try w.key(name);
            try w.raw(try std.json.Stringify.valueAlloc(arena, value, .{}));
        };
        try w.endObject();
        const pair: Line = .{ .path = "/route", .body = body.items, .number = line.number };
        const routes = [2]Response{ try routers[0].exchange(gpa, pair), try routers[1].exchange(gpa, pair) };
        verdict.* = try settleCell(arena, cell, pair, routes, try walk(gpa, arena, walkers, both, pair, routes));
        if (verdict.* != .fail or !sameTime(cell.a, routeTime(json.parse(arena, routes[0].body) catch continue))) continue;
        const route = json.parse(arena, routes[1].body) catch continue;
        const shape = routeShape(arena, route, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        } orelse continue;
        if (shape.len == 0) continue;
        for ([_]Value{ sources[cell.from], targets[cell.to] }, [_]PointLL{ shape[0], shape[shape.len - 1] }, [_][]const u8{ "minimum_inbound_reachability", "minimum_outbound_reachability" }) |place, end, unneeded| {
            if (try offers(gpa, arena, walkers[1], request, line.number, place, unneeded, end)) continue;
            verdict.* = .{ .classified = other_streets };
            break;
        }
    }
    return verdicts;
}

fn routeTime(route: Value) ?f64 {
    return numberOf(json.pointer(route, "/trip/summary/time") orelse return null);
}

/// Whether a server that is asked for one place alone matches it to a street
/// at this point. Nothing has to reach the place where a route begins, or to
/// leave the one where it ends.
fn offers(gpa: Allocator, arena: Allocator, server: *Client, request: Value, number: usize, place: Value, unneeded: []const u8, end: PointLL) !bool {
    if (place != .object) return true;
    var body: std.ArrayList(u8) = .empty;
    var w = JsonWriter.init(arena, &body);
    try w.beginObject();
    try w.beginArrayField("locations");
    try w.beginObject();
    if (place.object.get(unneeded) == null) {
        try w.key(unneeded);
        try w.raw("0");
    }
    for (place.object.keys(), place.object.values()) |name, value| {
        try w.key(name);
        try w.raw(try std.json.Stringify.valueAlloc(arena, value, .{}));
    }
    try w.endObject();
    try w.endArray();
    inline for (.{ "costing", "costing_options" }) |name| if (json.pointer(request, "/" ++ name)) |value| {
        try w.key(name);
        try w.raw(try std.json.Stringify.valueAlloc(arena, value, .{}));
    };
    try w.endObject();
    const answer = try server.exchange(gpa, .{ .path = "/locate", .body = body.items, .number = number });
    if (answer.status != 200) return true;
    const edges = json.array(json.parse(arena, answer.body) catch return true, "/0/edges") orelse return true;
    for (edges) |edge| {
        const lat = numberOf(json.pointer(edge, "/correlated_lat") orelse continue) orelse continue;
        const lng = numberOf(json.pointer(edge, "/correlated_lon") orelse continue) orelse continue;
        if (end.distance(.init(lng, lat)) < 1) return true;
    }
    return false;
}

fn settleCell(arena: Allocator, cell: Cell, pair: Line, routes: [2]Response, walked: ?Walked) !Verdict {
    const ex: Exchange = .{
        .path = pair.path,
        .request = null,
        .a = .{ .status = routes[0].status, .body = routes[0].body, .json = json.parse(arena, routes[0].body) catch null },
        .b = .{ .status = routes[1].status, .body = routes[1].body, .json = json.parse(arena, routes[1].body) catch null },
        .walked = walked,
    };
    var times: [2]?f64 = .{ null, null };
    for ([_]Side{ ex.a, ex.b }, &times) |side, *time| {
        if (side.status == 200) time.* = routeTime(side.json orelse continue);
    }
    if (!sameTime(cell.a, times[0])) return fail(arena, std.math.inf(f64), "but A's route takes {?d}", .{times[0]});
    if (sameTime(cell.a, times[1])) return .{ .classified = agrees };
    if (missedByB(&ex)) return .{ .classified = missed };
    return switch (try scoreOptimality(arena, &ex)) {
        .pass => .{ .classified = cheaper },
        .classified => |cause| .{ .classified = cause },
        else => |verdict| verdict,
    };
}

/// The shapes of all legs, decoded per the request's `shape_format`
/// (polyline6 by default, polyline5, or GeoJSON).
fn legShapes(arena: Allocator, response: Value, request: ?Value) !?[]const []const PointLL {
    const format = if (request) |r| json.get([]const u8, r, "/shape_format", "polyline6") else "polyline6";
    if (std.mem.eql(u8, format, "no_shape")) return null;
    const legs = json.array(response, "/trip/legs") orelse return null;
    const shapes = try arena.alloc([]const PointLL, legs.len);
    for (legs, shapes) |leg, *out| {
        out.* = &.{};
        const shape = json.pointer(leg, "/shape") orelse continue;
        switch (shape) {
            .string => |s| out.* = if (std.mem.eql(u8, format, "polyline5"))
                try geo.polyline.decodeAlloc(arena, .polyline, 5, s)
            else
                try geo.polyline.decodeAlloc(arena, .polyline, 6, s),
            .object => {
                const coords = json.array(shape, "/coordinates") orelse continue;
                var pts: std.ArrayList(PointLL) = .empty;
                for (coords) |c| {
                    if (c != .array or c.array.items.len < 2) continue;
                    try pts.append(arena, PointLL.init(numberOf(c.array.items[0]) orelse 0, numberOf(c.array.items[1]) orelse 0));
                }
                out.* = pts.items;
            },
            else => {},
        }
    }
    return shapes;
}

/// The whole route as points: the shapes of its legs, joined.
fn routeShape(arena: Allocator, response: Value, request: ?Value) !?[]PointLL {
    const shapes = try legShapes(arena, response, request) orelse return null;
    return try std.mem.concat(arena, PointLL, shapes);
}

/// Spatial hash of a polyline's segments, for "is this point within
/// `tolerance_m` of the line" in roughly constant time.
const SegmentGrid = struct {
    const cell_deg: f64 = 0.001; // ~111 m north-south
    pts: []const PointLL,
    cells: std.AutoHashMapUnmanaged(u64, std.ArrayList(u32)) = .empty,

    fn key(lng: f64, lat: f64) u64 {
        const x: i64 = @intFromFloat(@floor((lng + 180.0) / cell_deg));
        const y: i64 = @intFromFloat(@floor((lat + 90.0) / cell_deg));
        return (@as(u64, @bitCast(y)) << 32) | (@as(u64, @bitCast(x)) & 0xffff_ffff);
    }

    fn build(arena: Allocator, pts: []const PointLL) Allocator.Error!SegmentGrid {
        var g: SegmentGrid = .{ .pts = pts };
        if (pts.len < 2) return g;
        for (pts[0 .. pts.len - 1], pts[1..], 0..) |a, b, i| {
            // Walk the segment in sub-cell steps and register the 3x3 block
            // around each step, which covers the tolerance (5 m << a cell).
            const steps: usize = @intFromFloat(@ceil(@max(@abs(b.lng - a.lng), @abs(b.lat - a.lat)) / (cell_deg / 2.0)) + 1);
            var last: ?u64 = null;
            for (0..steps + 1) |s| {
                const t = @as(f64, @floatFromInt(s)) / @as(f64, @floatFromInt(steps));
                const lng = a.lng + (b.lng - a.lng) * t;
                const lat = a.lat + (b.lat - a.lat) * t;
                const center = key(lng, lat);
                if (center == last) continue;
                last = center;
                for ([_]f64{ -1, 0, 1 }) |dy| for ([_]f64{ -1, 0, 1 }) |dx| {
                    const gop = try g.cells.getOrPut(arena, key(lng + dx * cell_deg, lat + dy * cell_deg));
                    if (!gop.found_existing) gop.value_ptr.* = .empty;
                    const list = gop.value_ptr;
                    if (list.items.len == 0 or list.items[list.items.len - 1] != i) try list.append(arena, @intCast(i));
                };
            }
        }
        return g;
    }

    fn near(self: *const SegmentGrid, p: PointLL, tolerance_m: f64) bool {
        if (self.pts.len == 1) return self.pts[0].distance(p) <= tolerance_m;
        const list = self.cells.get(key(p.lng, p.lat)) orelse return false;
        const t2 = tolerance_m * tolerance_m;
        for (list.items) |i| {
            if (geo.line.segmentDistanceSquared(self.pts[i], self.pts[i + 1], p).distance_sq <= t2) return true;
        }
        return false;
    }
};

/// Fraction of `a`'s length that lies within `tolerance_m` of `b`, measured
/// on pieces of at most 2 m.
fn sharedFraction(a: []const PointLL, b: *const SegmentGrid, tolerance_m: f64) f64 {
    var total: f64 = 0;
    var shared: f64 = 0;
    if (a.len < 2) return if (a.len == 1 and b.near(a[0], tolerance_m)) 1 else 0;
    for (a[0 .. a.len - 1], a[1..]) |p, q| {
        const len = p.distance(q);
        if (len == 0) continue;
        const pieces: usize = @intFromFloat(@ceil(len / 2.0));
        const piece = len / @as(f64, @floatFromInt(pieces));
        for (0..pieces) |k| {
            const mid = p.pointAlongSegment(q, (@as(f64, @floatFromInt(k)) + 0.5) / @as(f64, @floatFromInt(pieces)));
            total += piece;
            if (b.near(mid, tolerance_m)) shared += piece;
        }
    }
    return if (total == 0) 1 else shared / total;
}

/// Shape overlap of two routes: the smaller of the two shared-length
/// fractions, so a detour on either side lowers it.
pub fn shapeOverlap(arena: Allocator, a: []const PointLL, b: []const PointLL, tolerance_m: f64) Allocator.Error!f64 {
    const ga = try SegmentGrid.build(arena, a);
    const gb = try SegmentGrid.build(arena, b);
    return @min(sharedFraction(a, &gb, tolerance_m), sharedFraction(b, &ga, tolerance_m));
}

fn scoreRouteShape(arena: Allocator, ex: *const Exchange) Allocator.Error!Verdict {
    if (!isRoute(ex)) return .skip;
    const a = routeShape(arena, ex.a.json.?, ex.request) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(arena, 1, "A shape does not decode", .{}),
    } orelse return .skip;
    const b = routeShape(arena, ex.b.json.?, ex.request) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(arena, 1, "B shape does not decode", .{}),
    } orelse return .skip;
    const overlap = try shapeOverlap(arena, a, b, overlap_tolerance_m);
    if (overlap >= route_min_overlap) return .pass;
    return fail(arena, 1 - overlap, "shape overlap {d:.4}", .{overlap});
}

const another_way = "the routes take different ways";

/// The type and the street names of every maneuver, where both servers take
/// the same way.
fn scoreManeuvers(arena: Allocator, ex: *const Exchange) Allocator.Error!Verdict {
    return scoreGuidance(arena, ex, &.{ "/type", "/street_names", "/begin_street_names" });
}

/// The same for the sentence that a driver reads.
fn scoreInstructions(arena: Allocator, ex: *const Exchange) Allocator.Error!Verdict {
    return scoreGuidance(arena, ex, &.{"/instruction"});
}

fn scoreGuidance(arena: Allocator, ex: *const Exchange, fields: []const []const u8) Allocator.Error!Verdict {
    if (!isRoute(ex)) return .skip;
    const a_legs = json.array(ex.a.json.?, "/trip/legs") orelse return .skip;
    const b_legs = json.array(ex.b.json.?, "/trip/legs") orelse return .skip;
    // Another gate counts the legs.
    if (a_legs.len != b_legs.len) return .skip;
    var some = false;
    for (a_legs, b_legs) |a, b| some = some or json.pointer(a, "/maneuvers") != null or json.pointer(b, "/maneuvers") != null;
    if (!some) return .skip;
    switch (try scoreRouteShape(arena, ex)) {
        .pass => {},
        .fail => return .{ .classified = another_way },
        else => return .skip,
    }
    for (a_legs, b_legs, 0..) |a_leg, b_leg, leg| {
        const a = json.array(a_leg, "/maneuvers") orelse &.{};
        const b = json.array(b_leg, "/maneuvers") orelse &.{};
        for (0..@min(a.len, b.len)) |i| for (fields) |field| {
            const x = json.pointer(a[i], field);
            const y = json.pointer(b[i], field);
            if (x == null and y == null) continue;
            if (x != null and y != null and valuesEqual(x.?, y.?)) continue;
            return fail(arena, 1, "leg {d}, maneuver {d}{s}: {s} vs {s}", .{ leg, i, field, try short(arena, x), try short(arena, y) });
        };
        if (a.len != b.len) return fail(arena, 1, "leg {d}: {d} maneuvers vs {d}", .{ leg, a.len, b.len });
    }
    return .pass;
}

fn summaryCost(response: ?Value) ?f64 {
    return numberOf(json.pointer(response orelse return null, "/trip/summary/cost") orelse return null);
}

/// The best route of A may cost no more than the one that B found.
fn scoreOptimality(arena: Allocator, ex: *const Exchange) Allocator.Error!Verdict {
    const walked = ex.walked orelse return .skip;
    if (ex.b.status != 200) return .skip;
    if (walked.same) return .pass;
    const theirs = walked.cost orelse return .{ .classified = "A has no such way" };
    const ours = summaryCost(ex.a.json) orelse return fail(arena, 1, "A has no cost", .{});
    if (ours <= theirs * (1 + cost_tolerance) + cost_rounding + walked.doubt) return .pass;
    return fail(arena, relativeDiff(ours, theirs), "A's route costs {d}, B's {d} ({d:.3}% less)", .{ ours, theirs, relativeDiff(ours, theirs) * 100 });
}

/// Both servers say the same about the cost of their best routes. Only a B
/// that searches the same graph without pruning can pass.
fn scoreCostRatio(arena: Allocator, ex: *const Exchange) Allocator.Error!Verdict {
    const walked = ex.walked orelse return .skip;
    if (ex.b.status != 200) return .skip;
    const ours = summaryCost(ex.a.json) orelse return fail(arena, 1, "A has no cost", .{});
    const theirs = summaryCost(ex.b.json) orelse return fail(arena, 1, "B has no cost", .{});
    const apart = relativeDiff(ours, theirs);
    if (sameCost(ours, theirs)) return .pass;
    if (walked.same) {
        // Valhalla subtracts large numbers that are almost the same.
        if (json.get(f64, ex.b.json.?, "/trip/summary/length", 1) == 0) return .{ .classified = "a route of no length" };
        if (ours < theirs) return .{ .classified = "the same route, but B charges more for its ends" };
    }
    // Valhalla may answer another cost than it charges for the same streets,
    // or miss the best route.
    if (walked.alike) return .{ .classified = "both charge the same for the route of A" };
    return fail(arena, apart, "cost {d} vs {d} ({d:.3}%)", .{ ours, theirs, apart * 100 });
}

/// What an end of B's route costs more than that of A's, since a location may
/// use streets farther away than its nearest one.
const Snapped = struct {
    cost: f64 = 0,
    /// A shape has six decimals, so an end may be this much off.
    doubt: f64 = 0,

    /// The closer one of the two ends counts as the nearest street.
    fn between(location: Value, ours: PointLL, theirs: PointLL, most: f64) Snapped {
        if (ours.eql(theirs) or !json.get(bool, location, "/rank_candidates", true)) return .{};
        const place: PointLL = .init(numberOf(json.pointer(location, "/lon") orelse return .{}) orelse 0, numberOf(json.pointer(location, "/lat") orelse return .{}) orelse 0);
        const a = place.distance(ours);
        const b = place.distance(theirs);
        const blur = 0.1;
        const score = 10 * @abs(b * b - a * a);
        const doubt = 20 * blur * (a + b + blur);
        const sign: f64 = if (b < a) -1 else 1;
        if (score - doubt >= most) return .{ .cost = sign * most };
        return .{ .cost = sign * @min(score, most), .doubt = @min(doubt, most) };
    }
};

/// Price the route that B answered as A would. Legs that A has as well need no
/// price. The others are driven on A, and the difference to its own is what B
/// would save or lose. Null if there is no route, or if it depends on the time
/// of day, which a shape does not tell for every leg.
fn walk(gpa: Allocator, arena: Allocator, servers: [2]*Client, both: bool, line: Line, answers: [2]Response) !?Walked {
    if (!std.mem.eql(u8, line.path, "/route") or answers[0].status != 200) return null;
    if (answers[1].status != 200 and !both) return null;
    const request = json.parse(arena, line.body) catch return null;
    if (request != .object or json.pointer(request, "/date_time") != null) return null;
    var shapes: [2][]const []const PointLL = undefined;
    if (answers[1].status != 200) {
        const response = json.parse(arena, answers[0].body) catch return null;
        const legs = json.array(response, "/trip/legs") orelse return null;
        const lines = legShapes(arena, response, request) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        } orelse return null;
        return .{ .alike = try chargeAlike(gpa, arena, servers, line, request, legs, lines) };
    }
    var totals: [2]f64 = undefined;
    var own: []const Value = &.{};
    for (answers, &shapes, &totals, 0..) |answer, *out, *total, i| {
        const response = json.parse(arena, answer.body) catch return null;
        out.* = legShapes(arena, response, request) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        } orelse return null;
        total.* = summaryCost(response) orelse return null;
        if (i == 0) own = json.array(response, "/trip/legs") orelse return null;
    }
    const locations = json.array(request, "/locations") orelse return null;
    const most: f64 = maxScore(std.meta.stringToEnum(Costing, json.get([]const u8, request, "/costing", "")) orelse return null);
    const alike = both and !sameCost(totals[0], totals[1]) and try chargeAlike(gpa, arena, servers, line, request, own, shapes[0]);
    if (shapes[0].len != shapes[1].len) return .{ .alike = alike };
    var walked: Walked = .{ .same = true, .cost = totals[0], .alike = alike };
    for (shapes[0], shapes[1], 0..) |ours, theirs, i| {
        if (std.mem.eql(u8, std.mem.sliceAsBytes(ours), std.mem.sliceAsBytes(theirs))) continue;
        walked.same = false;
        // Without these it is not known which location an end belongs to.
        if (locations.len != shapes[0].len + 1) return .{ .alike = alike };
        if (ours.len == 0 or theirs.len == 0) return .{ .alike = alike };
        const theirs_cost = try drive(gpa, arena, servers[0], line, request, theirs) orelse return .{ .alike = alike };
        // A walk may stop before the turn at its last junction, or charge for
        // the first inch of the next street. It does so alike for two routes
        // that begin and end on the same streets. Otherwise A's own price is
        // the one it answered.
        const driven = if (sameEnds(ours, theirs)) try drive(gpa, arena, servers[0], line, request, ours) else null;
        const ours_cost = driven orelse numberOf(json.pointer(own[i], "/summary/cost") orelse return null) orelse return null;
        walked.cost.? += theirs_cost - ours_cost;
        for ([_]Snapped{ .between(locations[i], ours[0], theirs[0], most), .between(locations[i + 1], ours[ours.len - 1], theirs[theirs.len - 1], most) }) |end| {
            walked.cost.? += end.cost;
            walked.doubt += end.doubt;
        }
    }
    return walked;
}

/// Whether two routes have their first and their last stretch in common.
fn sameEnds(a: []const PointLL, b: []const PointLL) bool {
    if (a.len < 2 or b.len < 2) return false;
    for (a[0..2], b[0..2], a[a.len - 2 ..], b[b.len - 2 ..]) |a_first, b_first, a_last, b_last| {
        if (!a_first.eql(b_first) or !a_last.eql(b_last)) return false;
    }
    return true;
}

/// Whether both servers charge the same for every leg of the route of A.
fn chargeAlike(gpa: Allocator, arena: Allocator, servers: [2]*Client, line: Line, request: Value, legs: []const Value, shapes: []const []const PointLL) !bool {
    var driven: usize = 0;
    for (legs, shapes) |leg, shape| {
        // From a place to itself there is nothing to drive.
        if (json.get(f64, leg, "/summary/length", 0) == 0) continue;
        var costs: [2]f64 = undefined;
        for (servers, &costs) |server, *cost| {
            const answer = drive(gpa, arena, server, line, request, shape) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return false,
            };
            cost.* = answer orelse return false;
        }
        if (!sameCost(costs[0], costs[1])) return false;
        driven += 1;
    }
    return driven != 0;
}

/// The last decimal of a short route is more than the tolerance.
fn sameCost(a: f64, b: f64) bool {
    return relativeDiff(a, b) <= cost_tolerance or @abs(a - b) <= 0.0015;
}

/// The cost of one line on a server, null if it cannot drive it.
fn drive(gpa: Allocator, arena: Allocator, server: *Client, line: Line, request: Value, shape: []const PointLL) !?f64 {
    if (shape.len < 2) return null;
    var body: std.ArrayList(u8) = .empty;
    var w = JsonWriter.init(arena, &body);
    try w.beginObject();
    try w.field("shape_match", "edge_walk");
    try w.field("directions_type", "none");
    try w.field("encoded_polyline", try geo.polyline.encodeAlloc(arena, .polyline, 6, shape));
    inline for (.{ "costing", "costing_options" }) |name| if (json.pointer(request, "/" ++ name)) |value| {
        try w.key(name);
        try w.raw(try std.json.Stringify.valueAlloc(arena, value, .{}));
    };
    try w.endObject();
    const answer = try server.exchange(gpa, .{ .path = "/trace_route", .body = body.items, .number = line.number });
    if (answer.status != 200) return null;
    return summaryCost(json.parse(arena, answer.body) catch return null);
}

// ---------------------------------------------------------------------------
// Running
// ---------------------------------------------------------------------------

pub const Options = struct {
    a: bench.Target,
    b: bench.Target,
    threads: usize = 4,
    timeout_ms: u32 = 60_000,
    /// Worst failures kept per scorer.
    worst: usize = 10,
    /// Ask A what the routes of B cost, or also B what those of A cost.
    costs: enum { no, ours, both } = .no,
};

pub const Offender = struct {
    line: usize,
    severity: f64,
    detail: []const u8,
    a_status: u16,
    b_status: u16,
    a_body: []const u8,
    b_body: []const u8,
};

pub const Tally = struct {
    applied: u64 = 0,
    passed: u64 = 0,
    failed: u64 = 0,
    classified: std.StringArrayHashMapUnmanaged(u64) = .empty,
    /// Sorted worst first, at most Options.worst.
    worst: std.ArrayList(Offender) = .empty,

    pub fn rate(self: *const Tally) f64 {
        const counted = self.passed + self.failed;
        return if (counted == 0) 1 else @as(f64, @floatFromInt(self.passed)) / @as(f64, @floatFromInt(counted));
    }

    fn offer(self: *Tally, gpa: Allocator, keep: usize, o: Offender) !void {
        if (keep == 0) return;
        if (self.worst.items.len == keep and o.severity <= self.worst.items[keep - 1].severity) return;
        const owned: Offender = .{
            .line = o.line,
            .severity = o.severity,
            .detail = try gpa.dupe(u8, o.detail),
            .a_status = o.a_status,
            .b_status = o.b_status,
            .a_body = try gpa.dupe(u8, o.a_body),
            .b_body = try gpa.dupe(u8, o.b_body),
        };
        var at: usize = self.worst.items.len;
        while (at > 0 and (self.worst.items[at - 1].severity < owned.severity or
            (self.worst.items[at - 1].severity == owned.severity and self.worst.items[at - 1].line > owned.line))) at -= 1;
        try self.worst.insert(gpa, at, owned);
        if (self.worst.items.len > keep) freeOffender(gpa, self.worst.pop().?);
    }

    pub fn deinit(self: *Tally, gpa: Allocator) void {
        for (self.worst.items) |o| freeOffender(gpa, o);
        self.worst.deinit(gpa);
        for (self.classified.keys()) |k| gpa.free(k);
        self.classified.deinit(gpa);
    }

    fn classify(self: *Tally, gpa: Allocator, cause: []const u8, count: u64) !void {
        const gop = try self.classified.getOrPut(gpa, cause);
        if (!gop.found_existing) {
            gop.key_ptr.* = gpa.dupe(u8, cause) catch |err| {
                self.classified.swapRemoveAt(gop.index);
                return err;
            };
            gop.value_ptr.* = 0;
        }
        gop.value_ptr.* += count;
    }

    fn merge(self: *Tally, gpa: Allocator, keep: usize, other: *const Tally) !void {
        self.applied += other.applied;
        self.passed += other.passed;
        self.failed += other.failed;
        for (other.classified.keys(), other.classified.values()) |cause, count| try self.classify(gpa, cause, count);
        for (other.worst.items) |o| try self.offer(gpa, keep, o);
    }
};

fn freeOffender(gpa: Allocator, o: Offender) void {
    gpa.free(o.detail);
    gpa.free(o.a_body);
    gpa.free(o.b_body);
}

pub const Report = struct {
    requests: u64 = 0,
    /// Requests where either server could not be reached or timed out; they
    /// are not scored and fail the run.
    transport_errors: u64 = 0,
    first_transport_error: ?usize = null,
    scorers: []const Scorer,
    tallies: []Tally,
    elapsed_ns: u64 = 0,

    pub fn deinit(self: *Report, gpa: Allocator) void {
        for (self.tallies) |*t| t.deinit(gpa);
        gpa.free(self.tallies);
    }

    /// True when every gate meets its threshold and no request was lost.
    pub fn ok(self: *const Report) bool {
        if (self.transport_errors != 0) return false;
        for (self.scorers, self.tallies) |s, t| if (t.rate() < s.min_rate) return false;
        return true;
    }

    fn init(gpa: Allocator, scorers: []const Scorer) !Report {
        const tallies = try gpa.alloc(Tally, scorers.len);
        for (tallies) |*t| t.* = .{};
        return .{ .scorers = scorers, .tallies = tallies };
    }
};

/// Scores one pair of responses into `report` (one thread's report).
pub fn scorePair(gpa: Allocator, arena: Allocator, report: *Report, keep: usize, line: Line, a: Response, b: Response, walked: ?Walked, settled: ?[]const Verdict) !void {
    const ex: Exchange = .{
        .path = line.path,
        .request = if (line.body.len > 0) json.parse(arena, line.body) catch null else null,
        .a = .{ .status = a.status, .body = a.body, .json = json.parse(arena, a.body) catch null },
        .b = .{ .status = b.status, .body = b.body, .json = json.parse(arena, b.body) catch null },
        .walked = walked,
        .settled = settled,
    };
    for (report.scorers, report.tallies) |s, *t| {
        switch (try s.score(arena, &ex)) {
            .skip => continue,
            .pass => t.passed += 1,
            .fail => |f| {
                t.failed += 1;
                try t.offer(gpa, keep, .{ .line = line.number, .severity = f.severity, .detail = f.detail, .a_status = a.status, .b_status = b.status, .a_body = a.body, .b_body = b.body });
            },
            .cells => |cells| {
                t.passed += cells.passed;
                t.failed += cells.failed;
                t.applied += cells.passed + cells.failed;
                for (cells.classified.keys(), cells.classified.values()) |cause, count| {
                    t.applied += count;
                    try t.classify(gpa, cause, count);
                }
                if (cells.failed != 0) try t.offer(gpa, keep, .{ .line = line.number, .severity = cells.severity, .detail = cells.detail, .a_status = a.status, .b_status = b.status, .a_body = a.body, .b_body = b.body });
                continue;
            },
            .classified => |cause| {
                try t.classify(gpa, cause, 1);
            },
        }
        t.applied += 1;
    }
}

const Shared = struct {
    gpa: Allocator,
    opts: Options,
    lines: []const Line,
    next: std.atomic.Value(usize) = .init(0),
    scorers: []const Scorer,
};

const Worker = struct {
    shared: *Shared,
    report: Report,
    err: ?anyerror = null,

    fn run(self: *Worker) void {
        self.loop() catch |e| {
            self.err = e;
        };
    }

    fn loop(self: *Worker) !void {
        const gpa = self.shared.gpa;
        var a = try Client.init(self.shared.opts.a, self.shared.opts.timeout_ms);
        defer a.deinit(gpa);
        var b = try Client.init(self.shared.opts.b, self.shared.opts.timeout_ms);
        defer b.deinit(gpa);
        // The answers of the other two stay in their buffers.
        var again: [2]Client = .{ try .init(self.shared.opts.a, self.shared.opts.timeout_ms), try .init(self.shared.opts.b, self.shared.opts.timeout_ms) };
        defer for (&again) |*client| client.deinit(gpa);
        var routers: [2]Client = .{ try .init(self.shared.opts.a, self.shared.opts.timeout_ms), try .init(self.shared.opts.b, self.shared.opts.timeout_ms) };
        defer for (&routers) |*client| client.deinit(gpa);
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        while (true) {
            const i = self.shared.next.fetchAdd(1, .monotonic);
            if (i >= self.shared.lines.len) return;
            const line = self.shared.lines[i];
            self.report.requests += 1;
            _ = arena_state.reset(.retain_capacity);
            const ra = a.exchange(gpa, line) catch {
                self.transport(line);
                continue;
            };
            const rb = b.exchange(gpa, line) catch {
                self.transport(line);
                continue;
            };
            const arena = arena_state.allocator();
            const walked = if (self.shared.opts.costs == .no or ra.status != 200) null else walk(gpa, arena, .{ &again[0], &again[1] }, self.shared.opts.costs == .both, line, .{ ra, rb }) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    self.transport(line);
                    continue;
                },
            };
            const settled = if (self.shared.opts.costs == .no) null else settle(gpa, arena, .{ &routers[0], &routers[1] }, .{ &again[0], &again[1] }, self.shared.opts.costs == .both, line, .{ ra, rb }) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    self.transport(line);
                    continue;
                },
            };
            try scorePair(gpa, arena, &self.report, self.shared.opts.worst, line, ra, rb, walked, settled);
        }
    }

    fn transport(self: *Worker, line: Line) void {
        self.report.transport_errors += 1;
        if (self.report.first_transport_error == null or line.number < self.report.first_transport_error.?)
            self.report.first_transport_error = line.number;
    }
};

pub fn run(gpa: Allocator, opts: Options, lines: []const Line, scorers: []const Scorer) !Report {
    var shared: Shared = .{ .gpa = gpa, .opts = opts, .lines = lines, .scorers = scorers };
    const n = @max(1, @min(opts.threads, lines.len));
    const workers = try gpa.alloc(Worker, n);
    defer gpa.free(workers);
    var started: usize = 0;
    defer for (workers[0..started]) |*w| w.report.deinit(gpa);
    const threads = try gpa.alloc(std.Thread, n);
    defer gpa.free(threads);

    const timer = io.Timer.start();
    for (workers, threads) |*w, *t| {
        w.* = .{ .shared = &shared, .report = try Report.init(gpa, scorers) };
        started += 1;
        t.* = try std.Thread.spawn(.{}, Worker.run, .{w});
    }
    for (threads) |t| t.join();

    var total = try Report.init(gpa, scorers);
    errdefer total.deinit(gpa);
    for (workers) |*w| {
        if (w.err) |e| return e;
        total.requests += w.report.requests;
        total.transport_errors += w.report.transport_errors;
        if (w.report.first_transport_error) |l| {
            if (total.first_transport_error == null or l < total.first_transport_error.?) total.first_transport_error = l;
        }
        for (total.tallies, w.report.tallies) |*t, *o| try t.merge(gpa, opts.worst, o);
    }
    total.elapsed_ns = timer.read();
    return total;
}

// ---------------------------------------------------------------------------
// Output
// ---------------------------------------------------------------------------

pub const Meta = struct {
    a: []const u8,
    b: []const u8,
    corpus_path: []const u8,
    corpus_hash: u64,
    label: []const u8 = "",
};

pub fn writeSummary(gpa: Allocator, out: *std.ArrayList(u8), r: *const Report) !void {
    try out.print(gpa, "{d} requests in {d:.1}s, {d} transport errors\n", .{ r.requests, @as(f64, @floatFromInt(r.elapsed_ns)) / std.time.ns_per_s, r.transport_errors });
    try out.print(gpa, "{s:<16} {s:>4} {s:>9} {s:>9} {s:>9} {s:>9} {s:>9}  {s}\n", .{ "scorer", "gate", "applied", "passed", "failed", "rate", "needs", "" });
    for (r.scorers, r.tallies) |s, t| {
        var rate_buf: [16]u8 = undefined;
        var need_buf: [16]u8 = undefined;
        const rate = std.fmt.bufPrint(&rate_buf, "{d:.3}%", .{t.rate() * 100}) catch unreachable;
        const need = std.fmt.bufPrint(&need_buf, "{d:.1}%", .{s.min_rate * 100}) catch unreachable;
        const verdict = if (t.applied == 0) "n/a" else if (t.rate() >= s.min_rate) "ok" else "FAIL";
        try out.print(gpa, "{s:<16} {s:>4} {d:>9} {d:>9} {d:>9} {s:>9} {s:>9}  {s}\n", .{ s.name, s.gate, t.applied, t.passed, t.failed, rate, need, verdict });
        if (t.worst.items.len > 0 and t.rate() < 1) {
            const w = t.worst.items[0];
            try out.print(gpa, "    worst: line {d}: {s}\n", .{ w.line, w.detail });
        }
    }
    try out.print(gpa, "{s}\n", .{if (r.ok()) "PASS" else "FAIL"});
}

pub fn writeReport(gpa: Allocator, out: *std.ArrayList(u8), meta: Meta, r: *const Report) !void {
    var w = JsonWriter.init(gpa, out);
    w.setPrecision(6);
    try w.beginObject();
    try w.field("tool", "zr diff");
    try w.field("a", meta.a);
    try w.field("b", meta.b);
    try w.field("label", meta.label);
    try w.beginObjectField("corpus");
    try w.field("path", meta.corpus_path);
    var hash_buf: [16]u8 = undefined;
    try w.field("hash", std.fmt.bufPrint(&hash_buf, "{x:0>16}", .{meta.corpus_hash}) catch unreachable);
    try w.endObject();
    try w.field("requests", r.requests);
    try w.field("transport_errors", r.transport_errors);
    try w.field("elapsed_s", @as(f64, @floatFromInt(r.elapsed_ns)) / std.time.ns_per_s);
    try w.field("pass", r.ok());
    try w.beginArrayField("scorers");
    for (r.scorers, r.tallies) |s, t| {
        try w.beginObject();
        try w.field("name", s.name);
        try w.field("gate", s.gate);
        try w.field("min_rate", s.min_rate);
        try w.field("applied", t.applied);
        try w.field("passed", t.passed);
        try w.field("failed", t.failed);
        try w.field("rate", t.rate());
        try w.field("ok", t.rate() >= s.min_rate);
        try w.beginObjectField("classified");
        for (t.classified.keys(), t.classified.values()) |k, v| {
            try w.key(k);
            try w.uint(v);
        }
        try w.endObject();
        try w.beginArrayField("worst");
        for (t.worst.items) |o| {
            try w.beginObject();
            try w.field("line", @as(u64, o.line));
            try w.field("severity", if (std.math.isInf(o.severity)) 1e300 else o.severity);
            try w.field("detail", o.detail);
            try w.field("a_status", @as(u64, o.a_status));
            try w.field("b_status", @as(u64, o.b_status));
            try w.endObject();
        }
        try w.endArray();
        try w.endObject();
    }
    try w.endArray();
    try w.endObject();
}

/// Writes each scorer's worst offenders to `dir`: `<scorer>-<line>.tsv` (a
/// one-line corpus that reproduces it) and the two responses beside it.
pub fn writeWorst(gpa: Allocator, dir: []const u8, r: *const Report, lines: []const Line) !usize {
    var written: usize = 0;
    var path: std.ArrayList(u8) = .empty;
    defer path.deinit(gpa);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    for (r.scorers, r.tallies) |s, t| for (t.worst.items) |o| {
        const line = for (lines) |l| {
            if (l.number == o.line) break l;
        } else continue;
        body.clearRetainingCapacity();
        try body.print(gpa, "{s}\t{s}\n", .{ line.path, line.body });
        path.clearRetainingCapacity();
        try path.print(gpa, "{s}/{s}-{d}.tsv", .{ dir, s.name, o.line });
        try io.writeFile(path.items, body.items);
        path.clearRetainingCapacity();
        try path.print(gpa, "{s}/{s}-{d}.a.json", .{ dir, s.name, o.line });
        try io.writeFile(path.items, o.a_body);
        path.clearRetainingCapacity();
        try path.print(gpa, "{s}/{s}-{d}.b.json", .{ dir, s.name, o.line });
        try io.writeFile(path.items, o.b_body);
        written += 1;
    };
    return written;
}

// ---------------------------------------------------------------------------
// Command line
// ---------------------------------------------------------------------------

pub fn runCommand(gpa: Allocator, opts: Options, input_meta: Meta, endpoint: []const u8, out_path: ?[]const u8, worst_dir: ?[]const u8, json_output: bool) !bool {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var meta = input_meta;
    const text = try io.readFileAlloc(arena, meta.corpus_path, 4 << 30);
    meta.corpus_hash = std.hash.Wyhash.hash(0, text);
    const lines = try parseCorpus(arena, text, endpoint);

    io.installTerminationHandler();
    var report = try run(gpa, opts, lines, if (opts.costs != .no) &cost_scorers else &default_scorers);
    defer report.deinit(gpa);

    var out: std.ArrayList(u8) = .empty;
    try writeSummary(arena, &out, &report);
    if (report.first_transport_error) |l| try out.print(arena, "first transport error at line {d}\n", .{l});
    if (worst_dir) |dir| {
        const n = try writeWorst(gpa, dir, &report, lines);
        try out.print(arena, "wrote {d} worst cases to {s}\n", .{ n, dir });
    }
    if (!json_output) std.debug.print("{s}", .{out.items});
    if (out_path != null or json_output) {
        var file_bytes: std.ArrayList(u8) = .empty;
        try writeReport(arena, &file_bytes, meta, &report);
        try file_bytes.append(arena, '\n');
        if (out_path) |path| try io.writeFile(path, file_bytes.items);
        if (json_output) try io.writeStdout(file_bytes.items);
    }
    return report.ok();
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const http = @import("../server/http.zig");

fn scoreBodies(path: []const u8, request: []const u8, a_status: u16, a: []const u8, b_status: u16, b: []const u8) !Report {
    var report = try Report.init(testing.allocator, &default_scorers);
    errdefer report.deinit(testing.allocator);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try scorePair(testing.allocator, arena_state.allocator(), &report, 3, .{ .path = path, .body = request, .number = 7 }, .{ .status = a_status, .body = a }, .{ .status = b_status, .body = b }, null, null);
    return report;
}

fn tally(r: *const Report, name: []const u8) Tally {
    for (r.scorers, r.tallies) |s, t| if (std.mem.eql(u8, s.name, name)) return t;
    unreachable;
}

test "corpus lines keep their numbers" {
    const lines = try parseCorpus(testing.allocator, "# c\n/height\t{\"range\":true}\n\n{\"costing\":\"auto\"}\n/status\n", "/route");
    defer testing.allocator.free(lines);
    try testing.expectEqual(@as(usize, 3), lines.len);
    try testing.expectEqualStrings("/height", lines[0].path);
    try testing.expectEqual(@as(usize, 2), lines[0].number);
    try testing.expectEqualStrings("/route", lines[1].path);
    try testing.expectEqual(@as(usize, 4), lines[1].number);
    try testing.expectEqualStrings("", lines[2].body);
}

test "identical height responses pass every applicable gate" {
    const body = "{\"shape\":[{\"lat\":47.1,\"lon\":9.5}],\"height\":[512,null]}";
    var r = try scoreBodies("/height", "{}", 200, body, 200, body);
    defer r.deinit(testing.allocator);
    try testing.expect(r.ok());
    try testing.expectEqual(@as(u64, 1), tally(&r, "height-values").passed);
    try testing.expectEqual(@as(u64, 0), tally(&r, "route-shape").applied);
    try testing.expectEqual(@as(u64, 0), tally(&r, "errors").applied);
}

test "a changed height is caught with its size and place" {
    var r = try scoreBodies("/height", "{}", 200, "{\"height\":[512,513,514]}", 200, "{\"height\":[512,519,514.0]}");
    defer r.deinit(testing.allocator);
    try testing.expect(!r.ok());
    const t = tally(&r, "height-values");
    try testing.expectEqual(@as(u64, 1), t.failed);
    try testing.expectEqual(@as(f64, 6), t.worst.items[0].severity);
    try testing.expectEqualStrings("/height/1: differs by 6", t.worst.items[0].detail);
    try testing.expectEqual(@as(usize, 7), t.worst.items[0].line);
    // The schema still agrees: only the value moved.
    try testing.expectEqual(@as(u64, 1), tally(&r, "json-schema").passed);
}

test "a dropped key and a changed enum fail the schema gate" {
    var r = try scoreBodies("/route", "{}", 200, "{\"trip\":{\"units\":\"kilometers\",\"status\":0}}", 200, "{\"trip\":{\"units\":\"kilometers\"}}");
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("/trip/status: only in A", tally(&r, "json-schema").worst.items[0].detail);
    var r2 = try scoreBodies("/route", "{}", 200, "{\"trip\":{\"units\":\"kilometers\",\"name\":\"a\"}}", 200, "{\"trip\":{\"units\":\"miles\",\"name\":\"b\"}}");
    defer r2.deinit(testing.allocator);
    try testing.expectEqualStrings("/trip/units: \"kilometers\" vs \"miles\"", tally(&r2, "json-schema").worst.items[0].detail);
    var r3 = try scoreBodies("/route", "{}", 200, "{\"x\":[1,\"s\"]}", 200, "{\"x\":[2,3]}");
    defer r3.deinit(testing.allocator);
    try testing.expectEqualStrings("/x/1: string vs number", tally(&r3, "json-schema").worst.items[0].detail);
}

test "a search that B had to repeat is no difference in the schema" {
    const warned = "{\"trip\":{\"warnings\":[{\"code\":401,\"text\":\"again\"}],\"status\":0}}";
    var again = try scoreBodies("/route", "{}", 200, "{\"trip\":{\"status\":0}}", 200, warned);
    defer again.deinit(testing.allocator);
    try testing.expectEqual(0, tally(&again, "json-schema").failed);
    try testing.expectEqual(1, tally(&again, "json-schema").classified.get("B had to search twice"));
    // Whatever else differs still counts, and so does another warning.
    var more = try scoreBodies("/route", "{}", 200, "{\"trip\":{}}", 200, warned);
    defer more.deinit(testing.allocator);
    try testing.expectEqualStrings("/trip/status: only in B", tally(&more, "json-schema").worst.items[0].detail);
    var other = try scoreBodies("/route", "{}", 200, "{\"trip\":{\"status\":0}}", 200, "{\"trip\":{\"warnings\":[{\"code\":401},{\"code\":208}],\"status\":0}}");
    defer other.deinit(testing.allocator);
    try testing.expectEqualStrings("/trip/warnings: only in B", tally(&other, "json-schema").worst.items[0].detail);
}

test "the gate for matrices counts cells" {
    // Within a second, within 1%, without a way on both sides, and too far apart.
    const ours = "{\"sources_to_targets\":[[{\"time\":10},{\"time\":1000}],[{\"time\":null},{\"time\":120}]]}";
    const theirs = "{\"sources_to_targets\":[[{\"time\":11},{\"time\":1009}],[{\"time\":null},{\"time\":100}]]}";
    var r = try scoreBodies("/sources_to_targets", "{}", 200, ours, 200, theirs);
    defer r.deinit(testing.allocator);
    const t = tally(&r, "matrix-times");
    try testing.expectEqual(4, t.applied);
    try testing.expectEqual(3, t.passed);
    try testing.expectEqual(1, t.failed);
    try testing.expect(!r.ok());
    try testing.expectEqualStrings("from 1 to 1: 120 vs 100 seconds", t.worst.items[0].detail);

    // Without the names of the fields, and with a way that only one finds.
    var short_form = try scoreBodies("/sources_to_targets", "{}", 200, "{\"sources_to_targets\":{\"durations\":[[7,null]]}}", 200, "{\"sources_to_targets\":{\"durations\":[[7,30]]}}");
    defer short_form.deinit(testing.allocator);
    const other = tally(&short_form, "matrix-times");
    try testing.expectEqual(1, other.passed);
    try testing.expectEqualStrings("from 0 to 1: only B finds a way", other.worst.items[0].detail);

    // Another size is no matter of cells.
    var smaller = try scoreBodies("/sources_to_targets", "{}", 200, "{\"sources_to_targets\":[[{\"time\":1}]]}", 200, "{\"sources_to_targets\":[]}");
    defer smaller.deinit(testing.allocator);
    try testing.expectEqual(1, tally(&smaller, "matrix-times").failed);
}

test "routes that begin and end on the same streets" {
    const around: [4]PointLL = .{ .init(0, 0), .init(1, 0), .init(2, 1), .init(3, 1) };
    const across: [5]PointLL = .{ .init(0, 0), .init(1, 0), .init(1, 5), .init(2, 1), .init(3, 1) };
    const other: [4]PointLL = .{ .init(0, 0), .init(1, 0), .init(3, 0), .init(3, 1) };
    try testing.expect(sameEnds(&around, &across));
    // The last point alone does not tell which street led there.
    try testing.expect(!sameEnds(&around, &other));
    try testing.expect(!sameEnds(&around, around[0..1]));
}

test "an end farther from its location costs more, up to a limit" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const place = try json.parse(arena_state.allocator(), "{\"lat\":0,\"lon\":0}");
    const near: PointLL = .init(0.0001, 0);
    const far: PointLL = .init(0.0002, 0);
    const a = PointLL.init(0, 0).distance(near);
    const b = PointLL.init(0, 0).distance(far);
    const more: Snapped = .between(place, near, far, 43200);
    try testing.expectApproxEqAbs(10 * (b * b - a * a), more.cost, 1e-6);
    try testing.expect(more.doubt > 60 and more.doubt < 70);
    try testing.expectEqual(-more.cost, Snapped.between(place, far, near, 43200).cost);
    try testing.expectEqual(Snapped{}, Snapped.between(place, far, far, 43200));
    // A kilometre more would be 10,000,000, but no location charges that.
    try testing.expectEqual(Snapped{ .cost = 7200 }, Snapped.between(place, near, .init(0.01, 0), 7200));
    try testing.expectEqual(Snapped{}, Snapped.between(try json.parse(arena_state.allocator(), "{\"lat\":0,\"lon\":0,\"rank_candidates\":false}"), near, far, 43200));
}

/// Two servers whose matrices differ. The latitude of a target tells what
/// their routes to it are.
const Matrices = struct {
    first: bool,

    const Way = struct { secs: f64, cost: f64, shape: []const u8 };

    fn handle(ctx: *anyopaque, _: *http.Ctx, req: *const http.Request, res: *http.Response) void {
        const self: *Matrices = @ptrCast(@alignCast(ctx));
        self.answer(req, res) catch {
            res.status = 500;
        };
    }

    fn answer(self: *Matrices, req: *const http.Request, res: *http.Response) !void {
        if (std.mem.eql(u8, req.path, matrix_path)) return res.body.print(res.gpa, "{{\"sources_to_targets\":[[{s}]]}}", .{
            if (self.first) "{\"time\":100},{\"time\":200},{\"time\":300},{\"time\":400},{\"time\":500},{\"time\":600}" else "{\"time\":100},{\"time\":250},{\"time\":350},{\"time\":450},{\"time\":550},{\"time\":650}",
        });
        // One place is matched to another street than its route ends at.
        if (std.mem.eql(u8, req.path, "/locate")) return res.body.print(res.gpa, "[{{\"edges\":[{{\"correlated_lat\":{d},\"correlated_lon\":1}}]}}]", .{
            @as(u8, if (std.mem.indexOf(u8, req.body, "\"lat\":1.51") != null) 3 else if (std.mem.indexOf(u8, req.body, "\"lat\":1.") != null) 2 else 1),
        });
        if (std.mem.eql(u8, req.path, "/trace_route")) return res.body.print(res.gpa, "{{\"trip\":{{\"summary\":{{\"cost\":600}}}}}}", .{});
        const at = std.mem.indexOf(u8, req.body, "\"lat\":1.").? + 8;
        const way: Way = switch (req.body[at]) {
            // B's route is that of A.
            '1' => .{ .secs = 200, .cost = 500, .shape = "one" },
            // B's costs more.
            '2' => if (self.first) .{ .secs = 300, .cost = 500, .shape = "one" } else .{ .secs = 350, .cost = 600, .shape = "two" },
            // B's costs less, and in the last case only since it ends elsewhere.
            '3', '5' => if (self.first) .{ .secs = if (req.body[at] == '3') 400 else 600, .cost = 700, .shape = "one" } else .{ .secs = 450, .cost = 600, .shape = "two" },
            // A's is another than in its matrix.
            else => .{ .secs = 550, .cost = 500, .shape = "one" },
        };
        const points: [3]PointLL = .{ .init(1, 1), if (std.mem.eql(u8, way.shape, "one")) .init(1.1, 1) else .init(1.2, 1), .init(1, 2) };
        const shape = try geo.polyline.encodeAlloc(res.gpa, .polyline, 6, &points);
        defer res.gpa.free(shape);
        try res.body.print(res.gpa, "{{\"trip\":{{\"summary\":{{\"cost\":{d},\"time\":{d},\"length\":1}},\"legs\":[{{\"summary\":{{\"cost\":{d},\"time\":{d},\"length\":1}},\"shape\":\"{s}\"}}]}}}}", .{ way.cost, way.secs, way.cost, way.secs, shape });
    }
};

test "routes settle the cells that differ" {
    var servers: [2]Matrices = .{ .{ .first = true }, .{ .first = false } };
    var a = http.Server.init(testing.allocator, .{ .address = .loopback_any_port, .threads = 2 }, .{ .context = &servers[0], .handle = Matrices.handle });
    try a.start();
    defer a.stop();
    var b = http.Server.init(testing.allocator, .{ .address = .loopback_any_port, .threads = 2 }, .{ .context = &servers[1], .handle = Matrices.handle });
    try b.start();
    defer b.stop();
    var buffers: [2][32]u8 = undefined;
    const host_a = try std.fmt.bufPrint(&buffers[0], "127.0.0.1:{d}", .{a.port});
    const host_b = try std.fmt.bufPrint(&buffers[1], "127.0.0.1:{d}", .{b.port});
    const body = "{\"costing\":\"auto\",\"sources\":[{\"lat\":2.5,\"lon\":1}],\"targets\":[{\"lat\":1.01,\"lon\":1},{\"lat\":1.11,\"lon\":1},{\"lat\":1.21,\"lon\":1},{\"lat\":1.31,\"lon\":1},{\"lat\":1.41,\"lon\":1},{\"lat\":1.51,\"lon\":1}]}";
    const lines = [_]Line{.{ .path = matrix_path, .body = body, .number = 1 }};
    for ([_]bool{ false, true }) |costs| {
        var report = try run(testing.allocator, .{ .a = try bench.parseTarget(host_a), .b = try bench.parseTarget(host_b), .costs = if (costs) .ours else .no }, &lines, &cost_scorers);
        defer report.deinit(testing.allocator);
        try testing.expectEqual(0, report.transport_errors);
        const t = tally(&report, "matrix-times");
        try testing.expectEqual(6, t.applied);
        try testing.expectEqual(1, t.passed);
        try testing.expectEqual(@as(u64, if (costs) 2 else 5), t.failed);
        try testing.expectEqual(@intFromBool(costs), t.classified.get(agrees) orelse 0);
        try testing.expectEqual(@intFromBool(costs), t.classified.get(cheaper) orelse 0);
        try testing.expectEqual(@intFromBool(costs), t.classified.get(other_streets) orelse 0);
        if (costs) try testing.expectEqualStrings("from 0 to 4: 500 vs 550 seconds, but A's route takes 550", t.worst.items[0].detail);
    }
}

test "error responses compare codes and statuses" {
    const e442 = "{\"error_code\":442,\"error\":\"No path could be found for input\",\"status_code\":400,\"status\":\"Bad Request\"}";
    var same = try scoreBodies("/route", "{}", 400, e442, 400, e442);
    defer same.deinit(testing.allocator);
    try testing.expect(same.ok());
    try testing.expectEqual(@as(u64, 1), tally(&same, "errors").passed);
    var other = try scoreBodies("/route", "{}", 400, e442, 400, "{\"error_code\":171,\"error\":\"No suitable edges near location\",\"status_code\":400,\"status\":\"Bad Request\"}");
    defer other.deinit(testing.allocator);
    try testing.expectEqualStrings("/error_code: 442 vs 171", tally(&other, "errors").worst.items[0].detail);
    var status = try scoreBodies("/route", "{}", 200, "{}", 400, e442);
    defer status.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 1), tally(&status, "status").failed);
}

fn routeBody(gpa: Allocator, pts: []const PointLL, length: f64, time: f64) ![]u8 {
    const shape = try geo.polyline.encodeAlloc(gpa, .polyline, 6, pts);
    defer gpa.free(shape);
    return std.fmt.allocPrint(gpa, "{{\"trip\":{{\"locations\":[{{}},{{}}],\"legs\":[{{\"shape\":\"{s}\"}}],\"summary\":{{\"length\":{d},\"time\":{d}}},\"units\":\"kilometers\"}}}}", .{ shape, length, time });
}

test "route gates: tolerances, leg counts and shape overlap" {
    const gpa = testing.allocator;
    const straight = [_]PointLL{ .init(9.50, 47.10), .init(9.51, 47.10), .init(9.52, 47.10) };
    // Same start and end, but a detour north through the middle.
    const detour = [_]PointLL{ .init(9.50, 47.10), .init(9.505, 47.11), .init(9.515, 47.11), .init(9.52, 47.10) };
    // The straight line drawn with different vertices: same geometry.
    const resampled = [_]PointLL{ .init(9.50, 47.10), .init(9.5033, 47.10), .init(9.512, 47.10), .init(9.52, 47.10) };
    const a = try routeBody(gpa, &straight, 1.517, 1200);
    defer gpa.free(a);
    const b = try routeBody(gpa, &resampled, 1.519, 1205);
    defer gpa.free(b);
    const c = try routeBody(gpa, &detour, 2.4, 1900);
    defer gpa.free(c);

    var same = try scoreBodies("/route", "{}", 200, a, 200, b);
    defer same.deinit(gpa);
    try testing.expect(same.ok());
    try testing.expectEqual(@as(u64, 1), tally(&same, "route-shape").passed);
    try testing.expectEqual(@as(u64, 1), tally(&same, "route-length").passed);

    var other = try scoreBodies("/route", "{}", 200, a, 200, c);
    defer other.deinit(gpa);
    try testing.expectEqual(@as(u64, 1), tally(&other, "route-shape").failed);
    try testing.expectEqual(@as(u64, 1), tally(&other, "route-length").failed);
    try testing.expectEqual(@as(u64, 1), tally(&other, "route-time").failed);
    try testing.expectEqual(@as(u64, 1), tally(&other, "route-legs").passed);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    // The detour leaves at the first point and rejoins at the last: only the
    // few metres around the shared ends count.
    const overlap = try shapeOverlap(arena_state.allocator(), &straight, &detour, overlap_tolerance_m);
    try testing.expect(overlap < 0.02);
    // Half the line shared: the straight line against its own first half.
    const half = try shapeOverlap(arena_state.allocator(), &straight, straight[0..2], overlap_tolerance_m);
    try testing.expect(half > 0.49 and half < 0.51);
    try testing.expectEqual(@as(f64, 1), try shapeOverlap(arena_state.allocator(), &straight, &resampled, overlap_tolerance_m));
}

test "maneuvers and instructions count where the way is the same" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const line = try geo.polyline.encodeAlloc(a, .polyline, 6, &.{ .init(9.5, 47.1), .init(9.51, 47.1) });
    const other = try geo.polyline.encodeAlloc(a, .polyline, 6, &.{ .init(9.5, 47.1), .init(9.51, 47.2) });
    const Case = struct { shape: []const u8, maneuvers: []const u8, types: [3]u64, text: [3]u64 };
    const start = "{\"type\":1,\"street_names\":[\"High Street\"],\"instruction\":\"Drive east.\"}";
    const asked = try std.fmt.allocPrint(a, "{{\"trip\":{{\"legs\":[{{\"shape\":{f},\"maneuvers\":[{s},{{\"type\":4,\"instruction\":\"Arrived.\"}}]}}]}}}}", .{ std.json.fmt(line, .{}), start });
    // Passed, failed and explained.
    for ([_]Case{
        .{ .shape = line, .maneuvers = start ++ ",{\"type\":4,\"instruction\":\"Arrived.\"}", .types = .{ 1, 0, 0 }, .text = .{ 1, 0, 0 } },
        .{ .shape = line, .maneuvers = start ++ ",{\"type\":4,\"instruction\":\"You are there.\"}", .types = .{ 1, 0, 0 }, .text = .{ 0, 1, 0 } },
        .{ .shape = line, .maneuvers = start ++ ",{\"type\":5,\"instruction\":\"Arrived.\"}", .types = .{ 0, 1, 0 }, .text = .{ 1, 0, 0 } },
        .{ .shape = line, .maneuvers = start, .types = .{ 0, 1, 0 }, .text = .{ 0, 1, 0 } },
        .{ .shape = other, .maneuvers = start, .types = .{ 0, 0, 1 }, .text = .{ 0, 0, 1 } },
    }) |case| {
        const found = try std.fmt.allocPrint(a, "{{\"trip\":{{\"legs\":[{{\"shape\":{f},\"maneuvers\":[{s}]}}]}}}}", .{ std.json.fmt(case.shape, .{}), case.maneuvers });
        var r = try scoreBodies("/route", "{}", 200, found, 200, asked);
        defer r.deinit(testing.allocator);
        for ([_][]const u8{ "maneuvers", "instructions" }, [_][3]u64{ case.types, case.text }) |name, wanted| {
            const t = tally(&r, name);
            try testing.expectEqual(wanted, .{ t.passed, t.failed, t.classified.get(another_way) orelse 0 });
        }
    }
}

test "the side of the street means nothing at the end of a leg without length" {
    const answer = "{{\"trip\":{{\"locations\":[{{\"type\":\"break\"}},{{\"type\":\"break\"}},{{\"type\":\"break\",\"side_of_street\":\"{s}\"}}],\"legs\":[{{\"summary\":{{\"length\":1.5}}}},{{\"summary\":{{\"length\":{s}}}}}]}}}}";
    inline for (.{ .{ "0.0", 0 }, .{ "0.4", 1 } }) |case| {
        var report = try Report.init(testing.allocator, &default_scorers);
        defer report.deinit(testing.allocator);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        try scorePair(testing.allocator, arena_state.allocator(), &report, 1, .{ .path = "/route", .body = "{}", .number = 1 }, .{
            .status = 200,
            .body = std.fmt.comptimePrint(answer, .{ "left", case[0] }),
        }, .{
            .status = 200,
            .body = std.fmt.comptimePrint(answer, .{ "right", case[0] }),
        }, null, null);
        try testing.expectEqual(case[1], tally(&report, "json-schema").failed);
        try testing.expectEqual(1 - case[1], tally(&report, "json-schema").classified.get("a route of no length goes either way") orelse 0);
    }
}

test "a route that only the other server misses is no failure once it charges the same" {
    const refused = "{\"error_code\":442,\"error\":\"No path could be found for input\",\"status_code\":400,\"status\":\"Bad Request\"}";
    for ([_]bool{ true, false }) |alike| {
        var report = try Report.init(testing.allocator, &cost_scorers);
        defer report.deinit(testing.allocator);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        try scorePair(testing.allocator, arena_state.allocator(), &report, 1, .{ .path = "/route", .body = "{}", .number = 1 }, .{
            .status = 200,
            .body = "{\"trip\":{\"summary\":{\"cost\":100}}}",
        }, .{ .status = 400, .body = refused }, .{ .alike = alike }, null);
        for ([_][]const u8{ "status", "errors" }) |name| {
            try testing.expectEqual(@intFromBool(!alike), tally(&report, name).failed);
            try testing.expectEqual(@intFromBool(alike), tally(&report, name).classified.get(missed) orelse 0);
        }
        // There is no second route to compare with.
        for ([_][]const u8{ "json-schema", "optimality", "cost-ratio" }) |name| try testing.expectEqual(0, tally(&report, name).failed + tally(&report, name).passed);
    }
}

test "a route that costs more than the other server's fails" {
    const Case = struct { ours: []const u8, theirs: []const u8, walked: ?Walked, optimal: [2]u64, equal: [2]u64, unknown: u64 = 0 };
    for ([_]Case{
        .{ .ours = "100", .theirs = "100.001", .walked = .{ .cost = 100.2 }, .optimal = .{ 1, 0 }, .equal = .{ 1, 0 } },
        // Rounding hides no more than a third of a second.
        .{ .ours = "100", .theirs = "99", .walked = .{ .cost = 99.72 }, .optimal = .{ 1, 0 }, .equal = .{ 0, 1 } },
        .{ .ours = "100", .theirs = "99", .walked = .{ .cost = 99.6 }, .optimal = .{ 0, 1 }, .equal = .{ 0, 1 } },
        .{ .ours = "20000", .theirs = "19999", .walked = .{ .cost = 19_997 }, .optimal = .{ 0, 1 }, .equal = .{ 1, 0 } },
        .{ .ours = "100", .theirs = "100", .walked = .{}, .optimal = .{ 0, 0 }, .equal = .{ 1, 0 }, .unknown = 1 },
        // An end that may be ten centimetres off.
        .{ .ours = "100", .theirs = "99", .walked = .{ .cost = 98, .doubt = 2 }, .optimal = .{ 1, 0 }, .equal = .{ 0, 1 } },
        // The same route is as good, even if B charges more for its ends.
        .{ .ours = "100", .theirs = "7300", .walked = .{ .same = true, .cost = 100 }, .optimal = .{ 1, 0 }, .equal = .{ 0, 0 } },
        .{ .ours = "100", .theirs = "99", .walked = .{ .same = true, .cost = 100 }, .optimal = .{ 1, 0 }, .equal = .{ 0, 1 } },
        // B answers less than it charges for the same streets.
        .{ .ours = "100", .theirs = "99", .walked = .{ .same = true, .cost = 100, .alike = true }, .optimal = .{ 1, 0 }, .equal = .{ 0, 0 } },
        .{ .ours = "100", .theirs = "90", .walked = null, .optimal = .{ 0, 0 }, .equal = .{ 0, 0 } },
    }) |case| {
        var report = try Report.init(testing.allocator, &cost_scorers);
        defer report.deinit(testing.allocator);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const form = "{{\"trip\":{{\"summary\":{{\"cost\":{s}}}}}}}";
        try scorePair(testing.allocator, arena, &report, 1, .{ .path = "/route", .body = "{}", .number = 1 }, .{
            .status = 200,
            .body = try std.fmt.allocPrint(arena, form, .{case.ours}),
        }, .{ .status = 200, .body = try std.fmt.allocPrint(arena, form, .{case.theirs}) }, case.walked, null);
        const optimality = tally(&report, "optimality");
        const ratio = tally(&report, "cost-ratio");
        try testing.expectEqual(case.optimal, [2]u64{ optimality.passed, optimality.failed });
        try testing.expectEqual(case.equal, [2]u64{ ratio.passed, ratio.failed });
        try testing.expectEqual(case.unknown, optimality.classified.get("A has no such way") orelse 0);
    }
}

test "worst offenders keep the largest severities in order" {
    var t: Tally = .{};
    defer t.deinit(testing.allocator);
    for ([_]f64{ 3, 9, 1, 9, 5 }, 0..) |sev, i| try t.offer(testing.allocator, 3, .{ .line = i + 1, .severity = sev, .detail = "d", .a_status = 200, .b_status = 200, .a_body = "a", .b_body = "b" });
    try testing.expectEqual(@as(usize, 3), t.worst.items.len);
    try testing.expectEqual(@as(usize, 2), t.worst.items[0].line);
    try testing.expectEqual(@as(usize, 4), t.worst.items[1].line);
    try testing.expectEqual(@as(usize, 5), t.worst.items[2].line);
}

/// Answers /height with a fixed body; with `perturb`, line 3's height differs.
const Fixture = struct {
    perturb: bool,
    fn handle(ctx: *anyopaque, _: *http.Ctx, req: *const http.Request, res: *http.Response) void {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        const third = std.mem.eql(u8, req.body, "{\"id\":3}");
        const h: u32 = if (self.perturb and third) 101 else 100;
        res.body.print(res.gpa, "{{\"height\":[{d}]}}", .{h}) catch {};
    }
};

test "two live servers: identical answers pass, a perturbed one is caught" {
    var fa: Fixture = .{ .perturb = false };
    var fb: Fixture = .{ .perturb = true };
    var sa = http.Server.init(testing.allocator, .{ .address = .loopback_any_port, .threads = 2 }, .{ .context = &fa, .handle = Fixture.handle });
    try sa.start();
    defer sa.stop();
    var sb = http.Server.init(testing.allocator, .{ .address = .loopback_any_port, .threads = 2 }, .{ .context = &fb, .handle = Fixture.handle });
    try sb.start();
    defer sb.stop();

    var buf_a: [32]u8 = undefined;
    var buf_b: [32]u8 = undefined;
    const host_a = try std.fmt.bufPrint(&buf_a, "127.0.0.1:{d}", .{sa.port});
    const host_b = try std.fmt.bufPrint(&buf_b, "127.0.0.1:{d}", .{sb.port});
    var corpus: std.ArrayList(u8) = .empty;
    defer corpus.deinit(testing.allocator);
    for (1..201) |id| try corpus.print(testing.allocator, "/height\t{{\"id\":{d}}}\n", .{id});
    const lines = try parseCorpus(testing.allocator, corpus.items, "/route");
    defer testing.allocator.free(lines);

    var self_report = try run(testing.allocator, .{ .a = try bench.parseTarget(host_a), .b = try bench.parseTarget(host_a), .threads = 3 }, lines, &default_scorers);
    defer self_report.deinit(testing.allocator);
    try testing.expect(self_report.ok());
    try testing.expectEqual(@as(u64, 200), self_report.requests);
    try testing.expectEqual(@as(u64, 200), tally(&self_report, "height-values").passed);

    var diff_report = try run(testing.allocator, .{ .a = try bench.parseTarget(host_a), .b = try bench.parseTarget(host_b), .threads = 3 }, lines, &default_scorers);
    defer diff_report.deinit(testing.allocator);
    try testing.expect(!diff_report.ok());
    const t = tally(&diff_report, "height-values");
    try testing.expectEqual(@as(u64, 1), t.failed);
    try testing.expectEqual(@as(usize, 3), t.worst.items[0].line);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try writeReport(testing.allocator, &out, .{ .a = host_a, .b = host_b, .corpus_path = "x", .corpus_hash = 1 }, &diff_report);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const parsed = try json.parse(arena_state.allocator(), out.items);
    try testing.expectEqual(false, json.get(bool, parsed, "/pass", true));
    try testing.expectEqual(@as(i64, 3), json.get(i64, parsed, "/scorers/3/worst/0/line", 0));
}
