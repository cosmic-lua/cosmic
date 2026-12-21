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
--- are. [`Derp.frame`], [`Derp.frames`] and [`Derp.decode`] are the
--- frame codec beneath, for a server of a test.
---
--- The protocol is Tailscale's, version 2 (derp/derp.go in its tree).
--- @public

local Cipher = require("cosmic.cipher")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Ip = require("internal.cosmic.ip")
local Json = require("cosmic.json")
local Key = require("cosmic.key")
local Message = require("cosmic.http.message")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Rand = require("cosmic.rand")
local Shape = require("cosmic.shape")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")
local Tls = require("cosmic.tls")
local Url = require("cosmic.url")

--- The kinds of message [`Client.receive`] returns.
local enum Kind
  "packet"
  "peer_gone"
  "peer_present"
  "keep_alive"
  "ping"
  "pong"
  "health"
  "restarting"
  "server_info"
end

--- One frame: its type and its payload, the bytes after the 5-byte
--- header.
local record Frame
  --- The frame's type: [`Derp.SEND_PACKET`], [`Derp.RECV_PACKET`], ...
  type: integer
  --- Its payload.
  payload: string
end

--- What the server sent, as [`Client.receive`] returns it. `kind` says
--- which fields are set.
local record Received
  --- What the frame was.
  kind: Kind
  --- Of a `packet`: the sender's 32-byte public key.
  source?: string
  --- Of a `packet`, the packet; of a `ping` or `pong`, its 8 bytes.
  data?: string
  --- Of a `peer_gone` and a [`peer_present`]: the peer's 32-byte public
  --- key.
  peer?: string
  --- Of a `peer_gone`: [`Derp.DISCONNECTED`], the peer left the
  --- server; [`Derp.NOT_HERE`], the server has never had it. Other
  --- values may come.
  reason?: integer
  --- Of a [`peer_present`], where the server says: the peer's address,
  --- numeric, an IPv4-mapped one as IPv4.
  address?: string
  --- Of a [`peer_present`], with `address`: the peer's port.
  port?: integer
  --- Of a [`peer_present`], where the server says: its flags,
  --- [`Derp.PRESENT_REGULAR`] and the rest.
  flags?: integer
  --- Of a [`peer_present`], where the peer gave one: its app name.
  app_name?: string
  --- Of a `health`: what is wrong with the connection, such as a
  --- second connection with the same key; "" once nothing is.
  problem?: string
  --- Of a `restarting`: how long to wait before connecting again, in
  --- nanoseconds.
  reconnect_in_ns?: integer
  --- Of a `restarting`: how long to keep trying, in nanoseconds.
  try_for_ns?: integer
  --- Of a [`server_info`]: the protocol version the server speaks.
  version?: integer
  --- Of a [`server_info`]: how many bytes a second the server takes,
  --- framing and all; 0 for no limit. [`Client.send`] keeps to it.
  rate?: integer
  --- Of a [`server_info`]: how many bytes past `rate` the server takes
  --- in a burst.
  burst?: integer
end

--- What [`Derp.frames`] returns: the frames of a Reader, one at a
--- time.
local interface Frames
  --- The next frame, `false` where the Reader ended between frames, or
  --- nil and a [`Failure`]: the Reader's own, one for a frame longer
  --- than the most, or one for a Reader that ended inside a frame. A
  --- failure of kind "timeout" or "cancelled" consumes nothing.
  next: function(self: Frames): (Frame | false) | (nil, Failure)
end

local HEAD_BYTES <const> = 5
local KEY_BYTES <const> = 32
local MAGIC <const> = "DERP\xf0\x9f\x94\x91"
local MAX_PACKET <const> = 64 * 1024
local MAX_FRAME <const> = 1024 * 1024
local SERVER_KEY <const> = 0x01
local CLIENT_INFO <const> = 0x02
local SERVER_INFO <const> = 0x03
local SEND_PACKET <const> = 0x04
local RECV_PACKET <const> = 0x05
local KEEP_ALIVE <const> = 0x06
local NOTE_PREFERRED <const> = 0x07
local PEER_GONE <const> = 0x08
local PEER_PRESENT <const> = 0x09
local PING <const> = 0x12
local PONG <const> = 0x13
local HEALTH <const> = 0x14
local RESTARTING <const> = 0x15
local DISCONNECTED <const> = 0x00
local CONNECT_NS <const> = Clock.seconds(10)
--- The most bytes of the HTTP response to the upgrade.
local RESPONSE_HEAD_BYTES <const> = 16 * 1024
--- The most bytes of an app name, as Tailscale's server takes one.
local MAX_APP_NAME <const> = 32

--- The bytes of a frame of `kind` carrying `payload`.
local function frame_of(kind: integer, payload: string): string
  return string.pack(">BI4", kind, #payload) .. payload
end

local class FrameReader is Frames
  reader: Stream.Reader
  max: integer
  --- The bytes held, from `at`.
  mut buffer: string
  mut at: integer
  --- Chunks read past `buffer`, joined to it once they complete what
  --- is wanted, so a frame of many chunks is copied once, not once a
  --- chunk.
  mut parts: mut {string}
  --- The bytes of `parts`.
  mut parted: integer

  function next(self): (Frame | false) | (nil, Failure)
    while true do
      local joined = #self.buffer - self.at + 1
      local wanted = HEAD_BYTES
      if joined >= HEAD_BYTES then
        local kind, length = string.unpack(">BI4", self.buffer, self.at)
        if length > self.max then
          return nil, Failure.new(("derp: a frame of %s is past the most, %d"):format(String.counted(length, "byte"), self.max))
        end
        wanted = HEAD_BYTES + length
        if joined >= wanted then
          local from = self.at + HEAD_BYTES
          self.at = from + length
          return { type = kind, payload = self.buffer:sub(from, from + length - 1) }
        end
      end
      if joined + self.parted >= wanted then
        self.buffer = self.buffer:sub(self.at) .. table.concat(self.parts)
        self.at, self.parts, self.parted = 1, {}, 0
      else
        -- Nothing is consumed until a whole frame is held, so a wait
        -- that times out or is cancelled leaves the next call where this
        -- began.
        local chunk, why = self.reader:read()
        if chunk == nil then return nil, why end
        if chunk == false then
          if joined + self.parted == 0 then return false end
          return nil, Failure.new("derp: the connection ended inside a frame")
        end
        self.parts[#self.parts + 1] = chunk
        self.parted = self.parted + #chunk
      end
    end
  end
end

--- The frames `reader` gives, `buffered` (bytes already read from it)
--- first, each payload at most `max` bytes ([`Derp.MAX_FRAME`] when
--- nil).
local function frames_of(reader: Stream.Reader, max?: integer, buffered?: string): Frames
  local f: FrameReader = { reader = reader, max = max or MAX_FRAME, buffer = buffered or "", at = 1, parts = {}, parted = 0 }
  return f
end

--- The [`peer_present`] message of `payload`, at least 32 bytes. Each
--- field after the key is read only where a newer server sends it.
local function peer_present(payload: string): Received
  local peer = payload:sub(1, KEY_BYTES)
  if #payload < KEY_BYTES + 18 then return { kind = "peer_present", peer = peer } end
  local bytes: mut {integer} = {}
  for i = KEY_BYTES + 1, KEY_BYTES + 16 do
    bytes[#bytes + 1] = payload:byte(i)!
  end
  local address = Ip.text(bytes)
  local port: integer = string.unpack(">I2", payload, KEY_BYTES + 17)
  local at = KEY_BYTES + 19
  local flags = payload:byte(at)
  local app_name: string? = nil
  local name_length = payload:byte(at + 1)
  if name_length ~= nil then
    local name = payload:sub(at + 2, at + 1 + name_length)
    -- An app name cut short, or one no client may give, is left out.
    if #name == name_length and #name <= MAX_APP_NAME and name:find("[^\32-\126]") == nil then
      app_name = name
    end
  end
  return { kind = "peer_present", peer = peer, address = address, port = port, flags = flags, app_name = app_name }
end

--- The fields of a ServerInfo, as the server writes them.
local record WireServerInfo
  version?: integer
  TokenBucketBytesPerSecond?: integer
  TokenBucketBytesBurst?: integer
end

local SERVER_INFO_SHAPE <const> = Shape.record_of("WireServerInfo")

--- The [`server_info`] message of `payload`, a nonce and a box sealed
--- under `box_key`, or nil and why.
local function server_info(payload: string, box_key: string): (Received) | (nil, Failure)
  if #payload < Cipher.extended_nonce_length then
    return nil, Failure.new("derp: a server info frame is shorter than its nonce")
  end
  local plain, why = Cipher.open("xsalsa20-poly1305", box_key, payload:sub(1, Cipher.extended_nonce_length),
    payload:sub(Cipher.extended_nonce_length + 1))
  if plain == nil then return nil, Failure.within(why, "derp: the server info does not open") end
  local info, bad = Shape.decode_into(plain, SERVER_INFO_SHAPE.spec)
  if info == nil then return nil, Failure.new("derp: the server info is not its JSON: " .. bad) end
  return {
    kind = "server_info", version = info.version or 0, rate = info.TokenBucketBytesPerSecond or 0,
    burst = info.TokenBucketBytesBurst or 0,
  }
end

--- The message a client reads in `frame`, a frame from the server:
--- `false` for a frame passed over (a type it does not know, or one
--- too short for its type, as Tailscale's client drops it), or nil and
--- a [`Failure`] for a ServerInfo that does not open under `box_key`,
--- the key the client and server share ([`Cipher.box_key`]), or does
--- not parse.
local function decode(frame: Frame, box_key: string): (Received | false) | (nil, Failure)
  local kind, payload = frame.type, frame.payload
  if kind == RECV_PACKET then
    if #payload < KEY_BYTES then return false end
    return { kind = "packet", source = payload:sub(1, KEY_BYTES), data = payload:sub(KEY_BYTES + 1) }
  elseif kind == KEEP_ALIVE then
    return { kind = "keep_alive" }
  elseif kind == PING or kind == PONG then
    if #payload < 8 then return false end
    return { kind = if kind == PING then "ping" else "pong" end, data = payload:sub(1, 8) }
  elseif kind == PEER_GONE then
    if #payload < KEY_BYTES then return false end
    return { kind = "peer_gone", peer = payload:sub(1, KEY_BYTES), reason = payload:byte(KEY_BYTES + 1) or DISCONNECTED }
  elseif kind == PEER_PRESENT then
    if #payload < KEY_BYTES then return false end
    return peer_present(payload)
  elseif kind == HEALTH then
    return { kind = "health", problem = payload }
  elseif kind == RESTARTING then
    if #payload < 8 then return false end
    local reconnect, try_for = string.unpack(">I4I4", payload)
    return { kind = "restarting", reconnect_in_ns = Clock.ms(reconnect), try_for_ns = Clock.ms(try_for) }
  elseif kind == SERVER_INFO then
    return server_info(payload, box_key)
  end
  return false
end

--- A connection to a DERP server, logged in.
local class Client
  --- This client's 32-byte public key: what peers send to.
  public: string
  --- The server's 32-byte public key.
  server_key: string
  --- Internal: the stream to the server, read and written. No caller
  --- reads or writes this or any field below.
  reader: Stream.Reader
  --- Internal: the stream written.
  writer: Stream.Writer
  --- Internal: the closers of the stream, run once by `close`.
  closer: function(): (true) | (nil, Failure)
  --- Internal: the frames of `reader`.
  frames: Frames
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
  mut ping_held?: Received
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
    local _ <close> = self.written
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
    return self:write(frame_of(SEND_PACKET, dst .. packet))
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
        frames[#frames + 1] = frame_of(SEND_PACKET, dst .. packet)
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
    return self:write(frame_of(PING, data))
  end

  --- Tells the server whether this is the client's home server, for
  --- its statistics.
  function note_preferred(self, preferred: boolean): (true) | (nil, Failure)
    return self:write(frame_of(NOTE_PREFERRED, if preferred then "\1" else "\0" end))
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
  function receive(self): (Received) | (nil, Failure)
    if self.closed then return nil, Failure.new("derp: the client is closed") end
    local failed = self.failed
    if failed ~= nil then return nil, failed end
    local held = self.ping_held
    if held ~= nil then
      local ok, unsent = self:write(frame_of(PONG, assert(held.data)))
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
      local message, bad = decode(frame, self.box_key)
      if message == nil then
        self.failed = bad
        return nil, bad
      end
      if message is Received then
        if message.kind == "ping" then
          local ok, unsent = self:write(frame_of(PONG, assert(message.data)))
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
  type Kind = Kind
  --- One frame: its type and its payload.
  type Frame = Frame
  --- What the server sent, as [`Client.receive`] returns it.
  type Received = Received
  --- What [`Derp.frames`] returns: the frames of a Reader, one at a time.
  type Frames = Frames
  --- A connection to a DERP server, logged in, returned by
  --- [`Derp.connect`] and [`Derp.client`]. A class, so a `<close>` local
  --- holds one.
  type Client = Client

  --- What [`Derp.connect`] and [`Derp.client`] take.
  record Options
    --- The host the request names (`Host`). [`Derp.connect`] gives the
    --- host it dials; [`Derp.client`] sends "localhost" when nil.
    host?: string
    --- The path asked for ("/derp").
    path?: string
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
    --- An app name to give the server, for its statistics: at most 32
    --- bytes of printable ASCII. Another raises.
    app_name?: string
    --- Of [`Derp.connect`]: the TLS client to dial with, in place of one
    --- that trusts what [`cosmic.http`] does: a private CA's, say. A
    --- [`Node`] with `insecure_for_tests` or a `sha256-raw:` cert name
    --- makes its own.
    tls?: Tls.Client
    --- Of [`Derp.connect`]: a numeric address to dial in place of
    --- resolving the host.
    address?: string
    --- Of [`Derp.connect`]: how long each wait to dial, secure and log
    --- in lasts (10 seconds). Once logged in, a wait lasts at most
    --- [`Derp.DEAD_NS`].
    timeout_ns?: integer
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

  --- "DERP🔑", the 8 bytes that begin a [`SERVER_KEY`] frame.
  MAGIC: string
  --- The protocol version spoken, 2.
  PROTOCOL_VERSION: integer
  --- The most bytes of a packet [`Client.send`] sends, 64 KiB.
  MAX_PACKET: integer
  --- The most bytes of a frame read, 1 MiB.
  MAX_FRAME: integer
  --- How long a connection may go with nothing from the server before
  --- it is taken as dead: two of the server's keepalive spans of 60
  --- seconds.
  DEAD_NS: integer

  --- The server's key: MAGIC, its 32-byte public key, maybe more.
  SERVER_KEY: integer
  --- The client's key and its ClientInfo, sealed to the server.
  CLIENT_INFO: integer
  --- The server's ServerInfo, sealed to the client.
  SERVER_INFO: integer
  --- A packet to send: 32-byte destination key, then the packet.
  SEND_PACKET: integer
  --- A packet received: 32-byte source key, then the packet.
  RECV_PACKET: integer
  --- Nothing: the server keeps the connection alive.
  KEEP_ALIVE: integer
  --- One byte, 1 or 0: whether this is the client's home server.
  NOTE_PREFERRED: integer
  --- A peer's 32-byte key and a reason byte: it has gone.
  PEER_GONE: integer
  --- A peer's 32-byte key, maybe its address, flags and app name.
  PEER_PRESENT: integer
  --- 8 bytes, to be returned in a [`PONG`].
  PING: integer
  --- The 8 bytes of a ping answered.
  PONG: integer
  --- Text: what is wrong with the connection, "" once nothing is.
  HEALTH: integer
  --- Two big-endian 32-bit spans in milliseconds: when to connect
  --- again, and for how long to try.
  RESTARTING: integer

  --- A `peer_gone` reason: the peer disconnected from this server.
  DISCONNECTED: integer
  --- A `peer_gone` reason: the server has no such peer.
  NOT_HERE: integer
  --- A [`peer_present`] flag: a regular client.
  PRESENT_REGULAR: integer
  --- A [`peer_present`] flag: a server of the mesh.
  PRESENT_MESH_PEER: integer
  --- A [`peer_present`] flag: a prober.
  PRESENT_PROBER: integer
  --- A [`peer_present`] flag: the client said this server is not its
  --- region's first.
  PRESENT_NOT_IDEAL: integer
end

Derp.MAGIC = MAGIC
Derp.PROTOCOL_VERSION = 2
Derp.MAX_PACKET = MAX_PACKET
Derp.MAX_FRAME = MAX_FRAME
Derp.DEAD_NS = Clock.seconds(120)

Derp.SERVER_KEY = SERVER_KEY
Derp.CLIENT_INFO = CLIENT_INFO
Derp.SERVER_INFO = SERVER_INFO
Derp.SEND_PACKET = SEND_PACKET
Derp.RECV_PACKET = RECV_PACKET
Derp.KEEP_ALIVE = KEEP_ALIVE
Derp.NOTE_PREFERRED = NOTE_PREFERRED
Derp.PEER_GONE = PEER_GONE
Derp.PEER_PRESENT = PEER_PRESENT
Derp.PING = PING
Derp.PONG = PONG
Derp.HEALTH = HEALTH
Derp.RESTARTING = RESTARTING

Derp.DISCONNECTED = DISCONNECTED
Derp.NOT_HERE = 0x01
Derp.PRESENT_REGULAR = 1
Derp.PRESENT_MESH_PEER = 2
Derp.PRESENT_PROBER = 4
Derp.PRESENT_NOT_IDEAL = 8

--- The bytes of a frame of `kind` carrying `payload`.
function Derp.frame(kind: integer, payload: string): string
  return frame_of(kind, payload)
end

--- The frames `reader` gives, `buffered` (bytes already read from it)
--- first, each payload at most `max` bytes ([`Derp.MAX_FRAME`] when
--- nil).
function Derp.frames(reader: Stream.Reader, max?: integer, buffered?: string): Frames
  return frames_of(reader, max, buffered)
end

--- The message a client reads in `frame`, a frame from the server:
--- `false` for a frame passed over (a type it does not know, or one
--- too short for its type, as Tailscale's client drops it), or nil and
--- a [`Failure`] for a ServerInfo that does not open under `box_key`,
--- the key the client and server share ([`Cipher.box_key`]), or does
--- not parse.
function Derp.decode(frame: Frame, box_key: string): (Received | false) | (nil, Failure)
  return decode(frame, box_key)
end

--- `name` as a JSON string, escaped as Go's encoder escapes printable
--- ASCII, so the ClientInfo is byte for byte Go's.
local function json_string(name: string): string
  local escapes: {string: string} = { ['"'] = '\\"', ["\\"] = "\\\\", ["<"] = "\\u003c", [">"] = "\\u003e",
    ["&"] = "\\u0026" }
  return '"' .. name:gsub('["\\<>&]', escapes) .. '"'
end

--- Checks an app name, raising at the caller of the function that calls
--- this.
local function checked_app_name(name: string?)
  if name == nil then return end
  if #name > MAX_APP_NAME or name:find("[^\32-\126]") ~= nil then
    error("derp: app_name must be at most 32 bytes of printable ASCII", 3)
  end
end

--- The payload of the CLIENT_INFO frame `secret` logs in with to the
--- server of public key `server_key`: its public key, then `nonce` (24
--- bytes, drawn when nil) and the ClientInfo JSON sealed with NaCl box.
--- It says the client speaks [`Derp.PROTOCOL_VERSION`], answers pings
--- and goes by `app_name`, when given. For a test that checks the bytes,
--- or a server of one. Nil and a [`Failure`] for a `server_key` of low
--- order. Raises on keys of the wrong kind or length.
function Derp.client_info(secret: Key.Secret, server_key: string, app_name?: string,
                          nonce?: string): (string) | (nil, Failure)
  checked_app_name(app_name)
  if #server_key ~= KEY_BYTES then error("derp: server_key must be 32 bytes", 2) end
  local server, why = Key.public("x25519", server_key)
  if server == nil then return nil, why end
  local key, unshared = Cipher.box_key(secret, server)
  if key == nil then return nil, unshared end
  local json = '{"version":' .. tostring(Derp.PROTOCOL_VERSION) .. ',"CanAckPings":true'
  if app_name ~= nil and app_name ~= "" then
    json = json .. ',"AppName":' .. json_string(app_name)
  end
  json = json .. "}"
  local n = nonce or assert(Rand.entropy(Cipher.extended_nonce_length))
  if #n ~= Cipher.extended_nonce_length then error("derp: nonce must be 24 bytes", 2) end
  return secret.public.bytes .. n .. Cipher.seal("xsalsa20-poly1305", key, n, json)
end

-- TODO: send `Ideal-Node` when a node that is not its region's first is
-- dialed, and fall back to DERP over WebSocket behind proxies that refuse
-- `Upgrade: DERP`, once magicsock dials by region.
-- TODO: take the server's key from the meta certificate (CN "derpkey"
-- and the key's hex) of a TLS 1.3 chain for a fast start on the first
-- connection, once cosmic.tls returns a server's whole chain, not its leaf.
--- The request that upgrades a connection to DERP.
local function upgrade_request(host: string, path: string, fast: boolean): string
  local lines = {
    "GET " .. path .. " HTTP/1.1", "Host: " .. host, "User-Agent: cosmic", "Connection: Upgrade", "Upgrade: DERP",
  }
  if fast then lines[#lines + 1] = "Derp-Fast-Start: 1" end
  return table.concat(lines, "\r\n") .. "\r\n\r\n"
end

--- Reads the response to the upgrade from `reader`: the bytes read past
--- it, which are DERP's, or nil and why it is no 101.
local function upgraded(reader: Stream.Reader): (string) | (nil, Failure)
  local steps = Message.response_steps({ head_bytes = RESPONSE_HEAD_BYTES })
  while true do
    local chunk, why = reader:read()
    if chunk == nil then return nil, Failure.within(why, "derp: reading the upgrade's response") end
    if chunk == false then
      return nil, Failure.new("derp: the server closed the connection before upgrading")
    end
    local step = steps:feed(chunk)
    if step.status == "head" then
      local response = assert(step.response)
      if response.status ~= 101 then
        return nil, Failure.new(("derp: the server responded %d %s, not 101"):format(response.status, response.reason))
      end
      -- A 101 has no body, so the next step ends the response.
      step = steps:feed(chunk, step.next)
    end
    if step.status == "done" then return chunk:sub(step.next) end
    if step.status ~= "more" then
      return nil, Failure.new("derp: the upgrade's response is malformed: " .. step.reason)
    end
  end
end

--- Reads the server's key frame from `frames`: its key, or nil and why.
local function server_key_of(frames: Derp.Frames): (string) | (nil, Failure)
  local frame, why = frames:next()
  if frame == nil then return nil, Failure.within(why, "derp: reading the server's key") end
  if frame == false then
    return nil, Failure.new("derp: the server closed the connection before its key")
  end
  local payload = frame.payload
  if frame.type ~= Derp.SERVER_KEY or #payload < #Derp.MAGIC + KEY_BYTES or payload:sub(1, #Derp.MAGIC) ~= Derp.MAGIC then
    return nil, Failure.new("derp: the server's greeting is not its key")
  end
  return payload:sub(#Derp.MAGIC + 1, #Derp.MAGIC + KEY_BYTES)
end

--- [`Derp.client`] with the stream's closer.
local function logged_in(reader: Stream.Reader, writer: Stream.Writer, closer: function(): (true) | (nil, Failure),
                         secret: Key.Secret, opts: Derp.Options): (Derp.Client) | (nil, Failure)
  local known = opts.server_key
  if known ~= nil and #known ~= KEY_BYTES then error("derp: server_key must be 32 bytes", 3) end
  local request = upgrade_request(opts.host or "localhost", opts.path or "/derp", known ~= nil)
  local frames: Derp.Frames
  local server_key: string
  if known ~= nil then
    -- Fast start: the server sends no HTTP response, and its key frame
    -- comes after the login, which goes with the request.
    local info, why = Derp.client_info(secret, known, opts.app_name)
    if info == nil then return nil, why end
    local ok, unsent = writer:write(request .. Derp.frame(Derp.CLIENT_INFO, info))
    if not ok then return nil, unsent end
    frames = Derp.frames(reader)
    local key, unread = server_key_of(frames)
    if key == nil then return nil, unread end
    if key ~= known then
      return nil, Failure.new("derp: the server's key is not the one given as server_key")
    end
    server_key = key
  else
    local ok, unsent = writer:write(request)
    if not ok then return nil, unsent end
    local rest, refused = upgraded(reader)
    if rest == nil then return nil, refused end
    frames = Derp.frames(reader, nil, rest)
    local key, unread = server_key_of(frames)
    if key == nil then return nil, unread end
    server_key = key
    local info, why = Derp.client_info(secret, key, opts.app_name)
    if info == nil then return nil, why end
    local sent, failed = writer:write(Derp.frame(Derp.CLIENT_INFO, info))
    if not sent then return nil, failed end
  end
  local box_key = assert(Cipher.box_key(secret, assert(Key.public("x25519", server_key))),
    "the server's key was sealed to above")
  local c: Client = {
    public = secret.public.bytes, server_key = server_key, reader = reader, writer = writer, closer = closer,
    frames = frames, box_key = box_key, writing = false, turn = nil, written = nil, failed = nil, ping_held = nil, closed = false, rate = 0, burst = 0, tokens = 0.0, dropped = 0,
    filled_ns = 0,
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
--- of a stream already open: sends the HTTP upgrade (`opts.host` and
--- `opts.path`), reads the 101 and the server's key, and sends the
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
  checked_app_name(o.app_name)
  return logged_in(reader, writer, function(): (true) | (nil, Failure)
    local _, _ = writer:close()
    return reader:close()
  end, secret, o)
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
--- anything else ("none"), not at all.
local function node_target(node: Derp.Node): (Target) | (nil, Failure)
  local t: Target = {
    host = node.host_name, port = if node.derp_port ~= 0 then node.derp_port else 443 end, path = "/derp",
    secure = true, slots = {}, insecure = node.insecure_for_tests,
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
  if cert ~= nil and cert ~= "" then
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

--- The addresses to dial for `t`, in turn, or nil and why.
local function addresses_of(t: Target, timeout_ns: integer): ({string}) | (nil, Failure)
  local addresses: mut {string} = {}
  local found: {Net.Resolved}? = nil
  local unresolved: Failure? = nil
  for _, slot in ipairs(t.slots) do
    local address = slot.address
    if address ~= nil then
      addresses[#addresses + 1] = address
    else
      if found == nil and unresolved == nil then
        local resolved, why = Net.resolve(t.host, { timeout_ns = timeout_ns })
        if resolved == nil then unresolved = Failure.within(why, "derp: resolving " .. t.host) end
        found = resolved
      end
      for _, resolved in ipairs(found or {}) do
        if slot.family == nil or resolved.family == slot.family then
          addresses[#addresses + 1] = resolved.address
        end
      end
    end
  end
  if #addresses == 0 then
    return nil, unresolved or Failure.new("derp: " .. t.host .. " has no address")
  end
  return addresses
end

--- What is left until `deadline`, a monotonic time, from 0.
local function left(deadline: integer): integer
  return math.max(deadline - Clock.monotonic_ns(), 0)
end

-- TODO: send the host name as SNI and verify the certificate against
-- a node's `cert_name`, as Go's SetConfigExpectedCert does, once
-- cosmic.tls verifies a name other than the one it asks for; the
-- cert name is asked for in its place.
--- A connection to `t`, secured where it is https, or nil and why.
local function dialed(t: Target, opts: Derp.Options, timeout_ns: integer): (Net.Conn) | (nil, Failure)
  local deadline = Clock.monotonic_ns() + timeout_ns
  if t.port < 1 or t.port > 65535 then
    return nil, Failure.new("derp: the server's port " .. tostring(t.port) .. " is not from 1 to 65535")
  end
  local addresses: {string}
  local given = opts.address
  if given ~= nil then
    if Ip.address(given) == nil then
      return nil, Failure.new("derp: opts.address " .. given .. " is not a numeric IPv4 or IPv6 address")
    end
    addresses = { given }
  else
    local listed, why = addresses_of(t, timeout_ns)
    if listed == nil then return nil, why end
    addresses = listed
  end
  local tls: Tls.Client? = nil
  local name: string? = nil
  if t.secure then
    local made, why = tls_for(t, opts.tls)
    if made == nil then return nil, why end
    tls = made
    -- Nil verifies the host: an IP address against the certificate's
    -- own addresses.
    name = t.cert_name
  end
  local conn, why = Net.dial(t.host, t.port,
    { addresses = addresses, tls = tls, server_name = name, timeout_ns = timeout_ns, connect_ns = left(deadline) })
  if conn == nil then return nil, Failure.within(why, "derp") end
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
--- turn, until one connects. Nil and a [`Failure`]
--- where none connects, TLS fails, or the login fails.
---
--- Looking the host up and connecting last at most `opts.timeout_ns`
--- together, and each wait to secure and log in at most as long; once logged in, a wait lasts at most
--- [`Derp.DEAD_NS`], twice the span the server sends a keepalive in.
function Derp.connect(target: string | Derp.Node, secret: Key.Secret,
                      opts?: Derp.Options): (Derp.Client) | (nil, Failure)
  if secret.alg ~= "x25519" then error("derp: the secret must be an X25519 key", 2) end
  local o = opts or {}
  checked_app_name(o.app_name)
  local timeout_ns = o.timeout_ns or CONNECT_NS
  Poll.checked_ns(timeout_ns, "derp", "timeout_ns", 2)
  local t: Target
  if target is string then
    local parsed, why = url_target(target)
    if parsed == nil then return nil, why end
    t = parsed
  else
    local made, why = node_target(target)
    if made == nil then return nil, why end
    t = made
  end
  local conn, why = dialed(t, o, timeout_ns)
  if conn == nil then return nil, why end
  local port = if t.port == (if t.secure then 443 else 80 end) then "" else ":" .. tostring(t.port) end
  local host = if t.host:find(":", 1, true) then "[" .. t.host .. "]" else t.host end
  local login: Derp.Options = {
    host = o.host or host .. port, path = o.path or t.path, server_key = o.server_key, preferred = o.preferred,
    app_name = o.app_name,
  }
  local client, refused = logged_in(conn, conn, function(): (true) | (nil, Failure)
    return conn:close()
  end, secret,
    login)
  if client == nil then
    local _, _ = conn:close()
    return nil, refused
  end
  conn:set_timeout(Derp.DEAD_NS)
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
  local wire: WireMap? = nil
  local bad = ""
  if value is string then
    wire, bad = Shape.decode_into(value, MAP_SHAPE.spec)
  else
    wire, bad = MAP_SHAPE:into(value)
  end
  if wire == nil then return nil, Failure.new("derp: the DERP map does not fit: " .. bad) end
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
