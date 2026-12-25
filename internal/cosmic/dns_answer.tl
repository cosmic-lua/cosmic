--- One query to a name server, and what a message that comes back is to it (RFC 5452): what
--- [`internal.cosmic.resolver_question`], over the machine's sockets, and [`internal.cosmic.stack_dns`], over a
--- userspace stack, both hold an answer to. When to ask, whom, and how long to wait is theirs.

local Dns = require("cosmic.dns")
local type Failure = require("cosmic.failure")
local Rand = require("cosmic.rand")

--- What a message is to a query. "other" is no response to it. "cut" says that the whole is to be had over TCP.
--- "broken" has its identifier and is no message. "declined" is the server's word that it does not answer. "answer"
--- says what the name has, or that there is no such name.
local enum Verdict
  "answer"
  "broken"
  "cut"
  "declined"
  "other"
end

--- A query for the records of one type that a name has, with an identifier of its own.
local class Query
  name: string
  type: integer
  id: integer
  --- The message to send; over TCP as [`Query.framed`] gives it.
  wire: string

  --- The message as TCP carries it, after its length.
  function framed(self): string
    return string.pack(">s2", self.wire)
  end

  --- What `data`, a whole message that came over TCP where `tcp`, is to this query, and the message where it is an
  --- "answer". The identifier is looked at first: a datagram may be long, and anyone may send one.
  function judge(self, data: string, tcp: boolean): Verdict, Dns.Message?
    if #data < 4 or string.unpack(">I2", data) ~= self.id then return "other", nil end
    local flags: integer = string.unpack(">I2", data, 3)
    if (flags & 0x8000) == 0 then return "other", nil end
    if (flags & 0x0200) ~= 0 and not tcp then return "cut", nil end
    local message = Dns.decode(data)
    if message == nil then return "broken", nil end
    if message.opcode ~= 0 then return "other", nil end
    local answers = message.rcode == 0 or message.rcode == 3
    local question = message.questions[1]
    if question == nil then
      -- A server that could not read the query, or will not, may answer with a header alone.
      return if answers then "other" else "declined" end, nil
    end
    -- The case of a name's ASCII letters makes no difference.
    if #message.questions ~= 1 or question.type ~= self.type or question.class ~= Dns.IN or
        question.name:lower() ~= self.name:lower() then
      return "other", nil
    end
    if not answers then return "declined", nil end
    return "answer", message
  end
end

--- The message that a TCP connection brings, put together from what each read gives.
local class Framed
  mut parts: mut {string}
  mut size: integer

  --- Adds `data`: the message once it is whole, else nil.
  function take(self, data: string): string?
    self.parts[#self.parts + 1] = data
    self.size = self.size + #data
    if self.size < 2 then return nil end
    if #(assert(self.parts[1])) < 2 then self.parts = { table.concat(self.parts) } end
    local size: integer = string.unpack(">I2", (assert(self.parts[1])))
    if self.size < size + 2 then return nil end
    return table.concat(self.parts):sub(3, size + 2)
  end
end

local record DnsAnswer
  type Query = Query
  type Framed = Framed
end

--- The query for the records of `name` of type `record_type`; nil and why where `name` is none, or no identifier is drawn.
function DnsAnswer.query(name: string, record_type: integer): (Query) | (nil, Failure)
  local drawn, undrawn = Rand.entropy(2)
  if drawn == nil then return nil, undrawn end
  local id: integer = string.unpack(">I2", drawn)
  local wire, why = Dns.encode(Dns.query(name, record_type, id))
  if wire == nil then return nil, why end
  return { name = name, type = record_type, id = id, wire = wire }
end

--- A message of which nothing has come.
function DnsAnswer.framed(): Framed
  return { parts = {}, size = 0 }
end

return DnsAnswer
