--- What a node's peerapi answers an ingress server, and who may use
--- Funnel: the rules of Go's `peerapi.go`, `serve.go` and
--- `ipn.CheckFunnelAccess`.

local Clock = require("cosmic.clock")
local Ingress = require("cosmic.tailnet.ingress")
local type Json = require("cosmic.json")
local type Message = require("cosmic.http.message")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

local PORTS <const> = "https://tailscale.com/cap/funnel-ports"

local function test_funnel_access_reads_the_nodes_attributes()
  local function attributes(...: string): {string: Json.Value}
    local out: mut {string: Json.Value} = {}
    for _, name in ipairs({ ... }) do
      out[name] = true
    end
    return out
  end
  local function refused(caps: {string: Json.Value}, port: integer, what: string)
    local ok, why = Ingress.access(caps, port)
    assert(ok == nil and why.message:find(what, 1, true) ~= nil, tostring(why))
  end
  local all = attributes("https", "funnel", PORTS .. "?ports=443,8080-8090,10000")
  for _, port in ipairs({ 443, 8080, 8085, 8090, 10000 }) do
    assert(Ingress.access(all, port))
  end
  refused(all, 80, "port 80 is not open to Funnel: the policy allows 443,8080-8090,10000")
  refused(all, 8091, "port 8091")
  refused(attributes("funnel", PORTS .. "?ports=443"), 443, "HTTPS")
  refused(attributes("https", PORTS .. "?ports=443"), 443, "`funnel` node attribute")
  refused(attributes("https", "funnel"), 443, "port 443 is not open to Funnel")
  refused(attributes("https", "funnel", PORTS .. "-more?ports=443"), 443, "port 443")
  assert(Ingress.access(attributes("https", "funnel", PORTS .. "?ports=443%2C8443"), 8443))
end

local function test_a_request_is_judged()
  local listener = Ingress.listener(443, nil, 1, function() end)
  local host: Ingress.Host = {
    granted = true, domain = "site.example.ts.net",
    owns = function(bytes: string): boolean return bytes == "\100\64\0\1" end,
    tailnet = function(bytes: string): boolean return bytes:sub(1, 2) == "\100\64" end,
    listener = function(port: integer): Ingress.Listener?
      return if port == 443 then listener else nil end
    end,
  }
  --- The status of a good request with `changed` in it, 101 where it is taken.
  local function judged(changed: {string: string}, method?: string, target?: string): integer
    local headers: mut {string: string} = {
      host = "100.64.0.1:33000", ["tailscale-ingress-src"] = "203.0.113.7:4242",
      ["tailscale-ingress-target"] = "site.example.ts.net:443",
    }
    for name, value in pairs(changed) do
      headers[name] = value
    end
    local request: Message.Request = { method = method or "POST", target = target or "/v0/ingress",
      protocol = "HTTP/1.1", headers = headers, values = {}, body = "" }
    local ask, refusal = Ingress.judge(request, host)
    if ask == nil then return refusal.status end
    assert(ask.to == listener and ask.client.port == 4242)
    return 101
  end
  assert(judged({}) == 101)
  assert(judged({ host = "peer" }) == 101)
  assert(judged({ ["tailscale-ingress-target"] = "Site.Example.ts.net:443" }) == 101)
  for _, bad in ipairs({ "site.example.ts.net", "100.64.0.9:33000", "100.64.0.1", "" }) do
    assert(judged({ host = bad }) == 403, bad)
  end
  assert(judged({ referer = "http://a.example/" }) == 403)
  assert(judged({ origin = "http://a.example" }) == 403)
  assert(judged({}, "GET") == 405)
  assert(judged({}, "POST", "/v0/put/file") == 404)
  for _, bad in ipairs({ "", "203.0.113.7", "example.com:1", "100.64.0.9:4242", "[::ffff:100.64.0.9]:4242",
      "127.0.0.1:4242", "[::1]:4242" }) do
    assert(judged({ ["tailscale-ingress-src"] = bad }) == 400, bad)
  end
  for _, bad in ipairs({ "", "site.example.ts.net", ":443" }) do
    assert(judged({ ["tailscale-ingress-target"] = bad }) == 400, bad)
  end
  assert(judged({ ["tailscale-ingress-target"] = "site.example.ts.net:8443" }) == 403)
  assert(judged({ ["tailscale-ingress-target"] = "other.example.ts.net:443" }) == 403)
  assert(listener:close())
  assert(judged({}) == 503)
end

--- A peer that is no ingress server is refused with nothing of its
--- request read, and the node logs nothing of it.
local function test_a_peer_with_no_grant_is_refused_unread()
  Poll.run(function()
    local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local client <close> = assert(Net.connect(server.address))
    local logged = Ingress.serve(assert(server:accept()), {
      granted = false, domain = nil, owns = function(_: string): boolean return true end,
      tailnet = function(_: string): boolean return false end,
      listener = function(_: integer): Ingress.Listener? return nil end,
    })
    local answer = client:read()
    assert(logged == "" and answer is string and answer:match("^HTTP/1%.1 403 ") ~= nil, tostring(answer))
  end)
end

--- An accept whose wait has ended, but that is cancelled before it goes on, leaves what came.
local function test_an_accept_cancelled_as_one_comes_leaves_it()
  local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
  local listener <close> = Ingress.listener(443, Clock.seconds(5), 10, function() end)
  local coming = assert(Net.connect(server.address))
  Poll.run(function()
    local kind = "took one"
    local task = Poll.spawn(function()
      local conn, why = listener:accept()
      if conn == nil then kind = why.kind end
    end)
    assert(Clock.sleep(0))
    listener:offer(coming, Net.tcp("203.0.113.7", 4242))
    task:cancel()
    assert(task:join())
    assert(kind == "cancelled", kind)
  end)
  assert(assert(listener:accept(0)):close())
end

--- A cancelled task's accept leaves what is queued to the next call, and a
--- loop that always has a connection to take can be cancelled.
local function test_a_busy_accept_loop_can_be_cancelled()
  local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
  local listener <close> = Ingress.listener(443, Clock.seconds(5), 10, function() end)
  local queued = 10
  for _ = 1, queued do
    listener:offer(assert(Net.connect(server.address)), Net.tcp("203.0.113.7", 4242))
  end
  local kind, taken = "", 0
  Poll.run(function()
    local task = Poll.spawn(function()
      while taken < queued do
        local conn, why = listener:accept()
        if conn == nil then
          kind = why.kind
          return
        end
        taken = taken + 1
        assert(conn:close())
        -- Work that waits for nothing, longer in all than a task may hold the run.
        local began = Clock.monotonic_ns()
        while Clock.monotonic_ns() - began < Clock.ms(10) do end
      end
    end)
    assert(Clock.sleep(Clock.ms(1)))
    task:cancel()
    assert(task:join())
  end)
  assert(kind == "cancelled", kind)
  for _ = taken + 1, queued do
    assert(assert(listener:accept(0)):close())
  end
end
