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
  assert(version:integer(1) == 6)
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

--- A database of version 1 to 5 is made version 6, with an empty table pushed, which has no table kept, its sessions as they
--- were and its requests none of them a summary.
local function test_an_older_database_is_made_version_6(tmp: string)
  local kept = "CREATE TABLE kept (session INTEGER NOT NULL REFERENCES sessions (id), key TEXT NOT NULL, " ..
    "value TEXT NOT NULL, PRIMARY KEY (session, key)); INSERT INTO kept VALUES (1, 'k', '1'); "
  -- Version 1 had no table kept; version 2 had one, here with a row; from version 4 on it had a table pushed.
  for version = 1, 5 do
    local path = tmp .. "/old" .. tostring(version) .. ".db"
    local db = assert(Sessions.open(path))
    local id = assert(Sessions.start(db, "/", "m", 0))
    assert(Sessions.request(db, id, { started = 0, ms = 0, model = "m", effort = "low", max_tokens = 1, betas = "",
      system = "s", status = 200, headers = "{}", shape = "{}" }))
    assert(db:exec("DROP TABLE allowed; " .. (if version < 5 then "ALTER TABLE requests DROP COLUMN summary; " else "" end) ..
        (if version < 4 then "DROP TABLE pushed; " else "" end) .. (if version == 2 then kept else "" end) .. "PRAGMA user_version = " ..
        tostring(version)))
    assert(db:close())
    local again = assert(Sessions.open(path))
    assert(assert(assert(again:rows("PRAGMA user_version"))[1]):integer(1) == 6)
    assert(#assert(Sessions.allowed(again, id)) == 0)
    assert(assert(assert(again:rows("SELECT summary FROM requests"))[1]):integer(1) == 0)
    assert(assert(Sessions.load(again, id)).model == "m")
    local tables = assert(again:rows("SELECT count(*) FROM sqlite_schema WHERE name = 'kept'"))
    assert(assert(tables[1]):integer(1) == 0)
    assert(next(assert(Sessions.pushed(again, id))) == nil)
    assert(again:close())
  end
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
  assert(answer ~= nil and answer ~= false)
  assert(answer.text == "out" and not answer.is_error)
  local none, none_why = Sessions.fork(db, 999, "/c", "m", 2)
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

--- A session reads as typed messages: text, thinking, tool calls and results, each reply with its cost.
local function test_a_session_reads_as_typed_messages()
  local db = assert(Sessions.open(":memory:"))
  local id = assert(Sessions.start(db, "/w", "m", 0))
  assert(Sessions.add(db, id, { role = "user", content = "hi" }, "m"))
  assert(Sessions.add(db, id, { role = "assistant", content = {
    { type = "thinking", thinking = "hm" }, { type = "text", text = "ok" },
    { type = "tool_use", id = "c1", name = "run", input = { code = "1" } } } }, "m"))
  assert(Sessions.add(db, id, { role = "user", content = {
    { type = "tool_result", tool_use_id = "c1", content = "out", is_error = true } } }, "m"))
  assert(Sessions.add(db, id, { role = "assistant", content = { { type = "text", text = "done" } } }, "m"))
  assert(Sessions.request(db, id, { seq = 2, started = 0, ms = 7, model = "m", effort = "low", max_tokens = 1,
    betas = "", system = "s", status = 200, headers = "{}", shape = "{}", input_tokens = 3, output_tokens = 4,
    cache_read = 5, cost = 0.25 }))
  assert(Sessions.request(db, id, { seq = 4, started = 0, ms = 1, model = "m", effort = "low", max_tokens = 1,
    betas = "", system = "s", status = 200, headers = "{}", shape = "{}" }))
  local h = assert(Sessions.read(db, id))
  assert(h.cwd == "/w" and h.model == "m" and #h.messages == 4 and h.cost == 0.25)
  local first = assert(h.messages[1])
  assert(first.role == "user" and #first.parts == 1 and assert(first.parts[1]).text == "hi" and first.usage == nil)
  local second = assert(h.messages[2])
  local kinds: mut {string} = {}
  for _, p in ipairs(second.parts) do
    table.insert(kinds, p.kind)
  end
  assert(table.concat(kinds, ",") == "thinking,text,tool_use")
  local call = assert(second.parts[3])
  assert(call.name == "run" and call.call == "c1" and call.input == '{"code":"1"}')
  local usage = assert(second.usage)
  assert(usage.ms == 7 and usage.input_tokens == 3 and usage.output_tokens == 4 and usage.cache_read == 5)
  assert(usage.cost == 0.25)
  local result = assert(assert(h.messages[3]).parts[1])
  assert(result.kind == "tool_result" and result.text == "out" and result.is_error == true and result.call == "c1")
  assert(assert(assert(h.messages[4]).usage).cost == nil)
  local none, why = Sessions.read(db, 99)
  assert(none == nil and tostring(why):find("no session 99", 1, true) ~= nil, why)
  assert(db:close())
end

--- A reply asked for again adds to its message's usage, and the session's cost counts every request.
local function test_a_message_sums_the_requests_that_made_it()
  local db = assert(Sessions.open(":memory:"))
  local id = assert(Sessions.start(db, "/", "m", 0))
  assert(Sessions.add(db, id, { role = "assistant", content = "x" }, "m"))
  for _ = 1, 2 do
    assert(Sessions.request(db, id, { seq = 1, started = 0, ms = 5, model = "m", effort = "low", max_tokens = 1,
      betas = "", system = "s", status = 200, headers = "{}", shape = "{}", input_tokens = 2, output_tokens = 3,
      cost = 0.5 }))
  end
  local h = assert(Sessions.read(db, id))
  local usage = assert(assert(h.messages[1]).usage)
  assert(usage.ms == 10 and usage.input_tokens == 4 and usage.output_tokens == 6 and usage.cost == 1.0)
  assert(h.cost == 1.0)
  assert(db:close())
end

--- A reply and the message before it came when its first request was made; no other has a time. A summary gives one where no reply does.
local function test_when_the_messages_came()
  local db <close> = assert(Sessions.open(":memory:"))
  local id = assert(Sessions.start(db, "/", "m", 0))
  for _, one in ipairs({ { 2, 1000 }, { 0, 1500 }, { 4, 2000 }, { 4, 3000 }, { 8, 4000 } }) do
    assert(Sessions.request(db, id, { seq = if one[1] ~= 0 then one[1] else nil end, started = one[2] or 0, ms = 5, model = "m", effort = "low",
      max_tokens = 1, betas = "", system = "s", status = 200, headers = "{}", shape = "{}" }))
  end
  local function times_of(): {integer: integer}
    local out: mut {integer: integer} = {}
    for seq, came in pairs(assert(Sessions.times(db, id))) do
      out[seq] = came.at
    end
    return out
  end
  local times = times_of()
  assert(times[1] == 1000000000 and times[2] == times[1] and times[3] == 2000000000 and times[4] == times[3] and times[5] == nil and times[6] == nil and
      times[7] == 4000000000)
  -- The prompt 3, its summary 4 and the reply 5; then a summary 8 that failed, before the message 8 and the reply 9.
  assert(db:run("UPDATE requests SET summary = 1 WHERE seq IN (4, 8)"))
  for seq, started in pairs({ [5] = 3500, [9] = 9000 }) do
    assert(Sessions.request(db, id, { seq = seq, started = started, ms = 5, model = "m", effort = "low", max_tokens = 1, betas = "",
      system = "s", status = 200, headers = "{}", shape = "{}" }))
  end
  times = times_of()
  assert(times[3] == 2000000000 and times[4] == 3500000000 and times[8] == 9000000000 and times[9] == times[8])
  local all = assert(Sessions.times(db, id))
  assert(all[9]!.model == "m" and all[8]!.model == "m" and all[3]!.model == nil)
end

--- A session is found by a mark in its first prompt, and not by one that comes later.
local function test_a_session_is_found_by_the_mark_of_its_first_prompt()
  local db <close> = assert(Sessions.open(":memory:"))
  local first, second = assert(Sessions.start(db, "/a", "m", 0)), assert(Sessions.start(db, "/b", "m", 0))
  assert(db:run("INSERT INTO messages (session, seq, message) VALUES (?1, 1, '{\"content\":\"hi mark-1\"}'), (?2, 1, '{}'), (?2, 2, '\"mark-1\"')",
    { { integer = first }, { integer = second } }))
  assert(Sessions.fork(db, first, "/c", "m", 1))
  assert(Sessions.marked(db, "mark-1") == first and Sessions.marked(db, "mark-2") == false)
end
