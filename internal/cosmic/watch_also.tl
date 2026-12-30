--- Internal: the descriptors that a queue of [`cosmic.watch`] also waits on, besides the queue itself. A disk that another
--- program serves ([`./internal/cosmic/remote_files.tl`]) tells of its changes on a connection, which no queue of the
--- system can hold. [`./internal/cosmic/volume_calls.tl`] adds each such connection here, and reads it in `watch_read`.
--- This module needs nothing else, so that a program that watches loads no volume for it.

local record watch_also
end

--- The descriptors of each queue, by the queue's descriptor.
local also: mut {integer: mut {integer: boolean}} = {}

--- Has the queue `queue` wait on `fd` too.
function watch_also.add(queue: integer, fd: integer)
  local those = also[queue] or {}
  those[fd] = true
  also[queue] = those
end

--- Has the queue `queue` wait on `fd` no more.
function watch_also.remove(queue: integer, fd: integer)
  local those = also[queue]
  if those == nil then return end
  those[fd] = nil
  if next(those) == nil then also[queue] = nil end
end

--- Returns the descriptors that the queue `queue` waits on besides itself, in no order.
function watch_also.fds(queue: integer): {integer}
  local fds: mut {integer} = {}
  for fd in pairs(also[queue] or {}) do
    fds[#fds + 1] = fd
  end
  return fds
end

return watch_also
