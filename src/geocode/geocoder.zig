//! One dataset for all requests of a server, forward and reverse.
const std = @import("std");
const io = @import("../infra/io.zig");
const autocomplete = @import("autocomplete.zig");
const bundle = @import("bundle.zig");
const query = @import("query.zig");
const reverse = @import("reverse.zig");
const Allocator = std.mem.Allocator;

pub const Geocoder = struct {
    typing: autocomplete.Engine,
    /// Reads the bundle that `typing` holds open.
    nearby: reverse.Engine,

    pub fn open(a: Allocator, path: []const u8, deadline: io.Deadline) !Geocoder {
        var typing = try autocomplete.Engine.open(a, path, deadline);
        errdefer typing.close();
        return .{ .typing = typing, .nearby = try reverse.Engine.over(a, typing.search.bundle, deadline) };
    }

    pub fn close(self: *Geocoder) void {
        self.nearby.release();
        self.typing.close();
        self.* = undefined;
    }

    pub fn data(self: *const Geocoder) bundle.Data {
        return self.typing.search.bundle.data;
    }

    /// The last word may be unfinished. Only a text that finds nothing this
    /// way may have a typing error or end with the name of a country.
    pub fn search(self: *const Geocoder, arena: Allocator, text: []const u8, filters: query.Filters, limit: usize, deadline: io.Deadline) ![]query.Result {
        const found = try self.typing.suggest(arena, .{ .text = text, .filters = filters, .limit = limit }, deadline);
        if (found.len != 0) return found;
        return self.typing.search.search(arena, .{ .text = .{ .free = text }, .filters = filters, .limit = limit }, deadline);
    }
};
