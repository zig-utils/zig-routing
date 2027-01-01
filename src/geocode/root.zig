//! Geocoding, reverse geocoding and search.

const std = @import("std");
pub const model = @import("model.zig");
pub const admin_geometry = @import("admin_geometry.zig");
pub const bundle = @import("bundle.zig");
pub const extract = @import("extract.zig");
pub const house_number = @import("house_number.zig");
pub const interpolation = @import("interpolation.zig");
pub const postcode = @import("postcode.zig");
pub const address_format = @import("address_format.zig");
pub const unicode = @import("unicode.zig");
pub const analyze = @import("analyze.zig");
pub const index = @import("index.zig");
pub const index_build = @import("index_build.zig");
pub const query = @import("query.zig");
pub const autocomplete = @import("autocomplete.zig");
pub const reverse = @import("reverse.zig");
pub const place = @import("place.zig");
pub const objects = @import("objects.zig");
pub const Geocoder = @import("geocoder.zig").Geocoder;

test {
    std.testing.refAllDecls(@This());
    _ = @import("tags.zig");
    _ = @import("settlements.zig");
    _ = @import("index_postings.zig");
    _ = @import("query_edit.zig");
    _ = @import("query_retrieve.zig");
    _ = @import("zones.zig");
}
