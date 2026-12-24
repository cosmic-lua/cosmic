--- `cosmic check` run as this program: files outside a tree, checked alone; the tree, and a file that needs it; and
--- `--standalone`. What a tree's check finds is held by [`internal/build/fix/grammar_tool_test.tl`] and its neighbours.

local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local build_paths = require("internal.build.paths")
local tool_fixture = require("internal.build.tool_fixture")

--- The program itself, which its tests start.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

--- Whether a build was made of the project at `root`.
local function built(root: string): boolean
  return assert(Fs.status(build_paths.required(root))).exists
end

--- A file that needs only the standard library is checked alone, types and layout, beside one that does not compile,
--- and nothing is built or written.
local function test_a_file_outside_a_tree_is_checked_alone(tmp: string)
  local root = tmp .. "/loose"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/good.tl", 'local n = 1\nprint(n)\n'))
  assert(Fs.write(root .. "/unlaid.tl", 'local n   =  1\nprint(n)\n'))
  assert(Fs.write(root .. "/wrong.tl", 'local n: integer = "text"\nreturn n\n'))
  local good = tool_fixture.cosmic(root, { "check", "good.tl" })
  assert(good.code == 0 and good.err:find("check: 1 Teal file checked alone (types and layout, no links), 0 to fix, ", 1, true) ~= nil, good.out .. good.err)
  local unlaid = tool_fixture.cosmic(root, { "check", "good.tl", "unlaid.tl" })
  assert(unlaid.code == 1 and unlaid.out:find("check: FAIL  not laid out  unlaid.tl\n", 1, true) ~= nil, unlaid.out .. unlaid.err)
  assert(assert(Fs.read(root .. "/unlaid.tl")) == 'local n   =  1\nprint(n)\n', "check wrote the file")
  local wrong = tool_fixture.cosmic(root, { "check", "wrong.tl" })
  assert(wrong.code == 1 and wrong.out:find("check: FAIL  wrong.tl:1:", 1, true) ~= nil and
      wrong.out:find("not_assignable", 1, true) ~= nil, wrong.out .. wrong.err)
  -- One with errors is told in a line that it is not laid out too, with no diff.
  assert(Fs.write(root .. "/both.tl", 'local n: integer   =  "text"\nreturn n\n'))
  local both = tool_fixture.cosmic(root, { "check", "both.tl" })
  assert(both.code == 1 and both.out:find("not_assignable", 1, true) ~= nil and both.out:find("@@", 1, true) == nil and
      both.out:find("check: FAIL  not laid out  both.tl; `cosmic fix` lays it out\n", 1, true) ~= nil, both.out .. both.err)
  assert(not built(root), "a check of a file alone built its directory")
end

--- The summary of files checked alone says how many of the errors `cosmic fix` rewrites, of the types or the syntax, in
--- which files, and nothing where it rewrites none.
local function test_the_summary_names_fix_where_it_mends_an_error(tmp: string)
  local root = tmp .. "/loose"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/mended.tl", 'print(("a"):byte() + 1)\n'))
  assert(Fs.write(root .. "/syntax.tl", "local n: integer | nil = 4\nprint(n)\n"))
  assert(Fs.write(root .. "/wrong.tl", 'local n: integer = "text"\nprint(n)\n'))
  for _, file in ipairs({ "mended.tl", "syntax.tl" }) do
    local mended = tool_fixture.cosmic(root, { "check", file, "wrong.tl" })
    assert(mended.code == 1 and
        mended.err:find("2 of 2 files refused, `cosmic fix " .. file .. "` mends 1 of these 2 errors, ", 1, true) ~= nil, mended.out .. mended.err)
  end
  local one = tool_fixture.cosmic(root, { "check", "mended.tl" })
  assert(one.err:find("1 of 1 file refused, `cosmic fix mended.tl` mends this error, ", 1, true) ~= nil, one.out .. one.err)
  -- An error of a type past one of the syntax is counted too.
  assert(Fs.write(root .. "/both.tl", "local n: integer | nil = 4\nprint(\"n\" .. #(tostring(n)))\n"))
  local both = tool_fixture.cosmic(root, { "check", "both.tl" })
  assert(both.err:find("`cosmic fix both.tl` mends these 2 errors, ", 1, true) ~= nil, both.out .. both.err)
  local wrong = tool_fixture.cosmic(root, { "check", "wrong.tl" })
  assert(wrong.code == 1 and wrong.err:find("mends", 1, true) == nil, wrong.out .. wrong.err)
end

--- A file alone is held to the rules of its tree's build for how a function fails, so that one which passes is not refused
--- by the check of its tree. A run holds it to none.
local function test_a_file_alone_is_held_to_the_rules_of_its_trees_build(tmp: string)
  local root = tmp .. "/loose"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/half.tl", "local function half(n: integer): integer?, string?\n  if n % 2 ~= 0 then\n" ..
      "    return nil, \"odd\"\n  end\n  return n // 2, nil\nend\n\nprint((half(4)))\n"))
  for _, line in ipairs({ { "check", "half.tl" }, { "check", "--standalone", "half.tl" }, { "check", "." } }) do
    local checked = tool_fixture.cosmic(root, line)
    assert(checked.code == 1 and checked.out:find("(reason_not_string)", 1, true) ~= nil, checked.out .. checked.err)
  end
  local ran = tool_fixture.cosmic(root, { "--standalone", "half.tl" })
  assert(ran.code == 0 and ran.out == "2\n", ran.out .. ran.err)
end

--- A static asset is no source, alone or in a tree: a check refuses it as `cosmic fix` does.
local function test_a_static_asset_is_refused(tmp: string)
  local root = tmp .. "/loose"
  assert(Fs.mkdirs(root .. "/static"))
  assert(Fs.write(root .. "/static/a.tl", 'print(("a"):byte() + 1)\n'))
  local ran = tool_fixture.cosmic(root, { "check", "static/a.tl" })
  assert(ran.code == 1 and (ran.out .. ran.err):find("static/a.tl: a static asset", 1, true) ~= nil and
      ran.err:find("mends", 1, true) == nil, ran.out .. ran.err)
end

--- A file that requires a module beside it is checked in its tree, and so is every file once the tree was built.
local function test_a_file_of_a_project_is_checked_in_its_tree(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/other.tl", "local record other\n  hi: string\nend\nother.hi = \"hi\"\nreturn other\n"))
  assert(Fs.write(root .. "/user.tl", 'local n = require("other")\nprint(n.hi)\n'))
  assert(Fs.write(root .. "/alone.tl", "print(1)\n"))
  local user = tool_fixture.cosmic(root, { "check", "user.tl" })
  assert(user.code == 0 and user.err:find("check: 1 Teal file, 0 to fix, ", 1, true) ~= nil, user.out .. user.err)
  assert(built(root), "the tree was not built")
  local alone = tool_fixture.cosmic(root, { "check", "alone.tl" })
  assert(alone.code == 0 and alone.err:find("checked alone", 1, true) == nil, alone.out .. alone.err)
  local forced = tool_fixture.cosmic(root, { "check", "--standalone", "alone.tl", "user.tl" })
  assert(forced.code == 1 and forced.out:find("user.tl belongs to a project", 1, true) ~= nil and
      forced.err:find("check: 1 of 2 files refused", 1, true) ~= nil, forced.out .. forced.err)
end

--- A declaration file of a project is refused for its own errors, though no module uses what is wrong in it, as one
--- failure for the file; a run that names other files does not tell them.
local function test_a_declaration_file_of_a_project_is_refused_for_its_errors(tmp: string)
  local root = tmp .. "/declared"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/a.d.tl", "--- A binding.\n--- @kind binding\n\nlocal record A\n  type T = A.U\n  type U = A.T\n" ..
      "  size: Missing\nend\n\nreturn A\n"))
  assert(Fs.write(root .. "/b.d.tl", "--- A binding.\n--- @kind binding\n\nlocal record B\n  size: integer\nend\n\nreturn B\n"))
  assert(Fs.write(root .. "/user.tl", 'local type B = require("b")\n\nlocal b: B = { size = 1 }\nprint(b.size)\n'))
  local whole = tool_fixture.cosmic(root, { "check", "." })
  assert(whole.code == 1 and whole.out:find("a.d.tl:6:12: ", 1, true) ~= nil and whole.out:find("(alias_cycle)", 1, true) ~= nil and
      whole.out:find("a.d.tl:7:9: ", 1, true) ~= nil and whole.out:find("(unknown_type)", 1, true) ~= nil and
      whole.out:find("b.d.tl", 1, true) == nil and whole.err:find("check: 1 of 3 files refused", 1, true) ~= nil,
    whole.out .. whole.err)
  local others = tool_fixture.cosmic(root, { "check", "user.tl", "b.d.tl" })
  assert(others.code == 0, others.out .. others.err)
  -- a link to a declaration file outside the project is read by its name, as a source is
  assert(Fs.rename(root .. "/a.d.tl", tmp .. "/a.d.tl"))
  assert(Fs.symlink(tmp .. "/a.d.tl", root .. "/a.d.tl"))
  local linked = tool_fixture.cosmic(root, { "check", "a.d.tl" })
  assert(linked.code == 1 and linked.out:find("a.d.tl:7:9: ", 1, true) ~= nil, linked.out .. linked.err)
end

--- `--standalone` checks types alone: a layout is not its to refuse. It needs a file, and has no `--changed`.
local function test_standalone_checks_types_only(tmp: string)
  assert(Fs.write(tmp .. "/unlaid.tl", 'local n   =  1\nprint(n)\n'))
  local ran = tool_fixture.cosmic(tmp, { "check", "--standalone", "unlaid.tl" })
  assert(ran.code == 0, ran.out .. ran.err)
  for _, words in ipairs({ { "check", "--standalone" }, { "check", "--standalone", "--changed", "unlaid.tl" } }) do
    local refused = tool_fixture.cosmic(tmp, words)
    assert(refused.code == 2 and refused.err:find("--standalone takes the files to check", 1, true) ~= nil, refused.err)
  end
end

--- `--standalone` types a file as a run does and never runs it: a clean file whose body would write a marker and raise
--- passes and leaves no marker, and a broken one is refused in a run's words. An unused name, which a run lets pass, is
--- refused.
local function test_standalone_reads_a_file_and_never_runs_it(tmp: string)
  local marker = tmp .. "/marker"
  assert(Fs.write(tmp .. "/clean.tl", 'local Fs = require("cosmic.fs")\nassert(Fs.write("' .. marker ..
      '", "ran"))\nerror("it ran")\n'))
  assert(Fs.write(tmp .. "/broken.tl", 'local n: integer = "text"\nprint(n)\n'))
  assert(Fs.write(tmp .. "/unused.tl", 'local unused = 1\nprint("ran")\n'))
  local clean = tool_fixture.cosmic(tmp, { "check", "--standalone", "clean.tl" })
  assert(clean.code == 0, clean.out .. clean.err)
  assert(not assert(Fs.status(marker)).exists, "check ran the file")
  local broken = tool_fixture.cosmic(tmp, { "check", "--standalone", "broken.tl" })
  local ran = tool_fixture.cosmic(tmp, { "--standalone", "broken.tl" })
  assert(broken.code == 1 and ran.code == 4 and broken.out == "check: FAIL  " .. ran.err, broken.out .. ran.err)
  local unused = tool_fixture.cosmic(tmp, { "check", "--standalone", "unused.tl" })
  assert(unused.code == 1 and unused.out:find("unused_variable", 1, true) ~= nil, unused.out .. unused.err)
end

--- `--trusted` lists what a project's file rests on: the library's C modules and marked findings, and no error of its own.
--- It takes files, no other option, and a file that the tree holds.
local function test_trusted_lists_what_a_file_rests_on(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/other.tl", 'local Hash = require("cosmic.hash")\nlocal record other\nend\n' ..
      'function other.name(): string\n  return Hash.hex_sha256("x")\nend\nreturn other\n'))
  assert(Fs.write(root .. "/user.tl", 'local n = require("other")\nprint(n.name())\n'))
  assert(Fs.write(root .. "/typed.tl", 'local Fs = require("cosmic.fs")\nlocal found = Fs.stat("/tmp")\n' ..
      'if found ~= nil then\n  print(found.ctime)\nend\n'))
  assert(Fs.write(root .. "/marked.tl", 'local Child = require("cosmic.child")\nprint(Child.run)\n'))
  local listed = tool_fixture.cosmic(root, { "check", "--trusted", "user.tl" })
  assert(listed.code == 0 and listed.out:find("internal.cosmic.hash (the module, required by cosmic/hash.tl)\n", 1, true) ~= nil,
    listed.out .. listed.err)
  assert(listed.err:find(" modules read: ", 1, true) ~= nil and listed.err:find("Lua's library", 1, true) ~= nil and
      listed.err:match("C modules %([1-9]%d* in whole%)") ~= nil, listed.err)
  -- A member of a value that the library made is used by the file that reads it, which requires no declaration.
  local typed = tool_fixture.cosmic(root, { "check", "--trusted", "typed.tl" })
  assert(typed.code == 0 and typed.out:find(" cosmic.sys Stat.ctime (1 line, first typed.tl:4)\n", 1, true) ~= nil, typed.out .. typed.err)
  local marked = tool_fixture.cosmic(root, { "check", "--trusted", "marked.tl" })
  assert(marked.code == 0 and marked.out:find(": marker checked cast_refused", 1, true) ~= nil and
      marked.err:match(" marked findings %([1-9]%d* casts?%)") ~= nil, marked.err)
  local missing = tool_fixture.cosmic(root, { "check", "--trusted", "nowhere.tl" })
  assert(missing.code == 5 and missing.err:find("nowhere.tl: no module of the tree's build", 1, true) ~= nil, missing.err)
  local declares = tool_fixture.cosmic(root, { "check", "--trusted", "nowhere.d.tl" })
  assert(declares.code == 5 and declares.err:find("name a file that requires it", 1, true) ~= nil, declares.err)
  local broken = tmp .. "/broken"
  assert(Fs.mkdirs(broken))
  assert(Fs.write(broken .. "/wrong.tl", 'local n: integer = "text"\nreturn n\n'))
  local unbuilt = tool_fixture.cosmic(broken, { "check", "--trusted", "wrong.tl" })
  assert(unbuilt.code == 5 and unbuilt.out == "" and unbuilt.err:find("there is none: ", 1, true) ~= nil and
      unbuilt.err:find("not_assignable", 1, true) ~= nil, unbuilt.out .. unbuilt.err)
  for _, words in ipairs({ { "check", "--trusted" }, { "check", "--trusted", "--standalone", "user.tl" },
      { "check", "--trusted", "--changed", "user.tl" } }) do
    local refused = tool_fixture.cosmic(root, words)
    assert(refused.code == 2 and refused.err:find("--trusted takes the files to read", 1, true) ~= nil, refused.err)
  end
end

--- A refusal repeats a file's name and its source, and shows neither to the terminal as a control sequence, nor does
--- the hint that a file run alone belongs to a project.
local function test_a_refusal_escapes_a_hostile_name_and_source(tmp: string)
  local hostile = "\27]0;PWNED\7"
  local root = tmp .. "/hostile"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/b.tl", "return {}\n"))
  local name = "a" .. hostile .. ".tl"
  assert(Fs.write(root .. "/" .. name, 'local b = require("b")\nprint(b)\n'))
  local ran = tool_fixture.cosmic(root, { "--standalone", name })
  assert(ran.code ~= 0 and ran.err:find("PWNED.* belongs to a project") ~= nil, ran.err)
  assert((ran.out .. ran.err):find("[\27\7]") == nil, ("%q"):format(ran.err))
end
