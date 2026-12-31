--- sessions.db: made with its schema and its owner's alone, refused when
--- it is another version or another program's, and what a request keeps.

local Fs = require("cosmic.fs")
local Sessions = require("cosmic.agent.sessions")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")

Test.policy{}

local function test_a_database_is_made_with_its_schema(tmp: string)
  local path = tmp .. "/data/sessions.db"
  local db = assert(Sessions.open(path))
  local version = assert(assert(db:rows("PRAGMA user_version"))[1])
  assert(version:integer(1) == 12)
  assert((assert(Fs.stat(path)).mode & 0x1ff) == 0x180)
  assert((assert(Fs.stat(tmp .. "/data")).mode & 0x1ff) == 0x1c0)
  assert(db:close())
  -- Opened again, as it is.
  local again = assert(Sessions.open(path))
  local id = assert(Sessions.start(again, "/", "m", 0))
  assert(assert(Sessions.load(again, id)).model == "m")
  assert(again:close())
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
end

--- A database of version 1 to 8 is made version 12, with an empty table pushed, which has no table kept, its sessions as they
--- were and its requests none of them a summary.
local function test_an_older_database_is_made_version_12(tmp: string)
  local kept = "CREATE TABLE kept (session INTEGER NOT NULL REFERENCES sessions (id), key TEXT NOT NULL, " ..
    "value TEXT NOT NULL, PRIMARY KEY (session, key)); INSERT INTO kept VALUES (1, 'k', '1'); "
  -- Version 1 had no table kept; version 2 had one, here with a row; from version 4 on it had a table pushed.
  for version = 1, 8 do
    local path = tmp .. "/old" .. tostring(version) .. ".db"
    local db = assert(Sessions.open(path))
    local id = assert(Sessions.start(db, "/", "m", 0))
    assert(Sessions.request(db, id, { started = 0, ms = 0, model = "m", effort = "low", max_tokens = 1, betas = "",
      system = "s", status = 200, headers = "{}", shape = "{}" }))
    assert(db:exec("DROP TABLE served; ALTER TABLE requests DROP COLUMN judge; ALTER TABLE requests DROP COLUMN place; " ..
        (if version < 7 then "ALTER TABLE messages DROP COLUMN at; ALTER TABLE messages DROP COLUMN model; " else "" end) ..
        (if version < 6 then "DROP TABLE allowed; " else "" end) .. (if version < 5 then "ALTER TABLE requests DROP COLUMN summary; " else "" end) ..
        (if version < 4 then "DROP TABLE pushed; " else "" end) .. (if version == 2 then kept else "" end) .. "PRAGMA user_version = " ..
        tostring(version)))
    assert(db:close())
    local again = assert(Sessions.open(path))
    assert(assert(assert(again:rows("PRAGMA user_version"))[1]):integer(1) == 12)
    assert(#assert(Sessions.allowed(again, id)) == 0)
    assert(assert(assert(again:rows("SELECT summary FROM requests"))[1]):integer(1) == 0)
    assert(assert(Sessions.load(again, id)).model == "m")
    local tables = assert(again:rows("SELECT count(*) FROM sqlite_schema WHERE name = 'kept'"))
    assert(assert(tables[1]):integer(1) == 0)
    assert(next(assert(Sessions.pushed(again, id))) == nil)
    assert(again:close())
  end
end

--- The ids of a database of version 9 are numbers. They stay as text, and all that a session holds stays with it, in its order.
local function test_ids_that_are_numbers_become_text(tmp: string)
  local OLD_OUTPUTS <const> = [[
CREATE TABLE outputs (id INTEGER PRIMARY KEY, session INTEGER NOT NULL REFERENCES sessions (id),
  tool TEXT NOT NULL, input TEXT NOT NULL, text TEXT NOT NULL, is_error INTEGER NOT NULL, call TEXT, shown TEXT);
CREATE INDEX outputs_by_call ON outputs (session, call);
CREATE VIRTUAL TABLE outputs_fts USING fts5(text, content = 'outputs', content_rowid = 'id', tokenize = 'trigram');
CREATE TRIGGER outputs_indexed AFTER INSERT ON outputs WHEN new.tool <> 'sql' BEGIN
  INSERT INTO outputs_fts (rowid, text) VALUES (new.id, new.text);
END;
]]
  local shape <close> = assert(Sessions.open(":memory:"))
  local path = tmp .. "/numbers.db"
  local old = assert(Sqlite.open(path, { writable = true, create = true }))
  for _, row in ipairs(assert(shape:rows("SELECT sql FROM sqlite_schema WHERE sql IS NOT NULL AND name NOT LIKE 'outputs%' ORDER BY type <> 'table'"))) do
    local sql = row:text(1):gsub("session TEXT", "session INTEGER"):gsub("id TEXT PRIMARY KEY NOT NULL", "id INTEGER PRIMARY KEY")
    assert(old:exec(sql))
  end
  assert(old:exec(OLD_OUTPUTS))
  assert(old:exec("INSERT INTO sessions (id, cwd, started, model) VALUES (9, '/', 5, 'm'), (10, '/', 6, 'm'); " ..
      "INSERT INTO messages (session, seq, message) VALUES (10, 1, '{\"content\":\"mark\"}'), (9, 1, '{\"content\":\"mark\"}'), (9, 2, '{}'); " ..
      "INSERT INTO outputs (id, session, tool, input, text, is_error, call) VALUES (7, 9, 'run', '{}', 'words', 0, 'c'); " ..
      "INSERT INTO pushed VALUES (9, 'o/r', 'b', '" .. string.rep("1", 40) .. "'); INSERT INTO allowed (session, does, given) VALUES (9, 'pay', ''); " ..
      "INSERT INTO systems VALUES (1, x'00', 's'); " ..
      "INSERT INTO requests (session, seq, started, ms, model, effort, max_tokens, betas, system, status, headers, input_tokens, cache_read, cache_write_5m, cache_write_1h) " ..
      "VALUES (9, 2, 1, 1, 'm', 'low', 1, '', 1, 200, '{}', 3, 1, 0, 0); DROP TABLE served; PRAGMA user_version = 9"))
  assert(old:close())
  local db <close> = assert(Sessions.open(path))
  assert(Sessions.latest(db, "/") == "10" and Sessions.began(db, "9") == 5)
  local listed = assert(Sessions.list(db, "/", 5))
  assert(#listed == 2 and listed[1]!.id == "10" and listed[2]!.id == "9" and listed[2]!.messages == 2 and listed[2]!.context == 4)
  assert(Sessions.marked(db, "mark") == "10")
  local answer = Sessions.answer(db, "9", "c")
  assert(answer ~= nil and answer ~= false and answer.text == "words")
  assert(assert(assert(Sessions.pushed(db, "9"))["o/r"])["b"] ~= nil and #assert(Sessions.allowed(db, "9")) == 1)
  -- The index of the outputs still finds the old one, and takes new ones.
  local new = assert(Sessions.output(db, "9", { tool = "run", input = "{}", text = "more words", is_error = false }))
  local found = assert(db:rows("SELECT id FROM outputs JOIN outputs_fts ON outputs_fts.rowid = number WHERE outputs_fts MATCH 'words' ORDER BY number"))
  assert(#found == 2 and found[1]!:text(1) == "7" and found[2]!:text(1) == new)
  assert(Sessions.shown(db, "7", "short") and assert(db:rows("SELECT shown FROM outputs WHERE number = 7"))[1]!:text(1) == "short")
  assert(#assert(db:rows("SELECT typeof(session) FROM requests WHERE typeof(session) = 'text'")) == 1)
  -- What the steps make is what a new database has.
  local function schema(one: Sqlite.Handle): string
    return assert(one:rows("SELECT group_concat(coalesce(sql, name), '; ' ORDER BY name) FROM sqlite_schema"))[1]!:text(1)
  end
  assert(schema(db) == schema(shape))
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
  assert(#more == 1 and more[1]!.seq == 3 and more[1]!.at ~= nil)
  local copy = assert(Sessions.fork(db, id, "/", "m", 1))
  local copied = assert(Sessions.since(db, copy, 1))
  assert(#copied == 2 and copied[1]!.at == 7000000 and copied[1]!.model == "n")
end

--- What an older cosmic kept gets its times from the requests: a reply and the message that it answers have the time of
--- the first request that made it, one that failed gives none, and a message that no request tells of has none.
local function test_an_older_database_gets_times(tmp: string)
  local path = tmp .. "/data/sessions.db"
  local db = assert(Sessions.open(path))
  local id = assert(Sessions.start(db, "/", "m", 0))
  for n, role in ipairs({ "user", "assistant", "user", "user", "assistant", "user" }) do
    assert(Sessions.add(db, id, { role = role, content = tostring(n) }, "m"))
  end
  -- The message 4 is a summary; the request that failed came first.
  for _, one in ipairs({ { 2, 500, 529 }, { 2, 1000, 200 }, { 2, 1500, 200 }, { 4, 2000, 200 }, { 5, 3000, 200 } }) do
    assert(Sessions.request(db, id, { seq = one[1], started = one[2]!, ms = 5, model = "m", effort = "low", max_tokens = 1, betas = "",
      system = "s", status = one[3]!, headers = "{}", shape = "{}" }))
  end
  assert(db:exec("DROP TABLE served; ALTER TABLE requests DROP COLUMN judge; ALTER TABLE requests DROP COLUMN place; ALTER TABLE messages DROP COLUMN at; ALTER TABLE messages DROP COLUMN model; PRAGMA user_version = 6"))
  assert(db:close())
  local again <close> = assert(Sessions.open(path))
  local told: mut {string} = {}
  for _, one in ipairs(assert(Sessions.since(again, id, 0))) do
    table.insert(told, tostring((one.at or 0) // 1000000) .. (one.model or ""))
  end
  assert(table.concat(told, " ") == "1000 1000m 2000 2000 3000m 0", table.concat(told, " "))
end

--- A session is found by a mark in its first prompt, and not by one that comes later.
local function test_a_session_is_found_by_the_mark_of_its_first_prompt()
  local db <close> = assert(Sessions.open(":memory:"))
  local first, second = assert(Sessions.start(db, "/a", "m", 0)), assert(Sessions.start(db, "/b", "m", 0))
  assert(db:run("INSERT INTO messages (session, seq, message) VALUES (?1, 1, '{\"content\":\"hi mark-1\"}'), (?2, 1, '{}'), (?2, 2, '\"mark-1\"')",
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
    assert(Sessions.serve(db, { id = id, service = "s", talk = "t", read = 0, open = false, asked = {}, questions = {}, ending = nil, archived = false, settings = {} }))
  end
  assert(Sessions.delete(db, "gone1"))
  assert(Sessions.began(db, "gone1") == false and Sessions.began(db, "kept1") == 1)
  for _, name in ipairs({ "messages", "outputs", "pushed", "allowed", "served" }) do
    local row = assert(db:one("SELECT count(*), min(session) FROM " .. name))
    assert(row:integer(1) == 1 and row:text(2) == "kept1", name)
  end
  -- The index of the outputs has the other one alone.
  assert(assert(db:one("SELECT count(*) FROM outputs_fts WHERE outputs_fts MATCH 'needle'")):integer(1) == 1)
  assert(db:exec("INSERT INTO outputs_fts (outputs_fts) VALUES ('integrity-check')"))
end
