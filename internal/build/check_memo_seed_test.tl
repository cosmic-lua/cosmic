--- A fresh clone's start from main's check memo ([`internal.build.check_memo_seed`]): a memo of the one table is put in
--- place with its rows stamped used now; anything else is refused and leaves no file; a host that has a memo, CI and an
--- empty URL download nothing.
local Compress = require("cosmic.compress")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Failure = require("cosmic.failure")
local Seed = require("internal.build.check_memo_seed")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")

Test.policy{}

local CREATE <const> = "CREATE TABLE check_memo_v1 (code TEXT NOT NULL, kind TEXT NOT NULL, key TEXT NOT NULL, " ..
  "value TEXT NOT NULL, used_ns INTEGER NOT NULL, PRIMARY KEY (code, kind, key)) WITHOUT ROWID"

--- The gzip of an SQLite file made by `statements`, as main's asset is.
local function packed(tmp: string, name: string, statements: {string}): string
  local path = tmp .. "/" .. name
  local db = assert(Sqlite.open(path, { writable = true }))
  for _, sql in ipairs(statements) do
    assert(db:exec(sql))
  end
  assert(db:close())
  return assert(Compress.encode("gzip", (assert(Fs.read(path)))))
end

--- The commit the ref names in these tests.
local COMMIT <const> = ("ab"):rep(20)

--- A download that answers the ref's URL as GitHub's API does, naming [`COMMIT`], writes `bytes` for any other URL, and
--- counts its calls in `calls`.
local function serving(bytes: string, calls: mut {string}): Seed.Download
  return function(url: string, path: string, _: Http.DownloadOptions): (true) | (nil, Failure)
    calls[#calls + 1] = url
    if url == Seed.REF then
      assert(Fs.write(path, '{"ref":"refs/check-memo/main","node_id":"x","object":{"sha":"' .. COMMIT ..
          '","type":"commit"}}'))
    else
      assert(Fs.write(path, bytes))
    end
    return true
  end
end

local function test_a_memo_of_the_one_table_is_put_in_place_with_its_rows_used_now(tmp: string)
  local asset = packed(tmp, "main.db", { CREATE, "INSERT INTO check_memo_v1 VALUES ('c', 'checked', 'k', 'v', 5)" })
  local path = tmp .. "/checks.db"
  local calls: mut {string} = {}
  local said = Seed.seed(path, {}, serving(asset, calls))
  assert(said ~= nil and said:find("start from main's memo", 1, true) ~= nil, tostring(said))
  assert(#calls == 2 and calls[1] == Seed.REF and calls[2] == Seed.RAW .. COMMIT .. "/checks.db.gz", table.concat(calls, " "))
  local db = assert(Sqlite.open(path))
  local rows = assert(db:rows("SELECT used_ns FROM check_memo_v1"))
  assert(#rows == 1 and rows[1]!:integer(1) > 5, "the row was not stamped used now")
  assert(db:close())
  local stat = assert(Fs.stat(path))
  assert(stat.mode & 63 == 0, "the memo is readable by others")
  assert(not (assert(Fs.status(path .. ".seed"))).exists and not (assert(Fs.status(path .. ".seed.gz"))).exists)
  -- A host that has a memo downloads none.
  assert(Seed.seed(path, {}, serving(asset, calls)) == nil and #calls == 2)
end

local function test_ci_an_empty_url_and_another_url_are_heeded(tmp: string)
  local asset = packed(tmp, "main.db", { CREATE })
  local calls: mut {string} = {}
  assert(Seed.seed(tmp .. "/a.db", { GITHUB_ACTIONS = "true" }, serving(asset, calls)) == nil)
  assert(Seed.seed(tmp .. "/b.db", { COSMIC_CHECK_MEMO_URL = "" }, serving(asset, calls)) == nil)
  assert(#calls == 0, "a download was made")
  local _ = Seed.seed(tmp .. "/c.db", { GITHUB_ACTIONS = "true", COSMIC_CHECK_MEMO_URL = "https://example.com/m.gz" },
    serving(asset, calls))
  assert(#calls == 1 and calls[1] == "https://example.com/m.gz", table.concat(calls, " "))
end

local function test_what_is_no_memo_is_refused_and_leaves_no_file(tmp: string)
  local cases: {{string}} = {
    { "a trigger", CREATE, "CREATE TRIGGER t AFTER INSERT ON check_memo_v1 BEGIN SELECT 1; END" },
    { "another table", CREATE, "CREATE TABLE other (a TEXT)" },
    { "other columns", "CREATE TABLE check_memo_v1 (code TEXT, kind TEXT)" },
  }
  for i, case in ipairs(cases) do
    local statements: mut {string} = {}
    for j = 2, #case do
      statements[#statements + 1] = case[j]!
    end
    local path = tmp .. "/" .. tostring(i) .. ".db"
    local said = Seed.seed(path, {}, serving(packed(tmp, "case" .. tostring(i) .. ".db", statements), {}))
    assert(said ~= nil and said:find("is refused", 1, true) ~= nil, case[1]! .. ": " .. tostring(said))
    assert(not (assert(Fs.status(path))).exists, case[1]! .. ": a refused memo was put in place")
    assert(not (assert(Fs.status(path .. ".seed"))).exists, case[1]! .. ": the unpacked file was left")
  end
  local path = tmp .. "/text.db"
  local said = Seed.seed(path, {}, serving("not gzip", {}))
  assert(said ~= nil and said:find("did not unpack", 1, true) ~= nil, tostring(said))
  local failed = Seed.seed(path, {}, function(_: string, _: string, _: Http.DownloadOptions): (true) | (nil, Failure)
    return nil, Failure.new("HTTP 404")
  end)
  assert(failed ~= nil and failed:find("has no commit: HTTP 404", 1, true) ~= nil, tostring(failed))
  local nameless = Seed.seed(path, {}, function(url: string, to: string, _: Http.DownloadOptions): (true) | (nil, Failure)
    assert(url == Seed.REF, url)
    assert(Fs.write(to, '{"message":"Not Found"}'))
    return true
  end)
  assert(nameless ~= nil and nameless:find("names none", 1, true) ~= nil, tostring(nameless))
  local missing = Seed.seed(path, {}, function(url: string, to: string, _: Http.DownloadOptions): (true) | (nil, Failure)
    if url ~= Seed.REF then return nil, Failure.new("HTTP 404") end
    assert(Fs.write(to, '{"object":{"sha":"' .. COMMIT .. '"}}'))
    return true
  end)
  assert(missing ~= nil and missing:find("did not download: HTTP 404", 1, true) ~= nil, tostring(missing))
  assert(not (assert(Fs.status(path))).exists)
end

--- A run that shared or seeded while this one downloaded keeps its file: the seed is dropped, and leaves nothing beside.
local function test_a_memo_put_in_place_meanwhile_is_kept(tmp: string)
  local asset = packed(tmp, "main.db", { CREATE, "INSERT INTO check_memo_v1 VALUES ('c', 'checked', 'k', 'v', 5)" })
  local path = tmp .. "/checks.db"
  local said = Seed.seed(path, { COSMIC_CHECK_MEMO_URL = "https://example.com/m.gz" },
    function(_: string, to: string, _: Http.DownloadOptions): (true) | (nil, Failure)
      assert(Fs.write(path, "another run's"))
      assert(Fs.write(to, asset))
      return true
    end)
  assert(said == nil, tostring(said))
  assert(Fs.read(path) == "another run's", "the file in place was replaced")
  local left = assert(Fs.list(tmp))
  for _, name in ipairs(left) do
    assert(name:find(".seed-", 1, true) == nil, "left beside: " .. name)
  end
end
