//! Holds the headers a copy of a C file carries (`Own` in build.zig) to
//! the ones the compiler reads:
//!
//!     closure-check <file> <deps> <header>...
//!
//! `<file>` is a path of the tree, `<deps>` the `-MM` dependency list `zig
//! cc` wrote for it at the tree's root, given that path, and each `<header>`
//! a path the copy holds. A dependency in the tree's `core/` or `test/`
//! that the copy does not hold fails the check, naming both: the file
//! would be compiled from a copy that lacks it, and an edit to it would
//! leave the object stale. So does a list that does not name `<file>`:
//! one written elsewhere would name nothing under these directories, and
//! pass having checked nothing.

const std = @import("std");
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) fatal("usage: closure-check <file> <deps> <header>...", .{});
    const file = args[1];
    const text = try Io.Dir.cwd().readFileAlloc(io, args[2], arena, .limited(1 << 24));
    const held = args[3..];
    var missing: usize = 0;
    var named = false;
    var rest: []const u8 = text;
    while (try nextName(arena, &rest)) |token| {
        // The target (`x.o:`).
        if (std.mem.endsWith(u8, token, ":")) continue;
        if (std.mem.eql(u8, token, file)) named = true;
        if (!std.mem.startsWith(u8, token, "core/") and !std.mem.startsWith(u8, token, "test/")) continue;
        for (held) |name| {
            if (std.mem.eql(u8, name, token)) break;
        } else {
            std.debug.print("closure-check: {s} includes {s}, which its copy does not hold\n", .{ file, token });
            missing += 1;
        }
    }
    if (!named) fatal("{s} does not name {s}", .{ args[2], file });
    if (missing != 0) std.process.exit(1);
}

/// Takes the next name off the dependency list `rest`, or null at its
/// end. The compiler writes a space of a path as `\ ` and a `#` as `\#`,
/// and ends a line that goes on with a lone backslash.
fn nextName(arena: std.mem.Allocator, rest: *[]const u8) !?[]const u8 {
    const text = rest.*;
    var name: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (at < text.len) : (at += 1) {
        const byte = text[at];
        const next: u8 = if (at + 1 < text.len) text[at + 1] else '\n';
        if (byte == '\\' and (next == ' ' or next == '#')) {
            try name.append(arena, next);
            at += 1;
        } else if (byte == '\\' and (next == '\n' or next == '\r')) {
            continue;
        } else if (std.mem.indexOfScalar(u8, " \t\r\n", byte) != null) {
            if (name.items.len != 0) break;
        } else {
            try name.append(arena, byte);
        }
    }
    rest.* = text[at..];
    return if (name.items.len == 0) null else name.items;
}

fn fatal(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print("closure-check: " ++ format ++ "\n", args);
    std.process.exit(1);
}
