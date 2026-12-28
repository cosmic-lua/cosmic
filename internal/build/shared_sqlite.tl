--- Shared SQLite helpers for the caches used across checkouts: compiles and parses
--- ([`internal.build.shared_compiles`]) and verdicts ([`internal.build.shared_verdicts`]). Both open their SQLite
--- file in write-ahead mode with a busy timeout, retry busy results within a bounded wait, keep rows for the same
--- age, and empty a damaged file ([`shared_sqlite.mend`]).
---
--- This module is part of the test harness through internal.build.shared_verdicts. Any edit that changes its bytecode
--- moves every verdict key, which is the cost of sharing it with the compile cache. It uses the raw clock binding
--- because the harness cannot reach cosmic.clock.

local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local Wasm = require("internal.cosmic.wasm")
local formats = require("internal.build.cache_formats")

local record shared_sqlite
  --- Duration in nanoseconds that an unused row is kept: thirty days, matching unused paths in a cache.
  KEPT_NS: integer
end

shared_sqlite.KEPT_NS = 30 * 24 * 3600 * 1000000000

-- One millisecond in nanoseconds, the unit of SQLite's busy timeout. cosmic.clock (which provides `ms` and `ceil`) is
-- not reachable from the harness (internal/build/harness_epoch.tl's `library`).
local MS <const> = 1000 * 1000

--- Duration in nanoseconds that a statement waits on another run's lock. Each cache's transactions are short.
local busy_ns <const> = 10000 * MS

--- Runs `attempt` until it succeeds, retrying every ten milliseconds while it fails because another connection holds
--- a lock (checked by SQLite's error code, not its message). Stops once `wait_ns` have passed since the first try on
--- the monotonic clock. Returns true and "" on success, or false and an error message on another error code, a caught
--- signal, a clock failure, or a lock failure after the wait expires.
function shared_sqlite.while_locked(attempt: function(): (true) | (nil, Failure), wait_ns: integer): boolean, string
  local started, clock_trouble = sys.clock_gettime(sys.CLOCK_MONOTONIC)
  if started == nil then return false, clock_trouble end
  local deadline = started + wait_ns
  while true do
    local done, why = attempt()
    if done then return true, "" end
    if why.kind == "cancelled" or (why.code ~= Sqlite.BUSY and why.code ~= Sqlite.LOCKED) then
      return false, tostring(why)
    end
    local now, now_trouble = sys.clock_gettime(sys.CLOCK_MONOTONIC)
    if now == nil then return false, now_trouble end
    if now >= deadline then return false, tostring(why) end
    local _, _ = sys.nanosleep(math.min(10 * MS, deadline - now))
  end
end

--- Formats an error message for a statement that failed to `what` because of `why`. Includes SQLite's extended code,
--- which distinguishes cases that `disk I/O error` does not (a read, a write, a sync, or a temporary file that could
--- not be created).
function shared_sqlite.unsettled(what: string, why: Failure): string
  local code = why.extended_code or why.code
  return what .. ": " .. why.message .. (if code ~= nil then " (SQLite " .. tostring(code) .. ")" else "" end)
end

--- Runs `steps` in one transaction on `db`, taking the write lock at the start and rolling back all changes if any
--- step fails. Returns true and "" on success, or false and an error message: either the message from `steps`, or
--- [`shared_sqlite.unsettled`]'s message if the transaction failed to begin or commit.
function shared_sqlite.transact(db: Sqlite.Handle, steps: function(): (boolean, string)): boolean, string
  local doing, said = "begin", ""
  local done, why = db:transact(function(): (true) | (nil, Failure)
    doing = "commit"
    local ok, trouble = steps()
    if ok then return true end
    said = trouble
    return nil, Failure.new(trouble)
  end)
  if done then return true, "" end
  return false, if said ~= "" then said else shared_sqlite.unsettled(doing, why) end
end

--- Puts `db` in write-ahead mode so one run's reads never wait on another run's write. The switch is one statement
--- that reads the file header and then writes it. If another connection holds the write lock between those two steps,
--- as when two runs meet a fresh cache, SQLite returns "database is locked" at once and calls no busy handler. If
--- another connection holds the whole file, a busy handler would wait out the busy timeout on each try.
---
--- Because of this, the switch runs with no busy timeout and [`shared_sqlite.while_locked`] retries it. Once the
--- other connection writes the switch, this connection reads the header and has nothing to write. Any returned mode
--- other than "wal" is a failure, except in a page, whose SQLite has no such mode.
local function to_wal(db: Sqlite.Handle, wait_ns: integer): boolean, string
  return shared_sqlite.while_locked(function(): (true) | (nil, Failure)
    local rows, why = db:rows("PRAGMA journal_mode = WAL")
    if rows == nil then
      -- Preserve SQLite's error code, which determines whether to retry.
      return nil, Failure.coded(shared_sqlite.unsettled("switch to write-ahead mode", why), why.code or Sqlite.ERROR,
        why.extended_code, why.kind)
    end
    local mode = if rows[1] ~= nil then rows[1]:text(1) else "" end
    if mode ~= "wal" and not Wasm.here then
      return nil, Failure.new("journal mode is " .. mode .. ", not wal")
    end
    return true
  end, wait_ns)
end

--- Opens the cache at `path` in write-ahead mode ([`to_wal`], which waits up to `wait_ns` in total on another run's
--- lock), then calls `prepare` to make or check the caller's tables. The caller prepares the directory and any file
--- mode beforehand. Statements run under a busy timeout of `wait_ns`, rounded up to whole milliseconds; `wait_ns`
--- defaults to ten seconds. Returns the handle, or nil and an error message prefixed with `path` if it fails, closing
--- any opened handle.
function shared_sqlite.open(path: string, prepare: function(Sqlite.Handle): (boolean, string),
                            wait_ns?: integer): Sqlite.Handle?, string
  wait_ns = wait_ns or busy_ns
  local opened, trouble = Sqlite.open(path, { writable = true })
  if opened == nil then return nil, path .. ": " .. shared_sqlite.unsettled("open", trouble) end
  local db: Sqlite.Handle = opened
  local function fail(why: string): Sqlite.Handle?, string
    local _, _ = db:close()
    return nil, path .. ": " .. why
  end
  db:busy_timeout(0)
  local journal, journal_trouble = to_wal(db, wait_ns)
  if not journal then return fail(journal_trouble) end
  local timed, time_trouble = db:exec("PRAGMA busy_timeout = " .. tostring(-(-wait_ns // MS)))
  if not timed then return fail(shared_sqlite.unsettled("set the busy timeout", time_trouble)) end
  -- A cache may lose its last commits with the power.
  local synced, sync_trouble = db:exec("PRAGMA synchronous = NORMAL")
  if not synced then return fail(shared_sqlite.unsettled("set synchronous", sync_trouble)) end
  local prepared, prepare_trouble = prepare(db)
  if not prepared then return fail(prepare_trouble) end
  return db, ""
end

--- SQLite error messages for a file that cannot be read because of its contents: a damaged page, a damaged schema, a
--- non-database header, and an unknown file format.
local UNREADABLE <const>: {string} = { "database disk image is malformed", "malformed database schema",
  "file is not a database", "unsupported file format" }

--- Returns true if SQLite's own check of `db` proves it is damaged: a damaged page, or an index that does not match
--- its table (which a write then fails on). A check that fails for any other reason proves nothing. Neither does a
--- page the check could not read, such as when a disk read fails, which SQLite also reports in a row.
local function damaged(db: Sqlite.Handle): boolean
  local rows, why = db:rows("PRAGMA integrity_check(1)")
  if rows == nil then return why.code == Sqlite.CORRUPT end
  local first = rows[1]
  if first == nil then return false end
  local said = first:text(1)
  return said ~= "ok" and said:find("unable to get the page", 1, true) == nil and
    said:find("failed to get page", 1, true) == nil
end

--- Returns true if `db` is proven to be a cosmic cache: its schema is readable and holds cache tables
--- ([`cache_formats.prefixes`]) and no others.
local function ours(db: Sqlite.Handle): boolean
  local rows, _ = db:rows("SELECT name FROM sqlite_schema WHERE type IN ('table', 'view') AND substr(name, 1, 7) <> 'sqlite_'")
  if rows == nil or #rows == 0 then return false end
  for _, row in ipairs(rows) do
    local prefix = row:text(1):match("^(.-)%d+$")
    local known = false
    for _, one in ipairs(formats.prefixes) do
      known = known or one == prefix
    end
    if not known then return false end
  end
  return true
end

--- Empties the cache at `path` after a use of it failed with `why`, so the next run can refill it. The file is
--- emptied only if `why` says it cannot be read ([`UNREADABLE`]), SQLite's check confirms the damage ([`damaged`]),
--- and it is proven to be a cache ([`ours`]). `why` alone empties nothing, because another run may have mended the
--- file since. The file stays in place and is emptied under SQLite's own locks ([`Sqlite.Handle.erase`]), so a run
--- that has it open sees an empty cache or an error it continues without, never a swapped file. Runs mend one at a
--- time under the lock `<path>.mend`, each rechecking the file so no run empties what another has refilled. If that
--- lock is held, this leaves the file to the lock holder. A file that may belong to another program is left for the
--- user to remove. The caller must have closed its handle. Returns text to append after `why`, or "" if there is
--- nothing to add.
function shared_sqlite.mend(path: string, why: string): string
  local unreadable = false
  for _, text in ipairs(UNREADABLE) do
    unreadable = unreadable or why:find(text, 1, true) ~= nil
  end
  if not unreadable then return "" end
  local st, _ = sys.lstat(path)
  if st == nil or st.kind ~= "file" or st.uid ~= sys.getuid() then return "" end
  local left <const> = "; if nothing else uses " .. path .. ", remove it, and a run makes it again"
  -- A file held by another process, or unreadable for another reason, is not proven damaged.
  local function advice(code: integer?): string
    return if code == Sqlite.CORRUPT or code == Sqlite.NOTADB then left else "" end
  end
  local probe, probe_why = Sqlite.open(path, { busy_timeout_ns = 2000 * MS })
  if probe == nil then return advice(probe_why.code) end
  local readable, read_why = probe:rows("SELECT count(*) FROM sqlite_schema")
  local mine, broken = false, false
  if readable ~= nil then
    mine, broken = ours(probe), damaged(probe)
  end
  local _, _ = probe:close()
  if readable == nil then return advice(read_why.code) end
  if not broken then return "" end
  if not mine then return left end
  local fd, _ = sys.open(path .. ".mend", sys.O_RDWR | sys.O_CREAT | sys.O_NOFOLLOW, 0x180)
  if fd == nil then return left end
  local said = ""
  local locked, _ = sys.flock(fd, "exclusive", 0)
  if locked then
    local db, _ = Sqlite.open(path, { writable = true, create = false, busy_timeout_ns = 2000 * MS })
    if db ~= nil then
      if ours(db) and damaged(db) then
        local erased, erase_why = db:erase()
        said = if erased then "; it was damaged, and is now empty for the next run to fill"
          else "; it is damaged, and could not be emptied: " .. tostring(erase_why) end
      end
      local _, _ = db:close()
    end
  end
  local _, _ = sys.close(fd)
  return said
end

--- Returns the value of `variable` in `environment`, or in this process's environment if `environment` is nil.
--- Returns "" if `variable` is unset.
function shared_sqlite.setting(variable: Env.Name, environment?: {string:string}): string
  if environment ~= nil then return environment[variable] or "" end
  return Env.read(variable) or ""
end

--- Returns the cache path: the path named by `variable` ([`shared_sqlite.setting`]), or `file` inside
--- `Fs.cache_dir(dir)` (creating the directory if missing). Returns nil and "" if `variable` is `0`, or nil and an
--- error message if `variable` is not an absolute path or no cache directory is available.
function shared_sqlite.location(variable: Env.Name, dir: string, file: string,
                                environment?: {string:string}): string?, string
  local value = shared_sqlite.setting(variable, environment)
  if value == "0" then return nil, "" end
  if value ~= "" then
    if value:sub(1, 1) ~= "/" then
      return nil, variable .. " names no absolute path: " .. value
    end
    return value, ""
  end
  local made, trouble = Fs.cache_dir(dir, { environment = environment })
  if made == nil then return nil, tostring(trouble) end
  return made .. "/" .. file, ""
end

--- Turns off the cache controlled by `variable` in `environment`, for a process that must neither read nor write it.
function shared_sqlite.turn_off(environment: mut {string:string}, variable: Env.Name)
  environment[variable] = "0"
end

return shared_sqlite
