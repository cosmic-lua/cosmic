local Load = require("cosmic.load")
local Test = require("cosmic.test")

Test.policy{}

local RULE <const> = Load.file_of("function(line: string): boolean")

--- A test runs without the checker, as a built program does.
local function test_a_program_with_no_checker_says_so()
  local rule, why = RULE:load("rules/keep.tl")
  assert(rule == nil)
  assert(tostring(why) == "load: rules/keep.tl: this program has no checker: run it from its source, as `cosmic main.tl`", why)
end
