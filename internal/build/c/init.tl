--- This tree's own C, checked against the review checklist's mechanical
--- items ([`internal.build.c.rules`]) over the syntax tree clang prints of it
--- ([`internal.build.c.tree`]). `cosmic fix` runs it over every C file it covers.
---
--- The tree comes from the pinned zig's `cc`, with the includes and
--- defines a core is built with, so a header resolves and a macro expands
--- the way the build sees it. They are written out here rather than read
--- from build.zig, which has no form a program can read them from; an
--- include or define this list drifts from shows up as a compile error,
--- and a compile error fails the check. It targets x86_64-linux-musl, the
--- core's first target and the one `COSMIC_TARGET_ID` names, on every
--- host, so a header is the pinned zig's own rather than the host's.
---
--- The code a preprocessor branch keeps differs with the target and the
--- configuration, so a file is also dumped under each of the other
--- `variants` -- the core's other targets, and the checked core's
--- defines -- when it can differ: when its text, or the text of a header
--- of the tree it includes, names a macro that tells them apart
--- ([`sensitive`]). A finding says which variants reported it.
---
--- A compile starts the pinned zig itself where it is installed
--- (`compiler`), and [`bin/zig`], which fetches it, where it is not.
--- In a test nothing else holds, each compiler starts under a policy
--- ([`compiler_policy`]), given what it runs from and what it compiles,
--- plus the system's programs:
---
--- - only where [`bin/zig`] runs the compile, the scripts and pins that
---   name the one zig it runs, and the bootstrap cosmic that runs
---   internal/build/zig.tl;
--- - that zig's own install, its library unpatched: patch/zig-lib/'s
---   records touch only `zig build` and the allocator of the wasm core,
---   which is zig's code and no C;
--- - the include directories and each file's own;
--- - a directory of the check's own for caches (the cores the bootstrap
---   cosmic's launcher extracts among them, [`c.own_caches`]) and
---   dependency files.
---
--- In a test's sandboxed worker, the sandbox every process it starts
--- inherits holds the compiler, as the test's [`Test.policy`] declares. In
--- an unsandboxed worker the compiler gets a root of its own holding
--- those paths alone, where the kernel gives one. Where the kernel gives
--- none, it runs unconfined. Either way its test's verdict stands on
--- what the test declared.
---
--- The compiler is given only the environment `passed` names. An
--- override naming another zig or bootstrap cosmic declares nothing:
--- its compilers start as any process a test starts does.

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
local plural = require("internal.build.plural")
local Clock = require("cosmic.clock")
local Sqlite = require("cosmic.sqlite")
local check_memo = require("internal.build.check_memo")
local MemoFan = require("internal.build.memo_fan")
local inputs = require("internal.build.c.inputs")
local type landed_base = require("internal.build.landed_base")

local record c
  --- What checking one file came to: its findings, or why it could not
  --- be checked.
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
    --- Those for which the analyzer reads the file under this variant too, none where it never does.
    analyzed: {string}
  end

  --- One compile: the file, by index, and the variant, by index.
  record Job
    file: integer
    variant: integer
    --- Whether the job runs clang's static analyzer over the file, not a dump of its tree.
    analyze?: boolean
  end

  mut variants: {c.Variant}
  mut wasm: c.Variant
  mut own_warnings: {string}
  analyzed: function(path: string): boolean
end

--- How many compilers run at once: one for each processor this process may run on, up to 8. A dump is CPU-bound, so
--- more at once than processors only adds memory: a clang dumping a large file holds 50-90 MB, and this process holds
--- each dump it captures until it is read. Eight at once on two processors held about 800 MB.
local parallel <const> = math.min(8, Proc.cpu_count())

--- The fewest dumps a copy of this process is made for ([`MemoFan.fan`]): each takes a tenth of a second or more.
local least_dumps <const> = 4

--- How long a compile is waited for in a run of dumps alone, and in one that also runs the analyzer, which takes far
--- longer over a large file.
local dump_seconds <const> = 120
local analysis_seconds <const> = 600

--- How much of a dump is kept: core/vector.c's is 19 MB, more than Child's default of 16 MiB, and a dump that lost its beginning would be
--- checked only from where it resumes.
local dump_limit <const> = 256 * 1024 * 1024

--- Where the compiler looks for an included header, in its order. The
--- paths are relative to the root when the compiler runs there, so the
--- tree's own headers are named as its own ([`core/guard.h`]).
local function include_dirs(root: string, cwd: string): {string}
  local prefix = if cwd == root then "" else root .. "/" end
  local out: mut {string} = {}
  for _, dir in ipairs({
      "core", "vendor/lua/src", "vendor/sqlite",
      "vendor/aws-lc/include", "vendor/aws-lc", "vendor/wuffs/release/c",
      "vendor/zstd/lib",
      "vendor/sha1dc", "vendor/mimalloc/include",
  }) do
    out[#out + 1] = prefix .. dir
  end
  return out
end

--- The macros that tell a target from the first (the compiler's own, and
--- the id and name the build defines), and the checked core from a
--- release one: a file whose tree names none of them cannot differ.
local target_tells <const>: {string} = {
  "__APPLE__", "__MACH__", "__linux__", "__aarch64__", "__arm64__", "__x86_64__",
  "__amd64__", "__NR_", "COSMIC_TARGET",
}
--- The macros that tell a target of another system, or of another architecture, from the first: the analyzer, which
--- takes seconds over a large file, reads a file for such a target only where its text names one. They do not tell a
--- branch on a macro of a system header alone (`MSG_NOSIGNAL`).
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

--- The ways the core is built whose C can differ, as build.zig's
--- `targets` and `sanitized_configuration` have them, written out here
--- like the includes (internal/build/c/variants_test.tl holds them to build.zig's).
--- The first is what every file is dumped under; the others only when
--- [`sensitive`] says its tree can differ. The checked core is built for
--- the host's target, which is any of the three; it is checked on the
--- first, whose branches the other targets' checked cores share but for
--- what the target variants already show.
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

--- The warnings the core's own C builds under, as errors (build.zig's `own_warnings`, which internal/build/c/variants_test.tl
--- holds this to): the analyzer and the dumps of [`c.check`]'s `warned` run under them.
c.own_warnings = {
  "-Wall", "-Wextra", "-Werror", "-Wshadow", "-Wconversion", "-Wsign-conversion", "-Wundef", "-Wwrite-strings",
  "-Wmissing-prototypes", "-Wstrict-prototypes", "-Wimplicit-fallthrough", "-Wvla", "-Wmissing-noreturn",
}

--- Whether `path`, relative to the root, is a file `cosmic check` runs clang's static analyzer over: the core's own C, not
--- its tests or the vendored libraries, whose findings are theirs. Nothing else runs it: no build does.
function c.analyzed(path: string): boolean
  return (path:match("^core/[^/]+%.c$") or path:match("^core/wasm/[^/]+%.c$")) ~= nil and not String.ends_with(path, "_test.c")
end

--- The defines the analyzer is given in place of a target's.
local analyze_defines <const>: {string} = {
  "-DCOSMIC_TARGET_ID=1", "-DCOSMIC_TARGET_NAME=\"analyze\"",
  "-DCOSMIC_CONFIGURATION_ID=1", "-DCOSMIC_CONFIGURATION_NAME=\"analyze\"",
}

--- What every file of core/wasm/ is dumped under in place of the variants, as only the core for wasm holds it
--- (internal/build/wasm.zig's `target` and `flags`, which internal/build/c/variants_test.tl holds this to).
c.wasm = { name = "wasm32-wasi", target = "wasm32-wasi", defines = {
  "-DCOSMIC_TARGET_ID=32", "-DCOSMIC_TARGET_NAME=\"wasm32-wasi\"",
  "-DCOSMIC_CONFIGURATION_ID=1", "-DCOSMIC_CONFIGURATION_NAME=\"release\"",
  "-D_WASI_EMULATED_SIGNAL", "-D_WASI_EMULATED_PROCESS_CLOCKS", "-D_WASI_EMULATED_MMAN", "-D_WASI_EMULATED_GETPID",
  "-Dmalloc=cosmic_wasm_malloc", "-Dcalloc=cosmic_wasm_calloc", "-Drealloc=cosmic_wasm_realloc" },
  tells = {}, analyzed = {} }

--- Whether `file`, relative to the root, is one of the wasm core's own.
local function wasm_own(file: string): boolean
  return String.starts_with(file, "core/wasm/")
end

--- The compiler's command line for `file` under `variant`, `zig` the
--- program that runs it ([`compiler`]): a dump of its syntax tree, or with `analyze` a run of clang's static analyzer
--- whose every finding is an error, with the core's own warnings, its report written to `report`
--- (`/dev/null` in the command line a memo's key is made of, the same from run to run).
local function command(root: string, zig: string, file: string, cwd: string, asked: c.Variant, analyze?: boolean,
                       report?: string, warned?: boolean): {string}
  local variant = if wasm_own(file) then c.wasm else asked end
  local out: mut {string} = { zig, "cc", "-target", variant.target }
  if analyze == true then
    -- zig moves the report clang writes to the file `-o` names, which must be one it can write beside.
    for _, word in ipairs({ "-S", "--analyze", "-Xanalyzer", "-analyzer-werror", "-o", report or "/dev/null" }) do
      out[#out + 1] = word
    end
  else
    for _, word in ipairs({ "-E", "-o", "/dev/null", "-Xclang", "-ast-dump" }) do
      out[#out + 1] = word
    end
  end
  -- The core's warnings, as errors, for the analyzer and, with `warned`, every variant's dump: a dump that warns fails,
  -- so a warning only another target's branch of the code makes (a variable only the Linux branch reads) fails here, and
  -- not first in that target's CI leg.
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

--- The environment a compiler is given, and all of it: what [`bin/zig`],
--- [`bin/cosmic-bootstrap`], the bootstrap cosmic and [`internal/build/zig.tl`] read --
--- where the caches are, the overrides, and how to reach and trust a
--- download, and nothing else of an environment that changes with
--- every `cd`.
local passed <const> = {
  "PATH", "HOME", "XDG_CACHE_HOME", "TMPDIR",
  "COSMIC_ZIG", "COSMIC_ZIG_CACHE", "COSMIC_ZIG_GLOBAL_CACHE",
  "COSMIC_BOOTSTRAP", "COSMIC_BOOTSTRAP_ATTEMPTS", "COSMIC_BOOTSTRAP_VERIFY",
  "COSMIC_PORTABLE_CACHE",
  "SSL_CERT_FILE", "SSL_CERT_DIR", "CURL_CA_BUNDLE",
  "http_proxy", "https_proxy", "no_proxy", "all_proxy",
  "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "ALL_PROXY",
}

--- The environment `passed` names, as this process has it.
local function environment(): {string:string}
  local out: mut {string:string} = {}
  for _, name in ipairs(passed) do
    local value = Env.get(name)
    if value ~= nil then out[name] = value end
  end
  return out
end

--- Where a standalone run keeps the compiles it checked
--- ([`internal.build.standalone`]), which bin/zig's run of internal/build/zig.tl reads and
--- writes, as [`Fs.cache_dir`] vouches for it, or nil where it vouches for
--- none. Withheld, every compile runs internal/build/zig.tl checked afresh: about
--- 0.8 s on the release ci/cosmic-driver.pin names, so a check of a few
--- files under each variant took seconds more than its compiles.
local function standalone_compiles(variables: {string:string}): string?
  local dir, _ = Fs.cache_dir("standalone", { environment = variables })
  return dir
end

--- What the compilers a test starts are held to where nothing holds the
--- test itself ([`confine.unheld_test`]): `reads` to read and run, `writes`
--- and the test's own directories to change, beside the system's programs;
--- `env`, their environment; and no network. Nil where they are started
--- as they are: no test runs (`cosmic check`), a sandboxed worker holds them
--- with itself, or this host lacks what a policy needs (Landlock, user
--- namespaces, a /proc of its own, and a root caller's right to map another
--- user). internal/build/c/rules_test.tl skips where one ran so, naming
--- `nest`, which fails the run of a CI leg that promises it. A policy the host refuses for
--- anything else (root without CAP_SYS_ADMIN) fails the compile.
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

--- The bootstrap cosmic whose sha256 is `digest` (the pin's third line), where `variables` caches it
--- ([`bin/cosmic-bootstrap`]'s `cosmic-<sha256>`), fetched first where it is not cached yet (a cleared cache, a new
--- pin): a held compiler ([`compiler_policy`]), given the cache to read and no network, could not fetch it, and every check would fail
--- with the fetch's error. The fetch is bin/cosmic-bootstrap's own (`--raw-path`), run unheld with `variables`;
--- bin/cosmic has run it already wherever it started the check, so this is a run that did not. Returns its path, or nil
--- and why where it is not there after: where the script could not start (a test's sandbox that is not given it, or
--- the `sh` it runs on), why names the script and the start's error, not a fetch that never ran.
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
  local why = "the bootstrap cosmic ci/cosmic-driver.pin names is not cached" ..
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

--- What a compiler runs from, where [`bin/zig`] finds it by the pins: the
--- pinned zig's install, where `variables` locates it, the directory it is
--- installed in and the list of what outside the tree the compiler runs
--- from; and the sha256 of the bootstrap cosmic [`bin/cosmic-bootstrap`] runs
--- internal/build/zig.tl on (the pin's third line), which it runs from too once
--- [`c.bootstrap_cosmic`] has it, or nil where the pin names none. The cores
--- its launcher extracts are the check's own ([`c.own_caches`]). Nil and an
--- empty list where an override names a zig or a bootstrap cosmic the pins
--- do not.
---
--- Where [`bin/zig`] runs the compile (`compiler`), the host programs the
--- scripts run (`sh`, the `dirname`, `sed`, `wc`
--- and `tr` that `PATH` finds, and the launcher's `uname` and `stat`)
--- come only from the sandbox: the system's paths, the tree's and the
--- test's own. A test's sandboxed worker is given the system's paths only
--- where its module declares `system`, and its key holds what is
--- installed there by the package database and the system the host says
--- it is ([`declared_key.system_identity`]), not a walk of them: a tool
--- replaced outside the package manager moves no key unless the host
--- names it in COSMIC_SYSTEM_ID. A compiler confined in an
--- unsandboxed worker is given them as every confined process is. A
--- `PATH` directory outside those is not there for it.
local function toolchain(root: string, variables: {string:string}, direct: boolean):
    string?, mut {string}, string?
  -- A compile that starts the pinned zig itself runs no bootstrap cosmic,
  -- so one named in its place changes nothing of it.
  for _, name in ipairs(if direct then { "COSMIC_ZIG" } else { "COSMIC_ZIG", "COSMIC_BOOTSTRAP" } end) do
    local value = variables[name]
    if value ~= nil and value ~= "" then return nil, {}, nil end
  end
  local pin, _ = Fs.read(root .. "/ci/cosmic-driver.pin")
  local cache, _ = Fs.cache_dir("zig", { environment = variables, make = false })
  if cache == nil then return nil, {}, nil end
  local install, _ = Zig.pinned_install(root, cache)
  if install == nil then return nil, {}, nil end
  local digest = (pin or ""):match("^[^\n]*\n[^\n]*\n(%x+)")
  return install.path, { install.path }, digest
end

--- The program a compile starts, and whether it is zig itself: the zig
--- COSMIC_ZIG names in `variables`, else the pinned zig where `variables`
--- locates its install and it is there. A compile then starts no script,
--- no bootstrap cosmic and no program of the host's: the `sh`, `sed`,
--- `dirname`, `sha256sum` and the rest that [`bin/zig`], the script it
--- hands to and a launcher start before zig do not run. Where the pinned
--- zig is not installed yet it is [`bin/zig`], which fetches it.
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

--- What a test's worker would start for zig in a check ([`compiler`]), as the runner evaluates the requirement
--- `pinned_zig` ([`internal.build.host_requires`]): the text a verdict key holds of it, or nil and why a worker cannot start it.
--- That is a COSMIC_ZIG `variables` names, which a sandboxed worker (`sandboxed`) sees only under the zig cache its
--- policy grants, else the pinned zig installed there. Where neither, a check would start [`bin/zig`], which a
--- sandboxed worker cannot start (no `sh`, no bin/cosmic-bootstrap) and an offline one cannot let fetch.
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

--- `env`, a compiler's environment, with every cache it writes in `deps`, the check's own directory, which its
--- confinement lets it write. zig's: `-E` keeps nothing a later compile finds there, and a cache shared with every build
--- is no path to give a confined compiler. And the cores the bootstrap cosmic's launcher extracts (COSMIC_PORTABLE_CACHE),
--- as a sandboxed worker is given cores of its own (internal/build/test_sandbox.tl's `own_cores`): the host's, which a compiler
--- confined in an unsandboxed worker could only read, fail every such check where they hold no core for the bootstrap
--- cosmic yet (a fresh or cleared cache, a new pin: the launcher cannot create its staging entry), and a core another
--- program extracted there would be run in its place. A check that compiles extracts the core afresh, a copy and a hash
--- of it; one the memo settles starts no launcher.
function c.own_caches(env: {string:string}, deps: string): {string:string}
  local out: mut {string:string} = {}
  for name, value in pairs(env) do
    out[name] = value
  end
  out["COSMIC_ZIG_CACHE"] = deps .. "/zig-project"
  out["COSMIC_ZIG_GLOBAL_CACHE"] = deps .. "/zig-global"
  -- What zig itself reads, as [`bin/zig`] names them to it
  -- ([`Zig.passthrough_environment`]), for a compile that starts zig
  -- without it ([`compiler`]).
  out["ZIG_LOCAL_CACHE_DIR"] = deps .. "/zig-project"
  out["ZIG_GLOBAL_CACHE_DIR"] = deps .. "/zig-global"
  out["COSMIC_PORTABLE_CACHE"] = deps .. "/cores"
  return out
end

--- Every C file under `dir`, `.c` and `.h`, relative to it and sorted:
--- what a walk for links finds of cosmic's own C ([`link_files.checked`]).
function c.sources(dir: string): {string}?, string
  local files, trouble = link_files.walk(dir)
  if files == nil then return nil, trouble end
  local out: mut {string} = {}
  for _, file in ipairs(files) do
    if link_files.checked(file, true) == "c" then out[#out + 1] = file end
  end
  return out, ""
end

--- What the binding headers under `root` (core/syscalls.h and
--- core/process.h) declare each binding returns; a header that is not
--- there declares nothing.
local function declared_in(root: string): {string: rules.Declared}
  local out: mut {string: rules.Declared} = {}
  for _, derivation in ipairs(gen_syscalls.targets) do
    local header, _ = Fs.read(root .. "/" .. derivation.target.header)
    local found: gen_syscalls.Declarations? = nil -- declared: member_missing
    if header ~= nil then
      local read, _ = gen_syscalls.read(header)
      found = read
    end
    for _, call in ipairs((found ~= nil and found.calls) or {}) do -- checked: literal_needs_type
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

--- What a memo keeps of a compile's outcome: the findings, and what the unit defines and refers to.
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

--- Field `i` of a row a memo kept.
local function field(fields: {string}, i: integer): string
  return fields[i] or ""
end

--- The findings and unit of `file` that `text` encodes ([`encoded`]), or nil where it does not read.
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

--- What `declared` says as text, in an order that does not change: a part of what a compile's outcome is made of.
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

--- What checking `file` came to, and what it defines and refers to.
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

--- What the memo keeps of a run the analyzer passed: a run that found something is run again, so it says so again.
local analyzed_clean <const> = "analyzed 1"

--- The modules that decide what a kept pass of the analyzer means: this one, which writes clang's command line and reads
--- its report ([`analysis`]), and [`internal.build.c.inputs`], which writes down all that clang reads. A pass is clang's own
--- word on that text, so an edit to a module they load leaves it standing: such an edit can only change what the
--- key says ([`check_memo.own_salt`]). The exception is a fault in what starts clang that has it read another file than
--- its words name (a wrong working directory): where one was there and is mended, raise the salt's version.
local analysis_code <const>: {string} = { "internal.build.c", "internal.build.c.inputs" }

--- The files that must be as they were where main's checks ran for its passes of the analyzer to stand here
--- ([`internal.build.landed`]), beside what each run read: `analysis_code`, what chooses the files analyzed, and the compiler.
local analysis_files <const>: {string} = {
  "internal/build/c/init.tl", "internal/build/c/inputs.tl", "internal/build/fix/init.tl", "bin/zig.pin",
}

--- What the memo keeps of a tree whose every file passed where main's checks ran ([`internal.build.landed`]), under the
--- keys of all its dumps: that they pass, and nothing of what each defines and refers to.
local landed_clean <const> = "landed 1"

--- Whether `report`, a property list clang's analyzer wrote, says that it found nothing.
function c.reports_nothing(report: string): boolean
  return report:find("<key>diagnostics</key>%s*<array>%s*</array>") ~= nil and report:find("</plist>%s*$") ~= nil
end

--- What a run of the analyzer over `file` under `variant` came to: a finding for each warning it reports (every one fails, as
--- `-analyzer-werror` and `-Werror` make it), or, where clang failed and named no line, why. It passes only where the
--- report clang wrote to the file `report` says it found nothing, as well as its exit: a kept pass outlives changes to
--- what starts a program and reads its exit.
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

--- Whether `files` are every C file under `cwd` that compiles on its
--- own: only then is what refers to a function across files all known.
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

--- Element `position` of `list`, a position the caller's own loop or count keeps within it.
local function nth<T>(list: {T}, position: integer): T
  return (must(list[position], "a position is within the list"))
end

--- The value kept under `key` in `map`, a key this file set before it reads it.
local function held_in<K is Key, V>(map: {K: V}, key: K): V
  return (must(map[key], "the key was set before it is read"))
end

--- Sorts `jobs`, whose files `path` names, by the size of the file, largest first: a run of the analyzer takes longer
--- over a larger file, and one of the longest started last would run on alone.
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

--- Whether the text of `file` (a path relative to `cwd`), or that of a header of the tree it
--- includes, names one of `tells`: whether its tree can differ under a variant with those from the first's. A header is found as the compiler finds one of the
--- tree's own, beside the including file or in core/; one it cannot read is
--- taken to differ. `memo` keeps the result for each path.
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

--- Settles in `results` the compiles of `jobs` left to run (those with a key in `keys`) that passed where main's checks ran
--- ([`internal.build.landed`]), as [`c.check`] says, keeping each in `store`; `reads` is what each compile could read.
--- `every` holds the keys of the dumps of the whole tree; nil where the run is not over it, or a dump has no key, and
--- then no dump is settled. `passed_keys` holds the key each run of the analyzer is kept under when it is taken from main:
--- one of this check's whole code and its core, as a dump's, since it is no verdict clang gave here, and a run that
--- checks as CI does must not find it.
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
  -- A dump is judged by the rules and what they load; what every file is held to beside its own reads is the core's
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

--- Checks every one of `files`, paths relative to `cwd` (by default
--- `root`, cosmic's own tree), a few compilers at a time. The outcomes
--- come back in the order of `files`. A header two of them include is
--- checked with each, and what is found in it is reported once. When
--- `files` are every C file under `cwd`, a function no file but its own
--- refers to under any variant ("single-file") is found too, with the file defining it,
--- as long as every one of them could be read. `limit` is the most bytes
--- of one file's syntax tree that are read, by default `dump_limit`; a
--- file whose tree is larger is refused rather than half checked. With `store`, a database for [`internal.build.check_memo`],
--- a compile whose inputs have not changed ([`internal.build.c.inputs`]) is not run again: what the checks made of its tree is
--- read from the memo, and one that is made is kept there. A run over every C file drops the rows it did not use.
--- Each file `analyze` names is also run through clang's static analyzer, under the first variant and each other whose
--- branches it holds (the variant's `analyzed`), with the core's own warnings, and what it reports joins the file's findings (rule `analyzer`); the memo keeps a run that found nothing.
--- With `warned`, every dump is made under the core's warnings as errors too (`cosmic fix` in cosmic's own tree): a file
--- that warns under a variant fails, naming it, so a warning only another target's branch makes is met locally.
---
--- `landed`, asked only where a compile is left to run, gives what main's checks passed: a file whose compile reads what
--- it read there passes the analyzer, which is not run; and where that is so of every file of the tree, none is compiled,
--- since a rule reads no file but these ("single-file" reads what they all refer to). One changed file has each file
--- dumped again, since that rule asks them all, but only the changed ones analyzed.
function c.check(root: string, files: {string}, cwd?: string, limit?: integer, store?: Sqlite.Handle,
                 analyze?: {string: boolean}, warned?: boolean, landed?: function(): landed_base.Base?): {c.Outcome}
  cwd = cwd or root
  local declared = declared_in(root)
  local outcomes: mut {c.Outcome} = {}
  local units: mut {integer: rules.Unit} = {}
  local which: mut {Child.Handle: integer} = {}
  -- One compile per file under the first variant, and one per file under
  -- each of the others the file's tree can differ in.
  local jobs: mut {c.Job} = {}
  local ran: mut {integer: {integer}} = {}
  local memo: mut {integer: {string: boolean}} = {}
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
      if not wasm_own(file) and sensitive(root, cwd, file, nth(c.variants, v).tells, held_in(memo, v)) then -- checked: view_as_mut
        local used = held_in(ran, i)
        used[#used + 1] = v -- checked: view_written
        jobs[#jobs + 1] = { file = i, variant = v }
      end
    end
  end
  -- The analyzer again for each target whose own branches the file, or a header of the tree it includes, holds.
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
  -- The key each compile's outcome is kept under, for those whose inputs can be known and that the memo lacks; those it
  -- holds are settled here.
  local keys: mut {integer: string} = {}
  local passed_keys: mut {integer: string} = {}
  -- The files each compile that has a key could read, and the key of every dump but one that has none (`unkeyed`).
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
      "internal/build/check_memo.tl", "internal/build/gen_syscalls.tl", "internal/build/plural.tl" }, "c 2")
    -- Run from the root, the compiler is given only names under it, so what it makes of a file is the same in a checkout
    -- at any path, and the checkouts of a host share it.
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
    -- What a copy starts ends with the copy, which can be ended for running too long. Where no policy holds it, that is
    -- zig alone: the clang it started is left with no reader for its dump.
    local function start(j: integer, in_copy: boolean): (Child.Handle) | (nil, Failure)
      local job = nth(jobs, j)
      return Child.start(
        command(root, zig, nth(files, job.file), cwd, nth(c.variants, job.variant), job.analyze,
          report_of(j), warned), { timeout_ns = Child.FOREVER,
            cwd = cwd, env = if policy == nil then env else nil end, policy = policy, stdout = "capture", stderr = "capture",
            capture_limit = limit or dump_limit, ends_with_parent = in_copy,
          })
    end
    -- Keeps what the rules made of the tree of job `j`, for the memo too.
    local function settle(j: integer, findings: mut {rules.Finding}, unit: rules.Unit, text: string)
      results[j] = { file = unit.file, findings = findings }
      units[j] = unit
      local key = keys[j]
      if store ~= nil and key ~= nil then check_memo.put(store, "c", key, text) end
    end
    -- Reading a dump takes as long as clang takes to make it, so one process that reads them all keeps the other
    -- processors waiting: copies of this one each make and read a share. A dump that a copy did not settle, for want of
    -- memory for copies or because clang refused the file, is made below, where its trouble is told.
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
            trouble = "clang gave no answer in " .. plural.count(limit_s, "second")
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
    -- The bootstrap cosmic, fetched now where it is not cached, and only
    -- where a compile the memo did not settle is left to run: a compile
    -- that cannot run is told why, and a settled one keeps its outcome.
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
      -- One try: where a fetch fails here, a person runs bin/cosmic, which tries again.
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
    -- What the compiler is given beside what it runs from: the tree's
    -- pieces of the toolchain, the include directories, and each file's
    -- own directory, where a header beside it is found.
    local reads: mut {string} = {}
    local seen: mut {string: boolean} = {}
    local function give(path: string)
      if seen[path] ~= true then
        seen[path] = true
        reads[#reads + 1] = path
      end
    end
    -- The scripts and pins only where [`bin/zig`] runs the compile.
    if not direct then
      for _, path in ipairs({ "bin/zig", "bin/cosmic-bootstrap", "bin/zig.pin", "internal/build/zig.tl",
          "ci/cosmic-driver.pin", "ci/bootstrap-files.txt" }) do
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
    -- Only a run over every file may say which rows are no longer wanted.
    local partial = not (is_whole and compiled)
    check_memo.finish(store, "analysis", partial, true)
    check_memo.finish(store, "c", partial)
  end
  if not compiled then error(trouble, 0) end
  -- A file's outcome is the first variant's, with the findings of the
  -- others added; a variant that could not be read fails the file, named
  -- when it is not the first.
  -- The unit made of each file under each variant it was read under, by that variant.
  local by_variant: mut {integer: mut {integer: rules.Unit}} = {}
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
  -- The analyzer's findings join the file's; a run that could not be read fails the file, as a dump that could not does.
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
          -- One found under two targets is said once, naming both.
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
    -- A file that could not be read refers to what is not known: its
    -- own trouble is the finding, rather than guesses about the rest.
    local known = true
    for i = 1, #files do
      for _, v in ipairs(held_in(ran, i)) do
        if held_in(by_variant, i)[v] == nil then known = false end
      end
    end
    -- Every file's unit under each variant. A file not dumped under one has the same tree there as under the first.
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

--- `source`, a C file, in the layout [`internal.build.c.layout`] holds; or nil and
--- why, when laying it out would change more than whitespace.
function c.laid_out(source: string): string?, string
  return layout.rendered(source)
end

return c
