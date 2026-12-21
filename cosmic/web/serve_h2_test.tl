--- [`Web.serve`] over HTTP/2: a Web app served over TLS answers a client
--- that chose `h2` by ALPN, as it answers one of HTTP/1.1.

local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local H2 = require("cosmic.http.h2")
local Net = require("cosmic.net")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Tls = require("cosmic.tls")
local Web = require("cosmic.web")

Test.policy{ loopback = { "127.0.0.1" }, grants = { { path = "testdata/tls", letters = "r" } } }

--- The fixture `name` of testdata/tls.
local function fixture(name: string): string
  return (assert(Fs.read("testdata/tls/" .. name)))
end

local function test_a_web_app_answers_a_request_over_tls_with_alpn_h2()
  local seen: mut {string} = {}
  local app = Web.app{ sink = { line = function(_self: Web.Sink, _text: string) end }, routes = {
    Web.post("/echo", function(req: Web.Request): Web.Response
      local raw = assert(req.raw)
      local line = raw.version .. " " .. tostring(assert(raw.tls).alpn)
      seen[#seen + 1] = line
      return Web.json({ said = req:text() or "" })
    end),
  } }
  local pair: Tls.Pair = { cert = fixture("a.pem"), key = fixture("a.key") }
  assert(Web.serve(app, {
    listeners = { Net.tcp("127.0.0.1", 0) },
    tls = Tls.certs(Tls.static({ pair }), { alpn = { "h2", "http/1.1" } }),
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local ok, trouble: boolean, any = pcall(function()
        local tls = assert(Tls.client({ roots = "none", ca = fixture("ca.pem"), alpn = { "h2" } }))
        local conn = assert(Net.connect(Array.at(addresses, 1), { tls = tls, server_name = "localhost",
          timeout_ns = Clock.seconds(10) }))
        assert(assert(conn:tls()).alpn == "h2")
        local client <close> = H2.client(conn, conn)
        local response <close> = assert(client:request({ method = "POST", path = "/echo", authority = "localhost",
          headers = { ["content-type"] = "text/plain" }, body = "over h2" }))
        assert(response.status == 200, tostring(response.status))
        assert(response.headers["content-type"]!:find("application/json", 1, true))
        local body = assert(Stream.read_all(response))
        assert(body == '{"said":"over h2"}', body)
      end)
      server:stop()
      assert(ok, tostring(trouble))
    end,
  }))
  assert(seen[1] == "HTTP/2 h2", tostring(seen[1]))
end
