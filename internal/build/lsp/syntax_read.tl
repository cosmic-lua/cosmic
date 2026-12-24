--- What `cosmic lsp` ([`internal.build.lsp.check`]) reads of a document: what a build refuses of a text before it checks it and the plan
--- it compiles it by, the stub a `require` of it reads, the key of what it serves its dependents and the pipeline's compile of it ([`internal.build.pipeline`]). All of it is read off the new
--- checker's syntax tree.
local AnalysisSchema = require("internal.build.analysis_schema")
local Ast = require("lang.ast")
local Ceilings = require("internal.build.ceilings")
local ErrorRender = require("internal.build.error_render")
local Globals = require("internal.build.syntax_globals")
local Lexer = require("lang.lexer")
local Markers = require("internal.build.markers")
local Node = require("internal.build.syntax_node")
local Pipeline = require("internal.build.pipeline")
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
  local misplaced = plans.policy_refusal(kind, analysis.inputs)
  if misplaced ~= nil then
    for _, refusal in ipairs(syntax_read.refusals_of({ { text = SourceParse.line(name, misplaced), file = name, problem = misplaced } })) do
      refusals[#refusals + 1] = refusal
    end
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
function syntax_read.refusals_of(told: {Driver.Told}): mut {Refusal}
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

--- Adds to `refusals` each marker of `text`, the file `file`, that `stale` says holds more than its line has, over the whole
--- comment. A marker that is new since the merge base with main and holds a finding is told by `cosmic check` alone, which
--- reads the base from git ([`internal.build.ceilings_base`]).
local function add_stale(refusals: mut {Refusal}, file: string, text: string, stale: {Ceilings.Spot})
  if #stale == 0 then return end
  local marks = Markers.read(text, file).marks
  for _, spot in ipairs(stale) do
    for _, mark in ipairs(marks) do
      local holds = false
      for _, segment in ipairs(mark.segments) do
        if segment.stage == spot.stage and segment.counts[spot.code] ~= nil then holds = true end
      end
      if holds and mark.line == spot.line then
        local said = Ceilings.stale_said(spot)
        refusals[#refusals + 1] = { line = mark.at, column = 1, message = said, offset = mark.first,
          length = mark.last - mark.first + 1 }
        break
      end
    end
  end
end

--- What the new checker refuses of the module `compiled` in the program of `pipeline` that a session holds ([`internal.build.lsp.held`]),
--- whose text is the document's, the calls a build completes completed ([`TreeProgram.splice`]): every error and warning the checker finds and what else the pipeline
--- refuses ([`Pipeline.review`]: in a module of the discipline its contracts and the calls it judged no rule of, in a
--- standard-library module its stub, the generator's own refusals), each worded as a build words it. The checker's errors are
--- refusals here: the new checker words them itself ([`internal.build.error_render`]). A declaration file is checked and
--- written nothing. The second value is the markers that hold more than their lines have.
local function generated_of(compiled: build_module.Plan, pipeline: Pipeline.Built,
                            hints?: function(): {Sqlite.Handle}, {boolean}): mut {Refusal}, {Ceilings.Spot}
  local stale: mut {Ceilings.Spot} = {}
  if not AnalysisSchema.is_declaration(compiled.kind) then
    local told = Pipeline.review(compiled, pipeline, hints, stale)
    return syntax_read.refusals_of(told), stale
  end
  local build = pipeline.build
  build:lower({ compiled.path })
  local outcome = build:result(compiled.path, true)
  if outcome == nil then
    return {}, {}
  end
  local told: mut {Driver.Told} = {}
  for _, line in ipairs(build:held(outcome, pipeline.project ~= true, nil, stale)) do
    told[#told + 1] = line
  end
  if not outcome.broken then
    for _, warning in ipairs(outcome.warnings) do
      told[#told + 1] = { text = ErrorRender.line(compiled.file, warning), file = compiled.file, problem = warning }
    end
  end
  return syntax_read.refusals_of(told), stale
end

--- [`generated_of`] and what the modules `sites` (the document's `require`s) are refused for ([`broken`]), where `listed` says
--- which the stage lists and `written` gives the text of one. Where neither refuses anything, a marker whose finding is gone is
--- refused ([`add_stale`]): an error, here or in a module required here, can take away the finding of a marker that is needed. One
--- further away is not looked for.
function syntax_read.generated(compiled: build_module.Plan, pipeline: Pipeline.Built,
                               hints: function(): {Sqlite.Handle}, {boolean}, sites: {Site},
                               listed: function(name: string): boolean,
                               written: function(name: string): string?): plan.Compiled
  local refusals, stale = generated_of(compiled, pipeline, hints)
  for _, refusal in ipairs(broken(pipeline, sites, listed, written)) do
    refusals[#refusals + 1] = refusal
  end
  -- A template's Teal holds no marker of its author's.
  if #refusals == 0 and not (compiled.generated == true) then
    add_stale(refusals, compiled.file, compiled.source, stale)
  end
  return { refusals = refusals }
end

return syntax_read
