--- [`cosmic.tailnet`]: nodes of one process joined by a stand-in control
--- server and a stand-in socket. The control stand-in registers nodes,
--- numbers them and streams each a map, built as JSON and read by
--- [`cosmic.tailnet.control_map`] as control's own would be; the socket
--- stand-in hands each WireGuard datagram straight to the socket of the
--- peer it is for. Everything between (WireGuard, the stack, the filter,
--- whois, the store) is the node's own.

local Acme = require("cosmic.acme")
local Bench = require("cosmic.bench")
local HeldClock = require("cosmic.clock.testing")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Control = require("cosmic.tailnet.control")
local ControlMap = require("cosmic.tailnet.control_map")
local DerpMap = require("cosmic.tailnet.derp_map")
local Directory = require("cosmic.directory")
local Dns = require("cosmic.dns")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Key = require("cosmic.key")
local Magicsock = require("cosmic.tailnet.magicsock")
local Member = require("cosmic.tailnet.member")
local Message = require("cosmic.http.message")
local Net = require("cosmic.net")
local Netstack = require("cosmic.netstack")
local NetstackFixture = require("internal.build.netstack_fixture")
local Offers = require("cosmic.tailscale.offers")
local Packet = require("cosmic.netstack.packet")
local Poll = require("cosmic.poll")
local NetProxy = require("cosmic.net.proxy")
local Proxy = require("cosmic.tailnet.proxy")
local Router = require("cosmic.net.router")
local Store = require("cosmic.tailnet.store")
local Stream = require("cosmic.stream")
local TailKey = require("cosmic.tailnet.key")
local Tailnet = require("cosmic.tailnet")
local type Tailscale = require("cosmic.tailscale")
local Test = require("cosmic.test")
local Time = require("cosmic.time")
local Tls = require("cosmic.tls")
local Web = require("cosmic.web")
local Tunnels = require("cosmic.wireguard")
local Wireguard = require("cosmic.wireguard.device")
local acme_fixture = require("internal.build.acme_fixture")
local derp_fixture = require("internal.build.derp_fixture")
local unix_socket = require("internal.build.unix_socket")

-- The cookie test waits WireGuard's 5 s retry of a handshake, and the
-- magicsock test a disco round on loopback.
Test.policy{ cpu_features = true, loopback = { "127.0.0.1" }, timeout = 30 }

local WAIT <const> = Clock.seconds(10)
--- How long a certificate load waits for control in the tests of that wait. The three minutes of a real node cost a
--- held clock seconds too: the node looks at its links five times a second.
local RECONNECT_WAIT <const> = Clock.seconds(20)
--- A WireGuard handshake initiation's size, classical and hybrid (with
--- an ML-KEM-768 key and its tag).
local INITIATION_SIZE <const> = 148
local HYBRID_INITIATION_SIZE <const> = 148 + 1184 + 16
local GOOD_KEY <const> = "tskey-auth-good"
--- Public addresses: an exit node's own, for a site past it, and one
--- with nothing at it.
local PUBLIC <const> = "11.22.33.44"
local SILENT <const> = "11.22.33.45"
local LOGIN_URL <const> = "https://control.test/a/login"

--- A node control knows.
local record Known
  id: integer
  mut key: string
  mut disco: string
  mut hostname: string
  user: integer
  mut tags: {string}
  machine: string
  --- Its MagicDNS name, where it is not `<hostname>.example.ts.net.`.
  name?: string
  --- Whether the map says its key has expired.
  mut expired: boolean
  --- Its KeyExpiry as the map gives it (RFC 3339), "" for none.
  mut key_expiry: string
  --- The endpoints it last told control.
  mut endpoints: {string}
  --- The ServicesHash of its Hostinfo control last read; "" for none.
  mut services_hash: string
  --- The addresses of each service control approved it to host.
  mut vips: {string: {string}}
  --- Its home DERP region as the map gives it.
  mut home: integer
  --- Its capability version as the map gives it.
  cap: integer
  --- Whether its CapMap has the capability that turns hybrid
  --- WireGuard handshakes off.
  no_hybrid: boolean
  --- The attributes its CapMap holds besides, as the policy gives them.
  mut attributes: {string}
  --- The Hostinfo it last told control.
  mut hostinfo: {string: Json.Value}
  --- The port of its peerapi, for a node control lets be an exit node;
  --- nil for any other.
  mut exit_port?: integer
  --- Whether that peerapi serves IPv6 alone.
  mut exit_v6?: boolean
end

--- The tags `hostinfo` asks for, sorted and joined.
local function asked_tags(hostinfo: {string: Json.Value}): string
  local tags: mut {string} = {}
  for _, tag in ipairs(Json.array_of(hostinfo["RequestTags"]) or {}) do
    tags[#tags + 1] = Json.string_of(tag)!
  end
  table.sort(tags)
  return table.concat(tags, ",")
end

--- A node's open map stream.
local record Poller
  key: string
  session: ControlMap.Session
  queue: mut {string}
  notifier: Poll.Notifier
  mut closed: boolean
end

--- The stand-in control server: its nodes, its users, its policy.
local record World
  known: mut {Known}
  pollers: mut {Poller}
  --- The packet filter's rules, as JSON text.
  mut filter: string
  --- What each register was asked: `auth`, `none` or `followup`.
  registers: mut {string}
  --- The sockets of the nodes, by node key.
  socks: mut {string: FakeSock}
  --- Updates of endpoints control was sent.
  mut updates: integer
  --- The node key and the tags asked for of each update control took.
  reports: mut {string}
  --- Updates control answers with a failure, before it takes one.
  mut failed_updates: integer
  --- Node keys control holds expired.
  expired: mut {string: boolean}
  --- Registers naming an old key control refuses before it takes one.
  mut refuse_renewals: integer
  --- Followups that register the node yet answer a failure, as
  --- Tailscale's control can answer 410 "auth path not found".
  mut gone_followups: integer
  --- Followups that fail before the person approves, registering nothing.
  mut lost_followups: integer
  --- Followups answered with the login URL again, registering nothing.
  mut repeated_followups: integer
  --- Registers with no key after the first that fail.
  mut failed_asks: integer
  --- Followups control refuses outright.
  mut refused_followups: integer
  --- Followups that find their login URL expired before the person
  --- opened it: control answers 410 "auth path not found", registers
  --- nothing, and hands out a new login URL to the next register.
  mut expired_links: integer
  --- Whether an admin has to approve each new node.
  mut unapproved: boolean
  --- Followups that find their login URL expired and answer a new one
  --- at once, registering nothing.
  mut fresh_followups: integer
  --- The login URL control hands out now.
  mut login_url: string
  --- How many new login URLs control has handed out since the first.
  mut links_handed: integer
  --- The node key of each register, in order.
  register_keys: mut {string}
  --- Connections after the first register that fail to reach control.
  mut failed_connects: integer
  --- How far control's clock, as each map's ControlTime gives it, is
  --- ahead of the node's; nil for maps with no ControlTime.
  mut control_skew_ns?: integer
  --- Datagrams a socket sent to where one came from, naming no peer.
  mut unnamed: integer
  --- While true, a register waits for its whole limit, never answering.
  mut hang: boolean
  --- Followups whose connection died unseen: no answer comes.
  mut silent_followups: integer
  --- Of each register, whether it came with a limit.
  limits: mut {boolean}
  --- While true, a map poll streams nothing.
  mut silent: boolean
  --- The node keys whose map poll streams nothing.
  withheld: mut {string: boolean}
  --- Whether each node's home DERP region is the one it last reported
  --- (0 before), as control's is, in place of region 1 for every node.
  mut homes_reported: boolean
  --- How long control takes to put a reported home in the maps.
  mut home_delay_ns: integer
  --- Whether a node's own map leaves out its home region (0), as
  --- Tailscale's control does, naming it only to peers.
  mut own_home_hidden: boolean
  --- Whether a node's own map leaves out its KeyExpiry, so that it does
  --- not renew the key its peers see expire.
  mut own_expiry_hidden: boolean
  --- Whether a renewal waits on a person, who signs in once this is
  --- false again.
  mut renewals_wait: boolean
  --- The DERP map each map carries, as JSON.
  mut derp_json: string
  --- The MagicDNS names hostnames are given, where not the default.
  names: mut {string: string}
  --- Whether each map lists the node's name in its DNSConfig's
  --- CertDomains, as a tailnet with HTTPS certificates on does.
  mut certs: boolean
  --- Whether set-dns times out.
  mut no_dns: boolean
  --- How the next set-dns requests fail, in order: with an HTTP status
  --- as control's answer, else with the connection broken.
  cut_dns: mut {Failure}
  --- The TXT records set-dns published, by name.
  txt: mut {string: string}
  --- Each c2n answer to `GET /vip-services`, its body, in order.
  vip_answers: mut {string}
  --- The capability version control gives a node, by hostname: 152
  --- where unset, as a current Tailscale client sends.
  caps: mut {string: integer}
  --- The attributes the policy gives a node, by hostname, from when it
  --- registers.
  attributes: mut {string: {string}}
  --- The hostnames whose CapMap turns hybrid handshakes off.
  no_hybrid: mut {string: boolean}
  --- The size of each WireGuard handshake initiation a socket sent.
  initiations: mut {integer}
  --- Registers control answers 429 before it takes one, each asking
  --- the client to wait `rate_wait_ns`.
  mut rate_limited: integer
  mut rate_wait_ns: integer
  --- Registers control rate-limited.
  mut rate_limited_asks: integer
end

--- A socket that hands each datagram to the socket of the peer it is for.
local class FakeSock is Tailnet.Sock
  world: World
  public: string
  receive: function(datagram: string, endpoint: string, public?: string)
  mut peers: {Tailnet.SockPeer}
  mut derp: integer
  --- How many DERP maps it was given.
  mut derp_maps: integer
  mut closed: boolean

  function set_derp_map(self, map: DerpMap.Map)
    self.derp_maps = self.derp_maps + 1
    self.derp = 0
    for id in pairs(map.regions or {}) do
      self.derp = self.derp + id
    end
  end

  function set_peers(self, peers: {Tailnet.SockPeer})
    self.peers = peers
  end

  function send(self, datagram: string, public?: string, endpoint?: string): boolean
    if public == nil and endpoint ~= nil then
      -- A reply to where a datagram came from (a WireGuard cookie reply).
      self.world.unnamed = self.world.unnamed + 1
      public = Codec.unhex(endpoint:match("^fake:(%x+)$") or "")
    end
    if public == nil then return false end
    if string.byte(datagram, 1) == 1 then
      self.world.initiations[#self.world.initiations + 1] = #datagram
    end
    local target = self.world.socks[public]
    if target == nil or target.closed or self.closed then return false end
    target.receive(datagram, "fake:" .. Codec.hex(self.public), self.public)
    return true
  end

  function endpoints(self): {Tailnet.SockEndpoint}
    local _ = self
    return { { addr = "192.0.2.1:41641", type = "local" } }
  end

  function home_derp(self): integer
    local _ = self
    return 1
  end

  function home_up(self): boolean
    return true
  end

  function derp_drops(self): {integer: integer}
    local _ = self
    return { [900] = 3 }
  end

  function room(self, _public: string): integer
    local _ = self
    return math.maxinteger
  end

  function path(self, _public: string): string?
    local _ = self
    return nil
  end

  function ping(self, public: string, _timeout_ns?: integer): (Magicsock.Pong) | (nil, Failure)
    local target = self.world.socks[public]
    if target == nil or target.closed then return nil, Failure.timeout("no pong") end
    return { latency_ns = 1000, derp_region = 1 }
  end

  function run(self)
    while not self.closed do
      local _, _ = Clock.sleep(Clock.ms(50))
    end
  end

  function close(self)
    self.closed = true
    if self.world.socks[self.public] == self then self.world.socks[self.public] = nil end
  end
end

local function new_world(): World
  return {
    known = {}, pollers = {}, registers = {}, socks = {}, updates = 0, reports = {}, failed_updates = 0, expired = {}, refuse_renewals = 0, gone_followups = 0, lost_followups = 0, repeated_followups = 0, failed_asks = 0, refused_followups = 0, expired_links = 0, unapproved = false, fresh_followups = 0, login_url = LOGIN_URL, links_handed = 0, register_keys = {}, failed_connects = 0, unnamed = 0, hang = false, silent_followups = 0,
    caps = {}, attributes = {}, no_hybrid = {}, initiations = {}, rate_limited = 0, rate_wait_ns = 0, rate_limited_asks = 0,
    limits = {}, silent = false, withheld = {}, homes_reported = false, home_delay_ns = 0, own_home_hidden = false, own_expiry_hidden = false, renewals_wait = false, names = {}, vip_answers = {}, certs = false, no_dns = false, cut_dns = {}, txt = {},
    derp_json = '{"Regions":{"1":{"RegionID":1,"RegionCode":"one","RegionName":"One","Nodes":[]}}}',
    filter = '[{"SrcIPs":["*"],"DstPorts":[{"IP":"*","Ports":{"First":0,"Last":65535}}]},' ..
      '{"SrcIPs":["100.64.0.0/10"],"CapGrant":[{"Dsts":["100.64.0.0/10"],' ..
      '"CapMap":{"example.com/cap/admin":[{"level":"all"}]}}]}]',
  }
end

local function node_json(n: Known, hide_home?: boolean, hide_expiry?: boolean, unapproved?: boolean): string
  local tags: mut {Json.Value} = {}
  for _, t in ipairs(n.tags) do
    tags[#tags + 1] = t
  end
  local fields: mut {string: Json.Value} = {
    ID = n.id, StableID = "n" .. tostring(n.id), Name = n.name or (n.hostname .. ".example.ts.net."), User = n.user,
    Key = TailKey.public_text("node", n.key),
    Machine = TailKey.public_text("machine", n.machine),
    Addresses = { ("100.64.0.%d/32"):format(n.id), ("fd7a:115c:a1e0::%d/128"):format(n.id) },
    Hostinfo = { Hostname = n.hostname, OS = "cosmic" }, MachineAuthorized = unapproved ~= true, Cap = n.cap,
    HomeDERP = if hide_home == true then 0 else n.home end,
  }
  if #tags > 0 then fields["Tags"] = tags end
  if n.expired then fields["Expired"] = true end
  if n.key_expiry ~= "" and hide_expiry ~= true then fields["KeyExpiry"] = n.key_expiry end
  if #n.endpoints > 0 then
    local endpoints: mut {Json.Value} = {}
    for _, e in ipairs(n.endpoints) do
      endpoints[#endpoints + 1] = e
    end
    fields["Endpoints"] = endpoints
  end
  if n.disco ~= "" then fields["DiscoKey"] = TailKey.public_text("disco", n.disco) end
  if next(n.vips) ~= nil then
    -- The node hosts services: their addresses are its AllowedIPs too,
    -- and its own map names them under `service-host`.
    local allowed: mut {Json.Value} = { ("100.64.0.%d/32"):format(n.id), ("fd7a:115c:a1e0::%d/128"):format(n.id) }
    local mapping: mut {string: Json.Value} = {}
    for name, addresses in pairs(n.vips) do
      local list: mut {Json.Value} = {}
      for _, a in ipairs(addresses) do
        list[#list + 1] = a
        allowed[#allowed + 1] = a .. (if a:find(":", 1, true) ~= nil then "/128" else "/32" end)
      end
      mapping[name] = list
    end
    fields["AllowedIPs"] = allowed
    fields["CapMap"] = { ["service-host"] = { mapping } }
  end
  local exit_port = n.exit_port
  if exit_port ~= nil then
    fields["AllowedIPs"] = { ("100.64.0.%d/32"):format(n.id), ("fd7a:115c:a1e0::%d/128"):format(n.id), "0.0.0.0/0", "::/0" }
    fields["Hostinfo"] = { Hostname = n.hostname, OS = "linux", Services = {
      { Proto = if n.exit_v6 == true then "none" else "peerapi4" end, Port = exit_port }, { Proto = "peerapi6", Port = exit_port } } }
  end
  if n.no_hybrid or #n.attributes > 0 then
    local caps = Json.object_of(fields["CapMap"]) or {}
    local with: mut {string: Json.Value} = {}
    if n.no_hybrid then
      with["https://tailscale.com/cap/disable-hybrid-handshakes"] = Json.array()
    end
    for _, name in ipairs(n.attributes) do
      with[name] = Json.null
    end
    for k, v in pairs(caps) do
      with[k] = v
    end
    fields["CapMap"] = with
  end
  return assert(Json.encode(fields))
end

--- The DNSConfig a map carries: the DNS records of every service a
--- node hosts, and `cert_domains`, the node's names to certify (JSON
--- strings joined), as control sends them.
local function dns_config(world: World, cert_domains: string): string
  local records: mut {string} = {}
  for _, n in ipairs(world.known) do
    for name, addresses in pairs(n.vips) do
      for _, a in ipairs(addresses) do
        records[#records + 1] = ('{"Name":"%s.example.ts.net.","Value":"%s"}'):format(name:sub(5), a)
      end
    end
  end
  return '{"ExtraRecords":[' .. table.concat(records, ",") .. '],"CertDomains":[' .. cert_domains .. ']}'
end

--- Takes the home region `hostinfo` reports for `n`, where the world
--- keeps reported homes: whether it changed.
local function take_home(world: World, n: Known, hostinfo: {string: Json.Value}): boolean
  if not world.homes_reported then return false end
  local info = Json.object_of(hostinfo["NetInfo"])
  local home = if info ~= nil then Json.integer_of(info["PreferredDERP"]) or 0 else 0 end
  if home == n.home then return false end
  n.home = home
  return true
end

--- The whole map of the node whose key is `key`.
local function map_of(world: World, key: string): string
  local self_json = ""
  local cert_domains = ""
  local control_time = ""
  local skew = world.control_skew_ns
  if skew ~= nil then
    control_time = ',"ControlTime":"' .. Time.format_rfc3339(Clock.now_ns() + skew) .. '"'
  end
  local peers: mut {string} = {}
  for _, n in ipairs(world.known) do
    if n.key == key then
      self_json = node_json(n, world.own_home_hidden, world.own_expiry_hidden, world.unapproved)
      if world.certs then
        -- The names of the services it hosts join its own, as control's do.
        local names: mut {string} = { '"' .. n.hostname .. '.example.ts.net"' }
        for name, _ in pairs(n.vips) do
          names[#names + 1] = '"' .. name:sub(5) .. '.example.ts.net"'
        end
        cert_domains = table.concat(names, ",")
      end
    else
      peers[#peers + 1] = node_json(n)
    end
  end
  return ('{"Node":%s,"Peers":[%s],"Domain":"example.ts.net","DERPMap":' .. world.derp_json .. ',' ..
    '"UserProfiles":[{"ID":1,"LoginName":"alice@example.com","DisplayName":"Alice"},' ..
    '{"ID":2,"LoginName":"bob@example.com","DisplayName":"Bob"}],"PacketFilter":%s,"DNSConfig":%s%s}'):format(
      self_json, table.concat(peers, ","), world.filter, dns_config(world, cert_domains), control_time)
end

local function known_by_key(world: World, key: string): Known?
  for _, n in ipairs(world.known) do
    if n.key == key then return n end
  end
  return nil
end

--- Sends every open stream its node's map anew, or `delta` where given.
local function changed(world: World, delta?: string)
  for _, p in ipairs(world.pollers) do
    -- A node control removed hears nothing more.
    if not p.closed and known_by_key(world, p.key) ~= nil then
      local text = delta or map_of(world, p.key)
      p.queue[#p.queue + 1] = text
      p.notifier:notify_all()
    end
  end
end

--- Control reads the ServicesHash of `n`'s Hostinfo; where it changed,
--- asks the node for its services by c2n, and approves each active one,
--- giving it addresses, as an auto-approver would.
local function read_services(world: World, n: Known, opts: Control.MapOptions)
  local hostinfo = opts.hostinfo or {}
  local hash = hostinfo["ServicesHash"]
  local now = if hash is string then hash else "" end
  if now == n.services_hash then return end
  n.services_hash = now
  local on_c2n = assert(opts.on_c2n, "the node answers c2n")
  local answer = on_c2n({ method = "GET", target = "/vip-services", protocol = "HTTP/1.1", headers = {},
    values = {}, body = "" })
  assert(answer.status == 200)
  local body = assert(answer.body)
  world.vip_answers[#world.vip_answers + 1] = body
  local decoded, why = Json.decode(body)
  if decoded == nil then error(tostring(why)) end
  local o = assert(Json.object_of(decoded))
  assert(o["ServicesHash"] == now)
  local vips: mut {string: {string}} = {}
  for i, v in ipairs(Json.array_of(o["VIPServices"]) or {}) do
    local service = assert(Json.object_of(v))
    local name = service["Name"]
    if service["Active"] == true and name is string then
      vips[name] = { ("100.100.%d.%d"):format(n.id, i), ("fd7a:115c:a1e0:ab12::%d:%d"):format(n.id, i) }
    end
  end
  n.vips = vips
  changed(world)
end

--- A client of the stand-in control.
local class FakeClient is Control.Client
  world: World
  machine: string
  mut user: integer
  mut tags: {string}
  mut open: mut {Poller}
  --- Whether its connection has failed, as after a GOAWAY, or is closed: every
  --- register on it fails.
  mut dead: boolean

  function register(self, opts: Control.RegisterOptions): (Control.Registration) | (nil, Failure)
    local world = self.world
    world.limits[#world.limits + 1] = opts.timeout_ns ~= nil
    if world.rate_limited > 0 then
      world.rate_limited = world.rate_limited - 1
      world.rate_limited_asks = world.rate_limited_asks + 1
      return nil, Control.rate_limited("tailnet.control: POST /machine/register answered 429 (rate limited): slow down",
        429, world.rate_wait_ns)
    end
    if self.dead then
      world.registers[#world.registers + 1] = "dead"
      return nil, Failure.coded("h2: the server ended the connection with GOAWAY", 0)
    end
    if world.hang then
      -- Control that never answers: only the register's own limit ends it.
      if opts.timeout_ns == nil and opts.followup == nil then
        return nil, Failure.new("a register with no limit")
      end
      local ok, why = Poll.notifier():wait(opts.timeout_ns)
      assert(ok == nil)
      return nil, why
    end
    local key = opts.node.public.bytes
    world.register_keys[#world.register_keys + 1] = key
    local n = known_by_key(world, key)
    if world.expired[key] == true then
      world.registers[#world.registers + 1] = "expired"
      return { auth_url = "", machine_authorized = true, node_key_expired = true, user_id = 0, login_name = "",
        display_name = "" }
    end
    local old = opts.old_node
    if old ~= nil and world.renewals_wait then
      if opts.followup == nil then
        world.registers[#world.registers + 1] = "url"
        return { auth_url = world.login_url, machine_authorized = false, node_key_expired = false, user_id = 0,
          login_name = "", display_name = "" }
      end
      while world.renewals_wait do
        local slept, why = Clock.sleep(Clock.ms(10))
        if slept == nil then return nil, why end
      end
    end
    if old ~= nil and world.refuse_renewals > 0 then
      world.refuse_renewals = world.refuse_renewals - 1
      world.registers[#world.registers + 1] = "refused"
      return nil, Failure.coded("tailnet.control: control refused the registration: busy", Control.REFUSED)
    end
    if n == nil and old ~= nil then
      -- A new key for a node control knows: the same node.
      n = known_by_key(world, old.bytes)
      if n ~= nil then
        n.key = key
        n.expired = false
        n.key_expiry = ""
      end
    end
    if opts.followup ~= nil then
      world.registers[#world.registers + 1] = "followup"
      assert(opts.followup == world.login_url)
      -- No test renews a key whose login URL expires, so the renewal
      -- above may already have moved a known node to the new key.
      if world.expired_links > 0 then
        world.expired_links = world.expired_links - 1
        world.links_handed = world.links_handed + 1
        world.login_url = LOGIN_URL .. "/" .. tostring(world.links_handed)
        return nil, Failure.coded("tailnet.control: POST /machine/register answered 410: auth path not found", 410)
      end
      if world.fresh_followups > 0 then
        world.fresh_followups = world.fresh_followups - 1
        world.links_handed = world.links_handed + 1
        world.login_url = LOGIN_URL .. "/" .. tostring(world.links_handed)
        return { auth_url = world.login_url, machine_authorized = false, node_key_expired = false, user_id = 0,
          login_name = "", display_name = "" }
      end
      if world.lost_followups > 0 then
        -- The long wait meets a dropped connection.
        world.lost_followups = world.lost_followups - 1
        self.dead = true
        return nil, Failure.new("h2: the connection is closed")
      end
      if world.silent_followups > 0 then
        -- The connection died with no word: nothing answers, ever.
        world.silent_followups = world.silent_followups - 1
        if opts.timeout_ns == nil then return nil, Failure.new("a followup with no limit") end
        local ok, why = Poll.notifier():wait(opts.timeout_ns)
        assert(ok == nil)
        return nil, why
      end
      if world.refused_followups > 0 then
        world.refused_followups = world.refused_followups - 1
        return nil, Failure.coded("tailnet.control: POST /machine/register answered 403: no", 403)
      end
      if world.repeated_followups > 0 then
        world.repeated_followups = world.repeated_followups - 1
        return { auth_url = world.login_url, machine_authorized = false, node_key_expired = false, user_id = 0,
          login_name = "", display_name = "" }
      end
    elseif opts.auth_key ~= nil then
      world.registers[#world.registers + 1] = "auth"
      if opts.auth_key ~= GOOD_KEY then
        -- Headscale answers with a status.
        if opts.auth_key == "tskey-auth-401" then
          return nil, Failure.coded("tailnet.control: POST /machine/register answered 401: no tskey-auth-401", 401)
        end
        return nil, Failure.coded("tailnet.control: control refused the registration: bad key", Control.REFUSED)
      end
    else
      world.registers[#world.registers + 1] = "none"
      if #world.registers > 1 and world.failed_asks > 0 then
        world.failed_asks = world.failed_asks - 1
        return nil, Failure.coded("tailnet.control: POST /machine/register answered 502: busy", 502)
      end
      if n == nil then
        return { auth_url = world.login_url, machine_authorized = false, node_key_expired = false, user_id = 0,
          login_name = "", display_name = "" }
      end
    end
    if n == nil then
      n = { id = #world.known + 1, key = key, disco = "", hostname = opts.hostname, user = self.user,
        tags = self.tags, machine = self.machine, name = world.names[opts.hostname], expired = false, key_expiry = "", endpoints = {},
        services_hash = "", vips = {}, attributes = world.attributes[opts.hostname] or {}, hostinfo = opts.hostinfo or {}, home = if world.homes_reported then 0 else 1 end,
        cap = world.caps[opts.hostname] or 152, no_hybrid = world.no_hybrid[opts.hostname] == true }
      world.known[#world.known + 1] = n
      changed(world)
    end
    if opts.followup ~= nil and world.gone_followups > 0 then
      world.gone_followups = world.gone_followups - 1
      return nil, Failure.coded("tailnet.control: POST /machine/register answered 410: auth path not found", 410)
    end
    return { auth_url = "", machine_authorized = true, node_key_expired = false, user_id = n.user,
      login_name = "", display_name = "" }
  end

  function poll(self, opts: Control.MapOptions): (true) | (nil, Failure)
    local world = self.world
    local key = opts.node.public.bytes
    local n = assert(known_by_key(world, key), "a poll of a node never registered")
    n.disco = opts.disco.bytes
    local p: Poller = { key = key, session = ControlMap.session(key, self.machine), queue = {},
      notifier = Poll.notifier(), closed = false }
    world.pollers[#world.pollers + 1] = p
    self.open[#self.open + 1] = p
    -- Since capability version 68, Tailscale's control reads no Hostinfo
    -- or endpoints from a poll, only from an update.
    changed(world)
    while not p.closed do
      while #p.queue > 0 and not world.silent and world.withheld[p.key] == nil do
        local text = table.remove(p.queue, 1)!
        local netmap, why = p.session:apply(assert(Json.decode_object(text, { null_value = Json.null })))
        if netmap == nil then error(tostring(why)) end
        if netmap ~= false then opts.on_netmap!(netmap) end
      end
      if p.closed then break end
      local ok, why = p.notifier:wait()
      if ok == nil then return nil, why end
    end
    return true
  end

  function update(self, opts: Control.MapOptions): (true) | (nil, Failure)
    assert(#(opts.endpoints or {}) > 0)
    local world = self.world
    world.updates = world.updates + 1
    if world.failed_updates > 0 then
      world.failed_updates = world.failed_updates - 1
      return nil, Failure.new("tailnet.control: POST /machine/map answered 502: busy")
    end
    local n = known_by_key(world, opts.node.public.bytes)
    if n ~= nil then
      local endpoints: mut {string} = {}
      for _, e in ipairs(opts.endpoints or {}) do
        endpoints[#endpoints + 1] = e.addr
      end
      n.endpoints = endpoints
      -- Tailscale's control takes other tags than an update last asked for,
      -- and than the node has, as a wish to change them. It expires the key
      -- of a node whose own tags may not give those (Go's testcontrol,
      -- handleTagTransitionLocked); here none may.
      local asked = asked_tags(opts.hostinfo or {})
      world.reports[#world.reports + 1] = n.key .. asked
      if asked ~= asked_tags(n.hostinfo) and asked ~= asked_tags({ RequestTags = Json.array(n.tags) }) then
        n.key_expiry = Time.format_rfc3339(Clock.now_ns() - Clock.seconds(60))
        world.expired[n.key] = true
      end
      n.hostinfo = opts.hostinfo or {}
      if world.home_delay_ns > 0 then local _, _ = Clock.sleep(world.home_delay_ns) end
      local _ = take_home(world, n, opts.hostinfo or {})
      changed(world)
      read_services(world, n, opts)
    end
    return true
  end

  function set_dns(self, node: Key.Public, name: string, kind: string, value: string,
                   _timeout_ns?: integer): (true) | (nil, Failure)
    local world = self.world
    local known = known_by_key(world, node.bytes)
    -- The node's own name, or a service's it hosts.
    local own = known ~= nil and name == "_acme-challenge." .. known.hostname .. ".example.ts.net"
    if known ~= nil and not own then
      for service, _ in pairs(known.vips) do
        if name == "_acme-challenge." .. service:sub(5) .. ".example.ts.net" then own = true end
      end
    end
    if known == nil or kind ~= "TXT" or not own then
      return nil, Failure.new("tailnet.control: POST /machine/set-dns answered 403: not this node's name")
    end
    local cut = table.remove(world.cut_dns, 1)
    if cut ~= nil then
      if (cut.code or 0) < 100 then
        local _, _ = self:close()
      end
      return nil, cut
    end
    if world.no_dns then
      return nil, Failure.timeout("tailnet.control: POST /machine/set-dns: timed out")
    end
    world.txt[name] = value
    return true
  end

  function close(self): (true) | (nil, Failure)
    for _, p in ipairs(self.open) do
      p.closed = true
      p.notifier:notify_all()
    end
    self.dead = true
    return true
  end
end

--- A node's options in `world`, owned by `user`.
--- What a test changes of a node's options.
local record Extra
  state?: string | Tailnet.State
  tags?: {string}
  auth_key?: string
  stored_key?: function(control_url: string): (string | false) | (nil, Failure)
  hostinfo?: {string: Json.Value}
  on_login_url?: function(url: string)
  control_url?: string
  under_load?: integer
  followup_ns?: integer
  sock?: function(Tailnet.SockOptions): (Tailnet.Sock) | (nil, Failure)
  control_key?: Key.Public
  control_cleartext_fallback?: boolean
  --- What the control stand-in was given, each connect.
  connects?: mut {Control.Options}
  log?: function(line: string)
end

local function options(world: World, hostname: string, user: integer, extra?: Extra): Tailnet.Options
  local lines: mut {string} = {}
  local e: Extra = extra or {}
  local state, tags = e.state, e.tags
  return {
    hostname = hostname, hostinfo = e.hostinfo, auth_key = e.auth_key or GOOD_KEY, stored_key = e.stored_key, on_login_url = e.on_login_url,
    control_url = e.control_url or "https://control.test", state = state or Store.memory(), ephemeral = state == nil,
    under_load = e.under_load, followup_ns = e.followup_ns, control_key = e.control_key,
    control_cleartext_fallback = e.control_cleartext_fallback,
    log = function(line: string)
      lines[#lines + 1] = line
      if e.log ~= nil then e.log(line) end
    end,
    control = function(o: Control.Options): (Control.Client) | (nil, Failure)
      local connects = e.connects
      if connects ~= nil then connects[#connects + 1] = o end
      if #world.registers > 0 and world.failed_connects > 0 then
        world.failed_connects = world.failed_connects - 1
        return nil, Failure.new("tailnet.control: no attempt reached the server")
      end
      local client: FakeClient = {
        host = "control.test", version = world.caps[hostname] or Control.CAPABILITY_VERSION, control_key = TailKey.generate().public,
        world = world, machine = o.machine.public.bytes, user = user, tags = tags or {}, open = {}, dead = false,
      }
      return client
    end,
    sock = e.sock or function(o: Tailnet.SockOptions): (Tailnet.Sock) | (nil, Failure)
      local sock: FakeSock = { world = world, public = o.node.public.bytes, receive = o.receive, peers = {}, derp = 0, derp_maps = 0,
        closed = false }
      world.socks[sock.public] = sock
      local on = o.on_endpoints
      if on ~= nil then on(sock:endpoints()) end
      return sock
    end,
  }
end

--- The body of the response to a GET of `path` from `host` over `conn`,
--- which stays open for the next.
local function get(conn: Net.Conn, path: string, host: string): string
  local request = assert(Message.format_request({ method = "GET", target = path, headers = { Host = host } }))
  assert(conn:write(request))
  local reader = Message.response_reader()
  local response: Message.Response? = nil
  while response == nil do
    local chunk, why = conn:read()
    assert(chunk ~= nil and chunk ~= false, tostring(why))
    local read = reader:feed(chunk)
    assert(read.status == "more" or read.status == "done", read.reason)
    response = read.response
  end
  return response.body
end

--- A world whose policy lets the node of `hostname` use Funnel, and
--- makes the node that registers as number `id` one of its ingress
--- servers. Its filter lets the tailnet reach port 443 alone.
local function funnel_world(hostname: string, id: integer): World
  local world = new_world()
  world.certs = true
  world.attributes[hostname] = { "https", "funnel", "https://tailscale.com/cap/funnel-ports?ports=443,8443-8444" }
  world.filter = ('[{"SrcIPs":["*"],"DstPorts":[{"IP":"*","Ports":{"First":443,"Last":443}}]},' ..
    '{"SrcIPs":["100.64.0.%d"],"CapGrant":[{"Dsts":["*"],"CapMap":{"https://tailscale.com/cap/ingress":[]}}]}]'):format(id)
  return world
end

--- What control knows of the node of `hostname`.
local function known_as(world: World, hostname: string): Known
  for _, n in ipairs(world.known) do
    if n.hostname == hostname then return n end
  end
  error("control knows no " .. hostname)
end

--- The port of the peerapi the node of `hostname` told control of, as an
--- ingress server reads it.
local function peerapi_port(world: World, hostname: string): integer
  local known = known_as(world, hostname)
  local deadline = Clock.monotonic_ns() + WAIT
  while known.hostinfo["IngressEnabled"] ~= true and Clock.monotonic_ns() < deadline do
    local _, _ = Clock.sleep(Clock.ms(5))
  end
  local ports: mut {string: integer} = {}
  for _, v in ipairs(Json.array_of(known.hostinfo["Services"]) or {}) do
    local o = assert(Json.object_of(v))
    ports[Json.string_of(o["Proto"])!] = Json.integer_of(o["Port"])!
  end
  assert(ports["peerapi4"] ~= nil and ports["peerapi4"] == ports["peerapi6"])
  return ports["peerapi4"]!
end

--- Passes the client at `client` on over `conn`, as an ingress server
--- does, asking for `target`: the head of the answer.
local function ingress(conn: Net.Conn, client: string, target: string, host?: string): string
  assert(conn:write("POST /v0/ingress HTTP/1.1\r\nHost: " .. (host or "peer") ..
      "\r\nUser-Agent: Go-http-client/1.1\r\nContent-Length: 0\r\nTailscale-Ingress-Src: " .. client ..
      "\r\nTailscale-Ingress-Target: " .. target .. "\r\n\r\n"))
  local answer = conn:read()
  return tostring(answer)
end

--- Two nodes come up with addresses; one serves a cosmic.web app on its
--- listener, made before it was up, and the other asks it by MagicDNS
--- name: the app names the asking user and node by the serving node's
--- map, the capability the policy grants included.
local function test_one_node_serves_the_other_and_knows_who_asked()
  local world = new_world()
  local alice = Tailnet.new(options(world, "alice-laptop", 1))
  local wiki = Tailnet.new(options(world, "wiki", 2))
  local app = Web.app{
    middleware = { Web.tailnet{ node = wiki } },
    routes = {
      Web.get("/", function(req: Web.Request): Web.Response
        local who = assert(Web.who(req).tailnet)
        local node = assert(who.node)
        return Web.text(who.login_name .. " " .. node.name .. " " .. node.addresses[1]!)
      end),
      Web.get("/admin", function(_: Web.Request): Web.Response
        return Web.text("the switches")
      end, { middleware = { Web.require_cap("example.com/cap/admin") } }),
    },
  }
  local got: mut {string} = {}
  assert(Web.serve(app, { server = {
    listening = { assert(wiki:listen(80)) },
    on_ready = function(_: {Net.Address}, server: Net.Server)
      Poll.spawn(function()
        assert(wiki:up(WAIT))
        assert(alice:up(WAIT))
        -- A listener of the system's at the node's own address is not the node's.
        local owned = tostring(wiki:owns(Net.tcp("100.64.0.1", 80)))
        got[#got + 1] = owned
        assert(alice:derp_drops()[900] == 3)
        local alice_at = table.concat(alice:addresses(), " ")
        got[#got + 1] = alice_at
        local wiki_at = table.concat(wiki:addresses(), " ")
        got[#got + 1] = wiki_at
        -- cosmic.http's client, its connections the node's.
        local over_alice: Http.GetOptions = {
          timeout_ns = WAIT,
          dial = function(host: string, port: integer): (Net.Conn) | (nil, Failure)
            return alice:dial(host, port, { timeout_ns = WAIT })
          end,
        }
        local home = assert(Http.get("http://wiki/", over_alice)).body
        got[#got + 1] = home
        local admin = assert(Http.get("http://wiki/admin", over_alice)).body
        got[#got + 1] = admin
        local six = assert(Http.get("http://[fd7a:115c:a1e0::1]/", over_alice)).body
        got[#got + 1] = six
        server:stop()
        alice:close()
        wiki:close()
      end)
    end,
  } }))
  assert(got[1] == "false", got[1])
  -- wiki came up first, so control numbered it 1.
  assert(got[2] == "100.64.0.2 fd7a:115c:a1e0::2", got[2])
  assert(got[3] == "100.64.0.1 fd7a:115c:a1e0::1", got[3])
  assert(got[4] == "alice@example.com alice-laptop.example.ts.net 100.64.0.2", got[4])
  assert(got[5] == "the switches", got[5])
  assert(got[6] == "alice@example.com alice-laptop.example.ts.net 100.64.0.2", got[6])
  assert(world.updates >= 1, "the socket's endpoints went to control")
end

--- A node offers a service ([`cosmic.tailscale.offers`]), which gets the login of the one that connects, whatever name that
--- one gives. The offer ends with the node.
local function test_a_node_offers_a_service(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local world = new_world()
  local alice = Tailnet.new(options(world, "alice-laptop", 1))
  local wiki = Tailnet.new(options(world, "wiki", 2))
  Poll.run(function()
    assert(wiki:up(WAIT))
    assert(alice:up(WAIT))
    local _notes <close> = assert(Directory.listen(Net.unix(tmp .. "/notes.sock"), function(path: string, user: string): Directory.File?
      return if path == "" then { names = function(): {string} return { user } end } else { read = function(): string return "" end } end
    end))
    local offers <close> = Offers.new({
      listen = function(port: integer): ({Net.Acceptor}) | (nil, Failure)
        local one, why = wiki:listen(port)
        if one == nil then return nil, why end
        return { one }
      end,
      whois = function(address: string): (Tailscale.WhoIs | false) | (nil, Failure)
        return wiki:whois(address)
      end,
    }, tmp)
    assert(offers:serve("notes", 564))
    local conn <close> = assert(alice:dial("wiki", 564, { timeout_ns = WAIT }))
    local function ask(kind: integer, body: string): string
      assert(conn:write(string.pack("<I4BI2", #body + 7, kind, 1) .. body))
      local head = assert(Stream.read_exact(conn, 7))
      local size, answered = string.unpack("<I4B", head)
      assert(answered == kind + 1, answered)
      return assert(Stream.read_exact(conn, size - 7))
    end
    local _ = ask(100, string.pack("<I4s2", 65536, "9P2000.L"))
    local _ = ask(104, string.pack("<I4I4s2s2I4", 1, 0xffffffff, "root", "", 0))
    local _ = ask(12, string.pack("<I4I4", 1, 0))
    local names = ask(40, string.pack("<I4I8I4", 1, 0, 4096))
    assert(names:find("alice@example.com", 1, true) ~= nil and names:find("root", 1, true) == nil, names)
    wiki:close()
    local deadline = Clock.monotonic_ns() + WAIT
    while offers:ports()["notes"] ~= nil do
      assert(Clock.monotonic_ns() < deadline, "the offer outlived its node")
      assert(Clock.sleep(Clock.ms(5)))
    end
    alice:close()
  end)
end

--- The state of a member in memory.
local class Kept is Member.State
  mut text: string | false

  function read(self): (string | false) | (nil, Failure) return self.text end
  function write(self, text: string): (true) | (nil, Failure)
    self.text = text
    return true
  end
  function take(self): (boolean) | (nil, Failure) return true end
  function release(self) end
end

--- A member joins by its `up`. Its router reaches a peer and leaves every other host to the program, its network for offers takes the calls of a
--- peer, and the next start is the same machine without an `up`. After `logout` nothing is left of it.
local function test_a_member_joins_and_joins_again()
  local world = new_world()
  local kept: Kept = { text = false }
  local function member(): Member.Membership
    return Member.new({ state = kept, adapt = function(how: Tailnet.Options): Tailnet.Options
      local fake = options(world, how.hostname!, 1)
      return { ...how, control_url = "https://control.test", control = fake.control, sock = fake.sock }
    end })
  end
  local peer = Tailnet.new(options(world, "wiki", 2))
  Poll.run(function()
    assert(peer:up(WAIT))
    local listener = assert(peer:listen(80))
    local _serves = Poll.spawn(function()
      while true do
        local conn <close> = assert(listener:accept())
        local _, _ = conn:write("hello")
      end
    end)
    local function hears(one: Member.Membership, host: string): string
      local conn <close> = assert(one:router():dialer()(host, 80, WAIT))
      return assert(Stream.read_exact(conn, 5))
    end
    local address = ""
    do
      local one <close> = member()
      local lost, outside = one:router():dialer()("wiki", 80, WAIT)
      assert(lost == nil and outside!.kind == NetProxy.outside("wiki").kind, tostring(outside))
      assert(one:up({ name = "desk", authkey = GOOD_KEY }))
      local now = assert(one:status())
      assert(now.backend_state == "Running" and now.self!.dns_name == "desk.example.ts.net", now.backend_state .. " " .. now.self!.dns_name)
      address = now.addresses[1]!
      -- The same again changes nothing.
      local before = world.registers
      local count = #before
      assert(one:up({ name = "desk" }))
      assert(#world.registers == count, "the node joined anew")
      assert(hears(one, "wiki") == "hello" and hears(one, "wiki.example.ts.net") == "hello")
      lost, outside = one:router():dialer()("example.com", 80, WAIT)
      assert(lost == nil and outside!.kind == NetProxy.outside("example.com").kind, tostring(outside))
      local heard = assert(one:offers().listen(81))[1]!
      local conn <close> = assert(peer:dial("desk", 81, { timeout_ns = WAIT }))
      local near <close> = assert(heard:accept())
      assert(conn:write("x"))
      local who, _ = one:offers().whois(near:peer()!.host!)
      assert(who is Tailscale.WhoIs and who.user.login_name == "bob@example.com", tostring(who))
      local _, _ = heard:close()
    end
    do
      local again <close> = member()
      again:start()
      -- A dial waits for the join that just began.
      assert(hears(again, "wiki") == "hello")
      assert(assert(again:status()).addresses[1] == address)
      assert(again:logout())
      assert(assert(again:status()).backend_state == "Stopped" and kept.text == "{}", tostring(kept.text))
    end
    local _, _ = listener:close()
    _serves:kill()
    peer:close()
  end)
end

--- Two ends of a WireGuard tunnel on the loopback: 10.77.0.1, and the one that reaches it.
local function tunnel_pair(): (Tunnels.Tunnel, Tunnels.Tunnel)
  local a, b = Key.generate("x25519"), Key.generate("x25519")
  local function up(text: string): Tunnels.Tunnel
    return assert(Tunnels.start(assert(Tunnels.decode(text)), { host = "127.0.0.1" }, WAIT))
  end
  local far = up("[Interface]\nPrivateKey = " .. Codec.base64(a.secret) .. "\nAddress = 10.77.0.1\n[Peer]\nPublicKey = " ..
      Codec.base64(b.public.bytes) .. "\nAllowedIPs = 10.77.0.2\n")
  local near = up("[Interface]\nPrivateKey = " .. Codec.base64(b.secret) .. "\nAddress = 10.77.0.2\n[Peer]\nPublicKey = " ..
      Codec.base64(a.public.bytes) .. "\nEndpoint = 127.0.0.1:" .. tostring(far:port()) .. "\nAllowedIPs = 10.77.0.0/16\n")
  return far, near
end

--- A proxy into the tailnet ([`cosmic.tailnet.proxy`]) dials through
--- its node: a client on the loopback asks for `wiki` by CONNECT and the
--- page names the proxy's node as the one that asked, and an address
--- outside the tailnet is refused without a packet sent. A WireGuard tunnel
--- behind the same proxy reaches its own peer.
local function test_a_proxy_reaches_a_peer_as_its_node()
  local world = new_world()
  local alice = Tailnet.new(options(world, "alice-laptop", 1))
  local wiki = Tailnet.new(options(world, "wiki", 2))
  local names, home = "", ""
  local app = Web.app{
    middleware = { Web.tailnet{ node = wiki } },
    routes = {
      Web.get("/", function(req: Web.Request): Web.Response
        local who = assert(Web.who(req).tailnet)
        return Web.text(who.login_name .. " " .. assert(who.node).name)
      end),
    },
  }
  local got: mut {string} = {}
  assert(Web.serve(app, { server = {
    listening = { assert(wiki:listen(80)) },
    on_ready = function(_: {Net.Address}, server: Net.Server)
      Poll.spawn(function()
        assert(wiki:up(WAIT))
        assert(alice:up(WAIT))
        local one, other = tunnel_pair()
        local far <close> = one
        local tunnel <close> = other
        local router = Router.new({ Router.tailnet{ node = alice }, Router.wireguard{ config = tunnel.config, tunnel = tunnel } })
        Net.with_loopback(function(conn: Net.Conn)
          NetProxy.serve(conn, { dial = router:dialer() })
        end, function(port: integer)
          local site = assert(far:listen(80))
          local _ = Poll.spawn(function()
            local beside <close> = assert(site:accept())
            assert(beside:write("from the tunnel"))
          end)
          local through <close> = assert(NetProxy.through(Net.tcp("127.0.0.1", port))("10.77.0.1", 80, WAIT))
          assert(through:read(15) == "from the tunnel")
          local conn <close> = assert(Net.connect(Net.tcp("127.0.0.1", port), { timeout_ns = WAIT }))
          assert(conn:write("CONNECT wiki:80 HTTP/1.1\r\n\r\n"))
          local head = ""
          while not head:find("\r\n\r\n", 1, true) do
            local chunk, why = conn:read(1)
            assert(chunk ~= nil and chunk ~= false, tostring(why))
            head = head .. chunk
          end
          local status = head:match("^[^\r]*")!
          got[#got + 1] = status
          local page = get(conn, "/", "wiki")
          got[#got + 1] = page
          local report = Proxy.report(alice)
          got[#got + 1] = report
          names = table.concat(Proxy.names(alice), " ")
          home = Proxy.home(alice)
          for _, host in ipairs({ "alice-laptop", "Alice-Laptop.", "alice-laptop.example.ts.net" }) do
            assert(Proxy.own(alice, host), host)
          end
          assert(not Proxy.own(alice, "wiki") and not Proxy.own(alice, "alice") and not Proxy.own(alice, ""))
          assert(Proxy.own_name(alice, "Other") == "alice-laptop")
          local out <close> = assert(Net.connect(Net.tcp("127.0.0.1", port), { timeout_ns = WAIT }))
          assert(out:write("CONNECT 192.0.2.1:80 HTTP/1.1\r\n\r\n"))
          local refused, why = out:read()
          assert(refused ~= nil and refused ~= false, tostring(why))
          local line = refused:match("^[^\r]*")!
          got[#got + 1] = line
        end)
        server:stop()
        alice:close()
        wiki:close()
      end)
    end,
  } }))
  assert(got[1] == "HTTP/1.1 200 Connection established", got[1])
  assert(got[2] == "alice@example.com alice-laptop.example.ts.net", got[2])
  assert(names == "alice-laptop wiki", names)
  assert(home:find('<a href="http://wiki/">wiki</a>', 1, true) ~= nil and home:find("<pre>alice", 1, true) ~= nil, home)
  local report = got[3]!
  assert(report:find("^alice%-laptop%.example%.ts%.net 100%.64%.0%.%d") ~= nil, report)
  local line = report:match("\n(wiki%.example%.ts%.net [^\n]*)")
  assert(line ~= nil and line:find(" derp one ", 1, true) ~= nil and line:find("%d ms ") ~= nil and line:find(" KB ", 1, true) ~= nil, line)
  assert(got[4]!:find("^HTTP/1.1 403 ") ~= nil, got[4])
end

--- A node serves HTTPS at its ts.net name, as tsnet's ListenTLS: the
--- app's lifespan brings it up, and the certificate's first load
--- publishes the dns-01 record through control's set-dns and has the
--- CA issue for the name the map's CertDomains gives; the other node
--- reads the page over TLS. Its Funnel listener serves the same page to
--- a client on the internet, whom an ingress server passes on and who is
--- no one on the tailnet.
local function test_a_node_serves_https_at_its_ts_net_name(tmp: string)
  local world = funnel_world("wiki", 2)
  local ca = acme_fixture.new_server()
  ca.check = function(domain: string, _token: string): string
    if world.txt["_acme-challenge." .. domain] == nil then return "invalid" end
    return "valid"
  end
  local alice = Tailnet.new(options(world, "alice-laptop", 1))
  local wiki = Tailnet.new(options(world, "wiki", 2))
  local app = Web.app{
    routes = { Web.get("/", function(req: Web.Request): Web.Response
      local who = Web.who(req).tailnet
      assert(Web.tailnet_funnel(req) == (who == nil))
      return Web.text("over tls to " .. (if who ~= nil then who.login_name else req.client!.host end))
    end) },
    middleware = { Web.tailnet({ node = wiki, required = false }) },
    lifespan = function(_: Web.App): (Web.Shutdown) | (nil, Failure)
      assert(wiki:up(WAIT))
      return function() wiki:close() end
    end,
  }
  local got: mut {string} = {}
  -- What reaches the CA: the request goes classical, the server not.
  local ca_classical: mut {boolean} = {}
  local certs = wiki:certs({
    dir = tmp .. "/certs", directory = acme_fixture.BASE .. "/directory",
    request = function(method: string, url: string, opts: Http.RequestOptions): (Http.Reply) | (nil, Failure)
      ca_classical[#ca_classical + 1] = opts.classical == true
      return ca.request(method, url, opts)
    end,
    pause = acme_fixture.no_pause, settle_ns = 0, ca_classical = true,
  })
  assert(not certs.classical)
  assert(Web.serve(app, { server = {
    listening = { assert(wiki:listen(443)), assert(wiki:listen_funnel(443)) },
    tls = certs,
    on_ready = function(_: {Net.Address}, server: Net.Server)
      Poll.spawn(function()
        assert(alice:up(WAIT))
        local deadline = Clock.monotonic_ns() + WAIT
        while alice:lookup("wiki") == nil and Clock.monotonic_ns() < deadline do
          local _, _ = Clock.sleep(Clock.ms(10))
        end
        local conn <close> = assert(alice:dial("wiki", 443, { timeout_ns = WAIT }))
        -- The stand-in CA's leaf is signed by no CA: the name is what
        -- is checked here.
        assert(conn:start_tls(assert(Tls.client({ verify = false })), "wiki.example.ts.net"))
        local info = assert(conn:tls())
        local settled = info.version .. " " .. (info.group or "none")
        got[#got + 1] = settled
        local peer = assert(info.peer)
        local names = table.concat(peer.names, ",")
        local page = get(conn, "/", "wiki.example.ts.net")
        got[#got + 1] = names
        got[#got + 1] = page
        local funneled <close> = assert(alice:dial("wiki", peerapi_port(world, "wiki"), { timeout_ns = WAIT }))
        local answer = ingress(funneled, "203.0.113.7:4242", "wiki.example.ts.net:443")
        got[#got + 1] = answer
        assert(funneled:start_tls(assert(Tls.client({ verify = false })), "wiki.example.ts.net"))
        local public_page = get(funneled, "/", "wiki.example.ts.net")
        got[#got + 1] = public_page
        alice:close()
        server:stop()
      end)
    end,
  } }))
  assert(got[1] == "TLSv1.3 X25519MLKEM768", got[1])
  assert(#ca_classical > 0)
  for _, c in ipairs(ca_classical) do
    assert(c)
  end
  assert(got[2] == "wiki.example.ts.net", got[2])
  assert(got[3] == "over tls to alice@example.com", got[3])
  assert(got[4] == "HTTP/1.1 101 Switching Protocols\r\n\r\n", got[4])
  assert(got[5] == "over tls to 203.0.113.7", got[5])
  assert(world.txt["_acme-challenge.wiki.example.ts.net"] ~= nil)
  assert(Fs.read(tmp .. "/certs/certificate.pem") ~= nil)
end

--- Let's Encrypt, which offers no hybrid ML-KEM key exchange yet, is
--- reached only where the caller says the request may go classical.
local function test_certs_from_lets_encrypt_need_ca_classical()
  local world = new_world()
  local wiki = Tailnet.new(options(world, "wiki", 1))
  local ok, why = pcall(wiki.certs, wiki, { dir = "/nowhere" })
  assert(not ok and tostring(why):find("ca_classical = true", 1, true) ~= nil, tostring(why))
  local ok_staging, why_staging = pcall(wiki.certs, wiki, { dir = "/nowhere", directory = Acme.LETS_ENCRYPT_STAGING })
  assert(not ok_staging and tostring(why_staging):find("ca_classical = true", 1, true) ~= nil, tostring(why_staging))
  -- The served side goes classical only where classical says so.
  assert(not wiki:certs({ dir = "/nowhere", ca_classical = true }).classical)
  assert(wiki:certs({ dir = "/nowhere", ca_classical = true, classical = true }).classical)
end

--- A node whose tailnet gives it no name to certify fails the server's
--- first load, which says what to turn on, and the serve returns it.
local function test_a_serve_says_how_to_turn_https_certificates_on()
  local world = new_world()
  local wiki = Tailnet.new(options(world, "wiki", 1))
  local app = Web.app{
    routes = {},
    lifespan = function(_: Web.App): (Web.Shutdown) | (nil, Failure)
      assert(wiki:up(WAIT))
      return function() wiki:close() end
    end,
  }
  local ok, why = Web.serve(app, { server = { listening = { assert(wiki:listen(443)) }, tls = wiki:certs({ dir = "/nowhere", ca_classical = true }) } })
  assert(ok == nil and why.message:find("HTTPS Certificates", 1, true) ~= nil, tostring(why))
  -- A node not up says to bring it up first.
  local loaded, unloaded = Tailnet.new(options(world, "idle", 1)):certs({ dir = "/nowhere", ca_classical = true }):load()
  assert(not loaded and tostring(unloaded):find("node:up()", 1, true) ~= nil, unloaded)
end

--- A set-dns control fails may succeed later, so a server's first load is
--- tried again; a node not up will not mend by asking.
local function test_a_set_dns_that_fails_is_tried_again(tmp: string)
  local _time <close> = HeldClock.hold()
  local world = new_world()
  world.certs = true
  local ca = acme_fixture.new_server()
  ca.check = function(_domain: string, _token: string): string return "valid" end
  local wiki = Tailnet.new(options(world, "wiki", 1))
  local certs = wiki:certs({
    dir = tmp .. "/certs", directory = acme_fixture.BASE .. "/directory", request = ca.request,
    pause = acme_fixture.no_pause, settle_ns = 0, ca_classical = true,
  })
  Poll.run(function()
    assert(not certs:load())
    assert(not certs:tries_again(), "a node not up was asked again")
    assert(wiki:up(WAIT))
    world.no_dns = true
    local loaded, why = certs:load()
    assert(not loaded and tostring(why):find("set-dns", 1, true) ~= nil, why)
    assert(certs:tries_again(), "a set-dns that failed was not asked again")
    world.no_dns = false
    assert(certs:load())
    wiki:close()
  end)
end

--- Drops every node's connection to control: its map poll ends.
local function drop_control(world: World)
  for _, p in ipairs(world.pollers) do
    p.closed = true
    p.notifier:notify_all()
  end
end

--- A node `wiki` and what gets its certificate from a stand-in CA.
local function certified(world: World, tmp: string): Tailnet.Node, Tls.Certs
  world.certs = true
  local ca = acme_fixture.new_server()
  ca.check = function(_domain: string, _token: string): string return "valid" end
  local wiki = Tailnet.new(options(world, "wiki", 1))
  return wiki, wiki:certs({
    dir = tmp .. "/certs", directory = acme_fixture.BASE .. "/directory", request = ca.request,
    pause = acme_fixture.no_pause, settle_ns = 0, ca_classical = true,
  })
end

--- Whether `node` says it has no connection to control.
local function away(node: Tailnet.Node): boolean
  return table.concat(assert(node:status()).health, ","):find("not connected to control", 1, true) ~= nil
end

--- A certificate asked for while the node has no connection to control
--- waits for the node to reconnect, rather than fail and leave the
--- renewal to a backoff that may last an hour. The wait ends where
--- control stays away, and as the node closes.
local function test_a_certificate_waits_for_control_to_come_back(tmp: string)
  local _time <close> = HeldClock.hold()
  local world = new_world()
  local wiki, certs = certified(world, tmp)
  assert(wiki.reconnect_wait_ns == Clock.minutes(3))
  wiki.reconnect_wait_ns = RECONNECT_WAIT
  local function lose(connects: integer)
    world.failed_connects = connects
    drop_control(world)
    while not away(wiki) do
      assert(Clock.sleep(Clock.ms(1)))
    end
  end
  Poll.run(function()
    assert(wiki:up(WAIT))
    lose(math.maxinteger)
    local began = Clock.monotonic_ns()
    local loaded, why = certs:load()
    local waited = Clock.monotonic_ns() - began
    assert(not loaded and tostring(why):find("waiting to reconnect to control", 1, true) ~= nil, why)
    assert(waited >= RECONNECT_WAIT and waited < 2 * RECONNECT_WAIT, tostring(waited))
    wiki.reconnect_wait_ns = Clock.minutes(3)
    world.failed_connects = 1
    assert(certs:load())
    assert(world.failed_connects == 0 and not away(wiki), "the certificate came before control was back")
    lose(math.maxinteger)
    assert(Fs.remove_tree(tmp .. "/certs"))
    local closer = Poll.spawn(function()
      assert(Clock.sleep(Clock.seconds(1)))
      wiki:close()
    end)
    loaded, why = certs:load()
    assert(not loaded and tostring(why):find("the node is closed", 1, true) ~= nil, why)
    assert(closer:join())
  end)
end

--- A set-dns whose connection breaks under it is asked again on the
--- node's next connection.
local function test_a_set_dns_cut_off_is_asked_again(tmp: string)
  local _time <close> = HeldClock.hold()
  -- As HTTP/2 says a closed connection, a GOAWAY and a peer gone silent.
  local ways = { Failure.new("h2: the server closed the connection"),
    Failure.coded("h2: the server ended the connection with GOAWAY", 0),
    Failure.timeout("h2: the server sent nothing, not even a PING's echo") }
  for i, way in ipairs(ways) do
    local world = new_world()
    local wiki, certs = certified(world, tmp .. "/" .. tostring(i))
    Poll.run(function()
      assert(wiki:up(WAIT))
      world.cut_dns[1] = way
      assert(certs:load())
      assert(#world.cut_dns == 0)
      wiki:close()
    end)
  end
end

--- A set-dns is asked again once, and not at all where control answered
--- it: the load fails, and the next is left to its caller.
local function test_a_set_dns_is_asked_again_once_and_never_past_an_answer(tmp: string)
  local _time <close> = HeldClock.hold()
  local broke = Failure.new("h2: the server closed the connection")
  local answer = Failure.coded("tailnet.control: POST /machine/set-dns answered 403: no", 403)
  for i, c in ipairs({ { ways = { broke, broke, broke }, left = 1 }, { ways = { answer, broke }, left = 1 } }) do
    local world = new_world()
    local wiki, certs = certified(world, tmp .. "/" .. tostring(i))
    Poll.run(function()
      assert(wiki:up(WAIT))
      for _, way in ipairs(c.ways) do
        world.cut_dns[#world.cut_dns + 1] = way
      end
      local loaded, _ = certs:load()
      assert(not loaded and #world.cut_dns == c.left, tostring(i) .. ": " .. tostring(#world.cut_dns))
      wiki:close()
    end)
  end
end

--- The names of one load wait for control together, not each in turn.
local function test_a_load_of_two_names_waits_for_control_once(tmp: string)
  local _time <close> = HeldClock.hold()
  local world = new_world()
  world.certs = true
  local ca = acme_fixture.new_server()
  ca.check = function(_domain: string, _token: string): string return "valid" end
  local host = Tailnet.new(options(world, "media-node", 2, { tags = { "tag:media" } }))
  local _miles <close> = assert(host:listen_service("svc:miles", 443))
  local _tv <close> = assert(host:listen_service("svc:tv", 443))
  host.reconnect_wait_ns = RECONNECT_WAIT
  local certs = host:certs({
    domains = { "miles.example.ts.net", "tv.example.ts.net" }, dir = tmp .. "/certs",
    directory = acme_fixture.BASE .. "/directory", request = ca.request, pause = acme_fixture.no_pause,
    settle_ns = 0, ca_classical = true,
  })
  Poll.run(function()
    assert(host:up(WAIT))
    while #assert(host:status()).cert_domains < 3 do
      assert(Clock.sleep(Clock.ms(1)))
    end
    world.failed_connects = math.maxinteger
    drop_control(world)
    while not away(host) do
      assert(Clock.sleep(Clock.ms(1)))
    end
    local began = Clock.monotonic_ns()
    local loaded, why = certs:load()
    local waited = Clock.monotonic_ns() - began
    assert(not loaded and select(2, tostring(why):gsub("waiting to reconnect to control", "")) == 2, why)
    assert(waited >= RECONNECT_WAIT and waited < 2 * RECONNECT_WAIT, tostring(waited))
    host:close()
  end)
end

--- A name the map does not list yet, as a Service's before control
--- names the node its host, is asked for again.
local function test_a_name_not_yet_listed_is_tried_again(tmp: string)
  local world = new_world()
  world.certs = true
  local wiki = Tailnet.new(options(world, "wiki", 1))
  local certs = wiki:certs({
    domain = "svc.example.ts.net", dir = tmp .. "/certs", directory = acme_fixture.BASE .. "/directory",
    pause = acme_fixture.no_pause, settle_ns = 0, ca_classical = true,
  })
  Poll.run(function()
    assert(wiki:up(WAIT))
    local loaded, why = certs:load()
    assert(not loaded and tostring(why):find("not one of the node's names", 1, true) ~= nil, why)
    assert(certs:tries_again(), "a name not yet listed was not asked again")
    wiki:close()
  end)
end

--- The node hands control the key and the cleartext choice it was given.
local function test_control_key_and_fallback_reach_control()
  local world = new_world()
  local given = TailKey.generate().public
  local connects: mut {Control.Options} = {}
  Poll.run(function()
    local a = assert(Tailnet.start(options(world, "a", 1, { control_key = given, connects = connects }), WAIT))
    local b = assert(Tailnet.start(options(world, "b", 2, { control_cleartext_fallback = true, connects = connects }),
      WAIT))
    local keyed, fallen = 0, 0
    for _, o in ipairs(connects) do
      if o.control_key ~= nil then
        assert(o.control_key.bytes == given.bytes, "a's connect carries another key")
        assert(o.cleartext_fallback == nil, "a's connect asks for the cleartext fallback")
        keyed = keyed + 1
      else
        assert(o.cleartext_fallback == true, "b's connect lost the cleartext fallback")
        fallen = fallen + 1
      end
    end
    assert(keyed >= 1 and fallen >= 1, ("%d keyed, %d with the fallback"):format(keyed, fallen))
    a:close()
    b:close()
  end)
end

--- whois names a node by an address with a port or without, a tagged
--- node by `tagged-devices`, the node itself as its own, and an address
--- of no node as false.
local function test_whois_reads_the_map()
  local world = new_world()
  Poll.run(function()
    local a = assert(Tailnet.start(options(world, "a", 1), WAIT))
    local b = assert(Tailnet.start(options(world, "b", 2, { tags = { "tag:server" } }), WAIT))
    -- a sees b once its map has it.
    local deadline = Clock.monotonic_ns() + WAIT
    while a:lookup("b") == nil and Clock.monotonic_ns() < deadline do
      local _, _ = Clock.sleep(Clock.ms(10))
    end
    local who = a:whois("100.64.0.2:4242")
    assert(who ~= nil and who ~= false)
    assert(who.tagged and who.user.login_name == "tagged-devices" and who.node.tags[1] == "tag:server")
    assert(who.node.name == "b.example.ts.net" and who.node.os == "cosmic" and not who.own)
    assert(who.caps["example.com/cap/admin"] ~= nil)
    local six = a:whois("[fd7a:115c:a1e0::2]:80")
    assert(six ~= nil and six ~= false and six.node.id == 2)
    local own = a:whois("100.64.0.1")
    assert(own ~= nil and own ~= false and own.own and own.user.login_name == "alice@example.com")
    assert(a:whois("100.64.0.99") == false)
    -- A user the map has no profile of is a failure, as Go's WhoIs is.
    local c = assert(Tailnet.start(options(world, "c", 3), WAIT))
    while a:lookup("c") == nil and Clock.monotonic_ns() < deadline do
      local _, _ = Clock.sleep(Clock.ms(10))
    end
    local nobody, why = a:whois("100.64.0.3")
    assert(nobody == nil and why.message:find("no user profile", 1, true) ~= nil, tostring(why))
    c:close()
    assert(a:whois("not an address") == false)
    assert(a:lookup("B.example.ts.net.") == "100.64.0.2")
    a:close()
    b:close()
  end)
end

--- A peer control adds reaches the node, and one it removes no longer
--- does: the map's change reconfigures WireGuard and the socket.
local function test_a_map_change_adds_and_removes_a_peer()
  local _time <close> = HeldClock.hold()
  local world = new_world()
  Poll.run(function()
    local a = assert(Tailnet.start(options(world, "a", 1), WAIT))
    local sock = assert(world.socks[assert(a:netmap()).node_key])
    assert(#sock.peers == 0 and sock.derp == 1)
    local c = assert(Tailnet.start(options(world, "c", 2), WAIT))
    local listener <close> = assert(c:listen(7))
    local echo = Poll.spawn(function()
      local conn <close> = assert(listener:accept(WAIT))
      local line, why = conn:read()
      assert(line ~= nil, tostring(why))
      assert(conn:write("echo " .. tostring(line)))
    end)
    local deadline = Clock.monotonic_ns() + WAIT
    while a:lookup("c") == nil and Clock.monotonic_ns() < deadline do
      local _, _ = Clock.sleep(Clock.ms(10))
    end
    assert(#sock.peers == 1 and sock.peers[1]!.public == assert(c:netmap()).node_key)
    -- Control sent its DERP map again with c, unchanged: the socket is not
    -- given it again, which would start its STUN round over.
    assert(sock.derp_maps == 1, tostring(sock.derp_maps))
    local conn <close> = assert(a:dial("c", 7, { timeout_ns = WAIT }))
    assert(conn:write("hi"))
    assert(conn:read() == "echo hi")
    assert(echo:join(WAIT))
    -- Control removes c, as it tells a change: by its ID.
    table.remove(world.known, 2)
    changed(world, '{"PeersRemoved":[2]}')
    deadline = Clock.monotonic_ns() + WAIT
    while a:lookup("c") ~= nil and Clock.monotonic_ns() < deadline do
      local _, _ = Clock.sleep(Clock.ms(10))
    end
    assert(a:lookup("c") == nil and a:whois("100.64.0.2") == false)
    assert(#sock.peers == 0)
    -- A DERP map that does change reaches the socket.
    changed(world, '{"DERPMap":{"Regions":{"2":{"RegionID":2}}}}')
    while sock.derp ~= 2 and Clock.monotonic_ns() < deadline do
      local _, _ = Clock.sleep(Clock.ms(10))
    end
    assert(sock.derp == 2 and sock.derp_maps == 2, tostring(sock.derp_maps))
    local gone, why = a:dial("100.64.0.2", 7, { timeout_ns = Clock.ms(300) })
    assert(gone == nil and why.kind == "timeout", tostring(why))
    a:close()
    c:close()
  end)
end

--- The machine key and the node key are kept in the state directory: a
--- node started again is the same node, registered with no auth key; a
--- key control has expired is replaced, the node still the same.
local function test_the_state_keeps_the_keys_across_a_restart(tmp: string)
  local world = new_world()
  local dir = tmp .. "/state"
  local first_key, first_addresses = "", ""
  Poll.run(function()
    local a = assert(Tailnet.start(options(world, "a", 1, { state = dir }), WAIT))
    first_key = assert(a:netmap()).node_key
    first_addresses = table.concat(a:addresses(), " ")
    a:close()
  end)
  local stat = assert(Fs.stat(dir .. "/tailnet.state"))
  assert((stat.mode & 0x1ff) == 0x180, ("%o"):format(stat.mode))
  assert(table.concat(world.registers, ",") == "auth", table.concat(world.registers, ","))
  Poll.run(function()
    local again = options(world, "a", 1, { state = dir, auth_key = "tskey-auth-spent" })
    local a = assert(Tailnet.start(again, WAIT))
    assert(assert(a:netmap()).node_key == first_key)
    assert(table.concat(a:addresses(), " ") == first_addresses)
    a:close()
  end)
  assert(table.concat(world.registers, ",") == "auth,none", table.concat(world.registers, ","))
  assert(#world.known == 1)
  -- Control expires the key: the next start replaces it, naming the old.
  world.expired[first_key] = true
  Poll.run(function()
    local a = assert(Tailnet.start(options(world, "a", 1, { state = dir }), WAIT))
    assert(assert(a:netmap()).node_key ~= first_key)
    assert(table.concat(a:addresses(), " ") == first_addresses)
    a:close()
  end)
  assert(table.concat(world.registers, ",") == "auth,none,expired,auth", table.concat(world.registers, ","))
  assert(#world.known == 1)
end

--- With no auth key, the login URL control returns goes to
--- [`on_login_url`], and the register that follows it waits for the person.
local function test_a_login_url_goes_to_the_program()
  local world = new_world()
  local urls: mut {string} = {}
  Poll.run(function()
    local opts = options(world, "a", 1, {
      auth_key = "", on_login_url = function(url: string) urls[#urls + 1] = url end,
    })
    local a = assert(Tailnet.start(opts, WAIT))
    assert(#a:addresses() == 2)
    a:close()
  end)
  assert(table.concat(urls, ",") == LOGIN_URL)
  assert(table.concat(world.registers, ",") == "none,followup", table.concat(world.registers, ","))
end

--- A node with no auth key of its own registers with the stored one, and reads it only when it registers.
local function test_a_stored_key_registers_the_node(tmp: string)
  local world = new_world()
  local asked: mut {string} = {}
  local first = ""
  local function starts()
    Poll.run(function()
      local a = assert(Tailnet.start(options(world, "a", 1, { state = tmp .. "/state", auth_key = "", stored_key = function(url: string): string
        asked[#asked + 1] = url
        return GOOD_KEY
      end }), WAIT))
      first = assert(a:netmap()).node_key
      a:close()
    end)
  end
  starts()
  starts()
  assert(table.concat(asked, ",") == "https://control.test", table.concat(asked, ","))
  -- It also replaces a node key that has expired.
  world.expired[first] = true
  starts()
  assert(#asked == 2)
  assert(table.concat(world.registers, ",") == "auth,none,none,expired,auth" or table.concat(world.registers, ",") == "auth,none,expired,auth", table.concat(world.registers, ","))
  Poll.run(function()
    local b = assert(Tailnet.start(options(world, "b", 1, { stored_key = function(_: string): string
      error("a given key wins")
    end }), WAIT))
    b:close()
  end)
end

--- A stored key that control refuses, or that cannot be read, leaves the login to a person.
local function test_a_stored_key_that_is_refused_leaves_the_login_url()
  for _, case in ipairs({ { key = "tskey-auth-old", said = "the stored auth key is refused", registers = "auth,none,followup" },
      { key = "tskey-auth-401", said = "answered 401: no KEY", registers = "auth,none,followup" },
      { key = "", said = "the stored auth key cannot be read: locked", registers = "none,followup" } }) do
    local world = new_world()
    local urls: mut {string} = {}
    local lines: mut {string} = {}
    Poll.run(function()
      local a = assert(Tailnet.start(options(world, "a", 1, { auth_key = "", stored_key = function(_: string): (string | false) | (nil, Failure)
        if case.key == "" then return nil, Failure.new("locked") end
        return case.key
      end, on_login_url = function(url: string) urls[#urls + 1] = url end, log = function(line: string)
        lines[#lines + 1] = line
      end }), WAIT))
      a:close()
    end)
    assert(table.concat(urls, ",") == LOGIN_URL)
    assert(table.concat(world.registers, ",") == case.registers, table.concat(world.registers, ","))
    assert(table.concat(lines, "\n"):find(case.said, 1, true) ~= nil, table.concat(lines, "\n"))
  end
end

--- A followup that fails as the person approves (Tailscale's control
--- answers 410) is asked again with the same key, which control now
--- holds registered: the node comes up, with no second login URL.
local function test_a_failed_followup_asks_again_with_the_same_key()
  local _time <close> = HeldClock.hold()
  local world = new_world()
  world.gone_followups = 1
  local urls: mut {string} = {}
  local logged: mut {string} = {}
  Poll.run(function()
    local opts = options(world, "a", 1, {
      auth_key = "", on_login_url = function(url: string) urls[#urls + 1] = url end,
      log = function(line: string) logged[#logged + 1] = line end,
    })
    local a = assert(Tailnet.start(opts, WAIT))
    assert(#a:addresses() == 2)
    a:close()
  end)
  assert(table.concat(urls, ",") == LOGIN_URL)
  assert(not table.concat(logged, "\n"):find("410", 1, true), "the 410 of an approval is no news")
  assert(table.concat(world.registers, ",") == "none,followup,none", table.concat(world.registers, ","))
  assert(#world.known == 1)
end

--- A followup on a connection that died with no word ends at its own
--- limit, and the login follows up again at once on a new connection,
--- with no plain register between: control answers the node registered
--- once the person has approved. A register rate-limited before the
--- login URL leaves the followup its own limit.
local function test_a_silent_followup_ends_at_its_limit_and_asks_again()
  local world = new_world()
  world.silent_followups = 1
  world.rate_limited, world.rate_wait_ns = 1, Clock.ms(50)
  local urls: mut {string} = {}
  Poll.run(function()
    local opts = options(world, "a", 1, {
      auth_key = "", followup_ns = Clock.ms(100), on_login_url = function(url: string)
        urls[#urls + 1] = url
      end,
    })
    local started = Clock.monotonic_ns()
    local a = assert(Tailnet.start(opts, WAIT))
    assert(Clock.monotonic_ns() - started < Clock.seconds(5))
    a:close()
  end)
  assert(table.concat(urls, ",") == LOGIN_URL)
  assert(table.concat(world.registers, ",") == "none,followup,followup", table.concat(world.registers, ","))
  assert(#world.known == 1)
end

--- Whether every register of `world` named one node key.
local function one_key(world: World): boolean
  for _, k in ipairs(world.register_keys) do
    if k ~= world.register_keys[1] then return false end
  end
  return #world.register_keys > 0
end

--- A login URL that expires before the person opens it (control
--- answers the followup 410 "auth path not found" and registers
--- nothing) is no failure: the node asks again with the same key, tells
--- the fresh login URL control answers, and comes up once the person
--- approves that one.
local function test_an_expired_login_url_tells_a_fresh_one()
  local _time <close> = HeldClock.hold()
  local world = new_world()
  world.expired_links = 2
  local urls: mut {string} = {}
  Poll.run(function()
    local opts = options(world, "a", 1, {
      auth_key = "", on_login_url = function(url: string) urls[#urls + 1] = url end,
    })
    local a = assert(Tailnet.start(opts, WAIT))
    assert(#a:addresses() == 2)
    a:close()
  end)
  local want = { LOGIN_URL, LOGIN_URL .. "/1", LOGIN_URL .. "/2" }
  assert(table.concat(urls, ",") == table.concat(want, ","), table.concat(urls, ","))
  assert(table.concat(world.registers, ",") == "none,followup,none,followup,none,followup",
    table.concat(world.registers, ","))
  assert(one_key(world), "the node registered more than one key")
  assert(#world.known == 1)
end

--- A followup that answers a fresh login URL at once, the last having
--- expired, is waited on as the first was: the node tells the new URL
--- and follows it up, with the same key.
local function test_a_followup_answering_a_fresh_login_url_tells_it()
  local world = new_world()
  world.fresh_followups = 1
  local urls: mut {string} = {}
  Poll.run(function()
    local opts = options(world, "a", 1, {
      auth_key = "", on_login_url = function(url: string) urls[#urls + 1] = url end,
    })
    local a = assert(Tailnet.start(opts, WAIT))
    a:close()
  end)
  assert(table.concat(urls, ",") == LOGIN_URL .. "," .. LOGIN_URL .. "/1", table.concat(urls, ","))
  assert(table.concat(world.registers, ",") == "none,followup,followup", table.concat(world.registers, ","))
  assert(one_key(world), "the node registered more than one key")
  assert(#world.known == 1)
end

--- A followup whose connection drops before the person approves is
--- asked again on a new connection, after one that fails to connect:
--- control answers the login URL anew, told once, and waited on again.
local function test_a_followup_lost_before_approval_waits_again()
  local _time <close> = HeldClock.hold()
  local world = new_world()
  world.lost_followups = 1
  world.failed_connects = 1
  local urls: mut {string} = {}
  Poll.run(function()
    local opts = options(world, "a", 1, {
      auth_key = "", on_login_url = function(url: string) urls[#urls + 1] = url end,
    })
    local a = assert(Tailnet.start(opts, WAIT))
    a:close()
  end)
  assert(table.concat(urls, ",") == LOGIN_URL)
  assert(table.concat(world.registers, ",") == "none,followup,none,followup", table.concat(world.registers, ","))
end

--- A followup answered with the login URL again, and an ask after it
--- that fails, are asked again after a wait: the node comes up once the
--- person approves, told the URL once.
local function test_a_repeated_followup_and_a_failed_ask_are_asked_again()
  local _time <close> = HeldClock.hold()
  local world = new_world()
  world.repeated_followups = 1
  world.failed_asks = 1
  local urls: mut {string} = {}
  Poll.run(function()
    local opts = options(world, "a", 1, {
      auth_key = "", on_login_url = function(url: string) urls[#urls + 1] = url end,
    })
    local a = assert(Tailnet.start(opts, WAIT))
    a:close()
  end)
  assert(table.concat(urls, ",") == LOGIN_URL)
  assert(table.concat(world.registers, ",") == "none,followup,none,none,followup", table.concat(world.registers, ","))
end

--- Followups that keep failing are asked again with waits that grow, and
--- `start` fails once its limit passes, saying why.
local function test_failing_followups_back_off_until_the_limit()
  local _time <close> = HeldClock.hold()
  local world = new_world()
  world.lost_followups = 1000
  Poll.run(function()
    local opts = options(world, "a", 1, { auth_key = "", on_login_url = function(_: string) end })
    local node, why = Tailnet.start(opts, Clock.seconds(4))
    assert(node == nil and why.message:find("connection is closed", 1, true) ~= nil, tostring(why))
  end)
  -- Waits of 1 s then 2 s: two asks, each followed by a followup.
  assert(table.concat(world.registers, ",") == "none,followup,none,followup,none,followup",
    table.concat(world.registers, ","))
end

--- A followup control refuses ends the login at once: it is not asked
--- again.
local function test_a_refused_followup_is_not_asked_again()
  local world = new_world()
  world.refused_followups = 1
  Poll.run(function()
    local opts = options(world, "a", 1, { auth_key = "", on_login_url = function(_: string) end })
    local node, why = Tailnet.start(opts, WAIT)
    assert(node == nil and why.message:find("403", 1, true) ~= nil, tostring(why))
  end)
  assert(table.concat(world.registers, ",") == "none,followup", table.concat(world.registers, ","))
end

--- A refused registration fails `start`, saying why, and a node with no
--- state that is not ephemeral is refused as it is made.
local function test_refusals()
  local world = new_world()
  Poll.run(function()
    local opts = options(world, "a", 1, { auth_key = "tskey-auth-bad" })
    local node, why = Tailnet.start(opts, WAIT)
    assert(node == nil and why.message:find("bad key", 1, true) ~= nil, tostring(why))
  end)
  local ok, raised = pcall(Tailnet.new, { hostname = "a" })
  assert(not ok and tostring(raised):find("needs state", 1, true) ~= nil, tostring(raised))
end

--- The packet filter holds incoming connections to the policy: a port
--- no rule opens is never reached, while the node's own connections out
--- still get their replies.
local function test_the_packet_filter_holds_incoming_connections()
  local _time <close> = HeldClock.hold()
  local world = new_world()
  world.filter = '[{"SrcIPs":["*"],"DstPorts":[{"IP":"100.64.0.1","Ports":{"First":80,"Last":80}}]}]'
  Poll.run(function()
    local server = assert(Tailnet.start(options(world, "server", 1), WAIT))
    local client = assert(Tailnet.start(options(world, "client", 2), WAIT))
    local open <close> = assert(server:listen(80))
    local _shut <close> = assert(server:listen(22))
    local deadline = Clock.monotonic_ns() + WAIT
    while client:lookup("server") == nil and Clock.monotonic_ns() < deadline do
      local _, _ = Clock.sleep(Clock.ms(10))
    end
    local accepted = Poll.spawn(function()
      local conn <close> = assert(open:accept(WAIT))
      assert(conn:write("open"))
    end)
    local conn <close> = assert(client:dial("server", 80, { timeout_ns = WAIT }))
    assert(conn:read() == "open")
    assert(accepted:join(WAIT))
    local refused, why = client:dial("server", 22, { timeout_ns = Clock.ms(300) })
    assert(refused == nil and why.kind == "timeout", tostring(why))
    server:close()
    client:close()
  end)
end

--- Waits, as long as WAIT, for `cond`.
local function eventually(cond: function(): boolean, what: string)
  local deadline = Clock.monotonic_ns() + WAIT
  while not cond() do
    assert(Clock.monotonic_ns() < deadline, "never: " .. what)
    local _, _ = Clock.sleep(Clock.ms(10))
  end
end

--- A member that waits for a person or an admin says so, `up` returns meanwhile, and its end closes the connection to control.
local function test_a_member_waits_for_an_approval()
  local world = new_world()
  world.silent_followups = 1
  local clients: mut {Control.Client} = {}
  local kept: Kept = { text = false }
  local function member(): Member.Membership
    return Member.new({ state = kept, adapt = function(how: Tailnet.Options): Tailnet.Options
      local fake = options(world, how.hostname!, 1)
      return { ...how, control_url = "https://control.test", sock = fake.sock, followup_ns = Clock.seconds(20),
        control = function(o: Control.Options): (Control.Client) | (nil, Failure)
          local client, why = assert(fake.control)(o)
          if client == nil then return nil, why end
          clients[#clients + 1] = client
          return client
        end }
    end })
  end
  Poll.run(function()
    do
      local one <close> = member()
      assert(one:up({}))
      local now = assert(one:status())
      assert(now.backend_state == "NeedsLogin" and now.auth_url == LOGIN_URL, now.backend_state)
    end
    assert(Clock.sleep(Clock.ms(20)))
    local first = clients[1]!
    assert(first is FakeClient and first.dead, "the connection to control is left open")
    world.unapproved = true
    local two <close> = member()
    assert(two:up({ authkey = GOOD_KEY }))
    assert(assert(two:status()).backend_state == "NeedsMachineAuth", assert(two:status()).backend_state)
    world.unapproved = false
    changed(world)
    eventually(function(): boolean return assert(two:status()).backend_state == "Running" end, "the approval")
  end)
end

--- The exit node of a test, `home`: a WireGuard device, a stack at the
--- node's own address, whose peerapi answers names, and a stack that
--- stands for the internet past it.
local record Out
  device: Wireguard.Device
  near: Netstack.Stack
  far: Netstack.Stack
  --- What its DNS was asked, `name type` each.
  asked: mut {string}
end

--- Serves DNS over HTTPS on `listener`, as Go's peerapi does.
local function answer_names(listener: Net.Acceptor, out: Out)
  local records: {string: {string}} = {
    ["site.test"] = { SILENT, PUBLIC }, ["inside.test"] = { "192.168.1.1" }, ["peer.test"] = { "100.64.0.1" },
  }
  while true do
    local conn = listener:accept()
    if conn == nil then return end
    local held <close> = conn
    local steps = Message.request_reader()
    local request: Message.Request? = nil
    while request == nil do
      local chunk, why = held:read()
      assert(chunk ~= nil and chunk ~= false, tostring(why))
      local read = steps:feed(chunk)
      assert(read.status == "more" or read.status == "done", read.reason)
      request = read.request
    end
    assert(request.method == "POST" and request.target == "/dns-query", request.target)
    local query = assert(Dns.decode(request.body))
    local question = query.questions[1]!
    out.asked[#out.asked + 1] = question.name .. " " .. tostring(question.type)
    local answers: mut {Dns.Record} = {}
    for _, address in ipairs(records[question.name] or {}) do
      answers[#answers + 1] = { name = question.name, type = Dns.A, class = Dns.IN, cache_flush = false, ttl_seconds = 60, address = address }
    end
    local body = assert(Dns.encode({ ...Dns.reply(query), rcode = if #answers == 0 then 3 else 0 end, answers = answers }))
    assert(held:write(assert(Message.format_response({ status = 200,
      headers = { ["Content-Type"] = "application/dns-message", Connection = "close" }, body = body }))))
  end
end

--- Makes `home` in `world`, known to control as its first node.
local function exit_node(world: World): Out
  local secret = TailKey.generate()
  local home: Known = { id = 1, key = secret.public.bytes, disco = TailKey.generate().public.bytes, hostname = "home", user = 1, tags = {},
    machine = TailKey.generate().public.bytes, expired = false, key_expiry = "", endpoints = {}, services_hash = "", vips = {},
    home = 1, cap = 130, no_hybrid = false, attributes = {}, hostinfo = {}, exit_port = 4000 }
  world.known[1] = home
  local out: Out? = nil
  local device = Wireguard.new({
    secret = secret,
    send = function(datagram: string, public?: string, _endpoint?: string)
      local to = if public ~= nil then world.socks[public] else nil end
      if to ~= nil then to.receive(datagram, "fake:" .. Codec.hex(home.key), home.key) end
    end,
    deliver = function(packet: string, _public: string)
      local o = assert(out)
      if assert(Packet.parse(packet)).destination == Packet.address(PUBLIC) then
        o.far:input(packet)
      else
        o.near:input(packet)
      end
    end,
  })
  local output = NetstackFixture.whole(function(packet: string) local _ = device:send(packet) end)
  local made: Out = { device = device, near = assert(Netstack.new({ addresses = { "100.64.0.1", "fd7a:115c:a1e0::1" }, output = output })),
    far = assert(Netstack.new({ addresses = { PUBLIC }, output = output })), asked = {} }
  out = made
  world.socks[home.key] = { world = world, public = home.key, peers = {}, derp = 0, derp_maps = 0, closed = false,
    receive = function(datagram: string, endpoint: string, _public?: string)
      device:receive(datagram, endpoint)
    end }
  return made
end

--- A node reaches the internet through an exit node once one is chosen:
--- a name is looked up there and its addresses tried in turn; a name that
--- leads to a private or a tailnet address is refused, and so is one
--- under the tailnet's suffix, which is not even asked; nothing opens a
--- connection to the node from past the tailnet; and with the choice
--- taken back, or the peer no longer allowed, no such dial is made.
local function test_an_exit_node_carries_the_internet()
  local world = new_world()
  Poll.run(function()
    local out = exit_node(world)
    local laptop = assert(Tailnet.start(options(world, "laptop", 2), WAIT))
    eventually(function(): boolean
      return laptop:lookup("home") ~= nil
    end, "the exit node's name")
    assert(out.device:set_peer(known_as(world, "laptop").key, { allowed_ips = { "100.64.0.2/32", "fd7a:115c:a1e0::2/128" } }))

    local _, none = laptop:dial("site.test", 80, { timeout_ns = WAIT })
    assert(none!.message:find("no node of the tailnet", 1, true) ~= nil, tostring(none))
    local _, no_exit = laptop:dial(PUBLIC, 80, { timeout_ns = WAIT })
    assert(no_exit!.message:find("requires an exit node", 1, true) ~= nil, tostring(no_exit))
    local _, unknown = laptop:use_exit_node("nobody")
    assert(unknown!.message:find("no peer is named nobody", 1, true) ~= nil, tostring(unknown))

    local names = assert(out.near:listen(4000))
    local site = assert(out.far:listen(80))
    local tasks: {Poll.Task} = {
      Poll.spawn(function() out.device:run() end),
      Poll.spawn(function() out.near:run() end),
      Poll.spawn(function() out.far:run() end),
      Poll.spawn(function() answer_names(names, out) end),
      Poll.spawn(function()
        while true do
          local conn = site:accept()
          if conn == nil then return end
          local _ = Poll.spawn(function()
            local held <close> = conn
            assert(held:write("a public site"))
            -- Open until the client leaves, as a browser's is.
            while held:read() is string do end
          end)
        end
      end),
    }

    assert(laptop:use_exit_node("home"))
    local status = assert(laptop:status())
    assert(status.peers[1]!.exit_node and status.peers[1]!.exit_node_option and #status.health == 0, table.concat(status.health, "; "))
    for _, host in ipairs({ PUBLIC, "site.test", "Site.Test." }) do
      local conn <close> = assert(laptop:dial(host, 80, { timeout_ns = Clock.seconds(2) }))
      assert(conn:read() == "a public site", host)
    end
    assert(table.concat(out.asked, ", ") == "site.test 1, site.test 1", table.concat(out.asked, ", "))

    for host, words in pairs({
        ["inside.test"] = "192.168.1.1, a private address", ["peer.test"] = "100.64.0.1, a carrier-grade NAT address",
        ["gone.test"] = "finds no address of gone.test", ["192.168.1.1"] = "is a private address",
        ["gone.example.ts.net"] = "no node of the tailnet", ["gone"] = "no node of the tailnet",
    }) do
      local conn, why = laptop:dial(host, 80, { timeout_ns = WAIT })
      assert(conn == nil and why.message:find(words, 1, true) ~= nil, host .. ": " .. tostring(why))
    end
    assert(not table.concat(out.asked, ","):find("example.ts.net", 1, true), "a name of the tailnet left it")

    -- From past the tailnet nothing opens a connection, though the filter's rules let "*" in.
    local stack = assert(laptop.stack)
    local function come_in(source: string, flags: integer): integer
      local before = stack.counts.received
      laptop:inbound(Packet.ip(Packet.address(source)!, Packet.address("100.64.0.2")!, Packet.TCP,
        string.pack(">I2I2I4I4BBI2I2I2", 5555, 8080, 1, 1, 0x50, flags, 1024, 0, 0)))
      return stack.counts.received - before
    end
    assert(come_in("100.64.0.1", 0x02) == 1 and come_in(PUBLIC, 0x02) == 0 and come_in(PUBLIC, 0x12) == 1)
    -- No private address routes to the exit node.
    assert(assert(laptop.device):route(Packet.address("10.0.0.1")!) == nil)
    assert(assert(laptop.device):route(Packet.address("fd00::1")!) == nil)

    -- Renamed, it is the same machine; another that takes its name is not.
    local home = known_as(world, "home")
    home.hostname = "attic"
    changed(world)
    eventually(function(): boolean return laptop:lookup("attic") ~= nil end, "the new name")
    assert(assert(laptop:exit_node()).hostname == "attic")
    local through <close> = assert(laptop:dial(PUBLIC, 80, { timeout_ns = WAIT }))
    assert(through:read() == "a public site")
    local other: Known = { ...home, id = 9, key = TailKey.generate().public.bytes, hostname = "home" }
    world.known[#world.known + 1] = other
    changed(world)
    eventually(function(): boolean return laptop:lookup("home") == "100.64.0.9" end, "the name taken")
    assert(assert(laptop:exit_node()).hostname == "attic")
    assert(through:write("more"))
    -- Chosen instead, it ends the connection that the first carried.
    assert(laptop:use_exit_node("home"))
    local _, moved = through:write("more")
    assert(moved!.message:find("stopped carrying this connection", 1, true) ~= nil, tostring(moved))
    assert(laptop:use_exit_node("attic"))
    -- Peers dropped at this node's own expiry stay dropped until a map.
    laptop:drop_peers()
    assert(laptop:use_exit_node("attic") and next(laptop.configured) == nil)
    world.known[#world.known] = nil
    home.hostname = "home"
    home.exit_v6 = true
    changed(world)
    eventually(function(): boolean return laptop:lookup("home") == "100.64.0.1" end, "the name back")
    assert(#assert(laptop:lookup_out(assert(laptop.stack), "site.test", WAIT)) == 2)

    -- An expired key carries nothing, and what went through it is reset.
    local open <close> = assert(laptop:dial(PUBLIC, 80, { timeout_ns = WAIT }))
    assert(open:read() == "a public site")
    home.expired = true
    changed(world)
    eventually(function(): boolean return #assert(laptop:status()).health == 1 end, "the expired key in the health")
    local _, expired = laptop:dial(PUBLIC, 80, { timeout_ns = WAIT })
    assert(expired!.message:find("has expired", 1, true) ~= nil, tostring(expired))
    local _, cut = open:write("more")
    assert(cut!.message:find("stopped carrying this connection", 1, true) ~= nil, tostring(cut))
    home.expired = false
    changed(world)
    eventually(function(): boolean return #assert(laptop:status()).health == 0 end, "the key renewed")
    local _, onion = laptop:dial("site.onion", 80, { timeout_ns = WAIT })
    assert(onion!.message:find("not a public internet name", 1, true) ~= nil, tostring(onion))

    known_as(world, "home").exit_port = nil
    changed(world)
    eventually(function(): boolean return #assert(laptop:status()).health == 1 end, "the lost exit node in the health")
    local _, lost = laptop:dial(PUBLIC, 80, { timeout_ns = WAIT })
    assert(lost!.message:find("attic is not an exit node", 1, true) ~= nil, tostring(lost))
    known_as(world, "home").exit_port = 4000
    changed(world)
    eventually(function(): boolean return #assert(laptop:status()).health == 0 end, "the exit node back")
    assert(laptop:use_exit_node(nil))
    assert(assert(laptop.device):route(Packet.address(PUBLIC)!) == nil)
    local _, ended = laptop:dial(PUBLIC, 80, { timeout_ns = WAIT })
    assert(ended!.message:find("requires an exit node", 1, true) ~= nil, tostring(ended))
    for _, task in ipairs(tasks) do
      task:cancel()
    end
    laptop:close()
    out.near:close()
    out.far:close()
    out.device:close()
  end)
end

--- A node's status follows its life: no state before up, its own
--- entry and each peer's once running, with the users who own them;
--- stopped once closed. A ping before up fails; one after names the
--- region the stand-in socket says it answered over.
local function test_status_names_the_node_and_its_peers()
  local world = new_world()
  local alice = Tailnet.new(options(world, "alice-laptop", 1))
  assert(assert(alice:status()).backend_state == "NoState")
  Poll.run(function()
    local none, why = alice:ping("wiki")
    assert(none == nil and why.message:find("not up", 1, true) ~= nil)
    assert(alice:up(WAIT))
    local wiki = assert(Tailnet.start(options(world, "wiki", 2), WAIT))
    eventually(function(): boolean return alice:lookup("wiki") ~= nil end, "wiki in alice's map")
    local status = assert(alice:status())
    assert(status.backend_state == "Running", status.backend_state)
    assert(status.magic_dns_suffix == "example.ts.net" and status.magic_dns)
    assert(table.concat(status.addresses, " ") == table.concat(alice:addresses(), " "))
    local own = assert(status.self)
    assert(own.host_name == "alice-laptop" and own.dns_name == "alice-laptop.example.ts.net" and own.online)
    assert(#status.peers == 1)
    local peer = status.peers[1]!
    assert(peer.host_name == "wiki" and peer.os == "cosmic" and peer.user_id == 2 and peer.direct == "")
    assert(peer.addresses[1] == wiki:addresses()[1])
    assert(status.users[1]!.login_name == "alice@example.com" and status.users[2]!.display_name == "Bob")
    local pong = assert(alice:ping("wiki"))
    assert(pong.derp_region == "one", pong.derp_region)
    wiki:close()
    alice:close()
  end)
  assert(assert(alice:status()).backend_state == "Stopped")
end

--- A Funnel listener takes the connections an ingress server passes on,
--- each named by the client's own address, and those alone: a peer the
--- policy does not make one, a request for another port or name, and a
--- client said to be of the tailnet are refused. Closing the listener
--- closes the peerapi and tells control.
local function test_a_funnel_listener_takes_the_internets_connections()
  local world = funnel_world("site", 1)
  local site = Tailnet.new(options(world, "site", 1))
  local listener = assert(site:listen_funnel(443, { timeout_ns = WAIT }))
  local twice, why = site:listen_funnel(443)
  assert(twice == nil and why.message:find("already", 1, true) ~= nil, tostring(why))
  Poll.run(function()
    local server = assert(Tailnet.start(options(world, "ingress", 2), WAIT))
    local other = assert(Tailnet.start(options(world, "other", 3), WAIT))
    assert(site:up(WAIT))
    local port = peerapi_port(world, "site")
    eventually(function(): boolean
      return server:lookup("site") ~= nil and other:lookup("site") ~= nil
    end, "the site")
    local own = "100.64.0.3:" .. tostring(port)
    local function ask(node: Tailnet.Node, client: string, target: string, host?: string): string
      local conn <close> = assert(node:dial("site", port, { timeout_ns = WAIT }))
      return (ingress(conn, client, target, host):match("^HTTP/1%.1 (%d+)")) or "none"
    end
    local good <const> = "site.example.ts.net:443"
    local taken = Poll.spawn(function()
      for _, host in ipairs({ "203.0.113.7", "2001:db8::7" }) do
        local conn <close> = assert(listener:accept())
        assert(assert(conn:peer()).host == host and assert(conn:peer()).port == 4242)
        assert(not site:owns(assert(conn.listener)) and assert(conn.listener).port == 443)
        assert(site:whois(host) == false)
        local said = conn:read()
        assert(said == "hello", tostring(said))
        assert(conn:write("from the site"))
      end
    end)
    for _, client in ipairs({ "203.0.113.7:4242", "[2001:db8::7]:4242" }) do
      local conn <close> = assert(server:dial("site", port, { timeout_ns = WAIT }))
      local answer = ingress(conn, client, good, own)
      assert(answer == "HTTP/1.1 101 Switching Protocols\r\n\r\n", answer)
      assert(conn:write("hello"))
      assert(conn:read() == "from the site")
    end
    assert(taken:join(WAIT))
    -- A peer that is no ingress server does not get so far as to ask.
    local stranger, why1 = other:dial("site", port, { timeout_ns = Clock.ms(300) })
    assert(stranger == nil and why1.kind == "timeout", tostring(why1))
    assert(ask(server, "203.0.113.7:4242", "site.example.ts.net:8443") == "403")
    assert(ask(server, "203.0.113.7:4242", "other.example.ts.net:443") == "403")
    assert(ask(server, "203.0.113.7:4242", good, "evil.example") == "403")
    assert(ask(server, "100.64.0.2:4242", good) == "400")
    -- The filter holds every other port shut.
    local shut, why2 = server:dial("site", port - 1, { timeout_ns = Clock.ms(300) })
    assert(shut == nil and why2.kind == "timeout", tostring(why2))
    -- Nor does a policy that opens every port let a stranger at the peerapi.
    world.filter = world.filter:gsub('"First":443,"Last":443', '"First":0,"Last":65535')
    changed(world)
    eventually(function(): boolean
      local open, why6 = other:dial("site", port - 1, { timeout_ns = Clock.ms(300) })
      return open == nil and why6.message:find("refused", 1, true) ~= nil
    end, "every port open")
    local again, why7 = other:dial("site", port, { timeout_ns = Clock.ms(300) })
    assert(again == nil and why7.kind == "timeout", tostring(why7))
    -- The gate is for what opens a connection: the answer to a dial the
    -- node made from that port passes as any other.
    for flags, gated in pairs({ [0x02] = true, [0x12] = false, [0x10] = false }) do
      local segment = string.pack(">I2I2I4I4BBI2I2I2", 5432, port, 0, 0, 0x50, flags, 1024, 0, 0)
      local header = assert(Packet.parse(Packet.ip("\100\64\0\2", "\100\64\0\3", Packet.TCP, segment)))
      assert(site:for_peerapi(header) == gated, tostring(flags))
    end
    -- A port the policy does not list, and a node with no Funnel at all.
    local none, why3 = site:listen_funnel(80)
    assert(none == nil and why3.message:find("the policy allows 443,8443-8444", 1, true) ~= nil, tostring(why3))
    local without, why4 = other:listen_funnel(443)
    assert(without == nil and why4.message:find("HTTPS", 1, true) ~= nil, tostring(why4))
    -- A policy that takes Funnel away shows in the node's status.
    local site_known = known_as(world, "site")
    assert(#assert(site:status()).health == 0)
    local granted = site_known.attributes
    site_known.attributes = { "https" }
    changed(world)
    eventually(function(): boolean
      return table.concat(assert(site:status()).health):find("port 443: tailnet: the node may not use Funnel", 1, true) ~= nil
    end, "the lost Funnel told")
    site_known.attributes = granted
    changed(world)
    eventually(function(): boolean return #assert(site:status()).health == 0 end, "Funnel given back")
    assert(listener:close())
    eventually(function(): boolean return site_known.hostinfo["IngressEnabled"] == nil end, "control told")
    assert(site_known.hostinfo["Services"] == nil)
    local closed, why5 = server:dial("site", port, { timeout_ns = WAIT })
    assert(closed == nil and why5.message:find("refused", 1, true) ~= nil, tostring(why5))
    for _, node in ipairs({ site, server, other }) do
      node:close()
    end
  end)
end

--- A TSMP ping goes through the tunnel to the peer's node, whatever its
--- filter; only a pong from the address asked answers it, and closing the
--- node ends the wait.
local function test_a_tsmp_ping_goes_through_the_tunnel()
  local world = new_world()
  -- The peer's filter lets nothing in: its Tailscale answers all the same.
  world.filter = "[]"
  Poll.run(function()
    local a = assert(Tailnet.start(options(world, "a", 1), WAIT))
    local b = assert(Tailnet.start(options(world, "b", 2), WAIT))
    eventually(function(): boolean return a:lookup("b") ~= nil end, "b in a's map")
    for _, target in ipairs({ "b", "fd7a:115c:a1e0::2" }) do
      local pong = assert(a:ping(target, "TSMP", WAIT))
      assert(pong.latency_ns > 0 and pong.endpoint == nil and pong.derp_region == nil)
    end
    -- A pong from another address than the one asked answers nothing.
    local b_key = assert(b:netmap()).node_key
    local waiting = Poll.spawn(function()
      local pong, why = a:ping("b", "TSMP", WAIT)
      assert(pong == nil and why.message == "tailnet: ping b: the node is closed", tostring(why))
    end)
    world.socks[b_key]!.closed = true
    eventually(function(): boolean return next(a.tsmp_asked) ~= nil end, "a ping out")
    local data = assert((next(a.tsmp_asked)))
    a:inbound(Packet.ip("\100\64\0\9", "\100\64\0\1", 99, "o" .. data .. "\0\0"))
    assert(a.tsmp_asked[data]!.latency_ns == nil)
    local none, why = a:ping("b", "TSMP", Clock.ms(50))
    assert(none == nil and why.kind == "timeout" and why.message == "tailnet: ping b: no pong", tostring(why))
    a:close()
    assert(waiting:join(WAIT))
    b:close()
  end)
end

--- A tagged node hosts a Tailscale Service, as tsnet's ListenService:
--- its Hostinfo carries the services' hash, control asks it for the list
--- by c2n and gives the service addresses, and a peer reaches it there
--- by the service's name; the list follows the listeners open, and a
--- node that is not tagged is refused.
local function test_a_tagged_node_hosts_a_service()
  local world = new_world()
  -- Grants at the host node and at the service apart, as control sends
  -- a grant whose dst is a Service (svc:wiki) to the Service's addresses.
  world.filter = '[{"SrcIPs":["*"],"DstPorts":[{"IP":"*","Ports":{"First":0,"Last":65535}}]},' ..
    '{"SrcIPs":["100.64.0.0/10","fd7a:115c:a1e0::/48"],"CapGrant":[' ..
    '{"Dsts":["100.64.0.1/32","fd7a:115c:a1e0::1/128"],"CapMap":{"example.com/cap/admin":[{}]}},' ..
    '{"Dsts":["100.100.0.0/16","fd7a:115c:a1e0:ab12::/64"],"CapMap":{"example.com/cap/wiki":[{"pages":"all"}]}}]}]'
  local host = Tailnet.new(options(world, "wiki-1", 2, { tags = { "tag:wiki" } }))
  -- A listener made before the node is up waits for the service's addresses.
  local listener <close> = assert(host:listen_service("svc:wiki", 80))
  for _, bad in ipairs({ "wiki", "svc:", "svc:-wiki", "svc:wi.ki", "svc:" .. string.rep("a", 64) }) do
    local none, why = host:listen_service(bad, 80)
    assert(none == nil and why.message:find("not a Tailscale Service name", 1, true) ~= nil, bad)
  end
  Poll.run(function()
    assert(host:up(WAIT))
    local alice = assert(Tailnet.start(options(world, "alice-laptop", 1), WAIT))
    local one = '[{"Name":"svc:wiki","Ports":["tcp:80"],"Active":true}]'
    eventually(function(): boolean return #world.vip_answers > 0 end, "control asked for the services")
    assert(world.vip_answers[1] == ('{"VIPServices":%s,"ServicesHash":"%s"}'):format(one,
      Hash.hex_sha256(one .. "\n")), world.vip_answers[1])
    assert(host:service_fqdn("svc:wiki") == "wiki.example.ts.net")
    eventually(function(): boolean return alice:lookup("wiki") ~= nil end, "the service's name in alice's map")
    assert(alice:lookup("wiki") == "100.100.1.1", alice:lookup("wiki"))
    for _, target in ipairs({ "wiki", "fd7a:115c:a1e0:ab12::1:1" }) do
      local served = Poll.spawn(function()
        local conn <close> = assert(listener:accept(WAIT))
        local here = assert(conn.listener)
        assert(host:owns(here), here.host)
        local who, why = host:whois(assert(conn:peer()).host!)
        assert(who ~= nil and who ~= false and who.node.host_name == "alice-laptop", tostring(why))
        -- Asked at the node, the node's grants; at the service's address, the service's.
        assert(who.caps["example.com/cap/admin"] ~= nil and who.caps["example.com/cap/wiki"] == nil)
        local there = host:whois(assert(conn:peer()).host!, here.host)
        assert(there ~= nil and there ~= false and there.caps["example.com/cap/admin"] == nil)
        assert(there.caps["example.com/cap/wiki"] ~= nil, here.host)
        -- An `at` that is no address of the peer's family has no grants, never the node's.
        local nowhere = host:whois(assert(conn:peer()).host!, "svc:wiki")
        assert(nowhere ~= nil and nowhere ~= false and next(nowhere.caps) == nil)
        assert(conn:write("wiki at " .. here.host!))
      end)
      local conn <close> = assert(alice:dial(target, 80, { timeout_ns = WAIT }))
      local got = conn:read()
      local at = if target == "wiki" then "100.100.1.1" else target end
      assert(got == "wiki at " .. at, tostring(got))
      assert(served:join(WAIT))
    end
    local twice, why0 = host:listen_service("svc:wiki", 80)
    assert(twice == nil and why0.message:find("already hosted", 1, true) ~= nil, tostring(why0))
    -- Control moves the service to new addresses: an accept that waits
    -- goes on there.
    local moved = Poll.spawn(function()
      local conn <close> = assert(listener:accept(WAIT))
      assert(conn:write("moved to " .. assert(conn.listener).host!))
    end)
    local entry = world.known[1]!
    entry.vips = { ["svc:wiki"] = { "100.100.9.9", "fd7a:115c:a1e0:ab12::9:9" } }
    changed(world)
    eventually(function(): boolean return alice:lookup("wiki") == "100.100.9.9" end, "the moved address")
    local again <close> = assert(alice:dial("wiki", 80, { timeout_ns = WAIT }))
    local said = again:read()
    assert(said == "moved to 100.100.9.9", tostring(said))
    assert(moved:join(WAIT))
    -- The node's own addresses at the port are not the service's.
    local own, why = alice:dial("wiki-1", 80, { timeout_ns = Clock.ms(300) })
    assert(own == nil and why.message:find("refused", 1, true) ~= nil, tostring(why))
    -- A second port joins the first in one range; closing both withdraws the service.
    local second = assert(host:listen_service("svc:wiki", 81))
    local two = '[{"Name":"svc:wiki","Ports":["tcp:80-81"],"Active":true}]'
    eventually(function(): boolean
      return world.vip_answers[#world.vip_answers]!:find(two, 1, true) ~= nil
    end,
      "the second port")
    assert(second:close())
    assert(listener:close())
    eventually(function(): boolean
      return world.vip_answers[#world.vip_answers] == '{"ServicesHash":""}'
    end,
      "the service withdrawn")
    -- Only a tagged node hosts a service.
    local refused, why2 = alice:listen_service("svc:wiki", 80)
    assert(refused == nil and why2.message:find("tagged", 1, true) ~= nil, tostring(why2))
    assert(next(world.known[2]!.vips) == nil)
    alice:close()
    host:close()
  end)
end

--- Two services of a node trade their addresses in one map, and one
--- then takes an address the other still holds: each accept that waits
--- goes on waiting, and takes a connection once its address is free.
local function test_a_service_refused_its_address_is_tried_again()
  local world = new_world()
  local lines: mut {string} = {}
  Poll.run(function()
    local host = assert(Tailnet.start(options(world, "host", 2, { tags = { "tag:x" },
      log = function(line: string) lines[#lines + 1] = line end }), WAIT))
    local one <close> = assert(host:listen_service("svc:one", 80))
    local two = assert(host:listen_service("svc:two", 80))
    local alice = assert(Tailnet.start(options(world, "alice", 1), WAIT))
    local entry = world.known[1]!
    local function vips(first: string, second: string)
      entry.vips = { ["svc:one"] = { first }, ["svc:two"] = { second } }
      changed(world)
      eventually(function(): boolean
        return alice:lookup("one") == first and alice:lookup("two") == second
      end,
        "the addresses in alice's map")
    end
    local function serves(listener: Tailnet.Listener, name: string): Poll.Task
      return Poll.spawn(function()
        local conn <close> = assert(listener:accept(WAIT))
        assert(conn:write(name))
      end)
    end
    local function reaches(address: string): string
      local conn <close> = assert(alice:dial(address, 80, { timeout_ns = WAIT }))
      local said = conn:read()
      return tostring(said)
    end
    eventually(function(): boolean
      return entry.vips["svc:one"] ~= nil and entry.vips["svc:two"] ~= nil
    end, "both services approved")
    vips("100.100.7.1", "100.100.7.2")
    local at_one, at_two = serves(one, "one"), serves(two, "two")
    vips("100.100.7.2", "100.100.7.1")
    assert(reaches("100.100.7.2") == "one" and reaches("100.100.7.1") == "two")
    assert(at_one:join(WAIT))
    assert(at_two:join(WAIT))
    -- Both at one address: the one that has it keeps it.
    local waits = serves(one, "one")
    vips("100.100.7.1", "100.100.7.1")
    eventually(function(): boolean
      for _, line in ipairs(lines) do
        if line:find("svc:one at port 80: netstack: TCP port 80 is taken", 1, true) ~= nil then
          return true
        end
      end
      return false
    end, "the refusal in the log")
    assert(two:close())
    assert(reaches("100.100.7.1") == "one")
    assert(waits:join(WAIT))
    alice:close()
    host:close()
  end)
end

--- A service opened on a tagged node that is up, where `before` runs
--- first, reaches control.
local function a_service_reaches_control(before: function(World))
  local world = new_world()
  Poll.run(function()
    local host = assert(Tailnet.start(options(world, "wiki-1", 2, { tags = { "tag:wiki" } }), WAIT))
    eventually(function(): boolean return world.updates > 0 and #world.known[1]!.endpoints > 0 end, "the first report")
    before(world)
    local _listener <close> = assert(host:listen_service("svc:wiki", 80))
    eventually(function(): boolean return #world.vip_answers > 0 end, "control asked for the services")
    host:close()
  end)
end

--- A report control fails to take is sent again.
local function test_a_failed_report_is_sent_again()
  local _time <close> = HeldClock.hold()
  a_service_reaches_control(function(world: World) world.failed_updates = 1 end)
end

--- What changes while the node has no connection to control is told to
--- it once the node has connected again.
local function test_a_change_while_disconnected_reaches_control()
  local _time <close> = HeldClock.hold()
  a_service_reaches_control(function(world: World)
    for _, p in ipairs(world.pollers) do
      p.closed = true
      p.notifier:notify_all()
    end
    -- The node drops its client, and waits before it connects again.
    local _, _ = Clock.sleep(Clock.ms(200))
    assert(#world.registers == 1, "the node is still disconnected")
  end)
end

--- A service's listener made before an untagged node is up fails its
--- accept once the map says the node is not tagged.
local function test_an_untagged_node_hosts_no_service()
  local world = new_world()
  local plain = Tailnet.new(options(world, "plain", 1))
  local listener = assert(plain:listen_service("svc:wiki", 80))
  Poll.run(function()
    assert(plain:up(WAIT))
    local conn, why = listener:accept(WAIT)
    assert(conn == nil and why.message:find("only a tagged node", 1, true) ~= nil, tostring(why))
    -- Nor does it tell control it hosts the service.
    local entry = world.known[1]!
    assert(entry.services_hash == "" and #world.vip_answers == 0, entry.services_hash)
    local health = table.concat(assert(plain:status()).health, "; ")
    assert(health:find("svc:wiki: only a tagged node", 1, true) ~= nil, health)
    plain:close()
  end)
end

--- A name of one label resolves under the node's own MagicDNS suffix
--- alone: a node shared in from another tailnet, listed first, with the
--- same first label does not shadow the node's own.
local function test_a_short_name_resolves_under_the_own_suffix_alone()
  local world = new_world()
  world.names["db-shared"] = "db.other.example."
  Poll.run(function()
    local a = assert(Tailnet.start(options(world, "a", 1), WAIT))
    local shared = assert(Tailnet.start(options(world, "db-shared", 1), WAIT))
    local db = assert(Tailnet.start(options(world, "db", 1), WAIT))
    eventually(function(): boolean return a:lookup("db.example.ts.net") ~= nil end, "db in a's map")
    assert(a:lookup("db") == "100.64.0.3", tostring(a:lookup("db")))
    assert(a:lookup("DB.") == "100.64.0.3")
    assert(a:lookup("db.other.example") == "100.64.0.2")
    assert(a:lookup("other") == nil and a:lookup("ghost") == nil and a:lookup("") == nil)
    a:close()
    shared:close()
    db:close()
  end)
end

--- `up` bounds the login by its timeout: control that never answers
--- the register fails `up` in time, and the node may be brought up
--- again. The map poll's own logins are bounded too.
local function test_up_bounds_the_login()
  local _time <close> = HeldClock.hold()
  local world = new_world()
  world.hang = true
  Poll.run(function()
    local a = Tailnet.new(options(world, "a", 1))
    local started = Clock.monotonic_ns()
    local ok, why = a:up(Clock.ms(200))
    assert(ok == nil and why.kind == "timeout", tostring(why))
    assert(Clock.monotonic_ns() - started < Clock.seconds(5))
    world.hang = false
    assert(a:up(WAIT))
    -- The poll ends; the node logs in again, with a limit.
    local before = #world.limits
    for _, p in ipairs(world.pollers) do
      p.closed = true
      p.notifier:notify_all()
    end
    eventually(function(): boolean return #world.limits > before end, "a login again")
    for i, limited in ipairs(world.limits) do
      assert(limited, "register " .. tostring(i) .. " had no limit")
    end
    a:close()
  end)
end

--- A register control rate-limits is asked again once the wait it
--- asked for is out, on the same connection, as Go's client does; a
--- wait past the login's limit fails `up` at once.
local function test_a_rate_limited_register_is_asked_again_after_its_wait()
  local world = new_world()
  world.rate_limited, world.rate_wait_ns = 2, Clock.ms(100)
  Poll.run(function()
    local a = Tailnet.new(options(world, "a", 1))
    local started = Clock.monotonic_ns()
    assert(a:up(WAIT))
    assert(Clock.monotonic_ns() - started >= Clock.ms(200))
    assert(world.rate_limited == 0 and #world.registers == 1, tostring(#world.registers))
    a:close()
    world.rate_limited, world.rate_wait_ns = 1, Clock.seconds(3600)
    local b = Tailnet.new(options(world, "b", 2))
    started = Clock.monotonic_ns()
    local ok, why = b:up(WAIT)
    assert(ok == nil and why.code == 429, tostring(why))
    assert(Clock.monotonic_ns() - started < Clock.seconds(5))
    b:close()
  end)
end

--- A login of the map poll that control rate-limits for longer than
--- the login's own limit waits the whole wait before it asks again,
--- not its backoff.
local function test_a_poll_login_waits_out_a_long_rate_limit()
  local _time <close> = HeldClock.hold()
  local world = new_world()
  Poll.run(function()
    local a = assert(Tailnet.start(options(world, "a", 1), WAIT))
    world.rate_limited, world.rate_wait_ns = 100, Clock.seconds(3600)
    for _, p in ipairs(world.pollers) do
      p.closed = true
      p.notifier:notify_all()
    end
    eventually(function(): boolean return world.rate_limited_asks >= 1 end, "a rate-limited login")
    -- The backoff alone would have asked again after 1 second.
    local _, _ = Clock.sleep(Clock.seconds(2))
    assert(world.rate_limited_asks == 1, tostring(world.rate_limited_asks))
    local started = Clock.monotonic_ns()
    a:close()
    assert(Clock.monotonic_ns() - started < Clock.seconds(1))
  end)
end

--- Closing a node ends `up`'s wait on a rate-limited register, which
--- runs in the caller's task, not the node's: `up` fails as cancelled.
local function test_closing_ends_ups_rate_limit_wait()
  local world = new_world()
  world.rate_limited, world.rate_wait_ns = 1, Clock.seconds(30)
  Poll.run(function()
    local a = Tailnet.new(options(world, "a", 1))
    local done: mut {Failure} = {}
    local task = Poll.spawn(function()
      local _, why = a:up(Clock.seconds(60))
      done[1] = why or Failure.new("up succeeded")
    end)
    eventually(function(): boolean return world.rate_limited_asks == 1 end, "a rate-limited register")
    local started = Clock.monotonic_ns()
    a:close()
    eventually(function(): boolean return done[1] ~= nil end, "up to return")
    assert(Clock.monotonic_ns() - started < Clock.seconds(5))
    assert(done[1]!.kind == "cancelled", tostring(done[1]))
    assert(task:join(WAIT))
  end)
end

--- A node control registers but sends no map in time fails `up`, and
--- is closed, not left half up.
local function test_up_that_times_out_waiting_for_the_map_closes_the_node()
  local world = new_world()
  world.silent = true
  Poll.run(function()
    local a = Tailnet.new(options(world, "a", 1))
    local ok, why = a:up(Clock.ms(200))
    assert(ok == nil and why.kind == "timeout", tostring(why))
    local again, why2 = a:up(Clock.ms(200))
    assert(again == nil and why2.message:find("closed", 1, true) ~= nil, tostring(why2))
  end)
end

--- A store that fails to keep the registered node key while `stopping`.
local class StoppingStore is Store.State
  kept: Store.State
  mut stopping: boolean

  function read(self, name: string): (string | false) | (nil, Failure)
    return self.kept:read(name)
  end

  function write(self, name: string, value: string): (true) | (nil, Failure)
    if self.stopping and name == "node" then return nil, Failure.new("the power went") end
    return self.kept:write(name, value)
  end
end

--- A node that stops once control registered it, before it kept that,
--- is the same node when it starts again: so is one whose key was being
--- replaced.
local function test_a_node_stopped_as_it_registers_is_the_same_node()
  local world = new_world()
  local state: StoppingStore = { kept = Store.memory(), stopping = true }
  local function starts(): string?
    local key: string? = nil
    Poll.run(function()
      local a = Tailnet.start(options(world, "a", 1, { state = state }), WAIT)
      if a ~= nil then
        key = assert(a:netmap()).node_key
        a:close()
      end
    end)
    return key
  end
  assert(starts() == nil)
  assert(#world.known == 1)
  local first = world.known[1]!.key
  state.stopping = false
  assert(starts() == first and #world.known == 1, tostring(#world.known))
  -- Control expires the key, and the node stops as it registers the next.
  world.expired[first] = true
  state.stopping = true
  assert(starts() == nil)
  local second = world.known[1]!.key
  assert(second ~= first)
  state.stopping = false
  assert(starts() == second and #world.known == 1, tostring(#world.known))
  -- Control expires that one too, and a person takes the expiry back before the next is registered.
  world.expired[second] = true
  world.refuse_renewals = 1
  assert(starts() == nil)
  world.expired[second] = nil
  assert(starts() == second and #world.known == 1, tostring(#world.known))
  -- The node stops as it registers a third key, and that one expires too before it starts again.
  world.expired[second] = true
  state.stopping = true
  assert(starts() == nil)
  local third = world.known[1]!.key
  assert(third ~= second)
  world.expired[third] = true
  state.stopping = false
  local fourth = starts()
  assert(fourth ~= nil and fourth ~= third and fourth == world.known[1]!.key and #world.known == 1, tostring(fourth))
end

--- A node key registered with one control server is not used with
--- another: the node registers anew there, with a new key.
local function test_a_stored_node_key_is_for_its_control_server_alone(tmp: string)
  local world = new_world()
  local dir = tmp .. "/state"
  local first = ""
  Poll.run(function()
    local a = assert(Tailnet.start(options(world, "a", 1, { state = dir }), WAIT))
    first = assert(a:netmap()).node_key
    a:close()
  end)
  Poll.run(function()
    local elsewhere = options(world, "a", 1, { state = dir, control_url = "https://other.test" })
    local a = assert(Tailnet.start(elsewhere, WAIT))
    assert(assert(a:netmap()).node_key ~= first)
    a:close()
  end)
  assert(table.concat(world.registers, ",") == "auth,auth", table.concat(world.registers, ","))
end

--- A peer whose key the map says has expired is left out of WireGuard
--- and of the socket: nothing reaches it.
local function test_an_expired_peer_is_left_out()
  local _time <close> = HeldClock.hold()
  local world = new_world()
  Poll.run(function()
    local a = assert(Tailnet.start(options(world, "a", 1), WAIT))
    local b = assert(Tailnet.start(options(world, "b", 2), WAIT))
    local sock = assert(world.socks[assert(a:netmap()).node_key])
    eventually(function(): boolean return #sock.peers == 1 end, "b among a's peers")
    world.known[2]!.expired = true
    changed(world)
    eventually(function(): boolean return #sock.peers == 0 end, "b out of a's peers")
    local _listener <close> = assert(b:listen(7))
    local gone, why = a:dial("100.64.0.2", 7, { timeout_ns = Clock.ms(300) })
    assert(gone == nil and why.kind == "timeout", tostring(why))
    a:close()
    b:close()
  end)
end

--- A peer whose KeyExpiry passes on control's clock is left out as one
--- control flags is, though no map flags it: at the map, where it has
--- passed by then, or between maps, once it does. `skew_ns` is how far
--- control's clock is ahead of the node's, and `left_ns` how long the
--- key has left on control's.
local function a_lapsed_peer_is_left_out(skew_ns: integer, left_ns: integer)
  local world = new_world()
  Poll.run(function()
    local a = assert(Tailnet.start(options(world, "a", 1), WAIT))
    local b = assert(Tailnet.start(options(world, "b", 2), WAIT))
    local sock = assert(world.socks[assert(a:netmap()).node_key])
    eventually(function(): boolean return #sock.peers == 1 end, "b among a's peers")
    local listener <close> = assert(b:listen(7))
    do
      local conn <close> = assert(a:dial("100.64.0.2", 7, { timeout_ns = WAIT }))
      local _ = conn
    end
    world.control_skew_ns = skew_ns
    local known = world.known[2]!
    local expiry = Clock.now_ns() + skew_ns + left_ns
    known.key_expiry = Time.format_rfc3339(expiry)
    world.own_expiry_hidden = true
    changed(world)
    eventually(function(): boolean return assert(a:netmap()).peers[1]!.key_expiry ~= "" end, "the expiry in a's map")
    if left_ns > 0 then
      assert(#sock.peers == 1 or Clock.now_ns() + skew_ns >= expiry, "left out before its time")
    end
    eventually(function(): boolean return #sock.peers == 0 end, "b out of a's peers")
    assert(Clock.now_ns() + skew_ns >= expiry)
    assert(not assert(a:netmap()).peers[1]!.expired)
    local gone, why = a:dial("100.64.0.2", 7, { timeout_ns = Clock.ms(300) })
    assert(gone == nil and why.kind == "timeout", tostring(why))
    -- An extended key is a peer again.
    known.key_expiry = Time.format_rfc3339(Clock.now_ns() + skew_ns + Clock.hours(1))
    changed(world)
    eventually(function(): boolean return #sock.peers == 1 end, "b among a's peers again")
    local conn <close> = assert(a:dial("100.64.0.2", 7, { timeout_ns = WAIT }))
    local _, _ = conn, listener
    a:close()
    b:close()
  end)
end

local function test_a_peer_whose_key_expiry_passed_is_left_out()
  local _time <close> = HeldClock.hold()
  a_lapsed_peer_is_left_out(0, -Clock.hours(1))
end

--- On the host's clock, by which the node always wakes a little past the
--- expiry; a held clock stops exactly at it.
local function test_a_peer_whose_key_expires_between_maps_is_left_out()
  a_lapsed_peer_is_left_out(0, Clock.seconds(1))
end

--- The peer's key has time left on the node's clock, none on control's.
local function test_a_peers_key_expiry_is_read_on_controls_clock()
  local _time <close> = HeldClock.hold()
  a_lapsed_peer_is_left_out(Clock.hours(1), Clock.seconds(1))
end

--- A wall clock that moves leaves the skew of control's unknown: the
--- node polls anew for it, and drops no peer by the old one.
local function test_a_moved_clock_expires_no_peer()
  local _time <close> = HeldClock.hold()
  local world = new_world()
  world.control_skew_ns = 0
  world.own_expiry_hidden = true
  Poll.run(function()
    local a = assert(Tailnet.start(options(world, "a", 1), WAIT))
    local b = assert(Tailnet.start(options(world, "b", 2), WAIT))
    local sock = assert(world.socks[assert(a:netmap()).node_key])
    world.known[2]!.key_expiry = Time.format_rfc3339(Clock.now_ns() + Clock.seconds(1800))
    changed(world)
    eventually(function(): boolean return a.peer_expiry ~= nil end, "b's expiry in a's map")
    -- As if this clock had just been set an hour on.
    a.skew_ns = Clock.hours(1)
    a.wall_ahead_ns = a.wall_ahead_ns - Clock.hours(1)
    a.peer_expiry = Clock.now_ns()
    local pollers = #world.pollers
    a:expire_peers()
    assert(#sock.peers == 1, "b stays a's peer")
    eventually(function(): boolean
      return #world.pollers > pollers and math.abs(a.skew_ns) < Clock.seconds(60)
    end,
      "a's new poll gives the skew")
    a:expire_peers()
    assert(#sock.peers == 1, "b stays a's peer on control's clock")
    a:close()
    b:close()
  end)
end

--- Under load, WireGuard answers a handshake with a cookie reply, which
--- names no peer, only where the handshake came from: the socket takes
--- it there, and the handshake that follows, with the cookie, completes.
local function test_a_cookie_reply_reaches_the_peer_under_load()
  local _time <close> = HeldClock.hold()
  local world = new_world()
  Poll.run(function()
    local a = assert(Tailnet.start(options(world, "a", 1), WAIT))
    local b = assert(Tailnet.start(options(world, "b", 2, { under_load = 1 }), WAIT))
    eventually(function(): boolean return a:lookup("b") ~= nil end, "b in a's map")
    local listener <close> = assert(b:listen(7))
    local served = Poll.spawn(function()
      local conn <close> = assert(listener:accept(Clock.seconds(20)))
      assert(conn:write("through"))
    end)
    -- The first handshake is answered by a cookie; WireGuard tries again
    -- in five seconds, with it.
    local conn <close> = assert(a:dial("b", 7, { timeout_ns = Clock.seconds(20) }))
    assert(conn:read() == "through")
    assert(served:join(WAIT))
    assert(world.unnamed >= 1, tostring(world.unnamed))
    a:close()
    b:close()
  end)
end

--- Starts two nodes on the real magicsock and checks them, with control
--- taking `home_delay_ns` to put a reported home in the maps (see
--- [`World.home_delay_ns`]), and leaving it out of a node's own map
--- where `own_home_hidden`; restarting b where `restart`. Then runs
--- `body`, where given, with the two nodes once a's datagrams to b
--- take their direct path.
local function two_nodes_over_the_real_magicsock(home_delay_ns: integer, own_home_hidden?: boolean,
                                                 restart?: boolean, body?: function(a: Tailnet.Node, b: Tailnet.Node))
  local world = new_world()
  local socks: mut {string: Magicsock.Socket} = {}
  local function sock(o: Tailnet.SockOptions): (Tailnet.Sock) | (nil, Failure)
    local made, why = Magicsock.new({
      node = o.node, disco = o.disco, receive = o.receive, on_endpoints = o.on_endpoints,
      on_home_derp = o.on_home_derp, on_derp_up = o.on_derp_up, host = "127.0.0.1", derp_http = true,
    })
    if made == nil then return nil, why end
    socks[o.node.public.bytes] = made
    return made
  end
  Poll.run(function()
    local background: mut {Poll.Task} = {}
    local function bg(fn: function())
      local task = Poll.spawn(fn)
      background[#background + 1] = task
    end
    local server = derp_fixture.start_derp(bg)
    world.derp_json = assert(Json.encode({
      Regions = { ["1"] = derp_fixture.region(1, server.port, derp_fixture.start_stun(bg), "one") },
    }))
    -- Control puts a reported home in the maps `home_delay_ns` later: a
    -- peer that dials before its map names b's home has nowhere to send.
    world.homes_reported = true
    world.home_delay_ns = home_delay_ns
    world.own_home_hidden = own_home_hidden == true
    local started = Clock.monotonic_ns()
    local b_state = Store.memory()
    local a = assert(Tailnet.start(options(world, "a", 1, { sock = sock }), WAIT))
    local b = assert(Tailnet.start(options(world, "b", 2, { sock = sock, state = b_state }), WAIT))
    -- Up waits for DERP and for control to take the home, not its 5 s cap.
    local starting = Clock.monotonic_ns() - started
    assert(starting < 2 * home_delay_ns + Clock.seconds(3), tostring(starting // 1000000) .. " ms to start both")
    assert(assert(b:netmap()).self.home_derp == (if own_home_hidden == true then 0 else 1 end))
    eventually(function(): boolean return a:lookup("b") ~= nil end, "b in a's map")
    -- Echoes each line at port 7 of `node`.
    local function echo(node: Tailnet.Node)
      local listener = assert(node:listen(7))
      bg(function()
        local l <close> = listener
        while true do
          local conn = l:accept()
          if conn == nil then return end
          bg(function()
            local c <close> = conn
            while true do
              local line = c:read()
              if line == nil or line == false then return end
              if not c:write("echo " .. line) then return end
            end
          end)
        end
      end)
    end
    echo(b)
    -- Up means reachable: a dial at once needs no WireGuard handshake
    -- retry (5 s).
    local dialed = Clock.monotonic_ns()
    local conn <close> = assert(a:dial("b", 7, { timeout_ns = WAIT }))
    assert(conn:write("hi"))
    assert(conn:read() == "echo hi")
    local took = Clock.monotonic_ns() - dialed
    assert(took < Clock.seconds(3), tostring(took // 1000000) .. " ms to the first echo")
    local a_sock = assert(socks[assert(a:netmap()).node_key])
    local b_key = assert(b:netmap()).node_key
    -- Traffic keeps disco pinging until a pong makes the loopback path the one.
    eventually(function(): boolean
      assert(conn:write("again"))
      assert(conn:read() == "echo again")
      return a_sock:path(b_key) ~= nil
    end, "a direct path from a to b")
    assert(a_sock:path(b_key)!:find("^127%.0%.0%.1:") ~= nil)
    assert(server.relayed >= 1, "the first datagrams went over DERP")
    -- The status names b's region and the direct path a takes to it.
    local status = assert(a:status())
    assert(status.backend_state == "Running" and #status.health == 0, table.concat(status.health, "; "))
    local listed = status.peers[1]!
    assert(#status.peers == 1 and listed.host_name == "b" and listed.relay == "one", listed.relay)
    assert(listed.direct == a_sock:path(b_key) and listed.active and listed.last_handshake ~= nil)
    assert(assert(status.self).relay == "one" and assert(status.self).online)
    -- A ping of b, by name or address, answers; a direct pong says where from.
    eventually(function(): boolean
      local asked = Clock.monotonic_ns()
      local pong = assert(a:ping("b", "disco", Clock.ms(500)))
      -- A held clock may stand still while the pong comes.
      assert(pong.latency_ns > 0 or Clock.monotonic_ns() == asked)
      return pong.endpoint ~= nil and pong.endpoint!:find("^127%.0%.0%.1:") ~= nil
    end, "a direct pong")
    assert(a:ping(b:addresses()[1]!))
    local nobody, why = a:ping("100.64.0.99", "disco", Clock.ms(100))
    assert(nobody == nil)
    assert(why.message:find("unknown peer", 1, true) ~= nil, why.message)
    if restart == true then
      -- b restarts with its state: a, whose WireGuard session is b's
      -- old one, reaches it again as soon as b is up.
      local a_device = assert(a.device)
      assert(assert(a_device:peer(b_key)).established, "a holds a session with b")
      local restarted = Clock.monotonic_ns()
      b:close()
      b = assert(Tailnet.start(options(world, "b", 2, { sock = sock, state = b_state }), WAIT))
      local up_ns = Clock.monotonic_ns() - restarted
      echo(b)
      local answered = false
      while not answered do
        assert(Clock.monotonic_ns() - restarted < Clock.seconds(25), "b never answered after its restart")
        local again = a:dial("b", 7, { timeout_ns = Clock.ms(500) })
        if again ~= nil then
          local c <close> = again
          assert(c:write("back"))
          answered = c:read() == "echo back"
        else
          local _, _ = Clock.sleep(Clock.ms(10))
        end
      end
      local outage = Clock.monotonic_ns() - restarted
      -- WireGuard alone would wait 15 s; 5 s leaves room for a slow runner.
      assert(outage < up_ns + Clock.seconds(5), tostring(outage // 1000000) .. " ms to the first answer")
    end
    if body ~= nil then body(a, b) end
    a:close()
    b:close()
    for _, task in ipairs(background) do
      task:cancel()
    end
  end)
end

--- Two nodes on the real magicsock, bound on loopback, with a DERP and
--- a STUN server here: their first datagrams go over DERP, a connection
--- between them works at once after both are up, and disco then finds
--- the direct path, the endpoints each told control.
local function test_two_nodes_over_the_real_magicsock()
  two_nodes_over_the_real_magicsock(0)
end

--- As above, with control slow to put each reported home in the maps:
--- up waits for control to take the home.
local function test_two_nodes_with_control_slow_to_name_homes()
  local _time <close> = HeldClock.hold()
  two_nodes_over_the_real_magicsock(Clock.seconds(1))
end

--- As above, with control slow to take each reported home and never
--- naming it in a node's own map: up waits for control to take its
--- report, not for its own map.
local function test_two_nodes_when_control_hides_their_own_homes()
  local _time <close> = HeldClock.hold()
  two_nodes_over_the_real_magicsock(Clock.seconds(1), true)
end

--- A node that restarts with its state is reached again at once by a
--- peer that held a WireGuard session with it before: the peer takes
--- the new disco key in its map as a restart, and handshakes anew.
local function test_a_restarted_node_is_reached_again_at_once()
  local _time <close> = HeldClock.hold()
  two_nodes_over_the_real_magicsock(0, false, true)
end

--- A node that restarts and handshakes with a peer before the peer's
--- map says it restarted keeps that session once the map comes: the
--- peer goes on under it, with no wait and no other handshake.
local function test_a_session_made_before_the_restart_is_known_is_kept()
  local _time <close> = HeldClock.hold()
  local world = new_world()
  Poll.run(function()
    local state = Store.memory()
    local a = assert(Tailnet.start(options(world, "a", 1, { state = state }), WAIT))
    local b = assert(Tailnet.start(options(world, "b", 2), WAIT))
    local listener <close> = assert(b:listen(7))
    local echo = Poll.spawn(function()
      while true do
        local conn = listener:accept()
        if conn == nil then return end
        local _ = Poll.spawn(function()
          local c <close> = conn
          while true do
            local line = c:read()
            if line == nil or line == false then return end
            if not c:write("echo " .. line) then return end
          end
        end)
      end
    end)
    local function ask(conn: Net.Conn)
      conn:set_timeout(Clock.seconds(5))
      assert(conn:write("hi"))
      assert(conn:read() == "echo hi")
    end
    eventually(function(): boolean return a:lookup("b") ~= nil end, "b in a's map")
    do
      local conn <close> = assert(a:dial("b", 7, { timeout_ns = WAIT }))
      ask(conn)
    end
    local a_key, b_key = assert(a:netmap()).node_key, assert(b:netmap()).node_key
    world.withheld[b_key] = true
    a:close()
    a = assert(Tailnet.start(options(world, "a", 1, { state = state }), WAIT))
    assert(assert(a:netmap()).node_key == a_key)
    eventually(function(): boolean return a:lookup("b") ~= nil end, "b in a's new map")
    local conn <close> = assert(a:dial("b", 7, { timeout_ns = WAIT }))
    ask(conn)
    local handshakes = #world.initiations
    local before = b.discos[a_key]
    world.withheld[b_key] = nil
    changed(world)
    eventually(function(): boolean return b.discos[a_key] ~= before end, "a's new disco key in b's map")
    ask(conn)
    assert(assert(assert(b.device):peer(a_key)).established)
    assert(#world.initiations == handshakes, "the session is kept")
    a:close()
    b:close()
    echo:cancel()
  end)
end

local BLOCK <const> = string.rep("x", 64 * 1024)

--- Times `b.n` sends of 1 MiB from node a to node b over their direct
--- path on loopback UDP (WireGuard, both stacks and magicsock, in one
--- process), each done when b has read it all and said so. 4 MiB go
--- before the clock starts, so the window is past slow start.
local function bench_bulk_1_mib_between_two_nodes(b: Bench.B)
  local size = 1024 * 1024
  b.bytes = size
  two_nodes_over_the_real_magicsock(0, false, false, function(a: Tailnet.Node, node_b: Tailnet.Node)
    local listener <close> = assert(node_b:listen(9))
    local server = Poll.spawn(function()
      local conn <close> = assert(listener:accept(WAIT))
      local got = 0
      while true do
        local chunk = conn:read()!
        if chunk == false then break end
        if chunk is string then got = got + #chunk end
        while got >= size do
          got = got - size
          conn:write("k")!
        end
      end
    end)
    local conn <close> = assert(a:dial("b", 9, { timeout_ns = WAIT }))
    local function send()
      local sent = 0
      while sent < size do
        conn:write(BLOCK)!
        sent = sent + #BLOCK
      end
      assert(conn:read()! == "k", "the reader acknowledged each send")
    end
    for _ = 1, 4 do
      send()
    end
    b.reset()
    for _ = 1, b.n do
      send()
    end
    conn:close()!
    assert(server:join(WAIT))
  end)
end

--- One 64-byte message from node a and the same bytes back from node b,
--- on an open connection over their direct path.
local function bench_round_trip_64_bytes_between_two_nodes(b: Bench.B)
  two_nodes_over_the_real_magicsock(0, false, false, function(a: Tailnet.Node, node_b: Tailnet.Node)
    local listener <close> = assert(node_b:listen(8))
    local server = Poll.spawn(function()
      local conn <close> = assert(listener:accept(WAIT))
      while true do
        local chunk = conn:read()!
        if chunk == false then break end
        if chunk is string then conn:write(chunk)! end
      end
    end)
    local conn <close> = assert(a:dial("b", 8, { timeout_ns = WAIT }))
    local message = string.rep("m", 64)
    b.reset()
    for _ = 1, b.n do
      conn:write(message)!
      local got = ""
      while #got < #message do
        local chunk = conn:read()!
        assert(chunk is string, "the echo came back before the close")
        got = got .. chunk
      end
      assert(got == message, "the echo is the message")
    end
    conn:close()!
    assert(server:join(WAIT))
  end)
end

--- The size of each handshake initiation two nodes send for a first
--- connection: `b`'s capability version is `cap` (its own and in the
--- maps), and where `no_hybrid` each node's CapMap turns hybrid
--- handshakes off, as control's tailnet-wide switch does.
local function initiations(cap: integer, no_hybrid: boolean): {integer}
  local world = new_world()
  world.caps["b"] = cap
  world.no_hybrid["a"], world.no_hybrid["b"] = no_hybrid, no_hybrid
  Poll.run(function()
    local a = assert(Tailnet.start(options(world, "a", 1), WAIT))
    local b = assert(Tailnet.start(options(world, "b", 2), WAIT))
    eventually(function(): boolean return a:lookup("b") ~= nil end, "b in a's map")
    local listener <close> = assert(b:listen(7))
    local served = Poll.spawn(function()
      local conn <close> = assert(listener:accept(WAIT))
      assert(conn:write("through"))
    end)
    local conn <close> = assert(a:dial("b", 7, { timeout_ns = WAIT }))
    assert(conn:read() == "through")
    assert(served:join(WAIT))
    local hybrid = cap >= 152 and not no_hybrid
    assert(assert(assert(a.device):peer(assert(b:netmap()).node_key)).hybrid == hybrid)
    assert(assert(assert(b.device):peer(assert(a:netmap()).node_key)).hybrid == hybrid)
    a:close()
    b:close()
  end)
  assert(#world.initiations >= 1)
  return world.initiations
end

--- Peers at capability version 152 or past handshake with ML-KEM-768,
--- as Tailscale's do: control tells each the other's version.
local function test_peers_at_152_handshake_hybrid()
  for _, size in ipairs(initiations(152, false)) do
    assert(size == HYBRID_INITIATION_SIZE, tostring(size))
  end
end

--- A peer short of 152, or one control turns hybrid handshakes off
--- for, gets the classical handshake.
local function test_a_peer_short_of_152_or_turned_off_handshakes_classically()
  for _, sizes in ipairs({ initiations(151, false), initiations(152, true) }) do
    for _, size in ipairs(sizes) do
      assert(size == INITIATION_SIZE, tostring(size))
    end
  end
end

--- How control tells a running node its key expired.
local enum Expiry
  --- The map's `Expired` flag on the node itself.
  "flag"
  --- The map's KeyExpiry, a moment that then passes.
  "time"
  --- The flag, and the first register of the new key refused.
  "refused"
  --- The KeyExpiry passes on the node's clock 2 s before control expires
  --- the key, as with a node clock ahead of control's.
  "early"
  --- The KeyExpiry passes on the node's clock, but the map's ControlTime
  --- puts control's an hour behind, so the poll goes on; then the flag.
  "behind"
  --- The map's ControlTime puts control's clock an hour ahead, so a
  --- KeyExpiry half an hour off on the node's clock has passed.
  "ahead"
end

--- A node key control expires while the node runs is renewed: the node
--- registers a new key naming the old, its device and socket take it,
--- and a peer reaches it again at the same addresses, through the same
--- listener.
local function renewed_while_running(how: Expiry, registers: string)
  -- `registers` is a pattern of what each register was asked.
  local world = new_world()
  Poll.run(function()
    local a = assert(Tailnet.start(options(world, "a", 1), WAIT))
    local c = assert(Tailnet.start(options(world, "c", 2), WAIT))
    local listener <close> = assert(c:listen(7))
    local echo = Poll.spawn(function()
      while true do
        local conn = listener:accept()
        if conn == nil then return end
        local line = conn:read()
        if line is string then local _, _ = conn:write("echo " .. line) end
        local _, _ = conn:close()
      end
    end)
    local function reached(): boolean
      local conn = a:dial("c", 7, { timeout_ns = Clock.seconds(2) })
      if conn == nil then return false end
      local _, _ = conn:write("hi")
      local got = conn:read()
      local _, _ = conn:close()
      return got == "echo hi"
    end
    eventually(function(): boolean return a:lookup("c") ~= nil end, "c in a's map")
    eventually(reached, "a reaches c")
    local old_key = assert(c:netmap()).node_key
    local addresses = table.concat(c:addresses(), " ")
    world.expired[old_key] = true
    local known = assert(known_by_key(world, old_key))
    if how == "time" or how == "early" or how == "behind" then
      known.key_expiry = Time.format_rfc3339(Clock.now_ns() + Clock.ms(300))
    else
      known.expired = true
    end
    if how == "refused" then world.refuse_renewals = 1 end
    if how == "early" then world.expired[old_key] = nil end
    if how == "behind" then world.control_skew_ns = -Clock.seconds(3600) end
    if how == "ahead" then
      world.control_skew_ns = Clock.seconds(3600)
      known.key_expiry = Time.format_rfc3339(Clock.now_ns() + Clock.seconds(1800))
    end
    changed(world)
    if how == "early" then
      local _, _ = Clock.sleep(Clock.seconds(2))
      world.expired[old_key] = true
    end
    if how == "behind" then
      local _, _ = Clock.sleep(Clock.ms(1500))
      assert(table.concat(world.registers, ",") == "auth,auth", table.concat(world.registers, ","))
      known.expired = true
      changed(world)
    end
    eventually(function(): boolean return assert(c:netmap()).node_key ~= old_key end, "c's new key")
    assert(table.concat(world.registers, ","):match("^" .. registers .. "$"), table.concat(world.registers, ","))
    assert(table.concat(c:addresses(), " ") == addresses)
    assert(world.socks[old_key] == nil, "the old socket is closed")
    local new_key = assert(c:netmap()).node_key
    eventually(function(): boolean
      for _, peer in ipairs(assert(a:netmap()).peers) do
        if peer.key == new_key then return true end
      end
      return false
    end, "a's map has c's new key")
    eventually(reached, "a reaches c again")
    a:close()
    c:close()
    echo:cancel()
  end)
end

--- The map's `Expired` flag on the node itself renews its key.
local function test_a_key_expired_while_running_is_renewed()
  local _time <close> = HeldClock.hold()
  renewed_while_running("flag", "auth,auth,expired,auth")
end

--- A node whose expired key waits on a person to sign in has no peers
--- meanwhile, and has them back once they do: nothing tells it, until
--- then, of a peer control removed.
local function test_a_node_that_waits_on_a_sign_in_has_no_peers()
  local _time <close> = HeldClock.hold()
  local world = new_world()
  Poll.run(function()
    local a = assert(Tailnet.start(options(world, "a", 1), WAIT))
    local c = assert(Tailnet.start(options(world, "c", 2), WAIT))
    local listener <close> = assert(c:listen(7))
    local _ = listener
    eventually(function(): boolean return a:lookup("c") ~= nil end, "c in a's map")
    do
      local conn <close> = assert(a:dial("c", 7, { timeout_ns = WAIT }))
      local _ = conn
    end
    local old_key = assert(c:netmap()).node_key
    local sock = assert(world.socks[old_key])
    assert(#sock.peers == 1)
    world.renewals_wait = true
    world.expired[old_key] = true
    assert(known_by_key(world, old_key)).expired = true
    -- To c alone: a would drop it for the flag.
    local text = map_of(world, old_key)
    for _, p in ipairs(world.pollers) do
      if p.key == old_key then
        p.queue[#p.queue + 1] = text
        p.notifier:notify_all()
      end
    end
    eventually(function(): boolean return assert(c:status()).backend_state == "NeedsLogin" end, "c waits on a person")
    assert(#sock.peers == 0 and next(c.configured) == nil)
    local gone, why = a:dial("100.64.0.2", 7, { timeout_ns = Clock.ms(300) })
    assert(gone == nil and why.kind == "timeout", tostring(why))
    world.renewals_wait = false
    eventually(function(): boolean
      local conn = a:dial("c", 7, { timeout_ns = Clock.seconds(2) })
      if conn == nil then return false end
      local _, _ = conn:close()
      return true
    end, "a reaches c again")
    a:close()
    c:close()
  end)
end

--- A node whose expired key control will not renew, with no sign-in to
--- wait on, has no peers either, however long it asks.
local function test_a_node_whose_renewal_is_refused_has_no_peers()
  local _time <close> = HeldClock.hold()
  local world = new_world()
  world.refuse_renewals = 1000
  Poll.run(function()
    local a = assert(Tailnet.start(options(world, "a", 1), WAIT))
    local c = assert(Tailnet.start(options(world, "c", 2), WAIT))
    eventually(function(): boolean return a:lookup("c") ~= nil end, "c in a's map")
    local old_key = assert(c:netmap()).node_key
    local sock = assert(world.socks[old_key])
    assert(#sock.peers == 1)
    world.expired[old_key] = true
    assert(known_by_key(world, old_key)).expired = true
    changed(world)
    eventually(function(): boolean return world.refuse_renewals < 1000 end, "c asks for a new key")
    assert(#sock.peers == 0 and next(c.configured) == nil)
    a:close()
    c:close()
  end)
end

--- Runs a node of `world` that keeps its keys in `store` until control
--- has its report, and returns its key.
local function run_tagged(world: World, store: Tailnet.State, hostinfo?: {string: Json.Value}): string
  local key = ""
  Poll.run(function()
    local before = world.updates
    local node = assert(Tailnet.start(options(world, "wiki-1", 1, { state = store, tags = { "tag:wiki", "tag:app" },
      hostinfo = hostinfo }), WAIT))
    eventually(function(): boolean return world.updates > before end, "control has the node's report")
    assert(assert(node:status()).backend_state == "Running")
    key = assert(node:netmap()).node_key
    node:close()
  end)
  return key
end

--- A tagged node that starts again and names no tags asks for those its
--- map says it has, also where they changed while it was stopped, so
--- control leaves its key alone.
local function test_a_node_that_names_no_tags_keeps_its_key()
  local world = new_world()
  local store = Store.memory()
  local key = run_tagged(world, store, { RequestTags = { "tag:wiki", "tag:app" } })
  local known = assert(known_by_key(world, key))
  assert(run_tagged(world, store) == key and world.expired[key] == nil, "the key is kept")
  assert(asked_tags(known.hostinfo) == "tag:app,tag:wiki", asked_tags(known.hostinfo))
  known.tags = { "tag:db" }
  assert(run_tagged(world, store) == key and world.expired[key] == nil, "the key is kept with new tags")
  assert(asked_tags(known.hostinfo) == "tag:db", asked_tags(known.hostinfo))
  assert(table.concat(world.registers, ",") == "auth,none,none", table.concat(world.registers, ","))
end

--- A running node whose tags change asks for the new ones, and a node
--- that registers anew, whose tags change with it, reports none it no
--- longer has.
local function test_a_running_node_asks_for_the_tags_it_has_now()
  local _time <close> = HeldClock.hold()
  local world = new_world()
  Poll.run(function()
    local node = assert(Tailnet.start(options(world, "wiki-1", 1, { tags = { "tag:wiki" } }), WAIT))
    local known = world.known[1]!
    known.tags = { "tag:db" }
    changed(world)
    eventually(function(): boolean return asked_tags(known.hostinfo) == "tag:db" end, "the new tag asked for")
    local old_key = known.key
    known.tags = { "tag:app" }
    known.expired = true
    world.expired[old_key] = true
    local text = map_of(world, old_key):gsub("tag:app", "tag:db")
    changed(world, text)
    eventually(function(): boolean return node.expired_why ~= "" end, "the key expires")
    -- What changes between the new login and its first map waits for the map.
    world.silent = true
    eventually(function(): boolean return known.key ~= old_key and node.client ~= nil end, "the new login")
    node:report()
    local _, _ = Clock.sleep(Clock.ms(100))
    world.silent = false
    changed(world)
    eventually(function(): boolean return asked_tags(known.hostinfo) == "tag:app" end, "the tag of the new login asked for")
    assert(world.expired[known.key] == nil, "the new key is kept")
    for _, report in ipairs(world.reports) do
      assert(report ~= known.key .. "tag:db", "a report before the new login's map")
    end
    node:close()
  end)
end

--- A report control fails is tried again with backoff, however many maps
--- come meanwhile.
local function test_maps_do_not_hasten_a_failed_report()
  local _time <close> = HeldClock.hold()
  local world = new_world()
  Poll.run(function()
    local node = assert(Tailnet.start(options(world, "a", 1), WAIT))
    eventually(function(): boolean return world.updates > 0 end, "the first report")
    world.failed_updates = 1000
    local before = world.updates
    node:report()
    for _ = 1, 40 do
      changed(world)
      local _, _ = Clock.sleep(Clock.ms(10))
    end
    local tried = world.updates - before
    assert(tried >= 1 and tried <= 3, tostring(tried))
    node:close()
  end)
end

--- A node that names other tags than it has may lose its key: its status
--- then says why, until it is logged in again.
local function test_a_key_lost_to_other_tags_is_told()
  for asked, told in pairs({ ["tag:db"] = "tag:db", [""] = "none" }) do
    local world = new_world()
    local store = Store.memory()
    local _ = run_tagged(world, store, { RequestTags = { "tag:wiki", "tag:app" } })
    world.renewals_wait = true
    Poll.run(function()
      local tags: {Json.Value} = if asked == "" then {} else { asked } end
      local node = assert(Tailnet.start(options(world, "wiki-1", 1, { state = store,
        hostinfo = { RequestTags = Json.array(tags) } }), WAIT))
      eventually(function(): boolean return assert(node:status()).backend_state == "NeedsLogin" end, "the key is lost")
      local health = table.concat(assert(node:status()).health, "; ")
      local why = "the node key expired: the node has the tags tag:app, tag:wiki and asked for " .. told
      assert(health:find(why, 1, true) ~= nil, health)
      world.renewals_wait = false
      eventually(function(): boolean return #assert(node:status()).health == 0 end, "the node is well again")
      node:close()
    end)
  end
end

--- A line of the log shows what control sent escaped, valid UTF-8 or
--- not, and leaves other text alone.
local function test_the_log_escapes_control_bytes()
  local lines: mut {string} = {}
  local opts = options(new_world(), "a", 1)
  local node = Tailnet.new({ hostname = "a", ephemeral = true, control_url = opts.control_url,
    log = function(line: string) lines[#lines + 1] = line end })
  node.log("caf\u{e9} \27[2J\u{9b}K\n")
  node.log("\155K")
  assert(lines[1] == "caf\u{e9} \\x1B[2J\\xC2\\x9BK\\x0A", lines[1])
  assert(lines[2] == "\\x9BK", lines[2])
end

--- A login URL that is not https, or that a terminal would act on, is
--- given to no one, and what the log quotes of it is escaped.
local function test_a_login_url_a_person_should_not_visit_is_refused()
  for _, url in ipairs({
      "http://control.test/a/1", "javascript:alert(1)", "https://", "https://control.test/a\27]0;x\7",
      "https://control.test/\194\155K",
  }) do
    local world = new_world()
    world.login_url = url
    Poll.run(function()
      local told = false
      local opts = options(world, "a", 1, { auth_key = "", on_login_url = function(_: string)
        told = true
      end })
      local node, why = Tailnet.start(opts, WAIT)
      assert(node == nil and why.message:find("login URL is neither https nor printable ASCII", 1, true) ~= nil, tostring(why))
      assert(why.message:find("[%c\155]") == nil, "raw control bytes")
      assert(not told)
    end)
  end
end

--- The map's KeyExpiry passing renews the key, as real control says it.
local function test_a_key_expiry_passing_renews_the_key()
  local _time <close> = HeldClock.hold()
  renewed_while_running("time", "auth,auth,expired,auth")
end

--- A refused register of the new key is tried again, still naming the
--- old, so that the node stays the same.
local function test_a_refused_renewal_is_tried_again_naming_the_old_key()
  local _time <close> = HeldClock.hold()
  renewed_while_running("refused", "auth,auth,expired,refused,auth")
end

--- A KeyExpiry that passes on the node's clock before control expires
--- the key ends each poll until control does, then the key is renewed.
local function test_a_key_expiry_passed_early_is_renewed_once_control_agrees()
  local _time <close> = HeldClock.hold()
  renewed_while_running("early", "auth,auth,none[,none]*,expired,auth")
end

--- A KeyExpiry passed on the node's clock but not on control's, as the
--- map's ControlTime gives it, leaves the poll alone.
local function test_a_key_expiry_is_read_on_controls_clock()
  local _time <close> = HeldClock.hold()
  renewed_while_running("behind", "auth,auth,expired,auth")
end

--- A KeyExpiry still ahead on the node's clock but passed on control's
--- renews the key.
local function test_a_key_expiry_passed_on_controls_clock_renews_the_key()
  local _time <close> = HeldClock.hold()
  renewed_while_running("ahead", "auth,auth,expired,auth")
end

--- A node reports its status as tailscaled's client does, from its map,
--- so that what takes a status source (a sandbox's tailnet targets)
--- takes the node: its peers with their tags and owners, and the
--- MagicDNS suffix.
local function test_a_node_reports_its_status_from_its_map()
  local world = new_world()
  Poll.run(function()
    local a = Tailnet.new(options(world, "a", 1))
    local before = assert(a:status())
    assert(before.backend_state == "NoState" and #before.peers == 0, before.backend_state)
    assert(a:up(WAIT))
    local b = assert(Tailnet.start(options(world, "b", 2, { tags = { "tag:server" } }), WAIT))
    local deadline = Clock.monotonic_ns() + WAIT
    while a:lookup("b") == nil and Clock.monotonic_ns() < deadline do
      local _, _ = Clock.sleep(Clock.ms(10))
    end
    local status = assert(a:status())
    assert(status.backend_state == "Running" and status.magic_dns_suffix == "example.ts.net", status.magic_dns_suffix)
    local own = assert(status.self)
    assert(own.dns_name == "a.example.ts.net" and own.addresses[1] == "100.64.0.1", own.dns_name)
    assert(#status.peers == 1, tostring(#status.peers))
    local peer = assert(status.peers[1])
    assert(peer.dns_name == "b.example.ts.net" and peer.tags[1] == "tag:server", peer.dns_name)
    assert(table.concat(peer.addresses, ",") == "100.64.0.2,fd7a:115c:a1e0::2", table.concat(peer.addresses, ","))
    local owner = assert(status.users[peer.user_id])
    assert(owner.login_name == "bob@example.com", owner.login_name)
    local resolved = require("cosmic.sandbox.tailnet").resolved({ "tag:server:80" }, status)
    assert(table.concat(resolved, ",") == "100.64.0.2:80,[fd7a:115c:a1e0::2]:80", table.concat(resolved, ","))
    b:close()
    a:close()
    assert(assert(a:status()).backend_state == "Stopped")
  end)
end

--- A node that hosts two Services gets a certificate for each name,
--- kept apart, and serves both from one load. One not listed is
--- lacking: it keeps the certificate it had, or has none, and the other
--- is served and renewed. Both `domain` and `domains`, or a name twice,
--- raise.
local function test_a_node_hosting_two_services_gets_a_certificate_for_each(tmp: string)
  local world = new_world()
  world.certs = true
  local ca = acme_fixture.new_server()
  ca.check = function(domain: string, _token: string): string
    if world.txt["_acme-challenge." .. domain] == nil then return "invalid" end
    return "valid"
  end
  local host = Tailnet.new(options(world, "media-node", 2, { tags = { "tag:media" } }))
  local _miles <close> = assert(host:listen_service("svc:miles", 443))
  local _tv <close> = assert(host:listen_service("svc:tv", 443))
  local names = { "miles.example.ts.net", "tv.example.ts.net" }
  local ok, why = pcall(host.certs, host, { domain = "miles.example.ts.net", domains = names, ca_classical = true })
  assert(not ok and tostring(why):find("not both", 1, true) ~= nil, tostring(why))
  local twice, twice_why = pcall(host.certs, host, { domains = { "tv.example.ts.net", "tv.example.ts.net" }, ca_classical = true })
  assert(not twice and tostring(twice_why):find("twice", 1, true) ~= nil, tostring(twice_why))
  -- True for the next request to the CA to raise.
  local raises = false
  local function made(dir?: string): Tls.Certs
    return host:certs({
      domains = names, dir = tmp .. "/" .. (dir or "certs"), directory = acme_fixture.BASE .. "/directory",
      request = function(method: string, url: string, opts: Http.RequestOptions): (Http.Reply) | (nil, Failure)
        if raises then
          raises = false
          error("the CA's client broke")
        end
        return ca.request(method, url, opts)
      end,
      pause = acme_fixture.no_pause, settle_ns = 0, ca_classical = true,
    })
  end
  local certs = made()
  Poll.run(function()
    -- Not up: a later load gets no further.
    local early, early_why = certs:load()
    assert(not early and tostring(early_why):find("not up", 1, true) ~= nil, early_why)
    assert(not certs:tries_again())
    assert(host:up(WAIT))
    eventually(function(): boolean
      local listed = table.concat(host:cert_domains(), ",")
      return listed:find("miles.", 1, true) ~= nil and listed:find("tv.", 1, true) ~= nil
    end, "both services' names to certify")
    local loaded, loaded_why = certs:load()
    assert(loaded and certs.lacks == nil, loaded_why)
    local held: mut {string} = {}
    for _, leaf in ipairs(certs:leaves()) do
      held[#held + 1] = table.concat(leaf.names, ",")
    end
    assert(table.concat(held, " ") == "miles.example.ts.net tv.example.ts.net", table.concat(held, " "))
    -- The renewal of one fails (control no longer lists the node as
    -- svc:miles's host): it keeps its certificate, and tv gets a new one.
    local tv_was = assert(Fs.read(tmp .. "/certs/tv.example.ts.net/certificate.pem"))
    local miles_was = assert(Fs.read(tmp .. "/certs/miles.example.ts.net/certificate.pem"))
    local entry = world.known[1]!
    entry.vips = { ["svc:tv"] = assert(entry.vips["svc:tv"]) }
    changed(world)
    eventually(function(): boolean
      return table.concat(host:cert_domains(), ","):find("miles.", 1, true) == nil
    end, "miles no longer listed")
    -- Longer than the stand-in CA's leaves last, so each is due.
    local renewed, renewed_why = certs:load(Clock.hours(24 * 365 * 200))
    assert(renewed, renewed_why)
    assert(assert(certs.lacks):find("^miles%.example%.ts%.net: .*not one of the node's names") ~= nil, certs.lacks)
    assert(#certs:leaves() == 2 and certs:leaves()[1]!.names[1] == "miles.example.ts.net")
    assert(Fs.read(tmp .. "/certs/tv.example.ts.net/certificate.pem") ~= tv_was, "tv was renewed")
    assert(Fs.read(tmp .. "/certs/miles.example.ts.net/certificate.pem") == miles_was)
    -- After a restart none was served for miles: tv is served alone.
    local restarted = made()
    local fresh, fresh_why = restarted:load()
    assert(fresh, fresh_why)
    assert(assert(restarted.lacks):find("^miles%.") ~= nil, restarted.lacks)
    assert(#restarted:leaves() == 1 and restarted:leaves()[1]!.names[1] == "tv.example.ts.net")
    -- What one name's issuer raises stops that name alone.
    raises = true
    entry.vips = { ["svc:miles"] = { "100.100.1.1" }, ["svc:tv"] = { "100.100.1.2" } }
    changed(world)
    eventually(function(): boolean
      return table.concat(host:cert_domains(), ","):find("miles.", 1, true) ~= nil
    end, "miles listed again")
    local partly = made("raised")
    local some, some_why = partly:load()
    assert(some, some_why)
    assert(assert(partly.lacks):find("^miles%..*the CA's client broke") ~= nil, partly.lacks)
    assert(#partly:leaves() == 1 and partly:leaves()[1]!.names[1] == "tv.example.ts.net")
    -- With neither listed there is nothing to serve, and a later load may.
    entry.vips = {}
    changed(world)
    eventually(function(): boolean
      return table.concat(host:cert_domains(), ","):find("tv.", 1, true) == nil
    end, "tv no longer listed")
    local bare = made()
    local none, none_why = bare:load()
    assert(not none and tostring(none_why):find("; tv.", 1, true) ~= nil, none_why)
    assert(bare:tries_again())
    host:close()
  end)
  for _, name in ipairs(names) do
    assert(world.txt["_acme-challenge." .. name] ~= nil, name)
    assert(Fs.read(tmp .. "/certs/" .. name .. "/certificate.pem") ~= nil, name)
  end
end

--- One server on a node hosts two Services at the same port, and
--- [`Web.tailnet`] gives a caller at each the capabilities granted at
--- that Service alone, whatever name the request says it is for.
local function test_one_server_hosts_two_services_with_caps_apart()
  local world = new_world()
  world.filter = '[{"SrcIPs":["*"],"DstPorts":[{"IP":"*","Ports":{"First":0,"Last":65535}}]},' ..
    '{"SrcIPs":["100.64.0.0/10"],"CapGrant":[' ..
    '{"Dsts":["100.100.1.1/32"],"CapMap":{"example.com/cap/miles":[{}]}},' ..
    '{"Dsts":["100.100.1.2/32"],"CapMap":{"example.com/cap/tv":[{}]}}]}]'
  local host = Tailnet.new(options(world, "media-node", 2, { tags = { "tag:media" } }))
  local alice = Tailnet.new(options(world, "alice-laptop", 1))
  local app = Web.app{
    routes = { Web.get("/", function(req: Web.Request): Web.Response
      local names: mut {string} = {}
      for cap in pairs(assert(Web.who(req).tailnet).caps) do
        names[#names + 1] = cap
      end
      return Web.text("caps=" .. table.concat(names, ","))
    end) },
    middleware = { Web.tailnet({ node = host }) },
    lifespan = function(_: Web.App): (Web.Shutdown) | (nil, Failure)
      assert(host:up(WAIT))
      return function() host:close() end
    end,
  }
  local got: mut {string: string} = {}
  assert(Web.serve(app, { server = {
    listening = { assert(host:listen_service("svc:miles", 80)), assert(host:listen_service("svc:tv", 80)) },
    on_ready = function(_: {Net.Address}, server: Net.Server)
      Poll.spawn(function()
        assert(alice:up(WAIT))
        eventually(function(): boolean
          return alice:lookup("miles") == "100.100.1.1" and alice:lookup("tv") == "100.100.1.2"
        end, "both services in alice's map")
        for _, name in ipairs({ "miles", "tv" }) do
          local conn <close> = assert(alice:dial(name, 80, { timeout_ns = WAIT }))
          -- The Host is the other's: the address reached decides.
          got[name] = get(conn, "/", (if name == "tv" then "miles" else "tv" end) .. ".example.ts.net")
        end
        alice:close()
        server:stop()
      end)
    end,
  } }))
  assert(got["miles"] == "caps=example.com/cap/miles", got["miles"])
  assert(got["tv"] == "caps=example.com/cap/tv", got["tv"])
end
