--- The frames of DERP, Tailscale's relay protocol, version 2 (derp/derp.go
--- in its tree): what [`cosmic.tailnet.derp`] writes and reads, and what
--- a DERP server of a test does. A frame is a type byte, the payload's
--- length in four bytes, big-endian, and the payload.

local Cipher = require("cosmic.cipher")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Ip = require("internal.cosmic.ip")
local Key = require("cosmic.key")
local Rand = require("cosmic.rand")
local Shape = require("cosmic.shape")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")

--- The kinds of message [`cosmic.tailnet.derp.Client.receive`] returns.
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
  --- The frame's type: SEND_PACKET, RECV_PACKET, ...
  type: integer
  --- Its payload.
  payload: string
end

--- What the server sent, as [`cosmic.tailnet.derp.Client.receive`] returns it. `kind` says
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
  --- Of a [`peer_present`], where the server says: its flags: 1
  --- for a regular client, 2 for a server of the mesh, 4 for a prober, 8
  --- for a client that said this server is not its region's first.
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
  --- framing and all; 0 for no limit. [`cosmic.tailnet.derp.Client.send`] keeps to it.
  rate?: integer
  --- Of a [`server_info`]: how many bytes past `rate` the server takes
  --- in a burst.
  burst?: integer
end

--- The frames of a Reader, one at a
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
--- "DERP🔑", the 8 bytes that begin a SERVER_KEY frame.
local MAGIC <const> = "DERP\xf0\x9f\x94\x91"
--- The most bytes of a frame read.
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
--- The most bytes of an app name, as Tailscale's server takes one.
local MAX_APP_NAME <const> = 32

--- The bytes of a frame of `kind` carrying `payload`.
local function frame_of(kind: integer, payload: string): string
  return string.pack(">BI4", kind, #payload) .. payload
end

local class FrameReader is Frames
  reader: Stream.Reader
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
        if length > MAX_FRAME then
          return nil, Failure.new(("derp: a frame of %s is past the most, %d"):format(String.counted(length, "byte"), MAX_FRAME))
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
--- first, each payload at most MAX_FRAME bytes.
local function frames_of(reader: Stream.Reader, buffered?: string): Frames
  local f: FrameReader = { reader = reader, buffer = buffered or "", at = 1, parts = {}, parted = 0 }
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
  if info == nil then
    return nil, Failure.new("derp: the server info is not its JSON: " .. tostring(bad))
  end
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

--- The payload of the CLIENT_INFO frame `secret` logs in with to the
--- server it shares `box_key` with ([`Cipher.box_key`]): its public key,
--- then `nonce` (24 bytes, drawn when nil) and the ClientInfo JSON, byte
--- for byte Go's, sealed. It says the client speaks version 2 and
--- answers pings.
local function client_info(secret: Key.Secret, box_key: string, nonce?: string): string
  local n = nonce or assert(Rand.entropy(Cipher.extended_nonce_length))
  return secret.public.bytes .. n .. Cipher.seal("xsalsa20-poly1305", box_key, n, '{"version":2,"CanAckPings":true}')
end

local record DerpWire
  type Kind = Kind
  type Frame = Frame
  type Received = Received
  type Frames = Frames

  MAGIC: string
  --- The bytes of a frame before its payload.
  HEAD_BYTES: integer
  --- The bytes of a public key.
  KEY_BYTES: integer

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

  --- A PEER_GONE reason, [`Derp.DISCONNECTED`].
  DISCONNECTED: integer

  --- The bytes of a frame of `kind` carrying `payload`.
  frame: function(kind: integer, payload: string): string
  --- The frames `reader` gives, `buffered` (bytes already read from it)
  --- first.
  frames: function(reader: Stream.Reader, buffered?: string): Frames
  --- The message a client reads in a frame from the server.
  decode: function(frame: Frame, box_key: string): (Received | false) | (nil, Failure)
  --- The payload a client logs in with.
  client_info: function(secret: Key.Secret, box_key: string, nonce?: string): string
end

DerpWire.MAGIC = MAGIC
DerpWire.HEAD_BYTES = HEAD_BYTES
DerpWire.KEY_BYTES = KEY_BYTES
DerpWire.SERVER_KEY = SERVER_KEY
DerpWire.CLIENT_INFO = CLIENT_INFO
DerpWire.SERVER_INFO = SERVER_INFO
DerpWire.SEND_PACKET = SEND_PACKET
DerpWire.RECV_PACKET = RECV_PACKET
DerpWire.KEEP_ALIVE = KEEP_ALIVE
DerpWire.NOTE_PREFERRED = NOTE_PREFERRED
DerpWire.PEER_GONE = PEER_GONE
DerpWire.PEER_PRESENT = PEER_PRESENT
DerpWire.PING = PING
DerpWire.PONG = PONG
DerpWire.HEALTH = HEALTH
DerpWire.RESTARTING = RESTARTING
DerpWire.DISCONNECTED = DISCONNECTED
DerpWire.frame = frame_of
DerpWire.frames = frames_of
DerpWire.decode = decode
DerpWire.client_info = client_info

return DerpWire
