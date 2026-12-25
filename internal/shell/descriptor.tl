--- Descriptors that do not block, read and written by a task that waits while the others run.

local Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")

local record Descriptor
end

--- The next bytes of `fd`, or false at its end. Where `pause` is given, it looks again after each wait of that many
--- nanoseconds.
function Descriptor.read(fd: integer, pause?: integer): (string | false) | (nil, Failure)
  while true do
    local data, why, errno = sys.read(fd, 65536)
    if data == "" then return false end
    if data ~= nil then return data end
    if errno ~= sys.EAGAIN and errno ~= sys.EINTR then return nil, Failure.of_errno(errno, why) end
    local ok, late = Poll.readable(fd, pause)
    if ok == nil and (pause == nil or late.kind ~= "timeout") then return nil, late end
  end
end

--- Writes `text`. Where `sent` is given, it is told of each place that the writing came to.
function Descriptor.write(fd: integer, text: string, sent?: function(integer)): (true) | (nil, Failure)
  local at = 1
  while at <= #text do
    local count, why, errno = sys.write(fd, text, at)
    if count ~= nil then
      at = at + count
      if sent ~= nil then sent(at) end
    elseif errno ~= sys.EAGAIN and errno ~= sys.EINTR then
      return nil, Failure.of_errno(errno, why)
    else
      local ok, late = Poll.writable(fd)
      if ok == nil then return nil, late end
    end
  end
  return true
end

return Descriptor
