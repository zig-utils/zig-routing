//! How much of the least prices of one option set another one has to pay.
//!
//! A potential of one metric bounds the routes of another option set once it
//! is scaled by the least ratio between any two prices that go into them. The
//! ratio of two sums is never below the least ratio of their terms, so the
//! models compare their prices term by term.
const std = @import("std");

/// The least ratio seen so far.
pub const Least = struct {
    value: f64 = std.math.inf(f64),

    /// Where the known options charge `known`, the asked ones charge `asked`.
    /// What is free with the known options adds nothing to their bound.
    pub fn note(self: *Least, asked: f64, known: f64) void {
        if (known > 0) self.value = @min(self.value, @max(0, asked) / known);
    }
};

test "the least ratio skips what was free" {
    var least: Least = .{};
    least.note(3, 0);
    try std.testing.expectEqual(std.math.inf(f64), least.value);
    least.note(3, 2);
    least.note(1, 4);
    least.note(2, 2);
    try std.testing.expectEqual(0.25, least.value);
}
