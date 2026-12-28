--- Sandboxed test workers. When the host supports sandboxing ([`internal.build.test_sandbox_probe`]), `cosmic test`
--- starts each worker under a [`cosmic.sandbox`] policy ([`internal.build.test_policy`]) built from the paths this
--- module plans. The policy restricts the worker and every process it starts to the test's effective inputs
--- ([`internal.build.test_inputs`]) plus what the runtime needs to run.
---
--- `COSMIC_TEST_SANDBOX` selects the mode (`mode`):
---
--- - unset: sandboxes each worker when the host supports it, and runs unsandboxed otherwise (on macOS, on a host that
---   refuses user namespaces or Landlock, or as root when it cannot map the user a policy runs as).
--- - "1": requires sandboxing, and fails the run if the host cannot sandbox.
--- - "0": disables sandboxing.
---
--- What a sandboxed worker has ([`test_sandbox.plan`]):
---
--- - The tree at [`test_sandbox.tree`], /tree, regardless of where the host keeps it, with the worker's working
---   directory there. It is read-only and holds only the module's import closure as source files, the fuzz corpora if
---   the module uses [`cosmic.fuzz`], and what the module declares in `reads`.
--- - The tree's build directory at [`test_sandbox.output`], regardless of where the host keeps it, read-only. It
---   holds only `cosmic.db` (the module's import closure store from [`internal.build.closure_store`]'s `write`, or
---   the whole projection if the module declares `store`), `bin` if the module declares `tool`, and each `o/...` path
---   the module declares. The plan refuses any `o/...` declaration that holds the projection (o whole, or a link to
---   it) unless the module declares `store`. A worker prevented from running the program whose module does not
---   declare `store` has its closure store at [`test_sandbox.held_store`] instead.
--- - Its writable scratch directory at [`test_sandbox.scratch`], beneath /tmp at a name padded to `scratch_length`.
---   It holds the test's own directory (`tmp`, a link to `real` beside it), `children` where child processes write
---   their coverage, and TMPDIR. If the module declares nothing that binds a host directory (no `system`, `tool`,
---   host cache or `noexec`, and no directory in `reads` or `host`), the worker creates this directory in the
---   sandbox's own /tmp at the same name instead of using the host's ([`Plan`]'s `own_scratch`). Its root then shows
---   only files, and such a root confines a unix socket the worker creates: below Landlock ABI 9, and, for a module
---   that declares `nests` (whose worker has no Landlock ruleset), at any ABI.
--- - The files above the project declared by the module (`/parent/` grants, [`cosmic.test`]'s `parent`), each
---   read-only at its relative path beneath /tree-up.
--- - The host caches declared by the module ([`internal.build.caches`]), writable at their own paths (created first
---   if missing), along with the variables that locate them. The exception is the cores a portable cosmic extracts,
---   where the program's own core lives: for the `bootstrap` cache, the worker gets its own cores in its scratch
---   directory (`cache_writes`).
--- - /proc, standard devices, the program's core, and the stamp showing the core was verified. The program itself is
---   exposed only if the module declares `tool` ([`confine.worker_unveil`]), and system paths (/usr, /bin, /lib, /etc
---   and the like) only if it declares `system`. Declared `host` paths are exposed at their own paths, and refused if
---   they are in the tree or the scratch directory, or above either ([`test_inputs.resolve`] checks the tree,
---   [`test_sandbox.plan`] the scratch directory).
--- - No network except its own loopback interface, which carries any loopback addresses the module declares
---   ([`cosmic.test`]'s `network`), as the host's loopback would.
--- - The pinned environment and any variables the module declares (`environment`). Variables that name the host or
---   how the run started have one fixed value on every host: PATH (included only if the module declares it),
---   COSMIC_AUTO_BOOT, COSMIC_TEST_SANDBOX, and, if the module declares no host cache, HOME and XDG_CACHE_HOME.
---
--- Reading anything else finds nothing, both in the worker and in every process the worker starts. Each started
--- process has the worker's sandbox and nothing more: what a test declares for itself, it declares for them.
---
--- The worker is pid 2 in its own pid namespace. When the worker exits, the namespace's init exits too and ends any
--- process the worker left running. No descendant of a sandboxed worker outlives it. A worker that runs its module's
--- tests in copies of itself ([`internal.build.test_worker`]'s `--fork`) goes on to another test only after a test
--- that left nothing running, so the same holds for each test. The worker's verdict is keyed by what it was given
--- ([`internal.build.declared_key`]), not by what it read.

local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local build_paths = require("internal.build.paths")
local Proc = require("cosmic.proc")
local sys = require("cosmic.sys")
local confine = require("internal.build.confine")
local test_inputs = require("internal.build.test_inputs")
local caches = require("internal.build.caches")

local build_layout = build_paths.resolve

local record test_sandbox
  --- The path where a sandboxed worker has the tree and runs.
  mut tree: string
  --- The path of a sandboxed worker's scratch directory.
  mut scratch: string
  mut output: string
  --- The path where a worker held from running this program has its store ([`Plan`]'s `store`).
  mut held_store: string
  --- The minimum length, in bytes, of every test's scratch directory path on every host. On macOS, the resolved
  --- temporary directory (/private/var/folders/<2>/<30>/T/) with [`internal.build.test_key`]'s `scratch` beneath it
  --- is 75 bytes. A path a test builds there can exceed limits (104 bytes for a socket file, 100 for a tar name) that
  --- a shorter scratch path elsewhere never hits. Padding the path to this length on every host (by name in a
  --- sandbox, by prefix when unsandboxed) ensures a test hits those limits on every leg, not only on macOS.
  mut scratch_length: integer
  --- The variable that turns the sandbox on.
  mut switch: Env.Name
  --- The PATH every sandboxed worker has ([`test_sandbox.environment`]).
  mut path: string

  --- How one worker is sandboxed.
  record Plan
    --- The host paths given to the worker read-only (`reads`), and the host paths it may change (`writes`).
    reads: {string}
    writes: {string}
    --- Maps each host path to its path in the worker's root if the two differ.
    at: {string:string}
    --- The worker's environment before the runner adds its own variables (the relaunch contract and coverage from the
    --- first instruction). This is what a test gets when it reads a variable, and so what its key holds.
    env: {string:string}
    --- The number of paths given to the worker beyond the maximum a sandbox holds, or 0.
    over: integer
    --- The reason the worker cannot start as planned (a declared cache that could not be created, or a declared
    --- `host` path that cannot be given), or "".
    trouble: string
    --- The path the worker uses for the program (the artifact path passed to `--artifact` on relaunch, which
    --- [`Proc.executable()`] returns):
    ---
    --- - if the program is the tree's own tool, its path in the worker's build directory ([`test_sandbox.output`]);
    --- - if the program is the runner's own beneath /tree, /program/<its name> ([`program_name`]);
    --- - nil if the worker keeps the runner's path, as a worker whose module does not declare `tool` does.
    program?: string
    --- The paths in `reads` that are executed and also granted `x` by the policy: the program, its core, and any path
    --- from the tree or host that the module declares it reads (`o/bin` for `tool`) whose file mode allows execution.
    runs: {string:boolean}
    --- The path where the sandbox gives the worker the store it attaches. For a worker that runs the program (whose
    --- children find the store there) or whose module declares `store` (and so reads the store there by name), this
    --- is the build directory's projection ([`test_sandbox.output`]). For any other worker, which is held from
    --- running the program and reads its store through a descriptor, this is [`test_sandbox.held_store`].
    store: string
    --- `own_scratch` is true if the worker's scratch directory is its own directory in the sandbox's tmpfs rather
    --- than a bind of the host's directory. `why_shared` names what put a host directory in the worker's root when
    --- `own_scratch` is false (which prevents using a unix socket below Landlock ABI 9), or "" if nothing did.
    own_scratch: boolean
    why_shared: string
  end
end

test_sandbox.tree = "/tree"

test_sandbox.scratch_length = 80

--- Returns `prefix` padded with "_" to `length` bytes, or `prefix` unchanged if it is already at least `length` bytes
--- long.
function test_sandbox.padded(prefix: string, length: integer): string
  return prefix .. string.rep("_", length - #prefix)
end

test_sandbox.scratch = test_sandbox.padded("/tmp/cosmic-test-padded-to-a-macos-length",
  test_sandbox.scratch_length)
test_sandbox.switch = "COSMIC_TEST_SANDBOX"
test_sandbox.path = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

--- The HOME of a sandboxed worker of a module that declares no host cache, in its scratch directory. The key of such
--- a module holds this path when it runs unsandboxed too, though its HOME is then `home` in its own scratch directory
--- on the host. Nothing creates this directory: a program that keeps a file there creates it, and it is removed with
--- the test.
local worker_home <const> = test_sandbox.scratch .. "/home"

--- The base of a sandboxed worker's build directories (COSMIC_BUILD_HOME), beneath its scratch directory. The tree's
--- build directory is provided there at [`output`], and any project the worker builds is built there, never in the
--- host's build directory. Like /tree, this is a fixed path so no key holds where the host keeps its build
--- directories.
local build_home <const> = test_sandbox.scratch .. "/build"

--- The path of a sandboxed worker's tree build directory: the path [`internal.build.paths`] gives for /tree under
--- [`build_home`], so the worker finds it the same way the host finds its own. A declaration names it `o`
--- ([`internal.build.declared_key`]).
test_sandbox.output = build_paths.in_home(test_sandbox.tree, build_home)

--- The path of the attached closure store for a sandboxed worker held from running this program
--- ([`internal.build.test_hold`]) whose module does not declare `store`. It is placed beside /tree at a fixed path,
--- outside any directory the hold grants (neither its scratch directory, where its build directory is, nor the
--- sandbox's own /tmp), so once held the worker reads the store only through the descriptor opened at startup, never
--- by name.
test_sandbox.held_store = "/store/cosmic.db"

--- The directory where a sandboxed worker has the program that runs it, when that program is neither the tree's own
--- nor available at its own path ([`Plan.program`]).
local program_place <const> = "/program"

--- The maximum number of paths a sandbox unveils (core/process.h's UNVEIL_MAX).
local UNVEIL_MAX <const> = confine.unveil_max

--- Returns the sandbox mode requested by the switch:
---
--- - "auto" when unset or empty (sandbox each worker where possible);
--- - "on" for "1" (sandbox every worker or fail the run);
--- - "off" for "0" (sandbox no worker).
---
--- Returns nil and an error message for any other value, so a misspelled value is never accepted as one of these
--- modes.
function test_sandbox.mode(): string?, string
  local value = Env.read(test_sandbox.switch)
  if value == nil or value == "" then return "auto", "" end
  if value == "1" then return "on", "" end
  if value == "0" then return "off", "" end
  return nil, string.format("%s is %q: set it to 1 to require it, 0 to turn it off, " ..
      "or leave it unset", test_sandbox.switch, value)
end

--- The directory under a sandboxed worker's scratch directory for its own cores when it declares the `bootstrap`
--- cache. COSMIC_PORTABLE_CACHE points to this directory, and a portable cosmic started by the worker extracts its
--- core there.
local own_cores <const> = test_sandbox.scratch .. "/cores"

--- The directory where a sandboxed worker has files from above the project, each at its relative path beneath it.
--- Like /tree, it is a fixed path beside /tree so no key holds where the host keeps those files.
local parent_place <const> = "/tree-up"

--- Returns the variables from `environment` (the runner's view of a worker's environment,
--- [`internal.build.test_key`]'s `worker_environment`) that a worker with `effective` may read: the pinned variables
--- and those it declares, with the runner's values, plus TMPDIR set to its writable scratch directory and
--- COSMIC_BUILD_HOME beneath it.
---
--- TZ is "UTC" for a worker that does not declare it. With TZ unset, [`cosmic.time`] reads the host's time zone from
--- /etc/localtime, which an unsandboxed worker can read and its key does not hold, so a test would print a different
--- time on another host. A worker that declares TZ gets the runner's value; if TZ is unset, it may read the host's
--- time zone when unsandboxed, or when sandboxed if it declares /etc/localtime or the `system` profile, which
--- includes /etc/localtime ([`cosmic.time`]'s example declares both TZ and the file).
local function passed(environment: {string:string},
                      effective: test_inputs.Effective): mut {string:string}
  local out: mut {string:string} = {}
  for name in pairs(effective.env) do
    local value = environment[name]
    if value ~= nil then out[name] = value end
  end
  out["COSMIC_TEST_NOEXEC"], out["COSMIC_TEST_PARENT"] = nil, nil
  if effective.noexec_ready == true then out["COSMIC_TEST_NOEXEC"] = "/noexec" end
  if #(effective.parent or {}) > 0 then out["COSMIC_TEST_PARENT"] = parent_place end
  if effective.env["TZ"] ~= true then out["TZ"] = "UTC" end
  out["TMPDIR"] = test_sandbox.scratch
  out["COSMIC_BUILD_HOME"] = build_home
  -- The worker's own cores directory, written when it declares the `bootstrap` cache (`cache_writes`).
  for _, name in ipairs(effective.caches or {}) do
    if name == "bootstrap" then out["COSMIC_PORTABLE_CACHE"] = own_cores end
  end
  return out
end

--- A sandboxed worker's environment contains the pinned variables and the variables `effective` declares from
--- `environment` (the runner's view of a worker's environment, [`internal.build.test_key`]'s `worker_environment`),
--- plus TMPDIR set to the worker's writable scratch directory.
---
--- Any pinned variable that names the host or how the run was started uses a fixed value on every host instead of the
--- runner's value, so no key holds the caller's home directory, PATH, or boot and sandbox settings:
---
--- - PATH is [`test_sandbox.path`] (the directories a sandbox's `system` profile provides) for a module that declares
---   PATH in its `env`, and unset for any other module ([`test_inputs.effective`] pins it only for unsandboxed runs);
--- - COSMIC_AUTO_BOOT is "0": a tool started by a test refuses to boot unless the test says otherwise;
--- - COSMIC_TEST_SANDBOX is unset: a `cosmic test` started by a test decides for itself whether it must sandbox;
--- - TZ is "UTC" for a module that does not declare it (`passed`), whether sandboxed or not;
--- - HOME is `worker_home` (in the worker's scratch directory) and XDG_CACHE_HOME is unset for a module that declares
---   no host cache. A portable cosmic started by the worker looks for this program's core in the cache those two
---   variables would have named; COSMIC_PORTABLE_CACHE points to where the host keeps it, and the key records it by
---   its kind ([`internal.build.declared_key`]'s `cache_places`). A module that declares a host cache finds it
---   through the runner's HOME and XDG_CACHE_HOME, which its worker keeps and its key holds.

-- Naming the core with COSMIC_PORTABLE_CACHE costs a portable start its warm path (the launcher trusts only its own
-- default leaf), just as it does for a sandboxed worker. That is the cost of using a HOME different from the
-- runner's.
local function own_home(out: mut {string:string}, environment: {string:string},
                        effective: test_inputs.Effective, home: string)
  if #(effective.caches or {}) > 0 then return end
  out["HOME"] = home
  out["XDG_CACHE_HOME"] = nil
  local cores = caches.cores(environment)
  if cores ~= nil then out["COSMIC_PORTABLE_CACHE"] = cores end
end

-- TODO: give a module that declares a host cache the fixed home too, binding each cache beneath it (`at`) wherever
-- the host keeps it and leaving out variables that point a cache elsewhere, so its key holds neither the host's home
-- nor those variables. This waits on pairing each cache's host path with its path under the fixed home, which
-- [`caches.all`] does not provide: it drops paths it has already listed and paths inside the tree, so two lists it
-- makes do not line up.
function test_sandbox.environment(environment: {string:string},
                                  effective: test_inputs.Effective): mut {string:string}
  local out = passed(environment, effective)
  out["PATH"] = nil
  if effective.env["PATH"] == true then out["PATH"] = test_sandbox.path end
  out["COSMIC_AUTO_BOOT"] = "0"
  out[test_sandbox.switch] = nil
  own_home(out, environment, effective, worker_home)
  return out
end

--- Returns the key environment for a worker that is keyed as sandboxed but run unsandboxed, with `environment` as the
--- runner's view of a worker's environment. It includes the variables the worker may read as the runner has them
--- (`passed`), including PATH and how the worker boots and sandboxes, which no sandbox fixes to one value here.
---
--- The worker gets its own home, like a sandboxed worker. For a module that declares no host cache, HOME is
--- [`worker_home`], XDG_CACHE_HOME is unset, and COSMIC_PORTABLE_CACHE points to where the host keeps this program's
--- core, so no test reads or writes the runner's home and no key holds it. A module that declares a host cache gets
--- the runner's HOME and XDG_CACHE_HOME, and COSMIC_PORTABLE_CACHE as `environment` has it.
---
--- The separate cores directory that a sandbox gives the worker is at a path that exists only in a sandbox. A process
--- confined to that path (internal/build/c/init.tl's compilers) would find no directory there and not start. Nothing
--- here keeps the worker from overwriting this program's core on the host anyway.
function test_sandbox.unenforced_view(environment: {string:string},
                                      effective: test_inputs.Effective): mut {string:string}
  local out = passed(environment, effective)
  out["COSMIC_TEST_NOEXEC"] = nil
  out["COSMIC_TEST_PARENT"] = nil
  if out["COSMIC_PORTABLE_CACHE"] == own_cores then
    out["COSMIC_PORTABLE_CACHE"] = nil
    local view = environment["COSMIC_PORTABLE_CACHE"]
    if view ~= nil then out["COSMIC_PORTABLE_CACHE"] = view end
  end
  own_home(out, environment, effective, worker_home)
  return out
end

--- Returns the environment given to an unsandboxed worker. It starts from the worker's key environment
--- ([`unenforced_view`]) and sets:
---
--- - TMPDIR to `scratch`, the worker's own scratch directory on the host, instead of a sandbox path.
--- - COSMIC_BUILD_HOME beneath `scratch`, as [`unenforced_home`] makes it.
--- - HOME to `home` beneath `scratch`, if the key names [`worker_home`].
--- - COSMIC_TEST_PARENT to the directory above the project's `root`, for a module that declares files above the
---   project.
function test_sandbox.unenforced_environment(environment: {string:string},
                                             effective: test_inputs.Effective,
                                             scratch: string, root: string): {string:string}
  local out = test_sandbox.unenforced_view(environment, effective)
  if #(effective.parent or {}) > 0 then out["COSMIC_TEST_PARENT"] = root .. "/.." end
  out["TMPDIR"] = scratch
  out["COSMIC_BUILD_HOME"] = scratch .. "/build"
  if #(effective.caches or {}) == 0 then out["HOME"] = scratch .. "/home" end
  return out
end

--- Creates the base build directory beneath `scratch` for an unsandboxed worker of the tree at `root`, matching what
--- a sandbox provides at [`build_home`]. Any project the worker builds goes there instead of into the host's base
--- directory, and the tree's build directory is linked there to the host's build directory so the worker finds it as
--- the runner does. Returns true on success, or false and an error message if it cannot be created.
function test_sandbox.unenforced_home(root: string, scratch: string): boolean, string
  local home = scratch .. "/build"
  local made, trouble, errno = sys.mkdir(home, 0x1c0)
  if not made and errno ~= sys.EEXIST then return false, home .. ": " .. trouble end
  local canonical, root_trouble = sys.realpath(root)
  if canonical == nil then return false, root .. ": " .. root_trouble end
  local link = build_paths.in_home(canonical, home)
  local linked, link_trouble, link_errno = sys.symlink(build_layout(root).directory, link)
  if not linked and link_errno ~= sys.EEXIST then return false, link .. ": " .. link_trouble end
  return true, ""
end

--- Returns the host cache paths that a sandboxed worker for `effective` may write, with `environment` as the runner's
--- view of a worker's environment. This is every path in `effective.cache_paths` except the cores directory that a
--- portable cosmic extracts ([`caches.cores`]), which holds this program's own core. If another cosmic extracted a
--- core there after the worker was confined, the worker could run it despite being confined and could overwrite this
--- program's core. Instead, the worker gets its own cores directory (`own_cores`) and receives the host's cores
--- directory read-only, where its own core lives.
function test_sandbox.cache_writes(effective: test_inputs.Effective,
                                   environment: {string:string}): {string}
  local cores = caches.cores(environment)
  local out: mut {string} = {}
  for _, path in ipairs(effective.cache_paths or {}) do
    if path ~= cores then out[#out + 1] = path end
  end
  return out
end

--- Returns the reason a worker that declares the host caches `names` is refused them, or "" if it is allowed them or
--- declares none.
---
--- Later runs execute what a cache holds outside any sandbox (the pinned zig, the bootstrap cosmic), and verify it
--- only on fetch or by a stamp beside it that any cache writer can also write. Because of that, a sandboxed worker
--- (`sandboxed`) is given a host cache only in the tree this program was built from (`own_tree`,
--- [`internal.build.tree`]'s `standing`), whose code the host already runs unsandboxed. Tests in any other tree could
--- change what a later run executes. An unsandboxed run does not restrict caches, so it refuses none.
function test_sandbox.foreign_caches(names: {string}, sandboxed: boolean, own_tree: boolean): string
  local name = names[1]
  if name == nil or not sandboxed or own_tree then return "" end
  return string.format("Test.policy grant of /cache/%s: a sandboxed test is given a host cache only in the tree " ..
      "this cosmic was built from, since later runs execute what the cache holds\n  to fix: drop the grant, and give " ..
      "what the test starts a cache directory in the test's own `tmp`", name)
end

--- Returns the suffix of `path` beneath `dir` ("" for `dir` itself, or the rest starting at its "/"), or nil if
--- `path` is not beneath `dir`.
local function beneath(path: string, dir: string): string?
  if path == dir then return "" end
  if dir == "/" then return if path:sub(1, 1) == "/" then path else nil end end
  if path:sub(1, #dir + 1) == dir .. "/" then return path:sub(#dir + 1) end
  return nil
end

--- Returns true if a bind of another path in `given` already exposes `path` as its own bind would. Each path is
--- mounted where `at` places it, or at its own path. Another path in `given` exposes `path` if `path` lies beneath it
--- on the host, lies beneath its sandbox mount by the same suffix, and resolves beneath its resolved path by that
--- same suffix. Requiring the same resolved suffix ensures there is no symlink between them: binding the ancestor
--- would leave a symlink to be followed in the sandbox, whereas binding `path` resolves it.
---
--- Only the paths `path` lies beneath are looked up in `given`: "/" and each prefix of `path` before a "/" (the first
--- is "" for an absolute path).
local function shown_by(path: string, given: {string:boolean}, at: {string:string}): boolean
  local placed = at[path] or path
  local function shows(other: string): boolean
    if other == path or given[other] ~= true then return false end
    local rest = beneath(path, other)
    if rest ~= nil and rest ~= "" and beneath(placed, at[other] or other) == rest then
      local real, other_real = confine.resolution(path), confine.resolution(other)
      if real ~= "" and other_real ~= "" and beneath(real, other_real) == rest then
        return true
      end
    end
    return false
  end
  if shows("/") then return true end
  local slash = path:find("/", 1, true)
  while slash ~= nil do
    if shows(path:sub(1, slash - 1)) then return true end
    slash = path:find("/", slash + 1, true)
  end
  return false
end

--- Returns true if `core` is the same file as `program` (as a host program's core is), false if not, or nil if either
--- is not present.
local function own_core(core: string, program: string?): boolean?
  if program == nil then return nil end
  local a, _ = sys.stat(core)
  local b, _ = sys.stat(program)
  if a == nil or b == nil then return nil end
  return a.dev == b.dev and a.ino == b.ino
end

--- Returns the path a sandboxed worker of the tree at `root` sees this program at, and whether it is the tree's own
--- tool (by comparing where each resolves). This applies when the program is a portable artifact: [`Proc.relaunch`]
--- names its artifact path, which the worker's startup uses as given (core/startup.c's `cosmic_startup_adopt`).
---
--- The tree's own tool is in the worker's build directory ([`output`]), where a worker whose module declares `tool`
--- has it along with the rest of its bin directory (`o/bin` as the module declares it). Another program (such as a
--- release run on the tree) keeps its own path, except one beneath /tree itself, such as a run started in a sandboxed
--- worker of another tree whose worker has its own tree there; that program is placed at /program/<its name> instead
--- (`program_place`). Returns nil if the program keeps its own path.
local function program_name(root: string): string?, boolean
  local relaunch, _ = Proc.relaunch()
  if relaunch == nil or relaunch.argv[2] ~= "--artifact" then return nil, false end
  local program = confine.executable()
  if program == nil then return nil, false end
  local real = confine.resolution(program)
  if real ~= "" and real == confine.resolution(build_layout(root).tool) then
    return build_paths.under(test_sandbox.output).tool, true
  end
  if Fs.within(program, test_sandbox.tree) or Fs.within(program, build_home) then
    return program_place .. "/" .. Fs.basename(program), false
  end
  return nil, false
end

--- Returns `path` without trailing "/", except for "/" itself.
local function trimmed(path: string): string
  local out = path:gsub("/+$", "")
  return if out == "" then "/" else out end
end

--- Returns the reason a worker for `effective` is not given its own scratch directory in the sandbox's tmpfs
--- ([`Plan.own_scratch`]), or "" if it is. It names what the module declares that puts a host directory in the
--- worker's root, whose sockets cannot be distinguished from sockets the program creates itself below Landlock ABI 9
--- (core/sandbox_rules.c's `root_shows_no_socket`).
---
--- The decision uses the module's declaration and the kind of each named path on this host, which the module's key
--- already records ([`internal.build.declared_key`]): `system`, `tool` (o/bin), a host `caches` or private `noexec`
--- scratch, or a `reads` or `host` path that is a directory (or a socket) here. `reads` holds the worker's paths.
local function why_shared_scratch(effective: test_inputs.Effective, reads: {string}): string
  if effective.system == true then
    return "it declares `system`, which gives it the system's directories"
  end
  if effective.tool then return "it declares `tool`, which gives it the directory o/bin" end
  if effective.noexec == true then
    return "it declares `noexec`, whose private scratch is a bind of a host directory"
  end
  local cache = (effective.caches or {})[1]
  if cache ~= nil then
    return "it declares the host cache " .. cache .. ", a directory it writes"
  end
  for _, path in ipairs(reads) do
    local there, _ = sys.stat(path)
    if there ~= nil and (there.kind == "dir" or there.kind == "socket") and
        path ~= "/proc" then
      return "it reads " .. path .. ", " .. (if there.kind == "dir" then "a directory" else "a socket" end) ..
        " (a grant of its Test.policy): grant the files it reads, not a directory"
    end
  end
  return ""
end

--- Creates the cores directory in `scratch` ([`own_cores`]) for a module that declares the "bootstrap" cache, if it
--- does not already exist. Returns true on success, or false and an error message on failure.
local function make_own_cores(effective: test_inputs.Effective, scratch: string): boolean, string
  for _, name in ipairs(effective.caches or {}) do
    if name == "bootstrap" then
      local cores = scratch .. own_cores:sub(#test_sandbox.scratch + 1)
      local there, _ = sys.stat(cores)
      if there == nil then
        local ok, why = sys.mkdir(cores, 0x1c0) -- 0700, as the launcher makes a cache
        if not ok then return false, cores .. ": " .. why end
      end
    end
  end
  return true, ""
end

--- Returns the path plan for a worker of the tree at `root` that runs a test of the module whose inputs `effective`
--- holds, using `scratch` as its scratch directory and `environment` as the runner's view of a worker's environment.
--- At the build directory's cosmic.db, the plan places `closure_store` ([`internal.build.closure_store`]'s `write`)
--- if the module does not declare `store`, or the whole projection if it does. A caller keys the store as it provides
--- it ([`internal.build.declared_key`]): the whole projection is keyed by its contents only when the module declares
--- `store`, so a module that does not gets its closure store, keyed by its address. `projection` names the whole
--- projection if it is not at the build directory's cosmic.db.
---
--- The plan holds the paths for a worker started under a [`cosmic.sandbox`] policy ([`internal.build.test_policy`]),
--- except for what the policy provides itself (the system paths from its "system" profile and the sandbox's own
--- /proc) and the user it runs as, which the policy chooses. `runs` says which reads are run.
function test_sandbox.plan(root: string, scratch: string, effective: test_inputs.Effective,
                           environment: {string:string}, closure_store?: string,
                           projection?: string): test_sandbox.Plan
  -- The program is given at its own path only if the worker does not have it as the tree's own tool in its build
  -- directory. A worker whose module does not declare `tool` has no path to read it by, so it keeps the runner's
  -- path, which it cannot open either.
  local program, own_program: string?, boolean = nil, false
  if effective.tool then program, own_program = program_name(root) end
  local executable = confine.executable()
  local layout = build_layout(root)
  local output = layout.directory
  -- The projection the run was made from: the build directory's cosmic.db, except for a run that writes its own
  -- beside it (`projection`).
  local store = projection or layout.projection
  -- A worker runs the program again if its module declares `tool`, `lua`, or `nests`, or if it cannot be prevented
  -- from running the program (`forbiddable`). A worker for `lua` or `nests` runs its core on a sealed database, or
  -- the whole program if the program is a host program and its own core ([`internal.build.test_key`]'s `tool_use`). A
  -- worker that cannot be prevented from running the program has the program in its key, like one that declares
  -- `tool`. Any other worker is prevented from running the program and given no host program to read: its key does
  -- not include the program's database.
  local runs_core = effective.tool or effective.lua == true or effective.nests == true or
    not test_sandbox.forbiddable(test_sandbox.cache_writes(effective, environment), confine.itself())
  local base = confine.worker_unveil(nil, scratch, false, effective.tool and not own_program, store, runs_core)
  local reads: mut {string} = {}
  local at: mut {string:string} = {}
  local seen: mut {string:boolean} = {}
  local runs: mut {string:boolean} = {}
  -- Pass `run` as true if a worker's test may execute `path`; a read of a closure path is not. A path given more than
  -- once is added once, and marked executable if any call passes `run`.
  local function give(path: string, inside?: string, run?: boolean)
    if seen[path] == true and run ~= true then return end
    local there, _ = sys.stat(path)
    if there == nil then return end -- a read of it finds nothing, as it would
    if seen[path] ~= true then
      seen[path] = true
      reads[#reads + 1] = path
      if inside ~= nil then at[path] = inside end
    end
    -- Do not grant `x` on a file that no one has permission to execute: startup refuses a grant that the file's mode
    -- does not allow its user to use.
    if run == true and (there.kind == "dir" or (there.mode & 0x49) ~= 0) then
      runs[path] = true
    end
  end
  -- The store at the build directory's cosmic.db is the one the worker attaches to load every module of the closure
  -- ([`internal.build.test_worker`]): `closure_store` if the module does not declare `store`, and the whole
  -- projection if it does.
  --
  -- A worker can still learn where the host keeps what it is given: /proc/self/mountinfo names each bind's source,
  -- including the tree, the scratch directory, and the program. That stays:
  -- - Only a test that goes looking reads it, which the rule that no test depends on where the tree is already
  --   forbids (and CI's moved checkout catches).
  -- - No procfs shows a mount's source as its target.
  -- - Refusing mountinfo would take a Landlock rule on /proc files, which programs started by tests read for
  --   legitimate reasons.
  local given_store = store
  -- If the module declares `store`, it reads the whole projection by name, as its key holds it, given in the build
  -- directory.
  local store_at = if runs_core or effective.store then build_paths.under(test_sandbox.output).projection else
    test_sandbox.held_store end
  if closure_store ~= nil and not effective.store then given_store = closure_store end
  do
    local launched, _ = Proc.relaunch()
    -- The artifact is run only if the module declares `tool`. A worker that nests is given the artifact only to read,
    -- if it is given the artifact at all (below).
    if executable ~= nil and effective.tool then runs[executable] = true end
    if launched ~= nil then
      local relaunched = assert(launched.argv[1], "Proc.relaunch's argv leads with the program it starts")
      -- A host program is its own core. A core withheld (`runs_core`) is not run either; running it would keep it in
      -- the worker's boot layer.
      if runs_core or own_core(relaunched, executable) == false then runs[relaunched] = true end
    end
  end
  for _, path in ipairs(base.reads) do
    if path == "/proc" then
      -- A policy's sandbox has a /proc of its own, which a grant of the
      -- host's would replace.
    elseif path == store then
      give(given_store, store_at)
    elseif executable ~= nil and path == executable and program ~= nil and not own_program then
      give(path, program)
    else
      give(path)
    end
  end
  -- The first refusal that prevents a plan, from a tree read (`of_tree`) or a host path (below).
  local refused = effective.unresolved or ""
  -- Build directory files that hold every module of the tree by name, recorded by both their path and resolved path.
  -- The helper returns the entry that `path` (a host path a read would bind) is or holds, or nil if `path` matches no
  -- entry.
  local whole_stores: mut {string} = {}
  for _, path in ipairs({ store, layout.projection, layout.carried, layout.stores }) do
    whole_stores[#whole_stores + 1] = path
    local real = confine.resolution(path)
    if real ~= "" and real ~= path then whole_stores[#whole_stores + 1] = real end
  end
  local function whole_store(path: string): string?
    for _, where in ipairs({ path, confine.resolution(path) }) do
      for _, whole in ipairs(whole_stores) do
        if where ~= "" and Fs.within(whole, where) then return whole end
      end
    end
    return nil
  end
  local function of_tree(relative: string, run?: boolean, declared?: boolean)
    local plain = test_inputs.plain(relative)
    if plain == "." then
      give(root, test_sandbox.tree, run)
    elseif plain:sub(1, 1) ~= "/" and plain:sub(1, 3) ~= "../" and plain ~= ".." then
      local source, inside = root .. "/" .. plain, test_sandbox.tree .. "/" .. plain
      -- `o` in a declaration names the host's build directory, given at the worker's build directory ([`output`])
      -- with only each declared entry.
      if plain == "o" then
        source, inside = output, test_sandbox.output
      elseif plain:sub(1, 2) == "o/" then
        source, inside = output .. plain:sub(2), test_sandbox.output .. plain:sub(2)
      end
      -- A declared read that holds every module by name is refused to a worker whose module does not declare `store`
      -- (its key holds its closure alone). This covers the projection (o whole, or a link that reaches it), the
      -- carried projection, and the closure stores.
      if declared == true and refused == "" and not effective.store then
        local held = whole_store(source)
        if held ~= nil then
          refused = string.format("Test.policy grant of %q: it holds %s, every module by name, which only a " ..
              "module that declares `store` ({ path = \"o/cosmic.db\", letters = \"r\" }) reads; " ..
              "grant the files of o it reads", relative, held)
        end
      end
      give(source, inside, run)
    end
  end
  local files: mut {string} = {}
  for file in pairs(effective.files) do
    files[#files + 1] = file
  end
  table.sort(files)
  -- The closure's files, which the module's key holds already.
  for _, file in ipairs(files) do
    of_tree(file)
  end
  -- Paths of the tree the module declares it reads. A path is runnable only if the module also declares it runs that
  -- path (a grant of "rx"). A sandboxed worker runs no other path of the tree.
  local declared_runs: mut {string:boolean} = {}
  for _, relative in ipairs(effective.runs or {}) do
    declared_runs[relative] = true
  end
  for _, relative in ipairs(effective.reads) do
    of_tree(relative, declared_runs[relative], true)
  end
  -- The tool lives in the build directory's bin (`o/bin` as a module declares it), given as its parent directory. If
  -- the tool is the program, the worker has it there alone ([`program_name`]), and a test that starts
  -- [`Proc.executable()`] starts it there. Another program is given at its own name too (`worker_unveil`'s
  -- `with_program`).
  if effective.tool then of_tree("o/bin", true) end
  -- A worker that builds its own roots has no descriptor of the artifact handed to it
  -- ([`internal.build.test_worker`]'s `invocation`) and opens the artifact by path, which holds every module of the
  -- tree. A worker that declares `lua` does the same; its children would read what the artifact holds. A worker that
  -- declares `store` is given the real artifact. Any other worker runs on a sealed database
  -- ([`internal.build.test_key`]'s `sealed_for`) and is given no artifact.
  if (effective.nests == true or effective.lua == true) and effective.store and not effective.tool then
    local launched, _ = Proc.relaunch()
    if launched ~= nil and launched.argv[2] == "--artifact" and launched.argv[3] ~= nil then
      -- Given by a grantable path; if that path differs from the runner's path, the worker is passed the grantable
      -- path in `program` too.
      local artifact = confine.grantable(launched.argv[3])
      if artifact ~= launched.argv[3] then program = artifact end
      give(artifact)
    end
  end
  -- A `host` path is refused if [`test_inputs.resolve`] could not give it, or if it is where the sandbox has its own:
  -- in the scratch directory, which the sandbox gives at [`test_sandbox.scratch`], or at /tree,
  -- [`test_sandbox.scratch`] or the directory of [`test_sandbox.held_store`], over which a bind at its own name would
  -- go. A path above any of these is refused too, such as the host's temporary directory, which is above every test's
  -- scratch directory.
  for _, path in ipairs(effective.host) do
    if path:sub(1, 1) == "/" then
      local plain = test_inputs.plain(path)
      -- Check both the path and where it resolves: a link to the host's temporary directory would bind all of it.
      local real = confine.resolution(plain)
      local own_real = confine.resolution(scratch)
      for _, where in ipairs({ plain, real }) do
        for _, own in ipairs({ scratch, own_real, test_sandbox.tree, test_sandbox.scratch,
            Fs.dirname(test_sandbox.held_store) }) do
          local mine = own == scratch or own == own_real
          if refused == "" and where ~= "" and own ~= "" and
              ((mine and Fs.within(where, own)) or Fs.within(own, where)) then
            refused = string.format("Test.policy grant of the host path %q: %s is where its " ..
                "sandbox has %s", path, plain, if mine then "its scratch directory" else own end)
          end
        end
      end
      local held = if effective.store then nil else whole_store(plain) end
      if refused == "" and held ~= nil then
        refused = string.format("Test.policy grant of the host path %q: it holds %s, every module by name, " ..
            "which only a module that declares `store` reads", path, held)
      end
      -- A policy's sandbox has its own /proc. A module that declares the host's /proc is given the sandbox's /proc
      -- there too.
      if plain ~= "/proc" then give(trimmed(path), nil, true) end
    end
  end
  -- Each file above the project is given read-only at its relative path beneath [`parent_place`]. A file the host
  -- lacks is absent, as the test finds ([`test_inputs.resolve`] fails its tests before it starts).
  local above = if #(effective.parent or {}) > 0 then test_inputs.parent_directory(root) else "" end
  for _, relative in ipairs(effective.parent or {}) do
    local source = above .. "/" .. relative
    local held = if effective.store then nil else whole_store(source) end
    if refused == "" and held ~= nil then
      refused = string.format("Test.policy grant of /parent/%s: it holds %s, every module by name, " ..
          "which only a module that declares `store` reads", relative, held)
    end
    -- One host path is bound at one place: a file the plan gives already
    -- (the tree's own, or a `reads` or `host` entry) is not given again.
    if seen[source] == true and refused == "" then
      refused = string.format("Test.policy grant of /parent/%s: %s is given another way " ..
          "(a file of the tree, a `reads` or a `host` entry); a file is bound at one place",
        relative, source)
    end
    give(source, parent_place .. "/" .. relative)
  end
  local writes: mut {string} = { scratch }
  at[scratch] = test_sandbox.scratch
  -- Each host cache the module declares is writable at its own path and created first if it does not exist yet, so a
  -- fresh host has a directory to bind.
  local cache_writes = test_sandbox.cache_writes(effective, environment)
  local made, trouble = caches.make(cache_writes)
  -- Create the worker's own cores here, before the worker is held. A ruleset that keeps the worker from running this
  -- program walks the directories above the program as they exist at that time. If the program is beneath /tmp's name
  -- on the host, a directory created there afterward would run nothing.
  if made then made, trouble = make_own_cores(effective, scratch) end
  for _, path in ipairs(cache_writes) do
    writes[#writes + 1] = path
  end
  -- A path given to read at its own name that a writable cache already holds is not given again on top of the cache.
  -- If bound there, its mount point would be the host's file seen through the cache's bind. Mounting onto a file that
  -- the host replaces with a rename while the mount runs fails with ENOENT (the kernel's lock_mount finds its dentry
  -- unlinked). This program's core and the stamp beside it would fail that way if the cores directory were a writable
  -- cache, because each start writes the stamp until one holds. The cache already provides the path.
  --
  -- The same applies to a path given to read inside another path given to read if the outer bind already shows the
  -- same file at the same place ([`shown_by`]), such as a closure's source beneath a declared tree directory or a
  -- `host` path beneath a system path.
  --
  -- A writable cache inside a path given to read is still mounted onto the host's dentry there. It would hit the same
  -- ENOENT if the host renamed another file over it as a worker starts, which nothing in a run does. Binding the
  -- cache first at a sandbox-owned path and moving it into place would not help: the move locks the same dentry.
  local given_reads: mut {string} = {}
  for _, path in ipairs(reads) do
    local held_by_cache = false
    if at[path] == nil then
      local real = confine.resolution(path)
      for _, cache in ipairs(cache_writes) do
        local cache_real = confine.resolution(cache)
        if Fs.within(path, cache) or (real ~= "" and cache_real ~= "" and
            Fs.within(real, cache_real)) then
          held_by_cache = true
        end
      end
    end
    if not held_by_cache then given_reads[#given_reads + 1] = path end
  end
  reads = {}
  local given: mut {string:boolean} = {}
  for _, path in ipairs(given_reads) do
    given[path] = true
  end
  for _, path in ipairs(given_reads) do
    if runs[path] ~= true and shown_by(path, given, at) then
      at[path] = nil
    else
      reads[#reads + 1] = path
    end
  end
  -- If nothing from the host except files is in the worker's root, its scratch directory lives in the sandbox's own
  -- tmpfs, created by the worker at the same path instead of bound from the host.
  local why_shared = why_shared_scratch(effective, reads)
  local own_scratch = why_shared == ""
  if own_scratch then
    writes = {}
    at[scratch] = nil
  end
  -- This counts only the plan's own paths. Starting the worker adds the sandbox's /proc, the core, and the database,
  -- which [`internal.build.test_policy`]'s `held` counts on the merged policy; [`internal.build.test_key`] refuses a
  -- worker past the maximum.
  local over = math.max(0, #reads + #writes - UNVEIL_MAX)
  -- The worker always has its own network ([`internal.build.test_policy`]). A module declares only loopback
  -- addresses, which that network's loopback carries as the host's loopback would. Keying it is sound because:
  --
  -- - a new network namespace reaches only the worker's own processes, and an abstract unix socket belongs to its
  --   namespace alone (core/process.h's `Sandbox`), so what a test reaches there is what it started; and
  -- - its `lo` carries 127/8, so a connection to a closed port there (127.0.0.1:1, 127.0.0.2:1) is refused as on the
  --   host, and a bind finds no host listener or socket in its way. A test in a worker that also runs other tests of
  --   its module may find one of their connections in TIME_WAIT ([`internal.build.test_key`]'s `relay_for`).
  --
  -- A test that needs a host service on loopback fails, rather than depending on a verdict that service gave.
  return {
    reads = reads,
    writes = writes,
    at = at,
    env = test_sandbox.environment(environment, effective),
    over = over,
    trouble = if refused ~= "" then refused elseif made then "" else "a cache it declares: " .. trouble end,
    program = program,
    runs = runs,
    store = store_at,
    own_scratch = own_scratch,
    why_shared = why_shared,
  }
end

--- Returns a copy of `plan` (made by [`test_sandbox.plan`] for a worker whose scratch directory was `from`) for
--- another worker of the same module (`effective`) whose scratch directory is `scratch`. The paths stay the same,
--- because only the scratch directory depends on the worker. A module's plan is built once per run, because
--- inspecting every path in its closure again is most of what a plan costs. Those paths are assumed to stay as they
--- were for the run: a path that vanishes in the meantime is not dropped from the copy, and the worker's start fails
--- with the mount error, whereas a fresh plan would omit it. The key has moved by then, so no verdict is kept either
--- way. Only a plan with no `trouble` is rebound, and the copy shares nothing with `plan`.
function test_sandbox.rebind(plan: test_sandbox.Plan, from: string, scratch: string,
                             effective: test_inputs.Effective): test_sandbox.Plan
  local reads: mut {string} = {}
  for _, path in ipairs(plan.reads) do
    reads[#reads + 1] = path
  end
  local writes: mut {string} = {}
  for _, path in ipairs(plan.writes) do
    writes[#writes + 1] = if path == from then scratch else path end
  end
  local at: mut {string:string} = {}
  for path, inside in pairs(plan.at) do
    at[if path == from then scratch else path end] = inside
  end
  local env: mut {string:string} = {}
  for name, value in pairs(plan.env) do
    env[name] = value
  end
  local runs: mut {string:boolean} = {}
  for path in pairs(plan.runs) do
    runs[path] = true
  end
  local made, trouble = make_own_cores(effective, scratch)
  return {
    reads = reads,
    writes = writes,
    at = at,
    env = env,
    over = plan.over,
    trouble = if made then "" else "a cache it declares: " .. trouble end,
    program = plan.program,
    runs = runs,
    store = plan.store,
    own_scratch = plan.own_scratch,
    why_shared = plan.why_shared,
  }
end

--- Returns true if a worker allowed to write to `writes` (the host caches its module declares, as `cache_writes`
--- returns them) can be kept from running `programs`, this program itself ([`internal.build.test_hold`]). Returns
--- false if any program is beneath a path in `writes`, by its path or where it resolves (for example, if
--- COSMIC_PORTABLE_CACHE names a directory beneath another cache), because a core extracted there by another cosmic
--- after the worker holds itself could not be run.
function test_sandbox.forbiddable(writes: {string}, programs: {string}): boolean
  for _, path in ipairs(writes) do
    local writable = confine.resolution(path)
    for _, program in ipairs(programs) do
      local real = confine.resolution(program)
      if Fs.within(program, path) or (real ~= "" and writable ~= "" and
          Fs.within(real, writable)) then
        return false
      end
    end
  end
  return true
end

--- Returns a plain explanation of why a sandboxed start failed with `trouble` if the kernel refuses a user namespace,
--- or `trouble` unchanged otherwise. The kernel refuses a user namespace when:
---
--- - no user namespace may be created (ENOSPC: user.max_user_namespaces is 0),
--- - no user namespace is allowed for this user (EPERM or EACCES: a container's seccomp profile or AppArmor's
---   kernel.apparmor_restrict_unprivileged_userns), or
--- - for EPERM, this process is held by a Landlock ruleset, whose domain refuses every mount.
---
--- The Landlock case happens in a run started in a test worker's process whose environment dropped
--- [`confine.held_variable`], which would have named it.
function test_sandbox.refusal(trouble: string): string
  local why: string? = nil
  if trouble:find("No space left on device", 1, true) then
    why = "this host allows no user namespaces (user.max_user_namespaces is 0)"
  elseif trouble:find("Operation not permitted", 1, true) or
      trouble:find("Permission denied", 1, true) then
    why = "this host refuses this user a user namespace (a container's seccomp " ..
      "profile, or kernel.apparmor_restrict_unprivileged_userns)"
    if trouble:find("Operation not permitted", 1, true) then
      why = why .. ", or this process is held by a Landlock ruleset: declare " ..
        "the grant { calls = \"nest\" } in the starting test's Test.policy"
    end
  end
  if why == nil then return trouble end
  return why .. " (" .. trouble .. ")"
end

return test_sandbox
