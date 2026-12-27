--- Clocks, sleeping, and exact time spans, all in nanoseconds so callers never track units. It depends only on
--- [`cosmic.sys`]: a module that only reads a clock, waits, or builds a timeout uses this module instead of
--- [`cosmic.time`], avoiding calendar and time zone code.
---
--- A span is an integer count of nanoseconds. [`ms`], [`seconds`], [`minutes`] and [`hours`] build a span from a
--- count (`Clock.seconds(5)`), and [`ceil`] converts it back to a coarser unit. [`cosmic.time`] handles calendar
--- moments and calendar spans.
---
--- [`span`] times a stretch of code by name, and [`report`] lists the names by time spent. Under `COSMIC_PROFILE`
--- ([doc/performance.md](../doc/performance.md)), each span also records a profile span, and [`phase`] marks a
--- stretch for the profile alone.
---
--- A test of code that waits can hold the clock with [`cosmic.clock.testing`] so the test does not wait.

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

--- Reads `clock` when a span closes, raising at the scope where the span ends if the read fails. [`Clock.span`]
--- already read this clock when the span opened.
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

--- Returns the wall clock in nanoseconds. It can step backwards when the host adjusts the clock. Unlike os.time, it
--- is not calendar seconds: [`cosmic.time`]'s `civil` and `format_rfc3339` convert it to the UTC calendar. Raises
--- when the clock cannot be read, which does not happen on a host that runs cosmic.
function Clock.now_ns(): integer
  local reading, trouble = sys.clock_gettime(sys.CLOCK_REALTIME)
  if reading == nil then
    error("clock: clock_gettime(CLOCK_REALTIME): " .. trouble, 2)
  end
  return reading
end

--- Returns a reading in nanoseconds from a clock that only moves forward. Use it for elapsed time in place of
--- os.clock. It measures wall duration, so load from other processes counts. For the CPU time of the calling thread,
--- use [`cpu_ns`]. Raises when the clock cannot be read, which a host that runs cosmic never refuses.
function Clock.monotonic_ns(): integer
  local reading, trouble = sys.clock_gettime(sys.CLOCK_MONOTONIC)
  if reading == nil then
    error("clock: clock_gettime(CLOCK_MONOTONIC): " .. trouble, 2)
  end
  return reading
end

--- Returns the CPU time the calling thread has used, in nanoseconds. Only time spent running advances it. Sleep,
--- waits, load from other processes, and other threads of this process do not. Use it to time work on this thread
--- when [`monotonic_ns`] would count time the host ran something else.
---
--- Its zero is not a wall time. Only the difference of two readings on one thread has meaning, and a reading from
--- another thread does not apply to this one. Its resolution is the host's, which can be a microsecond or a tick
--- coarser than [`monotonic_ns`], so time work long enough to read.
---
--- Raises, saying so, when the host has no CPU clock for a thread, because a wall clock in its place would time host
--- load as well as the work. In that case, time the work with [`monotonic_ns`], knowing what it counts.
function Clock.cpu_ns(): integer
  local reading, trouble = sys.clock_gettime(sys.CLOCK_THREAD_CPUTIME_ID)
  if reading == nil then
    error("clock: clock_gettime(CLOCK_THREAD_CPUTIME_ID): " .. trouble ..
        ": this host has no CPU clock for a thread; use Clock.monotonic_ns, which counts wall time", 2)
  end
  return reading
end

--- Waits `ns` nanoseconds. In a task of [`Poll.run`], only that task waits and the other tasks run. Anywhere else,
--- the process sleeps and resumes if a signal interrupts it, so the full time passes. A task that the run is killing,
--- or one inside a C call it cannot yield across (such as a `table.sort` comparator), sleeps the process too. Returns
--- true once the time has passed, or nil and a Failure. The Failure has kind "cancelled" if the task was cancelled
--- first, or the system's reason if the system refused the sleep. Raises when `ns` is negative or not an integer.
---
---     assert(Clock.sleep(Clock.ms(250)))
function Clock.sleep(ns: integer): (true) | (nil, Failure)
  if math.type(ns) ~= "integer" or ns < 0 then
    error("clock: Clock.sleep takes a whole number of nanoseconds, 0 or more", 2)
  end
  local parks, delay = Waits.parks, Waits.delay
  if parks ~= nil and delay ~= nil and parks() then
    return delay(ns)
  end
  local ok, trouble = sys.nanosleep(ns)
  if not ok then
    return nil, Failure.new("clock: " .. trouble)
  end
  return true
end

--- Returns `n` units of `unit_ns` nanoseconds each, for the constructors below. Raises at the constructor's caller if
--- the result is not a whole number of nanoseconds that fits in an integer.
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
    local whole = if scaled >= -(2 ^ 63) and scaled < 2 ^ 63 then math.floor(scaled + 0.5) else nil end
    if whole == nil or math.abs(scaled - whole) > math.abs(scaled) * 2 ^ -50 then
      error(("clock: %s(%s) is not a whole number of nanoseconds an integer holds"):format(name,
        tostring(n)), 3)
    end
    return whole
  end
end

--- Returns `n` milliseconds in nanoseconds: `Clock.ms(250)` is 250000000. Accepts a float when the span is a whole
--- number of nanoseconds within product rounding (`Clock.ms(0.5)` is 500000, and `Clock.seconds(1.005)` is
--- 1005000000). Raises if the span has a fractional nanosecond or does not fit in an integer.
function Clock.ms(n: number): integer
  return span(n, 1000000, "Clock.ms")
end

--- Returns `n` seconds in nanoseconds: `Clock.seconds(5)` is 5000000000. Enforces the same rules on `n` as [`ms`].
function Clock.seconds(n: number): integer
  return span(n, NS, "Clock.seconds")
end

--- Returns `n` minutes in nanoseconds: `Clock.minutes(1.5)` is 90000000000. Enforces the same rules on `n` as [`ms`].
function Clock.minutes(n: number): integer
  return span(n, 60 * NS, "Clock.minutes")
end

--- Returns `n` hours in nanoseconds: `Clock.hours(1)` is 3600000000000. Enforces the same rules on `n` as [`ms`].
function Clock.hours(n: number): integer
  return span(n, 3600 * NS, "Clock.hours")
end

--- Returns the number of `unit`-nanosecond steps that cover `ns`, rounded up. Use it for a raw call that takes a span
--- in one unit: `Clock.ceil(ns, Clock.ms(1))` gives the milliseconds a poll waits, returning 1 for a single
--- nanosecond instead of rounding down to 0 (no wait). Raises if `unit` is below 1.
function Clock.ceil(ns: integer, unit: integer): integer
  if unit < 1 then
    error("clock: unit must be above 0", 2)
  end
  return ns // unit + (if ns % unit ~= 0 then 1 else 0 end)
end

--- Returns the [`monotonic_ns`] reading when a wait of `timeout_ns` from now ends. Returns `nil` when `timeout_ns` is
--- `nil` (no end) or too long for the clock to count (over 200 years). Use [`left`] to get the remaining time.
function Clock.deadline(timeout_ns?: integer): integer?
  if timeout_ns == nil then return nil end
  local now = Clock.monotonic_ns()
  if timeout_ns > math.maxinteger - now then return nil end
  return now + timeout_ns
end

--- Returns the nanoseconds remaining until `deadline` on [`monotonic_ns`], clamped at 0, or `nil` when `deadline` is
--- `nil` (no end). Compute the deadline once with `Clock.deadline(limit)` and pass `Clock.left(deadline)` to each
--- wait so all waits together end within `limit`.
function Clock.left(deadline?: integer): integer?
  if deadline == nil then return nil end
  return math.max(deadline - Clock.monotonic_ns(), 0)
end

--- Times the code from this call to the end of the block under `name`. Hold the result in a `<close>` variable
--- (`local _t <close> = Clock.span(spans, "parse")`). When the block ends (at `end`, `return`, `break`, or an error),
--- it adds the elapsed wall time ([`monotonic_ns`]) and thread CPU time ([`cpu_ns`]) to `spans[name]` and increments
--- its count by one.
---
--- In a loop body, each pass is a span. Spans nest: an outer span includes the inner span's time, and a nested span
--- with the same name adds its time to that name again. This call reads both clocks, so a host with no CPU clock for
--- a thread raises here, as [`cpu_ns`] does, before the timed code runs.
function Clock.span(spans: Clock.Spans, name: string): Clock.Span
  local opened: Span = { spans = spans, name = name, wall_ns = Clock.monotonic_ns(), cpu_ns = Clock.cpu_ns(),
    token = sys.profile_span_open(name) }
  return opened
end

--- Marks the code from this call to the end of the block as phase `name` in the profile taken by `COSMIC_PROFILE`.
--- Hold the result in a `<close>` variable (`local p <close> = Clock.phase("test.keying")`). Each sample taken in the
--- block is recorded under `[name]`, and the profile totals its wall and CPU time. [`Phase.next`] ends this phase and
--- opens the next one for sequential steps. If no profile is active, it does nothing.
function Clock.phase(name: string): Clock.Phase
  local opened: Phase = { token = sys.profile_span_open(name) }
  return opened
end

--- Formats `ns` as milliseconds to three decimal places, as [`report`] shows them.
local function ms_of(ns: integer): string
  return ("%.3f ms"):format(ns / 1000000)
end

--- Returns the display width of `name` in UTF-8 characters, or its byte length if it is not valid UTF-8.
local function shown_width(name: string): integer
  return utf8.len(name) or #name
end

--- Formats the totals of `spans` as one line per name, sorted by wall time descending (and by name on ties). Each
--- line shows the name, span count, wall time, and CPU time in milliseconds, as in
--- `parse  12 spans, 35.201 ms wall, 30.002 ms cpu`. Names are padded to the longest name so the counts align when
--- printed.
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

return Clock
