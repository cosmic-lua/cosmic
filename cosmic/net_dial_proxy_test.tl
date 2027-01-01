--- [`Net.dial`], and what connects with it, through the proxy that the environment names. The proxy is that of
--- [`cosmic.net.proxy`], on this machine.

local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local NetProxy = require("cosmic.net.proxy")
local Poll = require("cosmic.poll")
local ProxyEnv = require("internal.build.proxy_env_fixture")
local Server = require("cosmic.http.server")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Tls = require("cosmic.tls")
local TlsFixture = require("internal.build.tls_fixture")
local WebSocket = require("cosmic.http.websocket")

-- The files alone: with a whole directory granted, an older Linux refuses the sockets of a mounted connection.
Test.policy{ loopback = { "127.0.0.1" }, grants = {
  { path = "testdata/tls/a.pem", letters = "r" }, { path = "testdata/tls/a.key", letters = "r" }, { path = "testdata/tls/ca.pem", letters = "r" },
} }

local WITHIN <const> = Clock.seconds(20)

local with = ProxyEnv.with

--- Runs `call` in a run with the address of a proxy, `HOST:PORT`, that leads to `origin` for each host but
--- "refused.test", and with the targets that it was asked for. The proxy is over TLS with `certs`, if they are given.
local function proxied(origin: integer, call: function(at: string, asked: {string}), certs?: Tls.Certs)
  local asked: mut {string} = {}
  local function dial(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
    asked[#asked + 1] = host .. " " .. tostring(port)
    if host == "refused.test" then return nil, NetProxy.outside("the rules refuse it") end
    return Net.connect(Net.tcp("127.0.0.1", origin), { timeout_ns = timeout_ns })
  end
  Net.with_loopback(function(conn: Net.Conn)
    if certs ~= nil and not conn:serve_tls(certs) then return end
    NetProxy.serve(conn, { dial = dial, password = "sesame" })
  end, function(port: integer)
    call("cosmic:sesame@" .. (if certs ~= nil then "localhost:" else "127.0.0.1:" end) .. tostring(port), asked)
  end)
end

--- Runs `call` with the port of a server that speaks first, and then sends back what it gets.
local function greeting(call: function(port: integer))
  Net.with_loopback(function(conn: Net.Conn)
    if not conn:write("hello ") then return end
    local got, _ = conn:read()
    if got is string then local _, _ = conn:write(got) end
  end, call)
end

--- Holds that `conn` is one to the server of [`greeting`].
local function greets(conn: Net.Conn)
  local open <close> = conn
  assert(open:write("there"))
  local got = ""
  while #got < #"hello there" do
    local more, why = open:read()
    if not (more is string) then error("it ended: " .. tostring(why)) end
    got = got .. more
  end
  assert(got == "hello there", got)
end

local function test_a_dial_goes_through_each_kind_of_proxy()
  greeting(function(port: integer)
    proxied(port, function(at: string, asked: {string})
      for i, set in ipairs({ { https_proxy = "http://" .. at }, { ALL_PROXY = "socks5h://" .. at } }) do
        with(set, function()
          greets(assert(Net.dial("files.test", 564, { timeout_ns = WITHIN })))
        end)
        assert(#asked == i and asked[i] == "files.test 564", table.concat(asked, ", "))
      end
      with({ https_proxy = "http://" .. at }, function()
        greets(assert(Net.dial("files.test", 564, { timeout_ns = WITHIN, addresses = { "192.0.2.7" } })))
        assert(asked[3] == "192.0.2.7 564", asked[3])
      end)
    end)
  end)
end

local function test_a_dial_goes_through_a_proxy_over_tls()
  greeting(function(port: integer)
    proxied(port, function(at: string, asked: {string})
      assert(Env.with("SSL_CERT_FILE", "testdata/tls/ca.pem", function()
        with({ https_proxy = "https://" .. at }, function()
          greets(assert(Net.dial("files.test", 564, { timeout_ns = WITHIN })))
        end)
      end))
      assert(asked[1] == "files.test 564", asked[1])
    end, TlsFixture.certs())
  end)
end

local function test_a_dial_past_the_proxy()
  greeting(function(port: integer)
    local here = { "127.0.0.1" }
    -- Nothing listens at port 1.
    with({ https_proxy = "http://127.0.0.1:1", no_proxy = "near.test" }, function()
      greets(assert(Net.dial("127.0.0.1", port, { timeout_ns = WITHIN })))
      greets(assert(Net.dial("localhost", port, { timeout_ns = WITHIN, addresses = here })))
      greets(assert(Net.dial("db.near.test", port, { timeout_ns = WITHIN, addresses = here })))
      greets(assert(Net.dial("far.test", port, { timeout_ns = WITHIN, addresses = here, proxy = false })))
      local conn, why = Net.dial("far.test", port, { timeout_ns = WITHIN, addresses = here })
      assert(conn == nil and why.errno == sys.ECONNREFUSED, tostring(why))
    end)
    with({ http_proxy = "http://127.0.0.1:1" }, function()
      greets(assert(Net.dial("far.test", port, { timeout_ns = WITHIN, addresses = here })))
    end)
  end)
end

local function test_a_failure_names_the_proxy_and_its_variable()
  proxied(1, function(at: string)
    with({ https_proxy = "http://" .. at }, function()
      local conn, why = Net.dial("refused.test", 22, { timeout_ns = WITHIN })
      local text = tostring(why)
      assert(conn == nil and text:find("^refused%.test:22: the proxy at 127%.0%.0%.1 port %d+, which https_proxy names: it answered 403") ~= nil, text)
      assert(text:find("sesame", 1, true) == nil, text)
      local _, public = Net.dial("far.test", 22, { public_only = true })
      assert(tostring(public):find("public_only does not work through the proxy that https_proxy names", 1, true) ~= nil, tostring(public))
    end)
    with({ https_proxy = "ftp://proxy.test" }, function()
      local _, why = Net.dial("far.test", 22)
      assert(tostring(why):find("far.test:22: https_proxy uses unsupported proxy scheme", 1, true) == 1, tostring(why))
    end)
  end)
end

local function test_a_proxy_that_does_not_answer_ends_at_the_timeout()
  local silent <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  with({ https_proxy = "http://127.0.0.1:" .. tostring(silent.address.port) }, function()
    local conn, why = Net.dial("far.test", 22, { timeout_ns = Clock.ms(50) })
    assert(conn == nil and why.kind == "timeout", tostring(why))
  end)
end

local function test_tls_to_the_host_goes_inside_the_tunnel()
  local client = assert(Tls.client({ roots = "none", ca = TlsFixture.read("ca.pem") }))
  local certs = TlsFixture.certs()
  Net.with_loopback(function(conn: Net.Conn)
    if conn:serve_tls(certs) then local _, _ = conn:write("secret") end
  end, function(port: integer)
    proxied(port, function(at: string)
      with({ https_proxy = "http://" .. at }, function()
        local conn <close> = assert(Net.dial("node.a.test", 443, { tls = client, timeout_ns = WITHIN }))
        assert(conn:tls() ~= nil and conn:read() == "secret")
        local other, why = Net.dial("other.test", 443, { tls = client, timeout_ns = WITHIN })
        assert(other == nil and tostring(why):find("other.test:443: ", 1, true) == 1, tostring(why))
      end)
    end)
  end)
end

--- More than one TLS record or one read holds.
local LONG <const> = ("from afar"):rep(20000)

--- The files of a server at a path: one file, "note".
local function note(path: string): Directory.File?
  if path == "" then return { names = function(): {string} return { "note" } end } end
  if path == "note" then return { read = function(): string return LONG end } end
  return nil
end

local function test_files_are_mounted_through_a_proxy(tmp: string)
  assert(Server.serve({
    listeners = { Net.tcp("127.0.0.1", 0) }, clear = { Net.tcp("127.0.0.1", 0) }, tls = TlsFixture.certs(), grace_ns = 0,
    handle = function(request: Server.Request): Server.Reply
      return Directory.accept(request, note)
    end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      Poll.spawn(function()
        local ran, raised = pcall(function()
          local plain <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
          local _files <close> = Directory.serve_connections(plain, function(_: Net.Conn): Directory.At?
            return note
          end)
          local ports <const>: {string: integer} = { ["tcp://node.a.test:564"] = plain.address.port!,
            ["ws://node.a.test:80/9p"] = addresses[2]!.port!, ["wss://node.a.test:443/9p"] = addresses[1]!.port! }
          for url, port in pairs(ports) do
            for _, scheme in ipairs({ "http", "https" }) do
              proxied(port, function(at: string, asked: {string})
                assert(Env.with("SSL_CERT_FILE", "testdata/tls/ca.pem", function()
                  with({ https_proxy = scheme .. "://" .. at }, function()
                    local _mounted <close> = assert(Directory.mount(tmp .. "/far", url))
                    assert(assert(Fs.read(tmp .. "/far/note")) == LONG)
                    local held: Directory.Served
                    if url:sub(1, 3) == "tcp" then
                      held = assert(Directory.mount_connection(tmp .. "/held", assert(Net.dial("node.a.test", 564))))
                    else
                      held = assert(Directory.mount_websocket(tmp .. "/held", assert(WebSocket.connect(url))))
                    end
                    local _held <close> = held
                    assert(assert(Fs.read(tmp .. "/held/note")) == LONG)
                  end)
                end))
                assert(asked[1] == "node.a.test " .. tostring(url:match("%d+")), asked[1])
              end, if scheme == "https" then TlsFixture.certs() else nil end)
            end
          end
        end)
        server:stop()
        assert(ran, tostring(raised))
      end)
    end,
  }))
end

local function test_a_websocket_goes_through_the_proxy_for_https()
  assert(Server.serve({
    listeners = { Net.tcp("127.0.0.1", 0) }, grace_ns = 0,
    handle = function(request: Server.Request): Server.Reply
      return WebSocket.accept(request, function(socket: WebSocket.Socket)
        assert(socket:send(assert(request.headers["host"])))
      end)
    end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      Poll.spawn(function()
        local ran, raised = pcall(function()
          proxied(addresses[1]!.port!, function(at: string, asked: {string})
            with({ https_proxy = "http://" .. at, http_proxy = "http://127.0.0.1:1" }, function()
              local socket = assert(WebSocket.connect("ws://chat.test/", { timeout_ns = WITHIN }))
              assert(assert(socket:receive()).data == "chat.test")
              local _, _ = socket:close()
              assert(asked[1] == "chat.test 80", asked[1])
            end)
          end)
        end)
        server:stop()
        assert(ran, tostring(raised))
      end)
    end,
  }))
end
