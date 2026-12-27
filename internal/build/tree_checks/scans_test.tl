--- Tests of [`internal.build.tree_checks.scans`]: what the memo keeps is what the checks said, and only of the same text.
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local check_memo = require("internal.build.check_memo")
local tree_scans = require("internal.build.tree_checks.scans")

--- The declarations the program itself carries, which the Teal under `internal/ci/testdata` is compiled against.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

--- Written apart, so that this file holds no marker of its own.
local KEY <const> = "--" .. " checked:"

--- The lines found under `root`, one to a line, with `memo` where given, the standard library declaring `declared`.
local function found(root: string, memo?: Sqlite.Handle, declared?: string): string
  return table.concat(tree_scans.run(root, memo, declared or "declared"), "\n")
end

--- Has `memo` hold `text` in place of the one kept text of its scans that matches the pattern `like`.
local function plant(memo: Sqlite.Handle, like: string, text: string)
  local rows = assert(memo:rows("SELECT key FROM check_memo WHERE kind = 'scan' AND value LIKE ?1", { { text = like } }))
  assert(#rows == 1, tostring(#rows) .. " rows are like " .. like)
  assert(memo:run("UPDATE check_memo SET value = ?1 WHERE key = ?2", { { text = text }, { text = assert(rows[1]):text(1) } }))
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
  put("caches.tl", "return Fs.cache_dir(\"no-such-cache\")\n")
  put("tags.tl", "--- Adds one.\n--- @param n the number\nreturn function(n: integer): integer return n + 1 end\n")
  put("marked.tl", "local t: integer = 3.5 " .. KEY .. " not_assignable\nreturn t\n")
  put("early_test.tl", "local function test_bare()\n  assert(true)\n  return\nend\n")
  put("looks_test.tl", "local ok = Proc.find(\"jq\")\nreturn ok\n")
  put("one_fixture.tl", helper)
  local memo = assert(Sqlite.memory())
  local alone = found(root)
  for _, word in ipairs({ "package: packages.tl:1:", "loaders: loads.tl:1:", "sent descriptors: sends.tl:1:",
      "cache names: caches.tl:1:", "doc tags: tags.tl:2:", "markers: marked.tl:1: a marker holds not_assignable",
      "early returns: early_test.tl:3:", "programs: looks_test.tl:1:" }) do
    assert(alone:find(word, 1, true) ~= nil, word .. " is not in\n" .. alone)
  end
  assert(found(root, memo) == alone and found(root, memo) == alone, "the memo changed what is found")

  -- What the memo holds of a file is what a run says of it, unread.
  plant(memo, "%reads `package`%", check_memo.encode({ { "package", "planted" } }))
  assert(found(root, memo):find("package: planted", 1, true) ~= nil, "a file that did not change was read again")
  put("packages.tl", "\nlocal p = package\nreturn p\n")
  assert(found(root, memo) == found(root) and found(root):find("package: packages.tl:2:", 1, true) ~= nil)

  -- The same text at another path is told by its own.
  put("other.tl", "\nlocal p = package\nreturn p\n")
  assert(found(root, memo):find("package: other.tl:2:", 1, true) ~= nil)

  put("two_fixture.tl", helper)
  assert(found(root, memo):find("copied helpers: one_fixture.tl:1: join is copied", 1, true) ~= nil, found(root, memo))
  plant(memo, "%copied token for token%", check_memo.encode({ { "planted" } }))
  assert(found(root, memo):find("copied helpers: planted", 1, true) ~= nil, "helpers that did not change were read again")
  put("two_fixture.tl", "return 1\n")
  assert(found(root, memo):find("copied helpers", 1, true) == nil, "a copy that is gone was found")
end

--- The Teal under `internal/ci/testdata` that passed is not compiled again until a file of it, or what the standard library
--- declares, changed. A finding is not kept, so the next run compiles the file and tells it again.
local function test_the_ci_testdata_is_kept_once_it_passes(root: string)
  assert(Fs.mkdirs(root .. "/internal/ci/testdata"))
  local function put(text: string)
    assert(Fs.write(root .. "/internal/ci/testdata/one.tl", text))
  end
  local memo = assert(Sqlite.memory())
  -- How many rows were written since this was last asked: one for each compile that passed, for the tree has no source.
  local function written(): integer
    local rows = assert(memo:rows("SELECT key FROM written"))
    assert(memo:run("DELETE FROM written"))
    return #rows
  end
  local wrong = "local x: integer = \"s\"\nreturn x\n"
  put(wrong)
  for _ = 1, 2 do
    assert(found(root, memo):find("ci testdata: internal/ci/testdata/one.tl:1:", 1, true) ~= nil, "the finding was not told")
  end
  put("return 1\n")
  assert(found(root, memo) == "", found(root, memo))
  assert(memo:run("CREATE TABLE written (key TEXT)"))
  assert(memo:run("CREATE TRIGGER told AFTER INSERT ON check_memo BEGIN INSERT INTO written VALUES (NEW.key); END"))
  assert(found(root, memo) == "" and written() == 0, "Teal that did not change was compiled again")
  assert(found(root, memo, "other") == "" and written() == 1, "Teal was not compiled against what is declared now")
  put(wrong)
  assert(found(root, memo):find("ci testdata: internal/ci/testdata/one.tl:1:", 1, true) ~= nil, "a changed file was not compiled")
end

--- A source of the tree that cannot be read hides nothing found in the Teal under `internal/ci/testdata`.
local function test_the_ci_testdata_is_checked_beside_a_source_that_cannot_be_read(root: string)
  assert(Fs.mkdirs(root .. "/internal/ci/testdata"))
  assert(Fs.write(root .. "/internal/ci/testdata/one.tl", "local x: integer = \"s\"\nreturn x\n"))
  local shut = root .. "/shut.tl"
  assert(Fs.write(shut, "return 1\n"))
  assert(Fs.chmod(shut, 0))
  if Fs.read(shut) ~= nil then Test.skip("this user reads a file of mode 0") end
  local both = found(root)
  assert(both:find("reading the sources: ", 1, true) ~= nil and both:find("ci testdata: ", 1, true) ~= nil, both)
end
