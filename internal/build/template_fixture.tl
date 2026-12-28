--- Runs the module a template compiles to, for the tests of [`cosmic.template`]. Because `load` returns `any` and the
--- checker does not allow reading from `any`, Teal never holds the module table. A Lua chunk loads the module, finds
--- its `render`, and calls it. The fixture then checks that the return value is the string the caller asked for.
---
---     local page = template_fixture.load({ page = lua }, "page")
---     assert(page.markup({ title = "a<b" }) == "<h1>a&lt;b</h1>")

local Html = require("cosmic.html")
local Slots = require("cosmic.template.slots")

local record template_fixture
  --- A loaded module. Each call runs its `render`.
  record Module
    --- Returns the string `render` produces for `page`, for a `{{mode text}}` template. Raises if the result is not a
    --- string, or raises any error from `render`.
    text: function(page: any): string
    --- Returns the string of the markup `render` produces for `page` (an html template), read with `raw` from the
    --- module's [`cosmic.html`]. Raises if `render` returns a string, or raises any error from `render` or `raw`.
    markup: function(page: any): string
    --- Returns true if module `name` has been loaded or required so far.
    required: function(name: string): boolean
  end
end

--- Loads module `path` from `modules`, and loads each required module on its first `require`, each in its own
--- environment. When `globals` is given, that environment holds only those globals and `require`. Returns `render`
--- and a function that reports whether a module was required.
local LOAD <const> = [[
local modules, path, given, globals = ...
local loaded = {}
local required = {}
local own_require
local function environment()
  local env = {}
  if globals == nil then
    setmetatable(env, { __index = _ENV })
  else
    for _, name in ipairs(globals) do
      if _ENV[name] == nil then error("no global " .. name, 0) end
      env[name] = _ENV[name]
    end
  end
  env.require = own_require
  return env
end
function own_require(name)
  required[name] = true
  if given[name] ~= nil then return given[name] end
  if loaded[name] == nil then
    local source = modules[name]
    if source == nil then error("no module " .. name, 0) end
    local chunk, trouble = load(source, "=" .. name, "t", environment())
    if chunk == nil then error(name .. " does not load: " .. trouble .. "\n" .. source, 0) end
    loaded[name] = chunk()
  end
  return loaded[name]
end
local module = own_require(path)
if type(module) ~= "table" or type(module.render) ~= "function" then error(path .. " exports no render", 0) end
return module.render, function(name) return required[name] == true end
]]

local load_module = assert(load(LOAD, "=template_fixture", "t"))
local call = assert(load("local fn, value = ... return fn(value)", "=template_fixture", "t"))
local call_raw = assert(load([[
local render, given, page = ...
local made = render(page)
if type(made) == "string" then error("render returned a string, not markup", 0) end
return given["cosmic.html"].raw(made)
]], "=template_fixture", "t"))

--- Returns `value` as `any`, because a typed value becomes `any` only when passed as an argument.
local function untyped(value: any): any
  return value
end

--- Loads module `path` from `modules`, which maps each import path to its Lua source. Raises if a module is missing
--- or fails to load, or if `path` exports no `render`; if a module fails to load, the error names it with its text.
--- `given` maps import paths to the core modules a module may require, or to stand-ins for them. It defaults to
--- [`cosmic.html`] and [`cosmic.template.slots`]. `globals` lists the globals a module may read (all globals by
--- default); any other global except `require` reads as nil.
function template_fixture.load(modules: {string: string}, path: string, given?: any, globals?: {string}): template_fixture.Module
  local core = if given ~= nil then given else untyped({ ["cosmic.html"] = Html, ["cosmic.template.slots"] = Slots }) end
  local render, required = load_module(modules, path, core, globals)
  return {
    text = function(page: any): string
      local out = call(render, page)
      assert(out is string, path .. ": render returned a " .. type(out) .. ", not a string")
      return out
    end,
    markup = function(page: any): string
      local out = call_raw(render, core, page)
      assert(out is string, path .. ": raw returned a " .. type(out) .. ", not a string")
      return out
    end,
    required = function(name: string): boolean
      return call(required, name) == true
    end,
  }
end

return template_fixture
