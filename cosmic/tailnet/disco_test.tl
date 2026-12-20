--- [`cosmic.tailnet.disco`] against Tailscale's Go disco package
--- (disco/disco.go): each message as Go marshals and seals it, from fixed
--- keys and a fixed nonce, which a Go program outside the tree wrote
--- with golang.org/x/crypto/nacl/box.

local Cipher = require("cosmic.cipher")
local Codec = require("cosmic.codec")
local Disco = require("cosmic.tailnet.disco")
local Key = require("cosmic.key")
local Test = require("cosmic.test")

Test.policy{ cpu_features = true }

local function unhex(hex: string): string
  return (assert(Codec.unhex(hex)))
end

--- `n` bytes counting up from `start`: the keys, nonce and ids the Go
--- generator used.
local function seq(n: integer, start: integer): string
  local bytes: mut {string} = {}
  for i = 0, n - 1 do
    bytes[#bytes + 1] = string.char((start + i) % 256)
  end
  return table.concat(bytes)
end

local SENDER <const> = assert(Key.secret("x25519", seq(32, 0x10)))
local RECEIVER <const> = assert(Key.secret("x25519", seq(32, 0x40)))
local NODE_PUBLIC <const> = unhex("23b7bb8c91ae008711fb12846780bcdf1e065f821bdfec49f57e7c7dcd4c4823")
local NONCE <const> = seq(24, 0xa0)
local TX <const> = seq(12, 1)

local GO_PING <const> = unhex("5453f09f92acd89e3bad79437dbed9f843418304f460ff05c7fe81fe4a9577a804cb9367ff66a0a1a2a3a4a5a6a7a8a9" ..
    "aaabacadaeafb0b1b2b3b4b5b6b7aef91d75908b29e50a2f2cbc0f473198e70157d11111b7011b8c31b1fc9fdd5c60d9" ..
    "a15e8ca7ed382d05905da7100ddf2b6c3cfde24e1258cdbc77be0f1d")
local GO_PING_NOKEY <const> = unhex("5453f09f92acd89e3bad79437dbed9f843418304f460ff05c7fe81fe4a9577a804cb9367ff66a0a1a2a3a4a5a6a7a8a9" ..
    "aaabacadaeafb0b1b2b3b4b5b6b7da560701c7ee4b35f148da25aa6a0a2de70157d11111b7011b8c31b1fc9f")
local GO_PING_PADDED <const> = unhex("5453f09f92acd89e3bad79437dbed9f843418304f460ff05c7fe81fe4a9577a804cb9367ff66a0a1a2a3a4a5a6a7a8a9" ..
    "aaabacadaeafb0b1b2b3b4b5b6b7198a8502b8fc8caa6030088967e306d2e70157d11111b7011b8c31b1fc9fdd5c60d9" ..
    "a15e8ca7ed382d05905da7100ddf2b6c3cfde24e1258cdbc77be0f1d25912586a4")
local GO_PONG4 <const> = unhex("5453f09f92acd89e3bad79437dbed9f843418304f460ff05c7fe81fe4a9577a804cb9367ff66a0a1a2a3a4a5a6a7a8a9" ..
    "aaabacadaeafb0b1b2b3b4b5b6b7f6b8933d889885046b1959bdc0fd5519e40157d11111b7011b8c31b1fc9ffeebdb55" ..
    "30f08c20fcc3c07e37dd19c8b170")
local GO_PONG6 <const> = unhex("5453f09f92acd89e3bad79437dbed9f843418304f460ff05c7fe81fe4a9577a804cb9367ff66a0a1a2a3a4a5a6a7a8a9" ..
    "aaabacadaeafb0b1b2b3b4b5b6b76ad7281cb2891889a07021a84a403327e40157d11111b7011b8c31b1fc9fdeead6ed" ..
    "30f08c20fcc33f81f7dd1bce1262")
local GO_CMM <const> = unhex("5453f09f92acd89e3bad79437dbed9f843418304f460ff05c7fe81fe4a9577a804cb9367ff66a0a1a2a3a4a5a6a7a8a9" ..
    "aaabacadaeafb0b1b2b3b4b5b6b764e1ac34a23b372862bb173ca1d36e17e50156d31215b2071c8438bb086c38d8bf57" ..
    "9259ac21f17b3f81f7dd1bcf13d974ee2720acad")
local GO_CMM_EMPTY <const> = unhex("5453f09f92acd89e3bad79437dbed9f843418304f460ff05c7fe81fe4a9577a804cb9367ff66a0a1a2a3a4a5a6a7a8a9" ..
    "aaabacadaeafb0b1b2b3b4b5b6b7e1120953c3ddc2eb835dd8f794a3b858e501")

local function sealed(message: Disco.Message): string
  local key = assert(Cipher.box_key(SENDER, RECEIVER.public))
  return Disco.seal(key, SENDER.public.bytes, message, NONCE)
end

--- Each message sealed here is Go's packet byte for byte.
local function test_seal_is_gos()
  assert(sealed({ kind = "ping", tx_id = TX, node_key = NODE_PUBLIC }) == GO_PING)
  assert(sealed({ kind = "ping", tx_id = TX }) == GO_PING_NOKEY)
  assert(sealed({ kind = "ping", tx_id = TX, node_key = string.rep("\0", 32) }) == GO_PING_NOKEY)
  assert(sealed({ kind = "ping", tx_id = TX, node_key = NODE_PUBLIC, padding = 5 }) == GO_PING_PADDED)
  assert(sealed({ kind = "pong", tx_id = TX, source = "192.0.2.7:41641" }) == GO_PONG4)
  assert(sealed({ kind = "pong", tx_id = TX, source = "[2001:db8::1]:443" }) == GO_PONG6)
  assert(sealed({ kind = "call_me_maybe", endpoints = { "198.51.100.2:41641", "[2001:db8::2]:41642" } }) == GO_CMM)
  assert(sealed({ kind = "call_me_maybe", endpoints = {} }) == GO_CMM_EMPTY)
end

--- Go's packets open on the receiver's side, under the key it derives.
local function test_open_reads_gos()
  local key = assert(Cipher.box_key(RECEIVER, assert(Key.public("x25519", Disco.sender(GO_PING)))))
  assert(Disco.looks_like(GO_PING) and Disco.sender(GO_PING) == SENDER.public.bytes)
  local m = assert(Disco.open(key, GO_PING))
  assert(m.kind == "ping" and m.tx_id == TX and m.node_key == NODE_PUBLIC and m.padding == 0)
  m = assert(Disco.open(key, GO_PING_NOKEY))
  assert(m.kind == "ping" and m.node_key == nil and m.padding == 0)
  m = assert(Disco.open(key, GO_PING_PADDED))
  assert(m.node_key == NODE_PUBLIC and m.padding == 5)
  m = assert(Disco.open(key, GO_PONG4))
  assert(m.kind == "pong" and m.tx_id == TX and m.source == "192.0.2.7:41641")
  m = assert(Disco.open(key, GO_PONG6))
  assert(m.source == "[2001:db8::1]:443")
  m = assert(Disco.open(key, GO_CMM))
  local eps = assert(m.endpoints)
  assert(m.kind == "call_me_maybe" and #eps == 2 and eps[1] == "198.51.100.2:41641" and eps[2] == "[2001:db8::2]:41642")
  m = assert(Disco.open(key, GO_CMM_EMPTY))
  assert(#assert(m.endpoints) == 0)
end

--- A packet that is no disco message, one for another key, one cut
--- short and a type not read all fail; bytes past a message's fields are
--- read past.
local function test_open_refuses_what_is_not_its()
  local key = assert(Cipher.box_key(RECEIVER, SENDER.public))
  local other = assert(Cipher.box_key(RECEIVER, Key.generate("x25519").public))
  assert(not Disco.looks_like("TS\xf0\x9f\x92\xac" .. string.rep("x", 31)))
  assert(not Disco.looks_like("\1\0\0\0" .. string.rep("x", 60)))
  local m, why = Disco.open(other, GO_PING)
  assert(m == nil and why.message:find("does not open", 1, true) ~= nil)
  m, why = Disco.open(key, GO_PING:sub(1, 60))
  assert(m == nil and why!.message ~= "")
  m, why = Disco.open(key, GO_PING:sub(1, -2))
  assert(m == nil and why!.message ~= "")
  local relay = Disco.MAGIC .. SENDER.public.bytes .. NONCE ..
    Cipher.seal("xsalsa20-poly1305", key, NONCE, "\4\0" .. string.rep("\0", 72))
  m, why = Disco.open(key, relay)
  assert(m == nil and why!.message:find("0x04", 1, true) ~= nil)
  local later = assert(Disco.decode("\2\1" .. TX .. string.rep("\0", 10) .. "\xff\xff\1\2\3\4\0\9extra"))
  assert(later.kind == "pong" and later.source == "1.2.3.4:9")
  local odd = assert(Disco.decode("\3\0" .. string.rep("\0", 17)))
  assert(#assert(odd.endpoints) == 0)
  assert(Disco.decode("\1\0short") == nil)
  assert(Disco.decode("\2\0" .. TX) == nil)
  Test.raises(function()
    local _ = Disco.encode({ kind = "pong", tx_id = TX, source = "nowhere" })
  end, "ip:port")
  Test.raises(function() local _ = Disco.encode({ kind = "ping", tx_id = "short" }) end, "12 bytes")
end
