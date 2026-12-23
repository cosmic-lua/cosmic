--- sessions.db: made with its schema and its owner's alone, refused when
--- it is another version or another program's, and what a request keeps.

local agent_fixture = require("internal.build.agent_fixture")
local Fs = require("cosmic.fs")
local Sessions = require("cosmic.agent.sessions")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")

Test.policy{}

local function test_a_database_is_made_with_its_schema(tmp: string)
  local path = tmp .. "/data/sessions.db"
  local db = assert(Sessions.open(path))
  local version = assert(assert(db:rows("PRAGMA user_version"))[1])
  assert(version:integer(1) == 5)
  assert(assert(Fs.stat(path)).mode & 0x1ff == 0x180)
  assert(assert(Fs.stat(tmp .. "/data")).mode & 0x1ff == 0x1c0)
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
  assert(db == nil and why:find("another program's database", 1, true) ~= nil, why)
  local later = assert(Sqlite.open(tmp .. "/later.db", { writable = true, create = true }))
  assert(later:exec("PRAGMA user_version = 99"))
  assert(later:close())
  db, why = Sessions.open(tmp .. "/later.db")
  assert(db == nil and why:find("version 99", 1, true) ~= nil, why)
end

--- A database of version 1 to 4 is made version 5, with an empty table pushed, which has no table kept, its sessions as they
--- were and its requests none of them a summary.
local function test_an_older_database_is_made_version_5(tmp: string)
  local kept = "CREATE TABLE kept (session INTEGER NOT NULL REFERENCES sessions (id), key TEXT NOT NULL, " ..
    "value TEXT NOT NULL, PRIMARY KEY (session, key)); INSERT INTO kept VALUES (1, 'k', '1'); "
  -- Version 1 had no table kept; version 2 had one, here with a row; only version 4 had a table pushed.
  for version = 1, 4 do
    local path = tmp .. "/old" .. tostring(version) .. ".db"
    local db = assert(Sessions.open(path))
    local id = assert(Sessions.start(db, "/", "m", 0))
    assert(Sessions.request(db, id, { started = 0, ms = 0, model = "m", effort = "low", max_tokens = 1, betas = "",
      system = "s", status = 200, headers = "{}", shape = "{}" }))
    assert(db:exec("ALTER TABLE requests DROP COLUMN summary; " ..
        (if version < 4 then "DROP TABLE pushed; " else "" end) .. (if version == 2 then kept else "" end) .. "PRAGMA user_version = " ..
        tostring(version)))
    assert(db:close())
    local again = assert(Sessions.open(path))
    assert(assert(assert(again:rows("PRAGMA user_version"))[1]):integer(1) == 5)
    assert(assert(assert(again:rows("SELECT summary FROM requests"))[1]):integer(1) == 0)
    assert(assert(Sessions.load(again, id)).model == "m")
    local tables = assert(again:rows("SELECT count(*) FROM sqlite_schema WHERE name = 'kept'"))
    assert(assert(tables[1]):integer(1) == 0)
    assert(next(assert(Sessions.pushed(again, id))) == nil)
    assert(again:close())
  end
end

--- A fork holds its session's messages, its tools' outputs, the branches it pushed, and whether its last turn ended.
local function test_a_fork_holds_its_sessions_messages_and_outputs()
  local db = assert(Sessions.open(":memory:"))
  local a = assert(Sessions.start(db, "/a", "m", 0))
  assert(Sessions.add(db, a, { role = "user", content = "hi" }, "m"))
  assert(Sessions.output(db, a, { tool = "run", input = "{}", text = "out", is_error = false, call = "c1" }))
  assert(Sessions.mark(db, a, 0, false))
  local oid = string.rep("1", 40)
  assert(Sessions.keep_push(db, a, "o/r", "agent/x", oid))
  local b = assert(Sessions.fork(db, a, "/b", "n", 1))
  assert(assert(assert(Sessions.pushed(db, b))["o/r"])["agent/x"] == oid)
  -- What the fork pushes is its own: the session it forked is left as it was.
  assert(Sessions.keep_push(db, b, "o/r", "agent/y", oid))
  assert(assert(assert(Sessions.pushed(db, a))["o/r"])["agent/y"] == nil)
  local loaded = assert(Sessions.load(db, b))
  assert(#loaded.messages == 1 and loaded.model == "n" and not loaded.ended)
  local answer = assert(Sessions.answer(db, b, "c1"))
  assert(answer.text == "out" and not answer.is_error)
  local none, none_why = Sessions.fork(db, 999, "/c", "m", 2)
  assert(none == nil and none_why:find("no session 999", 1, true) ~= nil, none_why)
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
  assert(#misses == 3 and assert(misses[2]):is_null(1) and assert(misses[3]):text(1) == "tools_changed")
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
  assert(none == nil and why:find("no session 99", 1, true) ~= nil, why)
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

local function test_the_summaries_that_failed_since_the_last_that_came_are_counted()
  local k = agent_fixture.kept({}, agent_fixture.history(1, 10), "x/y")
  local function asked(seq: integer, status: integer, trouble?: string, model?: string, summary?: boolean)
    assert(Sessions.request(k.db, k.session.id!, { seq = seq, started = 0, ms = 0, model = model or "x/y", effort = "low",
      max_tokens = 1, betas = "", system = "", status = status, error = trouble, headers = "{}", shape = "{}",
      summary = summary ~= false }))
  end
  local none = Sessions.failed_summaries(k.db, k.session.id!, "x/y", 0)
  assert(none.count == 0 and none.messages == nil)
  asked(4, 200)
  asked(6, 400, "HTTP 400")
  -- None of these tells what a summary may cover: not answered, broken off, another model's, a turn's own request.
  asked(8, 503, "HTTP 503")
  asked(8, 200, "the stream broke off")
  asked(8, 200, nil, "x/z")
  asked(8, 200, nil, nil, false)
  local failed = Sessions.failed_summaries(k.db, k.session.id!, "x/y", 0)
  assert(failed.count == 2 and failed.messages == 3)
  -- The message 4 holds a summary that came.
  local since = Sessions.failed_summaries(k.db, k.session.id!, "x/y", 4)
  assert(since.count == 1 and since.messages == nil)
end
