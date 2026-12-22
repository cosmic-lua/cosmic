--- End to end: what a module of a project requires of the host
--- ([`Test.policy`]'s `requires`) decides, before any worker starts,
--- whether its tests run, are skipped, are not applicable or fail, in the
--- summary and the listing of the `cosmic test` that ran them. A module
--- whose requirement is absent is never loaded, is keyed by none and keeps no
--- verdict; one whose requirements are present runs under a key that holds
--- what the host reported. Each run here is unsandboxed
--- (COSMIC_TEST_SANDBOX=0), so it means the same on every host, and a
--- held run (COSMIC_SANDBOX=must, COSMIC_CI_REQUIRE_SANDBOX=1) fails only
--- for an absence its leg promised (COSMIC_TEST_PROMISES).

local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Clock = require("cosmic.clock")
local nested = require("internal.build.nested_test_fixture")

--- The program itself, which its tests start.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

--- A project with a module that requires a file of the host, `tool` in its
--- root, and two tests that pass.
local function project(tmp: string): string
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  return root
end

--- A directory of the host outside the project's tree, for what a module requires.
local function outside(tmp: string): string
  assert(Fs.mkdirs(tmp .. "/host"))
  return tmp .. "/host"
end

--- Writes the module `name`, which requires `file` and grants it.
local function module(root: string, name: string, file: string, extra?: string)
  assert(Fs.write(root .. "/" .. name .. "_test.tl", 'local Test = require("cosmic.test")\n' ..
      'Test.policy { grants = { { path = "' .. file .. '", letters = "r" } }, ' ..
      'requires = { "path:' .. file .. '" } }\n' ..
      "local function test_passes() assert(true) end\n" ..
      "local function test_passes_too() assert(true) end\n" .. (extra or "")))
end

--- What `cosmic test` in `root` printed and its status, run unsandboxed
--- with `extra` set in its environment.
local function run(root: string, extra?: {string:string}): string, integer
  local ran = nested.run({}, { cwd = root, set = extra, timeout_ns = Clock.seconds(90),
    unset = { "COSMIC_SANDBOX", "COSMIC_CI_REQUIRE_SANDBOX", "COSMIC_TEST_PROMISES", "COSMIC_TEST_LEG" } })
  local code = ran.result.code
  assert(code ~= nil, "a signal ended the run: " .. tostring(ran.result.signal))
  return ran.text, code
end

--- A present requirement lets the module run, under a key that holds the
--- result: the file's bytes moving runs the tests again, and the same bytes
--- stand.
local function test_a_present_requirement_runs_and_its_answer_keys_the_verdict(tmp: string)
  local root = project(tmp)
  local file = outside(tmp) .. "/tool"
  module(root, "prog", file)
  assert(Fs.write(file, "one\n"))
  local out, code = run(root)
  assert(code == 0, out)
  assert(out:find("2 tests passed in 1 module; 2 ran, 0 stood, ", 1, true), out)
  assert(not out:find("skipped", 1, true) and not out:find("n/a", 1, true), out)
  out, code = run(root)
  assert(code == 0, out)
  assert(out:find("; 0 ran, 2 stood, ", 1, true), out)
  assert(Fs.write(file, "two\n"))
  out, code = run(root)
  assert(code == 0, out)
  assert(out:find("; 2 ran, 0 stood, ", 1, true), out)
end

--- An absent file skips the module's tests without loading it, keeps no
--- verdict, and no held run fails for it: it is the host's, which no leg
--- has promised.
local function test_an_absent_path_skips_the_module_and_keeps_no_verdict(tmp: string)
  local root = project(tmp)
  module(root, "prog", outside(tmp) .. "/absent", 'error("a module with an absent requirement must not load")\n')
  for _, extra in ipairs({ {}, {}, { COSMIC_SANDBOX = "must" }, { COSMIC_CI_REQUIRE_SANDBOX = "1" } }) do -- checked: literal_needs_type*2
    local out, code = run(root, extra)
    assert(code == 0, out)
    assert(out:find("test: SKIP  prog_test: 2 tests, requires path:" .. outside(tmp) .. "/absent: ", 1, true), out)
    assert(out:find("2 tests passed in 1 module; 2 ran, 0 stood, 2 skipped ", 1, true), out)
    assert(not out:find("must not load", 1, true), out)
  end
end

--- A requirement the platform never has makes the module not applicable:
--- counted apart from skipped, listed `N/A`, kept as no verdict, and no run
--- fails for it. COSMIC_TEST_PLATFORM=other makes the platform one with no
--- portable artifact and none of Linux's requirements, which no host is.
local function test_a_requirement_the_platform_lacks_is_not_applicable(tmp: string)
  local root = project(tmp)
  assert(Fs.write(root .. "/artifact_test.tl", [[
local Test = require("cosmic.test")
Test.policy { requires = { "portable" } }
local function test_a() assert(true) end
local function test_b() assert(true) end
error("a module that is not applicable must not load")
]]))
  assert(Fs.write(root .. "/plain_test.tl", [[
local function test_c() assert(true) end
]]))
  for i, extra in ipairs({ {}, {}, { COSMIC_SANDBOX = "must" }, { COSMIC_CI_REQUIRE_SANDBOX = "1" } }) do -- checked: literal_needs_type*2
    extra["COSMIC_TEST_PLATFORM"] = "other"
    local out, code = run(root, extra)
    assert(code == 0, out)
    assert(out:find("test: N/A  artifact_test: 2 tests, requires portable: portable: this platform has none\n", 1, true), out)
    -- The module that applies runs once and then stands (a held run is keyed
    -- apart, and runs); the other has no verdict to stand on.
    if i <= 2 then
      assert(out:find("3 tests passed in 2 modules; " .. (if i == 1 then "1 ran, 0 stood" else "0 ran, 1 stood" end) .. ", ",
        1, true), out)
    end
    assert(out:find(", 2 n/a (this platform has none of what they check), ", 1, true), out)
    assert(not out:find("skipped", 1, true) and not out:find("must not load", 1, true), out)
  end
end

--- `env:` follows the run: without the variable the module is not
--- applicable and never loads; with it the module runs, and its worker
--- sees the variable. A variable the runner holds but gives no worker
--- (SHLVL, of its own launch) is absent for it.
local function test_an_env_requirement_runs_only_where_the_run_sets_it(tmp: string)
  local root = project(tmp)
  assert(Fs.write(root .. "/fixture_test.tl", [[
local Test = require("cosmic.test")
local Env = require("cosmic.env")
Test.policy { env = { "COSMIC_FIXTURE_DEMO" }, requires = { "env:COSMIC_FIXTURE_DEMO" } }
assert(Env.get("COSMIC_FIXTURE_DEMO") == "given", "the worker was not given the variable")
local function test_a() assert(true) end
local function test_b() assert(true) end
]]))
  local out, code = run(root)
  assert(code == 0, out)
  assert(out:find("test: N/A  fixture_test: 2 tests, requires env:COSMIC_FIXTURE_DEMO: " ..
      "this run's environment has no COSMIC_FIXTURE_DEMO\n", 1, true), out)
  assert(out:find(", 2 n/a (this platform has none of what they check), ", 1, true), out)
  assert(Fs.write(root .. "/kept_test.tl", [[
local Test = require("cosmic.test")
Test.policy { env = { "SHLVL" }, requires = { "env:SHLVL" } }
local function test_c() assert(true) end
error("a module whose variable no worker is given must not load")
]]))
  out, code = run(root, { COSMIC_FIXTURE_DEMO = "given", SHLVL = "2" })
  assert(code == 0, out)
  assert(out:find("3 tests passed in 2 modules; 2 ran, 0 stood, 1 n/a ", 1, true), out)
  assert(out:find("test: N/A  kept_test: 1 test, requires env:SHLVL: ", 1, true), out)
  assert(not out:find("must not load", 1, true), out)
end

--- A probe that cannot tell (a file the run may not read) fails the modules
--- that name it, saying why, and the rest of the run goes on.
local function test_a_probe_that_raises_fails_its_modules_alone(tmp: string)
  if sys.getuid() == 0 then
    Test.skip("this process is root, which reads any file: nothing to refuse")
    return
  end
  local root = project(tmp)
  local file = outside(tmp) .. "/closed"
  assert(Fs.write(file, "x\n"))
  assert(Fs.chmod(file, 0))
  module(root, "closed", file)
  assert(Fs.write(root .. "/plain_test.tl", "local function test_c() assert(true) end\n"))
  local out, code = run(root)
  assert(code ~= 0, out)
  assert(out:find("FAIL  closed_test test_passes: ", 1, true) and
      out:find("the probe of what it requires of the host failed: host_requires: ", 1, true), out)
  assert(out:find("2 of 3 tests failed", 1, true), out)
  assert(not out:find("FAIL  plain_test", 1, true), out)
end

--- A name the table does not have fails the build, naming the rule, and
--- nothing runs; a Linux-class name does not.
local function test_an_unknown_requirement_fails_the_build_and_a_linux_one_does_not(tmp: string)
  local root = project(tmp)
  assert(Fs.write(root .. "/typo_test.tl", 'local Test = require("cosmic.test")\n' ..
      'Test.policy { requires = { "sandbxo" } }\nlocal function test_a() assert(true) end\n'))
  local out, code = run(root)
  assert(code ~= 0, out)
  assert(out:find("unknown requirement \"sandbxo\"", 1, true), out)
  assert(not out:find("test: %d+ tests? passed in "), out)
  assert(Fs.write(root .. "/typo_test.tl", 'local Test = require("cosmic.test")\n' ..
      'Test.policy { requires = { "nest", "proc" } }\nlocal function test_a() assert(true) end\n'))
  out, code = run(root, { COSMIC_TEST_PLATFORM = "other" })
  assert(code == 0, out)
  assert(out:find("test: N/A  typo_test: 1 test, requires nest: ", 1, true), out)
end

--- A held run (COSMIC_SANDBOX=must, COSMIC_CI_REQUIRE_SANDBOX=1,
--- COSMIC_TEST_SANDBOX=1) fails a module for an absence of a requirement
--- its leg promises (COSMIC_TEST_PROMISES), naming the requirement and the
--- leg (COSMIC_TEST_LEG); one it does not promise it passes. The run of a named
--- leg does so held or not, as the macOS leg's is not, and a run that is
--- neither ignores the promises. COSMIC_TEST_PLATFORM=other makes the
--- Linux-class requirement absent as n/a, on any host.
local function test_a_held_run_fails_what_its_leg_promised_and_lacks(tmp: string)
  local root = project(tmp)
  assert(Fs.write(root .. "/linux_test.tl", [[
local Test = require("cosmic.test")
Test.policy { requires = { "nest", "proc" } }
local function test_a() assert(true) end
local function test_b() assert(true) end
error("a module with an absent requirement must not load")
]]))
  assert(Fs.write(root .. "/plain_test.tl", "local function test_c() assert(true) end\n"))
  local modes: {{string:string}} = { { COSMIC_SANDBOX = "must" }, { COSMIC_CI_REQUIRE_SANDBOX = "1" } }
  for _, held in ipairs(modes) do
    local extra: mut {string:string} = { COSMIC_TEST_PLATFORM = "other", COSMIC_TEST_LEG = "linux-test",
      COSMIC_TEST_PROMISES = "sandbox,nest" }
    for name, value in pairs(held) do
      extra[name] = value
    end
    local out, code = run(root, extra)
    assert(code ~= 0, out)
    assert(out:find("FAIL  linux_test test_a: ", 1, true) and out:find("requires nest: nest: ", 1, true) and
        out:find("the leg linux-test promises nest", 1, true), out)
    assert(not out:find("FAIL  plain_test", 1, true) and not out:find("must not load", 1, true), out)
    -- Without a leg's name, the run is named.
    extra["COSMIC_TEST_LEG"] = nil
    out, code = run(root, extra)
    assert(code ~= 0 and out:find("this run promises nest", 1, true) ~= nil, out)
    -- Not promised: the same absences fail nothing.
    extra["COSMIC_TEST_PROMISES"] = "sandbox,userns"
    out, code = run(root, extra)
    assert(code == 0, out)
    assert(out:find("test: N/A  linux_test: 2 tests, requires nest: ", 1, true), out)
  end
  -- A run that is not held, and no leg's, ignores the promises; a leg's does not.
  local unheld: mut {string:string} = { COSMIC_TEST_PLATFORM = "other", COSMIC_TEST_PROMISES = "nest,proc" }
  local out, code = run(root, unheld)
  assert(code == 0 and out:find("N/A  linux_test: 2 tests", 1, true) ~= nil, out)
  unheld["COSMIC_TEST_LEG"] = "mac-test"
  out, code = run(root, unheld)
  assert(code ~= 0 and out:find("the leg mac-test promises nest", 1, true) ~= nil, out)
end

--- A test that skips and names the requirement it lacks (`Test.skip(reason, need)`) fails a held run whose
--- leg promises that requirement, naming the leg, and so does the run of a named leg that is not held; one that
--- names a requirement the leg does not promise, or none, stays a skip, and any other run ignores the promises.
local function test_a_held_run_fails_a_skip_for_what_its_leg_promised(tmp: string)
  local root = project(tmp)
  assert(Fs.write(root .. "/skips_test.tl", [[
local Test = require("cosmic.test")
local function test_names_nest() Test.skip("no nest here", "nest") end
local function test_names_proc() Test.skip("no proc here", "proc") end
local function test_names_nothing() Test.skip("no reason to run") end
]]))
  local out, code = run(root, { COSMIC_SANDBOX = "must", COSMIC_TEST_LEG = "linux-test", COSMIC_TEST_PROMISES = "nest" })
  assert(code ~= 0, out)
  assert(out:find("FAIL  skips_test test_names_nest: skipped for nest, which the leg linux-test promises", 1, true) ~= nil, out)
  assert(not out:find("FAIL  skips_test test_names_proc", 1, true) and not out:find("FAIL  skips_test test_names_nothing", 1, true), out)
  assert(out:find("SKIP  skips_test test_names_proc: no proc here", 1, true) ~= nil, out)
  -- Not promised: all three stay skips.
  out, code = run(root, { COSMIC_SANDBOX = "must", COSMIC_TEST_PROMISES = "userns" })
  assert(code == 0 and out:find("3 skipped", 1, true) ~= nil, out)
  -- A run that is not held ignores the promises.
  out, code = run(root, { COSMIC_TEST_PROMISES = "nest" })
  assert(code == 0 and out:find("3 skipped", 1, true) ~= nil, out)
  -- The run of a named leg does not.
  out, code = run(root, { COSMIC_TEST_PROMISES = "nest", COSMIC_TEST_LEG = "mac-test" })
  assert(code ~= 0 and out:find("skipped for nest, which the leg mac-test promises", 1, true) ~= nil, out)
end

--- A promise of a known name that breaks its rule fails a held run before
--- any test, naming it; one of a base the table does not have is left out
--- with a note, since a leg may promise a name newer than this cosmic
--- (the tree's check, internal/build/tree_checks/build.tl, refuses a misspelled
--- one in capabilities.json); a run that is not held never reads the variable.
local function test_a_promise_the_table_refuses_fails_a_held_run(tmp: string)
  local root = project(tmp)
  assert(Fs.write(root .. "/plain_test.tl", "local function test_c() assert(true) end\n"))
  local out, code = run(root, { COSMIC_TEST_PROMISES = "nest,landlock:0", COSMIC_SANDBOX = "must" })
  assert(code ~= 0 and out:find("COSMIC_TEST_PROMISES: \"landlock:0\"", 1, true) ~= nil, out)
  out, code = run(root, { COSMIC_TEST_PROMISES = "nest,newer_name", COSMIC_SANDBOX = "must" })
  assert(code == 0 and out:find("COSMIC_TEST_PROMISES: left out newer_name, which this cosmic does not know", 1, true) ~= nil, out)
  out, code = run(root, { COSMIC_TEST_PROMISES = "nest,landlock:0" })
  assert(code == 0, out)
end

--- A module that declares loopback addresses requires `loopback` without
--- writing it: where the host refuses loopback its tests are skipped
--- naming the requirement and the module is never loaded; where the host
--- permits it the tests run. This host's result decides which is checked.
local function test_loopback_is_required_by_declaring_loopback_addresses(tmp: string)
  local root = project(tmp)
  assert(Fs.write(root .. "/net_test.tl", [[
local Net = require("cosmic.net")
local Test = require("cosmic.test")
Test.policy { loopback = { "127.0.0.1" } }
local function test_listens()
  assert(Net.listen(Net.tcp("127.0.0.1", 0)))
end
]]))
  local out, code = run(root)
  assert(code == 0, out)
  local skipped = out:find("test: SKIP  net_test test_listens: requires loopback: loopback is refused: ", 1, true) ~= nil
  if skipped then
    assert(out:find("1 skipped ", 1, true), out)
    assert(not out:find("FAIL", 1, true), out)
  else
    assert(out:find("1 test passed in 1 module; 1 ran, 0 stood, ", 1, true), out)
  end
  out, code = run(root)
  assert(code == 0, out)
  if skipped then
    -- No verdict is kept of a skip: it is skipped again, not stood.
    assert(out:find("1 skipped ", 1, true), out)
    assert(not out:find("1 stood", 1, true), out)
  else
    -- A verdict is kept of a run: it stands.
    assert(out:find("1 test passed in 1 module; 0 ran, 1 stood, ", 1, true), out)
  end
end

--- A `path:` the worker is given no host grant of fails the build too.
local function test_a_path_the_worker_could_not_see_fails_the_build(tmp: string)
  local root = project(tmp)
  assert(Fs.write(root .. "/ungranted_test.tl", [[
local Test = require("cosmic.test")
Test.policy { requires = { "path:/etc/hostname" } }
local function test_a() assert(true) end
]]))
  local out, code = run(root)
  assert(code ~= 0, out)
  assert(out:find("needs a host grant of the path", 1, true), out)
end
