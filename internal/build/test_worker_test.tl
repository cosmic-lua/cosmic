--- How the runner starts a worker and reads what it reports into a
--- verdict ([`worker.invocation`], [`worker.judge`]), and the check of what a
--- worker ran against what its test's key holds.

local type Child = require("cosmic.child")
local type Sandbox = require("cosmic.sandbox")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Globals = require("internal.cosmic.globals")
local worker = require("internal.build.test_worker")
local test_key = require("internal.build.test_key")
local support = require("internal.build.test_support_fixture")

--- A worker's end, having written `report` to the report's descriptor.
local function ended(report: worker.Report): Child.Result
  return { ok = true, code = 0, timed_out = false, truncated = false,
    captured = { [worker.report_fd] = worker.encode(report) } }
end

--- A passing report whose worker loaded `modules`.
local function passing(modules: mut {string}): worker.Report
  return { loaded = true, passed = true, message = "", elapsed_ns = 1,
    load_hits = {}, test_hits = {}, modules = modules }
end

local function test_a_report_carries_what_its_worker_loaded()
  local back = assert(worker.decode(worker.encode(passing({ "internal.build.a", "cosmic.fs", "string" }))))
  assert(#back.modules == 3 and back.modules[1] == "internal.build.a" and back.modules[3] == "string")
  -- A report of another shape, an older worker's, is none.
  local older = worker.encode(passing({})):gsub("^cosmic%-test%-report%-6", "cosmic-test-report-5")
  assert(worker.decode(older) == nil)
end

--- A line of hits another report held is not read again: the tables a
--- report holds for it are the ones the first did, which is how the runner
--- tells a module's load hits it has folded already.
local function test_a_line_of_hits_read_twice_is_one_table()
  local function reported(loaded: {integer}, tested: {integer}): worker.Report
    local report = passing({})
    report.load_hits = { ["internal.build.a"] = { [support.nth(loaded, 1)] = true, [support.nth(loaded, 2)] = true } }
    report.test_hits = { ["internal.build.a"] = { [support.nth(tested, 1)] = true } }
    return report
  end
  local first = assert(worker.decode(worker.encode(reported({ 3, 5 }, { 7, 7 }))))
  local second = assert(worker.decode(worker.encode(reported({ 3, 5 }, { 9, 9 }))))
  assert(first.load_hits["internal.build.a"] == second.load_hits["internal.build.a"])
  assert(first.test_hits["internal.build.a"] ~= second.test_hits["internal.build.a"])
  local first_loaded = assert(first.load_hits["internal.build.a"], "the first report has load hits for build.a")
  local first_tested = assert(first.test_hits["internal.build.a"], "the first report has test hits for build.a")
  local second_tested = assert(second.test_hits["internal.build.a"], "the second report has test hits for build.a")
  assert(first_loaded[3] == true and first_loaded[5] == true)
  assert(first_tested[7] == true and second_tested[9] == true)
  local malformed = worker.encode(passing({})):gsub("\nend\n$", "\ntest-hit zz 1\nend\n")
  assert(worker.decode(malformed) == nil)
end

--- A report's hits come back with each module's lines as a row spells them, the text the report wrote, which the
--- runner spells a row of without listing and sorting them; a text that wrote them out of order, or a run that
--- could be joined to the one before it, gives the lines but no such text.
local function test_a_reports_lines_come_back_as_a_row_spells_them()
  local report = passing({})
  report.test_hits = { ["internal.build.a"] = { [2] = true, [9] = true, [3] = true, [4] = true } }
  report.load_hits = { ["internal.build.a"] = { [7] = true } }
  local back = assert(worker.decode(worker.encode(report)))
  local test_runs = assert(back.test_runs, "the test's lines come with their text")
  local load_runs = assert(back.load_runs, "the load's lines come with their text")
  assert(test_runs["internal.build.a"] == "2+2,9", test_runs["internal.build.a"])
  assert(load_runs["internal.build.a"] == "7", load_runs["internal.build.a"])
  -- Each module's largest line comes back too, whichever way its text was written.
  assert(assert(back.test_largest)["internal.build.a"] == 9 and assert(back.load_largest)["internal.build.a"] == 7)
  local hex = "696e7465726e616c2e6275696c642e62" -- "internal.build.b"
  for _, spelled in ipairs({ "9,3+1", "3,4", "3+0", "3+1,5", "3+1,6", "03+1", "3+01", "3,3+1" }) do
    local text = worker.encode(passing({})):gsub("\nend\n$", "\ntest-hit " .. hex .. " " .. spelled .. "\nend\n")
    local read = assert(worker.decode(text), spelled)
    local lines = assert(read.test_hits["internal.build.b"], "the lines of internal.build.b are read")
    assert(lines[3] == true and (lines[4] == true) == (spelled ~= "3+0"), spelled)
    local runs = assert(read.test_runs, spelled)["internal.build.b"]
    assert(runs == (if spelled == "3+1,6" then spelled else nil end), spelled)
  end
  -- A line past the largest integer is no report, nor is one whose run would go past it.
  for _, spelled in ipairs({ "9223372036854775807+1", "9223372036854775808" }) do
    local text = worker.encode(passing({})):gsub("\nend\n$", "\ntest-hit " .. hex .. " " .. spelled .. "\nend\n")
    assert(worker.decode(text) == nil, spelled)
  end
  local largest = worker.encode(passing({})):gsub("\nend\n$", "\ntest-hit " .. hex .. " 9223372036854775807,1\nend\n")
  local descending = assert(worker.decode(largest))
  assert(assert(descending.test_runs)["internal.build.b"] == nil, "a descending text is a row's")
  assert(assert(descending.test_largest)["internal.build.b"] == math.maxinteger)
  -- A load that writes a module twice has the lines and text of its last line.
  local loaded = worker.encode(passing({})):gsub("\nend\n$", "\nload-hit " .. hex .. " 1+1\nload-hit " .. hex ..
      " 5,3\nend\n")
  local load_back = assert(worker.decode(loaded))
  assert(assert(load_back.load_hits["internal.build.b"])[1] == nil and assert(load_back.load_runs)["internal.build.b"] == nil)
  assert(assert(load_back.load_largest)["internal.build.b"] == 5)
  -- A malformed item is no report.
  for _, spelled in ipairs({ "3-4", "3+", "+3", "3,,4", "3,", ",3", "3++1", "3+1+1", "" }) do
    local text = worker.encode(passing({})):gsub("\nend\n$", "\ntest-hit " .. hex .. " " .. spelled .. "\nend\n")
    assert(worker.decode(text) == nil, spelled)
  end
  -- A module written twice has the lines of its last line, and that line's text: none, where it wrote none so.
  local twice = worker.encode(passing({})):gsub("\nend\n$", "\ntest-hit " .. hex .. " 1+2\ntest-hit " .. hex ..
      " 9,5\nend\n")
  local last = assert(worker.decode(twice))
  local last_lines = assert(last.test_hits["internal.build.b"], "the last line of build.b is read")
  assert(last_lines[9] == true and last_lines[1] == nil)
  assert(assert(last.test_runs)["internal.build.b"] == nil)
end

--- The hits of a load reported again, the same lines of the same modules, are the one table the first report had
--- of them, by which the runner knows a load it has taken; a load that differs in a line is another. A `load-hit`
--- line met apart from the rest is read into the report that holds it alone, and one that is no hit, or a line of
--- another kind among them, is read as it is where it stands.
local function test_the_hits_of_a_load_reported_again_are_one_table()
  local function reported(loaded: integer, tested: integer): worker.Report
    local report = passing({})
    report.load_hits = { ["internal.build.a"] = { [3] = true, [loaded] = true }, ["internal.build.b"] = { [11] = true } }
    report.test_hits = { ["internal.build.a"] = { [tested] = true } }
    return report
  end
  local first = assert(worker.decode(worker.encode(reported(5, 7))))
  local again = assert(worker.decode(worker.encode(reported(5, 9))))
  local other = assert(worker.decode(worker.encode(reported(6, 7))))
  assert(first.load_hits == again.load_hits, "the same load was read into two tables")
  assert(first.load_hits ~= other.load_hits, "another load was read as the first")
  assert(assert(other.load_hits["internal.build.a"])[6] == true and assert(other.load_hits["internal.build.a"])[5] == nil)
  assert(assert(first.load_hits["internal.build.b"])[11] == true)
  -- More loads than are remembered: the first is forgotten, and read again into what it held.
  for line = 100, 120 do
    assert(worker.decode(worker.encode(reported(line, 7))))
  end
  local late = assert(worker.decode(worker.encode(reported(5, 7))))
  assert(late.load_hits ~= first.load_hits, "a load is remembered past the newest few")
  assert(assert(late.load_hits["internal.build.a"])[5] == true and assert(late.load_hits["internal.build.a"])[3] == true)
  assert(assert(late.load_hits["internal.build.b"])[11] == true and assert(late.test_hits["internal.build.a"])[7] == true)
  -- A hit of the load written after the test's is the report's own: the table the next report shares lacks it.
  local text = worker.encode(reported(5, 7))
  -- 696e7465726e616c2e6275696c642e63 spells internal.build.c.
  local apart = assert(worker.decode((text:gsub("\nend\n$", "\nload-hit 696e7465726e616c2e6275696c642e63 2\nend\n"))))
  local shared = assert(worker.decode(text))
  assert(assert(apart.load_hits["internal.build.c"])[2] == true and assert(apart.load_hits["internal.build.b"])[11] == true)
  assert(shared.load_hits["internal.build.c"] == nil, "a line of one report was added to the table others share")
  assert(apart.load_hits ~= shared.load_hits)
  assert(assert(apart.load_largest)["internal.build.c"] == 2)
  assert(assert(shared.load_largest)["internal.build.c"] == nil, "a largest line of one report was added to others'")
  -- A line of another kind among the load's is read where it stands, and the hits around it are the report's.
  local among = assert(worker.decode((text:gsub("(\nload%-hit [^\n]*)", "%1\nloaded 0", 1))))
  assert(among.loaded == false and assert(among.load_hits["internal.build.a"])[5] == true and
      assert(among.load_hits["internal.build.b"])[11] == true)
  -- A hit of the load written after the report's end is text after it, as any line there is.
  local _, after_trouble = worker.decode(worker.encode(passing({})) .. "load-hit 696e7465726e616c2e6275696c642e63 2\n")
  assert(after_trouble == "text after the end of the report", after_trouble)
  -- One that is no hit is no report, the first time and once others like it are remembered.
  for _ = 1, 2 do
    assert(worker.decode((text:gsub("(\nload%-hit [^\n]*)", "%1\nload-hit zz 1", 1))) == nil)
    assert(worker.decode((text:gsub("(\nload%-hit [^\n]*)", "%1\nload-hit", 1))) == nil)
  end
end

--- A module's lines are written as runs of consecutive lines, dense ones (a pure store's import, a line an
--- instruction) walked rather than sorted, and read back whole; a run that ends before it starts or is longer than
--- a chunk's instructions can be, an empty item or an empty list is no report.
local function test_hits_are_written_as_runs_of_lines_and_read_back_whole()
  local report = passing({})
  local dense: mut {integer:boolean} = {}
  for line = 16777217, 16777300 do
    dense[line] = true
  end
  dense[16777250] = nil
  local sparse: {integer:boolean} = { [1] = true, [2] = true, [900] = true, [40000] = true }
  report.load_hits = { ["internal.build.a"] = dense, ["internal.build.b"] = sparse }
  local text = worker.encode(report)
  assert(text:find(" 16777217%+32,16777251%+49\n") ~= nil, text)
  assert(text:find(" 1%+1,900,40000\n") ~= nil, text)
  local back = assert(worker.decode(text))
  local a = assert(back.load_hits["internal.build.a"])
  local b = assert(back.load_hits["internal.build.b"])
  local count = 0
  for line in pairs(a) do
    count = count + 1
    assert(dense[line] == true, "a line was read that was not written: " .. tostring(line))
  end
  assert(count == 83 and a[16777250] == nil, "the dense lines were not read back whole")
  assert(b[1] == true and b[2] == true and b[900] == true and b[40000] == true and b[3] == nil)
  for _, bad in ipairs({ "2-1", "1,,2", ",1", "1,", "", "1+16777216", "1+99999999999" }) do
    local malformed = text:gsub(" 1%+1,900,40000\n", " " .. bad .. "\n")
    assert(worker.decode(malformed) == nil, "a malformed list of lines was read: " .. bad)
  end
  -- A module none of whose lines was hit is not written, so what is written is never an empty list.
  local none = passing({})
  none.test_hits = { ["internal.build.c"] = {} }
  assert(not worker.encode(none):find("test-hit", 1, true), "a module with no line hit was written")
end

--- A pass whose worker ran a module of the tree the tool carries that
--- is neither of its closure nor of what every worker loads fails,
--- naming it: no key of its test holds it. What the tool does not
--- carry -- the core's own modules, Lua's -- is the runtime's to key.
local function test_a_worker_that_ran_an_unkeyed_module_fails_its_test()
  local carried = { ["internal.build.docs"] = true, ["internal.build.lib"] = true, ["internal.build.test_worker"] = true,
    ["cosmic.removed"] = true }
  local closure = { ["internal.build.lib"] = true, ["internal.build.lib_test"] = true }
  local function judged(modules: mut {string}, held?: boolean): worker.Judgement
    return worker.judge({ result = ended(passing(modules)), trouble = "", timeout_ns = Clock.seconds(1),
      sandboxed = true, carried = if held ~= false then carried else nil end,
      closure = if held ~= false then closure else nil end })
  end
  local kept = judged({ "internal.build.lib", "internal.build.lib_test", "internal.build.test_worker",
    "cosmic.sys", "string" })
  assert(kept.passed, kept.message)
  -- Nor is the catalog of removed names any worker's but its closure's:
  -- what a refusal or the core quotes of it is what a test read.
  local catalog = judged({ "internal.build.lib", "internal.build.test_worker", "cosmic.removed" })
  assert(not catalog.passed)
  assert(catalog.message:find("its worker ran cosmic.removed,", 1, true), catalog.message)
  local failed = judged({ "internal.build.docs", "internal.build.lib", "internal.build.test_worker" })
  assert(not failed.passed)
  assert(failed.message:find("its worker ran internal.build.docs,", 1, true), failed.message)
  assert(failed.message:find("worker.loads", 1, true), failed.message)
  local report = failed.report
  assert(report ~= nil and report.passed)
  -- Given no set of what the tool carries, nothing of what it ran is held.
  assert(judged({ "internal.build.docs" }, false).passed)
end

--- A checked run's worker reports whether the hooks it defined are the harness's own when it reports; one that
--- does not say so fails a checked run's test, since its pass would have checked nothing, and no other run's.
local function test_a_checked_run_fails_a_worker_that_installed_no_hooks()
  local function judged(checked: boolean?, checks: boolean?): worker.Judgement
    local report = passing({})
    report.checked = checked
    return worker.judge({ result = ended(report), trouble = "", timeout_ns = Clock.seconds(1),
      sandboxed = true, checks = checks })
  end
  local missing = judged(nil, true)
  assert(not missing.passed and missing.message:find("harness's own hook", 1, true) ~= nil, missing.message)
  assert(judged(false, true).passed == false)
  assert(judged(true, true).passed)
  assert(judged(nil, false).passed, "an unchecked run needs no hooks")
  assert(judged(nil, nil).passed)
  local back = assert(worker.decode(worker.encode((function(): worker.Report
    local report = passing({})
    report.checked = true
    return report
  end)())))
  assert(back.checked == true)
end

--- A worker reports `checked` only while `__fact` and `__cosmic_tc` are the harness's own hooks: one a test took
--- away or replaced reports false, so a pass that checked nothing keeps no verdict.
local function test_the_hooks_are_held_only_while_they_are_the_harness_s_own()
  local function run(text: string)
    assert(load(text, "=hooks", "t", Globals.table()))()
  end
  worker.install_checks()
  assert(worker.hooks_held())
  run("local fact = __fact; __fact = function(v) return v end; _G.__kept_fact = fact")
  assert(not worker.hooks_held(), "a replaced __fact was taken for the harness's")
  run("__fact = __kept_fact; __kept_fact = nil")
  assert(worker.hooks_held())
  run("_G.__kept_tc = __cosmic_tc; __cosmic_tc = nil")
  assert(not worker.hooks_held(), "a missing __cosmic_tc was taken for the harness's")
  run("__cosmic_tc = __kept_tc; __kept_tc = nil")
  assert(worker.hooks_held())
end

--- A checked run keeps no verdict of a test whose worker met a violation: a row in its report, or rows it kept
--- no record of (`dropped`) each count.
local function test_a_report_with_a_row_or_dropped_rows_met_something()
  local function reported(violations: {worker.Violation}?, dropped: integer?): worker.Report
    return { loaded = true, passed = true, message = "", elapsed_ns = 1, load_hits = {}, test_hits = {},
      modules = {}, violations = violations, dropped = dropped }
  end
  assert(test_key.met_nothing(nil))
  assert(test_key.met_nothing(reported(nil, nil)))
  assert(test_key.met_nothing(reported({}, 0)))
  local row: worker.Violation = { kind = "fact", at = "x.tl:1:1", target = "x", declared = "not nil", actual = "nil", count = 1 }
  assert(not test_key.met_nothing(reported({ row }, nil)))
  assert(not test_key.met_nothing(reported({}, 3)), "rows past the worker's limit were taken for none")
end

--- A worker that reported nothing fails its test by what went wrong.
local function test_a_worker_without_a_report_fails_its_test()
  local unsupervised = worker.judge({ trouble = "no fork", timeout_ns = Clock.seconds(1), sandboxed = false })
  assert(not unsupervised.passed and unsupervised.report == nil)
  assert(unsupervised.message == "the test process could not be supervised: no fork")
  local late = worker.judge({ result = { ok = false, timed_out = true, truncated = false,
    captured = {} }, trouble = "", timeout_ns = Clock.seconds(30), sandboxed = true })
  assert(late.message == "timed out after 30 s; its pid namespace was ended", late.message)
  local placed = worker.judge({ result = { ok = false, timed_out = true, truncated = false,
    captured = {} }, trouble = "", timeout_ns = Clock.seconds(30), sandboxed = false, waited = "cat (pid 7) was running" })
  assert(placed.message == "timed out after 30 s; its process group was ended\n  as it ran out: cat (pid 7) was running",
    placed.message)
  local crashed = worker.judge({ result = { ok = false, signal = 9, timed_out = false,
    truncated = false, captured = {} }, trouble = "", timeout_ns = Clock.seconds(1), sandboxed = false })
  assert(crashed.message == "the test process was killed by signal 9 before it reported " ..
      "(no report)", crashed.message)
  -- A pass whose processes outlived it is not one.
  local outlived = worker.judge({ result = ended(passing({})), trouble = "a process outlived it",
    timeout_ns = Clock.seconds(1), sandboxed = false })
  assert(not outlived.passed and outlived.message == "a process outlived it")
end

--- A worker is this program again, with the test's command line after
--- the program's own, and its report captured; unsandboxed it leads a
--- process group of its own.
local function test_a_worker_is_started_as_its_command_line_says()
  local command = worker.invocation({
    start = { argv = { "/bin/cosmic", "--relaunched" }, env = { COVERAGE = "1" },
      fds = { [254] = 7 } },
    env = { PATH = "/bin", COVERAGE = "0" }, root = "/tree", module_path = "suite.a_test",
    name = "test_x", scratch = "/tmp", needs = "", hold = "forbid",
    closure = { "suite.a_test" }, tree = { "suite.a_test", "suite.b" },
  })
  local argv, options = command.argv, command.options
  local expected = { "/bin/cosmic", "--relaunched", "test", "--worker-no-tool", "/tree",
    "suite.a_test", "test_x", "/tmp/tmp", "/tmp/children", "", "suite.a_test",
    "--tree", "suite.a_test", "suite.b" }
  assert(#argv == #expected, table.concat(argv, " "))
  for i, value in ipairs(expected) do
    assert(argv[i] == value, tostring(i) .. ": " .. support.nth(argv, i))
  end
  assert(assert(options.env)["PATH"] == "/bin" and assert(options.env)["COVERAGE"] == "1")
  assert(assert(options.env)["COSMIC_COVERAGE_STARTUP"] == "1")
  assert(assert(options.fds)[worker.report_fd] == "capture" and assert(options.fds)[254] == 7)
  assert(options.process_group == true and options.sandbox == nil and options.stdin == "null")
  -- Held by its start's ruleset alone, or by none.
  for hold, flag in pairs({ mounts = "--worker", none = "--worker" } as {string:string}) do -- checked: cast_refused
    local held = worker.invocation({
      start = { argv = { "/bin/cosmic" }, env = {}, fds = {} }, env = {}, root = "/tree",
      module_path = "suite.a_test", name = "test_x", scratch = "/tmp", needs = "",
      hold = hold as worker.Hold, closure = {}, tree = {}, -- checked: cast_refused
    })
    assert(held.argv[3] == flag, hold .. ": " .. table.concat(held.argv, " "))
  end
  -- Given a store, it names it ahead of the closure; one given none
  -- names none, which the worker refuses.
  for _, store in ipairs({ "/stores/a.db", "" }) do
    local given = worker.invocation({
      start = { argv = { "/bin/cosmic" }, env = {}, fds = {} }, env = {}, root = "/tree",
      module_path = "suite.a_test", name = "test_x", scratch = "/tmp", needs = "",
      hold = "none", store = if store ~= "" then store else nil end, closure = { "suite.a_test" },
      tree = {},
    })
    local said = table.concat(given.argv, " ", 10)
    local wanted = if store ~= "" then "--store /stores/a.db suite.a_test --tree" else
      "suite.a_test --tree" end
    assert(said == wanted, said)
  end
end

--- A worker started under a policy that promises `nest` is handed no
--- descriptor of the program and told of none: [`Child.start`] refuses a
--- nest child one open for reading alone, and the startup opens the
--- artifact and core itself where it is told of none. Any other worker, or
--- one under a policy without `nest`, has both as the relaunch hands them.
local function test_a_nesting_worker_is_handed_no_descriptor_of_the_program()
  local function started(promises: {Sandbox.Promise}): worker.Command
    local grants: mut {Sandbox.Grant} = {}
    for _, call in ipairs(promises) do
      grants[#grants + 1] = { calls = call }
    end
    return worker.invocation({
      start = { argv = { "/core", "--artifact", "/a" },
        env = { COSMIC_PORTABLE_ARTIFACT_FD = "254", COSMIC_PORTABLE_CORE_FD = "255",
          COSMIC_PORTABLE_CORE_LENGTH = "9" },
        fds = { [254] = 7, [255] = 8 } },
      env = {}, root = "/tree", module_path = "suite.a_test", name = "test_x", scratch = "/tmp",
      needs = "", hold = "none", closure = {}, tree = {},
      policy = { isolate = { "file" }, grants = grants },
    })
  end
  local nesting = started({ "fork", "nest" })
  local env = assert(assert(assert(nesting.options.policy).setup).set_env)
  assert(env["COSMIC_PORTABLE_ARTIFACT_FD"] == nil and env["COSMIC_PORTABLE_CORE_FD"] == nil)
  assert(env["COSMIC_PORTABLE_CORE_LENGTH"] == "9", "the rest of the contract stays")
  assert(assert(nesting.options.fds)[254] == nil and assert(nesting.options.fds)[255] == nil)
  assert(assert(nesting.options.fds)[worker.report_fd] == "capture")
  local plain = started({ "fork" })
  assert(assert(assert(assert(plain.options.policy).setup).set_env)["COSMIC_PORTABLE_ARTIFACT_FD"] == "254")
  assert(assert(plain.options.fds)[254] == 7 and assert(plain.options.fds)[255] == 8)
end

--- A profiled run's unsandboxed worker writes its profile into the run's directory by its host path. A sandboxed one
--- is granted no directory of the host's for it, which would put one in its root: its processes relay their profiles
--- on a captured descriptor, the first free from 4, which the command names; [`worker.keep_relayed`] writes them
--- into the run's directory, joining each profile's chunks, which another process's may come between. A run that
--- profiles nothing adds none of it.
local function test_a_profiled_worker_writes_into_the_run_directory(tmp: string)
  local function started(profile?: string, policy?: Sandbox.Policy): worker.Command
    return worker.invocation({
      start = { argv = { "/bin/cosmic" }, env = {}, fds = { [4] = 7 } }, env = {}, root = "/tree",
      module_path = "suite.a_test", name = "test_x", scratch = "/tmp", needs = "", hold = "none",
      closure = {}, tree = {}, profile = profile, policy = policy,
    })
  end
  local plain = started("/runs/prof")
  assert(assert(plain.options.env)["COSMIC_PROFILE"] == "/runs/prof" and plain.profile_fd == nil)
  local held = started("/runs/prof", { isolate = { "file" }, grants = { { calls = "fork" } } })
  local policy = assert(held.options.policy)
  local env = assert(assert(policy.setup).set_env)
  assert(env["COSMIC_PROFILE"] == nil and env["COSMIC_PROFILE_FD"] == "5", tostring(env["COSMIC_PROFILE_FD"]))
  assert(held.profile_fd == 5 and assert(held.options.fds)[5] == "capture" and assert(held.options.fds)[4] == 7)
  for _, grant in ipairs(policy.grants or {}) do
    assert(not (grant is Sandbox.Path and grant.from == "/runs/prof"), "no profile directory is granted")
  end
  assert(assert(started().options.env)["COSMIC_PROFILE"] == nil and started().profile_fd == nil)
  local first, second = "cosmic-profile 1\nprocess 2 parent 0\n", "cosmic-profile 1\nprocess 3 parent 2\n"
  local function chunk(id: string, more: string, bytes: string): string
    return "cosmic-profile-chunk " .. id .. " " .. more .. " " .. tostring(#bytes) .. "\n" .. bytes
  end
  -- The second process's chunks come between the first's.
  local relayed = chunk("2-a", "1", first:sub(1, 10)) .. chunk("3-b", "0", second) .. chunk("2-a", "0", first:sub(11))
  assert(worker.keep_relayed(relayed, tmp) == "")
  assert(worker.keep_relayed(relayed, tmp) == "", "a name taken already is not written over")
  local names = assert(Fs.list(tmp))
  assert(#names == 4, table.concat(names, " "))
  for _, name in ipairs(names) do
    local wanted = if name:match("^2%-relayed%-") then first elseif name:match("^3%-relayed%-") then second else nil end
    assert(wanted ~= nil and assert(Fs.read(tmp .. "/" .. name)) == wanted, name)
  end
  assert(Fs.mkdirs(tmp .. "/none"))
  local cut = worker.keep_relayed(relayed:sub(1, #relayed - 3), tmp .. "/none")
  assert(cut:find("cut at byte", 1, true) ~= nil, cut)
  local unfinished = worker.keep_relayed(chunk("2-a", "1", first), tmp .. "/none")
  assert(unfinished:find("no last chunk", 1, true) ~= nil, unfinished)
  local garbage = worker.keep_relayed(chunk("4-c", "0", "hello"), tmp .. "/none")
  assert(garbage:find("is not one", 1, true) ~= nil, garbage)
  -- A size that would pass the end is no chunk, however large, and what follows it is still read.
  assert(Fs.mkdirs(tmp .. "/forged"))
  local forged = worker.keep_relayed("cosmic-profile-chunk 5-d 0 9223372036854775807\nxx" .. chunk("3-b", "0", second),
    tmp .. "/forged")
  assert(forged:find("cut at byte 1", 1, true) ~= nil, forged)
  assert(#assert(Fs.list(tmp .. "/forged")) == 1, "the whole chunk after a forged one is kept")
end

--- A test that said it could not check what it exists to check
--- ([`Test.skip`]) reports why, and is judged skipped where it passed:
--- only a pass is, since a failure is one whether it skipped or not.
local function test_a_skip_is_reported_and_judged_only_of_a_pass()
  local report = passing({})
  report.skipped = "no Landlock: ENOSYS; no pledge"
  local back = assert(worker.decode(worker.encode(report)))
  assert(back.skipped == "no Landlock: ENOSYS; no pledge", back.skipped)
  assert(assert(worker.decode(worker.encode(passing({})))).skipped == "")
  local skipped = worker.judge({ result = ended(report), trouble = "", timeout_ns = Clock.seconds(1),
    sandboxed = false })
  assert(skipped.passed and skipped.skipped == "no Landlock: ENOSYS; no pledge", skipped.skipped)
  report.passed, report.message = false, "asserted"
  local failed = worker.judge({ result = ended(report), trouble = "", timeout_ns = Clock.seconds(1),
    sandboxed = false })
  assert(not failed.passed and failed.skipped == "", failed.skipped)
  -- A pass whose processes outlived it fails, skip or not.
  report.passed = true
  local outlived = worker.judge({ result = ended(report), trouble = "a process outlived it",
    timeout_ns = Clock.seconds(1), sandboxed = false })
  assert(not outlived.passed and outlived.skipped == "")
end

--- A complete report precedes shutdown: a finalizer can still end the
--- process unsuccessfully. Its report remains useful coverage, never a pass.
local function test_a_report_passes_only_after_successful_process_shutdown()
  local report = passing({})
  report.test_hits = { ["suite.tl"] = { [12] = true } }
  report.skipped = "unchecked"
  local ran = ended(report)
  local outcomes: {Child.Result} = { { ...ran, ok = false, code = 7 },
    { ...ran, ok = false, code = nil, signal = 9 }, { ...ran, ok = false } }
  for i, result in ipairs(outcomes) do
    local judged = worker.judge({ result = result, trouble = "", timeout_ns = Clock.seconds(1),
      sandboxed = false })
    assert(not judged.passed and judged.skipped == "")
    local judged_report = judged.report
    assert(judged_report ~= nil)
    local suite_hits = assert(judged_report.test_hits["suite.tl"], "the judged report has test hits for suite.tl")
    assert(suite_hits[12] == true)
    local ending = if i == 2 then "was killed by signal 9" else
      "exited with status " .. (if i == 1 then "7" else "0" end) end
    assert(judged.message:find(ending .. " after it reported", 1, true), judged.message)
  end
  report.passed, report.message = false, "assertion failed"
  local result = ended(report)
  local ordinary = worker.judge({ result = result, trouble = "", timeout_ns = Clock.seconds(1),
    sandboxed = false })
  assert(not ordinary.passed and ordinary.message == "assertion failed")
  local shutdown = worker.judge({ result = { ...result, ok = false, code = 7 }, trouble = "", timeout_ns = Clock.seconds(1),
    sandboxed = false })
  assert(not shutdown.passed and shutdown.message:find("assertion failed", 1, true) ~= nil)
  assert(shutdown.message:find("exited with status 7", 1, true), shutdown.message)
  local late = worker.judge({ result = { ...ended(passing({})), ok = false, timed_out = true }, trouble = "", timeout_ns = Clock.seconds(30),
    sandboxed = false })
  assert(not late.passed and late.message:find("timed out after 30 s", 1, true) ~= nil)
end

--- A forking worker's records are read one at a time, each whole or not yet: a result holds its report and its
--- output by their lengths, whatever bytes they are, and a line no worker writes is said to be one.
local function test_a_forking_workers_records_are_read_whole_or_not_at_all()
  local report, output = "cosmic-test-report\nend\n", "printed\ndone\nresult 0 0 0 0\n"
  local text = "cosmic-test-forks-1\ntest 74657374 12345\noutput 11\nresult 0 0\nresult 0 -1 " .. tostring(#report) .. " " ..
    tostring(#output) .. "\n" .. report .. output .. "done\nretire 776879\nunforkable 6e6f\nwhat is this\n"
  local kinds: mut {string} = {}
  local at = 1
  while true do
    local found = worker.record_at(text, at)
    if found == nil then break end
    kinds[#kinds + 1] = found.kind
    if found.kind == "test" then
      assert(found.name == "test" and found.started_ns == 12345)
    elseif found.kind == "output" then
      assert(found.output == "result 0 0\n", found.output)
    elseif found.kind == "result" then
      assert(found.code == 0 and found.signal == -1)
      assert(found.report == report, found.report)
      assert(found.output == output, found.output)
    elseif found.kind == "retire" then
      assert(found.why == "why")
    elseif found.kind == "unforkable" then
      assert(found.why == "no")
    end
    at = found.after
  end
  assert(table.concat(kinds, " ") == "forks test output result retire unforkable malformed", table.concat(kinds, " "))
  assert(at == #text + 1, "every byte is read")
  -- Cut anywhere inside a record, there is none yet: nothing of a result is taken before its last byte.
  local result_from = assert(text:find("result 0 -1", 1, true))
  local result_to = assert(text:find("retire", 1, true)) - 1
  for cut = result_from, result_to - 1 do
    assert(worker.record_at(text:sub(1, cut), result_from) == nil, "a result cut at " .. tostring(cut))
  end
  assert(assert(worker.record_at(text:sub(1, result_to), result_from)).kind == "result")
end

--- Where a timed-out worker's processes waited is read from /proc: each process of its tree that started none of the
--- others, by the kernel function it waits in and what that means, or that it was running. An orphan still in the
--- worker's group is said; a process outside the tree is not, a name may hold a parenthesis, and with no /proc nothing is.
local function test_where_a_timed_out_worker_waited_is_read_from_its_processes(tmp: string)
  local proc = tmp .. "/proc"
  local function process(pid: integer, comm: string, state: string, parent: integer, wchan: string, group: integer)
    local dir = proc .. "/" .. tostring(pid)
    assert(Fs.mkdirs(dir))
    assert(Fs.write(dir .. "/stat", tostring(pid) .. " (" .. comm .. ") " .. state .. " " .. tostring(parent) ..
        " " .. tostring(group) .. " " .. tostring(group) .. " 0 -1\n"))
    assert(Fs.write(dir .. "/wchan", wchan))
  end
  process(10, "cosmic", "S", 1, "do_wait", 10)
  process(11, "sh (x)", "S", 10, "do_wait", 10)
  process(12, "cat", "S", 11, "wait_for_partner", 10)
  process(13, "loop", "R", 10, "0", 10)
  process(14, "odd", "D", 10, "some_kernel_fn", 10)
  process(20, "elsewhere", "S", 1, "pipe_read", 20)
  assert(Fs.mkdirs(proc .. "/self"))
  local said = worker.waited(10, proc)
  assert(said == "cat (pid 12) waited in the kernel at wait_for_partner, opening a FIFO that no process has open " ..
      "at its other end; loop (pid 13) was running; odd (pid 14) waited in the kernel at some_kernel_fn", said)
  process(15, "quiet", "S", 10, "0", 10)
  assert(worker.waited(10, proc):find("; and 1 more", 1, true), worker.waited(10, proc))
  assert(worker.waited(15, proc) == "quiet (pid 15) was in state S", worker.waited(15, proc))
  assert(worker.waited(99, proc) == "")
  -- An orphan its tree left, adopted by pid 1, is still in the worker's group; a cycle of reused pids ends.
  process(30, "root", "S", 1, "do_wait", 30)
  process(31, "orphan", "S", 1, "pipe_read", 30)
  process(32, "a", "S", 33, "do_wait", 32)
  process(33, "b", "S", 32, "do_wait", 32)
  assert(worker.waited(30, proc) == "root (pid 30) waited in the kernel at do_wait, waiting for a child to end; " ..
      "orphan (pid 31) waited in the kernel at pipe_read, waiting to read a pipe", worker.waited(30, proc))
  assert(worker.waited(32, proc) == "", worker.waited(32, proc))
  assert(worker.waited(10, tmp .. "/none") == "")
end
