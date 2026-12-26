--- What a program does and how long that takes, kept in a SQLite file: what is slow, how often, and what failed. Nothing is
--- measured until [`Measure.begin`] is called, or the program is run with `COSMIC_MEASURE=<file>`:
---
---     COSMIC_MEASURE=measures.db cosmic app.tl
---     cosmic sql 'SELECT * FROM summary ORDER BY total DESC' measures.db
---
--- From then on the library tells of its own work, with nothing more in the program:
---
--- - "request": each request of [`cosmic.http`] until its headers are there, by host;
--- - "serve": each request that a [`cosmic.web`] app answers, by method and route;
--- - "sql": each statement of [`cosmic.sqlite`] until its last row is read, by its SQL, so give values as parameters, which stay out.
---   What [`Sqlite.Handle.exec`] runs is "exec";
--- - "child": each [`Child.run`], by the program's name.
---
--- [`Measure.span`] times a part of the program's own, and [`Measure.event`] notes that something happened.
---
--- The file has two tables and a view, with times in ms. `summary(kind, name, count, failed, mean, half_under, most_under, most,
--- total)` has each kind of work: half of the calls took less than `half_under`, and 95% less than `most_under`, which are powers of
--- two. `event(id, start, at, kind, name, ms, more)` has what happened, and each call that took 50 ms or more; `at` is in ms
--- since 1970, `more` a JSON object, and `start` the `id` of the event "start" of that run of the program. `time` has what `summary` adds
--- up, by start and hour. Each table keeps its newest 20,000 rows, and `time` its newest hour whole.
---
--- What was measured is written at most once a second, with the next call that is measured, and as the program ends. A program
--- that a signal ends may lose what waited.
---
--- In the desktop of `cosmic desktop`, each program of the person's is measured so from its start, into the desktop's own measures:
--- `desk measure`.

local Clock = require("cosmic.clock")
local type Failure = require("cosmic.failure")
local type Json = require("cosmic.json")
local Measured = require("internal.cosmic.measured")
local type Tables = require("internal.cosmic.measure_tables")
local source_run = require("internal.cosmic.source_run")

--- How long what was measured waits to be written, how many events wait, and how long the name of one is.
local EVERY <const>, WAITING_MOST <const>, NAME_MOST <const> = Clock.seconds(1), 1000, 200
--- How many names a run has, and how many bytes the JSON of what is known of an event.
local NAMES_MOST <const>, MORE_MOST <const> = 1000, 1000
--- What takes this many ms is an event of its own.
local SLOW_MS <const> = 50
--- After so many writes the oldest rows go.
local TRIMMED_EVERY <const> = 100

--- What keeps the measures.
local record Keeper
  --- Keeps `events` and `times`, or says that it cannot now. It lets no other task run, but for the `last` time, when it waits a
  --- moment for another process that writes.
  put: function(events: {Tables.Event}, times: {string: Tables.Bucket}, last: boolean): boolean
  shut: function()
end

--- The file that a desktop takes the measures of its programs from (cmd/cosmic/static/desktop/program.js), and keeps them itself.
local DESKTOP <const> = "/dev/measure"

--- Hands the measures to the desktop that the program runs in, a line of JSON for each count and event.
local function to_desktop(): Keeper
  return {
    put = function(events: {Tables.Event}, times: {string: Tables.Bucket}, _: boolean): boolean
      -- A start waits for neither.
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

--- Keeps the measures in the SQLite file `path`, as a start of their own.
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
  -- A write waits for no other process: what it has goes with the next.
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

--- What is measured, and not yet written.
local class Waiting
  keeper: Keeper
  mut events: mut {Tables.Event}
  mut times: mut {string: Tables.Bucket}
  mut wrote: integer
  --- The names so far, which are kept short of a limit.
  names: mut {string: boolean}
  mut named: integer

  --- Writes it. What cannot be written waits for the next time.
  function write(self, last: boolean)
    self.wrote = Clock.monotonic_ns()
    if #self.events == 0 and next(self.times) == nil then return end
    -- This is no work of the program's, and no other task runs until it is done.
    local tell = Measured.tell
    Measured.tell = nil
    if self.keeper.put(self.events, self.times, last) then
      self.events, self.times = {}, {}
    end
    if not last then Measured.tell = tell end
  end

  --- Writes it once it has waited long enough.
  function soon(self)
    if Clock.monotonic_ns() - self.wrote > EVERY then self:write(false) end
  end

  --- The name that `name` is kept by: no longer than NAME_MOST, and "other" where there are too many, as for SQL with values in it.
  function short(self, name: string): string
    if self.names[name] ~= nil then return name end
    local cut = name:sub(1, NAME_MOST)
    -- No half of a character.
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

  --- Notes an event.
  function event(self, kind: string, name: string, ms: number?, more: {string: Json.Value})
    if #self.events >= WAITING_MOST then return end
    local one: Tables.Event = { at = Clock.now_ns() // 1000000, kind = kind, name = name, ms = ms, more = more }
    self.events[#self.events + 1] = one
  end

  --- Notes that `name` began at `began` and has ended.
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

  --- The program ends.
  function __gc(self)
    if Measured.flush ~= nil then self:write(true) end
  end
end

local record State
  mut kept?: Waiting
end

local state: State = {}

--- A part of the program that is timed: see [`Measure.span`].
local class Span
  --- Internal: what it is, and when it began. No caller reads or writes them.
  name: string
  --- Internal: see `name`.
  began: integer
  --- Whether what it did failed: set it before the span ends.
  mut failed: boolean

  function __close(self)
    local tell = Measured.tell
    if tell ~= nil then tell("span", self.name, self.began, self.failed) end
  end
end

local record Measure
  type Span = Span
end

--- Measures the program from here on, and keeps that in the SQLite file `path`, which is made where there is none and may have the
--- measures of earlier runs, or of other processes that run now. Without a path it is the file that the variable
--- `COSMIC_MEASURE` names, and nothing is measured where that is not set. Fails where the file cannot be written, or holds something
--- else. Called again, it goes on in the other file.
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

--- Writes what was measured, and measures no more.
function Measure.stop()
  local kept = state.kept
  if kept == nil then return end
  -- It may wait, and others run then: they are measured no more.
  Measured.tell, Measured.flush, state.kept = nil, nil, nil
  kept:write(true)
  kept.keeper.shut()
  -- What could not be written is lost with its file.
  kept.events, kept.times = {}, {}
end

--- Times a part of the program, which ends as the `<close>` local that holds it goes out of scope. Give one name to all
--- calls of one kind of work: `span("parse")`, and not the name of the file that is parsed.
---
---     do
---       local _ <close> = Measure.span("parse")
---       parse(text)
---     end
function Measure.span(name: string): Span
  return { name = name, began = Clock.monotonic_ns(), failed = false }
end

--- Notes that `name` happened, with what is known of it, in 1,000 bytes of JSON at most.
---
---     Measure.event("signed in", { first = true })
function Measure.event(name: string, more?: {string: string | number | boolean})
  local kept = state.kept
  if kept == nil then return end
  local held: mut {string: Json.Value} = {}
  for key, value in pairs(more or {}) do
    held[key] = value
  end
  -- What is no JSON is left out here, or nothing beside it would be kept.
  local said, _ = require("cosmic.json").encode(held)
  kept:event("event", kept:short(name), nil, if said ~= nil and #said <= MORE_MOST then held else {} end)
  kept:soon()
end

return Measure
