--- Tests of [`internal.build.test_clones`]: a top-level helper is read off the tree whole, whatever strings and one-liners
--- stand in it, tests are left out, and two helpers that differ in comments and layout alone give the same tokens.
local Test = require("cosmic.test")
local TestClones = require("internal.build.test_clones")

Test.policy{}

local function source(...: string): string
  return table.concat({ ... }, "\n") .. "\n"
end

--- The helpers of `text` that [`TestClones.read`] returns, all heads read.
local function read(text: string): {{string}}
  local scan = TestClones.scan(text)
  local out: mut {{string}} = {}
  for _, head in ipairs(scan.heads) do
    local helper, trouble = TestClones.read(scan, head, "t_test.tl")
    if helper == nil then
      out[#out + 1] = { head.name, tostring(head.line), "refused", trouble }
    else
      out[#out + 1] = { helper.name, tostring(helper.line), tostring(helper.size), helper.body }
    end
  end
  return out
end

local function test_helpers_are_read_with_their_lines_and_tests_are_left_out()
  local found = read(source(
    "local x = 1",
    "",
    "local function first(a: string): string",
    "  return a",
    "end",
    "local function test_one()",
    "  assert(true)",
    "end",
    "local function second(a: string): string",
    "  return a .. a",
    "end"))
  assert(#found == 2, #found)
  local first, second = assert(found[1]), assert(found[2])
  assert(first[1] == "first" and first[2] == "3" and first[3] == "10", table.concat(first, ","))
  assert(second[1] == "second" and second[2] == "9", table.concat(second, ","))
end

local function test_a_helper_holding_a_string_of_source_or_written_on_one_line_is_read_whole()
  local text = source(
    "local function writes(root: string)",
    "  assert(Fs.write(root .. \"/a.tl\", [[",
    "  local function inner()",
    "    return 1",
    "end",
    "]]))",
    "end",
    "local function one() return 1 end",
    "local function after(a: string): string",
    "  return a",
    "end")
  local found = read(text)
  assert(#found == 3, #found)
  assert(assert(found[1])[1] == "writes" and assert(found[1])[2] == "1", table.concat(assert(found[1]), ","))
  assert(assert(found[2])[1] == "one" and assert(found[2])[3] == "5", table.concat(assert(found[2]), ","))
  assert(assert(found[3])[1] == "after" and assert(found[3])[2] == "9", table.concat(assert(found[3]), ","))
  -- Its string is a token of it, so a copy that writes another source is another helper.
  local other = read(source(
    "local function writes(root: string)",
    "  assert(Fs.write(root .. \"/a.tl\", [[",
    "  local function inner()",
    "    return 2",
    "end",
    "]]))",
    "end"))
  assert(assert(other[1])[4] ~= assert(found[1])[4])
end

local function test_a_helper_no_run_of_lines_makes_whole_is_refused_with_a_reason()
  local found = read("local function broken(a: string): string\n  return a +\nend\n")
  assert(#found == 1 and assert(found[1])[3] == "refused", table.concat(assert(found[1]), ","))
end

local function test_a_comment_and_the_layout_are_no_part_of_a_helper()
  local plain = assert(read(source("local function f(a: string): string", "  return a", "end"))[1])
  local noted = assert(read(source("local function f(a: string): string  -- the name",
    "  -- returns it", "  return   a", "end"))[1])
  assert(plain[4] == noted[4], tostring(plain[4]) .. " / " .. tostring(noted[4]))
  local changed = assert(read(source("local function f(a: string): string", "  return b", "end"))[1])
  assert(plain[4] ~= changed[4])
end

local function test_heads_are_the_first_line_without_the_name_or_a_comment_and_three_lines_of_code()
  local scan = TestClones.scan(source(
    "local function first(a: string): string -- note",
    "  -- a comment line",
    "",
    "  return a",
    "end",
    "local function test_one() end",
    "  local function nested() end",
    "local function second<T>(a: T): T return a end"))
  assert(#scan.heads == 2, #scan.heads)
  assert(assert(scan.heads[1]).key == "(a: string): string\nreturn a\nend", assert(scan.heads[1]).key)
  assert(assert(scan.heads[2]).key == "<T>(a: T): T return a end", assert(scan.heads[2]).key)
end

--- What takes apart a fixture's answer has no size, so it is no copy; one that does more has, and so has one that takes
--- apart what another module answers, or passes more than names.
local function test_a_helper_that_only_takes_apart_a_fixtures_answer_has_no_size()
  local function sized(module: string, ...: string): string
    local found = read(source("local fixture = require(\"" .. module .. "\")",
      "local function run(root: string): string, integer", ...))
    assert(#found == 1, #found)
    return assert(assert(found[1])[3])
  end
  local answer = "  return ran.text, ran.code"
  assert(sized("internal.build.a_fixture", "  local ran = fixture.run(root)", answer, "end") == "0")
  assert(sized("internal.build.a", "  local ran = fixture.run(root)", answer, "end") ~= "0")
  assert(sized("internal.build.a_fixture", "  local ran = fixture.run(root, { \"--all\" })", answer, "end") ~= "0")
  assert(sized("internal.build.a_fixture", "  local ran = fixture.run(root)", "  return ran.text, root.code", "end") ~= "0")
  assert(sized("internal.build.a_fixture", "  local ran = fixture.run(root)", "  return ran.text", "end") ~= "0")
  assert(sized("internal.build.a_fixture", "  local ran = fixture.run(root)", "  assert(ran.ok)", answer, "end") ~= "0")
end

--- The key two copies are found by ends with the helper: what follows a short one in its file is no part of it.
local function test_a_short_helpers_head_holds_nothing_after_its_end()
  local short = { "local function twice(a: string): string", "  return a .. a", "end" }
  local one = TestClones.scan(source(table.concat(short, "\n"), "local x = 1"))
  local other = TestClones.scan(source(table.concat(short, "\n"), "", "return 2"))
  assert(assert(one.heads[1]).key == assert(other.heads[1]).key, assert(one.heads[1]).key)
  local line = "local function one(): integer return 1 end"
  assert(assert(TestClones.scan(source(line, "local x = 1")).heads[1]).key ==
      assert(TestClones.scan(source(line, "return 2")).heads[1]).key)
end
