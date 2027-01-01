--- For tests: stands between a server of files and its clients as the host of a page does, and limits each connection
--- ([`./internal/cosmic/ninep_parts.tl`]).

local Net = require("cosmic.net")
local ninep_parts = require("internal.cosmic.ninep_parts")
local Poll = require("cosmic.poll")

--- Passes on all that `from` reads.
local function pumps(from: Net.Conn, to: Net.Conn)
  while true do
    local data = from:read()
    if not (data is string) or to:write(data) == nil then break end
  end
  local _, _ = to:close()
end

local class Limiter
  address: Net.Address
  listener: Net.Listener
  accepts: Poll.Task

  function close(self)
    self.accepts:cancel()
    assert(self.listener:close())
  end

  function __close(self)
    self:close()
  end
end

local record ninep_limiter
end

--- Listens for clients of the server at `whole`, in tasks of [`Poll.run`], and limits each connection by `limits` in turn.
function ninep_limiter.start(whole: Net.Address, limits: {{string}}): Limiter
  local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local accepts = Poll.spawn(function()
    while true do
      local near = listener:accept()
      if near == nil then return end
      local far = assert(Net.connect(whole))
      for _, parts in ipairs(limits) do
        assert(far:write(ninep_parts.limit(parts)))
      end
      local _ = Poll.spawn(function() pumps(near, far) end)
      local _ = Poll.spawn(function() pumps(far, near) end)
    end
  end)
  return { address = listener.address, listener = listener, accepts = accepts }
end

return ninep_limiter
