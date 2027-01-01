--- Internal: what a queue of [`cosmic.watch`] also waits for. A disk that another program serves tells of its changes on a
--- connection, and no queue of the system can hold one. [`./internal/cosmic/volume_calls.tl`] puts the connections here and
--- reads them in `watch_read`. A program that watches loads no volume for this.

local record watch_also
  --- The descriptors of those connections, by the queue's descriptor.
  fds: mut {integer: mut {integer}}
end

watch_also.fds = {}

return watch_also
