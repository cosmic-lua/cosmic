--- Tailscale's text format for keys. Machine, node and disco keys are each X25519 keys ([`Key.Secret`] and
--- [`Key.Public`] of [`cosmic.key`]). Tailscale writes each kind as its own prefix followed by 32 bytes in lower-case
--- hex, matching its control protocol's JSON and Go's `tailscale.com/types/key`:
---
--- - a machine or node secret key: `privkey:` and 64 hex digits;
--- - a machine's public key: `mkey:`;
--- - a node's public key: `nodekey:`, which WireGuard uses to identify the node;
--- - a disco key's public key: `discokey:`, to which a node's discovery messages are sealed.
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

--- Returns the 32 bytes encoded in hex after `prefix` in `text`, or nil and a failure. The failure never echoes
--- `text`, which may hold a secret.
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

--- Returns a new X25519 key drawn from system entropy. The key is clamped as Tailscale clamps every machine, node and
--- disco key (RFC 7748 section 5: low three bits cleared, top bit cleared, next bit set), so [`TailKey.private_text`]
--- matches what Go writes. X25519 clamps during computation, so an unclamped key computes the same result. Raises if
--- the entropy source fails.
function TailKey.generate(): Key.Secret
  local raw = assert(Rand.entropy(32))
  local clamped = string.char(raw:byte(1)! & 248) .. raw:sub(2, 31) .. string.char((raw:byte(32)! & 127) | 64)
  return assert(Key.secret("x25519", clamped))
end

--- Returns the text of the X25519 secret key `secret`: `privkey:` and its 32 bytes in hex. The returned string holds
--- the secret; keep it readable only by its owner. Raises if `secret` is not X25519.
function TailKey.private_text(secret: Key.Secret): string
  if secret.alg ~= "x25519" then
    error(("tailnet.key: a Tailscale key is X25519, not %s"):format(secret.alg), 2)
  end
  return TailKey.PRIVATE_PREFIX .. Codec.hex(secret.secret)
end

--- Parses a secret key in the format [`TailKey.private_text`] writes, accepting upper-case or lower-case hex. Returns
--- nil and a [`Failure`] (without echoing `text`) if the prefix is not `privkey:` or is not followed by 64 hex
--- digits.
function TailKey.parse_private(text: string): (Key.Secret) | (nil, Failure)
  local bytes, why = bytes_after(text, TailKey.PRIVATE_PREFIX)
  if bytes == nil then return nil, why end
  return Key.secret("x25519", bytes)
end

--- Returns the text of a public key of `kind`: its prefix and 32 bytes in hex. `public` is an X25519 [`Key.Public`]
--- or its 32 raw bytes. Raises if `kind` is invalid, the key is not X25519, or the byte string is not 32 bytes long.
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

--- Parses a public key of `kind` from `text`. Returns nil and a [`Failure`] if the prefix does not match `kind` (such
--- as `nodekey:` for a machine key) or is not followed by 64 hex digits. Raises if `kind` is invalid.
function TailKey.parse_public(kind: TailKey.Kind, text: string): (Key.Public) | (nil, Failure)
  local bytes, why = bytes_after(text, prefix_of(kind))
  if bytes == nil then return nil, why end
  return Key.public("x25519", bytes)
end

return TailKey
