--- Proves NaCl's box and secretbox (`xsalsa20-poly1305` and
--- [`Cipher.box_key`]) and `xchacha20-poly1305` byte for byte against
--- what Go's golang.org/x/crypto (v0.61.0) computes: box.Precompute,
--- box.Seal, box.Open, secretbox.Seal and chacha20poly1305.NewX's Seal,
--- and that a sealed message any bit of which differs is refused.

local Cipher = require("cosmic.cipher")
local Codec = require("cosmic.codec")
local Key = require("cosmic.key")
local Test = require("cosmic.test")

Test.policy{ cpu_features = true }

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

--- `s` with bit `bit` (0 is the lowest bit of the first byte) inverted.
local function flipped(s: string, bit: integer): string
  local at = bit // 8 + 1
  local byte = assert(s:byte(at))
  return s:sub(1, at - 1) .. string.char(byte ~ (1 << (bit % 8))) .. s:sub(at + 1)
end

local nonce = seq(24, 0xa0)

local record Sealed
  length: integer
  sealed: string
end

-- box.Seal(nil, seq(length, 0x30), nonce, bob's public key, alice's secret).
local boxes: {Sealed} = {
  { length = 0, sealed = "53d8dbcfd03addd17bc91d271c0d9da2" },
  { length = 1, sealed = "f8446993b3e83ce53b088d39000b89f524" },
  { length = 31, sealed = "376847c44057502ac8a883af318e4c0e249c26504326269b376bd2f4aa73bc467c269d4e66d737aab757e020feff41" },
  { length = 32, sealed = "cec51ce0ce4e9c7c728029cd43d74bb4249c26504326269b376bd2f4aa73bc467c269d4e66d737aab757e020feff4145" },
  { length = 33, sealed = "d3a0f18bced80d0ed1f4c87d33eb5d0a249c26504326269b376bd2f4aa73bc467c269d4e66d737aab757e020feff4145" ..
      "60" },
  { length = 64, sealed = "c5f18d31078b760c0bfe59c85a84e290249c26504326269b376bd2f4aa73bc467c269d4e66d737aab757e020feff4145" ..
      "609870fca3af653a82f06cf39fa5329f9b70fb40f8d03b24c177f2b2b2968a2f" },
  { length = 100, sealed = "2394dec4f2f3d8322a45279136066dff249c26504326269b376bd2f4aa73bc467c269d4e66d737aab757e020feff4145" ..
      "609870fca3af653a82f06cf39fa5329f9b70fb40f8d03b24c177f2b2b2968a2f9cc0facab05da0b166e0d7a7900bc92d" ..
      "f10c9244771ac81035351b17660177ceff71bb38" },
}

-- secretbox.Seal(nil, seq(length, 0x30), nonce, seq(32, 0xc0)).
local secretboxes: {Sealed} = {
  { length = 0, sealed = "2d50b6329ca6c1b24414ce89a57271d9" },
  { length = 5, sealed = "e5eb505c97dae625dd8c85b3acc691f016f0c7929d" },
  { length = 200, sealed = "27cffaffe532e99ec0044aead9a2ace216f0c7929de4da4ca0b872168bea62adc27b19219211f20ae0839466da065d45" ..
      "ba903407aa7090ecf0a8e87a61ab20d218e1f9e4bcd9170dec8e2ca744cffae7e9af66000f565d11b7aa667231190af0" ..
      "7ea79418b94826a0506753a9fa1c1c39827efbf5d0c4f13a6f6114c5a95c8efeb5bf09fa18fdfd7eee376c498a1ab097" ..
      "72753146b1e540e12d352a720f0ae95809924678914b8e88754701c67c86dc44afe32c3ef7e4d96694209215989769" ..
      "483a8fa785554f421cf18d729d1d18160210835b95f1eda643" },
}

local function test_box_key_matches_go_box_precompute()
  local alice = assert(Key.secret("x25519", seq(32, 0x11)))
  local bob = assert(Key.secret("x25519", seq(32, 0x51)))
  assert(Codec.hex(alice.public.bytes) == "4d27bcee3135c4944b28d27dd809b07be10c35160d20131caa7e85575498d07c")
  assert(Codec.hex(bob.public.bytes) == "0233f006ef4bed144ea0a5bb46c7067c7c2acec5f8cc811f3df59fdcd5ac7614")
  local key = assert(Cipher.box_key(alice, bob.public))
  assert(Codec.hex(key) == "6a669e8e9f9e9c24e91573401500a4400df77b925a0f232e42259309045c1080")
  assert(assert(Cipher.box_key(bob, alice.public)) == key)
end

local function test_box_seal_and_open_match_go()
  local alice = assert(Key.secret("x25519", seq(32, 0x11)))
  local bob = assert(Key.secret("x25519", seq(32, 0x51)))
  local sending = assert(Cipher.box_key(alice, bob.public))
  local receiving = assert(Cipher.box_key(bob, alice.public))
  for _, b in ipairs(boxes) do
    local message = seq(b.length, 0x30)
    local sealed = Cipher.seal("xsalsa20-poly1305", sending, nonce, message)
    assert(Codec.hex(sealed) == b.sealed, tostring(b.length))
    assert(Cipher.open("xsalsa20-poly1305", receiving, nonce, unhex(b.sealed)) == message, tostring(b.length))
  end
end

local function test_secretbox_seal_matches_go()
  local key = seq(32, 0xc0)
  for _, b in ipairs(secretboxes) do
    local message = seq(b.length, 0x30)
    assert(Codec.hex(Cipher.seal("xsalsa20-poly1305", key, nonce, message)) == b.sealed, tostring(b.length))
    assert(Cipher.open("xsalsa20-poly1305", key, nonce, unhex(b.sealed)) == message, tostring(b.length))
  end
end

local function test_secretbox_refuses_any_changed_bit()
  local key = seq(32, 0xc0)
  local sealed = unhex(secretboxes[2]!.sealed)
  for bit = 0, #sealed * 8 - 1 do
    local plaintext, why = Cipher.open("xsalsa20-poly1305", key, nonce, flipped(sealed, bit))
    assert(plaintext == nil, "bit " .. tostring(bit) .. " opened")
    assert(why.message:find("does not authenticate", 1, true) ~= nil, why.message)
  end
  assert(Cipher.open("xsalsa20-poly1305", key, flipped(nonce, 0), sealed) == nil)
  assert(Cipher.open("xsalsa20-poly1305", flipped(key, 0), nonce, sealed) == nil)
  local short, why = Cipher.open("xsalsa20-poly1305", key, nonce, sealed:sub(1, 15))
  assert(short == nil and why.message:find("shorter than its tag", 1, true) ~= nil)
end

local function test_secretbox_refuses_aad_and_a_short_nonce()
  local key = seq(32, 0xc0)
  Test.raises(function() Cipher.seal("xsalsa20-poly1305", key, nonce, "m", "aad") end, "aad")
  Test.raises(function()
    local _, _ = Cipher.open("xsalsa20-poly1305", key, nonce, string.rep("\0", 16), "aad")
  end,
    "aad")
  -- The aad is refused before the message's length is looked at.
  Test.raises(function()
    local _, _ = Cipher.open("xsalsa20-poly1305", key, nonce, "short", "aad")
  end, "aad")
  Test.raises(function() Cipher.seal("xsalsa20-poly1305", key, seq(12, 0), "m") end, "nonce")
  -- An empty aad is no aad.
  assert(Cipher.seal("xsalsa20-poly1305", key, nonce, "m", "") == Cipher.seal("xsalsa20-poly1305", key, nonce, "m"))
end

local function test_box_key_refuses_a_low_order_point_and_other_keys()
  local alice = assert(Key.secret("x25519", seq(32, 0x11)))
  local zero = assert(Key.public("x25519", string.rep("\0", 32)))
  local key, why = Cipher.box_key(alice, zero)
  assert(key == nil and why.message:find("low order", 1, true) ~= nil)
  local signing = Key.generate("ed25519")
  Test.raises(function() local _, _ = Cipher.box_key(signing, alice.public) end, "X25519")
end

local function test_xchacha20_poly1305_matches_go()
  local key = seq(32, 0xc0)
  local message = seq(40, 0x30)
  local want = "616bb543a1091466fb5b6caae43698e4063f0e05a2e1d298e8552ab0a7dfbec0f41efaae89cb9fdd6b347b80b1813913" ..
    "a1d1dba215d91d0b"
  local sealed = Cipher.seal("xchacha20-poly1305", key, nonce, message, "cookie")
  assert(Codec.hex(sealed) == want)
  assert(Cipher.open("xchacha20-poly1305", key, nonce, sealed, "cookie") == message)
  assert(Cipher.open("xchacha20-poly1305", key, nonce, sealed, "cookies") == nil)
  assert(Cipher.open("xchacha20-poly1305", key, nonce, flipped(sealed, 0), "cookie") == nil)
end
