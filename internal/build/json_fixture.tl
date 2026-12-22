--- JSON values for the tests that decode and nest them. Test support.

local Json = require("cosmic.json")

local record json_fixture
end

--- The value `text` decodes to, or a failed assertion that says why.
function json_fixture.decoded(text: string, opts?: Json.DecodeOptions): Json.Value?
  local value, err = Json.decode(text, opts)
  assert(err == nil, "decode failed on " .. text .. ": " .. tostring(err))
  return value
end

--- `leaf` inside `levels` arrays.
function json_fixture.wrapped(leaf: Json.Value, levels: integer): Json.Value
  local out = leaf
  for _ = 1, levels do
    out = { out }
  end
  return out
end

return json_fixture
