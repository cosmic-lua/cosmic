--- @public
--- The one reader of numeric IP addresses that cosmic has: every module
--- that takes an address as text (the relay and its grants, the web
--- framework's Host and proxy checks, URLs, DNS records, mDNS, the LSP's
--- `--listen`, a sandbox policy's `loopback` list) reads it here, so one
--- spelling means one address everywhere. The grammar is the strict one:
--- an IPv4 address is four decimal octets from 0 to 255, none with a
--- leading zero (`010.0.0.1` is refused, as an `inet_aton` would read it
--- as octal); an IPv6 address is RFC 4291's text, with no brackets or zone.
--- It requires nothing, so the build's policy rules can require it.
--- Prefixes are read here too ([`Ip.prefix`]), as byte strings that
--- [`Ip.mask`] and [`Ip.contains`] test addresses against: WireGuard's
--- AllowedIPs and a tailnet node's packet filter share them.
---
---     local Ip = require("cosmic.net.ip")
---     assert(Ip.loopback4("127.0.0.1") and not Ip.loopback4("127.0.0.01"))
---     assert(#Ip.address("::ffff:192.0.2.7")! == 16)
--- @computes

local record Ip
  --- An IP prefix: an address's bytes (4 or 16, a byte string as
  --- [`cosmic.netstack.packet`] holds addresses), every bit past `bits`
  --- zero, and its length in bits.
  record Prefix
    --- The address's bytes, masked.
    bytes: string
    --- How many leading bits count.
    bits: integer
  end

  --- How [`Ip.prefix`] reads.
  record PrefixOptions
    --- Refuse a prefix with bits set past its length (`10.0.0.1/8`), as
    --- Go's netip and wgengine/filter do; zero them where false or nil.
    strict?: boolean
  end
end

--- The longest text of an IPv6 address, "ffff:ffff:ffff:ffff:ffff:ffff:255.255.255.255".
local MAX_ADDRESS <const> = 45

--- The IPv4 octets of `text` (four decimal numbers, none with a leading
--- zero), or nil.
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

--- The 16-bit groups of `list`, colon-separated, as numbers, with an
--- IPv4 tail (when `tail4`, and only as the last part) as its two. Nil
--- for an empty part, one of more than four digits or that is no hex.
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

--- The 16 bytes of the IPv6 address `text`, or nil.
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
  -- Without "::" the address is one list whose last group may be the
  -- IPv4 tail; with it the head has none, and the tail's last group may.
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

--- The bytes of the numeric address `text`, most significant first: 4 for
--- an IPv4 address (four decimal octets, none with a leading zero), 16 for
--- an IPv6 one (hex groups of one to four digits, at most one "::", an
--- IPv4 tail, no brackets or zone). Nil for anything else, a non-string too.
function Ip.address(text: string): {integer}?
  if type(text) ~= "string" or text == "" or #text > MAX_ADDRESS then
    return nil
  end
  if text:find(":", 1, true) then return parse6(text) end
  return parse4(text)
end

--- The four octets of the IPv4 address `text`, or nil where it is not one.
function Ip.ipv4(text: string): {integer}?
  local bytes = Ip.address(text)
  return if bytes ~= nil and #bytes == 4 then bytes else nil end
end

--- The sixteen bytes of the IPv6 address `text`, without brackets or a
--- zone, or nil where it is not one.
function Ip.ipv6(text: string): {integer}?
  local bytes = Ip.address(text)
  return if bytes ~= nil and #bytes == 16 then bytes else nil end
end

--- The four bytes of the IPv4 address an IPv4-mapped IPv6 address
--- (::ffff:0:0/96) carries, or the table `bytes` itself for any other address.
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

--- The 16 `bytes` of an IPv6 address in RFC 5952's form: lower-case hex
--- groups without leading zeros, the longest run of two or more zero groups
--- (the first, on a tie) as "::". Returns the address text, without
--- brackets.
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

--- The text of an address of 4 or 16 `bytes`: an IPv4 address, or one
--- mapped into IPv6, dotted; any other IPv6 one in RFC 5952's form.
--- Raises on another count.
---
---     assert(Ip.text(assert(Ip.address("::ffff:192.0.2.7"))) == "192.0.2.7")
function Ip.text(bytes: {integer}): string
  local four = Ip.unmapped(bytes)
  if #four == 4 then return table.concat(four, ".") end
  if #four ~= 16 then
    error("ip: text takes the 4 or 16 bytes of an address, not " .. tostring(#bytes), 2)
  end
  return Ip.ipv6_text(four)
end

--- The bytes ([`Ip.address`]) and port of the endpoint `text`, `ip:port`
--- or `[ip]:port` for IPv6, port 0 to 65535; nil where it is neither.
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

--- The canonical text of the endpoint at the address of 4 or 16 `bytes`
--- and `port`: `ip:port` for IPv4 (an IPv4-mapped address too), `[ip]:port`
--- for IPv6, its address as [`Ip.text`] writes it.
---
---     assert(Ip.endpoint_text(assert(Ip.address("::FFFF:192.0.2.7")), 9) == "192.0.2.7:9")
function Ip.endpoint_text(bytes: {integer}, port: integer): string
  return Ip.authority(Ip.text(bytes), port)
end

--- `host` and `port` as a URL's authority names them, `host:port`: an
--- IPv6 host, given without brackets, goes in them. The host alone where
--- `port` is nil.
---
---     assert(Ip.authority("::1", 80) == "[::1]:80" and Ip.authority("a.test") == "a.test")
function Ip.authority(host: string, port?: integer): string
  local named = if host:find(":", 1, true) ~= nil then "[" .. host .. "]" else host end
  return if port ~= nil then named .. ":" .. tostring(port) else named end
end

--- `host` with an IPv4 address mapped into IPv6 (`::ffff:192.0.2.7`, as a
--- listener on `::` names an IPv4 peer) written as the IPv4 address;
--- any other text as it is.
function Ip.unmap_text(host: string): string
  local bytes = Ip.ipv6(host)
  if bytes == nil then return host end
  local four = Ip.unmapped(bytes)
  return if #four == 4 then table.concat(four, ".") else host end
end

--- Whether `host` is a number, or ends in one, and is no address in full:
--- `127.1`, `2130706433` and `0x7f000001` reach 127.0.0.1 by the system's
--- reading, and look like a name to every rule here.
---
---     assert(Ip.partial("127.1") and not Ip.partial("127.0.0.1"))
function Ip.partial(host: string): boolean
  -- Its last label a number, in either spelling; most names end in none.
  return host:find("[%xxX]%.?$") ~= nil and (host:find("^%d+%.?$") ~= nil or host:find("%.%d+%.?$") ~= nil or
    host:find("^0[xX]%x*%.?$") ~= nil or host:find("%.0[xX]%x*%.?$") ~= nil) and
    host:find(":", 1, true) == nil and Ip.address(host) == nil
end

--- Whether `host` is an address of 127/8 in the strict IPv4 spelling
--- (`127.0.0.1`). A name (`localhost`), a shortened or octal spelling, an
--- IPv6 address or a port is none.
function Ip.loopback4(host: string): boolean
  local octets = Ip.ipv4(host)
  return octets ~= nil and octets[1] == 127
end

--- Whether `host` is an unspecified address (`0.0.0.0`, `::`,
--- `::ffff:0.0.0.0`) in any spelling [`Ip.address`] reads: a connect to
--- one goes to the loopback, so a rule that keeps a host off this machine
--- asks this beside [`Url.loopback`].
function Ip.unspecified(host: string): boolean
  local bytes = Ip.address(host)
  if bytes == nil then return false end
  for _, byte in ipairs(Ip.unmapped(bytes)) do
    if byte ~= 0 then return false end
  end
  return true
end

--- Whether `host` is a loopback address in any spelling [`Ip.address`]
--- reads: 127/8, ::1 (`0:0:0:0:0:0:0:1` too), or 127/8 mapped into IPv6
--- (`::ffff:127.0.0.1`, `::ffff:7f00:1`). A name (`localhost`) is none.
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

--- `bytes`, an address's bytes, with every bit past the first `bits`
--- zeroed.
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

--- The prefix `text` names: a numeric address and a length
--- (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`), or an address alone for
--- the whole of it. Bits past the length are zeroed, or with
--- `opts.strict` refused. Nil where it is none.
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

--- Whether `prefix` holds the address `address` (its 4 or 16 bytes).
function Ip.contains(prefix: Ip.Prefix, address: string): boolean
  return #address == #prefix.bytes and Ip.mask(address, prefix.bits) == prefix.bytes
end

--- The ranges Tailscale gives the machines of a tailnet their addresses from.
local TAILSCALE_V4 <const> = assert(Ip.prefix("100.64.0.0/10"))
local TAILSCALE_V6 <const> = assert(Ip.prefix("fd7a:115c:a1e0::/48"))

--- Whether the address `address` (its 4 or 16 bytes) is in the ranges Tailscale gives a tailnet's machines.
function Ip.tailscale(address: string): boolean
  return Ip.contains(TAILSCALE_V4, address) or Ip.contains(TAILSCALE_V6, address)
end

return Ip
