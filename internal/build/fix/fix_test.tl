--- What `cosmic fix` chooses to cover, and how it reads what it chooses: the files a run names and the files a walk
--- finds, which of them make the run whole, what `--changed` narrows to, and the links it checks in each kind of file.

local Fs = require("cosmic.fs")
local fix = require("internal.build.fix")
local check_memo = require("internal.build.check_memo")
local tree = require("internal.build.tree")
local link_resolve = require("internal.build.link_resolve")
local type links = require("internal.build.links")
local type link_text = require("internal.cosmic.link_text")
local type docs = require("internal.build.docs")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local Format = require("internal.build.fix.format")
local FormatFixture = require("internal.build.fix.format_fixture")
local laid = require("internal.build.fix.laid")
local fanout = require("internal.build.compile_fanout")
local type Landed = require("internal.build.landed")
local Proc = require("cosmic.proc")
local Test = require("cosmic.test")
local SyntaxNode = require("internal.build.syntax_node")
local support = require("internal.build.test_support_fixture")
local build_paths = require("internal.build.paths")

--- The element of `list` at `index`, which the case knows is there.
--- [`fix.chosen`] for `root`, which a tool built from it holds to be cosmic's own where `own`, and which any other is a
--- project to.
local function chosen(root: string, paths: {string}, own?: boolean): fix.Chosen?, string
  local carried: string? = nil
  if own == true then carried = assert(tree.built_from(root)) end
  local standing, why = tree.standing(root, carried)
  assert(standing ~= nil, why)
  return fix.chosen(root, paths, standing)
end

--- A named path the verb will not take is a refusal among the files the
--- run covers, not an end to the run: it comes back in `refused` with
--- the others still listed, so the verb can report it and still end in
--- its summary.
---
--- What a path is decided before what it is named. A path with nothing
--- at it is missing, whatever its suffix: reporting `nope` with a
--- remark about Teal would say the wrong thing about a file the caller
--- may only have mistyped.
local function test_a_path_that_is_not_there_is_missing_before_it_is_judged(tmp: string)
  assert(Fs.write(tmp .. "/real.tl", "local x = 1\nprint(x)\n"))
  assert(Fs.write(tmp .. "/notes.txt", "not Teal at all\n"))
  local picked, trouble = chosen(tmp, {
    tmp .. "/real.tl",
    tmp .. "/nope",
    tmp .. "/nosuchdir/",
    tmp .. "/notes.txt",
  })
  assert(picked ~= nil, "naming a missing path should not end the run: " ..
      tostring(trouble))
  assert(#picked.files == 1 and picked.files[1] == tmp .. "/real.tl",
    "the real source should still be listed")
  assert(#picked.refused == 3, "expected three refusals, got " .. tostring(#picked.refused))
  for i, what in ipairs({ "nope", "nosuchdir/" }) do
    assert(support.nth(picked.refused, i):find("No such file", 1, true) ~= nil,
      what .. " should be reported as missing, not judged on its suffix: " ..
        support.nth(picked.refused, i))
  end
  assert(support.nth(picked.refused, 3):find("not a Teal, C or template source, YAML, Markdown or Zig", 1, true) ~= nil,
    "a file that is there but is not Teal should be said so: " ..
      support.nth(picked.refused, 3))
end

--- A template is parsed and never rewritten: it is chosen apart from the
--- Teal that is laid out, by name, by directory and by the whole tree.
local function test_a_template_is_chosen_to_be_parsed_not_laid_out(tmp: string)
  assert(Fs.mkdirs(tmp .. "/pages"))
  assert(Fs.write(tmp .. "/pages/init.tmpl", "{{type Page from pages.data}}\n"))
  assert(Fs.write(tmp .. "/pages/data.tl", "return {}\n"))
  local named = assert(chosen(tmp, { tmp .. "/pages/init.tmpl" }))
  assert(#named.files == 0 and #named.refused == 0, "a template is no Teal to lay out")
  assert(#named.templates == 1 and named.templates[1] == tmp .. "/pages/init.tmpl")
  local dir = assert(chosen(tmp, { tmp .. "/pages" }))
  assert(#dir.files == 1 and #dir.templates == 1 and dir.templates[1] == tmp .. "/pages/init.tmpl")
  local every = assert(chosen(tmp, {}))
  assert(#every.templates == 1 and every.templates[1] == "pages/init.tmpl", table.concat(every.templates, " "))
end

--- C is checked only where the rules it is checked against belong:
--- cosmic's own tree, whose headers and compiler they assume.
local function test_c_is_taken_only_in_cosmics_own_tree(tmp: string)
  assert(Fs.write(tmp .. "/a.c", "int a;\n"))
  local picked = assert(chosen(tmp, { tmp .. "/a.c", tmp }))
  assert(#picked.c_files == 0, "a tree of another's has no C checked")
  assert(support.nth(picked.refused, 1):find("only in cosmic's own tree", 1, true) ~= nil,
    picked.refused[1])

  assert(Fs.mkdirs(tmp .. "/own/core"))
  assert(Fs.mkdirs(tmp .. "/own/internal/build"))
  assert(Fs.mkdirs(tmp .. "/own/vendor/lua"))
  assert(Fs.write(tmp .. "/own/internal/build/importer.tl", "return {}\n"))
  assert(Fs.write(tmp .. "/own/core/a.c", "int a;\n"))
  assert(Fs.write(tmp .. "/own/core/a.h", "int a;\n"))
  assert(Fs.write(tmp .. "/own/vendor/lua/b.c", "int b;\n"))
  local all = assert(chosen(tmp .. "/own", {}, true))
  assert(#all.c_files == 2 and all.c_files[1] == "core/a.c" and all.c_files[2] == "core/a.h",
    "the whole tree covers its own C and not the vendored: " .. table.concat(all.c_files, ", "))
  local named = assert(chosen(tmp .. "/own", { tmp .. "/own/core/a.h" }, true))
  assert(#named.c_files == 1 and #named.refused == 0, "a header named is checked")
end

--- The tree-wide checks run only over every Teal source of cosmic's own
--- tree, however it is named: not over a part of it, nor over a tree
--- of another's.
local function test_only_the_whole_own_tree_is_whole(tmp: string)
  local own = tmp .. "/own"
  assert(Fs.mkdirs(own .. "/core"))
  assert(Fs.mkdirs(own .. "/internal/build"))
  assert(Fs.mkdirs(own .. "/cosmic"))
  assert(Fs.mkdirs(own .. "/vendor/lua"))
  assert(Fs.write(own .. "/internal/build/importer.tl", "return {}\n"))
  assert(Fs.write(own .. "/cosmic/thing.tl", "return {}\n"))
  assert(assert(chosen(own, {}, true)).whole, "no path named covers the whole tree")
  assert(assert(chosen(own, { own }, true)).whole, "the root named covers the whole tree")
  assert(not assert(chosen(own, { own .. "/build" }, true)).whole, "internal/build/ is a part of it")
  local other = tmp .. "/other"
  assert(Fs.mkdirs(other))
  assert(Fs.write(other .. "/thing.tl", "return {}\n"))
  assert(not assert(chosen(other, {})).whole, "a tree of another's is never whole")
  assert(not assert(chosen(other, { other })).whole, "a tree of another's is never whole")
end

--- A Teal file named outside cosmic's own tree is checked alone, as it is
--- for any other project: laid out only, a type error in it would pass.
--- The tree's own files, ci/ among them, are not, nor is a file of
--- another checkout of cosmic.
local function test_a_file_outside_the_own_tree_is_checked_alone(tmp: string)
  local own = tmp .. "/own"
  assert(Fs.mkdirs(own .. "/core"))
  assert(Fs.mkdirs(own .. "/internal/build"))
  assert(Fs.mkdirs(own .. "/ci"))
  assert(Fs.mkdirs(own .. "/vendor/lua"))
  assert(Fs.write(own .. "/internal/build/importer.tl", "return {}\n"))
  assert(Fs.write(own .. "/ci/step.tl", "return {}\n"))
  assert(Fs.write(tmp .. "/try.tl", "return {}\n"))
  local picked = assert(chosen(own, { tmp .. "/try.tl", own .. "/internal/build/importer.tl", own .. "/ci/step.tl" }, true))
  local alone = picked.alone or {}
  assert(#alone == 1 and alone[1] == tmp .. "/try.tl", table.concat(alone, ", "))
  -- A file of another checkout of cosmic is laid out only: alone, it could not see its own modules.
  local other = tmp .. "/other"
  for _, dir in ipairs({ "/core", "/internal/build" }) do
    assert(Fs.mkdirs(other .. dir))
  end
  assert(Fs.write(other .. "/internal/build/importer.tl", "return {}\n"))
  local theirs = assert(chosen(own, { other .. "/internal/build/importer.tl" }, true))
  assert(theirs.alone == nil or #theirs.alone == 0, table.concat(theirs.alone or {}, ", "))
end

--- A program's modules, as its own database holds them, which
--- [`fix.narrowed`] reads: every module that checks each file alone,
--- the reading of Teal's requiring cosmic.string.
local function program_modules(): Sqlite.Handle
  local db = assert(Sqlite.memory())
  assert(db:run("CREATE TABLE modules (path TEXT, file TEXT)"))
  assert(db:run("CREATE TABLE imports (path TEXT, requires TEXT)"))
  for _, module in ipairs({ "internal.build.syntax_node", "internal.build.syntax_links", "internal.build.syntax_analyzer",
      "internal.build.flow", "internal.build.c", "internal.build.fix.near", "internal.build.fix.laid", "internal.build.logger", "internal.build.tree", "cosmic.flags",
      "cmd.cosmic.help.fix", "cmd.cosmic.help.check", "internal.build.fix_voice", "cosmic.template",
      "cosmic.string", "cosmic.child", "cosmic.net", "internal.cosmic.connection", "cosmic.sandbox", "cosmic.fs",
      "internal.build.c_rules" }) do
    assert(db:run("INSERT INTO modules VALUES (?1, ?2)",
      { { text = module }, { text = module:gsub("%.", "/") .. ".tl" } }))
  end
  -- The C rules run clang through cosmic.child, whose own requires check no file; cosmic.fs is also the reader's.
  for _, edge in ipairs({ "('internal.build.syntax_node', 'cosmic.string')", "('internal.build.c', 'cosmic.child')",
      "('cosmic.child', 'cosmic.net')", "('cosmic.net', 'internal.cosmic.connection')",
      "('cosmic.child', 'cosmic.sandbox')", "('cosmic.child', 'cosmic.fs')", "('internal.build.syntax_node', 'cosmic.fs')",
      "('internal.build.c', 'internal.build.c_rules')" }) do
    assert(db:run("INSERT INTO imports VALUES " .. edge))
  end
  return db
end

--- `--changed` lays out only the paths named, of those the whole tree's
--- run covers, and keeps that run's files for the checks spanning
--- files: every C file where one changed, and a note on every file of
--- the standard library. A path named that is part of what checks each
--- file alone -- a module of it or one it requires, the C core, this
--- verb -- lays out the whole tree, saying why, as does one outside the
--- tree, the tree itself, and a program whose modules cannot be read.
local function test_changed_lays_out_only_the_paths_named(tmp: string)
  local own = tmp .. "/own"
  for _, dir in ipairs({ "/core", "/internal/build/fix", "/cosmic", "/ci", "/lib", "/vendor/lua" }) do
    assert(Fs.mkdirs(own .. dir))
  end
  for _, file in ipairs({ "/internal/build/importer.tl", "/internal/build/fix/init.tl", "/cosmic/thing.tl",
      "/cosmic/other.tl", "/cosmic/string.tl", "/ci/a.tl" }) do
    assert(Fs.write(own .. file, "return {}\n"))
  end
  assert(Fs.write(own .. "/core/a.c", "int a;\n"))
  assert(Fs.write(own .. "/lib/b.c", "int b;\n"))
  local every = assert(chosen(own, {}, true))
  assert(every.whole and #every.c_files == 2, "the fixture is no tree of cosmic's own")
  local db = program_modules()
  local function names(files: {string}): string
    local sorted: mut {string} = {}
    for _, file in ipairs(files) do
      sorted[#sorted + 1] = file
    end
    table.sort(sorted)
    return table.concat(sorted, " ")
  end

  local narrowed = fix.narrowed(own, every, { "ci/a.tl", "./cosmic/thing.tl", "gone/x.tl",
    own .. "/doc/r.md" }, { db })
  assert(narrowed.widened == nil, tostring(narrowed.widened))
  assert(narrowed.whole and narrowed.every == every, "a run of --changed is not whole")
  assert(names(narrowed.files) == "ci/a.tl cosmic/thing.tl", names(narrowed.files))
  assert(#narrowed.c_files == 0 and #narrowed.flow_files == 0, "it lays out C or YAML that did not change")
  local noted = assert(narrowed.noted)
  assert(names(noted) == "ci/a.tl cosmic/other.tl cosmic/string.tl cosmic/thing.tl",
    "it notes " .. names(noted))

  narrowed = fix.narrowed(own, every, { "ci/a.tl", "lib/b.c" }, { db })
  noted = assert(narrowed.noted)
  assert(narrowed.widened == nil and names(narrowed.files) == "ci/a.tl" and
      names(noted) == "ci/a.tl cosmic/other.tl cosmic/string.tl cosmic/thing.tl",
    "outside the standard library, it notes " .. names(noted))
  assert(names(narrowed.c_files) == "core/a.c lib/b.c", "one C file changed holds " ..
      names(narrowed.c_files) .. " to the rules")

  for _, case in ipairs({
      { "cosmic/string.tl", "it checks each file alone" }, { "cosmic", "it checks each file alone" },
      { "core/a.c", "core/" }, { "core", "core/" }, { "bin/cosmic", "bin/" },
      { "internal/build/fix/init.tl", "this verb" }, { "vendor", "vendor/" },
      { "internal/build/patch.tl", "patched" },
      { ".", "the whole tree" }, { "/elsewhere/x.tl", "outside the tree" },
  }) do
    local widened = fix.narrowed(own, every, { "ci/a.tl", support.nth(case, 1) }, { db })
    local widened_widened = widened.widened
    assert(widened_widened ~= nil and widened_widened:find(support.nth(case, 2), 1, true) ~= nil and
        #widened.files == #every.files and widened.noted == nil,
      support.nth(case, 1) .. ": " .. tostring(widened_widened))
  end
  -- What checks C files alone -- core/'s headers, the zig and the cosmic clang runs from, what only the C rules
  -- require -- holds every C file to the rules and lays out only the other files named.
  for _, case in ipairs({ { "core/a.h", "core/" }, { "bin/zig.pin", "clang" }, { "bin/zig", "clang" },
      { "ci/cosmic-driver.pin", "clang" }, { "internal/build/c.tl", "alone" }, { "internal/build/c_rules.tl", "alone" } }) do
    local held = fix.narrowed(own, every, { "ci/a.tl", support.nth(case, 1) }, { db })
    local held_why = held.c_widened
    assert(held.widened == nil and held_why ~= nil and held_why:find(support.nth(case, 2), 1, true) ~= nil and
        names(held.files) == "ci/a.tl" and names(held.c_files) == "core/a.c lib/b.c",
      support.nth(case, 1) .. ": " .. tostring(held.widened) .. " " .. tostring(held_why))
  end
  -- Beside a path that checks other files too, it lays out the whole tree.
  local mixed = fix.narrowed(own, every, { "core/a.h", "cosmic/string.tl" }, { db })
  assert(mixed.widened ~= nil and #mixed.files == #every.files, tostring(mixed.widened))
  assert(fix.narrowed(own, every, { "ci/a.tl" }, { db }).c_widened == nil, "a run that changed no C rule holds every C file")
  -- What only runs clang and zig for a check (cosmic.child), and what only it requires, checks no file; what a
  -- check also requires does.
  for _, path in ipairs({ "cosmic/child/init.tl", "cosmic/child/hold.tl", "cosmic/net.tl", "internal/cosmic/connection.tl", "cosmic/sandbox.tl" }) do
    local runner = fix.narrowed(own, every, { "ci/a.tl", path }, { db })
    assert(runner.widened == nil, path .. ": " .. tostring(runner.widened))
  end
  local shared = fix.narrowed(own, every, { "ci/a.tl", "cosmic/fs.tl" }, { db })
  assert((shared.widened or ""):find("it checks each file alone", 1, true) ~= nil, tostring(shared.widened))
  -- A test of the core is not what the program runs on; its links are
  -- checked with every other file's, and it is not laid out.
  local tested = fix.narrowed(own, every, { "core/a_test.tl" }, { db })
  assert(tested.widened == nil and #tested.files == 0, tostring(tested.widened))
  local empty = assert(Sqlite.memory())
  local unknown = fix.narrowed(own, every, { "ci/a.tl" }, { empty })
  local unknown_widened = unknown.widened
  assert(unknown_widened ~= nil and unknown_widened:find("not among the program's modules", 1, true) ~= nil,
    tostring(unknown_widened))
  assert(db:close())
  assert(empty:close())
end

--- Over the program's own modules, the C rules' modules check C files alone, and what reads Teal checks every file:
--- a require of one of internal/build/c/ from a module that checks other files would lay the whole tree out again.
local function test_the_c_rules_check_c_files_alone_in_the_program(tmp: string)
  local own = tmp .. "/own"
  for _, dir in ipairs({ "/core", "/internal/build", "/cosmic", "/vendor/lua" }) do
    assert(Fs.mkdirs(own .. dir))
  end
  assert(Fs.write(own .. "/internal/build/importer.tl", "return {}\n"))
  assert(Fs.write(own .. "/cosmic/thing.tl", "return {}\n"))
  assert(Fs.write(own .. "/core/a.c", "int a;\n"))
  local every = assert(chosen(own, {}, true))
  for _, path in ipairs({ "internal/build/c/rules.tl", "internal/build/c/layout.tl", "internal/build/c/init.tl" }) do
    local held = fix.narrowed(own, every, { path }, Store.databases())
    assert(held.widened == nil and held.c_widened ~= nil, path .. ": " .. tostring(held.widened))
  end
  for _, path in ipairs({ "internal/build/syntax_node.tl", "lang/lexer.tl" }) do
    local whole = fix.narrowed(own, every, { path }, Store.databases())
    assert(whole.widened ~= nil, path .. " checks no file but C")
  end
end

--- A YAML file named is laid out by [`internal.build.flow`], in any tree; one
--- under `.github/` is found only in cosmic's own tree, and only when it
--- is in flow style.
local function test_yaml_in_flow_style_is_taken(tmp: string)
  assert(Fs.mkdirs(tmp .. "/.github/workflows"))
  assert(Fs.write(tmp .. "/.github/workflows/a.yml", "{a: 1}\n"))
  assert(Fs.write(tmp .. "/.github/workflows/b.yml", "a: 1\n"))
  local picked = assert(chosen(tmp, { tmp .. "/.github/workflows/b.yml", tmp }))
  assert(#picked.flow_files == 1 and picked.flow_files[1] == tmp .. "/.github/workflows/b.yml",
    table.concat(picked.flow_files, " "))

  assert(Fs.mkdirs(tmp .. "/own/core"))
  assert(Fs.mkdirs(tmp .. "/own/internal/build"))
  assert(Fs.mkdirs(tmp .. "/own/vendor/lua"))
  assert(Fs.mkdirs(tmp .. "/own/.github/actions/x"))
  assert(Fs.write(tmp .. "/own/internal/build/importer.tl", "return {}\n"))
  assert(Fs.write(tmp .. "/own/.github/actions/x/action.yml", "# c\n{a: 1}\n"))
  assert(Fs.write(tmp .. "/own/.github/block.yml", "a: 1\n"))
  picked = assert(chosen(tmp .. "/own", { tmp .. "/own" }, true))
  assert(#picked.flow_files == 1 and picked.flow_files[1] == tmp .. "/own/.github/actions/x/action.yml",
    table.concat(picked.flow_files, " "))
  -- `.github/` named, or a directory under it, covers what it holds.
  for _, dir in ipairs({ tmp .. "/own/.github", tmp .. "/own/.github/actions", tmp .. "/own/.github/actions/" }) do
    picked = assert(chosen(tmp .. "/own", { dir }, true))
    assert(#picked.flow_files == 1 and picked.flow_files[1]:match("/%.github/actions/x/action%.yml$") ~= nil,
      dir .. ": " .. table.concat(picked.flow_files, " "))
    assert(not support.nth(picked.flow_files, 1):find("//", 1, true), picked.flow_files[1])
  end
  -- Whether a directory lies under `.github/` is read off its path in
  -- the tree, not above it; and `vendor/` is never covered.
  assert(Fs.mkdirs(tmp .. "/.github/own/core"))
  assert(Fs.mkdirs(tmp .. "/.github/own/internal/build"))
  assert(Fs.mkdirs(tmp .. "/.github/own/vendor/lua/.github"))
  assert(Fs.mkdirs(tmp .. "/.github/own/.github/workflows"))
  assert(Fs.mkdirs(tmp .. "/.github/own/docs"))
  assert(Fs.write(tmp .. "/.github/own/internal/build/importer.tl", "return {}\n"))
  assert(Fs.write(tmp .. "/.github/own/.github/workflows/w.yml", "{a: 1}\n"))
  assert(Fs.write(tmp .. "/.github/own/docs/d.yml", "{a: 1}\n"))
  assert(Fs.write(tmp .. "/.github/own/vendor/lua/.github/v.yml", "{a: 1}\n"))
  local nested = tmp .. "/.github/own"
  for _, named in ipairs({ {}, { nested } }) do -- checked: literal_needs_type
    picked = assert(chosen(nested, named, true))
    local got = table.concat(picked.flow_files, " ")
    assert(#picked.flow_files == 1 and got:match("%.github/workflows/w%.yml$") ~= nil, got)
  end
  for _, dir in ipairs({ nested .. "/vendor/lua", nested .. "/docs" }) do
    picked = assert(chosen(nested, { dir }, true))
    assert(#picked.flow_files == 0, dir .. ": " .. table.concat(picked.flow_files, " "))
  end
end

--- A YAML file is laid out in place, not written under `--check`, and
--- refused in block style.
local function test_yaml_is_laid_out_in_place(tmp: string)
  local path = tmp .. "/a.yml"
  assert(Fs.write(path, "{a:  1,b: [1,2]}\n"))
  assert(Fs.write(tmp .. "/b.yml", "a: 1\n"))
  local changed, failures: {string}, {string} = {}, {}
  fix.lay_out({ path }, true, changed, failures) -- checked: view_as_mut*2
  assert(#changed == 1 and #failures == 0 and assert(Fs.read(path)) == "{a:  1,b: [1,2]}\n", "--check writes nothing")
  changed = {}
  fix.lay_out({ path, tmp .. "/b.yml" }, false, changed, failures) -- checked: view_as_mut*2
  assert(#changed == 1 and (assert(Fs.read(path))) == "{a: 1, b: [1, 2]}\n", (assert(Fs.read(path))))
  assert(#failures == 1 and failures[1]:find("not in flow style", 1, true) ~= nil, failures[1])
  assert(assert(Fs.read(tmp .. "/b.yml")) == "a: 1\n")
  changed = {}
  fix.lay_out({ path }, true, changed, {}) -- checked: view_as_mut
  assert(#changed == 0, "a laid-out file is left alone")
end

--- Markdown and Zig are taken to have their links checked, named or
--- under a directory named, past the build's output; they are not Teal
--- to render.
--- A whole run's links cover what a narrower one names: the core's
--- Teal and the skills' Markdown under `.claude/`, which nothing lays
--- out, and no other hidden directory.
local function test_the_core_and_the_skills_have_their_links_checked(tmp: string)
  assert(Fs.mkdirs(tmp .. "/core"))
  assert(Fs.mkdirs(tmp .. "/.claude/skills/a"))
  assert(Fs.mkdirs(tmp .. "/.other"))
  assert(Fs.write(tmp .. "/core/a_test.tl", "local x = 1\n"))
  assert(Fs.write(tmp .. "/.claude/skills/a/SKILL.md", "# A\n"))
  assert(Fs.write(tmp .. "/.other/b.md", "# B\n"))
  local all = assert(chosen(tmp, {}))
  assert(table.concat(all.checked, " ") == ".claude/skills/a/SKILL.md core/a_test.tl",
    table.concat(all.checked, " "))
  assert(#all.files == 0, table.concat(all.files, " "))
end

local function test_markdown_and_zig_are_taken_to_be_checked(tmp: string)
  assert(Fs.mkdirs(tmp .. "/doc"))
  assert(Fs.mkdirs(tmp .. "/o"))
  assert(Fs.write(tmp .. "/build.zig", "const x = 1;\n"))
  assert(Fs.write(tmp .. "/doc/a.md", "# A\n"))
  assert(Fs.write(tmp .. "/o/b.md", "# B\n"))
  local all = assert(chosen(tmp, {}))
  assert(table.concat(all.checked, " ") == "build.zig doc/a.md", table.concat(all.checked, " "))
  assert(#all.files == 0, "Markdown is no Teal source")
  local named = assert(chosen(tmp, { tmp .. "/doc/a.md", tmp .. "/doc" }))
  assert(#named.refused == 0, table.concat(named.refused, "\n"))
  assert(#named.checked == 2 and named.checked[1] == tmp .. "/doc/a.md", table.concat(named.checked, " "))
end

--- A world on disk under `root`, where no symbol is known but `known`.
local function on_disk(root: string, known: {string: {link_resolve.Symbol}}): link_resolve.Context
  return link_resolve.on_disk(root,
    function(query: string): {link_resolve.Symbol}?, string
      return known[query] or {}, ""
    end,
    function(_: string, _: string): {link_resolve.Symbol}?, string
      return {}, ""
    end,
    function(): string? return nil end)
end

--- A link that resolves passes and one that does not fails, naming its
--- file, line and target, in each kind of file fix reads links in.
local function test_a_broken_link_fails_in_each_kind_of_file(tmp: string)
  local root = assert(Fs.absolute(tmp))
  assert(Fs.mkdirs(root .. "/doc"))
  assert(Fs.write(root .. "/doc/guide.md", table.concat({
    "# Guide",
    "",
    "See [the design](design.md), [`Known.thing`] and [`build.zig`].",
    "Not [here](#nowhere), nor [there](missing.md).",
    "",
  }, "\n")))
  assert(Fs.write(root .. "/doc/design.md", "# Design\n"))
  assert(Fs.write(root .. "/a.tl", table.concat({
    "--- Calls [`helper`], documented in [the guide](doc/guide.md#guide).",
    "local function helper()",
    "end",
    "",
    "-- Not [`nothing`].",
    "return helper",
    "",
  }, "\n")))
  assert(Fs.write(root .. "/b.c", table.concat({
    "/* [`count`] counts; [`uncounted`] is not here. */",
    "static int count (int n) {",
    "  return n;",
    "}",
    "",
  }, "\n")))
  assert(Fs.write(root .. "/build.zig", table.concat({
    "/// Builds with [`step`]; see [the guide](doc/guide.md).",
    "const step = \"// [`not_a_comment`]\";",
    "const text = \\\\ a line // [`nor_this`]",
    "// But [`no_step`].",
    "",
  }, "\n")))
  local context = on_disk(root, { ["Known.thing"] = { { module = "known", symbol = "Known.thing" } } })
  local files = { root .. "/doc/guide.md", root .. "/a.tl", root .. "/b.c", root .. "/build.zig" }
  local found = table.concat(fix.links(context, files).broken, "\n")
  local want = table.concat({
    root .. "/doc/guide.md:4: link: #nowhere does not resolve (no heading of guide.md has the anchor #nowhere)",
    root .. "/doc/guide.md:4: link: missing.md does not resolve (no declaration, symbol or file by that name)",
    root .. "/a.tl:5: link: nothing does not resolve (a name alone links only to a declaration of its own file; write another module's symbol in full (`module.member`))",
    root .. "/b.c:1: link: uncounted does not resolve (a name alone links only to a declaration of its own file; write another module's symbol in full (`module.member`))",
    root .. "/build.zig:4: link: no_step does not resolve (a name alone links only to a declaration of its own file; write another module's symbol in full (`module.member`))",
  }, "\n")
  assert(found == want, "got:\n" .. found .. "\nwant:\n" .. want)
end

--- A run over part of the tree builds the project before it reads what
--- a link names, and only once; a whole run reads the projection it
--- just wrote; a run that meets no symbol link opens nothing.
local function test_links_read_symbols_from_a_build_made_when_needed(tmp: string)
  local root = assert(Fs.absolute(tmp))
  assert(Fs.write(root .. "/a.md", "[`m.one`] [`m.two`]\n"))
  assert(Fs.write(root .. "/b.md", "[b](b.md)\n"))
  for _, whole in ipairs({ false, true }) do
    local rebuilt = { value = 0 }
    local opened = { value = 0 }
    local source = fix.link_context(root, whole, true,
      function(_: string): boolean, string
        rebuilt.value = rebuilt.value + 1
        return true, ""
      end,
      function(): docs.Sources
        opened.value = opened.value + 1
        return { handles = {}, public = {}, opened = {} }
      end)
    fix.links(source.context, { root .. "/b.md" })
    assert(opened.value == 0 and rebuilt.value == 0, "a file with no symbol link opened the databases")
    local found = fix.links(source.context, { root .. "/a.md" })
    source.close()
    assert(#found.broken == 2, table.concat(found.broken, "\n"))
    assert(opened.value == 1, "opened " .. tostring(opened.value) .. " times")
    assert(rebuilt.value == (if whole then 0 else 1 end), (if whole then "whole" else "part" end) .. ": rebuilt " .. tostring(rebuilt.value))
  end
end

--- A build made to resolve a link that fails is kept, for the run to
--- fail on; one that builds leaves nothing.
local function test_links_keep_why_their_build_failed(tmp: string)
  local root = assert(Fs.absolute(tmp))
  assert(Fs.write(root .. "/a.md", "[`m.one`]\n"))
  for _, case in ipairs({ { ok = false, want = "a.tl: the compiler refused it" }, { ok = true } }) do
    local source = fix.link_context(root, false, true,
      function(_: string): boolean, string
        return case.ok, if case.ok then "" else "a.tl: the compiler refused it" end
      end,
      function(): docs.Sources return { handles = {}, public = {}, opened = {} } end)
    assert(source.unbuilt == nil, "before a link named a symbol")
    fix.links(source.context, { root .. "/a.md" })
    source.close()
    assert(source.unbuilt == case.want, tostring(source.unbuilt))
  end
end

--- A link into a module the build made for it refused says that module did not build, by the files the build names as
--- refused: a module's own file or its directory's `init.tl`.
local function test_a_link_into_a_module_the_build_refused_says_it_did_not_build(tmp: string)
  local root = assert(Fs.absolute(tmp))
  assert(Fs.write(root .. "/a.md", "[`m.one`] [`lib.two`] [`fine.three`]\n"))
  local source = fix.link_context(root, false, true,
    function(_: string): boolean, string return false, "m.tl: the compiler refused it" end,
    function(): docs.Sources return { handles = {}, public = {}, opened = {} } end,
    function(): {string} return { "m.tl", "lib/init.tl" } end)
  local found = fix.links(source.context, { root .. "/a.md" })
  source.close()
  local said = table.concat(found.broken, "\n")
  assert(said:find("m.one does not resolve (m did not build, so its symbols are unknown; fix it first)", 1, true), said)
  assert(said:find("lib.two does not resolve (lib did not build", 1, true), said)
  assert(said:find("fine.three does not resolve (no declaration, symbol or file by that name)", 1, true), said)
end

--- A build that refused only a file apart from the tool (a root script, another app under `cmd/`) built all the same:
--- a link into that file's module still says it did not build, not that it names nothing.
local function test_a_link_into_a_refused_file_apart_from_the_tool_says_it_did_not_build(tmp: string)
  local root = assert(Fs.absolute(tmp))
  assert(Fs.write(root .. "/a.md", "[`scratch.one`] [`fine.three`]\n"))
  local source = fix.link_context(root, false, true,
    function(_: string): boolean, string return true, "" end,
    function(): docs.Sources return { handles = {}, public = {}, opened = {} } end,
    function(): {string} return { "scratch.tl" } end)
  local found = fix.links(source.context, { root .. "/a.md" })
  source.close()
  local said = table.concat(found.broken, "\n")
  assert(said:find("scratch.one does not resolve (scratch did not build, so its symbols are unknown; fix it first)", 1,
    true), said)
  assert(said:find("fine.three does not resolve (no declaration, symbol or file by that name)", 1, true), said)
end

--- A link into a module of the tree that built, where the build made for it failed, is not known yet: the symbols are
--- the last build's, which may predate the module. Where that build succeeds the same link names nothing.
local function test_a_link_checked_against_the_last_build_is_not_known_yet(tmp: string)
  local root = assert(Fs.absolute(tmp))
  assert(Fs.write(root .. "/a.md", "[`fresh.thing`]\n"))
  assert(Fs.write(root .. "/fresh.tl", "--- Fresh.\nlocal record fresh\nend\nreturn fresh\n"))
  local function said(ok: boolean): string
    local source = fix.link_context(root, false, true,
      function(_: string): boolean, string
        return ok, if ok then "" else "typed.tl: the compiler refused it" end
      end,
      function(): docs.Sources return { handles = {}, public = {}, opened = {} } end,
      function(): {string} return { "typed.tl" } end)
    local found = fix.links(source.context, { root .. "/a.md" })
    source.close()
    return table.concat(found.broken, "\n")
  end
  local stale = said(false)
  assert(stale:find("fresh.thing does not resolve (not known yet: fresh is new since the last build, which links are " ..
      "checked against while the build refuses typed.tl; fix that first)", 1, true), stale)
  local built = said(true)
  assert(built:find("fresh.thing does not resolve (no declaration, symbol or file by that name)", 1, true), built)
end

--- A path that names no file is offered the one file of its name a link may name, wherever it is in the tree (`bin/`
--- too), and none where two are; never one the tree ignores (`node_modules/`, where no git can say).
local function test_a_path_to_no_file_is_offered_the_one_file_of_its_name(tmp: string)
  local root = assert(Fs.absolute(tmp))
  for _, dir in ipairs({ "/bin", "/lib", "/node_modules/x" }) do
    assert(Fs.mkdirs(root .. dir))
  end
  for _, file in ipairs({ "/bin/zig.sh", "/bin/two.sh", "/lib/two.sh", "/node_modules/x/gen.txt" }) do
    assert(Fs.write(root .. file, ""))
  end
  assert(Fs.write(root .. "/a.md", "[z](tools/zig.sh) [t](tools/two.sh) [g](tools/gen.txt)\n"))
  local context = link_resolve.on_disk(root,
    function(_: string): {link_resolve.Symbol}?, string return {}, "" end,
    function(_: string, _: string): {link_resolve.Symbol}?, string return {}, "" end,
    function(): string? return nil end)
  local found = fix.links(context, { root .. "/a.md" })
  local said = table.concat(found.broken, "\n")
  assert(said:find("tools/zig.sh does not resolve (no file at tools/zig.sh; bin/zig.sh has that name: link it as " ..
      "bin/zig.sh)", 1, true), said)
  assert(said:find("tools/two.sh does not resolve (no file at tools/two.sh)", 1, true), said)
  assert(said:find("tools/gen.txt does not resolve (no file at tools/gen.txt)", 1, true), said)
end

--- A project that has not been built checks no link against symbols,
--- and says so once as a note rather than failing each: a name in
--- full, and a member of a module through its alias alike.
local function test_links_to_symbols_wait_for_a_build(tmp: string)
  local root = assert(Fs.absolute(tmp))
  assert(Fs.write(root .. "/a.md", "[`m.one`] [`m.two`] [gone](gone.md)\n"))
  assert(Fs.write(root .. "/b.tl", 'local M = require("m")\n\n--- See [`M.three`].\n' ..
      "local function f(): integer return M.three() end\n\nreturn f\n"))
  local source = fix.link_context(root, false, false,
    function(_: string): boolean, string return true, "" end,
    function(): docs.Sources return { handles = {}, public = {}, opened = {} } end)
  local found = fix.links(source.context, { root .. "/a.md", root .. "/b.tl" })
  source.close()
  assert(#found.broken == 1 and found.broken[1]:find("gone.md", 1, true) ~= nil, table.concat(found.broken, "\n"))
  assert(#found.notes == 1 and found.notes[1]:find("3 links to a symbol not checked", 1, true) ~= nil,
    table.concat(found.notes, "\n"))
end

--- Unbuilt, a member through an alias to a module the symbols already
--- know (the standard library's) is still checked: one it lacks fails
--- rather than waiting for a build that would not add it.
local function test_an_unbuilt_project_still_checks_a_known_modules_members(tmp: string)
  local root = assert(Fs.absolute(tmp))
  assert(Fs.write(root .. "/a.tl", 'local Fs = require("cosmic.fs")\n\n--- See [`Fs.nosuch`].\n' ..
      'local function f(): string return (Fs.read("x")) end\n\nreturn f\n'))
  local context = link_resolve.on_disk(root,
    function(query: string): {link_resolve.Symbol}?, string
      if query == "cosmic.fs" then return { { module = "cosmic.fs", symbol = "" } }, "" end
      return {}, ""
    end,
    function(_: string, _: string): {link_resolve.Symbol}?, string return {}, "" end,
    function(): string? return "not built" end)
  local found = fix.links(context, { root .. "/a.tl" })
  assert(#found.broken == 1 and found.broken[1]:find("Fs.nosuch does not resolve (cosmic.fs has no nosuch)",
    1, true) ~= nil, table.concat(found.broken, "\n"))
  assert(#found.notes == 0, table.concat(found.notes, "\n"))
end

--- A Teal file whose read is not in `facts` is read as `recall` gives it, for its text as it stands, and parsed again
--- only where `recall` gives nothing.
local function test_links_read_a_file_as_recalled(tmp: string)
  local root = assert(Fs.absolute(tmp))
  local text = 'local Fs = require("cosmic.fs")\n\n--- See [`Fs.nosuch`].\n' ..
    'local function f(): string return (Fs.read("x")) end\n\nreturn f\n'
  assert(Fs.write(root .. "/a.tl", text))
  local context = link_resolve.on_disk(root,
    function(query: string): {link_resolve.Symbol}?, string
      if query == "cosmic.fs" then return { { module = "cosmic.fs", symbol = "" } }, "" end
      return {}, ""
    end,
    function(_: string, _: string): {link_resolve.Symbol}?, string return {}, "" end,
    function(): string? return "not built" end)
  local asked: mut {string} = {}
  local found = fix.links(context, { root .. "/a.tl" }, nil, nil, nil,
    function(file: string, source: string): links.Facts?
      asked[#asked + 1] = file
      assert(source == text, source)
      return nil
    end)
  assert(#asked == 1 and asked[1] == root .. "/a.tl", table.concat(asked, "\n"))
  assert(#found.broken == 1, table.concat(found.broken, "\n"))
  -- A read with no doc comments has no link to check.
  local none = fix.links(context, { root .. "/a.tl" }, nil, nil, nil,
    function(_: string, source: string): links.Facts?
      return { source = source, blocks = {}, known = { at = function(_: integer): link_text.Declared
        return { names = {}, aliases = {} }
      end,
        module_level = {}, parsed = true } }
    end)
  assert(#none.broken == 0, table.concat(none.broken, "\n"))
end

--- A Markdown or Zig file is never among what fix renders or lays out,
--- however it is named, so no run rewrites one.
local function test_markdown_and_zig_are_never_rewritten(tmp: string)
  assert(Fs.write(tmp .. "/a.md", "#  Messy   heading\n"))
  assert(Fs.write(tmp .. "/b.zig", "const   x = 1;\n"))
  for _, named in ipairs({ {}, { tmp }, { tmp .. "/a.md", tmp .. "/b.zig" } }) do -- checked: literal_needs_type
    local picked = assert(chosen(tmp, named))
    local rewritten = table.concat(picked.files, " ") .. table.concat(picked.c_files, " ") ..
      table.concat(picked.flow_files, " ")
    assert(rewritten == "", rewritten)
    assert(#picked.checked == 2, table.concat(picked.checked, " "))
  end
end

--- A check names each plain span that would link and writes
--- nothing; a fix links them, writes the file, and checks it as
--- written, and a second fix finds nothing more.
local function test_a_plain_span_would_link_and_a_fix_links_it(tmp: string)
  local root = assert(Fs.absolute(tmp))
  local text = "Use `Known.thing` here.\n"
  assert(Fs.write(root .. "/known.tl", ""))
  assert(Fs.write(root .. "/a.md", text))
  local context = on_disk(root, { ["Known.thing"] = { { module = "known", symbol = "Known.thing",
    file = "known.tl" } } })
  local checking = fix.links(context, { root .. "/a.md" }, "check")
  local said = table.concat(checking.would, "\n")
  assert(said == root .. "/a.md:1: link: `Known.thing` would link to known.Known.thing", said)
  assert(#checking.redefined == 1 and
      checking.redefined[1] == root .. "/a.md: link: its definitions would be rewritten",
    table.concat(checking.redefined, "\n"))
  assert(#checking.broken == 0 and #checking.rewritten == 0, table.concat(checking.broken, "\n"))
  assert(assert(Fs.read(root .. "/a.md")) == text, "a check wrote the file")
  local fixing = fix.links(context, { root .. "/a.md" }, "write")
  assert(#fixing.broken == 0 and #fixing.would == 0, table.concat(fixing.broken, "\n"))
  assert(#fixing.rewritten == 1, tostring(#fixing.rewritten))
  local written = assert(Fs.read(root .. "/a.md"))
  assert(written == "Use [`Known.thing`] here.\n\n[`Known.thing`]: known.tl\n", written)
  local again = fix.links(context, { root .. "/a.md" }, "check")
  assert(#again.would == 0 and #again.broken == 0, table.concat(again.would, "\n"))
end

--- A check keeps each file's link verdict with what its links were told, and takes it again while each answer is the
--- same: a verdict planted under its key is what the next check says. Once an answer changes (the file a link names is
--- gone, a symbol it names is not known), the file's links are resolved again.
local function test_a_link_verdict_stands_while_each_answer_its_links_were_given_does(tmp: string)
  local root = assert(Fs.absolute(tmp))
  assert(Fs.write(root .. "/known.tl", ""))
  assert(Fs.write(root .. "/b.md", "# B\n"))
  assert(Fs.write(root .. "/a.md", "See [b](b.md#b), [`Known.thing`] and `Known.thing`.\n"))
  local symbols: {string: {link_resolve.Symbol}} = { ["Known.thing"] = { { module = "known", symbol = "Known.thing",
    file = "known.tl" } } }
  local memo = assert(Sqlite.memory())
  local kept = fix.link_memo_in(memo, "salt")
  local function check(known: {string: {link_resolve.Symbol}}): fix.Linked
    assert(check_memo.prepare(memo, "links"))
    local linked = fix.links(on_disk(root, known), { root .. "/a.md" }, "check", nil, kept)
    check_memo.finish(memo, "links")
    return linked
  end
  local first = check(symbols)
  assert(#first.broken == 0 and #first.would == 1, table.concat(first.broken, "\n") .. table.concat(first.would, "\n"))
  -- The kept rows hold the answers, and in place of what the file's links found, one line no resolution says.
  local rows = assert(memo:rows("SELECT key, value FROM check_memo WHERE kind = 'links'"))
  assert(#rows == 1, tostring(#rows))
  local value = support.nth(rows, 1):text(2)
  assert(value:find("\na\tk\t" .. root .. "/b.md\tfile", 1, true) ~= nil, value)
  local planted = value:gsub("\nw\t[^\n]*", "\nb\tplanted")
  assert(memo:run("UPDATE check_memo SET value = ?1 WHERE kind = 'links'", { { text = planted } }))
  local again = check(symbols)
  assert(#again.broken == 1 and again.broken[1] == "planted" and #again.would == 0, table.concat(again.broken, "\n"))
  -- A symbol no longer known: the file is resolved again.
  local unknown = check({})
  assert(#unknown.would == 0 and #unknown.broken == 1 and unknown.broken[1]:find("Known.thing does not resolve", 1, true) ~=
      nil, table.concat(unknown.broken, "\n"))
  -- Known again, then the file it links gone.
  assert(#check(symbols).broken == 0)
  assert(Fs.remove(root .. "/b.md"))
  local gone = check(symbols)
  assert(#gone.broken == 1 and gone.broken[1]:find("b.md#b does not resolve", 1, true) ~= nil,
    table.concat(gone.broken, "\n"))
  assert(memo:close())
end

--- While what the symbols and members were read from says the same ([`link_resolve.Context`]'s `symbols_said`), a kept
--- verdict stands without asking them again: a symbol gone from the lookup alone does not reopen it. Once that says
--- something else, the symbols are asked again, and a link to the symbol gone is broken.
local function test_a_link_verdict_stands_while_what_the_symbols_were_read_from_says_the_same(tmp: string)
  local root = assert(Fs.absolute(tmp))
  assert(Fs.write(root .. "/known.tl", ""))
  assert(Fs.write(root .. "/a.md", "See [`Known.thing`].\n"))
  local symbols: {string: {link_resolve.Symbol}} = { ["Known.thing"] = { { module = "known", symbol = "Known.thing",
    file = "known.tl" } } }
  local memo = assert(Sqlite.memory())
  local kept = fix.link_memo_in(memo, "salt")
  local function check(known: {string: {link_resolve.Symbol}}, said: string): fix.Linked
    assert(check_memo.prepare(memo, "links"))
    local context = on_disk(root, known)
    context.symbols_said = function(): string? return said end
    local linked = fix.links(context, { root .. "/a.md" }, "check", nil, kept)
    check_memo.finish(memo, "links")
    return linked
  end
  assert(#check(symbols, "one").broken == 0)
  local value = support.nth(assert(memo:rows("SELECT value FROM check_memo WHERE kind = 'links'")), 1):text(1)
  assert(value:find("\ny\tone", 1, true) ~= nil, value)
  assert(#check({}, "one").broken == 0, "the symbols were asked again")
  local moved = check({}, "two")
  assert(#moved.broken == 1 and moved.broken[1]:find("Known.thing does not resolve", 1, true) ~= nil,
    table.concat(moved.broken, "\n"))
  assert(memo:close())
end

--- Files under `root` whose links name a file, one that is gone and the symbols `Known.thing` and `Gone.thing`.
local function linking_files(root: string): {string}
  assert(Fs.write(root .. "/b.md", "# B\n"))
  local files: mut {string} = {}
  for index = 1, 12 do
    local file = root .. "/a" .. tostring(index) .. ".md"
    local target = if index % 3 == 0 then "gone.md" else "b.md#b" end
    local symbol = if index % 2 == 0 then "Known.thing" else "Gone.thing" end
    assert(Fs.write(file, "See [it](" .. target .. ") and [`" .. symbol .. "`].\n"))
    files[#files + 1] = file
  end
  return files
end

--- Copies of the process work out the link verdicts a memo lacks: the rows kept are those one process keeps, and the
--- run's own check finds what one process finds. Where the memo holds most of them, no copy is made.
local function test_copies_keep_the_link_verdicts_a_run_would_reach(tmp: string)
  local root = assert(Fs.absolute(tmp))
  assert(Fs.write(root .. "/known.tl", ""))
  local files = linking_files(root)
  local symbols: {string: {link_resolve.Symbol}} = { ["Known.thing"] = { { module = "known", symbol = "Known.thing",
    file = "known.tl" } } }
  local function context(): link_resolve.Context
    local made = on_disk(root, symbols)
    made.symbols_said = function(): string? return "said" end
    return made
  end
  local memo = assert(Sqlite.memory())
  local kept = fix.link_memo_in(memo, "salt")
  assert(check_memo.prepare(memo, "links"))
  local least, meminfo = fanout.least, fanout.meminfo
  fanout.least = 2
  fanout.meminfo = "MemAvailable: 67108864 kB\n"
  local ended = fanout.ended_well
  local function made(): integer
    return fix.fan_links(files, kept, function(): link_resolve.Context, nil
      return context(), nil
    end)
  end
  local copies = fanout.copies(#files, Proc.cpu_count(), 1)
  local first = made()
  local forked = fanout.ended_well > ended
  local held = assert(memo:rows("SELECT key, value FROM check_memo WHERE kind = 'links' ORDER BY key"))
  assert(memo:run("DELETE FROM check_memo WHERE key IN (SELECT key FROM check_memo ORDER BY key LIMIT 5)"))
  ended = fanout.ended_well
  local second = made()
  local again = fanout.ended_well > ended
  fanout.least, fanout.meminfo = least, meminfo
  if copies == 0 or not forked then
    Test.skip("no copy of the process can be forked here", "processors")
  end
  assert(first == #files, tostring(first))
  assert(second == 0 and not again, "copies were made for the few verdicts a memo lacks")
  local alone = assert(Sqlite.memory())
  assert(check_memo.prepare(alone, "links"))
  local by_itself = fix.links(context(), files, "check", nil, fix.link_memo_in(alone, "salt"))
  local own = assert(alone:rows("SELECT key, value FROM check_memo WHERE kind = 'links' ORDER BY key"))
  assert(#held == #own)
  for index, row in ipairs(own) do
    assert(support.nth(held, index):text(1) == row:text(1) and support.nth(held, index):text(2) == row:text(2))
  end
  local linked = fix.links(context(), files, "check", nil, kept)
  assert(#linked.broken == 10 and table.concat(linked.broken, "\n") == table.concat(by_itself.broken, "\n"),
    table.concat(linked.broken, "\n"))
end

--- Once the symbols cannot be read, no file's verdict is kept: not that of the file that met it, nor of one after it,
--- whose symbols the resolver says are unknown without a word of why.
local function test_no_link_verdict_is_kept_once_the_symbols_cannot_be_read(tmp: string)
  local root = assert(Fs.absolute(tmp))
  local files = linking_files(root)
  local memo = assert(Sqlite.memory())
  assert(check_memo.prepare(memo, "links"))
  local asked = 0
  local context = link_resolve.on_disk(root,
    function(_: string): {link_resolve.Symbol}?, string
      asked = asked + 1
      if asked == 1 then return nil, "disk I/O error" end
      return {}, ""
    end,
    function(_: string, _: string): {link_resolve.Symbol}?, string return {}, "" end,
    function(): string? return nil end)
  local linked = fix.links(context, files, "check", nil, fix.link_memo_in(memo, "salt"))
  assert(table.concat(linked.broken, "\n"):find("reading the symbols: disk I/O error", 1, true) ~= nil)
  local rows = assert(memo:rows("SELECT key FROM check_memo WHERE kind = 'links'"))
  assert(asked > 1 and #rows == 0, tostring(#rows) .. " verdicts were kept")
end

--- A verdict kept of symbols that name nothing is not kept again for symbols that have moved and cannot be read: to a
--- run that cannot read them, they answer as they did.
local function test_a_link_verdict_is_not_kept_again_from_symbols_that_cannot_be_read(tmp: string)
  local root = assert(Fs.absolute(tmp))
  local files = linking_files(root)
  local memo = assert(Sqlite.memory())
  assert(check_memo.prepare(memo, "links"))
  local function linked(said: string, symbols: function(_: string): ({link_resolve.Symbol}?, string)): string
    local context = link_resolve.on_disk(root, symbols,
      function(_: string, _: string): {link_resolve.Symbol}?, string return {}, "" end,
      function(): string? return nil end)
    context.symbols_said = function(): string? return said end
    return table.concat(fix.links(context, files, "check", nil, fix.link_memo_in(memo, "salt")).broken, "\n")
  end
  local function kept_of(said: string): integer
    return #assert(memo:rows("SELECT key FROM check_memo WHERE kind = 'links' AND instr(value, ?1) > 0", { { text = said } }))
  end
  local function none(_: string): {link_resolve.Symbol}?, string return {}, "" end
  linked("symbols one", none)
  assert(kept_of("symbols one") == #files, tostring(kept_of("symbols one")))
  local broken = linked("symbols two", function(_: string): {link_resolve.Symbol}?, string
    return nil, "disk I/O error"
  end)
  assert(broken:find("reading the symbols: disk I/O error", 1, true) ~= nil, broken)
  assert(kept_of("symbols two") == 0, "a verdict was kept again from symbols that could not be read")
  linked("symbols two", none)
  assert(kept_of("symbols two") == #files, tostring(kept_of("symbols two")))
end

--- A project's `static/` is carried verbatim: no Teal, template, Markdown
--- or other file under it is laid out, parsed or link-checked, whether the
--- run names it or the whole tree.
local function test_nothing_under_static_is_chosen(tmp: string)
  assert(Fs.mkdirs(tmp .. "/static/docs"))
  assert(Fs.write(tmp .. "/static/a.tl", "this is   not Teal {{\n"))
  assert(Fs.write(tmp .. "/static/p.tmpl", "{{ unclosed\n"))
  assert(Fs.write(tmp .. "/static/docs/readme.md", "[dead](nowhere.md)\n"))
  assert(Fs.write(tmp .. "/main.tl", "return 1\n"))
  local every = assert(chosen(tmp, {}))
  assert(#every.files == 1 and every.files[1] == "main.tl", table.concat(every.files, " "))
  assert(#every.templates == 0 and #every.checked == 0 and #every.refused == 0)
  for _, path in ipairs({ tmp .. "/static", tmp .. "/static/a.tl", tmp .. "/static/docs/readme.md" }) do
    local named = assert(chosen(tmp, { path }))
    assert(#named.files == 0 and #named.templates == 0 and #named.checked == 0, path)
    assert(#named.refused == 1 and named.refused[1]:find("carried verbatim", 1, true) ~= nil, path)
  end
end

--- A program's own `cmd/<name>/static/` is carried verbatim as `static/` is; a module beside it is the program's and
--- chosen.
local function test_nothing_under_a_programs_own_static_is_chosen(tmp: string)
  assert(Fs.mkdirs(tmp .. "/cmd/spam/static/docs"))
  assert(Fs.write(tmp .. "/cmd/spam/static/a.tl", "this is   not Teal {{\n"))
  assert(Fs.write(tmp .. "/cmd/spam/static/p.tmpl", "{{ unclosed\n"))
  assert(Fs.write(tmp .. "/cmd/spam/static/docs/readme.md", "[dead](nowhere.md)\n"))
  assert(Fs.write(tmp .. "/cmd/spam/main.tl", "return 1\n"))
  local every = assert(chosen(tmp, {}))
  assert(#every.files == 1 and every.files[1] == "cmd/spam/main.tl", table.concat(every.files, " "))
  assert(#every.templates == 0 and #every.checked == 0 and #every.refused == 0)
  for _, path in ipairs({ tmp .. "/cmd/spam/static", tmp .. "/cmd/spam/static/a.tl", tmp .. "/cmd/spam/static/docs/readme.md" }) do
    local named = assert(chosen(tmp, { path }))
    assert(#named.files == 0 and #named.templates == 0 and #named.checked == 0, path)
    assert(#named.refused == 1 and named.refused[1]:find("carried verbatim", 1, true) ~= nil, path)
  end
end

--- A Teal file of `source` in `tmp`, laid out by [`fix.lay_out_source`] (`checking`, `kept` and `layout` as it takes
--- them), and what it did.
local function laid_in(tmp: string, name: string, source: string, checking: boolean, kept?: laid.Kept,
                       layout?: Format.Layouter): fix.Laid, string
  local file = tmp .. "/" .. name
  assert(Fs.write(file, source))
  local chunk = assert(SyntaxNode.parse(source, file))
  return fix.lay_out_source(file, source, chunk, checking, kept, layout), file
end

--- A layout that is `text`, whatever the source: a faulty formatter.
local giving = FormatFixture.giving

--- A plain run writes the layout of a file and what it left is laid out: laying it out again writes nothing.
local function test_a_file_not_laid_out_is_written(tmp: string)
  local done, file = laid_in(tmp, "a.tl", "local   x=1\nprint( x )\n", false)
  assert(done.state == "written" and done.why == "", done.why)
  assert(assert(Fs.read(file)) == "local x = 1\nprint(x)\n", "the layout was not written")
  assert(done.text == "local x = 1\nprint(x)\n", "the later phases would read the text before")
  assert(assert(Fs.read(file)) == done.text)
  local again = fix.lay_out_source(file, done.text, done.chunk, false, nil)
  assert(again.state == "laid", again.state)
end

--- A check says the file is not laid out and writes nothing: the later phases read the file as it is.
local function test_a_check_leaves_a_file_not_laid_out_as_it_is(tmp: string)
  local source = "local   x=1\n"
  local done, file = laid_in(tmp, "a.tl", source, true)
  assert(done.state == "unlaid" and done.text == source, done.state)
  assert(assert(Fs.read(file)) == source, "a check wrote the file")
  assert(done.would == "local x = 1\n", tostring(done.would))
  local laid_out = laid_in(tmp, "b.tl", "local x = 1\n", true)
  assert(laid_out.state == "laid")
end

--- The diff of a layout names the file on both sides, and is cut after 40 lines with a count of the rest.
local function test_a_long_layout_diff_is_cut()
  local source: mut {string} = {}
  local would: mut {string} = {}
  for i = 1, 60 do
    source[i] = "local   x" .. tostring(i) .. "=1"
    would[i] = "local x" .. tostring(i) .. " = 1"
  end
  local diff = fix.layout_diff("a.tl", table.concat(source, "\n") .. "\n", table.concat(would, "\n") .. "\n")
  assert(diff:find("--- a.tl\n+++ a.tl\n@@", 1, true) == 1, diff)
  assert(diff:find("\n... %d+ more lines$") ~= nil, diff)
  local count = 0
  for _ in diff:gmatch("\n") do
    count = count + 1
  end
  assert(count == 40, tostring(count))
end

--- A faulty layout and why the formatter refuses it.
local record Refusal
  layout: string
  reason: string
end

--- A layout that is not the file, or not a fixed point, is a fault of the formatter: the file is left as it is, in a
--- plain run as in a check, with the formatter's reason.
local function test_a_refusal_never_writes_and_says_why(tmp: string)
  local source = "local x = 1 -- c\nlocal y = { 1, 2 }\n"
  local cases: {Refusal} = {
    { layout = "local x = 1\nlocal y = { 1, 2 }\n", reason = "the layout is not the same as the file" },
    { layout = "local x = 1 -- c\nlocal y = { 1 }\n", reason = "the layout is not the same as the file" },
    { layout = "local x = 1 -- c\nlocal y =  { 1, 2 }\n", reason = "not a fixed point" },
  }
  for _, case in ipairs(cases) do
    for _, checking in ipairs({ true, false }) do
      local done, file = laid_in(tmp, "r.tl", source, checking, nil, giving(case.layout))
      assert(done.state == "refused", done.state)
      assert(done.why:find(case.reason, 1, true) ~= nil and done.why:find("r.tl", 1, true) ~= nil, done.why)
      assert(assert(Fs.read(file)) == source, "a refused file was written")
      assert(done.text == source)
    end
  end
end

--- A file the memo holds as laid out is settled without the formatter, and one it does not is formatted: a memo that
--- holds the code of another formatter, or another text, misses.
local function test_the_memo_answers_a_file_it_holds_and_misses_one_it_does_not(tmp: string)
  local db = assert(Sqlite.memory())
  local kept = assert(laid.begin(db, "formatter one"))
  local source = "local x = 1\n"
  -- The faulty formatter would refuse a file laid out, if it were asked: the first run asks it.
  local refused = laid_in(tmp, "m.tl", source, false, kept, giving("local x = 2\n"))
  assert(refused.state == "refused", refused.state)
  -- Asked without the faulty one, the file is found laid out and kept.
  assert(laid_in(tmp, "m.tl", source, false, kept).state == "laid")
  -- A hit is not asked of any formatter.
  assert(laid_in(tmp, "m.tl", source, false, kept, giving("local x = 2\n")).state == "laid", "a hit asked the formatter")
  -- Another formatter, or another text, misses.
  laid.finish(kept, false)
  local other = assert(laid.begin(db, "formatter two"))
  assert(laid_in(tmp, "m.tl", source, false, other, giving("local x = 2\n")).state == "refused", "a formatter change hit")
  laid.finish(other, false)
  local again = assert(laid.begin(db, "formatter one"))
  assert(laid_in(tmp, "m.tl", source, false, again, giving("local x = 2\n")).state == "laid")
  assert(laid_in(tmp, "m.tl", "local x  =  1\n", false, again).state == "written", "a changed text hit")
  laid.finish(again, false)
end

--- A declaration file is laid out as one, a program as a program: the dialect is the name's.
local function test_a_declaration_file_is_laid_out_as_a_declaration_file(tmp: string)
  local source = "local  record R\n  x:   integer\n  yy:  string\nend\n\nreturn R\n"
  local done, file = laid_in(tmp, "r.d.tl", source, false)
  assert(done.state == "written", done.why)
  assert(assert(Fs.read(file)) == "local record R\n  x:   integer\n  yy:  string\nend\n\nreturn R\n", assert(Fs.read(file)))
  local kept = assert(laid.begin(assert(Sqlite.memory()), "s"))
  assert(laid_in(tmp, "r.d.tl", assert(Fs.read(file)), false, kept).state == "laid")
  -- Kept for a declaration file, not for a program of the same text.
  assert(laid_in(tmp, "r.tl", assert(Fs.read(file)), false, kept, giving("local record R\nend\n")).state == "refused")
end

--- A script that is executable stays so when its layout is written.
local function test_a_file_written_keeps_its_mode(tmp: string)
  local file = tmp .. "/script.tl"
  assert(Fs.write(file, "local   x=1\n"))
  assert(Fs.chmod(file, 0x1ed))
  local source = assert(Fs.read(file))
  local chunk = assert(SyntaxNode.parse(source, file))
  assert(fix.lay_out_source(file, source, chunk, false, nil).state == "written")
  assert(assert(Fs.read(file)) == "local x = 1\n")
  assert(assert(Fs.stat(file)).mode & 0xfff == 0x1ed, "the mode was lost")
end

--- A link is not written: a write would replace it with a copy and leave its target as it was.
local function test_a_link_is_not_written(tmp: string)
  local target = tmp .. "/real.tl"
  local link = tmp .. "/link.tl"
  assert(Fs.write(target, "local   x=1\n"))
  assert(Fs.symlink("real.tl", link))
  local source = assert(Fs.read(link))
  local chunk = assert(SyntaxNode.parse(source, link))
  local done = fix.lay_out_source(link, source, chunk, false, nil)
  assert(done.state == "linked" and done.why == "not written: " .. link .. " is a link; fix its target", done.why)
  assert(assert(Fs.readlink(link)) == "real.tl", "the link was replaced")
  assert(assert(Fs.read(target)) == "local   x=1\n")
  -- A check says only that it is not laid out.
  assert(fix.lay_out_source(link, source, chunk, true, nil).state == "unlaid")
  -- The target is laid out by naming it.
  assert(fix.lay_out_source(target, source, chunk, false, nil).state == "written")
  assert(assert(Fs.read(target)) == "local x = 1\n")
end

--- A file edited since it was read is not overwritten.
local function test_a_file_changed_while_being_laid_out_is_not_written(tmp: string)
  local file = tmp .. "/edited.tl"
  assert(Fs.write(file, "local   x=1\n"))
  local source = assert(Fs.read(file))
  local chunk = assert(SyntaxNode.parse(source, file))
  assert(Fs.write(file, "local   x=2\n"))
  local done = fix.lay_out_source(file, source, chunk, false, nil)
  assert(done.state == "changed" and done.why == "not written: " .. file .. " changed while being laid out", done.why)
  assert(assert(Fs.read(file)) == "local   x=2\n", "the edit was overwritten")
end

--- A named Teal file that identity rejects as an input is set apart for a check of its own, in a project that is not cosmic's:
--- the build never reads it. A file the build reads, or one inside cosmic's own tree, is not.
local function test_a_named_file_outside_the_build_is_set_apart_to_be_checked_alone(tmp: string)
  local dir = tmp .. "/project"
  assert(Fs.mkdirs(dir .. "/bin"))
  assert(Fs.mkdirs(dir .. "/lib"))
  assert(Fs.write(dir .. "/bin/a.tl", "return 1\n"))
  assert(Fs.write(dir .. "/lib/b.tl", "return 2\n"))
  assert(Fs.write(tmp .. "/stray.tl", "return 3\n"))
  local picked = assert(chosen(dir, { dir .. "/bin/a.tl", dir .. "/lib/b.tl", tmp .. "/stray.tl" }))
  local alone = assert(picked.alone)
  assert(#alone == 2 and alone[1] == dir .. "/bin/a.tl" and alone[2] == tmp .. "/stray.tl",
    "bin/a.tl and the file outside the root are checked alone, lib/b.tl is the build's: " .. table.concat(alone, ","))
  assert(#picked.files == 3, "each is laid out all the same")
end

--- The core's Teal in cosmic's own tree is never laid out, by name as by the whole tree, which passes core/ over: a run
--- that names a core test leaves lines the whole tree's check accepts. Elsewhere, and in a project's own core/, it is.
local function test_the_cores_teal_is_left_unlaid_in_the_own_tree_alone(tmp: string)
  local own = tmp .. "/own"
  assert(Fs.mkdirs(own .. "/core"))
  assert(Fs.mkdirs(own .. "/internal/build"))
  assert(Fs.write(own .. "/internal/build/importer.tl", "return {}\n"))
  assert(Fs.write(own .. "/core/a_test.tl", "for i = 1, 2 do print(i) end\n"))
  assert(fix.left_unlaid(own, own .. "/core/a_test.tl", true))
  assert(not fix.left_unlaid(own, own .. "/internal/build/importer.tl", true))
  assert(not fix.left_unlaid(own, own .. "/core/a_test.tl", false))
  assert(fix.left_unlaid(own .. "/", own .. "/internal/build/../../core/a_test.tl", true), "named another way, it is the same file")
  local every = assert(chosen(own, {}, true))
  for _, file in ipairs(every.files) do
    assert(file:sub(1, 5) ~= "core/", "the whole tree lays out " .. file)
  end
end

--- A note on the standard library fails a run of cosmic's own tree, whatever paths it covers; a note elsewhere, or in
--- a project that is not cosmic's own, is told and passes.
local function test_a_note_on_the_standard_library_fails_only_cosmics_own_tree(tmp: string)
  assert(Fs.mkdirs(tmp .. "/cosmic") and Fs.mkdirs(tmp .. "/internal/build"))
  local root = assert(Fs.absolute(tmp))
  assert(Fs.write(root .. "/cosmic/s.tl", "return {}\n") and Fs.write(root .. "/internal/build/x.tl", "return {}\n"))
  local on_library = root .. "/cosmic/s.tl:5: S.a: S.b (cosmic.s) is documented in nearly the same words"
  local elsewhere = root .. "/internal/build/x.tl:5: X.a: S.b (cosmic.s) is documented in nearly the same words"
  assert(fix.note_fails(root, on_library, true))
  assert(not fix.note_fails(root, on_library, false), "a project's own cosmic/ failed")
  assert(not fix.note_fails(root, elsewhere, true), "a note outside the standard library failed")
end

--- A run over the whole tree keeps what it read off each file laid out as it stands, so the next run parses none of
--- them: only a file that does not parse, and one whose text moved, are parsed again, and what the memo gives back is
--- what the parse gave. A run of `--changed` lays out only the files it names, and takes every other file's read from
--- the memo.
local function test_a_whole_run_parses_again_only_what_the_read_memo_does_not_hold(tmp: string)
  local root = tmp .. "/tree"
  assert(Fs.mkdirs(root .. "/cosmic"))
  -- The memos are in the tree's build directory, which a build makes.
  assert(Fs.mkdirs(Fs.dirname(build_paths.resolve(root).translate_check)))
  local laid_out = "--- Joins two names.\nlocal function join(a: string, b: string): string\n  return a .. b\nend\n\n" ..
    "return { join = join, n = #arg .. \" files\" }\n"
  local files = { root .. "/cosmic/a.tl", root .. "/cosmic/b.tl", root .. "/cosmic/c.tl" }
  assert(Fs.write(support.nth(files, 1), laid_out))
  assert(Fs.write(support.nth(files, 2), "local x = \n"))
  assert(Fs.write(support.nth(files, 3), "return 1\n"))
  local function picked(named: {string}, every?: fix.Chosen): fix.Chosen
    return { files = named, c_files = {}, flow_files = {}, checked = {}, refused = {}, templates = {}, whole = true,
      every = every }
  end
  local function read(run: fix.Chosen): fix.TealRead
    return fix.read_teal({ root = root, files = run.files, picked = run, checking = true, own = false, failed = false })
  end
  local first = read(picked(files))
  assert(first.parsed == 3 and #first.failures == 1 and #first.unlaid == 0, tostring(first.parsed))
  local candidates = assert(first.ready[support.nth(files, 1)], "a's functions are compared")

  local second = read(picked(files))
  assert(second.parsed == 1 and #second.failures == 1, "a hit parsed " .. tostring(second.parsed))
  local kept = assert(second.ready[support.nth(files, 1)], "the memo gives back a's candidates")
  assert(#kept == #candidates and assert(kept[1]).text == assert(candidates[1]).text, "the memo gives back what was read")
  assert(second.facts[support.nth(files, 1)] == nil, "what the links read stays in the memo")
  assert(second.read_salt ~= nil, "the links can recall what the memo keeps")

  assert(Fs.write(support.nth(files, 1), laid_out .. "-- moved\n"))
  local third = read(picked(files))
  assert(third.parsed == 2, "a moved text parsed " .. tostring(third.parsed))

  -- `--changed` naming c alone parses none of the others.
  local changed = read(picked({ support.nth(files, 3) }, picked(files)))
  assert(changed.parsed == 0, "a run of --changed parsed " .. tostring(changed.parsed))
end

--- A run over the whole of cosmic's own tree asks what main's checks passed; a project's run, and one over some files,
--- do not.
local function test_only_a_whole_run_of_the_own_tree_asks_what_main_checked(tmp: string)
  assert(Fs.mkdirs(Fs.dirname(build_paths.resolve(tmp).translate_check)))
  local files: mut {string} = {}
  for i = 1, fanout.least do
    local file = tmp .. "/file" .. tostring(i) .. ".tl"
    assert(Fs.write(file, "local   x = " .. tostring(i) .. "\nreturn x\n"))
    files[#files + 1] = file
  end
  local function asked(own: boolean, whole: boolean): integer
    local count = 0
    local run: fix.Chosen = { files = files, c_files = {}, flow_files = {}, checked = {}, refused = {}, templates = {},
      whole = whole }
    local read = fix.read_teal({ root = tmp, files = files, picked = run, checking = true, own = own, failed = false,
      landed = function(): Landed?
        count = count + 1
        return nil
      end })
    assert(#read.unlaid == #files)
    return count
  end
  assert(asked(false, true) == 0 and asked(true, false) == 0, "a run that is not whole, or not cosmic's, asked main")
  assert(asked(true, true) == 1)
end
