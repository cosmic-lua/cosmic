--- Tailscale's control channel, "ts2021": Noise_IK_25519_ChaChaPoly_BLAKE2s
--- between a machine and its control server, byte for byte as Go's
--- `tailscale.com/control/controlbase` speaks it, and the framed stream
--- the handshake leaves.
---
--- The machine (the initiator) knows the server's public key before it
--- starts, and sends its own machine key sealed in the first message,
--- so one round trip authenticates both. The handshake binds the
--- protocol version, which Tailscale sets to the client's capability
--- version, through the prologue "Tailscale Control Protocol v<version>".
---
---     local init = Noise.initiate(machine, control_public, 130)
---     assert(conn:write(init.message))
---     local noise = assert(Noise.finish(init, conn, conn))
---     assert(noise:write("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"))
---
--- The split is Go's: [`Noise.initiate`] makes the first message alone,
--- so it can ride in the HTTP request that switches the connection to
--- this protocol ([`cosmic.tailnet.control`] sends it in a header), and
--- [`Noise.finish`] reads the server's answer. [`Noise.client`] does
--- both over a stream already open. [`Noise.accept`] is the server's
--- side, for a test's control server or a tool.
---
--- After the handshake, [`Noise.Conn`] is a [`Stream.Reader`] and a
--- [`Stream.Writer`] at once: each write is sealed into frames of at most
--- [`Noise.MAX_MESSAGE`] bytes (a type byte 4, a big-endian length of two
--- bytes, the ciphertext and its tag), and a read gives the plaintext of
--- the frames as they come. One task may read while another writes, as
--- [`cosmic.http.h2`]'s reader and writer tasks do; two reads at once
--- take turns, and so do two writes. A frame that does not open, one of
--- another type, and one longer than [`Noise.MAX_MESSAGE`] end the
--- reading side for good, as a failed write ends the writing side.
--- @public

local Cipher = require("cosmic.cipher")
local Failure = require("cosmic.failure")
local Hash = require("cosmic.hash")
local Key = require("cosmic.key")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")

local PROTOCOL_NAME <const> = "Noise_IK_25519_ChaChaPoly_BLAKE2s"
local PROLOGUE_PREFIX <const> = "Tailscale Control Protocol v"

local TYPE_INITIATION <const> = 1
local TYPE_RESPONSE <const> = 2
local TYPE_ERROR <const> = 3
local TYPE_RECORD <const> = 4

local HEADER <const> = 3
local INITIATION_HEADER <const> = 5
local INITIATION_PAYLOAD <const> = 96
local RESPONSE_PAYLOAD <const> = 48
local TAG <const> = 16
local MAX_MESSAGE <const> = 4096
local MAX_PLAINTEXT <const> = MAX_MESSAGE - HEADER - TAG

--- One direction's turn: who reads, or who writes, now. A second caller
--- waits for the first to end, so two tasks never interleave a frame.
local record Turn
  --- Whether a caller holds it.
  mut busy: boolean
  --- The callers that wait for it, made by the first: a Notifier is made
  --- only in a run, and a connection is used outside one too.
  mut waiters?: Poll.Notifier
end

--- Waits for `turn`, then holds it; nil and why when the wait fails.
local function take(turn: Turn): (true) | (nil, Failure)
  while turn.busy do
    local waiters = turn.waiters or Poll.notifier()
    turn.waiters = waiters
    local ok, why = waiters:wait()
    if ok == nil then return nil, why end
  end
  turn.busy = true
  return true
end

--- Gives `turn` up, waking the next caller.
local function give(turn: Turn)
  turn.busy = false
  local waiters = turn.waiters
  if waiters ~= nil then waiters:notify_one() end
end

--- A turn held by a `<close>` local, given back when its block ends,
--- however it ends.
local class Holding
  turn: Turn

  function __close(self)
    give(self.turn)
  end
end

--- The nonce of the `n`th message of a direction: 4 zero bytes and `n`
--- as 8 big-endian bytes. It is big-endian where WireGuard's is
--- little-endian.
local function nonce(n: integer): string
  return "\0\0\0\0" .. string.pack(">I8", n)
end

--- BLAKE2s(h || data): the Noise MixHash.
local function mix_hash(h: string, data: string): string
  return Hash.digest("blake2s", h .. data)
end

--- The Noise MixKey of the X25519 of `secret` and `public` into `ck`: 64
--- bytes, the new chaining key and then the key of the next sealed
--- field, or nil and why for a public key of low order.
local function mix_dh(ck: string, secret: Key.Secret, public: Key.Public): (string) | (nil, Failure)
  local shared, why = secret:agree(public)
  if shared == nil then return nil, why end
  return Hash.hkdf("blake2s", shared, ck, "", 64)
end

--- The handshake's state at its start, given the version and the
--- server's static key, as both sides compute it.
local function start(version: integer, control: string): string, string
  local h = Hash.digest("blake2s", PROTOCOL_NAME)
  local ck = h
  h = mix_hash(h, PROLOGUE_PREFIX .. tostring(version))
  h = mix_hash(h, control)
  return h, ck
end

--- The two transport keys of the handshake's end: the initiator's
--- sending key, then the responder's.
local function split(ck: string): string, string
  local both = Hash.hkdf("blake2s", "", ck, "", 64)
  return both:sub(1, 32), both:sub(33, 64)
end

local function refuse(message: string): Failure
  return Failure.new("tailnet.noise: " .. message)
end

--- Whether `why` is a failure a read can be tried again after.
local function passing(why: Failure): boolean
  return why.kind == "timeout" or why.kind == "cancelled"
end

--- Reads from `source` until `buffer` holds `n` bytes: the buffer, or
--- false where the source ended first, or nil and its failure.
local function fill(source: Stream.Reader, buffer: string, n: integer): (string | false) | (nil, Failure)
  local parts: mut {string} = { buffer }
  local have = #buffer
  while have < n do
    local chunk, why = source:read(n - have)
    if chunk == nil then return nil, why end
    if chunk == false then return false end
    parts[#parts + 1] = chunk
    have = have + #chunk
  end
  return table.concat(parts)
end

--- Reads exactly `n` bytes, failing where the source ends first.
local function read_exactly(source: Stream.Reader, n: integer, what: string): (string) | (nil, Failure)
  local got, why = fill(source, "", n)
  if got == nil then return nil, why end
  if got == false then return nil, refuse("the stream ended inside " .. what) end
  return got
end

local record Noise
  --- A secured connection, a [`Stream.Reader`] and a [`Stream.Writer`]
  --- at once: what [`Noise.finish`], [`Noise.client`] and
  --- [`Noise.accept`] return. `close` ends both sides and closes the
  --- stream beneath; `abort` is `close`.
  interface Conn is Stream.Reader, Stream.Writer
    --- The protocol version the handshake agreed on: the client's
    --- capability version.
    version: integer
    --- The peer's long-term public key: the server's for a client, the
    --- machine key the client proved for a server.
    peer: Key.Public
    --- The handshake's hash, 32 bytes, which binds a message to this one
    --- connection.
    handshake_hash: string
  end

  --- What [`Noise.initiate`] and [`Noise.accept`] take besides their
  --- arguments.
  record Options
    --- The ephemeral key of this side's handshake, drawn fresh when nil.
    --- Only a test of fixed vectors gives one: a key used twice gives
    --- its secrets away.
    ephemeral?: Key.Secret
    --- For [`Noise.accept`]: the initiation, the 101 bytes the client
    --- sent before the stream (in an HTTP header); nil to read it from
    --- the stream.
    initiation?: string
  end

  --- The first half of a client's handshake, from [`Noise.initiate`].
  record Initiation
    --- The 101 bytes to send the server: the version (2 bytes), the type
    --- 1, the payload's length 96, the ephemeral public key, the sealed
    --- machine key and the tag.
    message: string
    --- The protocol version it was made for.
    version: integer
    --- Internal: the handshake's hash so far.
    h: string
    --- Internal: the chaining key so far.
    ck: string
    --- Internal: the machine key.
    machine: Key.Secret
    --- Internal: the ephemeral key.
    ephemeral: Key.Secret
    --- Internal: the server's key.
    control: Key.Public
    --- Internal: set once [`Noise.finish`] has taken it.
    mut used: boolean
  end

  --- The most bytes of one frame, its header included: 4096.
  MAX_MESSAGE: integer
  --- The most plaintext one frame carries: 4077, which a write is cut
  --- into.
  MAX_PLAINTEXT: integer
end

--- What [`Noise.Conn`] is: the state of each direction.
local class Secured is Noise.Conn

  --- Internal: where the frames come from.
  source: Stream.Reader
  --- Internal: where the frames go.
  sink: Stream.Writer
  --- Internal: the key that opens what comes, nil once reading has ended.
  mut rx_key?: string
  --- Internal: the key that seals what goes, nil once writing has ended.
  mut tx_key?: string
  --- Internal: the count of frames opened.
  mut rx_count: integer
  --- Internal: the count of frames sealed.
  mut tx_count: integer
  --- Internal: bytes read from `source` and not yet a whole frame.
  mut raw: string
  --- Internal: plaintext opened and not yet read.
  mut plain: string
  --- Internal: why reading ended, kept for every later read.
  mut rx_failure?: Failure
  --- Internal: why writing ended, kept for every later write.
  mut tx_failure?: Failure
  --- Internal: whether `source` ended between frames.
  mut ended: boolean
  --- Internal: whether the connection was closed.
  mut closed: boolean
  --- Internal: the reading side's turn.
  read_turn: Turn
  --- Internal: the writing side's turn.
  write_turn: Turn

  --- Ends both sides and closes the stream beneath, the reader and the
  --- writer; a read or write that waits fails. Safe to call more than once.
  function close(self): (true) | (nil, Failure)
    if self.closed then return true end
    self.closed = true
    -- Drop the keys so the session's secrets are not kept past it.
    self.rx_key, self.tx_key = nil, nil
    local ok, why = self.source:close()
    local ok2, why2 = self.sink:close()
    if ok == nil then return nil, why end
    if ok2 == nil then return nil, why2 end
    return true
  end

  --- Closes it, as `close` does: a Writer's abort, which discards
  --- nothing a frame already sent.
  function abort(self): (true) | (nil, Failure)
    return self:close()
  end

  --- `close`, for a `<close>` local.
  function __close(self)
    local _, _ = self:close()
  end

  --- Internal: reads into `self.raw` until it holds `n` bytes: `self.raw`,
  --- false where the stream ended first, or nil and why. Bytes read before
  --- a failure stay in `self.raw`, so a read after a timeout resumes the
  --- frame where it stopped.
  function fill_raw(self, n: integer): (string | false) | (nil, Failure)
    while #self.raw < n do
      local chunk, why = self.source:read(n - #self.raw)
      if chunk == nil then return nil, why end
      if chunk == false then return false end
      self.raw = self.raw .. chunk
    end
    return self.raw
  end

  --- Internal: opens the next frame into `self.plain`: true, false where the stream
  --- ended between frames, or nil and why.
  function open_frame(self): (boolean) | (nil, Failure)
    local got, why = self:fill_raw(HEADER)
    if got == nil then
      if not passing(why) then self.rx_failure = why end
      return nil, why
    end
    if got == false then
      if self.raw ~= "" then
        local failure = refuse("the stream ended inside a frame")
        self.rx_failure = failure
        return nil, failure
      end
      self.ended = true
      return false
    end
    local kind, length = string.unpack(">BI2", got)
    local total = HEADER + length
    if total > MAX_MESSAGE then
      local failure = refuse(("a frame of %s is past the most, %d"):format(String.counted(total, "byte"), MAX_MESSAGE))
      self.rx_failure = failure
      return nil, failure
    end
    local whole, why2 = self:fill_raw(total)
    if whole == nil then
      if not passing(why2) then self.rx_failure = why2 end
      return nil, why2
    end
    if whole == false then
      local failure = refuse("the stream ended inside a frame")
      self.rx_failure = failure
      return nil, failure
    end
    self.raw = whole:sub(total + 1)
    if kind ~= TYPE_RECORD then
      local failure = refuse(("a frame of type %d, not 4"):format(kind))
      self.rx_failure = failure
      return nil, failure
    end
    local key = self.rx_key
    if key == nil then return nil, refuse("the connection is closed") end
    local plain = Cipher.open("chacha20-poly1305", key, nonce(self.rx_count), whole:sub(HEADER + 1, total))
    self.rx_count = self.rx_count + 1
    if plain == nil then
      -- Out of step with the peer from here on: never open another.
      self.rx_key = nil
      local failure = refuse("a frame does not open")
      self.rx_failure = failure
      return nil, failure
    end
    self.plain = plain
    return true
  end

  --- The next plaintext, at most `max_bytes` of it (all that one frame
  --- opened when nil), `false` where the stream ended between frames, or
  --- nil and a [`Failure`]: the stream's own, which a "timeout" or
  --- "cancelled" one leaves the connection usable after, or one that ends
  --- reading for good. An empty frame, which the protocol allows, is
  --- passed over. Raises on a `max_bytes` below 1.
  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    if max_bytes ~= nil and max_bytes < 1 then
      error("tailnet.noise: max_bytes must be at least 1", 2)
    end
    local ok, why = take(self.read_turn)
    if ok == nil then return nil, why end
    local _ <close>: Holding = { turn = self.read_turn }
    while self.plain == "" do
      if self.closed then return nil, refuse("the connection is closed") end
      local failure = self.rx_failure
      if failure ~= nil then return nil, failure end
      if self.ended then return false end
      local opened, why2 = self:open_frame()
      if opened == nil then return nil, why2 end
      if opened == false then return false end
    end
    local n = max_bytes or #self.plain
    local out = self.plain:sub(1, n)
    self.plain = self.plain:sub(n + 1)
    return out
  end

  --- Seals `data` into frames of at most [`MAX_PLAINTEXT`] bytes each
  --- and writes them in one write of the stream: true, or nil and a
  --- [`Failure`], after which every write fails, since the peer's count of
  --- frames may no longer be this side's. An empty `data` sends nothing.
  function write(self, data: string): (true) | (nil, Failure)
    local ok, why = take(self.write_turn)
    if ok == nil then return nil, why end
    local _ <close>: Holding = { turn = self.write_turn }
    if self.closed then return nil, refuse("the connection is closed") end
    local failure = self.tx_failure
    if failure ~= nil then return nil, failure end
    local key = self.tx_key
    if key == nil then return nil, refuse("the connection is closed") end
    local frames: mut {string} = {}
    for at = 1, #data, MAX_PLAINTEXT do -- integer step
      local piece = data:sub(at, at + MAX_PLAINTEXT - 1)
      local sealed = Cipher.seal("chacha20-poly1305", key, nonce(self.tx_count), piece)
      self.tx_count = self.tx_count + 1
      frames[#frames + 1] = string.pack(">BI2", TYPE_RECORD, #sealed) .. sealed
    end
    if #frames == 0 then return true end
    local wrote, why2 = self.sink:write(table.concat(frames))
    if wrote == nil then
      self.tx_failure = why2
      self.tx_key = nil
      return nil, why2
    end
    return true
  end
end

local function new_conn(source: Stream.Reader, sink: Stream.Writer, version: integer, peer: Key.Public,
                        h: string, rx_key: string, tx_key: string): Noise.Conn
  local c: Secured = {
    version = version, peer = peer, handshake_hash = h, source = source, sink = sink, rx_key = rx_key,
    tx_key = tx_key, rx_failure = nil, tx_failure = nil, skip = nil, rx_count = 0, tx_count = 0, raw = "", plain = "", ended = false, closed = false,
    read_turn = { busy = false }, write_turn = { busy = false },
  }
  return c
end

Noise.MAX_MESSAGE = MAX_MESSAGE
Noise.MAX_PLAINTEXT = MAX_PLAINTEXT

--- The first half of a client's handshake: `machine`'s side of Noise IK
--- with the server whose key is `control`, at protocol `version` (0 to
--- 65535: Tailscale sends its capability version). Its `message` goes
--- to the server; [`Noise.finish`] takes the rest. Nothing is sent or
--- read here. Raises on keys that are not X25519, a version out of range,
--- and a `control` of low order, which no server has.
function Noise.initiate(machine: Key.Secret, control: Key.Public, version: integer,
                        opts?: Noise.Options): Noise.Initiation
  if machine.alg ~= "x25519" or control.alg ~= "x25519" then
    error("tailnet.noise: the machine and control keys are X25519", 2)
  end
  if math.type(version) ~= "integer" or version < 0 or version > 0xffff then
    error("tailnet.noise: the version is an integer from 0 to 65535", 2)
  end
  local ephemeral = opts and opts.ephemeral or Key.generate("x25519")
  local h, ck = start(version, control.bytes)
  -- -> e, es, s, ss
  h = mix_hash(h, ephemeral.public.bytes)
  local both_ck1, why = mix_dh(ck, ephemeral, control)
  if both_ck1 == nil then error("tailnet.noise: es: " .. tostring(why), 2) end
  local ck1, k1 = both_ck1:sub(1, 32), both_ck1:sub(33, 64)
  local sealed = Cipher.seal("chacha20-poly1305", k1, nonce(0), machine.public.bytes, h)
  h = mix_hash(h, sealed)
  local both_ck2, why2 = mix_dh(ck1, machine, control)
  if both_ck2 == nil then error("tailnet.noise: ss: " .. tostring(why2), 2) end
  local ck2, k2 = both_ck2:sub(1, 32), both_ck2:sub(33, 64)
  local tag = Cipher.seal("chacha20-poly1305", k2, nonce(0), "", h)
  h = mix_hash(h, tag)
  local message = string.pack(">I2BI2", version, TYPE_INITIATION, INITIATION_PAYLOAD) .. ephemeral.public.bytes ..
    sealed .. tag
  return {
    message = message, version = version, h = h, ck = ck2, machine = machine, ephemeral = ephemeral,
    control = control, used = false,
  }
end

--- The second half of a client's handshake: reads the server's response
--- to `init` from `source` and returns the secured connection, which
--- reads `source` and writes `sink` from then on and closes both when it
--- closes. Nil and a [`Failure`] where the server sent an error frame
--- (its words in the message: unauthenticated, a hint alone), a frame of
--- another type or length, or a response that does not open: the server
--- does not hold the key `init` was made for. Raises on an `init` already
--- finished.
function Noise.finish(init: Noise.Initiation, source: Stream.Reader, sink: Stream.Writer): (Noise.Conn) | (nil, Failure)
  if init.used then error("tailnet.noise: an initiation finishes once", 2) end
  init.used = true
  local header, why = read_exactly(source, HEADER, "the handshake's response")
  if header == nil then return nil, why end
  local kind, length = string.unpack(">BI2", header)
  if kind == TYPE_ERROR then
    local words = read_exactly(source, length, "the server's error")
    return nil, refuse(("the server refused the handshake: %q"):format(words or ""))
  end
  if kind ~= TYPE_RESPONSE then
    return nil, refuse(("the handshake's response is of type %d, not 2"):format(kind))
  end
  if length ~= RESPONSE_PAYLOAD then
    return nil, refuse(("the handshake's response is %s, not 48"):format(String.counted(length, "byte")))
  end
  local payload, why2 = read_exactly(source, RESPONSE_PAYLOAD, "the handshake's response")
  if payload == nil then return nil, why2 end
  -- <- e, ee, se
  local server_ephemeral = assert(Key.public("x25519", payload:sub(1, 32)))
  local h = mix_hash(init.h, server_ephemeral.bytes)
  local both_ck1, why3 = mix_dh(init.ck, init.ephemeral, server_ephemeral)
  if both_ck1 == nil then return nil, refuse("ee: " .. tostring(why3)) end
  local ck1 = both_ck1:sub(1, 32)
  local both_ck2, why4 = mix_dh(ck1, init.machine, server_ephemeral)
  if both_ck2 == nil then return nil, refuse("se: " .. tostring(why4)) end
  local ck2, k = both_ck2:sub(1, 32), both_ck2:sub(33, 64)
  local tag = payload:sub(33)
  if Cipher.open("chacha20-poly1305", k, nonce(0), tag, h) == nil then
    return nil, refuse("the handshake's response does not open: the server does not hold the control key")
  end
  h = mix_hash(h, tag)
  local c1, c2 = split(ck2)
  return new_conn(source, sink, init.version, init.control, h, c2, c1)
end

--- Both halves of a client's handshake over a stream already open:
--- writes [`Noise.initiate`]'s message to `sink`, then [`Noise.finish`]es.
--- Nil and a [`Failure`] where the write or the handshake fails.
function Noise.client(source: Stream.Reader, sink: Stream.Writer, machine: Key.Secret, control: Key.Public,
                      version: integer, opts?: Noise.Options): (Noise.Conn) | (nil, Failure)
  local init = Noise.initiate(machine, control, version, opts)
  local ok, why = sink:write(init.message)
  if ok == nil then return nil, why end
  return Noise.finish(init, source, sink)
end

--- Writes an error frame, as Go's server does before it refuses a
--- handshake, and returns the refusal.
local function refuse_client(sink: Stream.Writer, words: string): Failure
  local _, _ = sink:write(string.pack(">BI2", TYPE_ERROR, #words) .. words)
  return refuse("refused the client's handshake: " .. words)
end

--- The server's side of the handshake, as the holder of `control`: reads
--- the client's initiation from `source` (or takes `opts.initiation`),
--- writes the response to `sink`, and returns the secured connection,
--- whose `peer` is the machine key the client proved and whose `version`
--- the one it asked for. Nil and a [`Failure`] for an initiation of the
--- wrong type or size (an error frame is sent first, as Go's server
--- sends one) or one not sealed to `control`.
function Noise.accept(source: Stream.Reader, sink: Stream.Writer, control: Key.Secret,
                      opts?: Noise.Options): (Noise.Conn) | (nil, Failure)
  if control.alg ~= "x25519" then error("tailnet.noise: the control key is X25519", 2) end
  local o: Noise.Options = opts or {}
  local init = o.initiation
  if init == nil then
    local header, why = read_exactly(source, INITIATION_HEADER, "the handshake's initiation")
    if header == nil then return nil, why end
    local _, kind, length = string.unpack(">I2BI2", header)
    if kind ~= TYPE_INITIATION then
      return nil, refuse_client(sink, "unexpected handshake message type")
    end
    if length ~= INITIATION_PAYLOAD then
      return nil, refuse_client(sink, "wrong handshake initiation length")
    end
    local payload, why2 = read_exactly(source, INITIATION_PAYLOAD, "the handshake's initiation")
    if payload == nil then return nil, why2 end
    init = header .. payload
  elseif #init ~= INITIATION_HEADER + INITIATION_PAYLOAD then
    return nil, refuse_client(sink, "wrong handshake initiation size")
  end
  local version, kind, length = string.unpack(">I2BI2", init)
  if kind ~= TYPE_INITIATION then
    return nil, refuse_client(sink, "unexpected handshake message type")
  end
  if length ~= INITIATION_PAYLOAD then
    return nil, refuse_client(sink, "wrong handshake initiation length")
  end
  local h, ck = start(version, control.public.bytes)
  local client_ephemeral = assert(Key.public("x25519", init:sub(6, 37)))
  h = mix_hash(h, client_ephemeral.bytes)
  local both_ck1, why3 = mix_dh(ck, control, client_ephemeral)
  if both_ck1 == nil then return nil, refuse("es: " .. tostring(why3)) end
  local ck1, k1 = both_ck1:sub(1, 32), both_ck1:sub(33, 64)
  local sealed = init:sub(38, 85)
  local machine_bytes = Cipher.open("chacha20-poly1305", k1, nonce(0), sealed, h)
  if machine_bytes == nil then return nil, refuse("the client's machine key does not open") end
  h = mix_hash(h, sealed)
  local machine = assert(Key.public("x25519", machine_bytes))
  local both_ck2, why4 = mix_dh(ck1, control, machine)
  if both_ck2 == nil then return nil, refuse("ss: " .. tostring(why4)) end
  local ck2, k2 = both_ck2:sub(1, 32), both_ck2:sub(33, 64)
  local tag = init:sub(86, 101)
  if Cipher.open("chacha20-poly1305", k2, nonce(0), tag, h) == nil then
    return nil, refuse("the client's initiation tag does not open")
  end
  h = mix_hash(h, tag)
  -- <- e, ee, se
  local ephemeral = o.ephemeral or Key.generate("x25519")
  h = mix_hash(h, ephemeral.public.bytes)
  local both_ck3, why5 = mix_dh(ck2, ephemeral, client_ephemeral)
  if both_ck3 == nil then return nil, refuse("ee: " .. tostring(why5)) end
  local ck3 = both_ck3:sub(1, 32)
  local both_ck4, why6 = mix_dh(ck3, ephemeral, machine)
  if both_ck4 == nil then return nil, refuse("se: " .. tostring(why6)) end
  local ck4, k4 = both_ck4:sub(1, 32), both_ck4:sub(33, 64)
  local response_tag = Cipher.seal("chacha20-poly1305", k4, nonce(0), "", h)
  h = mix_hash(h, response_tag)
  local ok, why7 = sink:write(string.pack(">BI2", TYPE_RESPONSE, RESPONSE_PAYLOAD) .. ephemeral.public.bytes ..
      response_tag)
  if ok == nil then return nil, why7 end
  local c1, c2 = split(ck4)
  return new_conn(source, sink, version, machine, h, c1, c2)
end

return Noise
