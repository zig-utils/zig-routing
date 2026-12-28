//! Looks on while a search runs. A search keeps a label for every edge that it
//! reaches, so it only has to tell which one it settles. Without a watcher
//! that is one branch per settled label, and all watchers share the compiled
//! searches of /route.
const search = @import("search.zig");
const centroid = @import("centroid.zig");

pub const Watch = union(enum) {
    meeting: *centroid.Finder,

    /// Return `error.Stopped` to end the search.
    pub noinline fn settle(self: Watch, labels: []const search.Label, cuts: []const search.Cut, index: u32) !void {
        switch (self) {
            .meeting => |finder| try finder.settle(labels[index], cuts),
        }
    }
};
