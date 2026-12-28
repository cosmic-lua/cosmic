--- What a push to main takes from the train that tested its commit.
---
--- A train's `suite` jobs upload the verdicts and compiles their runs used
--- (`carry-<job>`), where a leg's suite is two halves each what it used. Main then moves to the very commit the train tested, so
--- every test of main's push has the key it had on the train. Its run finds
--- the train's run (`carry-find`), and its `carry` jobs join the halves and
--- save what those jobs uploaded as main's newest caches before a suite
--- starts, under the names the train's jobs gave them (`carry-join`). Main's suites, and the pull
--- requests made on that commit meanwhile, then stand on them.
---
--- A run is taken only where it is a green run of ci.yml, for a push to a
--- branch `train/`, in this repository, of the commit itself: the jobs of
--- main's push run the same code. Its gate passed, so its ref held no cache
--- of its own when the gate looked (internal/ci/ref_caches.tl).
---
--- Without it main's suites stand only on what main saved before, as they do
--- where no train tested the commit. So a lookup that fails names no run, and
--- fails no job.
local Descriptor = require("internal.ci.descriptor")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local GithubApi = require("internal.ci.github_api")
local Shape = require("cosmic.shape")
local Sqlite = require("cosmic.sqlite")
local StepEnv = require("internal.ci.step_env")

local record Carry
  --- What a leg's jobs left, joined.
  record Joined
    --- The directory that holds the joined caches.
    dir: string
    --- Their names, by kind ([`Carry.names`]).
    names: {string:string}
  end
end

--- The caches a job leaves, as their names begin.
local KINDS <const>: {string} = { "verdicts", "compiles" }

--- How long the lookup may take, in seconds.
local LOOKUP_SECONDS <const> = 30

--- The repository a run's branch is in.
local record HeadRepository
  full_name: string
end

--- What is read of a run.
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

--- The step that names, as its output `run`, the newest green train's run
--- of GITHUB_SHA in GITHUB_REPOSITORY. It names none, and says why, where
--- there is none or GitHub does not say. With a nil `client` it asks
--- nothing, for the reason `absent` gives. Always 0.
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

--- `cosmic-ci carry-find`, in the process's environment.
function Carry.find_command(_argv: {string}): integer
  local env = Env.all()
  local client, absent = GithubApi.live(env)
  return Carry.find(env, StepEnv.live(env), client, absent)
end

--- The caches a train's job of `leg` uploaded, by kind, from the `text` of
--- its `carry-keys` file: each only where the file names a cache of that kind
--- and leg, whose name ends in the commit `sha`. Main's suites tell by that
--- end that they stand on a train's, and save none of their own (ci.yml).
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

--- Adds to the cache at `into` the rows of the one at `from` it holds none
--- of the key of. False, and why, where one is no cache, or a table has
--- another shape in each.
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

--- The directories under `dir` that jobs of the train left, by the share of
--- the suite each ran, each with a `carry-keys` file whose last line names it
--- (`shard I/N`, or `shard` alone for a whole suite): `dir` itself for one
--- artifact downloaded to it. Nil and why where they are not every share once.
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

--- Joins what the jobs of `leg` left under `dir`, a cache of each kind to one
--- of them.
--- Nil, and why, where a share is missing, for a suite that stood on half
--- its verdicts would save no whole set of its own.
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

--- `cosmic-ci carry-join LEG SHA DIR`: the outputs `dir`, `verdicts` and
--- `compiles` of `step` ([`Carry.join`]), 1 where the train left no whole set.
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

--- [`Carry.join_step`], in the process's environment.
function Carry.join_command(argv: {string}): integer
  return Carry.join_step(argv, StepEnv.live(Env.all()))
end

return Carry
