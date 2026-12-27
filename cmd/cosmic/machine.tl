--- The `machine` verb: [`cosmic.machine`] on the standard streams.

local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Machine = require("cosmic.machine")
local Poll = require("cosmic.poll")
local Signal = require("cosmic.signal")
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

--- The most bytes that a pipe with room takes with no wait, on every system (PIPE_BUF).
local PIECE <const> = 512

--- Standard output, written only where a write does not wait: a client that is slow to read stops no request.
local class Events is Stream.Writer
  output: Stream.Writer
  --- Whether a signal has come, after which nobody need read.
  mut over: boolean

  function write(self, bytes: string): (true) | (nil, Failure)
    for at = 1, #bytes, PIECE do
      -- Asked before the wait and after it, as a signal wakes only a wait that has begun.
      if not self.over then
        local ready, why = Poll.writable(1)
        if ready == nil then return nil, why end
      end
      if self.over then return nil, Failure.new("a signal ends the machine") end
      local put, trouble = self.output:write(bytes:sub(at, at + PIECE - 1))
      if put == nil then return nil, trouble end
    end
    return true
  end

  function close(self): (true) | (nil, Failure) return self.output:close() end

  function abort(self): (true) | (nil, Failure) return self.output:abort() end
end

local function run(read: verb_spec.Read): integer
  local given = read.line.words[1]
  if given ~= nil then
    return Flags.refuser(Verb, "cosmic machine", bare.complainer("machine", bare.err))("takes no words, given " .. bare.shown(given))
  end
  local requests: Requests = { input = Stream.from_fd(0), skip = nil }
  local events: Events = { output = Stream.to_fd(1), over = false }
  -- A signal ends the programs first, and then this one.
  local guard <close> = assert(Signal.guard())
  local troubles: mut {Failure} = {}
  Poll.run(function()
    local serving = Poll.spawn(function()
      local ok, why = Machine.serve(requests, events)
      if ok == nil then troubles[#troubles + 1] = why end
    end)
    local watching = Poll.spawn(function()
      if guard:wait() == nil then return end
      serving:cancel()
      events.over = true
      Poll.closing(1)
    end)
    local _, _ = serving:join()
    watching:cancel()
  end)
  local why = troubles[1]
  if why == nil then return 0 end
  if guard:count() > 0 then return bare.undone end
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
