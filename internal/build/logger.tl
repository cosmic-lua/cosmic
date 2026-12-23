--- The logger cosmic's own verbs write through, whose complaints carry
--- "cosmic", and the summary a verb ends a run with. A verb's stdout is
--- its result; stderr says what went wrong, and how a run that passed
--- went.

local Fs = require("cosmic.fs")
local Log = require("cosmic.log")
local TerminalText = require("internal.build.terminal_text")

local record logger
  --- The logger, whose complaints carry "cosmic", with what a terminal would act on in them escaped
  --- ([`TerminalText.lines`]): a complaint repeats what a file or its name said. `say` writes a line as it is, since a
  --- verb's stdout may be data; a caller whose line repeats hostile text escapes it first.
  mut log: Log.Logger
  --- The descriptor `log:say` writes to: stdout, unless the verb sets it to stderr because its stdout is data
  --- another program reads (`cosmic test --list`), which it then writes itself.
  mut said_to: integer
  summary: function(verb: string, detail: string): boolean, string
end

logger.said_to = Fs.stdout

--- The logger of a program, which writes a line as it is.
local raw <const> = Log.new("cosmic")

logger.log = {
  name = "cosmic",
  say = function(_: Log.Logger, line: string): boolean, string
    local wrote, why = Fs.put(logger.said_to, line .. "\n")
    if not wrote then return false, tostring(why) end
    return true, ""
  end,
  complain = function(self: Log.Logger, line: string): boolean, string
    return raw.complain(self, TerminalText.lines(line))
  end,
}

--- `verb: detail` on stderr: how a run went, its counts and how long it
--- took (`fix: 3 Teal files, 0 fixed, 12 ms`), or why it found nothing.
--- False and why when the write fails, as [`Log.Logger.say`] returns.
function logger.summary(verb: string, detail: string): boolean, string
  local wrote, why = Fs.put(Fs.stderr, verb .. ": " .. TerminalText.lines(detail) .. "\n")
  if not wrote then return false, tostring(why) end
  return true, ""
end

return logger
