--- @public
--- sessions.db stores what `cosmic agent` keeps, in its data directory ($XDG_DATA_HOME/cosmic/agent, or
--- ~/.local/share/cosmic/agent). Like pi's session file, each conversation has a row in `sessions` and one row in
--- `messages` per message. Messages are stored as JSON in the API's format, including the model's thinking and tool
--- results, so later commands (`--continue`, `--session`) can resume them.
---
--- Each tool's full output is also stored in `outputs` and indexed for full-text search (FTS5, trigram). The model
--- reads a short excerpt first and fetches the rest with Host.output or Host.history in run when needed.
---
---     sessions      id (text: a new one of Rand.id, such as
---                   k3x9a7bq, or the one that was given to Sessions.start), cwd, started (Unix time), model (the last used),
---                   restarts and ended (of the last turn)
---     messages      session, seq (from 1), message (JSON), at (when it came,
---                   Unix ms), model (of a reply)
---     outputs       number (counts them), id (text, of Rand.id), session, tool, input (JSON), text (the whole
---                   output), is_error, call (the tool_use id), shown
---                   (what the model read, where less than text)
---     outputs_fts   FTS5 over outputs.text, trigram, for queries (rowid = outputs.number)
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
---                   the MCP servers (requests.place)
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
--- A conversation of [`cosmic.agent.srv`] has a row in `served` too: the module that answers it ([`cosmic.agent.runner`]), which is
--- null before the first text and "" for the API of a model, how many bytes of its log are in `messages` (settled, which says nothing for
--- an API), whether the last text there has no whole answer yet (open), who sent that text (by), when the last text came (used), the
--- texts that wait behind it, each with its `by` (asked), why the last answer failed (ending), whether the listing leaves it out
--- (archived), the settings, and what the module keeps (memory). Asked and settings are JSON.
--- Its log is in `logs`, in pieces with the offset of each (at), and its images are in `files`.
---
--- A database of another version is refused: move it away or delete it, and the next run makes a new one.
---
--- Ask and chat start a session. --continue resumes the newest session in the working directory,
--- --session <id> resumes any session, and --fork resumes a copy. Resumed sessions use their last model unless
--- --model names another. `cosmic agent sessions` lists sessions. The file mode is 0600 and its directory is 0700
--- because it holds what tools read. Read it with sqlite3, or delete it to forget every session.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Rand = require("cosmic.rand")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local type Time = require("cosmic.time")

local record Sessions
  --- One session, as `cosmic agent sessions` lists it.
  record Summary
    --- Its id.
    id: string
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

  --- A loaded session: its messages, the model it used last, how many times its last turn restarted, and whether that
  --- turn ended for good (not to be resumed).
  record Loaded
    --- Its messages, in order.
    messages: {Json.Value}
    --- The model it used last.
    model: string
    --- How many times its last turn restarted.
    restarts: integer
    --- Whether its last turn ended for good.
    ended: boolean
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
    --- The id of this tool_use block, or of the tool_use block this tool_result responds to.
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
    --- When the message arrived, as a [`Clock.now_ns`] timestamp.
    at: Time.Instant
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

  --- A text that waits for its turn.
  record Waiting
    --- The text, as it came.
    text: string
    --- Who sent it, "" if nobody said.
    by: string
    --- Whether it waits for the end of the answer that runs, also if the model could take it before.
    later: boolean
  end

  --- A conversation of [`cosmic.agent.srv`].
  record Served
    --- The session's id.
    id: string
    --- The module that answers: "" for the API of a model, nil before the first text.
    module?: string
    --- How many bytes of the log are in the messages.
    settled: integer
    --- Whether the last text of the session has no whole answer yet.
    open: boolean
    --- The texts that wait for their turn.
    asked: {Waiting}
    --- Why the last answer failed or was stopped; nil for one that is whole.
    ending?: string
    --- Whether the listing leaves it out.
    archived: boolean
    --- The settings, by name.
    settings: {string: string}
    --- What the module keeps of the conversation ([`Runner.Turn.remember`]).
    memory: string
    --- When the last text came, in nanoseconds since 1970.
    used: integer
    --- Who sent the last text that an answer began for, "" if nobody said.
    by: string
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
    --- The maximum tokens requested.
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
    --- The cost in USD at the agent's prices, or nil if the model has no price.
    mut cost?: number
    --- The whole body of the reply.
    mut reply?: string
    --- True for a request that asked the model to summarize the conversation ([`Provider.summary`]). Not a
    --- conversation turn, though it still incurs cost.
    mut summary?: boolean
    --- True for an auto-mode check of whether an action is allowed (cosmic.agent.judge). Not a conversation turn.
    mut judge?: boolean
  end

  --- An act outside the sandbox that auto mode let by.
  record Allowed
    --- What it did, in words.
    does: string
    --- What it was given; empty for nothing.
    given: string
    --- How many times auto mode let it by.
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

--- The version of the schema. Raise it with each change of [`SCHEMA`].
local VERSION <const> = 19

--- The schema of a new database. The only steps from an older one are [`MEMORY`], [`NAMES`] and [`MODULES`].
local SCHEMA <const> = [[
CREATE TABLE sessions (id TEXT PRIMARY KEY NOT NULL, cwd TEXT NOT NULL, started INTEGER NOT NULL,
  model TEXT NOT NULL, restarts INTEGER NOT NULL DEFAULT 0, ended INTEGER NOT NULL DEFAULT 1);
CREATE TABLE messages (session TEXT NOT NULL REFERENCES sessions (id), seq INTEGER NOT NULL,
  message TEXT NOT NULL, at INTEGER NOT NULL, model TEXT, PRIMARY KEY (session, seq));
CREATE TABLE outputs (number INTEGER PRIMARY KEY, id TEXT NOT NULL UNIQUE, session TEXT NOT NULL REFERENCES sessions (id),
  tool TEXT NOT NULL, input TEXT NOT NULL, text TEXT NOT NULL, is_error INTEGER NOT NULL, call TEXT, shown TEXT);
CREATE INDEX outputs_by_call ON outputs (session, call);
CREATE VIRTUAL TABLE outputs_fts USING fts5(text, content = 'outputs', content_rowid = 'number', tokenize = 'trigram');
CREATE TRIGGER outputs_indexed AFTER INSERT ON outputs BEGIN
  INSERT INTO outputs_fts (rowid, text) VALUES (new.number, new.text);
END;
CREATE TABLE systems (id INTEGER PRIMARY KEY, digest BLOB NOT NULL UNIQUE, text TEXT NOT NULL);
CREATE TABLE shapes (id INTEGER PRIMARY KEY, digest BLOB NOT NULL UNIQUE, body TEXT NOT NULL);
CREATE TABLE requests (id INTEGER PRIMARY KEY, session TEXT NOT NULL REFERENCES sessions (id), seq INTEGER,
  started INTEGER NOT NULL, ms INTEGER NOT NULL, model TEXT NOT NULL, effort TEXT NOT NULL,
  max_tokens INTEGER NOT NULL, betas TEXT NOT NULL, system INTEGER NOT NULL REFERENCES systems (id),
  place INTEGER NOT NULL REFERENCES systems (id), summary INTEGER NOT NULL, judge INTEGER NOT NULL,
  status INTEGER NOT NULL, error TEXT, served TEXT, stop_reason TEXT, request_id TEXT, headers TEXT NOT NULL,
  input_tokens INTEGER, output_tokens INTEGER, cache_read INTEGER, cache_write_5m INTEGER,
  cache_write_1h INTEGER, context INTEGER GENERATED ALWAYS AS
    (input_tokens + cache_read + cache_write_5m + cache_write_1h) VIRTUAL,
  cost REAL, reply TEXT, shape INTEGER NOT NULL REFERENCES shapes (id), build TEXT, request_headers TEXT,
  first_ms INTEGER,
  cache_miss TEXT GENERATED ALWAYS AS
    (CASE WHEN json_valid(reply) THEN reply ->> '$.diagnostics.cache_miss_reason.type' END) VIRTUAL,
  cache_missed INTEGER GENERATED ALWAYS AS
    (CASE WHEN json_valid(reply) THEN reply ->> '$.diagnostics.cache_miss_reason.cache_missed_input_tokens' END) VIRTUAL);
CREATE INDEX requests_by_session ON requests (session, id);
CREATE TABLE pushed (session TEXT NOT NULL REFERENCES sessions (id), repo TEXT NOT NULL, branch TEXT NOT NULL,
  oid TEXT NOT NULL, PRIMARY KEY (session, repo, branch));
CREATE TABLE allowed (id INTEGER PRIMARY KEY, session TEXT NOT NULL REFERENCES sessions (id), does TEXT NOT NULL,
  given TEXT NOT NULL, times INTEGER NOT NULL DEFAULT 1, UNIQUE (session, does, given));
CREATE TABLE served (session TEXT PRIMARY KEY NOT NULL REFERENCES sessions (id), module TEXT,
  settled INTEGER NOT NULL, open INTEGER NOT NULL, asked TEXT NOT NULL, ending TEXT, archived INTEGER NOT NULL,
  settings TEXT NOT NULL, memory TEXT NOT NULL, used INTEGER NOT NULL, by TEXT NOT NULL);
CREATE TABLE files (session TEXT NOT NULL REFERENCES sessions (id), name TEXT NOT NULL, bytes BLOB NOT NULL, PRIMARY KEY (session, name));
CREATE TABLE logs (session TEXT NOT NULL REFERENCES sessions (id), at INTEGER NOT NULL, bytes BLOB NOT NULL, PRIMARY KEY (session, at));
]]

--- The step from version 16 to version 17.
local MEMORY <const> = "ALTER TABLE served ADD COLUMN memory TEXT NOT NULL DEFAULT ''"

--- The step from version 17 to version 18.
local NAMES <const> = [[
ALTER TABLE served ADD COLUMN used INTEGER NOT NULL DEFAULT 0;
ALTER TABLE served ADD COLUMN by TEXT NOT NULL DEFAULT '';
UPDATE served SET used = coalesce((SELECT max(at) * 1000000 FROM messages WHERE session = served.session),
    (SELECT started * 1000000000 FROM sessions WHERE id = served.session)),
  asked = (SELECT json_group_array(json_object('text', value, 'by', '')) FROM json_each(served.asked));
]]

--- The step from version 18 to version 19. A conversation that an agent service answered (talk) keeps what it has, with the texts that wait.
--- No module has it, because that service had what the agent knew.
local MODULES <const> = [[
CREATE TABLE renewed (session TEXT PRIMARY KEY NOT NULL REFERENCES sessions (id), module TEXT,
  settled INTEGER NOT NULL, open INTEGER NOT NULL, asked TEXT NOT NULL, ending TEXT, archived INTEGER NOT NULL,
  settings TEXT NOT NULL, memory TEXT NOT NULL, used INTEGER NOT NULL, by TEXT NOT NULL);
INSERT INTO renewed SELECT session, iif(talk = '', service, service || ' of an older cosmic'),
  settled, open, asked, ending, archived, settings, memory, used, by FROM served ORDER BY rowid;
DROP TABLE served;
ALTER TABLE renewed RENAME TO served;
]]

--- The conversations that nobody used ([`Sessions.sweep`]).
local UNUSED <const> = [[SELECT session FROM served WHERE module IS NULL AND settings = '{}' AND archived = 0
  AND NOT EXISTS (SELECT 1 FROM files WHERE session = served.session) AND NOT EXISTS (SELECT 1 FROM messages WHERE session = served.session)]]

--- Refuses a database of an older version, in place of each step of [`Sqlite.Handle.migrate`].
local function outdated(_: Sqlite.Handle): (true) | (nil, Failure)
  return nil, Failure.new("an older cosmic made this database, and this one does not read it: move the file away or delete it " ..
      "to start a new one")
end

--- Returns the id of the last reply kept for session `id`, or nil if there is none. The next request names this id
--- for its cache diagnosis. Warm requests (max_tokens 0), summaries, and auto mode requests do not count, so the next
--- request names the reply before them.
function Sessions.last_reply(db: Sqlite.Handle, id: string): string?
  local rows, _ = db:rows([[SELECT reply ->> '$.id' AS reply_id FROM requests
    WHERE session = ?1 AND status = 200 AND max_tokens > 0 AND summary = 0 AND judge = 0 AND json_valid(reply) ORDER BY id DESC LIMIT 1]], { { text = id } })
  local row = (rows or {})[1]
  if row == nil or row:null(1) then return nil end
  return row:text(1)
end

--- Returns the token count (read and written) and message seq of the last request in session `id` that added a
--- message. Returns nil if no such request is kept or it reported no usage.
function Sessions.last_read(db: Sqlite.Handle, id: string): {tokens: integer, seq: integer}?
  local rows, _ = db:rows([[SELECT context + output_tokens, seq FROM requests
    WHERE session = ?1 AND status = 200 AND summary = 0 AND seq IS NOT NULL AND context > 0
    ORDER BY id DESC LIMIT 1]], { { text = id } })
  local row = (rows or {})[1]
  if row == nil or row:null(1) then return nil end
  return { tokens = row:integer(1), seq = row:integer(2) }
end

--- Opens the database at `path`, creating it if needed with owner-only permissions (0600 for the file, 0700 for any
--- directory created). Makes the schema with [`Sqlite.Handle.migrate`], so two runs that create it at once take
--- turns. Refuses a database of another version or another program. Pass `:memory:` for a database that lasts only
--- for this run. Returns nil and a failure on error.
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
  -- Runs in one IMMEDIATE transaction, so another run that opened the database at the same time waits for the lock
  -- and finds the schema ready.
  local steps: mut {Sqlite.Migration} = {}
  for version = 1, VERSION - 3 do
    steps[version] = outdated
  end
  steps[#steps + 1] = MEMORY
  steps[#steps + 1] = NAMES
  steps[#steps + 1] = MODULES
  local migrated, migrate_why = db:migrate(steps, { fresh = SCHEMA })
  if migrated == nil then return refused(migrate_why) end
  -- WAL lets a reader (Host.history, sqlite3) run alongside a writer once the file is known to be ours. A database
  -- busy past the wait may refuse the switch, which is not an error.
  local _, _ = db:wal()
  return db
end

--- Returns whether `text` can be the id of a session: letters, digits, `-` and `_`, of which the
--- first is a letter or a digit. A run also names a file by the id.
function Sessions.is_id(text: string): boolean
  return text:find("^%w[%w_-]*$") ~= nil
end

--- Starts a new session in `cwd` with `model` at `seconds` (Unix time). Its id is `id`, such as the id of the window
--- that shows it, or a new one. Returns the id, or nil and a failure, also if a session has `id` already.
function Sessions.start(db: Sqlite.Handle, cwd: string, model: string, seconds: integer, id?: string): (string) | (nil, Failure)
  if id ~= nil and not Sessions.is_id(id) then
    return nil, Failure.new("not a session's id: " .. id .. " (letters, digits, - and _)")
  end
  local named = id
  if named == nil then
    local made, unmade = Rand.id()
    if made == nil then return nil, unmade end
    named = made
  end
  local ok, why = db:run("INSERT INTO sessions (id, cwd, started, model) VALUES (?1, ?2, ?3, ?4)",
    { { text = named }, { text = cwd }, { integer = seconds }, { text = model } })
  if not ok then return nil, why end
  return named
end

--- Creates a new session in `cwd` with `model` at `seconds` (Unix time), copying session `from` atomically in one
--- transaction. Copies its messages, their images, tool outputs (so an unfinished turn settles the same way), pushed branches, and
--- whether its last turn ended. Returns the new id, or nil and a failure.
function Sessions.fork(db: Sqlite.Handle, from: string, cwd: string, model: string, seconds: integer): (string) | (nil, Failure)
  local made: string? = nil
  local transacted, transact_why = db:transact(function(): (true) | (nil, Failure)
    local id, unnamed = Rand.id()
    if id == nil then return nil, unnamed end
    local ok, why = db:run([[INSERT INTO sessions (id, cwd, started, model, ended)
      SELECT ?5, ?2, ?3, ?4, ended FROM sessions WHERE id = ?1]],
      { { text = from }, { text = cwd }, { integer = seconds }, { text = model }, { text = id } })
    if not ok then return nil, why end
    if db:changes() == 0 then
      return nil, Failure.new("no session " .. from .. " to fork")
    end
    made = id
    for _, copy in ipairs({
        "INSERT INTO messages (session, seq, message, at, model) SELECT ?2, seq, message, at, model FROM messages WHERE session = ?1",
        "INSERT INTO files (session, name, bytes) SELECT ?2, name, bytes FROM files WHERE session = ?1",
        "INSERT INTO pushed (session, repo, branch, oid) SELECT ?2, repo, branch, oid FROM pushed WHERE session = ?1",
        "INSERT INTO allowed (session, does, given, times) SELECT ?2, does, given, times FROM allowed WHERE session = ?1 ORDER BY id" }) do
      local copied, copy_why = db:run(copy, { { text = from }, { text = id } })
      if not copied then return nil, copy_why end
    end
    local outputs, unread = db:rows("SELECT number FROM outputs WHERE session = ?1 ORDER BY number", { { text = from } })
    if outputs == nil then return nil, unread end
    for _, one in ipairs(outputs) do
      local own, undrawn = Rand.id()
      if own == nil then return nil, undrawn end
      local copied, copy_why = db:run("INSERT INTO outputs (id, session, tool, input, text, is_error, call, shown) " ..
          "SELECT ?3, ?2, tool, input, text, is_error, call, shown FROM outputs WHERE number = ?1",
        { { integer = one:integer(1) }, { text = id }, { text = own } })
      if not copied then return nil, copy_why end
    end
    return true
  end)
  if not transacted then return nil, transact_why end
  return assert(made)
end

--- Returns the repositories, branches, and last pushed commits for session `id` (in the same shape as
--- cosmic.agent.github's Forge.pushed). Skips any row whose commit is not a valid object name. Returns nil and a
--- failure if the rows cannot be read.
function Sessions.pushed(db: Sqlite.Handle, id: string): (mut {string: mut {string: string}}) | (nil, Failure)
  local rows, why = db:rows("SELECT repo, branch, oid FROM pushed WHERE session = ?1", { { text = id } })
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

--- Records that session `id` pushed `oid` to `branch` of `repo`, replacing any earlier push there.
function Sessions.keep_push(db: Sqlite.Handle, id: string, repo: string, branch: string, oid: string):
    (true) | (nil, Failure)
  local ok, why = db:run("INSERT OR REPLACE INTO pushed (session, repo, branch, oid) VALUES (?1, ?2, ?3, ?4)",
    { { text = id }, { text = repo }, { text = branch }, { text = oid } })
  if not ok then return nil, why end
  return true
end

--- Returns the actions auto mode allowed in session `id`, oldest first.
function Sessions.allowed(db: Sqlite.Handle, id: string): (mut {Sessions.Allowed}) | (nil, Failure)
  local rows, why = db:rows("SELECT does, given, times FROM allowed WHERE session = ?1 ORDER BY id", { { text = id } })
  if rows == nil then return nil, why end
  local out: mut {Sessions.Allowed} = {}
  for _, row in ipairs(rows) do
    out[#out + 1] = { does = row:text(1), given = row:text(2), times = row:integer(3) }
  end
  return out
end

--- Records that auto mode allowed `does` with `given` in session `id`, incrementing its count if already present.
function Sessions.keep_allowed(db: Sqlite.Handle, id: string, does: string, given: string): (true) | (nil, Failure)
  local ok, why = db:run([[INSERT INTO allowed (session, does, given) VALUES (?1, ?2, ?3)
    ON CONFLICT (session, does, given) DO UPDATE SET times = times + 1]], { { text = id }, { text = does }, { text = given } })
  if not ok then return nil, why end
  return true
end

--- Forgets the actions auto mode allowed in session `id`, once the conversation that asked for them is over.
function Sessions.forget_allowed(db: Sqlite.Handle, id: string): (true) | (nil, Failure)
  local ok, why = db:run("DELETE FROM allowed WHERE session = ?1", { { text = id } })
  if not ok then return nil, why end
  return true
end

--- Appends `message` to session `id` and updates the session's last model to `model` in one transaction. Records `at`
--- (as returned by [`Clock.now_ns`]) as the timestamp, or the current time if `at` is nil. Pass `served` when a reply
--- came from a model other than `model`.
function Sessions.add(db: Sqlite.Handle, id: string, message: Json.Value, model: string, at?: Time.Instant, served?: string): (true) | (nil, Failure)
  local text, why = Json.encode(message)
  if text == nil then return nil, why end
  local transacted, transact_why = db:transact(function(): (true) | (nil, Failure)
    local ok, run_why = db:run([[INSERT INTO messages (session, seq, message, at, model)
      SELECT ?1, coalesce(max(seq), 0) + 1, ?2, ?3, CASE WHEN ?2 ->> '$.role' = 'assistant' THEN ?4 END FROM messages WHERE session = ?1]],
      { { text = id }, { text = text }, { integer = (at or Clock.now_ns()) // Clock.ms(1) }, { text = served or model } })
    if not ok then return nil, run_why end
    return db:run("UPDATE sessions SET model = ?2 WHERE id = ?1", { { text = id }, { text = model } })
  end)
  if not transacted then return nil, transact_why end
  return true
end

--- Returns the id of the newest session in `cwd` that has at least one message, or false if none exists.
function Sessions.latest(db: Sqlite.Handle, cwd: string): (string | false) | (nil, Failure)
  local rows, why = db:rows([[SELECT id FROM sessions s WHERE cwd = ?1
    AND EXISTS (SELECT 1 FROM messages m WHERE m.session = s.id) ORDER BY s.rowid DESC LIMIT 1]], { { text = cwd } })
  if rows == nil then return nil, why end
  local row = rows[1]
  if row == nil then return false end
  return row:text(1)
end

--- Keeps what `served` says, in place of what was kept for its session.
function Sessions.serve(db: Sqlite.Handle, served: Sessions.Served): (true) | (nil, Failure)
  local ending = served.ending
  local asked: mut {Json.Value} = {}
  for i, one in ipairs(served.asked) do
    asked[i] = { text = one.text, by = one.by, later = one.later }
  end
  local module = served.module
  return db:run([[INSERT INTO served (session, module, settled, open, asked, ending, archived, settings, memory, used, by)
    VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11) ON CONFLICT (session) DO UPDATE SET
    module = ?2, settled = ?3, open = ?4, asked = ?5, ending = ?6, archived = ?7, settings = ?8, memory = ?9, used = ?10, by = ?11]],
    { { text = served.id }, if module ~= nil then { text = module } else {} end, { integer = served.settled }, { integer = if served.open then 1 else 0 end },
      { text = assert(Json.encode(Json.array(asked))) }, if ending ~= nil then { text = ending } else {} end, { integer = if served.archived then 1 else 0 end },
      { text = assert(Json.encode_any(served.settings)) }, { text = served.memory }, { integer = served.used }, { text = served.by } })
end

--- Gives session `id` the folder `cwd` and the model `model`.
function Sessions.place(db: Sqlite.Handle, id: string, cwd: string, model: string): (true) | (nil, Failure)
  return db:run("UPDATE sessions SET cwd = ?2, model = ?3 WHERE id = ?1", { { text = id }, { text = cwd }, { text = model } })
end

--- Takes session `id` for this program, and returns what gives it back. While one has it, each other call for it fails, in this
--- program and in others. The session is free again when its program ends. Take it to add to a session. Reading needs no hold.
---
--- The lock is the file `held-ID.lock` beside the database. One in memory has no other program, so each call has the session.
function Sessions.hold(db: Sqlite.Handle, id: string): (function()) | (nil, Failure)
  if db.path == "" then return function() end end
  local path = Fs.dirname(db.path) .. "/held-" .. id .. ".lock"
  local fd, unopened, open_errno = sys.open(path, sys.O_RDWR | sys.O_CREAT, 0x180)
  if fd == nil then return nil, Failure.of_errno(open_errno, unopened, path) end
  local locked, unlocked, errno = sys.flock(fd, "exclusive", 0)
  if not locked then
    local _, _ = sys.close(fd)
    -- A wait of 0 ms for a lock that another one has ends so.
    if errno == sys.ETIMEDOUT then
      return nil, Failure.new("session " .. id .. " is in use by another run")
    end
    return nil, Failure.of_errno(errno, unlocked, path)
  end
  return function()
    -- Nobody takes a session that was deleted.
    if Sessions.model(db, id) == false then local _, _ = sys.unlink(path) end
    local _, _ = sys.close(fd)
  end
end

--- Deletes the conversations of [`cosmic.agent.srv`] that nobody used: they have no setting, text or file, and are not in the archive.
--- One that another program has ([`Sessions.hold`]) stays.
function Sessions.sweep(db: Sqlite.Handle): (true) | (nil, Failure)
  local ids, why = db:map(UNUSED, {}, function(row: Sqlite.Row): string return row:text(1) end)
  if ids == nil then return nil, why end
  for _, id in ipairs(ids) do
    local free, _ = Sessions.hold(db, id)
    if free == nil then continue end
    local _frees <close> = Defer.new(free)
    local deleted, undeleted = db:transact(function(): (true) | (nil, Failure)
      -- Another program can have used it before this one took it.
      local still, unread = db:rows(UNUSED .. " AND session = ?1", { { text = id } })
      if still == nil then return nil, unread end
      if #still == 0 then return true end
      return Sessions.delete(db, id)
    end)
    if deleted == nil then return nil, undeleted end
  end
  return true
end

--- Returns the conversations of [`cosmic.agent.srv`], the oldest first, or only the one of session `id`.
function Sessions.served(db: Sqlite.Handle, id?: string): ({Sessions.Served}) | (nil, Failure)
  return db:map([[SELECT session, module, settled, open, asked, ending, archived, settings, memory, used, by FROM served
    WHERE ?1 IS NULL OR session = ?1 ORDER BY rowid]], { if id ~= nil then { text = id } else {} end }, function(row: Sqlite.Row): Sessions.Served
      local asked: mut {Sessions.Waiting} = {}
      for _, value in ipairs(assert(Json.decode_array(row:text(5)))) do
        local one = Json.object_of(value) or {}
        asked[#asked + 1] = { text = Json.string_of(one["text"]) or "", by = Json.string_of(one["by"]) or "", later = one["later"] == true }
      end
      local settings: mut {string: string} = {}
      for name, value in pairs(assert(Json.decode_object(row:text(8)))) do
        if value is string then settings[name] = value end
      end
      return { id = row:text(1), module = if row:null(2) then nil else row:text(2) end, settled = row:integer(3), open = row:integer(4) == 1, asked = asked,
        ending = if row:null(6) then nil else row:text(6) end, archived = row:integer(7) == 1, settings = settings, memory = row:text(9), used = row:integer(10), by = row:text(11) }
    end)
end

--- Keeps `bytes` as the file `name` of session `id`, in place of what it had.
function Sessions.write_file(db: Sqlite.Handle, id: string, name: string, bytes: string): (true) | (nil, Failure)
  return db:run("INSERT OR REPLACE INTO files (session, name, bytes) VALUES (?1, ?2, ?3)", { { text = id }, { text = name }, Sqlite.blob(bytes) })
end

--- Returns the bytes of the file `name` of session `id`, or false if there is none.
function Sessions.read_file(db: Sqlite.Handle, id: string, name: string): (string | false) | (nil, Failure)
  local row, why = db:one("SELECT bytes FROM files WHERE session = ?1 AND name = ?2", { { text = id }, { text = name } })
  if row ~= nil then return row:bytes(1) end
  if why ~= nil then return nil, why end
  return false
end

--- Returns the names of the files of session `id`, sorted.
function Sessions.files(db: Sqlite.Handle, id: string): ({string}) | (nil, Failure)
  return db:map("SELECT name FROM files WHERE session = ?1 ORDER BY name", { { text = id } }, function(row: Sqlite.Row): string
    return row:text(1)
  end)
end

--- Adds `bytes` to the log of session `id`, whose size is `at` before that.
function Sessions.log(db: Sqlite.Handle, id: string, at: integer, bytes: string): (true) | (nil, Failure)
  return db:run("INSERT INTO logs (session, at, bytes) VALUES (?1, ?2, ?3)", { { text = id }, { integer = at }, Sqlite.blob(bytes) })
end

--- Returns a number that changes when another connection than `db` has written to the database.
function Sessions.version(db: Sqlite.Handle): (integer) | (nil, Failure)
  local row, why = db:one("PRAGMA data_version")
  if row == nil then return nil, why or Failure.new("the database has no version") end
  return row:integer(1)
end

--- Returns the number of bytes in the log of session `id`.
function Sessions.logged(db: Sqlite.Handle, id: string): (integer) | (nil, Failure)
  local row, why = db:one("SELECT at + length(bytes) FROM logs WHERE session = ?1 ORDER BY at DESC LIMIT 1", { { text = id } })
  if row == nil and why ~= nil then return nil, why end
  return if row ~= nil then row:integer(1) else 0 end
end

--- Returns the last bytes that [`Sessions.log`] added to the log of session `id`, or "" if there are none.
function Sessions.log_last(db: Sqlite.Handle, id: string): (string) | (nil, Failure)
  local row, why = db:one("SELECT bytes FROM logs WHERE session = ?1 ORDER BY at DESC LIMIT 1", { { text = id } })
  if row == nil and why ~= nil then return nil, why end
  return if row ~= nil then row:bytes(1) else "" end
end

--- Calls `each` with what each [`Sessions.log`] added to the log of session `id`, the last one first, until it returns false.
function Sessions.log_back(db: Sqlite.Handle, id: string, each: function(bytes: string): boolean): (true) | (nil, Failure)
  local query_opened, unasked = db:query("SELECT bytes FROM logs WHERE session = ?1 ORDER BY at DESC", { { text = id } })
  if query_opened == nil then return nil, unasked end
  local query <close> = query_opened
  while true do
    local row, why = query:next()
    if row == nil then return nil, why end
    if row == false or not each(row:bytes(1)) then return true end
  end
end

--- Returns at most `count` bytes of the log of session `id` from the offset `at`, "" at the end.
function Sessions.log_part(db: Sqlite.Handle, id: string, at: integer, count: integer): (string) | (nil, Failure)
  local query_opened, unasked = db:query([[SELECT at, bytes FROM logs WHERE session = ?1
    AND at >= (SELECT max(at) FROM logs WHERE session = ?1 AND at <= ?2) ORDER BY at]], { { text = id }, { integer = at } })
  if query_opened == nil then return nil, unasked end
  local query <close> = query_opened
  local out: mut {string} = {}
  local left = count
  while left > 0 do
    local row, why = query:next()
    if row == nil then return nil, why end
    if row == false then break end
    local skip = math.max(at - row:integer(1), 0)
    local part = row:bytes(2):sub(skip + 1, skip + left)
    out[#out + 1] = part
    left = left - #part
  end
  return table.concat(out)
end

--- Deletes session `id` with all that was kept for it. It cannot be undone.
function Sessions.delete(db: Sqlite.Handle, id: string): (true) | (nil, Failure)
  return db:transact(function(): (true) | (nil, Failure)
    for _, sql in ipairs({
        "INSERT INTO outputs_fts (outputs_fts, rowid, text) SELECT 'delete', number, text FROM outputs WHERE session = ?1",
        "DELETE FROM outputs WHERE session = ?1", "DELETE FROM messages WHERE session = ?1", "DELETE FROM requests WHERE session = ?1",
        "DELETE FROM pushed WHERE session = ?1", "DELETE FROM allowed WHERE session = ?1", "DELETE FROM served WHERE session = ?1",
        "DELETE FROM logs WHERE session = ?1", "DELETE FROM files WHERE session = ?1",
        "DELETE FROM sessions WHERE id = ?1" }) do
      local done, why = db:run(sql, { { text = id } })
      if done == nil then return nil, why end
    end
    return true
  end)
end

--- Returns the number of messages in session `id`.
function Sessions.count(db: Sqlite.Handle, id: string): (integer) | (nil, Failure)
  local rows, why = db:rows("SELECT count(*) FROM messages WHERE session = ?1", { { text = id } })
  if rows == nil then return nil, why end
  return rows[1]!:integer(1)
end

--- Returns the model that session `id` last used, or false if there is no such session.
function Sessions.model(db: Sqlite.Handle, id: string): (string | false) | (nil, Failure)
  local rows, why = db:rows("SELECT model FROM sessions WHERE id = ?1", { { text = id } })
  if rows == nil then return nil, why end
  local row = rows[1]
  if row == nil then return false end
  return row:text(1)
end

--- Loads session `id` and its messages in order. Returns nil and a failure if the session does not exist.
function Sessions.load(db: Sqlite.Handle, id: string): (Sessions.Loaded) | (nil, Failure)
  local found, why = db:rows("SELECT model, restarts, ended FROM sessions WHERE id = ?1",
    { { text = id } })
  if found == nil then return nil, why end
  local row = found[1]
  if row == nil then return nil, Failure.new("no session " .. id) end
  local texts, rows_why = db:map("SELECT message FROM messages WHERE session = ?1 ORDER BY seq",
    { { text = id } }, function(r: Sqlite.Row): string return r:text(1) end)
  if texts == nil then return nil, rows_why end
  local out: mut {Json.Value} = {}
  for _, t in ipairs(texts) do
    local m, bad = Json.decode(t, { null_value = Json.null })
    if m == nil then return nil, Failure.within(bad, "session " .. id) end
    out[#out + 1] = m
  end
  return { messages = out, model = row:text(1), restarts = row:integer(2), ended = row:integer(3) ~= 0 }
end

--- Returns when session `id` started in Unix seconds, or false if it does not exist. A program can use the
--- id of a deleted session again, so the id and start time together identify a session.
function Sessions.began(db: Sqlite.Handle, id: string): (integer | false) | (nil, Failure)
  local rows, why = db:rows("SELECT started FROM sessions WHERE id = ?1", { { text = id } })
  if rows == nil then return nil, why end
  local row = rows[1]
  if row == nil then return false end
  return row:integer(1)
end

--- Returns the messages of session `id` after seq `after` (0 for all), in order. Returns an empty list if there are
--- no newer messages.
function Sessions.since(db: Sqlite.Handle, id: string, after: integer): ({Sessions.Kept}) | (nil, Failure)
  local rows, why = db:rows("SELECT seq, message, at, model FROM messages WHERE session = ?1 AND seq > ?2 ORDER BY seq",
    { { text = id }, { integer = after } })
  if rows == nil then return nil, why end
  local out: mut {Sessions.Kept} = {}
  for _, row in ipairs(rows) do
    local message, bad = Json.decode(row:text(2), { null_value = Json.null })
    if message == nil then return nil, Failure.within(bad, "session " .. id) end
    table.insert(out, { seq = row:integer(1), message = message, at = row:integer(3) * Clock.ms(1),
      model = if row:null(4) then nil else row:text(4) end })
  end
  return out
end

--- Stores the full output of a tool call in session `id`. Returns its id, or nil and a failure.
function Sessions.output(db: Sqlite.Handle, id: string, o: Sessions.Output): (string) | (nil, Failure)
  local call: Sqlite.Value = if o.call ~= nil then { text = o.call } else {} end
  local own, undrawn = Rand.id()
  if own == nil then return nil, undrawn end
  local ok, why = db:run([[INSERT INTO outputs (session, tool, input, text, is_error, call, id)
    VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)]], { { text = id }, { text = o.tool }, { text = o.input }, { text = o.text },
      { integer = if o.is_error then 1 else 0 end }, call, { text = own } })
  if not ok then return nil, why end
  return own
end

--- Returns the line that says to the model where the whole of a result is that it reads a part of: the output `id`. It
--- goes before the part, so a model that reads only the top does not fetch it again. Printing it whole truncates it
--- again, so the line tells the model to inspect it in the snippet.
function Sessions.pointer(id: string): string
  return "[The whole output is kept as output " .. id .. ": in run, Host.output(\"" .. id ..
    "\") returns its whole text; find or count in it there and print only what you need, since printed whole " ..
    "it is cut again.]\n"
end

--- Returns true if `text` begins with the line of [`Sessions.pointer`] for an output of session `id`.
function Sessions.points(db: Sqlite.Handle, id: string, text: string): (boolean) | (nil, Failure)
  local output = text:match("^%[The whole output is kept as output (%w+):")
  if output == nil then return false end
  local found, why = db:rows("SELECT 1 FROM outputs WHERE session = ?1 AND id = ?2", { { text = id }, { text = output } })
  if found == nil then return nil, why end
  return #found > 0
end

--- Stores `text` as the portion of output `id` that the model read, when less than the full output was shown.
function Sessions.shown(db: Sqlite.Handle, id: string, text: string): (true) | (nil, Failure)
  local answered, answer_why = db:run("UPDATE outputs SET shown = ?2 WHERE id = ?1", { { text = id }, { text = text } })
  if not answered then return nil, answer_why end
  return answered
end

--- Returns the result of tool call `call` in session `id` as the model read it, or false if no output is stored for
--- it.
function Sessions.answer(db: Sqlite.Handle, id: string, call: string): (Sessions.Answer | false) | (nil, Failure)
  local found, why = db:map([[SELECT coalesce(shown, text), is_error FROM outputs
    WHERE session = ?1 AND call = ?2 ORDER BY number DESC LIMIT 1]], { { text = id }, { text = call } },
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

--- Stores request `r` for session `id`, deduplicating its system prompt and what followed it. Returns the request's
--- id, or nil and a failure.
function Sessions.request(db: Sqlite.Handle, id: string, r: Sessions.Request): (integer) | (nil, Failure)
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
      { { text = id }, int(r.seq), { integer = r.started }, { integer = r.ms }, { text = r.model },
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

--- Records how many times session `id`'s last turn was restarted and whether it ended for good.
function Sessions.mark(db: Sqlite.Handle, id: string, restarts: integer, ended: boolean): (true) | (nil, Failure)
  local answered, answer_why = db:run("UPDATE sessions SET restarts = ?2, ended = ?3 WHERE id = ?1",
    { { text = id }, { integer = restarts }, { integer = if ended then 1 else 0 end } })
  if not answered then return nil, answer_why end
  return answered
end

--- Returns the text of a user's message, or "" if it holds tool results.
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

--- Returns the id of the first session (in any directory, excluding forks) whose first prompt contains `mark`, or
--- false if none matches. A program can tag its opening prompts with a mark to find those sessions later.
function Sessions.marked(db: Sqlite.Handle, mark: string): (string | false) | (nil, Failure)
  local found, why = db:map([[SELECT session FROM messages WHERE seq = 1 AND instr(message, ?1) > 0
    ORDER BY rowid LIMIT 1]], { { text = mark } }, function(r: Sqlite.Row): string
      return r:text(1)
    end)
  if not found then return nil, why end
  local session = found[1]
  if session == nil then return false end
  return session
end

--- Returns the newest `n` sessions in `cwd`, newest first, without the conversations of [`cosmic.agent.srv`] that have no text yet.
function Sessions.list(db: Sqlite.Handle, cwd: string, n: integer): ({Sessions.Summary}) | (nil, Failure)
  local answered, answer_why = db:map([[SELECT s.id, datetime(s.started, 'unixepoch', 'localtime'), s.model,
      (SELECT count(*) FROM messages m WHERE m.session = s.id),
      coalesce((SELECT message FROM messages m WHERE m.session = s.id AND m.seq = 1), '{}'),
      coalesce((SELECT sum(cost) FROM requests r WHERE r.session = s.id), 0.0),
      coalesce((SELECT context FROM requests r WHERE r.session = s.id AND context IS NOT NULL
        AND summary = 0 AND judge = 0 ORDER BY id DESC LIMIT 1), 0)
    FROM sessions s WHERE s.cwd = ?1 AND (EXISTS (SELECT 1 FROM messages m WHERE m.session = s.id)
      OR NOT EXISTS (SELECT 1 FROM served v WHERE v.session = s.id AND v.module IS NULL)) ORDER BY s.rowid DESC LIMIT ?2]],
    { { text = cwd }, { integer = n } }, function(r: Sqlite.Row): Sessions.Summary
      return { id = r:text(1), started = r:text(2), model = r:text(3), messages = r:integer(4),
        first = words(r:text(5)), cost = r:number(6), context = r:integer(7) }
    end)
  if not answered then return nil, answer_why end
  return answered
end

--- Returns the text of a tool result's content: a string, or the text of its blocks.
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

--- Converts one content block into a part.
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

--- Splits `messages` (in the API format returned by [`Sessions.load`]) into parts: text, thinking, tool calls, and
--- tool results.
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
