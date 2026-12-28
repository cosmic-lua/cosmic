--- Progress lines for a phase that can take a long time, so a slow run reports where it is: "test: running 120/2300
--- tests, 40 s". A phase that finishes within ten seconds prints nothing. After ten seconds, it prints a line every
--- ten seconds if stderr is a terminal, and every thirty seconds if it is not, so a CI log gets a few lines per
--- minute instead of a stream. Each line is a plain line, never rewritten in place.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local logger = require("internal.build.logger")

local record progress
  --- Where a phase writes its lines and how it reads the time, supplied by tests in place of stderr and the monotonic
  --- clock.
  record Options
    say: function(verb: string, detail: string)
    terminal: boolean
    now: function(): integer
  end

  --- A piece of work a phase has under way, and when it began.
  record Running
    name: string
    started_ns: integer
  end

  --- Progress tracker for a phase; call `tick` as work finishes.
  record Phase
    --- Prints a progress line when one is due, reporting `done` of `total` finished, followed by `; <detail>` if
    --- `detail` returns a non-empty string (for example, what is still running, so a stalled phase shows what holds
    --- it). `detail` is called only when a line is due.
    tick: function(done: integer, total: integer, detail?: function(): string)
  end
end

--- Delay before a phase prints its first progress line.
local after_ns <const> = Clock.seconds(10)
--- Interval between progress lines when stderr is a terminal, and when it is not.
local terminal_ns <const> = Clock.seconds(10)
local pipe_ns <const> = Clock.seconds(30)

--- Formats elapsed nanoseconds `ns` for a progress line: seconds under two minutes, and whole minutes with remaining
--- seconds from two minutes on.
function progress.elapsed(ns: integer): string
  local seconds = ns // Clock.seconds(1)
  if seconds < 120 then
    return tostring(seconds) .. " s"
  end
  return tostring(seconds // 60) .. " min " .. tostring(seconds % 60) .. " s"
end

--- Returns the `count` longest-running items in `running` at `now`, longest first, formatted as `name <elapsed>` and
--- joined by ", ". Used in progress lines when a phase stalls. Returns "" if `running` is empty.
function progress.longest(running: {progress.Running}, now: integer, count: integer): string
  local oldest: mut {progress.Running} = {}
  for _, work in ipairs(running) do
    oldest[#oldest + 1] = work
  end
  table.sort(oldest, function(a: progress.Running, b: progress.Running): boolean
    return a.started_ns < b.started_ns
  end)
  local named: mut {string} = {}
  for i = 1, math.min(count, #oldest) do
    local work = assert(oldest[i])
    named[i] = work.name .. " " .. progress.elapsed(now - work.started_ns)
  end
  return table.concat(named, ", ")
end

local function say_to_stderr(verb: string, detail: string)
  local _, _ = logger.summary(verb, detail)
end

--- Starts a phase now, formatted as `verb: what <done>/<total> <unit>s,
--- <elapsed>[; <detail>]`, `unit` a noun made plural by an `s`. `options` is
--- where it says its lines and reads the time, by default stderr, as
--- [`internal.build.logger`]'s `summary` writes it, and the monotonic clock.
function progress.phase(verb: string, what: string, unit: string,
                        options?: progress.Options): progress.Phase
  local say = say_to_stderr
  local terminal = Proc.tty(Fs.stderr.fd)
  local now = Clock.monotonic_ns
  if options ~= nil then
    say, terminal, now = options.say, options.terminal, options.now
  end
  local every_ns = pipe_ns
  if terminal then every_ns = terminal_ns end
  local started_ns = now()
  -- Timestamp of the last printed line, stored in a list of at most one element because a closure can mutate a table
  -- but not an outer local.
  local said: mut {integer} = {}
  return {
    tick = function(done: integer, total: integer, detail?: function(): string)
      local at = now()
      if at - started_ns < after_ns then return end
      for _, last in ipairs(said) do
        if at - last < every_ns then return end
      end
      table.remove(said)
      table.insert(said, at)
      local more = ""
      if detail ~= nil then
        more = detail()
        if more ~= "" then more = "; " .. more end
      end
      say(verb, what .. " " .. tostring(done) .. "/" .. tostring(total) .. " " .. unit .. "s, " ..
          progress.elapsed(at - started_ns) .. more)
    end,
  }
end

return progress
