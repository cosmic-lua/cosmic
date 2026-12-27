--- The `machine` verb: [`cosmic.machine`] on the standard streams.

local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Machine = require("cosmic.machine")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local Verb = require("cmd.cosmic.help.machine")
local bare = require("internal.build.bare")
local verb_spec = require("cmd.cosmic.verb_spec")

local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  spec: verb_spec.Spec
end

--- Standard input, read only where a read does not wait: the programs of the machine go on meanwhile, and the descriptor,
--- which others may share, keeps its mode.
local class Requests is Stream.Reader
  input: Stream.Reader

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    local ready, why = Poll.readable(0)
    if ready == nil then return nil, why end
    return self.input:read(max_bytes)
  end

  function close(self): (true) | (nil, Failure) return self.input:close() end
end

local function run(read: verb_spec.Read): integer
  local given = read.line.words[1]
  if given ~= nil then
    return Flags.refuser(Verb, "cosmic machine", bare.complainer("machine", bare.err))("takes no words, given " .. bare.shown(given))
  end
  local requests: Requests = { input = Stream.from_fd(0), skip = nil }
  local ok, why = Machine.serve(requests, Stream.to_fd(1))
  if ok ~= nil then return 0 end
  bare.err("cosmic: machine: " .. bare.escape(why.message, { strict_utf8 = true }))
  return bare.undone
end

verb.spec = {
  name = "machine",
  parsed = run,
  bare = true,
  exits = "`machine` writes its events to standard output and exits 0 when its input ends, 5 when that fails, and 2 for a command line it refuses.",
  passthrough = "it serves until its client's stream ends, and its events are those of the programs it runs",
  guide = "none: a user interface starts it, not a person",
  tests = { "cmd.cosmic.machine_tool_test" },
}

return verb
