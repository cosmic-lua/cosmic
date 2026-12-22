--- The name a run of [`internal.build.fix`] speaks by: `fix`, or `check` for the run that writes nothing. Each line it says and
--- its summary start with it, whichever module of the run says them.

local logger = require("internal.build.logger")

local record voice
  --- The verb that runs.
  mut verb: string
end

voice.verb = "fix"

--- Says `line` on stdout, after the verb's name.
function voice.say(line: string)
  logger.log:say(voice.verb .. ": " .. line)
end

--- Complains of `line` on stderr, after the verb's name.
function voice.complain(line: string)
  logger.log:complain(voice.verb .. ": " .. line)
end

--- Says `detail` on stderr as the verb's summary, or as a line of its progress ([`logger.summary`]).
function voice.summary(detail: string)
  local _, _ = logger.summary(voice.verb, detail)
end

return voice
