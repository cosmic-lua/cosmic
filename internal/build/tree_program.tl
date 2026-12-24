--- The program the new checker is measured over, and the one the build's own pipeline ([`internal.build.pipeline`]) checks a module
--- against: which files are modules, how the standard library's declarations reach the checker, which bindings of C are typed.
---
--- The globals are the declarations of the Lua standard library ([`lang/stdlib.d.tl`]) and the prelude ([`lang/prelude.d.tl`]),
--- both in the new grammar, less the names cosmic's runtime withholds ([`internal.build.withheld`]). A source is read as written.
local CheckerDeclarations = require("internal.build.checker_declarations")
local Driver = require("internal.build.driver")
local Fs = require("cosmic.fs")
local ParseDerive = require("internal.build.parse_derive")
local Scopes = require("lang.scopes")
local RecordCalls = require("internal.build.syntax_record_calls")
local RecordSplices = require("internal.build.syntax_record_splices")
local SourceParse = require("internal.build.source_parse")
local SyntaxNode = require("internal.build.syntax_node")
local positions = require("internal.build.positions")
local gen_syscalls = require("internal.build.gen_syscalls")
local withheld = require("internal.build.withheld")

local record TreeProgram
  --- The global sources of a build and what is done to the globals they declare ([`Driver.Options`]).
  record Globals
    sources: {Driver.Source}
    adjust: function(globals: mut {string: Scopes.Global})
  end

  --- The sources of `entries`: pairs of a path below the root and its text, or with the module and the name the
  --- findings are told under as well for a source the build writes from another file ([`Driver.index`]), all in the new
  --- grammar, less the programs of a `testdata/` directory. `kinds` says of a file what the working database says
  --- of its input; a `test` has its functions called from outside.
  index: function(entries: {{string}}, kinds: {string: string}): Driver.Index

  --- The names of the language's own modules, which no project file may be named for: the lowercase records of the standard
  --- library's declarations (`math`, `string`, ...) and `_G`, which the checker resolves itself. The binary resolves a
  --- `require` of most of them to its own module (what `package.loaded` holds); `io`, `os` and `debug` are removed stand-ins
  --- there (core/surface.c), refused all the same because the checker declares them. The prelude's records (`metatable`) and
  --- the capitalised ones (`FILE`) are types, no module. The build gives the set to its program, so that a refused `require`
  --- of one says it is a global ([`Declarations.Program.library`]).
  library_modules: function(globals: Globals): {string: boolean}

  --- Whether the programs of a tree leave out the file `file`: those of a `testdata/` directory, which are fixtures of a test.
  skipped: function(file: string): boolean

  --- The complaints of [`Driver.reserved`] for `entries` less the programs of a `testdata/` directory: "" for none.
  reserved: function(entries: {{string}}, names: {string: boolean}): string

  --- The global sources and what is done to the globals they declare, from the texts themselves: the prelude and `stdlib`
  --- (nil for none). The withheld names are taken away, and `_G` is resolved by the checker itself. A project outside
  --- cosmic's tree has the texts of the tool that builds it ([`internal.build.checker_declarations`]).
  globals: function(prelude: string?, stdlib: string?): Globals

  --- The same globals from the files of the tree at `root`, [`lang/prelude.d.tl`] and [`lang/stdlib.d.tl`]: a source for
  --- each that is there, none for one that is not.
  tree_globals: function(root: string): Globals

  --- The declarations of the bindings of C ([`cosmic.sys`], the raw process and socket tables), written from the headers under
  --- `root` as the build derives them ([`internal.build.gen_syscalls`]), as the entries [`TreeProgram.index`] takes: the file they stand
  --- for, the module, and the header it is told under; none where the tree has no header.
  bindings_of: function(root: string): {{string}}

  --- A build over `index` with the global sources and adjustment [`TreeProgram.tree_globals`] returned: the modules of `stubs`,
  --- whose stub is read in place of their source, are resolved ahead of the index, and `standard` after it. The bindings of C
  --- that neither declares are left untyped (`external`). With `types` the checker keeps the type of each node. A `require`
  --- that names no module is told what it may have meant by `meant`, which is [`TreeProgram.meant`] of `index` where none is given.
  build: function(index: Driver.Index, globals: Globals, types?: boolean, stubs?: {string: Driver.Source},
    standard?: Driver.Provider, meant?: function(name: string, file: string): {string}, project?: boolean): Driver.Build

  --- Lowers in `build` the modules `module` requires, directly or not, and retires each but those `rest` names, the modules
  --- the caller has yet to write: `module` is then lowered with only their syntax held beside its own. `module` is not
  --- retired, and is lowered only where one it requires requires it in turn.
  lower_required: function(build: Driver.Build, module: string, rest: {string: boolean})

  --- What a `require` of `name` in the file `file` that names no module may have meant, as "`b.m` (b/m.tl)" each: the modules of
  --- `index` ending in `.name` that `file` may require ([`positions.permits`]), so that no hint names a module the next check
  --- refuses. `own` is whether the tree is cosmic's own, whose position rules are more.
  meant: function(index: Driver.Index, own: boolean): function(name: string, file: string): {string}

  --- Collects in full where the Lua heap has grown past a limit: half again what was live after the last collection made
  --- here, and 64 MB more, so a small heap is not collected after every module. The first call only sets the limit. The
  --- modules a build retires are old garbage, which the generational mode's minor collections never free, and which the
  --- collector would leave until the heap doubled.
  collect_grown: function()
end

-- Which files are sources, and under what names, decides what a parse stores: a parse and a compile share one result.
TreeProgram.skipped = ParseDerive.skipped
TreeProgram.index = ParseDerive.index

local skipped = TreeProgram.skipped

function TreeProgram.library_modules(globals: TreeProgram.Globals): {string: boolean}
  local library: mut {Driver.Source} = {}
  for _, source in ipairs(globals.sources) do
    if source.module == CheckerDeclarations.stdlib_module() then
      library[#library + 1] = source
    end
  end
  local names: mut {string: boolean} = { ["_G"] = true }
  for name, declared in pairs(Driver.globals(library, nil)) do
    if declared.space == "both" and not declared.const and name:match("^%l") ~= nil then
      names[name] = true
    end
  end
  return names
end

function TreeProgram.reserved(entries: {{string}}, names: {string: boolean}): string
  return Driver.reserved(entries, skipped, names)
end

--- The modules are lowered one at a time (those of a cycle together), each after what it requires, and each but those of
--- `rest` is retired at once. Lowered together, as
--- the module's own lowering would, the closure of one held the syntax of all its modules at once: 300 MB of
--- internal.build.lsp.session_fixture's in each copy of a `cosmic check` fan, which keeps the pages, half empty, to its
--- end.
function TreeProgram.lower_required(build: Driver.Build, module: string, rest: {string: boolean})
  local seen: mut {string: boolean} = {}
  TreeProgram.collect_grown()
  local function visit(name: string)
    if seen[name] == true or build:retired(name) then
      return
    end
    seen[name] = true
    local outcome = build:parsed(name)
    if outcome == nil then
      return
    end
    for _, required in ipairs(outcome.chunk.requires) do
      visit(required.module)
    end
    if outcome.module == module then
      return
    end
    build:lower({ name })
    if rest[outcome.module] ~= true then
      build:retire(name)
    end
    TreeProgram.collect_grown()
  end
  visit(module)
end

--- Resolves the calls the build completes in `module` of `build` (the text of `file`) and replaces the module's text
--- with the text resolved. Answers the splices made, the last in the source first, none where the text has no such
--- call. The build tells the module's errors at their places in the file ([`SourceParse.Source.steps`]).
--- Nil and why where a call cannot be resolved. With `recovered`, the calls of a text that does not parse are resolved
--- too, as far as the parser recovers it.
function TreeProgram.splice(build: Driver.Build, module: string, file: string,
                            recovered?: boolean): ({RecordCalls.Splice}) | (nil, Driver.Told)
  local read = build:parsed(module)
  if read == nil then
    return nil, { file = file, text = file .. ": the new checker's build has no module " .. module }
  end
  if not RecordSplices.mentions(read.text) then
    return {}
  end
  -- The calls are read of the module lowered as it stands, which the build then forgets for the text resolved, with
  -- the modules that require it (a cycle). The others it requires stay lowered, unless the replacement begins a new
  -- program.
  local found = RecordSplices.splices(build, module, file, read.text, recovered)
  local refusal = found.refusal
  if refusal ~= nil then
    return nil, { text = SourceParse.line(file, refusal), file = file, problem = refusal }
  end
  if #found.splices == 0 then
    return {}
  end
  local resolved = RecordCalls.spliced(read.text, found.splices)
  local steps: mut {SourceParse.Step} = { { text = read.text, splices = RecordCalls.pieces(found.splices) } }
  if #read.splices > 0 then
    steps[#steps + 1] = { text = read.source.text, splices = read.splices }
  end
  for _, step in ipairs(read.source.steps) do
    steps[#steps + 1] = step
  end
  if build:replace(module, resolved, nil, steps) == nil then
    return nil, { file = file, text = file .. ": the new checker's build lost the module " .. module }
  end
  return found.splices
end

--- The modules each file requires, with the text they were read from. One entry per file, replaced when its text changes.
local record Required
  text: string
  names: {string}
end
local known_requires: mut {string: Required} = {}

--- The modules `source` requires by a literal name, from the parser's reading of its text, or a pattern's where the text
--- does not parse.
local function required_by(source: Driver.Source): {string}
  local kept = known_requires[source.filename]
  if kept ~= nil and kept.text == source.text then
    return kept.names
  end
  local chunk, _ = SyntaxNode.parse(source.text, source.filename)
  local names: mut {string} = {}
  if chunk ~= nil then
    for _, name in ipairs(SyntaxNode.requires(chunk)) do
      names[#names + 1] = name
    end
  else
    for _, name in source.text:gmatch("require%s*[%(,]?%s*([\"'])([%w_%.%-]+)%1") do
      names[#names + 1] = name
    end
  end
  known_requires[source.filename] = { text = source.text, names = names }
  return names
end

local record Paced
  --- The heap's limit, in KB; nil before the first call.
  mut limit?: number
end
local paced: Paced = {}

function TreeProgram.collect_grown()
  local limit = paced.limit
  if limit ~= nil and collectgarbage("count") <= limit then
    return
  end
  if limit ~= nil then collectgarbage("collect") end
  paced.limit = (collectgarbage("count") * 3) / 2 + 64 * 1024
end

local function globals_of(prelude: string?, stdlib: string?): TreeProgram.Globals
  local sources: mut {Driver.Source} = {}
  if prelude ~= nil then
    sources[#sources + 1] = Driver.declarations(CheckerDeclarations.prelude_module(), CheckerDeclarations.prelude_file(), prelude,
      {})
  end
  if stdlib ~= nil then
    sources[#sources + 1] = Driver.declarations(CheckerDeclarations.stdlib_module(), CheckerDeclarations.stdlib_file(), stdlib,
      {})
  end
  return { sources = sources, adjust = withheld.adjust }
end

function TreeProgram.globals(prelude: string?, stdlib: string?): TreeProgram.Globals
  return globals_of(prelude, stdlib)
end

function TreeProgram.tree_globals(root: string): TreeProgram.Globals
  local prelude, _ = Fs.read(root .. "/" .. CheckerDeclarations.prelude_file())
  local stdlib, _ = Fs.read(root .. "/" .. CheckerDeclarations.stdlib_file())
  return globals_of(prelude, stdlib)
end

--
-- TODO: have internal.build.gen_syscalls write `mut` on the fields of a binding's table that a program writes (a stand-in's), once
-- a header's `@field` line can say which they are: it writes no `mut`, so a write to a stand-in's field (field_fixed) is
-- refused, and the `checked` markers of the files that use the bindings hold those findings.
function TreeProgram.bindings_of(root: string): {{string}}
  local out: mut {{string}} = {}
  for _, derivation in ipairs(gen_syscalls.targets) do
    local header, _ = Fs.read(root .. "/" .. derivation.target.header)
    if header ~= nil then
      local text, _ = gen_syscalls.declaration(header, derivation.target)
      if text ~= nil then
        out[#out + 1] = { (derivation.path:gsub("%.", "/")) .. ".d.tl", text, derivation.path, derivation.target.header }
      end
    end
  end
  return out
end

function TreeProgram.meant(index: Driver.Index, own: boolean): function(name: string, file: string): {string}
  return function(name: string, file: string): {string}
    local candidates = Driver.ending(index, name)
    if #candidates == 0 then
      return {}
    end
    local modules: mut {positions.Module} = {}
    local kind = "module"
    for _, source in ipairs(index.sources) do
      if source.dialect == "tl" and index.by_module[source.module] == source then
        local sort = "module"
        if source.tests then
          sort = "test"
        end
        if source.filename == file then
          kind = sort
        end
        modules[#modules + 1] = { path = source.module, file = source.filename, kind = sort, source = source.text,
          source_hash = "", requires = {}, tests = {}, inputs = nil }
      end
    end
    --- Whether `from` requires `file`, directly or through modules of the index, by the requires its text names.
    local function reaches(from: Driver.Source): boolean
      local seen: mut {string: boolean} = { [from.module] = true }
      local pending: mut {Driver.Source} = { from }
      while #pending > 0 do
        local at = assert(table.remove(pending))
        for _, required in ipairs(required_by(at)) do
          local next_source = index.by_module[required]
          if next_source ~= nil and seen[next_source.module] ~= true then
            if next_source.filename == file then
              return true
            end
            seen[next_source.module] = true
            pending[#pending + 1] = next_source
          end
        end
      end
      return false
    end
    local found: mut {string} = {}
    for _, source in ipairs(candidates) do
      -- Not the file's own module, nor one that requires it, directly or not: a `require` of either is a cycle.
      if source.filename ~= file and (source.dialect ~= "tl" or positions.permits(modules, file, kind, source.module, { own = own })) and
          not reaches(source) then
        found[#found + 1] = "`" .. source.module .. "` (" .. source.filename .. ")"
      end
    end
    return found
  end
end

function TreeProgram.build(index: Driver.Index, globals: TreeProgram.Globals, types?: boolean,
                           stubs?: {string: Driver.Source}, standard?: Driver.Provider,
                           meant?: function(name: string, file: string): {string}, project?: boolean): Driver.Build
  -- A binding of C is typed when the tree has the header its declaration is derived from, and is left untyped (`external`)
  -- where it does not.
  local external: mut {string} = {}
  for _, derivation in ipairs(gen_syscalls.targets) do
    if index.by_module[derivation.path] == nil and (standard == nil or standard(derivation.path) == nil) then
      external[#external + 1] = derivation.path
    end
  end
  local build = Driver.new({
    globals = globals.sources, adjust = globals.adjust, external = external, types = types == true, project = project,
    library = TreeProgram.library_modules(globals),
    meant = meant or TreeProgram.meant(index, true),
  })
  if stubs ~= nil then
    -- The modules whose stub is read in place of their source are resolved ahead of the tree's files.
    build:provide(function(module: string): Driver.Source?
      return stubs[module]
    end)
  end
  build:provide(Driver.files(index))
  if standard ~= nil then
    build:provide(standard)
  end
  return build
end

return TreeProgram
