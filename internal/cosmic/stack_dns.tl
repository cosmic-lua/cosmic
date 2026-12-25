--- Looks up a name's addresses at name servers that a userspace stack ([`cosmic.netstack`]) reaches: the `DNS` servers of
--- a [`cosmic.wireguard`] tunnel. [`internal.cosmic.resolver`] asks over the machine's own sockets, which such a server
--- is not reached by.

local Clock = require("cosmic.clock")
local Dns = require("cosmic.dns")
local Failure = require("cosmic.failure")
local Net = require("cosmic.net")
local type Netstack = require("cosmic.netstack")
local Packet = require("cosmic.netstack.packet")
local Poll = require("cosmic.poll")
local Rand = require("cosmic.rand")
local Resolver = require("internal.cosmic.resolver")

local record StackDns
  record Options
    --- The servers' numeric addresses, one or more, asked in turn at port 53.
    servers: {string}
    --- The domains a name of one label is looked up under, before it is as written.
    search?: {string}
    --- How long the lookup waits in all, 10 seconds where nil.
    timeout_ns?: integer
  end
end

local DNS_PORT <const> = 53
local LOOKUP_NS <const> = Clock.seconds(10)
--- How often the servers are asked, and how long each has the first time; twice that the second.
local ROUNDS <const> = 2
local ANSWER_NS <const> = Clock.seconds(2)
--- How long the other question has once one gave an IPv4 address or is to be asked again: a server that answers no AAAA
--- question costs a lookup no more than this.
local HURRY_NS <const> = Clock.ms(250)

--- What a server's word on a name comes to: its addresses, that it has none, or that there is no such name.
local record Found
  addresses: {string}
  exists: boolean
end

--- A query for one type of record.
local record Asked
  type: integer
  wire: string
end

--- The query for the records of `name` of type `record_type`; nil and why where `name` is none, or no id is drawn.
local function query(name: string, record_type: integer): (Asked) | (nil, Failure)
  local drawn, undrawn = Rand.entropy(2)
  if drawn == nil then return nil, undrawn end
  local id: integer = string.unpack(">I2", drawn)
  local wire, why = Dns.encode(Dns.query(name, record_type, id))
  if wire == nil then return nil, why end
  return { type = record_type, wire = wire }
end

--- `data` as the answer to `asked` about `name`; nil where it is another's, or no message.
local function answer_of(data: string, name: string, asked: Asked): Dns.Message?
  -- The id first: a datagram may be long, and its sender anyone in the tunnel.
  if data:sub(1, 2) ~= asked.wire:sub(1, 2) then return nil end
  local message = Dns.decode(data)
  if message == nil or not message.response or message.opcode ~= 0 then
    return nil
  end
  local question = message.questions[1]
  -- A server that will not answer may leave the question out.
  if question == nil then
    return if message.rcode ~= 0 and message.rcode ~= 3 then message else nil end
  end
  if #message.questions ~= 1 or question.type ~= asked.type or question.class ~= Dns.IN or
      question.name:lower() ~= name:lower() then
    return nil
  end
  return message
end

--- The answer of `server` to `asked` over TCP.
local function over_tcp(stack: Netstack.Stack, server: string, name: string, asked: Asked,
                        deadline: integer): (Dns.Message) | (nil, Failure)
  local dialed, why = stack:dial(server, DNS_PORT, { timeout_ns = Clock.left(deadline) })
  if dialed == nil then return nil, why end
  local conn <close> = dialed
  local wrote, unwritten = conn:write(string.pack(">s2", asked.wire))
  if wrote == nil then return nil, unwritten end
  local got = ""
  while #got < 2 or #got < 2 + string.unpack(">I2", got) do
    conn:set_timeout(Clock.left(deadline))
    local chunk, gone = conn:read()
    if chunk == nil then return nil, gone end
    if chunk == false then return nil, Failure.new("name server failed") end
    got = got .. chunk
  end
  local message = answer_of(got:sub(3, 2 + string.unpack(">I2", got)), name, asked)
  if message == nil then return nil, Failure.new("name server failed") end
  return message
end

--- What `server` says of `name`, asked for each of `types` at once until `deadline`. A type it gives no answer to is left
--- out where another has addresses.
local function ask(stack: Netstack.Stack, server: string, name: string, types: {integer},
                   deadline: integer): (Found) | (nil, Failure)
  local socket, unbound = stack:datagram(0)
  if socket == nil then return nil, unbound end
  local bound <close> = socket
  local to = Net.udp(server, DNS_PORT)
  local from = Packet.address(server)
  local waiting: mut {Asked} = {}
  for _, record_type in ipairs(types) do
    local asked, why = query(name, record_type)
    if asked == nil then return nil, why end
    local sent, unsent = bound:send(asked.wire, to)
    if sent == nil then return nil, unsent end
    waiting[#waiting + 1] = asked
  end
  local by_type: mut {integer: {string}} = {}
  local exists = false
  local lost: Failure? = nil
  --- Whether the name has an IPv4 address.
  local reached = false
  --- Keeps what `message` says to `asked`; the failure where the server gave one.
  local function take(message: Dns.Message, asked: Asked): Failure?
    if message.rcode ~= 0 and message.rcode ~= 3 then
      return Failure.new("name server failed")
    end
    exists = exists or message.rcode == 0
    local addresses = Resolver.addresses_of(message, name, asked.type)
    by_type[asked.type] = addresses
    reached = reached or (asked.type == Dns.A and #addresses > 0)
    return nil
  end
  --- The questions whose answers were cut, asked again over TCP once every other answer is read.
  local cut: mut {Asked} = {}
  local limit = deadline
  while #waiting > 0 do
    -- A datagram that is queued is given however late it is.
    if Clock.monotonic_ns() >= limit then
      lost = Failure.timeout(Poll.TIMEOUT)
      break
    end
    local packet, why = bound:receive(Clock.left(limit))
    if packet == nil then
      if why.kind == "cancelled" then return nil, why end
      lost = why
      break
    end
    local address = packet.address
    if address.port == DNS_PORT and Packet.address(address.host or "") == from then
      for i, asked in ipairs(waiting) do
        local message = answer_of(packet.data, name, asked)
        if message ~= nil then
          table.remove(waiting, i)
          if message.truncated then
            cut[#cut + 1] = asked
          else
            lost = take(message, asked) or lost
          end
          if reached or #cut > 0 then limit = math.min(limit, Clock.monotonic_ns() + HURRY_NS) end
          break
        end
      end
    end
  end
  for _, asked in ipairs(cut) do
    local most = if reached then math.min(deadline, Clock.monotonic_ns() + HURRY_NS) else deadline end
    local whole, why = over_tcp(stack, server, name, asked, most)
    if whole ~= nil then
      lost = take(whole, asked) or lost
    else
      if why.kind == "cancelled" then return nil, why end
      lost = why
    end
  end
  local addresses: mut {string} = {}
  for _, record_type in ipairs(types) do
    for _, address in ipairs(by_type[record_type] or {}) do
      addresses[#addresses + 1] = address
    end
  end
  if #addresses == 0 and lost ~= nil then return nil, lost end
  return { addresses = addresses, exists = exists }
end

--- The names to ask for `name`, in order: one of one label under each of `search`, then as written.
local function names_of(name: string, search: {string}): ({string}) | (nil, Failure)
  local labels, why = Dns.labels(name)
  if labels == nil then return nil, why end
  if #labels == 0 then return nil, Failure.new("name not found") end
  local written = assert(Dns.name(labels))
  local names: mut {string} = {}
  if #labels == 1 and name:sub(-1) ~= "." then
    for _, domain in ipairs(search) do
      local under = Dns.labels(written .. "." .. domain)
      local whole = if under ~= nil then Dns.name(under) else nil end
      if whole ~= nil then names[#names + 1] = whole end
    end
  end
  names[#names + 1] = written
  return names
end

--- The addresses of `name`, IPv4 before IPv6, of the families that `stack` has an address of: what the first server
--- that answers says, a second round asked where none does. Nil and a [`Failure`], as [`cosmic.net.resolve`]'s: "name not
--- found", "name has no address", "name server failed", a timeout or a cancel. Runs in a task of [`Poll.run`], which
--- also runs what carries the stack's packets.
function StackDns.addresses(stack: Netstack.Stack, name: string, opts: StackDns.Options): ({string}) | (nil, Failure)
  local names, misnamed = names_of(name, opts.search or {})
  if names == nil then return nil, misnamed end
  local types: mut {integer} = {}
  if stack.v4 ~= nil then types[#types + 1] = Dns.A end
  if stack.v6 ~= nil then types[#types + 1] = Dns.AAAA end
  local deadline = Clock.monotonic_ns() + (opts.timeout_ns or LOOKUP_NS)
  local exists = false
  local failed: Failure? = nil
  for _, one in ipairs(names) do
    local found: Found? = nil
    local lost: Failure? = nil
    for round = 1, ROUNDS do
      for _, server in ipairs(opts.servers) do
        local now = Clock.monotonic_ns()
        if found == nil and now < deadline then
          local said, why = ask(stack, server, one, types, math.min(deadline, now + ANSWER_NS * round))
          if said == nil and why.kind == "cancelled" then return nil, why end
          -- What a server says of its failure tells more than another's silence.
          if said ~= nil then
            found = said
          elseif lost == nil or lost.kind == "timeout" then
            lost = why
          end
        end
      end
    end
    if found == nil then
      -- A server that will not say of a name under one domain may know the next.
      if lost == nil or lost.kind == "timeout" then
        return nil, lost or Failure.timeout(Poll.TIMEOUT)
      end
      failed = lost
    else
      if #found.addresses > 0 then return found.addresses end
      exists = exists or found.exists
    end
  end
  if failed ~= nil then return nil, failed end
  return nil, Failure.new(if exists then "name has no address" else "name not found" end)
end

return StackDns
