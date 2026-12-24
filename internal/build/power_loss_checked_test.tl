--- What is left of a SQLite database after a loss of power at any moment, on a disk that may also be full or broken
--- ([`internal.build.disk_fixture`]): it opens, it is whole, each transaction is there in full or not at all, and
--- those that were to be kept are there. `FUZZ_SEED` and `FUZZ_ITERS` pick the moments (cosmic/fuzz.tl).

local Disk = require("internal.build.disk_fixture")
local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Fuzz = require("cosmic.fuzz")
local Rand = require("cosmic.rand")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local testing = require("internal.cosmic.testing")

Test.policy{ requires = { "checked" } }

--- An attached database is kept once its pragma is set, as [`Sqlite.Synchronous`] says, and may lose a commit before.
local function test_an_attached_database_is_kept_once_asked(tmp: string)
  for w, asked in ipairs({ false, true }) do
    local live = ("%s/attached%d"):format(tmp, w)
    assert(Fs.mkdirs(live))
    local disk <close> = Disk.record(live)
    local db <close> = assert(Sqlite.open(live .. "/main.db", { writable = true }))
    assert(db:exec(("ATTACH '%s/other.db' AS other"):format(live)))
    if asked then assert(db:exec("PRAGMA other.synchronous = EXTRA")) end
    assert(db:exec("CREATE TABLE other.t (id INTEGER PRIMARY KEY) STRICT"))
    local rng = Rand.new(7)
    local undone = 0
    for i = 1, 60 do
      local left = ("%s/other%d.%d"):format(tmp, w, i)
      disk:after_power_loss(left, disk:count(), {
        int = function(_self: Fuzz.Source, min: integer, max: integer): integer
          return rng:int(min, max)
        end,
      })
      local after <close> = assert(Sqlite.open(left .. "/other.db", { writable = true, create = false }))
      if after:rows("SELECT * FROM t") == nil then undone = undone + 1 end
    end
    assert((undone == 0) == asked, ("asked %s: undone %d times in 60"):format(tostring(asked), undone))
  end
end

--- The bytes a run draws from: 0 keeps the most.
local function gen(src: Fuzz.Source): string
  return Fuzz.bytes(src, 120)
end

--- A way to open a database, and whether each commit is to outlast a loss of power.
local record Way
  name: string
  open: Sqlite.OpenOptions
  keeps: boolean
end

local WAYS <const>: {Way} = {
  { name = "journal", open = { writable = true }, keeps = true },
  { name = "journal full", open = { writable = true, synchronous = "full" }, keeps = false },
  { name = "wal", open = { writable = true, wal = true }, keeps = true },
  { name = "wal normal", open = { writable = true, wal = true, synchronous = "normal" }, keeps = false },
}

local FAULTS <const>: {string} = { "database_write", "database_sync", "database_truncate", "database_delete" }

local runs = 0

--- Runs transactions on a database, each a row and a new total, with what goes wrong drawn from `input`.
local function run(tmp: string, input: string, way: Way, faults: boolean): boolean, string
  runs = runs + 1
  local live, left = ("%s/live%d"):format(tmp, runs), ("%s/left%d"):format(tmp, runs)
  assert(Fs.mkdirs(live))
  local draws = Disk.draws(input)
  local disk <close> = Disk.record(live)
  local count = draws:int(1, 8)
  -- Drawn first, so that the moment is drawn wherever the work ends.
  local moment = draws:int(0, 65535)
  local db = assert(Sqlite.open(live .. "/db", way.open))
  assert(db:exec("BEGIN; CREATE TABLE rows (id INTEGER PRIMARY KEY, body BLOB) STRICT; " ..
      "CREATE TABLE total (n INTEGER NOT NULL) STRICT; INSERT INTO total VALUES (0); COMMIT"))
  local kept: mut {integer} = {}
  local made = disk:count()
  local done = 0
  for _ = 1, count do
    if faults and draws:int(0, 3) == 3 then
      local _ = testing.fail_at(FAULTS[draws:int(1, #FAULTS)]!, draws:int(0, 12))
    end
    local size = draws:int(0, 9000)
    local ok, _ = db:transact(function(): (true) | (nil, Failure)
      local a, a_why = db:run("INSERT INTO rows VALUES (?1, zeroblob(?2))", { done + 1, size })
      if a == nil then return nil, a_why end
      local b, b_why = db:run("UPDATE total SET n = n + 1")
      if b == nil then return nil, b_why end
      return true
    end)
    local _ = testing.fail_at()
    if ok then
      Fuzz.label("kept")
      done = done + 1
      local at = disk:count()
      kept[#kept + 1] = at
    else
      Fuzz.label("refused")
      local rows = db:rows("SELECT n FROM total")
      -- A commit may have been made though it failed: what is there is what counts.
      if rows ~= nil then done = rows[1]!:integer(1) end
    end
    if draws:int(0, 3) == 3 then local _, _ = db:exec("PRAGMA wal_checkpoint(TRUNCATE)") end
  end
  local last = disk:count() - moment % (disk:count() - made + 1)
  disk:after_power_loss(left, last, draws)
  local _, _ = db:close()
  disk:close()
  local told = 0
  for _, at in ipairs(kept) do
    if at <= last then told = told + 1 end
  end
  local function look(): boolean, string
    local again, why = Sqlite.open(left .. "/db", { writable = true, create = false })
    if again == nil then return false, "open: " .. tostring(why) end
    local after <close> = again
    local sound, unsound = after:rows("PRAGMA integrity_check")
    if sound == nil then return false, "check: " .. tostring(unsound) end
    if sound[1]!:text(1) ~= "ok" then return false, tostring(sound[1]!:text(1)) end
    local got, trouble = after:rows("SELECT (SELECT n FROM total) AS total, (SELECT count(*) FROM rows) AS rows")
    if got == nil then return not way.keeps, "read: " .. tostring(trouble) end
    local total, rows = got[1]!:integer(1), got[1]!:integer(2)
    if total ~= rows then return false, ("a total of %d for %d rows"):format(total, rows) end

    return not way.keeps or total >= told, ("%d of %d transactions"):format(total, told)
  end
  local ok, why = look()
  assert(Fs.remove_tree(live))
  assert(Fs.remove_tree(left))
  return ok, why
end

--- A power loss just after a commit undoes it only in the ways that are not to keep it, and there it does: what the
--- properties above stand on.
local function test_a_commit_is_undone_only_where_none_is_to_be_kept(tmp: string)
  for w, way in ipairs(WAYS) do
    local live = ("%s/live%d"):format(tmp, w)
    assert(Fs.mkdirs(live))
    local disk <close> = Disk.record(live)
    local db <close> = assert(Sqlite.open(live .. "/db", way.open))
    assert(db:exec("CREATE TABLE t (id INTEGER PRIMARY KEY) STRICT"))
    local rng = Rand.new(7)
    local undone = 0
    for i = 1, 60 do
      local left = ("%s/left%d.%d"):format(tmp, w, i)
      disk:after_power_loss(left, disk:count(), {
        int = function(_self: Fuzz.Source, min: integer, max: integer): integer
          return rng:int(min, max)
        end,
      })
      -- Writable, so that a journal left beside it is rolled back.
      local after <close> = assert(Sqlite.open(left .. "/db", { writable = true, create = false }))
      local rows = after:rows("SELECT * FROM t")
      if rows == nil then undone = undone + 1 end
    end
    assert((undone == 0) == way.keeps, ("%s: undone %d times in 60"):format(way.name, undone))
  end
end

local function fuzz_a_database_after_a_loss_of_power(tmp: string): Fuzz.Target
  local properties: mut {Fuzz.Property} = {}
  for _, way in ipairs(WAYS) do
    properties[#properties + 1] = {
      name = "database power loss, " .. way.name, cost = 4, gen = gen, requires = { "kept" },
      check = function(input: string): boolean, string return run(tmp, input, way, false) end,
    }
    properties[#properties + 1] = {
      name = "database on a broken disk, " .. way.name, cost = 4, gen = gen, requires = { "kept", "refused" },
      check = function(input: string): boolean, string return run(tmp, input, way, true) end,
    }
  end
  return Fuzz.targets(properties)
end
