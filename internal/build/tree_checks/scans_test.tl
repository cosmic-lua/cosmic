--- Tests of [`internal.build.tree_checks.scans`]: what the memo keeps is what the checks said, and only of the same text.
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local check_memo = require("internal.build.check_memo")
local tree_scans = require("internal.build.tree_checks.scans")

Test.policy{}

--- The lines found under `root`, one to a line, with `memo` where given. The Teal under `ci/testdata` is not among them:
--- a test's store carries no declarations to compile it against.
local function found(root: string, memo?: Sqlite.Handle): string
  local out: mut {string} = {}
  for _, line in ipairs(tree_scans.run(root, memo, "declared")) do
    if line:sub(1, 13) ~= "ci testdata: " then out[#out + 1] = line end
  end
  return table.concat(out, "\n")
end

local helper = "local function join(first: string, second: string): string\n  local out: {string} = {}\n" ..
  "  out[#out + 1] = first\n  out[#out + 1] = second\n  return table.concat(out, \"/\")\nend\n"

--- Each check finds with a memo what it finds without one, the first time and from the memo. A file whose text changed is
--- read again, and so are the helpers of all the files once one of them changed.
local function test_a_kept_file_says_what_it_said_until_its_text_changes(root: string)
  local function put(file: string, text: string)
    assert(Fs.write(root .. "/" .. file, text))
  end
  put("packages.tl", "local p = package\nreturn p\n")
  put("loads.tl", "return load(\"return 1\")\n")
  put("sends.tl", "return raw.sendfds\n")
  put("early_test.tl", "local function test_bare()\n  assert(true)\n  return\nend\n")
  put("looks_test.tl", "local ok = Proc.find(\"jq\")\nreturn ok\n")
  put("one_fixture.tl", helper)
  local memo = assert(Sqlite.memory())
  local alone = found(root)
  for _, word in ipairs({ "package: packages.tl:1:", "loaders: loads.tl:1:", "sent descriptors: sends.tl:1:",
      "early returns: early_test.tl:3:", "programs: looks_test.tl:1:" }) do
    assert(alone:find(word, 1, true) ~= nil, word .. " is not in\n" .. alone)
  end
  assert(found(root, memo) == alone and found(root, memo) == alone, "the memo changed what is found")

  -- What the memo holds of a file is what a run says of it, unread.
  local rows = assert(memo:rows("SELECT key FROM check_memo WHERE kind = 'scan' AND value LIKE '%reads `package`%'"))
  assert(#rows == 1)
  assert(memo:run("UPDATE check_memo SET value = ?1 WHERE key = ?2",
    { { text = check_memo.encode({ { "package", "planted" } }) }, { text = assert(rows[1]):text(1) } }))
  assert(found(root, memo):find("package: planted", 1, true) ~= nil, "a file that did not change was read again")
  put("packages.tl", "\nlocal p = package\nreturn p\n")
  assert(found(root, memo) == found(root) and found(root):find("package: packages.tl:2:", 1, true) ~= nil)

  put("two_fixture.tl", helper)
  assert(found(root, memo):find("copied helpers: one_fixture.tl:1: join is copied", 1, true) ~= nil, found(root, memo))
  put("two_fixture.tl", "return 1\n")
  assert(found(root, memo):find("copied helpers", 1, true) == nil, "a copy that is gone was found")
end

--- The Teal under `ci/testdata` that could not be compiled is not kept, so the next run says so again.
local function test_a_finding_of_the_ci_testdata_is_not_kept(root: string)
  assert(Fs.mkdirs(root .. "/ci/testdata"))
  assert(Fs.write(root .. "/ci/testdata/wrong.tl", "local = \n"))
  local memo = assert(Sqlite.memory())
  for _ = 1, 2 do
    local lines = tree_scans.run(root, memo, "declared")
    assert(assert(lines[1]):sub(1, 13) == "ci testdata: ", "no finding was told")
  end
end
