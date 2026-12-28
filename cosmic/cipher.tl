--- Authenticated encryption under a shared key. Two parties can derive a shared key over a public channel using
--- X25519 keys from [`cosmic.key`], each combining its own key with the other's public key. The cipher is
--- quantum-safe, but X25519 is not. A future quantum computer with a recording of the public keys and messages can
--- compute the key and open them.
---
--- - [`Cipher.seal`] encrypts a message and appends a tag; [`Cipher.open`] returns the message only when the tag
---   proves that the holder of the key sealed exactly these bytes.
--- - [`Cipher.channel`] seals and opens the messages of a session, one key for each direction, and counts the nonces
---   itself.
--- - [`Cipher.box_key`] is NaCl's box: the `xsalsa20-poly1305` key two X25519 keys share, as Tailscale's disco and
---   DERP messages take it.
---
---     local key = assert(Rand.entropy(Cipher.key_length)) local nonce = assert(Rand.entropy(Cipher.nonce_length))
---     local sealed = Cipher.seal("chacha20-poly1305", key, nonce, "attack at dawn")
---     assert(Cipher.open("chacha20-poly1305", key, nonce, sealed) == "attack at dawn")
---
--- Keys, nonces and what these functions return are raw bytes. A key is [`Cipher.key_length`] bytes that nobody can
--- guess: `Rand.entropy(32)` of [`cosmic.rand`], or a key derivation's output, never a password.
---
--- A function returns nil and a Failure for conditions a correct program can encounter, such as a sealed message that
--- does not authenticate. An argument of the wrong length raises, as does any other failure such as running out of
--- memory.

-- The raw module behind every function here lives under the reserved `internal.cosmic.` namespace. See
-- cosmic/store.tl for why it is off the public surface.
local raw = require("internal.cosmic.cipher")
local type Codec = require("cosmic.codec")
local Hash = require("cosmic.hash")
local Failure = require("cosmic.failure")
local Key = require("cosmic.key")

local record Cipher
  --- The supported algorithms, by exact lower-case name. Each uses a 32-byte key. Any other name raises.
  ---
  --- - `chacha20-poly1305`: ChaCha20-Poly1305 (RFC 8439), with a 12-byte nonce.
  --- - `xchacha20-poly1305`: XChaCha20-Poly1305 (draft-irtf-cfrg-xchacha), with a 24-byte nonce, which
  ---   `Rand.entropy(24)` can draw for every message.
  --- - `xsalsa20-poly1305`: NaCl's secretbox (crypto_secretbox_xsalsa20poly1305), with a 24-byte nonce, byte for byte
  ---   as Go's `nacl/secretbox` seals it. The tag comes before the ciphertext, not after, and there is no `aad`.
  enum Algorithm
    "chacha20-poly1305"
    "xchacha20-poly1305"
    "xsalsa20-poly1305"
  end

  --- The key length in bytes (32), used by [`Cipher.seal`].
  key_length: integer
  --- The nonce length in bytes (12) for `chacha20-poly1305`.
  nonce_length: integer
  --- The nonce length in bytes (24) for `xchacha20-poly1305` and `xsalsa20-poly1305`.
  extended_nonce_length: integer
  --- The tag length in bytes (16) that [`Cipher.seal`] adds to a message.
  tag_length: integer

  --- Which end of a counter comes first in a nonce: its lowest byte
  --- (`little`) or its highest (`big`).
  enum ByteOrder
    "little"
    "big"
  end

  --- How a [`Channel`] writes a message's number into its nonce, and
  --- where it starts counting. Both ends of a session give the same
  --- `counter_length` and `byte_order`; each field is its default when
  --- absent.
  record ChannelOptions
    --- How many bytes of the nonce the counter fills: 8 (the default, after 4 zero bytes) or all 12. A counter is
    --- below 2^63, so the 4 highest bytes of a 12-byte counter are zero. In `little` order those 4 bytes are the
    --- nonce's last 4, so 12-byte and 8-byte counters produce different nonces. In `big` order both lengths write the
    --- same nonce.
    counter_length?: integer
    --- `little` by default.
    byte_order?: ByteOrder
    --- How many messages this end has already sent under `output_key`,
    --- 0 by default: for resuming a session whose keys and counts were
    --- kept. A channel does not report its counts: the caller counts the
    --- messages it seals. A count lower than the true one reuses a
    --- nonce, with the cost [`Cipher.seal`] describes.
    sent?: integer
    --- How many messages this end has already opened under `input_key`,
    --- 0 by default: for resuming, as `sent` is. The caller counts the
    --- messages that opened.
    received?: integer
  end

  --- One end of a session, from [`Cipher.channel`]. It numbers the
  --- messages of each direction from 0 and never shows a nonce: the
  --- peer counts the same way.
  record Channel
    --- Seals `plaintext` as this end's next message, as [`Cipher.seal`] does, bound to `aad` when given. Each call
    --- uses the next nonce, so the peer opens messages in the order they were sealed. Raises once `math.maxinteger`
    --- (2^63 - 1) messages have been sent, rather than reuse a nonce.
    seal: function(self: Channel, plaintext: Codec.Bytes, aad?: Codec.Bytes): Codec.Bytes

    --- Opens `sealed`, the peer's next message, and returns its plaintext. Returns nil and a [`Failure`] when
    --- `sealed` does not authenticate, as [`Cipher.open`] does: when the message was changed, sealed with another
    --- `aad`, replayed, or arrives before one sealed earlier. A message that fails does not count, so the genuine
    --- next one still opens. Also returns nil and a Failure once `math.maxinteger` messages have been opened.
    open: function(self: Channel, sealed: Codec.Bytes, aad?: Codec.Bytes): (Codec.Bytes) | (nil, Failure)
  end
end

Cipher.key_length = 32
Cipher.nonce_length = 12
Cipher.extended_nonce_length = 24
Cipher.tag_length = 16

--- Encrypts `plaintext` under `key` and `nonce` and returns the ciphertext with its authentication tag. The
--- ciphertext has the same length as `plaintext`. The tag is [`Cipher.tag_length`] bytes that authenticate the
--- ciphertext and `aad` together. The tag follows the ciphertext, except for `xsalsa20-poly1305`. `aad` is data sent
--- in the clear that the message is bound to, such as a header or sequence number. `seal` does not include `aad` in
--- its return value, and [`Cipher.open`] needs the same bytes. When omitted, `aad` is empty.
---
--- Use each nonce only once per key. Sealing two messages under the same key and nonce shows the difference of their
--- plaintexts and lets an attacker forge messages under that key. The nonce is not secret. Send it beside the
--- message. A counter that never repeats works. `Rand.entropy(12)` also works for about 2^32 messages under one key,
--- keeping the chance that two nonces are the same near 2^-33.
---
--- `xsalsa20-poly1305` puts the tag first, as NaCl does, and raises when `aad` is not empty.
---
--- Raises when `key` is not [`Cipher.key_length`] bytes or `nonce` is not the algorithm's length:
--- [`Cipher.nonce_length`], or [`Cipher.extended_nonce_length`] for the 24-byte ones.
function Cipher.seal(algorithm: Cipher.Algorithm, key: Codec.Bytes, nonce: Codec.Bytes, plaintext: Codec.Bytes,
                     aad?: Codec.Bytes): Codec.Bytes
  return raw.seal(algorithm, key, nonce, plaintext, aad)
end

--- Decrypts and authenticates `sealed`, as returned by [`Cipher.seal`] for the same algorithm, key, nonce and `aad`,
--- and returns the plaintext. Returns nil and a [`Failure`] when `sealed` is shorter than a tag or authentication
--- fails (any bit of the ciphertext, tag, `aad`, nonce or key differs); none of the message is released. Raises in
--- the same cases as `seal`, and on any other failure.
function Cipher.open(algorithm: Cipher.Algorithm, key: Codec.Bytes, nonce: Codec.Bytes, sealed: Codec.Bytes,
                     aad?: Codec.Bytes): (Codec.Bytes) | (nil, Failure)
  return raw.open(algorithm, key, nonce, sealed, aad)
end

--- Returns the `xsalsa20-poly1305` key that the X25519 key `secret` shares with the holder of `peer` (NaCl's
--- crypto_box_beforenm, byte for byte Go's `box.Precompute`). Each side derives the same key from its own secret and
--- the other's public key, so a message one seals under it the other opens, as Go's `box.Seal` and `box.Open` do:
---
---     local key = assert(Cipher.box_key(mine, theirs.public))
---     local sealed = Cipher.seal("xsalsa20-poly1305", key, nonce, "hello")
---
--- Returns nil and a Failure when `peer` is a point of low order, as `secret:agree(peer)` does (Go's would derive a
--- key from an all-zero secret). Raises unless both keys are X25519.
function Cipher.box_key(secret: Key.Secret, peer: Key.Public): (Codec.Bytes) | (nil, Failure)
  if secret.alg ~= "x25519" or peer.alg ~= "x25519" then
    error(("cipher: box_key takes two X25519 keys, not %s and %s"):format(secret.alg, peer.alg), 2)
  end
  local shared, why = secret:agree(peer)
  if shared == nil then return nil, why end
  return raw.box_key(shared)
end

--- Checks one of [`Cipher.channel`]'s counts, raising in its caller's
--- caller.
local function count_of(name: string, count: integer?): integer
  local n = count or 0
  if n < 0 then error("cipher: channel's " .. name .. " must be 0 or more", 3) end
  return n
end

--- Returns one end of a session under two keys. `output_key` seals what this end sends and `input_key` opens what it
--- receives, so the peer passes the same two keys in reverse order. The algorithm is ChaCha20-Poly1305. Each
--- message's nonce is the count of earlier messages in that direction, so each direction needs its own key; under one
--- key, both ends' first messages would share a nonce. Derive the two keys from one secret with [`Hash.hkdf`] under
--- two different `info` strings.
---
--- A channel is for messages that arrive whole and in order (such as a stream's frames): a lost message stops every
--- later one from opening. Raises when a key is not [`Cipher.key_length`] bytes, when the two keys are identical,
--- when `counter_length` is not 8 or 12, or on a negative count.
---
---     local alice = Cipher.channel(to_bob, to_alice)
---     local bob = Cipher.channel(to_alice, to_bob)
---     assert(bob:open(alice:seal("hello")) == "hello")
function Cipher.channel(output_key: Codec.Bytes, input_key: Codec.Bytes, opts?: Cipher.ChannelOptions): Cipher.Channel
  local o: Cipher.ChannelOptions = opts or {}
  if #output_key ~= Cipher.key_length or #input_key ~= Cipher.key_length then
    error("cipher: a channel's key is 32 bytes", 2)
  end
  -- Compared in constant time, as both keys are secret.
  if Hash.equal(output_key, input_key) then
    error("cipher: a channel's two keys must differ", 2)
  end
  local length = o.counter_length or 8
  if length ~= 8 and length ~= Cipher.nonce_length then
    error("cipher: channel's counter_length must be 8 or 12", 2)
  end
  local format = if o.byte_order == "big" then ">I8" else "<I8" end
  local zeros_first = o.byte_order == "big" or length == 8
  local sent = count_of("sent", o.sent)
  local received = count_of("received", o.received)

  local function nonce(count: integer): string
    local counter = string.pack(format, count)
    if zeros_first then return "\0\0\0\0" .. counter end
    return counter .. "\0\0\0\0"
  end

  return {
    seal = function(_self: Cipher.Channel, plaintext: Codec.Bytes, aad?: Codec.Bytes): Codec.Bytes
      if sent == math.maxinteger then
        error("cipher: the channel has sealed its last message", 2)
      end
      local sealed = raw.seal("chacha20-poly1305", output_key, nonce(sent), plaintext, aad)
      sent = sent + 1
      return sealed
    end,
    open = function(_self: Cipher.Channel, sealed: Codec.Bytes, aad?: Codec.Bytes): (Codec.Bytes) | (nil, Failure)
      if received == math.maxinteger then
        return nil, Failure.new("cipher: the channel has opened its last message")
      end
      local plaintext, why = raw.open("chacha20-poly1305", input_key, nonce(received), sealed, aad)
      if plaintext == nil then return nil, why end
      received = received + 1
      return plaintext
    end,
  }
end

return Cipher
