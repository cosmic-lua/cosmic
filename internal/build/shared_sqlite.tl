--- What the caches every checkout shares -- the compiles and parses
--- ([`internal.build.shared_compiles`]) and the verdicts ([`internal.build.shared_verdicts`])
--- -- do alike with their SQLite file: open it in write-ahead mode with a
--- busy timeout, retry a busy result within a bounded wait, keep a row for
--- the same age, and empty a file that is damaged ([`shared_sqlite.mend`]).
---
--- It is a module of the test harness, through internal.build.shared_verdicts:
--- an edit to it that changes its bytecode moves every verdict key,
--- which is what sharing it with the compile cache costs. Its clock is the raw binding's,
--- since the harness reaches no cosmic.clock.

local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local formats = require("internal.build.cache_formats")

local record shared_sqlite
  --- How long a row no run uses is kept, in nanoseconds: thirty days, as an unused path of a cache is.
  KEPT_NS: integer
end

shared_sqlite.KEPT_NS = 30 * 24 * 3600 * 1000000000

-- One millisecond in nanoseconds, which SQLite counts its busy timeout
-- in: cosmic.clock, whose `ms` and `ceil` this is, is no module the
-- harness may reach (internal/build/harness_epoch.tl's `library`).
local MS <const> = 1000 * 1000

--- How long a statement waits on another run's lock, in nanoseconds:
--- each cache's transactions are short.
local busy_ns <const> = 10000 * MS

--- Runs `attempt` until it is done, every ten milliseconds while it
--- fails for a lock another connection holds, by SQLite's code and not
--- its words, until `wait_ns` have passed since the first try, on the
--- monotonic clock. True and "", or false and why: a failure of another
--- code, one a caught signal made, the clock's, or the lock's once the
--- time is up.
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

--- What to say of the statement that was to do `what` and failed for `why`: SQLite's extended code too, which tells
--- apart what the words of `disk I/O error` do not (a read, a write, a sync, a temporary file that could not be made).
function shared_sqlite.unsettled(what: string, why: Failure): string
  local code = why.extended_code or why.code
  return what .. ": " .. why.message .. (if code ~= nil then " (SQLite " .. tostring(code) .. ")" else "" end)
end

--- Runs `steps` in one transaction of `db`, which takes the write lock as it begins, and undoes them all where one
--- fails. True and "", or false and why: what `steps` says, or [`shared_sqlite.unsettled`]'s words of a transaction
--- that did not begin or commit.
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

local system, _ = sys.uname()
local in_page <const> = system ~= nil and system.sysname == "wasi"

--- Puts `db` in write-ahead mode, so a run's reads never wait on
--- another's write. The switch is one statement that reads the file's
--- header, then writes it. When another connection holds the write lock
--- between those two, as two runs meeting a fresh cache do, SQLite
--- returns "database is locked" at once and calls no busy handler; when
--- another holds the file whole, the busy handler would wait out the
--- busy timeout on each try. So the switch runs with no busy timeout,
--- and [`shared_sqlite.while_locked`] tries it again; once the other's
--- switch is written, this one reads the header and has nothing to
--- write. Any mode but "wal" returned is a failure, except in a page,
--- whose SQLite has no such mode and whose programs run one at a time.
local function to_wal(db: Sqlite.Handle, wait_ns: integer): boolean, string
  return shared_sqlite.while_locked(function(): (true) | (nil, Failure)
    local rows, why = db:rows("PRAGMA journal_mode = WAL")
    if rows == nil then
      -- With SQLite's code still, which says whether to try again.
      return nil, Failure.coded(shared_sqlite.unsettled("switch to write-ahead mode", why), why.code or Sqlite.ERROR,
        why.extended_code, why.kind)
    end
    local mode = if rows[1] ~= nil then rows[1]:text(1) else "" end
    if mode ~= "wal" and not in_page then
      return nil, Failure.new("journal mode is " .. mode .. ", not wal")
    end
    return true
  end, wait_ns)
end

--- Opens the cache at `path`, which the caller has made ready (its
--- directory, and whatever it holds of the file's mode), in write-ahead
--- mode ([`to_wal`], which waits up to `wait_ns` in all on another run's
--- lock), then `prepare`d, the caller's tables made or checked, under a
--- busy timeout of `wait_ns` a statement, in whole milliseconds, rounded
--- up. `wait_ns` is ten seconds when nil. Returns the handle, or nil and why, prefixed with `path`, having
--- closed what it opened.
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

--- What SQLite says of a file it cannot read for what is in it: a damaged page, a damaged schema, a header that is no
--- database's, and one of a format it does not know.
local UNREADABLE <const>: {string} = { "database disk image is malformed", "malformed database schema",
  "file is not a database", "unsupported file format" }

--- Whether SQLite's own check of `db` proves it damaged: a page of it, or an index that does not match its table, which
--- a write then fails on. A check that fails for any other reason proves nothing, and neither does a page the check
--- could not get, as where the disk failed the read: SQLite tells of that in a row too.
local function damaged(db: Sqlite.Handle): boolean
  local rows, why = db:rows("PRAGMA integrity_check(1)")
  if rows == nil then return why.code == Sqlite.CORRUPT end
  local first = rows[1]
  if first == nil then return false end
  local said = first:text(1)
  return said ~= "ok" and said:find("unable to get the page", 1, true) == nil and
    said:find("failed to get page", 1, true) == nil
end

--- Whether `db` is proven a cache of cosmic's: its schema reads, and holds a cache's tables ([`cache_formats.prefixes`])
--- and no other.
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

--- Empties the cache at `path` where a use of it failed for `why`, that failure says the file cannot be read
--- ([`UNREADABLE`]), SQLite's check of it says so again ([`damaged`]), and it is proven a cache ([`ours`]), so the next
--- run fills it again. The failure alone empties nothing: it may be of a file that another run has mended since. The
--- file stays in its place and is emptied under SQLite's own locks ([`Sqlite.Handle.erase`]), so a run that has it open
--- meets an empty cache, or an error it goes on without, and never a file swapped under it. Runs mend one at a time, by
--- the lock `<path>.mend`, each with a check of its own, so none empties what another has filled again; where that lock
--- is held, this leaves the file to its holder. A file that may be another program's is left for the user to remove.
--- The caller has closed its handle. Returns what to say of it after `why`, "" where there is nothing to add.
function shared_sqlite.mend(path: string, why: string): string
  local unreadable = false
  for _, text in ipairs(UNREADABLE) do
    unreadable = unreadable or why:find(text, 1, true) ~= nil
  end
  if not unreadable then return "" end
  local st, _ = sys.lstat(path)
  if st == nil or st.kind ~= "file" or st.uid ~= sys.getuid() then return "" end
  local left <const> = "; if nothing else uses " .. path .. ", remove it, and a run makes it again"
  -- Held by another process, or not readable for another cause, the file is not shown damaged.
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

--- What `variable` holds in `environment`, or in this process's own where none is given: "" where it is unset.
function shared_sqlite.setting(variable: Env.Name, environment?: {string:string}): string
  if environment ~= nil then return environment[variable] or "" end
  return Env.read(variable) or ""
end

--- Where a cache is: the path `variable` names ([`shared_sqlite.setting`]), else `file` in `Fs.cache_dir(dir)`,
--- made if missing. Nil and "" when the variable is `0`, or nil and why when it names no absolute path or there is
--- nowhere to keep the file.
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

--- Turns the cache `variable` moves off in `environment`, for a process that is to neither read nor write it.
function shared_sqlite.turn_off(environment: mut {string:string}, variable: Env.Name)
  environment[variable] = "0"
end

return shared_sqlite
