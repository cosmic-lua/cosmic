--- Runs the evals of cosmic agent itself: fixed tasks on a copy of a fixture tree, each solved by `cosmic agent ask`
--- with each tool under test, and graded by comparing what the agent left against what a command computes from the
--- untouched fixture. It tells, for each tool and task, how many runs passed and what they spent: requests (turns),
--- tokens, cost, seconds and tool calls, read from each tool's own sessions.db. Two tools of one task compare, for
--- example, the agent with code mode and the release before it.
---
---     eval/agent --tool NAME=PATH [--tool NAME=PATH ...] --fixture DIR --out DIR
---         [--effort [NAME=]LEVEL] [--drop [NAME=]BULLET,...] [--tasks T,...|all] [--reps N] [--model M]
---         [--timeout S] [--round ID] [--db FILE] [--arm NAME] [--jobs N] [--seed N]
---         [--against RUNS.db [--against-round ID] [--against-as NEW=OLD ...]]
---
--- Every run is committed, once graded, to a SQLite database (<out>/runs.db, or `--db`): the source of truth, from which
--- the report and results.json are written, and which `--against` reads (see eval/runs.tl). A round is named by
--- `--round`, the name of --out where not given, and goes on where it ended: the same command skips each run the
--- database holds, so a round that its session did not outlive loses the run it was in. Each tool is copied to
--- <out>/<tool>/tool/cosmic when its first run starts, and the round runs that copy, so a rebuild of the tree under the
--- tool does not change the arm; a tool whose binary is not the one the round noted is refused. `--arm NAME` runs only
--- that tool's runs (with every `--tool` still given, as the report names them), and `--jobs N` runs up to N tools at
--- once, each in a process of its own: by default, as many as there are tools, up to [`Agent.MAX_JOBS`], since a run
--- waits on the network, not on a core. <out>/round.log tells what each process did.
--- `--control NAME` names a tool whose binary another tool repeats: the report puts each other tool's passes, cost and
--- refusals against the controls' spread, so a difference inside one binary's noise reads as noise. A task marked
--- `held` is one the run text and the checker were not changed from: the report totals the tuned and the held-out
--- tasks apart, so a change that helps only the tasks it was made from shows. Each refusal cause names how many
--- tasks had it; one task alone is likely a fit to that task.
--- A task with `choices` is a template: each run draws its target (the directory it reads, say) from them by `--seed`
--- (0 where not given), the task and the rep, so its reps meet different targets and a prompt cannot fit one
--- answer's shape. Two rounds of one seed draw the same targets; a round goes on only with its seed.
--- A task named `search-<x>` looks for what in cosmic makes a model fail. It is no code here but the directory
--- eval/testdata/files/search-<x>: `prompt.txt`, `want.txt` (what main.tl, which the model writes, must print, once
--- `cosmic check .` passes), and `in/`, the files the run starts from, each with `.txt`
--- after its name so that no check of this tree reads it. `all` leaves these tasks out. Each run ends once it has spent
--- [`AgentTasks.SEARCH_RUN_USD`], and keeps every event as JSON in place of the agent's words. A round whose search tasks
--- could spend more than [`Agent.SEARCH_ROUND_USD`] together, by their limits, is refused.
--- `--drop NAME=Host.check,Host.edit` runs the tool NAME with those bullets left out of the run text
--- (`agent ask --run-text`, given the tool's own text less them): a bullet starts with the text, and a prefix that
--- starts none is refused before the first run. `--effort NAME=low` runs the agent of the tool NAME
--- with `--effort low`, and `--effort low` every tool not named so: one binary under two names compares two efforts.
--- Where none is given, the agent takes its own default.
--- The fixture is a tree the tasks read, such as this repository at a commit
--- (`git archive <commit> | tar -x -C DIR`); the report names it, and a task whose truth comes out empty on it is
--- marked unfit rather than graded. A task of MCP servers (mcp-*) gives the run `--mcp`, a config of the
--- servers laid out in its own temp directory, which the agent's tools may not read: only a snippet reaches them, so
--- a tool with no `--mcp` or no code mode fails it. The mcp-many-* tasks give eight servers, the one the task needs
--- named for what it holds and not for its tools, so a run finds its tools among the others'. Where the evals run as root, the tool's path must be one every
--- user may search, as the server runs as a user of its own. Each run is a fresh copy, `bench-<tool>-<task>-*` in the temp directory, removed
--- once the run is graded (as is each other directory the evals make), with
--- `HOME` and `XDG_DATA_HOME` the tool's own under <out>/<tool>. ANTHROPIC_API_KEY, or HARNESS_ANTHROPIC_API_KEY,
--- is the key; with neither, each run signs in with the access token then in the file ANTHROPIC_AUTH_TOKEN_FILE names
--- (eval/credential.tl), as .github/workflows/agent-eval.yml's do. <out>/report.md is the report, <out>/results.json each run's numbers, and each run's answer, the
--- agent's words, and the grade are in <out>/<tool>/<task>-<rep>.txt. [`agent`] runs this on the pinned
--- release, in eval/, and the report is the text template eval/report.tmpl. [`Agent.execute`] works through an [`Agent.System`], which a test
--- replaces with a fake.
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Credential = require("eval.credential")
local Env = require("cosmic.env")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local Proc = require("cosmic.proc")
local sys = require("cosmic.sys")
local Time = require("cosmic.time")
local ArtifactRow = require("eval.artifact_row")
local AgentTypes = require("eval.agent_types")
local AgentTasks = require("eval.agent_tasks")
local AgentReport = require("eval.agent_report")
local AgentSpent = require("eval.agent_spent")
local Runs = require("eval.runs")
local Sqlite = require("cosmic.sqlite")

local record Agent
  --- The most tools a round runs at once where `--jobs` is not given.
  mut MAX_JOBS: integer
  --- The most that the limits of a round's `search-` runs may come to, in dollars, every tool and rep counted.
  mut SEARCH_ROUND_USD: number

  type Task = AgentTypes.Task
  type Server = AgentTypes.Server
  type Tool = AgentTypes.Tool
  type Options = AgentTypes.Options
  type Earlier = AgentTypes.Earlier
  type Output = AgentTypes.Output
  type Spent = AgentTypes.Spent
  type Result = AgentTypes.Result
  type System = AgentTypes.System
  type World = AgentTypes.World
  type Store = AgentTypes.Store
  type Frozen = AgentTypes.Frozen
end

local USAGE <const> = "usage: eval/agent --tool NAME=PATH [--tool NAME=PATH ...] --fixture DIR --out DIR " ..
  "[--effort [NAME=]LEVEL] [--drop [NAME=]BULLET,...] [--tasks T,...|all] [--reps N] [--model M] [--timeout S] " ..
  "[--round ID] [--db FILE] [--arm NAME ...] [--jobs N] [--seed N] [--no-agents-md] [--against RUNS.db " ..
  "[--against-round ID] [--against-as NEW=OLD ...]] [--control NAME ...] [--commands NAME ...] [--testdata DIR]"

local SPEC <const>: {string: Flags.Option} = {
  ["--tool"] = { value = "NAME=PATH", required = true },
  ["--fixture"] = { value = "DIR", required = true },
  ["--out"] = { value = "DIR", required = true },
  ["--effort"] = { value = "[NAME=]LEVEL" },
  ["--drop"] = { value = "[NAME=]BULLET,..." },
  ["--tasks"] = { value = "T,...|all", default = "all" },
  ["--reps"] = { value = "N", integer = { min = 1 }, default = "2" },
  ["--model"] = { value = "M", default = "sonnet" },
  ["--timeout"] = { value = "S", integer = { min = 1 }, default = "1200" },
  ["--round"] = { value = "ID" },
  ["--db"] = { value = "FILE" },
  ["--arm"] = { value = "NAME" },
  ["--jobs"] = { value = "N", integer = { min = 1 } },
  ["--seed"] = { value = "N", integer = { min = 0 } },
  ["--no-agents-md"] = {},
  ["--against"] = { value = "RUNS.db" },
  ["--against-round"] = { value = "ID" },
  ["--against-as"] = { value = "NEW=OLD" },
  ["--control"] = { value = "NAME" },
  ["--commands"] = { value = "NAME" },
  ["--testdata"] = { value = "DIR" },
}

local EFFORTS <const>: {string: boolean} = { low = true, medium = true, high = true, xhigh = true, max = true }

Agent.MAX_JOBS = 8
Agent.SEARCH_ROUND_USD = 2

--- How many tools a round of `arms` runs at once where `--jobs` is not given: one process each, up to
--- [`Agent.MAX_JOBS`]. A run waits on the network, so its core count is no limit.
function Agent.default_jobs(arms: integer): integer
  return math.max(1, math.min(arms, Agent.MAX_JOBS))
end

--- Reads the command line: the options of `SPEC`, and nothing else.
function Agent.parse(argv: {string}): Agent.Options?, string
  local got, trouble = Flags.parse(argv, 1, SPEC)
  if got == nil then return nil, tostring(trouble) .. "; " .. USAGE end
  if #got.words > 0 then
    return nil, "it takes options alone, not " .. got.words[1]! .. "; " .. USAGE
  end
  local paths: mut {string: string} = {}
  local names: mut {string} = {}
  for _, value in ipairs(got.all["--tool"] or {}) do
    local name, path = value:match("^([%w_-]+)=(.+)$")
    if name == nil or path == nil then return nil, "--tool takes NAME=PATH: " .. value end
    -- A run starts the tool from its work copy: a path is absolute, or a bare name found on PATH.
    if path:find("/", 1, true) ~= nil and path:sub(1, 1) ~= "/" then
      return nil, "--tool " .. name .. ": give an absolute path or a name on PATH, not " .. path
    end
    if paths[name] ~= nil then return nil, "two tools named " .. name end
    paths[name] = path
    names[#names + 1] = name
  end
  -- The runs read and write them from other directories, and eval/agent runs from eval/.
  for _, option in ipairs({ "--fixture", "--out", "--db", "--testdata", "--against" }) do
    local path = got.values[option]
    if path ~= nil and path:sub(1, 1) ~= "/" then
      return nil, option .. " takes an absolute path: " .. path
    end
  end
  -- Each of these names tools.
  for _, option in ipairs({ "--arm", "--control", "--commands" }) do
    for _, name in ipairs(got.all[option] or {}) do
      if paths[name] == nil then return nil, option .. " " .. name .. ": name a --tool" end
    end
  end
  -- What `option` gives each tool: the value of NAME=VALUE for the tool it names, a bare VALUE for every other.
  -- `takes` says whether a VALUE is one the option takes, and `wanted` what those are.
  local function by_tool(option: string, takes: function(string): boolean, wanted: string): ({string: string}) | (nil, string)
    local every: string? = nil
    local own: mut {string: string} = {}
    for _, value in ipairs(got.all[option] or {}) do
      local name, rest = value:match("^([%w_-]+)=(.+)$")
      if not takes(rest or value) then
        return nil, option .. " takes " .. wanted .. ": " .. value
      end
      if name == nil or rest == nil then
        every = value
      elseif paths[name] == nil then
        return nil, option .. " " .. name .. ": name a --tool"
      else
        own[name] = rest
      end
    end
    if every ~= nil then
      for _, name in ipairs(names) do
        own[name] = own[name] or every
      end
    end
    return own
  end
  local efforts, effort_why = by_tool("--effort", function(level: string): boolean
    return EFFORTS[level] == true
  end, "low, medium, high, xhigh or max, or NAME=LEVEL")
  if efforts == nil then return nil, effort_why end
  local drops, drop_why = by_tool("--drop", function(bullets: string): boolean
    return bullets:find("[^,]") ~= nil
  end, "BULLET,BULLET,... or NAME=BULLET,...")
  if drops == nil then return nil, drop_why end
  local commands: mut {string: boolean} = {}
  for _, name in ipairs(got.all["--commands"] or {}) do
    commands[name] = true
  end
  local tools: mut {Agent.Tool} = {}
  for _, name in ipairs(names) do
    tools[#tools + 1] = { name = name, path = paths[name]!, drop = drops[name], effort = efforts[name],
      commands = if commands[name] == true then true else nil end }
  end
  local round = got.values["--round"]
  if round ~= nil and not round:match("^[%w_.-]+$") then
    return nil, "--round takes letters, digits and _.-: " .. round
  end
  local testdata = got.values["--testdata"]
  local tasks, tasks_why = AgentTasks.named(got.values["--tasks"]!, testdata)
  if tasks == nil then return nil, tasks_why end
  local most = 0.0
  for _, t in ipairs(tasks) do
    most = most + (t.usd or 0) * #tools * got.integers["--reps"]!
  end
  if most > Agent.SEARCH_ROUND_USD + 1e-9 then
    return nil, ("the limits of the search runs come to $%.2f, over a round's $%.2f: ask for fewer tasks or --reps"):format(
      most, Agent.SEARCH_ROUND_USD)
  end
  for _, t in ipairs(tasks) do
    if t.fixture ~= nil and testdata == nil then
      return nil, "task " .. t.name .. " works in eval/testdata/" .. t.fixture .. ": give --testdata (eval/agent does)"
    end
  end
  local against, against_round = got.values["--against"], got.values["--against-round"]
  local against_as: mut {string: string} = {}
  for _, value in ipairs(got.all["--against-as"] or {}) do
    local now, then_ = value:match("^([%w_-]+)=([%w_-]+)$")
    if now == nil or then_ == nil then
      return nil, "--against-as takes NEW=OLD, a tool's name here and in the earlier round: " .. value
    end
    if paths[now] == nil then return nil, "--against-as " .. now .. ": name a --tool" end
    against_as[now] = then_
  end
  if (against_round ~= nil or next(against_as) ~= nil) and against == nil then
    return nil, "--against-round and --against-as need --against"
  end
  return { tools = tools, fixture = got.values["--fixture"]!, out = got.values["--out"]!, tasks = tasks,
    reps = got.integers["--reps"]!, model = got.values["--model"]!, timeout = got.integers["--timeout"]!,
    without_agents_md = got.set["--no-agents-md"], against = against, controls = got.all["--control"],
    testdata = testdata, against_round = against_round,
    against_as = if next(against_as) ~= nil then against_as else nil end, round = round, db = got.values["--db"],
    arms = got.all["--arm"], jobs = got.integers["--jobs"], seed = got.integers["--seed"] }, ""
end

--- `task` as the run of rep `rep` with the seed `seed` gives it: for a template, its prompt, truth, check and setup with
--- `{name}` replaced by the text of one of its choices, drawn by the sha256 of the seed, the task's name and the rep;
--- `task` itself for a task with one target.
function Agent.bound(task: Agent.Task, seed: integer, rep: integer): Agent.Task
  local choices = task.choices
  if choices == nil or #choices == 0 then return task end
  local digest = Hash.hex_sha256(tostring(seed) .. "\n" .. task.name .. "\n" .. tostring(rep))
  local chosen = choices[math.tointeger(tonumber(digest:sub(1, 8), 16))! % #choices + 1]!
  local function fill(text: string): string
    return (text:gsub("{([%w_]+)}", function(name: string): string
      return chosen[name] or ("{" .. name .. "}")
    end))
  end
  local setup = task.setup
  return { name = task.name, prompt = fill(task.prompt), follow_up = task.follow_up, truth = fill(task.truth),
    check = fill(task.check), fixture = task.fixture, setup = if setup ~= nil then fill(setup) else nil end,
    servers = task.servers, site = task.site, held = task.held, own = task.own, usd = task.usd, apart = task.apart }
end

--- `text`'s lines, each without its trailing blanks, and with no blank lines at its end: what grading compares.
function Agent.lines_of(text: string): string
  local out: mut {string} = {}
  for line in (text .. "\n"):gmatch("(.-)\n") do
    out[#out + 1] = (line:gsub("%s+$", ""))
  end
  while #out > 0 and out[#out] == "" do out[#out] = nil end
  return table.concat(out, "\n")
end

--- The environment a run of `tool` gets: `base`, with `key` and its own data directory and home, and `bin` first on
--- PATH where it is given.
local function env_of(base: {string: string}, key: string, data: string, home: string, bin: string?): {string: string}
  local e: mut {string: string} = {}
  for k, v in pairs(base) do
    e[k] = v
  end
  if bin ~= nil then
    local path = e["PATH"]
    e["PATH"] = if path ~= nil and path ~= "" then bin .. ":" .. path else bin end
  end
  -- With no key, each run is given the access token of its own time ([`Credential.signed`]).
  e["ANTHROPIC_API_KEY"] = nil
  if key ~= "" then e["ANTHROPIC_API_KEY"] = key end
  e["HARNESS_ANTHROPIC_API_KEY"] = nil
  e["XDG_DATA_HOME"] = data
  e["HOME"] = home
  -- The web API's 127.0.0.1 is this host's: a relay behind an https_proxy reaches only what no_proxy names directly.
  for _, name in ipairs({ "NO_PROXY", "no_proxy" }) do
    local listed = e[name]
    e[name] = if listed ~= nil and listed ~= "" then listed .. ",127.0.0.1" else "127.0.0.1" end
  end
  return e
end

--- The environment a task's check gets: `base` without what signs in to an API or belongs to the CI job. A check runs
--- what the model wrote, outside the agent's sandbox.
local function check_env(base: {string: string}): {string: string}
  local e: mut {string: string} = {}
  for k, v in pairs(base) do
    if k:match("^HARNESS_") == nil and k:match("^ANTHROPIC_") == nil and k:match("^GITHUB_") == nil and
        k:match("^ACTIONS_") == nil and k:match("^OPENROUTER_") == nil and k:match("_TOKEN$") == nil then
      e[k] = v
    end
  end
  return e
end

--- `text`, a run tool's text, without each bullet line (`- `) that starts with one of the comma-apart prefixes of
--- `spec`, such as `Host.check,Host.edit`. Nil and why where a prefix starts none: a mistyped one would pay for a round
--- that measures nothing.
function Agent.without_bullets(text: string, spec: string): (string) | (nil, string)
  local kept = text
  for prefix in spec:gmatch("[^,]+") do
    local lines: mut {string} = {}
    local found = false
    -- Each prefix is sought in the whole text, as one may start with another.
    for line in (text .. "\n"):gmatch("(.-)\n") do
      if line:sub(1, 2 + #prefix) == "- " .. prefix then found = true end
    end
    if not found then return nil, "no bullet of the run text starts with " .. prefix end
    for line in (kept .. "\n"):gmatch("(.-)\n") do
      if line:sub(1, 2 + #prefix) ~= "- " .. prefix then lines[#lines + 1] = line end
    end
    kept = table.concat(lines, "\n")
  end
  return kept
end

--- `tool` with its `run_text`: a file beneath `out` that holds the tool's run text less the bullets its `drop` names.
--- `tool` itself where it has no `drop`. The text is what the tool's own `agent prompt` prints. The file is named by the
--- text's sha256, so a call that is refused later changes no text a running arm reads. Nil and why where a prefix starts
--- no bullet of the text, or where the tool does not take the text it is given (a release with no `--run-text`). Called
--- before the first run, so neither costs a round.
function Agent.ablate(tool: Agent.Tool, out: string, system: Agent.System, base: {string: string}): (Agent.Tool) | (nil, string)
  local spec = tool.drop
  if spec == nil then return tool end
  local env = env_of(base, "", out .. "/" .. tool.name .. "/data", out .. "/" .. tool.name .. "/home", nil)
  --- The run tool's text, the last part of what `agent prompt` prints with `more` added.
  local function shown(more: {string}): (string) | (nil, string)
    local argv: mut {string} = { tool.path, "agent", "prompt", table.unpack(more) }
    if tool.commands == true then argv[#argv + 1] = "--commands" end
    -- At the root, which has no AGENTS.md for the prompt to hold.
    -- A tool that is a checkout's bin/cosmic may boot first, for minutes, as its home here is a new one.
    local said = system.run(argv, "/", env, 900)
    if said.code ~= 0 then
      return nil, Agent.first_line(said.stderr) or ("exit " .. tostring(said.code))
    end
    local text = said.stdout:match('.*<tool name="run">\n(.*)\n</tool>\n*$')
    if text == nil then return nil, "`agent prompt` prints no run tool" end
    return text
  end
  local whole, whole_why = shown({})
  if whole == nil then return nil, "--drop: tool " .. tool.name .. ": " .. whole_why end
  local kept, kept_why = Agent.without_bullets(whole, spec)
  if kept == nil then return nil, "--drop: tool " .. tool.name .. ": " .. kept_why end
  local path = out .. "/" .. tool.name .. "/run_text-" .. Hash.hex_sha256(kept):sub(1, 16) .. ".txt"
  system.put(path, kept)
  local taken, taken_why = shown({ "--run-text", path })
  if taken == nil then return nil, "--drop: tool " .. tool.name .. ": " .. taken_why end
  if taken ~= kept then
    return nil, "--drop: tool " .. tool.name .. " does not show the text it was given"
  end
  return { ...tool, run_text = path }
end

--- `text` quoted for bash.
local function quoted(text: string): string
  return "'" .. (text:gsub("'", "'\\''")) .. "'"
end

--- Lays out `servers` for a run of `tool` in a fresh directory, through `system`: each one's program and data in a
--- directory of its name, and the config naming them all, each held to reading its own directory. Every user may
--- read them: where the agent is root, its servers run as a user of their own. The config's path.
local function laid_out(system: Agent.System, given: {Agent.Server}, tool: Agent.Tool, prefix: string): string
  local dir = system.fresh(prefix)
  local servers: mut {string: Json.Value} = {}
  for _, server in ipairs(given) do
    local own = dir .. "/" .. server.name
    system.put(own .. "/server.tl", server.source)
    system.put(own .. "/data.tsv", server.data)
    local entry: mut {string: Json.Value} = {
      command = Json.array({ tool.path, "--standalone", own .. "/server.tl", own .. "/data.tsv" }),
      policy = { grants = Json.array({ { path = own, letters = "r" } }) },
    }
    local about = server.about
    if about ~= nil then entry["description"] = about end
    servers[server.name] = entry
  end
  local encoded = assert(Json.encode({ servers = servers }))
  system.put(dir .. "/mcp.json", encoded)
  local opened = system.run({ "chmod", "-R", "a+rX", dir }, "/", nil, 60)
  assert(opened.code == 0, "chmod " .. dir .. ": " .. opened.stderr)
  return dir .. "/mcp.json"
end

--- Runs every task of `options` `reps` times with each tool, through `system`, with `key` and `base` the
--- environment; each run's answer goes to `write`. The results, in order. A run that ends with an error before its
--- first request, when no run before it made one, is graded "broken" and ends the round (the last result says why
--- in `stopped`), since every run after it would meet what it met.
function Agent.execute(options: Agent.Options, system: Agent.System, key: string, base: {string: string},
                       write: function(string, string), store?: Agent.Store): {Agent.Result}
  -- Every directory the evals make, each removed once it is used, and all that are left where a step raises.
  local made: mut {string} = {}
  local function sweep()
    for _, dir in ipairs(made) do
      system.discard(dir)
    end
    made = {}
  end
  local own: Agent.System = {
    run = system.run,
    fresh = function(prefix: string): string
      local dir = system.fresh(prefix)
      made[#made + 1] = dir
      return dir
    end,
    discard = system.discard,
    spent = system.spent,
    put = system.put,
    serve = system.serve,
    retarget = system.retarget,
  }
  -- A copy of the task's fixture at `dest`, with the files that instruct an agent left out when the evals say so,
  -- and the task's setup run in it.
  local first_tool = options.tools[1]
  -- What a task's truth and setup are run with: `$tool`, `$files` and `$shared`.
  local function prefix(task: Agent.Task): string
    return "tool=" .. quoted((first_tool and first_tool.path) or "cosmic") .. "; files=" ..
      quoted((options.testdata or "") .. "/files/" .. task.name) .. "; shared=" ..
      quoted((options.testdata or "") .. "/files/truth") .. "; "
  end
  local function copied(dest: string, task: Agent.Task)
    local project = task.fixture
    local from = if project ~= nil then (options.testdata or "") .. "/" .. project else options.fixture end
    own.run({ "cp", "-a", from .. "/.", dest }, "/", nil, 600)
    if options.without_agents_md == true then
      own.run({ "rm", "-f", dest .. "/AGENTS.md", dest .. "/CLAUDE.md" }, "/", nil, 60)
    end
    local setup = task.setup
    if setup ~= nil then
      local set = own.run({ "bash", "-c", prefix(task) .. setup }, dest, nil, 60)
      assert(set.code == 0, "the setup of " .. task.name .. " failed: " .. set.stderr)
    end
  end
  -- Why the round stopped before its end: the first run ended before a request was answered, so the rest would too.
  local halted: string? = nil
  local reached = false
  local ran, got = pcall(function(): {Agent.Result}
    local results: mut {Agent.Result} = {}
    local truths: mut {string: string} = {}
    -- What a right answer to `task` leaves, computed on the first run that is graded: a round that goes on, whose
    -- runs the store holds, makes none.
    local function truth_of(task: Agent.Task): string
      -- A template's targets each have a truth of their own.
      local truth_key = task.name .. "\n" .. task.truth .. "\n" .. (task.setup or "")
      local known = truths[truth_key]
      if known ~= nil then return known end
      local pristine = own.fresh("truth-" .. task.name .. "-")
      copied(pristine, task)
      local script = prefix(task) .. task.truth
      local first = task.servers and task.servers[1]
      local site = task.site
      local served: string? = if first ~= nil then first.data elseif site ~= nil then site.data else nil end
      local data_dir: string? = nil
      if served ~= nil then
        data_dir = own.fresh("data-" .. task.name .. "-")
        local data = data_dir .. "/data.tsv"
        own.put(data, served)
        script = "data=" .. quoted(data) .. "; " .. script
      end
      local truth = own.run({ "bash", "-c", script }, pristine, nil, 60)
      truths[truth_key] = Agent.lines_of(truth.stdout)
      sweep()
      return truths[truth_key] or ""
    end
    local only: mut {string: boolean} = {}
    for _, name in ipairs(options.arms or {}) do
      only[name] = true
    end
    for _, tool in ipairs(options.tools) do
      if halted ~= nil then break end
      if options.arms ~= nil and only[tool.name] ~= true then continue end
      local data, home = options.out .. "/" .. tool.name .. "/data", options.out .. "/" .. tool.name .. "/home"
      own.run({ "mkdir", "-p", data, home }, "/", nil, 60)
      local bin: string? = nil
      if tool.commands == true then
        -- The tool first on PATH as `cosmic`, in a directory of its own: the sandbox grants each directory of PATH,
        -- and one named bin would bring the directory that holds it, the tool's data too.
        local dir = options.out .. "/" .. tool.name .. "/path"
        local placed = own.run({ "bash", "-c", 'mkdir -p "$1" && cp "$(command -v "$0")" "$1/cosmic" && ' ..
            'chmod -R a+rX "$1"', tool.path, dir }, "/", nil, 60)
        assert(placed.code == 0, "the tool of " .. tool.name .. " was not put on PATH: " .. placed.stderr)
        bin = dir
      end
      local env = env_of(base, key, data, home, bin)
      for _, template in ipairs(options.tasks) do
        if halted ~= nil then break end
        for rep = 1, options.reps do
          if halted ~= nil then break end
          local task = Agent.bound(template, options.seed or 0, rep)
          local done = (if store ~= nil then store.known(tool.name, task.name, rep) else nil end)
          if done ~= nil then
            -- A run the store holds: it counts as one made, so the first run of this process need not reach a request.
            if done.grade ~= "broken" then reached = true end
            results[#results + 1] = done
            continue
          end
          local truth = truth_of(task)
          local marker = "bench-" .. tool.name .. "-" .. task.name .. "-"
          local work = own.fresh(marker)
          copied(work, task)
          -- Each run's own build home and temporary directory, as a test's worker has them in its scratch
          -- directory (internal/build/test_sandbox.tl): no run reads what another built.
          local scratch = own.fresh("scratch-" .. marker)
          -- Searchable by every user, its tmp as /tmp is: where the agent is root, its sandboxed programs run as a user
          -- of their own, which is granted files beneath it.
          local laid = own.run({ "bash", "-c", 'mkdir -p "$0/build" "$0/tmp" && chmod 755 "$0" "$0/build" && ' ..
              'chmod 1777 "$0/tmp"', scratch }, "/", nil, 60)
          assert(laid.code == 0, "the scratch directory of a run was not laid out: " .. laid.stderr)
          local run_env: mut {string: string} = {}
          for k, v in pairs(env) do
            run_env[k] = v
          end
          run_env["COSMIC_BUILD_HOME"] = scratch .. "/build"
          run_env["TMPDIR"] = scratch .. "/tmp"
          local program = tool.path
          if task.own == true then
            local found = own.run({ tool.path, "--standalone", work .. "/internal/build/paths.tl", work }, work, run_env, 60)
            local directory = Agent.first_line(found.stdout)
            assert(found.code == 0 and directory ~= nil,
              "the build directory of " .. task.name .. "'s copy was not named: " .. found.stderr)
            program = directory .. "/bin/cosmic"
            own.retarget(tool.path, program, work)
            -- The sandbox grants a deep `bin` on PATH as its parent (cosmic/agent/policy.tl): this copy's own build
            -- directory, which its commands build into all the same.
            if bin ~= nil then run_env["PATH"] = directory .. "/bin:" .. (run_env["PATH"] or "") end
          end
          local argv: mut {string} = { program, "agent", "ask", "--model", options.model }
          local effort = tool.effort
          if effort ~= nil then
            argv[#argv + 1] = "--effort"
            argv[#argv + 1] = effort
          end
          if tool.commands == true then argv[#argv + 1] = "--commands" end
          local usd = task.usd
          if usd ~= nil then
            argv[#argv + 1] = "--budget"
            argv[#argv + 1] = ("cost=%.2f"):format(usd)
            -- What the model was shown and wrote, whole: these runs are read for what went wrong in them.
            argv[#argv + 1] = "--json"
          end
          local given = tool.run_text
          if given ~= nil then
            argv[#argv + 1] = "--run-text"
            argv[#argv + 1] = given
          end
          local servers = task.servers
          if servers ~= nil then
            local config = laid_out(own, servers, tool, "mcp-" .. tool.name .. "-" .. task.name .. "-")
            argv[#argv + 1] = "--mcp"
            argv[#argv + 1] = config
          end
          local prompt = task.prompt
          local stop: function() = function() end
          local unserved: string? = nil
          local site = task.site
          if site ~= nil then
            local dir = own.fresh("site-" .. tool.name .. "-" .. task.name .. "-")
            own.put(dir .. "/site.tl", site.source)
            own.put(dir .. "/data.tsv", site.data)
            local port, ended = own.serve({ tool.path, "--standalone", dir .. "/site.tl", dir .. "/data.tsv",
              dir .. "/port" }, dir, dir .. "/port", 60)
            if port == nil then
              unserved = "the web API did not start: " .. tostring(ended)
            else
              stop = ended
              argv[#argv + 1] = "--connect"
              argv[#argv + 1] = "127.0.0.1:" .. port
              prompt = (prompt:gsub("{url}", "http://127.0.0.1:" .. port))
            end
          end
          local follow_up = task.follow_up
          local again: mut {string} = {}
          for _, word in ipairs(argv) do
            again[#again + 1] = word
          end
          argv[#argv + 1] = prompt
          -- A run that raises still ends the web API.
          local asked: Agent.Output = { code = 127, stdout = "", stderr = unserved or "" }
          local ran, why = pcall(function()
            if unserved ~= nil then return end
            --- One ask, signed by the token of its own time where there is no key.
            local function ask(words: {string}): Agent.Output
              if key == "" then
                local signs, unsigned = Credential.signed(base, key)
                if signs == nil then return { code = 2, stdout = "", stderr = unsigned } end
                for name, value in pairs(signs) do
                  run_env[name] = value
                end
              end
              return own.run(words, work, run_env, options.timeout)
            end
            asked = ask(argv)
            if follow_up == nil or asked.code ~= 0 then return end
            again[#again + 1] = "--continue"
            again[#again + 1] = follow_up
            local next_asked = ask(again)
            asked = { code = next_asked.code, stdout = asked.stdout .. "\n--- follow-up\n" .. next_asked.stdout,
              stderr = asked.stderr .. "\n--- follow-up\n" .. next_asked.stderr,
              seconds = (asked.seconds or 0) + (next_asked.seconds or 0) }
          end)
          stop()
          if not ran then error(why, 0) end
          local left = Agent.lines_of(own.run({ "bash", "-c", "tool=" .. quoted(tool.path) .. "; files=" ..
              quoted((options.testdata or "") .. "/files/" .. task.name) .. "; " .. task.check }, work, check_env(base), 60).stdout)
          local grade = "fail"
          if truth == "" then grade = "unfit" elseif left == truth then grade = "pass" end
          local spent = own.spent(tool.name, work:match("[^/]+$") or marker)
          -- An error exit with no request answered was not the model's: a setup that failed, or a sign-in the API
          -- refused, is told from a wrong answer.
          local broke: string? = nil
          -- A timeout (124) is slow, not broken: its request may have been out when it ended.
          if asked.code ~= 0 and asked.code ~= 124 and (spent == nil or spent.requests == 0 or spent.output == 0) then
            grade = "broken"
            broke = Agent.first_line(if asked.stderr ~= "" then asked.stderr else asked.stdout end)
            if unserved == nil and not reached then
              halted = "the first run ended before a request was answered (exit " .. tostring(asked.code) .. "): " ..
                (broke or "no output")
            end
          elseif spent ~= nil and spent.requests > 0 and spent.output > 0 then
            reached = true
          end
          write(options.out .. "/" .. tool.name .. "/" .. task.name .. "-" .. tostring(rep) .. ".txt",
            "grade: " .. grade .. "\nexit: " .. tostring(asked.code) .. "\n--- prompt\n" .. task.prompt .. "\n--- left\n" .. left .. "\n--- truth\n" ..
              truth .. "\n--- words\n" .. asked.stdout .. "\n--- stderr\n" .. asked.stderr .. "\n")
          local result: Agent.Result = { tool = tool.name, task = task.name, rep = rep, grade = grade, why = broke,
            spent = spent, wall = asked.seconds or 0 }
          results[#results + 1] = result
          if store ~= nil then store.record(tool, result) end
          sweep()
        end
      end
    end
    return results
  end)
  sweep()
  if not ran then error(got, 0) end
  local last = got[#got]
  if halted ~= nil and last ~= nil then last.stopped = halted end
  return got
end

--- The first line of `text` that is not blank, cut to 200 bytes; nil for none.
function Agent.first_line(text: string): string?
  for line in (text .. "\n"):gmatch("(.-)\n") do
    local trimmed = ((line:gsub("^%s+", "")):gsub("%s+$", ""))
    if trimmed ~= "" then return trimmed:sub(1, 200) end
  end
  return nil
end

--- The world as it is: commands found on PATH, run with Child.
local function real(out: string): Agent.System
  local function run(argv: {string}, cwd: string, env: {string: string}?, seconds: integer): Agent.Output
    local first = argv[1] or ""
    local program = first
    if first:sub(1, 1) ~= "/" then
      local found, _ = Proc.find(first)
      program = found or first
    end
    local full: mut {string} = { program }
    for i = 2, #argv do
      full[#full + 1] = argv[i]
    end
    local began = Clock.monotonic_ns()
    local res, why = Child.run(full, { cwd = cwd, env = env, stdin = "null", stdout = "capture",
      stderr = "capture", timeout_ns = seconds * 1000000000 })
    local took = (Clock.monotonic_ns() - began) / 1e9
    if res == nil then
      return { code = 127, stdout = "", stderr = tostring(why), seconds = took }
    end
    local code = res.code or 128
    if res.timed_out then code = 124 end
    return { code = code, stdout = res.stdout or "", stderr = res.stderr or "", seconds = took }
  end
  local function fresh(prefix: string): string
    return (assert(Fs.mkdtemp(prefix)))
  end
  -- A directory that cannot be removed is left, rather than end the evals and lose the runs graded so far.
  local function discard(dir: string)
    local _, _ = Fs.remove_tree(dir)
  end
  local function spent(tool: string, marker: string): Agent.Spent?
    local db, _ = Sqlite.open(out .. "/" .. tool .. "/data/cosmic/agent/sessions.db")
    if db == nil then return nil end
    local s = AgentSpent.of(db, marker)
    local _, _ = db:close()
    return s
  end
  local function put(path: string, text: string)
    local parent = path:match("^(.*)/[^/]*$")
    if parent ~= nil and parent ~= "" then assert(Fs.mkdirs(parent)) end
    assert(Fs.write(path, text))
  end
  local function serve(argv: {string}, cwd: string, ready: string, seconds: integer): (string, function()) |
      (nil, string)
    local handle, why = Child.start(argv, { cwd = cwd, stdin = "null", stdout = "inherit", stderr = "inherit",
      timeout_ns = Child.FOREVER })
    if handle == nil then return nil, tostring(why) end
    local stop = function() local _, _ = handle:close() end
    local deadline = Clock.monotonic_ns() + seconds * 1000000000
    while Clock.monotonic_ns() < deadline do
      local text, _ = Fs.read(ready)
      local port = text and text:match("^(%d+)")
      if port ~= nil then return port, stop end
      local done, _ = handle:try_wait()
      if done ~= nil and done.finished then
        stop()
        return nil, "it ended before it served"
      end
      local _, _ = Clock.sleep(Clock.ms(5))
    end
    stop()
    return nil, "it did not serve in " .. tostring(seconds) .. " s"
  end
  local function retarget(from: string, to: string, root: string)
    local parent = to:match("^(.*)/[^/]*$")
    if parent ~= nil and parent ~= "" then assert(Fs.mkdirs(parent)) end
    local real_root = assert(sys.realpath(root))
    -- A tool named bare, as `--tool t=cosmic` names it, is the one on PATH, as [`real`]'s `run` finds it.
    local source = from
    if from:find("/", 1, true) == nil then
      local found, _ = Proc.find(from)
      source = found or from
    end
    assert(Fs.write(to, ArtifactRow.with(assert(Fs.read(source)), to .. ".retarget.db", real_root)))
    -- rwxr-xr-x
    assert(Fs.chmod(to, 493))
  end
  return { run = run, fresh = fresh, discard = discard, spent = spent, put = put, serve = serve, retarget = retarget }
end

--- Copies the binary of `tool` to <out>/<name>/tool/cosmic and gives the round that copy to run: a rebuild of the tree
--- it came from, while the round runs, changes no arm. Where the round goes on and the copy is the binary `noted` (the
--- sha256 the round noted for the arm), it is kept, and `note` says if the tool's path now holds another binary; any
--- other copy, such as one an earlier round left in the same `--out`, is made again. A script that is no portable
--- cosmic ([`bin/cosmic`] is one) cannot be copied out of its tree, and runs as it is. The arm names the binary by its
--- sha256.
function Agent.freeze(tool: Agent.Tool, out: string, noted?: string): (Agent.Frozen) | (nil, string)
  local source = tool.path
  if source:find("/", 1, true) == nil then
    local found, _ = Proc.find(source)
    if found == nil then return nil, "no " .. source .. " on PATH for the tool " .. tool.name end
    source = found
  end
  local bytes, read_why = Fs.read(source)
  if bytes == nil then return nil, "tool " .. tool.name .. ": " .. tostring(read_why) end
  local dir = out .. "/" .. tool.name .. "/tool"
  local copy = dir .. "/cosmic"
  local path = copy
  local note: string? = nil
  local have = false
  local status, _ = Fs.status(copy)
  if status ~= nil and status.exists and noted ~= nil then
    local was, _ = Hash.hex_file("sha256", copy)
    have = was == noted
  end
  -- A portable cosmic starts as a script does, and ends as an artifact.
  local script = bytes:sub(1, 2) == "#!"
  if script then
    local portable, _ = pcall(ArtifactRow.apart, bytes)
    script = not portable
  end
  if script then
    path = source
    note = "tool " .. tool.name .. " is a script, which runs from where it is: a change to its tree reaches the round"
  elseif not have then
    local made, made_why = Fs.mkdirs(dir)
    if made == nil then return nil, dir .. ": " .. tostring(made_why) end
    -- Written under another name and renamed, so a copy found later is whole.
    local partial = copy .. ".partial"
    local wrote, wrote_why = Fs.write(partial, bytes)
    if wrote == nil then return nil, partial .. ": " .. tostring(wrote_why) end
    -- rwxr-xr-x
    local chmoded, chmod_why = Fs.chmod(partial, 493)
    if chmoded == nil then return nil, partial .. ": " .. tostring(chmod_why) end
    local moved, moved_why = Fs.rename(partial, copy)
    if moved == nil then return nil, tostring(moved_why) end
  else
    local now, _ = Hash.hex_file("sha256", source)
    if noted ~= now then
      note = "tool " .. tool.name .. ": " .. tool.path .. " is not the binary this round began with, which it goes on with (" ..
        copy .. ")"
    end
  end
  local sha, sha_why = Hash.hex_file("sha256", path)
  if sha == nil then return nil, path .. ": " .. tostring(sha_why) end
  return { tool = { name = tool.name, path = path, drop = tool.drop, effort = tool.effort, commands = tool.commands },
    arm = { name = tool.name, sha = sha, path = tool.path, effort = tool.effort, drop = tool.drop, commands = tool.commands },
    note = note }
end

--- `counts` as a JSON object.
local function counts_of(counts: {string: integer}): {string: Json.Value}
  local object: mut {string: Json.Value} = {}
  for key, k in pairs(counts) do
    object[key] = k
  end
  return object
end

--- The line of each run of `results` for results.json, which tools that read it by tool name still read.
local function rows_of(results: {Agent.Result}): {Json.Value}
  local rows: mut {Json.Value} = {}
  for _, r in ipairs(results) do
    local row: mut {string: Json.Value} = { tool = r.tool, task = r.task, rep = r.rep, grade = r.grade, wall = r.wall }
    local s = r.spent
    if s ~= nil then
      row["requests"], row["cost"], row["input"], row["output"] = s.requests, s.cost, s.input, s.output
      row["cache_read"], row["cache_write"] = s.cache_read, s.cache_write
      row["seconds"], row["tools"], row["runs"] = s.seconds, s.tools, s.runs
      row["refused"], row["first_read"] = s.refused, s.first_read
      row["start"], row["subagents"], row["compactions"] = s.start, s.subagents, s.compactions
      row["codes"], row["causes"], row["layers"] = counts_of(s.codes), counts_of(s.causes), counts_of(s.layers)
      row["guesses"], row["helpers"] = counts_of(s.guesses), counts_of(s.helpers)
      row["printed"] = counts_of(s.printed)
    end
    local broke = r.why
    if broke ~= nil then row["why"] = broke end
    rows[#rows + 1] = row
  end
  return rows
end

--- The runs of `all` that are of a tool and a task of `options`, and a rep it asks for.
local function wanted(options: Agent.Options, all: {Agent.Result}): {Agent.Result}
  local tools: mut {string: boolean} = {}
  for _, t in ipairs(options.tools) do
    tools[t.name] = true
  end
  local tasks: mut {string: boolean} = {}
  for _, t in ipairs(options.tasks) do
    tasks[t.name] = true
  end
  local kept: mut {Agent.Result} = {}
  for _, r in ipairs(all) do
    if tools[r.tool] == true and tasks[r.task] == true and r.rep <= options.reps then
      kept[#kept + 1] = r
    end
  end
  return kept
end

--- Whether the process of an arm that ended with `code` (nil for a signal) ended as an arm does: 0 where its runs were
--- made, or where it stopped early, which the database notes for the call that started it to read. Any other code is
--- a crash or a refusal (an uncaught error exits 1), and is told as one.
function Agent.arm_ended(code: integer?): boolean
  return code == 0
end

--- The command line of the process that runs the arm `name` of the round `argv` asks for. `argv` comes last, as a `--` in
--- it ends the options.
function Agent.arm_words(name: string, argv: {string}): {string}
  return { "--arm", name, table.unpack(argv) }
end

--- Runs the arms `names` of the round, each in a process of its own, at most `jobs` at a time: this program again, given
--- `argv` and `--arm`. Each shares the database. Nil and why where one cannot start, or where one ended other than as
--- an arm does ([`Agent.arm_ended`]): the others run to their end first, and the round writes no report.
local function in_processes(argv: {string}, names: {string}, jobs: integer, log: function(string)): (true) | (nil, string)
  local again, again_why = Proc.relaunch()
  if again == nil then
    return nil, "--jobs: this program cannot start again: " .. tostring(again_why)
  end
  local env: mut {string: string} = {}
  for k, v in pairs(Env.all()) do
    env[k] = v
  end
  for k, v in pairs(again.env) do
    env[k] = v
  end
  local running: mut {string: Child.Handle} = {}
  local waiting: mut {string} = {}
  for _, name in ipairs(names) do
    waiting[#waiting + 1] = name
  end
  local function count(): integer
    local n = 0
    for _, _ in pairs(running) do
      n = n + 1
    end
    return n
  end
  local failed: mut {string} = {}
  while #waiting > 0 or count() > 0 do
    while #waiting > 0 and count() < jobs do
      local name = table.remove(waiting, 1) or ""
      local words: mut {string} = {}
      for _, w in ipairs(again.argv) do
        words[#words + 1] = w
      end
      local script = again.script
      if script ~= nil then words[#words + 1] = script end
      for _, w in ipairs(Agent.arm_words(name, argv)) do
        words[#words + 1] = w
      end
      local handle, why = Child.start(words, { cwd = again.cwd, env = env, fds = again.fds, stdin = "null",
        stdout = "inherit", stderr = "inherit", timeout_ns = Child.FOREVER })
      if handle == nil then
        for _, h in pairs(running) do
          local _, _ = h:close()
        end
        return nil, "arm " .. name! .. " did not start: " .. tostring(why)
      end
      log("arm " .. name! .. " started in its own process")
      running[name] = handle
    end
    for name, handle in pairs(running) do
      local done, _ = handle:try_wait()
      if done ~= nil and done.finished then
        local res = done.result
        local code = (if res ~= nil then res.code else nil end)
        log("arm " .. name .. " ended with exit " .. tostring(code))
        running[name] = nil
        if not Agent.arm_ended(code) then
          failed[#failed + 1] = name .. " (exit " .. tostring(code) .. ")"
        end
      end
    end
    -- Arms run for minutes: a tenth of a second of lag costs nothing and wakes this process little.
    local _, _ = Clock.sleep(Clock.ms(100))
  end
  if #failed > 0 then
    return nil, "the process of an arm ended with an error: " .. table.concat(failed, ", ")
  end
  return true
end

--- How often a run's row is put before the round gives up, and the pause between two tries. The database waits a minute
--- for a lock in each try, so a lock held for less than five minutes loses no run.
local PUT_TRIES <const> = 5
local PUT_PAUSE <const> = Clock.seconds(5)

--- Commits a run by `put`, tried again where it fails, as the run is paid for: a round that goes on without its row
--- would pay again. `failed` is told why after each try but the last, and waits. Nil and why where no try did it.
function Agent.keep(put: function(): (true) | (nil, string), failed: function(string)): (true) | (nil, string)
  for try = 1, PUT_TRIES do
    local ok, why = put()
    if ok ~= nil then return true end
    if try == PUT_TRIES then return nil, why end
    failed(why)
  end
  return nil, "not tried"
end

--- Runs the evals `argv` asks for: 0 when every graded run passed, 1 when one did not, 2 for a bad command line, 3 when
--- the round is not whole (it stopped, or a run is broken or missing), so its numbers are not a result. A test
--- gives `given`, the world to run them in.
function Agent.main(argv: {string}, given?: Agent.World): integer
  local options, why = Agent.parse(argv)
  if options == nil then
    local _, _ = Fs.stderr:write("eval/agent: " .. why .. "\n")
    return 2
  end
  local function complain(text: string): integer
    local _, _ = Fs.stderr:write("eval/agent: " .. text .. "\n")
    return 2
  end
  local out = options.out
  local world: Agent.World = given or { system = real(out), env = Env.all(), pause = function()
    local _, _ = Clock.sleep(PUT_PAUSE)
  end }
  local key = world.env["ANTHROPIC_API_KEY"] or world.env["HARNESS_ANTHROPIC_API_KEY"] or ""
  local signs, unsigned = Credential.signed(world.env, key)
  if signs == nil then return complain(unsigned) end
  assert(Fs.mkdirs(out))
  local system = world.system
  local round = options.round or out:match("([^/]+)/*$") or "round"
  -- A line for each step, from each process: what a round that ended without a word was doing.
  local function log(line: string)
    local stamp = Time.format_rfc3339(Clock.now_ns(), nil, { digits = 0 })
    local _, _ = Fs.append(out .. "/round.log", stamp .. " " .. round .. " " .. line .. "\n")
  end
  local before: {string: Agent.Earlier}? = nil
  local against = options.against
  if against ~= nil then
    local found, bad = Runs.against(against, options.against_round, round)
    if found == nil then return complain("--against " .. against .. ": " .. bad) end
    before = found
  end
  local db, db_why = Runs.open(options.db or (out .. "/runs.db"))
  if db == nil then return complain(db_why) end
  -- The arms this process runs, each as the binary it keeps.
  local only: mut {string: boolean} = {}
  for _, name in ipairs(options.arms or {}) do
    only[name] = true
  end
  local running: mut {Agent.Tool} = {}
  local arms: mut {Runs.Arm} = {}
  local by_name: mut {string: Runs.Arm} = {}
  local selected: mut {string} = {}
  for _, tool in ipairs(options.tools) do
    if options.arms == nil or only[tool.name] == true then
      local said, noted = Runs.noted(db, round, tool.name)
      if not said then return complain(noted) end
      local frozen, freeze_why = Agent.freeze(tool, out, noted)
      if frozen == nil then return complain(freeze_why) end
      local ablated, ablate_why = Agent.ablate(frozen.tool, out, system, world.env)
      if ablated == nil then return complain(ablate_why) end
      running[#running + 1] = ablated
      arms[#arms + 1] = frozen.arm
      by_name[tool.name] = frozen.arm
      selected[#selected + 1] = tool.name
      local note = frozen.note
      if note ~= nil then
        log(note)
        local _, _ = Fs.stderr:write("eval/agent: " .. note .. "\n")
      end
    else
      running[#running + 1] = tool
    end
  end
  local began, began_why = Runs.begin(db, { id = round, model = options.model, reps = options.reps,
    fixture = options.fixture, without_agents_md = options.without_agents_md, seed = options.seed or 0 }, arms)
  if began == nil then return complain(began_why) end
  local earlier: {string: Agent.Earlier}? = nil
  -- Only the call that names every arm writes the report, and knows every arm's binary to match by.
  if against ~= nil and before ~= nil and options.arms == nil then
    local shas: mut {string: string} = {}
    for name, arm in pairs(by_name) do
      shas[name] = arm.sha
    end
    earlier = AgentReport.by_sha(AgentReport.renamed(before, options.against_as), shas)
    local note = AgentReport.unmatched(options, earlier)
    if note ~= nil then
      local _, _ = Fs.stderr:write("eval/agent: --against " .. against .. ": " .. note .. "\n")
    end
  end
  if options.arms == nil then
    local reopened, reopened_why = Runs.reopen(db, round)
    if reopened == nil then return complain(reopened_why) end
  end
  log("begun: arms " .. table.concat(selected, ", ") .. "; reps " .. tostring(options.reps) .. "; db " ..
      (options.db or (out .. "/runs.db")))
  local jobs = options.jobs or Agent.default_jobs(#selected)
  local stopped: string? = nil
  if jobs > 1 and options.arms == nil and #selected > 1 then
    local started, start_why = in_processes(argv, selected, jobs, log)
    if started == nil then return complain(start_why) end
  else
    local store: Agent.Store = {
      known = function(tool: string, task: string, rep: integer): Agent.Result?
        local said, held = Runs.known(db, round, tool, task, rep)
        -- A database that cannot say ends the round: a run taken for not committed would be paid for twice.
        if not said then error(held, 0) end
        -- A run that did not reach the model is made again: its cause was the harness's, which may be mended.
        if held == nil or held.grade == "broken" then return nil end
        return held
      end,
      record = function(tool: Agent.Tool, result: Agent.Result)
        local arm = by_name[tool.name]
        assert(arm ~= nil, "no arm " .. tool.name)
        local kept, kept_why = Agent.keep(function(): (true) | (nil, string)
          return Runs.put(db, round, arm, options.model, result)
        end, function(refused: string)
          log("not committed: " .. tool.name .. " " .. result.task .. " " .. tostring(result.rep) .. ": " .. refused)
          world.pause()
        end)
        assert(kept, "a graded run is in its .txt file alone: " .. tostring(kept_why))
      end,
    }
    local run_options: Agent.Options = { tools = running, fixture = options.fixture, out = out, tasks = options.tasks,
      reps = options.reps, model = options.model, timeout = options.timeout,
      without_agents_md = options.without_agents_md, against = options.against, controls = options.controls,
      testdata = options.testdata, arms = options.arms, seed = options.seed }
    local results = Agent.execute(run_options, system, key, world.env, function(path: string, text: string)
      assert(Fs.write(path, text))
      local grade = text:match("^grade: (%S+)") or "?"
      -- A line as each run ends, so a long round shows it moves.
      print(grade .. "  " .. path)
      log(grade .. " " .. path)
    end, store)
    local last = results[#results]
    stopped = last and last.stopped
    local finished, finish_why = Runs.finish(db, round, stopped)
    if stopped ~= nil then log("stopped: " .. stopped) end
    -- An arm's stop reaches the call that started it through the database alone.
    if finished == nil and stopped ~= nil and options.arms ~= nil then
      return complain("the stop could not be noted: " .. tostring(finish_why))
    end
  end
  if options.arms ~= nil then
    -- Part of a round: the report waits for a call that names every arm.
    log("arms " .. table.concat(selected, ", ") .. " done")
    local _, _ = db:close()
    -- A stop is noted in the database, where the call that started the arms reads it: an exit of 1 is a crash's.
    if stopped ~= nil then
      local _, _ = Fs.stderr:write("eval/agent: stopped: " .. stopped .. "\n")
    end
    return 0
  end
  local all, all_why = Runs.results(db, round)
  if all == nil then return complain(all_why) end
  local results = wanted(options, all)
  stopped = stopped or Runs.stopped(db, round)
  local _, _ = Runs.finish(db, round, nil)
  local _, _ = db:close()
  local expected = #options.tools * #options.tasks * options.reps
  local missing = expected - #results
  assert(Fs.write(out .. "/report.md", AgentReport.report(options, results, earlier) .. "\n"))
  assert(Fs.write(out .. "/results.json", assert(Json.encode(Json.array(rows_of(results)))) .. "\n"))
  print(out .. "/report.md")
  log("report written: " .. tostring(#results) .. " runs")
  if stopped ~= nil then
    local _, _ = Fs.stderr:write("eval/agent: stopped: " .. stopped .. "\n")
    return 3
  end
  if missing > 0 then
    local _, _ = Fs.stderr:write("eval/agent: " .. tostring(missing) .. " of " .. tostring(expected) ..
        " runs are not in the database: run the same command again to go on\n")
    return 3
  end
  for _, r in ipairs(results) do
    if r.grade == "broken" then return 3 end
  end
  for _, r in ipairs(results) do
    if r.grade == "fail" then return 1 end
  end
  return 0
end

return Agent
