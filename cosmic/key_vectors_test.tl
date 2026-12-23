--- Proves [`cosmic.key`]'s Ed25519 against the test vectors of RFC 8032
--- section 7.1, its ML-DSA and ML-KEM against NIST's ACVP vectors, its
--- ML-KEM key's PEM against RFC 9935's example, and that a
--- signature, a message or a key changed by a bit, or malformed, is
--- refused with false rather than a raise.

local Codec = require("cosmic.codec")
local Der = require("internal.cosmic.der")
local Hash = require("cosmic.hash")
local Key = require("cosmic.key")
local raw_cipher = require("internal.cosmic.cipher")
local Test = require("cosmic.test")
local raw_sign = require("internal.cosmic.sign")
local KeyFixture = require("internal.build.key_fixture")

--- The operations of each signing algorithm on bytes, through
--- [`cosmic.key`]: the shape the vectors are written in. A secret that
--- [`Key.secret`] refuses raises its Failure; a public key that
--- [`Key.public`] refuses verifies nothing.
local record Sign
end

local function secret_key(alg: Key.Alg, bytes: string): Key.Secret
  return assert(Key.secret(alg, bytes))
end

local verify = KeyFixture.verifies

function Sign.ed25519_public(seed: string): string
  return secret_key("ed25519", seed).public.bytes
end
function Sign.ed25519(seed: string, message: string): string
  return secret_key("ed25519", seed):sign(message)
end
function Sign.ed25519_verify(public: string, message: string, signature: string): boolean
  return verify("ed25519", public, message, signature)
end
function Sign.p256_secret(): string return Key.generate("p256").secret end
function Sign.p256_public(s: string): string return secret_key("p256", s).public.bytes end
function Sign.p256(s: string, message: string): string
  return secret_key("p256", s):sign(message)
end
function Sign.p256_verify(public: string, message: string, signature: string): boolean
  return verify("p256", public, message, signature)
end
function Sign.rsa_secret(bits?: integer): string
  return Key.generate("rsa", { bits = bits }).secret
end
function Sign.rsa_public(s: string): string return secret_key("rsa", s).public.bytes end
function Sign.rsa(s: string, message: string): string return secret_key("rsa", s):sign(message) end
function Sign.rsa_verify(public: string, message: string, signature: string): boolean
  return verify("rsa", public, message, signature)
end
function Sign.rsa_pss(s: string, message: string): string
  return secret_key("rsa", s):sign_pss(message)
end
function Sign.rsa_pss_verify(public: string, message: string, signature: string): boolean
  local key, _ = Key.public("rsa", public)
  return key ~= nil and key:verify_pss(message, signature)
end

local record Vector
  name: string
  seed: string
  public: string
  message: string
  signature: string
end

--- RFC 8032 section 7.1, in hex: TEST 1, 2, 3, 1024 and SHA(abc).
local vectors: {Vector} = {
  {
    name = "TEST 1",
    seed = "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60",
    public = "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a",
    message = "",
    signature = "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e06522490155" ..
      "5fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b",
  },
  {
    name = "TEST 2",
    seed = "4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb",
    public = "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c",
    message = "72",
    signature = "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da" ..
      "085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00",
  },
  {
    name = "TEST 3",
    seed = "c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7",
    public = "fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025",
    message = "af82",
    signature = "6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac" ..
      "18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a",
  },
  {
    name = "TEST 1024",
    seed = "f5e5767cf153319517630f226876b86c8160cc583bc013744c6bf255f5cc0ee5",
    public = "278117fc144c72340f67d0f2316e8386ceffbf2b2428c9c51fef7c597f1d426e",
    message = "08b8b2b733424243760fe426a4b54908632110a66c2f6591eabd3345e3e4eb98" ..
      "fa6e264bf09efe12ee50f8f54e9f77b1e355f6c50544e23fb1433ddf73be84d8" ..
      "79de7c0046dc4996d9e773f4bc9efe5738829adb26c81b37c93a1b270b20329d" ..
      "658675fc6ea534e0810a4432826bf58c941efb65d57a338bbd2e26640f89ffbc" ..
      "1a858efcb8550ee3a5e1998bd177e93a7363c344fe6b199ee5d02e82d522c4fe" ..
      "ba15452f80288a821a579116ec6dad2b3b310da903401aa62100ab5d1a36553e" ..
      "06203b33890cc9b832f79ef80560ccb9a39ce767967ed628c6ad573cb116dbef" ..
      "efd75499da96bd68a8a97b928a8bbc103b6621fcde2beca1231d206be6cd9ec7" ..
      "aff6f6c94fcd7204ed3455c68c83f4a41da4af2b74ef5c53f1d8ac70bdcb7ed1" ..
      "85ce81bd84359d44254d95629e9855a94a7c1958d1f8ada5d0532ed8a5aa3fb2" ..
      "d17ba70eb6248e594e1a2297acbbb39d502f1a8c6eb6f1ce22b3de1a1f40cc24" ..
      "554119a831a9aad6079cad88425de6bde1a9187ebb6092cf67bf2b13fd65f270" ..
      "88d78b7e883c8759d2c4f5c65adb7553878ad575f9fad878e80a0c9ba63bcbcc" ..
      "2732e69485bbc9c90bfbd62481d9089beccf80cfe2df16a2cf65bd92dd597b07" ..
      "07e0917af48bbb75fed413d238f5555a7a569d80c3414a8d0859dc65a46128ba" ..
      "b27af87a71314f318c782b23ebfe808b82b0ce26401d2e22f04d83d1255dc51a" ..
      "ddd3b75a2b1ae0784504df543af8969be3ea7082ff7fc9888c144da2af58429e" ..
      "c96031dbcad3dad9af0dcbaaaf268cb8fcffead94f3c7ca495e056a9b47acdb7" ..
      "51fb73e666c6c655ade8297297d07ad1ba5e43f1bca32301651339e22904cc8c" ..
      "42f58c30c04aafdb038dda0847dd988dcda6f3bfd15c4b4c4525004aa06eeff8" ..
      "ca61783aacec57fb3d1f92b0fe2fd1a85f6724517b65e614ad6808d6f6ee34df" ..
      "f7310fdc82aebfd904b01e1dc54b2927094b2db68d6f903b68401adebf5a7e08" ..
      "d78ff4ef5d63653a65040cf9bfd4aca7984a74d37145986780fc0b16ac451649" ..
      "de6188a7dbdf191f64b5fc5e2ab47b57f7f7276cd419c17a3ca8e1b939ae49e4" ..
      "88acba6b965610b5480109c8b17b80e1b7b750dfc7598d5d5011fd2dcc5600a3" ..
      "2ef5b52a1ecc820e308aa342721aac0943bf6686b64b2579376504ccc493d97e" ..
      "6aed3fb0f9cd71a43dd497f01f17c0e2cb3797aa2a2f256656168e6c496afc5f" ..
      "b93246f6b1116398a346f1a641f3b041e989f7914f90cc2c7fff357876e506b5" ..
      "0d334ba77c225bc307ba537152f3f1610e4eafe595f6d9d90d11faa933a15ef1" ..
      "369546868a7f3a45a96768d40fd9d03412c091c6315cf4fde7cb68606937380d" ..
      "b2eaaa707b4c4185c32eddcdd306705e4dc1ffc872eeee475a64dfac86aba41c" ..
      "0618983f8741c5ef68d3a101e8a3b8cac60c905c15fc910840b94c00a0b9d0",
    signature = "0aab4c900501b3e24d7cdf4663326a3a87df5e4843b2cbdb67cbf6e460fec350" ..
      "aa5371b1508f9f4528ecea23c436d94b5e8fcd4f681e30a6ac00a9704a188a03",
  },
  {
    name = "TEST SHA(abc)",
    seed = "833fe62409237b9d62ec77587520911e9a759cec1d19755b7da901b96dca3d42",
    public = "ec172b93ad5e563bf4932c70e1245034c35467ef2efd4d64ebf819683467e2bf",
    message = "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a" ..
      "2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f",
    signature = "dc2a4459e7369633a52b1bf277839a00201009a3efbf3ecb69bea2186c26b589" ..
      "09351fc9ac90b3ecfdfbc7c66431e0303dca179c138ac17ad9bef1177331a704",
  },
}

local function bytes(hex: string): string
  return (assert(Codec.unhex(hex)))
end

--- `data` with bit `bit` (0 the lowest) of its byte at `at` (1-based) flipped.
local function flipped(data: string, at: integer, bit: integer): string
  local byte = assert(data:byte(at), "at is within data")
  return data:sub(1, at - 1) .. string.char(byte ~ (1 << bit)) .. data:sub(at + 1)
end

--- TEST 2's key, message and signature, as bytes.
local function test_2(): string, string, string
  local v = assert(vectors[2])
  return bytes(v.public), bytes(v.message), bytes(v.signature)
end

--- The neutral point's encoding, a y of 1, and a scalar of 0.
local neutral <const> = "\1" .. string.rep("\0", 31)
local zero <const> = string.rep("\0", 32)

local function test_public_keys_match_rfc_8032()
  for _, v in ipairs(vectors) do
    local public = Sign.ed25519_public(bytes(v.seed))
    assert(Codec.hex(public) == v.public, v.name .. ": " .. Codec.hex(public))
  end
end

local function test_signatures_match_rfc_8032()
  for _, v in ipairs(vectors) do
    local signature = Sign.ed25519(bytes(v.seed), bytes(v.message))
    assert(Codec.hex(signature) == v.signature, v.name .. ": " .. Codec.hex(signature))
  end
end

local function test_the_vectors_of_rfc_8032_verify()
  for _, v in ipairs(vectors) do
    assert(Sign.ed25519_verify(bytes(v.public), bytes(v.message), bytes(v.signature)), v.name)
  end
end

local function test_a_signature_verifies_only_under_its_own_key_and_message()
  local seed, other = string.rep("s", 32), string.rep("t", 32)
  local signature = Sign.ed25519(seed, "message")
  assert(#signature == 64 and #Sign.ed25519_public(seed) == 32)
  assert(Sign.ed25519_verify(Sign.ed25519_public(seed), "message", signature))
  assert(not Sign.ed25519_verify(Sign.ed25519_public(other), "message", signature))
  assert(not Sign.ed25519_verify(Sign.ed25519_public(seed), "massage", signature))
  assert(not Sign.ed25519_verify(Sign.ed25519_public(seed), "", signature))
  assert(signature == Sign.ed25519(seed, "message"), "signing is deterministic")
end

local function test_a_message_holding_zero_bytes_is_signed_whole()
  local seed = string.rep("s", 32)
  local public = Sign.ed25519_public(seed)
  local signature = Sign.ed25519(seed, "a\0b")
  assert(Sign.ed25519_verify(public, "a\0b", signature))
  assert(not Sign.ed25519_verify(public, "a", signature))
  assert(not Sign.ed25519_verify(public, "a\0c", signature))
end

local function test_a_flipped_bit_of_the_message_is_refused()
  for _, v in ipairs(vectors) do
    local public, message, signature = bytes(v.public), bytes(v.message), bytes(v.signature)
    -- TEST 1's message is empty and has no bit to flip.
    local ends: {integer} = if #message == 0 then {} else { 1, #message } end
    for _, at in ipairs(ends) do
      for _, bit in ipairs({ 0, 7 }) do
        assert(not Sign.ed25519_verify(public, flipped(message, at, bit), signature),
          v.name .. ": byte " .. tostring(at) .. ", bit " .. tostring(bit))
      end
    end
  end
end

local function test_a_flipped_bit_of_either_half_of_the_signature_is_refused()
  local public, message, signature = test_2()
  for at = 1, 64 do
    for bit = 0, 7 do
      assert(not Sign.ed25519_verify(public, message, flipped(signature, at, bit)),
        (if at <= 32 then "R" else "S" end) .. ": byte " .. tostring(at) .. ", bit " .. tostring(bit))
    end
  end
end

local function test_a_flipped_bit_of_the_key_is_refused()
  local public, message, signature = test_2()
  for at = 1, 32 do
    for bit = 0, 7 do
      assert(not Sign.ed25519_verify(flipped(public, at, bit), message, signature),
        "byte " .. tostring(at) .. ", bit " .. tostring(bit))
    end
  end
end

local function test_a_key_or_signature_of_the_wrong_length_answers_false()
  local public, message, signature = test_2()
  for _, key in ipairs({ "", public:sub(1, 31), public .. "\0", public .. public, signature }) do
    assert(not Sign.ed25519_verify(key, message, signature), "a key of " .. tostring(#key) .. " bytes")
  end
  for _, sig in ipairs({ "", signature:sub(1, 63), signature .. "\0", signature:sub(1, 32), public }) do
    assert(not Sign.ed25519_verify(public, message, sig), "a signature of " .. tostring(#sig) .. " bytes")
  end
  assert(not Sign.ed25519_verify("", "", ""))
end

-- Adding the group order L to S leaves S·B where it was, so a check that
-- did not hold S below L would take this second signature of the message.
local function test_an_s_of_the_group_order_or_more_is_refused()
  local public, message, signature = test_2()
  local r = signature:sub(1, 32)
  local s_plus_l = bytes("f52db7415978abc61b2c2eb6aeebfca0387b2eaeb4302aeeb00d291612bb0c10")
  local l = bytes("edd3f55c1a631258d69cf7a2def9de1400000000000000000000000000000010")
  assert(Sign.ed25519_verify(public, message, signature))
  assert(not Sign.ed25519_verify(public, message, r .. s_plus_l), "S + L")
  assert(not Sign.ed25519_verify(public, message, r .. l), "L")
  assert(not Sign.ed25519_verify(public, message, r .. string.rep("\xff", 32)), "2^256 - 1")
  -- Under the neutral key S·B alone decides, and L·B is the neutral point.
  assert(not Sign.ed25519_verify(neutral, message, neutral .. l), "L under the neutral key")
end

-- No x satisfies the curve's equation at a y of 2.
local function test_a_key_or_an_r_that_is_no_point_is_refused()
  local public, message, signature = test_2()
  local no_point = "\2" .. string.rep("\0", 31)
  assert(not Sign.ed25519_verify(no_point, message, signature), "the key")
  assert(not Sign.ed25519_verify(public, message, no_point .. signature:sub(33)), "R")
  assert(not Sign.ed25519_verify(no_point, message, neutral .. zero), "the key, under a signature the neutral key takes")
end

-- A key of small order, in any of its encodings (the sign bit set or not,
-- y reduced or not), is refused: under one, the signature whose R is the
-- neutral point and whose S is 0 would verify for every message.
local function test_a_key_of_small_order_is_refused_in_every_encoding()
  local trivial = neutral .. zero
  for _, hex in ipairs({
      "0000000000000000000000000000000000000000000000000000000000000000",
      "0100000000000000000000000000000000000000000000000000000000000000",
      "26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc05",
      "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac037a",
      "ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f",
      "edffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f",
      "eeffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f" }) do
    local key = bytes(hex)
    local signed = key:sub(1, 31) .. string.char(assert(key:byte(32)) | 0x80)
    for _, message in ipairs({ "", "any message" }) do
      assert(not Sign.ed25519_verify(key, message, trivial), hex)
      assert(not Sign.ed25519_verify(signed, message, trivial), hex .. " with the sign bit")
    end
  end
  -- A key of large order beside them still verifies its own signatures.
  local public, message, signature = test_2()
  assert(Sign.ed25519_verify(public, message, signature))
end

-- Signatures of "r" under TEST 2's key made by hand with its secret, r of
-- 12345 or 0 and R changed before h was computed from it, so that the
-- equation times 8 holds for each. The key takes the first alone.
local function test_an_r_that_is_not_the_encoding_the_equation_gives_is_refused()
  local public = test_2()
  for _, case in ipairs({
      { "as RFC 8032 signs", "ef4f62f8479733ad879cfaced3c89a9c39dd4fc795ef2efa1c3eafe4d729a081" ..
            "ccc4587f4b5ced5fb7589503952a8e6682497a344cefcc507eeb915d8a330608" },
      { "R plus a point of order 8", "40a4cf5c611d737a2f1c6fcca84d9cabfed80987f186a5a6c57e629bff1af27f" ..
            "7784ef7924270a5712654008888ab76e2ffcbae4baf503f7b0382ab462581d08" },
      { "R neutral, its y p + 1", "eeffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f" ..
            "0a0403c78756704394a791302d07acbdf846e02e6371010b73f9c021313bde01" },
      { "R neutral, its sign bit set", "0100000000000000000000000000000000000000000000000000000000000080" ..
            "bd498620dc071c7bd37de37a8b3208e5475dd11db9151270fb200f690ae0d009" } }) do
    local name, signature = assert(case[1]), assert(case[2])
    assert(Sign.ed25519_verify(public, "r", bytes(signature)) == (name == "as RFC 8032 signs"), name)
  end
  -- So with a key of large order plus a point of order 8.
  assert(not Sign.ed25519_verify(bytes("0169d3c02f3edd121cafbe1dfd45c4cf4aac216a79e36e6326419f2a654d2d46"), "r",
    bytes("c9a3f86aae465f0e56513864510f3997561fa2c9e85ea21dc2292309f3cd6022" ..
        "59dbf8458f940d078a3574141af49a6b698c9c57a689d786d357cf1bed582f06")), "a key with a part of order 8")
end

local function test_one_key_signs_the_same_way_each_time()
  local ed = secret_key("ed25519", string.rep("s", 32))
  local rsa = Key.generate("rsa")
  for i = 1, 40 do -- past the 32 uses AWS-LC makes of one RSA blinding
    local message = ("message %d"):format(i)
    assert(ed:sign(message) == Sign.ed25519(ed.secret, message))
    local signature = rsa:sign(message)
    assert(signature == Sign.rsa(rsa.secret, message))
    assert(rsa.public:verify(message, signature) and rsa.public:verify_pss(message, rsa:sign_pss(message)))
  end
end

--- Signs with its key when it is collected itself.
local class Late
  mut key?: Key.Secret
  said: mut {string}
  function __gc(self)
    local key = self.key
    if key == nil then return end
    local ok, why = pcall(key.sign, key, "message")
    local said = if ok then "signed" else tostring(why) end
    self.said[#self.said + 1] = said
  end
end

-- Lua finalizes the newest first, so a key made after what holds it is
-- wiped before the holder's own finalizer runs.
local function test_a_key_that_was_collected_signs_nothing()
  local algs: {Key.Alg} = { "ed25519", "p256", "rsa", "ml-dsa-44" }
  for _, alg in ipairs(algs) do
    local said: mut {string} = {}
    local function hold()
      local late: Late = { key = nil, said = said }
      late.key = Key.generate(alg)
    end
    hold()
    collectgarbage("collect")
    collectgarbage("collect")
    assert(#said == 1 and assert(said[1]):find("the key was collected", 1, true) ~= nil, alg .. ": " .. tostring(said[1]))
  end
end

--- A signing key, and every function that takes one of its algorithm: those that sign a message with it, and those
--- that read of it.
local record Signing
  key: raw_sign.SigningKey
  signs: {function(raw_sign.SigningKey, string): string}
  reads: {function(raw_sign.SigningKey): string}
end

local function signing_keys(): {Signing}
  local seed = string.rep("s", 32)
  return {
    { key = raw_sign.ed25519_key(seed), signs = { raw_sign.ed25519 }, reads = { raw_sign.ed25519_public } },
    { key = raw_sign.p256_key(seed), signs = { raw_sign.p256 }, reads = { raw_sign.p256_public } },
    { key = raw_sign.rsa_key(Sign.rsa_secret()), signs = { raw_sign.rsa, raw_sign.rsa_pss },
      reads = { raw_sign.rsa_public } },
    { key = raw_sign.mldsa_key(44, seed), signs = { raw_sign.mldsa },
      reads = { raw_sign.mldsa_public, raw_sign.mldsa_expanded } },
  }
end

--- Each function of `signing` raises `says` when it is given `key`.
local function all_raise(signing: Signing, key: raw_sign.SigningKey, says: string)
  for _, sign in ipairs(signing.signs) do
    Test.raises(function() local _ = sign(key, "message") end, says)
  end
  for _, read in ipairs(signing.reads) do
    Test.raises(function() local _ = read(key) end, says)
  end
end

-- By hand, so that each function meets one whatever order Lua finalizes in.
local function test_every_function_refuses_a_collected_signing_key()
  for _, signing in ipairs(signing_keys()) do
    local gc = assert(getmetatable(signing.key)).__gc
    gc(signing.key)
    gc(signing.key)
    all_raise(signing, signing.key, "the key was collected")
  end
end

local function test_a_signing_key_of_another_algorithm_raises()
  local all = signing_keys()
  for i, signing in ipairs(all) do
    for j, other in ipairs(all) do
      if i ~= j then all_raise(signing, other.key, "a key of another algorithm") end
    end
  end
end

local function test_a_seed_of_the_wrong_length_raises()
  for _, seed in ipairs({ "", string.rep("s", 31), string.rep("s", 33), string.rep("s", 64) }) do
    local derived, why = pcall(Sign.ed25519_public, seed)
    assert(not derived and tostring(why):find("key: an Ed25519 seed is 32 bytes", 1, true) ~= nil, tostring(why))
    local signed, trouble = pcall(Sign.ed25519, seed, "message")
    assert(not signed and tostring(trouble):find("key: an Ed25519 seed is 32 bytes", 1, true) ~= nil,
      tostring(trouble))
  end
end

--- RFC 6979 section A.2.5: the P-256 key, in hex.
local p256_secret <const> = "c9afa9d845ba75166b5c215767b1d6934e50c3db36e89b127b8a622b120f6721"
local p256_public <const> = "04" ..
  "60fed4ba255a9d31c961eb74c6356d68c049b8923b61fa6ce669622e60f29fb6" ..
  "7903fe1008b8bc99a41ae9e95628bc64f2f1b20c2d7e9f5177a3c294d4462299"

--- RFC 6979 section A.2.5: deterministic signatures under SHA-256, R then
--- S. cosmic signs with random nonces, so these check verifying only.
local record P256Vector
  message: string
  signature: string
end

local p256_vectors <const>: {P256Vector} = {
  {
    message = "sample",
    signature = "efd48b2aacb6a8fd1140dd9cd45e81d69d2c877b56aaf991c34d0ea84eaf3716" ..
      "f7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acda8",
  },
  {
    message = "test",
    signature = "f1abb023518351cd71d881567b1ea663ed3efcf6c5132b354f28d3b0b7d38367" ..
      "019f4113742a2b14bd25926b49c649155f267e60d3814b4c0cc84250e46f0083",
  },
}

--- P-256's group order n, in hex.
local p256_order <const> = "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551"

local function test_the_p256_public_point_matches_rfc_6979()
  assert(Codec.hex(Sign.p256_public(bytes(p256_secret))) == p256_public)
end

local function test_the_rfc_6979_p256_signatures_verify()
  for _, v in ipairs(p256_vectors) do
    assert(Sign.p256_verify(bytes(p256_public), v.message, bytes(v.signature)), v.message)
  end
end

local function test_p256_signing_draws_a_new_nonce_each_time()
  for _, v in ipairs(p256_vectors) do
    local first = Sign.p256(bytes(p256_secret), v.message)
    local second = Sign.p256(bytes(p256_secret), v.message)
    assert(first ~= second, v.message .. ": two signatures are the same")
    assert(Codec.hex(first) ~= v.signature, v.message .. ": the RFC 6979 signature")
    assert(Sign.p256_verify(bytes(p256_public), v.message, first), v.message)
    assert(Sign.p256_verify(bytes(p256_public), v.message, second), v.message)
  end
end

local function test_a_new_p256_secret_signs_and_verifies()
  local secret = Sign.p256_secret()
  assert(#secret == 32 and secret ~= Sign.p256_secret())
  local public = Sign.p256_public(secret)
  assert(#public == 65 and public:byte(1) == 4)
  local signature = Sign.p256(secret, "a\0b")
  assert(#signature == 64)
  assert(Sign.p256_verify(public, "a\0b", signature))
  assert(not Sign.p256_verify(public, "a", signature))
  assert(not Sign.p256_verify(Sign.p256_public(Sign.p256_secret()), "a\0b", signature))
end

local function test_a_flipped_bit_of_a_p256_signature_key_or_message_is_refused()
  local public, signature = bytes(p256_public), bytes(assert(p256_vectors[1]).signature)
  for at = 1, 64 do
    assert(not Sign.p256_verify(public, "sample", flipped(signature, at, at % 8)), "signature byte " .. tostring(at))
  end
  for at = 2, 65 do
    assert(not Sign.p256_verify(flipped(public, at, at % 8), "sample", signature), "key byte " .. tostring(at))
  end
  assert(not Sign.p256_verify(public, "samplf", signature))
end

local function test_a_p256_key_or_signature_of_the_wrong_shape_answers_false()
  local public, signature = bytes(p256_public), bytes(assert(p256_vectors[1]).signature)
  local keys = {
    "", public:sub(1, 64), public .. "\0", public:sub(2), "\2" .. public:sub(2, 33),
    -- 65 bytes that are no uncompressed point: another prefix, or the zero point.
    "\0" .. public:sub(2), "\2" .. public:sub(2), "\5" .. public:sub(2), "\4" .. string.rep("\0", 64),
  }
  for i, key in ipairs(keys) do
    assert(not Sign.p256_verify(key, "sample", signature), "key " .. tostring(i))
  end
  for _, sig in ipairs({ "", signature:sub(1, 63), signature .. "\0" }) do
    assert(not Sign.p256_verify(public, "sample", sig), "a signature of " .. tostring(#sig) .. " bytes")
  end
  -- R or S of 0, and of the group order: no valid signature has either.
  local r, s = signature:sub(1, 32), signature:sub(33)
  for _, sig in ipairs({ zero .. s, r .. zero, bytes(p256_order) .. s, r .. bytes(p256_order) }) do
    assert(not Sign.p256_verify(public, "sample", sig))
  end
end

local function test_a_p256_secret_of_the_wrong_length_or_out_of_range_raises()
  for _, secret in ipairs({ "", string.rep("s", 31), string.rep("s", 33) }) do
    local derived, why = pcall(Sign.p256_public, secret)
    assert(not derived and tostring(why):find("key: a P-256 secret is 32 bytes", 1, true) ~= nil, tostring(why))
    local signed, trouble = pcall(Sign.p256, secret, "message")
    assert(not signed and tostring(trouble):find("key: a P-256 secret is 32 bytes", 1, true) ~= nil,
      tostring(trouble))
  end
  for _, secret in ipairs({ zero, bytes(p256_order), string.rep("\xff", 32) }) do
    local derived, why = pcall(Sign.p256_public, secret)
    assert(not derived and tostring(why):find("key: not a P-256 secret", 1, true) ~= nil, tostring(why))
    local signed, trouble = pcall(Sign.p256, secret, "message")
    assert(not signed and tostring(trouble):find("key: not a P-256 secret", 1, true) ~= nil, tostring(trouble))
  end
  -- n - 1, the largest secret there is, is taken.
  local largest = bytes(p256_order:sub(1, 62) .. "50")
  assert(Sign.p256_verify(Sign.p256_public(largest), "m", Sign.p256(largest, "m")))
end

--- A 2048-bit RSA key (e = 65537) as a DER RSAPrivateKey, in hex, and
--- what OpenSSL (through Python's cryptography) makes of it: its DER
--- RSAPublicKey and the PKCS #1 v1.5 SHA-256 signature of "sample".
local rsa_secret <const> =
  "308204a40201000282010100ace8cd693715afe1442b16ad8a62cf0d67b110d401c69afebc598483342d54f72d074d54" ..
  "9e1ff8773998bf74c26d23f3dc5d618dcc3ace56b01a6a898d7209e7ce029343a3dcce8733ad23a937d084c76a5b9382" ..
  "da785b67e71a4bc6b3871280db672a17f16bdf1beadffcee65454093f23bd114a93850527a89829bf9f6a1dfd6ad3c19" ..
  "9f7c678650d856d37e48854e001d10431e17302991865907f369b0c51ec0ee52ddb3cb620a960fdc89b4f9c2cb8383f9" ..
  "7e2dda1d015a36bcc8cbab2baf7e51ce941a7c0e2bbaa43b66cecccc51c08feb1ca083dbc57162ab4a6757cea0c2aa09" ..
  "4fe11fcd803d7823a1350e296db9755e16332594597ec59cce69adb902030100010282010054b7a39cff7e42b44e6006" ..
  "3674ed40a142c2c089ff6cbd983dd466569a83f3733fbeaa26e16aaca44db607683fb295c0efa15920ce85a97f53bd3d" ..
  "a1b389c24caee5181e35f503c3be90003ef2b7d9b692e7d7786f6e34eacd9256ba3e4fd9c304bca125260642443d6a0d" ..
  "55088d4bbcb11c99ae53d2e197e7ade42e63e4711e988e887ed7a8938f5d5a803a010f056035461800061e244c313d8b" ..
  "0258ddaeedb11af169e877e20a9ad31a59eb171ff70feaf11cd1199c93d39f43f003b9c5f25d54f29e7f735babce9f6a" ..
  "2fe0e3a42ec861e4847e4ab124757135a161187dca46a05c3296f8f90810c750c2b2f8e0b0abb74c5741e7494414c69e" ..
  "3d7e766ed902818100f321034ff1a4ac1450b5c9e724640d258c77cc19eb86c3f675c16a087e710ddea8a3189b41265e" ..
  "76afcd91e62157058c0ff4c7accd758bc6774c3a531d850699ffbf3acb445df5407ce89f39140705f0a593b4859a4e49" ..
  "439c609a7a70147781c5cb618a829951d5da68e0d616ee3d308293159724c2a67993fee523b5961cb702818100b61024" ..
  "d869445f7d68f5af1f246b899fc7c51d555d602b50e5d42cd9a2cc26a0e0569c8c04b12fbbd8d50c2750e73fe35f444b" ..
  "91aae16e64711fa40cdee87d371b8eae41e966bf9b5b8767d3b9129543e2c423463bee007f33978ee10eac3dec9b5b03" ..
  "8659bec1712efadcf7a12d62ec186b2530a863e3f68304b95bccd0f90f02818100aac4f55ea18bd8922c5e838226bd5f" ..
  "be8ffb55109fadf8d693bf568ac0c507c8ed0a21ae6b04583565262ee44566aa2ec6c657b9b85667e6eec44bf33538ca" ..
  "7a40784103a4f199e1c1da627be4e549f6cd5601e6158c0749c5fcd4844b5514dbc1e22890f14a5f80a5f824743b86fa" ..
  "d3a7e347b6f1cb06c33e803ad1ea2995e1028181008bf8736b51daf81301abc8fc075309d6a68e5bd3f25aea5262afb1" ..
  "df8c72a9cc0b4d6b4396a3e68fe3cf3f6dc69c5318ea782625129c07f3fea895c63365c846a2d01a16a06b9729c8bf9c" ..
  "4a41421131c4d8884a09ef1bc0af9878877c715d9657862c7a90eabfebd57396886708eec196b061423c63b7b220de73" ..
  "e728db0c6f028180511ed3a9fd1bd05d9e8a9c5b113a946d7250b1fe3878c589fa4fe2f9b8cbb8a29db3a5e0c4a8704e" ..
  "a703b366a21d0b28c26207c514767098d0278701e07f07f43e4ccc51ddcafcb1b8efb6924834d1df492be8270b6dbe21" ..
  "1947f3537ecaa525209be6bcb7f283786a571e743c1b1d3f264c3d2a18bbc587268d92ac056f545d"
local rsa_public <const> =
  "3082010a0282010100ace8cd693715afe1442b16ad8a62cf0d67b110d401c69afebc598483342d54f72d074d549e1ff8" ..
  "773998bf74c26d23f3dc5d618dcc3ace56b01a6a898d7209e7ce029343a3dcce8733ad23a937d084c76a5b9382da785b" ..
  "67e71a4bc6b3871280db672a17f16bdf1beadffcee65454093f23bd114a93850527a89829bf9f6a1dfd6ad3c199f7c67" ..
  "8650d856d37e48854e001d10431e17302991865907f369b0c51ec0ee52ddb3cb620a960fdc89b4f9c2cb8383f97e2dda" ..
  "1d015a36bcc8cbab2baf7e51ce941a7c0e2bbaa43b66cecccc51c08feb1ca083dbc57162ab4a6757cea0c2aa094fe11f" ..
  "cd803d7823a1350e296db9755e16332594597ec59cce69adb90203010001"
local rsa_signature <const> =
  "5a54995199d9f524fabe7f4ea2a6d3f22373db421966ea0f4c64b9ef7f4ef5f351314bc8003acc942bee824b6dbae97d" ..
  "6ad87f19b132c790e1a3fed1bc7505291683b51184b1e2b0a8d03a38526bd7163dca35b0d0d1c273314a81c19935b44c" ..
  "da9adbf59518398df04cc0e274fec4cedf169ceb1fa9cc7547b8cd3c410566660c610b7ecd0d0b4a6847f8bda684e628" ..
  "b0e0af796ec6d6145339e97715d046db1c632cab1747afee009a5a5ec63ccedbe6a420c51ec691e2b0d74807fe78d295" ..
  "6bde873fd07a354b848b95cf95c718441a9dbd9fc9eceed25a83ff92b0533ab32a9260953c61f89747ce4cb1cc0c5dd0" ..
  "736c933d55f560ab80b174060735a6bf"
--- A 1024-bit RSA key, too short to take, with its public key and its
--- signature of "sample", as OpenSSL makes them.
local rsa_1024_secret <const> =
  "3082025c02010002818100e578b0d2bdbf99c1cb0440e3838e8ea8c035a36fe2002eb4fdbaca31487be3de64f87816d6" ..
  "eb07dc3adf0ca09538354ddd5b9737708650fa4bc59d580d5044287bbfa5f71bccb0a8d8a4566a430b3ed356eece5d6b" ..
  "8dc912b0755e9ac304304b79b9beba541697c6c5f4e1e4740c9079786d73304504514d40183c97589e4b9f0203010001" ..
  "0281803993baea65e9f96e82be2279f3bc85571a435b2aeb8e182a19b010a3a50850f8b06517dcc3385dd4888106ee14" ..
  "02f27d0319c42b88f46ac522d606d0dd2652b34c03763fe771653959fef00acb1e8dfdc1e24c89fe52242a5e8a4fbdf1" ..
  "525a28919d78195e41e2de4f76a3a6e34b8100e3366c0b0d57a6ed0996dc2a60f1ac61024100fb64fd9ed6e50a60a0cf" ..
  "c8c1bddb34c7996bec64d902c0cc49f9f1f4492df33514b8ac729404700966074c33044bcec018f36c346e1c0660fa4a" ..
  "676a49cd3eb5024100e9ace2348f9c6a259b660d1a1e0b580167b31b11df62745f04947c070b0cebe6d282424f5f7fac" ..
  "901113b57d84a39bdb4ecc6cb6924dcab1baa0b87308c6818302404245ec6a7c62632af819eee5cc644674bc286c6865" ..
  "a1492c51f0376ddc00e615bf41b40c7ca2f2da377083110bf7e428562b8e02006918f165ea497b06bbb9e502410082ad" ..
  "660b12ccdc278fd1f03dccd37731c1f64d8b1f2b85fca5290c7b3bd8cc0bd76974ffc25e39f88f344068a34683a08f5e" ..
  "8ee542c8323456340f327593dd5502405465e24444323c9d4b8ae8f5c4d6610b71291d48c0cfb3f0292998c7656c819e" ..
  "0891ce7a4bdadef348a7129f83200c34eccd39a2a6e485699f722acb748dcee6"
local rsa_1024_public <const> =
  "30818902818100e578b0d2bdbf99c1cb0440e3838e8ea8c035a36fe2002eb4fdbaca31487be3de64f87816d6eb07dc3a" ..
  "df0ca09538354ddd5b9737708650fa4bc59d580d5044287bbfa5f71bccb0a8d8a4566a430b3ed356eece5d6b8dc912b0" ..
  "755e9ac304304b79b9beba541697c6c5f4e1e4740c9079786d73304504514d40183c97589e4b9f0203010001"
local rsa_1024_signature <const> =
  "95eaec596b4ae17ce9a54981a03ae6ef926038f857e11897a61f4658dbc76e21dc9a0f159a6c7932adf110c36ac50c53" ..
  "7def9f35b49232579f27f5d7c26acfc7b288130794c8b4d0bafc54f4eb370f18d26526e2136e3d7eb06f39d290dd889a" ..
  "6887da2708215ccebe6f1867fe67a047c7fc05391a0c5f06400deec8c16fc7bd"

--- A 4096-bit RSA key, the most there is, with its public key and its
--- signature of "sample", as OpenSSL makes them.
local rsa_4096_secret <const> =
  "308209280201000282020100e93cfc1a3fda2e4e9b8f34445028b184b314ba4889676693a07951585f0cc1fcaa6887e9" ..
  "cba30918b9c65cde29b35ca50ea4876bf86818cb5f1faf46fbf1bb203247190428578de86f8d8276188888302f418e61" ..
  "c7e7319e5d2efaea0ed7d7ac6f30b0c9c5efa384fd6443a04a0519c6b069997cc39df9692f7015e9654e62d62bd3d108" ..
  "f7253d20d42462842580c689f43fd85c832a61ce90c884baa7c94a48c598c20ff2837122a8ff36dc8eb71cba93e92f1b" ..
  "3c3a5399f911537806371a1118d7337cb1c2f84947e8b1b4ff68870c42411747aa50fe1387d1cbfddf36fc026c9d407c" ..
  "180e8c68b486e11283e0177a1d143e5687f751664e82c82ef08edfe9d05c4dcae154d436e8a7cffdd255db3adc403d3a" ..
  "09539f7649e66350455f05d6d2a671cac50eaaadb79977c1dddceab7197a6804090ac7d5756fde9ef06a1b6887009870" ..
  "2f8aa878b25fe89cf1728473ffdfa9605c81e58ae2f7a68e3a918549cae1da8a0ddf3cda2bc846225b8208ccf2785489" ..
  "31e7ba1a77a56c07f4c2103fdb2d6de1cffb10a8b9035bac807fcb931a58e41f6fab2905fac7a68aa177e14a876e5c38" ..
  "6d9cabd268aee55046a989f265d0f320939bf97bf580edffcbce910f1c38f09d4b2d6edda7e8d8e780b1be2f5ca5e1db" ..
  "06407cb639ea0da461441438a1d0bd11a44268a202550ea9a3099b1e148bbea985b50dfe3fe411f23a939e9b02030100" ..
  "010282020032b7b32e5612309da1500b928b47be0a5812bacb492db5ed8628bb5a9718a41a384810bdf32d19ae49bf6b" ..
  "b457a70c0f4c56d4a7d2d57806c9418f90c4fa74b1749d674033318ec72b72bf1ac50cf3685eee4772d5d05d46cd8688" ..
  "c35ac4eebe2d538e2de21fd113fb31d14ecaa9bf4828565e2cf630a4ea8d89370a909ff1f81681b1e3dc3239cfa8b1dc" ..
  "c6558d621edf80fea0675950f9651c65585d61f5084c0782b38b0db00d546862daa522065a400da5d3ab4e179dd4be42" ..
  "c347beb5a9601873b6bac4e5ceb197550541c0ce1509573423be526c5d7cdc4f1a7e6e6b706f83e660d5ae5c33ec85a3" ..
  "edadc58df55cdb690ed1f422bc377852e57a23e7667b44eb8bd6834296c3d4d2b900e3fe1f0b1caa8f71f797a6359345" ..
  "2a59cdf9f22b2f419c67ee5157cbc8660c3762092064fb0e0389e0c3e941f0433f48b84b9f7fbd5fd636ea2d17a1e1d7" ..
  "987f9d7d5bc8368ca1184f03b28388ad8356fec80e634e7c0282e66c37e49aa5f45ab4485ef53f2feb12ad49ecc295fd" ..
  "eb150d5f88eeadc334a09f20e011c95a91fee71cd497fe2cd51fb15ae9683ef5f705fb97c54dc4c313f41d2ebb7af53b" ..
  "a29b93834fc92a82230254787a0cd9ff24cec5db3203df414c41e20e71421ee7bf81463082d248a0529ebd375c17e70d" ..
  "3f1f6d4fe7a1463f8aca8c2f2fd75df2c01ea7e087d34a5599ec5e225655572f64c80b5ec10282010100f6a95a1ab49f" ..
  "b589088bbf9cea70773e1a96f4c860286fe80cce7267edec74c823d75da67d0063fcd7944e736fbc20c54eec46bae86d" ..
  "fd66c1397fe18cff4a7f485e44b6c705a9a56752a11fa7bda511a07a604818b50fb319de2644ee316ebafd0bdfe733fc" ..
  "59ad19e3e90b50b71c64d5de3b2fcb5909c99bb9ab8441f8b5dd5137d1335eaa1b2de57ad6843567ffc894e43b89fe35" ..
  "fb664018039e9defee985f871b974484040eb2b93ce7ad6ee057d2586ffe4fd8f5312574f18e1be8d7175b952a9c8c52" ..
  "179204b2cb08d3294f11dbd49428ff59d6c462f15b31a5774a89e0a91653ad515c5eda829ef2b831c636f5af32c4c583" ..
  "e2cc722bbfe93edcb4a10282010100f21188aa4377371bfc2d1e974553385a5c632d3eb9716e3765f85d983035833d9e" ..
  "991a01025369ceccde0eba21ebf7704eab76fac59a67c6911eba00d7aae77a26a30d9e97cf8ff9a0c8aae04cbe1b3bf9" ..
  "5b2cc12903ada17a2e8dbda3c8c783c491a3befbdb5294b92d8501548a3c2935bb016624e4cbb10b953ae1aab1d89790" ..
  "52f4081a326969e484f0604ba5db7f218bc7e8313aa44bccdbd2bdcfeda9a3bd4518eac110fcd414cb7c8b5188b772cb" ..
  "c378184957013aa3b631195c7f8823908bd3293b7ba48d2d424595f150b6f3a23437eb46a82b3abb44d7a13ab92a61cb" ..
  "85a88e4065393e2b6fbdf1ebaffc2409dbf0094a147c6f8cea719da47f8dbb02820100792ff5741f804449c2681ec972" ..
  "a9b4fc4f4611980d1e70f4daade7a9c64ca187df8c2597f1dc6a43c48b3a0c1f3e97ff38ea7f49bf7ea2bc847cc2a6c7" ..
  "867a4c94fab3d9f56883d41f328ab529cdd43717d8684ba3cff999ae40e61e81c4c9b9972fe95f07bc9936a1fcc6f7e7" ..
  "3d3ff70ed8b3cda4a3e75a256790ac575961c90de955a05e8746f942c11a7a345f175dae41803b2929ce8d8b3a013542" ..
  "35aacd344a063548d56fc4e4ec7bcefbf7f8c34d366437d77529ea6e93c9465fd2033397ac6f16211f083396995d85c5" ..
  "718b46a3f20aa525e836cba02d22f7fe6ae0b5632ad02c66800dd910949291800bfc6dee4198b8f2adfc952416f8a019" ..
  "6188610282010100e9df52e0dd69d2ceb0e78ec4abefe964341a85de32208b51eeacf5105293810709b1f5d3bfc1835a" ..
  "8fc88306063c0ac670db6c8a805bdba39715ceb37daadb15c33a89b00e10359402699dde3387009d031fb9afadc6a5fc" ..
  "7b257b401b7ba277867507753fb3f8a743f9dca51a5eac1d4c922e99d74f4e14f191ee5f95215a97a492e0beeb408564" ..
  "0faaf8eab06bc013a5ff7cd6b2a96b8ee890019dedc43abfbddf82615cc2e2e2ac6ca5199d5eaf8eb39b58ee6dfd276c" ..
  "d63af259046b1ac6f1a28613322b152268f5bc714fc2a1dfe578fa05d0302e04026652c6ad0bb50ce32b715c6e8eddad" ..
  "591e0eb02afbce69ab34d946c051e69f87d00291421b127d0282010006323d0cd4293b8c47568cc4ed5f47b46581e138" ..
  "430e459ef533c0e2f60e89b0d13ae8386f5cc70f059752ce91f6639a42daf10d2a8c1efd32c7b24c70323dea0ba68411" ..
  "aed7ab887023823d191e383daa6ce9716318ac39d8691b9e4dec8aa77d903db7ee03944fba06080ed493d9337a395b03" ..
  "ec219050abaa2880f98246b06e96407be7bff38e032f508cf1bfcc0b73afbe409cc5f1b9aa6b3383655df055edab5e53" ..
  "0bce5762c1e69e4f96414b1acbeb65a3db6e17c04da6f8ee1463039a6c06df433b4fb9901b3a3f188c17ce333c415622" ..
  "31fe53519de12f55a397bbb0ee9768bf470ac0d579477094415a178220797a4ccb98bfe87fc2ea4127d391d2"
local rsa_4096_public <const> =
  "3082020a0282020100e93cfc1a3fda2e4e9b8f34445028b184b314ba4889676693a07951585f0cc1fcaa6887e9cba309" ..
  "18b9c65cde29b35ca50ea4876bf86818cb5f1faf46fbf1bb203247190428578de86f8d8276188888302f418e61c7e731" ..
  "9e5d2efaea0ed7d7ac6f30b0c9c5efa384fd6443a04a0519c6b069997cc39df9692f7015e9654e62d62bd3d108f7253d" ..
  "20d42462842580c689f43fd85c832a61ce90c884baa7c94a48c598c20ff2837122a8ff36dc8eb71cba93e92f1b3c3a53" ..
  "99f911537806371a1118d7337cb1c2f84947e8b1b4ff68870c42411747aa50fe1387d1cbfddf36fc026c9d407c180e8c" ..
  "68b486e11283e0177a1d143e5687f751664e82c82ef08edfe9d05c4dcae154d436e8a7cffdd255db3adc403d3a09539f" ..
  "7649e66350455f05d6d2a671cac50eaaadb79977c1dddceab7197a6804090ac7d5756fde9ef06a1b68870098702f8aa8" ..
  "78b25fe89cf1728473ffdfa9605c81e58ae2f7a68e3a918549cae1da8a0ddf3cda2bc846225b8208ccf278548931e7ba" ..
  "1a77a56c07f4c2103fdb2d6de1cffb10a8b9035bac807fcb931a58e41f6fab2905fac7a68aa177e14a876e5c386d9cab" ..
  "d268aee55046a989f265d0f320939bf97bf580edffcbce910f1c38f09d4b2d6edda7e8d8e780b1be2f5ca5e1db06407c" ..
  "b639ea0da461441438a1d0bd11a44268a202550ea9a3099b1e148bbea985b50dfe3fe411f23a939e9b0203010001"
local rsa_4096_signature <const> =
  "349bf73e4d9770ff5035e657981f68c47c9527183d25467d153b251f5f54b90916d5555827944dfb5d9b36e9a363cd6d" ..
  "4f5d4eedc1272b4500ef267ff0bd7c3e1ea5fed47b744869a1d91de03f57f387ff72803afdeb787f7524e249c83b6ff0" ..
  "d08cdab88dd586745c53b3ba60c2bbd4797a546c2dc3cefca9ea07a1664c5f371e5938ce7c544c6315d0733f43172123" ..
  "b0d6245f7db558f99f4b2c1e12236848f7db8e865330b7337035dbc3e803777aeeaab0045217416c5ece5736957696a0" ..
  "710f869ecd6c68fd14286e52243ff23a1d2fab9740b82d38c9c46abcb0fe2635e8926ba1605245b88ca3620d731e8660" ..
  "9ce526168c4d2bbbbde3e39ead0f9710da4dd23b5fc77db427e92b9a4891b36e0d3398fa8c8fb786a555fb0550346d2c" ..
  "b32d49d1d8f18587b90cee1b12e7f9b779b97ae1bb33e09b8b56cab4a3d4378cff6715686ca6d3b4138adf269ebe054d" ..
  "bd044ed1e69a2db92715ad15e9df2fd8a0103b1fc1f7fc354923291a29ddf685a51383ded29e0631b5c52763d8020b34" ..
  "186972b93df27ea959a41b7f46fc480ae411ee7f90b81fe0c6821ee6287418e49840e01058e9f63d7d8925290108ff80" ..
  "029bb2def22387169c4b3237b235c04bd51e156b833dfb7fa96f8cdc9a8659f4a6db09e0be96fcbf5b348a697f8cbffc" ..
  "2f4dae273b9248cfc33d57ff5c7b6ee70282a99ec0aa153d7a79d6cc37d69957"

local function test_the_rsa_public_key_and_signature_match_openssl()
  assert(Codec.hex(Sign.rsa_public(bytes(rsa_secret))) == rsa_public)
  local signature = Sign.rsa(bytes(rsa_secret), "sample")
  assert(Codec.hex(signature) == rsa_signature, Codec.hex(signature))
  assert(Sign.rsa_verify(bytes(rsa_public), "sample", signature))
end

local function test_a_4096_bit_rsa_key_signs_in_512_bytes_as_openssl_does()
  assert(Codec.hex(Sign.rsa_public(bytes(rsa_4096_secret))) == rsa_4096_public)
  local signature = Sign.rsa(bytes(rsa_4096_secret), "sample")
  assert(#signature == 512 and Codec.hex(signature) == rsa_4096_signature, Codec.hex(signature))
  assert(Sign.rsa_verify(bytes(rsa_4096_public), "sample", signature))
  assert(not Sign.rsa_verify(bytes(rsa_4096_public), "sample", bytes(rsa_signature)))
end

local function test_a_new_rsa_secret_signs_and_verifies()
  local secret = Sign.rsa_secret()
  local public = Sign.rsa_public(secret)
  -- A 2048-bit modulus: a DER SEQUENCE of a 257-byte INTEGER and e.
  assert(public:sub(1, 8) == "\x30\x82\x01\x0a\x02\x82\x01\x01", Codec.hex(public:sub(1, 8)))
  assert(public:sub(-5) == "\x02\x03\x01\x00\x01", "e is 65537")
  local signature = Sign.rsa(secret, "a\0b")
  assert(#signature == 256)
  assert(Sign.rsa_verify(public, "a\0b", signature))
  assert(not Sign.rsa_verify(public, "a", signature))
  assert(not Sign.rsa_verify(bytes(rsa_public), "a\0b", signature))
end

local function test_a_new_rsa_secret_of_other_bits_than_2048_3072_or_4096_raises()
  for _, bits in ipairs({ 0, 1024, 2047, 2049, 8192 }) do
    local drawn, why = pcall(Sign.rsa_secret, bits)
    assert(not drawn and tostring(why):find("key: a new RSA key is 2048, 3072 or 4096 bits", 1, true) ~= nil,
      tostring(why))
  end
end

local function test_a_flipped_bit_of_an_rsa_signature_key_or_message_is_refused()
  local public, signature = bytes(rsa_public), bytes(rsa_signature)
  for at = 1, #signature, 17 do
    assert(not Sign.rsa_verify(public, "sample", flipped(signature, at, at % 8)), "signature byte " .. tostring(at))
  end
  -- The modulus, bytes 10 to 265: a SEQUENCE header, an INTEGER header and a zero go before it.
  for at = 10, 265, 17 do
    assert(not Sign.rsa_verify(flipped(public, at, at % 8), "sample", signature), "key byte " .. tostring(at))
  end
  assert(not Sign.rsa_verify(public, "samplf", signature))
end

local function test_an_rsa_key_or_signature_of_the_wrong_shape_answers_false()
  local public, signature = bytes(rsa_public), bytes(rsa_signature)
  for i, key in ipairs({ "", "not a key", public:sub(1, 200), public .. "\0", string.rep("\0", 270),
      string.rep("k", 100000), bytes(rsa_secret) }) do
    assert(not Sign.rsa_verify(key, "sample", signature), "key " .. tostring(i))
  end
  for _, sig in ipairs({ "", signature:sub(1, 255), signature .. "\0", "\0" .. signature, string.rep("s", 100000) }) do
    assert(not Sign.rsa_verify(public, "sample", sig), "a signature of " .. tostring(#sig) .. " bytes")
  end
  -- A key of 1024 bits is refused, though its signature is good.
  assert(not Sign.rsa_verify(bytes(rsa_1024_public), "sample", bytes(rsa_1024_signature)))
end

--- The RSASSA-PSS signatures (SHA-256, MGF1 over SHA-256) of "sample"
--- under `rsa_secret` that OpenSSL (through Python's cryptography)
--- makes: with the 32-byte salt PS256 takes, and with a 20-byte one.
local rsa_pss_signature <const> =
  "614f2b1e70cabe6288a689fb89ab56c79646734d0e55b82156b6646b255b603236a551dc7f7fef509a1708b7f3172666" ..
  "af9cf0423dc3a2c6ccbf16bf73a8341c77c221b194c31c9bd603bea684f9cb48511fd7e99d612d98853c40ccd118da67" ..
  "c81e7a233afbc7562e2c94d5050406777c3aae494959cdfafb07bc9b9778e05e6b5fea51d762cc7213cf54cc57f22d2c" ..
  "0de25565d652dc62c581b73edf8e58794df97ad092ec007cc1e5cd83134dadbd604ab9efcb42994fc9f4252df4394b1e" ..
  "187e7f90b5ca5dd13fb8201a84212035a5cd14a2d3d980e0564eaf00fcdcbeff2913ce2bafcede392e03284e453cab32" ..
  "c374af40aabd7a5408dbb9a3f23031c8"
local rsa_pss_salt_20 <const> =
  "3f45e4af04f34eed7b7dd21347865918b5e960257b58f2232b1f8c2b1860c35c02ce6ad8538eddfa774f229d11469835" ..
  "3d13b60f4a117ce2d77d5ff0d62925a53e47e1e4b2646f2d1f22e488fa8ba9c83798eb2b36eb57806ebe3bf24afc04b3" ..
  "6af2afbbb01f070378bcbb339b48f414a9fdc7c95b52d7b4a42cf63e11d304a081ba100f9ac5443a5cfd22a12d8481df" ..
  "86aa20f774511c5139a0e0c66158bec19fbb3b84961359d83f048d7345c4cfe2fb7d84f1f01c8728348d28a48a402827" ..
  "f677e29dd226ef7e85e08ab2aadb34b8fc7eb977d56b679646bb286e64c0a9781c582b3f3ea41629f6c4979bfaa9df73" ..
  "7aa68a3591f226dd2429e03c72e3ad3e"

local function test_an_rsa_pss_signature_of_openssl_verifies_and_one_of_another_salt_does_not()
  local public = bytes(rsa_public)
  assert(Sign.rsa_pss_verify(public, "sample", bytes(rsa_pss_signature)))
  assert(not Sign.rsa_pss_verify(public, "samplf", bytes(rsa_pss_signature)))
  assert(not Sign.rsa_pss_verify(public, "sample", bytes(rsa_pss_salt_20)), "a 20-byte salt")
  -- Neither padding checks as the other.
  assert(not Sign.rsa_pss_verify(public, "sample", bytes(rsa_signature)))
  assert(not Sign.rsa_verify(public, "sample", bytes(rsa_pss_signature)))
  for at = 1, 256, 17 do
    assert(not Sign.rsa_pss_verify(public, "sample", flipped(bytes(rsa_pss_signature), at, at % 8)),
      "signature byte " .. tostring(at))
  end
  for i, key in ipairs({ "", "not a key", public:sub(1, 200), bytes(rsa_1024_public), bytes(rsa_secret) }) do
    assert(not Sign.rsa_pss_verify(key, "sample", bytes(rsa_pss_signature)), "key " .. tostring(i))
  end
end

local function test_an_rsa_pss_signature_draws_its_salt_anew_and_verifies()
  local secret = bytes(rsa_secret)
  local one, two = Sign.rsa_pss(secret, "a\0b"), Sign.rsa_pss(secret, "a\0b")
  assert(#one == 256 and one ~= two, "each signature draws its own salt")
  assert(Sign.rsa_pss_verify(bytes(rsa_public), "a\0b", one) and Sign.rsa_pss_verify(bytes(rsa_public), "a\0b", two))
  assert(not Sign.rsa_pss_verify(bytes(rsa_4096_public), "a\0b", one))
end

--- The DER RSAPrivateKey of `rsa_secret` with n and d alone, every
--- other value zero: the "stripped" form some Java keys take, which
--- signs with no blinding where a library takes it.
local function stripped_rsa_secret(): string
  local parts = assert(Der.sequence_of(bytes(rsa_secret)))
  local zero_integer = Der.element(0x02, "\0")
  local n = Der.element(0x02, parts[2]!.content)
  local d = Der.element(0x02, parts[4]!.content)
  return Der.sequence(zero_integer, n, zero_integer, d, zero_integer, zero_integer, zero_integer,
    zero_integer, zero_integer)
end

local function test_an_rsa_secret_that_is_none_or_of_too_few_bits_raises()
  for _, secret in ipairs({ "", "not a key", bytes(rsa_public), bytes(rsa_secret):sub(1, 600),
      bytes(rsa_secret) .. "\0", stripped_rsa_secret() }) do
    local derived, why = pcall(Sign.rsa_public, secret)
    assert(not derived and tostring(why):find("key: not an RSA secret", 1, true) ~= nil, tostring(why))
    local signed, trouble = pcall(Sign.rsa, secret, "message")
    assert(not signed and tostring(trouble):find("key: not an RSA secret", 1, true) ~= nil, tostring(trouble))
  end
  local derived, why = pcall(Sign.rsa_public, bytes(rsa_1024_secret))
  assert(not derived and tostring(why):find("key: an RSA key is from 2048 to 4096 bits", 1, true) ~= nil,
    tostring(why))
  local signed, trouble = pcall(Sign.rsa, bytes(rsa_1024_secret), "message")
  assert(not signed and tostring(trouble):find("key: an RSA key is from 2048 to 4096 bits", 1, true) ~= nil,
    tostring(trouble))
end

--- NIST ACVP ML-DSA keyGen (FIPS 204), the first case of each parameter
--- set: the seed in hex, and the SHA-256 of the public key it expands to.
local record MlDsaKeyGen
  alg: Key.Alg
  seed: string
  public_sha256: string
end

local mldsa_keygen <const>: {MlDsaKeyGen} = {
  {
    alg = "ml-dsa-44",
    seed = "0b12fa1c4d28bc2ee27d7973ae400991b26c7d97497b4f4eef66d2d945bdd22b",
    public_sha256 = "a7c7d2055af14cf83f371b775bdc826a1f4c06ff753a141a9e99d15ddf27086b",
  },
  {
    alg = "ml-dsa-65",
    seed = "89fa68c4fb91ef4b99881feec9c101b9b58387d20ac49067fcd0948ee63abdf7",
    public_sha256 = "2e1ce7bf4fa9e8fe95222ee73e72656b3fda0c15b5f0fc0f5906f4a20254c9e7",
  },
  {
    alg = "ml-dsa-87",
    seed = "8998d24ac3c5bc14f7a882db264ad148bda19ca0245b5ff3619c23886eaae8e8",
    public_sha256 = "50fd0cb1bdcec5db75098c5acfd140cd0cf09ebae89b761fab699e549b81f8ef",
  },
}

--- NIST ACVP ML-DSA-65 sigVer, external pure interface: cases 32, 33, 40, in
--- hex, and whether each verifies.
local record MlDsaCase
  id: integer
  public: string
  message: string
  context: string
  signature: string
  passed: boolean
end

local mldsa_sigver <const>: {MlDsaCase} = {
  {
    id = 32,
    passed = true,
    public = "67264a5beaf8fb75b53e74030e6500cf14c0fcf8aa2e8381d9f0bda45dbe1ae38e3e11bce83edf58fc818d926d4eda0c" ..
      "a990d7b06e3668b676d01bd93fa11849306f3f8812b0f96f9d2574717bc509098b330511a92b0ab5f2a0f65e893846c3" ..
      "7f28eef80543e181491362a79c6acbbb8efc70d88d98101ee6610f856824263c52f24f963795c304a07f9ed3388a80c9" ..
      "619fe8e5b4a083e01585df5549662d8b0ed8c1d0bce4650a49833d8f63cf15887466a6eb23c8715dcef3ec68720eb540" ..
      "699e1ed2cf54c916c665e3f515e6c8970fe0cccbe983eebfe6a0dbd84c06f6cd4c51b94bce9353e47afc51194d8b24fa" ..
      "3ab6d01c4844eb75cead3e7d543a29ee7fbf43f64916ce9e7341221bb3d4bfcbf7bc04379324f055dbbb7c9a6efb8324" ..
      "b047d7ce28f1f946fec11c2dca53515346c099b462075dc578bc3d6b4728e4e410d244056a2fd65ab48d84a2a2f8df14" ..
      "31729c13eb99e910e76fd6835ad16550b2b8c5563105ca3944a156cea07efe3607efeb21f98ec62415207f712db89cf0" ..
      "f1e6773a2ba01d642a3381579e0bb5859a5688be4dd6d66b3a8a9f2aa05e25a224691e9e5112c84aceaa0180a15a0c33" ..
      "7929867f6629b98ddd2c8dbca4dbf17fbb5d521a6c73ac65d9c47dbf7ce7e3867c56fc31474c3142ff94d0021315447f" ..
      "f255b92905d71e80507b7e1dd4e3c1164ad5a26be79689815323abe3b5d14476082ffc2595fa5f16ebb095211528236d" ..
      "b721046e02951835add4f79f07c3084def1a27303a6b820fa9391a61e4d06604906de1fe1a874ab4e2addb73cf0ca5a1" ..
      "6fc01c4839272d0c60d0a01d0f21c11e4184a353e236a44857eaba3fada9dac93fbcea0d0ff721852193f245dab3d7f8" ..
      "b0686442a9baf3937118a6a7b112c5f677de4512c39e83096db19ddf0268e98ebaf656d1345891d8d9b06e315d1cce70" ..
      "9bf9f0f4175c7a9e6b7f0f47c85559b12770f3349331588d754cb7bb4f27b3864873cb553dff231cdb30092cc51d48d9" ..
      "2d763572463996eb93708a24d2df7e0c9c09525d636250aa9bfb640d4f2f5536f7de05f07475278e002fb36479f82f70" ..
      "fa55add502e012084a9fd98a2880471a5139a3a65119cf5360bcd070386bdeabce8cb5ce098d8c6b161dc4981939fa01" ..
      "bee507b79549acae90b8a3f12af6cc5027fa919c936371a396cf1fa32b204d1880afe4930406433a88856ddf076a5192" ..
      "61c6386a039b2eec13f2d539035fed909dc1bdf04a8f3d45cedc62e3ddf22d58699c7f309a348d762d83c1b2480e468a" ..
      "d97cbeaa17e0b353aae464e58d8e128796dc4eacedfc8aa6202d887d5d4ffc29650274152ea6edbee48ef32f6357a219" ..
      "26be5acbae642ee25699883887b77611975ac65411263e93060169ea9425e8d9fa14cb76728225626cdeb500f3df6436" ..
      "14b3c302d7d9994e3ff3a0a04c7ac127aafad887636d0bc085757f55a87b502d3fad3dc14d85141a95721b82ba87793b" ..
      "509d2744f46aab78eb99adf24831aebba9704c8e259a5f9b71aa7be98c37779d536d31bf3d60828941773e202cd519d7" ..
      "71971dc75511ed6d40559beb9209e8d675f0586b5c124c20fe5cfaf016998b72bffdee65a1ee1ce7b3eab34ad50aa083" ..
      "c2246204cba272bf4f2996e550f6204d5642eaa4decda063458d11eb90a682171768aca0dcd99f8d6521e76d335bd406" ..
      "2c7105e57fefbc18669430eff45dfe37b10ef176b343711cee68c5be5305159472a297466945fe1c8b03de21e26c4e23" ..
      "f4762369f7b195855e144ad7edbc004143e3e56dc73e3729bb461a2a1824fa1225f6d451d0847efe86762d11cb475a1a" ..
      "739e9ae39d0c98b08cc40b226287f8f8efbab9d9a3e2b5615455b6eb136f86b282f38a3db8e98a1bf993f92a61678aee" ..
      "b180e153764365d8af02e7f0a75f8309c312bcd86939ce18b0c66da4fe7ed0a40bd438b94638667e4f41f3c80d89e9b3" ..
      "38a30e872f1f21784f3b8c33b3d374abec48ded190f4a72aacb294662974b986136531843ed6ad9d87ba8da2d3927d4f" ..
      "fcf43a29ae21b6a2724bdad15ecf12c8489402ffaa85822c768bc035810968ab58d85b441211484d8f3f7c7237ec6c40" ..
      "dc2152f504746111e0022d81fe7c8814ce09dc74d000805f00ccb8fb2ecab55cfe0b3b9cc54b68e0ca77cd7db4a76877" ..
      "a846fe38f96a60cf8e1c33ad8639f6b32315f5a0df7e3c5fc934dbd6b30ff2f029b986f8b78cf2b1b567a81eac0b69a5" ..
      "344ac5e042d791ca4e1b88b07c77d49183bfdcda282042ecc5b07d2c569dcc3859f25fa7d93e438a9a5182ba68066853" ..
      "bb3086ab40cdd2be7f6332db3e8cc8a696f4105f5400dc4d5a265c15b7ad5aaebd51a3b5cfb013651ad4e7e80d64dd16" ..
      "75b91c7ba617e53cd11e61a1c8cfa979b54262b38c5785a3318e3b4847e8d2f7709b74bcdf5b54a183756c29cb91204f" ..
      "09911cd43b97b041475555a1528fec48ee5a2829e1c6f1d9aa4998d316391cf0ef493bff32b393f30db4705861b00b23" ..
      "bb70f129156c5290916b1ff5fb9c1103c7bfdec4dce753a79e00a3117a5d3eea3df41fab209aaa3840aaea7578e5c384" ..
      "193380dd4494c92313b11f7a9f0ce122033599628dbf793282f69b797aec614649a8ff904e055771725495f7f18e2cc1" ..
      "5ba8fc51716fa13deb18a246b12e9051fce3f3aa6785c8b011adca85de512d5ee6f636655ae46e79b1cc8162c1a6eb9e" ..
      "54921ec31b0d479cc8354db338e76930b8c3973010f63457441262d3db7f4ab8",
    message = "43",
    context = "26f6627cf049ae60f77e151a5062d07bbaf67e001d273550dbbec99403c7ce2887cf7f66ec2b3bc8758f4941b13b72c7" ..
      "2cec0719b18c34a65d4fa72c1123f041c0c655c22afc67c210308d52cd939f83ebdbb8f4088eefdc91a96354ee4cf802" ..
      "e217d450be5ea3e4e010a8a169c64fc0a395780a26d25894171420cde148d3b8d1f7191d54431964e5dec7612307f1b2" ..
      "77459dc104c9f9fc342994d8c289c3a772cba95b79c70640577dd31fcf8dbdabece357a5f045847a5292e45a8471e2b9" ..
      "fe96efe1b3de95ceea8d0788444b8f19831849a543c23e61ad",
    signature = "2434d49149324aa5bac251e8ae96912b21e0314123137c670503820e79af94ac06e889ec467fcce9f582090e232b36f1" ..
      "de0f74329529e4cb23eba67b5896416010414efdeba3a1e773dc34818e16ce4af0dc72339b1307c327ec5465e2fe9232" ..
      "abf3a89ebd88005b8c11d7e72212fa6885261e6389c748a6c302f83539963a3f73f764e1d1e2aaaab382d8e1c20e0564" ..
      "73eb61637084b12bc88097ca5febb7dfbced805e5842111257a4e1fe6fe61d05676462074ee10ea57f618577227c3b94" ..
      "c089f70334a6ec8470c621914597a31ef753925a436e3367dc0525f6c6283625da44892d2ad2818a6a4d795c3c2f57a2" ..
      "4e3bd653dd619dbf33d6615c4f9802fe485ce796eb834d25875fee61ab167b8fb439bc712b6464e0637deff382efd2f0" ..
      "5ae1b8a138302ec98786c0e3966e5f788d5b18ed45658834c4a9763253cf57b1b134ad8fe7fc9f8f4b06b4f1460c3259" ..
      "e2a91c69982a050a49104ede4651997418ebfe3395207589a8950e16aee81489cc8d76544557889e68da2e32c86897f6" ..
      "8739b95e341c00edd300379acb4f67bd8ad448615d788483180c4b0c4692ceccb38f1486fd923fa56df52c6b824f3eba" ..
      "574fdd7f05f9da754bb13cfa8b55a08be6e70bcbce1aa0f1a7154187009a51b63442718886cbbb770f1b4841f5a2c031" ..
      "e70eb76ef93c7de719bb97ee54e1d7083e61c2265fe361cf96535d8a445bff7d08d2fbda065f0fce250afd7b798e1a30" ..
      "50daf046245a2e5dbe5220b6386f23608509f7ca8189eef059b2e78ba76f9fbd5684927d656c152d3c94458625ade010" ..
      "561c535a94737d9b9d8f5e690689dd886f1b335cc0c29126f9f05d0a95334670155147982d4dc1b2e87f7765b8cf22a0" ..
      "289ae28e1d258b7bcab6a1c71c66911546406c2c38181078f1290e244d6dc95def945948dbd9d1e85f15eefc89e335d6" ..
      "420efa98eb3234b86ec374831b401abc535bb6d7fc89b7199be302f3d05f357be8559a547d2163b1dc7305d82d02fa12" ..
      "7edb55fe99ac2d98d277529a96ca8e6cb6239a90d98b9fe3977767ff37e0524b196ce1f71f185656588e880ba279afba" ..
      "cdf5cacd8d3edb1786367edeac2b16c0ddff5b6d6f33123cb54530cdfef7b5c140727175535d5ef985909479f1ddb0bf" ..
      "6f4b621b958c1be8f36d36c2cf0e250a0933b28ce9b299e36ac77ffea7df8b769e12d0e89526b03d52c27c9ab73da0c7" ..
      "ecea9e0f87ed64d76d5509e8bed460eff1fd9af5fef7b2cc24b7b36eab62333c080481e4221f286c98c203d9427980b8" ..
      "07015def28a91313052747fb1de4e1aeafc22dc14c9e2d3139ec5e02ae9373d3049e7eee05943680de26d46b4941da9d" ..
      "13f1f5a97f05f58cfdea71be890ba8929098e73a86978be83a18250e45d28587f59a226da4ba88f24b83cff9d2a94850" ..
      "a9f80c37ca7fdff87c61329e4cbff7404cc74d30cb751a8e37690386331f961936d18854e960b049274091bf5053ea1a" ..
      "804db7837647097c91c3fd3b30058e5febcd07050abb5361cc3e9e562a710a3341fb23b8cf7b1790a7c59cee270514e8" ..
      "fcf6b0c9d32f57b5b891e82513a02e54438d13d2f49613407bed40d124a68dad3f210633acb122069f20ebbd0890e8a9" ..
      "bda597231215ee14ed5e407fb368a4752824f6c697ed2c1ed723d886dbc15ec13cce102a5c7c98896c3c45e63b2346e3" ..
      "e4e404464a91a218f3bb6286213505c089005c4657c3a32e50c3f0d6dd0da2ca17e6f1f44f5bfe4be6a9c78c9d7c7701" ..
      "c3266409c8dad7a192922685520cc0093dd0f380960df8898bcb68c6dcd62304c24acc2b3333982d285613f396b492ee" ..
      "814c78d4bd1bcf40b5d2317cdfb4b849353b8c76810726f86de0e43e32c3cb21f09b908266067b4f525710a6251f49cc" ..
      "59eddcbf656c13caf518f5b2d5db31d10c69e344e24b0a1d088f1178914300673db8182e5eaa95c2867f9982816b2a02" ..
      "c6a6e1227fc36b77e1a46730c3aa16cfe93bdf134409f45d513326ed92e3e412ac8f9141df99fb6aa4ab22302809ccda" ..
      "e4a3b173c716ef8e1ebcb4edba8952b819e1a74ee856a2c51c09f6bfaf87000b7dad58571d78e113ab1c34e2c278e8ff" ..
      "15e3dcff61fb41f378cc3c1ff323f0bc4a37367a68501c477fb3ecb22652b4aeea33e8535eaaf2263d2d43ccd2fc19eb" ..
      "42f6a138c379b4d77da3c9b62a96bdf8c420a6315b2990b5bcced993fedc8c92c2f7082905eb94cba2f4a08d7abb3135" ..
      "6f5789877d1242e455da2a279a92ead5763a90fb7c21a55da0451dd3151bf20be8d04d808416ba833e617e3b61a1d2b3" ..
      "5f534db6d429d999a4e776b9086d7e4a30b6caff39cc7fc2fb9a1f8562fa0666439c95be2b6cb4a1f170def13860448f" ..
      "2a710342af46ebacd68702dc5cf7a46a2550c75d35c6f7c431e331d8c163354488c8968642d4e0685de7e031422c21c2" ..
      "5927955ebc9df414e28fee483f5a9339bd1f0e61769742b2e4b58e5a62fbc429222f4205207f6db59f0d7b2b3ca00da0" ..
      "4b5024e414b2d6cc5174cf94ad6b733bcd56245f98aae51dcca135b1a07828f743866d527f1db8b2e1018128a6011a77" ..
      "35e4d21ad7ced7f7cb757b06d7b6b78e82a68fd28061ddb70a2436784dfa308ff0781892b7e097abc23e02633fae2a67" ..
      "afe22378b150372e60e4a1e2301dd353646da7715beffd59020fd57d0e18f5d512797093b78c551801a5b2a0f821f1fc" ..
      "aeea412792b81bab0dc4796d0da5f17f8891ec8cf4fc35210c32af91caf8742798a9f5b4a8e90aea11b00af1402713aa" ..
      "0d5d3baf1c9cc04f49b281c18346bdd9f1fc60b27b99d4903fcfe2fddac46eb23e9021277296f778e3b2c1e8e3fd1035" ..
      "2751005704ed073501e0bb4ad631f1cce22d58c811f6d375c5f8336569447a86a19c65ddc63f4d9a0d8e9a6a7fcc388e" ..
      "5bdbbcb3381b2860be069936b78828d1052d7748e769d6d4de6580b1114e6427b077c6f62691fd8697b8e113183efab8" ..
      "cd077fe5968b8e6156ab785287fa7e19b7219c4a41a64671d7e4f1795205253259748a4e166a422fed15131134e7be31" ..
      "6d52ca9cff3e8d9be691d63b3fbd2eaebe874dad2f74c878b3ca0eae852682e90ca42868ee101840bcff80c5727ad3df" ..
      "24524ab02703fad62965b04f75f1028cc148f2af5e48e3bf7d8d3bef0865ec0fcf2e7c7fc0dbc1c85f15d7e259941794" ..
      "a4a6670a4deabf2831f91021c1dcc40df8596272c5e4280acc543970a7590f756fe79bc28fcc813f42b430b4e8e27466" ..
      "73839cc3bb04c999413b38e255ffe3feea8a740bee83e9ea7a4e9b4189742264740bd3576004b514016c7a433150478a" ..
      "617df50d405f33e00a933af734f062db6b17c51aeb723928456a5613794cbac78ce6a2116b33090e17fe8dfad7edb719" ..
      "ae975e5c8bb609327b773d9fdd7096b7e1177b44a65c67a33e996fc406ef19355799f35bc5bbc77c33eb6701be1c495b" ..
      "a3e01df07c734a09414c925b9c3361851961c50417692acdb75745403365a0e88129bb027f796e8d493e33e4c993638d" ..
      "c6546246004de5f2b24bc70b1317635be4aa322dda5fdaf1ba9b6f570f9bb295e90ef5781427ee6daeae2ee40243d056" ..
      "e3d2c0c9959102bb2650b746a1ee1b9c9763dd89d47d867f91bf543731b0ed6efdaf41b9c06fb6f939481509dfb3518f" ..
      "7e6dec9995a287b63db4f69e95685137725021dafcbcd1fda74123252a02c09d919078e1b0d0226365ac518d147175f2" ..
      "f895d6b466bfc5d31dc7b4883866103997ccef1de168415589f1cad0b0204394fec1a715f4416b112a94ee9b233a94ae" ..
      "8f5e755ca4c1295e63133ffd4cedbe0cea941fdb9a600345bb31e93aff45283ebbd28b26f95d947f88f550732d25ffc0" ..
      "4a55b3e78faa1e9d33500ad584a06a46094863edc5e63fc3ebe4dec2eb292982a83242030e6b099225fdc488931b5bd6" ..
      "7f1e282b4c48cc8790e687d76e71a5b3c82a87d5e8c326c2f9f7b81e8cb97cba790d0b085b3b0ed8e266039c2eb72c29" ..
      "926a106f54c0fdecee9fef88a8d8bedb01180df21d148cf7696b3dbfaea398c7f5c1e43a6cd86feee9082dd909db8a7e" ..
      "694cf472506328a69d211d80ba126b5644d62ffaefafea470d92538c36f8250931853241b950b08968e93ba7a4a88355" ..
      "036c047c7b74b55fb103af2109152c1325d2efad5dc9ed3d85da2734c95ce39387a511a9bd52edd900c40517ef53edc8" ..
      "a8448b909875ba76bb7ff37da55e9a96d152da3a9bf7f09de6d48b1633f3acf963b17061fb356684f4a9b1cf3ab80c56" ..
      "45d345738d9fce9b15a101e0607f8f24911040679bdb0c64ad22d5eead9526a16b5ae88a34e8914cd2f4d31e8fe7a32d" ..
      "dd4e38f0bed8f6be9e00fc236a5f19570425f7832d6ece4f3269cf848402d717bd513221b0e25baf8be8cb778caeec6e" ..
      "1accc2f0896aa84e20cc2c050284c0a628b84a6cc9c4cde4042a4e6843ec09125e2d577892ae60c0ed643165cea39968" ..
      "6923407e4d4bcaba440cc865083aa8167906d7dc441e809b00791f759519eac28121d817513d67022fffad3591a61d04" ..
      "0557809d18c0f42bebe6cbf71a0e227ad36d574863aa93990fb9fb88934978722a4492b2bcbd23455c7fa2e214455b0f" ..
      "6e7695ade8589aa5f501203acad1d7f10000000000000000000000000000000000000000000000060c0f151920",
  },
  {
    id = 33,
    passed = false,
    public = "9a028f5422341ad7e626ae3a3b43a9b0c052883498b2791ac65897407f7e5b732318988a3accdb5ac8221c3e0699aec4" ..
      "623822bbb84557173cfc7c94a2d0465684c3b40f9c6367c61e96a63867e0d0b41dc6d9d5f60124bd5b4b7cf8e97c5e2c" ..
      "463cd58dc4e80ebf06639be28b7507130df9aa765a813dc59bb8daf57b2df45ef532ba7214d22f20accb6110a5f73327" ..
      "df6c6e29f2e2b6888bed78e956e344fb059b26eb3be19adb85566900c15dcb8703f49a4d890739172397b896dffd2f7a" ..
      "ba6400043f574f75a6f837efc4e5b69e75879177e12d5a4c45961b77cff68460f1447d1abaa4608549c9911a38e4e0b5" ..
      "e379e34318fe1aa89fd7e09863a950bde8435fc0607596f9e487d63574415ef671bb420049ff5a89b893d5013d260707" ..
      "d565d884c0c2679c3d53ea6eefd5ccbceff1e07773fc824bf3f17c90955394e31c179370b52186fc04f8b8ba07790909" ..
      "ebc5d2328ecc32fa36aa5d411f828cd5e2bc2a368f78d3d356bb8b2d9f85fdf419d37473b052a1a19aedae132c514141" ..
      "eb39f0903ff6757b7277bf1880a82356987058f303f037012a7c8684b7280fb3cbe53462131b9421f237d9454946a769" ..
      "ff7c91ea8b9cb0126b76ef147a65a211be96267862e5006ff623cf77ddf9091441b265c435d604a7a56b06bcb672e536" ..
      "774d780f45f57a884a0e48d659a12cbff8f724a96578733ceb4942afb34423baca00d772122d1be6c02169a1abd82ef0" ..
      "bd5d3422beab2b7b5904d4b03d9ae9dfeedf7c46137964b1284d0f1f6ec228965412a8b7f94437ac0116341b6710b327" ..
      "1491d2de756e842525eca692c4f65356e0b885b1a146964def67a5bce5f6b252207c1052f5ac03e3b6a9e910105be86a" ..
      "ec6a931a98ab07041de4a88c694aafa1e1e99d9be0092385f0483f3987035536f359acbf1f60bb44e51b32d4c44f7148" ..
      "9ae2e0239d5993e58266fd0d043a0d44fa6bc3a61ce8fb2b768834ce593c95bc6632be2bf4122d58feae5c5982eee346" ..
      "26464571289ae83a06d2f6bf2faf4dc4b431be12cda8837ab76178f5735170e1c2620c8fda020ca728265b065565d3a8" ..
      "e7465c599dfa8c8a6d3f46a2bdf1b27aa2ba042807b50172d4cbc490ad0c62649cabe6aabc02641c445b0c37ed992935" ..
      "9065315b956f1257204ba90b4058218b1620ae56460a53c6b3f55724560a46602991291c72a272ae0ab91ed9f91a70f8" ..
      "be3e1dfd15d153b84843d6c7c39ebb7c6e57c9df3549271c34d41e0d9163d435e07b90a47b89b6026b99c14a67d2e227" ..
      "341e2ded42d9bbb10aaeee21b685d694062c4421aac9acef401b5b9c5a750a69b02d6b2e2ff9b0529c5d53b96f7f09c8" ..
      "0a4b8ed1e89e1c3f3bbe6836e46fef79da15ad95bd03618170cf241e74b6ea7a1ca5f7f3f23ec75a70c5cc500efd44d4" ..
      "b00d203e5f362b738b766c45f4f3a3db17bae370a8a0685d87b52dd2ddd10084e1f05139be615f4a3be42c297325eb59" ..
      "d13f3806dfb818c43fa07573946a9b83568a100bbbecc2490e030c4c8121f9db15b70748fb13de84266a2d5a0d379300" ..
      "9b43057a51d21f805f2fdb8031eb05a30a878aaf62a07c9ff01144e8c66a9307e077f5c84013103f11ef0e4a868d786e" ..
      "ea6e9b366b765c34918dc8c1c62fe8014c7c67246d68a45d8fe5ab58e21fcf635b095f8d5909be6d5a3700e30c25a90b" ..
      "475da41f3f1a130dc3b1704b70528727eab6211cd2b29ecb246275dd6810f7d6c6bf0de02ff22d70954cb3ca4c197750" ..
      "ac8b6da4abe2ea9281f7f849890fb0eff95958fdabbdb793a04a4c7a71d77a409cc8466c7b43ce183dcaf073c5057eb9" ..
      "1e959b0afa6d1f2e0e2080edafdd8633a7c5c43ab66054d23a7fdd1f0c169cd231c9c7792163f02cceec12f90e1e0e7a" ..
      "537f8975552c89e2e6aa0479c6bc707f1ac1cb07ca348eca9db3fee968e2c51c36e81df08046ac52c5706b8bda87ccb0" ..
      "f72c8d4b190ecaf1f33ae17d4241fb9e1f8ceb11b544cb33fbd6484839e18b922b0ce56a833c0fe2d772fb0cd4f52e76" ..
      "b947d8a4728864610975a4cd6e678bf7a359e44b389ec95f03d259b3f2d33612a2e8717474c41d4234d86fb2dc3a22f4" ..
      "bac46b0c88233de7509a6ace767e298bed48f13830bed8287631471cd3fd8d7c1232d68a13c16eea312ff19acc3fd526" ..
      "bc5b1f9e2e0cf605317071190dd4033e46a9a06596b1d4f44909c02cb53874d8e8819aa019f26b7a5c68357527243709" ..
      "6b12d63ed97ce402f02684c73c03a529519aa79e1fea94e8d83e5d43b6c9e9ff5ea6e3df24808b5f08f708e927d1b317" ..
      "e4639952d7565569ee4fadc59f02e0477872b9e2f7ff29ccb165aaeef65414b01b85973747824961b331c242ab264464" ..
      "e37aa2cc2aa4ddb7da6e33fb153976bade7ecb09d0b9a48baf209814c3c0c61c29b63d95a94461bc4d0da7a521409f82" ..
      "e19b4d28256c2a8aafdaf80404a3958e1ee448890d45bb3c3bf8085739d5d9d694d88f8af7fc029de234060956070689" ..
      "8d7dbb5db220560d5d8629f94da7e64eaa022fbfa8bf5c326d0b24091ba9c86e1aa32ed5d802bb96fb9434598a781dbc" ..
      "313776cf98959a176132fe30b957f492dbc91fdacda5bdfe7892fce833913df3578906c33a6d730b00b539aaabcad48f" ..
      "dd8e5752ea46e60ac54f805de07ad6a864db23a9a9f27a6e91ff8fe005c213139c0134d6ba6a17ceee377745d641a1b4" ..
      "2ca261a93ce3f282205006d66b53e908e101e7a3180f36a6bba7133e574d2dee",
    message = "a482fafccf62929d2677b774b1435739913194d4d6038af3bed2ff50079f117cf3eae02a316d50bfafed6e8c6d291119" ..
      "fec5c65cbed25284ac2c6a2021418b9404259dc35d56fe588e53a72888371f29f22192933416a191ad3d802fc6de1256" ..
      "15f6c48c52043a9058fa726064ffc22d5b30fe3398a18bc9b1f0c798e7575300b30b284b647b5af1552a34bfdf538175" ..
      "d6678719dfc5623e412807adf590bb8cba52b2",
    context = "838f7edfd4e83bfa27a9d559537502413ccb56f5938bf8eb54298ed3215710f21d1686190c6c1eaa2ec869524294d43d" ..
      "68c8a304c2937f09a98b4bf3936ac390fc17ed27b36b0ae0cf19891395a1769f1c213de5e80c0a0b3e3985164ceec3b7" ..
      "dcfef3b834f05fa6ad8b11cc9fbe432ea197e257219f8fefd021181211b76ce0e528d2d8cf1737fe785e8477fcda2d57" ..
      "4b96ceb9cfa9e0aed7c3d06befd80532030da7cc168fc56f51b100014e67b3a18d08ea16ea70ee8df5e868948788b079" ..
      "60d3dfb07cba6036adb929be36d596405858f4a0516505e2be238776c672287a7037d7e4a70bf982a9",
    signature = "0f3503b641aa234fbc02f6baa5b94739b70e34e7e6450ffbd980148c1c6681294d914957f4f1ad5c33e6e22e18f9effa" ..
      "f6a7477e4df71f9e54b5d370f7d91e16c8c24f060fdf220dd00401dbb979d28cd9b40473c01a4dc13afd013dbd05fde0" ..
      "b81e2e8c4a5ae38d8c215edeca7ceb2388f2caec658255fdcf9bb4e019dc59701fb0c9d33652d54f72a741ff646b6e5c" ..
      "660034babc7342ce19d4ef23442c6406fc014bd293def10b2d75af5e1f99c2b026d577d903d1d1b0e603490d1d511c7d" ..
      "88561943ab0eb980e916cb11006233b6149a3a8d2d230e17bc3f40e4204e04b6917dcfca0e96b8cfc0e774ab7eb7cabf" ..
      "ba486d22a0acc0359f663fb752c8b04431fdd1bb681bf51ce4d964889efb1312cf71b115806e30314b3093d04a893ad0" ..
      "0b11c16199c0738ef25d7d4979edb49d28952fc594210f537087f90e381ab9435083d2d09d65b4e7ebfde95a84c38bd1" ..
      "9d4d7dd443ed45385135d65fd8c6010c6b6fc84d355cb03d8a54a80308f1f70db9d57b22f4f0c07b0e49d67fb914f352" ..
      "8743134c0dd5b62c56743715ccb4cc00476731ec6cf02685cab6a01d21d74916970af3852c6b350b0f00aece337c1f73" ..
      "24ff7da87d207156a04535d64c583528afca186d6b14e6d8b11999207c9f3f2fdbada3ab5bc0f2dc1c7b021189340142" ..
      "ed47d2c813bec9d724caf8146bc83e59ffb77ab10c93e423c57344e08ad01d2aac4bd3794ac9913eb8f4dd2dc1177222" ..
      "0c4fd2002a596fbae20482101a1761783d824adc6a5f2428a026775b8003f3bcffb285e07f2397965780d8effa2a8bce" ..
      "29c478e4392071e219848a8168fa06e8c05aaf53393347d2803aa2ebbb078ad3daadfc969ccaebc41fa07ef9fc3d24ca" ..
      "0d169742f706d5bb8bdd4a61b4be3d787f8491321e191a17d076784ecd77261286b4cc32d9c3a1a3e67c2c72db9da1a3" ..
      "f9952d38a83034a3adf7c2dc0edd35db5c61e50f61138bb58c40e1a8cf8af9b5fc84adf5437cde7ecaeafd47f83844b6" ..
      "e54f4de5a192caa82a0ea72aecb2395c62ff96e25d3893553880ad20553ba161727895fb89752f7ea429e1af3360e022" ..
      "fe3aaa8eed0e21d8738c7fae2a7d0fcc004d1f296c96377ca8d5f6157f2bff90625d42801f68af08cfe57ef9f7f0cf06" ..
      "fb2dd56eb8bfdc3601387a4ff4fa755079f8f26ee4f3fae424cc2a979385011ccb7e3ed7892d7ae77edbbe6ece804092" ..
      "f542bfd04ccee9f5aa82e6abdac3fd436d2fa3e78b727009f139116b67a7b9f8d8fc8294f1118b6faa9119488fe636e9" ..
      "3c6bd54af47ba956d4e2780594a411fcafdaa59becd4f195bee9613c360980dde5c2588ff820be12ad0c767d2144ac80" ..
      "06dd80f6bfdf453aa7bc1513a006d6f9b634acaf34b67013bafe7afde9fafca49f2bb6e74d1cfae78c35fdfa61a2cfb4" ..
      "7cd0b435c56a750726b19a0b757fcf5f32ab0e6140368ed4b45195ac29f9180f571d229185db666c3763cf35085f7641" ..
      "cc47cfa19c07d15e97928cc427985a233ba256854cf628a1c3d4c2148cab18800ada9dbd5c4ac09ab92f070387110bb9" ..
      "d6d0c64c58a5c0f79ce7fe891eeb50c31bf019aa3088047186312884977dffa91b7f9a8efd491c2334021b6d591d98e1" ..
      "82648486cb8a8c1021130a0f8990568736afd6cdb5911f00679c61e78f5c16ee6b6d00dc7eb7518a5f46178432b4804b" ..
      "f5dd38616e4c21f54d62e5fa89cdecfa2fd6bf69912d35e68c3f946678f4c4e10bef82462d2b1f4aacfc02683f02ec06" ..
      "6b41e18a4b81abc09ce4ecb75067d1d19932acb9adb336c537bc0633f279a84f4c6e45695fa05afa4b4924ae6f824309" ..
      "7a4473716406322a9358271654f6870b357f92795d0450403102b8762a0dc59bb5511280e015eb12a879ef7467ff1857" ..
      "de82d53567ee666795511f69640ec8c55203babb290cc2d44c8ea1c1bef653f58f3fc298ef8fb322b8b5a507478c305b" ..
      "9656ea1a52a1b83751cadd70e4bc244719c0bd8cdf80f2b5725323aa910a4122353449c3fe57ff72a921727f9106a773" ..
      "49a24b067f8a288ddb3af66be63364e1370a9cc597d55ee068f85703b251b518b4a87fb3eaabb9bdb30d382a7fb1b9dc" ..
      "163dd60ddea16ade4b5778f71f226e18f4d357eea7fd7707e5cbdfda3adceb57ad4cff784d0703e29cff692ad640c50b" ..
      "e4d5292c44ba1b6d64b6859f201d8127eaaa8c6e1b657dbecab6fa6391f335fedac40f9505fca80490dd275a0ed566f5" ..
      "6808b709dc8c99fd149b88156204c344a821df9ab62e781df76f7aa49c548efab4d203f80b30190330d23409ec8fb631" ..
      "b70625c1aaf28c13fbd19d2820ca3f8644e293065adefd6f8362e3549e921824c1f5f2884537e33bc93abc973a20415f" ..
      "0f7100ecad56bdaf7b37266794d6fbc022d8a8ec432717464bfe1b238be5053295dc084d53b0d33c7c9eaae4fc215e3d" ..
      "027c40a2560988aca2fa7a0ca9efa0a76ef2b57b7a130552ce9a25deaf6519e8409acfa94a25e2e29549ac78dde864f2" ..
      "6b04b85b43e7a9826cbf94e579178e18b5c91e7db51555413ee45eb85f55b3a0e3e28d6f2fc6dffb0a2c64500b6b29d1" ..
      "acde8f2009c2ff9b21c9bcf903f39cfc3191a87284145d29f070a36ae81a1cd780f4861ea875b367a9dc4377173639ab" ..
      "7bda31eb6697cbc180cdca17e454e2688ef4556f84cb59a6f9432d90f678b1e2f017ede28f264089724012149b78c5f2" ..
      "2d417d4f9f41d5056b9facb41ae704715515575d0c82a6c357b4c692dcc77c72c1256975b87f39fe965329ab525b0e58" ..
      "6aac54023addb4db4fc00625f68b0f84934b9e46b84dc8dab7ef455c1010c3576a0f7250f10adee623b718d13a9ee242" ..
      "9cefde95c7732a568819bc60f282ab37189fab13cc3183da05c0e1fa12ea5f44d7bfe95c24f98a4f504cd2afcfd44232" ..
      "15e8dbb9b4890810aa867ef66c624523ac8583f978b741c800a2535803dc982b09681ac03ff6e02dd4bd44195daa9038" ..
      "bee8d18c9b32bac9e77d607d5acdc69af3e4dd0276d59302f7f423a155f14246fdcd14a4088a03f79a861399d531c86d" ..
      "c5b9ec18a5c2d818ecaa93797efec645601cc3f03e77ef2b2aa632581a032284488b6f5a78b828905d38f01d8d5c37ae" ..
      "f24b57bfabba59aff61af9647c0bb99b07737ea9d178ec639312e09a7eccaf04ddca5b3a43f440d132c525f537e6afcb" ..
      "3ec2ea585e456ed8c631937491b4d728de20a4d9b6e2860a7ffe41c41fc7f0500ab9a528a6ca38d826bcdf47ae5e4c5a" ..
      "83c860da037aeb6615ec9a44fca06de9bb84f6a687f4a872a2199411fa469a8cebb9a0fe7cf31cbdb876812861491b91" ..
      "1788ea832a7b1168a43f49142a31ba9fa26dece9a5d8bfe7b87a08197c05bdd6c388279d04181350440d132403e45ae3" ..
      "f6c5b6bc345e870116fd860c9f98d76049f0f0c1c8d20266225b38a8fc9ed4a8eb72c28247d5752c95c1b5ccc92e5b36" ..
      "0cead86b4b3bea17ea8426d211d4a73072c56abc39080abba6e3d2ee8332c67513f1fe3fb14a8204127113bbe96c3bd6" ..
      "9e4a332fa119af41d9fce6a9099dd538eeb0f605fe2d21d3f4965031c2af69009fe879332a2fea81ef5f0686475179e3" ..
      "15a2785f1e303435aad7e394c9c0dd545ea3216a3db28a836969013244641bab2cdc735ed203371813195b50f2c48a35" ..
      "7cbd99275c4c83600f3a3a00e76fae23b8d5a87bbcf2e18d609277126d618815e4d08cecf01dd82db38913307dfe6dec" ..
      "4487ea65106c6ad84d9d45cc099835106d6c922dd92752e2a1569c3f98c31cca236f8a18f21cd4c8d2f96a20585b05a5" ..
      "2c30ae4ac860568a4518a2267882516e1306b575b09cd8603ae1f0cbeeee67f68009f4f78d0b63fa8147c691969d8828" ..
      "7cec3de67186e13738de04b89109bb56499fc3132440f1c3c8f97030b02e37402c9db2980fb951faf75fdf42fbd94bf6" ..
      "9762107f8fe90720f9f7d1c9caad50ed6a386b117ddfa4a8028f37c703f986f902287a5319b9f75d54856103985f24b1" ..
      "e9ad190f88224666abb178814bd1842d2c11c647fe85c8a28376cdc420b3f340fc1406af7a66fc1ac8227d80b642b3be" ..
      "c4ff72f8d501b2eed214fcda72191ded34acf25989f18d68310acd8165bd727a65f8d0869b866769eea2ef9dbf776a95" ..
      "ce2d24c96701f2751a35344038d561923eac8d252c0d89eddeb3cc11b511b5d2b106cb3255cd7287c2d9d568f92748a9" ..
      "444506a82551d033fc03849eda1201a1fff11ec7eec52c5fe0ba08372e82a4aa41995bc8dd4692e604e5f1f24b2fa44b" ..
      "365dbdcb9a209ec2cc6aefb8d7d029877090c3427e013bb6457719352d4a136588cc1ea127aef220d334b7bdfe068dd7" ..
      "a7f4696264046e29ce8fb4f4291fcbd3cc486a53f040d3f7c9eada4c09c681cab603a3dc7c32d5946494de72c51c4268" ..
      "915e7c1a8820fa83b6c4afa350042c228c3e507b1427d2fa44f785f23f9066ecbb1be11a8578be59a16718b17c2511c5" ..
      "5cb3d4736211b910da9fe75cb6ba967c152073a9b9f0ea005956f0adf63dd1685748dfe28aa58927b1c155522540af56" ..
      "450c2b8f36063e300f4236596303078da24928d57a59ceb372260134f73575910a3146afc2d6de1d9ed5eb474d830c4d" ..
      "98abdeecf9022331c62f3a5c670000000000000000000000000000000000000000000000000000070b0e15191d",
  },
  {
    id = 40,
    passed = false,
    public = "14f5b3d72c97bfc34252aaff44b103ba8b1e7f0bb8fcabe3a34387c67d9c50826296fa631bef913be3a7f1bfa5a32ddf" ..
      "a5e9cfb7832cd6e5ee581dbaad79dd8b0c340a2c3503161a54d0496031a1a231983b65753f64aa4f3485ac7c0dfc47ac" ..
      "ca51a0bdad64a7ba5d2cc73c2b24551e0266e56ee36122c30a38e8a536e8af6374c02d57f632087aa1d5661baf425186" ..
      "468237d14e4d91bce873543233533d95ee14d9c0f675628efa2d073dea97a179e8e95fcb59b18d803b04fae21d01c5c9" ..
      "61be393edae596786df2d04cd76276ef3de6502afc109c2c4dd265aead6e3a2ff7e6aaa23a5f0e445198dbdae5e9a25b" ..
      "ee729a793d5d1ca0df96a102bf4c0dfeee57ba4fba409d8a3712d174c1549007bb34d55296c8394c9f95425bd09833ae" ..
      "41d4a0dfb35457ba32dbadda6520558875cfbc744f4eebcae74e044922fc9bf75a4fed2376f551d9c7928402aed6f033" ..
      "aa2a314271182a0c0e1c5389567a3986179fd801193133ce5d83cf195a0372fad45926be1471d7f3f6f298ea372e2880" ..
      "f234d15acc5a05331d5d6d2f8f1f02473377d4acfe17af472c0bb426c483fd838eeb284ad0d4e18f2b37bacf5dffcbde" ..
      "bdca00074e6424719ecc55a5caae5bf9bc1c8a71c3db1e3983332f0cce43abf5da82cbbfb0e1732c90d575d145816425" ..
      "9eeac154b7dd5071bba804ef5091c29f42a29ebb6a53f09340d42063cea6944ee362b8a98ee3f090d4db9a21a9e27fb0" ..
      "8ec96605c29d4bd84db578905f09c9535281e52a4c73d58dde11ade335e9c4c8e88d03051543b2ef7f70822035da24b8" ..
      "2b701c4dae8e2fc05cac1b669e7608471790abe266c9381bec41626b0cf11a1e4bce8ab65823954a1db91a8f878922a7" ..
      "26ae11bdd27083c894c4adaa9deca1f505c72f3595373d92f36c2cd2ce9b925d37edaa9d6851bb4fbe1cf224bef4ff14" ..
      "813051667d9c9d31ee7e471e270d1f353c259adc9c80ba967b149d031f7ede7981c61580d5b6c968495d4eed698d4a48" ..
      "d056e03b3644bb3aa85395478069316e3a4a046053c68fccb016745e78edb1ce2a9a205b1c6120efb47b1cd1b77e08f6" ..
      "396c79867e1cb4d92e6ff73b9421ce5f547382c87d5646127e71ad865307e326771ec786aa752b6ec4846780a68b8e6d" ..
      "87eb211de600e544d573640e502e0ab6c8d14f9c37b47bbc1213d422e9e7177c943a75c884330bd4cacacd481c470160" ..
      "2ba824727e9ee5431d13498362b385476ee7458b2a0d4cf7e16d8284fd8566bbf694f5d6b2178e7861346024074f8227" ..
      "9cc74e5bd664882480b895cd3e9f4cc7cb8a8abd550b9bf3cac301c089f4d79ee562cc96e15cefb00ae8794e6a987efb" ..
      "415115e9c49da9b4919ff0eeeea22523b8ecafe523b774250386a7f7a4017273e470f01acb09415e57a5352f6b2152b0" ..
      "f6874bb9b5eec4368a44ee1a58abe205535bc26d5cd2e3ede8488b4b9d57affcd00a04452db0dd827076ad9987fc8ac1" ..
      "7938388f86fb4011802cc2f58f16f83063b5eb865dfdaf5c7831813b90064d5bc6d56776c71acab48e79fbbf2747dad4" ..
      "9fcbf9d7f0b64b8e368d099a51d143a2ee7ce8afe31999e9ced865c00b0a4ef343c0296ecb80a5bb122ffd4d4590e2e3" ..
      "999603a858892ebfe6c9e174918cd8d5aa3ccf8ce0bbb8567108361e22fed972f46676153098f7408320b294f0389712" ..
      "70fe962bbce884d2adb076009720dff737c15e05246b31926ff273debd085825904f3e00363e57e1c14b7abf56d5610f" ..
      "bfd5638f374c8802d3780c12467c8b829b24b6a643903dfc6f1f8338a323a0f7cb79d403fe0b2e63c53ddbf27abb8561" ..
      "591c6b6019a3e107f66d26c4b53c2370cea18ca3df52a68da21bf35fb923e297df1cad1c4fbfded4d405a65b380d30d2" ..
      "858fce7ebc6db6ea25d522b6f3f5185b287f047d0343bc214655a2acebde606a31e54cdb4d7a5d38cbe946d51c448196" ..
      "110ce6ebe012d89b455b7023782f5cc9de2ada00d717617032469fd9ed79c034961190d033d21a270025dc185d41e1a6" ..
      "2f0f736c90f47810496b794876a3aa0934d2094dec8f2549d1f11771a187b5ebece6f5a9bcf0958afab96c5756078678" ..
      "59b7f7f8195d6d3184dd09cdb947ce437c00c92fa0da975ae760a3efce5ac3857939198d67dae4dc087aeada197cdc3c" ..
      "775813b7ce600634fc48311f0506f1309a054fabd43348e75e6365d82ad30a70281e027e7408ad56129530f68d405979" ..
      "b60872e84dd0c32935cc24407d8a1eaf300fd731a28c052e25909e5403db423358045bdd06016641757b95de2f1ad040" ..
      "7aebd4fd92ca3afce8752f058abf4ba1e4fdcbf6ed6c2e4fb226b8438de9e7c4a113057cadc22b4302d37f1d1270a51e" ..
      "a764de30a9ea1c2ee4c472eeaacde3d9a130e95752f8fc9929e11f128f4323b2f0a388e45589e1ee870ff492d31340b4" ..
      "4302de437cac2f4320c4df70e371dc830d44a7f220c57d7478a2fa73994df8dc8092cb5b991330df0b248db541fdae41" ..
      "6554c17fba7cd424460c49b809358192d5b3dc0783a62096ff444ca0c9a8cfedd21c394bf10b01f7dcf6427f4e0881e2" ..
      "026317d85bec08d97fc5d8c800f32c9463e3d2919226cebebf571524503e4c18f0bfb2cc8b967535382e01e8828134d0" ..
      "27691df776869912bebc8b6d2c09940ec5a0ceda6f03bb82a6067647c89881f550e55431a2d30da8fff0a92566e0fd73" ..
      "334579f3a8ef2205213fcdee68983cb734895858ba4c2eb288f0845cc0595f11",
    message = "f960cf9ba2d1fdc0731d1176331f9f80c73dc9b7f8e78f2695ead0150c198ebb3ab1b2a07a1e8799e1e001ce5538040c" ..
      "3a6031ee58ad3cab014ab92a6bdea074eb67ae382cd9e0f82c2165359390714e153bf3ad8e7923e9eade795b16b3bb47" ..
      "15945ec68619482e0dbf677b96268a7aa5d0de2626b6094a2e35527407eeb8939cfc5b1d0b171ff3611a6397c3511e3c" ..
      "538149cf47574371b26adda60daa4871572bccb562defcef9f257d6927bcb40cdb5f1f505f0fbe69b2befc0706bf19df" ..
      "838b54785dfa9b72d1a9de06c0f52fae72e465268accfcaba32aaffe51ce997e2c3e5f566b27f04085a91c5cba629362" ..
      "bd4dd6a03d451ee3e2bf9f4e3b211cee0699685457ecfb4885a26ca8afde6a4278eb1f6dbca0179593b743677075e3f1" ..
      "52cb3a24a40b4ddcba924055dbb19a25260fc41e126eb941bd0d60a4c9b6dac5f8475a490490523c0a32db75e1d5a2f3" ..
      "5c0d1d4a3bdb38ac153fb5f748570f9507212a7da4f633435afffa4b1ace807205a8fbd94be2e722c5ff4037d3ac3b04" ..
      "7ef6446148a89b58e7682d22fefeab557788a4845c8e8b4c8372263f4e1aac8722f949c624f7fba92c5867d72e6b95eb" ..
      "3f8e5280345efec8bd68594351c7b04e405b8e93e9ebe4c909d8e25a5749b4ddb67707fe69ece3b08d33b208c104810e" ..
      "b2be20e3484b62468dbb6d170f8cfb6f711b48d3d6620d613fd6df4b31718576f0f1e652b825f8ff4add61774e22876d" ..
      "7fe379467a72009911d909414aad24ee32bb3a96f97b53ea62c345d6fc1f3a49182af9565fb8312a88e0cd0b105bc28f" ..
      "b45d96896ba097783ad8feac9c8979dfe41a9c0d3dd94bc944a63791f38dc36170e26075ff1f63b538362faa8176d1c0" ..
      "71c199d3bc327115d396a8cf55cfae6a8380236d49eba17eed5840afee1e60ed758d61a2f746e2934faa61a09d500e78" ..
      "e51ec9e264464dd363911a9ec6c1bf3437461f644894884d6387b496be040f07f70771ad53973495f1a9368093451b04" ..
      "401fa5ac58057f56cc1c7998db3e7c9911aee3e2c60054dcf3786ac8ea5569dc2090d53b9e20b6dae937aea773270d5b" ..
      "7221d5fd213c95165b43cd0ee0698e7ac4edc0e99aeebbe7ac051e5b16af20c0874a3178cf2ec9e079702a590862df07" ..
      "93c55794e894a5a39aa52ceb1d0f86859dd571c071213f1b81a87e4092558cd8f03b6a9d34be96f80aa2990f494a89f8" ..
      "b0bcaf943ad043fd638b527e8cb04633b57636a60737414c6aac90b41ea2a7d3270bf0d889414e26e271d5760b",
    context = "",
    signature = "a8859d4d3f73683e5d281ed70d55b92188c7948e885e77228724674d61bfcff6da8ecf3b9a563843f8049b1fa6060f10" ..
      "7118f7ea90fdfbe603ddaf9f928c3c39fa91738be4aa0c892e2d125e0ead0b1defeed3a8bd8660bbc48b5f7e5b46c8bd" ..
      "d855b0f739cfebfc5d9adf5f8bcdddd2af2005f86e5145cf6311f2fe97df70f676914c06f88547e760e9017a2511f5f2" ..
      "d5b72b008c42cbf689ccccae8e989bbe026f960aa03029890212d750d727426acc4443b1340edcf3ed0c58be7221a6c3" ..
      "93462b8cc117c047de3e576c30da9523f9a46b0eb71823e3290ce3c169d54e87bcf93d1c7ca652826a45397d7496acfe" ..
      "0268dd23331ab5b18c5da9bc22733ace80aaad23d61aaa675454475d8d9fc980763ccf5ba7535cc41c1f31d8b17ecb57" ..
      "133cb70e75835974df13ef73d7d0d5802e8a9a2a200cbc09730557dd66a873b90779d68f840981c6a1b81ab987b262c5" ..
      "e450dfd3e823ef8bdc0c59bbf4016045ba61a4054c4c01e1d5b4dd573d16d4c613959f53203424297ab7a00158514c83" ..
      "c36c0bab5428e177adf0b15fafb14bbe22fd849c797bc37878448ff0d4d162661a83c65eb440fe1336f3ae5197f21040" ..
      "c7c0671777000fbd3d5eeb89f17ebf0a7011d83c495f5ca538e6f14782c2c8c04e8cc1200f429cc735d78b98cabc6414" ..
      "a7dd2fe57bef91f279b0bf6514c2717a27773668094a24e70b4a5f871e28cc84d9badf97becf3278fc5044a20abb1613" ..
      "15593c278981fbf710bb3e50829156e83509c00013a3a76ef68bcd57559402313d175bc68c5f1b5153e26051e33e5508" ..
      "125815bc7985360f60263ef63f0c83240a22511d93cc34995dd1c9ee5bf05d1cad3ce2c20e04d6e2e78deed857666e77" ..
      "9d67e8400d2724335c5a3ccb0ec036678720d648fa7ddfc5ed5498ca73e028e6fbb49841d7521154365503249329f250" ..
      "6fd1672ff949408e383f5b2d8c75e65415a1bc3ec266561001bb03014d3d09dc8b9b72bb62cac1196faa48ca0f9676cb" ..
      "7215042c694c5502ec6a96cdd45e28c8e0d0e698af84741e08d8ec36b1bacace42675fed5f4c2e781da8364a8ac8ae35" ..
      "1489316a9d429cd6e52ad5b225ba92674156ab4d15ee2c9105e2eec18767ec912f3362cb6c9876def5547c2daf002d9d" ..
      "515b58955a4f1283d634fab3b57173de4f83554b03c2706953dc1de60b8fff8fd90be037c64f5dc140925484bbd771f0" ..
      "487be950b4d523425c86fb69df11fb1fa9bcc08afd6e1bbdcf94aa22fa18f2fc2003010bd5a15d4d8d8803f76cc8ebcc" ..
      "d52a45e5d8fcdbfe929721101bace2cdf6e117edabf8baec0c82c95f5c8652c97a2213d4196ff0fc11de9afea6790d73" ..
      "f4657ba0dce6b6743d35865dec90093ab56af0a43622de0f20b6d40ff32c99aba6b69afa6bcb1a94b8685a5ce2ef9d60" ..
      "6f6a70d8a16cda390d62776387b3b5ae6d82954c5d9aa9213f7af28608ca9a851ede08d9bfab586f9dd325afd7485571" ..
      "e3b305897f5cd970003146908647715848a82f2e0b66e47c05527306b0cd879509e412d427ba146d3778253f2029cfbf" ..
      "9fc4fd3d73a5452326e14987fe2d348896f02e676bdf8ed7060c51e6cd562c7abd8b037193024ffc75e0cf59e2c1dc12" ..
      "af0bd0cb79a605094f9c4b6dc51201015970f2f11e6ba0ac4e30604bb2baf3d33c2d23d2f111fa50e0706ff8a3ac9529" ..
      "769e561278468db61da42f471a4c006e244d393e4ebf1331058e3bb54239e36a6fce3f6fff4645ef42c990c0edbbe09d" ..
      "3347a355d6e56a8127d7dfd3acbe9b11c730383e9adebe9b8bdc6b99f301f9e6f646d4f1937bd79f198e35e3c110ecbf" ..
      "ce15fa28e108eda0e2d038a57cfd5a12bc1c22fcbd7f72c2e0c0c1745be856170fe2fea1b4f93a5464200f576715af72" ..
      "fcb9338a58a56e598dd972f3b9eed920c7b2d2e5c1cbd07837ba032454e452f5b9f4637b8173a1e0e06a31d9c082cf92" ..
      "1194a73aedc108a39c7df3613adeb0eeaf5e9fed0d3d6e5c567e0e154502990e3debc83bc63595421eb43d38828a32f3" ..
      "045ebfc72e9f01b3244ad2572c23900851678423b113baef503e51b06bdc78bf55ef9ccd3b68180962952a0a24f173e3" ..
      "81a59438a2e17333115420a85e2d9cf40610b3f3385e0a7cbe0afc6d4d6e67f8e99bfd7f14cc42ed5bb46a931f9f98b7" ..
      "4f85fd9e29b4223d6a20094e31d68da03917668cd60bc92ab813d9b3484037eb45a6ec80c0c06c3869eaf8b2f86c0f4d" ..
      "eed501c49e9bcbd0f7bb52c589ada834f4ffd0b73a263321c02f48d17f29d72db672b9aa504ac0c9d6ea4f0d86a7f51d" ..
      "1d5c0a6d946bebea06e174b5f0ad5670f03396ac239ee734ea9664011bcaf4debd61e16919114fc49d96b440dcc27fec" ..
      "aa818dcee22a704356a371e69ccd9181461d9a3cc4ca8d1b1f0127492dad2b431e83fa766c55c856ec3b1325a39f4fdd" ..
      "ff94c752713d430031ade8842697a035a469e8ae64b8a3fde5d52005b24b8c1438e3a1c288b70afc10f5ad7e26ac7264" ..
      "a36ec3b7ecfb3b3778ffd2b059fb6d43fbca7d540bbe5c56e45a8dacc5a6de99c089f142b2645463d21f78768bd9fed3" ..
      "35cff0155317c9b9f119271febc3b40e01c2eeaab2466266bb41406571d5ba6769739743014506e549788ebc95e4ec60" ..
      "a23c0364fb37955257b55a8dcab066228f2bd5e769c2ceac224c91225a9211d4147f1897e5646dcf6406ef0e462e69a9" ..
      "e181b971961d09a84b7e6cb1337ea4a5a195c67f6af0a03fb70eb9418bb2c0ab0578b58638f2120d0abfdc6076d9cba7" ..
      "0311242cbf6491e5a56d92a0b19ab7b45f31671ab1581eeace86963eb72be0bed2e4f35ad8bc20e55b818b7e2f0e5f47" ..
      "c830b7cd6084efd3b2f1064c37d0d57de4821c58e32aa62769888e7c51a22b38f187e697deebf44ada82b7d3b4181565" ..
      "3183eb443f74b6c1e067378b57c1c6d6da5201416a3fd18893c096c594f9998cc93666308b3c47826c62410053b56921" ..
      "e672da056ce1d86429e988dfc5be826a269bcd9faedb36fdcbae4a437d79d7845709a05ca0c012165433d4a72c82d90e" ..
      "a42c5b45f9a6a9c09740524af0bdc6b51822ea978d5cd8489b4e4c67a5c8352d867e8564e653da9916d0905275fcb6ca" ..
      "1cdb5d430b4d648744a8a3cbaf35b6d6b96ec2e6a9f6dd9a2bcd60430e0a95b39e3db55078f02b7136a965afb55f39a9" ..
      "d03209e522bdabee96735b8978a1d10157f1f642e34c959c6fe95f85385d8189f9332c5b98c916ebe6262a635761719b" ..
      "106be818f48787c4dc3fd8f85de4c8502697c3342441820768df24decedf5cac2444c9cb4efc8250f31d5090998c5977" ..
      "19f3a07ccb0e15b1aebfbfbc69fafce329f501e0daa7f3529d36416eca365659cf2a0ddcee8846bfc499104bd029a708" ..
      "bede6c5d255a488d57f16a2d6aee28946b671ad62a9612c63d1064aba139d2922d705b56ef997761196be46eb3993abb" ..
      "2d415a74799bd5eccaf7650898797405ae688d7eebb98ce68878057096826026eeb517674d09cffc44e7dfb1cac18bcc" ..
      "312a4efcd3817b19cf76ad1ec1f33119e9070b39c56df1605e6a0a2ce0dc2092db698714413726bb64fceffda836fcb4" ..
      "63077d14d648abf0423f68eee8a3726f4368be45c73db8dc59cd6c8b51e53001a992379db8850a237995994677b833a4" ..
      "b0e4dd8395c85785c87e5a3275eaf0e3fee62dc082fa76aec82760ccf3ed0829dce6451cfe5f1874430a5abd95154429" ..
      "2eda25ef5af877acf45b2bee9a487be850a39df1fd0188029cb0d4be8beedf078fcc59eb9c3f73291075cd817419624d" ..
      "572da9b3f86e99070fcedc9b87c6089c11cf3c38771da3acd1a55e3046ef7467656bf96b383b8ca85cc691748d0379d1" ..
      "29c358d1efcfc7f5406b7ddde3e482e18d56ae1d651497b18607ce23a35a6476034d433d47124a7f9b1d82565e9484e3" ..
      "e2ef17f46ad259ad54c4fde9187282c7012648286dbcc46ae9eadbba8ee4077f00f520325bfa12c6a84dfedbf1e25391" ..
      "956187a929f3405dad3ce264686a2e9a68b4ed6511f1d93f9259438c5e480ca9e216ddd93b26298375564a96e0c67f08" ..
      "809addb90477dddd97a4c8ff94796fd7e0153a51a14810c3713396eaea96ed81fbea6204c49d21b6e63bf55c6477f4ed" ..
      "9c9578a54baf044e51714d1c8219cbef7135bf461340f3d36ffd838283842125714ed5a7456c7b91dd02452a326f7f17" ..
      "f96621269d37961a397c425245350ecac419428e98879e83af568c068d4f5e53db02dd350c63f87f2f08cfcde137bc50" ..
      "47649d2bdffd40e0c512d7eeae34800044de1553ba1d793461fc9b29cd7e56586f353b0f0ff383a4ef6e4c50e80d1214" ..
      "83b9187d25069ddd7725ed09a823ac1b3c7a65e922415ef9690f0395ab4e18180a6060683be4a1c9ad7300cae8ead738" ..
      "5736880e55c017659a5a184c526b49881338c0e2c53c3a7c372befc4edaf24764d2a8ac65fa660970f48c7fb255ab672" ..
      "5f3d207bb9a33823f88a476d41841e8b428dfd1d7a98bceebd781ba84391b35e77d720d3560269512ed6718bccfe51aa" ..
      "22fae907c886f73d7f29f9215cd56b5a7b51ec4e0cbaea32773ba92af0509457021e2667a8bae90a13548baa236d7ba0" ..
      "c2f2f617343b727791bef1f554608dbdbe077093d6e20000000000000000000000000000000000070c131c2127",
  },
}

local function test_an_ml_dsa_seed_expands_to_the_acvp_public_key()
  for _, case in ipairs(mldsa_keygen) do
    local key = assert(Key.secret(case.alg, bytes(case.seed)))
    assert(Codec.hex(Hash.sha256(key.public.bytes)) == case.public_sha256, case.alg)
  end
end

local function test_the_acvp_ml_dsa_65_signatures_verify_or_are_refused_as_nist_says()
  for _, case in ipairs(mldsa_sigver) do
    local verified = raw_sign.mldsa_verify(65, bytes(case.public), bytes(case.message), bytes(case.signature),
      bytes(case.context))
    assert(verified == case.passed, "case " .. tostring(case.id))
  end
  -- Under any other context, the good signature is refused: the context
  -- is signed.
  local good = assert(mldsa_sigver[1])
  assert(good.passed)
  assert(not raw_sign.mldsa_verify(65, bytes(good.public), bytes(good.message), bytes(good.signature)))
end

local function test_an_ml_dsa_key_signs_and_verifies_at_each_level()
  local algs: {Key.Alg} = { "ml-dsa-44", "ml-dsa-65", "ml-dsa-87" }
  for _, alg in ipairs(algs) do
    local key = Key.generate(alg)
    local signature = key:sign("message")
    assert(key.public:verify("message", signature), alg)
    assert(not key.public:verify("massage", signature), alg)
    -- Signing is hedged: a second signature differs, and verifies.
    local again = key:sign("message")
    assert(again ~= signature and key.public:verify("message", again), alg)
    -- The empty context Key signs under is the raw module's default.
    local level = assert(math.tointeger(tonumber(alg:sub(8))))
    assert(raw_sign.mldsa_verify(level, key.public.bytes, "message", signature, ""), alg)
    assert(not raw_sign.mldsa_verify(level, key.public.bytes, "message", signature, "x"), alg)
  end
end

local function test_a_flipped_bit_of_an_ml_dsa_signature_key_or_message_is_refused()
  local key = assert(Key.secret("ml-dsa-65", bytes(assert(mldsa_keygen[2]).seed)))
  local signature = key:sign("message")
  for _, at in ipairs({ 1, 100, #signature }) do
    assert(not key.public:verify("message", flipped(signature, at, 0)), "signature byte " .. tostring(at))
  end
  local changed = assert(Key.public("ml-dsa-65", flipped(key.public.bytes, 1, 0)))
  assert(not changed:verify("message", signature))
  assert(not key.public:verify("messagf", signature))
end

local function test_an_ml_dsa_key_or_signature_of_the_wrong_size_answers_false_or_fails()
  local key = Key.generate("ml-dsa-65")
  local signature = key:sign("message")
  for _, sig in ipairs({ "", signature:sub(1, -2), signature .. "\0", string.rep("s", 100000) }) do
    assert(not key.public:verify("message", sig), "a signature of " .. tostring(#sig) .. " bytes")
  end
  for _, size in ipairs({ 0, 1312, 1951, 1953, 2592 }) do
    local public, why = Key.public("ml-dsa-65", string.rep("k", size))
    assert(public == nil and tostring(why):find("key: an ML-DSA-65 public key's length in bytes is 1952", 1, true) ~= nil,
      tostring(why))
  end
  for _, size in ipairs({ 1952, 3000, 100000 }) do
    assert(not raw_sign.mldsa_verify(44, string.rep("k", size), "message", signature), tostring(size))
  end
  -- A signature under one level does not verify under another.
  local small = Key.generate("ml-dsa-44")
  assert(not raw_sign.mldsa_verify(65, key.public.bytes, "message", small:sign("message")))
end

local function test_an_ml_dsa_seed_of_the_wrong_length_fails_and_bad_arguments_raise()
  for _, seed in ipairs({ "", string.rep("s", 31), string.rep("s", 33), string.rep("s", 4032) }) do
    local key, why = Key.secret("ml-dsa-65", seed)
    assert(key == nil and tostring(why):find("key: an ML-DSA seed is 32 bytes", 1, true) ~= nil, tostring(why))
  end
  local seed = string.rep("s", 32)
  local ok, why = pcall(raw_sign.mldsa_key, 66, seed)
  assert(not ok and tostring(why):find("ML-DSA is 44, 65 or 87", 1, true) ~= nil, tostring(why))
  local signer = raw_sign.mldsa_key(65, seed)
  local signed, trouble = pcall(raw_sign.mldsa, signer, "message", string.rep("c", 256))
  assert(not signed and tostring(trouble):find("at most 255 bytes", 1, true) ~= nil, tostring(trouble))
  assert(#raw_sign.mldsa(signer, "message", string.rep("c", 255)) == 3309)
  local public = raw_sign.mldsa_public(signer)
  local checked, refused = pcall(raw_sign.mldsa_verify, 43, public, "message", "")
  assert(not checked and tostring(refused):find("ML-DSA is 44, 65 or 87", 1, true) ~= nil, tostring(refused))
  local long, past = pcall(raw_sign.mldsa_verify, 65, public, "message", "", string.rep("c", 256))
  assert(not long and tostring(past):find("at most 255 bytes", 1, true) ~= nil, tostring(past))
end

--- NIST ACVP ML-KEM-768 decapsulation case 87: its own decapsulation key and
--- a modified ciphertext, which FIPS 203's implicit rejection answers with
--- the exact secret NIST lists (J(z || c)), not a failure.
local mlkem_rejection <const> = {
  expanded = "F855CA5CB4CAAF08702FD0509B8BA4A06A026BD3599384545D7806A00931E7C8A0A888CC82690DCB684F2E9A6DF7C8BCEF0B" ..
    "6F0F31458DF3BC8F22BC541A50B1C40A6768A896E9AF4B811DBCD615E5706C48A0883A07CB6B4257A760290A76AD39D53532" ..
    "D3B3D71BC931A5C9165A7374EBC9EB4AA6A9FAB7E99481A72B7244275B639C7A73E92D4CCA437BE5A000D2273743C794EB5A" ..
    "4038C836A9202B38544E447F75B75F4021CB56B61EEB6AC8FCA83A0EE2075B90339166A687EBCAE4C9A8BA82AF7DCA855EE0" ..
    "34A8EC8B269466B271C0E6848EAC303ADF5CAA3C3C23FF632F811C8CE557610FF56858C96F9470CBBF70CE8FCA2A6AB15652" ..
    "8C0740515DED866AD43301EFC7542AA72CA366B20AF8C0F4A88AB9D819AFA9710894CC52DA3A0AC62F3C441716354BF98CA9" ..
    "6B50363451841D4CCBCC728336A2B15418838BD09B27F3AEDE18B1B8D320875932FCAC025EF36616D27661D3C435A56EF27B" ..
    "116BB07FB6C375562465075612CADCAD5C2C06B565CF2A9A08F4A700069785CBC18CB8C77F0E200C13105ABD895D05F255F1" ..
    "4B1EA8A94248F3A97356BE14499D125AC86418606B8864E3951D06C40F9A30033D5A329981B6586225E6F69A2F1A9F3A0186" ..
    "CAB0CC9906A75C831D67613DFF563E22B289CF1C9A196B4BEAB7B2F29B701B0889FC130411E95CE4623A8DF96B4D5710B7E9" ..
    "708BD72E3712716936AB1A984D5696194FF10C7838A7EF28B7381497DA948409217544632B9125B0F5A7C91E89A056159DFC" ..
    "106BA446B40D78A45DBA949B642D59C302677C0F1740AE2CF7BE539A5332E6AB06FC04CFA958E4D03EA466777094CCD93232" ..
    "9347A3AC7ACFFE91B64CC7304C30C187BC565450ADE0DCA611E6159F786AA8E6428B6285FF47649C703ADF870ECE0327DFB9" ..
    "731CE7086A702F33E9CD645A784C051E7ED288445CC323B8900CF45370E275C22C5571B290527A73D4FA350F356B2A222791" ..
    "5810FB9B62E716BE7DF87BF22103A426BFB619A8D1A4164C3760EB2C2C6BBA0739B251C0D5CBBB95AB57F750A3BB134AA81E" ..
    "5922B7584625DCF49DEDFA1BB92B58E7786831A95B09A47141266817AB7568492F9CA2952C759E409298CF5A646C9124357B" ..
    "1886D14320C7A10DA38A8F335F269804713065299AA00C44CB9C131811E20229E35E3C3464666A37D1387091A92612F49661" ..
    "C9B966E39CD6C2447A87A114FC1141366EC748B7CA9532690536337B1AC3A79C8E57BCD29B997F918A0F2C66949486FF9CBA" ..
    "68636E4344B034B8326C8C12A766B9097BB4E7396AD8804F6BF4162DB163F0D18EE00A269859143EC9173576CC3031A4C460" ..
    "C92CE85A5562AE1365C82B40365B0BBD87D246A19159D8D49A911AB8D57550FA0C076CB2B4D20A4CDB0B8CA1F0BC6B86C0F9" ..
    "12BEDE030EA9741893527C8B41A54E3C597A6B11D242855DD5401E11310B70AF10B250CB1B5DF712A5D2D02BAE861AD06983" ..
    "2251A8D16CB582FAB817A9836BB0296B4082912AADDD1A847A97312C3A87137C4E35C231B9A023EECC2900B63B0D4061CB23" ..
    "2627D383C7201D7ECA6A9DBAB03EC951F997043135072DCA2EA7003C2E6908A09AC576D644A658060955568FA2173A884996" ..
    "1164A3F12D62923D6EA09107649CBFA2968F95CC1A6B586EBB8439C306F007199A6C852D1492E8B0C9F548643F3386FEBC5F" ..
    "87D8CF867987446C6C60E893801B431FFC74E089A9E0834D2AE57AD1048A0FF8C7501173196848822532BA1CC87D01408FDB" ..
    "8C58F00F490A12BA1BC7F2C299070A798EDB8B3EDC3D2D697D057385A73801D89A9F47986413A92640080417516A6B822C98" ..
    "6400EED13760E94AC12C9C3645AF169C4F2733B30AF2744914A5A1498C68B1B94B616502C34852A16FA3A730DE363E918172" ..
    "CEE579F832497F982E01EB34D98B59213B7F1322B44B1545F782040C68721397436B2681254B213E954FD15ACA9C7078968B" ..
    "0406CBB3D9E4B4DAD1A93AE20DD490358E6CAF55413F1CD00F52E02D13F7892CC7BC8FE14B39A111F776CF0E562730805F2F" ..
    "B22D331A4F36606A88E3AECA1BA634E40C72A3C9F983174DA2261D5517B10CA7B9F5B9E159C8A5915052075EC5F3736D1016" ..
    "237BAADC986D0CF8451E60A30145A9D11A60C80B7932A18D7B292B8EE00ED2667B2F830BE068ABC9D056641C22FD0CB2B238" ..
    "585B008E7FF17912D132550AB2FED37324468834217A9F763CA8AC67F0908CD6D9C9564AA48560ABCEC30AE3A4576D278155" ..
    "33600EE8815437A98A1BB1ED805EEE39349D6BA7C174B1A72A2A3E75B988F8421E006A965835E6E2A5C4B4B5ADF7B5A03899" ..
    "252590484CA72D789C2CBC51645470D9539F2EE03838CB795F8A94D1717A3C22A4DB7A1E58F62E1396AE191814F040BEB767" ..
    "4ADAAC6890372F70F501C6678B9100B0F9390C2A326BF02A2908CB5384057907A44A529172C8213C07572CEB0B827EBB15AB" ..
    "6AA0F138A4D71A869AD2733AA05C13B3AB4F59180396521ED51EE0E121ECB90B7D3C65CEE10BB4EBA6845A00E1105721DC9E" ..
    "90A521CB180BDE53B4948736C77599F8E8963CD831DCC250DA3A69FA6CC145696A471C075EC36807204C4DE12A6CCC970731" ..
    "7595913F31811AA2BC7F9677A9A795661C011003581DBCFA8FCB612826137A664A2CD242887DD543A24844B9601BEA0A9E5D" ..
    "264DC32446A539C9972B503659950504067148B2F8A83ED9B9B4B8A5867C34956EB619E5CB89AB25411A6953E1560A259442" ..
    "CEDCC8FD89CF6EF03006309EFB407AC2095CC8493A14E65F76102A6C91AD7A5013BAE46BEB2A8B1B8A84BC561671641CC4F7" ..
    "552342B142BC26C6BC967DC1260946847D7C1048A57B65B743ADD8096C665E70469B475CC5DCF96ABA29A548902EE90B0B03" ..
    "478C50880066A82E38278D4005A8807B1BFD453B21C69BC3574C97EA104E2B1CEFA1C01E705285D6AE6B811F26E4A3B72052" ..
    "79728FD5746BDCC46C7824202B923846EB1A7AF2AC99059BA816442601C88139575EE2A7AF0093C45B22F08CB481A10513C2" ..
    "5BB05CA36E9276DCB35E7357131D51186D127C35188B7C3659D2B89679B703ECA96056F506242B5070DA97B55AA17A331379" ..
    "3379CAA1CE3582AF2E7B01297246D5543E4F666753038E5C02243012031C19B05AEB566B1B608982C6393B2A13A3944B2125" ..
    "1DE536C2FB49D2B59FB32060AC115CD619316CD3B3AF78698F974686184C8633C576EB32855522AAB32CB0271A67188B8CA9" ..
    "4E380B1B179993C71896223734A285288571EA8A969D75B3FA36B6211D37A1AD3FD11E56B5C11A2F757BD90E79A191EFEAB2" ..
    "11CD75E76433C11F75B19857C0828DAD9B5C3F91F3DFE4448CD0D5F153964A4E404113CDB860571F5D6C2E19775035F1CB2A",
  ciphertext = "6C67E977B03CA97AF2E3F62085080230FF0D3FD40641966236B1CD0C64B28CB987D7D6B3EEE0C79BD1FB181F8788CE12D95F" ..
    "095171119DE95F568ED0DFAC8DC34D2D467F974E0B5C167B100F9BC7A9E97B17A2753609A1400E4E913996D4CAAB42826361" ..
    "3F09978D090611B736E787C7E115F161D4719C1DA3D8E882E51C0AF0CD0E3AAF2740A7E2DF9AB3CBF021D47E94C564948AD7" ..
    "DCCC0E1274854EFC1A1AAB79891F5EF3955F919B37415406DFCDE57E89377D83DB72B4ED2A11AF02B96419A8DB28035B501F" ..
    "57FEE5C1DD8A6766E50489020A642AD98797B3BF67441B5F35581820E2B01FE54FB5AFD043035A9D10149E06D16BBD072476" ..
    "DF6B5E4BCB61DC244F5C16A31EBF0D30704F773D56250A983B098635BC05B377243A6A73BCFA60FE024FA1BA2496057CCD4A" ..
    "8D93FE4469922F10698D8F1D33AE491793D2801DAC9F0041789B1D8E263B202A56575DE0527BB679E7EB49CBAD12C57082F3" ..
    "C88E26033B430CBA3400E55B13D17CC87DE5F712C7AF4B8CC418DA1CD2D5CB705804A088EC63FD30CB35AD7B5628B343D047" ..
    "B3DB105860270B37E3D67E8FCE35FB95E9CA922327F332423270FC810C3C591EA80F8085C797C34DDBC0E89B0572A3FE9B19" ..
    "A42157D1E0F5B299FB886BBD2C67ACDD656682F556EB9B1798E8ECE0446DD64D333B52FCDE776AFF87722669F51E8C7FD3D0" ..
    "06F014C8883E29B236EA960B5BEBDD72D8B7E00D764AADB0815C4B51E228E891C23B4009382FE01D0FB33B4DBA59B0D11A84" ..
    "0EBF3F8017CEF313E41F4A52DEE88DE643788E6232ED909A98F36BECD4D2668743EFCA68C323AB7BF415B56700A3BDA62134" ..
    "6348BAD3F8D244D7290BC3D65B0696A361B6655438699B3B66F73EA33746F162742DB1B8ADB898EBC3D22BFBD6CB62084350" ..
    "32F211E2F6387A120F9E1133DDAC07580A3B07A4EC476816D6E3E9CC74C526E2D7F4993A756E9EE436ED338DF1B74F0A68F8" ..
    "10325389195917AC5F27F5D309C598D54EC4164E26F41194123B877B870407CCDA3F581E91459DCB85F9354AD4F19CDFF3D8" ..
    "DA965A724256CEF4AA2D534470B818FEC752E3F5684AC2C86C0528D274CD8B2571DBC3BC466D87F85069329F0F12F89F1138" ..
    "5A5FE2B4F5F8F91E6A8DFED08A3F62B0F08D9AAF220F06258E8DF754DCF927E38401D802BFDA83DD0457D5D4660C7EF6BC31" ..
    "7151417DDC732B268F125C5C4C26083930ED70DF89387F28E511442CEBCA82E960C56612AADF2E63D1F256E7C5A77A06E9F0" ..
    "2FAC0672AE5072524CB6FA1B9FB533425218AF5BD992609C79FF4CC00095A2336A7CBAF253C8D9FA302B3C2B522C98094936" ..
    "DB2096BF7330FF5B674048A79FC0B7D30F08F5BC973EE050B0DDDAA6CC7F873F262C57525F9A83AE28DAC185A4E5D8B34688" ..
    "0D9087BDE07E7C4203E4B616A30C4A9302600292EBD7C47D9F72A0A520CADEFED0BE19A51B6E7236381282A258610E37B8C9" ..
    "561F725A6A5CB895FCF4A980D447CB858DE207FE542CA75D2965399C7B4EC94DFDC37D449197",
  shared = "41560743CDE4C33804BC96A9FFB50B03FC52C5FC86240E975951496234733037",
}

--- NIST ACVP ML-KEM-768 (FIPS 203), internalProjection of the ACVP-Server's
--- gen-val/json-files: keyGen case 26, encapsulation case 26, decapsulation
--- case 86 (valid; case 87 is above), and encapsulationKeyCheck case
--- 136 (a key whose coefficients are too large). Hex; a SHA-256 stands in for an
--- output too long to print.
local mlkem_keygen <const> = {
  seed = "662F991D44C84D2580DD89393968EC2DDD33B905195C3596EC5293CD714F78CB" ..
    "C843F5583D31B7593C28859DA3A127764D124352B6A7CC5B87D74FFC22894E05",
  public_sha256 = "1d36fae0368a910719b0a7f18524d0c4d4bad9f531a6b83d1b61ad2c37e1b165",
  expanded_sha256 = "c9080ab64d442e821563837d4212f611ee0f7cdeca271e7f9623a4c7dd2c5a6a",
}
local mlkem_encapsulation <const> = {
  public = "018A1FC1E2BD2C86099CA1558111661DFC88832419CBEB09E5353C0D210FE7B8460807938F694247B9AB59F3024108848586" ..
    "AD27E376FC4ABCA36A300463015B470E819ABD6DA451A00CA1A4CA85FDAB1C348B0640C03F64225E475957E515C2091C4C7B" ..
    "7C0307662A734CC9C39A6DBF3085A7A671CBC45E4124560D4B9ACEF99BCBF4364FB59EF725BF7E68C41CC52DDF788AB70C08" ..
    "BCB8723442484BDB4EAD3863A3CCC385C83D466AAC1920A825C1208384059FAC353516CD259CBA5BB13F8052CA89C4C8CF03" ..
    "2906442D623C3FAD02112A176576DC0AF3C2B0F52CB33D69178D09CEBA52A641C87B21338C66F1B0F8C7A39CE46A4C33047F" ..
    "0A5D0F34B3857461DC073E3B4C8E73E453C8E09F9C2B283D349E304C8D1F4A73B45026B8477E217A0BA28669410B913928CC" ..
    "DB03AEFD0C8B4AE5C8C4165E1802C334D68F53F5BFD86AA1EF432E83B8AB34157A27E78237C81BA70C8ED21827FE2849C527" ..
    "1F443218B112B4FEC66095B74A64CBA9A9C07713FCC646025787182D03589E209A5EB671833BEA59F6493FA4643393E34579" ..
    "E88AED44C5BB77C9FD6B8F4E214227F825F8E22135530D94C19EC309509DA094F9B3A9272117617132D0F16C7D78BB56145B" ..
    "3BD26BE33AC68379A4EF81BF348BC6F4F9178C4A85411B5CEBCC02DE10C0DB133B2B64C96154B4CE48BB77ACB130F3005F90" ..
    "810E4A8C02CA81A9178A19D81CD3A120920088B18322962980A0C3767D49A5B29313E8C65875675774F5B34C2A2A03AC2AB1" ..
    "1595EAE43E1D2C3D5FC753DA454CFBCA3601ABA7A130CFF84A6EA82526FDA8C2E267A39E054CE43167E3B7A90B6088646C78" ..
    "6E0A3C0D4A4E0D24279CA857F0539EDE0A2536ACBD1FE25DB105A174BABB2F5B462EF05B4B61818DB60D261A95737B0659C3" ..
    "76D2589F787A1F5187CEA0D44578192829AC8CB9089DD5D95E03388E86600294869A88B8583C49C3013A7A9012997AA31441" ..
    "409A64C611541C3E70B55D28FA83DD4B6D02AB3314724FB2B60B38F5CDB6F647EC067C80697B8BF1B7F0AB8753919D90B249" ..
    "66497D2E46B6952966CFBCA43296BA4ED21514F991AEF705A39A02EFE86D1DC547622C48176716565036FF54923758218EC0" ..
    "872FA0643382A3FE5392CB326B47BCC13D5A16956C93330B44F4345314B5C80ADC00E3427BA3A62B39E5579781591F71925C" ..
    "7BBE246A0AAE119B1865751FEB27D280BD316013002496B9F7929869B308F76CC5590A96F54BB0DAC28A323831A251B2E65D" ..
    "A3415272E91BB03453B71275BEEC997318B08C327248208A9D7BA3D8E94D5F31C1F4F0476DC48AD5473FB6662243D71C9939" ..
    "926D6783F774BD7237188B0B585B4315FA209B2E78980FF8586372CB926A0ED97A018AD1C3E0820ABBB05D97E6CF7F42B160" ..
    "D874E27037163A629D2B1E84851CEE2793720113FAF8B79FA3ABF232448B71CBA6E931120BCEAA1363FB678985A20802BC6F" ..
    "B5A2C846BA1C404CBE0A1B9DA6C482B00A288DF11D47C906AEC63281B170E775BC7555A50F49C8CAE3698BB372A447242AC2" ..
    "2A836CC4519B7B53BA1EC02B583A4320F39A4EE2AC80DA994E989C8C88891C22C720C2E700D8A43D859A1C302B58BA31A8C0" ..
    "E0ABCBBBB57626CB6AEA0F9898C3D99D7754BDAEA7C07B21F23B899DB09539E4A021",
  randomness = "E6FDBF2BFA64BEEAC0FC8B546BDF79004A222E0AA372258F1F403246603258DE",
  ciphertext_sha256 = "bae62bf4f1e6fbdab0942c3fba15d785e21b7eec37d82ed4bfce24baddc91a70",
  shared = "35EF26BA6059871449DB4367B76AAC203869E75362F6E6AF7864AF6E0DE22C88",
}
local mlkem_decapsulation <const> = {
  expanded = "12776FCB35749636668B26CFC7833D6DF343466B50E563BC0BCABD48E153034365F0438001AC92F4085A31679EE414852CD6" ..
    "0C75AC8962C089BD4BAEB2190A69CB687F291849503BE8188DEA36B57BE0A0E3948764CC3117B6114362C65B1A46C64155FD" ..
    "E951469A81EE766195D39BB7B82BAEE8083133CB12333FBE64CDEDFA8CB080C857DBA16D307F4D593E795BA855496A8D5C5A" ..
    "4DE382F3AA444C758B3A239681218F8911A7CBD578E6624ED45BCF0C43520960A3254A343B1C38A1063F3DB546A716C6481B" ..
    "CFE66C3C0F061363369869B06EF661B283F421DC937236946011AA10B2E61403081179970A94BA4BE36386EF48A7E879B8CF" ..
    "F938A95993D0E81B3606438190690E2B17EBC463471B1A8B593FCA540E56E22BD1057588F1266948514CD3966B5B4F80832B" ..
    "121729E9E3C989E142D3750E296532E6273AF8E16F286CBE4B129980CA32A6710519FBBD89C318E3043BA79125D8BC0C34E9" ..
    "7BEA35B92A28B802A6B07F54535491B5AC1458F088A779750A0F2C1C1745CF865515080B46FA6A71F054C73A538D2F8BCD45" ..
    "3496FFEB4F5576383547B20431CDBEC9C0A699B3EFB818B665B0CAC6BA3F9B19FB886EF8037FF9C87725C5980AE5A257F9C7" ..
    "BDC8C418C28ABF50986E1083DCABCFDF855AE58241CCC88253D40F9E6786D3C195D339AF9243017D0739D3526A874B62C6F0" ..
    "1F505388284B5E8E3C75527ACD7CBC3FF9E6951CAB307CE307AED14D8A2132620085EA46C48B66266026862EC970468B1673" ..
    "962722B100D13297614B18390B3994C061A0721D53366B6A079641962985091D58B49300BD91E0306A562BC2122B21F7F4CF" ..
    "FA847844F354011BB51E1563999BC50ED8AC19815008960F21563EF4C5C200AB392C10282AD967B43837856C89EB7812BF4A" ..
    "56D63CAAA75252B854CF60482B9575123F617301F78226D642AF06A9D5D73001BAC703E7238EE3AA57949DCFDA0BA7575E14" ..
    "A39CCFA5351617C3DAB9A0464785A8A69D0DCCC479AA5CCDD4A77CCAC909342970E4628EB0BBF69B34FB91A0E2F168293B0E" ..
    "6786648D77A8E34A50BD0162BC59AF7F062CF08AC7F131948B34597D176FF2FC2EB4192498A0381E02A90C133C32CABDAEF6" ..
    "B9BAC8562F69C7CB03CE9F4B18E6AB5CF6F19017465A4A2C4758C96D10927BDD8A4CCA43079DB6CABD87C0EBBA1682B7C424" ..
    "2323FBE46A4E366A495BC1B5F0AA4222C78E78B5C3209F038C9C37858276A3CDCF2952461760790777D5855AB8D4579532AE" ..
    "647A1A39EC038AB1A090B9CE77F530E4974553CA3B2ACB8D489558AF490D6654C77739B6F48857008378F89CC5364B6260F3" ..
    "15F3D76E43D03EF322C68D4989DE78096C90A2364166DC6C8A4C98B1E051959C69CA3AAA3953817326E7045DC61F66AB0C41" ..
    "9ABDBC444FF6C72C6D3072CA3AA1412205633524D4A3701FC40477009CC82381419151B6B623ED345F17225FBE355B1C7014" ..
    "4F971C39D3CA0FE97D74368D1E817F904214361684564C05F32571AE213CAA3577E07248DE758FB9016D7A32908E015E2C8C" ..
    "5A3F07B48AC8389F3B39E2CA54761550B5035216E377F3F634DAB414F48612196266D3427C88E8687BE4410251A42C28749A" ..
    "653E1C577F6808693936C26D4131AE009B95D050841756B1A23A0D4155CC05C5B6041F61B54AE1E58075EC899BC93B7772B9" ..
    "C70A1B61A1B1061BCAE2922898A46BAD93628F01B4CDAABA8BB5258F06A9EF0ABEA0B7857C2A72B3952EC32841033AAAE793" ..
    "0C9766533024BBF554304E93A5209B8D03914283A450FE275EE4BCA7D301628303761A9253BBD40D4AE3ADD4763DE49AA18A" ..
    "16B29840664BB31B1117899FC3564783C348D28A15597F84344BC3D6A3A7B8A71298472ABA9A3E07199814804554273E017F" ..
    "A089B61E575067AB9A78617DD7304450E1A975A4895F904C0D76100E64589152426AABA169B3654A156E2D32A46C63987347" ..
    "06DF68BBA254C295172D69B921645B999E5352F2E260DBDA165BDC290AF998964B97CFB23F7C2CC91E0A098507CCED6B4605" ..
    "8C2F111071F9F16226D3648FA3234B2C2A8E97038D5AA3B716189471A95A046D9059239DFAAA1CEBA7C7909FC77641DDB2AE" ..
    "574B1B29F7B9258C0A3D632CFB11B52267BAF4AC6A64608DC84B6ECE9B5E8AF9B3B00C451D29A7B4B5B5B5284F38EA304082" ..
    "55EAD83F23F3A3BA3895E3E59CE5907C9D646339D9804FF883AF588CD5480E37F619BE0064FE83AC707323B37A4F7570C08E" ..
    "074B18669C96DA2E841A960FB435F82853E7745A3406335518353EA13455128A51011717CA9CD9F29E40344DB085437E151F" ..
    "FF72A8C0B70AF866B6CA309E90ABC4D9008939740C163941CAC8AD209269EC9C0C9027C8399C254DF10B3BB625EEDB269B26" ..
    "79F1705AD34BA8B7E8C5C53987A749358FF64F25807F637B4C420A58D71300A9636880D9A35C7B4C9D08AD40691000F570DD" ..
    "B48B9B25C1D6A7872CCA8AFCAA0BAD776127E0CE1DF111FC80C369E2AA57B4AE43CC7FDBEA960980958AF15811F8C0EB8880" ..
    "B7844CDFA16228298E6CEC727988580165203E63A7EF7C83ADE1C9D3FC7753A423882CB6CD6A2C0DB1CB2AF30E93AB7D1A0A" ..
    "336542A97B06A349A37F9A2A1B77B58D40C83D693A15A480B296B606861093DB905C5D960CAE4AAD6E251643292C4430AEAE" ..
    "3A1C56F16A81F9C4EA4AA6CCF58C8490AE6488087EB17ACD71B9C7D4C17276C964E47DD6A74FA33B0B48433E009B3327720D" ..
    "EFF537E800B5C7A09D3A647982237EF71880FD9A8F57D7684CE52F96516A2228847B5837EAD55C6A6671C0240F13508CFCA4" ..
    "B63229872AE2BB77245FA7F20BC7285543E0C2A0CC686BA95BC5F2BAFC604B8533A0992B8FF9C90CC051679FA79D3FC18FB8" ..
    "766B4B6AC8F936AAEBDB6B74D4200A41A1C4649580E5AA7F8B86633642E49B1C14A550C9A7BF8BF2CE0BF03347DA106C9709" ..
    "74EC4FDF995A411284F6FA6C51F196F6AB9D4CF3946C7ABAA57873DAF29B1D226E9E51B984B2A9E352441E2CA0C5A2087E70" ..
    "3933B4A5B7D728D11CCBED649BC8F52ADE00AFF0E107B836C9C3B8B1A01C1357100FCD57B0CC352B921986EE82C1CC115926" ..
    "B47C3CD2AC45F8536D43AF299C029DB74ADED39E9E0A7759AACD4B656B91402A38313F916960C1BB3774459CD8EB9FD69C3A" ..
    "EF3238D317AAB040C01A56651FF9BE1585878CC00ED5A0BB80B117CE29C94E835C24505F85816693FB03F010ABA77665DC20" ..
    "AFC08B95E10E206378059EFF82B7A593FB892A46429FC1451E29CE010B5DD3F5403B408990522F7CFA4F35E38548D027759E" ..
    "E18343CDD47CF159B2BADD1FC06E776BBB2BB5C433C2296402DEA89F1B050FA8FF01D2D7FF24EFBC7036CC015C5810443353",
  valid = "889E8A918B50D0AC92AB75B86D1C9BB527F8996D6010133907B6A5A7AB4E12BE0EC454F503DFAE5F587FBAB550984CE4D056" ..
    "B8B8D0574BDF9AD1656F8045FA31CBAE0D33C7E2E9FCB98105D6A2DEBD57126873D8EEC5E51F366A8645F2D690E555A8D65E" ..
    "E7657F02E856ADF931F3BEF4DC543B6DF0DD3DBE780E6D59D4E4DA4D06366FC3ABCC92E169B8AF8EC735F457AC199B9564AD" ..
    "77667E32C7B6653E039B2C7B022488C58AAFC6D8920376DC2792E36E18AA28BA68487E9287B883A995A0B12F1D2FEF1E0798" ..
    "64E834D2214D422853FB96A7F87CC72298F60F267E6C05076AE67F36493033C457D624E888DF8B7BA6159D682C5012C61DD6" ..
    "3C3CF2A04F0CEB5040C5316C4EA0ACC55BBA6A25E4FCE16B546C47FF7050D691C824C4492E9DE6FBF65F38058CB8123B9890" ..
    "8A93605B5E624BDD02C983D911E9FA397109998477EC29207DA724101BBC2C240CA1F72246FDCABFBB9491F4EFE64E30693E" ..
    "16AB4516BA1A603FC335FA30B5AEB66D0485AD9C980F3011A3C411319F35F4060ECC3686534DB9C66DAA4F2368920185E63C" ..
    "6A40773902DBF19E1AB57EC3A63B048F744D128B3D90623D619BF3A8FD00FF13ED1B8C26964E5533C4FE38486A9B03573559" ..
    "1F4F9AFA9700772BF30320E9F6360150EF71BDCC997CD82084DEBC26E32990512C82D7F65839695F5395A1D25CE543022E65" ..
    "B376DF36759EDA0F81129A6BC1387EA4FE2379B8DA56B6A44D53A859FBD2BAB8DD3BEF50A49A28F1668B053983D727BD744C" ..
    "07E008E9130FB426B9DC9CD34CE9A04CDBDAA5FE0E463575155E2D0342397F97BF1202C3D79264BCDDD0E2922B4ADC617166" ..
    "9CD6F9ED973AC7F42A68FC250E278D6B55F70820921CF3B3C0D4954C0E8781E69F8AF1D351676701946492C205EE65287FD6" ..
    "69D4B8924B99AB7C7DA77449BAB7F14015540D9D594026E779B8209F84357099C0198A0056C2D950F1E1902C7D51566368E9" ..
    "77BE47B387D35D1A3A75D7D23F434C59C229246A64FF97F55792A37B70827F77226E7FCAEF7AFFCDEC44DCC4C44979DA47BB" ..
    "CB86A26A8B79E7736FC64A0A9F4EA46FECA753E904FA55D55C55E586E2754F83E8A4388758E6E35AB77D0131797450FEAF7D" ..
    "0164FBBA81175CF75486F0F65B7482BE1FDCCFBB8315F319BFE35AF822A9DF460063308C6BDEC6AABDDF07108D4C61686560" ..
    "8F994626B110818091E2E0EB69997461AEED4E2D57BCC02093127D1A7320DF9873377F572E7BA23EB5516607C4052168243B" ..
    "80A4FE2F06C1A3915C33ECC4284FF695664E32EF10BA109E84DF495C6615316F1784C75948528129CF54E150A3A2EE67117B" ..
    "126C21B7402526DF2C2D2BDB27F301CC85B138EDE87F28014D6101FAF9689A51F0621A1B6A597C4048D5F4489BF237E0C712" ..
    "6FCD0DF096036D1995EB9B8404AD304B7DC45F36AB8B1AA376F0A8423CDEF848188E4CDD75D5EA219D9B58D93CF6F4E5C275" ..
    "020B7930A86F71807CF624CFD066DD27EB0AA42F7554E8B21BDAA2D02D319DE2A45BD90CE5D1",
  valid_shared = "B7B86CECD1B330E902FA7F1B444D128AD918270B188C8444D84FFA2C0D72B936",
}
local mlkem_bad_public <const> = "02CD7F23DB2C74269465E32EF2442EC7FC3E8CF67C15F33FAC6C75D3963812ABA528D0852E327A12826819F69EC75B8F6EF7" ..
  "353EEB9D1493A12021243F71309DD589AE04743EE213A4638F9C4167994144E2107E7DC35125264423F278DBB257EB309B8C" ..
  "6CC40904B25114AE78D347E15B7E0EC020DAC4081CA29A84704B9E005AA74506E47716F9B6B18AE7241B603748D5B1C06A92" ..
  "2F0BD04B909DA54549929414E687A2403BC58E2B934E3B2BF40A1092EC2A6A2C4BDE1573BD60727641AF9EB270A0AC22A6B3" ..
  "91DCB45251980AECC76DE9DCCA91E0BC795782CD8246BFB743653607CED104754384A0381CF846501112B01AD7B8A562BCC1" ..
  "4874217AB6C69159A0BA8C41ACB50B9A0414F61E42F1868A7BADFAB7A4F2F6407988B368B6928213A78B66B5E9E087FD230E" ..
  "4070AE59321249827C4D88B47EC0A4E2C39552B6B9613C3C19895B67F15505A18119B05366368F07C152D3551AFF9442A81A" ..
  "2F01C39B2DAC0B0FEA04DE596232D45E77D706E209B27E3525066A1A43153F5C5AC5FD20140BE0BCC1280C1AF7AA2C4A4F23" ..
  "9A61B2F47D3131583790BEC698CEC0239E345396BA40B3C5F25D4F2AAFB40C0A94EB058BF4335B8B68ADC469B5B2A3D9558F" ..
  "E08439607C317911BDE005B4B65685EBD28F596044C53A799D0667C9D65096C5B806672C7B765C5313510E34607C7004A7CA" ..
  "1DBC51166A9B4DC6A9257845394A105321D61533A565A25C8FB30200CA816E8B05181860CC74F619FCF0200AC852BC78A8B8" ..
  "4BA0E9075E2C8853496A4A22A3B0FEE6882EA586605244BC8A1F0A7213A9277D3F848B0077783654C9014260107B0DF7A5C8" ..
  "6888C2EAE59EF4917538BB1F7640C7D53795FBA249587A964D094F1ACC48852C28D746722CA75DB8DA8611A26739A2C433BC" ..
  "3B4F130F58CAB189A5122C8C6AF67CCBEB2554CBA7AA265C8CA85C485BF434BF1A861FD37B73E9CDF2BC3487740D9A021399" ..
  "57852CCB327B932A8A965A1D164AB2A44C56A117A9516F14AB41E067AFA57367E0DC6B8BBA9C8AA446CF0940FCBA77C19741" ..
  "AA94C461AA2913E2AEFE86AB3DAC595F343E279A78842139EA431B652931ECD35183E9BDE6F3C348963430BB73107815DCC2" ..
  "93BBB7755B40CFC504AC383BA892269B3AD78C965A4BDEF0940C5A0E5C88A7D0E4365BBBCEDE395B1D5B8FC41026B211346C" ..
  "BAB6F416B263B54E12A5759FFB901E441DF794AB7368C4FB07C6CD0C5351CA94177C8EA025A88175162D1C3232804B97F932" ..
  "5C487B14C753F23238A2D44611A89E44E16EB39A3FE0F3787831A40EC6B6B3D0134D4773A7F484BBD8849CE2AB95F01EC555" ..
  "1DBFD11384CB0A2A4B0495804F38691A07F85BCCE148CB64877136CBD34994EBEC4376504619146454B9B4F0758C9AA174F0" ..
  "04BCF0DB59DA2A0AD115AC71D68E171A6D1DC6370C8622D8063653E4190F6090642C4FEA433B11893584C57D86AB40D89778" ..
  "069B41BD6A912F9B82B45A3228B740447216071903CA57ACF8322CA38C7A148CB50E6661DE3BAB27D086C8B982B9C78B8A3B" ..
  "654BF70DDED675FAEBA73FC563A94402921B428A2A7CF848754850178A64194FA9B4DADB8CBFD79C03476DD72A9A467729AE" ..
  "8CA2135B9A4393B131D8E029FF9351C170C24E75D2FF2D80A1EE6A3475136361E1AA"

--- The ACVP keyGen seed d || z expands to NIST's encapsulation key and
--- decapsulation key, through Key.secret and the raw module alike.
local function test_the_acvp_ml_kem_768_key_expands_as_nist_says()
  local key = assert(Key.secret("ml-kem-768", bytes(mlkem_keygen.seed)))
  assert(Hash.hex_sha256(key.public.bytes) == mlkem_keygen.public_sha256, Hash.hex_sha256(key.public.bytes))
  assert(Hash.hex_sha256(raw_cipher.mlkem_expanded(bytes(mlkem_keygen.seed))) == mlkem_keygen.expanded_sha256)
end

--- Encapsulation to NIST's key with NIST's randomness m gives NIST's
--- ciphertext and secret.
local function test_the_acvp_ml_kem_768_encapsulation_gives_nists_ciphertext()
  local ciphertext, shared = raw_cipher.mlkem_encapsulate(bytes(mlkem_encapsulation.public),
    bytes(mlkem_encapsulation.randomness))
  assert(ciphertext ~= nil and #ciphertext == 1088, tostring(shared))
  assert(Hash.hex_sha256(ciphertext) == mlkem_encapsulation.ciphertext_sha256)
  assert(Codec.hex(shared):upper() == mlkem_encapsulation.shared:upper(), Codec.hex(shared))
end

--- Decapsulation under NIST's expanded key gives NIST's secret; a
--- ciphertext with one bit flipped gives another, not a failure (FIPS
--- 203's implicit rejection), and one of the wrong size fails.
local function test_the_acvp_ml_kem_768_decapsulation_gives_nists_secret()
  local expanded, valid = bytes(mlkem_decapsulation.expanded), bytes(mlkem_decapsulation.valid)
  local shared = assert(raw_cipher.mlkem_decapsulate_expanded(expanded, valid))
  assert(Codec.hex(shared):upper() == mlkem_decapsulation.valid_shared:upper(), Codec.hex(shared))
  local flipped_one = string.char(valid:byte(1)! ~ 1) .. valid:sub(2)
  local other = assert(raw_cipher.mlkem_decapsulate_expanded(expanded, flipped_one))
  assert(#other == 32 and other ~= shared, "a modified ciphertext gives another secret")
  local short, why = raw_cipher.mlkem_decapsulate_expanded(expanded, valid:sub(2))
  assert(short == nil and tostring(why):find("1088 bytes", 1, true) ~= nil, tostring(why))
end

--- NIST's case 87: a modified ciphertext under its own key gives the exact
--- secret FIPS 203's implicit rejection derives, which NIST lists.
local function test_the_acvp_ml_kem_768_implicit_rejection_gives_nists_secret()
  local shared = assert(raw_cipher.mlkem_decapsulate_expanded(bytes(mlkem_rejection.expanded),
    bytes(mlkem_rejection.ciphertext)))
  assert(Codec.hex(shared):upper() == mlkem_rejection.shared:upper(), Codec.hex(shared))
end

--- A public key whose coefficients are out of range, as NIST's
--- encapsulationKeyCheck case gives one, is refused by Key.public and by
--- encapsulation; a key of the wrong size too.
local function test_an_ml_kem_768_public_key_nist_refuses_is_refused()
  local bad = bytes(mlkem_bad_public)
  local key, why = Key.public("ml-kem-768", bad)
  assert(key == nil and tostring(why):find("FIPS 203", 1, true) ~= nil, tostring(why))
  local ciphertext, trouble = raw_cipher.mlkem_encapsulate(bad)
  assert(ciphertext == nil and trouble.message ~= "", tostring(trouble))
  local short, short_why = Key.public("ml-kem-768", bad:sub(2))
  assert(short == nil and tostring(short_why):find("1184", 1, true) ~= nil, tostring(short_why))
end

--- RFC 9935 Appendix C's ML-KEM-768 private key in seed form, of the
--- seed 00 01 .. 3f, as lamps-wg/kyber-certificates example/
--- ML-KEM-768-seed.priv holds it.
local RFC_9935_SEED_PEM <const> = "-----BEGIN PRIVATE KEY-----\n" ..
  "MFQCAQAwCwYJYIZIAWUDBAQCBEKAQAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZ\n" ..
  "GhscHR4fICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8=\n" ..
  "-----END PRIVATE KEY-----\n"

--- The SHA-256 of the same appendix's ML-KEM-768 public key PEM
--- (example/ML-KEM-768.pub) and of its private key PEM in the form
--- that holds both seed and expanded key (example/ML-KEM-768-both.priv).
local RFC_9935_PUBLIC_PEM_SHA256 <const> = "990d18361a0c4d15d3f1fab8580b979867b082f5572fdf554452f189e0ccda15"
local RFC_9935_BOTH_PEM_SHA256 <const> = "4e8c07f6ea2f70f5c8f866be1f9aaf35bf148f0ff45ed79768dabea2a4c5ba99"

--- RFC 9935's example key reads back, writes the same PEM byte for byte,
--- and its public key and the both form of its private key are the
--- appendix's bytes.
local function test_the_rfc_9935_example_key_is_byte_exact()
  local key = assert(Key.decode(RFC_9935_SEED_PEM))
  local seed: mut {string} = {}
  for i = 0, 63 do
    seed[#seed + 1] = string.char(i)
  end
  assert(key.alg == "ml-kem-768" and key.secret == table.concat(seed))
  assert(key:pem() == RFC_9935_SEED_PEM, key:pem())
  local public = Der.pem("PUBLIC KEY", key.public:spki())
  assert(Hash.hex_sha256(public) == RFC_9935_PUBLIC_PEM_SHA256, public)
  local oid = Der.oid("2.16.840.1.101.3.4.4.2")
  local both = Der.pem("PRIVATE KEY", Der.sequence(Der.unsigned("\0"), Der.sequence(oid),
    Der.element(0x04, Der.sequence(Der.element(0x04, key.secret),
      Der.element(0x04, raw_cipher.mlkem_expanded(key.secret))))))
  assert(Hash.hex_sha256(both) == RFC_9935_BOTH_PEM_SHA256, Hash.hex_sha256(both))
  assert(assert(Key.decode(both)).secret == key.secret)
end
