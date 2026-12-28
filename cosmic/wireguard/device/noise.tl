--- WireGuard's messages and its handshake, Noise_IKpsk2_25519_ChaChaPoly_BLAKE2s,
--- byte for byte as wireguard-go (Tailscale's fork) writes and reads
--- them: the handshake initiation and response, the cookie reply, the
--- transport header, mac1 and mac2. Every step takes its randomness
--- (ephemeral keys, indices, nonces) and its time as arguments, so fixed
--- inputs give fixed bytes; [`cosmic.wireguard.device`] draws them and
--- runs the protocol around these steps.
---
--- A handshake is hybrid where both peers agree (Tailscale's
--- Noise_IKhfs+psk2_25519+MLKEM768_ChaChaPoly_BLAKE2s): the initiation
--- carries an ML-KEM-768 encapsulation key and the response a ciphertext
--- to it, mixed into the keys, so a recording of the handshake stays
--- private against a quantum computer. Neither peer falls back to the
--- other kind.
---
--- The handshake steps fail, with nil and why, on a message that does not
--- authenticate and on a peer's key of low order. They never raise on a
--- message's bytes.

local Cipher = require("cosmic.cipher")
local Hash = require("cosmic.hash")
local Key = require("cosmic.key")
local NoiseState = require("internal.cosmic.noise_state")
local raw = require("internal.cosmic.cipher")

local CONSTRUCTION <const> = "Noise_IKpsk2_25519_ChaChaPoly_BLAKE2s"
local HYBRID_CONSTRUCTION <const> = "Noise_IKhfs+psk2_25519+MLKEM768_ChaChaPoly_BLAKE2s"
local IDENTIFIER <const> = "WireGuard v1 zx2c4 Jason@zx2c4.com"
local LABEL_MAC1 <const> = "mac1----"
local LABEL_COOKIE <const> = "cookie--"
--- The high bit of a handshake message's type word, which Tailscale sets
--- on a hybrid handshake sent again: a hint, never authenticated.
local RETRY_BIT <const> = 0x80000000
--- An ML-KEM-768 encapsulation key and ciphertext, in bytes.
local KEM_PUBLIC <const> = 1184
local KEM_CIPHERTEXT <const> = 1088
local TAG <const> = 16
local ZERO32 <const> = string.rep("\0", 32)

--- The state one side holds between handshake messages: Noise's own and
--- what each side has sent.
local record Handshake
  --- The running hash, chaining key and key of the handshake.
  mut state: NoiseState.State
  --- Whether this is the hybrid handshake.
  hybrid: boolean
  --- This side's ephemeral X25519 key, once it has sent one.
  mut ephemeral?: Key.Secret
  --- This side's ML-KEM-768 key, the initiator's in a hybrid handshake.
  kem?: Key.Secret
  --- The other side's ephemeral public key, 32 bytes, once received.
  mut remote_ephemeral?: string
  --- The other side's ML-KEM-768 key, the responder's view of the
  --- initiator's in a hybrid handshake.
  remote_kem?: Key.Public
  --- The other side's static public key, 32 bytes.
  remote_static?: string
  --- The index the other side chose, which this side's messages name.
  mut remote_index?: integer
  --- Whether the message read set the retry bit.
  retry?: boolean
end

--- What [`Noise.initiation`] takes.
local record InitiationInput
  --- This side's static key.
  static: Key.Secret
  --- The responder's static public key, 32 bytes.
  remote_static: string
  --- [`Noise.static_static`] of the two.
  static_static: string
  --- A fresh ephemeral X25519 key.
  ephemeral: Key.Secret
  --- The index this side chose for the handshake.
  index: integer
  --- The 12-byte TAI64N time ([`Noise.tai64n`]).
  timestamp: string
  --- A fresh ML-KEM-768 key, for a hybrid handshake.
  kem?: Key.Secret
  --- Sets the retry bit (hybrid only, as Tailscale sends it).
  retry?: boolean
end

--- What [`Noise.response`] takes, besides the responder's state.
local record ResponseInput
  --- A fresh ephemeral X25519 key.
  ephemeral: Key.Secret
  --- The index this side chose.
  index: integer
  --- The preshared key, 32 bytes (zeros for none).
  psk: string
  --- For a hybrid handshake: encapsulates to the initiator's ML-KEM key,
  --- returning the ciphertext and the shared secret.
  encapsulate?: function(Key.Public): (string, string)
end

local record Noise
  type Handshake = Handshake
  type InitiationInput = InitiationInput
  type ResponseInput = ResponseInput

  --- The message types: the low byte of a message's first word.
  INITIATION: integer
  RESPONSE: integer
  COOKIE_REPLY: integer
  TRANSPORT: integer

  --- The sizes of the messages, in bytes, mac1 and mac2 included.
  INITIATION_SIZE: integer
  RESPONSE_SIZE: integer
  HYBRID_INITIATION_SIZE: integer
  HYBRID_RESPONSE_SIZE: integer
  COOKIE_REPLY_SIZE: integer
  --- A transport message's header: type, receiver index and counter.
  TRANSPORT_HEADER_SIZE: integer
  --- The smallest transport message, a keepalive: a header and a tag.
  KEEPALIVE_SIZE: integer
end

Noise.INITIATION = 1
Noise.RESPONSE = 2
Noise.COOKIE_REPLY = 3
Noise.TRANSPORT = 4
Noise.INITIATION_SIZE = 148
Noise.RESPONSE_SIZE = 92
Noise.HYBRID_INITIATION_SIZE = 148 + KEM_PUBLIC + TAG
Noise.HYBRID_RESPONSE_SIZE = 92 + KEM_CIPHERTEXT + TAG
Noise.COOKIE_REPLY_SIZE = 64
Noise.TRANSPORT_HEADER_SIZE = 16
Noise.KEEPALIVE_SIZE = 32

local function blake2s(data: string): string
  return Hash.digest("blake2s", data)
end

--- A handshake's state at its start, for messages to the holder of the
--- static key `responder`.
local function start(hybrid: boolean, responder: string): NoiseState.State
  local state = NoiseState.new(if hybrid then HYBRID_CONSTRUCTION else CONSTRUCTION end, IDENTIFIER, "little")
  state:mix_hash(responder)
  return state
end

--- Mixes the ephemeral public key `public` into `state`, as each psk
--- handshake does: into the hash, and as a key too.
local function mix_ephemeral(state: NoiseState.State, public: string)
  state:mix_key(public)
  state:mix_hash(public)
end

--- The 12-byte ChaCha20-Poly1305 nonce of `counter`: four zero bytes and
--- the counter, little-endian, as WireGuard numbers its messages.
local function nonce_of(counter: integer): string
  return string.pack("<I4i8", 0, counter)
end

local function x25519(bytes: string): Key.Public
  return (assert(Key.public("x25519", bytes)))
end

--- The first word of a handshake message: its type, with the retry bit
--- where `retry` is set.
local function type_word(kind: integer, retry: boolean): string
  local bit = if retry == true then RETRY_BIT else 0 end
  return string.pack("<I4", kind | bit)
end

--- The type of `message` and whether it has the retry bit; nil where it
--- is shorter than a word.
function Noise.kind(message: string): (integer, boolean) | (nil)
  if #message < 4 then return nil end
  local word = string.unpack("<I4", message)
  return word & ~RETRY_BIT, (word & RETRY_BIT) ~= 0
end

--- The 32 bytes this side's static key `secret` shares with a peer's
--- static `public` key, computed once for a peer: nil where the peer's
--- key is of low order, which leaves the peer unable to handshake, as in
--- wireguard-go.
function Noise.static_static(secret: Key.Secret, public: string): string?
  local shared = secret:agree(x25519(public))
  return shared
end

--- The key mac1 is computed under, for messages to the holder of
--- `public` (32 bytes).
function Noise.mac1_key(public: string): string
  return blake2s(LABEL_MAC1 .. public)
end

--- The key a cookie reply to the holder of `public` is sealed under.
function Noise.cookie_key(public: string): string
  return blake2s(LABEL_COOKIE .. public)
end

--- A 16-byte keyed BLAKE2s.
local function mac(key: string, data: string): string
  return Hash.blake2s(data, { key = key, size = 16 })
end

--- `message`, a handshake message whose last 32 bytes are placeholders,
--- with its mac1 under `mac1_key` and its mac2 under `cookie` (zeros
--- without one). Returns the message and its mac1, which a cookie reply
--- to it is bound to.
function Noise.add_macs(message: string, mac1_key: string, cookie?: string): (string, string)
  local body = message:sub(1, #message - 32)
  local mac1 = mac(mac1_key, body)
  local mac2 = string.rep("\0", 16)
  if cookie ~= nil then mac2 = mac(cookie, body .. mac1) end
  return body .. mac1 .. mac2, mac1
end

--- Whether `message`'s mac1 is right under `mac1_key`, this side's own.
function Noise.check_mac1(message: string, mac1_key: string): boolean
  local n = #message
  if n < 32 then return false end
  return Hash.equal(mac(mac1_key, message:sub(1, n - 32)), message:sub(n - 31, n - 16))
end

--- The cookie of `source` (the bytes naming where a message came from)
--- under the 32-byte `secret`.
function Noise.cookie(secret: string, source: string): string
  return mac(secret, source)
end

--- Whether `message`'s mac2 is right for `cookie`.
function Noise.check_mac2(message: string, cookie: string): boolean
  local n = #message
  if n < 32 then return false end
  return Hash.equal(mac(cookie, message:sub(1, n - 16)), message:sub(n - 15, n))
end

--- A cookie reply to `message`, a handshake message whose sender chose
--- `receiver`: `cookie` sealed with XChaCha20-Poly1305 under `cookie_key`
--- (this side's own) and the 24-byte `nonce`, bound to the message's mac1.
function Noise.cookie_reply(message: string, receiver: integer, cookie_key: string, cookie: string,
                            nonce: string): string
  local n = #message
  local mac1 = message:sub(n - 31, n - 16)
  return string.pack("<I4I4", Noise.COOKIE_REPLY, receiver) .. nonce ..
    Cipher.seal("xchacha20-poly1305", cookie_key, nonce, cookie, mac1)
end

--- The receiver index of a cookie reply, a response or a transport
--- message: the second word for the first and last, the third for a
--- response. Nil where the message is too short to hold it.
function Noise.receiver(message: string): integer?
  local kind = Noise.kind(message)
  local at = if kind == Noise.RESPONSE then 9 else 5 end
  if #message < at + 3 then return nil end
  return (string.unpack("<I4", message, at))
end

--- The cookie in `reply`, opened under `cookie_key` (the peer's) and
--- bound to `last_mac1`, the mac1 of the message it answers; nil where
--- it does not open.
function Noise.open_cookie(reply: string, cookie_key: string, last_mac1: string): string?
  if #reply ~= Noise.COOKIE_REPLY_SIZE then return nil end
  -- After the type (4 bytes) and the receiver index (4), the nonce, then the sealed cookie.
  local after = 8 + Cipher.extended_nonce_length
  local cookie = Cipher.open("xchacha20-poly1305", cookie_key, reply:sub(9, after), reply:sub(after + 1), last_mac1)
  return cookie
end

--- The handshake initiation `input` describes, with zero macs for
--- [`Noise.add_macs`], and the initiator's state. Nil and why where the
--- responder's key is of low order.
function Noise.initiation(input: InitiationInput): (string, Handshake) | (nil, string)
  local kem = input.kem
  local hybrid = kem ~= nil
  local state = start(hybrid, input.remote_static)
  local ephemeral = input.ephemeral.public.bytes
  mix_ephemeral(state, ephemeral)
  if state:mix_dh(input.ephemeral, x25519(input.remote_static)) == nil then
    return nil, "the responder's key is of low order"
  end
  local kem_sealed = if kem ~= nil then state:seal(kem.public.bytes) else "" end
  local static = state:seal(input.static.public.bytes)
  if input.static_static == ZERO32 then return nil, "the responder's key is of low order" end
  state:mix_key(input.static_static)
  local timestamp = state:seal(input.timestamp)
  local message = type_word(Noise.INITIATION, hybrid and input.retry == true) ..
    string.pack("<I4", input.index) .. ephemeral .. kem_sealed .. static .. timestamp ..
    string.rep("\0", 32)
  return message, {
    state = state, hybrid = hybrid, ephemeral = input.ephemeral, kem = kem, remote_static = input.remote_static,
  }
end

--- The first half of reading an initiation, as far as the sender's
--- static key: the responder's state so far, and the sender's static
--- public key (32 bytes), by which the caller finds the peer. Nil and why
--- where it does not open. `message` is a whole initiation of either size.
function Noise.read_initiation(static: Key.Secret, message: string): (Handshake) | (nil, string)
  local hybrid = #message == Noise.HYBRID_INITIATION_SIZE
  if not hybrid and #message ~= Noise.INITIATION_SIZE then
    return nil, "not an initiation's size"
  end
  local kind, retry = Noise.kind(message)
  if kind ~= Noise.INITIATION then return nil, "not an initiation" end
  local state = start(hybrid, static.public.bytes)
  local ephemeral = message:sub(9, 40)
  mix_ephemeral(state, ephemeral)
  if state:mix_dh(static, x25519(ephemeral)) == nil then
    return nil, "an ephemeral key of low order"
  end
  local at = 41
  local remote_kem: Key.Public? = nil
  if hybrid then
    local bytes = state:open(message:sub(at, at + KEM_PUBLIC + TAG - 1))
    if bytes == nil then return nil, "the KEM key does not open" end
    local public = Key.public("ml-kem-768", bytes)
    if public == nil then return nil, "not an ML-KEM-768 key" end
    remote_kem = public
    at = at + KEM_PUBLIC + TAG
  end
  local remote_static = state:open(message:sub(at, at + 47))
  if remote_static == nil then return nil, "the static key does not open" end
  return {
    state = state, hybrid = hybrid, remote_ephemeral = ephemeral, remote_kem = remote_kem,
    remote_static = remote_static, remote_index = (string.unpack("<I4", message, 5)), retry = retry,
  }
end

--- The second half of reading an initiation: `handshake` from
--- [`Noise.read_initiation`] advanced past the timestamp, and the
--- timestamp, 12 bytes. Nil and why where it does not open, in which
--- case `handshake` is as it was.
function Noise.finish_initiation(handshake: Handshake, message: string, static_static: string): (string) | (nil, string)
  if static_static == ZERO32 then return nil, "the peer's key is of low order" end
  local state = handshake.state:copy()
  state:mix_key(static_static)
  local at = #message - 32 - 28 + 1
  local timestamp = state:open(message:sub(at, at + 27))
  if timestamp == nil then return nil, "the timestamp does not open" end
  handshake.state = state
  return timestamp
end

--- The response to the initiation `handshake` read, with zero macs, and
--- `handshake` advanced to its end. Nil and why where a key is of low
--- order, in which case `handshake` is as it was.
function Noise.response(handshake: Handshake, input: ResponseInput): (string) | (nil, string)
  local state = handshake.state:copy()
  local ephemeral = input.ephemeral.public.bytes
  mix_ephemeral(state, ephemeral)
  if state:mix_dh(input.ephemeral, x25519(handshake.remote_ephemeral!)) == nil then
    return nil, "the initiator's ephemeral key is of low order"
  end
  local kem_sealed = ""
  if handshake.hybrid then
    local remote_kem = handshake.remote_kem
    if remote_kem == nil then return nil, "no KEM key to answer" end
    local encapsulate = input.encapsulate or function(public: Key.Public): (string, string)
      local ciphertext, secret = public:encapsulate()
      if ciphertext == nil then error(secret, 0) end
      return ciphertext, secret
    end
    local ciphertext, secret = encapsulate(remote_kem)
    kem_sealed = state:seal(ciphertext)
    state:mix_key(secret)
  end
  if state:mix_dh(input.ephemeral, x25519(handshake.remote_static!)) == nil then
    return nil, "the initiator's key is of low order"
  end
  state:mix_key_and_hash(input.psk)
  local empty = state:seal("")
  handshake.state, handshake.ephemeral = state, input.ephemeral
  return type_word(Noise.RESPONSE, handshake.hybrid and handshake.retry == true) ..
    string.pack("<I4I4", input.index, handshake.remote_index!) .. ephemeral .. kem_sealed .. empty ..
    string.rep("\0", 32)
end

--- Reads `message`, a response to the initiation `handshake` began, with
--- the initiator's static key and the preshared key: `handshake` advanced
--- to its end, with the responder's index. Nil and why where it does not
--- authenticate, in which case `handshake` is as it was.
function Noise.read_response(handshake: Handshake, static: Key.Secret, message: string,
                             psk: string): (true) | (nil, string)
  local size = if handshake.hybrid then Noise.HYBRID_RESPONSE_SIZE else Noise.RESPONSE_SIZE end
  if #message ~= size then return nil, "not a response of this handshake's size" end
  local kind = Noise.kind(message)
  if kind ~= Noise.RESPONSE then return nil, "not a response" end
  local state = handshake.state:copy()
  local ephemeral = message:sub(13, 44)
  local remote = x25519(ephemeral)
  mix_ephemeral(state, ephemeral)
  if state:mix_dh(handshake.ephemeral!, remote) == nil then
    return nil, "an ephemeral key of low order"
  end
  local at = 45
  if handshake.hybrid then
    local ciphertext = state:open(message:sub(at, at + KEM_CIPHERTEXT + TAG - 1))
    if ciphertext == nil then return nil, "the KEM ciphertext does not open" end
    local secret = handshake.kem!:decapsulate(ciphertext)
    if secret == nil then return nil, "the KEM ciphertext does not decapsulate" end
    state:mix_key(secret)
    at = at + KEM_CIPHERTEXT + TAG
  end
  if state:mix_dh(static, remote) == nil then return nil, "an ephemeral key of low order" end
  state:mix_key_and_hash(psk)
  if state:open(message:sub(at, at + TAG - 1)) == nil then
    return nil, "the response does not authenticate"
  end
  handshake.state = state
  handshake.remote_ephemeral = ephemeral
  handshake.remote_index = (string.unpack("<I4", message, 5))
  return true
end

--- The two transport keys of a finished handshake: the initiator's
--- sending key, then its receiving key (the responder's the other way
--- round).
function Noise.keys(handshake: Handshake): (string, string)
  local first, second = handshake.state:split()
  return first, second
end

--- The 12-byte TAI64N label of `unix_ns`, nanoseconds since 1970, as
--- wireguard-go writes it: the nanoseconds cut to multiples of 2^24, so
--- the time a handshake was sent is not told finer than about 17 ms.
function Noise.tai64n(unix_ns: integer): string
  local seconds = unix_ns // 1000000000
  local nanos = unix_ns % 1000000000
  return string.pack(">I8I4", 0x400000000000000a + seconds, nanos & ~0xffffff)
end

--- How many zero bytes pad a plaintext of `size` bytes, as wireguard-go
--- pads it: to a multiple of 16, but never past `mtu`.
function Noise.padding(size: integer, mtu: integer): integer
  local last = size
  if last > mtu then last = last % mtu end
  local padded = (last + 15) & ~15
  if padded > mtu then padded = mtu end
  return padded - last
end

--- A transport message: `plaintext`, then bytes `first` to `last` of
--- `rest` (all of it where nil), then `pad` zero bytes, sealed under
--- `key` with `counter`, to the peer's `receiver` index.
function Noise.transport(key: string, receiver: integer, counter: integer, plaintext: string,
                         rest?: string, first?: integer, last?: integer, pad?: integer): string
  local header = string.pack("<I4I4i8", Noise.TRANSPORT, receiver, counter)
  return raw.seal("chacha20-poly1305", key, nonce_of(counter), plaintext, nil, header, rest, first, last,
    pad)
end

--- The plaintext of the transport message `message` under `key`, and its
--- counter; nil where it does not open.
function Noise.open_transport(key: string, message: string): (string, integer) | (nil)
  if #message < Noise.KEEPALIVE_SIZE then return nil end
  local counter = string.unpack("<i8", message, 9)
  local plain = raw.open("chacha20-poly1305", key, nonce_of(counter), message, nil, 17)
  if plain == nil then return nil end
  return plain, counter
end

return Noise
