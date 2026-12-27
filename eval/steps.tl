--- The steps of agent-eval.yml, under EVAL_DIR.
---
---     bin/cosmic eval/steps.tl prepare|round|guide|gather|tree-prepare|tree-round|tree-gather
---
--- `prepare` keeps a copy of this checkout's tool as the round's binary, and lays the fixture: this commit's tree.
---
--- `round` and `guide` run under `cosmic-ci identity-run`. `round` runs eval/agent (EVAL_TASKS, EVAL_REPS) with the
--- binary twice, `main` and its control `ctl`, whose difference is the noise. A task that fails is the round's result,
--- not this step's failure: it fails where the round is not whole (eval/agent's exit 3: a sign-in refused, a run broken
--- or missing). `guide` records the transcripts of doc/guides/agent.md.
---
--- `gather` puts what the workflow uploads in EVAL_DIR/results, as far as the steps before it came, without the homes and
--- the binaries, and the report's totals in the run's summary. It prints the report, the failed runs, the guide's
--- transcripts and main's other runs in the job's log.
---
--- The `tree-` steps run eval/tree with `cosmic agent` on two commits of main, EVAL_OLD and EVAL_NEW: EVAL_TASKS, and of
--- EVAL_REPS the part EVAL_PART (K/N). The round is EVAL_JOBS such jobs, which make EVAL_PAIRS pairs of tasks, and spends
--- at most EVAL_USD: each job has a share of its own, and what one leaves goes to no other. EVAL_RUNNER claude has Claude
--- Code work in the second arm, pi has Pi, and EVAL_EFFORT, where it is not empty, is that arm's effort. Its runs last
--- longer than an access token, so eval/signer.tl signs their requests in. `tree-gather` prints runs.db in the log too,
--- as base64 of gzip, so that the parts of a round can be put together, and of each run that failed its grade, its change
--- and its words.
local Archive = require("cosmic.archive")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Compress = require("cosmic.compress")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Oauth = require("cosmic.oauth")
local Proc = require("cosmic.proc")
local String = require("cosmic.string")

local record Steps
  type Environment = {string: string}
  --- An agent that eval/tree runs beside `cosmic agent`, as its maker serves it for this platform.
  record Program
    --- Where its .tar.gz is, and the digest of that.
    url: string
    sha256: string
    --- What of the archive is installed, and in which directory: a program, or a directory that holds one of the same name.
    member: string
    into: string
  end
end

--- The most one run may spend, in dollars.
local RUN_USD <const> = 0.25
--- What a run of eval/tree with Haiku is taken to cost where a round's dollars are too few for its runs: more than the
--- dearest job's mean, $0.026.
local EXPECT_USD <const> = 0.03

--- What EVAL_EFFORT may be: "" is the agent's own.
local EFFORTS <const>: {string: boolean} = { [""] = true, low = true, medium = true, high = true, xhigh = true, max = true }

--- The last of the tasks of eval/tree to land, which an older tree does not hold. Before #6287, older still, an agent
--- counted a long prompt at a fifth of its price, and passed its limit.
local OLDEST <const> = "7a1280ae"

--- The system's programs alone: the agent's sandbox grants each directory of PATH, and a runner's names many.
local PATH <const> = "/usr/local/bin:/usr/bin:/bin"

local PROGRAMS <const>: {string: Steps.Program} = {
  -- 2.1.357, as npm serves it. No script of the package runs.
  claude = {
    url = "https://registry.npmjs.org/@anthropic-ai/claude-code-linux-x64/-/claude-code-linux-x64-2.1.357.tgz",
    sha256 = "d6171f94a00222373b9d7ee93b5c052f1d89776c0b549e55e286626a1c430c56",
    member = "package/claude", into = "/usr/local/bin",
  },
  pi = {
    url = "https://github.com/earendil-works/pi/releases/download/v1.11.0/pi-linux-x64.tar.gz",
    sha256 = "347e2f9f2a33eca08b60587e227ea9262772bf1f344708a9b7fc31f7d2bcb6ba",
    member = "pi", into = "/opt",
  },
}

local function put(text: string)
  assert(Fs.stdout:write(text))
end

local function complain(why: string)
  local _, _ = Fs.stderr:write("eval/steps.tl: " .. why .. "\n")
end

--- The exit status of `argv`, with `env` over this process's environment. It stays in this process's group and ends with
--- it, so that a step which is cancelled leaves no round asking.
local function status_of(argv: {string}, env?: Steps.Environment): integer
  local program = assert(Proc.find(argv[1]!))
  local given = Env.all()
  for name, value in pairs(env or {}) do
    given[name] = value
  end
  return Child.shell_status(Child.run({ program, table.unpack(argv, 2) }, { env = given,
    stdin = "null", process_group = false, ends_with_parent = true, timeout_ns = Child.FOREVER })!)
end

local function run(argv: {string}, env?: Steps.Environment)
  local status = status_of(argv, env)
  assert(status == 0, argv[1]! .. " exited " .. tostring(status))
end

--- What `argv` writes to standard output, or nil where it fails.
local function answer(argv: {string}): string?
  local program = assert(Proc.find(argv[1]!))
  local ran = Child.run({ program, table.unpack(argv, 2) }, { stdin = "null", stdout = "capture",
    capture_limit = 256 * 1024 * 1024, timeout_ns = Clock.minutes(5) })!
  return if ran.ok then ran.stdout else nil end
end

--- Lets the agent's sandbox make user namespaces, which Ubuntu 24.04 refuses.
local function allow_namespaces()
  local setting = "kernel.apparmor_restrict_unprivileged_userns"
  if Fs.status("/proc/sys/" .. setting:gsub("%.", "/"))!.exists then
    run({ "sudo", "sysctl", "-qw", setting .. "=0" })
  end
end

--- Whether `text` holds a Claude key or token, or a signed web token: the artifact is public.
function Steps.holds_token(text: string): boolean
  for start, pattern in pairs({ ["sk-ant-"] = "^sk%-ant%-[a-z0-9]+%-([%w_-]+)", ["eyJ"] = "^eyJ([%w_-]+)%.eyJ" }) do
    local at = text:find(start, 1, true)
    while at ~= nil do
      if #(text:match(pattern, at) or "") >= 20 then return true end
      at = text:find(start, at + 1, true)
    end
  end
  return false
end

--- Removes each file under `dir` that holds a token.
local function drop_tokens(dir: string)
  for _, name in ipairs(Fs.walk(dir)!) do
    local path = dir .. "/" .. name
    if Steps.holds_token(Fs.read(path)!) then
      complain(path .. " holds a token, and is not kept")
      Fs.remove(path)!
    end
  end
end

--- `env[name]` as a whole number.
local function whole(env: Steps.Environment, name: string): integer
  return (assert(math.tointeger(tonumber(env[name])), name .. " is no whole number"))
end

--- The reps of the job that `env` names: those of 1 to EVAL_REPS that are every Nth from the Kth.
function Steps.own_reps(env: Steps.Environment): integer
  local k, n = assert(env["EVAL_PART"]):match("^(%d+)/(%d+)$")
  local part, parts = assert(math.tointeger(tonumber(k))), assert(math.tointeger(tonumber(n)))
  return (whole(env, "EVAL_REPS") + parts - part) // parts
end

--- The job's share of the round's dollars, rounded down: RUN_USD twice, as its two runs under way hold it back, and of
--- what all jobs leave after that, as much as it has of the reps. With less, a job makes one run at a time.
function Steps.share(env: Steps.Environment): string
  local left = assert(tonumber(env["EVAL_USD"])) - whole(env, "EVAL_JOBS") * 2 * RUN_USD
  local share = 2 * RUN_USD + (left * Steps.own_reps(env)) / (whole(env, "EVAL_PAIRS") * whole(env, "EVAL_REPS"))
  return string.format("%.4f", math.floor(share * 10000) / 10000)
end

--- Why the inputs of the round that `env` names are refused, before an hour of preparing; nil where they are not.
function Steps.refusal(env: Steps.Environment): string?
  local usd, reps, effort = env["EVAL_USD"] or "", env["EVAL_REPS"] or "", env["EVAL_EFFORT"] or ""
  if usd:match("^%d+$") == nil and usd:match("^%d+%.%d+$") == nil then
    return "usd is dollars, such as 0.5"
  end
  if reps:match("^[1-9]%d*$") == nil then return "reps is a whole number above 0" end
  -- What an earlier attempt paid is not known here.
  if env["GITHUB_RUN_ATTEMPT"] ~= "1" then
    return "a re-run could pass usd: dispatch a new round"
  end
  -- A pair of tasks with two arms is 4 runs a rep.
  local need = whole(env, "EVAL_JOBS") * 2 * RUN_USD + whole(env, "EVAL_PAIRS") * 4 * whole(env, "EVAL_REPS") * EXPECT_USD
  if assert(tonumber(usd)) < need then
    return string.format("usd is too few for %s reps: give %g or more", reps, need)
  end
  local runner = env["EVAL_RUNNER"] or ""
  if runner ~= "agent" and PROGRAMS[runner] == nil then return "runner is agent, claude or pi" end
  if EFFORTS[effort] == nil then
    return "effort is low, medium, high, xhigh or max, or empty"
  end
  return nil
end

--- Why `commit` is no commit for a round, nil where it is one. A model is asked in what it holds, so it is main's, and
--- on main's own line: main holds the commits of each pull request too, which passed no train.
local function commit_refusal(commit: string): string?
  local id = answer({ "git", "rev-parse", "--verify", "--quiet", commit .. "^{commit}" })
  local line = assert(answer({ "git", "rev-list", "--first-parent", "HEAD" }))
  if id == nil or not String.contains("\n" .. line, "\n" .. id) then
    return "not on main's own line: " .. commit
  end
  if answer({ "git", "merge-base", "--is-ancestor", OLDEST, String.trim(id) }) == nil then
    return "older than #6391, which a task undoes: " .. commit
  end
  return nil
end

--- Downloads `program`'s archive to `path`, in 4 tries at most: a round that a refused download stops is not run again,
--- but dispatched and paid anew.
local function download(program: Steps.Program, path: string)
  for try = 1, 4 do
    local got, why = Http.download(program.url, path, { timeout_ns = Clock.minutes(10), roots = "mozilla", classical = true,
      digests = { sha256 = program.sha256 } })
    if got ~= nil then return end
    complain(program.url .. ": " .. tostring(why))
    assert(try < 4, "no try fetched it")
    local _, _ = Clock.sleep(Clock.seconds(5 * try))
  end
end

--- Puts the program `name` on the PATH of a round.
local function install(name: string, program: Steps.Program, dir: string)
  local archive, unpacked = dir .. "/" .. name .. ".tgz", dir .. "/" .. name
  download(program, archive)
  Archive.extract(archive, unpacked)!
  run({ "sudo", "cp", "-R", unpacked .. "/" .. program.member, program.into .. "/" })
  Fs.remove(archive)!
  Fs.remove_tree(unpacked)!
  local installed = program.into .. "/" .. name
  if Fs.stat(installed)!.kind == "dir" then
    run({ "sudo", "ln", "-sf", installed .. "/" .. name, "/usr/local/bin/" .. name })
  end
  run({ "/usr/local/bin/" .. name, "--version" }, { PI_OFFLINE = "1" })
end

--- The exit status of eval/tree on this job's part of the round, with `more` words and `env`.
local function tree(env: Steps.Environment, dir: string, more: {string}, given: Steps.Environment): integer
  return status_of({ "eval/tree", "--arm", "old=" .. env["EVAL_OLD"]!, "--arm", "new=" .. env["EVAL_NEW"]!, "--out",
    dir .. "/tree", "--tasks", env["EVAL_TASKS"]!, "--reps", env["EVAL_REPS"]!, "--part", env["EVAL_PART"]!,
    table.unpack(more) }, given)
end

--- 0 where a round that ended with `status` is whole and wrote `result`, else 3. 1 is a crash's too, which leaves none.
local function whole_round(status: integer, result: string): integer
  local written, _ = Fs.stat(result)
  if status <= 1 and written ~= nil and written.size > 0 then return 0 end
  complain("the round is not whole (exit " .. tostring(status) .. ")")
  return 3
end

local function prepare(_env: Steps.Environment, dir: string): integer
  allow_namespaces()
  Fs.mkdirs(dir .. "/fixture")!
  local archive = dir .. "/fixture.tar"
  run({ "git", "archive", "-o", archive, "HEAD" })
  run({ "tar", "-xf", archive, "-C", dir .. "/fixture" })
  Fs.remove(archive)!
  local built = assert(answer({ "bin/cosmic-bootstrap", "--standalone", "internal/build/paths.tl", Fs.absolute(".")! }))
  run({ "cp", "-L", String.trim(built) .. "/bin/cosmic", dir .. "/main" })
  run({ dir .. "/main", "--version" })
  return 0
end

local function round(env: Steps.Environment, dir: string): integer
  -- An access token has 7 minutes left at the least when an ask starts (internal/ci/identity.tl).
  local status = status_of({ "eval/agent", "--tool", "main=" .. dir .. "/main", "--tool", "ctl=" .. dir .. "/main",
    "--control", "ctl", "--fixture", dir .. "/fixture", "--out", dir .. "/round", "--model", "haiku",
    "--tasks", env["EVAL_TASKS"]!, "--reps", env["EVAL_REPS"]!, "--no-agents-md", "--timeout", "400" }, { PATH = PATH })
  Fs.write(dir .. "/status", tostring(status) .. "\n")!
  return whole_round(status, dir .. "/round/results.json")
end

local function guide(_env: Steps.Environment, dir: string): integer
  return status_of({ "bin/cosmic", "eval/guide.tl", dir .. "/main", dir .. "/guide" }, { PATH = PATH })
end

--- Ends what a cancelled round left running, which would still ask, and write as `gather` reads.
local function end_round(dir: string)
  local _ = status_of({ "pkill", "-KILL", "-f", dir .. "/" })
  local _, _ = Clock.sleep(Clock.seconds(1))
end

--- The paths of `dir`'s entries whose names match `pattern`, sorted; none where there is no such directory.
local function entries(dir: string, pattern: string): {string}
  local names, _ = Fs.list(dir)
  local paths: mut {string} = {}
  for _, name in ipairs(names or {}) do
    if name:match(pattern) ~= nil then paths[#paths + 1] = dir .. "/" .. name end
  end
  table.sort(paths)
  return paths
end

--- Copies `path`, a file or a directory, into the directory `into`, which is made; nothing where there is none.
local function keep(path: string, into: string)
  if Fs.stat(path) == nil then return end
  Fs.mkdirs(into)!
  run({ "cp", "-R", path, into .. "/" })
end

--- What the file `path` holds, "" where there is none.
local function held(path: string): string
  local text, _ = Fs.read(path)
  return text or ""
end

local function summary(env: Steps.Environment, text: string)
  Fs.append(assert(env["GITHUB_STEP_SUMMARY"]), text)!
end

--- Runs `show`, whose output holds what a model wrote: no line of it is taken as a workflow command.
local function with_no_commands(show: function())
  local stop = Oauth.random(16)!
  put("::stop-commands::" .. stop .. "\n")
  show()
  put("\n::" .. stop .. "::\n")
end

--- Prints the file `path` under its name in `results`, where it holds something.
local function show(path: string, results: string)
  local text = held(path)
  if text ~= "" then put("\n===== " .. path:sub(#results + 2) .. "\n" .. text) end
end

--- Whether the run of the transcript or grade `text` failed.
local function failed(text: string): boolean
  return (text .. "\n"):sub(1, 12) == "grade: fail\n"
end

local function gather(env: Steps.Environment, dir: string): integer
  end_round(dir)
  local results, from = dir .. "/results", dir .. "/round"
  Fs.mkdirs(results)!
  for _, name in ipairs({ "runs.db", "runs.db-wal", "round.log", "report.md", "results.json" }) do
    keep(from .. "/" .. name, results)
  end
  for _, tool in ipairs({ "main", "ctl" }) do
    for _, path in ipairs(entries(from .. "/" .. tool, "%.txt$")) do
      keep(path, results .. "/" .. tool)
    end
  end
  for _, path in ipairs(entries(dir .. "/guide", "")) do
    if Fs.stat(path)!.kind == "file" then keep(path, results .. "/guide") end
  end
  drop_tokens(results)
  local status = String.trim(held(dir .. "/status"))
  if status ~= "0" and status ~= "1" then
    summary(env, "**The round is not whole (exit " .. (if status == "" then "none" else status end) ..
        "): its numbers are not a result.**\n")
  end
  local report = held(results .. "/report.md")
  if report ~= "" then
    -- The totals; each task's lines are in the artifact.
    summary(env, report:sub(1, (("\n" .. report):find("\n## largest", 1, true) or (#report + 1)) - 1):sub(1, 60000))
  else
    summary(env, "The round wrote no report: see round.log in the artifact.\n")
  end
  -- The log too, which the API serves where an artifact's host is not reachable: the report, the runs that failed, the
  -- guide's transcripts, and last, as they are the most, main's other runs: the report does not say what a slow one that
  -- passed read and ran.
  with_no_commands(function()
    show(results .. "/report.md", results)
    local passed: mut {string} = {}
    for _, tool in ipairs({ "main", "ctl" }) do
      for _, path in ipairs(entries(results .. "/" .. tool, "%.txt$")) do
        if failed(held(path)) then
          show(path, results)
        elseif tool == "main" then
          passed[#passed + 1] = path
        end
      end
    end
    for _, path in ipairs(entries(results .. "/guide", "")) do
      show(path, results)
    end
    for _, path in ipairs(passed) do
      show(path, results)
    end
  end)
  return 0
end

local function tree_prepare(env: Steps.Environment, dir: string): integer
  local refusal = Steps.refusal(env)
  if refusal ~= nil then
    complain(refusal)
    return 2
  end
  if Steps.own_reps(env) == 0 then
    print("part " .. env["EVAL_PART"]! .. " of " .. env["EVAL_REPS"]! .. " reps is empty")
    Fs.append(assert(env["GITHUB_OUTPUT"]), "idle=true\n")!
    return 0
  end
  for _, commit in ipairs({ env["EVAL_OLD"]!, env["EVAL_NEW"]! }) do
    refusal = commit_refusal(commit)
    if refusal ~= nil then
      complain(refusal)
      return 2
    end
  end
  allow_namespaces()
  Fs.mkdirs(dir)!
  local program = PROGRAMS[env["EVAL_RUNNER"]!]
  if program ~= nil then install(env["EVAL_RUNNER"]!, program, dir) end
  -- 1 is a task that is unfit, which no arm runs, and a crash's too: the round prepares what is missing.
  local status = tree(env, dir, { "--prepare" }, {})
  return if status == 1 then 0 else status end
end

local function tree_round(env: Steps.Environment, dir: string): integer
  -- Each agent's own default for Haiku unless one is given, said so that the round notes it.
  local runner, effort = env["EVAL_RUNNER"]!, env["EVAL_EFFORT"] or ""
  if effort == "" then effort = if runner == "agent" then "low" else "medium" end end
  local status = tree(env, dir, { "--runner", "new=" .. runner, "--effort", "old=low", "--effort", "new=" .. effort,
    "--model", "haiku", "--run-usd", tostring(RUN_USD), "--round-usd", Steps.share(env), "--timeout", "1200" }, { PATH = PATH })
  return whole_round(status, dir .. "/tree/report.md")
end

--- The end of `text`, where an agent's answer is, each line set in, as one of a model's could pass for the start of a file.
function Steps.set_in(text: string): string
  local shown = text:sub(-30000):gsub("\r", "\n"):gsub("\n$", "")
  return "| " .. shown:gsub("\n", "\n| ") .. "\n"
end

local function tree_gather(env: Steps.Environment, dir: string): integer
  end_round(dir)
  local results = dir .. "/results"
  Fs.mkdirs(results)!
  for _, name in ipairs({ "runs.db", "runs.db-wal", "report.md", "paid.txt", "runs" }) do
    keep(dir .. "/tree/" .. name, results)
  end
  -- Of a round that was ended, the runs under way.
  for _, slot in ipairs(entries(dir .. "/tree/slots", "")) do
    local unfinished, home = results .. "/unfinished/" .. Fs.basename(slot), slot .. "/home"
    for _, path in ipairs(entries(home .. "/.local/share/cosmic/agent", "^sessions%.db")) do
      keep(path, unfinished)
    end
    keep(home .. "/.cache/cosmic/agent/home/.claude/projects", unfinished)
    keep(home .. "/.cache/cosmic/agent/home/.pi/sessions", unfinished)
  end
  drop_tokens(results)
  with_no_commands(function()
    local report = held(results .. "/report.md")
    summary(env, report:sub(1, 60000))
    put(report)
    for _, name in ipairs({ "paid.txt", "runs.db", "runs.db-wal" }) do
      local bytes = held(results .. "/" .. name)
      if bytes ~= "" then
        put("\n===== " .. name .. "\n" .. Codec.base64(Compress.encode("gzip", bytes)!):gsub(("."):rep(76), "%0\n") .. "\n")
      end
    end
    for _, task in ipairs(entries(results .. "/runs", "")) do
      for _, one in ipairs(entries(task, "")) do
        if failed(held(one .. "/grade.txt")) then
          for _, name in ipairs({ "grade.txt", "change.diff", "words.txt" }) do
            local text = held(one .. "/" .. name)
            if text ~= "" then
              put("\n===== failed " .. one:sub(#results + #"/runs/" + 1) .. "/" .. name .. "\n" .. Steps.set_in(text))
            end
          end
        end
      end
    end
  end)
  return 0
end

local STEPS <const>: {string: function(env: Steps.Environment, dir: string): integer} = {
  prepare = prepare, round = round, guide = guide, gather = gather,
  ["tree-prepare"] = tree_prepare, ["tree-round"] = tree_round, ["tree-gather"] = tree_gather,
}

function Steps.main(argv: {string}): integer
  local step = STEPS[argv[1] or ""]
  if step == nil or argv[2] ~= nil then
    complain("usage: bin/cosmic eval/steps.tl prepare|round|guide|gather|tree-prepare|tree-round|tree-gather")
    return 2
  end
  local env = Env.all()
  return step(env, (assert(env["EVAL_DIR"], "EVAL_DIR is not set")))
end

return Steps
