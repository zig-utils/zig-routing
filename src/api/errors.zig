//! Valhalla error and warning codes.
//!
//! Ported from src/exceptions.cc (Valhalla 3.9.3); the table itself is
//! generated into errors_table.zig. A request fails with a `Failure`
//! (code plus optional extra text appended as ": extra", as upstream's
//! valhalla_exception_t does).

const std = @import("std");
const table = @import("errors_table.zig");
const request = @import("request.zig");

pub const Entry = table.Entry;

pub const Failure = struct {
    code: u16,
    /// Appended to the message as ": extra" when not empty.
    extra: []const u8 = "",
    /// The format the request asked for, when it failed before it was parsed.
    format: enum { json, osrm, pbf } = .json,

    pub fn entry(self: Failure) Entry {
        return lookup(self.code);
    }
};

/// Upstream has no limit to the requests that wait.
const busy: Entry = .{ .code = 198, .message = "The service is busy, try again later", .http_code = 503, .osrm = "{\"code\":\"ServiceUnavailable\",\"message\":\"The service is busy, try again later.\"}", .statsd_key = "busy" };

/// Upstream searches with such costs, although driving to and fro would make
/// a route ever cheaper, so that no route is the best one.
pub const negative_cost: Failure = .{ .code = negative.code };
const negative: Entry = .{ .code = 197, .message = "The costing options make some roads cost less than nothing", .http_code = 400, .osrm = "{\"code\":\"InvalidOptions\",\"message\":\"The costing options make some roads cost less than nothing.\"}", .statsd_key = "negative_cost" };

/// Upstream returns a default-constructed exception for unknown codes;
/// we map those to a generic 500 so nothing is ever silently blank.
pub fn lookup(code: u16) Entry {
    for (table.errors) |e| if (e.code == code) return e;
    if (code == busy.code) return busy;
    if (code == negative.code) return negative;
    return .{ .code = code, .message = "Unknown error", .http_code = 500, .osrm = "{\"code\":\"InvalidUrl\",\"message\":\"Failed to serialize route.\"}", .statsd_key = "unknown" };
}

pub fn warningText(code: u16) ?[]const u8 {
    return switch (code) {
        302 => indoor_cutoff_text,
        303 => max_indoor_cutoff_text,
        else => description(code),
    };
}

fn description(code: u16) ?[]const u8 {
    for (table.warnings) |w| if (w.code == code) return w.description;
    return null;
}

// These end with the distance in metres that is used instead.
const indoor_cutoff_text = description(302).? ++ std.fmt.comptimePrint("{d}", .{request.indoor_cutoff});
const max_indoor_cutoff_text = description(303).? ++ std.fmt.comptimePrint("{d}", .{request.max_indoor_cutoff});

pub fn httpReason(code: u16) []const u8 {
    return switch (code) {
        200 => "OK",
        400 => "Bad Request",
        404 => "Not Found",
        405 => "Method Not Allowed",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        503 => "Service Unavailable",
        else => "Error",
    };
}

test "table is complete and lookups work" {
    try std.testing.expectEqual(@as(usize, 100), table.errors.len);
    try std.testing.expectEqual(@as(usize, 30), table.warnings.len);
    const e = lookup(100);
    try std.testing.expectEqualStrings("Failed to parse json request", e.message);
    try std.testing.expectEqual(@as(u16, 400), e.http_code);
    try std.testing.expectEqualStrings("jsonp has been deprecated, use CORS instead", warningText(104).?);
    try std.testing.expect(std.mem.endsWith(u8, warningText(302).?, " cutoff to 300"));
    try std.testing.expect(std.mem.endsWith(u8, warningText(303).?, " cutoff to 1000"));
    try std.testing.expectEqual(null, warningText(9999));
    try std.testing.expectEqual(@as(u16, 500), lookup(9999).http_code);
    try std.testing.expectEqual(@as(u16, 503), lookup(198).http_code);
    try std.testing.expectEqual(@as(u16, 400), negative_cost.entry().http_code);
    for (table.errors) |entry| try std.testing.expect(entry.code != busy.code and entry.code != negative.code);
    // Codes are unique.
    for (table.errors, 0..) |a, i| for (table.errors[i + 1 ..]) |b| try std.testing.expect(a.code != b.code);
}
