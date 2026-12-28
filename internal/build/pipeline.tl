--- The build's compile with the checker ([`internal.build.grammar_mode`]): a module of the staged tree is read, checked against
--- its markers and written as Lua and bytecode by [`lang.driver`] and [`lang.codegen`]. [`Pipeline.generate`] gives what
--- [`internal.build.importer`] asks of a compile. The rows of a parse are [`internal.build.parse_derive`]'s.
---
--- THE PROGRAM is every module of the staged tree (the `inputs` of the working database), in cosmic's grammar, set up as the
--- pins are measured ([`lang.tree_program`]); the `cosmic.*` modules the tree does
--- not hold (a project's `require` of the standard library) are the binary's own, each its stub or its source, and the
--- bindings of C are typed from the declarations the build writes of the headers ([`cosmic.sys`], the raw process and socket
--- tables), the tree's or the binary's. The globals of every module are the declarations of the Lua standard library: in
--- cosmic's tree the files [`lang/prelude.d.tl`] and [`lang/stdlib.d.tl`], in a project the ones the tool carries
--- ([`lang.checker_declarations`]).
---
--- A project written in a form only the fork read is refused with the checker's words and fix
--- ([`internal.build.error_catalog`], [`lang.error_render`]).
---
--- A MODULE IS REFUSED for an error with no marker on its line ([`lang.ceilings`]), for a text that does
--- not parse and for a construct the generator does not write. The
--- other refusals are listed in internal.build.pipeline.residue.
---
--- A MODULE IS KEYED by its text, markers and all, and the whole compile by the code that compiles ([`code_identity.coded`]), so that
--- an edit to a module or to the checker judges a module another run compiled again. The standard library the module was
--- checked against is in that identity too, by the runtime basis.
local Alone = require("lang.alone")
local AnalysisSchema = require("lang.analysis_schema")
local Ceilings = require("lang.ceilings")
local CheckerDeclarations = require("lang.checker_declarations")
local CompileGrammar = require("lang.compile_grammar")
local Ast = require("lang.ast")
local Rules = require("lang.contract_rules")
local Doctest = require("internal.build.doctest")
local Driver = require("lang.driver")
local ParseDerive = require("internal.build.parse_derive")
local ErrorRender = require("lang.error_render")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Lexer = require("lang.lexer")
local LuaTail = require("internal.build.lua_tail")
local MainLocals = require("internal.build.main_locals")
local Node = require("lang.syntax_node")
local ProjectRefusals = require("lang.project_refusals")
local Receivers = require("internal.build.syntax_receivers")
local Report = require("lang.syntax_report")
local Stub = require("internal.build.syntax_stub")
local Sqlite = require("cosmic.sqlite")
local String = require("cosmic.string")
local SyntaxContracts = require("lang.syntax_contracts")
local TreeProgram = require("lang.tree_program")
local Warm = require("lang.warm")
local StandardMeant = require("lang.standard_meant")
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

-- Each build reads the globals of the declarations the binary carries, a parse kept for the process
-- ([`lang.source_parse`]'s `remembered`): a forking test worker parses them once, for each of its copies.

local record Pipeline
  --- Whether [`Pipeline.build`] refused the tree for what it holds, rather than for a trouble reading it.
  type Refusal = ParseDerive.Refusal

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
    --- Whether the build is a project's, outside cosmic's tree ([`Alone.Options`]'s `project`), whose programs are held to
    --- what [`lang.project_refusals`] says.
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
  --- ([`lang.checker_declarations`]) and no marker, so that every error of the checker refuses. nil and why where the
  --- tool carries none of the declarations (a tool older than this one: boot it again).
  options: function(root: string, own: boolean): Alone.Options?, string

  --- A build over the modules of `entries`: pairs of a file and its text, with the module and the name its findings are told
  --- under for a source written from another file ([`Driver.index`]). `kinds` says of each file what the working database
  --- says of its input (`test`, ...); a `test` has its functions called from outside. `stubs` gives the stub of a
  --- standard-library module, by module, which a build otherwise makes of what it read of it.
  over: function(entries: {{string}}, kinds: {string: string}, options: Alone.Options, stubs?: {string: string}): Built

  --- A build over the `inputs` of the working database `db`: the tree and what is written from it (the guides, the
  --- templates, the bindings of C).
  build: function(db: Sqlite.Handle, options: Alone.Options, refusal?: Refusal): Built?, string

  --- The Lua and the bytecode of the module `m`, checked and written by the checker: nil and why where the module is refused. A module is refused for a count over its ceiling
  --- ([`Driver.Build.held`]), a call no rule of the discipline judged with no `untyped` marker, and the
  --- generator's own refusals; and the compile holds besides:
  --- a module of the error-slot discipline to it ([`lang.syntax_contracts`]), a standard-library module to its stub
  --- ([`internal.build.syntax_stub`]), and it finds the record-field uses `cosmic uses` lists ([`internal.build.syntax_receivers`]). With
  --- `facts` each read of a place a test narrowed is wrapped in a check ([`lang.fact_wraps`]). Where `judged` is false (a
  --- stale tool rebuilding itself) a breach of the discipline or of the stub is kept and the compile marked `refused`. `built` must have kept the types ([`Alone.Options.types`]). The line of an error the docs cover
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

function Pipeline.options(root: string, own: boolean): Alone.Options?, string
  if not own then
    return Alone.options()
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

function Pipeline.over(entries: {{string}}, kinds: {string: string}, options: Alone.Options, stubs?: {string: string}):
    Pipeline.Built
  local index = TreeProgram.index(entries, kinds)
  local standard = options.standard or Alone.carried()
  return {
    build = TreeProgram.build(index, options.globals, options.types, nil, standard,
      StandardMeant.wrap(TreeProgram.meant(index, options.project ~= true)), options.project), index = index,
    globals = options.globals, standard = standard, types = options.types, given = stubs or {}, stubs = nil, stubbed = nil, stored = {},
    project = options.project, standing = {},
  }
end

--- `refusal`, when given, has `refused` set where the tree is refused for what it holds (a declaration beside its source,
--- a module named for one the binary carries) and not for a trouble reading it.
function Pipeline.build(db: Sqlite.Handle, options: Alone.Options, refusal?: Pipeline.Refusal): Pipeline.Built?, string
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
  return Alone.filed(m.file, result, SyntaxContracts.check(subject, nil, SyntaxContracts.declared_in(built.index), Driver.doubtful(result.errors),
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
      for _, line in ipairs(Alone.filed(m.file, result, ProjectRefusals.places(result.chunk, result.scoped))) do
        told[#told + 1] = line
      end
    end
    for _, line in ipairs(Alone.overreach(m.file, result, function(name: string): string?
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
    for _, line in ipairs(Alone.filed(m.file, result, read.problems)) do
      problems[#problems + 1] = line
    end
    local calls = Alone.filed(m.file, result, read.untyped)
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
    -- A build of no module lowers the globals once, as every build in a copy would ([`lang.driver`]'s bases).
    local index: Driver.Index = { sources = {}, by_module = {} }
    local _ = TreeProgram.build(index, globals, false, nil, Alone.carried()):provides("")
  end
  collectgarbage("generational")
end)

return Pipeline
