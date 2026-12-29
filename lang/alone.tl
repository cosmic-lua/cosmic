--- The checker over a text alone: a file, a chunk or a generated source that is no module of a staged tree, checked as a
--- module of its own against the standard library that the running binary carries, and written as Lua. What
--- [`cosmic.load`] checks with, and the tool where it builds no tree (`cosmic -e`, a file run alone, an agent's snippet). A tree is [`internal.build.pipeline`]'s.
---
--- The refusals are the ones a tree's build has: the checker's own, those of the build ([`lang.build_codes`]) and, where
--- they are asked for, the error-slot discipline ([`lang.syntax_contracts`]).
local CheckerDeclarations = require("lang.checker_declarations")
local Codes = require("lang.check_codes")
local CompileGrammar = require("lang.compile_grammar")
local Computes = require("lang.computes")
local ComputesList = require("lang.computes_list")
local Driver = require("lang.driver")
local ErrorRender = require("lang.error_render")
local LibraryNames = require("internal.cosmic.library_names")
local Markers = require("lang.markers")
local ProjectRefusals = require("lang.project_refusals")
local RecordSplices = require("lang.syntax_record_splices")
local Report = require("lang.syntax_report")
local Rewrite = require("lang.rewrite")
local SourceParse = require("lang.source_parse")
local StandardMeant = require("lang.standard_meant")
local Store = require("cosmic.store")
local SyntaxContracts = require("lang.syntax_contracts")
local TemplateLower = require("lang.template_lower")
local TreeProgram = require("lang.tree_program")
local library_record = require("lang.library_record")
local positions = require("lang.positions")
local standard_text = require("lang.standard_text")

-- A build lowers each [`Template.text`] of a literal before it checks the module ([`lang.template_lower`]).
Driver.lowering({ lower = TemplateLower.lower, takers = TemplateLower.takers })

local record Alone
  --- What a pipeline is made of besides the tree.
  record Options
    --- The standard library's declarations, which every module's globals are made of ([`lang.tree_program`]).
    globals: TreeProgram.Globals
    --- Whether the checker keeps the type of each node, which the readers of the type report need.
    mut types: boolean
    --- Gives the `cosmic.*` modules the tree does not hold, each its stub or its source: [`Alone.carried`] where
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
    --- discipline ([`lang.syntax_contracts`]). A run holds it to none, and so does a snippet, which no one calls.
    mut contracts?: boolean
    --- The modules of the working directory's tree that the checked text requires, by module, each its file and its
    --- text: what `standard` read of the tree ([`lang.chunk_requires`]), and so what the text is checked with and what runs
    --- with it. Their bodies are checked as the text's are, and their Lua written beside its own
    --- ([`Alone.Made.nearby`]). nil where `standard` reads only `cosmic.*` modules.
    mut nearby?: {string: Nearby}
    --- What a `require` of a name that `standard` has no module of may have meant, where the caller knows the tree's files.
    mut meant?: StandardMeant.Meant
  end

  --- A module of the working directory's tree, as [`Alone.Options.nearby`] holds it.
  record Nearby
    --- Its path from the tree's root, as its errors name it.
    file: string
    --- Its text, as it was read.
    text: string
    --- Whether the caller has its Lua from a check with this text and those of the modules it requires: it is read for
    --- its types alone, neither checked nor written again.
    written?: boolean
  end

  --- The options for a project outside cosmic's tree, whose globals are the declarations `texts` ([`Pipeline.options`] gives
  --- the ones the tool carries): no markers, so every error of the checker refuses.
  project: function(texts: CheckerDeclarations.Texts): Options

  --- The options for a source that is no tree's (a lone file, a generated source): the declarations the tool carries
  --- ([`lang.checker_declarations`]) and no markers. nil and why where the tool carries none.
  options: function(): Options?, string

  --- The Lua of the source `text`, which is the file `file`, checked as a module of its own that requires only what the
  --- binary carries ([`Alone.carried`]) and written for `options`: nil and every line the checker refuses it for. Nothing
  --- is pinned but what a lone source returns: with `declared_return`, it is held to a declaration as
  --- a tree holds a module's (`export_not_declared`), as for a file, whose entry point its tree would hold so; without, it
  --- is free, as for a chunk of `cosmic -e`, whose `return` is its exit code. The contracts are asked for by
  --- [`Alone.Options.contracts`]; the test tail and the record-field uses are the tree's compile alone.
  lone: function(file: string, text: string, options: Options, tests?: boolean, declared_return?: boolean): string?, string

  --- The modules the source `text`, the file `file`, requires by a literal name, in the order they stand (a type-only require
  --- among them): the syntax tree of the checker's parse of the text. nil and the refusal, in the checker's words,
  --- where the text does not parse.
  requires: function(file: string, text: string): {string}?, string

  --- What [`Alone.checked`] made of a source: its Lua, or the lines that refuse it: a problem each, or a count or a heading of them.
  record Made
    code: string?
    lines: {string}
    --- What each of `lines` tells, in their order: [`Alone.refused`] makes both.
    told: {Driver.Told}
    --- The Lua of each module of [`Alone.Options.nearby`] the text reached, by module, where none was refused, but for
    --- those the caller has ([`Alone.Nearby.written`]).
    nearby?: {string: string}
    --- Where it is refused: the rewrites of its errors that put each right with the meaning kept ([`lang.rewrite`]).
    edits?: {Rewrite.Edit}
    --- How many of the errors told past the syntax errors, of the text with those repaired, have a rewrite.
    later?: integer
    --- Where it is refused for names not declared that are each a module of cosmic's ([`Alone.implied`]): `{ name,
    --- module }` of each, in the order they first stand.
    implicit?: {{string}}
  end

  --- The refusal whose lines are those of `told`.
  refused: function(told: {Driver.Told}, edits?: {Rewrite.Edit}, implicit?: {{string}}): Made

  --- `made`, the refusal of `text` as the file `file`, made again where it is refused only for names that are the
  --- capitalized names of modules of cosmic's (`Csv` for [`cosmic.csv`], `Json`, `Fs`): the text is checked again with
  --- `local Csv = require("cosmic.csv")` before its first line (after a `#!` line, on the line after it), on that line,
  --- as if the program had written it, and what that makes is told as the text's own (the places of its messages, edits
  --- and problems on that line are moved back by what was added). `again` checks a
  --- text. A program that binds a name itself declares it, so it is never refused for it. Where the second check is
  --- refused too, its refusal is the answer, so one try tells all the faults and the names are not told twice.
  implied: function(made: Made, file: string, text: string, again: function(text: string): Made): Made

  --- `made`, the refusal of a text of the file `file` with `width` bytes put in after its first `lead`, which end the line
  --- before `y`, told as the refusal of the text without them: on line `y` the places of its messages, edits and problems
  --- are moved back by `width`. An edit within what was put in is left out, and a line about what was put in has no problem.
  moved_back: function(made: Made, file: string, y: integer, lead: integer, width: integer): Made

  --- The rewrites of the errors of `result` that put each right with the meaning kept ([`lang.rewrite`]), less those
  --- a marker of its text holds (`-- checked: concat_type`): the one path by which cosmic agent's run rewrites a refused
  --- snippet and `cosmic fix` a refused file. They are told at their places in the file ([`Driver.placed`]).
  edits: function(result: Driver.Outcome): {Rewrite.Edit}

  --- [`Alone.lone`] with the refusal as a line for each problem, for a caller that lists them.
  --- With `entry`, the source is an entry point: what it returns is called with the command line's words
  --- ([`Declarations.Input.entry`]).
  checked: function(file: string, text: string, options: Options, tests?: boolean, declared_return?: boolean,
    entry?: boolean): Made

  --- [`Alone.checked`] of each of `items`, `{ file, text }`, in one build: what each lowers of the standard
  --- library is lowered once for all, as it is for the files of a tree. Each result is the one its text alone has: a
  --- text that names [`LONE`], as the items' modules are named, is checked in a build of its own. The build holds every
  --- item until the last is checked.
  checked_each: function(items: {{string}}, options: Options, tests?: boolean, declared_return?: boolean,
    entry?: boolean): {Made}

  --- A checker that lives on: one build over the options it was made with, which checks one text after another as the
  --- module [`LONE`], each the file it was named, as [`Alone.checked`] checks one. What a text lowers of the
  --- standard library stays lowered for the next, so a text that requires what an earlier one did is checked without
  --- lowering it again ([`Driver.Build.replace`]). A text with calls to splice ([`lang.syntax_record_splices`]) is checked
  --- in a build of its own.
  record Kept
    --- [`Alone.checked`] of `text` in the kept build.
    --- With `plain`, a name not declared stays refused: no module of cosmic's is bound for it ([`Alone.implied`]).
    check: function(Kept, text: string, plain?: boolean): Made
    --- How many modules its build lowered so far, the texts' own among them: a text that requires only what an earlier
    --- one lowered adds one, its own.
    lowerings: function(Kept): integer
  end

  --- A [`Alone.Kept`] whose texts are each the file `file`, with `options`, `tests`, `declared_return` and `entry` as
  --- [`Alone.checked`] takes them.
  keeping: function(file: string, options: Options, tests?: boolean, declared_return?: boolean, entry?: boolean): Kept

  --- The `cosmic.*` modules of the running binary, each its stub or its source ([`lang.standard_text`]), a declaration
  --- ([`cosmic.sys`]) as one.
  carried: function(): Driver.Provider

  --- What a file checked alone is told of a `require` of the module `name` where the standard library keeps it to its
  --- directory ([`positions.kept`] over what the binary records, read once), and nil of any other: what
  --- [`ProjectRefusals.places`] takes, since no check of positions runs over a lone file.
  kept: function(name: string): positions.Kept?

  --- [`Alone.carried`] widened to every module of the running binary, the tool's own beside the standard library's
  --- ([`lang.standard_text`]'s `own`): what `cosmic -e` types its chunk against.
  carried_own: function(): Driver.Provider

  --- The refusals `found` of the build's own ([`lang.build_codes`]), whose places are those of the text `result`'s tree
  --- was read from, as they are told of the file `file`.
  filed: function(file: string, result: Driver.Outcome, found: {Driver.Problem}): {Driver.Told}

  --- What `result`, the outcome of the file `file`, is refused for where it says that it only computes and does more
  --- ([`lang.computes`]). `text_of` gives the text of a module beside it in its tree, nil of any other, which the
  --- running binary is asked for.
  overreach: function(file: string, result: Driver.Outcome, text_of: function(name: string): string?): {Driver.Told}
end

--- The module that a text checked alone is, a name that no file can have: a file of that name beside it is another module.
local LONE <const> = "lone text"

function Alone.project(texts: CheckerDeclarations.Texts): Alone.Options
  return {
    globals = TreeProgram.globals(texts.prelude, texts.stdlib),
    types = true, standard = nil, project = true,
  }
end

function Alone.options(): Alone.Options?, string
  local carried, why = CheckerDeclarations.carried()
  if carried == nil then
    return nil, "this tool carries no declarations of the standard library (" .. why ..
      "): boot the tree it was built from again (bin/zig build boot)"
  end
  return Alone.project(carried), ""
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

function Alone.carried(): Driver.Provider
  return Driver.standard(function(module: string): string?
    local found = standard_text.of(module)
    if found == nil then
      return withheld_or_absent(module)
    end
    return found.text
  end, declared)
end

--- A build over `entries` for `options`, as [`TreeProgram.index`] takes them.
local function build_of(entries: {{string}}, kinds: {string: string}, options: Alone.Options): Driver.Build
  local index = TreeProgram.index(entries, kinds)
  return TreeProgram.build(index, options.globals, options.types, nil, options.standard or Alone.carried(),
    StandardMeant.wrap(options.meant or TreeProgram.meant(index, options.project ~= true)), options.project)
end

--- What the binary records of the library as [`Alone.kept`] last read it; `read` once it has been asked.
local record Recorded
  mut read: boolean
  mut library: positions.Library?
end

local recorded: Recorded = { read = false, library = nil }

function Alone.kept(name: string): positions.Kept?
  if not recorded.read then
    recorded.library = library_record.read()
    recorded.read = true
  end
  return positions.kept(name, recorded.library)
end

function Alone.carried_own(): Driver.Provider
  return Driver.standard(function(module: string): string?
    local found = standard_text.own(module)
    if found == nil then
      return withheld_or_absent(module)
    end
    return found.text
  end, declared)
end

function Alone.filed(file: string, result: Driver.Outcome, found: {Driver.Problem}): {Driver.Told}
  local told: mut {Driver.Told} = {}
  for _, one in ipairs(found) do
    local problem = Driver.filed(result, one)
    told[#told + 1] = { text = ErrorRender.line(file, problem), file = file, problem = problem }
  end
  return told
end

function Alone.overreach(file: string, result: Driver.Outcome, text_of: function(name: string): string?): {Driver.Told}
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
  return Alone.filed(file, result, Computes.places(result.chunk, result.scoped, text, function(name: string): boolean
    return ComputesList.says(name, text_of(name) or standard_text.source(name))
  end, receivers))
end

function Alone.requires(file: string, text: string): {string}?, string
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
local function reached(nearby: {string: Alone.Nearby}, file: string, text: string): {string}
  local seen: mut {string: boolean} = {}
  local names: mut {string} = {}
  local pending: mut {{string}} = { { file, text } }
  while #pending > 0 do
    local item = assert(table.remove(pending))
    local required, _ = Alone.requires(assert(item[1]), assert(item[2]))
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

function Alone.edits(result: Driver.Outcome): {Rewrite.Edit}
  -- The codes of the bodies' findings each line's markers hold ([`lang.markers`]).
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
--- ([`Alone.moved_back`]), the other place it names to its words, and it has no place in the tree, which is of the longer
--- text.
local function problem_back(p: Driver.Problem, y: integer, lead: integer, width: integer): Driver.Problem?
  if p.offset > lead and p.offset <= lead + width then
    return nil
  end
  return { stage = p.stage, code = p.code, msg = words_back(p.msg, y, width), fix = words_back(p.fix, y, width),
    y = p.y, x = if p.y == y then p.x - width else p.x end, offset = if p.offset > lead then p.offset - width else p.offset end,
    length = p.length, removed = p.removed, argument = p.argument, module = p.module, named = p.named }
end

function Alone.refused(told: {Driver.Told}, edits?: {Rewrite.Edit}, implicit?: {{string}}): Alone.Made
  return { code = nil, lines = Driver.texts(told), told = told, edits = edits, implicit = implicit }
end

function Alone.moved_back(made: Alone.Made, file: string, y: integer, lead: integer, width: integer): Alone.Made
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
  return Alone.refused(told, edits)
end

local record Implying
  mut now: boolean
end
local implying: Implying = { now = false }

function Alone.implied(made: Alone.Made, file: string, text: string, again: function(text: string): Alone.Made):
    Alone.Made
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
  return Alone.moved_back(second, file, y, #lead, #prefix)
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
  for _, line in ipairs(Alone.filed(file, result, read.problems)) do
    told[#told + 1] = line
  end
  return told
end

--- What a build holding `module`, the file `file`, lowered made of it ([`Alone.Made`]), its calls resolved
--- ([`TreeProgram.splice`]).
local function alone_of(build: Driver.Build, module: string, file: string, options: Alone.Options,
                        declared_return?: boolean): Alone.Made
  local result = build:result(module, true)
  if result == nil then
    return Alone.refused({ { file = file, text = file .. ": the checker's build has no module " .. module } })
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
  local function beside(name: string): string?
    local near = options.nearby
    if near == nil or near[name] == nil then return nil end
    return near[name]!.text
  end
  -- A module of the tree the text reached is checked as the text is, and its errors told under its own file, ahead of
  -- the text's, which can follow from them.
  local near_code: mut {string: string} = {}
  local near_names = reached(options.nearby or {}, file, result.text)
  for _, name in ipairs(near_names) do
    if options.nearby![name]!.written == true then continue end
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
        for _, line in ipairs(Alone.overreach(near_file, near, beside)) do
          told[#told + 1] = line
        end
        if options.project == true then
          for _, line in ipairs(Alone.filed(near_file, near, ProjectRefusals.places(near.chunk, near.scoped, Alone.kept))) do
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
  for _, line in ipairs(build:held(result, false, { checked = allowed, scoped = redeclared })) do
    told[#told + 1] = line
  end
  if not result.broken then
    if options.project == true then
      for _, line in ipairs(Alone.filed(file, result, ProjectRefusals.places(result.chunk, result.scoped, Alone.kept))) do
        told[#told + 1] = line
      end
    end
    if options.contracts == true then
      for _, line in ipairs(breaches_alone(build, result, file)) do
        told[#told + 1] = line
      end
    end
    for _, line in ipairs(Alone.overreach(file, result, beside)) do
      told[#told + 1] = line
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
    return Alone.refused(told, Alone.edits(result), if #implicit > 0 then implicit else nil end)
  end
  -- A file alone keeps an import it reads as a type only: nothing serves the module it names.
  local emitted = CompileGrammar.emit(build, result, false, true)
  if emitted.code == nil then
    return Alone.refused({ { file = file, text = file .. ": the generator wrote no Lua: " .. emitted.trouble } })
  end
  return { code = emitted.code, lines = {}, told = {}, nearby = if #near_names > 0 then near_code else nil end }
end

--- `made` of `text` as the file `file`, with what `again` makes of the text once its syntax errors are repaired
--- ([`SourceParse.repaired`]) told under them, as the tree's compile tells it.
local function past_syntax(made: Alone.Made, file: string, text: string,
                           again: function(text: string): Alone.Made): Alone.Made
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
local function splice_nearby(build: Driver.Build, module: string, nearby: {string: Alone.Nearby}): Driver.Told?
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

function Alone.checked_each(items: {{string}}, options: Alone.Options, tests?: boolean,
                            declared_return?: boolean, entry_point?: boolean): {Alone.Made}
  -- Each a module of its own. A text that names [`LONE`] could require another item's module, which alone it could not,
  -- so it is checked in a build of its own.
  local entries: mut {{string}} = {}
  local kinds: mut {string: string} = {}
  local kind = if tests == true then "test" elseif entry_point == true then "entry" else "main" end
  local apart: mut {integer: Alone.Made} = {}
  for i, item in ipairs(items) do
    local file, text = assert(item[1]), assert(item[2])
    if #items > 1 and text:find(LONE, 1, true) ~= nil then
      apart[i] = assert(Alone.checked_each({ { file, text } }, options, tests, declared_return, entry_point)[1])
    else
      local name = if #entries == 0 then LONE else LONE .. tostring(#entries + 1) end
      entries[#entries + 1] = { file, text, name }
      kinds[file] = kind
    end
  end
  if #entries == 0 then
    local all: mut {Alone.Made} = {}
    for i = 1, #items do
      all[#all + 1] = assert(apart[i])
    end
    return all
  end
  local build = build_of(entries, kinds, options)
  local refused: mut {integer: Alone.Made} = {}
  local lowered: mut {string} = {}
  for i, entry in ipairs(entries) do
    -- The calls of [`Shape.record_of`] are resolved in the text the checker reads, as the tree's compile does.
    local near = options.nearby
    local near_trouble = if near ~= nil then splice_nearby(build, assert(entry[3]), near) else nil end
    local spliced, spec_trouble = TreeProgram.splice(build, assert(entry[3]), assert(entry[1]))
    if near_trouble ~= nil then
      refused[i] = Alone.refused({ near_trouble })
    elseif spliced == nil then
      refused[i] = Alone.refused({ spec_trouble })
    else
      lowered[#lowered + 1] = assert(entry[3])
    end
  end
  build:lower(lowered)
  local out: mut {Alone.Made} = {}
  local at = 1
  for i = 1, #items do
    local made = apart[i]
    if made == nil then
      local entry = assert(entries[at])
      local file, text = assert(entry[1]), assert(entry[2])
      made = refused[at] or alone_of(build, assert(entry[3]), file, options, declared_return)
      if options.lax == true then
        made = Alone.implied(made, file, text, function(again: string): Alone.Made
          return Alone.checked(file, again, options, tests, declared_return, entry_point)
        end)
      end
      made = past_syntax(made, file, text, function(again: string): Alone.Made
        return Alone.checked(file, again, options, tests, declared_return, entry_point)
      end)
      at = at + 1
    end
    out[#out + 1] = made
  end
  return out
end

function Alone.checked(file: string, text: string, options: Alone.Options, tests?: boolean,
                       declared_return?: boolean, entry?: boolean): Alone.Made
  return assert(Alone.checked_each({ { file, text } }, options, tests, declared_return, entry)[1])
end

function Alone.keeping(file: string, options: Alone.Options, tests?: boolean, declared_return?: boolean,
                       entry?: boolean): Alone.Kept
  local kind = if tests == true then "test" elseif entry == true then "entry" else "main" end
  local built: Driver.Build? = nil
  local function check(text: string): Alone.Made
    if RecordSplices.mentions(text) then
      return Alone.checked(file, text, options, tests, declared_return, entry)
    end
    local b = built
    if b == nil then
      b = build_of({ { file, text, LONE } }, { [file] = kind }, options)
      built = b
    elseif b:replace(LONE, text) == nil then
      return Alone.refused({ { file = file, text = file .. ": the kept build has no module " .. LONE } })
    end
    local build = b
    local near = options.nearby
    local near_trouble = if near ~= nil then splice_nearby(build, LONE, near) else nil end
    if near_trouble ~= nil then
      return Alone.refused({ near_trouble })
    end
    local spliced, spec_trouble = TreeProgram.splice(build, LONE, file)
    if spliced == nil then
      return Alone.refused({ spec_trouble })
    end
    build:lower({ LONE })
    return alone_of(build, LONE, file, options, declared_return)
  end
  return {
    lowerings = function(_self: Alone.Kept): integer
      local b = built
      return if b == nil then 0 else b.timing.lowerings end
    end,
    check = function(_self: Alone.Kept, text: string, plain?: boolean): Alone.Made
      if plain == true then return past_syntax(check(text), file, text, check) end
      if options.lax ~= true then return past_syntax(check(text), file, text, check) end
      -- A text with calls to splice is checked alone, which binds what it implies already.
      -- TODO: a text with calls to splice is checked in a new build each time. The kept build could take it, here and in
      -- `check`: [`TreeProgram.splice`] leaves no second build behind.
      if RecordSplices.mentions(text) then return check(text) end
      return past_syntax(Alone.implied(check(text), file, text, check), file, text, function(again: string): Alone.Made
        return Alone.implied(check(again), file, again, check)
      end)
    end,
  }
end

function Alone.lone(file: string, text: string, options: Alone.Options, tests?: boolean,
                    declared_return?: boolean): string?, string
  -- A file is run, and so is an entry point; a chunk is not called.
  local made = Alone.checked(file, text, options, tests, declared_return, declared_return)
  if made.code == nil then
    return nil, table.concat(made.lines, "\n")
  end
  return made.code, ""
end

return Alone
