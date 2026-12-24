--- Fuzz properties for [`cosmic.mdns`], which reads the datagrams any machine of the link sends. A search and a
--- responder each get one hostile datagram, then a sound one: neither raises, a search lists what the sound one
--- names and nothing past its bounds, and a responder answers the sound one. `FUZZ_SEED` and `FUZZ_ITERS` pick
--- the inputs (cosmic/fuzz.tl).

local HeldClock = require("cosmic.clock.testing")
local Clock = require("cosmic.clock")
local Dns = require("cosmic.dns")
local Failure = require("cosmic.failure")
local Fuzz = require("cosmic.fuzz")
local Mdns = require("cosmic.mdns")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

local LOOPBACK <const> = "127.0.0.1"
local SERVICE <const> = "_http._tcp.local"

--- The names a hostile message draws from: the service's, two instances' and their hosts', names that lead out of
--- the service, and the root.
local NAMES <const>: {string} = { SERVICE, "Real._http._tcp.local", "Evil._http._tcp.local", "REAL.local", "evil.local",
  "a.b._http._tcp.local", "Evil._http._tcp.local.example", "_other._tcp.local", "." }

local function gen_record(src: Fuzz.Source): Dns.Record
  local base: Dns.Record = { name = Fuzz.pick(src, NAMES), type = Dns.PTR, class = Fuzz.pick(src, { Dns.IN, 3 }),
    cache_flush = src:int(0, 1) == 1, ttl_seconds = src:int(0, 4500) }
  if base.class ~= Dns.IN then return { ...base, rdata = Fuzz.bytes(src, 8) } end
  local kind = src:int(0, 4)
  if kind == 0 then return { ...base, target = Fuzz.pick(src, NAMES) } end
  if kind == 1 then
    return { ...base, type = Dns.SRV, srv = { priority = 0, weight = 0, port = src:int(0, 65535),
      target = Fuzz.pick(src, NAMES) } }
  end
  if kind == 2 then
    return { ...base, type = Dns.TXT, txt = { Fuzz.bytes(src, 12), "=", "a=1" } }
  end
  if kind == 3 then
    return { ...base, type = Dns.A, address = ("192.0.2.%d"):format(src:int(0, 255)) }
  end
  return { ...base, type = Dns.AAAA, address = "2001:db8::1" }
end

local function gen_records(src: Fuzz.Source, max: integer): {Dns.Record}
  local records: mut {Dns.Record} = {}
  while Fuzz.more(src, #records, max) do
    local record = gen_record(src)
    records[#records + 1] = record
  end
  return records
end

--- The records of one whole instance named `name`, at a host of that name.
local function whole(name: string): {Dns.Record}
  local instance, host = name .. "._http._tcp.local", name .. ".local"
  local function at(owner: string, rtype: integer): Dns.Record
    return { name = owner, type = rtype, class = Dns.IN, cache_flush = false, ttl_seconds = 120 }
  end
  return {
    { ...at(SERVICE, Dns.PTR), target = instance },
    { ...at(instance, Dns.SRV), srv = { priority = 0, weight = 0, port = 80, target = host } },
    { ...at(instance, Dns.TXT), txt = { "path=/" } },
    { ...at(host, Dns.A), address = "192.0.2.1" },
  }
end

--- A message about `NAMES`, whole or with a few bytes changed. The id is 0: [`with_id`] gives it the search's.
local function gen_message(src: Fuzz.Source, response: boolean): string
  local questions: mut {Dns.Question} = {}
  while Fuzz.more(src, #questions, 6) do
    local question: Dns.Question = { name = Fuzz.pick(src, NAMES), class = Fuzz.pick(src, { Dns.IN, 255, 3 }),
      type = Fuzz.pick(src, { Dns.PTR, Dns.SRV, Dns.TXT, Dns.A, Dns.AAAA, Dns.ANY }), unicast_response = false }
    questions[#questions + 1] = question
  end
  local message: Dns.Message = { ...Dns.query(".", Dns.PTR, 0), response = response, questions = questions,
    answers = if src:int(0, 1) == 0 then whole("Evil") else gen_records(src, 8) end, additionals = gen_records(src, 8) }
  local bytes = assert(Dns.encode(message))
  return if src:int(0, 1) == 0 then bytes else Fuzz.mutate(src, bytes, 3) end
end

--- `bytes` with the id `id`, where it is long enough to have one.
local function with_id(bytes: string, id: integer): string
  return if #bytes < 2 then bytes else string.pack(">I2", id) .. bytes:sub(3) end
end

--- What a search lists when `input` is the first response it gets and a sound one is the second.
local function searched(input: string): {Mdns.Instance}
  local listed: {Mdns.Instance} = {}
  local _time <close> = HeldClock.hold()
  Poll.run(function()
    local device <close> = assert(Net.datagram(Net.udp(LOOPBACK, 0)))
    local answering = Poll.spawn(function()
      local packet = device:receive()
      if packet == nil then return end
      local query = assert(Dns.decode(packet.data))
      assert(device:send(with_id(input, query.id), packet.address))
      assert(device:send(assert(Dns.encode({ ...Dns.reply(query), answers = whole("Sound") })), packet.address))
      -- The questions for what the hostile one left out, which nothing answers.
      while device:receive() do end
    end)
    listed = assert(Mdns.browse("_http._tcp", { address = LOOPBACK, port = device.address.port,
      timeout_ns = Clock.seconds(2) }))
    assert(device:close())
    assert(answering:join())
  end)
  return listed
end

local function fuzz_a_search_lists_the_sound_instance_whatever_comes_before_it(): Fuzz.Target
  return Fuzz.target({
    name = "mdns search",
    gen = function(src: Fuzz.Source): string return gen_message(src, true) end,
    check = function(input: string): boolean, string
      local listed = false
      for _, instance in ipairs(searched(input)) do
        if instance.name == "Sound" then
          listed = instance.host == "Sound.local" and instance.port == 80 and instance.ipv4[1] == "192.0.2.1"
        else
          Fuzz.label("listed another")
        end
        if instance.service ~= "_http._tcp" then
          return false, "an instance of " .. instance.service
        end
        if #instance.ipv4 > 16 or #instance.ipv6 > 16 then return false, "over 16 addresses" end
      end
      return listed, "the sound instance is not listed as it was sent"
    end,
    requires = { "listed another" },
    cost = 8,
  })
end

--- The responses a responder sends for `input` and for a sound query after it, to a program that is no member.
local function responses(input: string): {Dns.Message}
  local out: mut {Dns.Message} = {}
  Poll.run(function()
    local responder <close> = assert(Mdns.responder({
      { service = "_http._tcp", name = "Real", host = "real.local", port = 80, ipv4 = { "192.0.2.1" } },
      { service = "_http._tcp", name = "Second", host = "real.local", port = 81, ipv6 = { "2001:db8::1" } },
    }, { address = "239.255.53.78", port = 0, via = { LOOPBACK } }))
    local served: true? = nil
    local why: Failure? = nil
    local answering = Poll.spawn(function()
      served, why = responder:serve()
    end)
    local asker <close> = assert(Net.datagram(Net.udp(LOOPBACK, 0)))
    local to = Net.udp(LOOPBACK, assert(responder.address.port))
    assert(asker:send(with_id(input, 1), to))
    assert(asker:send(assert(Dns.encode(Dns.query("real.local", Dns.A, 2))), to))
    while #out == 0 or out[#out]!.id ~= 2 do
      local reply = assert(Dns.decode(assert(asker:receive(Clock.seconds(5))).data))
      out[#out + 1] = reply
    end
    assert(responder:close())
    assert(answering:join())
    assert(served, why)
  end)
  return out
end

local function fuzz_a_responder_answers_the_sound_query_whatever_comes_before_it(): Fuzz.Target
  return Fuzz.target({
    name = "mdns responder",
    gen = function(src: Fuzz.Source): string return gen_message(src, false) end,
    check = function(input: string): boolean, string
      local got = responses(input)
      if #got > 1 then Fuzz.label("answered") else Fuzz.label("ignored") end
      -- One for each instance at most, and one for the sound query.
      if #got > 3 then return false, ("%d responses"):format(#got) end
      for _, reply in ipairs(got) do
        if not reply.response or #reply.answers == 0 then
          return false, "a response that answers nothing"
        end
        for _, record in ipairs(reply.answers) do
          if record.ttl_seconds > 10 then
            return false, "a program that is no member is told a long life"
          end
        end
      end
      return true, ""
    end,
    requires = { "answered", "ignored" },
    cost = 4,
  })
end
