//! Vehicle positions and trip updates of GTFS-realtime, version 2. Written
//! from the public specification. Only the fields that say where a vehicle was
//! and when are named here; others are skipped.
const std = @import("std");
const proto = @import("protobuf");
const io = @import("../infra/io.zig");

pub const FeedMessage = proto.Message(&.{
    .{ .name = "header", .number = 1, .kind = .message, .presence = .optional, .message = FeedHeader },
    .{ .name = "entity", .number = 2, .kind = .message, .presence = .repeated, .message = FeedEntity },
});

pub const FeedHeader = proto.Message(&.{
    .{ .name = "gtfs_realtime_version", .number = 1, .kind = .string },
    .{ .name = "timestamp", .number = 3, .kind = .uint64 },
});

pub const FeedEntity = proto.Message(&.{
    .{ .name = "id", .number = 1, .kind = .string },
    .{ .name = "is_deleted", .number = 2, .kind = .bool },
    .{ .name = "trip_update", .number = 3, .kind = .message, .presence = .optional, .message = TripUpdate },
    .{ .name = "vehicle", .number = 4, .kind = .message, .presence = .optional, .message = VehiclePosition },
});

pub const TripUpdate = proto.Message(&.{
    .{ .name = "trip", .number = 1, .kind = .message, .presence = .optional, .message = TripDescriptor },
    .{ .name = "stop_time_update", .number = 2, .kind = .message, .presence = .repeated, .message = StopTimeUpdate },
});

pub const StopTimeUpdate = proto.Message(&.{
    .{ .name = "stop_sequence", .number = 1, .kind = .uint32 },
    .{ .name = "arrival", .number = 2, .kind = .message, .presence = .optional, .message = StopTimeEvent },
    .{ .name = "departure", .number = 3, .kind = .message, .presence = .optional, .message = StopTimeEvent },
    .{ .name = "stop_id", .number = 4, .kind = .string },
    .{ .name = "schedule_relationship", .number = 5, .kind = .int32 },
});

pub const StopTimeEvent = proto.Message(&.{
    .{ .name = "time", .number = 2, .kind = .int64 },
});

pub const VehiclePosition = proto.Message(&.{
    .{ .name = "trip", .number = 1, .kind = .message, .presence = .optional, .message = TripDescriptor },
    .{ .name = "position", .number = 2, .kind = .message, .presence = .optional, .message = Position },
    .{ .name = "timestamp", .number = 5, .kind = .uint64 },
    .{ .name = "vehicle", .number = 8, .kind = .message, .presence = .optional, .message = VehicleDescriptor },
});

pub const Position = proto.Message(&.{
    .{ .name = "latitude", .number = 1, .kind = .float },
    .{ .name = "longitude", .number = 2, .kind = .float },
});

pub const TripDescriptor = proto.Message(&.{
    .{ .name = "trip_id", .number = 1, .kind = .string },
    .{ .name = "start_time", .number = 2, .kind = .string },
    .{ .name = "start_date", .number = 3, .kind = .string },
});

pub const VehicleDescriptor = proto.Message(&.{
    .{ .name = "id", .number = 1, .kind = .string },
});

/// Where a vehicle was.
pub const Fix = struct {
    /// Of the vehicle, else of its trip.
    id: []const u8,
    lat: f64,
    lng: f64,
    time: u64,
};

/// A trip that left one stop and came to the next one.
pub const Hop = struct {
    trip: []const u8,
    sequence: u32,
    from: []const u8,
    left: u64,
    to: []const u8,
    came: u64,
};

pub const Counts = struct { entities: usize = 0, invalid: usize = 0 };

const canceled = 3;
const skipped = 1;
const no_data = 2;

/// Reads one message. The texts point into `body`, so it has to stay.
pub fn read(a: std.mem.Allocator, body: []const u8, fixes: *std.ArrayList(Fix), hops: *std.ArrayList(Hop), deadline: io.Deadline) !Counts {
    var counts: Counts = .{};
    const message = FeedMessage.decode(body, deadline) catch |err| return refused(err);
    const header = (message.get("header", deadline) catch |err| return refused(err)) orelse return error.InvalidFeed;
    const made = header.get("timestamp", deadline) catch |err| return refused(err);
    var entities = message.get("entity", deadline) catch |err| return refused(err);
    while (entities.next(deadline) catch |err| return refused(err)) |entity| {
        counts.entities += 1;
        const fine = readEntity(a, entity, made, fixes, hops, deadline) catch |err| switch (err) {
            error.OutOfMemory, error.DeadlineExceeded => return err,
            else => false,
        };
        counts.invalid += @intFromBool(!fine);
    }
    return counts;
}

fn refused(err: anyerror) error{ InvalidFeed, OutOfMemory, DeadlineExceeded } {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.DeadlineExceeded => error.DeadlineExceeded,
        else => error.InvalidFeed,
    };
}

fn readEntity(a: std.mem.Allocator, entity: FeedEntity.View, made: u64, fixes: *std.ArrayList(Fix), hops: *std.ArrayList(Hop), deadline: io.Deadline) !bool {
    if (try entity.get("is_deleted", deadline)) return true;
    if (try entity.get("vehicle", deadline)) |vehicle| {
        const position = (try vehicle.get("position", deadline)) orelse return true;
        const stamp = try vehicle.get("timestamp", deadline);
        const lat: f64 = try position.get("latitude", deadline);
        const lng: f64 = try position.get("longitude", deadline);
        const time = if (stamp != 0) stamp else made;
        // Vehicles that do not know where they are often say 0, 0.
        if (time == 0 or !(@abs(lat) <= 90 and @abs(lng) <= 180) or (lat == 0 and lng == 0)) return false;
        const id = try nameOf(vehicle, deadline) orelse try entity.get("id", deadline);
        if (id.len == 0) return false;
        try fixes.append(a, .{ .id = id, .lat = lat, .lng = lng, .time = time });
    }
    if (try entity.get("trip_update", deadline)) |update| {
        const trip = (try update.get("trip", deadline)) orelse return false;
        const id = try trip.get("trip_id", deadline);
        if (id.len == 0) return true;
        // The same trip runs every day.
        const name = try std.fmt.allocPrint(a, "{s} {s} {s}", .{ id, try trip.get("start_date", deadline), try trip.get("start_time", deadline) });
        var stops = try update.get("stop_time_update", deadline);
        var from: []const u8 = "";
        var left: u64 = 0;
        while (try stops.next(deadline)) |stop| {
            const relation = try stop.get("schedule_relationship", deadline);
            const here = try stop.get("stop_id", deadline);
            const came = try timeOf(try stop.get("arrival", deadline), deadline);
            const gone = try timeOf(try stop.get("departure", deadline), deadline);
            if (relation == skipped) continue;
            if (from.len != 0 and here.len != 0 and left != 0 and came > left and relation != no_data)
                try hops.append(a, .{ .trip = name, .sequence = try stop.get("stop_sequence", deadline), .from = from, .left = left, .to = here, .came = came });
            from = here;
            left = if (relation == no_data) 0 else gone;
        }
    }
    return true;
}

fn nameOf(vehicle: VehiclePosition.View, deadline: io.Deadline) !?[]const u8 {
    if (try vehicle.get("vehicle", deadline)) |own| {
        const id = try own.get("id", deadline);
        if (id.len != 0) return id;
    }
    if (try vehicle.get("trip", deadline)) |trip| {
        const id = try trip.get("trip_id", deadline);
        if (id.len != 0) return id;
    }
    return null;
}

fn timeOf(event: ?StopTimeEvent.View, deadline: io.Deadline) !u64 {
    const known = event orelse return 0;
    return std.math.cast(u64, try known.get("time", deadline)) orelse 0;
}

const testing = std.testing;

test "positions and the way between two stops" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buffer: [2048]u8 = undefined;
    const body = try FeedMessage.encode(&buffer, .{
        .header = .{ .gtfs_realtime_version = "2.0", .timestamp = 1000 },
        .entity = &.{
            .{ .id = "a", .vehicle = .{ .vehicle = .{ .id = "bus 1" }, .position = .{ .latitude = 52.5, .longitude = 5.25 }, .timestamp = 990 } },
            .{ .id = "b", .vehicle = .{ .trip = .{ .trip_id = "t7" }, .position = .{ .latitude = -33.5, .longitude = 151.25 } } },
            .{ .id = "c", .vehicle = .{ .position = .{ .latitude = 0, .longitude = 0 }, .timestamp = 990 } },
            .{ .id = "d", .is_deleted = true, .vehicle = .{ .position = .{ .latitude = 1, .longitude = 1 }, .timestamp = 990 } },
            .{ .id = "e", .trip_update = .{ .trip = .{ .trip_id = "t8", .start_date = "20261231" }, .stop_time_update = &.{
                .{ .stop_sequence = 1, .stop_id = "A", .departure = .{ .time = 700 } },
                .{ .stop_sequence = 2, .stop_id = "B", .arrival = .{ .time = 760 }, .departure = .{ .time = 780 } },
                .{ .stop_sequence = 3, .stop_id = "C", .schedule_relationship = skipped },
                .{ .stop_sequence = 4, .stop_id = "D", .arrival = .{ .time = 900 } },
                .{ .stop_sequence = 5, .stop_id = "E", .arrival = .{ .time = 950 } },
            } } },
        },
    }, io.Deadline.none);
    var fixes: std.ArrayList(Fix) = .empty;
    var hops: std.ArrayList(Hop) = .empty;
    const counts = try read(a, body, &fixes, &hops, .none);
    try testing.expectEqual(5, counts.entities);
    try testing.expectEqual(1, counts.invalid);
    try testing.expectEqual(2, fixes.items.len);
    try testing.expectEqualStrings("bus 1", fixes.items[0].id);
    try testing.expectEqual(52.5, fixes.items[0].lat);
    try testing.expectEqual(990, fixes.items[0].time);
    // Without a time of its own it is as old as the message.
    try testing.expectEqualStrings("t7", fixes.items[1].id);
    try testing.expectEqual(1000, fixes.items[1].time);
    // Nobody knows when the last one but one was left.
    try testing.expectEqual(2, hops.items.len);
    try testing.expectEqualStrings("t8 20261231 ", hops.items[0].trip);
    try testing.expectEqualStrings("B", hops.items[0].to);
    try testing.expectEqual(700, hops.items[0].left);
    try testing.expectEqualStrings("B", hops.items[1].from);
    try testing.expectEqualStrings("D", hops.items[1].to);
    try testing.expectEqual(900, hops.items[1].came);
    try testing.expectError(error.InvalidFeed, read(a, body[0 .. body.len - 1], &fixes, &hops, .none));
    try testing.expectError(error.InvalidFeed, read(a, "<html>", &fixes, &hops, .none));
}
