--- Runs small tasks in cosmic's own tree and says what each solved one costs, to compare two versions of cosmic, or two
--- agents or models on one: what an agent pays to work on cosmic with its tool, its errors, its docs and its source as
--- they are at a commit.
---
---     eval/tree --arm NAME=COMMIT [--arm NAME=COMMIT ...] --out DIR [--prepare]
---         [--runner [NAME=]agent|claude|pi] [--model [NAME=]M] [--effort [NAME=]LEVEL] [--provider anthropic|openrouter] [--tasks T,...|all]
---         [--reps N] [--part K/N] [--jobs N] [--timeout S] [--run-usd N] [--round-usd N]
---
--- A task ([`tree_tasks.tl`]) is a landed fix, undone in each arm's own commit: the run gets the tree without it and
--- without its tests, and is graded by those tests. An arm does not start from the fix's parent, since a tool rebuilds
--- itself from the tree it works in, and two arms would run the same old tool.
---
--- `--prepare` lays every task for every commit and stops: it asks no model. It undoes the change, builds the tree's
--- tool, and proves the grader: the tests must fail on the tree as laid, and pass with the change put back. A round
--- prepares what is not prepared yet, before its first run. A task that is not proved on one commit is unfit, said on
--- standard error, and run for no arm.
---
--- A run is laid in one of `--jobs` slots, <out>/slots/<n>: `work` is its checkout and `home` its HOME, both laid anew
--- for each run at the same path, as a build directory is named by its tree's path and zig's caches hold paths. A task
--- always has the same slot, and <out>/trees/<commit>/<task> keeps its tree and its built tool, as each run starts. The
--- checkout is a repository of one commit with no remote, so its history does not tell the fix. The arms run in turn within a rep, `--jobs` runs at once.
---
--- `--part` K/N makes every Nth rep alone, from the Kth on, under the number that it has in the whole round. N rounds, one
--- for each K, make what one round without it does, on as many machines. Each has its own `--round-usd`.
---
--- `--runner` says who works: `agent`, the arm's own `cosmic agent`, or a program of the host with the checkout's
--- instructions and its usual tools: `claude`, Claude Code ([`claude.tl`]), or `pi`, Pi ([`pi.tl`]), which asks the Claude
--- API alone. The tasks and the grades are the same.
---
--- Every run is a row of <out>/runs.db (eval/runs.tl), and the same command goes on where a round stopped.
--- <out>/runs/<arm>/<task>-<rep> keeps the agent's words, its session, its change and the grade. `--run-usd` ends a run
--- that has spent as much, and no run starts once the round's runs, with those under way at their limit, could pass
--- `--round-usd`. The report is <out>/report.md ([`AgentReport.report`]).
local Agent = require("eval.agent")
local AgentReport = require("eval.agent_report")
local AgentSpent = require("eval.agent_spent")
local Child = require("cosmic.child")
local Claude = require("eval.claude")
local Clock = require("cosmic.clock")
local Credential = require("eval.credential")
local Env = require("cosmic.env")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local Pi = require("eval.pi")
local Proc = require("cosmic.proc")
local Printed = require("eval.printed")
local Runs = require("eval.runs")
local Sandbox = require("cosmic.sandbox")
local Solve = require("eval.solve")
local Sqlite = require("cosmic.sqlite")
local TreeTasks = require("eval.tree_tasks")

local record Tree
  --- One side of a comparison.
  record Arm
    name: string
    --- The commit, as given and then as its full hash.
    commit: string
    --- Who works (`--runner`): "agent", or a key of `GUESTS`.
    runner: string
    model: string
    effort?: string
  end

  record Options
    arms: {Arm}
    out: string
    tasks: {TreeTasks.Task}
    reps: integer
    --- The reps this round makes (`--part`): every `parts`th, from `part` on.
    part: integer
    parts: integer
    jobs: integer
    timeout: integer
    --- Whether the agent asks OpenRouter (`--provider openrouter`), and not the Claude API.
    openrouter: boolean
    run_usd: number
    round_usd: number
    prepare: boolean
  end

  --- What a round does to the world. A test gives a fake.
  record World
    env: {string: string}
    --- Runs `argv` in `cwd` with `env` for at most `seconds`, held to `policy`, which gives the environment, where there is one.
    run: function(argv: {string}, cwd: string, env: {string: string}, seconds: integer, policy?: Sandbox.Policy): Agent.Output
    --- What the newest session of the database at `path` spent; nil where there is none.
    spent: function(path: string): Runs.Spent?
    --- The host's program of a runner, "claude" or "pi": its path, and what its sandbox gives for it.
    installed: function(runner: string): (string, Solve.Program) | (nil, string)
    say: function(line: string)
  end

  --- A run to make.
  record Job
    arm: Arm
    task: TreeTasks.Task
    rep: integer
  end
end

--- The runners that are programs of the host, and what a report calls them.
local GUESTS <const>: {string: string} = { claude = "Claude Code", pi = "Pi" }

local SPEC <const>: {string: Flags.Option} = {
  ["--arm"] = { value = "NAME=COMMIT", required = true },
  ["--out"] = { value = "DIR", required = true },
  ["--prepare"] = {},
  ["--runner"] = { value = "[NAME=]agent|claude|pi" },
  ["--model"] = { value = "[NAME=]M" },
  ["--effort"] = { value = "[NAME=]LEVEL" },
  ["--provider"] = { value = "anthropic|openrouter", default = "anthropic" },
  ["--tasks"] = { value = "T,...|all", default = "all" },
  ["--reps"] = { value = "N", integer = { min = 1 }, default = "3" },
  ["--part"] = { value = "K/N", default = "1/1" },
  ["--jobs"] = { value = "N", integer = { min = 1 }, default = "2" },
  ["--timeout"] = { value = "S", integer = { min = 1 }, default = "1800" },
  ["--run-usd"] = { value = "N", default = "1" },
  ["--round-usd"] = { value = "N" },
}

local USAGE <const> = "usage: eval/tree --arm NAME=COMMIT [--arm NAME=COMMIT ...] --out DIR [--prepare] " ..
  "[--runner [NAME=]agent|claude|pi] [--model [NAME=]M] [--effort [NAME=]LEVEL] [--provider anthropic|openrouter] [--tasks T,...|all] [--reps N] " ..
  "[--part K/N] [--jobs N] [--timeout S] [--run-usd N] --round-usd N"

--- The value `option` has for each arm: that of NAME=VALUE for the arm it names, a bare VALUE for every other.
local function by_arm(values: {string}, arms: {string: boolean}, option: string): ({string: string}, string?) | (nil, string)
  local every: string? = nil
  local own: mut {string: string} = {}
  for _, value in ipairs(values) do
    local name, rest = value:match("^([%w_-]+)=(.+)$")
    if name == nil or rest == nil then
      every = value
    elseif arms[name] ~= true then
      return nil, option .. " " .. name .. ": name an --arm"
    else
      own[name] = rest
    end
  end
  return own, every
end

--- Reads the command line.
function Tree.parse(argv: {string}): (Tree.Options) | (nil, string)
  local got, trouble = Flags.parse(argv, 1, SPEC)
  if got == nil then return nil, tostring(trouble) .. "; " .. USAGE end
  if #got.words > 0 then
    return nil, "it takes options alone, not " .. got.words[1]! .. "; " .. USAGE
  end
  local out = got.values["--out"]!
  if out:sub(1, 1) ~= "/" then return nil, "--out takes an absolute path: " .. out end
  local given: mut {{string}} = {}
  local names: mut {string: boolean} = {}
  for _, value in ipairs(got.all["--arm"] or {}) do
    local name, commit = value:match("^([%w_-]+)=([%w_./^~-]+)$")
    if name == nil or commit == nil or commit:sub(1, 1) == "-" then
      return nil, "--arm takes NAME=COMMIT: " .. value
    end
    if names[name] == true then return nil, "two arms named " .. name end
    names[name] = true
    given[#given + 1] = { name, commit }
  end
  local models, model = by_arm(got.all["--model"] or {}, names, "--model")
  if models == nil then return nil, model end
  local efforts, effort = by_arm(got.all["--effort"] or {}, names, "--effort")
  if efforts == nil then return nil, effort end
  local runners, runner = by_arm(got.all["--runner"] or {}, names, "--runner")
  if runners == nil then return nil, runner end
  local arms: mut {Tree.Arm} = {}
  for _, arm in ipairs(given) do
    local name = arm[1]!
    local who = runners[name] or runner or "agent"
    if who ~= "agent" and GUESTS[who] == nil then
      return nil, "--runner takes agent, claude or pi: " .. who
    end
    if who == "pi" and got.values["--provider"] == "openrouter" then
      return nil, "--runner pi asks the Claude API alone: leave out --provider openrouter"
    end
    arms[#arms + 1] = { name = name, commit = arm[2]!, runner = who, model = models[name] or model or "sonnet", effort = efforts[name] or effort }
  end
  local tasks: mut {TreeTasks.Task} = {}
  local wanted: mut {string: boolean} = {}
  for name in got.values["--tasks"]!:gmatch("[^,]+") do
    wanted[name] = true
  end
  for _, task in ipairs(TreeTasks.all) do
    if wanted["all"] == true or wanted[task.name] == true then tasks[#tasks + 1] = task end
    wanted[task.name] = nil
  end
  wanted["all"] = nil
  local unknown = next(wanted)
  if unknown ~= nil then return nil, "no task " .. unknown end
  local reps = got.integers["--reps"]!
  local k, n = got.values["--part"]!:match("^(%d+)/(%d+)$")
  local part, parts = math.tointeger(tonumber(k or "")), math.tointeger(tonumber(n or ""))
  if part == nil or parts == nil or part < 1 or part > parts then
    return nil, "--part takes K/N, the Kth of N parts, such as 2/5: " .. got.values["--part"]!
  end
  if part > reps then
    return nil, "--part " .. got.values["--part"]! .. " holds none of " .. tostring(reps) .. " reps"
  end
  local provider = got.values["--provider"]!
  if provider ~= "anthropic" and provider ~= "openrouter" then
    return nil, "--provider takes anthropic or openrouter: " .. provider
  end
  local run_usd = tonumber(got.values["--run-usd"]!)
  local round_usd = tonumber(got.values["--round-usd"] or "0")
  if run_usd == nil or run_usd <= 0 or round_usd == nil or round_usd < 0 then
    return nil, "--run-usd and --round-usd take dollars, such as 0.5"
  end
  local prepare = got.set["--prepare"] == true
  if not prepare and round_usd < run_usd then
    return nil, "a round spends money: give --round-usd, the most it may spend, no less than --run-usd; or --prepare"
  end
  return { arms = arms, out = out, tasks = tasks, reps = reps, part = part, parts = parts, jobs = got.integers["--jobs"]!,
    timeout = got.integers["--timeout"]!, openrouter = provider == "openrouter", run_usd = run_usd, round_usd = round_usd, prepare = prepare }
end

--- The test modules a change adds to or edits, from its diff: what grades its task.
function Tree.tests_of(diff: string): {string}
  local tests: mut {string} = {}
  for path in ("\n" .. diff):gmatch("\n%+%+%+ b/([^\n]+)") do
    if path:match("_test%.tl$") ~= nil then tests[#tests + 1] = path end
  end
  return tests
end

--- The command that asks `arm`'s agent, in the checkout it works in.
function Tree.command(arm: Tree.Arm, options: Tree.Options, prompt: string): {string}
  local argv: mut {string} = { "bin/cosmic", "agent", "ask", "--model", arm.model, "--commands", "--budget",
    string.format("cost=%.4f", options.run_usd) }
  if options.openrouter then
    argv[#argv + 1] = "--provider"
    argv[#argv + 1] = "openrouter"
  end
  local effort = arm.effort
  if effort ~= nil then
    argv[#argv + 1] = "--effort"
    argv[#argv + 1] = effort
  end
  argv[#argv + 1] = prompt
  return argv
end

--- What a run's programs get of the host's environment: what finds the network, and its PATH. `home` is their HOME.
--- An agent gets the variables of its `provider` too ("ANTHROPIC" or "OPENROUTER"), which sign it in. A build or a grade
--- does not, as it runs what a model wrote.
function Tree.environment(host: {string: string}, home: string, provider?: string): {string: string}
  local env: mut {string: string} = { HOME = home, LANG = "C.UTF-8" }
  for name, value in pairs(host) do
    local network = name:lower():match("_proxy$") ~= nil or name:match("^SSL_CERT_") ~= nil or name == "NODE_EXTRA_CA_CERTS"
    if name == "PATH" or network or (provider ~= nil and name:match("^" .. provider .. "_") ~= nil) then
      env[name] = value
    end
  end
  return env
end

--- The environment of a build or a proof before the runs: [`Tree.environment`]'s, with the compiles that the host's
--- checkouts share, so that a tree near the host's own compiles little. A run gets no such store, as it holds the modules
--- of the fixed tree.
function Tree.preparing(host: {string: string}, home: string): {string: string}
  local env: mut {string: string} = {}
  for name, value in pairs(Tree.environment(host, home)) do
    env[name] = value
  end
  env["COSMIC_BUILD_CACHE"] = host["COSMIC_BUILD_CACHE"] or ((host["HOME"] or "/") .. "/.cache/cosmic/build/cache.db")
  return env
end

--- The jobs of a round in order: every arm of a task before the next task, and every task before the next rep, so what
--- changes with the hour falls on each arm alike. The arms take turns to go first, as the second may read a prompt cache
--- that the first paid to write. `skip` says which are not to be made.
function Tree.jobs(options: Tree.Options, skip: function(Tree.Job): boolean): {Tree.Job}
  local jobs: mut {Tree.Job} = {}
  for rep = options.part, options.reps, options.parts do
    for at, task in ipairs(options.tasks) do
      for i = 1, #options.arms do
        local arm = options.arms[(i + at + rep - 3) % #options.arms + 1]!
        local job: Tree.Job = { arm = arm, task = task, rep = rep }
        if not skip(job) then jobs[#jobs + 1] = job end
      end
    end
  end
  return jobs
end

--- Lays a task's tree in the slot `$1`, with its tests kept in the place `$2`: `$3` the commit, `$4` its diff, `$5` this
--- checkout, the rest its tests. The tests are kept before the change is undone.
local LAY <const> = [[set -eu
slot=$1 dir=$2 commit=$3 diff=$4 root=$5; shift 5
# A build that was killed left the slot's cache in the home it ran in.
[ -e "$slot/kept" ] || [ ! -e "$HOME/.cache/cosmic/zig" ] || mv "$HOME/.cache/cosmic" "$slot/kept"
rm -rf "$dir" "$slot/work" "$slot/home"; mkdir -p "$slot/work" "$dir/tests"; cd "$slot/work"
git -C "$root" archive "$commit" | tar -x
tar -cf - "$@" | tar -xf - -C "$dir/tests"
git apply -R "$diff"
rm -rf eval/testdata/files/tree-*
git init -q -b main .
git add -A
git -c user.name=cosmic -c user.email=cosmic@localhost -c commit.gpgsign=false commit -q -m "cosmic"
git rev-parse HEAD > "$dir/base"
]]

--- Builds the tool of the slot `$1`'s tree, and keeps both in the place `$2`. HOME is the slot's, which starts with the
--- cache that the slot's last build left in `kept`, so a build compiles only what differs; the first takes the large
--- downloads that the host's cosmic cache `$3` has.
local BUILD <const> = [[set -eu
slot=$1 dir=$2 host=$3 cache=$HOME/.cache/cosmic
(umask 077; mkdir -p "$HOME/.cache" "$slot/kept")
for given in bootstrap zig; do
  [ -e "$slot/kept/$given" ] || [ ! -e "$host/$given" ] || cp -a "$host/$given" "$slot/kept/$given"
done
mv "$slot/kept" "$cache"
trap 'mv "$cache" "$slot/kept"' EXIT
cd "$slot/work"
bin/cosmic docs cosmic.fs > /dev/null
tree=$(bin/cosmic-bootstrap --standalone internal/build/paths.tl "$PWD")
mkdir -p "$dir/clean"
cp -a "$tree" "$dir/clean/build"
basename "$tree" > "$dir/clean/name"
cp -a "$slot/work" "$dir/clean/work"
]]

--- Lays the checkout and the homes of a run anew in the slot `$1`, from the place `$2`; `$3` is the slot's own home of a
--- user. That home has what one has that built the tree before, as a run has no network to fetch it: the tree's tool,
--- the pinned release, and zig with its caches. Zig itself is linked, as 645 MB that nothing writes.
local FRESH <const> = [[set -eu
slot=$1 dir=$2 user=$3
rm -rf "$slot/work" "$slot/home"
(umask 077; mkdir -p "$user/.cache/cosmic/trees")
cp -a "$dir/clean/work" "$slot/work"
name=$(cat "$dir/clean/name")
mkdir -p "$slot/home/.cache/cosmic/trees"
for cache in "$slot/home/.cache/cosmic" "$user/.cache/cosmic"; do
  cp -a "$dir/clean/build" "$cache/trees/$name"
  cp -a "$slot/kept/bootstrap" "$cache/bootstrap"
done
cp -a "$slot/kept/zig-global" "$slot/kept/zig-project" "$user/.cache/cosmic"
cp -al "$slot/kept/zig" "$user/.cache/cosmic/zig"
]]

--- Puts the change's tests, kept in the place `$2`, over those of the slot `$1`'s checkout and runs them: the rest.
local GRADE <const> = [[set -eu
slot=$1 dir=$2; shift 2
cd "$slot/work"
cp -r "$dir/tests/." .
exec bin/cosmic test "$@"
]]

--- How long a build or a grade may take, in seconds.
local BUILD_SECONDS <const> = 1500

--- The command that runs `script` with `args` as its words, and then `more`.
local function shell(script: string, args: {string}, more?: {string}): {string}
  local argv: mut {string} = { "bash", "-c", script, "eval-tree" }
  for _, words in ipairs({ args, more or {} }) do
    for _, word in ipairs(words) do
      argv[#argv + 1] = word
    end
  end
  return argv
end

--- The last lines of `text`, for a message.
local function tail(text: string): string
  return text:sub(-600)
end

local function said(output: Agent.Output): string
  return tail(output.stdout .. output.stderr)
end

--- The home of the user who works in the checkout of `slot`: the one that `cosmic agent`, started with `slot`/home, gives
--- its commands. It is one path for each slot, as zig's caches hold paths, and a cold one costs minutes.
local function user_home(slot: string): string
  return slot .. "/home/.cache/cosmic/agent/home"
end

--- Runs the change's tests on the checkout in `slot`: they pass where the exit status is 0.
local function graded(world: Tree.World, slot: string, dir: string, tests: {string}, env: {string: string}): Agent.Output
  return world.run(shell(GRADE, { slot, dir }, tests), slot, env, BUILD_SECONDS)
end

--- Removes the checkout and the homes of the last run in `slot`: about 2 GB.
local function cleared(world: Tree.World, slot: string)
  local _ = world.run({ "rm", "-rf", slot .. "/work", slot .. "/home" }, slot, Tree.environment(world.env, slot), 300)
end

--- Lays `task` for `commit` in the place `dir`, to run in `slot`, and proves its grader; true, or nil and why it is unfit
--- there.
function Tree.prepare(world: Tree.World, root: string, slot: string, dir: string, commit: string, task: TreeTasks.Task,
                      tests: {string}): (true) | (nil, string)
  local ready = dir .. "/ready"
  -- What is built in one slot does not serve another, as its paths are the slot's.
  local said_ready, _ = Fs.read(ready)
  if said_ready == slot .. "\n" then return true end
  assert(Fs.mkdirs(slot))
  local diff = root .. "/eval/testdata/files/" .. task.name .. "/change.diff"
  local env = Tree.preparing(world.env, user_home(slot))
  local laid = world.run(shell(LAY, { slot, dir, commit, diff, root }, tests), root, env, 300)
  if laid.code ~= 0 then return nil, "its change does not undo: " .. said(laid) end
  local built = world.run(shell(BUILD, { slot, dir, (world.env["HOME"] or "/") .. "/.cache/cosmic" }), root, env, BUILD_SECONDS)
  if built.code ~= 0 then return nil, "its tree does not build: " .. said(built) end
  for _, fixed in ipairs({ false, true }) do
    local fresh = world.run(shell(FRESH, { slot, dir, user_home(slot) }), root, env, 300)
    if fresh.code ~= 0 then return nil, "its run was not laid: " .. said(fresh) end
    if fixed then
      local put = world.run({ "git", "apply", "--exclude=*_test.tl", diff }, slot .. "/work", env, 60)
      if put.code ~= 0 then return nil, "its change does not apply: " .. said(put) end
    end
    local ran = graded(world, slot, dir, tests, env)
    if (ran.code == 0) ~= fixed then
      return nil, (if fixed then "its tests fail with the change: " else "its tests pass without the change: " end) .. said(ran)
    end
  end
  cleared(world, slot)
  assert(Fs.write(ready, slot .. "\n"))
  return true
end

--- One run of `job`, prepared in the place `dir`, in `slot`: its result, whose evidence is left in `kept`.
function Tree.solve(world: Tree.World, options: Tree.Options, job: Tree.Job, slot: string, dir: string, kept: string,
                    tests: {string}): Runs.Result
  -- `cosmic agent` gives its commands the user's home in its own; a program of the host works in it.
  local runner = job.arm.runner
  local home = if runner ~= "agent" then user_home(slot) else slot .. "/home" end
  assert(Fs.mkdirs(kept))
  local fresh = world.run(shell(FRESH, { slot, dir, user_home(slot) }), slot, Tree.environment(world.env, home), 300)
  assert(fresh.code == 0, "a run was not laid: " .. said(fresh))
  local env: mut {string: string} = {}
  for name, value in pairs(Tree.environment(world.env, home, if options.openrouter then "OPENROUTER" else "ANTHROPIC" end)) do
    env[name] = value
  end
  if not options.openrouter then
    -- The access token of the run's own time, where there is no key.
    for name, value in pairs(assert(Credential.signed(world.env, world.env["ANTHROPIC_API_KEY"] or ""))) do
      env[name] = value
    end
  end
  local prompt = TreeTasks.prompt(job.task)
  local command = Tree.command(job.arm, options, prompt)
  local policy: Sandbox.Policy? = nil
  if runner ~= "agent" then
    local path, program = world.installed(runner)
    assert(path ~= nil, program)
    if runner == "pi" then
      env = Pi.environment(env)
      assert(Pi.settle(home, env, options.run_usd))
      command = Pi.command(path, home, job.arm.model, job.arm.effort, prompt)
    else
      env = Claude.environment(env, job.arm.model, options.openrouter)
      command = Claude.command(path, job.arm.model, job.arm.effort, options.run_usd, prompt)
    end
    policy = assert(Claude.policy(slot, program, env, function(at: string): boolean
      local there, _ = Fs.status(at)
      return there ~= nil and there.exists
    end))
  end
  local asked = world.run(command, slot .. "/work", env, options.timeout, policy)
  local sessions = if runner == "pi" then Pi.sessions(home) else home .. "/.local/share/cosmic/agent/sessions.db" end
  assert(Fs.write(kept .. "/words.txt", "exit: " .. tostring(asked.code) .. "\n" ..
      (if runner == "pi" then Pi.session(home) .. "\n--- stdout\n" else "" end) .. asked.stdout .. "\n--- stderr\n" .. asked.stderr))
  local spent = if runner == "claude" then Claude.spent(asked.stdout, options.run_usd) elseif runner == "pi" then Pi.spent(Pi.session(home))
    else world.spent(sessions) end
  if spent ~= nil and asked.code == 124 then
    -- The API may bill the request that was cut off, and no usage came of it.
    spent = { ...spent, cost = math.max(spent.cost, options.run_usd) }
  end
  local plain = Tree.environment(world.env, home)
  local _ = world.run(shell('cd "$1/work" && git add -A && git diff --cached "$(cat "$4/base")" > "$2/change.diff"; cp "$3"* "$2/"',
    { slot, kept, sessions, dir }), slot, plain, 120)
  local grade = "broken"
  local why: string? = nil
  if spent == nil or spent.requests == 0 or spent.output == 0 then
    why = Agent.first_line(if asked.stderr ~= "" then asked.stderr else asked.stdout end) or "no output"
  else
    local ran = graded(world, slot, dir, tests, Tree.environment(world.env, user_home(slot)))
    grade = if ran.code == 0 then "pass" else "fail" end
    if spent.printed[Printed.PINNED] ~= nil then
      grade, why = "fail", "it called the pinned release, whose docs may tell the fix"
    end
    -- Its first line is what eval/steps.tl finds the failed runs by.
    assert(Fs.write(kept .. "/grade.txt", "grade: " .. grade .. "\n" .. (if why ~= nil then why .. "\n" else "" end) .. ran.stdout .. ran.stderr))
  end
  cleared(world, slot)
  return { tool = job.arm.name, task = job.task.name, rep = job.rep, grade = grade, why = why, spent = spent,
    wall = asked.seconds or 0 }
end

--- The world as it is.
function Tree.real(): Tree.World
  local function say(line: string)
    local _, _ = Fs.stderr:write("eval/tree: " .. line .. "\n")
  end
  return { env = Env.all(), say = say, installed = function(runner: string): (string, Solve.Program) | (nil, string)
    local path, program = Solve.installed(runner)
    if path == nil then return nil, program end
    if runner == "pi" then return Pi.installed(path, program) end
    return path, program
  end, run = function(argv: {string}, cwd: string, env: {string: string}, seconds: integer,
                      policy?: Sandbox.Policy): Agent.Output
    local first = argv[1]!
    local found, _ = Proc.find(first)
    local program = if first:sub(1, 1) == "/" then first elseif first:find("/", 1, true) ~= nil then cwd .. "/" .. first else found or first end
    local began = Clock.monotonic_ns()
    local ran, why = Child.run({ program, table.unpack(argv, 2) }, { cwd = cwd, env = if policy == nil then env else nil end, stdin = "null", stdout = "capture",
      stderr = "capture", timeout_ns = Clock.seconds(seconds), policy = policy })
    local took = (Clock.monotonic_ns() - began) / 1e9
    if ran == nil then
      return { code = 127, stdout = "", stderr = tostring(why), seconds = took }
    end
    return { code = if ran.timed_out then 124 else ran.code or 128 end, stdout = ran.stdout or "", stderr = ran.stderr or "",
      seconds = took }
  end, spent = function(path: string): Runs.Spent?
    local db, _ = Sqlite.open(path)
    if db == nil then return nil end
    local spent = AgentSpent.of(db, "/work")
    local _, _ = db:close()
    return spent
  end }
end

--- Runs `work` on each of `items` in tasks, `jobs` at once, and never two of one `place` together.
local function in_turn<T is Some>(items: {T}, jobs: integer, place: function(T): string, work: function(T))
  local waiting: mut {T} = {}
  for _, item in ipairs(items) do
    waiting[#waiting + 1] = item
  end
  local busy: mut {string: boolean} = {}
  Poll.run(function()
    local moved = Poll.notifier()
    local tasks: mut {Poll.Task} = {}
    for i = 1, math.min(jobs, #items) do
      tasks[i] = Poll.spawn(function()
        while #waiting > 0 do
          local at = 0
          for j, item in ipairs(waiting) do
            if busy[place(item)] ~= true then
              at = j
              break
            end
          end
          if at == 0 then
            assert(moved:wait())
            continue
          end
          local item = table.remove(waiting, at)!
          busy[place(item)] = true
          work(item)
          busy[place(item)] = nil
          moved:notify_all()
        end
      end)
    end
    for _, task in ipairs(tasks) do
      assert(task:join())
    end
  end)
end

--- Runs what `argv` asks for, in the checkout it is started in: 0 when it is whole, 1 when a task is unfit on a commit, 2 for a
--- command line it refuses, 3 when runs are missing or broken, so its numbers are not a result.
function Tree.main(argv: {string}, given?: Tree.World): integer
  local world = given or Tree.real()
  local root = Fs.absolute(".")!
  local options, why = Tree.parse(argv)
  if options == nil then
    world.say(why)
    return 2
  end
  if not options.prepare then
    if options.openrouter then
      if (world.env["OPENROUTER_API_KEY"] or "") == "" then
        world.say("set OPENROUTER_API_KEY")
        return 2
      end
    else
      local signs, unsigned = Credential.signed(world.env, world.env["ANTHROPIC_API_KEY"] or "")
      if signs == nil then
        world.say(unsigned)
        return 2
      end
    end
  end
  local arms: mut {Tree.Arm} = {}
  for _, arm in ipairs(options.arms) do
    if arm.runner ~= "agent" and not options.prepare then
      local installed, not_installed = world.installed(arm.runner)
      if installed == nil then
        world.say(tostring(not_installed))
        return 2
      end
    end
    local found = world.run({ "git", "rev-parse", "--verify", arm.commit .. "^{commit}" }, root, world.env, 60)
    if found.code ~= 0 then
      world.say("--arm " .. arm.name .. ": no commit " .. arm.commit .. " in this checkout")
      return 2
    end
    arms[#arms + 1] = { ...arm, commit = Agent.lines_of(found.stdout) }
  end
  options = { ...options, arms = arms }
  local tests: mut {string: {string}} = {}
  for _, task in ipairs(options.tasks) do
    tests[task.name] = Tree.tests_of(assert(Fs.read(root .. "/eval/testdata/files/" .. task.name .. "/change.diff")))
  end
  local function place(job: Tree.Job): string
    return options.out .. "/trees/" .. job.arm.commit:sub(1, 12) .. "/" .. job.task.name
  end
  local slots: mut {string: string} = {}
  for i, task in ipairs(TreeTasks.all) do
    slots[task.name] = options.out .. "/slots/" .. tostring((i - 1) % options.jobs + 1)
  end
  local function slot(job: Tree.Job): string
    return slots[job.task.name]!
  end
  -- Each task on each commit once, whichever arms share it.
  local unfit: mut {string: string} = {}
  local lay: mut {Tree.Job} = {}
  local seen: mut {string: boolean} = {}
  for _, job in ipairs(Tree.jobs({ ...options, reps = 1, part = 1 }, function(_: Tree.Job): boolean
    return false
  end)) do
    if seen[place(job)] ~= true then
      seen[place(job)] = true
      lay[#lay + 1] = job
    end
  end
  in_turn(lay, options.jobs, slot, function(job: Tree.Job)
    local ok, unfit_why = Tree.prepare(world, root, slot(job), place(job), job.arm.commit, job.task, tests[job.task.name]!)
    if ok then
      world.say("ready: " .. job.task.name .. " on " .. job.arm.commit:sub(1, 12))
    else
      unfit[job.task.name] = unfit_why
      world.say("UNFIT: " .. job.task.name .. " on " .. job.arm.commit:sub(1, 12) .. ", so no arm runs it: " .. unfit_why)
    end
  end)
  local fit = next(unfit) == nil
  if options.prepare then return if fit then 0 else 1 end end
  assert(Fs.mkdirs(options.out))
  local db = assert(Runs.open(options.out .. "/runs.db"))
  local round = options.out:match("([^/]+)/*$") or "round"
  local noted: mut {Runs.Arm} = {}
  local by_name: mut {string: Runs.Arm} = {}
  local models: mut {string} = {}
  for _, arm in ipairs(options.arms) do
    local guest = GUESTS[arm.runner]
    local one: Runs.Arm = { name = arm.name, sha = arm.commit, path = arm.commit .. " " .. arm.model .. (if guest ~= nil then " " .. arm.runner else "" end), effort = arm.effort,
      commands = true }
    noted[#noted + 1] = one
    by_name[arm.name] = one
    models[#models + 1] = arm.name .. "=" .. arm.model .. (if guest ~= nil then " (" .. guest .. ")" else "" end)
  end
  local model = table.concat(models, " ")
  local fixture = string.format("the arm's tree, by %s, at most $%s and %d s a run, part %d of %d of the reps", if options.openrouter then "OpenRouter"
    else "the Claude API" end, tostring(options.run_usd), options.timeout, options.part, options.parts)
  local began, began_why = Runs.begin(db, { id = round, model = model, reps = options.reps, fixture = fixture }, noted)
  if began == nil then
    world.say(began_why)
    return 2
  end
  assert(Runs.reopen(db, round))
  -- What the round paid, in a file that only grows: a run is charged its limit as it starts, and put right as it ends. So a
  -- run that was killed, or whose row a later run replaced, stays paid for.
  local ledger = options.out .. "/paid.txt"
  local spent, under_way = 0.0, 0
  local began_before = assert(Fs.status(ledger)).exists
  for amount in (if began_before then assert(Fs.read(ledger)) else "" end):gmatch("[^\n]+") do
    spent = spent + assert(tonumber(amount), ledger .. " holds a line that is no amount")
  end
  local function pay(amount: number)
    assert(Fs.append(ledger, string.format("%.6f\n", amount)))
    spent = spent + amount
  end
  local jobs = Tree.jobs(options, function(job: Tree.Job): boolean
    if unfit[job.task.name] ~= nil then return true end
    local ok, held = Runs.known(db, round, job.arm.name, job.task.name, job.rep)
    assert(ok, "the runs database cannot say what it holds")
    return held ~= nil and held.grade ~= "broken"
  end)
  local stopped: string? = nil
  local answered = false
  in_turn(jobs, options.jobs, slot, function(job: Tree.Job)
    -- A run under way may end for less than its limit.
    while spent + options.run_usd > options.round_usd and under_way > 0 do
      assert(Clock.sleep(Clock.seconds(1)))
    end
    if stopped ~= nil then return end
    if spent + options.run_usd > options.round_usd then
      stopped = string.format("the next run could pass --round-usd: $%.2f is spent", spent)
      return
    end
    under_way = under_way + 1
    pay(options.run_usd)
    local result = Tree.solve(world, options, job, slot(job), place(job),
      options.out .. "/runs/" .. job.arm.name .. "/" .. job.task.name .. "-" .. tostring(job.rep), tests[job.task.name]!)
    under_way = under_way - 1
    local paid = result.spent
    local cost = if paid ~= nil then paid.cost else 0.0 end
    pay(cost - options.run_usd)
    if result.grade ~= "broken" then
      answered = true
    elseif not answered then
      -- What stops the first run would stop each run after it.
      stopped = "no run was answered yet, and one ended with: " .. (result.why or "")
    end
    assert(Runs.put(db, round, by_name[job.arm.name]!, job.arm.model, result))
    world.say(string.format("%s: %s %s-%d, $%.4f; $%.2f in all", result.grade, job.arm.name, job.task.name, job.rep, cost, spent))
  end)
  local reason = stopped
  if reason ~= nil then world.say("stopped: " .. reason) end
  local results: mut {Runs.Result} = {}
  local whole = reason == nil
  for _, r in ipairs(assert(Runs.results(db, round))) do
    -- A task that became unfit leaves every arm, runs made before included.
    results[#results + 1] = if unfit[r.task] ~= nil then { ...r, grade = "unfit" } else r end
    if r.grade == "broken" then whole = false end
  end
  local _, _ = Runs.finish(db, round, reason)
  assert(db:close())
  local tools: mut {Agent.Tool} = {}
  for _, arm in ipairs(options.arms) do
    tools[#tools + 1] = { name = arm.name, path = arm.commit, effort = arm.effort }
  end
  local tasks: mut {Agent.Task} = {}
  for _, task in ipairs(options.tasks) do
    tasks[#tasks + 1] = { name = task.name, prompt = TreeTasks.prompt(task), truth = "", check = "" }
  end
  assert(Fs.write(options.out .. "/report.md", AgentReport.report({ tools = tools, fixture = string.format("cosmic's own tree at each arm's commit, part %d of %d of the reps", options.part, options.parts),
    out = options.out, tasks = tasks, reps = options.reps, model = model, timeout = options.timeout }, results) .. "\n"))
  print(options.out .. "/report.md")
  if not whole then return 3 end
  return if fit then 0 else 1 end
end

return Tree
