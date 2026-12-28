--- Runs Lua that the checker wrote, in globals whose `require` finds more modules than the program holds: the files that a
--- chunk of `cosmic -e`, a snippet of cosmic agent or a file of [`cosmic.load`] is checked with.

local Compiled = require("internal.cosmic.compiled")
local Globals = require("internal.cosmic.globals")

local record OwnRequire
  --- A loaded chunk.
  type Main = function(...: any): (any...)

  --- The Lua of a module that the program does not hold, and its file.
  record Near
    file: string
    code: string
  end
end

--- The Lua of a `require` that returns each of `modules` by its name, runs each of `nearby` at its first `require` (again
--- after one that raised, as Lua's does), and asks `load_module` for any other. With `allowed`, it loads only the names
--- `allowed` lets, and `env` has no `load`, `loadfile` or `dofile` that loads code.
local OWN_REQUIRE <const> = "local modules, load_module, nearby, allowed, env = ... local loaded = {} " ..
  "if allowed ~= nil then for _, n in ipairs({'load', 'loadfile', 'dofile'}) do env[n] = function() " ..
  "error(n .. ': this chunk loads no code but the modules it may require', 2) end end end " ..
  "return function(name) local found = modules[name] if found ~= nil then return found end " ..
  "if allowed ~= nil and not allowed(name) then error('require(\"' .. tostring(name) .. '\"): " ..
  "this chunk may not load that module', 2) end " ..
  "local near = nearby[name] if near == nil then return load_module(name) end " ..
  "if loaded[name] == nil then loaded[name] = true local ok, value = pcall(near, name) " ..
  "if not ok then loaded[name] = nil error(value, 0) end if value ~= nil then loaded[name] = value end end " ..
  "return loaded[name] end"

--- `code`, Lua the checker wrote of `file`, loaded as `file`'s chunk, its globals `env`. Nil and why where it does not load.
function OwnRequire.load(file: string, code: string, env: mut {string: any}): OwnRequire.Main?, string
  local chunk, trouble = Compiled.load(code, "@" .. file, env)
  if chunk == nil then
    return nil, file .. ": " .. tostring(trouble)
  end
  return chunk, ""
end

--- Globals of its own for a chunk, with a `require` that resolves each of `modules` by its name, as a module the program
--- does not hold: the module of an MCP server a snippet of cosmic agent requires. Each of `nearby`, by the module's name,
--- runs at its first `require`, in the same globals, as a tree runs it. Any other name is for `other`, the program's own
--- `require` where nil. With `allowed`, the chunk is held to the code it says: a `require` of any other name raises, and
--- `load`, `loadfile` and `dofile` raise too, so the chunk loads no code but what it may require. Nil and why where one of
--- `nearby` does not load.
function OwnRequire.globals<M>(modules: {string: M}, nearby?: {string: OwnRequire.Near}, allowed?: function(name: string): boolean,
                               other?: any): mut {string: any}?, string
  local globals = Globals.table()
  local own: mut {string: any} = {}
  for k, v in pairs(globals) do
    own[k] = v
  end
  local loaders: mut {string: OwnRequire.Main} = {}
  for name, near in pairs(nearby or {}) do
    local chunk, trouble = OwnRequire.load(near.file, near.code, own)
    if chunk == nil then
      return nil, trouble
    end
    loaders[name] = chunk
  end
  local made = assert(load(OWN_REQUIRE, "=own_require", "t", globals))
  if other ~= nil then
    own["require"] = made(modules, other, loaders, allowed, own)
  else
    own["require"] = made(modules, globals["require"], loaders, allowed, own)
  end
  return own, ""
end

return OwnRequire
