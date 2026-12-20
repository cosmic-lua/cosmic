--- A node of a tailnet in this process, as Go's `tsnet` runs one: no
--- tailscaled, no root, no TUN device. It registers with a control
--- server (Tailscale's, or headscale), follows the network map control
--- streams, and carries the tailnet's packets over WireGuard to a
--- userspace TCP/IP stack ([`cosmic.netstack`]), so the program listens,
--- dials and knows who each peer is.
---
---     Poll.run(function()
---       local node = assert(Tailnet.start{ hostname = "worker", state = "/var/lib/worker/tailnet" })
---       print(table.concat(node:addresses(), " "))
---       local conn <close> = assert(node:dial("db", 5432))
---       ...
---       node:close()
---     end)
---
--- [`Tailnet.start`] is [`Tailnet.new`] and [`Node.up`]: `up` connects
--- to control ([`cosmic.tailnet.control`]), registers (with `auth_key`,
--- or by a URL a person visits, given to [`on_login_url`]), and runs the
--- node's tasks in the caller's run of [`Poll.run`] until
--- [`Node.close`]: the map poll, the WireGuard device's timers
--- ([`cosmic.tailnet.wireguard`]), the stack's, and the socket that
--- moves WireGuard's datagrams (magicsock: direct UDP and DERP). It
--- returns once the first network map has given the node its addresses.
---
--- A server listens before the node is up: [`Node.listen`] returns an
--- acceptor at once, which takes connections once the node is up, so a
--- [`cosmic.web`] app, whose [`Web.serve`] runs a [`Poll.run`] of its
--- own, brings the node up in its lifespan:
---
---     local node = Tailnet.new{ hostname = "wiki", state = "/var/lib/wiki/tailnet" }
---     local app = Web.app{
---       routes = routes,
---       middleware = { Web.tailnet{ node = node } },
---       lifespan = function(): function()
---         assert(node:up())
---         return function() node:close() end
---       end,
---     }
---     assert(Web.serve(app, { listening = { node:listen(80) } }))
---
--- [`Web.tailnet`] with `node` names who each request comes from by the
--- node's own map ([`Node.whois`]): the connection's address on the
--- tailnet, which WireGuard vouches for, never a header.
---
--- What the node keeps between runs is in `state` ([`cosmic.tailnet.store`]):
--- the machine key, made once, and the node key, kept once control has
--- registered it, so a node that starts again is the same node and needs
--- no auth key. The disco key is drawn afresh each run, as Go draws it.
--- An ephemeral node registers anew each time it starts.
---
--- Each map sets the WireGuard peers (a peer's own addresses are its
--- AllowedIPs), the socket's peers and DERP map, and the packet filter
--- ([`cosmic.tailnet.node_filter`]) incoming packets are held to.
--- @public

-- TODO: a self address that changes under a running node (control
-- renumbering it) needs a new stack; waits on a control that does so,
-- which neither Tailscale's nor headscale's does for a live node.
-- TODO: subnet routes and exit nodes (a peer's routes past its own
-- addresses in its AllowedIPs, as Go's RouteAll takes them); waits on a
-- program that asks for them.
-- TODO: a node key that control expires while the node runs is renewed
-- by registering again with a new key and remaking the WireGuard device;
-- until then the map poll fails and retries in vain. (One found expired
-- as the node starts is renewed.)
-- TODO: TSMP, the messages Tailscale sends inside the tunnel (the pong
-- of `tailscale ping --tsmp`, a reject telling a peer a connection was
-- refused): a TSMP packet is dropped; waits on a peer that relies on them.
-- TODO: MagicDNS beyond the map's own names (the DNS configuration's
-- resolvers and extra records); waits on a program that dials such names.

local Acme = require("cosmic.acme")
local Cert = require("cosmic.tailnet.cert")
local Clock = require("cosmic.clock")
local Control = require("cosmic.tailnet.control")
local type ControlMap = require("cosmic.tailnet.control_map")
local Derp = require("cosmic.tailnet.derp")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Ip = require("internal.cosmic.ip")
local Json = require("cosmic.json")
local type Key = require("cosmic.key")
local Tls = require("cosmic.tls")
local Magicsock = require("cosmic.tailnet.magicsock")
local Net = require("cosmic.net")
local Netstack = require("cosmic.netstack")
local NodeFilter = require("cosmic.tailnet.node_filter")
local Packet = require("cosmic.netstack.packet")
local Poll = require("cosmic.poll")
local Store = require("cosmic.tailnet.store")
local TailKey = require("cosmic.tailnet.key")
local type Tailscale = require("cosmic.tailscale")
local type WebTailnet = require("cosmic.web.tailnet")
local Wireguard = require("cosmic.tailnet.wireguard")

--- The control server of a node that names none: Tailscale's.
local DEFAULT_CONTROL <const> = "https://controlplane.tailscale.com"
--- The capability version from which a peer takes hybrid post-quantum
--- WireGuard handshakes, and the capability that turns them off.
local HYBRID_VERSION <const> = 152
local DISABLE_HYBRID <const> = "https://tailscale.com/cap/disable-hybrid-handshakes"
--- How long the map poll waits before it connects again after a
--- failure, at first and at most, doubling between.
local RETRY_FIRST_NS <const> = Clock.seconds(1)
local RETRY_MOST_NS <const> = Clock.seconds(60)
--- How long the map poll's login waits on control, before a person.
local LOGIN_WAIT_NS <const> = Clock.seconds(30)
--- How long a set-dns request for a certificate may take.
local SET_DNS_NS <const> = Clock.seconds(30)
--- The names a node keeps in its store.
local MACHINE <const> = "machine"
local NODE <const> = "node"
local CONTROL_URL <const> = "control_url"

--- One peer as the socket is told of it ([`Sock.set_peers`]):
--- [`cosmic.tailnet.magicsock.Peer`].
local type SockPeer = Magicsock.Peer

--- What a socket factory ([`Options.sock`]) is given:
--- [`cosmic.tailnet.magicsock.Options`].
local type SockOptions = Magicsock.Options

--- What carries a node's WireGuard datagrams to its peers: magicsock
--- ([`cosmic.tailnet.magicsock.Socket`]), or a stand-in of a test.
local interface Sock
  --- Takes the DERP map control sent.
  set_derp_map: function(Sock, map: Derp.Map)
  --- Takes the peers, all of them each time.
  set_peers: function(Sock, peers: {SockPeer})
  --- Sends `datagram` to the peer whose node key is `public`, or with
  --- `public` nil to `endpoint`, a string `receive` was given (a
  --- WireGuard cookie reply names no peer): false where it has no path.
  send: function(Sock, datagram: string, public?: string, endpoint?: string): boolean
  --- The node's own endpoints as found so far.
  endpoints: function(Sock): {Magicsock.Endpoint}
  --- The node's home DERP region, 0 before one is chosen.
  home_derp: function(Sock): integer
  --- Datagrams this node dropped to keep to the rate each DERP region's
  --- server set, by region id.
  derp_drops: function(Sock): {integer: integer}
  --- Runs the socket, in a task of [`Poll.run`], until it is closed.
  run: function(Sock)
  --- Closes the socket; `run` ends.
  close: function(Sock)
end

--- What [`Tailnet.new`] and [`Tailnet.start`] take.
local record Options
  --- The host name the node asks control for: `cosmic` where nil.
  hostname?: string
  --- A pre-authorized key, which registers the node with no person:
  --- `TS_AUTHKEY` (or `TS_AUTH_KEY`) from the environment where nil,
  --- as tsnet reads it. A node its store holds as registered needs none.
  auth_key?: string
  --- The control server: `TS_CONTROL_URL` from the environment where
  --- nil, else `https://controlplane.tailscale.com`.
  control_url?: string
  --- The control server's Noise key, from its `/key` where nil. An
  --- `http` control URL to a host that is not loopback needs it (headscale
  --- run in the clear): a key fetched in the clear could be anyone's.
  control_key?: Key.Public
  --- Where the node keeps its keys: a directory ([`Store.dir`]) or a
  --- [`Store.State`]. Nil only for an ephemeral node, which then keeps
  --- them in memory; otherwise it raises.
  state?: string | Store.State
  --- Registers the node as ephemeral: control removes it once it goes
  --- offline.
  ephemeral?: boolean
  --- Called with the URL a person must visit to add the node, where
  --- control returns one (no auth key); the line goes to `log` where nil.
  on_login_url?: function(url: string)
  --- Where the node says what it does (a reconnect, a failure); to
  --- standard error where nil.
  log?: function(line: string)
  --- More fields of the Hostinfo sent to control (`OS`, `RequestTags`).
  hostinfo?: {string: Json.Value}
  --- The UDP port magicsock binds: one the system picks where nil.
  port?: integer
  --- Dials DERP servers over plain HTTP at their `DERPPort`, as Go's
  --- `TS_DEBUG_USE_DERP_HTTP` does: for a development server (`derper
  --- -dev`, headscale's embedded DERP). That variable, read as a
  --- boolean, where nil. Unsafe past a development setup: DERP frames
  --- go unencrypted and the server unauthenticated, so anyone on the
  --- path can read the node's DERP login, see who it talks to, and drop
  --- or delay its packets (WireGuard still seals what they carry). The
  --- node logs a warning when the variable turns it on.
  derp_http?: boolean
  --- Makes the socket that carries WireGuard's datagrams:
  --- [`Magicsock.new`] where nil. A test gives a stand-in that hands
  --- datagrams straight to another node, or binds magicsock on loopback.
  sock?: function(SockOptions): (Sock) | (nil, Failure)
  --- Handshake messages a second past which WireGuard answers each with
  --- a cookie reply first ([`Wireguard.Options.under_load`]): 128 where
  --- nil. A test lowers it.
  under_load?: integer
  --- Connects to control: [`Control.connect`] where nil. A test gives
  --- a stand-in.
  control?: function(Control.Options): (Control.Client) | (nil, Failure)
end
--- What [`Node.certs`] takes.
local record CertOptions
  --- Which of the node's ts.net names ([`Node.cert_domains`]) the
  --- certificate is for: the first where nil.
  domain?: string
  --- Where the account key and the certificate are kept, so a restart
  --- asks the CA for nothing while it is valid: `certs/<domain>` in the
  --- node's `state` directory where nil, which a node whose state is
  --- no directory needs.
  dir?: string
  --- True to reach a CA that offers no hybrid ML-KEM key exchange, as
  --- [`Acme.AutoOptions.classical`] says. Let's Encrypt, the CA of
  --- ts.net names, offers none yet, so certs raises without it where
  --- `directory` is Let's Encrypt's (or nil). Only the request for the
  --- certificate goes over that connection; what the server serves
  --- keeps to `classical`.
  ca_classical?: boolean
  --- True to serve a client that offers no hybrid ML-KEM key exchange,
  --- as [`Tls.CertsOptions.classical`] says.
  classical?: boolean
  --- As [`Tls.CertsOptions.alpn`].
  alpn?: {string}
  --- As [`Tls.CertsOptions.clients`].
  clients?: Tls.Clients
  --- The ACME directory: Let's Encrypt's where nil. A test gives
  --- another.
  directory?: string
  --- How long an issue waits after control publishes the record before
  --- the CA checks it, in nanoseconds: 30 s where nil, as tailscaled.
  settle_ns?: integer
  --- As [`Acme.AutoOptions.key`].
  key?: Key.Secret
  --- As [`Acme.AutoOptions.request`]: a test's stand-in CA.
  request?: Acme.Request
  --- As [`Acme.AutoOptions.pause`].
  pause?: function(ns: integer): (true) | (nil, Failure)
end

--- Tasks waiting for one thing, each on a notifier of its own.
local class Waiters
  --- Each waiting task's notifier.
  set: mut {Poll.Notifier: boolean}

  --- Waits for a wake, at most `timeout_ns` (nil for no limit).
  function wait(self, timeout_ns?: integer): (true) | (nil, Failure)
    if timeout_ns == 0 then return nil, Failure.of_words(Poll.TIMEOUT) end
    -- Outside a task nothing could bring the node up while this waited.
    if not Poll.in_task() then
      return nil, Failure.new("tailnet: a wait on a node runs only in a task of Poll.run")
    end
    local notifier = Poll.notifier()
    self.set[notifier] = true
    local ok, why = notifier:wait(timeout_ns)
    self.set[notifier] = nil
    if ok == nil then return nil, why end
    return true
  end

  --- Wakes every waiter.
  function wake(self)
    for notifier in pairs(self.set) do
      notifier:notify_all()
    end
  end
end

--- An address of a prefix (`100.64.0.1/32` gives `100.64.0.1`).
local function bare(prefix: string): string
  return (prefix:gsub("/%d+$", ""))
end

--- What is left of a wait ending at `deadline` (nil for none), from 0.
local function left(deadline?: integer): integer?
  if deadline == nil then return nil end
  return math.max(deadline - Clock.monotonic_ns(), 0)
end

--- The numeric host of `address`: `ip`, `ip:port` or `[ip]:port`, an
--- IPv4-mapped IPv6 address as IPv4; nil where it is none.
local function host_of(address: string): string?
  local bytes = Ip.address(address:match("^%[([^%]]+)%]$") or address) or Ip.endpoint(address)
  if bytes == nil then return nil end
  return Ip.text(bytes)
end

--- Writes `line` to standard error.
local function to_stderr(line: string)
  local _, _ = Fs.put(Fs.stderr, "tailnet: " .. line .. "\n")
end

--- The socket of a node that gives none: magicsock's.
local function new_magicsock(o: SockOptions): (Sock) | (nil, Failure)
  return Magicsock.new(o)
end

--- Whether the environment's `name` is set to true, as Go's envknob
--- reads a boolean.
local function env_bool(name: string): boolean
  local v = Env.get(name)
  return v == "1" or v == "t" or v == "T" or v == "true" or v == "TRUE" or v == "True"
end

--- A listener of a node, from [`Node.listen`]: it takes connections once
--- the node is up.
local class Listener is Net.Acceptor
  --- Where it listens: `0.0.0.0` and the port, for every address of the
  --- node, which a listener made before the node is up cannot name. A
  --- connection it takes names the node's address in its `listener`.
  address: Net.Address
  --- Internal: what wakes a wait for the node to come up.
  ready: Waiters
  --- Internal: whether the node has closed.
  gone: function(): boolean
  --- Internal: the node's open listeners, which it leaves once closed.
  open_set: mut {Listener: boolean}
  --- Internal: the port.
  port: integer
  --- Internal: what the stack's listener is made with.
  options?: Netstack.ListenOptions
  --- Internal: the stack's listener, once the node is up.
  mut inner?: Netstack.Listener
  --- Internal: why the stack refused to listen, if it did.
  mut failure?: Failure
  --- Internal: whether it still listens.
  mut open: boolean

  --- Internal: listens on `stack`.
  function bind(self, stack: Netstack.Stack)
    if not self.open or self.inner ~= nil then return end
    local inner, why = stack:listen(self.port, self.options)
    if inner == nil then
      self.failure = why
      return
    end
    self.inner = inner
  end

  --- The next connection, waiting as long as `wait_ns` (nil for the
  --- listener's own limit, of [`Netstack.ListenOptions.timeout_ns`]),
  --- the wait for the node to come up included.
  function accept(self, wait_ns?: integer): (Net.Conn) | (nil, Failure)
    Poll.checked_ns(wait_ns, "tailnet", "wait_ns", 2)
    local limit = wait_ns
    if limit == nil and self.options ~= nil then limit = self.options.timeout_ns end
    local deadline: integer? = nil
    if limit ~= nil then deadline = Clock.monotonic_ns() + limit end
    while true do
      if not self.open then return nil, Failure.new("tailnet: the listener is closed") end
      local inner = self.inner
      if inner ~= nil then return inner:accept(left(deadline)) end
      local failure = self.failure
      if failure ~= nil then return nil, failure end
      if self.gone() then return nil, Failure.new("tailnet: the node is closed") end
      local ok, why = self.ready:wait(left(deadline))
      if ok == nil then return nil, why end
    end
  end

  --- Stops listening. Safe to call more than once.
  function close(self): (true) | (nil, Failure)
    if not self.open then return true end
    self.open = false
    local inner = self.inner
    if inner ~= nil then
      local _, _ = inner:close()
    end
    self.open_set[self] = nil
    self.ready:wake()
    return true
  end

  function __close(self)
    local _, _ = self:close()
  end
end

--- A node of a tailnet, from [`Tailnet.new`] or [`Tailnet.start`].
local class Node is WebTailnet.Node
  --- Internal: what it was made with.
  options: Options
  --- Internal: where its keys are kept.
  store: Store.State
  --- Internal: its host name.
  hostname: string
  --- Internal: its control server's URL.
  control_url: string
  --- Internal: the auth key a first registration takes.
  auth_key?: string
  --- Internal: where it logs.
  log: function(line: string)
  --- Internal: what connects to control.
  connect: function(Control.Options): (Control.Client) | (nil, Failure)
  --- Internal: what makes the socket.
  make_sock: function(SockOptions): (Sock) | (nil, Failure)
  --- Internal: its machine key, once `up` has read or made it.
  mut machine?: Key.Secret
  --- Internal: its node key, likewise.
  mut node_key?: Key.Secret
  --- Internal: its disco key, drawn by `up`.
  mut disco?: Key.Secret
  --- Internal: whether control registered the node key (it is in the store).
  mut enrolled: boolean
  --- Internal: the connection to control, while there is one.
  mut client?: Control.Client
  --- Internal: the last network map.
  mut map?: ControlMap.NetMap
  --- Internal: the stack, once the first map gave the addresses.
  mut stack?: Netstack.Stack
  --- Internal: the WireGuard device, made with the stack.
  mut device?: Wireguard.Device
  --- Internal: the socket, made with the stack.
  mut sock?: Sock
  --- Internal: the packet filter.
  mut filter: NodeFilter.Filter
  --- Internal: the WireGuard configuration of each peer set, by node key.
  configured: mut {string: string}
  --- Internal: the nodes by the bytes of each address, self included.
  mut by_address: {string: ControlMap.Node}
  --- Internal: the DERP map last given the socket, as JSON.
  mut derp_text: string
  --- Internal: the endpoints the socket last reported.
  mut endpoints: {Control.Endpoint}
  --- Internal: the home DERP region the socket last reported, 0 for none.
  mut home_derp: integer
  --- Internal: whether a report to control is running.
  mut reporting: boolean
  --- Internal: whether another report is owed once it ends.
  mut report_again: boolean
  --- Internal: listeners made by [`listen`] and open.
  listeners: mut {Listener: boolean}
  --- Internal: the addresses the stack's listeners name each connection
  --- they take by ([`Net.Conn`]'s listener), the tables themselves:
  --- what [`owns`] knows a connection of the node's by. Weak keys.
  owned: mut {Net.Address: boolean}
  --- Internal: the tasks it runs that have not ended.
  tasks: mut {Poll.Task: boolean}
  --- Internal: tasks waiting for the node to come up or close.
  ready: Waiters
  --- Internal: why the node stopped, if it did on its own.
  mut failure?: Failure
  --- Internal: whether [`close`] ran.
  mut closed: boolean
  --- Internal: whether [`up`] ran.
  mut started: boolean

  --- Internal: runs `fn` as a task of the node's, which [`close`]
  --- cancels; it forgets the task once it ends.
  function spawn(self, fn: function())
    local task: Poll.Task? = nil
    local ended = false
    task = Poll.spawn(function()
      fn()
      ended = true
      local t = task
      if t ~= nil then self.tasks[t] = nil end
    end)
    if not ended then self.tasks[task!] = true end
  end

  --- Internal: the Hostinfo fields sent beside the host name.
  function hostinfo(self): {string: Json.Value}
    local out: mut {string: Json.Value} = {}
    for k, v in pairs(self.options.hostinfo or {}) do
      out[k] = v
    end
    if self.home_derp > 0 then out["NetInfo"] = { PreferredDERP = self.home_derp } end
    return out
  end

  --- Internal: the map options of a poll or an update.
  function map_options(self, timeout_ns?: integer, on_netmap?: function(ControlMap.NetMap)): Control.MapOptions
    return {
      node = self.node_key!, disco = self.disco!.public, hostname = self.hostname, hostinfo = self:hostinfo(),
      endpoints = self.endpoints, timeout_ns = timeout_ns, on_netmap = on_netmap,
    }
  end

  --- Internal: reads the keys from the store, making those it lacks.
  function load(self): (true) | (nil, Failure)
    local text, why = self.store:read(MACHINE)
    if text == nil then return nil, why end
    if text == false then
      local made = TailKey.generate()
      local ok, why2 = self.store:write(MACHINE, TailKey.private_text(made))
      if ok == nil then return nil, why2 end
      self.machine = made
    else
      local parsed, why2 = TailKey.parse_private(text)
      if parsed == nil then return nil, Failure.within(why2, "tailnet: the stored machine key") end
      self.machine = parsed
    end
    local node_text, why3 = self.store:read(NODE)
    if node_text == nil then return nil, why3 end
    local url, why4 = self.store:read(CONTROL_URL)
    if url == nil then return nil, why4 end
    -- A node key is the registration of one control server: another
    -- server, or an ephemeral node, which control forgets, starts anew.
    if node_text ~= false and url == self.control_url and self.options.ephemeral ~= true then
      local parsed, why5 = TailKey.parse_private(node_text)
      if parsed == nil then return nil, Failure.within(why5, "tailnet: the stored node key") end
      self.node_key = parsed
      self.enrolled = true
    else
      self.node_key = TailKey.generate()
      self.enrolled = false
    end
    self.disco = TailKey.generate()
    return true
  end

  --- Internal: connects to control and registers the node key, by
  --- `deadline` (nil for none); the register that waits for a person to
  --- visit a login URL waits until `person_deadline`.
  function login(self, deadline?: integer, person_deadline?: integer): (true) | (nil, Failure)
    local client, why = self.connect({ url = self.control_url, machine = self.machine!,
      control_key = self.options.control_key, timeout_ns = left(deadline) })
    if client == nil then return nil, why end
    local old_node: Key.Public? = nil
    local function register(followup?: string): (Control.Registration) | (nil, Failure)
      return client:register({
        node = self.node_key!, old_node = old_node, hostname = self.hostname, hostinfo = self:hostinfo(),
        followup = followup, ephemeral = self.options.ephemeral,
        auth_key = if self.enrolled then nil else self.auth_key end,
        timeout_ns = if followup ~= nil then left(person_deadline) else left(deadline) end,
      })
    end
    local reg, why2 = register()
    if reg ~= nil and reg.node_key_expired and self.device == nil then
      -- As Go does, a key control expired is replaced by a new one, which
      -- names the old, before WireGuard runs under it.
      old_node = self.node_key!.public
      self.node_key = TailKey.generate()
      self.enrolled = false
      reg, why2 = register()
    end
    if reg ~= nil and reg.auth_url ~= "" then
      local url = reg.auth_url
      local tell = self.options.on_login_url
      if tell ~= nil then
        tell(url)
      else
        self.log("to add this node to the tailnet, visit " .. url)
      end
      reg, why2 = register(url)
    end
    if reg == nil then
      local _, _ = client:close()
      return nil, why2!
    end
    if reg.node_key_expired then
      local _, _ = client:close()
      return nil, Failure.new("tailnet: control says the node key has expired")
    end
    if not self.enrolled and self.options.ephemeral ~= true then
      local ok, why3 = self.store:write(NODE, TailKey.private_text(self.node_key!))
      if ok ~= nil then ok, why3 = self.store:write(CONTROL_URL, self.control_url) end
      if ok == nil then
        local _, _ = client:close()
        return nil, why3!
      end
    end
    self.enrolled = true
    self.client = client
    return true
  end

  --- Internal: polls the map until the node closes, connecting again
  --- after each failure.
  function polling(self)
    local wait = RETRY_FIRST_NS
    while not self.closed do
      local client = self.client
      if client == nil then
        -- Control that never answers is left at LOGIN_WAIT_NS, and tried
        -- again; a person who must visit a login URL is waited for.
        local ok, why = self:login(Clock.monotonic_ns() + LOGIN_WAIT_NS)
        if ok == nil then
          if why.kind == "cancelled" or self.closed then return end
          self.log("connecting to control: " .. why.message)
        end
        client = self.client
      end
      if client ~= nil then
        local opts = self:map_options(nil, function(map: ControlMap.NetMap)
          wait = RETRY_FIRST_NS
          self:apply(map)
        end)
        local ok, why = client:poll(opts)
        local _, _ = client:close()
        self.client = nil
        if self.closed then return end
        if ok == nil then
          if why.kind == "cancelled" then return end
          self.log("the map poll ended: " .. why.message)
        end
      end
      local slept, _ = Clock.sleep(wait)
      if slept == nil then return end
      wait = math.min(wait * 2, RETRY_MOST_NS)
    end
  end

  --- Internal: tells control the endpoints and home region, once at a
  --- time, again where they changed meanwhile.
  function report(self)
    if self.reporting then
      self.report_again = true
      return
    end
    self.reporting = true
    self:spawn(function()
      repeat
        self.report_again = false
        local client = self.client
        if client ~= nil then
          local opts = self:map_options(Clock.seconds(30))
          local ok, why = client:update(opts)
          if ok == nil and why.kind ~= "cancelled" then
            self.log("telling control the endpoints: " .. why.message)
          end
        end
      until not self.report_again or self.closed
      self.reporting = false
    end)
  end

  --- Internal: a packet the stack sends.
  function outbound(self, packet: string)
    local header = Packet.parse(packet)
    if header ~= nil then NodeFilter.note_out(self.filter, header) end
    local device = self.device
    if device ~= nil then device:send(packet) end
  end

  --- Internal: a packet a peer sent, which WireGuard has already
  --- matched to the peer's AllowedIPs.
  function inbound(self, packet: string)
    local header = Packet.parse(packet)
    if header == nil or not NodeFilter.allows_in(self.filter, header) then return end
    local stack = self.stack
    if stack ~= nil then stack:input(packet) end
  end

  --- Internal: has `listener` listen on `stack`, and notes the address
  --- its connections name.
  function bind(self, listener: Listener, stack: Netstack.Stack)
    listener:bind(stack)
    local inner = listener.inner
    if inner ~= nil then self.owned[inner.address] = true end
  end

  --- Internal: makes the stack, the device and the socket, and runs them.
  function build(self, addresses: {string}): (true) | (nil, Failure)
    local stack, why = Netstack.new({
      addresses = addresses,
      output = function(packet: string) self:outbound(packet) end,
    })
    if stack == nil then return nil, why end
    local device = Wireguard.new({
      secret = self.node_key!, under_load = self.options.under_load,
      send = function(datagram: string, public?: string, endpoint?: string)
        local sock = self.sock
        -- A cookie reply names no peer, only where the handshake came from.
        if sock ~= nil then local _ = sock:send(datagram, public, endpoint) end
      end,
      deliver = function(packet: string, _public: string) self:inbound(packet) end,
    })
    local derp_http = self.options.derp_http
    if derp_http == nil then
      derp_http = env_bool("TS_DEBUG_USE_DERP_HTTP")
      if derp_http then
        self.log("WARNING: TS_DEBUG_USE_DERP_HTTP is set: DERP goes over plain HTTP, unencrypted and " ..
            "unauthenticated; unset it outside a development setup")
      end
    end
    local sock, why2 = self.make_sock({
      node = self.node_key!, disco = self.disco!, port = self.options.port, derp_http = derp_http,
      receive = function(datagram: string, endpoint: string, _public?: string)
        device:receive(datagram, endpoint)
      end,
      on_endpoints = function(endpoints: {Magicsock.Endpoint})
        local copy: mut {Control.Endpoint} = {}
        for i, e in ipairs(endpoints) do
          copy[i] = { addr = e.addr, type = e.type }
        end
        self.endpoints = copy
        self:report()
      end,
      on_home_derp = function(region: integer)
        self.home_derp = region
        self:report()
      end,
    })
    if sock == nil then
      stack:close()
      device:close()
      return nil, Failure.within(why2, "tailnet: the socket")
    end
    self.stack, self.device, self.sock = stack, device, sock
    self:spawn(function() stack:run() end)
    self:spawn(function() device:run() end)
    self:spawn(function() sock:run() end)
    for listener in pairs(self.listeners) do
      self:bind(listener, stack)
    end
    return true
  end

  --- Internal: takes a network map.
  function apply(self, map: ControlMap.NetMap)
    if self.closed then return end
    if self.stack == nil then
      local addresses: mut {string} = {}
      for _, prefix in ipairs(map.self.addresses) do
        addresses[#addresses + 1] = bare(prefix)
      end
      -- A map before control has numbered the node (awaiting approval) waits.
      if #addresses == 0 then return end
      local ok, why = self:build(addresses)
      if ok == nil then
        self.failure = why
        self.log("starting the data plane: " .. why.message)
        self:close()
        return
      end
    end
    self.map = map
    self.filter = NodeFilter.renew(self.filter, map.packet_filter)
    local by_address: mut {string: ControlMap.Node} = {}
    for _, n in ipairs({ map.self, table.unpack(map.peers) }) do
      for _, prefix in ipairs(n.addresses) do
        local bytes = Packet.address(bare(prefix))
        if bytes ~= nil then by_address[bytes] = n end
      end
    end
    self.by_address = by_address
    local sock = assert(self.sock)
    local derp_map = map.derp_map
    if derp_map ~= nil then
      local text = assert(Json.encode(derp_map))
      if text ~= self.derp_text then
        local read, why = Derp.map(derp_map)
        if read ~= nil then
          self.derp_text = text
          sock:set_derp_map(read)
        else
          self.log("the DERP map: " .. why.message)
        end
      end
    end
    local device = assert(self.device)
    local client = self.client
    local version = if client ~= nil then client.version else Control.CAPABILITY_VERSION end
    local wanted: mut {string: boolean} = {}
    local peers: mut {SockPeer} = {}
    for _, p in ipairs(map.peers) do
      if p.key ~= "" and not p.expired then
        -- Hybrid handshakes take both sides at 152 or past: control
        -- tells each side the other's version.
        local hybrid = version >= HYBRID_VERSION and p.cap >= HYBRID_VERSION and p.cap_map[DISABLE_HYBRID] == nil
        local signature = table.concat(p.addresses, ",") .. (if hybrid then " hybrid" else "" end)
        wanted[p.key] = true
        if self.configured[p.key] ~= signature then
          local ok, why = device:set_peer(p.key, { allowed_ips = p.addresses, hybrid = hybrid })
          if ok ~= nil then
            self.configured[p.key] = signature
          else
            self.log("peer " .. p.name .. ": " .. why.message)
          end
        end
        peers[#peers + 1] = { public = p.key, disco = p.disco_key, endpoints = p.endpoints, home_derp = p.home_derp }
      end
    end
    for public in pairs(self.configured) do
      if wanted[public] == nil then
        device:remove_peer(public)
        self.configured[public] = nil
      end
    end
    sock:set_peers(peers)
    self.ready:wake()
  end

  --- Connects to control, registers, and runs the node's tasks in the
  --- caller's run, returning once the first network map has given the
  --- node its addresses: true, or nil and a [`Failure`] where control
  --- cannot be reached, refuses the registration, or `timeout_ns`
  --- passes first (no limit where nil: a login URL waits on a person).
  --- Runs in a task of [`Poll.run`]; the run goes on until [`close`].
  --- Where it fails before control has registered the node, `up` may be
  --- called again; where it fails after (no first map in time), the
  --- node is closed.
  function up(self, timeout_ns?: integer): (true) | (nil, Failure)
    if not Poll.in_task() then error("tailnet: up runs in a task of Poll.run", 2) end
    Poll.checked_ns(timeout_ns, "tailnet", "timeout_ns", 2)
    if self.closed then return nil, Failure.new("tailnet: the node is closed") end
    if self.started then return nil, Failure.new("tailnet: the node is already up") end
    self.started = true
    local deadline: integer? = nil
    if timeout_ns ~= nil then deadline = Clock.monotonic_ns() + timeout_ns end
    local loaded, why = self:load()
    if loaded == nil then
      self.started = false
      return nil, why
    end
    local ok, why2 = self:login(deadline, deadline)
    if ok == nil then
      self.started = false
      return nil, why2
    end
    self:spawn(function() self:polling() end)
    while self.stack == nil do
      if self.closed then return nil, self.failure or Failure.new("tailnet: the node is closed") end
      local waited, why3 = self.ready:wait(left(deadline))
      if waited == nil then
        -- Half up is no state to leave: the map poll would go on.
        self:close()
        return nil, why3
      end
    end
    return true
  end

  --- The node's tailnet addresses, IPv4 first as control lists them
  --- (`100.101.102.103`, `fd7a:115c:a1e0::1`); none before it is up.
  function addresses(self): {string}
    local out: mut {string} = {}
    local map = self.map
    if map == nil then return out end
    for _, prefix in ipairs(map.self.addresses) do
      out[#out + 1] = bare(prefix)
    end
    return out
  end

  --- The last network map control sent; nil before the first.
  function netmap(self): ControlMap.NetMap?
    return self.map
  end

  --- The ts.net names control lets this node get certificates for (the
  --- map's `CertDomains`, `host.tailnet.ts.net`): none before the node
  --- is up, or where the tailnet has HTTPS certificates off.
  function cert_domains(self): {string}
    local map = self.map
    if map == nil then return {} end
    return Cert.domains(map.dns)
  end

  --- The certificate of one of the node's ts.net names, for
  --- [`Net.ServeSpec.tls`] (or [`Web.serve`]'s `tls`) beside a
  --- listener of [`listen`] in `listening`, as tsnet's ListenTLS. The
  --- name is the map's, so the node is up before the server's first
  --- load: in the app's lifespan, which runs first.
  ---
  ---     local node = Tailnet.new{ hostname = "wiki", state = "/var/lib/wiki/tailnet" }
  ---     local app = Web.app{
  ---       routes = routes,
  ---       lifespan = function(): function()
  ---         assert(node:up())
  ---         return function() node:close() end
  ---       end,
  ---     }
  ---     assert(Web.serve(app, { listening = { node:listen(443) }, tls = node:certs({ ca_classical = true }) }))
  ---
  --- Each load serves the one kept in `opts.dir` while it is valid, and
  --- otherwise has Let's Encrypt issue one by dns-01, whose TXT record
  --- control publishes for the node; the server that holds it renews
  --- it. A load fails, saying what to do, where the node is not up, the
  --- tailnet gives it no name to certify (HTTPS certificates off), or
  --- there is no directory to keep it in.
  -- TODO: a wildcard certificate (`*.<name>`), which tailscaled gets
  -- where the map grants the dns-subdomain-resolve capability; waits on
  -- a caller that serves a node's subdomains.
  function certs(self, opts?: CertOptions): Tls.Certs
    local o: CertOptions = opts or {}
    Poll.checked_ns(o.settle_ns, "tailnet", "opts.settle_ns", 2)
    local lets_encrypt = o.directory == nil or o.directory == Acme.LETS_ENCRYPT or
      o.directory == Acme.LETS_ENCRYPT_STAGING
    if lets_encrypt and o.ca_classical ~= true then
      error("tailnet: Let's Encrypt offers no hybrid ML-KEM key exchange yet, so certs reaches it " ..
          "only with opts.ca_classical = true (the request for the certificate goes classical; " ..
          "what the server serves keeps to opts.classical)", 2)
    end
    -- One issuer per name: a renamed node (another CertDomains) gets
    -- another, kept in its own directory.
    local issuers: mut {string: Acme.Auto} = {}
    return Tls.certs(function(min_validity_ns?: integer): {Tls.Pair}?, string
      if self.map == nil then
        return nil, "tailnet: the node is not up: certs reads its name from the map, so bring it up first " ..
          "(node:up() in the app's lifespan)"
      end
      local domains = self:cert_domains()
      if #domains == 0 then
        return nil, "tailnet: control gives this node no name to certify: turn on MagicDNS and " ..
          "HTTPS Certificates in the tailnet's DNS settings"
      end
      local domain = o.domain or domains[1]!
      local listed = false
      for _, d in ipairs(domains) do
        if d == domain then listed = true end
      end
      if not listed then
        return nil, ("tailnet: %s is none of the node's names to certify: %s"):format(domain,
          table.concat(domains, ", "))
      end
      local auto = issuers[domain]
      if auto == nil then
        local dir = o.dir
        local state = self.options.state
        if dir == nil and state is string then dir = state .. "/certs/" .. domain end
        if dir == nil then
          return nil, "tailnet: certs needs opts.dir to keep the certificate in: the node's state is no directory"
        end
        auto = Cert.auto({
          domain = domain, dir = dir, settle_ns = o.settle_ns, directory = o.directory, classical = o.ca_classical,
          key = o.key, request = o.request, pause = o.pause,
          set_dns = function(name: string, value: string): (true) | (nil, Failure)
            local client, node = self.client, self.node_key
            if client == nil or node == nil then
              return nil, Failure.new("tailnet: the node has no connection to control to publish " .. name ..
                  " (it is reconnecting); the next try may")
            end
            return client:set_dns(node.public, name, "TXT", value, SET_DNS_NS)
          end,
        })
        issuers[domain] = auto
      end
      return auto.source(min_validity_ns)
    end, { alpn = o.alpn, classical = o.classical, clients = o.clients })
  end

  --- Datagrams this node dropped, unsent, to keep to the rate each DERP
  --- region's server set, by region id ([`cosmic.tailnet.magicsock.Socket.derp_drops`]); none
  --- before the node is up.
  function derp_drops(self): {integer: integer}
    local sock = self.sock
    if sock == nil then return {} end
    return sock:derp_drops()
  end

  --- Listens for TCP connections at `port` (1 to 65535) on each of the
  --- node's addresses: an acceptor for [`Net.ServeSpec.listening`], usable
  --- before the node is up (it takes connections from then). Nil and a
  --- [`Failure`] where the node is up and the port is taken.
  function listen(self, port: integer, opts?: Netstack.ListenOptions): (Listener) | (nil, Failure)
    if math.type(port) ~= "integer" or port < 1 or port > 65535 then
      error("tailnet: a port to listen at is from 1 to 65535", 2)
    end
    if self.closed then return nil, Failure.new("tailnet: the node is closed") end
    local listener: Listener = {
      address = Net.tcp("0.0.0.0", port), ready = self.ready,
      gone = function(): boolean return self.closed end,
      open_set = self.listeners, port = port, options = opts, inner = nil,
      failure = nil, open = true,
    }
    local stack = self.stack
    if stack ~= nil then
      self:bind(listener, stack)
      local failure = listener.failure
      if failure ~= nil then return nil, failure end
    end
    self.listeners[listener] = true
    return listener
  end

  --- The address of `name`, a MagicDNS name of the map (`db.example.ts.net`,
  --- a final dot or not, any case, or `db`, a name of one label, under
  --- the node's own MagicDNS suffix alone, as Go resolves it), or of a
  --- numeric address as it is: IPv4 where the node has an IPv4 address.
  --- Nil where the map names none.
  function lookup(self, name: string): string?
    if host_of(name) ~= nil and name:find("]", 1, true) == nil then return name end
    local map = self.map
    if map == nil then return nil end
    local wanted = name:lower():gsub("%.$", "")
    if wanted == "" then return nil end
    if wanted:find(".", 1, true) == nil then
      -- Go's MagicDNSSuffix: the node's own name past its first label.
      local own = map.self.name:lower():gsub("^%.+", ""):gsub("%.+$", "")
      local suffix = own:match("^[^.]+%.(.+)$") or own
      if suffix == "" then return nil end
      wanted = wanted .. "." .. suffix
    end
    for _, n in ipairs({ map.self, table.unpack(map.peers) }) do
      local full = n.name:lower():gsub("%.$", "")
      if wanted == full then
        local fallback: string? = nil
        for _, prefix in ipairs(n.addresses) do
          local address = bare(prefix)
          local bytes = Packet.address(address)
          if bytes ~= nil and #bytes == 4 then return address end
          fallback = fallback or address
        end
        return fallback
      end
    end
    return nil
  end

  --- Connects to `host` at `port` over the tailnet: `host` is a numeric
  --- address or a MagicDNS name of the map ([`lookup`]). Waits for the
  --- handshake as long as `opts.timeout_ns`. Nil and a [`Failure`] where
  --- the node is not up, the name is no node's, or the connection fails.
  function dial(self, host: string, port: integer, opts?: Netstack.DialOptions): (Net.Conn) | (nil, Failure)
    local stack = self.stack
    if stack == nil or self.closed then return nil, Failure.new("tailnet: the node is not up") end
    local address = self:lookup(host)
    if address == nil then
      return nil, Failure.new("tailnet: no node of the tailnet is named " .. host)
    end
    return stack:dial(address, port, opts)
  end

  --- Binds a UDP socket at `port` (0 for one the stack chooses) on the
  --- node's addresses. Nil and a [`Failure`] where the node is not up or
  --- the port is taken.
  function datagram(self, port: integer): (Netstack.Datagram) | (nil, Failure)
    local stack = self.stack
    if stack == nil or self.closed then return nil, Failure.new("tailnet: the node is not up") end
    return stack:datagram(port)
  end

  --- Who `address` is on the tailnet (`100.101.102.103`, with a port or
  --- not, IPv6 in brackets with one), by the node's own map: the node,
  --- its user (`tagged-devices` for a tagged node), and the capabilities
  --- the policy grants it on this node. False where no node of the map
  --- has it; nil and a [`Failure`] where the map has no profile of the
  --- user of a node that is not tagged, as Go's WhoIs fails.
  function whois(self, address: string): (Tailscale.WhoIs | false) | (nil, Failure)
    local host = host_of(address)
    local map = self.map
    if host == nil or map == nil then return false end
    local bytes = assert(Packet.address(host))
    local n = self.by_address[bytes]
    if n == nil then return false end
    local addresses: mut {string} = {}
    local here: string? = nil
    for _, prefix in ipairs(n.addresses) do
      addresses[#addresses + 1] = bare(prefix)
    end
    for _, prefix in ipairs(map.self.addresses) do
      local own = Packet.address(bare(prefix))
      if own ~= nil and #own == #bytes then here = own end
    end
    local os = n.hostinfo["OS"]
    local tagged = #n.tags > 0
    local user: Tailscale.User
    local profile = map.user_profiles[n.user]
    if tagged then
      user = { id = n.user, login_name = "tagged-devices", display_name = "Tagged Devices" }
    elseif profile ~= nil then
      user = {
        id = profile.id, login_name = profile.login_name, display_name = profile.display_name,
        picture_url = if profile.profile_pic_url ~= "" then profile.profile_pic_url else nil end,
      }
    else
      return nil, Failure.new("tailnet: no user profile of user " .. tostring(n.user) .. ", of node " .. n.name)
    end
    return {
      node = {
        id = n.id, stable_id = n.stable_id, name = (n.name:gsub("%.$", "")), host_name = n.hostname,
        os = if os is string then os else "" end, user_id = n.user, addresses = addresses, tags = n.tags,
      },
      user = user, tagged = tagged,
      caps = if here ~= nil then NodeFilter.caps(self.filter, bytes, here) else {} end,
      own = n.id == map.self.id,
    }
  end

  --- Whether `address`, a connection's listener ([`Net.Conn`]'s,
  --- [`Web.Request`]'s `raw.listener`), says one of the node's own
  --- listeners took it: what [`Web.tailnet`] asks before it asks
  --- [`whois`]. The table itself counts, not the address it names: a
  --- socket of the system's listening at the same address (a tailscaled
  --- of another tailnet numbered alike) is not the node's.
  function owns(self, address: Net.Address): boolean
    return self.owned[address] == true
  end

  --- Leaves the tailnet: ends the node's tasks, closes its listeners and
  --- connections and the connection to control. Safe to call more than
  --- once. An ephemeral node is removed by control once it sees it gone.
  function close(self)
    if self.closed then return end
    self.closed = true
    local open: mut {Listener} = {}
    for listener in pairs(self.listeners) do
      open[#open + 1] = listener
    end
    for _, listener in ipairs(open) do
      local _, _ = listener:close()
    end
    local client = self.client
    if client ~= nil then
      local _, _ = client:close()
    end
    local stack, device, sock = self.stack, self.device, self.sock
    if stack ~= nil then stack:close() end
    if device ~= nil then device:close() end
    if sock ~= nil then sock:close() end
    local running: mut {Poll.Task} = {}
    for task in pairs(self.tasks) do
      running[#running + 1] = task
    end
    for _, task in ipairs(running) do
      task:cancel()
    end
    self.ready:wake()
  end

  function __close(self)
    self:close()
  end
end

local record Tailnet
  --- What a node keeps between runs: see [`cosmic.tailnet.store`].
  type State = Store.State
  --- Who an address of the tailnet is: [`cosmic.tailscale.WhoIs`], the
  --- shape tailscaled's whois has, so [`Web.tailnet`] reads either.
  type WhoIs = Tailscale.WhoIs
  --- What [`Sock`] carries datagrams by: see [`cosmic.tailnet.magicsock`].
  type SockPeer = SockPeer
  type SockEndpoint = Magicsock.Endpoint
  type SockOptions = SockOptions
  type Sock = Sock
  type Options = Options
  type CertOptions = CertOptions
  type Node = Node
  type Listener = Listener
  --- Tasks waiting on a node: internal.
  type Waiters = Waiters
end

--- A node as `opts` says, which does nothing until [`Node.up`]: it may
--- be made outside a run. Raises for a node with no `state` that is not
--- ephemeral.
function Tailnet.new(opts: Options): Node
  local state = opts.state
  local store: Store.State
  if state == nil then
    if opts.ephemeral ~= true then
      error("tailnet: a node that is not ephemeral needs state to keep its keys in", 2)
    end
    store = Store.memory()
  elseif state is string then
    store = Store.dir(state)
  else
    store = state
  end
  local auth_key = opts.auth_key or Env.get("TS_AUTHKEY") or Env.get("TS_AUTH_KEY")
  if auth_key == "" then auth_key = nil end
  local url = opts.control_url or Env.get("TS_CONTROL_URL") or ""
  if url == "" then url = DEFAULT_CONTROL end
  return {
    options = opts, store = store, hostname = opts.hostname or "cosmic", control_url = url, auth_key = auth_key,
    log = opts.log or to_stderr, connect = opts.control or Control.connect, make_sock = opts.sock or new_magicsock,
    machine = nil, node_key = nil, disco = nil, enrolled = false, client = nil, map = nil, stack = nil,
    device = nil, sock = nil, filter = NodeFilter.new({}), configured = {}, by_address = {}, derp_text = "",
    endpoints = {}, home_derp = 0, reporting = false, report_again = false, listeners = {},
    owned = setmetatable({}, { __mode = "k" }), tasks = {},
    ready = { set = {} }, failure = nil, closed = false, started = false,
  }
end

--- A node as `opts` says, brought up ([`Node.up`]) in the caller's run,
--- waiting at most `timeout_ns` (no limit where nil): nil and a
--- [`Failure`] where it does not come up, the node closed. Runs in a
--- task of [`Poll.run`].
function Tailnet.start(opts: Options, timeout_ns?: integer): (Node) | (nil, Failure)
  if not Poll.in_task() then error("tailnet: start runs in a task of Poll.run", 2) end
  local node = Tailnet.new(opts)
  local ok, why = node:up(timeout_ns)
  if ok == nil then
    node:close()
    return nil, why
  end
  return node
end

return Tailnet
