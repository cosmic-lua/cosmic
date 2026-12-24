--- A program that dials names through a resolv.conf of the test's own
--- (cosmic/net_dial_search_domain_test.tl): it serves DNS at
--- 127.0.0.1:5353, where only the names under corp.example.test exist, each
--- at 127.0.0.1, then prints for each word whether its dial reached a
--- listener there, or for `mx:NAME` the name's mail server, and last the
--- names asked for. Test support.

local Clock = require("cosmic.clock")
local Dns = require("cosmic.dns")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")

--- Dials each name of `argv`, or looks its mail server up.
local function main(argv: {string}): integer
  Poll.run(function()
    local server = assert(Net.datagram(Net.udp("127.0.0.1", 5353)))
    local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local asked: mut {string: boolean} = {}

    local function answer(data: string): string
      local query = assert(Dns.decode(data))
      local question = assert(query.questions[1])
      asked[question.name] = true
      local known = question.name:find("%.corp%.example%.test$") ~= nil
      local answers: mut {Dns.Record} = {}
      if known and question.type == Dns.A then
        answers[1] = { name = question.name, type = Dns.A, class = Dns.IN, cache_flush = false, ttl_seconds = 60,
          address = "127.0.0.1" }
      elseif known and question.type == Dns.MX then
        answers[1] = { name = question.name, type = Dns.MX, class = Dns.IN, cache_flush = false, ttl_seconds = 60,
          mx = { preference = 10, exchange = "mail.test" } }
      end
      local reply: Dns.Message = { ...Dns.reply(query), authoritative = true, recursion_available = true,
        rcode = if known then 0 else 3 end, answers = answers }
      return (assert(Dns.encode(reply)))
    end

    local serving = Poll.spawn(function()
      while true do
        local packet, why = server:receive()
        if packet == nil then
          if why.kind == "cancelled" then return end
          error(why.message)
        end
        assert(server:send(answer(packet.data), packet.address))
      end
    end)
    for _, name in ipairs(argv) do
      local mail = name:match("^mx:(.*)$")
      if mail ~= nil then
        local found, why = Net.lookup(mail, Dns.MX, { timeout_ns = Clock.seconds(20) })
        print(name .. ": " .. (if found == nil then why.message else assert(found[1]!.mx).exchange end))
        continue
      end
      local conn, why = Net.dial(name, assert(listener.address.port), { timeout_ns = Clock.seconds(20) })
      if conn == nil then
        print(name .. ": " .. why.message)
      else
        print(name .. ": reached " .. assert(assert(conn:peer()).host))
        assert(conn:close())
      end
    end
    local names: mut {string} = {}
    for name in pairs(asked) do
      names[#names + 1] = name
    end
    table.sort(names)
    print("asked " .. table.concat(names, " "))
    serving:cancel()
    assert(server:close())
    assert(listener:close())
  end)
  return 0
end

return main
