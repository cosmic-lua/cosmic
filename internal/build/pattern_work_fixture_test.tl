--- [`internal.build.pattern_work_fixture`] sees the calls that the code under test makes, and tells a search that is
--- tried once from one that is tried at each byte: a counter that saw nothing would pass every test that uses it.

local PatternWork = require("internal.build.pattern_work_fixture")
local Test = require("cosmic.test")

local SIZE <const> = 1000

local function test_a_search_tried_at_each_byte_counts_the_square()
  local blanks = (" "):rep(SIZE) .. "x"
  for name, search in pairs({
      gsub = function() assert(blanks:gsub("%s+$", "") == blanks) end,
      match = function() assert(blanks:match("[ \t]*\n()") == nil) end,
      find = function() assert(blanks:find("( +)$") == nil) end,
      library = function() assert(string.find(blanks, " +$") == nil) end,
  }) do
    local count = PatternWork.of(search)
    assert(count > SIZE * SIZE // 2 and count < SIZE * SIZE, name .. ": " .. tostring(count))
  end
end

local function test_a_search_tried_once_counts_the_text()
  local blanks = (" "):rep(SIZE) .. "x"
  local count = PatternWork.of(function()
    assert(blanks:match("^.*%S") == blanks)
    assert(blanks:find(" +$", 1, true) == nil)
  end)
  assert(count > SIZE and count < 2 * SIZE, tostring(count))
end

--- The library is put back, after work that raises too.
local function test_nothing_is_counted_after_the_work()
  local find = string.find
  Test.raises(function() local _ = PatternWork.of(function() error("the work failed") end) end, "the work failed")
  assert(rawequal(find, string.find))
end
