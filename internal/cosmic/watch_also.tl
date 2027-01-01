--- Internal: what a queue of [`cosmic.watch`] also waits for. A disk that another program serves tells of its changes on a
--- connection, and no queue of the system can hold one. [`./internal/cosmic/volume_calls.tl`] puts the connections here and
--- reads them in `watch_read`. A program that watches loads no volume for this.

local type Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")

local record watch_also
  --- The descriptors of those connections, by the queue's descriptor.
  fds: mut {integer: mut {integer}}
end

watch_also.fds = {}

--- Waits until the queue `fd` has something to tell, or a program that serves a disk has.
function watch_also.wait(fd: integer, timeout_ns: integer?): (true) | (nil, Failure)
  local also = watch_also.fds[fd]
  if also == nil then return Poll.readable(fd, timeout_ns) end
  local fds, events: mut {integer}, mut {integer} = { fd }, { sys.POLLIN }
  for _, one in ipairs(also) do
    fds[#fds + 1], events[#events + 1] = one, sys.POLLIN
  end
  local had, why = Poll.wait_any(fds, events, timeout_ns)
  if had == nil then return nil, why end
  return true
end

return watch_also
