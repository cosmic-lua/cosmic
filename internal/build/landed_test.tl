--- Tests of [`internal.build.landed`]: what main's checks passed is asked only outside CI, and a file or the code of a check
--- is the same only where every byte of it is.
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local fixture = require("internal.build.landed_fixture")

local _ = require("internal.build.c")

--- The sources of the checks, which one test looks for.
Test.policy{
  grants = {
    { path = "internal/", letters = "r" },
    { path = "cosmic/", letters = "r" },
    { path = "lang/", letters = "r" },
  },
}

local root = assert(Fs.absolute("."))

--- CI, and a run that asks to check as it does, holds no file for passed; nor does a tree with no merge base.
local function test_ci_and_a_tree_with_no_base_have_none(tmp: string)
  local source = fixture.new()
  source:hold(tmp, "a.tl", "return 1\n")
  assert(source:landed(tmp) ~= nil)
  assert(source:landed(tmp, { GITHUB_ACTIONS = "false" }) ~= nil)
  assert(source:landed(tmp, { GITHUB_ACTIONS = "true" }) == nil, "CI took a file for passed")
  assert(source:landed(tmp, { COSMIC_CORE_SALT = "bytes" }) == nil, "a run that checks as CI does took a file for passed")
  source.base = nil
  assert(source:landed(tmp) == nil)
end

local function test_a_file_is_the_same_by_its_bytes(tmp: string)
  local source = fixture.new()
  source:hold(tmp, "a.tl", "return 1\n")
  source:hold(tmp, "b.tl", "return 2\n")
  assert(Fs.write(tmp .. "/b.tl", "return 3\n"))
  assert(Fs.write(tmp .. "/new.tl", "return 4\n"))
  local landed = assert(source:landed(tmp))
  local same = landed:same({ "a.tl", "b.tl", "new.tl", "gone.tl" })
  assert(same["a.tl"] == true)
  assert(same["b.tl"] ~= true and same["new.tl"] ~= true and same["gone.tl"] ~= true)
  assert(landed:all({ "a.tl" }) and not landed:all({ "a.tl", "b.tl" }))
end

--- The code of a check is the same only where each module it loads is, and the compiler, what the core declares and the
--- choice of the files: each changed, or taken away.
local function test_code_is_the_same_where_its_whole_closure_is(tmp: string)
  local source = fixture.new()
  local modules = { "internal.build.markers" }
  source:hold_code(tmp, modules)
  local function runs(): boolean
    return assert(source:landed(tmp)):runs(modules)
  end
  assert(runs())
  for _, path in ipairs({ "lang/lexer.tl", "internal/build/markers.tl", "lang/stdlib.d.tl", "lang/codegen.tl",
      "internal/build/plans.tl", "internal/cosmic/text.d.tl", "core/syscalls.h", "core/process.h",
      "core/socket.h", "internal/build/fix/init.tl",
      "internal/build/fix/laid.tl" }) do
    local text = assert(source.files[path], path)
    assert(Fs.write(tmp .. "/" .. path, "-- changed\n"))
    assert(not runs(), "a change to " .. path .. " was not seen")
    assert(Fs.remove(tmp .. "/" .. path))
    assert(not runs(), path .. " was taken away and not missed")
    assert(Fs.write(tmp .. "/" .. path, text))
    assert(runs())
  end
  assert(Fs.write(tmp .. "/internal/cosmic/new.d.tl", "-- a binding\n"))
  assert(not runs(), "a new binding was not seen")
end

--- Every module the code of the C checks loads or names a type of is a file of this tree by its name: one that were not
--- would have all the C checked again, and nothing would say so.
local function test_the_code_of_the_c_checks_is_found_in_this_tree()
  local source = fixture.new()
  source.agrees = true
  local landed = assert(source:landed(root))
  assert(landed:runs({ "internal.build.c" }))
end

--- A module of a directory is every file in it but the tests.
local function test_a_directorys_module_is_every_file_in_it(tmp: string)
  local source = fixture.new()
  local modules = { "internal.build.markers" }
  source:hold_code(tmp, modules)
  assert(Fs.remove(tmp .. "/lang/lexer.tl"))
  source.files["lang/lexer.tl"] = nil
  source:hold(tmp, "lang/lexer/init.tl", "-- one\n")
  source:hold(tmp, "lang/lexer/part.tl", "-- two\n")
  local function runs(): boolean
    return assert(source:landed(tmp)):runs(modules)
  end
  assert(runs())
  assert(Fs.write(tmp .. "/lang/lexer/part_test.tl", "-- a test\n"))
  assert(runs(), "a test is no part of the module")
  assert(Fs.write(tmp .. "/lang/lexer/new.tl", "-- three\n"))
  assert(not runs(), "a file put in the directory was not seen")
  assert(Fs.remove(tmp .. "/lang/lexer/new.tl"))
  assert(Fs.remove(tmp .. "/lang/lexer/part.tl"))
  assert(not runs(), "a file taken out of the directory was not seen")
end

local function test_a_file_taken_away_is_missed_by_its_path(tmp: string)
  local source = fixture.new()
  source:hold(tmp, "a.h", "int a;\n")
  source:hold(tmp, "b.tl", "return 1\n")
  local landed = assert(source:landed(tmp))
  assert(Fs.remove(tmp .. "/b.tl"))
  assert(landed:keeps({ "%.[ch]$" }))
  assert(Fs.remove(tmp .. "/a.h"))
  assert(not landed:keeps({ "%.[ch]$" }))
end
