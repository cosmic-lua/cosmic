--- Records what a program does and how long each operation takes in a SQLite file: what is slow, how often it runs,
--- and what fails. Nothing is measured until you call [`Measure.begin`] or run the program with
--- `COSMIC_MEASURE=<file>`:
---
---     COSMIC_MEASURE=measures.db cosmic app.tl
---     cosmic sql 'SELECT * FROM summary ORDER BY total DESC' measures.db
---
--- From then on, the library records its own work with no extra code in the program:
---
--- - "request": each [`cosmic.http`] request until its headers arrive, grouped by host.
--- - "serve": each request a [`cosmic.web`] app handles, grouped by method and route.
--- - "sql": each [`cosmic.sqlite`] statement until its last row is read, grouped by its SQL (pass values as
---   parameters so they stay out of the name). What [`Sqlite.Handle.exec`] runs is recorded as "exec".
--- - "child": each [`Child.run`], grouped by the program's name.
---
--- [`Measure.span`] times a part of your program, and [`Measure.event`] records that something happened.
--- [`Measure.add`] records work that something else timed, such as a web page.
---
--- With `COSMIC_MEASURE`, the program opens the file only when it has something to write, so that a program that does
--- none of this work starts as fast as ever and leaves no trace.
---
--- The file has two tables and a view, with times in ms:
---
--- - `summary(kind, name, count, failed, mean, half_under, most_under, most, total)` summarizes each kind of work.
---   Half of the calls take less than `half_under` and 95% take less than `most_under`; both are powers of two.
--- - `event(id, start, at, kind, name, ms, more)` holds recorded events and every call that takes 50 ms or more. `at`
---   is in ms since 1970, `more` is a JSON object, and `start` is the `id` of the "start" event for that run.
--- - `time` holds the per-start, per-hour data that `summary` aggregates.
---
--- Each table keeps its newest 20,000 rows, and `time` keeps its newest hour whole.
---
--- Measurements are written at most once a second, on the next measured call, by [`Measure.flush`], and when the program ends. A program
--- stopped by a signal may lose buffered measurements.
---
--- In the desktop of use.cosmic.as, each user program is measured from its start into the desktop's own measures
--- (`desk measure`).

local Clock = require("cosmic.clock")
local type Failure = require("cosmic.failure")
local type Json = require("cosmic.json")
local Measured = require("internal.cosmic.measured")
local type Tables = require("internal.cosmic.measure_tables")
local type Sqlite = require("cosmic.sqlite")
local source_run = require("internal.cosmic.source_run")
local sys = require("cosmic.sys")

--- Flush interval, maximum buffered events, and maximum name length.
local EVERY <const>, WAITING_MOST <const>, NAME_MOST <const> = Clock.seconds(1), 1000, 200
--- Maximum distinct names per run, and maximum JSON byte length for an event's extra data.
local NAMES_MOST <const>, MORE_MOST <const> = 1000, 1000
--- Calls taking at least this many ms are also recorded as events.
local SLOW_MS <const> = 50
--- Trim the oldest rows after this many writes.
local TRIMMED_EVERY <const> = 100

--- Stores measurements.
local record Keeper
  --- Writes `events` and `times`, returning false if it cannot right now. Does not yield to other tasks, except when
  --- `last` is true and it waits briefly for another writing process.
  put: function(events: {Tables.Event}, times: {string: Tables.Bucket}, last: boolean): boolean
  shut: function()
end

--- Path a program writes its measurements to in a desktop, which reads them and stores them itself.
local DESKTOP <const> = "/dev/measure"

--- Returns a keeper that sends measurements to the host desktop as one JSON line per count and event.
local function to_desktop(): Keeper
  return {
    put = function(events: {Tables.Event}, times: {string: Tables.Bucket}, _: boolean): boolean
      -- Loaded here so startup does not wait on cosmic.fs or cosmic.json.
      local Fs, Encoder = require("cosmic.fs"), require("cosmic.json")
      local lines: mut {string} = {}
      for _, one in pairs(times) do
        local line, _ = Encoder.encode_any({ time = one })
        if line ~= nil then lines[#lines + 1] = line .. "\n" end
      end
      for _, one in ipairs(events) do
        local line, _ = Encoder.encode_any({ event = one })
        if line ~= nil then lines[#lines + 1] = line .. "\n" end
      end
      local _, _ = Fs.append(DESKTOP, table.concat(lines))
      return true
    end,
    shut = function() end,
  }
end

--- Waiting limit for a file that another process writes, at [`Measure.begin`] and at the last write.
local WAITS <const> = Clock.seconds(1)

--- Writes what is left when the program ends. Finalizers run from the newest object to the oldest, so this one is made
--- after the database handle, which is then still open.
local class Ending
  --- Whether the file is still in use.
  mut live: boolean

  function __gc(self)
    local flush = Measured.flush
    if not self.live or flush == nil then return end
    flush()
    Measured.flush = nil
  end
end

--- A file for measurements, opened by `open` or by the first write.
local class File
  path: string
  --- When the program began to measure, in ms since 1970.
  began: integer
  mut db?: Sqlite.Handle
  --- The id of this run's "start" event.
  mut start: integer
  mut writes: integer
  mut ending?: Ending

  --- Opens the file and records the "start" event. Waits up to `waits` ns for other processes.
  function open(self, waits: integer): (Sqlite.Handle) | (nil, Failure)
    local there = self.db
    if there ~= nil then return there end
    local Kept = require("internal.cosmic.measure_tables")
    local db, why = Kept.open(self.path, false, waits)
    if db == nil then return nil, why end
    local program = source_run.main or require("cosmic.store").meta("main") or "program"
    local start, why2 = Kept.event(db, 0, { at = self.began, kind = "start", name = program, more = {} })
    if start == nil then
      local _, _ = db:close()
      return nil, why2
    end
    self.db, self.start, self.ending = db, start, { live = true }
    return db
  end

  function put(self, events: {Tables.Event}, times: {string: Tables.Bucket}, last: boolean): boolean
    local waits = if last then WAITS else 0 end
    local db, unopened = self:open(waits)
    if db == nil then
      if last then
        local _, _ = require("cosmic.fs").stderr:write("cosmic: COSMIC_MEASURE: " .. tostring(unopened) .. "\n")
      end
      return false
    end
    -- Do not wait on other processes before the last write: a skipped write goes out with the next flush.
    db:busy_timeout(waits)
    local Kept = require("internal.cosmic.measure_tables")
    self.writes = self.writes + 1
    local done, _ = db:transact(function(): (true) | (nil, Failure)
      for _, event in ipairs(events) do
        local id, trouble = Kept.event(db, self.start, event)
        if id == nil then return nil, trouble end
      end
      for _, one in pairs(times) do
        local counted, trouble = Kept.count(db, self.start, one)
        if counted == nil then return nil, trouble end
      end
      if self.writes % TRIMMED_EVERY == 1 then return Kept.trim(db) end
      return true
    end)
    return done ~= nil
  end

  function shut(self)
    local ending = self.ending
    if ending ~= nil then ending.live = false end
    local db = self.db
    if db ~= nil then local _, _ = db:close() end
  end
end

--- Buffered measurements not yet written.
local class Waiting
  keeper: Keeper
  mut events: mut {Tables.Event}
  mut times: mut {string: Tables.Bucket}
  mut wrote: integer
  --- Distinct names seen so far, capped at the limit.
  names: mut {string: boolean}
  mut named: integer

  --- Writes buffered measurements. Anything that cannot be written stays buffered for the next write, if there is one.
  function write(self, last: boolean)
    self.wrote = Clock.monotonic_ns()
    if #self.events == 0 and next(self.times) == nil then return end
    -- Do not measure the flush itself; no other task runs until it finishes.
    local tell = Measured.tell
    Measured.tell = nil
    if self.keeper.put(self.events, self.times, last) or last then
      self.events, self.times = {}, {}
    end
    if not last then Measured.tell = tell end
  end

  --- Writes buffered measurements once enough time has passed.
  function soon(self)
    if Clock.monotonic_ns() - self.wrote > EVERY then self:write(false) end
  end

  --- Returns the stored form of `name`: at most NAME_MOST bytes, or "other" if there are too many distinct names
  --- (such as SQL with inline values).
  function short(self, name: string): string
    if self.names[name] ~= nil then return name end
    local cut = name:sub(1, NAME_MOST)
    -- Do not split a character.
    while #cut > 0 and utf8.len(cut) == nil and #cut > NAME_MOST - 4 and #name > NAME_MOST do
      cut = cut:sub(1, -2)
    end
    if utf8.len(cut) == nil or (self.names[cut] == nil and self.named >= NAMES_MOST) then
      return "other"
    end
    if self.names[cut] == nil then
      self.names[cut] = true
      self.named = self.named + 1
    end
    return cut
  end

  --- Records an event, which happened now if `at` is nil.
  function event(self, kind: string, name: string, ms: number?, more: {string: Json.Value}, at?: integer)
    if #self.events >= WAITING_MOST then return end
    local one: Tables.Event = { at = at or (Clock.now_ns() // 1000000), kind = kind, name = name, ms = ms, more = more }
    self.events[#self.events + 1] = one
  end

  --- Counts one call of `name`, already in its stored form.
  function count(self, kind: string, name: string, ms: number, failed: boolean)
    local under = Tables.under(ms)
    local key = ("%s\0%s\0%g"):format(kind, name, under)
    local one = self.times[key]
    if one == nil then
      one = { kind = kind, name = name, under = under, count = 0, failed = 0, total = 0, most = 0 }
      self.times[key] = one
    end
    one.count = one.count + 1
    if failed then one.failed = one.failed + 1 end
    one.total = one.total + ms
    if ms > one.most then one.most = ms end
  end

  --- Records that `name` started at `began` and has finished.
  function tell(self, kind: string, name: string, began: integer, failed: boolean)
    local ms = (Clock.monotonic_ns() - began) / 1000000
    name = self:short(name)
    self:count(kind, name, ms, failed)
    if ms >= SLOW_MS then
      self:event(kind, name, ms, if failed then { failed = true } else {} end)
    end
    self:soon()
  end

  --- Flushes remaining measurements when the program ends.
  function __gc(self)
    if Measured.flush ~= nil then self:write(true) end
  end
end

local record State
  mut kept?: Waiting
end

local state: State = {}

--- A timed section of the program. See [`Measure.span`].
local class Span
  --- Internal: span name and start time. Callers do not read or write these fields.
  name: string
  --- Internal: see `name`.
  began: integer
  --- Whether the timed work failed. Set this before the span ends.
  mut failed: boolean

  function __close(self)
    local tell = Measured.tell
    if tell ~= nil then tell("span", self.name, self.began, self.failed) end
  end
end

--- Work for [`Measure.add`].
local record Work
  --- The kind of work, which groups it in `summary`: one of the program's own, or one of the library's, except "start".
  kind: string
  --- The name of the work: the same for all work that belongs together.
  name: string
  --- How long it took in ms, or nil for something that happened.
  ms?: number
  --- Whether it failed.
  failed?: boolean
  --- The time to record for it, in ms since 1970, or nil for now.
  at?: integer
  --- Extra data, at most 1,000 bytes as JSON. Work with extra data is always kept as an event, however short it was.
  more?: {string: string | number | boolean}
end

local record Measure
  type Span = Span
  type Work = Work
end

--- Returns `more` as an event stores it: nothing if it is not valid JSON or is too long, so that it does not fail the
--- write of other buffered data.
local function extra(more?: {string: string | number | boolean}): {string: Json.Value}
  local held: mut {string: Json.Value} = {}
  for key, value in pairs(more or {}) do
    held[key] = value
  end
  local said, _ = require("cosmic.json").encode(held)
  return if said ~= nil and #said <= MORE_MOST then held else {} end
end

--- Starts measuring the program and writes to the SQLite file `path`. Creates the file if it does not exist; the file
--- may already hold measurements from earlier runs or concurrent processes. Without `path`, uses the file in
--- `COSMIC_MEASURE`, and measures nothing if that variable is unset. Fails if the file `path` cannot be written or
--- holds something else; a file in `COSMIC_MEASURE` is opened only by the first write, and the program prints at its end
--- why it could not be written. Calling it again switches to the new file.
---
---     local Measure = require("cosmic.measure")
---     Measure.begin("measures.db")!
function Measure.begin(path?: string): (true) | (nil, Failure)
  local file = path or require("cosmic.env").get("COSMIC_MEASURE") or ""
  if file == "" then return true end
  Measure.stop()
  local keeper: Keeper
  if file == DESKTOP then
    keeper = to_desktop()
  else
    -- The program can change its directory before the first write.
    local folder, _ = sys.getcwd()
    local kept: File = { path = if folder ~= nil and file:sub(1, 1) ~= "/" then folder .. "/" .. file else file end, began = Clock.now_ns() // 1000000, db = nil, start = 0, writes = 0, ending = nil }
    if path ~= nil then
      local opened, why = kept:open(WAITS)
      if opened == nil then return nil, why end
    end
    keeper = {
      put = function(events: {Tables.Event}, times: {string: Tables.Bucket}, last: boolean): boolean
        return kept:put(events, times, last)
      end,
      shut = function() kept:shut() end,
    }
  end
  local now: Waiting = { keeper = keeper, events = {}, times = {}, wrote = Clock.monotonic_ns(), names = {}, named = 0 }
  state.kept = now
  Measured.tell = function(kind: string, name: string, began: integer, failed: boolean)
    now:tell(kind, name, began, failed)
  end
  Measured.flush = function() now:write(true) end
  return true
end

--- Writes buffered measurements now, without waiting for the next measured call. If another process is writing the
--- file, they stay buffered.
function Measure.flush()
  local kept = state.kept
  if kept ~= nil then kept:write(false) end
end

--- Flushes buffered measurements and stops measuring.
function Measure.stop()
  local kept = state.kept
  if kept == nil then return end
  -- Clear hooks first: the final write may wait and let other tasks run, which must not be measured.
  Measured.tell, Measured.flush, state.kept = nil, nil, nil
  kept:write(true)
  kept.keeper.shut()
  -- Discard anything that could not be written now that the file is closed.
  kept.events, kept.times = {}, {}
end

--- Times a section of the program until the `<close>` local holding the span goes out of scope. Use one name for all
--- calls of the same kind of work: `span("parse")`, not the name of the file being parsed.
---
---     do
---       local _ <close> = Measure.span("parse")
---       parse(text)
---     end
function Measure.span(name: string): Span
  return { name = name, began = Clock.monotonic_ns(), failed = false }
end

--- Records that `name` happened, with optional `more` data of at most 1,000 bytes as JSON.
---
---     Measure.event("signed in", { first = true })
function Measure.event(name: string, more?: {string: string | number | boolean})
  local kept = state.kept
  if kept == nil then return end
  kept:event("event", kept:short(name), nil, extra(more))
  kept:soon()
end

--- Records work that something else timed, such as a web page that tells the program how long it took to draw. It is
--- counted in `summary`, and kept as an event if it has no `ms`, took 50 ms or more, or has `more`.
---
---     Measure.add({ kind = "frame", name = "draw", ms = 12.5 })
function Measure.add(work: Work)
  local kept = state.kept
  if kept == nil then return end
  -- The database refuses a time that is no number, and everything else in that write with it.
  local name, ms, failed = kept:short(work.name), if work.ms == work.ms then work.ms else nil end, work.failed == true
  if ms ~= nil then kept:count(work.kind, name, ms, failed) end
  if ms == nil or ms >= SLOW_MS or work.more ~= nil then
    local more: mut {string: string | number | boolean} = {}
    for key, value in pairs(work.more or {}) do
      more[key] = value
    end
    if failed then more["failed"] = true end
    kept:event(work.kind, name, ms, extra(more), work.at)
  end
  kept:soon()
end

return Measure
