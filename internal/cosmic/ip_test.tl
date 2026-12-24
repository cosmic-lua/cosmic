local Test = require("cosmic.test")
local Ip = require("internal.cosmic.ip")

--- 127/8 in its one spelling is loopback; a name, ::1, a port or another
--- spelling of the same number is not.
local function test_only_the_dotted_decimal_spelling_of_127_8_is_loopback()
  for _, host in ipairs({ "127.0.0.1", "127.255.255.255", "127.1.20.3" }) do
    assert(Ip.loopback4(host), host)
  end
  for _, host in ipairs({ "localhost", "::1", "127.0.0.01", "127.0.0.256", "127.1", "0177.0.0.1", "128.0.0.1",
      "127.0.0.1:8080", "127.0.0.1.example", "*", "", "127.0.0.0001",
      "127.0.0.1 ", " 127.0.0.1", "127.0.0.1\n", "127.0.0.99999999999999999999" }) do
    assert(not Ip.loopback4(host), host)
  end
end

--- An IPv4 address is four decimal octets of 0 to 255, none with a leading
--- zero: `010.0.0.1` is refused, as `inet_aton` would read it as octal,
--- and so is every shortened, hex or padded spelling.
local function test_ipv4_refuses_leading_zeros_and_other_spellings()
  local octets = assert(Ip.ipv4("192.0.2.7"))
  assert(table.concat(octets, ",") == "192,0,2,7")
  assert(table.concat(assert(Ip.ipv4("0.0.0.0")), ".") == "0.0.0.0")
  for _, text in ipairs({ "010.0.0.1", "10.0.0.01", "00.0.0.0", "1.2.3.004", "0x7f.0.0.1", "256.0.0.1",
      "1.2.3", "1.2.3.4.5", "1.2.3.4 ", "+1.2.3.4", "-1.2.3.4", "1..2.3", "", "::1", "1.2.3.4/32" }) do
    assert(Ip.ipv4(text) == nil, text)
    assert(Ip.address(text) == nil or text == "::1", text)
  end
end

--- An IPv6 address takes RFC 4291's text: `::` once at most, groups of one
--- to four hex digits, an IPv4 tail held to the strict IPv4 grammar.
local function test_ipv6_reads_rfc_4291_text()
  assert(#assert(Ip.ipv6("::1")) == 16)
  assert(#assert(Ip.ipv6("2001:db8::7")) == 16)
  assert(#assert(Ip.ipv6("::ffff:192.0.2.7")) == 16)
  assert(Ip.ipv6_text(assert(Ip.ipv6("2001:0db8:0:0:0:0:0:7"))) == "2001:db8::7")
  for _, text in ipairs({ "::ffff:192.0.2.07", "1:::2", "1::2::3", "12345::", "fe80::1%eth0", "[::1]",
      "1:2:3:4:5:6:7:8:9", "g::1", "127.0.0.1", "" }) do
    assert(Ip.ipv6(text) == nil, text)
  end
end

--- An IPv4-mapped IPv6 address comes back as its IPv4 address, in either
--- spelling of its tail; any other text comes back as it is.
local function test_unmap_text_writes_a_mapped_address_as_ipv4()
  assert(Ip.unmap_text("::ffff:192.0.2.7") == "192.0.2.7")
  assert(Ip.unmap_text("::FFFF:7f00:1") == "127.0.0.1")
  for _, text in ipairs({ "::1", "2001:db8::7", "192.0.2.7", "example.com", "::ffff:192.0.2.07" }) do
    assert(Ip.unmap_text(text) == text, text)
  end
end

local function test_unspecified_reads_every_spelling_of_the_zero_address()
  for _, host in ipairs({ "0.0.0.0", "::", "0:0:0:0:0:0:0:0", "::ffff:0.0.0.0", "::ffff:0:0" }) do
    assert(Ip.unspecified(host), host)
  end
  for _, host in ipairs({ "0.0.0.1", "127.0.0.1", "::1", "0", "[::]", "", "zero.example" }) do
    assert(not Ip.unspecified(host), host)
  end
end

--- Loopback is 127/8, ::1 or 127/8 mapped into IPv6, in any spelling the
--- strict grammar reads, and never a name.
local function test_loopback_reads_every_spelling_of_the_loopback()
  for _, host in ipairs({ "127.0.0.1", "127.9.9.9", "::1", "0:0:0:0:0:0:0:1", "::0:1", "::ffff:127.0.0.1",
      "::ffff:7f00:1" }) do
    assert(Ip.loopback(host), host)
  end
  for _, host in ipairs({ "localhost", "::", "::2", "1::1", "::ffff:10.0.0.1", "127.0.0.01", "::ffff:127.0.0.01",
      "[::1]", "" }) do
    assert(not Ip.loopback(host), host)
  end
end

--- A prefix's bits past its length are zeroed, or refused where strict;
--- a mask and a containment test read the bytes alone.
local function test_prefix_mask_and_contains()
  local p = assert(Ip.prefix("100.64.1.255/10"))
  assert(p.bits == 10 and p.bytes == "\100\64\0\0")
  assert(Ip.prefix("100.64.1.255/10", { strict = true }) == nil)
  assert(assert(Ip.prefix("100.64.0.0/10", { strict = true })).bytes == "\100\64\0\0")
  assert(assert(Ip.prefix("10.0.0.1")).bits == 32 and assert(Ip.prefix("::1")).bits == 128)
  for _, text in ipairs({ "10.0.0.0/33", "::/129", "10.0.0.0/", "example.com/8", "10.0.0.0/0008", "10.0.0.0/08", "/8" }) do
    assert(Ip.prefix(text) == nil, text)
  end
  assert(Ip.mask("\10\1\2\3", 0) == "\0\0\0\0" and Ip.mask("\10\1\2\3", 32) == "\10\1\2\3")
  assert(Ip.mask("\10\255\2\3", 12) == "\10\240\0\0")
  assert(Ip.contains(assert(Ip.prefix("10.0.0.0/8")), "\10\255\0\1"))
  assert(not Ip.contains(assert(Ip.prefix("10.0.0.0/8")), "\11\0\0\1"))
  assert(not Ip.contains(assert(Ip.prefix("::/0")), "\10\0\0\1"))
end

local function test_an_authority_brackets_an_ipv6_host()
  for host, named in pairs({ ["a.test"] = "a.test", ["192.0.2.7"] = "192.0.2.7", ["::1"] = "[::1]" }) do
    assert(Ip.authority(host) == named, Ip.authority(host))
    assert(Ip.authority(host, 80) == named .. ":80", Ip.authority(host, 80))
  end
end

local function test_endpoint_reads_and_writes_canonical_text()
  local cases: {{string}} = {
    { "192.0.2.7:41641", "192.0.2.7:41641" },
    { "[::ffff:192.0.2.7]:9", "192.0.2.7:9" },
    { "[2001:DB8:0:0:0:0:0:1]:0", "[2001:db8::1]:0" },
    { "[::1]:65535", "[::1]:65535" },
  }
  for _, case in ipairs(cases) do
    local bytes, port = Ip.endpoint(case[1]!)
    assert(bytes ~= nil, case[1])
    assert(Ip.endpoint_text(bytes, port) == case[2], Ip.endpoint_text(bytes, port))
  end
  for _, bad in ipairs({ "192.0.2.7", "::1:9", "[::1]", "192.0.2.7:65536", "192.0.2.7:000000009", "[192.0.2.7:9",
      "host:9", "1.2.3.4:-1", "" }) do
    assert(Ip.endpoint(bad) == nil, bad)
  end
  assert(Ip.text({ 192, 0, 2, 7 }) == "192.0.2.7")
  assert(Ip.text(assert(Ip.address("fe80::1"))) == "fe80::1")
  assert(Test.raises(function() local _ = Ip.text({ 1, 2, 3 }) end, "4 or 16 bytes"))
end

local function test_a_number_that_is_no_address_in_full_is_partial()
  for _, host in ipairs({ "127.1", "2130706433", "0x7f000001", "0X7F000001", "127.0.0.0x1", "0177.0.0.1", "127.0.0.1.",
      "0", "0x", "256.0.0.1", "example.1" }) do
    assert(Ip.partial(host), host)
  end
  for _, host in ipairs({ "127.0.0.1", "::1", "::ffff:127.0.0.1", "localhost", "3com.com", "example.0xyz", "a1", "x", "" }) do
    assert(not Ip.partial(host), host)
  end
end
