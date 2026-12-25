--- Worked examples for [`cosmic.wireguard`], shown by `cosmic docs` under
--- the symbol each one demonstrates and run by `cosmic test` like any
--- other test -- see doc/design.md's `examples` table.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Key = require("cosmic.key")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")
local Wireguard = require("cosmic.wireguard")

Test.policy{ loopback = { "127.0.0.1" } }

local record Example end

--- A config is what `wg-quick` takes, less the lines that act on the
--- machine. A refusal names the line, and never shows a key.
function Example.decode()
  local text = [[
[Interface]
PrivateKey = AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=
Address = 10.0.0.2/24
DNS = 10.0.0.1, home.example

[Peer]
PublicKey = AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI=
AllowedIPs = 0.0.0.0/0
Endpoint = vpn.example.com:51820
]]
  local config = assert(Wireguard.decode(text))
  print(config.addresses[1], config.dns[1], config.peers[1]!.endpoint)
  assert(config.addresses[1] == "10.0.0.2" and config.search[1] == "home.example")

  local none, why = Wireguard.decode(text .. "PostUp = echo up\n")
  print(none, why)
  assert(none == nil and why.line == 10)
end

--- Two tunnels in one process, each the other's peer: one listens at its
--- address in the tunnel, and the other dials it.
function Example.start()
  local home, laptop = Key.generate("x25519"), Key.generate("x25519")
  local function config(own: Key.Secret, address: string, peer: Key.Secret, reach: string): Wireguard.Config
    return (assert(Wireguard.decode("[Interface]\nPrivateKey = " .. Codec.base64(own.secret) .. "\nAddress = " ..
        address .. "\n[Peer]\nPublicKey = " .. Codec.base64(peer.public.bytes) .. "\n" .. reach)))
  end
  Poll.run(function()
    -- On the loopback alone; without `host`, a tunnel takes datagrams at every address.
    local server <close> = assert(Wireguard.start(config(home, "10.0.0.1", laptop, "AllowedIPs = 10.0.0.2/32\n"),
      { host = "127.0.0.1" }))
    local listener = assert(server:listen(7))
    local _ = Poll.spawn(function()
      local conn <close> = assert(listener:accept())
      assert(conn:write("hello from " .. listener.address.host!))
    end)

    local endpoint = "Endpoint = 127.0.0.1:" .. tostring(server:port()!) .. "\n"
    local tunnel <close> = assert(Wireguard.start(config(laptop, "10.0.0.2", home, "AllowedIPs = 10.0.0.0/24\n" .. endpoint),
      { host = "127.0.0.1" }))
    local conn <close> = assert(tunnel:dial("10.0.0.1", 7, { timeout_ns = Clock.seconds(10) }))
    local got, why = conn:read()
    print(got, why)
    assert(got is string and got:find("^hello from ") ~= nil)
    assert(tunnel:status()[1]!.last_handshake_ns ~= nil)
  end)
end

return Example
