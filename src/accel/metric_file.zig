//! Compact metrics, their identity and the files that keep them.
const std = @import("std");
const io = @import("../infra/io.zig");
const graph = @import("../graph/root.zig");
const compiled = @import("../costing/compiled.zig");
const metric = @import("metric.zig");
pub const Key = compiled.MetricKey;

pub const version: u32 = 1;
const magic = [8]u8{ 'Z', 'R', 'M', 'E', 'T', 'R', 'I', 'C' };

/// A weight with a 4-bit exponent and a 12-bit mantissa, rounded down. Ticks
/// below 4096 are exact and every weight up to `greatest` keeps more than
/// 99.97% of its value. Greater ones shrink to it, about 37 hours on one arc.
pub const Small = u16;
pub const no_path: Small = std.math.maxInt(Small);
pub const greatest = unpack(no_path - 1);
/// The least share that a weight up to `greatest` keeps, and so any sum of
/// such weights.
pub const kept_share: f64 = 1 - 0x1p-12;

pub fn pack(weight: metric.Weight) Small {
    if (weight == metric.no_path) return no_path;
    if (weight >= greatest) return no_path - 1;
    if (weight < 1 << 12) return @intCast(weight);
    const shift: u5 = @intCast(19 - @as(u6, @clz(weight)));
    const mantissa: Small = @truncate((weight >> shift) & 0xfff);
    return (@as(Small, shift) + 1) << 12 | mantissa;
}

pub inline fn unpack(small: Small) metric.Weight {
    if (small < 1 << 12) return small;
    if (small == no_path) return metric.no_path;
    const mantissa: metric.Weight = small & 0xfff | 0x1000;
    return mantissa << @intCast((small >> 12) - 1);
}

/// What the potentials read.
pub const View = struct {
    up: []const Small,
    down: []const Small,
    topology_hash: u64,
    key: Key,
};

pub const Header = extern struct {
    tag: [8]u8 = magic,
    version: u32 = version,
    /// Of the cost arithmetic. Another version may price an edge lower.
    costing_abi: u32 = compiled.abi_version,
    key: Key,
    topology_hash: u64,
    /// Of both weight arrays.
    payload_hash: u64,
    arc_count: u32,
    reserved: [12]u8 = @splat(0),
};

comptime {
    std.debug.assert(@import("builtin").target.cpu.arch.endian() == .little);
    std.debug.assert(@sizeOf(Header) == 64 and @alignOf(Header) == 8);
    std.debug.assert(@offsetOf(Header, "tag") == 0 and @offsetOf(Header, "version") == 8);
    std.debug.assert(@offsetOf(Header, "costing_abi") == 12 and @offsetOf(Header, "key") == 16);
    std.debug.assert(@offsetOf(Header, "topology_hash") == 32 and @offsetOf(Header, "payload_hash") == 40);
    std.debug.assert(@offsetOf(Header, "arc_count") == 48 and @offsetOf(Header, "reserved") == 52);
}

/// A whole file image in memory, or a mapping of one.
pub const Stored = struct {
    bytes: []align(io.page_size) const u8,
    view: View,
    source: union(enum) { memory: std.mem.Allocator, mapping: io.Mapping },

    pub fn deinit(self: *Stored) void {
        switch (self.source) {
            .memory => |gpa| gpa.free(self.bytes),
            .mapping => |mapping| mapping.unmap(),
        }
        self.* = undefined;
    }

    /// Compress a customised metric once. The scratch weights can go after.
    pub fn compress(gpa: std.mem.Allocator, weights: *const metric.Metric, key: Key, deadline: io.Deadline) !Stored {
        const count = weights.up.len;
        const bytes = try gpa.alignedAlloc(u8, .fromByteUnits(io.page_size), @sizeOf(Header) + count * 2 * @sizeOf(Small));
        errdefer gpa.free(bytes);
        const small = std.mem.bytesAsSlice(Small, bytes[@sizeOf(Header)..]);
        for ([_][]const metric.Weight{ weights.up, weights.down }, 0..) |source, side| {
            for (source, small[side * count ..][0..count], 0..) |weight, *out, i| {
                if (i % 4096 == 0 and deadline.expired()) return error.DeadlineExceeded;
                out.* = pack(weight);
            }
        }
        const header: *Header = @ptrCast(bytes.ptr);
        header.* = .{
            .key = key,
            .topology_hash = weights.topology_hash,
            .payload_hash = try hash(bytes[@sizeOf(Header)..], deadline),
            .arc_count = @intCast(count),
        };
        return .{ .bytes = bytes, .view = try parse(bytes), .source = .{ .memory = gpa } };
    }

    /// Map a file, refusing one that belongs to another graph or costing.
    pub fn open(directory: io.Directory, key: Key, topology_hash: u64, deadline: io.Deadline) !Stored {
        const file = try directory.readFile(&filename(key));
        defer file.close();
        const mapping = try io.Mapping.mapFd(file, .read_only);
        errdefer mapping.unmap();
        const view = try parse(mapping.bytes);
        if (!std.mem.eql(u8, &view.key, &key)) return error.MetricKeyMismatch;
        if (view.topology_hash != topology_hash) return error.MetricMismatch;
        const header: *const Header = @ptrCast(mapping.bytes.ptr);
        if (try hash(mapping.bytes[@sizeOf(Header)..], deadline) != header.payload_hash) return error.MetricHashMismatch;
        return .{ .bytes = mapping.bytes, .view = view, .source = .{ .mapping = mapping } };
    }

    /// Publish the file whole, so a reader never sees half of it.
    pub fn save(self: *const Stored, directory: io.Directory) !void {
        const temporary = try directory.temporaryFile();
        defer temporary.file.close();
        errdefer directory.deleteFile(&temporary.name) catch {};
        try temporary.file.writeAll(self.bytes);
        try temporary.file.sync();
        try directory.replaceFile(&temporary.name, &filename(self.view.key));
        try directory.sync();
    }
};

pub const Filename = [43:0]u8;

pub fn filename(key: Key) Filename {
    var name: Filename = undefined;
    name[0..7].* = "metric-".*;
    name[7..39].* = std.fmt.bytesToHex(key, .lower);
    name[39..43].* = ".bin".*;
    name[name.len] = 0;
    return name;
}

pub fn parse(bytes: []align(io.page_size) const u8) !View {
    if (bytes.len < @sizeOf(Header)) return error.InvalidMetricHeader;
    const header: *const Header = @ptrCast(bytes.ptr);
    if (!std.mem.eql(u8, &header.tag, &magic) or header.version != version or
        !std.mem.allEqual(u8, &header.reserved, 0)) return error.InvalidMetricHeader;
    if (header.costing_abi != compiled.abi_version) return error.MetricCostingMismatch;
    const count: usize = header.arc_count;
    if (bytes.len != @sizeOf(Header) + count * 2 * @sizeOf(Small)) return error.InvalidMetricLength;
    return .{
        .up = try io.typedSlice(Small, bytes, @sizeOf(Header), count),
        .down = try io.typedSlice(Small, bytes, @sizeOf(Header) + count * @sizeOf(Small), count),
        .topology_hash = header.topology_hash,
        .key = header.key,
    };
}

fn hash(payload: []const u8, deadline: io.Deadline) !u64 {
    var state = std.hash.XxHash3.init(0);
    var rest = payload;
    while (rest.len != 0) {
        if (deadline.expired()) return error.DeadlineExceeded;
        const chunk = rest[0..@min(rest.len, 1024 * 1024)];
        io.updateFileHash(&state, chunk);
        rest = rest[chunk.len..];
    }
    return state.final();
}

/// Profile fields that only allow or forbid a step. They can make a route
/// dearer than its bound but never cheaper, so requests that differ in
/// nothing else share a metric.
const monotone = [_][]const u8{ "permission", "dimensions", "vehicle", "max_distance", "restriction_probability" };

/// The identity of everything a metric's weights depend on, apart from the
/// topology. Any other field of the profile counts, so a new one is safe.
pub fn keyOf(kernel: anytype, settings: @import("guide.zig").Settings) Key {
    var state = std.crypto.hash.Blake3.init(.{});
    state.update(&kernel.tables.metric_key);
    hashValue(&state, settings);
    hashValue(&state, kernel.profile.permission.flow);
    if (@hasField(@TypeOf(kernel), "traffic")) {
        const forecasts: u64 = if (kernel.traffic.forecasts) |view| view.payload_hash else 0;
        hashValue(&state, forecasts);
    }
    inline for (@typeInfo(@TypeOf(kernel.profile.*)).@"struct".field_names) |name| {
        const counts = comptime for (monotone) |other| {
            if (std.mem.eql(u8, name, other)) break false;
        } else true;
        if (counts) hashValue(&state, @field(kernel.profile, name));
    }
    var key: Key = undefined;
    state.final(&key);
    return key;
}

fn hashValue(state: *std.crypto.hash.Blake3, value: anytype) void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .bool => state.update(&.{@intFromBool(value)}),
        .int => state.update(std.mem.asBytes(&value)),
        .float => {
            const plain: T = if (value == 0) 0 else value;
            state.update(std.mem.asBytes(&plain));
        },
        .@"enum" => hashValue(state, @as(u32, @intCast(@backingInt(value)))),
        .array => for (value) |item| hashValue(state, item),
        .@"struct" => |info| inline for (info.field_names) |name| hashValue(state, @field(value, name)),
        else => @compileError("a metric key cannot cover " ++ @typeName(T)),
    }
}
