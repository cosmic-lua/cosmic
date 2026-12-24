--- The driver of the checker: one program built over the modules of a build, and for each module the result a
--- build, a check of the tree or `cosmic compile` reads.
---
--- A [`Driver.Build`] holds one [`Declarations.Program`], the store of every type, and asks its *providers* for the
--- module a `require` names: [`Driver.files`] (the sources of a tree, `.tl` and `.d.tl`, each under the names a
--- `require` may use), [`Driver.standard`] (the `cosmic.*` modules, each its source or its stub, from wherever the
--- host keeps them) and [`Driver.stubs`] (modules whose text is given, left unchecked). The *global* sources, the
--- declaration files of the standard library, are lowered first and declare the globals every module may use; the
--- text of the standard library is [`lang/stdlib.d.tl`], in the new grammar like the rest of the globals. A source is read as
--- written.
---
--- A module is lexed, parsed and scoped when first asked for, lowered ([`lang.declarations`]) after what it requires
--- (modules that require one another are lowered together, in the order of their names, whichever is asked for) and checked
--- ([`lang.check`]) on request. Each [`Driver.Outcome`] carries the errors of every stage and the warnings
--- ([`lang.warnings`]), each in source order, and the type of every node the checker typed, by the id of the node:
--- the report that [`internal.build.syntax_receivers`], [`internal.build.syntax_shape_specs`] and [`internal.build.syntax_contracts`] read. A module that is not checked (a library, a stub, a binding) is lowered and has no body errors.
---
--- An error about a name cosmic removed (`os`, `package.path`) has the replacement as its fix
--- ([`internal.build.removed_fix`]).
---
--- A caller that is done with a module retires it ([`Driver.Build.retire`]): the program keeps the declarations the next module
--- reads, and the tokens, the syntax tree and the scopes of the module go. Asked for the modules in the order they require one
--- another, a build holds one module's syntax at a time and not the tree's.
---
--- The markers ([`internal.build.ceilings`]) are enforced for a module by [`Driver.Build.held`]: an error with no marker on its line
--- is refused, with the same words as the check of the tree. A module that did not parse is refused for that alone.
---
--- Its callers are [`internal.build.tree_checks`], `cosmic compile` ([`internal.build.compile_grammar`]) and the pipeline of the
--- new checker ([`internal.build.pipeline`]), which the build's own compile calls ([`internal.build.importer`]).
local Ast = require("lang.ast")
local TestNames = require("internal.build.test_names")
local Ceilings = require("internal.build.ceilings")
local Check = require("lang.check")
local Clock = require("cosmic.clock")
local Declarations = require("lang.declarations")
local Lexer = require("lang.lexer")
local Markers = require("internal.build.markers")
local RemovedFix = require("internal.build.removed_fix")
local RequireFix = require("internal.build.require_fix")
local Scopes = require("lang.scopes")
local SourceParse = require("internal.build.source_parse")
local Types = require("lang.types")

local record Driver
  --- The text of a module and what the driver does with it ([`internal.build.source_parse`]).
  type Source = SourceParse.Source

  --- What provides the module a `require` names: its source, or nil where it has none.
  type Provider = function(module: string): Source?

  --- What a caller knows of a file of an index that its name does not say: whether it is a test module.
  type Extra = SourceParse.Extra

  --- What a caller knows of the file `file`, whose text is `text`.
  type Extras = SourceParse.Extras

  --- What reads the text of a `cosmic.*` module for [`Driver.standard`]: its source or its stub, nil where there is none.
  type Reader = function(module: string): string?

  --- An error or a warning of a module ([`internal.build.source_parse`]).
  type Problem = SourceParse.Problem
  --- What a source read gives: its syntax, errors and splices ([`SourceParse.read`]).
  type Read = SourceParse.Read

  --- The errors of an outcome that its markers do not hold ([`Driver.unheld`]), by stage, each in source order.
  record Unheld
    scope_errors: {Problem}
    declared: {Problem}
    bodies: {Problem}
  end

  --- A line that refuses a module, and what it tells: an error or a warning, how many errors a line has
  --- ([`Ceilings.Count`]), or neither, where another part of the build words it.
  record Told
    --- The line as a build prints it.
    text: string
    --- The file the line names.
    file: string
    problem?: Problem
    count?: Ceilings.Count
  end

  --- What a module came to.
  record Outcome
    module: string
    source: Source
    --- The text the checker reads: the source's text, or the text a [`Driver.Build.replace`] gave, lowered
    --- ([`SourceParse.lowering`]).
    text: string
    --- The places the lowering replaced in that text, in order: none where it replaced nothing. A place of `text` is
    --- one of the text given by [`SourceParse.placed`].
    splices: {SourceParse.Splice}
    chunk: Ast.Chunk
    scoped: Scopes.Scoped
    --- Whether the text did not parse: it is lowered as far as its tree goes, for the modules that require it, and a
    --- check counts nothing of it ([`Driver.Build.result`]'s `recovered` types it).
    broken: boolean
    --- What lowering made: nil until the module is lowered.
    mut lowered: Declarations.Lowered?
    --- What checking made: nil until the module is checked, and for a module that is not.
    mut checked: Check.Checked?
    --- The errors of each stage, in source order.
    syntax: {Problem}
    mut scope_errors: mut {Problem}
    declared: mut {Problem}
    bodies: mut {Problem}
    --- Every error, in source order, and the warnings.
    mut errors: {Problem}
    warnings: mut {Problem}
    --- The type of each node the checker typed (an expression) or lowered (a type), by the id of the node.
    mut types: {integer: Types.Type}
    --- The function each call and method call took, by the id of the call node ([`Check.Checked.callees`]).
    mut callees: {integer: Types.Type}
  end

  --- The nanoseconds a build spent in each phase, for the speed of a run.
  record Timing
    --- Lexing, parsing and scoping.
    mut prepare: integer
    mut lower: integer
    mut check: integer
    --- How many modules the program lowered (not the time), for a test that a module was not lowered again.
    mut lowerings: integer
  end

  record Options
    --- The declaration files of the standard library, in the order they are lowered: each declares globals.
    globals: {Source}
    --- Called with the globals the sources declared, to take away the ones the host withholds and add the ones it
    --- provides.
    adjust: (function(globals: mut {string: Scopes.Global}))?
    --- The modules that are bindings of C, whose types the checker does not read: a type name of one is `invalid`.
    external: {string}
    --- Whether the module `name`, which a file the build read requires, is a binding of C as well: asked as each file is read, before
    --- anything of it is lowered, so whoever makes the build need not read the files first. None is where not given.
    outside?: function(name: string): boolean
    --- Whether the sources are a project's, where no marker holds anything ([`Declarations.Input.held`]).
    project?: boolean
    --- The names of the language's own modules ([`Declarations.Program.library`]); none where not given.
    library?: {string: boolean}
    --- What a `require` of `name` in the file `file` that names no module may have meant, as "`b.m` (b/m.tl)" each: the modules
    --- ending in the name ([`Driver.ending`]) that `file` may require, none where the build is not given one.
    meant?: function(name: string, file: string): {string}
    --- Whether the checker keeps the type of each node: the `types` of a result. A run that reads none leaves it, and saves the
    --- time of recording them.
    types: boolean
  end

  --- A build.
  record Build
    mut program: Declarations.Program
    --- The calls of [`Shape.record_of`] a module of the tree makes that [`internal.build.tree_program`] could not resolve before it lowered the module, one line each.
    problems: mut {string}
    timing: Timing
    --- Asks `provider` for a module after the providers added before it.
    mut provide: function(Build, provider: Provider)
    --- The module `name` (or, of a declaration file of the globals, one of its aliases) lexed, parsed and scoped, nil where no provider has it.
    mut parsed: function(Build, name: string): Outcome?
    --- Whether the build has the module `name`: a global source, a module a provider has, or one it has retired. Nothing is read
    --- to tell.
    mut provides: function(Build, name: string): boolean
    --- Lowers the modules `names`, each after what it requires, and the globals before them.
    mut lower: function(Build, names: {string})
    --- The result for `name`, lowered with what it requires. With `bodies` its bodies are checked too. nil where no
    --- provider has it. Call it for the modules you want, after [`Driver.Build.lower`] of all of them, since the
    --- errors of a module's declarations include checks that waited for a module lowered later. The bodies of a text that
    --- does not parse are checked only with `recovered`, as far as the parser recovered its tree: for the types of a text
    --- being typed, not for its errors.
    mut result: function(Build, name: string, bodies: boolean, recovered?: boolean): Outcome?
    --- The lines that refuse `result`: its syntax errors, and for each stage the errors of a code on a line whose markers do not
    --- hold them, each with its place and fix and then the count on the line and what is marked. None where the module is
    --- held. The stages are those of the tree's checks, over the same text: a module is held to its `scoped`, `declared` and
    --- `checked` markers, and to no syntax error. A module whose bodies were not checked is told so. With `markers` false (a
    --- project's, which no marker holds) every error is refused, and the lines point to no marker. `free` names, by stage
    --- (`scoped`, `declared`, `checked`), the codes that stage never refuses: a code free in one stage is still refused in
    --- another that has it. `stale`, where given, gets each marker that holds more than its line has.
    mut held: function(Build, result: Outcome, markers: boolean, free?: {string: {string}},
      stale?: mut {Ceilings.Spot}): {Told}
    --- Replaces the text of the module `name` with `text`, and returns its outcome, or nil where no provider has `name`. A module cannot be lowered twice in one program, so
    --- the program forgets the module and every module that requires it, through others as well ([`Declarations.forget`]),
    --- and lowers them again when they are next asked for, from the syntax tree the build has already; the others keep
    --- what is lowered, those retired among them, and a retired module that requires it is read from its source again. An
    --- outcome returned before for a module forgotten is no longer the build's. Where the module replaced, or one that
    --- requires it, declares a global, the build begins a new program and lowers every module again. The splices of [`internal.build.syntax_shape_specs`] are
    --- made in the text of [`Driver.Outcome.text`] and checked this way. A `reading` of `text` ([`SourceParse.Reading`]) is
    --- taken as its parse: the caller no longer reads the names' bindings off it, which this build sets again. `steps` says how
    --- `text` was made of the file's ([`SourceParse.Source.steps`]), so that the module's errors are told at the places of the file.
    mut replace: function(Build, name: string, text: string, reading?: SourceParse.Reading,
      steps?: {SourceParse.Step}): Outcome?
    -- TODO: write the declarations of a retired module ([`Types.encode_declaration`]) and its verdict to the working database,
    -- and read them back when a module requires it, once [`Declarations.Program`] can load a module from rows: its entries,
    -- aliases, statics and values have no text, and a store reads only declarations through [`Types.Loader`]. Measured over the
    -- tree (1182 modules, 2270 declarations): 0.91 MB serialized (median 96 B and p90 1.6 KB a module), and some 25 MB of the
    -- 1.5 GB a build held before modules were retired, so the rows would save little memory; they would let a build read a
    -- module's declarations without reading its source.
    --- Forgets the tokens, the syntax tree, the scopes and the result of the module `name` (and of the names it goes by):
    --- what the program knows of its declarations stays, so a module that requires it is lowered as before. The tokens,
    --- the tree and the scopes of a module are most of what a build holds, and the declarations the next module reads are a
    --- small part of it, so a caller that is done with a module retires it, and asks for the modules in the order they
    --- require one another. A module read again by [`Driver.Build.parsed`] is a new reading, outside the program;
    --- [`Driver.Build.lower`] and [`Driver.Build.result`] return nothing for it. A declaration file that declares
    --- globals is not forgotten.
    mut retire: function(Build, name: string)
    --- Whether the module `name` was retired ([`Driver.Build.retire`]) and no replacement has begun the program again since.
    mut retired: function(Build, name: string): boolean
    --- [`Driver.Build.retire`] of every module the build holds but those `keep` returns true for: for a build whose result
    --- for a module is read once it is lowered, and whose lowering of the modules it requires is not read at all.
    mut retire_all: function(Build, keep?: function(Outcome): boolean)
  end

  --- A build over `options`.
  new: function(options: Options): Build

  --- A source with the defaults: checked, no alias, and a test module only where `tests`.
  source: function(module: string, filename: string, text: string, dialect: Ast.Dialect, tests?: boolean): Source

  --- A declaration file whose globals every module may use ([`Driver.Options.globals`]): not checked, going by `aliases` as
  --- well.
  declarations: function(module: string, filename: string, text: string, aliases: mut {string}): Source

  --- The sources of a tree and the names they go by.
  type Index = SourceParse.Index

  --- The modules `entries` (pairs of a path below the root and its text) are: each `.tl` and `.d.tl` a module named by its
  --- path ([`Declarations.module_of`]), checked. A module goes by that name alone, the one the run time resolves:
  --- `b/m.tl` is `b.m`, never `m`. A project inside the tree names its modules from its own root by being built from there.
  --- `skip` says which paths are left out. A module
  --- given as both `.tl` and `.d.tl` is refused before an index is made ([`Driver.declared`]); two files that are one module
  --- otherwise (`x.tl` and `x/init.tl`, or `x.d.tl` and `x/init.d.tl`) are refused by the derive ([`internal.build.derivation`]),
  --- and are not given here. A `*_test.tl` is a test module
  --- ([`Driver.Source.tests`]). An entry may give a third word, the module it is, and a fourth, the name its findings
  --- are kept under ([`Driver.Source.pinned`]), for a source the build writes from another file, whose path says
  --- neither: the entry's path is then the name of the text, and `.d.tl` still marks a declaration. `extras` says of a file
  --- what its name does not: a test module ([`Driver.Source.tests`]).
  index: function(entries: {{string}}, skip: function(path: string): boolean, extras?: Extras): Index

  --- The complaints about the files of `entries` (as [`Driver.index`] takes them, less the `skip`ped paths) whose module is
  --- one of `names`: a project's `require("math")` would be checked against `math.tl`, where the binary resolves that call
  --- to its own module. One to a line and in the order of the files: "" for none.
  reserved: function(entries: {{string}}, skip: function(path: string): boolean, names: {string: boolean}): string

  --- The files a module may be written in below the root, in the order a declaration comes before a source: `x.d.tl`,
  --- `x/init.d.tl`, `x.tl`, `x/init.tl`.
  candidates: function(module: string): {string}

  --- Why a declaration file and a source of one module may not both be given: the complaint of `declaration` (a `.d.tl`)
  --- standing beside `source` (a `.tl`), both the module `module`. It offers both ways out: delete the declaration, or
  --- rename one of the two so that they are different modules.
  pairing: function(declaration: string, source: string, module: string): string

  --- Why the declaration file `file` (below the root) with `text` may not be a build's: "" where its leading comment names
  --- exactly one kind, `--- @kind binding` (a module implemented in C) or `--- @kind language` (the language's own
  --- declarations, allowed only for the two files that are the build's globals, [`internal.build.analysis_schema`]'s
  --- `is_language_file`, and only where `own` says the build is cosmic's own tree: a project has no such declarations,
  --- whatever it names its files). Else the complaint, which offers both ways out: tag it a binding, or write it as a `.tl`,
  --- whose types and code are checked and real at run time; the language's two files that name nothing are told to say
  --- `language`, and a file that names two kinds, to name one. A file that is no `.d.tl` is none of this helper's.
  naming: function(file: string, text: string, own: boolean): string

  --- Every complaint about the declaration files of `entries` (as [`Driver.index`] takes them, less the `skip`ped paths):
  --- those of [`Driver.pairing`] for a `.d.tl` beside a source of its module, and those of [`Driver.naming`] for a `.d.tl`
  --- that is in no pair, one to a line and in the order of the declarations: "" for none. What a build refuses a tree or
  --- project for before an index is made.
  declared: function(entries: {{string}}, skip: function(path: string): boolean, own: boolean): string

  --- [`SourceParse.lowering`]: what lowers a module before it is checked.
  lowering: function(lower: SourceParse.Lowering)

  --- The provider of `index`.
  files: function(index: Index): Provider

  --- The sources of `index` whose modules' names end in `.name`, by module: what a `require("name")` that names no module may
  --- have meant, since a module is required by its whole name.
  ending: function(index: Index, name: string): {Source}

  --- The provider of the `cosmic.*` modules `read` finds, each its stub or its source: `read` returns the text of a
  --- module, or nil. They are lowered for the types they give and never checked. A module `declared` says is one is read as a
  --- declaration file, which has no code.
  standard: function(read: Reader, declared?: function(module: string): boolean): Provider

  --- The provider of the modules whose text is `texts`, by name, unchecked.
  stubs: function(texts: {string: string}): Provider

  --- The globals the `sources` declare, `adjust`ed: what a scope builder is given for a module.
  globals: function(sources: {Source}, adjust: (function(globals: mut {string: Scopes.Global}))?): {string: Scopes.Global}

  --- A source as a build reads it, and no more: its text lexed and parsed ([`internal.build.source_parse`]).
  type Parsed = SourceParse.Parsed
  parse: function(source: Source): Parsed

  --- The errors of `result` that the markers of its text do not hold ([`internal.build.ceilings`]). Unlike [`Driver.Build.held`],
  --- it keeps errors of codes outside each stage's and takes no `free`, so it errs toward a doubt. With `markers` false (a
  --- project's, which no marker holds) every error. `text` is the module's own text where the result's is its stub, which
  --- keeps the lines and leaves the markers out.
  unheld: function(result: Outcome, markers: boolean, text?: string): Unheld

  --- The words of each of `told`.
  texts: function(told: {Told}): {string}

  --- The place in the file of the `length` bytes at `offset` of the text `result`'s tree was read from
  --- ([`Driver.Outcome.text`]), as [`SourceParse.placed`] tells one.
  placed: function(result: Outcome, offset: integer, length: integer): SourceParse.Placed

  --- The byte of the text `result`'s tree was read from that the byte `offset` of the file is: nil for a byte of what the
  --- build wrote over.
  read_byte: function(result: Outcome, offset: integer): integer?

  --- `problem`, whose place is one of the text `result`'s tree was read from, at the place it is in the file.
  filed: function(result: Outcome, problem: Problem): Problem

  --- `words`, a message or a fix of the checker's, with each place they name (`declared at 3:14`, "nested in `R` (3:14)")
  --- told as the line and column `place` returns for it.
  retold: function(words: string, place: function(y: integer, x: integer): (integer, integer)): string
end

Driver.source = SourceParse.source
Driver.declarations = SourceParse.declarations
Driver.parse = SourceParse.parse
Driver.index = SourceParse.index
Driver.pairing = SourceParse.pairing
Driver.naming = SourceParse.naming
Driver.declared = SourceParse.declared
Driver.lowering = SourceParse.lowering

local type Read = SourceParse.Read
local make = SourceParse.make
local read_source = SourceParse.read
-- The read of a source that declares the globals, which a build's start and [`Driver.globals`] share: one parse
-- serves every reader, so none may write to its syntax what another build would read differently.
local global_read = SourceParse.remembered

function Driver.globals(sources: {Driver.Source}, adjust: (function(globals: mut {string: Scopes.Global}))?):
    {string: Scopes.Global}
  local out: mut {string: Scopes.Global} = {}
  for _, source in ipairs(sources) do
    for name, g in pairs(Scopes.declared(global_read(source).chunk)) do
      out[name] = g
    end
  end
  if adjust ~= nil then
    adjust(out)
  end
  return out
end

function Driver.candidates(module: string): {string}
  local stem = module:gsub("%.", "/")
  return { stem .. ".d.tl", stem .. "/init.d.tl", stem .. ".tl", stem .. "/init.tl" }
end

function Driver.reserved(entries: {{string}}, skip: function(path: string): boolean, names: {string: boolean}): string
  local found: mut {string} = {}
  for _, entry in ipairs(entries) do
    local file = entry[1]
    if file ~= nil and entry[2] ~= nil and not skip(file) then
      local module = entry[3] or Declarations.module_of(file)
      if names[module] == true then
        found[#found + 1] = file .. ": its module is named for `" .. module .. "`, which the binary answers at run time with the " ..
          "language's own module, so a project file of that name would be checked as one thing and run as another: " ..
          "rename it (for example to `" .. module .. "_lib`)"
      end
    end
  end
  table.sort(found)
  return table.concat(found, "\n")
end

function Driver.files(index: Driver.Index): Driver.Provider
  return function(module: string): Driver.Source?
    return index.by_module[module]
  end
end

function Driver.ending(index: Driver.Index, name: string): {Driver.Source}
  local found: mut {Driver.Source} = {}
  local tail = "." .. name
  for _, source in ipairs(index.sources) do
    local module = source.module
    if index.by_module[module] == source and #module > #tail and module:sub(-#tail) == tail then
      found[#found + 1] = source
    end
  end
  table.sort(found, function(a: Driver.Source, b: Driver.Source): boolean
    return a.module < b.module
  end)
  return found
end

function Driver.standard(read: Driver.Reader, declared?: function(module: string): boolean): Driver.Provider
  return function(module: string): Driver.Source?
    local found = read(module)
    if found == nil then
      return nil
    end
    local text: string = found
    local file = module:gsub("%.", "/")
    if declared ~= nil and declared(module) then
      return Driver.declarations(module, file .. ".d.tl", text, {})
    end
    local name = file .. ".tl"
    return make(module, name, text, "tl", false, {}, false, "")
  end
end

function Driver.stubs(texts: {string: string}): Driver.Provider
  return function(module: string): Driver.Source?
    local text = texts[module]
    if text == nil then
      return nil
    end
    return make(module, module:gsub("%.", "/") .. ".tl", text, "tl", false, {}, false, "")
  end
end

--- Whether a build has started.
local record Flag
  mut done: boolean
end

--- A module the build has read: its input, and whether it is lowered and checked.
local record Entry
  result: Driver.Outcome
  input: Declarations.Input
  mut lowered: boolean
  --- Whether it and everything it requires is lowered.
  mut closed: boolean
  mut checked: boolean
  mut bodies: boolean
end

local function problem_of(kind: string, stage: string, code: string, msg: string, fix: string, y: integer, x: integer,
                          offset: integer, length: integer, other?: Scopes.Place): Driver.Problem
  return { kind = kind, stage = stage, code = code, msg = msg, fix = fix, y = y, x = x, offset = offset, length = length,
    other = other, removed = false }
end

--- Whether the text `result` is of is not its file's own: pieces were put in it, or a lowering replaced some.
local function moved(result: Driver.Outcome): boolean
  return #result.splices > 0 or #result.source.steps > 0
end

--- `at`, a place in the text of `source`, as the place it is in the file's ([`SourceParse.Source.steps`]).
local function stepped(source: Driver.Source, at: SourceParse.Placed): SourceParse.Placed
  for _, step in ipairs(source.steps) do
    local before = SourceParse.placed(step.splices, step.text, at.offset, at.length)
    at = { y = before.y, x = before.x, offset = before.offset, length = before.length, inside = at.inside or before.inside }
  end
  return at
end

function Driver.placed(result: Driver.Outcome, offset: integer, length: integer): SourceParse.Placed
  return stepped(result.source, SourceParse.placed(result.splices, result.source.text, offset, length))
end

function Driver.read_byte(result: Driver.Outcome, offset: integer): integer?
  local at: integer? = offset
  -- The last step is the one made in the file's own text.
  local steps = result.source.steps
  for i = #steps, 1, -1 do
    if at == nil then return nil end
    at = SourceParse.lowered_byte(steps[i]!.splices, at)
  end
  if at == nil then return nil end
  return SourceParse.lowered_byte(result.splices, at)
end

function Driver.filed(result: Driver.Outcome, problem: Driver.Problem): Driver.Problem
  if not moved(result) then return problem end
  local at = Driver.placed(result, problem.offset, problem.length)
  return { ...problem, y = at.y, x = at.x, offset = at.offset, length = at.length, tree_offset = problem.offset }
end

function Driver.retold(words: string, place: function(y: integer, x: integer): (integer, integer)): string
  local function placed(head: string, y: string, x: string): string
    local row, column = math.tointeger(tonumber(y)), math.tointeger(tonumber(x))
    if row == nil or column == nil then return head .. y .. ":" .. x end
    local to_row, to_column = place(row, column)
    return head .. tostring(to_row) .. ":" .. tostring(to_column)
  end
  local told = words:gsub("(declared at )(%d+):(%d+)", placed)
  return (told:gsub("(` %()(%d+):(%d+)%f[)]", placed))
end

--- `words`, of an error of `result`, with each place they name told as an error's own place is.
local function in_file(result: Driver.Outcome, words: string): string
  return Driver.retold(words, function(y: integer, x: integer): (integer, integer)
    local start = result.chunk.tokens.line[y]
    if start == nil then return y, x end
    local at = Driver.placed(result, start + x - 1, 0)
    return at.y, at.x
  end)
end

--- The problem for an error: its fix is the words of [`cosmic.removed`] where it is about a name cosmic withholds
--- ([`internal.build.removed_fix`]), else the fix the checker wrote.
local function error_of(result: Driver.Outcome, stage: string, code: string, msg: string, fix: string, y: integer, x: integer,
                        offset: integer, length: integer, argument?: Check.Argument,
                        other?: Scopes.Place, rewrite?: Check.Rewrite, cause?: string): Driver.Problem
  local instead = RemovedFix.fix({ tokens = result.chunk.tokens, scoped = result.scoped }, code, offset, length)
  local tree_offset: integer? = nil
  if moved(result) then
    tree_offset = offset
    -- The place in the text written, not the lowered one: an error in what a lowering wrote is at what it replaced,
    -- and has no rewrite, which would edit text that is not there.
    local at = Driver.placed(result, offset, length)
    if at.inside then rewrite = nil end
    local into = if rewrite ~= nil then rewrite.place else nil end
    if rewrite ~= nil and into ~= nil then
      -- A rewrite of another place is at that place of the text written, and none where the place is in what a lowering wrote.
      local target = Driver.placed(result, into.offset, into.length)
      if target.inside then
        rewrite = nil
      else
        rewrite = { before = rewrite.before, after = rewrite.after, text = rewrite.text,
          place = { y = target.y, x = target.x, offset = target.offset, length = target.length } }
      end
    end
    y, x, offset, length = at.y, at.x, at.offset, at.length
    if other ~= nil then
      local o = Driver.placed(result, other.offset, other.length)
      other = { y = o.y, x = o.x, offset = o.offset, length = o.length }
    end
    msg, fix = in_file(result, msg), in_file(result, fix)
  end
  return {
    kind = "error", stage = stage, code = code, msg = msg, fix = instead or fix, y = y, x = x, offset = offset,
    length = length, other = other, removed = instead ~= nil, argument = argument, rewrite = rewrite, cause = cause,
    tree_offset = tree_offset,
  }
end

--- `list` in source order: by offset, and where two are at one offset in the order they were found.
local function in_order(list: mut {Driver.Problem}): {Driver.Problem}
  local place: mut {Driver.Problem: integer} = {}
  for index, p in ipairs(list) do
    place[p] = index
  end
  table.sort(list, function(a: Driver.Problem, b: Driver.Problem): boolean
    if a.offset ~= b.offset then
      return a.offset < b.offset
    end
    return (place[a] or 0) < (place[b] or 0)
  end)
  return list
end

--- The top-level `local function test_*` and `bench_*` of a module ([`internal.build.test_names`]): the offsets of their names, which a test module's runner calls.
local function test_functions(scoped: Scopes.Scoped, tokens: Lexer.Tokens): {integer: boolean}
  local out: mut {integer: boolean} = {}
  for _, v in ipairs(scoped.list) do
    if v.kind == "function" and v.top and TestNames.called(v.name) then
      local offset = tokens.offset[v.declared]
      if offset ~= nil then
        out[offset] = true
      end
    end
  end
  return out
end

--- Tells `program` that the module `name` is a binding of C, before a file that requires it is lowered.
local function tell_external(program: Declarations.Program, name: string)
  program.external[name] = true -- checked: view_written
end

--- A program for the bindings of C `external` names.
local function program_of(external: {string}, library: {string: boolean}?): Declarations.Program
  local program = Declarations.new(nil, library)
  for _, name in ipairs(external) do
    tell_external(program, name)
  end
  return program
end

--- The names of `library` a program may use as globals once `adjust` has taken away what the runtime withholds (`io`): the
--- program is told of these alone, so that no refused `require` says to use a withheld library directly.
local function usable_library(library: {string: boolean}?, adjust: (function(globals: mut {string: Scopes.Global}))?):
    {string: boolean}?
  if library == nil or adjust == nil then
    return library
  end
  local left: mut {string: Scopes.Global} = {}
  for name in pairs(library) do
    left[name] = { space = "both", const = false }
  end
  adjust(left)
  local out: mut {string: boolean} = {}
  for name, named in pairs(library) do
    if left[name] ~= nil then
      out[name] = named
    end
  end
  return out
end

--- The globals lowered once, for every build of a process that reads the same global sources against the same globals
--- ([`Declarations.layer`]): the program that lowered them, and the entry of each source, in order. Lowering
--- lang/stdlib.d.tl took 12 ms of each build, and a test run makes thousands of builds.
local record Base
  program: Declarations.Program
  entries: {Entry}
end

--- The bases by what a build lowers its globals from ([`base_key`]); false where lowering them asked for a module, which
--- a base cannot hold, so each build lowers its own.
local bases: mut {string: Base | boolean} = {}
local record Count
  mut n: integer
end
--- How many keys `bases` holds: past a few, it starts again, since only a process that keeps changing what its builds
--- read meets more.
local base_count: Count = { n = 0 }

--- The number each global syntax is known by in a base's key: a read of the same text shares the syntax of the
--- first ([`SourceParse.remembered`]), though each read is a table of its own. Weak, so a syntax no read holds goes.
local chunk_ids: mut {Ast.Chunk: integer} = setmetatable({}, { __mode = "k" })
local next_chunk: Count = { n = 0 }

--- What the globals of a build are lowered from: each read, the globals after `adjust`, the bindings of C and the
--- language's own modules, as a key.
local function base_key(reads: {Read}, globals: {string: Scopes.Global}, external: {string},
                        library: {string: boolean}?): string
  local parts: mut {string} = {}
  for _, read in ipairs(reads) do
    local id = chunk_ids[read.chunk]
    if id == nil then
      next_chunk.n = next_chunk.n + 1
      id = next_chunk.n
      chunk_ids[read.chunk] = id
    end
    parts[#parts + 1] = tostring(id) .. " " .. read.source.module .. " " .. table.concat(read.source.aliases, " ")
  end
  local names: mut {string} = {}
  for name, g in pairs(globals) do
    names[#names + 1] = name .. " " .. g.space .. (if g.const then " const" else "" end)
  end
  table.sort(names)
  parts[#parts + 1] = table.concat(names, ",")
  parts[#parts + 1] = table.concat(external, ",")
  local own: mut {string} = {}
  for name in pairs(library or {}) do
    own[#own + 1] = name
  end
  table.sort(own)
  parts[#parts + 1] = table.concat(own, ",")
  return table.concat(parts, "\n")
end

function Driver.new(options: Driver.Options): Driver.Build
  local usable = usable_library(options.library, options.adjust)
  local build: Driver.Build = {
    program = program_of(options.external, usable), problems = {}, timing = { prepare = 0, lower = 0, check = 0, lowerings = 0 },
    provide = function(_self: Driver.Build, _provider: Driver.Provider) end,
    parsed = function(_self: Driver.Build, _name: string): Driver.Outcome? return nil end,
    provides = function(_self: Driver.Build, _name: string): boolean
      return false
    end,
    lower = function(_self: Driver.Build, _names: {string}) end,
    result = function(_self: Driver.Build, _name: string, _bodies: boolean): Driver.Outcome?
      return nil
    end,
    held = function(_self: Driver.Build, _result: Driver.Outcome, _markers: boolean, _free?: {string: {string}}): {Driver.Told}
      return {}
    end,
    replace = function(_self: Driver.Build, _name: string, _text: string, _reading?: SourceParse.Reading,
                       _steps?: {SourceParse.Step}): Driver.Outcome?
      return nil
    end,
    retire = function(_self: Driver.Build, _name: string) end,
    retired = function(_self: Driver.Build, _name: string): boolean
      return false
    end,
    retire_all = function(_self: Driver.Build, _keep?: function(Driver.Outcome): boolean) end,
  }
  local timing = build.timing
  --- The bindings of C: those the build was made with, and those the files read since require ([`Driver.Options.outside`]).
  local external: mut {string} = {}
  for _, name in ipairs(options.external) do
    external[#external + 1] = name
  end
  local providers: mut {Driver.Provider} = {}
  local entries: mut {string: Entry} = {}
  local globals: mut {string: Scopes.Global} = {}
  local global_entries: mut {Entry} = {}
  local started_up: Flag = { done = false }
  --- The names of the modules [`Driver.Build.retire`] forgot after the program lowered them, which nothing reads again.
  local retired: mut {string: boolean} = {}
  --- The names each module read requires, by the module: what a replacement follows to the modules that read the one it
  --- replaces, those retired among them, whose syntax tree is gone.
  local needs: mut {string: {string}} = {}
  --- The fields of each module read that are functions that take a template, by every name the module goes by: kept
  --- after the module is retired, for the lowering of a module read after it.
  local takers: mut {string: {string: string}} = {}
  --- The modules being read, by every name asked for: a module that requires one of them while it is read (a cycle)
  --- does not read it again, and finds the functions of it that take a template, which it gives before it is lowered.
  local reading: mut {string: boolean} = {}
  --- The modules, by name, whose reads lowered a call of a module replaced since by one whose functions that take a template
  --- differ: each is read again when next asked for.
  local stale: mut {string: boolean} = {}
  --- What reads a module for [`SourceParse.Takes`]: `prepare`, once it is made.
  local record Later
    mut prepare: function(name: string): Entry?
  end
  local later: Later = { prepare = function(_: string): Entry? return nil end }

  --- [`SourceParse.Takes`] over the modules of the build: a module not read yet is read for it.
  local function takes(module: string, field: string): string?
    if takers[module] == nil and reading[module] ~= true then
      local entry = later.prepare(module)
      local own = if entry ~= nil then takers[entry.result.module] else nil end
      if own ~= nil then
        takers[module] = own
      end
    end
    local held = takers[module]
    return if held ~= nil then held[field] else nil end
  end

  --- `source` read, with the functions that take a template of the modules it requires, and its own kept.
  local function read_of(source: Driver.Source, written?: string, parse?: SourceParse.Reading): Read
    reading[source.module] = true
    for _, name in ipairs(source.aliases) do
      reading[name] = true
    end
    local function done()
      reading[source.module] = nil
      for _, name in ipairs(source.aliases) do
        reading[name] = nil
      end
    end
    local was: mut {{ name: string, held?: {string: string} }} = { { name = source.module, held = takers[source.module] } }
    for _, name in ipairs(source.aliases) do
      was[#was + 1] = { name = name, held = takers[name] }
    end
    local function found(own: {string: string})
      takers[source.module] = own
      for _, name in ipairs(source.aliases) do
        takers[name] = own
      end
    end
    -- A read that raises leaves no module marked as being read, which [`takes`] would skip for the rest of a long build.
    local ran, got = pcall(read_source, source, written, takes, found, parse)
    if not ran then
      -- The text that raised gives no takers: those of the text it was to replace stand.
      for _, w in ipairs(was) do
        local held = w.held
        if held ~= nil then
          takers[w.name] = held
        else
          takers[w.name] = nil
        end
      end
      done()
      error(got, 0)
    end
    done()
    takers[source.module] = got.takers
    for _, name in ipairs(source.aliases) do
      takers[name] = got.takers
    end
    return got
  end

  local function find(module: string): Driver.Source?
    for _, provider in ipairs(providers) do
      local source = provider(module)
      if source ~= nil then
        return source
      end
    end
    return nil
  end

  --- What a `require` that names no module may have meant, for the one at `offset` of `result`: "" where the name is a global
  --- of the language (the checker's fix says to use it) or no module that the file may require ends in it, else
  --- "; did you mean `b.m` (b/m.tl)?" or the candidates, "; did you mean one of `a.m` (a/m.tl), `b.m` (b/m.tl)?".
  local function meant(result: Driver.Outcome, offset: integer): string
    local tokens = result.chunk.tokens
    local at = RemovedFix.token_at(tokens, offset)
    if at == nil then
      return ""
    end
    -- `require("m")`: the grammar refuses `require "m"` (string_call) before it is a require.
    if tokens.kind[at + 2] ~= "string" then
      return ""
    end
    local name = tokens.value[at + 2]
    local ending = options.meant
    local library = options.library
    if name == nil or ending == nil or (library ~= nil and library[name] == true) then
      return ""
    end
    local found = ending(name, result.source.filename)
    if #found == 0 then
      return ""
    elseif #found == 1 then
      return "; did you mean " .. found[1] .. "?"
    end
    -- A long list is a wall of text: the first few say what kind of name was meant.
    local shown = 5
    if #found <= shown then
      return "; did you mean one of " .. table.concat(found, ", ") .. "?"
    end
    return "; did you mean one of " .. table.concat(found, ", ", 1, shown) .. " and " .. tostring(#found - shown) ..
      " more?"
  end

  --- The fix for a name that is not declared where it names a module of cosmic as a program binds it (`Csv`:
  --- [`cosmic.csv`], and `CsvFile`: [`cosmic.csv.file`]): the line to write, so the next try needs no lookup; nil where it
  --- names none. A module is one that `options.meant` names for `cosmic.<name>`, spelled so: the binary's docs, read once
  --- and never raising, which leave out the tools' own modules. A name in lower case is a variable more often than a
  --- module, so only a capital's counts.
  local function undeclared_module(result: Driver.Outcome, offset: integer): string?
    local tokens = result.chunk.tokens
    local at = RemovedFix.token_at(tokens, offset)
    local ending = options.meant
    if at == nil or ending == nil then return nil end
    local name = tokens.text[at]
    if tokens.kind[at] ~= "identifier" or name == nil or name:match("^%u%w*$") == nil then
      return nil
    end
    local module = "cosmic." .. name:lower()
    for _, spelled in ipairs({ module, "cosmic." .. name:gsub("(%l)(%u)", "%1.%2"):lower() }) do
      for _, found in ipairs(ending(spelled, result.source.filename)) do
        if found:sub(1, #spelled + 4) == "`" .. spelled .. "` (" then
          return spelled
        end
      end
    end
    return nil
  end

  --- The fix of a name that no declaration gives and `module` has: the name the file requires it under, or the require
  --- to add.
  local function required_fix(result: Driver.Outcome, name: string, module: string, e: Scopes.Error): string, Check.Rewrite?
    -- How many bindings of the file have the name `text`.
    local function bound(text: string): integer
      local n = 0
      for _, var in ipairs(result.scoped.list) do
        if var.name == text then n = n + 1 end
      end
      return n
    end
    local held = RequireFix.name_of(result.chunk, module, e.offset, e.code == "unknown_type")
    if held ~= nil then
      -- Where another binding has the name too, it may be the one in scope here.
      local rewrite: Check.Rewrite? = if bound(held) == 1 then { before = "", after = "", text = held } else nil end
      return "this file has `" .. module .. "` as `" .. held .. "`: write `" .. held .. "`", rewrite
    end
    -- A binding of the name further in would hide the new one, which the scopes refuse.
    return "require its module above this use: `" .. RequireFix.line(name, module) .. "`",
      if bound(name) == 0 then RequireFix.rewrite(result.chunk, result.source.text, name, module) else nil end
  end

  --- Tells the program of the bindings of C that `chunk` requires, which is to be lowered.
  local function meet_bindings(chunk: Ast.Chunk)
    local outside = options.outside
    if outside == nil then return end
    for _, required in ipairs(chunk.requires) do
      local name = required.module
      if build.program.external[name] ~= true and outside(name) then
        external[#external + 1] = name
        tell_external(build.program, name)
      end
    end
  end

  --- The entry for a source that has been read: scoped against the globals.
  local function entry_of(read: Read): Entry
    local source = read.source
    local scoped = Scopes.build(read.chunk, source.filename, globals)
    meet_bindings(read.chunk)
    local required: mut {string} = {}
    for _, r in ipairs(read.chunk.requires) do
      required[#required + 1] = r.module
    end
    needs[source.module] = required
    local syntax: mut {Driver.Problem} = {}
    for _, e in ipairs(read.errors) do
      -- The second place a syntax error names: the opener an `unclosed` is missing the end of, and the like.
      local o = e.other
      local other: Scopes.Place? = if o ~= nil then { y = o.y, x = o.x, offset = o.offset, length = o.length } else nil end
      local y, x, offset, length = e.y, e.x, e.offset, e.length
      -- The read has told these places in the source's text: the steps from the file's to it are left.
      if #source.steps > 0 then
        local at = stepped(source, { y = y, x = x, offset = offset, length = length, inside = false })
        y, x, offset, length = at.y, at.x, at.offset, at.length
        if other ~= nil then
          local to = stepped(source, { y = other.y, x = other.x, offset = other.offset, length = other.length, inside = false })
          other = { y = to.y, x = to.x, offset = to.offset, length = to.length }
        end
      end
      syntax[#syntax + 1] = problem_of("error", "syntax", tostring(e.code), e.msg, e.fix, y, x, offset, length, other)
    end
    local result: Driver.Outcome = {
      module = source.module, source = source, text = read.text, splices = read.splices, chunk = read.chunk,
      scoped = scoped, broken = #syntax > 0, lowered = nil, checked = nil, syntax = syntax, scope_errors = {},
      declared = {}, bodies = {}, errors = {}, warnings = {}, types = {}, callees = {},
    }
    local held: mut {integer: boolean} = {}
    if options.project ~= true and source.pinned == "" and Markers.mentions(read.text) then
      for _, mark in ipairs(Markers.read(read.text, source.filename, read.chunk.tokens).marks) do
        for _, segment in ipairs(mark.segments) do
          if segment.stage == "checked" then held[mark.line] = true end
        end
      end
    end
    return {
      result = result, lowered = false, closed = false, checked = false, bodies = false,
      input = {
        module = source.module, filename = source.filename, chunk = read.chunk, dialect = source.dialect, scoped = scoped,
        entry = source.entry, held = held,
      },
    }
  end

  --- An entry as it was read, with nothing lowered or checked of it: for a new program.
  local function unlowered(entry: Entry): Entry
    local old = entry.result
    local result: Driver.Outcome = {
      module = old.module, source = old.source, text = old.text, splices = old.splices, chunk = old.chunk,
      scoped = old.scoped, broken = old.broken, lowered = nil, checked = nil, syntax = old.syntax, scope_errors = {},
      declared = {}, bodies = {}, errors = {}, warnings = {}, types = {}, callees = {},
    }
    return {
      result = result, lowered = false, closed = false, checked = false, bodies = false, input = entry.input,
    }
  end

  local function alias_all(entry: Entry)
    for _, name in ipairs(entry.result.source.aliases) do
      build.program:alias(name, entry.result.module)
    end
  end

  --- Lowers those of `group`, modules that require one another, that are not lowered yet.
  local function lower_group(group: {Entry})
    local left: mut {Entry} = {}
    local inputs: mut {Declarations.Input} = {}
    for _, entry in ipairs(group) do
      if not entry.lowered then
        entry.lowered = true
        left[#left + 1] = entry
        inputs[#inputs + 1] = entry.input
      end
    end
    if #left == 0 then
      return
    end
    local started = Clock.monotonic_ns()
    local lowered = build.program:lower_circle(inputs)
    timing.lower = timing.lower + Clock.monotonic_ns() - started
    timing.lowerings = timing.lowerings + #left
    for i, entry in ipairs(left) do
      entry.result.lowered = lowered[i]
      alias_all(entry)
    end
  end

  local function lower_entry(entry: Entry)
    lower_group({ entry })
  end

  --- Makes `program` provide the modules a `require` names from the entries.
  local function attach()
    build.program.provider = function(self: Declarations.Program, module: string): boolean -- checked: field_fixed
      local entry = later.prepare(module)
      if entry == nil then
        return false
      end
      self:declare(entry.input)
      alias_all(entry)
      return true
    end
  end

  --- The globals of `reads` lowered in a program of their own, for every build that lowers the same ([`Base`]); false
  --- where one has an error, which a module only a build's own providers have may be the cause of: the program has no
  --- provider, so a type of a module it does not know is an error.
  local function base_of(reads: {Read}): Base | boolean
    local program = program_of(external, usable)
    local made: mut {Entry} = {}
    for _, read in ipairs(reads) do
      local entry = entry_of(read)
      local started = Clock.monotonic_ns()
      entry.result.lowered = program:lower(entry.input)
      timing.lower = timing.lower + Clock.monotonic_ns() - started
      timing.lowerings = timing.lowerings + 1
      entry.lowered = true
      for _, name in ipairs(read.source.aliases) do
        program:alias(name, read.source.module)
      end
      made[#made + 1] = entry
    end
    if #program.waiting > 0 or next(program.store.pending) ~= nil then
      return false
    end
    for _, read in ipairs(reads) do
      if #program:errors(read.source.module) > 0 then
        return false
      end
    end
    return { program = program, entries = made }
  end

  --- Reads the global sources and lowers them, once: the globals are what every module is scoped against.
  local function start()
    if started_up.done then
      return
    end
    started_up.done = true
    local started = Clock.monotonic_ns()
    local reads: mut {Read} = {}
    for _, source in ipairs(options.globals) do
      local read = global_read(source)
      reads[#reads + 1] = read
      meet_bindings(read.chunk)
      for name, g in pairs(Scopes.declared(read.chunk)) do
        globals[name] = g
      end
    end
    local adjust = options.adjust
    if adjust ~= nil then
      adjust(globals)
    end
    local key = base_key(reads, globals, external, options.library)
    local held = bases[key]
    if held == nil then
      held = base_of(reads)
      if base_count.n >= 8 then
        bases = {}
        base_count.n = 0
      end
      bases[key] = held
      base_count.n = base_count.n + 1
    end
    if held is Base then
      build.program = Declarations.layer(held.program)
      attach()
      for _, base_entry in ipairs(held.entries) do
        local entry = unlowered(base_entry)
        entry.result.lowered = base_entry.result.lowered
        entry.lowered = true
        local module = entry.result.module
        local required: mut {string} = {}
        for _, r in ipairs(entry.result.chunk.requires) do
          required[#required + 1] = r.module
        end
        needs[module] = required
        entries[module] = entry
        for _, name in ipairs(entry.result.source.aliases) do
          entries[name] = entry
        end
        global_entries[#global_entries + 1] = entry
      end
      timing.prepare = timing.prepare + Clock.monotonic_ns() - started
      return
    end
    for _, read in ipairs(reads) do
      local entry = entry_of(read)
      entries[read.source.module] = entry
      for _, name in ipairs(read.source.aliases) do
        entries[name] = entry
      end
      global_entries[#global_entries + 1] = entry
    end
    timing.prepare = timing.prepare + Clock.monotonic_ns() - started
    for _, entry in ipairs(global_entries) do
      lower_entry(entry)
    end
  end

  local function prepare(name: string): Entry?
    start()
    local held = entries[name]
    if held ~= nil and stale[held.result.module] == true and not held.lowered then
      local old = held
      stale[old.result.module] = nil
      local again = entry_of(read_of(old.result.source))
      local keys: mut {string} = {}
      for key, entry in pairs(entries) do
        if entry == old then
          keys[#keys + 1] = key
        end
      end
      for _, key in ipairs(keys) do
        entries[key] = again
      end
      return again
    end
    if held ~= nil then
      return held
    end
    if retired[name] == true then
      return nil
    end
    local source = find(name)
    if source == nil then
      return nil
    end
    if retired[source.module] == true then
      retired[name] = true
      return nil
    end
    held = entries[source.module]
    if held == nil then
      local started = Clock.monotonic_ns()
      stale[source.module] = nil
      reading[name] = true
      local ran, got = pcall(read_of, source)
      reading[name] = nil
      if not ran then
        error(got, 0)
      end
      held = entry_of(got)
      timing.prepare = timing.prepare + Clock.monotonic_ns() - started
      entries[source.module] = held
    end
    entries[name] = held
    return held
  end
  later.prepare = prepare

  attach()

  --- Forgets `entry`, under every name it goes by. The program keeps what it lowered of it.
  local function release(entry: Entry, lowered: boolean)
    for key, held in pairs(entries) do
      if held == entry then
        entries[key] = nil
        if lowered then
          retired[key] = true
        end
      end
    end
  end

  build.provide = function(_self: Driver.Build, provider: Driver.Provider)
    providers[#providers + 1] = provider
  end

  build.provides = function(_self: Driver.Build, name: string): boolean
    start()
    return entries[name] ~= nil or retired[name] == true or find(name) ~= nil
  end

  build.parsed = function(_self: Driver.Build, name: string): Driver.Outcome?
    local entry = prepare(name)
    if entry == nil then
      if retired[name] == true then
        -- A new reading, outside the program: the module is lowered in it already.
        start()
        local source = find(name)
        if source ~= nil then
          return entry_of(read_of(source)).result
        end
      end
      return nil
    end
    return entry.result
  end

  --- Whether `entry` is one of the declaration files that declare the globals.
  local function declares_globals(entry: Entry): boolean
    for _, declaring in ipairs(global_entries) do
      if declaring == entry then
        return true
      end
    end
    return false
  end

  --- The module `name` stands for: the one its entry reads, or the program knows it as, or `name`.
  local function canonical(name: string): string
    local entry = entries[name]
    if entry ~= nil then
      return entry.result.module
    end
    local info = build.program.modules[name]
    if info ~= nil then
      return info.name
    end
    return name
  end

  --- `module` and the modules that require it, or require one of those, whether the build holds them or retired them.
  local function dependents(module: string): {string: boolean}
    local set: mut {string: boolean} = { [module] = true }
    local grew = true
    while grew do
      grew = false
      for name, required in pairs(needs) do
        if set[name] ~= true then
          for _, r in ipairs(required) do
            if set[canonical(r)] == true then
              set[name] = true
              grew = true
              break
            end
          end
        end
      end
    end
    return set
  end

  --- The text of `held`, which the program has met, put in place of it in a new program, where every module is lowered again,
  --- those retired among them when they are next asked for.
  local function begin_again(held: Entry, fresh: Entry)
    for key in pairs(retired) do
      retired[key] = nil
    end
    -- Every entry again, each name standing for the entry its old one stood for.
    local made: mut {Entry: Entry} = {}
    local function again(entry: Entry): Entry
      if entry == held then
        return fresh
      end
      local kept = made[entry]
      if kept == nil then
        kept = unlowered(entry)
        made[entry] = kept
      end
      return kept
    end
    local names: mut {string: Entry} = {}
    for key, entry in pairs(entries) do
      names[key] = again(entry)
    end
    for key, entry in pairs(names) do
      entries[key] = entry
    end
    local replaced: mut {Entry} = {}
    for _, entry in ipairs(global_entries) do
      local swapped = again(entry)
      replaced[#replaced + 1] = swapped
    end
    global_entries = replaced
    build.program = program_of(external, usable)
    attach()
    for _, entry in ipairs(global_entries) do
      lower_entry(entry)
    end
  end

  --- Whether two modules' functions that take a template, and their modes, are the same.
  local function same_takers(a: {string: string}?, b: {string: string}?): boolean
    local x, y = a or {}, b or {}
    for field, mode in pairs(x) do
      if y[field] ~= mode then return false end
    end
    for field in pairs(y) do
      if x[field] == nil then return false end
    end
    return true
  end

  --- Forgets `set`, the modules that read the one replaced, in the program that keeps the rest: false, with nothing changed,
  --- where one of them declares a global, which a module that does not require it may name.
  local function forget_dependents(held: Entry, fresh: Entry, set: {string: boolean}): boolean
    for _, entry in ipairs(global_entries) do
      if set[entry.result.module] == true then
        return false
      end
    end
    local names: mut {string} = {}
    for module in pairs(set) do
      names[#names + 1] = module
    end
    -- The names the modules go by, before the program forgets them.
    local answered: mut {string: boolean} = {}
    for key, info in pairs(build.program.modules) do
      if set[info.name] == true then
        answered[key] = true
      end
    end
    if not Declarations.forget(build.program, names) then
      return false
    end
    for key in pairs(retired) do
      if answered[key] == true or set[key] == true then
        retired[key] = nil
      end
    end
    local made: mut {Entry: Entry} = {}
    local swaps: mut {string: Entry} = {}
    for key, entry in pairs(entries) do
      if entry == held then
        swaps[key] = fresh
      elseif set[entry.result.module] == true then
        local kept = made[entry]
        if kept == nil then
          kept = unlowered(entry)
          made[entry] = kept
        end
        swaps[key] = kept
      end
    end
    for key, entry in pairs(swaps) do
      entries[key] = entry
    end
    return true
  end

  -- TODO: keep what is lowered of the other modules across the replacement of a declaration file of the globals, or of a module
  -- one requires, once a Declarations.Program forgets the globals and values of a module (lang/declarations.tl, `globals` and
  -- `values`): a module that names a global needs no `require`, so the program begins again for such a replacement.
  build.replace = function(_self: Driver.Build, name: string, text: string, parse?: SourceParse.Reading,
                           steps?: {SourceParse.Step}): Driver.Outcome?
    local held = prepare(name)
    if held == nil then
      return nil
    end
    local old = held.result.source
    local source = make(old.module, old.filename, text, old.dialect, old.checked, old.aliases, old.tests, old.pinned,
      old.entry, steps)
    local started = Clock.monotonic_ns()
    local before = takers[old.module]
    local fresh = entry_of(read_of(source, text, parse))
    timing.prepare = timing.prepare + Clock.monotonic_ns() - started
    -- Where the functions of the module that take a template changed, the modules that require it are read again when
    -- next asked for, so that their calls of those functions are lowered by the new signatures.
    if not same_takers(before, takers[old.module]) then
      for module, required in pairs(needs) do
        for _, r in ipairs(required) do
          if module ~= old.module and canonical(r) == old.module then
            stale[module] = true
          end
        end
      end
    end
    if build.program.modules[old.module] == nil then
      -- The program has not met the module, so nothing in it depends on the text that goes: the text that replaces it
      -- stands in the entries, and every other module stays lowered but those read again.
      for key, entry in pairs(entries) do
        if entry == held then
          entries[key] = fresh
        end
      end
      return fresh.result
    end
    -- The modules that do not require the one replaced keep what the program lowered of them; it forgets the others, which
    -- are lowered again when they are next asked for.
    -- The store holds its types weakly, so a forgotten type goes once nothing keeps it, and each forgetting reads every type
    -- held: once the dead types something keeps are more than the store's own live ones (a store layered on the library's
    -- counts only its own) the program begins again, so that the store's size and the cost of an edit stay within twice
    -- what is live. Dead types the collector has not yet swept count too, so a full collection settles the count before a
    -- new program, which costs far more, is begun for them.
    local held_types = Types.held(build.program.store)
    if held_types.dead > held_types.live then
      collectgarbage("collect")
      held_types = Types.held(build.program.store)
    end
    if held_types.dead <= held_types.live and not declares_globals(held) and forget_dependents(held, fresh, dependents(old.module)) then
      return fresh.result
    end
    begin_again(held, fresh)
    return fresh.result
  end

  build.lower = function(_self: Driver.Build, names: {string})
    start()
    -- The modules in groups that require one another (Tarjan's strongly connected components), each after those it
    -- requires. A group is lowered in the order of its names, so that its types do not depend on which was asked for.
    local place: mut {Entry: integer} = {}
    local grouped: mut {Entry: boolean} = {}
    local stack: mut {Entry} = {}
    local groups: mut {{Entry}} = {}
    local count = 0
    --- The least place of the stack that the module `name` leads back to; nil where it is in a group, or is no module.
    local function visit(name: string): integer?
      local entry = prepare(name)
      if entry == nil or grouped[entry] == true or entry.closed then
        return nil
      end
      local met = place[entry]
      if met ~= nil then
        return met
      end
      count = count + 1
      local own = count
      local low = own
      place[entry] = own
      stack[#stack + 1] = entry
      for _, r in ipairs(entry.result.chunk.requires) do
        low = math.min(low, visit(r.module) or low)
      end
      if low == own then
        local group: mut {Entry} = {}
        local member: Entry
        repeat
          member = assert(table.remove(stack))
          group[#group + 1] = member
          grouped[member] = true
        until member == entry
        table.sort(group, function(a: Entry, b: Entry): boolean
          return a.result.module < b.result.module
        end)
        groups[#groups + 1] = group
      end
      return low
    end
    for _, name in ipairs(names) do
      local _ = visit(name)
    end
    for _, group in ipairs(groups) do
      lower_group(group)
      for _, entry in ipairs(group) do
        entry.closed = true
      end
    end
  end

  build.retire = function(_self: Driver.Build, name: string)
    local entry = entries[name]
    if entry == nil or declares_globals(entry) then
      return
    end
    release(entry, entry.lowered)
  end

  build.retired = function(_self: Driver.Build, name: string): boolean
    return retired[name] == true
  end

  build.retire_all = function(_self: Driver.Build, keep?: function(Driver.Outcome): boolean)
    -- Taking a name out of `entries` while it is walked is allowed; adding one is not, and `release` adds none.
    for _, entry in pairs(entries) do
      if not declares_globals(entry) and (keep == nil or not keep(entry.result)) then
        release(entry, entry.lowered)
      end
    end
  end

  build.result = function(self: Driver.Build, name: string, bodies: boolean, recovered?: boolean): Driver.Outcome?
    local entry = prepare(name)
    if entry == nil then
      return nil
    end
    self:lower({ name })
    local result = entry.result
    local source = result.source
    local lowered = result.lowered
    if bodies and not entry.bodies and (not result.broken or recovered == true) then
      entry.bodies = true
      if source.dialect == "tl" and source.checked and lowered ~= nil then
        local started = Clock.monotonic_ns()
        local checked = Check.check(build.program, entry.input, lowered, options.types)
        timing.check = timing.check + Clock.monotonic_ns() - started
        result.checked = checked
        for _, e in ipairs(checked.errors) do
          local code = tostring(e.code)
          local msg = e.msg
          if code == "require_unknown" then
            msg = msg .. meant(result, e.offset)
          end
          table.insert(result.bodies, error_of(result, "checked", code, msg, e.fix, e.y, e.x, e.offset, e.length,
            e.argument, e.other, e.rewrite, e.cause))
        end
        local exempt: {integer: boolean} = {}
        if source.tests then
          exempt = test_functions(result.scoped, result.chunk.tokens)
        end
        for _, w in ipairs(checked.warnings) do
          if not (w.code == "unused_function" and exempt[w.offset] == true) then
            local at = Driver.placed(result, w.offset, w.length)
            local tree_offset = if moved(result) then w.offset else nil end
            result.warnings[#result.warnings + 1] = {
              kind = w.kind, stage = "warning", code = w.code, msg = w.msg, fix = w.fix, y = at.y, x = at.x,
              offset = at.offset, length = at.length, removed = false,
              tree_offset = tree_offset,
            }
          end
        end
        if options.types then
          local types = checked.types
          for id, t in pairs(lowered.types) do
            types[id] = t -- checked: view_written
          end
          result.types = types
          result.callees = checked.callees
        end
      end
    end
    if not entry.checked then
      entry.checked = true
      for _, e in ipairs(result.scoped.errors) do
        local fix = e.fix
        local module: string? = nil
        local named: string? = nil
        local rewrite: Check.Rewrite? = nil
        -- A module's name used as a value ([`Json.encode`]) or as a type alone (`local v: Json.Value`) is one a require binds.
        if (e.code == "unknown_variable" or e.code == "unknown_type") and e.msg:sub(-#" is not declared") == " is not declared" then
          local at = RemovedFix.token_at(result.chunk.tokens, e.offset)
          local text = if at ~= nil then result.chunk.tokens.text[at] else nil end
          -- Not where a near name is declared ("if you meant `csv`"): that one is more likely what was meant, for the fix.
          if fix:sub(1, #"if you meant ") ~= "if you meant " then
            module = undeclared_module(result, e.offset)
            if module ~= nil then
              named = text or ""
              fix, rewrite = required_fix(result, named, module, e)
            end
          end
          -- Where the docs name no module, a capitalized name is still the guess a caller may try: the check again
          -- drops it where the module is none.
          if module == nil and text ~= nil and text:match("^%u%w*$") ~= nil then
            module = "cosmic." .. text:lower()
            named = text
          end
        end
        local problem = error_of(result, "scoped", tostring(e.code), e.msg, fix, e.y, e.x, e.offset, e.length, nil, e.other,
          rewrite)
        problem.module = module
        problem.named = named
        table.insert(result.scope_errors, problem)
      end
      if lowered ~= nil then
        for _, e in ipairs(build.program:errors(result.module)) do
          table.insert(result.declared, error_of(result, "declared", tostring(e.code), e.msg, e.fix, e.y, e.x,
            e.offset, e.length, nil, e.other))
        end
      end
    end
    local all: mut {Driver.Problem} = {}
    for _, list in ipairs({ result.syntax, result.scope_errors, result.declared, result.bodies }) do
      for _, p in ipairs(list) do
        all[#all + 1] = p
      end
    end
    result.errors = in_order(all)
    return result
  end

  build.held = function(_self: Driver.Build, result: Driver.Outcome, markers: boolean, free?: {string: {string}},
                        spots?: mut {Ceilings.Spot}): {Driver.Told}
    local out: mut {Driver.Told} = {}
    local source = result.source
    local file = source.filename
    if source.pinned ~= "" then
      file = source.pinned
    end
    local function stage(list: {Driver.Problem}, codes: {string}, name: Ceilings.Stage, what: string)
      local exempt: mut {string: boolean} = {}
      for _, code in ipairs((free or {})[tostring(name)] or {}) do
        exempt[code] = true
      end
      local problems: mut {Driver.Problem} = {}
      local findings: mut {Ceilings.Finding} = {}
      for _, p in ipairs(list) do
        if exempt[p.code] ~= true then
          problems[#problems + 1] = p
          findings[#findings + 1] = { code = p.code, y = p.y, x = p.x, msg = p.msg, fix = p.fix, cause = p.cause }
        end
      end
      -- The markers are comments of the text itself; a text the build writes from another file has none, and a project's
      -- holds none.
      local text = source.text
      if source.pinned ~= "" or not markers then
        text = ""
      end
      local judged = Ceilings.marked(name, file, text, findings, codes, what, not markers)
      for _, line in ipairs(judged.lines) do
        local at = line.error
        out[#out + 1] = { text = line.text, file = file, problem = if at ~= nil then problems[at] else nil end, count = line.count }
      end
      if spots ~= nil then
        for _, spot in ipairs(judged.stale) do
          spots[#spots + 1] = spot
        end
      end
    end
    if result.broken then
      for _, p in ipairs(result.syntax) do
        local text = file .. ":" .. tostring(p.y) .. ":" .. tostring(p.x) .. ": " .. p.msg .. " (" .. p.code .. "): " .. p.fix
        out[#out + 1] = { text = text, file = file, problem = p }
      end
      return out
    end
    stage(result.scope_errors, Scopes.codes, "scoped", "scopes")
    stage(result.declared, Declarations.codes, "declared", "declarations")
    stage(result.bodies, Check.codes, "checked", "bodies")
    if source.checked and source.dialect == "tl" and result.checked == nil then
      out[#out + 1] = { file = file, text = file .. ": its bodies were not checked, so no marker on them was held: ask for " ..
          "the result with the bodies checked" }
    end
    return out
  end

  return build
end

function Driver.texts(told: {Driver.Told}): {string}
  local out: mut {string} = {}
  for _, line in ipairs(told) do
    out[#out + 1] = line.text
  end
  return out
end

function Driver.unheld(result: Driver.Outcome, markers: boolean, text?: string): Driver.Unheld
  local source = result.source
  -- As [`Driver.Build.held`] reads them: a text the build writes from another file has no markers, and a project's none.
  local marked = if source.pinned ~= "" or not markers then "" else text or source.text end
  local file = if source.pinned ~= "" then source.pinned else source.filename end
  local function stage(list: {Driver.Problem}, codes: {string}, name: Ceilings.Stage): {Driver.Problem}
    local held = Ceilings.holds(name, file, marked, codes)
    local found: mut {integer: mut {string: integer}} = {}
    for _, p in ipairs(list) do
      local on = found[p.y] or {}
      found[p.y] = on
      on[p.code] = (on[p.code] or 0) + 1
    end
    -- A line's errors of a code are held together or refused together, as the markers count them.
    local out: mut {Driver.Problem} = {}
    for _, p in ipairs(list) do
      if assert(assert(found[p.y])[p.code]) > ((held[p.y] or {})[p.code] or 0) then
        out[#out + 1] = p
      end
    end
    return out
  end
  return {
    scope_errors = stage(result.scope_errors, Scopes.codes, "scoped"),
    declared = stage(result.declared, Declarations.codes, "declared"),
    bodies = stage(result.bodies, Check.codes, "checked"),
  }
end

return Driver
