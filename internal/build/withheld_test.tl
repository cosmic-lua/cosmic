--- The names cosmic's runtime removes, spelled apart from the catalog ([`cosmic.removed`]) in [`internal.build.withheld`] so that a compile
--- is decided by that module alone, are the very names the catalog lists, in its order.

local Removed = require("cosmic.removed")
local type Scopes = require("lang.scopes")
local withheld = require("internal.build.withheld")

local function test_the_withheld_globals_are_the_catalog_s_order()
  assert(#withheld.globals == #Removed.order,
    table.concat(withheld.globals, " ") .. " against " .. table.concat(Removed.order, " "))
  for i, name in ipairs(Removed.order) do
    assert(withheld.globals[i] == name, tostring(i) .. ": " .. tostring(withheld.globals[i]) ..
        " against the catalog's " .. name)
  end
end

local function test_the_withheld_package_fields_are_the_catalog_s_order()
  assert(table.concat(withheld.package_fields, " ") == table.concat(Removed.package_fields, " "))
end

--- The adjustment the tree's build and the seed's make to the globals takes each withheld name away and adds `_G`.
local function test_the_adjustment_takes_the_withheld_names_away_and_adds_g()
  local globals: mut {string: Scopes.Global} = {
    os = { space = "value", const = false }, print = { space = "value", const = false },
  }
  withheld.adjust(globals)
  assert(globals["os"] == nil, "a withheld name stayed")
  assert(globals["print"] ~= nil, "a name the runtime keeps went")
  local g = globals["_G"]
  assert(g ~= nil and g.space == "value", "_G was not added")
end
