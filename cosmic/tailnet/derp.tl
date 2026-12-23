--- A client of DERP, the relay Tailscale nodes fall back on when no
--- direct path joins them: each node keeps a connection to a DERP
--- server, and the server passes each packet sent there to the node
--- whose 32-byte X25519 public key it is addressed to. What is relayed
--- is already sealed end to end (WireGuard packets and disco messages),
--- so the server sees only who talks to whom.
---
---     Poll.run(function()
---       local secret = Key.generate("x25519")
---       local client <close> = assert(Derp.connect("https://derp.example.com", secret))
---       assert(client:send(peer_public, packet))
---       while true do
---         local message = assert(client:receive())
---         if message.kind == "packet" then handle(message.source, message.data) end
---       end
---     end)
---
--- [`Derp.connect`] dials the server over TLS, asks for `/derp` with
--- `Upgrade: DERP`, and logs in: the server sends its public key, and
--- the client its own with a ClientInfo sealed to the server with NaCl
--- box. [`Derp.client`] does the same over a stream already open.
---
--- A client is used from tasks of [`Poll.run`]: one task calls
--- [`Client.receive`] in a loop, and any task may send at the same
--- time; sends are written one frame at a time, in the order they
--- began. `receive` answers a server's ping with a pong itself. A
--- failure other than a cancel is every later call's too: a caller then
--- connects again.
---
--- [`Derp.map`] reads the DERP map a control server sends
--- (tailcfg.DERPMap), whose regions and nodes say where the servers
--- are.
---
--- The protocol is Tailscale's, version 2 (derp/derp.go in its tree).
--- @public

local Cipher = require("cosmic.cipher")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local DerpWire = require("internal.cosmic.derp_wire")
local Exchange = require("cosmic.tailnet.exchange")
local Failure = require("cosmic.failure")
local Ip = require("internal.cosmic.ip")
local Json = require("cosmic.json")
local Key = require("cosmic.key")
local Message = require("cosmic.http.message")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Shape = require("cosmic.shape")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")
local Tls = require("cosmic.tls")
local Url = require("cosmic.url")

local HEAD_BYTES <const> = DerpWire.HEAD_BYTES
local KEY_BYTES <const> = DerpWire.KEY_BYTES
local MAX_PACKET <const> = 64 * 1024
--- How long looking a server up and connecting may take together, then
--- each wait to secure and log in; and how long after the upgrade's
--- request a read of its answer may begin.
local CONNECT_NS <const> = Clock.seconds(10)
--- How long the addresses a node gives are dialed alone, before those
--- its host name was looked up for beside them: enough to connect and
--- secure to a far server, so a working one is not dialed twice.
local GIVEN_FIRST_NS <const> = Clock.seconds(1)
--- The port of a server in the clear, `derper -dev`'s, where the map
--- gives none.
local HTTP_PORT <const> = 3340

--- A connection to a DERP server, logged in.
local class Client
  --- This client's 32-byte public key: what peers send to.
  public: string
  --- The server's 32-byte public key.
  server_key: string
  --- The numeric address of this end of the connection, where
  --- [`Derp.connect`] dialed it; nil over a stream given.
  mut local_host?: string
  --- Internal: the stream to the server, read and written. No caller
  --- reads or writes this or any field below.
  reader: Stream.Reader
  --- Internal: the stream written.
  writer: Stream.Writer
  --- Internal: the closers of the stream, run once by `close`.
  closer: function(): (true) | (nil, Failure)
  --- Internal: the frames of `reader`.
  frames: DerpWire.Frames
  --- Internal: the box key shared with the server.
  box_key: string
  --- Internal: whether a task is writing a frame.
  mut writing: boolean
  --- Internal: where tasks wait to write, made once one has to.
  mut turn?: Poll.Notifier
  --- Internal: runs as `write` leaves, however it leaves: a task
  --- killed in the middle of a frame breaks the connection.
  mut written?: Defer
  --- Internal: the failure every later call returns.
  mut failed?: Failure
  --- Internal: a ping read whose pong is not yet written, returned
  --- once it is.
  mut ping_held?: DerpWire.Received
  --- Internal: whether `close` has run.
  mut closed: boolean
  --- Internal: the server's rate, bytes a second; 0 for none.
  mut rate: integer
  --- Internal: the server's burst, bytes.
  mut burst: integer
  --- Internal: the bytes the server's bucket holds, as of `filled_ns`.
  mut tokens: number
  --- Internal: when `tokens` was counted, [`Clock.monotonic_ns`].
  mut filled_ns: integer
  --- Internal: how many packets the server's rate has dropped.
  mut dropped: integer

  --- Internal: writes `bytes`, one frame or more, whole, after any frame
  --- another task is writing. A write that fails, or a task killed in
  --- it, may have cut a frame short, after which the server would read
  --- the rest as frames of their own; so it fails every later call, as
  --- Go's bufio.Writer keeps its error. A wait for another task's write
  --- that times out or is cancelled writes nothing and leaves the client
  --- usable. No caller calls it.
  function write(self, bytes: string): (true) | (nil, Failure)
    while true do
      if self.closed then return nil, Failure.new("derp: the client is closed") end
      local failed = self.failed
      if failed ~= nil then return nil, failed end
      if not self.writing then break end
      local turn = self.turn
      if turn == nil then
        turn = Poll.notifier()
        self.turn = turn
      end
      local ok, why = turn:wait()
      if not ok then return nil, why end
    end
    self.writing = true
    local _ <close> = self.written!
    local ok, why = self.writer:write(bytes)
    if not ok then
      local broken = Failure.new("derp: writing a frame failed, which ends the connection: " .. tostring(why))
      self.failed = broken
      self.writing = false
      return nil, broken
    end
    self.writing = false
    return true
  end

  --- Internal: whether the server's rate lets `bytes` more go now. No
  --- caller calls it.
  function allowed(self, bytes: integer): boolean
    if self.rate <= 0 then return true end
    local now = Clock.monotonic_ns()
    local filled = self.tokens + (now - self.filled_ns) / 1e9 * self.rate
    self.tokens = math.min(filled, self.burst + 0.0)
    self.filled_ns = now
    if self.tokens < bytes then return false end
    self.tokens = self.tokens - bytes
    return true
  end

  --- Sends `packet` to the client whose 32-byte public key is `dst`.
  --- True once it is written, and true too where the server's rate
  --- ([`Received.rate`]) drops it, as Tailscale's client does; such a
  --- drop is counted in [`Client.drops`]. Nil
  --- and a [`Failure`] for a packet past [`Derp.MAX_PACKET`] bytes,
  --- or a failed write. A `dst` that is not 32 bytes raises.
  function send(self, dst: string, packet: string): (true) | (nil, Failure)
    if #dst ~= KEY_BYTES then error("derp: dst must be a 32-byte public key", 2) end
    if #packet > MAX_PACKET then
      return nil, Failure.new(("derp: a packet of %s is past the most, %d"):format(String.counted(#packet, "byte"),
        MAX_PACKET))
    end
    if not self:allowed(HEAD_BYTES + KEY_BYTES + #packet) then
      self.dropped = self.dropped + 1
      return true
    end
    return self:write(DerpWire.frame(DerpWire.SEND_PACKET, dst .. packet))
  end

  --- Sends each `{dst, packet}` of `packets`, as [`Client.send`] does,
  --- in one write: what a busy sender has queued goes out together, as
  --- Go's buffered writer flushes it. A packet past [`Derp.MAX_PACKET`],
  --- or past the server's rate, is dropped and counted in
  --- [`Client.drops`]. True unless the write failed; nil and a
  --- [`Failure`] then. A `dst` that is not 32 bytes raises before any
  --- packet is counted against the rate.
  function send_all(self, packets: {{string}}): (true) | (nil, Failure)
    for _, item in ipairs(packets) do
      if #item[1]! ~= KEY_BYTES then error("derp: dst must be a 32-byte public key", 2) end
    end
    local frames: mut {string} = {}
    for _, item in ipairs(packets) do
      local dst, packet = item[1]!, item[2]!
      if #packet <= MAX_PACKET and self:allowed(HEAD_BYTES + KEY_BYTES + #packet) then
        frames[#frames + 1] = DerpWire.frame(DerpWire.SEND_PACKET, dst .. packet)
      else
        self.dropped = self.dropped + 1
      end
    end
    if #frames == 0 then return true end
    return self:write(table.concat(frames))
  end

  --- How many packets [`Client.send`] and [`Client.send_all`] have
  --- dropped, too long or past the server's rate: a server that sets a rate too low to carry anything shows here.
  function drops(self): integer
    return self.dropped
  end

  --- Sends a ping of 8 bytes `data`, which the server returns in a
  --- `pong`. Other lengths raise.
  function ping(self, data: string): (true) | (nil, Failure)
    if #data ~= 8 then error("derp: a ping's data must be 8 bytes", 2) end
    return self:write(DerpWire.frame(DerpWire.PING, data))
  end

  --- Tells the server whether this is the client's home server, for
  --- its statistics.
  function note_preferred(self, preferred: boolean): (true) | (nil, Failure)
    return self:write(DerpWire.frame(DerpWire.NOTE_PREFERRED, if preferred then "\1" else "\0" end))
  end

  --- The next message the server sends, waiting for it: a packet, or
  --- one that says something of the connection or a peer. A frame of
  --- a type this client does not know is passed over, as the protocol
  --- has it. A `ping` is answered with a `pong` before it is returned.
  --- Nil and a [`Failure`] of kind "cancelled" consumes nothing and
  --- leaves the client usable; any other failure (the connection ended
  --- or went [`Derp.DEAD_NS`] without a frame, a malformed frame, a
  --- write that failed) is every later call's. One task receives at a
  --- time.
  function receive(self): (DerpWire.Received) | (nil, Failure)
    if self.closed then return nil, Failure.new("derp: the client is closed") end
    local failed = self.failed
    if failed ~= nil then return nil, failed end
    local held = self.ping_held
    if held ~= nil then
      local ok, unsent = self:write(DerpWire.frame(DerpWire.PONG, assert(held.data)))
      if not ok then return nil, unsent end
      self.ping_held = nil
      return held
    end
    while true do
      local frame, why = self.frames:next()
      if frame == nil then
        if why.kind ~= "cancelled" then self.failed = why end
        return nil, why
      end
      if frame == false then
        local ended = Failure.new("derp: the server closed the connection")
        self.failed = ended
        return nil, ended
      end
      local message, bad = DerpWire.decode(frame, self.box_key)
      if message == nil then
        self.failed = bad
        return nil, bad
      end
      if message is DerpWire.Received then
        if message.kind == "ping" then
          local ok, unsent = self:write(DerpWire.frame(DerpWire.PONG, assert(message.data)))
          if not ok then
            -- Kept, so the next call answers it and returns it.
            self.ping_held = message
            return nil, unsent
          end
        elseif message.kind == "server_info" then
          self.rate, self.burst = assert(message.rate), assert(message.burst)
          self.tokens, self.filled_ns = self.burst + 0.0, Clock.monotonic_ns()
        end
        return message
      end
    end
  end

  --- Closes the connection. A task waiting in `receive` then fails.
  --- Safe to call more than once.
  function close(self): (true) | (nil, Failure)
    if self.closed then return true end
    self.closed = true
    local turn = self.turn
    if turn ~= nil then turn:notify_all() end
    return self.closer()
  end

  function __close(self)
    local _, _ = self:close()
  end
end

local record Derp
  --- The kinds of message [`Client.receive`] returns.
  type Kind = DerpWire.Kind
  --- What the server sent, as [`Client.receive`] returns it.
  type Received = DerpWire.Received
  --- A connection to a DERP server, logged in, returned by
  --- [`Derp.connect`] and [`Derp.client`]. A class, so a `<close>` local
  --- holds one.
  type Client = Client

  --- What [`Derp.connect`] and [`Derp.client`] take.
  record Options
    --- The host the request names (`Host`). [`Derp.connect`] gives the
    --- host it dials; [`Derp.client`] sends "localhost" when nil.
    host?: string
    --- The server's 32-byte public key, when known (from
    --- [`Client.server_key`] of an earlier connection): the request then
    --- asks the server to skip its HTTP response (`Derp-Fast-Start`)
    --- and the login goes with it. The login still waits for the
    --- server's key frame, and fails where the key differs; Go's client
    --- returns without waiting.
    server_key?: string
    --- Tells the server, once logged in, that this is the client's home
    --- server ([`Client.note_preferred`]).
    preferred?: boolean
    --- Of [`Derp.connect`]: the TLS client to dial with, in place of one
    --- that trusts what [`cosmic.http`] does: a private CA's, say. A
    --- [`Node`] with `insecure_for_tests` or a `sha256-raw:` cert name
    --- makes its own.
    tls?: Tls.Client
    --- Of [`Derp.connect`] to a [`Node`]: dials it over plain HTTP, at
    --- port 3340 where its `derp_port` is 0, its certificate not asked
    --- for: `derper -dev`'s server. With a URL, whose scheme says which,
    --- it raises.
    http?: boolean
    --- Of [`Derp.connect`]: how a host is looked up, as [`Net.resolve`]
    --- takes it, for tests.
    resolve?: Net.ResolveOptions
  end

  --- One DERP server, as a [`Region`] lists it (tailcfg.DERPNode).
  record Node
    --- A name unique across regions ("1b"); no host name.
    name: string
    --- The id of its region.
    region_id: integer
    --- Its host name, to dial and to verify its certificate against.
    host_name: string
    --- The name its certificate holds, where it is not `host_name`; or
    --- `sha256-raw:` and the hex SHA-256 of a self-signed certificate.
    cert_name?: string
    --- An IPv4 address to dial in place of resolving `host_name` for
    --- one; nil or "" to resolve it; "none", or any other text that is
    --- no IPv4 address, to dial no IPv4.
    ipv4?: string
    --- An IPv6 address, as `ipv4` is for IPv4.
    ipv6?: string
    --- Its STUN port: 0 for 3478, -1 for none.
    stun_port: integer
    --- Whether it serves STUN alone, and no DERP.
    stun_only: boolean
    --- Its HTTPS port: 0 for 443.
    derp_port: integer
    --- Whether its certificate goes unverified: for tests alone.
    insecure_for_tests: boolean
    --- The address STUN is asked at in tests, where not the node's own.
    stun_test_ip?: string
    --- Whether it answers plain HTTP at port 80, for captive portal
    --- checks.
    can_port80: boolean
  end

  --- A region of DERP servers, meshed together, as a [`Map`] holds it
  --- (tailcfg.DERPRegion).
  record Region
    --- Its id: from 1; 900 to 999 are for servers of a tailnet's own.
    region_id: integer
    --- A short code: "nyc".
    region_code: string
    --- A long name: "New York City".
    region_name: string
    --- Where it is, roughly; 0 where not given.
    latitude: number
    --- Where it is, roughly; 0 where not given.
    longitude: number
    --- Whether a client keeps off it as a home, while connections there
    --- stay.
    avoid: boolean
    --- Whether a client neither measures its latency nor takes it as a
    --- home, but still reaches peers whose home it is.
    no_measure_no_home: boolean
    --- Its servers, the first the one to try first.
    nodes: {Node}
  end

  --- Changes to how a client picks its home region.
  record HomeParams
    --- By region id, what that region's latency is multiplied by when
    --- a home is picked: under 1 favours it, over 1 penalizes it.
    --- Nil for no change; empty sets every score back to 1.
    region_score?: {integer: number}
  end

  --- The DERP map (tailcfg.DERPMap). In a map response after the first,
  --- each field that is nil, `regions` too, is unchanged.
  record Map
    --- Changes to how a home is picked; nil for none.
    home_params?: HomeParams
    --- The regions by id. Ids need not be contiguous.
    regions?: {integer: Region}
    --- Whether Tailscale's own servers are left out, for only those of
    --- `regions`.
    omit_default_regions: boolean
  end

  --- The most bytes of a packet [`Client.send`] sends, 64 KiB.
  MAX_PACKET: integer
  --- How long a connection may go with nothing from the server before
  --- it is taken as dead: two of the server's keepalive spans of 60
  --- seconds.
  DEAD_NS: integer

  --- A `peer_gone` reason: the peer disconnected from this server.
  DISCONNECTED: integer
  --- A `peer_gone` reason: the server has no such peer.
  NOT_HERE: integer
end

Derp.MAX_PACKET = MAX_PACKET
Derp.DEAD_NS = Clock.seconds(120)
Derp.DISCONNECTED = DerpWire.DISCONNECTED
Derp.NOT_HERE = 0x01

-- TODO: send `Ideal-Node` when a node that is not its region's first is
-- dialed, and fall back to DERP over WebSocket behind proxies that refuse
-- `Upgrade: DERP`, once magicsock dials by region.
-- TODO: take the server's key from the meta certificate (CN "derpkey"
-- and the key's hex) of a TLS 1.3 chain for a fast start on the first
-- connection, once cosmic.tls returns a server's whole chain, not its leaf.
--- The request that upgrades a connection to DERP, or nil and why
--- `host` cannot be written in one.
local function upgrade_request(host: string, path: string, fast: boolean): (string) | (nil, Failure)
  local fields: mut {Message.Field} = {
    { name = "Host", value = host }, { name = "User-Agent", value = "cosmic" },
    { name = "Connection", value = "Upgrade" }, { name = "Upgrade", value = "DERP" },
  }
  if fast then fields[#fields + 1] = { name = "Derp-Fast-Start", value = "1" } end
  return Message.format_request({ method = "GET", target = path, fields = fields })
end

--- Reads the server's key frame from `frames`: its key, or nil and why.
local function server_key_of(frames: DerpWire.Frames): (string) | (nil, Failure)
  local frame, why = frames:next()
  if frame == nil then return nil, Failure.within(why, "derp: reading the server's key") end
  if frame == false then
    return nil, Failure.new("derp: the server closed the connection before its key")
  end
  local payload = frame.payload
  if frame.type ~= DerpWire.SERVER_KEY or #payload < #DerpWire.MAGIC + KEY_BYTES or payload:sub(1, #DerpWire.MAGIC) ~= DerpWire.MAGIC then
    return nil, Failure.new("derp: the server's greeting is not its key")
  end
  return payload:sub(#DerpWire.MAGIC + 1, #DerpWire.MAGIC + KEY_BYTES)
end

--- The key `secret` and the server of public key `server_key` seal
--- under, or nil and why: a key of low order shares none.
local function shared_key(secret: Key.Secret, server_key: string): (string) | (nil, Failure)
  local server, why = Key.public("x25519", server_key)
  if server == nil then return nil, why end
  return Cipher.box_key(secret, server)
end

--- [`Derp.client`] with the stream's closer, and the path asked for.
local function logged_in(reader: Stream.Reader, writer: Stream.Writer, closer: function(): (true) | (nil, Failure),
                         secret: Key.Secret, host: string, path: string,
                         opts: Derp.Options): (Derp.Client) | (nil, Failure)
  local known = opts.server_key
  if known ~= nil and #known ~= KEY_BYTES then error("derp: server_key must be 32 bytes", 3) end
  local request, unwritten = upgrade_request(host, path, known ~= nil)
  if request == nil then return nil, Failure.within(unwritten, "derp: the upgrade request") end
  local frames: DerpWire.Frames
  local server_key: string
  local box_key: string
  if known ~= nil then
    -- Fast start: the server sends no HTTP response, and its key frame
    -- comes after the login, which goes with the request.
    local shared, why = shared_key(secret, known)
    if shared == nil then return nil, why end
    box_key = shared
    local ok, unsent = writer:write(request .. DerpWire.frame(DerpWire.CLIENT_INFO, DerpWire.client_info(secret, shared)))
    if not ok then return nil, unsent end
    frames = DerpWire.frames(reader)
    local key, unread = server_key_of(frames)
    if key == nil then return nil, unread end
    if key ~= known then
      return nil, Failure.new("derp: the server's key is not the one given as server_key")
    end
    server_key = key
  else
    local answer, refused = Exchange.run(reader, writer, request, 101, CONNECT_NS)
    if answer == nil then return nil, Failure.within(refused, "derp") end
    frames = DerpWire.frames(reader, answer.rest)
    local key, unread = server_key_of(frames)
    if key == nil then return nil, unread end
    server_key = key
    local shared, why = shared_key(secret, key)
    if shared == nil then return nil, why end
    box_key = shared
    local sent, failed = writer:write(DerpWire.frame(DerpWire.CLIENT_INFO, DerpWire.client_info(secret, shared)))
    if not sent then return nil, failed end
  end
  local c: Client = {
    public = secret.public.bytes, server_key = server_key, local_host = nil, reader = reader, writer = writer, closer = closer,
    frames = frames, box_key = box_key, writing = false, turn = nil, written = nil, failed = nil, ping_held = nil,
    closed = false, rate = 0, burst = 0, tokens = 0.0, dropped = 0, filled_ns = 0,
  }
  c.written = Defer.new(function()
    if c.writing then
      -- Left in the middle of a write: a task killed there.
      c.writing = false
      if c.failed == nil then
        c.failed = Failure.new("derp: a task was killed while writing a frame")
      end
    end
    local turn = c.turn
    if turn == nil then return end
    -- A failure wakes every waiter, each to return it; else the next.
    if c.failed ~= nil then turn:notify_all() else turn:notify_one() end
  end)
  if opts.preferred == true then
    local ok, why = c:note_preferred(true)
    if not ok then return nil, why end
  end
  return c
end

--- Logs `secret`, an X25519 key, in to the DERP server at the other end
--- of a stream already open: sends the HTTP upgrade for `/derp` at
--- `opts.host`, reads the 101 and the server's key, and sends the
--- client's. It does not wait for the server's info, which
--- [`Client.receive`] returns first. The client owns both ends and
--- closes them. Nil and a [`Failure`] where the server refuses the
--- upgrade or its greeting is malformed; the ends are left open then.
--- Raises on an option of the wrong shape and on a key not X25519.
---
--- [`Derp.connect`] dials, then calls this; a test calls it over a
--- connection to a server of its own.
function Derp.client(reader: Stream.Reader, writer: Stream.Writer, secret: Key.Secret,
                     opts?: Derp.Options): (Derp.Client) | (nil, Failure)
  if secret.alg ~= "x25519" then error("derp: the secret must be an X25519 key", 2) end
  local o = opts or {}
  return logged_in(reader, writer, function(): (true) | (nil, Failure)
    local _, _ = writer:close()
    return reader:close()
  end, secret, o.host or "localhost", "/derp", o)
end

--- One family of addresses [`Derp.connect`] dials.
local record Slot
  --- The address, dialed as it is; nil to resolve the host.
  address?: string
  --- Of a host resolved: the family taken, "ipv4" or "ipv6"; nil for
  --- either.
  family?: string
end

--- Where [`Derp.connect`] dials, and how.
local record Target
  host: string
  port: integer
  path: string
  secure: boolean
  --- What is dialed, in turn.
  slots: mut {Slot}
  --- The name the server's certificate is verified against, where it
  --- is not `host`.
  mut cert_name?: string
  --- The SHA-256 of the certificate expected, hex, where its chain is
  --- not verified.
  mut cert_sha256?: string
  insecure: boolean
end

--- The target a URL, or a host with or without a port, names.
local function url_target(text: string): (Target) | (nil, Failure)
  local url = if text:find("://", 1, true) then text else "https://" .. text end
  local parts, why = Url.parse(url)
  if parts == nil then return nil, why end
  if parts.scheme ~= "https" and parts.scheme ~= "http" then
    return nil, Failure.new("derp: a server's URL is https or http, not " .. parts.scheme)
  end
  local secure = parts.scheme == "https"
  local path = if parts.path == "" or parts.path == "/" then "/derp" else parts.path end
  local query = parts.query
  if query ~= nil then path = path .. "?" .. query end
  return {
    host = parts.host, port = parts.port or (if secure then 443 else 80 end), insecure = false, path = path,
    secure = secure, slots = { {} },
  }
end

-- TODO: dial a node's IPv6 first where it is preferred, as Go's
-- dialNode does, once magicsock knows which family works; its IPv4 is
-- dialed first, and the two raced ([`Net.dial`]).
--- The target `node` names. Its `ipv4` and `ipv6` each say how that
--- family is dialed, as Go's dialNode reads them: empty or nil, by
--- resolving the host name; an address of the family, that address;
--- anything else ("none"), not at all. Where `http`, it is dialed in
--- the clear, and its cert name is not looked at.
local function node_target(node: Derp.Node, http: boolean): (Target) | (nil, Failure)
  local t: Target = {
    host = node.host_name, path = "/derp", secure = not http,
    port = if node.derp_port ~= 0 then node.derp_port elseif http then HTTP_PORT else 443 end,
    slots = {}, insecure = node.insecure_for_tests,
  }
  for _, name in ipairs({ "ipv4", "ipv6" }) do
    local given = if name == "ipv4" then node.ipv4 else node.ipv6 end
    if given == nil or given == "" then
      t.slots[#t.slots + 1] = { family = name }
    elseif (if name == "ipv4" then Ip.ipv4(given) else Ip.ipv6(given) end) ~= nil then
      t.slots[#t.slots + 1] = { address = given }
    end
  end
  if #t.slots == 0 then
    return nil, Failure.new("derp: node " .. node.name .. " has both IPv4 and IPv6 turned off")
  end
  local cert = node.cert_name
  if not http and cert ~= nil and cert ~= "" then
    local hash = cert:match("^sha256%-raw:(%x+)$")
    if hash ~= nil then
      t.cert_sha256 = hash:lower()
    else
      t.cert_name = cert
    end
  end
  return t
end

--- The TLS client that dials `t`, or nil and why.
local function tls_for(t: Target, given?: Tls.Client): (Tls.Client) | (nil, Failure)
  if t.insecure or t.cert_sha256 ~= nil then
    -- What a relay carries is sealed end to end (WireGuard, NaCl box)
    -- by classical key exchanges too, so a hybrid one here would add no
    -- quantum safety.
    return Tls.client({ verify = false, classical = true })
  end
  if given ~= nil then return given end
  return Tls.client({ classical = true })
end

--- The addresses `t` gives, in turn.
local function given_addresses(t: Target): {string}
  local addresses: mut {string} = {}
  for _, slot in ipairs(t.slots) do
    local address = slot.address
    if address ~= nil then addresses[#addresses + 1] = address end
  end
  return addresses
end

--- The addresses the host of `t` has, looked up as `resolve` says
--- within what is left to `deadline`, of each family `t` gives no
--- address of, or nil and why there is none.
local function looked_up(t: Target, resolve: Net.ResolveOptions?, deadline: integer): ({string}) | (nil, Failure)
  local how = resolve or {}
  local left_ns = math.max(deadline - Clock.monotonic_ns(), 0)
  local found, why = Net.resolve(t.host, {
    timeout_ns = math.min(how.timeout_ns or left_ns, left_ns), servers = how.servers, hosts_file = how.hosts_file,
    complete = how.complete })
  if found == nil then return nil, Failure.within(why, "resolving " .. t.host) end
  local addresses: mut {string} = {}
  for _, slot in ipairs(t.slots) do
    for _, resolved in ipairs(found) do
      if slot.address == nil and (slot.family == nil or resolved.family == slot.family) then
        addresses[#addresses + 1] = resolved.address
      end
    end
  end
  if #addresses == 0 then return nil, Failure.new(t.host .. " has no address") end
  return addresses
end

--- Two dials of one server, of which the first to connect is kept. As
--- the scope that holds it ends, by a kill too, it cancels the tasks
--- still dialing and closes a connection no one took.
local class Race
  mut tasks: {Poll.Task}
  mut conn?: Net.Conn
  mut over: boolean

  --- Takes `conn`, or closes it where it comes second.
  function offer(self, conn: Net.Conn)
    if self.over or self.conn ~= nil then
      local _, _ = conn:close()
    else
      self.conn = conn
    end
  end

  function __close(self)
    self.over = true
    for _, task in ipairs(self.tasks) do
      task:cancel()
    end
    local conn = self.conn
    if conn ~= nil then
      local _, _ = conn:close()
    end
  end
end

--- `dial`'s connection to an address of `given`, or to one `look_up`
--- finds: the lookup runs beside the dial of `given`, so that a resolver
--- that does not answer costs those addresses no time. What it finds is
--- dialed once `given` fails or has had GIVEN_FIRST_NS. Nil and why
--- where neither connects.
local function raced(given: {string}, look_up: function(): ({string}) | (nil, Failure),
                     dial: function({string}): (Net.Conn) | (nil, Failure)): (Net.Conn) | (nil, Failure)
  local won: Net.Conn? = nil
  local lost: Failure? = nil
  Poll.within(function()
    local race <close>: Race = { tasks = {}, conn = nil, over = false }
    local settled = Poll.notifier()
    local left = 2
    local refused, unfound: Failure?, Failure? = nil, nil
    local began = Clock.monotonic_ns()
    local first = Poll.spawn(function()
      local conn, why = dial(given)
      if conn ~= nil then race:offer(conn) else refused = why end
      left = left - 1
      settled:notify_all()
    end)
    local second = Poll.spawn(function()
      local found, why = look_up()
      if found == nil then
        unfound = why
      else
        local _, _ = first:join(math.max(began + GIVEN_FIRST_NS - Clock.monotonic_ns(), 0))
        if race.conn == nil and not race.over then
          local conn, why2 = dial(found)
          if conn ~= nil then race:offer(conn) else unfound = why2 end
        end
      end
      left = left - 1
      settled:notify_all()
    end)
    race.tasks = { first, second }
    while race.conn == nil and left > 0 do
      local ok, why = settled:wait()
      if ok == nil then
        lost = why
        return
      end
    end
    won, race.conn = race.conn, nil
    if won == nil then
      local text = refused!.message .. "; " .. unfound!.message
      lost = if refused!.kind == "timeout" then Failure.timeout(text) else Failure.new(text) end
    end
  end)
  local conn = won
  if conn == nil then return nil, lost! end
  return conn
end

-- TODO: send the host name as SNI and verify the certificate against
-- a node's `cert_name`, as Go's SetConfigExpectedCert does, once
-- cosmic.tls verifies a name other than the one it asks for; the
-- cert name is asked for in its place.
--- A connection to `t`, secured where it is https, or nil and why.
local function dialed(t: Target, given?: Tls.Client, resolve?: Net.ResolveOptions): (Net.Conn) | (nil, Failure)
  local deadline = Clock.monotonic_ns() + CONNECT_NS
  if t.port < 1 or t.port > 65535 then
    return nil, Failure.new("derp: the server's port " .. tostring(t.port) .. " is not from 1 to 65535")
  end
  local tls: Tls.Client? = nil
  local name: string? = nil
  if t.secure then
    local made, why = tls_for(t, given)
    if made == nil then return nil, why end
    tls = made
    -- Nil verifies the host: an IP address against the certificate's
    -- own addresses.
    name = t.cert_name
  end
  local function dial(addresses: {string}): (Net.Conn) | (nil, Failure)
    return Net.dial(t.host, t.port,
      { addresses = addresses, tls = tls, server_name = name, timeout_ns = CONNECT_NS,
        connect_ns = math.max(deadline - Clock.monotonic_ns(), 0) })
  end
  local function look_up(): ({string}) | (nil, Failure)
    return looked_up(t, resolve, deadline)
  end
  local conn: Net.Conn? = nil
  local why: Failure? = nil
  local addresses = given_addresses(t)
  if #addresses == #t.slots then
    conn, why = dial(addresses)
  elseif #addresses > 0 then
    conn, why = raced(addresses, look_up, dial)
  else
    local found, unfound = look_up()
    if found == nil then return nil, Failure.within(unfound, "derp") end
    conn, why = dial(found)
  end
  if conn == nil then return nil, Failure.within(why!, "derp") end
  local hash = t.cert_sha256
  if hash ~= nil then
    local info = conn:tls()
    local peer = if info ~= nil then info.peer else nil end
    if peer == nil or peer.sha256 ~= hash then
      local _, _ = conn:close()
      return nil, Failure.new("derp: the server's certificate is not the one its cert name gives")
    end
  end
  return conn
end

-- TODO: connect again with backoff, and go through a region's nodes in
-- turn, in a wrapper magicsock owns: a client here is one connection.
--- Dials the DERP server `target` names and logs `secret`, an X25519
--- key, in to it ([`Derp.client`]). `target` is a URL
--- (`https://derp.example.com/derp`, or `http://` for a server in the
--- clear, such as `derper -dev`'s), a host with an optional port, taken
--- as https, or a [`Node`] of a [`Map`]: its IPv4 and then its IPv6
--- addresses are dialed as its `ipv4` and `ipv6` say, its `derp_port`
--- in place of 443, and its `cert_name` verified (asked for by SNI in
--- place of its host name). A host name resolves to every address it
--- has, and they are raced as [`Net.dial`] races them, the families in
--- turn, until one connects. A [`Node`] that gives an address of one
--- family alone is dialed there at once, while its host name is looked
--- up for the other, whose addresses are dialed too once the first
--- fails or has had a second. Nil and a [`Failure`]
--- where none connects, TLS fails, or the login fails.
---
--- Looking the host up, connecting and securing last at most 10 seconds
--- together, and each wait to log in at most as long. No read of the
--- upgrade's answer begins past 10 seconds from its request. Once logged
--- in, a wait lasts at most [`Derp.DEAD_NS`], twice the span the server
--- sends a keepalive in.
function Derp.connect(target: string | Derp.Node, secret: Key.Secret,
                      opts?: Derp.Options): (Derp.Client) | (nil, Failure)
  if secret.alg ~= "x25519" then error("derp: the secret must be an X25519 key", 2) end
  local o = opts or {}
  local t: Target
  if target is string then
    if o.http ~= nil then
      error("derp: opts.http is for a Node: a URL's scheme says how it is dialed", 2)
    end
    local parsed, why = url_target(target)
    if parsed == nil then return nil, why end
    t = parsed
  else
    local made, why = node_target(target, o.http == true)
    if made == nil then return nil, why end
    t = made
  end
  local conn, why = dialed(t, o.tls, o.resolve)
  if conn == nil then return nil, why end
  local client, refused = logged_in(conn, conn, function(): (true) | (nil, Failure)
    return conn:close()
  end, secret, o.host or Exchange.authority(t.host, t.port, t.secure), t.path, o)
  if client == nil then
    local _, _ = conn:close()
    return nil, refused
  end
  conn:set_timeout(Derp.DEAD_NS)
  local here, _ = conn:address()
  if here ~= nil then client.local_host = here.host end
  return client
end

-- The DERP map as the control server writes it, Go's field names and
-- all, which [`Shape.record_of`] checks; [`Derp.map`] builds the public
-- records from it.

local record WireNode
  Name: string
  RegionID: integer
  HostName: string
  CertName?: string
  IPv4?: string
  IPv6?: string
  STUNPort?: integer
  STUNOnly?: boolean
  DERPPort?: integer
  InsecureForTests?: boolean
  STUNTestIP?: string
  CanPort80?: boolean
end

local record WireRegion
  RegionID: integer
  RegionCode: string
  RegionName: string
  Latitude?: number
  Longitude?: number
  Avoid?: boolean
  NoMeasureNoHome?: boolean
  Nodes?: {WireNode}
end

local record WireHomeParams
  RegionScore?: {string: number}
end

local record WireMap
  HomeParams?: WireHomeParams
  Regions?: {string: WireRegion}
  omitDefaultRegions?: boolean
end

local MAP_SHAPE <const> = Shape.record_of("WireMap")

--- A region id written as a JSON object's key, or nil where it is none.
local function region_id(text: string): integer?
  if not text:match("^%d+$") or #text > 16 then return nil end
  return math.tointeger(tonumber(text))
end

--- The DERP map `value` holds, as JSON text or decoded, by its fields' names on the wire.
local function wire_of(value: string | Json.Value): (WireMap) | (nil, Failure)
  if value is string then return Shape.decode_into(value, MAP_SHAPE.spec) end
  return MAP_SHAPE:into(value)
end

--- The DERP map `value` holds: a tailcfg.DERPMap as JSON text, or
--- already decoded (the `DERPMap` of a map response that
--- [`cosmic.json`] read). A region must give its RegionID, RegionCode
--- and RegionName, and a node its Name, RegionID and HostName; other
--- fields the map does not give are their zero values, as Go reads
--- them. Nil and a [`Failure`] naming the field where it does not fit
--- (a required one missing, a `null` region or node), or where a
--- region's key is not its id.
---
---     local derp_map = assert(Derp.map(text))
---     for id, region in pairs(derp_map.regions or {}) do print(id, region.region_code, #region.nodes) end
function Derp.map(value: string | Json.Value): (Derp.Map) | (nil, Failure)
  local wire, bad = wire_of(value)
  if wire == nil then return nil, Failure.within(bad, "derp: the DERP map does not fit") end
  local home_params: Derp.HomeParams? = nil
  local home = wire.HomeParams
  if home ~= nil then
    local region_score: {integer: number}? = nil
    local scores = home.RegionScore
    if scores ~= nil then
      local by_id: mut {integer: number} = {}
      for key, score in pairs(scores) do
        local id = region_id(key)
        if id == nil then
          return nil, Failure.new("derp: a RegionScore key is no region id: " .. key)
        end
        by_id[id] = score
      end
      region_score = by_id
    end
    home_params = { region_score = region_score }
  end
  local regions: {integer: Derp.Region}? = nil
  local wire_regions = wire.Regions
  if wire_regions ~= nil then
    local by_id: mut {integer: Derp.Region} = {}
    for key, r in pairs(wire_regions) do
      local id = region_id(key)
      if id == nil or id ~= r.RegionID then
        return nil, Failure.new("derp: the region at key " .. key .. " is not region " .. key)
      end
      local nodes: mut {Derp.Node} = {}
      for _, n in ipairs(r.Nodes or {}) do
        nodes[#nodes + 1] = {
          name = n.Name, region_id = n.RegionID, host_name = n.HostName, cert_name = n.CertName, ipv4 = n.IPv4,
          ipv6 = n.IPv6, stun_port = n.STUNPort or 0, stun_only = n.STUNOnly == true, derp_port = n.DERPPort or 0,
          insecure_for_tests = n.InsecureForTests == true, stun_test_ip = n.STUNTestIP,
          can_port80 = n.CanPort80 == true,
        }
      end
      by_id[id] = {
        region_id = id, region_code = r.RegionCode, region_name = r.RegionName, latitude = r.Latitude or 0,
        longitude = r.Longitude or 0, avoid = r.Avoid == true, no_measure_no_home = r.NoMeasureNoHome == true,
        nodes = nodes,
      }
    end
    regions = by_id
  end
  return { home_params = home_params, regions = regions, omit_default_regions = wire.omitDefaultRegions == true }
end

return Derp
