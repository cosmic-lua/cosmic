--- Content hashes and message authentication codes (HMAC), returned as
--- raw bytes; [`Codec.hex`] spells one for a person.
---
--- - [`Hash.digest`] and [`Hash.hmac`] take the whole message at once, for
---   any [`Hash.Algorithm`].
--- - [`Hash.hasher`] and [`Hash.hmac_hasher`] take it in chunks, for a file
---   or a stream; [`cosmic.stream`]'s `hashing` feeds one as data passes.
--- - [`Hash.file`] and [`Hash.hex_file`] digest a file in chunks, never
---   holding it whole.
--- - [`Hash.sha256`] and [`Hash.hex_sha256`] are the common case in one
---   call.
--- - [`Hash.hkdf`] derives keys from a secret, as RFC 5869 does.
--- - [`Hash.equal`] compares two MACs or tokens without leaking where
---   they differ.
--- - [`Hash.siphash`] is SipHash, a keyed hash for short inputs: a hash
---   table's, or a cache key a format defines by it.
--- - [`Hash.blake2s`] is BLAKE2s with a key or a shorter digest, as
---   WireGuard's MACs take it.
---
---     local hex = Hash.hex_sha256("cosmic")
---     local code = Hash.hmac("sha256", "key", "message")
---
--- MD5 and SHA-1 are broken: their collisions are practical. They are
--- here, as `unsafe-md5` and `unsafe-sha1`, for checksums and formats
--- that name them (a git object id, an old sums file), not for anything
--- an attacker can choose the input of. The plain names `md5` and
--- `sha1` are refused, the error naming the unsafe one.

local Codec = require("cosmic.codec")
local Digests = require("internal.cosmic.digests")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")

-- The raw module behind every function here lives under the reserved
-- `internal.cosmic.` namespace -- see cosmic/store.tl for why it is off
-- the public surface.
local type raw_hash = require("internal.cosmic.hash")

local Mounts = require("internal.cosmic.mounts")
local raw = require("internal.cosmic.hash")

local record Hash
  --- The digest algorithms, by exactly these lower-case names: the
  --- SHA-2 family (`sha224`, `sha256`, `sha384`, `sha512`), the SHA-3
  --- family with a hyphen (`sha3-224` through `sha3-512`), `blake2s`
  --- (BLAKE2s-256 of RFC 7693, the hash of the Noise protocols WireGuard
  --- uses, its HMAC over a 64-byte block), and the broken `unsafe-md5`
  --- and `unsafe-sha1`, whose names say so.
  --- Another spelling (`SHA256`, `sha-256`) is not a name: the functions
  --- taking an algorithm raise on it.
  enum Algorithm
    "unsafe-md5"
    "unsafe-sha1"
    "sha224"
    "sha256"
    "sha384"
    "sha512"
    "sha3-224"
    "sha3-256"
    "sha3-384"
    "sha3-512"
    "blake2s"
  end

  --- The names of the algorithms, each a [`Hash.Algorithm`] (the
  --- module raises as it loads where one is not), in the core's order.
  algorithms: {Algorithm}

  --- An incremental digest, or HMAC from [`Hash.hmac_hasher`]: feed it
  --- chunks with `update`, then read the raw digest (or code) with
  --- `digest`, which returns `digest, ""` (or `nil, error`) and finishes
  --- it. Calling either method again afterward throws. A hasher is
  --- closeable: `local h <close> = ...` abandons an unfinished one at the
  --- end of the scope.
  type Hasher = raw_hash.Hasher

  --- The variant [`Hash.siphash`] computes, SipHash-c-d; each field is
  --- its default when absent.
  record SipHashOptions
    --- Rounds per 8-byte word of the message (`c`): 1 to 64, 2 by
    --- default.
    compression?: integer
    --- Rounds once the message is in (`d`): 1 to 64, 4 by default.
    finalization?: integer
    --- The tag's length in bytes: 8 (SipHash-64, the default) or 16
    --- (SipHash-128).
    size?: integer
  end

  --- What [`Hash.blake2s`] computes; each field is its default when
  --- absent.
  record Blake2sOptions
    --- The key, 0 to 32 bytes: "" (the default) is the plain hash.
    key?: Codec.Bytes
    --- The digest's length in bytes, 1 to 32, 32 by default. It is a
    --- parameter of the hash, not a cut: a 16-byte digest is not the
    --- first 16 bytes of the 32-byte one.
    size?: integer
  end
end

Hash.algorithms = (function(): {Hash.Algorithm}
  local names: mut {Hash.Algorithm} = {}
  for _, name in ipairs(raw.algorithms()) do
    if not (name is Hash.Algorithm) then
      error("hash: the core's algorithm " .. name .. " is not a Hash.Algorithm")
    end
    names[#names + 1] = name
  end
  return names
end)()

--- The raw digest of some bytes under an algorithm: 16 bytes for MD5,
--- 20 for SHA-1, 32 for BLAKE2s, and 28 to 64 for the SHA-2 and SHA-3
--- sizes.
function Hash.digest(algorithm: Hash.Algorithm, data: Codec.Bytes): Codec.Bytes
  return raw.digest(algorithm, data)
end

--- The raw HMAC of some bytes under a key, over an algorithm. The code
--- is as long as the algorithm's digest.
function Hash.hmac(algorithm: Hash.Algorithm, key: Codec.Bytes, data: Codec.Bytes): Codec.Bytes
  return raw.hmac(algorithm, key, data)
end

--- The 32 raw bytes of a SHA-256 digest.
function Hash.sha256(data: Codec.Bytes): Codec.Bytes
  return raw.digest("sha256", data)
end

--- The 20 raw bytes of the SHA-1 of some bytes, with the collision
--- detection git uses (sha1dc): returns nil and a Failure when the bytes
--- hold a block of a known SHA-1 near-collision attack (SHAttered and
--- its kind), which a plain SHA-1 would name the same as other bytes. `more`: bytes hashed after `data`, as if joined
--- to it: a header and its data are hashed with no copy of the two.
function Hash.sha1dc(data: Codec.Bytes, more?: Codec.Bytes): (Codec.Bytes) | (nil, Failure)
  local digest, collision = raw.sha1dc(data, more)
  if collision then
    return nil, Failure.new(("hash: the bytes hold a SHA-1 collision attack (sha1 %s)"):format(Codec.hex(digest)))
  end
  return digest
end

--- The hexadecimal SHA-256 of some bytes, as `sha256sum` prints it,
--- which is the form the build writes into keys.
function Hash.hex_sha256(data: Codec.Bytes): string
  return Digests.hex_sha256(data)
end

--- How many bytes [`Hash.file`] feeds in one call to the core, which reads
--- them through a buffer of its own.
local chunk_size = 1 << 20

--- The raw digest of the file at `path` under an algorithm: the
--- bytes [`Hash.digest`] gives over its whole contents, read a chunk at a
--- time so that a file of any size takes the same memory. Nil and a Failure
--- naming the path when it cannot be opened or read, or the digest cannot
--- finish. Raises on an unknown algorithm, as `digest` does. [`Hash.hex_file`]
--- spells the digest as `sha256sum` does.
---
---     local dir = assert(Fs.mkdtemp("hash-"))
---     assert(Fs.write(dir .. "/a.txt", "cosmic"))
---     assert(Hash.file("sha256", dir .. "/a.txt") == Hash.sha256("cosmic"))
---     assert(Fs.remove_tree(dir))
function Hash.file(algorithm: Hash.Algorithm, path: string): (Codec.Bytes) | (nil, Failure)
  local made, trouble = raw.hasher(algorithm)
  if made == nil then return nil, trouble end
  -- Abandoned on every way out that does not finish it.
  local hasher <close> = made
  local opened, open_trouble = Fs.open_read(path)
  if opened == nil then return nil, open_trouble end
  -- Nothing is written through it, so a close that fails loses nothing.
  local file <close> = opened
  local mounted = Mounts.now
  -- The core reads a descriptor of the system's; one of a mounted volume is read as any program reads it.
  local held = mounted ~= nil and mounted.holds(file.fd)
  while true do
    if held then
      local bytes, why = file:read(chunk_size)
      if bytes == nil then return nil, Failure.within(why, path) end
      if bytes == false then break end
      hasher:update(bytes)
    else
      local fed, why, errno = raw.feed_fd(hasher, file.fd, chunk_size)
      if fed == nil then return nil, Failure.within(Failure.of_errno(errno, why), path) end
      if fed == 0 then break end
    end
  end
  local digest, digest_trouble = hasher:digest()
  if digest == nil then return nil, Failure.within(digest_trouble, path) end
  return digest
end

--- The hexadecimal digest of the file at `path` under an algorithm, as
--- `sha256sum` prints it: [`Hash.file`] spelled by
--- [`Codec.hex`]. It fails and raises as [`Hash.file`] does.
function Hash.hex_file(algorithm: Hash.Algorithm, path: string): (string) | (nil, Failure)
  local digest, why = Hash.file(algorithm, path)
  if digest == nil then return nil, why end
  return Codec.hex(digest)
end

--- An incremental hasher over an algorithm, for data that arrives in
--- chunks rather than all at once; its raw digest equals
--- `Hash.digest(algorithm, ...)` over the whole of what was fed to it.
--- Returns the hasher, or nil and a Failure when the digest cannot start.
--- Raises on an unknown algorithm, as `digest` and `hmac` do.
function Hash.hasher(algorithm: Hash.Algorithm): (Hash.Hasher) | (nil, Failure)
  return raw.hasher(algorithm)
end

--- An incremental HMAC (RFC 2104) under `key` over an algorithm, for a
--- message that arrives in chunks; its raw code equals
--- `Hash.hmac(algorithm, key, ...)` over the whole of what was fed to
--- it, for a key of any length. It is a [`Hash.Hasher`]: `update` and
--- `digest` as a digest's, `digest` returning the code and finishing it,
--- a `<close>` abandoning an unfinished one. Returns the mac, or nil and
--- a Failure when the digest cannot start. Raises on an unknown
--- algorithm.
function Hash.hmac_hasher(algorithm: Hash.Algorithm, key: Codec.Bytes): (Hash.Hasher) | (nil, Failure)
  return raw.hmac_hasher(algorithm, key)
end

--- The raw SipHash tag of `data` under a 16-byte `key`: SipHash-2-4's
--- 8 bytes by default, another variant through `opts`
--- ([`Hash.SipHashOptions`]), as the reference implementation computes
--- it. Raises on a key of another length, or options out of range.
---
---     local tag = Hash.siphash(string.rep("k", 16), "message")
---     -- zig's build cache keys its manifests by SipHash128-1-3.
---     local wide = Hash.siphash(string.rep("k", 16), "message",
---       { compression = 1, finalization = 3, size = 16 })
function Hash.siphash(key: Codec.Bytes, data: Codec.Bytes, opts?: Hash.SipHashOptions): Codec.Bytes
  local o = opts or {}
  return raw.siphash(key, data, o.compression, o.finalization, o.size)
end

--- The raw BLAKE2s (RFC 7693) of `data`, keyed and of the size `opts`
--- give ([`Hash.Blake2sOptions`]); with neither, `Hash.digest("blake2s",
--- data)`. A key makes it a MAC of its own, which is not
--- `Hash.hmac("blake2s", ...)`: WireGuard's mac1 and mac2 are this hash
--- with a 32- or 16-byte key and a 16-byte digest. Raises on a key longer
--- than 32 bytes or a size outside 1 to 32.
---
---     local mac_key = Hash.digest("blake2s", "mac1----" .. peer_public)
---     local mac1 = Hash.blake2s(message, { key = mac_key, size = 16 })
function Hash.blake2s(data: Codec.Bytes, opts?: Hash.Blake2sOptions): Codec.Bytes
  local o = opts or {}
  return raw.blake2s(data, o.key, o.size)
end

--- `length` bytes of key material derived from the secret `key` by HKDF,
--- the HMAC-based key derivation function of RFC 5869, over an
--- algorithm: the way to turn one shared secret, such as a key
--- exchange's, into the keys a protocol needs. `salt` need not be secret
--- and may be "", which the RFC reads as a digest's length of zero bytes.
--- `info` names what the bytes are for, so that two purposes get
--- unrelated keys from one secret. The same arguments always give the
--- same bytes, and a shorter `length` gives a prefix of a longer one's.
--- `key` is a secret of high entropy, not a password: HKDF does nothing
--- to slow a guess. Raises on an unknown algorithm, as [`Hash.hmac`]
--- does, and on a `length` below 0 or above 255 digests of the algorithm.
---
---     local shared = string.rep("s", 32)
---     local sending = Hash.hkdf("sha256", shared, "", "client to server", 32)
---     local receiving = Hash.hkdf("sha256", shared, "", "server to client", 32)
---
--- The Noise protocol framework's HKDF (its section 4.3) is this one
--- with the chaining key as `salt`, the input key material as `key`, no
--- `info`, and 32 bytes for each output: WireGuard's KDF2 is
---
---     local both = Hash.hkdf("blake2s", input, chaining_key, "", 64)
---     local next_chaining_key, key = both:sub(1, 32), both:sub(33, 64)
function Hash.hkdf(algorithm: Hash.Algorithm, key: Codec.Bytes, salt: Codec.Bytes, info: Codec.Bytes,
                   length: integer): Codec.Bytes
  local extracted = raw.hmac(algorithm, salt, key)
  local most = 255 * #extracted
  if length < 0 or length > most then
    error("hash: hkdf's length must be from 0 to " .. tostring(most) .. " for " .. algorithm, 2)
  end
  local blocks: mut {string} = {}
  local block = ""
  while #blocks * #extracted < length do
    block = raw.hmac(algorithm, extracted, block .. info .. string.char(#blocks + 1))
    blocks[#blocks + 1] = block
  end
  return table.concat(blocks):sub(1, length)
end

--- Whether the strings `a` and `b` are the same bytes, for checking a MAC or a
--- token against one a client sent: the time taken depends on the
--- length alone, never on where the strings first differ, so a caller
--- timing the comparison learns nothing about the secret. Strings of
--- different lengths are unequal at once, as a length (a MAC's, by its
--- algorithm) is not a secret. Use it rather than `==` whenever one
--- side is secret.
---
---     local ok = Hash.equal(Hash.hmac("sha256", key, message), received)
function Hash.equal(a: Codec.Bytes, b: Codec.Bytes): boolean
  return raw.equal(a, b)
end

return Hash
