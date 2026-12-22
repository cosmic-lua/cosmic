--- How a test starts this very program ([`Test.cosmic`], [`Proc.relaunch_command`]) and what it hands it
--- ([`Test.environment`]).

local Array = require("cosmic.array")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Failure = require("cosmic.failure")
local Proc = require("cosmic.proc")
local Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")

--- What `cosmic` copies is this process's environment, which for a
--- worker is the variables it declares and the pinned ones, and what it
--- starts is this very program, which reads its own command line in /proc.
Test.policy{
  profiles = { "cosmic", "proc" },
}

--- Swaps [`Proc.relaunch`] for one returning `relaunch` while `fn` runs:
--- where it is nil, `trouble`, or else no artifact.
local function relaunching(relaunch: Proc.Relaunch?, fn: function(), failure?: Failure)
  local real = Proc.relaunch
  Proc.relaunch = function(): (Proc.Relaunch) | (nil, Failure) -- checked: field_fixed
    if relaunch == nil then return nil, failure or Failure.new(Proc.NO_ARTIFACT) end
    return relaunch
  end
  local ok, trouble = pcall(function(): string
    fn()
    return ""
  end)
  Proc.relaunch = real -- checked: field_fixed
  assert(ok, tostring(trouble))
end

--- `cosmic` starts the core the relaunch names with its arguments and
--- the program's after them, or, with no artifact to relaunch, the
--- program itself; either way without the startup test's handshake.
local function test_cosmic_starts_the_relaunch_or_else_the_executable()
  relaunching({ argv = { "/cache/core-x", "--artifact", "/tree/o/bin/cosmic" }, env = {},
    fds = {} }, function()
      local argv = Test.cosmic({ "test", "--all" }).argv
      assert(table.concat(argv, " ") == "/cache/core-x --artifact /tree/o/bin/cosmic test --all",
        table.concat(argv, " "))
    end)
  relaunching(nil, function()
    local started = Test.cosmic({ "-e", "" }, { timeout_ns = Child.FOREVER, env = { HOME = "/home",
      COSMIC_PORTABLE_STARTUP_TEST_READY = "r", COSMIC_PORTABLE_STARTUP_TEST_GO = "g" },
      fds = { [3] = 1 } })
    local argv = started.argv
    assert(#argv == 3 and argv[1] == assert(Proc.executable()) and argv[2] == "-e" and
        argv[3] == "", table.concat(argv, " "))
    local env = assert(started.options.env)
    assert(env["HOME"] == "/home" and env["COSMIC_PORTABLE_STARTUP_TEST_READY"] == nil and
        env["COSMIC_PORTABLE_STARTUP_TEST_GO"] == nil)
    assert(assert(started.options.fds)[3] == 1 and next(assert(started.options.fds), 3) == nil)
  end)
  -- And this very program's: its relaunch where it has one.
  local relaunch, _ = Proc.relaunch()
  local argv = Test.cosmic({ "x" }).argv
  local lead = if relaunch ~= nil then relaunch.argv else { assert(Proc.executable()) } end
  assert(#argv == #lead + 1 and argv[#argv] == "x", table.concat(argv, " "))
  for i, word in ipairs(lead) do
    assert(argv[i] == word, table.concat(argv, " "))
  end
end

--- `cosmic` adds the relaunch's variables to the environment the
--- caller gives, in a copy, or to the whole of this process's where it
--- gives none, and takes out the startup test's handshake either way;
--- the relaunch's descriptors go beside the caller's, and one the
--- caller names already raises; every other option is the caller's,
--- and the caller's tables are left as they were.
local function test_cosmic_adds_the_relaunch_to_a_copy_of_the_options()
  local relaunch: Proc.Relaunch = { argv = { "/cache/core-x", "--artifact", "/a" },
    env = { COSMIC_PORTABLE_ARTIFACT = "/a", SHARED = "relaunch" },
    fds = { [254] = 7, [255] = 8 } }
  relaunching(relaunch, function()
    local env: {string:string} = { HOME = "/home", SHARED = "caller",
      COSMIC_PORTABLE_STARTUP_TEST_READY = "r", COSMIC_PORTABLE_STARTUP_TEST_GO = "g" }
    local fds: {integer:integer | string} = { [3] = 1, [4] = "capture" }
    local sandbox: Child.Sandbox = { offline = true }
    -- The fields of [`Child.Options`] a plain start takes, so one the copy drops fails.
    local given: Child.Options = { env = env, cwd = "/somewhere", stdin = "stream", input = "bytes",
      stdout = "capture", stderr = "stdout", fds = fds, capture_limit = 9,
      process_group = true, ends_with_parent = true, timeout_ns = Clock.ms(5), grace_ns = 3, sandbox = sandbox,
      relay_log = 5 }
    local opts = Test.cosmic({}, given).options
    assert(opts.env ~= env and opts.fds ~= fds, "the caller's tables are copied")
    assert(assert(opts.env)["HOME"] == "/home" and assert(opts.env)["COSMIC_PORTABLE_ARTIFACT"] == "/a" and
        assert(opts.env)["SHARED"] == "relaunch")
    assert(assert(opts.env)["COSMIC_PORTABLE_STARTUP_TEST_READY"] == nil and
        assert(opts.env)["COSMIC_PORTABLE_STARTUP_TEST_GO"] == nil)
    assert(assert(opts.fds)[3] == 1 and assert(opts.fds)[4] == "capture" and assert(opts.fds)[254] == 7 and
        assert(opts.fds)[255] == 8)
    assert(opts.cwd == "/somewhere" and opts.stdin == "stream" and opts.stdout == "capture" and
        opts.input == "bytes" and opts.stderr == "stdout" and opts.capture_limit == 9 and opts.process_group == true and
        opts.ends_with_parent == true and opts.timeout_ns == Clock.ms(5) and opts.sandbox == sandbox and
        opts.relay_log == 5 and opts.grace_ns == 3)
    assert(given.env == env and given.fds == fds)
    assert(env["SHARED"] == "caller" and env["COSMIC_PORTABLE_ARTIFACT"] == nil and
        env["COSMIC_PORTABLE_STARTUP_TEST_READY"] == "r" and env["COSMIC_PORTABLE_STARTUP_TEST_GO"] == "g")
    assert(fds[254] == nil and fds[255] == nil)
    -- A descriptor the relaunch hands the core its artifact as, named
    -- by the caller too, raises rather than being dropped.
    Test.raises(function()
      Test.cosmic({}, { timeout_ns = Child.FOREVER, fds = { [254] = "capture" } })
    end, "descriptor 254")
    -- No environment given: this process's whole, which a child given
    -- none would have inherited, with the relaunch's added. A worker's
    -- is the variables it declares and the pinned ones; TMPDIR is
    -- always among them.
    local whole = Test.cosmic({ "x" }).options
    local own = Env.all()
    assert(Env.get("TMPDIR") ~= nil, "the worker's environment is empty")
    for name, value in pairs(own) do
      if name ~= "COSMIC_PORTABLE_STARTUP_TEST_READY" and name ~= "COSMIC_PORTABLE_STARTUP_TEST_GO" and
          relaunch.env[name] == nil then
        assert(assert(whole.env)[name] == value, name)
      end
    end
    for name, value in pairs(relaunch.env) do
      assert(assert(whole.env)[name] == value, name)
    end
    assert(assert(whole.env)["COSMIC_PORTABLE_STARTUP_TEST_READY"] == nil and
        assert(whole.env)["COSMIC_PORTABLE_STARTUP_TEST_GO"] == nil)
    assert(assert(whole.fds)[254] == 7 and assert(whole.fds)[255] == 8)
  end)
end

--- This very program, started as `cosmic` says, starts with an empty
--- environment on the core the relaunch names: not the one a launcher
--- given no cache home would find or unpack elsewhere.
local function test_cosmic_starts_this_program_with_no_environment(tmp: string)
  local started = Test.cosmic({ "-e", [[
local Fs = require("cosmic.fs")
local cmdline, _ = Fs.read("/proc/self/cmdline")
if cmdline ~= nil then print(cmdline:match("^[^%z]*")) else print("") end
]] }, { env = {}, cwd = tmp, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) })
  local r = assert(Child.run(started.argv, started.options))
  assert(r.ok, tostring(r.stdout) .. tostring(r.stderr))
  local relaunch = Test.relaunch()
  if not assert(Fs.status("/proc/self/cmdline")).exists then
    Test.skip("this host has no /proc/self/cmdline")
  end
  local program = Array.at(relaunch.argv, 1)
  assert(r.stdout == program .. "\n", tostring(r.stdout) .. " is no relaunch of " .. program)
end

--- Under a policy `cosmic` is the command line a policy start takes,
--- which relaunches the program itself: the path it is started by and
--- the arguments, the policy and the caller's descriptors alone, no
--- environment, and no word or descriptor of the relaunch.
local function test_cosmic_under_a_policy_leaves_the_relaunch_to_the_start()
  local relaunch: Proc.Relaunch = { argv = { "/cache/core-x", "--database", "/db" },
    env = { COSMIC_PORTABLE_ARTIFACT = "/a" }, fds = { [254] = 7 } }
  relaunching(relaunch, function()
    local policy: Sandbox.Policy = {}
    local started = Test.cosmic({ "-e", "x" }, { timeout_ns = Child.FOREVER, policy = policy, cwd = "/w",
      fds = { [3] = 1 } })
    local argv = started.argv
    assert(#argv == 3 and argv[1] == assert(Proc.executable()) and argv[2] == "-e" and
        argv[3] == "x", table.concat(argv, " "))
    local opts = started.options
    assert(opts.policy == policy and opts.cwd == "/w")
    assert(opts.env == nil, "the policy's env and set_env are the whole environment")
    -- Layers alone are held as a policy is, and carried to the start.
    local layers: {Sandbox.Policy} = { policy }
    local layered = Test.cosmic({ "-e", "x" }, { timeout_ns = Child.FOREVER, layers = layers })
    assert(layered.options.layers == layers and layered.options.env == nil and #layered.argv == 3,
      table.concat(layered.argv, " "))
    assert(assert(opts.fds)[3] == 1 and assert(opts.fds)[254] == nil)
    -- The relaunch's descriptors are not this start's to refuse.
    assert(assert(Test.cosmic({}, { timeout_ns = Child.FOREVER, policy = policy, fds = { [254] = "capture" } }).options.fds)[254] ==
        "capture")
    -- Child.start refuses an env beside a policy; so does this, rather than drop it.
    Test.raises(function()
      Test.cosmic({}, { timeout_ns = Child.FOREVER, policy = policy, env = { A = "1" } })
    end, "env beside a policy")
  end)
  -- Without a policy the relaunch is still there.
  relaunching(relaunch, function()
    local started = Test.cosmic({ "-e", "x" })
    assert(started.argv[1] == "/cache/core-x" and started.argv[2] == "--database")
    assert(started.options.env ~= nil and assert(started.options.fds)[254] == 7)
  end)
end

--- [`Proc.relaunch_command`]'s answer, raising where it failed.
local function relaunched(words: {string}, env?: {string:string}, fds?: {integer:integer | string}, script?: boolean,
                          held?: boolean): {string}, {string:string}?, {integer:integer | string}, string?
  local argv, found_env, found_fds, cwd = Proc.relaunch_command(words, env, fds, script, held)
  if argv == nil then error(tostring(found_env), 2) end
  return argv, found_env, found_fds, cwd
end

--- [`Proc.relaunch_command`] puts a source run's script between the
--- relaunch's words and the caller's, and starts the child where the
--- program started unless the caller leaves the script out, as
--- [`Test.cosmic`] does; a built program's command line has no script
--- and names no directory.
local function test_relaunch_command_runs_a_source_run_s_script_again()
  local relaunch: Proc.Relaunch = { argv = { "/cache/core-x", "--artifact", "/a" },
    env = { COSMIC_PORTABLE_ARTIFACT = "/a" }, fds = { [254] = 7 }, cwd = "/tree", script = "/tree/main.tl" }
  relaunching(relaunch, function()
    local argv, env, fds, cwd = relaunched({ "serve", "--port", "1" }, {})
    assert(table.concat(argv, " ") == "/cache/core-x --artifact /a /tree/main.tl serve --port 1",
      table.concat(argv, " "))
    assert(cwd == "/tree" and assert(env)["COSMIC_PORTABLE_ARTIFACT"] == "/a" and fds[254] == 7)
    -- Without the script, the command starts cosmic itself: Test.cosmic's.
    local bare, _, _, bare_cwd = relaunched({ "x" }, {}, nil, false)
    assert(table.concat(bare, " ") == "/cache/core-x --artifact /a x" and bare_cwd == nil, table.concat(bare, " "))
    local tested = Test.cosmic({ "x" })
    assert(table.concat(tested.argv, " ") == "/cache/core-x --artifact /a x" and tested.options.cwd == nil,
      table.concat(tested.argv, " "))
    -- Held, the start relaunches the executable: the script still leads the words.
    local held = relaunched({ "x" }, nil, nil, nil, true)
    assert(#held == 3 and held[1] == assert(Proc.executable()) and held[2] == "/tree/main.tl" and held[3] == "x",
      table.concat(held, " "))
  end)
  local built: Proc.Relaunch = { argv = { "/cache/core-x", "--artifact", "/a" }, env = {}, fds = {}, cwd = "/tree" }
  relaunching(built, function()
    local argv, _, _, cwd = relaunched({ "x" }, {})
    assert(table.concat(argv, " ") == "/cache/core-x --artifact /a x" and cwd == nil, table.concat(argv, " "))
  end)
end

--- [`Proc.relaunch_command`] adds the relaunch's environment and
--- descriptors to the caller's and refuses a descriptor of the
--- relaunch's; held, the command is [`Proc.executable`]'s, with no
--- environment, the caller's descriptors alone and the script's directory.
local function test_relaunch_command_adds_the_relaunch_s_env_and_fds_and_holds_a_policy_start()
  local relaunch: Proc.Relaunch = { argv = { "/cache/core-x", "--artifact", "/a" },
    env = { COSMIC_PORTABLE_ARTIFACT = "/a" }, fds = { [254] = 7 }, cwd = "/tree", script = "/tree/main.tl" }
  relaunching(relaunch, function()
    local _, env, fds = relaunched({}, { A = "1" }, { [3] = 1 })
    assert(assert(env)["A"] == "1" and assert(env)["COSMIC_PORTABLE_ARTIFACT"] == "/a")
    assert(fds[3] == 1 and fds[254] == 7)
    Test.raises(function()
      local _, _ = Proc.relaunch_command({}, {}, { [254] = "capture" })
    end, "descriptor 254")
    local held, held_env, held_fds, held_cwd = relaunched({ "x" }, nil, { [254] = "capture" }, nil, true)
    assert(table.concat(held, " ") == assert(Proc.executable()) .. " /tree/main.tl x", table.concat(held, " "))
    assert(held_env == nil and held_cwd == "/tree")
    assert(held_fds[254] == "capture" and next(held_fds, 254) == nil)
    local bare, _, _, bare_cwd = relaunched({ "x" }, nil, nil, false, true)
    assert(#bare == 2 and bare[2] == "x" and bare_cwd == nil, table.concat(bare, " "))
    Test.raises(function()
      local _, _ = Proc.relaunch_command({}, {}, nil, nil, true)
    end, "env beside a policy")
  end)
end

--- With no artifact to relaunch the command line starts the executable,
--- and the environment is the caller's or this process's whole; any
--- other failure of [`Proc.relaunch`] is returned.
local function test_relaunch_command_falls_back_only_where_there_is_no_artifact()
  relaunching(nil, function()
    local argv, env, fds = relaunched({ "-e", "" }, { A = "1" })
    assert(#argv == 3 and argv[1] == assert(Proc.executable()) and argv[2] == "-e", table.concat(argv, " "))
    assert(assert(env)["A"] == "1" and next(assert(env), "A") == nil)
    assert(next(fds) == nil)
  end)
  relaunching(nil, function()
    local argv, trouble = Proc.relaunch_command({})
    assert(argv == nil and trouble.errno == sys.ENOENT, tostring(trouble))
    Test.raises(function() Test.cosmic({}) end, "test: cosmic: ")
  end, Failure.system(sys.ENOENT))
end

--- The command line, environment and descriptors [`Proc.relaunch_command`]
--- makes start this same program, with the caller's environment and the relaunch's.
local function test_relaunch_command_starts_this_same_program(tmp: string)
  local _ = Test.relaunch()
  local given: mut {string:string} = {}
  for name, value in pairs(Test.environment()) do
    given[name] = value
  end
  given["RELAUNCH_WORD"] = "again"
  local chunk = 'local Proc = require("cosmic.proc") local Env = require("cosmic.env") ' ..
    'print(assert(Env.get("RELAUNCH_WORD")), (assert(Proc.executable())))'
  local argv, env, fds = relaunched({ "-e", chunk }, given)
  local r = assert(Child.run(argv, { env = env, fds = fds, cwd = tmp,
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) }))
  assert(r.ok, tostring(r.stderr))
  assert(r.stdout == "again\t" .. assert(Proc.executable()) .. "\n", tostring(r.stdout))
end

--- `environment` passes on each of `runtime_environment` this process
--- has, and no other but COSMIC_TEST_LAUNCHER and COSMIC_TEST_SEALING (which no key holds), with
--- TMPDIR the running test's own directory.
local function test_environment_names_the_test_s_own_directory(tmp: string)
  local env = Test.environment()
  assert(env["TMPDIR"] == tmp, tostring(env["TMPDIR"]) .. " is not " .. tmp)
  local kept: mut {string:boolean} = {}
  for _, name in ipairs(Test.runtime_environment) do
    kept[name] = true
  end
  kept["COSMIC_TEST_LAUNCHER"] = true
  kept["COSMIC_TEST_SEALING"] = true
  for name, _ in pairs(env) do
    assert(kept[name] == true, name .. " is no runtime variable")
  end
  -- A fresh table each call, which the caller may change.
  env["TMPDIR"] = "/elsewhere"
  assert(Test.environment()["TMPDIR"] == tmp)
end
