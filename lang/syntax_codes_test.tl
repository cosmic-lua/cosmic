--- [`SyntaxCodes.fix`]: the fix an emit site takes from its code's row when it adds nothing to it.
local SyntaxCodes = require("lang.syntax_codes")
local Test = require("cosmic.test")

Test.policy{}

local function test_a_fix_with_no_placeholder_is_the_rows()
  local chained = SyntaxCodes.fix("chained_is")
  assert(chained == "test each separately: `a is B and a is C`", chained)
  -- An attribute is Lua's text, not a placeholder.
  assert(SyntaxCodes.fix("close_repeated") == "declare each `<close>` local in a statement of its own")
  assert(SyntaxCodes.fix("long_comment") == "write each line of the comment after its own `--`")
end

local function test_a_fix_the_site_fills_or_an_unknown_code_raises()
  local ok, why = pcall(SyntaxCodes.fix, "digit_separator")
  assert(not ok and tostring(why):find("placeholder", 1, true) ~= nil, tostring(why))
  ok, why = pcall(SyntaxCodes.fix, "no_such_code")
  assert(not ok and tostring(why):find("no row", 1, true) ~= nil, tostring(why))
end
