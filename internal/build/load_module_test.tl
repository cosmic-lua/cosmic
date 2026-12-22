local Test = require("cosmic.test")
local LoadModule = require("internal.build.load_module")

Test.policy{}

local function test_load_answers_what_require_answers()
  assert(LoadModule.load("internal.build.load_module") == LoadModule, "load answered another table than require")
end

local function test_load_raises_for_a_module_none_holds()
  local found, _ = pcall(LoadModule.load, "no.such.module")
  assert(not found, "load of a module no database holds answered")
end

--- A module already loaded is returned as it stands, and the refusal of one no database holds is `require`'s own.
local function test_run_returns_and_refuses_as_require_does()
  assert(LoadModule.run("internal.build.load_module", { "a" }) == LoadModule, "run loaded a module again")
  local found, why = pcall(LoadModule.run, "no.such.module", { "a" })
  assert(not found and tostring(why):find("no module 'no.such.module' in the store", 1, true) ~= nil, tostring(why))
end
