--- A request to this machine skips a proxy that the environment names
--- elsewhere, so it and a token in its headers never leave the machine;
--- a proxy on this machine, such as a sandbox's relay, is kept.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local HttpServer = require("cosmic.http.server")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local Tls = require("cosmic.tls")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" }, profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" }, { path = "testdata/tls", letters = "r" } } }

--- A program that gets `url` and prints its status and body.
local GET = [[
local Clock = require("cosmic.clock")
local Http = require("cosmic.http")
return function(argv: {string}): integer
  local got, why = Http.get(assert(argv[1]), { timeout_ns = Clock.seconds(20) })
  print(if got ~= nil then tostring(got.status) .. " " .. got.body else "failed: " .. tostring(why) end)
  return 0
end
]]

--- What the program prints for `url` with the proxy variable `variable`
--- (`http_proxy` where nil) set to `proxy`.
local function got_with(proxy: string, url: string, variable?: string): string
  local tmp = assert(Fs.mkdtemp("proxy-"))
  assert(Fs.write(tmp .. "/get.tl", GET))
  local env = Env.all()
  for _, name in ipairs({ "HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "ALL_PROXY", "all_proxy", "NO_PROXY", "no_proxy" }) do
    env[name] = nil
  end
  env["http_proxy"] = nil
  env[variable or "http_proxy"] = proxy
  env["COSMIC_TEST_SANDBOX"] = "0"
  local started = Test.cosmic({ tmp .. "/get.tl", url }, { env = env, cwd = tmp, stdout = "capture",
    stderr = "capture", timeout_ns = Clock.seconds(120) })
  local ran = assert(Child.run(started.argv, started.options))
  assert(ran.code == 0, tostring(ran.stderr))
  return ((ran.stdout or ""):gsub("\n$", ""))
end

local function test_a_loopback_request_skips_a_proxy_elsewhere_and_keeps_one_here()
  assert(HttpServer.serve{
    listeners = { Net.tcp("127.0.0.1", 0), Net.tcp("127.0.0.1", 0) },
    handle = function(req: HttpServer.Request): HttpServer.Reply
      local proxied = req.target:sub(1, 7) == "http://"
      return { status = 200, body = if proxied then "proxied" else "direct" end }
    end,
    on_ready = function(addresses: {Net.Address}, running: Net.Server)
      local port = tostring(assert(addresses[1]).port)
      local origin = "http://127.0.0.1:" .. port .. "/"
      local here = "http://127.0.0.1:" .. tostring(assert(addresses[2]).port)
      local said: mut {string: string} = {}
      said["away"] = got_with("http://192.0.2.1:9", origin)
      said["all"] = got_with("socks5h://192.0.2.1:9", origin, "all_proxy")
      said["named"] = got_with("192.0.2.1:9", "http://localhost:" .. port .. "/")
      said["under"] = got_with("http://192.0.2.1:9", "http://app.localhost.:" .. port .. "/")
      said["bare"] = got_with("http://192.0.2.1:9", "127.0.0.1:" .. port .. "/")
      said["wild"] = got_with("http://192.0.2.1:9", "http://[::ffff:0.0.0.0]:" .. port .. "/")
      said["kept"] = got_with(here, origin)
      running:stop()
      for _, case in ipairs({ "away", "all", "named", "under", "bare" }) do
        assert(said[case] == "200 direct", case .. ": " .. tostring(said[case]))
      end
      -- Not every system connects to this spelling of the wildcard.
      assert(said["wild"]!:find("192.0.2.1", 1, true) == nil, said["wild"])
      assert(said["kept"] == "200 proxied", said["kept"])
    end,
  })
end

--- A program that is no task uploads through an https proxy to an https
--- origin that is slow to read: it waits, and the body goes whole. An
--- answer that comes with the body unread is heard at once. The program
--- is a client of the default.
local function test_a_large_upload_outside_a_task_goes_through_an_https_proxy(tmp: string)
  local fixtures = "testdata/tls/"
  local script = tmp .. "/post.tl"
  assert(Fs.write(tmp .. "/ca.pem", (assert(Fs.read(fixtures .. "ca.pem")))))
  assert(Fs.write(script, [[
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
return function(argv: {string}): integer
  for _, path in ipairs({ "slow", "refused-open", "refused-closed" }) do
    local got, why = Http.open("https://node.a.test/" .. path, { timeout_ns = Clock.seconds(30), method = "POST", roots = "none",
      ca = assert(Fs.read(assert(argv[1]))), body = ("x"):rep(20000000) })
    print(if got ~= nil then tostring(got.status) else "failed: " .. tostring(why) end)
    if got ~= nil then local _, _ = got:close() end
  end
  return 0
end
]]))
  local certs = Tls.certs(Tls.static({ { cert = assert(Fs.read(fixtures .. "a.pem")), key = assert(Fs.read(fixtures .. "a.key")) } }))
  local got_bytes, said, origin = 0, "", 0
  assert(Net.serve({
    listeners = { Net.tcp("127.0.0.1", 0) },
    tls = certs,
    serve = function(conn: Net.Conn)
      local head = ""
      while head:find("\r\n\r\n", 1, true) == nil do
        local chunk, _ = conn:read(1)
        if not (chunk is string) then return end
        head = head .. chunk
      end
      if head:sub(1, 8) == "CONNECT " then
        assert(conn:write("HTTP/1.1 200 OK\r\n\r\n"))
        local far <close> = assert(Net.connect(Net.tcp("127.0.0.1", origin), { timeout_ns = Clock.seconds(10) }))
        local back = Poll.spawn(function()
          local _, _ = Stream.copy(far, conn)
        end)
        local ended = Stream.copy(conn, far)
        -- An origin that takes no more may have answered: what it said
        -- goes on to its end.
        if ended ~= nil then back:cancel() end
        local _, _ = back:join()
        return
      end
      if head:find("^POST /refused") ~= nil then
        assert(conn:write("HTTP/1.1 413 Content Too Large\r\nContent-Length: 0\r\n\r\n"))
        -- The body stays unread; the first of these connections is open
        -- while the client hears the answer, and the second closes soon.
        local _, _ = Clock.sleep(if head:find("^POST /refused%-open") ~= nil then Clock.seconds(1) else Clock.ms(400) end)
        return
      end
      local _, _ = Clock.sleep(Clock.ms(500))
      while got_bytes < 20000000 do
        local chunk, _ = conn:read()
        if not (chunk is string) then return end
        got_bytes = got_bytes + #chunk
      end
      assert(conn:write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"))
    end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      origin = assert(addresses[1]!.port)
      Poll.spawn(function()
        local env = Env.all()
        env["https_proxy"] = "https://localhost:" .. tostring(addresses[1]!.port)
        env["no_proxy"] = nil
        local started = Test.cosmic({ "--standalone", script, tmp .. "/ca.pem" }, { env = env, stdout = "capture",
          stderr = "capture", timeout_ns = Clock.seconds(60) })
        local ran = assert(Child.run(started.argv, started.options))
        said = (ran.stdout or "") .. (ran.stderr or "")
        server:stop()
      end)
    end,
  }))
  assert(said == "200\n413\n413\n" and got_bytes == 20000000, said .. tostring(got_bytes))
end
