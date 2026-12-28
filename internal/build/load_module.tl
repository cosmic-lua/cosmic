--- Loads a module by a name the program gets at run time: the module it is asked to run, which no file of the program
--- names.
---
--- The build follows only a `require` with a literal name and refuses a computed name (`computed_require`), so a
--- module loaded here is not an edge: it is not carried into a built program, held in a test's closure or covered by
--- a key. The caller makes it available by another route (the store the tool runs on, or the closure a worker is
--- given). The tree check `requirers` refuses a `require` of this module from any module except the tool's entry
--- ([`cmd/cosmic/dispatch.tl`]) and the test worker ([`internal.build.test_worker`]), so no alias of it elsewhere
--- matters. Any other module requires what it needs by a literal name, or picks from a table of literal requires.
local Compiled = require("internal.cosmic.compiled")
local Globals = require("internal.cosmic.globals")

local record LoadModule
  --- Calls `require` for `name` and returns its result, raising any error that `require` raises. A worker that
  --- restricts `require` to a closure restricts this call to the same closure.
  load: function(name: string): any
  --- Runs the module `name` as a command-line entry file, passing `words` as its top-level `...` (like `cosmic -e`
  --- and `lua`) instead of the module name that `require` passes. A module that is already loaded is not run again. A
  --- module to which the binary passes a raw core module (cosmic's own, run from its tree) is loaded with `require`
  --- instead, because that is what its `...` holds.
  run: function(name: string, words: {string}): any
end

function LoadModule.load(name: string): any
  -- Loaded as the tree's own chunk, named with '@': the core refuses `internal.cosmic` to a chunk the global `load`
  -- built (core/surface.c), and a test worker loads `internal/cosmic/*_test.tl` here.
  local chunk = assert(Compiled.load("return require((...))", "@internal.build.load_module", Globals.table()))
  local value: any = chunk(name)
  return value
end

function LoadModule.run(name: string, words: {string}): any
  local ran, value = Compiled.run(name, words)
  if ran then return value end
  return (LoadModule.load(name))
end

return LoadModule
