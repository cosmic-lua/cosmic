--- The tests of [`internal.build.tree_program`], the program the pins are measured over and the build's own pipeline checks against: which files
--- are modules, the globals, the bindings of C, and the calls the build completes.
local Driver = require("internal.build.driver")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local TreeProgram = require("internal.build.tree_program")
local withheld = require("internal.build.withheld")
local support = require("internal.build.test_support_fixture")

Test.policy{ grants = {
  { path = "lang/stdlib.d.tl", letters = "r" }, { path = "lang/prelude.d.tl", letters = "r" },
  { path = "core/syscalls.h", letters = "r" }, { path = "core/process.h", letters = "r" },
  { path = "core/socket.h", letters = "r" }, { path = "core", letters = "r" },
} }

--- The files of the sources of `index`, in order, as one line.
local function files_of(index: Driver.Index): string
  local files: mut {string} = {}
  for _, source in ipairs(index.sources) do
    files[#files + 1] = source.filename
  end
  return table.concat(files, " ")
end

local function test_the_programs_of_testdata_are_left_out_of_the_program()
  local index = TreeProgram.index({
    { "testdata/t.tl", "return 2\n" }, { "ci/testdata/b/c.tl", "return 3\n" },
    { "x/testdata/y.tl", "return 4\n" }, { "mytestdata/a.tl", "return 6\n" },
    { "lang/a.tl", "local x = 1\nreturn x\n" },
    { "doc/guides/g.md", "return 7\n", "doc.guides.g" }, { "gen/s.d.tl", "return 8\n", "cosmic.s", "core/s.h" },
  }, {})
  local kept = files_of(index)
  assert(kept == "mytestdata/a.tl lang/a.tl doc/guides/g.md gen/s.d.tl", kept)
  assert(assert(index.by_module["doc.guides.g"]).filename == "doc/guides/g.md")
  assert(assert(index.by_module["cosmic.s"]).pinned == "core/s.h")
end

local function test_the_globals_are_the_prelude_and_the_library_less_what_the_runtime_withholds()
  local made = TreeProgram.tree_globals(".")
  assert(#made.sources == 2)
  local prelude, stdlib = assert(made.sources[1]), assert(made.sources[2])
  assert(prelude.module == "lang.prelude" and stdlib.module == "lang.stdlib")
  assert(prelude.filename == "lang/prelude.d.tl" and stdlib.filename == "lang/stdlib.d.tl")
  assert(prelude.text == assert(Fs.read("lang/prelude.d.tl")) and stdlib.text == assert(Fs.read("lang/stdlib.d.tl")))
  local globals = Driver.globals(made.sources, made.adjust)
  for _, kept in ipairs({ "string", "table", "math", "metatable", "Coroutine", "_G", "print" }) do
    assert(globals[kept] ~= nil, kept .. " is no global")
  end
  for _, name in ipairs(withheld.globals) do
    assert(globals[name] == nil, name .. " is a global")
  end
  -- `userdata` marks a record in the new grammar and is no type, and the prelude declares no `interface`
  assert(globals["userdata"] == nil and globals["interface"] == nil)
end

local function test_a_tree_without_the_prelude_has_the_library_alone_and_nothing_withdrawn_from_it(tmp: string)
  assert(Fs.mkdirs(tmp .. "/lang"))
  assert(Fs.write(tmp .. "/lang/stdlib.d.tl", (assert(Fs.read("lang/stdlib.d.tl")))))
  local alone = TreeProgram.tree_globals(tmp)
  assert(#alone.sources == 1 and assert(alone.sources[1]).module == "lang.stdlib")
  local only = Driver.globals(alone.sources, alone.adjust)
  assert(only["string"] ~= nil and only["metatable"] == nil and only["_G"] ~= nil)
  -- and with no library either, only what the runtime adds
  local none = TreeProgram.tree_globals(tmp .. "/none")
  assert(#none.sources == 0 and Driver.globals(none.sources, none.adjust)["_G"] ~= nil)
  -- the texts alone make the same globals
  local texts = TreeProgram.globals(nil, "do\n  global record Seen\n  end\nend\n")
  assert(#texts.sources == 1 and Driver.globals(texts.sources, texts.adjust)["Seen"] ~= nil)
end

local function test_a_binding_of_c_is_typed_where_the_tree_declares_it_and_untyped_where_nothing_does()
  local globals = TreeProgram.tree_globals(".")
  local none = TreeProgram.build(TreeProgram.index({}, {}), globals)
  for _, name in ipairs({ "cosmic.sys", "internal.cosmic.process", "internal.cosmic.socket" }) do
    assert(none.program.external[name] == true, name)
  end
  local bindings = TreeProgram.bindings_of(".")
  assert(#bindings == 3)
  local typed = TreeProgram.build(TreeProgram.index(bindings, {}), globals)
  local names: mut {string} = {}
  for _, entry in ipairs(bindings) do
    names[#names + 1] = assert(entry[3])
    assert(typed.program.external[assert(entry[3])] ~= true)
    -- the file they stand for, the module, and the header the ceilings are kept under
    assert(support.nth(entry, 1):find("%.d%.tl$") ~= nil and support.nth(entry, 4):find("^core/%w+%.h$") ~= nil, support.nth(entry, 1) .. " " .. support.nth(entry, 4))
  end
  -- a provider that returns one is a declaration too
  local provided = TreeProgram.build(TreeProgram.index({}, {}), globals, false, nil, function(module: string): Driver.Source?
    return if module == "cosmic.sys" then Driver.declarations(module, "cosmic/sys.d.tl", "local record S\nend\nreturn S\n", {}) else nil end
  end)
  assert(provided.program.external["cosmic.sys"] ~= true and provided.program.external["internal.cosmic.process"] == true)
  -- the declarations the headers give have no error of their own: no ceiling holds them
  typed:lower(names)
  for _, name in ipairs(names) do
    local result = assert(typed:result(name, false))
    assert(not result.broken and #result.errors == 0, name .. ": " .. tostring(result.errors[1] and support.nth(result.errors, 1).msg))
  end
end

local function test_a_module_without_a_call_to_resolve_is_left_as_it_is_and_one_the_build_lacks_is_refused()
  local build = Driver.new({ globals = {}, adjust = nil, external = {}, types = false })
  build:provide(Driver.files(TreeProgram.index({
    { "a.tl", "local record R\n  n: integer\nend\nreturn R\n" },
    { "b.tl", "return 2\n" },
  }, {})))
  assert(#assert(TreeProgram.splice(build, "a", "a.tl")) == 0 and #assert(TreeProgram.splice(build, "b", "b.tl")) == 0)
  local lacking, why = TreeProgram.splice(build, "nowhere", "nowhere.tl")
  assert(lacking == nil and why:find("nowhere.tl", 1, true) ~= nil, tostring(why))
  assert(build:parsed("a") ~= nil and not assert(build:parsed("a")).broken)
end

local function test_a_splice_keeps_of_what_it_lowered_in_passing_only_the_modules_with_calls_of_their_own()
  local index = TreeProgram.index({
    { "cosmic/shape.tl", "return {}\n" },
    { "main.tl", "-- record_of\nlocal Shape = require(\"cosmic.shape\")\nlocal a = require(\"lib.a\")\n" ..
        "local b = require(\"lib.b\")\nlocal c = require(\"lib.c\")\nreturn { Shape, a, b, c }\n" },
    { "lib/a.tl", "return 1\n" },
    { "lib/b.tl", "-- record_of\nreturn 2\n" },
    { "lib/c.tl", "-- record_of\nlocal a = require(\"lib.a\")\nreturn a\n" },
  }, {})
  local build = Driver.new({ globals = {}, adjust = nil, external = {}, types = false })
  build:provide(Driver.files(index))
  local done, why = TreeProgram.splice(build, "main", "main.tl")
  assert(done ~= nil, why)
  local scratch = build:scratch()
  -- lib.b and lib.c have calls of their own, which their own splices read, so they are held
  assert(not scratch:retired("lib.b") and not scratch:retired("lib.c"))
  assert(scratch:retired("main") and scratch:retired("lib.a"))
  -- a module that names record_of and requires no resolver's module has nothing to splice, and lowers nothing
  local other = Driver.new({ globals = {}, adjust = nil, external = {}, types = false })
  other:provide(Driver.files(index))
  assert(#assert(TreeProgram.splice(other, "lib.c", "lib/c.tl")) == 0)
  assert(not other:scratch():retired("lib.a"))
end

local function test_a_module_meant_for_a_name_is_none_that_requires_the_file_directly_or_not()
  local index = Driver.index({
    { "app/main.tl", "return 1\n" },
    { "one/box.tl", "local Main = require(\"app.main\")\nreturn Main\n" },
    { "two/box.tl", "local Hop = require(\"app.hop\")\nreturn Hop\n" },
    { "app/hop.tl", "local Main = require(\"app.main\")\nreturn Main\n" },
    { "three/box.tl", "local Loop = require(\"app.loop\")\nreturn Loop\n" },
    -- a cycle of requires that never reaches the file ends the walk
    { "app/loop.tl", "local Back = require(\"app.back\")\nreturn Back\n" },
    { "app/back.tl", "local Loop = require(\"app.loop\")\nreturn Loop\n" },
  }, function(_: string): boolean return false end)
  local found = TreeProgram.meant(index, true)("box", "app/main.tl")
  assert(#found == 1 and found[1] == "`three.box` (three/box.tl)", table.concat(found, ", "))
  -- from a file none of them requires, each is a module it may have meant
  local other = TreeProgram.meant(index, true)("box", "app/other.tl")
  assert(#other == 3, table.concat(other, ", "))
end
