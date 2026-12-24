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
---   this test brings up, `cosmicnode`; its `tailscale serve` passes
---   port 81 to the unix socket `web.sock` of a directory this test sees,
---   beside its LocalAPI socket, `tailscaled.sock`; it is an exit node,
---   through which the test reaches `http://example.com/`;
--- - `derppeer`, tagged `tag:ci`, which sends only over DERP
---   (`TS_DEBUG_ALWAYS_USE_DERP`), serves `text:hello from derppeer` at
---   port 80 and runs a SOCKS5 server too.
---
--- The variable holds the control URL, a reusable auth key, the SOCKS5
--- ports of gopeer and derppeer on 127.0.0.1, and that directory, apart by
--- spaces. The tests reach
--- headscale and those ports on the host's loopback, so the workflow runs
--- it with COSMIC_TEST_SANDBOX=0: a sandboxed worker's loopback is its
--- own.

local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Env = require("cosmic.env")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Store = require("cosmic.tailnet.store")
local Tailnet = require("cosmic.tailnet")
local Tailscale = require("cosmic.tailscale")
local Test = require("cosmic.test")
local Web = require("cosmic.web")

Test.policy{
  env = { "COSMIC_TAILNET_INTEROP" },
  requires = { "env:COSMIC_TAILNET_INTEROP" },
  loopback = { "127.0.0.1" },
  timeout = 180,
}

local WAIT <const> = Clock.seconds(30)

--- What the variable names.
local record Setup
  url: string
  key: string
  --- gopeer's SOCKS5 port, and derppeer's.
  socks: integer
  tagged_socks: integer
  --- gopeer's /tmp.
  dir: string
end

local function setup(): Setup
  local text = Env.get("COSMIC_TAILNET_INTEROP") or ""
  local url, key, socks, tagged_socks, dir = text:match("^(%S+) (%S+) (%d+) (%d+) (/%S+)$")
  assert(url ~= nil, "COSMIC_TAILNET_INTEROP is not `<control url> <auth key> <socks5 port> <socks5 port> <dir>`: " .. text)
  return { url = url, key = key!, socks = math.tointeger(tonumber(socks!))!,
    tagged_socks = math.tointeger(tonumber(tagged_socks!))!, dir = dir! }
end

--- A node of this process, named `name`, which joins with the auth key.
local function new_node(at: Setup, name: string): Tailnet.Node
  return Tailnet.new{
    hostname = name, state = Store.memory(), auth_key = at.key, control_url = at.url, ephemeral = true,
    -- headscale's embedded DERP at an http server_url speaks plain HTTP.
    derp_http = true,
    log = function(line: string) print("node: " .. line) end,
  }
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

--- The body of a GET of / at `host` over `conn`, with the header lines
--- `more`.
local function get_over(conn: Net.Conn, host: string, more?: string): string
  assert(conn:write("GET / HTTP/1.1\r\nHost: " .. host .. "\r\nConnection: close\r\n" .. (more or "") .. "\r\n"))
  local reply = read_all(conn)
  assert(reply:match("^HTTP/1%.1 200 "), reply)
  return (reply:match("\r\n\r\n(.*)$") or "")
end

--- The body of a GET of / at `host`'s port 80 through `node`.
local function get(node: Tailnet.Node, host: string): string
  local conn <close> = assert(node:dial(host, 80, { timeout_ns = WAIT }))
  return get_over(conn, host)
end

--- A node registers with headscale by auth key, takes addresses in its
--- ranges and names its Go peers by the map; it fetches from a Go peer,
--- and from one that sends only over DERP, so the node takes what it
--- reads from headscale's DERP (what the node sends may still go
--- direct); and a Go peer dials it back, whom whois names by headscale's
--- user. The node's log lines are printed as they come, so a failure
--- shows them.
local function test_a_node_meets_headscale_and_go_peers()
  local at = setup()
  Poll.run(function()
    local node = new_node(at, "cosmicnode")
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
    local conn <close> = socks_dial(at.socks, addresses[1]!, 7000)
    assert(conn:write("hi"))
    assert(served:join(WAIT))
    assert(caller == "gopeer", "whois names the caller " .. caller)
    assert(user ~= "", "whois names no user")
    assert(heard == "hi", heard)
    assert(read_n(conn, 7) == "echo hi")
    node:close()
  end)
end

--- A Go peer carries the node to the internet once it is chosen: it looks
--- `example.com` up, whose page comes through it, and the address alone
--- serves as well. The other peer, which offers no way out, is refused.
local function test_a_go_peer_is_an_exit_node()
  local at = setup()
  Poll.run(function()
    local node = new_node(at, "exituser")
    assert(node:up(Clock.seconds(60)))
    local refused, why = node:use_exit_node("derppeer")
    assert(refused == nil and why.message:find("is no exit node", 1, true) ~= nil, tostring(why))
    assert(node:dial("example.com", 80, { timeout_ns = WAIT }) == nil)
    assert(node:use_exit_node("gopeer"))
    assert(#assert(node:status()).health == 0)
    assert(#get(node, "example.com") > 0)
    local conn <close> = assert(node:dial("example.com", 80, { timeout_ns = WAIT }))
    local address = assert(assert(conn:peer()).host)
    local again <close> = assert(node:dial(address, 80, { timeout_ns = WAIT }))
    assert(#get_over(again, "example.com") > 0)
    node:close()
  end)
end

--- Behind a real `tailscale serve`, [`Web.tailnet`] names who asked at the
--- socket named: this test's node as its user's, derppeer as a tagged
--- node, though each forges the headers that would name another; and nobody
--- where a process of this machine writes them to the socket itself.
local function test_an_app_behind_serve_names_who_asked()
  local at = setup()
  local path = at.dir .. "/web.sock"
  local daemon = assert(Tailscale.connect({ socket = at.dir .. "/tailscaled.sock", timeout_ns = WAIT }))
  local ready = false
  assert(Web.serve(Web.app{
    middleware = { Web.tailnet({ socket = path, client = daemon, required = false }) },
    routes = {
      Web.get("/", function(req: Web.Request): Web.Response
        local who = Web.who(req).tailnet
        if who == nil then return Web.text("nobody") end
        return Web.text(who.node.host_name .. " " .. who.login_name .. " tagged=" .. tostring(who.tagged))
      end),
    },
  }, { server = {
    listeners = { Net.unix(path) },
    on_ready = function(_: {Net.Address}, server: Net.Server)
      local _ <close> = Defer.new(function() server:stop() end)
      local node = new_node(at, "cosmicasker")
      assert(node:up(Clock.seconds(60)))
      local gopeer = assert(node:lookup("gopeer"))
      -- Each forges the other, and gopeer's own user.
      local function forged(address: string): string
        return "X-Forwarded-For: " .. address .. "\r\nTailscale-User-Login: forged@example.com\r\n"
      end
      local conn <close> = assert(node:dial("gopeer", 81, { timeout_ns = WAIT }))
      local person = get_over(conn, "gopeer", forged(assert(node:lookup("derppeer"))))
      assert(person:match("^cosmicasker%S* ci@?%S* tagged=false$"), person)
      local tagged_conn <close> = socks_dial(at.tagged_socks, gopeer, 81)
      local tagged = get_over(tagged_conn, "gopeer", forged(node:addresses()[1]!))
      assert(tagged:match("^derppeer %S+ tagged=true$"), tagged)
      local direct <close> = assert(Net.connect(Net.unix(path), { timeout_ns = WAIT }))
      assert(get_over(direct, "gopeer", "Tailscale-User-Login: forged@example.com\r\n") == "nobody")
      node:close()
      ready = true
    end,
  } }))
  assert(ready)
end
