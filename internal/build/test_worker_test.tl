--- How the runner starts a worker and reads what it reports into a
--- verdict ([`worker.invocation`], [`worker.judge`]), and the check of what a
--- worker ran against what its test's key holds.

local type Bench = require("cosmic.bench")
local type Child = require("cosmic.child")
local type Sandbox = require("cosmic.sandbox")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Globals = require("internal.cosmic.globals")
local worker = require("internal.build.test_worker")
local test_key = require("internal.build.test_key")
local support = require("internal.build.test_support_fixture")

--- A worker's end, having written `report`, and the lines its test ran, to the report's descriptor.
local function ended(report: worker.Report, test_ran?: {string:{integer:boolean}}): Child.Result
  return { ok = true, code = 0, timed_out = false, truncated = false,
    captured = { [worker.report_fd] = worker.encode(report, nil, test_ran) } }
end

--- A passing report whose worker loaded `modules`.
local function passing(modules: mut {string}): worker.Report
  return { loaded = true, passed = true, message = "", elapsed_ns = 1,
    load_hits = {}, test_hits = {}, modules = modules }
end

--- `text` with `line` written before its end.
local function with_line(text: string, line: string): string
  return (text:gsub("\nend\n$", "\n" .. line .. "\nend\n"))
end

local function test_a_report_carries_what_its_worker_loaded()
  local back = assert(worker.decode(worker.encode(passing({ "internal.build.a", "cosmic.fs", "string" }))))
  assert(#back.modules == 3 and back.modules[1] == "internal.build.a" and back.modules[3] == "string")
  -- A report of another shape, an older worker's, is none.
  local older = worker.encode(passing({})):gsub("^cosmic%-test%-report%-7", "cosmic-test-report-6")
  assert(worker.decode(older) == nil)
  assert(#assert(worker.decode(worker.encode(passing({})))).modules == 0)
  -- A name is any text a test put in `package.loaded`.
  local odd = assert(worker.decode(worker.encode(passing({ "a,b", "\0x\n" })))).modules
  assert(#odd == 2 and odd[1] == "a,b" and odd[2] == "\0x\n")
  -- The hex of "a" and "b"; then a name cut short, an empty name, no name, and what is no hex.
  assert(table.concat(assert(worker.decode(with_line(worker.encode(passing({})), "modules 61,62"))).modules, " ") == "a b")
  for _, bad in ipairs({ "61,6", "61,,62", "61,", ",61", "", "61, 62", "zz" }) do
    assert(worker.decode(with_line(worker.encode(passing({})), "modules " .. bad)) == nil, bad)
  end
end

--- A report whose load ran `load_ran` and whose test ran `test_ran`, as text.
local function report_text(load_ran: {string:{integer:boolean}}, test_ran: {string:{integer:boolean}}): string
  return worker.encode(passing({}), load_ran, test_ran)
end

--- A line of hits another report held is not read again: the table a
--- report holds for it is the one the first did, which is how the runner
--- tells a module's lines it has folded already.
local function test_a_line_of_hits_read_twice_is_one_table()
  local loaded: {string:{integer:boolean}} = { ["internal.build.a"] = { [3] = true, [5] = true } }
  local first = assert(worker.decode(report_text(loaded, { ["internal.build.a"] = { [7] = true } })))
  local second = assert(worker.decode(report_text(loaded, { ["internal.build.a"] = { [9] = true }, ["internal.build.b"] = { [9] = true } })))
  local first_loaded = assert(first.load_hits["internal.build.a"], "the first report has load hits for build.a")
  local first_tested = assert(first.test_hits["internal.build.a"], "the first report has test hits for build.a")
  local second_tested = assert(second.test_hits["internal.build.a"], "the second report has test hits for build.a")
  assert(first_loaded == second.load_hits["internal.build.a"], "the same lines of a module were read into two tables")
  assert(first_loaded.runs == "3,5" and first_loaded.largest == 5)
  assert(first_tested.runs == "7" and second_tested.runs == "9" and second_tested.largest == 9)
  assert(second.test_hits["internal.build.b"] ~= second_tested, "the lines of two modules were read into one table")
end

--- A report's hits come back as the text a row of hits writes. A text otherwise, out of order, with a run that could
--- be joined to the one before it or a number with a leading zero, is one no worker writes, so no report, as is a
--- malformed item, a run or runs of more lines than a report may name, and a line past the largest integer.
local function test_a_reports_lines_come_back_as_a_row_spells_them()
  local back = assert(worker.decode(report_text({ ["internal.build.a"] = { [7] = true } },
    { ["internal.build.a"] = { [2] = true, [9] = true, [3] = true, [4] = true } })))
  local tested = assert(back.test_hits["internal.build.a"], "the test's lines are read")
  local loaded = assert(back.load_hits["internal.build.a"], "the load's lines are read")
  assert(tested.runs == "2+2,9" and tested.largest == 9, tested.runs)
  assert(loaded.runs == "7" and loaded.largest == 7, loaded.runs)
  local hex = "696e7465726e616c2e6275696c642e62" -- "internal.build.b"
  local plain = worker.encode(passing({}))
  local taken: {string:integer} = { ["0"] = 0, ["0,2"] = 2, ["0+1"] = 1, ["3+1,6"] = 6, ["1+1048575"] = 1048576,
    ["1,9223372036854775807"] = math.maxinteger }
  for spelled, largest in pairs(taken) do
    local read = assert(worker.decode(with_line(plain, "test-hit " .. hex .. " " .. spelled)), spelled)
    local lines = assert(read.test_hits["internal.build.b"], "the lines of internal.build.b are read")
    assert(lines.runs == spelled and lines.largest == largest, spelled .. ": " .. tostring(lines.largest))
  end
  for _, spelled in ipairs({ "9,3+1", "3,4", "0,1", "3+0", "3+1,5", "03+1", "3+01", "00", "3,3+1", "3,3",
      "9223372036854775807+1", "9223372036854775808", "9223372036854775807,1", "1+1048576", "1+99999999999",
      "0+1048575,1048577+1048575", "0,2+1048575",
      "3-4", "2-1", "3+", "+3", "3,,4", "3,", ",3", "3++1", "3+1+1", "" }) do
    for _, tag in ipairs({ "test-hit ", "load-hit " }) do
      -- The second time a line is met it is no better known.
      for _ = 1, 2 do
        assert(worker.decode(with_line(plain, tag .. hex .. " " .. spelled)) == nil, tag .. spelled)
      end
    end
  end
  assert(worker.decode(with_line(plain, "test-hit zz 1")) == nil, "a path that is no hex was read")
  -- A module written twice has the lines of its last line.
  for _, tag in ipairs({ "test-hit ", "load-hit " }) do
    local twice = with_line(with_line(plain, tag .. hex .. " 1+2"), tag .. hex .. " 5,9")
    local last = assert(worker.decode(twice))
    local lines = assert((if tag == "test-hit " then last.test_hits else last.load_hits end)["internal.build.b"])
    assert(lines.runs == "5,9", lines.runs)
  end
end

--- The lines a report's hits name are bounded all together, over its modules, its load and its test: each line is a
--- few bytes, and the runner spells out every one.
local function test_a_report_that_names_more_lines_than_it_may_is_refused()
  local plain = worker.encode(passing({}))
  local half = " 1+524287"
  local full = with_line(with_line(plain, "load-hit 61" .. half), "test-hit 62" .. half)
  assert(worker.decode(full) ~= nil, "a report of as many lines as it may name was refused")
  for _, tag in ipairs({ "test-hit", "load-hit" }) do
    local report, why = worker.decode(with_line(full, tag .. " 63 7"))
    assert(report == nil and why == "its hits list 1048577 lines, more than the 1048576 a report allows", why)
  end
  -- Lines apart from those written together count as they do.
  local apart, why = worker.decode(with_line(with_line(full, "asserted 1"), "test-hit 63 7"))
  assert(apart == nil and why:find("its hits list 1048577 lines", 1, true) ~= nil, why)
end

--- The hits of a load reported again, the same lines of the same modules, are the one table the first report had
--- of them, by which the runner knows a load it has taken; a load that differs in a line is another. A `load-hit`
--- line met apart from the rest is read into the report that holds it alone, and one that is no hit, or a line of
--- another kind among them, is read as it is where it stands.
local function test_the_hits_of_a_load_reported_again_are_one_table()
  local function text_of(loaded: integer, tested: integer): string
    return report_text({ ["internal.build.a"] = { [3] = true, [loaded] = true }, ["internal.build.b"] = { [11] = true } },
      { ["internal.build.a"] = { [tested] = true } })
  end
  --- The lines `hits` holds of `path`, as text; "" where none.
  local function runs(hits: {string:worker.Lines}, path: string): string
    local lines = hits[path]
    return if lines ~= nil then lines.runs else "" end
  end
  local first = assert(worker.decode(text_of(5, 7)))
  local again = assert(worker.decode(text_of(5, 9)))
  local other = assert(worker.decode(text_of(6, 7)))
  assert(first.load_hits == again.load_hits, "the same load was read into two tables")
  assert(first.load_hits ~= other.load_hits, "another load was read as the first")
  assert(runs(other.load_hits, "internal.build.a") == "3,6" and runs(first.load_hits, "internal.build.b") == "11")
  -- More loads than are remembered: the first is forgotten, and read again into what it held.
  for line = 100, 120 do
    assert(worker.decode(text_of(line, 7)))
  end
  local late = assert(worker.decode(text_of(5, 7)))
  assert(late.load_hits ~= first.load_hits, "a load is remembered past the newest few")
  assert(runs(late.load_hits, "internal.build.a") == "3,5" and runs(late.load_hits, "internal.build.b") == "11" and
      runs(late.test_hits, "internal.build.a") == "7")
  -- A hit of the load written after the test's is the report's own: the table the next report shares lacks it.
  local text = text_of(5, 7)
  -- 696e7465726e616c2e6275696c642e63 spells internal.build.c.
  local apart = assert(worker.decode(with_line(text, "load-hit 696e7465726e616c2e6275696c642e63 2")))
  local shared = assert(worker.decode(text))
  assert(runs(apart.load_hits, "internal.build.c") == "2" and runs(apart.load_hits, "internal.build.b") == "11")
  assert(shared.load_hits["internal.build.c"] == nil, "a line of one report was added to the table others share")
  assert(apart.load_hits ~= shared.load_hits)
  -- A line of another kind among the load's is read where it stands, and the hits around it are the report's.
  local among = assert(worker.decode((text:gsub("(\nload%-hit [^\n]*)", "%1\nloaded 0", 1))))
  assert(among.loaded == false and runs(among.load_hits, "internal.build.a") == "3,5" and
      runs(among.load_hits, "internal.build.b") == "11")
  -- A hit of the load written after the report's end is text after it, as any line there is.
  local _, after_trouble = worker.decode(worker.encode(passing({})) .. "load-hit 696e7465726e616c2e6275696c642e63 2\n")
  assert(after_trouble == "text after the end of the report", after_trouble)
  -- One that is no hit is no report, the first time and once others like it are remembered.
  for _ = 1, 2 do
    assert(worker.decode((text:gsub("(\nload%-hit [^\n]*)", "%1\nload-hit zz 1", 1))) == nil)
    assert(worker.decode((text:gsub("(\nload%-hit [^\n]*)", "%1\nload-hit", 1))) == nil)
  end
  -- The line that is none is the one named, though its block is read as one.
  for _, tag in ipairs({ "load-hit", "test-hit" }) do
    local none, says = worker.decode((text:gsub("(\n" .. tag:gsub("%-", "%%-") .. " [^\n]*)", "%1\n" .. tag .. " zz 1", 1)))
    assert(none == nil and says == "a malformed hit, or one of more than 1048576 lines: " .. tag .. " zz 1", says)
  end
end

--- A module's lines are written as runs of consecutive lines, dense ones (a pure store's import, a line an
--- instruction) walked rather than sorted. A module none of whose lines was hit is not written, so what is written is
--- never an empty list.
local function test_hits_are_written_as_runs_of_lines()
  local dense: mut {integer:boolean} = {}
  for line = 16777217, 16777300 do
    dense[line] = true
  end
  dense[16777250] = nil
  local sparse: {integer:boolean} = { [1] = true, [2] = true, [900] = true, [40000] = true }
  local text = report_text({ ["internal.build.a"] = dense, ["internal.build.b"] = sparse }, { ["internal.build.c"] = {} })
  assert(text:find(" 16777217%+32,16777251%+49\n") ~= nil, text)
  assert(text:find(" 1%+1,900,40000\n") ~= nil, text)
  assert(not text:find("test-hit", 1, true), "a module with no line hit was written")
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
  local function reported(violations: mut {worker.Violation}?, dropped: integer?): worker.Report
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
  assert(options.process_group == true and options.policy == nil and options.stdin == "null")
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
  assert(garbage:find("is malformed", 1, true) ~= nil, garbage)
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
  report.skipped = "unchecked"
  local ran = ended(report, { ["suite.tl"] = { [12] = true } })
  local outcomes: {Child.Result} = { { ...ran, ok = false, code = 7 },
    { ...ran, ok = false, code = nil, signal = 9 }, { ...ran, ok = false } }
  for i, result in ipairs(outcomes) do
    local judged = worker.judge({ result = result, trouble = "", timeout_ns = Clock.seconds(1),
      sandboxed = false })
    assert(not judged.passed and judged.skipped == "")
    local judged_report = judged.report
    assert(judged_report ~= nil)
    local suite_hits = assert(judged_report.test_hits["suite.tl"], "the judged report has test hits for suite.tl")
    assert(suite_hits.runs == "12")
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

--- A bench's `n` follows the rate of the batch before, or doubles where that says little. It has a greatest value.
local function test_a_benchs_next_n_follows_its_rate()
  local ms = 1000 * 1000
  assert(worker.next_operations(10, 10 * ms, 50 * ms) == 60)
  assert(worker.next_operations(10, 50 * ms - 1, 50 * ms) == 12)
  assert(worker.next_operations(2, 50 * ms - 1, 50 * ms) == 3)
  -- One operation, which a body may do on a smaller fixture, and a batch too short to measure.
  assert(worker.next_operations(1, 5 * ms, 50 * ms) == 2)
  assert(worker.next_operations(10, ms - 1, 50 * ms) == 20 and worker.next_operations(10, 0, 50 * ms) == 20)
  assert(worker.next_operations(1 << 29, ms, 60000 * ms) == (1 << 30))
end

--- The batch that first takes the target is the first of those timed, not thrown away; `n` grows until it does.
local function test_the_batch_that_sizes_a_bench_is_its_first_round(tmp: string)
  local handed: mut {integer} = {}
  local target = Clock.seconds(1) // 50
  local timing = worker.time_bench(function(b: Bench.B)
    handed[#handed + 1] = b.n
    b.bytes = b.n
    -- 10 us an operation, by the clock it is timed by.
    local ends = Clock.monotonic_ns() + b.n * 10000
    while Clock.monotonic_ns() < ends do end
  end, tmp, target, 3)
  assert(#timing.batches == 3 and timing.bytes == timing.n)
  assert(timing.batches[1]! >= target, "the batch that sized the bench is not among those timed")
  local of_size = 0
  for i, n in ipairs(handed) do
    if n == timing.n then of_size = of_size + 1 end
    assert(i == 1 or n >= handed[i - 1]!, "a batch was smaller than the one before")
  end
  assert(handed[1] == 1 and of_size == 3, "the bench was called " .. tostring(of_size) .. " times at its size")
end
