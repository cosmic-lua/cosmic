local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
local Testing = require("cosmic.clock.testing")
local Codec = require("cosmic.codec")
local Fixture = require("internal.build.relay_wire_fixture")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Relay = require("internal.cosmic.relay_server")
local type Route = require("internal.cosmic.relay_route")
local Test = require("cosmic.test")
local silent_fixture = require("internal.build.silent_fixture")
local await = require("internal.build.await_fixture").await

Test.policy{ loopback = { "127.0.0.1" } }

-- The relay is exercised against servers of the test's own on 127.0.0.1,
-- through a `connect` that stands in for Net.connect and records what it
-- was asked to connect to. Names resolve through a hosts file the test
-- writes.

--- The addresses a name resolves to in the test's hosts file: loopback
--- (which only a literal grant opens), and a name whose addresses mix a
--- private address with two public ones, which the `connect` below maps to
--- a server of the test's.
local HOSTS <const> = table.concat({
  "127.0.0.1 svc.test other.test direct.test a.example.test",
  "10.1.2.3 multi.test",
  "93.184.216.34 multi.test",
  "93.184.216.35 multi.test",
  "93.184.216.34 refused.test",
  "",
}, "\n")

--- A server of the test's own, and what it saw.
local record Origin
  address: Net.Address
  port: integer
  --- Every byte any connection sent it.
  mut received: string
  mut connections: integer
  --- Whether a connection ended what it sent.
  mut eof: boolean
  mut stop: function()
end

--- Starts a server on a port of its own that runs `handle` for each
--- connection it takes.
local function origin(handle: function(conn: Net.Conn, seen: Origin)): Origin
  local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local bound = listener.address.port
  assert(bound, "the listener is bound")
  local state: Origin = {
    address = listener.address, port = bound, received = "", connections = 0, eof = false,
    stop = function() end,
  }
  local acceptor = Poll.spawn(function()
    while true do
      local conn, _ = listener:accept()
      if conn == nil then
        return
      end
      state.connections = state.connections + 1
      Poll.spawn(function()
        handle(conn, state)
        local _, _ = conn:close()
      end)
    end
  end)
  state.stop = function()
    acceptor:cancel()
    local _, _ = listener:close()
  end
  return state
end

--- Reads `conn` until the end, noting what arrives in `seen`; false if it was a failure.
local function drain(conn: Net.Conn, seen: Origin, answer?: string)
  while true do
    local data, _ = conn:read()
    if data == nil or data == false then
      seen.eof = true
      return
    end
    seen.received = seen.received .. data
    if answer ~= nil then
      local _, _ = conn:write(answer)
    end
  end
end

local function echo(conn: Net.Conn, seen: Origin)
  while true do
    local data, _ = conn:read()
    if data == nil or data == false then
      seen.eof = true
      return
    end
    seen.received = seen.received .. data
    local _, _ = conn:write(data)
  end
end

--- Reads to the end of what the client sends, then writes "after-eof".
local function answers_after_eof(conn: Net.Conn, seen: Origin)
  drain(conn, seen)
  local _, _ = conn:write("after-eof")
end

--- Speaks, ends its own side, and goes on reading.
local function greets_then_half_closes(conn: Net.Conn, seen: Origin)
  local _, _ = conn:write("greet")
  local _, _ = conn:shutdown("write")
  drain(conn, seen)
end

--- A server-first protocol: a banner, then whatever the client sends.
local function banner(conn: Net.Conn, seen: Origin)
  local _, _ = conn:write("SSH-2.0-origin\r\n")
  drain(conn, seen)
end

local function listen_here(): Net.Listener
  local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  return listener
end

local record Options
  grants: {string}
  upstream?: Relay.Upstream
  timeouts?: Relay.Timeouts
  limits?: Relay.Limits
  tls_ports?: {integer}
  connect?: Relay.Connect
  resolve?: Net.ResolveOptions
  --- By an address a name resolves to, the port of the server it stands for.
  redirect?: {string: integer}
  own_addresses?: {string}
  token?: string
  --- Serve both protocols at one listener, as a relay on the host's
  --- loopback does: `http` and `socks` are then its one address.
  mixed?: boolean
  routed?: {string}
  route?: Relay.Route
  ask?: Relay.Ask
end

--- A running relay and what a test needs of it.
local record Rig
  http: Net.Address
  socks: Net.Address
  mut server: Relay.Serving
  --- The decision lines.
  log: mut {string}
  --- The connections `connect` was asked for, as "address:port".
  asked: mut {string}
  --- The timeouts `connect` was given.
  given: mut {integer}
  listeners: {Net.Listener}
end

--- Starts a relay in the calling task of a run, over the test's hosts file.
local function start(tmp: string, opts: Options): Rig
  local hosts = tmp .. "/hosts"
  assert(Fs.write(hosts, HOSTS))
  local http, socks, mixed: Net.Listener?, Net.Listener?, Net.Listener?
  local at_http, at_socks: Net.Address, Net.Address
  local listeners: {Net.Listener}
  if opts.mixed == true then
    mixed = listen_here()
    at_http, at_socks, listeners = mixed.address, mixed.address, { mixed }
  else
    http, socks = listen_here(), listen_here()
    at_http, at_socks, listeners = http.address, socks.address, { http, socks }
  end
  local rig: Rig = { http = at_http, socks = at_socks, listeners = listeners, log = {}, asked = {},
    given = {}, server = nil as Relay.Serving } -- checked: cast_refused
  local redirect = opts.redirect or {}
  local resolve: Net.ResolveOptions = opts.resolve or { hosts_file = hosts }
  local spec: Relay.Spec = {
    http = http, socks = socks, mixed = if mixed ~= nil then { mixed } else nil end, grants = opts.grants, upstream = opts.upstream,
    timeouts = opts.timeouts, limits = opts.limits, tls_ports = opts.tls_ports,
    resolve = resolve, own_addresses = opts.own_addresses, token = opts.token, routed = opts.routed, route = opts.route,
    ask = opts.ask,
    log = function(line: string)
      rig.log[#rig.log + 1] = line
    end,
    connect = opts.connect or function(_host: string, addresses: {string}, port: integer, timeout_ns: integer): Net.Conn?, string
      for _, address in ipairs(addresses) do
        table.insert(rig.asked, address .. ":" .. tostring(port))
      end
      rig.given[#rig.given + 1] = timeout_ns
      local address = Array.at(addresses, 1)
      local conn, why = Net.connect(Net.tcp(if redirect[address] ~= nil then "127.0.0.1" else address end,
        redirect[address] or port), { timeout_ns = timeout_ns })
      if conn == nil then return nil, tostring(why) end
      return conn, ""
    end,
  }
  rig.server = Relay.start(spec)
  return rig
end

--- Stops the relay and every server, and waits for their tasks.
local function finish(rig: Rig, ...: Origin)
  rig.server:stop()
  rig.server:wait()
  for _, listener in ipairs(rig.listeners) do
    local _, _ = listener:close()
  end
  for _, server in ipairs({ ... }) do
    server.stop()
  end
end

local function dial(address: Net.Address): Net.Conn
  local conn = assert(Net.connect(address, { timeout_ns = Clock.seconds(5) }))
  conn:set_timeout(Clock.seconds(5))
  return conn
end

--- Everything until the end of what `conn` sends.
local function read_all(conn: Net.Conn): string
  local out = ""
  while true do
    local data, _ = conn:read()
    if data == nil or data == false then
      return out
    end
    out = out .. data
  end
end

--- The head of a response, read a byte at a time so that none of what
--- follows it is taken.
local function read_head(conn: Net.Conn): string
  local out = ""
  while not out:find("\r\n\r\n", 1, true) do
    local data, why = conn:read(1)
    assert(data is string, "the connection ended before the head was whole: " .. tostring(why) .. " " .. out)
    out = out .. data
  end
  return out
end

--- Asks the relay's CONNECT listener for `target`: the connection and the
--- response head.
local function connect_to(rig: Rig, target: string, headers?: {string}): Net.Conn, string
  local conn = dial(rig.http)
  assert(conn:write(Fixture.connect(target, headers)))
  return conn, read_head(conn)
end

--- Asks the SOCKS listener for `host:port`: the connection and the reply code.
local function socks_to(rig: Rig, host: string, port: integer): Net.Conn, integer
  local conn = dial(rig.socks)
  assert(conn:write("\5\1\0"))
  assert(Fixture.read_exact(conn, 2) == "\5\0")
  assert(conn:write(Fixture.socks_request(1, 3, string.char(#host) .. host, port)))
  local reply = Fixture.read_exact(conn, 10)
  local code = reply:byte(2)
  assert(code, "the reply holds a code")
  return conn, code
end

--- The first line of a response head.
local function status_line(head: string): string
  local line = head:match("^[^\r\n]*")
  assert(line, "the pattern matches every string")
  return line
end

--- The decision lines that hold `text`.
local function lines_with(rig: Rig, text: string): {string}
  local out: mut {string} = {}
  for _, line in ipairs(rig.log) do
    if line:find(text, 1, true) then
      out[#out + 1] = line
    end
  end
  return out
end

local function test_a_granted_name_is_carried_both_ways_over_connect(tmp: string)
  Poll.run(function()
    local server = origin(echo)
    local port = server.port
    -- The name is granted, and loopback by its address too.
    local rig = start(tmp, { grants = { "svc.test:" .. tostring(port), "127.0.0.1:" .. tostring(port) } })
    local conn, head = connect_to(rig, "svc.test:" .. tostring(port))
    assert(status_line(head) == "HTTP/1.1 200 Connection established", head)
    assert(conn:write("hello "))
    assert(Fixture.read_exact(conn, 6) == "hello ")
    assert(conn:write("again"))
    assert(Fixture.read_exact(conn, 5) == "again")
    assert(rig.asked[1] == "127.0.0.1:" .. tostring(port) and #rig.asked == 1, table.concat(rig.asked, ","))
    assert(rig.given[1] == Clock.seconds(10), "the connect timeout is given to `connect`")
    assert(#lines_with(rig, "allowed via 127.0.0.1:" .. tostring(port)) == 1, table.concat(rig.log, "\n"))
    local _, _ = conn:close()
    await("the tunnel to close", function(): boolean return rig.server:stats().open == 0 end)
    assert(server.received == "hello again", server.received)
    finish(rig, server)
  end)
end

local function test_a_granted_name_is_carried_both_ways_over_socks5(tmp: string)
  Poll.run(function()
    local server = origin(echo)
    local port = server.port
    local rig = start(tmp, { grants = { "svc.test:" .. tostring(port), "127.0.0.1:" .. tostring(port) } })
    local conn, code = socks_to(rig, "svc.test", port)
    assert(code == 0, code)
    assert(conn:write("socks"))
    assert(Fixture.read_exact(conn, 5) == "socks")
    -- An address request, as a client that resolved by itself would send it, is a literal.
    local direct = dial(rig.socks)
    assert(direct:write("\5\1\0"))
    assert(Fixture.read_exact(direct, 2) == "\5\0")
    assert(direct:write(Fixture.socks_request(1, 1, "\127\0\0\1", port)))
    assert(Fixture.read_exact(direct, 10):byte(2) == 0, "a literal grant opens the address")
    assert(direct:write("direct"))
    assert(Fixture.read_exact(direct, 6) == "direct")
    local _, _ = conn:close()
    local _, _ = direct:close()
    finish(rig, server)
  end)
end

local function test_a_name_resolving_to_loopback_is_refused_unless_literally_granted(tmp: string)
  Poll.run(function()
    local server = origin(echo)
    local port = server.port
    local rig = start(tmp, { grants = { "svc.test:" .. tostring(port) } })
    local conn, head = connect_to(rig, "svc.test:" .. tostring(port))
    local line = status_line(head)
    assert(line:find("^HTTP/1.1 403 "), line)
    assert(line:find("127.0.0.1 is a loopback address: grant it literally with --connect 127.0.0.1:" .. tostring(port), 1, true), line)
    assert(#rig.asked == 0, "no connection was made")
    local _, _ = conn:close()
    -- The same through SOCKS5: not allowed, whose reply carries no text.
    local socks, code = socks_to(rig, "svc.test", port)
    assert(code == 2, code)
    local _, _ = socks:close()
    assert(#lines_with(rig, "grant it literally with --connect 127.0.0.1:" .. tostring(port)) == 2, table.concat(rig.log, "\n"))
    assert(server.connections == 0, "the server was never reached")
    finish(rig, server)
  end)
end

local function test_a_name_is_matched_to_the_grants_before_it_is_resolved(tmp: string)
  Poll.run(function()
    local server = origin(echo)
    local port = server.port
    local rig = start(tmp, { grants = { "svc.test:" .. tostring(port), "127.0.0.1:" .. tostring(port) } })
    -- Neither name is in the hosts file: resolving either would say so.
    local record Case
      target: string
      says: string
    end
    local cases: {Case} = {
      { target = "ungranted.test:" .. tostring(port), says = "not granted: --connect ungranted.test:" .. tostring(port) },
      { target = "svc.test:" .. tostring((port % 60000 + 1)), says = "not granted: --connect svc.test:" .. tostring((port % 60000 + 1)) },
      { target = "sub.svc.test:" .. tostring(port), says = "not granted: --connect sub.svc.test:" .. tostring(port) },
    }
    for _, case in ipairs(cases) do
      local conn, head = connect_to(rig, case.target)
      local line = status_line(head)
      assert(line:find("^HTTP/1.1 403 ") and line:find(case.says, 1, true), line)
      assert(not line:find("resolve", 1, true), line)
      local _, _ = conn:close()
    end
    -- The host as the reader canonicalises it: case and a trailing dot are not another name.
    local conn, head = connect_to(rig, "SVC.Test.:" .. tostring(port))
    assert(status_line(head):find("^HTTP/1.1 200 "), head)
    local _, _ = conn:close()
    assert(#rig.asked == 1)
    finish(rig, server)
  end)
end

local function test_a_wildcard_host_grants_names_but_never_addresses(tmp: string)
  Poll.run(function()
    local server = origin(echo)
    local port = server.port
    local rig = start(tmp, { grants = { "*:" .. tostring(port), "*.example.test:" .. tostring(port) } })
    -- Any name passes the grants, so what it resolves to is judged: loopback is refused.
    local conn, head = connect_to(rig, "other.test:" .. tostring(port))
    local line = status_line(head)
    assert(line:find("^HTTP/1.1 403 ") and line:find("is a loopback address", 1, true), line)
    local _, _ = conn:close()
    -- A literal, which "*" does not grant.
    local literal, answer = connect_to(rig, "127.0.0.1:" .. tostring(port))
    assert(status_line(answer):find("not granted: --connect 127.0.0.1:" .. tostring(port), 1, true), answer)
    local _, _ = literal:close()
    -- A pattern is no grant; the relay says so once, at its start.
    assert(#lines_with(rig, "\"*.example.test:" .. tostring(port) .. "\" opens nothing") == 1, table.concat(rig.log, "\n"))
    local pattern, refused = connect_to(rig, "a.example.test:" .. tostring(port))
    assert(status_line(refused):find("is a loopback address", 1, true), refused)
    local _, _ = pattern:close()
    finish(rig, server)
  end)
end

local function test_an_ip_literal_is_refused_unless_a_grant_names_it_literally(tmp: string)
  Poll.run(function()
    local server = origin(echo)
    local port = server.port
    local rig = start(tmp, { grants = { "svc.test:" .. tostring(port), "*:*", "93.184.216.34:443" },
      redirect = { ["93.184.216.34"] = port } })
    local refused: {string} = {
      "127.0.0.1:" .. tostring(port), "[::1]:" .. tostring(port), "93.184.216.35:443", "93.184.216.34:80", "[2001:db8::1]:443",
    }
    for _, target in ipairs(refused) do
      local conn, head = connect_to(rig, target)
      local line = status_line(head)
      assert(line:find("^HTTP/1.1 403 ") and line:find("not granted: --connect " .. target, 1, true), line)
      assert(line:find("granted literally", 1, true), line)
      local _, _ = conn:close()
    end
    assert(#rig.asked == 0, table.concat(rig.asked, ","))
    -- A public address, but one a grant names with its port.
    local conn, head = connect_to(rig, "93.184.216.34:443")
    assert(status_line(head):find("^HTTP/1.1 200 "), "the grant passes: " .. head)
    assert(rig.asked[1] == "93.184.216.34:443", table.concat(rig.asked, ","))
    local _, _ = conn:close()
    finish(rig, server)
  end)
end

local function test_an_ip_literal_a_grant_names_is_connected(tmp: string)
  Poll.run(function()
    local server = origin(echo)
    local port = server.port
    local rig = start(tmp, { grants = { "127.0.0.1:" .. tostring(port) } })
    local conn, head = connect_to(rig, "127.0.0.1:" .. tostring(port))
    assert(status_line(head):find("^HTTP/1.1 200 "), head)
    assert(conn:write("literal"))
    assert(Fixture.read_exact(conn, 7) == "literal")
    local _, _ = conn:close()
    -- The grant is of its own port: the same address on another is refused.
    local other, answer = connect_to(rig, "127.0.0.1:" .. tostring((port % 60000 + 1)))
    assert(status_line(answer):find("^HTTP/1.1 403 "), answer)
    local _, _ = other:close()
    finish(rig, server)
  end)
end

local function test_a_name_connects_to_its_allowed_answers_alone(tmp: string)
  Poll.run(function()
    local server = origin(echo)
    local port = server.port
    local rig = start(tmp, { grants = { "multi.test:" .. tostring(port) },
      redirect = { ["93.184.216.34"] = port, ["93.184.216.35"] = port } })
    local conn, head = connect_to(rig, "multi.test:" .. tostring(port))
    assert(status_line(head):find("^HTTP/1.1 200 "), head)
    assert(conn:write("mixed"))
    assert(Fixture.read_exact(conn, 5) == "mixed")
    -- Only the public addresses are given to `connect`, never the private one.
    table.sort(rig.asked)
    assert(table.concat(rig.asked, ",") == ("93.184.216.34:%d,93.184.216.35:%d"):format(port, port), table.concat(rig.asked, ","))
    -- The log names the address reached.
    assert(#lines_with(rig, "allowed via 127.0.0.1:" .. tostring(port)) == 1, table.concat(rig.log, "\n"))
    local _, _ = conn:close()
    finish(rig, server)
  end)
end

local function contains(list: {string}, value: string): boolean
  for _, item in ipairs(list) do
    if item == value then return true end
  end
  return false
end

local function test_a_name_whose_first_address_fails_connects_to_the_next(tmp: string)
  Poll.run(function()
    local server = origin(echo)
    local port = server.port
    local rig = start(tmp, { grants = { "multi.test:" .. tostring(port) },
      connect = function(host: string, addresses: {string}, at: integer, timeout_ns: integer): Net.Conn?, string
        assert(#addresses == 2, "the addresses of a name go to one `connect`")
        -- Nothing listens at the first, or this host has no IPv6.
        return Relay.dial(host, { "::1", "127.0.0.1" }, at, timeout_ns)
      end })
    local conn, head = connect_to(rig, "multi.test:" .. tostring(port))
    assert(status_line(head):find("^HTTP/1.1 200 "), head)
    assert(conn:write("second"))
    assert(Fixture.read_exact(conn, 6) == "second")
    assert(#lines_with(rig, "allowed via 127.0.0.1:" .. tostring(port)) == 1, table.concat(rig.log, "\n"))
    local _, _ = conn:close()
    finish(rig, server)
  end)
end

--- The failure names each address, and its status is the reason's, not one
--- read out of the name the program chose.
local function test_a_name_none_of_whose_addresses_answer_is_refused_once_naming_each(tmp: string)
  Poll.run(function()
    local reason = "93.184.216.34: Connection refused; 93.184.216.35: Connection refused"
    local calls = 0
    local rig = start(tmp, { grants = { "multi.test:80", "refused.test:80" },
      connect = function(host: string, addresses: {string}, port: integer, _timeout_ns: integer): Net.Conn?, string
        calls = calls + 1
        assert(not contains(addresses, "10.1.2.3"), table.concat(addresses, ","))
        return nil, host .. ":" .. tostring(port) .. ": " .. reason
      end })
    local conn, head = connect_to(rig, "multi.test:80")
    local line = status_line(head)
    assert(line:find("^HTTP/1.1 502 ") and line:find("could not connect to multi.test:80: " .. reason, 1, true), line)
    local _, _ = conn:close()
    local socks, code = socks_to(rig, "multi.test", 80)
    assert(code == 5 and calls == 2, code)
    local _, _ = socks:close()
    reason = "93.184.216.34: No route to host"
    local other, other_code = socks_to(rig, "refused.test", 80)
    assert(other_code == 4, other_code)
    local _, _ = other:close()
    finish(rig)
  end)
end

--- One timeout bounds the race of all the addresses, however many do not
--- answer.
local function test_the_connect_timeout_bounds_every_address_together()
  local held: mut {function()} = {}
  local silent = silent_fixture.silent_or_skip(held)
  local port = assert(silent.port)
  local time <close> = Testing.hold()
  local none, why = Relay.dial("multi.test", { "127.0.0.1", "127.0.0.1", "127.0.0.1" }, port, Clock.ms(600))
  assert(time:passed() == Clock.ms(600), "the dial ended at another time: " .. tostring(time:passed()))
  assert(none == nil and why == "multi.test:" .. tostring(port) .. ": " .. Poll.TIMEOUT, why)
  silent_fixture.close_all(held)
end

local function test_the_hosts_own_addresses_are_never_connected_to(tmp: string)
  Poll.run(function()
    local server = origin(echo)
    local port = server.port
    local rig = start(tmp, { grants = { "multi.test:" .. tostring(port) }, own_addresses = { "93.184.216.34", "::ffff:93.184.216.35" },
      redirect = { ["93.184.216.34"] = port, ["93.184.216.35"] = port } })
    local conn, head = connect_to(rig, "multi.test:" .. tostring(port))
    local line = status_line(head)
    assert(line:find("^HTTP/1.1 403 ") and line:find("one of this host's own addresses", 1, true), line)
    assert(#rig.asked == 0, table.concat(rig.asked, ","))
    local _, _ = conn:close()
    finish(rig, server)
  end)
end

local function test_a_name_that_does_not_resolve_is_unreachable(tmp: string)
  Poll.run(function()
    local rig = start(tmp, { grants = { "nowhere.test:80" },
      -- A server that is closed: the query is refused at once.
      resolve = { hosts_file = tmp .. "/hosts", servers = { { host = "127.0.0.1", port = 9 } } } })
    local conn, head = connect_to(rig, "nowhere.test:80")
    local line = status_line(head)
    assert(line:find("^HTTP/1.1 502 ") and line:find("could not resolve nowhere.test", 1, true), line)
    local _, _ = conn:close()
    local socks, code = socks_to(rig, "nowhere.test", 80)
    assert(code == 4, code)
    local _, _ = socks:close()
    finish(rig)
  end)
end

local function test_a_lookup_that_is_not_answered_times_out(tmp: string)
  local time <close> = Testing.hold()
  Poll.run(function()
    -- A socket nothing reads: the query is sent and never gets a reply.
    local silent = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
    local silent_port = silent.address.port
    assert(silent_port, "the socket is bound")
    local rig = start(tmp, { grants = { "slow.test:80" }, timeouts = { resolve = Clock.ms(200) },
      resolve = { hosts_file = tmp .. "/hosts", servers = { { host = "127.0.0.1", port = silent_port } } } })
    local conn, head = connect_to(rig, "slow.test:80")
    local line = status_line(head)
    assert(line:find("^HTTP/1.1 504 ") and line:find("resolving slow.test timed out after 200 milliseconds", 1, true), line)
    local _, _ = conn:close()
    local socks, code = socks_to(rig, "slow.test", 80)
    assert(code == 6, code)
    assert(time:passed() == Clock.ms(2 * 200), tostring(time:passed()))
    local _, _ = socks:close()
    local _, _ = silent:close()
    finish(rig)
  end)
end

--- A lookup that gets no reply holds up its own connection alone: a tunnel
--- to a literal address is opened and carries bytes meanwhile, and the
--- relay stops without waiting for the lookup's time.
local function test_a_lookup_that_is_not_answered_stalls_only_its_own_connection(tmp: string)
  Poll.run(function()
    local silent = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
    local silent_port = silent.address.port
    assert(silent_port, "the socket is bound")
    local server = origin(echo)
    local port = server.port
    local rig = start(tmp, { grants = { "slow.test:80", "127.0.0.1:" .. tostring(port) },
      timeouts = { resolve = Clock.seconds(2) },
      resolve = { hosts_file = tmp .. "/hosts", servers = { { host = "127.0.0.1", port = silent_port } } } })
    local slow_answered: boolean = false
    local waiting = Poll.spawn(function()
      local conn = dial(rig.http)
      assert(conn:write(Fixture.connect("slow.test:80")))
      -- The relay replies, or its stop ends the connection.
      local _, _ = conn:read(1)
      slow_answered = true
      local _, _ = conn:close()
    end)
    -- Let the lookup start, then use the relay for something else.
    assert(Clock.sleep(Clock.ms(100)))
    local conn, head = connect_to(rig, "127.0.0.1:" .. tostring(port))
    assert(status_line(head):find("^HTTP/1.1 200 "), head)
    assert(conn:write("meanwhile"))
    assert(Fixture.read_exact(conn, 9) == "meanwhile")
    -- The lookup lasts its 2 s, so a tunnel that waited behind it would be answered only after the lookup ended:
    -- the first connection still waiting is the proof, whatever the host's speed.
    assert(not slow_answered, "a tunnel waited behind another connection's lookup")
    -- The relay stops while the lookup is pending, and does not wait it out.
    local _, _ = conn:close()
    local stopping = Clock.monotonic_ns()
    finish(rig, server)
    local stopped = (Clock.monotonic_ns() - stopping) // 1000000
    assert(stopped < 1500, "the relay took " .. tostring(stopped) .. " ms to stop with a lookup pending")
    waiting:cancel()
    local _, _ = silent:close()
  end)
end

--- The lookup's own deadline still ends it, with the 504 that says so,
--- while another connection's lookup gets its reply at once.
local function test_a_lookup_out_of_time_is_refused_while_another_is_answered(tmp: string)
  local _time <close> = Testing.hold()
  Poll.run(function()
    local silent = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
    local silent_port = silent.address.port
    assert(silent_port, "the socket is bound")
    local server = origin(echo)
    local port = server.port
    local rig = start(tmp, { grants = { "slow.test:80", "svc.test:" .. tostring(port), "127.0.0.1:" .. tostring(port) },
      timeouts = { resolve = Clock.ms(300) },
      resolve = { hosts_file = tmp .. "/hosts", servers = { { host = "127.0.0.1", port = silent_port } } } })
    local head: string = ""
    local waiting = Poll.spawn(function()
      local conn, answer = connect_to(rig, "slow.test:80")
      head = answer
      local _, _ = conn:close()
    end)
    -- A name the hosts file resolves needs no server.
    local conn, answer = connect_to(rig, "svc.test:" .. tostring(port))
    assert(status_line(answer):find("^HTTP/1.1 200 "), answer)
    assert(conn:write("hosts"))
    assert(Fixture.read_exact(conn, 5) == "hosts")
    assert(head == "", "the slow lookup ended before its time")
    await("the head", function(): boolean return head ~= "" end)
    local line = status_line(head)
    assert(line:find("^HTTP/1.1 504 ") and line:find("resolving slow.test timed out after 300 milliseconds", 1, true), line)
    assert(waiting:join())
    local _, _ = conn:close()
    local _, _ = silent:close()
    finish(rig, server)
  end)
end

local function test_a_connection_that_fails_or_times_out_says_which(tmp: string)
  Poll.run(function()
    local port = 4000
    local outcome = "Connection refused"
    local rig = start(tmp, { grants = { "127.0.0.1:" .. tostring(port) },
      timeouts = { connect = Clock.ms(750) },
      connect = function(_host: string, _addresses: {string}, _port: integer, timeout_ns: integer): Net.Conn?, string
        assert(timeout_ns == Clock.ms(750), "the connect timeout reaches `connect`")
        assert(Clock.sleep(Clock.ms(5)))
        return nil, outcome
      end })
    local record Case
      outcome: string
      pattern: string
      status: integer
      reply: integer
    end
    local cases: {Case} = {
      { outcome = "Connection refused", pattern = "^HTTP/1.1 502 ", status = 502, reply = 5 },
      { outcome = Poll.TIMEOUT, pattern = "^HTTP/1.1 504 ", status = 504, reply = 6 },
      { outcome = "Network is unreachable", pattern = "^HTTP/1.1 502 ", status = 502, reply = 3 },
      { outcome = "No route to host", pattern = "^HTTP/1.1 502 ", status = 502, reply = 4 },
    }
    for _, case in ipairs(cases) do
      outcome = case.outcome
      local conn, head = connect_to(rig, "127.0.0.1:" .. tostring(port))
      local line = status_line(head)
      assert(line:find(case.pattern) and line:find("could not connect to 127.0.0.1:" .. tostring(port) .. ": " .. case.outcome, 1, true), line)
      local _, _ = conn:close()
      local socks = dial(rig.socks)
      assert(socks:write("\5\1\0"))
      assert(Fixture.read_exact(socks, 2) == "\5\0")
      assert(socks:write(Fixture.socks_request(1, 1, "\127\0\0\1", port)))
      assert(Fixture.read_exact(socks, 10):byte(2) == case.reply, case.outcome)
      local _, _ = socks:close()
    end
    finish(rig)
  end)
end

local function test_an_sni_that_differs_from_the_host_is_refused(tmp: string)
  Poll.run(function()
    local server = origin(function(conn: Net.Conn, seen: Origin)
      drain(conn, seen, "ack")
    end)
    local port = server.port
    local rig = start(tmp, { grants = { "svc.test:" .. tostring(port), "127.0.0.1:" .. tostring(port) } })
    local conn = connect_to(rig, "svc.test:" .. tostring(port))
    assert(conn:write(Fixture.records(Fixture.hello({ name = "evil.test" }))))
    -- A TLS alert, and then nothing: the connection is closed.
    local told = read_all(conn)
    assert(told == "\21\3\3\0\2\2\40", ("%q"):format(told))
    assert(server.received == "", "no byte of the hello reached the server")
    assert(#lines_with(rig, "refused a ClientHello naming evil.test for a connection to svc.test:" .. tostring(port)) == 1,
      table.concat(rig.log, "\n"))
    local last_line = assert(rig.log[#rig.log], "expected a log line")
    assert(last_line:find("grant --connect evil.test:<port>", 1, true) ~= nil, last_line)
    local _, _ = conn:close()
    -- The matching name, in any case, goes through whole.
    local hello = Fixture.records(Fixture.hello({ name = "SVC.test" }))
    local same = connect_to(rig, "svc.test:" .. tostring(port))
    assert(same:write(hello))
    assert(Fixture.read_exact(same, 3) == "ack")
    assert(server.received == hello, "the hello arrived unchanged")
    local _, _ = same:close()
    finish(rig, server)
  end)
end

local function test_a_hello_split_across_writes_is_judged_whole(tmp: string)
  Poll.run(function()
    local server = origin(function(conn: Net.Conn, seen: Origin)
      drain(conn, seen, "ack")
    end)
    local port = server.port
    local rig = start(tmp, { grants = { "svc.test:" .. tostring(port), "127.0.0.1:" .. tostring(port) } })
    local hello = Fixture.records(Fixture.hello({ name = "svc.test" }), { 40 })
    local conn = connect_to(rig, "svc.test:" .. tostring(port))
    assert(conn:write(hello:sub(1, 3)))
    assert(Clock.sleep(Clock.ms(30)))
    assert(server.received == "", "nothing is passed on while the hello is incomplete")
    assert(conn:write(hello:sub(4)))
    assert(Fixture.read_exact(conn, 3) == "ack")
    assert(server.received == hello)
    local _, _ = conn:close()
    -- And bytes that follow the hello in the same write go with it.
    local followed = connect_to(rig, "svc.test:" .. tostring(port))
    assert(followed:write(hello .. "more"))
    assert(Fixture.read_exact(followed, 3) == "ack")
    assert(server.received == hello .. hello .. "more")
    local _, _ = followed:close()
    finish(rig, server)
  end)
end

local function test_an_encrypted_client_hello_is_refused(tmp: string)
  Poll.run(function()
    local server = origin(function(conn: Net.Conn, seen: Origin)
      drain(conn, seen)
    end)
    local port = server.port
    local rig = start(tmp, { grants = { "svc.test:" .. tostring(port), "127.0.0.1:" .. tostring(port) } })
    for _, kind in ipairs({ 0xfe0d, 0xffce }) do
      local conn = connect_to(rig, "svc.test:" .. tostring(port))
      local hello = Fixture.hello({ name = "svc.test", extra = { Fixture.extension(kind, "\0\1\2") } })
      assert(conn:write(Fixture.records(hello)))
      assert(read_all(conn) == "\21\3\3\0\2\2\40")
      local _, _ = conn:close()
    end
    assert(server.received == "")
    local lines = lines_with(rig, "encrypted server name (ECH or ESNI)")
    assert(#lines == 2 and lines[1]:find("turn Encrypted Client Hello off in the client", 1, true) ~= nil, table.concat(rig.log, "\n"))
    finish(rig, server)
  end)
end

local function test_a_malformed_hello_is_refused(tmp: string)
  Poll.run(function()
    local server = origin(function(conn: Net.Conn, seen: Origin)
      drain(conn, seen)
    end)
    local port = server.port
    local grants = { "svc.test:" .. tostring(port), "127.0.0.1:" .. tostring(port) }
    local function refuses(rig: Rig, bytes: string)
      local conn = connect_to(rig, "svc.test:" .. tostring(port))
      assert(conn:write(bytes))
      assert(read_all(conn) == "\21\3\3\0\2\2\40")
      local _, _ = conn:close()
      assert(#lines_with(rig, "refused a malformed TLS ClientHello") == 1, table.concat(rig.log, "\n"))
      assert(server.received == "")
    end
    local strict = start(tmp, { grants = grants, tls_ports = { port } })
    -- A record longer than TLS allows.
    refuses(strict, "\22\3\1\64\1\1")
    finish(strict)
    -- Off a TLS port too where some server reads it: a record of a version no TLS has.
    local open = start(tmp, { grants = grants })
    refuses(open, Fixture.records(Fixture.hello({ name = "evil.test" }), nil, 0x0901))
    finish(open, server)
  end)
end

--- A message of a protocol that is not TLS whose first bytes look like a
--- hello's record passes on a port that is not TLS's, and a hello behind it
--- is refused as behind any other bytes.
local function test_a_message_that_begins_like_a_hello_passes(tmp: string)
  Poll.run(function()
    local server = origin(function(conn: Net.Conn, seen: Origin)
      drain(conn, seen)
    end)
    local port = server.port
    local rig = start(tmp, { grants = { "svc.test:" .. tostring(port), "127.0.0.1:" .. tostring(port) } })
    local conn = connect_to(rig, "svc.test:" .. tostring(port))
    local message = Fixture.mongodb(278, 65800)
    assert(conn:write(message))
    await("the server to receive the message", function(): boolean
      return #server.received == #message
    end)
    assert(server.received == message)
    assert(#lines_with(rig, "refused") == 0, table.concat(rig.log, "\n"))
    local _, _ = conn:close()
    -- A whole record that begins like a hello, and then a hello.
    local hidden = connect_to(rig, "svc.test:" .. tostring(port))
    assert(hidden:write("\22\3\1\0\40\1\0\0\0" .. ("x"):rep(36) .. Fixture.records(Fixture.hello({ name = "evil.test" }))))
    assert(read_all(hidden) == "\21\3\3\0\2\2\40")
    assert(server.received == message)
    local _, _ = hidden:close()
    finish(rig, server)
  end)
end

local function test_a_hello_with_no_name_is_refused_on_a_tls_port_only(tmp: string)
  Poll.run(function()
    local server = origin(function(conn: Net.Conn, seen: Origin)
      drain(conn, seen, "ack")
    end)
    local port = server.port
    local nameless = Fixture.records(Fixture.hello())
    -- The default TLS ports are 443 and 853: this one is not, and a nameless hello passes.
    local plain = start(tmp, { grants = { "svc.test:" .. tostring(port), "127.0.0.1:" .. tostring(port) } })
    local open = connect_to(plain, "svc.test:" .. tostring(port))
    assert(open:write(nameless))
    assert(Fixture.read_exact(open, 3) == "ack")
    local _, _ = open:close()
    finish(plain)
    -- Named a TLS port, the same hello is refused.
    local strict = start(tmp, { grants = { "svc.test:" .. tostring(port), "127.0.0.1:" .. tostring(port) }, tls_ports = { port } })
    local conn = connect_to(strict, "svc.test:" .. tostring(port))
    assert(conn:write(nameless))
    assert(read_all(conn) == "\21\3\3\0\2\2\40")
    assert(#lines_with(strict, "no server name on a TLS port") == 1, table.concat(strict.log, "\n"))
    local _, _ = conn:close()
    -- An SSLv2-format hello carries no name either.
    local v2 = connect_to(strict, "svc.test:" .. tostring(port))
    assert(v2:write("\128\46\1\3\1\0\21\0\0\0\16" .. string.rep("\1", 37)))
    assert(read_all(v2) == "\21\3\3\0\2\2\40")
    assert(#lines_with(strict, "refused an SSLv2-format ClientHello on a TLS port") == 1, table.concat(strict.log, "\n"))
    local _, _ = v2:close()
    -- A connection to an address names no host to match: a nameless hello is what it sends.
    local literal = connect_to(strict, "127.0.0.1:" .. tostring(port))
    assert(literal:write(nameless))
    assert(Fixture.read_exact(literal, 3) == "ack")
    local _, _ = literal:close()
    finish(strict, server)
  end)
end

local function test_a_hello_naming_a_host_for_an_address_is_refused(tmp: string)
  Poll.run(function()
    local server = origin(function(conn: Net.Conn, seen: Origin)
      drain(conn, seen)
    end)
    local port = server.port
    local rig = start(tmp, { grants = { "127.0.0.1:" .. tostring(port) } })
    local conn = connect_to(rig, "127.0.0.1:" .. tostring(port))
    assert(conn:write(Fixture.records(Fixture.hello({ name = "svc.test" }))))
    assert(read_all(conn) == "\21\3\3\0\2\2\40")
    assert(#lines_with(rig, "naming svc.test for a connection to the address 127.0.0.1:" .. tostring(port)) == 1, table.concat(rig.log, "\n"))
    local _, _ = conn:close()
    finish(rig, server)
  end)
end

local function test_bytes_that_are_not_tls_pass_on_any_port(tmp: string)
  Poll.run(function()
    local server = origin(banner)
    local port = server.port
    -- Even where the port is named a TLS one: the first bytes are not a hello.
    local rig = start(tmp, { grants = { "svc.test:" .. tostring(port), "127.0.0.1:" .. tostring(port) }, tls_ports = { port } })
    local conn = connect_to(rig, "svc.test:" .. tostring(port))
    -- A server that speaks first is not waited on for the client's hello.
    assert(Fixture.read_exact(conn, 16) == "SSH-2.0-origin\r\n")
    assert(conn:write("SSH-2.0-client\r\n"))
    assert(Clock.sleep(Clock.ms(30)))
    assert(server.received == "SSH-2.0-client\r\n", server.received)
    assert(conn:write("and plain bytes " .. ("\22\3\1"):rep(3)))
    await("the server to receive the bytes", function(): boolean return #server.received > 16 end)
    assert(#lines_with(rig, "refused") == 0, table.concat(rig.log, "\n"))
    local _, _ = conn:close()
    -- The first bytes the client sends are read as a hello, whenever they come.
    local late = connect_to(rig, "svc.test:" .. tostring(port))
    assert(Fixture.read_exact(late, 16) == "SSH-2.0-origin\r\n")
    assert(late:write(Fixture.records(Fixture.hello({ name = "evil.test" }))))
    assert(read_all(late) == "\21\3\3\0\2\2\40")
    local _, _ = late:close()
    finish(rig, server)
  end)
end

--- Records first, then a hello naming another host: a server may skip them,
--- so the relay refuses the hello rather than pass it unread as part of what
--- is not TLS, also where the records were passed on before the hello came.
local function test_a_hello_behind_other_records_is_refused(tmp: string)
  Poll.run(function()
    local server = origin(function(conn: Net.Conn, seen: Origin)
      drain(conn, seen)
    end)
    local port = server.port
    local rig = start(tmp, { grants = { "svc.test:" .. tostring(port), "127.0.0.1:" .. tostring(port) } })
    local hello = Fixture.records(Fixture.hello({ name = "evil.test" }))
    for i, before in ipairs({ "\21\3\1\0\2\1\90", "\21\4\1\0\2\1\90", "\25\0\0\0\0" }) do
      local conn = connect_to(rig, "svc.test:" .. tostring(port))
      assert(conn:write(before .. hello))
      assert(read_all(conn) == "\21\3\3\0\2\2\40")
      assert(#lines_with(rig, "refused a hidden TLS ClientHello") == i, table.concat(rig.log, "\n"))
      assert(server.received == "", server.received)
      local _, _ = conn:close()
    end
    local late = connect_to(rig, "svc.test:" .. tostring(port))
    assert(late:write("\25\0\0\0\2x"))
    await("the server to receive the first bytes", function(): boolean
      return #server.received == 6
    end)
    assert(late:write("y" .. hello))
    assert(read_all(late) == "\21\3\3\0\2\2\40")
    assert(#lines_with(rig, "refused a hidden TLS ClientHello") == 4, table.concat(rig.log, "\n"))
    assert(server.received == "\25\0\0\0\2x", server.received)
    local _, _ = late:close()
    finish(rig, server)
  end)
end

--- A second hello, which a server that sent a HelloRetryRequest reads, goes
--- through where it names the host asked for, and is refused where it does not.
local function test_a_second_hello_is_held_to_the_same_name(tmp: string)
  Poll.run(function()
    local server = origin(function(conn: Net.Conn, seen: Origin)
      drain(conn, seen)
    end)
    local port = server.port
    local rig = start(tmp, { grants = { "svc.test:" .. tostring(port), "127.0.0.1:" .. tostring(port) } })
    local hello = Fixture.records(Fixture.hello({ name = "svc.test" }))
    local other = Fixture.records(Fixture.hello({ name = "evil.test" }))
    -- In one write with the first, the refusal keeps both back.
    local once = connect_to(rig, "svc.test:" .. tostring(port))
    assert(once:write(hello .. other))
    assert(read_all(once) == "\21\3\3\0\2\2\40")
    assert(server.received == "", server.received)
    local _, _ = once:close()
    local conn = connect_to(rig, "svc.test:" .. tostring(port))
    local passed = hello .. "\20\3\3\0\1\1" .. hello
    assert(conn:write(hello))
    assert(conn:write(passed:sub(#hello + 1)))
    await("the server to receive both hellos", function(): boolean
      return #server.received == #passed
    end)
    assert(conn:write(other))
    assert(read_all(conn) == "\21\3\3\0\2\2\40")
    assert(server.received == passed, "nothing of the last hello reached the server")
    assert(#lines_with(rig, "refused what follows the first TLS ClientHello: it names evil.test, " ..
        "and the first named svc.test") == 2, table.concat(rig.log, "\n"))
    local _, _ = conn:close()
    finish(rig, server)
  end)
end

--- A binary message whose length prefix reads as a TLS record's header
--- (788, a change_cipher_spec's, and 790, a handshake's, little end first) is passed
--- on whole.
local function test_a_message_that_begins_like_a_tls_record_is_passed_on(tmp: string)
  Poll.run(function()
    local server = origin(echo)
    local target = "127.0.0.1:" .. tostring(server.port)
    local rig = start(tmp, { grants = { target } })
    for _, length in ipairs({ 788, 790 }) do
      local conn = connect_to(rig, target)
      local message = string.pack("<I4I4I4I4", length, 2, 0, 2013) .. ("\0"):rep(length - 16)
      assert(conn:write(message))
      assert(Fixture.read_exact(conn, length) == message)
      assert(#lines_with(rig, "refused") == 0, table.concat(rig.log, "\n"))
      local _, _ = conn:close()
    end
    finish(rig, server)
  end)
end

--- Bytes too few to say whether they begin a hello are held; a program
--- that then ends its side has them passed on before the half-close.
local function test_bytes_held_for_the_hello_check_are_passed_on_at_a_half_close(tmp: string)
  Poll.run(function()
    for _, held in ipairs({ "\22\3\1", "\22\3\1\0\5", "\x80\x2e" }) do
      local server = origin(answers_after_eof)
      local target = "127.0.0.1:" .. tostring(server.port)
      local rig = start(tmp, { grants = { target } })
      local conn = connect_to(rig, target)
      assert(conn:write(held))
      assert(conn:shutdown("write"))
      assert(read_all(conn) == "after-eof")
      assert(server.received == held and server.eof, ("%q"):format(server.received))
      assert(#lines_with(rig, "refused") == 0, table.concat(rig.log, "\n"))
      local _, _ = conn:close()
      finish(rig, server)
    end
  end)
end

--- A hello the program ends before it is whole is refused, not passed on
--- unjudged: what came may name another host.
local function test_a_hello_cut_short_by_a_half_close_is_refused(tmp: string)
  Poll.run(function()
    local server = origin(function(conn: Net.Conn, seen: Origin)
      drain(conn, seen)
    end)
    local target = "svc.test:" .. tostring(server.port)
    local rig = start(tmp, { grants = { target, "127.0.0.1:" .. tostring(server.port) } })
    local conn = connect_to(rig, target)
    local hello = Fixture.records(Fixture.hello({ name = "evil.test" }))
    assert(conn:write(hello:sub(1, #hello - 1)))
    assert(conn:shutdown("write"))
    assert(read_all(conn) == "\21\3\3\0\2\2\40")
    assert(#lines_with(rig, "the bytes ended before the ClientHello did") == 1, table.concat(rig.log, "\n"))
    assert(server.received == "", server.received)
    local _, _ = conn:close()
    finish(rig, server)
  end)
end

local function test_a_client_that_waits_for_a_server_that_speaks_first_is_not_timed_out(tmp: string)
  local _time <close> = Testing.hold()
  Poll.run(function()
    local server = origin(banner)
    local rig = start(tmp, { grants = { "127.0.0.1:" .. tostring(server.port) }, timeouts = { head = Clock.ms(150) } })
    local conn = connect_to(rig, "127.0.0.1:" .. tostring(server.port))
    assert(Fixture.read_exact(conn, 16) == "SSH-2.0-origin\r\n")
    -- Silent for longer than the head timeout, as a client waiting on a prompt is.
    assert(Clock.sleep(Clock.ms(450)))
    assert(rig.server:stats().open == 1, "still open")
    assert(conn:write("SSH-2.0-client\r\n"))
    await("the client's greeting", function(): boolean
      return server.received == "SSH-2.0-client\r\n"
    end)
    assert(#lines_with(rig, "refused") == 0 and #lines_with(rig, "closed") == 0, table.concat(rig.log, "\n"))
    -- The clock starts at the first byte of a hello that then stops.
    local late = connect_to(rig, "127.0.0.1:" .. tostring(server.port))
    assert(Clock.sleep(Clock.ms(300)))
    assert(late:write(Fixture.records(Fixture.hello({})):sub(1, 10)))
    assert(read_all(late):find("\21\3\3", 1, true) == 17, "a hello that stops is refused (after the banner)")
    local _, _ = conn:close()
    finish(rig, server)
  end)
end

local function test_a_hello_sent_with_the_request_is_judged_and_passed(tmp: string)
  Poll.run(function()
    local server = origin(function(conn: Net.Conn, seen: Origin)
      drain(conn, seen, "ack")
    end)
    local port = server.port
    local rig = start(tmp, { grants = { "svc.test:" .. tostring(port), "127.0.0.1:" .. tostring(port) } })
    local hello = Fixture.records(Fixture.hello({ name = "svc.test" }))
    local pipelined = dial(rig.http)
    assert(pipelined:write(Fixture.connect("svc.test:" .. tostring(port)) .. hello))
    assert(status_line(read_head(pipelined)):find("^HTTP/1.1 200 "))
    assert(Fixture.read_exact(pipelined, 3) == "ack")
    assert(server.received == hello)
    local _, _ = pipelined:close()
    local bad = dial(rig.http)
    assert(bad:write(Fixture.connect("svc.test:" .. tostring(port)) .. Fixture.records(Fixture.hello({ name = "evil.test" }))))
    assert(status_line(read_head(bad)):find("^HTTP/1.1 200 "))
    assert(read_all(bad) == "\21\3\3\0\2\2\40")
    assert(server.received == hello, "nothing of the refused hello arrived")
    local _, _ = bad:close()
    -- SOCKS5: the request and the hello in one write after the greeting.
    local socks = dial(rig.socks)
    assert(socks:write("\5\1\0"))
    assert(Fixture.read_exact(socks, 2) == "\5\0")
    assert(socks:write(Fixture.socks_request(1, 3, "\8svc.test", port) .. hello))
    assert(Fixture.read_exact(socks, 10):byte(2) == 0)
    assert(Fixture.read_exact(socks, 3) == "ack")
    local _, _ = socks:close()
    finish(rig, server)
  end)
end

local function test_a_grant_whose_port_is_not_a_plain_decimal_opens_nothing(tmp: string)
  Poll.run(function()
    local server = origin(echo)
    local port = server.port
    local bad = { "svc.test:0x" .. ("%x"):format(port), "svc.test:1e2", "svc.test:80.0", "svc.test:0", "svc.test:00",
      "svc.test:080", "svc.test:65536", "svc.test:+80", "svc.test:99999999", "::1:80", "2001:db8::1:443" }
    local rig = start(tmp, { grants = bad })
    assert(#lines_with(rig, "opens nothing") == #bad, table.concat(rig.log, "\n"))
    for _, target in ipairs({ "svc.test:80", "svc.test:" .. tostring(port), "svc.test:100", "svc.test:1" }) do
      local conn, head = connect_to(rig, target)
      assert(status_line(head):find("^HTTP/1.1 403 .*not granted"), head)
      local _, _ = conn:close()
    end
    finish(rig, server)
  end)
end

local function test_a_connection_made_after_stop_is_closed(tmp: string)
  local _time <close> = Testing.hold()
  Poll.run(function()
    local server = origin(echo)
    local rig = start(tmp, { grants = { "127.0.0.1:" .. tostring(server.port) },
      connect = function(host: string, addresses: {string}, port: integer, timeout_ns: integer): Net.Conn?, string
        assert(Clock.sleep(Clock.ms(150)))
        return Relay.dial(host, addresses, port, timeout_ns)
      end })
    local conn = dial(rig.http)
    assert(conn:write(Fixture.connect("127.0.0.1:" .. tostring(server.port))))
    assert(Clock.sleep(Clock.ms(40)))
    rig.server:stop()
    await("the connection", function(): boolean return server.connections == 1 end)
    rig.server:wait()
    await("the end of input", function(): boolean return server.eof end)
    local data, _ = conn:read()
    assert(data == nil or data == false, "no reply to a connection made after stop")
    local _, _ = conn:close()
    finish(rig, server)
  end)
end

local function test_each_side_ending_what_it_sends_is_passed_on(tmp: string)
  Poll.run(function()
    local seen = origin(answers_after_eof)
    local greeter = origin(greets_then_half_closes)
    local rig = start(tmp, { grants = { "127.0.0.1:" .. tostring(seen.port), "127.0.0.1:" .. tostring(greeter.port) } })
    -- The program ends first: the server sees the end, and can still reply.
    local conn = connect_to(rig, "127.0.0.1:" .. tostring(seen.port))
    assert(conn:write("ping"))
    assert(conn:shutdown("write"))
    assert(read_all(conn) == "after-eof")
    assert(seen.received == "ping" and seen.eof, "the server saw the program's end")
    local _, _ = conn:close()
    -- The server ends first: the program reads the end, and can still send.
    local other = connect_to(rig, "127.0.0.1:" .. tostring(greeter.port))
    assert(Fixture.read_exact(other, 5) == "greet")
    local data, _ = other:read()
    assert(data == false, "the end of what the server sends")
    assert(other:write("late"))
    assert(other:shutdown("write"))
    await("the greeter's end of input", function(): boolean return greeter.eof end)
    assert(greeter.received == "late", greeter.received)
    local _, _ = other:close()
    finish(rig, seen, greeter)
  end)
end

local function test_a_tunnel_nothing_moves_in_ends_at_the_idle_timeout(tmp: string)
  local _time <close> = Testing.hold()
  Poll.run(function()
    local server = origin(echo)
    local rig = start(tmp, { grants = { "127.0.0.1:" .. tostring(server.port) }, timeouts = { idle = Clock.ms(250) } })
    local conn = connect_to(rig, "127.0.0.1:" .. tostring(server.port))
    local started = Clock.monotonic_ns()
    -- Bytes keep it open past the timeout.
    for _ = 1, 4 do
      assert(Clock.sleep(Clock.ms(100)))
      assert(conn:write("x"))
      assert(Fixture.read_exact(conn, 1) == "x")
    end
    assert(Clock.monotonic_ns() - started == Clock.ms(400))
    -- Then none do.
    local data, _ = conn:read()
    assert(data == nil or data == false, "the relay ended the idle tunnel")
    assert(Clock.monotonic_ns() - started == Clock.ms(400 + 250), "the tunnel did not end at its idle timeout: " .. tostring(Clock.monotonic_ns() - started))
    -- The relay closes the tunnel first and writes its line once both
    -- directions have stopped.
    await("the idle tunnel to be closed", function(): boolean
      return #lines_with(rig, "closed: idle for 250 milliseconds") > 0
    end)
    assert(#lines_with(rig, "closed: idle for 250 milliseconds") == 1, table.concat(rig.log, "\n"))
    local _, _ = conn:close()
    finish(rig, server)
  end)
end

local function test_a_request_that_is_not_finished_is_refused_at_the_head_timeout(tmp: string)
  local time <close> = Testing.hold()
  Poll.run(function()
    local rig = start(tmp, { grants = { "svc.test:80" }, timeouts = { head = Clock.ms(150) } })
    local conn = dial(rig.http)
    assert(conn:write("CONNECT svc.test:80 HT"))
    local head = read_head(conn)
    assert(status_line(head):find("^HTTP/1.1 408 request not received within 150 milliseconds"), head)
    local _, _ = conn:close()
    local silent = dial(rig.socks)
    assert(silent:write("\5\1"))
    assert(read_all(silent) == "", "a SOCKS client that does not finish is closed")
    assert(#lines_with(rig, "request not received within 150 milliseconds") == 2, table.concat(rig.log, "\n"))
    assert(time:passed() == Clock.ms(2 * 150), tostring(time:passed()))
    local _, _ = silent:close()
    finish(rig)
  end)
end

local function test_a_hello_that_is_not_finished_is_refused_at_the_head_timeout(tmp: string)
  local time <close> = Testing.hold()
  Poll.run(function()
    local server = origin(function(conn: Net.Conn, seen: Origin)
      drain(conn, seen)
    end)
    local rig = start(tmp, { grants = { "127.0.0.1:" .. tostring(server.port) }, timeouts = { head = Clock.ms(150) } })
    local conn = connect_to(rig, "127.0.0.1:" .. tostring(server.port))
    local hello = Fixture.records(Fixture.hello({}))
    assert(conn:write(hello:sub(1, 10)))
    assert(read_all(conn) == "\21\3\3\0\2\2\40")
    assert(#lines_with(rig, "ClientHello not complete within 150 milliseconds") == 1, table.concat(rig.log, "\n"))
    assert(server.received == "")
    assert(time:passed() == Clock.ms(150), tostring(time:passed()))
    local _, _ = conn:close()
    finish(rig, server)
  end)
end

local function test_too_many_open_connections_are_refused_saying_so(tmp: string)
  Poll.run(function()
    local server = origin(echo)
    local grants = { "127.0.0.1:" .. tostring(server.port) }
    local rig = start(tmp, { grants = grants, limits = { connections = 1 } })
    local first = connect_to(rig, "127.0.0.1:" .. tostring(server.port))
    local second, head = connect_to(rig, "127.0.0.1:" .. tostring(server.port))
    local line = status_line(head)
    assert(line:find("^HTTP/1.1 503 ") and line:find("too many open connections: at most 1 at once", 1, true), line)
    local _, _ = second:close()
    local socks, code = socks_to(rig, "svc.test", server.port)
    assert(code == 1, "a general failure for the SOCKS5 client: " .. tostring(code))
    local _, _ = socks:close()
    assert(#lines_with(rig, "too many open connections") == 2, table.concat(rig.log, "\n"))
    -- Room again once the first is closed.
    local _, _ = first:close()
    await("the tunnel to close", function(): boolean return rig.server:stats().open == 0 end)
    local again, answer = connect_to(rig, "127.0.0.1:" .. tostring(server.port))
    assert(status_line(answer):find("^HTTP/1.1 200 "), answer)
    local _, _ = again:close()
    assert(rig.server:stats().refused == 2)
    finish(rig, server)
  end)
end

local function test_connections_past_the_total_are_refused_saying_so(tmp: string)
  Poll.run(function()
    local server = origin(echo)
    local rig = start(tmp, { grants = { "127.0.0.1:" .. tostring(server.port) }, limits = { total = 2 } })
    for _ = 1, 2 do
      local conn, head = connect_to(rig, "127.0.0.1:" .. tostring(server.port))
      assert(status_line(head):find("^HTTP/1.1 200 "), head)
      local _, _ = conn:close()
    end
    local conn, head = connect_to(rig, "127.0.0.1:" .. tostring(server.port))
    local line = status_line(head)
    assert(line:find("^HTTP/1.1 503 ") and line:find("connection budget spent: this sandbox's relay serves at most 2 connections", 1, true), line)
    local _, _ = conn:close()
    assert(rig.server:stats().accepted == 3)
    finish(rig, server)
  end)
end

local function test_a_request_head_past_the_cap_is_refused_saying_so(tmp: string)
  Poll.run(function()
    local rig = start(tmp, { grants = { "127.0.0.1:80" }, limits = { header_bytes = 64 } })
    local conn = dial(rig.http)
    assert(conn:write(Fixture.connect("127.0.0.1:80", { "X: " .. ("a"):rep(200) })))
    local head = read_head(conn)
    assert(status_line(head):find("^HTTP/1.1 431 request head longer than 64 bytes %(the relay's cap%)"), head)
    local _, _ = conn:close()
    -- A head that fits is read.
    local fits, answer = connect_to(rig, "127.0.0.1:80")
    assert(not status_line(answer):find("431"), answer)
    local _, _ = fits:close()
    finish(rig)
  end)
end

--- A server that is a CONNECT proxy: it notes the request it is sent,
--- replies with `status`, and for a 200 serves the tunnel by echoing.
local record Proxy
  mut head: string
  server: Origin
end

local function proxy(status: string, answer?: string, closes?: boolean): Proxy
  local state: Proxy?
  local server = origin(function(conn: Net.Conn, seen: Origin)
    local text = ""
    while not text:find("\r\n\r\n", 1, true) do
      local data, _ = conn:read()
      if data == nil or data == false then
        return
      end
      text = text .. data
    end
    assert(state, "the proxy is made before it is dialled").head = text
    if answer ~= nil then
      -- The answer as given, and the connection held open after it unless it `closes`.
      local _, _ = conn:write(answer)
      if closes ~= true then local _, _ = conn:read() end
      return
    end
    if status ~= "200" then
      local _, _ = conn:write("HTTP/1.1 " .. status .. "\r\nContent-Length: 0\r\n\r\n")
      return
    end
    local _, _ = conn:write("HTTP/1.1 200 Connection established\r\n\r\n")
    echo(conn, seen)
  end)
  state = { head = "", server = server }
  return state
end

local function test_a_connect_goes_through_the_upstream_proxy_which_resolves(tmp: string)
  Poll.run(function()
    local through = proxy("200")
    local up: Relay.Upstream = {
      host = "127.0.0.1", port = through.server.port, authorization = "Basic dTpw", no_proxy = { "direct.test" },
      addresses = { "127.0.0.1" },
    }
    local grants = { "api.test:443", "direct.test:9", "a.localhost:443", "ip6-localhost:443",
      "localhost.localdomain:443" }
    local rig = start(tmp, { grants = grants, upstream = up })
    assert(#lines_with(rig, "upstream proxy 127.0.0.1:" .. tostring(through.server.port) ..
        ": the proxy resolves names itself, so the relay's address checks do not apply") == 1,
      table.concat(rig.log, "\n"))
    -- The name is in no hosts file: the upstream is the one that resolves it.
    local conn, head = connect_to(rig, "api.test:443")
    assert(status_line(head) == "HTTP/1.1 200 Connection established", head)
    assert(conn:write("tunnelled"))
    assert(Fixture.read_exact(conn, 9) == "tunnelled")
    assert(through.head:find("^CONNECT api.test:443 HTTP/1.1\r\nHost: api.test:443\r\nProxy%-Authorization: Basic dTpw\r\n\r\n"),
      through.head)
    assert(rig.asked[1] == "127.0.0.1:" .. tostring(through.server.port) and #rig.asked == 1, table.concat(rig.asked, ","))
    assert(#lines_with(rig, "allowed through the upstream proxy") == 1, table.concat(rig.log, "\n"))
    local _, _ = conn:close()
    -- The name checks apply first: an ungranted name never reaches the upstream.
    local before = through.server.connections
    local refused, answer = connect_to(rig, "evil.test:443")
    assert(status_line(answer):find("^HTTP/1.1 403 .*not granted: %-%-connect evil.test:443"), answer)
    local _, _ = refused:close()
    assert(through.server.connections == before)
    -- A host no_proxy names is reached directly, and resolved and checked here: loopback, so refused.
    local direct, refusal = connect_to(rig, "direct.test:9")
    assert(status_line(refusal):find("^HTTP/1.1 403 .*is a loopback address"), refusal)
    local _, _ = direct:close()
    -- The upstream's own address needs no grant, and the program is not granted it.
    local literal, ok = connect_to(rig, "127.0.0.1:" .. tostring(through.server.port))
    assert(status_line(ok):find("^HTTP/1.1 403 .*not granted: %-%-connect 127.0.0.1:" .. tostring(through.server.port)), ok)
    local _, _ = literal:close()
    -- A name for the proxy's own host is not the sandbox's to ask for.
    for _, name in ipairs({ "a.localhost", "ip6-localhost", "localhost.localdomain" }) do
      local named, local_answer = connect_to(rig, name .. ":443")
      assert(status_line(local_answer):find("^HTTP/1.1 403 .*is not relayed through the upstream proxy"),
        name .. ": " .. local_answer)
      local _, _ = named:close()
    end
    finish(rig, through.server)
  end)
end

--- Reads one request head, then replies `ok` and closes, as an origin that is asked to close does.
local function answers_once(conn: Net.Conn, seen: Origin)
  while not seen.received:find("\r\n\r\n", 1, true) do
    local data, _ = conn:read()
    if data == nil or data == false then return end
    seen.received = seen.received .. data
  end
  local _, _ = conn:write("HTTP/1.1 200 OK\r\nConnection: keep-alive\r\nContent-Length: 2\r\n\r\nok")
end

--- A plain request to an absolute http:// URL, as curl or Python sends one through an http proxy, reaches a granted
--- target with the head the origin reads, and the origin's reply comes back as it sent it; one to a target nothing
--- grants is refused as a CONNECT to it is.
local function test_a_plain_request_to_a_granted_url_is_passed_on(tmp: string)
  Poll.run(function()
    local server = origin(answers_once)
    local port = tostring(server.port)
    local rig = start(tmp, { grants = { "svc.test:" .. port, "127.0.0.1:" .. port } })
    local conn = dial(rig.http)
    assert(conn:write("GET http://svc.test:" .. port .. "/x?y=1 HTTP/1.1\r\nHost: evil.test\r\n" ..
        "Proxy-Connection: keep-alive\r\nAccept: */*\r\n\r\n"))
    local reply = read_all(conn)
    -- The origin said keep-alive; the program is told the connection closes, so it asks no other target down it.
    assert(reply == "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok", reply)
    assert(server.received == "GET /x?y=1 HTTP/1.1\r\nHost: svc.test:" .. port ..
        "\r\nAccept: */*\r\nConnection: close\r\n\r\n", server.received)
    assert(#lines_with(rig, "#1 http svc.test:" .. port .. ": allowed via 127.0.0.1:" .. port) == 1,
      table.concat(rig.log, "\n"))
    local _, _ = conn:close()
    local refused = dial(rig.http)
    assert(refused:write("GET http://evil.test:" .. port .. "/ HTTP/1.1\r\n\r\n"))
    local head = read_head(refused)
    assert(status_line(head):find("^HTTP/1.1 403 not granted: %-%-connect evil.test:" .. port), head)
    local _, _ = refused:close()
    assert(server.connections == 1, tostring(server.connections))
    finish(rig, server)
  end)
end

--- A plain request goes through the upstream proxy as a CONNECT to its URL's target, and the origin is sent its head.
local function test_a_plain_request_goes_through_the_upstream_proxy_as_a_connect(tmp: string)
  Poll.run(function()
    local through = proxy("200")
    local up: Relay.Upstream = { host = "127.0.0.1", port = through.server.port, no_proxy = {}, addresses = { "127.0.0.1" } }
    local rig = start(tmp, { grants = { "api.test:80" }, upstream = up })
    local conn = dial(rig.http)
    assert(conn:write("GET http://api.test/ HTTP/1.1\r\n\r\n"))
    local want = "GET / HTTP/1.1\r\nHost: api.test\r\nConnection: close\r\n\r\n"
    -- The upstream echoes, which is no HTTP response: the relay passes the head on, and ends the reply.
    await("the bytes to come through", function(): boolean
      return through.server.received == want
    end)
    assert(read_all(conn) == "")
    assert(through.head:find("^CONNECT api.test:80 HTTP/1.1\r\nHost: api.test:80\r\n\r\n"), through.head)
    local _, _ = conn:close()
    finish(rig, through.server)
  end)
end

--- An upstream proxy named by its numeric address is reached with no
--- lookup.
local function test_a_numeric_upstream_is_reached_with_no_lookup(tmp: string)
  Poll.run(function()
    local through = proxy("200")
    local up: Relay.Upstream = { host = "127.0.0.1", port = through.server.port, no_proxy = {}, addresses = { "127.0.0.1" } }
    local rig = start(tmp, { grants = { "api.test:443" }, upstream = up })
    local conn, head = connect_to(rig, "api.test:443")
    assert(status_line(head) == "HTTP/1.1 200 Connection established", head)
    assert(conn:write("tunnelled"))
    assert(Fixture.read_exact(conn, 9) == "tunnelled")
    local _, _ = conn:close()
    finish(rig, through.server)
  end)
end

local function test_the_upstreams_own_address_needs_no_grant_and_is_the_programs_to_ask_for_only_if_granted(tmp: string)
  Poll.run(function()
    local through = proxy("200")
    local up: Relay.Upstream = { host = "127.0.0.1", port = through.server.port, no_proxy = {}, addresses = { "127.0.0.1" } }
    local rig = start(tmp, { grants = { "api.test:443", "localhost:443" }, upstream = up })
    local conn, head = connect_to(rig, "api.test:443")
    assert(status_line(head):find("^HTTP/1.1 200 "), head)
    local _, _ = conn:close()
    -- Without the upstream a name is judged by what it resolves to: loopback is refused.
    local local_name, answer = connect_to(rig, "localhost:443")
    assert(status_line(answer):find("^HTTP/1.1 403 .*is not relayed through the upstream proxy"), answer)
    assert(through.server.connections == 1)
    local _, _ = local_name:close()
    finish(rig, through.server)
  end)
end

local function test_an_upstream_proxys_addresses_all_go_to_connect(tmp: string)
  Poll.run(function()
    local through = proxy("200")
    local asked: mut {string} = {}
    local up: Relay.Upstream = { host = "proxy.test", port = through.server.port, no_proxy = {},
      addresses = { "192.0.2.1", "127.0.0.1" } }
    local rig = start(tmp, { grants = { "api.test:443" }, upstream = up,
      connect = function(host: string, addresses: {string}, port: integer, timeout_ns: integer): Net.Conn?, string
        asked[#asked + 1] = host .. " " .. table.concat(addresses, ",")
        return Relay.dial(host, { "127.0.0.1" }, port, timeout_ns)
      end })
    local conn, head = connect_to(rig, "api.test:443")
    assert(status_line(head) == "HTTP/1.1 200 Connection established", head)
    assert(conn:write("proxied"))
    assert(Fixture.read_exact(conn, 7) == "proxied")
    assert(table.concat(asked, ";") == "proxy.test 192.0.2.1,127.0.0.1", table.concat(asked, ","))
    local _, _ = conn:close()
    finish(rig, through.server)
  end)
end

--- A proxy's name that resolves to a metadata or an unspecified address is
--- not connected there, IPv4-mapped or not; one https_proxy gives as that
--- address is.
local function test_an_upstream_whose_name_resolves_to_a_metadata_address_is_refused(tmp: string)
  for number, case in ipairs({ { "proxy.test", "169.254.169.254" }, { "proxy.test", "0.0.0.0" },
      { "proxy.test", "::ffff:169.254.169.254" }, { "169.254.169.254", "169.254.169.254" } }) do
    local host, address = case[1]!, case[2]!
    local dir = tmp .. "/" .. tostring(number)
    assert(Fs.mkdirs(dir))
    Poll.run(function()
      local asked: mut {string} = {}
      local up: Relay.Upstream = { host = host, port = 3128, no_proxy = {}, addresses = { address } }
      local rig = start(dir, { grants = { "api.test:443" }, upstream = up,
        connect = function(_host: string, addresses: {string}, _port: integer, _timeout_ns: integer): Net.Conn?, string
          asked[#asked + 1] = table.concat(addresses, ",")
          return nil, "Connection refused"
        end })
      local conn, head = connect_to(rig, "api.test:443")
      local line = status_line(head)
      if host == address then
        assert(line:find("^HTTP/1.1 502 ") and #asked == 1, line)
      else
        assert(line:find("^HTTP/1.1 403 ") and #asked == 0, address .. ": " .. line)
      end
      local _, _ = conn:close()
      finish(rig)
    end)
  end
end

local function test_an_upstream_proxy_none_of_whose_addresses_answer_is_refused_once(tmp: string)
  Poll.run(function()
    local up: Relay.Upstream = { host = "proxy.test", port = 3128, no_proxy = {}, addresses = { "192.0.2.1", "192.0.2.2" } }
    local asked: mut {string} = {}
    local rig = start(tmp, { grants = { "api.test:443" }, upstream = up,
      connect = function(_host: string, addresses: {string}, _port: integer, _timeout_ns: integer): Net.Conn?, string
        asked[#asked + 1] = table.concat(addresses, ",")
        return nil, "proxy.test:3128: 192.0.2.1: Connection refused; 192.0.2.2: Connection refused"
      end })
    local conn, head = connect_to(rig, "api.test:443")
    local line = status_line(head)
    assert(line:find("^HTTP/1.1 502 ") and
        line:find("could not connect to the upstream proxy proxy.test:3128: 192.0.2.1: Connection refused; 192.0.2.2: ", 1, true), line)
    assert(table.concat(asked, ";") == "192.0.2.1,192.0.2.2", table.concat(asked, ";"))
    local _, _ = conn:close()
    finish(rig)
  end)
end

local function test_an_upstream_that_refuses_is_told_to_the_program(tmp: string)
  Poll.run(function()
    for _, case in ipairs({ { "407 Proxy Authentication Required", "set https_proxy with user:password@" },
        { "403 Forbidden", "the upstream proxy refused the CONNECT: HTTP/1.1 403 Forbidden" } }) do
      local upstream_status, upstream_says = case[1], case[2]
      assert(upstream_status and upstream_says, "a case is a status and what it says")
      local through = proxy(upstream_status)
      local up: Relay.Upstream = { host = "127.0.0.1", port = through.server.port, no_proxy = {}, addresses = { "127.0.0.1" } }
      local rig = start(tmp, { grants = { "api.test:443", "127.0.0.1:" .. tostring(through.server.port) }, upstream = up })
      local conn, head = connect_to(rig, "api.test:443")
      local line = status_line(head)
      assert(line:find("^HTTP/1.1 502 ") and line:find(upstream_says, 1, true), line)
      local _, _ = conn:close()
      local socks, code = socks_to(rig, "api.test", 443)
      assert(code == 1, code)
      local _, _ = socks:close()
      finish(rig, through.server)
    end
  end)
end

--- An upstream proxy that takes the CONNECT and never ends its answer is
--- told to the program as one that did not answer in time, not as one
--- that closed.
local function test_an_upstream_that_does_not_answer_in_time_is_told_so(tmp: string)
  local time <close> = Testing.hold()
  Poll.run(function()
    local through = proxy("200", "HTTP/1.1 200 OK\r\n")
    local up: Relay.Upstream = { host = "127.0.0.1", port = through.server.port, no_proxy = {}, addresses = { "127.0.0.1" } }
    local rig = start(tmp, { grants = { "api.test:443", "127.0.0.1:" .. tostring(through.server.port) }, upstream = up,
      timeouts = { connect = Clock.ms(200) } })
    local conn, head = connect_to(rig, "api.test:443")
    local line = status_line(head)
    assert(line:find("^HTTP/1%.1 502 ") and line:find("the upstream proxy did not answer in time", 1, true), line)
    assert(time:passed() == Clock.ms(200), tostring(time:passed()))
    local _, _ = conn:close()
    finish(rig, through.server)
  end)
end

--- An upstream proxy whose connection takes no more bytes is told to the
--- program as one that closed before the CONNECT was written, not as one
--- that was asked and did not answer.
local function test_an_upstream_that_cannot_be_asked_is_told_so(tmp: string)
  Poll.run(function()
    local through = origin(drain)
    local up: Relay.Upstream = { host = "127.0.0.1", port = through.port, no_proxy = {}, addresses = { "127.0.0.1" } }
    local rig = start(tmp, { grants = { "api.test:443" }, upstream = up,
      connect = function(host: string, addresses: {string}, port: integer, timeout_ns: integer): Net.Conn?, string
        local conn, why = Relay.dial(host, addresses, port, timeout_ns)
        assert(assert(conn, why):shutdown("write"))
        return conn, why
      end })
    local conn, head = connect_to(rig, "api.test:443")
    local line = status_line(head)
    assert(line:find("^HTTP/1%.1 502 ") and line:find("the upstream proxy closed before it was asked", 1, true), line)
    local _, _ = conn:close()
    finish(rig, through)
  end)
end

--- An upstream proxy that closes before the end of its answer's head is
--- told to the program as one that closed, not as one that took too long.
local function test_an_upstream_that_closes_before_answering_is_told_so(tmp: string)
  Poll.run(function()
    local through = proxy("200", "HTTP/1.1 200 OK\r\n", true)
    local up: Relay.Upstream = { host = "127.0.0.1", port = through.server.port, no_proxy = {}, addresses = { "127.0.0.1" } }
    local rig = start(tmp, { grants = { "api.test:443", "127.0.0.1:" .. tostring(through.server.port) }, upstream = up })
    local conn, head = connect_to(rig, "api.test:443")
    local line = status_line(head)
    assert(line:find("^HTTP/1%.1 502 ") and line:find("the upstream proxy closed without answering", 1, true), line)
    local _, _ = conn:close()
    finish(rig, through.server)
  end)
end

--- A request whose wait is spent before its first read is refused as one that did not come in time.
local function test_a_request_whose_wait_is_spent_at_once_times_out(tmp: string)
  Poll.run(function()
    local rig = start(tmp, { grants = { "api.test:443" }, timeouts = { head = 1 } })
    local conn, head = connect_to(rig, "api.test:443")
    local line = status_line(head)
    assert(line:find("^HTTP/1%.1 408 "), line)
    local _, _ = conn:close()
    finish(rig)
  end)
end

--- An upstream proxy whose answer goes on past 16384 bytes with no end
--- of its head is refused once it passes them, not read on until its
--- deadline or without bound.
local function test_an_upstream_answer_past_its_cap_is_refused(tmp: string)
  Poll.run(function()
    local through = proxy("200", "HTTP/1.1 200 OK\r\nX: " .. ("a"):rep(20000))
    local up: Relay.Upstream = { host = "127.0.0.1", port = through.server.port, no_proxy = {}, addresses = { "127.0.0.1" } }
    local rig = start(tmp, { grants = { "api.test:443", "127.0.0.1:" .. tostring(through.server.port) }, upstream = up })
    local conn, head = connect_to(rig, "api.test:443")
    local line = status_line(head)
    assert(line:find("^HTTP/1.1 502 ") and line:find("the upstream proxy's answer is longer than 16384 bytes", 1, true), line)
    local _, _ = conn:close()
    finish(rig, through.server)
  end)
end

local function test_no_proxy_names_the_hosts_reached_directly(tmp: string)
  Poll.run(function()
    local through = proxy("200")
    local server = origin(echo)
    local up: Relay.Upstream = {
      host = "127.0.0.1", port = through.server.port,
      no_proxy = { "direct.test", ".sub.test", "svc.test:" .. tostring(server.port), "other.test:1" },
      addresses = { "127.0.0.1" },
    }
    local rig = start(tmp, { grants = { "127.0.0.1:" .. tostring(through.server.port), "127.0.0.1:" .. tostring(server.port),
      "svc.test:" .. tostring(server.port), "other.test:" .. tostring(server.port) }, upstream = up })
    -- svc.test on this port is named, so it is reached directly (and its loopback is granted).
    local direct, head = connect_to(rig, "svc.test:" .. tostring(server.port))
    assert(status_line(head):find("^HTTP/1.1 200 "), head)
    assert(through.server.connections == 0)
    local _, _ = direct:close()
    -- other.test:1 is named for another port, so this one goes through the upstream.
    local via, answer = connect_to(rig, "other.test:" .. tostring(server.port))
    assert(status_line(answer):find("^HTTP/1.1 200 "), answer)
    assert(through.server.connections == 1)
    local _, _ = via:close()
    finish(rig, through.server, server)
  end)
end

local function test_every_connection_has_one_decision_line(tmp: string)
  Poll.run(function()
    local server = origin(echo)
    local port = server.port
    local rig = start(tmp, { grants = { "svc.test:" .. tostring(port), "127.0.0.1:" .. tostring(port) } })
    for _, target in ipairs({ "svc.test:" .. tostring(port), "evil.test:" .. tostring(port), "127.0.0.2:" .. tostring(port), "svc.test:" .. tostring(port) }) do
      local conn = connect_to(rig, target)
      local _, _ = conn:close()
    end
    local socks, code = socks_to(rig, "evil.test", port)
    assert(code == 2)
    local _, _ = socks:close()
    local bad = dial(rig.http)
    assert(bad:write("GET / HTTP/1.1\r\n\r\n"))
    local head = read_head(bad)
    assert(status_line(head):find("^HTTP/1.1 405 plain HTTP is relayed only as a request to an absolute http:// URL"), head)
    local _, _ = bad:close()
    await("the tunnel to close", function(): boolean return rig.server:stats().open == 0 end)
    local decided: mut {integer: integer} = {}
    for _, line in ipairs(rig.log) do
      local id_text = line:match("^#(%d+) ")
      local id = if id_text ~= nil then math.tointeger(tonumber(id_text)) else nil end
      if id ~= nil and (line:find(": allowed ", 1, true) ~= nil or line:find(": refused: ", 1, true) ~= nil) then
        decided[id] = (decided[id] or 0) + 1
      end
    end
    for id = 1, 6 do
      assert(decided[id] == 1, ("connection %d has %s decision lines: %s"):format(id, tostring(decided[id]), table.concat(rig.log, "\n")))
    end
    assert(#lines_with(rig, "#2 connect evil.test:" .. tostring(port) .. ": refused: not granted: --connect evil.test:" .. tostring(port)) == 1)
    assert(rig.server:stats().refused == 4)
    finish(rig, server)
  end)
end

local function test_stop_closes_open_tunnels(tmp: string)
  local time <close> = Testing.hold()
  Poll.run(function()
    local server = origin(echo)
    local rig = start(tmp, { grants = { "127.0.0.1:" .. tostring(server.port) } })
    local conn = connect_to(rig, "127.0.0.1:" .. tostring(server.port))
    assert(conn:write("a"))
    assert(Fixture.read_exact(conn, 1) == "a")
    rig.server:stop()
    local data, _ = conn:read()
    assert((data == nil or data == false) and time:passed() == 0, "the tunnel was closed")
    -- New connections are not taken.
    local late, _ = Net.connect(rig.http, { timeout_ns = Clock.ms(200) })
    if late ~= nil then
      late:set_timeout(Clock.ms(200))
      local got, _ = late:read()
      assert(got == nil or got == false, "nothing serves a connection after stop")
      local _, _ = late:close()
    end
    local _, _ = conn:close()
    finish(rig, server)
  end)
end

local function test_stop_does_not_wait_for_a_request_that_is_not_finished(tmp: string)
  Poll.run(function()
    local rig = start(tmp, { grants = { "svc.test:80" } })
    local conn = dial(rig.http)
    assert(conn:write("CONNECT svc.te"))
    await("the connection to open", function(): boolean return rig.server:stats().open == 1 end)
    local started = Clock.monotonic_ns()
    finish(rig)
    assert(Clock.monotonic_ns() - started < Clock.seconds(3), "stop ended the half-read request, not the head timeout")
    local data, _ = conn:read()
    assert(data == nil or data == false)
    local _, _ = conn:close()
  end)
end

local function test_a_spec_that_is_no_spec_raises()
  local outside = listen_here()
  local ok, outside_why = pcall(Relay.start, { http = outside, grants = {}, connect = function(): Net.Conn?, string
    return nil, ""
  end })
  assert(not ok and tostring(outside_why):find("start runs in a task of Poll.run", 1, true) ~= nil, tostring(outside_why))
  local _, _ = outside:close()
  Poll.run(function()
    local listener = listen_here()
    local function connect(): Net.Conn?, string
      return nil, "unused"
    end
    local record Case
      spec: Relay.Spec
      says: string
    end
    local cases: {Case} = {
      { spec = { grants = {}, connect = connect }, says = "an http, a socks or a mixed listener" },
      { spec = { http = listener, grants = {}, connect = connect, timeouts = { idle = 0 } }, says = "timeouts.idle must be an integer of at least 1" },
      { spec = { http = listener, grants = {}, connect = connect, limits = { total = -1 } }, says = "limits.total must be an integer of at least 1" },
      { spec = { http = listener, grants = {}, connect = connect, tls_ports = { 0 } }, says = "tls_ports" },
      { spec = { http = listener, grants = {}, connect = connect, token = "" }, says = "spec.token must be a string of 16 to 255 bytes" },
      { spec = { http = listener, grants = {}, connect = connect, token = ("t"):rep(15) }, says = "spec.token must be a string of 16" },
      { spec = { http = listener, grants = {}, connect = connect, timeouts = { auth = 0 } }, says = "timeouts.auth must be an integer of at least 1" },
      { spec = { http = listener, grants = {}, connect = connect, token = ("t"):rep(256) }, says = "spec.token must be a string" },
      { spec = { http = listener, grants = {}, connect = connect, token = "a\nb" }, says = "spec.token must be a string" },
      { spec = { http = listener, grants = {}, connect = connect, limits = { pre_auth = 0 } }, says = "limits.pre_auth must be an integer of at least 1" },
      { spec = { http = listener, grants = {}, connect = connect, own_addresses = { "nope" } }, says = "not numeric" },
      { spec = { http = listener, grants = {}, connect = connect, upstream = { host = "", port = 80, no_proxy = {}, addresses = { "192.0.2.1" } } },
        says = "upstream.host" },
      { spec = { http = listener, grants = {}, connect = connect, upstream = { host = "p", port = 0, no_proxy = {}, addresses = { "192.0.2.1" } } },
        says = "upstream.port" },
      { spec = { http = listener, grants = {}, connect = connect,
        upstream = { host = "p", port = 80, authorization = "x\r\nHost: y", no_proxy = {}, addresses = { "192.0.2.1" } } },
        says = "upstream.authorization" },
      { spec = { http = listener, grants = {}, connect = connect, upstream = { host = "p", port = 80, no_proxy = {} } },
        says = "upstream.addresses is not given" },
      { spec = { http = listener, grants = {}, connect = connect, upstream = { host = "p", port = 80, no_proxy = {}, addresses = {} } },
        says = "upstream.addresses holds no address" },
      { spec = { http = listener, grants = {}, connect = connect, upstream = { host = "p", port = 80, no_proxy = {}, addresses = { "p" } } },
        says = "upstream.addresses[1] is not a numeric address" },
    }
    for _, case in ipairs(cases) do
      local started, why = pcall(Relay.start, case.spec)
      assert(not started and tostring(why):find(case.says, 1, true) ~= nil, tostring(why))
    end
    local _, _ = listener:close()
  end)
end

-- The per-sandbox token: a CONNECT's Basic credential and a SOCKS5 client's
-- RFC 1929 password, which a relay whose spec carries one requires.

local TOKEN <const> = "tok-9f3a1c7e-sandbox"

--- The `Proxy-Authorization` header line for `user` and `password`.
local function basic(user: string, password: string): string
  return "Proxy-Authorization: Basic " .. Codec.base64(user .. ":" .. password)
end

--- Sends a SOCKS5 greeting offering `methods`; returns the method reply.
local function socks_greet(conn: Net.Conn, methods: string): string
  assert(conn:write("\5" .. string.char(#methods) .. methods))
  return Fixture.read_exact(conn, 2)
end

--- The username and password message for `user` and `password`.
local function auth_message(user: string, password: string): string
  return "\1" .. string.char(#user) .. user .. string.char(#password) .. password
end

--- Whether `conn` has ended what it sends, within a moment.
local function ended(conn: Net.Conn): boolean
  conn:set_timeout(Clock.seconds(5))
  local data, _ = conn:read(1)
  return data == nil or data == false
end

local function test_a_token_lets_a_connect_with_its_basic_credential_through(tmp: string)
  Poll.run(function()
    local server = origin(echo)
    local grants = { "127.0.0.1:" .. tostring(server.port) }
    local rig = start(tmp, { grants = grants, token = TOKEN })
    -- Any user name does, and a password may hold a colon after the first.
    for _, user in ipairs({ "cosmic", "", "someone else" }) do
      local conn, head = connect_to(rig, "127.0.0.1:" .. tostring(server.port), { basic(user, TOKEN) })
      assert(status_line(head) == "HTTP/1.1 200 Connection established", head)
      assert(conn:write("ping"))
      assert(Fixture.read_exact(conn, 4) == "ping")
      local _, _ = conn:close()
    end
    -- The scheme's name is no case.
    local lower, lowered = connect_to(rig, "127.0.0.1:" .. tostring(server.port),
      { "proxy-authorization: bAsIc " .. Codec.base64("u:" .. TOKEN) })
    assert(status_line(lowered) == "HTTP/1.1 200 Connection established", lowered)
    local _, _ = lower:close()
    await("the tunnel to close", function(): boolean return rig.server:stats().open == 0 end)
    assert(rig.server:stats().accepted == 4, "each is counted once it has authenticated")
    assert(#lines_with(rig, "not authenticated") == 0, table.concat(rig.log, "\n"))
    finish(rig, server)
  end)
end

local function test_a_connect_without_the_token_gets_407_and_reaches_nothing(tmp: string)
  Poll.run(function()
    local server = origin(echo)
    local grants = { "127.0.0.1:" .. tostring(server.port) }
    local rig = start(tmp, { grants = grants, token = TOKEN })
    local wrong = "WRONG-secret-9"
    local cases: {{string}} = {
      {},
      { basic("u", wrong) },
      { basic("u", TOKEN:sub(1, -2)) },
      { basic("u", TOKEN .. "x") },
      { basic("u", "") },
      { "Proxy-Authorization: Bearer " .. TOKEN },
      { "Proxy-Authorization: Basic !!not-base64!!" },
      { "Proxy-Authorization: Basic " .. Codec.base64(TOKEN) },
      { "Proxy-Authorization: Basic" },
      { "Authorization: Basic " .. Codec.base64("u:" .. TOKEN) },
    }
    local replies: mut {string} = {}
    for _, headers in ipairs(cases) do
      local conn, head = connect_to(rig, "127.0.0.1:" .. tostring(server.port), headers)
      replies[#replies + 1] = head
      assert(status_line(head) == "HTTP/1.1 407 Proxy Authentication Required", head)
      assert(head:find('Proxy-Authenticate: Basic realm="cosmic sandbox"\r\n', 1, true), head)
      assert(ended(conn), "the relay closes after the 407")
      local _, _ = conn:close()
    end
    assert(server.connections == 0 and #rig.asked == 0, "nothing reached the upstream")
    assert(#lines_with(rig, "allowed") == 0, "an unauthenticated attempt is no flow")
    assert(#lines_with(rig, "refused: not authenticated") == #cases, table.concat(rig.log, "\n"))
    -- No credential, right or wrong, is in a reply or a line.
    local everything = table.concat(rig.log, "\n") .. table.concat(replies)
    for _, secret in ipairs({ TOKEN, wrong, Codec.base64("u:" .. wrong), Codec.base64("u:" .. TOKEN),
        Codec.base64(TOKEN) }) do
      assert(not everything:find(secret, 1, true), "a credential was echoed: " .. secret:sub(1, 4) .. "...")
    end
    local stats = rig.server:stats()
    assert(stats.accepted == 0 and stats.open == 0 and stats.refused == #cases, "none of them is counted as served")
    finish(rig, server)
  end)
end

local function test_a_socks5_client_with_the_password_goes_through(tmp: string)
  Poll.run(function()
    local server = origin(echo)
    local rig = start(tmp, { grants = { "127.0.0.1:" .. tostring(server.port) }, token = TOKEN })
    -- Offering "no authentication" too, the relay still selects the password.
    local conn = dial(rig.socks)
    assert(socks_greet(conn, "\0\2") == "\5\2")
    assert(conn:write(auth_message("whoever", TOKEN)))
    assert(Fixture.read_exact(conn, 2) == "\1\0")
    assert(conn:write(Fixture.socks_request(1, 1, "\127\0\0\1", server.port)))
    assert(Fixture.read_exact(conn, 10):byte(2) == 0, "the request is served")
    assert(conn:write("socks"))
    assert(Fixture.read_exact(conn, 5) == "socks")
    -- The whole exchange in one write, and the request's first byte split off.
    local pipelined = dial(rig.socks)
    local request = Fixture.socks_request(1, 1, "\127\0\0\1", server.port)
    assert(pipelined:write("\5\1\2"))
    assert(Fixture.read_exact(pipelined, 2) == "\5\2")
    assert(pipelined:write(auth_message("u", TOKEN) .. request:sub(1, 1)))
    assert(Fixture.read_exact(pipelined, 2) == "\1\0")
    assert(pipelined:write(request:sub(2) .. "tail"))
    assert(Fixture.read_exact(pipelined, 10):byte(2) == 0)
    assert(Fixture.read_exact(pipelined, 4) == "tail")
    local _, _ = conn:close()
    local _, _ = pipelined:close()
    assert(#lines_with(rig, "not authenticated") == 0, table.concat(rig.log, "\n"))
    finish(rig, server)
  end)
end

--- One listener serves both protocols, each connection read as its first
--- byte says, behind the token: a CONNECT and a SOCKS5 client each reach a
--- granted server, a request in either without the token is refused, and
--- a connection that sends nothing is refused at the auth timeout.
local function test_a_mixed_listener_reads_each_connection_as_its_first_byte_says(tmp: string)
  local _time <close> = Testing.hold()
  Poll.run(function()
    local server = origin(echo)
    local grants = { "127.0.0.1:" .. tostring(server.port) }
    local rig = start(tmp, { grants = grants, token = TOKEN, mixed = true,
      timeouts = { auth = Clock.ms(300) } })
    assert(rig.http.port == rig.socks.port)
    local conn, head = connect_to(rig, "127.0.0.1:" .. tostring(server.port), { basic("cosmic", TOKEN) })
    assert(status_line(head) == "HTTP/1.1 200 Connection established", head)
    assert(conn:write("over-connect"))
    assert(Fixture.read_exact(conn, 12) == "over-connect")
    local _, _ = conn:close()
    local socks = dial(rig.socks)
    assert(socks_greet(socks, "\2") == "\5\2")
    assert(socks:write(auth_message("cosmic", TOKEN)))
    assert(Fixture.read_exact(socks, 2) == "\1\0")
    assert(socks:write(Fixture.socks_request(1, 1, "\127\0\0\1", server.port)))
    assert(Fixture.read_exact(socks, 10):byte(2) == 0, "the request is served")
    assert(socks:write("over-socks"))
    assert(Fixture.read_exact(socks, 10) == "over-socks")
    local _, _ = socks:close()
    local bare, refused = connect_to(rig, "127.0.0.1:" .. tostring(server.port))
    assert(status_line(refused) == "HTTP/1.1 407 Proxy Authentication Required", refused)
    local _, _ = bare:close()
    local unauthenticated = dial(rig.socks)
    assert(socks_greet(unauthenticated, "\0") == "\5\255")
    local _, _ = unauthenticated:close()
    local silent = dial(rig.http)
    assert(ended(silent), "a connection that sends nothing is closed")
    local _, _ = silent:close()
    await("the refusal to be logged", function(): boolean
      return #lines_with(rig, "mixed: refused: nothing received") == 1
    end)
    assert(server.connections == 2, "only the two with the token reached the server")
    assert(#lines_with(rig, "connect 127.0.0.1:" .. tostring(server.port) .. ": allowed") == 1, table.concat(rig.log, "\n"))
    assert(#lines_with(rig, "socks5 127.0.0.1:" .. tostring(server.port) .. ": allowed") == 1, table.concat(rig.log, "\n"))
    finish(rig, server)
  end)
end

local function test_a_socks5_greeting_without_the_password_method_gets_no_acceptable_method(tmp: string)
  Poll.run(function()
    local server = origin(echo)
    local rig = start(tmp, { grants = { "127.0.0.1:" .. tostring(server.port) }, token = TOKEN })
    for _, methods in ipairs({ "\0", "\0\1\3" }) do
      local conn = dial(rig.socks)
      assert(socks_greet(conn, methods) == "\5\255")
      assert(ended(conn))
      local _, _ = conn:close()
    end
    assert(#lines_with(rig, "refused: the sandbox's token needs username/password") == 2, table.concat(rig.log, "\n"))
    assert(server.connections == 0 and #rig.asked == 0)
    assert(rig.server:stats().accepted == 0)
    finish(rig, server)
  end)
end

local function test_a_socks5_client_with_a_wrong_password_fails_authentication(tmp: string)
  Poll.run(function()
    local server = origin(echo)
    local rig = start(tmp, { grants = { "127.0.0.1:" .. tostring(server.port) }, token = TOKEN })
    local wrong = "WRONG-secret-9"
    local replies = ""
    local messages = {
      auth_message("u", wrong), auth_message("u", TOKEN:sub(1, -2)), auth_message("u", TOKEN .. "!"),
      "\2\1u\1p", "\1\0\1p", "\1\1u\0",
    }
    for _, message in ipairs(messages) do
      local conn = dial(rig.socks)
      assert(socks_greet(conn, "\2") == "\5\2")
      assert(conn:write(message))
      local answer = Fixture.read_exact(conn, 2)
      replies = replies .. answer
      assert(answer == "\1\1", "authentication fails")
      assert(ended(conn), "and the relay closes")
      local _, _ = conn:close()
    end
    -- A request sent in place of the credentials is no credential.
    local early = dial(rig.socks)
    assert(socks_greet(early, "\2") == "\5\2")
    assert(early:write(Fixture.socks_request(1, 1, "\127\0\0\1", server.port)))
    assert(Fixture.read_exact(early, 2) == "\1\1" and ended(early))
    local _, _ = early:close()
    assert(server.connections == 0 and #rig.asked == 0, "nothing reached the upstream")
    assert(#lines_with(rig, "allowed") == 0)
    local everything = table.concat(rig.log, "\n") .. replies
    assert(not everything:find(TOKEN, 1, true) and not everything:find(wrong, 1, true), "a credential was echoed")
    assert(rig.server:stats().accepted == 0)
    finish(rig, server)
  end)
end

local function test_connections_not_yet_authenticated_do_not_spend_the_cap(tmp: string)
  Poll.run(function()
    local server = origin(echo)
    local rig = start(tmp, { grants = { "127.0.0.1:" .. tostring(server.port) }, token = TOKEN,
      limits = { connections = 1, total = 2 } })
    -- Connections that say nothing, and ones refused, on both listeners.
    local idle: mut {Net.Conn} = {}
    for _ = 1, 5 do
      idle[#idle + 1] = dial(rig.http)
      idle[#idle + 1] = dial(rig.socks)
    end
    for _ = 1, 3 do
      local refused, head = connect_to(rig, "127.0.0.1:" .. tostring(server.port), { basic("u", "no") })
      assert(status_line(head):find("^HTTP/1.1 407 "), head)
      local _, _ = refused:close()
    end
    -- One authenticated connection is within `connections`, the next is not,
    -- and `total` is not spent by any of the above.
    local first, head = connect_to(rig, "127.0.0.1:" .. tostring(server.port), { basic("u", TOKEN) })
    assert(status_line(head):find("^HTTP/1.1 200 "), head)
    local second, over = connect_to(rig, "127.0.0.1:" .. tostring(server.port), { basic("u", TOKEN) })
    assert(status_line(over):find("^HTTP/1.1 503 too many open connections: at most 1 at once", 1), over)
    local _, _ = second:close()
    await("the connection to open", function(): boolean return rig.server:stats().open == 1 end)
    local stats = rig.server:stats()
    assert(stats.accepted == 2, ("accepted %d"):format(stats.accepted))
    local _, _ = first:close()
    for _, conn in ipairs(idle) do
      local _, _ = conn:close()
    end
    await("the connection to close", function(): boolean return rig.server:stats().open == 0 end)
    finish(rig, server)
  end)
end

local function test_connections_not_yet_authenticated_are_bounded_in_number_and_in_time(tmp: string)
  local _time <close> = Testing.hold()
  Poll.run(function()
    local server = origin(echo)
    local rig = start(tmp, { grants = { "127.0.0.1:" .. tostring(server.port) }, token = TOKEN,
      limits = { pre_auth = 1 }, timeouts = { auth = Clock.ms(300), head = Clock.seconds(30) } })
    local silent = dial(rig.http)
    -- A second connection is not served while the first holds the one slot.
    local waiting = dial(rig.http)
    assert(waiting:write(Fixture.connect("127.0.0.1:" .. tostring(server.port), { basic("u", TOKEN) })))
    waiting:set_timeout(Clock.ms(100))
    local early, why = waiting:read(1)
    assert(early == nil and tostring(why) == Poll.TIMEOUT, "it waits for a slot")
    -- The auth timeout ends the silent one, and the waiting one is served.
    waiting:set_timeout(Clock.seconds(5))
    local head = read_head(waiting)
    assert(status_line(head):find("^HTTP/1.1 200 "), head)
    assert(#lines_with(rig, "request and credential not received within 300 milliseconds") == 1, table.concat(rig.log, "\n"))
    assert(read_all(silent):find("408 request and credential not received", 1, true), "the silent connection was refused and closed")
    local _, _ = silent:close()
    local _, _ = waiting:close()
    finish(rig, server)
  end)
end

local function test_without_a_token_no_credential_is_asked_or_read(tmp: string)
  Poll.run(function()
    local server = origin(echo)
    local rig = start(tmp, { grants = { "127.0.0.1:" .. tostring(server.port) } })
    -- A credential that is sent is not looked at.
    local conn, head = connect_to(rig, "127.0.0.1:" .. tostring(server.port), { basic("u", "anything") })
    assert(status_line(head) == "HTTP/1.1 200 Connection established", head)
    local _, _ = conn:close()
    -- A SOCKS5 client offering both methods gets no authentication, and one
    -- offering only a password gets none acceptable.
    local socks = dial(rig.socks)
    assert(socks_greet(socks, "\0\2") == "\5\0")
    assert(socks:write(Fixture.socks_request(1, 1, "\127\0\0\1", server.port)))
    assert(Fixture.read_exact(socks, 10):byte(2) == 0)
    local _, _ = socks:close()
    local only = dial(rig.socks)
    assert(socks_greet(only, "\2") == "\5\255")
    local _, _ = only:close()
    await("the connection to close", function(): boolean return rig.server:stats().open == 0 end)
    assert(rig.server:stats().accepted == 3, "every connection is counted as it is accepted")
    finish(rig, server)
  end)
end

local function test_a_token_with_colons_is_matched_as_the_whole_password(tmp: string)
  Poll.run(function()
    local server = origin(echo)
    local colons = "a:b::c:0123456789abcdef"
    local rig = start(tmp, { grants = { "127.0.0.1:" .. tostring(server.port) }, token = colons })
    local conn, head = connect_to(rig, "127.0.0.1:" .. tostring(server.port), { basic("u:v", colons) })
    -- The user ends at the first colon, so "u:v" with this token is the password "v:" .. token.
    assert(status_line(head):find("^HTTP/1.1 407 "), head)
    local _, _ = conn:close()
    local good, answer = connect_to(rig, "127.0.0.1:" .. tostring(server.port), { basic("u", colons) })
    assert(status_line(answer):find("^HTTP/1.1 200 "), answer)
    local _, _ = good:close()
    local partial, refused = connect_to(rig, "127.0.0.1:" .. tostring(server.port), { basic("u", "b::c:0123456789abcdef") })
    assert(status_line(refused):find("^HTTP/1.1 407 "), refused)
    local _, _ = partial:close()
    local socks = dial(rig.socks)
    assert(socks_greet(socks, "\2") == "\5\2")
    assert(socks:write(auth_message("u", colons)))
    assert(Fixture.read_exact(socks, 2) == "\1\0")
    local _, _ = socks:close()
    finish(rig, server)
  end)
end

local function test_authenticating_has_its_own_short_wait_and_the_request_its_own_after_it(tmp: string)
  local _time <close> = Testing.hold()
  Poll.run(function()
    local server = origin(echo)
    local rig = start(tmp, { grants = { "127.0.0.1:" .. tostring(server.port) }, token = TOKEN,
      timeouts = { auth = Clock.ms(200), head = Clock.seconds(30) } })
    -- A SOCKS5 client that greets and then stalls is closed after the auth wait.
    local stalled = dial(rig.socks)
    assert(socks_greet(stalled, "\2") == "\5\2")
    local started = Clock.monotonic_ns()
    assert(read_all(stalled) == "", "closed without a reply")
    assert(Clock.monotonic_ns() - started == Clock.ms(200), "it was not closed at the auth wait's end: " .. tostring(Clock.monotonic_ns() - started))
    assert(#lines_with(rig, "greeting and credential not received within 200 milliseconds") == 1,
      table.concat(rig.log, "\n"))
    local _, _ = stalled:close()
    -- A CONNECT head dribbled past it is refused with a 408.
    local slow = dial(rig.http)
    assert(slow:write("CONNECT 127.0.0.1:80 HTTP/1.1\r\n"))
    assert(read_all(slow):find("408 request and credential not received within 200 milliseconds", 1, true))
    local _, _ = slow:close()
    -- A client that authenticates in time may take longer than the auth wait over its request.
    local late = dial(rig.socks)
    assert(socks_greet(late, "\2") == "\5\2")
    assert(late:write(auth_message("u", TOKEN)))
    assert(Fixture.read_exact(late, 2) == "\1\0")
    assert(Clock.sleep(Clock.ms(500)))
    assert(late:write(Fixture.socks_request(1, 1, "\127\0\0\1", server.port)))
    assert(Fixture.read_exact(late, 10):byte(2) == 0, "the request has the head wait")
    local _, _ = late:close()
    finish(rig, server)
  end)
end

--- A routed target is handed to `route` once a grant allows it, as the
--- request named it: never resolved, never given to `connect`. One no
--- grant allows is refused, routed or not, and a route's failure is the
--- program's.
local function test_a_routed_target_goes_to_the_route_once_granted(tmp: string)
  Poll.run(function()
    local server = origin(echo)
    local asked: mut {string} = {}
    local rig = start(tmp, {
      grants = { "db.tail1234.ts.net:5432", "100.64.0.9:5432", "down.tail1234.ts.net:5432" },
      routed = { "db.tail1234.ts.net:5432", "100.64.0.9:*", "nope.tail1234.ts.net:5432", "down.tail1234.ts.net:5432" },
      route = function(host: string, port: integer, timeout_ns: integer): Net.Conn?, string
        local seen = host .. " " .. tostring(port)
        asked[#asked + 1] = seen
        assert(timeout_ns == Clock.seconds(10), "the connect timeout is the route's")
        if host == "down.tail1234.ts.net" then return nil, "Connection refused" end
        local conn, why = Net.connect(server.address, { timeout_ns = timeout_ns })
        if conn == nil then return nil, tostring(why) end
        return conn, ""
      end,
    })
    local conn, head = connect_to(rig, "db.tail1234.ts.net:5432")
    assert(status_line(head) == "HTTP/1.1 200 Connection established", head)
    assert(conn:write("hi"))
    assert(Fixture.read_exact(conn, 2) == "hi")
    local _, _ = conn:close()
    local literal, literal_head = connect_to(rig, "100.64.0.9:5432")
    assert(status_line(literal_head) == "HTTP/1.1 200 Connection established", literal_head)
    local _, _ = literal:close()
    local _, refused = connect_to(rig, "nope.tail1234.ts.net:5432")
    assert(status_line(refused):find("403 not granted", 1, true), refused)
    local _, down = connect_to(rig, "down.tail1234.ts.net:5432")
    assert(status_line(down):find("502", 1, true) and down:find("routed by the sandbox's starter", 1, true), down)
    assert(table.concat(asked, ",") == "db.tail1234.ts.net 5432,100.64.0.9 5432,down.tail1234.ts.net 5432",
      table.concat(asked, ","))
    assert(#rig.asked == 0, "connect was asked for " .. table.concat(rig.asked, ","))
    assert(#lines_with(rig, "allowed routed by the sandbox's starter") == 2, table.concat(rig.log, "\n"))
    finish(rig, server)
  end)
end

--- A loopback name the starter routes reaches the route behind an
--- upstream proxy too, which is never asked for it; one it does not route
--- is refused as before.
local function test_a_routed_loopback_name_goes_to_the_route_behind_an_upstream(tmp: string)
  Poll.run(function()
    local server, through = origin(echo), proxy("200")
    local up: Relay.Upstream = { host = "127.0.0.1", port = through.server.port, no_proxy = {}, addresses = { "127.0.0.1" } }
    local asked: mut {string} = {}
    local rig = start(tmp, {
      grants = { "localhost:5432", "localhost:5433" }, routed = { "localhost:5432" }, upstream = up,
      route = function(host: string, port: integer, timeout_ns: integer): Net.Conn?, string
        local seen = host .. " " .. tostring(port)
        asked[#asked + 1] = seen
        local conn, why = Net.connect(server.address, { timeout_ns = timeout_ns })
        if conn == nil then return nil, tostring(why) end
        return conn, ""
      end,
    })
    local conn, head = connect_to(rig, "localhost:5432")
    assert(status_line(head) == "HTTP/1.1 200 Connection established", head)
    assert(conn:write("hi"))
    assert(Fixture.read_exact(conn, 2) == "hi")
    local _, _ = conn:close()
    local other, refused = connect_to(rig, "localhost:5433")
    assert(status_line(refused):find("^HTTP/1.1 403 .*is not relayed through the upstream proxy"), refused)
    local _, _ = other:close()
    assert(table.concat(asked, ",") == "localhost 5432", table.concat(asked, ","))
    assert(through.server.connections == 0 and #rig.asked == 0, "the upstream was asked")
    finish(rig, server, through.server)
  end)
end

--- `routed` with no `route` is no spec.
local function test_routed_needs_a_route()
  Poll.run(function()
    local listener = listen_here()
    Test.raises(function()
      local _ = Relay.start({ http = listener, grants = {}, routed = { "a.test:1" },
        connect = function(_: string, _: {string}, _: integer, _: integer): Net.Conn?, string
          return nil, "no"
        end })
    end, "spec.routed needs spec.route")
    local _, _ = listener:close()
  end)
end

--- A target no grant matches is asked about: "once" opens one connection
--- and the next asks again, "run" opens that host and port and no other
--- from then on, and a no is refused naming the grant.
local function test_an_ungranted_target_is_asked_about(tmp: string)
  Poll.run(function()
    local server = origin(echo)
    local asked: mut {string} = {}
    local answers: {integer: Route.Approval} = { [2] = "once", [3] = "once", [4] = "run" }
    local rig = start(tmp, {
      grants = { "svc.test:1" }, redirect = { ["93.184.216.34"] = server.port },
      ask = function(host: string, port: integer): Route.Approval?, string
        local seen = host .. ":" .. tostring(port)
        asked[#asked + 1] = seen
        local answer = answers[#asked]
        if answer == nil then return nil, "refused" end
        return answer, ""
      end,
    })
    local function status(target: string): string
      local conn, head = connect_to(rig, target)
      local _, _ = conn:close()
      return status_line(head)
    end
    local no = status("multi.test:443")
    assert(no:find("403 not granted: --connect multi.test:443 (asked: refused)", 1, true) ~= nil, no)
    local open <const> = "HTTP/1.1 200 Connection established"
    assert(status("multi.test:443") == open and status("multi.test:443") == open)
    assert(#lines_with(rig, "(approved once)") == 2, table.concat(rig.log, "\n"))
    -- "run", and then no question.
    assert(status("multi.test:443") == open and status("multi.test:443") == open and status("MULTI.test:443") == open)
    assert(#lines_with(rig, "(approved for this run)") == 3, table.concat(rig.log, "\n"))
    assert(#asked == 4, table.concat(asked, ","))
    assert(status("multi.test:80"):find("403 not granted", 1, true) ~= nil)
    assert(asked[5] == "multi.test:80" and #asked == 5, table.concat(asked, ","))
    finish(rig, server)
  end)
end

--- A yes is no literal grant: a name whose addresses are private or
--- loopback is refused after it, and an address the checks refuse, or a
--- loopback name, is refused with no question. A public address is asked
--- about.
local function test_the_address_checks_hold_after_a_yes(tmp: string)
  Poll.run(function()
    local server = origin(echo)
    local asked: mut {string} = {}
    local rig = start(tmp, {
      grants = { "granted.test:1" }, redirect = { ["93.184.216.34"] = server.port }, own_addresses = { "93.184.216.40" },
      ask = function(host: string, port: integer): Route.Approval?, string
        local seen = host .. ":" .. tostring(port)
        asked[#asked + 1] = seen
        return "run", ""
      end,
    })
    local _, loopback = connect_to(rig, "svc.test:80")
    assert(status_line(loopback):find("403 svc.test:80: no address of the name is allowed", 1, true) ~= nil, loopback)
    local _, again = connect_to(rig, "svc.test:80")
    assert(status_line(again):find(" 403 ", 1, true) ~= nil, again)
    for _, target in ipairs({ "127.0.0.1:80", "10.1.2.3:80", "169.254.169.254:80", "[::1]:80", "93.184.216.40:80",
        "localhost:80", "a.localhost:80" }) do
      local _, head = connect_to(rig, target)
      assert(status_line(head):find("403 not granted: --connect " .. target, 1, true) ~= nil, head)
    end
    assert(#rig.asked == 0, "connect was asked for " .. table.concat(rig.asked, ","))
    local conn, public = connect_to(rig, "93.184.216.34:80")
    assert(status_line(public) == "HTTP/1.1 200 Connection established", public)
    local _, _ = conn:close()
    assert(table.concat(asked, ",") == "svc.test:80,93.184.216.34:80", table.concat(asked, ","))
    finish(rig, server)
  end)
end

--- A question ends when the program closes the connection it is about, and
--- an answer for the run settles the others that wait on that target.
local function test_a_question_ends_with_its_connection_or_another_answer(tmp: string)
  Poll.run(function()
    local server = origin(echo)
    local answer = Poll.notifier()
    local began, over = 0, 0
    local rig = start(tmp, {
      grants = { "svc.test:1" }, redirect = { ["93.184.216.34"] = server.port },
      ask = function(_: string, _: integer): Route.Approval?, string
        began = began + 1
        local mine = began
        local _, why = answer:wait()
        over = over + 1
        if why ~= nil then return nil, tostring(why) end
        return if mine == 2 then "run" else nil end, "refused"
      end,
    })
    local function asks(count: integer): Net.Conn
      local conn = dial(rig.http)
      assert(conn:write(Fixture.connect("multi.test:443")))
      await("the question", function(): boolean return began == count end)
      return conn
    end
    assert(asks(1):close())
    await("the question to end", function(): boolean return over == 1 end)
    await("the connection to end", function(): boolean return rig.server:stats().open == 0 end)
    assert(#rig.asked == 0, "connect was asked for " .. table.concat(rig.asked, ","))
    local first, second = asks(2), asks(3)
    answer:notify_one()
    for _, conn in ipairs({ first, second }) do
      assert(status_line(read_head(conn)) == "HTTP/1.1 200 Connection established")
      assert(conn:close())
    end
    assert(over == 3, tostring(over))
    finish(rig, server)
  end)
end

--- A stop ends a question nobody has answered, and nothing is connected.
local function test_a_stop_ends_a_question(tmp: string)
  Poll.run(function()
    local waiting = false
    local rig = start(tmp, {
      grants = { "svc.test:1" },
      ask = function(_: string, _: integer): Route.Approval?, string
        waiting = true
        local _, why = Poll.notifier():wait()
        return "once", tostring(why)
      end,
    })
    local conn = dial(rig.http)
    assert(conn:write(Fixture.connect("multi.test:443")))
    await("the question", function(): boolean return waiting end)
    finish(rig)
    assert(#rig.asked == 0, "connect was asked for " .. table.concat(rig.asked, ","))
    local _, _ = conn:close()
  end)
end
