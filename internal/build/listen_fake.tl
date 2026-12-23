--- The fake of cosmic/tailscale_owner_test.tl, run as a [`cosmic.fake`] main: a listener some other user started. It
--- listens on a port of 127.0.0.1 and at the unix socket its first argument names, prints the port, then takes one
--- connection at each, in that order, and prints how many bytes the caller sent before it hung up.

local Fs = require("cosmic.fs")
local Net = require("cosmic.net")

--- Each listener's one connection, until the caller hangs up.
return function(argv: {string}): integer
  local tcp <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local unix <close> = assert(Net.listen(Net.unix(argv[1]!)))
  assert(Fs.put(Fs.stdout, tostring(tcp.address.port) .. "\n"))
  for _, listener in ipairs({ tcp, unix }) do
    local conn <close> = assert(listener:accept())
    local sent = 0
    while true do
      local data = conn:read()
      if data == nil or data == false then break end
      sent = sent + #data
    end
    assert(Fs.put(Fs.stdout, "sent " .. tostring(sent) .. "\n"))
  end
  return 0
end
