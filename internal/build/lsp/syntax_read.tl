--- What `cosmic lsp` ([`internal.build.lsp.check`]) reads of a document: what a build refuses of a text before it checks it and the plan
--- it compiles it by, the stub a `require` of it reads, the key of what it serves its dependents, the rewrite a build makes of
--- it ([`internal.build.syntax_shape_specs`]) and the pipeline's compile of it ([`internal.build.pipeline`]). All of it is read off the new
--- checker's syntax tree.
local AnalysisSchema = require("internal.build.analysis_schema")
local Ast = require("lang.ast")
local ErrorRender = require("internal.build.error_render")
local Globals = require("internal.build.syntax_globals")
local Lexer = require("lang.lexer")
local Node = require("internal.build.syntax_node")
local Pipeline = require("internal.build.pipeline")
local RecordCalls = require("internal.build.syntax_record_calls")
local RecordSplices = require("internal.build.syntax_record_splices")
local ShapeSpecs = require("internal.build.syntax_shape_specs")
local Sqlite = require("cosmic.sqlite")
local SyntaxAnalyzer = require("internal.build.syntax_analyzer")
local SyntaxStub = require("internal.build.syntax_stub")
local plans = require("internal.build.plans")
local plan = require("internal.build.lsp.plan")
local type build_module = require("internal.build.module")
local type Derivation = require("internal.build.syntax_derivation")
local type Driver = require("internal.build.driver")
local SourceParse = require("internal.build.source_parse")
local LibraryNames = require("internal.cosmic.library_names")

local record syntax_read
end

local type Refusal = plan.Refusal
local type Planned = plan.Planned
local type Site = plan.Site

--- The line of the top-level `return` of `chunk`, or 0 where it has none: a statement that starts with the word.
local function return_line(chunk: Ast.Chunk): integer
  for _, statement in ipairs(chunk.body.stats) do
    local first = Node.base(statement).first
    if Lexer.text(chunk.tokens, first) == "return" and Lexer.kind(chunk.tokens, first) == "keyword" then
      return Lexer.y(chunk.tokens, first)
    end
  end
  return 0
end

--- The stub of `text`, the file `file`: "" for a text that does not parse or returns nothing at its top level, which has
--- none ([`internal.build.derivation`]).
function syntax_read.stub_of(file: string, text: string): string
  local chunk, _ = Node.parse(text, file)
  if chunk == nil then return "" end
  if return_line(chunk) > 0 then return SyntaxStub.made(chunk).text end
  return ""
end

--- The tokens of `text`, the file `file`, each with its place, in order, as the key of what a module serves ([`internal.build.lsp.dependents`]) is
--- made of: none of the comments or the whitespace between them.
function syntax_read.token_parts(text: string, file: string): {string}
  local parts: mut {string} = {}
  local tokens = Lexer.lex(text, file).tokens
  for k, kind in ipairs(tokens.kind) do
    if kind ~= "$EOF$" then
      parts[#parts + 1] = tostring(Lexer.y(tokens, k)) .. ":" .. tostring(Lexer.x(tokens, k)) .. " " .. Lexer.text(tokens, k)
    end
  end
  return parts
end

--- What [`RecordSplices.splices`] finds of `text`, the file `name`, the module `path`, which `build` holds as that text: the calls
--- the build completes are found in the whole text, which the new checker reads fast enough that a stub of it is not worth the
--- reading. `count` is called when the text has a call of [`Shape.record_of`], to tell the session how many it found whole. With
--- `recovered`, the calls of a text that does not parse are found too.
function syntax_read.splices(build: Driver.Build, name: string, text: string, path: string,
                             count: function(), recovered?: boolean): RecordCalls.Found
  if text:find("record_of(", 1, true) ~= nil then count() end
  return RecordSplices.splices(build, path, name, text, recovered)
end

--- The byte of the document's own text at byte `offset` of it as spliced (`splices`, the last first, as
--- [`ShapeSpecs.splices`] returns them). A byte a splice put in is the byte the splice follows.
function syntax_read.unspliced(splices: {ShapeSpecs.Splice}, offset: integer): integer
  local shift = 0
  for i = #splices, 1, -1 do
    local one = assert(splices[i])
    local first = one.at + shift + 1
    if offset < first then break end
    if offset < first + #one.text then return one.at end
    shift = shift + #one.text
  end
  return offset - shift
end

--- What the modules `sites` (the `require`s of a document) name that the stage lists are refused for when the program lowers
--- them, the errors of reading their declarations (a type they name that is none): each at the `require` that reaches it, since
--- the module is not checked and its own errors show only where it is open. The fork checked the document against the
--- module's type and flagged the use. `listed` says which modules the stage lists: the binary's own are not looked at. An
--- error that a marker of the module's own text (`written`) holds refuses nothing in cosmic's own tree.
local function broken(pipeline: Pipeline.Built, sites: {Site}, listed: function(name: string): boolean,
                      written: function(name: string): string?): {Refusal}
  local out: mut {Refusal} = {}
  for _, site in ipairs(sites) do
    if listed(site.name) then
      pipeline.build:lower({ site.name })
      local outcome = pipeline.build:result(site.name, false)
      if outcome ~= nil and #outcome.errors > 0 then
        local own = pipeline.project ~= true
        local told: mut {{Driver.Problem}} = {}
        if own then
          local left = Driver.unheld(outcome, true, written(site.name))
          told = { outcome.syntax, left.scope_errors, left.declared, left.bodies }
        else
          told = { outcome.errors }
        end
        for _, problems in ipairs(told) do
          for _, problem in ipairs(problems) do
            out[#out + 1] = { line = site.line, column = site.column, message = site.name .. " is refused (" ..
                outcome.source.filename .. ":" .. tostring(problem.y) .. ":" .. tostring(problem.x) .. "): " ..
                problem.msg .. " (" .. problem.code .. "): " .. problem.fix }
          end
        end
      end
    end
  end
  return out
end

--- `text` with each of `splices` put in, as [`ShapeSpecs.spliced`] does.
function syntax_read.applied(text: string, splices: {ShapeSpecs.Splice}): string
  return ShapeSpecs.spliced(text, splices)
end

--- What a build refuses of `text` before it checks it, and the plan it compiles it by: a `global`, an analysis it refuses (a
--- [`Test.policy`] it does not take), a policy outside a test, a test that returns a value or an example that returns none.
--- With `own_tree`, the plan of a standard-library module carries its stub, which cosmic's own build holds it to. A `generated`
--- text is a template's Teal, whose warnings a build discounts as it does a generated module's. A text the new checker does
--- not parse has no plan, and is refused with the parser's error, which stops the build there. A `reading` of the same text
--- is taken as its parse.
function syntax_read.plan_of(name: string, text: string, path: string, kind: string, own_tree: boolean,
                             generated: boolean, reading?: SourceParse.Reading): Planned
  local refusals: mut {Refusal} = {}
  local parsed = if reading ~= nil and reading.text == text then reading.parsed else Node.parsed(text, name) end
  local first = parsed.errors[1]
  local chunk = parsed.chunk
  if first ~= nil then
    -- Placed by the parser's own error, its second place too: the opener an `unclosed` is missing the end of, the
    -- `return` a statement follows.
    local said = plan.refusal_of(Node.error_line(name, first))
    local other = first.other
    refusals[1] = { line = said.line, column = said.column, message = said.message, code = said.code,
      offset = first.offset, length = first.length, other = if other ~= nil then other.offset else nil end,
      other_length = if other ~= nil then other.length else nil end, severity = said.severity }
    return { plan = nil, refusals = refusals, halted = true, parsed = false, requires = {},
      chunk = nil, known = nil }
  end
  local requires: mut {Site} = {}
  for _, site in ipairs(Node.require_sites(chunk)) do
    requires[#requires + 1] = { name = site.name, line = site.y, column = site.x }
  end
  -- The declarations of the language declare its globals ([`plans.global_refusals`]).
  if not (own_tree and kind == "language") then
    for _, place in ipairs(Globals.found(chunk)) do
      table.insert(refusals, plan.refusal_of(plans.global_refusal(name .. ":" ..
          tostring(place.line) .. ":" .. tostring(place.column))))
    end
  end
  local scoped = Node.scope(chunk, name)
  local analysis, trouble = SyntaxAnalyzer.analysis_of(chunk, scoped, text, name)
  if analysis == nil then
    for _, refusal in ipairs(syntax_read.refusals_of({ { text = SourceParse.line(name, trouble), file = name, problem = trouble } })) do
      refusals[#refusals + 1] = refusal
    end
    return { plan = nil, refusals = refusals, halted = true, parsed = true, requires = requires, chunk = chunk,
      known = nil }
  end
  local known: Derivation.Known = { scoped = scoped, analysis = analysis }
  local misplaced = plans.policy_refusal(name, kind, analysis.inputs)
  if misplaced ~= nil then
    table.insert(refusals, plan.refusal_of(misplaced))
    return { plan = nil, refusals = refusals, halted = true, parsed = true, requires = requires, chunk = chunk,
      known = known }
  end
  local tests: mut {string} = {}
  if kind == "test" then
    tests = analysis.tests -- checked: view_as_mut
  elseif kind == "example" then
    for _, example in ipairs(analysis.examples) do
      tests[#tests + 1] = example.name
    end
  end
  local made: SyntaxStub.Made? = nil
  if own_tree and kind == "module" and LibraryNames.has(path) and analysis.has_top_level_return then
    made = SyntaxStub.made(chunk)
  end
  local made_plan: build_module.Plan = {
    path = path,
    file = name,
    kind = kind,
    source = text,
    source_hash = "",
    requires = {},
    tests = tests,
    inputs = analysis.inputs,
    has_top_level_return = analysis.has_top_level_return,
    generated = generated,
    key = nil,
    graph_key = nil,
    lua = nil,
    stub = made,
  }
  local refused = plans.refusal(made_plan)
  if refused ~= nil then
    local at = plan.refusal_of(refused)
    table.insert(refusals, { line = math.max(return_line(chunk), 1), column = at.column, message = at.message })
    return { plan = made_plan, refusals = refusals, halted = true, parsed = true, requires = requires, chunk = chunk,
      known = known }
  end
  return { plan = made_plan, refusals = refusals, halted = false, parsed = true, requires = requires, chunk = chunk,
    known = known }
end

--- The refusals `told` tells, one each. One of the checker's is at the place the checker gave it, with the span at fault, the
--- second place, and whether it is a warning or a hint; any other is where its words place it ([`plan.refusal_of`]). A line
--- that counts errors is left out: a list of the errors in an editor, each at its place, has no use for it.
function syntax_read.refusals_of(told: {Driver.Told}): {Refusal}
  local out: mut {Refusal} = {}
  for _, line in ipairs(told) do
    local problem = line.problem
    if problem ~= nil then
      local other = problem.other
      out[#out + 1] = {
        line = problem.y, column = problem.x, message = plan.refusal_of(line.text).message, code = problem.code,
        offset = problem.offset, length = problem.length, other = if other ~= nil then other.offset else nil end,
        other_length = if other ~= nil then other.length else nil end,
        severity = if problem.kind == "error" then "error" elseif problem.kind == "hint" then "hint" else "warning" end,
      }
    elseif line.count == nil and line.text ~= "" then
      out[#out + 1] = plan.refusal_of(line.text)
    end
  end
  return out
end

--- What the new checker refuses of the module `compiled` in the program of `pipeline` that a session holds ([`internal.build.lsp.held`]),
--- whose text is the document's as spliced ([`internal.build.lsp.syntax_read`]): every error and warning the checker finds and what else the pipeline
--- refuses ([`Pipeline.review`]: in a module of the discipline its contracts and the calls it judged no rule of, in a
--- standard-library module its stub, the generator's own refusals), each worded as a build words it. The checker's errors are
--- refusals here: the new checker words them itself ([`internal.build.error_render`]). A declaration file is checked and
--- written nothing.
local function generated_of(compiled: build_module.Plan, pipeline: Pipeline.Built,
                            hints?: function(): {Sqlite.Handle}, {boolean}): plan.Compiled
  if not AnalysisSchema.is_declaration(compiled.kind) then
    return { refusals = syntax_read.refusals_of(Pipeline.review(compiled, pipeline, hints)) }
  end
  local build = pipeline.build
  build:lower({ compiled.path })
  local outcome = build:result(compiled.path, true)
  if outcome == nil then
    return { refusals = {} }
  end
  local told: mut {Driver.Told} = {}
  for _, line in ipairs(build:held(outcome, pipeline.project ~= true)) do
    told[#told + 1] = line
  end
  if not outcome.broken then
    for _, warning in ipairs(outcome.warnings) do
      told[#told + 1] = { text = ErrorRender.line(compiled.file, warning), file = compiled.file, problem = warning }
    end
  end
  return { refusals = syntax_read.refusals_of(told) }
end

--- [`generated_of`] and what the modules `sites` (the document's `require`s) are refused for ([`broken`]), where `listed` says
--- which the stage lists and `written` gives the text of one.
function syntax_read.generated(compiled: build_module.Plan, pipeline: Pipeline.Built,
                               hints: function(): {Sqlite.Handle}, {boolean}, sites: {Site},
                               listed: function(name: string): boolean,
                               written: function(name: string): string?): plan.Compiled
  local made = generated_of(compiled, pipeline, hints)
  for _, refusal in ipairs(broken(pipeline, sites, listed, written)) do
    made.refusals[#made.refusals + 1] = refusal -- checked: view_written
  end
  return made
end

return syntax_read
