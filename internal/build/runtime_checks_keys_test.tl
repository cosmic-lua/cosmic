--- A compile with run-time checks ([`importer.compile`]'s `checks`) and one
--- without share no cache entry: not the working database's, and not the
--- compiles every checkout shares ([`internal.build.shared_compiles`]). Each is
--- keyed by a compiler of its own ([`importer.checked_tool`]), so a module
--- taken from either cache is the Lua the run asked for.

local Fs = require("cosmic.fs")
local type Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local importer = require("internal.build.importer")
local code_identity = require("internal.build.code_identity")
local shared_compiles = require("internal.build.shared_compiles")
local work = require("internal.build.work")

Test.policy{ grants = { { path = "core", letters = "r" } } }

local library = table.concat({
  "local record Lib",
  "end",
  "function Lib.double(n: integer?): integer",
  "  if n ~= nil then",
  "    return n * 2",
  "  end",
  "  return 0",
  "end",
  "return Lib",
  "",
}, "\n")

--- A fixture project of one typed module under `root`.
local function project(root: string)
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/lib.tl", library))
end

--- Compiles the project at `root` with or without checks, through the
--- compiles shared by the cache at `cache`, and returns the result.
local function compile(root: string, cache: string, checks: boolean): importer.Result
  project(root)
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = false }))
  local result, trouble = importer.compile(handle,
    "keys-test",
    false,
    shared_compiles.for_build({ COSMIC_BUILD_CACHE = cache }),
    checks)
  work.close(handle)
  return (assert(result, trouble))
end

--- The module `lib` of `result`.
local function lib(result: importer.Result): importer.Module
  for _, m in ipairs(result.modules) do
    if m.path == "lib" then return m end
  end
  error("no module lib compiled")
end

local function checks_in(m: importer.Module): boolean
  return (m.lua or ""):find("__fact", 1, true) ~= nil
end

--- The compiler a checked compile is keyed by is not the one it is
--- without, and is one value for one: no key a checked compile makes is
--- a key an unchecked one makes.
local function test_a_checked_compile_is_keyed_by_a_compiler_of_its_own()
  assert(importer.checked_tool("t") ~= "t")
  assert(importer.checked_tool("t") == importer.checked_tool("t"))
  assert(importer.checked_tool("t") ~= importer.checked_tool("u"))
end

--- The checks the new checker's generator writes (the calls of `__fact`) are another Lua than the fork's, and so another
--- compiler of a key: a compile cached with one is never taken for the other, or for none.
local function test_a_compile_with_fact_wraps_is_keyed_apart_from_the_forks_checks_and_from_none()
  local wraps = importer.checked_tool("t", true)
  assert(wraps ~= importer.checked_tool("t") and wraps ~= "t")
  assert(wraps == importer.checked_tool("t", true))
  assert(wraps ~= importer.checked_tool("u", true))
  assert(importer.checked_tool("t", false) == importer.checked_tool("t"))
end

--- The same source compiles to two keys and two Luas, and the shared
--- cache gives neither to the other: a compile of one kind is taken from
--- it only when an entry of that kind was kept.
local function test_no_cache_entry_is_shared_between_the_two(tmp: string)
  local cache = tmp .. "/cache/cache.db"
  local plain = compile(tmp .. "/plain", cache, false)
  assert(plain.compiled > 0 and plain.shared == 0)
  local first = lib(plain)
  assert(not checks_in(first), "an unchecked compile carries a check")

  -- Nothing the unchecked compile kept is shared with the checked one.
  local checked = compile(tmp .. "/checked", cache, true)
  assert(checked.shared == 0 and checked.compiled > 0,
    "a checked compile took an unchecked entry: " .. tostring(checked.shared) .. " shared")
  local second = lib(checked)
  assert(checks_in(second), "a checked compile carries no check")
  assert(first.key ~= second.key, "one key for a module with and without checks")
  assert(checked.tool == importer.checked_tool(code_identity.coded("keys-test"), true) and plain.tool == code_identity.coded("keys-test"))

  -- Each kind then stands on the entry of its own.
  local plain_again = compile(tmp .. "/plain-again", cache, false)
  assert(plain_again.compiled == 0 and plain_again.shared == #plain_again.modules,
    tostring(plain_again.compiled) .. " compiled, " .. tostring(plain_again.shared) .. " shared")
  assert(not checks_in(lib(plain_again)), "an unchecked compile took a checked entry")
  local checked_again = compile(tmp .. "/checked-again", cache, true)
  assert(checked_again.compiled == 0 and checked_again.shared == #checked_again.modules,
    tostring(checked_again.compiled) .. " compiled, " .. tostring(checked_again.shared) .. " shared")
  assert(checks_in(lib(checked_again)), "a checked compile took an unchecked entry")
end

--- The working database holds both kinds under their own keys: a checked compile reads no row of an unchecked one, and
--- leaves those rows for the next unchecked one to stand on.
local function test_the_working_database_keeps_the_two_apart(tmp: string)
  local root = tmp .. "/project"
  project(root)
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = false }))
  local plain = assert(importer.compile(handle, "keys-test", false, nil, false))
  local checked = assert(importer.compile(handle, "keys-test", false, nil, true))
  assert(checked.compiled == #checked.modules and checked.cached == 0,
    "a checked compile read the unchecked rows: " .. tostring(checked.cached) .. " cached")
  assert(checks_in(lib(checked)) and not checks_in(lib(plain)))
  local again = assert(importer.compile(handle, "keys-test", false, nil, false))
  assert(again.compiled == 0 and again.cached == #again.modules, "the unchecked rows are gone")
  assert(lib(again).key == lib(plain).key)
  work.close(handle)
end

--- A checked compile told which modules want the checks writes them there alone. Any other module is the unchecked
--- compile's, under its key, unless its checked compile stands here already.
local function test_the_checks_are_written_where_they_are_wanted(tmp: string)
  local root = tmp .. "/project"
  project(root)
  assert(Fs.write(root .. "/other.tl", library))
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = false }))
  local plain = assert(importer.compile(handle, "keys-test", false, nil, false))
  local function wanted(names: {string:boolean}?): importer.Result
    return (assert(importer.compile(handle, "keys-test", false, nil, true, nil, nil,
      function(_: Sqlite.Handle, modules: {importer.Module}): {string:boolean}?, string
        assert(#modules == 2)
        return names, ""
      end)))
  end
  local function key_of(result: importer.Result, name: string): string
    for _, m in ipairs(result.modules) do
      if m.path == name then return (assert(m.key)) end
    end
    error("no module " .. name)
  end
  local some = wanted({ lib = true })
  assert(some.compiled == 1 and some.cached == 1, tostring(some.compiled) .. " compiled")
  assert(checks_in(lib(some)) and some.fact_wraps > 0)
  local unchecked = assert(some.unchecked)
  assert(unchecked["other"] == true and unchecked["lib"] == nil)
  assert(key_of(some, "other") == key_of(plain, "other") and key_of(some, "lib") ~= key_of(plain, "lib"))
  -- Every module, where the caller names none; and what stands here with its checks stays so.
  local whole = wanted(nil)
  assert(whole.unchecked == nil and whole.compiled == 1 and key_of(whole, "lib") == key_of(some, "lib"))
  local after = wanted({ lib = true })
  assert(after.compiled == 0 and next(assert(after.unchecked)) == nil and key_of(after, "other") == key_of(whole, "other"))
  work.close(handle)
end

--- The same where many modules are compiled at once, and what each compile offers the other checkouts is what it is: one
--- that wants the checks of another module takes neither from the cache as the other's.
local function test_a_compile_at_once_writes_the_checks_where_they_are_wanted(tmp: string)
  local cache = tmp .. "/cache/compiles.db"
  local function compiled(name: string, wanted: string): importer.Result, integer
    local root = tmp .. "/" .. name
    project(root)
    assert(Fs.write(root .. "/other.tl", library))
    local shared = assert(shared_compiles.for_build({ COSMIC_BUILD_CACHE = cache }))
    local count = 0
    -- The copies' compiles, made here one after another.
    local at_once: importer.Shared = { ...shared,
      fan = function(due: {importer.Module}, _: boolean,
                     make: function(m: importer.Module, rest: {string:boolean}): importer.Shared.Compile?):
        importer.Shared.Fanned?
        local made: mut {string:importer.Shared.Compile} = {}
        local rest: mut {string:boolean} = {}
        for _, m in ipairs(due) do
          rest[m.path] = true
        end
        for _, m in ipairs(due) do
          rest[m.path] = nil
          made[m.path] = assert(make(m, rest))
          count = count + 1
        end
        return { look = function(m: importer.Module): importer.Shared.Compile?
          return made[m.path]
        end,
          close = function() end }
      end }
    local handle = assert(work.open(root))
    assert(work.stage(handle, { own = false }))
    local result = assert(importer.compile(handle, "keys-test", false, at_once, true, nil, nil,
      function(_: Sqlite.Handle, _: {importer.Module}): {string:boolean}?, string
        return { [wanted] = true }, ""
      end))
    work.close(handle)
    for _, m in ipairs(result.modules) do
      assert(checks_in(m) == (m.path == wanted), name .. ": " .. m.path)
    end
    return result, count
  end
  local first, first_count = compiled("first", "lib")
  assert(first_count == 2 and first.fact_wraps > 0, tostring(first_count) .. " compiled at once")
  local _, second_count = compiled("second", "other")
  assert(second_count == 2, tostring(second_count) .. " compiled at once")
  local third, third_count = compiled("third", "lib")
  assert(third_count == 0 and third.shared == 2, tostring(third.shared) .. " shared")
end

--- A caller that cannot say which modules want the checks stops the compile.
local function test_a_compile_that_cannot_learn_what_to_check_fails(tmp: string)
  local root = tmp .. "/project"
  project(root)
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = false }))
  local result, trouble = importer.compile(handle, "keys-test", false, nil, true, nil, nil,
    function(_: Sqlite.Handle, _: {importer.Module}): {string:boolean}?, string
      return nil, "not today"
    end)
  work.close(handle)
  assert(result == nil and trouble == "not today", trouble)
end

--- The module that holds the hook the checks call is compiled without
--- them: with, its own typed functions would call the hook, which would
--- call itself, and every test of a checked run would fail.
local function test_the_module_holding_the_hook_is_compiled_without_checks(tmp: string)
  local root = tmp .. "/project"
  project(root)
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.write(root .. "/internal/build/test_worker.tl", library))
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = false }))
  -- Unjudged: the discipline holds this file to the exemptions the tree's own module of the name has.
  local result, trouble = importer.compile(handle, "keys-test", true, nil, true)
  work.close(handle)
  assert(result ~= nil, trouble)
  local seen: mut {string:boolean} = {}
  for _, m in ipairs(result.modules) do
    seen[m.path] = checks_in(m)
  end
  assert(seen.lib == true, "a module was not checked") -- checked: map_field
  assert(seen["internal.build.test_worker"] == false, "the hook's module carries checks")
end
