--- A project tree may hold neither of the standard library's directories: `cosmic/` nor `internal/cosmic/`, whose
--- module names the binary resolves ahead of a project's ([`internal.cosmic.library_names`]). Nor may a module of `lang/` have
--- the name of one of the checker's.

local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local importer = require("internal.build.importer")
local work = require("internal.build.work")

Test.policy{ grants = { { path = "core", letters = "r" } }, timeout = 30 }

--- Why deriving a project tree that holds `file` stops, a refusal of the tree.
local function refusal(root: string, file: string): string
  local dir = Fs.dirname(root .. "/" .. file)
  assert(Fs.mkdirs(dir))
  assert(Fs.write(root .. "/main.tl", "print(1)\n"))
  assert(Fs.write(root .. "/" .. file, "return {}\n"))
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = false }))
  local outcome: importer.Outcome = { refused = false }
  local parses, why = importer.derive(handle, nil, nil, outcome)
  work.close(handle)
  assert(parses == nil, file .. " was derived")
  assert(outcome.refused, "the derive did not say it refused the tree: " .. why)
  return why
end

local function test_a_project_may_not_hold_the_library_internals_directory(tmp: string)
  local why = refusal(tmp, "internal/cosmic/shadow.tl")
  assert(why:find("the 'internal/cosmic' directory is reserved for cosmic's own tree", 1, true) ~= nil, why)
end

local function test_a_project_may_not_hold_the_library_directory(tmp: string)
  local why = refusal(tmp, "cosmic/shadow.tl")
  assert(why:find("the 'cosmic' directory is reserved for cosmic's own tree", 1, true) ~= nil, why)
end

local function test_a_project_may_not_name_a_module_as_the_checker_does(tmp: string)
  local why = refusal(tmp, "lang/ast.tl")
  assert(why == "lang/ast.tl: cosmic has a module `lang.ast` of its own, and would run it in place of this one: give the " ..
      "file another name", why)
end

local function test_a_project_may_have_a_lang_directory(tmp: string)
  assert(Fs.mkdirs(tmp .. "/lang"))
  assert(Fs.write(tmp .. "/lang/french.tl", "return {}\n"))
  local handle = assert(work.open(tmp))
  assert(work.stage(handle, { own = false }))
  local parses, why = importer.derive(handle)
  work.close(handle)
  assert(parses ~= nil, why)
end

local function test_a_project_keeps_its_own_root_internal_directory(tmp: string)
  assert(Fs.mkdirs(tmp .. "/internal/util"))
  assert(Fs.write(tmp .. "/main.tl", "print(1)\n"))
  assert(Fs.write(tmp .. "/internal/util/x.tl", "return {}\n"))
  local handle = assert(work.open(tmp))
  assert(work.stage(handle, { own = false }))
  local parses, why = importer.derive(handle)
  work.close(handle)
  assert(parses ~= nil, why)
end
