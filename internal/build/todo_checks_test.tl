local Checks = require("internal.build.todo_checks")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

--- Nothing beyond its closure: the tests write only to their own temp folders.
Test.policy{}

--- What `check` names that a small tree lacks, as `path` or `path -> now`, joined by spaces.
local function gone(check: string): string
  local root = assert(Fs.mkdtemp("checks-"))
  for _, path in ipairs({ "internal/build/x.tl", "cosmic/http/init.tl", "cosmic/json/init.tl", "internal/ci/fixture.tl" }) do
    assert(Fs.mkdirs(root .. "/" .. Fs.dirname(path)))
    assert(Fs.write(root .. "/" .. path, ""))
  end
  local out: mut {string} = {}
  for _, each in ipairs(assert(Checks.gone({ root = root }, check))) do
    out[#out + 1] = each.path .. (if each.now ~= nil then " -> " .. each.now else "" end)
  end
  return table.concat(out, " ")
end

local function test_a_missing_file_of_the_tree_is_named_with_where_it_is()
  assert(gone("the TODO at build/x.tl is gone") == "build/x.tl -> internal/build/x.tl")
  assert(gone("`internal/ci/old/fixture.tl:12` prints, and internal/ci/old/fixture.tl.") == "internal/ci/old/fixture.tl -> internal/ci/fixture.tl")
  -- Two files have the name: neither is offered.
  assert(gone("cosmic/init.tl is short") == "cosmic/init.tl")
end

local function test_other_paths_are_not_the_tree_s()
  for _, check in ipairs({
      "internal/build/x.tl/y.tl and internal/ci/fixture.tl:10-20",
      "internal/build/x.tl:4 and ./internal/ci/fixture.tl:1:2 are there",
      "/mnt/files/x.tl, ~/x.tl and https://example.com/ci/x.md",
      "tls-scripts/ed.tl shows 40 us",
      "grep internal/ci/*.tl and internal/ci/<name>.tl, or/and x.tl",
      "internal/ci/new_test.tl exists and passes",
  }) do
    assert(gone(check) == "", check .. " gave " .. gone(check))
  end
end
