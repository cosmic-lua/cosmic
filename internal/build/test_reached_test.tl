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

--- What is written is read back, a test that reached no line with none; a text cut short or of another kind is none.
local function test_a_written_text_is_read_back()
  local text = TestReached.encode({
    { selector = "a_test.tl:test_x", lines = set({ 3, 4, 9 }) }, { selector = "a_test.tl:test_none", lines = {} },
    { selector = "b_test.tl" },
  })
  assert(text == "a_test.tl:test_x\t3+1,9\na_test.tl:test_none\t\nb_test.tl\t*\nend\n", text)
  local tests = assert(TestReached.decode(text))
  assert(#tests == 3 and tests[1]!.selector == "a_test.tl:test_x" and tests[3]!.lines == nil)
  assert(TestReached.encode(tests) == text)
  assert(TestReached.decode("a_test.tl:test_x\t3\n") == nil and TestReached.decode("") == nil)
  assert(TestReached.decode("a_test.tl:test_x\tjunk\nend\n") == nil)
  assert(#assert(TestReached.decode("end\n")) == 0)
end

--- The tests of some lines are those that reached one of them, and those whose lines are not known, each once.
local function test_the_tests_of_lines_are_those_that_may_reach_them()
  local tests: {TestReached.Test} = {
    { selector = "a:x", lines = set({ 3 }) }, { selector = "a:y", lines = set({ 5 }) }, { selector = "b" },
    { selector = "b" },
  }
  assert(table.concat(TestReached.of_lines(tests, 4, 5, {}), " ") == "a:y b")
  assert(table.concat(TestReached.of_lines(tests, 3, 3, {}), " ") == "a:x b")
  assert(table.concat(TestReached.of_lines(tests, 6, 9, {}), " ") == "b")
end

--- A file whose tests all reached the lines is named once, where the file was chosen whole.
local function test_a_file_stands_for_its_tests_where_all_reached_the_lines()
  local tests: {TestReached.Test} = {
    { selector = "a_test.tl:test_x", lines = set({ 3, 4 }) }, { selector = "a_test.tl:test_y", lines = set({ 3 }) },
    { selector = "b_test.tl:test_x" },
  }
  assert(table.concat(TestReached.of_lines(tests, 3, 3, { "a_test.tl", "b_test.tl" }), " ") == "a_test.tl b_test.tl")
  assert(table.concat(TestReached.of_lines(tests, 4, 4, { "a_test.tl", "b_test.tl" }), " ") ==
      "a_test.tl:test_x b_test.tl")
  assert(table.concat(TestReached.of_lines(tests, 3, 3, { "a_test.tl", "b_test.tl:test_x" }), " ") ==
      "a_test.tl b_test.tl:test_x")
end

--- The lines that may copy the process are those that name `fork` outside a comment.
local function test_the_lines_that_may_copy_the_process_are_found()
  local text = "-- fork\nlocal pid = process.fork(false) -- twice\nlocal forked = 1\nlocal copy = process.fork\n"
  local lines = TestReached.fork_lines(text)
  assert(#lines == 2 and lines[1] == 2 and lines[2] == 4)
  assert(#TestReached.fork_lines("local x = 1\n") == 0)
end

--- A test is chosen by its own name where a selector takes that, and else by its file.
local function test_a_selector_names_a_test_or_its_file()
  assert(TestReached.selector("a_test.tl", "test_x") == "a_test.tl:test_x")
  assert(TestReached.selector("doc/guides/x.md", "line 3") == "doc/guides/x.md")
end
