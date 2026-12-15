--- [`runs.tl`]: the database of rounds, in memory (in a file for the old tables): a round and its arms, a run put and found again, a round that
--- goes on, an arm whose binary changed, a fixture or AGENTS.md that changed, a database that cannot say, the old
--- tables brought to the new, and what an earlier round says.
local Runs = require("eval.runs")
local Sqlite = require("cosmic.sqlite")
local results = require("internal.build.results")
local Test = require("cosmic.test")

Test.policy{}

local function spent(refused: integer): Runs.Spent
  return { requests = 3, input = 10, output = 20, cache_read = 30, cache_write = 40, cost = 0.5, seconds = 2.5,
    tools = 4, runs = 3, refused = refused, codes = { field_unknown = refused }, causes = { ["lang: x"] = refused },
    layers = { lang = refused }, guesses = { ["Json.nope (field_unknown)"] = 1 }, resends = 1, sorts = 0,
    helpers = { sed = 2 }, first_read = 5 }
end

local function result(tool: string, task: string, rep: integer, grade: string, refused: integer): Runs.Result
  return { tool = tool, task = task, rep = rep, grade = grade, wall = 12.5, spent = spent(refused) }
end

local function open(): Runs.Store
  local db, why = Runs.open(":memory:")
  return (assert(db, why))
end

--- The run r1/a/t/1 the store holds, nil for none; the store must say.
local function known(db: Runs.Store): Runs.Result?
  local said, held = Runs.known(db, "r1", "a", "t", 1)
  assert(said, held)
  return held
end

local function test_a_run_put_is_found_again_with_what_it_spent()
  local db = open()
  local arm: Runs.Arm = { name = "a", sha = "s1", path = "/c", effort = "low", drop = "Host.sed" }
  assert(Runs.begin(db, { id = "r1", model = "m", reps = 2, fixture = "f" }, { arm }))
  assert(known(db) == nil)
  assert(Runs.put(db, "r1", arm, "m", result("a", "t", 1, "pass", 2)))
  local got = assert(known(db))
  assert(got.grade == "pass" and got.wall == 12.5 and got.tool == "a")
  local s = assert(got.spent)
  assert(s.requests == 3 and s.refused == 2 and s.cost == 0.5 and s.codes["field_unknown"] == 2 and s.helpers["sed"] == 2)
  assert(s.layers["lang"] == 2 and s.first_read == 5 and s.resends == 1)
  -- A second put of the same run replaces it.
  assert(Runs.put(db, "r1", arm, "m", result("a", "t", 1, "fail", 0)))
  assert(assert(known(db)).grade == "fail")
  assert(#assert(Runs.results(db, "r1")) == 1)
  local names = assert(Runs.arms(db, "r1"))
  assert(#names == 1 and names[1] == "a")
end

local function test_a_round_goes_on_but_not_with_another_binary()
  local db = open()
  local round: Runs.Round = { id = "r1", model = "m", reps = 1, fixture = "f" }
  assert(Runs.begin(db, round, { { name = "a", sha = "s1", path = "/c" } }))
  assert(Runs.begin(db, round, { { name = "a", sha = "s1", path = "/c" } }))
  local ok, why = Runs.begin(db, round, { { name = "a", sha = "s2", path = "/c" } })
  assert(ok == nil and why:find("arm a of round r1 ran binary s1", 1, true) ~= nil, tostring(why))
  -- A refused call notes nothing: the arm b it named stays unnoted.
  local refused, _ = Runs.begin(db, round, { { name = "b", sha = "s9", path = "/c" }, { name = "a", sha = "s2", path = "/c" } })
  assert(refused == nil and #assert(Runs.arms(db, "r1")) == 1)
  local other_model, model_why = Runs.begin(db, { id = "r1", model = "n", reps = 1, fixture = "f" }, {})
  assert(other_model == nil and model_why:find("began with model m", 1, true) ~= nil, tostring(model_why))
  local other_drop, _ = Runs.begin(db, round, { { name = "a", sha = "s1", path = "/c", drop = "Host.sed" } })
  assert(other_drop == nil)
  assert(Runs.stopped(db, "r1") == nil)
  assert(Runs.finish(db, "r1", "out of money"))
  assert(Runs.stopped(db, "r1") == "out of money")
  -- An arm that begins does not clear it: the call that starts the arms does, once.
  assert(Runs.begin(db, round, { { name = "a", sha = "s1", path = "/c" } }))
  assert(Runs.stopped(db, "r1") == "out of money")
  assert(Runs.reopen(db, "r1"))
  assert(Runs.stopped(db, "r1") == nil)
end

local function test_an_earlier_round_is_found_by_tool_with_its_causes_and_the_newest_other_round_is_the_default()
  local db = open()
  local arm: Runs.Arm = { name = "a", sha = "s1", path = "/c" }
  assert(Runs.begin(db, { id = "old", model = "m", reps = 1, fixture = "f" }, { arm }))
  assert(Runs.put(db, "old", arm, "m", result("a", "t", 1, "pass", 2)))
  assert(Runs.put(db, "old", arm, "m", result("a", "u", 1, "fail", 1)))
  assert(Runs.begin(db, { id = "new", model = "m", reps = 1, fixture = "f" }, { arm }))
  -- A round with no runs is not one to set a report against.
  assert(Runs.latest(db, "new") == "old" and Runs.latest(db, "old") == nil)
  local earlier = assert(Runs.earlier(db, "old"))
  local a = assert(earlier["a"])
  assert(a.refused == 3 and a.runs == 2 and a.causes["lang: x"] == 3 and a.layers["lang"] == 3)
end

local function test_a_round_goes_on_only_with_its_fixture_its_agents_md_and_its_seed()
  local db = open()
  local round: Runs.Round = { id = "r1", model = "m", reps = 1, fixture = "/f" }
  assert(Runs.begin(db, round, {}))
  local other, why = Runs.begin(db, { id = "r1", model = "m", reps = 1, fixture = "/g" }, {})
  assert(other == nil and why:find("began with --fixture /f, and is now asked for /g", 1, true) ~= nil, tostring(why))
  local bare, bare_why = Runs.begin(db, { id = "r1", model = "m", reps = 1, fixture = "/f", without_agents_md = true }, {})
  assert(bare == nil and bare_why:find("began with AGENTS.md, and is now asked with --no-agents-md", 1, true) ~= nil,
    tostring(bare_why))
  local seeded, seeded_why = Runs.begin(db, { id = "r1", model = "m", reps = 1, fixture = "/f", seed = 2 }, {})
  assert(seeded == nil and seeded_why:find("began with --seed 0, and is now asked for 2", 1, true) ~= nil,
    tostring(seeded_why))
  assert(Runs.begin(db, round, {}))
end

local function test_a_database_that_cannot_say_is_an_error_and_not_a_run_to_make()
  local db = open()
  local arm: Runs.Arm = { name = "a", sha = "s1", path = "/c" }
  assert(Runs.begin(db, { id = "r1", model = "m", reps = 1, fixture = "f" }, { arm }))
  local none, nothing = Runs.known(db, "r1", "a", "t", 1)
  assert(none == true and nothing == nil)
  local a_said, a_sha = Runs.noted(db, "r1", "a")
  local b_said, b_sha = Runs.noted(db, "r1", "b")
  assert(a_said and a_sha == "s1" and b_said and b_sha == nil)
  assert(db:exec("DROP VIEW causes; DROP TABLE runs"))
  local said, why = Runs.known(db, "r1", "a", "t", 1)
  assert(not said and why:find("no such table", 1, true) ~= nil, tostring(why))
end

--- The statements that made the tables `rounds` and `arms` in `db`.
local function shared_sql(db: Sqlite.Handle): string
  local rows = assert(db:rows("SELECT group_concat(sql, ';') FROM (SELECT sql FROM sqlite_master " ..
      "WHERE name IN ('rounds', 'arms') ORDER BY name)"))
  return rows[1]!:text(1)
end

local function test_the_rounds_and_arms_are_the_shared_tables_and_an_earlier_round_gives_its_binaries()
  local db = open()
  -- eval/ cannot require internal/build/, the tool's: the tables it makes are held to internal.build.results's here.
  local bench = assert(results.open(":memory:"))
  assert(shared_sql(db) == shared_sql(bench), shared_sql(db))
  assert(bench:close())
  local arm: Runs.Arm = { name = "a", sha = "s1", path = "/c", effort = "low", commands = true }
  assert(Runs.begin(db, { id = "r1", model = "m", reps = 1, fixture = "f" }, { arm }))
  local shared = assert(db:rows("SELECT group_concat(name, ',') FROM pragma_table_info('arms')"))
  assert(shared[1]!:text(1) == "round,name,binary,path", shared[1]!:text(1))
  local extra = assert(db:rows("SELECT effort, commands FROM eval_arms WHERE round = 'r1' AND name = 'a'"))
  assert(extra[1]!:text(1) == "low" and extra[1]!:integer(2) == 1)
  assert(Runs.put(db, "r1", arm, "m", result("a", "t", 1, "pass", 1)))
  assert(assert(assert(Runs.earlier(db, "r1"))["a"]).sha == "s1")
end

local function test_a_database_of_the_old_tables_is_brought_to_the_new(tmp: string)
  local path = tmp .. "/runs.db"
  local old = assert(Sqlite.open(path, { writable = true }))
  assert(old:exec([[
CREATE TABLE rounds (id TEXT PRIMARY KEY, started_ns INTEGER NOT NULL, finished_ns INTEGER, stopped TEXT);
CREATE TABLE eval_rounds (round TEXT PRIMARY KEY, model TEXT NOT NULL, reps INTEGER NOT NULL, fixture TEXT NOT NULL);
CREATE TABLE arms (round TEXT NOT NULL, name TEXT NOT NULL, binary TEXT NOT NULL, path TEXT NOT NULL, effort TEXT,
  drop_bullets TEXT, commands INTEGER, PRIMARY KEY (round, name));
INSERT INTO rounds VALUES ('r1', 1, NULL, NULL);
INSERT INTO eval_rounds VALUES ('r1', 'm', 1, 'f');
INSERT INTO arms VALUES ('r1', 'a', 's1', '/c', 'low', 'Host.sed', 0);
]]))
  assert(old:close())
  local db = assert(Runs.open(path))
  -- The round goes on with the fields its arm was noted with, and with what it says of AGENTS.md now.
  local round: Runs.Round = { id = "r1", model = "m", reps = 1, fixture = "f", without_agents_md = true }
  assert(Runs.begin(db, round, { { name = "a", sha = "s1", path = "/c", effort = "low", drop = "Host.sed" } }))
  local refused, _ = Runs.begin(db, round, { { name = "a", sha = "s1", path = "/c" } })
  assert(refused == nil)
  -- A round of runs from before --seed was kept cannot go on: its template tasks ran on their old targets.
  assert(Runs.put(db, "r1", { name = "a", sha = "s1", path = "/c" }, "m", result("a", "t", 1, "pass", 0)))
  assert(db:exec("UPDATE eval_rounds SET seed = NULL"))
  local legacy, legacy_why = Runs.begin(db, round, {})
  assert(legacy == nil and legacy_why:find("began before --seed was kept", 1, true) ~= nil, tostring(legacy_why))
  assert(db:exec("UPDATE eval_rounds SET seed = 0"))
  local kept, _ = Runs.begin(db, { id = "r1", model = "m", reps = 1, fixture = "f" }, {})
  assert(kept == nil)
  local shape = assert(db:rows("SELECT group_concat(name, ',') FROM pragma_table_info('arms')"))
  assert(shape[1]!:text(1) == "round,name,binary,path", shape[1]!:text(1))
  assert(db:close())
  -- Opened again, there is nothing to bring over.
  assert(assert(Runs.open(path)):close())
end
