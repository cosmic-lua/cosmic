--- Which destination addresses the sandbox's network relay
--- may connect to: the pure half of its address checks.
--- A granted name is resolved once; [`relay_address.permitted`] classifies
--- every address the name resolves to and keeps the allowed ones in
--- order, so a name that resolves to both allowed and forbidden addresses
--- is connected to at an allowed one, never a forbidden one.
---
--- An address is refused unless a literal grant names exactly it: a
--- `connect` target whose host is that numeric address and whose port is
--- the one asked for, or "*". The grant's grammar is [`cosmic.relay.grant`]'s, which
--- [`cosmic.sandbox`] validates `connect` by: an IPv6 host is in brackets
--- (`[::1]:80`) and any spelling of it opens the one address, and a name
--- or a "*" host opens no address. The classes refused:
---
--- - loopback (127/8, ::1) and unspecified (0.0.0.0/8, ::);
--- - link-local (169.254/16, fe80::/10);
--- - multicast (224/4, ff00::/8), broadcast (255.255.255.255) and the
---   rest of the reserved 240/4;
--- - private (10/8, 172.16/12, 192.168/16, fc00::/7, and the deprecated
---   site-local fec0::/10);
--- - carrier-grade NAT (100.64/10);
--- - cloud metadata services: 169.254.169.254, 168.63.129.16 (Azure's
---   wireserver), fd00:ec2::254 and 100.100.100.200, named though a range
---   may hold each, so the refusal says what it is;
--- - documentation and benchmarking ranges (192.0.2/24, 198.51.100/24,
---   203.0.113/24, 198.18/15, 2001:db8::/32, 3fff::/20, 2001:2::/48). Nothing
---   legitimate listens there, and some networks route them to something
---   internal (198.18/15 is a common fake-IP range of local proxies), so a
---   name that resolves to one is refused rather than trusted;
--- - IETF protocol assignments and other special ranges nothing public
---   listens on: 192.0.0.0/24 (Oracle's metadata 192.0.0.192 and the NAT64
---   discovery addresses), the deprecated 6to4 relay anycast 192.88.99/24,
---   100::/64 (discard), 5f00::/16 (SRv6 segment ids) and 2001::/23, which
---   holds the ORCHID ranges 2001:10::/28 and 2001:20::/28;
--- - the host's own addresses, which the caller lists
---   ([`relay_address.own_addresses`]);
--- - every IPv6 address outside 2000::/3, the global unicast range.
---
--- An IPv6 address that carries an IPv4 one is refused outright, each form
--- with a reason of its own, never decoded: IPv4-mapped ::ffff:0:0/96, the
--- well-known NAT64 prefix 64:ff9b::/96, IPv4-compatible ::/96, the SIIT
--- form 0:0:0:0:ffff:0::/96, 6to4 (2002::/16), Teredo (2001::/32), and the
--- local-use NAT64 prefix 64:ff9b:1::/48 (RFC 8215), which an operator may
--- carve at any RFC 6052 length -- a /96 gateway sends
--- 64:ff9b:1:808:0:0:a9fe:a9fe to 169.254.169.254 -- so no one decoding
--- is right. A literal grant of the carrier opens only the carrier's own
--- spelling; a grant of the IPv4 address it carries does not.
---
--- Addresses are in the strict grammar [`cosmic.net`]'s numeric hosts take:
--- IPv4 as four decimal octets
--- with no leading zeros, IPv6 in hex groups of one to four digits with at
--- most one "::" and an IPv4 tail, no zone. Anything else is refused as
--- not numeric: a resolved address is untrusted bytes from DNS.
--- @tree
--- @computes

local Failure = require("cosmic.failure")
local Grant = require("cosmic.relay.grant")
local Ip = require("cosmic.net.ip")

local record relay_address
  --- One address a name resolved to, as [`Net.resolve`] returns it.
  record Answer
    --- The numeric address text.
    address: string
    --- Its family, kept with it and not consulted: the address's
    --- own text decides how it is read.
    family: string
  end
end

--- One refused prefix.
local record Deny
  --- The prefix as "address/bits", the address numeric (IPv4 or IPv6).
  cidr: string
  --- The class it is refused as, which names its reason in a refusal.
  class: string
end

--- What each class is called in a refusal.
local PHRASES <const>: {string: string} = {
  loopback = "a loopback address",
  unspecified = "an unspecified address",
  ["link-local"] = "a link-local address",
  multicast = "a multicast address",
  broadcast = "the broadcast address",
  reserved = "a reserved address",
  private = "a private address",
  cgnat = "a carrier-grade NAT address",
  metadata = "a metadata address",
  documentation = "a documentation address",
  benchmark = "a benchmarking address",
  own = "one of this host's own addresses",
  special = "a special-purpose address",
  discard = "a discard-only address",
  mapped = "an IPv4-mapped address, which cosmic does not decode",
  nat64 = "a NAT64 address, which cosmic does not decode",
  nonglobal = "an IPv6 address outside 2000::/3, the global unicast range",
  compatible = "an IPv4-compatible address, which cosmic does not decode",
  translated = "an IPv4-translated (SIIT) address, which cosmic does not decode",
  ["6to4"] = "a 6to4 address, which carries an IPv4 address cosmic does not decode",
  teredo = "a Teredo address, which carries IPv4 addresses cosmic does not decode",
  nat64local = "a local-use NAT64 address, whose prefix length, and so the IPv4 address it " ..
    "carries, cosmic cannot know",
}

--- The bytes of the numeric address `address`, most significant first: 4
--- for an IPv4 one, 16 for an IPv6 one. Nil for anything else, which
--- never raises.
function relay_address.parse(address: string): {integer}?
  return Ip.address(address)
end

local function same(a: {integer}, b: {integer}): boolean
  if #a ~= #b then return false end
  for i = 1, #a do
    if a[i] ~= b[i] then return false end
  end
  return true
end

--- Every refused prefix, in the order a refusal names its class: the
--- first to hold an address wins, which makes `::` and `::1` unspecified
--- and loopback rather than IPv4-compatible, and a metadata address the
--- metadata one rather than its range's.
local DENY <const>: {Deny} = {
  { cidr = "169.254.169.254/32", class = "metadata" },
  { cidr = "100.100.100.200/32", class = "metadata" },
  { cidr = "168.63.129.16/32", class = "metadata" },
  { cidr = "fd00:ec2::254/128", class = "metadata" },
  { cidr = "0.0.0.0/8", class = "unspecified" },
  { cidr = "192.0.0.0/24", class = "special" },
  { cidr = "192.88.99.0/24", class = "special" },
  { cidr = "10.0.0.0/8", class = "private" },
  { cidr = "100.64.0.0/10", class = "cgnat" },
  { cidr = "127.0.0.0/8", class = "loopback" },
  { cidr = "169.254.0.0/16", class = "link-local" },
  { cidr = "172.16.0.0/12", class = "private" },
  { cidr = "192.168.0.0/16", class = "private" },
  { cidr = "192.0.2.0/24", class = "documentation" },
  { cidr = "198.18.0.0/15", class = "benchmark" },
  { cidr = "198.51.100.0/24", class = "documentation" },
  { cidr = "203.0.113.0/24", class = "documentation" },
  { cidr = "224.0.0.0/4", class = "multicast" },
  { cidr = "255.255.255.255/32", class = "broadcast" },
  { cidr = "240.0.0.0/4", class = "reserved" },
  { cidr = "::/128", class = "unspecified" },
  { cidr = "::1/128", class = "loopback" },
  { cidr = "::/96", class = "compatible" },
  { cidr = "::ffff:0:0/96", class = "mapped" },
  { cidr = "0:0:0:0:ffff:0::/96", class = "translated" },
  { cidr = "64:ff9b::/96", class = "nat64" },
  { cidr = "64:ff9b:1::/48", class = "nat64local" },
  { cidr = "fe80::/10", class = "link-local" },
  { cidr = "fec0::/10", class = "private" },
  { cidr = "fc00::/7", class = "private" },
  { cidr = "ff00::/8", class = "multicast" },
  { cidr = "100::/64", class = "discard" },
  { cidr = "5f00::/16", class = "special" },
  { cidr = "2002::/16", class = "6to4" },
  { cidr = "2001::/32", class = "teredo" },
  { cidr = "2001:db8::/32", class = "documentation" },
  { cidr = "3fff::/20", class = "documentation" },
  { cidr = "2001:2::/48", class = "benchmark" },
  -- 2001::/23, past the Teredo and benchmarking prefixes named above.
  { cidr = "2001::/23", class = "special" },
}

local record Prefix
  prefix: Ip.Prefix
  class: string
end

local PREFIXES <const>: {Prefix} = (function(): {Prefix}
  local out: mut {Prefix} = {}
  for _, entry in ipairs(DENY) do
    local prefix = Ip.prefix(entry.cidr, { strict = true })
    if prefix == nil or not entry.cidr:find("/", 1, true) then
      error("relay: the refused prefix " .. entry.cidr .. " is not address/bits with no bits set past the prefix")
    end
    out[#out + 1] = { prefix = prefix, class = entry.class }
  end
  return out
end)()

--- Every refused prefix. [`refused`] also refuses the host's own
--- addresses, and IPv6 outside 2000::/3, which these do not cover.
function relay_address.prefixes(): {Ip.Prefix}
  local out: mut {Ip.Prefix} = {}
  for i, entry in ipairs(PREFIXES) do
    out[i] = entry.prefix
  end
  return out
end

--- The class an address is refused as, or nil. `own` holds the host's
--- addresses as bytes.
local function classify(b: {integer}, own: {{integer}}): string?
  local bytes = string.char(table.unpack(b))
  for _, prefix in ipairs(PREFIXES) do
    if prefix.class == "metadata" and Ip.contains(prefix.prefix, bytes) then return "metadata" end
  end
  for _, o in ipairs(own) do
    if same(b, o) then return "own" end
  end
  for _, prefix in ipairs(PREFIXES) do
    if prefix.class ~= "metadata" and Ip.contains(prefix.prefix, bytes) then return prefix.class end
  end
  if #b == 16 and (b[1] & 0xe0) ~= 0x20 then return "nonglobal" end
  return nil
end

--- Whether `address`, numeric text, is a metadata or an unspecified
--- address, IPv4-mapped or not: one no name of a proxy resolves to but by
--- mistake or by malice, so the relay takes it for its upstream proxy's
--- only where it is given as an address. False for text that is no address.
---
---     print(relay_address.never_a_proxy("169.254.169.254")) -- true
---     print(relay_address.never_a_proxy("127.0.0.1")) -- false
---
--- Returns whether it is of either class.
function relay_address.never_a_proxy(address: string): boolean
  local bytes = relay_address.parse(address)
  if bytes == nil then return false end
  local class = classify(Ip.unmapped(bytes), {})
  return class == "metadata" or class == "unspecified"
end

--- The classes of the addresses of this machine and of its link, and those
--- with the private networks it is on.
local HERE <const>: {string: boolean} = { loopback = true, unspecified = true, ["link-local"] = true }
local LOCAL <const>: {string: boolean} = { loopback = true, unspecified = true, ["link-local"] = true, private = true }

--- Whether a prefix of one of `classes` holds `address`, numeric text,
--- with a zone or not.
local function is_of(address: string, classes: {string: boolean}): boolean
  local parsed = relay_address.parse((address:gsub("%%.*$", "")))
  if parsed == nil then return false end
  local bytes = string.char(table.unpack(Ip.unmapped(parsed)))
  for _, prefix in ipairs(PREFIXES) do
    if classes[prefix.class] == true and Ip.contains(prefix.prefix, bytes) then return true end
  end
  return false
end

--- Whether `address`, numeric text, is this machine's or its link's, which
--- no network beyond has: a loopback, unspecified or link-local address, in
--- any form [`relay_address.is_local`] takes. False for text that is no
--- address.
---
---     print(relay_address.is_here("169.254.1.1")) -- true
---     print(relay_address.is_here("192.168.1.1")) -- false
function relay_address.is_here(address: string): boolean
  return is_of(address, HERE)
end

--- Whether `address`, numeric text, is this machine's or of the networks
--- it is on: a loopback, unspecified, link-local or private address,
--- IPv4-mapped or not, with a zone (`fe80::1%eth0`) or not. A metadata
--- address in one of those ranges is of it. A tailnet's (carrier-grade NAT)
--- is not. False for text that is no address.
---
---     print(relay_address.is_local("192.168.1.1")) -- true
---     print(relay_address.is_local("100.64.0.1")) -- false
function relay_address.is_local(address: string): boolean
  return is_of(address, LOCAL)
end

--- Whether a `connect` target in `grants` names exactly `bytes` for
--- `port`: its host is that numeric address (an IPv6 one in brackets)
--- and its port the one asked for or "*". A grant of a name opens no address.
local function granted(bytes: {integer}, port: integer, grants: {string}): boolean
  for _, grant in ipairs(grants) do
    local parsed, _ = Grant.parse(grant)
    local parsed_bytes = parsed and parsed.bytes
    if parsed ~= nil and parsed_bytes ~= nil and same(parsed_bytes, bytes) and
        (parsed.port == 0 or parsed.port == port) then
      return true
    end
  end
  return false
end

--- Whether a `connect` target in `grants` literally names `address` for
--- `port`, by the grammar this module's header gives: the relay asks it of
--- a request that carries an IP address, which no grant of a name or of "*"
--- opens. Text that is no numeric address is not granted. `grants` is the
--- policy's `connect` targets (`host:port`).
function relay_address.granted(address: string, port: integer, grants: {string}): boolean
  local bytes = relay_address.parse(address)
  return bytes ~= nil and granted(bytes, port, grants)
end

--- The host's own addresses `own`, numeric text, as the bytes [`check`] and
--- [`permitted`] take, which they would otherwise read again for every address.
--- An IPv4-mapped entry is reduced to the IPv4 address it carries, so an
--- own address is refused however a resolved address spells it. Raises for
--- an entry that is no numeric address: a list of the host's own addresses
--- is the caller's, never untrusted: the relay's starter lists them.
function relay_address.own_addresses(own: {string}): {{integer}}
  local out: mut {{integer}} = {}
  for _, text in ipairs(own) do
    local bytes = relay_address.parse(text)
    if bytes == nil then error("own address \"" .. tostring(text) .. "\" is not numeric", 2) end
    out[#out + 1] = Ip.unmapped(bytes)
  end
  return out
end

--- The most bytes of an address a refusal repeats.
local SHOWN <const> = 64

--- What `address`, numeric text, is where it is of a class refused here,
--- as "a loopback address", and "" where it is a public one: the classes
--- alone, no grant asked. Text that is no address is "no numeric address".
---
---     print(relay_address.refused("10.0.0.1", {})) -- a private address
---
--- `own` is the host's own addresses, from [`own_addresses`].
function relay_address.refused(address: string, own: {{integer}}): string
  local bytes = relay_address.parse(address)
  if bytes == nil then return "not a numeric address" end
  local class = classify(bytes, own)
  if class == nil then return "" end
  local phrase = PHRASES[class]
  if phrase == nil then error("relay: no phrase names the class " .. class) end
  return phrase
end

--- Whether the relay may connect to the numeric `address` on `port`.
--- Returns `true` when allowed, and nil and a reason when
--- refused, one that names the class and the remedy, a literal grant:
--- "169.254.169.254 is a metadata address: grant it literally with
--- --connect 169.254.169.254:80". Text that is no numeric address is
--- refused too, shown cut to 64 bytes with its control and non-ASCII bytes
--- as "?". `grants` is the policy's `connect` targets (`host:port`). `own`
--- is the host's own addresses, from [`own_addresses`].
function relay_address.check(address: string, port: integer, grants: {string},
                             own: {{integer}}): (true) | (nil, Failure)
  local bytes = relay_address.parse(address)
  if bytes == nil then
    local shown = tostring(address):sub(1, SHOWN):gsub("[%c\128-\255]", "?")
    if #tostring(address) > SHOWN then shown = shown .. "..." end
    return nil, Failure.new("\"" .. shown .. "\" is not a numeric address")
  end
  if granted(bytes, port, grants) then return true end
  local phrase = relay_address.refused(address, own)
  if phrase ~= "" then
    return nil, Failure.new(address .. " is " .. phrase .. ": grant it literally with --connect " ..
        Ip.authority(address, port))
  end
  return true
end

--- Every one of `answers` the relay may connect to on `port`, in the order
--- received: the candidates it races, and never an
--- address outside them. Nil and every address's reason when none is
--- allowed, so the refusal says why each was; an empty list is refused
--- with its own reason. `answers` is every address resolved for a name, in the
--- order received. `grants` is the policy's `connect` targets (`host:port`). `own`
--- is the host's own addresses, from [`own_addresses`].
function relay_address.permitted(answers: {relay_address.Answer}, port: integer,
                                 grants: {string}, own: {{integer}}): ({relay_address.Answer}) | (nil, Failure)
  if #answers == 0 then return nil, Failure.new("the name has no addresses") end
  local why: mut {string} = {}
  local allowed: mut {relay_address.Answer} = {}
  for _, answer in ipairs(answers) do
    local ok, reason = relay_address.check(answer.address, port, grants, own)
    if ok then
      allowed[#allowed + 1] = answer
    else
      why[#why + 1] = reason.message
    end
  end
  if #allowed > 0 then return allowed end
  return nil, Failure.new("no address of the name is allowed: " .. table.concat(why, "; "))
end

return relay_address
