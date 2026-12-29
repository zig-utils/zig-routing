// Ported from src/baldr/connectivity_map.cc and src/midgard/tiles.cc (Valhalla 3.9.3).
//! Blocks of adjoining quarter-degree tiles that hold streets. Valhalla
//! reports places in different blocks as unconnected regions, and places that
//! no street connects within one block as a route that was not found.
const std = @import("std");
const io = @import("../infra/io.zig");
const FixedLL = @import("../geo/point.zig").FixedLL;
const Allocator = std.mem.Allocator;

const columns: u32 = 1440;
const rows: u32 = 720;
const cell_units: i64 = 2_500_000;
const Cells = [columns * rows]u32;
const empty = std.math.maxInt(u32);

/// Neighbours that no road or ferry connects: the Darien Gap.
const gaps = [_][2]u32{
    .{ 563449, 563450 },
    .{ 563450, 563451 },
    .{ 563451, 564891 },
    .{ 564891, 564892 },
    .{ 566331, 566332 },
};

/// Finds the blocks of one graph on first use and keeps them. Only requests
/// that failed ask for them. Safe to share between threads.
pub const Blocks = struct {
    gpa: Allocator,
    cells: std.atomic.Value(?*const Cells) = .init(null),

    pub fn deinit(self: *Blocks) void {
        if (self.cells.raw) |cells| self.gpa.destroy(cells);
        self.* = undefined;
    }

    pub fn of(self: *Blocks, coordinates: []const FixedLL, deadline: io.Deadline) !Lookup {
        if (self.cells.load(.acquire)) |cells| return .{ .cells = cells };
        const cells = try self.gpa.create(Cells);
        errdefer self.gpa.destroy(cells);
        try colour(cells, coordinates, deadline);
        // Another request may have been faster.
        if (self.cells.cmpxchgStrong(null, cells, .acq_rel, .acquire)) |first| {
            self.gpa.destroy(cells);
            return .{ .cells = first.? };
        }
        return .{ .cells = cells };
    }
};

pub const Lookup = struct {
    cells: *const Cells,

    /// The block around a point, or null when its tile holds no street.
    pub fn at(self: Lookup, point: FixedLL) ?u32 {
        const block = self.cells[cellOf(point)];
        return if (block == empty) null else block;
    }
};

fn cellOf(point: FixedLL) u32 {
    const column: u32 = @intCast(@divFloor(@as(i64, point.lng) + 1_800_000_000, cell_units));
    const row: u32 = @intCast(@divFloor(@as(i64, point.lat) + 900_000_000, cell_units));
    return @min(row, rows - 1) * columns + @min(column, columns - 1);
}

/// Name every tile that holds a point after the first tile of its block.
fn colour(cells: *Cells, coordinates: []const FixedLL, deadline: io.Deadline) !void {
    @memset(cells, empty);
    for (coordinates, 0..) |point, i| {
        if (i % 0x10000 == 0 and deadline.expired()) return error.DeadlineExceeded;
        if (!point.inRange()) return error.InvalidCoordinate;
        const cell = cellOf(point);
        cells[cell] = cell;
    }
    // Every tile names one that comes no later, so the last pass can go up.
    for (0..rows) |row| {
        if (deadline.expired()) return error.DeadlineExceeded;
        for (0..columns) |column| {
            const cell: u32 = @intCast(row * columns + column);
            if (cells[cell] == empty) continue;
            join(cells, cell, if (column == 0) cell + columns - 1 else cell - 1);
            if (row > 0) join(cells, cell, cell - columns);
        }
    }
    for (cells) |*cell| {
        if (cell.* != empty) cell.* = cells[cell.*];
    }
}

fn join(cells: *Cells, a: u32, b: u32) void {
    if (cells[b] == empty) return;
    for (gaps) |gap| {
        if (gap[0] == @min(a, b) and gap[1] == @max(a, b)) return;
    }
    const x = root(cells, a);
    const y = root(cells, b);
    cells[@max(x, y)] = @min(x, y);
}

fn root(cells: *Cells, start: u32) u32 {
    var cell = start;
    while (cells[cell] != cell) {
        cells[cell] = cells[cells[cell]];
        cell = cells[cell];
    }
    return cell;
}

fn degrees(lng: f64, lat: f64) FixedLL {
    return .{ .lng = @intFromFloat(lng * 1e7), .lat = @intFromFloat(lat * 1e7) };
}

fn centre(cell: u32) FixedLL {
    return degrees(@as(f64, @floatFromInt(cell % columns)) * 0.25 - 179.9, @as(f64, @floatFromInt(cell / columns)) * 0.25 - 89.9);
}

test "tiles that share a side are one block, also around the date line" {
    const t = std.testing;
    var blocks: Blocks = .{ .gpa = t.allocator };
    defer blocks.deinit();
    const points = [_]FixedLL{
        degrees(9.1, 47.1), degrees(9.3, 47.1), degrees(9.3, 47.3), // an L
        degrees(9.6, 47.6), // only a corner in common
        degrees(-180, 10.1),
        degrees(179.9, 10.1),
        degrees(180, 90),
        degrees(-180, -90),
    };
    const lookup = try blocks.of(&points, .none);
    try t.expectEqual(lookup.at(points[0]).?, lookup.at(points[1]).?);
    try t.expectEqual(lookup.at(points[0]).?, lookup.at(points[2]).?);
    try t.expect(lookup.at(points[3]).? != lookup.at(points[0]).?);
    try t.expectEqual(lookup.at(points[4]).?, lookup.at(points[5]).?);
    try t.expect(lookup.at(points[6]).? != lookup.at(points[7]).?);
    try t.expectEqual(null, lookup.at(degrees(0, 0)));
    // The second request gets the same answer without the points.
    try t.expectEqual(lookup.cells, (try blocks.of(&.{}, .none)).cells);
}

test "a winding row of tiles is one block" {
    const t = std.testing;
    var blocks: Blocks = .{ .gpa = t.allocator };
    defer blocks.deinit();
    var points: std.ArrayList(FixedLL) = .empty;
    defer points.deinit(t.allocator);
    // Up one column, over, down the next but one, and so on.
    for (0..9) |x| for (0..12) |y| {
        if (x % 2 == 0 or y == (if (x % 4 == 1) @as(usize, 11) else 0))
            try points.append(t.allocator, centre(@intCast((300 + y) * columns + 700 + x)));
    };
    const lookup = try blocks.of(points.items, .none);
    for (points.items) |point| try t.expectEqual(lookup.at(points.items[0]), lookup.at(point));
}

test "the Darien Gap divides the Americas" {
    const t = std.testing;
    var blocks: Blocks = .{ .gpa = t.allocator };
    defer blocks.deinit();
    const lookup = try blocks.of(&.{ centre(563449), centre(563450), centre(563448) }, .none);
    try t.expect(lookup.at(centre(563449)).? != lookup.at(centre(563450)).?);
    try t.expectEqual(lookup.at(centre(563449)).?, lookup.at(centre(563448)).?);
}
