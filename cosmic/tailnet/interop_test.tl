--- [`cosmic.tailnet`] against a real control server and real Go peers,
--- where every other tailnet test meets stand-ins written from reading
--- Go's code. It runs only where `COSMIC_TAILNET_INTEROP` is set, as the
--- tailnet-interop workflow sets it (.github/workflows/tailnet-interop.yml,
--- .github/scripts/tailnet-interop.sh): headscale's control and
--- embedded DERP at `http://127.0.0.1:8080`, and two `tailscale`
--- (tailscaled, userspace) nodes registered there:
---
--- - `gopeer`, which serves `text:hello from gopeer` over HTTP at port 80
---   and runs a SOCKS5 server on the host (tailscaled's
---   `--socks5-server`), through which the test has Go dial the node
---   this test brings up, `cosmicnode`;
--- - `derppeer`, which sends only over DERP (`TS_DEBUG_ALWAYS_USE_DERP`)
---   and serves `text:hello from derppeer` at port 80.
---
--- The variable holds the control URL, a reusable auth key and
--- gopeer's SOCKS5 port on 127.0.0.1, apart by spaces. The test reaches
--- headscale and that port on the host's loopback, so the workflow runs
--- it with COSMIC_TEST_SANDBOX=0: a sandboxed worker's loopback is its
--- own.

local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Store = require("cosmic.tailnet.store")
local Tailnet = require("cosmic.tailnet")
local Test = require("cosmic.test")

Test.policy{
  env = { "COSMIC_TAILNET_INTEROP" },
  requires = { "env:COSMIC_TAILNET_INTEROP" },
  loopback = { "127.0.0.1" },
  timeout = 180,
}

local WAIT <const> = Clock.seconds(30)

--- The control URL, auth key and SOCKS5 port the variable names.
local function setup(): string, string, integer
  local text = Env.get("COSMIC_TAILNET_INTEROP") or ""
  local url, key, port = text:match("^(%S+)%s+(%S+)%s+(%d+)%s*$")
  assert(url ~= nil and key ~= nil and port ~= nil,
    "COSMIC_TAILNET_INTEROP is not `<control url> <auth key> <socks5 port>`: " .. text)
  return url, key, math.tointeger(port)!
end

--- `n` bytes `conn` reads.
local function read_n(conn: Net.Conn, n: integer): string
  local got = ""
  while #got < n do
    local chunk, why = conn:read(n - #got)
    assert(chunk is string and chunk ~= "", "read " .. tostring(#got) .. " of " .. tostring(n) .. " bytes: " .. tostring(why))
    got = got .. chunk
  end
  return got
end

--- A connection to `host`'s `port`, dialed by Go's tailscaled through
--- its SOCKS5 server at 127.0.0.1's `socks` (RFC 1928, no auth, the
--- host as a domain name, which may be an address).
local function socks_dial(socks: integer, host: string, port: integer): Net.Conn
  local conn = assert(Net.connect(Net.tcp("127.0.0.1", socks), { timeout_ns = WAIT }))
  assert(conn:write("\5\1\0"))
  assert(read_n(conn, 2) == "\5\0", "the SOCKS5 server is no SOCKS5 server, or wants a login")
  assert(conn:write("\5\1\0\3" .. string.char(#host) .. host .. string.pack(">I2", port)))
  local head = read_n(conn, 4)
  assert(head:byte(1) == 5, "the SOCKS5 reply has version " .. tostring(head:byte(1)))
  assert(head:byte(2) == 0, "SOCKS5 CONNECT answered " .. tostring(head:byte(2)))
  local kind = head:byte(4)
  assert(kind == 1 or kind == 3 or kind == 4, "the SOCKS5 reply has address type " .. tostring(kind))
  local rest = if kind == 1 then 6 elseif kind == 4 then 18 else read_n(conn, 1):byte(1)! + 2 end
  local _ = read_n(conn, rest)
  return conn
end

--- Every byte `conn` reads until its peer closes.
local function read_all(conn: Net.Conn): string
  local got: mut {string} = {}
  while true do
    local chunk, why = conn:read()
    assert(chunk ~= nil, tostring(why))
    if chunk == false or chunk == "" then break end
    got[#got + 1] = chunk
  end
  return table.concat(got)
end

--- The body of a GET of / at `host`'s port 80 through `node`.
local function get(node: Tailnet.Node, host: string): string
  local conn <close> = assert(node:dial(host, 80, { timeout_ns = WAIT }))
  assert(conn:write("GET / HTTP/1.1\r\nHost: " .. host .. "\r\nConnection: close\r\n\r\n"))
  local reply = read_all(conn)
  assert(reply:match("^HTTP/1%.1 200 "), reply)
  return (reply:match("\r\n\r\n(.*)$") or "")
end

--- A node registers with headscale by auth key, takes addresses in its
--- ranges and names its Go peers by the map; it fetches from a Go peer,
--- and from one that sends only over DERP, so the node takes what it
--- reads from headscale's DERP (what the node sends may still go
--- direct); and a Go peer dials it back, whom whois names by headscale's
--- user. The node's log lines are printed as they come, so a failure
--- shows them.
local function test_a_node_meets_headscale_and_go_peers()
  local url, key, socks = setup()
  Poll.run(function()
    local node = Tailnet.new{
      hostname = "cosmicnode", state = Store.memory(), auth_key = key, control_url = url, ephemeral = true,
      -- headscale's embedded DERP at an http server_url speaks plain HTTP.
      derp_http = true,
      log = function(line: string) print("node: " .. line) end,
    }
    local listener = assert(node:listen(7000))
    assert(node:up(Clock.seconds(60)))
    local addresses = node:addresses()
    assert(#addresses == 2, table.concat(addresses, " "))
    assert(addresses[1]!:match("^100%."), addresses[1])
    assert(addresses[2]!:match("^fd7a:115c:a1e0:"), addresses[2])
    assert(node:lookup("gopeer") ~= nil, "gopeer is not in the map")

    assert(get(node, "gopeer") == "hello from gopeer")
    assert(get(node, "derppeer") == "hello from derppeer")
    -- Go takes this node's hybrid handshake, and answers its TSMP ping.
    local gopeer = ""
    for _, peer in ipairs(assert(node:netmap()).peers) do
      if peer.name:match("^gopeer%.") ~= nil then gopeer = peer.key end
    end
    local session = assert(assert(node.device):peer(gopeer), "the node has no WireGuard peer gopeer")
    assert(session.established and session.hybrid, "the session with gopeer is not hybrid")
    assert(assert(node:ping("gopeer", "TSMP", WAIT)).latency_ns > 0)

    -- Go dials this node's port 7000 from gopeer's own address: by
    -- the node's address, since headscale names a node that registers
    -- again while an earlier one holds its name `cosmicnode-1`. What
    -- the listener's side found is checked once it ends, so a failure
    -- there names itself rather than a closed connection.
    local caller = ""
    local user = ""
    local heard = ""
    local served = Poll.spawn(function()
      local conn <close> = assert(listener:accept(WAIT))
      local who, why = node:whois(assert(conn:peer()).host!)
      if who == nil or who == false then
        caller = "no one: " .. tostring(why)
        return
      end
      caller, user = who.node.host_name, who.user.login_name
      heard = read_n(conn, 2)
      assert(conn:write("echo " .. heard))
    end)
    local conn <close> = socks_dial(socks, addresses[1]!, 7000)
    assert(conn:write("hi"))
    assert(served:join(WAIT))
    assert(caller == "gopeer", "whois names the caller " .. caller)
    assert(user ~= "", "whois names no user")
    assert(heard == "hi", heard)
    assert(read_n(conn, 7) == "echo hi")
    node:close()
  end)
end
