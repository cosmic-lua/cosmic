--- A memo of what a whole-tree check found in one file, so that a file that has
--- not changed costs nothing on the next run of `cosmic check .`
--- ([`internal.build.tree_checks`]'s `lexed` and `translated`).
---
--- A memo is one table of a database, [`check_memo`], in the build directory
--- ([`internal.build.paths`]'s `translate_check`). A row is a `kind` of check, a key and
--- the text the check made of the file. The key is the SHA-256 of a salt, the
--- dialect and the SHA-256 of the file's bytes, so a changed file, a changed
--- check and another dialect each miss. The salt is the SHA-256 of the
--- code that made the result ([`salt`]): the bytecode of the modules it names
--- and of every module they load, and the core whose bindings they call (on CI
--- by its bytes, elsewhere by its declarations: [`check_memo.core_name`]), so no
--- edit to that code leaves a row.
---
--- A memo is an optimization and never required: a read or write that fails
--- is a miss, and the check runs. A run is one transaction, from [`prepare`]
--- to [`finish`]. A row holds the number of the last run of its kind that used it,
--- and a whole run drops the rows the last 8 runs did not use, so the
--- table does not grow with each edit, and an edit then a revert (a probe, a
--- bisect, a branch switch and back) finds the rows it had. It drops at
--- once the rows of a kind that `kinds` does not list, which no check asks for:
--- a branch that lacks a kind drops the rows another branch made of it.
---
--- The checkouts of a host share their rows through `checks.db` in
--- [`Fs.cache_dir`]'s `build` directory, beside the compiles they share
--- ([`internal.build.shared_compiles`]), so a fresh worktree checks only what no
--- sibling has. A shared row is held under more than its key: also under the
--- code that checks ([`check_memo.code_of`]), the bytecode of every module in
--- the import closure of [`internal.build.fix`] and the core, taken from the running
--- tool and not from the lists the salts are written from (the core as
--- [`check_memo.core_name`] names it). So a row stands
--- only in a checkout whose checking code is the same, whatever a salt leaves
--- out. A kind marked `key` is held under its key alone, which names its own code
--- ([`check_memo.own_salt`]). A kind marked `none` is not shared. A run
--- shares once it is told the code ([`check_memo.share`], which
--- [`internal.build.tree_checks`]'s `share_checks` calls for a run of `cosmic fix` over
--- the whole of cosmic's tree); until then it shares nothing.
---
--- A key the checkout's own memo lacks is looked up in the shared file and
--- kept here. What a run writes to the shared file, as its kind finishes and
--- in one short transaction, is the rows it made itself (or took from what main's
--- checks passed with the same code, or for the C analyzer with the same files that start it: [`internal.build.landed`]) and the rows it took
--- from there: never a row its own memo supplied, which an earlier tool of
--- other code may have made. The file is in write-ahead mode and a run reads
--- it a row at a time, so runs of several checkouts never wait on each
--- other's checks. A row no run has made or taken for `kept_ns` goes, and
--- past `kept_bytes` the least lately used go first. The place
--- ([`check_memo.shared_path`]) is the cache directory's whether or not
--- `COSMIC_BUILD_CACHE` moves the compiles, so CI, which moves them, keeps
--- these apart (internal/ci/checks_seal.tl); with it `0`, a run shares no
--- rows, as a test's worker does not.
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
  --- Creates the table in `db` if it is not there, numbers this run of `kind` one past the last and begins the
  --- run's transaction, unless it runs `within` one another kind of the run began. Returns
  --- whether it could. Raises for a kind that `kinds` does not list, whose rows another kind's run would drop.
  prepare: function(db: Sqlite.Handle, kind: string, within?: boolean): boolean, string
  --- The text kept under `key` for `kind`, marked used; nil on a miss.
  get: function(db: Sqlite.Handle, kind: string, key: string): string?
  --- Keeps `value` under `key` for `kind`, marked used.
  put: function(db: Sqlite.Handle, kind: string, key: string, value: string)
  --- Marks the rows of `kind` this run used with its number, drops those the last 8 runs did not use and those of
  --- a kind `kinds` does not list, and commits, unless it runs `within` a transaction another kind commits. A run
  --- that judged only some files (`partial`) drops none: the rows of the rest are the next whole run's.
  finish: function(db: Sqlite.Handle, kind: string, partial?: boolean, within?: boolean)
  --- Where the rows every checkout shares are kept, read from `environment` (the process's by default): `checks.db` in
  --- the cache directory's `build`; nil where `COSMIC_BUILD_CACHE` is `0` or there is no cache directory.
  shared_path: function(environment?: {string:string}): string?
  --- The code that checks, as a shared row is held under it: a digest of the bytecode of every module in the import
  --- closure of [`internal.build.fix`], by the `imports` rows of the tool read through `reads` (the running tool's lookups
  --- by default), and of `core`, which names its core ([`check_memo.core_name`]). The bytecode
  --- and not the source: a tool another compiler wrote from the same source is other code. Nil and why where the tool
  --- cannot say: a module it holds with no bytecode to read, or a query that failed.
  code_of: function(core: string, reads?: Reads): string?, string

  --- How [`check_memo.code_of`] and [`check_memo.salt_of`] read a tool: `requires`, `bytecode`, `holds` and `source` as [`cosmic.store`]'s functions of
  --- those names return.
  record Reads
    requires: function(name: string): ({string}) | (nil, Failure)
    bytecode: function(name: string): (string) | (nil, Failure)
    holds: function(name: string): (boolean) | (nil, Failure)
    source: function(name: string): (string) | (nil, Failure)
  end
  --- Shares rows through the file at `path` from here on, made when missing, in place of the default; with nil, shares
  --- none. `sharing` names the code the rows are held under ([`check_memo.code_of`]) and the bytes kept,
  --- `kept_bytes` by default. Returns whether the file is open, and why not: a file that is a link, another user's
  --- or writable by others is refused, as a shared compile's is.
  share: function(path: string?, sharing?: Sharing): boolean, string

  --- What [`check_memo.share`] is told of the rows.
  record Sharing
    code: string
    kept_bytes?: integer
  end
  --- The key for a file of the given `dialect` and `bytes` under `salt`.
  key: function(salt: string, dialect: string, bytes: string): string
  --- The SHA-256 of the code that makes a result and of `version`, the format of what a check keeps. A module of
  --- `files` (a `.tl` file that is no declaration, or a directory ending in `/` whose files are one module, as
  --- lang/check/ is) goes in by the bytecode of it and of every module it loads, however far, as the running tool
  --- holds them; any other file (a declaration, a C header, a module the tool does not hold) by its bytes under
  --- `root`, where one that cannot be read counts as empty. Where the tool cannot name the code, the salt is one no
  --- other is, so no row is taken. Every salt holds the running core too, whose bindings the code calls, as
  --- [`check_memo.core_name`] names it. The digest of each list of modules is kept for the process once read:
  --- the running tool does not change.
  salt: function(root: string, files: {string}, version: string): string
  --- [`check_memo.salt`] over the tool `reads` reads ([`check_memo.Reads`]), whose core `core` names; it keeps no digest.
  salt_of: function(root: string, files: {string}, version: string, core: string, reads: Reads): string
  --- A salt of the bytecode of `modules` alone, as `reads` (by default the running tool) holds each, and of `version`: not
  --- of what they load, nor of the core. It is for a result that another program made and proved, under a key that spells
  --- out all that program was given: what `modules` load only fills in that key, so a fault in it that changes the
  --- key's text changes the key. A tool that cannot name one of them gives a salt no other is.
  own_salt: function(modules: {string}, version: string, reads?: Reads): string
  --- The SHA-256 of the sources of `modules` and of every module they require, however far, as the projection `db`
  --- holds them (its `imports` and each module's `source_hash`), and of `version`: the code that makes a result, by
  --- its import closure rather than by a list of files, which falls short of what the code loads. A module the
  --- projection does not hold counts by its name alone. Nil and why where the projection cannot be read.
  closure_salt: function(db: Sqlite.Handle, modules: {string}, version: string): string?, string
  --- From here on in this process, holds no transaction of a checkout's memo open while a run checks: [`prepare`]
  --- begins none, each write waits in memory, and [`finish`] writes a kind's rows in one short transaction, taken only
  --- if the file is free, and drops them otherwise. For a narrowed `cosmic fix <paths>`, which may run beside a whole
  --- run whose transaction holds the file's write lock for minutes: it neither waits on that run nor makes it wait.
  buffer_writes: function(on: boolean)
  --- How a salt names the running core, `digest` being its exact bytes' digest; nil where that is nil (the tool
  --- cannot be read). On CI (`GITHUB_ACTIONS` is `true`), or with `COSMIC_CORE_SALT` set to `bytes`, by those bytes:
  --- what lands is checked against the exact core. Elsewhere by its declarations: the text of the globals' (lang/prelude.d.tl
  --- and lang/stdlib.d.tl, as the tool carries them) here, and a binding module's as each salt's closure holds it
  --- (`declared`), or by its bytes where the tool carries no such text. So a rebuild of the core that changes no
  --- declaration keeps every row: a change to what a binding
  --- does, behind the same declaration, is seen by CI and not by a local run. `environment` is read for the variables
  --- (the process's by default).
  core_name: function(digest: function(): string?, environment?: {string: string}): string?
  --- `rows` (lists of fields) as one text, and the rows back.
  encode: function(rows: {{string}}): string
  decode: function(text: string): {{string}}
end

local log = Log.new("cosmic")

--- The shared file, open: the code its rows are taken and written under, the bytes it keeps, and the rows this
--- process used or wrote and has yet to write there, by kind then key.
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

--- How long a shared row no run uses is kept, as a shared compile is.
local kept_ns <const> = shared_sqlite.KEPT_NS

--- How many bytes of shared rows are kept: some forty whole states of cosmic's own tree.
local kept_bytes <const> = 64 * 1024 * 1024

--- How long a statement waits on another run's write of the shared file: each is one short transaction.
local shared_wait_ns <const> = Clock.seconds(2)

--- What a kind's rows are shared under: the code that checks and the key, the key alone, or nothing (not shared).
local enum Held
  "code"
  "key"
  "none"
end

--- Every kind of check with a memo, and how checkouts share its rows. A row of any other kind is one of a check
--- that is gone.
local kinds: {string: Held} = {
  -- Clang's own verdict, whose key names all it stands on (internal.build.c).
  ["analysis"] = "key",
  ["c"] = "code", ["example"] = "code", ["laid"] = "code", ["laid-c"] = "code", ["links"] = "code", ["markers"] = "code",
  ["scan"] = "code", ["tree-run"] = "code",
  -- Its rows hold all of a file's comment text, too much to share (internal.build.fix.read_memo).
  ["read"] = "none",
}

--- The names of `kinds`, a JSON array for a statement's `json_each`.
local function listed_kinds(): string
  local quoted: mut {string} = {}
  for kind in pairs(kinds) do
    quoted[#quoted + 1] = '"' .. kind .. '"'
  end
  return "[" .. table.concat(quoted, ",") .. "]"
end

local shared: Shared? = nil

--- The code the shared rows of `kind` are held under in `open`: none for a kind held under its key alone.
local function code_for(open: Shared, kind: string): string
  return if kinds[kind] == "key" then "" else open.code end
end

--- Whether checkouts share the rows of `kind`.
local function is_shared(kind: string): boolean
  return kinds[kind] == "code" or kinds[kind] == "key"
end

--- The keys of each kind this run's [`check_memo.get`] found in a checkout's memo, which [`check_memo.finish`] keeps:
--- marked used there at once, in one statement, and not by a write of each row as it is read, which was most of what a
--- run of hits cost.
local found_keys: mut {string: mut {string}} = {}

--- How many runs of a kind a row outlives unused: an edit then a revert, or a few branch switches, still find it.
local kept_runs <const> = 8

--- The number of this run of each kind, one past the last row's ([`check_memo.prepare`]).
local run_of: mut {string: integer} = {}

--- Whether writes wait in memory for [`check_memo.finish`] ([`check_memo.buffer_writes`]), and the rows of each kind
--- that wait, by key.
local buffering = false
local waiting: mut {string: mut {string: string}} = {}

--- How long a statement of a checkout's memo waits at a lock unless told otherwise: [`Sqlite`]'s own default.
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

--- How the running tool is read: its own lookups.
local TOOL <const>: check_memo.Reads = { requires = Store.requires, bytecode = Store.bytecode, holds = Store.holds,
  source = Store.source }

--- The bytecode of `roots` and of every module they require, however far, by `reads`: one part per module, its name
--- and the SHA-256 of its bytecode, sorted, where a declaration goes in by its text and a binding of the core is `-`.
--- Nil and why where a module the tool holds has neither bytecode nor text to read, or a query failed.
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
      -- A name the tool holds neither a module nor a declaration of is a binding of the core, which the core's name holds.
      -- One it holds with no bytecode is a declaration, of a binding of the core, and goes in by its text; one with
      -- no text to read either (a module that does not inflate) names no code.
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

--- Whether the file at `path` is a file of this user's that no one else may write, taken as it is and never through
--- a link, as [`internal.build.shared_compiles`] holds its own: a row is believed as written.
local function private(path: string): boolean, string
  local st, trouble = sys.lstat(path)
  if st == nil then return false, path .. ": " .. trouble end
  if st.kind == "link" then return false, path .. ": a symbolic link" end
  if st.kind ~= "file" then return false, path .. ": not a file" end
  if st.uid ~= sys.getuid() then return false, path .. ": owned by another user" end
  if (st.mode & 0x12) ~= 0 then return false, path .. ": writable by its group or others" end
  return true, ""
end

--- Mends the shared file at `path` that failed for `why` ([`shared_sqlite.mend`]), and says so: a run that goes on
--- without the file for any other reason says nothing.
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
  -- Made 0600 before SQLite opens it; one already there is held to `private`.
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

--- Lets go of the shared file where a statement on it failed for `why` and the file is damaged, so that the next run
--- finds it emptied ([`shared_sqlite.mend`]). Any other failure, as one of a lock, is a miss, and the file is kept on.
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

--- Writes to the shared file the rows this process owes it of `kind`, stamped `now_ns`, and, once a process, drops
--- the rows past their age and past the bytes kept. True where every statement ran, else false and the failure.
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

--- The handles this process has looked in for a memo of the old table ([`check_memo.prepare`]).
local drop_tried: mut {Sqlite.Handle: boolean} = {}

function check_memo.prepare(db: Sqlite.Handle, kind: string, within?: boolean): boolean, string
  assert(kinds[kind] ~= nil, "check_memo: `kinds` does not list the kind " .. kind)
  -- A table of rowids, so that a lookup walks an index of keys alone. One without (a memo older than this) kept each
  -- row's value in its key: a lookup's search compared whole rows, and one `read` row is some 28 kB, so each of the
  -- thousands of lookups of a run read hundreds of pages. The memo is a cache, so that table goes.
  -- Tried once a handle, without waiting: another run that holds the file is a miss for this one, not a wait.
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
  -- The last run's number is read off an index: without it, the read walks every row of the kind, the texts inside
  -- them, which in a tree of a thousand files is a fifth of a second.
  local indexed, index_trouble = db:run("CREATE INDEX IF NOT EXISTS check_memo_used ON check_memo (kind, used)")
  if not indexed then
    return false, tostring(index_trouble)
  end
  -- `used` is the number of the last run that used a row; rows of a tool before runs were numbered hold 0 or 1.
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
  -- Not owed to the shared file: the tool that made the row may have been of other code than this one.
  return value
end

--- The row of `kind` at `key`, read only: unlike [`check_memo.get`], it does not mark the row used and does not ask the
--- shared file, so it is for a second look at a row this run has already got or put.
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
  -- Buffered: one transaction of its own, taken at once or not at all, which another run's long one may hold. With
  -- nothing to write and nothing found it takes none; held, the checkout's rows wait for the next run, and the shared
  -- file, which has its own lock, still takes what is owed to it.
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
  -- One short transaction of the shared file, which another checkout's run may be reading: what does not go in is
  -- a miss for the next run, never a failure of this one.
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

--- The module a file of the tree is, by its path: `lang/check/` and [`lang/check/init.tl`] are [`lang.check`]. Nil for a
--- file that is no module: a declaration, or a file of another language.
local function module_of(file: string): string?
  local path = if file:sub(-1) == "/" then file:sub(1, -2) else file end
  if file:sub(-1) ~= "/" then
    if file:match("%.d%.tl$") ~= nil or file:match("%.tl$") == nil then return nil end
    path = path:sub(1, -4)
  end
  path = path:gsub("/init$", "")
  return (path:gsub("/", "."))
end

--- What [`check_memo.core_name`] names a core by where its bytes are not: the globals' declarations as the tool
--- carries them, read once.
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
  -- Read where it is not used too, so a tool that cannot be read names no core here either.
  local bytes = digest()
  if bytes == nil then return nil end
  if get("GITHUB_ACTIONS") == "true" or get("COSMIC_CORE_SALT") == "bytes" then
    return bytes
  end
  -- A tool that carries no declarations of the globals (a test's closure store) names its core by its bytes.
  return declared() or bytes
end

--- The digest of the running core's exact bytes, which its bindings are, read once; nil where the tool cannot say.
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

--- The digest of the code of each list of modules the running tool was read for in this process, by the modules
--- joined: the tool does not change while it runs.
local coded: mut {string: string} = {}

--- How many salts could not name their code, so each is unlike every other.
local unnamed = 0

--- The salt over the tool `tool` reads, with `core` naming its core (nil: one that cannot be named); `memo` keeps the
--- digest of each list of modules, where given.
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
  -- Asked by name, so that what is read of the projection is the closure's rows and no others.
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
  -- Plain finds, and an unescape only for a line that holds a `\\`: a run decodes the memo of every file of the tree,
  -- and patterns and a substitution for each field were most of that.
  local size = #text
  local at = 1
  -- Where the next `\\` is, found again only once a line passes it, so that a memo with none is searched once.
  local escape = text:find("\\", 1, true) or (size + 1)
  -- Where the next tab is, kept as the escape is, so that a line without one does not search the rest of the text.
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
