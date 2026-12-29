//! What the cache keeps on disk for a graph: metrics, the borders of its
//! cells and the tables between them. Each file is written under another name
//! and then renamed, so a reader never sees half of one.
const std = @import("std");
const io = @import("../infra/io.zig");
const metric_file = @import("metric_file.zig");
const overlay_file = @import("overlay_file.zig");
const Key = @import("../costing/compiled.zig").MetricKey;

pub const Kind = enum {
    metric,
    tables,
    borders,

    fn prefix(self: Kind) *const [7]u8 {
        return switch (self) {
            .metric => "metric-",
            .tables => "tables-",
            .borders => "border-",
        };
    }
};

const name_len = 43;
pub const Filename = [name_len:0]u8;

pub fn filename(kind: Kind, key: Key) Filename {
    var name: Filename = undefined;
    name[0..7].* = kind.prefix().*;
    name[7..39].* = std.fmt.bytesToHex(key, .lower);
    name[39..43].* = ".bin".*;
    name[name.len] = 0;
    return name;
}

pub const Id = struct {
    kind: Kind,
    key: Key,

    /// Read from the name of a file. Null for one that is not ours.
    pub fn ofName(name: []const u8) ?Id {
        if (name.len != name_len) return null;
        for (std.enums.values(Kind)) |kind| {
            if (!std.mem.startsWith(u8, name, kind.prefix())) continue;
            var key: Key = undefined;
            _ = std.fmt.hexToBytes(&key, name[7..39]) catch return null;
            // Uppercase digits are no name that `filename` writes.
            return if (std.mem.eql(u8, name, &filename(kind, key))) .{ .kind = kind, .key = key } else null;
        }
        return null;
    }

    pub fn eql(self: Id, other: Id) bool {
        return self.kind == other.kind and std.mem.eql(u8, &self.key, &other.key);
    }
};

pub const State = enum {
    usable,
    /// Written for another graph, such as an earlier build of the bundle.
    other_graph,
    /// Written by a release that prices roads or lays out files in another way.
    other_release,
    damaged,
};

pub const Entry = struct {
    id: Id,
    bytes: u64,
    state: State,

    fn before(_: void, a: Entry, b: Entry) bool {
        if (a.id.kind != b.id.kind) return @backingInt(a.id.kind) < @backingInt(b.id.kind);
        return std.mem.order(u8, &a.id.key, &b.id.key) == .lt;
    }
};

/// Whether a server on this graph would use a file. What follows the header
/// is only read when `payload` is set.
pub fn inspect(directory: io.Directory, id: Id, graph_hash: u64, payload: bool, deadline: io.Deadline) !Entry {
    const file = try directory.readFile(&filename(id.kind, id.key));
    defer file.close();
    var entry: Entry = .{ .id = id, .bytes = 0, .state = .damaged };
    const mapping = io.Mapping.mapFd(file, .read_only) catch return entry;
    defer mapping.unmap();
    entry.bytes = mapping.bytes.len;
    const identity = switch (id.kind) {
        .metric => metric_file.identify(mapping.bytes),
        .tables => overlay_file.identifyTables(mapping.bytes),
        .borders => overlay_file.identifyBorders(mapping.bytes),
    } catch |err| {
        if (err == error.OtherRelease) entry.state = .other_release;
        return entry;
    };
    if (!std.mem.eql(u8, &identity.key, &id.key)) return entry;
    if (payload and try hash(mapping.bytes[identity.payload_at..], deadline) != identity.payload_hash) return entry;
    entry.state = if (identity.graph_hash == graph_hash) .usable else .other_graph;
    return entry;
}

/// What a header says about its file.
pub const Identity = struct {
    key: Key,
    graph_hash: u64,
    payload_hash: u64,
    payload_at: usize,
};

/// All of these files in a directory, by kind and key.
pub fn list(a: std.mem.Allocator, directory: io.Directory, graph_hash: u64, payload: bool, deadline: io.Deadline) ![]Entry {
    var ids: std.ArrayList(Id) = .empty;
    defer ids.deinit(a);
    const Finder = struct {
        a: std.mem.Allocator,
        ids: *std.ArrayList(Id),

        fn visit(self: @This(), name: []const u8) !void {
            if (Id.ofName(name)) |id| try self.ids.append(self.a, id);
        }
    };
    try directory.eachFile(Finder{ .a = a, .ids = &ids }, Finder.visit);
    var entries: std.ArrayList(Entry) = .empty;
    errdefer entries.deinit(a);
    for (ids.items) |id| {
        // A running server may drop a file at any time.
        const entry = inspect(directory, id, graph_hash, payload, deadline) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        try entries.append(a, entry);
    }
    std.mem.sort(Entry, entries.items, {}, Entry.before);
    return entries.toOwnedSlice(a);
}

pub fn hash(payload: []const u8, deadline: io.Deadline) !u64 {
    return hashAll(&.{payload}, deadline);
}

/// Of several pieces as if they were one.
pub fn hashAll(pieces: []const []const u8, deadline: io.Deadline) !u64 {
    var state = std.hash.XxHash3.init(0);
    for (pieces) |piece| {
        var rest = piece;
        while (rest.len != 0) {
            if (deadline.expired()) return error.DeadlineExceeded;
            const chunk = rest[0..@min(rest.len, 1024 * 1024)];
            io.updateFileHash(&state, chunk);
            rest = rest[chunk.len..];
        }
    }
    return state.final();
}

/// Publish `pieces` as one whole file.
pub fn write(directory: io.Directory, id: Id, pieces: []const []const u8) !void {
    const temporary = try directory.temporaryFile();
    defer temporary.file.close();
    errdefer directory.deleteFile(&temporary.name) catch {};
    for (pieces) |piece| try temporary.file.writeAll(piece);
    try publish(directory, id, temporary.file, &temporary.name);
}

/// Give a finished temporary file its name.
pub fn publish(directory: io.Directory, id: Id, file: io.File, temporary: [:0]const u8) !void {
    try file.sync();
    try directory.replaceFile(temporary, &filename(id.kind, id.key));
    try directory.sync();
}

test "names of files lead back to what is in them" {
    const testing = std.testing;
    const key: Key = @splat(0xab);
    for (std.enums.values(Kind)) |kind| {
        const id: Id = .{ .kind = kind, .key = key };
        try testing.expect(Id.ofName(&filename(kind, key)).?.eql(id));
    }
    for ([_][]const u8{ "", "metric-", "metric-abababababababababababababababab.bim", "metric-ABABABABABABABABABABABABABABABAB.bin", "metric-ababababababababababababababab.bin", "others-abababababababababababababababab.bin" }) |name|
        try testing.expectEqual(null, Id.ofName(name));
}
