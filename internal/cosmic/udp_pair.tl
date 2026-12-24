--- The UDP sockets of a program that speaks with peers of both families: one on every IPv4 address and one on every IPv6
--- address, at the same port where it is free. A peer is named by its canonical `ip:port` ([`UdpPair.key`]), what a
--- datagram is sent to and what one that came is said to be from. A tailnet's socket ([`cosmic.tailnet.magicsock`]) and a
--- plain WireGuard tunnel's hold one each.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Ip = require("internal.cosmic.ip")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")

--- The UDP socket of a family, and its port.
local record Udp
  --- The socket.
  socket: Net.Datagram
  --- "ipv4" or "ipv6".
  family: string
  --- The port it is bound at.
  port: integer
end

--- How many entries each memo below holds before it is emptied. A
--- datagram from a new source adds one to `key_memo`, so a flood of
--- sources costs a bounded table and parsing again, for every socket of
--- the process, never a wrong key.
local MEMO_MOST <const> = 4096

--- Each datagram in names its source by host and port, and each one out
--- its target by key: the memos keep each parse and text, so a datagram
--- of a known path makes neither. `key_memo` holds [`UdpPair.key`]'s answers,
--- false for a host that is no address.
local key_memo: mut {string: mut {integer: string | false}} = {}
local key_memo_count = 0

--- What [`split_of`] reads of a key: its host, canonical, and port.
local record Split
  host: string
  port: integer
  --- Whether `host` is IPv6.
  v6: boolean
  --- Where a datagram to it goes from a socket of its own family.
  address: Net.Address
  --- Where one goes from an IPv6 socket, for an IPv4 host: mapped.
  mut mapped?: Net.Address
end
--- [`split_of`]'s answers, false for text that is no endpoint.
local splits: mut {string: Split | false} = {}
local splits_count = 0

--- What `text`, an endpoint, holds; nil where it is no endpoint.
local function split_of(text: string): Split?
  local known = splits[text]
  if known == nil then
    if splits_count >= MEMO_MOST then
      splits, splits_count = {}, 0
    end
    local bytes, port = Ip.endpoint(text)
    if bytes == nil then
      known = false
    else
      local host = Ip.text(bytes)
      known = { host = host, port = port!, v6 = host:find(":", 1, true) ~= nil, address = Net.udp(host, port!) }
    end
    splits[text] = known
    splits_count = splits_count + 1
  end
  return if known == false then nil else known end
end

local record UdpPair
  type Udp = Udp
end

--- The canonical `ip:port` of a host and port: IPv4 (an IPv4-mapped
--- address too) dotted, IPv6 in RFC 5952 form in brackets.
function UdpPair.key(host: string, port: integer): string?
  local ports = key_memo[host]
  if ports ~= nil then
    local known = ports[port]
    if known is string then return known end
    if known == false then return nil end
  end
  if key_memo_count >= MEMO_MOST then
    key_memo, key_memo_count = {}, 0
  end
  local bytes = Ip.address(host)
  local key: string | false = if bytes == nil then false else Ip.endpoint_text(bytes, port) end
  local into: mut {integer: string | false} = key_memo[host] or {}
  key_memo[host] = into
  into[port] = key
  key_memo_count = key_memo_count + 1
  return if key is string then key else nil end
end

--- The host and port of `text`, `ip:port` or `[ip]:port`, canonical;
--- nil where it is neither.
function UdpPair.split(text: string): (string, integer) | (nil)
  local known = split_of(text)
  if known == nil then return nil end
  return known.host, known.port
end

--- Binds the sockets at `port`, 0 for one the system picks: one on every IPv4 address and one on every IPv6 address, or
--- one at the numeric `host` alone. An IPv6 socket whose port is taken gets another. Nil and
--- the last failure where none binds.
function UdpPair.bind(port: integer, host?: string): ({Udp}) | (nil, Failure)
  local udp: mut {Udp} = {}
  local last: Failure? = nil
  local function bind(at_host: string, at: integer, family: string): boolean
    -- Beside an IPv4 socket, one that took IPv4 too could not have its port.
    local socket, why = Net.datagram(Net.udp(at_host, at), { timeout_ns = 0, ipv6_only = #udp > 0 })
    if socket == nil then
      last = why
      return false
    end
    local made: Udp = { socket = socket, family = family, port = socket.address.port! }
    udp[#udp + 1] = made
    return true
  end
  if host ~= nil then
    local _ = bind(host, port, if host:find(":", 1, true) then "ipv6" else "ipv4" end)
  else
    local v4 = bind("0.0.0.0", port, "ipv4")
    -- One IPv4 socket at another port beats none: an IPv6 one takes
    -- IPv4 only where the system leaves it dual-stack.
    if not v4 and port ~= 0 then v4 = bind("0.0.0.0", 0, "ipv4") end
    local at = if v4 then udp[1]!.port else port end
    if not bind("::", at, "ipv6") and at ~= 0 then local _ = bind("::", 0, "ipv6") end
  end
  if #udp == 0 then return nil, last! end
  return udp
end

--- Sends `data` to `key` from the socket of its family: whether one took it.
function UdpPair.send(udp: {Udp}, key: string, data: string): boolean
  local target = split_of(key)
  if target == nil then return false end
  local v6 = target.v6
  for _, u in ipairs(udp) do
    local to: Net.Address? = nil
    if u.family == (if v6 then "ipv6" else "ipv4" end) then
      to = target.address
    elseif u.family == "ipv6" and not v6 and #udp == 1 then
      to = target.mapped
      if to == nil then
        to = Net.udp("::ffff:" .. target.host, target.port)
        target.mapped = to
      end
    end
    if to ~= nil then
      local ok, _ = u.socket:send(data, to)
      return ok == true
    end
  end
  return false
end

--- Gives `take` each datagram `u` receives and the key it came from, in a task of [`Poll.run`], until the task is
--- cancelled, or a receive fails once `open` says false.
function UdpPair.read(u: Udp, open: function(): boolean, take: function(data: string, key: string))
  -- One packet table, filled by each receive: only its strings and port leave this loop.
  local into: Net.Packet? = nil
  while true do
    local packet, why = u.socket:receive(Poll.MOST_NS, into)
    if packet == nil then
      if why.kind == "cancelled" or not open() then return end
      if why.kind ~= "timeout" then
        local slept, _ = Clock.sleep(Clock.ms(100))
        if not slept then return end
      end
    else
      into = packet
      local address = packet.address
      local host, port = address.host, address.port
      local key = if host ~= nil and port ~= nil then UdpPair.key(host, port) else nil end
      if key ~= nil then take(packet.data, key) end
    end
  end
end

return UdpPair
