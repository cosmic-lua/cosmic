--- What `cosmic fix` does on a project of its own: whether the tree builds is the new checker's to say, in its words;
--- an `assert(...)` that spills is left alone; a Teal file is laid out by a fix and noted by a check. It declares `tool` because it starts this program.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

--- The program itself, which its test starts.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

--- `cosmic fix`, or `cosmic check` where `check`, in `root`, of the file `named` where given, and what it said.
local function fix_new(root: string, check: boolean, named?: string): Child.Result, string
  local words: mut {string} = { if check then "check" else "fix" end }
  if named ~= nil then words[#words + 1] = named end
  local started = Test.cosmic(words, { cwd = root, env = Test.environment(),
    stdout = "capture", stderr = "stdout", timeout_ns = Clock.seconds(120) })
  local result = assert(Child.run(started.argv, started.options))
  return result, result.stdout or ""
end

--- A project the new checker refuses fails a check and a fix in the checker's words (a code and its fix); fixed,
--- it passes.
local function test_a_tree_the_new_checker_refuses_fails_in_its_words(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/a.tl", 'local x: integer = "no"\n\nreturn x\n'))
  for _, check in ipairs({ true, false }) do
    local failed, out = fix_new(root, check)
    assert(not failed.ok, out)
    assert(out:find("a.tl:1:", 1, true) ~= nil and out:find("): ", 1, true) ~= nil, out)
    assert(out:find('  1 | local x: integer = "no"\n    |                    ^', 1, true) ~= nil, out)
    assert(out:find((if check then "check" else "fix" end) .. ": the tree not building (a.tl refused; why above), ", 1, true) ~= nil, out)
  end
  -- A file at the root of a project that is not cosmic's own is of its program, not apart from it: a run that names
  -- another file still fails for it.
  assert(Fs.write(root .. "/b.tl", "local y: integer = 1\n\nreturn y\n"))
  local named = Test.cosmic({ "fix", "b.tl" }, { cwd = root, env = Test.environment(),
    stdout = "capture", stderr = "stdout", timeout_ns = Clock.seconds(120) })
  local other = assert(Child.run(named.argv, named.options))
  assert(not other.ok and (other.stdout or ""):find("the tree not building (a.tl refused", 1, true) ~= nil, other.stdout)
  assert(Fs.write(root .. "/a.tl", "local x: integer = 1\n\nreturn x\n"))
  local passed, out = fix_new(root, false)
  assert(passed.ok, out)
end

--- An `assert(...)` that passes on a second value is not wrapped in parentheses: the new checker refuses it, and the refusal
--- is the run's failure, in its own words; `cosmic fix` writes nothing.
local function test_a_spilling_assert_is_refused_by_the_new_checker_and_left_as_written(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  local source = 'local function read(): (string?, string)\n  return "7", ""\nend\n' ..
    "local n = tonumber(assert(read()))\nlocal m: number? = n\nreturn m\n"
  assert(Fs.write(root .. "/spill.tl", source))
  for _, check in ipairs({ true, false }) do
    local failed, out = fix_new(root, check)
    assert(not failed.ok, out)
    assert(out:find("spill.tl:4:11: no overload of `tonumber` takes the arguments (string, string) (overload_none)",
      1, true) ~= nil, out)
    assert(out:find("fixed  spill.tl", 1, true) == nil and out:find("would fix  spill.tl", 1, true) == nil, out)
    assert(assert(Fs.read(root .. "/spill.tl")) == source, "the file was written")
  end
end

--- A check of a file that is refused and not laid out says both, with no diff of the lines the errors stand on.
local function test_a_check_of_a_file_with_errors_shows_no_diff_of_its_layout(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/a.tl", 'local x: integer   = "no"\n\nreturn x\n'))
  local failed, out = fix_new(root, true)
  assert(not failed.ok and out:find("(not_assignable)", 1, true) ~= nil and
      out:find("FAIL  not laid out  a.tl; `cosmic fix` lays it out\n", 1, true) ~= nil and out:find("@@", 1, true) == nil, out)
end

--- A file whose every syntax error has a fix that is a respelling is written with them, laid out. One error without such a fix leaves the file as it is, and a check writes nothing.
local function test_a_fix_writes_the_fixes_of_syntax_errors_that_are_respellings(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  local old = "local record Room\n  name: string | nil\nend\n\nlocal class Pet\n  name: string\n\n" ..
    "  function called(self, room: Room, _a: integer | nil, _b: string | nil): string\n    if room.name != nil then return self.name end\n    return \"\"\n  end\nend\n\nreturn Pet\n"
  assert(Fs.write(root .. "/pet.tl", old))
  local checked, said = fix_new(root, true)
  assert(not checked.ok and said:find("(nil_union)", 1, true) ~= nil, said)
  assert(assert(Fs.read(root .. "/pet.tl")) == old, "a check wrote the file")
  assert(Fs.write(root .. "/pet.tl", old .. "local a: = 1\n"))
  local broken, _ = fix_new(root, false, "pet.tl")
  assert(not broken.ok and assert(Fs.read(root .. "/pet.tl")) == old .. "local a: = 1\n", "a file that does not parse was written")
  assert(Fs.write(root .. "/pet.tl", old))
  local fixed, out = fix_new(root, false, "pet.tl")
  assert(out:find("fix: rewrote pet.tl:2:18: nil_union: `| nil` -> `?`\n", 1, true) ~= nil and
      out:find("`!` -> `~`\n", 1, true) ~= nil, out)
  local now = assert(Fs.read(root .. "/pet.tl"))
  assert(fixed.ok and out:find("fixed  pet.tl", 1, true) ~= nil, out)
  assert(now == "local record Room\n  name: string?\nend\n\nlocal class Pet\n  name: string\n\n" ..
      "  function called(self, room: Room, _a: integer?, _b: string?): string\n    if room.name ~= nil then return self.name end\n    return \"\"\n  end\nend\n\nreturn Pet\n", now)
end

--- A module with a function the links below name.
local OTHER = "local record other\nend\n\n--- Answers one.\nfunction other.thing(): integer\n  return 1\nend\n\nreturn other\n"

--- A file laid out badly on purpose, whose doc comment names `Other.thing` in a plain span.
local NEW_GRAMMAR = 'local Other = require("other")\n\n--- Two, from `Other.thing`.\n' ..
  'local function two(word: string?): integer\n    return Other.thing()   +   #(word or "") + 1\nend\n\nreturn two\n'

--- A file laid out badly on purpose.
local BADLY_LAID_OUT = 'local function one(word: string?): integer\n    return #(word or "")\nend\n\nreturn one\n'

--- The text of NEW_GRAMMAR with its span linked, laid out.
local NEW_LAID = 'local Other = require("other")\n\n--- Two, from [`Other.thing`].\n' ..
  'local function two(word: string?): integer\n  return Other.thing() + #(word or "") + 1\nend\n\nreturn two\n'

--- The text of NEW_GRAMMAR laid out, its span not yet linked.
local PLAIN_LAID = (NEW_LAID:gsub("%[`Other.thing`%]", "`Other.thing`"))

--- The text of BADLY_LAID_OUT, laid out.
local ONE_LAID = 'local function one(word: string?): integer\n  return #(word or "")\nend\n\nreturn one\n'

--- A check fails on the files that are not laid out, lists them, says what to run and writes nothing; a fix writes their
--- layout, and a check after it passes.
local function test_a_check_fails_on_a_file_that_is_not_laid_out_and_a_fix_writes_it(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/other.tl", OTHER))
  assert(Fs.write(root .. "/laid.tl", BADLY_LAID_OUT))
  local linked = (NEW_GRAMMAR:gsub("`Other.thing`", "[`Other.thing`]"))
  assert(Fs.write(root .. "/new.tl", linked))
  local checked, said = fix_new(root, true)
  assert(not checked.ok, said)
  assert(said:find("2 Teal files are not laid out (`cosmic fix <paths>` lays them out)", 1, true) ~= nil, said)
  assert(said:find("check: FAIL  not laid out  laid.tl", 1, true) ~= nil, said)
  assert(said:find("check: FAIL  not laid out  new.tl", 1, true) ~= nil, said)
  assert(said:find("not laid out  other.tl", 1, true) == nil, said)
  assert(said:find("--- laid.tl\n+++ laid.tl\n@@", 1, true) ~= nil, said)
  assert(said:find("\n-    return #(word or \"\")\n+  return #(word or \"\")\n", 1, true) ~= nil, said)
  assert(said:find("would fix", 1, true) == nil, said)
  assert(assert(Fs.read(root .. "/laid.tl")) == BADLY_LAID_OUT and assert(Fs.read(root .. "/new.tl")) == linked, "a check wrote a file")
  local written, wrote = fix_new(root, false)
  assert(written.ok, wrote)
  assert(wrote:find("fixed  laid.tl", 1, true) ~= nil and wrote:find("fixed  new.tl", 1, true) ~= nil, wrote)
  assert(wrote:find("fix: 3 Teal files, 2 fixed", 1, true) ~= nil and wrote:find("not laid out", 1, true) == nil, wrote)
  assert(assert(Fs.read(root .. "/laid.tl")) == ONE_LAID, "the file was not laid out")
  assert(assert(Fs.read(root .. "/new.tl")) == NEW_LAID, "the file was not laid out")
  for _, check in ipairs({ true, false }) do
    local again, repeated = fix_new(root, check)
    assert(again.ok and repeated:find("not laid out", 1, true) == nil and repeated:find("fixed  ", 1, true) == nil, repeated)
    assert(repeated:find(if check then "check: 3 Teal files, 0 to fix" else "fix: 3 Teal files, 0 fixed" end, 1, true) ~= nil,
      repeated)
  end
end

--- A declaration file is laid out as one: the header, not the body's padding. A link written into a file that a fix
--- laid out leaves it laid out.
local function test_a_declaration_file_is_laid_out_by_a_fix_and_linking_leaves_a_file_laid_out(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/other.tl", OTHER))
  assert(Fs.write(root .. "/api.d.tl", "--- @kind binding\nlocal  record Api\n  name:    string\nend\n\nreturn Api\n"))
  assert(Fs.write(root .. "/new.tl", NEW_GRAMMAR))
  local checked, said = fix_new(root, true)
  assert(not checked.ok and said:find("not laid out  api.d.tl", 1, true) ~= nil, said)
  local written, wrote = fix_new(root, false)
  assert(written.ok, wrote)
  assert(assert(Fs.read(root .. "/api.d.tl")) == "--- @kind binding\nlocal record Api\n  name:    string\nend\n\nreturn Api\n", wrote)
  assert(assert(Fs.read(root .. "/new.tl")) == NEW_LAID, "linking did not leave the file laid out")
  local again, repeated = fix_new(root, true)
  assert(again.ok and repeated:find("not laid out", 1, true) == nil and repeated:find("would fix", 1, true) == nil, repeated)
end

--- A link of a file in the new grammar is checked against the project and a plain span is linked in place, byte for byte
--- with the rest of the file as it was: the new tree's positions are the file's own.
local function test_the_links_of_a_file_in_the_new_grammar_are_checked_and_written_in_place(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/other.tl", OTHER))
  assert(Fs.write(root .. "/new.tl", PLAIN_LAID))
  local checked, said = fix_new(root, true)
  assert(not checked.ok, said)
  assert(said:find("FAIL  new.tl:3: link: `Other.thing` would link to other.thing", 1, true) ~= nil, said)
  assert(said:find("1 plain reference to link", 1, true) ~= nil, said)
  assert(assert(Fs.read(root .. "/new.tl")) == PLAIN_LAID, "a check wrote the file")
  local written, wrote = fix_new(root, false)
  assert(written.ok, wrote)
  assert(wrote:find("fixed  new.tl (links)", 1, true) ~= nil, wrote)
  local expected = NEW_LAID
  assert(assert(Fs.read(root .. "/new.tl")) == expected, "the file was not the text with the one span linked")
  -- a link that names nothing fails, at the line it is on
  assert(Fs.write(root .. "/new.tl", (expected:gsub("%[`Other.thing`%]", "[`Other.nope`]"))))
  local broken, why = fix_new(root, true)
  assert(not broken.ok, why)
  assert(why:find("FAIL  new.tl:3: link: Other.nope does not resolve", 1, true) ~= nil, why)
  assert(why:find("1 link not resolving", 1, true) ~= nil, why)
end

--- Where the tree does not build, the build's refusal comes before the link failures it may cause, and a link into a
--- module new since the last build is not known yet rather than naming nothing.
local function test_a_tree_that_does_not_build_says_so_before_its_links(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/other.tl", OTHER))
  assert(Fs.write(root .. "/bare.tl", "local n: integer = 1\n\nreturn n\n"))
  local built, first = fix_new(root, false)
  assert(built.ok, first)
  assert(Fs.write(root .. "/fresh.tl", "--- Fresh.\nlocal record fresh\nend\n\n--- One.\n" ..
      "function fresh.one(): integer\n  return 1\nend\n\nreturn fresh\n"))
  assert(Fs.write(root .. "/a.md", "[`fresh.one`] [`other.nope`] [`bare.nope`]\n"))
  assert(Fs.write(root .. "/typed.tl", 'local y: integer = "no"\n\nreturn y\n'))
  local failed, said = fix_new(root, true)
  assert(not failed.ok, said)
  local refusal = said:find("typed.tl:1:", 1, true)
  local link = said:find("FAIL  a.md:1: link: fresh.one does not resolve (not known yet: fresh is new since the last " ..
      "build, which links are checked against while the build refuses typed.tl; fix that first)", 1, true)
  assert(refusal ~= nil and link ~= nil and refusal < link, said)
  -- A module the last build holds resolves as it did: what it lacks names nothing.
  assert(said:find("FAIL  a.md:1: link: other.nope does not resolve (no declaration, symbol or file by that name)", 1,
    true), said)
  -- So does one that build holds and docs know nothing of.
  assert(said:find("link: bare.nope does not resolve (", 1, true) ~= nil and said:find("not known yet: bare", 1, true) == nil, said)
  -- Once its text is another, the name may be one it declares since.
  assert(Fs.write(root .. "/other.tl", "-- Edited.\n" .. OTHER))
  local again, edited = fix_new(root, true)
  local since = "FAIL  a.md:1: link: other.nope does not resolve (not known yet: other changed since the last build, which " ..
    "links are checked against while the build refuses typed.tl; fix that first)"
  assert(not again.ok and edited:find(since, 1, true) ~= nil, edited)
  -- And once its file is another.
  assert(Fs.mkdirs(root .. "/other"))
  assert(Fs.rename(root .. "/other.tl", root .. "/other/init.tl"))
  assert(Fs.write(root .. "/other/init.tl", OTHER))
  local moved, renamed = fix_new(root, true)
  assert(not moved.ok and renamed:find(since, 1, true) ~= nil, renamed)
end

--- A check fails on a file the formatter refuses, with the reason, as a fix does, and passes on a tree that is laid out.
local function test_a_check_fails_on_a_refused_file_and_passes_on_a_tree_laid_out(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/ok.tl", ONE_LAID))
  local passed, said = fix_new(root, true)
  assert(passed.ok and said:find("not laid out", 1, true) == nil, said)
  assert(Fs.write(root .. "/bad.tl", "local x = \n"))
  local failed, refused = fix_new(root, true)
  assert(not failed.ok, refused)
  assert(refused:find("check: FAIL  bad.tl:", 1, true) ~= nil and refused:find("1 of 2 files refused", 1, true) ~= nil, refused)
  assert(refused:find("not laid out  ok.tl", 1, true) == nil, refused)
end

--- A file neither parser reads fails in the new parser's words, with its fix, and the layout note still says nothing of it.
local function test_a_file_neither_parser_reads_fails_in_the_new_parsers_words(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/bad.tl", "local x: = 1\n\nreturn x\n"))
  -- a second refused file makes the build's refusal several lines, one of them the file neither parser reads
  assert(Fs.write(root .. "/typed.tl", 'local y: integer = "no"\n\nreturn y\n'))
  for _, check in ipairs({ true, false }) do
    local failed, said = fix_new(root, check)
    assert(not failed.ok, said)
    assert(said:find((if check then "check" else "fix" end) .. ": FAIL  bad.tl:1:10: expected a type, found `=` (expected_type): write a type", 1, true) ~= nil, said)
    assert(said:find("1 of 2 files refused", 1, true) ~= nil, said)
    local _, times = said:gsub("bad.tl:1:10: expected a type", "")
    assert(times == 1, "the error is said " .. tostring(times) .. " times: " .. said)
    assert(said:find("not applied", 1, true) == nil, said)
  end
end

--- The layout failure is said beside the build's: a file not laid out and a tree that does not build, and the file is
--- written by a fix though the tree does not build.
local function test_the_layout_failure_is_on_a_failing_summary(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/other.tl", OTHER))
  assert(Fs.write(root .. "/new.tl", (NEW_GRAMMAR:gsub("`Other.thing`", "it"))))
  assert(Fs.write(root .. "/typed.tl", 'local y: integer = "no"\n\nreturn y\n'))
  local failed, said = fix_new(root, true)
  assert(not failed.ok, said)
  assert(said:find("lays them out), the tree not building (typed.tl refused; why above), ", 1, true) ~= nil, said)
  assert(said:find("check: 1 Teal file is not laid out (`cosmic fix <paths>` lays them out)", 1, true) ~= nil, said)
  assert(said:find("check: FAIL  not laid out  new.tl", 1, true) ~= nil, said)
  local fixed, wrote = fix_new(root, false)
  assert(not fixed.ok and wrote:find("fixed  new.tl", 1, true) ~= nil, wrote)
end
