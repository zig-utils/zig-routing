//! Write include/zig_routing.h from src/capi.zig, or check that it is what
//! the library exports.
//!
//! Reads the source by lines, as `zig fmt` leaves them: opaque and extern
//! structs, enums, and exported functions that fit on one line. A type that
//! it does not know is an error.
const std = @import("std");
const io = @import("io");
const Allocator = std.mem.Allocator;
const Lines = std.mem.SplitIterator(u8, .scalar);

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.skip();
    const source = args.next() orelse return error.MissingSource;
    const header = args.next() orelse return error.MissingHeader;
    const write = if (args.next()) |flag| std.mem.eql(u8, flag, "--write") else false;
    const text = try render(a, try io.readFileAlloc(a, source, 1 << 20));
    if (write) {
        try io.writeFile(header, text);
        return 0;
    }
    if (std.mem.eql(u8, text, try io.readFileAlloc(a, header, 1 << 20))) return 0;
    std.debug.print("include/zig_routing.h is not what src/capi.zig exports. Run `zig build c-header`.\n", .{});
    return 1;
}

fn render(a: Allocator, source: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a,
        \\/* The C interface of zig-routing. Written by `zig build c-header`. */
        \\#ifndef ZIG_ROUTING_H
        \\#define ZIG_ROUTING_H
        \\
        \\#include <stddef.h>
        \\#include <stdint.h>
        \\
        \\#ifdef __cplusplus
        \\extern "C" {
        \\#endif
        \\
    );
    var notes: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "///")) {
            try notes.append(a, std.mem.trim(u8, line[3..], " "));
            continue;
        }
        defer notes.clearRetainingCapacity();
        if (after(line, "pub const ")) |rest| {
            const equals = std.mem.indexOf(u8, rest, " = ") orelse continue;
            const name = rest[0..equals];
            const value = rest[equals + 3 ..];
            if (std.mem.eql(u8, name, "abi_version")) {
                try comment(a, &out, notes.items, "");
                try out.print(a, "#define ZR_ABI_VERSION {s}\n", .{std.mem.trimEnd(u8, value, ";")});
            } else if (std.mem.eql(u8, value, "struct {")) {
                try comment(a, &out, notes.items, "");
                try out.print(a, "typedef struct zr_{s} zr_{s};\n", .{ try lower(a, name), try lower(a, name) });
            } else if (std.mem.eql(u8, value, "extern struct {")) {
                try comment(a, &out, notes.items, "");
                try fields(a, &out, name, &lines);
            } else if (std.mem.eql(u8, value, "enum(c_int) {")) {
                try comment(a, &out, notes.items, "");
                try choices(a, &out, name, &lines);
            }
        } else if (after(line, "pub export fn ")) |rest| {
            try comment(a, &out, notes.items, "");
            try function(a, &out, rest);
        }
    }
    try out.appendSlice(a,
        \\
        \\#ifdef __cplusplus
        \\}
        \\#endif
        \\
        \\#endif
        \\
    );
    return out.items;
}

fn after(line: []const u8, prefix: []const u8) ?[]const u8 {
    return if (std.mem.startsWith(u8, line, prefix)) line[prefix.len..] else null;
}

fn comment(a: Allocator, out: *std.ArrayList(u8), notes: []const []const u8, indent: []const u8) !void {
    if (indent.len == 0) try out.append(a, '\n');
    for (notes, 0..) |note, i| {
        try out.print(a, "{s}{s}{s}{s}\n", .{ indent, if (i == 0) "/** " else " * ", note, if (i + 1 == notes.len) " */" else "" });
    }
}

fn fields(a: Allocator, out: *std.ArrayList(u8), name: []const u8, lines: *Lines) !void {
    const own = try lower(a, name);
    try out.print(a, "typedef struct zr_{s} {{\n", .{own});
    var notes: std.ArrayList([]const u8) = .empty;
    while (lines.next()) |raw| {
        if (std.mem.eql(u8, raw, "};")) break;
        const line = std.mem.trim(u8, raw, " ");
        if (after(line, "///")) |note| {
            try notes.append(a, std.mem.trim(u8, note, " "));
            continue;
        }
        const colon = std.mem.indexOf(u8, line, ": ") orelse return error.UnknownField;
        const end = std.mem.indexOf(u8, line, " = ") orelse std.mem.trimEnd(u8, line, ",").len;
        try comment(a, out, notes.items, "    ");
        notes.clearRetainingCapacity();
        try out.print(a, "    {s}{s};\n", .{ try typed(a, line[colon + 2 .. end]), line[0..colon] });
    }
    try out.print(a, "}} zr_{s};\n", .{own});
}

fn choices(a: Allocator, out: *std.ArrayList(u8), name: []const u8, lines: *Lines) !void {
    const own = try lower(a, name);
    try out.print(a, "typedef enum zr_{s} {{\n", .{own});
    var notes: std.ArrayList([]const u8) = .empty;
    var first = true;
    while (lines.next()) |raw| {
        if (std.mem.eql(u8, raw, "};")) break;
        const line = std.mem.trimEnd(u8, std.mem.trim(u8, raw, " "), ",");
        if (after(line, "///")) |note| {
            try notes.append(a, std.mem.trim(u8, note, " "));
            continue;
        }
        if (std.mem.eql(u8, line, "_")) continue;
        const equals = std.mem.indexOf(u8, line, " = ") orelse return error.EnumWithoutNumbers;
        if (!first) try out.appendSlice(a, ",\n");
        first = false;
        try comment(a, out, notes.items, "    ");
        notes.clearRetainingCapacity();
        try out.print(a, "    ZR_{s}{s}", .{ try std.ascii.allocUpperString(a, line[0..equals]), line[equals..] });
    }
    try out.print(a, "\n}} zr_{s};\n", .{own});
}

fn function(a: Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    const open = std.mem.indexOfScalar(u8, text, '(') orelse return error.UnknownFunction;
    const close = std.mem.indexOf(u8, text, ") ") orelse return error.SplitFunction;
    const result = std.mem.trimEnd(u8, text[close + 2 ..], " {");
    try out.print(a, "{s}{s}(", .{ try typed(a, result), text[0..open] });
    if (close == open + 1) try out.appendSlice(a, "void");
    var arguments = std.mem.splitSequence(u8, text[open + 1 .. close], ", ");
    var first = true;
    while (arguments.next()) |argument| {
        if (argument.len == 0) break;
        const colon = std.mem.indexOf(u8, argument, ": ") orelse return error.UnknownArgument;
        if (!first) try out.appendSlice(a, ", ");
        first = false;
        try out.print(a, "{s}{s}", .{ try typed(a, argument[colon + 2 ..]), argument[0..colon] });
    }
    try out.appendSlice(a, ");\n");
}

/// The C type, with what goes between it and a name.
fn typed(a: Allocator, name: []const u8) ![]const u8 {
    const known = std.StaticStringMap([]const u8).initComptime(.{
        .{ "void", "void " },                 .{ "c_int", "int " },                  .{ "u32", "uint32_t " },
        .{ "usize", "size_t " },              .{ "?[*]u8", "char *" },               .{ "?[*]const u8", "const char *" },
        .{ "[*:0]const u8", "const char *" }, .{ "?[*:0]const u8", "const char *" }, .{ "Result", "zr_result " },
        .{ "Format", "zr_format " },
    });
    if (known.get(name)) |found| return found;
    if (after(name, "?*")) |of| if (of.len != 0 and std.ascii.isUpper(of[0])) return std.fmt.allocPrint(a, "zr_{s} *", .{try lower(a, of)});
    std.debug.print("no C type for {s}\n", .{name});
    return error.UnknownType;
}

fn lower(a: Allocator, name: []const u8) ![]const u8 {
    return std.ascii.allocLowerString(a, name);
}
