--- Tailscale's keys as text: a machine key, a node key and a disco key
--- are each an X25519 key ([`Key.Secret`] and [`Key.Public`] of
--- [`cosmic.key`]), and Tailscale writes each kind with a prefix of its
--- own and the 32 bytes in lower-case hex, as its control protocol's
--- JSON carries them and as Go's `tailscale.com/types/key` reads them:
---
--- - a secret key of a machine or a node: `privkey:` and 64 hex digits;
--- - a machine's public key: `mkey:`;
--- - a node's public key: `nodekey:`, which WireGuard knows the node by;
--- - a disco key's public key: `discokey:`, which a node's discovery
---   messages are sealed to.
---
---     local node = TailKey.generate()
---     local text = TailKey.public_text("node", node.public) -- "nodekey:3e84..."
---     local back = assert(TailKey.parse_public("node", text))
---     assert(back.bytes == node.public.bytes)
---
--- The keys are cosmic's own, so the WireGuard, DERP and disco modules
--- take them as they are. Keeping a machine or node key between runs is
--- the caller's: [`TailKey.private_text`] writes the text
--- [`TailKey.parse_private`] reads back, and it holds the secret.
--- @public

local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Key = require("cosmic.key")
local Rand = require("cosmic.rand")
local String = require("cosmic.string")

local record TailKey
  --- Which kind of key a text names: "machine" (`mkey:`), "node"
  --- (`nodekey:`) or "disco" (`discokey:`).
  enum Kind
    "machine"
    "node"
    "disco"
  end

  --- The prefix of a secret key's text, of a machine or a node alike.
  PRIVATE_PREFIX: string
  --- The prefix of each kind's public key text.
  PUBLIC_PREFIX: {TailKey.Kind: string}
end

TailKey.PRIVATE_PREFIX = "privkey:"
TailKey.PUBLIC_PREFIX = { machine = "mkey:", node = "nodekey:", disco = "discokey:" }

--- Raises unless `kind` is a [`TailKey.Kind`].
local function prefix_of(kind: TailKey.Kind): string
  local prefix = TailKey.PUBLIC_PREFIX[kind]
  if prefix == nil then
    error(("tailnet.key: the kind is \"machine\", \"node\" or \"disco\", not %q"):format(tostring(kind)), 3)
  end
  return prefix
end

--- The 32 bytes `text` spells after `prefix`, or nil and why. The why
--- never echoes the text, which may hold a secret.
local function bytes_after(text: string, prefix: string): (string) | (nil, Failure)
  if text:sub(1, #prefix) ~= prefix then
    return nil, Failure.new(("tailnet.key: the text does not start with %q"):format(prefix))
  end
  local digits = text:sub(#prefix + 1)
  if #digits ~= 64 then
    return nil, Failure.new(("tailnet.key: %q is followed by %s, not 64"):format(prefix,
      String.counted(#digits, "hex digit")))
  end
  local bytes = Codec.unhex(digits)
  if bytes == nil then
    return nil, Failure.new("tailnet.key: the key holds a character that is not a hex digit")
  end
  return bytes
end

--- A new X25519 key drawn from the system's entropy, clamped as
--- Tailscale clamps every machine, node and disco key it makes (RFC 7748
--- section 5: the low three bits cleared, the top bit cleared and the
--- next set), so its [`TailKey.private_text`] is the text Go would write
--- for it. X25519 clamps as it computes, so a key read unclamped agrees
--- the same. Raises when the entropy source fails.
function TailKey.generate(): Key.Secret
  local raw = assert(Rand.entropy(32))
  local clamped = string.char(raw:byte(1)! & 248) .. raw:sub(2, 31) .. string.char((raw:byte(32)! & 127) | 64)
  return assert(Key.secret("x25519", clamped))
end

--- The text of the X25519 secret key `secret`: `privkey:` and its 32
--- bytes in hex. It holds the secret: keep it where only its owner
--- reads. Raises on a key that is not X25519.
function TailKey.private_text(secret: Key.Secret): string
  if secret.alg ~= "x25519" then
    error(("tailnet.key: a Tailscale key is X25519, not %s"):format(secret.alg), 2)
  end
  return TailKey.PRIVATE_PREFIX .. Codec.hex(secret.secret)
end

--- The secret key `text` spells, as [`TailKey.private_text`] writes it,
--- or nil and a [`Failure`] that does not echo the text: a prefix that is
--- not `privkey:`, or other than 64 hex digits after it. Either case of
--- hex is read.
function TailKey.parse_private(text: string): (Key.Secret) | (nil, Failure)
  local bytes, why = bytes_after(text, TailKey.PRIVATE_PREFIX)
  if bytes == nil then return nil, why end
  return Key.secret("x25519", bytes)
end

--- The text of a public key of `kind`: its prefix and the 32 bytes in
--- hex. `public` is an X25519 [`Key.Public`] or its 32 bytes. Raises on a
--- kind not listed, a key that is not X25519, or bytes not 32 long.
function TailKey.public_text(kind: TailKey.Kind, public: Key.Public | string): string
  local prefix = prefix_of(kind)
  local bytes: string
  if public is string then
    bytes = public
  else
    if public.alg ~= "x25519" then
      error(("tailnet.key: a Tailscale key is X25519, not %s"):format(public.alg), 2)
    end
    bytes = public.bytes
  end
  if #bytes ~= 32 then
    error(("tailnet.key: a public key is 32 bytes, not %d"):format(#bytes), 2)
  end
  return prefix .. Codec.hex(bytes)
end

--- The public key of `kind` that `text` spells, or nil and a [`Failure`]:
--- a prefix not of `kind` (`nodekey:` where a machine key was wanted), or
--- other than 64 hex digits after it. Raises on a kind not listed.
function TailKey.parse_public(kind: TailKey.Kind, text: string): (Key.Public) | (nil, Failure)
  local bytes, why = bytes_after(text, prefix_of(kind))
  if bytes == nil then return nil, why end
  return Key.public("x25519", bytes)
end

return TailKey
