--- The cache `COSMIC_VERDICT_CACHE` names, read and written in this
--- process through [`internal.build.shared_verdicts`]: what it tells a run none of
--- whose lookups stood, and a verdict kept by its declared key alone.
--- internal/build/shared_verdicts_tool_test.tl holds the runs of `cosmic test`
--- that share their verdicts through it.

local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
local Number = require("cosmic.number")
local Sqlite = require("cosmic.sqlite")
local shared_verdicts = require("internal.build.shared_verdicts")

--- The text of `kept`, a row as the cache keeps it, with each module's lines as a test spells them: each line or
--- run's first by its distance added up, the runs as they are.
local function in_full(kept: string): string
  return (kept:gsub("([^\t\n]*)\t([^\n]*)\n", function(path: string, lines: string): string
    local last = 0
    local spelled = lines:gsub("(%d+)(%+?)(%d*)", function(step: string, plus: string, more: string): string
      local first = last + (math.tointeger(tonumber(step)) or 0)
      last = if more == "" then first else first + (math.tointeger(tonumber(more)) or 0) end
      return tostring(first) .. plus .. more
    end)
    return path .. "\t" .. spelled .. "\n"
  end))
end

--- A run none of whose lookups stood is told what the cache held: its
--- rows, those of the tests it looked up, and the digests every key of
--- it holds; an empty cache says nothing.
local function test_a_cache_that_answers_nothing_says_what_it_holds(tmp: string)
  local path = tmp .. "/cache/verdicts.db"
  local cache = assert(shared_verdicts.open(path))
  local empty = assert(shared_verdicts.census(cache, {}))
  assert(empty.rows == 0 and empty.of_tests == 0)
  assert(shared_verdicts.unmatched(path, 3, empty, {}) == nil, "an empty cache said something")
  local kept: mut {shared_verdicts.Kept} = {}
  for i, test in ipairs({ "a_test.tl test_a", "a_test.tl test_b", "b_test.tl test_c" }) do
    kept[#kept + 1] = { key = "k" .. tostring(i), test = test, packed = {}, elapsed_ns = 1 }
  end
  assert(shared_verdicts.settle(cache, "first", { kept = kept, used = {}, failed = {} },
    Clock.now_ns()))
  local census = assert(shared_verdicts.census(cache, { ["a_test.tl test_a"] = true,
    ["a_test.tl test_b"] = true, ["c_test.tl test_d"] = true }))
  assert(census.rows == 3 and census.of_tests == 2, tostring(census.rows) .. " " .. tostring(census.of_tests))
  local line = assert(shared_verdicts.unmatched(path, 3, census,
    { { "host", "abab" }, { "runtime", "cdcd" } }))
  assert(line:find("none of 3 tests looked up stood", 1, true), line)
  assert(line:find("holds 3 rows, 2 of them of those tests: none under the keys this run reached", 1, true), line)
  assert(line:find("host abab, runtime cdcd", 1, true), line)
  assert(shared_verdicts.unmatched(path, 0, census, {}) == nil, "no lookup, yet a line")
  local other = assert(shared_verdicts.census(cache, { ["c_test.tl test_d"] = true }))
  local unreached = assert(shared_verdicts.unmatched(path, 1, other, {}))
  assert(unreached:find("0 of them of those tests: no other run reached them", 1, true), unreached)
  shared_verdicts.close(cache)
end

--- A census names the key parts the cache's rows were kept under, the
--- most rows first: a run's own, stamped on each row it keeps, and a
--- row from before the column, which names none until a run stands on
--- it, whose key holds the same parts again.
local function test_a_census_names_the_parts_the_rows_were_kept_under(tmp: string)
  local path = tmp .. "/cache/verdicts.db"
  local cache = assert(shared_verdicts.open(path))
  assert(shared_verdicts.census_line((assert(shared_verdicts.held(cache)))) ==
      "test: census: no rows")
  shared_verdicts.close(cache)
  -- As a cache from before the column, holding one row.
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec("DROP TABLE declared_v1"))
  assert(db:exec("CREATE TABLE declared_v1 (key TEXT PRIMARY KEY, test TEXT NOT NULL, " ..
      "hits BLOB NOT NULL, elapsed_ns INTEGER NOT NULL, used_ns INTEGER NOT NULL, " ..
      "origin TEXT NOT NULL)"))
  assert(db:exec("INSERT INTO declared_v1 VALUES ('old', 'a_test.tl test_a', " ..
      "deflate(''), 1, " .. tostring(Clock.now_ns()) .. ", 'before')"))
  assert(db:close())
  cache = assert(shared_verdicts.open(path))
  assert(shared_verdicts.declared(cache, "old") ~= nil, "the earlier row went")
  local now = shared_verdicts.named({ { "runtime", "r1" }, { "harness", "e1-00000000-t60000" } })
  assert(now == "runtime r1, harness e1-00000000-t60000", now)
  local kept: mut {shared_verdicts.Kept} = {}
  for i = 1, 2 do
    kept[i] = { key = "k" .. tostring(i), test = "b_test.tl test_" .. tostring(i), packed = {}, elapsed_ns = 1 }
  end
  assert(shared_verdicts.settle(cache, "first", { parts = now, kept = kept, used = {},
    failed = {} }, Clock.now_ns()))
  assert(shared_verdicts.census_line((assert(shared_verdicts.held(cache)))) ==
      "test: census: 2 rows under runtime r1, harness e1-00000000-t60000; 1 row under no parts named")
  -- Stood on, the earlier row is stamped; a named one keeps its parts.
  assert(shared_verdicts.settle(cache, "second", { parts = "runtime r2, harness e2-00000000-t60000",
    kept = {}, used = { "old", "k1" }, failed = {} }, Clock.now_ns()))
  local held = assert(shared_verdicts.held(cache))
  assert(#held == 2)
  local newest = Array.at(held, 1)
  assert(newest.rows == 2 and newest.parts == now, newest.parts)
  local older = Array.at(held, 2)
  assert(older.rows == 1 and older.parts == "runtime r2, harness e2-00000000-t60000", older.parts)
  shared_verdicts.close(cache)
end

--- The verdicts one run keeps come back with the hits they were kept with, where they share a module's line, differ
--- in one, or hit nothing.
local function test_the_verdicts_of_one_run_keep_their_own_hits(tmp: string)
  local cache = assert(shared_verdicts.open(tmp .. "/cache/verdicts.db"))
  local shared_line = "suite/lib.tl 0123456789abcdef\t3,4,5,9,200\n"
  local hits: {string} = {
    shared_line .. "suite/a_test.tl -\t1,2,5\n",
    shared_line .. "suite/b_test.tl -\t1,2,6\n",
    "",
    "suite/lib.tl 0123456789abcdef\t3,4,5,9,201\n" .. shared_line,
    "suite/a_test.tl -\t1,2,5\n",
  }
  local kept: mut {shared_verdicts.Kept} = {}
  for at, text in ipairs(hits) do
    kept[at] = { key = "k" .. tostring(at), test = "suite/t_test.tl test_" .. tostring(at), packed = { shared_verdicts.packed_line(text) },
      elapsed_ns = at }
  end
  assert(shared_verdicts.settle(cache, "first", { kept = kept, used = {}, failed = {} }, Clock.now_ns()))
  for at, text in ipairs(hits) do
    local found = assert(shared_verdicts.declared(cache, "k" .. tostring(at)))
    local back = in_full(found.kept)
    assert(back == text, "verdict " .. tostring(at) .. " came back with " .. back)
  end
  shared_verdicts.close(cache)
end

--- A verdict is kept by its declared key alone (internal/build/declared_key.tl),
--- with no reads to check it by: found under that key, freshened by a
--- run that relies on it, and taken out by one that fails under it. A
--- cache of an earlier format gains the declared_v1 and stores_v1
--- tables, and its own tables are left as they were.
local function test_a_verdict_is_kept_by_its_key_alone(tmp: string)
  local path = tmp .. "/cache/verdicts.db"
  local cache = assert(shared_verdicts.open(path))
  shared_verdicts.close(cache)
  -- As a cache of an earlier format: its table, and no declared_v1.
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec("DROP TABLE declared_v1"))
  assert(db:exec("CREATE TABLE verdicts_v4 (key TEXT PRIMARY KEY)"))
  assert(db:close())
  cache = assert(shared_verdicts.open(path))
  local tables = assert(cache.db:rows(
    "SELECT name FROM sqlite_schema WHERE type = 'table' ORDER BY name"))
  local names: mut {string} = {}
  for _, row in ipairs(tables) do
    names[#names + 1] = row:text(1)
  end
  assert(table.concat(names, " ") == "declared_v1 observed_v1 stores_v1 verdicts_v4",
    "an earlier format's table was dropped: " .. table.concat(names, " "))
  assert(shared_verdicts.declared(cache, "declared") == nil)
  assert(shared_verdicts.settle(cache, "first", { kept = { {
    key = "declared", test = "suite/t_test.tl test_t", packed = { "suite/t_test.tl\t1,1,3\n" },
    elapsed_ns = 7 } }, used = {}, failed = {} }, Clock.now_ns()))
  local found = assert(shared_verdicts.declared(cache, "declared"))
  local hits = in_full(found.kept)
  assert(found.elapsed_ns == 7 and hits == "suite/t_test.tl\t1,2,5\n", hits)
  -- Relied on long after it was written, it stays; unrelied, it goes.
  local later = Clock.now_ns() + 29 * 24 * 3600 * 1000000000
  assert(shared_verdicts.settle(cache, "second", { kept = {}, used = { "declared" },
    failed = {} }, later))
  assert(shared_verdicts.declared(cache, "declared") ~= nil, "a verdict relied on went")
  assert(shared_verdicts.settle(cache, "second", { kept = {}, used = {}, failed = {} },
    later + 31 * 24 * 3600 * 1000000000))
  assert(shared_verdicts.declared(cache, "declared") == nil, "an unrelied verdict stayed")
  assert(shared_verdicts.settle(cache, "first", { kept = { { key = "declared",
    test = "suite/t_test.tl test_t", packed = {}, elapsed_ns = 1 } }, used = {}, failed = {} },
    Clock.now_ns()))
  assert(shared_verdicts.settle(cache, "second", { kept = {}, used = {},
    failed = { "declared" } }, Clock.now_ns()))
  assert(shared_verdicts.declared(cache, "declared") == nil, "a failure kept it")
  shared_verdicts.close(cache)
end

--- What a test read of the program's modules is kept by its `rest_key`, with the verdict it passed under: stamped
--- whenever that verdict is relied on, so the two go together, replaced by a later pass, and gone once a run says its
--- reads are not known. A file with no observed_v1, as an earlier binary made it, gains it.
local function test_what_a_test_read_is_kept_with_its_verdict(tmp: string)
  local path = tmp .. "/cache/verdicts.db"
  local cache = assert(shared_verdicts.open(path))
  shared_verdicts.close(cache)
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec("DROP TABLE observed_v1"))
  assert(db:close())
  cache = assert(shared_verdicts.open(path))
  assert(shared_verdicts.read_of(cache, "rest") == nil)
  local now, day = Clock.now_ns(), 24 * 3600 * 1000000000
  assert(shared_verdicts.settle(cache, "first", {
    kept = { { key = "whole", test = "a_test.tl test_a", packed = {}, elapsed_ns = 1 } }, used = {}, failed = {},
    reads = { { rest_key = "rest", names = "cosmic.a\ncosmic.b", digest = "d1", verdict = "whole" } } }, now))
  local read = assert(shared_verdicts.read_of(cache, "rest"))
  assert(read.names == "cosmic.a\ncosmic.b" and read.digest == "d1" and read.verdict == "whole" and
      read.rest_key == "rest")
  assert(shared_verdicts.settle(cache, "second", { kept = {}, used = { "whole" }, failed = {} }, now + 29 * day))
  assert(shared_verdicts.settle(cache, "third", { kept = {}, used = {}, failed = {} }, now + 58 * day))
  assert(shared_verdicts.read_of(cache, "rest") ~= nil, "what a verdict relied on was reached with went")
  assert(shared_verdicts.settle(cache, "fourth", { kept = {}, used = {}, failed = {},
    reads = { { rest_key = "rest", names = "", digest = "d2", verdict = "later" } } }, now + 58 * day))
  assert(assert(shared_verdicts.read_of(cache, "rest")).digest == "d2", "a later pass did not replace it")
  assert(shared_verdicts.settle(cache, "fifth", { kept = {}, used = {}, failed = {}, unread = { "rest" } },
    now + 58 * day))
  assert(shared_verdicts.read_of(cache, "rest") == nil, "reads that are not known were kept")
  shared_verdicts.close(cache)
end

--- What a cache could not take names the statement that failed and SQLite's extended code: the words alone, as "disk I/O
--- error", say neither.
local function test_a_cache_that_cannot_be_written_says_which_statement_and_why(tmp: string)
  local path = tmp .. "/cache/verdicts.db"
  local cache = assert(shared_verdicts.open(path))
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec("CREATE TRIGGER refuse BEFORE INSERT ON declared_v1 BEGIN SELECT RAISE(ABORT, 'no room'); END"))
  assert(db:close())
  local settled, why = shared_verdicts.settle(cache, "first", {
    kept = { { key = "k", test = "a_test.tl test_a", packed = {}, elapsed_ns = 1 } }, used = {}, failed = {} }, Clock.now_ns())
  -- 1811 is SQLITE_CONSTRAINT_TRIGGER; its primary code, 19, is any constraint's.
  assert(not settled and why:find("^keep a verdict: .*no room.* %(SQLite 1811%)$") ~= nil, why)
  shared_verdicts.close(cache)
end

--- The digest of a closure store's bytes is kept by its address: found
--- once a run kept it, freshened by a run that relies on it, and gone
--- once no run has for thirty days. A file whose declared_v1 table has
--- its `parts` but no stores_v1, as an earlier binary made it, gains it.
local function test_a_store_digest_is_kept_by_its_address(tmp: string)
  local path = tmp .. "/cache/verdicts.db"
  local cache = assert(shared_verdicts.open(path))
  shared_verdicts.close(cache)
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec("DROP TABLE stores_v1"))
  assert(db:close())
  cache = assert(shared_verdicts.open(path))
  assert(shared_verdicts.store_digest(cache, "address") == nil)
  local now = Clock.now_ns()
  assert(shared_verdicts.settle(cache, "first", { kept = {}, used = {}, failed = {},
    stores = { address = "digest" } }, now))
  assert(shared_verdicts.store_digest(cache, "address") == "digest")
  assert(shared_verdicts.store_digest(cache, "another") == nil)
  local day <const> = 24 * 3600 * 1000000000
  assert(shared_verdicts.settle(cache, "second", { kept = {}, used = {}, failed = {},
    stores = { address = "digest" } }, now + 29 * day))
  assert(shared_verdicts.settle(cache, "third", { kept = {}, used = {}, failed = {} },
    now + 58 * day))
  assert(shared_verdicts.store_digest(cache, "address") == "digest", "a digest relied on went")
  assert(shared_verdicts.settle(cache, "fourth", { kept = {}, used = {}, failed = {} },
    now + 60 * day))
  assert(shared_verdicts.store_digest(cache, "address") == nil, "an unrelied digest stayed")
  shared_verdicts.close(cache)
end

--- The identity and rest of the host a row was reached on are what its
--- parts name, and a cache names the hosts of a rest but for the one
--- asking: not a row that names no host, nor one that names only its
--- rest or its identity, nor the host's own, nor another rest's.
local function test_a_cache_names_the_other_hosts_of_a_rest(tmp: string)
  local named = shared_verdicts.host_of("host kernel aa, host bb, host identity 0f, host rest 1e")
  assert(named.identity == "0f" and named.rest == "1e")
  local none = shared_verdicts.host_of("host kernel aa, host bb, system cc")
  assert(none.identity == nil and none.rest == nil)
  local near = shared_verdicts.host_of("host identity 0f2, the host identity 0e, host rest")
  assert(near.identity == "0f2" and near.rest == nil, "a part is named whole")
  local cache = assert(shared_verdicts.open(tmp .. "/cache/verdicts.db"))
  local kept: mut {shared_verdicts.Kept} = {}
  local owed = { "host kernel aa, host identity 0a, host rest 11",
    "host kernel bb, host identity 0b, host rest 11",
    "host kernel cc, host identity 0c, host rest 22",
    "host kernel dd, host identity 0d",
    "host kernel ee, host rest 11", "" }
  for at, parts in ipairs(owed) do
    kept[#kept + 1] = { key = "k" .. tostring(at), test = "t_test.tl test_" .. tostring(at), packed = {}, elapsed_ns = 1 }
    assert(shared_verdicts.settle(cache, "o", { parts = parts, kept = { assert(kept[at]) },
      used = {}, failed = {} }, Clock.now_ns()))
  end
  local others = assert(shared_verdicts.hosts_like(cache, "11", "0a"))
  assert(#others == 1 and others[1] == "0b", table.concat(others, ","))
  local all = assert(shared_verdicts.hosts_like(cache, "11", "ff"))
  assert(#all == 2 and all[1] == "0a" and all[2] == "0b", table.concat(all, ","))
  assert(#assert(shared_verdicts.hosts_like(cache, "33", "0a")) == 0, "another rest")
  shared_verdicts.close(cache)
end

--- A checked run (`cosmic test --check-types`) keeps its verdicts in a file of its own beside the others', unless
--- `COSMIC_VERDICT_CACHE` names one: its 8600 keys would otherwise share the bound with the ordinary suite's.
local function test_a_checked_run_reads_its_own_file(tmp: string)
  local env = { XDG_CACHE_HOME = tmp .. "/cache" }
  local plain = assert(shared_verdicts.location(env))
  local checked = assert(shared_verdicts.location(env, true))
  assert(plain:match("/verdicts/verdicts%.db$") ~= nil, plain)
  assert(checked:match("/verdicts/verdicts%-checked%.db$") ~= nil, checked)
  local named = { XDG_CACHE_HOME = tmp .. "/cache", COSMIC_VERDICT_CACHE = "/somewhere/else.db" }
  assert(shared_verdicts.location(named, true) == "/somewhere/else.db")
  assert(shared_verdicts.location(named) == "/somewhere/else.db")
  assert(shared_verdicts.location({ COSMIC_VERDICT_CACHE = "0" }, true) == nil)
  assert(shared_verdicts.rows_kept(checked) == 16384)
  assert(shared_verdicts.rows_kept("/ci/verdicts/narrowing.db") == 16384)
  assert(shared_verdicts.rows_kept(plain) == 32768)
  assert(shared_verdicts.rows_kept("/ci/verdicts/checked.db") == 32768, "the sanitized core's suite keeps the ordinary bound")
end

--- Settles the portable rows of an earlier run and then `count` native rows of one run, stamped alike, into a new
--- file named `name` under `tmp`, and returns the rows the file keeps.
local function rows_after(tmp: string, name: string, count: integer): integer
  local cache = assert(shared_verdicts.open(tmp .. "/" .. tostring(count) .. "-" .. name))
  local function run(prefix: string, rows: integer, now_ns: integer)
    local kept: mut {shared_verdicts.Kept} = {}
    for i = 1, rows do
      kept[#kept + 1] = { key = prefix .. tostring(i), test = "t" .. tostring(i), packed = {}, elapsed_ns = 1 }
    end
    assert(shared_verdicts.settle(cache, "origin", { kept = kept, used = {}, failed = {} }, now_ns))
  end
  local now = Clock.now_ns()
  run("portable", 4189, now - 1000)
  run("native", count, now)
  local counted = assert(cache.db:rows("SELECT count(*) FROM declared_v1"))
  shared_verdicts.close(cache)
  return assert(counted[1]):integer(1)
end

--- A file keeps the rows of one whole run on a leg that runs both suites in it: the native suite's 8554 rows,
--- all stamped with one time, and the 4189 the portable suite stands on under its own keys. Under the old bound of
--- 8192 `settle` dropped some of the newest, and every row of an older run.
local function test_a_settle_keeps_the_rows_of_a_leg_that_runs_both_suites(tmp: string)
  local rows = rows_after(tmp, "verdicts.db", 8554)
  assert(rows == 8554 + 4189, "a run's rows were dropped by the bound: " .. tostring(rows) .. " kept")
end

--- A file past its bound trims to `rows_kept` of its path, the oldest first. The checked file's 16384 stands for
--- both bounds: they share the trim, and an ordinary file's 32768 would take twice the rows to show it.
local function test_a_settle_trims_a_file_to_its_bound(tmp: string)
  assert(rows_after(tmp, "verdicts-checked.db", 16400) == 16384, "a checked file kept another number")
end

--- A row is kept as a test spells it and comes back whole: a path with a space, the "-" identity, no lines, an
--- instruction ordinal, and runs of lines (a first, a `+` and how many follow) kept as runs, each first by its
--- distance from the line before.
local function test_a_row_is_kept_as_its_text_is(tmp: string)
  local cache = assert(shared_verdicts.open(tmp .. "/cache/verdicts.db"))
  local spelled = "a b/x.tl 0123456789abcdef\t3+2,16777217\n" ..
    "core/x.c -\t10,12+40,60\n" ..
    "m.tl 0123456789abcdee\t\n"
  local kept: mut {shared_verdicts.Kept} = {
    { key = "spelled", test = "t_test.tl test_a", packed = { shared_verdicts.packed_line(spelled) }, elapsed_ns = 1 },
  }
  assert(shared_verdicts.settle(cache, "first", { kept = kept, used = {}, failed = {} }, Clock.now_ns()))
  local a = assert(shared_verdicts.declared(cache, "spelled"))
  assert(in_full(a.kept) == spelled, in_full(a.kept))
  assert(a.kept:find("core/x.c -\t10,2+40,8\n", 1, true) ~= nil, a.kept)
  shared_verdicts.close(cache)
end

--- What packed_line wrote while it was a pattern rewrite in Lua, which the core's packing is to match byte for byte.
local function packed_in_lua(whole: string): string
  return (whole:gsub("([^\t\n]*)\t([^\n]*)\n", function(head: string, lines: string): string
    local last = 0
    local spelled = lines:gsub("(%d+)(%+?)(%d*)", function(first_digits: string, plus: string,
                                                           more_digits: string): string
      local first = math.tointeger(tonumber(first_digits)) or 0
      local distance = Number.wrapping_sub(first, last)
      last = if more_digits == "" then first else Number.wrapping_add(first, math.tointeger(tonumber(more_digits)) or 0) end
      return tostring(distance) .. plus .. more_digits
    end)
    return head .. "\t" .. spelled .. "\n"
  end))
end

local function test_packing_matches_the_lua_rewrite_it_replaced()
  local cases = {
    "", "\n", "a.tl -\t\n", "a.tl -\t3+2,16,20+1\n", "no tab\n", "a.tl -\t5\nb.tl -\t2,9+\n",
    "a.tl -\t9,3,4+1\n", "tab\tno newline 4,5", "a\tb\t7,8+2\n", "x\t99999999999999999999,3\n",
    "x\t9223372036854775807,1+9223372036854775807,5\n",
    "x\t9223372036854775808,1\n", "x\t18446744073709551616,1\n", "x\t5,9223372036854775807+1,3\n", "x\t007+03,x9\n", "\t1\n\t1\n",
  }
  for _, case in ipairs(cases) do
    local got, want = shared_verdicts.packed_line(case), packed_in_lua(case)
    assert(got == want, string.format("%q: %q, not %q", case, got, want))
  end
  local alphabet = "0123456789+,\t\nab-"
  local seed = 7
  for _ = 1, 2000 do
    local parts: mut {string} = {}
    for _ = 1, 40 do
      seed = (seed * 1103515245 + 12345) % 2147483648
      local at = seed % #alphabet + 1
      parts[#parts + 1] = alphabet:sub(at, at)
    end
    local case = table.concat(parts)
    local got, want = shared_verdicts.packed_line(case), packed_in_lua(case)
    assert(got == want, string.format("%q: %q, not %q", case, got, want))
  end
end

local function test_a_row_the_runner_packed_is_kept_as_it_packed_it(tmp: string)
  local cache = assert(shared_verdicts.open(tmp .. "/cache/verdicts.db"))
  local spelled = "a.tl 0123456789abcdef\t3+2,16,20+1\n"
  local packed = shared_verdicts.packed_line(spelled)
  assert(packed == "a.tl 0123456789abcdef\t3+2,11,4+1\n", packed)
  local kept: mut {shared_verdicts.Kept} = {
    { key = "packed", test = "t_test.tl test_a", packed = { packed }, elapsed_ns = 1 },
    { key = "given", test = "t_test.tl test_b", packed = { "b.tl -\t", "7\n" }, elapsed_ns = 1 },
  }
  assert(shared_verdicts.settle(cache, "first", { kept = kept, used = {}, failed = {} }, Clock.now_ns()))
  local a = assert(shared_verdicts.declared(cache, "packed"))
  assert(a.kept == packed, a.kept)
  assert(in_full(a.kept) == spelled, in_full(a.kept))
  local b = assert(shared_verdicts.declared(cache, "given"))
  assert(b.kept == "b.tl -\t7\n", b.kept)
  shared_verdicts.close(cache)
end
