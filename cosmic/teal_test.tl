--- [`cosmic.teal`], in this test's own program: what a program that `cosmic` runs or builds does with it is
--- cosmic/load_tool_test.tl's and cmd/cosmic/embed_tool_test.tl's.

local Fs = require("cosmic.fs")
local type _ = require("cosmic.json")
local Teal = require("cosmic.teal")
local Test = require("cosmic.test")

Test.policy{}

--- The problems of `text`, a line each: the file, the place and the code.
local function told(text: string, opts?: Teal.Options): string
  local out: mut {string} = {}
  for _, problem in ipairs(Teal.check(text, opts)) do
    assert(problem.message ~= "", problem.code)
    out[#out + 1] = ("%s:%d:%d %s"):format(problem.file, problem.line, problem.column, problem.code)
  end
  return table.concat(out, "\n")
end

local function test_a_sound_text_has_no_problem()
  assert(told('local Json = require("cosmic.json")\nprint(Json.encode({ a = 1 })!)\n') == "")
  assert(told("") == "")
end

local function test_a_problem_says_what_is_wrong_and_where()
  local found = Teal.check('local n: integer = "one"\nprint(n)\n', { file = "rule.tl" })
  local first = assert(found[1])
  assert(#found == 1 and first.file == "rule.tl" and first.line == 1 and first.column == 20, tostring(#found))
  assert(first.code == "not_assignable", first.code)
  assert(first.message:find('^`"one"` is `string`, where `integer` is wanted') ~= nil, first.message)
end

local function test_every_kind_of_problem_is_told()
  assert(told("local = 1\n"):find("^text%.tl:1:7 ") ~= nil, told("local = 1\n"))
  assert(told("local one = 1\n") == "text.tl:1:7 unused_variable", told("local one = 1\n"))
  assert(told('local _ = require("nowhere")\n'):find("require_unknown$") ~= nil)
end

--- What a text requires is found below the root, and its problems are told by its own file.
local function test_the_text_requires_files_below_the_root(tmp: string)
  assert(Fs.mkdirs(tmp .. "/lib"))
  local text = 'local Parts = require("lib.parts")\nprint(Parts.count + 1)\n'
  assert(Fs.write(tmp .. "/lib/parts.tl", "local record Parts\n  count: integer\nend\nlocal parts: Parts = { count = 1 }\nreturn parts\n"))
  assert(told(text, { root = tmp }) == "")
  assert(Fs.write(tmp .. "/lib/parts.tl", "local record Parts\n  count: integer\nend\nlocal parts: Parts = { count = true }\nreturn parts\n"))
  local found = told(text, { root = tmp })
  assert(found:find(tmp .. "/lib/parts.tl:4:", 1, true) == 1, found)
end

--- A text is a module, which may return any value, and its problems are in the order of their places.
local function test_a_text_may_return_any_function()
  assert(told('return function(text: string): string return text .. "!" end\n') == "")
  assert(told('local one = 1\nlocal two: string = 2\nprint(two)\nlocal three = 3\n') ==
      "text.tl:1:7 unused_variable\ntext.tl:2:21 not_assignable\ntext.tl:4:7 unused_variable")
end

--- Nothing of the text runs.
local function test_a_text_is_not_run()
  assert(told('error("run")\n') == "")
end
