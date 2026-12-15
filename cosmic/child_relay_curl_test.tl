--- A proxy-honouring client (curl) in a sandbox reaches a service of the
--- host's own loopback that a `connect` target names, at 127.0.0.1: its
--- `NO_PROXY` leaves that address out, so curl sends it to the relay
--- (internal/cosmic/relay_config.tl's `proxy_env`). The server is this test's own,
--- at 127.0.0.1 of the worker's network, which the relay, started in it,
--- reaches and the program's network of its own does not. Like
--- cosmic/child_relay_test.tl, it needs a sandbox that nests, and skips
--- itself where this host gives none.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
local type Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")
local ChildPolicy = require("internal.build.child_policy_fixture")

Test.policy{
  profiles = { "cosmic", "system" },
  loopback = { "127.0.0.1" },
  env = { "TMPDIR", "PATH" },
  grants = {
    { path = "o/bin", letters = "rx" },
    { path = "o/cosmic.db", letters = "r" }, { calls = "nest" },
  },
  requires = { "nest", "program:curl" },
}

--- Runs `body` in a run with an HTTP server at a port of 127.0.0.1 that
--- responds to every request with "hello from the host".
local function serving(body: function(port: integer))
  Net.with_loopback(function(conn: Net.Conn)
    local seen = ""
    while not seen:find("\r\n\r\n", 1, true) do
      local chunk, _ = conn:read(4096)
      if chunk == nil or chunk == false then break end
      seen = seen .. chunk
    end
    local _, _ = conn:write("HTTP/1.1 200 OK\r\nContent-Length: 19\r\nConnection: close\r\n\r\nhello from the host")
  end, body)
end

--- The "system" profile, `target` to connect to and each address of
--- `loopback`, as grants.
local function curl_grants(target: string, loopback?: {string}): {Sandbox.Grant}
  local out: mut {Sandbox.Grant} = { { profile = "system" }, { connect = target } }
  for _, address in ipairs(loopback or {}) do
    out[#out + 1] = { loopback = address }
  end
  return out
end

--- curl, in a sandbox whose policy grants `target`, asked for `url` through
--- a CONNECT tunnel (-p) where it uses the proxy; its output and exit code.
local function curl(target: string, url: string, loopback?: {string}): string, integer
  local out, code = "", -1
  local result, why = Child.run({ "curl", "-sS", "-p", "--max-time", "20", url }, {
    policy = { grants = curl_grants(target, loopback) },
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
  if result == nil then
    if ChildPolicy.unsandboxable(tostring(why)) then Test.skip(tostring(why)) end
    error("the start was refused: " .. tostring(why))
  end
  out, code = (result.stdout or "") .. (result.stderr or ""), result.code or -1
  return out, code
end

--- A service of the host's own loopback, granted at 127.0.0.1, is reached:
--- curl sends it through the relay because NO_PROXY no longer names it.
--- An address the policy declares under `loopback` stays direct: curl dials
--- it in the sandbox's own network, where nothing listens (exit 7), and the
--- relay is never asked (through it curl would report a CONNECT tunnel the
--- relay refused).
local function test_a_declared_loopback_address_stays_direct()
  serving(function(port: integer)
    local out, code = curl("127.0.0.1:" .. tostring(port), "http://127.0.0.2:" .. tostring(port) .. "/", { "127.0.0.2" })
    -- Not out:find("403"): the port, chosen by the kernel, may hold those digits.
    assert(code == 7 and out:find("Failed to connect to 127.0.0.2", 1, true) ~= nil and
        out:find("CONNECT", 1, true) == nil, "exit " .. tostring(code) .. ": " .. out)
  end)
end

local function test_a_proxy_client_reaches_a_granted_host_loopback_service()
  serving(function(port: integer)
    local out, code = curl("127.0.0.1:" .. tostring(port), "http://127.0.0.1:" .. tostring(port) .. "/")
    assert(code == 0 and out:find("hello from the host", 1, true) ~= nil, "exit " .. tostring(code) .. ": " .. out)
  end)
end
