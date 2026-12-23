local FieldPath = require("internal.cosmic.field_path")
local Json = require("cosmic.json")
local Sandbox = require("cosmic.sandbox")

local function test_a_path_runs_from_the_root_by_member_and_element()
  local rows = FieldPath.field(FieldPath.root, "rows")
  assert(rows == "$.rows", rows)
  assert(FieldPath.field(FieldPath.index(rows, 2), "id") == "$.rows[1].id")
  assert(FieldPath.index(FieldPath.root, 1) == "$[0]")
end

local function test_a_key_that_is_no_identifier_is_quoted_as_json_quotes_it()
  assert(FieldPath.field("$", "a b") == '$["a b"]')
  assert(FieldPath.field("$", "1st") == '$["1st"]')
  assert(FieldPath.field("$", "") == '$[""]')
  assert(FieldPath.field("$", "\u{9b}2J") == '$["\\u009b2J"]')
  assert(FieldPath.field("$", 'q"\\\n') == '$["q\\"\\\\\\u000a"]', FieldPath.field("$", 'q"\\\n'))
end

local function test_quote_writes_what_json_quote_writes()
  local bytes: mut {string} = { "", "plain", 'a"b', "a\\b", "a\nb\0c", "\u{e9}" }
  for byte = 0, 255 do
    bytes[#bytes + 1] = "x" .. string.char(byte) .. "y"
  end
  for _, text in ipairs(bytes) do
    assert(FieldPath.quote(text) == Json.quote(text), text)
  end
end

--- A policy failure names a key that is no identifier the way a Shape
--- failure does, whatever its bytes.
local function test_a_policy_failure_quotes_a_variable_name_that_is_no_identifier()
  local verdict = Sandbox.check({ setup = { set_env = { ["A=B"] = "1" } } })
  local ok, why = verdict.ok, verdict.why
  assert(not ok and why:find('^sandbox: %$%.setup%.set_env%["A=B"%]: ') ~= nil, why)
  verdict = Sandbox.check({ setup = { set_env_digests = { ["A=\"B"] = string.rep("a", 64) } } })
  ok, why = verdict.ok, verdict.why
  assert(not ok and why:find('^sandbox: %$%.setup%.set_env_digests%["A=\\"B"%]: ') ~= nil, why)
end
