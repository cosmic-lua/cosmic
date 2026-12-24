//! What a core for wasm32-wasi needs that no other target's does: its
//! processor features, its flags, and which vendored libraries it links.
//! build.zig's `wasmCore` puts the core together (`bin/zig build wasm`).

const std = @import("std");
const vendor_libs = @import("vendor_libs.zig");

/// The target, apart from `vendor_libs.targets`: every portable program
/// carries this core, but no launcher starts it.
/// Every feature is in the current release of each large browser engine
/// and of Node: Lua throws its errors as wasm exceptions, and simdutf,
/// Wuffs and AWS-LC take 128-bit vectors.
pub const target = vendor_libs.Target{
    .id = 32,
    .name = "wasm32-wasi",
    .uname_os = "wasi",
    .uname_arch = "wasm32",
    .query = .{
        .cpu_arch = .wasm32,
        .cpu_model = .{ .explicit = &std.Target.wasm.cpu.generic },
        .cpu_features_add = std.Target.wasm.featureSet(&.{
            .exception_handling, .multivalue, .reference_types,     .bulk_memory,
            .simd128,            .sign_ext,   .nontrapping_fptoint,
        }),
        .os_tag = .wasi,
    },
};

/// Every C file of this core, a vendored library's too: setjmp and longjmp
/// by wasm exceptions, wasi-libc's stand-ins for what WASI lacks, which
/// `libraries` links, and allocation by core/wasm/memory.c, which refuses a
/// size that the allocator zig links would wrap.
pub const flags = [_][]const u8{
    "-mllvm",                  "-wasm-enable-sjlj",
    "-D_WASI_EMULATED_SIGNAL", "-D_WASI_EMULATED_PROCESS_CLOCKS",
    "-D_WASI_EMULATED_MMAN",   "-D_WASI_EMULATED_GETPID",
    "-Dmalloc=cosmic_wasm_malloc", "-Dcalloc=cosmic_wasm_calloc", "-Drealloc=cosmic_wasm_realloc",
};

pub const libraries = [_][]const u8{
    "wasi-emulated-signal", "wasi-emulated-process-clocks", "wasi-emulated-mman", "wasi-emulated-getpid",
};

/// The core's own C this target leaves out, for which core/wasm/system.c
/// and core/wasm/entry.c stand: processes, sockets, TLS, the sandbox and
/// the start of a program from a file. core/vector.c's kernels are in
/// `_Float16`, which clang has not on wasm.
pub const left_out = [_][]const u8{
    "boot.c",         "cache_owner.c",   "namespace_calls.c", "profile.c",
    "sandbox_root.c", "sandbox_rules.c", "socket.c",          "spawn.c",
    "startup.c",      "syscalls.c",      "tls.c",             "vector.c",
};

fn leaves(names: []const []const u8, name: []const u8) bool {
    for (names) |other| if (std.mem.eql(u8, name, other)) return true;
    return false;
}

pub fn keeps(name: []const u8) bool {
    return !leaves(&left_out, name);
}

/// core/wasm/include/, copied, so that its path is the same from every
/// checkout.
fn headers(b: *std.Build) std.Build.LazyPath {
    const copies = b.addWriteFiles();
    _ = copies.addCopyDirectory(b.path("core/wasm/include"), "include", .{});
    return copies.getDirectory().path(b, "include");
}

/// Adds `flags` before the flags of every C file `mod` holds, and `more`
/// after them.
pub fn flagged(b: *std.Build, mod: *std.Build.Module, more: []const []const u8) void {
    mod.addIncludePath(headers(b));
    for (mod.link_objects.items) |object| switch (object) {
        .c_source_file => |file| file.flags = std.mem.concat(b.allocator, []const u8, &.{ &flags, file.flags, more }) catch @panic("OOM"),
        .c_source_files => |files| files.flags = std.mem.concat(b.allocator, []const u8, &.{ &flags, files.flags, more }) catch @panic("OOM"),
        else => {},
    };
    // zig's stack protector and position-independent code are for a stack
    // and code that share an address space; wasm's call stack and code are
    // outside a program's memory.
    mod.stack_protector = false;
    mod.pic = null;
}

/// The archives this core links: those of every core, but for the DNS
/// resolver, TLS and the Linux cores' allocator.
pub fn vendored(b: *std.Build, trees: []const u8) []const std.Build.LazyPath {
    const release = vendor_libs.release_configuration;
    const all = vendor_libs.vendorLibraries(b, target, release, b.resolveTargetQuery(target.query), vendor_libs.sourcesOf(b, trees));
    var kept: std.ArrayList(std.Build.LazyPath) = .empty;
    for (all, vendor_libs.vendor_library_names) |library, name| {
        if (leaves(&.{ "cares", "aws-lc-ssl", "aws-lc-asm", "mimalloc" }, name)) continue;
        // WASI has no memory that two processes share, so no write-ahead log.
        // SQLite's own choice there is a lock file, which a page that is
        // closed leaves behind: core/wasm/system.c grants its locks instead.
        flagged(b, library.root_module, if (std.mem.startsWith(u8, name, "sqlite"))
            &.{ "-DSQLITE_OMIT_WAL=1", "-DSQLITE_DEFAULT_UNIX_VFS=\"unix\"", "-Dfcntl=cosmic_wasm_fcntl" }
        else if (std.mem.eql(u8, name, "aws-lc-crypto"))
            &.{"-DOPENSSL_NO_ASM"}
        else
            &.{});
        kept.append(b.allocator, library.getEmittedBin()) catch @panic("OOM");
    }
    return kept.items;
}
