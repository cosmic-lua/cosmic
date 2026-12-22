local Array = require("cosmic.array")
--- Proves the digests and HMAC the core exposes against published
--- test vectors, in Teal and in SQL alike, and that an algorithm
--- nobody has heard of is refused rather than hashed.

local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local raw = require("internal.cosmic.hash")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local Bench = require("cosmic.bench")
local Rand = require("cosmic.rand")

Test.policy{ cpu_features = true }

local fox = "The quick brown fox jumps over the lazy dog"

--- The hasher a [`Holder`]'s finalizer hands back.
local revived_hasher: mut {integer: Hash.Hasher} = {}

--- A table whose finalizer hands back the hasher it holds.
local class Holder
  mut h?: Hash.Hasher
  function __gc(self)
    local held = self.h
    if held ~= nil then revived_hasher[1] = held end
  end
end

local record Vector
  algorithm: Hash.Algorithm
  message: string
  digest: string
end

local record Mac
  algorithm: Hash.Algorithm
  mac: string
end

local record SipHash
  options: Hash.SipHashOptions
  tags: {string}
end

local record Hmac
  algorithm: Hash.Algorithm
  key: string
  message: string
  mac: string
end

local vectors: {Vector} = {
  { algorithm = "unsafe-md5", message = "", digest = "d41d8cd98f00b204e9800998ecf8427e" },
  { algorithm = "unsafe-sha1", message = "abc", digest = "a9993e364706816aba3e25717850c26c9cd0d89d" },
  { algorithm = "sha224", message = "abc", digest = "23097d223405d8228642a477bda255b32aadbce4bda0b3f7e36c9da7" },
  { algorithm = "sha256", message = "abc", digest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" },
  { algorithm = "sha384", message = "abc", digest = "cb00753f45a35e8bb5a03d699ac65007272c32ab0eded1631a8b605a43ff5bed" ..
      "8086072ba1e7cc2358baeca134c825a7" },
  { algorithm = "sha512", message = "abc", digest = "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a" ..
      "2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f" },
  { algorithm = "sha3-256", message = "abc", digest = "3a985da74fe225b2045c172d6bd390bd855f086e3e9d525b46bfe24511431532" },
  { algorithm = "sha3-512", message = "abc", digest = "b751850b1a57168a5693cd924b6b096e08f621827444f70d884f5d0240d2712e" ..
      "10e116e9192af3c91a7ec57647e3934057340b4cf408d5a56592f8274eec53f0" },
  { algorithm = "blake2s", message = "abc", digest = "508c5e8c327c14e2e1a72ba34eeb452f37458b209ed63a294d999b4c86675982" },
}

local macs: {Mac} = {
  { algorithm = "unsafe-md5", mac = "80070713463e7749b90c2dc24911e275" },
  { algorithm = "sha256", mac = "f7bc83f430538424b13298e6aa6fb143ef4d59a14946175997479dbc2d1a3cd8" },
  { algorithm = "sha512", mac = "b42af09057bac1e2d41708e48a902e09b5ff7f12ab428a4fe86653c73dd248fb" ..
      "82f948a549f7b791a5b41915ee4d1ec3935357e4e2317250d0372afa2ebeeb3a" },
}

local function test_equal_compares_every_byte()
  local mac = Hash.hmac("sha256", "key", fox)
  assert(Hash.equal(mac, mac))
  assert(Hash.equal(mac, Hash.hmac("sha256", "key", fox)))
  assert(Hash.equal("", ""))
  assert(Hash.equal("a\0b", "a\0b"))
  assert(not Hash.equal("a\0b", "a\0c"))
  -- Each byte position decides: a flip at the first, a middle and the
  -- last byte, and in the high bit, is unequal.
  for _, at in ipairs({ 1, 16, 32 }) do
    for _, flip in ipairs({ 1, 0x80, 0xff }) do
      local flipped: mut {integer} = {}
      for i, byte in ipairs({ mac:byte(1, -1) }) do
        flipped[#flipped + 1] = if i == at then byte ~ flip else byte end
      end
      assert(not Hash.equal(mac, string.char(table.unpack(flipped))),
        "byte " .. tostring(at) .. " flipped by " .. tostring(flip))
    end
  end
end

local function test_equal_refuses_a_length_mismatch()
  assert(not Hash.equal("abc", "ab"))
  assert(not Hash.equal("ab", "abc"))
  assert(not Hash.equal("", "a"))
  assert(not Hash.equal("a\0", "a"))
end

local function test_digests_match_published_vectors()
  for _, v in ipairs(vectors) do
    assert(Codec.hex(Hash.digest(v.algorithm, v.message)) == v.digest, v.algorithm)
  end
  assert(Hash.hex_sha256("abc") == Array.at(vectors, 4).digest)
end

local function test_hmac_matches_published_vectors()
  for _, v in ipairs(macs) do
    assert(Codec.hex(Hash.hmac(v.algorithm, "key", fox)) == v.mac, v.algorithm)
  end
end

--- The raw HMAC of `message` fed to [`Hash.hmac_hasher`] in pieces of `step` bytes.
local function chunked_hmac(algorithm: Hash.Algorithm, key: string, message: string, step: integer): string
  local mac = assert(Hash.hmac_hasher(algorithm, key))
  local at = 1
  while at <= #message do
    mac:update(message:sub(at, at + step - 1))
    at = at + step
  end
  return (assert(mac:digest()))
end

local function test_incremental_hmac_matches_published_vectors()
  local ones = string.rep("\x0b", 20)
  local long_key = string.rep("\xaa", 131)
  local text = "Test Using Larger Than Block-Size Key - Hash Key First"
  -- RFC 4231 cases 1, 2 and 6 (SHA-256), RFC 2202 cases 1, 2 and 6 (MD5, SHA-1).
  local cases: {Hmac} = {
    { algorithm = "sha256", key = ones, message = "Hi There", mac = "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7" },
    { algorithm = "sha256", key = "Jefe", message = "what do ya want for nothing?", mac = "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843" },
    { algorithm = "sha256", key = long_key, message = text, mac = "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54" },
    { algorithm = "unsafe-md5", key = string.rep("\x0b", 16), message = "Hi There", mac = "9294727a3638bb1c13f48ef8158bfc9d" },
    { algorithm = "unsafe-md5", key = "Jefe", message = "what do ya want for nothing?", mac = "750c783e6ab0b503eaa86e310a5db738" },
    { algorithm = "unsafe-md5", key = string.rep("\xaa", 80), message = text, mac = "6b1ab7fe4bd7bf8f0b62e6ce61b9d0cd" },
    { algorithm = "unsafe-sha1", key = string.rep("\x0b", 20), message = "Hi There", mac = "b617318655057264e28bc0b6fb378c8ef146be00" },
    { algorithm = "unsafe-sha1", key = "Jefe", message = "what do ya want for nothing?", mac = "effcdf6ae5eb2fa2d27416d5f184df9c259a7c79" },
    { algorithm = "unsafe-sha1", key = string.rep("\xaa", 80), message = text, mac = "aa4ae5e15272d00e95705637ce8a3b55ed402112" },
  }
  for _, case in ipairs(cases) do
    for _, step in ipairs({ 1, 3, 64, 1000 }) do
      assert(Codec.hex(chunked_hmac(case.algorithm, case.key, case.message, step)) == case.mac,
        case.algorithm .. " in chunks of " .. tostring(step))
    end
  end
end

--- What an HMAC key is padded to, per algorithm (the rate of a SHA-3 sponge).
local blocks: {Hash.Algorithm:integer} = {
  ["unsafe-md5"] = 64, ["unsafe-sha1"] = 64, ["sha224"] = 64, ["sha256"] = 64, ["sha384"] = 128, ["sha512"] = 128,
  ["sha3-224"] = 144, ["sha3-256"] = 136, ["sha3-384"] = 104, ["sha3-512"] = 72, ["blake2s"] = 64,
}

local function test_incremental_hmac_agrees_with_hmac_for_every_algorithm()
  local message = string.rep("0123456789abcdef", 40)
  for algorithm, block in pairs(blocks) do
    -- Each algorithm's own block boundary, besides the lengths every one meets.
    for _, length in ipairs({ 0, 1, 64, 71, 72, 73, 104, 136, 144, 145, 300, block - 1, block, block + 1 }) do
      local key = string.rep("k", length)
      local want = Hash.hmac(algorithm, key, message)
      for _, step in ipairs({ 1, 7, 128, #message }) do
        assert(chunked_hmac(algorithm, key, message, step) == want,
          algorithm .. " key " .. tostring(length) .. " chunks of " .. tostring(step))
      end
      -- An empty message: no update at all, and one empty update.
      local none = assert(Hash.hmac_hasher(algorithm, key))
      assert(none:digest() == Hash.hmac(algorithm, key, ""))
      local empty = assert(Hash.hmac_hasher(algorithm, key))
      empty:update("")
      assert(empty:digest() == Hash.hmac(algorithm, key, ""))
    end
  end
end

--- Many HMACs can be started and left unfinished at once: no hasher
--- holds a resource of a fixed pool. (Mbed TLS's PSA API put each key
--- in one of 32 slots, which made the thirty-third live hasher fail to
--- start when a slot was left behind.)
local function test_many_unfinished_incremental_hmacs_can_be_live_at_once()
  local live: mut {Hash.Hasher} = {}
  for i = 1, 100 do
    local mac, trouble = Hash.hmac_hasher("sha256", "key" .. tostring(i))
    assert(mac ~= nil, "hasher " .. tostring(i) .. ": " .. tostring(trouble))
    mac:update("message " .. tostring(i))
    live[i] = mac
  end
  for i, mac in ipairs(live) do
    assert(mac:digest() == Hash.hmac("sha256", "key" .. tostring(i), "message " .. tostring(i)), "hasher " .. tostring(i))
  end
end

local function test_incremental_hmac_is_finished_by_digest()
  local mac = assert(Hash.hmac_hasher("sha256", "key"))
  mac:update("abc")
  assert(mac:digest() == Hash.hmac("sha256", "key", "abc"))
  Test.raises(function() mac:update("more") end)
  Test.raises(function() local _, _ = mac:digest() end)
  Test.raises(function() local _, _ = Hash.hmac_hasher("nonesuch" as Hash.Algorithm, "key") end) -- checked: cast_refused
  do local _abandoned <close> = assert(Hash.hmac_hasher("sha256", "key")) end
end

local function test_incremental_hmac_throws_naming_the_finished_hasher()
  local mac = assert(Hash.hmac_hasher("sha256", "key"))
  assert(mac:digest())
  local ok, trouble = pcall(function()
    local _, _ = mac:digest()
  end)
  assert(not ok and tostring(trouble):find("hash: the hasher is finished", 1, true) ~= nil, tostring(trouble))
  local updated = pcall(mac.update, mac, "more") -- checked: alternatives_as_value
  assert(not updated)
  local _, why = pcall(function(): any
    mac:update("more")
    return nil -- checked: any_use
  end)
  assert(tostring(why):find("hash: the hasher is finished", 1, true), tostring(why))
end

local function hmac_of(algorithm: Hash.Algorithm, key: string)
  local _, _ = Hash.hmac_hasher(algorithm, key)
end

local function test_incremental_hmac_raises_on_an_unknown_algorithm()
  local ok, trouble = pcall(hmac_of, "sha0" as Hash.Algorithm, "key") -- checked: cast_refused
  assert(not ok)
  assert(tostring(trouble):find("hash: no such digest algorithm", 1, true), tostring(trouble))
end

local function test_incremental_hmac_answers_no_failure()
  local mac, trouble = Hash.hmac_hasher("sha256", "key")
  assert(mac ~= nil and trouble == nil, trouble)
  mac:update(fox)
  local code, dtrouble = mac:digest()
  assert(code == Hash.hmac("sha256", "key", fox) and dtrouble == nil, dtrouble)
end

local function test_a_closed_incremental_hmac_is_finished()
  local kept: Hash.Hasher
  do
    local mac <close> = assert(Hash.hmac_hasher("sha512", "key"))
    mac:update("abc")
    kept = mac
  end
  Test.raises(function() kept:update("more") end)
  Test.raises(function() local _, _ = kept:digest() end)
  -- Closing a finished one is harmless too.
  do
    local mac <close> = assert(Hash.hmac_hasher("sha3-256", "key"))
    assert(mac:digest())
  end
end

local function test_an_incremental_hmac_revived_by_a_finalizer_is_finished()
  do
    local holder: Holder = { h = nil }
    holder.h = assert(Hash.hmac_hasher("sha256", "key"))
  end
  collectgarbage()
  collectgarbage()
  local kept = assert(revived_hasher[1], "the finalizer ran")
  revived_hasher[1] = nil
  Test.raises(function() kept:update("abc") end)
  Test.raises(function() local _, _ = kept:digest() end)
end

--- Two incremental HMACs under different keys, fed alternately, do not
--- share state: each returns what a one-shot HMAC under its own key does.
local function test_incremental_hmacs_are_independent()
  local one = assert(Hash.hmac_hasher("sha256", "one"))
  local two = assert(Hash.hmac_hasher("sha256", "two"))
  one:update("a")
  two:update("x")
  one:update("b")
  two:update("y")
  assert(one:digest() == Hash.hmac("sha256", "one", "ab"))
  assert(two:digest() == Hash.hmac("sha256", "two", "xy"))
end

--- HMAC takes a key of any length (RFC 2104): an empty one, and one
--- longer than the block -- RFC 4231's case 6 at 131 bytes, and keys
--- past the 8 KiB the crypto library imports -- as well as ones exactly
--- a block long, which are used as they are.
local function test_hmac_takes_a_key_of_any_length()
  local rfc4231 = "Test Using Larger Than Block-Size Key - Hash Key First"
  local cases: {Hmac} = {
    { algorithm = "sha256", key = "", message = fox, mac = "fb011e6154a19b9a4c767373c305275a5a69e8b68b0b4c9200c383dced19a416" },
    { algorithm = "sha256", key = string.rep("\xaa", 131), message = rfc4231, mac = "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54" },
    { algorithm = "sha256", key = string.rep("k", 64), message = fox, mac = "bbbf90167fe46c7a3fa5b549325ad6428715eae339737730860fcea2c3f43d5c" },
    { algorithm = "sha256", key = string.rep("k", 200), message = fox, mac = "86522d64cfd7d3d21199f47288e74cdc22a6395aff54f0270c7feef1d0fa61bf" },
    { algorithm = "sha256", key = string.rep("k", 10000), message = fox, mac = "ec6e8734d2a5ac3ffe12eb18377f17850fbd8999a7e77a9882c7385da477055f" },
    { algorithm = "sha512", key = "", message = fox, mac = "1de78322e11d7f8f1035c12740f2b902353f6f4ac4233ae455baccdf9f377915" ..
        "66e790d5c7682aad5d3ceca2feff4d3f3fdfd9a140c82a66324e9442b8af71b6" },
    { algorithm = "sha512", key = string.rep("\xaa", 131), message = rfc4231, mac = "80b24263c7c1a3ebb71493c1dd7be8b49b46d1f41b4aeec1121b013783f8f352" ..
        "6b56d037e05f2598bd0fd2215d6a1e5295e64f73f63f0aec8b915a985d786598" },
    { algorithm = "sha512", key = string.rep("k", 128), message = fox, mac = "d4835efaf497c0d1fe88eb16df0e805fd68ae5adb623d08b5cea86fd57d7df59" ..
        "cdfe1c7092c4c3629d5a63c0d13a6e1b25cd24c937b10013dd059f05e7a639f9" },
    { algorithm = "sha512", key = string.rep("k", 200), message = fox, mac = "2ec850d56a434619da67d65f350b4a2caad666d274cf844ee9ac03f73e14d201" ..
        "2bc00387fc44ee2404aa91155181ae98ee75b0497788ca045997ef2462e82f91" },
    { algorithm = "sha512", key = string.rep("k", 10000), message = fox, mac = "2acc5c34c7fc0fa0b8e483f1155219f42af8a7d6448e51d520f30d1a48d100da" ..
        "1929cd07ba7629453a50c03a915ea3bae7d0aa41ffdf3922a04f1c9614b3f5eb" },
  }
  local db = assert(Sqlite.memory())
  for _, case in ipairs(cases) do
    local label = case.algorithm .. " with a " .. tostring(#case.key) .. "-byte key"
    assert(Codec.hex(Hash.hmac(case.algorithm, case.key, case.message)) == case.mac, label)
    local rows = assert(db:rows("SELECT lower(hex(hmac(?1, ?2, ?3)))",
      { { text = case.algorithm }, { blob = case.key }, { text = case.message } }))
    assert(Array.at(rows, 1):text(1) == case.mac, "SQL, " .. label)
  end
  local _, _ = db:close()
end

--- Bytes `first` through `last`, one of each in order.
local function run_of(first: integer, last: integer): string
  local bytes: mut {string} = {}
  for byte = first, last do
    bytes[#bytes + 1] = string.char(byte)
  end
  return table.concat(bytes)
end

--- RFC 5869, appendix A: test cases 1 to 3 (SHA-256) and 4 and 7 (SHA-1),
--- which between them hold a salt, a salt longer than a block, an empty
--- salt and info, and outputs of more than one digest.
local function test_hkdf_matches_published_vectors()
  local function unhex(text: string): string
    return (assert(Codec.unhex(text)))
  end
  local short = string.rep("\x0b", 22)
  assert(Hash.hkdf("sha256", short, run_of(0x00, 0x0c), run_of(0xf0, 0xf9), 42) == unhex(
    "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865"))
  assert(Hash.hkdf("sha256", run_of(0x00, 0x4f), run_of(0x60, 0xaf), run_of(0xb0, 0xff), 82) == unhex(
    "b11e398dc80327a1c8e7f78c596a49344f012eda2d4efad8a050cc4c19afa97c" ..
      "59045a99cac7827271cb41c65e590e09da3275600c2f09b8367793a9aca3db71" ..
      "cc30c58179ec3e87c14c01d5c1f3434f1d87"))
  assert(Hash.hkdf("sha256", short, "", "", 42) == unhex(
    "8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d9d201395faa4b61a96c8"))
  assert(Hash.hkdf("unsafe-sha1", string.rep("\x0b", 11), run_of(0x00, 0x0c), run_of(0xf0, 0xf9), 42) == unhex(
    "085a01ea1b10f36933068b56efa5ad81a4f14b822f5b091568a9cdd4f155fda2c22e422478d305f3f896"))
  assert(Hash.hkdf("unsafe-sha1", string.rep("\x0c", 22), "", "", 42) == unhex(
    "2c91117204d745f3500d636a62f64f0ab3bae548aa53d423b0d1f27ebba6f5e5673a081d70cce7acfc48"))
  -- Python's hmac and hashlib gave these, for an algorithm of each other family.
  assert(Hash.hkdf("unsafe-md5", "k", "", "i", 40) == unhex(
    "8e0973aad3d13bf5e343bf8b281784862e5fe00c7edadfa006d73bc8f6b4a3202d4047fdfda39184"))
  assert(Hash.hkdf("sha3-256", "k", "", "i", 40) == unhex(
    "ff6b36533d1d8276c5955ad7a4f311ccbf715524ed8cd14783899512e9ee126e8404a96ce2d67d08"))
end

local function test_hkdf_holds_its_length_to_255_digests()
  assert(Hash.hkdf("sha256", "k", "s", "i", 0) == "")
  local longest = Hash.hkdf("sha256", "k", "s", "i", 255 * 32)
  assert(#longest == 255 * 32)
  -- Every block to the last, whose counter is 255: Python's digest of the same bytes.
  assert(Hash.hex_sha256(longest) == "813255b76aa629b61a02f931fad42294020186e8b7fcc89add6e736456703a02")
  assert(Hash.hkdf("sha256", "k", "s", "i", 33) == longest:sub(1, 33))
  for _, length in ipairs({ -1, 255 * 32 + 1 }) do
    local raised = Test.raises(function() Hash.hkdf("sha256", "k", "s", "i", length) end)
    assert(raised:find("hkdf's length must be from 0 to 8160 for sha256", 1, true) ~= nil, raised)
  end
  assert(#Hash.hkdf("sha512", "k", "s", "i", 255 * 64) == 255 * 64)
end

local function test_an_unknown_algorithm_raises()
  local ok, trouble = pcall(Hash.digest, "sha0" as Hash.Algorithm, "abc") -- checked: cast_refused
  assert(not ok)
  assert(tostring(trouble):find("hash: no such digest algorithm", 1, true) ~= nil,
    tostring(trouble))
end

local function test_sql_knows_the_same_digests()
  local db = assert(Sqlite.memory())
  for _, v in ipairs(vectors) do
    local rows = assert(db:rows(
      "SELECT lower(hex(digest(?1, ?2)))", { { text = v.algorithm }, { text = v.message } }))
    assert(Array.at(rows, 1):text(1) == v.digest, v.algorithm)
  end
  for _, v in ipairs(macs) do
    local rows = assert(db:rows(
      "SELECT lower(hex(hmac(?1, 'key', ?2)))", { { text = v.algorithm }, { text = fox } }))
    assert(Array.at(rows, 1):text(1) == v.mac, v.algorithm)
  end
  local same = assert(db:rows("SELECT sha256('abc') = digest('sha256', 'abc')"))
  assert(Array.at(same, 1):integer(1) == 1)
  local nulls = assert(db:rows(
    "SELECT digest(NULL, 'abc') IS NULL, hmac('sha256', NULL, 'abc') IS NULL"))
  assert(Array.at(nulls, 1):integer(1) == 1 and Array.at(nulls, 1):integer(2) == 1)
  local rows, trouble = db:rows("SELECT digest('sha0', 'abc')")
  assert(rows == nil)
  assert(tostring(trouble):find("no such digest algorithm", 1, true) ~= nil, trouble)
  local _, _ = db:close()
end

local function test_hasher_matches_digest_for_chunked_input()
  local algorithms: {Hash.Algorithm} = { "unsafe-sha1", "sha256", "sha512", "unsafe-md5" }
  for _, algorithm in ipairs(algorithms) do
    local whole = string.rep(fox, 37)
    local hasher = assert(Hash.hasher(algorithm))
    local pos = 1
    local sizes = { 1, 2, 3, 5, 8, 13, 4096 }
    local size_i = 1
    while pos <= #whole do
      -- The index is 1 to #sizes.
      local size = Array.at(sizes, (size_i - 1) % #sizes + 1)
      size_i = size_i + 1
      local piece = whole:sub(pos, pos + size - 1)
      hasher:update(piece)
      pos = pos + #piece
    end
    local digest = assert(hasher:digest())
    assert(digest == Hash.digest(algorithm, whole), algorithm)
  end
end

local function test_hasher_throws_after_digest()
  local hasher = assert(Hash.hasher("sha256"))
  hasher:update("abc")
  assert(hasher:digest())
  local ok, trouble = pcall(function()
    hasher:update("more")
  end)
  assert(not ok and tostring(trouble):find("finished", 1, true) ~= nil)
  Test.raises(function() local _, _ = hasher:digest() end)
end

local function test_hasher_raises_on_an_unknown_algorithm()
  local ok, trouble = pcall(function() local _, _ = Hash.hasher("sha0" as Hash.Algorithm) end) -- checked: cast_refused
  assert(not ok)
  assert(tostring(trouble):find("hash: no such digest algorithm", 1, true) ~= nil,
    tostring(trouble))
end

local function test_hasher_and_digest_carry_no_failure()
  local hasher, trouble = Hash.hasher("sha256")
  assert(hasher ~= nil and trouble == nil, trouble)
  hasher:update("abc")
  local digest, dtrouble = hasher:digest()
  assert(digest == Hash.digest("sha256", "abc") and dtrouble == nil, dtrouble)
end

local function test_a_hasher_revived_by_a_finalizer_is_finished()
  do
    local holder: Holder = { h = nil }
    holder.h = assert(Hash.hasher("sha256"))
  end
  collectgarbage()
  collectgarbage()
  local kept = assert(revived_hasher[1], "the finalizer ran")
  revived_hasher[1] = nil
  local ok, why = pcall(function(): any
    kept:update("abc")
    return nil -- checked: any_use
  end)
  assert(not ok and tostring(why):find("finished", 1, true) ~= nil, tostring(why))
  Test.raises(function() local _, _ = kept:digest() end)
end

local function test_a_closed_hasher_is_finished()
  local kept: Hash.Hasher
  do
    local hasher <close> = assert(Hash.hasher("sha256"))
    hasher:update("abc")
    kept = hasher
  end
  Test.raises(function() kept:update("more") end)
  Test.raises(function() local _, _ = kept:digest() end)
  -- Closing a digested hasher is harmless too.
  do
    local hasher <close> = assert(Hash.hasher("unsafe-md5"))
    assert(hasher:digest())
  end
end

--- SipHash under the key 00 01 .. 0f, of the first n bytes of 00 01 ..
--- (wrapping past ff): the reference vectors' scheme, with the tags
--- zig's std.crypto.auth.siphash computes (the first of SipHash-2-4's,
--- 310e0edd47db6f72, is the paper's own). The lengths reach a word's
--- tail of 0, 1, 3 and 7 bytes, and past 255, where the length byte the
--- last word carries wraps.
local siphash_lengths: {integer} = { 0, 1, 3, 7, 8, 15, 16, 63, 257 }
local siphash_vectors: {SipHash} = {
  { options = {}, tags = { "310e0edd47db6f72", "fd67dc93c539f874", "2d7efbd796666785", "37d1018bf50002ab",
    "6224939a79f5f593", "e545be4961ca29a1", "db9bc2577fcc2a3f", "724506eb4c328a95", "4897b2558d7b818a" } },
  { options = { size = 16 }, tags = { "a3817f04ba25a8e66df67214c7550293",
    "da87c1d86b99af44347659119b22fc45", "9c70b60c5267a94e5f33b6b02985ed51",
    "a1f1ebbed8dbc153c0b84aa61ff08239",
    "3b62a9ba6258f5610f83e264f31497b4", "5493e99933b0a8117e08ec0f97cfc3d9",
    "6ee2a4ca67b054bbfd3315bf85230577", "5150d1772f50834a503e069a973fbd7c", "1b25fee1ef6fbb23179c26056c2995fc" } },
  { options = { compression = 1, finalization = 3, size = 16 }, tags = { "e77ebcb22788a5befd62db6add303001",
    "fc6f370460d3eda85e0573cc2b2ff063", "6bc5ccfa1edcf79f4823187712ebd743",
    "1084b923f2aae0c3a62f2ec80848ab77",
    "aa12fee1d5e3dab4724f16ab35f9c799", "c17e5505b2bd526c2921cdec1e7e0109",
    "d0a8d95715518eebb513b0f83d9e1793", "4c5800e34efe426f079f6b0aa75260ad", "13749065b1571a858bd8b998656046a7" } },
  { options = { compression = 1, finalization = 3 }, tags = { "dcc40f055801acab", "93ca577df39bf4c9", "fbf7dde7b80af88b",
    "4011b19b987d92d3", "8e9a298d11959036", "5699512a6dd820d3", "668b907d1add4fcc",
    "a8b3bbb76290199d", "b8733c21a6fc8f5d" } },
}

local function test_siphash_matches_reference_vectors()
  local key, message = "", ""
  for i = 0, 15 do
    key = key .. string.char(i)
  end
  for i = 0, 299 do
    message = message .. string.char(i % 256)
  end
  for _, case in ipairs(siphash_vectors) do
    for i, n in ipairs(siphash_lengths) do
      local got = Codec.hex(Hash.siphash(key, message:sub(1, n), case.options))
      -- Each vector holds one tag per length.
      local want = Array.at(case.tags, i)
      assert(got == want, tostring(n) .. " bytes: " .. got .. " ~= " .. want)
    end
  end
end

local function test_siphash_refuses_a_bad_key_or_variant()
  local key = string.rep("k", 16)
  assert(not pcall(Hash.siphash, string.rep("k", 15), "m")) -- checked: alternatives_as_value
  assert(not pcall(Hash.siphash, string.rep("k", 17), "m")) -- checked: alternatives_as_value
  Test.raises(function() Hash.siphash(key, "m", { size = 12 }) end)
  Test.raises(function() Hash.siphash(key, "m", { compression = 0 }) end)
  Test.raises(function() Hash.siphash(key, "m", { finalization = 65 }) end)
  assert(Hash.siphash(key, "m", {}) == Hash.siphash(key, "m",
    { compression = 2, finalization = 4, size = 8 }))
end

--- A file of more than two chunks, so that a digest built from one read, or
--- from the first chunk alone, would differ.
local function test_file_digests_what_is_larger_than_a_chunk(tmp: string)
  local piece = fox .. "\n"
  local whole = string.rep(piece, (2 * (1 << 20) + 12345) // #piece + 1)
  assert(#whole > 2 * (1 << 20))
  local path = tmp .. "/big.bin"
  assert(Fs.write(path, whole))
  local algorithms: {Hash.Algorithm} = { "unsafe-md5", "unsafe-sha1", "sha256", "sha3-256", "sha512" }
  for _, algorithm in ipairs(algorithms) do
    local digest, why = Hash.file(algorithm, path)
    assert(digest == Hash.digest(algorithm, whole), algorithm .. ": " .. tostring(why))
    assert(why == nil)
  end
  assert(assert(Hash.hex_file("sha256", path)) == Hash.hex_sha256(whole))
end

local function test_file_digests_an_empty_file_and_one_of_exactly_a_chunk(tmp: string)
  assert(Fs.write(tmp .. "/empty", ""))
  assert(assert(Hash.file("sha256", tmp .. "/empty")) == Hash.sha256(""))
  local exact = string.rep("x", 1 << 20)
  assert(Fs.write(tmp .. "/exact", exact))
  assert(assert(Hash.file("sha256", tmp .. "/exact")) == Hash.sha256(exact))
end

local function test_file_names_the_path_it_cannot_read(tmp: string)
  local digest, why = Hash.file("sha256", tmp .. "/missing")
  assert(digest == nil and tostring(why):find(tmp .. "/missing", 1, true) ~= nil, why)
  local hex, hex_why = Hash.hex_file("sha256", tmp .. "/missing")
  assert(hex == nil and hex_why.message == why.message)
  -- A directory opens but cannot be read.
  local dir_digest, dir_why = Hash.file("sha256", tmp)
  assert(dir_digest == nil and tostring(dir_why):find(tmp, 1, true) ~= nil, dir_why)
end

--- feed_fd feeds from the descriptor's own position, at most `most`
--- bytes a call, and 0 at its end; an HMAC hasher takes it as a digest's
--- does. A descriptor that cannot be read fails with its errno, and a
--- count under 1 raises.
local function test_feed_fd_feeds_at_most_most_bytes_from_the_position(tmp: string)
  local whole = string.rep(fox, 3000)
  local path = tmp .. "/f"
  assert(Fs.write(path, whole))
  local file <close> = assert(Fs.open_read(path))
  local h <close> = assert(raw.hasher("sha256"))
  assert(raw.feed_fd(h, file.fd, 10) == 10)
  assert(raw.feed_fd(h, file.fd, 100000) == 100000)
  assert(raw.feed_fd(h, file.fd, 1 << 30) == #whole - 100010)
  assert(raw.feed_fd(h, file.fd, 1 << 30) == 0)
  assert(h:digest() == Hash.sha256(whole))
  local again <close> = assert(Fs.open_read(path))
  local mac <close> = assert(raw.hmac_hasher("sha256", "key"))
  assert(raw.feed_fd(mac, again.fd, 1 << 30) == #whole)
  assert(mac:digest() == Hash.hmac("sha256", "key", whole))
  local dir <close> = assert(Fs.open_read(tmp))
  local d <close> = assert(raw.hasher("sha256"))
  local fed, why, errno = raw.feed_fd(d, dir.fd, 1 << 20)
  assert(fed == nil and type(why) == "string" and errno == sys.EISDIR, tostring(why))
  Test.raises(function() local _, _ = raw.feed_fd(d, dir.fd, 0) end, "must be at least 1")
end

--- feed_fd takes one read of a pipe and returns, with its writer still
--- open: a stream reaches Lua again after each read. A finished hasher
--- raises.
local function test_feed_fd_takes_one_read_of_a_pipe()
  local ends = assert(sys.pipe())
  assert(sys.write(ends.writer, "abc") == 3)
  local h <close> = assert(raw.hasher("sha256"))
  assert(raw.feed_fd(h, ends.reader, 1 << 20) == 3)
  assert(sys.write(ends.writer, "de") == 2)
  assert(raw.feed_fd(h, ends.reader, 1 << 20) == 2)
  assert(h:digest() == Hash.sha256("abcde"))
  Test.raises(function() local _, _ = raw.feed_fd(h, ends.reader, 1) end, "the hasher is finished")
  local _, _ = sys.close(ends.reader)
  local _, _ = sys.close(ends.writer)
end

--- The first 320 bytes of SHAttered's two PDFs (shattered.io, 2017):
--- a shared head, then the two near-collision blocks where they part.
--- Both have one plain SHA-1.
local shattered_head = "255044462d312e330a25e2e3cfd30a0a0a312030206f626a0a3c3c2f5769647468" ..
  "2032203020522f4865696768742033203020522f547970652034203020522f537562747970652035203020" ..
  "522f46696c7465722036203020522f436f6c6f7253706163652037203020522f4c656e6774682038203020" ..
  "522f42697473506572436f6d706f6e656e7420383e3e0a73747265616d0affd8fffe00245348412d312069" ..
  "7320646561642121212121852fec092339759c39b1a1c63c4c97e1fffe01"
local shattered_first = "7346dc9166b67e118f029ab621b2560ff9ca67cca8c7f85ba84c79030c2b3de218f86db3a90901d5df45c1" ..
  "4f26fedfb3dc38e96ac22fe7bd728f0e45bce046d23c570feb141398bb552ef5a0a82be331fea48037b8b5" ..
  "d71f0e332edf93ac3500eb4ddc0decc1a864790c782c76215660dd309791d06bd0af3f98cda4bc4629b1"
local shattered_second = "7f46dc93a6b67e013b029aaa1db2560b45ca67d688c7f84b8c4c791fe02b3df614f86db1690901c56b45c1" ..
  "530afedfb76038e972722fe7ad728f0e4904e046c230570fe9d41398abe12ef5bc942be33542a4802d98b5" ..
  "d70f2a332ec37fac3514e74ddc0f2cc1a874cd0c78305a21566461309789606bd0bf3f98cda8044629a1"

local function test_sha1dc_is_sha1_for_bytes_without_an_attack()
  for _, data in ipairs({ "", "abc", fox, string.rep("a", 1000) }) do
    assert(Hash.sha1dc(data)! == Hash.digest("unsafe-sha1", data))
    -- What comes in two parts is hashed as if joined, wherever it is cut.
    for _, cut in ipairs({ 0, 1, #data // 2, #data }) do
      assert(Hash.sha1dc(data:sub(1, cut), data:sub(cut + 1))! == Hash.sha1dc(data)!, tostring(cut))
    end
  end
end

local function test_sha1dc_refuses_both_shattered_prefixes()
  local first = Codec.unhex(shattered_head .. shattered_first)!
  local second = Codec.unhex(shattered_head .. shattered_second)!
  assert(first ~= second)
  -- Plain SHA-1 cannot tell them apart.
  assert(Hash.digest("unsafe-sha1", first) == Hash.digest("unsafe-sha1", second))
  for _, data in ipairs({ first, second }) do
    assert(Hash.sha1dc(data:sub(1, 100), data:sub(101)) == nil, "an attack in two parts")
    local digest, why = Hash.sha1dc(data)
    assert(digest == nil and why.message:find("collision attack (sha1 f92d74e3874587aaf443d1db961d4e26dde13e9c)", 1, true) ~= nil, why)
  end
end

--- Benches. 1 MiB of random bytes, hashed: bytes per operation give GB/s.
local MIB <const> = 1024 * 1024

local function digesting(b: Bench.B, algorithm: Hash.Algorithm)
  local bytes = Rand.new(2026):bytes(MIB)
  b.bytes = MIB
  b.reset()
  for _ = 1, b.n do
    local _ = Hash.digest(algorithm, bytes)
  end
end

local function bench_sha256_1_mib(b: Bench.B) digesting(b, "sha256") end
local function bench_sha512_1_mib(b: Bench.B) digesting(b, "sha512") end
local function bench_sha3_256_1_mib(b: Bench.B) digesting(b, "sha3-256") end
local function bench_md5_1_mib(b: Bench.B) digesting(b, "unsafe-md5") end

local function bench_hmac_sha256_1_mib(b: Bench.B)
  local bytes = Rand.new(2026):bytes(MIB)
  b.bytes = MIB
  b.reset()
  for _ = 1, b.n do
    local _ = Hash.hmac("sha256", "key", bytes)
  end
end

local function bench_siphash_1_mib(b: Bench.B)
  local bytes = Rand.new(2026):bytes(MIB)
  b.bytes = MIB
  b.reset()
  for _ = 1, b.n do
    local _ = Hash.siphash(string.rep("k", 16), bytes)
  end
end

--- MD5 and SHA-1 are broken, so only a name that says so reaches them:
--- the plain names are refused, and the error names the unsafe one, in
--- each way an algorithm is named. (The typed functions refuse them
--- when checked: the raw module takes any string.)
local function test_md5_and_sha1_need_their_unsafe_names()
  for _, name in ipairs({ "md5", "sha1" }) do
    local wanted = '"unsafe-' .. name .. '"'
    local ok, trouble = pcall(raw.digest, name, "abc")
    assert(not ok and tostring(trouble):find(wanted, 1, true) ~= nil, tostring(trouble))
    ok, trouble = pcall(function() local _, _ = raw.hasher(name) end)
    assert(not ok and tostring(trouble):find(wanted, 1, true) ~= nil, tostring(trouble))
    ok, trouble = pcall(raw.hmac, name, "key", "abc")
    assert(not ok and tostring(trouble):find(wanted, 1, true) ~= nil, tostring(trouble))
    local db = assert(Sqlite.memory())
    local rows, why = db:rows("SELECT digest(?1, 'abc')", { { text = name } })
    assert(rows == nil and tostring(why):find("unsafe-" .. name, 1, true) ~= nil, tostring(why))
    local _, _ = db:close()
  end
  assert(#Hash.digest("unsafe-md5", "abc") == 16 and #Hash.digest("unsafe-sha1", "abc") == 20)
end

--- Hash.algorithms names each algorithm once, the core's own blake2s
--- among them, and each digests.
local function test_algorithms_lists_each_once_and_each_digests()
  local seen: mut {string:boolean} = {}
  for _, name in ipairs(Hash.algorithms) do
    assert(seen[name] == nil, name)
    seen[name] = true
    assert(#Hash.digest(name, "") >= 16, name)
  end
  assert(seen["blake2s"] == true and seen["sha256"] == true and seen["unsafe-md5"] == true)
  assert(#Hash.algorithms == 11, tostring(#Hash.algorithms))
end

--- The ones' complement sum: RFC 1071's worked example, an odd last
--- byte as a word's high byte, a range, a running sum carried in, the
--- end-around carry, and the refusals of a bad range or sum.
local function test_ones_sum()
  local example = "\x00\x01\xf2\x03\xf4\xf5\xf6\xf7"
  assert(raw.ones_sum(example) == 0xddf2, ("%x"):format(raw.ones_sum(example)))
  assert(raw.ones_sum("\x12") == 0x1200)
  assert(raw.ones_sum("\x12\x34\x56") == 0x1234 + 0x5600)
  assert(raw.ones_sum(example, 0, 3, 6) == 0xf203 + 0xf4f5 - 0xffff)
  assert(raw.ones_sum("", 0x1234) == 0x1234)
  assert(raw.ones_sum(example, 0, 9, 8) == 0)
  assert(raw.ones_sum("\xff\xff\xff\xff") == 0xffff)
  assert(raw.ones_sum("\x00\x01", 0x2ffff) == 0x3)
  -- 0x1ffff folds to 0x10000, which folds again to 1.
  assert(raw.ones_sum("\xff\xff\x00\x01", 0xffff) == 0x0001)
  local _ = Test.raises(function() local _ = raw.ones_sum(example, -1) end, "sum must not be negative")
  local _ = Test.raises(function() local _ = raw.ones_sum(example, 0, 0, 2) end, "first must be at least 1")
  local _ = Test.raises(function() local _ = raw.ones_sum(example, 0, 1, 9) end, "last must be within")
  local _ = Test.raises(function() local _ = raw.ones_sum(example, 0, 4, 2) end, "first is past last")
end

--- A name is the whole string: one with a NUL and more after it names no
--- algorithm, though a C string compare stops at the NUL and reads
--- "sha256\0x" as "sha256", in each way an algorithm is named.
local function test_a_name_with_a_nul_in_it_is_no_algorithm()
  local name = "sha256\0x"
  local wanted = "no such digest algorithm"
  local ok, trouble = pcall(raw.digest, name, "abc")
  assert(not ok and tostring(trouble):find(wanted, 1, true) ~= nil, tostring(trouble))
  ok, trouble = pcall(raw.hmac, name, "key", "abc")
  assert(not ok and tostring(trouble):find(wanted, 1, true) ~= nil, tostring(trouble))
  ok, trouble = pcall(function() local _, _ = raw.hasher(name) end)
  assert(not ok and tostring(trouble):find(wanted, 1, true) ~= nil, tostring(trouble))
  ok, trouble = pcall(function() local _, _ = raw.hmac_hasher(name, "key") end)
  assert(not ok and tostring(trouble):find(wanted, 1, true) ~= nil, tostring(trouble))
  local db = assert(Sqlite.memory())
  for _, sql in ipairs({ "SELECT digest(?1, 'abc')", "SELECT hmac(?1, 'key', 'abc')" }) do
    local rows, why = db:rows(sql, { { text = name } })
    assert(rows == nil and tostring(why):find(wanted, 1, true) ~= nil, sql .. ": " .. tostring(why))
  end
  local _, _ = db:close()
end
