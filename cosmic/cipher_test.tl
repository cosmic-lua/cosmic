--- Proves the authenticated encryption the core exposes against the
--- vectors of RFC 8439, and that a sealed message any bit of which
--- differs is refused. Proves a channel's nonces against what Python's
--- `cryptography` seals under nonces built by hand, and that it opens
--- each message once, in order, and stops before a count wraps.

local Cipher = require("cosmic.cipher")
local Codec = require("cosmic.codec")
local Test = require("cosmic.test")
local Bench = require("cosmic.bench")
local Rand = require("cosmic.rand")
local raw = require("internal.cosmic.cipher")
local CryptoFixture = require("internal.build.crypto_fixture")

local function unhex(hex: string): string
  return (assert(Codec.unhex(hex)))
end

local flipped = CryptoFixture.flipped

--- Asserts that `sealed` does not open, and that the refusal says why.
local function refused(key: string, nonce: string, sealed: string, aad: string?, what: string)
  local plaintext, why = Cipher.open("chacha20-poly1305", key, nonce, sealed, aad)
  assert(plaintext == nil, what .. " opened")
  assert(why.message ~= "", what .. " was refused without a reason")
end

local record Sealed
  key: string
  nonce: string
  aad: string
  plaintext: string
  sealed: string
end

-- RFC 8439 section 2.8.2.
local sunscreen: Sealed = {
  key = unhex("808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f"),
  nonce = unhex("070000004041424344454647"),
  aad = unhex("50515253c0c1c2c3c4c5c6c7"),
  plaintext = "Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, " ..
    "sunscreen would be it.",
  sealed = unhex("d31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee62d6" ..
      "3dbea45e8ca9671282fafb69da92728b1a71de0a9e060b2905d6a5b67ecd3b36" ..
      "92ddbd7f2d778b8c9803aee328091b58fab324e4fad675945585808b4831d7bc" ..
      "3ff4def08e4b7a9de576d26586cec64b6116" ..
      "1ae10b594f09e26a7e902ecbd0600691"),
}

local function test_seal_matches_rfc_8439_section_2_8_2()
  local v = sunscreen
  local sealed = Cipher.seal("chacha20-poly1305", v.key, v.nonce, v.plaintext, v.aad)
  assert(Codec.hex(sealed) == Codec.hex(v.sealed))
  assert(#sealed == #v.plaintext + Cipher.tag_length)
end

local function test_open_matches_rfc_8439_section_2_8_2()
  local v = sunscreen
  local plaintext, why = Cipher.open("chacha20-poly1305", v.key, v.nonce, v.sealed, v.aad)
  assert(plaintext == v.plaintext, tostring(why))
  assert(why == nil)
end

local function test_open_matches_rfc_8439_appendix_a_5()
  local key = unhex("1c9240a5eb55d38af333888604f6b5f0473917c1402b80099dca5cbc207075c0")
  local nonce = unhex("000000000102030405060708")
  local aad = unhex("f33388860000000000004e91")
  local sealed = unhex("64a0861575861af460f062c79be643bd5e805cfd345cf389f108670ac76c8cb2" ..
      "4c6cfc18755d43eea09ee94e382d26b0bdb7b73c321b0100d4f03b7f355894cf" ..
      "332f830e710b97ce98c8a84abd0b948114ad176e008d33bd60f982b1ff37c855" ..
      "9797a06ef4f0ef61c186324e2b3506383606907b6a7c02b0f9f6157b53c867e4" ..
      "b9166c767b804d46a59b5216cde7a4e99040c5a40433225ee282a1b0a06c523e" ..
      "af4534d7f83fa1155b0047718cbc546a0d072b04b3564eea1b422273f548271a" ..
      "0bb2316053fa76991955ebd63159434ecebb4e466dae5a1073a6727627097a10" ..
      "49e617d91d361094fa68f0ff77987130305beaba2eda04df997b714d6c6f2c29" ..
      "a6ad5cb4022b02709b" ..
      "eead9d67890cbb22392336fea1851f38")
  local plaintext, why = Cipher.open("chacha20-poly1305", key, nonce, sealed, aad)
  assert(plaintext == "Internet-Drafts are draft documents valid for a maximum of six months and may be " ..
      "updated, replaced, or obsoleted by other documents at any time. It is inappropriate to use " ..
      "Internet-Drafts as reference material or to cite them other than as /\u{201c}work in progress./\u{201d}", why)
end

local function test_an_empty_plaintext_seals_to_its_tag_alone()
  local v = sunscreen
  local sealed = Cipher.seal("chacha20-poly1305", v.key, v.nonce, "")
  assert(Codec.hex(sealed) == "a0784d7a4716f3feb4f64e7f4b39bf04")
  local plaintext, why = Cipher.open("chacha20-poly1305", v.key, v.nonce, sealed)
  assert(plaintext == "", why)
end

local function test_an_absent_aad_is_an_empty_one()
  local v = sunscreen
  local absent = Cipher.seal("chacha20-poly1305", v.key, v.nonce, "message")
  assert(absent == Cipher.seal("chacha20-poly1305", v.key, v.nonce, "message", ""))
  assert(absent ~= Cipher.seal("chacha20-poly1305", v.key, v.nonce, "message", "\0"))
  assert(Cipher.open("chacha20-poly1305", v.key, v.nonce, absent, "") == "message")
  assert(Cipher.open("chacha20-poly1305", v.key, v.nonce, Cipher.seal("chacha20-poly1305", v.key, v.nonce, "message", "")) ==
      "message")
end

--- A message whose every input is short enough to try each bit of: one
--- inverted anywhere in the ciphertext, the tag, the aad, the nonce or
--- the key must refuse the whole message.
local function test_open_refuses_every_single_bit_flip()
  local v = sunscreen
  local sealed = Cipher.seal("chacha20-poly1305", v.key, v.nonce, "a secret", v.aad)
  assert(Cipher.open("chacha20-poly1305", v.key, v.nonce, sealed, v.aad) == "a secret")
  for bit = 0, #sealed * 8 - 1 do
    refused(v.key, v.nonce, flipped(sealed, bit), v.aad, "sealed bit " .. tostring(bit))
  end
  for bit = 0, #v.aad * 8 - 1 do
    refused(v.key, v.nonce, sealed, flipped(v.aad, bit), "aad bit " .. tostring(bit))
  end
  for bit = 0, #v.nonce * 8 - 1 do
    refused(v.key, flipped(v.nonce, bit), sealed, v.aad, "nonce bit " .. tostring(bit))
  end
  for bit = 0, #v.key * 8 - 1 do
    refused(flipped(v.key, bit), v.nonce, sealed, v.aad, "key bit " .. tostring(bit))
  end
  refused(v.key, v.nonce, sealed, nil, "a missing aad")
  refused(v.key, v.nonce, sealed .. "\0", v.aad, "a longer message")
  refused(v.key, v.nonce, sealed:sub(1, -2), v.aad, "a shorter message")
end

local function test_open_refuses_what_is_shorter_than_a_tag()
  local v = sunscreen
  for length = 0, Cipher.tag_length - 1 do
    refused(v.key, v.nonce, string.rep("\0", length), nil, tostring(length) .. " bytes")
  end
end

--- ChaCha20 works in blocks of 64 bytes and Poly1305 in 16: the lengths
--- either side of a block, and a message of many.
local function test_messages_around_a_block_round_trip()
  local v = sunscreen
  local bytes: mut {string} = {}
  for i = 1, 4096 do
    bytes[i] = string.char((i * 7 + i // 256) % 256)
  end
  local long = table.concat(bytes)
  for _, length in ipairs({ 0, 1, 15, 16, 17, 63, 64, 65, 4096 }) do
    local message = long:sub(1, length)
    local sealed = Cipher.seal("chacha20-poly1305", v.key, v.nonce, message, v.aad)
    assert(#sealed == length + Cipher.tag_length, tostring(length))
    assert(length == 0 or sealed:sub(1, length) ~= message, tostring(length) .. " bytes were not encrypted")
    local opened, why = Cipher.open("chacha20-poly1305", v.key, v.nonce, sealed, v.aad)
    assert(opened == message, tostring(length) .. ": " .. tostring(why))
  end
end

local function test_seal_and_open_raise_on_a_key_or_nonce_of_another_length()
  local v = sunscreen
  local sealed = Cipher.seal("chacha20-poly1305", v.key, v.nonce, "message")
  for _, key in ipairs({ "", v.key:sub(1, 31), v.key .. "\0", v.key:sub(1, 16) }) do
    Test.raises(function() Cipher.seal("chacha20-poly1305", key, v.nonce, "message") end, "key")
    Test.raises(function() local _, _ = Cipher.open("chacha20-poly1305", key, v.nonce, sealed) end, "key")
  end
  for _, nonce in ipairs({ "", v.nonce:sub(1, 11), v.nonce .. "\0", v.nonce:sub(1, 8) }) do
    Test.raises(function() Cipher.seal("chacha20-poly1305", v.key, nonce, "message") end, "nonce")
    Test.raises(function() local _, _ = Cipher.open("chacha20-poly1305", v.key, nonce, sealed) end, "nonce")
  end
end

local function test_the_lengths_are_the_algorithms()
  assert(Cipher.key_length == 32 and Cipher.nonce_length == 12 and Cipher.tag_length == 16)
end

--- Two keys no test's vector shares: bytes 0 to 31 and 32 to 63.
local function channel_keys(): string, string
  local bytes: mut {string} = {}
  for i = 1, 64 do
    bytes[i] = string.char(i - 1)
  end
  local all = table.concat(bytes)
  return all:sub(1, 32), all:sub(33)
end

--- The two ends of one session.
local function ends(options?: Cipher.ChannelOptions): Cipher.Channel, Cipher.Channel
  local a_to_b, b_to_a = channel_keys()
  return Cipher.channel(a_to_b, b_to_a, options), Cipher.channel(b_to_a, a_to_b, options)
end

local function test_a_channels_ends_exchange_messages_in_order()
  local alice, bob = ends()
  for round = 1, 3 do
    local request = "request " .. tostring(round)
    local sealed = alice:seal(request, "to bob")
    assert(#sealed == #request + Cipher.tag_length)
    local opened, why = bob:open(sealed, "to bob")
    assert(opened == request and why == nil, tostring(why))
    assert(alice:open(bob:seal("reply " .. tostring(round))) == "reply " .. tostring(round))
  end
end

local function test_a_channel_never_seals_two_messages_alike()
  local alice = ends()
  local first, second = alice:seal("same"), alice:seal("same")
  assert(first ~= second)
end

local function test_a_channel_refuses_a_replayed_message()
  local alice, bob = ends()
  local first = alice:seal("pay bob 10")
  assert(bob:open(first) == "pay bob 10")
  local again, why = bob:open(first)
  assert(again == nil and why.message ~= "")
end

local function test_a_channel_refuses_a_message_out_of_order_then_opens_both_in_order()
  local alice, bob = ends()
  local first, second = alice:seal("first"), alice:seal("second")
  local early, why = bob:open(second)
  assert(early == nil and why.message ~= "")
  assert(bob:open(first) == "first")
  assert(bob:open(second) == "second")
end

local function test_a_failed_open_leaves_the_next_genuine_message_openable()
  local alice, bob = ends()
  local sealed = alice:seal("genuine", "header")
  for _ = 1, 3 do
    assert(bob:open(flipped(sealed, 0), "header") == nil)
    assert(bob:open(sealed, "another header") == nil)
    assert(bob:open(sealed) == nil)
    assert(bob:open("") == nil)
  end
  assert(bob:open(sealed, "header") == "genuine")
  assert(bob:open(alice:seal("next")) == "next")
end

local function test_a_channel_does_not_open_what_it_sealed()
  local alice = ends()
  assert(alice:open(alice:seal("to bob")) == nil)
end

--- What Python's `cryptography` seals under one key and a nonce built by
--- hand, for the messages numbered 0, 1 and 258 of one direction and the
--- first of the other: `ChaCha20Poly1305(key).encrypt(nonce, message, aad)`.
local record ChannelVector
  options: Cipher.ChannelOptions
  first: string
  second: string
  reply: string
  later: string
end

local channel_vectors: {string: ChannelVector} = {
  -- nonce = bytes(4) + struct.pack("<Q", n)
  ["8 bytes, little-endian"] = {
    options = {},
    first = "7ed13042d9a817d4a9b9ffada55b61682a8d3073bf",
    second = "ec329030db4e3cbe8e3dbd0d2f98af1bef00da580522",
    reply = "f2062fb06a92917818bb8d65d213de30a95401d4d1",
    later = "71d48c5863273683e43234b9f5a6cd3ac818706e09",
  },
  -- nonce = n.to_bytes(12, "little")
  ["12 bytes, little-endian"] = {
    options = { counter_length = 12 },
    first = "7ed13042d9a817d4a9b9ffada55b61682a8d3073bf",
    second = "e75a1881aa8794a610a5233a47d5fb290715344cc1b5",
    reply = "f2062fb06a92917818bb8d65d213de30a95401d4d1",
    later = "d5d2200c0344c4bccffb252e633e3275afd8d6aa14",
  },
  -- nonce = n.to_bytes(12, "big")
  ["8 bytes, big-endian"] = {
    options = { byte_order = "big" },
    first = "7ed13042d9a817d4a9b9ffada55b61682a8d3073bf",
    second = "1a391fb65f6e76dd953ea8a2306e33d8ffa84cbd2f48",
    reply = "f2062fb06a92917818bb8d65d213de30a95401d4d1",
    later = "ef59b661561c58622018020de933e3e7b07cfcbae3",
  },
  ["12 bytes, big-endian"] = {
    options = { counter_length = 12, byte_order = "big" },
    first = "7ed13042d9a817d4a9b9ffada55b61682a8d3073bf",
    second = "1a391fb65f6e76dd953ea8a2306e33d8ffa84cbd2f48",
    reply = "f2062fb06a92917818bb8d65d213de30a95401d4d1",
    later = "ef59b661561c58622018020de933e3e7b07cfcbae3",
  },
}

local function test_a_channel_seals_what_python_seals_for_each_counter()
  local a_to_b, b_to_a = channel_keys()
  for name, v in pairs(channel_vectors) do
    local alice, bob = ends(v.options)
    local first, second = alice:seal("first"), alice:seal("second", "header")
    assert(Codec.hex(first) == v.first, name)
    assert(Codec.hex(second) == v.second, name)
    assert(Codec.hex(bob:seal("reply")) == v.reply, name)
    assert(bob:open(unhex(v.first)) == "first", name)
    assert(bob:open(unhex(v.second), "header") == "second", name)
    -- A resumed end counts on from the messages before it.
    local resumed = Cipher.channel(a_to_b, b_to_a, { ...v.options, sent = 258 })
    assert(Codec.hex(resumed:seal("later", "h")) == v.later, name)
    local receiver = Cipher.channel(b_to_a, a_to_b, { ...v.options, received = 258 })
    assert(receiver:open(unhex(v.later), "h") == "later", name)
  end
end

--- A counter at its end must stop the channel: counting on would wrap to
--- a nonce already used.
local function test_a_channel_refuses_to_count_past_its_last_message()
  local a_to_b, b_to_a = channel_keys()
  local last = math.maxinteger - 1
  local alice = Cipher.channel(a_to_b, b_to_a, { sent = last })
  local bob = Cipher.channel(b_to_a, a_to_b, { received = last })
  local sealed = alice:seal("last")
  -- nonce = bytes(4) + struct.pack("<Q", 2**63 - 2)
  assert(Codec.hex(sealed) == "a86de79cd7a981af0b3c62fc66a688ce65ace33a")
  for _ = 1, 2 do
    Test.raises(function() alice:seal("one more") end, "last message")
  end
  assert(bob:open(sealed) == "last")
  for _ = 1, 2 do
    local opened, why = bob:open(sealed)
    assert(opened == nil and tostring(why):find("last message", 1, true) ~= nil, tostring(why))
  end
end

local function test_channel_raises_on_a_key_length_or_option_it_cannot_use()
  local a_to_b, b_to_a = channel_keys()
  for _, key in ipairs({ "", a_to_b:sub(1, 31), a_to_b .. "\0" }) do
    Test.raises(function() Cipher.channel(key, b_to_a) end, "32 bytes")
    Test.raises(function() Cipher.channel(a_to_b, key) end, "32 bytes")
  end
  for _, length in ipairs({ 0, 4, 9, 16 }) do
    Test.raises(function() Cipher.channel(a_to_b, b_to_a, { counter_length = length }) end, "counter_length")
  end
  Test.raises(function() Cipher.channel(a_to_b, b_to_a, { sent = -1 }) end, "sent")
  Test.raises(function() Cipher.channel(a_to_b, b_to_a, { received = -1 }) end, "received")
end

local function test_channel_raises_on_one_key_for_both_directions()
  -- Both directions count nonces from 0, so one key would seal each
  -- end's first message under the same key and nonce.
  local key = channel_keys()
  Test.raises(function() Cipher.channel(key, key) end, "must differ")
end

--- Benches. The AEAD cipher seals and opens 1 MiB.
local MIB <const> = 1024 * 1024
local BENCH_KEY <const>, BENCH_NONCE <const> = string.rep("k", 32), string.rep("n", 12)

local function bench_seal_chacha20_1_mib(b: Bench.B)
  local bytes = Rand.new(2026):bytes(MIB)
  b.bytes = MIB
  b.reset()
  for _ = 1, b.n do
    local _ = Cipher.seal("chacha20-poly1305", BENCH_KEY, BENCH_NONCE, bytes)
  end
end

local function bench_open_chacha20_1_mib(b: Bench.B)
  local sealed = Cipher.seal("chacha20-poly1305", BENCH_KEY, BENCH_NONCE, Rand.new(2026):bytes(MIB))
  b.bytes = MIB
  b.reset()
  for _ = 1, b.n do
    local _ = Cipher.open("chacha20-poly1305", BENCH_KEY, BENCH_NONCE, sealed)!
  end
end

--- The core's seal writes a prefix before the message in one piece, and
--- its open reads a message from an offset, for every algorithm: what
--- WireGuard's transport messages are made and read with.
local function test_seal_with_a_prefix_and_open_from_an_offset()
  local key = string.rep("k", 32)
  local nonce_lengths: {string: integer} = { ["chacha20-poly1305"] = 12, ["xchacha20-poly1305"] = 24,
    ["xsalsa20-poly1305"] = 24 }
  for algorithm, length in pairs(nonce_lengths) do
    local nonce = string.rep("n", length)
    local plain = string.rep("p", 1280)
    local whole = raw.seal(algorithm, key, nonce, plain, nil, "head")
    assert(whole == "head" .. raw.seal(algorithm, key, nonce, plain), algorithm)
    assert(raw.open(algorithm, key, nonce, whole, nil, 5) == plain, algorithm)
    assert(raw.open(algorithm, key, nonce, whole, nil, 4) == nil, "a byte too early does not open")
    local short, why = raw.open(algorithm, key, nonce, whole, nil, #whole - 14)
    assert(short == nil and why!.message:find("shorter than its tag", 1, true) ~= nil, tostring(why))
    assert(raw.open(algorithm, key, nonce, "", nil, 1) == nil)
    Test.raises(function() local _, _ = raw.open(algorithm, key, nonce, whole, nil, 0) end, "starts past")
    Test.raises(function() local _, _ = raw.open(algorithm, key, nonce, whole, nil, #whole + 2) end, "starts past")
  end
end

--- A seal or open of up to 65,792 bytes is made in the core's one buffer
--- (`SCRATCH` in core/cipher.c), a longer one's in the heap: guards that a
--- result at either side of that line, or one a prefix pushes past it, is
--- neither cut short nor written past.
local function test_seal_and_open_on_both_sides_of_the_scratch_buffer()
  local key = string.rep("k", 32)
  for _, algorithm in ipairs({ "chacha20-poly1305", "xchacha20-poly1305", "xsalsa20-poly1305" }) do
    local nonce = string.rep("n", if algorithm == "chacha20-poly1305" then 12 else 24 end)
    for _, size in ipairs({ 0, 1280, 65536, 65760, 65775, 65776, 65777, 65792, 65793 }) do
      local plain = string.rep("p", size)
      local sealed = raw.seal(algorithm, key, nonce, plain)
      assert(#sealed == size + 16, algorithm)
      assert(raw.open(algorithm, key, nonce, sealed) == plain, algorithm)
      local headed = raw.seal(algorithm, key, nonce, plain, nil, string.rep("h", 16))
      assert(headed == string.rep("h", 16) .. sealed, algorithm)
      assert(raw.open(algorithm, key, nonce, headed, nil, 17) == plain, algorithm)
      local bad = sealed:sub(1, -2) .. string.char(sealed:byte(-1)! ~ 1)
      assert(raw.open(algorithm, key, nonce, bad) == nil, algorithm)
    end
  end
end

--- The core's seal of a message given in two parts, `plaintext` and
--- `rest`, is the seal of the two joined, with a prefix and aad too, on
--- either side of the core's buffer: what WireGuard seals a TCP segment's
--- head and data with.
local function test_seal_of_a_message_in_two_parts_is_the_seal_of_it_joined()
  local key = string.rep("k", 32)
  for _, algorithm in ipairs({ "chacha20-poly1305", "xchacha20-poly1305", "xsalsa20-poly1305" }) do
    local nonce = string.rep("n", if algorithm == "chacha20-poly1305" then 12 else 24 end)
    local aad = if algorithm == "xsalsa20-poly1305" then nil else "aad" end
    for _, size in ipairs({ 0, 1, 40, 1280, 65536, 65772, 65773 }) do
      local plain = unhex(string.rep("0123456789abcdef", size // 8 + 1)):sub(1, size)
      local joined = raw.seal(algorithm, key, nonce, plain, aad, "head")
      for _, cut in ipairs({ 0, 1, size // 2, size }) do
        local split = raw.seal(algorithm, key, nonce, plain:sub(1, cut), aad, "head", plain:sub(cut + 1))
        assert(split == joined, algorithm .. " " .. tostring(size) .. " cut at " .. tostring(cut))
      end
    end
  end
end

--- The core's seal takes a range of `rest` and pads with zeros as if the
--- caller had cut and joined them, on either side of the core's buffer,
--- and refuses a range `rest` does not hold.
local function test_seal_of_a_range_padded_is_the_seal_of_it_cut_and_joined()
  local key = string.rep("k", 32)
  local bytes = Rand.new(11):bytes(65800)
  for _, algorithm in ipairs({ "chacha20-poly1305", "xsalsa20-poly1305" }) do
    local nonce = string.rep("n", if algorithm == "chacha20-poly1305" then 12 else 24 end)
    for _, range in ipairs({ { 1, 0 }, { 1, 65800 }, { 65801, 65800 }, { 100, 1379 }, { 65800, 65800 } }) do
      local first, last = range[1]!, range[2]!
      for _, pad in ipairs({ 0, 1, 15 }) do
        local got = raw.seal(algorithm, key, nonce, "plain", nil, "head", bytes, first, last, pad)
        local want = raw.seal(algorithm, key, nonce, "plain" .. bytes:sub(first, last) .. string.rep("\0", pad), nil, "head")
        assert(got == want, algorithm .. " " .. tostring(first) .. " to " .. tostring(last) .. " pad " .. tostring(pad))
      end
    end
    local function out_of_range(first: integer, last: integer, pad: integer, why: string)
      Test.raises(function()
        local _ = raw.seal(algorithm, key, nonce, "", nil, "", "rest", first, last, pad)
      end, why)
    end
    out_of_range(0, 4, 0, "at least 1")
    out_of_range(1, 5, 0, "within the rest")
    out_of_range(1, -1, 0, "within the rest")
    out_of_range(4, 2, 0, "past last")
    out_of_range(math.maxinteger, 4, 0, "past last")
    out_of_range(1, 4, -1, "negative")
    out_of_range(1, 4, math.maxinteger, "too")
  end
end

--- One WireGuard-sized message sealed, a 16-byte header before it.
local function bench_seal_chacha20_1280_bytes(b: Bench.B)
  local plain = string.rep("p", 1280)
  b.bytes = #plain
  b.reset()
  for _ = 1, b.n do
    local _ = raw.seal("chacha20-poly1305", BENCH_KEY, BENCH_NONCE, plain, nil, string.rep("h", 16))
  end
end

--- One message of 64 KiB sealed, as a file is in pieces.
local function bench_seal_chacha20_64_kib(b: Bench.B)
  local plain = string.rep("p", 64 * 1024)
  b.bytes = #plain
  b.reset()
  for _ = 1, b.n do
    local _ = raw.seal("chacha20-poly1305", BENCH_KEY, BENCH_NONCE, plain)
  end
end

--- One message of 64 KiB opened.
local function bench_open_chacha20_64_kib(b: Bench.B)
  local sealed = raw.seal("chacha20-poly1305", BENCH_KEY, BENCH_NONCE, string.rep("p", 64 * 1024))
  b.bytes = 64 * 1024
  b.reset()
  for _ = 1, b.n do
    local _ = raw.open("chacha20-poly1305", BENCH_KEY, BENCH_NONCE, sealed)!
  end
end

--- One WireGuard-sized message opened from past its 16-byte header.
local function bench_open_chacha20_1280_bytes(b: Bench.B)
  local sealed = raw.seal("chacha20-poly1305", BENCH_KEY, BENCH_NONCE, string.rep("p", 1280), nil, string.rep("h", 16))
  b.bytes = 1280
  b.reset()
  for _ = 1, b.n do
    local _ = raw.open("chacha20-poly1305", BENCH_KEY, BENCH_NONCE, sealed, nil, 17)!
  end
end
