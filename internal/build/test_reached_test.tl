--- [`internal.build.test_reached`]: what a run writes of the lines its tests reached, and what a reader makes of it.

local TestReached = require("internal.build.test_reached")

--- A set of `lines`.
local function set(lines: {integer}): {integer:boolean}
  local out: mut {integer:boolean} = {}
  for _, line in ipairs(lines) do
    out[line] = true
  end
  return out
end

--- What is written is read back, a test that reached no line left out, and a text cut short is none.
local function test_a_written_text_is_read_back()
  local text = TestReached.encode({
    { selector = "a_test.tl:test_x", lines = set({ 3, 4, 9 }) }, { selector = "a_test.tl:test_none", lines = {} },
    { selector = "b_test.tl" },
  })
  assert(text == "a_test.tl:test_x\t3+1,9\nb_test.tl\t*\nend\n", text)
  local tests = assert(TestReached.decode(text))
  assert(#tests == 2 and tests[1]!.selector == "a_test.tl:test_x" and tests[2]!.lines == nil)
  assert(TestReached.encode(tests) == text)
  assert(TestReached.decode("a_test.tl:test_x\t3\n") == nil and TestReached.decode("") == nil)
  assert(#assert(TestReached.decode("end\n")) == 0)
end

--- The tests of some lines are those that reached one of them, and those whose lines are not known, each once.
local function test_the_tests_of_lines_are_those_that_may_reach_them()
  local tests: {TestReached.Test} = {
    { selector = "a:x", lines = set({ 3 }) }, { selector = "a:y", lines = set({ 5 }) }, { selector = "b" },
    { selector = "b" },
  }
  assert(table.concat(TestReached.of_lines(tests, 4, 5), " ") == "a:y b")
  assert(table.concat(TestReached.of_lines(tests, 3, 3), " ") == "a:x b")
  assert(table.concat(TestReached.of_lines(tests, 6, 9), " ") == "b")
end

--- A test is chosen by its own name where a selector takes that, and else by its file.
local function test_a_selector_names_a_test_or_its_file()
  assert(TestReached.selector("a_test.tl", "test_x") == "a_test.tl:test_x")
  assert(TestReached.selector("doc/guides/x.md", "line 3") == "doc/guides/x.md")
end
