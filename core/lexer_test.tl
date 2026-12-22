--- Where the core's scan of the common tokens (core/lexer.c) stops, for [`lang.lexer`] to read the token there, and what it
--- refuses. That the two read any source right is lang/lexer_test.tl's and lang/lexer_fuzz_test.tl's to check.
local Lexer = require("lang.lexer")
local raw = require("internal.cosmic.lexer")

local function empty(): Lexer.Tokens
  return {
    kind = {}, text = {}, offset = {}, y = {}, line = {}, yend = {}, xend = {}, value = {}, number = {}, comments = {},
  }
end

local function test_it_stops_at_each_form_it_does_not_read()
  local forms = {
    "'a\\n'", "'a", "\"a\nb\"", "1.5", "0x1", "1e3", "3x", "1_0", "1234567890123456789", ".5", "[[a]]", "[=[a]=]", "--[[a]]",
    "--[=[a]=]", "::", "!", "@", "\0", "\195\169",
  }
  for _, form in ipairs(forms) do
    local tokens = empty()
    local pos, line, line_start = raw.run("x\n  " .. form, tokens, {}, 1, 1, 1)
    assert(pos == 5 and line == 2 and line_start == 3, form .. ": " .. tostring(pos))
    assert(#tokens.kind == 1 and tokens.text[1] == "x", form)
  end
end

local function test_it_reads_the_forms_that_look_like_those()
  for _, form in ipairs({ "[=x", "--[=x", "123456789012345678", "..", "...", ". 5", ": :", "'\0'", "x\t--\0" }) do
    local tokens = empty()
    local pos = raw.run(form, tokens, {}, 1, 1, 1)
    assert(pos == #form + 1, form .. ": " .. tostring(pos))
  end
end

local function test_it_refuses_a_place_outside_the_source_and_a_table_that_is_no_tokens()
  for _, pos in ipairs({ 0, -1, 3, math.maxinteger }) do
    local ok, why = pcall(raw.run, "x", empty(), {}, pos, 1, 1)
    assert(not ok and tostring(why):find("outside the source", 1, true) ~= nil, tostring(why))
  end
  for _, bad in ipairs({ 0, 2, math.maxinteger, math.mininteger }) do
    for _, places in ipairs({ { bad, 1 }, { 1, bad } }) do
      local ok, why = pcall(raw.run, "\n--x", empty(), {}, 1, places[1]!, places[2]!)
      assert(not ok and tostring(why):find("past the place", 1, true) ~= nil, tostring(why))
    end
  end
  local none: {string: boolean} = {}
  local ok, why = pcall(raw.run, "x", none, none, 1, 1, 1)
  assert(not ok and tostring(why):find("not the lexer's tokens", 1, true) ~= nil, tostring(why))
end
