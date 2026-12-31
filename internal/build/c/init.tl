--- Checks this tree's own C against the mechanical items of the review checklist ([`internal.build.c.rules`]) using
--- the syntax tree that clang prints ([`internal.build.c.tree`]). `cosmic fix` runs this check over every C file it
--- covers.
---
--- The syntax tree comes from the pinned zig's `cc` with the includes and defines that build a core, so headers
--- resolve and macros expand the way the build sees them. Those includes and defines are written out here rather than
--- read from build.zig, because build.zig has no machine-readable form for them. If this list drifts from build.zig,
--- the drift shows up as a compile error, which fails the check. Every host targets x86_64-linux-musl (the core's
--- first target and the one `COSMIC_TARGET_ID` names), so headers come from the pinned zig rather than the host.
---
--- The code a preprocessor branch keeps differs by target and configuration. A file is also dumped under each of the
--- other `variants` (the core's other targets and the checked core's defines) when its text or an included tree
--- header names a macro that distinguishes them ([`sensitive`]). Each finding says which variants reported it.
---
--- A compile starts the pinned zig directly if it is installed (`compiler`), or [`bin/zig`] to fetch it if it is not.
--- When nothing else confines a test, each compiler starts under a policy ([`compiler_policy`]) granting the system's
--- programs, what the compiler runs from, and what it compiles:
---
--- - only when [`bin/zig`] runs the compile, the scripts and pins that name the zig it runs, and the bootstrap cosmic
---   that runs internal/build/zig.tl;
--- - that zig's own install with its library unpatched (patch/zig-lib/'s records touch only `zig build` and the wasm
---   core's allocator, which is zig code, not C);
--- - the include directories and each file's own directory;
--- - the check's own directory for caches (including the cores extracted by the bootstrap cosmic's launcher,
---   [`c.own_caches`]) and dependency files.
---
--- In a test's sandboxed worker, the compiler runs inside the sandbox that every child process inherits, as declared
--- by the test's [`Test.policy`]. In an unsandboxed worker, the compiler gets its own root containing only those
--- paths if the kernel supports one; if not, it runs unconfined. Either way, the test's verdict stands on what the
--- test declared.
---
--- The compiler receives only the environment variables named by `passed`. An override naming another zig or
--- bootstrap cosmic declares no policy. Its compilers start like any other process a test starts.

local Child = require("cosmic.child")
local Env = require("cosmic.env")
local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Sandbox = require("cosmic.sandbox")
local String = require("cosmic.string")
local sys = require("cosmic.sys")
local gen_syscalls = require("internal.build.gen_syscalls")
local confine = require("internal.build.confine")
local layout = require("internal.build.c.layout")
local link_files = require("internal.build.link_files")
local rules = require("internal.build.c.rules")
local tree = require("internal.build.c.tree")
local Zig = require("internal.build.zig")
local plural = require("lang.plural")
local Clock = require("cosmic.clock")
local Sqlite = require("cosmic.sqlite")
local check_memo = require("internal.build.check_memo")
local MemoFan = require("internal.build.memo_fan")
local inputs = require("internal.build.c.inputs")
local type landed_base = require("internal.build.landed_base")

local record c
  --- The result of checking one file: its findings, or why it could not be checked.
  record Outcome
    file: string
    mut findings?: mut {rules.Finding}
    mut trouble?: string
    --- The names of the variants it was checked under, in order.
    variants?: mut {string}
  end

  --- One way the core is built, as far as its C can tell: the compiler's
  --- target and the defines the build gives it.
  record Variant
    name: string
    target: string
    defines: {string}
    --- The macros whose appearance in a file's tree lets it differ from the first variant's.
    tells: {string}
    --- Macros that cause the analyzer to also read the file under this variant, or empty if the analyzer never runs
    --- for this variant.
    analyzed: {string}
  end

  --- One compile: the file, by index, and the variant, by index.
  record Job
    file: integer
    variant: integer
    --- True if the job runs clang's static analyzer over the file instead of dumping its tree.
    analyze?: boolean
  end

  mut variants: {c.Variant}
  mut wasm: c.Variant
  mut own_warnings: {string}
  analyzed: function(path: string): boolean
end

--- Maximum number of compilers run at once: one per available processor, up to 8. A dump is CPU-bound, so running
--- more compilers than processors only uses more memory. A clang process dumping a large file holds 50-90 MB, and
--- this process holds each captured dump until it is read. Eight at once on two processors holds about 800 MB.
local parallel <const> = math.min(8, Proc.cpu_count())

--- Minimum number of dumps to justify spawning a copy of this process ([`MemoFan.fan`]). Each dump takes a tenth of a
--- second or more.
local least_dumps <const> = 4

--- Compile timeout in seconds for a dump-only run, and for a run that also runs the analyzer (which takes far longer
--- on a large file).
local dump_seconds <const> = 120
local analysis_seconds <const> = 600

--- Maximum number of bytes kept from a dump. core/vector.c's dump is 19 MB, which exceeds Child's default of 16 MiB,
--- and a dump that loses its beginning would be checked only from where it resumes.
local dump_limit <const> = 256 * 1024 * 1024

--- Returns the directories the compiler searches for included headers, in search order. Paths are relative to `root`
--- when `cwd` is `root`, so the tree's own headers are named relative to the tree ([`core/guard.h`]).
local function include_dirs(root: string, cwd: string): {string}
  local prefix = if cwd == root then "" else root .. "/" end
  local out: mut {string} = {}
  for _, dir in ipairs({
      "core", "vendor/lua/src", "vendor/sqlite",
      "vendor/aws-lc/include", "vendor/aws-lc", "vendor/wuffs/release/c",
      "vendor/zstd/lib",
      "vendor/sha1dc", "vendor/mimalloc/include", "vendor/wabt/wasm2c", "vendor/simde",
  }) do
    out[#out + 1] = prefix .. dir
  end
  return out
end

--- Macros that distinguish another target from the first (the compiler's own macros, plus the id and name defined by
--- the build), and the checked core from a release core. A file whose tree names none of them cannot differ.
local target_tells <const>: {string} = {
  "__APPLE__", "__MACH__", "__linux__", "__aarch64__", "__arm64__", "__x86_64__",
  "__amd64__", "__NR_", "COSMIC_TARGET",
}
--- Macros that distinguish a target on another system or architecture from the first target. The analyzer, which
--- takes seconds on a large file, reads a file for such a target only if the file's text names one of these macros.
--- These lists do not detect a branch on a system header macro alone (`MSG_NOSIGNAL`).
local system_tells <const>: {string} = { "__APPLE__", "__MACH__", "__linux__" }
local machine_tells <const>: {string} = { "__aarch64__", "__arm64__", "__x86_64__", "__amd64__" }

local checked_tells <const>: {string} = {
  "COSMIC_CHECKED", "COSMIC_CONFIGURATION", "LUAI_ASSERT", "LUA_USE_APICHECK",
}

--- The defines the checked core adds to its own C (build.zig's
--- `checked_flags`, `lua_checks`).
local checked_defines <const>: {string} = {
  "-DCOSMIC_TARGET_ID=1", "-DCOSMIC_TARGET_NAME=\"x86_64-linux-musl\"",
  "-DCOSMIC_CHECKED", "-DLUAI_ASSERT", "-DLUA_USE_APICHECK",
  "-DCOSMIC_CONFIGURATION_ID=2", "-DCOSMIC_CONFIGURATION_NAME=\"sanitized\"",
}

--- Build variants whose C can differ, matching `targets` and `sanitized_configuration` in build.zig
--- (internal/build/c/variants_test.tl keeps this list in sync with build.zig). Every file is dumped under the first
--- variant, and under the other variants only when [`sensitive`] says the file's tree can differ. The checked core is
--- built for the host's target, which is any of the three, and is checked on the first variant. The other targets'
--- checked cores share those branches except for what the target variants already show.
c.variants = {
  { name = "x86_64-linux-musl", target = "x86_64-linux-musl", defines = {
    "-DCOSMIC_TARGET_ID=1", "-DCOSMIC_TARGET_NAME=\"x86_64-linux-musl\"",
    "-DCOSMIC_CONFIGURATION_ID=1", "-DCOSMIC_CONFIGURATION_NAME=\"release\"" },
    tells = target_tells, analyzed = {} },
  { name = "aarch64-linux-musl", target = "aarch64-linux-musl", defines = {
    "-DCOSMIC_TARGET_ID=2", "-DCOSMIC_TARGET_NAME=\"aarch64-linux-musl\"",
    "-DCOSMIC_CONFIGURATION_ID=1", "-DCOSMIC_CONFIGURATION_NAME=\"release\"" },
    tells = target_tells, analyzed = machine_tells },
  { name = "aarch64-macos", target = "aarch64-macos", defines = {
    "-DCOSMIC_TARGET_ID=3", "-DCOSMIC_TARGET_NAME=\"aarch64-macos\"",
    "-DCOSMIC_CONFIGURATION_ID=1", "-DCOSMIC_CONFIGURATION_NAME=\"release\"" },
    tells = target_tells, analyzed = system_tells },
  { name = "x86_64-linux-musl checked", target = "x86_64-linux-musl", defines = checked_defines, tells = checked_tells,
    analyzed = {} },
}

--- Warning flags (as errors) used when building the core's own C, matching `own_warnings` in build.zig (verified by
--- internal/build/c/variants_test.tl). The analyzer and the dumps of `warned` files in [`c.check`] run with these
--- flags.
c.own_warnings = {
  "-Wall", "-Wextra", "-Werror", "-Wshadow", "-Wconversion", "-Wsign-conversion", "-Wundef", "-Wwrite-strings",
  "-Wmissing-prototypes", "-Wstrict-prototypes", "-Wimplicit-fallthrough", "-Wvla", "-Wmissing-noreturn",
}

--- Returns true if `cosmic check` runs clang's static analyzer over `path` (relative to the root). This covers the
--- core's own C, excluding its tests and vendored libraries (whose findings belong to them). Nothing else runs the
--- analyzer. No build runs it.
function c.analyzed(path: string): boolean
  local own = path:match("^core/[^/]+%.c$") or path:match("^core/wasm/[^/]+%.c$") or path:match("^core/native/[^/]+%.c$") or
    path:match("^core/kernel/[^/]+%.c$")
  return own ~= nil and not String.ends_with(path, "_test.c")
end

--- The defines passed to the analyzer instead of a target's defines.
local analyze_defines <const>: {string} = {
  "-DCOSMIC_TARGET_ID=1", "-DCOSMIC_TARGET_NAME=\"analyze\"",
  "-DCOSMIC_CONFIGURATION_ID=1", "-DCOSMIC_CONFIGURATION_NAME=\"analyze\"",
}

--- The variant used to dump every file in core/wasm/ instead of the variants, because only the wasm core includes
--- them. It matches `target` and `flags` in internal/build/wasm.zig, which internal/build/c/variants_test.tl
--- verifies.
c.wasm = { name = "wasm32-wasi", target = "wasm32-wasi", defines = {
  "-DCOSMIC_TARGET_ID=32", "-DCOSMIC_TARGET_NAME=\"wasm32-wasi\"",
  "-DCOSMIC_CONFIGURATION_ID=1", "-DCOSMIC_CONFIGURATION_NAME=\"release\"",
  "-D_WASI_EMULATED_SIGNAL", "-D_WASI_EMULATED_PROCESS_CLOCKS", "-D_WASI_EMULATED_MMAN", "-D_WASI_EMULATED_GETPID",
  "-Dmalloc=cosmic_wasm_malloc", "-Dcalloc=cosmic_wasm_calloc", "-Drealloc=cosmic_wasm_realloc" },
  tells = {}, analyzed = {} }

--- Returns true if `file`, relative to the root, is part of the wasm core.
local function wasm_own(file: string): boolean
  return String.starts_with(file, "core/wasm/")
end

--- Returns the compiler command line for `file` under `variant`, using `zig` to run it ([`compiler`]). By default, it
--- dumps the syntax tree. When `analyze` is true, it runs clang's static analyzer with the core's own warnings,
--- treating every finding as an error and writing the report to `report`. `report` defaults to `/dev/null` so the
--- command line used for a memo's key stays the same from run to run.
local function command(root: string, zig: string, file: string, cwd: string, asked: c.Variant, analyze?: boolean,
                       report?: string, warned?: boolean): {string}
  local variant = if wasm_own(file) then c.wasm else asked end
  local out: mut {string} = { zig, "cc", "-target", variant.target }
  if analyze == true then
    -- zig moves clang's report to the file named by `-o`, which must be a path zig can write beside.
    for _, word in ipairs({ "-S", "--analyze", "-Xanalyzer", "-analyzer-werror", "-o", report or "/dev/null" }) do
      out[#out + 1] = word
    end
  else
    for _, word in ipairs({ "-E", "-o", "/dev/null", "-Xclang", "-ast-dump" }) do
      out[#out + 1] = word
    end
  end
  -- Enable the core's warnings as errors for the analyzer and, when `warned` is true, for every variant's dump. A
  -- dump that warns fails, so a warning from another target's branch (such as a variable only the Linux branch reads)
  -- fails here instead of first in that target's CI leg.
  if analyze == true or warned == true then
    for _, word in ipairs(c.own_warnings) do
      out[#out + 1] = word
    end
  end
  for _, word in ipairs({
      "-fno-color-diagnostics", "-std=c11", "-Wno-unused-command-line-argument",
      "-DLUA_USE_POSIX",
      "-DCOSMIC_PORTABLE_REQUIRED_TARGET_MASK=UINT64_C(1)",
      "-DCOSMIC_PORTABLE_RELEASE_CONFIGURATION_ID=1",
  }) do
    out[#out + 1] = word
  end
  for _, define in ipairs(if analyze == true and not wasm_own(file) then analyze_defines else variant.defines end) do
    out[#out + 1] = define
  end
  for _, dir in ipairs(include_dirs(root, cwd)) do
    out[#out + 1] = "-I" .. dir
  end
  out[#out + 1] = file
  return out
end

--- The complete set of environment variables passed to a compiler. These are the variables that [`bin/zig`],
--- [`bin/cosmic-bootstrap`], the bootstrap cosmic, and [`internal/build/zig.tl`] read: cache locations, overrides,
--- and how to reach and trust a download. Nothing else is passed from an environment that changes with every `cd`.
local passed <const> = {
  "PATH", "HOME", "XDG_CACHE_HOME", "TMPDIR",
  "COSMIC_ZIG", "COSMIC_ZIG_CACHE", "COSMIC_ZIG_GLOBAL_CACHE",
  "COSMIC_BOOTSTRAP", "COSMIC_BOOTSTRAP_ATTEMPTS", "COSMIC_BOOTSTRAP_VERIFY",
  "COSMIC_PORTABLE_CACHE",
  "SSL_CERT_FILE", "SSL_CERT_DIR", "CURL_CA_BUNDLE",
  "http_proxy", "https_proxy", "no_proxy", "all_proxy",
  "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "ALL_PROXY",
}

--- Returns the environment variables listed in `passed` that are set in this process.
local function environment(): {string:string}
  local out: mut {string:string} = {}
  for _, name in ipairs(passed) do
    local value = Env.get(name)
    if value ~= nil then out[name] = value end
  end
  return out
end

--- Returns the directory where a standalone run keeps checked compiles ([`internal.build.standalone`]) from
--- [`Fs.cache_dir`], or nil if [`Fs.cache_dir`] returns nil. bin/zig's run of internal/build/zig.tl reads and writes
--- this directory. Without it, every compile rechecks internal/build/zig.tl (about 0.8 s on the release named by
--- internal/ci/cosmic-driver.pin), so checking a few files under each variant takes seconds longer than the compiles
--- themselves.
local function standalone_compiles(variables: {string:string}): string?
  local dir, _ = Fs.cache_dir("standalone", { environment = variables })
  return dir
end

--- Returns the sandbox policy for compilers started by a test when nothing confines the test itself
--- ([`confine.unheld_test`]). The policy allows reading and executing `reads`, writing `writes` and the test's own
--- directories, running the system's programs, using `env`, and no network. Returns nil when compilers run
--- unconfined: no test is running (`cosmic check`), a sandboxed worker already confines them, or this host lacks a
--- policy requirement (Landlock, user namespaces, its own /proc, or a root caller's permission to map another user).
--- internal/build/c/rules_test.tl skips when a compiler runs unconfined and reports `nest`, which fails any CI leg
--- that promises it. If the host refuses the policy for any other reason (such as root without CAP_SYS_ADMIN), the
--- compile fails.
-- TODO: hold the compilers of `cosmic check` too, which run on every
-- machine that checks the tree, once their start's cost is measured.
local function compiler_policy(reads: {string}, writes: {string}, env: {string:string}): Sandbox.Policy?
  local own = confine.unheld_test()
  if own == nil then return nil end
  -- Landlock first: the probe of user namespaces raises on a system that is not Linux.
  local abi, _ = confine.landlock_abi()
  if abi == nil then return nil end
  local userns, _ = confine.userns_available()
  if not userns or not confine.own_proc_given() or (sys.getuid() == 0 and not confine.may_map_ids()) then
    return nil
  end
  local grants: mut {Sandbox.Grant} = { { profile = "system" }, { profile = "programs" }, { calls = "fork" } }
  local function give(paths: {string}, letters: string)
    for _, path in ipairs(paths) do
      local there, _ = Fs.stat(path)
      if there ~= nil then grants[#grants + 1] = { path = path, letters = letters } end
    end
  end
  give(reads, "rx")
  give(writes, "rwxc")
  give(own, "rwxc")
  return { grants = grants, isolate = { "file" }, setup = { set_env = env, tmp = true } }
end

--- Returns the path to the bootstrap cosmic with sha256 `digest` (the pin's third line) in the cache located by
--- `variables` (`cosmic-<sha256>` from [`bin/cosmic-bootstrap`]). If it is not cached yet (a cleared cache or a new
--- pin), fetches it first by running bin/cosmic-bootstrap with `--raw-path` unconfined using `variables`. A confined
--- compiler ([`compiler_policy`]) has read-only cache access and no network, so it could not fetch it and every check
--- would fail with the fetch error. bin/cosmic already runs this fetch when it starts the check, so this runs only
--- when bin/cosmic did not. Returns nil and an error message if the file is still missing afterward. If the script
--- could not start (such as in a test sandbox without the script or `sh`), the error names the script and the startup
--- error instead of a fetch that never ran.
function c.bootstrap_cosmic(root: string, variables: {string:string}, digest: string): string?, string
  local dir, _ = Fs.cache_dir("bootstrap", { environment = variables, make = false })
  local path = if dir ~= nil then dir .. "/cosmic-" .. digest else nil end
  local function cached(): string?
    if path == nil then return nil end
    local st, _ = Fs.stat(path)
    if st == nil then return nil end
    return path
  end
  local found = cached()
  if found ~= nil then return found, "" end
  local script = root .. "/bin/cosmic-bootstrap"
  local result, trouble = Child.run({ script, "--raw-path" }, {
    env = variables, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(600),
  })
  found = cached()
  if found ~= nil then return found, "" end
  local why = "the bootstrap cosmic internal/ci/cosmic-driver.pin names is not cached" ..
    (if path ~= nil then " at " .. path else "" end)
  if result == nil then
    local there_status, _ = Fs.status(script)
    local there = there_status ~= nil and there_status.exists
    why = why .. ", and " .. script .. ", which fetches it, could not start" ..
      (if there ~= true then " (it is not there)" else "" end)
    if trouble.message ~= "" then why = why .. ": " .. tostring(trouble) end
    return nil, why
  end
  why = why .. ", and bin/cosmic-bootstrap could not fetch it"
  local said = ((result.stderr or ""):gsub("%s+$", ""))
  if said ~= "" then why = why .. ": " .. said end
  return nil, why
end

--- Returns the toolchain paths outside the tree that [`bin/zig`] finds from the pins using `variables`: the pinned
--- zig install directory, the list of paths outside the tree that the compiler runs from, and the sha256 of the
--- bootstrap cosmic that [`bin/cosmic-bootstrap`] runs internal/build/zig.tl on (the pin's third line, or nil if the
--- pin names none). The compiler also runs from that bootstrap cosmic once [`c.bootstrap_cosmic`] has it, while the
--- cores its launcher extracts are the check's own ([`c.own_caches`]). Returns nil, an empty list, and nil if an
--- override names a zig or a bootstrap cosmic outside the pins.
---
--- When [`bin/zig`] runs the compile (`compiler`), the host programs the scripts run (`sh`, `dirname`, `sed`, `wc`,
--- and `tr` from `PATH`, plus the launcher's `uname` and `stat`) come only from the sandbox: the system's paths, the
--- tree's paths, and the test's own paths. A test's sandboxed worker receives the system's paths only when its module
--- declares `system`. Its key records what is installed there from the package database and the host's reported
--- system identity ([`declared_key.system_identity`]), not by walking those paths, so replacing a tool outside the
--- package manager changes no key unless the host names it in COSMIC_SYSTEM_ID. A compiler confined in an unsandboxed
--- worker receives the system's paths like any confined process. Any `PATH` directory outside those paths is
--- unavailable to it.
local function toolchain(root: string, variables: {string:string}, direct: boolean):
    string?, mut {string}, string?
  -- A compile that starts the pinned zig directly runs no bootstrap cosmic, so COSMIC_BOOTSTRAP does not affect it.
  for _, name in ipairs(if direct then { "COSMIC_ZIG" } else { "COSMIC_ZIG", "COSMIC_BOOTSTRAP" } end) do
    local value = variables[name]
    if value ~= nil and value ~= "" then return nil, {}, nil end
  end
  local pin, _ = Fs.read(root .. "/internal/ci/cosmic-driver.pin")
  local cache, _ = Fs.cache_dir("zig", { environment = variables, make = false })
  if cache == nil then return nil, {}, nil end
  local install, _ = Zig.pinned_install(root, cache)
  if install == nil then return nil, {}, nil end
  local digest = (pin or ""):match("^[^\n]*\n[^\n]*\n(%x+)")
  return install.path, { install.path }, digest
end

--- Returns the program a compile starts and whether it is zig itself. Uses COSMIC_ZIG from `variables` if set, or the
--- pinned zig if `variables` locates its install and it exists. In those cases, the compile starts no script, no
--- bootstrap cosmic, and no host programs (`sh`, `sed`, `dirname`, `sha256sum`, and others that [`bin/zig`], its
--- delegated script, and the launcher otherwise run before zig). If the pinned zig is not installed yet, returns
--- [`bin/zig`], which fetches it.
local function compiler(root: string, variables: {string:string}): string, boolean
  local named = variables["COSMIC_ZIG"]
  if named ~= nil and named ~= "" then return named, true end
  local cache, _ = Fs.cache_dir("zig", { environment = variables, make = false })
  if cache ~= nil then
    local zig, _ = Zig.pinned_program(root, cache)
    if zig ~= nil then return zig, true end
  end
  return root .. "/bin/zig", false
end

--- Returns the verdict-key text for the zig binary a test worker would start in a check ([`compiler`]), used by the
--- runner to evaluate the `pinned_zig` requirement ([`internal.build.host_requires`]). Returns nil and an error
--- message if the worker cannot start zig. Uses COSMIC_ZIG from `variables` (which a sandboxed worker with
--- `sandboxed` set can access only under the zig cache granted by its policy), or else the pinned zig installed in
--- that cache. If neither is available, a check would start [`bin/zig`], which a sandboxed worker cannot run (no `sh`
--- or bin/cosmic-bootstrap) and an offline worker cannot use to fetch zig.
function c.worker_zig(root: string, variables: {string:string}, sandboxed: boolean): string?, string
  local install_it = "run bin/zig version, or bin/zig build boot with COSMIC_BOOT_SEED=0, to install it " ..
    "(a seeded boot takes a release core and installs none)"
  local cache, trouble = Fs.cache_dir("zig", { environment = variables, make = false })
  local named = variables["COSMIC_ZIG"]
  if named ~= nil and named ~= "" then
    local there_status, _ = Fs.status(named)
    local there = there_status ~= nil and there_status.exists
    if there ~= true then return nil, "COSMIC_ZIG names " .. named .. ", which is not there" end
    if sandboxed then
      local real, _ = Fs.absolute(named)
      local cache_real: string? = nil
      if cache ~= nil then cache_real, _ = Fs.absolute(cache) end
      if real == nil or cache_real == nil or real:sub(1, #cache_real + 1) ~= cache_real .. "/" then
        return nil, "COSMIC_ZIG names " .. named .. ", outside the zig cache (" .. (cache or tostring(trouble)) ..
          ") a sandboxed worker is given"
      end
    end
    return "COSMIC_ZIG " .. named, ""
  end
  if cache == nil then
    return nil, "there is no zig cache (" .. tostring(trouble) .. "); " .. install_it
  end
  local zig, why = Zig.pinned_program(root, cache)
  if zig == nil then
    return nil, "the pinned zig bin/zig.pin names is not installed (" .. why .. "); " .. install_it
  end
  return Fs.basename(Fs.dirname(zig)), ""
end

--- Returns a copy of compiler environment `env` with every writable cache placed in `deps`, the check's own writable
--- directory under confinement. For zig's caches, `-E` keeps nothing a later compile reuses, and a confined compiler
--- must not share a cache with other builds. For the cores extracted by the bootstrap cosmic's launcher
--- (COSMIC_PORTABLE_CACHE), this matches a sandboxed worker's own cores (`own_cores` in
--- internal/build/test_sandbox.tl). A compiler confined in an unsandboxed worker could only read the host's core
--- cache, which fails when no core is cached for the bootstrap cosmic yet (a fresh or cleared cache, or a new pin,
--- because the launcher cannot create its staging entry) and would run any core another program extracted there. A
--- check that compiles extracts the core afresh (a copy and a hash), while a check settled by the memo starts no
--- launcher.
function c.own_caches(env: {string:string}, deps: string): {string:string}
  local out: mut {string:string} = {}
  for name, value in pairs(env) do
    out[name] = value
  end
  out["COSMIC_ZIG_CACHE"] = deps .. "/zig-project"
  out["COSMIC_ZIG_GLOBAL_CACHE"] = deps .. "/zig-global"
  -- Variables that zig itself reads, matching what [`bin/zig`] sets for zig ([`Zig.passthrough_environment`]), for
  -- compiles that start zig directly ([`compiler`]).
  out["ZIG_LOCAL_CACHE_DIR"] = deps .. "/zig-project"
  out["ZIG_GLOBAL_CACHE_DIR"] = deps .. "/zig-global"
  out["COSMIC_PORTABLE_CACHE"] = deps .. "/cores"
  return out
end

--- Returns every cosmic C file (`.c` and `.h`) under `dir`, relative to `dir` and sorted, as found by the link walk
--- ([`link_files.checked`]). Returns nil and an error message if walking `dir` fails.
function c.sources(dir: string): {string}?, string
  local files, trouble = link_files.walk(dir)
  if files == nil then return nil, trouble end
  local out: mut {string} = {}
  for _, file in ipairs(files) do
    if link_files.checked(file, true) == "c" then out[#out + 1] = file end
  end
  return out, ""
end

--- Returns what the binding headers under `root` (core/syscalls.h and core/process.h) declare each binding returns. A
--- missing header declares nothing.
local function declared_in(root: string): {string: rules.Declared}
  local out: mut {string: rules.Declared} = {}
  for _, derivation in ipairs(gen_syscalls.targets) do
    local header, _ = Fs.read(root .. "/" .. derivation.target.header)
    if header == nil then continue end
    local found, _ = gen_syscalls.read(header)
    if found == nil then continue end
    for _, call in ipairs(found.calls) do
      local descriptors: mut {integer} = {}
      for i, parameter in ipairs(call.parameters) do
        if gen_syscalls.descriptor(parameter) then
          descriptors[#descriptors + 1] = i
        end
      end
      out[call.name] = { count = #call.results, fallible = #call.results == 3,
        effect = #call.results > 0 and (call.results[1].kind == "boolean" or call.results[1].kind == "false"),
        descriptors = descriptors }
    end
  end
  return out
end

--- Encodes a compile's outcome for a memo: its findings and what the unit defines and refers to.
local function encoded(findings: {rules.Finding}, unit: rules.Unit): string
  local rows: mut {{string}} = {}
  for _, f in ipairs(findings) do
    rows[#rows + 1] = { "F", f.file, tostring(f.line), f.rule, f.within, f.message }
  end
  local names: mut {string} = {}
  for name in pairs(unit.defines) do
    names[#names + 1] = name
  end
  table.sort(names, function(a: string, b: string): boolean return a < b end)
  for _, name in ipairs(names) do
    local place = unit.defines[name] or { file = "", line = 0 }
    rows[#rows + 1] = { "D", name, place.file, tostring(place.line) }
  end
  local referred: mut {string} = {}
  for name in pairs(unit.refers) do
    referred[#referred + 1] = name
  end
  table.sort(referred, function(a: string, b: string): boolean return a < b end)
  for _, name in ipairs(referred) do
    rows[#rows + 1] = { "R", name }
  end
  return check_memo.encode(rows)
end

--- Returns field `i` of a memo row.
local function field(fields: {string}, i: integer): string
  return fields[i] or ""
end

--- Returns the findings and unit for `file` decoded from `text` ([`encoded`]), or nil if `text` is malformed.
local function decoded(file: string, text: string): mut {rules.Finding}?, rules.Unit?
  local findings: mut {rules.Finding} = {}
  local unit: rules.Unit = { file = file, defines = {}, refers = {} }
  for _, fields in ipairs(check_memo.decode(text)) do
    local kind = fields[1]
    if kind == "F" and #fields == 6 and math.tointeger(tonumber(field(fields, 3))) ~= nil then
      findings[#findings + 1] = { file = field(fields, 2), line = math.tointeger(tonumber(field(fields, 3))) or 0,
        rule = field(fields, 4), within = field(fields, 5), message = field(fields, 6) }
    elseif kind == "D" and #fields == 4 and math.tointeger(tonumber(field(fields, 4))) ~= nil then
      unit.defines[field(fields, 2)] = { file = field(fields, 3), line = math.tointeger(tonumber(field(fields, 4))) or 0 }
    elseif kind == "R" and #fields == 2 then
      unit.refers[field(fields, 2)] = true
    else
      return nil, nil
    end
  end
  return findings, unit
end

--- Returns `declared` as text in a stable order, as part of what determines a compile's outcome.
local function declared_text(declared: {string: rules.Declared}): string
  local names: mut {string} = {}
  for name in pairs(declared) do
    names[#names + 1] = name
  end
  table.sort(names, function(a: string, b: string): boolean return a < b end)
  local parts: mut {string} = {}
  for _, name in ipairs(names) do
    local d = declared[name] or { count = 0, fallible = false, effect = false, descriptors = {} }
    local at: mut {string} = {}
    for _, position in ipairs(d.descriptors) do
      at[#at + 1] = tostring(position)
    end
    parts[#parts + 1] = name .. " " .. tostring(d.count) .. " " .. tostring(d.fallible) .. " " .. tostring(d.effect) ..
      " " .. table.concat(at, ",")
  end
  return table.concat(parts, "\n")
end

--- Returns the check outcome for `file`, along with what `file` defines and refers to.
local function outcome(root: string, file: string, result: Child.Result?, trouble: string,
                       declared: {string: rules.Declared}, limit: integer):
    c.Outcome, rules.Unit?
  if result == nil then
    return { file = file, trouble = trouble }, nil
  end
  if not result.ok then
    local err = tostring(result.stderr or "")
    local said = if err:find("[-Werror,", 1, true) ~= nil then
      "it does not compile under the core's warnings, which are errors (build.zig's own_warnings):\n"
      else "clang could not read it:\n" end
    return { file = file, trouble = said .. (err:gsub("\n+$", "")) }, nil
  end
  if result.truncated then
    return { file = file, trouble = "its syntax tree is larger than " .. plural.count(limit, "byte") ..
        ", the most that is read of one" }, nil
  end
  local decls = tree.parse(tostring(result.stdout or ""), root)
  local unreadable = rules.unreadable(decls)
  if unreadable ~= nil then return { file = file, trouble = unreadable }, nil end
  return { file = file, findings = rules.check(decls, file, declared) },
    rules.unit(decls, file, declared)
end

--- The memo value for a passing analyzer run. A run that finds something is run again so it reports the finding
--- again.
local analyzed_clean <const> = "analyzed 1"

--- The modules that define what a cached analyzer pass means: this module, which builds clang's command line and
--- reads its report ([`analysis`]), and [`internal.build.c.inputs`], which records everything clang reads. Because a
--- pass is clang's own result on that input, editing a module they load leaves the pass valid and can only change the
--- key ([`check_memo.own_salt`]). The exception is a bug in starting clang that makes it read a different file than
--- its inputs name (such as a wrong working directory). When such a bug is fixed, raise the salt's version.
local analysis_code <const>: {string} = { "internal.build.c", "internal.build.c.inputs" }

--- The files that must be unchanged from when main's checks ran for main's analyzer passes to stay valid here
--- ([`internal.build.landed`]), in addition to what each run read: `analysis_code`, what chooses the analyzed files,
--- and the compiler.
local analysis_files <const>: {string} = {
  "internal/build/c/init.tl", "internal/build/c/inputs.tl", "internal/build/fix/init.tl", "bin/zig.pin",
}

--- The memo value stored under the keys of all dumps for a tree whose files all passed main's checks
--- ([`internal.build.landed`]). It records only that they pass, not what each defines or refers to.
local landed_clean <const> = "landed 1"

--- Returns true if `report`, a property list written by clang's analyzer, says that the analyzer found nothing.
function c.reports_nothing(report: string): boolean
  return report:find("<key>diagnostics</key>%s*<array>%s*</array>") ~= nil and report:find("</plist>%s*$") ~= nil
end

--- Returns the outcome of running the analyzer on `file` under `variant`: a finding for each warning reported (every
--- warning fails because of `-analyzer-werror` and `-Werror`), or the reason why if clang failed without naming a
--- line. The run passes only if clang exited cleanly and the file `report` says the analyzer found nothing. A kept
--- pass outlives changes to what starts a program and reads its exit.
local function analysis(file: string, variant: string, result: Child.Result?, trouble: string, report: string): c.Outcome
  if result == nil then return { file = file, trouble = trouble } end
  if result.ok then
    local said, _ = Fs.read(report)
    if said ~= nil and c.reports_nothing(said) then return { file = file, findings = {} } end
    return { file = file, trouble = "the analyzer ended well, but wrote no report that it found nothing" }
  end
  local err = tostring(result.stderr or "")
  local findings: mut {rules.Finding} = {}
  for line in err:gmatch("[^\n]+") do
    local at, row, kind, message = line:match("^(.-):(%d+):%d+: ([%a ]+): (.*)$")
    if at ~= nil and row ~= nil and message ~= nil and (kind == "warning" or kind == "error" or kind == "fatal error") then
      findings[#findings + 1] = { file = at, line = math.tointeger(row) or 0, rule = "analyzer", within = "the file",
        message = message, variants = { variant } }
    end
  end
  if #findings == 0 then
    return { file = file, trouble = "the analyzer could not read it:\n" .. (err:gsub("\n+$", "")) }
  end
  return { file = file, findings = findings }
end

--- Returns true if `files` includes every C file under `cwd` that compiles on its own. Only then are all cross-file
--- references to a function known.
local function whole(cwd: string, files: {string}): boolean
  -- A tree that cannot be walked is not known to be whole: sharing goes
  -- unjudged, and every file named is still checked on its own.
  local all, _ = c.sources(cwd)
  if all == nil then return false end
  local named: mut {string: boolean} = {}
  for _, file in ipairs(files) do
    while file:sub(1, 2) == "./" do file = file:sub(3) end
    named[file] = true
  end
  for _, file in ipairs(all) do
    if String.ends_with(file, ".c") and named[file] ~= true then return false end
  end
  return true
end

--- Returns element `position` of `list`. The caller's loop or count keeps `position` within `list`.
local function nth<T>(list: {T}, position: integer): T
  return (must(list[position], "a position is within the list"))
end

--- Returns the value stored under `key` in `map`. This file sets `key` before reading it.
local function held_in<K is Key, V>(map: {K: V}, key: K): V
  return (must(map[key], "the key was set before it is read"))
end

--- Sorts `jobs` by file size, largest first, using `path` to get each job's file path. Larger files take longer to
--- analyze, and a long job started last would run on alone.
local function longest_first(jobs: mut {integer}, path: function(integer): string)
  local sizes: mut {integer: integer} = {}
  for _, job in ipairs(jobs) do
    local status, _ = Fs.stat(path(job))
    sizes[job] = if status ~= nil then status.size else 0 end
  end
  table.sort(jobs, function(a: integer, b: integer): boolean
    local size_a, size_b = held_in(sizes, a), held_in(sizes, b)
    if size_a ~= size_b then return size_a > size_b end
    return a < b
  end)
end

--- Returns true if the text of `file` (a path relative to `cwd`), or of a tree header it includes, names one of
--- `tells`. That tells whether its tree can differ from the first variant's under a variant with those `tells`. A
--- header is found as the compiler finds the tree's own headers, beside the including file or in core/. An unreadable
--- header is treated as differing. `memo` caches the result for each path.
local function sensitive(root: string, cwd: string, file: string, tells: {string},
                         memo: mut {string: boolean}): boolean
  local function visit(path: string, stack: mut {string: boolean}): boolean
    local remembered = memo[path]
    if remembered ~= nil then return remembered end
    if stack[path] == true then return false end
    stack[path] = true
    local text, _ = Fs.read(path)
    local found = text == nil
    if text ~= nil then
      for _, name in ipairs(tells) do
        if text:find(name, 1, true) then
          found = true
          break
        end
      end
    end
    if not found and text ~= nil then
      for name in ("\n" .. text):gmatch('\n%s*#%s*include%s*"([^"\n]+)"') do
        for _, dir in ipairs({ Fs.dirname(path), root .. "/core" }) do
          local header = dir .. "/" .. name
          local present_status, _ = Fs.status(header)
          local present = present_status ~= nil and present_status.exists
          if present == true then
            if visit(header, stack) then found = true end
            break
          end
        end
        if found then break end
      end
    end
    stack[path] = nil
    -- A header met inside a cycle is not final until the cycle's start is.
    if found or next(stack) == nil then memo[path] = found end
    return found
  end
  return visit(if file:sub(1, 1) == "/" then file else cwd .. "/" .. file end, {})
end

--- Settles in `results` the remaining compiles in `jobs` (those with a key in `keys`) that passed main's checks
--- ([`internal.build.landed`]), as [`c.check`] describes, and stores each in `store`. `reads` lists the files each
--- compile could read. `every` holds the keys of the whole tree's dumps, or nil if the run does not cover the whole
--- tree or a dump has no key; when `every` is nil, no dump is settled. `passed_keys` holds the key under which each
--- analyzer run taken from main is stored. Like a dump key, it is derived from this check's whole code and its core,
--- because it is not a verdict clang gave here and a run that checks as CI does must not find it.
local function settle_landed(store: Sqlite.Handle, landed: function(): landed_base.Base?, jobs: {c.Job}, files: {string},
                             keys: mut {integer: string}, passed_keys: {integer: string}, reads: {integer: {string}},
                             results: mut {integer: c.Outcome}, every: string?)
  local dumps_due = false
  for j in pairs(keys) do
    if nth(jobs, j).analyze ~= true then dumps_due = true end
  end
  local function settle(j: integer)
    results[j] = { file = nth(files, nth(jobs, j).file), findings = {} }
    keys[j] = nil
  end
  local function settle_dumps()
    dumps_due = false
    for j in ipairs(jobs) do
      if keys[j] ~= nil and nth(jobs, j).analyze ~= true then settle(j) end
    end
  end
  local tree_key = check_memo.key(landed_clean, "c", every or "")
  if dumps_due and every ~= nil and check_memo.get(store, "c", tree_key) == landed_clean then
    settle_dumps()
  end
  if next(keys) == nil then return end
  local base = landed()
  -- A header taken out can have another found in its place, or be what a probe (`__has_include`) found.
  if base == nil or not base:all(analysis_files) or not base:keeps({ "%.[ch]$", "^core/", "^vendor/" }) then
    return
  end
  -- A dump depends on the rules and what they load. Besides its own reads, every file is checked against the core's
  -- declarations, which `runs` compares too.
  local same_tree = every ~= nil and dumps_due and base:runs({ "internal.build.c" })
  for j, job in ipairs(jobs) do
    local read = reads[j]
    local same = read ~= nil and base:all(read)
    if job.analyze ~= true then
      if not same then same_tree = false end
    elseif same then
      local key = passed_keys[j]
      if keys[j] ~= nil and key ~= nil then
        check_memo.put(store, "c", key, analyzed_clean)
        settle(j)
      end
    end
  end
  if dumps_due and same_tree then
    check_memo.put(store, "c", tree_key, landed_clean)
    settle_dumps()
  end
end

--- Checks each file in `files` (paths relative to `cwd`, which defaults to `root`, cosmic's own tree), running a few
--- compilers at a time. Returns outcomes in the order of `files`. A header included by more than one file is checked
--- with each, and any finding in it is reported once. When `files` includes every C file under `cwd` and every file
--- could be read, functions declared in a header that no file but the defining one refers to under any variant
--- ("single-file") are also reported, with the defining file. `limit` is the maximum number of bytes read from one
--- file's syntax tree, defaulting to `dump_limit`. A file with a larger tree is refused rather than half checked.
--- With `store`, a database for [`internal.build.check_memo`], a compile whose inputs have not changed
--- ([`internal.build.c.inputs`]) is skipped: its stored result is read from the memo, and new results are saved
--- there. A run over every C file drops unused rows. Each file named in `analyze` also runs through clang's static
--- analyzer under the first variant and every
--- other variant whose branches it contains (the variant's `analyzed`), with the core's own warnings. Analyzer
--- findings join the file's findings under rule `analyzer`, and the memo caches runs that found nothing. With
--- `warned`, every dump also treats the core's warnings as errors (`cosmic fix` in cosmic's own tree). A file that
--- warns under a variant fails and names that variant, so warnings in another target's branch are caught locally.
---
--- `landed` is called only if a compile remains to run and returns what passed main's checks. A file whose analyzer
--- run would read exactly what it read on main passes the analyzer, which is not run. If that holds for every file in
--- the tree, no file is compiled, because no rule reads files outside these ("single-file" reads what they all refer
--- to). If one file changes, every file is dumped again because that rule inspects them all, but only changed files
--- are analyzed.
function c.check(root: string, files: {string}, cwd?: string, limit?: integer, store?: Sqlite.Handle,
                 analyze?: {string: boolean}, warned?: boolean, landed?: function(): landed_base.Base?): {c.Outcome}
  cwd = cwd or root
  local declared = declared_in(root)
  local outcomes: mut {c.Outcome} = {}
  local units: mut {integer: rules.Unit} = {}
  local which: mut {Child.Handle: integer} = {}
  -- One compile per file under the first variant, and one under each other variant in which the file's tree can
  -- differ.
  local jobs: mut {c.Job} = {}
  local ran: mut {integer: mut {integer}} = {}
  local memo: mut {integer: mut {string: boolean}} = {}
  for i, _ in ipairs(files) do
    ran[i] = { 1 }
    jobs[#jobs + 1] = { file = i, variant = 1 }
  end
  -- One run of the analyzer for each file `analyze` names, after every dump, so that a file's first job
  -- under each variant is its dump.
  local analyzing = false
  if analyze ~= nil then
    for i, file in ipairs(files) do
      if analyze[file] == true then
        analyzing = true
        jobs[#jobs + 1] = { file = i, variant = 1, analyze = true }
      end
    end
  end
  for v = 2, #c.variants do
    memo[v] = {}
    for i, file in ipairs(files) do
      if not wasm_own(file) and sensitive(root, cwd, file, nth(c.variants, v).tells, held_in(memo, v)) then
        local used = held_in(ran, i)
        used[#used + 1] = v
        jobs[#jobs + 1] = { file = i, variant = v }
      end
    end
  end
  -- Run the analyzer again for each target whose branches appear in the file or in a tree header it includes.
  if analyze ~= nil then
    for v = 2, #c.variants do
      local named: mut {string: boolean} = {}
      for i, file in ipairs(files) do
        if analyze[file] == true and not wasm_own(file) and sensitive(root, cwd, file, nth(c.variants, v).analyzed, named) then
          jobs[#jobs + 1] = { file = i, variant = v, analyze = true }
        end
      end
    end
  end
  local results: mut {integer: c.Outcome} = {}
  local env = environment()
  local zig, direct = compiler(root, env)
  local install, runs_from, bootstrap_digest = toolchain(root, env, direct)
  local made_deps, deps_trouble = Fs.mkdtemp("cosmic-c-deps-")
  if made_deps == nil then
    for i, file in ipairs(files) do
      outcomes[i] = { file = file, trouble = "no directory for its compiler's caches: " .. tostring(deps_trouble) }
    end
    return outcomes
  end
  local deps: string = made_deps
  env = c.own_caches(env, deps)
  local function absolute(path: string): string
    return if path:sub(1, 1) == "/" then path else cwd .. "/" .. path end
  end
  local dirs: mut {string} = {}
  for _, dir in ipairs(include_dirs(root, cwd)) do
    dirs[#dirs + 1] = absolute(dir)
  end
  -- The memo key for each compile whose inputs are known and whose outcome is not yet cached; cached compiles are
  -- settled here.
  local keys: mut {integer: string} = {}
  local passed_keys: mut {integer: string} = {}
  -- The files each keyed compile could read, and the key of every keyed dump (`unkeyed` records if any dump has no
  -- key).
  local read_by: mut {integer: {string}} = {}
  local dump_keys: mut {string} = {}
  local unkeyed = false
  local stored = false
  if store ~= nil and install ~= nil then
    local prepared, _ = check_memo.prepare(store, "c")
    stored = prepared
    -- In the transaction the other began.
    if stored then local _, _ = check_memo.prepare(store, "analysis", true) end
  end
  if store ~= nil and stored then
    local salt = check_memo.salt(root, { "internal/build/c/init.tl", "internal/build/c/rules.tl", "internal/build/c/tree.tl", "internal/build/c/inputs.tl",
      "internal/build/check_memo.tl", "internal/build/gen_syscalls.tl", "lang/plural.tl" }, "c 2")
    -- When run from the root, the compiler receives only paths under the root, so its output for a file is the same
    -- at any checkout path and checkouts on a host can share it.
    local place = if cwd == root then "." else root .. "\0" .. cwd end
    local context = place .. "\0" .. tostring(limit or dump_limit) .. "\0" .. declared_text(declared)
    local analysis_salt = check_memo.own_salt(analysis_code, "analysis 1")
    local readers: mut {integer: inputs.Reader} = {}
    local first_reader: inputs.Reader? = nil
    for j, job in ipairs(jobs) do
      local file = assert(files[job.file])
      local words = command(root, zig, file, cwd, assert(c.variants[job.variant]), job.analyze, nil, warned)
      -- The analyzer's command line under a variant is a reader of its own.
      local which_reader = if job.analyze == true then -job.variant else job.variant end
      local reader = readers[which_reader]
      if reader == nil then
        reader = inputs.reader(root, dirs, words, first_reader)
        if first_reader == nil then first_reader = reader end
        readers[which_reader] = reader
      end
      local read, read_files = inputs.key(reader, absolute(file), words, assert(install))
      if read == nil then
        unkeyed = true
      else
        read_by[j] = read_files
        local findings, unit: mut {rules.Finding}?, rules.Unit?
        if job.analyze == true then
          local key = check_memo.key(analysis_salt, "c", place .. "\0" .. read)
          local passed_key = check_memo.key(salt, "c", context .. "\0" .. read)
          passed_keys[j] = passed_key
          -- Only a run the analyzer passed is kept.
          if check_memo.get(store, "analysis", key) == analyzed_clean or
              check_memo.get(store, "c", passed_key) == analyzed_clean then
            results[j] = { file = file, findings = {} }
          else
            keys[j] = key
          end
        else
          local key = check_memo.key(salt, "c", context .. "\0" .. read)
          dump_keys[#dump_keys + 1] = key
          local text = check_memo.get(store, "c", key)
          if text ~= nil then
            findings, unit = decoded(file, text)
          end
          if findings ~= nil and unit ~= nil then
            results[j] = { file = file, findings = findings }
            units[j] = unit
          else
            keys[j] = key
          end
        end
      end
    end
  end
  if store ~= nil and landed ~= nil and cwd == root and next(keys) ~= nil then
    settle_landed(store, landed, jobs, files, keys, passed_keys, read_by, results,
      if unkeyed or not whole(cwd, files) then nil else table.concat(dump_keys, "\0") end)
  end
  local function compile(policy?: Sandbox.Policy)
    -- A compile the memo settled is not run.
    local dumps: mut {integer} = {}
    local analyses: mut {integer} = {}
    for j, job in ipairs(jobs) do
      if results[j] == nil then
        if job.analyze == true then
          analyses[#analyses + 1] = j
        else
          dumps[#dumps + 1] = j
        end
      end
    end
    local function report_of(j: integer): string
      return deps .. "/analysis-" .. tostring(j) .. ".plist"
    end
    local function path_of(j: integer): string
      return absolute(nth(files, nth(jobs, j).file))
    end
    longest_first(dumps, path_of)
    longest_first(analyses, path_of)
    -- A child started by a copy ends with the copy, which can be killed if it runs too long. If no policy holds it,
    -- only zig ends with the copy, leaving clang with no reader for its dump.
    local function start(j: integer, in_copy: boolean): (Child.Handle) | (nil, Failure)
      local job = nth(jobs, j)
      return Child.start(
        command(root, zig, nth(files, job.file), cwd, nth(c.variants, job.variant), job.analyze,
          report_of(j), warned), { timeout_ns = Child.FOREVER,
            cwd = cwd, env = if policy == nil then env else nil end, policy = policy, stdout = "capture", stderr = "capture",
            capture_limit = limit or dump_limit, ends_with_parent = in_copy,
          })
    end
    -- Records the rule results for job `j` and saves them to the memo.
    local function settle(j: integer, findings: mut {rules.Finding}, unit: rules.Unit, text: string)
      results[j] = { file = unit.file, findings = findings }
      units[j] = unit
      local key = keys[j]
      if store ~= nil and key ~= nil then check_memo.put(store, "c", key, text) end
    end
    -- Reading a dump takes as long as clang takes to make it, so a single process reading them all keeps other
    -- processors waiting. Copies of this process each make and read a share. Any dump a copy did not settle, whether
    -- for lack of memory for copies or because clang refused the file, is run below where its error is reported.
    local run_pid = sys.getpid()
    local _ = MemoFan.fan(#dumps, function(pieces: {integer}, keep: function(key: string, value: string))
      for _, piece in ipairs(pieces) do
        -- A run that was killed wants no more dumps.
        if sys.getppid() ~= run_pid then return end
        local j = nth(dumps, piece)
        local handle, _ = start(j, true)
        if handle ~= nil then
          local result, _ = handle:wait(Clock.seconds(dump_seconds))
          local _, _ = handle:close()
          if result ~= nil then
            local made, unit = outcome(root, nth(files, nth(jobs, j).file), result, "", declared, limit or dump_limit)
            local findings = made.findings
            if findings ~= nil and unit ~= nil then keep(tostring(j), encoded(findings, unit)) end
          end
        end
      end
    end, function(key: string, text: string)
      local j = math.tointeger(tonumber(key)) or 0
      local findings, unit = decoded(nth(files, nth(jobs, j).file), text)
      if findings ~= nil and unit ~= nil then settle(j, findings, unit, text) end
    end, least_dumps)
    local due: mut {integer} = {}
    for _, j in ipairs(dumps) do
      if results[j] == nil then due[#due + 1] = j end
    end
    for _, j in ipairs(analyses) do
      due[#due + 1] = j
    end
    local running: mut {Child.Handle} = {}
    local next_due = 1
    while next_due <= #due or #running > 0 do
      while #running < parallel and next_due <= #due do
        local started = nth(due, next_due)
        next_due = next_due + 1
        local handle, trouble = start(started, false)
        if handle == nil then
          results[started] = { file = nth(files, nth(jobs, started).file), trouble = tostring(trouble) }
        else
          running[#running + 1] = handle
          which[handle] = started
        end
      end
      if #running > 0 then
        local limit_s = if analyzing then analysis_seconds else dump_seconds end
        local done, failed = Child.wait_any(running, Clock.seconds(limit_s))
        if done == nil then
          local trouble = failed.message
          if failed.kind == "timeout" then
            trouble = "clang did not finish in " .. plural.count(limit_s, "second")
          end
          for _, handle in ipairs(running) do
            local _, _ = handle:close()
            local stopped = held_in(which, handle)
            which[handle] = nil
            results[stopped] = { file = nth(files, nth(jobs, stopped).file), trouble = trouble }
          end
          running = {}
        else
          local result, wait_failed = done:wait()
          local wait_trouble = if wait_failed ~= nil then wait_failed.message else "" end
          local finished = held_in(which, done)
          local job = nth(jobs, finished)
          local made, unit: c.Outcome, rules.Unit?
          if job.analyze == true then
            made = analysis(nth(files, job.file), nth(c.variants, job.variant).name, result, wait_trouble,
              report_of(finished))
            local made_key = keys[finished]
            if store ~= nil and made_key ~= nil and made.findings ~= nil and #assert(made.findings) == 0 then
              check_memo.put(store, "analysis", made_key, analyzed_clean)
            end
          else
            made, unit = outcome(root, nth(files, job.file), result, wait_trouble, declared, limit or dump_limit)
          end
          results[finished] = made
          -- A compile that made findings made a unit too.
          local findings = made.findings
          if findings ~= nil and unit ~= nil then
            settle(finished, findings, unit, encoded(findings, unit))
          end
          -- A finished handle keeps its Result, whose dump can be tens of megabytes: let it go.
          which[done] = nil
          local still: mut {Child.Handle} = {}
          for _, handle in ipairs(running) do
            if handle ~= done then still[#still + 1] = handle end
          end
          running = still
        end
      end
    end
  end
  local compiled, trouble = pcall(function(): string
    if install == nil then
      compile()
      return ""
    end
    -- Fetch the bootstrap cosmic if it is not cached, and only if an unsettled compile remains to run. A compile that
    -- cannot run records the reason why, and a settled compile keeps its outcome.
    local unanswered: mut {integer} = {}
    for j in ipairs(jobs) do
      if results[j] == nil then unanswered[#unanswered + 1] = j end
    end
    if #unanswered == 0 then return "" end
    if bootstrap_digest ~= nil and not direct then
      local variables: mut {string:string} = {}
      for name, value in pairs(env) do
        variables[name] = value
      end
      -- Try once: if a fetch fails here, running bin/cosmic tries again.
      if variables["COSMIC_BOOTSTRAP_ATTEMPTS"] == nil then
        variables["COSMIC_BOOTSTRAP_ATTEMPTS"] = "1"
      end
      local bootstrap, why = c.bootstrap_cosmic(root, variables, bootstrap_digest)
      if bootstrap == nil then
        for _, j in ipairs(unanswered) do
          results[j] = { file = nth(files, nth(jobs, j).file), trouble = why }
        end
        return ""
      end
      runs_from[#runs_from + 1] = bootstrap
    end
    -- Paths granted to the compiler in addition to what it runs from: the tree's toolchain files, the include
    -- directories, and each file's own directory, where headers beside it are found.
    local reads: mut {string} = {}
    local seen: mut {string: boolean} = {}
    local function give(path: string)
      if seen[path] ~= true then
        seen[path] = true
        reads[#reads + 1] = path
      end
    end
    -- Grant the scripts and pins only when [`bin/zig`] runs the compile.
    if not direct then
      for _, path in ipairs({ "bin/zig", "bin/cosmic-bootstrap", "bin/zig.pin", "internal/build/zig.tl",
          "internal/ci/cosmic-driver.pin", "internal/ci/bootstrap-files.txt" }) do
        give(root .. "/" .. path)
      end
    end
    for _, path in ipairs(runs_from) do
      give(path)
    end
    for _, dir in ipairs(include_dirs(root, cwd)) do
      give(absolute(dir))
    end
    for _, file in ipairs(files) do
      give(Fs.dirname(absolute(file)))
    end
    local writes: mut {string} = { deps }
    local kept = if direct then nil else standalone_compiles(env) end
    if kept ~= nil then writes[#writes + 1] = kept end
    compile(compiler_policy(reads, writes, env))
    return ""
  end)
  local _, _ = Fs.remove_tree(deps)
  local is_whole = whole(cwd, files)
  if store ~= nil and stored then
    -- Only a run over every file may drop unused rows.
    local partial = not (is_whole and compiled)
    check_memo.finish(store, "analysis", partial, true)
    check_memo.finish(store, "c", partial)
  end
  if not compiled then error(trouble, 0) end
  -- The unit of each file under each variant it was read under, by that variant.
  local by_variant: mut {integer: mut {integer: rules.Unit}} = {}
  -- A file's outcome starts from the first variant and adds findings from the other variants. A variant that could
  -- not be read fails the file, naming the variant if it is not the first.
  local at: mut {string: rules.Finding} = {}
  for i, file in ipairs(files) do
    local variants: mut {string} = {}
    local findings: mut {rules.Finding} = {}
    local out: c.Outcome = { file = file, variants = variants }
    outcomes[i] = out
    local made: mut {integer: rules.Unit} = {}
    by_variant[i] = made
    for _, v in ipairs(held_in(ran, i)) do
      local job = 0
      for j, candidate in ipairs(jobs) do
        if candidate.file == i and candidate.variant == v then
          job = j
          break
        end
      end
      local result = held_in(results, job)
      local name = nth(c.variants, v).name
      variants[#variants + 1] = name
      local reported = result.findings
      if reported == nil then
        out.findings = nil
        out.trouble = (if v == 1 then "" else name .. ": " end) .. assert(result.trouble)
        break
      end
      if v == 1 then out.findings = findings end
      local unit = units[job]
      if unit ~= nil then made[v] = unit end
      for _, f in ipairs(reported) do
        local key = f.file .. ":" .. tostring(f.line) .. ":" .. f.rule .. ":" .. f.within
        local same = at[key]
        if same == nil then
          f.variants = { name }
          at[key] = f
          findings[#findings + 1] = f
        else
          local named = assert(same.variants)
          named[#named + 1] = name
        end
      end
    end
    -- A file whose first variant could not be read has no findings to
    -- keep from the others.
    if out.trouble ~= nil then out.findings = nil end
  end
  -- Add the analyzer's findings to the file's findings. An unreadable analyzer run fails the file, just like an
  -- unreadable dump.
  for j, job in ipairs(jobs) do
    if job.analyze == true then
      local result = held_in(results, j)
      local out = nth(outcomes, job.file)
      local reported, out_findings = result.findings, out.findings
      if reported == nil then
        out.findings = nil
        out.trouble = out.trouble or ((if job.variant == 1 then "" else nth(c.variants, job.variant).name .. ": " end) ..
          "the analyzer: " .. assert(result.trouble))
      elseif out_findings ~= nil then
        for _, f in ipairs(reported) do
          -- A finding reported under two targets is listed once, naming both.
          local same: rules.Finding? = nil
          for _, found in ipairs(out_findings) do
            if found.rule == f.rule and found.file == f.file and found.line == f.line and found.message == f.message then
              same = found
            end
          end
          if same == nil then
            out_findings[#out_findings + 1] = f
          else
            local named = assert(same.variants)
            local name = nth(c.variants, job.variant).name
            named[#named + 1] = name
          end
        end
      end
    end
  end
  if is_whole then
    -- An unreadable file has unknown references, so its own error is the finding rather than guesses about the rest.
    local known = true
    for i = 1, #files do
      for _, v in ipairs(held_in(ran, i)) do
        if held_in(by_variant, i)[v] == nil then known = false end
      end
    end
    -- Every file's unit under each variant. A file not dumped under a variant has the same tree as under the first
    -- variant.
    local by_all: mut {{rules.Unit}} = {}
    for v = 1, if known then #c.variants else 0 end do
      local every: mut {rules.Unit} = {}
      for i = 1, #files do
        local made = held_in(by_variant, i)
        every[i] = made[v] or held_in(made, 1)
      end
      by_all[v] = every
    end
    for i = 1, #files do
      local findings = nth(outcomes, i).findings
      for _, f in ipairs(rules.single_file(i, by_all)) do
        local named: mut {string} = {}
        for _, v in ipairs(held_in(ran, i)) do
          if nth(nth(by_all, v), i).defines[f.within] ~= nil then
            named[#named + 1] = nth(c.variants, v).name
          end
        end
        f.variants = named
        if findings ~= nil then findings[#findings + 1] = f end
      end
    end
  end
  local seen: mut {string: boolean} = {}
  for _, o in ipairs(outcomes) do
    local o_findings = o.findings
    if o_findings ~= nil then
      local kept: mut {rules.Finding} = {}
      for _, f in ipairs(o_findings) do
        -- The analyzer can report several things on one line; each is its own.
        local said = if f.rule == "analyzer" then ":" .. f.message else "" end
        local key = f.file .. ":" .. tostring(f.line) .. ":" .. f.rule .. said
        if seen[key] ~= true then
          seen[key] = true
          kept[#kept + 1] = f
        end
      end
      o.findings = kept
    end
  end
  return outcomes
end

--- Returns the C file `source` formatted according to [`internal.build.c.layout`]. Returns nil and an error message
--- if formatting would change more than whitespace.
function c.laid_out(source: string): string?, string
  return layout.rendered(source)
end

return c
