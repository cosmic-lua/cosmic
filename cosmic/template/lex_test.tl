local CpuTime = require("lang.cpu_time")
local Lex = require("cosmic.template.lex")
local Test = require("cosmic.test")

Test.policy{}

--- Actions before a long line: a lexer that looked for the end of the line at each of them would read it each time.
local function test_the_line_after_an_action_is_not_read_for_it()
  local actions = ("a={{.a}}"):rep(2000)
  local short, long = actions .. ("b"):rep(1000), actions .. ("b"):rep(2000000)
  local ok, why = CpuTime.within(function()
    assert(Lex.lex(short, "t.tmpl"))
  end, function()
    assert(Lex.lex(long, "t.tmpl"))
  end, 8)
  assert(ok, "a long line after the actions made them cost more than eight times as much: " .. why)
end
