--- What tailscaled answers at its socket, answered for the tab's own node, so that `cosmic tailscale status`, `whois` and
--- `ping` do here what they do elsewhere. [`cosmic.tailscale`] is the client, and says what each field is.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Message = require("cosmic.http.message")
local Tailnet = require("cosmic.tailnet")
local type Tailscale = require("cosmic.tailscale")
local type TsNode = require("cosmic.tailscale.node")
local Url = require("cosmic.url")

--- What is asked of a node: a [`Tailnet.Node`]'s own, or a test's.
local record Node
  status: function(): (TsNode.Status) | (nil, Failure)
  whois: function(address: string): (Tailscale.WhoIs | false) | (nil, Failure)
  ping: function(target: string, kind: Tailnet.PingKind): (Tailnet.Ping) | (nil, Failure)
end

local record LocalApi
  type Node = Node
end

--- What a ping may take.
local WAIT <const> = Clock.seconds(5)

local KINDS <const>: {string: Tailnet.PingKind} = { disco = "disco", TSMP = "TSMP" }

local function strings(list: {string}): Json.Value
  local out: mut {Json.Value} = {}
  for i, one in ipairs(list) do
    out[i] = one
  end
  return Json.array(out)
end

local function user(one: TsNode.User): Json.Value
  return { ID = one.id, LoginName = one.login_name, DisplayName = one.display_name, ProfilePicURL = one.picture_url or "" }
end

local function peer(one: TsNode.Peer): Json.Value
  return { ID = one.id, HostName = one.host_name, DNSName = one.dns_name, OS = one.os, UserID = one.user_id,
    TailscaleIPs = strings(one.addresses), Tags = strings(one.tags), Online = one.online, Active = one.active,
    ExitNode = one.exit_node, ExitNodeOption = one.exit_node_option, Relay = one.relay, CurAddr = one.direct,
    LastSeen = one.last_seen or "", KeyExpiry = one.key_expiry or "", LastHandshake = one.last_handshake or "",
    RxBytes = one.rx_bytes or Json.null, TxBytes = one.tx_bytes or Json.null }
end

local function status(one: TsNode.Status, peers: boolean): Json.Value
  local own = one.self
  local all: mut {string: Json.Value} = {}
  local users: mut {string: Json.Value} = {}
  if peers then
    for i, other in ipairs(one.peers) do
      -- Go's key here is the peer's public key, which the client does not read.
      all[tostring(i)] = peer(other)
    end
    for id, who in pairs(one.users) do
      users[tostring(id)] = user(who)
    end
  end
  return { Version = one.version, BackendState = one.backend_state, AuthURL = one.auth_url or "",
    TailscaleIPs = strings(one.addresses), Self = if own ~= nil then peer(own) else Json.null end, Health = strings(one.health),
    MagicDNSSuffix = one.magic_dns_suffix,
    CurrentTailnet = { Name = one.tailnet, MagicDNSSuffix = one.magic_dns_suffix, MagicDNSEnabled = one.magic_dns },
    CertDomains = strings(one.cert_domains), Peer = all, User = users }
end

local function whois(one: Tailscale.WhoIs): Json.Value
  local node = one.node
  local caps: mut {string: Json.Value} = {}
  for name, values in pairs(one.caps) do
    caps[name] = Json.array(values)
  end
  return { Node = { ID = node.id, StableID = node.stable_id, Name = node.name, User = node.user_id,
    Addresses = strings(node.addresses), Tags = strings(node.tags), Hostinfo = { Hostname = node.host_name, OS = node.os } },
    UserProfile = user(one.user), CapMap = caps }
end

local function said(code: integer, text: string, kind?: string): string
  return assert(Message.format_response{ status = code, body = text,
    headers = { ["Content-Type"] = kind or "text/plain", Connection = "close" } })
end

local function json(value: Json.Value): string
  local text, why = Json.encode(value)
  if text == nil then return said(500, why.message) end
  return said(200, text, "application/json")
end

--- The tab's own `node`, as [`LocalApi.answer`] asks it.
function LocalApi.of(node: Tailnet.Node): Node
  return {
    status = function(): (TsNode.Status) | (nil, Failure) return node:status() end,
    whois = function(address: string): (Tailscale.WhoIs | false) | (nil, Failure)
      return node:whois(address)
    end,
    ping = function(target: string, kind: Tailnet.PingKind): (Tailnet.Ping) | (nil, Failure)
      return node:ping(target, kind, WAIT)
    end,
  }
end

--- The response to `request`, both as HTTP/1.1 writes them. With no `node`, `why` says why the tab has none.
--- An `agent`'s program reads what the node knows, and reaches no machine.
function LocalApi.answer(request: string, node: Node?, why: string, agent: boolean): string
  local read = Message.request_reader():feed(request)
  local asked = read.request
  if asked == nil then
    return said(400, if read.reason ~= "" then read.reason else "no whole request" end)
  end
  local path, rest = asked.target:match("^([^?]*)%??(.*)$")
  local query = Url.decode_query(rest or "")
  if query == nil then return said(400, "a query that cannot be read") end
  local function given(name: string): string? return Url.query_first(query, name) end
  local what = asked.method .. " " .. (path or "")
  if what == "GET /localapi/v0/status" then
    if node == nil then
      return json(status({ version = "", backend_state = "Stopped", addresses = {}, health = { why }, tailnet = "",
        magic_dns_suffix = "", magic_dns = false, cert_domains = {}, peers = {}, users = {} }, true))
    end
    local now, lost = node.status()
    if now == nil then return said(500, lost.message) end
    return json(status(now, given("peers") ~= "false"))
  elseif what == "GET /localapi/v0/whois" then
    if node == nil then return said(500, why) end
    if given("svc_name") ~= nil then return said(501, "the tab hosts no Tailscale Service") end
    local who, lost = node.whois(given("addr") or "")
    if who == nil then return said(500, lost.message) end
    if who == false then return said(404, "no node has this address") end
    return json(whois(who))
  elseif what == "POST /localapi/v0/ping" then
    if node == nil then return said(500, why) end
    if agent then
      return said(403, "a ping reaches a machine, and an agent's program reaches one by a connection that you allow")
    end
    local kind = KINDS[given("type") or "disco"]
    if kind == nil then return said(501, "the tab's node sends disco and TSMP pings alone") end
    local pong, lost = node.ping(given("ip") or "", kind)
    if pong == nil then return json({ Err = lost.message }) end
    return json({ LatencySeconds = pong.latency_ns / 1e9, Endpoint = pong.endpoint or "", DERPRegionCode = pong.derp_region or "" })
  end
  return said(501, "the tab's own node answers status, whois and ping alone")
end

return LocalApi
