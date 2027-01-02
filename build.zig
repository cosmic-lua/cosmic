//! The C build: the core executable for each target, from the patched
//! vendor trees bin/zig writes first (internal/build/patch.tl).
//!
//!     bin/zig build cores     the core for all three systems and for wasm
//!     bin/zig build boot      the host's release core, then the boot bridge
//!     bin/zig build boot -Dboot-cores=all
//!                             every release core, then the boot bridge
//!
//!     bin/zig build wasm      the core for wasm32-wasi alone, core/wasm32-wasi/cosmic-core
//!
//! Everything lands in the install prefix bin/zig hands it: the build
//! directory internal/build/paths.tl names. Run it through [`bin/zig`], which pins the
//! compiler and names zig's two caches, which every checkout shares
//! (internal/build/zig.tl): everything, vendored or the tree's own, compiles from
//! copies in the project cache, so a checkout at a path no build has seen
//! compiles nothing another has ([`Own`]).

const std = @import("std");
const builtin = @import("builtin");
const vendor_libs = @import("internal/build/vendor_libs.zig");
const wasm = @import("internal/build/wasm.zig");
const native_host = @import("internal/build/native_host.zig");
const vendor_symbols = @import("core/vendor_symbols.zig");

/// [`bin/zig.pin`], read at comptime so that it is the one place that names
/// the pinned version.
const zig_pin = @embedFile("bin/zig.pin");

/// The version line out of [`bin/zig.pin`] ("version X.Y.Z"), parsed at
/// comptime. A missing or malformed line fails the build by name rather
/// than falling back to some default.
fn pinnedZigVersion() std.SemanticVersion {
    var lines = std.mem.splitScalar(u8, zig_pin, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "version ")) {
            const text = std.mem.trim(u8, line["version ".len..], " \t\r");
            return std.SemanticVersion.parse(text) catch
                @compileError("bin/zig.pin: version line does not parse: " ++ text);
        }
    }
    @compileError("bin/zig.pin: no version line");
}

// The one zig this tree builds with. This check is what makes a zig
// from anywhere else fail at the first line rather than somewhere in the
// middle of a C file.
comptime {
    const pinned_zig = pinnedZigVersion();
    if (builtin.zig_version.order(pinned_zig) != .eq) {
        @compileError("cosmic pins the zig version named in bin/zig.pin; run bin/zig");
    }
}

// What the vendored libraries' compiles share with the core's own.
const Target = vendor_libs.Target;
const Configuration = vendor_libs.Configuration;
const targets = vendor_libs.targets;
const release_configuration = vendor_libs.release_configuration;
const sanitized_configuration = vendor_libs.sanitized_configuration;
const debug_dir = vendor_libs.debug_dir;
const lua_checks = vendor_libs.lua_checks;
const vendor_library_names = vendor_libs.vendor_library_names;
const linkTimeOptimized = vendor_libs.linkTimeOptimized;

/// The release cores the tool of a boot, or of a checked boot, carries
/// (`-Dboot-cores`).
const BootCores = enum { host, all };

/// Whether a core observes its own C ([`core/coverage.c`]): not at all, or
/// with sancov's per-block flags, once linked with an empty block-to-line
/// table (`first_link`, read for its debug information and never run) and
/// once carrying the table [`core/coverage_map.zig`] wrote from that link.
const NativeCoverage = union(enum) {
    off,
    first_link,
    map: std.Build.LazyPath,
};

/// The warnings every C file of this tree's own is held to, as errors.
/// Past -Wall and -Wextra: a shadowed name, an implicit narrowing or
/// change of sign, an undefined macro in an #if, a string literal
/// treated as writable, a function without a prototype, a fallthrough
/// nothing marks, a variable-length array, and a function that never
/// returns without saying so. -Wcast-qual is not among them: the calls
/// this core makes take their const-dropping casts by design --
/// execve's argv, lua_pushlightuserdata of a const record. The vendored
/// libraries are theirs to hold to their own warnings, not these.
const own_warnings = [_][]const u8{
    "-Wall",
    "-Wextra",
    "-Werror",
    "-Wshadow",
    "-Wconversion",
    "-Wsign-conversion",
    "-Wundef",
    "-Wwrite-strings",
    "-Wmissing-prototypes",
    "-Wstrict-prototypes",
    "-Wimplicit-fallthrough",
    "-Wvla",
    "-Wmissing-noreturn",
};
const own_c = [_][]const u8{ "-std=c11", debug_dir } ++ own_warnings;

const core_sources = [_][]const u8{
    "address.c",
    "assertions.c",
    "bigint.c",
    "boot.c",
    "cache_owner.c",
    "certificate.c",
    "chunks.c",
    "cipher.c",
    "coverage.c",
    "compress.c",
    "deflate.c",
    "huffman.c",
    "bzip2.c",
    "xz.c",
    "crypto.c",
    "csv.c",
    "decimal.c",
    "delta.c",
    "environment.c",
    "errnos.c",
    "dns.c",
    "executable.c",
    "fields.c",
    "hash.c",
    "hpack.c",
    "html.c",
    "image.c",
    "image_change.c",
    "image_jpeg.c",
    "json.c",
    "json_compare.c",
    "json_layout.c",
    "json_path.c",
    "json_text.c",
    "lexer.c",
    "xml.c",
    "namespace_calls.c",
    "poll.c",
    "sign.c",
    "protobuf.c",
    "regex.c",
    "regex_compile.c",
    "regex_match.c",
    "regex_parse.c",
    "socket.c",
    "sqlite.c",
    "store.c",
    "strnlen.c",
    "tags.c",
    "surface.c",
    "sandbox_root.c",
    "sandbox_rules.c",
    "scrypt.c",
    "sealed_vfs.c",
    "spawn.c",
    "spawn_options.c",
    "spawn_root.c",
    "spawn_signals.c",
    "syscalls.c",
    "syscalls_basic.c",
    "syscalls_fs.c",
    "text.c",
    "tls.c",
    "trust.c",
    "vector.c",
    "vector_block.c",
    "vector_sql.c",
    "vector_value.c",
    "vfs.c",
    "volume_vfs.c",
    "watch.c",
    "main.c",
    "portable.c",
    "profile.c",
    "hook.c",
    "promises.c",
    "rand.c",
    "read.c",
    "startup.c",
};

/// The tree's own C, compiled from copies in zig's project cache as
/// vendor/ is (see the head of `build`): zig keys a C object by its
/// source's absolute path and its flags' bytes, an include directory's
/// among them, so a file compiled where the tree is would be compiled
/// again for every path a checkout sits at -- CI's is a new one each commit
/// (internal/ci/place_tree.tl). A copy sits in a directory named by
/// its contents, so its path is the same from every checkout.
///
/// Each source file is copied on its own, beside a copy of the headers it
/// includes, directly or through another header, laid out as the tree is
/// (`core/x.c` beside `core/x.h`): a quoted `#include` finds its neighbour
/// first, as in the tree. An edit to a header moves the copy of exactly the
/// files that include it, so only their objects compile again; the compiler
/// itself records the headers an object read, so a copy that holds one it
/// did not read costs nothing but the copy. A file outside core/ (test/...)
/// names core/'s headers with no include path: the copy holds a header
/// of that name beside it that includes core's, so nothing but the
/// closure is a flag or a path. `closure` finds the headers by reading
/// `#include` lines, whether or not a `#if` keeps them, so a copy holds
/// at least what any configuration reads; a quoted name found neither
/// beside the includer nor in core/ is a library's, which an include path
/// of the library's own tree finds (and keys). [`closureChecks`] holds the
/// scan to the compiler's own list, in `closures`.
///
/// Only a quoted `#include` of a name is followed: one of a macro, a
/// `..` path, or an angle-bracket name that is a header of core/ fails the
/// build, naming the line. A copy names itself by the file's path in the
/// tree ([`under`]), so a compile's error, the lines of the debug information,
/// which [`core/coverage_map.zig`] reads, and the checked core's sanitizer all
/// name `core/x.c`.
const Own = struct {
    b: *std.Build,
    /// Each source file copied so far, by its path in the tree, to the
    /// directory holding its copy at that path. One copy per file, however
    /// many compiles read it: two steps writing one directory at once
    /// could hand a compile a file half written.
    roots: std.StringArrayHashMapUnmanaged(std.Build.LazyPath),
    /// Each tree file `closure` read, by path: its text, or null where
    /// there is no such file.
    texts: std.StringHashMapUnmanaged(?[]const u8),
    /// Each file's closure, by its path.
    closures: std.StringHashMapUnmanaged(Closure),

    /// The tree files a source file's copy holds, sorted: the file, and
    /// each header it includes, however deep.
    const Closure = struct {
        files: []const []const u8,
        /// A header beside a file outside core/ that includes core's of the
        /// same name, for a name the file includes that only core/ holds.
        forwards: []const Forward,
    };

    const Forward = struct {
        /// The tree path the header sits at in the copy.
        at: []const u8,
        /// The core header it includes: a tree path.
        target: []const u8,
        /// `target` as the header names it, relative to its own directory.
        relative: []const u8,
    };

    fn init(b: *std.Build) *Own {
        const own = b.allocator.create(Own) catch @panic("OOM");
        own.* = .{ .b = b, .roots = .empty, .texts = .empty, .closures = .empty };
        return own;
    }

    /// The text of the tree's `path`, or null if there is none. zig caches
    /// what build.zig configures, keyed by what it reads through the build
    /// API alone: a file read is declared so that an edit to it, to an
    /// include line above all, configures again, and a directory listed
    /// so that a header added beside the includer, shadowing a library's,
    /// does too.
    fn text(own: *Own, path: []const u8) ?[]const u8 {
        const b = own.b;
        if (own.texts.get(path)) |found| return found;
        const key = b.graph.dupeString(path);
        const at = b.root.joinString(b.allocator, path) catch @panic("OOM");
        const read: ?[]const u8 = std.Io.Dir.cwd().readFileAlloc(b.graph.io, at, b.allocator, .limited(1 << 24)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => {
                std.debug.print("build.zig: cannot read {s}: {s}\n", .{ path, @errorName(err) });
                std.process.exit(1);
            },
        };
        if (read != null) b.dependOnFileContents(b.path(path));
        own.texts.put(b.allocator, key, read) catch @panic("OOM");
        return read;
    }

    fn fail(path: []const u8, number: usize, comptime what: []const u8) noreturn {
        std.debug.print("build.zig: {s}:{d}: " ++ what ++ "\n", .{ path, number });
        std.process.exit(1);
    }

    /// The headers `path`, a C file of the tree, includes, as a closure.
    fn closure(own: *Own, path: []const u8) Closure {
        const b = own.b;
        if (own.closures.get(path)) |found| return found;
        var files: std.ArrayList([]const u8) = .empty;
        var forwards: std.ArrayList(Forward) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        files.append(b.allocator, b.graph.dupeString(path)) catch @panic("OOM");
        seen.put(b.allocator, files.items[0], {}) catch @panic("OOM");
        var next: usize = 0;
        while (next < files.items.len) : (next += 1) {
            const current = files.items[next];
            const directory = std.fs.path.dirname(current) orelse "";
            // Where a directory's listing matters: a header added beside
            // the includer, or to core/, changes what a name finds.
            b.dependOnDirectoryContents(b.path(if (directory.len == 0) "." else directory));
            b.dependOnDirectoryContents(b.path("core"));
            const source = own.text(current) orelse {
                std.debug.print("build.zig: {s} is not a file of the tree\n", .{current});
                std.process.exit(1);
            };
            var number: usize = 0;
            var lines = std.mem.splitScalar(u8, source, '\n');
            while (lines.next()) |line| {
                number += 1;
                var rest = std.mem.trimStart(u8, line, " \t");
                if (!std.mem.startsWith(u8, rest, "#")) continue;
                rest = std.mem.trimStart(u8, rest[1..], " \t");
                if (!std.mem.startsWith(u8, rest, "include")) continue;
                rest = rest["include".len..];
                if (rest.len > 0 and (std.ascii.isAlphanumeric(rest[0]) or rest[0] == '_'))
                    fail(current, number, "an `#include` directive other than include is not followed");
                rest = std.mem.trimStart(u8, rest, " \t");
                if (rest.len == 0) continue;
                const close: u8 = switch (rest[0]) {
                    '"' => '"',
                    '<' => '>',
                    else => fail(current, number, "an `#include` of a macro is not followed; name the header"),
                };
                const end = std.mem.indexOfScalarPos(u8, rest, 1, close) orelse
                    fail(current, number, "an `#include` that does not close");
                const name = rest[1..end];
                if (std.mem.indexOf(u8, name, "..") != null)
                    fail(current, number, "an `#include` with `..` is not followed");
                const beside = if (directory.len == 0) name else b.fmt("{s}/{s}", .{ directory, name });
                const in_core = b.fmt("core/{s}", .{name});
                if (close == '>') {
                    // A system name; but a header of core/ in angle
                    // brackets would have been found in core/'s include path,
                    // which a copy no longer has.
                    if (own.text(in_core) != null)
                        fail(current, number, "an angle-bracket `#include` of a header of core/; quote it");
                    continue;
                }
                var found: ?[]const u8 = null;
                if (own.text(beside) != null) {
                    found = beside;
                } else if (!std.mem.eql(u8, directory, "core") and own.text(in_core) != null) {
                    found = in_core;
                    var up: usize = 0;
                    if (directory.len > 0) {
                        up = 1;
                        for (directory) |c| up += @intFromBool(c == '/');
                    }
                    var relative: std.ArrayList(u8) = .empty;
                    for (0..up) |_| relative.appendSlice(b.allocator, "../") catch @panic("OOM");
                    relative.appendSlice(b.allocator, in_core) catch @panic("OOM");
                    for (forwards.items) |forward| {
                        if (std.mem.eql(u8, forward.at, beside)) break;
                    } else forwards.append(b.allocator, .{
                        .at = b.graph.dupeString(beside),
                        .target = b.graph.dupeString(in_core),
                        .relative = relative.items,
                    }) catch @panic("OOM");
                }
                const header = found orelse continue;
                if (seen.contains(header)) continue;
                const kept = b.graph.dupeString(header);
                seen.put(b.allocator, kept, {}) catch @panic("OOM");
                files.append(b.allocator, kept) catch @panic("OOM");
            }
        }
        std.mem.sort([]const u8, files.items, {}, lessThan);
        std.mem.sort(Forward, forwards.items, {}, struct {
            fn lessThan(_: void, x: Forward, y: Forward) bool {
                return std.mem.lessThan(u8, x.at, y.at);
            }
        }.lessThan);
        const done: Closure = .{ .files = files.items, .forwards = forwards.items };
        own.closures.put(b.allocator, b.graph.dupeString(path), done) catch @panic("OOM");
        return done;
    }

    /// The text of `path`, a C file of the tree, as its copy holds it
    /// ([`under`]).
    fn named(own: *Own, path: []const u8) []const u8 {
        const b = own.b;
        const source = own.text(path).?;
        const out = b.allocator.alloc(u8, source.len) catch @panic("OOM");
        if (!under(b.fmt("#line 1 \"{s}\"\n", .{path}), source, out))
            fail(path, 1, "begin this file with a comment that says what it is, at least 20 characters longer than its path (build.zig's Own.under)");
        return out;
    }

    /// Writes `source`, a C file, to `out`, as long, under `directive`, a
    /// `#line` that names the file, so that whatever the compiler says of a
    /// copy, in an error, debug information or a sanitizer's report, names
    /// the tree's file. zig prints an error's line from the file it names,
    /// at the byte the error is at in the copy, so the directive's length is
    /// taken out of the file's first comment; an error above that comment
    /// is shown with another line's text. False where no comment starts a
    /// line, or the first that does is too short.
    fn under(directive: []const u8, source: []const u8, out: []u8) bool {
        if (out.len < directive.len) return false;
        var open: usize = 0;
        while (true) {
            open = std.mem.indexOfNonePos(u8, source, open, " ") orelse return false;
            if (std.mem.startsWith(u8, source[open..], "/*")) break;
            const end = std.mem.indexOfScalarPos(u8, source, open, '\n') orelse return false;
            // A comment opened at a line's end may hold any later line.
            const line = source[open..end];
            if (std.mem.lastIndexOf(u8, line, "/*")) |at| if (std.mem.indexOfPos(u8, line, at + 2, "*/") == null) return false;
            open = end + 1;
        }
        open += 2;
        const close = std.mem.indexOfPos(u8, source, open, "*/") orelse return false;
        @memcpy(out[0..directive.len], directive);
        var at = directive.len;
        var left = directive.len;
        for (source, 0..) |byte, from| {
            if (left > 0 and from >= open and from < close and byte != '\n') {
                left -= 1;
            } else {
                if (at == out.len) return false;
                out[at] = byte;
                at += 1;
            }
        }
        return left == 0;
    }

    comptime {
        // The lines keep their numbers, and the code its place in the file.
        const directive = "#line 1 \"a.c\"\n";
        const source = "#include <b.h>\n/* what it\n * is, at length */\nint c;\n";
        var out: [source.len]u8 = undefined;
        std.debug.assert(under(directive, source, &out));
        std.debug.assert(std.mem.eql(u8, &out, directive ++ "#include <b.h>\n/*\n at length */\nint c;\n"));
        // No code is taken for a comment, and none is cut.
        for ([_][]const u8{ "// core/*.c, and so on\nint c; /* d */\n", "int c; /* a comment that is long */\n", "int c; /* a\n/* comment that is long */\n", "/* short */\nint c;\n", "/* x */\n", "" }) |refused| {
            var unused: [64]u8 = undefined;
            std.debug.assert(!under(directive, refused, unused[0..refused.len]));
        }
    }

    fn lessThan(_: void, x: []const u8, y: []const u8) bool {
        return std.mem.lessThan(u8, x, y);
    }

    /// The directory holding the copy of `path`, a C file of the tree,
    /// at `path`, beside the headers it includes.
    fn root(own: *Own, path: []const u8) std.Build.LazyPath {
        const b = own.b;
        if (own.roots.get(path)) |found| return found;
        const files = b.addWriteFiles();
        const closed = own.closure(path);
        for (closed.files) |name| _ = files.add(name, own.named(name));
        for (closed.forwards) |forward|
            _ = files.add(forward.at, b.fmt("#include \"{s}\"\n", .{forward.relative}));
        const copied = files.getDirectory();
        own.roots.put(b.allocator, b.graph.dupeString(path), copied) catch @panic("OOM");
        return copied;
    }

    /// The copy of `path`, a C file of the tree, to compile.
    fn file(own: *Own, path: []const u8) std.Build.LazyPath {
        return own.root(path).path(own.b, path);
    }

    /// Each of `paths`, C files of the tree, added to `mod` from its copy.
    fn add(own: *Own, mod: *std.Build.Module, paths: []const []const u8, flags: []const []const u8) void {
        for (paths) |path| mod.addCSourceFile(.{ .file = own.file(path), .flags = flags });
    }
};

pub fn build(b: *std.Build) void {
    // Everything the vendored libraries are compiled from sits in the zig
    // cache, where its path is the same from every checkout of the tree:
    // zig keys a C object by its source's path and its flags' bytes, and a
    // path into the tree is an absolute one. The patched trees are
    // internal/build/patch.tl's output, which bin/zig writes before it runs zig into
    // directories named by their contents ([`patchedTrees`]), and the
    // configuration headers the libraries read from core/ are copied here.
    // A checkout sharing another's zig cache then compiles none of vendor/
    // again.
    const own = Own.init(b);

    const trees = patchedTrees(b);
    const vendor_sources = vendor_libs.sourcesOf(b, trees);

    // The patched copies land in the build directory's vendor/.
    const vendored = b.step("vendor", "write the patched vendor trees");
    for ([_]struct { []const u8, std.Build.LazyPath }{
        .{ "lua", vendor_sources.lua },
        .{ "sqlite", vendor_sources.sqlite },
        .{ "wuffs", vendor_sources.wuffs },
        .{ "sqlite-ext", vendor_sources.sqlite_ext },
        .{ "zstd", vendor_sources.zstd },
        .{ "simdutf", vendor_sources.simdutf },
        .{ "sha1dc", vendor_sources.sha1dc },
        .{ "mimalloc", vendor_sources.mimalloc },
        .{ "aws-lc", vendor_sources.aws_lc },
    }) |pair| {
        const install = b.addInstallDirectory(.{
            .source_dir = pair[1],
            .install_dir = .prefix,
            .install_subdir = b.fmt("vendor/{s}", .{pair[0]}),
        });
        vendored.dependOn(&install.step);
    }

    // The compiler boot starts from: the Lua the pinned release writes for
    // the seed's files ([`seedCompiler`]).
    const seed = seedCompiler(b);

    const cores = b.step("cores", "build the core for every target");
    const boot = b.step("boot", "build the host's release core (-Dboot-cores=all: every one), then bridge into Teal");
    // A boot's tool carries the cores it is told to: the host's alone by
    // default, which is all the edit, check and test loop of a checkout
    // runs, or every release core (`-Dboot-cores=all`), which is what CI
    // verifies and what a tool needs to make a portable program
    // ([`internal/build/embed.tl`]). A tool of the host's alone is the same portable
    // artifact, with a placeholder script where each other core goes
    // ([`internal/build/boot.tl`]); every core is built by `cores` either way.
    const boot_cores = b.option(
        BootCores,
        "boot-cores",
        "which release cores the tool of boot or sanitized carries: host (default) or all",
    ) orelse .host;
    const address_sanitizer = b.option(
        []const u8,
        "address-sanitizer",
        "build sanitized's core with AddressSanitizer too, on the runtime at this absolute path (internal/ci/address_sanitizer.tl)",
    );
    const portable_hook_cores = b.step(
        "portable-hook-cores",
        "build release and retained-artifact test fixture cores",
    );
    const portable_format_fixtures = b.step(
        "portable-format-fixtures",
        "build native and target portable-format decoders",
    );
    const portable_launcher_fixtures = b.step(
        "portable-launcher-fixtures",
        "build target launcher payload and socket helpers",
    );

    // The boot bridge and portable writer consume this generated projection.
    // The Target array above remains the only target list.
    var records: []const u8 = "";
    for (targets) |t| {
        records = b.fmt("{s}{s}", .{ records, targetRecord(b, t, release_configuration, t.name) });
    }
    const generated = b.addWriteFiles();
    const target_records = generated.add("targets.tsv", records);
    // Every core an artifact carries: those, and the one for wasm, which no
    // launcher starts.
    const core_records_text = b.fmt("{s}{s}", .{ records, targetRecord(b, wasm.target, release_configuration, wasm.target.name) });
    const core_records = generated.add("cores.tsv", core_records_text);
    cores.dependOn(&b.addInstallFile(core_records, "cores.tsv").step);
    const install_target_records = b.addInstallFile(target_records, "targets.tsv");
    cores.dependOn(&install_target_records.step);

    // Keeping these test executables in this graph makes their sources,
    // included headers, flags, and target definitions inputs to Zig's restored
    // build cache. Their installed paths are stable inputs to the pinned Teal
    // CI code, which owns fixture orchestration and assertions.
    const native_format_decoder = formatDecoder(
        b,
        own,
        "format-test-native",
        baselineHostTarget(b),
        .debug,
        null,
    );
    installFixture(
        b,
        portable_format_fixtures,
        native_format_decoder,
        "portable-fixture/format/format-test-native",
        "portable-format-native",
        "build the native portable-format decoder",
    );
    portable_format_fixtures.dependOn(&install_target_records.step);

    for (targets) |t| {
        const resolved = b.resolveTargetQuery(t.query);
        const target_format_decoder = formatDecoder(
            b,
            own,
            b.fmt("format-test-{s}", .{t.name}),
            resolved,
            .fast,
            t,
        );
        installFixture(
            b,
            portable_format_fixtures,
            target_format_decoder,
            b.fmt("portable-fixture/format/format-test-{s}", .{t.name}),
            b.fmt("portable-format-{s}", .{t.name}),
            b.fmt("build the {s} portable-format decoder", .{t.name}),
        );

        const payload = launcherHelper(
            b,
            own,
            b.fmt("launcher-payload-{s}", .{t.name}),
            "test/portable/launcher_payload.c",
            resolved,
        );
        installFixture(
            b,
            portable_launcher_fixtures,
            payload,
            b.fmt("portable-fixture/launcher/payload-{s}", .{t.name}),
            b.fmt("portable-launcher-payload-{s}", .{t.name}),
            b.fmt("build the {s} launcher payload", .{t.name}),
        );

        const socket = launcherHelper(
            b,
            own,
            b.fmt("launcher-socket-{s}", .{t.name}),
            "test/portable/launcher_socket_fd.c",
            resolved,
        );
        installFixture(
            b,
            portable_launcher_fixtures,
            socket,
            b.fmt("portable-fixture/launcher/socket-{s}", .{t.name}),
            b.fmt("portable-launcher-socket-{s}", .{t.name}),
            b.fmt("build the {s} launcher socket helper", .{t.name}),
        );
    }
    portable_launcher_fixtures.dependOn(&install_target_records.step);

    // The core's strnlen stands in for the toolchain's, which reads past
    // the end of a mapping (core/strnlen.c). The case that tells them
    // apart runs on the host with every boot.
    const strnlen_check = b.addExecutable(.{
        .name = "strnlen-check",
        .root_module = b.createModule(.{
            .target = baselineHostTarget(b),
            .optimize = .fast,
            .link_libc = true,
        }),
    });
    own.add(strnlen_check.root_module, &.{ "core/strnlen.c", "core/strnlen_test.c" }, &own_c);
    boot.dependOn(&b.addRunArtifact(strnlen_check).step);

    // Startup's reserved-prefix sweep has no fixed name count or length.
    const environment_check = b.addExecutable(.{
        .name = "environment-check",
        .root_module = b.createModule(.{
            .target = baselineHostTarget(b),
            .optimize = .safe,
            .link_libc = true,
        }),
    });
    own.add(environment_check.root_module, &.{ "core/environment.c", "core/environment_test.c" }, &own_c);
    boot.dependOn(&b.addRunArtifact(environment_check).step);

    // Whose a 0555 cache entry may be (core/cache_owner.h) is held with no
    // root, namespace or /proc, on every boot.
    const cache_owner_check = b.addExecutable(.{
        .name = "cache-owner-check",
        .root_module = b.createModule(.{
            .target = baselineHostTarget(b),
            .optimize = .safe,
            .link_libc = true,
        }),
    });
    own.add(cache_owner_check.root_module, &.{ "core/cache_owner.c", "core/cache_owner_test.c", "core/read.c" }, &own_c);
    boot.dependOn(&b.addRunArtifact(cache_owner_check).step);

    // The kernel of a machine (core/kernel/kernel.h), with threads for its
    // programs. No host runs on it yet.
    const kernel_check = b.addExecutable(.{
        .name = "kernel-check",
        .root_module = b.createModule(.{
            .target = baselineHostTarget(b),
            .optimize = .safe,
            .link_libc = true,
        }),
    });
    own.add(kernel_check.root_module, &.{ "core/kernel/kernel.c", "core/kernel/kernel_test.c", "core/kernel/threads.c", "core/kernel/wait.c" }, &(own_c ++ [_][]const u8{"-DPART_MS=1e9"}));
    boot.dependOn(&b.addRunArtifact(kernel_check).step);
    // For the workers of a page, which core/kernel/kernel_check.mjs runs.
    b.step("kernel", "build the kernel of a machine for a page, kernel/kernel.wasm")
        .dependOn(&b.addInstallFile(kernelWasm(b, own).getEmittedBin(), "kernel/kernel.wasm").step);

    // Every core but the test fixtures observes its own C: a table from
    // each core's first link, carried by its second ([`observedCore`]).
    // Debug, which keeps every safety check ReleaseSafe does: it reads a
    // core in tens of milliseconds either way, and compiles in a fifth of
    // the time, at the head of every cold build.
    const mapper = b.addExecutable(.{
        .name = "coverage-map",
        .root_module = b.createModule(.{
            .root_source_file = b.path("core/coverage_map.zig"),
            .target = baselineHostTarget(b),
            .optimize = .debug,
        }),
    });
    const sources: Sources = .{ .own = own, .vendored = vendor_sources };

    // Apart from the loop over `targets` below: it has no launcher, decode
    // stub or fixtures.
    const wasm_core_file = wasmCore(b, sources, trees).getEmittedBin();
    const wasm_core = b.addInstallFile(
        wasm_core_file,
        b.fmt("core/{s}/cosmic-core", .{wasm.target.name}),
    );
    b.step("wasm", "build the core for wasm32-wasi").dependOn(&wasm_core.step);
    cores.dependOn(&wasm_core.step);
    native_host.add(b, wasm_core_file, baselineHostTarget(b), &own_c);

    const host_name = hostName(b);
    // What installs the host's release core, set below: hostTarget admits
    // only a host among `targets`.
    var host_core: *std.Build.Step = undefined;
    // The Teal half of a boot, on the host's release core.
    var host_stage: *std.Build.Step = undefined;
    for (targets) |t| {
        // The zstd decode stub of this target ([`unzstdStub`]), built
        // apart from the core and installed beside it. Only the host's is
        // a step of `boot`, which the loop of a checkout needs and the
        // stub's test reads; `cores` builds every target's.
        const stub = unzstdStub(b, own, t, vendor_sources.zstd);
        const stub_out = b.addInstallFile(
            stub.getEmittedBin(),
            b.fmt("core/{s}/cosmic-unzstd", .{t.name}),
        );
        cores.dependOn(&stub_out.step);
        if (std.mem.eql(u8, t.name, host_name)) boot.dependOn(&stub_out.step);

        const resolved = b.resolveTargetQuery(t.query);
        const libraries = vendor_libs.vendorLibraries(b, release_configuration, resolved, vendor_sources);
        const vendor = vendorLinked(b, resolved, release_configuration, vendor_libs.emitted(b, libraries));
        const exe = observedCore(b, mapper, cores, t, release_configuration, resolved, sources, vendor, null);
        const out = b.addInstallFile(
            exe.getEmittedBin(),
            b.fmt("core/{s}/cosmic-core", .{t.name}),
        );
        cores.dependOn(&out.step);
        if (std.mem.eql(u8, t.name, host_name)) host_core = &out.step;

        const hooked = core(b, t, release_configuration, resolved, sources, vendor, true, .off);
        const hooked_out = b.addInstallFile(
            hooked.getEmittedBin(),
            b.fmt("portable-fixture/core/{s}/cosmic-core", .{t.name}),
        );
        portable_hook_cores.dependOn(&hooked_out.step);

        if (std.mem.eql(u8, t.name, host_name)) {
            // The boot's Teal half reads no core but this one, which is
            // what runs it: staging, parsing and compiling wait on the
            // vendored trees only. The other cores matter to the assembly
            // alone, so they are not waited for here, and the work runs
            // while they link. Both steps write the build directory, and
            // [`bin/zig`] holds its rebuild lock around the whole of
            // `zig build`, so they cannot race; the second depends on the
            // first and so runs after it.
            const all = boot_cores == .all;
            const bridge = bootBridge(b, exe, core_records, seed, t.name, "--stage", all);
            bridge.step.dependOn(vendored);
            host_stage = &bridge.step;
            // The assembly reads every raw core and the carried database
            // beside them, and writes the tool last: a boot interrupted
            // or failing before then leaves the previous tool, and the
            // next boot stages again. A host-only boot reads the host's
            // alone, which is all it waits for: it puts a placeholder
            // where each other core goes ([`internal/build/boot.tl`]), and the
            // other cores are not built.
            const assembly = bootBridge(b, exe, core_records, seed, t.name, "--assemble", all);
            assembly.step.dependOn(&bridge.step);
            assembly.step.dependOn(if (all) cores else &out.step);
            boot.dependOn(&assembly.step);
        }
    }

    // One more core, checked for undefined behavior: same sources, built
    // for the host's shipped target only, and installed beside the release
    // cores. Its portable artifact still carries an entry for each of the
    // three required release targets and wasm, plus this host's configuration-2 entry
    // selected by its private launcher.
    //
    // It is built for the shipped triple, static musl on Linux and
    // libSystem on macOS, never the build host's own libc: the libc under
    // test is then the one that ships (zig's lib/c and musl, whose printf
    // measures a string with core/strnlen.c, where glibc's used its own); its
    // floats are the release core's, where glibc's libm picked FMA
    // variants of pow, asin, acos and atan2 by the processor's features
    // and rounded a last bit differently (a Teal benchmark printed
    // -831.56112555875472 on a glibc checked core, -831.5611255587545 on
    // the release and musl ones); and every runner of one architecture,
    // glibc or musl, builds its checked core for the same target.
    // Under `-Daddress-sanitizer` it is linked against glibc and runs on
    // the host's ([`addressTarget`]), and none of this holds for it.
    //
    // What that gave up is what glibc's headers carried, which musl's do
    // not and zig adds nothing to: `__nonnull` on their declarations
    // gave the sanitizer 1389 null-argument checks
    // (`__ubsan_handle_nonnull_arg`), and `_FORTIFY_SOURCE` 77 calls to
    // checked copies (`__*_chk`) where an object's size is known. The
    // stack protector, which catches an overflow only once it reaches a
    // return address, remains.
    //
    // The null-argument checks are back: core/checked-libc/ holds a
    // header for each musl header the tree calls nonnull-marked
    // functions from, which includes musl's (`#include_next`) and then
    // redeclares those functions with glibc's `nonnull` arguments
    // (vendor_libs.zig's `harden` adds it to the checked core's include path, on
    // Linux). The list is glibc 2.39's declarations that carry a
    // nonnull attribute (`clang -Xclang -ast-dump` over its headers),
    // kept to the 115 the release core's objects call (`nm -u`), each
    // with musl's prototype. A call to a libc function not on it is
    // unchecked; add it there when the tree starts calling one.
    //
    // The fortify checks are back the same way (core/checked-libc/
    // cosmic_fortify.h): memcpy, memmove, memset, strcpy, strcat and
    // strncpy go through clang's `__builtin___*_chk` with the size of the
    // object they write, and read, pread, getcwd, readlink, readlinkat,
    // poll, vsnprintf, realpath and explicit_bzero through an inline
    // overload that compares the sizes and calls `__chk_fail`; zig's
    // compiler-rt exports `__chk_fail` and the `__*_chk` copies the
    // builtins call (lib/compiler_rt/ssp.zig), where a failed check
    // traps. Not vfprintf's `%n` check or longjmp's stack check, which
    // are no size compares.
    const sanitized = b.step("sanitized", "build and boot the checked core, beside the host's release core (-Dboot-cores=all: every one)");
    const closures = b.step("closures", "hold the headers each copy of the tree's own C carries to the ones the compiler reads");
    closureChecks(b, closures, sources);
    sanitized.dependOn(closures);
    const checked_target = hostTarget(b);
    const checked_host = baselineTarget(b, if (address_sanitizer == null) checked_target.query else addressTarget(checked_target.query));
    const checked_libraries = vendor_libs.vendorLibraries(b, sanitized_configuration, checked_host, vendor_sources);
    if (address_sanitizer != null) for (checked_libraries) |library| checkAddresses(b, library.root_module, vendor_sources.config);
    const checked_vendor = vendor_libs.emitted(b, checked_libraries);
    const checked = observedCore(b, mapper, sanitized, checked_target, sanitized_configuration, checked_host, sources, checked_vendor, address_sanitizer);
    const checked_install = b.addInstallFile(
        checked.getEmittedBin(),
        "sanitized/cosmic-core",
    );
    const checked_name = b.fmt("sanitized-{s}", .{checked_target.name});
    const checked_records = generated.add("sanitized-targets.tsv", b.fmt(
        "{s}{s}",
        .{ core_records_text, targetRecord(b, checked_target, sanitized_configuration, checked_name) },
    ));
    const checked_records_install = b.addInstallFile(
        checked_records,
        "sanitized/targets.tsv",
    );
    // Its tool carries the release cores the boot's does (`-Dboot-cores`),
    // so a host-only one waits for the host's alone, and the very database
    // the release core's stage wrote: what the stage writes does not turn on
    // the core that runs it, so the checked core only assembles its tool.
    // Staged again by the checked core, it was the same bytes 30 s later.
    const checked_boot = b.addRunArtifact(checked);
    checked_boot.addArg("--boot");
    checked_boot.addDirectoryArg2(b.path("."), .{});
    checked_boot.addDirectoryArg2(seed, .{});
    if (boot_cores == .host) checked_boot.addArg("--host-only");
    checked_boot.addArg("--assemble");
    checked_boot.addArg(checked_target.name);
    checked_boot.addFileArg2(core_records, .{});
    checked_boot.addDirectoryArg2(
        .{ .relative = .{ .base = .install_prefix, .sub_path = "" } },
        .{ .make_absolute = true },
    );
    checked_boot.addFileArg2(checked.getEmittedBin(), .{});
    checked_boot.addFileArg2(checked_records, .{});
    checked_boot.addDirectoryArg2(
        .{ .relative = .{ .base = .install_prefix, .sub_path = "sanitized" } },
        .{ .make_absolute = true },
    );
    checked_boot.step.dependOn(if (boot_cores == .all) cores else host_core);
    checked_boot.step.dependOn(host_stage);
    checked_boot.has_side_effects = true;
    sanitized.dependOn(&checked_install.step);
    sanitized.dependOn(&checked_records_install.step);
    sanitized.dependOn(&checked_boot.step);

    portable_hook_cores.dependOn(cores);

    b.getInstallStep().dependOn(cores);
}

/// The zstd decode stub of `target_record` ([`core/unzstd.c`]): the
/// vendored decoder alone and a `main` of the tree's own, static against
/// musl on Linux and against libSystem on macOS, as small as the
/// linker's garbage collection makes it. It is built at the architecture's
/// baseline CPU, below the core's, so a host that runs the core runs it,
/// and it is not an input of any artifact yet.
/// Its macOS build carries the ad-hoc signature zig's linker writes to every
/// executable it makes, as the core's does: the kernel kills an unsigned
/// arm64 binary.
fn unzstdStub(
    b: *std.Build,
    own: *Own,
    target_record: Target,
    zstd: std.Build.LazyPath,
) *std.Build.Step.Compile {
    const query = target_record.query;
    const target = b.resolveTargetQuery(.{
        .cpu_arch = query.cpu_arch,
        .os_tag = query.os_tag,
        .abi = query.abi,
    });
    const mod = b.createModule(.{
        .target = target,
        .optimize = .small,
        .link_libc = true,
        .strip = true,
        .single_threaded = true,
        .unwind_tables = .none,
    });
    mod.addIncludePath(zstd.path(b, "lib"));
    own.add(mod, &.{"core/unzstd.c"}, &own_c);
    // The decoder as the core's zstd is built (vendor_libs.zig's `vendorLibraries`), with
    // the Huffman decoder of one symbol at a time alone: the other is
    // faster and larger, and a core decodes in tens of milliseconds
    // either way.
    mod.addCSourceFiles(.{
        .root = zstd.path(b, "lib"),
        .files = &.{
            "common/entropy_common.c",
            "common/error_private.c",
            "common/fse_decompress.c",
            "common/xxhash.c",
            "common/zstd_common.c",
            "decompress/huf_decompress.c",
            "decompress/zstd_ddict.c",
            "decompress/zstd_decompress.c",
            "decompress/zstd_decompress_block.c",
        },
        .flags = &.{
            "-std=c11",                debug_dir,
            "-DZSTD_DISABLE_ASM",      "-DDYNAMIC_BMI2=0",
            "-DZSTD_LEGACY_SUPPORT=0", "-DZSTD_TRACE=0",
            "-DXXH_NAMESPACE=ZSTD_",   "-DHUF_FORCE_DECOMPRESS_X1",
        },
    });
    const exe = b.addExecutable(.{
        .name = "cosmic-unzstd",
        .root_module = mod,
    });
    exe.link_function_sections = true;
    exe.link_data_sections = true;
    exe.link_gc_sections = true;
    return exe;
}

/// What the seed step says when the pinned release refuses the seed's
/// source: its own complaint, `file:line:column: message`, is above it.
const seed_refused =
    "build.zig: the pinned release could not compile the seed (see the file:line above). " ++
    "If it names a syntax error, a file of internal/build/seed.txt uses syntax the release in internal/ci/cosmic-driver.pin " ++
    "does not parse: move the pin to a release that parses it (doc/contributing.md, " ++
    "\"moving the driver pin\"), or name a cosmic that does with COSMIC_BOOTSTRAP=<path>.";

/// The seed boot builds its compiler from: a directory holding the Lua the
/// pinned release ([`bin/cosmic-bootstrap`], which `COSMIC_BOOTSTRAP` can
/// point at another cosmic) writes, with its `cosmic compile`, for the files of [`internal/build/seed.txt`]: [`internal/build/seed.tl`] and what it
/// requires. It is raw: the bridge loads it as the first-stage compiler and
/// has that compile the same files again (core/bridge.lua's `bootstrap`),
/// so what the tool carries never depends on this release's emitter.
///
/// The run is cached by zig: its inputs are the files it is given, the
/// pin, which names the release, and [`bin/cosmic-bootstrap`]; so it runs
/// again only when one of them changes, and a checkout that shares the
/// zig cache finds the seed there. A stand-in named by `COSMIC_BOOTSTRAP`
/// is an input too, by its contents.
fn seedCompiler(b: *std.Build) std.Build.LazyPath {
    const compile = b.addSystemCommand(&.{
        "sh",         "-c",
        // Quiet unless it fails: a compile of the seed says, on every
        // run, that it has type errors, which it is meant to (it is given
        // no declarations). Only a refusal gets the hint: status 2 is
        // `cosmic compile`'s for a command line or file it refuses.
        "said=$(\"$@\" 2>&1) || { status=$?; printf '%s\\n' \"$said\" >&2; " ++
            "[ \"$status\" -ne 2 ] || printf '%s\\n' \"$0\" >&2; exit \"$status\"; }",
        seed_refused,
    });
    // The tree is the working directory and so the root the modules are
    // named from: [`lang/flow.tl`] is [`lang.flow`].
    compile.setCwd(b.path("."));
    compile.addArgs(&.{ "bin/cosmic-bootstrap", "compile", "-o" });
    const out = compile.addOutputDirectoryArg("seed");
    const listing = b.path("internal/build/seed.txt");
    const at = b.root.joinString(b.allocator, "internal/build/seed.txt") catch @panic("OOM");
    const text = std.Io.Dir.cwd().readFileAlloc(b.graph.io, at, b.allocator, .limited(1 << 16)) catch |err| {
        std.debug.print("build.zig: cannot read internal/build/seed.txt: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    b.dependOnFileContents(listing);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |name| {
        if (name.len == 0) continue;
        compile.addArg(name);
        compile.addFileInput(b.path(name));
    }
    compile.addFileInput(listing);
    compile.addFileInput(b.path("internal/ci/cosmic-driver.pin"));
    compile.addFileInput(b.path("bin/cosmic-bootstrap"));
    // The stand-in comes as an option, not from the environment: zig
    // keys its configuration cache on the options, and a configuration
    // read from COSMIC_BOOTSTRAP would keep the first stand-in's seed.
    // bin/zig passes the variable's value, empty where it is unset.
    const stand_in = b.option([]const u8, "bootstrap", "the cosmic standing in for the pinned bootstrap (COSMIC_BOOTSTRAP); bin/zig passes it") orelse "";
    if (stand_in.len > 0) {
        compile.addFileInput(.{ .cwd_relative = stand_in });
    }
    return out;
}

/// A run of the host core's `--boot` bridge in `mode`, `--stage` or
/// `--assemble` ([`internal/build/boot.tl`]), over the release targets alone, the
/// cores of all of them where `all`, else the host's.
fn bootBridge(b: *std.Build, exe: *std.Build.Step.Compile, core_records: std.Build.LazyPath, seed: std.Build.LazyPath, host: []const u8, mode: []const u8, all: bool) *std.Build.Step.Run {
    const run = b.addRunArtifact(exe);
    run.addArg("--boot");
    run.addDirectoryArg2(b.path("."), .{});
    run.addDirectoryArg2(seed, .{});
    // `--host-only` leads the mode ([`internal/build/boot.tl`]): the records are
    // the same, but the cores are the host's alone.
    if (!all) run.addArg("--host-only");
    run.addArg(mode);
    run.addArg(host);
    run.addFileArg2(core_records, .{});
    run.addDirectoryArg2(
        .{ .relative = .{ .base = .install_prefix, .sub_path = "" } },
        .{ .make_absolute = true },
    );
    run.has_side_effects = true;
    return run;
}

fn targetRecord(b: *std.Build, target: Target, configuration: Configuration, name: []const u8) []const u8 {
    return b.fmt("{d}\t{d}\t{s}\t{s}\t{s}\t{s}\n", .{
        target.id,
        configuration.id,
        configuration.name,
        name,
        target.uname_os,
        target.uname_arch,
    });
}

fn installFixture(
    b: *std.Build,
    group: *std.Build.Step,
    executable: *std.Build.Step.Compile,
    path: []const u8,
    name: []const u8,
    description: []const u8,
) void {
    const install = b.addInstallFile(executable.getEmittedBin(), path);
    const step = b.step(name, description);
    step.dependOn(&install.step);
    group.dependOn(&install.step);
}

fn requiredTargetMask() u64 {
    var mask: u64 = 0;
    for (targets) |required| {
        if (required.id >= 64) @panic("portable target id does not fit the v1 required-target mask");
        mask |= @as(u64, 1) << @intCast(required.id);
    }
    return mask;
}

fn formatDecoder(
    b: *std.Build,
    own: *Own,
    name: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    target_record: ?Target,
) *std.Build.Step.Compile {
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        // Stripped like [`core()`] so a target build reuses the musl libc
        // `cores` already built; see [`launcherHelper()`]. The native Debug
        // decoder keeps its symbols.
        .strip = optimize != .debug,
    });
    own.add(mod, &.{ "core/portable.c", "test/portable/format_test.c" }, &own_c);
    mod.addCMacro(
        "COSMIC_PORTABLE_REQUIRED_TARGET_MASK",
        b.fmt("UINT64_C({d})", .{requiredTargetMask()}),
    );
    mod.addCMacro(
        "COSMIC_PORTABLE_RELEASE_CONFIGURATION_ID",
        b.fmt("{d}", .{release_configuration.id}),
    );
    if (target_record) |record| {
        mod.addCMacro("PORTABLE_TEST_TARGET_ID", b.fmt("{d}", .{record.id}));
        mod.addCMacro(
            "PORTABLE_TEST_CONFIGURATION_ID",
            b.fmt("{d}", .{release_configuration.id}),
        );
    }
    return b.addExecutable(.{ .name = name, .root_module = mod });
}

fn launcherHelper(
    b: *std.Build,
    own: *Own,
    name: []const u8,
    source: []const u8,
    target: std.Build.ResolvedTarget,
) *std.Build.Step.Compile {
    const mod = b.createModule(.{
        .target = target,
        .optimize = .fast,
        .link_libc = true,
        // Matching [`core()`]'s strip setting keeps this module's musl libc
        // build cache-compatible with the one `cores` already built for
        // the same target: without it, `zig build` reruns a from-scratch
        // musl libc/compiler_rt build for this one-file helper, which cost
        // over a minute per cross target on a cold cache.
        .strip = true,
    });
    own.add(mod, &.{source}, &own_c);
    return b.addExecutable(.{ .name = name, .root_module = mod });
}

/// The patched vendor trees bin/zig wrote before it ran zig
/// (internal/build/patch.tl), as the manifest it names with `-Dpatched=` holds them:
/// a name, a tab and a directory per line. Each directory is named by its contents, so its path is the
/// same from every checkout.
fn patchedTrees(b: *std.Build) []const u8 {
    const manifest = b.option([]const u8, "patched", "the patched vendor trees' manifest bin/zig writes") orelse {
        std.debug.print("build.zig: no -Dpatched=; run bin/zig build, which patches vendor/ first\n", .{});
        std.process.exit(1);
    };
    // Immutable manifests in the shared cache have the same absolute path
    // in every checkout. Relative manifests remain valid for direct callers.
    const path: std.Build.LazyPath = if (std.fs.path.isAbsolute(manifest))
        .{ .cwd_relative = manifest }
    else
        b.path(manifest);
    b.dependOnFileContents(path);
    const at = if (std.fs.path.isAbsolute(manifest)) manifest else b.root.joinString(b.allocator, manifest) catch @panic("OOM");
    return std.Io.Dir.cwd().readFileAlloc(b.graph.io, at, b.allocator, .limited(1 << 20)) catch |err| {
        std.debug.print("build.zig: cannot read {s}: {s}\n", .{ manifest, @errorName(err) });
        std.process.exit(1);
    };
}

/// Every C file of the tree a core, a check or a helper is built from.
const closure_checked = [_][]const u8{
    "core/entry.c",                     "core/startup_hook.c",
    "core/testing.c",                   "core/testing_checked.c",
    "core/coverage_map_empty.c",        "core/strnlen_test.c",
    "core/environment_test.c",          "test/portable/format_test.c",
    "core/cache_owner_test.c",          "test/portable/startup_hook.c",
    "test/portable/launcher_payload.c", "test/portable/launcher_socket_fd.c",
    "core/unzstd.c",                    "core/shortest.c",
    "core/database_record.c",           "core/kernel/kernel.c",
    "core/kernel/kernel_test.c",        "core/kernel/threads.c",
    "core/kernel/wait.c",
};

/// What a copy of a C file holds ([`Own`]) against what the compiler
/// reads: `zig cc -MM` lists the headers of the tree a file includes, and
/// each must be in the copy's closure, or the file would compile from a
/// copy that lacks one -- an error where the header is missing, but a
/// stale object where another header of the same name is found. It runs
/// for each target a core ships for (their `#if` branches keep different
/// includes) and with the checked core's defines, over every C file a core
/// is built from. None is zig's native target: that takes the build
/// machine's libc, whose headers no core is compiled with.
///
/// Both steps are cached, for each checkout: the compiler runs at the tree's
/// root and is given paths under it, so its list names no checkout, but
/// zig keys a step by the directory it runs in.
/// The files of the closure are inputs of its run. One it read that they
/// lack fails the check, and a list is only used again with the same
/// closure, so a list that passed names nothing that is no input.
fn closureChecks(b: *std.Build, step: *std.Build.Step, sources: Sources) void {
    const checker = b.addExecutable(.{
        .name = "closure-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("internal/build/closure_check.zig"),
            .target = baselineHostTarget(b),
            .optimize = .debug,
        }),
    });
    const Variant = struct { name: []const u8, target: []const u8, flags: []const []const u8 = &.{} };
    var variants: [targets.len + 1]Variant = undefined;
    for (targets, variants[0..targets.len]) |target, *variant| variant.* = .{ .name = target.name, .target = target.name };
    variants[targets.len] = .{
        .name = "checked",
        .target = hostTarget(b).name,
        .flags = &.{ "-DCOSMIC_CHECKED", "-DLUAI_ASSERT", "-DLUA_USE_APICHECK" },
    };
    var paths: std.ArrayList([]const u8) = .empty;
    for (core_sources) |name| paths.append(b.allocator, b.fmt("core/{s}", .{name})) catch @panic("OOM");
    paths.appendSlice(b.allocator, &closure_checked) catch @panic("OOM");
    for (variants) |variant| for (paths.items) |path| {
        const deps = zigCommand(b, &.{ "cc", "-MM" });
        deps.setName(b.fmt("headers of {s} for {s}", .{ path, variant.name }));
        deps.setCwd(b.path("."));
        deps.addArgs(&.{ "-target", variant.target });
        deps.addArgs(variant.flags);
        deps.addArgs(&own_c);
        // `zig cc` passes options a run that compiles nothing has no use for.
        deps.addArg("-Wno-unused-command-line-argument");
        deps.addArgs(&.{
            "-DLUA_USE_POSIX",
            "-DCOSMIC_TARGET_ID=1",
            "-DCOSMIC_TARGET_NAME=\"closure\"",
            "-DCOSMIC_CONFIGURATION_ID=1",
            "-DCOSMIC_CONFIGURATION_NAME=\"closure\"",
            b.fmt("-DCOSMIC_PORTABLE_REQUIRED_TARGET_MASK=UINT64_C({d})", .{requiredTargetMask()}),
            b.fmt("-DCOSMIC_PORTABLE_RELEASE_CONFIGURATION_ID={d}", .{release_configuration.id}),
        });
        for (libraryIncludes(b, sources.vendored)) |dir| deps.addDirectoryArg2(dir, .{ .prefix = "-I" });
        // A file outside core/ finds core/'s headers as its copy does, by
        // the header beside it that includes them.
        if (!std.mem.startsWith(u8, path, "core/")) deps.addArg("-Icore");
        deps.addArg("-MF");
        const list = deps.addOutputFileArg2(b.fmt("{s}-{s}.d", .{ variant.name, std.fs.path.basename(path) }), .{});
        deps.addArg(path);
        const closure = sources.own.closure(path).files;
        for (closure) |name| deps.addFileInput(b.path(name));
        const check = b.addRunArtifact(checker);
        check.addArg(path);
        check.addFileArg2(list, .{});
        check.addArgs(closure);
        step.dependOn(&check.step);
    };
}

/// What every core is built from.
const Sources = struct {
    /// The tree's own C, from its copies.
    own: *Own,
    /// The vendored trees (internal/build/vendor_libs.zig).
    vendored: vendor_libs.Sources,
};

/// A core that observes its own C: linked first with an empty block table
/// and its debug information, which [`core/coverage_map.zig`] reads to write
/// the table, then linked again carrying it. The table is indexed by block,
/// so it is only true of a second link holding the first's blocks in the
/// first's order; `checks` gains the step that holds it to that. With
/// `address_sanitizer`, its runtime's path, both links check addresses.
fn observedCore(
    b: *std.Build,
    mapper: *std.Build.Step.Compile,
    checks: *std.Build.Step,
    target_record: Target,
    configuration: Configuration,
    target: std.Build.ResolvedTarget,
    sources: Sources,
    vendor: []const std.Build.LazyPath,
    address_sanitizer: ?[]const u8,
) *std.Build.Step.Compile {
    const first = core(b, target_record, configuration, target, sources, vendor, false, .first_link);
    if (address_sanitizer) |runtime| linkAddressSanitizer(b, first, runtime, sources.vendored.config);
    const write_map = b.addRunArtifact(mapper);
    write_map.addArg("write");
    write_map.addFileArg2(first.getEmittedBin(), .{});
    const map = write_map.addOutputFileArg2("coverage_map.c", .{});
    const second = core(b, target_record, configuration, target, sources, vendor, false, .{ .map = map });
    if (address_sanitizer) |runtime| linkAddressSanitizer(b, second, runtime, sources.vendored.config);
    const check_map = b.addRunArtifact(mapper);
    check_map.addArg("check");
    check_map.addFileArg2(first.getEmittedBin(), .{});
    check_map.addFileArg2(second.getEmittedBin(), .{});
    checks.dependOn(&check_map.step);
    return second;
}

/// The target of a checked core under AddressSanitizer (`-Daddress-sanitizer`).
/// zig compiles C for it but has no runtime for it, and the one clang ships
/// is built for glibc, whose malloc it replaces: so this core is linked
/// against glibc, where every other Linux core is static musl.
fn addressTarget(query: std.Target.Query) std.Target.Query {
    if (query.os_tag != .linux) @panic("-Daddress-sanitizer builds a Linux core alone");
    var glibc = query;
    glibc.abi = .gnu;
    glibc.glibc_version = .{ .major = 2, .minor = 39, .patch = 0 };
    return glibc;
}

/// Has every C file of `mod`, a part of the checked core, check the memory
/// it reads and writes. These go past `vendor_libs.harden`'s flags, so they
/// are added after it, and here, since an edit to vendor_libs.zig compiles
/// every release library again.
fn checkAddresses(b: *std.Build, mod: *std.Build.Module, config: vendor_libs.ConfigHeaders) void {
    // core/checked-libc/ wraps musl's headers. glibc's own mark their
    // arguments nonnull.
    const checked_libc = config.checked_libc.generated.index;
    var kept: usize = 0;
    for (mod.include_dirs.items) |dir| {
        if (dir == .path and dir.path == .generated and dir.path.generated.index == checked_libc) continue;
        mod.include_dirs.items[kept] = dir;
        kept += 1;
    }
    mod.include_dirs.shrinkRetainingCapacity(kept);
    // A fortified copy checks the object it writes alone, and by a call the
    // runtime does not see. mimalloc is linked for the calls the core makes
    // to it by name, and is not malloc: the runtime's is. SQLite's lookaside
    // and the first pages of its page cache are slots of one block, whose
    // ends the runtime does not know.
    const unfortified = [_][]const u8{"-U_FORTIFY_SOURCE"};
    const checked = unfortified ++ [_][]const u8{ "-fsanitize=address", "-fno-omit-frame-pointer", "-DSQLITE_DEFAULT_LOOKASIDE=0,0", "-DSQLITE_DEFAULT_PCACHE_INITSZ=0" };
    const mimalloc = unfortified ++ [_][]const u8{ "-UMI_MALLOC_OVERRIDE", "-UMI_LIBC_MUSL" };
    for (mod.link_objects.items) |object| switch (object) {
        .c_source_file => |file| file.flags = std.mem.concat(b.allocator, []const u8, &.{ file.flags, &checked }) catch @panic("OOM"),
        .c_source_files => |files| {
            const allocator = files.files.len == 1 and std.mem.eql(u8, files.files[0], "static.c");
            files.flags = std.mem.concat(b.allocator, []const u8, &.{ files.flags, if (allocator) &mimalloc else &checked }) catch @panic("OOM");
        },
        else => {},
    };
}

/// [`checkAddresses`] of a core, linked with AddressSanitizer's `runtime`.
fn linkAddressSanitizer(b: *std.Build, exe: *std.Build.Step.Compile, runtime: []const u8, config: vendor_libs.ConfigHeaders) void {
    const mod = exe.root_module;
    checkAddresses(b, mod, config);
    // glibc's <poll.h> names it under _GNU_SOURCE alone.
    mod.addCMacro("POLLMSG", "0x400");
    mod.addObjectFile(.{ .cwd_relative = runtime });
    mod.linkSystemLibrary("unwind", .{});
    // glibc's own calls to malloc, free and the rest reach the runtime's
    // only where the core exports them.
    exe.rdynamic = true;
}

/// A step that runs the zig that runs this build with `words`, keyed by
/// [`bin/zig.pin`] and not by zig's path: `b.graph.zig_exe` as an argument
/// would run the step again for the same cache with zig kept elsewhere.
/// `sh` finds zig in the environment (internal/build/zig.tl's
/// `build_environment`), which is no part of a key; the pin's hash is its
/// `$0`, which it reads only to name itself. A zig rebuilt under the pinned
/// version (`COSMIC_ZIG`) or another zig library (`ZIG_LIB_DIR`) has the
/// pin's key too, so it needs a cache of its own (`COSMIC_ZIG_CACHE`).
fn zigCommand(b: *std.Build, words: []const []const u8) *std.Build.Step.Run {
    const run = b.addSystemCommand(&.{
        "/bin/sh",
        "-c",
        "exec \"${COSMIC_ZIG_PROGRAM:?bin/zig sets it to the zig it runs}\" \"$@\"",
        b.fmt("zig-{x}", .{std.hash.Wyhash.hash(0, zig_pin)}),
    });
    run.addArgs(words);
    return run;
}

/// The vendored libraries `archives` as a core links them. Where they are
/// optimized at link time ([`linkTimeOptimized`]), that is two files: one
/// object, the native code LTO makes of every archive's bitcode, at the
/// level zig gives a core's own link, and the one archive that is native
/// already, AWS-LC's assembly. The object is built once per target and set
/// of archives, and every core of that target links it as native code:
/// both links of an observed core and the test fixture's
/// hooked core. LTO of the group was the time of each core link (about a
/// minute on one CPU), and a core's own C, compiled `-fno-lto`, could not
/// be optimized with it anyway, so an edit to it no longer runs LTO
/// again.
///
/// The link is that of a PIE whose own output is thrown away: only
/// such a link, not a relocatable one (`-r`), lets LTO make a symbol local
/// to the object and so drop it, or propagate its constants. It keeps the
/// names of [`vendor_symbols`]: what the core uses is not read from its
/// objects, as an edit to any of them would then run LTO again. A name of
/// libc is undefined here (`--unresolved-symbols=ignore-all`) and is found,
/// or refused, by the core's link. Elsewhere the archives are linked as
/// they are.
fn vendorLinked(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    configuration: Configuration,
    archives: []const std.Build.LazyPath,
) []const std.Build.LazyPath {
    if (!linkTimeOptimized(target.result, configuration)) return archives;
    const emulation = switch (target.result.cpu.arch) {
        .x86_64 => "elf_x86_64",
        .aarch64 => "aarch64linux",
        else => @panic("build.zig: vendorLinked names no LLD emulation for this architecture"),
    };
    // zig's own flags for an LTO link of a ReleaseFast core (`zig build-exe
    // -flto --verbose-link`): the same optimization level and float ABI.
    const link = zigCommand(b, &.{ "ld.lld", "-pie", "--entry=0", "--unresolved-symbols=ignore-all", "--error-limit=0", "-mllvm", "-float-abi=hard", "--lto-O3", "-O3", "-m", emulation, "-o", "/dev/null" });
    link.setName(b.fmt("link the vendored libraries for {s}", .{emulation}));
    const object = link.addPrefixedOutputFileArg("--lto-obj-path=", "cosmic-vendor.o");
    // A file, not arguments, which a failed step prints whole.
    var kept: std.ArrayList(u8) = .empty;
    for (vendor_symbols.lua ++ vendor_symbols.used ++ vendor_symbols.allocator) |name| kept.print(b.allocator, "--undefined={s}\n", .{name}) catch @panic("OOM");
    link.addFileArg2(b.addWriteFiles().add("vendor-symbols.rsp", kept.items), .{ .prefix = "@" });
    for (archives) |archive| link.addFileArg(archive);
    const out = b.allocator.alloc(std.Build.LazyPath, 2) catch @panic("OOM");
    out[0] = object;
    for (vendor_library_names, archives) |name, archive| {
        if (std.mem.eql(u8, name, "aws-lc-asm")) out[1] = archive;
    }
    return out;
}

/// The include directories of the vendored libraries' public headers, which
/// the core's own C reads to call into them, in the order a name is looked
/// up.
fn libraryIncludes(b: *std.Build, trees: vendor_libs.Sources) [8]std.Build.LazyPath {
    return [_]std.Build.LazyPath{
        trees.lua.path(b, "src"),
        trees.sqlite,
        trees.wuffs.path(b, "release/c"),
        trees.zstd.path(b, "lib"),
        trees.sha1dc,
        trees.mimalloc.path(b, "include"),
        trees.aws_lc.path(b, "include"),
        // [`core/bigint.c`] includes one header of AWS-LC's sources,
        // `crypto/fipsmodule/bn/internal.h`, for the arithmetic that is
        // constant in time, which no public header declares. The tree's
        // root holds only directories, so no header of a core/ name.
        trees.aws_lc,
    };
}

/// The tree's own C files a core compiles, in order, before its block
/// table: core_sources, the entry point, the startup hook -- the test
/// fixture's in a core built with `portable_startup_test_hooks` -- and
/// the test instruments, which the checked core alone carries (a failing
/// allocator, a count of the store's open statements), so no core that
/// ships has an allocator a program can make fail. (The raw namespace
/// calls those files add are in core_sources, every core's.)
fn ownCoreFiles(b: *std.Build, configuration: Configuration, portable_startup_test_hooks: bool) []const []const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    for (core_sources) |name| paths.append(b.allocator, b.fmt("core/{s}", .{name})) catch @panic("OOM");
    paths.appendSlice(b.allocator, &.{
        "core/entry.c",
        if (portable_startup_test_hooks) "test/portable/startup_hook.c" else "core/startup_hook.c",
        if (configuration.sanitize) "core/testing_checked.c" else "core/testing.c",
    }) catch @panic("OOM");
    if (configuration.sanitize) paths.append(b.allocator, "core/database_record.c") catch @panic("OOM");
    return paths.items;
}

/// A C file defining `cosmic_exec_mdwe_program`, the bytes of
/// core/exec_mdwe.c built for `target`'s architecture, and
/// `cosmic_exec_mdwe_size`: a freestanding static executable of about a
/// kilobyte, with no libc, compiler-rt, stack protector or sanitizer, as
/// it runs before anything could set those up. Not position-independent:
/// it lives for three system calls and an exec, reads no input but its
/// argv, and holds no secret ASLR would hide. The bytes are `#embed`ded
/// from beside the C file: zig 0.17 fails to read the dependency file of
/// a compile whose `#embed` is found on an include path.
fn execMdwe(b: *std.Build, target: std.Build.ResolvedTarget, own: *Own) std.Build.LazyPath {
    const helper = b.addExecutable(.{
        .name = "exec-mdwe",
        .root_module = b.createModule(.{
            .target = b.resolveTargetQuery(.{ .cpu_arch = target.result.cpu.arch, .os_tag = .linux, .abi = .none }),
            .optimize = .small,
            .strip = true,
            .link_libc = false,
            .stack_protector = false,
            .sanitize_c = .off,
            .pic = false,
        }),
    });
    helper.bundle_compiler_rt = false;
    helper.bundle_ubsan_rt = false;
    helper.entry = .{ .symbol_name = "_start" };
    own.add(helper.root_module, &.{"core/exec_mdwe.c"}, &(own_c ++ [_][]const u8{ "-ffreestanding", "-fno-builtin" }));
    const files = b.addWriteFiles();
    _ = files.addCopyFile(helper.getEmittedBin(), "exec-mdwe");
    return files.add("exec_mdwe_program.c",
        \\/* core/exec_mdwe.c's program, built beside this core (build.zig's execMdwe). */
        \\#include <stddef.h>
        \\#pragma clang diagnostic ignored "-Wc23-extensions"
        \\extern const unsigned char cosmic_exec_mdwe_program[];
        \\extern const size_t cosmic_exec_mdwe_size;
        \\const unsigned char cosmic_exec_mdwe_program[] = {
        \\#embed "exec-mdwe"
        \\};
        \\const size_t cosmic_exec_mdwe_size = sizeof cosmic_exec_mdwe_program;
        \\
    );
}

/// Tells a core's own C which core it is.
fn identify(b: *std.Build, mod: *std.Build.Module, target_record: Target, configuration: Configuration) void {
    mod.addCMacro("COSMIC_TARGET_ID", b.fmt("{d}", .{target_record.id}));
    mod.addCMacro("COSMIC_TARGET_NAME", b.fmt("\"{s}\"", .{target_record.name}));
    mod.addCMacro("COSMIC_CONFIGURATION_ID", b.fmt("{d}", .{configuration.id}));
    mod.addCMacro("COSMIC_CONFIGURATION_NAME", b.fmt("\"{s}\"", .{configuration.name}));
    mod.addCMacro("COSMIC_PORTABLE_REQUIRED_TARGET_MASK", b.fmt("UINT64_C({d})", .{requiredTargetMask()}));
    mod.addCMacro("COSMIC_PORTABLE_RELEASE_CONFIGURATION_ID", b.fmt("{d}", .{release_configuration.id}));
}

fn core(
    b: *std.Build,
    target_record: Target,
    configuration: Configuration,
    target: std.Build.ResolvedTarget,
    sources: Sources,
    vendor: []const std.Build.LazyPath,
    portable_startup_test_hooks: bool,
    native_coverage: NativeCoverage,
) *std.Build.Step.Compile {
    const mod = b.createModule(.{
        .target = target,
        .optimize = vendor_libs.coreOptimize(configuration),
        .link_libc = true,
        // The release cores are stripped. The checked core keeps its debug
        // information; [`debug_dir`] and the map's `-g0` keep it naming no
        // path of the build, so it too is the same bytes at any path.
        // A first link is stripped here too, though it keeps its debug
        // information (see `empty_map` below): zig 0.17 builds a link's
        // libc and compiler-rt stripped exactly when its root module is
        // (Compilation.compilerRtStrip), so both links of a core share
        // one build of them rather than building each twice.
        .strip = !configuration.sanitize,
        .sanitize_c = if (configuration.sanitize) .full else .off,
    });
    // The module the first link's empty block table is compiled in. For a
    // release core it is an unstripped module of its own, and that alone
    // keeps the link's debug information: zig 0.17 turns its global debug
    // format to DWARF when any module is unstripped (Compilation/Config.zig
    // `any_non_stripped`), which gives the core's own C its `-g` and keeps
    // the DWARF through the link. It needs a source to be linked at all,
    // and the table is that source; being data, it adds no block. Were
    // zig to change this, the table's symbols would be missing from the
    // link, or `coverage-map write` would fail for want of DWARF.
    // TODO: drop this module once zig keys the libc and compiler-rt it
    // builds for a link by something other than the root module's strip,
    // or keeps debug information under a setting of its own: each would
    // let the first link be unstripped at the root again. Until then a
    // zig that again built libc once per strip would only slow a cold
    // build, which nothing here notices.
    var empty_map = mod;
    if (native_coverage == .first_link and !configuration.sanitize) {
        empty_map = b.createModule(.{ .target = target, .strip = false });
        mod.addImport("debug_info", empty_map);
    }
    for (libraryIncludes(b, sources.vendored)) |dir| mod.addIncludePath(dir);
    // A Linux core carries core/exec_mdwe.c's program, built for its
    // architecture, as bytes core/spawn.c starts children from.
    if (target.result.os.tag == .linux) {
        mod.addCSourceFile(.{ .file = execMdwe(b, target, sources.own), .flags = &.{ "-std=c11", debug_dir, "-fno-lto" } });
        mod.addCMacro("COSMIC_EXEC_MDWE", "1");
    }
    // As archives (or, where LTO runs, what [`vendorLinked`] makes of
    // them), not `linkLibrary`, which would add each library's (empty)
    // tree of installed headers to the include path of every file here.
    for (vendor) |library| mod.addObjectFile(library);

    // `-fno-lto`: a native object LTO cannot see into. The coverage check
    // compares a core's two links block by block, and LTO inlines the core's
    // own C differently when the map beside it changes; the vendored
    // libraries, which hold the time, are optimized together, once, before
    // any core links them ([`vendorLinked`]).
    const core_flags = own_c ++ [_][]const u8{
        "-fno-lto",
    };
    // Only the core's own C is instrumented: the vendored libraries have
    // their own tests, and their blocks would outnumber the core's.
    const observed = [_][]const u8{
        "-fsanitize-coverage=inline-bool-flag,pc-table",
        "-DCOSMIC_NATIVE_COVERAGE",
    };
    const observed_flags = core_flags ++ observed;
    // COSMIC_CHECKED gives the checked core's own C its instruments:
    // core/memory.h's counted allocator and core/fault.h's fault points.
    // Every other core compiles both to the plain call they wrap.
    const checked_flags = core_flags ++ lua_checks ++ [_][]const u8{
        "-DCOSMIC_CHECKED",
    };
    const checked_observed_flags = checked_flags ++ observed;
    const own_flags: []const []const u8 = switch (native_coverage) {
        .off => if (configuration.sanitize) &checked_flags else &core_flags,
        .first_link, .map => if (configuration.sanitize) &checked_observed_flags else &observed_flags,
    };
    sources.own.add(mod, ownCoreFiles(b, configuration, portable_startup_test_hooks), own_flags);

    identify(b, mod, target_record, configuration);
    // Last, and uninstrumented, so both links hold the same blocks in the
    // same order: the table is data and adds none.
    switch (native_coverage) {
        .off => {},
        .first_link => sources.own.add(empty_map, &.{"core/coverage_map_empty.c"}, &.{ "-std=c11", debug_dir, "-fno-lto" }),
        // No debug information for the generated map: it is data, and its
        // file's name is its zig-cache output directory, new on every
        // relink, which would move the checked core's bytes with it.
        .map => |map| mod.addCSourceFile(.{ .file = map, .flags = &.{ "-std=c11", debug_dir, "-g0", "-fno-lto" } }),
    }

    vendor_libs.harden(b, mod, configuration, sources.vendored.config, true);
    const exe = b.addExecutable(.{
        .name = "cosmic-core",
        .root_module = mod,
    });
    // No LTO in the core's link: the vendored group had it already
    // ([`vendorLinked`]), the core's own C is `-fno-lto`, and with it on
    // zig would build libc as bitcode and optimize it at every link.
    exe.lto = .none;
    // A release core on Linux is a static PIE, so ASLR moves its code and
    // data as it moves the stack's; on macOS every executable is one.
    if (!configuration.sanitize and target.result.os.tag == .linux) exe.pie = true;
    // One section per function and per object, so the linker's garbage
    // collection (on by default in a release link) drops each unreachable
    // function rather than keeping a whole file's code for the one
    // function something calls: the parts of bzip2, AWS-LC and SQLite this
    // core never reaches. Mach-O links get the
    // same effect from subsections-via-symbols already.
    exe.link_function_sections = true;
    exe.link_data_sections = true;
    return exe;
}

/// The core for wasm32-wasi (internal/build/wasm.zig): the core's own C
/// that needs no process, socket or terminal, and core/wasm/ for the rest.
fn wasmCore(b: *std.Build, sources: Sources, trees: []const u8) *std.Build.Step.Compile {
    const configuration = release_configuration;
    const mod = b.createModule(.{
        .target = b.resolveTargetQuery(wasm.target.query),
        .optimize = vendor_libs.coreOptimize(configuration),
        .link_libc = true,
        .strip = true,
        .sanitize_c = .off,
    });
    for (libraryIncludes(b, sources.vendored)) |dir| mod.addIncludePath(dir);
    for (wasm.vendored(b, trees)) |library| mod.addObjectFile(library);
    for (wasm.libraries) |name| mod.linkSystemLibrary(name, .{});
    var paths: std.ArrayList([]const u8) = .empty;
    for (core_sources) |name| {
        if (wasm.keeps(name)) paths.append(b.allocator, b.fmt("core/{s}", .{name})) catch @panic("OOM");
    }
    paths.appendSlice(b.allocator, &.{ "core/testing.c", "core/coverage_map_empty.c", "core/wasm/entry.c", "core/wasm/memory.c", "core/wasm/process.c", "core/wasm/system.c" }) catch @panic("OOM");
    sources.own.add(mod, paths.items, &own_c);
    mod.addAssemblyFile(b.path("core/wasm/longjmp.s"));
    identify(b, mod, wasm.target, configuration);
    vendor_libs.harden(b, mod, configuration, sources.vendored.config, true);
    // By its path in the tree, where zig runs a compile: a flag that held
    // the checkout's own would compile every file again for each one.
    wasm.flagged(b, mod, &.{ "-include", "core/wasm/compat.h" });
    const exe = b.addExecutable(.{ .name = "cosmic-core", .root_module = mod });
    exe.link_function_sections = true;
    exe.link_data_sections = true;
    // As a Linux process's main thread has: Lua's C calls nest to a limit
    // set for one (LUAI_MAXCCALLS).
    exe.stack_size = 8 * 1024 * 1024;
    // What names this core where nothing can read its file: a host in a page
    // tells the program, which keys what it keeps by it.
    exe.build_id = .sha1;
    // Where the writer of a program says where in memory its database is,
    // and what a host in a page starts and resumes it by.
    mod.export_symbol_names = &.{
        "cosmic_wasm_program", "cosmic_wasm_start", "cosmic_wasm_resume", "cosmic_wasm_waiting",
    };
    return exe;
}

/// The kernel of a machine for the workers of a page (core/kernel/kernel.mjs), each
/// of which has an instance of it in one shared memory.
fn kernelWasm(b: *std.Build, own: *Own) *std.Build.Step.Compile {
    const mod = b.createModule(.{
        .target = b.resolveTargetQuery(.{
            .cpu_arch = .wasm32,
            .cpu_model = .{ .explicit = &std.Target.wasm.cpu.generic },
            .cpu_features_add = std.Target.wasm.featureSet(&.{ .atomics, .bulk_memory, .sign_ext }),
            .os_tag = .freestanding,
        }),
        .optimize = .fast,
        .strip = true,
        .sanitize_c = .off,
        .stack_protector = false,
    });
    // The instances would share one stack, so no function may use it.
    own.add(mod, &.{"core/kernel/kernel.c"}, &(own_c ++ .{"-Wframe-larger-than=0"}));
    const exe = b.addExecutable(.{ .name = "kernel", .root_module = mod });
    exe.entry = .disabled;
    exe.import_memory = true;
    exe.shared_memory = true;
    // As many as `memoryOf` of kernel.mjs makes.
    exe.initial_memory = 320 << 16;
    exe.max_memory = 320 << 16;
    mod.export_symbol_names = &.{
        "kernel_start", "kernel_end",   "kernel_pipe", "kernel_hold",  "kernel_drop",  "kernel_take", "kernel_place",
        "kernel_row",   "kernel_first", "kernel_done", "kernel_ready", "kernel_stamp", "kernel_rest",
    };
    return exe;
}

fn hostName(b: *std.Build) []const u8 {
    return hostTarget(b).name;
}

/// The host's architecture, OS and ABI, with the baseline CPU and the
/// OS's and libc's default versions: nothing detected on the build machine.
/// `b.graph.host` includes CPU features detected there.
///
/// Every tool the build runs on the host is built for this target, not
/// `b.graph.host`: a tool's bytes are part of the cache key of every step
/// that runs it. Built for the detected CPU, a tool would miss a cache
/// restored from a runner on other hardware on every such step; built for
/// the detected kernel and glibc versions, it would miss after every runner
/// image update. No core is built for it: the checked core is built for the
/// host's shipped target ([`hostTarget`]).
fn baselineHostTarget(b: *std.Build) std.Build.ResolvedTarget {
    const host = b.graph.host.result;
    return baselineTarget(b, .{
        .cpu_arch = host.cpu.arch,
        .cpu_model = .baseline,
        .os_tag = host.os.tag,
        .abi = host.abi,
    });
}

/// `query` resolved, refusing a CPU other than the one it declares: the
/// architecture's baseline where it names no model, else the explicit model
/// (the x86-64-v3 of the shipped x86_64 target, which the checked core is
/// built for) with at least the features it adds (the Armv8.2-A extensions
/// of the aarch64 Linux target). A host tool's bytes key the build's cache, and the checked
/// core runs on runners other than the one that built it, so a CPU detected
/// on this machine (`.native`) must never resolve here.
fn baselineTarget(b: *std.Build, query: std.Target.Query) std.Build.ResolvedTarget {
    const resolved = b.resolveTargetQuery(query);
    const expected = switch (query.cpu_model) {
        .explicit => |model| model,
        else => std.Target.Cpu.Model.baseline(
            resolved.result.cpu.arch,
            resolved.result.os,
        ),
    };
    if (resolved.result.cpu.model != expected)
        @panic("a host tool or the checked core resolved a CPU other than the one it declares");
    if (!resolved.result.cpu.features.isSuperSetOf(query.cpu_features_add))
        @panic("a host tool or the checked core resolved a CPU without the features it declares");
    return resolved;
}

fn hostTarget(b: *std.Build) Target {
    const host = b.graph.host.result;
    for (targets) |target| {
        // The shipped target this host runs: the one the bridge boots
        // with, and the one the checked core is built for. The host's ABI
        // is not matched: it names only the libc the build machine has
        // (gnu on a glibc runner, musl on Alpine, none on macOS), and every
        // shipped Linux core is static musl, which runs on either libc's
        // host.
        if (target.query.os_tag == host.os.tag and
            target.query.cpu_arch == host.cpu.arch) return target;
    }
    @panic("unsupported build host");
}
