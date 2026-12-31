//! Looks on while a search runs. A search keeps a label for every edge that it
//! reaches, so it only has to tell which one it settles. Without a watcher
//! that is one branch per settled label, and all watchers share the compiled
//! searches of /route.
const search = @import("search.zig");
const centroid = @import("centroid.zig");
const park = @import("park.zig");
const record = @import("record.zig");
const share = @import("share.zig");

pub const Watch = union(enum) {
    meeting: *centroid.Finder,
    recording: *record.Recorder,
    walking: *park.Walks,
    renting: *share.Stations,

    pub noinline fn begin(self: Watch, direction: search.Direction) void {
        switch (self) {
            .meeting => {},
            .recording => |recorder| recorder.begin(direction),
            .walking => |walks| walks.begin(direction),
            .renting => |stations| stations.begin(direction),
        }
    }

    /// Return `error.Stopped` to end the search.
    pub noinline fn settle(self: Watch, labels: []const search.Label, cuts: []const search.Cut, index: u32) !void {
        switch (self) {
            .meeting => |finder| try finder.settle(labels[index], cuts),
            .recording => |recorder| try recorder.settle(labels, index),
            .walking => |walks| try walks.settle(labels, cuts, index),
            .renting => |stations| try stations.settle(labels, index),
        }
    }
};
