--- The plan of a start's routes (internal/cosmic/route_plan.tl), and the
--- dial that answers a relay by it: what it routes, by what, and what it
--- refuses though the relay asks for it.

local Failure = require("cosmic.failure")
local type RelayRoute = require("internal.cosmic.relay_route")
local RoutePlan = require("internal.cosmic.route_plan")
local type Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local type TsStatus = require("cosmic.tailscale.node")

Test.policy{}

--- A tailnet with one peer, `db`, under `suffix`; none where `gone`.
local function status(suffix: string, gone: boolean): TsStatus.Status
  local db: TsStatus.Peer = {
    id = "db", host_name = "db", dns_name = "db." .. suffix, os = "linux", user_id = 9, addresses = { "100.64.0.9" },
    tags = { "tag:db" }, online = true, active = false, exit_node = false, exit_node_option = false, relay = "",
    direct = "",
  }
  local peers: {TsStatus.Peer} = if gone then {} else { db } end
  return {
    version = "cosmic", backend_state = "Running", addresses = { "100.64.0.1" }, health = {}, tailnet = suffix,
    magic_dns_suffix = suffix, magic_dns = true, cert_domains = {}, peers = peers, users = {},
  }
end

--- A node whose map a test changes, and which fails each dial naming what
--- it was asked for.
local class Node is TsStatus.Dialer
  mut suffix: string
  mut gone: boolean

  function status(self): (TsStatus.Status) | (nil, Failure)
    return status(self.suffix, self.gone)
  end

  function dial_duplex(self, host: string, port: integer, _timeout_ns: integer): (Stream.Duplex) | (nil, Failure)
    return nil, Failure.new("the node dials " .. host .. " " .. tostring(port))
  end
end

--- A route of the caller's own that fails naming what it was asked for.
local function own(host: string, port: integer, _timeout_ns: integer): (Stream.Duplex) | (nil, Failure)
  return nil, Failure.new("the caller dials " .. host .. " " .. tostring(port))
end

--- What `dial` says of `host` at `port`.
local function said(dial: RelayRoute.Dial, host: string, port: integer): string
  local conn, why = dial(host, port, 1)
  assert(conn == nil, "a test's dial made a connection")
  return why!.message
end

--- A target goes by the caller's route first, then by the node; the relay
--- asking for any other -- another port, a host granted but not routed, one
--- nothing grants -- is refused and nothing is dialled.
local function test_only_a_routed_target_is_dialled()
  local node: Node = { suffix = "tail1234.ts.net", gone = false }
  local plan = assert(RoutePlan.of({ "svc:8080", "100.64.0.9:22", "db.tail1234.ts.net:5432", "example.com:443" }, {
    routes = { ["svc:8080"] = own, ["100.64.0.9:22"] = own }, node = node, status = node:status()!,
  }))
  assert(table.concat(plan.routed, " ") == "100.64.0.9:22 svc:8080 db.tail1234.ts.net:5432", table.concat(plan.routed, " "))
  assert(plan.own == 2)
  assert(said(plan.dial, "SVC.", 8080) == "the caller dials SVC. 8080")
  assert(said(plan.dial, "100.64.0.9", 22) == "the caller dials 100.64.0.9 22", "the caller's route comes before the node's")
  assert(said(plan.dial, "db.tail1234.ts.net", 5432) == "the node dials 100.64.0.9 5432")
  for _, host in ipairs({ "svc", "example.com", "other.example", "100.64.0.9" }) do
    assert(said(plan.dial, host, 443) == "not routed: " .. host .. " port 443 is not a routed target of the policy", host)
  end
end

--- With no node, a target no route of the caller's names is refused.
local function test_a_plan_with_no_node_refuses_the_rest()
  local plan = assert(RoutePlan.of({ "svc:8080", "db:5432" }, { routes = { ["svc:8080"] = own } }))
  assert(said(plan.dial, "db", 5432):find("not routed: db port 5432", 1, true) ~= nil)
  local none = assert(RoutePlan.of({ "db:5432" }, {}))
  assert(#none.routed == 0 and none.own == 0)
end

--- The node's map is read again at each dial: a peer that has left since is
--- not dialled, nor is any once the node has another suffix than the one
--- pinned.
local function test_a_dial_goes_by_the_map_of_now()
  local node: Node = { suffix = "tail1234.ts.net", gone = false }
  local plan = assert(RoutePlan.of({ "db.tail1234.ts.net:5432", "100.64.0.9:5432" }, {
    node = node, status = node:status()!, suffix = "tail1234.ts.net",
  }))
  node.gone = true
  assert(said(plan.dial, "db.tail1234.ts.net", 5432) == "tailnet: db.tail1234.ts.net is not a peer of the tailnet")
  node.gone, node.suffix = false, "github.com"
  assert(said(plan.dial, "100.64.0.9", 5432):find("that tailnet_suffix pins", 1, true) ~= nil)
end

--- An address or a name of the tailnet that no peer has is refused, not
--- left to the host's network, unless the caller routes it.
local function test_a_target_of_no_peer_is_refused()
  local node: Node = { suffix = "tail1234.ts.net", gone = false }
  local none, why = RoutePlan.of({ "100.64.0.8:22" }, { node = node, status = node:status()! })
  assert(none == nil and why:find('connect "100.64.0.8:22" belongs to the tailnet, but no peer', 1, true) ~= nil, why)
  local gone, gone_why = RoutePlan.of({ "db.tail1234.ts.net:22" }, { node = node, status = status("tail1234.ts.net", true) })
  assert(gone == nil and gone_why:find('connect "db.tail1234.ts.net:22" belongs to the tailnet', 1, true) ~= nil, gone_why)
  local plan = assert(RoutePlan.of({ "100.64.0.8:22" }, {
    routes = { ["100.64.0.8:22"] = own }, node = node, status = node:status()!,
  }))
  assert(said(plan.dial, "100.64.0.8", 22) == "the caller dials 100.64.0.8 22")
end

--- A start may pin the suffix its node has, which is control's word
--- otherwise: a node with another, or with none, is not taken, and what
--- control says is quoted with nothing a terminal acts on.
local function test_a_pinned_suffix_refuses_a_node_with_another()
  local good = status("tail1234.ts.net", false)
  assert(RoutePlan.unpinned(good, nil) == "" and RoutePlan.unpinned(good, "Tail1234.TS.net.") == "")
  local why = RoutePlan.unpinned(status("github.com", false), "tail1234.ts.net")
  assert(why == 'the tailnet node\'s MagicDNS suffix is "github.com", not the "tail1234.ts.net" that tailnet_suffix pins', why)
  local bare = RoutePlan.unpinned(status("", true), "tail1234.ts.net")
  assert(bare == 'the tailnet node has no MagicDNS suffix, and tailnet_suffix pins "tail1234.ts.net"', bare)
  local strange = RoutePlan.unpinned(status("a\27[2Jb" .. ("x"):rep(9000), false), "tail1234.ts.net")
  assert(strange:find("\27", 1, true) == nil and strange:find('"a?[2jb', 1, true) ~= nil and #strange < 400, strange)
end
