--- Clocks, sleeping, and spans of exact time, every one in nanoseconds,
--- so nothing above this module carries a unit it has to remember. It
--- needs nothing but [`cosmic.sys`]: a module that only reads a clock, waits
--- or builds a timeout takes this one rather than [`cosmic.time`], whose
--- calendar and time zone code it would otherwise depend on.
---
--- A span is an integer of nanoseconds, which [`ms`], [`seconds`],
--- [`minutes`] and [`hours`] make from a count (`Clock.seconds(5)`) and
--- [`ceil`] counts back in a coarser unit. [`cosmic.time`] names a moment and
--- a span of the calendar.
---
--- [`span`] times a stretch of code by name, and [`report`] lists the names
--- by the time spent in each, to find where a program spends it. Under
--- `COSMIC_PROFILE` ([doc/performance.md](../doc/performance.md)) a span is a span of the profile too,
--- and [`phase`] marks a stretch for the profile alone.

local Failure = require("cosmic.failure")
local sys = require("cosmic.sys")
local Waits = require("internal.cosmic.waits")

--- What the spans of one name have added up to.
local record Total
  --- How many spans of the name have closed.
  mut count: integer
  --- The wall time they took in all, in nanoseconds.
  mut wall_ns: integer
  --- The CPU time of this thread they took in all, in nanoseconds.
  mut cpu_ns: integer
end

--- Totals by span name.
local type Spans = mut {string: Total}

--- `clock` read for a span's close, raising at the code the span ends where
--- it cannot be read: [`Clock.span`] read it when the span opened, so it can.
local function closing_reading(clock: integer, name: string): integer
  local ns, trouble = sys.clock_gettime(clock)
  if ns == nil then
    error("clock: clock_gettime(" .. name .. "): " .. trouble, 3)
  end
  return ns
end

--- A span of [`Clock.span`] while it is open: its close adds the time
--- since it opened to its name's total.
local class Span
  --- Internal: where the time goes, and the readings it opened with. No
  --- caller reads or writes them.
  spans: Spans
  --- Internal: see `spans`.
  name: string
  --- Internal: see `spans`.
  wall_ns: integer
  --- Internal: see `spans`.
  cpu_ns: integer
  --- Internal: see `spans`.
  token: integer

  function __close(self)
    local _ = sys.profile_span_close(self.token)
    local wall_ns = closing_reading(sys.CLOCK_MONOTONIC, "CLOCK_MONOTONIC") - self.wall_ns
    local cpu_ns = closing_reading(sys.CLOCK_THREAD_CPUTIME_ID, "CLOCK_THREAD_CPUTIME_ID") - self.cpu_ns
    local total = self.spans[self.name]
    if total == nil then
      total = { count = 0, wall_ns = 0, cpu_ns = 0 }
      self.spans[self.name] = total
    end
    total.count = total.count + 1
    total.wall_ns = total.wall_ns + wall_ns
    total.cpu_ns = total.cpu_ns + cpu_ns
  end
end

--- A phase of [`Clock.phase`] while it is open: its close ends it.
local class Phase
  --- Internal: what the profile names it by, 0 with none taken.
  mut token: integer

  --- Ends this phase, and every span or phase opened in it, and opens
  --- the phase `name` in its place: `p:next("test.running")`.
  function next(self, name: string)
    local _ = sys.profile_span_close(self.token)
    self.token = sys.profile_span_open(name)
  end

  function __close(self)
    local _ = sys.profile_span_close(self.token)
    self.token = 0
  end
end

local record Clock
  --- What the spans of one name have added up to: how many closed, and the
  --- wall and CPU nanoseconds they took in all.
  type Total = Total

  --- The totals of [`span`] by name. The caller makes it empty
  --- (`local spans: Clock.Spans = {}`), and each span that closes adds to it.
  type Spans = Spans

  --- A span [`span`] opened: hold it in a `<close>` variable, whose close
  --- adds its time to its name's total.
  type Span = Span

  --- A phase [`phase`] opened: hold it in a `<close>` variable.
  type Phase = Phase
end

local NS <const> = 1000000000

--- The wall clock in nanoseconds, which can step backwards when the host
--- adjusts it. Unlike os.time, it is not calendar seconds:
--- [`cosmic.time`]'s `civil` and `format_rfc3339` name it on the UTC
--- calendar. Raises when the clock cannot be read, which a host that runs
--- cosmic at all never refuses.
function Clock.now_ns(): integer
  local reading, trouble = sys.clock_gettime(sys.CLOCK_REALTIME)
  if reading == nil then
    error("clock: clock_gettime(CLOCK_REALTIME): " .. trouble, 2)
  end
  return reading
end

--- A clock that only moves forward, for measuring elapsed duration in
--- nanoseconds. Use it for elapsed time in place of os.clock; it measures wall
--- duration, so load from other processes counts: [`cpu_ns`] measures the CPU
--- time of the calling thread. Raises when the clock cannot
--- be read, which a host that runs cosmic at all never refuses.
function Clock.monotonic_ns(): integer
  local reading, trouble = sys.clock_gettime(sys.CLOCK_MONOTONIC)
  if reading == nil then
    error("clock: clock_gettime(CLOCK_MONOTONIC): " .. trouble, 2)
  end
  return reading
end

--- The CPU time the calling thread has used, in nanoseconds: time it spent
--- running, which a sleep, a wait, load from other processes and the time of
--- other threads of this process do not advance. Use it to time work on this
--- thread against other work, where [`monotonic_ns`] would count a stretch in
--- which the host ran something else. Its zero is not a moment: only the
--- difference of two readings on one thread means anything, and a reading
--- taken on another thread is no reading of this one. Its resolution is the
--- host's, which can be a microsecond or a tick coarser than [`monotonic_ns`],
--- so time work long enough to read. Raises, saying so, when the host has no
--- CPU clock for a thread, since a wall clock in its place would time the load
--- on the host as well as the work: time the work with [`monotonic_ns`] then,
--- knowing what it counts.
function Clock.cpu_ns(): integer
  local reading, trouble = sys.clock_gettime(sys.CLOCK_THREAD_CPUTIME_ID)
  if reading == nil then
    error("clock: clock_gettime(CLOCK_THREAD_CPUTIME_ID): " .. trouble ..
        ": this host has no CPU clock for a thread; use Clock.monotonic_ns, which counts wall time", 2)
  end
  return reading
end

--- Waits `ns` nanoseconds. In a task of [`Poll.run`] only that task waits, and the others run; anywhere else the
--- process sleeps, resuming the sleep when a signal interrupts it, so the whole time passes. A task the run is
--- killing, or one under a C call it cannot yield across (a `table.sort` comparator), sleeps the process too.
--- Returns true once the time has passed, or nil and a Failure: of kind "cancelled" where the task was cancelled
--- first, or the system's reason where it refused the sleep. Raises when `ns` is negative or not an integer.
---
---     assert(Clock.sleep(Clock.ms(250)))
--- @param ns integer The nanoseconds to wait
--- @return true Once they have passed
function Clock.sleep(ns: integer): (true) | (nil, Failure)
  if math.type(ns) ~= "integer" or ns < 0 then
    error("clock: Clock.sleep takes a whole number of nanoseconds, 0 or more", 2)
  end
  local parks, delay = Waits.parks, Waits.delay
  if parks ~= nil and delay ~= nil and parks() then
    return delay(ns)
  end
  local held_sleep = Waits.held_sleep
  if held_sleep ~= nil then
    held_sleep(ns)
    return true
  end
  local ok, trouble = sys.nanosleep(ns)
  if not ok then
    return nil, Failure.new("clock: " .. trouble)
  end
  return true
end

--- `n` units of `unit_ns` nanoseconds each, for the constructors below;
--- raises, blaming their caller, for a span that is not a whole number of
--- nanoseconds an integer holds.
local function span(n: number, unit_ns: integer, name: string): integer
  local kind = math.type(n)
  if kind == "integer" then
    local count = assert(math.tointeger(n), "n is an integer by math.type, so it converts")
    local most = math.maxinteger // unit_ns
    if count > most or count < -most then
      error(("clock: %s(%d) is outside what an integer of nanoseconds holds"):format(name, count), 3)
    end
    return count * unit_ns
  else
    -- A count like 1.005 has no exact binary form, so its product is
    -- only near a whole number: within a few units in the last place.
    local scaled = n * unit_ns
    local whole = math.floor(scaled + 0.5)
    if math.type(whole) ~= "integer" or math.abs(scaled - whole) > math.abs(scaled) * 2 ^ -50 then
      error(("clock: %s(%s) is not a whole number of nanoseconds an integer holds"):format(name,
        tostring(n)), 3)
    end
    return whole
  end
end

--- `n` milliseconds as nanoseconds: `Clock.ms(250)` is 250000000. A float
--- is as good as an integer when the span is a whole number of
--- nanoseconds, to within the rounding of the product (`Clock.ms(0.5)` is
--- 500000, and `Clock.seconds(1.005)` is 1005000000). Raises for anything
--- else: a span with a fraction of a nanosecond, or one outside what an
--- integer holds.
function Clock.ms(n: number): integer
  return span(n, 1000000, "Clock.ms")
end

--- A timeout or a deadline's length: `Clock.seconds(5)` is 5000000000
--- nanoseconds. A count is held to what [`ms`] holds one to.
function Clock.seconds(n: number): integer
  return span(n, NS, "Clock.seconds")
end

--- Minutes as nanoseconds: `Clock.minutes(1.5)` is 90000000000. A
--- count is held to what [`ms`] holds one to.
function Clock.minutes(n: number): integer
  return span(n, 60 * NS, "Clock.minutes")
end

--- Hours as nanoseconds: `Clock.hours(1)` is 3600000000000. A count is
--- held to what [`ms`] holds one to.
function Clock.hours(n: number): integer
  return span(n, 3600 * NS, "Clock.hours")
end

--- The count of `unit` nanoseconds that covers `ns`, rounded up, for a
--- raw call that takes its span as a count of one unit: `Clock.ceil(ns,
--- Clock.ms(1))` is the milliseconds a poll waits, and 1 for a single
--- nanosecond, where rounding down would make 0, no wait at all.
--- Raises for a `unit` below 1.
function Clock.ceil(ns: integer, unit: integer): integer
  if unit < 1 then
    error("clock: unit must be above 0", 2)
  end
  return ns // unit + (if ns % unit ~= 0 then 1 else 0 end)
end

--- What is left of a wait that ends at `deadline` on [`monotonic_ns`], from 0: `nil` for a wait with no end, as a
--- timeout of `nil` means. Take the deadline once (`Clock.monotonic_ns() + limit`) and pass `Clock.left(deadline)`
--- to each wait, so that all of them together end within `limit`.
function Clock.left(deadline?: integer): integer?
  if deadline == nil then return nil end
  return math.max(deadline - Clock.monotonic_ns(), 0)
end

--- Times the code from here to the end of the block, by name: hold the
--- result in a `<close>` variable (`local _t <close> = Clock.span(spans,
--- "parse")`). When the block ends (at its `end`, a `return`, a `break`
--- or an error), the wall time ([`monotonic_ns`]) and the CPU time of this
--- thread ([`cpu_ns`]) since this call are added to `spans[name]`, and its
--- count goes up by one. In a loop's body each pass is a span. Spans nest:
--- an outer span's time holds the inner's, and a span inside one of the
--- same name adds its time to that name a second time. Both clocks are
--- read here, so a host with no CPU clock for a thread raises here, as
--- [`cpu_ns`] does, before the code it would time runs.
function Clock.span(spans: Clock.Spans, name: string): Clock.Span
  local opened: Span = { spans = spans, name = name, wall_ns = closing_reading(sys.CLOCK_MONOTONIC, "CLOCK_MONOTONIC"), cpu_ns = Clock.cpu_ns(),
    token = sys.profile_span_open(name) }
  return opened
end

--- Marks the code from here to the end of the block as the phase `name`
--- of the profile `COSMIC_PROFILE` takes: hold the result in a `<close>`
--- variable (`local p <close> = Clock.phase("test.keying")`). Each sample
--- taken in it stands under `[name]`, and the profile totals its wall and
--- CPU time. [`Phase.next`] ends it and opens the next in its place, for
--- steps that follow each other. With no profile taken, it does nothing.
function Clock.phase(name: string): Clock.Phase
  local opened: Phase = { token = sys.profile_span_open(name) }
  return opened
end

--- Milliseconds of `ns`, to three places, as [`report`] shows them.
local function ms_of(ns: integer): string
  return ("%.3f ms"):format(ns / 1000000)
end

--- How many characters `name` shows as: its UTF-8 characters, or its
--- bytes where it is no valid UTF-8.
local function shown_width(name: string): integer
  return utf8.len(name) or #name
end

--- The totals of `spans`, one line a name, the name that took the most wall
--- time first (by name where two took the same): the name, the count of
--- its spans, and their wall and CPU time in milliseconds, as in
--- `parse  12 spans, 35.201 ms wall, 30.002 ms cpu`. Names are padded to
--- the longest, so the counts line up when the lines are printed.
function Clock.report(spans: Clock.Spans): {string}
  local record Row
    name: string
    total: Clock.Total
  end
  local rows: mut {Row} = {}
  local width = 0
  for name, total in pairs(spans) do
    rows[#rows + 1] = { name = name, total = total }
    width = math.max(width, shown_width(name))
  end
  table.sort(rows, function(a: Row, b: Row): boolean
    if a.total.wall_ns ~= b.total.wall_ns then return a.total.wall_ns > b.total.wall_ns end
    return a.name < b.name
  end)
  local lines: mut {string} = {}
  for _, row in ipairs(rows) do
    local total = row.total
    -- Padded by hand: a `%-Ns` width past two digits is refused by format,
    -- and it counts bytes.
    local padded = row.name .. (" "):rep(width - shown_width(row.name))
    lines[#lines + 1] = ("%s  %d %s, %s wall, %s cpu"):format(padded, total.count,
      if total.count == 1 then "span" else "spans" end,
      ms_of(total.wall_ns), ms_of(total.cpu_ns))
  end
  return lines
end

local host_monotonic, host_wall = Clock.monotonic_ns, Clock.now_ns

--- Puts `reading` in the field `name` of `module`, this one, whose fields are fixed to every other caller.
local function replace(module: any, name: string, reading: function(): integer)
  if module is mut {string: function(): integer} then rawset(module, name, reading) end -- checked: is_on_record
end

Waits.read_by = function(monotonic?: function(): integer, wall?: function(): integer)
  replace(Clock, "monotonic_ns", monotonic or host_monotonic)
  replace(Clock, "now_ns", wall or host_wall)
end

return Clock
