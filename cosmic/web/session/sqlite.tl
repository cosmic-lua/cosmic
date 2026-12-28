--- The SQLite store for [`cosmic.web.session`]. Session data stays on the server under an unguessable id, keeping its
--- size and contents from the browser. Sessions are revocable: logout revokes the session, and [`destroy_subject`]
--- ends every session of a user.
---
---     local db = assert(Sqlite.open("app.db", { writable = true }))
---     local store = assert(SessionSqlite.store(db))
---
--- The id is 256 random bits from the system's entropy source ([`Rand.entropy`]), and the cookie holds only that id.
--- Because the unguessable id is the credential, nothing needs signing. The table stores the SHA-256 of the id, so a
--- copy of the database (such as a backup or an injection) holds no live cookie. Session data is stored as plaintext
--- JSON.
---
--- Each session also has a 96-bit random public id that is not a credential and survives regeneration. An app can
--- list a user's sessions ([`SessionSqlite.list`]) and end one by public id ([`SessionSqlite.destroy_id`]) without
--- exposing a cookie. This supports a "your devices" page with a label per session ([`Handle:label`]) and when and
--- where each was last seen. Last-seen updates only when `seen_interval_ns` is set, at most once per interval for a
--- session, after a request that read or saved it.
---
--- **Sqlite blocks the thread.** A session query runs inside the handler's task, and no other connection is served
--- while it runs. A point lookup or insert on a WAL database takes microseconds, which a handler can afford. An fsync
--- on a slow disk, a lock held by another process (`busy_timeout`, 250 ms here, blocks the whole server) or a large
--- delete is what hurts. To avoid that, the store reads only by primary key, writes only when a request changed the
--- session, and bounds its sweep of expired rows. Use one handle for the app, and put sessions in their own file if
--- another process writes the database. A save is one transaction that never yields, so it is atomic against other
--- requests in this process and two requests that change different keys both land.
--- @public

-- Queries stay on the serving thread. With 50,000 sessions in a file, 99 in 100 loads and saves take under 0.5 ms,
-- less than a worker hand-over costs. About 1 in 1,000 saves checkpoints the WAL and takes about 15 ms.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local Login = require("cosmic.web.login")
local Rand = require("cosmic.rand")
local Session = require("cosmic.web.session")
local Sqlite = require("cosmic.sqlite")

local record SessionSqlite
  --- What [`SessionSqlite.store`] takes; every field is optional.
  record Options
    --- The table's name, a plain identifier ("web_sessions").
    table?: string
    --- The least time between two opportunistic sweeps of expired rows, run
    --- after a save, in nanoseconds (600 seconds). It counts in whole
    --- seconds: a fraction is dropped.
    sweep_interval_ns?: integer
    --- The most rows one sweep deletes (500).
    sweep_limit?: integer
    --- Set journal mode WAL and a 250 ms busy timeout on the handle
    --- (true); false leaves the connection as it is.
    configure?: boolean
    --- Minimum interval in nanoseconds between recording a session's last-seen time and client address for
    --- [`SessionSqlite.list`] (nil: not recorded). Must be at least one second; fractions of a second are dropped.
    --- Each update is a write, so a client that polls every second costs one write per interval, not per request.
    seen_interval_ns?: integer
  end

  --- A session as [`SessionSqlite.list`] shows it: never its token.
  record Info
    --- The public id, for [`SessionSqlite.destroy_id`]: not a credential.
    id: string
    --- The users that match this session, each once: the subject bound by [`Handle:bind_subject`], then the
    --- [`Web.oidc`] `sub` and [`Web.passkeys`] user handle in base64url. Empty for a session with no user.
    subjects: {string}
    --- Its label ([`Handle:label`]), or nil.
    label?: string
    --- When it began, in seconds since the epoch.
    created: integer
    --- When it ends, in seconds since the epoch.
    expires: integer
    --- When it was last seen, in seconds since the epoch; nil if never seen (`seen_interval_ns` unset).
    seen_at?: integer
    --- The client address it was last seen from; nil if never seen, "" if the address was not known.
    seen_from?: string
  end

  --- What [`SessionSqlite.list`] takes; every field is optional.
  record ListOptions
    --- Only the sessions of this user, by any of [`Info.subjects`].
    subject?: string
    --- The most sessions listed (100).
    limit?: integer
  end

end

--- What a store made here remembers beside what [`Session.Store`] holds.
local record Backing
  db: Sqlite.Handle
  table: string
  sweep_interval: integer
  sweep_limit: integer
  seen_interval?: integer
  mut swept: integer
end

--- Weakly keyed by store so each backing is collected with its store.
local backings: mut {Session.Store:Backing} = setmetatable({}, { __mode = "k" })

local function backing(store: Session.Store): Backing
  local found = backings[store]
  if found == nil then
    error("session: not a store made by SessionSqlite.store", 3)
  end
  return found
end

local ID_BYTES <const> = 32
--- The length of an id as text: 32 bytes in unpadded base64url.
local ID_CHARS <const> = 43
--- The bytes of a public id, 16 characters in base64url.
local PUBLIC_BYTES <const> = 12

--- SQL expressions for a session's subjects: the app's bound `subject` column and each login's subject extracted from
--- `data`. Extracting from `data` keeps login and logout in sync with the row. Rows with invalid JSON cannot be
--- loaded by a request and match no login.
local SUBJECTS: mut {string} = { "subject" }
for _, path in ipairs(Login.SUBJECT_PATHS) do
  SUBJECTS[#SUBJECTS + 1] = ("CASE WHEN json_valid(data) THEN json_extract(data, '%s') END"):format(path)
end

--- Returns a SQL condition matching sessions for the user in parameter `n`. Each arm has an index ([`migrate`]).
local function is_subject(n: integer): string
  local arms: mut {string} = {}
  for i, sql in ipairs(SUBJECTS) do
    arms[i] = ("%s = ?%d"):format(sql, n)
  end
  return "(" .. table.concat(arms, " OR ") .. ")"
end

local function hash_of(id: string): Sqlite.Value
  return { blob = Hash.sha256(id) }
end

--- Whether `token` can be an id this store made.
local function is_id(token: string): boolean
  if #token ~= ID_CHARS then return false end
  local bytes, _ = Codec.unbase64url(token)
  return bytes ~= nil
end

--- Deletes up to `limit` rows that expired at or before `now`.
local function delete_expired(store: Backing, now: integer, limit: integer): (integer) | (nil, Failure)
  local ok, why = store.db:run(("DELETE FROM %s WHERE id_hash IN (SELECT id_hash FROM %s WHERE expires <= ?1 LIMIT ?2)"):
      format(store.table, store.table), { { integer = now }, { integer = limit } })
  if not ok then return nil, Failure.within(why, "sessions") end
  return store.db:changes()
end

--- Deletes up to `limit` expired sessions (default: the store's `sweep_limit`) and returns the number deleted. Use
--- this for a timed lifespan task; saves sweep on their own every `sweep_interval_ns`. `now` is the time in seconds
--- since the epoch.
function SessionSqlite.sweep(store: Session.Store, now: integer, limit?: integer): (integer) | (nil, Failure)
  local b = backing(store)
  return delete_expired(b, now, limit or b.sweep_limit)
end

--- Revokes every session matching `subject` in any of [`Info.subjects`] ("sign out everywhere", such as after a
--- password change) and returns the number revoked. `subject` is a key passed to `bind_subject`, a `sub`, or a user
--- handle in base64url. If a user has several identifiers, call this with each so no session is missed.
function SessionSqlite.destroy_subject(store: Session.Store, subject: string): (integer) | (nil, Failure)
  local b = backing(store)
  local ok, why = b.db:run(("DELETE FROM %s WHERE %s"):format(b.table, is_subject(1)),
    { { text = subject } })
  if not ok then return nil, Failure.within(why, "sessions") end
  return b.db:changes()
end

--- Runs `work` in an IMMEDIATE transaction ([`Sqlite.Handle.transact`]). Commits when `work` returns true, and rolls
--- back when `work` returns nil or raises. Inside an existing transaction on the same handle, this runs as a
--- savepoint and holds only the locks the outer `BEGIN` took.
local function immediate(db: Sqlite.Handle, work: function(): (true) | (nil, Failure)): (true) | (nil, Failure)
  return db:transact(work, "immediate")
end

--- A new id.
local function new_id(): (string) | (nil, Failure)
  local bytes, why = Rand.entropy(ID_BYTES)
  if bytes == nil then return nil, Failure.within(why, "no entropy for a session id") end
  return Codec.base64url(bytes)
end

--- A new public id.
local function new_public_id(): (string) | (nil, Failure)
  local bytes, why = Rand.entropy(PUBLIC_BYTES)
  if bytes == nil then return nil, Failure.within(why, "no entropy for a session's public id") end
  return Codec.base64url(bytes)
end

--- The columns a row is read with, in the order [`find`] reads them.
local COLUMNS <const> = "data, created, expires, subject, label, seen_at, seen_from, public_id"

--- The row for `token` that has not expired, or false.
local function find(store: Backing, token: string, now: integer): (Sqlite.Row | false) | (nil, Failure)
  if not is_id(token) then return false end
  local rows, why = store.db:rows(
    ("SELECT %s FROM %s WHERE id_hash = ?1 AND expires > ?2"):
      format(COLUMNS, store.table), { hash_of(token), { integer = now } })
  if rows == nil then return nil, Failure.within(why, "sessions") end
  local row = rows[1]
  if row == nil then return false end
  return row
end

--- The values a row's JSON holds; nil for text that is not an object.
local function values_of(text: string): mut {string: Json.Value}?
  local value, _ = Json.decode_object(text, { max_depth = Session.MAX_DEPTH, null_value = Json.null })
  if value == nil then return nil end
  local out: mut {string: Json.Value} = {}
  for key, entry in pairs(value) do
    out[key] = entry
  end
  return out
end

local function load_session(self: Session.Store, token: string, now: integer,
                            _cookie: string): (Session.Data | false) | (nil, Failure)
  local store = backing(self)
  local row, why = find(store, token, now)
  if row == nil then return nil, why end
  if row == false then return false end
  local values = values_of(row:text(1))
  if values == nil then return false end
  local seen_at: integer? = if row:kind(6) == "integer" then row:integer(6) else nil end
  return { values = values, created = row:integer(2), expires = row:integer(3), seen_at = seen_at }
end

--- The text in column `i` of `row`, or nil where it is NULL.
local function text_or_nil(row: Sqlite.Row, i: integer): string?
  if row:kind(i) == "text" then return row:text(i) end
  return nil
end

--- `text` as a value to bind, NULL for nil.
local function text_value(text: string?): Sqlite.Value
  if text ~= nil then return { text = text } end
  return {}
end

--- `n` as a value to bind, NULL for nil.
local function integer_value(n: integer?): Sqlite.Value
  if n ~= nil then return { integer = n } end
  return {}
end

--- Applies `changes` to `values`.
local function apply(values: {string: Json.Value}, changes: Session.Changes): {string: Json.Value}
  local out: mut {string: Json.Value} = {}
  if changes.cleared ~= true then
    for key, value in pairs(values) do
      out[key] = value
    end
  end
  for key, value in pairs(changes.set) do
    out[key] = value
  end
  for _, key in ipairs(changes.removed) do
    out[key] = nil
  end
  return out
end

local function save_session(self: Session.Store, previous: string, data: Session.Data,
                            changes: Session.Changes, now: integer, _cookie: string): (string) | (nil, Failure)
  local store = backing(self)
  -- The id the session is saved under when it was given a new one.
  local minted: mut {string} = {}
  -- No yield occurs between the first read and the commit, so requests in this process cannot interleave and other
  -- processes meet SQLite's lock. The transaction begins IMMEDIATE to take the write lock before reading, so the busy
  -- timeout waits for it. A deferred transaction that reads first and then hits a concurrent write fails immediately
  -- with SQLITE_BUSY_SNAPSHOT, bypassing the busy timeout.
  local ok, why = immediate(store.db, function(): (true) | (nil, Failure)
    local found, find_why = find(store, previous, now)
    if found == nil then return nil, find_why end
    local row: Sqlite.Row? = nil
    if found ~= false then row = found end
    -- A session revoked while this request ran is not revived with what
    -- the request saw: only what it changed is kept.
    local base: {string: Json.Value} = {}
    local created = data.created
    local subject = changes.subject
    local label = changes.label
    local seen_at: integer? = nil
    local seen_from: string? = nil
    local public_id: string? = nil
    if row ~= nil then
      base = values_of(row:text(1)) or {}
      if changes.regenerated ~= true then created = row:integer(2) end
      if subject == nil then subject = text_or_nil(row, 4) end
      if label == nil then label = text_or_nil(row, 5) end
      if row:kind(6) == "integer" then seen_at = row:integer(6) end
      seen_from = text_or_nil(row, 7)
      public_id = text_or_nil(row, 8)
    end
    if label == "" then label = nil end
    local text, encode_why = Json.encode(apply(base, changes), { max_depth = Session.MAX_DEPTH })
    if text == nil then return nil, Failure.within(encode_why, "cannot encode the session") end
    -- A row without a public id was written by an earlier version running
    -- beside this one after the migration: it gets one at its next save.
    if public_id == nil then
      local fresh, public_why = new_public_id()
      if fresh == nil then return nil, public_why end
      public_id = fresh
    end
    if row ~= nil and changes.regenerated ~= true then
      local answered, answer_why = store.db:run(
        ("UPDATE %s SET data = ?2, subject = ?3, touched = ?4, expires = ?5, label = ?6, public_id = ?7 " ..
          "WHERE id_hash = ?1"):format(store.table),
        { hash_of(previous), { text = text }, text_value(subject), { integer = now }, { integer = data.expires },
          text_value(label), { text = public_id } })
      if not answered then return nil, answer_why end
      return true
    end
    local id, id_why = new_id()
    if id == nil then return nil, id_why end
    minted[1] = id
    if row ~= nil then
      local gone, gone_why = store.db:run(("DELETE FROM %s WHERE id_hash = ?1"):format(store.table),
        { hash_of(previous) })
      if not gone then return nil, gone_why end
    end
    -- A regenerated session keeps its public id, label and last-seen: it
    -- is the same session under a new credential.
    local answered, answer_why = store.db:run(
      ("INSERT INTO %s (id_hash, data, subject, created, touched, expires, label, seen_at, seen_from, public_id) " ..
        "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)"):format(store.table),
      { hash_of(id), { text = text }, text_value(subject), { integer = created }, { integer = now },
        { integer = data.expires }, text_value(label), integer_value(seen_at), text_value(seen_from),
        { text = public_id } })
    if not answered then return nil, answer_why end
    return true
  end)
  if not ok then return nil, Failure.within(why, "sessions") end
  if now - store.swept >= store.sweep_interval then
    store.swept = now
    -- A failed sweep costs a later one, not this request.
    local _, _ = delete_expired(store, now, store.sweep_limit)
  end
  return minted[1] or previous
end

local function destroy_session(self: Session.Store, token: string): (true) | (nil, Failure)
  local store = backing(self)
  if not is_id(token) then return true end
  local ok, why = store.db:run(("DELETE FROM %s WHERE id_hash = ?1"):format(store.table),
    { hash_of(token) })
  if not ok then return nil, Failure.within(why, "sessions") end
  return true
end

local function seen_session(self: Session.Store, token: string, data: Session.Data, now: integer, from: string)
  local store = backing(self)
  local interval = store.seen_interval
  if interval == nil or not is_id(token) then return end
  local last = data.seen_at
  if last ~= nil and now - last < interval then return end
  -- The guard keeps two requests that loaded the same old note from both
  -- writing; a failure costs the note, not the request.
  local _, _ = store.db:run(
    ("UPDATE %s SET seen_at = ?2, seen_from = ?3 WHERE id_hash = ?1 AND (seen_at IS NULL OR seen_at <= ?4)"):
      format(store.table), { hash_of(token), { integer = now }, { text = from }, { integer = now - interval } })
end

--- The info of the session in `row`, read with [`INFO_COLUMNS`].
local function info_of(row: Sqlite.Row): SessionSqlite.Info
  local seen_at: integer? = if row:kind(5) == "integer" then row:integer(5) else nil end
  local subjects: mut {string} = {}
  local had: mut {string: boolean} = {}
  for i = 1, #SUBJECTS do
    local subject = text_or_nil(row, 6 + i)
    if subject ~= nil and had[subject] == nil then
      had[subject] = true
      subjects[#subjects + 1] = subject
    end
  end
  return { id = row:text(1), subjects = subjects, label = text_or_nil(row, 2), created = row:integer(3),
    expires = row:integer(4), seen_at = seen_at, seen_from = text_or_nil(row, 6) }
end

--- The columns [`info_of`] reads, in its order.
local INFO_COLUMNS <const> = "public_id, label, created, expires, seen_at, seen_from, " .. table.concat(SUBJECTS, ", ")

--- Returns up to `limit` sessions that have not expired at `now`, either all sessions or one user's. Orders most
--- recently seen first, falling back to creation time for sessions never seen. Never includes tokens; each entry has
--- its public id for [`SessionSqlite.destroy_id`]. Reads every live row (or every row for the user), so use it on a
--- list page rather than on every request. `now` is the time in seconds since the epoch.
function SessionSqlite.list(store: Session.Store, now: integer, opts?: SessionSqlite.ListOptions): ({SessionSqlite.Info}) | (nil, Failure)
  local b = backing(store)
  local o: SessionSqlite.ListOptions = opts or {}
  local params: mut {Sqlite.Value} = { { integer = now } }
  -- A row an earlier version wrote after the migration has no public id
  -- until its next save, and cannot be shown or ended by one.
  local where = "expires > ?1 AND public_id IS NOT NULL"
  local subject = o.subject
  if subject ~= nil then
    params[#params + 1] = { text = subject }
    where = where .. " AND " .. is_subject(2)
  end
  local limit = o.limit or 100
  if limit < 1 then error("session: limit is a number of sessions, at least 1", 2) end
  params[#params + 1] = { integer = limit }
  local rows, why = b.db:rows(
    ("SELECT %s FROM %s WHERE %s ORDER BY coalesce(seen_at, created) DESC, created DESC, public_id LIMIT ?%d"):
      format(INFO_COLUMNS, b.table, where, #params), params)
  if rows == nil then return nil, Failure.within(why, "sessions") end
  local out: mut {SessionSqlite.Info} = {}
  for _, row in ipairs(rows) do
    out[#out + 1] = info_of(row)
  end
  return out
end

--- Returns the session info for `token` as [`SessionSqlite.list`] shows it, or false if no live session matches. Pass
--- `token` from [`Handle:id`] so a page can mark the request's own session. `now` is the time in seconds since the
--- epoch.
function SessionSqlite.info(store: Session.Store, token: string, now: integer): (SessionSqlite.Info | false) | (nil, Failure)
  local b = backing(store)
  if not is_id(token) then return false end
  local rows, why = b.db:rows(("SELECT %s FROM %s WHERE id_hash = ?1 AND expires > ?2 AND public_id IS NOT NULL"):
      format(INFO_COLUMNS, b.table), { hash_of(token), { integer = now } })
  if rows == nil then return nil, Failure.within(why, "sessions") end
  local row = rows[1]
  if row == nil then return false end
  return info_of(row)
end

--- `sql` and `params` narrowed to the sessions of `subject`, where given.
local function scoped(sql: string, params: {Sqlite.Value}, subject?: string): string, {Sqlite.Value}
  if subject == nil then return sql, params end
  local out: mut {Sqlite.Value} = {}
  for _, value in ipairs(params) do
    out[#out + 1] = value
  end
  out[#out + 1] = { text = subject }
  return sql .. " AND " .. is_subject(#out), out
end

--- Revokes the session with public id `id` (from [`SessionSqlite.list`]), for "forget this device", and returns 0 or 1.
--- Because `id` is not secret, check that the user may end the session first. Alternatively, pass `subject` (any of
--- that user's [`Info.subjects`]) to revoke it only if it belongs to that user.
function SessionSqlite.destroy_id(store: Session.Store, id: string, subject?: string): (integer) | (nil, Failure)
  local b = backing(store)
  local sql, params = scoped(("DELETE FROM %s WHERE public_id = ?1"):format(b.table), { { text = id } }, subject)
  local ok, why = b.db:run(sql, params)
  if not ok then return nil, Failure.within(why, "sessions") end
  return b.db:changes()
end

--- Sets the label of the session with public id `id` to `text`, or clears it when `text` is "" (for renaming a device
--- from a list). Returns 0 or 1. Raises if [`Handle:label`] refuses `text`. Pass `subject` (any of a user's
--- [`Info.subjects`]) to update only a session belonging to that user.
function SessionSqlite.label(store: Session.Store, id: string, text: string, subject?: string): (integer) | (nil, Failure)
  local b = backing(store)
  if type(text) ~= "string" or #text > Session.MAX_LABEL or not utf8.len(text) then
    error("session: a label is UTF-8 text no longer than Session.MAX_LABEL (" .. tostring(Session.MAX_LABEL) .. ")", 2)
  end
  local sql, params = scoped(("UPDATE %s SET label = ?2 WHERE public_id = ?1"):format(b.table),
    { { text = id }, text_value(if text == "" then nil else text end) }, subject)
  local ok, why = b.db:run(sql, params)
  if not ok then return nil, Failure.within(why, "sessions") end
  return b.db:changes()
end

--- Columns added by [`migrate`] to tables created before public ids and last-seen existed, with their SQL types.
local ADDED <const>: {{string}} = {
  { "label", "TEXT" }, { "seen_at", "INTEGER" }, { "seen_from", "TEXT" }, { "public_id", "TEXT" },
}

--- Creates the table or upgrades an older one: adds missing columns, assigns a public id to rows without one, and
--- indexes public ids and login subjects. Runs in one IMMEDIATE transaction so two processes opening the file at once
--- do not both alter it.
local function migrate(db: Sqlite.Handle, name: string): (true) | (nil, Failure)
  return immediate(db, function(): (true) | (nil, Failure)
    local ok, why = db:exec(([[
CREATE TABLE IF NOT EXISTS %s (
  id_hash BLOB PRIMARY KEY,
  data TEXT NOT NULL,
  subject TEXT,
  created INTEGER NOT NULL,
  touched INTEGER NOT NULL,
  expires INTEGER NOT NULL,
  label TEXT,
  seen_at INTEGER,
  seen_from TEXT,
  public_id TEXT
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS %s_expires ON %s (expires);
CREATE INDEX IF NOT EXISTS %s_subject ON %s (subject) WHERE subject IS NOT NULL;]]):
        format(name, name, name, name, name))
    if not ok then return nil, why end
    local columns, columns_why = db:rows(("PRAGMA table_info(%s)"):format(name))
    if columns == nil then return nil, columns_why end
    local have: mut {string: boolean} = {}
    for _, column in ipairs(columns) do
      have[column:text(2)] = true
    end
    for _, added in ipairs(ADDED) do
      local column, kind = assert(added[1]), assert(added[2])
      if have[column] == nil then
        local altered, alter_why = db:exec(("ALTER TABLE %s ADD COLUMN %s %s"):format(name, column, kind))
        if not altered then return nil, alter_why end
      end
    end
    local bare, bare_why = db:rows(("SELECT id_hash FROM %s WHERE public_id IS NULL"):format(name))
    if bare == nil then return nil, bare_why end
    for _, row in ipairs(bare) do
      local public_id, public_why = new_public_id()
      if public_id == nil then return nil, public_why end
      local set, set_why = db:run(("UPDATE %s SET public_id = ?2 WHERE id_hash = ?1"):format(name),
        { { blob = row:blob(1) }, { text = public_id } })
      if not set then return nil, set_why end
    end
    local done, done_why = db:exec(("CREATE UNIQUE INDEX IF NOT EXISTS %s_public_id ON %s (public_id)"):format(name, name))
    if not done then return nil, done_why end
    -- Older versions stored the logged-in user in `subject`, which would still match that user after another login.
    -- Clear those entries once before creating the login indexes; afterward, `subject` is treated as the app's
    -- binding even if it matches a login. Any `subject` written by an older process running alongside this one stays
    -- until the session ends.
    local newest, newest_why = db:rows("SELECT 1 FROM sqlite_schema WHERE type = 'index' AND name = ?1 COLLATE NOCASE", { { text = name .. "_login_1" } })
    if newest == nil then return nil, newest_why end
    if #newest == 0 then
      for i = 2, #SUBJECTS do
        local cleared, clear_why = db:run(("UPDATE %s SET subject = NULL WHERE subject = %s"):format(name, assert(SUBJECTS[i])))
        if not cleared then return nil, clear_why end
      end
    end
    for i = 2, #SUBJECTS do
      local indexed, index_why = db:exec(("CREATE INDEX IF NOT EXISTS %s_login_%d ON %s (%s)"):format(
        name, i - 1, name, assert(SUBJECTS[i])))
      if not indexed then return nil, index_why end
    end
    return true
  end)
end

--- Opens the table (created if missing) on `db`, a writable handle, and
--- sets WAL and a 250 ms busy timeout unless
--- `configure` is false. A table an earlier version made gains the
--- columns of public ids, labels and last-seen, and each of its sessions
--- a public id, once, at the first open; a binding that names who is logged
--- in, as an earlier version's login made, goes, since the login finds the
--- session. Nil and a [`Failure`] when the table
--- cannot be made. Raises for a table name that is not a plain
--- identifier, which is put in SQL.
function SessionSqlite.store(db: Sqlite.Handle, opts?: SessionSqlite.Options): (Session.Store) | (nil, Failure)
  local o: SessionSqlite.Options = opts or {}
  local name = o.table or "web_sessions"
  if name:match("^[A-Za-z_][A-Za-z0-9_]*$") == nil then
    error("session: the table name must be an identifier (letters, digits, '_')", 2)
  end
  if o.configure ~= false then
    -- A memory database stays as it is.
    local switched, mode_why = db:wal()
    if not switched then return nil, Failure.within(mode_why, "sessions") end
    db:busy_timeout(Clock.ms(250))
  end
  local sweep_interval_ns, seen_interval_ns = o.sweep_interval_ns, o.seen_interval_ns
  if sweep_interval_ns ~= nil and sweep_interval_ns < 0 then
    error("session: sweep_interval_ns is a number of nanoseconds, at least 0", 2)
  end
  if seen_interval_ns ~= nil and seen_interval_ns < Clock.seconds(1) then
    error("session: seen_interval_ns is a number of nanoseconds, at least a second", 2)
  end
  local seen_interval = if seen_interval_ns ~= nil then seen_interval_ns // Clock.seconds(1) else nil end
  local ok, why = migrate(db, name)
  if not ok then return nil, Failure.within(why, "sessions") end
  local store: Session.Store = {
    load = load_session, save = save_session, destroy = destroy_session, revocable = true, on_server = true,
    seen = if seen_interval ~= nil then seen_session else nil end,
  }
  backings[store] = { db = db, table = name, sweep_interval = if sweep_interval_ns ~= nil then sweep_interval_ns // Clock.seconds(1) else 600 end,
    sweep_limit = o.sweep_limit or 500, seen_interval = seen_interval, swept = 0 }
  return store
end

return SessionSqlite
