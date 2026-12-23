local Credential = require("eval.credential")
local Fs = require("cosmic.fs")

local function test_a_key_signs_before_a_file_and_the_file_is_read_at_each_ask(tmp: string)
  local file = tmp .. "/token"
  local env: {string: string} = { ANTHROPIC_AUTH_TOKEN_FILE = file }
  assert(assert(Credential.signed(env, "k"))["ANTHROPIC_API_KEY"] == "k")
  local none, why = Credential.signed(env, "")
  assert(none == nil and tostring(why):find("ANTHROPIC_AUTH_TOKEN_FILE: ", 1, true) == 1, tostring(why))
  for _, token in ipairs({ "one", "two" }) do
    assert(Fs.write(file, token))
    local signed = assert(Credential.signed(env, ""))
    assert(signed["ANTHROPIC_AUTH_TOKEN"] == token and signed["ANTHROPIC_API_KEY"] == nil)
  end
  assert(Fs.write(file, ""))
  assert(Credential.signed(env, "") == nil and Credential.signed({}, "") == nil)
end
