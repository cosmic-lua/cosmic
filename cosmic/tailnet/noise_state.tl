--- The symmetric state of a Noise handshake (the Noise Protocol
--- Framework, 5.2) of ChaChaPoly and BLAKE2s: the running hash, the
--- chaining key, and the key and counter fields are sealed under. The
--- control channel's handshake ([`cosmic.tailnet.noise`]) and
--- WireGuard's ([`cosmic.tailnet.wireguard.noise`]) both run on it, each
--- its own order of steps.
---
--- A state is advanced in place, and a step that fails may leave it part
--- way: where the steps of a message may fail and the state before it
--- must hold, run them on a [`State.copy`].

local Cipher = require("cosmic.cipher")
local Failure = require("cosmic.failure")
local Hash = require("cosmic.hash")
local Key = require("cosmic.key")

--- The byte order of the counter in a nonce: Noise's ChaChaPoly, which
--- WireGuard follows, is "little"; Tailscale's control channel is "big".
local enum Order
  "big"
  "little"
end

--- A handshake's symmetric state, from [`NoiseState.new`].
local class State
  --- The running hash of the transcript, 32 bytes.
  mut hash: string
  --- The chaining key, 32 bytes.
  mut chaining_key: string
  --- Internal: the key of the next sealed field, "" before the first
  --- [`State.mix_key`].
  mut key: string
  --- Internal: how many fields `key` has sealed or opened.
  mut counter: integer
  --- Internal: the byte order of `counter` in a nonce.
  order: Order

  --- A state of its own, at the point this one is.
  function copy(self): State
    return {
      hash = self.hash, chaining_key = self.chaining_key, key = self.key, counter = self.counter, order = self.order,
    }
  end

  --- Noise's MixHash.
  function mix_hash(self, data: string)
    self.hash = Hash.digest("blake2s", self.hash .. data)
  end

  --- Noise's MixKey: `input` into the chaining key, and a new key for
  --- the fields after it.
  function mix_key(self, input: string)
    local both = Hash.hkdf("blake2s", input, self.chaining_key, "", 64)
    self.chaining_key, self.key, self.counter = both:sub(1, 32), both:sub(33, 64), 0
  end

  --- Noise's MixKey of the X25519 of `secret` and `public`; nil and why,
  --- the state as it was, for a public key of low order.
  function mix_dh(self, secret: Key.Secret, public: Key.Public): (true) | (nil, Failure)
    local shared, why = secret:agree(public)
    if shared == nil then return nil, why end
    self:mix_key(shared)
    return true
  end

  --- Noise's MixKeyAndHash, for a preshared key.
  function mix_key_and_hash(self, input: string)
    local all = Hash.hkdf("blake2s", input, self.chaining_key, "", 96)
    self.chaining_key = all:sub(1, 32)
    self:mix_hash(all:sub(33, 64))
    self.key, self.counter = all:sub(65, 96), 0
  end

  --- Internal: the nonce of the next field.
  function nonce(self): string
    local n = self.counter
    self.counter = n + 1
    return "\0\0\0\0" .. string.pack(if self.order == "big" then ">I8" else "<I8" end, n)
  end

  --- Noise's EncryptAndHash.
  function seal(self, plaintext: string): string
    local sealed = Cipher.seal("chacha20-poly1305", self.key, self:nonce(), plaintext, self.hash)
    self:mix_hash(sealed)
    return sealed
  end

  --- Noise's DecryptAndHash; nil where `sealed` does not open.
  function open(self, sealed: string): string?
    local plaintext = Cipher.open("chacha20-poly1305", self.key, self:nonce(), sealed, self.hash)
    if plaintext == nil then return nil end
    self:mix_hash(sealed)
    return plaintext
  end

  --- Noise's Split: the two transport keys, the initiator's sending key
  --- and then the responder's.
  function split(self): string, string
    local both = Hash.hkdf("blake2s", "", self.chaining_key, "", 64)
    return both:sub(1, 32), both:sub(33, 64)
  end
end

local record NoiseState
  type State = State
  type Order = Order
end

--- The state a handshake of the protocol `name` (longer than 32 bytes)
--- starts from, `prologue` mixed in.
function NoiseState.new(name: string, prologue: string, order: Order): State
  local h = Hash.digest("blake2s", name)
  local state: State = { hash = h, chaining_key = h, key = "", counter = 0, order = order }
  state:mix_hash(prologue)
  return state
end

return NoiseState
