--- The test worker's count of calls to `assert`, kept by a counting `assert`
--- of the core's own (core/assertions.c) rather than a Lua wrapper: a
--- wrapper's `return assert(...)` is a tail call, which loses the frame
--- whose position a failure reports.

local type Raw = require("internal.cosmic.assertions")

--- The counting `assert`, handed to this module only when it loads from
--- the binary's own tree (core/store.c's `raw_modules`).
local extra: any = select(2, ...) -- checked: any_use
local raw: Raw
if type(extra) == "table" then
  raw = extra as Raw -- checked: cast_refused
else
  raw = require("internal.cosmic.assertions")
end

-- Lua's own `assert`, taken before [`install`] replaces it.
local lua_assert = assert -- checked: overload_value

local record assertions
  --- Lua's own `assert`, as it was when this module loaded: what the
  --- counting one must match exactly. Typed `any` because it returns
  --- every argument it is given, which no exported function here may;
  --- callers cast it.
  mut lua_assert: any

  --- Replaces the globals `assert` and `must` (which `v!` calls) with the counting ones, for the life of
  --- the process. Install it before a test's module loads, so a module that
  --- captures `local assert = assert` as it loads holds it.
  install: function()

  --- Calls to `assert` and `must` since [`reset`].
  mut count: function(): integer

  --- Starts the count again from 0.
  mut reset: function()
end

local state <const> = { installed = false }

function assertions.install()
  if state.installed == true then return end
  state.installed = true
  local counting: {string: function(...: any): any...} = { assert = raw.assert, must = raw.must }
  for name, f in pairs(counting) do
    rawset(_G as mut {string:function(...: any): any...}, name, f) -- checked: cast_refused, unchecked_binding
  end
end

assertions.lua_assert = lua_assert
assertions.count = raw.count
assertions.reset = raw.reset

return assertions
