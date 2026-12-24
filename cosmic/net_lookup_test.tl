--- [`Net.lookup`]: a name's records of one type, asked of a stand-in
--- server on loopback that answers from a table, and decoded.

local Clock = require("cosmic.clock")
local Dns = require("cosmic.dns")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

--- What the stand-in server answers a question with: its response code
--- and answer records.
local record Answer
  rcode: integer
  answers: {Dns.Record}
end

--- A record of the internet class about `name`, with no data yet.
local function record_of(name: string, rtype: integer): Dns.Record
  return { name = name, type = rtype, class = Dns.IN, cache_flush = false, ttl_seconds = 60 }
end

--- The answers by "name type".
local zone: {string: Answer} = {
  ["_imaps._tcp.example.test 33"] = { rcode = 0, answers = {
    { ...record_of("_imaps._tcp.example.test", Dns.SRV), srv = { priority = 10, weight = 5, port = 993,
      target = "mail.example.test" } },
    { ...record_of("_imaps._tcp.example.test", Dns.SRV), srv = { priority = 20, weight = 0, port = 994,
      target = "backup.example.test" } },
  } },
  ["example.test 16"] = { rcode = 0, answers = {
    { ...record_of("example.test", Dns.TXT), txt = { "v=spf1 -all" } },
    { ...record_of("example.test", Dns.TXT), txt = { "part one ", "part two" } },
  } },
  ["example.test 15"] = { rcode = 0, answers = {
    { ...record_of("example.test", Dns.MX), mx = { preference = 10, exchange = "mail.example.test" } },
  } },
  ["example.test 257"] = { rcode = 0, answers = {
    { ...record_of("example.test", Dns.CAA), caa = { flags = 0, tag = "issue", value = "letsencrypt.org" } },
    { ...record_of("example.test", Dns.CAA), caa = { flags = 128, tag = "iodef", value = "mailto:ca@example.test" } },
  } },
  ["example.test 65"] = { rcode = 0, answers = {
    { ...record_of("example.test", Dns.HTTPS), svcb = { priority = 1, target = ".", alpn = { "h2", "h3" }, port = 8443,
      ech = "\x00\x02ab", others = { [65280] = "" } } },
  } },
  -- A port of one byte: c-ares does not read a param's value, and cosmic.dns refuses it.
  ["misshapen.example.test 65"] = { rcode = 0, answers = {
    { ...record_of("misshapen.example.test", Dns.HTTPS), rdata = "\x00\x01\x00\x00\x03\x00\x01\x50" },
  } },
  -- A port given twice: c-ares alone sees both (patch/cares/).
  ["repeated.example.test 65"] = { rcode = 0, answers = {
    { ...record_of("repeated.example.test", Dns.HTTPS),
      rdata = "\x00\x01\x00\x00\x03\x00\x02\x00\x50\x00\x03\x00\x02\x01\xbb" },
  } },
  ["repeated.example.test 64"] = { rcode = 0, answers = {
    { ...record_of("repeated.example.test", Dns.SVCB),
      rdata = "\x00\x01\x00\x00\x03\x00\x02\x00\x50\x00\x03\x00\x02\x01\xbb" },
  } },
  -- An alias: the answer leads through a CNAME to the records asked for.
  ["alias.example.test 16"] = { rcode = 0, answers = {
    { ...record_of("alias.example.test", Dns.CNAME), target = "example.test" },
    { ...record_of("example.test", Dns.TXT), txt = { "behind an alias" } },
  } },
  -- An alias to a name with no record of the type asked.
  ["dangling.example.test 16"] = { rcode = 0, answers = {
    { ...record_of("dangling.example.test", Dns.CNAME), target = "nowhere.example.test" },
  } },
  ["empty.example.test 16"] = { rcode = 0, answers = {} },
  ["broken.example.test 16"] = { rcode = 2, answers = {} },
}

--- Runs `body` with the port of a stand-in server that answers from
--- `zone` in a task of the same run, "name not found" for any question
--- the zone does not hold.
local function with_server(body: function(port: integer))
  Poll.run(function()
    local server = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
    local port = assert(server.address.port)
    local answers = Poll.spawn(function()
      while true do
        local asked = server:receive()
        if asked == nil then return end
        local query = assert(Dns.decode(asked.data))
        local question = query.questions[1]
        local found = zone[question!.name .. " " .. tostring(question!.type)] or { rcode = 3, answers = {} }
        local reply: Dns.Message = { ...Dns.reply(query), authoritative = true, recursion_available = true,
          rcode = found.rcode, answers = found.answers }
        local _, _ = server:send(assert(Dns.encode(reply)), asked.address)
      end
    end)
    body(port)
    answers:cancel()
    local _, _ = server:close()
  end)
end

--- The options that ask the stand-in server at `port`.
local function at(port: integer): Net.LookupOptions
  return { servers = { { host = "127.0.0.1", port = port } }, timeout_ns = Clock.seconds(4) }
end

local function test_srv_txt_mx_and_caa_records_come_back_decoded()
  with_server(function(port: integer)
    local srv = assert(Net.lookup("_imaps._tcp.example.test", Dns.SRV, at(port)))
    assert(#srv == 2, tostring(#srv))
    assert(srv[1].name == "_imaps._tcp.example.test" and srv[1].type == Dns.SRV and srv[1].ttl_seconds == 60)
    local first, second = assert(srv[1].srv), assert(srv[2].srv)
    assert(first.priority == 10 and first.weight == 5 and first.port == 993 and first.target == "mail.example.test")
    assert(second.priority == 20 and second.port == 994 and second.target == "backup.example.test")

    local txt = assert(Net.lookup("example.test", Dns.TXT, at(port)))
    assert(#txt == 2)
    assert(table.concat(assert(txt[1].txt), "|") == "v=spf1 -all")
    assert(table.concat(assert(txt[2].txt), "|") == "part one |part two")

    local mx = assert(Net.lookup("example.test", Dns.MX, at(port)))
    assert(#mx == 1)
    local exchange = assert(mx[1].mx)
    assert(exchange.preference == 10 and exchange.exchange == "mail.example.test")

    local caa = assert(Net.lookup("example.test", Dns.CAA, at(port)))
    assert(#caa == 2)
    local issue, iodef = assert(caa[1].caa), assert(caa[2].caa)
    assert(issue.flags == 0 and issue.tag == "issue" and issue.value == "letsencrypt.org")
    assert(iodef.flags == 128 and iodef.tag == "iodef" and iodef.value == "mailto:ca@example.test")
  end)
end

local function test_an_https_record_comes_back_with_its_params()
  with_server(function(port: integer)
    local found = assert(Net.lookup("example.test", Dns.HTTPS, at(port)))
    assert(#found == 1)
    local svcb = assert(found[1].svcb)
    assert(svcb.priority == 1 and svcb.target == "." and svcb.port == 8443 and svcb.ech == "\x00\x02ab")
    assert(table.concat(assert(svcb.alpn), " ") == "h2 h3" and assert(svcb.others)[65280] == "")
  end)
end

local function test_an_alias_leads_to_the_records_of_the_name_it_names()
  with_server(function(port: integer)
    local txt = assert(Net.lookup("alias.example.test", Dns.TXT, at(port)))
    assert(#txt == 1, tostring(#txt))
    assert(txt[1].name == "example.test" and assert(txt[1].txt)[1] == "behind an alias")
  end)
end

local function test_failures_say_whether_the_name_or_its_records_are_missing()
  with_server(function(port: integer)
    local none, why = Net.lookup("missing.example.test", Dns.TXT, at(port))
    assert(none == nil and why.message == "name not found", tostring(why))
    none, why = Net.lookup("empty.example.test", Dns.TXT, at(port))
    assert(none == nil and why!.message == "name has no record of that type", tostring(why))
    none, why = Net.lookup("dangling.example.test", Dns.TXT, at(port))
    assert(none == nil and why!.message == "name has no record of that type", tostring(why))
    none, why = Net.lookup("broken.example.test", Dns.TXT, at(port))
    assert(none == nil and why!.message == "name server failed", tostring(why))
  end)
end

--- c-ares takes the response, so its status is success: the refusal is [`Dns.decode`]'s, and no "no record of that
--- type".
local function test_a_response_only_dns_decode_refuses_fails()
  with_server(function(port: integer)
    local none, why = Net.lookup("misshapen.example.test", Dns.HTTPS, at(port))
    assert(none == nil and why.message == "name server failed", tostring(why))
  end)
end

--- A response of some 8,000 bytes whose names all point at one long name. The resolver writes an SRV
--- record's target whole, and all of them are more than a message holds: the server's fault, not
--- an argument's.
local function test_a_response_too_long_once_written_whole_fails()
  Poll.run(function()
    local server <close> = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
    local port = assert(server.address.port)
    local answering = Poll.spawn(function()
      local asked = assert(server:receive())
      local question = asked.data:sub(13)
      -- Each at the question's name; the first holds the long name, and the rest point at it.
      local head = "\xc0\x0c\x00\x21\x00\x01\x00\x00\x00\x3c"
      local long = ("\x3f" .. ("x"):rep(63)):rep(3) .. "\xc0\x0c"
      local first = head .. string.pack(">s2", "\0\0\0\0\0\1" .. long)
      local pointer = string.pack(">I2", 0xc000 | (12 + #question + #head + 8))
      local rest = head .. string.pack(">s2", "\0\0\0\0\0\1" .. pointer)
      local header = asked.data:sub(1, 2) .. "\x85\x80\x00\x01" .. string.pack(">I2", 401) .. "\0\0\0\0"
      assert(server:send(header .. question .. first .. rest:rep(400), asked.address))
    end)
    local none, why = Net.lookup("long.example.test", Dns.SRV, at(port))
    assert(none == nil and why.message == "name server failed", tostring(why))
    assert(answering:join())
  end)
end

local function test_a_param_given_twice_fails()
  with_server(function(port: integer)
    for _, rtype in ipairs({ Dns.HTTPS, Dns.SVCB }) do
      local none, why = Net.lookup("repeated.example.test", rtype, at(port))
      assert(none == nil and why.message == "name server failed", tostring(why))
    end
  end)
end

local function test_a_lookup_with_no_answer_ends_at_its_timeout()
  Poll.run(function()
    local silent <close> = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
    local port = assert(silent.address.port)
    local started = Clock.monotonic_ns()
    local none, why = Net.lookup("example.test", Dns.TXT, { servers = { { host = "127.0.0.1", port = port } },
      timeout_ns = Clock.ms(300) })
    assert(none == nil and why.kind == "timeout", tostring(why))
    assert(Clock.monotonic_ns() - started < Clock.seconds(3))
  end)
end

local function test_a_record_type_out_of_range_raises()
  Test.raises(function() local _, _ = Net.lookup("example.test", 0) end, "from 1 to 65535")
  Test.raises(function() local _, _ = Net.lookup("example.test", 65536) end, "from 1 to 65535")
end

local function test_a_name_the_resolver_refuses_fails_invalid_argument()
  local none, why = Net.lookup("", Dns.TXT, { timeout_ns = Clock.seconds(1) })
  assert(none == nil and why.message == "Invalid argument", tostring(why))
end

local function test_a_name_no_query_can_hold_and_a_server_list_out_of_its_grammar_fail_invalid_argument()
  local none, why = Net.lookup(("a"):rep(64) .. ".test", Dns.TXT, { servers = { { host = "127.0.0.1", port = 53 } },
    timeout_ns = Clock.seconds(1) })
  assert(none == nil and why.message == "Invalid argument", tostring(why))
  local listed, listed_why = Net.lookup("example.test", Dns.TXT,
    { servers = { { host = "127.0.0.1,127.0.0.2", port = 53 } } })
  assert(listed == nil and listed_why.message == "Invalid argument", tostring(listed_why))
end
