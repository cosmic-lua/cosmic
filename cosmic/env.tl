--- The process's environment: the variables a process is started with and hands its children. And [`Env.chunk`],
--- the environment of a chunk of Lua text that `load` runs: the table of its globals.

local Failure = require("cosmic.failure")
local sys = require("cosmic.sys")

local record Env
  --- The variables the tree itself reads, which [`Env.read`] takes by
  --- name so that a misspelt one is a checker error.
  enum Name
    --- "0" refuses a stale tool where it would boot.
    "COSMIC_AUTO_BOOT"
    --- "1" has a boot write no tool from a tree with any refused file, a test's among them, as CI does.
    "COSMIC_BOOT_WHOLE"
    --- The files a `cosmic fix` that started a boot names, a line each, whose refused ones the boot rewrites.
    "COSMIC_BOOT_MENDS"
    --- The path of the session file a replaced `cosmic lsp` hands its successor.
    "COSMIC_LSP_HANDOFF"
    --- The process id of a `cosmic lsp` that listened and was replaced, whose place its successor takes, and the files it
    --- was replaced for.
    "COSMIC_LSP_LISTENER"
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
    --- The roots clients trust by default.
    "COSMIC_CA_ROOTS"
    --- The lock's path, handed to a child that would take it.
    "COSMIC_REBUILD_LOCK_HANDED"
    --- "0" has the tool work out the identities its stamps hold, reading none.
    "COSMIC_STAMPS"
    --- "1" runs every test.
    "COSMIC_TEST_ALL"
    --- "0" stands no test that runs the program on the modules it read, only says how many would have stood.
    --- Any other value has a run that a test starts keep what its tests read, and so stand on it later, which it
    --- does not of itself until some is kept.
    "COSMIC_TEST_OBSERVED"
    --- "1" starts no test after the first failure.
    "COSMIC_TEST_BAIL"
    --- "0" has a bench run keep no round in the results store: `--against` sets it for the children it times.
    "COSMIC_TEST_BENCH_KEEP"
    --- Seconds from a run's start after which it starts no test (`--deadline`).
    "COSMIC_TEST_DEADLINE"
    --- "1" shows where the checker's conclusion from a test is false.
    "COSMIC_TEST_CHECK_TYPES"
    --- For a test of the runner alone: stands in for the compiler's identity.
    "COSMIC_TEST_COMPILER_SALT"
    --- For a test of the runner alone: stands in for a processor of other features.
    "COSMIC_TEST_CPU_SALT"
    --- For a test of the runner alone: "1" holds a project that is not cosmic's own tree to the check
    --- that a test entering processor-selected code declares `cpu_features`.
    "COSMIC_TEST_DISPATCH_CHECK"
    --- "1" accepts verdicts from a host with another kernel.
    "COSMIC_TEST_FOREIGN_KERNEL"
    --- For a test of the runner alone: stands in for the harness epoch.
    "COSMIC_TEST_HARNESS_EPOCH"
    --- For a test of the runner alone: salts the harness's digest.
    "COSMIC_TEST_HARNESS_SALT"
    --- The module a held run was handed.
    "COSMIC_TEST_HELD"
    --- For a test of the runner alone: stands in for an edit to a checked run's hooks.
    "COSMIC_TEST_HOOKS_SALT"
    --- How the run that started this one keyed the program it runs, so this run need not read it again.
    "COSMIC_TEST_LAUNCHER"
    --- The CI leg's name.
    "COSMIC_TEST_LEG"
    --- "1" stands on no shared verdict, "unsandboxed" on none where no worker is sandboxed.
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
    --- For a test of the runner alone: the core the store is keyed to.
    "COSMIC_TEST_STORE_RUNTIME"
    --- For a test of the runner alone: salts the store key.
    "COSMIC_TEST_STORE_SALT"
    --- The seconds a test may run.
    "COSMIC_TEST_TIMEOUT"
    --- How many times slower than the tree's reference host this host runs a test, a whole number: each test's
    --- deadline is that many times its seconds.
    "COSMIC_TEST_SLOWDOWN"
    --- Where a run writes which lines of the module COSMIC_TEST_REACHED_FILE names, by its file, each test reached:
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
    --- A directory that goes when the test ends (a test worker's own tmpfs): a fuzz report of an input kept under it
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

-- TODO: type the table of [`Env.all`] by [`Env.Name`] once a child's environment is built from declared
-- names; its keys are any variable a child is handed, so its literal key reads stay strings.

--- One variable, or nil when it is not set; this is the os.getenv
--- operation, C's `getenv`. Any name is read: a program of its own
--- reads its own variables here, and the tree reads its own through
--- [`Env.read`]. A default goes at the call: `Env.get("PORT") or "8080"`.
function Env.get(name: string): string?
  return sys.getenv(name)
end

--- One variable the tree reads, or nil when it is not set. A name not
--- in [`Env.Name`] is a checker error.
function Env.read(name: Env.Name): string?
  return sys.getenv(name)
end

--- Sets the variable `name` of this process to `value`, or unsets it
--- where `value` is nil; C's `setenv` and `unsetenv`. A child started
--- after with no environment of its own is handed it, and [`Env.get`]
--- reads it. A name that is empty or holds "=" fails, EINVAL.
function Env.set(name: string, value?: string): (true) | (nil, Failure)
  local ok, _, number = sys.setenv(name, value)
  if not ok then return nil, Failure.system(number, name) end
  return true
end

--- Moves the value of the variable `name` of this process out of the
--- memory it started with, where Linux's /proc/<pid>/environ and macOS's
--- KERN_PROCARGS2 show it to another process (any process of its user
--- that no sandbox holds): it is set again to the same
--- value ([`Env.set`]), whose old bytes are written over. [`Env.get`] and
--- a child handed the environment still see it. True where it was set,
--- false where not. One set before, by [`Env.set`] or C, is gone from
--- that memory already. Raises for a name that is empty or holds "=".
function Env.hide(name: string): boolean
  if name == "" or name:find("=", 1, true) ~= nil then
    error("env: a name that is empty or holds \"=\" names no variable: " .. name, 2)
  end
  local value = sys.getenv(name)
  if value == nil then return false end
  local _ = assert(Env.set(name, value))
  return true
end

--- Runs `f` with the variable `name` of this process set to `value`, or
--- unset where `value` is nil, and puts back what it was after, though
--- `f` raises; what `f` raised is raised again. A test sets a variable
--- for one call this way. Fails as [`Env.set`] does, before `f` runs.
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

--- Every variable the process has, in a table of the caller's own: it may be changed (a child's environment is built that
--- way) without changing the process's.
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

--- The environment of a chunk of Lua text that `load` runs: a new table holding `values`, which the chunk reads as its
--- globals and assigns the globals it defines into. `load` takes this type alone, since a table of one value type
--- (`{string: integer}`) would hold whatever the chunk assigns. The new table is a shallow copy of `values`, without
--- its metatable, and `values` is not changed. A table of values of several types is given as a `{string: any}`.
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
