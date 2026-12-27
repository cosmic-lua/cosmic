--- The config files of [`test.interop.wireguard`] are what [`cosmic.wireguard`] reads, and name each other's keys.
local Codec = require("cosmic.codec")
local Interop = require("test.interop.wireguard")
local Key = require("cosmic.key")
local Wireguard = require("cosmic.wireguard")

--- The pair of the secret key of 32 bytes `letter`.
local function pair(letter: string): Interop.Pair
  local secret = assert(Key.secret("x25519", letter:rep(32)))
  return { secret = Codec.base64(letter:rep(32)), public = Codec.base64(secret.public.bytes) }
end

local function test_the_tunnels_files_name_the_interface_and_its_address()
  local keys: Interop.Keys = { own = pair("a"), dialer = pair("b"), listener = pair("c"), preshared = Codec.base64(("d"):rep(32)) }
  for six, addresses in pairs({ [true] = "10.77.0.2 fd77::2", [false] = "10.77.0.2" }) do
    local files = Interop.files(keys, six)
    local dialer = assert(Wireguard.decode(files.dialer))
    assert(table.concat(dialer.addresses, " ") == addresses, table.concat(dialer.addresses, " "))
    assert(dialer.peers[1]!.endpoint == "127.0.0.1:51877")
    local listener = assert(Wireguard.decode(files.listener))
    assert(table.concat(listener.addresses, " ") == "10.77.0.3" and listener.listen_port == 51878)
    for _, text in ipairs({ files.dialer, files.listener }) do
      assert(text:find("PublicKey = " .. keys.own.public, 1, true) ~= nil, text)
    end
    -- The interface's own file: a peer of each tunnel's key.
    local own = assert(Wireguard.decode((files.own:gsub("ListenPort", "Address = 10.77.0.1/24\nListenPort"))))
    assert(#own.peers == 2 and own.listen_port == 51877)
    assert(files.own:find("PublicKey = " .. keys.dialer.public .. "\nPresharedKey = " .. keys.preshared, 1, true) ~= nil, files.own)
  end
end
