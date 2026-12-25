--- The loader of the Lua the compiler writes, the one loader that reads the class forms of patch/lua/: `{ ... } @ C`,
--- a table with the class `C` as its metatable, and `@v`, the metatable of `v` whatever its `__metatable` says. The
--- global `load` refuses the mode that reads them, so a chunk of text a program loads cannot spell either. It is also
--- the one loader of bytecode ([`load_binary`]): the global `load` takes text alone, since Lua checks no bytecode. Only the
--- modules that load what the compiler wrote may require this one (the tree check `requirers`), and a program outside
--- the tree is refused its `require` ([`internal.build.project_refusals`]).
--- @kind binding

local record compiled
  --- The chunk `text` holds, named `name` (as `load`'s second argument) and with `env` as its environment, or nil and
  --- Lua's message where it does not load. Text alone: a binary chunk is refused.
  --- The chunk assigns the globals it defines into `env`, as `load`'s does.
  load: function(text: string, name: string, env: mut {string: any}): ((function(...: any): any...)?, string?)
  --- The binary chunk `bytes` holds (as `string.dump` wrote it), named `name` and with `env` as its environment, or nil
  --- and Lua's message where it does not load. Bytecode alone: text is refused. Lua checks no bytecode, so only bytes
  --- the tree dumped itself are loaded here.
  load_binary: function(bytes: string, name: string, env: mut {string: any}): ((function(...: any): any...)?, string?)
  --- Calls `fn` with the arguments after it and returns the first value it returns. The call is made from C, so an
  --- `error(e, 2)` at the top level of a program, or in its main, names no line of the tool's.
  call: function(fn: function(...: any): (any...), ...: any): any
  --- Loads the module `name` as `require` does, but its loader gets the elements of `words` as its `...`, in place of the
  --- name `require` hands a module, and may yield, as a program in a page does where it waits. True and the module's
  --- value; false where nothing ran: one already loaded, one no searcher finds, or one the binary hands a raw module of
  --- the core, which is what its `...` holds.
  run: function(name: string, words: {string}): (boolean, any)
end

return compiled
