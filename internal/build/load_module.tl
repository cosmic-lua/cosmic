--- Loads a module by a name the program gets at run time: the module it is asked to run, which no file of the program
--- names.
---
--- The build follows a `require` by a literal name alone and refuses one by a computed name (`computed_require`), so a
--- module loaded here is no edge: it is not carried into a built program, held in a test's closure or covered by a key.
--- The caller makes it available by another route (the store the tool runs on, the closure a worker is given). The tree
--- check `requirers` refuses a `require` of this module from any module but the tool's entry ([`cmd/cosmic/dispatch.tl`]) and
--- the test worker ([`internal.build.test_worker`]), so no alias of it elsewhere matters; any other module requires what it needs
--- by a literal name, or picks from a table of such requires.
local Compiled = require("internal.cosmic.compiled")
local Globals = require("internal.cosmic.globals")

local record LoadModule
  --- What `require` returns for `name`, raising as it does, so a worker that holds `require` to a closure holds this to
  --- it.
  load: function(name: string): any
  --- The same for the file a command line runs: its top level gets `words` as its `...`, as `cosmic -e` and `lua` give
  --- a program its words, in place of the name `require` hands a module. A module already loaded is not run again, and
  --- one the binary hands a raw module of the core (cosmic's own, run from its tree) is required, since that is what its
  --- `...` holds.
  run: function(name: string, words: {string}): any
end

function LoadModule.load(name: string): any
  -- Loaded as the tree's own chunk, named with '@': the core refuses `internal.cosmic` to a chunk the global `load`
  -- built (core/surface.c), and a test worker loads `internal/cosmic/*_test.tl` here.
  local chunk = assert(Compiled.load("return require((...))", "@internal.build.load_module", Globals.table()))
  local value: any = chunk(name)
  return value
end

--- `require` of `name`, whose loader is called with `words`. Slot 2 of `searchers` is the store's (core/store.c's
--- `store_searcher`), whose second return is the name, or the raw module its loader is due. The loader goes through
--- `package.preload`, and by a tail call, so `require` itself calls and caches it: an `error("...", 2)` of the file
--- names no line of this module, as under a plain `require`.
local RUN <const> = [[
local name, words = ...
local package = require("package")
if not package.loaded[name] then
  local loader, extra = package.searchers[2](name)
  if type(loader) == "function" and extra == name then
    package.preload[name] = function()
      package.preload[name] = nil
      return loader(table.unpack(words))
    end
  end
end
return require(name)
]]

function LoadModule.run(name: string, words: {string}): any
  local chunk = assert(Compiled.load(RUN, "@internal.build.load_module#run", Globals.table()))
  local value: any = chunk(name, words)
  return value
end

return LoadModule
