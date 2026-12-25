--- What a message is to a query, and a message that TCP brings in pieces.

local Dns = require("cosmic.dns")
local DnsAnswer = require("internal.cosmic.dns_answer")

--- A query for the addresses of `Example.test`, and a whole response to it.
local function asked(): DnsAnswer.Query, Dns.Message
  local query = assert(DnsAnswer.query("Example.test", Dns.A))
  return query, { ...assert(Dns.decode(query.wire)), response = true }
end

local function bytes(message: Dns.Message): string
  return (assert(Dns.encode(message)))
end

local function question(name: string, record_type: integer): {Dns.Question}
  return { { name = name, type = record_type, class = Dns.IN, unicast_response = false } }
end

local function test_judge_takes_an_answer_whatever_the_case_of_its_name()
  local query, reply = asked()
  local verdict, message = query:judge(bytes({ ...reply, questions = question("EXAMPLE.TEST", Dns.A) }), false)
  assert(verdict == "answer", verdict)
  assert(message ~= nil and message.id == query.id, "the message is given with it")
  local missing = query:judge(bytes({ ...reply, rcode = 3 }), false)
  assert(missing == "answer", "that there is no such name is an answer")
end

local function test_judge_names_what_is_no_answer()
  local query, reply = asked()
  local cases: {{verdict: string, message: Dns.Message}} = {
    { verdict = "other", message = { ...reply, response = false } },
    { verdict = "other", message = { ...reply, id = reply.id ~ 1 } },
    { verdict = "other", message = { ...reply, opcode = 2 } },
    { verdict = "other", message = { ...reply, questions = {} } },
    { verdict = "other", message = { ...reply, questions = question("other.test", Dns.A) } },
    { verdict = "other", message = { ...reply, questions = question("example.test", Dns.AAAA) } },
    { verdict = "declined", message = { ...reply, rcode = 2 } },
    { verdict = "declined", message = { ...reply, rcode = 1, questions = {} } },
  }
  for i, case in ipairs(cases) do
    local verdict, message = query:judge(bytes(case.message), false)
    assert(verdict == case.verdict, tostring(i) .. ": " .. verdict)
    assert(message == nil, "only an answer comes with its message")
  end
  assert(query:judge("abc", false) == "other")
  assert(query:judge(bytes(reply):sub(1, 14), false) == "broken")
end

local function test_a_cut_message_is_cut_over_udp_alone()
  local query, reply = asked()
  local data = bytes({ ...reply, truncated = true })
  assert(query:judge(data, false) == "cut")
  assert(query:judge(data, true) == "answer")
end

local function test_a_framed_message_comes_whole_from_pieces_of_any_size()
  local query = asked()
  local sent = query:framed()
  for size = 1, #sent do
    local got = DnsAnswer.framed()
    local whole: string? = nil
    for at = 1, #sent, size do
      assert(whole == nil, "it is whole only with its last byte")
      whole = got:take(sent:sub(at, at + size - 1))
    end
    assert(whole == query.wire, "in pieces of " .. tostring(size))
  end
  assert(DnsAnswer.framed():take(sent .. "next") == query.wire, "what follows a message is not of it")
end
