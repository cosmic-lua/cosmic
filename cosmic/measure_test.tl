--- What a program measures of itself, and what the library tells of its own work.
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Measure = require("cosmic.measure")
local Poll = require("cosmic.poll")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local Web = require("cosmic.web")

Test.policy{ profiles = { "system" }, env = { "COSMIC_MEASURE" } }

--- The rows that `sql` gives of the measures in `path`, their columns joined by a space, a row a line.
local function rows(path: string, sql: string): string
  local db <close> = Sqlite.open(path)!
  local out: mut {string} = {}
  for _, row in ipairs(db:rows(sql)!) do
    out[#out + 1] = row:as_text(1) or ""
  end
  return table.concat(out, "\n")
end

local KINDS <const> = "SELECT kind || ' ' || name || ' ' || count || ' ' || failed FROM summary ORDER BY kind, name"

local function test_spans_and_events_are_kept(tmp: string)
  local path = tmp .. "/m.db"
  Measure.begin(path)!
  for i = 1, 3 do
    local one <close> = Measure.span("parse")
    one.failed = i == 2
  end
  do
    local _slow <close> = Measure.span("slow")
    Clock.sleep(Clock.ms(60))!
  end
  Measure.event("signed in", { first = true })
  Measure.stop()
  assert(rows(path, KINDS) == "span parse 3 1\nspan slow 1 0", rows(path, KINDS))
  assert(rows(path, "SELECT kind || ' ' || name || ' ' || (ms >= 60) || ' ' || more FROM event WHERE kind <> 'start' AND ms IS NOT NULL") == "span slow 1 {}")
  assert(rows(path, "SELECT name || more FROM event WHERE kind = 'event' AND start = (SELECT id FROM event WHERE kind = 'start')") == 'signed in{"first":true}')
end

local function test_nothing_is_measured_before_begin_and_after_stop(tmp: string)
  local path = tmp .. "/m.db"
  do
    local _early <close> = Measure.span("early")
  end
  Measure.event("early")
  Measure.begin(path)!
  Measure.stop()
  do
    local _late <close> = Measure.span("late")
  end
  Measure.event("late")
  assert(rows(path, KINDS) == "" and rows(path, "SELECT name FROM event WHERE kind <> 'start'") == "")
  -- With no path and no variable it is a call that does nothing.
  Env.set("COSMIC_MEASURE", nil)!
  Measure.begin()!
  Measure.event("still off")
  Env.set("COSMIC_MEASURE", path)!
  Measure.begin()!
  Measure.event("on")
  Measure.stop()
  Env.set("COSMIC_MEASURE", nil)!
  assert(rows(path, "SELECT name FROM event WHERE kind = 'event'") == "on")
end

local function test_the_library_tells_of_its_work(tmp: string)
  local path = tmp .. "/m.db"
  local db <close> = Sqlite.memory()!
  Measure.begin(path)!
  db:exec("CREATE TABLE t (n INTEGER UNIQUE)")!
  db:run("INSERT INTO t VALUES (?1)", { 4242 })!
  assert(db:run("INSERT INTO t VALUES (?1)", { 4242 }) == nil)
  db:transact(function(): (true) | (nil, Failure) return true end)!
  local get <close> = db:prepare("SELECT n FROM t WHERE n = ?1")!
  assert(get:one({ 4242 }) ~= nil)
  assert(#get:rows({ 1 })! == 0)
  get:run({ 1 })!
  local each <close> = db:query("SELECT 1 FROM t")!
  for _ in each:each() do
  end
  local again <close> = get:query({ 4242 })!
  for _ in again:each() do
  end
  assert(#db:map("SELECT 2 FROM t", nil, function(row: Sqlite.Row): integer
    return row:integer(1)
  end)! == 1)
  assert(Child.run({ "/bin/sh", "-c", "exit 3" }, { timeout_ns = Clock.seconds(20) })!.code == 3)
  local app = Web.app({ routes = {
    Web.get("/items/:id", function(_: Web.Request): Web.Response return Web.text("one") end),
  } })
  local client = Web.test_client(app)
  assert(client:get("/items/4242").status == 200)
  assert(client:get("/nothing/4242").status == 404)
  local script = { "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n" }
  assert(Http.get("http://me:4242@example.com/4242", { timeout_ns = Clock.seconds(5), script = script })!.status == 404)
  Measure.stop()
  local got = rows(path, KINDS)
  assert(got == "child sh 1 1\nrequest example.com 1 1\nserve GET /items/:id 1 0\nserve no route 1 0\nsql BEGIN IMMEDIATE 1 0\nsql COMMIT 1 0\nsql INSERT INTO t VALUES (?1) 2 1\nsql SELECT 1 FROM t 1 0\n" ..
      "sql SELECT 2 FROM t 1 0\nsql SELECT n FROM t WHERE n = ?1 4 0\nsql exec 1 0", got)
  -- No value and no path is in the file.
  assert(Fs.read(path)!:find("4242", 1, true) == nil)
end

local function test_a_file_that_holds_something_else_is_left_alone(tmp: string)
  local path = tmp .. "/mine.db"
  do
    local db <close> = Sqlite.open(path, { writable = true })!
    db:exec("CREATE TABLE mine (n INTEGER)")!
  end
  local begun, why = Measure.begin(path)
  assert(begun == nil and why!.message:find("does not hold measures", 1, true) ~= nil)
  assert(rows(path, "SELECT name FROM sqlite_schema") == "mine")
  do
    -- One at the first step of its own ([`Sqlite.Handle.migrate`]), with a table of the same name.
    local db <close> = Sqlite.open(tmp .. "/app.db", { writable = true })!
    db:migrate({ "CREATE TABLE event (id INTEGER PRIMARY KEY)" })!
  end
  assert(Measure.begin(tmp .. "/app.db") == nil)
  assert(Measure.begin(tmp .. "/no/such/dir/m.db") == nil)
  Measure.event("off")
end

local function test_runs_share_a_file(tmp: string)
  local path = tmp .. "/m.db"
  Measure.begin(path)!
  Measure.event("one")
  -- It goes on as another start.
  Measure.begin(path)!
  Measure.event("two")
  Measure.stop()
  assert(rows(path, "SELECT start || ' ' || name FROM event WHERE kind = 'event' ORDER BY id") == "1 one\n3 two")
end

--- Another process may hold the file: the program goes on at once, its tasks are measured all the while, and nothing is lost.
local function test_a_file_that_is_in_use_stops_nothing(tmp: string)
  local path = tmp .. "/m.db"
  Measure.begin(path)!
  local other <close> = Sqlite.open(path, { writable = true })!
  other:exec("BEGIN IMMEDIATE")!
  local began = Clock.monotonic_ns()
  Poll.run(function()
    for _ = 1, 2 do
      Poll.spawn(function()
        for _ = 1, 3 do
          Clock.sleep(Clock.ms(600))!
          local _ <close> = Measure.span("tick")
        end
      end)
    end
  end)
  assert(Clock.monotonic_ns() - began < Clock.seconds(4))
  other:exec("COMMIT")!
  Measure.stop()
  assert(rows(path, "SELECT count FROM summary WHERE name = 'tick'") == "6", rows(path, KINDS))
end

local function test_what_cannot_be_kept_takes_nothing_with_it(tmp: string)
  local path = tmp .. "/m.db"
  Measure.begin(path)!
  Measure.event("bad", { n = 0 / 0 })
  Measure.event("bytes \xff")
  Measure.event("long", { text = ("x"):rep(5000) })
  Measure.event(("\u{e9}"):rep(150))
  for i = 1, 1200 do
    local _ <close> = Measure.span("n" .. tostring(i))
  end
  Measure.stop()
  assert(rows(path, "SELECT name || more FROM event WHERE kind = 'event' ORDER BY id") == "bad{}\nother{}\nlong{}\n" .. ("\u{e9}"):rep(100) .. "{}")
  assert(rows(path, "SELECT sum(count) FROM summary") == "1200")
  assert(rows(path, "SELECT count FROM summary WHERE name = 'other'") == "203", rows(path, "SELECT count FROM summary WHERE name = 'other'"))
end

--- What the first file could not take is dropped with it, and the second is written as ever.
local function test_a_file_that_stays_in_use_does_not_harm_the_next(tmp: string)
  local one, two = tmp .. "/one.db", tmp .. "/two.db"
  Measure.begin(one)!
  local other <close> = Sqlite.open(one, { writable = true })!
  other:exec("BEGIN IMMEDIATE")!
  Measure.event("lost")
  Measure.begin(two)!
  collectgarbage()
  collectgarbage()
  Measure.event("kept")
  Measure.stop()
  assert(rows(two, "SELECT name FROM event WHERE kind = 'event'") == "kept")
end
