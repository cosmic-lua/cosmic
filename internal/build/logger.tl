--- The logger cosmic's own verbs write through, whose complaints carry
--- "cosmic", and the summary a verb ends a run with. A verb's stdout is
--- its result; stderr says what went wrong, and how a run that passed
--- went.

local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Log = require("cosmic.log")
local TerminalText = require("internal.build.terminal_text")

--- The lines `log:say` was given while they are held ([`logger.hold`]), or nil where they are written.
local record Holding
  mut lines?: mut {string}
end

--- Why the first write to stdout that did not go was lost ([`logger.out`]), or nil where every one went.
local record Losing
  mut why?: string
end

local holding: Holding = {}
local losing: Losing = {}

--- What [`logger.hold`] returns: the hold ends as a `<close>` local of it does.
local class Held
  --- Ends the hold and writes the lines held to stderr; nothing where it has ended.
  function release(self)
    local lines = holding.lines
    holding.lines = nil
    if lines ~= nil and #lines > 0 then
      local _, _ = Fs.put(Fs.stderr, table.concat(lines, "\n") .. "\n")
    end
  end

  function __close(self)
    self:release()
  end
end

local record logger
  --- The logger, whose complaints carry "cosmic", with what a terminal would act on in them escaped
  --- ([`TerminalText.lines`]): a complaint repeats what a file or its name said. `say` writes a line as it is, since a
  --- verb's stdout may be data; a caller whose line repeats hostile text escapes it first.
  mut log: Log.Logger
  --- The descriptor `log:say` writes to: stdout, unless the verb sets it to stderr because its stdout is data
  --- another program reads (`cosmic test --list`), which it then writes itself.
  mut said_to: integer
  type Held = Held
  out: function(text: string): boolean, string
  verdict: function(verb: string, code: integer): integer
  hold: function(): Held
  settle: function(line: string): boolean, string
  summary: function(verb: string, detail: string): boolean, string
end

logger.said_to = Fs.stdout

--- Writes `text` to stdout, and keeps why the bytes did not all go, for [`logger.verdict`] to say.
local function written(text: string): Failure?
  local wrote, why = Fs.put(Fs.stdout, text)
  if wrote then return nil end
  losing.why = losing.why or tostring(why)
  return why
end

--- Writes `text` to stdout, as given. False and why where the bytes did not all go, which [`logger.verdict`] says of
--- the run too, so a caller with nothing to stop may ignore it.
function logger.out(text: string): boolean, string
  local why = written(text)
  if why == nil then return true, "" end
  return false, tostring(why)
end

--- The exit code of a run of `verb` that ended with `code`: 5 and a complaint where it would pass, but a write to
--- stdout was lost, since a result cut by a full disk or a closed pipe is no whole one. A run that did not pass keeps
--- its own code, and the loss is said beside it, unless the code is 5: that run has said what it could not do.
function logger.verdict(verb: string, code: integer): integer
  local why = losing.why
  losing.why = nil
  if why == nil or code == 5 then return code end
  logger.log:complain(verb .. ": standard output: " .. why)
  return if code == 0 then 5 else code end
end

--- `line` where the logger says: stdout, or stderr, where a lost line is no lost result.
local function put(line: string): Failure?
  if logger.said_to == Fs.stdout then return written(line .. "\n") end
  local wrote, why = Fs.put(logger.said_to, line .. "\n")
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

--- Holds what `log:say` writes until the `<close>` local of the result ends, which writes it to stderr: a run that
--- fails, or is ended by an error, says all it would have. [`logger.settle`] drops it. A caller about to end the
--- process, which closes no local, calls `release` first.
function logger.hold(): Held
  holding.lines = {}
  return {}
end

--- Writes `line` where the logger says, in place of every line held.
function logger.settle(line: string): boolean, string
  local why = put(line)
  if why ~= nil then return false, tostring(why) end
  if holding.lines ~= nil then holding.lines = {} end
  return true, ""
end

--- `verb: detail` on stderr: how a run went, its counts and how long it
--- took (`fix: 3 Teal files, 0 fixed, 12 ms`), or why it found nothing.
--- False and why when the write fails, as [`Log.Logger.say`] returns.
function logger.summary(verb: string, detail: string): boolean, string
  local wrote, why = Fs.put(Fs.stderr, verb .. ": " .. TerminalText.lines(detail) .. "\n")
  if not wrote then return false, tostring(why) end
  return true, ""
end

return logger
