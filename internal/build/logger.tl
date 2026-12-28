--- The logger cosmic's own verbs write through, whose error messages carry "cosmic", and the summary a verb ends a
--- run with. A verb's stdout is its result. Its stderr reports what went wrong and how a passing run went.

local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Log = require("cosmic.log")
local TerminalText = require("cosmic.terminal_text")

--- The lines `log:say` received while held ([`logger.hold`]), or nil when they are written.
local record Holding
  mut lines?: mut {string}
end

--- The error from the first failed write to stdout ([`logger.out`]), or nil if every write succeeded.
local record Losing
  mut why?: string
end

local holding: Holding = {}
local losing: Losing = {}

--- The value returned by [`logger.hold`]. The hold ends when its `<close>` local closes.
local class Held
  --- Ends the hold and writes the held lines to stderr. Does nothing if the hold has already ended.
  function release(self)
    local lines = holding.lines
    holding.lines = nil
    if lines ~= nil and #lines > 0 then
      local _, _ = Fs.stderr:write(table.concat(lines, "\n") .. "\n")
    end
  end

  function __close(self)
    self:release()
  end
end

local record logger
  --- The logger, whose complaints carry "cosmic" and escape anything a terminal would act on
  --- ([`TerminalText.lines`]), because a complaint repeats what a file or its name says. `say` writes a line as given
  --- because a verb's stdout may be data. A caller whose line repeats hostile text escapes it first.
  mut log: Log.Logger
  --- The stream `log:say` writes to. Defaults to stdout, unless the verb sets it to stderr because stdout carries
  --- data for another program (`cosmic test --list`) that the verb writes itself.
  mut said_to: Fs.File
  type Held = Held
  out: function(text: string): boolean, string
  verdict: function(verb: string, code: integer): integer
  hold: function(): Held
  settle: function(line: string): boolean, string
  summary: function(verb: string, detail: string): boolean, string
end

logger.said_to = Fs.stdout

--- Writes `text` to stdout. If the write fails, records the error for [`logger.verdict`] and returns the failure;
--- otherwise returns nil.
local function written(text: string): Failure?
  local wrote, why = Fs.stdout:write(text)
  if wrote then return nil end
  losing.why = losing.why or tostring(why)
  return why
end

--- Writes `text` to stdout as given. Returns true and "" on success, or false and an error message if the write
--- fails. [`logger.verdict`] also reports a failed write for the run, so a caller with nothing to stop may ignore the
--- return value.
function logger.out(text: string): boolean, string
  local why = written(text)
  if why == nil then return true, "" end
  return false, tostring(why)
end

--- Returns the exit code for a run of `verb` that ended with `code`. Logs a complaint and returns 5 if a write to
--- stdout was lost and the run would pass, because a result cut by a full disk or a closed pipe is incomplete. A run
--- that did not pass keeps its own `code`, and a lost write is logged beside it, except when `code` is 5: that run
--- has already reported what it could not do.
function logger.verdict(verb: string, code: integer): integer
  local why = losing.why
  losing.why = nil
  if why == nil or code == 5 then return code end
  logger.log:complain(verb .. ": standard output: " .. why)
  return if code == 0 then 5 else code end
end

--- Writes `line` to [`logger.said_to`] (stdout or stderr). A failed write to stderr is not recorded as a lost result.
--- Returns nil on success, or the failure.
local function put(line: string): Failure?
  if logger.said_to == Fs.stdout then return written(line .. "\n") end
  local wrote, why = logger.said_to:write(line .. "\n")
  if not wrote then return why end
  return nil
end

--- The logger of a program, which writes a line as it is.
local raw <const> = Log.new("cosmic")

logger.log = {
  name = "cosmic",
  say = function(_: Log.Logger, line: string): Failure?
    local held = holding.lines
    if held ~= nil then
      held[#held + 1] = line
      return nil
    end
    return put(line)
  end,
  complain = function(self: Log.Logger, line: string): Failure?
    return raw.complain(self, TerminalText.lines(line))
  end,
}

--- Holds lines written with `log:say` until the returned `<close>` local closes, then writes them to stderr. This
--- ensures a run that fails or raises an error still prints everything it logged. [`logger.settle`] discards the held
--- lines. Ending the process does not close locals, so a caller about to exit calls `release` first.
function logger.hold(): Held
  holding.lines = {}
  return {}
end

--- Writes `line` to the logger's output, replacing all held lines.
function logger.settle(line: string): boolean, string
  local why = put(line)
  if why ~= nil then return false, tostring(why) end
  if holding.lines ~= nil then holding.lines = {} end
  return true, ""
end

--- Writes `verb: detail` to stderr to report how a run went, its counts and duration
--- (`fix: 3 Teal files, 0 fixed, 12 ms`), or why it found nothing. Returns true and "" on success, or false and an
--- error message if the write fails.
function logger.summary(verb: string, detail: string): boolean, string
  local wrote, why = Fs.stderr:write(verb .. ": " .. TerminalText.lines(detail) .. "\n")
  if not wrote then return false, tostring(why) end
  return true, ""
end

return logger
