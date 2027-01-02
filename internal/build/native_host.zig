//! The wasm core as native code, for an app that may start no process: the
//! core that build.zig's `wasmCore` puts together, translated to C by
//! WebAssembly's own wasm2c, with the host that runs it
//! (core/native). `bin/zig build native-host` builds it for this
//! machine and macOS, as a program and as the library that an app links, with
//! host.h, and as the library alone for iOS and its simulator. Zig has no
//! libSystem of iOS to link a program with, so Xcode does that for an app.

const std = @import("std");
const vendor_libs = @import("vendor_libs.zig");

const translator_sources = [_][]const u8{
    "apply-names", "binary",         "binary-reader", "binary-reader-ir", "binary-reader-logging", "binding-hash",
    "c-writer",    "color",          "common",        "error-formatter",  "expr-visitor",          "feature",
    "filenames",   "generate-names", "ir",            "leb128",           "lexer-source",          "lexer-source-line-finder",
    "opcode",      "option-parser",  "sha256",        "shared-validator", "stream",                "type-checker",
    "utf8",        "validator",
};
const translator_templates = [_][]const u8{
    "wasm2c_atomicops_source_declarations", "wasm2c_header_bottom",       "wasm2c_header_top",
    "wasm2c_simd_source_declarations",      "wasm2c_source_declarations", "wasm2c_source_includes",
};

/// The host itself, without the program around it (main.c).
const host_sources = [_][]const u8{ "memory", "policy", "locks", "files", "calls", "host", "network", "watch", "image", "seal" };

/// The two primitives that seal an image, of AWS-LC, in C on every target.
const seal_sources = [_][]const u8{ "crypto/chacha/chacha.c", "crypto/poly1305/poly1305.c", "crypto/poly1305/poly1305_vec.c" };

/// Their functions have names of our own, for an app that also links AWS-LC or
/// BoringSSL.
const seal_names = [_][]const u8{
    "-DCRYPTO_chacha_20=cosmic_host_chacha_20",
    "-DCRYPTO_hchacha20=cosmic_host_hchacha20",
    "-DCRYPTO_poly1305_init=cosmic_host_poly1305_init",
    "-DCRYPTO_poly1305_update=cosmic_host_poly1305_update",
    "-DCRYPTO_poly1305_finish=cosmic_host_poly1305_finish",
};

/// How many files the core's C comes in, which compile beside one another.
const PARTS = 8;

/// How the C reaches a program's memory: each access checks its bounds, and a
/// memory is as long as it is, for a phone gives no 8 GB of addresses to each
/// program, and the host's own memory.c takes the place of the runtime's.
/// Every access reads the memory's size, which ends a program that is
/// stopped. Lua holds its own calls to a depth, so none is counted.
const runtime_flags = [_][]const u8{
    "-std=c11",
    "-D_GNU_SOURCE",
    "-DWASM_RT_USE_MMAP=0",
    "-DWASM_RT_USE_LOCAL_MEMORY_BASE_SIZE=0",
    "-DWASM_RT_MEMCHECK_BOUNDS_CHECK=1",
    "-DWASM_RT_NONCONFORMING_UNCHECKED_STACK_EXHAUSTION=1",
    "-DWASM_RT_TRAP_HANDLER=cosmic_host_trapped",
};

fn wasm2c(b: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Step.Compile {
    const config = b.addConfigHeader(.{
        .style = .{ .cmake = b.path("vendor/wabt/src/config.h.in") },
        .include_path = "wabt/config.h",
    }, .{
        .WABT_VERSION_STRING = "cosmic",
        .WABT_DEBUG = null,
        .HAVE_ALLOCA_H = true,
        .HAVE_UNISTD_H = true,
        .HAVE_SNPRINTF = true,
        .HAVE_SSIZE_T = true,
        .HAVE_STRCASECMP = true,
        .HAVE_WIN32_VT100 = false,
        .WABT_BIG_ENDIAN = false,
        .HAVE_OPENSSL_SHA_H = false,
        .COMPILER_IS_CLANG = true,
        .COMPILER_IS_GNU = false,
        .COMPILER_IS_MSVC = false,
        .WITH_EXCEPTIONS = false,
        .SIZEOF_SIZE_T = 8,
    });
    const mod = b.createModule(.{ .target = target, .optimize = .safe, .link_libcpp = true, .sanitize_c = .off });
    mod.addConfigHeader(config);
    for ([_][]const u8{ "vendor/wabt/include", "vendor/wabt", "vendor/picosha2" }) |dir| mod.addIncludePath(b.path(dir));
    const flags = [_][]const u8{ "-std=c++20", "-w" };
    for (translator_sources) |name| mod.addCSourceFile(.{ .file = b.path(b.fmt("vendor/wabt/src/{s}.cc", .{name})), .flags = &flags });
    for (translator_templates) |name| mod.addCSourceFile(.{ .file = b.path(b.fmt("vendor/wabt/src/prebuilt/{s}.cc", .{name})), .flags = &flags });
    mod.addCSourceFile(.{ .file = b.path("vendor/wabt/src/tools/wasm2c.cc"), .flags = &flags });
    mod.addCSourceFile(.{ .file = b.path("vendor/wabt/src/opcode-code-table.c"), .flags = &.{"-w"} });
    return b.addExecutable(.{ .name = "wasm2c", .root_module = mod });
}

/// iOS and its simulator, from the release of our iPhone app on.
const phones = [_]struct { name: []const u8, abi: std.Target.Abi }{
    .{ .name = "aarch64-ios", .abi = .none },
    .{ .name = "aarch64-ios-simulator", .abi = .simulator },
};

/// Adds the steps `native-host` and, for this machine alone, `native-host-here`, which still compiles the host's own C for
/// each other target: the core's takes most of the time, and differs by no system. `core` is the wasm core, `tool` what the
/// translator is built for, and `own_c` the flags of our own C.
pub fn add(b: *std.Build, core: std.Build.LazyPath, tool: std.Build.ResolvedTarget, comptime own_c: []const []const u8) void {
    const step = b.step("native-host", "build the wasm core as native code, with the host that runs it in one process");
    const here = b.step("native-host-here", "the same for this machine, and compile the host alone for macOS and iOS");
    const translate = b.addRunArtifact(wasm2c(b, tool));
    translate.addFileArg(core);
    translate.addArgs(&.{ "--num-outputs", b.fmt("{d}", .{PARTS}), "-n", "core", "-o" });
    const translated = translate.addOutputFileArg("core.c").dirname();

    const identify = b.addRunArtifact(b.addExecutable(.{ .name = "core-id", .root_module = b.createModule(.{
        .root_source_file = b.path("internal/build/core_id.zig"),
        .target = tool,
        .optimize = .safe,
    }) }));
    identify.addFileArg(core);
    identify.addFileArg(translated.path(b, "core.h"));
    identify.addFileArg(b.path("core/native/core.h"));
    const id = identify.addOutputFileArg("core_id.c");
    const header = b.addInstallFile(b.path("core/native/host.h"), "native/host.h");
    step.dependOn(&header.step);
    here.dependOn(&header.step);

    const Library = struct {
        b: *std.Build,
        translated: std.Build.LazyPath,
        id: std.Build.LazyPath,

        /// The host for `target`, and the core where `whole`.
        fn build(its: @This(), target: std.Build.ResolvedTarget, whole: bool) *std.Build.Step.Compile {
            const own_b = its.b;
            const mod = own_b.createModule(.{ .target = target, .optimize = .fast, .link_libc = target.result.os.tag != .ios, .strip = false, .sanitize_c = .off });
            // What Darwin's systems have in common, which zig gives by itself
            // only to a program of macOS.
            if (target.result.os.tag == .ios)
                mod.addSystemIncludePath(std.Build.LazyPath.zig_lib.path(own_b, "libc/include/any-darwin-any"));
            mod.addIncludePath(its.translated);
            for ([_][]const u8{ "vendor/wabt/wasm2c", "vendor/simde", "vendor/aws-lc/include", "core/native" }) |dir| mod.addIncludePath(own_b.path(dir));
            if (whole) for (0..PARTS) |i| mod.addCSourceFile(.{ .file = its.translated.path(own_b, own_b.fmt("core_{d}.c", .{i})), .flags = &(runtime_flags ++ [_][]const u8{"-w"}) });
            for ([_][]const u8{ "impl", "exceptions-impl" }) |name|
                mod.addCSourceFile(.{ .file = own_b.path(own_b.fmt("vendor/wabt/wasm2c/wasm-rt-{s}.c", .{name})), .flags = &(runtime_flags ++ [_][]const u8{"-w"}) });
            mod.addCSourceFile(.{ .file = its.id, .flags = &runtime_flags });
            for (host_sources) |name| mod.addCSourceFile(.{ .file = own_b.path(own_b.fmt("core/native/{s}.c", .{name})), .flags = runtime_flags ++ seal_names ++ own_c });
            for (seal_sources) |name| mod.addCSourceFile(.{ .file = own_b.path(own_b.fmt("vendor/aws-lc/{s}", .{name})), .flags = &([_][]const u8{ "-std=gnu11", "-DOPENSSL_NO_ASM", "-DBORINGSSL_IMPLEMENTATION", "-DNDEBUG", "-w" } ++ seal_names) });
            return own_b.addLibrary(.{ .name = "cosmic-host", .linkage = .static, .root_module = mod });
        }
    };
    const its: Library = .{ .b = b, .translated = translated, .id = id };

    for (phones) |phone| {
        const target = b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .ios, .abi = phone.abi, .os_version_min = .{ .semver = .{ .major = 26, .minor = 0, .patch = 0 } } });
        step.dependOn(&b.addInstallFile(its.build(target, true).getEmittedBin(), b.fmt("native/{s}/libcosmic-host.a", .{phone.name})).step);
        here.dependOn(&its.build(target, false).step);
    }
    for (vendor_libs.targets) |t| {
        // Each of macOS, and the Linux that this machine is.
        const target = b.resolveTargetQuery(t.query);
        const macos = target.result.os.tag == .macos;
        if (!macos and target.result.cpu.arch != tool.result.cpu.arch) continue;
        const library = its.build(target, true);
        const installed = b.addInstallFile(library.getEmittedBin(), b.fmt("native/{s}/libcosmic-host.a", .{t.name}));
        step.dependOn(&installed.step);
        const main = b.createModule(.{ .target = target, .optimize = .fast, .link_libc = true, .strip = false, .sanitize_c = .off });
        main.addCSourceFile(.{ .file = b.path("core/native/main.c"), .flags = runtime_flags ++ own_c });
        main.linkLibrary(library);
        const exe = b.addExecutable(.{ .name = "cosmic-host", .root_module = main });
        const program = b.addInstallFile(exe.getEmittedBin(), b.fmt("native/{s}/cosmic-host", .{t.name}));
        step.dependOn(&program.step);
        if (target.result.os.tag == tool.result.os.tag and target.result.cpu.arch == tool.result.cpu.arch) {
            here.dependOn(&installed.step);
            here.dependOn(&program.step);
        } else here.dependOn(&its.build(target, false).step);
    }
}
