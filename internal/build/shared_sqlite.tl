--- What the caches every checkout shares -- the compiles and parses
--- ([`internal.build.shared_compiles`]) and the verdicts ([`internal.build.shared_verdicts`])
--- -- do alike with their SQLite file: open it in write-ahead mode with a
--- busy timeout and retry a busy result within a bounded wait.
---
--- It is a module of the test harness, through internal.build.shared_verdicts:
--- an edit to it that changes its bytecode moves every verdict key,
--- which is what sharing it with the compile cache costs. Its clock is the raw binding's,
--- since the harness reaches no cosmic.clock.

local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")

local record shared_sqlite
end

-- One millisecond in nanoseconds, which SQLite counts its busy timeout
-- in: cosmic.clock, whose `ms` and `ceil` this is, is no module the
-- harness may reach (internal/build/harness_epoch.tl's `library`).
local MS <const> = 1000 * 1000

--- How long a statement waits on another run's lock, in nanoseconds:
--- each cache's transactions are short.
local busy_ns <const> = 10000 * MS

--- Puts `db` in write-ahead mode, so a run's reads never wait on
--- another's write. The switch is one statement that reads the file's
--- header, then writes it. When another connection holds the write lock
--- between those two, as two runs meeting a fresh cache do, SQLite
--- returns "database is locked" at once and calls no busy handler; when
--- another holds the file whole, the busy handler would wait out the
--- busy timeout on each try. So the switch runs with no busy timeout,
--- and a locked result is tried again every ten milliseconds until
--- `wait_ns` have passed since the first try, on the monotonic clock;
--- once the other's switch is written, this one reads the header and
--- has nothing to write. A captured guard cancellation stops the retry;
--- SQLite can refuse a lock without calling that handler. Any mode but
--- "wal" returned is a failure.
local function to_wal(db: Sqlite.Handle, wait_ns: integer): boolean, string
  local started, clock_trouble = sys.clock_gettime(sys.CLOCK_MONOTONIC)
  if started == nil then return false, clock_trouble end
  local deadline = started + wait_ns
  while true do
    local rows, why = db:rows("PRAGMA journal_mode = WAL")
    if rows ~= nil then
      local mode = if rows[1] ~= nil then rows[1]:text(1) else "" end
      if mode ~= "wal" then return false, "journal mode is " .. mode .. ", not wal" end
      return true, ""
    end
    if why.kind == "cancelled" or (why.code ~= Sqlite.BUSY and why.code ~= Sqlite.LOCKED) then
      return false, tostring(why)
    end
    local now, now_trouble = sys.clock_gettime(sys.CLOCK_MONOTONIC)
    if now == nil then return false, now_trouble end
    if now >= deadline then return false, tostring(why) end
    local _, _ = sys.nanosleep(math.min(10 * MS, deadline - now))
  end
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
  if opened == nil then return nil, path .. ": " .. tostring(trouble) end
  local db: Sqlite.Handle = opened
  local function fail(why: string): Sqlite.Handle?, string
    local _, _ = db:close()
    return nil, path .. ": " .. why
  end
  db:busy_timeout(0)
  local journal, journal_trouble = to_wal(db, wait_ns)
  if not journal then return fail(journal_trouble) end
  local timed, time_trouble = db:exec("PRAGMA busy_timeout = " .. tostring(-(-wait_ns // MS)))
  if not timed then return fail(tostring(time_trouble)) end
  local prepared, prepare_trouble = prepare(db)
  if not prepared then return fail(prepare_trouble) end
  return db, ""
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
