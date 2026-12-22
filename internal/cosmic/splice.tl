--- One direction of a connection carried between two streams: what
--- [`cosmic.net.passage`] and the sandbox's relay route
--- ([`internal.cosmic.relay_route`]) each run twice, once each way, over
--- one [`Splice.Moved`].
---
---     -- in a task of Poll.run, the read limit of both being the idle time:
---     local moved = Splice.moved(IDLE_NS)
---     a:set_timeout(IDLE_NS)
---     b:set_timeout(IDLE_NS)
---     local back = Poll.spawn(function() Splice.carry(b, a, moved) end)
---     Splice.carry(a, b, moved)
---     local _, _ = back:join()

local Clock = require("cosmic.clock")
local type Stream = require("cosmic.stream")

--- How many bytes a carry moves at a time.
local CHUNK <const> = 65536

local record Splice
  --- When either direction of a carried connection last moved a byte.
  record Moved
    --- The monotonic time of it.
    mut at: integer
    --- How long neither direction may move one before the carrying ends.
    idle_ns: integer
  end
end

--- What both directions of one connection share, moved now.
function Splice.moved(idle_ns: integer): Splice.Moved
  return { at = Clock.monotonic_ns(), idle_ns = idle_ns }
end

--- Moves bytes from `from` to `to` until `from` ends, then ends what `to`
--- is sent. A failure to write ends this direction alone, the same way: a
--- server may answer and stop reading, and its answer is still the other
--- direction's to carry. A read that fails closes both, as a connection
--- that breaks does so both ways; one that times out does only where
--- neither direction has moved a byte for the idle time (`moved`), so a
--- peer that only listens to a stream is not cut off. The caller closes
--- both once each direction has ended.
function Splice.carry(from: Stream.Duplex, to: Stream.Duplex, moved: Splice.Moved)
  while true do
    local data, failure = from:read(CHUNK)
    if data == false then break end
    if data ~= nil then
      moved.at = Clock.monotonic_ns()
      local wrote, _ = to:write(data)
      if wrote == nil then break end
    elseif failure.kind ~= "timeout" or Clock.monotonic_ns() - moved.at >= moved.idle_ns then
      local _, _ = from:close()
      local _, _ = to:close()
      return
    end
  end
  local _, _ = to:shutdown("write")
end

return Splice
