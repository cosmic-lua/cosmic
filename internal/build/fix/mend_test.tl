--- Which refused files of cosmic's own tree a line of `cosmic fix` has rewritten ([`internal.build.fix.mend`]). That a rebuild
--- writes them is tested over a whole tree, in ci/fixtures/self_rebuild_test.tl.

local FixMend = require("internal.build.fix.mend")
local Test = require("cosmic.test")

Test.policy{}

local function test_only_a_line_of_fix_that_renames_nothing_has_files_rewritten()
  assert(FixMend.words({ "check", "a.tl" }) == nil)
  assert(FixMend.words({ "test", "a.tl" }) == nil)
  assert(FixMend.words({ "fix", "--rename", "a=b" }) == nil)
  assert(FixMend.words({ "fix", "a.tl", "--rename=a=b" }) == nil)
  assert(#assert(FixMend.words({ "fix" })) == 0)
  assert(table.concat(assert(FixMend.words({ "fix", "--changed", "a.tl", "--", "-b.tl", "--rename" })), " ") ==
      "a.tl -b.tl --rename")
end

local function test_a_file_is_named_by_its_path_or_a_directory_or_no_word()
  local cases: {{string}} = { {}, { "cosmic/flags.tl" }, { "./cosmic/flags.tl" }, { "/tree/cosmic/flags.tl" }, { "cosmic" },
    { "cosmic/" }, { "." }, { "./" }, { "other.tl", "cosmic" } }
  for _, words in ipairs(cases) do
    assert(FixMend.named("/tree", words, "cosmic/flags.tl"), table.concat(words, " "))
  end
  for _, word in ipairs({ "cos", "cosmic/flags", "flags.tl", "/other/cosmic/flags.tl" }) do
    assert(not FixMend.named("/tree", { word }, "cosmic/flags.tl"), word)
  end
end
