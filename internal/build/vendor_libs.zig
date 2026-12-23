//! The vendored libraries of a core, compiled for each target: their
//! source lists, flags and targets, which build.zig links every core from.
//!
//! The prebuilt release libraries a full CI run publishes stand for this
//! file's compiles, and their key (internal/build/vendor_libs.tl) hashes it
//! and not build.zig: an edit there, to the core's own C or to a step, leaves
//! them good. So what a release library is compiled from or with is decided
//! here: this file imports nothing but internal/build/aws_lc.zig and reads no
//! option, and [`releaseLibraries`] takes from build.zig the patched trees'
//! manifest and a target's id alone.

const std = @import("std");
const aws_lc_files = @import("aws_lc.zig");

pub const Target = struct {
    /// Stable identifier used by portable artifact records. Never renumber.
    id: u32,
    /// The name the database and the build directory's `bin/` use.
    name: []const u8,
    /// The pair printed by `uname -s` and `uname -m` on this target.
    uname_os: []const u8,
    uname_arch: []const u8,
    query: std.Target.Query,
};

pub const Configuration = struct {
    /// Stable identifier used by portable artifact records. Never renumber.
    id: u32,
    name: []const u8,
    sanitize: bool,
};

pub const release_configuration = Configuration{ .id = 1, .name = "release", .sanitize = false };

pub const sanitized_configuration = Configuration{ .id = 2, .name = "sanitized", .sanitize = true };

pub const targets = [_]Target{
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
pub const lua_checks = [_][]const u8{ "-DLUAI_ASSERT", "-DLUA_USE_APICHECK" };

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
/// (COSMIC_ZIG_CACHE_SEED), and run-local's from run to run; a checkout's
/// own `zig-cache`, in its build directory, names that checkout.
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
pub const debug_dir = "-fdebug-compilation-dir=.";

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

/// The configuration headers the vendored libraries read from core/, each
/// copied into a directory of its own in the zig cache, named by its
/// contents. A module's include directory is part of every compile's flags,
/// so a directory holding more than a module needs moves that module's
/// compiles when it changes.
pub const ConfigHeaders = struct {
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

/// The copy of core/simd_text.cpp to compile, beside the headers of core/
/// it includes: one it lacks fails the compile.
fn simdText(b: *std.Build) std.Build.LazyPath {
    const copies = b.addWriteFiles();
    _ = copies.addCopyFile(b.path("core/simd_text.h"), "core/simd_text.h");
    _ = copies.addCopyFile(b.path("core/chars.h"), "core/chars.h");
    return copies.addCopyFile(b.path("core/simd_text.cpp"), "core/simd_text.cpp");
}

/// core/checked-libc/, copied: libc's headers for the checked core, with
/// glibc's nonnull arguments and its fortified copies. What is in them, and
/// when to add to them, is at the checked core in build.zig's `build`.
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

/// The patched vendored trees every core is built from, and the headers of
/// core/ the libraries read.
pub const Sources = struct {
    lua: std.Build.LazyPath,
    sqlite: std.Build.LazyPath,
    /// SQLite's own extensions, from its source tree's ext/misc/.
    sqlite_ext: std.Build.LazyPath,
    miniz: std.Build.LazyPath,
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
    /// into the zig cache.
    config: ConfigHeaders,
};

/// The trees `trees`, the manifest bin/zig wrote, names, and the headers
/// beside them.
pub fn sourcesOf(b: *std.Build, trees: []const u8) Sources {
    return .{
        .lua = patched(b, trees, "lua"),
        .sqlite = patched(b, trees, "sqlite"),
        .sqlite_ext = patched(b, trees, "sqlite-ext"),
        .miniz = patched(b, trees, "miniz"),
        .nanopb = patched(b, trees, "nanopb"),
        .bzip2 = patched(b, trees, "bzip2"),
        .xz = patched(b, trees, "xz"),
        .zstd = patched(b, trees, "zstd"),
        .cares = patched(b, trees, "cares"),
        .curl = patched(b, trees, "curl"),
        .yyjson = patched(b, trees, "yyjson"),
        .simdutf = patched(b, trees, "simdutf"),
        .expat = patched(b, trees, "expat"),
        .sha1dc = patched(b, trees, "sha1dc"),
        .mimalloc = patched(b, trees, "mimalloc"),
        .aws_lc = patched(b, trees, "aws-lc"),
        .config = configHeaders(b),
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
    std.debug.print("vendor_libs.zig: the patched trees' manifest names no {s}\n", .{name});
    std.process.exit(1);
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
    // See the core's own, at the end of build.zig's `core`.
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
pub fn vendorLibraries(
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
    // basexx.c holds base64.c and base85.c, which it includes.
    const sqlite_ext_misc = sqlite_ext.path(b, "ext/misc");
    vendorPart(b, &libraries, configuration, target, "sqlite-ext", &.{ sqlite, sqlite_ext.path(b, "src") }).addCSourceFiles(.{
        .root = sqlite_ext_misc,
        .files = &.{
            "basexx.c", "decimal.c", "series.c", "totype.c", "uint.c", "uuid.c",
        },
        .flags = &(sqlite_flags ++ [_][]const u8{"-DSQLITE_CORE=1"}),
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
        .file = simdText(b),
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
    // (Both against a whole-core LTO, before build.zig's `vendorLinked`.)
    // Where LTO runs, it already inlines across them and one file gains
    // nothing; the checked core compiles each file as written.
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

    // nanopb reads the Protocol Buffers wire format for cosmic.protobuf:
    // its stream functions, without the generated structures it is
    // usually given, which pb_common.c walks for pb_decode.c.
    vendorPart(b, &libraries, configuration, target, "nanopb", &.{nanopb}).addCSourceFiles(.{
        .root = nanopb,
        .files = &.{ "pb_common.c", "pb_decode.c" },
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
    // Apart from the C, so that the core's link can take it beside the one
    // object the optimized C becomes (build.zig's `vendorLinked`).
    vendorPart(b, &libraries, configuration, target, "aws-lc-asm", &aws_lc_includes).addCSourceFiles(.{
        .root = aws_lc,
        .files = switch (target.result.cpu.arch) {
            .x86_64 => &aws_lc_files.x86_64_linux_asm,
            .aarch64 => if (aws_lc_linux) &aws_lc_files.aarch64_linux_asm else &aws_lc_files.aarch64_macos_asm,
            else => @panic("vendor_libs.zig: no AWS-LC assembly for this architecture"),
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
        std.debug.print("vendor_libs.zig: vendor_library_names and vendorLibraries name a different number of libraries\n", .{});
        std.process.exit(1);
    }
    for (libraries.items, vendor_library_names) |library, name| {
        if (!std.mem.eql(u8, library.name, b.fmt("cosmic-{s}", .{name}))) {
            std.debug.print("vendor_libs.zig: vendor_library_names names {s} where vendorLibraries makes {s}\n", .{ name, library.name });
            std.process.exit(1);
        }
    }
    for (libraries.items) |library| {
        harden(b, library.root_module, configuration, sources.config, !std.mem.startsWith(u8, library.name, "cosmic-aws-lc-"));
        if (linkTimeOptimized(library.root_module.resolved_target.?.result, configuration)) library.lto = .full;
    }
    return libraries.items;
}

/// The archives of the release core's vendored libraries for the target of
/// `targets` whose id is `id`, in the order of [`vendor_library_names`]: what a
/// prerelease publishes. It takes `trees`, the manifest bin/zig wrote, and
/// gives back files, since a flag, a source or a target that build.zig set on
/// the steps would move no key.
pub fn releaseLibraries(b: *std.Build, trees: []const u8, id: u32) []const std.Build.LazyPath {
    for (targets) |target| {
        if (target.id != id) continue;
        return emitted(b, vendorLibraries(b, target, release_configuration, b.resolveTargetQuery(target.query), sourcesOf(b, trees)));
    }
    @panic("vendor_libs.zig: no target has the id asked for");
}

/// The archive of each library of `compiles`, in order.
pub fn emitted(b: *std.Build, compiles: []const *std.Build.Step.Compile) []const std.Build.LazyPath {
    const out = b.allocator.alloc(std.Build.LazyPath, compiles.len) catch @panic("OOM");
    for (compiles, out) |library, *path| path.* = library.getEmittedBin();
    return out;
}

/// The vendored libraries of one core, in the order [`vendorLibraries`] makes
/// them and the core links them: the archives' names are `libcosmic-<name>.a`,
/// in the build directory's `vendor-libs/<target>/` and in a bundle a
/// prerelease publishes (internal/build/vendor_libs.tl).
pub const vendor_library_names = [_][]const u8{
    "sqlite",     "sqlite-ext", "yyjson", "simdutf", "expat", "lua",  "miniz",      "sha1dc",
    "nanopb",     "bzip2",      "xz",     "zstd",    "cares", "curl", "aws-lc-ssl", "aws-lc-crypto",
    "aws-lc-asm", "mimalloc",
};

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
pub fn harden(b: *std.Build, mod: *std.Build.Module, configuration: Configuration, config: ConfigHeaders, checked_libc: bool) void {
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
/// on Linux, where zig links with LLD (build.zig's `vendorLinked`). Zig's
/// Mach-O linker cannot do LTO ("LTO requires using LLD"), so the macOS cores
/// are not. The checked core is not either: its sanitizers want each file as
/// written.
pub fn linkTimeOptimized(target: std.Target, configuration: Configuration) bool {
    return !configuration.sanitize and target.os.tag == .linux;
}

pub fn coreOptimize(configuration: Configuration) std.lang.Optimize {
    return if (configuration.sanitize) .safe else .fast;
}
