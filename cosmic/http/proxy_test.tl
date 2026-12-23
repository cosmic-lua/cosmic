--- The proxy that the environment names for a request, in the client in
--- Teal and in curl: which hosts go through it, what it is sent, and
--- what a request makes of its refusals. The proxies here are the test's
--- own, on this machine, and the TLS fixtures are testdata/tls's.

local Clock = require("cosmic.clock")
local Client = require("internal.cosmic.http_client")
local Codec = require("cosmic.codec")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Http = require("cosmic.http")
local Ip = require("internal.cosmic.ip")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Proxy = require("cosmic.http.proxy")
local Test = require("cosmic.test")
local TlsFixture = require("internal.build.tls_fixture")

Test.policy{ grants = { { path = "testdata/tls", letters = "r" } }, loopback = { "127.0.0.1" } }

--- Every variable that names a proxy, or the hosts that need none.
local VARIABLES <const> = { "http_proxy", "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY", "no_proxy", "NO_PROXY" }

local certs = TlsFixture.certs

--- Runs `call` with the variables of `set` alone naming proxies.
local function with(set: {string:string}, call: function(), from?: integer)
  local name = VARIABLES[from or 1]
  if name == nil then
    call()
    return
  end
  assert(Env.with(name, set[name], function() with(set, call, (from or 1) + 1) end))
end

--- What a proxy of the test's does and saw.
local record Asked
  --- The port of this machine it connects to, whatever it is asked for,
  --- but port 80 of a SOCKS5 proxy.
  origin: integer
  --- The port it connects to for port 80.
  clear: integer
  --- The answer to a CONNECT in place of a tunnel.
  mut refusal?: string
  --- The user and password a SOCKS5 proxy asks for, as "user:password".
  mut login?: string
  --- The code of a SOCKS5 proxy's refusal.
  mut code?: integer
  --- What it was asked, a request's head or a SOCKS5 request each.
  mut seen: mut {string}
end

--- Copies from `a` to `b` to the end.
local function copy(a: Net.Conn, b: Net.Conn)
  while true do
    local chunk, _ = a:read()
    if not (chunk is string) then break end
    if not b:write(chunk) then break end
  end
  local _, _ = b:close()
end

--- Joins `conn` to `port` of this machine.
local function tunnel(conn: Net.Conn, port: integer)
  local far = assert(Net.connect(Net.tcp("127.0.0.1", port), { timeout_ns = Clock.seconds(10) }))
  local back = Poll.spawn(function() copy(far, conn) end)
  copy(conn, far)
  local _, _ = back:join()
end

--- `conn` with what was read ahead of it.
local record Reading
  conn: Net.Conn
  mut held: string
end

--- The next `n` bytes; "" at the client's end.
local function take(from: Reading, n: integer): string
  while #from.held < n do
    local chunk, _ = from.conn:read()
    if not (chunk is string) then return "" end
    from.held = from.held .. chunk
  end
  local got = from.held:sub(1, n)
  from.held = from.held:sub(n + 1)
  return got
end

--- A field with its length before it.
local function field(from: Reading): string
  return take(from, take(from, 1):byte() or 0)
end

--- A SOCKS5 proxy's side of a connection, past its version.
local function serve_socks(from: Reading, asked: Asked)
  local conn = from.conn
  local methods = field(from)
  local login = asked.login
  if login ~= nil then
    if methods:find("\2", 1, true) == nil then
      assert(conn:write("\5\255"))
      return
    end
    assert(conn:write("\5\2"))
    take(from, 1)
    local user = field(from)
    local password = field(from)
    local right = user .. ":" .. password == login
    assert(conn:write(if right then "\1\0" else "\1\1" end))
    if not right then return end
  else
    assert(conn:write("\5\0"))
  end
  local kind = take(from, 4):byte(4)
  local host = if kind == 3 then field(from) else Ip.text({ take(from, if kind == 4 then 16 else 4 end):byte(1, 16) }) end
  local port = (string.unpack(">I2", take(from, 2)))
  local seen = host .. " " .. tostring(port)
  asked.seen[#asked.seen + 1] = seen
  local code = asked.code or 0
  assert(conn:write("\5" .. string.char(code) .. "\0\1\0\0\0\0\0\0"))
  if code == 0 then tunnel(conn, if port == 80 then asked.clear else asked.origin end) end
end

--- Serves `conn` as what its first bytes ask for: a SOCKS5 proxy, one by
--- CONNECT, one of requests in the clear, or the origin, which answers
--- with the Host it is asked for and what it is told of a proxy.
local function serve(conn: Net.Conn, asked: Asked)
  local from: Reading = { conn = conn, held = "" }
  while true do
    local head = take(from, 1)
    if head == "\5" then
      serve_socks(from, asked)
      return
    end
    while head:find("\r\n\r\n", 1, true) == nil do
      local byte = take(from, 1)
      if byte == "" then return end
      head = head .. byte
    end
    local body = "forwarded"
    local to = head:match("^GET /to%?(%S+)")
    if to ~= nil then
      assert(conn:write("HTTP/1.1 302 Found\r\nLocation: " .. to .. "\r\nContent-Length: 0\r\n\r\n"))
      return
    end
    if head:sub(1, 5) == "GET /" then
      body = "origin " .. tostring(head:match("\r\nHost: ([^\r]*)")) .. " " .. tostring(head:match("\r\nProxy%-[^\r]*"))
    else
      asked.seen[#asked.seen + 1] = head
    end
    if head:sub(1, 8) == "CONNECT " then
      local refusal = asked.refusal
      if refusal ~= nil then
        assert(conn:write(refusal))
        return
      end
      assert(conn:write("HTTP/1.1 200 Connection established\r\n\r\n"))
      tunnel(conn, asked.origin)
      return
    end
    assert(conn:write(("HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n%s"):format(#body, body)))
  end
end

--- Runs `call` once through each client, with the ports of a server that
--- is every kind of proxy and the origin behind them, one in the clear
--- and one over TLS, and what the proxies saw.
local function served(call: function(clear: integer, secure: integer, asked: Asked))
  for _, teal in ipairs({ true, false }) do
    local asked: Asked? = nil
    local said: mut {string} = {}
    assert(Net.serve({
      listeners = { Net.tcp("127.0.0.1", 0) },
      clear = { Net.tcp("127.0.0.1", 0) },
      tls = certs(),
      serve = function(conn: Net.Conn) serve(conn, asked!) end,
      grace_ns = 0,
      on_error = function(trouble: string) said[#said + 1] = trouble end,
      on_ready = function(addresses: {Net.Address}, server: Net.Server)
        local secure, clear = assert(addresses[1]!.port), assert(addresses[2]!.port)
        local made: Asked = { origin = secure, clear = clear, refusal = nil, login = nil, code = nil, seen = {} }
        asked = made
        Poll.spawn(function()
          local before = Client.teal
          Client.teal = teal
          local ok, why = pcall(call, clear, secure, made)
          Client.teal = before
          server:stop()
          assert(ok, (if teal then "teal: " else "curl: " end) .. tostring(why) .. "\n" .. table.concat(said, "\n"))
        end)
      end,
    }))
  end
end

--- Gets `url`, trusting the fixtures' CA.
local function get(url: string): (Http.Body) | (nil, Failure)
  return Http.get(url, { timeout_ns = Clock.seconds(20), roots = "none", ca = TlsFixture.read("ca.pem") })
end

local function test_an_https_request_goes_through_connect_and_the_proxy_sees_no_header_of_it()
  served(function(clear: integer, secure: integer, asked: Asked)
    for _, tls in ipairs({ false, true }) do
      asked.seen = {}
      local proxy = (if tls then "https://us%40er:pass@localhost:" else "http://us%40er:pass@127.0.0.1:" end) ..
        tostring(if tls then secure else clear end)
      with({ https_proxy = proxy }, function()
        local got = assert(Http.get("https://node.a.test/x", { timeout_ns = Clock.seconds(20), roots = "none", ca = TlsFixture.read("ca.pem"),
          headers = { ["X-Secret"] = "secret-1" } }))
        assert(got.status == 200 and got.body == "origin node.a.test nil", got.body)
      end)
      assert(#asked.seen == 1, tostring(#asked.seen))
      local head = assert(asked.seen[1])
      assert(head:sub(1, 34) == "CONNECT node.a.test:443 HTTP/1.1\r\n", head)
      assert(head:find("\r\nProxy%-Authorization: Basic " .. Codec.base64("us@er:pass"):gsub("%p", "%%%0") .. "\r\n") ~= nil, head)
      assert(head:find("secret", 1, true) == nil, head)
    end
  end)
end

local function test_an_http_request_is_sent_to_the_proxy_whole()
  served(function(clear: integer, secure: integer, asked: Asked)
    for _, tls in ipairs({ false, true }) do
      asked.seen = {}
      local proxy = (if tls then "https://user:pass@localhost:" else "http://user:pass@127.0.0.1:" end) ..
        tostring(if tls then secure else clear end)
      with({ http_proxy = proxy }, function()
        for _ = 1, 2 do
          local got = assert(get("http://node.a.test:8080/x?y#z"))
          assert(got.status == 200 and got.body == "forwarded", got.body)
        end
      end)
      assert(#asked.seen == 2, tostring(#asked.seen))
      for _, head in ipairs(asked.seen) do
        assert(head:find("GET http://node.a.test:8080/x?y HTTP/1.1\r\n", 1, true) == 1, head)
        assert(head:find("\r\nHost: node.a.test:8080\r\n", 1, true) ~= nil, head)
        assert(head:find("\r\nProxy-Authorization: Basic " .. Codec.base64("user:pass") .. "\r\n", 1, true) ~= nil, head)
      end
    end
  end)
end

local function test_a_direct_request_is_not_sent_the_proxys_password()
  served(function(clear: integer, _: integer, _: Asked)
    with({ http_proxy = "http://user:pass@192.0.2.1:9" }, function()
      local got = assert(get("http://127.0.0.1:" .. tostring(clear) .. "/direct"))
      assert(got.body == "origin 127.0.0.1:" .. tostring(clear) .. " nil", got.body)
    end)
  end)
end

local function test_a_refused_tunnel_fails_and_its_password_is_not_told()
  served(function(port: integer, _: integer, asked: Asked)
    with({ https_proxy = "http://user:hunter2@127.0.0.1:" .. tostring(port) }, function()
      for _, status in ipairs({ "407 Proxy Authentication Required", "403 Forbidden", "302 Found\r\nLocation: http://x.test/" }) do
        asked.refusal = "HTTP/1.1 " .. status .. "\r\nContent-Length: 4\r\n\r\nevil"
        local got, why = get("https://node.a.test/")
        assert(got == nil and tostring(why):find(status:sub(1, 3), 1, true) ~= nil, tostring(why))
        assert(tostring(why):find("hunter2", 1, true) == nil, tostring(why))
      end
      asked.refusal = nil
    end)
  end)
end

local function test_a_socks5_proxy_carries_both_schemes_and_is_given_the_name()
  served(function(port: integer, _: integer, asked: Asked)
    for _, login in ipairs({ "", "user:pass" }) do
      asked.seen = {}
      asked.login = if login ~= "" then login else nil end
      local at = (if login ~= "" then login .. "@" else "" end) .. "127.0.0.1:" .. tostring(port)
      with({ all_proxy = "socks5h://" .. at }, function()
        local got = assert(get("https://node.a.test/"))
        assert(got.body == "origin node.a.test nil", got.body)
      end)
      assert(#asked.seen == 1 and asked.seen[1] == "node.a.test 443", table.concat(asked.seen, "; "))
      with({ http_proxy = "socks5h://" .. at }, function()
        local got = assert(get("http://node.a.test/"))
        assert(got.body == "origin node.a.test nil", got.body)
      end)
      assert(asked.seen[2] == "node.a.test 80", asked.seen[2])
      -- Without the h, the name is looked up here.
      with({ http_proxy = "socks5://" .. at }, function()
        local got = assert(get("http://localhost/"))
        assert(got.body == "origin localhost nil", got.body)
      end)
      -- curl may choose the other address of this machine.
      assert(asked.seen[3] == "127.0.0.1 80" or (not Client.teal and asked.seen[3] == "::1 80"), asked.seen[3])
    end
    with({ all_proxy = "socks5h://user:hunter2@127.0.0.1:" .. tostring(port) }, function()
      local got, why = get("https://other.a.test/")
      assert(got == nil and tostring(why):find("hunter2", 1, true) == nil, tostring(why))
    end)
    asked.login = nil
    asked.code = 2
    with({ all_proxy = "socks5h://127.0.0.1:" .. tostring(port) }, function()
      local got, _ = get("https://third.a.test/")
      assert(got == nil)
    end)
    asked.code = nil
  end)
end

--- A connection kept through one proxy, or through none, serves no
--- request that goes another way.
local function test_a_kept_connection_serves_its_own_proxy_alone()
  served(function(port: integer, _: integer, asked: Asked)
    asked.seen = {}
    local proxy = "127.0.0.1:" .. tostring(port)
    for _, user in ipairs({ "one", "one", "two" }) do
      with({ https_proxy = "http://" .. user .. ":x@" .. proxy }, function()
        assert(get("https://node.a.test/"))
      end)
    end
    assert(#asked.seen == 2, tostring(#asked.seen))
    assert(asked.seen[1] ~= asked.seen[2])
  end)
end

local function test_a_proxy_that_is_no_url_or_of_another_scheme_fails_and_names_its_variable()
  local cases: {string:string} = { ["socks4://hunter2.test:1"] = "socks4", ["http://a b:hunter2@x"] = "holds no URL of a proxy",
    ["http://bob:77#hunter2@x.test"] = "holds no URL of a proxy", ["http://bob:77/hunter2@x.test"] = "holds no URL of a proxy",
    ["http://u:hunter2%zz@x.test"] = "%25", ["http://u:hunter2@x.test:0"] = "port 0" }
  for value, words in pairs(cases) do
    with({ http_proxy = value }, function()
      local got, why = Http.get("http://node.a.test/", { timeout_ns = Clock.seconds(20) })
      assert(got == nil and tostring(why):find("http_proxy", 1, true) ~= nil and
          tostring(why):find(words, 1, true) ~= nil, tostring(why))
      assert(tostring(why):find("hunter2", 1, true) == nil, tostring(why))
    end)
  end
end

--- [`Proxy.of`]'s choice for `url`'s scheme and `host`, as the variable
--- and the port; "none" for none.
local function chosen(set: {string:string}, scheme: string, host: string): string
  local out = "none"
  with(set, function()
    local proxy, why = Proxy.of(scheme, host)
    assert(why == "", why)
    if proxy ~= nil then
      out = proxy.variable .. " " .. proxy.scheme .. " " .. tostring(proxy.port)
    end
  end)
  return out
end

local function test_the_environment_chooses_as_for_curl()
  local set = { http_proxy = "p.test", HTTPS_PROXY = "https://q.test", all_proxy = "socks5://r.test:9" }
  assert(chosen(set, "http", "a.test") == "http_proxy http 1080", chosen(set, "http", "a.test"))
  assert(chosen(set, "https", "a.test") == "HTTPS_PROXY https 443", chosen(set, "https", "a.test"))
  assert(chosen({ all_proxy = "socks5://r.test:9" }, "http", "a.test") == "all_proxy socks5 9")
  assert(chosen({ all_proxy = "" }, "http", "a.test") == "none")
  -- A CGI server sets HTTP_PROXY from a header of the request.
  assert(Env.with("HTTP_PROXY", "http://evil.test", function()
    assert(chosen({}, "http", "a.test") == "none")
  end))
  -- A request to this machine goes through a proxy of this machine alone.
  for _, host in ipairs({ "localhost", "app.localhost", "127.0.0.1", "127.9.9.9", "::1", "::ffff:127.0.0.1", "0.0.0.0", "::", "::0",
      "0:0:0:0:0:0:0:0", "::0.0.0.0", "::ffff:0.0.0.0" }) do
    assert(chosen(set, "http", host) == "none", host)
    assert(chosen({ http_proxy = "http://127.0.0.1:7" }, "http", host) == "http_proxy http 7", host)
  end
end

local function test_no_proxy_names_hosts_and_networks()
  local function through(list: string, host: string): boolean
    return chosen({ http_proxy = "p.test", no_proxy = list }, "http", host) ~= "none"
  end
  assert(not through("*", "a.test"))
  for _, list in ipairs({ "a.test", ".a.test", "x.test, A.TEST.", "x.test a.test" }) do
    assert(not through(list, "a.test"), list)
    assert(not through(list, "b.a.test."), list)
    assert(through(list, "ba.test"), list)
    assert(through(list, "a.test.evil"), list)
  end
  assert(not through("10.0.0.0/8", "10.1.2.3"))
  assert(through("10.0.0.0/8", "11.1.2.3"))
  assert(not through("192.0.2.1", "192.0.2.1"))
  assert(through("192.0.2.1", "192.0.2.10"))
  assert(not through("[2001:db8::]/32", "2001:db8::1"))
  assert(through("2001:db8::/32", "2001:db9::1"))
  assert(through(",", "a.test"))
  assert(not through("::ffff:10.0.0.1", "10.0.0.1"))
  assert(not through("::ffff:10.0.0.1", "::ffff:10.0.0.1"))
end

--- What the client in Teal makes of `call`.
local function teal(call: function())
  local before = Client.teal
  Client.teal = true
  local ok, why = pcall(call)
  Client.teal = before
  assert(ok, tostring(why))
end

--- A server that drops the connection in the TLS handshake costs the
--- request that address alone: the name's next is tried. A certificate
--- that does not verify is the host's answer, and ends the request.
local function test_a_request_whose_handshake_is_dropped_tries_the_names_next_address()
  local presented = certs()
  for _, way in ipairs({ "1.1", "2", "proxy" }) do
    for _, dropped in ipairs({ true, false }) do
      local taken = 0
      Net.with_loopback(function(conn: Net.Conn)
        taken = taken + 1
        if not dropped then local _, _ = conn:serve_tls(presented) end
      end, function(port: integer)
        local at = "localhost:" .. tostring(port)
        local through = way == "proxy"
        with(if through then { https_proxy = "https://" .. at } else {} end, function()
          local got, why = Http.get("https://" .. (if through then "node.a.test" else at end) .. "/",
            { timeout_ns = Clock.seconds(10), roots = "none", ca = TlsFixture.read(if dropped then "ca.pem" else "b.pem" end),
              version = if way == "2" then "2" else nil end })
          local said = tostring(why)
          local lead = if through then ("http: the proxy at localhost port %d, which https_proxy names: "):format(port) else "http: cannot connect: " end
          assert(got == nil and said:find(lead .. at .. ": 127.0.0.1: tls: ", 1, true) == 1, said)
          assert((said:find("; ::1: ", 1, true) ~= nil) == dropped and (said:find("is not trusted", 1, true) == nil) == dropped, said)
        end)
      end)
      assert(taken == 1, way .. ": " .. tostring(taken) .. " connections")
    end
  end
end

--- An https proxy that is not trusted is sent nothing, not on a
--- connection that a request which trusts it kept, either.
local function test_an_https_proxy_is_held_to_whom_each_request_trusts()
  served(function(_: integer, secure: integer, asked: Asked)
    asked.seen = {}
    for _, scheme in ipairs({ "http", "https" }) do
      with({ [scheme .. "_proxy"] = "https://user:hunter2@localhost:" .. tostring(secure) }, function()
        assert(get(scheme .. "://node.a.test/"))
        local before = #asked.seen
        local others: {Http.GetOptions} = {
          { timeout_ns = Clock.seconds(20) }, { timeout_ns = Clock.seconds(20), roots = "none", ca = TlsFixture.read("client-ca.pem") },
        }
        for _, opts in ipairs(others) do
          local got, why = Http.get(scheme .. "://node.a.test/", opts)
          assert(got == nil and tostring(why):find("certificate", 1, true) ~= nil, tostring(why))
          assert(tostring(why):find("hunter2", 1, true) == nil, tostring(why))
        end
        assert(#asked.seen == before, tostring(#asked.seen))
      end)
    end
  end)
end

--- No carried root is not every carried root.
local function test_a_kept_connection_is_not_shared_by_other_roots()
  served(function(clear: integer, _: integer, asked: Asked)
    asked.seen = {}
    with({ https_proxy = "http://127.0.0.1:" .. tostring(clear) }, function()
      local ca = TlsFixture.read("ca.pem")
      assert(Http.get("https://node.a.test/", { timeout_ns = Clock.seconds(20), ca = ca }))
      assert(Http.get("https://node.a.test/", { timeout_ns = Clock.seconds(20), ca = ca, roots = {} }))
      assert(Env.with("COSMIC_CA_ROOTS", "mozilla", function()
        assert(Http.get("https://node.a.test/", { timeout_ns = Clock.seconds(20), ca = ca }))
      end))
    end)
    assert(#asked.seen == 3, tostring(#asked.seen))
  end)
end

--- The origin's certificate is held to the origin's name, not the
--- proxy's.
local function test_a_tunnel_to_a_server_of_another_name_fails()
  served(function(clear: integer, _: integer, _: Asked)
    with({ https_proxy = "http://127.0.0.1:" .. tostring(clear) }, function()
      local got, why = get("https://other.test/")
      assert(got == nil and (tostring(why):find("does not match the name asked for", 1, true) ~= nil or
        tostring(why):find("Hostname mismatch", 1, true) ~= nil), tostring(why))
    end)
  end)
end

local function test_bytes_a_proxy_sends_after_its_answer_are_not_the_origins()
  served(function(clear: integer, _: integer, asked: Asked)
    if not Client.teal then return end
    asked.refusal = "HTTP/1.1 200 OK\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nevil"
    with({ https_proxy = "http://127.0.0.1:" .. tostring(clear) }, function()
      local got, why = get("https://node.a.test/")
      assert(got == nil and tostring(why):find("bytes after its answer", 1, true) ~= nil, tostring(why))
    end)
    asked.refusal = ("HTTP/1.1 103 Early Hints\r\n\r\n"):rep(200)
    with({ https_proxy = "http://127.0.0.1:" .. tostring(clear) }, function()
      local got, why = get("https://node.a.test/")
      assert(got == nil and tostring(why):find("too many 1xx", 1, true) ~= nil, tostring(why))
    end)
  end)
end

--- The way of each hop is its own host's.
local function test_a_redirect_from_this_machine_goes_through_the_proxy()
  served(function(clear: integer, _: integer, _: Asked)
    if not Client.teal then return end
    with({ http_proxy = "http://192.0.2.1:9" }, function()
      local got, why = Http.get("http://127.0.0.1:" .. tostring(clear) .. "/to?http://node.a.test/",
        { timeout_ns = Clock.seconds(5) })
      assert(got == nil and tostring(why):find("the proxy at 192.0.2.1 port 9, which http_proxy names", 1, true) ~= nil,
        tostring(why))
    end)
  end)
end

local function test_port_0_fails_a_redirects_too()
  teal(function()
    local got, why = Http.get("http://127.0.0.1:0/", { timeout_ns = Clock.seconds(20) })
    assert(got == nil and tostring(why):find("port 0", 1, true) ~= nil, tostring(why))
  end)
  served(function(clear: integer, _: integer, _: Asked)
    local got, _ = get("http://127.0.0.1:" .. tostring(clear) .. "/to?http://127.0.0.1:0/")
    assert(got == nil)
  end)
end

--- The system reads such a number as an address, which no rule here
--- would know for this machine's.
local function test_a_host_that_is_a_number_but_no_address_is_refused()
  for _, host in ipairs({ "127.1", "2130706433", "0x7f000001", "0177.0.0.1", "127.0.0.0x1", "1.2.3.4.5" }) do
    local got, why = Http.get("http://" .. host .. "/", { timeout_ns = Clock.seconds(20) })
    assert(got == nil and tostring(why):find("no address in full", 1, true) ~= nil, host .. ": " .. tostring(why))
  end
end
