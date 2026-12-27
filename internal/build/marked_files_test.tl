--- Tests of [`internal.build.marked_files`]: a marker outside the tests stands only in a file named for its code.
local Fs = require("cosmic.fs")
local MarkedFiles = require("internal.build.marked_files")

--- Written apart, so that this file holds no marker of its own.
local KEY <const> = "--" .. " checked:"

local function test_a_file_with_no_row_holds_no_marker()
  local text = "local a = 1\nlocal b = t[k] " .. KEY .. " nil_not_allowed, arity\n"
  local found = MarkedFiles.refused("cosmic/other.tl", text)
  assert(#found == 2 and found[1]!:find("cosmic/other.tl:2: a marker holds nil_not_allowed", 1, true) == 1 and
      found[2]!:find("cosmic/other.tl:2: a marker holds arity", 1, true) == 1, table.concat(found, "\n"))
  assert(#MarkedFiles.refused("cosmic/other.tl", "local a = 1 " .. KEY .. " done\n") == 0, "a word that is no code is prose")
end

local function test_a_test_and_its_data_hold_any_marker()
  local text = "local b = t[k] " .. KEY .. " nil_not_allowed\n"
  assert(#MarkedFiles.refused("cosmic/other_test.tl", text) == 0)
  assert(#MarkedFiles.refused("testdata/other.tl", text) == 0 and #MarkedFiles.refused("internal/ci/testdata/a/other.tl", text) == 0)
  assert(#MarkedFiles.refused("cosmic/other_fixture.tl", text) == 1 and #MarkedFiles.refused("cosmic/other_example.tl", text) == 1)
end

local function test_a_file_with_a_row_holds_its_codes_and_no_other()
  local file = "cosmic/shape.tl"
  local held = "return v as T " .. KEY .. " cast_refused\n"
  assert(#MarkedFiles.refused(file, held) == 0)
  local more = MarkedFiles.refused(file, held .. "f(b) " .. KEY .. " arity\n")
  assert(#more == 1 and more[1]!:find("cosmic/shape.tl:2: a marker holds arity", 1, true) == 1, table.concat(more, "\n"))
  local none = MarkedFiles.refused(file, "return v\n")
  assert(#none == 1 and none[1]!:find("lets it hold cast_refused, and no marker does", 1, true) ~= nil, table.concat(none, "\n"))
end

local function test_a_row_of_a_file_that_is_gone_is_told(root: string)
  local gone = MarkedFiles.absent(root)
  assert(gone[1]!:find("cmd/cosmic/dispatch.tl is not in the tree", 1, true) == 1, table.concat(gone, "\n"))
  assert(Fs.mkdirs(root .. "/cmd/cosmic") and Fs.write(root .. "/cmd/cosmic/dispatch.tl", "return 1\n"))
  assert(#MarkedFiles.absent(root) == #gone - 1)
end
