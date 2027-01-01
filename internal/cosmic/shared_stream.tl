--- Internal: a stream that several programs read as one file, each byte of it going to one of them
--- ([`cosmic.service.commands`], [`cosmic.service.unix`]).

local Defer = require("cosmic.defer")
local type Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")
local type Stream = require("cosmic.stream")

local class SharedStream
  stream: Stream.Reader
  --- Held during a read.
  turn: Poll.Lock

  function read(self, count: integer): (string) | (nil, Failure)
    local held, unheld = self.turn:acquire()
    if held == nil then return nil, unheld end
    local _ <close> = Defer.new(function() self.turn:release() end)
    local got, why = self.stream:read(count)
    if got == nil then return nil, why end
    return if got == false then "" else got end
  end
end

local record shared_stream
  type SharedStream = SharedStream
end

--- Returns `stream` for several readers, in a task of [`Poll.run`].
function shared_stream.new(stream: Stream.Reader): SharedStream
  return { stream = stream, turn = Poll.lock("a stream that programs share, outside a task") }
end

--- Returns the `read` of one open file ([`Directory.Open`]) of what `stream` returns: a function that returns nil and a
--- Failure while there is none. A program whose read was cut off as its reply came asks again at the same offset, and has the same
--- bytes again.
function shared_stream.reads(stream: function(): (SharedStream) | (nil, Failure)): function(integer, integer): (string) | (nil, Failure)
  -- What came and was not given yet is in `rest`.
  local last, last_at, rest = "", -1, ""
  return function(at: integer, count: integer): (string) | (nil, Failure)
    if at == last_at then rest = last .. rest end
    if rest == "" then
      local from, none = stream()
      if from == nil then return nil, none end
      local got, why = from:read(count)
      if got == nil then return nil, why end
      rest = got
    end
    last, last_at = rest:sub(1, count), at
    rest = rest:sub(count + 1)
    return last
  end
end

return shared_stream
