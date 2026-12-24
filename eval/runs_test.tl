--- [`runs.tl`]: the database of rounds, in memory (in a file for `--against`): a round and its arms, a run put and
--- found again, a round that goes on, an arm whose binary changed, a fixture or AGENTS.md that changed, a database
--- that cannot say, and what an earlier round says.
local Fs = require("cosmic.fs")
local Runs = require("eval.runs")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")

Test.policy{}

local function spent(refused: integer): Runs.Spent
  return { requests = 3, input = 10, output = 20, cache_read = 30, cache_write = 40, cost = 0.5, seconds = 2.5,
    tools = 4, runs = 3, refused = refused, codes = { field_unknown = refused }, causes = { ["lang: x"] = refused },
    layers = { lang = refused }, guesses = { ["Json.nope (field_unknown)"] = 1 }, resends = 1, sorts = 0,
    helpers = { sed = 2 }, printed = { files = 7 }, first_read = 5, start = 80, subagents = 0.125, compactions = 3 }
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
  assert(s.layers["lang"] == 2 and s.first_read == 5 and s.start == 80 and s.subagents == 0.125 and s.compactions == 3 and s.resends == 1)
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

local function test_an_earlier_round_is_found_by_tool_with_its_causes_and_the_newest_other_round_is_the_default(tmp: string)
  local path = tmp .. "/runs.db"
  local db = assert(Runs.open(path))
  local arm: Runs.Arm = { name = "a", sha = "s1", path = "/c" }
  assert(Runs.begin(db, { id = "old", model = "m", reps = 1, fixture = "f" }, { arm }))
  assert(Runs.put(db, "old", arm, "m", result("a", "t", 1, "pass", 2)))
  assert(Runs.put(db, "old", arm, "m", result("a", "u", 1, "fail", 1)))
  assert(Runs.begin(db, { id = "new", model = "m", reps = 1, fixture = "f" }, { arm }))
  assert(db:close())
  local earlier = assert(Runs.against(path, nil, "new"))
  local a = assert(earlier["a"])
  assert(a.refused == 3 and a.runs == 2 and a.causes["lang: x"] == 3 and a.layers["lang"] == 3)
  assert(assert(assert(Runs.against(path, "old", "old"))["a"]).refused == 3)
  -- A round with no runs is not one to set a report against.
  local none, none_why = Runs.against(path, nil, "old")
  assert(none == nil and none_why == "it holds no other round", tostring(none_why))
  local empty, empty_why = Runs.against(path, "new", "old")
  assert(empty == nil and empty_why:find("round new has no runs", 1, true) ~= nil, tostring(empty_why))
end

local function test_a_database_of_before_compactions_were_counted_is_read_and_goes_on(tmp: string)
  local path = tmp .. "/runs.db"
  local db = assert(Runs.open(path))
  assert(Runs.begin(db, { id = "r1", model = "haiku", reps = 2, fixture = "/f" }, { { name = "a", sha = "s", path = "/c" } }))
  assert(Runs.put(db, "r1", { name = "a", sha = "s", path = "/c" }, "haiku", result("a", "todos", 1, "pass", 2)))
  assert(db:exec("ALTER TABLE runs DROP COLUMN compactions"))
  assert(db:close())
  local old = assert(Sqlite.open(path))
  assert(assert(assert(Runs.results(old, "r1"))[1]).spent!.compactions == 0)
  assert(old:close())
  local again = assert(Runs.open(path))
  assert(Runs.put(again, "r1", { name = "a", sha = "s", path = "/c" }, "haiku", result("a", "todos", 2, "pass", 2)))
  local all = assert(Runs.results(again, "r1"))
  assert(all[1]!.spent!.compactions == 0 and all[2]!.spent!.compactions == 3)
  assert(again:close())
end

local function test_a_file_that_is_no_runs_database_is_refused_as_one(tmp: string)
  local json = tmp .. "/results.json"
  assert(Fs.write(json, '[{"tool":"a","task":"t","refused":3,"causes":{"lang: x":2},"layers":{"lang":2}}]\n'))
  local found, why = Runs.against(json, nil, "r1")
  assert(found == nil and why:find("not a database", 1, true) ~= nil, tostring(why))
  local named, named_why = Runs.against(json, "old", "r1")
  assert(named == nil and named_why:find("not a database", 1, true) ~= nil, tostring(named_why))
  assert(Runs.against(tmp .. "/none.db", nil, "r1") == nil)
  -- A database of something else is told from one that holds no other round.
  local other = assert(Sqlite.open(tmp .. "/other.db", { writable = true }))
  assert(other:exec("CREATE TABLE t (id INTEGER)"))
  assert(other:close())
  local no_rounds, no_rounds_why = Runs.against(tmp .. "/other.db", nil, "r1")
  assert(no_rounds == nil and no_rounds_why:find("its rounds cannot be read: ", 1, true) == 1 and
      no_rounds_why:find("no such table: rounds", 1, true) ~= nil, tostring(no_rounds_why))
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

local function test_an_earlier_round_gives_its_binaries()
  local db = open()
  local arm: Runs.Arm = { name = "a", sha = "s1", path = "/c", effort = "low", commands = true }
  assert(Runs.begin(db, { id = "r1", model = "m", reps = 1, fixture = "f" }, { arm }))
  local shared = assert(db:rows("SELECT group_concat(name, ',') FROM pragma_table_info('arms')"))
  assert(shared[1]!:text(1) == "round,name,binary,path", shared[1]!:text(1))
  local extra = assert(db:rows("SELECT effort, commands FROM eval_arms WHERE round = 'r1' AND name = 'a'"))
  assert(extra[1]!:text(1) == "low" and extra[1]!:integer(2) == 1)
  assert(Runs.put(db, "r1", arm, "m", result("a", "t", 1, "pass", 1)))
  assert(assert(assert(Runs.earlier(db, "r1"))["a"]).sha == "s1")
end
