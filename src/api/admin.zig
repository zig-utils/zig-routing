//! The operator's own listener: reload the graph and see which one is served.
//! It is separate from the public one, and off unless it is configured.
const std = @import("std");
const http = @import("../server/http.zig");
const json_writer = @import("json_writer.zig");
const service = @import("service.zig");
const Current = @import("dataset.zig").Current;
const Report = @import("dataset.zig").Report;

pub const Admin = struct {
    datasets: *Current,
    svc: *const service.Service,
    /// The pin of the one thread that this listener has.
    worker: usize,

    pub fn handler(self: *Admin) http.Handler {
        return .{ .context = self, .handle = handle };
    }

    fn handle(context: *anyopaque, _: *http.Ctx, req: *const http.Request, res: *http.Response) void {
        const self: *Admin = @ptrCast(@alignCast(context));
        self.answer(req, res) catch {
            res.status = 500;
            res.body.clearRetainingCapacity();
        };
    }

    fn answer(self: *Admin, req: *const http.Request, res: *http.Response) !void {
        const reload = std.mem.eql(u8, req.path, "/reload");
        if (!reload and !std.mem.eql(u8, req.path, "/status")) {
            res.status = 404;
            return;
        }
        if (req.method != @as(http.Method, if (reload) .POST else .GET)) {
            res.status = 405;
            return res.addHeader(if (reload) "Allow: POST" else "Allow: GET");
        }
        var report: Report = .{};
        const failure: ?anyerror = if (reload) if (self.datasets.reload(self.svc, &report)) |_| null else |err| err else null;
        if (failure) |err| res.status = switch (err) {
            error.ReloadInProgress, error.Cancelled => 503,
            else => 500,
        };

        // What is served now, whether or not the reload worked.
        const pinned = self.datasets.pin(self.worker);
        defer pinned.release();
        var writer = json_writer.Writer.init(res.gpa, &res.body);
        try writer.beginObject();
        if (failure) |err| {
            try writer.field("error", @as([]const u8, @errorName(err)));
            if (report.section) |section| try writer.field("section", section);
        }
        const uuid = std.fmt.bytesToHex(pinned.dataset.bundle.view.dataset_uuid, .lower);
        try writer.field("dataset", @as([]const u8, &uuid));
        try writer.field("tileset_last_modified", @as(u64, pinned.dataset.last_modified));
        try writer.field("reloads", self.datasets.reloads.load(.monotonic));
        try writer.endObject();
    }
};
