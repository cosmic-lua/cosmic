--- `cosmic test`'s sandboxed worker (internal/build/test_sandbox.tl): what a
--- worker is given, and how what it reports is put back where the host
--- has it. A worker's whole plan, which reads the program it gives, and
--- what a test run with the switch on sees, end to end, are in
--- internal/build/test_sandbox_tool_test.tl.

local TestInputsFixture = require("internal.build.test_inputs_fixture")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local test_sandbox = require("internal.build.test_sandbox")
local test_sandbox_probe = require("internal.build.test_sandbox_probe")

--- A worker's environment is the pinned variables and the ones its
--- module declares, as the runner's view has them; and TMPDIR is its
--- scratch directory, [`test_sandbox.scratch`], whatever the host's.
local function test_a_worker_is_given_only_the_variables_it_may_read()
  local view = { DECLARED = "d", UNDECLARED = "u", TMPDIR = "/elsewhere", COSMIC_SANDBOX = "must" }
  local inputs = { ...TestInputsFixture.effective({}), env = { TMPDIR = true, DECLARED = true } }
  local env = test_sandbox.environment(view, inputs)
  assert(env["DECLARED"] == "d" and env["UNDECLARED"] == nil)
  assert(env["TMPDIR"] == test_sandbox.scratch)
  assert(env["COSMIC_SANDBOX"] == nil, "only what is pinned or declared is given")
end

--- A worker's zone is UTC, sandboxed or not, whatever the runner's TZ and whatever /etc/localtime names on the
--- host, which a worker run unsandboxed could read; one whose module declares TZ has the runner's, or none.
local function test_a_worker_s_zone_is_utc_unless_it_declares_tz()
  local inputs = TestInputsFixture.effective({})
  assert(test_sandbox.environment({}, inputs)["TZ"] == "UTC")
  assert(test_sandbox.environment({ TZ = "America/Los_Angeles" }, inputs)["TZ"] == "UTC")
  assert(test_sandbox.unenforced_view({ TZ = "America/Los_Angeles" }, inputs)["TZ"] == "UTC")
  assert(test_sandbox.unenforced_environment({}, inputs, "/scratch", "/tree")["TZ"] == "UTC")
  local declared = { ...TestInputsFixture.effective({}), env = { TZ = true } }
  assert(test_sandbox.environment({ TZ = "Europe/Paris" }, declared)["TZ"] == "Europe/Paris")
  assert(test_sandbox.unenforced_view({}, declared)["TZ"] == nil)
end

--- Where the launcher keeps its cores for HOME /root with no
--- XDG_CACHE_HOME: ~/Library/Caches on macOS, ~/.cache elsewhere.
local function root_cores(): string
  if assert(sys.uname()).sysname == "Darwin" then return "/root/Library/Caches/cosmic/cores" end
  return "/root/.cache/cosmic/cores"
end

--- The variables a sandboxed worker may read that name the host, or how
--- the run was started.
local function host_named(): mut {string:boolean}
  return { PATH = true, HOME = true, XDG_CACHE_HOME = true, COSMIC_AUTO_BOOT = true,
    COSMIC_TEST_SANDBOX = true, COSMIC_PORTABLE_CACHE = true }
end

--- Two runs started from other homes, with other PATHs and told otherwise
--- to boot and to sandbox, give a sandboxed worker one environment, so one
--- key: only where this program's core is differs, which a key holds by
--- its kind. Run unsandboxed, the worker has each run's own.
local function test_a_sandboxed_worker_is_not_told_where_or_how_its_run_was_started()
  local inputs = { ...TestInputsFixture.effective({}), env = host_named() }
  local one = { PATH = "/nix/bin:/usr/bin", HOME = "/root" }
  local other = { PATH = "/opt/bin", HOME = "/home/dev", XDG_CACHE_HOME = "/var/cache/dev",
    COSMIC_AUTO_BOOT = "0", COSMIC_TEST_SANDBOX = "1" }
  local first, second = test_sandbox.environment(one, inputs), test_sandbox.environment(other, inputs)
  for name in pairs(host_named()) do
    if name ~= "COSMIC_PORTABLE_CACHE" then
      assert(first[name] == second[name], name .. ": " .. tostring(first[name]) .. " and " .. tostring(second[name]))
    end
  end
  assert(first["PATH"] == test_sandbox.path and first["HOME"] == test_sandbox.scratch .. "/home")
  -- A module that does not declare PATH has none, whatever the runner's.
  local undeclared = { ...TestInputsFixture.effective({}), env = { HOME = true } }
  assert(test_sandbox.environment(one, undeclared)["PATH"] == nil)
  assert(first["XDG_CACHE_HOME"] == nil and first["COSMIC_TEST_SANDBOX"] == nil)
  assert(first["COSMIC_AUTO_BOOT"] == "0")
  -- The core is where each host has it, and the worker is told.
  assert(first["COSMIC_PORTABLE_CACHE"] == root_cores(), tostring(first["COSMIC_PORTABLE_CACHE"]))
  assert(second["COSMIC_PORTABLE_CACHE"] == "/var/cache/dev/cosmic/cores", tostring(second["COSMIC_PORTABLE_CACHE"]))
  local unenforced = test_sandbox.unenforced_view(other, inputs)
  assert(unenforced["PATH"] == "/opt/bin" and unenforced["COSMIC_TEST_SANDBOX"] == "1")
end

--- Run unsandboxed, a worker of a module that declares no host cache has
--- a home of its own too: its key holds the sandbox's fixed one, so a
--- run from another home or scratch directory keys it alike, and it is
--- given one beneath its own scratch directory. It finds this program's
--- core where the host has it. One that declares a host cache keeps the
--- runner's home.
local function test_an_unenforced_worker_has_a_home_of_its_own()
  local inputs = { ...TestInputsFixture.effective({}), env = host_named() }
  local one = { HOME = "/root" }
  local other = { HOME = "/home/dev", XDG_CACHE_HOME = "/var/cache/dev" }
  local first, second = test_sandbox.unenforced_view(one, inputs), test_sandbox.unenforced_view(other, inputs)
  assert(first["HOME"] == test_sandbox.scratch .. "/home" and second["HOME"] == first["HOME"])
  assert(first["XDG_CACHE_HOME"] == nil and second["XDG_CACHE_HOME"] == nil)
  assert(first["COSMIC_PORTABLE_CACHE"] == root_cores(), tostring(first["COSMIC_PORTABLE_CACHE"]))
  assert(second["COSMIC_PORTABLE_CACHE"] == "/var/cache/dev/cosmic/cores",
    tostring(second["COSMIC_PORTABLE_CACHE"]))
  local env = test_sandbox.unenforced_environment(other, inputs, "/host/scratch", "/host/tree")
  assert(env["HOME"] == "/host/scratch/home" and env["XDG_CACHE_HOME"] == nil, tostring(env["HOME"]))
  local cached = { ...TestInputsFixture.effective({}), env = host_named(), caches = { "zig" } }
  local kept = test_sandbox.unenforced_environment(other, cached, "/host/scratch", "/host/tree")
  assert(kept["HOME"] == "/home/dev" and kept["XDG_CACHE_HOME"] == "/var/cache/dev")
  assert(test_sandbox.unenforced_view(other, cached)["HOME"] == "/home/dev")
  -- Even where the runner's own home is the fixed one (a run nested in a
  -- sandboxed worker): it is the declaration that decides, not the value.
  local nested = { HOME = test_sandbox.scratch .. "/home" }
  assert(test_sandbox.unenforced_environment(nested, cached, "/host/scratch", "/host/tree")["HOME"] ==
      nested["HOME"])
end

--- A module that declares a host cache finds it by the host's home, which
--- its worker is given as the runner has it.
local function test_a_worker_that_declares_a_cache_has_the_hosts_home()
  local inputs = { ...TestInputsFixture.effective({}), env = host_named(), caches = { "zig" } }
  local env = test_sandbox.environment({ HOME = "/home/dev", XDG_CACHE_HOME = "/var/cache/dev", PATH = "/opt/bin" },
    inputs)
  assert(env["HOME"] == "/home/dev" and env["XDG_CACHE_HOME"] == "/var/cache/dev")
  assert(env["PATH"] == test_sandbox.path and env["COSMIC_PORTABLE_CACHE"] == nil)
end

--- Run unsandboxed, a worker that declares the `bootstrap` cache has
--- the host's cores, not the sandbox's own, whose path no host has: a
--- compiler internal/build/c/init.tl confines to them would not start.
local function test_an_unenforced_worker_has_the_hosts_cores()
  local inputs = { ...TestInputsFixture.effective({}), caches = { "bootstrap" } }
  local sandboxed = test_sandbox.environment({ PATH = "/bin" }, inputs)
  assert(sandboxed["COSMIC_PORTABLE_CACHE"] ~= nil)
  local env = test_sandbox.unenforced_environment({ PATH = "/bin" }, inputs, "/host/scratch", "/host/tree")
  assert(env["TMPDIR"] == "/host/scratch" and env["COSMIC_PORTABLE_CACHE"] == nil,
    tostring(env["COSMIC_PORTABLE_CACHE"]))
  local named = test_sandbox.unenforced_environment({ COSMIC_PORTABLE_CACHE = "/host/cores" },
    inputs, "/host/scratch", "/host/tree")
  assert(named["COSMIC_PORTABLE_CACHE"] == "/host/cores", tostring(named["COSMIC_PORTABLE_CACHE"]))
end

--- A sandboxed worker is given a host cache only in the tree this program was
--- built from, since later runs execute what a cache holds; with no sandbox
--- nothing holds it from one, and a module that declares none is never refused.
local function test_only_the_programs_own_tree_is_given_a_host_cache()
  local refused = test_sandbox.foreign_caches({ "zig", "bootstrap" }, true, false)
  assert(refused:find("Test.policy grant of /cache/zig: ", 1, true) == 1 and refused:find("to fix: ", 1, true) ~= nil, refused)
  assert(test_sandbox.foreign_caches({ "zig" }, true, true) == "")
  assert(test_sandbox.foreign_caches({ "zig" }, false, false) == "")
  assert(test_sandbox.foreign_caches({}, true, false) == "")
end

--- A failure to start a sandbox where the kernel refuses a user
--- namespace is said plainly, naming why; any other is as it was.
local function test_a_refused_user_namespace_is_said_plainly()
  local none = test_sandbox.refusal("start: No space left on device")
  assert(none:find("allows no user namespaces", 1, true) and
      none:find("No space left on device", 1, true), none)
  for _, errno in ipairs({ "Operation not permitted", "Permission denied" }) do
    local refused = test_sandbox.refusal("start: " .. errno)
    assert(refused:find("refuses this user a user namespace", 1, true), refused)
    -- A Landlock domain, which a test worker's process may be held by,
    -- refuses a mount EPERM alone.
    assert((refused:find("held by a Landlock ruleset: declare the grant { calls = \"nest\" } in the " ..
        "starting test's Test.policy", 1, true) ~= nil) == (errno == "Operation not permitted"),
      refused)
  end
  assert(test_sandbox.refusal("start: Bad address") == "start: Bad address")
end

--- A worker that may write where this program is -- the cores a
--- portable cosmic extracts, in the `bootstrap` cache -- cannot be kept
--- from running it, by its name or through a link; one that writes
--- elsewhere can.
local function test_a_worker_that_writes_where_the_program_is_cannot_be_held(tmp: string)
  local cores = tmp .. "/cache/cores"
  assert(Fs.mkdirs(cores))
  assert(Fs.write(cores .. "/core", "c"))
  assert(Fs.symlink(cores .. "/core", tmp .. "/link"))
  assert(test_sandbox.forbiddable({ tmp .. "/elsewhere" }, { cores .. "/core" }))
  assert(test_sandbox.forbiddable({}, { cores .. "/core" }))
  assert(not test_sandbox.forbiddable({ tmp .. "/cache" }, { cores .. "/core" }))
  assert(not test_sandbox.forbiddable({ tmp .. "/cache" }, { tmp .. "/link" }))
end

local function test_only_a_granted_noexec_capability_supplies_its_environment()
  local inputs = { ...TestInputsFixture.effective({}), env = { COSMIC_TEST_NOEXEC = true, TMPDIR = true } }
  local host = { COSMIC_TEST_NOEXEC = "/forged", TMPDIR = "/host" }
  assert(test_sandbox.environment(host, inputs)["COSMIC_TEST_NOEXEC"] == nil)
  inputs.noexec = true
  assert(test_sandbox.environment(host, inputs)["COSMIC_TEST_NOEXEC"] == nil)
  inputs.noexec_ready = true
  local granted = test_sandbox.environment(host, inputs)
  assert(granted["COSMIC_TEST_NOEXEC"] == "/noexec")
  assert(granted["TMPDIR"] == test_sandbox.scratch)
  assert(test_sandbox.unenforced_view(host, inputs)["COSMIC_TEST_NOEXEC"] == nil)
  assert(test_sandbox.unenforced_environment(host, inputs, "/scratch", "/tree")["COSMIC_TEST_NOEXEC"] == nil)
end

local function test_noexec_does_not_probe_an_ordinary_or_unsandboxed_worker()
  local inputs = TestInputsFixture.effective({})
  local known: mut {string:string} = {}
  test_sandbox_probe.resolve_noexec(inputs, true, known)
  assert(inputs.noexec_ready ~= true and next(known) == nil)
  inputs.noexec = true
  test_sandbox_probe.resolve_noexec(inputs, false, known)
  assert(inputs.noexec_ready ~= true and next(known) == nil)
  assert(assert(inputs.noexec_trouble):find("requires a Linux filesystem sandbox", 1, true))
end
