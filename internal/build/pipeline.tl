--- Compiles staged-tree modules with the checker ([`internal.build.grammar_mode`]). [`lang.driver`] and
--- [`lang.codegen`] read each module, check it against its markers, and write Lua and bytecode. [`Pipeline.generate`]
--- provides what [`internal.build.importer`] needs from a compile. Parse rows come from
--- [`internal.build.parse_derive`].
---
--- THE PROGRAM includes every module in the staged tree (the `inputs` of the working database), in cosmic's grammar,
--- set up as the pins are measured ([`lang.tree_program`]). Any `cosmic.*` module not in the tree (a project's
--- `require` of the standard library) comes from the binary, as its stub or its source. C bindings ([`cosmic.sys`],
--- the raw process and socket tables) are typed from the header declarations the build writes, from the tree or the
--- binary. Every module gets the Lua standard library declarations as globals: [`lang/prelude.d.tl`] and
--- [`lang/stdlib.d.tl`] in cosmic's tree, or the declarations the tool carries in a project
--- ([`lang.checker_declarations`]).
---
--- A project written in a form only the fork read is refused with the checker's words and fix
--- ([`internal.build.error_catalog`], [`lang.error_render`]).
---
--- A module is refused for an error with no marker on its line ([`lang.ceilings`]), for text that does not parse, and
--- for a construct the generator does not write. The other refusals are listed in internal.build.pipeline.residue.
---
--- A module is keyed by its text, markers included. The whole compile is keyed by the code that compiles
--- ([`code_identity.coded`]), so an edit to a module or to the checker judges a module from another run again. The
--- standard library the module was checked against is in that identity too, through the runtime basis.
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
-- Not used directly here. These requires add two modules to the walk of the checker's readers
-- ([`internal.build.code_walk`]) and to the closure of each test that loads this module: the code that names every
-- compile's key ([`code_identity.coded`]) and the catalog a compile writes. A compile loads this module anyway, and a
-- run that compiles nothing loads neither.
local _ = require("internal.build.code_identity")
local _ = require("internal.build.error_catalog")
local LibraryNames = require("internal.cosmic.library_names")
local type Module = Plans.Module

-- Each build reads the globals from the declarations the binary carries. That parse is kept for the process
-- ([`lang.source_parse`]'s `remembered`). A forking test worker parses them once for all of its copies.

local record Pipeline
  --- Whether [`Pipeline.build`] refused the tree for its contents rather than for an error reading it.
  type Refusal = ParseDerive.Refusal

  --- A build over the tree.
  record Built
    build: Driver.Build
    --- The sources of the tree and their module names. Used to make a build that reads a standard-library module's
    --- stub in place of its source.
    index: Driver.Index
    --- The declarations and provider from [`Pipeline.options`], used to make that build.
    globals: TreeProgram.Globals
    standard: Driver.Provider
    --- Whether the checker kept the type of each node. Readers of the type report need this.
    types: boolean
    --- Whether this is a project build outside cosmic's tree ([`Alone.Options`]'s `project`). Its programs are held
    --- to the rules in [`lang.project_refusals`].
    project: boolean?
    --- The stubs passed by the caller ([`Pipeline.over`]), keyed by module. Empty for a build that makes stubs from
    --- the sources it reads.
    given: {string: string}
    --- The stub of each standard-library module in the tree that a project's checker would read in its place. Each
    --- stub is a source for the module and its aliases, made when the first stub is judged.
    mut stubs: {string: Driver.Source}?
    --- The stubs derived by the stage for each standard-library module (from the working database's `stubs` table),
    --- keyed by the SHA-256 of the source they were made from. Each matches what [`stubs_of`] would make without
    --- parsing the library again. Empty if no stubs were read; any source whose hash is missing here is parsed.
    stored: mut {string: Stub.Made}
    --- The build that reads those stubs in place of their sources, made when the first stub is judged.
    mut stubbed: Driver.Build?
    --- Whether a module's declarations stand, keyed by path, for each module that [`Pipeline.generate`] refused or
    --- [`Pipeline.examine`] read. Declarations stand when the module parsed and no scope or declaration error lies
    --- outside a function body, so a module that requires it reads what the module declares. A module that returns a
    --- value not described by a declaration has no standing declarations, nor does a module with an error in a
    --- `return`: a value that does not fit the declared results is often fixed in the declaration, which findings in
    --- the requiring module would rest on. Absent for a module that was written.
    standing: mut {string: boolean}
    --- The modules the caller has yet to write. The caller sets this before compiling and removes each module as it
    --- goes. A compile retires what its module requires when lowering it, except the modules in this set. Nil if the
    --- caller does not set it, in which case required modules are held.
    mut rest?: {string: boolean}
    --- Returns the source text of a module in the tree, or nil if the module is not in the tree. Set when the index
    --- does not hold the tree (such as in the language server), where the build holds those modules as the stubs they
    --- serve.
    text_of?: function(name: string): string?
  end

  --- Returns the options for the tree at `root`. Set `own` to true for cosmic's own tree ([`internal.build.tree`]) to
  --- use its declarations and markers. For any other tree (a project), this uses the standard-library declarations
  --- the tool carries ([`lang.checker_declarations`]) and no markers, so every checker error refuses the module.
  --- Returns nil and an error message if the tool carries no declarations (the tool is older than this one; boot it
  --- again).
  options: function(root: string, own: boolean): Alone.Options?, string

  --- Returns a build over the modules in `entries`. Each entry pairs a file with its text, plus the module name and
  --- the name its findings are reported under for a source written from another file ([`Driver.index`]). `kinds` maps
  --- each file to its input kind in the working database (`test`, ...); a `test` file has its functions called from
  --- outside. `stubs` maps standard-library module names to their stubs; otherwise the build makes them from the
  --- sources it reads.
  over: function(entries: {{string}}, kinds: {string: string}, options: Alone.Options, stubs?: {string: string}): Built

  --- Returns a build over the `inputs` of the working database `db`, covering the tree and what is written from it
  --- (the guides, templates, and C bindings). Returns nil and an error message on failure.
  build: function(db: Sqlite.Handle, options: Alone.Options, refusal?: Refusal): Built?, string

  --- Checks and compiles module `m`, returning its Lua and bytecode, or nil and an error message if the module is
  --- refused. A module is refused for a count over its ceiling ([`Driver.Build.held`]), a call not judged by any
  --- discipline rule without an `untyped` marker, or the generator's own refusals. The compile also checks error-slot
  --- discipline modules against that discipline ([`lang.syntax_contracts`]), checks standard-library modules against
  --- their stubs ([`internal.build.syntax_stub`]), and collects the record-field uses listed by `cosmic uses`
  --- ([`internal.build.syntax_receivers`]). When `facts` is true, each read of a place narrowed by a test is wrapped
  --- in a check ([`lang.fact_wraps`]). When `judged` is false (a stale tool rebuilding itself), a breach of the
  --- discipline or the stub is kept and the compile is marked `refused`. `built` must have kept types
  --- ([`Alone.Options.types`]). When `hints` is given (the databases to search, as in [`ErrorRender.Hints`]), an
  --- error line covered by the docs includes a pointer to them. The module is retired from the build when written
  --- ([`Driver.Build.retire`]), so a build writes each module once. The caller asks for modules in the order they
  --- require one another: the build then holds the declarations of written modules and the syntax of the module being
  --- written. The collector is generational once a process has written a few modules.
  generate: function(m: Module, built: Built, facts?: boolean, judged?: boolean, hints?: function(): {Sqlite.Handle}, {boolean}):
      Plans.Generated?, string

  --- Checks and judges `m` like [`Pipeline.generate`], for a build the caller keeps across edits (such as a
  --- `cosmic lsp` session). Unlike [`Pipeline.generate`], it does not retire the module, write bytecode, or read
  --- record-field uses, so the caller can replace the text ([`Driver.Build.replace`]) and call again. The caller
  --- resolves [`Shape.record_of`] calls. The types the checker kept for the module are released once read. Returns
  --- the lines that refuse the module with their messages, or an empty list if [`Pipeline.generate`] would write it.
  --- For a module that would be written, markers that hold a higher count than their lines have are added to `stale`.
  --- Nothing is added for a refused module, where a finding may be missing because of the error alone.
  review: function(m: Module, built: Built, hints?: ErrorRender.Hints, stale?: mut {Ceilings.Spot}): {Driver.Told}

  --- Returns why [`Pipeline.generate`] would refuse module `m`, or "" if it would write `m`. Checks and judges `m` as
  --- a compile does without writing anything, for a module that cannot be built because it requires a refused module
  --- whose declarations stand ([`Pipeline.Built.standing`]). This reports `m`'s own findings in the same run that
  --- refused its dependency. Retires `m` as a compile does and records its standing. If `text` is given, reads it in
  --- place of the module's own text: the repaired text of a source that does not parse
  --- ([`internal.build.derivation`]'s `Broken`).
  examine: function(m: Module, built: Built, judged?: boolean, hints?: ErrorRender.Hints, text?: string): string
end

--- Returns true if the stub of `module` in `file` is held to its source's type: a standard-library module covered by
--- the error-slot discipline.
local function judges_stub(file: string, module: string): boolean
  return AnalysisSchema.kind_of(file) == "module" and LibraryNames.has(module)
end

--- Returns why the stub `made` does not stand for its source `source` (the module read by `built`), or "" if it does.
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
  -- The stub must not add a refusal beyond the source's: an error code reported more often than in the source.
  local had: mut {string: integer} = {}
  for _, e in ipairs(source.errors) do
    had[e.code] = (had[e.code] or 0) + 1
  end
  local has: mut {string: integer} = {}
  for _, e in ipairs(result.errors) do
    local count = (has[e.code] or 0) + 1
    has[e.code] = count
    -- A body left out of the stub returns nothing and uses no names, and code after the `error()` standing for a
    -- non-returning body is unreachable. The stub holds only declarations, not bodies.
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

--- Sets `refused` on `refusal` (if given) when the tree is refused because of what it holds: a declaration beside its
--- source, or a module with the same name as a module the binary carries. A failure reading the tree does not set
--- `refused`.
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
  -- Cosmic's own build judges each standard-library module's stub against a build of all other standard-library
  -- stubs. The stage already stores each stub by source hash, so the first module compiled does not parse the whole
  -- library again.
  if options.project ~= true then
    local rows, _ = db:rows("SELECT s.source_hash, s.text, s.pruned FROM inputs i JOIN stubs s ON s.source_hash = i.source_hash " ..
        "WHERE " .. LibraryNames.where("i.path") .. " AND i.kind = 'module'")
    for _, row in ipairs(rows or {}) do
      built.stored[row:text(1)] = { text = row:text(2), pruned = row:integer(3) == 1 }
    end
  end
  return built, ""
end

--- Returns the stub of each standard-library module in the tree that has a declaration-only stub, as a source a build
--- reads in place of the module under the module's aliases. Uses the stubs given in `built`, or makes them from the
--- sources `built` read.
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
        -- Looked up by the hash of the judged text, so a stub is used only for the exact source it was made from.
        local kept = if next(built.stored) ~= nil then built.stored[Hash.hex_sha256(source.text)] else nil end
        if kept ~= nil then
          if kept.pruned then texts[source.module] = kept.text end
        else
          -- Parsed outside the build so tokens for the whole library are not held while making each stub.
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

--- Returns [`stubs_of`] for tests. A stub in `built.stored` replaces the stub made from the same source.
function Pipeline.stubs_of(built: Pipeline.Built): {string: Driver.Source}
  return stubs_of(built)
end

--- Returns an error message if the stub of standard-library module `m` cannot be read by a project's checker in its
--- place, or "" if the stub types the module as its source does. `result` is the module read from its source in
--- `built`.
local function stub_trouble(m: Module, built: Pipeline.Built, result: Driver.Outcome): string
  -- The stub is made from what the checker read of the module. A test may supply its own ([`Pipeline.over`]).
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

--- Returns true if the declarations of `result`'s module stand: the module parsed, returns what a declaration
--- describes, and has no scope or declaration error outside a function body. `unheld` holds the errors not held by
--- markers ([`Driver.unheld`]). An error held by a marker is one the module builds with and leaves its declarations
--- as they stand when it builds.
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

--- Returns true if a module requiring `result`'s module can be checked against it ([`Pipeline.Built.standing`]): its
--- declarations stand, and no error not held by markers lies in a `return`.
--
-- TODO: distinguish an error that leaves declarations in doubt from one that does not by what the checker compared (a
-- value against a declared result or parameter), once an error carries the declaration it was judged by
-- ([`Driver.Problem`] carries only the call of a refused argument). An error in a body that uses a parameter as a
-- different type than it declares, or a field its record does not declare, is just as often fixed in the declaration
-- and is not seen here. The refusal of the checked module states that it holds for the declarations as written
-- ([`internal.build.importer`]).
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

--- Returns the error-slot discipline breaches in an already-refused module `m` with outcome `result`. These are the
--- breaches compiling `m` would report once its refusals are fixed, so one run reports both. Reports only breaches
--- resting on typed code ([`SyntaxContracts.check`]'s `errors`). Returns an empty list if the module's declarations
--- do not stand (the types every rule reads) or if the discipline does not apply to `m`.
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

--- Returns `line` for a source [`internal.build.doctest`] made from a doc, with each source location mapped as
--- [`in_the_doc`] reports it. Returns `line` unchanged if it does not begin with the module's file.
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

--- Returns `told` (the refusal of a source [`internal.build.doctest`] made from a doc) as lines, with each source
--- location and any location named in its text mapped to the doc's own line and column. Lines in the helpers at the
--- start of every doc's source are reported as those helpers, because the generated source's lines are not lines of
--- the doc and run past its end.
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

--- Returns an error message if a program's main module (`cmd/<name>/main.tl`) is invalid, or "" if nothing is wrong.
--- The program starts by calling what the module returns, so a module that runs at the top level and returns nothing
--- is refused at build time instead of failing on first run ("the main module is not a function"). A non-function
--- return value is handled by the checker (`entry_signature`).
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

--- The maximum number of locals the main chunk of a module's Lua may hold ([`internal.build.main_locals`]) in
--- cosmic's own tree. Lua allows 200, and a file at the limit builds alone but fails when two changes that each add a
--- top-level local are merged, so this limit leaves headroom. The count is taken on the Lua without run-time checks
--- (`facts`).
local MAIN_LOCALS_LIMIT <const> = 180

--- The reason [`generated_of`] refuses a module.
local record Refused
  --- True if the compiler refused the module, covering its errors and what they block. When true, the report starts
  --- with a line saying so.
  compiler: boolean
  told: {Driver.Told}
end

--- The empty refusal returned when a module is not refused.
local UNREFUSED <const>: Refused = { compiler = false, told = {} }

--- Returns a refusal of `m` not caused by a checker problem, with `why` as one or more lines.
local function plainly(m: Module, why: string): Refused
  local told: mut {Driver.Told} = {}
  for line in (why .. "\n"):gmatch("([^\n]*)\n") do
    told[#told + 1] = { text = line, file = m.file }
  end
  return { compiler = false, told = told }
end

--- Formats `refused` for `m` as the build reports it.
local function report_of(m: Module, refused: Refused): string
  if refused.compiler then
    return m.file .. ": the compiler refused it\n" .. table.concat(in_the_doc(m, refused.told), "\n")
  end
  return table.concat(Driver.texts(refused.told), "\n")
end

--- Implements [`Pipeline.generate`]. When `kept` is true, the caller keeps the build across modules
--- ([`Pipeline.review`]): calls to [`Shape.record_of`] are already resolved, and the module is checked without
--- writing bytecode. When `examined` is true ([`Pipeline.examine`]), the module is read as a compile reads it, also
--- without writing bytecode.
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
    -- Resolve calls to [`Shape.record_of`] in the text the checker reads, and read the module again with them.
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
  -- A broken text is held for its syntax errors: a pin counts the errors of a translation that does not parse, and
  -- there is no syntax tree to write Lua from.
  for _, line in ipairs(build:held(result, built.project ~= true, nil, stale)) do
    told[#told + 1] = line
  end
  if not result.broken then
    if built.project == true then
      -- `kept` is not passed here: the position check has already refused any tree module that requires a kept
      -- module.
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
      -- Each line from the checker carries what the docs show for it, formatted as [`ErrorRender.lines`] writes it.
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
  -- The module that holds the hook called by wraps and parameter checks is emitted without them, because a checked
  -- call in the hook would call the hook again.
  if not unwritten then
    -- Only a build writes the program. A check or a test of a tree reads a main module like any other module.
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
  -- Additional checks beyond the checker that read the module's type report.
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
  -- All readers are done with this module's types: later modules do not need them, and keeping them across the tree
  -- takes most of a run's memory.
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

--- The number of modules [`Pipeline.generate`] writes before it switches the collector.
local FEW_MODULES <const> = 8

--- The number of modules [`Pipeline.generate`] has written.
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
  -- Between modules, the heap holds one module's garbage and the build's live data. The generational collector frees
  -- each module's garbage as it is created, whereas the default collector waits until the heap doubles and freed
  -- memory is not given back. This keeps the run's resident set near the live data rather than the garbage. The
  -- caller writes modules until done, with no call after the last, so the collector stays in generational mode for
  -- the rest of the process. The switch collects the whole heap, so a run that writes a few modules goes without.
  if written.modules == FEW_MODULES then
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

--- Retires `m` in `built` when `m` was compiled elsewhere in a copy of this process
--- ([`internal.build.compile_fanout`]). Anything the build read from `m` for a requiring module is forgotten, as it
--- is for a module written here.
function Pipeline.took(m: Module, built: Pipeline.Built)
  built.build:retire(m.path)
end

--- Retires every module `built` holds except those in `built.rest`. A process copy that compiles a subset of the tree
--- calls this after each module, having lowered modules it will never write. The caller sets `rest` before the first
--- compile. Without `rest`, that compile holds everything its module requires at once.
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

-- Parsing and compiling both switch the collector to generational mode, which collects the whole heap
-- ([`Pipeline.generate`], [`internal.build.parse_derive`]'s `derive`). Switching once before the fork avoids
-- switching in each copy (unless a copy's collector falls back to major collections), which would otherwise collect
-- what the worker loaded in each. Running this after the parse makes the parsed data old before the fork, so a copy's
-- minor collections leave that data and its pages alone.
Warm.add(function()
  local carried, _ = CheckerDeclarations.carried()
  if carried ~= nil then
    local globals = TreeProgram.globals(carried.prelude, carried.stdlib)
    local _ = TreeProgram.library_modules(globals)
    -- An empty build lowers the globals once here, as every build in a copy would otherwise do ([`lang.driver`]'s
    -- bases).
    local index: Driver.Index = { sources = {}, by_module = {} }
    local _ = TreeProgram.build(index, globals, false, nil, Alone.carried()):provides("")
  end
  collectgarbage("generational")
end)

return Pipeline
