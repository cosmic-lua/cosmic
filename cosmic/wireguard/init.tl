--- A WireGuard tunnel in this process, from a config file as `wg-quick`
--- takes one: the program dials and listens through the tunnel, with no
--- root, no network interface and no change to the machine's routes or
--- DNS. Any other WireGuard may be at the other end.
---
---     Poll.run(function()
---       local config = assert(Wireguard.decode((assert(Fs.read("home.conf")))))
---       local tunnel <close> = assert(Wireguard.start(config))
---       local conn <close> = assert(tunnel:dial("10.0.0.1", 80, { timeout_ns = Clock.seconds(10) }))
---       -- ... what talks over conn ...
---     end)
---
--- [`Wireguard.decode`] reads the file. It takes the keys that say what the
--- tunnel is, and refuses each that acts on the machine:
---
--- - taken in `[Interface]`: `PrivateKey`, `Address`, `ListenPort`, `DNS`
---   and `MTU`;
--- - taken in `[Peer]`: `PublicKey`, `PresharedKey`, `Endpoint`,
---   `AllowedIPs` and `PersistentKeepalive`;
--- - refused: `PreUp`, `PostUp`, `PreDown` and `PostDown`, which run
---   commands, `Table` and `FwMark`, which steer the kernel's routes,
---   `SaveConfig`, which writes the file, and any other key.
---
--- A refusal names the line and never quotes it, so that no private key
--- reaches a log.
---
--- [`Wireguard.start`] is [`Wireguard.new`] and [`Tunnel.up`]. A server
--- listens before the tunnel is up: [`Tunnel.listen`] returns an acceptor
--- for [`Net.ServeSpec.listening`] at once, so a [`cosmic.web`] app brings
--- the tunnel up in its lifespan.
---
--- `AllowedIPs` says where a packet goes, by its longest prefix, and which
--- peer a packet may come from: one from an address that goes to another
--- peer is dropped, as the kernel's WireGuard drops it. So the address of a
--- connection names its peer.
---
--- WireGuard tells nobody that a packet was refused: a peer that is not
--- there and a wrong key look the same, a wait that times out.
--- [`Tunnel.dial`] says so where the peer has not answered a handshake, and
--- [`Tunnel.status`] tells when each last did.
---
--- A program with no UDP, such as a web page, or one on a network that
--- drops it, goes through a relay ([`Options.relay`]) that carries the same
--- datagrams over a WebSocket: `cosmic wireguard relay` is one. It reads
--- nothing of what it carries.
---
--- The handshake is X25519's, which a quantum computer would break. A
--- `PresharedKey` keeps what is recorded today safe from one.
--- @public

-- TODO: look an Endpoint's name up again where its peer stops answering,
-- as wireguard-tools' reresolve-dns.sh does, for a peer whose address
-- changes; waits on a tunnel to such a peer.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local WireguardConfig = require("cosmic.wireguard.config")
local Device = require("cosmic.tailnet.wireguard")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Netstack = require("cosmic.netstack")
local Packet = require("cosmic.netstack.packet")
local Poll = require("cosmic.poll")
local RelayLinks = require("cosmic.wireguard.relay_links")
local StackDns = require("internal.cosmic.stack_dns")
local UdpPair = require("internal.cosmic.udp_pair")

--- What `wg-quick` gives an interface: 1500, an Ethernet's, less the 80
--- bytes that WireGuard adds over IPv6.
local DEFAULT_MTU <const> = 1420

--- What [`Wireguard.new`] takes beside the config.
local record Options
  --- A numeric address to take datagrams at alone, in place of every one
  --- of both families: for a test on the loopback.
  host?: string
  --- How long a TCP connection is quiet before a keepalive probe
  --- ([`Netstack.Options.keepalive_ns`]): 60 s where nil, 0 for none.
  keepalive_ns?: integer
  --- The relay that takes the tunnel's datagrams in place of the machine's
  --- UDP. It carries to each peer's `Endpoint`, which its owner must have
  --- named by the same text, and looks a name up itself. `ListenPort` and
  --- `host` say nothing then, and a peer with no `Endpoint` is never reached.
  relay?: RelayLinks.Through
  --- Where the tunnel tells an error of its own stack, a defect that a
  --- packet may have reached; nil for standard error.
  log?: function(line: string)
end

--- What [`Tunnel.status`] tells of a peer.
local record PeerStatus
  --- Its public key in base64, as `wg show` prints it.
  public_key: string
  --- Where its datagrams go, `ip:port`; nil before one came from a peer
  --- with no `Endpoint`.
  endpoint?: string
  --- When its last handshake completed, in nanoseconds since 1970; nil
  --- where none has.
  last_handshake_ns?: integer
  --- Bytes of datagrams received from it.
  received_bytes: integer
  --- Bytes of datagrams sent to it.
  sent_bytes: integer
end

--- A tunnel, from [`Wireguard.new`].
local class Tunnel
  --- Internal: what the config file says.
  config: WireguardConfig.Config
  --- Internal: see [`Options.host`].
  host?: string
  --- Internal: the TCP/IP stack of the tunnel's addresses.
  stack: Netstack.Stack
  --- Internal: what seals and opens its packets.
  device: Device.Device
  --- Internal: the sockets its datagrams go through, once up.
  mut udp: {UdpPair.Udp}
  --- Internal: its ways through a relay, in place of `udp`.
  links?: RelayLinks.Links
  --- Internal: whether datagrams can go.
  mut ready: boolean
  --- Internal: the tasks it runs.
  tasks: mut {Poll.Task}
  --- Internal: whether [`up`] ran.
  mut started: boolean
  --- Internal: whether [`close`] ran.
  mut closed: boolean

  --- Internal: a decrypted packet from the peer `public`.
  function inbound(self, packet: string, public: string)
    -- The device holds a peer to its own AllowedIPs, and lets two peers send from where theirs
    -- overlap. Only the one an answer would go to may.
    local source = Packet.addresses(packet)
    if source ~= nil and self.device:route(source) == public then self.stack:input(packet) end
  end

  --- Internal: sends `datagram` to `endpoint`.
  function transmit(self, endpoint: string, datagram: string)
    local links = self.links
    if links ~= nil then
      local _ = links:send(endpoint, datagram)
    else
      local _ = UdpPair.send(self.udp, endpoint, datagram)
    end
  end

  --- Brings the tunnel up in the caller's run of [`Poll.run`]: looks up
  --- each `Endpoint` that is a name, by the machine's own resolver, waiting
  --- at most `timeout_ns` in all, and takes datagrams at `ListenPort`. It
  --- does not wait for a peer: the first packet to one, or its
  --- `PersistentKeepalive`, begins the handshake. Through a relay, it
  --- opens a WebSocket for each `Endpoint` instead. Nil and a [`Failure`]
  --- where a name has no address, the port is taken, the relay refuses, or the tunnel was
  --- closed, and the tunnel is closed then; raises out of a task, or
  --- where it ran before.
  function up(self, timeout_ns?: integer): (true) | (nil, Failure)
    Poll.checked_ns(timeout_ns, "wireguard", "timeout_ns", 2)
    if not Poll.in_task() then error("wireguard: a tunnel comes up in a task of Poll.run", 2) end
    if self.started then error("wireguard: the tunnel came up before", 2) end
    self.started = true
    local ok, why = self:rise(Clock.deadline(timeout_ns))
    if ok == nil then
      self:close()
      return nil, why
    end
    return true
  end

  --- Internal: opens what carries the datagrams, until `deadline`: where each peer is, by its key.
  function reach(self, deadline?: integer): ({string: string}) | (nil, Failure)
    local links = self.links
    if links ~= nil then return self:through(links, deadline) end
    return self:bind(deadline)
  end

  --- Internal: looks up the peers' endpoints and binds the UDP sockets: where each peer is, by its key.
  function bind(self, deadline?: integer): ({string: string}) | (nil, Failure)
    local config = self.config
    local endpoints: mut {string: string} = {}
    for _, peer in ipairs(config.peers) do
      local endpoint = peer.endpoint
      if endpoint ~= nil then
        local host, port = endpoint:match("^(.+):(%d+)$")
        local at = math.tointeger(tonumber(port!))!
        local key = UdpPair.split(endpoint)
        if key ~= nil then
          endpoints[peer.public] = endpoint
        else
          local found, why = Net.resolve(host!, { timeout_ns = Clock.left(deadline) })
          if found == nil then
            return nil, Failure.within(why, "wireguard: the Endpoint " .. host!)
          end
          endpoints[peer.public] = UdpPair.key(found[1]!.address, at)!
        end
      end
    end
    if self.closed then return nil, Failure.closed("wireguard: the tunnel is closed") end
    local wanted = config.listen_port or 0
    local udp, last = UdpPair.bind(wanted, self.host)
    if udp == nil then return nil, Failure.within(last, "wireguard: no UDP socket binds") end
    self.udp = udp
    for _, u in ipairs(udp) do
      if wanted ~= 0 and u.port ~= wanted then
        return nil, Failure.new("wireguard: UDP port " .. tostring(wanted) .. " (ListenPort) is taken")
      end
    end
    for _, u in ipairs(udp) do
      self:spawn(function()
        UdpPair.read(u, function(): boolean return not self.closed end, function(data: string, key: string)
          self.device:receive(data, key)
        end)
      end)
    end
    return endpoints
  end

  --- Internal: opens the way to each peer's endpoint through the relay: where each peer is, by its key.
  function through(self, links: RelayLinks.Links, deadline?: integer): ({string: string}) | (nil, Failure)
    local endpoints: mut {string: string} = {}
    local listed: mut {string} = {}
    for _, peer in ipairs(self.config.peers) do
      local endpoint = peer.endpoint
      if endpoint ~= nil then
        endpoints[peer.public] = endpoint
        listed[#listed + 1] = endpoint
      end
    end
    if #listed == 0 then
      return nil, Failure.new("wireguard: no peer has an Endpoint, which a relay needs to reach it")
    end
    local ok, why = links:open(listed, deadline)
    if ok == nil then
      links:close()
      return nil, Failure.within(why, "wireguard")
    end
    if self.closed then
      links:close()
      return nil, Failure.closed("wireguard: the tunnel is closed")
    end
    for _, line in pairs(links.lines) do
      self:spawn(function() links:keep(line) end)
    end
    return endpoints
  end

  --- Internal: what [`up`] does, until `deadline`. A failure may leave part of it done.
  function rise(self, deadline?: integer): (true) | (nil, Failure)
    local config = self.config
    local endpoints, why = self:reach(deadline)
    if endpoints == nil then return nil, why end
    if self.closed then return nil, Failure.closed("wireguard: the tunnel is closed") end
    self.ready = true
    self:spawn(function() self.device:run() end)
    self:spawn(function() self.stack:run() end)
    for _, peer in ipairs(config.peers) do
      local ok, bad = self.device:set_peer(peer.public,
        { endpoint = endpoints[peer.public], keepalive_seconds = peer.keepalive_seconds })
      if ok == nil then return nil, bad end
    end
    return true
  end

  --- Internal: runs `fn` as a task that [`close`] cancels.
  function spawn(self, fn: function())
    local task = Poll.spawn(fn)
    self.tasks[#self.tasks + 1] = task
  end

  --- Internal: why nothing can go through the tunnel now; nil where it can.
  function down(self): Failure?
    if self.closed then return Failure.closed("wireguard: the tunnel is closed") end
    if not self.ready then return Failure.new("wireguard: the tunnel is not up") end
    return nil
  end

  --- Whether `address`, a numeric one, goes through the tunnel: a peer's
  --- `AllowedIPs` holds it.
  function takes(self, address: string): boolean
    return self:unreachable(address) == nil
  end

  --- Internal: why no packet can go to `address`; nil where one can.
  function unreachable(self, address: string): Failure?
    local bytes = Packet.address(address)
    if bytes == nil then
      return Failure.new("wireguard: " .. address .. " is no numeric address")
    end
    if self.device:route(bytes) == nil then
      return Failure.new("wireguard: no peer's AllowedIPs holds " .. address)
    end
    return nil
  end

  --- Internal: `why`, which a wait on `address` failed by, and what of its peer may be the cause.
  function explained(self, why: Failure, address: string): Failure
    local public = self.device:route(Packet.address(address)!)
    local peer = if public ~= nil then self.device:peer(public) else nil end
    if why.kind ~= "timeout" or peer == nil then return why end
    local endpoint = peer.endpoint
    local links = self.links
    local lost = if links ~= nil and endpoint ~= nil then links:trouble(endpoint) else nil end
    if lost ~= nil then return Failure.within(why, "wireguard: " .. tostring(lost)) end
    if peer.last_handshake_ns ~= nil then return why end
    if endpoint == nil then
      return Failure.within(why, "wireguard: the peer of " .. address .. " has no Endpoint, and has not connected")
    end
    return Failure.within(why, "wireguard: the peer at " .. endpoint ..
        " answered no handshake: its address, a key or the PresharedKey may be wrong")
  end

  --- The numeric addresses of `name`, as the config's `DNS` servers give
  --- them, asked through the tunnel: the machine's own resolver is never
  --- asked. A name of one label is looked up under the `DNS` lines'
  --- domains first. A numeric address is its own. Waits at most
  --- `timeout_ns`, or 10 seconds. Nil and a [`Failure`] where the tunnel is
  --- not up, the config has no `DNS` server, or none gives an address of a
  --- family the tunnel has.
  function resolve(self, name: string, timeout_ns?: integer): ({string}) | (nil, Failure)
    Poll.checked_ns(timeout_ns, "wireguard", "timeout_ns", 2)
    if Packet.address(name) ~= nil then return { name } end
    local down = self:down()
    if down ~= nil then return nil, down end
    local config = self.config
    if #config.dns == 0 then
      return nil, Failure.new("wireguard: " .. name .. " is a name, and the config has no DNS server to ask: add a DNS line")
    end
    local servers: mut {string} = {}
    local why: Failure? = nil
    for _, server in ipairs(config.dns) do
      local cut_off = self:unreachable(server)
      if cut_off == nil then servers[#servers + 1] = server else why = cut_off end
    end
    if #servers == 0 then return nil, Failure.within(why!, "wireguard: the DNS server") end
    local found, lost = StackDns.addresses(self.stack, name,
      { servers = servers, search = config.search, timeout_ns = timeout_ns })
    if found == nil then return nil, self:explained(lost, servers[1]!) end
    return found
  end

  --- Connects to `host` at `port` through the tunnel, waiting as long as
  --- `opts.timeout_ns` in all. `host` is a numeric address, or a name that
  --- [`resolve`] looks up, whose addresses are tried in turn. Nil and a
  --- [`Failure`] where the tunnel is not up, the name has no address, no
  --- peer's `AllowedIPs` holds the address, or the connection fails:
  --- "timeout" where nothing answers, which says so where the peer
  --- answered no handshake either.
  function dial(self, host: string, port: integer, opts?: Netstack.DialOptions): (Net.Conn) | (nil, Failure)
    local down = self:down()
    if down ~= nil then return nil, down end
    local timeout = if opts ~= nil then opts.timeout_ns else nil end
    Poll.checked_ns(timeout, "wireguard", "timeout_ns", 2)
    local deadline = Clock.deadline(timeout)
    local addresses, lost = self:resolve(host, timeout)
    if addresses == nil then return nil, lost end
    local last = Failure.new("wireguard: " .. host .. " has no address")
    for i, address in ipairs(addresses) do
      local cut_off = self:unreachable(address)
      if cut_off ~= nil then
        last = cut_off
      else
        -- Each has its share of what is left.
        local left = Clock.left(deadline)
        local conn, why = self.stack:dial(address, port,
          { timeout_ns = if left ~= nil then left // (#addresses - i + 1) else nil end })
        if conn ~= nil then
          conn:set_timeout(timeout)
          return conn
        end
        last = self:explained(why, address)
        if why.kind == "cancelled" then break end
      end
    end
    return nil, last
  end

  --- Listens for TCP connections from the peers at `port` of the tunnel's
  --- addresses: an acceptor for [`Net.ServeSpec.listening`], usable before
  --- the tunnel is up. Nil and a [`Failure`] where the port is taken, or
  --- the tunnel closed; raises for a port out of range.
  function listen(self, port: integer, opts?: Netstack.ListenOptions): (Netstack.Listener) | (nil, Failure)
    return self.stack:listen(port, opts)
  end

  --- Binds a UDP socket at `port` (0 for one the stack picks) of the
  --- tunnel's addresses. Nil and a [`Failure`] where the port is taken, or
  --- the tunnel closed; raises for a port out of range.
  function datagram(self, port: integer): (Netstack.Datagram) | (nil, Failure)
    return self.stack:datagram(port)
  end

  --- The UDP port the tunnel takes datagrams at; nil before it is up, and
  --- through a relay.
  function port(self): integer?
    local first = self.udp[1]
    return if first ~= nil then first.port else nil end
  end

  --- How each peer of the config stands, in the config's order.
  function status(self): {PeerStatus}
    local out: mut {PeerStatus} = {}
    for i, peer in ipairs(self.config.peers) do
      local at = self.device:peer(peer.public)!
      out[i] = { public_key = Codec.base64(peer.public), endpoint = at.endpoint, last_handshake_ns = at.last_handshake_ns,
        received_bytes = at.received_bytes, sent_bytes = at.sent_bytes }
    end
    return out
  end

  --- Closes the tunnel: its connections are reset, its listeners and
  --- sockets closed, and its keys forgotten. Safe to call more than once.
  function close(self)
    if self.closed then return end
    -- The stack first: its resets still go out.
    self.stack:close()
    self.closed = true
    self.device:close()
    for _, u in ipairs(self.udp) do
      local _, _ = u.socket:close()
    end
    for _, task in ipairs(self.tasks) do
      task:cancel()
    end
  end

  function __close(self)
    self:close()
  end
end

local record Wireguard
  --- What a config file says, from [`Wireguard.decode`].
  type Config = WireguardConfig.Config
  --- A peer of a [`Config`].
  type Peer = WireguardConfig.Peer
  type Options = Options
  type PeerStatus = PeerStatus
  --- Which relay a tunnel goes through ([`Options.relay`]).
  type Relay = RelayLinks.Through
  --- What opens a relay's WebSocket ([`Relay`]'s `web_socket`).
  type WebSocketDial = RelayLinks.Dial
  type Tunnel = Tunnel
end

--- The config that `text`, a `wg-quick` file, holds. Nil and a
--- [`Failure`] at the line at fault, which names its key and quotes nothing
--- of the file.
---
---     local config = assert(Wireguard.decode((assert(Fs.read("home.conf")))))
function Wireguard.decode(text: string): (Wireguard.Config) | (nil, Failure)
  return WireguardConfig.decode(text)
end

--- A tunnel as `config` says, which sends and takes nothing until
--- [`Tunnel.up`]: it may be made outside a run. Nil and a [`Failure`]
--- where a config made by hand holds what [`Wireguard.decode`] refuses: an
--- address, a prefix or an endpoint that is none, or a key of the wrong
--- size. Raises for an `mtu` that [`Netstack.new`] takes none of.
function Wireguard.new(config: Wireguard.Config, opts?: Options): (Tunnel) | (nil, Failure)
  opts = opts or {}
  local log = opts.log or function(line: string)
    local _, _ = Fs.stderr:write("wireguard: " .. line .. "\n")
  end
  local mtu = config.mtu or DEFAULT_MTU
  local made: Tunnel? = nil
  local device = Device.new({
    secret = config.secret, mtu = mtu,
    send = function(datagram: string, _public?: string, endpoint?: string)
      local tunnel = made
      if tunnel ~= nil and endpoint ~= nil then tunnel:transmit(endpoint, datagram) end
    end,
    deliver = function(packet: string, public: string) made!:inbound(packet, public) end,
  })
  local links: RelayLinks.Links? = nil
  if opts.relay ~= nil then
    local ways, astray = RelayLinks.new(opts.relay, function(datagram: string, endpoint: string)
      device:receive(datagram, endpoint)
    end)
    if ways == nil then return nil, astray end
    links = ways
  end
  for _, peer in ipairs(config.peers) do
    if peer.endpoint ~= nil and WireguardConfig.endpoint(peer.endpoint) == nil then
      return nil, Failure.new("wireguard: a peer's endpoint is no host:port")
    end
    local ok, why = device:set_peer(peer.public, { allowed_ips = peer.allowed_ips, psk = peer.psk })
    if ok == nil then return nil, why end
  end
  local stack, bad = Netstack.new({
    addresses = config.addresses, mtu = mtu, keepalive_ns = opts.keepalive_ns,
    output_parts = function(head: string, rest: string, first: integer, last: integer)
      -- Before the tunnel is up, a handshake would go nowhere, and the next waits its turn.
      if made!.ready then local _ = device:send(head, rest, first, last) end
    end,
    on_error = function(message: string)
      log("the network stack dropped a packet or a connection on an error: " .. message)
    end,
  })
  if stack == nil then return nil, bad end
  local tunnel: Tunnel = {
    config = config, host = opts.host, stack = stack, device = device, udp = {}, links = links, ready = false,
    tasks = {}, started = false, closed = false,
  }
  made = tunnel
  return tunnel
end

--- [`Wireguard.new`] and [`Tunnel.up`] in one call, `timeout_ns` its
--- limit: where the tunnel does not come up it is closed, for nil and a
--- [`Failure`]. Runs in a task of [`Poll.run`].
function Wireguard.start(config: Wireguard.Config, opts?: Options, timeout_ns?: integer): (Tunnel) | (nil, Failure)
  if not Poll.in_task() then error("wireguard: start runs in a task of Poll.run", 2) end
  local tunnel, bad = Wireguard.new(config, opts)
  if tunnel == nil then return nil, bad end
  local ok, why = tunnel:up(timeout_ns)
  if ok == nil then return nil, why end
  return tunnel
end

return Wireguard
