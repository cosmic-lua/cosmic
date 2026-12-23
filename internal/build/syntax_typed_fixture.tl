--- What the tests of the readers that need the checker's types ([`internal.build.syntax_receivers`], [`internal.build.syntax_contracts`]) read
--- a program with: the program read by the new checker, with a small prelude of functions that fail and a stand-in
--- [`cosmic.log`]. The checker reads it against the real standard library's declarations. A test that uses this module
--- grants [`lang/prelude.d.tl`] and [`lang/stdlib.d.tl`] for reading.
local ErrorRender = require("internal.build.error_render")
local AnalysisSchema = require("internal.build.analysis_schema")
local Rules = require("internal.build.contract_rules")
local Fs = require("cosmic.fs")
local GenSyscalls = require("internal.build.gen_syscalls")
local Programs = require("lang.check_programs")
local Receivers = require("internal.build.syntax_receivers")
local Report = require("internal.build.syntax_report")
local SyntaxContracts = require("internal.build.syntax_contracts")
local SyntaxCodes = require("lang.syntax_codes")
local Types = require("lang.types")

local record Fixture
  --- A use of a record's field, as either reader gives it.
  record Use
    module: string
    member: string
    line: integer
  end

  --- What one reader says of a program.
  record Said
    refs: {Use}
    problems: {string}
    --- The exemptions it found use for (the new reader only).
    used: {string}
    --- How many places each rule judged (the new reader only).
    sites: {string: integer}
  end

  --- The new checker's subject for a program: the tree, the names and the type report.
  subject: function(source: string, modules?: {string: string}): Report.Subject

  --- The new checker's reader of a program.
  port: function(source: string, modules?: {string: string}, given?: Rules.Exemptions): Said

  --- The functions the programs may call: `get` fails with a value, `put` with an effect, `name` cannot fail.
  mut PRELUDE: string

  --- A stand-in for [`cosmic.log`]: a `Logger` whose `say` and `complain` may stand alone.
  mut LOG: string
end

Fixture.PRELUDE = table.concat({
  "local function get(): integer?, string return nil, 'none' end",
  "local function put(): boolean, string return true, '' end",
  "local function name(): string return 'x' end",
  "local function pair(): boolean, integer return true, 1 end",
  "local function use(...: any) end",
  "local function complain(_v: integer?, _why: string) end",
  "local function lead(_a: string?, _b: string, _c?: integer) end",
  "local function maybe(_v: integer?, _why?: string) end",
  "local function sget(): string?, string return nil, 'none' end",
  "local record Note",
  "  note: function(Note, integer?, string)",
  "end",
  "local log: Note = { note = function(_: Note, _v: integer?, _why: string) end }",
}, "\n") .. "\n"

Fixture.LOG = table.concat({
  "local type Failure = require(\"cosmic.failure\")",
  "local record Log",
  "  record Logger",
  "    say: function(Logger, string): Failure?",
  "    flush: function(Logger): Failure?",
  "  end",
  "end",
  "function Log.new(): Log.Logger",
  "  return {",
  "    say = function(_: Log.Logger, _line: string): Failure? return nil end,",
  "    flush = function(_: Log.Logger): Failure? return nil end,",
  "  }",
  "end",
  "return Log",
}, "\n")

--- A session of the new checker with its standard library lowered, and the modules it was given.
local record Session
  run: function(source: string, module?: string, modules?: {string: string}): Programs.Run
end

local sessions: mut {string: Session} = {}
--- The count of the programs run, which names the next one.
local record Counter
  mut value: integer
end
--- The declarations of the standard library, read once.
local record Standard
  prelude: string
  stdlib: string
end

local counter: Counter = { value = 0 }
local standard_library: Standard? = nil
local bindings: mut {string: string} = {}

--- Whether `code` is of an error of the parser.
local function of_parser(code: string): boolean
  for _, row in ipairs(SyntaxCodes.parser) do
    if row.code == code then
      return true
    end
  end
  return false
end

function Fixture.subject(source: string, modules?: {string: string}): Report.Subject
  local standard = standard_library
  if standard == nil then
    standard = { prelude = assert(Fs.read("lang/prelude.d.tl")), stdlib = assert(Fs.read("lang/stdlib.d.tl")) }
    standard_library = standard
    -- The bindings of C are typed from the declarations the build derives from their headers, as the tree checks have them.
    for _, derivation in ipairs(GenSyscalls.targets) do
      local text = assert(GenSyscalls.declaration(assert(Fs.read(derivation.target.header)), derivation.target))
      bindings[derivation.path] = text
    end
  end
  -- A module the caller gives under the name of a binding stands in its place.
  local all: mut {string: string} = {}
  for module, text in pairs(bindings) do
    all[module] = text
  end
  for module, text in pairs(modules or {}) do
    all[module] = text
  end
  local names: mut {string} = {}
  for module in pairs(all) do
    names[#names + 1] = module
  end
  table.sort(names)
  local key: mut {string} = {}
  for _, module in ipairs(names) do
    -- `names` holds the keys of `all`, which nothing has changed since.
    key[#key + 1] = module .. "\n" .. assert(all[module], "a key of `all` has a value")
  end
  -- The modules of a session are lowered with the first program, and stay in its program.
  local kept = table.concat(key, "\0")
  local held = sessions[kept]
  local given_modules: {string: string} = all
  if held == nil then
    held = { run = Programs.session(standard.prelude, standard.stdlib, {}) }
    sessions[kept] = held
  else
    given_modules = {}
  end
  counter.value = counter.value + 1
  local module = "t" .. tostring(counter.value)
  local run = held.run(source, module, given_modules)
  -- A form the grammar refuses makes a tree with a hole, which no rule judges: the test would hold nothing.
  for _, code in ipairs(run.before) do
    assert(not of_parser(code), "the parser refused the program (" .. code .. "):\n" .. source)
  end
  local types: mut {integer: Types.Type} = {}
  for id, t in pairs(run.lowered.types) do
    types[id] = t
  end
  for id, t in pairs(run.result.types) do
    types[id] = t
  end
  return {
    file = "x.tl", program = run.program, chunk = run.chunk, scoped = run.scoped, lowered = run.lowered, types = types,
    callees = run.result.callees,
  }
end

function Fixture.port(source: string, modules?: {string: string}, given?: Rules.Exemptions): Fixture.Said
  local subject = Fixture.subject(source, modules)
  local uses: mut {Fixture.Use} = {}
  for _, r in ipairs(Receivers.references(subject)) do
    uses[#uses + 1] = { module = r.module, member = r.member, line = r.line }
  end
  local declared: mut {string} = {}
  for module, text in pairs(modules or {}) do
    if AnalysisSchema.declares_binding(text) then declared[#declared + 1] = module end
  end
  local read = SyntaxContracts.check(subject, given, declared)
  local problems: mut {string} = {}
  for _, line in ipairs(read.unplaced) do
    problems[#problems + 1] = line
  end
  for _, problem in ipairs(read.problems) do
    problems[#problems + 1] = ErrorRender.line(subject.file, problem)
  end
  return { refs = uses, problems = problems, used = read.used, sites = read.sites }
end

return Fixture
