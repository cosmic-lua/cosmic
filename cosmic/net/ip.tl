--- @public
--- Parses numeric IP addresses and prefixes for all of cosmic. Every module that takes an address as text (the relay
--- and its grants, the web framework's Host and proxy checks, URLs, DNS records, mDNS, the LSP's `--listen`, and a
--- sandbox policy's `loopback` list) uses this module so one spelling means one address everywhere.
---
--- The grammar is strict. An IPv4 address is four decimal octets from 0 to 255 with no leading zeros (`010.0.0.1` is
--- refused because `inet_aton` reads it as octal). An IPv6 address uses RFC 4291 text with no brackets or zone.
---
--- This module has no dependencies, so the build's policy rules can require it. [`Ip.prefix`] parses prefixes as byte
--- strings that [`Ip.mask`] and [`Ip.contains`] test addresses against, shared by WireGuard's AllowedIPs and a
--- tailnet node's packet filter.
---
---     local Ip = require("cosmic.net.ip")
---     assert(Ip.loopback4("127.0.0.1") and not Ip.loopback4("127.0.0.01"))
---     assert(#Ip.address("::ffff:192.0.2.7")! == 16)
--- @computes

local record Ip
  --- An IP prefix consisting of a 4- or 16-byte address string (the format [`cosmic.netstack.packet`] uses) and a bit
  --- length. Every bit past `bits` is zero.
  record Prefix
    --- The address's bytes, masked.
    bytes: string
    --- How many leading bits count.
    bits: integer
  end

  --- Options for [`Ip.prefix`].
  record PrefixOptions
    --- When true, refuses a prefix with bits set past its length (`10.0.0.1/8`), matching Go's netip and
    --- wgengine/filter. When false or nil, zeros those bits.
    strict?: boolean
  end
end

--- The longest text of an IPv6 address, "ffff:ffff:ffff:ffff:ffff:ffff:255.255.255.255".
local MAX_ADDRESS <const> = 45

--- Returns the four IPv4 octets of `text` (decimal, no leading zeros), or nil.
local function parse4(text: string): {integer}?
  local a, b, c, d = text:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if a == nil or b == nil or c == nil or d == nil then return nil end
  local out: mut {integer} = {}
  for _, part in ipairs({ a, b, c, d }) do
    if #part > 3 or (#part > 1 and part:sub(1, 1) == "0") then return nil end
    local n = math.tointeger(tonumber(part))
    if n == nil or n > 255 then return nil end
    out[#out + 1] = n
  end
  return out
end

--- Returns the colon-separated 16-bit groups of `list` as numbers. When `tail4` is true, an IPv4 address may appear
--- as the last part and counts as two groups. Returns nil on an empty part, a group over four digits, or non-hex
--- input.
local function groups(list: string, tail4: boolean): {integer}?
  local parts: mut {string} = {}
  local out: mut {integer} = {}
  if list == "" then return out end
  for part in (list .. ":"):gmatch("([^:]*):") do
    parts[#parts + 1] = part
  end
  for i, part in ipairs(parts) do
    if part:find(".", 1, true) then
      local v4: {integer}? = nil
      if tail4 and i == #parts then v4 = parse4(part) end
      if v4 == nil then return nil end
      local o1, o2, o3, o4 = v4[1], v4[2], v4[3], v4[4]
      if o1 == nil or o2 == nil or o3 == nil or o4 == nil then return nil end
      out[#out + 1] = o1 * 256 + o2
      out[#out + 1] = o3 * 256 + o4
    else
      if #part < 1 or #part > 4 or part:find("%X") ~= nil then return nil end
      local group = tonumber(part, 16)
      if group == nil then return nil end
      out[#out + 1] = group
    end
  end
  return out
end

--- Returns the 16 bytes of the IPv6 address `text`, or nil.
local function parse6(text: string): {integer}?
  if text:find("[^%x:%.]") or text:find(":::", 1, true) then return nil end
  local start = text:find("::", 1, true)
  local head, tail, elided: string, string, boolean
  if start then
    if text:find("::", start + 1, true) then return nil end
    head, tail, elided = text:sub(1, start - 1), text:sub(start + 2), true
  else
    head, tail, elided = text, "", false
  end
  -- Without "::", the address is one list whose last part may be an IPv4 tail. With "::", only the tail's last part
  -- may be an IPv4 tail.
  local first = groups(head, not elided)
  local second = groups(tail, true)
  if first == nil or second == nil then return nil end
  local all: mut {integer} = {}
  for _, g in ipairs(first) do
    all[#all + 1] = g
  end
  local gap = 8 - #first - #second
  if elided then
    if gap < 1 then return nil end
    for _ = 1, gap do
      all[#all + 1] = 0
    end
  elseif gap ~= 0 then
    return nil
  end
  for _, g in ipairs(second) do
    all[#all + 1] = g
  end
  local out: mut {integer} = {}
  for _, g in ipairs(all) do
    out[#out + 1] = g >> 8
    out[#out + 1] = g & 0xff
  end
  return out
end

--- Returns the bytes of the numeric address `text`, most significant first: 4 bytes for IPv4 (four decimal octets, no
--- leading zeros) or 16 bytes for IPv6 (hex groups of one to four digits, at most one "::", optional IPv4 tail, no
--- brackets or zone). Returns nil for anything else, including non-strings.
function Ip.address(text: string): {integer}?
  if type(text) ~= "string" or text == "" or #text > MAX_ADDRESS then
    return nil
  end
  if text:find(":", 1, true) then return parse6(text) end
  return parse4(text)
end

--- Returns the four octets of the IPv4 address `text`, or nil if `text` is not an IPv4 address.
function Ip.ipv4(text: string): {integer}?
  local bytes = Ip.address(text)
  return if bytes ~= nil and #bytes == 4 then bytes else nil end
end

--- Returns the sixteen bytes of the IPv6 address `text` (without brackets or a zone), or nil if `text` is not an IPv6
--- address.
function Ip.ipv6(text: string): {integer}?
  local bytes = Ip.address(text)
  return if bytes ~= nil and #bytes == 16 then bytes else nil end
end

--- Returns the four IPv4 bytes from an IPv4-mapped IPv6 address (::ffff:0:0/96), or `bytes` itself for any other
--- address.
---
---     local bytes = assert(Ip.address("::ffff:192.0.2.7"))
---     print(table.concat(Ip.unmapped(bytes), ".")) -- 192.0.2.7
function Ip.unmapped(bytes: {integer}): {integer}
  if #bytes ~= 16 or bytes[11] ~= 0xff or bytes[12] ~= 0xff then return bytes end
  for i = 1, 10 do
    if bytes[i] ~= 0 then return bytes end
  end
  return { bytes[13], bytes[14], bytes[15], bytes[16] }
end

--- Formats the 16 `bytes` of an IPv6 address in RFC 5952 form, without brackets: lower-case hex groups with no
--- leading zeros, and the longest run of two or more zero groups (the first on a tie) as "::".
function Ip.ipv6_text(bytes: {integer}): string
  local all: mut {integer} = {}
  for i = 1, 16, 2 do
    local high, low = bytes[i], bytes[i + 1]
    if high == nil or low == nil then
      error("ip: ipv6_text takes the sixteen bytes of an address, not " .. tostring(#bytes), 2)
    end
    all[#all + 1] = (high << 8) | low
  end
  local best_at, best_len, at = 0, 1, 1
  while at <= 8 do
    if all[at] == 0 then
      local stop = at
      while stop < 8 and all[stop + 1] == 0 do stop = stop + 1 end
      if stop - at + 1 > best_len then best_at, best_len = at, stop - at + 1 end
      at = stop + 1
    else
      at = at + 1
    end
  end
  local parts: mut {string} = {}
  local i = 1
  while i <= 8 do
    if i == best_at then
      if best_len == 8 then return "::" end
      parts[#parts + 1] = ""
      if i == 1 or i + best_len > 8 then parts[#parts + 1] = "" end
      i = i + best_len
    else
      local group = assert(all[i], "all holds the eight groups")
      parts[#parts + 1] = ("%x"):format(group)
      i = i + 1
    end
  end
  return table.concat(parts, ":")
end

--- Formats a 4- or 16-byte address in `bytes`: dotted decimal for IPv4 or IPv4-mapped IPv6 addresses, and RFC 5952
--- form for other IPv6 addresses. Raises on any other length.
---
---     assert(Ip.text(assert(Ip.address("::ffff:192.0.2.7"))) == "192.0.2.7")
function Ip.text(bytes: {integer}): string
  local four = Ip.unmapped(bytes)
  if #four == 4 then return table.concat(four, ".") end
  if #four ~= 16 then
    error("ip: text requires 4 or 16 bytes, not " .. tostring(#bytes), 2)
  end
  return Ip.ipv6_text(four)
end

--- Parses an endpoint `text` as `ip:port` (or `[ip]:port` for IPv6) with a port from 0 to 65535. Returns the address
--- bytes ([`Ip.address`]) and port, or nil if `text` is invalid.
---
---     local bytes, port = Ip.endpoint("[::1]:41641")
---     assert(#bytes! == 16 and port == 41641)
function Ip.endpoint(text: string): ({integer}, integer) | (nil)
  local host, port_text = text:match("^%[([^%]]+)%]:(%d+)$")
  if host == nil then host, port_text = text:match("^([^:]+):(%d+)$") end
  if host == nil or port_text == nil or #port_text > 5 then return nil end
  local port = math.tointeger(tonumber(port_text))
  local bytes = Ip.address(host)
  if port == nil or port > 65535 or bytes == nil then return nil end
  return bytes, port
end

--- Formats a 4- or 16-byte address `bytes` and `port` as canonical endpoint text using [`Ip.text`]: `ip:port` for
--- IPv4 (including IPv4-mapped IPv6) and `[ip]:port` for IPv6.
---
---     assert(Ip.endpoint_text(assert(Ip.address("::FFFF:192.0.2.7")), 9) == "192.0.2.7:9")
function Ip.endpoint_text(bytes: {integer}, port: integer): string
  return Ip.authority(Ip.text(bytes), port)
end

--- Formats `host` and `port` as a URL authority (`host:port`), wrapping an unbracketed IPv6 host in brackets. Returns
--- only the host when `port` is nil.
---
---     assert(Ip.authority("::1", 80) == "[::1]:80" and Ip.authority("a.test") == "a.test")
function Ip.authority(host: string, port?: integer): string
  local named = if host:find(":", 1, true) ~= nil then "[" .. host .. "]" else host end
  return if port ~= nil then named .. ":" .. tostring(port) else named end
end

--- Converts an IPv4-mapped IPv6 address (`::ffff:192.0.2.7`, as a listener on `::` reports an IPv4 peer) to its IPv4
--- text. Returns any other `host` unchanged.
function Ip.unmap_text(host: string): string
  local bytes = Ip.ipv6(host)
  if bytes == nil then return host end
  local four = Ip.unmapped(bytes)
  return if #four == 4 then table.concat(four, ".") else host end
end

--- Returns true if `host` is a number or ends in one without being a full IP address. Forms like `127.1`,
--- `2130706433`, and `0x7f000001` resolve to 127.0.0.1 on the system but look like host names to the rules here.
---
---     assert(Ip.partial("127.1") and not Ip.partial("127.0.0.1"))
function Ip.partial(host: string): boolean
  -- The last label is a decimal or hex number; most names do not end in one.
  return host:find("[%xxX]%.?$") ~= nil and (host:find("^%d+%.?$") ~= nil or host:find("%.%d+%.?$") ~= nil or
    host:find("^0[xX]%x*%.?$") ~= nil or host:find("%.0[xX]%x*%.?$") ~= nil) and
    host:find(":", 1, true) == nil and Ip.address(host) == nil
end

--- Returns true if `host` is a 127/8 address in strict IPv4 form (`127.0.0.1`). Returns false for names
--- (`localhost`), shortened or octal spellings, IPv6 addresses, and addresses with a port.
function Ip.loopback4(host: string): boolean
  local octets = Ip.ipv4(host)
  return octets ~= nil and octets[1] == 127
end

--- Returns true if `host` is an unspecified address (`0.0.0.0`, `::`, `::ffff:0.0.0.0`) in any spelling
--- [`Ip.address`] accepts. Connecting to one reaches the loopback, so rules that block local hosts check this
--- alongside [`Url.loopback`].
function Ip.unspecified(host: string): boolean
  local bytes = Ip.address(host)
  if bytes == nil then return false end
  for _, byte in ipairs(Ip.unmapped(bytes)) do
    if byte ~= 0 then return false end
  end
  return true
end

--- Returns true if `host` is a loopback address in any spelling [`Ip.address`] accepts: 127/8, ::1 (including
--- `0:0:0:0:0:0:0:1`), or 127/8 mapped into IPv6 (`::ffff:127.0.0.1`, `::ffff:7f00:1`). Returns false for host names
--- (`localhost`).
function Ip.loopback(host: string): boolean
  local spelled = Ip.address(host)
  if spelled == nil then return false end
  local bytes = Ip.unmapped(spelled)
  if #bytes == 4 then return bytes[1] == 127 end
  for i = 1, 15 do
    if bytes[i] ~= 0 then return false end
  end
  return bytes[16] == 1
end

--- Returns the address string `bytes` with every bit past the first `bits` zeroed.
---
---     assert(Ip.mask("\10\1\2\3", 8) == "\10\0\0\0")
function Ip.mask(bytes: string, bits: integer): string
  local whole = bits // 8
  if whole >= #bytes then return bytes end
  local rest = bits % 8
  local out = bytes:sub(1, whole)
  if rest > 0 then
    out = out .. string.char(bytes:byte(whole + 1)! & (0xff << (8 - rest)) & 0xff)
    whole = whole + 1
  end
  return out .. string.rep("\0", #bytes - whole)
end

--- Parses an IP prefix from `text`: a numeric address and length (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`), or a bare
--- address for a full-length prefix. Zeros bits past the length, or returns nil when `opts.strict` is true and any
--- are set. Returns nil if `text` is invalid.
---
---     local p = assert(Ip.prefix("10.1.2.3/8"))
---     assert(p.bits == 8 and Ip.contains(p, "\10\9\9\9"))
---     assert(Ip.prefix("10.1.2.3/8", { strict = true }) == nil)
function Ip.prefix(text: string, opts?: Ip.PrefixOptions): Ip.Prefix?
  local host, length = text:match("^([^/]+)/(%d+)$")
  if host == nil then host = text end
  local parsed = Ip.address(host)
  if parsed == nil then return nil end
  local bytes = string.char(table.unpack(parsed))
  local bits = #bytes * 8
  if length ~= nil then
    -- No leading zero (`/08`), as Go's netip reads a length.
    if #length > 3 or (#length > 1 and length:sub(1, 1) == "0") then return nil end
    bits = math.tointeger(tonumber(length))!
    if bits > #bytes * 8 then return nil end
  end
  local masked = Ip.mask(bytes, bits)
  if masked ~= bytes and opts ~= nil and opts.strict == true then return nil end
  return { bytes = masked, bits = bits }
end

--- Returns true if `prefix` contains `address` (as 4 or 16 bytes).
function Ip.contains(prefix: Ip.Prefix, address: string): boolean
  return #address == #prefix.bytes and Ip.mask(address, prefix.bits) == prefix.bytes
end

--- Address ranges Tailscale assigns to tailnet machines.
local TAILSCALE_V4 <const> = assert(Ip.prefix("100.64.0.0/10"))
local TAILSCALE_V6 <const> = assert(Ip.prefix("fd7a:115c:a1e0::/48"))

--- Returns true if `address` (as 4 or 16 bytes) is in Tailscale's tailnet address ranges.
function Ip.tailscale(address: string): boolean
  return Ip.contains(TAILSCALE_V4, address) or Ip.contains(TAILSCALE_V6, address)
end

return Ip
