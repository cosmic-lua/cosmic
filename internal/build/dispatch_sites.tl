--- Lists the core C lines that depend on processor features, as found by the audit in
--- internal/build/dispatched_features_test.tl, along with the sites that audit names. A test that executes one of
--- those lines can have different outcomes on hosts with different processors, so its module declares `cpu_features`
--- in its [`Test.policy`]. Otherwise, [`internal.build.test`] fails the test and names the function.
---
--- Only code that cosmic itself selects by a processor feature is enforced. In a core file that reads a feature
--- (core/vector.c), this covers any function compiled for a feature (with a `target` attribute) and the branch lines
--- of any function that calls through a pointer assigned such a function. The whole branch is covered because the
--- core reports a line only where a basic block begins, and the call is usually in the middle of a block. For a call
--- outside a `switch`, the lines run from the function's first line to the call, so keep such a function short with
--- nothing before the call. The startup function that picks the implementation is not enforced, because it runs
--- whenever the file is loaded and callers run the chosen code. A core build that compiles no such function
--- (core/vector.c on aarch64, where VNNI is x86-only) has no entries there.
---
--- A function whose result depends on the processor (a site's `answers`) is enforced too, such as `vector_kernel`,
--- which names the kernel in use. A test that asserts on its result has an outcome that depends on the processor even
--- if it runs no kernel.
---
--- Entering a vendored library's dispatched code is not enforced (AWS-LC's AES, SHA and carry-less multiply
--- instructions, and Wuffs' carry-less CRC-32). Those paths compute the same output as the portable ones, so a test
--- that hashes or compresses incidentally does not depend on the processor, and enforcing them would put half the
--- suite under a processor key. A module that tests such a routine (the hash, compress and zip tests) may still
--- declare `cpu_features` so a bug in one processor's path is caught on that processor. The vendored sites stay in
--- `sites`: the audit checks the processor features a key holds ([`declared_key.dispatched`]) against them.

local c_functions = require("internal.build.c_functions")

local record dispatch_sites
  --- A file that queries processor capabilities: the first 16 hex digits of the sha256 of the lines the audit finds
  --- in it, and the features it reads by machine (none for a file that only configures a site or queries something
  --- that is not a feature).
  record Site
    lines: string
    reads: {string:{string}}
    --- Names of functions in a core file whose result depends on the processor. A test that calls one has an outcome
    --- that depends on the processor, just like a test that enters the code the site chooses.
    answers?: {string}
  end
  --- Lines of a core function that depend on the processor: its key (from [`c_functions.Span`]), its file, the lines,
  --- and why they depend on it.
  record Reach
    key: string
    path: string
    lines: {integer}
    why: string
  end
  --- Every file in the core, vendored libraries, and patches that queries what the processor supports, keyed by path
  --- in the tree.
  mut sites: {string:Site}
  --- Returns the lines in the core functions `spans` that depend on the processor, using `sources` (each file's
  --- lines).
  reaching: function(spans: {c_functions.Span}, sources: {string:{string}}): {Reach}
  --- Returns the failure message when a test whose module does not declare `cpu_features` runs any of `reaches`,
  --- based on `hits` (the core C lines it ran). The message names the functions and the fix. Returns "" if the test
  --- ran none.
  failure: function(reaches: {Reach}, hits: {string:{integer:boolean}}): string
end

local sites: {string:dispatch_sites.Site} = {
  -- AWS-LC's assembly and C select code by processor features (AES-NI and VAES, carry-less multiply, SHA-NI, AVX2 and
  -- AVX-512, MULX and ADX, and on Arm AES, PMULL, SHA-1, SHA-2, SHA-512 and SHA-3). cpu_intel.c queries cpuid and
  -- checks that the system saves vector state (OSXSAVE, then XCR0 bits 1 and 2, and bits 5 to 7 for AVX-512:
  -- `osxsave`, `xcr0_ymm`, `xcr0_zmm`) before keeping an AVX bit. It stores every kept bit in OPENSSL_ia32cap_P,
  -- which the assembly reads. Neither OPENSSL_ia32cap (patch/aws-lc/) nor OPENSSL_armcap on Arm is read to mask those
  -- bits. It also stores two bits not in the list above. One is the vendor (reserved bit 30, set for GenuineIntel:
  -- `genuine_intel`), used by the SHA-1 and SHA-256 AVX code, the AES-CBC-HMAC C, and the AES-CBC-SHA1 assembly. The
  -- other is cpuid's XSAVE (`xsave`), without which it drops ADX and which CRYPTO_cpu_perf_is_like_silvermont reads
  -- for ChaCha20. It clears XSAVE on Knights Landing and Knights Mill by model, and RDRAND on some AMD models.
  -- Neither is keyed (no CI host is either, and RDRAND only feeds the generator). The assembly reads
  -- OPENSSL_ia32cap_P directly in six files (aesni, x86_64-mont5, p256, chacha20_poly1305, aesni-sha1, aesni-sha256).
  -- It tests only these bits: AVX, AMD's XOP (always cleared), BMI1, AVX2, BMI2, ADX, SHA-NI, and the vendor.
  ["vendor/aws-lc/crypto/fipsmodule/cpucap/cpu_intel.c"] = { lines = "a4699dca49e28159", reads = { x86_64 = { "adx", "aes", "avx", "avx2", "avx512_vbmi2", "avx512bw", "avx512cd", "avx512dq",
    "avx512f", "avx512ifma", "avx512vl", "bmi1", "bmi2", "genuine_intel", "movbe", "osxsave", "pclmulqdq", "sha_ni",
    "sse4_1", "ssse3", "vaes", "vpclmulqdq", "xcr0_ymm", "xcr0_zmm", "xsave" } } },
  -- Its accessors (CRYPTO_is_AESNI_capable and the like) read the feature bits, CRYPTO_is_intel_cpu reads the vendor,
  -- and CRYPTO_cpu_perf_is_like_silvermont reads XSAVE.
  ["vendor/aws-lc/crypto/fipsmodule/cpucap/internal.h"] = { lines = "24d5860ac85709ac", reads = { x86_64 = { "adx", "aes", "avx", "avx2", "avx512_vbmi2", "avx512bw", "avx512cd", "avx512f",
    "avx512ifma", "avx512vl", "bmi1", "bmi2", "genuine_intel", "movbe", "pclmulqdq", "sha_ni", "sse4_1", "ssse3", "vaes",
    "vpclmulqdq", "xsave" },
    aarch64 = { "aes", "asimd", "pmull", "sha1", "sha2", "sha3", "sha512" } } },
  -- The Arm detectors use HWCAP and HWCAP2 on Linux and the BSDs, sysctl on Apple, Windows' own call, and QNX's call.
  -- None runs for a core that targets another system, and each sets the same features. The Apple detector also
  -- queries DIT and, since AWS-LC 5.16, SB. It issues SB as the speculation barrier after turning DIT on, or DSB and
  -- ISB otherwise. Neither chooses an output, so neither is keyed.
  ["vendor/aws-lc/crypto/fipsmodule/cpucap/cpu_aarch64_linux.c"] = { lines = "baa977436cfe19fd", reads = { aarch64 = { "aes", "asimd", "pmull", "sha1", "sha2", "sha3", "sha512" } } },
  ["vendor/aws-lc/crypto/fipsmodule/cpucap/cpu_aarch64_apple.c"] = { lines = "f8403663821eec9f", reads = { aarch64 = { "aes", "asimd", "pmull", "sha1", "sha2", "sha3", "sha512" } } },
  ["vendor/aws-lc/crypto/fipsmodule/cpucap/cpu_aarch64_freebsd.c"] = { lines = "b56766c0f5dc7cf5", reads = { aarch64 = { "aes", "asimd", "pmull", "sha1", "sha2", "sha3", "sha512" } } },
  ["vendor/aws-lc/crypto/fipsmodule/cpucap/cpu_aarch64_netbsd.c"] = { lines = "b59ae0558145e8c9", reads = { aarch64 = { "aes", "asimd", "pmull", "sha1", "sha2", "sha3", "sha512" } } },
  ["vendor/aws-lc/crypto/fipsmodule/cpucap/cpu_aarch64_openbsd.c"] = { lines = "3cb9926c80f769ea", reads = { aarch64 = { "aes", "asimd", "pmull", "sha1", "sha2", "sha3", "sha512" } } },
  ["vendor/aws-lc/crypto/fipsmodule/cpucap/cpu_aarch64_qnx.c"] = { lines = "bebb3ca7a4486d75", reads = { aarch64 = { "aes", "asimd", "pmull", "sha1", "sha2", "sha3", "sha512" } } },
  ["vendor/aws-lc/crypto/fipsmodule/cpucap/cpu_aarch64_sysreg.c"] = { lines = "c1546ad40e917acd", reads = { aarch64 = { "aes", "asimd", "pmull", "sha1", "sha2", "sha3", "sha512" } } },
  ["vendor/aws-lc/crypto/fipsmodule/cpucap/cpu_aarch64_win.c"] = { lines = "22b2fb55c06728df", reads = { aarch64 = { "aes", "asimd", "pmull", "sha1", "sha2", "sha3", "sha512" } } },
  -- Files that declare or configure the detectors and read no features: the shared Arm and 32-bit Arm headers and
  -- sources (no core targets 32-bit Arm), the getauxval wrapper, the POWER file, and the file that calls them.
  ["vendor/aws-lc/crypto/fipsmodule/cpucap/cpu_aarch64.c"] = { lines = "1e09476568b78c86", reads = {} },
  ["vendor/aws-lc/crypto/fipsmodule/cpucap/cpu_aarch64.h"] = { lines = "60983c29555b7aa0", reads = {} },
  ["vendor/aws-lc/crypto/fipsmodule/cpucap/cpu_arm_freebsd.c"] = { lines = "87534a33fcfb0a97", reads = {} },
  ["vendor/aws-lc/crypto/fipsmodule/cpucap/cpu_arm_linux.c"] = { lines = "d2d6298bf04968ea", reads = {} },
  ["vendor/aws-lc/crypto/fipsmodule/cpucap/cpu_arm_linux.h"] = { lines = "fa44b5324213ad3b", reads = {} },
  ["vendor/aws-lc/crypto/fipsmodule/cpucap/cpu_getauxval_linux.h"] = { lines = "2d11ed42c022515d", reads = {} },
  ["vendor/aws-lc/crypto/fipsmodule/cpucap/cpu_ppc64le.c"] = { lines = "66e886e7766ea668", reads = {} },
  ["vendor/aws-lc/crypto/fipsmodule/cpucap/cpucap.c"] = { lines = "a841f548d0afc3ce", reads = {} },
  -- Entropy, the library's startup, the FIPS module's one source file, two public headers and the TLS policy file:
  -- they query the processor or the auxiliary vector, or only name such a query, without choosing code (urandom.c
  -- checks for the instruction that fills the entropy pool, which no output depends on).
  ["vendor/aws-lc/crypto/crypto.c"] = { lines = "41dbe6d4e25808b4", reads = {} },
  ["vendor/aws-lc/crypto/fipsmodule/bcm.c"] = { lines = "7355850c4d9be605", reads = {} },
  ["vendor/aws-lc/crypto/rand_extra/urandom.c"] = { lines = "b37d61558f3c00f7", reads = {} },
  ["vendor/aws-lc/include/openssl/arm_arch.h"] = { lines = "51435500f249d9f9", reads = {} },
  ["vendor/aws-lc/include/openssl/crypto.h"] = { lines = "e9a2b97bc74907be", reads = {} },
  ["vendor/aws-lc/ssl/crypto_policy.cc"] = { lines = "9ddc95052144f31c", reads = {} },
  -- zstd's cpuid and the header that calls it for BMI1 and BMI2: every branch on its result is under
  -- `#if DYNAMIC_BMI2`, which vendor_libs.zig sets to 0, so it chooses no code.
  ["vendor/zstd/lib/common/cpu.h"] = { lines = "2a52cdfcf036b836", reads = {} },
  ["vendor/zstd/lib/common/zstd_internal.h"] = { lines = "7db2f12b59d3e0b4", reads = {} },
  -- mimalloc's unix primitives query the processor (riscv hwprobe and /proc/cpuinfo) only on riscv, which no core
  -- targets. They query MTE or PAC (auxv HWCAP, Apple's hw.optional.arm) only when built with MI_MTE or MI_PAC, which
  -- no core enables.
  ["vendor/mimalloc/src/prim/unix/prim.c"] = { lines = "ed47e894813693bc", reads = {} },
  -- mimalloc's elevated-process check reads auxv's AT_SECURE: no feature.
  ["vendor/mimalloc/src/prim/os.c"] = { lines = "808ecdf4e45476f7", reads = {} },
  -- mimalloc's cpuid for popcnt: only MSVC's popcount in include/mimalloc/arch.h branches on it. Clang compiles
  -- __builtin_popcount for the core's fixed target, so it chooses no code.
  ["vendor/mimalloc/src/util/libc.c"] = { lines = "12285a68c3d3caa7", reads = {} },
  -- `cpu_features` (which returns the processor's features for a key, internal/build/declared_key.tl's `features`),
  -- its declaration, and its test: none chooses code by it. Its result depends on the processor, so a test that
  -- asserts on it has a processor-dependent outcome (core/cpu_features_test.tl declares `cpu_features`). syscalls.c
  -- also queries Apple's kern.maxfilesperproc for the descriptor limit raised at startup: no feature. TODO: require a
  -- test that enters `cosmic_sys_cpu_features` to declare `cpu_features` (`answers`), once the runner can distinguish
  -- the C a worker ran from the C of child processes it started. Every `cosmic test` a test starts queries the
  -- processor for its key, so any module that runs the tool hits the function, and requiring `cpu_features` would put
  -- all of those under a processor key.
  ["core/syscalls.c"] = { lines = "33992f740039d5fd", reads = {} },
  ["core/syscalls.h"] = { lines = "bf998e448530b50b", reads = {} },
  ["core/cpu_features_test.tl"] = { lines = "17a552f0f9cb7cb8", reads = {} },
  -- The int8 dot product of [`Vector.corpus`]: selects VNNI in its AVX-512 (256-bit forms) and AVX encodings via
  -- cpuid leaf 7, when cpuid leaf 1's OSXSAVE and xgetbv's XCR0 confirm the system saves that state (`osxsave`,
  -- `xcr0_ymm`, `xcr0_zmm`). `vector_kernel` reports which kernel is in use, or switches kernels.
  ["core/vector.c"] = { lines = "cd0767ce3aa41c0c",
    reads = { x86_64 = { "avx512f", "avx512vl", "avx512_vnni", "avx_vnni", "osxsave", "xcr0_ymm", "xcr0_zmm" } },
    answers = { "vector_kernel" } },
  -- The kernel's TCP connections on Apple (sysctlbyname("net.inet.tcp.pcblist_n")),
  -- for a connection's owner: no feature.
  ["core/socket.c"] = { lines = "498e232ee4b8742e", reads = {} },
  -- The processor count on Apple (sysctlbyname("hw.ncpu")): no feature.
  ["vendor/sqlite/sqlite3.c"] = { lines = "7b27815aae63deac", reads = {} },
  -- Wuffs' detectors, which its checksums and image decoders use to select vector code. Each queries cpuid for
  -- PCLMULQDQ, POPCNT, and SSE4.2, and one also queries for AVX2. The core's target (x86-64-v3) guarantees all except
  -- PCLMULQDQ, as well as BMI2, which clang resolves without querying. POPCNT and SSE4.2 are therefore not keyed. On
  -- Arm, it uses NEON and CRC32 from the target alone.
  ["patch/wuffs/02-processor-asked-once.txt"] = { lines = "8ec6e9e2cc621c61", reads = { x86_64 = { "avx2", "pclmulqdq" } } },
  ["vendor/wuffs/release/c/wuffs-v0.4.c"] = { lines = "1c9e0ad3f440e711", reads = { x86_64 = { "avx2", "pclmulqdq" } } },
  ["vendor/simdutf/simdutf.h"] = { lines = "5b13bdd26894de2a",
    reads = { x86_64 = { "avx2", "avx512_vbmi2", "avx512_vpopcntdq", "avx512bw", "avx512cd",
      "avx512vl", "bmi1", "bmi2" } } },
}

dispatch_sites.sites = sites

--- Returns the sorted core C files that either read a processor feature or hold a function whose result depends on
--- the processor (`answers`).
local function site_files(): {string}
  local out: mut {string} = {}
  for path, site in pairs(sites) do
    if path:match("^core/.*%.c$") ~= nil and (next(site.reads) ~= nil or site.answers ~= nil) then
      out[#out + 1] = path
    end
  end
  table.sort(out)
  return out
end

--- Returns the last line number of `span` within its file's `lines`.
local function last_of(span: c_functions.Span, lines: {string}): integer
  return math.min(math.max(span.first, (span.stop or (#lines + 1)) - 1), #lines)
end

--- Returns the name at the end of `span`'s key.
local function name_of(span: c_functions.Span): string
  return span.key:match(":([^:]+)$") or span.key
end

--- Returns the line numbers in `span` whose text in `lines` matches `pattern`.
local function matching(span: c_functions.Span, lines: {string}, pattern: string): {integer}
  local found: mut {integer} = {}
  for at = span.first, last_of(span, lines) do
    if (lines[at] or ""):find(pattern) ~= nil then found[#found + 1] = at end
  end
  return found
end

--- Returns true if `text` is a `case` or `default` label opening a `switch` branch.
local function is_label(text: string): boolean
  return text:match("^%s*default%s*:") ~= nil or text:match("^%s*case%s+[^:]+:") ~= nil
end

--- Returns the lines of the branch in `span` that contains line `at`, from the opening `case` or `default` label to
--- the line before the next label at that depth (or the function's last line). If `at` is not in a branch, it returns
--- the lines from the function's first line to `at`, and entering the function reports one of those lines. The core
--- reports a line only where a basic block begins. A call in the middle of a block is not reported, and neither is a
--- line that the processor's choice leaves out. The lines of the branch are what a test that makes the call is seen
--- to run, whichever kernel the processor chooses.
local function branch_of(span: c_functions.Span, lines: {string}, at: integer): {integer}
  local opened = 0
  for line = at - 1, span.first + 1, -1 do
    if is_label(lines[line] or "") then
      opened = line
      break
    end
  end
  if opened == 0 then
    local before: mut {integer} = {}
    for line = span.first, at do
      before[#before + 1] = line
    end
    return before
  end
  local depth = #((lines[opened] or ""):match("^%s*") or "")
  local last = last_of(span, lines)
  local stop = last
  for line = at + 1, last do
    local text = lines[line] or ""
    if is_label(text) and #(text:match("^%s*") or "") <= depth then
      stop = line - 1
      break
    end
  end
  local found: mut {integer} = {}
  for line = opened, stop do
    found[#found + 1] = line
  end
  return found
end

--- Returns all line numbers of `span` in `lines`.
local function whole(span: c_functions.Span, lines: {string}): {integer}
  local found: mut {integer} = {}
  for at = span.first, last_of(span, lines) do
    found[#found + 1] = at
  end
  return found
end

--- Returns the reaches that depend on the processor in `spans` for the site file `lines` (see the top of this
--- module): functions compiled for a feature, and lines that call through a pointer assigned such a function.
local function in_site(spans: {c_functions.Span}, lines: {string}): {dispatch_sites.Reach}
  local out: mut {dispatch_sites.Reach} = {}
  local kernels: mut {string:boolean} = {}
  for _, span in ipairs(spans) do
    local above = (lines[span.first - 1] or "") .. (lines[span.first - 2] or "")
    if above:find("target%s*%(") ~= nil then
      kernels[name_of(span)] = true
      out[#out + 1] = { key = span.key, path = span.path, lines = whole(span, lines),
        why = "it is compiled for a processor feature" }
    end
  end
  if next(kernels) == nil then return out end
  local pointers: mut {string:boolean} = {}
  for name, value in table.concat(lines, "\n"):gmatch("([%a_][%w_]*)%s*=%s*([%a_][%w_]*)%s*;") do
    if kernels[value] == true then pointers[name] = true end
  end
  for _, span in ipairs(spans) do
    for pointer in pairs(pointers) do
      local calls = matching(span, lines, "%f[%w_]" .. pointer .. "%s*%(")
      local seen: mut {integer:boolean} = {}
      local at: mut {integer} = {}
      for _, call in ipairs(calls) do
        for _, line in ipairs(branch_of(span, lines, call)) do
          if seen[line] == nil then
            seen[line] = true
            at[#at + 1] = line
          end
        end
      end
      table.sort(at)
      if #at > 0 then
        out[#out + 1] = { key = span.key, path = span.path, lines = at,
          why = "it calls the code chosen by the processor's features (" .. pointer .. ")" }
      end
    end
  end
  return out
end

--- Returns reaches for the functions in `spans` (from the site file `lines`) named in `names`. Their result depends
--- on the processor, so every line of each function is a reach.
local function answering(spans: {c_functions.Span}, lines: {string},
                         names: {string}): {dispatch_sites.Reach}
  local named: mut {string:boolean} = {}
  for _, name in ipairs(names) do
    named[name] = true
  end
  local out: mut {dispatch_sites.Reach} = {}
  for _, span in ipairs(spans) do
    if named[name_of(span)] == true then
      out[#out + 1] = { key = span.key, path = span.path, lines = whole(span, lines),
        why = "its answer is the processor's own" }
    end
  end
  return out
end

function dispatch_sites.reaching(spans: {c_functions.Span},
                                 sources: {string:{string}}): {dispatch_sites.Reach}
  local out: mut {dispatch_sites.Reach} = {}
  for _, path in ipairs(site_files()) do
    local lines = sources[path]
    if lines ~= nil then
      local those: mut {c_functions.Span} = {}
      for _, span in ipairs(spans) do
        if span.path == path then those[#those + 1] = span end
      end
      local site = assert(sites[path])
      local chosen: {dispatch_sites.Reach} = {}
      if next(site.reads) ~= nil then chosen = in_site(those, lines) end
      for _, each in ipairs(chosen) do
        out[#out + 1] = each
      end
      -- A file that reads a feature but compiles no feature-specific code on this core (core/vector.c on aarch64)
      -- produces no processor-dependent result.
      if next(site.reads) == nil or #chosen > 0 then
        for _, each in ipairs(answering(those, lines, site.answers or {})) do
          out[#out + 1] = each
        end
      end
    end
  end
  return out
end

function dispatch_sites.failure(reaches: {dispatch_sites.Reach}, hits: {string:{integer:boolean}}): string
  local ran: mut {string:string} = {}
  for _, each in ipairs(reaches) do
    local here = hits[each.path]
    if here ~= nil and ran[each.key] == nil then
      for _, at in ipairs(each.lines) do
        if here[at] == true then
          ran[each.key] = each.key .. ": " .. each.why .. " (line " .. tostring(at) .. ")"
          break
        end
      end
    end
  end
  local keys: mut {string} = {}
  for key in pairs(ran) do
    keys[#keys + 1] = key
  end
  if #keys == 0 then return "" end
  table.sort(keys)
  local lines: mut {string} = {}
  for _, key in ipairs(keys) do
    lines[#lines + 1] = "  " .. tostring(ran[key])
  end
  return "the test runs C that chooses code by the processor's features or returns them, which its key does not " ..
    "hold, so its pass would stand on a host of another processor:\n" .. table.concat(lines, "\n") ..
    "\n  declare cpu_features = true in the module's Test.policy, which keys its tests by the " ..
    "processor's features (doc/testing.md, \"processor features\")"
end

return dispatch_sites
