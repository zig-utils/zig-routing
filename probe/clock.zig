const std = @import("std");
const metrics = @import("src/server/metrics.zig");
pub fn main() void {
    var record: metrics.Record = .{ .last_ns = 1 };
    const rounds = 50_000_000;
    record.mark(.wait);
    const began = record.last_ns;
    for (0..rounds) |i| record.mark(if (i & 1 == 0) .parse else .answer);
    std.debug.print("MARK {d:.1} ns\n", .{@as(f64, @floatFromInt(record.last_ns - began)) / rounds});
}
