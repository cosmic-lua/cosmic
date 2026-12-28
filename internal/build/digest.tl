--- SHA-256 for the build: raw digests, lowercase hexadecimal, and chunked hashing, built directly over the core's raw
--- hash table captured at load time.
---
--- This module stands in for cosmic.hash and cosmic.codec in the modules that compute a verdict key and in what a
--- test worker loads (internal.build.test_key's `harness`). A key's value therefore depends only on this module and
--- the core's C (which the runtime's identity keys), and edits to either library do not change the harness. Nothing
--- here is called through a table a test can replace after load: the raw functions and internal.build.key_parts'
--- `hex` are locals from the start.

local key_parts = require("internal.build.key_parts")

--- The raw hash module, taken as this loads.
local type raw_hash = require("internal.cosmic.hash")
local type Failure = require("cosmic.failure")

local raw = require("internal.cosmic.hash")

local digest_of, hasher_of, hex = raw.digest, raw.hasher, key_parts.hex

local record digest
  --- An incremental SHA-256 hasher: call `update` with each chunk, then `digest` for the 32 raw bytes, like
  --- cosmic.hash's [`Hasher`].
  type Hasher = raw_hash.Hasher
end

--- Returns the 32 raw bytes of the SHA-256 digest of `data`.
function digest.sha256(data: string): string
  return digest_of("sha256", data)
end

--- Returns the SHA-256 digest of `data` in lowercase hexadecimal, as `sha256sum` prints it. This is the form the
--- build writes into keys.
function digest.hex_sha256(data: string): string
  return hex(digest_of("sha256", data))
end

--- Returns an incremental SHA-256 hasher whose digest equals `sha256` over all fed chunks. Returns nil and a Failure
--- if the hasher cannot start.
function digest.sha256_hasher(): (digest.Hasher) | (nil, Failure)
  return hasher_of("sha256")
end

return digest
