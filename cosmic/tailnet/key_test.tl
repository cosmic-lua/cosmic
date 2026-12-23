--- [`cosmic.tailnet.key`] against Go's `tailscale.com/types/key`:
--- testdata/tailnet/control/vectors.json holds keys Go drew from a fixed
--- stream, with the text of each kind Go writes for them.
local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Key = require("cosmic.key")
local Shape = require("cosmic.shape")
local TailKey = require("cosmic.tailnet.key")
local Test = require("cosmic.test")

Test.policy{ grants = { { path = "testdata/tailnet/control/vectors.json", letters = "r" } } }

local record KeyVector
  raw: string
  private: string
  machine_public: string
  node_public: string
  disco_public: string
  public_hex: string
end

local record Vectors
  keys: {KeyVector}
end

local VECTORS <const> = Shape.record_of("Vectors")

local function vectors(): Vectors
  return (assert(Shape.decode_into(assert(Fs.read("testdata/tailnet/control/vectors.json")), VECTORS.spec)))
end

local function test_text_forms_match_go()
  for _, v in ipairs(vectors().keys) do
    local secret = assert(TailKey.parse_private(v.private))
    assert(TailKey.private_text(secret) == v.private)
    assert(Codec.hex(secret.public.bytes) == v.public_hex)
    assert(TailKey.public_text("machine", secret.public) == v.machine_public)
    assert(TailKey.public_text("node", secret.public.bytes) == v.node_public)
    assert(TailKey.public_text("disco", secret.public) == v.disco_public)
    assert(assert(TailKey.parse_public("node", v.node_public)).bytes == secret.public.bytes)
    assert(assert(TailKey.parse_public("disco", (v.disco_public:upper():gsub("^DISCOKEY:", "discokey:")))).bytes ==
        secret.public.bytes)
  end
end

--- Go draws 32 bytes and clamps them; the clamped text is what it writes,
--- and the unclamped bytes agree the same, since X25519 clamps too.
local function test_raw_draws_clamp_to_go_text()
  for _, v in ipairs(vectors().keys) do
    local raw = assert(Codec.unhex(v.raw))
    local unclamped = assert(Key.secret("x25519", raw))
    assert(Codec.hex(unclamped.public.bytes) == v.public_hex)
    local clamped = string.char(raw:byte(1)! & 248) .. raw:sub(2, 31) .. string.char((raw:byte(32)! & 127) | 64)
    assert(TailKey.private_text(assert(Key.secret("x25519", clamped))) == v.private)
  end
end

local function test_generate_clamps()
  for _ = 1, 8 do
    local secret = TailKey.generate()
    local bytes = secret.secret
    assert((bytes:byte(1)! & 7) == 0)
    assert((bytes:byte(32)! & 0xc0) == 0x40)
    assert(assert(TailKey.parse_private(TailKey.private_text(secret))).public.bytes == secret.public.bytes)
  end
end

local function test_parse_refuses_without_echoing()
  local secret_text = TailKey.private_text(TailKey.generate())
  local digits = secret_text:sub(9)
  local cases: {string} = {
    "nodekey:" .. digits, secret_text:sub(1, -2), secret_text .. "0", "privkey:" .. digits:sub(1, 62) .. "zz",
  }
  for _, text in ipairs(cases) do
    local got, why = TailKey.parse_private(text)
    assert(got == nil, text)
    assert(not tostring(why):find(digits:sub(1, 16), 1, true), "a refusal echoed the secret")
  end
  local public_text = TailKey.public_text("node", TailKey.generate().public)
  assert(TailKey.parse_public("machine", public_text) == nil)
  assert(TailKey.parse_public("disco", public_text) == nil)
end
