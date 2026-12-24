local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Net = require("cosmic.net")
local Testing = require("cosmic.clock.testing")
local type Netstack = require("cosmic.netstack")
local Poll = require("cosmic.poll")
local Proxy = require("cosmic.tailnet.proxy")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

--- How long a client here waits for what the proxy never fails to do.
local WAIT <const> = Clock.seconds(20)

--- Answers each read with "re " and what it read; an HTTP request with a
--- response that keeps the connection open, naming its request line.
local function far_side(conn: Net.Conn)
  while true do
    local data, _ = conn:read(4096)
    if data == nil or data == false then return end
    if data:find("^GET ") then
      local line = data:match("^[^\r]*")!
      assert(conn:write(("HTTP/1.1 200 OK\r\nConnection: keep-alive\r\nContent-Length: %d\r\n\r\n%s"):format(#line,
        line)))
    else
      assert(conn:write("re " .. data))
    end
  end
end

--- Reads from `conn` until `want` is in what it read, or it ends: what it read.
local function read_until(conn: Net.Conn, want: string): string
  local seen = ""
  conn:set_timeout(WAIT)
  while not seen:find(want, 1, true) do
    local data, _ = conn:read(4096)
    if data == nil or data == false then break end
    seen = seen .. data
  end
  return seen
end

--- Runs `body` with a proxy at a loopback port whose dial reaches the far
--- side (any host), what it dialed recorded in `dialed`, and its log lines.
local record Settings
  password?: string
  idle?: integer
  head?: integer
  stats?: Proxy.Stats
end

local function with_proxy(opts: Settings, body: function(port: integer, dialed: {string}, logged: {string}))
  local dialed: mut {string} = {}
  local logged: mut {string} = {}
  Net.with_loopback(far_side, function(far: integer)
    local dial = function(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
      local named = host .. ":" .. tostring(port)
      dialed[#dialed + 1] = named
      if host == "gone.example.ts.net" then
        return nil, Failure.new("tailnet: no node of the tailnet is named gone")
      end
      if host == "refused.example.com" then
        return nil, Failure.coded(host .. " is no name of the tailnet (the proxy reaches the tailnet alone)", -403)
      end
      if host == "far.example.ts.net" then return nil, Failure.system(sys.ENETUNREACH) end
      return Net.connect(Net.tcp("127.0.0.1", far), { timeout_ns = timeout_ns })
    end
    Net.with_loopback(function(conn: Net.Conn)
      Proxy.serve(conn, {
        dial = dial, password = opts.password, log = function(line: string)
          logged[#logged + 1] = line
        end,
        pac = function(): string return Proxy.pac("127.0.0.1:1080", "example.ts.net") end,
        status = function(): string return "the status page\n" end,
        home = function(): string return "the home page" end,
        own = function(host: string): boolean return host == "laptop" end,
        stats = opts.stats, timeouts = { idle_ns = opts.idle, head_ns = opts.head },
      })
    end, function(port: integer) body(port, dialed, logged) end)
  end)
end

local function client(port: integer): Net.Conn
  return assert(Net.connect(Net.tcp("127.0.0.1", port), { timeout_ns = WAIT }))
end

local function test_connect_tunnels_both_ways()
  with_proxy({}, function(port: integer, dialed: {string})
    local conn <close> = client(port)
    assert(conn:write("CONNECT wiki.example.ts.net:443 HTTP/1.1\r\nHost: wiki.example.ts.net:443\r\n\r\nhello"))
    local got = read_until(conn, "re hello")
    assert(got:find("^HTTP/1.1 200 ") and got:find("re hello", 1, true), got)
    assert(dialed[1] == "wiki.example.ts.net:443", dialed[1])
    assert(conn:write("again"))
    assert(read_until(conn, "re again"):find("re again", 1, true))
  end)
end

local function test_plain_request_is_forwarded_and_closed()
  with_proxy({}, function(port: integer, dialed: {string})
    local conn <close> = client(port)
    assert(conn:write("GET http://wiki/page?x=1 HTTP/1.1\r\nHost: wiki\r\nProxy-Connection: keep-alive\r\n\r\n"))
    local got = read_until(conn, "GET /page?x=1 HTTP/1.1")
    assert(got:find("^HTTP/1.1 200 OK") and got:find("Connection: close", 1, true) and
        not got:find("keep-alive", 1, true), got)
    assert(dialed[1] == "wiki:80", dialed[1])
  end)
end

local function test_socks5_tunnels()
  with_proxy({}, function(port: integer, dialed: {string})
    local conn <close> = client(port)
    local name = "db.example.ts.net"
    assert(conn:write("\5\1\0" .. "\5\1\0\3" .. string.char(#name) .. name .. "\21\56" .. "ping"))
    local got = read_until(conn, "re ping")
    assert(got:sub(1, 4) == "\5\0\5\0", Codec.hex(got:sub(1, 4)))
    assert(got:find("re ping", 1, true))
    assert(dialed[1] == "db.example.ts.net:5432", dialed[1])
  end)
end

local function test_failed_dial_is_told()
  with_proxy({}, function(port: integer, _: {string}, logged: {string})
    local conn <close> = client(port)
    assert(conn:write("CONNECT gone.example.ts.net:443 HTTP/1.1\r\n\r\n"))
    local got = read_until(conn, "\r\n\r\n")
    assert(got:find("^HTTP/1.1 502 ") and got:find("no node of the tailnet", 1, true), got)
    assert(logged[1]!:find("gone.example.ts.net:443", 1, true), logged[1])
    local socks <close> = client(port)
    local name = "gone.example.ts.net"
    assert(socks:write("\5\1\0" .. "\5\1\0\3" .. string.char(#name) .. name .. "\1\187"))
    local answer = read_until(socks, "\5\4")
    assert(answer:sub(3, 4) == "\5\4", Codec.hex(answer))
  end)
end

local function test_pac_is_served()
  with_proxy({}, function(port: integer, dialed: {string})
    local conn <close> = client(port)
    assert(conn:write("GET /proxy.pac HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"))
    local got = read_until(conn, "}\n")
    assert(got:find("^HTTP/1.1 200 OK") and got:find("dnsDomainIs(host, \".example.ts.net\")", 1, true) and
        got:find("PROXY 127.0.0.1:1080", 1, true), got)
    assert(#dialed == 0)
  end)
end

--- What `conn` sends until it ends, and whether it ended within the wait.
local function read_to_end(conn: Net.Conn): string, boolean
  local seen = ""
  conn:set_timeout(WAIT)
  while true do
    local data, _ = conn:read(4096)
    if data == false then return seen, true end
    if data == nil then return seen, false end
    seen = seen .. data
  end
end

--- The PAC file is a script that names the tailnet: a page of another
--- site gets it neither by a script tag nor by a name rebound to this
--- address, and a browser is told to run or lend it to none.
local function test_pac_is_kept_from_other_sites()
  with_proxy({}, function(port: integer)
    local function asked(headers: string, page?: string): string
      local conn <close> = client(port)
      assert(conn:write("GET " .. (page or "/proxy.pac") .. " HTTP/1.1\r\n" .. headers .. "\r\n"))
      return (read_to_end(conn))
    end
    for _, case in ipairs({
        { "Host: evil.example:1080\r\n", "421" }, { "", "421" },
        { "Host: 127.0.0.1:1080\r\nSec-Fetch-Site: cross-site\r\n", "403" },
        { "Host: localhost:1080\r\nsec-fetch-site: same-site\r\n", "403" },
    }) do
      local got = asked(case[1]!)
      assert(got:find("^HTTP/1.1 " .. case[2]! .. " ") ~= nil and not got:find("example.ts.net", 1, true), got)
    end
    local status = asked("Host: 127.0.0.1\r\nSec-Fetch-Site: cross-site\r\n", "/status")
    assert(status:find("^HTTP/1.1 403 ") ~= nil and not status:find("the status page", 1, true), status)
    local link = asked("Host: 127.0.0.1\r\nSec-Fetch-Site: cross-site\r\nSec-Fetch-Mode: navigate\r\n" ..
        "Sec-Fetch-Dest: document\r\n", "/status")
    assert(link:find("^HTTP/1.1 200 ") ~= nil and link:find("the status page", 1, true) ~= nil, link)
    for _, headers in ipairs({ "Host: 192.0.2.7:1080\r\n", "Host: 127.0.0.1:1080\r\n", "Host: [::1]:1080\r\nSec-Fetch-Site: none\r\n" }) do
      local got = asked(headers)
      assert(got:find("^HTTP/1.1 200 ") ~= nil and got:find("X-Content-Type-Options: nosniff", 1, true) ~= nil and
          got:find("Cross-Origin-Resource-Policy: same-origin", 1, true) ~= nil, got)
    end
  end)
end

local function test_password_is_needed()
  with_proxy({ password = "sesame" }, function(port: integer, dialed: {string})
    local bare <close> = client(port)
    assert(bare:write("CONNECT wiki:443 HTTP/1.1\r\n\r\n"))
    assert(read_until(bare, "\r\n\r\n"):find("^HTTP/1.1 407 "))
    local wrong <close> = client(port)
    assert(wrong:write("CONNECT wiki:443 HTTP/1.1\r\nProxy-Authorization: Basic " .. Codec.base64("u:nope") ..
        "\r\n\r\n"))
    assert(read_until(wrong, "\r\n\r\n"):find("^HTTP/1.1 407 "))
    local pac <close> = client(port)
    assert(pac:write("GET /proxy.pac HTTP/1.1\r\nHost: localhost:1080\r\n\r\n"))
    assert(read_until(pac, "}\n"):find("^HTTP/1.1 200 ") ~= nil, "the PAC file needs no password")
    assert(#dialed == 0)
    local right <close> = client(port)
    assert(right:write("CONNECT wiki:443 HTTP/1.1\r\nProxy-Authorization: Basic " .. Codec.base64("u:sesame") ..
        "\r\n\r\nhi"))
    assert(read_until(right, "re hi"):find("re hi", 1, true))
    local socks <close> = client(port)
    assert(socks:write("\5\1\0"))
    assert(read_until(socks, "\5\255") == "\5\255", "SOCKS5 with no credential is refused")
    local authed <close> = client(port)
    assert(authed:write("\5\1\2" .. "\1\1u\6sesame" .. "\5\1\0\3\4wiki\0\22" .. "yo"))
    local got = read_until(authed, "re yo")
    assert(got:sub(1, 6) == "\5\2\1\0\5\0", Codec.hex(got))
    assert(got:find("re yo", 1, true))
  end)
end

--- A node whose map names `wiki`, `outside` and `v6`, which records its
--- dials and fails each.
local class Stub is Proxy.Node
  dialed: mut {string}

  function lookup(self, name: string): string?
    local names: {string: string} = { wiki = "100.101.102.103", outside = "8.8.8.8", near = "192.168.1.1", v6 = "fd7a:115c:a1e0::1" }
    local numeric = name:find(":", 1, true) ~= nil or name:find("^[%d.]+%.%d+$") ~= nil
    return names[name] or (if numeric then name else nil end)
  end

  function dial(self, host: string, port: integer, _?: Netstack.DialOptions): (Net.Conn) | (nil, Failure)
    local named = host .. ":" .. tostring(port)
    self.dialed[#self.dialed + 1] = named
    return nil, Failure.new("stub")
  end
end

local function test_tailnet_dial_reaches_the_tailnet_alone()
  local stub: Stub = { dialed = {} }
  local dial = Proxy.tailnet(stub)
  local _, why = dial("wiki", 80, WAIT)
  assert(why!.message == "stub" and stub.dialed[1] == "100.101.102.103:80", tostring(why))
  local _, why2 = dial("outside", 80, WAIT)
  assert(tostring(why2):find("no address of the tailnet", 1, true), tostring(why2))
  local _, why3 = dial("example.com", 443, WAIT)
  assert(tostring(why3):find("no name of the tailnet", 1, true), tostring(why3))
  local under = Proxy.tailnet(stub, { suffix = function(): string return "example.ts.net" end })
  local _, why4 = under("Hubb.example.ts.net.", 443, WAIT)
  assert(not Proxy.is_outside(why4!) and tostring(why4):find("is named Hubb", 1, true) ~= nil, tostring(why4))
  local _, why5 = under("badexample.ts.net", 443, WAIT)
  assert(Proxy.is_outside(why5!), tostring(why5))
  local _, _ = dial("v6", 22, WAIT)
  assert(#stub.dialed == 2 and stub.dialed[2] == "fd7a:115c:a1e0::1:22", stub.dialed[2])
end

--- With an exit node, public hosts are the node's to dial, and a private
--- address or a name of one label stays outside.
local function test_a_dial_with_an_exit_node_takes_public_hosts()
  local stub: Stub = { dialed = {} }
  local dial = Proxy.tailnet(stub, { suffix = function(): string return "example.ts.net" end, exit = true })
  for _, host in ipairs({ "example.com", "outside" }) do
    local _, why = dial(host, 443, WAIT)
    assert(not Proxy.is_outside(why!), host)
  end
  assert(table.concat(stub.dialed, " ") == "example.com:443 8.8.8.8:443", table.concat(stub.dialed, " "))
  for _, host in ipairs({ "localhost", "near", "app.localhost", "printer.local" }) do
    local _, why = dial(host, 443, WAIT)
    assert(Proxy.is_outside(why!), host)
  end
  local _, unnamed = dial("gone.example.ts.net", 443, WAIT)
  assert(not Proxy.is_outside(unnamed!) and #stub.dialed == 2, tostring(unnamed))
  -- A resolver reads 8.8.8.8 in it.
  local _, number = dial("134744072", 443, WAIT)
  assert(not Proxy.is_outside(number!), tostring(number))
end

--- An address that carries a public one (`::ffff:8.8.8.8`) is reached no
--- other way either, and one of this machine's network is.
local function test_an_exit_node_leaves_only_local_addresses_outside()
  local numeric: Stub = { dialed = {} }
  local dial = Proxy.tailnet(numeric, { exit = true })
  for _, address in ipairs({ "::ffff:8.8.8.8", "64:ff9b::808:808", "2002:808:808::1", "192.0.2.1", "100.100.100.200" }) do
    local _, why = dial(address, 443, WAIT)
    assert(not Proxy.is_outside(why!), address)
  end
  for _, address in ipairs({ "127.0.0.1", "10.1.2.3", "::1", "fe80::1", "fd00::1", "169.254.169.254" }) do
    local _, why = dial(address, 443, WAIT)
    assert(Proxy.is_outside(why!), address)
  end
  assert(Proxy.carries_out(dial, WAIT) == true and Proxy.carries_out(Proxy.tailnet(numeric), WAIT) == false)
end

--- Once an exit node has carried a program's public hosts, a node with
--- none does not send them to the machine's own network.
local function test_a_lost_exit_node_leaves_no_public_host_direct()
  local stub: Stub = { dialed = {} }
  local carried = false
  local direct: mut {string} = {}
  local dial = Proxy.or_direct(Proxy.keep_carried(Proxy.tailnet(stub), function(): boolean
    return carried
  end),
    function(host: string, _: integer, _: integer): (Net.Conn) | (nil, Failure)
      direct[#direct + 1] = host
      return nil, Failure.new("direct")
    end)
  local _, _ = dial("example.com", 443, WAIT)
  carried = true
  local _, why = dial("example.com", 443, WAIT)
  assert(why!.message:find("has ended", 1, true) ~= nil, tostring(why))
  local _, _ = dial("localhost", 443, WAIT)
  assert(table.concat(direct, " ") == "example.com localhost", table.concat(direct, " "))
end

local function test_a_pac_with_an_exit_node_keeps_private_addresses_direct()
  local pac = Proxy.pac_all("127.0.0.1:1080")
  assert(pac:find('\n  return "PROXY 127.0.0.1:1080";\n', 1, true) ~= nil and pac:find("192\\.168", 1, true) ~= nil, pac)
end

local function test_pac_matches_tailnet_hosts()
  local pac = Proxy.pac("127.0.0.1:1080", "Example.ts.net")
  assert(pac:find("\"example.ts.net\"", 1, true) and pac:find("100\\.(6[4-9]", 1, true), pac)
  assert(not Proxy.pac("127.0.0.1:1080", ""):find("dnsDomainIs", 1, true))
  assert(pac:find('isPlainHostName(host) && host !== "localhost" && host.indexOf(":") < 0', 1, true), pac)
end

local function test_a_wrong_socks5_password_is_refused()
  with_proxy({ password = "sesame" }, function(port: integer, dialed: {string})
    local conn <close> = client(port)
    assert(conn:write("\5\1\2" .. "\1\1u\4nope" .. "\5\1\0\3\4wiki\0\22"))
    local got, ended = read_to_end(conn)
    assert(got == "\5\2\1\1" and ended, Codec.hex(got))
    assert(#dialed == 0)
  end)
end

local function test_a_refusal_names_the_proxy()
  with_proxy({ password = "sesame" }, function(port: integer, _: {string}, logged: {string})
    local bare <close> = client(port)
    assert(bare:write("CONNECT wiki:443 HTTP/1.1\r\n\r\n"))
    local asked = read_until(bare, "\r\n\r\n")
    assert(asked:find('Basic realm="cosmic tailscale proxy"', 1, true) ~= nil, asked)
    local socks <close> = client(port)
    assert(socks:write("\5\1\0"))
    local _, _ = read_to_end(socks)
    assert(#logged == 1 and logged[1]!:find("the proxy's password needs username/password", 1, true) ~= nil,
      table.concat(logged, "; "))
  end)
end

local function test_a_request_begun_and_not_finished_is_refused()
  with_proxy({ head = Clock.ms(200) }, function(port: integer, dialed: {string}, logged: {string})
    local slow <close> = client(port)
    assert(slow:write("CONNECT wiki:443 HT"))
    local got, ended = read_to_end(slow)
    assert(got:find("^HTTP/1.1 408 request not received within 200 milliseconds") ~= nil and ended, got)
    local socks <close> = client(port)
    assert(socks:write("\5\1\0\5\1"))
    local answered, over = read_to_end(socks)
    assert(answered == "\5\0" and over, Codec.hex(answered))
    assert(#logged == 2 and #dialed == 0, table.concat(logged, "; "))
  end)
end

local function test_an_unreachable_target_is_told_apart()
  with_proxy({}, function(port: integer)
    local conn <close> = client(port)
    assert(conn:write("\5\1\0" .. "\5\1\0\3\18far.example.ts.net\0\22"))
    local got, _ = read_to_end(conn)
    assert(got:sub(1, 4) == "\5\0\5\3", Codec.hex(got))
  end)
end

local function test_the_wait_starts_again_once_a_socks5_password_has_passed()
  local _time <close> = Testing.hold()
  with_proxy({ password = "sesame", head = Clock.seconds(2) }, function(port: integer)
    local conn <close> = client(port)
    assert(Clock.sleep(Clock.ms(1200)))
    assert(conn:write("\5\1\2" .. "\1\1u\6sesame"))
    assert(read_until(conn, "\5\2\1\0") == "\5\2\1\0")
    -- Past the first wait, and within the second.
    assert(Clock.sleep(Clock.ms(1200)))
    assert(conn:write("\5\1\0\3\4wiki\0\22yo"))
    assert(read_until(conn, "re yo"):find("re yo", 1, true) ~= nil)
  end)
end

local function test_requests_split_at_every_byte()
  with_proxy({ password = "sesame" }, function(port: integer)
    for _, request in ipairs({ "\5\1\2" .. "\1\1u\6sesame" .. "\5\1\0\3\4wiki\0\22" .. "yo",
        "CONNECT wiki:443 HTTP/1.1\r\nProxy-Authorization: Basic " .. Codec.base64("u:sesame") .. "\r\n\r\nyo" }) do
      local conn <close> = client(port)
      for i = 1, #request do
        assert(conn:write(request:sub(i, i)))
        assert(Clock.sleep(Clock.ms(1)))
      end
      assert(read_until(conn, "re "):find("re ", 1, true) ~= nil)
    end
  end)
end

local function test_a_hosts_name_does_not_choose_the_reply()
  local record Case
    host: string
    why: Failure
    reply: string
  end
  local missing <const> = "no node or service of the tailnet is named "
  local cases: {Case} = {
    { host = "unreachable.example.ts.net", why = Failure.new(missing .. "unreachable.example.ts.net"), reply = "\4" },
    { host = "refused", why = Failure.new(missing .. "refused"), reply = "\4" },
    { host = "refused.example", why = Failure.new("connection refused"), reply = "\4" },
    { host = "refused", why = Failure.system(sys.ENETUNREACH, nil, "dial refused:22"), reply = "\3" },
    { host = "d", why = Failure.system(sys.ECONNREFUSED), reply = "\5" },
    { host = "slow", why = Failure.timeout(), reply = "\6" },
  }
  for _, case in ipairs(cases) do
    Net.with_loopback(function(near: Net.Conn)
      Proxy.serve(near, { dial = function(_: string, _: integer, _: integer): (Net.Conn) | (nil, Failure)
        return nil, case.why
      end })
    end, function(port: integer)
      local asked <close> = client(port)
      assert(asked:write("\5\1\0" .. "\5\1\0\3" .. string.char(#case.host) .. case.host .. "\0\22"))
      local got, _ = read_to_end(asked)
      assert(got:sub(1, 4) == "\5\0\5" .. case.reply, tostring(case.why) .. ": " .. Codec.hex(got))
    end)
  end
end

local function test_a_half_close_passes_through()
  with_proxy({}, function(port: integer)
    local conn <close> = client(port)
    assert(conn:write("CONNECT wiki:443 HTTP/1.1\r\n\r\nlast words"))
    assert(read_until(conn, "re last words"):find("re last words", 1, true) ~= nil)
    assert(conn:shutdown("write"))
    local _, ended = read_to_end(conn)
    assert(ended, "the far side's end reached the client")
  end)
end

local function test_an_idle_tunnel_ends()
  with_proxy({ idle = Clock.ms(300) }, function(port: integer)
    local conn <close> = client(port)
    local started = Clock.monotonic_ns()
    assert(conn:write("CONNECT wiki:443 HTTP/1.1\r\n\r\n"))
    local got, ended = read_to_end(conn)
    assert(got:find("^HTTP/1.1 200 ") ~= nil and ended, got)
    assert(Clock.monotonic_ns() - started < WAIT, "ended by the idle wait")
  end)
end

local function test_a_dial_outside_the_tailnet_is_forbidden()
  with_proxy({}, function(port: integer)
    local conn <close> = client(port)
    assert(conn:write("CONNECT refused.example.com:443 HTTP/1.1\r\n\r\n"))
    local got = read_until(conn, "\r\n\r\n")
    assert(got:find("^HTTP/1.1 403 ") ~= nil, got)
  end)
end

local function test_the_status_page_and_what_it_counts()
  local stats: Proxy.Stats = { open = 0, served = 0, refused = 0, up = 0, down = 0 }
  with_proxy({ stats = stats }, function(port: integer)
    local page <close> = client(port)
    assert(page:write("GET /status HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"))
    local got = read_until(page, "the status page")
    assert(got:find("^HTTP/1.1 200 OK") ~= nil and got:find("text/plain", 1, true) ~= nil, got)
    local conn <close> = client(port)
    assert(conn:write("CONNECT wiki:443 HTTP/1.1\r\n\r\nfour"))
    assert(read_until(conn, "re four"):find("re four", 1, true) ~= nil)
    assert(conn:shutdown("write"))
    local _, ended = read_to_end(conn)
    assert(ended)
    local gone <close> = client(port)
    assert(gone:write("CONNECT gone.example.ts.net:443 HTTP/1.1\r\n\r\n"))
    local _, _ = read_to_end(gone)
  end)
  assert(stats.served == 1 and stats.open == 0 and stats.refused == 1, ("%d %d %d"):format(stats.served, stats.open,
    stats.refused))
  assert(stats.up == 4 and stats.down == 7, ("%d %d"):format(stats.up, stats.down))
end

local function test_the_status_page_asks_for_the_password()
  with_proxy({ password = "sesame" }, function(port: integer, _: {string}, logged: {string})
    local bare <close> = client(port)
    assert(bare:write("GET /status HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"))
    local refused, _ = read_to_end(bare)
    assert(refused:find("^HTTP/1.1 401 ") ~= nil and refused:find("WWW-Authenticate: Basic", 1, true) ~= nil, refused)
    assert(#logged == 0, "a request yet to send its credential is no news")
    local rebound <close> = client(port)
    assert(rebound:write("GET /status HTTP/1.1\r\nHost: evil.example:1080\r\nAuthorization: Basic " ..
        Codec.base64("u:sesame") .. "\r\n\r\n"))
    local other, _ = read_to_end(rebound)
    assert(other:find("^HTTP/1.1 421 ") ~= nil and not other:find("\r\n\r\n%S"), other)
    local authed <close> = client(port)
    assert(authed:write("GET /status HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Basic " ..
        Codec.base64("u:sesame") .. "\r\n\r\n"))
    local got, _ = read_to_end(authed)
    assert(got:find("^HTTP/1.1 200 ") ~= nil and got:find("the status page", 1, true) ~= nil, got)
    local proxied <close> = client(port)
    assert(proxied:write("CONNECT wiki:443 HTTP/1.1\r\n\r\n"))
    assert(read_until(proxied, "\r\n\r\n"):find("^HTTP/1.1 407 ") ~= nil)
    assert(#logged == 1, "a CONNECT yet to send its credential is no news: " .. table.concat(logged, "; "))
  end)
end

local function test_the_home_page_at_the_nodes_own_name()
  with_proxy({ password = "sesame" }, function(port: integer, dialed: {string})
    local bare <close> = client(port)
    assert(bare:write("GET http://laptop/ HTTP/1.1\r\nHost: laptop\r\n\r\n"))
    local refused, _ = read_to_end(bare)
    assert(refused:find("^HTTP/1.1 407 ") ~= nil, refused)
    local authed <close> = client(port)
    assert(authed:write("GET http://laptop/ HTTP/1.1\r\nHost: laptop\r\nProxy-Authorization: Basic " ..
        Codec.base64("u:sesame") .. "\r\n\r\n"))
    local got, _ = read_to_end(authed)
    assert(got:find("^HTTP/1.1 200 ") ~= nil and got:find("text/html", 1, true) ~= nil and
        got:find("the home page", 1, true) ~= nil, got)
    local icon <close> = client(port)
    assert(icon:write("GET http://laptop/favicon.ico HTTP/1.1\r\nHost: laptop\r\nProxy-Authorization: Basic " ..
        Codec.base64("u:sesame") .. "\r\n\r\n"))
    local none, _ = read_to_end(icon)
    assert(none:find("^HTTP/1.1 404 ") ~= nil, none)
    assert(#dialed == 0, "its own name is never dialed")
  end)
end

--- [`Proxy.through`] a proxy, and [`Proxy.or_direct`] for what it refuses.
local function test_a_dial_through_another_proxy()
  with_proxy({}, function(port: integer, dialed: {string})
    local dial = Proxy.through(Net.tcp("127.0.0.1", port))
    local conn <close> = assert(dial("fd7a:115c:a1e0::1", 443, WAIT))
    assert(conn:write("hello"))
    assert(read_until(conn, "re hello") == "re hello" and dialed[1] == "fd7a:115c:a1e0::1:443", dialed[1])
    local none, why = dial("gone.example.ts.net", 443, WAIT)
    assert(none == nil and why!.message == "tailnet: no node of the tailnet is named gone", tostring(why))
    local bad, why2 = dial("a b", 443, WAIT)
    assert(bad == nil and tostring(why2):find("no host name", 1, true) ~= nil, tostring(why2))
    local direct: mut {string} = {}
    local either = Proxy.or_direct(dial, function(host: string, _: integer, _: integer): (Net.Conn) | (nil, Failure)
      direct[#direct + 1] = host
      return nil, Failure.new("stub")
    end)
    local _, why3 = either("refused.example.com", 443, WAIT)
    local _, why4 = either("gone.example.ts.net", 443, WAIT)
    assert(why3!.message == "stub" and #direct == 1 and direct[1] == "refused.example.com", tostring(why3))
    assert(why4!.message:find("is named gone", 1, true) ~= nil, tostring(why4))
    -- a dial that failed on an HTTP answer of 403 is no such refusal
    local forbidden = Proxy.or_direct(function(_: string, _: integer, _: integer): (Net.Conn) | (nil, Failure)
      return nil, Failure.coded("the control server said 403", 403)
    end, either)
    local _, why5 = forbidden("refused.example.com", 443, WAIT)
    assert(why5!.code == 403 and #direct == 1, tostring(why5))
  end)
end

--- What another proxy answers of its own dial keeps its cause, and the
--- host's name is not taken for one.
local function test_a_dial_through_another_proxy_keeps_the_cause()
  local record Case
    host: string
    why: Failure
    kind: Failure.Kind
    errno: integer
  end
  local cases: {Case} = {
    { host = "db", why = Failure.system(sys.ECONNREFUSED, nil, "100.64.0.3:22: Connection refused"), kind = "system", errno = sys.ECONNREFUSED },
    { host = "db", why = Failure.system(sys.ECONNREFUSED, nil, "connection refused"), kind = "system", errno = sys.ECONNREFUSED },
    { host = "db", why = Failure.system(sys.ENETUNREACH), kind = "system", errno = sys.ENETUNREACH },
    { host = "db", why = Failure.system(sys.EHOSTUNREACH), kind = "system", errno = sys.EHOSTUNREACH },
    { host = "db", why = Failure.timeout(), kind = "timeout", errno = 0 },
    { host = "refused", why = Failure.new("no node is named refused"), kind = "other", errno = 0 },
    { host = "db", why = Failure.new("db:22: the name server could not be asked (Connection refused)"), kind = "other", errno = 0 },
  }
  for _, case in ipairs(cases) do
    Net.with_loopback(function(near: Net.Conn)
      Proxy.serve(near, { dial = function(_: string, _: integer, _: integer): (Net.Conn) | (nil, Failure)
        return nil, case.why
      end })
    end, function(port: integer)
      local none, why = Proxy.through(Net.tcp("127.0.0.1", port))(case.host, 22, WAIT)
      assert(none == nil and why!.kind == case.kind and why!.errno == case.errno, tostring(why))
      assert(why!.message == tostring(case.why), tostring(why))
    end)
  end
end

local function test_a_dial_through_a_proxy_with_a_password()
  with_proxy({ password = "sesame" }, function(port: integer, _: {string})
    local at = Net.tcp("127.0.0.1", port)
    local conn <close> = assert(Proxy.through(at, "sesame")("hub", 443, WAIT))
    assert(conn:write("hello"))
    assert(read_until(conn, "re hello") == "re hello")
    assert(Proxy.through(at, "wrong")("hub", 443, WAIT) == nil)
    assert(Proxy.through(at)("hub", 443, WAIT) == nil)
  end)
end

--- A tunnel's task that is killed ends both its connections: `cosmic
--- tailscale run` kills those open as its program ends, and hung on one
--- whose far side was still open.
local function test_a_killed_tunnel_ends_both_sides()
  local ended = false
  Net.with_loopback(function(conn: Net.Conn)
    local data, _ = conn:read(16)
    ended = data == false or data == nil
  end, function(far: integer)
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local outer <close> = assert(Net.connect(listener.address, { timeout_ns = WAIT }))
    local near <close> = assert(listener:accept())
    local stats: Proxy.Stats = { open = 0, served = 0, refused = 0, up = 0, down = 0 }
    local tunnel = Poll.spawn(function()
      Proxy.forward(near, "hub", far, { stats = stats,
        dial = function(_: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
          return Net.connect(Net.tcp("127.0.0.1", port), { timeout_ns = timeout_ns })
        end })
    end)
    local deadline = Clock.monotonic_ns() + Clock.seconds(5)
    while stats.open == 0 do
      assert(Clock.monotonic_ns() < deadline)
      assert(Clock.sleep(Clock.ms(5)))
    end
    tunnel:kill()
    while not ended do
      assert(Clock.monotonic_ns() < deadline, "the far side is left open")
      assert(Clock.sleep(Clock.ms(5)))
    end
    outer:set_timeout(WAIT)
    local data, why = outer:read(16)
    assert(data == false or (data == nil and why.kind ~= "timeout"), tostring(why))
    assert(stats.open == 0)
  end)
end
