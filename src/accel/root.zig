//! Acceleration: nested-dissection order, customizable hierarchy, potentials (new).

const std = @import("std");

pub const cache = @import("cache.zig");
pub const cch = @import("cch.zig");
pub const cells = @import("cells.zig");
pub const files = @import("files.zig");
pub const guide = @import("guide.zig");
pub const fading = @import("fading.zig");
pub const kept = @import("kept.zig");
pub const metric = @import("metric.zig");
pub const metric_file = @import("metric_file.zig");
pub const near = @import("near.zig");
pub const overlay = @import("overlay.zig");
pub const overlay_file = @import("overlay_file.zig");
pub const partition = @import("partition.zig");
pub const potential = @import("potential.zig");
pub const vias = @import("vias.zig");

test {
    _ = @import("cch_test.zig");
    _ = @import("metric_file_test.zig");
    _ = @import("metric_test.zig");
    _ = @import("partition_test.zig");
    _ = @import("potential_test.zig");
    _ = @import("vias_test.zig");
    std.testing.refAllDecls(@This());
}
