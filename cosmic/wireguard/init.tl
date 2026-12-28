--- A WireGuard tunnel inside this process, configured from a `wg-quick` config file. The program dials and listens
--- through the tunnel with no root, no network interface, and no change to the machine's routes or DNS. Any other
--- WireGuard implementation can be at the other end.
---
---     Poll.run(function()
---       local config = assert(Wireguard.decode((assert(Fs.read("home.conf")))))
---       local tunnel <close> = assert(Wireguard.start(config))
---       local conn <close> = assert(tunnel:dial("10.0.0.1", 80, { timeout_ns = Clock.seconds(10) }))
---       -- ... what talks over conn ...
---     end)
---
--- [`Wireguard.decode`] reads the file. It accepts the keys that define the tunnel and refuses any key that acts on
--- the machine:
---
--- - accepted in `[Interface]`: `PrivateKey`, `Address`, `ListenPort`, `DNS` and `MTU`;
--- - accepted in `[Peer]`: `PublicKey`, `PresharedKey`, `Endpoint`, `AllowedIPs` and `PersistentKeepalive`;
--- - refused: `PreUp`, `PostUp`, `PreDown` and `PostDown` (which run commands), `Table` and `FwMark` (which steer the
---   kernel's routes), `SaveConfig` (which writes the file), and any other key.
---
--- A refusal names the line and never quotes it, so no private key reaches a log.
---
--- [`Wireguard.start`] combines [`Wireguard.new`] and [`Tunnel.up`]. A server can listen before the tunnel is up:
--- [`Tunnel.listen`] returns an acceptor for [`Net.ServeSpec.listening`] at once, so a [`cosmic.web`] app can bring
--- the tunnel up in its lifespan.
---
--- `AllowedIPs` sets both where a packet goes (by longest prefix) and which peer a packet may come from. A packet
--- from an address that routes to another peer is dropped, as in kernel WireGuard, so a connection's address
--- identifies its peer.
---
--- WireGuard never reports that a packet was refused. An unreachable peer and a wrong key look the same: a wait that
--- times out. [`Tunnel.dial`] notes when the peer has not completed a handshake, and [`Tunnel.status`] reports when
--- each peer last did.
---
--- A program without UDP (such as a web page) or on a network that drops UDP can use a relay ([`Options.relay`]) that
--- carries the same datagrams over a WebSocket. `cosmic wireguard relay` provides such a relay and reads none of the
--- payload it carries.
---
--- The handshake uses X25519, which a quantum computer could break. A `PresharedKey` protects recorded traffic
--- against that.
--- @public

-- TODO: re-resolve an Endpoint's name when its peer stops responding, as wireguard-tools' reresolve-dns.sh does, for
-- a peer whose address changes; waits on a tunnel to such a peer.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local WireguardConfig = require("cosmic.wireguard.config")
local Device = require("cosmic.wireguard.device")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Netstack = require("cosmic.netstack")
local Packet = require("cosmic.netstack.packet")
local Poll = require("cosmic.poll")
local RelayLinks = require("cosmic.wireguard.relay_links")
local StackDns = require("internal.cosmic.stack_dns")
local UdpPair = require("internal.cosmic.udp_pair")

--- Default MTU used by `wg-quick`: 1500 (Ethernet) minus the 80 bytes that WireGuard adds over IPv6.
local DEFAULT_MTU <const> = 1420

--- Options for [`Wireguard.new`].
local record Options
  --- A single numeric address to bind for datagrams instead of all addresses of both families, for example on
  --- loopback in tests.
  host?: string
  --- How long a TCP connection stays idle before sending a keepalive probe ([`Netstack.Options.keepalive_ns`]).
  --- Defaults to 60 s if nil; 0 disables probes.
  keepalive_ns?: integer
  --- A relay that carries the tunnel's datagrams instead of the machine's UDP. It forwards to each peer's `Endpoint`
  --- (which the relay's owner must have named with the same text) and resolves names itself. When set, `ListenPort`
  --- and `host` are ignored, and a peer with no `Endpoint` is never reached.
  relay?: RelayLinks.Through
  --- Receives internal stack error lines (defects triggered by a packet). Defaults to standard error if nil.
  log?: function(line: string)
end

--- Status of a peer, returned by [`Tunnel.status`].
local record PeerStatus
  --- The peer's public key in base64, as `wg show` prints it.
  public_key: string
  --- Destination `ip:port` for the peer's datagrams, or nil until a datagram arrives from a peer with no `Endpoint`.
  endpoint?: string
  --- Time the last handshake completed, in nanoseconds since 1970, or nil if none has completed.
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
    -- The device enforces each peer's AllowedIPs, so two peers can send from overlapping ranges. Only the peer that a
    -- reply would route to is allowed.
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

  --- Brings the tunnel up in the caller's [`Poll.run`]. It resolves each named `Endpoint` using the machine's
  --- resolver (waiting at most `timeout_ns` in total) and binds `ListenPort` for datagrams. Through a relay, it opens
  --- a WebSocket for each `Endpoint` instead. It does not wait for a peer: the first packet to a peer, or its
  --- `PersistentKeepalive`, starts the handshake.
  ---
  --- Closes the tunnel and returns nil and a [`Failure`] if a name has no address, the port is in use, the relay
  --- refuses, or the tunnel was closed. Raises if called outside a task or more than once.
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

  --- Internal: opens the datagram transport until `deadline` and returns each peer's endpoint by key.
  function reach(self, deadline?: integer): ({string: string}) | (nil, Failure)
    local links = self.links
    if links ~= nil then return self:through(links, deadline) end
    return self:bind(deadline)
  end

  --- Internal: resolves peer endpoints and binds the UDP sockets, returning each peer's endpoint by key.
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

  --- Internal: opens relay links to each peer's endpoint, returning each peer's endpoint by key.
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

  --- Internal: implements [`up`] until `deadline`. A failure may leave it partially started.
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

  --- Internal: returns why the tunnel cannot carry traffic now, or nil if it can.
  function down(self): Failure?
    if self.closed then return Failure.closed("wireguard: the tunnel is closed") end
    if not self.ready then return Failure.new("wireguard: the tunnel is not up") end
    return nil
  end

  --- Returns true if the numeric `address` routes through the tunnel (is covered by a peer's `AllowedIPs`).
  function takes(self, address: string): boolean
    return self:unreachable(address) == nil
  end

  --- Internal: returns why no packet can go to `address`, or nil if one can.
  function unreachable(self, address: string): Failure?
    local bytes = Packet.address(address)
    if bytes == nil then
      return Failure.new("wireguard: " .. address .. " is not a numeric address")
    end
    if self.device:route(bytes) == nil then
      return Failure.new("wireguard: no peer's AllowedIPs holds " .. address)
    end
    return nil
  end

  --- Internal: wraps `why` (from a failed wait on `address`) with any likely peer-side cause.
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

  --- Resolves `name` to numeric addresses using the config's `DNS` servers through the tunnel; the machine's own
  --- resolver is never queried. A single-label name is looked up under the `DNS` lines' domains first. A numeric
  --- address is returned as `{ name }`. Waits at most `timeout_ns` (default 10 seconds). Returns nil and a
  --- [`Failure`] if the tunnel is not up, the config has no `DNS` server, or no server returns an address of a family
  --- the tunnel has.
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

  --- Connects to `host` at `port` through the tunnel, waiting at most `opts.timeout_ns` in total. `host` may be a
  --- numeric address or a name resolved with [`resolve`], trying each returned address in turn. Returns nil and a
  --- [`Failure`] if the tunnel is not up, the name has no address, no peer's `AllowedIPs` covers the address, or the
  --- connection fails. On timeout, the failure kind is "timeout", and the message notes if the peer has not completed
  --- a handshake either.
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
        -- Each address gets an equal share of the remaining time.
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

  --- Listens for TCP connections from peers on `port` of the tunnel's addresses. The returned listener works with
  --- [`Net.ServeSpec.listening`] and can be used before the tunnel is up. Returns nil and a [`Failure`] if the port
  --- is taken or the tunnel is closed. Raises if `port` is out of range.
  function listen(self, port: integer, opts?: Netstack.ListenOptions): (Netstack.Listener) | (nil, Failure)
    return self.stack:listen(port, opts)
  end

  --- Binds a UDP socket on `port` of the tunnel's addresses (use 0 to let the stack pick a port). Returns nil and a
  --- [`Failure`] if the port is taken or the tunnel is closed. Raises if `port` is out of range.
  function datagram(self, port: integer): (Netstack.Datagram) | (nil, Failure)
    return self.stack:datagram(port)
  end

  --- Returns the UDP port the tunnel receives datagrams on. Returns nil before the tunnel is up or when it uses a
  --- relay.
  function port(self): integer?
    local first = self.udp[1]
    return if first ~= nil then first.port else nil end
  end

  --- Returns the status of each peer in the config, in the config's order.
  function status(self): {PeerStatus}
    local out: mut {PeerStatus} = {}
    for i, peer in ipairs(self.config.peers) do
      local at = self.device:peer(peer.public)!
      out[i] = { public_key = Codec.base64(peer.public), endpoint = at.endpoint, last_handshake_ns = at.last_handshake_ns,
        received_bytes = at.received_bytes, sent_bytes = at.sent_bytes }
    end
    return out
  end

  --- Closes the tunnel. Resets its connections, closes its listeners and sockets, and forgets its keys. Safe to call
  --- more than once.
  function close(self)
    if self.closed then return end
    -- Close the stack first so its resets still go out.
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
  --- A parsed config file returned by [`Wireguard.decode`].
  type Config = WireguardConfig.Config
  --- A peer of a [`Config`].
  type Peer = WireguardConfig.Peer
  type Options = Options
  type PeerStatus = PeerStatus
  --- Which relay a tunnel goes through ([`Options.relay`]).
  type Relay = RelayLinks.Through
  type Tunnel = Tunnel
end

--- Decodes `text`, a `wg-quick` config file. Returns nil and a [`Failure`] for an invalid line. The failure points to
--- the line, names its key, and quotes nothing from the file.
---
---     local config = assert(Wireguard.decode((assert(Fs.read("home.conf")))))
function Wireguard.decode(text: string): (Wireguard.Config) | (nil, Failure)
  return WireguardConfig.decode(text)
end

--- Creates a tunnel from `config`. It sends and receives nothing until
--- [`Tunnel.up`]: it may be made outside a run. Nil and a [`Failure`]
--- if a hand-built config has values that [`Wireguard.decode`] refuses: an invalid address, prefix, or endpoint, or a
--- key of the wrong size. Raises if [`Netstack.new`] rejects `mtu`.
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
      return nil, Failure.new("wireguard: a peer's endpoint is not host:port")
    end
    local ok, why = device:set_peer(peer.public, { allowed_ips = peer.allowed_ips, psk = peer.psk })
    if ok == nil then return nil, why end
  end
  local stack, bad = Netstack.new({
    addresses = config.addresses, mtu = mtu, keepalive_ns = opts.keepalive_ns,
    output = function(head: string, rest: string, first: integer, last: integer)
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

--- Creates a tunnel with [`Wireguard.new`] and brings it up with [`Tunnel.up`], within `timeout_ns`. If the tunnel
--- does not come up, closes it and returns nil and a [`Failure`]. Must run in a task of [`Poll.run`].
function Wireguard.start(config: Wireguard.Config, opts?: Options, timeout_ns?: integer): (Tunnel) | (nil, Failure)
  if not Poll.in_task() then error("wireguard: start runs in a task of Poll.run", 2) end
  local tunnel, bad = Wireguard.new(config, opts)
  if tunnel == nil then return nil, bad end
  local ok, why = tunnel:up(timeout_ns)
  if ok == nil then return nil, why end
  return tunnel
end

return Wireguard
