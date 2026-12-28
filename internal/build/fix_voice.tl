--- The command name used in [`internal.build.fix`] output: `fix`, or `check` when running without writing. Every
--- output line and summary starts with this name, regardless of which module prints it.

local logger = require("internal.build.logger")
local TerminalText = require("cosmic.terminal_text")

local record voice
  --- The verb that runs.
  mut verb: string
end

voice.verb = "fix"

--- Writes `line` to stdout prefixed with the verb name, escaping terminal control sequences because `line` may quote
--- a source file.
function voice.say(line: string)
  logger.log:say(voice.verb .. ": " .. TerminalText.lines(line))
end

--- Writes `line` to stderr prefixed with the verb name.
function voice.complain(line: string)
  logger.log:complain(voice.verb .. ": " .. line)
end

--- Writes `detail` to stderr as the verb's summary or as a progress line ([`logger.summary`]).
function voice.summary(detail: string)
  local _, _ = logger.summary(voice.verb, detail)
end

return voice
