--- sessions.db: made with its schema and its owner's alone, refused when
--- it is another version or another program's, and what a request keeps.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Sessions = require("cosmic.agent.sessions")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")

Test.policy{}

local function test_a_database_is_made_with_its_schema(tmp: string)
  local path = tmp .. "/data/sessions.db"
  local db = assert(Sessions.open(path))
  local version = assert(assert(db:rows("PRAGMA user_version"))[1])
  assert(version:integer(1) == 19)
  assert((assert(Fs.stat(path)).mode & 0x1ff) == 0x180)
  assert((assert(Fs.stat(tmp .. "/data")).mode & 0x1ff) == 0x1c0)
  assert(db:close())
  -- Opened again, as it is.
  local again = assert(Sessions.open(path))
  local id = assert(Sessions.start(again, "/", "m", 0))
  assert(assert(Sessions.load(again, id)).model == "m")
  assert(again:close())
end

--- `served` as version 16 had it.
local BEFORE <const> = [[
DROP TABLE served;
CREATE TABLE served (session TEXT PRIMARY KEY NOT NULL REFERENCES sessions (id), service TEXT NOT NULL, talk TEXT NOT NULL,
  read INTEGER NOT NULL, settled INTEGER NOT NULL, open INTEGER NOT NULL, asked TEXT NOT NULL, questions TEXT NOT NULL, ending TEXT, archived INTEGER NOT NULL,
  settings TEXT NOT NULL, machine INTEGER NOT NULL);
INSERT INTO served VALUES ('here1', 'claude', '', 0, 5, 1, '["a \"b\"","c"]', '[]', NULL, 1, '{"model":"claude/opus"}', 0),
  ('away1', 'claude', 't', 9, 5, 1, '["a"]', '[{"id":"q"}]', NULL, 0, '{}', 1), ('away2', 'claude', 't', 9, 5, 0, '[]', '[]', 'why', 0, '{}', 1);
PRAGMA user_version = 16;
]]

local function test_the_versions_before_become_the_new_one(tmp: string)
  local path = tmp .. "/sessions.db"
  local db = assert(Sessions.open(path))
  for _, id in ipairs({ "here1", "away1", "away2" }) do
    assert(Sessions.start(db, "/", "m", 9, id))
  end
  assert(db:close())
  local before = assert(Sqlite.open(path, { writable = true }))
  assert(before:exec(BEFORE))
  assert(before:close())
  local again <close> = assert(Sessions.open(path))
  local here, away, whole = table.unpack(assert(Sessions.served(again)))
  assert(here!.id == "here1" and here!.module == "claude" and here!.settled == 5 and here!.open and here!.archived)
  assert(here!.memory == "" and here!.by == "" and here!.used == Clock.seconds(9) and here!.settings["model"] == "claude/opus")
  assert(#here!.asked == 2 and here!.asked[1]!.text == 'a "b"' and here!.asked[2]!.text == "c" and here!.asked[2]!.by == "")
  -- A service of its own answered these, and no module of this program can go on with them.
  assert(away!.module == "claude of an older cosmic" and away!.settled == 5 and away!.open and #away!.asked == 1)
  assert(away!.ending == nil and whole!.module == away!.module and whole!.ending == "why")
  assert(Sessions.serve(again, { ...here!, memory = "kept" }))
  assert(assert(Sessions.served(again))[1]!.memory == "kept")
end

local function test_another_version_or_program_is_refused(tmp: string)
  local other = assert(Sqlite.open(tmp .. "/other.db", { writable = true, create = true }))
  assert(other:exec("CREATE TABLE notes (text TEXT)"))
  assert(other:close())
  local db, why = Sessions.open(tmp .. "/other.db")
  assert(db == nil and tostring(why):find("another program's database", 1, true) ~= nil, why)
  local later = assert(Sqlite.open(tmp .. "/later.db", { writable = true, create = true }))
  assert(later:exec("PRAGMA user_version = 99"))
  assert(later:close())
  db, why = Sessions.open(tmp .. "/later.db")
  assert(db == nil and tostring(why):find("version 99", 1, true) ~= nil, why)
  -- An older one is refused too, says what to do, and stays as it was.
  local older = assert(Sqlite.open(tmp .. "/older.db", { writable = true, create = true }))
  assert(older:exec("CREATE TABLE sessions (id INTEGER PRIMARY KEY); PRAGMA user_version = 10"))
  assert(older:close())
  db, why = Sessions.open(tmp .. "/older.db")
  assert(db == nil and tostring(why):find("move the file away or delete it", 1, true) ~= nil and
      tostring(why):find("/older.db", 1, true) ~= nil, why)
  local kept <close> = assert(Sqlite.open(tmp .. "/older.db"))
  assert(assert(kept:one("SELECT count(*), (SELECT user_version FROM pragma_user_version) FROM sqlite_schema")):integer(2) == 10)
end

--- A program can choose the id of a session. An id that a session has, or that is no name for a file, is refused.
local function test_a_session_has_the_id_that_it_is_given()
  local db <close> = assert(Sessions.open(":memory:"))
  assert(Sessions.start(db, "/", "m", 0, "k3x9a7bq") == "k3x9a7bq")
  assert(Sessions.start(db, "/", "m", 0, "k3x9a7bq") == nil)
  for _, id in ipairs({ "", "../x", "a b", "-x" }) do
    local none, why = Sessions.start(db, "/", "m", 0, id)
    assert(none == nil and tostring(why):find("not a session's id", 1, true) ~= nil, id)
  end
  local own = assert(Sessions.start(db, "/", "m", 0))
  assert(own:find("^%l%w%w%w%w%w%w%w$") ~= nil, own)
end

--- A fork holds its session's messages, its tools' outputs, the branches it pushed, what auto mode let by, and whether its last turn ended.
local function test_a_fork_holds_its_sessions_messages_and_outputs()
  local db = assert(Sessions.open(":memory:"))
  local a = assert(Sessions.start(db, "/a", "m", 0))
  assert(Sessions.add(db, a, { role = "user", content = "hi" }, "m"))
  assert(Sessions.output(db, a, { tool = "run", input = "{}", text = "out", is_error = false, call = "c1" }))
  assert(Sessions.mark(db, a, 0, false))
  local oid = string.rep("1", 40)
  assert(Sessions.keep_push(db, a, "o/r", "agent/x", oid))
  for _ = 1, 2 do
    assert(Sessions.keep_allowed(db, a, "pay", "{}"))
  end
  local b = assert(Sessions.fork(db, a, "/b", "n", 1))
  assert(Sessions.keep_allowed(db, b, "mail", ""))
  local allowed = assert(Sessions.allowed(db, b))
  assert(#allowed == 2 and allowed[1]!.does == "pay" and allowed[1]!.times == 2 and allowed[2]!.does == "mail")
  assert(#assert(Sessions.allowed(db, a)) == 1)
  assert(assert(assert(Sessions.pushed(db, b))["o/r"])["agent/x"] == oid)
  -- What the fork pushes is its own: the session it forked is left as it was.
  assert(Sessions.keep_push(db, b, "o/r", "agent/y", oid))
  assert(assert(assert(Sessions.pushed(db, a))["o/r"])["agent/y"] == nil)
  local loaded = assert(Sessions.load(db, b))
  assert(#loaded.messages == 1 and loaded.model == "n" and not loaded.ended)
  local answer = Sessions.answer(db, b, "c1")
  local ids = assert(db:rows("SELECT count(DISTINCT id) FROM outputs WHERE call = 'c1'"))
  assert(ids[1]!:integer(1) == 2, "the output of the fork has an id of its own")
  assert(answer ~= nil and answer ~= false)
  assert(answer.text == "out" and not answer.is_error)
  local none, none_why = Sessions.fork(db, "999", "/c", "m", 2)
  assert(none == nil and tostring(none_why):find("no session 999", 1, true) ~= nil, none_why)
end

--- A branch pushed again is kept at its last commit, for its session and repository alone; a row whose commit is no
--- object name is left out.
local function test_a_session_keeps_the_branches_it_pushed()
  local db = assert(Sessions.open(":memory:"))
  local a = assert(Sessions.start(db, "/a", "m", 0))
  local b = assert(Sessions.start(db, "/a", "m", 0))
  local one, two, three = string.rep("1", 40), string.rep("2", 40), string.rep("3", 40)
  assert(next(assert(Sessions.pushed(db, a))) == nil)
  assert(Sessions.keep_push(db, a, "o/r", "agent/x", one))
  assert(Sessions.keep_push(db, a, "o/r", "agent/x", two))
  assert(Sessions.keep_push(db, a, "o/other", "agent/x", three))
  assert(Sessions.keep_push(db, a, "o/r", "agent/bad", "-f HEAD"))
  local pushed = assert(Sessions.pushed(db, a))
  local r, other = assert(pushed["o/r"]), assert(pushed["o/other"])
  assert(r["agent/x"] == two and other["agent/x"] == three and r["agent/bad"] == nil)
  assert(next(assert(Sessions.pushed(db, b))) == nil)
  assert(db:close())
end

local function test_a_request_for_a_summary_is_marked_and_is_not_the_sessions_context()
  local db = assert(Sessions.open(":memory:"))
  local id = assert(Sessions.start(db, "/", "m", 0))
  for i, summary in ipairs({ false, true }) do
    assert(Sessions.request(db, id, { started = 0, ms = 0, model = "m", effort = "low", max_tokens = 1, betas = "",
      system = "s", status = 200, headers = "{}", shape = "{}", input_tokens = i * 10, cache_read = 0,
      cache_write_5m = 0, cache_write_1h = 0, cost = 0.5, summary = summary }))
  end
  local rows = assert(db:rows("SELECT summary FROM requests ORDER BY id"))
  assert(rows[1]!:integer(1) == 0 and rows[2]!:integer(1) == 1)
  -- What it cost counts; what it read is not what the conversation is.
  local listed = assert(Sessions.list(db, "/", 1))[1]!
  assert(listed.context == 10 and listed.cost == 1.0, tostring(listed.context))
  assert(db:close())
end

--- What auto mode asked its judge is no turn: what it cost counts, and the next request names the reply before it.
local function test_a_request_of_auto_mode_is_marked_and_is_no_turn()
  local db <close> = assert(Sessions.open(":memory:"))
  local id = assert(Sessions.start(db, "/", "m", 0))
  for i, judge in ipairs({ false, true }) do
    assert(Sessions.request(db, id, { started = 0, ms = 0, model = "m", effort = "low", max_tokens = 1, betas = "",
      system = "s", place = if judge then nil else "here" end, status = 200, headers = "{}", shape = "{}", input_tokens = i * 10,
      cache_read = 0, cache_write_5m = 0, cache_write_1h = 0, cost = 0.5, judge = judge,
      reply = '{"id":"msg_' .. tostring(i) .. '"}' }))
  end
  local rows = assert(db:rows("SELECT judge, (SELECT text FROM systems WHERE id = place) FROM requests ORDER BY id"))
  assert(rows[1]!:integer(1) == 0 and rows[1]!:text(2) == "here" and rows[2]!:integer(1) == 1 and rows[2]!:text(2) == "")
  local listed = assert(Sessions.list(db, "/", 1))[1]!
  assert(listed.context == 10 and listed.cost == 1.0 and Sessions.last_reply(db, id) == "msg_1", tostring(listed.context))
end

local function test_a_request_keeps_its_shape_build_and_cache_miss()
  local db = assert(Sessions.open(":memory:"))
  local id = assert(Sessions.start(db, "/", "m", 0))
  assert(Sessions.request(db, id, { started = 0, ms = 0, model = "m", effort = "low", max_tokens = 1, betas = "",
    system = "s", status = 200, headers = "{}", shape = '{"a":1}', build = "b" }))
  local stored = assert(db:rows("SELECT (SELECT body FROM shapes WHERE id = shape), build FROM requests"))
  assert(assert(stored[1]):text(1) == '{"a":1}' and assert(stored[1]):text(2) == "b")
  -- Why the cache missed is read from the reply; a reply not JSON reads as none.
  assert(Sessions.request(db, id, { started = 0, ms = 0, model = "m", effort = "low", max_tokens = 1, betas = "",
    system = "s", status = 200, headers = "{}", shape = "{}", reply = 'data: {"cut' }))
  assert(Sessions.request(db, id, { started = 0, ms = 0, model = "m", effort = "low", max_tokens = 1, betas = "",
    system = "s", status = 200, headers = "{}", shape = "{}",
    reply = '{"id":"msg_9","diagnostics":{"cache_miss_reason":{"type":"tools_changed","cache_missed_input_tokens":5}}}' }))
  local misses = assert(db:rows("SELECT cache_miss, cache_missed FROM requests ORDER BY id"))
  assert(#misses == 3 and assert(misses[2]):null(1) and assert(misses[3]):text(1) == "tools_changed")
  assert(assert(misses[3]):integer(2) == 5)
  assert(Sessions.last_reply(db, id) == "msg_9")
  assert(db:close())
end

--- A session's messages come in order, each with its time and a reply with its model, from any place on.
local function test_the_messages_that_came_since()
  local db <close> = assert(Sessions.open(":memory:"))
  local id = assert(Sessions.start(db, "/", "m", 0))
  assert(Sessions.add(db, id, { role = "user", content = "hi" }, "m", 5000000))
  assert(Sessions.add(db, id, { role = "assistant", content = "ok" }, "m", 7000000, "n"))
  local all = assert(Sessions.since(db, id, 0))
  assert(#all == 2 and all[1]!.seq == 1 and all[1]!.at == 5000000 and all[1]!.model == nil)
  assert(all[2]!.at == 7000000 and all[2]!.model == "n")
  assert(#assert(Sessions.since(db, id, 2)) == 0)
  assert(Sessions.began(db, id) == 0 and Sessions.began(db, "99") == false)
  assert(Sessions.add(db, id, { role = "user", content = "more" }, "n"))
  local more = assert(Sessions.since(db, id, 2))
  assert(#more == 1 and more[1]!.seq == 3)
  local copy = assert(Sessions.fork(db, id, "/", "m", 1))
  local copied = assert(Sessions.since(db, copy, 1))
  assert(#copied == 2 and copied[1]!.at == 7000000 and copied[1]!.model == "n")
end

--- A session is found by a mark in its first prompt, and not by one that comes later.
local function test_a_session_is_found_by_the_mark_of_its_first_prompt()
  local db <close> = assert(Sessions.open(":memory:"))
  local first, second = assert(Sessions.start(db, "/a", "m", 0)), assert(Sessions.start(db, "/b", "m", 0))
  assert(db:run("INSERT INTO messages (session, seq, message, at) VALUES (?1, 1, '{\"content\":\"hi mark-1\"}', 0), (?2, 1, '{}', 0), (?2, 2, '\"mark-1\"', 0)",
    { { text = first }, { text = second } }))
  assert(Sessions.fork(db, first, "/c", "m", 1))
  assert(Sessions.marked(db, "mark-1") == first and Sessions.marked(db, "mark-2") == false)
end

local function test_a_session_is_deleted_with_all_it_has(tmp: string)
  local db <close> = assert(Sessions.open(tmp .. "/a.db"))
  for _, id in ipairs({ "gone1", "kept1" }) do
    assert(Sessions.start(db, "/", "m", 1, id))
    assert(Sessions.add(db, id, { role = "user", content = "hello" }, "m"))
    assert(Sessions.output(db, id, { tool = "run", input = "{}", text = "needle " .. id, is_error = false, call = "c1" }))
    assert(Sessions.keep_allowed(db, id, "push", "x"))
    assert(Sessions.keep_push(db, id, "o/r", "b", "c"))
    assert(Sessions.serve(db, { id = id, module = "m", settled = 5, open = false, asked = {}, ending = nil, archived = false, settings = {}, memory = "", used = 7, by = "" }))
    assert(Sessions.log(db, id, 0, "one\n") and Sessions.log(db, id, 4, "two\n"))
    assert(Sessions.logged(db, id) == 8 and Sessions.log_part(db, id, 2, 4) == "e\ntw")
  end
  assert(Sessions.delete(db, "gone1"))
  assert(Sessions.began(db, "gone1") == false and Sessions.began(db, "kept1") == 1)
  for _, name in ipairs({ "messages", "outputs", "pushed", "allowed", "served", "logs" }) do
    local row = assert(db:one("SELECT count(DISTINCT session), min(session) FROM " .. name))
    assert(row:integer(1) == 1 and row:text(2) == "kept1", name)
  end
  -- The index of the outputs has the other one alone.
  assert(assert(db:one("SELECT count(*) FROM outputs_fts WHERE outputs_fts MATCH 'needle'")):integer(1) == 1)
  assert(db:exec("INSERT INTO outputs_fts (outputs_fts) VALUES ('integrity-check')"))
end

--- Another program can have the session of a conversation that has no text yet.
local function test_what_another_program_has_is_not_swept(tmp: string)
  local db <close> = assert(Sessions.open(tmp .. "/a.db"))
  for _, id in ipairs({ "held1", "free1" }) do
    assert(Sessions.start(db, "/", "", 1, id))
    assert(Sessions.serve(db, { id = id, module = nil, settled = 0, open = false, asked = {}, ending = nil, archived = false, settings = {}, memory = "", used = 7, by = "" }))
  end
  local frees = assert(Sessions.hold(db, "held1"))
  local second, why = Sessions.hold(db, "held1")
  assert(second == nil and tostring(why) == "session held1 is in use by another run", tostring(why))
  assert(Sessions.sweep(db))
  assert(Sessions.began(db, "held1") == 1 and Sessions.began(db, "free1") == false)
  -- The lock of a session goes with it.
  assert(Fs.stat(tmp .. "/held-held1.lock") ~= nil and Fs.stat(tmp .. "/held-free1.lock") == nil)
  frees()
  assert(Sessions.sweep(db))
  assert(#assert(Sessions.served(db)) == 0 and Fs.stat(tmp .. "/held-held1.lock") == nil)
  -- No other program has a database in memory.
  local memory <close> = assert(Sessions.open(":memory:"))
  assert(Sessions.hold(memory, "a1"))
  assert(Sessions.hold(memory, "a1"))
end
