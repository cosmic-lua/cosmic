--- Carries caches from a train run to the push to main for the same commit.
---
--- A train's `suite` jobs upload the verdicts and compiles their runs used (`carry-<job>`). If a leg's suite is split
--- into two halves, each half uploads what it used. Main then moves to the exact commit the train tested, so every
--- test in main's push has the same key it had on the train. Main's run finds the train's run (`carry-find`). Before
--- any suite starts, main's `carry` jobs join the halves and save those uploads as main's newest caches, under the
--- names the train's jobs gave them (`carry-join`). Main's suites, and pull requests created on that commit in the
--- meantime, then use those caches.
---
--- A run is accepted only if it is a green run of ci.yml for a push to a `train/` branch in this repository for the
--- commit itself. The jobs of main's push run the same code. Its gate passed, so its ref held no cache of its own
--- when the gate checked (internal/ci/ref_caches.tl).
---
--- Without carried caches, main's suites use only what main saved before, as when no train tested the commit. A
--- lookup that fails outputs no run and does not fail any job.
local Descriptor = require("internal.ci.descriptor")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local GithubApi = require("internal.ci.github_api")
local Shape = require("cosmic.shape")
local Sqlite = require("cosmic.sqlite")
local StepEnv = require("internal.ci.step_env")

local record Carry
  --- Joined caches left by a leg's jobs.
  record Joined
    --- The directory that holds the joined caches.
    dir: string
    --- The cache names, by kind ([`Carry.names`]).
    names: {string:string}
  end
end

--- The cache kinds a job leaves, matching the prefixes of their names.
local KINDS <const>: {string} = { "verdicts", "compiles" }

--- Timeout for the lookup, in seconds.
local LOOKUP_SECONDS <const> = 30

--- The repository a run's branch is in.
local record HeadRepository
  full_name: string
end

--- Fields read from a workflow run.
local record RunItem
  id: integer
  event: string
  head_branch?: string
  head_sha: string
  conclusion?: string
  head_repository?: HeadRepository
end

local record RunList
  workflow_runs: {RunItem}
end
local RUNS <const> = Shape.record_of("RunList")

--- Writes the newest green train run for GITHUB_SHA in GITHUB_REPOSITORY to step output `run`. Outputs nothing and
--- prints the reason if no matching run exists or GitHub does not return one. If `client` is nil, makes no request
--- and prints `absent` as the reason. Always returns 0.
function Carry.find(env: {string:string}, step: StepEnv.Step, client?: GithubApi.Client, absent?: string): integer
  local sha = StepEnv.required(env, "GITHUB_SHA")
  local repository = StepEnv.required(env, "GITHUB_REPOSITORY")
  if client == nil then
    step.print("carry-find: " .. (absent or "no client") .. "; main takes nothing")
    return 0
  end
  local text, why = GithubApi.get(client, "repos/" .. repository .. "/actions/workflows/ci.yml/runs?head_sha=" .. sha ..
      "&event=push&status=success&per_page=100", LOOKUP_SECONDS)
  local listed: RunList? = nil
  if text ~= nil then
    local decoded, trouble = RUNS:decode_into(text)
    listed, why = decoded, tostring(trouble)
  end
  if listed == nil then
    step.print("carry-find: GitHub did not say which runs tested " .. sha .. " (" .. why .. "); main takes nothing")
    return 0
  end
  for _, run in ipairs(listed.workflow_runs) do
    local home = run.head_repository
    if run.head_sha == sha and run.event == "push" and run.conclusion == "success" and
        (run.head_branch or ""):sub(1, 6) == "train/" and home ~= nil and home.full_name == repository then
      step.print("carry-find: " .. tostring(run.head_branch) .. " tested " .. sha .. " in run " .. tostring(run.id))
      step.output("run=" .. tostring(run.id))
      return 0
    end
  end
  step.print("carry-find: no train tested " .. sha .. "; main takes nothing")
  return 0
end

--- Runs `cosmic-ci carry-find` using the process environment.
function Carry.find_command(_argv: {string}): integer
  local env = Env.all()
  local client, absent = GithubApi.live(env)
  return Carry.find(env, StepEnv.live(env), client, absent)
end

--- Returns the cache names uploaded by a train job for `leg`, keyed by kind, parsed from the `text` of its
--- `carry-keys` file. Includes a kind only if the file contains a cache for that kind and `leg` whose name ends in
--- `sha`. Main's suites use that suffix to detect a train cache and skip saving their own (ci.yml).
function Carry.names(leg: string, sha: string, text: string): {string:string}
  local out: mut {string:string} = {}
  for _, kind in ipairs(KINDS) do
    local prefix = kind .. "-" .. leg .. "-"
    for line in text:gmatch("[^\n]+") do
      if line:sub(1, #prefix) == prefix and line:sub(#prefix + 1):match("^[%x-]*%x%-(%x+)$") == sha then
        out[kind] = line
      end
    end
  end
  return out
end

--- Copies rows from the cache at `from` into the cache at `into`, skipping keys already present in `into`. Returns
--- false and an error message if either file is not a cache or a table has a different schema in each.
function Carry.add(into: string, from: string): boolean, string
  local db, opened = Sqlite.open(into, { writable = true, create = true })
  if db == nil then return false, into .. ": " .. opened.message end
  local function refused(why: string): boolean, string
    local _, _ = db:close()
    return false, from .. ": " .. why
  end
  local attached, unattached = db:run("ATTACH ?1 AS half", { { text = from } })
  if not attached then return refused(tostring(unattached)) end
  local tables, unread = db:rows("SELECT half.name, half.sql, ifnull(own.sql, '') FROM half.sqlite_schema AS half " ..
      "LEFT JOIN main.sqlite_schema AS own ON own.type = 'table' AND own.name = half.name " ..
      "WHERE half.type = 'table' AND half.name NOT LIKE 'sqlite_%'")
  if tables == nil then return refused(tostring(unread)) end
  for _, row in ipairs(tables) do
    local name, sql, own = row:text(1), row:text(2), row:text(3)
    if own == "" then
      local made, unmade = db:exec(sql)
      if not made then return refused(tostring(unmade)) end
      local indexes, unindexed = db:rows("SELECT sql FROM half.sqlite_schema WHERE type = 'index' AND tbl_name = ?1 " ..
          "AND sql IS NOT NULL", { { text = name } })
      if indexes == nil then return refused(tostring(unindexed)) end
      for _, index in ipairs(indexes) do
        local indexed, trouble = db:exec(index:text(1))
        if not indexed then return refused(tostring(trouble)) end
      end
    elseif own ~= sql then
      return refused("its table " .. name .. " has a different shape")
    end
    local quoted = '"' .. name:gsub('"', '""') .. '"'
    local added, unadded = db:run("INSERT OR IGNORE INTO main." .. quoted .. " SELECT * FROM half." .. quoted)
    if not added then return refused(tostring(unadded)) end
  end
  local closed, unclosed = db:close()
  if not closed then return false, into .. ": " .. tostring(unclosed) end
  return true, ""
end

--- Returns the directories under `dir` left by train jobs, ordered by the suite shard each ran, or `dir` itself if
--- one artifact was downloaded there. Each directory has a `carry-keys` file whose last line identifies its shard
--- (`shard I/N`, or `shard` alone for a whole suite). Returns nil and an error message unless every shard is
--- present exactly once.
local function halves(dir: string): {string}?, string
  local dirs: mut {string} = { dir }
  local names, unlisted = Fs.list(dir)
  if names == nil then return nil, dir .. ": " .. tostring(unlisted) end
  for _, name in ipairs(names) do
    dirs[#dirs + 1] = dir .. "/" .. name
  end
  table.sort(dirs)
  local found: mut {integer:string} = {}
  local count, left = 0, 0
  for _, each in ipairs(dirs) do
    local text, _ = Fs.read(each .. "/carry-keys")
    if text ~= nil then
      local index, of = text:match("\nshard (%d+)/(%d+)\n$")
      local share, shares = math.tointeger(tonumber(index or "1")) or 0, math.tointeger(tonumber(of or "1")) or 0
      if index == nil and text:match("\nshard ?\n$") == nil then
        return nil, each .. ": its file names no share"
      end
      if found[share] ~= nil or share < 1 or share > shares or (left > 0 and shares ~= count) then
        return nil, each .. ": a share " .. tostring(share) .. " of " .. tostring(shares) .. " conflicts with the other shares"
      end
      found[share], count, left = each, shares, left + 1
    end
  end
  if left == 0 then return nil, "the train's job left no shares" end
  if left ~= count then
    return nil, "the train left " .. tostring(left) .. " of " .. tostring(count) .. " shares"
  end
  local out: mut {string} = {}
  for share = 1, count do
    out[share] = assert(found[share])
  end
  return out, ""
end

--- Joins the caches left by the jobs of `leg` under `dir` into one cache of each kind. Returns nil and an error
--- message if a shard is missing, because a suite that used only half its verdicts would not save a full set of its
--- own.
function Carry.join(leg: string, sha: string, dir: string): Carry.Joined?, string
  local found, why = halves(dir)
  local first = if found ~= nil then found[1] else nil end
  if found == nil or first == nil then return nil, why end
  for i = 2, #found do
    for _, cache in ipairs({ "verdicts", "build-cache" }) do
      local from = found[i]! .. "/" .. cache
      local files, unlisted = Fs.list(from)
      if files == nil then return nil, from .. ": " .. tostring(unlisted) end
      for _, file in ipairs(files) do
        if file:sub(-3) == ".db" then
          local into = first .. "/" .. cache .. "/" .. file
          local added, trouble = Carry.add(into, from .. "/" .. file)
          if not added then return nil, trouble end
        end
      end
    end
  end
  local text, unread = Fs.read(first .. "/carry-keys")
  if text == nil then return nil, tostring(unread) end
  return { dir = first, names = Carry.names(leg, sha, text) }, ""
end

--- Runs `cosmic-ci carry-join LEG SHA DIR`, writing `dir`, `verdicts` and `compiles` to `step` outputs
--- ([`Carry.join`]). Returns 1 if the train left no complete set.
function Carry.join_step(argv: {string}, step: StepEnv.Step): integer
  local leg, sha, dir = argv[1], argv[2], argv[3]
  if leg == nil or sha == nil or dir == nil or #argv ~= 3 then
    local _, _ = Descriptor.put(Descriptor.stderr, "carry-join: pass the leg, the commit and the artifact directory\n")
    return 2
  end
  local joined, why = Carry.join(leg, sha, dir)
  if joined == nil then
    step.print("carry-join: " .. why .. "; main takes nothing")
    return 1
  end
  step.output("dir=" .. joined.dir)
  for _, kind in ipairs(KINDS) do
    local name = joined.names[kind]
    if name == nil then
      step.print("carry-join: the train's " .. leg .. " has no cache for " .. kind)
    else
      step.output(kind .. "=" .. name)
    end
  end
  return 0
end

--- Runs [`Carry.join_step`] using the process environment.
function Carry.join_command(argv: {string}): integer
  return Carry.join_step(argv, StepEnv.live(Env.all()))
end

return Carry
