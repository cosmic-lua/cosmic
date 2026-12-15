--- What a worker whose module declares neither `store`, `tool` nor `nests`
--- reads of the program: a sealed database of its module's import
--- closure and the modules every worker loads (internal/build/test_key.tl's
--- `sealed_for`), so a module beyond them is found by no `Store` read, no
--- searcher called by hand and no `require`, whether the module's own test
--- makes it or a finalizer does after the hold on `require` is
--- lifted. internal/build/sealed_worker_store_test.tl holds that a module that
--- declares `store` still reads the whole program. A worker that the
--- runner marks as held (internal.build.confine's `held_variable`: a sandboxed one)
--- and that runs on no database fails the test, as does one in a run whose
--- program is no portable artifact, which the run's summary says; an
--- unmarked worker on none is skipped.
local Array = require("cosmic.array")
local Globals = require("cosmic.internal.globals")
local Store = require("cosmic.store")
local Test = require("cosmic.test")
local sealed_fixture = require("internal.build.sealed_fixture")

--- Modules of the tree this module's closure does not hold.
local outside <const>: {string} = { "cosmic.zip", "internal.build.writer", "internal.build.sealed_worker_store_test" }

--- Every way a worker reads the program for `name`, which finds it in none.
local function absent(name: string)
  local source, _ = Store.source(name)
  assert(source == nil, name .. ": its source is in the program")
  local bytecode, _ = Store.bytecode(name)
  assert(bytecode == nil, name .. ": its bytecode is in the program")
  assert(#assert(Store.requires(name)) == 0, name .. ": its imports are in the program")
  for _, db in ipairs(Store.databases()) do
    local rows = assert(db:rows(
      "SELECT count(*) FROM modules WHERE path = ?1", { { text = name } }))
    assert(Array.at(rows, 1):integer(1) == 0, name .. ": a database holds its row")
  end
  -- The searchers behind the runner's own hold on `require`, which stands
  -- first only while the test runs.
  for i, searcher in ipairs(package.searchers) do
    if i >= 2 then
      local loader = searcher(name)
      assert(type(loader) ~= "function", name .. ": a searcher loads it")
    end
  end
end

local function test_a_module_outside_the_closure_is_not_in_the_program()
  local _ = sealed_fixture.relaunch()
  for _, name in ipairs(outside) do
    absent(name)
  end
  local inside, _ = Store.bytecode("cosmic.store")
  assert(inside ~= nil, "a module of the closure is not")
  -- A `require` of a name made at run time, from a chunk of Lua: the parser refuses it in a typed file.
  local function dynamic_require(name: string): any
    local chunk = assert(load("return require((...))", "=dynamic_require", "t", Globals.table()))
    local value: any = chunk(name)
    return value
  end
  Test.raises(function() dynamic_require("cosmic." .. "zip") end, "outside the import closure")
end

--- What a [`Seeker`]'s finalizer found: "" when no module outside the closure loaded.
local record Outcome
  mut value: string
end

--- A table whose finalizer looks for the modules outside the closure, and writes what it found.
local class Seeker
  failure: Outcome
  function __gc(self)
    local ok, why = pcall(function()
      for _, name in ipairs(outside) do
        absent(name)
      end
    end)
    self.failure.value = if ok then "" else tostring(why) end
  end
end

--- The same from a finalizer, which a collection runs where the program calls,
--- once the test is over included.
local function test_a_finalizer_finds_no_module_outside_the_closure()
  local _ = sealed_fixture.relaunch()
  local failure: Outcome = { value = "not run" }
  do
    local _: Seeker = { failure = failure }
  end
  collectgarbage()
  collectgarbage()
  assert(failure.value == "", failure.value)
end
