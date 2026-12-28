--- [`cosmic.load`], in this test's own program: what a program that `cosmic` runs does with it is cosmic/load_tool_test.tl's.

local Fs = require("cosmic.fs")
local Load = require("cosmic.load")
local Test = require("cosmic.test")

Test.policy{}

local RULE <const> = Load.file_of("function(line: string): boolean")

local function test_a_test_loads_a_file(tmp: string)
  local path = tmp .. "/keep.tl"
  assert(Fs.write(path, 'local Words = require("words")\nreturn function(line: string): boolean return line == Words.keep end\n'))
  assert(Fs.write(tmp .. "/words.tl", 'local record Words\n  keep: string\nend\nlocal words: Words = { keep = "a" }\nreturn words\n'))
  local rule, why = RULE:load(path, { root = tmp })
  assert(rule ~= nil, tostring(why))
  assert(rule("a") and not rule("b"))
  assert(Fs.write(path, "return 1\n"))
  local none, refused = RULE:load(path, { root = tmp })
  assert(none == nil and tostring(refused):find("it returns no value of a type", 1, true) ~= nil, tostring(refused))
end
