--- Tailnet `connect` targets: their grammar ([`Grant.tailnet`]), the
--- check of a policy that holds them, and their resolution against a
--- node's status into the addresses the relay grants.

local Child = require("cosmic.child")
local Failure = require("cosmic.failure")
local Net = require("cosmic.net")
local type Stream = require("cosmic.stream")
local type TsStatus = require("cosmic.tailscale.node")
local Grant = require("cosmic.relay.grant")
local Sandbox = require("cosmic.sandbox")
local Tailscale = require("cosmic.tailscale")
local tailnet = require("cosmic.sandbox.tailnet")
local Test = require("cosmic.test")

Test.policy{ profiles = { "cosmic" }, loopback = { "127.0.0.1" }, requires = { "unix_socket" } }

local function peer(id: string, user: integer, addresses: {string}, tags: {string}): Tailscale.Peer
  return {
    id = id, host_name = id, dns_name = id .. ".tail1234.ts.net", os = "linux", user_id = user,
    addresses = addresses, tags = tags, online = true, active = false, exit_node = false,
    exit_node_option = false, relay = "", direct = "",
  }
end

local function status(peers?: {Tailscale.Peer}): Tailscale.Status
  local default: {Tailscale.Peer} = {
    peer("db1", 9, { "100.64.0.3", "fd7a:115c:a1e0:0:0:0:0:3" }, { "tag:db", "tag:prod" }),
    peer("db2", 9, { "100.64.0.4" }, { "tag:db" }),
    peer("laptop", 42, { "100.64.0.2" }, {}),
    peer("web", 42, { "100.64.0.5" }, { "tag:web" }),
    peer("guest", 7, { "100.64.0.6" }, {}),
  }
  return {
    version = "1.90.0", backend_state = "Running", addresses = { "100.64.0.1" }, health = {},
    tailnet = "example.com", magic_dns_suffix = "tail1234.ts.net", magic_dns = true, cert_domains = {},
    self = peer("box", 42, { "100.64.0.1" }, { "tag:db" }),
    peers = peers or default,
    users = {
      [42] = { id = 42, login_name = "Will@Example.com", display_name = "Will" },
      [9] = { id = 9, login_name = "tagged-devices", display_name = "Tagged Devices" },
      [7] = { id = 7, login_name = "guest@example.org", display_name = "Guest" },
    },
  }
end

--- The tailnet target `text` reads to; fails the test where it is none.
local function tailnet_of(text: string): Grant.Tailnet
  local read, why = Grant.tailnet(text)
  assert(read ~= nil, text .. ": " .. tostring(why))
  assert(read ~= false, text .. " is no tailnet target")
  return read
end

--- A tag or a user target reads to its canonical text; a text of
--- neither kind is left to Grant.parse, and a malformed one says why.
local function test_a_tailnet_target_reads_its_kind_name_and_port()
  local tag = tailnet_of("tag:db:5432")
  assert(tag.kind == "tag" and tag.name == "tag:db" and tag.port == 5432 and tag.text == "tag:db:5432", tag.text)
  local user = tailnet_of("user:Will@Example.com:*")
  assert(user.kind == "user" and user.name == "will@example.com" and user.port == 0, user.text)
  assert(user.text == "user:will@example.com:*", user.text)
  local github = tailnet_of("user:alice@github:22")
  assert(github.name == "alice@github", github.name)
  local other, _ = Grant.tailnet("example.com:443")
  assert(other == false, "a host:port target is no tailnet target")
  for _, text in ipairs({ "tag:9db:1", "tag:d_b:1", "user:will:1", "user:@x:1", "tag:db:0", "tag::1" }) do
    local read, why = Grant.tailnet(text)
    assert(read == nil and tostring(why) ~= "", text)
  end
  for _, kind in ipairs({ "tag", "user" }) do
    -- Each a name its kind takes, but for its length.
    local name = if kind == "tag" then "a" .. string.rep("b", 256) else string.rep("w", 250) .. "@example.com" end
    local long = kind .. ":" .. name .. ":1"
    local read, why = Grant.tailnet(long)
    assert(read == nil and tostring(why):find("a " .. kind .. " is at most 256 bytes", 1, true) ~= nil, tostring(why))
  end
end

--- A policy may hold tailnet targets, and a malformed one is refused
--- naming its place.
local function test_a_policy_holds_tailnet_targets()
  assert(Sandbox.check({ grants = { { connect = "tag:db:5432" }, { connect = "user:will@example.com:*" }, { connect = "example.com:443" } } }).ok)
  local verdict = Sandbox.check({ grants = { { connect = "example.com:443" }, { connect = "tag:9db:5432" } } })
  local ok, why = verdict.ok, verdict.why
  assert(not ok and why:find("$.grants[1].connect", 1, true) ~= nil and why:find("not a tailnet target", 1, true) ~= nil, why)
end

--- A tag grants each address of its peers, a user each of their
--- untagged peers', at the port, after the other targets; this node is
--- never granted, though it carries the tag.
local function test_targets_resolve_to_the_addresses_of_the_peers_they_name()
  local got = tailnet.resolved({ "example.com:443", "tag:db:5432", "user:will@example.com:*", "tag:none:1" }, status())
  assert(table.concat(got, " ") == "example.com:443 100.64.0.3:5432 [fd7a:115c:a1e0::3]:5432 100.64.0.4:5432 " ..
      "100.64.0.2:*", table.concat(got, " "))
  assert(not tailnet.named({ "example.com:443" }) and tailnet.named({ "a:1", "tag:db:1" }))
end

--- A policy with nothing of the tailnet is left as it was, unasked; one
--- whose daemon is not there fails the start, naming the target.
local function test_a_daemon_that_is_not_there_fails_the_start(tmp: string)
  local plain = assert(Sandbox.union({ grants = { { connect = "example.com:443" } } }))
  local same = assert(tailnet.policy(plain))
  assert(same == plain)
  local gone = assert(Tailscale.connect({ socket = tmp .. "/none.sock" }))
  local merged = assert(Sandbox.union({ grants = { { connect = "tag:db:5432" } } }))
  local none, why = tailnet.policy(merged, gone)
  assert(none == nil and tostring(why):find('^sandbox: connect "tag:db:5432" names nodes of the tailnet') ~= nil, why)
  local child, refused = Child.start({ "/bin/true" }, {
    timeout_ns = Child.FOREVER, policy = { grants = { { connect = "tag:db:5432" } } }, tailscale = gone,
  })
  assert(child == nil and refused.message:find('connect "tag:db:5432"', 1, true) ~= nil, refused)
end

--- An address outside Tailscale's ranges is never granted, whatever the
--- status says: a name, `*`, the loopback, a private or metadata address.
local function test_an_address_outside_the_tailnet_is_never_granted()
  local odd = status({
    peer("odd", 9, { "*", "evil.example.com", "127.0.0.1", "::1", "::ffff:10.0.0.1", "[::1]", "10.0.0.1",
      "169.254.169.254", "100.128.0.1", "100.63.255.255", "fd7a:115c:a1e1::1", "100.127.255.254" }, { "tag:db" }),
  })
  local got = tailnet.resolved({ "tag:db:5432" }, odd)
  assert(table.concat(got, " ") == "100.127.255.254:5432", table.concat(got, " "))
end

--- A host named `tag` or `user` is a name, as it was before tailnet
--- targets.
local function test_a_host_named_tag_is_still_a_name()
  local read, _ = Grant.tailnet("tag:443")
  assert(read == false, "tag:443 is a host named tag")
  assert(Sandbox.check({ grants = { { connect = "tag:443" }, { connect = "user:22" } } }).ok)
end

--- Stands in for tailscaled, sending `body` for `status`, while
--- `run` asks it, at the socket path it is given.
local function with_daemon(tmp: string, body: string, run: function(socket: string))
  local Array = require("cosmic.array")
  local Server = require("cosmic.http.server")
  assert(Server.serve{
    listeners = { Net.unix(tmp .. "/ts.sock") },
    on_stop = function(_: Net.Server) end,
    handle = function(req: Server.Request): Server.Reply
      if req.target == "/localapi/v0/status" then return { status = 200, body = body } end
      return { status = 404, body = "404 page not found\n" }
    end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      run(assert(Array.at(addresses, 1).path))
      server:stop()
    end,
  })
end

local STATUS_JSON <const> = [[{
  "Version": "1.90.0", "BackendState": "Running", "MagicDNSSuffix": "tail1234.ts.net",
  "Peer": {
    "nodekey:aa": {"ID": "nA", "HostName": "db1", "DNSName": "db1.tail1234.ts.net.", "OS": "linux",
      "UserID": 9, "TailscaleIPs": ["100.64.0.3"], "Tags": ["tag:db"], "Online": true, "Active": false,
      "ExitNode": false, "ExitNodeOption": false, "Relay": "", "CurAddr": ""}
  },
  "User": {"9": {"ID": 9, "LoginName": "tagged-devices", "DisplayName": "Tagged Devices"}}
}]]

--- A policy's tailnet targets are resolved through the daemon; one that
--- names no peer is refused, naming it, rather than granting nothing.
local function test_a_policy_resolves_through_the_daemon_and_refuses_a_target_of_no_peer(tmp: string)
  local said: mut {string} = {}
  with_daemon(tmp, STATUS_JSON, function(socket: string)
    local merged = assert(Sandbox.union({ grants = { { connect = "example.com:443" }, { connect = "tag:db:5432" } } }))
    local client = assert(Tailscale.connect({ socket = socket }))
    local run = assert(tailnet.policy(merged, client))
    local text = table.concat(Sandbox.connects(run), " ")
    said[#said + 1] = text
    local typo = assert(Sandbox.union({ grants = { { connect = "tag:dbs:5432" } } }))
    local _, why = tailnet.policy(typo, client)
    local said_why = tostring(why)
    said[#said + 1] = said_why
  end)
  assert(said[1] == "example.com:443 100.64.0.3:5432", said[1])
  assert(said[2] == 'sandbox: connect "tag:dbs:5432" names no peer of the tailnet that tailscaled lists', said[2])
end

--- A daemon that cannot be asked fails the start as the daemon's own
--- failure does (its kind and errno kept, [`Failure.within`]), with what
--- the sandbox was doing in front.
local function test_a_daemon_that_cannot_be_asked_keeps_the_cause(tmp: string)
  local merged = assert(Sandbox.union({ grants = { { connect = "tag:db:5432" } } }))
  local _, why = tailnet.policy(merged, assert(Tailscale.connect({ socket = tmp .. "/none.sock" })))
  assert(why ~= nil, "a daemon that is not there was asked")
  assert(tostring(why):find('which tailscaled was asked for: tailscale: ', 1, true) ~= nil, tostring(why))
end

--- A node that is not running knows no peers, which fails the start.
local function test_a_node_that_is_not_running_fails_the_start(tmp: string)
  local why = ""
  with_daemon(tmp, '{"Version": "1.90.0", "BackendState": "Stopped", "MagicDNSSuffix": ""}', function(socket: string)
    local merged = assert(Sandbox.union({ grants = { { connect = "tag:db:5432" } } }))
    local _, trouble = tailnet.policy(merged, assert(Tailscale.connect({ socket = socket })))
    why = tostring(trouble)
  end)
  assert(why:find("the node is Stopped, so it knows no peers", 1, true) ~= nil, why)
end

--- A policy that names nodes of the tailnet needs a client to ask; with
--- none, the start fails, naming the target and what to give.
local function test_a_tailnet_target_with_no_client_fails_the_start()
  local merged = assert(Sandbox.union({ grants = { { connect = "example.com:443" }, { connect = "tag:db:5432" } } }))
  local none, why = tailnet.policy(merged)
  assert(none == nil and tostring(why) ==
      'sandbox: connect "tag:db:5432" names nodes of the tailnet, so the start needs tailscale = a client (Tailscale.connect())',
    tostring(why))
  local child, refused = Child.start({ "/bin/true" }, {
    timeout_ns = Child.FOREVER, policy = { grants = { { connect = "tag:db:5432" } } },
  })
  assert(child == nil and refused.message:find("needs tailscale = a client", 1, true) ~= nil, refused)
end

--- A tailnet node routes the targets of its peers: an address a peer
--- has, and a peer's MagicDNS name. Its own address and name, another
--- address of 100.64.0.0/10, a bare name, `*` and any other host go
--- through the relay.
local function test_a_node_routes_the_targets_of_its_peers()
  local got = tailnet.routed({ "example.com:443", "100.64.0.3:5432", "[fd7a:115c:a1e0::3]:5432", "100.64.0.2:*",
    "db2.tail1234.ts.net:5432", "DB1.Tail1234.TS.net.:22", "db1:5432", "box.tail1234.ts.net:1", "100.64.0.1:1",
    "100.64.0.99:1", "*:443", "10.0.0.1:22", "100.128.0.1:1", "evil.tail1234.ts.net:1" }, status())
  assert(table.concat(got, " ") == "100.64.0.3:5432 [fd7a:115c:a1e0::3]:5432 100.64.0.2:* db2.tail1234.ts.net:5432 " ..
      "db1.tail1234.ts.net:22", table.concat(got, " "))
  -- An address or a name of the tailnet's that no peer has now is the start's to refuse.
  local stray = tailnet.stray({ "100.64.0.1:1", "100.64.0.99:1", "100.128.0.1:1", "100.64.0.3:22",
    "db2.tail1234.ts.net:22", "Gone.tail1234.TS.net.:22", "box.tail1234.ts.net:1", "eviltail1234.ts.net:1", "example.com:443" },
    status())
  assert(table.concat(stray, " ") == "100.64.0.1:1 100.64.0.99:1 gone.tail1234.ts.net:22 box.tail1234.ts.net:1", table.concat(stray, " "))
  assert(tailnet.routes(got, "DB2.tail1234.ts.net.", 5432), "a name is met in any case, with a final dot or not")
  assert(tailnet.routes(got, "100.64.0.3", 5432) and not tailnet.routes(got, "100.64.0.3", 5433))
  assert(tailnet.routes(got, "fd7a:115c:a1e0::3", 5432) and tailnet.routes(got, "100.64.0.2", 1))
  assert(tailnet.routes(got, "db2.tail1234.ts.net", 5432) and not tailnet.routes(got, "db2.tail1234.ts.net", 22))
  assert(not tailnet.routes(got, "example.com", 443) and not tailnet.routes(got, "100.64.0.9", 5432))
  -- A name is dialled at its peer's address of the tailnet, IPv4 first.
  assert(tailnet.peer_address(status(), "db1.tail1234.ts.net") == "100.64.0.3")
  assert(tailnet.peer_address(status(), "fd7a:115c:a1e0::3") == "fd7a:115c:a1e0::3")
  assert(tailnet.peer_address(status(), "box.tail1234.ts.net") == nil, "the node's own name is no peer's")
  assert(tailnet.peer_address(status(), "100.64.0.1") == nil, "the node's own address is no peer's")
end

--- A peer that control names outside the node's MagicDNS suffix has no
--- name here: a grant of a public host goes to that host, not to the peer.
--- Nor has any peer a name where the status holds no suffix. Its address
--- still routes.
local function test_a_peer_named_outside_the_suffix_routes_nothing()
  local function named(name: string, suffix: string): Tailscale.Status
    return { ...status({ { ...peer("db", 9, { "100.64.0.3" }, {}), dns_name = name } }), magic_dns_suffix = suffix }
  end
  for _, case in ipairs({ { "api.github.com", "tail1234.ts.net" }, { "eviltail1234.ts.net", "tail1234.ts.net" },
      { "tail1234.ts.net", "tail1234.ts.net" }, { "db.tail1234.ts.net", "" }, { "db.tail1234.ts.net.evil", "tail1234.ts.net" } }) do
    local name, suffix = case[1]!, case[2]!
    local seen = named(name, suffix)
    assert(tailnet.peer_address(seen, name) == nil, name .. " under " .. suffix)
    assert(table.concat(tailnet.routed({ name .. ":443", "100.64.0.3:443" }, seen), " ") == "100.64.0.3:443", name)
  end
  local dotted = named("DB.Tail1234.ts.net.", "Tail1234.TS.net.")
  assert(tailnet.peer_address(dotted, "db.tail1234.ts.net") == "100.64.0.3", "case and a final dot do not matter")
end

--- A node that stands in for a cosmic.tailnet one: its status is the
--- test's, and it dials nothing.
local class StandInNode is TsStatus.Dialer
  function status(self): (Tailscale.Status) | (nil, Failure)
    return status()
  end

  function dial_duplex(self, _host: string, _port: integer, _timeout_ns: integer): (Stream.Duplex) | (nil, Failure)
    return nil, Failure.new("a stand-in dials nothing")
  end
end

--- A start given both a tailscaled client and a node is refused.
local function test_a_start_takes_one_source_of_the_tailnet(tmp: string)
  local gone = assert(Tailscale.connect({ socket = tmp .. "/none.sock" }))
  local node: StandInNode = {}
  local child, refused = Child.start({ "/bin/true" }, {
    timeout_ns = Child.FOREVER, policy = { grants = { { connect = "tag:db:5432" } } }, tailscale = gone, tailnet = node,
  })
  assert(child == nil and refused!.message:find("tailscale and tailnet", 1, true) ~= nil, refused)
end

--- A node that is not up: it lists no peer, and has no suffix.
local class DownNode is TsStatus.Dialer
  function status(self): (Tailscale.Status) | (nil, Failure)
    return { ...status({}), backend_state = "NeedsLogin", magic_dns_suffix = "" }
  end

  function dial_duplex(self, _host: string, _port: integer, _timeout_ns: integer): (Stream.Duplex) | (nil, Failure)
    return nil, Failure.new("not dialled")
  end
end

--- A start whose node is not running is refused, though its policy names a
--- peer by its name alone, which would pass for a name of the host's DNS.
local function test_a_start_refuses_a_node_that_is_not_running()
  local node: DownNode = {}
  local child, refused = Child.start({ "/bin/true" }, { timeout_ns = Child.FOREVER, tailnet = node,
    policy = { grants = { { connect = "db1.tail1234.ts.net:5432" } } } })
  assert(child == nil and refused!.message:find("not running (its state is NeedsLogin)", 1, true) ~= nil, refused)
end

--- A start whose node does not have the suffix it pins is refused before
--- anything runs; a pin that is empty, or that holds no node, raises.
local function test_a_start_refuses_a_node_without_the_pinned_suffix()
  local node: StandInNode = {}
  local policy: Sandbox.Policy = { grants = { { connect = "db1.tail1234.ts.net:5432" } } }
  local child, refused = Child.start({ "/bin/true" }, {
    timeout_ns = Child.FOREVER, policy = policy, tailnet = node, tailnet_suffix = "tail9.ts.net",
  })
  assert(child == nil and refused!.message:find('not the "tail9.ts.net" that tailnet_suffix pins', 1, true) ~= nil, refused)
  local raising: {string: Child.Options} = {
    ["give tailnet and a policy"] = { timeout_ns = Child.FOREVER, policy = policy, tailnet_suffix = "tail1234.ts.net" },
    ["pins the node"] = { timeout_ns = Child.FOREVER, tailnet = node, tailnet_suffix = "tail1234.ts.net" },
    ["is empty"] = { timeout_ns = Child.FOREVER, policy = policy, tailnet = node, tailnet_suffix = "" },
  }
  for text, opts in pairs(raising) do
    local ran, raised = pcall(function() local _, _ = Child.start({ "/bin/true" }, opts) end)
    assert(not ran and tostring(raised):find(text, 1, true) ~= nil, tostring(raised))
  end
end
