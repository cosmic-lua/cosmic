--- AllowedIPs: the longest prefix routes, the last peer to set a prefix
--- holds it, a peer's prefixes go when it is removed, and prefix text is
--- read strictly.

local AllowedIps = require("cosmic.tailnet.wireguard.allowedips")
local Codec = require("cosmic.codec")
local Ip = require("internal.cosmic.ip")

local function prefix(text: string): AllowedIps.Prefix
  return (assert(Ip.prefix(text), text))
end

local function address(text: string): string
  return prefix(text).bytes
end

local function test_the_longest_prefix_routes()
  local t = AllowedIps.new()
  t:set("a", { prefix("100.64.0.0/10"), prefix("fd7a:115c:a1e0::/48") })
  t:set("b", { prefix("100.64.0.2/32") })
  t:set("c", { prefix("0.0.0.0/0"), prefix("::/0") })
  assert(t:lookup(address("100.64.0.2")) == "b")
  assert(t:lookup(address("100.64.0.3")) == "a")
  assert(t:lookup(address("100.127.255.255")) == "a")
  assert(t:lookup(address("100.128.0.0")) == "c")
  assert(t:lookup(address("fd7a:115c:a1e0::9")) == "a")
  assert(t:lookup(address("2001:db8::1")) == "c")
  t:remove("c")
  assert(t:lookup(address("100.128.0.0")) == nil)
  assert(t:lookup(address("2001:db8::1")) == nil)
end

local function test_a_closed_prefix_is_kept_from_a_wider_one()
  local t = AllowedIps.new({ prefix("10.0.0.0/8") })
  t:set("exit", { prefix("0.0.0.0/0") })
  t:set("b", { prefix("10.0.0.2/32") })
  assert(t:lookup(address("192.0.2.1")) == "exit")
  assert(t:lookup(address("10.0.0.1")) == nil)
  assert(t:lookup(address("10.0.0.2")) == "b")
  t:remove("b")
  assert(t:lookup(address("10.0.0.2")) == nil)
end

local function test_the_last_peer_to_set_a_prefix_holds_it()
  local t = AllowedIps.new()
  t:set("a", { prefix("10.0.0.0/8") })
  t:set("b", { prefix("10.0.0.0/8") })
  assert(t:lookup(address("10.1.2.3")) == "b")
  -- Taking back what "a" once held leaves "b"'s prefix alone.
  t:set("a", {})
  assert(t:lookup(address("10.1.2.3")) == "b")
  t:set("b", { prefix("10.1.0.0/16") })
  assert(t:lookup(address("10.1.2.3")) == "b")
  assert(t:lookup(address("10.2.0.0")) == nil)
end

local function test_host_bits_are_zeroed_and_bad_text_refused()
  assert(Codec.hex(prefix("100.64.1.255/10").bytes) == "64400000")
  assert(prefix("100.64.1.255/10").bits == 10)
  assert(prefix("10.0.0.1").bits == 32 and prefix("::1").bits == 128)
  assert(Codec.hex(prefix("fd7a:115c:a1e0:ab12::1/52").bytes) == "fd7a115ca1e0a0000000000000000000")
  assert(Ip.prefix("10.0.0.0/33") == nil)
  assert(Ip.prefix("::/129") == nil)
  assert(Ip.prefix("10.0.0.0/") == nil)
  assert(Ip.prefix("example.com/8") == nil)
  assert(Ip.prefix("10.0.0.0/0008") == nil)
  assert(Ip.contains(prefix("10.0.0.0/8"), address("10.255.0.1")))
  assert(not Ip.contains(prefix("10.0.0.0/8"), address("11.0.0.1")))
  assert(not Ip.contains(prefix("::/0"), address("10.0.0.1")))
end
