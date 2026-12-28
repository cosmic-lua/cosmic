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
--- Measurements are written at most once a second, on the next measured call, and when the program ends. A program
--- stopped by a signal may lose buffered measurements.
---
--- In `cosmic desktop`, each user program is measured from its start into the desktop's own measures
--- (`desk measure`).

local Clock = require("cosmic.clock")
local type Failure = require("cosmic.failure")
local type Json = require("cosmic.json")
local Measured = require("internal.cosmic.measured")
local type Tables = require("internal.cosmic.measure_tables")
local source_run = require("internal.cosmic.source_run")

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

--- Path a program writes its measurements to in a desktop, which reads them and stores them itself
--- (cmd/cosmic/static/desktop/program.js).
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

--- Returns a keeper that stores measurements in the SQLite file `path` under a new "start" event.
local function in_file(path: string): (Keeper) | (nil, Failure)
  local Kept = require("internal.cosmic.measure_tables")
  local db, why = Kept.open(path, false)
  if db == nil then return nil, why end
  local program = source_run.main or require("cosmic.store").meta("main") or "program"
  local start, why2 = Kept.event(db, 0, { at = Clock.now_ns() // 1000000, kind = "start", name = program, more = {} })
  if start == nil then
    local _, _ = db:close()
    return nil, why2
  end
  -- Do not wait on other processes: a skipped write goes out with the next flush.
  db:busy_timeout(0)
  local writes = -1
  return {
    put = function(events: {Tables.Event}, times: {string: Tables.Bucket}, last: boolean): boolean
      writes = writes + 1
      if last then db:busy_timeout(Clock.seconds(1)) end
      local done, _ = db:transact(function(): (true) | (nil, Failure)
        for _, event in ipairs(events) do
          local id, trouble = Kept.event(db, start, event)
          if id == nil then return nil, trouble end
        end
        for _, one in pairs(times) do
          local counted, trouble = Kept.count(db, start, one)
          if counted == nil then return nil, trouble end
        end
        if writes % TRIMMED_EVERY == 0 then return Kept.trim(db) end
        return true
      end)
      return done ~= nil
    end,
    shut = function() local _, _ = db:close() end,
  }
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

  --- Writes buffered measurements. Anything that cannot be written stays buffered for the next write.
  function write(self, last: boolean)
    self.wrote = Clock.monotonic_ns()
    if #self.events == 0 and next(self.times) == nil then return end
    -- Do not measure the flush itself; no other task runs until it finishes.
    local tell = Measured.tell
    Measured.tell = nil
    if self.keeper.put(self.events, self.times, last) then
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

  --- Records an event.
  function event(self, kind: string, name: string, ms: number?, more: {string: Json.Value})
    if #self.events >= WAITING_MOST then return end
    local one: Tables.Event = { at = Clock.now_ns() // 1000000, kind = kind, name = name, ms = ms, more = more }
    self.events[#self.events + 1] = one
  end

  --- Records that `name` started at `began` and has finished.
  function tell(self, kind: string, name: string, began: integer, failed: boolean)
    local now = Clock.monotonic_ns()
    local ms = (now - began) / 1000000
    name = self:short(name)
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

local record Measure
  type Span = Span
end

--- Starts measuring the program and writes to the SQLite file `path`. Creates the file if it does not exist; the file
--- may already hold measurements from earlier runs or concurrent processes. Without `path`, uses the file in
--- `COSMIC_MEASURE`, and measures nothing if that variable is unset. Fails if the file cannot be written or holds
--- something else. Calling it again switches to the new file.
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
    local opened, why = in_file(file)
    if opened == nil then return nil, why end
    keeper = opened
  end
  local now: Waiting = { keeper = keeper, events = {}, times = {}, wrote = Clock.monotonic_ns(), names = {}, named = 0 }
  state.kept = now
  Measured.tell = function(kind: string, name: string, began: integer, failed: boolean)
    now:tell(kind, name, began, failed)
  end
  Measured.flush = function() now:write(true) end
  return true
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
  local held: mut {string: Json.Value} = {}
  for key, value in pairs(more or {}) do
    held[key] = value
  end
  -- Drop non-JSON or oversized data here so it does not fail the write of other buffered data.
  local said, _ = require("cosmic.json").encode(held)
  kept:event("event", kept:short(name), nil, if said ~= nil and #said <= MORE_MOST then held else {} end)
  kept:soon()
end

return Measure
