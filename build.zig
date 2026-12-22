//! The C build: the core executable for each target, from the patched
//! vendor trees bin/zig writes first (internal/build/patch.tl).
//!
//!     bin/zig build cores     the core for all three targets
//!     bin/zig build boot      the host's release core, then the boot bridge
//!     bin/zig build boot -Dboot-cores=all
//!                             every release core, then the boot bridge
//!
//! Everything lands in the install prefix bin/zig hands it: the build
//! directory internal/build/paths.tl names. Run it through [`bin/zig`], which pins the
//! compiler and names zig's two caches, which every checkout shares
//! (internal/build/zig.tl): everything, vendored or the tree's own, compiles from
//! copies in the project cache, so a checkout at a path no build has seen
//! compiles nothing another has ([`Own`]).

const std = @import("std");
const builtin = @import("builtin");
const aws_lc_files = @import("internal/build/aws_lc.zig");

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

const Target = struct {
    /// Stable identifier used by portable artifact records. Never renumber.
    id: u32,
    /// The name the database and the build directory's `bin/` use.
    name: []const u8,
    /// The pair printed by `uname -s` and `uname -m` on this target.
    uname_os: []const u8,
    uname_arch: []const u8,
    query: std.Target.Query,
};

const Configuration = struct {
    /// Stable identifier used by portable artifact records. Never renumber.
    id: u32,
    name: []const u8,
    sanitize: bool,
};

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

const release_configuration = Configuration{ .id = 1, .name = "release", .sanitize = false };
const sanitized_configuration = Configuration{ .id = 2, .name = "sanitized", .sanitize = true };

const targets = [_]Target{
    // x86-64-v3 (AVX2, FMA, BMI1/2, F16C, LZCNT, MOVBE: Intel Haswell 2013,
    // AMD Excavator 2015 or newer), not the architecture's baseline, so the
    // numeric kernels compile to wide vectors and fused multiply-add with
    // no runtime dispatch. The launcher refuses an older CPU by name
    // ([`internal/build/launcher.tl`]) instead of letting the core die with SIGILL.
    .{ .id = 1, .name = "x86_64-linux-musl", .uname_os = "Linux", .uname_arch = "x86_64", .query = .{
        .cpu_arch = .x86_64,
        .cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64_v3 },
        .os_tag = .linux,
        .abi = .musl,
    } },
    // The aarch64 Linux core is built for Armv8.2-A with the dot-product
    // and half-precision float extensions (Arm Cortex-A55 and A75, 2017,
    // Neoverse N1, AWS Graviton2 or newer; not a Raspberry Pi 4 or an
    // older core), so the int8 and fp16 kernels can use `sdot` and fp16
    // vector arithmetic, and atomics are single LSE instructions, with no
    // runtime dispatch. The launcher refuses an older CPU by name. The
    // model is the generic one with the features added, not a named core
    // such as cortex_a76: the code is then not scheduled for one chip.
    // `v8_2a` brings in v8.1a (LSE atomics, rounding doubling multiply
    // add, CRC32, PAN, VHE) and the 8.2 cache and RAS hints; `dotprod`
    // and `fullfp16` are the optional 8.2 extensions this adds. The
    // cryptographic extensions stay off, since they are optional.
    // The aarch64 macOS core keeps the baseline, Apple M1.
    .{ .id = 2, .name = "aarch64-linux-musl", .uname_os = "Linux", .uname_arch = "aarch64", .query = .{
        .cpu_arch = .aarch64,
        .cpu_model = .{ .explicit = &std.Target.aarch64.cpu.generic },
        .cpu_features_add = std.Target.aarch64.featureSet(&.{ .v8_2a, .dotprod, .fullfp16 }),
        .os_tag = .linux,
        .abi = .musl,
    } },
    .{ .id = 3, .name = "aarch64-macos", .uname_os = "Darwin", .uname_arch = "arm64", .query = .{
        .cpu_arch = .aarch64,
        .os_tag = .macos,
        .abi = .none,
    } },
};

/// Lua's own sources, minus the two that hold a `main` and the unopened
/// standard libraries.
const lua_sources = [_][]const u8{
    "lapi.c",     "lauxlib.c",  "lbaselib.c", "lcode.c",
    "lcorolib.c", "lctype.c",   "ldebug.c",   "ldo.c",
    "ldump.c",    "lfunc.c",    "lgc.c",      "llex.c",
    "lmathlib.c", "lmem.c",     "loadlib.c",  "lobject.c",
    "lopcodes.c", "lparser.c",  "lstate.c",   "lstring.c",
    "lstrlib.c",  "ltable.c",   "ltablib.c",  "ltm.c",
    "lundump.c",  "lutf8lib.c", "lvm.c",      "lzio.c",
};

/// The checked core also turns on Lua's own internal assertions and its C
/// API checks, which catch a binding that misuses the Lua stack -- a buffer
/// popped out from under itself, a pointer to a string no longer on the
/// stack -- where UBSan sees nothing wrong. Lua's headers change with
/// them, so the core's own C gets them too.
const lua_checks = [_][]const u8{ "-DLUAI_ASSERT", "-DLUA_USE_APICHECK" };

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
/// Every C compile's debug information names its directory `.` rather
/// than the tree root of whichever build first compiled it: zig's object
/// cache does not key an object by the cwd, so a cached object would
/// carry an old checkout's path into the checked core, which keeps its
/// debug information, and move its bytes (and every checked verdict's
/// key) from one build to the next.
///
/// Two paths of the build are left in the checked core. One is musl's
/// (the TODO below). The other is the vendored trees' own paths, under
/// the project cache's `cosmic-vendor/`, in their `assert` strings and
/// type names. Each directory is named by its contents, so those paths
/// are the same from every checkout at one cache path, which CI's is
/// (COSMIC_ZIG_CACHE_SEED); a checkout's own `zig-cache`, in its build
/// directory, names that
/// checkout, as run-local's does.
// TODO: compile musl's debug information with `.` for its directory,
// or strip it alone, once zig's libc build takes our flags (zig 0.17
// builds it in the global cache with none of ours, keyed without the
// cwd): each musl unit names the tree root of whichever checkout first
// built libc into zig-global, so the checked core's bytes are not the
// same from every checkout, and ci/orchestration.tl cannot
// hold every unit's DW_AT_comp_dir to `.`. No verdict's key moves with
// it: a core carrying DWARF is keyed by its image, which leaves the
// debug sections out (internal/build/core_image.tl). Building from a fixed cwd
// (bin/zig starting zig elsewhere than the tree) would do it now, at
// the cost of every relative path bin/zig and build.zig take.
const debug_dir = "-fdebug-compilation-dir=.";
const own_c = [_][]const u8{ "-std=c11", debug_dir } ++ own_warnings;

/// c-ares's sources that hold code on at least one target here. Its own
/// thread support (CARES_THREADS) is never built -- the core drives one
/// poll loop itself -- so the event-thread backends under event/ (epoll,
/// kqueue, poll, select, the wake pipe) compile to nothing and are left
/// out, as are the Windows-only (windows_port.c, ares_sysconfig_win.c,
/// ares_getenv.c) and Android-only (ares_android.c) files.
/// ares_sysconfig_mac.c holds code on macOS only. See ares_config.h and
/// the SystemConfiguration shim in core/darwin-compat/.
const cares_sources = [_][]const u8{
    "ares_addrinfo2hostent.c",
    "ares_addrinfo_localhost.c",
    "ares_cancel.c",
    "ares_close_sockets.c",
    "ares_conn.c",
    "ares_cookie.c",
    "ares_data.c",
    "ares_destroy.c",
    "ares_free_hostent.c",
    "ares_free_string.c",
    "ares_freeaddrinfo.c",
    "ares_getaddrinfo.c",
    "ares_gethostbyaddr.c",
    "ares_gethostbyname.c",
    "ares_getnameinfo.c",
    "ares_hosts_file.c",
    "ares_init.c",
    "ares_library_init.c",
    "ares_metrics.c",
    "ares_options.c",
    "ares_parse_into_addrinfo.c",
    "ares_process.c",
    "ares_qcache.c",
    "ares_query.c",
    "ares_search.c",
    "ares_send.c",
    "ares_set_socket_functions.c",
    "ares_socket.c",
    "ares_sortaddrinfo.c",
    "ares_strerror.c",
    "ares_sysconfig.c",
    "ares_sysconfig_files.c",
    "ares_sysconfig_mac.c",
    "ares_timeout.c",
    "ares_update_servers.c",
    "ares_version.c",
    "dsa/ares_array.c",
    "dsa/ares_htable.c",
    "dsa/ares_htable_asvp.c",
    "dsa/ares_htable_dict.c",
    "dsa/ares_htable_strvp.c",
    "dsa/ares_htable_szvp.c",
    "dsa/ares_htable_vpstr.c",
    "dsa/ares_htable_vpvp.c",
    "dsa/ares_llist.c",
    "dsa/ares_slist.c",
    "event/ares_event_configchg.c",
    "event/ares_event_thread.c",
    "inet_net_pton.c",
    "inet_ntop.c",
    "legacy/ares_create_query.c",
    "legacy/ares_expand_name.c",
    "legacy/ares_expand_string.c",
    "legacy/ares_fds.c",
    "legacy/ares_getsock.c",
    "legacy/ares_parse_a_reply.c",
    "legacy/ares_parse_aaaa_reply.c",
    "legacy/ares_parse_caa_reply.c",
    "legacy/ares_parse_mx_reply.c",
    "legacy/ares_parse_naptr_reply.c",
    "legacy/ares_parse_ns_reply.c",
    "legacy/ares_parse_ptr_reply.c",
    "legacy/ares_parse_soa_reply.c",
    "legacy/ares_parse_srv_reply.c",
    "legacy/ares_parse_txt_reply.c",
    "legacy/ares_parse_uri_reply.c",
    "record/ares_dns_mapping.c",
    "record/ares_dns_multistring.c",
    "record/ares_dns_name.c",
    "record/ares_dns_parse.c",
    "record/ares_dns_record.c",
    "record/ares_dns_write.c",
    "str/ares_buf.c",
    "str/ares_str.c",
    "str/ares_strsplit.c",
    "util/ares_iface_ips.c",
    "util/ares_math.c",
    "util/ares_rand.c",
    "util/ares_threads.c",
    "util/ares_timeval.c",
    "util/ares_uri.c",
};

/// curl's sources that hold code under core/curl_config.h on at least
/// one target here. What vendor/curl's PIN prunes (every non-HTTP(S)
/// protocol, every TLS backend but OpenSSL's, NTLM/Kerberos/SASL, the
/// Windows- and AmigaOS-only files) is not named, and neither is any
/// file the configuration empties: cookies, HSTS, Alt-Svc, DoH, .netrc,
/// PSL, the GSSAPI/SSPI/NTLM/AWS/HTTP-signature auth files, the
/// threaded and getaddrinfo resolvers (c-ares resolves), and the Apple
/// helpers. hostcheck.c is in: curl's OpenSSL backend matches the host
/// name against the certificate itself, with Curl_cert_hostcheck. A
/// file that becomes non-empty after a curl_config.h change has to be
/// added back, or the link says which symbol it misses.
///
/// `socks.c` is in, despite SOCKS proxying being out of scope: its
/// `Curl_cft_socks_proxy`/`Curl_cf_socks_proxy_insert_after` are
/// referenced unconditionally by `cf-setup.c`/`curl_trc.c` (the proxy
/// connection filter chain is wired up generically, whichever proxy
/// type ends up chosen at runtime) -- HTTP proxying through
/// HTTPS_PROXY, the thing this tree actually wants, needs the same
/// file present to link, whether or not a caller ever asks for a
/// `socks5://` proxy URL. `vquic/vquic.c` is in for the same reason:
/// `Curl_conn_may_http3` is referenced from `http.c`/
/// `cf-https-connect.c` regardless of HTTP/3 support; without
/// `USE_NGTCP2`/`USE_NGHTTP3`/`USE_QUICHE` defined (none are, and none
/// of those libraries are vendored) the file's own `#else` branch
/// compiles to a five-line stub that always returns
/// `CURLE_NOT_BUILT_IN`.
const curl_sources = [_][]const u8{
    "api.c",
    "bufq.c",
    "bufref.c",
    "cf-h1-proxy.c",
    "cf-haproxy.c",
    "cf-https-connect.c",
    "cf-ip-happy.c",
    "cf-setup.c",
    "cf-socket.c",
    "cfilters.c",
    "conncache.c",
    "connect.c",
    "content_encoding.c",
    "creds.c",
    "cshutdn.c",
    "curl_addrinfo.c",
    "curl_memrchr.c",
    "curl_share.c",
    "curl_trc.c",
    "curlx/base64.c",
    "curlx/dynbuf.c",
    "curlx/inet_ntop.c",
    "curlx/inet_pton.c",
    "curlx/nonblock.c",
    "curlx/strcopy.c",
    "curlx/strdup.c",
    "curlx/strerr.c",
    "curlx/strparse.c",
    "curlx/timediff.c",
    "curlx/timeval.c",
    "curlx/wait.c",
    "curlx/warnless.c",
    "curlx/win32-fopen.c",
    "cw-out.c",
    "cw-pause.c",
    "dynhds.c",
    "easy.c",
    "easygetopt.c",
    "easyoptions.c",
    "escape.c",
    "formdata.c",
    "frzn_strs.c",
    "getenv.c",
    "getinfo.c",
    "hash.c",
    "headers.c",
    "hmac.c",
    "http.c",
    "http1.c",
    "http2.c",
    "http_chunks.c",
    "http_digest.c",
    "http_proxy.c",
    "idn.c",
    "if2ip.c",
    "llist.c",
    "md5.c",
    "mime.c",
    "mprintf.c",
    "multi.c",
    "multi_ev.c",
    "multi_ntfy.c",
    "parsedate.c",
    "peer.c",
    "progress.c",
    "protocol.c",
    "proxy.c",
    "ptrarray.c",
    "rand.c",
    "ratelimit.c",
    "request.c",
    "select.c",
    "sendf.c",
    "setopt.c",
    "sha256.c",
    "slist.c",
    "socketpair.c",
    "socks.c",
    "splay.c",
    "strcase.c",
    "strequal.c",
    "strerror.c",
    "transfer.c",
    "u32_ptrset.c",
    "u8_strset.c",
    "uint-bset.c",
    "uint-spbset.c",
    "uint-table.c",
    "url.c",
    "urlapi.c",
    "vauth/cram.c",
    "vauth/digest.c",
    "vauth/vauth.c",
    "vdns/asyn-ares.c",
    "vdns/asyn-base.c",
    "vdns/cf-dns.c",
    "vdns/dnscache.c",
    "vdns/hostip.c",
    "version.c",
    "vquic/vquic.c",
    "vtls/cipher_suite.c",
    "vtls/hostcheck.c",
    "vtls/keylog.c",
    "vtls/openssl.c",
    "vtls/vtls.c",
    "vtls/vtls_config.c",
    "vtls/vtls_scache.c",
    "vtls/x509asn1.c",
    "ws.c",
};

const core_sources = [_][]const u8{
    "assertions.c",
    "bigint.c",
    "boot.c",
    "cache_owner.c",
    "cipher.c",
    "coverage.c",
    "compress.c",
    "crypto.c",
    "environment.c",
    "errnos.c",
    "executable.c",
    "hash.c",
    "html.c",
    "http.c",
    "json.c",
    "xml.c",
    "namespace_calls.c",
    "sign.c",
    "protobuf.c",
    "regex.c",
    "socket.c",
    "sqlite.c",
    "store.c",
    "strnlen.c",
    "surface.c",
    "sandbox_root.c",
    "sandbox_rules.c",
    "spawn.c",
    "syscalls.c",
    "syscalls_fs.c",
    "text.c",
    "tls.c",
    "trust.c",
    "vector.c",
    "vfs.c",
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
/// (ci/place_tree.tl). A copy sits in a directory named by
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
/// scan to the compiler's own list, in `analyze`.
///
/// Only a quoted `#include` of a name is followed: one of a macro, a
/// `..` path, or an angle-bracket name that is a header of core/ fails the
/// build, naming the line. Debug information names the copy, which is
/// there to read, and whose path ends in the tree's own (`.../core/x.c`):
/// [`core/coverage_map.zig`] maps a line back to the tree by it. The
/// checked core's sanitizer names the tree's `core/x.c` (`checked_flags`)
/// -- except in an unnamed type's name, which holds the copy's path, so
/// the core's own C names its types -- and the analyzer reads the tree's
/// own files (`analyze`).
// TODO: name the tree's file in a compile's error, not its copy in the
// cache: clang has no flag remapping a diagnostic's path, so bin/zig
// would rewrite zig's output, `<cache>/o/<digest>/` to the tree's root.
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
        for (closed.files) |name| _ = files.addCopyFile(b.path(name), name);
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
    const config = configHeaders(b);
    const own = Own.init(b);

    const trees = patchedTrees(b);
    const lua = patched(b, trees, "lua");
    const sqlite = patched(b, trees, "sqlite");
    const sqlite_ext = patched(b, trees, "sqlite-ext");
    const miniz = patched(b, trees, "miniz");
    const monocypher = patched(b, trees, "monocypher");
    const nanopb = patched(b, trees, "nanopb");
    const bzip2 = patched(b, trees, "bzip2");
    const xz = patched(b, trees, "xz");
    const zstd = patched(b, trees, "zstd");
    const cares = patched(b, trees, "cares");
    const curl = patched(b, trees, "curl");
    const yyjson = patched(b, trees, "yyjson");
    const simdutf = patched(b, trees, "simdutf");
    const expat = patched(b, trees, "expat");
    const sha1dc = patched(b, trees, "sha1dc");
    const mimalloc = patched(b, trees, "mimalloc");
    const aws_lc = patched(b, trees, "aws-lc");

    // The patched copies land in the build directory's vendor/.
    const vendored = b.step("vendor", "write the patched vendor trees");
    for ([_]struct { []const u8, std.Build.LazyPath }{
        .{ "lua", lua },               .{ "sqlite", sqlite },
        .{ "miniz", miniz },           .{ "bzip2", bzip2 },
        .{ "xz", xz },                 .{ "cares", cares },
        .{ "curl", curl },             .{ "yyjson", yyjson },
        .{ "sqlite-ext", sqlite_ext }, .{ "zstd", zstd },
        .{ "expat", expat },           .{ "monocypher", monocypher },
        .{ "nanopb", nanopb },         .{ "simdutf", simdutf },
        .{ "sha1dc", sha1dc },         .{ "mimalloc", mimalloc },
        .{ "aws-lc", aws_lc },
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
    const sources: Sources = .{ .own = own, .lua = lua, .sqlite = sqlite, .sqlite_ext = sqlite_ext, .miniz = miniz, .monocypher = monocypher, .nanopb = nanopb, .bzip2 = bzip2, .xz = xz, .zstd = zstd, .cares = cares, .curl = curl, .yyjson = yyjson, .simdutf = simdutf, .expat = expat, .sha1dc = sha1dc, .mimalloc = mimalloc, .aws_lc = aws_lc, .config = config };

    const host_name = hostName(b);
    // Every target's release vendor libraries, as a prerelease publishes them
    // (internal/build/vendor_libs.tl packs them).
    const vendor_libs = b.step("vendor-libs", "build every target's release vendor libraries into vendor-libs/");
    // With the manifest of the patched trees they were compiled from, which
    // their key is read from.
    const vendor_manifest = b.addWriteFiles().add("vendor-libs-manifest.tsv", trees);
    vendor_libs.dependOn(&b.addInstallFile(vendor_manifest, "vendor-libs-manifest.tsv").step);
    // A bundle of the host's, unpacked and checked by bin/zig, which the
    // host's release core links in place of compiling them.
    const prebuilt_dir = b.option([]const u8, "vendor-libs", "a directory of the host's prebuilt release vendor libraries; bin/zig passes it");
    // What installs the host's release core, set below: hostTarget admits
    // only a host among `targets`.
    var host_core: *std.Build.Step = undefined;
    for (targets) |t| {
        // The zstd decode stub of this target ([`unzstdStub`]), built
        // apart from the core and installed beside it. Only the host's is
        // a step of `boot`, which the loop of a checkout needs and the
        // stub's test reads; `cores` builds every target's.
        const stub = unzstdStub(b, own, t, zstd);
        const stub_out = b.addInstallFile(
            stub.getEmittedBin(),
            b.fmt("core/{s}/cosmic-unzstd", .{t.name}),
        );
        cores.dependOn(&stub_out.step);
        if (std.mem.eql(u8, t.name, host_name)) boot.dependOn(&stub_out.step);

        const resolved = b.resolveTargetQuery(t.query);
        const compiled = vendorLibraries(b, t, release_configuration, resolved, sources);
        for (compiled) |library| {
            const lib_out = b.addInstallFile(
                library.getEmittedBin(),
                b.fmt("vendor-libs/{s}/lib{s}.a", .{ t.name, library.name }),
            );
            vendor_libs.dependOn(&lib_out.step);
        }
        const vendor = vendorLinked(b, resolved, release_configuration, if (prebuilt_dir != null and std.mem.eql(u8, t.name, host_name))
            prebuiltVendor(b, prebuilt_dir.?)
        else
            emitted(b, compiled));
        const exe = observedCore(b, mapper, cores, t, release_configuration, resolved, sources, vendor);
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
            const bridge = bootBridge(b, exe, target_records, seed, t.name, "--stage", all);
            bridge.step.dependOn(vendored);
            // The assembly reads every raw core and the carried database
            // beside them, and writes the tool last: a boot interrupted
            // or failing before then leaves the previous tool, and the
            // next boot stages again. A host-only boot reads the host's
            // alone, which is all it waits for: it puts a placeholder
            // where each other core goes ([`internal/build/boot.tl`]), and the
            // other cores are not built.
            const assembly = bootBridge(b, exe, target_records, seed, t.name, "--assemble", all);
            assembly.step.dependOn(&bridge.step);
            assembly.step.dependOn(if (all) cores else &out.step);
            boot.dependOn(&assembly.step);
        }
    }

    // A fourth core, checked for undefined behavior: same sources, built
    // for the host's shipped target only, and installed beside the release
    // cores. Its portable artifact still carries an entry for each of the
    // three required release targets, plus this host's configuration-2 entry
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
    // ([`harden`] adds it to the checked core's include path, on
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
    const analyzed = b.step("analyze", "run the static analyzer over the tree's own C");
    analyze(b, analyzed, sources);
    // The checked build is where CI already looks for what the release
    // build would only do quietly; the analyzer's findings are the same
    // kind of thing, found without running anything.
    sanitized.dependOn(analyzed);
    const checked_target = hostTarget(b);
    const checked_host = baselineTarget(b, checked_target.query);
    const checked_vendor = emitted(b, vendorLibraries(b, checked_target, sanitized_configuration, checked_host, sources));
    const checked = observedCore(b, mapper, sanitized, checked_target, sanitized_configuration, checked_host, sources, checked_vendor);
    const checked_install = b.addInstallFile(
        checked.getEmittedBin(),
        "sanitized/cosmic-core",
    );
    const checked_name = b.fmt("sanitized-{s}", .{checked_target.name});
    const checked_records = generated.add("sanitized-targets.tsv", b.fmt(
        "{s}{s}",
        .{ records, targetRecord(b, checked_target, sanitized_configuration, checked_name) },
    ));
    const checked_records_install = b.addInstallFile(
        checked_records,
        "sanitized/targets.tsv",
    );
    // Its tool carries the release cores the boot's does (`-Dboot-cores`),
    // so a host-only one waits for the host's alone.
    // TODO: split this boot into a stage and an assembly as the release
    // one is, once a cold `bin/zig build sanitized` shows the checked core
    // linked well before the cores it waits for: nothing measures that yet.
    const checked_boot = b.addRunArtifact(checked);
    checked_boot.addArg("--boot");
    checked_boot.addDirectoryArg2(b.path("."), .{});
    checked_boot.addDirectoryArg2(seed, .{});
    if (boot_cores == .host) checked_boot.addArg("--host-only");
    checked_boot.addArg(checked_target.name);
    checked_boot.addFileArg2(target_records, .{});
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
    checked_boot.step.dependOn(vendored);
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
    // The decoder as the core's zstd is built ([`vendorLibraries`]), with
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
    "If it names a syntax error, a file of internal/build/seed.txt uses syntax the release in ci/cosmic-driver.pin " ++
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
    compile.addFileInput(b.path("ci/cosmic-driver.pin"));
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
fn bootBridge(b: *std.Build, exe: *std.Build.Step.Compile, target_records: std.Build.LazyPath, seed: std.Build.LazyPath, host: []const u8, mode: []const u8, all: bool) *std.Build.Step.Run {
    const run = b.addRunArtifact(exe);
    run.addArg("--boot");
    run.addDirectoryArg2(b.path("."), .{});
    run.addDirectoryArg2(seed, .{});
    // `--host-only` leads the mode ([`internal/build/boot.tl`]): the records are
    // the same, but the cores are the host's alone.
    if (!all) run.addArg("--host-only");
    run.addArg(mode);
    run.addArg(host);
    run.addFileArg2(target_records, .{});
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

/// The patched copy of one vendored library, as a directory the core's
/// sources are read from: the one `trees`, the manifest bin/zig wrote,
/// names for it. Its contents are its name, so nothing under it is
/// watched.
fn patched(b: *std.Build, trees: []const u8, name: []const u8) std.Build.LazyPath {
    var lines = std.mem.splitScalar(u8, trees, '\n');
    while (lines.next()) |line| {
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
        if (std.mem.eql(u8, line[0..tab], name)) {
            return b.graph.cwdRelativePath(line[tab + 1 ..]);
        }
    }
    std.debug.print("build.zig: the patched trees' manifest names no {s}\n", .{name});
    std.process.exit(1);
}

/// Clang's static analyzer, the one `bin/zig cc` carries, over every C
/// file of this tree's own that a core is built from, with the includes,
/// defines and warnings those builds use: a finding fails the step. The
/// vendored libraries are not analyzed; their findings are theirs. It reads
/// them for the host's shipped target ([`hostTarget`]), as the checked core
/// is built: zig's native target would take the build machine's libc
/// (glibc on a glibc runner), which no core links, and whose headers hide
/// what musl's declare, so a file passed `cosmic fix` (which analyzes for
/// x86_64-linux-musl, internal/build/c/init.tl) and failed here alone.
fn analyze(
    b: *std.Build,
    step: *std.Build.Step,
    sources: Sources,
) void {
    const extra = [_][]const u8{
        "entry.c", "startup_hook.c", "testing.c", "testing_checked.c", "unzstd.c",
    };
    for (core_sources ++ extra) |file| {
        // -S, not -c: `zig cc` would take the analyzer's report for an
        // object and try to link it; as assembly it is left alone.
        const run = zigCommand(b, &.{ "cc", "-S", "--analyze", "-Xanalyzer", "-analyzer-werror" });
        run.setName(b.fmt("analyze core/{s}", .{file}));
        // A target's name is also its `zig cc` triple. Its CPU model and
        // features are left out, as `cosmic fix` leaves them: no own C
        // branches on them, only on the architecture the name keeps.
        run.addArgs(&.{ "-target", hostTarget(b).name });
        addSyntaxFlags(b, run, sources);
        run.addArg("-o");
        _ = run.addOutputFileArg2(b.fmt("{s}.analysis", .{file}), .{});
        // The tree's own file, so a finding names it: a file argument's
        // key is its path under the build root and its contents, the same
        // from every checkout, where a compile's is its absolute path.
        const path = b.fmt("core/{s}", .{file});
        run.addFileArg2(b.path(path), .{});
        // The tree's headers it includes are inputs too: an include
        // directory's key is its path, not what it holds. closureChecks
        // holds the list to what the compiler reads.
        for (sources.own.closure(path).files) |included| run.addFileInput(b.path(included));
        step.dependOn(&run.step);
    }
    closureChecks(b, step, sources);
}

/// The flags the analyzer and the closure check read the tree's own C
/// with: the warnings, defines and include directories a core is built
/// with, but for the tree's own, which a file finds beside it.
fn addSyntaxFlags(b: *std.Build, run: *std.Build.Step.Run, sources: Sources) void {
    run.addArgs(&own_c);
    // `zig cc` passes options the analyzer has no use for.
    run.addArg("-Wno-unused-command-line-argument");
    run.addArgs(&.{
        "-DLUA_USE_POSIX",
        "-DMINIZ_NO_ZLIB_COMPATIBLE_NAMES",
        "-DCOSMIC_TARGET_ID=1",
        "-DCOSMIC_TARGET_NAME=\"analyze\"",
        "-DCOSMIC_CONFIGURATION_ID=1",
        "-DCOSMIC_CONFIGURATION_NAME=\"analyze\"",
        b.fmt("-DCOSMIC_PORTABLE_REQUIRED_TARGET_MASK=UINT64_C({d})", .{requiredTargetMask()}),
        b.fmt("-DCOSMIC_PORTABLE_RELEASE_CONFIGURATION_ID={d}", .{release_configuration.id}),
    });
    for (libraryIncludes(b, sources)) |dir| run.addDirectoryArg2(dir, .{ .prefix = "-I" });
}

/// Every C file of the tree a core, a check or a helper is built from.
const closure_checked = [_][]const u8{
    "core/entry.c",                     "core/startup_hook.c",
    "core/testing.c",                   "core/testing_checked.c",
    "core/coverage_map_empty.c",        "core/strnlen_test.c",
    "core/environment_test.c",          "test/portable/format_test.c",
    "core/cache_owner_test.c",          "test/portable/startup_hook.c",
    "test/portable/launcher_payload.c", "test/portable/launcher_socket_fd.c",
    "core/unzstd.c",
};

/// What a copy of a C file holds ([`Own`]) against what the compiler
/// reads: `zig cc -MM` lists the headers of the tree a file includes, and
/// each must be in the copy's closure, or the file would compile from a
/// copy that lacks one -- an error where the header is missing, but a
/// stale object where another header of the same name is found. It runs
/// for the host's target and the other cores' (their `#if` branches keep
/// different includes) and the checked core's defines, over every C file a
/// core is built from.
fn closureChecks(b: *std.Build, step: *std.Build.Step, sources: Sources) void {
    const checker = b.addExecutable(.{
        .name = "closure-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("internal/build/closure_check.zig"),
            .target = baselineHostTarget(b),
            .optimize = .debug,
        }),
    });
    const variants = [_]struct { name: []const u8, flags: []const []const u8 }{
        .{ .name = "host", .flags = &.{} },
        .{ .name = "aarch64-linux-musl", .flags = &.{ "-target", "aarch64-linux-musl" } },
        .{ .name = "aarch64-macos", .flags = &.{ "-target", "aarch64-macos" } },
        .{ .name = "checked", .flags = &.{ "-DCOSMIC_CHECKED", "-DLUAI_ASSERT", "-DLUA_USE_APICHECK" } },
    };
    var paths: std.ArrayList([]const u8) = .empty;
    for (core_sources) |name| paths.append(b.allocator, b.fmt("core/{s}", .{name})) catch @panic("OOM");
    paths.appendSlice(b.allocator, &closure_checked) catch @panic("OOM");
    for (variants) |variant| for (paths.items) |path| {
        const deps = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-MM" });
        deps.addArgs(variant.flags);
        addSyntaxFlags(b, deps, sources);
        // A file outside core/ finds core/'s headers as its copy does, by
        // the header beside it that includes them. Each path of the tree
        // is a lazy one, resolved where the tree is when the step runs: zig
        // reuses a configured graph from another checkout (its key holds no
        // build root), so a string naming the root would name that one.
        if (!std.mem.startsWith(u8, path, "core/")) deps.addDirectoryArg2(b.path("core"), .{ .prefix = "-I", .make_absolute = true });
        deps.addArg("-MF");
        const list = deps.addOutputFileArg2(b.fmt("{s}-{s}.d", .{ variant.name, std.fs.path.basename(path) }), .{});
        deps.addFileArg2(b.path(path), .{ .make_absolute = true });
        // The headers it reads are no input of this step, so it asks again
        // each run; the check below stands on the list.
        deps.has_side_effects = true;
        const check = b.addRunArtifact(checker);
        check.addFileArg2(b.path(path), .{ .make_absolute = true });
        check.addArg(path);
        check.addFileArg2(list, .{});
        check.addArgs(sources.own.closure(path).files);
        step.dependOn(&check.step);
    };
}

/// The configuration headers the vendored libraries read from core/, each
/// copied into a directory of its own in the zig cache, named by its
/// contents (see the head of `build`). A module's include directory is
/// part of every compile's flags, so a directory holding more than a
/// module needs moves that module's compiles when it changes.
const ConfigHeaders = struct {
    ares: std.Build.LazyPath,
    curl: std.Build.LazyPath,
    xz: std.Build.LazyPath,
    expat: std.Build.LazyPath,
    darwin_compat: std.Build.LazyPath,
    /// The checked core's libc headers on Linux (see [`harden`]).
    checked_libc: std.Build.LazyPath,
};

fn configHeaders(b: *std.Build) ConfigHeaders {
    return .{
        .ares = configFile(b, "core/ares_config.h"),
        .curl = configFile(b, "core/curl_config.h"),
        .xz = configFile(b, "core/xz_config/config.h"),
        .expat = configFile(b, "core/expat_config.h"),
        .darwin_compat = darwinCompat(b).path(b, "darwin-compat"),
        .checked_libc = checkedLibc(b).path(b, "checked-libc"),
    };
}

/// A directory holding the tree's `path`, a header, by its basename.
fn configFile(b: *std.Build, path: []const u8) std.Build.LazyPath {
    const copies = b.addWriteFiles();
    _ = copies.addCopyFile(b.path(path), std.fs.path.basename(path));
    return copies.getDirectory();
}

fn checkedLibc(b: *std.Build) std.Build.LazyPath {
    const copies = b.addWriteFiles();
    _ = copies.addCopyDirectory(b.path("core/checked-libc"), "checked-libc", .{});
    return copies.getDirectory();
}

fn darwinCompat(b: *std.Build) std.Build.LazyPath {
    const copies = b.addWriteFiles();
    _ = copies.addCopyDirectory(b.path("core/darwin-compat"), "darwin-compat", .{});
    return copies.getDirectory();
}

/// The vendored trees every core is built from.
const Sources = struct {
    /// The tree's own C, from its copies.
    own: *Own,
    lua: std.Build.LazyPath,
    sqlite: std.Build.LazyPath,
    /// SQLite's own extensions, from its source tree's ext/misc/.
    sqlite_ext: std.Build.LazyPath,
    miniz: std.Build.LazyPath,
    monocypher: std.Build.LazyPath,
    nanopb: std.Build.LazyPath,
    bzip2: std.Build.LazyPath,
    xz: std.Build.LazyPath,
    zstd: std.Build.LazyPath,
    cares: std.Build.LazyPath,
    curl: std.Build.LazyPath,
    yyjson: std.Build.LazyPath,
    simdutf: std.Build.LazyPath,
    expat: std.Build.LazyPath,
    /// SHA-1 with collision detection, for cosmic.hash's sha1dc.
    sha1dc: std.Build.LazyPath,
    /// mimalloc, the Linux cores' malloc ([`vendorLibraries`]).
    mimalloc: std.Build.LazyPath,
    /// AWS-LC: TLS with post-quantum key exchange, and the core's
    /// hashes, ciphers, signatures and big integers ([`vendorLibraries`]).
    aws_lc: std.Build.LazyPath,
    /// The configuration headers the libraries read from core/, copied
    /// into the zig cache (see the head of `build`).
    config: ConfigHeaders,
};

/// A core that observes its own C: linked first with an empty block table
/// and its debug information, which [`core/coverage_map.zig`] reads to write
/// the table, then linked again carrying it. The table is indexed by block,
/// so it is only true of a second link holding the first's blocks in the
/// first's order; `checks` gains the step that holds it to that.
fn observedCore(
    b: *std.Build,
    mapper: *std.Build.Step.Compile,
    checks: *std.Build.Step,
    target_record: Target,
    configuration: Configuration,
    target: std.Build.ResolvedTarget,
    sources: Sources,
    vendor: []const std.Build.LazyPath,
) *std.Build.Step.Compile {
    const first = core(b, target_record, configuration, target, sources, vendor, false, .first_link);
    const write_map = b.addRunArtifact(mapper);
    write_map.addArg("write");
    write_map.addFileArg2(first.getEmittedBin(), .{});
    const map = write_map.addOutputFileArg2("coverage_map.c", .{});
    // Where each file the core observes was compiled from: a copy holds
    // the headers it includes.
    for (ownCoreFiles(b, configuration, false)) |path| {
        write_map.addDirectoryArg2(sources.own.root(path), .{});
    }
    const second = core(b, target_record, configuration, target, sources, vendor, false, .{ .map = map });
    const check_map = b.addRunArtifact(mapper);
    check_map.addArg("check");
    check_map.addFileArg2(first.getEmittedBin(), .{});
    check_map.addFileArg2(second.getEmittedBin(), .{});
    checks.dependOn(&check_map.step);
    return second;
}

/// One vendored library of a core, a static library of its own, appended
/// to `libraries`: the module its C is added to, with only the include
/// directories `includes` names, in order. An include directory is a flag
/// of every file of its module, and a configuration header's is named by
/// the header's contents, so a library that does not read a header is not
/// compiled again when it changes.
///
/// A library is a compile of its own rather than a module imported into
/// one compile: zig 0.17 keys a compilation by its root module's include
/// directories, not by those of the C-only modules it imports, so a
/// library imported as a module would not be compiled again when its
/// configuration header's directory moves.
fn vendorPart(
    b: *std.Build,
    libraries: *std.ArrayList(*std.Build.Step.Compile),
    configuration: Configuration,
    target: std.Build.ResolvedTarget,
    name: []const u8,
    includes: []const std.Build.LazyPath,
) *std.Build.Module {
    const mod = b.createModule(.{
        .target = target,
        .optimize = coreOptimize(configuration),
        .link_libc = true,
        .strip = !configuration.sanitize,
        .sanitize_c = if (configuration.sanitize) .full else .off,
    });
    for (includes) |dir| mod.addIncludePath(dir);
    const lib = b.addLibrary(.{
        .name = b.fmt("cosmic-{s}", .{name}),
        .linkage = .static,
        .root_module = mod,
    });
    // See the core's own, at the end of `core`.
    lib.link_function_sections = true;
    lib.link_data_sections = true;
    libraries.append(b.allocator, lib) catch @panic("OOM");
    return mod;
}

/// The vendored libraries of one core, compiled once for a target and
/// configuration and linked by every core built from them: both links of
/// an observed core, and the test fixture's hooked core. They are never
/// instrumented, and never carry debug information even where the core's
/// own C does (a first link), so no core's build compiles them again.
/// Each is a library of its own ([`vendorPart`]), with the include
/// directories it reads: an edit to core/curl_config.h compiles curl
/// again, and to core/ares_config.h c-ares.
fn vendorLibraries(
    b: *std.Build,
    target_record: Target,
    configuration: Configuration,
    target: std.Build.ResolvedTarget,
    sources: Sources,
) []const *std.Build.Step.Compile {
    var libraries: std.ArrayList(*std.Build.Step.Compile) = .empty;
    const config = sources.config;
    const lua = sources.lua;
    const sqlite = sources.sqlite;
    const sqlite_ext = sources.sqlite_ext;
    const miniz = sources.miniz;
    const monocypher = sources.monocypher;
    const nanopb = sources.nanopb;
    const bzip2 = sources.bzip2;
    const xz = sources.xz;
    const zstd = sources.zstd;
    const cares = sources.cares;
    const curl = sources.curl;
    const yyjson = sources.yyjson;
    const simdutf = sources.simdutf;
    const expat = sources.expat;
    const sha1dc = sources.sha1dc;

    // The libraries' compiles run beside one another; the longest are
    // added first, so they are not the last to start: SQLite's
    // amalgamation is the longest single compile by far (over 20 s
    // released, 80 s under the checked core's sanitizer), then yyjson.
    //
    // SQLite's compile-time configuration, as flags rather than a
    // configuration header: a flag is part of the compile's cache key,
    // where a header pulled in through SQLITE_CUSTOM_INCLUDE was seen to
    // change without the object being rebuilt. The build is
    // single-threaded and the shipped database is read-only and opened
    // through our own VFS, so everything that exists for other shapes of
    // use is off. The `dbstat` virtual table is on: it is what every
    // table and index costs in pages and bytes, which SQL
    // can ask of any database. `fts5` is on: it backs the shipped catalog, which an
    // uncaught error and `cosmic docs` search, and costs ~222 KB per raw
    // core (three raw cores per portable artifact). The math functions
    // (`sqrt`, `ln`, `pow`, ...) and the percentile aggregates
    // (`median`, `percentile`, ...) are on, which the bare amalgamation
    // leaves out: about 12 KB per raw core on Linux, 17 KB on macOS. The
    // `bytecode` and `tables_used` tables are on: what a statement compiles
    // to, and which tables and indexes it opens, learned without running
    // it, in about 4 KB. They compile what they are given, which applies a
    // PRAGMA that changes a connection setting, so patch/sqlite/ keeps them
    // from the views and triggers a database file holds. The R*Tree is on:
    // an index of boxes and ranges, for which rows a box or a span
    // overlaps, in about 44 KB per raw core (35 KB on macOS). SQLite's own
    // fuzzcheck builds with it; OSS-Fuzz's SQLite target does not, so
    // core/sqlite_functions_fuzz_test.tl damages trees here, and
    // patch/sqlite/ bounds the check of a damaged one. `carray` is on: a
    // table of the elements of a list a caller binds (core/sqlite.c), as
    // in `x IN carray(?1)`. It reads only an array bound from C, which SQL
    // cannot forge, and core/sqlite.c binds a copy. The ceiling on
    // attached databases is SQLite's highest, 125, not its default of 10,
    // so a connection can raise its limit past 10 (`handle:limit`);
    // core/sqlite.c still opens each at 10. Past 30 SQLite keeps the set
    // of databases a statement touches as a byte array, not a word. The
    // expression depth keeps SQLite's ceiling of 1000: its parser and code
    // generator recurse once per level, so a deeper expression, from a query
    // or from a view a database file holds, would overflow the C stack.
    // The progress callback is on: it is how `handle:time_limit` stops a
    // query that runs too long, or one a guard's signal interrupts (a
    // single thread has no other way in), at the cost of a counter the
    // virtual machine tests at each jump. Every connection checks each
    // b-tree cell's size against its page as it reads it (the default of
    // PRAGMA cell_size_check), so a damaged or crafted file fails with
    // SQLITE_CORRUPT rather than reading past a cell: about 6% of a scan
    // of a warm 200,000-row table.
    const sqlite_flags = [_][]const u8{
        "-std=c11",
        debug_dir,
        "-DSQLITE_THREADSAFE=0",
        "-DSQLITE_OMIT_LOAD_EXTENSION=1",
        "-DSQLITE_OMIT_SHARED_CACHE=1",
        "-DSQLITE_OMIT_DEPRECATED=1",
        "-DSQLITE_OMIT_AUTOINIT=1",
        "-DSQLITE_OMIT_UTF16=1",
        "-DSQLITE_DQS=0",
        "-DSQLITE_DEFAULT_MEMSTATUS=0",
        "-DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1",
        "-DSQLITE_LIKE_DOESNT_MATCH_BLOBS=1",
        "-DSQLITE_MAX_ATTACHED=125",
        "-DSQLITE_USE_ALLOCA=1",
        "-DSQLITE_ENABLE_COLUMN_METADATA=1",
        "-DSQLITE_ENABLE_DBSTAT_VTAB=1",
        "-DSQLITE_ENABLE_FTS5=1",
        "-DSQLITE_ENABLE_MATH_FUNCTIONS=1",
        "-DSQLITE_ENABLE_PERCENTILE=1",
        "-DSQLITE_ENABLE_BYTECODE_VTAB=1",
        "-DSQLITE_ENABLE_RTREE=1",
        "-DSQLITE_ENABLE_CARRAY=1",
        "-DSQLITE_ENABLE_OVERSIZE_CELL_CHECK=1",
    };
    vendorPart(b, &libraries, configuration, target, "sqlite", &.{sqlite}).addCSourceFiles(.{
        .root = sqlite,
        .files = &.{"sqlite3.c"},
        .flags = &sqlite_flags,
    });

    // SQLite's own extensions from ext/misc/, which core/sqlite.c
    // registers on every handle it opens. Each is compiled as part of
    // SQLite (SQLITE_CORE), so it calls SQLite directly rather than
    // through a loader's table, under SQLite's own configuration.
    // basexx.c holds base64.c and base85.c, which it includes, and
    // compress.c calls miniz (patch/sqlite-ext/). csv.c reads CSV text or
    // a file as a table, which cosmic.csv's `load` copies into a real one;
    // patch/sqlite-ext/ holds it to the temp schema, so no database file
    // names a file for it to read. They cost about 63 KB per raw core.
    const sqlite_ext_misc = sqlite_ext.path(b, "ext/misc");
    vendorPart(b, &libraries, configuration, target, "sqlite-ext", &.{ sqlite, sqlite_ext.path(b, "src"), miniz }).addCSourceFiles(.{
        .root = sqlite_ext_misc,
        .files = &.{
            "basexx.c", "compress.c", "csv.c",      "decimal.c", "ieee754.c",
            "series.c", "sha1.c",     "shathree.c", "totype.c",  "uint.c",
            "uuid.c",
        },
        .flags = &(sqlite_flags ++ [_][]const u8{
            "-DSQLITE_CORE=1",
            "-DMINIZ_NO_ZLIB_COMPATIBLE_NAMES",
        }),
    });

    // yyjson reads JSON for cosmic.json, and writes each number's
    // shortest form for its encoder. What the core never calls is
    // compiled out: the incremental reader, file and FILE* I/O, and
    // JSON Pointer and Patch. The non-standard extensions stay, for
    // the JSON5 a caller asks for by name; every other read is RFC 8259.
    const yyjson_src = yyjson.path(b, "src");
    vendorPart(b, &libraries, configuration, target, "yyjson", &.{yyjson_src}).addCSourceFiles(.{
        .root = yyjson_src,
        .files = &.{"yyjson.c"},
        .flags = &.{
            "-std=c11",
            debug_dir,
            "-DYYJSON_DISABLE_INCR_READER=1",
            "-DYYJSON_DISABLE_FILE=1",
            "-DYYJSON_DISABLE_UTILS=1",
        },
    });

    // simdutf encodes and decodes base64 for cosmic.codec (core/text.c
    // falls back to its own decoder for what simdutf refuses, which names
    // the refusal) and checks long strings are UTF-8 for core/json.c and
    // core/protobuf.c. It is C++: core/simd_text.cpp includes its
    // amalgamation and gives the core C calls. Only base64 and UTF-8 are
    // compiled (SIMDUTF_FEATURE_*). An
    // x86_64 core is built for x86-64-v3, so simdutf takes Haswell's
    // kernel (AVX2) as its floor and Ice Lake's (AVX-512) where the host
    // has it, and compiles no portable one; Westmere's (SSE4.2) could
    // never be picked, so it is not compiled. aarch64 has one kernel,
    // NEON's. No C++ runtime is linked: no exceptions, RTTI or guarded
    // statics, and SIMDUTF_NO_LIBCXX keeps simdutf off libc++, whose
    // headers alone it reads (`link_libcpp` on a static library adds
    // them and links nothing).
    const simdutf_mod = vendorPart(b, &libraries, configuration, target, "simdutf", &.{simdutf});
    simdutf_mod.link_libcpp = true;
    simdutf_mod.addCSourceFile(.{
        .file = sources.own.file("core/simd_text.cpp"),
        .language = .cpp,
        .flags = &.{
            "-std=c++17",
            debug_dir,
            "-fno-exceptions",
            "-fno-rtti",
            "-fno-threadsafe-statics",
            "-DSIMDUTF_NO_LIBCXX=1",
            "-DSIMDUTF_FEATURE_BASE64=1",
            "-DSIMDUTF_FEATURE_UTF8=1",
            "-DSIMDUTF_FEATURE_UTF16=0",
            "-DSIMDUTF_FEATURE_UTF32=0",
            "-DSIMDUTF_FEATURE_LATIN1=0",
            "-DSIMDUTF_FEATURE_ASCII=0",
            "-DSIMDUTF_FEATURE_DETECT_ENCODING=0",
            "-DSIMDUTF_IMPLEMENTATION_WESTMERE=0",
        },
    });

    // expat reads XML for cosmic.xml. core/expat_config.h stands in for
    // the configuration header its own build would generate, on this
    // library's include path alone.
    // Its hash salt comes from arc4random_buf on macOS, which cannot
    // fail, and from getentropy on Linux, whose musl has no arc4random.
    // -fno-strict-aliasing as expat's own build sets it since 2.11.0:
    // it has strict-aliasing violations the compiler does not flag, which
    // -O2 can miscompile.
    const expat_lib = expat.path(b, "lib");
    vendorPart(b, &libraries, configuration, target, "expat", &.{ config.expat, expat_lib }).addCSourceFiles(.{
        .root = expat_lib,
        .files = &.{
            "xmlparse.c",
            "xmlrole.c",
            "xmltok.c",
            "xcs.c",
            if (target_record.query.os_tag == .macos) "random_arc4random_buf.c" else "random_getentropy.c",
        },
        .flags = &.{ "-std=c11", "-fno-strict-aliasing", debug_dir },
    });

    // LUA_USE_LINUX and LUA_USE_MACOSX both drag in LUA_USE_DLOPEN (and
    // macOS's also readline); POSIX is the whole of what the core needs
    // on either OS, and dynamic loading from Lua is never wanted -- the
    // module store is the only door. Same flag on both, so `nm`/`strings`
    // finds no dlopen symbol reachable from Lua in either core.
    //
    // The one dlopen the macOS core itself does is c-ares's, in
    // ares_sysconfig_mac.c: Apple's DNS configuration only comes out
    // whole through a handful of configd-internal symbols that
    // `libresolv` and `scutil` use and that c-ares reaches by dlopening
    // libSystem, since there is no header or static import for them.
    // That is a deliberate, narrow carve-out to this rule -- one
    // library, one target, one already-loaded system library -- not a
    // door into the module store.
    //
    // LUA_COMPAT_GLOBAL off: assigning to an undeclared global (no
    // `global` statement) is a compile error rather than silently
    // creating one, catching the classic Lua typo bug. The vendored
    // compiler and every Teal-generated chunk run unchanged under it --
    // neither ever assigns an undeclared global -- so there is nothing
    // to trade for the safety.
    const lua_base = [_][]const u8{ "-std=c11", debug_dir, "-DLUA_USE_POSIX", "-DLUA_COMPAT_GLOBAL=0" };
    const lua_checked = lua_base ++ lua_checks;
    const lua_flags: []const []const u8 =
        if (configuration.sanitize) &lua_checked else &lua_base;
    const lua_src = lua.path(b, "src");
    // core/bytes.h, which string.find's plain search scans with
    // (patch/lua/34-find-byte-include.txt), and core/simd_text.h, whose
    // simdutf count utf8.len takes (patch/lua/38-utf8-len-simdutf-include.txt),
    // with core/chars.h, which it includes, each from a copy in the cache,
    // as a config header is: the tree's own path would be named in the
    // checked core's debug information.
    const lua_mod = vendorPart(b, &libraries, configuration, target, "lua", &.{
        lua_src,
        configFile(b, "core/bytes.h"),
        configFile(b, "core/simd_text.h"),
        configFile(b, "core/chars.h"),
    });
    // A release core without LTO (macOS: zig's Mach-O linker cannot do
    // it) compiles Lua as one file that includes the others, as Lua's
    // own onelua.c does (which also makes Lua's internals static; not
    // here, as core/hook.c, profile.c and coverage.c call them), so the
    // VM can inline across them: the table, string and call paths
    // lvm.c takes into ltable.c, lstring.c and ldo.c. On an x86_64 Linux core with LTO off, a Lua benchmark ran
    // 8% slower than with LTO, and 1.8% slower with Lua as one file.
    // (Both against a whole-core LTO, before [`vendorLinked`].) Where LTO
    // runs, it already inlines across them and one file gains nothing;
    // the checked core compiles each file as written.
    if (!configuration.sanitize and !linkTimeOptimized(target.result, configuration)) {
        var text: std.ArrayList(u8) = .empty;
        for (lua_sources) |file| text.print(b.allocator, "#include \"{s}\"\n", .{file}) catch @panic("OOM");
        lua_mod.addCSourceFile(.{
            .file = b.addWriteFiles().add("lua_one.c", text.items),
            .flags = lua_flags,
        });
    } else lua_mod.addCSourceFiles(.{
        .root = lua_src,
        .files = &lua_sources,
        .flags = lua_flags,
    });

    // miniz reaches for fseeko/ftello, which are POSIX rather than C11.
    // Its zlib-compatible aliases are off: the core calls the mz_ names,
    // and the aliases are static wrappers every including file warns on.
    vendorPart(b, &libraries, configuration, target, "miniz", &.{miniz}).addCSourceFiles(.{
        .root = miniz,
        .files = &.{"miniz.c"},
        .flags = &.{
            "-std=c11",
            debug_dir,
            "-D_XOPEN_SOURCE=700",
            "-DMINIZ_NO_ZLIB_COMPATIBLE_NAMES",
        },
    });

    // sha1dc is SHA-1 that detects the near-collision blocks of known
    // attacks (SHAttered and its kind), the hash git names objects with.
    vendorPart(b, &libraries, configuration, target, "sha1dc", &.{sha1dc.path(b, "lib")}).addCSourceFiles(.{
        .root = sha1dc.path(b, "lib"),
        .files = &.{ "sha1.c", "ubc_check.c" },
        // On x86 it reads words from wherever the data stands, which is
        // undefined where that is unaligned: it copies each block first.
        .flags = &.{ "-std=c11", debug_dir, "-DSHA1DC_FORCE_ALIGNED_ACCESS" },
    });

    // Monocypher signs and checks Ed25519 for cosmic.sign:
    // monocypher.c is the curve, and the optional file beside
    // it RFC 8032's SHA-512 over it.
    // nanopb reads the Protocol Buffers wire format for cosmic.protobuf:
    // its stream functions, without the generated structures it is
    // usually given, which pb_common.c walks for pb_decode.c.
    vendorPart(b, &libraries, configuration, target, "nanopb", &.{nanopb}).addCSourceFiles(.{
        .root = nanopb,
        .files = &.{ "pb_common.c", "pb_decode.c" },
        .flags = &.{ "-std=c11", debug_dir },
    });

    const monocypher_src = monocypher.path(b, "src");
    const monocypher_optional = monocypher.path(b, "src/optional");
    vendorPart(b, &libraries, configuration, target, "monocypher", &.{ monocypher_src, monocypher_optional }).addCSourceFiles(.{
        .root = monocypher_src,
        .files = &.{ "monocypher.c", "optional/monocypher-ed25519.c" },
        .flags = &.{ "-std=c11", debug_dir },
    });

    // bzip2 is a true push-streaming API (bz_stream's next_in/avail_in/
    // next_out), which is what the Compress.Stream contract needs, both
    // ways: BZ2_bzDecompress* reads .bz2 and BZ2_bzCompress* writes it.
    // BZ_NO_STDIO keeps its file-handle helpers, which this core never
    // calls, from pulling in FILE*. The K&R-flavored source predates
    // -Wall/-Wextra/-Werror by a wide margin, so it gets its own quiet
    // flag set rather than the core's.
    vendorPart(b, &libraries, configuration, target, "bzip2", &.{bzip2}).addCSourceFiles(.{
        .root = bzip2,
        .files = &.{
            "bzlib.c",   "blocksort.c", "compress.c",  "decompress.c",
            "huffman.c", "crctable.c",  "randtable.c",
        },
        .flags = &.{ "-std=c11", debug_dir, "-DBZ_NO_STDIO" },
    });

    // xz's liblzma, a subset: the decoders (LZMA1/LZMA2, the delta and
    // x86/arm64 BCJ filters, and the CRC-32/CRC-64/SHA-256 checks) and
    // the .xz encoder with LZMA2 alone (match finders hc3, hc4, bt4) --
    // see core/xz_config for why: the tree vendors no config.h of its
    // own, autoconf's usual job, so core/xz_config/config.h stands in
    // for it, on an include path of this library's alone.
    const xz_src = xz.path(b, "src");
    vendorPart(b, &libraries, configuration, target, "xz", &.{
        config.xz,
        xz_src.path(b, "common"),
        xz_src.path(b, "liblzma/api"),
        xz_src.path(b, "liblzma/common"),
        xz_src.path(b, "liblzma/check"),
        xz_src.path(b, "liblzma/lzma"),
        xz_src.path(b, "liblzma/lz"),
        xz_src.path(b, "liblzma/rangecoder"),
        xz_src.path(b, "liblzma/delta"),
        xz_src.path(b, "liblzma/simple"),
    }).addCSourceFiles(.{
        .root = xz_src,
        .files = &.{
            "liblzma/check/check.c",
            "liblzma/check/crc32_fast.c",
            "liblzma/check/crc64_fast.c",
            "liblzma/check/sha256.c",
            "liblzma/common/block_decoder.c",
            "liblzma/common/block_encoder.c",
            "liblzma/common/block_header_decoder.c",
            "liblzma/common/block_header_encoder.c",
            "liblzma/common/block_util.c",
            "liblzma/common/common.c",
            "liblzma/common/easy_encoder.c",
            "liblzma/common/easy_preset.c",
            "liblzma/common/filter_common.c",
            "liblzma/common/filter_decoder.c",
            "liblzma/common/filter_encoder.c",
            "liblzma/common/filter_flags_decoder.c",
            "liblzma/common/filter_flags_encoder.c",
            "liblzma/common/index.c",
            "liblzma/common/index_encoder.c",
            "liblzma/common/index_hash.c",
            "liblzma/common/stream_decoder.c",
            "liblzma/common/stream_encoder.c",
            "liblzma/common/stream_flags_common.c",
            "liblzma/common/stream_flags_decoder.c",
            "liblzma/common/stream_flags_encoder.c",
            "liblzma/common/vli_decoder.c",
            "liblzma/common/vli_encoder.c",
            "liblzma/common/vli_size.c",
            "liblzma/delta/delta_common.c",
            "liblzma/delta/delta_decoder.c",
            "liblzma/lz/lz_decoder.c",
            "liblzma/lz/lz_encoder.c",
            "liblzma/lz/lz_encoder_mf.c",
            "liblzma/lzma/fastpos_table.c",
            "liblzma/lzma/lzma2_decoder.c",
            "liblzma/lzma/lzma2_encoder.c",
            "liblzma/lzma/lzma_decoder.c",
            "liblzma/lzma/lzma_encoder.c",
            "liblzma/lzma/lzma_encoder_optimum_fast.c",
            "liblzma/lzma/lzma_encoder_optimum_normal.c",
            "liblzma/lzma/lzma_encoder_presets.c",
            "liblzma/rangecoder/price_table.c",
            "liblzma/simple/arm64.c",
            "liblzma/simple/simple_coder.c",
            "liblzma/simple/simple_decoder.c",
            "liblzma/simple/x86.c",
        },
        .flags = &.{
            "-std=c11",            debug_dir,
            "-D_XOPEN_SOURCE=700", "-D_DEFAULT_SOURCE",
            "-DHAVE_CONFIG_H",
        },
    });

    // zstd's encoder and decoder, single-threaded (ZSTD_MULTITHREAD is
    // never defined, so zstdmt and its thread pool are not vendored) and
    // in C alone: the x86_64 Huffman decoder in assembly is left out
    // (ZSTD_DISABLE_ASM), and so is BMI2's runtime dispatch
    // (DYNAMIC_BMI2=0), which would choose code by what the processor
    // has, a feature no key holds (internal/build/dispatched_features_test.tl).
    // No legacy formats (before v0.8, 2016), no tracing hooks (weak
    // symbols nothing defines), and xxhash's names under zstd's prefix,
    // as zstd's own makefile builds it.
    vendorPart(b, &libraries, configuration, target, "zstd", &.{zstd.path(b, "lib")}).addCSourceFiles(.{
        .root = zstd.path(b, "lib"),
        .files = &.{
            "common/entropy_common.c",
            "common/error_private.c",
            "common/fse_decompress.c",
            "common/xxhash.c",
            "common/zstd_common.c",
            "compress/fse_compress.c",
            "compress/hist.c",
            "compress/huf_compress.c",
            "compress/zstd_compress.c",
            "compress/zstd_compress_literals.c",
            "compress/zstd_compress_sequences.c",
            "compress/zstd_compress_superblock.c",
            "compress/zstd_double_fast.c",
            "compress/zstd_fast.c",
            "compress/zstd_lazy.c",
            "compress/zstd_ldm.c",
            "compress/zstd_opt.c",
            "compress/zstd_preSplit.c",
            "decompress/huf_decompress.c",
            "decompress/zstd_ddict.c",
            "decompress/zstd_decompress.c",
            "decompress/zstd_decompress_block.c",
        },
        .flags = &.{
            "-std=c11",                debug_dir,
            "-DZSTD_DISABLE_ASM",      "-DDYNAMIC_BMI2=0",
            "-DZSTD_LEGACY_SUPPORT=0", "-DZSTD_TRACE=0",
            "-DXXH_NAMESPACE=ZSTD_",
        },
    });

    // c-ares: DNS resolution for [`cosmic.http`], on every target --
    // including macOS, where the rule against dynamic loading (see
    // `lua_base`) gets its one deliberate carve-out.
    // Apple's DNS configuration is only fully readable through configd,
    // whose relevant symbols c-ares dlopens from libSystem itself
    // (ares_sysconfig_mac.c) rather than linking against; there is no
    // static alternative, so this is that one door left open, and only
    // on macOS. c-ares's own thread support (CARES_THREADS) is off: the
    // core drives one poll loop itself, matching [`cosmic.child`].
    const cares_flags = [_][]const u8{
        "-std=c11",          debug_dir,
        "-DHAVE_CONFIG_H",   "-D_GNU_SOURCE",
        "-D_DEFAULT_SOURCE",
    };
    const cares_part = vendorPart(b, &libraries, configuration, target, "cares", &.{
        cares.path(b, "include"),
        cares.path(b, "src/lib"),
        cares.path(b, "src/lib/include"),
        config.ares,
    });
    if (target_record.query.os_tag == .macos) cares_part.addIncludePath(config.darwin_compat);
    cares_part.addCSourceFiles(.{
        .root = cares.path(b, "src/lib"),
        .files = &cares_sources,
        .flags = &cares_flags,
    });

    // curl: HTTP and HTTPS only (every other protocol's sources are
    // already gone from vendor/curl's PIN), DNS through the c-ares just
    // built (USE_ARES) rather than curl's own thread-pool or plain
    // getaddrinfo() resolver, TLS through AWS-LC's libssl with curl's
    // OpenSSL backend (USE_OPENSSL) rather than any of the half-dozen
    // other backends curl supports. No zlib (no Content-Encoding
    // decompression), no HTTP/2, no cookies -- see core/curl_config.h for
    // the full rationale. vtls/openssl.c reads AWS-LC's public headers.
    const curl_flags = [_][]const u8{
        "-std=c11",        debug_dir,
        "-DHAVE_CONFIG_H", "-DBUILDING_LIBCURL",
        "-D_GNU_SOURCE",   "-D_DEFAULT_SOURCE",
    };
    vendorPart(b, &libraries, configuration, target, "curl", &.{
        sources.aws_lc.path(b, "include"),
        cares.path(b, "include"),
        curl.path(b, "lib"),
        curl.path(b, "include"),
        config.curl,
    }).addCSourceFiles(.{
        .root = curl.path(b, "lib"),
        .files = &curl_sources,
        .flags = &curl_flags,
    });

    // AWS-LC: libssl, then the libcrypto it calls, so a link that reads
    // the archives in order finds libssl's references in the next one,
    // as curl's are found in libssl. The files and flags are AWS-LC's own CMake build's
    // (internal/build/aws_lc.zig). CPU jitter entropy is off on every target (its
    // macOS source needs CoreServices.h, which zig's headers lack): the
    // DRBG's seed is the kernel's, getrandom() on Linux and getentropy()
    // on macOS, with RDRAND or RNDR, where the CPU has it, as the second
    // source (core/crypto.c entropy_source; core/instrument_test.tl
    // holds every core to it). S2N_BN_HIDE_SYMBOLS
    // keeps s2n-bignum's functions hidden; CMake sets it on the FIPS module
    // and the assembly, and on the rest it changes nothing.
    // libssl is C++, compiled with no exceptions, RTTI or guarded statics,
    // so no C++ runtime is linked: `link_libcpp` on a static library adds
    // libc++'s headers and links nothing.
    const aws_lc = sources.aws_lc;
    const aws_lc_linux = target.result.os.tag == .linux;
    const aws_lc_defines = [_][]const u8{
        "-DBORINGSSL_IMPLEMENTATION",   "-DBORINGSSL_RELEASE_BUILD",
        "-DDISABLE_CPU_JITTER_ENTROPY", "-DS2N_BN_HIDE_SYMBOLS",
        "-DAWS_LC_STDALIGN_AVAILABLE",  "-DAWS_LC_BUILTIN_SWAP_SUPPORTED",
        "-DNDEBUG",                     debug_dir,
        "-fno-common",                  "-fvisibility=hidden",
        "-fno-sanitize=undefined",
    };
    const aws_lc_c = [_][]const u8{"-std=gnu11"} ++ aws_lc_defines;
    const aws_lc_c_linux = aws_lc_c ++ [_][]const u8{ "-DHAVE_LINUX_RANDOM_H", "-D_XOPEN_SOURCE=700" };
    const aws_lc_cc = [_][]const u8{ "-std=gnu++11", "-fno-exceptions", "-fno-rtti", "-fno-threadsafe-statics" } ++ aws_lc_defines;
    const aws_lc_cc_linux = aws_lc_cc ++ [_][]const u8{"-DHAVE_LINUX_RANDOM_H"};
    // AWS-LC names each error's source file by `__FILE__`, which would
    // put the patched tree's absolute path, and so the runner's home
    // (/home/runner or /Users/runner), into AWS-LC's part of every core:
    // each CI leg would build a different product. The tree is named
    // `aws-lc` instead. (bin/zig names it by an absolute path.)
    const aws_lc_map = b.fmt("-fmacro-prefix-map={s}=aws-lc", .{aws_lc.relative.sub_path});
    const aws_lc_c_flags = std.mem.concat(b.allocator, []const u8, &.{ if (aws_lc_linux) &aws_lc_c_linux else &aws_lc_c, &.{aws_lc_map} }) catch @panic("OOM");
    const aws_lc_cc_flags = std.mem.concat(b.allocator, []const u8, &.{ if (aws_lc_linux) &aws_lc_cc_linux else &aws_lc_cc, &.{aws_lc_map} }) catch @panic("OOM");
    const aws_lc_asm = [_][]const u8{
        "-DBORINGSSL_IMPLEMENTATION", "-DBORINGSSL_RELEASE_BUILD",
        "-DS2N_BN_HIDE_SYMBOLS",      "-DNDEBUG",
        "-Wa,--noexecstack",
    };
    const aws_lc_includes = [_]std.Build.LazyPath{
        aws_lc.path(b, "include"),
        aws_lc.path(b, "third_party/s2n-bignum/s2n-bignum-imported/include"),
    };
    const aws_lc_ssl = vendorPart(b, &libraries, configuration, target, "aws-lc-ssl", &aws_lc_includes);
    aws_lc_ssl.link_libcpp = true;
    aws_lc_ssl.addCSourceFiles(.{
        .root = aws_lc,
        .files = &aws_lc_files.ssl_cc,
        .language = .cpp,
        .flags = aws_lc_cc_flags,
    });
    aws_lc_ssl.addCSourceFiles(.{
        .root = aws_lc,
        .files = &aws_lc_files.ssl_c,
        .flags = aws_lc_c_flags,
    });
    const aws_lc_crypto = vendorPart(b, &libraries, configuration, target, "aws-lc-crypto", &aws_lc_includes);
    aws_lc_crypto.addCSourceFiles(.{
        .root = aws_lc,
        .files = &aws_lc_files.crypto_c,
        .flags = aws_lc_c_flags,
    });
    aws_lc_crypto.addCSourceFiles(.{
        .root = aws_lc,
        .files = switch (target.result.cpu.arch) {
            .x86_64 => &aws_lc_files.x86_64_linux_asm,
            .aarch64 => if (aws_lc_linux) &aws_lc_files.aarch64_linux_asm else &aws_lc_files.aarch64_macos_asm,
            else => @panic("build.zig: no AWS-LC assembly for this architecture"),
        },
        .flags = &aws_lc_asm,
    });

    // mimalloc is a Linux core's malloc. zig 0.17's libc allocates from
    // power-of-two size classes whose 64 KiB slabs it never unmaps, and
    // never reuses one class's free memory for another, so a process's
    // memory stays at the high-water mark of all it ever held: a boot's
    // compile copies were seen at 3 GB where their live heaps were a
    // third of that. mimalloc returns freed pages to the kernel. zig's
    // libc exports malloc and the rest weakly, so mimalloc's own, built
    // with MI_MALLOC_OVERRIDE, are what Lua, SQLite, curl and libc's
    // own C call; core/entry.c references mimalloc, so the archive's
    // one object is linked. MI_SECURE=4 keeps its free lists encoded,
    // shuffled and slow to reuse, and checks a canary at the end of each
    // block on free: a double free or a write past a block is found, not
    // made use of. MI_SECURE=5 adds a guard page after each mimalloc page
    // (where the guard is at most a quarter of the page) and checks the
    // first 16 bytes after the size asked for, which the canary at the
    // block's end does not cover. Against level 4 on x86_64: the suite
    // no slower, allocation micro-benches 0-7%. Each guard splits a
    // mapping, so a heap of gigabytes of small blocks nears Linux's
    // vm.max_map_count; a guard that cannot be made is skipped, not
    // fatal. A macOS core keeps the system's malloc, which returns
    // memory already; the archive is compiled for it and never linked.
    //
    // Secure mode seals mimalloc's process data read-only in pages of
    // MI_OS_PROBABLE_PAGE_SIZE, and aborts at startup on a kernel whose
    // pages are larger. Linux on aarch64 defaults it to 4 KiB, but a
    // Raspberry Pi 5's kernel uses 16 KiB pages, and some arm64 servers'
    // kernels (Ampere, NVIDIA Grace, RHEL's and Ubuntu's -64k) use 64
    // KiB, so the aarch64 core takes 64 KiB; it divides by 4 and 16 KiB,
    // so those kernels still seal. In secure mode it also makes the
    // aarch64 core's arena slices and small pages 256 KiB (medium pages
    // 2 MiB), so a guard page stays within a quarter of a slice on any
    // of these kernels (_mi_os_guard_page_size, mimalloc's issue #1166).
    // Measured on x86-64 cores built both ways, a small program holds
    // about 1 MiB more than with 64 KiB slices, a large one no more.
    // mimalloc refuses to compile this layout without
    // patch/mimalloc/01-block-offsets-fit-untagged.txt.
    // TODO: a test that starts the aarch64 core on a 64 KiB-page kernel,
    // once CI boots one (qemu-system-aarch64 with Ubuntu's -64k kernel
    // runs it in about 2 minutes). qemu-user's -p does not do: it reports
    // 64 KiB pages but still accepts a 4 KiB-aligned mprotect.
    const mimalloc_flags = [_][]const u8{ "-std=c11", debug_dir, "-DNDEBUG", "-DMI_SECURE=5" };
    const linux_mimalloc_flags = mimalloc_flags ++ [_][]const u8{ "-DMI_MALLOC_OVERRIDE", "-DMI_LIBC_MUSL=1", "-fno-builtin-malloc" };
    const linux_aarch64_mimalloc_flags = linux_mimalloc_flags ++ [_][]const u8{"-DMI_OS_PROBABLE_PAGE_SIZE=65536"};
    vendorPart(b, &libraries, configuration, target, "mimalloc", &.{sources.mimalloc.path(b, "include")}).addCSourceFiles(.{
        .root = sources.mimalloc.path(b, "src"),
        .files = &.{"static.c"},
        .flags = if (target.result.os.tag != .linux) &mimalloc_flags else if (target.result.cpu.arch == .aarch64) &linux_aarch64_mimalloc_flags else &linux_mimalloc_flags,
    });
    if (libraries.items.len != vendor_library_names.len) {
        std.debug.print("build.zig: vendor_library_names and vendorLibraries name a different number of libraries\n", .{});
        std.process.exit(1);
    }
    for (libraries.items, vendor_library_names) |library, name| {
        if (!std.mem.eql(u8, library.name, b.fmt("cosmic-{s}", .{name}))) {
            std.debug.print("build.zig: vendor_library_names names {s} where vendorLibraries makes {s}\n", .{ name, library.name });
            std.process.exit(1);
        }
    }
    for (libraries.items) |library| {
        harden(b, library.root_module, configuration, sources.config, !std.mem.startsWith(u8, library.name, "cosmic-aws-lc-"));
        if (linkTimeOptimized(library.root_module.resolved_target.?.result, configuration)) library.lto = .full;
    }
    return libraries.items;
}

/// The vendored libraries of one core, in the order [`vendorLibraries`] makes
/// them and the core links them: the archives' names are `libcosmic-<name>.a`,
/// in the build directory's `vendor-libs/<target>/` and in a bundle a
/// prerelease publishes (internal/build/vendor_libs.tl).
const vendor_library_names = [_][]const u8{
    "sqlite",        "sqlite-ext", "yyjson", "simdutf", "expat", "lua",   "miniz", "sha1dc",
    "nanopb",        "monocypher", "bzip2",  "xz",      "zstd",  "cares", "curl",  "aws-lc-ssl",
    "aws-lc-crypto", "mimalloc",
};

/// The archive of each library of `compiles`, in order.
fn emitted(b: *std.Build, compiles: []const *std.Build.Step.Compile) []const std.Build.LazyPath {
    const out = b.allocator.alloc(std.Build.LazyPath, compiles.len) catch @panic("OOM");
    for (compiles, out) |library, *path| path.* = library.getEmittedBin();
    return out;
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
/// optimized at link time ([`linkTimeOptimized`]), that is one object:
/// every archive's bitcode linked whole into one relocatable (`ld.lld -r`),
/// with LTO at the level zig gives a core's own link. It is built once per
/// target and set of archives, and every core of that target links it as
/// native code: both links of an observed core and the test fixture's
/// hooked core. LTO of the group was the time of each core link (about a
/// minute on one CPU), and a core's own C, compiled `-fno-lto`, could not
/// be optimized with it anyway, so an edit to it no longer runs LTO
/// again. The object keeps every global symbol, as a relocatable link must,
/// so LTO inlines across the libraries but cannot internalize them: no
/// whole-program dead-code or constant propagation. Measured on x86_64
/// against a whole-core LTO (2026-12-18): the core is 2.4% larger (.text
/// +206 KB), and 71 benchmarks of json, sqlite, bigint, compress, hash,
/// string, csv, diff, cbor, xml and regex had a geometric mean of 0.992x
/// the time. The core's link still drops what nothing reaches, one
/// section at a time. Elsewhere the archives are linked as they are.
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
    const link = zigCommand(b, &.{ "ld.lld", "-r", "--error-limit=0", "-mllvm", "-float-abi=hard", "--lto-O3", "-O3", "-m", emulation, "-o" });
    link.setName(b.fmt("link the vendored libraries for {s}", .{emulation}));
    const object = link.addOutputFileArg("cosmic-vendor.o");
    link.addArg("--whole-archive");
    for (archives) |archive| link.addFileArg(archive);
    link.addArg("--no-whole-archive");
    const out = b.allocator.alloc(std.Build.LazyPath, 1) catch @panic("OOM");
    out[0] = object;
    return out;
}

/// The archives of [`vendor_library_names`] in `dir`, a directory of a
/// bundle internal/build/vendor_libs.tl unpacked and checked: what the host's release
/// core links in place of the libraries it would compile. `dir` is named by
/// the bundle's sha256, so the option's value keys zig's configuration cache
/// as the bundle's bytes do.
fn prebuiltVendor(b: *std.Build, dir: []const u8) []const std.Build.LazyPath {
    const out = b.allocator.alloc(std.Build.LazyPath, vendor_library_names.len) catch @panic("OOM");
    for (vendor_library_names, out) |name, *path| {
        path.* = .{ .cwd_relative = b.pathJoin(&.{ dir, b.fmt("libcosmic-{s}.a", .{name}) }) };
    }
    return out;
}

/// The include directories of the vendored libraries' public headers, which
/// the core's own C reads to call into them, in the order a name is looked
/// up.
fn libraryIncludes(b: *std.Build, sources: Sources) [17]std.Build.LazyPath {
    return [_]std.Build.LazyPath{
        sources.lua.path(b, "src"),
        sources.sqlite,
        sources.miniz,
        sources.monocypher.path(b, "src"),
        sources.nanopb,
        sources.monocypher.path(b, "src/optional"),
        sources.yyjson.path(b, "src"),
        sources.expat.path(b, "lib"),
        sources.bzip2,
        sources.xz.path(b, "src/liblzma/api"),
        sources.zstd.path(b, "lib"),
        sources.sha1dc,
        sources.mimalloc.path(b, "include"),
        sources.aws_lc.path(b, "include"),
        // [`core/bigint.c`] includes one header of AWS-LC's sources,
        // `crypto/fipsmodule/bn/internal.h`, for the arithmetic that is
        // constant in time, which no public header declares. The tree's
        // root holds only directories, so no header of a core/ name.
        sources.aws_lc,
        sources.cares.path(b, "include"),
        sources.curl.path(b, "include"),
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
    return paths.items;
}

/// Hardens every C and C++ file a release core's module compiles, the
/// core's own and each vendored library's, so that a memory bug in any of
/// them meets the compiler's mitigations: stack-clash probes, locals
/// that start zeroed rather than holding an old frame's bytes, and on
/// aarch64 Linux return addresses signed with pointer authentication,
/// which the kernel turns on for every process. The module's
/// own stack protector (`-fstack-protector-strong`) and position-
/// independent code, which a static-pie link needs, are set here too.
/// The checked core is left as it is: its sanitizers catch what these
/// would hide, and zeroed locals would hide an uninitialized read.
/// The flags go first, so a file's own flags can override one.
fn harden(b: *std.Build, mod: *std.Build.Module, configuration: Configuration, config: ConfigHeaders, checked_libc: bool) void {
    const t = mod.resolved_target.?.result;
    if (configuration.sanitize) {
        // musl's headers mark no argument nonnull, where glibc's did, so
        // the checked core's sanitizer had nothing to check at a libc
        // call; core/checked-libc/ wraps those headers to mark them again.
        // The same headers fortify calls (core/checked-libc/
        // cosmic_fortify.h). Not for AWS-LC, which is built without the
        // sanitizer: there the marks would only let the optimizer assume,
        // with nothing checking, and it is left as it was under glibc's
        // headers without _FORTIFY_SOURCE.
        if (t.os.tag == .linux and checked_libc) mod.addIncludePath(config.checked_libc);
        return;
    }
    mod.stack_protector = true;
    if (t.os.tag == .linux) mod.pic = true;
    var flags: std.ArrayList([]const u8) = .empty;
    flags.append(b.allocator, "-ftrivial-auto-var-init=zero") catch @panic("OOM");
    // Darwin's clang has no stack-clash probes; its kernel's guard pages
    // and the 16 KiB pages that hold them are what it has.
    if (t.os.tag == .linux) flags.append(b.allocator, "-fstack-clash-protection") catch @panic("OOM");
    // TODO: landing pads (BTI, IBT) and shadow stacks once the link
    // marks the core with them: the kernel enforces them only for a
    // program whose GNU property note says so, and the note is written
    // only when every object has it, so musl, compiler-rt and the Zig
    // code leave the core unmarked and the pads would be dead weight.
    if (t.cpu.arch == .aarch64 and t.os.tag == .linux) flags.append(b.allocator, "-mbranch-protection=pac-ret") catch @panic("OOM");
    const extra = flags.items;
    for (mod.link_objects.items) |object| switch (object) {
        .c_source_file => |file| file.flags = std.mem.concat(b.allocator, []const u8, &.{ extra, file.flags }) catch @panic("OOM"),
        .c_source_files => |files| files.flags = std.mem.concat(b.allocator, []const u8, &.{ extra, files.flags }) catch @panic("OOM"),
        else => {},
    };
}

/// The release core's vendored libraries are optimized together at link time
/// on Linux, where zig links with LLD ([`vendorLinked`]). Zig's Mach-O linker
/// cannot do LTO ("LTO requires using LLD"), so the macOS cores are not. The
/// checked core is not either: its sanitizers want each file as written.
fn linkTimeOptimized(target: std.Target, configuration: Configuration) bool {
    return !configuration.sanitize and target.os.tag == .linux;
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

fn coreOptimize(configuration: Configuration) std.lang.Optimize {
    return if (configuration.sanitize) .safe else .fast;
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
        .optimize = coreOptimize(configuration),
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
    for (libraryIncludes(b, sources)) |dir| mod.addIncludePath(dir);
    // A Linux core carries core/exec_mdwe.c's program, built for its
    // architecture, as bytes core/spawn.c starts children from.
    if (target.result.os.tag == .linux) {
        mod.addCSourceFile(.{ .file = execMdwe(b, target, sources.own), .flags = &.{ "-std=c11", debug_dir, "-fno-lto" } });
        mod.addCMacro("COSMIC_EXEC_MDWE", "1");
    }
    // As archives (or, where LTO runs, the one object [`vendorLinked`] makes
    // of them), not `linkLibrary`, which would add each library's (empty)
    // tree of installed headers to the include path of every file here.
    for (vendor) |library| mod.addObjectFile(library);

    // `-fno-lto`: a native object LTO cannot see into. The coverage check
    // compares a core's two links block by block, and LTO inlines the core's
    // own C differently when the map beside it changes; the vendored
    // libraries, which hold the time, are optimized together, once, before
    // any core links them ([`vendorLinked`]).
    const core_flags = own_c ++ [_][]const u8{
        "-DMINIZ_NO_ZLIB_COMPATIBLE_NAMES",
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
    // Its sanitizer's reports name a file by its last two components,
    // `core/x.c`, rather than the copy it was compiled from ([`Own`]).
    const checked_flags = core_flags ++ lua_checks ++ [_][]const u8{
        "-DCOSMIC_CHECKED",
        "-fsanitize-undefined-strip-path-components=-2",
    };
    const checked_observed_flags = checked_flags ++ observed;
    const own_flags: []const []const u8 = switch (native_coverage) {
        .off => if (configuration.sanitize) &checked_flags else &core_flags,
        .first_link, .map => if (configuration.sanitize) &checked_observed_flags else &observed_flags,
    };
    sources.own.add(mod, ownCoreFiles(b, configuration, portable_startup_test_hooks), own_flags);

    mod.addCMacro("COSMIC_TARGET_ID", b.fmt("{d}", .{target_record.id}));
    mod.addCMacro("COSMIC_TARGET_NAME", b.fmt("\"{s}\"", .{target_record.name}));
    mod.addCMacro("COSMIC_CONFIGURATION_ID", b.fmt("{d}", .{configuration.id}));
    mod.addCMacro("COSMIC_CONFIGURATION_NAME", b.fmt("\"{s}\"", .{configuration.name}));

    mod.addCMacro("COSMIC_PORTABLE_REQUIRED_TARGET_MASK", b.fmt("UINT64_C({d})", .{requiredTargetMask()}));
    mod.addCMacro("COSMIC_PORTABLE_RELEASE_CONFIGURATION_ID", b.fmt("{d}", .{release_configuration.id}));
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

    harden(b, mod, configuration, sources.config, true);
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
    // function something calls: the parts of bzip2, curl,
    // AWS-LC and SQLite this core never reaches. Mach-O links get the
    // same effect from subsections-via-symbols already.
    exe.link_function_sections = true;
    exe.link_data_sections = true;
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
        // (gnu on a glibc runner, musl on Alpine, none on macOS), which no
        // core links, and every shipped Linux core is static musl, which
        // runs on either libc's host.
        if (target.query.os_tag == host.os.tag and
            target.query.cpu_arch == host.cpu.arch) return target;
    }
    @panic("unsupported build host");
}
