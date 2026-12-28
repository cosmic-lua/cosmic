//! Writes the build id of a wasm core as C, for its translation, which has
//! no custom sections (core/native/inside.h). Fails if the header of the
//! translation says other things than core/native/core.h, which clang's checks
//! of the host read, since they build no core:
//!
//!     core-id <core> <translated core.h> <core/native/core.h> <out.c>

const std = @import("std");
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const module = try Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(1 << 28));
    if (!std.mem.eql(u8, try unlaid(init.io, arena, args[2]), try unlaid(init.io, arena, args[3]))) {
        std.debug.print("core/native/core.h is not the header of this core: copy {s} over it, and run `bin/cosmic fix core/native/core.h`\n", .{args[2]});
        return error.OtherHeader;
    }
    // A section is its kind, its length and its bytes, which of a custom one
    // begin with its name.
    var at: usize = 8;
    const id = while (at < module.len) {
        const kind = module[at];
        at += 1;
        const end = number(module, &at) + at;
        if (kind == 0) {
            const length = number(module, &at);
            const name = module[at..][0..length];
            // The linker's id follows its own length.
            if (std.mem.eql(u8, name, "build_id")) break module[at + length + 1 .. end];
        }
        at = end;
    } else return error.NoBuildId;
    const text = try std.fmt.allocPrint(
        arena,
        "#include <stddef.h>\nconst char cosmic_core_build_id[] = {{ {any} }};\nconst size_t cosmic_core_build_id_length = sizeof cosmic_core_build_id;\n",
        .{@as([]const i8, @ptrCast(id))},
    );
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[4], .data = text });
}

/// The file at `path` without its layout, which `cosmic fix` makes ours.
fn unlaid(io: Io, arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    const text = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20));
    var kept: usize = 0;
    for (text) |byte| if (byte != ' ' and byte != '\n') {
        text[kept] = byte;
        kept += 1;
    };
    return text[0..kept];
}

/// The unsigned LEB128 at `at`, which it moves past it.
fn number(bytes: []const u8, at: *usize) usize {
    var value: usize = 0;
    var shift: u6 = 0;
    while (true) : (shift += 7) {
        const byte = bytes[at.*];
        at.* += 1;
        value |= @as(usize, byte & 0x7f) << shift;
        if (byte < 0x80) return value;
    }
}
