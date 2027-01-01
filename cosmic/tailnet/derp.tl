--- A client for DERP, the relay Tailscale nodes fall back on when no direct path joins them. Each node keeps a
--- connection to a DERP server, which forwards each packet to the node addressed by its 32-byte X25519 public key.
--- Relayed traffic (WireGuard packets and disco messages) is sealed end to end, so the server sees only who talks to
--- whom.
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
--- [`Derp.connect`] dials the server over TLS, requests `/derp` with `Upgrade: DERP`, and logs in. The server sends
--- its public key, and the client sends its own with a ClientInfo sealed to the server with NaCl box. [`Derp.client`]
--- does the same over an existing stream.
---
--- Use a client from tasks of [`Poll.run`]. One task calls [`Client.receive`] in a loop, while any task may send
--- concurrently; sends write one frame at a time in the order they began. `receive` replies to server pings with a
--- pong automatically. Any failure other than a cancel persists for all later calls, so the caller must reconnect.
---
--- [`cosmic.tailnet.derp_map`] reads the DERP map from a control server, whose regions and nodes say where the
--- servers are.
---
--- The protocol is Tailscale's, version 2 (derp/derp.go in its tree).
--- @public

local Cipher = require("cosmic.cipher")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local DerpMap = require("cosmic.tailnet.derp_map")
local DerpWire = require("internal.cosmic.derp_wire")
local Exchange = require("cosmic.tailnet.exchange")
local Failure = require("cosmic.failure")
local Ip = require("cosmic.net.ip")
local Key = require("cosmic.key")
local Message = require("cosmic.http.message")
local Net = require("cosmic.net")
local Pages = require("internal.cosmic.page_stream")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")
local Tls = require("cosmic.tls")
local Url = require("cosmic.url")

local HEAD_BYTES <const> = DerpWire.HEAD_BYTES
local KEY_BYTES <const> = DerpWire.KEY_BYTES
local MAX_PACKET <const> = 64 * 1024
--- Time limit for looking up a server and connecting together, for each wait to secure and log in, and for a read of
--- the upgrade response to begin after the request.
local CONNECT_NS <const> = Clock.seconds(10)
--- How long to dial a node's given addresses alone before also dialing addresses resolved from its host name. This
--- gives a far server enough time to connect and secure, so a working one is not dialed twice.
local GIVEN_FIRST_NS <const> = Clock.seconds(1)
--- The default port for a plain HTTP server (`derper -dev`) when the map gives none.
local HTTP_PORT <const> = 3340

--- A logged-in connection to a DERP server.
local class Client
  --- This client's 32-byte public key: what peers send to.
  public: string
  --- The server's 32-byte public key.
  server_key: string
  --- The numeric local address of the connection when [`Derp.connect`] dialed it, or nil for a given stream.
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
  --- Internal: where tasks wait to write, created when a task first has to wait.
  mut turn?: Poll.Notifier
  --- Internal: runs whenever `write` exits, because a task killed mid-frame breaks the connection.
  mut written?: Defer
  --- Internal: the failure every later call returns.
  mut failed?: Failure
  --- Internal: a received ping whose pong is not yet written. Returned once the pong is written.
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

  --- Internal: writes `bytes` (one or more whole frames) after any write in progress from another task. A failed
  --- write or a task killed mid-write may cut a frame short, causing the server to read the remaining bytes as
  --- separate frames. Every later call then fails, as Go's bufio.Writer keeps its error. If waiting for another
  --- task's write times out or is cancelled, nothing is written and the client stays usable. No caller calls it.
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

  --- Internal: returns whether the server's rate limit allows `bytes` more now. No caller calls it.
  function allowed(self, bytes: integer): boolean
    if self.rate <= 0 then return true end
    local now = Clock.monotonic_ns()
    local filled = self.tokens + ((now - self.filled_ns) / 1e9) * self.rate
    self.tokens = math.min(filled, self.burst + 0.0)
    self.filled_ns = now
    if self.tokens < bytes then return false end
    self.tokens = self.tokens - bytes
    return true
  end

  --- Sends `packet` to the client with 32-byte public key `dst`. Returns true once written, and also when the
  --- server's rate ([`Received.rate`]) drops it, as Tailscale's client does. Such drops are counted in
  --- [`Client.drops`]. Returns nil and a [`Failure`] if `packet` exceeds [`Derp.MAX_PACKET`] bytes or the write
  --- fails. Raises if `dst` is not 32 bytes.
  function send(self, dst: string, packet: string): (true) | (nil, Failure)
    if #dst ~= KEY_BYTES then error("derp: dst must be a 32-byte public key", 2) end
    if #packet > MAX_PACKET then
      return nil, Failure.new(("derp: a packet of %s is past the limit of %d"):format(String.counted(#packet, "byte"),
        MAX_PACKET))
    end
    if not self:allowed(HEAD_BYTES + KEY_BYTES + #packet) then
      self.dropped = self.dropped + 1
      return true
    end
    return self:write(DerpWire.frame(DerpWire.SEND_PACKET, dst .. packet))
  end

  --- Sends each `{dst, packet}` in `packets` in one write, like [`Client.send`], so queued packets go out together as
  --- Go's buffered writer flushes them. Any packet over [`Derp.MAX_PACKET`] bytes or over the server's rate is
  --- dropped and counted in [`Client.drops`]. Returns true on success, or nil and a [`Failure`] if the write fails.
  --- Raises if any `dst` is not 32 bytes, before counting any packet against the rate.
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

  --- Returns how many packets [`Client.send`] and [`Client.send_all`] have dropped for being too long or over the
  --- server's rate. A server whose rate is too low to carry anything shows here.
  function drops(self): integer
    return self.dropped
  end

  --- Sends a ping with 8-byte `data`, which the server returns in a `pong`. Raises if `data` is not 8 bytes.
  function ping(self, data: string): (true) | (nil, Failure)
    if #data ~= 8 then error("derp: a ping's data must be 8 bytes", 2) end
    return self:write(DerpWire.frame(DerpWire.PING, data))
  end

  --- Tells the server whether this is the client's home server, for
  --- its statistics.
  function note_preferred(self, preferred: boolean): (true) | (nil, Failure)
    return self:write(DerpWire.frame(DerpWire.NOTE_PREFERRED, if preferred then "\1" else "\0" end))
  end

  --- Waits for and returns the next message from the server: a packet, or a message about the connection or a peer.
  --- Unknown frame types are skipped, as the protocol specifies. For a `ping`, sends a `pong` before returning it.
  --- Returning nil and a [`Failure`] of kind "cancelled" consumes nothing and leaves the client usable. Any other
  --- failure (a closed connection, [`Derp.DEAD_NS`] without a frame, a malformed frame, or a failed write) is
  --- returned by every later call. Only one task may receive at a time.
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
            -- Kept so the next call sends the pong and returns this ping.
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
  --- A logged-in connection to a DERP server, returned by [`Derp.connect`] and [`Derp.client`]. Because it is a
  --- class, a `<close>` local can hold one.
  type Client = Client

  --- Options for [`Derp.connect`] and [`Derp.client`].
  record Options
    --- The `Host` header for the request. [`Derp.connect`] uses the host it dials; [`Derp.client`] sends "localhost"
    --- when nil.
    host?: string
    --- The server's 32-byte public key when known (from [`Client.server_key`] on an earlier connection). When set,
    --- the request asks the server to skip its HTTP response (`Derp-Fast-Start`) and sends the login with the
    --- request. Login still waits for the server's key frame and fails if the key differs, whereas Go's client
    --- returns without waiting.
    server_key?: string
    --- Tells the server, once logged in, that this is the client's home
    --- server ([`Client.note_preferred`]).
    preferred?: boolean
    --- For [`Derp.connect`]: the TLS client to dial with instead of one that trusts what [`cosmic.http`] does, such
    --- as one for a private CA. A [`cosmic.tailnet.derp_map.Node`] with `insecure_for_tests` or a `sha256-raw:` cert
    --- name creates its own.
    tls?: Tls.Client
    --- For [`Derp.connect`] with a [`cosmic.tailnet.derp_map.Node`]: dials over plain HTTP (port 3340 when
    --- `derp_port` is 0) without requesting a certificate, for `derper -dev`. Raises when given with a URL, because
    --- the URL scheme chooses HTTP or HTTPS.
    http?: boolean
    --- For [`Derp.connect`]: host resolution options passed to [`Net.resolve`], for tests.
    resolve?: Net.ResolveOptions
  end

  --- The maximum packet size [`Client.send`] sends, 64 KiB.
  MAX_PACKET: integer
  --- How long a connection may receive nothing from the server before it is considered dead: two 60-second server
  --- keepalive intervals.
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
-- dialed, and fall back to DERP over a WebSocket of its own behind proxies that refuse
-- `Upgrade: DERP`, once magicsock dials by region.
-- TODO: take the server's key from the meta certificate (CN "derpkey"
-- and the key's hex) of a TLS 1.3 chain for a fast start on the first
-- connection, once cosmic.tls returns a server's whole chain, not its leaf.
--- Returns the HTTP request that upgrades a connection to DERP, or nil and a failure if `host` cannot be formatted.
local function upgrade_request(host: string, path: string, fast: boolean): (string) | (nil, Failure)
  local fields: mut {Message.Field} = {
    { name = "Host", value = host }, { name = "User-Agent", value = "cosmic" },
    { name = "Connection", value = "Upgrade" }, { name = "Upgrade", value = "DERP" },
  }
  if fast then fields[#fields + 1] = { name = "Derp-Fast-Start", value = "1" } end
  return Message.format_request({ method = "GET", target = path, fields = fields })
end

--- Reads the server's key frame from `frames` and returns its key, or nil and a failure.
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

--- Returns the shared box key for `secret` and `server_key`, or nil and a failure (a low-order key has no shared
--- key).
local function shared_key(secret: Key.Secret, server_key: string): (string) | (nil, Failure)
  local server, why = Key.public("x25519", server_key)
  if server == nil then return nil, why end
  return Cipher.box_key(secret, server)
end

--- Implements [`Derp.client`] with a custom `closer`, request `path`, and `bare` flag (true for a WebSocket, whose
--- handshake already performed the upgrade).
local function logged_in(reader: Stream.Reader, writer: Stream.Writer, closer: function(): (true) | (nil, Failure),
                         secret: Key.Secret, host: string, path: string, opts: Derp.Options,
                         bare: boolean): (Derp.Client) | (nil, Failure)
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
    local ok, unsent = writer:write((if bare then "" else request end) .. DerpWire.frame(DerpWire.CLIENT_INFO, DerpWire.client_info(secret, shared)))
    if not ok then return nil, unsent end
    frames = DerpWire.frames(reader)
    local key, unread = server_key_of(frames)
    if key == nil then return nil, unread end
    if key ~= known then
      return nil, Failure.new("derp: the server's key is not the one given as server_key")
    end
    server_key = key
  else
    if bare then
      frames = DerpWire.frames(reader)
    else
      local answer, refused = Exchange.run(reader, writer, request, 101, CONNECT_NS)
      if answer == nil then return nil, Failure.within(refused, "derp") end
      frames = DerpWire.frames(reader, answer.rest)
    end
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
      -- Exited mid-write because the task was killed.
      c.writing = false
      if c.failed == nil then
        c.failed = Failure.new("derp: a task was killed while writing a frame")
      end
    end
    local turn = c.turn
    if turn == nil then return end
    -- On failure, wake every waiter so each returns the failure; otherwise wake the next waiter.
    if c.failed ~= nil then turn:notify_all() else turn:notify_one() end
  end)
  if opts.preferred == true then
    local ok, why = c:note_preferred(true)
    if not ok then return nil, why end
  end
  return c
end

--- Logs in with X25519 key `secret` to the DERP server on an open stream. Sends the HTTP upgrade for `/derp` at
--- `opts.host`, reads the 101 response and the server's key, and sends the client's. Does not wait for the server's
--- info, which [`Client.receive`] returns first. The returned client owns both stream ends and closes them. Returns
--- nil and a [`Failure`] if the server refuses the upgrade or sends a malformed greeting, leaving both ends open.
--- Raises if an option has the wrong shape or `secret` is not an X25519 key.
---
--- [`Derp.connect`] dials and then calls this; tests call it over a connection to their own server.
function Derp.client(reader: Stream.Reader, writer: Stream.Writer, secret: Key.Secret,
                     opts?: Derp.Options): (Derp.Client) | (nil, Failure)
  if secret.alg ~= "x25519" then error("derp: the secret must be an X25519 key", 2) end
  local o = opts or {}
  return logged_in(reader, writer, function(): (true) | (nil, Failure)
    local _, _ = writer:close()
    return reader:close()
  end, secret, o.host or "localhost", "/derp", o, false)
end

--- One family of addresses [`Derp.connect`] dials.
local record Slot
  --- The address to dial directly, or nil to resolve the host.
  address?: string
  --- For a resolved host: the address family to use, "ipv4" or "ipv6", or nil for either.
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
  --- The name to verify the server's certificate against when it differs from `host`.
  mut cert_name?: string
  --- The expected certificate's SHA-256 in hex when the certificate chain is not verified.
  mut cert_sha256?: string
  insecure: boolean
end

--- Parses a URL, or a host with or without a port, into a target.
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

-- TODO: dial a node's IPv6 first when preferred, as Go's dialNode does, once magicsock knows which family works.
-- Until then, IPv4 is dialed first and the two are raced ([`Net.dial`]).
--- Builds a target from `node`. Its `ipv4` and `ipv6` fields control how each family is dialed, matching Go's
--- dialNode: empty or nil resolves the host name, an address of that family dials it directly, and anything else
--- ("none") skips that family. When `http` is true, dials over plain HTTP and ignores the cert name.
local function node_target(node: DerpMap.Node, http: boolean): (Target) | (nil, Failure)
  if node.host_name == "" then
    return nil, Failure.new("derp: node " .. node.name .. " names no host")
  end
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

--- Returns the TLS client for dialing `t`, or nil and a failure.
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

--- Returns the explicit addresses in `t`, in order.
local function given_addresses(t: Target): {string}
  local addresses: mut {string} = {}
  for _, slot in ipairs(t.slots) do
    local address = slot.address
    if address ~= nil then addresses[#addresses + 1] = address end
  end
  return addresses
end

--- Resolves `t.host` using `resolve` within the time remaining until `deadline`. Returns the resolved addresses for
--- each family that `t` does not give an address for, or nil and a failure if none are found.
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

--- Races two dials to one server and keeps the first connection. When its scope ends, including on a kill, it cancels
--- any tasks still dialing and closes an unclaimed connection.
local class Race
  mut tasks: {Poll.Task}
  mut conn?: Net.Conn
  mut over: boolean

  --- Takes `conn`, or closes it if it arrives second.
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

--- Returns `dial`'s connection to an address in `given` or one returned by `look_up`, or nil and a failure if neither
--- connects. The lookup runs alongside the dial of `given`, so an unresponsive resolver does not delay `given`.
--- Addresses from `look_up` are dialed once `given` fails or GIVEN_FIRST_NS elapses.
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
-- TODO: go through the environment's proxy, as Go's derphttp does, by the
-- server's name; not through one that this node serves itself.
--- Returns a connection to `t`, secured if it is https, or nil and a failure.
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
        connect_ns = math.max(deadline - Clock.monotonic_ns(), 0), proxy = false })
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
--- Dials the DERP server named by `target` and logs in with `secret`, an X25519 key ([`Derp.client`]). `target` is a
--- URL (`https://derp.example.com/derp`, or `http://` for plaintext such as `derper -dev`), a host with an optional
--- port (using https), or a [`cosmic.tailnet.derp_map.Node`] of a
--- [`cosmic.tailnet.derp_map.Map`]: its IPv4 and then its IPv6 addresses
--- are dialed according to `ipv4` and `ipv6`, using `derp_port` instead of 443 and verifying `cert_name` (sent as SNI
--- instead of its host name). A host name resolves to all its addresses, which [`Net.dial`] races across address
--- families until one connects. For a [`cosmic.tailnet.derp_map.Node`] with only one address family, that address is
--- dialed immediately while its host name is resolved for the other; those addresses are dialed once the first fails
--- or after one second. Returns nil and a [`Failure`] if no address connects, TLS fails, or login fails.
---
--- Host lookup, connecting, and TLS take at most 10 seconds total, and each login wait lasts at most 10 seconds. No
--- read of the upgrade response begins more than 10 seconds after the request. Once logged in, each wait lasts at
--- most [`Derp.DEAD_NS`], twice the server's keepalive interval.
---
--- In a web page, the browser opens a WebSocket, resolves the host, and verifies the certificate against the host
--- name. `tls` fails there, as does a node whose `cert_name` is another name or a certificate hash.
function Derp.connect(target: string | DerpMap.Node, secret: Key.Secret,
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
  local web_socket = Pages.web_socket
  local conn: Stream.Duplex? = nil
  local local_host: string? = nil
  local why: Failure? = nil
  if web_socket ~= nil then
    if o.tls ~= nil then
      return nil, Failure.new("derp: a web page's connections have the browser's TLS, so opts.tls is of no use there")
    end
    if t.secure and (t.cert_sha256 ~= nil or (t.cert_name ~= nil and t.cert_name ~= t.host)) then
      return nil, Failure.new("derp: " .. t.host .. " is known by another certificate name, which a WebSocket cannot check")
    end
    conn, why = web_socket(("%s://%s%s"):format(if t.secure then "wss" else "ws" end,
      Exchange.authority(t.host, t.port, t.secure), t.path), { "derp" }, CONNECT_NS)
    if conn ~= nil then conn:set_timeout(CONNECT_NS) end
  else
    local dialed_conn, refused = dialed(t, o.tls, o.resolve)
    conn, why = dialed_conn, refused
    if dialed_conn ~= nil then
      local here, _ = dialed_conn:address()
      if here ~= nil then local_host = here.host end
    end
  end
  if conn == nil then return nil, why! end
  local client, refused = logged_in(conn, conn, function(): (true) | (nil, Failure)
    return conn:close()
  end, secret, o.host or Exchange.authority(t.host, t.port, t.secure), t.path, o, web_socket ~= nil)
  if client == nil then
    local _, _ = conn:close()
    return nil, refused
  end
  conn:set_timeout(Derp.DEAD_NS)
  client.local_host = local_host
  return client
end

return Derp
