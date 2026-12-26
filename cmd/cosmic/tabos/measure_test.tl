--- What the tab measures of itself.
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Measure = require("cmd.cosmic.tabos.measure")
local Test = require("cosmic.test")

Test.policy{}

--- The rows that `sql` gives, as JSON.
local function rows(kept: Measure.Measures, sql?: string): string
  local out: mut {Json.Value} = {}
  for i, row in ipairs(assert(kept:ask(sql)).rows) do
    out[i] = row
  end
  return assert(Json.encode(Json.array(out)))
end

--- The JSON array that `text` holds.
local function list(text: string): Json.Value
  return Json.decode_array(text)!
end

local function test_events_belong_to_the_start_before_them(tmp: string)
  local kept = Measure.at(tmp)
  assert(kept:take({}, list('[{"at":1,"kind":"start","name":"navigate","ms":400,"more":{"first":true}},{"at":2,"kind":"error","name":"app.js:1:2","more":{}}]'), list("[]")))
  -- The page is loaded again.
  local again = Measure.at(tmp)
  assert(again:take({}, list('[{"at":3,"kind":"holds","name":"page","more":{"memory":5}},{"at":4,"kind":"start","name":"reload"},{"at":5,"kind":"error","name":"app.js:3:4"}]'), list("[]")))
  assert(rows(again, "SELECT start, kind, name FROM event ORDER BY id") == '[{"kind":"start","name":"navigate","start":1},{"kind":"error","name":"app.js:1:2","start":1},' ..
      '{"kind":"holds","name":"page","start":1},{"kind":"start","name":"reload","start":4},{"kind":"error","name":"app.js:3:4","start":4}]')
  assert(rows(again, "SELECT more->>'first' AS first FROM event WHERE id = 1") == '[{"first":1}]')
end

local function test_times_are_summed(tmp: string)
  local kept = Measure.at(tmp)
  local one = '[{"kind":"ask","name":"read","count":98,"failed":1,"total":98,"most":1},{"kind":"ask","name":"read","count":2,"failed":0,"total":1100,"most":1000}]'
  assert(kept:take({ { name = "read", ms = 3, ok = false } }, list("[]"), list(one)))
  assert(kept:take({}, list("[]"), list(one)))
  assert(rows(kept, "SELECT kind, name, count, failed, printf('%g %g %g %g %g', mean, half_under, most_under, most, total) AS ms FROM summary ORDER BY total DESC") ==
      '[{"count":200,"failed":2,"kind":"ask","ms":"11.98 1 1 1000 2396","name":"read"},{"count":1,"failed":1,"kind":"node","ms":"3 3 3 3 3","name":"read"}]')
end

local function test_only_words_of_the_program_are_kept(tmp: string)
  local kept = Measure.at(tmp)
  assert(kept:take({}, list([==[[{"at":1,"kind":"program","name":"sk-ant-key","more":{"status":2,"said":"it's \"here\"","by":"person","deep":{"a":"b"}}},
    {"at":2,"kind":"program","name":"check"},{"at":3,"kind":"program","name":"taxes.tl"},{"at":4,"kind":"error","name":"no file: ü"},
    {"at":5,"kind":"program","name":"/home/tab/apps/books.tl"},{"at":6,"kind":"program","name":"https://me:key@host/x.tl"},{"at":7,"kind":"program","name":"key.txt"}]]==]), list('[{"kind":"program","name":"my-secret","count":1,"total":1,"most":1}]')))
  assert(rows(kept, "SELECT name, more FROM event ORDER BY id") == [==[[{"more":"{\"by\":\"person\",\"status\":2}","name":"other"},{"more":"{}","name":"check"},{"more":"{}","name":"taxes.tl"},{"more":"{}","name":"other"},{"more":"{}","name":"apps/books.tl"},{"more":"{}","name":"other"},{"more":"{}","name":"other"}]]==],
    rows(kept, "SELECT name, more FROM event ORDER BY id"))
  assert(rows(kept, "SELECT name FROM time") == '[{"name":"other"}]')
end

local function test_a_query_reads_this_database_alone(tmp: string)
  local kept = Measure.at(tmp)
  assert(rows(kept) == "[]")
  assert(Fs.write(tmp .. "/other.db", ""))
  for _, sql in ipairs({ "DELETE FROM event", "ATTACH '" .. tmp .. "/other.db' AS other", "VACUUM INTO '" .. tmp .. "/copy.db'", "PRAGMA user_version = 9", "nonsense" }) do
    local got, why = kept:ask(sql)
    assert(got == nil, sql .. tostring(why))
  end
  assert(kept:ask("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n) SELECT count(*) FROM n") == nil)
  local many = assert(kept:ask("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n) SELECT i FROM n"))
  assert(#many.rows == 1000 and many.more)
end

local function test_a_database_that_cannot_be_used_is_made_anew(tmp: string)
  assert(Fs.write(tmp .. "/measure.db", "no database, but long enough to be read as the first page of one"))
  local kept = Measure.at(tmp)
  assert(kept:take({}, list('[{"at":1,"kind":"start","name":"navigate"}]'), list("[]")))
  assert(rows(kept, "SELECT count(*) AS n FROM event") == '[{"n":1}]')
end

local function test_the_oldest_go(tmp: string)
  local kept = Measure.at(tmp)
  local events: mut {Json.Value} = {}
  for i = 1, 20010 do
    events[i] = { at = i, kind = "input", name = "keydown" }
  end
  assert(kept:take({}, Json.array(events), list("[]")))
  assert(rows(kept, "SELECT count(*) AS n, min(at) AS first FROM event") == '[{"first":11,"n":20000}]')
end

local function test_an_answer_has_a_size(tmp: string)
  local kept = Measure.at(tmp)
  local _, long = kept:ask("SELECT hex(zeroblob(200000000)) AS x")
  assert(long ~= nil)
  local _, wide = kept:ask("SELECT hex(zeroblob(90000)) AS a, hex(zeroblob(90000)) AS b")
  assert(wide!.message:find("too long", 1, true) ~= nil, wide!.message)
  local some = assert(kept:ask("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n) SELECT hex(zeroblob(20000)) AS x FROM n"))
  assert(#some.rows == 4 and some.more, tostring(#some.rows))
  local _, twice = kept:ask("SELECT 1 AS x, 2 AS x")
  assert(twice!.message:find("two columns", 1, true) ~= nil, twice!.message)
end

local function test_the_newest_hour_is_kept_whole(tmp: string)
  local kept = Measure.at(tmp)
  local times: mut {Json.Value} = {}
  for i = 1, 20050 do
    times[i] = { kind = "span", name = "n" .. tostring(i), count = 1, failed = 0, total = 1, most = 1 }
  end
  assert(kept:take({}, list("[]"), Json.array(times)))
  assert(rows(kept, "SELECT sum(count) AS n FROM time") == '[{"n":20050}]')
end
