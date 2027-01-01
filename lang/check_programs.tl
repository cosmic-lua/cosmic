--- Test helpers for [`lang.check`]. They lex, parse, scope, lower and check source code like project modules, against
--- a small standard library written in the grammar.
local Ast = require("lang.ast")
local Compiled = require("internal.cosmic.compiled")
local Check = require("lang.check")
local Codegen = require("lang.codegen")
local Codes = require("lang.check_codes")
local Declarations = require("lang.declarations")
local FactWraps = require("lang.fact_wraps")
local Lexer = require("lang.lexer")
local Parser = require("lang.parser")
local Scopes = require("lang.scopes")
local Types = require("lang.types")

local record Programs
  --- The result of checking one source.
  record Run
    program: Declarations.Program
    --- Checker errors, excluding unused names, because small test programs often leave names unused.
    errors: {Codes.Error}
    --- Unused-name errors (`unused_*`, `unread`).
    unused: {Codes.Error}
    result: Check.Checked
    chunk: Ast.Chunk
    scoped: Scopes.Scoped
    lowered: Declarations.Lowered
    --- Error codes from earlier stages: the parser, scope builder and lowering.
    before: {string}
    --- Results of checking each required module from `modules` (as passed to [`Programs.runner`]), keyed by name.
    required?: {string: Run}
    --- Which [`Programs.run`] call made this Run, counted from one. Nil for a Run with its own program
    --- ([`Programs.runner`], [`Programs.standard`], [`Programs.session`]).
    mut turn?: integer
  end

  --- The standard library declarations: the globals a program may use, as a declaration file.
  library: string

  --- Checks `source` as module `t`, after lowering the library, `declared`, and `modules`. `declared` holds
  --- declaration files (`.d.tl`), lowered first. `modules` holds required modules by name, each lowered after the
  --- modules it requires.
  ---
  --- The process lowers the library once and reuses one program across calls. Each call removes the previous call's
  --- modules with [`Declarations.forget`] before lowering its own. A [`Run`] is therefore valid only until the next
  --- call: after that, its types refer to forgotten declarations, and [`Programs.codes`], [`Programs.var`] and
  --- [`Programs.lua`] raise on it. Do not read its fields after the next call either. To keep two runs at once, check
  --- each with [`Programs.runner`].
  run: function(source: string, modules?: {string: string}, declared?: {string: string}): Run

  --- Returns a checker with the [`Programs.run`] library lowered once. The returned function checks `source` as
  --- `module` (default `t`), after lowering declaration files in `declared` and required `modules`. Each source is
  --- its own module, so give them distinct names.
  runner: function(): function(source: string, module?: string, modules?: {string: string}, declared?: {string: string}): Run

  --- Checks `source` as the module `t` against the declarations the tree's checks read: `prelude`, the text of
  --- lang/prelude.d.tl, and `stdlib`, the text of lang/stdlib.d.tl.
  standard: function(prelude: string, stdlib: string, source: string, modules?: {string: string}): Run

  --- Returns a checker with the [`Programs.standard`] declarations lowered once. The returned function checks
  --- `source` as `module` (default `t`) after its required `modules`. Each source is its own module, so give them
  --- distinct names. A program that declares a global exposes it to the next check; the translated programs do not.
  session: function(prelude: string, stdlib: string): function(source: string, module?: string, modules?: {string: string}): Run

  --- Returns parser, scope-builder and lowering error codes from `prelude` and `stdlib` (in that order), each as
  --- `<file>: <code>`. Returns an empty list when the declarations have no errors. Checking a program against them
  --- does not surface these errors, because an error in a global's declaration is not an error in the program.
  declared: function(prelude: string, stdlib: string): {string}

  --- Returns the lowered declarations of `prelude` and `stdlib`, one line per item sorted by name, so edits to either
  --- file show in a diff. Lists each global with its kind, each of its fields and methods with its type, and each
  --- value a global binds.
  dump: function(prelude: string, stdlib: string): string

  --- Returns the Lua generated for `run`, which the checker accepted.
  lua: function(run: Run): string

  --- Returns the error codes of `run` in order, separated by spaces.
  codes: function(run: Run): string

  --- A `__fact` callback. Called with the value of a narrowed read, what the checker concluded about it
  --- ([`lang.fact_wraps`]) and the read's location. Returns the value, or raises if the conclusion does not hold.
  type FactHook = function(v: any, taken: string, place: string, strings?: {string}, classes?: {any}, tag?: string,
                           tags?: {string} | string, at?: string): any

  --- The result of running a checked program.
  record Execution
    run: Run
    --- Whether the checker accepted the program (allowing only `unchecked_*` errors for untyped values) and ran it.
    mut ran: boolean
    --- The Lua that ran, or "".
    mut lua: string
    --- What the program printed, one string per `print` call with arguments separated by tabs.
    printed: mut {string}
    --- The error the run raised, or nil: a nil operand, a `fact violated` or an `assert` that failed.
    mut fault: string?
  end

  --- Checks `source`, and if the checker accepts it, generates Lua and runs it while collecting `print` output. A
  --- `require` of a module in `modules` runs that module's generated Lua once.
  ---
  --- When `facts` is true, every read of a narrowed place ([`Check.Checked.narrowed`]) is wrapped in a runtime check
  --- of what the checker concluded: that the value is none of the excluded kinds, is a member of the enum or class,
  --- or matches the members a tag distinguishes. A failed check raises `fact violated: <place> is ...`.
  ---
  --- When `kind_only` is true, `v is E` on an enum emits a kind test like the fork does, to show that the checks
  --- catch what that lets through. `hook` overrides this module's `__fact` handler (for example, to run
  --- [`internal.build.test_worker`]'s `install_checks` on test programs). When `anyway` is true, programs the checker
  --- refuses (except syntax errors) still run, showing the fault the refusal prevents.
  execute: function(source: string, facts: boolean, modules?: {string: string}, kind_only?: boolean, hook?: FactHook,
                    anyway?: boolean): Execution

  --- Returns the type of the first variable named `name`.
  var: function(run: Run, name: string): Types.Type

  --- Returns the checker error codes for `source`, which must have no parser, scope or lowering errors.
  codes_of: function(source: string): string

  --- Checks that `source` has no error.
  accepted: function(source: string)

  --- Checks that the type of the variable `name` of `source` is shown as `display`.
  typed: function(source: string, name: string, display: string)

  --- Checks that `source` is accepted, runs, and prints `want` (joined by commas).
  stands: function(source: string, want: string)

  --- Checks that `source` is refused with exactly `codes`.
  refused: function(source: string, codes: string)

  --- Checks that `source` has no parser, scope or lowering errors and produces exactly `codes` (space-separated).
  --- Also checks that the message of the first error contains `msg` and its fix contains `fix`, where each is given.
  says: function(source: string, codes: string, msg?: string, fix?: string)

  --- Returns the type of the last variable named `name` after checking `source`, which must be accepted.
  type_of: function(source: string, name: string): string
end

Programs.library = [[
do
  global record string
    upper: function(string): string
    lower: function(string): string
    len: function(string): integer
    rep: function(string, integer, p3?: string): string
    reverse: function(string): string
    byte: function(string, p2?: integer, p3?: integer): integer...
    char: function(...: integer): string
    sub: function(string, integer, p3?: integer): string
    format: function(string, ...: any): string
    find: function(string, string, p3?: integer, p4?: boolean): integer?, integer?, string...
    gsub: function(string, string, string, p4?: integer): string, integer
    gsub: function(string, string, function(string): string, p4?: integer): string, integer
    gsub: function(string, string, {string: string}, p4?: integer): string, integer
    gsub: function(string, string, {integer: string}, p4?: integer): string, integer
    match: function(string, string, p3?: integer): string...
    gmatch: function(string, string, p3?: integer): function(): string...
    pack: function(string, ...: any): string
    unpack: function(string, string, p3?: integer): any...
    packsize: function(string): integer
  end
  global record Matcher
    find: function(string, string): integer
  end
  global record Opts
    n: integer
  end
  global record Over
    put: function(Opts, p2?: integer): integer
    put: function(string, p2?: integer): integer
  end
  global record More
    run: function(function(string, string): string)
    run: function(function(string): string)
    run: function(function(): string)
  end
  global record Fewer
    run: function(function(string): string)
    run: function(function(string, string): string)
  end
  global record coroutine
    close: function(Coroutine): (true) | (false, any)
    create: function(function()): Coroutine
    create: function<R>(function(): R): Coroutine
    create: function(function(): any...): Coroutine
    resume: function(Coroutine): (true, any...) | (false, any)
    running: function(): (Coroutine, boolean)
    enum Status
      "suspended"
      "running"
      "normal"
      "dead"
    end
    status: function(Coroutine): Status
    wrap: function(function()): function(): any...
    wrap: function<R>(function(): R): function(): any...
    wrap: function(function(): any...): function(): any...
    yield: function(...: any)
  end

  global record Coroutine
    userdata
  end
  global record table
    insert: function<A>(mut {A}, integer, A)
    insert: function<A>(mut {A}, A)
    concat: function({string}, p2?: string): string
    unpack: function<A>({A}, p2?: integer, p3?: integer): A?...
    remove: function<A>(mut {A}, p2?: integer): A?
    sort: function<A is Ordered>(mut {A}, ? function(A, A): boolean)
    sort: function<A>(mut {A}, function(A, A): boolean)
  end
  global record math
    max: function<N is Numeric>(N, ...: N): N
    min: function<N is Numeric>(N, ...: N): N
    tointeger: function(any): integer?
  end
  local record Lib
    print: function(...: any)
    tostring: function(any): string
    rawlen: function({any:any}): integer
    next: function<K is Key, V>(t: {K:V}, index?: K): (K?, V?)
    rawget: function(t: any, index: any): any
    select: function(integer, ...: any): any...
    tonumber: function(any): number?
    tonumber: function(any, integer): integer?
    ipairs: function<A>({A}): (function({A}, integer): (integer, A), {A}, integer)
    pairs: function<K is Key, V>({K: V}): (function({K: V}, p2?: K): (K, V), {K: V}, K)
    assert: function<A>(A?): A
    assert: function<A, B>(A?, B, ...: any): (A, B, any...)
    must: function<A>(A?): A
    must: function<A, B>(A?, B, ...: any): (A, B, any...)
    error: function(p1?: any): never
    require: function(string): any
    pcall: function((function())): (true) | (false, any)
    pcall: function<R1>((function(): R1)): (true, R1) | (false, any)
    pcall: function<R1, R2>((function(): (R1, R2))): (true, R1, R2) | (false, any)
    pcall: function<A1>((function(A1)), A1): (true) | (false, any)
    pcall: function<A1, R1>((function(A1): R1), A1): (true, R1) | (false, any)
    pcall: function<A1, R1, R2>((function(A1): (R1, R2)), A1): (true, R1, R2) | (false, any)
    pcall: function<A1, A2>((function(A1, A2)), A1, A2): (true) | (false, any)
    pcall: function<A1, A2, R1>((function(A1, A2): R1), A1, A2): (true, R1) | (false, any)
    pcall: function<A1, A2, R1, R2>((function(A1, A2): (R1, R2)), A1, A2): (true, R1, R2) | (false, any)
    pcall: function<A1, A2, A3>((function(A1, A2, A3)), A1, A2, A3): (true) | (false, any)
    pcall: function<A1, A2, A3, R1>((function(A1, A2, A3): R1), A1, A2, A3): (true, R1) | (false, any)
    pcall: function<A1, A2, A3, R1, R2>((function(A1, A2, A3): (R1, R2)), A1, A2, A3): (true, R1, R2) | (false, any)
    pcall: function<R>((function(): R...)): (true, R...) | (false, any)
    pcall: function<A1, R>((function(A1): R...), A1): (true, R...) | (false, any)
    pcall: function<A1, A2, R>((function(A1, A2): R...), A1, A2): (true, R...) | (false, any)
    pcall: function<A1, A2, A3, R>((function(A1, A2, A3): R...), A1, A2, A3): (true, R...) | (false, any)
    xpcall: function<H>((function()), (function(any): H)): (true) | (false, H | string)
    xpcall: function<R1, H>((function(): R1), (function(any): H)): (true, R1) | (false, H | string)
    xpcall: function<R1, R2, H>((function(): (R1, R2)), (function(any): H)): (true, R1, R2) | (false, H | string)
    xpcall: function<A1, H>((function(A1)), (function(any): H), A1): (true) | (false, H | string)
    xpcall: function<A1, R1, H>((function(A1): R1), (function(any): H), A1): (true, R1) | (false, H | string)
    xpcall: function<A1, R1, R2, H>((function(A1): (R1, R2)), (function(any): H), A1): (true, R1, R2) | (false, H | string)
    xpcall: function<A1, A2, H>((function(A1, A2)), (function(any): H), A1, A2): (true) | (false, H | string)
    xpcall: function<A1, A2, R1, H>((function(A1, A2): R1), (function(any): H), A1, A2): (true, R1) | (false, H | string)
    xpcall: function<A1, A2, R1, R2, H>((function(A1, A2): (R1, R2)), (function(any): H), A1, A2): (true, R1, R2) | (false, H | string)
    xpcall: function<R, H>((function(): R...), (function(any): H)): (true, R...) | (false, H | string)
    xpcall: function<A1, R, H>((function(A1): R...), (function(any): H), A1): (true, R...) | (false, H | string)
    xpcall: function<A1, A2, R, H>((function(A1, A2): R...), (function(any): H), A1, A2): (true, R...) | (false, H | string)
    enum Type
      "nil" "boolean" "number" "string" "table" "function" "thread" "userdata"
    end
    type: function(any): Type
    setmetatable: function<A>(A, any): A
  end
  global print <const> = Lib.print
  global tostring <const> = Lib.tostring
  global select <const> = Lib.select
  global rawlen <const> = Lib.rawlen
  global next <const> = Lib.next
  global rawget <const> = Lib.rawget
  global tonumber <const> = Lib.tonumber
  global ipairs <const> = Lib.ipairs
  global pairs <const> = Lib.pairs
  global assert <const> = Lib.assert
  global must <const> = Lib.must
  global error <const> = Lib.error
  global require <const> = Lib.require
  global pcall <const> = Lib.pcall
  global xpcall <const> = Lib.xpcall
  global type <const> = Lib.type
  global setmetatable <const> = Lib.setmetatable
end
]]

--- Returns the dialect for a required module's `source`: `"decl"` for C binding declarations (`--- @kind binding`),
--- otherwise `"tl"`.
local function dialect_of(source: string): Ast.Dialect
  return if source:find("--- @kind binding", 1, true) ~= nil then "decl" else "tl" end
end

--- Lowers `source` as `module` in `program`. `parsed` holds a parse of `source` when the caller already has one. A
--- module named `cmd.<name>.main` (a program's main) or `lone` is an entry point ([`Declarations.Input.entry`]), as a
--- build marks a file it runs.
local function lower(program: Declarations.Program, module: string, source: string, dialect: Ast.Dialect,
                     globals: {string: Scopes.Global}, required?: {string: Programs.Run}, read?: Parser.Parsed): Programs.Run
  local name = module .. (if dialect == "decl" then ".d.tl" else ".tl" end)
  local parsed = read or Parser.parse(Lexer.lex(source, name), name, dialect)
  local scoped = Scopes.build(parsed.chunk, name, globals)
  -- Lines with a checker marker, as passed by the build ([`Declarations.Input.held`]).
  local held: mut {integer: boolean} = {}
  local y = 1
  for line in (source .. "\n"):gmatch("([^\n]*)\n") do
    if line:find(" -- checked: ", 1, true) ~= nil then held[y] = true end
    y = y + 1
  end
  local input: Declarations.Input = {
    module = module, filename = name, chunk = parsed.chunk, scoped = scoped, dialect = dialect, held = held,
    entry = module:match("^cmd%.[^.]+%.main$") ~= nil or module == "lone",
  }
  local lowered = program:lower(input)
  local before: mut {string} = {}
  for _, e in ipairs(parsed.errors) do
    before[#before + 1] = e.code
  end
  for _, e in ipairs(scoped.errors) do
    before[#before + 1] = e.code
  end
  for _, e in ipairs(lowered.errors) do
    before[#before + 1] = e.code
  end
  local result: Check.Checked = { errors = {}, vars = {}, literals = {}, spreads = {}, map_spreads = {}, tags = {}, receivers = {}, narrowed = {}, boundaries = {}, types = {}, callees = {} }
  if dialect == "tl" then
    result = Check.check(program, input, lowered)
  end
  local errors: mut {Codes.Error} = {}
  local unused: mut {Codes.Error} = {}
  for _, e in ipairs(result.errors) do
    if e.code == "unread" or tostring(e.code):find("^unused_") ~= nil then
      unused[#unused + 1] = e
    else
      errors[#errors + 1] = e
    end
  end
  return {
    program = program, errors = errors, unused = unused, result = result, chunk = parsed.chunk, scoped = scoped,
    lowered = lowered, before = before, required = required,
  }
end

--- Returns the keys of `named` in sorted order.
local function sorted_names<V>(named: {string: V}): {string}
  local names: mut {string} = {}
  for name in pairs(named) do
    names[#names + 1] = name
  end
  table.sort(names)
  return names
end

--- Returns the names of `sources` with each module after the modules it requires, and otherwise sorted by name.
local function in_order(sources: {string: string}): {string}
  local out: mut {string} = {}
  local seen: mut {string: boolean} = {}
  local function visit(name: string)
    local source = sources[name]
    if source == nil or seen[name] == true then return end
    seen[name] = true
    for line in source:gmatch("[^\n]+") do
      -- Ignore `require` calls inside comments.
      local other = line:match("^local [^\"]*require%(\"([%w_.]+)\"%)")
      if other ~= nil then visit(other) end
    end
    out[#out + 1] = name
  end
  for _, name in ipairs(sorted_names(sources)) do
    visit(name)
  end
  return out
end

--- Cached parse of [`Programs.library`]. Each runner lowers the library into its own program, and re-parsing it every
--- time is expensive. Nothing mutates the syntax tree.
local library_read: mut {Parser.Parsed} = {}

local function read_library(): Parser.Parsed
  local held = library_read[1]
  if held == nil then
    held = Parser.parse(Lexer.lex(Programs.library, "std.d.tl"), "std.d.tl", "decl")
    library_read[1] = held
  end
  return held
end

--- Returns a new program with the library lowered, and the globals it declares.
local function library_program(): Declarations.Program, {string: Scopes.Global}
  local program = Declarations.new()
  local library = read_library()
  local globals = Scopes.declared(library.chunk)
  local _ = lower(program, "std", Programs.library, "decl", {}, nil, library)
  return program, globals
end

function Programs.runner(): function(source: string, module?: string, modules?: {string: string}, declared?: {string: string}): Programs.Run
  local program, globals = library_program()
  return function(source: string, module?: string, modules?: {string: string}, declared?: {string: string}): Programs.Run
    local files = declared or {}
    for _, name in ipairs(sorted_names(files)) do
      local _ = lower(program, name, assert(files[name]), "decl", globals)
    end
    local sources = modules or {}
    local required: mut {string: Programs.Run} = {}
    for _, name in ipairs(in_order(sources)) do
      required[name] = lower(program, name, assert(sources[name]), dialect_of(assert(sources[name])), globals)
    end
    return lower(program, module or "t", source, "tl", globals, required)
  end
end

--- Shared state for [`Programs.run`]: the program with the library lowered, its declared globals, and the modules
--- from the previous call that the next call forgets.
local record Shared
  mut program: Declarations.Program?
  mut globals: {string: Scopes.Global}
  mut names: {string}
  --- The number of calls so far ([`Programs.Run.turn`]).
  mut turn: integer
end

local shared: Shared = { program = nil, globals = {}, names = {}, turn = 0 }

--- Raises if `run` is from an earlier [`Programs.run`] call whose declarations were forgotten.
local function current(run: Programs.Run)
  local turn = run.turn
  if turn ~= nil and turn ~= shared.turn then
    error("this Run is of an earlier call of Programs.run, whose declarations the next call forgot: " ..
        "check each source held at once with a Programs.runner()", 3)
  end
end

function Programs.run(source: string, modules?: {string: string}, declared?: {string: string}): Programs.Run
  local program = shared.program
  -- A module that declared a global cannot be forgotten: the next call starts a program afresh.
  if program ~= nil and #shared.names > 0 and not Declarations.forget(program, shared.names) then
    program = nil
  end
  -- From here, the previous call's [`Run`] refers to forgotten declarations, whether or not this call completes.
  shared.turn = shared.turn + 1
  if program == nil then
    program, shared.globals = library_program()
    shared.program = program
  end
  local globals = shared.globals
  -- Record each name before lowering so the next call forgets every lowered module even if this call raises partway.
  local names: mut {string} = {}
  shared.names = names
  local files = declared or {}
  for _, name in ipairs(sorted_names(files)) do
    names[#names + 1] = name
    local _ = lower(program, name, assert(files[name]), "decl", globals)
  end
  local sources = modules or {}
  local required: mut {string: Programs.Run} = {}
  for _, name in ipairs(in_order(sources)) do
    names[#names + 1] = name
    required[name] = lower(program, name, assert(sources[name]), dialect_of(assert(sources[name])), globals)
  end
  names[#names + 1] = "t"
  local ran = lower(program, "t", source, "tl", globals, required)
  ran.turn = shared.turn
  for _, other in pairs(required) do
    other.turn = shared.turn
  end
  return ran
end

--- Returns the program built from `prelude` and `stdlib`, their declared globals, and the [`Run`] from lowering each.
local function standard_program(prelude: string, stdlib: string):
    Declarations.Program, {string: Scopes.Global}, Programs.Run, Programs.Run
  local program = Declarations.new()
  local globals: mut {string: Scopes.Global} = {}
  local function add(file: string, text: string)
    for name, g in pairs(Scopes.declared(Parser.parse(Lexer.lex(text, file), file, "decl").chunk)) do
      globals[name] = g
    end
  end
  add("lang/prelude.d.tl", prelude)
  add("lang/stdlib.d.tl", stdlib)
  local first = lower(program, "checker.prelude", prelude, "decl", {})
  local second = lower(program, "checker.stdlib", stdlib, "decl", globals)
  return program, globals, first, second
end

function Programs.session(prelude: string, stdlib: string): function(source: string, module?: string, modules?: {string: string}): Programs.Run
  local program, globals, _, _ = standard_program(prelude, stdlib)
  return function(source: string, module?: string, modules?: {string: string}): Programs.Run
    local sources = modules or {}
    for _, name in ipairs(in_order(sources)) do
      local _ = lower(program, name, assert(sources[name]), dialect_of(assert(sources[name])), globals)
    end
    return lower(program, module or "t", source, "tl", globals)
  end
end

function Programs.declared(prelude: string, stdlib: string): {string}
  local _, _, first, second = standard_program(prelude, stdlib)
  local out: mut {string} = {}
  for _, code in ipairs(first.before) do
    out[#out + 1] = "lang/prelude.d.tl: " .. code
  end
  for _, code in ipairs(second.before) do
    out[#out + 1] = "lang/stdlib.d.tl: " .. code
  end
  return out
end

function Programs.dump(prelude: string, stdlib: string): string
  local program, _, _, _ = standard_program(prelude, stdlib)
  local text = ""
  for _, name in ipairs(sorted_names(program.globals)) do
    local decl = assert(program.globals[name]).decl
    if decl == nil then
      text = text .. "global " .. name .. " none\n"
    else
      text = text .. "global " .. name .. " " .. decl.kind .. "\n"
      local body = decl.body
      if body ~= nil then
        for _, f in ipairs(body.fields) do
          text = text .. "  field " .. f.name .. ": " .. Types.display(f.type) .. "\n"
        end
        for _, m in ipairs(body.methods) do
          text = text .. "  method " .. m.name .. ": " .. Types.display(m.type) .. "\n"
        end
      end
    end
  end
  for _, name in ipairs(sorted_names(program.values)) do
    for _, t in ipairs(assert(program.values[name])) do
      text = text .. "value " .. name .. ": " .. Types.display(t) .. "\n"
    end
  end
  return text
end

function Programs.standard(prelude: string, stdlib: string, source: string, modules?: {string: string}): Programs.Run
  return Programs.session(prelude, stdlib)(source, "t", modules)
end

--- Returns whether the checker accepted the program, allowing only errors for values it has no type for.
local function taken(run: Programs.Run): boolean
  if #run.before > 0 then
    return false
  end
  for _, e in ipairs(run.errors) do
    if not tostring(e.code):find("^unchecked_") then
      return false
    end
  end
  return true
end

--- Returns the comma-separated values in `text`.
local function words_of(text: string): {string}
  local out: mut {string} = {}
  for word in text:gmatch("[^,]+") do
    out[#out + 1] = word
  end
  return out
end

--- Default `__fact` handler for [`Programs.execute`]. Raises `fact violated: ...` when the checker's conclusion does
--- not hold for `v`.
local function own_fact(v: any, kinds: string, name: string, strings?: {string}, tables?: {any}, tag?: string,
                        tags?: {string} | string, _at?: string): any
  local kind = type(v)
  local function fails(why: string)
    error("fact violated: " .. name .. " is " .. why, 0)
  end
  for k in kinds:gmatch("[^,]+") do
    if k == kind then
      fails("a " .. kind .. ", the checker proved not " .. kinds)
    end
  end
  local function among(list: {any: any}, value: any): boolean
    for _, each in pairs(list) do
      if each == value then
        return true
      end
    end
    return false
  end
  if strings ~= nil and kind == "string" and not among(strings, v) then
    fails("the string " .. tostring(v) .. ", the checker proved one of " .. table.concat(strings, ","))
  end
  if v is {any: any} then
    if tables ~= nil and not among(tables, getmetatable(v)) then
      fails("a table of another class than the checker proved")
    end
    if tag == "" and tags is string then
      local found = false
      for _, field in ipairs(words_of(tags)) do
        found = found or v[field] ~= nil
      end
      if not found then
        fails("a table that has none of " .. tags .. ", the checker proved it has one")
      end
    elseif tag ~= nil and tags ~= nil then
      local field = v[tag]
      local listed = if tags is string then words_of(tags) else tags end
      if not among(listed, field) then
        fails("a table whose " .. tag .. " is " .. tostring(field) .. ", the checker proved one of " .. table.concat(listed, ","))
      end
    end
  end
  return v
end

--- The Lua of a checked program: the code generator's text, with the classes its literals make and the enums it tests.
-- `e!` calls the global `must`, which the program environment here does not hold because its overloads are not a
-- value to store. Each chunk defines `must` first, on its first line, so no line moves. It returns the value when it
-- is not nil, including `false`. Otherwise it raises the reason, as the core's `must` does.
local MUST <const> = "local must = function(...) local v, why = ... if select('#', ...) == 0 then " ..
  "error(\"bad argument #1 to 'must' (value expected)\", 2) elseif v == nil then " ..
  "error(why == nil and 'the value before `!` is nil' or why, 2) end return ... end "

local function generated(run: Programs.Run, wraps: {integer: string}, kind_only: boolean?): string
  local inputs = Codegen.inputs_of(run.result, run.lowered)
  if kind_only == true then
    local types: mut {integer: Types.Type} = {}
    for id, t in pairs(run.lowered.types) do
      types[id] = if (t.tag == "named") and t.decl.kind == "enum" then run.program.store.string else t end
    end
    inputs.types = types
  end
  -- A method call on a record's function reaches a record of the program by its name, and a record of a module by
  -- `require`.
  local receivers: mut {integer: string} = {}
  for id, decl in pairs(run.result.receivers) do
    receivers[id] = if decl.module == run.lowered.module then table.concat(decl.names, ".") else
      "require(" .. string.format("%q", decl.module) .. ")" end
  end
  inputs.wraps, inputs.receivers = wraps, receivers
  return Codegen.generate(run.chunk, run.scoped, inputs).text
end

function Programs.lua(run: Programs.Run): string
  current(run)
  return generated(run, {}, nil)
end

--- Puts `value`, of whatever type, in `env` under `name`.
local function put(env: mut {string: any}, name: string, value: any)
  env[name] = value
end

function Programs.execute(source: string, facts: boolean, modules?: {string: string}, kind_only?: boolean,
                          hook?: Programs.FactHook, anyway?: boolean): Programs.Execution
  local run = Programs.run(source, modules)
  local done: Programs.Execution = { run = run, ran = false, lua = "", printed = {}, fault = nil }
  if not taken(run) and not (anyway == true and #run.before == 0) then
    return done
  end
  local wraps: {integer: string} = {}
  if facts then
    wraps = FactWraps.of(run.result.narrowed, "t", run.chunk)
  end
  done.lua = generated(run, wraps, kind_only)
  -- What a program run here sees of the globals.
  local env: mut {string: any} = {}
  put(env, "assert", assert)
  put(env, "coroutine", coroutine)
  put(env, "error", error)
  put(env, "getmetatable", getmetatable)
  put(env, "ipairs", ipairs)
  put(env, "math", math)
  put(env, "next", next)
  put(env, "pairs", pairs)
  put(env, "pcall", pcall)
  put(env, "rawget", rawget)
  put(env, "rawlen", rawlen)
  put(env, "select", select)
  put(env, "setmetatable", setmetatable)
  put(env, "string", string)
  put(env, "table", table)
  put(env, "tonumber", tonumber)
  put(env, "tostring", tostring)
  put(env, "type", type)
  put(env, "xpcall", xpcall)
  put(env, "print", function(...: any)
    local parts: mut {string} = {}
    for i = 1, select("#", ...) do
      parts[i] = tostring((select(i, ...)))
    end
    local line = table.concat(parts, "\t")
    done.printed[#done.printed + 1] = line
  end)
  put(env, "__fact", hook or own_fact)
  local loaded: mut {string: any} = {}
  put(env, "require", function(name: string): any
    local held = loaded[name]
    if held ~= nil then
      return held
    end
    local module = (run.required or {})[name]
    if module == nil or not taken(module) then
      error("module '" .. name .. "' not found, or not taken by the checker", 2)
    end
    local module_chunk, module_why = Compiled.load(MUST .. generated(module, {}, kind_only), "=" .. name, env)
    if module_chunk == nil then
      error("the Lua of " .. name .. " does not load: " .. tostring(module_why), 2)
    end
    local value = module_chunk()
    loaded[name] = value
    return value
  end)
  local chunk, why = Compiled.load(MUST .. done.lua, "=t", env)
  if chunk == nil then
    done.fault = "the Lua does not load: " .. tostring(why)
    return done
  end
  local ok, err = pcall(chunk)
  done.ran = true
  if not ok then
    done.fault = tostring(err)
  end
  return done
end

function Programs.codes(run: Programs.Run): string
  current(run)
  local out: mut {string} = {}
  for _, e in ipairs(run.errors) do
    out[#out + 1] = e.code
  end
  return table.concat(out, " ")
end

function Programs.var(run: Programs.Run, name: string): Types.Type
  current(run)
  for _, v in ipairs(run.scoped.list) do
    if v.name == name then
      local t = run.result.vars[v.id]
      assert(t ~= nil, name .. " has no type")
      return t
    end
  end
  error("no variable " .. name)
end

function Programs.codes_of(source: string): string
  local r = Programs.run(source)
  assert(#r.before == 0, table.concat(r.before, " ") .. " in\n" .. source)
  return Programs.codes(r)
end

function Programs.accepted(source: string)
  local r = Programs.run(source)
  local first = r.errors[1]
  assert(#r.before == 0 and first == nil, table.concat(r.before, " ") .. (if first ~= nil then first.msg else "" end) ..
      " in\n" .. source)
end

function Programs.typed(source: string, name: string, display: string)
  local got = Programs.type_of(source, name)
  assert(got == display, name .. " is " .. got .. ", wanted " .. display)
end

function Programs.stands(source: string, want: string)
  local x = Programs.execute(source, true)
  assert(#x.run.before == 0, table.concat(x.run.before, " ") .. " in\n" .. source)
  assert(x.ran, Programs.codes(x.run) .. " in\n" .. source)
  assert(x.fault == nil, tostring(x.fault) .. " in\n" .. x.lua)
  assert(table.concat(x.printed, ",") == want, table.concat(x.printed, ",") .. ", wanted " .. want .. " in\n" .. source)
end

function Programs.refused(source: string, codes: string)
  local got = Programs.codes_of(source)
  assert(got == codes, "wanted " .. codes .. ", got " .. got .. " in\n" .. source)
end

function Programs.says(source: string, codes: string, msg?: string, fix?: string)
  local r = Programs.run(source)
  assert(#r.before == 0, table.concat(r.before, " ") .. " in\n" .. source)
  assert(Programs.codes(r) == codes, "wanted " .. codes .. ", got " .. Programs.codes(r) .. " in\n" .. source)
  local first = r.errors[1]
  if first == nil then
    return
  end
  if msg ~= nil then
    assert(first.msg:find(msg, 1, true) ~= nil, first.msg .. "\nwanted " .. msg)
  end
  if fix ~= nil then
    assert(first.fix:find(fix, 1, true) ~= nil, first.fix .. "\nwanted " .. fix)
  end
end

function Programs.type_of(source: string, name: string): string
  local r = Programs.run(source)
  assert(#r.before == 0 and Programs.codes(r) == "", table.concat(r.before, " ") .. Programs.codes(r) .. " in\n" .. source)
  local found: Types.Type? = nil
  for _, v in ipairs(r.scoped.list) do
    if v.name == name then
      found = r.result.vars[v.id] or found
    end
  end
  assert(found ~= nil, "no variable " .. name)
  return Types.display(found)
end

return Programs
