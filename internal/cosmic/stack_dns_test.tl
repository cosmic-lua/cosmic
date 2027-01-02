--- Lookups at name servers that a userspace stack reaches: a server of the test's own on a second stack.

local Clock = require("cosmic.clock")
local HeldClock = require("cosmic.clock.testing")
local Dns = require("cosmic.dns")
local Netstack = require("cosmic.netstack")
local NetstackFixture = require("internal.build.netstack_fixture")
local Poll = require("cosmic.poll")
local StackDns = require("internal.cosmic.stack_dns")

--- What the server at `server` sends for `query`, over TCP or UDP, in order; none is silence.
local type Answers = function(query: Dns.Message, server: string, tcp: boolean): {string}

--- The servers, two addresses of one stack.
local FIRST <const> = "10.0.0.1"
local SECOND <const> = "fd00::1"

--- Two stacks, each of which takes what the other sends: the asker's, and the servers'.
local function joined(asker: {string}): Netstack.Stack, Netstack.Stack
  local a: Netstack.Stack? = nil
  local b: Netstack.Stack? = nil
  a = assert(Netstack.new({ addresses = asker, output = NetstackFixture.whole(function(packet: string)
    b!:input(packet)
  end) }))
  b = assert(Netstack.new({ addresses = { FIRST, SECOND }, output = NetstackFixture.whole(function(packet: string)
    a!:input(packet)
  end) }))
  return a!, b!
end

--- What a lookup of `name` finds, or why nothing, with servers that answer as `answers` says.
local function looked_up(name: string, answers: Answers, opts?: StackDns.Options, asker?: {string}): string
  local said = ""
  Poll.run(function()
    local stack, far = joined(asker or { "10.0.0.2", "fd00::2" })
    local tasks: mut {Poll.Task} = {}
    local function spawn(fn: function())
      local task = Poll.spawn(fn)
      tasks[#tasks + 1] = task
    end
    spawn(function() stack:run() end)
    spawn(function() far:run() end)
    local port = assert(far:datagram(53))
    local listener = assert(far:listen(53))
    spawn(function()
      while true do
        local asked = port:receive()
        if asked == nil then return end
        local server = if asked.address.host!:find(":", 1, true) ~= nil then SECOND else FIRST end
        for _, answer in ipairs(answers(assert(Dns.decode(asked.data)), server, false)) do
          assert(port:send(answer, asked.address))
        end
      end
    end)
    spawn(function()
      while true do
        local conn = listener:accept()
        if conn == nil then return end
        local data = conn:read()
        if data is string then
          for _, answer in ipairs(answers(assert(Dns.decode(data:sub(3))), FIRST, true)) do
            -- In two pieces, the length cut in half.
            local whole = string.pack(">s2", answer)
            assert(conn:write(whole:sub(1, 1)))
            assert(Clock.sleep(Clock.ms(5)))
            assert(conn:write(whole:sub(2)))
          end
        end
        local _, _ = conn:close()
      end
    end)
    local found, why = StackDns.addresses(stack, name, opts or { servers = { FIRST }, timeout_ns = Clock.seconds(5) })
    said = if found ~= nil then table.concat(found, " ") else why.kind .. ": " .. why.message end
    stack:close()
    far:close()
    for _, task in ipairs(tasks) do
      task:cancel()
    end
  end)
  return said
end

--- The response to `query` with `rcode`, that gives its name the address of `by_type` for the type asked, if any.
local function reply(query: Dns.Message, by_type: {integer: string}, rcode?: integer): string
  local question = query.questions[1]!
  local records: mut {Dns.Record} = {}
  local address = by_type[question.type]
  if address ~= nil then
    records[1] = { name = question.name:upper(), type = question.type, class = Dns.IN, cache_flush = false,
      ttl_seconds = 1, address = address }
  end
  return (assert(Dns.encode({ ...Dns.reply(query), rcode = rcode or 0, answers = records })))
end

local BOTH <const>: {integer: string} = { [Dns.A] = "192.0.2.1", [Dns.AAAA] = "2001:db8::1" }

local function test_a_name_has_the_addresses_of_the_stacks_families()
  local asked: mut {integer} = {}
  local function answers(query: Dns.Message): {string}
    asked[#asked + 1] = query.questions[1]!.type
    return { reply(query, BOTH) }
  end
  assert(looked_up("box.test", answers) == "192.0.2.1 2001:db8::1")
  assert(#asked == 2)
  assert(looked_up("box.test", answers, nil, { "10.0.0.2" }) == "192.0.2.1")
  assert(#asked == 3, "a stack with no IPv6 address asks for none")
end

local function test_only_the_answer_to_the_question_is_taken()
  local function answers(query: Dns.Message): {string}
    local forged: {integer: string} = { [Dns.A] = "203.0.113.9", [Dns.AAAA] = "2001:db8::9" }
    local other_id = { ...query, id = (query.id + 1) & 0xffff }
    local other_name = Dns.query("other.test", query.questions[1]!.type, query.id)
    return { "", "junk", (assert(Dns.encode(query))), reply(other_id, forged), reply(other_name, forged),
      reply(query, BOTH) }
  end
  assert(looked_up("box.test", answers) == "192.0.2.1 2001:db8::1")
end

local function test_a_cut_answer_is_asked_again_over_tcp()
  local function answers(query: Dns.Message, _: string, tcp: boolean): {string}
    if tcp then return { reply(query, BOTH) } end
    return { (assert(Dns.encode({ ...Dns.reply(query), truncated = true }))) }
  end
  assert(looked_up("box.test", answers) == "192.0.2.1 2001:db8::1")
end

local function test_the_next_server_is_asked_where_one_fails()
  local function answers(query: Dns.Message, server: string): {string}
    if server == FIRST then return { reply(query, {}, 2) } end
    return { reply(query, BOTH) }
  end
  local wait = Clock.seconds(5)
  assert(looked_up("box.test", answers, { servers = { FIRST, SECOND }, timeout_ns = wait }) == "192.0.2.1 2001:db8::1")
  assert(looked_up("box.test", answers, { servers = { FIRST }, timeout_ns = wait }) == "other: name server failed")
end

--- Some servers answer nothing to an AAAA question.
local function test_one_family_stands_where_the_other_is_not_answered()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  local function answers(query: Dns.Message): {string}
    if query.questions[1]!.type == Dns.AAAA then return {} end
    return { reply(query, BOTH) }
  end
  local from = Clock.monotonic_ns()
  assert(looked_up("box.test", answers) == "192.0.2.1")
  assert(Clock.monotonic_ns() - from < Clock.seconds(2), "the other family is waited for a moment only")
end

local function test_a_name_of_one_label_is_looked_up_under_the_domains_first()
  local asked: mut {string} = {}
  local function answers(query: Dns.Message): {string}
    local name = query.questions[1]!.name
    asked[#asked + 1] = name
    if name == "nas.home.test" then return { reply(query, BOTH) } end
    return { reply(query, {}, 3) }
  end
  local opts: StackDns.Options = { servers = { FIRST }, search = { "no.test", "home.test" }, timeout_ns = Clock.seconds(5) }
  local v4 <const> = { "10.0.0.2" }
  assert(looked_up("nas", answers, opts, v4) == "192.0.2.1")
  assert(table.concat(asked, " ") == "nas.no.test nas.home.test")
  asked = {}
  assert(looked_up("nas.", answers, opts, v4) == "other: name not found")
  assert(looked_up("a.b", answers, opts, v4) == "other: name not found")
  assert(table.concat(asked, " ") == "nas a.b", table.concat(asked, " "))
end

local function test_a_lookup_that_finds_nothing_says_why()
  local function none(query: Dns.Message): {string} return { reply(query, {}) } end
  local function silent(_: Dns.Message): {string} return {} end
  assert(looked_up("box.test", none) == "other: name has no address")
  assert(looked_up("box.test", silent, { servers = { FIRST, SECOND }, timeout_ns = Clock.ms(100) }) == "timeout: timed out")
  assert(looked_up("a..b", none):find("^other: ") ~= nil)
  assert(looked_up(("x"):rep(64) .. ".test", none):find("^other: ") ~= nil)
end

--- The right id and question, and a wrong sender: another port of the server, and another address.
local function test_an_answer_from_another_place_is_not_taken()
  local forged: {integer: string} = { [Dns.A] = "203.0.113.9" }
  local found: {string}? = nil
  Poll.run(function()
    local asker: Netstack.Stack? = nil
    local function stack(address: string): Netstack.Stack
      return (assert(Netstack.new({ addresses = { address }, output = NetstackFixture.whole(function(packet: string)
        asker!:input(packet)
      end) })))
    end
    local server, intruder = stack(FIRST), stack("10.0.0.9")
    asker = assert(Netstack.new({ addresses = { "10.0.0.2" }, output = NetstackFixture.whole(function(packet: string)
      server:input(packet)
    end) }))
    local port, other, far = assert(server:datagram(53)), assert(server:datagram(54)), assert(intruder:datagram(53))
    local serving = Poll.spawn(function()
      local asked = assert(port:receive())
      local query = assert(Dns.decode(asked.data))
      assert(other:send(reply(query, forged), asked.address))
      assert(far:send(reply(query, forged), asked.address))
      assert(Clock.sleep(Clock.ms(5)))
      assert(port:send(reply(query, BOTH), asked.address))
    end)
    found = assert(StackDns.addresses(asker!, "box.test", { servers = { FIRST }, timeout_ns = Clock.seconds(5) }))
    assert(serving:join())
  end)
  assert(table.concat(found!, " ") == "192.0.2.1", table.concat(found!, " "))
end

--- A server that never stops sending keeps the socket's queue full, and the time still counts.
local function test_a_flood_does_not_hold_a_lookup_past_its_time()
  local took = 0
  Poll.run(function()
    local stack, far = joined({ "10.0.0.2" })
    local port = assert(far:datagram(53))
    local flooding = Poll.spawn(function()
      local asked = assert(port:receive())
      -- Slow to read, and with the right id: the server gives it, and the answer is to another question.
      local records: mut {Dns.Record} = {}
      for _ = 1, 45 do
        records[#records + 1] = { name = "other.test", type = Dns.A, class = Dns.IN, cache_flush = false, ttl_seconds = 1,
          address = "192.0.2.9" }
      end
      local query = assert(Dns.decode(asked.data))
      local slow = assert(Dns.encode({ ...Dns.reply(Dns.query("other.test", Dns.A, query.id)), answers = records }))
      local ends = Clock.monotonic_ns() + Clock.seconds(5)
      while Clock.monotonic_ns() < ends do
        for _ = 1, 200 do
          assert(port:send(slow, asked.address))
        end
        if not Clock.sleep(0) then return end
      end
    end)
    local from = Clock.monotonic_ns()
    local found, why = StackDns.addresses(stack, "box.test", { servers = { FIRST }, timeout_ns = Clock.ms(100) })
    took = Clock.monotonic_ns() - from
    assert(found == nil and why.kind == "timeout", tostring(why))
    flooding:cancel()
  end)
  assert(took < Clock.seconds(3), tostring(took // 1000000) .. " ms")
end

local function test_a_failure_under_one_domain_goes_on_to_the_next()
  local function answers(query: Dns.Message): {string}
    local name = query.questions[1]!.name
    if name == "nas.home.test" then return { reply(query, BOTH) } end
    return { reply(query, {}, if name == "nas.no.test" then 2 else 3 end) }
  end
  local wait = Clock.seconds(5)
  assert(looked_up("nas", answers, { servers = { FIRST }, search = { "no.test", "home.test" }, timeout_ns = wait }) ==
      "192.0.2.1 2001:db8::1")
  assert(looked_up("nas", answers, { servers = { FIRST }, search = { "no.test" }, timeout_ns = wait }) == "other: name server failed")
end

--- One family's answer is cut, and nothing answers over TCP: the other family's stands.
local function test_a_whole_answer_stands_where_the_other_is_cut_and_tcp_is_silent()
  for _, cut in ipairs({ Dns.A, Dns.AAAA }) do
    local function answers(query: Dns.Message, _: string, tcp: boolean): {string}
      if tcp then return {} end
      if query.questions[1]!.type == cut then
        return { (assert(Dns.encode({ ...Dns.reply(query), truncated = true }))) }
      end
      return { reply(query, BOTH) }
    end
    local expected = if cut == Dns.A then "2001:db8::1" else "192.0.2.1" end
    local got = looked_up("box.test", answers)
    assert(got == expected, got)
  end
end

local function test_a_failure_goes_on_to_the_next_domain_though_another_server_is_silent()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  local function answers(query: Dns.Message, server: string): {string}
    if query.questions[1]!.name == "nas.home.test" then return { reply(query, BOTH) } end
    return if server == FIRST then { reply(query, {}, 2) } else {} end
  end
  assert(looked_up("nas", answers, { servers = { FIRST, SECOND }, search = { "no.test", "home.test" },
    timeout_ns = Clock.seconds(10) }) == "192.0.2.1 2001:db8::1")
end
