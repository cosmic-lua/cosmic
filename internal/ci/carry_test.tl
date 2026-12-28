--- [`Carry`]'s steps against a fake API and a recorded step.
local Carry = require("internal.ci.carry")
local Fs = require("cosmic.fs")
local GithubApi = require("internal.ci.github_api")
local GithubApiFake = require("internal.ci.github_api_fake")
local Sqlite = require("cosmic.sqlite")
local StepFake = require("internal.ci.step_fake")

local SHA <const> = ("ab12"):rep(10)
local ENV <const>: {string:string} = { GITHUB_SHA = SHA, GITHUB_REPOSITORY = "o/r" }
local LISTING <const> = "repos/o/r/actions/workflows/ci.yml/runs?head_sha=" .. SHA .. "&event=push&status=success&per_page=100"

--- A run as GitHub lists it: a green train's of SHA, but for what `other` replaces.
local function run_of(id: integer, other?: {string:string}): string
  local said = other or {}
  return ('{"id":%d,"event":"%s","head_branch":"%s","head_sha":"%s","conclusion":"%s","head_repository":{"full_name":"%s"}}'):format(
    id, said["event"] or "push", said["branch"] or "train/run-1-1", said["sha"] or SHA, said["conclusion"] or "success",
    said["home"] or "o/r")
end

--- What `find` outputs where GitHub lists `runs`, or answers `body`.
local function found(runs: {string}, body?: string): string
  local fake = GithubApiFake.new(function(_method: string, path: string): GithubApi.Reply?
    if path == LISTING then
      return GithubApiFake.reply(body or ('{"workflow_runs":[' .. table.concat(runs, ",") .. "]}"))
    end
    return nil
  end)
  local step = StepFake.new()
  assert(Carry.find(ENV, step.step, fake.client) == 0)
  assert(#fake.calls == 1 and #step.printed == 1)
  return StepFake.text(step.outputs)
end

--- Only a green run of a train's push, in this repository, of this very commit is taken; the newest where there are more.
local function test_find_takes_a_green_trains_run_of_the_commit()
  assert(found({ run_of(7) }) == "run=7\n")
  assert(found({ run_of(9), run_of(7) }) == "run=9\n")
  local others: {{string:string}} = {
    { branch = "main" }, { branch = "find/1-1" }, { branch = "a/train/1" }, { event = "workflow_dispatch" },
    { conclusion = "failure" }, { sha = ("cd34"):rep(10) }, { home = "fork/r" },
  }
  for _, other in ipairs(others) do
    assert(found({ run_of(3, other) }) == "")
    assert(found({ run_of(3, other), run_of(7) }) == "run=7\n")
  end
end

--- A lookup that finds nothing, or fails, names no run and fails no job.
local function test_a_lookup_that_fails_names_no_run()
  assert(found({}) == "")
  assert(found({}, "not json") == "")
  assert(found({}, "{}") == "")
  local refused = GithubApiFake.new(function(_method: string, _path: string): GithubApi.Reply?
    return GithubApiFake.reply('{"message":"no"}', 503)
  end)
  for _, client in ipairs({ refused.client }) do
    local step = StepFake.new()
    assert(Carry.find(ENV, step.step, client) == 0 and #step.outputs == 0)
    assert(assert(step.printed[1]):find("main takes nothing", 1, true) ~= nil)
  end
  local step = StepFake.new()
  assert(Carry.find(ENV, step.step, nil, "no token") == 0 and #step.outputs == 0)
  assert(step.printed[1] == "carry-find: no token; main takes nothing")
end

--- Each cache is named only as its own kind, of the job's own leg, and as the commit's: a name is a whole line, so no text
--- of the file writes another output.
local function test_names_are_only_the_legs_own_caches_of_the_commit()
  local verdicts, compiles = "verdicts-linux-x86_64-f265e97c-0de7cf39-25769502-" .. SHA, "compiles-linux-x86_64-0123abcd-" .. SHA
  local both = Carry.names("linux-x86_64", SHA, verdicts .. "\n" .. compiles .. "\nshard 1/2\n")
  assert(both["verdicts"] == verdicts and both["compiles"] == compiles)
  local one = Carry.names("linux-x86_64", SHA, compiles .. "\n")
  assert(one["verdicts"] == nil and one["compiles"] == compiles)
  for _, text in ipairs({ "", "verdicts-linux-aarch64-0123-" .. SHA, "verdicts-linux-x86_64-" .. SHA, "verdicts-linux-x86_64-0123",
      "verdicts-linux-x86_64-0123-" .. ("cd34"):rep(10), "verdicts-linux-x86_64-01 23-" .. SHA, "checks-linux-x86_64-0123-" .. SHA,
      "x" .. verdicts, verdicts .. " x", "run=7" }) do
    assert(next(Carry.names("linux-x86_64", SHA, text .. "\n")) == nil, text)
  end
end

--- What a job that ran the share `shard` left in `dir`: a row for each of `keys` in each cache, its value the key and `value`.
local function leave(dir: string, shard: string, keys: {string}, value: string)
  for cache, file in pairs({ ["verdicts"] = "verdicts.db", ["build-cache"] = "compiles.db" }) do
    assert(Fs.mkdirs(dir .. "/" .. cache))
    local db = assert(Sqlite.open(dir .. "/" .. cache .. "/" .. file, { writable = true, create = true }))
    assert(db:exec("PRAGMA journal_mode = WAL"))
    assert(db:exec("CREATE TABLE kept_v1 (key TEXT PRIMARY KEY, value TEXT NOT NULL)"))
    assert(db:exec("CREATE INDEX kept_v1_by_value ON kept_v1 (value)"))
    for _, key in ipairs(keys) do
      assert(db:run("INSERT INTO kept_v1 VALUES (?1, ?2)", { { text = key }, { text = key .. value } }))
    end
    assert(db:close())
  end
  assert(Fs.write(dir .. "/carry-keys", "verdicts-a-01-" .. SHA .. "\ncompiles-a-02-" .. SHA .. "\n" .. shard .. "\n"))
end

--- The rows of the cache at `path`, as one line.
local function kept(path: string): string
  local db = assert(Sqlite.open(path))
  local out: mut {string} = {}
  for _, row in ipairs(assert(db:rows("SELECT value FROM kept_v1 ORDER BY key"))) do
    out[#out + 1] = row:text(1)
  end
  assert(db:close())
  return table.concat(out, " ")
end

--- The halves of a suite are joined: each cache holds the rows of both, the first half's where both hold a key.
local function test_join_holds_the_rows_of_both_halves()
  local dir = assert(Fs.mkdtemp("cosmic-carry-test-"))
  leave(dir .. "/carry-a-1of2", "shard 1/2", { "x", "y" }, "1")
  leave(dir .. "/carry-a-2of2", "shard 2/2", { "y", "z" }, "2")
  local joined, why = Carry.join("a", SHA, dir)
  assert(joined ~= nil and joined.dir == dir .. "/carry-a-1of2", why)
  assert(joined.names["verdicts"] == "verdicts-a-01-" .. SHA and joined.names["compiles"] == "compiles-a-02-" .. SHA)
  for _, file in ipairs({ "verdicts/verdicts.db", "build-cache/compiles.db" }) do
    assert(kept(joined!.dir .. "/" .. file) == "x1 y1 z2", kept(joined!.dir .. "/" .. file))
  end
end

--- A whole suite's one artifact is taken from its own directory, or from the one it was downloaded to.
local function test_join_takes_a_whole_suite_as_it_is()
  local dir = assert(Fs.mkdtemp("cosmic-carry-test-"))
  leave(dir .. "/carry-a", "shard ", { "x" }, "1")
  assert(assert(Carry.join("a", SHA, dir)).dir == dir .. "/carry-a")
  assert(assert(Carry.join("a", SHA, dir .. "/carry-a")).dir == dir .. "/carry-a")
end

--- A share that is missing or twice, a file that names none, and caches of two shapes are no whole set.
local function test_join_takes_no_part_of_a_suite()
  local dir = assert(Fs.mkdtemp("cosmic-carry-test-"))
  local function refused(says: string)
    local joined, why = Carry.join("a", SHA, dir)
    assert(joined == nil and why:find(says, 1, true) ~= nil, why)
  end
  refused("left no shares")
  leave(dir .. "/1", "shard 1/2", { "x" }, "1")
  refused("1 of 2 shares")
  assert(Fs.mkdirs(dir .. "/2"))
  assert(Fs.write(dir .. "/2/carry-keys", "verdicts\ncompiles\nshard 1/2\n"))
  refused("conflicts with the other shares")
  assert(Fs.write(dir .. "/2/carry-keys", "verdicts\ncompiles\n"))
  refused("names no share")
  assert(Fs.write(dir .. "/2/carry-keys", "verdicts\ncompiles\nshard 2/2\n"))
  refused("/2/verdicts")
  leave(dir .. "/3", "shard 2/2", { "z" }, "2")
  assert(Fs.remove(dir .. "/2/carry-keys"))
  local db = assert(Sqlite.open(dir .. "/3/verdicts/verdicts.db", { writable = true }))
  assert(db:exec("ALTER TABLE kept_v1 ADD COLUMN more TEXT"))
  assert(db:close())
  refused("a different shape")
end

--- A cache only the second half holds is taken with its indexes.
local function test_join_takes_a_cache_one_half_lacks()
  local dir = assert(Fs.mkdtemp("cosmic-carry-test-"))
  leave(dir .. "/1", "shard 1/2", { "x" }, "1")
  leave(dir .. "/2", "shard 2/2", { "y" }, "2")
  local file = dir .. "/1/verdicts/verdicts.db"
  assert(Fs.remove(file))
  assert(Carry.join("a", SHA, dir))
  assert(kept(file) == "y2", kept(file))
  local db = assert(Sqlite.open(file))
  assert(#assert(db:rows("SELECT 1 FROM sqlite_schema WHERE name = 'kept_v1_by_value'")) == 1, "the index is lost")
  assert(db:close())
end

--- The step outputs where the joined caches are and their names, refuses words it does not take, and fails, with no
--- output, where the train's job left none.
local function test_the_step_names_the_joined_caches()
  local dir = assert(Fs.mkdtemp("cosmic-carry-test-"))
  leave(dir .. "/1", "shard 1/2", { "x" }, "1")
  leave(dir .. "/2", "shard 2/2", { "y" }, "2")
  local joined = StepFake.new()
  assert(Carry.join_step({ "a", SHA, dir }, joined.step) == 0)
  assert(StepFake.text(joined.outputs) == "dir=" .. dir .. "/1\nverdicts=verdicts-a-01-" .. SHA .. "\ncompiles=compiles-a-02-" .. SHA .. "\n",
    StepFake.text(joined.outputs))
  local step = StepFake.new()
  assert(Carry.join_step({ "a", SHA }, step.step) == 2)
  assert(Carry.join_step({}, step.step) == 2)
  assert(Carry.join_step({ "a", SHA, "/no/such" }, step.step) == 1)
  assert(#step.outputs == 0)
end
