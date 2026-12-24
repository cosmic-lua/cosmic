--- The command line of a rename ([`internal.build.fix.rename`]); cmd/cosmic/fix_rename_test.tl holds what a rename does.
local Rename = require("internal.build.fix.rename")

--- What a rebuilt tool goes on with is the line without the rename, in either spelling, and the files to check.
local function test_the_rest_of_a_rename_line_names_no_rename()
  for _, line in ipairs({ { "fix", "--rename", "A.b=c", "a.tl" }, { "fix", "--rename=A.b=c", "a.tl" } }) do
    assert(table.concat(Rename.rest(line, { "b.tl" }), " ") == "fix a.tl b.tl")
  end
  assert(table.concat(Rename.rest({ "fix", "--rename", "A.b=c", "--", "--rename" }, {}), " ") == "fix -- --rename")
end
