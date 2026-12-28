--- To write a test, put top-level `local function test_*` functions in a `<name>_test.tl` file ([`cosmic.layout`]).
--- Use this module's `policy` function to tell `cosmic test` what a test module's tests are held to and what they
--- read beyond their default inputs:
---
---     local Test = require("cosmic.test")
---     Test.policy {
---       grants = { { path = "testdata/", letters = "r" } },
---       env = { "PATH" },
---     }
---
--- A test's default inputs are:
---
--- - its module's import closure as source files
--- - every fuzz corpus (`testdata/fuzz/`), when that closure includes the fuzz module
--- - the variables `cosmic test` pins
---
--- The test module must declare anything else its tests read.
---
--- A test's verdict is keyed by its declarations and stands until one of those inputs changes. Where `cosmic test`
--- sandboxes its workers (Linux), a test receives only what it declares, so an undeclared read fails. Where it cannot
--- sandbox (macOS or COSMIC_TEST_SANDBOX=0), the run trusts the declaration. An undeclared read succeeds there, but
--- changing that input does not change the key, leaving the verdict stale. Declare every read anyway so sandboxed
--- runs pass. When a sandboxed test fails to start or read an excluded absolute path (such as /bin/sh for a test that
--- does not grant it), the failure notes what to declare beneath the test's own error. A test that starts a host
--- program grants it by its absolute path.
---
--- The import closure contains every module passed as a literal name to `require` or `pcall(require, "<name>")`,
--- recursively. Computed module names fail at compile time. Under `cosmic test`, a dynamic `require` of any other
--- tree module that bypasses the compile check (such as `require` held in a variable) fails and names the module.
--- Require it by its literal name instead. Built-in core modules, which have no file in the tree, load normally.
---
--- The build reads the policy from source without running the module, so the call must have one shape: a single
--- top-level statement in a test or example module, called on the `local` bound to `require("cosmic.test")`, with one
--- literal table (`Test.policy { ... }` or `Test.policy({ ... })`). Anything else fails the build and names its line,
--- including a computed value, a call inside a function, or `policy` passed under another name. When the module runs
--- under `cosmic test`, the argument passed to `policy` must match what the build read, or the module fails to load.
--- `policy` runs at most once per process across all modules, so a test module cannot require another test module
--- that calls `policy`. Write every string plainly without escapes or long brackets, because the build reads it
--- literally.
---
--- A policy uses the fields of [`cosmic.sandbox`]'s [`Policy`] (see [`Test.policy`]). The harness translates it into
--- [`Needs`], which sandboxes the test and keys its verdict.
---
--- If the host cannot provide the sandbox a test needs, call `skip` to end the test. The run counts it as skipped
--- rather than passed. Declare host requirements for the whole module with `requires` in the policy.
---
--- A test of code that waits (a timeout, a retry, a timer) holds the clock with
--- `cosmic.clock.testing`: it then does not wait, and reads the exact time that passed.

-- The core's own `trace`, which cosmic.errors wraps. Using cosmic.errors directly would bring cosmic.sqlite and
-- cosmic.store into every worker (internal/build/harness_epoch.tl's `library`).
local errors = require("internal.cosmic.errors")
-- The policy's terms, shared with the build's policy reader. This is a leaf module.
local TestPolicy = require("internal.cosmic.test_policy")
-- Used by `cosmic` and `environment`. Every worker loads these already, and internal/build/harness_epoch.tl's
-- `library` lists each.
local Failure = require("cosmic.failure")
local Proc = require("cosmic.proc")
local sys = require("cosmic.sys")
local type Child = require("cosmic.child")
local type Stream = require("cosmic.stream")

local record Test
  --- Extra inputs that a module's tests read beyond the defaults. [`Test.needs_of`] builds this record from the
  --- module's [`Test.policy`] for the harness. Every field is optional.
  record Needs
    --- Paths of the tree, relative to its root, each a file or a
    --- directory and everything beneath it.
    mut reads?: mut {string}
    --- Paths in `reads` that the tests may run, including files beneath any directory listed here. A sandboxed worker
    --- can run only these paths in the tree. Every entry is also in `reads`.
    mut runs?: mut {string}
    --- Absolute paths outside the tree. Each entry is a host file, or /proc or a path beneath /proc (which every
    --- worker already has and cannot key by contents). Other directories are refused. A path ending in "/" fails the
    --- build and names its line. A path that is a directory on the host fails each test of the module and names the
    --- path. A path in or above the tree also fails each test. Declare the files the tests read. The tests may start
    --- any program listed here. A program gets what it needs to start: a dynamic program's loader and shared
    --- libraries, or a script's interpreter, each keyed by its contents. List anything the program opens by name once
    --- it runs (a name service, a locale, another program) here too, or declare `system`.
    mut host?: mut {string}
    --- Environment variables beyond the pinned ones.
    mut env?: mut {string}
    --- Loopback addresses the tests reach, each a dotted quad in 127/8 (`127.a.b.c`) as a request names it. A
    --- sandboxed worker runs offline with its own loopback for these addresses and is keyed like any other. No test
    --- reaches another host, because no key can capture what an external host replies. A test that needs a service
    --- starts its own on 127.0.0.1. The build refuses any other name or address before the module runs and cites this
    --- rule. That includes `::1` and `localhost` (whose resolution depends on how the host sets up IPv6) and
    --- spellings with a port, brackets, or a leading zero.
    mut network?: mut {string}
    --- What the tests need of the host, as `requires` of [`Policy`]
    --- says.
    mut requires?: mut {string}
    --- Whether the tests read or start the tool in the build directory or the program running them. It grants only
    --- the program, not the store beyond the tests' closure (`store`) or a separate root for processes they start
    --- (`nests`).
    mut tool?: boolean
    --- Whether the tests start this program only to run Lua: a `-e` chunk (past its launcher or via
    --- [`Proc.relaunch`]), or a `--standalone` file when the test module requires the module that runs it at top
    --- level. Like `tool`, it lets the tests run the program, but not read it by name. A sandboxed worker does not
    --- run the full program. It runs an artifact built from the tests' import closure and what `cosmic -e` loads
    --- before the chunk runs, and every child or descendant process runs that same artifact. It carries no other
    --- program modules and no other rows. As a result, the tests' key depends only on those modules, so editing an
    --- unrelated module in the program does not rerun them. A chunk or verb that requires a module outside this set
    --- (including `--standalone`, unless the test module requires its runner) fails to find it. Require the module at
    --- the top level of the test module, or declare `tool` instead. Unsandboxed, workers do not get this artifact, so
    --- the program is not limited to the closure. `lua` is refused alongside `tool`, `store`, `system` or `caches`,
    --- because a host program or a cached cosmic could start another program.
    mut lua?: boolean
    --- Whether the tests confine a process in its own root: a `policy` with `isolate` ([`cosmic.child`]), or a
    --- `cosmic test` they start with sandboxed workers. A sandboxed worker without `nests` runs under a Landlock
    --- ruleset that makes the kernel refuse every mount, and a separate root requires mounts. Starting a confined
    --- process is therefore refused with a message naming this field, so the test fails instead of passing
    --- unconfined. The sandbox's own tests declare `nests`. Outside the Linux sandbox (on macOS, or with
    --- COSMIC_TEST_SANDBOX=0), no worker is confined, so a test that omits `nests` passes there and fails on Linux.
    mut nests?: boolean
    --- Whether the tests give a file the setuid or setgid bit: by chmod,
    --- by creating it with one, or by mknod. A worker's filter refuses
    --- those bits on Linux, with EPERM, unless its module declares it
    --- (`{ calls = "setid" }`). Landlock still holds which files they reach.
    mut setid?: boolean
    --- Requests private writable scratch at COSMIC_TEST_NOEXEC whose
    --- files cannot execute. Ordinary scratch is unchanged. Reading,
    --- interpreting or copying the bytes elsewhere remains possible.
    --- Unsupported hosts skip these tests; a held-sandbox run fails them.
    mut noexec?: boolean
    --- Whether the tests read the tree's projection, `cosmic.db` in the build directory (granted as `o/cosmic.db`),
    --- or rows for tree modules outside their import closure. Without `store`, a sandboxed worker gets a store there
    --- with only its module's import closure, which enters its key, and `require` reaches only that closure.
    --- Unsandboxed, the worker attaches that closure store in place of the projection, though processes it starts
    --- still read the projection. A test that type-checks a snippet reads `cosmic.*` sources and declarations from
    --- that store. Put any module the snippet requires in the test's closure (`local type _ = require(...)`), or
    --- declare `store`. In a sandboxed run, a test with the pure store (declaring none of `store`, `store_text`,
    --- `lua` and `tool`) gives the checker only the stubs of `cosmic.*` modules named by a top-level
    --- `local type _ = require(...)` and the modules those stubs require, and its key includes them. No other text is
    --- kept, so a test of a module's docs, places or uses must declare `store_text`. `tool` lets a test start the
    --- program, but never read its database through the descriptor a portable start keeps open; that read is refused
    --- regardless of declarations.
    mut store?: boolean
    -- The descriptor is refused by core/check.h's `cosmic_checkfd`, and a
    -- sandboxed worker that does not declare `tool` has no name to open the
    -- program by.

    --- Whether the tests, or processes they start, read system programs and files: /usr, /bin, /sbin, /lib and its
    --- kin, and /etc, as a host program or its dynamic loader needs them (a shell, `sleep`, compiler headers, the
    --- zone database). Without `system`, a sandboxed worker has none of them, only /proc, /dev/full, and the standard
    --- devices (/dev/null, /dev/zero, /dev/urandom). Its key then records nothing about installed host packages or
    --- which system the host claims to be, so a verdict transfers across hosts with the same kernel and processor. A
    --- test that starts this program's core directly, past its launcher, does not need `system`. A test that runs the
    --- launcher itself (a `#!/bin/sh` script) lists the shell and the programs the launcher calls in `host`. List
    --- other known host programs or a few system files in `host` too, since `host` keys each file by its contents.
    mut system?: boolean
    --- Whether the test outcome may depend on processor features. Unless the module declares `cpu_features`, a
    --- verdict transfers to hosts with other features; when declared, the key includes them and applies only to
    --- matching processors. A test that runs code the core selects by feature ([`cosmic.vector`]'s VNNI int8 dot
    --- product) fails without `cpu_features` and names the C function. A module may also declare `cpu_features` when
    --- testing a vendored routine that dispatches by feature (AES-NI, SHA-NI, carry-less multiply). Even though every
    --- path produces the same output, this catches bugs specific to one processor's path on that processor.
    mut cpu_features?: boolean
    --- Whether the tests read the text-derived rows of their closure's
    --- store: a module's source, the docs, uses, links, examples, catalog
    --- and places rows, the stubs, and the debug information of an
    --- imported module's bytecode (`store_text` of [`Test.policy`]).
    mut store_text?: boolean
    --- Host caches that the tests, or processes they start, write to by name: `"zig"` (the pinned zig and zig's
    --- global and project caches) or `"bootstrap"` (the bootstrap cosmic and the cores a portable cosmic extracts).
    --- The runner knows where each cache lives on the host; any other name fails the build. Use this only for
    --- content-addressed caches that save time and never change a result, because nothing read or written there
    --- enters a verdict's key. Only tests of the tree that built the running cosmic receive a cache. Because later
    --- runs execute what a cache holds, a sandboxed test in any other project that declares one fails. A sandboxed
    --- worker gets each declared cache writable at its own path, with the variables that locate it. A cache the code
    --- under test keeps for itself (a directory under `out/`, for example) is not one of these. A sandboxed worker
    --- reads only its grants and writes only its scratch, so that cache is empty in every test and never hit. That is
    --- intentional, because a cache that could change a result would make a verdict depend on something outside its
    --- key. Give the code a seam instead (pass the cache path as a parameter or option) and hand each test a
    --- directory in its own `tmp`, or run the code under test with no cache.
    mut caches?: mut {string}
    --- Files in the project root's parent directory that the tests read. Use this for a project inside another tree
    --- (such as `internal/ci/` for the CI driver) that reads the outer tree's files. Each path is relative to that
    --- parent directory, uses plain names (none empty, `.` or `..`, and no `$` anywhere), and has no trailing "/". A
    --- sandboxed worker has each file read-only at a fixed place beside /tree ([`Test.parent`] returns the path). The
    --- key holds each file's contents and relative path, never where the project lives. A file the host lacks fails
    --- the module's tests.
    mut parent?: mut {string}
    --- Maximum seconds each test of the module may run when that exceeds the run's own limit (`timeout` of
    --- [`Policy`]).
    mut timeout?: integer
  end

  --- Run modes that make the same work cost more than a plain run, returned by [`Test.mode`]. A test that bounds one
  --- piece of work to a multiple of another ([`lang.speed`]) reads this to set a limit per mode, since a mode need
  --- not slow both sides alike.
  record Mode
    --- True when the run checks types as the code runs (`cosmic test --check-types`). Each checked call and narrowing
    --- costs more, so code with many of them slows down more than code with few.
    types_checked: boolean
  end

  --- One path a test may reach, and how: [`test_policy.Grant`].
  type Grant = TestPolicy.Grant
  --- The resource limits of a policy: [`test_policy.Limits`].
  type Limits = TestPolicy.Limits
  --- Policy for one module's tests ([`test_policy.Policy`]), which a test module writes in place of [`Needs`].
  type Policy = TestPolicy.Policy

  --- Environment variables that [`Test.environment`] passes on, besides COSMIC_TEST_LAUNCHER (which no key holds).
  --- They are the variables this program reads to run (caches, temporary directory, PATH, and whether it may boot)
  --- and those that decide whether a `cosmic test` it runs sandboxes its workers. The runner reads this list to pin
  --- them in every test's key. Tests read this list and never change it.
  mut runtime_environment: {string}

  --- How to start this program ([`Test.cosmic`]): the command line and options to pass to [`Child.run`] or
  --- [`Child.start`].
  record Start
    --- The command line: the program and the words after it.
    mut argv: {string}
    --- The options to start it with.
    options: Child.Options
  end
end

local record Declared
  --- The files of the parent directory this module's policy declared
  --- ([`Needs.parent`]), by their relative paths.
  mut parents: mut {string:boolean}
  --- Location of the module's `policy` call, once called.
  mut called_at?: string
end

local declared: Declared = { parents = {} }

--- Returns the chunk and line where `policy` was called, or "an earlier call". Reads four stack frames up (this
--- function, `declare`, the `policy` call, and its caller).
local function caller(): string
  local trace = errors.trace(nil, 4)
  return trace:match("\n%s*([^\n]-:%d+):") or "an earlier call"
end

--- Records that this module declared its policy and passes it to the runner. Enforces that `policy` is called only
--- once, while the module loads.
local function declare(policy: TestPolicy.Declared)
  local installed = TestPolicy.runner
  if installed ~= nil and installed.loaded then
    error("test: policy is called at the top of a test module, while it loads", 3)
  end
  local called_at = declared.called_at
  if called_at ~= nil then
    error("test: policy is called once, and " .. called_at .. " called it already; " ..
        "a test module never requires another that calls it", 3)
  end
  declared.called_at = caller()
  declared.parents = {}
  for _, relative in ipairs(policy.parent) do
    declared.parents[relative] = true
  end
  local handed = if installed ~= nil then installed.handed else nil end
  if handed ~= nil then handed(policy) end
end

local LIMIT_FIELDS <const>: {string:boolean} = {
  open_files = true, file_bytes = true, cpu_seconds = true, processes = true,
}

--- Returns `value` as a list of strings, or nil and a reason naming `field`.
local function strings_of(field: string, value: any): {string}?, string
  local out: mut {string} = {}
  if value is {any:any} then
    local count = 0
    local held: mut {integer:string} = {}
    for i, item in pairs(value) do
      if not (i is integer and item is string) then
        return nil, field .. " takes a list of strings"
      end
      count = count + 1
      held[i] = item
    end
    -- A list holds the keys 1 to its count and no others.
    for i = 1, count do
      local item = held[i]
      if item == nil then
        return nil, field .. " takes a list of strings"
      end
      out[#out + 1] = item
    end
    return out, ""
  end
  return nil, field .. " takes a list of strings"
end

--- Returns `value` as a [`Policy`]'s grants, or nil and a reason.
local function grants_of(value: any): {Test.Grant}?, string
  local out: mut {Test.Grant} = {}
  if not value is {any} then return nil, "grants takes a list of grants" end
  for i, given in ipairs(value) do
    local at = "grants[" .. tostring(i) .. "]"
    if not given is {any:any} then return nil, at .. " takes a table" end
    local grant: Test.Grant = {}
    for key, field in pairs(given) do
      if not (key == "path" or key == "letters" or key == "from" or key == "calls" or key == "connect") then
        return nil, at .. " has no field " .. tostring(key) .. "; it has calls, connect, from, letters, path"
      end
      if not field is string then return nil, at .. "." .. tostring(key) .. " takes a string" end
      if key == "path" then
        grant.path = field
      elseif key == "letters" then
        grant.letters = field
      elseif key == "calls" then
        grant.calls = field
      elseif key == "connect" then
        grant.connect = field
      else
        grant.from = field
      end
    end
    out[i] = grant
  end
  return out, ""
end

--- Returns `value` as a [`Policy`]'s limits, or nil and a reason.
local function limits_of(value: any): Test.Limits?, string
  local out: Test.Limits = {}
  if value is {any:any} then
    for key, field in pairs(value) do
      if not (key is string and LIMIT_FIELDS[key] == true and field is integer) then
        return nil, "limits takes open_files, file_bytes, cpu_seconds and processes, " ..
          "each an integer"
      end
      if key == "open_files" then
        out.open_files = field
      elseif key == "file_bytes" then
        out.file_bytes = field
      elseif key == "cpu_seconds" then
        out.cpu_seconds = field
      else
        out.processes = field
      end
    end
    return out, ""
  end
  return nil, "limits takes a table of limits"
end

--- What was handed to `policy` as a [`Policy`], or nil and why, naming
--- the field.
local function policy_of(given: any): Test.Policy?, string
  if not given is {any:any} then
    return nil, "takes a table, got " .. type(given)
  end
  local out: Test.Policy = {}
  for key, value in pairs(given) do
    local takes = if key is string then TestPolicy.kind_of(key) else nil end
    if not (key is string) or takes == nil then
      return nil, TestPolicy.no_field(tostring(key))
    end
    local why = ""
    if takes == "flag" then
      if not value is boolean then
        why = key .. " takes true or false"
      elseif key == "cpu_features" then
        out.cpu_features = value
      else
        out.store_text = value
      end
    elseif takes == "seconds" then
      if value is integer then out.timeout = value else why = TestPolicy.timeout_refused() end
    elseif takes == "grants" then
      out.grants, why = grants_of(value)
    elseif takes == "limits" then
      out.limits, why = limits_of(value)
    elseif key == "profiles" then
      out.profiles, why = strings_of(key, value)
    elseif key == "isolate" then
      out.isolate, why = strings_of(key, value)
    elseif key == "loopback" then
      out.loopback, why = strings_of(key, value)
    elseif key == "requires" then
      out.requires, why = strings_of(key, value)
    else
      out.env, why = strings_of(key, value)
    end
    if why ~= "" then return nil, why end
  end
  return out, ""
end

--- Returns the declaration for the policy handed to [`Test.policy`], or nil and a reason naming the field.
local function declared_by(given: any): TestPolicy.Declared?, string
  local policy, why = policy_of(given)
  if policy == nil then return nil, why end
  return TestPolicy.declared(policy)
end

-- TODO: pass the calls grants to the runner, which keeps them in the key, once every module that starts a process
-- declares "fork" (and the other calls it makes). The filter runs on every worker, but until a test declares its
-- calls, unused calls cannot be told from used ones. Doing this now would add `{ calls = "fork" }` to hundreds of
-- modules.
--- Returns the `needs` that `given` stands for, or nil and a failure. `given` is the table passed to `policy` or read
--- by the build.
---
--- The test is sandboxed and keyed from that `needs`: tree reads, host files, environment variables, loopback
--- addresses, the system (profile "system"), nesting (`{ calls = "nest" }`), and setuid and setgid bits
--- (`{ calls = "setid" }`). Profile "cosmic" gives `lua` (run on a sealed database of the closure), or `tool` (the
--- program itself) when paired with a grant of o/bin.
---
--- Fields that cannot affect the key are refused by name rather than silently accepted: `isolate`, `limits`, and any
--- grant with other letters or from another path. A `connect` grant is refused because no test reaches a host other
--- than loopback. `setup` is refused because the harness chooses what a worker's start sets up. The calls "fork",
--- "jit", and "fattr" are accepted and change nothing because every worker holds them already.
---
--- Internal to the harness so cosmic/test_policy_test.tl can compare the runtime translation with the analyzer's. A
--- test module declares its policy with [`Test.policy`].
function Test.needs_of(given: any): (Test.Needs) | (nil, Failure)
  local found, trouble = declared_by(given)
  if found == nil then return nil, Failure.new(trouble) end
  local function listed(list: mut {string}): mut {string}?
    return if #list > 0 then list else nil end
  end
  local function flag(set: boolean): boolean?
    return if set then true else nil end
  end
  return {
    reads = listed(found.reads), runs = listed(found.runs), host = listed(found.host), env = listed(found.env),
    network = listed(found.network), requires = listed(found.requires), caches = listed(found.caches),
    parent = listed(found.parent), tool = flag(found.tool), lua = flag(found.lua),
    nests = flag(found.nests), setid = flag(found.setid), noexec = flag(found.noexec), store = flag(found.store),
    system = flag(found.system), cpu_features = flag(found.cpu_features),
    store_text = flag(found.store_text), timeout = found.timeout,
  }
end

--- Declares what this module's tests are held to and read beyond their
--- default inputs, in the fields of [`cosmic.sandbox`]'s [`Policy`]. The
--- harness translates the policy into the [`Needs`] it stands for
--- ([`Test.needs_of`]), and the test runs, and is keyed, as that `needs`
--- would have it:
---
---     local Test = require("cosmic.test")
---     Test.policy {
---       profiles = { "system" },
---       grants = { { path = "testdata", letters = "r" } },
---       env = { "PATH" },
---       loopback = { "127.0.0.1" },
---     }
---
--- This translates to the `needs`
--- `{ system = true, reads = { "testdata" }, env = { "PATH" }, network = { "127.0.0.1" } }`. The build reads the call
--- as data: one literal table, once, at the top of the module.
---
--- How fields map to `needs`:
---
--- - A grant with a tree path is a read of that path; an absolute path is a read of that host file.
--- - A grant of "rx" on a tree path is a read the tests may also run (`runs`). A sandboxed worker runs no other path
---   in the tree.
--- - Profile "system" is `system`, and "cosmic" is `lua`.
--- - Profile "proc" is the host path /proc (`{ path = "/proc", letters = "r" }`). On macOS, which has no /proc, a
---   missing host path is given and keyed as none.
--- - `{ calls = "nest" }` is `nests`, `{ calls = "setid" }` is `setid`, and `loopback` is `network`.
---
--- Five exact grants map to dedicated fields rather than reads:
---
--- - `{ path = "o/cosmic.db", letters = "r" }` is `store = true`.
--- - `{ path = "/noexec", letters = "rwc" }` is `noexec = true`.
--- - `{ path = "/cache/<name>", letters = "rwxc" }` is `caches = { "<name>" }` for a cache listed by
---   [`Needs.caches`], and passes the variables that locate it as `caches` does.
--- - `{ path = "/parent/<file>", letters = "r" }` is `parent = { "<file>" }`, a file in the project root's parent
---   directory ([`Test.parent`] returns where the worker reads it).
--- - `{ path = "o/bin", letters = "rx" }` (the directory of the program) turns the "cosmic" profile into `tool`
---   instead of `lua`, and is refused without "cosmic". Like `lua`, it is refused alongside the store, the system, or
---   a cache.
---
--- Each of these five grants refuses other letters and a `from`. The test harness reserves "/noexec", "/cache/...",
--- "/parent/...", and "o/bin"; no other grant is allowed at those paths.
---
--- Anything with no `needs` equivalent fails the build, naming the field: any other grant to write, to run a host
--- path, or to connect, as well as `isolate`, `limits`, `set_env`, and `connect`.
---
--- `requires` lists what the host must have, which the runner checks once before any worker starts. The build refuses
--- an unknown or duplicate name, a `path:` without a host grant for its path, a `program:` without the "system"
--- profile and `env = { "PATH" }`, and an `env:` whose variable `env` does not pass.
---
--- Raises for a value that is not a valid [`Policy`], for a second call in the process (naming where the first call
--- was, so a test module never requires another that calls `policy`), and under a runner for a call after the module
--- has loaded (such as inside a test).
function Test.policy(policy: Test.Policy)
  local found, trouble = declared_by(policy)
  if found == nil then
    error("test: policy " .. trouble, 2)
  end
  declare(found)
end

--- Returns the path where this worker reads `relative`, a file in the project root's parent directory declared with
--- `{ path = "/parent/<relative>", letters = "r" }`. For `internal/ci/` in the main tree,
--- `Test.parent(".github/workflows/ci.yml")` returns the main tree's workflow. A sandboxed worker has the file
--- read-only at a fixed place beside /tree. An unsandboxed worker has it in the real parent directory. Raises if the
--- module did not declare `relative`, or if called outside a runner (where no parent is given).
---
---     local Test = require("cosmic.test")
---     Test.policy { grants = { { path = "/parent/bin/zig", letters = "r" } } }
---     local function test_names_the_parents_zig()
---       local path = Test.parent("bin/zig") -- "/tree-up/bin/zig" sandboxed
---     end
---
--- `relative` is the file, as the grant spells it after "/parent/".
function Test.parent(relative: string): string
  if not (relative is string) then error("test: parent takes a string", 2) end
  if declared.parents[relative] ~= true then
    error(string.format("test: parent(%q) is not declared; grant " ..
        "{ path = \"/parent/%s\", letters = \"r\" } in Test.policy", relative, relative), 2)
  end
  local installed = TestPolicy.runner
  local base = if installed ~= nil then installed.parent else nil end
  if base == nil then
    error("test: parent is given by a runner only, and this one gives none", 2)
  end
  return base .. "/" .. relative
end

--- Returns the [`Mode`] of the current test run, describing what makes work cost more than in a plain run. A run that
--- checks types keeps its own verdicts, so each verdict stands on the mode it was reached in. Outside a runner,
--- returns a plain run.
---
---     local Test = require("cosmic.test")
---     local LIMIT <const> = if Test.mode().types_checked then 100 else 50 end
function Test.mode(): Test.Mode
  local installed = TestPolicy.runner
  return { types_checked = installed ~= nil and installed.types_checked == true }
end

--- Ends the running test as skipped with `reason`, which the run prints beside the test's name. Use this when the
--- host cannot check what the test is about, such as a kernel that refuses the sandbox. Under a runner, [`Test.skip`]
--- raises a value that the runner treats as a skip rather than a failure, so nothing after the call runs. The type
--- checker does not know that, so follow it with `return` when later code needs a value that the skip guards:
---
---     if ruleset == nil then
---       Test.skip("no Landlock: " .. trouble)
---       return
---     end
---     use(ruleset)
---
--- Code that catches errors around a call that may skip (`pcall` or a coroutine's `resume`) must raise what it caught
--- again when it is not the test's own failure, or the test continues past its skip. The reason is recorded at the
--- call, so a test that continues and passes is still counted skipped, while one that continues and fails is a
--- failure.
---
--- A skipped test is counted skipped, not passed, in the run's summary (`N skipped`). No verdict is kept for it, so
--- it runs again on the next run and stands on no host.
---
--- Skip for what only the running test can learn (such as a spawn the kernel refused with EPERM), or when what the
--- test checks is not built yet (name what it waits on in a comment beside the skip). Do not skip or return early for
--- a fact of the host alone. Declare it as `requires` in [`Test.policy`] (`nest`, `proc`, `program:jq`, ...), so the
--- runner decides before a worker starts: tests are counted not applicable (`N n/a`) where the platform never has it,
--- skipped where this host lacks it, and run under a key that holds the result where it is present. A test that
--- returns silently for a missing host tool or platform feature passes with no call to `assert`; `cosmic test` lists
--- it as such and a held run fails.
---
--- Raises for an empty reason, and under a runner for a call while the module loads rather than from a test. Outside
--- a runner, it returns and does nothing: nothing there treats the raise as a skip, so raising would fail a test that
--- only cannot be checked, and a caller that wants to stop returns itself.
---
--- `need` names a capability that a CI leg can promise (`nest`, `all_cores`, `landlock`, or any name `requires`
--- takes). If a CI leg promises `need`, the run fails the test instead of skipping it, as it fails a module that
--- `requires` it. That way a leg that loses what it promised does not stay green.
function Test.skip(reason: string, need?: string)
  if reason == "" then error("test: skip's reason is empty", 2) end
  if need == "" then error("test: skip's need is empty", 2) end
  local installed = TestPolicy.runner
  if installed == nil then return end
  if not installed.loaded then
    error("test: skip is called from a test as it runs, not as its module loads", 2)
  end
  local skipped = installed.skipped
  if skipped ~= nil then
    local ending = skipped(reason, need)
    if ending ~= nil then error(ending, 0) end
  end
end

--- Marks the running test as passed without checking, for a reason from the run (such as a fuzz property where
--- `FUZZ_ITERS=0` draws no input). The test continues, and `cosmic test` counts it separately from a test that made
--- no call to `assert`, which a held run fails. Unlike a skip, it keeps its verdict because the pass is a function of
--- what its key holds. Reserved for the fuzz runner, which `cosmic check .` enforces. A test that cannot check what
--- it tests skips or declares `requires`. Raises if `reason` is empty. Outside a runner, it does nothing. `reason` is
--- what the run drew or read that left nothing to check.
function Test.passed_unchecked(reason: string)
  if reason == "" then error("test: passed_unchecked's reason is empty", 2) end
  local installed = TestPolicy.runner
  local deliberate = if installed ~= nil then installed.deliberate else nil end
  if deliberate ~= nil then deliberate(reason) end
end

--- Calls `fn`, checks that it raises, and returns the raised message as text so a caller can check more of it. The
--- test fails, naming what was expected, if `fn` returns normally or if the message lacks `says`. `says` is a plain
--- substring. To match a pattern, match the returned message yourself. A raised table is converted with `tostring`,
--- as `error` shows it. A [`Test.skip`] inside `fn` is caught like any raise. The call counts as a call to `assert`.
---
---     local why = Test.raises(function() local _, _ = Http.open(url, { timeout_ns = -5 }) end, "timeout_ns")
---     assert(why:find("must be between 0 and", 1, true))
---
--- `says`: text the message must hold; none checks only that it raised.
function Test.raises(fn: function(), says?: string): string
  local ok, err = pcall(fn)
  local wanted = (says and (" naming " .. string.format("%q", says))) or ""
  assert(not ok, "test: expected a raise" .. wanted .. ", but the call returned")
  local message = tostring(err)
  assert(says == nil or message:find(says, 1, true) ~= nil,
    "test: expected a raise" .. wanted .. ", but it raised: " .. message)
  return message
end

--- Returns the next chunk of `reader`, or raises naming why if `reader` ends or fails. Use it in a test where an end
--- or failure is not what the test checks.
---
---     assert(Test.chunk(accepted, 10) == "hello")
---
--- `max_bytes` is the most bytes to read, as [`Stream.Reader`]'s `read` takes it.
function Test.chunk(reader: Stream.Reader, max_bytes?: integer): string
  local chunk, why = reader:read(max_bytes)
  if chunk == nil then error(tostring(why), 2) end
  if chunk == false then error("the stream ended", 2) end
  return chunk
end

--- Returns the next line of `lines`, or raises naming why if `lines` ends or fails.
---
---     assert(Test.line(Stream.lines(accepted)) == "hello")
function Test.line(lines: Stream.Lines): string
  local line, why = lines:next()
  if line == nil then error(tostring(why), 2) end
  if line == false then error("the lines ended", 2) end
  return line
end

Test.runtime_environment = {
  "HOME", "XDG_CACHE_HOME", "PATH", "TMPDIR", "COSMIC_PORTABLE_CACHE", "COSMIC_VERDICT_CACHE",
  "COSMIC_BUILD_CACHE", "COSMIC_BUILD_HOME", "COSMIC_AUTO_BOOT", "COSMIC_TEST_SANDBOX", "COSMIC_TEST_HELD",
}

--- The running test's own directory, as the runner names it, or nil
--- outside a runner.
local function test_directory(): string?
  local installed = TestPolicy.runner
  return if installed ~= nil then installed.directory else nil end
end

--- Returns the environment for starting a child process of this program, for a test that would otherwise pass all of
--- its own. It includes each variable in `runtime_environment` that this process has, read by name, so the test reads
--- no more of the environment than those. While a test runs, TMPDIR is set to the test's own directory so files the
--- child leaves there stay with the test instead of going to the host's temporary directory. Outside a runner, TMPDIR
--- comes from this process like the rest. The core passes a child its coverage directory regardless of the
--- environment given.
---
---     local env = Test.environment()
---     env["COSMIC_TEST_SANDBOX"] = "0"
---     local started = Test.cosmic({ "test" }, { cwd = root, env = env, timeout_ns = Clock.seconds(60) })
---     local ran = assert(Child.run(started.argv, started.options))
---
--- Returns a fresh table the caller may change.
function Test.environment(): mut {string:string}
  local out: mut {string:string} = {}
  local own = test_directory()
  for _, name in ipairs(Test.runtime_environment) do
    if name == "TMPDIR" and own ~= nil then
      out[name] = own
    else
      local value = sys.getenv(name)
      if value ~= nil then out[name] = value end
    end
  end
  -- How the runner keyed this program (internal.build.declared_key's `launcher_seed`). A `cosmic test` started with
  -- this environment uses it instead of reading the whole program again. No key holds it, so it is not pinned.
  local launcher = sys.getenv("COSMIC_TEST_LAUNCHER")
  if launcher ~= nil then out["COSMIC_TEST_LAUNCHER"] = launcher end
  return out
end

--- Returns this process's own [`Proc.relaunch`], for a test about how this program restarts (its core, artifact or
--- database). If there is nothing to relaunch, such as a native start with no artifact ([`Proc.NO_ARTIFACT`]), the
--- test is skipped with `need` set to `relaunch` ([`Test.skip`]). A module that always needs one declares `relaunch`
--- in its `requires` instead. Outside a runner, where a skip does nothing, it raises. Any other failure, such as an
--- executable or core that cannot be reopened, is a defect and raises. A test that only starts this program uses
--- [`Test.cosmic`].
---
---     local relaunch = Test.relaunch()
---     if relaunch.artifact == nil then Test.skip("this program is no portable artifact") return end
function Test.relaunch(): Proc.Relaunch
  local found, trouble = Proc.relaunch()
  if found ~= nil then return found end
  if trouble.errno ~= sys.ENOSYS then
    error("test: relaunch: " .. tostring(trouble), 2)
  end
  local reason = "this process has nothing to relaunch: " .. tostring(trouble)
  Test.skip(reason, "relaunch")
  error("test: " .. reason, 2)
end

--- Startup variables of this process that no child may inherit: the portable startup test's handshake
--- (core/startup_test.tl's launches). A child that inherited them would wait for a signal no one sends.
local handshake: {string} = {
  "COSMIC_PORTABLE_STARTUP_TEST_READY", "COSMIC_PORTABLE_STARTUP_TEST_GO",
}

--- Returns the command and options to start this program with `args`, skipping its launcher as `cosmic test` starts a
--- worker. It uses [`Proc.relaunch_command`] without a source run's script, so a fixture script that calls this
--- starts cosmic and not itself. The returned options copy `opts` with the `env` and `fds` that
--- [`Proc.relaunch_command`] returns, with the startup test's handshake removed from `env`. Under `opts.policy` or
--- `opts.layers`, it returns the command for a held start.
---
--- A program started this way bypasses the launcher. It creates no core cache under XDG_CACHE_HOME or HOME, does not
--- check COSMIC_PORTABLE_CACHE, stamps no core `.verified-`, and needs no PATH, HOME or TMPDIR to start. A test of
--- any of those starts the program itself with [`Proc.executable`]. Raises if this program cannot relaunch
--- ([`Proc.relaunch`]), if `env` is set beside a policy, or if `opts.fds` uses a descriptor that the relaunch hands
--- the child.
---
---     local started = Test.cosmic({ "-e", "print(1)" }, { stdout = "capture", timeout_ns = Clock.seconds(30) })
---     local ran = assert(Child.run(started.argv, started.options))
---
--- `opts` are the options to start the child with. Without `opts`, only the runner bounds it.
function Test.cosmic(args: {string}, opts?: Child.Options): Test.Start
  -- -1 is Child.FOREVER, which a worker loading this cannot read: cosmic.child
  -- is not in its store before the test runs. A test's runner bounds it.
  local given: Child.Options = opts or { timeout_ns = -1 }
  -- A start with layers is held as one with a policy is.
  local held = given.policy ~= nil or given.layers ~= nil
  -- What relaunch_command refuses of these options is refused here first, so that the raise names the caller's line.
  if held and given.env ~= nil then
    error("test: cosmic: env beside a policy: the policy's env and set_env are the child's whole environment", 2)
  end
  local relaunch = if held then nil else (Proc.relaunch()) end
  if relaunch ~= nil then
    for number in pairs(given.fds or {}) do
      if relaunch.fds[number] ~= nil then
        error("test: cosmic: descriptor " .. tostring(number) ..
            " is reserved by relaunch for the program's artifact, core or database", 2)
      end
    end
  end
  local argv, found_env, fds = Proc.relaunch_command(args, given.env, given.fds, false, held)
  if argv == nil then
    error("test: cosmic: " .. tostring(found_env), 2)
  end
  local env: mut {string:string}?
  if found_env ~= nil then
    -- Copy before writing: the returned table is a view.
    local fresh: mut {string:string} = {}
    for name, value in pairs(found_env) do
      fresh[name] = value
    end
    for _, name in ipairs(handshake) do
      fresh[name] = nil
    end
    env = fresh
  end
  local options: Child.Options = { ...given, env = env, fds = fds }
  return { argv = argv, options = options }
end

return Test
