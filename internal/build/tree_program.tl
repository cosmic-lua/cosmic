--- The program the new checker is measured over, and the one the build's own pipeline ([`internal.build.pipeline`]) checks a module
--- against: which files are modules, how the standard library's declarations reach the checker, which bindings of C are typed.
--- The markers of [`internal.build.ceilings`] hold for a [`internal.build.driver`] build configured as [`TreeProgram.build`] configures it, so
--- [`internal.build.tree_checks`], which lists the errors no marker holds, and [`Driver.Build.held`], which refuses them, both
--- configure it here, and read the same program: the same sources ([`TreeProgram.index`]) and
--- with the same calls the build completes resolved ([`TreeProgram.splice`], [`internal.build.syntax_record_splices`]), the same globals and bindings. A check of
--- the whole tree holds them to it: for every module the working database stages, the tree's checks refuse it for an error
--- no marker holds exactly when the pipeline does, and the modules the pipeline refuses for more than that are named
--- ([`internal.build.pipeline_check`]).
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
local SyntaxNode = require("internal.build.syntax_node")
local Template = require("cosmic.template")
local analysis_schema = require("internal.build.analysis_schema")
local doctest = require("internal.build.doctest")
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

  --- `files` and `written` as one list of entries, and which files of it are `written`: the sources the build writes
  --- from other files ([`TreeProgram.derived_of`]) are files of the tree, named for the file each comes from.
  record Joined
    files: {{string}}
    derived: {string: boolean}
  end
  joined: function(files: {{string}}, written: {{string}}): Joined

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

  --- The Teal the build writes from the doc guides (`doc/guides/*.md` and `doc/guides/internal/*.md`, [`internal.build.doctest`]) and the templates (`*.tmpl`,
  --- [`cosmic.template`]) under `root`, as the entries [`TreeProgram.index`] takes: the file each is written from, as the
  --- name of the text, the module it is, and nothing else. nil and why where one is refused.
  derived_of: function(root: string): {{string}}?, string

  --- A build over `index` with the global sources and adjustment [`TreeProgram.tree_globals`] returned: the modules of `stubs`,
  --- whose stub is read in place of their source, are resolved ahead of the index, and `standard` after it. The bindings of C
  --- that neither declares are left untyped (`external`). With `types` the checker keeps the type of each node. A `require`
  --- that names no module is told what it may have meant by `meant`, which is [`TreeProgram.meant`] of `index` where none is given.
  --- Given `reads`, the build reads each source into it and takes from it a source another build read ([`Driver.Options.reads`]).
  build: function(index: Driver.Index, globals: Globals, types?: boolean, stubs?: {string: Driver.Source},
    standard?: Driver.Provider, meant?: function(name: string, file: string): {string},
    reads?: mut {string: Driver.Read}): Driver.Build

  --- What a `require` of `name` in the file `file` that names no module may have meant, as "`b.m` (b/m.tl)" each: the modules of
  --- `index` ending in `.name` that `file` may require ([`positions.permits`]), so that no hint names a module the next check
  --- refuses. `own` is whether the tree is cosmic's own, whose position rules are more.
  meant: function(index: Driver.Index, own: boolean): function(name: string, file: string): {string}

  --- Hands each of `modules` to `each`, in the order they require one another, once it is lowered after
  --- the modules it requires, and retires it when `each` is done with it ([`Driver.Build.retire`]), with every module the
  --- build lowered in passing that is not among those still to come. A module they require that is not among them (one
  --- another copy of a fan has) is lowered on its own turn, before them, and retired at once: a build then holds the syntax
  --- of one module at a time, and not of the tree, though `modules` are only some of it (a copy's share of a fan). With `spliced` the calls the
  --- build completes in each module are resolved before it is lowered ([`TreeProgram.splice`]); the lines that say why one
  --- could not are returned, and are among the build's problems too. The collector is generational while it runs, and
  --- collects in full when the heap grows half again past what was live.
  stream: function(build: Driver.Build, index: Driver.Index, modules: {string}, spliced: boolean,
    each: function(module: string)): {string}
  --- The size of the Lua heap, in KB, past which a build that holds the types of many modules collects in full: half again
  --- what is live now, and 64 MB more, so a small heap is not collected after every module.
  collected_limit: function(): number
  --- `modules` in the order [`TreeProgram.stream`] takes them; `through`, the modules of the index they require, through
  --- others as well, among them.
  ordered: function(index: Driver.Index, modules: {string}, through?: boolean): {string}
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

--- Resolves the calls the build completes in `module` of `build` (the text of `file`) and replaces the module's text
--- with the text resolved. Answers the splices made, the last in the source first, none where the text has no such
--- call: a place in the text the build now holds is the source's moved by those before it ([`RecordCalls.unspliced`]).
--- Nil and why where a call cannot be resolved.
function TreeProgram.splice(build: Driver.Build, module: string, file: string,
                            wanted?: function(module: string): boolean): {RecordCalls.Splice}?, string
  local read = build:parsed(module)
  if read == nil then
    return nil, file .. ": the new checker's build has no module " .. module
  end
  if not RecordSplices.mentions(read.text) then
    return {}, ""
  end
  -- The calls are read in a build of its own, where the module is lowered as it stands and then retired: this build has not
  -- met the module when its text is replaced, so the replacement keeps its program, and what the reading lowered of the
  -- modules the module requires is not kept here as syntax.
  local scratch = build:scratch()
  -- A module the reading lowers in passing that has calls of its own to resolve is kept, and read here again when its
  -- turn comes; one whose turn is not to come here (`wanted`: another copy of a fan streams it) is not.
  local function kept(other: string, text: string): boolean
    return other ~= module and RecordSplices.mentions(text) and (wanted == nil or wanted(other))
  end
  -- The modules the module requires are lowered one at a time, each after what it requires, and each retired once it is
  -- lowered: lowered together, as the module's own lowering would, a closure such as internal.build.lsp.session_fixture's held
  -- 300 MB of syntax at once in each copy of a fix --check fan.
  local seen: mut {string: boolean} = {}
  local limit = TreeProgram.collected_limit()
  local function visit(name: string)
    if seen[name] == true or scratch:retired(name) then
      return
    end
    seen[name] = true
    local outcome = scratch:parsed(name)
    if outcome == nil then
      return
    end
    for _, required in ipairs(SyntaxNode.requires(outcome.chunk)) do
      visit(required)
    end
    if outcome.module ~= module then
      scratch:lower({ name })
      if not kept(outcome.module, outcome.text) then
        scratch:retire(name)
      end
      -- A module retired here is garbage the collector would leave until the heap doubled (old garbage, which the
      -- generational mode's minor collections never free): collected in full once the heap is half again what was
      -- live, as [`TreeProgram.stream`] does. With no collection
      -- here, the reading of internal.build.tree_checks.build's closure grew a fix --check copy's heap from 50 MB to 275 MB at
      -- once, and the copy kept those pages, half empty, to its end.
      if collectgarbage("count") > limit then
        collectgarbage("collect")
        limit = TreeProgram.collected_limit()
      end
    end
  end
  if RecordSplices.lowers(read) then
    visit(module)
  end
  local found = RecordSplices.splices(scratch, module, file, read.text)
  scratch:retire_all(function(other: Driver.Outcome): boolean
    return kept(other.module, other.text)
  end)
  if found.refusal ~= "" then
    return nil, found.refusal
  end
  local resolved = RecordCalls.spliced(read.text, found.splices)
  if resolved ~= read.text and build:replace(module, resolved) == nil then
    return nil, file .. ": the new checker's build lost the module " .. module
  end
  return found.splices, ""
end

--- The modules each file requires, with the text they were read from. [`TreeProgram.ordered`] is asked for the same
--- tree's order again after each pass of a fix --check: a parse of every module only to read its requires took 6 s
--- of each pass on 2 CPUs. The entries stay warm in the process that forks, so its later passes and their copies
--- read only the files that changed. One entry per file, replaced when its text changes.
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

--- `modules` in an order in which each comes after the modules among them that its text requires by a literal name (as
--- `require("m")` or `pcall(require, "m")`), and
--- otherwise as they stand. A module the index lacks keeps its place, and a cycle of requires is broken where it is met. The
--- requires are the parser's reading of the text; a text that does not parse is read by a pattern, so one in a comment or
--- a string counts too: that costs a module being retired later than it could be, and never a verdict. Only the modules asked for are ordered, so a chain through a module
--- left out ([`Driver.Build.lower`] lowers it as it is needed) is not followed, unless `through` asks for the modules of
--- the index they require as well.
function TreeProgram.ordered(index: Driver.Index, modules: {string}, through?: boolean): {string}
  local wanted: mut {string: boolean} = {}
  for _, module in ipairs(modules) do
    wanted[module] = true
  end
  local out: mut {string} = {}
  local state: mut {string: boolean} = {}
  local function visit(module: string)
    if state[module] == true or (wanted[module] ~= true and through ~= true) then
      return
    end
    state[module] = true
    local source = index.by_module[module]
    if source ~= nil then
      for _, name in ipairs(required_by(source)) do
        local required = index.by_module[name]
        if required ~= nil then
          visit(required.module)
        end
      end
    end
    out[#out + 1] = module
  end
  for _, module in ipairs(modules) do
    visit(module)
  end
  return out
end

function TreeProgram.collected_limit(): number
  return collectgarbage("count") * 3 / 2 + 64 * 1024
end
local collected_limit = TreeProgram.collected_limit

function TreeProgram.stream(build: Driver.Build, index: Driver.Index, modules: {string}, spliced: boolean,
                            each: function(module: string)): {string}
  local refused: mut {string} = {}
  -- The garbage of a module is freed as the next is read, and not when the heap has doubled: the memory the default
  -- collector waits to free is the resident set the process keeps. A collector already in this mode is left in it.
  local previous = collectgarbage("generational")
  -- The modules still to come, by name: a module lowered in passing that is not among them (one another copy of a fan
  -- streams, or one no caller asked for) is retired with the module that read it, and not held to the end.
  local pending: mut {string: boolean} = {}
  for _, module in ipairs(modules) do
    pending[module] = true
  end
  local function kept(outcome: Driver.Outcome): boolean
    if pending[outcome.module] == true then
      return true
    end
    for _, name in ipairs(outcome.source.aliases) do
      if pending[name] == true then
        return true
      end
    end
    return false
  end
  local limit = collected_limit()
  -- A module required that is not among them is lowered on its own turn, and retired at once: a build lowers in one go
  -- every module it lacks that the next one requires, and holds their syntax together until the module is lowered (in
  -- a copy that lacked them, cmd/cosmic/agent_test.tl's took 490 MB, and the copy kept the pages to its end).
  for _, module in ipairs(TreeProgram.ordered(index, modules, true)) do
    if pending[module] ~= true then
      build:lower({ module })
      build:retire_all(kept)
      if collectgarbage("count") > limit then
        collectgarbage("collect")
        limit = collected_limit()
      end
      continue
    end
    if spliced then
      local read = build:parsed(module)
      if read ~= nil then
        local done, refusal = TreeProgram.splice(build, module, read.source.filename, function(name: string): boolean
          return pending[name] == true
        end)
        if done == nil then
          refused[#refused + 1] = refusal
          build.problems[#build.problems + 1] = refusal
        end
      end
    end
    build:lower({ module })
    each(module)
    pending[module] = nil
    build:retire(module)
    build:retire_all(kept)
    -- A retired module's syntax is old by now, and the minor collections of the generational mode do not free it: the
    -- heap of a fix --check copy grew from 250 MB to 1.2 GB before a major collection freed it. A full collection once the
    -- heap is half again what the last one left keeps it near what is live.
    if collectgarbage("count") > limit then
      collectgarbage("collect")
      limit = collected_limit()
    end
  end
  if previous == "incremental" then
    collectgarbage("incremental")
  end
  return refused
end

function TreeProgram.joined(files: {{string}}, written: {{string}}): TreeProgram.Joined
  local out: mut {{string}} = {}
  local derived: mut {string: boolean} = {}
  for _, entry in ipairs(files) do
    out[#out + 1] = entry
  end
  for _, entry in ipairs(written) do
    out[#out + 1] = entry
    derived[assert(entry[1], "a written file names its path")] = true
  end
  return { files = out, derived = derived }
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

--- The module the doc guide `file` is.
local function guide_module(file: string): string
  return (file:gsub("%.md$", ""):gsub("/", "."))
end

--- The module the template `file` is.
local function template_module(file: string): string
  local stem = file:gsub("%.tmpl$", "")
  if stem:sub(-5) == "/init" then
    stem = stem:sub(1, -6)
  end
  return (stem:gsub("/", "."))
end

function TreeProgram.derived_of(root: string): {{string}}?, string
  local out: mut {{string}} = {}
  -- The guides, as [`internal.build.derivation`] reads them: the project's, and each program's own under `cmd/<name>/`.
  local dirs: mut {string} = { "doc/guides", "doc/guides/internal" }
  local programs, _ = Fs.list(root .. "/cmd")
  for _, name in ipairs(programs or {}) do
    if name:sub(1, 1) ~= "." then dirs[#dirs + 1] = "cmd/" .. name .. "/doc/guides" end
  end
  for _, dir in ipairs(dirs) do
    local guides, _ = Fs.list(root .. "/" .. dir)
    for _, name in ipairs(guides or {}) do
      local file = dir .. "/" .. name
      if name:match("%.md$") ~= nil then
        -- As [`internal.build.derivation`] refuses it.
        if name:gsub("%.md$", ""):find(".", 1, true) ~= nil then
          return nil, file .. ": a guide's name holds no dot, since it names the module " .. guide_module(file) ..
            ": rename the file"
        end
        local text, why = Fs.read(root .. "/" .. file)
        if text == nil then
          return nil, tostring(why)
        end
        local made, made_why = doctest.extract(text, file)
        if made == nil then
          return nil, file .. ": " .. made_why
        end
        out[#out + 1] = { file, made, guide_module(file) }
      end
    end
  end
  local listed, walk_trouble = Fs.walk(root, { skip = function(relative: string, name: string, kind: Fs.Kind): boolean
    return kind == "dir" and (name:sub(1, 1) == "." or relative == "vendor" or relative == "o")
  end })
  if listed == nil then
    return nil, tostring(walk_trouble)
  end
  for _, file in ipairs(listed) do
    if file:match("%.tmpl$") ~= nil and analysis_schema.is_module_file(file) then
      local text, why = Fs.read(root .. "/" .. file)
      if text == nil then
        return nil, tostring(why)
      end
      local made, made_why = Template.compile(text, file, { dialects = nil })
      if made == nil then
        return nil, tostring(made_why)
      end
      out[#out + 1] = { file, made, template_module(file) }
    end
  end
  return out, ""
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
                           meant?: function(name: string, file: string): {string},
                           reads?: mut {string: Driver.Read}): Driver.Build
  -- A binding of C is typed when the tree has the header its declaration is derived from, and is left untyped (`external`)
  -- where it does not.
  local external: mut {string} = {}
  for _, derivation in ipairs(gen_syscalls.targets) do
    if index.by_module[derivation.path] == nil and (standard == nil or standard(derivation.path) == nil) then
      external[#external + 1] = derivation.path
    end
  end
  local build = Driver.new({
    globals = globals.sources, adjust = globals.adjust, external = external, types = types == true,
    library = TreeProgram.library_modules(globals),
    meant = meant or TreeProgram.meant(index, true), reads = reads,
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
