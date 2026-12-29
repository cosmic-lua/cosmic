--- The working database (`build.db` in the build directory), where a build stages the tree and keeps everything it
--- learns about the tree on this host.
---
--- Two databases, two promises. `cosmic.db` is a pure function of the tree, byte-identical from any build of it, and
--- ships. `build.db` is a log of what happened on one host: the tree as it was last read, what a stat said about each
--- file, test verdicts and coverage. It is allowed, and expected, to differ the next time. It never ships and is
--- never copied into the tree's own database.
---
--- Staging comes first. Every input the build consumes is read off disk into the `files` table before anything
--- transforms it, so the rest of the build reads rows, never paths. An unchanged file needs only a stat. When its
--- size, modification and change times, inode and device all match the row, the bytes and hash on the row are still
--- right and the file is not read again.

local build_paths = require("internal.build.paths")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local CodeHash = require("internal.build.code_hash")
local CodeWalk = require("internal.build.code_walk")
local sys = require("cosmic.sys")
local identity = require("internal.build.identity")
local type tree = require("internal.build.tree")
local analysis_schema = require("lang.analysis_schema")
local work_schema = require("internal.build.work_schema")
local type Database = work_schema.Database
local TodoRecord = require("internal.build.todo_record")
local todo_scan = require("lang.todo_scan")
local file_time = require("internal.build.file_time")
local gen_syscalls = require("internal.build.gen_syscalls")
local bind = require("internal.build.bind")
local link_files = require("internal.build.link_files")
local real_name = require("internal.build.real_name")
local rebuild_lock = require("internal.build.rebuild_lock")
local log = require("internal.build.logger").log
-- Declares what text this module reads ([`internal.build.code_walk`]'s `markers`): links.
local _ = require("internal.build.reads.links")

local record work
  --- The clock in nanoseconds that a stage uses to judge whether a file's stat has settled. A test can replace it to
  --- avoid waiting out the settle window.
  mut now_ns: function(): integer

  --- Status of the tool against the working database of `root` when read without writing it
  --- ([`work.tool_read_unwritten`]).
  enum Unwritten
    --- The recorded files and discovery directories match what was recorded, and the boot hash from the last stage
    --- matches the requested one.
    "fresh"
    --- Anything else: something moved, the hash differs or no hash is recorded, or the database is missing or cannot
    --- be read. Only a stage can tell more.
    "unknown"
  end

  --- A file identified by its device (from stat) and inode.
  record Place
    dev: integer
    ino: integer
  end

  --- Host data that [`work.holding`] reads to name the holder of a write lock ([`work.holder_line`]). Includes the
  --- pid the system reports as holder, the text and age of the holder file, and this process's pid. A field is nil if
  --- it could not be read.
  record Seen
    mut holder?: integer
    mut named?: string
    mut age_ns?: integer
    own: integer
  end

  --- One file of `web_assets`: its name in the table, its bytes, their
  --- SHA-256 as hex, their SHA-384 as base64 and the vendored version.
  record WebAsset
    name: string
    data: string
    sha256: string
    sha384: string
    version: string
  end
  --- An open working database, for one run. A run is one transaction
  --- from `open` to `commit`: staging, deriving and compiling all land
  --- together with the in-memory projection. Its vacuum and publication
  --- follow the commit; the test runner's records are their own phase.
  record Handle
    db: Database
    root: string
    --- The directory the build writes into: `root`'s build directory, or another directory passed to [`open`].
    dir: string
    --- This run's number: one more than the last run over this file.
    run: integer
    --- Whether the run's transaction is open.
    mut inside: boolean
    --- The standing of `root` relative to the running tool, as passed to [`work.stage`]. The compile and the writer
    --- after it hold the tree to this standing. Nil before staging.
    mut standing: tree.Standing?
  end

  --- Result of [`work.try_open`] or [`work.try_open_remaking`]. Holds the run's handle, or nil if another run held
  --- the write lock (without waiting for it) or if the file had another schema that was not recreated.
  --- [`work.try_open`] never recreates the database. [`work.try_open_remaking`] does not recreate a database that
  --- another run may be using or that has a newer schema.
  record Opening
    handle: Handle?
    --- The schema found in the file if it did not match this module's schema. When set, the open read nothing else
    --- from the file and left it in place.
    other_schema: string?
  end

  --- What one staging pass found and what it had to read.
  record Staged
    mut files: integer
    mut read: integer
    --- One line for each newly staged file under `static/` whose extension looks like a module (`.tl`, `.tmpl`). Such
    --- files are carried as assets and also reported when found.
    notes: mut {string}
  end

  --- [`work_schema.statements`]: what creates the database, in order.
  mut schema: mut {string}
end

--- The shape of the schema. A file of another shape holds nothing the
--- tree cannot produce again, so it is thrown away.
local version <const> = "42"

work.schema = work_schema.statements

local text = bind.text

local integer = bind.integer

--- How long a run waits for another run of the same tree to end its
--- transaction on `build.db`. That run holds it from staging through
--- its compile: a cold compile, a boot, or a stale tool's whole rebuild
--- of itself (internal.build.reboot), each of which takes minutes on a loaded
--- host. That is past the 60 s every handle waits by default
--- (core/sqlite.c), which a waiting run would otherwise meet as
--- "database is locked". It is as long as internal.build.reboot waits for
--- another run's rebuild lock.
local wait_ns <const> = Clock.minutes(30)

--- How long a run waits for that transaction before reporting that it is waiting.
local notice_ns <const> = Clock.seconds(1)

--- How long a waiting run waits before reporting that it is still waiting, matching a run waiting for the rebuild
--- lock.
local reminder_ns <const> = Clock.seconds(15)

--- Where SQLite's unix VFS puts a run's write lock on the working
--- database, an fcntl lock of one byte: byte 120 of the `-shm` file in
--- write-ahead mode (the first lock past the index header), and byte
--- 2^30 + 1 of the file itself in rollback mode (its RESERVED lock).
local wal_write_byte <const> = 120
local reserved_byte <const> = 1073741825

--- File descriptors used by [`lock_holder`], keyed by device and inode. Each stays open for the life of the process,
--- even if the file is later removed or replaced. Closing any descriptor of a file drops every fcntl lock this
--- process holds on it, including locks held by its own SQLite connection to that file. If a race opens a second
--- descriptor for the same file, it is left open for the same reason.
local asking: mut {string:integer} = {}

--- Returns the pid that the system reports as holding an fcntl lock on byte `byte` of `path` that a write lock would
--- wait for ([`sys.lock_holder`]). Returns nil if no process holds such a lock, if the file cannot be opened, or if
--- the holder is not visible to this process (another pid namespace, or an open file description lock).
local function lock_holder(path: string, byte: integer): integer?
  local st, _ = sys.stat(path)
  if st == nil then return nil end
  local key = tostring(st.dev) .. ":" .. tostring(st.ino)
  local fd = asking[key]
  if fd == nil then
    local opened, _ = sys.open(path, sys.O_RDONLY, 0)
    if opened == nil then return nil end
    -- Key by the file actually opened, because a swap since the stat may have replaced the file at the path. The lock
    -- query still checks the file now at the path.
    local at, _ = sys.fstat(opened)
    if at ~= nil then key = tostring(at.dev) .. ":" .. tostring(at.ino) end
    fd = asking[key]
    if fd == nil then
      fd = opened
      asking[key] = opened
    end
  end
  local pid, _ = sys.lock_holder(fd, byte, 1)
  if pid == nil or pid <= 0 then return nil end
  return pid
end

--- Returns the path to the file beside `path` that records the pid of the last cosmic process to take the working
--- database's write lock. The file is written when the lock is taken, so its age gives how long that process has held
--- the lock while it still holds it ([`work.holder_line`]).
local function holder_file(path: string): string
  return path .. ".pid"
end

--- Records that this process has just taken the write lock of the working database at `path` ([`holder_file`]).
--- Writes to a temporary file and renames it into place so a waiting run reads either the complete new file or the
--- previous one. If the file cannot be written, a waiting run only loses the ability to report how long the lock has
--- been held.
local function mark_holder(path: string)
  local file = holder_file(path)
  local aside = file .. "." .. tostring(sys.getpid())
  local written, _ = Fs.write(aside, tostring(sys.getpid()) .. "\n")
  if written then
    local _, _ = Fs.rename(aside, file)
  end
end

--- Returns the message describing another process that holds the write lock of the working database at `path`, built
--- from what [`work.holding`] read (`seen`), for a run that waits for or reads past the lock. The pid is always the
--- one the system reports as holding the lock. The holder is called a cosmic run with a hold duration only if
--- [`holder_file`] names that pid, because this tool writes that file when taking the lock. If the system reports no
--- holder or reports this process, no pid is named.
function work.holder_line(path: string, seen: work.Seen): string
  local pid = seen.holder
  if pid == nil or pid == seen.own then
    return "another cosmic run holds the write lock of " .. path
  end
  local named, age_ns = seen.named, seen.age_ns
  if named ~= nil and named:match("^(%d+)\n") == tostring(pid) and age_ns ~= nil and age_ns >= 0 then
    return "another cosmic run (pid " .. tostring(pid) .. ") has held the write lock of " .. path .. " for " ..
      rebuild_lock.elapsed(age_ns)
  end
  return "another process (pid " .. tostring(pid) .. ") holds the write lock of " .. path
end

--- Returns a [`work.holder_line`] description of another process holding the write lock of the working database at
--- `path` on this host. Checks the write-ahead lock on the `-shm` file, or else the RESERVED lock on `path` itself,
--- as `fcntl(F_GETLK)` reports it on every system, along with [`holder_file`].
function work.holding(path: string): string
  local seen: work.Seen = { own = sys.getpid() }
  seen.holder = lock_holder(path .. "-shm", wal_write_byte) or lock_holder(path, reserved_byte)
  if seen.holder ~= nil then
    local named, _ = Fs.read(holder_file(path))
    seen.named = named
    local marked, _ = sys.stat(holder_file(path))
    if marked ~= nil then
      seen.age_ns = Clock.now_ns() - file_time.ns(marked.mtime, marked.mtime_ns)
    end
  end
  return work.holder_line(path, seen)
end

--- Returns the message a run prints when it starts waiting for `holding`, the description of the lock holder from
--- [`work.holding`]. If `doing` is given (a verb phrase such as "running hello.tl"), the message puts `doing` first
--- and explains why the run waits, because read-only verbs do not wait.
function work.waiting_line(holding: string, doing?: string): string
  if doing == nil then return holding .. "; waiting for it" end
  return string.format("%s: %s; waiting for it, since one run at a time writes the tree's build in that file " ..
      "(docs, uses and todos read its last build and do not wait)", doing, holding)
end

--- The outcome of a step that takes the write lock: "done" if it took the lock and continued, or "busy" if it does
--- not wait for another run ([`work.try_open`]) and another run holds the lock.
local enum Took
  "done"
  "busy"
end

--- Begins the run's transaction on `db`, the working database at `path`. When `wait` is true, it waits up to
--- `wait_ns` for another run holding the lock. After `notice_ns`, it reports that it is waiting, naming the holding
--- run if it can ([`work.holding`]) and what this run is `doing` if given ([`work.waiting_line`]), and reports that
--- it is still waiting every `reminder_ns`. If `wait` is false, it does not wait and returns "busy" if another run
--- holds the lock. The handle keeps the long wait for every statement after, including [`work.begin`]'s transactions.
--- Once begun, the transaction is recorded ([`mark_holder`]).
local function begin_waiting(db: Sqlite.Handle, path: string, wait: boolean, doing?: string): Took?, string
  if not wait then
    db:busy_timeout(0)
    local tried, tried_why = db:exec("BEGIN IMMEDIATE")
    db:busy_timeout(wait_ns)
    if tried then
      mark_holder(path)
      return "done", ""
    end
    if tried_why.code == Sqlite.BUSY then return "busy", "" end
    return nil, tried_why.message
  end
  db:busy_timeout(notice_ns)
  local begun, begun_why = db:exec("BEGIN IMMEDIATE")
  if not begun and begun_why.kind == "cancelled" then
    db:busy_timeout(wait_ns)
    return nil, "interrupted while waiting for the write lock"
  end
  if begun or begun_why.code ~= Sqlite.BUSY then
    db:busy_timeout(wait_ns)
    if not begun then return nil, begun_why.message end
    mark_holder(path)
    return "done", ""
  end
  log:complain(work.waiting_line(work.holding(path), doing))
  local started_ns = Clock.monotonic_ns() - notice_ns
  while true do
    local step = math.max(math.min(reminder_ns, wait_ns - (Clock.monotonic_ns() - started_ns)), 0)
    db:busy_timeout(step)
    local waited, waited_why = db:exec("BEGIN IMMEDIATE")
    local waited_ns = Clock.monotonic_ns() - started_ns
    if not waited and waited_why.kind == "cancelled" then
      db:busy_timeout(wait_ns)
      return nil, "interrupted while waiting for the write lock"
    end
    if waited or waited_why.code ~= Sqlite.BUSY or waited_ns >= wait_ns then
      db:busy_timeout(wait_ns)
      if not waited then return nil, waited_why.message end
      mark_holder(path)
      return "done", ""
    end
    log:complain("still waiting, " .. rebuild_lock.elapsed(waited_ns) .. " on: " .. work.holding(path))
  end
end

--- Puts `db`, the working database at `path`, in write-ahead mode. Readers (`cosmic lsp`'s
--- [`internal.build.lsp.source`], `cosmic docs`, and `cosmic sql --build`) can then read the last commit without
--- waiting while a run holds its write transaction open for minutes. In the default rollback mode, a writer that
--- commits or spills its cache locks the whole file, so every reader waits or fails with "database is locked". A file
--- already in write-ahead mode reports that from its header. Switching a file that is not in write-ahead mode writes
--- the header. If another run holds the write lock, SQLite returns "database is locked" immediately without calling a
--- busy handler. This function then waits for the lock as for its own transaction ([`begin_waiting`]), releases it,
--- and retries. Any returned mode other than "wal" is kept. A file system without the shared memory that write-ahead
--- mode needs leaves the file in rollback mode, so readers wait on a writer. If `wait` is false, it does not wait for
--- another run and returns "busy".
local function to_wal(db: Sqlite.Handle, path: string, wait: boolean, doing?: string): Took?, string
  while true do
    local rows, why = db:rows("PRAGMA journal_mode = WAL")
    if rows ~= nil then return "done", "" end
    if why.kind == "cancelled" then return nil, "interrupted while waiting for the write lock" end
    if why.code ~= Sqlite.BUSY and why.code ~= Sqlite.LOCKED then
      return nil, tostring(why)
    end
    local begun, begin_trouble = begin_waiting(db, path, wait, doing)
    if begun == nil then return nil, begin_trouble end
    if begun == "busy" then return "busy", "" end
    local rolled_back, roll_trouble = db:exec("ROLLBACK")
    if not rolled_back then return nil, tostring(roll_trouble) end
  end
end

--- Returns true if the `SELECT count(*)` in `counting` returns a count of zero, or nil and an error if the query
--- fails. The query always returns one row, so getting no row is an error.
local function counted_none(db: Sqlite.Handle, counting: string): boolean?, string
  local row, trouble = db:one(counting)
  if row == nil then
    if trouble ~= nil then return nil, tostring(trouble) end
    return nil, "`" .. counting .. "` returned no row"
  end
  return row:integer(1) == 0, ""
end

--- Creates every table in the schema, in order, in the working database `db` at `path`. For a fresh file, all tables
--- are created in one transaction so it commits and syncs once instead of once per statement (about 6 ms instead of
--- 40 ms or more). That transaction is begun with [`begin_waiting`], so a run that meets another run holding the file
--- reports that it is waiting. A file that already has tables uses one transaction per statement, each a no-op, and
--- waits if needed at the run's own [`begin_waiting`]. If `wait` is false, it does not wait for another run and
--- returns "busy".
local function create(db: Sqlite.Handle, path: string, wait: boolean, doing?: string): Took?, string
  local fresh, count_trouble = counted_none(db, "SELECT count(*) FROM sqlite_master")
  if fresh == nil then
    return nil, count_trouble
  end
  if not fresh then
    -- An older tool's `compiled` table lacks the check-count columns. Existing rows are unchecked compiles with 0
    -- checks, which the default reflects, and the index holding them is created after. Each missing column is added.
    -- Another run opening the file at the same time may add the column first, causing a duplicate-column error, so
    -- the table is read again before treating that error as a failure. Any unused index from the old layout is
    -- dropped.
    for _, name in ipairs({ "fact_wraps", "parameter_checks" }) do
      local columns, columns_trouble = db:rows("PRAGMA table_info(compiled)")
      if columns == nil then return nil, tostring(columns_trouble) end
      local present = #columns == 0
      for _, column in ipairs(columns) do
        if column:text(2) == name then present = true end
      end
      if not present then
        local added, add_trouble = db:exec("ALTER TABLE compiled ADD COLUMN " .. name .. " INTEGER NOT NULL DEFAULT 0")
        if not added then
          local again, again_trouble = db:rows("PRAGMA table_info(compiled)")
          if again == nil then return nil, tostring(again_trouble) end
          local now_present = false
          for _, column in ipairs(again) do
            if column:text(2) == name then now_present = true end
          end
          if not now_present then return nil, tostring(add_trouble) end
        end
      end
    end
    local dropped, drop_trouble = db:exec("DROP INDEX IF EXISTS compiled_by_seen")
    if not dropped then return nil, tostring(drop_trouble) end
    -- An older tool's table of each compile's deflated bytecode, which no projection carries. If another run holds
    -- the database, it is left behind and dropped on the next open.
    local _, _ = db:exec("DROP TABLE IF EXISTS deflated_bytecode")
    -- An older tool's table of code hashes alone; `lexed_code` holds them instead.
    local _, _ = db:exec("DROP TABLE IF EXISTS code_hashes")
    -- Recreate any view whose stored text differs from the schema by dropping and creating it in one transaction, so
    -- a reader sees either the old or the new definition and never a missing view. `CREATE VIEW IF NOT EXISTS` alone
    -- would keep the old definition permanently. The transaction is begun with [`begin_waiting`], so an open that
    -- does not wait for another run returns "busy" if another run holds the file.
    for _, statement in ipairs(work.schema) do
      local name = statement:match("^CREATE VIEW IF NOT EXISTS (%S+) AS")
      if name ~= nil then
        local row, stored_trouble = db:one(
          "SELECT sql FROM sqlite_master WHERE type = 'view' AND name = ?1", { text(name) })
        if stored_trouble ~= nil then return nil, tostring(stored_trouble) end
        local now = (statement:gsub("^CREATE VIEW IF NOT EXISTS ", "CREATE VIEW ", 1))
        if row ~= nil and row:text(1) ~= now then
          local begun, begin_trouble = begin_waiting(db, path, wait, doing)
          if begun == nil then return nil, begin_trouble end
          if begun == "busy" then return "busy", "" end
          local remade, remade_trouble = db:exec("DROP VIEW " .. name .. "; " .. statement .. "; COMMIT")
          if not remade then
            local _, _ = db:exec("ROLLBACK")
            return nil, tostring(remade_trouble)
          end
        end
      end
    end
  end
  if fresh then
    local begun, begin_trouble = begin_waiting(db, path, wait, doing)
    if begun == nil then return nil, begin_trouble end
    if begun == "busy" then return "busy", "" end
  end
  for _, statement in ipairs(work.schema) do
    local ok, trouble = db:exec(statement)
    if not ok then
      if fresh then
        local _, _ = db:exec("ROLLBACK")
      end
      return nil, tostring(trouble)
    end
  end
  if fresh then
    local committed, commit_trouble = db:exec("COMMIT")
    if not committed then return nil, tostring(commit_trouble) end
  end
  return "done", ""
end

--- Returns the device and inode of the file at `path`, or "" if it does not exist.
function work.identity_of(path: string): string
  local st, _ = Fs.stat(path)
  if st == nil then return "" end
  return tostring(st.dev) .. ":" .. tostring(st.ino)
end

--- Maximum size in bytes of the working database to memory-map, larger than a working database grows.
local map_bytes <const> = 1 << 30

--- Enables memory-mapped reads on the working database `db` instead of a `pread` per page, because a run reads tens
--- of thousands of pages. The write-ahead log is still read normally, and all writes work as before. If the system
--- does not support memory mapping, SQLite falls back to normal reads, so errors are ignored.
local function mapped(db: Sqlite.Handle)
  local _, _ = db:rows("PRAGMA mmap_size = " .. tostring(map_bytes))
end

--- Returns the schema version recorded in `db`'s `meta` table, or nil if none is recorded (a fresh file, or one whose
--- run never stamped it). Returns nil and an error message if querying `db` fails.
local function schema_of(db: Sqlite.Handle): string?, string
  local meta, table_trouble = db:one(
    "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'meta'")
  if table_trouble ~= nil then return nil, tostring(table_trouble) end
  if meta == nil then return nil, "" end
  local row, version_trouble = db:one("SELECT value FROM meta WHERE key = 'schema'")
  if version_trouble ~= nil then return nil, tostring(version_trouble) end
  if row == nil then return nil, "" end
  -- A file of another tool is read here, before its tables are held to the schema: its version may be of any type.
  return row:as_text(1) or "", ""
end

--- Removes the file at `path` if its device and inode still match `file`, then closes `db`. The caller must hold the
--- write lock on `db`, which is a file of another schema. Another run waiting for the lock may have already removed
--- and recreated the file; if so, the new file at `path` is kept. Returns true on success, or false and an error
--- message if removal fails.
local function let_go_of_another_schema(db: Sqlite.Handle, path: string, file: string): boolean, string
  if work.identity_of(path) == file then
    local removed, remove_trouble = Fs.remove(path)
    if not removed then
      local _, _ = db:close()
      return false, tostring(remove_trouble)
    end
  end
  local _, _ = db:close()
  return true, ""
end

--- Compares schema `found` against this module's schema version, which are plain integer counts. Returns "older",
--- "newer", or "" if `found` matches this version or is not a plain count.
local function order_of(found: string): string
  if found:match("^%d+$") == nil then return "" end
  local theirs, ours = math.tointeger(tonumber(found)), math.tointeger(tonumber(version))
  if theirs == nil or ours == nil or theirs == ours then return "" end
  return if theirs < ours then "older" else "newer" end
end

--- Open file descriptor for the build directory where this process last opened a working database (from `enter` in
--- [`internal.build.paths`]).
local record Kept
  mut fd?: integer
end
local kept: Kept = {}

--- Keeps the build directory `fd` open until this process exits or enters another build directory. A run that takes
--- no lock closes the working database before opening the projection, and a `cosmic cache clean` in between must
--- still see the directory open.
local function keep(fd?: integer)
  local last = kept.fd
  kept.fd = fd
  if last ~= nil then local _, _ = sys.close(last) end
end

--- Returns true if [`opened`] in mode `remake` may remove a file with schema `found`. A file with a newer schema was
--- created by a newer tool, so "not newer" and "older" leave it to that tool. "older" also leaves any file whose
--- schema is not a plain count.
local function removable(remake: string, found: string): boolean
  if remake == "any" then return true end
  if remake == "not newer" then return order_of(found) ~= "newer" end
  return remake == "older" and order_of(found) == "older"
end

--- Opens `build.db` in `dir`, or in `root`'s build directory (named and created by [`internal.build.paths`]) if `dir`
--- is nil. It creates the database and its tables when new, puts it in write-ahead mode ([`to_wal`]), and counts this
--- run. A file with a different schema holds nothing the tree cannot produce. If [`removable`] allows it for `remake`
--- ("any" for any different schema, "not newer" for any schema not newer than this module's, or "older" for only an
--- older schema for which this tool is the newer writer), this function removes and recreates the file while holding
--- the checkout's rebuild lock ([`internal.build.rebuild_lock`]) and the file's write lock. It leaves any write-ahead
--- log behind in case another process is still reading the old file. SQLite deletes a log it finds beside an empty
--- file. If [`removable`] does not allow removing the file, this function leaves it in place and returns its schema
--- with no handle, without reading anything else from it. If `wait` is false, it does not wait for another run on
--- either lock ([`work.try_open`]). `locked` means the rebuild lock is already held by this process or a parent that
--- passed it on. Any wait notice names what the run is `doing` if given ([`work.waiting_line`]).
local function opened(root: string, dir: string?, wait: boolean,
                      remake: string, locked: boolean, doing?: string): work.Opening?, string
  local out: string
  if dir == nil then
    local found, directory_trouble = build_paths.enter(root)
    if found == nil then return nil, directory_trouble end
    out = found.directory
    keep(found.fd)
  else
    local made, mkdir_trouble = Fs.mkdirs(dir)
    if not made then
      return nil, tostring(mkdir_trouble)
    end
    out = dir
  end
  local path = build_paths.under(out).working
  -- Record the file identity before opening and check it again after the first write, so a file replaced at `path` in
  -- between is reopened.
  local before = work.identity_of(path)
  local db, open_trouble = Sqlite.open(path, { writable = true })
  if db == nil then
    return nil, tostring(open_trouble)
  end
  mapped(db)
  -- Set the busy timeout before creating the schema: a run meeting a fresh file whose tables another run is creating
  -- waits for that lock here. A run that does not wait (`wait` is false) waits at most `notice_ns` for a read, which
  -- no writer blocks in write-ahead mode.
  local timeout = notice_ns
  if wait then timeout = wait_ns end
  db:busy_timeout(timeout)
  local encoded, encode_trouble = db:exec("PRAGMA encoding = 'UTF-8'")
  if not encoded then
    local _, _ = db:close()
    return nil, path .. ": " .. tostring(encode_trouble)
  end
  -- Run after setting the encoding: on a fresh file, switching to write-ahead mode is the first write, which fixes
  -- the encoding.
  local logged, log_trouble = to_wal(db, path, wait, doing)
  -- If the file at the path was replaced or removed since opening, reopen it regardless of what the switch returned.
  -- Another run can replace or remove the file while this run waits for its lock. SQLite refuses to write to an open
  -- file that was moved ("attempt to write a readonly database"). If the file was removed, this run would otherwise
  -- build in an unlinked file.
  local file = work.identity_of(path)
  if file == "" or (before ~= "" and file ~= before) then
    local _, _ = db:close()
    return opened(root, dir, wait, remake, locked, doing)
  end
  if logged ~= "done" then
    local _, _ = db:close()
    if logged == "busy" then return { handle = nil, other_schema = nil }, "" end
    return nil, path .. ": " .. log_trouble
  end
  -- Build outputs can be rebuilt if a power loss drops the last commits.
  local synced, sync_trouble = db:exec("PRAGMA synchronous = NORMAL")
  if not synced then
    local _, _ = db:close()
    return nil, path .. ": " .. tostring(sync_trouble)
  end

  -- Check the schema before creating tables, which would otherwise write this module's tables into a file of another
  -- schema.
  local found, schema_trouble = schema_of(db)
  if found == nil and schema_trouble ~= "" then
    local _, _ = db:close()
    return nil, path .. ": " .. schema_trouble
  end
  if found ~= nil and found ~= version then
    -- An open that does not remake ([`work.try_open`], used by `cosmic lsp`'s stage) may come from an older tool than
    -- the newer tool building in the file. It therefore never removes the file, whether or not it holds the lock, and
    -- leaves a writer of this tool (`cosmic test`, `cosmic fix`) to recreate it. A lookup build
    -- ([`work.try_open_older`]) removes only a file with an older schema, which no newer tool created.
    if not removable(remake, found) then
      local _, _ = db:close()
      return { handle = nil, other_schema = found }, ""
    end
    -- Take the rebuild lock first. Runs that keep a handle on the file between transactions hold the rebuild lock
    -- throughout: `cosmic test` (whose records follow its compile commit), a rebuild, and a boot. The file's write
    -- lock is free between those transactions, so removing the file then would leave that run writing to an unlinked
    -- file and losing its writes. Take the rebuild lock while holding no transaction, because the lock's holder may
    -- wait for one.
    if not locked and not rebuild_lock.holds(root) then
      local _, _ = db:close()
      local took: boolean
      if wait then
        local held, hold_trouble = rebuild_lock.hold(root, "remake",
          path .. " (of schema " .. found .. ", to be made again)")
        if held == nil then return nil, hold_trouble end
        took = held
      else
        local taken, take_trouble = rebuild_lock.take(root, 0, "remake")
        if taken == nil then return nil, take_trouble end
        if taken == "busy" then return { handle = nil, other_schema = found }, "" end
        took = true
      end
      local again, again_trouble = opened(root, dir, wait, remake, true, doing)
      if took then rebuild_lock.release() end
      if again == nil then return nil, again_trouble end
      return again, ""
    end
    -- Take the write lock next: a run building in the file holds it until its commit.
    local begun, begin_trouble = begin_waiting(db, path, wait, doing)
    if begun ~= "done" then
      local _, _ = db:close()
      if begun == "busy" then return { handle = nil, other_schema = found }, "" end
      return nil, path .. ": " .. begin_trouble
    end
    local gone, gone_trouble = let_go_of_another_schema(db, path, file)
    if not gone then return nil, gone_trouble end
    return opened(root, dir, wait, remake, locked, doing)
  end

  local created, create_trouble = create(db, path, wait, doing)
  if created ~= "done" then
    local _, _ = db:close()
    if created == "busy" then return { handle = nil, other_schema = nil }, "" end
    return nil, path .. ": " .. create_trouble
  end

  -- IMMEDIATE takes the write lock before reading, so a second build of
  -- the same tree waits for the first ([`begin_waiting`]) instead of both
  -- reading and then one failing to upgrade.
  local begun, begin_trouble = begin_waiting(db, path, wait, doing)
  if begun ~= "done" then
    local _, _ = db:close()
    if begun == "busy" then return { handle = nil, other_schema = nil }, "" end
    return nil, path .. ": " .. begin_trouble
  end
  -- With the lock held, re-read the file identity and schema. A run that held the lock in the meantime may have
  -- removed the file, leaving this run to build into an unlinked file and lose it. It may also have stamped a fresh
  -- file with another schema, which the stamp below would keep.
  if work.identity_of(path) ~= file then
    local _, _ = db:close()
    return opened(root, dir, wait, remake, locked, doing)
  end
  local stamped, stamped_trouble = schema_of(db)
  if stamped == nil and stamped_trouble ~= "" then
    local _, _ = db:close()
    return nil, path .. ": " .. stamped_trouble
  end
  if stamped ~= nil and stamped ~= version then
    local _, _ = db:close()
    if not removable(remake, stamped) then
      return { handle = nil, other_schema = stamped }, ""
    end
    -- Opening again removes the file like any file of another schema, holding both locks in that order.
    return opened(root, dir, wait, remake, locked, doing)
  end
  -- Check that every table matches [`work_schema.Database`]. A file of this version whose tables differ (made by a
  -- tool whose schema changed without its version) counts as another schema. Its rows are not read because a column
  -- out of place would give wrong rows. If this open may remove the file, stamp it and open again to remove it.
  -- Otherwise leave it as it is. If reading the tables fails, the open fails with that error rather than judging the
  -- tables.
  local typed, hold_trouble = Sqlite.hold(db, work_schema.Database)
  if typed == nil then
    if hold_trouble.code ~= nil then
      local _, _ = db:close()
      return nil, path .. ": " .. tostring(hold_trouble)
    end
    local shape = version .. " of another shape"
    if not removable(remake, shape) then
      local _, _ = db:close()
      return { handle = nil, other_schema = shape }, ""
    end
    local marked, mark_trouble = db:run("INSERT INTO meta (key, value) VALUES ('schema', ?1) " ..
        "ON CONFLICT (key) DO UPDATE SET value = excluded.value", { text(shape) })
    if marked then marked, mark_trouble = db:exec("COMMIT") end
    local _, _ = db:close()
    if not marked then return nil, path .. ": " .. tostring(mark_trouble) end
    return opened(root, dir, wait, remake, locked, doing)
  end
  local stamp, stamp_trouble = db:run(
    "INSERT INTO meta (key, value) VALUES ('schema', ?1) " ..
      "ON CONFLICT (key) DO NOTHING", { text(version) })
  if not stamp then
    local _, _ = db:close()
    return nil, path .. ": " .. tostring(stamp_trouble)
  end
  local counted, count_trouble = typed:one(
    "INSERT INTO meta (key, value) VALUES ('run', 1) " ..
      "ON CONFLICT (key) DO UPDATE SET value = value + 1 RETURNING value")
  if counted == nil then
    local _, _ = db:close()
    return nil, path .. ": " .. tostring(count_trouble)
  end
  return { handle = { db = typed, root = root, dir = out, run = counted:integer(1), inside = true, standing = nil },
    other_schema = nil }, ""
end

--- Opens `build.db` in `dir`, or in `root`'s build directory (named and created by [`internal.build.paths`]) if `dir`
--- is nil. Waits for another run that holds the write lock, as a build does ([`opened`]). If `doing` is given (a verb
--- or other description), the waiting notice includes it ([`work.waiting_line`]).
function work.open(root: string, dir?: string, doing?: string): work.Handle?, string
  local found, trouble = opened(root, dir, true, "any", false, doing)
  if found == nil then return nil, trouble end
  local handle = found.handle
  if handle == nil then return nil, "another cosmic run holds the write lock" end
  return handle, ""
end

--- Opens `root`'s working database as [`work.open`] does, without waiting for another run. If another run holds the
--- write lock, returns an opening with no handle. Read-only verbs ([`rebuild.here`]) and `cosmic lsp`'s stage
--- ([`rebuild.stage`]) open it this way: the lock holder builds the same tree, and they read what it last committed
--- without waiting. It neither reads nor removes a file of another schema, regardless of who holds the lock. Instead,
--- it returns no handle and the schema it found (`other_schema`). `doing` names the run while it holds the lock, as
--- in [`work.open`].
function work.try_open(root: string, doing?: string): work.Opening?, string
  return opened(root, nil, false, "never", false, doing)
end

--- Opens `root`'s working database as [`work.try_open`] does, without waiting for another run, and removes and
--- recreates a file of another schema as [`work.open`] does. It leaves a file of another schema in place if any of
--- these hold:
---
--- - A run holds the checkout's rebuild lock ([`internal.build.rebuild_lock`]).
--- - A run holds the file's write lock.
--- - The schema is newer than this tool's and `own` is false (this tool is not `root`'s own tool, [`tree.own_tool`]).
---
--- Without that last rule, a read-only verb run by an older release in a checkout would cost the checkout's tool a
--- whole stage. An own tool remakes any schema: it stages the tree next, or finds by that stage that it is stale.
--- When a file is left in place, returns no handle and the schema it found. The check that a read-only verb makes of
--- the tool ([`reboot.stale_exit`]) opens the database this way.
function work.try_open_remaking(root: string, own: boolean): work.Opening?, string
  return opened(root, nil, false, if own then "any" else "not newer" end, false)
end

--- Opens `root`'s working database as [`work.try_open_remaking`] does, but removes only a file with an older schema
--- than this tool's. A lookup's build ([`rebuild.here`]) is a newer writer than the tool that made that file, which
--- holds nothing the tree cannot produce. Without removing it, a lookup would report the other schema
--- ([`work.tell_other_schema`]) on every call. A file with a newer schema is left in place, and the call returns no
--- handle and the schema found. Any file locked by another run is also left in place; it may be an older tool still
--- working in it ([`opened`]).
function work.try_open_older(root: string): work.Opening?, string
  return opened(root, nil, false, "older", false)
end

--- Records which message kinds this process has already printed for each database path ([`work.first_time`]).
local told: mut {string:boolean} = {}

--- Returns true the first time this process reports `kind` for the database at `path`, recording it so later calls
--- return false.
function work.first_time(kind: string, path: string): boolean
  local key = kind .. "\0" .. path
  if told[key] == true then return false end
  told[key] = true
  return true
end

--- Writes `line` to stderr at most once per process for each `kind` and database `path` ([`work.first_time`]).
local function tell_once(kind: string, path: string, line: string)
  if work.first_time(kind, path) then log:complain(line) end
end

--- Writes to stderr, once per process, that `verb` is not waiting for the run holding the working database at `path`
--- and is reading its last commit.
function work.tell_busy(verb: string, path: string)
  tell_once("busy", path, verb .. ": " .. work.holding(path) .. "; not waiting for it, reading what it last committed")
end

--- Returns true if a file exists at `path`.
local function there(path: string): boolean
  local status, _ = Fs.status(path)
  return status ~= nil and status.exists
end

--- Returns the advice suffix for rewriting an unread database with this tool. If `root` is given, includes `cd` to
--- `root`; otherwise refers to running `cosmic test` in the project.
local function remedy(root: string?): string
  if root == nil then return "`cosmic test` in the project writes it again" end
  return "`cd " .. root .. " && cosmic test` writes it again"
end

--- Writes to stderr, once per process, that `verb` does not read the working database at `path` (for the project at
--- `root`, if given) and leaves it in place because its schema `schema` differs from this tool's ([`work.try_open`]).
--- A verb that prints this reads none of the database and stages nothing in it, because its code may misread rows
--- from another tool's schema. A lookup removes an older-schema file itself ([`work.try_open_older`]), so this notice
--- applies to a newer schema or a file held by another run.
function work.tell_other_schema(verb: string, path: string, schema: string, root?: string)
  local advice = remedy(root)
  if order_of(schema) == "newer" then
    -- Rebuilding a newer tool's database removes it, so advise running that tool first. In a cosmic checkout, advise
    -- running [`bin/cosmic`] alone because no other tool runs its tests.
    advice = "a newer tool wrote it" .. (if root == nil then "" elseif there(root .. "/bin/cosmic") then
      "; run bin/cosmic in " .. root else "; use that tool in " .. root .. ", or, for this one, " .. advice end)
  end
  tell_once("other_schema", path, verb .. ": " .. path .. " is of schema " .. schema ..
      ", not this tool's " .. version .. "; reading none of it and leaving it where it is: " ..
      advice)
end

--- Returns the schema version recorded in `db` if it differs from this module's, or nil if `db` records this module's
--- schema or none. Reads only `meta`. Returns nil and an error message if that read fails.
function work.other_schema(db: Sqlite.Handle): string?, string
  local found, trouble = schema_of(db)
  if found == nil or found == version then return nil, trouble end
  return found, ""
end

--- Copies the commits in `db`'s write-ahead log into the database file and empties the log, so the file alone holds
--- the last commit.
---
--- Two things rely on this:
---
--- - A reader that opens a database immutable reads only the file, never its log. [`Store.attach`] opens every
---   database this way, including `o/build.db` when a test declares it.
--- - A test's verdict is keyed by the bytes of its declared files ([`internal.build.declared_key`]), which name
---   `build.db` and not its log.
---
--- A run commits its build and keeps its handle open while tests run, so no close checkpoints the log first. Without
--- a checkpoint, such a test reads a file with no tables yet ("no such table: main.meta"), and two checkouts with the
--- same file bytes but different logs would share a verdict.
---
--- Waits at most `notice_ns` for a reader still on an older commit, rather than waiting as long as a write lock. A
--- checkpoint that stops short leaves the rest in the log, which SQLite still reads; only a reader of the file alone
--- sees an older commit. Does nothing if the file is in rollback mode and has no log.
local function checkpoint(db: Database)
  db:busy_timeout(notice_ns)
  local _, _ = db:rows("PRAGMA wal_checkpoint(TRUNCATE)")
  db:busy_timeout(wait_ns)
end

--- Ends the run's transaction and discards its changes. Does nothing if the transaction has already ended, including
--- when SQLite rolled it back on a full disk or file error as a statement failed.
function work.rollback(handle: work.Handle): boolean, string
  if handle.inside and handle.db:in_transaction() then
    local rolled_back, trouble = handle.db:exec("ROLLBACK")
    if not rolled_back then
      return false, tostring(trouble)
    end
  end
  handle.inside = false
  return true, ""
end

--- Ends the run's transaction, keeping its changes, and checkpoints them into the file ([`checkpoint`]). Does nothing
--- if the transaction has already ended.
function work.commit(handle: work.Handle): boolean, string
  if not handle.inside then
    return true, ""
  end
  local committed, trouble = handle.db:exec("COMMIT")
  if not committed then
    -- A failed COMMIT leaves SQLite's transaction open. Roll it back so
    -- close cannot keep a partial phase and `inside` stays truthful even
    -- when the database reports a deferred error here. The COMMIT's own
    -- trouble is the one reported.
    local _, _ = work.rollback(handle)
    return false, tostring(trouble)
  end
  handle.inside = false
  checkpoint(handle.db)
  return true, ""
end

--- Opens another transaction on the run, for a phase that comes after
--- the projection: the test runner's records, written together.
function work.begin(handle: work.Handle): boolean, string
  local begun, begun_why = handle.db:exec("BEGIN IMMEDIATE")
  if not begun and begun_why.kind == "cancelled" then
    return false, "interrupted while waiting for " .. handle.dir .. "/build.db"
  end
  if not begun then return false, begun_why.message end
  handle.inside = true
  mark_holder(build_paths.under(handle.dir).working)
  return true, ""
end

--- Returns true if `file` is covered by the source policy, or is a header whose declarations this stage generates.
local function is_input(file: string, own_tree: boolean): boolean
  if identity.is_input(file, own_tree) then
    return true
  end
  if own_tree then
    for _, derivation in ipairs(gen_syscalls.targets) do
      if file == derivation.target.header then
        return true
      end
    end
  end
  return false
end

--- The stat columns a row keeps for a staged file, as `stands` reads them from the second column on. For a file
--- staged before it settled, the times are not kept and read as -1, which is never a change time.
local STAT_COLUMNS <const> = "ifnull(size, 0), ifnull(mtime_ns, -1), ifnull(ctime_ns, -1), ifnull(ino, 0), ifnull(dev, 0)"

--- Returns true if a file with current stat `st` still matches `row` (a path followed by `STAT_COLUMNS`) from when it
--- was staged. Compares cells directly as they are read; a tree has thousands of rows and every tool start checks
--- them.
local function stands(row: Sqlite.Row, st: sys.Stat): boolean
  local ctime_ns = st.ctime_ns
  return st.size == row:integer(2) and file_time.ns(st.mtime, st.mtime_ns) == row:integer(3) and
    file_time.ns(st.ctime, ctime_ns) == row:integer(4) and
    st.ino == row:integer(5) and st.dev == row:integer(6)
end

--- Returns a map from path to boolean for every row in `table_name`, reporting whether the file's current stat in
--- `stats` still matches its staged row (or false if `stats` has no entry for that path). An unchanged file costs
--- only a stat and a comparison, never a query.
local function known_in(db: Sqlite.Handle, table_name: string,
                        stats: {string:sys.Stat}): mut {string:boolean}?, string
  local rows, trouble = db:query("SELECT path, " .. STAT_COLUMNS .. " FROM " .. table_name)
  if rows == nil then
    return nil, tostring(trouble)
  end
  local out: mut {string:boolean} = {}
  for row in rows:each() do
    local path = row:bytes(1)
    local st = stats[path]
    out[path] = st ~= nil and stands(row, st)
  end
  local failure = rows:failure()
  if failure ~= nil then
    return nil, tostring(failure)
  end
  return out, ""
end

--- `files` keeps the bytes; `tool` and `scanned` keep only what a stat
--- and a hash say about them. The put for each takes the bytes as its
--- sixth parameter and their hash, made once per read, as its seventh;
--- `todo` is one TODO's row, and `miss` one near miss's.
local puts: {string:string} = {
  files = "INSERT OR REPLACE INTO files (path, size, mtime_ns, ino, dev, " ..
    "sha256, data, ctime_ns) VALUES (?1, ?2, ?3, ?4, ?5, ?7, ?6, ?9)",
  tool = "INSERT OR REPLACE INTO tool (path, size, mtime_ns, ino, dev, " ..
    "sha256, ctime_ns) VALUES (?1, ?2, ?3, ?4, ?5, ?7, ?9)",
  scanned = "INSERT OR REPLACE INTO scanned (path, size, mtime_ns, ino, dev, " ..
    "sha256, ctime_ns) VALUES (?1, ?2, ?3, ?4, ?5, ?7, ?9)",
  linked = "INSERT OR REPLACE INTO linked (path, size, mtime_ns, ino, dev, " ..
    "sha256, kind, ctime_ns) VALUES (?1, ?2, ?3, ?4, ?5, ?7, ?8, ?9)",
  todo = "INSERT OR IGNORE INTO todos (sha256, line, last, text) " ..
    "VALUES (?1, ?2, ?3, ?4)",
  miss = "INSERT OR IGNORE INTO todo_misses (sha256, line, spelling) VALUES (?1, ?2, ?3)",
}

--- The largest file `scanned` reads for TODOs.
local scanned_limit = 1024 * 1024

--- How long a file's modification and change times must be in the past before
--- a stat is trusted to stand for its bytes.
local settle_ns = Clock.seconds(2)
work.now_ns = function(): integer return Clock.now_ns() end

--- Returns true if `known` ([`known_in`]) has no matching row for `file`. Removes `file` from `known` either way, so
--- the entries left at the end are the files the walk did not find.
local function moved(known: mut {string:boolean}, file: string): boolean
  local stood = known[file]
  known[file] = nil
  return stood ~= true
end

--- Returns true if any of the tool's recorded files or discovery directories changed. The walk that stages inputs
--- also records its directories, so a new input invalidates the fast path without listing an unchanged tree again.
---
--- Every start of the tool in a tree calls this ([`internal.build.fresh_tool`]), so each row is compared as it is
--- read instead of being stored in a table as [`known_in`] does.
local function tool_moved_in(db: Sqlite.Handle, root: string): boolean?, string
  local rows, trouble = db:query("SELECT path, " .. STAT_COLUMNS ..
      " FROM (SELECT path, size, mtime_ns, ctime_ns, ino, dev FROM tool_discovery " ..
      "UNION ALL SELECT path, size, mtime_ns, ctime_ns, ino, dev FROM tool)")
  if rows == nil then return nil, tostring(trouble) end
  local discovered = false
  local under_root = root .. "/"
  for row in rows:each() do
    local path = row:bytes(1)
    -- Every walk that stages the tool records a row for the root. Without that row, no walk has staged the tool.
    if path == "" then discovered = true end
    local st, _ = Fs.stat(under_root .. path)
    if st == nil or not stands(row, st) then
      local _, _ = rows:close()
      return true, ""
    end
  end
  local failure = rows:failure()
  if failure ~= nil then return nil, tostring(failure) end
  return not discovered, ""
end

function work.tool_moved(handle: work.Handle): boolean?, string
  return tool_moved_in(handle.db, handle.root)
end

--- Returns the sorted paths of staged inputs that changed, were replaced, or disappeared since [`work.stage`] read
--- them. A run checks the tree as staged, so a failure in a tree edited during the run lists these files and tells
--- you to run it again ([`work.moved_line`]). A file whose stat changed, or whose row was staged unsettled with no
--- timestamp, is hashed again and compared against the staged digest. Files added after staging are not included.
--- Returns nil and an error message if the table cannot be read.
function work.moved_since_stage(handle: work.Handle): {string}?, string
  local digests, digest_trouble = handle.db:rows("SELECT path, sha256 FROM files")
  if digests == nil then return nil, tostring(digest_trouble) end
  local staged_sha: mut {string:string} = {}
  for _, row in ipairs(digests) do
    staged_sha[row:text(1)] = row:text(2)
  end
  local paths: mut {string} = {}
  local stats: mut {string:sys.Stat} = {}
  for path in pairs(staged_sha) do
    paths[#paths + 1] = path
    local st, _ = Fs.stat(handle.root .. "/" .. path)
    if st ~= nil then stats[path] = st end
  end
  local known, trouble = known_in(handle.db, "files", stats)
  if known == nil then return nil, trouble end
  table.sort(paths)
  local out: mut {string} = {}
  for _, path in ipairs(paths) do
    local full = handle.root .. "/" .. path
    -- A file whose stat changed is compared against the staged digest, so a chmod or touch that leaves the bytes
    -- unchanged is not reported.
    local changed = stats[path] == nil
    if not changed and known[path] ~= true then
      local now, _ = Hash.hex_file("sha256", full)
      changed = now ~= staged_sha[path]
    end
    if changed then out[#out + 1] = path end
  end
  return out, ""
end

--- Returns the message a failed run adds when files changed during the run. Lists at most five paths and the count of
--- any remaining paths, or returns an empty string if `paths` is empty.
function work.moved_line(paths: {string}): string
  if #paths == 0 then return "" end
  local named: mut {string} = {}
  for i = 1, math.min(#paths, 5) do
    named[i] = paths[i]
  end
  local list = table.concat(named, ", ")
  if #paths > 5 then list = list .. (" and %d more"):format(#paths - 5) end
  return list .. " changed during the run, which checked the tree as staged; run it again"
end

--- Checks whether the tool's recorded inputs in the working database of `root` still match as [`work.tool_moved`]
--- would find them, and whether the boot hash from the last stage equals `boot_hash`.
---
--- Reads without writing to the database: no run is counted and nothing is committed, so a run checking the tree
--- across a boundary (such as CI, which hashes the database file and its write-ahead log across steps) sees them
--- unchanged. Without a write-ahead log, the file is opened immutable so no log is created. With a write-ahead log,
--- another connection has the database open, so it is read read-only through the log without writing to either file.
--- A run outside the tree calls this to check the checkout its tool was built from
--- ([`internal.build.reboot.stale_exit`]).
function work.tool_read_unwritten(root: string, boot_hash: string): work.Unwritten
  local directory, _ = build_paths.optional(root)
  if directory == nil then return "unknown" end
  local path = build_paths.under(directory).working
  local present_status, _ = Fs.status(path)
  local present = present_status ~= nil and present_status.exists
  if present ~= true then return "unknown" end
  local logged_status, _ = Fs.status(path .. "-wal")
  local logged = logged_status ~= nil and logged_status.exists
  local db, _ = Sqlite.open(path, { immutable = logged ~= true })
  if db == nil then return "unknown" end
  mapped(db)
  local schema, _ = schema_of(db)
  local answer: work.Unwritten = "unknown"
  if schema == version then
    local moved_now, _ = tool_moved_in(db, root)
    if moved_now == false then
      local recorded, _ = identity.recorded_boot_hash(db)
      if recorded ~= nil and recorded == boot_hash then answer = "fresh" end
    end
  end
  local _, _ = db:close()
  return answer
end

--- Writes one file's row: its stat, with the modification time kept
--- only once it has settled, its bytes, and their hash.
local function put_row(put: Sqlite.Statement, file: string, st: sys.Stat,
                       mtime_ns: integer, settled: boolean,
                       data: string, sha256: string, kind?: string): boolean, string
  local changed: Sqlite.Param = Sqlite.NULL
  if settled then
    changed = file_time.ns(st.ctime, st.ctime_ns)
  end
  local tag: Sqlite.Param = Sqlite.NULL
  if kind ~= nil then tag = kind end
  local ok, trouble = put:run({ file, st.size, if settled then mtime_ns else Sqlite.NULL end, st.ino, st.dev,
    Sqlite.blob(data), sha256, tag, changed })
  if not ok then
    return false, file .. ": " .. tostring(trouble)
  end
  return true, ""
end

--- Returns true if `file` is a patch record ([`internal/build/patch.tl`]), meaning a `.txt` file in `patch/<name>/`.
local function is_record(file: string): boolean
  return file:match("^patch/[^/]+/[^/]+%.txt$") ~= nil
end

--- Returns true if `file` holds TODOs belonging to this tree. A vendored tree, its pin, and everything under `patch/`
--- except a patch record belong to upstream. A patch record's find blocks belong to upstream too
--- ([`internal.build.todo_record`]).
local function holds_own_todos(file: string): boolean
  local first = identity.first_of(file)
  return first ~= "vendor" and (first ~= "patch" or is_record(file)) and
    not identity.is_static(file)
end

--- Records the TODOs in one file's bytes under their hash, and comments that open with a near miss of the spelling
--- (`miss`), unless a file with the same bytes is already recorded. Text that parses as a patch record is scanned as
--- a patch record wherever it sits, because the rows are keyed by the bytes alone. A patch record is not scanned for
--- near misses. Text holding neither `TODO` nor `FIXME`, or holding a NUL, is not scanned.
local function put_todos(put: Sqlite.Statement, miss: Sqlite.Statement, data: string,
                         sha256: string): boolean, string
  if (data:find("TODO", 1, true) == nil and data:find("FIXME", 1, true) == nil) or
      data:find("\0", 1, true) ~= nil then
    return true, ""
  end
  local record = TodoRecord.scan(data)
  if record == nil then
    for _, near in ipairs(todo_scan.misses(data)) do
      local ok, trouble = miss:run({ sha256, near.line, near.spelling })
      if not ok then
        return false, tostring(trouble)
      end
    end
  end
  local scanned = record or todo_scan.scan(data)
  for _, found in ipairs(scanned) do
    local ok, trouble = put:run({ sha256, found.line, found.last, found.text })
    if not ok then
      return false, tostring(trouble)
    end
  end
  return true, ""
end

--- Finalizes every statement `stage` prepared, by the `puts` key.
local function finish(put: {string:Sqlite.Statement})
  for _, statement in pairs(put) do
    statement:close()
  end
end

--- Deletes the rows `known` still holds, which the walk did not find.
local function forget(db: Database, table_name: string,
                      known: {string:boolean}): boolean, string
  for path in pairs(known) do
    local ok, why = db:run(
      "DELETE FROM " .. table_name .. " WHERE path = ?1", { text(path) })
    if not ok then
      return false, path .. ": " .. tostring(why)
    end
  end
  return true, ""
end

--- Returns a reason why the static asset `file` under `root` (with real path `real_root`) cannot be carried, or nil
--- if it is allowed. Refuses:
---
--- - any file [`identity.static_refusal`] rejects by name or size
--- - an asset whose path differs only in case from an earlier asset that a program would carry beside it (a tree must
---   build the same on a case-insensitive disk)
--- - a link that leads outside the project, which would make the executable depend on files outside the checkout
---
--- `seen` maps each lowercase asset path to the file staged there for each program ("" for a shared asset). Two
--- programs' own assets never collide, and a program's own asset at the path of a shared asset overrides the shared
--- one.
local function static_refusal(root: string, real_root: string, file: string, size: integer,
                              seen: mut {string: mut {string:string}}): string?
  local refusal = identity.static_refusal(file, size)
  if refusal ~= nil then return refusal end
  local asset = analysis_schema.static_asset(file)
  if asset == nil then return nil end
  local program = asset.program
  local lowered = asset.path:lower()
  local held: mut {string:string} = seen[lowered] or {}
  seen[lowered] = held
  local programs: mut {string} = {}
  for other in pairs(held) do
    programs[#programs + 1] = other
  end
  table.sort(programs)
  for _, other in ipairs(programs) do
    local earlier = assert(held[other], "a program listed holds a file")
    local spelled = analysis_schema.static_asset(earlier)
    if (spelled == nil or spelled.path ~= asset.path) and (other == program or other == "" or program == "") then
      return ("%s: differs from %s only in case; rename one, so the tree builds the same on a " ..
        "case-insensitive disk"):format(file, earlier)
    end
  end
  held[program] = file
  local real, trouble = Fs.absolute(root .. "/" .. file)
  if real == nil then return tostring(trouble) end
  if real:sub(1, #real_root + 1) ~= real_root .. "/" then
    return ("%s: a link to %s, outside the project; the executable would depend on a file " ..
      "the checkout does not hold"):format(file, real)
  end
  return nil
end

--- Returns the boot hash of the code this process runs. Uses the running binary's boot hash; during a boot, which
--- runs the tree's own code and carries no database, returns the boot hash of the tool it writes, computed over the
--- `tool` rows the stage wrote ([`identity.record_fingerprint`]'s `boot`). A stage records this hash as `staged_by`
--- ([`work.other_code`]).
local function running_tool(db: Sqlite.Handle): string?, string
  local boot_hash = Store.meta("boot_hash")
  if boot_hash ~= nil then
    return boot_hash, ""
  end
  return identity.hash_over(db, "1")
end

--- Finds the links of a stage; called by [`staging`].
local record Links
end

--- Link state collected during a walk: the root's ancestors (computed when the first link needs them) and the first
--- link that leads above the root.
local record Walking
  mut ancestors: mut {string:boolean}?
  mut above: string
end

--- Returns true if `file` under `root`, whose stat differs from its rows, still holds the same bytes (up to `size`,
--- as a stage reads it) as each table in `wanted`. This covers a file rewritten with identical bytes or a file whose
--- stat had not settled when staged, which a stage only rewrites with its new stat. `link_kind` is the kind of its
--- `linked` row. A stage's dry run ([`staging`]) continues past such a file. Returns false and a reason if a stage
--- would write different bytes or a row the table lacks.
local function same_bytes(db: Database, root: string, file: string, size: integer, wanted: {string:boolean},
                          link_kind?: string): boolean, string
  local data, read_trouble = Fs.read(root .. "/" .. file, size)
  if data == nil then return false, tostring(read_trouble) end
  local sha256 = Hash.hex_sha256(data)
  for _, table_name in ipairs({ "files", "tool", "scanned", "linked" }) do
    if wanted[table_name] == true then
      local sql = "SELECT sha256 FROM " .. table_name .. " WHERE path = ?1"
      local params: {Sqlite.Param} = { text(file) }
      if table_name == "linked" then
        sql = sql .. " AND kind = ?2"
        params = { text(file), text(link_kind or "") }
      end
      local row, trouble = db:one(sql, params)
      if trouble ~= nil then return false, tostring(trouble) end
      if row == nil or row:text(1) ~= sha256 then
        return false, file .. " moved since the last stage"
      end
    end
  end
  return true, ""
end

--- Completes a stage's dry run ([`staging`]) after the walk finds no changed files. Checks whether a stage would:
---
--- - delete a row for a file the walk did not find (held in `known`)
--- - re-scan links because the link finder code changed, a staged file's text has not been read for links yet, or a
---   link row has no matching file
--- - prune a TODO row
--- - record different code as having staged the tree
---
--- Returns nil and the first pending change found, or the staged summary if nothing would change.
local function dry_rest(db: Database, known: {string:{string:boolean}}): work.Staged?, string
  for _, table_name in ipairs({ "files", "tool", "scanned", "linked" }) do
    local gone = next((assert(known[table_name], "every table was read by the walk")))
    if gone ~= nil then return nil, gone .. " is gone since the last stage" end
  end
  -- Checks the code recorded by a stage ([`running_tool`]) and the link finder it keeps ([`links_finder`]): a process
  -- without a boot hash uses the tree's hash for both. A stage under the same boot hash (`links_boot`) found links
  -- with the code in `links_by`, which the tree still holds.
  local by, by_trouble = running_tool(db)
  if by == nil then return nil, by_trouble end
  local row, trouble = db:one("SELECT " ..
      "(SELECT value FROM meta WHERE key = 'staged_by') IS ?1 AND " ..
      "(SELECT value FROM meta WHERE key = 'links_boot') IS ?1 AND " ..
      "(SELECT value FROM meta WHERE key = 'links_by') IS NOT NULL AND " ..
      "NOT EXISTS (SELECT 1 FROM linked l WHERE NOT EXISTS (SELECT 1 FROM linked_texts t " ..
      "WHERE t.sha256 = l.sha256 AND t.kind = l.kind)) AND " ..
      "NOT EXISTS (SELECT 1 FROM linked_found WHERE (sha256, kind) NOT IN (SELECT sha256, kind FROM linked)) AND " ..
      "NOT EXISTS (SELECT 1 FROM linked_texts WHERE (sha256, kind) NOT IN (SELECT sha256, kind FROM linked)) AND " ..
      "NOT EXISTS (SELECT 1 FROM todos WHERE sha256 NOT IN " ..
      "(SELECT sha256 FROM files UNION SELECT sha256 FROM tool UNION SELECT sha256 FROM scanned)) AND " ..
      "NOT EXISTS (SELECT 1 FROM todo_misses WHERE sha256 NOT IN " ..
      "(SELECT sha256 FROM files UNION SELECT sha256 FROM tool UNION SELECT sha256 FROM scanned))",
    { text(by) })
  if row == nil then return nil, tostring(trouble) end
  if row:integer(1) ~= 1 then return nil, "the stage would record its code or find links again" end
  return { files = 0, read = 0, notes = {} }, ""
end

--- Returns the root standing that [`work.stage`] recorded on `handle`. Raises on an unstaged handle: every compile
--- and write reads a staged tree.
function work.standing(handle: work.Handle): tree.Standing
  return (assert(handle.standing, "the tree was not staged: work.stage tells a handle what its root is"))
end

--- Implements [`work.stage`] for `db`, the working database of `root`, with `handle` holding the run's database.
--- Without `handle`, runs a dry run that writes nothing: returns nil and the first pending change if staging would
--- write any row or if the tree was staged by code other than this process's.
local function staging(db: Database, root: string, own_tree: boolean, handle?: work.Handle): work.Staged?, string
  local dry = handle == nil
  -- Links are followed to their targets, so a project whose modules or tests are reached through a link
  -- (`lib -> ../shared/lib`) builds them. A link loop ends its branch rather than the stage. A link to a directory
  -- above the root is refused because the walk would stage everything under that directory except the root, where
  -- `skip` (asked only about paths under the root) stops nothing. The root's ancestors are tracked by device and
  -- inode, just as the walk tracks loops, so an alternate spelling of an ancestor (different case or a bind mount) is
  -- still recognized. A link to the root itself is a loop and ends there. A link to a sibling tree or an unrelated
  -- tree (`sys -> /usr`) is staged whole by design. A link to a directory that the walk also reaches by its real name
  -- is not followed ([`real_name.of`]), so its files are staged once however many links lead to it. Only links are
  -- stat'd, so a tree without links pays no extra cost.
  --
  -- Capture the root stat before listing: a concurrent addition after the list must not be hidden by a newer
  -- directory stat recorded after the walk.
  local discovery: mut {string:sys.Stat} = {}
  if own_tree then
    local st, trouble = Fs.stat(root)
    if st == nil then return nil, tostring(trouble) end
    discovery[""] = st
  end
  local skip_path = if own_tree then identity.skip_in_own_tree else identity.skip_input end
  -- Entries reached only by the link walk.
  local links_only: mut {string:boolean} = {}
  local link_skip = link_files.skipper(root)
  local function for_links(entry: string): boolean
    return not link_skip(entry)
  end
  -- Returns true if the build or the link checks do not read `path` by that name.
  local function not_read(path: string, name: string): boolean
    return skip_path(path, name) or link_skip(path)
  end
  local walking: Walking = { ancestors = nil, above = "" }
  local function skip(entry: string, name: string, kind: string): boolean
    local parent = entry:match("^(.*)/[^/]*$")
    if (parent ~= nil and links_only[parent] == true) or skip_path(entry, name) then
      if not for_links(entry) then
        return true
      end
      links_only[entry] = true
    end
    if own_tree and links_only[entry] ~= true and (kind == "dir" or kind == "link") then
      local st, _ = Fs.stat(root .. "/" .. entry)
      if st == nil then
        local link, _ = sys.lstat(root .. "/" .. entry)
        st = link
      end
      if st ~= nil then discovery[entry] = st end
    end
    if kind ~= "link" then
      return false
    end
    local known: mut {string:boolean} = walking.ancestors or {}
    if walking.ancestors == nil then
      walking.ancestors = known
      local path = root
      local last = ""
      while true do
        local st, _ = Fs.stat(path)
        if st == nil then
          break
        end
        local key = tostring(st.dev) .. ":" .. tostring(st.ino)
        if key == last then
          break
        end
        if last ~= "" then
          known[key] = true
        end
        last = key
        path = path .. "/.."
      end
    end
    -- A link that leads nowhere is not walked, so it is ignored.
    local st, _ = Fs.stat(root .. "/" .. entry)
    if st ~= nil and known[tostring(st.dev) .. ":" .. tostring(st.ino)] == true then
      if walking.above == "" then
        local target, _ = Fs.absolute(root .. "/" .. entry)
        walking.above = root .. "/" .. entry .. ": a link to " .. (target or "a directory") ..
          ", above the root, whose whole tree would be staged"
      end
      return true
    end
    if real_name.of(root, entry, skip_path) == nil then return false end
    if real_name.of(root, entry, not_read) ~= nil then return true end
    -- The build reads the files by their real names, and only the link checks need this one.
    links_only[entry] = true
    return false
  end
  local walked, walk_trouble = Fs.walk(root, { follow = true, skip = skip })
  if walked == nil then
    return nil, tostring(walk_trouble)
  end
  if walking.above ~= "" then
    return nil, walking.above
  end
  local files: {string} = walked
  -- Read `now` before taking stats so no stat is treated as settled if it was not settled when read.
  local now = work.now_ns()
  local stats: mut {string:sys.Stat} = {}
  for _, file in ipairs(files) do
    local st, stat_trouble = Fs.stat(root .. "/" .. file)
    if st == nil then return nil, tostring(stat_trouble) end
    stats[file] = st
  end
  local known: mut {string:mut {string:boolean}} = {}
  for _, table_name in ipairs({ "files", "tool", "scanned", "linked" }) do
    local rows, trouble = known_in(db, table_name, stats)
    if rows == nil then
      return nil, trouble
    end
    known[table_name] = rows
  end
  local put: mut {string:Sqlite.Statement} = {}
  for _, name in ipairs({ "files", "tool", "scanned", "linked", "todo", "miss" }) do
    local statement, trouble = db:prepare((assert(puts[name], "every name listed has its put")))
    if statement == nil then
      finish(put)
      return nil, tostring(trouble)
    end
    put[name] = statement
  end
  -- Prepared by the loop above, one for each name it lists.
  local put_files = assert(put["files"], "every put was prepared")
  local put_tool = assert(put["tool"], "every put was prepared")
  local put_scanned = assert(put["scanned"], "every put was prepared")
  local put_linked = assert(put["linked"], "every put was prepared")
  local put_todo = assert(put["todo"], "every put was prepared")
  local put_miss = assert(put["miss"], "every put was prepared")
  local staged: work.Staged = { files = 0, read = 0, notes = {} }
  -- The real path of `root`, once a static asset asks for it, and the
  -- static paths seen by their lowercase spelling.
  local real_root: string? = nil
  local static_seen: mut {string: mut {string:string}} = {}
  -- The text of each file of `linked` read here, by path.
  local texts: mut {string:string} = {}

  for _, file in ipairs(files) do
    local only = links_only[file] == true
    local input = not only and is_input(file, own_tree)
    local tool = not only and identity.is_tool(file, own_tree)
    local scan = not only and not input and not tool and holds_own_todos(file)
    -- Asked by its name first: most files are Teal, which has no kind here.
    local link_kind = link_files.checked(file, own_tree)
    if link_kind ~= nil and not for_links(file) then link_kind = nil end
    local st = stats[file]!
    if scan and st.size > scanned_limit then
      scan = false
    end
    if input and identity.is_static(file) then
      local static_root: string
      if real_root ~= nil then
        static_root = real_root
      else
        local resolved, resolve_trouble = Fs.absolute(root)
        if resolved == nil then
          finish(put)
          return nil, tostring(resolve_trouble)
        end
        static_root = resolved
        real_root = resolved
      end
      local refusal = static_refusal(root, static_root, file, st.size, static_seen)
      if refusal ~= nil then
        finish(put)
        return nil, refusal
      end
    end
    if input or tool or scan or link_kind ~= nil then
      if input or tool then
        staged.files = staged.files + 1
      end
      local write_files = input and moved(known["files"]!, file)
      local write_tool = tool and moved(known["tool"]!, file)
      local write_scanned = scan and moved(known["scanned"]!, file)
      local write_linked = link_kind ~= nil and moved(known["linked"]!, file)
      if write_files or write_tool or write_scanned or write_linked then
        -- Stat again: the initial stat may be thousands of files old, and each row records the stat under which its
        -- bytes were read. Re-check size limits against the new stat.
        local stat, stat_trouble = Fs.stat(root .. "/" .. file)
        if stat == nil then
          finish(put)
          return nil, tostring(stat_trouble)
        end
        local refusal = if input and identity.is_static(file) then identity.static_refusal(file, stat.size) else nil end
        if refusal ~= nil then
          finish(put)
          return nil, refusal
        end
        local too_long = write_scanned and stat.size > scanned_limit
        if dry and too_long then
          finish(put)
          return nil, file .. " moved since the last stage"
        end
        -- A log that grew past the limit since the initial stat is skipped, just as the next stage's first stat would
        -- skip it.
        if too_long and not write_linked then continue end
        if dry then
          local same, why = same_bytes(db, root, file, stat.size, { files = write_files, tool = write_tool,
            scanned = write_scanned, linked = write_linked }, link_kind)
          if not same then
            finish(put)
            return nil, why
          end
          continue
        end
        local mtime_ns = file_time.ns(stat.mtime, stat.mtime_ns)
        local settled = math.max(mtime_ns, file_time.ns(stat.ctime, stat.ctime_ns)) < now - settle_ns
        -- At most the size the stat saw: a file that grows while it is
        -- read (a strace log in the tree, written as this run reads)
        -- is staged as it stood at the stat, not read without end.
        local data, read_trouble = Fs.read(root .. "/" .. file, stat.size)
        if data == nil then
          finish(put)
          return nil, tostring(read_trouble)
        end
        staged.read = staged.read + 1
        if write_files and identity.is_static(file) and
            (file:match("%.tl$") ~= nil or file:match("%.tmpl$") ~= nil) then
          local note = file .. ": a static asset, so it is carried as an asset and is no module"
          staged.notes[#staged.notes + 1] = note
          log:complain(note)
        end
        local sha256 = Hash.hex_sha256(data)
        if (input or tool or scan) and holds_own_todos(file) then
          local ok, why = put_todos(put_todo, put_miss, data, sha256)
          if not ok then
            finish(put)
            return nil, file .. ": " .. why
          end
        end
        local content: string = data
        local function write(wanted: boolean, statement: Sqlite.Statement, kind?: string): boolean, string
          if not wanted then
            return true, ""
          end
          return put_row(statement, file, stat, mtime_ns, settled, content, sha256, kind)
        end
        local ok, why = write(write_files, put_files)
        if ok then
          ok, why = write(write_tool, put_tool)
        end
        if ok then
          ok, why = write(write_scanned and not too_long, put_scanned)
        end
        if ok and write_linked and link_kind ~= nil then
          texts[file] = data
          ok, why = write(true, put_linked, link_kind)
        end
        if not ok then
          finish(put)
          return nil, file .. ": " .. why
        end
      end
    end
  end
  -- Directory stats only let a later run detect tool changes without walking the tree ([`work.tool_moved`]); a dry
  -- run already walked every directory.
  if own_tree and not dry then
    local cleared, trouble = db:exec("DELETE FROM tool_discovery")
    if not cleared then
      finish(put)
      return nil, tostring(trouble)
    end
    local discovery_put, prepare_trouble = db:prepare(
      "INSERT INTO tool_discovery (path, size, mtime_ns, ctime_ns, ino, dev) " ..
        "VALUES (?1, ?2, ?3, ?4, ?5, ?6)")
    if discovery_put == nil then
      finish(put)
      return nil, tostring(prepare_trouble)
    end
    for path, st in pairs(discovery) do
      local mtime_ns = file_time.ns(st.mtime, st.mtime_ns)
      local ctime_ns = file_time.ns(st.ctime, st.ctime_ns)
      local settled = math.max(mtime_ns, ctime_ns) < now - settle_ns
      local saved, why = discovery_put:run({ path, st.size, if settled then mtime_ns else Sqlite.NULL end,
        if settled then ctime_ns else Sqlite.NULL end, st.ino, st.dev })
      if not saved then
        discovery_put:close()
        finish(put)
        return nil, tostring(why)
      end
    end
    discovery_put:close()
  end
  finish(put)
  if dry then
    return dry_rest(db, known)
  end
  for _, table_name in ipairs({ "files", "tool", "scanned", "linked" }) do
    local forgot, forget_trouble = forget(db, table_name,
      (assert(known[table_name], "every table forgotten was read above")))
    if not forgot then
      return nil, forget_trouble
    end
  end
  local found, found_trouble = Links.find_links(assert(handle, "a stage that writes holds the database"), texts)
  if not found then
    return nil, found_trouble
  end
  for _, table_name in ipairs({ "todos", "todo_misses" }) do
    local pruned, prune_trouble = db:exec(
      "DELETE FROM " .. table_name .. " WHERE sha256 NOT IN " ..
        "(SELECT sha256 FROM files UNION SELECT sha256 FROM tool " ..
        "UNION SELECT sha256 FROM scanned)")
    if not pruned then
      return nil, tostring(prune_trouble)
    end
  end
  local by, by_trouble = running_tool(db)
  if by == nil then
    return nil, by_trouble
  end
  local recorded, record_trouble = db:run(
    "INSERT OR REPLACE INTO meta (key, value) VALUES ('staged_by', ?1)", { text(by) })
  if not recorded then
    return nil, tostring(record_trouble)
  end
  return staged, ""
end

--- Stages the tree into the working database in one pass. Reads project inputs into `files`. In cosmic's own tree,
--- also fingerprints the tool's sources into `tool`, everything else the walk finds into `scanned`, and each file
--- checked for links into `linked`. Each file is stat'd once, stat'd again just before reading, read at most once,
--- and scanned for TODOs and links at the same time. A file whose stat matches its row is not read. A file that is
--- new or whose stat differs is read, hashed, and written. A file the walk does not find is deleted. Only changes are
--- written to the database.
---
--- The walk also covers paths where `cosmic fix` checks links ([`link_files.skipper`]). Files reached only by that
--- walk (doc/'s prose, `.claude/`) are staged into `linked` alone. `standing` describes how `root` relates to the
--- running tool and is stored on `handle`. Whether `root` is cosmic's own tree determines which files are tool
--- sources, so it is part of what a stage reads.
function work.stage(handle: work.Handle, standing: tree.Standing): work.Staged?, string
  handle.standing = standing
  return staging(handle.db, handle.root, standing.own, handle)
end

--- Opens and returns the working database of `root` read-only and holding no lock, if a stage would write nothing to
--- it. That means no file was moved, added, or removed since the last stage, this process's code staged the database
--- and found its links, and every file in it has had its links read ([`staging`]'s dry run). A file run uses this
--- when another run holds the write lock ([`cmd/cosmic/dispatch.tl`]). If what that run last committed matches the
--- tree, it is what a stage of its own would leave, so the file run does not need to wait for the lock to know
--- whether its projection holds. The database is opened as [`work.tool_read_unwritten`] opens it. Returns nil and an
--- error message if the database is missing, has another schema, or a stage would write any row. The caller closes
--- the database. `standing` is what `root` is to the running tool ([`work.stage`]).
function work.settled_read(root: string, standing: tree.Standing): Database?, string
  local directory, _ = build_paths.optional(root)
  if directory == nil then return nil, "no build directory" end
  local path = build_paths.under(directory).working
  local present_status, _ = Fs.status(path)
  if present_status == nil or not present_status.exists then return nil, "no working database" end
  local logged_status, _ = Fs.status(path .. "-wal")
  local logged = logged_status ~= nil and logged_status.exists
  local db, open_trouble = Sqlite.open(path, { immutable = not logged })
  if db == nil then return nil, tostring(open_trouble) end
  mapped(db)
  local schema, _ = schema_of(db)
  if schema ~= version then
    local _, _ = db:close()
    return nil, "the working database is of another schema"
  end
  local typed, hold_trouble = Sqlite.hold(db, work_schema.Database)
  if typed == nil then
    local _, _ = db:close()
    return nil, tostring(hold_trouble)
  end
  -- Leave one read transaction open for the caller so the dry stage and later reads (the boot fingerprint, the run's
  -- stamp key) see the same commit from the lock holder, not separate commits. Closing the database ends it.
  local begun, begun_why = typed:exec("BEGIN")
  if not begun then
    local _, _ = typed:close()
    return nil, tostring(begun_why)
  end
  local staged, trouble = staging(typed, root, standing.own, nil)
  if staged == nil then
    local _, _ = typed:close()
    return nil, trouble
  end
  return typed, ""
end

--- Returns the code that `db` records as having staged it (`meta`'s `staged_by`, [`work.stage`]) if it differs from
--- the code this process runs ([`running_tool`]): the recorded boot hash, or "" if none is recorded (as in a database
--- staged by an older tool). Returns nil if the recorded code matches this process's code. A process without a boot
--- hash runs the tree's own code, as a boot does, so it treats the tree's code as last staged in `db` as its own.
---
--- A reader that reads rows it did not stage itself (when another run holds the database, or when the check before
--- the verb proceeded without holding the tool to the tree, [`reboot.unchecked`]) skips any database staged by other
--- code. What that code wrote, and how it keyed its parses and compiles, may not mean what this code expects. Returns
--- nil and an error message if the read fails.
function work.other_code(db: Sqlite.Handle): string?, string
  local row, trouble = db:one("SELECT value FROM meta WHERE key = 'staged_by'")
  if row == nil then
    if trouble ~= nil then return nil, tostring(trouble) end
    return "", ""
  end
  -- Another code may have staged this file with a different schema, so the value may have any type.
  local recorded = row:as_text(1) or ""
  local own, own_trouble = running_tool(db)
  if own == nil then
    return nil, own_trouble
  end
  if recorded == own then
    return nil, ""
  end
  return recorded, ""
end

--- Returns a phrase naming `code` for messages. `code` is the boot hash a database records for the tool that wrote it
--- ([`work.other_code`]), or "" if the database records none.
function work.code_name(code: string): string
  if code == "" then return "a tool that recorded no code of its own" end
  return "the tool of boot hash " .. code:sub(1, 12)
end

--- Writes a message to stderr once per process stating that `verb` reads none of the working database at `path` (for
--- the project at `root`, if known) because it was staged by `code` rather than this tool's code
--- ([`work.other_code`]).
function work.tell_other_code(verb: string, path: string, code: string, root?: string)
  tell_once("other_code " .. code, path, verb .. ": " .. path .. " was staged by " ..
      work.code_name(code) .. ", not this tool's; reading none of it, which this tool's " ..
      "code may misread: " .. remedy(root))
end

--- Returns the identity of the link-finding code this process runs, or nil and an error message on failure. `meta`
--- stores this identity as `links_by` and the running tool's boot hash as `links_boot`. A tool whose boot hash
--- matches `links_boot` runs the code in `links_by`. Any other tool computes the identity by hashing each module that
--- `require` reaches from [`internal.build.link_files`], by name and code text ([`internal.build.code_text`]) as held
--- in the binary, so only an edit to that code re-reads every file's links.
---
--- A boot runs the tree's own code and carries no database. It computes the identity the same way from the tree's
--- code ([`identity.links_code`]), so neither a boot after editing only the core's C nor a tool after a boot re-reads
--- every file's links. It also stores the boot hash of the tool it writes ([`identity.record_fingerprint`]'s `boot`)
--- as `links_boot`, so that tool reuses the boot's rows without recomputing the identity. The identity covers only
--- the Teal code, not the core, seed, or bridge that run it: links are found with Lua patterns and the lexer of
--- internal.build.c_tokens.
local function links_finder(db: Database): string?, string
  local boot_hash = Store.meta("boot_hash")
  if boot_hash == nil then
    local fingerprint, trouble = identity.hash_over(db, "1")
    if fingerprint == nil then
      return nil, trouble
    end
    local code, code_trouble = identity.links_code(db)
    if code == nil then
      return nil, code_trouble
    end
    local ok, record_trouble = db:run(
      "INSERT OR REPLACE INTO meta (key, value) VALUES ('links_boot', ?1)", { text(fingerprint) })
    if not ok then
      return nil, tostring(record_trouble)
    end
    return code, ""
  end
  local last, last_trouble = db:rows(
    "SELECT key, value FROM meta WHERE key IN ('links_boot', 'links_by')")
  if last == nil then
    return nil, tostring(last_trouble)
  end
  local recorded: mut {string:string} = {}
  for _, row in ipairs(last) do
    recorded[row:text(1)] = row:text(2)
  end
  if recorded["links_boot"] == boot_hash and recorded["links_by"] ~= nil then
    return recorded["links_by"], ""
  end
  local carried = CodeHash.carried(Store.source, Store.withheld)
  local names, reach_trouble = CodeWalk.reach(CodeWalk.links, carried.requires)
  if names == nil then
    return nil, tostring(reach_trouble)
  end
  -- A module of the walk with no source (a native module) is left out of the identity, not hashed as empty.
  local finder, refused = CodeHash.identity({ names = names, hash = CodeHash.of(carried.source) })
  if finder == nil then
    return nil, refused
  end
  local ok, trouble = db:run(
    "INSERT OR REPLACE INTO meta (key, value) VALUES ('links_boot', ?1)", { text(boot_hash) })
  if not ok then
    return nil, tostring(trouble)
  end
  return finder, ""
end

--- Reads the links of each file in `linked` whose text is not yet in `linked_texts` ([`link_files.found`]). Uses
--- `texts` if the stage already read the file, or reads the file from disk. If a file read from disk has changed
--- since staging, updates its `linked` row so it is staged again next time. Clears all rows first if the link-finding
--- code differs from the code that produced them, and deletes rows that no file references afterward.
function Links.find_links(handle: work.Handle, texts: {string:string}): boolean, string
  local db = handle.db
  local finder, finder_trouble = links_finder(db)
  if finder == nil then
    return false, finder_trouble
  end
  local last, last_trouble = db:one("SELECT value FROM meta WHERE key = 'links_by'")
  if last_trouble ~= nil then
    return false, tostring(last_trouble)
  end
  if last == nil or last:text(1) ~= finder then
    for _, statement in ipairs({ "DELETE FROM linked_found", "DELETE FROM linked_texts" }) do
      local ok, trouble = db:exec(statement)
      if not ok then
        return false, tostring(trouble)
      end
    end
    local ok, trouble = db:run(
      "INSERT OR REPLACE INTO meta (key, value) VALUES ('links_by', ?1)", { text(finder) })
    if not ok then
      return false, tostring(trouble)
    end
  end
  local unread, unread_trouble = db:rows(
    "SELECT path, kind, sha256, size FROM linked l WHERE NOT EXISTS (SELECT 1 FROM linked_texts t " ..
      "WHERE t.sha256 = l.sha256 AND t.kind = l.kind) ORDER BY path")
  if unread == nil then
    return false, tostring(unread_trouble)
  end
  for _, row in ipairs(unread) do
    local path, kind, sha256 = row:text(1), row:text(2), row:text(3)
    local data = texts[path]
    if data == nil then
      -- Read at most the staged size, as staging does: a file that grew meanwhile fails the digest check below rather
      -- than the read.
      local read, read_trouble = Fs.read(handle.root .. "/" .. path, row:integer(4))
      if read == nil then
        return false, tostring(read_trouble)
      end
      data = read
      local now_hash = Hash.hex_sha256(data)
      if now_hash ~= sha256 then
        sha256 = now_hash
        local ok, trouble = db:run(
          "UPDATE linked SET sha256 = ?2, mtime_ns = NULL WHERE path = ?1",
          { text(path), text(sha256) })
        if not ok then
          return false, tostring(trouble)
        end
      end
    end
    local fresh, fresh_trouble = db:one(
      "INSERT OR IGNORE INTO linked_texts (sha256, kind) VALUES (?1, ?2) RETURNING 1",
      { text(sha256), text(kind) })
    if fresh_trouble ~= nil then
      return false, tostring(fresh_trouble)
    end
    if fresh ~= nil then
      for ordinal, entry in ipairs(link_files.found(kind, data)) do
        local link = entry.link
        local ok, trouble = db:run(
          "INSERT INTO linked_found (sha256, kind, ordinal, line, column, form, text, " ..
            "target, own) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
          { text(sha256), text(kind), { integer = ordinal }, { integer = link.line },
            { integer = link.column }, text(link.form), text(link.text), text(link.target),
            { integer = if entry.own then 1 else 0 end } })
        if not ok then
          return false, path .. ": " .. tostring(trouble)
        end
      end
    end
  end
  for _, name in ipairs({ "linked_found", "linked_texts" }) do
    -- Use IN so SQLite reads `linked` into an index once, because `linked` has no index by hash.
    local ok, trouble = db:exec("DELETE FROM " .. name .. " WHERE (sha256, kind) NOT IN (SELECT sha256, kind FROM linked)")
    if not ok then
      return false, tostring(trouble)
    end
  end
  return true, ""
end

--- Reads and returns every TZif file under `dir` (a `zoneinfo` tree like `vendor/tzdata`), keyed by zone name (its
--- path under `dir`). Follows links to other zones (such as system zoneinfo aliases) and stores the target's contents
--- under the link's name.
function work.read_zoneinfo(dir: string): {string:string}?, string
  local names, trouble = Fs.walk(dir, { follow = true })
  if names == nil then
    return nil, tostring(trouble)
  end
  local zones: mut {string:string} = {}
  for _, name in ipairs(names) do
    local data, read_trouble = Fs.read(dir .. "/" .. name)
    if data == nil then
      return nil, tostring(read_trouble)
    end
    zones[name] = data
  end
  return zones, ""
end

--- Returns every zone in `db`'s `zoneinfo` table, keyed by name, or an empty table if `db` has no `zoneinfo` table.
function work.zoneinfo_of(db: Sqlite.Handle): {string:string}?, string
  local absent, trouble = counted_none(db,
    "SELECT count(*) FROM sqlite_schema WHERE type = 'table' AND name = 'zoneinfo'")
  if absent == nil then
    return nil, trouble
  end
  local zones: mut {string:string} = {}
  if absent then
    return zones, ""
  end
  local rows, rows_trouble = db:rows("SELECT name, data FROM zoneinfo")
  if rows == nil then
    return nil, tostring(rows_trouble)
  end
  for _, row in ipairs(rows) do
    zones[row:text(1)] = row:bytes(2)
  end
  return zones, ""
end

--- Replaces every row of `db`'s `zoneinfo` table with `zones`, keyed by name. Writes rows in name order so the
--- table's rowids depend only on the zones: a boot writes the tree's zones this way, and `cosmic refresh` writes a
--- fetched release's zones the same way, so identical zones produce identical tables.
function work.write_zones(db: Sqlite.Handle, zones: {string:string}): boolean, string
  local cleared, trouble = db:exec("DELETE FROM zoneinfo")
  if not cleared then
    return false, tostring(trouble)
  end
  local names: mut {string} = {}
  for name in pairs(zones) do
    names[#names + 1] = name
  end
  table.sort(names)
  for _, name in ipairs(names) do
    local ok, why = db:run(
      "INSERT INTO zoneinfo (name, data) VALUES (?1, ?2)",
      { text(name), { blob = zones[name] } })
    if not ok then
      return false, tostring(why)
    end
  end
  return true, ""
end

--- Replaces the zones the binary will carry with `zones`, by name.
function work.put_zoneinfo(handle: work.Handle, zones: {string:string}): boolean, string
  return work.write_zones(handle.db, zones)
end

--- A file `web_assets` carries, as the vendored trees hold it: the table
--- `name`, the `tree` directory under `vendor/` and the `path` in it.
local record WebFile
  name: string
  tree: string
  path: string
end

--- The files `web_assets` carries.
local web_files: {WebFile} = {
  { name = "htmx.min.js", tree = "htmx", path = "dist/htmx.min.js" },
  { name = "htmx-ext-sse.min.js", tree = "htmx-ext-sse", path = "dist/sse.min.js" },
}

--- Reads and returns the `web_assets` files from the trees under `vendor` (a checkout's `vendor/` directory), hashed
--- and in name order.
function work.read_web_assets(vendor: string): {work.WebAsset}?, string
  local assets: mut {work.WebAsset} = {}
  for _, file in ipairs(web_files) do
    local pin, pin_trouble = Fs.read(vendor .. "/" .. file.tree .. "/PIN")
    if pin == nil then
      return nil, tostring(pin_trouble)
    end
    local pinned = pin:match("^version%s+(%S+)") or pin:match("\nversion%s+(%S+)")
    if pinned == nil then
      return nil, vendor .. "/" .. file.tree .. "/PIN names no version"
    end
    local data, read_trouble = Fs.read(vendor .. "/" .. file.tree .. "/" .. file.path)
    if data == nil then
      return nil, tostring(read_trouble)
    end
    assets[#assets + 1] = { name = file.name, data = data,
      sha256 = Hash.hex_sha256(data), sha384 = Codec.base64(Hash.digest("sha384", data)),
      version = pinned }
  end
  table.sort(assets, function(a: work.WebAsset, b: work.WebAsset): boolean
    return a.name < b.name
  end)
  return assets, ""
end

--- Returns every row of `db`'s `web_assets` table in name order, or an empty list if `db` has no `web_assets` table.
function work.web_assets_of(db: Sqlite.Handle): {work.WebAsset}?, string
  local absent, trouble = counted_none(db,
    "SELECT count(*) FROM sqlite_schema WHERE type = 'table' AND name = 'web_assets'")
  if absent == nil then
    return nil, trouble
  end
  local assets: mut {work.WebAsset} = {}
  if absent then
    return assets, ""
  end
  local rows, rows_trouble = db:rows(
    "SELECT name, data, sha256, sha384, version FROM web_assets ORDER BY name")
  if rows == nil then
    return nil, tostring(rows_trouble)
  end
  for _, row in ipairs(rows) do
    assets[#assets + 1] = { name = row:text(1), data = row:bytes(2),
      sha256 = row:text(3), sha384 = row:text(4), version = row:text(5) }
  end
  return assets, ""
end

--- Replaces the files the binary will carry under `/_web/` with `assets`.
function work.put_web_assets(handle: work.Handle, assets: {work.WebAsset}): boolean, string
  local cleared, trouble = handle.db:exec("DELETE FROM web_assets")
  if not cleared then
    return false, tostring(trouble)
  end
  for _, asset in ipairs(assets) do
    local ok, why = handle.db:run(
      "INSERT INTO web_assets (name, data, sha256, sha384, version) " ..
        "VALUES (?1, ?2, ?3, ?4, ?5)",
      { text(asset.name), { blob = asset.data }, text(asset.sha256), text(asset.sha384),
        text(asset.version) })
    if not ok then
      return false, tostring(why)
    end
  end
  return true, ""
end

--- Writes this run's row into `builds`.
function work.record(handle: work.Handle, ms: integer, staged: work.Staged,
                     compiled: integer, cached: integer,
                     verdict: string): boolean, string
  local answered, answer_why = handle.db:run(
    "INSERT OR REPLACE INTO builds (run, ms, files, read, compiled, cached, " ..
      "verdict) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
    { integer(handle.run), integer(ms), integer(staged.files),
      integer(staged.read), integer(compiled), integer(cached), text(verdict) })
  if not answered then return false, tostring(answer_why) end
  return answered, ""
end

--- Closes the database, keeping whatever a still-open transaction
--- did. The handle is finished after this.
function work.close(handle: work.Handle): boolean, string
  local committed, trouble = work.commit(handle)
  if not committed then
    local _, _ = handle.db:close()
    return false, trouble
  end
  local done, done_why = handle.db:close()
  if not done then return false, tostring(done_why) end
  return true, ""
end

--- Closes the database, discarding whatever a still-open transaction did.
--- The handle is finished after this.
function work.abort(handle: work.Handle): boolean, string
  local rolled_back, trouble = work.rollback(handle)
  local closed, close_trouble = handle.db:close()
  if not rolled_back then
    return false, trouble
  end
  if not closed then
    return false, tostring(close_trouble)
  end
  return true, ""
end

return work
