--- @public
--- sessions.db: what `cosmic agent` keeps. As pi keeps a session file of
--- one entry a message, a session here is a row of `sessions` and a row
--- of `messages` for each message, the message as the API takes it, in
--- JSON, so a later command can go on with it (`--continue`,
--- `--session`). Each tool's whole output is a row of `outputs` too,
--- indexed for full-text search (FTS5, trigram), so the model reads a
--- short part of it and reads the rest, with Host.output or Host.history in run,
--- when it needs it.
---
--- cosmic agent keeps each conversation in sessions.db, in its data
--- directory ($XDG_DATA_HOME/cosmic/agent, or ~/.local/share/cosmic/agent), as
--- pi keeps a session file: every message as the API takes it, the
--- model's thinking and the tool results included.
---
---     sessions      id, cwd, started (Unix time), model (the last used),
---                   restarts and ended (of the last turn), at_start (what
---                   its MCP servers said as it began, by name, in JSON)
---     messages      session, seq (from 1), message (JSON), at (when it came,
---                   Unix ms), model (of a reply)
---     outputs       id, session, tool, input (JSON), text (the whole
---                   output), is_error, call (the tool_use id), shown
---                   (what the model read, where less than text)
---     outputs_fts   FTS5 over outputs.text, trigram, for queries
---     requests      each request to the API: when (started, Unix ms) and
---                   how long (ms); what was asked (model, effort,
---                   max_tokens, betas, system, shape: the rest of the
---                   body sent, tools and options, all but its messages;
---                   request_headers: as JSON, less any that may hold a
---                   credential; build: the cosmic that sent it); what
---                   came back (status, error, served: the model that
---                   replied, stop_reason, request_id, headers: the
---                   reply's, as JSON, less credentials, first_ms: how
---                   soon its content began, reply: the whole message,
---                   put back together from the stream, or the stream
---                   as it came where it could not be); and the usage (input_tokens,
---                   output_tokens, cache_read, cache_write_5m,
---                   cache_write_1h, context: their input sum, cost:
---                   USD at the list prices it knows, NULL for
---                   another model or a reply with no usage); after a
---                   fallback, the token counts are the attempt that
---                   replied, and cost sums every attempt at its own
---                   model's price (an upper bound: some declines before
---                   output are not billed), a compaction's included;
---                   cache_miss and cache_missed: why the cache missed
---                   against the reply before (as the reply's
---                   diagnostics name it: system_changed and the like)
---                   and how many tokens; where the API refuses the
---                   reply named, the request goes again naming none.
---                   seq is the message its reply added; summary: 1
---                   for a request that asked the model to sum up the
---                   conversation, which is no turn of it (seq is then
---                   the reply to come); judge: 1 for one of auto mode's
---                   (cosmic.agent.judge), which has no seq, and whose
---                   headers and shape are empty. One that the API refused
---                   for what it named, and that went again without it, has
---                   a row of its own
---     systems       each system prompt sent, once (requests.system), and each
---                   block that followed one, which names the directory and
---                   the MCP servers (requests.place, NULL where a cosmic
---                   that did not keep it sent the request)
---     shapes        each body sent less messages and system, once
---                   (requests.shape): a request's whole body is its
---                   shape, its system prompt and place, messages 1 to seq-1 and
---                   diagnostics naming the id of the reply before
---                   (null for none). Where the model summed the
---                   conversation up, a message holds that as a compaction
---                   block, and `carried`: from then on a request sends
---                   the summary, the `carried` messages before that one,
---                   and what follows, and the request for a summary what
---                   came before those. A message that holds a `clear`
---                   block marks that a request sends only what follows
---
--- A database of an older version is brought up to date as it opens. There is no
--- way back: an older cosmic refuses a newer one's database.
---
--- Ask, chat, rpc and serve start a session. --continue goes on with the
--- newest one in the working directory, --session <id> with any, and
--- --fork in a copy, with the model it used last unless --model names one.
--- `cosmic agent sessions` lists them. The file is 0600, and its directory
--- 0700: it holds what the tools read. Read it with sqlite3, and
--- delete it to forget every session.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Sqlite = require("cosmic.sqlite")
local Failure = require("cosmic.failure")

local record Sessions
  --- One session, as `cosmic agent sessions` lists it.
  record Summary
    --- Its id.
    id: integer
    --- When it started, as UTC.
    started: string
    --- The model it used last.
    model: string
    --- How many messages it holds.
    messages: integer
    --- Its first prompt.
    first: string
    --- What its requests cost, in USD.
    cost: number
    --- The input tokens of its last request.
    context: integer
  end

  --- A session as it was left: its messages, the model it used last,
  --- how often its last turn was started again, and whether that turn
  --- ended for good (not to be resumed).
  record Loaded
    --- Its messages, in order.
    messages: {Json.Value}
    --- The model it used last.
    model: string
    --- How often its last turn was started again.
    restarts: integer
    --- Whether its last turn ended for good.
    ended: boolean
    --- What each of its MCP servers said of itself as it began, by the server's name.
    at_start: {string: string}
  end

  --- One piece of a message: a block of text, the model's thinking, a tool call or a tool's result.
  record Part
    --- `text`, `thinking`, `tool_use`, `tool_result`, or the API's name for another block (its text is empty).
    kind: string
    --- The words: the text or thinking, or what the tool returned (as the model read it).
    text: string
    --- A tool_use's tool.
    name?: string
    --- A tool_use's input, as JSON.
    input?: string
    --- The id of the tool_use block a tool_use is, or a tool_result answers.
    call?: string
    --- Whether a tool_result was an error.
    is_error?: boolean
  end

  --- A message as it is kept ([`Sessions.since`]).
  record Kept
    --- Its place in the session, from 1.
    seq: integer
    --- The message, as the API takes it.
    message: Json.Value
    --- When it came, as [`Clock.now_ns`] gives it; nil where an older cosmic kept it and no request tells.
    at?: integer
    --- The model that wrote it, where it is a reply.
    model?: string
  end

  --- One message of a session, as [`Sessions.messages`] gives it.
  record Message
    --- Its place in the session, from 1.
    seq: integer
    --- `user` or `assistant`.
    role: string
    --- Its pieces, in order.
    parts: {Sessions.Part}
  end

  --- One tool call's output, as [`Sessions.output`] keeps it.
  record Output
    --- The tool that made it.
    tool: string
    --- The call's input, as JSON.
    input: string
    --- The whole output.
    text: string
    --- Whether it was an error.
    is_error: boolean
    --- The id of the tool_use block that called it.
    call?: string
  end

  --- One request to the Messages API, as [`Sessions.request`] keeps it.
  record Request
    --- The seq of the message the reply added, where it added one.
    mut seq?: integer
    --- When it was sent (Unix time, in milliseconds).
    mut started: integer
    --- How long it took, in milliseconds.
    mut ms: integer
    --- The model asked for.
    mut model: string
    --- The effort asked for.
    mut effort: string
    --- The most tokens asked for.
    mut max_tokens: integer
    --- The beta headers, joined by commas.
    mut betas: string
    --- The system prompt.
    mut system: string
    --- What followed the system prompt ([`Prompt.where`]); nil for nothing.
    mut place?: string
    --- The final HTTP status, or 0 where none came.
    mut status: integer
    --- Why it failed, where it did.
    mut error?: string
    --- The model that served the reply.
    mut served?: string
    --- Why the reply stopped.
    mut stop_reason?: string
    --- The request-id header.
    mut request_id?: string
    --- The reply's headers, as JSON, less any that may hold a credential.
    mut headers: string
    --- The rest of the body sent, as JSON: all but its messages and system prompt.
    mut shape: string
    --- The build of cosmic that sent it.
    mut build?: string
    --- The headers sent, as JSON, less any that may hold a credential.
    mut request_headers?: string
    --- How long until the first of the reply's content came, in milliseconds.
    mut first_ms?: integer
    --- Input tokens, not read from or written to the cache.
    mut input_tokens?: integer
    --- Output tokens.
    mut output_tokens?: integer
    --- Input tokens read from the cache.
    mut cache_read?: integer
    --- Input tokens written to the 5-minute cache.
    mut cache_write_5m?: integer
    --- Input tokens written to the 1-hour cache.
    mut cache_write_1h?: integer
    --- What it cost, in USD, at the agent's prices: nil for a model it has none for.
    mut cost?: number
    --- The whole body of the reply.
    mut reply?: string
    --- True where it asked the model to sum up the conversation ([`Provider.summary`]): no turn
    --- of the conversation, though it costs as one.
    mut summary?: boolean
    --- True where auto mode asked whether an act may be done (cosmic.agent.judge): no turn either.
    mut judge?: boolean
  end

  --- An act outside the sandbox that auto mode let by.
  record Allowed
    --- What it did, in words.
    does: string
    --- What it was given; empty for nothing.
    given: string
    --- How often it was let by.
    mut times: integer
  end

  --- The result of a tool call, as the model read it.
  record Answer
    --- What the model read.
    text: string
    --- Whether it was an error.
    is_error: boolean
  end

end

--- What version 2 added to version 1: the values a snippet kept with the former Host.store, which version 3 drops ([`DROP_KEPT`]).
local KEPT <const> = [[
CREATE TABLE kept (session INTEGER NOT NULL REFERENCES sessions (id), key TEXT NOT NULL, value TEXT NOT NULL,
  PRIMARY KEY (session, key));
]]

--- What version 3 takes from version 2: the former Host.store and Host.load are gone, and a snippet keeps a value in a file.
local DROP_KEPT <const> = [[
DROP TABLE kept;
]]

--- What version 4 adds: each branch a session pushed to GitHub (cosmic.agent.github), in which repository
--- (`owner/name`), and the commit it pushed, so a
--- session gone on with or forked moves its own branch forward.
local PUSHED <const> = [[
CREATE TABLE pushed (session INTEGER NOT NULL REFERENCES sessions (id), repo TEXT NOT NULL, branch TEXT NOT NULL,
  oid TEXT NOT NULL, PRIMARY KEY (session, repo, branch));
]]

--- What version 5 adds: whether a request asked for a summary of the conversation.
local SUMMARY <const> = [[
ALTER TABLE requests ADD COLUMN summary INTEGER NOT NULL DEFAULT 0;
]]

--- What version 6 adds: each act outside the sandbox that auto mode let by, and how often.
local ALLOWED <const> = [[
CREATE TABLE allowed (id INTEGER PRIMARY KEY, session INTEGER NOT NULL REFERENCES sessions (id), does TEXT NOT NULL,
  given TEXT NOT NULL, times INTEGER NOT NULL DEFAULT 1, UNIQUE (session, does, given));
]]

--- What version 7 adds: when each message came, and the model of a reply. What was kept before has them from the requests: a reply and
--- the message that it answers have the time of the request.
local CAME <const> = [[
ALTER TABLE messages ADD COLUMN at INTEGER;
ALTER TABLE messages ADD COLUMN model TEXT;
CREATE TEMP TABLE replied AS SELECT session, seq, min(started) AS started, coalesce(served, model) AS model
  FROM requests WHERE seq IS NOT NULL AND status = 200 GROUP BY session, seq;
CREATE INDEX temp.replied_by ON replied (session, seq);
UPDATE messages SET
  at = coalesce((SELECT started FROM replied r WHERE r.session = messages.session AND r.seq = messages.seq),
    (SELECT started FROM replied r WHERE r.session = messages.session AND r.seq = messages.seq + 1)),
  model = (SELECT model FROM replied r WHERE r.session = messages.session AND r.seq = messages.seq
    AND messages.message ->> '$.role' = 'assistant');
DROP TABLE replied;
]]

--- Version 8 adds no table: a message may be the mark of a clear, which a cosmic that does not know it would send.
local CLEARS <const> = "SELECT 1"

--- What version 9 adds: what the MCP servers said as a session began, which it is told each time it goes on.
local AT_START <const> = [[
ALTER TABLE sessions ADD COLUMN at_start TEXT NOT NULL DEFAULT '{}';
]]

--- What version 10 adds: what followed the system prompt of a request, and whether auto mode sent it.
local JUDGED <const> = [[
ALTER TABLE requests ADD COLUMN place INTEGER REFERENCES systems (id);
ALTER TABLE requests ADD COLUMN judge INTEGER NOT NULL DEFAULT 0;
]]

--- The schema, one step a version ([`Sqlite.Handle.migrate`]).
local SCHEMA <const> = [[
CREATE TABLE sessions (id INTEGER PRIMARY KEY, cwd TEXT NOT NULL, started INTEGER NOT NULL,
  model TEXT NOT NULL, restarts INTEGER NOT NULL DEFAULT 0, ended INTEGER NOT NULL DEFAULT 1);
CREATE TABLE messages (session INTEGER NOT NULL REFERENCES sessions (id), seq INTEGER NOT NULL,
  message TEXT NOT NULL, PRIMARY KEY (session, seq));
CREATE TABLE outputs (id INTEGER PRIMARY KEY, session INTEGER NOT NULL REFERENCES sessions (id),
  tool TEXT NOT NULL, input TEXT NOT NULL, text TEXT NOT NULL, is_error INTEGER NOT NULL, call TEXT,
  shown TEXT);
CREATE INDEX outputs_by_call ON outputs (session, call);
CREATE VIRTUAL TABLE outputs_fts USING fts5(text, content = 'outputs', content_rowid = 'id',
  tokenize = 'trigram');
-- 'sql' was a tool that read this database, whose rows were kept out of the index; the step stays as it was made,
-- since databases made by it are migrated by what it says.
CREATE TRIGGER outputs_indexed AFTER INSERT ON outputs WHEN new.tool <> 'sql' BEGIN
  INSERT INTO outputs_fts (rowid, text) VALUES (new.id, new.text);
END;
CREATE TABLE systems (id INTEGER PRIMARY KEY, digest BLOB NOT NULL UNIQUE, text TEXT NOT NULL);
CREATE TABLE requests (id INTEGER PRIMARY KEY, session INTEGER NOT NULL REFERENCES sessions (id), seq INTEGER,
  started INTEGER NOT NULL, ms INTEGER NOT NULL, model TEXT NOT NULL, effort TEXT NOT NULL,
  max_tokens INTEGER NOT NULL, betas TEXT NOT NULL, system INTEGER NOT NULL REFERENCES systems (id),
  status INTEGER NOT NULL, error TEXT, served TEXT, stop_reason TEXT, request_id TEXT, headers TEXT NOT NULL,
  input_tokens INTEGER, output_tokens INTEGER, cache_read INTEGER, cache_write_5m INTEGER,
  cache_write_1h INTEGER, context INTEGER GENERATED ALWAYS AS
    (input_tokens + cache_read + cache_write_5m + cache_write_1h) VIRTUAL,
  cost REAL, reply TEXT, shape INTEGER REFERENCES shapes (id), build TEXT, request_headers TEXT,
  first_ms INTEGER,
  cache_miss TEXT GENERATED ALWAYS AS
    (CASE WHEN json_valid(reply) THEN reply ->> '$.diagnostics.cache_miss_reason.type' END) VIRTUAL,
  cache_missed INTEGER GENERATED ALWAYS AS
    (CASE WHEN json_valid(reply) THEN reply ->> '$.diagnostics.cache_miss_reason.cache_missed_input_tokens' END) VIRTUAL);
CREATE INDEX requests_by_session ON requests (session, id);
CREATE TABLE shapes (id INTEGER PRIMARY KEY, digest BLOB NOT NULL UNIQUE, body TEXT NOT NULL);
]]

--- The id of the last reply kept for session `id`, which the next
--- request names for its cache diagnosis; nil where there is none. A
--- warm request's (max_tokens 0) is not one, nor is a summary or auto mode's: the next names the reply before it.
function Sessions.last_reply(db: Sqlite.Handle, id: integer): string?
  local rows, _ = db:rows([[SELECT reply ->> '$.id' AS reply_id FROM requests
    WHERE session = ?1 AND status = 200 AND max_tokens > 0 AND summary = 0 AND judge = 0 AND json_valid(reply) ORDER BY id DESC LIMIT 1]], { { integer = id } })
  local row = (rows or {})[1]
  if row == nil or row:null(1) then return nil end
  return row:text(1)
end

--- What the last request of session `id` that added a message read and wrote, in tokens, and that message's seq; nil
--- where none is kept, or it said nothing of its usage.
function Sessions.last_read(db: Sqlite.Handle, id: integer): {tokens: integer, seq: integer}?
  local rows, _ = db:rows([[SELECT context + output_tokens, seq FROM requests
    WHERE session = ?1 AND status = 200 AND summary = 0 AND seq IS NOT NULL AND context > 0
    ORDER BY id DESC LIMIT 1]], { { integer = id } })
  local row = (rows or {})[1]
  if row == nil or row:null(1) then return nil end
  return { tokens = row:integer(1), seq = row:integer(2) }
end

--- The database at `path`, made where there is none: its owner's alone
--- (the file 0600, a directory made for it 0700), its schema brought up
--- to date ([`Sqlite.Handle.migrate`]: two runs that make it at once take
--- turns); a newer program's, or another program's, is refused. `:memory:` is a database of the run alone. Nil
--- and why.
function Sessions.open(path: string): (Sqlite.Handle) | (nil, Failure)
  local file = path ~= ":memory:"
  if file then
    local made, made_why = Fs.mkdirs(Fs.dirname(path), 0x1c0)
    if not made then return nil, Failure.within(made_why, "sessions") end
  end
  local opened, why = Sqlite.open(path, { writable = true, create = true })
  if opened == nil then return nil, Failure.within(why, "sessions") end
  local db = opened
  local function refused(trouble: Failure): (nil, Failure)
    local _, _ = db:close()
    return nil, Failure.within(Failure.about(trouble, path), "sessions")
  end
  if file then
    local held, held_why = Fs.chmod(path, 0x180)
    if not held then return refused(held_why) end
  end
  -- In one IMMEDIATE transaction: another run that opened it at once
  -- waits for the lock, then finds the schema made.
  local migrated, migrate_why = db:migrate({ SCHEMA, KEPT, DROP_KEPT, PUSHED, SUMMARY, ALLOWED, CAME, CLEARS, AT_START, JUDGED })
  if migrated == nil then return refused(migrate_why) end
  -- WAL lets a reader (Host.history, sqlite3) in beside a writer, once the
  -- file is known to be ours; a database busy past the wait may refuse the
  -- switch, which is no reason to fail.
  local _, _ = db:wal()
  return db
end

--- A new session in `cwd` with `model`, begun at `seconds` (Unix time), whose MCP servers said `at_start`:
--- its id, or nil and why.
function Sessions.start(db: Sqlite.Handle, cwd: string, model: string, seconds: integer, at_start?: {string: string}):
    (integer) | (nil, Failure)
  local told, told_why = Json.encode(at_start or {})
  if told == nil then return nil, told_why end
  local ok, why = db:run("INSERT INTO sessions (cwd, started, model, at_start) VALUES (?1, ?2, ?3, ?4)",
    { { text = cwd }, { integer = seconds }, { text = model }, { text = told } })
  if not ok then return nil, why end
  return db:last_insert_rowid()
end

--- A new session in `cwd` with `model`, begun at `seconds` (Unix time), that holds all session `from` kept: its
--- messages, its tools' outputs (so a turn it left unfinished settles as it would), the branches it pushed, what its MCP servers said
--- as it began, and whether its last turn ended; its id, or nil and why. All or none, in one transaction.
function Sessions.fork(db: Sqlite.Handle, from: integer, cwd: string, model: string, seconds: integer): (integer) | (nil, Failure)
  local made: integer? = nil
  local transacted, transact_why = db:transact(function(): (true) | (nil, Failure)
    local ok, why = db:run([[INSERT INTO sessions (cwd, started, model, ended, at_start)
      SELECT ?2, ?3, ?4, ended, at_start FROM sessions WHERE id = ?1]],
      { { integer = from }, { text = cwd }, { integer = seconds }, { text = model } })
    if not ok then return nil, why end
    if db:changes() == 0 then
      return nil, Failure.new("no session " .. tostring(from) .. " to fork")
    end
    local id = db:last_insert_rowid()
    made = id
    for _, copy in ipairs({
        "INSERT INTO messages (session, seq, message, at, model) SELECT ?2, seq, message, at, model FROM messages WHERE session = ?1",
        "INSERT INTO outputs (session, tool, input, text, is_error, call, shown) " ..
          "SELECT ?2, tool, input, text, is_error, call, shown FROM outputs WHERE session = ?1 ORDER BY id",
        "INSERT INTO pushed (session, repo, branch, oid) SELECT ?2, repo, branch, oid FROM pushed WHERE session = ?1",
        "INSERT INTO allowed (session, does, given, times) SELECT ?2, does, given, times FROM allowed WHERE session = ?1 ORDER BY id" }) do
      local copied, copy_why = db:run(copy, { { integer = from }, { integer = id } })
      if not copied then return nil, copy_why end
    end
    return true
  end)
  if not transacted then return nil, transact_why end
  return assert(made)
end

--- Each repository session `id` pushed to, each branch it pushed there, and the commit it pushed last (as
--- cosmic.agent.github's Forge.pushed holds them); a row whose commit is no object name is left out. Nil and why where
--- they cannot be read.
function Sessions.pushed(db: Sqlite.Handle, id: integer): (mut {string: mut {string: string}}) | (nil, Failure)
  local rows, why = db:rows("SELECT repo, branch, oid FROM pushed WHERE session = ?1", { { integer = id } })
  if rows == nil then return nil, why end
  local out: mut {string: mut {string: string}} = {}
  for _, row in ipairs(rows) do
    local repo, oid = row:text(1), row:text(3)
    if oid:find("^%x+$") ~= nil and (#oid == 40 or #oid == 64) then
      local branches = out[repo] or {}
      branches[row:text(2)] = oid
      out[repo] = branches
    end
  end
  return out
end

--- Keeps that session `id` pushed `oid` to `branch` of `repo`, in place of what it pushed there before.
function Sessions.keep_push(db: Sqlite.Handle, id: integer, repo: string, branch: string, oid: string):
    (true) | (nil, Failure)
  local ok, why = db:run("INSERT OR REPLACE INTO pushed (session, repo, branch, oid) VALUES (?1, ?2, ?3, ?4)",
    { { integer = id }, { text = repo }, { text = branch }, { text = oid } })
  if not ok then return nil, why end
  return true
end

--- What auto mode let by in session `id`, the first of it first.
function Sessions.allowed(db: Sqlite.Handle, id: integer): (mut {Sessions.Allowed}) | (nil, Failure)
  local rows, why = db:rows("SELECT does, given, times FROM allowed WHERE session = ?1 ORDER BY id", { { integer = id } })
  if rows == nil then return nil, why end
  local out: mut {Sessions.Allowed} = {}
  for _, row in ipairs(rows) do
    out[#out + 1] = { does = row:text(1), given = row:text(2), times = row:integer(3) }
  end
  return out
end

--- Keeps that auto mode let `does` with `given` by in session `id`, once more.
function Sessions.keep_allowed(db: Sqlite.Handle, id: integer, does: string, given: string): (true) | (nil, Failure)
  local ok, why = db:run([[INSERT INTO allowed (session, does, given) VALUES (?1, ?2, ?3)
    ON CONFLICT (session, does, given) DO UPDATE SET times = times + 1]], { { integer = id }, { text = does }, { text = given } })
  if not ok then return nil, why end
  return true
end

--- Forgets what auto mode let by in session `id`, as the talk that asked for it is over.
function Sessions.forget_allowed(db: Sqlite.Handle, id: integer): (true) | (nil, Failure)
  local ok, why = db:run("DELETE FROM allowed WHERE session = ?1", { { integer = id } })
  if not ok then return nil, why end
  return true
end

--- Keeps `message` as the next of session `id`, and `model` as the
--- session's last, in one transaction. It came at `at`, as [`Clock.now_ns`] gives it; now, with none.
--- A reply was written by `served`, where that is another model than the one asked.
function Sessions.add(db: Sqlite.Handle, id: integer, message: Json.Value, model: string, at?: integer, served?: string): (true) | (nil, Failure)
  local text, why = Json.encode(message)
  if text == nil then return nil, why end
  local transacted, transact_why = db:transact(function(): (true) | (nil, Failure)
    local ok, run_why = db:run([[INSERT INTO messages (session, seq, message, at, model)
      SELECT ?1, coalesce(max(seq), 0) + 1, ?2, ?3, CASE WHEN ?2 ->> '$.role' = 'assistant' THEN ?4 END FROM messages WHERE session = ?1]],
      { { integer = id }, { text = text }, { integer = (at or Clock.now_ns()) // Clock.ms(1) }, { text = served or model } })
    if not ok then return nil, run_why end
    return db:run("UPDATE sessions SET model = ?2 WHERE id = ?1", { { integer = id }, { text = model } })
  end)
  if not transacted then return nil, transact_why end
  return true
end

--- The newest session in `cwd` that holds a message, or false where it
--- has none.
function Sessions.latest(db: Sqlite.Handle, cwd: string): (integer | false) | (nil, Failure)
  local rows, why = db:rows([[SELECT id FROM sessions s WHERE cwd = ?1
    AND EXISTS (SELECT 1 FROM messages m WHERE m.session = s.id) ORDER BY id DESC LIMIT 1]], { { text = cwd } })
  if rows == nil then return nil, why end
  local row = rows[1]
  if row == nil then return false end
  return row:integer(1)
end

--- How many messages session `id` holds.
function Sessions.count(db: Sqlite.Handle, id: integer): (integer) | (nil, Failure)
  local rows, why = db:rows("SELECT count(*) FROM messages WHERE session = ?1", { { integer = id } })
  if rows == nil then return nil, why end
  return rows[1]!:integer(1)
end

--- Session `id`, its messages in order: or nil and why, where there is
--- no such session.
function Sessions.load(db: Sqlite.Handle, id: integer): (Sessions.Loaded) | (nil, Failure)
  local found, why = db:rows("SELECT model, restarts, ended, at_start FROM sessions WHERE id = ?1",
    { { integer = id } })
  if found == nil then return nil, why end
  local row = found[1]
  if row == nil then return nil, Failure.new("no session " .. tostring(id)) end
  local texts, rows_why = db:map("SELECT message FROM messages WHERE session = ?1 ORDER BY seq",
    { { integer = id } }, function(r: Sqlite.Row): string return r:text(1) end)
  if texts == nil then return nil, rows_why end
  local out: mut {Json.Value} = {}
  for _, t in ipairs(texts) do
    local m, bad = Json.decode(t, { null_value = Json.null })
    if m == nil then return nil, Failure.within(bad, "session " .. tostring(id)) end
    out[#out + 1] = m
  end
  local at_start: mut {string: string} = {}
  local told, told_why = Json.decode_object(row:text(4))
  if told == nil then return nil, Failure.within(told_why, "session " .. tostring(id)) end
  for name, said in pairs(told) do
    if said is string then at_start[name] = said end
  end
  return { messages = out, model = row:text(1), restarts = row:integer(2), ended = row:integer(3) ~= 0, at_start = at_start }
end

--- When session `id` was started, in Unix seconds, or false where it is not there. An id is given again once its session is deleted, so
--- the two together say which session it is.
function Sessions.began(db: Sqlite.Handle, id: integer): (integer | false) | (nil, Failure)
  local rows, why = db:rows("SELECT started FROM sessions WHERE id = ?1", { { integer = id } })
  if rows == nil then return nil, why end
  local row = rows[1]
  if row == nil then return false end
  return row:integer(1)
end

--- The messages of session `id` that came after the one at place `after` (0 for all), in order: none yet, where nothing more came.
function Sessions.since(db: Sqlite.Handle, id: integer, after: integer): ({Sessions.Kept}) | (nil, Failure)
  local rows, why = db:rows("SELECT seq, message, at, model FROM messages WHERE session = ?1 AND seq > ?2 ORDER BY seq",
    { { integer = id }, { integer = after } })
  if rows == nil then return nil, why end
  local out: mut {Sessions.Kept} = {}
  for _, row in ipairs(rows) do
    local message, bad = Json.decode(row:text(2), { null_value = Json.null })
    if message == nil then return nil, Failure.within(bad, "session " .. tostring(id)) end
    table.insert(out, { seq = row:integer(1), message = message, at = if row:null(3) then nil else row:integer(3) * Clock.ms(1) end,
      model = if row:null(4) then nil else row:text(4) end })
  end
  return out
end

--- Keeps the whole output of a tool's call in session `id`: its id,
--- or nil and why.
function Sessions.output(db: Sqlite.Handle, id: integer, o: Sessions.Output): (integer) | (nil, Failure)
  local call: Sqlite.Value = if o.call ~= nil then { text = o.call } else {} end
  local ok, why = db:run([[INSERT INTO outputs (session, tool, input, text, is_error, call)
    VALUES (?1, ?2, ?3, ?4, ?5, ?6)]], { { integer = id }, { text = o.tool }, { text = o.input }, { text = o.text },
      { integer = if o.is_error then 1 else 0 end }, call })
  if not ok then return nil, why end
  return db:last_insert_rowid()
end

--- Keeps `text` as what the model read of output `id`, where that is
--- less than the whole.
function Sessions.shown(db: Sqlite.Handle, id: integer, text: string): (true) | (nil, Failure)
  local answered, answer_why = db:run("UPDATE outputs SET shown = ?2 WHERE id = ?1", { { integer = id }, { text = text } })
  if not answered then return nil, answer_why end
  return answered
end

--- The result of the tool call `call` in session `id`, as the model
--- read it: false where nothing did.
function Sessions.answer(db: Sqlite.Handle, id: integer, call: string): (Sessions.Answer | false) | (nil, Failure)
  local found, why = db:map([[SELECT coalesce(shown, text), is_error FROM outputs
    WHERE session = ?1 AND call = ?2 ORDER BY id DESC LIMIT 1]], { { integer = id }, { text = call } },
    function(r: Sqlite.Row): Sessions.Answer
      return { text = r:text(1), is_error = r:integer(2) ~= 0 }
    end)
  if found == nil then return nil, why end
  local answer = found[1]
  if answer == nil then return false end
  return answer
end

local function int(v?: integer): Sqlite.Value
  if v == nil then return {} end
  return { integer = v }
end

local function str(v?: string): Sqlite.Value
  if v == nil then return {} end
  return { text = v }
end

--- Keeps request `r` of session `id`, its system prompt and what followed that once: the
--- request's id, or nil and why.
function Sessions.request(db: Sqlite.Handle, id: integer, r: Sessions.Request): (integer) | (nil, Failure)
  local made: integer? = nil
  local ok, why = db:transact(function(): (true) | (nil, Failure)
    for _, text in ipairs({ r.system, r.place or "" }) do
      local kept, kept_why = db:run("INSERT OR IGNORE INTO systems (digest, text) VALUES (digest('sha256', ?1), ?1)",
        { { text = text } })
      if not kept then return nil, kept_why end
    end
    local shaped, shaped_why = db:run("INSERT OR IGNORE INTO shapes (digest, body) VALUES (digest('sha256', ?1), ?1)",
      { { text = r.shape } })
    if not shaped then return nil, shaped_why end
    local cost: Sqlite.Value = if r.cost ~= nil then { number = r.cost } else {} end
    local run, run_why = db:run([[INSERT INTO requests (session, seq, started, ms, model, effort, max_tokens,
        betas, system, status, error, served, stop_reason, request_id, headers, input_tokens, output_tokens,
        cache_read, cache_write_5m, cache_write_1h, cost, reply, shape, build, request_headers, first_ms, summary,
        judge, place)
      SELECT ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, id, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20, ?21,
        (SELECT id FROM shapes WHERE digest = digest('sha256', ?23)), ?24, ?25, ?26, ?27, ?28,
        (SELECT id FROM systems WHERE digest = digest('sha256', ?29))
      FROM systems WHERE digest = digest('sha256', ?22)]],
      { { integer = id }, int(r.seq), { integer = r.started }, { integer = r.ms }, { text = r.model },
        { text = r.effort }, { integer = r.max_tokens }, { text = r.betas }, { integer = r.status }, str(r.error),
        str(r.served), str(r.stop_reason), str(r.request_id), { text = r.headers }, int(r.input_tokens),
        int(r.output_tokens), int(r.cache_read), int(r.cache_write_5m), int(r.cache_write_1h), cost, str(r.reply),
        { text = r.system }, { text = r.shape }, str(r.build), str(r.request_headers), int(r.first_ms),
        { integer = if r.summary == true then 1 else 0 end },
        { integer = if r.judge == true then 1 else 0 end }, { text = r.place or "" } })
    if not run then return nil, run_why end
    made = db:last_insert_rowid()
    return true
  end)
  if not ok then return nil, why end
  return assert(made)
end

--- Keeps how often session `id`'s last turn was started again, and
--- whether it ended for good.
function Sessions.mark(db: Sqlite.Handle, id: integer, restarts: integer, ended: boolean): (true) | (nil, Failure)
  local answered, answer_why = db:run("UPDATE sessions SET restarts = ?2, ended = ?3 WHERE id = ?1",
    { { integer = id }, { integer = restarts }, { integer = if ended then 1 else 0 end } })
  if not answered then return nil, answer_why end
  return answered
end

--- The words of a user's message: its text, or "" where it is tool results.
local function words(text: string): string
  local m, _ = Json.decode_object(text)
  local content = m and m["content"]
  if content is string then return content end
  -- A prompt with a budget is a list of blocks: the first holds the words.
  local first = Json.object_of((Json.array_of(content) or {})[1])
  local said = first and first["text"]
  if said is string then return said end
  return ""
end

--- The first session whose first prompt holds `mark`, wherever it began, and no fork of it: its id, or false where there is none. A program
--- that puts a mark of its own in the prompts it begins sessions with finds them so.
function Sessions.marked(db: Sqlite.Handle, mark: string): (integer | false) | (nil, Failure)
  local found, why = db:map([[SELECT session FROM messages WHERE seq = 1 AND instr(message, ?1) > 0
    ORDER BY session LIMIT 1]], { { text = mark } }, function(r: Sqlite.Row): integer
      return r:integer(1)
    end)
  if not found then return nil, why end
  local session = found[1]
  if session == nil then return false end
  return session
end

--- The newest `n` sessions in `cwd`, newest first.
function Sessions.list(db: Sqlite.Handle, cwd: string, n: integer): ({Sessions.Summary}) | (nil, Failure)
  local answered, answer_why = db:map([[SELECT s.id, datetime(s.started, 'unixepoch', 'localtime'), s.model,
      (SELECT count(*) FROM messages m WHERE m.session = s.id),
      coalesce((SELECT message FROM messages m WHERE m.session = s.id AND m.seq = 1), '{}'),
      coalesce((SELECT sum(cost) FROM requests r WHERE r.session = s.id), 0.0),
      coalesce((SELECT context FROM requests r WHERE r.session = s.id AND context IS NOT NULL
        AND summary = 0 AND judge = 0 ORDER BY id DESC LIMIT 1), 0)
    FROM sessions s WHERE s.cwd = ?1 ORDER BY s.id DESC LIMIT ?2]],
    { { text = cwd }, { integer = n } }, function(r: Sqlite.Row): Sessions.Summary
      return { id = r:integer(1), started = r:text(2), model = r:text(3), messages = r:integer(4),
        first = words(r:text(5)), cost = r:number(6), context = r:integer(7) }
    end)
  if not answered then return nil, answer_why end
  return answered
end

--- The text of a tool result's content: a string, or the text of its blocks.
local function result_text(content: Json.Value?): string
  if content is string then return content end
  local out: mut {string} = {}
  for _, b in ipairs(Json.array_of(content) or {}) do
    local block = Json.object_of(b)
    local t = block and block["text"]
    if t is string then table.insert(out, t) end
  end
  return table.concat(out, "\n")
end

--- One content block as a piece.
local function part_of(b: Json.Value): Sessions.Part?
  local block = Json.object_of(b)
  if block == nil then return nil end
  local kind = block["type"]
  if not kind is string then return nil end
  local function words_in(v: Json.Value?): string
    if v is string then return v end
    return ""
  end
  if kind == "text" then return { kind = kind, text = words_in(block["text"]) } end
  if kind == "thinking" then return { kind = kind, text = words_in(block["thinking"]) } end
  if kind == "tool_use" then
    local raw = block["input"]
    local input, _ = Json.encode(if raw == nil then Json.null else raw end)
    return { kind = kind, text = "", name = words_in(block["name"]), input = input or "{}", call = words_in(block["id"]) }
  end
  if kind == "tool_result" then
    return { kind = kind, text = result_text(block["content"]), call = words_in(block["tool_use_id"]),
      is_error = block["is_error"] == true }
  end
  return { kind = kind, text = "" }
end

--- `messages`, as the API takes them and [`Sessions.load`] gives them, each broken into parts (text, thinking, tool calls
--- and their results).
---
---     print(Sessions.messages({ { role = "user", content = "hi" } })[1]!.parts[1]!.text) -- hi
function Sessions.messages(messages: {Json.Value}): mut {Sessions.Message}
  local out: mut {Sessions.Message} = {}
  for seq, m in ipairs(messages) do
    local object = Json.object_of(m) or {}
    local role = object["role"]
    local content = object["content"]
    local parts: mut {Sessions.Part} = {}
    if content is string then
      table.insert(parts, { kind = "text", text = content })
    else
      for _, b in ipairs(Json.array_of(content) or {}) do
        local part = part_of(b)
        if part ~= nil then table.insert(parts, part) end
      end
    end
    local who = "?"
    if role == "user" then who = "user" elseif role == "assistant" then who = "assistant" end
    table.insert(out, { seq = seq, role = who, parts = parts })
  end
  return out
end

return Sessions
