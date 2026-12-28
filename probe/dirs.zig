const std = @import("std");
const c = std.c;
const old = struct {
    extern "c" fn opendir(path: [*:0]const u8) ?*c.DIR;
    extern "c" fn fdopendir(fd: c_int) ?*c.DIR;
};
const new = struct {
    extern "c" fn @"opendir$INODE64"(path: [*:0]const u8) ?*c.DIR;
    extern "c" fn @"fdopendir$INODE64"(fd: c_int) ?*c.DIR;
};
fn count(name: []const u8, stream: ?*c.DIR) void {
    const dir = stream orelse {
        std.debug.print("RESULT {s}: null\n", .{name});
        return;
    };
    defer _ = c.closedir(dir);
    var n: usize = 0;
    while (c.readdir(dir)) |entry| : (n += 1) {
        if (n < 6) std.debug.print("  {s}: type {d} reclen {d} name '{s}'\n", .{ name, entry.type, entry.reclen, std.mem.sliceTo(&entry.name, 0) });
    }
    std.debug.print("RESULT {s}: {d} entries\n", .{ name, n });
}
fn openDot(at: c_int) c_int {
    return c.openat(at, ".", .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true, .NOFOLLOW = true });
}
pub fn main() void {
    const root = c.open("sample", .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true });
    count("opendir", old.opendir("sample"));
    count("fdopendir", old.fdopendir(openDot(root)));
    count("opendir$INODE64", new.@"opendir$INODE64"("sample"));
    count("fdopendir$INODE64", new.@"fdopendir$INODE64"(openDot(root)));
}
