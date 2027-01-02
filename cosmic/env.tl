--- The process environment: the variables a process starts with and passes to its children. Also provides
--- [`Env.chunk`], the globals table for a Lua chunk run by `load`.

local Failure = require("cosmic.failure")
local sys = require("cosmic.sys")

local record Env
  --- The variables the tree itself reads, which [`Env.read`] takes by
  --- name so that a misspelt one is a checker error.
  enum Name
    --- "0" refuses a stale tool where it would boot.
    "COSMIC_AUTO_BOOT"
    --- "1" prevents a boot from writing a tool when the tree has any refused file, including tests, as CI does.
    "COSMIC_BOOT_WHOLE"
    --- File paths, one per line, named by a `cosmic fix` that started a boot. The boot rewrites any of them that are
    --- refused.
    "COSMIC_BOOT_MENDS"
    --- "0" leaves tests uncompiled during a boot. The `cosmic test` invocation on named files that started the boot
    --- compiles only the tests it runs.
    "COSMIC_BOOT_TESTS"
    --- The path of the session file a replaced `cosmic lsp` hands its successor.
    "COSMIC_LSP_HANDOFF"
    --- The process id of a replaced listening `cosmic lsp` whose place the successor takes, and the files that
    --- triggered the replacement.
    "COSMIC_LSP_LISTENER"
    --- The HOME that a `cosmic machine` with a disk was started with. Its programs have another HOME, on the disk, where only
    --- programs of cosmic find files. The machine sets this.
    "COSMIC_HOST_HOME"
    --- "0" turns the build's caches off.
    "COSMIC_BUILD_CACHE"
    --- Moves the build directory.
    "COSMIC_BUILD_HOME"
    --- "bytes" names the core in a check memo's salts by its bytes, as CI does, not by its declarations.
    "COSMIC_CORE_SALT"
    --- "true" on GitHub Actions, where a check memo's salts name the core by its bytes.
    "GITHUB_ACTIONS"
    --- Names the zig to run, over the pinned one.
    "COSMIC_ZIG"
    --- Where zig keeps its project cache.
    "COSMIC_ZIG_CACHE"
    --- The directory CI restored the project cache under.
    "COSMIC_ZIG_CACHE_SEED"
    --- Where zig keeps its global cache.
    "COSMIC_ZIG_GLOBAL_CACHE"
    --- The tree root, outright.
    "COSMIC_TREE"
    --- The count of boots.
    "COSMIC_WEB_BOOT"
    --- "1" is development mode.
    "COSMIC_WEB_DEV"
    --- The file that a program keeps its measures in.
    "COSMIC_MEASURE"
    --- The file with programs that `cosmic compile --pack` compiled.
    "COSMIC_COMPILED"
    --- The roots clients trust by default.
    "COSMIC_CA_ROOTS"
    --- The lock's path, handed to a child that would take it.
    "COSMIC_REBUILD_LOCK_HANDED"
    --- "0" makes the tool compute the identities its stamps hold instead of reading any stamps.
    "COSMIC_STAMPS"
    --- "1" runs every test.
    "COSMIC_TEST_ALL"
    --- "0" stands no test that runs the program on the modules it read, only says how many would have stood.
    --- Any other value has a run that a test starts keep what its tests read, and so stand on it later, which it
    --- does not of itself until some is kept.
    "COSMIC_TEST_OBSERVED"
    --- "1" starts no test after the first failure.
    "COSMIC_TEST_BAIL"
    --- Seconds from a run's start after which it starts no test (`--deadline`).
    "COSMIC_TEST_DEADLINE"
    --- "1" shows where the checker's conclusion from a test is false.
    "COSMIC_TEST_CHECK_TYPES"
    --- For a test of the runner alone: stands in for the compiler's identity.
    "COSMIC_TEST_COMPILER_SALT"
    --- For a test of the runner alone: stands in for a processor of other features.
    "COSMIC_TEST_CPU_SALT"
    --- For a test of the runner alone: "1" checks that a test entering processor-selected code declares
    --- `cpu_features`, even outside cosmic's own tree.
    "COSMIC_TEST_DISPATCH_CHECK"
    --- For a test of the runner alone: stands in for the harness epoch.
    "COSMIC_TEST_HARNESS_EPOCH"
    --- For a test of the runner alone: salts the harness's digest.
    "COSMIC_TEST_HARNESS_SALT"
    --- The module a held run was handed.
    "COSMIC_TEST_HELD"
    --- How the run that started this one keyed the program it runs, so this run need not read it again.
    "COSMIC_TEST_LAUNCHER"
    --- The CI leg's name.
    "COSMIC_TEST_LEG"
    --- "1" uses no shared verdict. "unsandboxed" uses none when no worker is sandboxed.
    "COSMIC_TEST_NO_SHARED"
    --- "0" leaves the tests that need the checked core not applicable, and builds no such core for them.
    "COSMIC_TEST_ON_CHECKED"
    --- For a test of the runner, and CI's run of changed tests as macOS runs
    --- them: "other" stands in for another platform.
    "COSMIC_TEST_PLATFORM"
    --- For a test of the runner alone: "2-3" has the second and third starts of a worker refused for memory.
    "COSMIC_TEST_REFUSED_STARTS"
    --- The requirements the CI leg promises.
    "COSMIC_TEST_PROMISES"
    --- "0" runs workers unsandboxed, "1" requires a sandbox.
    "COSMIC_TEST_SANDBOX"
    --- For a test of the runner alone: "1" fails each copy that writes closure stores.
    "COSMIC_TEST_STORE_COPIES_FAIL"
    --- For a test of the runner alone: salts the store key.
    "COSMIC_TEST_STORE_SALT"
    --- The seconds a test may run.
    "COSMIC_TEST_TIMEOUT"
    --- A whole number: how many times slower this host runs a test than the tree's reference host. Each test's
    --- deadline is multiplied by this number.
    "COSMIC_TEST_SLOWDOWN"
    --- Where a run writes the lines each test reached in the module COSMIC_TEST_REACHED_FILE names, by its file.
    --- `cosmic test --mutate` sets both for the runs it starts.
    "COSMIC_TEST_REACHED"
    "COSMIC_TEST_REACHED_FILE"
    --- Where a share of the whole suite writes the C functions its tests did not enter.
    "COSMIC_TEST_UNENTERED"
    --- The shared verdict cache.
    "COSMIC_VERDICT_CACHE"
    --- `<property>:<case>`, the one input to check.
    "FUZZ_CASE"
    --- The inputs a fuzz property draws (64 by default).
    "FUZZ_ITERS"
    --- The seconds a fuzz property may draw inputs for.
    "FUZZ_SECONDS"
    --- A directory removed when the test ends (a test worker's own tmpfs). A fuzz report for an input kept under it
    --- shows the input instead.
    "FUZZ_DIR_GOES"
    --- "1" makes an unheld sandbox a failure.
    "COSMIC_CI_REQUIRE_SANDBOX"
    --- The user's home directory.
    "HOME"
    --- Where programs are found.
    "PATH"
    --- Where temporary files go.
    "TMPDIR"
    --- The time zone.
    "TZ"
  end
end

--- Returns the value of `name`, or nil if it is not set (the os.getenv operation, C's `getenv`). Reads any name: use
--- this for your own variables, while the tree reads its own through [`Env.read`]. Put a default at the call:
--- `Env.get("PORT") or "8080"`.
function Env.get(name: string): string?
  return sys.getenv(name)
end

--- Returns a variable the tree reads, or nil if it is not set. A name not in [`Env.Name`] is a checker error.
function Env.read(name: Env.Name): string?
  return sys.getenv(name)
end

--- Sets this process's variable `name` to `value`, or unsets it when `value` is nil (C's `setenv` and `unsetenv`). A
--- child started later without its own environment inherits the change, and [`Env.get`] reads it. Fails with EINVAL
--- if `name` is empty or holds "=".
function Env.set(name: string, value?: string): (true) | (nil, Failure)
  local ok, _, number = sys.setenv(name, value)
  if not ok then return nil, Failure.system(number, name) end
  return true
end

--- Moves this process's variable `name` out of its initial memory, where Linux's /proc/<pid>/environ and macOS's
--- KERN_PROCARGS2 expose it to any unsandboxed process of the same user. Sets `name` again to the same value with
--- [`Env.set`] and overwrites the old bytes. [`Env.get`] and children that inherit the environment still see the
--- value. Returns true if `name` was set, or false if not. A variable already set by [`Env.set`] or C is already gone
--- from that memory. Raises if `name` is empty or holds "=".
function Env.hide(name: string): boolean
  if name == "" or name:find("=", 1, true) ~= nil then
    error("env: variable name cannot be empty or contain \"=\": " .. name, 2)
  end
  local value = sys.getenv(name)
  if value == nil then return false end
  local _ = assert(Env.set(name, value))
  return true
end

--- Runs `f` with this process's variable `name` set to `value`, or unset when `value` is nil, then restores its
--- previous value. If `f` raises, restores `name` and raises the same error again. Tests use this to set a variable
--- for one call. Fails as [`Env.set`] does, before `f` runs.
function Env.with(name: string, value: string?, f: function()): (true) | (nil, Failure)
  local before = sys.getenv(name)
  local set, why = Env.set(name, value)
  if not set then return nil, why end
  local ran, raised = pcall(f)
  local restored, restore_why = Env.set(name, before)
  if not ran then error(raised, 0) end
  if not restored then return nil, restore_why end
  return true
end

--- Returns a copy of all variables in this process. You can change the returned table (for example, to build a
--- child's environment) without changing the process's environment.
function Env.all(): mut {string:string}
  local copy: mut {string:string} = {}
  for name, value in pairs(sys.environ()) do
    copy[name] = value
  end
  return copy
end

--- Puts `value` into `env`. [`Env.chunk`] stores each value through this parameter declared `any`, the one way the
--- checker lets a value of a type be stored as `any`.
local function put(env: mut {string: any}, name: string, value: any)
  env[name] = value
end

--- Returns a new environment table for a Lua chunk run by `load`. The table holds `values` as the chunk's globals and
--- receives any globals the chunk defines. `load` takes only this type, because a table of one value type
--- (`{string: integer}`) would hold whatever the chunk assigns. The returned table is a shallow copy of `values`
--- without its metatable, leaving `values` unchanged. Pass a `{string: any}` when `values` holds several types.
---
---   local chunk = load("x = answer + 2", "=example", "t", Env.chunk({ answer = 40 }))
function Env.chunk<V>(values: {string: V}): mut {string: any}
  local env: mut {string: any} = {}
  for name, value in pairs(values) do
    put(env, name, value)
  end
  return env
end

return Env
