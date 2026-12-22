--- Runs the module a template compiles to, for the tests of [`cosmic.template`]. What `load` returns is `any`, which the
--- checker lets nothing be read from, so the module's table is never held in Teal: a chunk of Lua loads the module, finds
--- its `render` and calls it, and what comes back is tested to be the string a caller asked for.
---
---     local page = template_fixture.load({ page = lua }, "page", Html)
---     assert(page.markup({ title = "a<b" }) == "<h1>a&lt;b</h1>")

local record template_fixture
  --- A loaded module, whose `render` each call runs.
  record Module
    --- What `render` returns for `page`, which must be a string: a `{{mode text}}` template's. Raises what `render` raises.
    text: function(page: any): string
    --- The string of the markup `render` returns for `page`, read by the `raw` of the module's [`cosmic.html`]: an html
    --- template's. Raises what `render` and `raw` raise.
    markup: function(page: any): string
    --- Whether the module `name` was loaded or required so far.
    required: function(name: string): boolean
  end
end

--- Loads the module `path` of `modules`, and each module it requires at its first `require`, each in an environment of
--- its own. With `globals`, that holds those globals alone, and `require`. Returns `render`, and a function that says
--- whether a module was required.
local LOAD <const> = [[
local modules, path, html, globals = ...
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
  if name == "cosmic.html" then return html end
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
local call_raw = assert(load("local render, html, page = ... return html.raw(render(page))", "=template_fixture", "t"))

--- Loads the module `path` of `modules`, the Lua of each module by its import path. Raises when a module is not there or
--- does not load, or `path` exports no `render`; a module that does not load is named with its text.
--- @param html what a module that requires [`cosmic.html`] gets: [`cosmic.html`], or a stand-in for it
--- @param globals the globals a module may read (all of them by default): it finds any other but `require` nil
function template_fixture.load(modules: {string: string}, path: string, html: any, globals?: {string}): template_fixture.Module
  local render, required = load_module(modules, path, html, globals)
  return {
    text = function(page: any): string
      local out = call(render, page)
      assert(out is string, path .. ": render returned a " .. type(out) .. ", not a string")
      return out
    end,
    markup = function(page: any): string
      local out = call_raw(render, html, page)
      assert(out is string, path .. ": raw returned a " .. type(out) .. ", not a string")
      return out
    end,
    required = function(name: string): boolean
      return call(required, name) == true
    end,
  }
end

return template_fixture
