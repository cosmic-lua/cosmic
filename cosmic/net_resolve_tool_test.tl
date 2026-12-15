--- Net.resolve against a name server of the test's own. A lookup holds
--- its thread until it gets a response, so it runs in a process of its own
--- (this program, standalone), and this one is the server on a loopback
--- port, which responds with canned records and sees each query as sent.

local Child = require("cosmic.child")
local Env = require("cosmic.env")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local _ = require("cosmic.net") -- in the closure: the scripts require it
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Udp = require("internal.build.udp_fixture")
local _ = require("internal.build.standalone")

--- The program itself, which runs the lookup; only a server on the loopback
--- can respond.
Test.policy{ profiles = { "cosmic" }, loopback = { "127.0.0.1" } }

local TYPE_A <const> = 1
local TYPE_AAAA <const> = 28

--- One answer record.
local record Record
  type: integer
  data: string
end

--- How the server responds to a query for `name` of type `qtype`: nil
--- sends nothing, else a response code and its records.
local record Reply
  rcode: integer
  records: {Record}
  --- When set, the response ends with `chain` as the owner of
  --- `chain_record`: a name that is only compression pointers, each to the
  --- one before and the first to the question's name.
  chain?: integer
  chain_record?: Record
end

local function v4(a: integer, b: integer, c: integer, d: integer): Record
  return { type = TYPE_A, data = string.char(a, b, c, d) }
end

local function v6(a: integer, b: integer, c: integer, d: integer,
                  e: integer, f: integer, g: integer, h: integer): Record
  return { type = TYPE_AAAA, data = string.pack(">I2I2I2I2I2I2I2I2", a, b, c, d, e, f, g, h) }
end

--- The name and type a query asks, or nil for a message that is none.
local function question(query: string): string?, integer, integer
  local labels: mut {string} = {}
  local at = 13
  while true do
    local size = query:byte(at)
    if size == nil then return nil, 0, 0 end
    if size == 0 then break end
    labels[#labels + 1] = query:sub(at + 1, at + size)
    at = at + size + 1
  end
  local qtype = string.unpack(">I2", query, at + 1)
  return table.concat(labels, "."), qtype, at + 4
end

--- The response to `query` that says `reply`.
local function response(query: string, reply: Reply, question_end: integer): string
  local id = string.unpack(">I2", query)
  local records = reply.records
  local chain = reply.chain
  local parts: mut {string} = {
    string.pack(">I2I2I2I2I2I2", id, 0x8180 | reply.rcode, 1, #records + (chain and 2 or 0), 0, 0),
    query:sub(13, question_end),
  }
  local offset = question_end
  for _, record in ipairs(records) do
    parts[#parts + 1] = string.pack(">I2I2I2I4s2", 0xC00C, record.type, 1, 60, record.data)
    offset = offset + 12 + #record.data
  end
  if chain then
    -- The pointers sit in the data of a record of a type c-ares keeps raw,
    -- after its 12 bytes of header, so that none is read as a record.
    local first = offset + 12
    local pointers: mut {string} = {}
    for i = 0, chain - 1 do
      local target = 12
      if i > 0 then target = first + 2 * (i - 1) end
      pointers[#pointers + 1] = string.pack(">I2", 0xC000 | target)
    end
    parts[#parts + 1] = string.pack(">I2I2I2I4s2", 0xC00C, 0xFF00, 1, 60, table.concat(pointers))
    local tail = assert(reply.chain_record)
    parts[#parts + 1] = string.pack(">I2I2I2I4s2", 0xC000 | (first + 2 * (chain - 1)),
      tail.type, 1, 60, tail.data)
  end
  return table.concat(parts)
end

--- Prints what [`Net.resolve`] made of argv: the name, the port of the
--- server (or "" for the system's), the timeout in milliseconds, and
--- "complete" for [`Net.ResolveOptions.complete`].
local SCRIPT <const> = [[
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
return function(argv: {string}): integer
  local timeout_ns = Clock.ms(assert(math.tointeger(argv[3])))
  local port = argv[2] or ""
  local complete = argv[4] == "complete"
  local opts: Net.ResolveOptions = { timeout_ns = timeout_ns, complete = complete }
  if port ~= "" then
    opts = { timeout_ns = timeout_ns, complete = complete,
      servers = { { host = "127.0.0.1", port = assert(math.tointeger(port)) } } }
  end
  local found, why = Net.resolve(argv[1] or "", opts)
  local lines: mut {string} = {}
  for _, resolved in ipairs(found or {}) do lines[#lines + 1] = resolved.family .. " " .. resolved.address end
  table.sort(lines)
  if found == nil then lines = { "error " .. tostring(why) } end
  local _, _ = Fs.put(Fs.stdout, table.concat(lines, "\n"))
  return 0
end
]]

--- The same under a guard that a SIGINT, sent once the server has seen
--- a query, ends the wait of: prints what the lookup returned.
local GUARDED <const> = [[
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Signal = require("cosmic.signal")
return function(argv: {string}): integer
  local guard = assert(Signal.guard())
  local found, why = Net.resolve(argv[1] or "",
    { servers = { { host = "127.0.0.1", port = assert(math.tointeger(argv[2])) } } })
  local _, _ = Fs.put(Fs.stdout, if found == nil then "error " .. tostring(why) else "found" end)
  assert(guard:release())
  return 0
end
]]

--- What `Net.resolve(name)` returns, as the lines the child printed,
--- against a server that responds to each query as `serve` says, and the
--- "type name" of each query the server saw.
local function lookup(tmp: string, name: string, timeout_ms: integer,
                      serve: function(string, integer): Reply?,
                      guarded?: boolean, complete?: boolean, env?: {string:string}): {string}, {string}
  local script = tmp .. "/resolve.tl"
  assert(Fs.write(script, if guarded == true then GUARDED else SCRIPT end))
  local server <close> = assert(Udp.bind("127.0.0.1", 0))
  local started = Test.cosmic({ "--standalone", script, name,
    tostring(server.address.port), tostring(timeout_ms), if complete == true then "complete" else "" end },
    { stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60), env = env })
  local child <close> = assert(Child.start(started.argv, started.options))
  local seen: mut {string} = {}
  local result: Child.Result?
  while result == nil do
    local state = assert(child:try_wait())
    if state.finished then
      result = state.result
    else
      local packet, why = Udp.receive(server, Clock.ms(20))
      if packet ~= nil then
        local asked, qtype, question_end = question(packet.data)
        assert(asked ~= nil, "a malformed query")
        seen[#seen + 1] = tostring(qtype) .. " " .. asked
        if guarded == true and #seen == 1 then assert(child:stop(sys.SIGINT)) end
        local reply = serve(asked, qtype)
        if reply ~= nil then
          assert(Udp.send(server, response(packet.data, reply, question_end), packet.address))
        end
      else
        assert(why == Poll.TIMEOUT, why)
      end
    end
  end
  local finished = assert(result)
  assert(finished.code == 0, tostring(finished.code) .. " " .. tostring(finished.stderr))
  local lines: mut {string} = {}
  for line in ((finished.stdout or "") .. "\n"):gmatch("([^\n]*)\n") do
    lines[#lines + 1] = line
  end
  table.sort(seen)
  return lines, seen
end

local function test_every_address_of_both_families_is_answered_unfiltered(tmp: string)
  local lines, seen = lookup(tmp, "many.example.test", 20000, function(_: string, qtype: integer): Reply
    if qtype == TYPE_A then
      return { rcode = 0, records = { v4(10, 0, 0, 1), v4(127, 0, 0, 1), v4(169, 254, 169, 254), v4(93, 184, 216, 34) } }
    end
    return { rcode = 0, records = { v6(0, 0, 0, 0, 0, 0, 0, 1), v6(0x2606, 0x2800, 0x220, 1, 0x248, 0x1893, 0x25c8, 0x1946),
      v6(0xfe80, 0, 0, 0, 0, 0, 0, 1) } }
  end)
  assert(table.concat(lines, ",") == table.concat({
    "ipv4 10.0.0.1", "ipv4 127.0.0.1", "ipv4 169.254.169.254", "ipv4 93.184.216.34",
    "ipv6 2606:2800:220:1:248:1893:25c8:1946", "ipv6 ::1", "ipv6 fe80::1",
  }, ","), table.concat(lines, ","))
  assert(table.concat(seen, ",") == "1 many.example.test,28 many.example.test", table.concat(seen, ","))
end

local function test_one_family_alone_is_answered_when_the_other_has_no_records(tmp: string)
  local lines = lookup(tmp, "v6only.example.test", 20000, function(_: string, qtype: integer): Reply
    if qtype == TYPE_A then return { rcode = 0, records = {} } end
    return { rcode = 0, records = { v6(0x2001, 0xdb8, 0, 0, 0, 0, 0, 5) } }
  end)
  assert(table.concat(lines, ",") == "ipv6 2001:db8::5", table.concat(lines, ","))
end

--- A lookup that names its servers reads none of the system's resolver
--- configuration: not resolv.conf, and not the variables c-ares would read
--- beside it -- `use-vc` would send the query over TCP, where this server
--- does not listen -- and the name is asked as written, under no search
--- domain, the host's own name's included. The sandbox's relay, granted
--- none of it, resolves this way.
local function test_a_lookup_with_its_own_servers_reads_no_system_configuration(tmp: string)
  local env = Env.all()
  env["LOCALDOMAIN"], env["RES_OPTIONS"] = "corp.example.test", "use-vc ndots:3"
  local lines, seen = lookup(tmp, "box", 20000, function(_: string, qtype: integer): Reply
    if qtype == TYPE_A then return { rcode = 0, records = { v4(192, 0, 2, 7) } } end
    return { rcode = 0, records = {} }
  end, false, false, env)
  assert(table.concat(lines, ",") == "ipv4 192.0.2.7", table.concat(lines, ","))
  assert(table.concat(seen, ",") == "1 box,28 box", table.concat(seen, ","))
end

local function test_a_name_that_does_not_exist_is_not_found(tmp: string)
  local lines = lookup(tmp, "missing.example.test", 20000, function(): Reply
    return { rcode = 3, records = {} }
  end)
  assert(lines[1] == "error name not found", lines[1])
end

local function test_a_name_with_no_address_says_so(tmp: string)
  local lines = lookup(tmp, "empty.example.test", 20000, function(): Reply
    return { rcode = 0, records = {} }
  end)
  assert(lines[1] == "error name has no address", lines[1])
end

local function test_a_failing_server_is_a_failure_not_an_answer(tmp: string)
  local lines = lookup(tmp, "broken.example.test", 20000, function(): Reply
    return { rcode = 2, records = {} }
  end)
  assert(lines[1] == "error name server failed", lines[1])
end

local function test_a_server_that_never_answers_times_out(tmp: string)
  local lines, seen = lookup(tmp, "silent.example.test", 400, function(): Reply? return nil end)
  assert(lines[1] == "error " .. Poll.TIMEOUT, lines[1])
  assert(#seen >= 1, "the server was never asked")
end

local function test_one_family_failing_leaves_the_addresses_of_the_other(tmp: string)
  local lines = lookup(tmp, "half.example.test", 20000, function(_: string, qtype: integer): Reply
    if qtype == TYPE_A then return { rcode = 0, records = { v4(192, 0, 2, 9) } } end
    return { rcode = 2, records = {} }
  end)
  assert(table.concat(lines, ",") == "ipv4 192.0.2.9", table.concat(lines, ","))
end

--- A complete lookup fails where one family's query failed, naming it,
--- but not where a family has no address or the name none.
local function test_a_complete_lookup_fails_naming_the_family_that_failed(tmp: string)
  local function serve(failing: integer): function(string, integer): Reply
    return function(_: string, qtype: integer): Reply
      if qtype == failing then return { rcode = 2, records = {} } end
      if qtype == TYPE_A then return { rcode = 0, records = { v4(192, 0, 2, 9) } } end
      return { rcode = 0, records = { v6(0x2001, 0xdb8, 0, 0, 0, 0, 0, 9) } }
    end
  end
  local v6_failed = lookup(tmp, "half.example.test", 20000, serve(TYPE_AAAA), false, true)
  assert(v6_failed[1] == "error the IPv6 lookup: name server failed", table.concat(v6_failed, ","))
  local v4_failed = lookup(tmp, "half.example.test", 20000, serve(TYPE_A), false, true)
  assert(v4_failed[1] == "error the IPv4 lookup: name server failed", table.concat(v4_failed, ","))
  local both = lookup(tmp, "both.example.test", 20000, serve(0), false, true)
  assert(table.concat(both, ",") == "ipv4 192.0.2.9,ipv6 2001:db8::9", table.concat(both, ","))
  local v6_only = lookup(tmp, "v6only.example.test", 20000, function(_: string, qtype: integer): Reply
    if qtype == TYPE_A then return { rcode = 0, records = {} } end
    return { rcode = 0, records = { v6(0x2001, 0xdb8, 0, 0, 0, 0, 0, 5) } }
  end, false, true)
  assert(table.concat(v6_only, ",") == "ipv6 2001:db8::5", table.concat(v6_only, ","))
  local missing = lookup(tmp, "missing.example.test", 20000, function(): Reply
    return { rcode = 3, records = {} }
  end, false, true)
  assert(missing[1] == "error name not found", missing[1])
  -- A failure is told from "no such name": the family that failed is named.
  local mixed = lookup(tmp, "mixed.example.test", 20000, function(_: string, qtype: integer): Reply
    if qtype == TYPE_A then return { rcode = 3, records = {} } end
    return { rcode = 2, records = {} }
  end, false, true)
  assert(mixed[1] == "error the IPv6 lookup: name server failed", mixed[1])
end

local function test_a_caught_signal_ends_a_lookup_that_waits(tmp: string)
  local lines = lookup(tmp, "stalled.example.test", 20000, function(): Reply? return nil end, true)
  assert(lines[1] == "error interrupted", lines[1])
end

--- CVE-2026-69184: a name of nothing but compression pointers never adds a
--- label, so only a bound on the jumps stops c-ares from walking a chain of
--- any length. 1.34.6 follows 200 of them and returns the address; the
--- reply is refused from 1.34.7 (at most 128 jumps) and the lookup fails.
local function test_a_name_of_two_hundred_compression_pointers_is_refused(tmp: string)
  local started = Clock.now_ns()
  local lines = lookup(tmp, "chain.example.test", 20000, function(_: string, qtype: integer): Reply
    if qtype == TYPE_A then
      return { rcode = 0, records = {}, chain = 200, chain_record = v4(192, 0, 2, 66) }
    end
    return { rcode = 0, records = {} }
  end)
  local first = lines[1] or ""
  assert(first:sub(1, 6) == "error ", table.concat(lines, ","))
  assert(Clock.now_ns() - started < Clock.seconds(15), "the lookup waited out its timeout")
end
