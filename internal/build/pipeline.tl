--- The build's compile with the checker ([`internal.build.grammar_mode`]): a module of the staged tree is read, checked against
--- its markers and written as Lua and bytecode by [`internal.build.driver`] and [`lang.codegen`]. [`Pipeline.generate`] gives what
--- [`internal.build.importer`] asks of a compile. The rows of a parse are [`internal.build.parse_derive`]'s.
---
--- THE PROGRAM is every module of the staged tree (the `inputs` of the working database), in cosmic's grammar, set up as the
--- pins are measured ([`internal.build.tree_program`]); the `cosmic.*` modules the tree does
--- not hold (a project's `require` of the standard library) are the binary's own, each its stub or its source, and the
--- bindings of C are typed from the declarations the build writes of the headers ([`cosmic.sys`], the raw process and socket
--- tables), the tree's or the binary's. The globals of every module are the declarations of the Lua standard library: in
--- cosmic's tree the files [`lang/prelude.d.tl`] and [`lang/stdlib.d.tl`], in a project the ones the tool carries
--- ([`internal.build.checker_declarations`]).
---
--- A project written in a form only the fork read is refused with the checker's words and fix
--- ([`internal.build.error_catalog`], [`internal.build.error_render`]).
---
--- A MODULE IS REFUSED for an error with no marker on its line ([`internal.build.ceilings`]), for a text that does
--- not parse and for a construct the generator does not write. The
--- other refusals are listed in internal.build.pipeline.residue.
---
--- A MODULE IS KEYED by its text, markers and all, and the whole compile by the code that compiles ([`code_identity.coded`]), so that
--- an edit to a module or to the checker judges a module another run compiled again. The standard library the module was
--- checked against is in that identity too, by the runtime basis.
local AnalysisSchema = require("internal.build.analysis_schema")
local Ceilings = require("internal.build.ceilings")
local Codes = require("lang.check_codes")
local Computes = require("internal.build.computes")
local ComputesList = require("internal.build.computes_list")
local Markers = require("internal.build.markers")
local CheckerDeclarations = require("internal.build.checker_declarations")
local CompileGrammar = require("internal.build.compile_grammar")
local Ast = require("lang.ast")
local Rules = require("internal.build.contract_rules")
local Doctest = require("internal.build.doctest")
local Driver = require("internal.build.driver")
local ParseDerive = require("internal.build.parse_derive")
local ErrorRender = require("internal.build.error_render")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Lexer = require("lang.lexer")
local LuaTail = require("internal.build.lua_tail")
local MainLocals = require("internal.build.main_locals")
local Node = require("internal.build.syntax_node")
local ProjectRefusals = require("internal.build.project_refusals")
local library_record = require("internal.build.library_record")
local SourceParse = require("internal.build.source_parse")
local type Rewrite = require("lang.rewrite")
local positions = require("internal.build.positions")
local Receivers = require("internal.build.syntax_receivers")
local RecordSplices = require("internal.build.syntax_record_splices")
local Report = require("internal.build.syntax_report")
local Stub = require("internal.build.syntax_stub")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local String = require("cosmic.string")
local SyntaxContracts = require("internal.build.syntax_contracts")
local TreeProgram = require("internal.build.tree_program")
local TemplateLower = require("internal.build.template_lower")
local Warm = require("internal.build.warm")
local standard_text = require("internal.build.standard_text")
local StandardMeant = require("internal.build.standard_meant")
local type Plans = require("internal.build.plans")
-- Declares what text this module reads ([`internal.build.code_walk`]'s `markers`): pipeline, stubs.
local _ = require("internal.build.reads.pipeline")
-- Required for no use here: the edge puts in the walk of the checker's readers ([`internal.build.code_walk`]), and in the closure
-- of each test that loads this module, the code that names every compile's key ([`code_identity.coded`]) and the
-- catalog a compile writes. A compile loads this module anyway, and a run that compiles nothing loads neither.
local _ = require("internal.build.code_identity")
local _ = require("internal.build.error_catalog")
local LibraryNames = require("internal.cosmic.library_names")
local type Module = Plans.Module

-- A build lowers each [`Template.text`] of a literal before it checks the module ([`internal.build.template_lower`]).
Driver.lowering({ lower = TemplateLower.lower, takers = TemplateLower.takers })

-- Each build reads the globals of the declarations the binary carries, a parse kept for the process
-- ([`internal.build.source_parse`]'s `remembered`): a forking test worker parses them once, for each of its copies.

local record Pipeline
  --- Whether [`Pipeline.build`] refused the tree for what it holds, rather than for a trouble reading it.
  type Refusal = ParseDerive.Refusal

  --- What a pipeline is made of besides the tree.
  record Options
    --- The standard library's declarations, which every module's globals are made of ([`internal.build.tree_program`]).
    globals: TreeProgram.Globals
    --- Whether the checker keeps the type of each node, which the readers of the type report need.
    mut types: boolean
    --- Gives the `cosmic.*` modules the tree does not hold, each its stub or its source: [`Pipeline.carried`] where
    --- not given.
    mut standard: Driver.Provider?
    --- Whether the tree is a project outside cosmic's own, whose checker is its own and which no marker holds: every error
    --- refuses. Absent for cosmic's tree, whose markers hold what they mark.
    project: boolean?
    --- Whether an unused name (`unused_*`) is let pass rather than told: for code that runs (`cosmic -e`, a file run
    --- alone, an agent's snippet), which no one reviews. `cosmic fix` and a tree's tests still tell it.
    mut lax?: boolean
    --- Whether the text is a chunk of `cosmic -e` (or `cosmic -`), run once and read by no one after: a
    --- `c and x or y` (and_ternary) and operators that mix without parentheses (mixed_operators) are let pass in it
    --- too. An agent's snippet is not one: it is told the rewrite, so the model learns it.
    mut throwaway?: boolean
    --- Whether the text goes on: it is a session of `cosmic repl` so far, so a name its later entries may read is no
    --- fault where it is assigned and not yet read, nor is a local declared again.
    mut goes_on?: boolean
    --- Whether a text checked alone is held to what a run of its tree holds it to besides the checker: the error-slot
    --- discipline ([`internal.build.syntax_contracts`]). A run holds it to none, and so does a snippet, which no one calls.
    mut contracts?: boolean
    --- The modules of the working directory's tree that the checked text requires, by module, each its file and its
    --- text: what `standard` read of the tree ([`internal.build.chunk_requires`]), and so what the text is checked with and what runs
    --- with it. Their bodies are checked as the text's are, and their Lua written beside its own
    --- ([`Pipeline.Alone.nearby`]). nil where `standard` reads only `cosmic.*` modules.
    mut nearby?: {string: Nearby}
  end

  --- A module of the working directory's tree, as [`Pipeline.Options.nearby`] holds it.
  record Nearby
    --- Its path from the tree's root, as its errors name it.
    file: string
    --- Its text, as it was read.
    text: string
  end

  --- A build over the tree.
  record Built
    build: Driver.Build
    --- The sources of the tree and the modules they go by, which a build that reads the stub of a standard-library module
    --- in place of its source is made from.
    index: Driver.Index
    --- The declarations and the provider [`Pipeline.options`] gave, which that build is made with.
    globals: TreeProgram.Globals
    standard: Driver.Provider
    --- Whether the checker kept the type of each node, which the readers of the type report need.
    types: boolean
    --- Whether the build is a project's, outside cosmic's tree ([`Pipeline.Options`]'s `project`), whose programs are held to
    --- what [`internal.build.project_refusals`] says.
    project: boolean?
    --- The stubs a caller gave ([`Pipeline.over`]), by module: none for a build that makes them of what it reads.
    given: {string: string}
    --- The stub of each standard-library module of the tree that a project's checker would read in its place, as a source that
    --- stands for the module and its aliases, made when the first is judged.
    mut stubs: {string: Driver.Source}?
    --- The stubs the stage derived of each standard-library module (the working database's `stubs` table), by the
    --- SHA-256 of the source they were made from: what [`stubs_of`] would make of each, without parsing the library
    --- again. Empty where none were read; a source whose hash is missing here is parsed.
    stored: mut {string: Stub.Made}
    --- The build that reads those stubs where it reads their sources, made when the first stub is judged.
    mut stubbed: Driver.Build?
    --- Whether the declarations of a module stand, by path, for each module [`Pipeline.generate`] refused and each
    --- [`Pipeline.examine`] read: it parsed, and no error of its scopes or its declarations lies outside the body of a
    --- function, so what a module that requires it reads of it is what the module declares. A module that returns what
    --- no declaration describes has none that stand, nor has one with an error in a `return`: a value that does not fit
    --- the results declared is as often mended in the declaration, which a finding of the other module would rest on.
    --- Absent for a module that was written.
    standing: mut {string: boolean}
    --- The modules the caller has yet to write, which it sets before it compiles one and takes from as it goes: a compile
    --- retires what its module requires as it lowers it, but these. Nil where the caller does not say, and what a module
    --- requires is then held.
    mut rest?: {string: boolean}
    --- The text of a module as it is written, nil of one that is not the tree's: given where the index does not hold the
    --- tree (the language server's), whose modules the build has as the stubs they serve.
    text_of?: function(name: string): string?
  end

  --- The options for the tree at `root`, `own` when it is cosmic's own ([`internal.build.tree`]): the declarations and the
  --- markers it holds; in any other tree, a project's, the declarations of the standard library the tool carries
  --- ([`internal.build.checker_declarations`]) and no marker, so that every error of the checker refuses. nil and why where the
  --- tool carries none of the declarations (a tool older than this one: boot it again).
  options: function(root: string, own: boolean): Options?, string

  --- The options for a project outside cosmic's tree, whose globals are the declarations `texts` ([`Pipeline.options`] gives
  --- the ones the tool carries): no markers, so every error of the checker refuses.
  project: function(texts: CheckerDeclarations.Texts): Options

  --- The options for a source that is no tree's (a lone file, a generated source): the declarations the tool carries
  --- ([`internal.build.checker_declarations`]) and no markers. nil and why where the tool carries none.
  alone: function(): Options?, string

  --- The Lua of the source `text`, which is the file `file`, checked as a module of its own that requires only what the
  --- binary carries ([`Pipeline.carried`]) and written for `options`: nil and every line the checker refuses it for. Nothing
  --- is pinned but what a lone source returns: with `declared_return`, it is held to a declaration as
  --- a tree holds a module's (`export_not_declared`), as for a file, whose entry point its tree would hold so; without, it
  --- is free, as for a chunk of `cosmic -e`, whose `return` is its exit code. The contracts are asked for by
  --- [`Pipeline.Options.contracts`]; the test tail and the record-field uses are the tree's compile alone.
  lone: function(file: string, text: string, options: Options, tests?: boolean, declared_return?: boolean): string?, string

  --- The modules the source `text`, the file `file`, requires by a literal name, in the order they stand (a type-only require
  --- among them): the syntax tree of the checker's parse of the text. nil and the refusal, in the checker's words,
  --- where the text does not parse.
  requires: function(file: string, text: string): {string}?, string

  --- What [`Pipeline.checked_alone`] made of a source: its Lua, or the lines that refuse it: a problem each, or a count or a heading of them.
  record Alone
    code: string?
    lines: {string}
    --- What each of `lines` tells, in their order: [`Pipeline.refused`] makes both.
    told: {Driver.Told}
    --- The Lua of each module of [`Pipeline.Options.nearby`] the text reached, by module, where none was refused.
    nearby?: {string: string}
    --- Where it is refused: the rewrites of its errors that put each right with the meaning kept ([`lang.rewrite`]).
    edits?: {Rewrite.Edit}
    --- How many of the errors told past the syntax errors, of the text with those repaired, have a rewrite.
    later?: integer
    --- Where it is refused for names not declared that are each a module of cosmic's ([`Pipeline.implied`]): `{ name,
    --- module }` of each, in the order they first stand.
    implicit?: {{string}}
  end

  --- The refusal whose lines are those of `told`.
  refused: function(told: {Driver.Told}, edits?: {Rewrite.Edit}, implicit?: {{string}}): Alone

  --- `made`, the refusal of `text` as the file `file`, made again where it is refused only for names that are the
  --- capitalized names of modules of cosmic's (`Csv` for [`cosmic.csv`], `Json`, `Fs`): the text is checked again with
  --- `local Csv = require("cosmic.csv")` before its first line (after a `#!` line, on the line after it), on that line,
  --- as if the program had written it, and what that makes is told as the text's own (the places of its messages, edits
  --- and problems on that line are moved back by what was added). `again` checks a
  --- text. A program that binds a name itself declares it, so it is never refused for it. Where the second check is
  --- refused too, its refusal is the answer, so one try tells all the faults and the names are not told twice.
  implied: function(made: Alone, file: string, text: string, again: function(text: string): Alone): Alone

  --- `made`, the refusal of a text of the file `file` with `width` bytes put in after its first `lead`, which end the line
  --- before `y`, told as the refusal of the text without them: on line `y` the places of its messages, edits and problems
  --- are moved back by `width`. An edit within what was put in is left out, and a line about what was put in has no problem.
  moved_back: function(made: Alone, file: string, y: integer, lead: integer, width: integer): Alone

  --- The rewrites of the errors of `result` that put each right with the meaning kept ([`lang.rewrite`]), less those
  --- a marker of its text holds (`-- checked: concat_type`): the one path by which cosmic agent's run rewrites a refused
  --- snippet and `cosmic fix` a refused file. They are told at their places in the file ([`Driver.placed`]).
  edits: function(result: Driver.Outcome): {Rewrite.Edit}

  --- [`Pipeline.lone`] with the refusal as a line for each problem, for a caller that lists them.
  --- With `entry`, the source is an entry point: what it returns is called with the command line's words
  --- ([`Declarations.Input.entry`]).
  checked_alone: function(file: string, text: string, options: Options, tests?: boolean, declared_return?: boolean,
    entry?: boolean): Alone
  --- [`Pipeline.checked_alone`] of each of `items`, `{ file, text }`, in one build: what each lowers of the standard
  --- library is lowered once for all, as it is for the files of a tree. Each result is the one its text alone has: a
  --- text that names [`LONE`], as the items' modules are named, is checked in a build of its own. The build holds every
  --- item until the last is checked.
  checked_alone_each: function(items: {{string}}, options: Options, tests?: boolean, declared_return?: boolean,
    entry?: boolean): {Alone}

  --- A checker that lives on: one build over the options it was made with, which checks one text after another as the
  --- module [`LONE`], each the file it was named, as [`Pipeline.checked_alone`] checks one. What a text lowers of the
  --- standard library stays lowered for the next, so a text that requires what an earlier one did is checked without
  --- lowering it again ([`Driver.Build.replace`]). A text with calls to splice ([`internal.build.syntax_record_splices`]) is checked
  --- in a build of its own.
  record Kept
    --- [`Pipeline.checked_alone`] of `text` in the kept build.
    --- With `plain`, a name not declared stays refused: no module of cosmic's is bound for it ([`Pipeline.implied`]).
    check: function(Kept, text: string, plain?: boolean): Alone
    --- How many modules its build lowered so far, the texts' own among them: a text that requires only what an earlier
    --- one lowered adds one, its own.
    lowerings: function(Kept): integer
  end
  --- A [`Pipeline.Kept`] whose texts are each the file `file`, with `options`, `tests`, `declared_return` and `entry` as
  --- [`Pipeline.checked_alone`] takes them.
  kept_alone: function(file: string, options: Options, tests?: boolean, declared_return?: boolean, entry?: boolean): Kept

  --- The `cosmic.*` modules of the running binary, each its stub or its source ([`internal.build.standard_text`]), a declaration
  --- ([`cosmic.sys`]) as one.
  carried: function(): Driver.Provider

  --- What a file checked alone is told of a `require` of the module `name` where the standard library keeps it to its
  --- directory ([`positions.kept`] over what the binary records, read once), and nil of any other: what
  --- [`ProjectRefusals.places`] takes, since no check of positions runs over a lone file.
  kept: function(name: string): positions.Kept?

  --- [`Pipeline.carried`] widened to every module of the running binary, the tool's own beside the standard library's
  --- ([`internal.build.standard_text`]'s `own`): what `cosmic -e` types its chunk against.
  carried_own: function(): Driver.Provider

  --- A build over the modules of `entries`: pairs of a file and its text, with the module and the name its findings are told
  --- under for a source written from another file ([`Driver.index`]). `kinds` says of each file what the working database
  --- says of its input (`test`, ...); a `test` has its functions called from outside. `stubs` gives the stub of a
  --- standard-library module, by module, which a build otherwise makes of what it read of it.
  over: function(entries: {{string}}, kinds: {string: string}, options: Options, stubs?: {string: string}): Built

  --- A build over the `inputs` of the working database `db`: the tree and what is written from it (the guides, the
  --- templates, the bindings of C).
  build: function(db: Sqlite.Handle, options: Options, refusal?: Refusal): Built?, string

  --- The Lua and the bytecode of the module `m`, checked and written by the checker: nil and why where the module is refused. A module is refused for a count over its ceiling
  --- ([`Driver.Build.held`]), a call no rule of the discipline judged with no `untyped` marker, and the
  --- generator's own refusals; and the compile holds besides:
  --- a module of the error-slot discipline to it ([`internal.build.syntax_contracts`]), a standard-library module to its stub
  --- ([`internal.build.syntax_stub`]), and it finds the record-field uses `cosmic uses` lists ([`internal.build.syntax_receivers`]). With
  --- `facts` each read of a place a test narrowed is wrapped in a check ([`lang.fact_wraps`]). Where `judged` is false (a
  --- stale tool rebuilding itself) a breach of the discipline or of the stub is kept and the compile marked `refused`. `built` must have kept the types ([`Pipeline.Options.types`]). The line of an error the docs cover
  --- carries a pointer to them when `hints` is given (the databases to look in, as [`ErrorRender.Hints`]). The module is
  --- retired from the build when it is written ([`Driver.Build.retire`]), so a build writes a module once, and the caller
  --- asks for the modules in the order they require one another: the build then holds the declarations of the modules it has
  --- written and the syntax of the one it is writing. The collector is generational from the first module.
  generate: function(m: Module, built: Built, facts?: boolean, judged?: boolean, hints?: function(): {Sqlite.Handle}, {boolean}):
      Plans.Generated?, string

  --- [`Pipeline.generate`] for a build the caller keeps across edits of a module (`cosmic lsp`'s session): the module is
  --- checked and judged as it is there, and it is neither retired nor written as bytecode (nor are its record-field uses read), so the caller may put
  --- another text in its place ([`Driver.Build.replace`]) and ask again. The calls of [`Shape.record_of`] are resolved by the caller. The
  --- types the checker kept of the module are let go once read. It returns the lines that refuse the module, each with
  --- what it tells: none where [`Pipeline.generate`] would write it. The markers of such a module that hold more than their
  --- lines have go in `stale`: none of a refused one, where a finding may be missing for the error alone.
  review: function(m: Module, built: Built, hints?: ErrorRender.Hints, stale?: mut {Ceilings.Spot}): {Driver.Told}

  --- What [`Pipeline.generate`] would refuse the module `m` for, "" where it would write it: `m` is checked and judged as
  --- a compile does and nothing of it is written, for a module that cannot be built because it requires a refused one
  --- whose declarations stand ([`Pipeline.Built.standing`]). Its own findings are then told in the run that refused the
  --- other. The module is retired, as a compile retires it, and its own standing recorded. `text` is read in place of the
  --- module's own where given: the repaired text of a source that does not parse ([`internal.build.derivation`]'s `Broken`).
  examine: function(m: Module, built: Built, judged?: boolean, hints?: ErrorRender.Hints, text?: string): string
end

--- Whether the stub of the module `module` of the file `file` is held to its source's type: a standard-library module that
--- the error-slot discipline covers.
local function judges_stub(file: string, module: string): boolean
  return AnalysisSchema.kind_of(file) == "module" and LibraryNames.has(module)
end

--- Why the stub `made` of a module does not stand for its source `source` (the module read by `built`), or "" where it does.
local function stub_verdict(made: Stub.Made, built: Driver.Build, source: Driver.Outcome, stubbed: Driver.Build): string
  if not made.pruned then
    return "its stub keeps every statement, so a project's checker would read and load all of it: a standard-library " ..
      "module must end by returning a name whose last top-level declaration spells its type"
  end
  local module = source.module
  local result = stubbed:result(module, true)
  if result == nil then
    return "its stub is not a module"
  end
  -- The stub may not add a refusal to the source's: a code it is refused for more often than the source is.
  local had: mut {string: integer} = {}
  for _, e in ipairs(source.errors) do
    had[e.code] = (had[e.code] or 0) + 1
  end
  local has: mut {string: integer} = {}
  for _, e in ipairs(result.errors) do
    local count = (has[e.code] or 0) + 1
    has[e.code] = count
    -- A body the stub leaves out is a function that returns nothing and uses no name, and code after the `error()` that
    -- stands for a body that never returns is unreachable: the stub is the declarations, and not the bodies.
    if count > (had[e.code] or 0) and e.code ~= "missing_return" and e.code ~= "unreachable" and e.code ~= "unread" and
        e.code:find("^unused_") == nil then
      return tostring(e.y) .. ":" .. tostring(e.x) .. ": " .. e.msg .. " (" .. e.code .. ")"
    end
  end
  local different = Stub.difference(built.program, stubbed.program, module)
  if different ~= nil then
    return "the stub a project's checker reads in its place types it differently from its source: " .. different
  end
  return ""
end

--- The module that a text checked alone is, a name that no file can have: a file of that name beside it is another module.
local LONE <const> = "lone text"

function Pipeline.project(texts: CheckerDeclarations.Texts): Pipeline.Options
  return {
    globals = TreeProgram.globals(texts.prelude, texts.stdlib),
    types = true, standard = nil, project = true,
  }
end

function Pipeline.alone(): Pipeline.Options?, string
  local carried, why = CheckerDeclarations.carried()
  if carried == nil then
    return nil, "this tool carries no declarations of the standard library (" .. why ..
      "): boot the tree it was built from again (bin/zig build boot)"
  end
  return Pipeline.project(carried), ""
end

function Pipeline.options(root: string, own: boolean): Pipeline.Options?, string
  if not own then
    return Pipeline.alone()
  end
  local prelude, prelude_why = Fs.read(root .. "/" .. CheckerDeclarations.prelude_file())
  if prelude == nil then
    return nil, tostring(prelude_why)
  end
  local stdlib, stdlib_why = Fs.read(root .. "/" .. CheckerDeclarations.stdlib_file())
  if stdlib == nil then
    return nil, tostring(stdlib_why)
  end
  return {
    globals = TreeProgram.globals(prelude, stdlib),
    types = true, standard = nil, project = nil,
  }, ""
end

--- Whether the binary holds the module `name` as a declaration.
local function declared(name: string): boolean
  local databases = Store.databases()
  local own = databases[#databases]
  if own == nil then
    return false
  end
  local rows, _ = own:rows("SELECT 1 FROM decls WHERE path = ?1", { { text = name } })
  return rows ~= nil and #rows > 0
end

--- Nil for a module the binary does not hold. One it holds without its source
--- (a pure test store, [`Store.withheld`]) is no absent module the checker may
--- call missing: it raises why.
local function withheld_or_absent(module: string): string?
  local withheld, trouble = Store.withheld(module)
  if withheld == nil then
    error(tostring(trouble), 0)
  end
  if withheld is string then
    -- A standard-library module is served from its stub, which a test keeps by naming the module.
    if LibraryNames.has(module) then
      error("the stub of '" .. module .. "' is withheld: the store carries the module without it; a test that type-checks " ..
          "a snippet requiring it names it with `local type _ = require(\"" .. module ..
          "\")` at its top level, or declares `Test.policy { store_text = true }`", 0)
    end
    error(withheld, 0)
  end
  return nil
end

function Pipeline.carried(): Driver.Provider
  return Driver.standard(function(module: string): string?
    local found = standard_text.of(module)
    if found == nil then
      return withheld_or_absent(module)
    end
    return found.text
  end, declared)
end

--- What the binary records of the library as [`Pipeline.kept`] last read it; `read` once it has been asked.
local record Recorded
  mut read: boolean
  mut library: positions.Library?
end

local recorded: Recorded = { read = false, library = nil }

function Pipeline.kept(name: string): positions.Kept?
  if not recorded.read then
    recorded.library = library_record.read()
    recorded.read = true
  end
  return positions.kept(name, recorded.library)
end

function Pipeline.carried_own(): Driver.Provider
  return Driver.standard(function(module: string): string?
    local found = standard_text.own(module)
    if found == nil then
      return withheld_or_absent(module)
    end
    return found.text
  end, declared)
end

function Pipeline.over(entries: {{string}}, kinds: {string: string}, options: Pipeline.Options, stubs?: {string: string}):
    Pipeline.Built
  local index = TreeProgram.index(entries, kinds)
  local standard = options.standard or Pipeline.carried()
  return {
    build = TreeProgram.build(index, options.globals, options.types, nil, standard,
      StandardMeant.wrap(TreeProgram.meant(index, options.project ~= true)), options.project), index = index,
    globals = options.globals, standard = standard, types = options.types, given = stubs or {}, stubs = nil, stubbed = nil, stored = {},
    project = options.project, standing = {},
  }
end

--- `refusal`, when given, has `refused` set where the tree is refused for what it holds (a declaration beside its source,
--- a module named for one the binary carries) and not for a trouble reading it.
function Pipeline.build(db: Sqlite.Handle, options: Pipeline.Options, refusal?: Pipeline.Refusal): Pipeline.Built?, string
  local staged, trouble = ParseDerive.entries(db, options.project ~= true, refusal)
  if staged == nil then
    return nil, trouble
  end
  local entries, kinds = staged.entries, staged.kinds
  if options.project == true then
    local reserved = TreeProgram.reserved(entries, TreeProgram.library_modules(options.globals))
    if reserved ~= "" then
      if refusal ~= nil then refusal.refused = true end
      return nil, reserved
    end
  end
  local built = Pipeline.over(entries, kinds, options)
  -- Cosmic's own build judges each standard-library module's stub against a build of every other one's stub: the
  -- stage keeps each by source already, so the first module compiled does not parse the whole library again.
  if options.project ~= true then
    local rows, _ = db:rows("SELECT s.source_hash, s.text, s.pruned FROM inputs i JOIN stubs s ON s.source_hash = i.source_hash " ..
        "WHERE " .. LibraryNames.where("i.path") .. " AND i.kind = 'module'")
    for _, row in ipairs(rows or {}) do
      built.stored[row:text(1)] = { text = row:text(2), pruned = row:integer(3) == 1 }
    end
  end
  return built, ""
end

--- The stub of each standard-library module of the tree that has a declaration-only one, as the source a build reads in place of
--- the module, under the module's own aliases: the ones `built` was given, or those it makes of what it read of each.
local function stubs_of(built: Pipeline.Built): {string: Driver.Source}
  local held = built.stubs
  if held ~= nil then
    return held
  end
  local texts: mut {string: string} = {}
  for module, text in pairs(built.given) do
    texts[module] = text
  end
  if next(built.given) == nil then
    for _, source in ipairs(built.index.sources) do
      if built.index.by_module[source.module] == source and judges_stub(source.filename, source.module) then
        -- Looked up by the hash of the text judged, so a stub is taken only for the very source it was made of.
        local kept = if next(built.stored) ~= nil then built.stored[Hash.hex_sha256(source.text)] else nil end
        if kept ~= nil then
          if kept.pruned then texts[source.module] = kept.text end
        else
          -- Read apart from the build, so that the tokens of the whole library are not held while a stub is made of each.
          local read = Driver.parse(source)
          if #read.syntax == 0 then
            local made = Stub.made(read.chunk)
            if made.pruned then
              texts[source.module] = made.text
            end
          end
        end
      end
    end
  end
  local out: mut {string: Driver.Source} = {}
  for module, text in pairs(texts) do
    local home = built.index.by_module[module]
    if home ~= nil then
      local source = Driver.source(module, home.filename, text, "tl")
      source.aliases = home.aliases
      out[module] = source
      for _, alias in ipairs(source.aliases) do
        out[alias] = source
      end
    end
  end
  built.stubs = out
  return out
end

--- [`stubs_of`], for a test: a stub `built.stored` holds stands in for the one made of the same source.
function Pipeline.stubs_of(built: Pipeline.Built): {string: Driver.Source}
  return stubs_of(built)
end

--- The stub of the standard-library module `m` is no stub a project's checker could read in its place: why, "" where it is
--- one that types the module as its source does. `result` is the module read from its source in `built`.
local function stub_trouble(m: Module, built: Pipeline.Built, result: Driver.Outcome): string
  -- The stub is made of what the checker read of the module; a test may give its own ([`Pipeline.over`]).
  local given = m.stub
  local made: Stub.Made = Stub.made(result.chunk)
  if given ~= nil and next(built.given) ~= nil then
    made = { text = given.text, pruned = given.pruned }
  end
  if not made.pruned then
    return m.file .. ": its stub keeps every statement, so a project's checker " ..
      "would read and load all of it: a standard-library module must end by returning a " ..
      "name whose last top-level declaration spells its type (`local record M ... end`, " ..
      "a local function, or `local m: M = ...`) (internal/build/syntax_stub.tl)"
  end
  local stubbed = built.stubbed or TreeProgram.build(built.index, built.globals, false, stubs_of(built), built.standard,
    TreeProgram.meant(built.index, built.project ~= true), built.project)
  built.stubbed = stubbed
  stubbed:lower({ m.path })
  local why = stub_verdict(made, built.build, result, stubbed)
  stubbed:retire(m.path)
  if why ~= "" then
    return m.file .. ": the stub a project's checker reads in its place (internal/build/syntax_stub.tl) cannot stand for its source: " .. why
  end
  return ""
end

--- Whether the declarations of the module `result` is of stand: it parsed, it returns what a declaration describes, and no
--- error of its scopes or its declarations lies outside the body of a function. `unheld` is what of its errors its markers
--- do not hold ([`Driver.unheld`]): an error a marker holds is one the module builds with, and leaves its declarations as
--- they stand when it builds.
local function declarations_stand(result: Driver.Outcome, unheld: Driver.Unheld): boolean
  if result.broken then
    return false
  end
  for _, e in ipairs(unheld.bodies) do
    if e.code == "export_not_declared" then
      return false
    end
  end
  if #unheld.scope_errors == 0 and #unheld.declared == 0 then
    return true
  end
  local tokens = result.chunk.tokens
  local from: mut {integer} = {}
  local to: mut {integer} = {}
  Node.walk(result.chunk, function(n: Ast.Node)
    local body: Ast.Block? = nil
    if (n.kind == "LocalFunction") then
      body = n.fn.body
    elseif (n.kind == "Function") then
      body = n.fn.body
    elseif (n.kind == "FunctionLit") then
      body = n.fn.body
    elseif (n.kind == "Method") then
      body = n.body
    end
    if body ~= nil then
      local start, close = Lexer.offset(tokens, body.first), Lexer.offset(tokens, body.close)
      from[#from + 1] = start
      to[#to + 1] = close
    end
  end)
  for _, list in ipairs({ unheld.scope_errors, unheld.declared }) do
    for _, e in ipairs(list) do
      local inside = false
      local at = e.tree_offset or e.offset
      for i, start in ipairs(from) do
        if at >= start and at < assert(to[i]) then
          inside = true
        end
      end
      if not inside then
        return false
      end
    end
  end
  return true
end

--- Whether a module that requires the module `result` is of can be checked against it ([`Pipeline.Built.standing`]): its
--- declarations stand, and no error its markers do not hold lies in a `return`.
--
-- TODO: tell an error that leaves the declarations in doubt from one that does not by what the checker compared (a value
-- against a declared result or parameter), once an error carries the declaration it was judged by ([`Driver.Problem`] has
-- the call of a refused argument alone): an error in a body that uses a parameter as another type than it declares, or a
-- field its record does not declare, is mended in the declaration as often, and is not seen here. The refusal of the module
-- checked says it holds of the declarations as written ([`internal.build.importer`]).
local function interface_stands(result: Driver.Outcome, unheld: Driver.Unheld): boolean
  if not declarations_stand(result, unheld) then
    return false
  end
  local bodies = Driver.doubtful(unheld.bodies)
  if #bodies == 0 then
    return true
  end
  local tokens = result.chunk.tokens
  local doubted = false
  Node.walk(result.chunk, function(n: Ast.Node)
    if (n.kind == "Return") and not doubted then
      local base = Node.base(n)
      local start = Lexer.offset(tokens, base.first)
      local finish = Lexer.offset(tokens, base.last) + #Lexer.text(tokens, base.last)
      for _, e in ipairs(bodies) do
        local at = e.tree_offset or e.offset
        if at >= start and at < finish then
          doubted = true
        end
      end
    end
  end)
  return not doubted
end

--- The refusals `found` of the build's own ([`internal.build.build_codes`]), whose places are those of the text `result`'s tree
--- was read from, as they are told of the file `file`.
local function filed(file: string, result: Driver.Outcome, found: {Driver.Problem}): {Driver.Told}
  local told: mut {Driver.Told} = {}
  for _, one in ipairs(found) do
    local problem = Driver.filed(result, one)
    told[#told + 1] = { text = ErrorRender.line(file, problem), file = file, problem = problem }
  end
  return told
end

--- What `result`, the outcome of the file `file`, is refused for where it says that it only computes and does more
--- ([`internal.build.computes`]). `text_of` gives the text of a module beside it in its tree, nil of any other, which the
--- running binary is asked for.
local function overreach(file: string, result: Driver.Outcome, text_of: function(name: string): string?): {Driver.Told}
  local text = result.source.text
  -- The build asks this of every module, and few say the line.
  if text:find("@compute", 1, true) == nil then return {} end
  local receivers: mut {integer: string} = {}
  local checked = result.checked
  if checked ~= nil then
    for id, decl in pairs(checked.receivers) do
      if decl.module ~= result.module then receivers[id] = decl.module end
    end
  end
  return filed(file, result, Computes.places(result.chunk, result.scoped, text, function(name: string): boolean
    return ComputesList.says(name, text_of(name) or standard_text.source(name))
  end, receivers))
end

--- The breaches of the error-slot discipline in a module `m` that is refused already, with `result` its outcome: what a
--- compile of it would say once the refusals are fixed, so that one run tells both. Only the breaches that rest on typed
--- code are told ([`SyntaxContracts.check`]'s `errors`), and none where the declarations of the module do not stand
--- (the types every rule reads) or the discipline does not hold it.
local function breaches_of_refused(m: Module, built: Pipeline.Built, result: Driver.Outcome): {Driver.Told}
  if not declarations_stand(result, Driver.unheld(result, built.project ~= true)) or not built.types or
      not Rules.applies(m.kind, m.generated) then
    return {}
  end
  local subject = Report.of(built.build.program, result)
  if subject == nil then
    return {}
  end
  return filed(m.file, result, SyntaxContracts.check(subject, nil, SyntaxContracts.declared_in(built.index), Driver.doubtful(result.errors),
    SyntaxContracts.is_private(built.index, m.file)).problems)
end

--- `line`, a line of text on a source [`internal.build.doctest`] made from a doc, with each place of that source as
--- [`in_the_doc`] tells it. A line that does not begin with the module's file is told as it is.
local function line_in_the_doc(m: Module, line: string): string
  local prefix = m.file .. ":"
  if line:sub(1, #prefix) ~= prefix then
    return line
  end
  local moved = line
  local row, column, rest = line:sub(#prefix + 1):match("^(%d+):(%d+)(.*)$")
  local at, x = math.tointeger(tonumber(row)), math.tointeger(tonumber(column))
  if at ~= nil and x ~= nil and rest ~= nil then
    local place = Doctest.place(m.source, at, x)
    if place ~= nil then
      moved = prefix .. tostring(place.line) .. ":" .. tostring(place.column) .. rest
    else
      moved = m.file .. ": the helpers internal/build/doctest/generate.tl adds to every guide, generated line " ..
        tostring(at) .. ":" .. tostring(x) .. rest
    end
  end
  moved = Driver.retold(moved, function(y: integer, named: integer): (integer, integer)
    local place = Doctest.place(m.source, y, named)
    if place == nil then return y, named end
    return place.line, place.column
  end)
  -- Any other text that is changed before it is read keeps its lines, so a line named with no column is mapped only here.
  local mapped = moved:gsub("(%(line )(%d+)%f[)]", function(before: string, digits: string): string?
    local y = math.tointeger(tonumber(digits))
    local doc = if y ~= nil then Doctest.relocate(m.source, y) else nil end
    return if doc ~= nil then before .. tostring(doc) else nil end
  end)
  return mapped
end

--- `told`, the refusal of a source [`internal.build.doctest`] made from a doc, as lines, each of which names a line of that
--- source, as the doc's own line and column, the places its words name as well, or, for a line of the helpers every doc's
--- source starts with, as those helpers: the source's lines are no line of the doc, and run past its end.
local function in_the_doc(m: Module, told: {Driver.Told}): {string}
  if m.generated ~= true or not Doctest.made(m.source) then
    return Driver.texts(told)
  end
  local out: mut {string} = {}
  for _, one in ipairs(told) do
    local count = one.count
    if count ~= nil then
      local doc = Doctest.relocate(m.source, count.line)
      out[#out + 1] = Ceilings.counted(count, if doc ~= nil then "on line " .. tostring(doc) else
        "on generated line " .. tostring(count.line) .. " of the helpers internal/build/doctest/generate.tl adds" end)
    else
      out[#out + 1] = line_in_the_doc(m, one.text)
    end
  end
  return out
end

--- What is wrong with the main of a program (`cmd/<name>/main.tl`), or "" where nothing is: the program is started by calling
--- what the module returns, so a module that runs its code at the top level and returns nothing is refused at the build, and
--- not by the binary at its first run ("the main module is not a function"). A value that is no function is the checker's
--- (`entry_signature`).
local function main_trouble(m: Module, result: Driver.Outcome): string
  if m.kind ~= "main" or m.path:match("^cmd%.[^.]+%.main$") == nil then
    return ""
  end
  for _, stat in ipairs(result.chunk.body.stats) do
    if stat.kind == "Return" then
      return ""
    end
  end
  return m.file .. ": a built program calls its main module, and this returns nothing: " ..
    "return the function `function(argv: {string}): integer`"
end

--- The most locals the main chunk of a module's Lua may hold ([`internal.build.main_locals`]) in cosmic's own tree. Lua
--- allows 200, and a file at the limit builds alone but fails once two changes that each add a top-level local are merged,
--- so the limit keeps well clear. The Lua counted is the one without the run-time checks (`facts`).
local MAIN_LOCALS_LIMIT <const> = 180

--- What [`generated_of`] refuses a module for.
local record Refused
  --- Whether the compiler refused it: its errors and what they keep the rest from. The report then starts with
  --- a line that says so.
  compiler: boolean
  told: {Driver.Told}
end

--- What a module that is not refused gives in the place of a refusal.
local UNREFUSED <const>: Refused = { compiler = false, told = {} }

--- A refusal of `m` that no problem of the checker is behind: `why`, a line or several.
local function plainly(m: Module, why: string): Refused
  local told: mut {Driver.Told} = {}
  for line in (why .. "\n"):gmatch("([^\n]*)\n") do
    told[#told + 1] = { text = line, file = m.file }
  end
  return { compiler = false, told = told }
end

--- `refused`, of `m`, as the build tells it.
local function report_of(m: Module, refused: Refused): string
  if refused.compiler then
    return m.file .. ": the compiler refused it\n" .. table.concat(in_the_doc(m, refused.told), "\n")
  end
  return table.concat(Driver.texts(refused.told), "\n")
end

--- [`Pipeline.generate`]'s work. With `kept` the build is one the caller keeps across modules ([`Pipeline.review`]): the
--- calls of [`Shape.record_of`] are resolved already, and the module is checked and not written as bytecode. With `examined`
--- ([`Pipeline.examine`]) the module is read as a compile reads it, and not written as bytecode either.
local function generated_of(m: Module, built: Pipeline.Built, facts?: boolean, judged?: boolean, hints?: ErrorRender.Hints,
                            kept?: boolean, examined?: boolean): Plans.Generated?, Refused
  local build = built.build
  local named = m.path
  local unwritten = kept == true or examined == true
  if kept ~= true then
    if build:retired(named) then
      return nil, plainly(m, m.file .. ": this build has written the module already: a build writes each module once")
    end
    local rest = built.rest
    if rest ~= nil then TreeProgram.lower_required(build, named, rest) end
    -- The calls of [`Shape.record_of`] are resolved in the text the checker reads, and the module is read again with them.
    local spliced, spec_trouble = TreeProgram.splice(build, named, m.file)
    if spliced == nil then
      return nil, { compiler = false, told = { spec_trouble } }
    end
  end
  build:lower({ named })
  local result = build:result(named, true)
  if result == nil then
    return nil, plainly(m, m.file .. ": the checker's build has no module " .. m.path)
  end
  local told: mut {Driver.Told} = {}
  local stale: mut {Ceilings.Spot} = {}
  -- What a broken text is held for is its syntax errors: a pin counts the errors of a translation that does not parse, and
  -- there is no syntax tree to write Lua from.
  for _, line in ipairs(build:held(result, built.project ~= true, nil, stale)) do
    told[#told + 1] = line
  end
  if not result.broken then
    if built.project == true then
      -- No `kept` is given: the check of positions has refused a tree's module that requires a kept one before this.
      for _, line in ipairs(filed(m.file, result, ProjectRefusals.places(result.chunk, result.scoped))) do
        told[#told + 1] = line
      end
    end
    for _, line in ipairs(overreach(m.file, result, function(name: string): string?
      local written = built.text_of
      if written ~= nil then return written(name) end
      local source = built.index.by_module[name]
      if source == nil then return nil end
      -- A declaration says nothing of the C it declares.
      return if source.dialect == "decl" then "" else source.text end
    end)) do
      told[#told + 1] = line
    end
  end
  if #told > 0 then
    if hints ~= nil then
      -- A line of the checker's own carries what the docs show for it, as [`ErrorRender.lines`] writes it.
      local pointed: mut {Driver.Told} = {}
      for _, line in ipairs(told) do
        local problem = line.problem
        local pointers = if problem ~= nil then ErrorRender.pointers(result, problem, hints) else "" end
        table.insert(pointed, if pointers == "" then line else
          { text = line.text .. pointers, file = line.file, problem = problem } end)
      end
      told = pointed
    end
    for _, line in ipairs(breaches_of_refused(m, built, result)) do
      told[#told + 1] = line
    end
    return nil, { compiler = true, told = told }
  end
  -- The module that holds the hook the wraps and the parameter checks call is written without them: a checked call in the
  -- hook would call the hook.
  if not unwritten then
    -- Only a build writes the program; a check or a test of a tree reads a main as any module.
    local main_wrong = main_trouble(m, result)
    if main_wrong ~= "" then
      return nil, plainly(m, main_wrong)
    end
  end
  local emitted = CompileGrammar.emit(build, result, facts == true and m.path ~= "internal.build.test_worker", true, true)
  local code = emitted.code
  if code == nil then
    return nil, plainly(m, m.file .. ": the generator wrote no Lua: " .. emitted.trouble)
  end
  local refused = false
  if built.project ~= true and facts ~= true then
    local held = MainLocals.over(code, MAIN_LOCALS_LIMIT)
    if held ~= nil then
      if judged ~= false then
        return nil, plainly(m, m.file .. ": the main chunk of its Lua holds " .. String.counted(held, "local") .. ", over " ..
            tostring(MAIN_LOCALS_LIMIT) .. " (Lua allows 200, and changes that each add one merge into a file that fails to " ..
            "build): group related helpers into a table with `function Group.name(...)`, or move them to a module of their own")
      end
      refused = true
    end
  end
  local references: mut {Receivers.Reference} = {}
  -- What a compile is held to besides the checker, over the type report of the module.
  local subject = Report.of(build.program, result)
  if subject == nil or not built.types then
    return nil, plainly(m, m.file .. ": the checker kept no type report of it, which the discipline and the record-field uses read")
  end
  if m.kind == "module" and LibraryNames.has(m.path) then
    local trouble = stub_trouble(m, built, result)
    if trouble ~= "" and judged ~= false then
      return nil, plainly(m, trouble)
    end
    refused = refused or trouble ~= ""
  end
  if Rules.applies(m.kind, m.generated) then
    local read = SyntaxContracts.check(subject, nil, SyntaxContracts.declared_in(built.index), nil,
      SyntaxContracts.is_private(built.index, m.file))
    local problems: mut {Driver.Told} = {}
    for _, line in ipairs(read.unplaced) do
      problems[#problems + 1] = { text = line, file = m.file }
    end
    for _, line in ipairs(filed(m.file, result, read.problems)) do
      problems[#problems + 1] = line
    end
    local calls = filed(m.file, result, read.untyped)
    if built.project ~= true then
      -- Held by markers at the lines of the calls, in the text of the module itself.
      local findings: mut {Ceilings.Finding} = {}
      for _, call in ipairs(calls) do
        local p = assert(call.problem, "a refusal of the build has its problem")
        findings[#findings + 1] = { code = p.code, y = p.y, x = p.x, msg = p.msg, fix = p.fix }
      end
      local text = result.source.text
      if result.source.pinned ~= "" then
        text = ""
      end
      local judged_calls = Ceilings.marked("untyped", m.file, text, findings, { Ceilings.untyped_code }, "calls")
      for _, line in ipairs(judged_calls.lines) do
        local at = line.error
        problems[#problems + 1] = { text = line.text, file = m.file, count = line.count,
          problem = if at ~= nil then assert(calls[at]).problem else nil end }
      end
      for _, spot in ipairs(judged_calls.stale) do
        stale[#stale + 1] = spot
      end
    else
      for _, call in ipairs(calls) do
        problems[#problems + 1] = call
      end
    end
    if #problems > 0 and judged ~= false then
      return nil, { compiler = false, told = problems }
    end
    refused = refused or #problems > 0
  end
  if not unwritten then
    for _, use in ipairs(Receivers.references(subject)) do
      references[#references + 1] = { module = use.module, member = use.member, line = use.line }
    end
  end
  -- What the readers took is read: the types of the module are of no use to the next, and a tree of them is the memory of a run.
  result.types = {}
  result.callees = {}
  if unwritten then
    return { lua = code, bytecode = "", references = references, stale = stale, refused = refused,
      fact_wraps = emitted.fact_wraps or 0, parameter_checks = emitted.parameter_checks or 0 }, UNREFUSED
  end
  if m.kind == "test" then
    code = LuaTail.with_test_tail(code, m.tests)
  end
  local bytecode, dump_trouble = LuaTail.bytecode_of(code, m.path, m.file)
  if bytecode == nil then
    return nil, plainly(m, dump_trouble)
  end
  return { lua = code, bytecode = bytecode, references = references, stale = stale, refused = refused,
    fact_wraps = emitted.fact_wraps or 0, parameter_checks = emitted.parameter_checks or 0 }, UNREFUSED
end

--- How many modules [`Pipeline.generate`] has written: the first switches the collector.
local record Written
  mut modules: integer
end

local written: Written = { modules = 0 }

--- Records whether the declarations of `m` stand ([`Pipeline.Built.standing`]), while the build still holds its result.
local function note_standing(m: Module, built: Pipeline.Built)
  local result: Driver.Outcome? = nil
  if not built.build:retired(m.path) then
    result = built.build:result(m.path, true)
  end
  built.standing[m.path] = result ~= nil and interface_stands(result, Driver.unheld(result, built.project ~= true))
end

function Pipeline.generate(m: Module, built: Pipeline.Built, facts?: boolean, judged?: boolean,
                           hints?: function(): {Sqlite.Handle}, {boolean}): Plans.Generated?, string
  -- Between two modules there is the garbage of one and the live data of the build. The generational collector frees the
  -- garbage of a module as it is made, where the default waits until the heap has doubled, and the memory it frees is not given
  -- back: the resident set of the run stays near the live data and not near the garbage. The caller writes modules until it is
  -- done, with no call after the last, so the collector stays in this mode for the rest of the process.
  if written.modules == 0 then
    collectgarbage("generational")
  end
  local made, refused = generated_of(m, built, facts, judged, hints)
  if made == nil then
    note_standing(m, built)
  end
  built.build:retire(m.path)
  written.modules = written.modules + 1
  if made == nil then
    return nil, report_of(m, refused)
  end
  return made, ""
end

--- Retires `m` in `built` where its compile was made elsewhere, in a copy of this process
--- ([`internal.build.compile_fanout`]): whatever the build read of it for a module that requires it is forgotten, as it is of a
--- module written here.
function Pipeline.took(m: Module, built: Pipeline.Built)
  built.build:retire(m.path)
end

--- Retires every module `built` holds but those its `rest` names: what a copy of the process that compiles some of the
--- tree's modules calls after each, having lowered modules it will never write. The caller sets `rest` before the first
--- compile: without it that compile holds all its module requires at once.
function Pipeline.forget(built: Pipeline.Built)
  local rest = assert(built.rest, "the modules yet to write are set before a compile")
  built.build:retire_all(function(held: Driver.Outcome): boolean
    return rest[held.module] == true
  end)
  -- The types of a module retired here are held weakly ([`Types.Store.types`]) until a full collection.
  TreeProgram.collect_grown()
end

function Pipeline.review(m: Module, built: Pipeline.Built, hints?: ErrorRender.Hints,
                         stale?: mut {Ceilings.Spot}): {Driver.Told}
  -- The collector is generational for the life of a session, as it is for a compile: see [`Pipeline.generate`].
  collectgarbage("generational")
  local made, refused = generated_of(m, built, false, true, hints, true)
  if made ~= nil and stale ~= nil then
    for _, spot in ipairs(made.stale) do
      stale[#stale + 1] = spot
    end
  end
  return refused.told
end

function Pipeline.examine(m: Module, built: Pipeline.Built, judged?: boolean, hints?: ErrorRender.Hints, text?: string): string
  if text ~= nil and built.build:replace(m.path, text) == nil then
    return m.file .. ": the checker's build has no module " .. m.path
  end
  local made, refused = generated_of(m, built, false, judged, hints, false, true)
  note_standing(m, built)
  built.build:retire(m.path)
  if made == nil then
    return report_of(m, refused)
  end
  return ""
end

function Pipeline.requires(file: string, text: string): {string}?, string
  local index = Driver.index({ { file, text, LONE } }, function(_: string): boolean
    return false
  end)
  local source = index.sources[1]
  if source == nil then
    return nil, file .. ": the checker read no source of it"
  end
  local read = Driver.parse(source)
  local first = read.syntax[1]
  if first ~= nil then
    return nil, ErrorRender.line(file, first)
  end
  local out: mut {string} = {}
  for _, required in ipairs(read.chunk.requires) do
    out[#out + 1] = required.module
  end
  return out, ""
end

--- The modules of `nearby` that `text`, the file `file`, requires, directly or through another of them, sorted.
local function reached(nearby: {string: Pipeline.Nearby}, file: string, text: string): {string}
  local seen: mut {string: boolean} = {}
  local names: mut {string} = {}
  local pending: mut {{string}} = { { file, text } }
  while #pending > 0 do
    local item = assert(table.remove(pending))
    local required, _ = Pipeline.requires(assert(item[1]), assert(item[2]))
    for _, name in ipairs(required or {}) do
      local near = nearby[name]
      if near ~= nil and seen[name] == nil then
        seen[name] = true
        names[#names + 1] = name
        pending[#pending + 1] = { near.file, near.text }
      end
    end
  end
  table.sort(names)
  return names
end

function Pipeline.edits(result: Driver.Outcome): {Rewrite.Edit}
  -- The codes of the bodies' findings each line's markers hold ([`internal.build.markers`]).
  local held: mut {integer: mut {string: boolean}} = {}
  for _, mark in ipairs(Markers.read(result.source.text, result.source.filename).marks) do
    for _, segment in ipairs(mark.segments) do
      if segment.stage == "checked" then
        local codes = held[mark.line] or {}
        held[mark.line] = codes
        for _, code in ipairs(segment.codes) do
          codes[code] = true
        end
      end
    end
  end
  local out: mut {Rewrite.Edit} = {}
  for _, p in ipairs(result.scope_errors) do
    local r = p.rewrite
    if r ~= nil then out[#out + 1] = Rewrite.edit(p.code, p.y, p.x, p.offset, p.length, r) end
  end
  -- Errors of one cause have one rewrite, which is one edit.
  local caused: mut {string: boolean} = {}
  for _, p in ipairs(result.bodies) do
    local r, cause = p.rewrite, p.cause
    local codes = held[p.y]
    if r ~= nil and not (codes ~= nil and codes[p.code] == true) and not (cause ~= nil and caused[p.code .. ":" .. cause] == true) then
      out[#out + 1] = Rewrite.edit(p.code, p.y, p.x, p.offset, p.length, r)
      if cause ~= nil then caused[p.code .. ":" .. cause] = true end
    end
  end
  return out
end

--- `words` with each place on line `y` that they name (`declared at 1:80`) moved back by `width` bytes, which a text had put
--- before that line's own.
local function words_back(words: string, y: integer, width: integer): string
  local row = tostring(y)
  return (words:gsub("declared at " .. row .. ":(%d+)", function(c: string): string
    local n = math.tointeger(tonumber(c)) or 0
    return "declared at " .. row .. ":" .. tostring(if n > width then n - width else n end)
  end))
end

--- `line` with a place on line `y` of `file` moved back by `width` bytes ([`words_back`]).
local function line_back(line: string, file: string, y: integer, width: integer): string
  local row = tostring(y)
  local column, rest = line:match("^" .. file:gsub("%p", "%%%0") .. ":" .. row .. ":(%d+):(.*)$")
  local at = math.tointeger(tonumber(column))
  if at ~= nil and rest ~= nil and at > width then
    line = file .. ":" .. row .. ":" .. tostring(at - width) .. ":" .. rest
  end
  return words_back(line, y, width)
end

--- `p`, a problem of a text with `width` bytes put in after its first `lead`, which end the line before `y`, as the problem
--- of the text without them: nil where it is about what was put in. Its rewrite is left to the edits
--- ([`Pipeline.moved_back`]), the other place it names to its words, and it has no place in the tree, which is of the longer
--- text.
local function problem_back(p: Driver.Problem, y: integer, lead: integer, width: integer): Driver.Problem?
  if p.offset > lead and p.offset <= lead + width then
    return nil
  end
  return { stage = p.stage, code = p.code, msg = words_back(p.msg, y, width), fix = words_back(p.fix, y, width),
    y = p.y, x = if p.y == y then p.x - width else p.x end, offset = if p.offset > lead then p.offset - width else p.offset end,
    length = p.length, removed = p.removed, argument = p.argument, module = p.module, named = p.named }
end

function Pipeline.refused(told: {Driver.Told}, edits?: {Rewrite.Edit}, implicit?: {{string}}): Pipeline.Alone
  return { code = nil, lines = Driver.texts(told), told = told, edits = edits, implicit = implicit }
end

function Pipeline.moved_back(made: Pipeline.Alone, file: string, y: integer, lead: integer, width: integer): Pipeline.Alone
  local edits: mut {Rewrite.Edit} = {}
  for _, e in ipairs(made.edits or {}) do
    if e.offset <= lead then
      edits[#edits + 1] = e
    elseif e.offset > lead + width then
      edits[#edits + 1] = { code = e.code, y = e.y, x = if e.y == y then e.x - width else e.x end, offset = e.offset - width,
        length = e.length, before = e.before, after = e.after, text = e.text }
    end
  end
  local told: mut {Driver.Told} = {}
  for _, line in ipairs(made.told) do
    local problem = line.problem
    if problem ~= nil and line.file == file then
      problem = problem_back(problem, y, lead, width)
    end
    told[#told + 1] = { text = line_back(line.text, file, y, width), file = line.file, problem = problem, count = line.count }
  end
  return Pipeline.refused(told, edits)
end

local record Implying
  mut now: boolean
end
local implying: Implying = { now = false }

function Pipeline.implied(made: Pipeline.Alone, file: string, text: string, again: function(text: string): Pipeline.Alone):
    Pipeline.Alone
  local implicit = made.implicit
  -- The check again binds each name: it is never asked for a second time.
  if implicit == nil or made.code ~= nil or implying.now then
    return made
  end
  -- Nothing may stand before a first line that begins with `#` (`#!`): the requires go at the start of the line after it.
  local lead, body = "", text
  if text:sub(1, 1) == "#" then
    local first = text:match("^[^\n]*\n")
    if first == nil then return made end
    lead, body = first, text:sub(#first + 1)
  end
  local y = if lead == "" then 1 else 2 end
  local names: mut {{string}} = {}
  for _, pair in ipairs(implicit) do
    names[#names + 1] = pair
  end
  local second = made
  local prefix = ""
  -- A name whose module is none (its require is refused within what was added) is left out, and the rest tried again.
  while #names > 0 do
    local bound: mut {string} = {}
    for _, pair in ipairs(names) do
      bound[#bound + 1] = "local " .. assert(pair[1]) .. " = require(\"" .. assert(pair[2]) .. "\") "
    end
    -- A text that begins with `(`, past a comment even, would be read as a call of the last require: `do end` ends them.
    bound[#bound + 1] = "do end "
    prefix = table.concat(bound)
    implying.now = true
    second = again(lead .. prefix .. body)
    implying.now = false
    if second.code ~= nil then return second end
    local failed: mut {integer: boolean} = {}
    for _, line in ipairs(second.told) do
      local problem = line.problem
      if problem ~= nil and line.file == file and problem.y == y and problem.x <= #prefix then
        local column = problem.x
        local before = 0
        for k, piece in ipairs(bound) do
          if column <= before + #piece then
            failed[k] = true
            break
          end
          before = before + #piece
        end
      end
    end
    if next(failed) == nil then break end
    local kept: mut {{string}} = {}
    for k, pair in ipairs(names) do
      if failed[k] ~= true then kept[#kept + 1] = pair end
    end
    if #kept == #names then return made end
    names = kept
    if #names == 0 then return made end
  end
  if #names == 0 then return made end
  return Pipeline.moved_back(second, file, y, #lead, #prefix)
end

--- The breaches of the error-slot discipline in `result`, what `build` made of the file `file`: none where the
--- discipline does not hold such a file.
local function breaches_alone(build: Driver.Build, result: Driver.Outcome, file: string): {Driver.Told}
  local subject = Report.of(build.program, result)
  if subject == nil or not SyntaxContracts.applies(file) then return {} end
  -- As in a run of the tree, a type error leaves which exemptions the module needs unknown.
  local doubtful = Driver.doubtful(result.errors)
  local read = SyntaxContracts.check(subject, nil, nil, if #doubtful > 0 then doubtful else nil end)
  local told: mut {Driver.Told} = {}
  for _, line in ipairs(read.unplaced) do
    told[#told + 1] = { text = line, file = file }
  end
  for _, line in ipairs(filed(file, result, read.problems)) do
    told[#told + 1] = line
  end
  return told
end

--- What a build holding `module`, the file `file`, lowered made of it ([`Pipeline.Alone`]), its calls resolved
--- ([`TreeProgram.splice`]).
local function alone_of(build: Driver.Build, module: string, file: string, options: Pipeline.Options,
                        declared_return?: boolean): Pipeline.Alone
  local result = build:result(module, true)
  if result == nil then
    return Pipeline.refused({ { file = file, text = file .. ": the checker's build has no module " .. module } })
  end
  local told: mut {Driver.Told} = {}
  -- What a chunk of `cosmic -e` returns is its exit code, which nothing requires and so no declaration needs to
  -- describe: the one error it is allowed, at every `return`, whatever it returns. A file is held as its tree holds it.
  local allowed: mut {string} = if declared_return == true then {}
    elseif options.throwaway == true then { "export_not_declared", "and_ternary", "mixed_operators" }
    else { "export_not_declared" } end
  -- What a check of its own tree tells of a module the text reached, and the text is no worse for.
  local near_allowed: mut {string} = { "export_not_declared" }
  for _, code in ipairs(Codes.spelling) do
    near_allowed[#near_allowed + 1] = tostring(code)
    -- Lax, an unused name is let pass; an unread value, the sign of a wrong name, is still told.
    if options.lax == true and tostring(code):find("^unused_") ~= nil then
      allowed[#allowed + 1] = tostring(code)
    end
  end
  if options.goes_on == true then allowed[#allowed + 1] = "unread" end
  local redeclared: {string} = if options.goes_on == true then { "shadows" } else {} end
  for _, line in ipairs(build:held(result, false, { checked = allowed, scoped = redeclared })) do
    told[#told + 1] = line
  end
  if not result.broken then
    if options.project == true then
      for _, line in ipairs(filed(file, result, ProjectRefusals.places(result.chunk, result.scoped, Pipeline.kept))) do
        told[#told + 1] = line
      end
    end
  end
  local function beside(name: string): string?
    local near = options.nearby
    if near == nil or near[name] == nil then return nil end
    return near[name]!.text
  end
  if not result.broken then
    if options.contracts == true then
      for _, line in ipairs(breaches_alone(build, result, file)) do
        told[#told + 1] = line
      end
    end
    for _, line in ipairs(overreach(file, result, beside)) do
      told[#told + 1] = line
    end
  end
  -- A module of the tree the text reached is checked as the text is, and its errors told under its own file.
  local near_code: mut {string: string} = {}
  local near_names = reached(options.nearby or {}, file, result.text)
  for _, name in ipairs(near_names) do
    local near = build:result(name, true)
    if near ~= nil then
      local before = #told
      local near_file = near.source.filename
      for _, line in ipairs(build:held(near, false, { checked = near_allowed })) do
        told[#told + 1] = line
      end
      if not near.broken then
        -- What a run of the tree holds the module to besides: the error-slot discipline, and a project's refusals.
        for _, line in ipairs(breaches_alone(build, near, near_file)) do
          told[#told + 1] = line
        end
        for _, line in ipairs(overreach(near_file, near, beside)) do
          told[#told + 1] = line
        end
        if options.project == true then
          for _, line in ipairs(filed(near_file, near, ProjectRefusals.places(near.chunk, near.scoped, Pipeline.kept))) do
            told[#told + 1] = line
          end
        end
      end
      if #told == before then
        local made = CompileGrammar.emit(build, near, false, true)
        local lua = made.code
        if lua == nil then
          told[#told + 1] = { file = near_file, text = near_file .. ": the generator wrote no Lua: " .. made.trouble }
        else
          near_code[name] = lua
        end
      end
    end
  end
  if #told > 0 then
    local implicit: mut {{string}} = {}
    local seen: mut {string: boolean} = {}
    for _, p in ipairs(result.scope_errors) do
      local home = p.module
      local name = p.named
      if home ~= nil and name ~= nil and seen[name] == nil then
        seen[name] = true
        implicit[#implicit + 1] = { name, home }
      end
    end
    return Pipeline.refused(told, Pipeline.edits(result), if #implicit > 0 then implicit else nil end)
  end
  -- A file alone keeps an import it reads as a type only: nothing serves the module it names.
  local emitted = CompileGrammar.emit(build, result, false, true)
  if emitted.code == nil then
    return Pipeline.refused({ { file = file, text = file .. ": the generator wrote no Lua: " .. emitted.trouble } })
  end
  return { code = emitted.code, lines = {}, told = {}, nearby = if #near_names > 0 then near_code else nil end }
end

--- `made` of `text` as the file `file`, with what `again` makes of the text once its syntax errors are repaired
--- ([`SourceParse.repaired`]) told under them, as the tree's compile tells it.
local function past_syntax(made: Pipeline.Alone, file: string, text: string,
                           again: function(text: string): Pipeline.Alone): Pipeline.Alone
  local first = made.told[1]
  local problem = if first ~= nil then first.problem else nil end
  if problem == nil or problem.stage ~= "syntax" then return made end
  local heading = SourceParse.repaired_heading(file)
  for _, line in ipairs(made.told) do
    -- A check made of another tells it already.
    if line.text == heading then return made end
  end
  local source = SourceParse.source(LONE, file, text, if file:match("%.d%.tl$") ~= nil then "decl" else "tl" end)
  local repaired = SourceParse.repaired(source, SourceParse.parse(source))
  if repaired == nil then return made end
  local more = again(repaired)
  if #more.told == 0 then return made end
  local told: mut {Driver.Told} = {}
  for _, line in ipairs(made.told) do
    told[#told + 1] = line
  end
  told[#told + 1] = { file = file, text = heading }
  for _, line in ipairs(more.told) do
    told[#told + 1] = line
  end
  -- The edits are of the repaired text, which no caller holds: only their number says anything of this one.
  return { code = nil, lines = Driver.texts(told), told = told, implicit = more.implicit, later = #(more.edits or {}) }
end

--- Resolves the calls the build completes ([`TreeProgram.splice`]) in each module of `nearby` that `module` of `build`
--- requires, directly or through another, those a module requires before it. The first refusal, or nil. Modules that
--- require one another in a circle are refused, as a tree's are: one of them would run before the other has a value.
local function splice_nearby(build: Driver.Build, module: string, nearby: {string: Pipeline.Nearby}): Driver.Told?
  local state: mut {string: string} = {}
  local function visit(name: string): Driver.Told?
    local read = build:parsed(name)
    if read == nil or state[name] == "done" then return nil end
    if state[name] == "open" then
      local file = read.source.filename
      return { file = file, text = file .. ": a cycle of imports reaches it: move what both files need to a third" }
    end
    state[name] = "open"
    for _, required in ipairs(read.chunk.requires) do
      -- The build asks its provider for the module, which fills `nearby`.
      local inner = visit(required.module)
      if inner ~= nil then return inner end
    end
    state[name] = "done"
    local near = nearby[name]
    if near == nil then return nil end
    local spliced, refusal = TreeProgram.splice(build, name, near.file)
    return if spliced == nil then refusal else nil end
  end
  return visit(module)
end

function Pipeline.checked_alone_each(items: {{string}}, options: Pipeline.Options, tests?: boolean,
                                     declared_return?: boolean, entry_point?: boolean): {Pipeline.Alone}
  -- Each a module of its own. A text that names [`LONE`] could require another item's module, which alone it could not,
  -- so it is checked in a build of its own.
  local entries: mut {{string}} = {}
  local kinds: mut {string: string} = {}
  local kind = if tests == true then "test" elseif entry_point == true then "entry" else "main" end
  local apart: mut {integer: Pipeline.Alone} = {}
  for i, item in ipairs(items) do
    local file, text = assert(item[1]), assert(item[2])
    if #items > 1 and text:find(LONE, 1, true) ~= nil then
      apart[i] = assert(Pipeline.checked_alone_each({ { file, text } }, options, tests, declared_return, entry_point)[1])
    else
      local name = if #entries == 0 then LONE else LONE .. tostring(#entries + 1) end
      entries[#entries + 1] = { file, text, name }
      kinds[file] = kind
    end
  end
  if #entries == 0 then
    local all: mut {Pipeline.Alone} = {}
    for i = 1, #items do
      all[#all + 1] = assert(apart[i])
    end
    return all
  end
  local built = Pipeline.over(entries, kinds, options)
  local build = built.build
  local refused: mut {integer: Pipeline.Alone} = {}
  local lowered: mut {string} = {}
  for i, entry in ipairs(entries) do
    -- The calls of [`Shape.record_of`] are resolved in the text the checker reads, as the tree's compile does.
    local near = options.nearby
    local near_trouble = if near ~= nil then splice_nearby(build, assert(entry[3]), near) else nil end
    local spliced, spec_trouble = TreeProgram.splice(build, assert(entry[3]), assert(entry[1]))
    if near_trouble ~= nil then
      refused[i] = Pipeline.refused({ near_trouble })
    elseif spliced == nil then
      refused[i] = Pipeline.refused({ spec_trouble })
    else
      lowered[#lowered + 1] = assert(entry[3])
    end
  end
  build:lower(lowered)
  local out: mut {Pipeline.Alone} = {}
  local at = 1
  for i = 1, #items do
    local made = apart[i]
    if made == nil then
      local entry = assert(entries[at])
      local file, text = assert(entry[1]), assert(entry[2])
      made = refused[at] or alone_of(build, assert(entry[3]), file, options, declared_return)
      if options.lax == true then
        made = Pipeline.implied(made, file, text, function(again: string): Pipeline.Alone
          return Pipeline.checked_alone(file, again, options, tests, declared_return, entry_point)
        end)
      end
      made = past_syntax(made, file, text, function(again: string): Pipeline.Alone
        return Pipeline.checked_alone(file, again, options, tests, declared_return, entry_point)
      end)
      at = at + 1
    end
    out[#out + 1] = made
  end
  return out
end

function Pipeline.checked_alone(file: string, text: string, options: Pipeline.Options, tests?: boolean,
                                declared_return?: boolean, entry?: boolean): Pipeline.Alone
  return assert(Pipeline.checked_alone_each({ { file, text } }, options, tests, declared_return, entry)[1])
end

function Pipeline.kept_alone(file: string, options: Pipeline.Options, tests?: boolean, declared_return?: boolean,
                             entry?: boolean): Pipeline.Kept
  local kind = if tests == true then "test" elseif entry == true then "entry" else "main" end
  local built: Pipeline.Built? = nil
  local function check(text: string): Pipeline.Alone
    if RecordSplices.mentions(text) then
      return Pipeline.checked_alone(file, text, options, tests, declared_return, entry)
    end
    local b = built
    if b == nil then
      b = Pipeline.over({ { file, text, LONE } }, { [file] = kind }, options)
      built = b
    elseif b.build:replace(LONE, text) == nil then
      return Pipeline.refused({ { file = file, text = file .. ": the kept build has no module " .. LONE } })
    end
    local build = b.build
    local near = options.nearby
    local near_trouble = if near ~= nil then splice_nearby(build, LONE, near) else nil end
    if near_trouble ~= nil then
      return Pipeline.refused({ near_trouble })
    end
    local spliced, spec_trouble = TreeProgram.splice(build, LONE, file)
    if spliced == nil then
      return Pipeline.refused({ spec_trouble })
    end
    build:lower({ LONE })
    return alone_of(build, LONE, file, options, declared_return)
  end
  return {
    lowerings = function(_self: Pipeline.Kept): integer
      local b = built
      return if b == nil then 0 else b.build.timing.lowerings end
    end,
    check = function(_self: Pipeline.Kept, text: string, plain?: boolean): Pipeline.Alone
      if plain == true then return past_syntax(check(text), file, text, check) end
      if options.lax ~= true then return past_syntax(check(text), file, text, check) end
      -- A text with calls to splice is checked alone, which binds what it implies already.
      -- TODO: a text with calls to splice is checked in a new build each time. The kept build could take it, here and in
      -- `check`: [`TreeProgram.splice`] leaves no second build behind.
      if RecordSplices.mentions(text) then return check(text) end
      return past_syntax(Pipeline.implied(check(text), file, text, check), file, text, function(again: string): Pipeline.Alone
        return Pipeline.implied(check(again), file, again, check)
      end)
    end,
  }
end

function Pipeline.lone(file: string, text: string, options: Pipeline.Options, tests?: boolean,
                       declared_return?: boolean): string?, string
  -- A file is run, and so is an entry point; a chunk is not called.
  local made = Pipeline.checked_alone(file, text, options, tests, declared_return, declared_return)
  if made.code == nil then
    return nil, table.concat(made.lines, "\n")
  end
  return made.code, ""
end

-- A parse and a compile switch the collector to its generational mode, and the switch collects the whole heap
-- ([`Pipeline.generate`], [`internal.build.parse_derive`]'s `derive`): done once ahead of the fork, it is no switch in a copy
-- (unless the copy's collector fell back to major collections), which would otherwise collect what the worker loaded
-- at each. Done after the parse, so the parse is old at the fork: a copy's minor collections leave it, and its pages,
-- alone.
Warm.add(function()
  local carried, _ = CheckerDeclarations.carried()
  if carried ~= nil then
    local globals = TreeProgram.globals(carried.prelude, carried.stdlib)
    local _ = TreeProgram.library_modules(globals)
    -- A build of no module lowers the globals once, as every build in a copy would ([`internal.build.driver`]'s bases).
    local index: Driver.Index = { sources = {}, by_module = {} }
    local _ = TreeProgram.build(index, globals, false, nil, Pipeline.carried()):provides("")
  end
  collectgarbage("generational")
end)

return Pipeline
