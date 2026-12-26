-- Digests, HMACs and streaming digests and HMACs at the Lua boundary, as the
-- core provides them. Every fallible function returns the value, or nil
-- and a Failure (core/fail.h's cosmic_failure).
--- @kind binding

local type Codec = require("cosmic.codec")
local type Failure = require("cosmic.failure")

local record hash
  -- An incremental digest or HMAC: one type, since both take chunks and
  -- finish the same way.
  record Hasher
    userdata

    -- Raises on a finished hasher.
    update: function(Hasher, data: Codec.Bytes)
    -- The raw digest, or code for an HMAC; the hasher is finished after
    -- this and every further call to it throws.
    digest: function(Hasher): (Codec.Bytes) | (nil, Failure)
    -- `local h <close> = ...`: an unfinished digest is abandoned and
    -- the hasher finished.
    __close: function(Hasher, any)
  end

  -- The raw digest of data, 16 to 64 bytes by algorithm (unsafe-md5, unsafe-sha1,
  -- sha224, sha256, sha384, sha512, sha3-224, sha3-256, sha3-384,
  -- sha3-512, blake2s). Raises when no algorithm has that name.
  digest: function(algorithm: string, data: string): string
  -- The names of the digest algorithms, in the core's table order.
  algorithms: function(): {string}
  -- The raw SHA-1 of data, and of more after it where given, by sha1dc,
  -- and whether the bytes hold a block of a known SHA-1 near-collision
  -- attack. The digest is plain SHA-1 either way.
  sha1dc: function(data: string, more?: string): string, boolean
  -- The raw HMAC of data under key, as long as the algorithm's digest.
  -- Raises when no algorithm has that name.
  hmac: function(algorithm: string, key: string, data: string): string
  -- Raises when no algorithm has that name; nil and a Failure when the
  -- digest cannot start.
  hasher: function(algorithm: string): (Hasher) | (nil, Failure)
  -- Feeds `hasher` what `fd` reads from its own position, through one
  -- reused buffer, making no string: until its end or `most` bytes (at
  -- least 1), or one read of a descriptor that is no regular file. The
  -- count fed, 0 at the end; a read that fails after some were fed
  -- returns their count, and the next call fails. A first read that
  -- fails gives nil, the error and the errno, as [`sys.read`] does, so a
  -- caller keeps the errno. Raises on a finished hasher.
  feed_fd: function(hasher: Hasher, fd: integer, most: integer): (integer) | (nil, string, integer)
  -- An incremental HMAC under key, of any length, whose digest is what
  -- `hmac` returns over the whole of what was fed. Raises when no
  -- algorithm has that name; nil and a Failure when it cannot start.
  hmac_hasher: function(algorithm: string, key: string): (Hasher) | (nil, Failure)
  -- The sum of the unsigned bytes of data[first..last] (1-based,
  -- inclusive; the whole string by default). Raises when first < 1,
  -- last > #data, or first > last + 1; an empty range sums to 0.
  byte_sum: function(data: string, first?: integer, last?: integer): integer
  -- The ones' complement sum (RFC 1071) of the big-endian 16-bit words of
  -- data[first..last] (1-based, inclusive; the whole string by default)
  -- added to sum (0 by default), folded to 16 bits. A last odd byte is a
  -- word's high byte. Raises on a range as byte_sum does, or a negative
  -- sum.
  ones_sum: function(data: string, sum?: integer, first?: integer, last?: integer): integer
  -- Whether a and b hold the same bytes, in a time that depends on their
  -- length alone; different lengths are false at once.
  equal: function(a: string, b: string): boolean
  -- The raw SipHash tag of data under a 16-byte key: `compression` and
  -- `finalization` rounds (2 and 4 by default, 1 to 64), and `size`
  -- bytes (8 by default, or 16). Raises on any other key length, round
  -- count or size.
  siphash: function(key: string, data: string, compression?: integer,
    finalization?: integer, size?: integer): string
  -- The raw BLAKE2s (RFC 7693) of data: `size` bytes (32 by default, 1
  -- to 32) under `key` (none by default, at most 32 bytes). Raises on a
  -- key or size out of range.
  blake2s: function(data: string, key?: string, size?: integer): string
end

return hash
