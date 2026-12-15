--- The database of the agent evals: a round's runs, one row each, and the arms (tools) that ran them. It is the source
--- of truth: the report and results.json are read from it, `--against` reads an earlier round from it, and a round
--- that ended early goes on from it, as each run is committed alone, once graded.
---
--- `runs` has a row for each round, arm, task and rep: its grade, its spending, and its refusal causes (as JSON
--- objects, which `json_each` reads: the `causes` view lists them a row each). `rounds` and `arms` are the tables any
--- kind of round shares, as [`internal.build.results`]'s `SHARED` declares them (internal/build/ is the tool's, so eval/ cannot require
--- it: eval/runs_test.tl holds the two the same): `arms` names the binary of each arm by its sha256, so two
--- rounds' arms compare by what they ran and not by the name they were given. What only an eval has is in tables of its
--- own: `eval_rounds` (model, reps, fixture) and `eval_arms` (effort, the bullets dropped, commands).
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Sqlite = require("cosmic.sqlite")

local record Runs
  --- What one run spent, from its session in sessions.db.
  record Spent
    requests: integer
    input: integer
    output: integer
    cache_read: integer
    cache_write: integer
    cost: number
    seconds: number
    tools: integer
    runs: integer
    --- How many run calls the checker refused, and how often each of its codes was named in them.
    refused: integer
    codes: {string: integer}
    --- How often each root cause ("TAG: name", from [`Causes.of`]) was named in a refused snippet, once a snippet.
    causes: {string: integer}
    --- How many refused snippets each layer ("lang", "stdlib", "prompt", "untagged") was a cause in, once a snippet.
    layers: {string: integer}
    --- Each name the model tried that does not exist ("NAME (CODE)", from [`Causes.guess`]), once a run.
    guesses: {string: integer}
    --- How many run snippets repeated the one before them to the letter.
    resends: integer
    --- How many run snippets sorted (`table.sort` or `version_sort`).
    sorts: integer
    --- How many snippets of run named each Host helper, by its name (`bash` for Host.bash, a command no other
    --- helper served): the use a helper is kept or pruned by.
    helpers: {string: integer}
    --- What the session's first request read from the cache: the prefix it shared with another session.
    first_read: integer
  end

  --- One run's result.
  record Result
    tool: string
    task: string
    rep: integer
    --- "pass", "fail", "unfit" (the truth was empty on the fixture) or "broken" (the agent ended with an error
    --- before its first request: the harness or the setup failed, and the model was not tried).
    grade: string
    --- The first line of the standard error of a broken run; nil for any other.
    why?: string
    --- Why the round ended with this run, on the last result of one that did not run to its end.
    mut stopped?: string
    --- nil where no session was found for the run.
    mut spent?: Spent
    --- How long the agent ran, by the wall clock, tools and all.
    wall: number
  end

  --- What an earlier round says of one tool: the refused snippets and their causes ("TAG: name", as [`Runs.Spent`]'s) and
  --- layers, each summed over the tool's runs.
  record Earlier
    mut refused: integer
    --- The runs that kept causes.
    mut runs: integer
    causes: mut {string: integer}
    layers: mut {string: integer}
    --- The sha256 of the binary the tool's arm ran, where the round noted one: what an arm of another name that ran
    --- the same binary is matched by.
    mut sha?: string
  end

  --- An arm of a round: the name its runs have in the report, and what ran them.
  record Arm
    name: string
    --- The sha256 of the binary the arm ran: a copy made when the round began, so a rebuild of the tree under it
    --- does not change the arm.
    sha: string
    --- The path the binary was given as.
    path: string
    effort?: string
    --- The run text bullets left out (`--drop`).
    drop?: string
    commands?: boolean
  end

  --- What a round was run with.
  record Round
    id: string
    model: string
    reps: integer
    fixture: string
    --- True where AGENTS.md and CLAUDE.md are left out of each copy of the fixture (`--no-agents-md`).
    without_agents_md?: boolean
    --- What drew the targets of the template tasks (`--seed`); nil for 0.
    seed?: integer
  end

  --- A database of rounds, open.
  type Store = Sqlite.Handle
end

--- The tables any kind of round shares, as [`internal.build.results`]'s `SHARED` declares them, word for word.
local SHARED <const> = [[
CREATE TABLE IF NOT EXISTS rounds (
  id TEXT PRIMARY KEY,
  started_ns INTEGER NOT NULL,
  finished_ns INTEGER,
  stopped TEXT
);
CREATE TABLE IF NOT EXISTS arms (
  round TEXT NOT NULL REFERENCES rounds (id),
  name TEXT NOT NULL,
  binary TEXT NOT NULL,
  path TEXT NOT NULL,
  PRIMARY KEY (round, name)
);
]]

--- The tables only an eval has, beside the shared `rounds` and `arms`. `agents_md` is 1 where the
--- round's copies keep AGENTS.md and CLAUDE.md, 0 where they leave them out; `seed` drew the template tasks' targets.
--- Each is NULL for a round noted before its column was.
local DDL <const> = [[
CREATE TABLE IF NOT EXISTS eval_rounds (
  round TEXT PRIMARY KEY REFERENCES rounds (id),
  model TEXT NOT NULL,
  reps INTEGER NOT NULL,
  fixture TEXT NOT NULL,
  agents_md INTEGER,
  seed INTEGER
);
CREATE TABLE IF NOT EXISTS eval_arms (
  round TEXT NOT NULL,
  name TEXT NOT NULL,
  effort TEXT,
  drop_bullets TEXT,
  commands INTEGER,
  PRIMARY KEY (round, name),
  FOREIGN KEY (round, name) REFERENCES arms (round, name)
);
CREATE TABLE IF NOT EXISTS runs (
  round TEXT NOT NULL REFERENCES rounds (id),
  arm TEXT NOT NULL,
  task TEXT NOT NULL,
  rep INTEGER NOT NULL,
  model TEXT NOT NULL,
  binary TEXT NOT NULL,
  grade TEXT NOT NULL,
  why TEXT,
  wall REAL NOT NULL,
  requests INTEGER,
  input INTEGER,
  output INTEGER,
  cache_read INTEGER,
  cache_write INTEGER,
  cost REAL,
  seconds REAL,
  tools INTEGER,
  runs INTEGER,
  refused INTEGER,
  first_read INTEGER,
  resends INTEGER,
  sorts INTEGER,
  codes TEXT,
  causes TEXT,
  layers TEXT,
  guesses TEXT,
  helpers TEXT,
  PRIMARY KEY (round, arm, task, rep)
);
CREATE VIEW IF NOT EXISTS causes AS
  SELECT runs.round, runs.arm, runs.task, runs.rep, j.key AS cause, j.value AS n
  FROM runs, json_each(runs.causes) AS j
  WHERE runs.causes IS NOT NULL;
]]

--- `counts` as a JSON object.
local function counted(counts: {string: integer}): string
  local object: mut {string: Json.Value} = {}
  for key, n in pairs(counts) do
    object[key] = n
  end
  return assert(Json.encode(object))
end

--- The counts of the JSON object `text`; none for NULL or what is not one.
local function uncounted(text: string?): {string: integer}
  local found: mut {string: integer} = {}
  if text == nil then return found end
  local object, _ = Json.decode_object(text)
  for key, n in pairs(object or {}) do
    if n is integer then found[key] = n end
  end
  return found
end

local function text_or_null(text: string?): Sqlite.Value
  if text == nil then return Sqlite.NULL end
  return { text = text }
end

--- The cell `i` of `row` as text, or nil for NULL.
local function maybe_text(row: Sqlite.Row, i: integer): string?
  if row:is_null(i) then return nil end
  return row:text(i)
end

--- The names of the columns of the table `name` in `db`.
local function columns(db: Runs.Store, name: string): ({string: boolean}) | (nil, Failure)
  local found, why = db:rows("SELECT name FROM pragma_table_info(?1)", { { text = name } })
  if found == nil then return nil, why end
  local names: mut {string: boolean} = {}
  for _, row in ipairs(found) do
    names[row:text(1)] = true
  end
  return names
end

--- Brings a database made before `eval_rounds.agents_md`, `eval_rounds.seed` and `eval_arms` to the tables of now: the
--- columns are added, and
--- the eval-only fields an older `arms` held are moved to `eval_arms`, so `arms` is the shared table again.
local function upgrade(db: Runs.Store): (true) | (nil, Failure)
  local rounds, rounds_why = columns(db, "eval_rounds")
  if rounds == nil then return nil, rounds_why end
  for _, column in ipairs({ "agents_md", "seed" }) do
    if rounds[column] ~= true then
      local added, added_why = db:exec("ALTER TABLE eval_rounds ADD COLUMN " .. column .. " INTEGER")
      if not added then return nil, added_why end
    end
  end
  local arms, arms_why = columns(db, "arms")
  if arms == nil then return nil, arms_why end
  if arms["effort"] == true then
    local copied, copied_why = db:exec("INSERT OR IGNORE INTO eval_arms (round, name, effort, drop_bullets, commands) " ..
        "SELECT round, name, effort, drop_bullets, commands FROM arms")
    if not copied then return nil, copied_why end
    -- Dropped once copied: the table is then the shared one, and a later open has nothing to bring over.
    local dropped, dropped_why = db:exec("ALTER TABLE arms DROP COLUMN effort; ALTER TABLE arms DROP COLUMN drop_bullets; " ..
        "ALTER TABLE arms DROP COLUMN commands")
    if not dropped then return nil, dropped_why end
  end
  return true
end

--- Opens the database at `path`, made with its tables where it is new. Many processes may share it: one for each
--- arm of a round.
function Runs.open(path: string): (Runs.Store) | (nil, string)
  local db, why = Sqlite.open(path, { writable = true, wal = true, synchronous = "normal" })
  if db == nil then return nil, "runs database " .. path .. ": " .. tostring(why) end
  local made, made_why = db:transact(function(): (true) | (nil, Failure)
    local tables, tables_why = db:exec(SHARED .. DDL)
    if not tables then return nil, tables_why end
    return upgrade(db)
  end)
  if not made then
    local _, _ = db:close()
    return nil, "runs database " .. path .. ": " .. tostring(made_why)
  end
  return db
end

--- True and the sha256 of the binary the arm `name` of `round` was noted with, or nil where it was not; false and why
--- where the database cannot say. A round that goes on keeps its arm's copy of the binary only where this is the copy's.
function Runs.noted(db: Runs.Store, round: string, name: string): (true, string?) | (false, string)
  local found, why = db:rows("SELECT binary FROM arms WHERE round = ?1 AND name = ?2", { { text = round }, { text = name } })
  if found == nil then return false, "runs database: " .. tostring(why) end
  local row = found[1]
  if row == nil then return true, nil end
  return true, row:text(1)
end

--- 1 where a round's copies keep AGENTS.md and CLAUDE.md, 0 where they leave them out.
local function keeps_agents_md(round: Runs.Round): integer
  return if round.without_agents_md == true then 0 else 1 end
end

local function said(kept: integer): string
  return if kept == 1 then "with AGENTS.md" else "with --no-agents-md" end
end

--- Notes the round `round` and its `arms`, or finds them noted by an earlier call, when a round goes on. A round that
--- goes on with another model, reps, fixture or `--no-agents-md` is refused, with why, and so is an arm whose binary,
--- effort, bullets or commands are not the ones noted: its runs would not measure one thing. All or none. A round
--- noted before `agents_md` or `seed` was kept cannot be held to it, and takes this call's.
function Runs.begin(db: Runs.Store, round: Runs.Round, arms: {Runs.Arm}): (true) | (nil, string)
  local ok, why = db:transact(function(): (true) | (nil, Failure)
    local noted, noted_why = db:run("INSERT OR IGNORE INTO rounds (id, started_ns) VALUES (?1, ?2)",
      { { text = round.id }, { integer = Clock.now_ns() } })
    if not noted then return nil, noted_why end
    local seed = round.seed or 0
    local evals, evals_why = db:run("INSERT OR IGNORE INTO eval_rounds (round, model, reps, fixture, agents_md, seed) " ..
        "VALUES (?1, ?2, ?3, ?4, ?5, ?6)", { { text = round.id }, { text = round.model }, { integer = round.reps },
          { text = round.fixture }, { integer = keeps_agents_md(round) }, { integer = seed } })
    if not evals then return nil, evals_why end
    -- A round noted before seed was kept ran each template task on its one old target: going on with drawn targets
    -- would mix them under one rep.
    local legacy, legacy_why = db:rows("SELECT 1 FROM eval_rounds WHERE round = ?1 AND seed IS NULL AND " ..
        "EXISTS (SELECT 1 FROM runs WHERE runs.round = ?1)", { { text = round.id } })
    if legacy == nil then return nil, legacy_why end
    if #legacy > 0 then
      return nil, Failure.new("round " .. round.id .. " began before --seed was kept, on each template task's old " ..
          "target: begin another round")
    end
    -- A round noted before agents_md or seed was kept takes this call's.
    local filled, filled_why = db:run("UPDATE eval_rounds SET agents_md = coalesce(agents_md, ?2), " ..
        "seed = coalesce(seed, ?3) WHERE round = ?1", { { text = round.id }, { integer = keeps_agents_md(round) },
          { integer = seed } })
    if not filled then return nil, filled_why end
    local held, held_why = db:rows("SELECT model, reps, fixture, agents_md, seed FROM eval_rounds WHERE round = ?1",
      { { text = round.id } })
    if held == nil then return nil, held_why end
    local was = held[1]
    if was ~= nil and (was:text(1) ~= round.model or was:integer(2) ~= round.reps) then
      return nil, Failure.new("round " .. round.id .. " began with model " .. was:text(1) .. " and " ..
          tostring(was:integer(2)) .. " reps, and is now asked for " .. round.model .. " and " .. tostring(round.reps) ..
          ": go on with the same, or begin another round")
    end
    if was ~= nil and was:text(3) ~= round.fixture then
      return nil, Failure.new("round " .. round.id .. " began with --fixture " .. was:text(3) .. ", and is now asked for " ..
          round.fixture .. ": go on with the same, or begin another round")
    end
    if was ~= nil and was:integer(4) ~= keeps_agents_md(round) then
      return nil, Failure.new("round " .. round.id .. " began " .. said(was:integer(4)) .. ", and is now asked " ..
          said(keeps_agents_md(round)) .. ": go on with the same, or begin another round")
    end
    if was ~= nil and was:integer(5) ~= seed then
      return nil, Failure.new("round " .. round.id .. " began with --seed " .. tostring(was:integer(5)) ..
          ", and is now asked for " .. tostring(seed) .. ": go on with the same, or begin another round")
    end
    for _, arm in ipairs(arms) do
      local found, found_why = db:rows("SELECT arms.binary, eval_arms.effort, eval_arms.drop_bullets, " ..
          "eval_arms.commands, eval_arms.name FROM arms LEFT JOIN eval_arms USING (round, name) " ..
          "WHERE arms.round = ?1 AND arms.name = ?2", { { text = round.id }, { text = arm.name } })
      if found == nil then return nil, found_why end
      local row = found[1]
      if row == nil then
        local put, put_why = db:run("INSERT INTO arms (round, name, binary, path) VALUES (?1, ?2, ?3, ?4)",
          { { text = round.id }, { text = arm.name }, { text = arm.sha }, { text = arm.path } })
        if not put then return nil, put_why end
        local extra, extra_why = db:run("INSERT INTO eval_arms (round, name, effort, drop_bullets, commands) " ..
            "VALUES (?1, ?2, ?3, ?4, ?5)", { { text = round.id }, { text = arm.name }, text_or_null(arm.effort),
              text_or_null(arm.drop), { integer = (if arm.commands == true then 1 else 0 end) } })
        if not extra then return nil, extra_why end
      elseif row:text(1) ~= arm.sha then
        return nil, Failure.new("arm " .. arm.name .. " of round " .. round.id .. " ran binary " .. row:text(1) ..
            ", and --tool now names " .. arm.sha .. ": go on with the same binary, or begin another round")
      elseif row:is_null(5) then
        return nil, Failure.new("arm " .. arm.name .. " of round " .. round.id .. " has no eval_arms row, so its " ..
            "--effort, --drop and --commands are not known: begin another round")
      elseif maybe_text(row, 2) ~= arm.effort or maybe_text(row, 3) ~= arm.drop or
          (not row:is_null(4) and row:integer(4) == 1) ~= (arm.commands == true) then
        return nil, Failure.new("arm " .. arm.name .. " of round " .. round.id .. " ran with another --effort, " ..
            "--drop or --commands than now: go on with the same, or begin another round")
      end
    end
    return true
  end)
  if not ok then return nil, tostring(why) end
  return true
end

--- Notes that `round` goes on: it has not ended, and its last reason to stop is no longer one. The call that starts a
--- round's arms makes it, once, before they run: an arm that began later would clear what another noted.
function Runs.reopen(db: Runs.Store, round: string): (true) | (nil, string)
  local ok, why = db:run("UPDATE rounds SET finished_ns = NULL, stopped = NULL WHERE id = ?1", { { text = round } })
  if not ok then return nil, tostring(why) end
  return true
end

--- Commits one graded run of the arm `arm`, replacing one of the same round, arm, task and rep.
function Runs.put(db: Runs.Store, round: string, arm: Runs.Arm, model: string, result: Runs.Result): (true) | (nil, string)
  local s = result.spent
  local values: mut {Sqlite.Value} = { { text = round }, { text = arm.name }, { text = result.task },
    { integer = result.rep }, { text = model }, { text = arm.sha }, { text = result.grade },
    text_or_null(result.why), { number = result.wall } }
  if s ~= nil then
    for _, v in ipairs({ { integer = s.requests }, { integer = s.input }, { integer = s.output },
        { integer = s.cache_read }, { integer = s.cache_write }, { number = s.cost }, { number = s.seconds },
        { integer = s.tools }, { integer = s.runs }, { integer = s.refused }, { integer = s.first_read },
        { integer = s.resends }, { integer = s.sorts }, { text = counted(s.codes) }, { text = counted(s.causes) },
        { text = counted(s.layers) }, { text = counted(s.guesses) }, { text = counted(s.helpers) } }) do
      values[#values + 1] = v
    end
  else
    for _ = 1, 18 do
      values[#values + 1] = Sqlite.NULL
    end
  end
  local ok, why = db:run("INSERT OR REPLACE INTO runs (round, arm, task, rep, model, binary, grade, why, wall, requests, " ..
      "input, output, cache_read, cache_write, cost, seconds, tools, runs, refused, first_read, resends, sorts, codes, " ..
      "causes, layers, guesses, helpers) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, " ..
      "?17, ?18, ?19, ?20, ?21, ?22, ?23, ?24, ?25, ?26, ?27)", values)
  if not ok then return nil, tostring(why) end
  return true
end

local COLUMNS <const> = "arm, task, rep, grade, why, wall, requests, input, output, cache_read, cache_write, cost, " ..
  "seconds, tools, runs, refused, first_read, resends, sorts, codes, causes, layers, guesses, helpers"

--- The result a row of `COLUMNS` holds.
local function result_of(row: Sqlite.Row): Runs.Result
  local result: Runs.Result = { tool = row:text(1), task = row:text(2), rep = row:integer(3), grade = row:text(4),
    why = maybe_text(row, 5), wall = row:number(6) }
  if not row:is_null(7) then
    result.spent = { requests = row:integer(7), input = row:integer(8), output = row:integer(9),
      cache_read = row:integer(10), cache_write = row:integer(11), cost = row:number(12), seconds = row:number(13),
      tools = row:integer(14), runs = row:integer(15), refused = row:integer(16), first_read = row:integer(17),
      resends = row:integer(18), sorts = row:integer(19), codes = uncounted(maybe_text(row, 20)),
      causes = uncounted(maybe_text(row, 21)), layers = uncounted(maybe_text(row, 22)),
      guesses = uncounted(maybe_text(row, 23)), helpers = uncounted(maybe_text(row, 24)) }
  end
  return result
end

--- True and the run of the round, arm, task and rep that was committed, or nil where none was: what a round that goes
--- on skips. False and why where the database cannot say (it is locked, say): a run taken for not committed would be
--- paid for twice.
function Runs.known(db: Runs.Store, round: string, arm: string, task: string, rep: integer): (true, Runs.Result?) | (false, string)
  local found, why = db:rows("SELECT " .. COLUMNS .. " FROM runs WHERE round = ?1 AND arm = ?2 AND task = ?3 AND rep = ?4",
    { { text = round }, { text = arm }, { text = task }, { integer = rep } })
  if found == nil then return false, "runs database: " .. tostring(why) end
  local row = found[1]
  if row == nil then return true, nil end
  return true, result_of(row)
end

--- Every run of `round`, in the order they were committed.
function Runs.results(db: Runs.Store, round: string): ({Runs.Result}) | (nil, string)
  local found, why = db:rows("SELECT " .. COLUMNS .. " FROM runs WHERE round = ?1 ORDER BY rowid", { { text = round } })
  if found == nil then return nil, tostring(why) end
  local results: mut {Runs.Result} = {}
  for _, row in ipairs(found) do
    results[#results + 1] = result_of(row)
  end
  return results
end

--- The names of the arms of `round`, in the order they were noted.
function Runs.arms(db: Runs.Store, round: string): ({string}) | (nil, string)
  local found, why = db:rows("SELECT name FROM arms WHERE round = ?1 ORDER BY rowid", { { text = round } })
  if found == nil then return nil, tostring(why) end
  local names: mut {string} = {}
  for _, row in ipairs(found) do
    names[#names + 1] = row:text(1)
  end
  return names
end

--- The round noted last, but `except`: the one `--against` reads where none is named, which is not the round that reads.
function Runs.latest(db: Runs.Store, except: string?): string?
  local found, _ = db:rows("SELECT id FROM rounds WHERE id IS NOT ?1 AND EXISTS (SELECT 1 FROM runs WHERE runs.round = rounds.id) ORDER BY started_ns DESC, rowid DESC LIMIT 1",
    { text_or_null(except) })
  local row = found and found[1]
  if row == nil then return nil end
  return row:text(1)
end

--- What `round` says of each arm: refused snippets, causes and layers, and the binary it ran. An arm none of whose runs kept a spending is left
--- out. Nil and why for a round with no runs.
function Runs.earlier(db: Runs.Store, round: string): ({string: Runs.Earlier}) | (nil, string)
  local found, why = Runs.results(db, round)
  if found == nil then return nil, why end
  if #found == 0 then return nil, "round " .. round .. " has no runs" end
  local by_arm: mut {string: Runs.Earlier} = {}
  for _, r in ipairs(found) do
    local s = r.spent
    if s ~= nil then
      local name = r.tool
      local into = by_arm[name] or { refused = 0, runs = 0, causes = {}, layers = {} }
      into.refused = into.refused + s.refused
      into.runs = into.runs + 1
      for cause, k in pairs(s.causes) do
        into.causes[cause] = (into.causes[cause] or 0) + k
      end
      for tag, k in pairs(s.layers) do
        into.layers[tag] = (into.layers[tag] or 0) + k
      end
      by_arm[name] = into
    end
  end
  local shas, shas_why = db:rows("SELECT name, binary FROM arms WHERE round = ?1", { { text = round } })
  if shas == nil then return nil, tostring(shas_why) end
  for _, row in ipairs(shas) do
    local into = by_arm[row:text(1)]
    if into ~= nil then into.sha = row:text(2) end
  end
  return by_arm
end

--- The reason `round` ended before its last run, if it did.
function Runs.stopped(db: Runs.Store, round: string): string?
  local found, _ = db:rows("SELECT stopped FROM rounds WHERE id = ?1", { { text = round } })
  local row = found and found[1]
  if row == nil then return nil end
  return maybe_text(row, 1)
end

--- Notes that `round` ended, and why where it ended before its last run; a reason noted stays until the round goes on.
function Runs.finish(db: Runs.Store, round: string, stopped: string?): (true) | (nil, string)
  local ok, why = db:run("UPDATE rounds SET finished_ns = ?2, stopped = coalesce(?3, stopped) WHERE id = ?1",
    { { text = round }, { integer = Clock.now_ns() }, text_or_null(stopped) })
  if not ok then return nil, tostring(why) end
  return true
end

return Runs
