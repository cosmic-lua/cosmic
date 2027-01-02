--- [`tree.tl`] with a fake world: the command line, what a change's diff says, the order of the runs, the proof of a
--- grader, a round with its budget, and a round that goes on. No tree is built and no agent is started.
local Agent = require("eval.agent")
local Clock = require("cosmic.clock")
local HeldClock = require("cosmic.clock.testing")
local Fs = require("cosmic.fs")
local Runs = require("eval.runs")
local Sandbox = require("cosmic.sandbox")
local Solve = require("eval.solve")
local Test = require("cosmic.test")
local Tree = require("eval.tree")
local TreeTasks = require("eval.tree_tasks")

Test.policy{ grants = { { path = "eval/testdata/", letters = "r" }, { path = ".github/workflows/agent-eval.yml", letters = "r" }, { path = "/bin/echo", letters = "r" }, { path = "/bin/sh", letters = "r" } } }

local function options(list: {string}): Tree.Options
  local parsed, why = Tree.parse(list)
  return (assert(parsed, why))
end

local function refused(list: {string}, want: string)
  local parsed, why = Tree.parse(list)
  assert(parsed == nil and tostring(why):find(want, 1, true) ~= nil, tostring(why))
end

local function test_the_command_line_names_arms_and_what_each_has()
  local o = options({ "--arm", "old=main~3", "--arm", "new=HEAD", "--out", "/o", "--model", "haiku", "--effort", "new=high",
    "--tasks", "tree-cert-mode,tree-ignore-stars", "--round-usd", "5" })
  assert(#o.arms == 2 and #o.tasks == 2 and o.reps == 3 and o.run_usd == 1 and o.round_usd == 5)
  assert(o.arms[1]!.commit == "main~3" and o.arms[1]!.model == "haiku" and o.arms[1]!.effort == nil)
  assert(o.arms[2]!.effort == "high" and not o.openrouter)
  assert(#options({ "--arm", "a=HEAD", "--out", "/o", "--prepare", "--tasks", "all,tree-cert-mode" }).tasks == #TreeTasks.all)
  assert(#options({ "--arm", "a=HEAD", "--out", "/o", "--prepare" }).tasks == #TreeTasks.all)
end

local function test_a_round_is_refused_without_a_budget_or_with_a_bad_value()
  refused({ "--arm", "a=HEAD", "--out", "/o" }, "give --round-usd")
  refused({ "--arm", "a=HEAD", "--out", "/o", "--round-usd", "0.5" }, "no less than --run-usd")
  refused({ "--arm", "a=HEAD", "--out", "/o", "--round-usd", "much" }, "take dollars")
  refused({ "--arm", "a=HEAD", "--out", "o", "--prepare" }, "absolute path")
  refused({ "--arm", "a=--all", "--out", "/o", "--prepare" }, "NAME=COMMIT")
  refused({ "--arm", "a=x", "--arm", "a=y", "--out", "/o", "--prepare" }, "two arms named a")
  refused({ "--arm", "a=x", "--model", "b=haiku", "--out", "/o", "--prepare" }, "--model b: name an --arm")
  refused({ "--arm", "a=x", "--tasks", "none", "--out", "/o", "--prepare" }, "no task none")
  refused({ "--arm", "a=x", "--part", "0/2", "--out", "/o", "--prepare" }, "--part takes K/N")
  refused({ "--arm", "a=x", "--part", "3/2", "--out", "/o", "--prepare" }, "--part takes K/N")
  refused({ "--arm", "a=x", "--part", "2", "--out", "/o", "--prepare" }, "--part takes K/N")
  refused({ "--arm", "a=x", "--part", "3/4", "--reps", "2", "--out", "/o", "--prepare" }, "holds none of 2 reps")
  refused({ "--arm", "a=x", "--provider", "other", "--out", "/o", "--prepare" }, "anthropic or openrouter")
end

--- Every task has the diff its name leads to, with a test module to grade it and a source file to undo.
local function test_every_task_has_a_change_with_tests_and_a_source()
  for _, task in ipairs(TreeTasks.all) do
    local diff = assert(Fs.read("eval/testdata/files/" .. task.name .. "/change.diff"))
    local tests = Tree.tests_of(diff)
    assert(#tests > 0, task.name)
    local _, files = diff:gsub("\n%+%+%+ b/", "")
    assert(files > #tests, task.name)
    for _, path in ipairs(tests) do
      -- A prompt that names the tests would tell the run where its grade is.
      assert(TreeTasks.prompt(task):find(path, 1, true) == nil, task.name)
    end
  end
end

local function test_a_grade_or_a_build_gets_no_credential()
  local host: {string: string} = { PATH = "/bin", HOME = "/root", ANTHROPIC_API_KEY = "k", OPENROUTER_API_KEY = "o",
    HTTPS_PROXY = "http://p", SSL_CERT_FILE = "/ca", SERVICE_TOKEN = "g" }
  local plain = Tree.environment(host, "/h")
  assert(plain["HOME"] == "/h" and plain["PATH"] == "/bin" and plain["HTTPS_PROXY"] == "http://p" and plain["SSL_CERT_FILE"] == "/ca")
  assert(plain["ANTHROPIC_API_KEY"] == nil and plain["OPENROUTER_API_KEY"] == nil and plain["SERVICE_TOKEN"] == nil)
  local signed = Tree.environment(host, "/h", "ANTHROPIC")
  assert(signed["ANTHROPIC_API_KEY"] == "k" and signed["OPENROUTER_API_KEY"] == nil and signed["SERVICE_TOKEN"] == nil)
end

--- The compiles of the host's fixed tree serve what is built before the runs, and no run and no grade.
local function test_the_hosts_compiles_reach_no_run()
  assert(Tree.preparing({ HOME = "/root" }, "/h")["COSMIC_BUILD_CACHE"] == "/root/.cache/cosmic/build/cache.db")
  local host: {string: string} = { HOME = "/root", COSMIC_BUILD_CACHE = "/c/cache.db" }
  assert(Tree.preparing(host, "/h")["COSMIC_BUILD_CACHE"] == "/c/cache.db" and Tree.preparing(host, "/h")["HOME"] == "/h")
  assert(Tree.environment(host, "/h", "ANTHROPIC")["COSMIC_BUILD_CACHE"] == nil)
end

local function test_the_agent_is_held_to_the_runs_budget()
  local o = options({ "--arm", "a=HEAD", "--effort", "low", "--provider", "openrouter", "--run-usd", "0.25", "--round-usd",
    "1", "--out", "/o" })
  assert(table.concat(Tree.command(o.arms[1]!, o, "do it"), " ") == "bin/cosmic agent ask --model sonnet --commands " ..
      "--budget cost=0.2500 --provider openrouter --effort low do it")
end

local function test_every_arm_of_a_task_runs_before_the_next_task()
  local o = options({ "--arm", "a=x", "--arm", "b=y", "--reps", "2", "--tasks", "tree-cert-mode,tree-ignore-stars",
    "--out", "/o", "--prepare" })
  o = { ...o, reps = 3 }
  local order: mut {string} = {}
  for _, job in ipairs(Tree.jobs(o, function(job: Tree.Job): boolean return job.rep == 3 end)) do
    order[#order + 1] = job.arm.name .. job.task.name:sub(6, 6) .. tostring(job.rep)
  end
  assert(table.concat(order, " ") == "ac1 bc1 bi1 ai1 bc2 ac2 ai2 bi2", table.concat(order, " "))
end

--- Adds to `names` the runs of 7 reps that `tasks` and `--part` make for two arms, each by its arm, task and rep.
local function add_runs(names: mut {string}, tasks: string, part: string)
  local o = options({ "--arm", "a=x", "--arm", "b=y", "--reps", "7", "--out", "/o", "--prepare", "--tasks", tasks, "--part", part })
  for _, job in ipairs(Tree.jobs(o, function(_: Tree.Job): boolean return false end)) do
    names[#names + 1] = job.arm.name .. " " .. job.task.name .. " " .. tostring(job.rep)
  end
end

--- The jobs of agent-eval.yml together make each run of a round once, and no job holds two tasks of one slot.
local function test_the_workflows_jobs_make_a_whole_round()
  local text = assert(Fs.read(".github/workflows/agent-eval.yml"))
  local made: mut {string} = {}
  for tasks, part in text:gmatch('{tasks: "([^"]+)", part: "([^"]+)"}') do
    add_runs(made, tasks, part)
    local slots: mut {integer: string} = {}
    for i, task in ipairs(TreeTasks.all) do
      if ("," .. tasks .. ","):find("," .. task.name .. ",", 1, true) ~= nil then
        assert(slots[i % 2] == nil, task.name .. " shares a slot with " .. tostring(slots[i % 2]))
        slots[i % 2] = task.name
      end
    end
  end
  local whole: mut {string} = {}
  add_runs(whole, "all", "1/1")
  assert(#whole == 2 * 7 * #TreeTasks.all)
  -- What shares the round's dollars among the jobs.
  assert(text:find('EVAL_PAIRS: "' .. tostring(#TreeTasks.all // 2) .. '"', 1, true) ~= nil)
  table.sort(made)
  table.sort(whole)
  assert(table.concat(made, "\n") == table.concat(whole, "\n"))
end

--- A world where a grade passes as `passes` says, and each run spends `cost`.
local record Fake
  world: Tree.World
  said: mut {string}
  --- The agent's commands, in order.
  asked: mut {{string}}
  --- What each grade is given, in order: the tree and whether the change was put back since the tree was laid.
  graded: mut {string}
end

local function fake(cost: number, passes: function(dir: string, fixed: boolean): boolean): Fake
  local said: mut {string} = {}
  local asked: mut {{string}} = {}
  local graded: mut {string} = {}
  local fixed: mut {string: boolean} = {}
  local function answer(code: integer, stdout: string): Agent.Output
    return { code = code, stdout = stdout, stderr = "", seconds = 3 }
  end
  local world: Tree.World = { env = { HOME = "/root", PATH = "/bin", ANTHROPIC_API_KEY = "k" }, installed = function(_: string): (string, Solve.Program) | (nil, string)
    return nil, "no claude here"
  end, say = function(line: string)
    said[#said + 1] = line
  end, spent = function(_: string): Runs.Spent?
    return { requests = 2, input = 1, output = 2, cache_read = 3, cache_write = 4, cost = cost, seconds = 1, tools = 1,
      runs = 1, refused = 0, codes = {}, causes = {}, layers = {}, guesses = {}, resends = 0, sorts = 0, helpers = {},
      printed = { ["cosmic test"] = 400 }, first_read = 0, start = 9000, subagents = 0.02, compactions = 0 }
  end, run = function(argv: {string}, cwd: string, env: {string: string}, _: integer,
                      _policy?: Sandbox.Policy): Agent.Output
    if argv[2] == "rev-parse" then return answer(0, (argv[4]!:sub(1, 1):rep(40)) .. "\n") end
    if argv[2] == "agent" then
      assert(env["ANTHROPIC_API_KEY"] == "k")
      asked[#asked + 1] = argv
      return answer(0, "done")
    end
    assert(env["ANTHROPIC_API_KEY"] == nil, "only the agent is signed in")
    if argv[2] == "apply" then
      fixed[cwd] = true
      return answer(0, "")
    end
    local script = argv[3] or ""
    if script:find('cp -a "$dir/clean/work" "$slot/work"', 1, true) ~= nil then
      fixed[argv[5]! .. "/work"] = false
    elseif script:find('bin/cosmic test "$@"', 1, true) ~= nil then
      local slot, dir = argv[5]!, argv[6]!
      graded[#graded + 1] = dir .. (if fixed[slot .. "/work"] == true then " fixed" else "" end)
      return answer(if passes(dir, fixed[slot .. "/work"] == true) then 0 else 1 end, "graded")
    end
    return answer(0, "")
  end }
  return { world = world, said = said, asked = asked, graded = graded }
end

--- Makes the directories the fake lays none of.
local function lay(dir: string, commits: {string}, tasks: {string})
  for _, commit in ipairs(commits) do
    for _, task in ipairs(tasks) do
      assert(Fs.mkdirs(dir .. "/trees/" .. commit:rep(12) .. "/" .. task))
    end
  end
end

local function test_a_task_whose_grader_is_not_proved_leaves_every_arm(dir: string)
  local tasks <const>: {string} = { "tree-cert-mode", "tree-ignore-stars" }
  lay(dir, { "x", "y" }, tasks)
  -- On y the tests of tree-cert-mode pass without the change. A run's grade passes where nothing is put back.
  local proving = 0
  local f = fake(0.1, function(at: string, put_back: boolean): boolean
    if at:find("yyyy", 1, true) ~= nil and at:find("cert-mode", 1, true) ~= nil then return true end
    proving = proving + 1
    return put_back or proving > 6
  end)
  local status = Tree.main({ "--arm", "a=x", "--arm", "b=y", "--out", dir, "--tasks", table.concat(tasks, ","), "--reps", "2",
    "--jobs", "1", "--round-usd", "9" }, f.world)
  assert(status == 1, table.concat(f.said, "\n"))
  assert(table.concat(f.said, "\n"):find("UNFIT: tree-cert-mode on yyyyyyyyyyyy, so no arm runs it: its tests pass without the " ..
      "change", 1, true) ~= nil, table.concat(f.said, "\n"))
  assert(#f.asked == 4)
  for _, argv in ipairs(f.asked) do
    assert(argv[#argv]!:find("ignores case", 1, true) ~= nil, argv[#argv])
  end
  local report = assert(Fs.read(dir .. "/report.md"))
  assert(report:find("- a: $0.1000", 1, true) ~= nil and report:find("- b: $0.1000", 1, true) ~= nil, report)
  assert(report:find("cosmic test 100", 1, true) ~= nil, report)
  assert(report:find("; a run starts at 9000 tokens; its subagents cost $0.0200 of it", 1, true) ~= nil, report)
  -- The same command again asks nothing more, and proves only what was not proved.
  local before = #f.graded
  assert(Tree.main({ "--arm", "a=x", "--arm", "b=y", "--out", dir, "--tasks", table.concat(tasks, ","), "--reps", "2",
    "--jobs", "1", "--round-usd", "9" }, f.world) == 1)
  assert(#f.asked == 4 and #f.graded == before + 1)
  -- It does not go on with other limits, which would make its runs two kinds.
  assert(Tree.main({ "--arm", "a=x", "--arm", "b=y", "--out", dir, "--tasks", table.concat(tasks, ","), "--reps", "2",
    "--jobs", "1", "--round-usd", "9", "--timeout", "60" }, f.world) == 2)
end

local function test_no_run_starts_that_could_pass_the_rounds_budget(dir: string)
  lay(dir, { "x" }, { "tree-cert-mode" })
  local f = fake(0.9, function(_: string, put_back: boolean): boolean return put_back end)
  local status = Tree.main({ "--arm", "a=x", "--out", dir, "--tasks", "tree-cert-mode", "--reps", "5", "--round-usd", "2.5" },
    f.world)
  -- Two runs spend $1.80, and a third may spend $1.
  assert(status == 3 and #f.asked == 2, table.concat(f.said, "\n"))
  assert(f.said[#f.said]!:find("stopped: the next run could pass --round-usd: $1.80 is spent", 1, true) ~= nil, f.said[#f.said])
  -- eval/steps.tl finds the failed runs by this line.
  assert(Fs.read(dir .. "/runs/a/tree-cert-mode-1/grade.txt") == "grade: fail\ngraded")
end

local function test_a_round_stops_where_the_first_run_asked_no_model(dir: string)
  lay(dir, { "x" }, { "tree-cert-mode" })
  local f = fake(0, function(_: string, put_back: boolean): boolean return put_back end)
  local world: Tree.World = { ...f.world, spent = function(_: string): Runs.Spent? return nil end }
  assert(Tree.main({ "--arm", "a=x", "--out", dir, "--tasks", "tree-cert-mode", "--round-usd", "9", "--jobs", "1" }, world) == 3)
  assert(#f.asked == 1 and f.said[#f.said]!:find("no run was answered yet", 1, true) ~= nil, f.said[#f.said])
  -- What was paid stays paid when the run is made again, a run that never ended included.
  assert(Fs.append(dir .. "/paid.txt", "8.5\n"))
  assert(Tree.main({ "--arm", "a=x", "--out", dir, "--tasks", "tree-cert-mode", "--round-usd", "9", "--jobs", "1" }, f.world) == 3)
  assert(#f.asked == 1 and f.said[#f.said]!:find("$8.50 is spent", 1, true) ~= nil, f.said[#f.said])
end

local function test_a_run_that_was_cut_off_pays_its_limit(dir: string)
  lay(dir, { "x" }, { "tree-cert-mode" })
  local f = fake(0.1, function(_: string, put_back: boolean): boolean return put_back end)
  local world: Tree.World = { ...f.world, run = function(argv: {string}, cwd: string, env: {string: string}, seconds: integer,
                                                         policy?: Sandbox.Policy): Agent.Output
    local ran = f.world.run(argv, cwd, env, seconds, policy)
    return if argv[2] == "agent" then { ...ran, code = 124 } else ran end
  end }
  assert(Tree.main({ "--arm", "a=x", "--out", dir, "--tasks", "tree-cert-mode", "--round-usd", "9", "--run-usd", "0.4", "--reps", "1" }, world) == 0)
  assert(f.said[#f.said]!:find("$0.4000; $0.40 in all", 1, true) ~= nil, f.said[#f.said])
end

local function test_preparing_asks_no_model_and_needs_no_credential(dir: string)
  lay(dir, { "x" }, { "tree-cert-mode" })
  local f = fake(0, function(_: string, put_back: boolean): boolean return put_back end)
  local world: Tree.World = { ...f.world, env = { HOME = "/root" } }
  assert(Tree.main({ "--arm", "a=x", "--out", dir, "--tasks", "tree-cert-mode", "--prepare" }, world) == 0)
  assert(#f.asked == 0 and #f.graded == 2 and f.graded[2]!:find(" fixed", 1, true) ~= nil)
  assert(Tree.main({ "--arm", "a=x", "--out", dir, "--tasks", "tree-cert-mode", "--round-usd", "9" }, world) == 2)
end

local function test_an_arm_of_claude_code_works_in_its_sandbox_and_is_graded_alike(dir: string)
  lay(dir, { "x" }, { "tree-cert-mode" })
  local f = fake(0.1, function(_: string, put_back: boolean): boolean return put_back end)
  local held: mut {Sandbox.Policy} = {}
  local transcript = '{"type":"assistant","message":{"id":"m","model":"claude-haiku-5-5","content":[],"usage":{"input_tokens":7}}}\n' ..
    '{"type":"result","total_cost_usd":0.25,"modelUsage":{"claude-haiku-5-5":{"outputTokens":9}}}\n'
  local world: Tree.World = { ...f.world, installed = function(_: string): (string, Solve.Program) | (nil, string)
    return "/opt/claude", { reads = { "/opt/claude" }, path = {} }
  end, run = function(argv: {string}, cwd: string, env: {string: string}, seconds: integer, policy?: Sandbox.Policy): Agent.Output
    if argv[1] ~= "/opt/claude" then return f.world.run(argv, cwd, env, seconds) end
    held[#held + 1] = assert(policy, "it has no sandbox")
    assert(env["ANTHROPIC_API_KEY"] == "k" and cwd == dir .. "/slots/1/work" and env["HOME"]!:find(dir .. "/slots/1/home", 1, true) == 1)
    return { code = 0, stdout = transcript, stderr = "", seconds = 5 }
  end }
  local status = Tree.main({ "--arm", "cosmic=x", "--arm", "claude=x", "--runner", "claude=claude", "--model", "claude-haiku-5-5",
    "--out", dir, "--tasks", "tree-cert-mode", "--reps", "1", "--jobs", "2", "--round-usd", "9" }, world)
  assert(status == 0, table.concat(f.said, "\n"))
  assert(#held == 1 and #f.asked == 1)
  local report = assert(Fs.read(dir .. "/report.md"))
  assert(report:find("claude=claude-haiku-5-5 (Claude Code)", 1, true) ~= nil and report:find("claude: 0 of 1 passed; $0.2500", 1, true) ~= nil, report)
end

local function test_an_arm_of_pi_is_held_and_graded_alike(dir: string)
  lay(dir, { "x" }, { "tree-cert-mode" })
  local f = fake(0.1, function(_: string, put_back: boolean): boolean return put_back end)
  local held: mut {string} = {}
  assert(Fs.mkdirs(dir .. "/pi"))
  local world: Tree.World = { ...f.world, installed = function(runner: string): (string, Solve.Program) | (nil, string)
    assert(runner == "pi")
    return dir .. "/pi/pi", { reads = { dir .. "/pi" }, path = {} }
  end, run = function(argv: {string}, cwd: string, env: {string: string}, seconds: integer, policy?: Sandbox.Policy): Agent.Output
    if argv[1] ~= dir .. "/pi/pi" then return f.world.run(argv, cwd, env, seconds) end
    for _, grant in ipairs(Sandbox.paths((assert(policy, "it has no sandbox")))) do
      held[#held + 1] = grant.path .. "=" .. grant.letters
    end
    assert(assert(Fs.status(env["HOME"]! .. "/.pi/agent/extensions/budget.js")).exists)
    assert(Fs.mkdirs(env["HOME"]! .. "/.pi/sessions"))
    assert(Fs.write(env["HOME"]! .. "/.pi/sessions/1.jsonl", '{"type":"message","message":{"role":"assistant","content":[],"usage":{"totalTokens":9,"output":9,' ..
        '"cost":{"total":0.25}}}}\n'))
    return { code = 0, stdout = "done", stderr = "", seconds = 5 }
  end }
  assert(Tree.main({ "--arm", "cosmic=x", "--arm", "p=x", "--runner", "p=pi", "--model", "claude-haiku-5-5", "--out", dir,
    "--tasks", "tree-cert-mode", "--reps", "1", "--round-usd", "9" }, world) == 0, table.concat(f.said, "\n"))
  assert((" " .. table.concat(held, " ") .. " "):find(" " .. dir .. "/pi=rx ", 1, true) ~= nil, table.concat(held, " "))
  local report = assert(Fs.read(dir .. "/report.md"))
  assert(report:find("p=claude-haiku-5-5 (Pi)", 1, true) ~= nil and report:find("p: 0 of 1 passed; $0.2500", 1, true) ~= nil, report)
  local none, why = Tree.parse({ "--arm", "p=x", "--runner", "pi", "--provider", "openrouter", "--out", dir, "--round-usd", "9" })
  assert(none == nil and why:find("Claude API alone", 1, true) ~= nil)
end

local function test_a_claude_run_past_its_deadline_fails_and_is_paid_for(dir: string)
  lay(dir, { "x" }, { "tree-cert-mode" })
  local f = fake(0.1, function(_: string, put_back: boolean): boolean return put_back end)
  local cut = '{"type":"assistant","message":{"id":"m","model":"m","usage":{"input_tokens":7,"output_tokens":1},"content":[' ..
    '{"type":"tool_use","id":"t","name":"Bash","input":{"command":"bin/cosmic-bootstrap docs x"}}]}}\n' ..
    '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t","content":"the fix"}]}}\n'
  local world: Tree.World = { ...f.world, installed = function(_: string): (string, Solve.Program) | (nil, string)
    return "/opt/claude", { reads = {}, path = {} }
  end, run = function(argv: {string}, cwd: string, env: {string: string}, seconds: integer, _policy?: Sandbox.Policy): Agent.Output
    if argv[1] ~= "/opt/claude" then return f.world.run(argv, cwd, env, seconds) end
    return { code = 124, stdout = cut, stderr = "", seconds = 5 }
  end }
  assert(Tree.main({ "--arm", "a=x", "--runner", "claude", "--out", dir, "--tasks", "tree-cert-mode", "--reps", "1",
    "--run-usd", "0.5", "--round-usd", "9" }, world) == 0, table.concat(f.said, "\n"))
  assert(assert(Fs.read(dir .. "/paid.txt")) == "0.500000\n0.000000\n")
  local db = assert(Runs.open(dir .. "/runs.db"))
  local made = assert(Runs.results(db, dir:match("([^/]+)$") or ""))[1]!
  assert(made.grade == "fail" and made.why!:find("pinned release", 1, true) ~= nil and assert(made.spent).cost == 0.5)
  assert(db:close())
end

local function test_a_program_is_found_by_its_absolute_path_or_in_the_directory(dir: string)
  assert(Fs.write(dir .. "/here", "#!/bin/sh\necho here\n", 448))
  local run = Tree.real().run
  assert(run({ "/bin/echo", "hi" }, dir, {}, 10).stdout == "hi\n")
  assert(run({ "./here" }, dir, {}, 10).stdout == "here\n")
end

local function test_a_run_waits_for_those_under_way_to_say_what_they_cost(dir: string)
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  local tasks <const>: {string} = { "tree-cert-mode", "tree-service-hosts" }
  lay(dir, { "x" }, tasks)
  local f = fake(0.1, function(_: string, put_back: boolean): boolean return put_back end)
  local world: Tree.World = { ...f.world, run = function(argv: {string}, cwd: string, env: {string: string}, seconds: integer,
                                                         _policy?: Sandbox.Policy): Agent.Output
    if argv[2] == "agent" then assert(Clock.sleep(Clock.seconds(1) // 5)) end
    return f.world.run(argv, cwd, env, seconds)
  end }
  -- Only one run's limit fits at once, and both runs fit once the first says its cost.
  assert(Tree.main({ "--arm", "a=x", "--out", dir, "--tasks", table.concat(tasks, ","), "--reps", "1", "--jobs", "2",
    "--round-usd", "1.5" }, world) == 0, table.concat(f.said, "\n"))
  assert(#f.asked == 2)
end
