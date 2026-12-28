--- Stores what a whole-tree check found in a file so an unchanged file costs nothing on the next `cosmic check .` run
--- (`lexed` and `translated` in [`internal.build.tree_checks`]).
---
--- The memo is the [`check_memo`] table in the build-directory database (`translate_check` in
--- [`internal.build.paths`]). Each row holds a check `kind`, a key, and the text the check produced for the file. The
--- key is the SHA-256 of a salt, the dialect, and the SHA-256 of the file's bytes, so a changed file, a changed
--- check, or a different dialect each misses. The [`salt`] is the SHA-256 of the code that produced the result: the
--- bytecode of the named modules, every module they load, and the core whose bindings they call (by its bytes on CI,
--- and by its declarations elsewhere; see [`check_memo.core_name`]). Any edit to that code therefore misses existing
--- rows.
---
--- The memo is an optimization and is never required: a failed read or write is a miss, and the check runs normally.
--- Each run is one transaction, from [`prepare`] to [`finish`]. Each row records the number of the last run of its
--- kind that used it. A whole run drops rows not used in the last 8 runs. This keeps the table from growing with each
--- edit while letting an edit and revert (such as a probe, a bisect, or a branch switch and back) reuse its prior
--- rows. A whole run also drops rows for any kind not listed in `kinds`, so a branch that lacks a kind drops rows
--- created by another branch.
---
--- Checkouts on a host share their rows through `checks.db` in the `build` directory of [`Fs.cache_dir`], beside
--- shared compiles ([`internal.build.shared_compiles`]). A fresh worktree then checks only what no sibling has
--- checked. A shared row is stored under both its key and the checking code ([`check_memo.code_of`]): the bytecode of
--- every module in the import closure of [`internal.build.fix`] and the core (as [`check_memo.core_name`] names it),
--- taken from the running tool rather than from the lists that salts use. A row therefore applies only in a checkout
--- with the same checking code, whatever a salt leaves out. A kind marked `key` is stored under its key alone, which
--- names its own code ([`check_memo.own_salt`]). A kind marked `none` is not shared. A run shares rows only after
--- [`check_memo.share`] sets the code (`share_checks` in [`internal.build.tree_checks`] calls it for a `cosmic fix`
--- run over the whole cosmic tree). Until then, it shares nothing.
---
--- When a checkout's own memo lacks a key, the run looks it up in the shared file and keeps it locally. When a kind
--- finishes, the run writes to the shared file in one short transaction. It writes only the rows it made itself (or
--- took from main's passing checks with the same code, or for the C analyzer with the same files that start it:
--- [`internal.build.landed`]) and the rows it took from the shared file. It never writes a row that its own memo
--- supplied, because an earlier tool with other code may have made that row. The shared file is in write-ahead mode
--- and a run reads it one row at a time, so runs in different checkouts never wait on each other's checks. A row that
--- no run has made or taken for `kept_ns` is dropped, and past `kept_bytes` the least recently used rows are dropped
--- first. The shared file's location ([`check_memo.shared_path`]) stays in the cache directory whether or not
--- `COSMIC_BUILD_CACHE` moves the compiles, so CI, which moves them, keeps these apart (internal/ci/checks_seal.tl).
--- When `COSMIC_BUILD_CACHE` is `0`, a run shares no rows, just as a test worker does not.
local artifact = require("internal.build.artifact")
local Clock = require("cosmic.clock")
local CodeWalk = require("internal.build.code_walk")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Log = require("cosmic.log")
local Sqlite = require("cosmic.sqlite")
local shared_sqlite = require("internal.build.shared_sqlite")
local Store = require("cosmic.store")
local Failure = require("cosmic.failure")
local _ = require("internal.build.reads.all")
local sys = require("cosmic.sys")

local record check_memo
  --- Creates the table in `db` if it does not exist, numbers this run of `kind` one past the last, and begins the
  --- run's transaction unless `within` is true (meaning it runs inside a transaction another kind began). Returns
  --- whether it succeeded. Raises if `kinds` does not list `kind`, because another kind's run would drop its rows.
  prepare: function(db: Sqlite.Handle, kind: string, within?: boolean): boolean, string
  --- Returns the text stored under `key` for `kind` and marks it used, or nil on a miss.
  get: function(db: Sqlite.Handle, kind: string, key: string): string?
  --- Stores `value` under `key` for `kind` and marks it used.
  put: function(db: Sqlite.Handle, kind: string, key: string, value: string)
  --- Marks the rows of `kind` that this run used with the run's number, drops rows not used in the last 8 runs and
  --- rows of any kind not in `kinds`, and commits unless `within` is true (another kind commits the transaction). A
  --- `partial` run that judged only some files drops no rows; the remaining rows belong to the next full run.
  finish: function(db: Sqlite.Handle, kind: string, partial?: boolean, within?: boolean)
  --- Returns the path to `checks.db` in the cache directory's `build` directory, where checkouts share rows, reading
  --- `environment` (defaults to the process environment). Returns nil if `COSMIC_BUILD_CACHE` is `0` or there is no
  --- cache directory.
  shared_path: function(environment?: {string:string}): string?
  --- Returns the checking-code digest that shared rows are stored under: a digest of the bytecode of every module in
  --- the import closure of [`internal.build.fix`] and of `core`, which names the tool's core
  --- ([`check_memo.core_name`]). It reads the tool's `imports` rows through `reads` (defaults to the running tool).
  --- It hashes bytecode rather than source: a tool built by another compiler from the same source is different code.
  --- Returns nil and an error message if the tool cannot provide the code (a module it holds has no bytecode to read,
  --- or a query fails).
  code_of: function(core: string, reads?: Reads): string?, string

  --- Lookups that [`check_memo.code_of`] and [`check_memo.salt_of`] use to read a tool. Each field (`requires`,
  --- `bytecode`, `holds` and `source`) returns the same results as the function of that name in [`cosmic.store`].
  record Reads
    requires: function(name: string): ({string}) | (nil, Failure)
    bytecode: function(name: string): (string) | (nil, Failure)
    holds: function(name: string): (boolean) | (nil, Failure)
    source: function(name: string): (string) | (nil, Failure)
  end
  --- Shares rows through the file at `path` instead of the default, creating the file if it is missing. Passing nil
  --- for `path` disables sharing. `sharing` sets the code that rows are stored under ([`check_memo.code_of`]) and the
  --- byte limit (defaults to `kept_bytes`). Returns true if the file is open, or false and an error message if not.
  --- Refuses a file that is a link, owned by another user, or writable by others, as with shared compiles.
  share: function(path: string?, sharing?: Sharing): boolean, string

  --- Settings passed to [`check_memo.share`] for shared rows.
  record Sharing
    code: string
    kept_bytes?: integer
  end
  --- Returns the key for a file with the given `dialect` and `bytes` under `salt`.
  key: function(salt: string, dialect: string, bytes: string): string
  --- Returns the SHA-256 digest of the code that produces a result and of `version` (the format of what a check
  --- stores). Each module in `files` (a non-declaration `.tl` file, or a directory ending in `/` whose files form one
  --- module, such as lang/check/) contributes the bytecode of itself and every module it loads transitively, as the
  --- running tool holds them. Any other file (a declaration, a C header, or a module the tool does not hold)
  --- contributes its bytes under `root`, with an unreadable file counting as empty. If the tool cannot name the code,
  --- returns a unique salt so no row matches. Every salt also includes the running core, whose bindings the code
  --- calls, as [`check_memo.core_name`] names it. The digest of each module list is cached for the process once read:
  --- the running tool does not change.
  salt: function(root: string, files: {string}, version: string): string
  --- Computes [`check_memo.salt`] using `reads` ([`check_memo.Reads`]) and `core` instead of the running tool,
  --- without caching the digest.
  salt_of: function(root: string, files: {string}, version: string, core: string, reads: Reads): string
  --- Returns a salt of `version` and the bytecode of `modules` alone, as held by `reads` (defaults to the running
  --- tool), excluding what `modules` load and the core. Use this for a result that another program made and proved,
  --- under a key that spells out everything that program was given: what `modules` load only fills in that key, so a
  --- fault that changes the key's text changes the key. If the tool cannot name one of `modules`, returns a unique
  --- salt.
  own_salt: function(modules: {string}, version: string, reads?: Reads): string
  --- Returns the SHA-256 digest of `version` and the sources of `modules` and every module they require transitively,
  --- using the `imports` and `source_hash` data in the projection `db`. This hashes the code that produces a result
  --- by its import closure rather than by a file list, which misses modules loaded transitively. A module not held by
  --- the projection counts by its name alone. Returns nil and an error message if the projection cannot be read.
  closure_salt: function(db: Sqlite.Handle, modules: {string}, version: string): string?, string
  --- When `on` is true, holds no transaction open on a checkout's memo while a run checks for the rest of this
  --- process: [`prepare`] begins no transaction, each write waits in memory, and [`finish`] writes a kind's rows in
  --- one short transaction only if the file is free (dropping them otherwise). Use this for a narrowed
  --- `cosmic fix <paths>` running beside a full run whose transaction holds the file's write lock for minutes: it
  --- neither waits on that run nor makes it wait.
  buffer_writes: function(on: boolean)
  --- Returns how a salt names the running core, using `digest` for the digest of the core's exact bytes. Returns nil
  --- if `digest` returns nil (the tool cannot be read). On CI (`GITHUB_ACTIONS` is `true`), or when
  --- `COSMIC_CORE_SALT` is `bytes`, uses those bytes: what lands is checked against the exact core. Elsewhere, uses
  --- its declarations (`declared`): the global declarations (lang/prelude.d.tl and lang/stdlib.d.tl, as the tool
  --- carries them) here, and each binding module's declaration as each salt's closure holds it, falling back to its
  --- bytes if the tool carries no such text. A rebuild of the core that changes no declaration therefore keeps every
  --- row: CI sees a change to what a binding does behind the same declaration, while a local run does not. Reads
  --- variables from `environment` (defaults to the process environment).
  core_name: function(digest: function(): string?, environment?: {string: string}): string?
  --- Encodes `rows` (lists of fields) into one string, and decodes them back.
  encode: function(rows: {{string}}): string
  decode: function(text: string): {{string}}
end

local log = Log.new("cosmic")

--- An open shared file, holding the code its rows are stored under, its byte limit, and the rows this process used or
--- wrote that have not yet been written to it (indexed by kind, then key).
local record Shared
  db: Sqlite.Handle
  path: string
  code: string
  kept_bytes: integer
  owed: mut {string: mut {string: string}}
  mut bounded: boolean
end

--- The shared rows' table, named by its format's version.
local shared_table <const> = "check_memo_v1"

--- Retention time for an unused shared row, matching shared compiles.
local kept_ns <const> = shared_sqlite.KEPT_NS

--- Maximum bytes of shared rows kept (about forty full states of cosmic's own tree).
local kept_bytes <const> = 64 * 1024 * 1024

--- How long a statement waits on another run's write to the shared file: each write is one short transaction.
local shared_wait_ns <const> = Clock.seconds(2)

--- What a kind's rows are shared under: the code that checks and the key, the key alone, or nothing (not shared).
local enum Held
  "code"
  "key"
  "none"
end

--- Every check kind with a memo, and how checkouts share its rows. A row of any other kind belongs to a removed
--- check.
local kinds: {string: Held} = {
  -- Clang's own verdict, whose key names all it stands on (internal.build.c).
  ["analysis"] = "key",
  ["c"] = "code", ["example"] = "code", ["laid"] = "code", ["laid-c"] = "code", ["links"] = "code", ["markers"] = "code",
  ["scan"] = "code", ["tree-run"] = "code",
  -- Its rows hold all of a file's comment text, too much to share (internal.build.fix.read_memo).
  ["read"] = "none",
}

--- Returns the names in `kinds` as a JSON array for `json_each`.
local function listed_kinds(): string
  local quoted: mut {string} = {}
  for kind in pairs(kinds) do
    quoted[#quoted + 1] = '"' .. kind .. '"'
  end
  return "[" .. table.concat(quoted, ",") .. "]"
end

local shared: Shared? = nil

--- Returns the code that shared rows of `kind` are stored under in `open`, or an empty string for a kind stored under
--- its key alone.
local function code_for(open: Shared, kind: string): string
  return if kinds[kind] == "key" then "" else open.code end
end

--- Returns true if checkouts share the rows of `kind`.
local function is_shared(kind: string): boolean
  return kinds[kind] == "code" or kinds[kind] == "key"
end

--- The keys of each kind that [`check_memo.get`] found in a checkout's memo during this run. [`check_memo.finish`]
--- keeps them by marking them used at once in one statement, instead of writing each row on read, which is most of
--- the cost of a run of hits.
local found_keys: mut {string: mut {string}} = {}

--- The number of runs of a kind that an unused row outlives. An edit and revert, or a few branch switches, still find
--- the row.
local kept_runs <const> = 8

--- The current run number for each kind, one past the last row's run number ([`check_memo.prepare`]).
local run_of: mut {string: integer} = {}

--- Whether writes wait in memory for [`check_memo.finish`] ([`check_memo.buffer_writes`]), and the rows of each kind
--- that wait, by key.
local buffering = false
local waiting: mut {string: mut {string: string}} = {}

--- The default time a statement on a checkout's memo waits for a lock, matching [`Sqlite`]'s own default.
local default_wait_ns <const> = Clock.seconds(60)

function check_memo.buffer_writes(on: boolean)
  buffering = on
end

--- Writes `value` at `key` of `kind` in the checkout's memo `db`, marked used by this run, or keeps it waiting for
--- [`check_memo.finish`] while writes are buffered.
local function write_row(db: Sqlite.Handle, kind: string, key: string, value: string)
  local rows = waiting[kind]
  if rows ~= nil then
    rows[key] = value
    return
  end
  local _, _ = db:run("INSERT OR REPLACE INTO check_memo (kind, key, value, used) VALUES (?1, ?2, ?3, ?4)",
    { { text = kind }, { text = key }, { text = value }, { integer = run_of[kind] or 1 } })
end

function check_memo.shared_path(environment?: {string:string}): string?
  local value: string?
  if environment ~= nil then
    value = environment["COSMIC_BUILD_CACHE"]
  else
    value = Env.read("COSMIC_BUILD_CACHE")
  end
  if value == "0" then return nil end
  local dir, _ = Fs.cache_dir("build", { environment = environment })
  if dir == nil then return nil end
  return dir .. "/checks.db"
end

--- Lookups for reading the running tool.
local TOOL <const>: check_memo.Reads = { requires = Store.requires, bytecode = Store.bytecode, holds = Store.holds,
  source = Store.source }

--- Returns sorted parts for `roots` and every module they transitively require, using `reads`. Each part contains a
--- module's name and the SHA-256 of its bytecode; a declaration uses its text, and a core binding uses `-`. Returns
--- nil and an error message if a module the tool holds has neither bytecode nor text to read, or if a query fails.
local function closure_parts(reads: check_memo.Reads, roots: {string}): {string}?, string
  local names, trouble = CodeWalk.walk(roots, function(name: string): ({string}) | (nil, Failure)
    local needs, why = reads.requires(name)
    if needs == nil then return nil, Failure.new(name .. ": " .. tostring(why)) end
    return needs
  end)
  if names == nil then return nil, tostring(trouble) end
  local parts: mut {string} = {}
  for _, name in ipairs(names) do
    local code, code_trouble = reads.bytecode(name)
    local part = "-"
    if code ~= nil then
      part = Hash.hex_sha256(code)
    else
      -- A name that the tool holds as neither a module nor a declaration is a core binding, covered by the core's
      -- name. A held name with no bytecode is a declaration of a core binding and uses its text. A held name with no
      -- readable text either (a module that does not inflate) names no code.
      local held, held_trouble = reads.holds(name)
      if held == nil then return nil, name .. ": " .. tostring(held_trouble) end
      if held then
        local text, _ = reads.source(name)
        if text == nil then return nil, name .. ": " .. tostring(code_trouble) end
        part = "declared " .. Hash.hex_sha256(text)
      end
    end
    parts[#parts + 1] = name .. " " .. part
  end
  return parts, ""
end

function check_memo.code_of(core: string, reads?: check_memo.Reads): string?, string
  local parts, trouble = closure_parts(reads or TOOL, { "internal.build.fix" })
  if parts == nil then return nil, trouble end
  local all: mut {string} = {}
  for _, part in ipairs(parts) do
    all[#all + 1] = part
  end
  all[#all + 1] = "core " .. core
  return Hash.hex_sha256(table.concat(all, "\n")), ""
end

--- Returns true if `path` is a regular file owned by this user that no one else can write, without following links,
--- and false with an error message otherwise. This matches [`internal.build.shared_compiles`], because rows are
--- trusted as written.
local function private(path: string): boolean, string
  local st, trouble = sys.lstat(path)
  if st == nil then return false, path .. ": " .. trouble end
  if st.kind == "link" then return false, path .. ": a symbolic link" end
  if st.kind ~= "file" then return false, path .. ": not a file" end
  if st.uid ~= sys.getuid() then return false, path .. ": owned by another user" end
  if (st.mode & 0x12) ~= 0 then return false, path .. ": writable by its group or others" end
  return true, ""
end

--- Mends the shared file at `path` after failure `why` ([`shared_sqlite.mend`]) and logs the result. A run that
--- continues without the file for any other reason logs nothing.
local function mend(path: string, why: string)
  local said = shared_sqlite.mend(path, why)
  if said == "" then return end
  log:complain("check: shared results: " .. why .. said .. "; checking without them")
end

function check_memo.share(path: string?, sharing?: check_memo.Sharing): boolean, string
  local open = shared
  if open ~= nil then
    local _, _ = open.db:close()
    shared = nil
  end
  if path == nil or sharing == nil then return false, "" end
  -- Creates the file with mode 0600 before SQLite opens it. If the file already exists, `private` checks it.
  local fd, create_trouble, number = sys.open(path, sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL, 0x180)
  if fd ~= nil then
    local _, _ = sys.close(fd)
  elseif number ~= sys.EEXIST then
    return false, path .. ": " .. create_trouble
  end
  local held, held_trouble = private(path)
  if not held then return false, held_trouble end
  local db, trouble = shared_sqlite.open(path, function(handle: Sqlite.Handle): boolean, string
    local made, made_trouble = handle:exec("CREATE TABLE IF NOT EXISTS " .. shared_table .. " (code TEXT NOT NULL, " ..
        "kind TEXT NOT NULL, key TEXT NOT NULL, value TEXT NOT NULL, used_ns INTEGER NOT NULL, " ..
        "PRIMARY KEY (code, kind, key)) WITHOUT ROWID")
    if not made then return false, tostring(made_trouble) end
    return true, ""
  end, shared_wait_ns)
  if db == nil then
    mend(path, trouble)
    return false, trouble
  end
  shared = { db = db, path = path, code = sharing.code, kept_bytes = sharing.kept_bytes or kept_bytes, owed = {}, bounded = false }
  return true, ""
end

--- Closes the shared file and stops using it if a statement on it failed with `why` and the file is damaged, so the
--- next run finds it emptied ([`shared_sqlite.mend`]). Any other failure, such as a lock error, is treated as a miss
--- and the file stays open.
local function falter(open: Shared, why: Failure)
  if why.code ~= Sqlite.CORRUPT and why.code ~= Sqlite.NOTADB then return end
  local _, _ = open.db:close()
  shared = nil
  mend(open.path, open.path .. ": " .. tostring(why))
end

--- Notes that this run made the row of `kind` under `key`, or took it from the shared file, for [`settle`] to write
--- there.
local function owe(kind: string, key: string, value: string)
  local open = shared
  if open == nil or not is_shared(kind) then return end
  local rows: mut {string: string} = open.owed[kind] or {}
  open.owed[kind] = rows
  rows[key] = value
end

--- Writes the rows of `kind` that this process owes the shared file, stamped with `now_ns`. Once per process, also
--- drops rows past their age and past the bytes kept. Returns true if every statement succeeds, or false and the
--- failure.
local function settle(open: Shared, kind: string, now_ns: integer): boolean, Failure?
  local db = open.db
  local keys: mut {string} = {}
  local rows = open.owed[kind] or {}
  for key in pairs(rows) do
    keys[#keys + 1] = key
  end
  table.sort(keys)
  for _, key in ipairs(keys) do
    local ok, why = db:run("INSERT OR REPLACE INTO " .. shared_table .. " (code, kind, key, value, used_ns) " ..
        "VALUES (?1, ?2, ?3, ?4, ?5)",
      { { text = code_for(open, kind) }, { text = kind }, { text = key }, { text = rows[key] or "" }, { integer = now_ns } })
    if not ok then return false, why end
  end
  if open.bounded then return true, nil end
  open.bounded = true
  local aged, aged_why = db:run("DELETE FROM " .. shared_table .. " WHERE used_ns < ?1",
    { { integer = now_ns - kept_ns } })
  if not aged then return false, aged_why end
  local bounded, bounded_why = db:run("DELETE FROM " .. shared_table .. " WHERE (code, kind, key) IN (SELECT code, kind, " ..
      "key FROM (SELECT code, kind, key, sum(length(CAST(code AS BLOB)) + length(CAST(kind AS BLOB)) + " ..
      "length(CAST(key AS BLOB)) + length(CAST(value AS BLOB))) OVER (ORDER BY used_ns DESC, code, kind, key) " ..
      "AS held FROM " .. shared_table .. ") WHERE held > ?1)", { { integer = open.kept_bytes } })
  if not bounded then return false, bounded_why end
  return true, nil
end

--- The handles this process has already checked for an old memo table ([`check_memo.prepare`]).
local drop_tried: mut {Sqlite.Handle: boolean} = {}

function check_memo.prepare(db: Sqlite.Handle, kind: string, within?: boolean): boolean, string
  assert(kinds[kind] ~= nil, "check_memo: `kinds` does not list the kind " .. kind)
  -- The memo needs rowids so lookups walk an index of keys alone. A table without rowids stores each row's value in
  -- its key. Because a `read` row is about 28 kB, thousands of lookups in a run each read hundreds of pages. The memo
  -- is a cache, so drop that table. This check runs once per handle without waiting. If another run holds the file,
  -- this run treats it as a miss instead of waiting.
  if drop_tried[db] ~= true then
    drop_tried[db] = true
    local schema, _ = db:rows("SELECT sql FROM sqlite_schema WHERE type = 'table' AND name = 'check_memo'")
    local first = if schema ~= nil then schema[1] else nil end
    if first ~= nil and first:text(1):find("WITHOUT ROWID", 1, true) ~= nil then
      db:busy_timeout(0)
      local dropped, drop_trouble = db:run("DROP TABLE check_memo")
      db:busy_timeout(default_wait_ns)
      if not dropped then return false, tostring(drop_trouble) end
    end
  end
  local made, made_trouble = db:run(
    "CREATE TABLE IF NOT EXISTS check_memo (kind TEXT NOT NULL, key TEXT NOT NULL, value TEXT NOT NULL, " ..
      "used INTEGER NOT NULL, UNIQUE (kind, key))")
  if not made then
    return false, tostring(made_trouble)
  end
  -- Read the last run number from an index. Without the index, the query scans every row of the kind and its stored
  -- text, which takes a fifth of a second in a tree of a thousand files.
  local indexed, index_trouble = db:run("CREATE INDEX IF NOT EXISTS check_memo_used ON check_memo (kind, used)")
  if not indexed then
    return false, tostring(index_trouble)
  end
  -- `used` is the number of the last run that used a row. Rows written before runs were numbered hold 0 or 1.
  local last, last_trouble = db:rows("SELECT coalesce(max(used), 0) FROM check_memo WHERE kind = ?1",
    { { text = kind } })
  if last == nil then
    return false, tostring(last_trouble)
  end
  local row = last[1]
  run_of[kind] = (if row ~= nil then row:integer(1) else 0 end) + 1
  found_keys[kind] = {}
  if buffering then
    waiting[kind] = {}
    return true, ""
  end
  if within == true then return true, "" end
  -- One transaction for a run's lookups and writes: a commit for each of a
  -- thousand files is most of the cost of a memo.
  local answered, answer_why = db:run("BEGIN")
  if not answered then return false, tostring(answer_why) end
  return answered, ""
end

function check_memo.get(db: Sqlite.Handle, kind: string, key: string): string?
  local pending = waiting[kind]
  local written = if pending ~= nil then pending[key] else nil end
  if written ~= nil then return written end
  local rows, _ = db:rows("SELECT value FROM check_memo WHERE kind = ?1 AND key = ?2",
    { { text = kind }, { text = key } })
  local row = if rows ~= nil then rows[1] else nil end
  if row == nil then
    local open = shared
    if open == nil or not is_shared(kind) then return nil end
    local found, why = open.db:rows("SELECT value FROM " .. shared_table ..
        " WHERE code = ?1 AND kind = ?2 AND key = ?3", { { text = code_for(open, kind) }, { text = kind }, { text = key } })
    if found == nil then
      falter(open, why)
      return nil
    end
    local sibling = found[1]
    if sibling == nil then return nil end
    local taken = sibling:text(1)
    write_row(db, kind, key, taken)
    owe(kind, key, taken)
    return taken
  end
  local value = row:text(1)
  local keys = found_keys[kind] or {}
  keys[#keys + 1] = key
  found_keys[kind] = keys
  -- Not owed to the shared file, because the tool that wrote the row may have run different code than this tool.
  return value
end

--- Returns the row of `kind` at `key` without modifying state, or nil if absent. Unlike [`check_memo.get`], it does
--- not mark the row used and does not check the shared file, so use it to re-read a row this run has already read or
--- written.
function check_memo.peek(db: Sqlite.Handle, kind: string, key: string): string?
  local pending = waiting[kind]
  local written = if pending ~= nil then pending[key] else nil end
  if written ~= nil then return written end
  local rows, _ = db:rows("SELECT value FROM check_memo WHERE kind = ?1 AND key = ?2",
    { { text = kind }, { text = key } })
  local row = if rows ~= nil then rows[1] else nil end
  return if row ~= nil then row:text(1) else nil end
end

function check_memo.put(db: Sqlite.Handle, kind: string, key: string, value: string)
  write_row(db, kind, key, value)
  owe(kind, key, value)
end

function check_memo.finish(db: Sqlite.Handle, kind: string, partial?: boolean, within?: boolean)
  local run = run_of[kind] or 1
  local pending = waiting[kind]
  waiting[kind] = nil
  -- Buffered writes use their own transaction, acquired immediately or skipped if another run holds a long
  -- transaction. With nothing to write and nothing found, no transaction is started. If the lock is held, the
  -- checkout's rows wait for the next run, while the shared file still receives its owed rows under its own lock.
  local began = false
  local skip = false
  if pending ~= nil then
    local found = found_keys[kind]
    if next(pending) == nil and (found == nil or #found == 0) then
      skip = true
    else
      db:busy_timeout(0)
      local begun, _ = db:exec("BEGIN IMMEDIATE")
      db:busy_timeout(default_wait_ns)
      skip = not begun
    end
  end
  if pending ~= nil and not skip then
    began = true
    local keys: mut {string} = {}
    for key in pairs(pending) do
      keys[#keys + 1] = key
    end
    table.sort(keys)
    for _, key in ipairs(keys) do
      write_row(db, kind, key, pending[key] or "")
    end
  end
  if not skip then
    local quoted: mut {string} = {}
    for i, key in ipairs(found_keys[kind] or {}) do
      quoted[i] = '"' .. (key:gsub('[%c"\\]', function(c: string): string
        return string.format("\\u%04x", c:byte()!)
      end)) .. '"'
    end
    local _, _ = db:run("UPDATE check_memo SET used = ?3 WHERE kind = ?1 AND key IN (SELECT value FROM json_each(?2))",
      { { text = kind }, { text = "[" .. table.concat(quoted, ",") .. "]" }, { integer = run } })
    if partial ~= true then
      local _, _ = db:run("DELETE FROM check_memo WHERE kind = ?1 AND used <= ?2",
        { { text = kind }, { integer = run - kept_runs } })
      local _, _ = db:run("DELETE FROM check_memo WHERE kind NOT IN (SELECT value FROM json_each(?1))",
        { { text = listed_kinds() } })
    end
    if began or within ~= true then
      local _, _ = db:run("COMMIT")
    end
  end
  found_keys[kind] = nil
  run_of[kind] = nil
  local open = shared
  if open == nil then return end
  -- Use one short transaction on the shared file, which another checkout's run may be reading. Anything that fails to
  -- write is a miss for the next run, never a failure of this run.
  local begun, begin_why = open.db:exec("BEGIN IMMEDIATE")
  if begun then
    local settled, settle_why = settle(open, kind, Clock.now_ns())
    local _, _ = open.db:exec(if settled then "COMMIT" else "ROLLBACK" end)
    if settle_why ~= nil then falter(open, settle_why) end
  else
    falter(open, begin_why)
  end
  open.owed[kind] = nil
end

function check_memo.key(salt: string, dialect: string, bytes: string): string
  return Hash.hex_sha256(salt .. "\0" .. dialect .. "\0" .. Hash.hex_sha256(bytes))
end

--- Returns the module name for a file path in the tree: `lang/check/` and [`lang/check/init.tl`] both return
--- [`lang.check`]. Returns nil for a file that is not a module, such as a declaration or a file in another language.
local function module_of(file: string): string?
  local path = if file:sub(-1) == "/" then file:sub(1, -2) else file end
  if file:sub(-1) ~= "/" then
    if file:match("%.d%.tl$") ~= nil or file:match("%.tl$") == nil then return nil end
    path = path:sub(1, -4)
  end
  path = path:gsub("/init$", "")
  return (path:gsub("/", "."))
end

--- The core name that [`check_memo.core_name`] uses when not naming the core by its bytes: the digest of the global
--- declarations carried by the tool, read once.
local declared_read = false
local declared_name: string? = nil
local function declared(): string?
  if not declared_read then
    declared_read = true
    local prelude, _ = Store.source("lang.prelude")
    local stdlib, _ = Store.source("lang.stdlib")
    if prelude ~= nil and stdlib ~= nil then
      declared_name = "declared " .. Hash.hex_sha256(Hash.hex_sha256(prelude) .. "\0" .. Hash.hex_sha256(stdlib))
    end
  end
  return declared_name
end

function check_memo.core_name(digest: function(): string?, environment?: {string: string}): string?
  local function get(name: Env.Name): string?
    if environment ~= nil then return environment[name] end
    return Env.read(name)
  end
  -- Read the digest even when it is not used, so an unreadable tool names no core here either.
  local bytes = digest()
  if bytes == nil then return nil end
  if get("GITHUB_ACTIONS") == "true" or get("COSMIC_CORE_SALT") == "bytes" then
    return bytes
  end
  -- A tool that carries no declarations of the globals (a test's closure store) names its core by its bytes.
  return declared() or bytes
end

--- The digest of the running core's exact bytes, which are its bindings, read once, or nil if the tool cannot read
--- them.
local core_read = false
local core_digest: string? = nil
local function tool_core(): string?
  if not core_read then
    core_read = true
    local core, _ = artifact.trusted_core()
    if core ~= nil then core_digest = Hash.hex_sha256(core.bytes) end
  end
  return core_digest
end

--- Cached code digest for each list of modules read from the running tool in this process, keyed by the joined module
--- names. The tool does not change while it runs.
local coded: mut {string: string} = {}

--- Count of salts that could not name their code, used to make each one distinct.
local unnamed = 0

--- Returns the salt for the tool read through `tool`, with `core` naming its core (or nil if the core cannot be
--- named). If `memo` is given, it caches the digest of each module list.
local function salted(root: string, files: {string}, version: string, tool: check_memo.Reads, core: string?,
                      memo?: mut {string: string}): string
  local parts: mut {string} = {}
  local modules: mut {string} = {}
  for _, file in ipairs(files) do
    local name = module_of(file)
    local held = false
    if name ~= nil then
      local holds, _ = tool.holds(name)
      held = holds == true
    end
    if name ~= nil and held then
      modules[#modules + 1] = name
    else
      local text, _ = Fs.read(root .. "/" .. file)
      parts[#parts + 1] = file .. "\0" .. Hash.hex_sha256(text or "")
    end
  end
  table.sort(modules)
  if #modules > 0 then
    local joined = table.concat(modules, " ")
    local digest = if memo ~= nil then memo[joined] else nil end
    if digest == nil then
      local code, _ = closure_parts(tool, modules)
      if code ~= nil then
        digest = Hash.hex_sha256(table.concat(code, "\n"))
        if memo ~= nil then memo[joined] = digest end
      else
        unnamed = unnamed + 1
        digest = "unnamed " .. tostring(Clock.now_ns()) .. " " .. tostring(unnamed)
      end
    end
    parts[#parts + 1] = "code " .. joined .. " " .. digest
  end
  -- Every check's code calls the core's bindings, so the core names the code as the bytecode does
  -- ([`check_memo.core_name`]).
  if core == nil then
    unnamed = unnamed + 1
    core = "unnamed " .. tostring(Clock.now_ns()) .. " " .. tostring(unnamed)
  end
  parts[#parts + 1] = "core " .. core
  parts[#parts + 1] = version
  return Hash.hex_sha256(table.concat(parts, "\0"))
end

function check_memo.salt(root: string, files: {string}, version: string): string
  return salted(root, files, version, TOOL, check_memo.core_name(tool_core), coded)
end

function check_memo.salt_of(root: string, files: {string}, version: string, core: string, reads: check_memo.Reads): string
  return salted(root, files, version, reads, core)
end

function check_memo.own_salt(modules: {string}, version: string, reads?: check_memo.Reads): string
  local tool = reads or TOOL
  local parts: mut {string} = { version }
  for _, name in ipairs(modules) do
    local code, _ = tool.bytecode(name)
    if code ~= nil then
      parts[#parts + 1] = name .. " " .. Hash.hex_sha256(code)
    else
      unnamed = unnamed + 1
      parts[#parts + 1] = "unnamed " .. tostring(Clock.now_ns()) .. " " .. tostring(unnamed)
    end
  end
  return Hash.hex_sha256(table.concat(parts, "\0"))
end

function check_memo.closure_salt(db: Sqlite.Handle, modules: {string}, version: string): string?, string
  -- Query by name so only the closure's rows are read from the projection.
  local names, walk_trouble = CodeWalk.walk(modules, function(name: string): ({string}) | (nil, Failure)
    local rows, trouble = db:rows("SELECT requires FROM imports WHERE path = ?1", { { text = name } })
    if rows == nil then return nil, trouble end
    local required: mut {string} = {}
    for i, row in ipairs(rows) do
      required[i] = row:text(1)
    end
    return required
  end)
  if names == nil then return nil, "reading the imports: " .. tostring(walk_trouble) end
  local parts: mut {string} = {}
  for _, name in ipairs(names) do
    local rows, trouble = db:rows("SELECT hex(source_hash) FROM modules WHERE path = ?1", { { text = name } })
    if rows == nil then return nil, "reading the modules: " .. tostring(trouble) end
    local row = rows[1]
    parts[#parts + 1] = name .. "=" .. (if row ~= nil then row:text(1) else "" end)
  end
  parts[#parts + 1] = version
  return Hash.hex_sha256(table.concat(parts, "\0")), ""
end

local ESCAPES <const>: {string: string} = { ["\\"] = "\\\\", ["\t"] = "\\t", ["\n"] = "\\n", ["\r"] = "\\r" }
local UNESCAPES <const>: {string: string} = { ["\\"] = "\\", t = "\t", n = "\n", r = "\r" }

function check_memo.encode(rows: {{string}}): string
  local lines: mut {string} = {}
  for _, row in ipairs(rows) do
    local fields: mut {string} = {}
    for i, field in ipairs(row) do
      fields[i] = (field:gsub("[\\\t\n\r]", ESCAPES))
    end
    lines[#lines + 1] = table.concat(fields, "\t")
  end
  return table.concat(lines, "\n")
end

function check_memo.decode(text: string): {{string}}
  local rows: mut {{string}} = {}
  if text == "" then
    return rows
  end
  -- Use plain finds and unescape only lines that contain `\\`. A run decodes the memo of every file in the tree,
  -- where pattern matching and per-field substitution are most of the cost.
  local size = #text
  local at = 1
  -- Position of the next `\\`, searched again only once a line passes it, so a memo with no `\\` is searched once.
  local escape = text:find("\\", 1, true) or (size + 1)
  -- Position of the next tab, tracked like the escape position, so a line without a tab does not search the rest of
  -- the text.
  local tab = text:find("\t", 1, true) or (size + 1)
  while at <= size + 1 do
    local stop = text:find("\n", at, true) or (size + 1)
    if escape < at then escape = text:find("\\", at, true) or (size + 1) end
    local escaped = escape < stop
    local fields: mut {string} = {}
    local from = at
    while true do
      if tab < from then tab = text:find("\t", from, true) or (size + 1) end
      local last = if tab < stop then tab - 1 else stop - 1 end
      local field = text:sub(from, last)
      if escaped then field = (field:gsub("\\(.)", UNESCAPES)) end
      fields[#fields + 1] = field
      if last + 1 >= stop then break end
      from = last + 2
    end
    rows[#rows + 1] = fields
    at = stop + 1
  end
  return rows
end

return check_memo
