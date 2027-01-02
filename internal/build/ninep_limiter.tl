--- For tests: stands between a server of files and its clients as the host of a page does, and limits each connection
--- ([`./internal/cosmic/ninep_parts.tl`]).

local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
local ninep_parts = require("internal.cosmic.ninep_parts")
local Poll = require("cosmic.poll")

--- Passes on all that `from` reads, but while `waits` says so.
local function pumps(from: Net.Conn, to: Net.Conn, waits: function(): boolean)
  while true do
    local data = from:read()
    while waits() do
      if Clock.sleep(Clock.ms(1)) == nil then break end
    end
    if not (data is string) or to:write(data) == nil then break end
  end
  local _, _ = to:close()
end

local record Gate
  --- Whether what the clients ask stays here for now.
  mut shut: boolean
end

local class Limiter
  address: Net.Address
  listener: Net.Listener
  accepts: Poll.Task
  gate: Gate

  function close(self)
    self.accepts:cancel()
    assert(self.listener:close())
  end

  function __close(self)
    self:close()
  end
end

local record ninep_limiter
  type Limiter = Limiter
end

--- Listens for clients of the server at `whole`, in tasks of [`Poll.run`], and limits each connection by `limits` in turn.
function ninep_limiter.start(whole: Net.Address, limits: {{string}}): Limiter
  local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local gate: Gate = { shut = false }
  local accepts = Poll.spawn(function()
    while true do
      local near = listener:accept()
      if near == nil then return end
      local far = assert(Net.connect(whole))
      for _, parts in ipairs(limits) do
        assert(far:write(ninep_parts.limit(parts)))
      end
      local _ = Poll.spawn(function() pumps(near, far, function(): boolean return gate.shut end) end)
      local _ = Poll.spawn(function() pumps(far, near, function(): boolean return false end) end)
    end
  end)
  return { address = listener.address, listener = listener, accepts = accepts, gate = gate }
end

return ninep_limiter
