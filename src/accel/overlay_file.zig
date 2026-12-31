//! Files of the borders of cells and of the tables between them. Mapped files
//! can leave memory when it is short, and nothing is priced again after a
//! restart.
//!
//! Both have a header of 64 bytes. The borders follow as plain arrays in the
//! order of `Cursor.topology`, and the tables as in `overlay.Tables`.
const std = @import("std");
const io = @import("../infra/io.zig");
const graph = @import("../graph/root.zig");
const compiled = @import("../costing/compiled.zig");
const core = @import("../search/search.zig");
const State = @import("../search/steps.zig").State;
const cells = @import("cells.zig");
const files = @import("files.zig");
const overlay = @import("overlay.zig");
const Key = compiled.MetricKey;

/// Raise this when cells are cut in another way, when tables get another
/// layout or when `overlay` prices in another way. The costing has a version
/// of its own.
pub const version: u32 = 3;
const max_levels = 16;

pub const BordersHeader = extern struct {
    const magic = [8]u8{ 'Z', 'R', 'B', 'O', 'R', 'D', 'E', 'R' };

    tag: [8]u8 = magic,
    version: u32 = version,
    level_count: u32,
    graph_hash: u64,
    /// Of all that follows.
    payload_hash: u64,
    node_count: u32,
    port_count: u32,
    reserved: [24]u8 = @splat(0),
};

/// The sizes of one level.
const Counts = extern struct { cells: u32, in: u32, out: u32, reserved: u32 = 0 };

pub const TablesHeader = extern struct {
    const magic = [8]u8{ 'Z', 'R', 'T', 'A', 'B', 'L', 'E', 'S' };

    tag: [8]u8 = magic,
    version: u32 = version,
    /// Of the cost arithmetic.
    costing_abi: u32 = compiled.abi_version,
    key: Key,
    graph_hash: u64,
    /// The payload hash of the borders that the tables belong to.
    borders_hash: u64,
    payload_hash: u64,
    price_count: u64,
};

comptime {
    std.debug.assert(@import("builtin").target.cpu.arch.endian() == .little);
    std.debug.assert(@sizeOf(BordersHeader) == 64 and @alignOf(BordersHeader) == 8);
    std.debug.assert(@offsetOf(BordersHeader, "tag") == 0 and @offsetOf(BordersHeader, "version") == 8);
    std.debug.assert(@offsetOf(BordersHeader, "level_count") == 12 and @offsetOf(BordersHeader, "graph_hash") == 16);
    std.debug.assert(@offsetOf(BordersHeader, "payload_hash") == 24 and @offsetOf(BordersHeader, "node_count") == 32);
    std.debug.assert(@offsetOf(BordersHeader, "port_count") == 36 and @offsetOf(BordersHeader, "reserved") == 40);
    std.debug.assert(@sizeOf(Counts) == 16 and @alignOf(Counts) == 4);
    std.debug.assert(@offsetOf(Counts, "cells") == 0 and @offsetOf(Counts, "in") == 4);
    std.debug.assert(@offsetOf(Counts, "out") == 8 and @offsetOf(Counts, "reserved") == 12);
    std.debug.assert(@sizeOf(State) == 8 and @alignOf(State) == 4);
    std.debug.assert(@offsetOf(State, "edge") == 0 and @offsetOf(State, "history") == 4);
    std.debug.assert(@sizeOf(TablesHeader) == 64 and @alignOf(TablesHeader) == 8);
    std.debug.assert(@offsetOf(TablesHeader, "tag") == 0 and @offsetOf(TablesHeader, "version") == 8);
    std.debug.assert(@offsetOf(TablesHeader, "costing_abi") == 12 and @offsetOf(TablesHeader, "key") == 16);
    std.debug.assert(@offsetOf(TablesHeader, "graph_hash") == 32 and @offsetOf(TablesHeader, "borders_hash") == 40);
    std.debug.assert(@offsetOf(TablesHeader, "payload_hash") == 48 and @offsetOf(TablesHeader, "price_count") == 56);
}

/// A graph has one set of borders, so its hash names their file.
pub fn bordersKey(graph_hash: u64) Key {
    var key: Key = @splat(0);
    std.mem.writeInt(u64, key[0..8], graph_hash, .big);
    return key;
}

pub const Borders = struct {
    topology: overlay.Topology,
    /// Names the borders in the files of their tables.
    hash: u64,
    mapping: io.Mapping,

    /// Map the borders of a graph. The lists of levels are put in `a`.
    pub fn open(a: std.mem.Allocator, directory: io.Directory, graph_hash: u64, deadline: io.Deadline) !Borders {
        const file = try directory.readFile(&files.filename(.borders, bordersKey(graph_hash)));
        defer file.close();
        const mapping = try io.Mapping.mapFd(file, .read_only);
        errdefer mapping.unmap();
        const header = try bordersHeader(mapping.bytes);
        if (header.graph_hash != graph_hash) return error.BordersMismatch;
        // It covers the counts too, so the arrays are what was written.
        if (try files.hash(mapping.bytes[@sizeOf(BordersHeader)..], deadline) != header.payload_hash) return error.BordersHashMismatch;
        return .{ .topology = try parseBorders(a, mapping.bytes), .hash = header.payload_hash, .mapping = mapping };
    }
};

fn bordersHeader(bytes: []align(io.page_size) const u8) !*const BordersHeader {
    if (bytes.len < @sizeOf(BordersHeader)) return error.InvalidBordersHeader;
    const header: *const BordersHeader = @ptrCast(bytes.ptr);
    if (!std.mem.eql(u8, &header.tag, &BordersHeader.magic) or !std.mem.allEqual(u8, &header.reserved, 0)) return error.InvalidBordersHeader;
    if (header.version != version) return error.OtherRelease;
    if (header.level_count == 0 or header.level_count > max_levels) return error.InvalidBordersHeader;
    return header;
}

const Cursor = struct {
    bytes: []align(io.page_size) const u8,
    at: usize,

    fn take(self: *Cursor, comptime T: type, count: usize) ![]const T {
        const items = try io.typedSlice(T, self.bytes, self.at, count);
        self.at += count * @sizeOf(T);
        return items;
    }

    fn topology(self: *Cursor, a: std.mem.Allocator, header: *const BordersHeader) !overlay.Topology {
        const counts = try self.take(Counts, header.level_count);
        const borders = try a.alloc(overlay.Borders, counts.len);
        const above = try a.alloc(cells.Level, counts.len - 1);
        const first_entry = try a.alloc([]const u64, counts.len);
        for (counts, first_entry) |count, *first| first.* = try self.take(u64, @as(usize, count.cells) + 1);
        const ports = try self.take(State, header.port_count);
        const enters = try self.take(u32, header.port_count);
        const leaves = try self.take(u32, header.port_count);
        const of_node = try self.take(u32, header.node_count);
        for (counts, first_entry, borders) |count, entries, *border| border.* = .{
            .first_in = try self.take(u32, @as(usize, count.cells) + 1),
            .in = try self.take(u32, count.in),
            .first_out = try self.take(u32, @as(usize, count.cells) + 1),
            .out = try self.take(u32, count.out),
            .first_entry = entries,
        };
        for (counts[0..above.len], counts[1..], above) |below, count, *level| level.* = .{
            .first = try self.take(u32, @as(usize, count.cells) + 1),
            .parent = try self.take(u32, below.cells),
        };
        return .{
            .partition = .{ .of_node = of_node, .lowest = counts[0].cells, .above = above },
            .ports = ports,
            .enters = enters,
            .leaves = leaves,
            .borders = borders,
        };
    }
};

/// Never reads past `bytes`. Only the payload hash vouches for the numbers in
/// the arrays.
pub fn parseBorders(a: std.mem.Allocator, bytes: []align(io.page_size) const u8) !overlay.Topology {
    var cursor: Cursor = .{ .bytes = bytes, .at = @sizeOf(BordersHeader) };
    const topology = try cursor.topology(a, try bordersHeader(bytes));
    if (cursor.at != bytes.len) return error.InvalidBordersLength;
    return topology;
}

/// Write the file that `Borders.open` maps. `a` holds a few small lists.
pub fn saveBorders(a: std.mem.Allocator, directory: io.Directory, topology: *const overlay.Topology, graph_hash: u64, deadline: io.Deadline) !void {
    const partition = &topology.partition;
    if (topology.borders.len > max_levels) return error.TooManyLevels;
    const counts = try a.alloc(Counts, topology.borders.len);
    for (topology.borders, counts, 0..) |*border, *count, level| count.* = .{
        .cells = @intCast(partition.count(level)),
        .in = @intCast(border.in.len),
        .out = @intCast(border.out.len),
    };
    var pieces: std.ArrayList([]const u8) = .empty;
    const header = try a.create(BordersHeader);
    try pieces.append(a, std.mem.asBytes(header));
    try pieces.append(a, std.mem.sliceAsBytes(counts));
    for (topology.borders) |*border| try pieces.append(a, std.mem.sliceAsBytes(border.first_entry));
    try pieces.append(a, std.mem.sliceAsBytes(topology.ports));
    for ([_][]const u32{ topology.enters, topology.leaves, partition.of_node }) |items| try pieces.append(a, std.mem.sliceAsBytes(items));
    for (topology.borders) |*border| {
        for ([_][]const u32{ border.first_in, border.in, border.first_out, border.out }) |items| try pieces.append(a, std.mem.sliceAsBytes(items));
    }
    for (partition.above) |level| {
        for ([_][]const u32{ level.first, level.parent }) |items| try pieces.append(a, std.mem.sliceAsBytes(items));
    }
    header.* = .{
        .level_count = @intCast(counts.len),
        .graph_hash = graph_hash,
        .payload_hash = try files.hashAll(pieces.items[1..], deadline),
        .node_count = @intCast(partition.of_node.len),
        .port_count = @intCast(topology.ports.len),
    };
    try files.write(directory, .{ .kind = .borders, .key = bordersKey(graph_hash) }, pieces.items);
}

fn tablesHeader(bytes: []align(io.page_size) const u8) !*const TablesHeader {
    if (bytes.len < @sizeOf(TablesHeader)) return error.InvalidTablesHeader;
    const header: *const TablesHeader = @ptrCast(bytes.ptr);
    if (!std.mem.eql(u8, &header.tag, &TablesHeader.magic)) return error.InvalidTablesHeader;
    if (header.version != version or header.costing_abi != compiled.abi_version) return error.OtherRelease;
    if ((bytes.len - @sizeOf(TablesHeader)) / @sizeOf(f32) != header.price_count or bytes.len % @sizeOf(f32) != 0) return error.InvalidTablesLength;
    return header;
}

/// Bytes of the file of any tables between these borders.
pub fn tablesBytes(topology: *const overlay.Topology) u64 {
    return @sizeOf(TablesHeader) + @as(u64, overlay.priceCount(topology)) * @sizeOf(f32);
}

/// Map the tables of a costing. Like the sections of a graph, their contents
/// are only checked by `files.inspect`, as reading them all would push other
/// pages out of memory.
pub fn openTables(directory: io.Directory, borders: *const Borders, graph_hash: u64, key: Key) !overlay.Tables {
    const file = try directory.readFile(&files.filename(.tables, key));
    defer file.close();
    const mapping = try io.Mapping.mapFd(file, .read_only);
    errdefer mapping.unmap();
    const header = try tablesHeader(mapping.bytes);
    if (!std.mem.eql(u8, &header.key, &key)) return error.TablesKeyMismatch;
    if (header.graph_hash != graph_hash or header.borders_hash != borders.hash or
        header.price_count != overlay.priceCount(&borders.topology)) return error.TablesMismatch;
    return .{ .prices = try io.typedSlice(f32, mapping.bytes, @sizeOf(TablesHeader), @intCast(header.price_count)), .source = .{ .mapping = mapping } };
}

/// Price tables in a file and publish it. The pages can leave memory while
/// others are still being priced.
pub fn createTables(gpa: std.mem.Allocator, directory: io.Directory, borders: *const Borders, view: *const graph.reader.View, kernel: anytype, graph_hash: u64, key: Key, threads: usize, control: core.Control) !void {
    const temporary = try directory.temporaryFile();
    defer temporary.file.close();
    errdefer directory.deleteFile(&temporary.name) catch {};
    try temporary.file.reserve(tablesBytes(&borders.topology));
    {
        const mapping = try io.Mapping.mapFd(temporary.file, .shared_writable);
        defer mapping.unmap();
        const count = overlay.priceCount(&borders.topology);
        const prices = try mapping.sliceMut(f32, @sizeOf(TablesHeader), count);
        try overlay.fill(gpa, &borders.topology, view, kernel, threads, prices, control);
        const header: *TablesHeader = @ptrCast(mapping.bytes.ptr);
        header.* = .{
            .key = key,
            .graph_hash = graph_hash,
            .borders_hash = borders.hash,
            .payload_hash = try files.hash(std.mem.sliceAsBytes(prices), control.deadline),
            .price_count = count,
        };
    }
    try files.publish(directory, .{ .kind = .tables, .key = key }, temporary.file, &temporary.name);
}

pub fn identifyBorders(bytes: []align(io.page_size) const u8) !files.Identity {
    const header = try bordersHeader(bytes);
    return .{ .key = bordersKey(header.graph_hash), .graph_hash = header.graph_hash, .payload_hash = header.payload_hash, .payload_at = @sizeOf(BordersHeader) };
}

pub fn identifyTables(bytes: []align(io.page_size) const u8) !files.Identity {
    const header = try tablesHeader(bytes);
    return .{ .key = header.key, .graph_hash = header.graph_hash, .payload_hash = header.payload_hash, .payload_at = @sizeOf(TablesHeader) };
}
