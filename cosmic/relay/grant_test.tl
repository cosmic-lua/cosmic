local Grant = require("cosmic.relay.grant")
local Test = require("cosmic.test")
local Ip = require("internal.cosmic.ip")
local Sandbox = require("cosmic.sandbox")
local Address = require("cosmic.relay.address")

local Wire = require("internal.cosmic.relay_wire")

--- The text of a target that parses, else a failed assert naming `text`.
local function canonical(text: string): string
  local target, why = Grant.parse(text)
  assert(target ~= nil, text .. ": " .. tostring(why))
  return target.text
end

local function refused(text: string): string
  local target, why = Grant.parse(text)
  assert(target == nil, text .. " should be refused")
  assert(tostring(why) ~= "", text)
  return tostring(why)
end

local function test_canonical_forms()
  assert(canonical("API.Example.com.:443") == "api.example.com:443")
  assert(canonical("example.com:*") == "example.com:*")
  assert(canonical("*:443") == "*:443")
  assert(canonical("1.2.3.4:80") == "1.2.3.4:80")
  assert(canonical("[0:0:0:0:0:0:0:1]:80") == "[::1]:80")
  assert(canonical("[2001:DB8:0:0:1:0:0:1]:80") == "[2001:db8::1:0:0:1]:80")
  assert(canonical("[::ffff:1.2.3.4]:80") == "[::ffff:102:304]:80")
end

local function test_kinds()
  local name = assert(Grant.parse("example.com:443"))
  assert(name.kind == "name" and name.bytes == nil and name.port == 443)
  local any = assert(Grant.parse("*:*"))
  assert(any.kind == "any" and any.port == 0)
  local v6 = assert(Grant.parse("[::1]:*"))
  assert(v6.kind == "ipv6" and #assert(v6.bytes) == 16 and v6.port == 0)
  local v4 = assert(Grant.parse("10.0.0.1:1"))
  assert(v4.kind == "ipv4" and #assert(v4.bytes) == 4)
end

local function test_refuses_what_the_relay_cannot_use()
  assert(refused("*.example.com:443"):find("pattern", 1, true))
  refused("bad_name:443")
  refused("-bad.example:443")
  refused(".:443")
  refused("a..b:443")
  refused("example.:443:443")
  refused("1.2.3:443")
  refused("0177.0.0.1:443")
  refused("2130706433:443")
  refused("0x7f.1:443")
  refused("1.2.3.256:443")
  refused("1.2.3.04:443")
  refused("host name:443")
  refused("host\0:443")
  refused("host\n:443")
  refused(string.rep("a", 64) .. ".example:443")
  refused(string.rep("a.", 127) .. "a:443")
  refused("::1:80")
  refused("[1.2.3.4]:80")
  refused("[:]:80")
  refused("[example.com]:80")
  -- A bracket outside an IPv6 host is said as one, not as a bad name.
  for _, text in ipairs({ "a[b]:80", "a]:80", "[a:80" }) do
    assert(refused(text):find("brackets hold an IPv6 address and nothing else", 1, true), text)
  end
  refused("example.com:0")
  refused("example.com:65536")
  refused("example.com:080")
  refused("example.com")
  refused(":443")
end

--- A port, target or tailnet target that is no text is refused, not
--- raised on: a policy read from JSON may hold a number there. A checked
--- run refuses it at the declared parameter first, so the test skips
--- there.
local function test_a_port_or_target_that_is_no_text_is_refused()
  if Test.mode().types_checked then
    Test.skip("a checked run refuses a value that is no string at the declared parameter first")
  end
  local unread = assert(load("local f, v = ...; return f(v)"))
  for _, value in ipairs({ 443, true }) do
    local port, port_why = unread(Grant.port, value)
    assert(port == nil and tostring(port_why) == "a port is text", tostring(port_why))
    local target, target_why = unread(Grant.parse, value)
    assert(target == nil and tostring(target_why) == "a target is text", tostring(target_why))
    assert(unread(Grant.tailnet, value) == false)
  end
end

local function test_policy_refuses_at_the_connect_pointer()
  local verdict = Sandbox.check({ grants = { { connect = "example.com:443" }, { connect = "*.example.com:443" } } })
  local ok, why = verdict.ok, verdict.why
  assert(not ok)
  assert(why:find("$.grants[1].connect", 1, true), why)
  verdict = Sandbox.check({ grants = { { connect = "example.com:443" }, { connect = "Example.COM.:*" }, { connect = "[::1]:80" }, { connect = "*:*" } } })
  ok, why = verdict.ok, verdict.why
  assert(ok, why)
end

local function test_every_accepted_name_is_a_request_host()
  for _, host in ipairs({ "example.com", "a-b.example", "EXAMPLE.com.", "x1.y2", "93.184.216.34" }) do
    local target = assert(Grant.parse(host .. ":443"))
    local head = Wire.connect_reader():feed(("CONNECT %s:443 HTTP/1.1\r\n\r\n"):format(host))
    assert(head.status == "done" and head.host == target.host, host)
    local socks = Wire.socks_request_reader():feed((assert(Wire.socks_client_request(host, 443))))
    assert(socks.status == "done" and socks.host == target.host, host)
  end
end

local function test_consumers_read_one_canonical_meaning()
  local long, short = assert(Grant.parse("[0:0:0:0:0:0:0:1]:80")), assert(Grant.parse("[::1]:80"))
  assert(table.concat(assert(long.bytes), ".") == table.concat(assert(short.bytes), "."), "one literal, however it is spelt")
  assert(assert(Grant.parse("Example.COM.:443")).bytes == nil, "a name is no literal")
  -- Targets the request readers always refuse are no grant at all.
  for _, target in ipairs({ "bad_name:443", "-bad.example:443", ".:443", "*.example.com:443" }) do
    local read, _ = Grant.parse(target)
    assert(read == nil, target)
  end
  assert(Address.granted("::1", 80, { "[0:0:0:0:0:0:0:1]:80" }))
  assert(not Address.granted("::1", 81, { "[::1]:80" }))
  assert(not Address.granted("1.2.3.4", 80, { "*:80", "example.com:80" }))
end

local function test_ipv6_hosts_round_trip_through_both_readers()
  local target = assert(Grant.parse("[2001:DB8:0:0:0:0:0:1]:443"))
  local socks = Wire.socks_request_reader():feed((assert(Wire.socks_client_request("2001:db8::1", 443))))
  assert(socks.status == "done" and socks.kind == "ipv6" and socks.host == target.host, socks.host)
  local head = Wire.connect_reader():feed("CONNECT [2001:db8::1]:443 HTTP/1.1\r\n\r\n")
  assert(head.status == "done" and head.host == target.host)
  assert(Address.granted("2001:db8::1", 443, { "[2001:DB8:0:0:0:0:0:1]:*" }))
end

local function test_unmapped_reduces_only_an_ipv4_mapped_address()
  local function unmapped(text: string): string
    local bytes = Ip.unmapped(assert(Ip.address(text)))
    if #bytes == 4 then return table.concat(bytes, ".") end
    return Ip.ipv6_text(bytes)
  end
  assert(unmapped("::ffff:192.0.2.7") == "192.0.2.7")
  assert(unmapped("::FFFF:c000:0207") == "192.0.2.7")
  assert(unmapped("192.0.2.7") == "192.0.2.7")
  -- The IPv4-compatible form, and a mapped prefix with any other bit set, are IPv6 addresses.
  assert(unmapped("::192.0.2.7") == "::c000:207")
  assert(unmapped("1::ffff:192.0.2.7") == "1::ffff:c000:207")
  assert(unmapped("::1:ffff:192.0.2.7") == "::1:ffff:c000:207")
  assert(unmapped("::fffe:192.0.2.7") == "::fffe:c000:207")
end
