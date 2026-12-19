--- Proves BLAKE2s against RFC 7693 (its "abc" vector and the self-test
--- of its appendix E, which covers digest sizes and keys) and against
--- what Go's golang.org/x/crypto (v0.61.0) computes: the official keyed
--- KAT, WireGuard's 16-byte mac1, HMAC-BLAKE2s, and wireguard-go's
--- KDF1, KDF2 and KDF3 (device/noise-helpers.go) as [`Hash.hkdf`].

local Codec = require("cosmic.codec")
local Hash = require("cosmic.hash")
local Test = require("cosmic.test")

local function unhex(hex: string): string
  return (assert(Codec.unhex(hex)))
end

--- `n` bytes counting up from `start`, wrapping at 256: the inputs the
--- Go generator used.
local function seq(n: integer, start: integer): string
  local bytes: mut {string} = {}
  for i = 0, n - 1 do
    bytes[#bytes + 1] = string.char((start + i) % 256)
  end
  return table.concat(bytes)
end

local function test_blake2s_matches_rfc_7693()
  -- RFC 7693 appendix B.
  assert(Codec.hex(Hash.digest("blake2s", "abc")) ==
      "508c5e8c327c14e2e1a72ba34eeb452f37458b209ed63a294d999b4c86675982")
  assert(Hash.blake2s("abc") == Hash.digest("blake2s", "abc"))
end

--- RFC 7693 appendix E's [`selftest_seq`]: a Fibonacci sequence's high
--- bytes, from a seed.
local function selftest_seq(len: integer, seed: integer): string
  local a = (0xDEAD4BAD * seed) & 0xffffffff
  local b = 1
  local out: mut {string} = {}
  for _ = 1, len do
    local t = (a + b) & 0xffffffff
    a = b
    b = t
    out[#out + 1] = string.char((t >> 24) & 0xff)
  end
  return table.concat(out)
end

local function test_blake2s_passes_rfc_7693_self_test()
  local grand = assert(Hash.hasher("blake2s"))
  for _, size in ipairs({ 16, 20, 28, 32 }) do
    for _, length in ipairs({ 0, 3, 64, 65, 255, 1024 }) do
      local input = selftest_seq(length, length)
      grand:update(Hash.blake2s(input, { size = size }))
      grand:update(Hash.blake2s(input, { size = size, key = selftest_seq(size, size) }))
    end
  end
  assert(Codec.hex(assert(grand:digest())) ==
      "6a411f08ce25adcdfb02aba641451cec53c598b24f4fc787fbdc88797f4c1dfe")
end

local function test_blake2s_matches_go_across_block_boundaries()
  local record Digest
    length: integer
    digest: string
  end
  local digests: {Digest} = {
    { length = 0, digest = "69217a3079908094e11121d042354a7c1f55b6482ca1a51e1b250dfd1ed0eef9" },
    { length = 1, digest = "e34d74dbaf4ff4c6abd871cc220451d2ea2648846c7757fbaac82fe51ad64bea" },
    { length = 63, digest = "e57cb79487dd57902432b250733813bd96a84efce59f650fac26e6696aefafc3" },
    { length = 64, digest = "56f34e8b96557e90c1f24b52d0c89d51086acf1b00f634cf1dde9233b8eaaa3e" },
    { length = 65, digest = "1b53ee94aaf34e4b159d48de352c7f0661d0a40edff95a0b1639b4090e974472" },
    { length = 128, digest = "1fa877de67259d19863a2a34bcc6962a2b25fcbf5cbecd7ede8f1fa36688a796" },
    { length = 129, digest = "5bd169e67c82c2c2e98ef7008bdf261f2ddf30b1c00f9e7f275bb3e8a28dc9a2" },
    { length = 1000, digest = "b5f9d7799111edafc9326fbf667be98140b5e20ce5e151793c59125bf654ac18" },
  }
  for _, d in ipairs(digests) do
    local input = seq(d.length, 0)
    assert(Codec.hex(Hash.digest("blake2s", input)) == d.digest, tostring(d.length))
    -- In chunks of every size up to past a block, as a stream feeds it.
    for _, step in ipairs({ 1, 7, 63, 64, 65 }) do
      local hasher = assert(Hash.hasher("blake2s"))
      for at = 1, #input, step do
        hasher:update(input:sub(at, at + step - 1))
      end
      assert(Codec.hex(assert(hasher:digest())) == d.digest, tostring(d.length) .. " in " .. tostring(step))
    end
  end
end

--- The official BLAKE2s keyed KAT (blake2s-kat.txt): key 00..1f, input
--- 00..n-1 for n from 0 to 255. A few are spelled out; the SHA-256 of all
--- 256 digests in order holds the rest.
local function test_keyed_blake2s_matches_the_official_kat()
  local key = seq(32, 0)
  local spelled: {integer: string} = {
    [0] = "48a8997da407876b3d79c0d92325ad3b89cbb754d86ab71aee047ad345fd2c49",
    [1] = "40d15fee7c328830166ac3f918650f807e7e01e177258cdc0a39b11f598066f1",
    [63] = "c65382513f07460da39833cb666c5ed82e61b9e998f4b0c4287cee56c3cc9bcd",
    [64] = "8975b0577fd35566d750b362b0897a26c399136df07bababbde6203ff2954ed4",
    [65] = "21fe0ceb0052be7fb0f004187cacd7de67fa6eb0938d927677f2398c132317a8",
    [255] = "3fb735061abc519dfe979e54c1ee5bfad0a9d858b3315bad34bde999efd724dd",
  }
  local all: mut {string} = {}
  for n = 0, 255 do
    local digest = Hash.blake2s(seq(n, 0), { key = key })
    local want = spelled[n]
    if want ~= nil then assert(Codec.hex(digest) == want, tostring(n)) end
    all[#all + 1] = digest
  end
  assert(Hash.hex_sha256(table.concat(all)) == "8ae17a963349019d1c56c0b7834abbbb1639980ef84b6a0438326402db47f02f")
end

--- WireGuard's mac1 is BLAKE2s keyed by a 32-byte key with a 16-byte
--- digest (Go's blake2s.New128), over messages of a handshake's lengths.
local function test_keyed_blake2s_128_matches_wireguard_mac1()
  local key = seq(32, 0x40)
  local record Mac
    length: integer
    mac: string
  end
  local macs: {Mac} = {
    { length = 0, mac = "7a6df15d1fee55debfbe43143bcd7f0c" },
    { length = 116, mac = "e9aa203175b64952db35a1fc6576ea53" },
    { length = 148, mac = "e38e3099bec5f331f6a66020a094a554" },
  }
  for _, m in ipairs(macs) do
    local mac = Hash.blake2s(seq(m.length, 7), { key = key, size = 16 })
    assert(Codec.hex(mac) == m.mac, tostring(m.length))
  end
end

local function test_blake2s_refuses_a_long_key_or_a_size_out_of_range()
  Test.raises(function() Hash.blake2s("x", { key = string.rep("k", 33) }) end, "key")
  Test.raises(function() Hash.blake2s("x", { size = 0 }) end, "size")
  Test.raises(function() Hash.blake2s("x", { size = 33 }) end, "size")
  assert(#Hash.blake2s("x", { size = 1 }) == 1)
end

local function test_hmac_blake2s_matches_go_for_keys_around_the_block()
  local message = seq(50, 1)
  local record Mac
    key_length: integer
    mac: string
  end
  local macs: {Mac} = {
    { key_length = 0, mac = "dcf4813114f78a4186ae4a2cad231b5c86ef2765bd061ce2b18b1df9a20cf208" },
    { key_length = 16, mac = "43b4891d82a7665feb2bccb201e5084b56b62afcf1d391c13b184194881e192f" },
    { key_length = 32, mac = "7f595fa3f0a94425925df512d3f9f77c8ff20b7cccd4d35d30ff38727c10fdea" },
    { key_length = 64, mac = "b07a77b800bd4a0aa1783bc3833212542f50b5d2187fc23b4c37fa1689d95d87" },
    { key_length = 65, mac = "6242db565872e55aafbb23a55ae917cdcb12f9a6ec87fadcca9af92d22147f62" },
    { key_length = 100, mac = "71f1c7fbe35cdf443001f37d6ed31f6c14700f98dbfa3b5195afa8f268ce81a9" },
  }
  for _, m in ipairs(macs) do
    local key = seq(m.key_length, 0x80)
    assert(Codec.hex(Hash.hmac("blake2s", key, message)) == m.mac, tostring(m.key_length))
    local mac = assert(Hash.hmac_hasher("blake2s", key))
    mac:update(message:sub(1, 20))
    mac:update(message:sub(21))
    assert(Codec.hex(assert(mac:digest())) == m.mac, "incremental " .. tostring(m.key_length))
  end
end

--- Noise's HKDF over BLAKE2s, as wireguard-go's KDF1, KDF2 and KDF3
--- compute it: [`Hash.hkdf`] with the chaining key as salt and no info.
local function test_hkdf_blake2s_is_wireguard_kdf()
  local chaining_key = unhex("202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f")
  local input = unhex("606162636465666768696a6b6c6d6e6f707172737475767778797a7b7c7d7e7f")
  local t0 = "b80d751db17d05e61ff35d9b89cf2b5c8d2bf4ac0c35acba7b19caf0c2a3e6f9"
  local t1 = "389716a18d37cb27a028cace1d7ebd90af1047b0f333cebe463ee34d1252b654"
  local t2 = "78e59fd9bc9e7e6e34b2da757215604cf7ec1fc5565a740d67c55681c805fbfe"
  assert(Codec.hex(Hash.hkdf("blake2s", input, chaining_key, "", 32)) == t0)
  assert(Codec.hex(Hash.hkdf("blake2s", input, chaining_key, "", 64)) == t0 .. t1)
  assert(Codec.hex(Hash.hkdf("blake2s", input, chaining_key, "", 96)) == t0 .. t1 .. t2)
  -- An empty input, as WireGuard derives its transport keys.
  assert(Codec.hex(Hash.hkdf("blake2s", "", chaining_key, "", 64)) ==
      "b729608660f087101de695d4ef11f2ab7765348ce4a967b6c73740202bc0dbab" ..
      "8ecc9582b7f0cc780a0cd430cfc06fcf2dbbebae6a7e5ff3f142667bf5c740bb")
end

--- WireGuard's initial chaining key and hash (its whitepaper, section
--- 5.4.2), which wireguard-go computes at startup.
local function test_blake2s_gives_wireguard_initial_chaining_key_and_hash()
  local chaining_key = Hash.digest("blake2s", "Noise_IKpsk2_25519_ChaChaPoly_BLAKE2s")
  assert(Codec.hex(chaining_key) == "60e26daef327efc02ec335e2a025d2d016eb4206f87277f52d38d1988b78cd36")
  assert(Codec.hex(Hash.digest("blake2s", chaining_key .. "WireGuard v1 zx2c4 Jason@zx2c4.com")) ==
      "2211b361081ac566691243db458ad5322d9c6c662293e8b70ee19c65ba079ef3")
end
