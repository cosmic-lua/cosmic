--- Which refused files of cosmic's own tree a line of `cosmic fix` has rewritten ([`internal.build.fix.mend`]). That a rebuild
--- writes them is tested over a whole tree, in internal/ci/fixtures/self_rebuild_test.tl.

local FixMend = require("internal.build.fix.mend")
local Test = require("cosmic.test")

Test.policy{}

local function test_only_a_line_of_fix_that_renames_nothing_has_files_rewritten()
  local none: {{string}} = { { "check", "a.tl" }, { "test", "a.tl" }, { "fix", "--rename", "a=b" },
    { "fix", "a.tl", "--rename=a=b" }, { "fix" }, { "fix", "--changed" }, { "fix", "." }, { "fix", "./" }, { "fix", "/tree/" } }
  for _, argv in ipairs(none) do
    assert(FixMend.words("/tree", argv, "/tree") == nil, table.concat(argv, " "))
  end
  assert(table.concat(assert(FixMend.words("/tree", { "fix", "--changed", "./a.tl", "/tree/c/d.tl", "e/", "--", "-b.tl",
    "--rename" }, "/tree")), " ") == "a.tl c/d.tl e -b.tl --rename")
end

--- A project's run rebuilds the checkout its tool is from, whose files the line does not name.
local function test_a_run_outside_the_tree_names_none_of_its_files()
  assert(FixMend.words("/tree", { "fix", "cmd" }, "/project") == nil)
  assert(FixMend.words("/tree", { "fix", "cmd" }, "/tree/ci") == nil)
end

local function test_a_boot_is_handed_no_more_words_than_a_variable_holds()
  assert(FixMend.text(nil) == "")
  assert(FixMend.text({ "a.tl", "b" }) == "a.tl\nb")
  assert(FixMend.text({ ("a"):rep(200000) }) == "")
end

local function test_a_file_is_named_by_its_path_or_a_directory()
  for _, words in ipairs({ { "cosmic/flags.tl" }, { "cosmic" }, { "other.tl", "cosmic" } }) do
    assert(FixMend.named(words, "cosmic/flags.tl"), table.concat(words, " "))
  end
  for _, word in ipairs({ "cos", "cosmic/flags", "flags.tl", "/other/cosmic/flags.tl" }) do
    assert(not FixMend.named({ word }, "cosmic/flags.tl"), word)
  end
end
