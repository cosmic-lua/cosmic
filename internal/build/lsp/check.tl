--- Checks a document for `cosmic lsp` ([`internal.build.lsp`]) in memory as a build checks the module, using the
--- editor's text, and publishes its diagnostics.
---
--- Published diagnostics include syntax and type errors from the checker, worded as a build words them
--- ([`lang.error_render`]), and the other checks a build refuses for a module:
---
--- - a `global`
--- - a test that returns a value
--- - an example that returns no value
--- - a [`Test.policy`] outside a test
--- - a `require` refused at its position or closing an import cycle ([`internal.build.lsp.graph`])
--- - in cosmic's own tree, its contracts and stub ([`internal.build.pipeline`]'s `review`)
---
--- A template is checked as a build checks it: first compiled ([`Template.compile`]), reporting any compile refusal
--- at the location it names, then its generated Teal is checked as a module. A build places errors from that Teal in
--- the generated Teal rather than the template, so they are published at the start of the template.
---
--- The text is checked after the build's rewrites ([`TreeProgram.splice`]), and each location is reported in the
--- document's own coordinates ([`Driver.placed`]). A `require` resolves from an open document first, then the working
--- database ([`internal.build.lsp.source`]), then the binary's own `cosmic.*` modules.
---
--- These documents publish nothing:
---
--- - A file a build does not read as a module ([`analysis_schema.is_module_file`]: files in a `testdata` directory or
---   a site's static files); even when open, `require` does not read it as a module.
--- - A file in a tree of its own inside cosmic's tree (`eval/`).
--- - A file that requires a module other than `cosmic.*` in a root that is not a project, where no build has found
---   modules ([`source.outside`], [`check.alone`]).
--- - A document that is not a file below the root (a file in another directory, an `untitled:` document, or
---   `<root>/../x.tl`), which no build at the root reads.
---
--- A new, unsaved file below the root that the stage does not list yet still belongs to the root. The next build that
--- stages the tree reads it, so it is checked as the module it will be.
---
--- A session checks every document in one program kept between checks ([`internal.build.lsp.held`]). Each check puts
--- the document's text into that program and updates each served module when its source changes. That way a check
--- lowers the standard library once and only the stubs the document reaches, not the whole project. If a document's
--- text, the modules it reads, its own listing, and the hints have not changed since its last check ([`Basis`]), it
--- republishes its previous diagnostics. Type queries ([`check.read`]) use that check's result, which is kept in
--- memory for the most recently queried documents ([`KEPT_AT_MOST`]) because it depends on the editor's unsaved text,
--- which the working database does not hold. When text being typed does not parse, completion reads the types of what
--- the parser recovers from it ([`check.probe`]).

local Ast = require("lang.ast")
local Declarations = require("lang.declarations")
local CodeText = require("internal.build.code_text")
local Driver = require("lang.driver")
local type Derivation = require("internal.build.syntax_derivation")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local Node = require("lang.syntax_node")
local Alone = require("lang.alone")
local type SourceParse = require("lang.source_parse")
local Sqlite = require("cosmic.sqlite")
local Template = require("cosmic.template")
local TreeProgram = require("lang.tree_program")
local analysis_schema = require("lang.analysis_schema")
local graph = require("internal.build.lsp.graph")
local held = require("internal.build.lsp.held")
local hover = require("internal.build.lsp.hover")
local importer = require("internal.build.importer")
local lines = require("internal.build.lsp.lines")
local plan = require("internal.build.lsp.plan")
local protocol = require("internal.build.lsp.protocol")
local source = require("internal.build.lsp.source")
local syntax_read = require("internal.build.lsp.syntax_read")

local record check
  --- A document the editor holds open.
  record Document
    uri: string
    mut text: string
    --- The name the checker knows the document by: its path below the root, or its absolute path or URI when it is
    --- not below the root.
    name: string
    --- True if the document is not a file below the root, which no build at the root reads.
    outside: boolean
    --- The SHA-256 of `text`, once asked for.
    mut hash: string?
    --- The last published diagnostics (each encoded) and their [`Basis`]. While the basis still matches, these
    --- diagnostics are republished without rechecking, whether or not the check result is still kept.
    mut published: {string}?
    mut published_basis: Basis?
    --- Modules required by the document's text at its last check, or nil before the first check.
    mut requires: {string}?
    --- Modules currently required by the document's text, scanned directly from the text for another document's check
    --- ([`reads_of`]), and the hash of the text scanned.
    mut scanned: {string}?
    mut scanned_hash: string?
    --- The parse of the document's text created by [`requires_of_open`] for an upcoming check. [`checked_of`]
    --- consumes it instead of parsing again, setting this field to nil.
    mut reading: SourceParse.Reading?
    --- The result of the document's last check, used for type queries ([`check.read`]) while its [`Basis`] still
    --- matches. It belongs to the session rather than the working database because the text comes from the editor,
    --- not a staged file. Only the most recently queried documents keep a result ([`KEPT_AT_MOST`]).
    mut kept: Kept?
    --- True if this document is a probe ([`check.probe`]). Checking a probe does not count toward any document's kept
    --- result.
    mut probe?: boolean
  end

  --- The inputs to a document check. The check result remains valid while every field is unchanged. It holds only the
  --- names of the modules read and a digest of their keys, so a document can keep a basis for its published
  --- diagnostics even when its check result is not kept.
  record Basis
    text: string
    --- The checker's `epoch` ([`Checker`]), which tracks changes not reflected in the served modules: open documents'
    --- imports and recreation of the program.
    epoch: integer
    --- What the stage lists the document as, and whether the tree is cosmic's own ([`listing_of`]).
    listing: string
    --- The databases used to look up names for message hints ([`hints_key`]).
    hints: string
    --- The names of the modules the document reads, sorted: the modules it requires and those they require, in turn
    --- ([`reads_of`]).
    reads: {string}
    --- The SHA-256 of the key ([`source.key`]) of each of `reads`, in order ([`digest_of`]).
    digest: string
  end

  --- A document's check result and the basis it was checked against.
  record Kept
    basis: Basis
    checked: Checked
  end

  --- The result of checking a document: the refusals from the checker and the build, each with its location in the
  --- document.
  record Checked
    refusals: {plan.Refusal}
    --- True if the reported locations are in a template's Teal rather than the document's own text.
    generated: boolean
    --- The program's result for the module, including the types of its nodes, or nil if nothing was checked.
    outcome: Driver.Outcome?
    --- The program that produced `outcome`, or nil when `outcome` is nil. A later check in the session starts a new
    --- program ([`Driver.Build.replace`]), and the declarations named by `outcome`'s types (such as a type's statics
    --- and store) live in the program that produced it.
    program: Declarations.Program?
  end

  --- The check result for a document, used for queries about the types of its nodes
  --- ([`internal.build.lsp.definition`], [`internal.build.lsp.completion`]).
  record Reading
    --- The program's result for the document's module: its tree, scopes, and the type of each node. It belongs to the
    --- document ([`Document`]'s `kept`) and outlives checks of other documents.
    outcome: Driver.Outcome
    --- The program that produced `outcome` ([`Checked`]'s `program`).
    program: Declarations.Program
  end

  --- The databases used to look up names for message hints, and whether each is read as the public standard library.
  record Hinted
    databases: {Sqlite.Handle}
    public: {boolean}
  end

  --- One session's checker.
  record Checker
    root: string
    source: source.View
    --- The standard library declarations carried by the tool, used by the checker alongside the document.
    mut options: Alone.Options?
    --- The program used for the session's checks ([`internal.build.lsp.held`]), created on the first check.
    mut program: held.Program?
    --- Source key ([`source.key`]) for each project module served to the checker, keyed by module name, or "" if the
    --- module was not found.
    mut served: mut {string:string}
    --- The number of times state outside the served modules changed. It increments when an open document's imports
    --- change (which may open or close an import cycle through another open document), when the stage finds a
    --- project, or when the program is recreated. A kept result is also keyed by the modules it reads ([`Basis`]'s
    --- `reads`), so a change to a module it does not read does not invalidate it.
    mut epoch: integer
    --- The message reported to every document when the stage last staged nothing ([`source.banner`]), or "" when it
    --- did. Changing it increments `epoch`, so a kept publish is recomputed when a refusal starts, changes or clears.
    mut banner: string
    --- The documents with a kept result, least recently queried first ([`KEPT_AT_MOST`]).
    recent: mut {Document}
    --- The open documents, by name.
    open: mut {string:Document}
    --- The document from the last probe, kept so a probe of the same text reuses its kept result.
    mut probed: Document?
    --- Returns the databases that a message's hint searches for a name.
    hints: function(): Hinted
    --- True if a check since the last call to [`check.moved`] found a document requiring different modules than
    --- before. An import cycle through another open document may have opened or closed.
    mut graph_moved: boolean
    --- The number of times each document was checked, by name, including checks served from its last check. Read by
    --- tests.
    checks: mut {string:integer}
    --- The number of times each document actually ran a check, by name. Counts the checks in [`Checker`]'s `checks`
    --- that were not served from a kept result ([`Document`]'s `kept`). Read by tests.
    ran: mut {string:integer}
  end
end

local type Checker = check.Checker
local type Document = check.Document
local type Checked = check.Checked
local type Basis = check.Basis

--- Returns `checker`'s hints in the form the importer expects.
local function importer_hints(checker: Checker): importer.Hints
  return function(): {Sqlite.Handle}, {boolean}
    local hinted = checker.hints()
    return hinted.databases, hinted.public
  end
end

--- Returns a checker for the tree at `root`, initialized on its first check.
function check.new(root: string, err: function(line: string), hints: function(): check.Hinted,
                   carried?: string, store?: {Sqlite.Handle}): Checker
  local view = source.new(root, err, carried, store)
  return {
    root = root,
    source = view,
    options = nil,
    program = nil,
    served = {},
    epoch = 0,
    banner = "",
    recent = {},
    probed = nil,
    open = {},
    hints = hints,
    graph_moved = false,
    checks = {},
    ran = {},
  }
end

--- Returns a document for `text` at `uri` named `name`. If `outside` is true, the document is not a file under the
--- root.
function check.document(uri: string, name: string, text: string, outside?: boolean): Document
  return { uri = uri, text = text, name = name, outside = outside == true, hash = nil, published = nil,
    published_basis = nil, requires = nil, scanned = nil, scanned_hash = nil, reading = nil,
    kept = nil }
end

--- Returns true if `document` is not a module file read by a build at the root ([`analysis_schema.is_module_file`]),
--- or is not a file under the root.
local function unread(document: Document): boolean
  return document.outside or not analysis_schema.is_module_file(document.name)
end

--- Sets `document`'s text to `text`.
function check.set_text(document: Document, text: string)
  document.text = text
  document.hash = nil
end

--- Registers `document` as readable by `require` if it is a module that a build at the root reads ([`unread`]).
function check.opened(checker: Checker, document: Document)
  if not unread(document) then checker.open[document.name] = document end
end

--- Returns the SHA-256 hash of `document`'s text.
local function hash_of(document: Document): string
  local hash = document.hash
  if hash == nil then
    hash = Hash.hex_sha256(document.text)
    document.hash = hash
  end
  return hash
end

--- Returns true if closing `document`, when open as a module readable by `require`, changes what the open documents
--- require. This happens when `document` required different modules than its staged file.
function check.regraphs(checker: Checker, document: Document): boolean
  if checker.open[document.name] ~= document then return false end
  local listed = source.module(checker.source, document.name)
  if listed == nil then return false end
  local staged = checker.source.requires[listed.source_hash] or {}
  return table.concat(document.requires or staged, "\0") ~= table.concat(staged, "\0")
end

--- The maximum number of documents that keep a check result at once. The least recently queried documents drop theirs
--- ([`bounded`]). Each kept result holds the whole [`Declarations.Program`] of its check. A larger cap holds more
--- programs per session. A smaller cap rechecks documents the user returns to, which also happens when sweeping more
--- open documents than the cap. A dropped document still publishes its previous result if nothing it read changed
--- ([`Document`]'s `published_basis`), so only a query about its types rechecks it.
local KEPT_AT_MOST <const> = 8

--- Drops the kept result for `document` and removes it from the recently queried list.
local function forget(checker: Checker, document: Document)
  document.kept = nil
  for n, other in ipairs(checker.recent) do
    if other == document then
      table.remove(checker.recent, n)
      return
    end
  end
end

--- Marks `document` as the most recently queried document, and drops the least recently queried document's kept
--- result while more than [`KEPT_AT_MOST`] documents hold a result.
local function bounded(checker: Checker, document: Document)
  -- A probe does not take a slot from open documents.
  if document.probe == true then return end
  for n, other in ipairs(checker.recent) do
    if other == document then
      table.remove(checker.recent, n)
      break
    end
  end
  table.insert(checker.recent, document)
  while #checker.recent > KEPT_AT_MOST do forget(checker, assert(checker.recent[1])) end
end

--- Removes `document` from the modules readable by `require`. If its text differed from the staged file, the served
--- modules are dropped at the next check ([`source.refresh`]), and its dependents are rechecked if what it serves
--- changed ([`internal.build.lsp.dependents`]). If it required different modules than the staged file, an import
--- cycle may have opened or closed, so every other open document must be rechecked ([`check.moved`]).
function check.closed(checker: Checker, document: Document)
  forget(checker, document)
  -- Drop any probe kept for this document.
  local probed = checker.probed
  if probed ~= nil and probed.name == document.name then checker.probed = nil end
  if checker.open[document.name] ~= document then return end
  local regraphs = check.regraphs(checker, document)
  checker.open[document.name] = nil
  source.release(checker.source, document.name)
  local listed = source.module(checker.source, document.name)
  if regraphs then
    checker.graph_moved = true
    checker.epoch = checker.epoch + 1
  elseif listed ~= nil and hash_of(document) ~= listed.source_hash then
    checker.epoch = checker.epoch + 1
  end
end

--- Marks the tree to be restaged before the next check because files changed on disk.
function check.stale(checker: Checker)
  source.stale(checker.source)
end

--- Returns true if a check since the last call found a document requiring different modules than before
--- ([`Checker`]'s `graph_moved`). When true, every other open document must be rechecked.
function check.moved(checker: Checker): boolean
  local moved = checker.graph_moved
  checker.graph_moved = false
  return moved
end

--- Releases what `checker` holds open.
function check.close(checker: Checker)
  checker.program = nil
  checker.probed = nil
  source.close(checker.source)
end

--- Returns a [`source.Open`] reader for the open documents.
function check.open_files(checker: Checker): source.Open
  return function(file: string): source.Text?
    local document = checker.open[file]
    if document == nil then return nil end
    return { text = document.text, hash = hash_of(document) }
  end
end

--- The maximum number of changed modules ([`source.key`]) updated in place in the session's program. If more modules
--- change, the program is recreated, which costs about as much as updating that many.
local PUT_AT_MOST <const> = 12

--- Updates the session's program to match what is currently served ([`source.key`]). Each changed module is put into
--- the program again ([`held.put`]); if the program cannot be updated (`dead` of [`held.Program`]), it is recreated
--- at the next check. Already-checked documents are rechecked if a module they read changed ([`Basis`]'s `reads`).
local function refresh_program(checker: Checker)
  local open = check.open_files(checker)
  local moved = 0
  for name, key in pairs(checker.served) do
    if source.key(checker.source, name, open) ~= key then moved = moved + 1 end
  end
  if moved == 0 then return end
  local program = checker.program
  if program == nil then
    checker.served = {}
    return
  end
  if moved > PUT_AT_MOST then
    program.dead = true
    return
  end
  -- Putting a module serves it and updates an existing key in `served`, so nothing is added to the table during
  -- iteration.
  for name, key in pairs(checker.served) do
    if source.key(checker.source, name, open) ~= key then
      local focus = program.slot.focus
      if focus ~= nil and focus.module == name then
        checker.served[name] = source.key(checker.source, name, open)
      else
        local served = program.serve(name)
        if served == nil then
          program.dead = true
        else
          held.put(program, served)
        end
      end
    end
  end
end

--- Returns what each other open document required at its last check, by name.
local function opened_requires(checker: Checker, document: Document): {string:{string}}
  local out: mut {string:{string}} = {}
  for name, other in pairs(checker.open) do
    local requires = other.requires
    if other ~= document and requires ~= nil then out[name] = requires end
  end
  return out
end

--- Records what `document` currently requires, and marks the graph as moved if that differs from its last check (or
--- from the staged file on its first check). If `derivable` is true (its text parses and is not a template's Teal),
--- the required modules come from the rows of its text ([`source.requires_of`]); otherwise, they come from the names
--- in `sites`.
local function remember(checker: Checker, document: Document, sites: {plan.Site}, derivable: boolean,
                        parsed?: Ast.Chunk, known?: Derivation.Known)
  local names: {string} = {}
  local listed = source.module(checker.source, document.name)
  local rows: {string}? = nil
  if listed ~= nil and derivable then
    rows = source.requires_of(checker.source, listed, document.text, hash_of(document), parsed, known)
  end
  if rows ~= nil then
    names = rows
  else
    local read: mut {string} = {}
    for _, site in ipairs(sites) do
      read[#read + 1] = site.name
    end
    names = read
  end
  local before: {string} = {}
  local had = document.requires
  if had ~= nil then
    before = had
  elseif listed ~= nil then
    before = checker.source.requires[listed.source_hash] or before
  end
  if table.concat(before, "\0") ~= table.concat(names, "\0") then
    checker.graph_moved = true
    checker.epoch = checker.epoch + 1
  end
  document.requires = names
end

--- Returns the options for the session's program, using the standard library declarations carried by the tool (built
--- from the tree itself in cosmic's own tree). In a project, every error causes a refusal; in cosmic's own tree,
--- every error not held by a marker does. A marker that holds no error is reported at the marker once nothing else is
--- refused. A marker in a file that allows no markers is reported only by `cosmic check`
--- ([`internal.build.marked_files`]).
local function options_of(checker: Checker): Alone.Options
  local own = source.standing(checker.source).own
  local reused = checker.options
  if reused ~= nil and (reused.project ~= true) == own then return reused end
  local carried, trouble = Alone.options()
  if carried == nil then error(trouble, 0) end
  local made: Alone.Options = { globals = carried.globals, types = carried.types, standard = nil,
    project = if own then nil else true end }
  checker.options = made
  return made
end

--- Returns a loader that serves modules named by `require` to the session's program, other than the document being
--- checked. It serves an open document or the working database's stub ([`source.served`]), or the binary's own
--- `cosmic.*` modules. Modules listed by the stage are never checked here; `require` only reads their types.
local function serve_of(checker: Checker): function(module: string): Driver.Source?
  local open = check.open_files(checker)
  local carried = Alone.carried()
  -- A project file with the same name as a language module is never loaded by `require`, as in a build
  -- ([`Driver.reserved`]).
  local library = TreeProgram.library_modules(options_of(checker).globals)
  return function(module: string): Driver.Source?
    local listed = checker.source.modules[module]
    if listed == nil or library[module] == true then
      local standard = carried(module)
      if standard == nil then checker.served[module] = "" end
      return standard
    end
    local found = source.served(checker.source, module, open)
    if found == nil then
      checker.served[module] = source.key(checker.source, module, open)
      return nil
    end
    checker.served[module] = found.key
    local dialect: Ast.Dialect = "tl"
    if analysis_schema.is_declaration(listed.kind) then dialect = "decl" end
    return Driver.source(module, listed.file, found.text, dialect, listed.kind == "test")
  end
end

--- Returns true if `program` last checked a document not listed by the stage and is now checking a different module
--- `path`. Because nothing serves that unlisted document once another is checked, a `require` of it must not find it.
local function left_unlisted(checker: Checker, program: held.Program, path: string): boolean
  local focus = program.slot.focus
  return focus ~= nil and focus.module ~= path and checker.source.modules[focus.module] == nil
end

--- Returns the session's program, creating it on the first check and recreating it if it lost a module (`dead` of
--- [`held.Program`]). Recreating the program serves its modules again. `path` is the module of the document to check.
local function program_of(checker: Checker, path: string): held.Program
  local program = checker.program
  if program ~= nil and (program.dead or program.options ~= options_of(checker) or left_unlisted(checker, program, path)) then
    program = nil
    checker.served = {}
    checker.epoch = checker.epoch + 1
  end
  if program == nil then
    program = held.new(options_of(checker), serve_of(checker), function(name: string, file: string): {string}
      return graph.meant(checker.source, file, name, check.open_files(checker))
    end)
    checker.program = program
  end
  return program
end

--- Returns the session's program with `document` loaded as module `path`, using `text` and its `parse` result.
local function program_with(checker: Checker, document: Document, path: string, kind: string, text: string,
                            parse: SourceParse.Reading): held.Program
  local program = program_of(checker, path)
  local dialect: Ast.Dialect = "tl"
  if document.name:match("%.d%.tl$") ~= nil then dialect = "decl" end
  local given = Driver.source(path, document.name, text, dialect, kind == "test")
  if held.document(program, given, parse) == nil then
    -- The program lost the previous document's module; a new program holds none of its old state.
    program = program_of(checker, path)
    assert(held.document(program, given, parse), "the checker's program has no module " .. path)
  end
  return program
end

--- Checks `document` in the session's program ([`program_of`]) as a build does. A build does not check text that
--- fails to parse or has non-type refusals. A probe ([`check.probe`]) queries the types of such text, so it skips
--- those refusals and checks as far as the parser recovered.
local function checked_of(checker: Checker, document: Document): Checked
  local generated = document.name:match("%.tmpl$") ~= nil
  local text = document.text
  local kept = document.reading
  document.reading = nil
  -- A document named by a stage refusal gets only that refusal on its first line ([`source.refusal`]). Every other
  -- document gets the stage banner before its own check findings. Files the build does not read get no stage message,
  -- because the refusal does not apply to them: fixtures under `testdata/` ([`lang.tree_program.skipped`]), and (not
  -- checked here at all) non-module files such as static assets and files outside the root ([`unread`]).
  local told = source.refusal(checker.source, document.name, text)
  local banner = source.banner(checker.source)
  local function with_banner(found: {plan.Refusal}): {plan.Refusal}
    if banner == nil or told ~= nil or TreeProgram.skipped(document.name) then return found end
    local out: mut {plan.Refusal} = { { line = 1, column = 1, message = banner } }
    for _, each in ipairs(found) do
      out[#out + 1] = each
    end
    return out
  end
  if generated then
    local compiled, trouble = Template.compile(document.text, document.name, { dialects = nil })
    if compiled == nil then
      return { refusals = with_banner({ plan.refusal_of(tostring(trouble)) }), generated = false,
        outcome = nil, program = nil }
    end
    text = compiled
  end
  --- Returns the check result.
  local function checked(refusals: {plan.Refusal}, outcome?: Driver.Outcome, declarations?: Declarations.Program): Checked
    return { refusals = with_banner(refusals), generated = generated, outcome = outcome, program = declarations }
  end
  -- A file from a pair the stage refused, or a declaration that names no kind, reports that refusal on its first line
  -- regardless of its other contents.
  if told ~= nil then return checked({ plan.refusal_of(told) }) end
  local named = plan.named(document.name, text)
  local path, kind = named.path, named.kind
  local listed = source.module(checker.source, document.name)
  if listed ~= nil then path, kind = listed.path, listed.kind end
  local own_tree = source.standing(checker.source).own
  -- One parse of the text serves its requires, its plan and the program. The plan's rows are read from it before the
  -- program rebinds its names.
  local parse: SourceParse.Reading = if kept ~= nil and kept.text == text then kept else { text = text, parsed = Node.parsed(text, document.name) } end
  if document.probe == true then
    local probed = program_with(checker, document, path, kind, text, parse)
    -- An incomplete call has no return type of its own.
    local _, _ = TreeProgram.splice(probed.build, path, document.name, true)
    return checked({}, probed.build:result(path, true, true), probed.build.program)
  end
  local planned = syntax_read.plan_of(document.name, text, path, kind, own_tree, generated, parse)
  remember(checker, document, planned.requires, planned.parsed and not generated, planned.chunk, planned.known)
  --- Returns the refusals of `one` followed by those of `other`.
  local function joined(one: {plan.Refusal}, other: {plan.Refusal}): {plan.Refusal}
    local all: mut {plan.Refusal} = {}
    for _, refusals in ipairs({ one, other }) do
      for _, refusal in ipairs(refusals) do
        all[#all + 1] = refusal
      end
    end
    return all
  end
  local refusals = planned.refusals
  local subject = planned.plan
  if planned.halted and subject == nil then return checked(refusals) end
  -- Before checking any module, a build checks where every module's requires reach, except for declarations
  -- ([`plans.collect`]), and stops if any fail.
  if subject ~= nil and not analysis_schema.is_declaration(kind) then
    local placed = graph.refusals(checker.source, document.name, path, kind, planned.requires,
      opened_requires(checker, document), check.open_files(checker))
    if #placed > 0 then return checked(placed) end
  end
  if planned.halted then return checked(refusals) end
  -- Text that does not parse halts the plan, so `parse` succeeded here.
  local program = program_with(checker, document, path, kind, text, parse)
  local tally = checker.source.tally
  if text:find("record_of(", 1, true) ~= nil then tally.whole_splices = tally.whole_splices + 1 end
  local spliced, unresolved = TreeProgram.splice(program.build, path, document.name)
  if spliced == nil then
    return checked(joined(refusals, syntax_read.refusals_of({ unresolved })))
  end
  local function text_of(name: string): string?
    local listed_as = checker.source.modules[name]
    if listed_as == nil then return nil end
    return source.text_of(checker.source, listed_as.file, check.open_files(checker))
  end
  local reading = held.built(program, document.name, text, path, kind == "test", text_of)
  local compiled = syntax_read.generated(assert(subject), reading, importer_hints(checker), planned.requires,
    function(name: string): boolean return checker.source.modules[name] ~= nil end, text_of)
  return checked(joined(refusals, compiled.refusals), program.build:result(path, true), program.build.program)
end

--- What the stage lists `document` as, and whether the tree is cosmic's own: what a check reads of the document's own file
--- besides its text. "" for a file the stage lists none of.
local function listing_of(checker: Checker, document: Document): string
  local listed = source.module(checker.source, document.name)
  local own = if source.standing(checker.source).own then "own" else "other" end
  if listed == nil then return own end
  return table.concat({ own, listed.path, listed.kind, listed.file }, "\0")
end

--- Returns a key for the databases that a message's hint currently searches ([`importer_hints`]), combining each
--- handle's identity and the version it reads ([`hover.version`]). Reopening the databases on restage changes the
--- identity; writing a database in place under the same handle changes the version.
local function hints_key(checker: Checker): string
  local hinted = checker.hints()
  local parts: mut {string} = {}
  for n, handle in ipairs(hinted.databases) do
    parts[#parts + 1] = tostring(handle) .. (if hinted.public[n] == true then "+" else "-" end) .. hover.version(handle)
  end
  return table.concat(parts, "\0")
end

--- Returns the modules that the open document `other` currently requires in its text, not those from its last check
--- (which edits since then have not updated). A template is read as the Teal it compiles to. Text that does not parse
--- requires no modules, and its key changes once it parses; a probe ([`check.probe`]) requires what the parser
--- recovered. If `keep` is true, the parse made here is saved for the upcoming check of `other`
--- ([`check.Document.reading`]).
local function requires_of_open(other: Document, keep?: boolean): {string}
  local hash = hash_of(other)
  local scanned = other.scanned
  if scanned ~= nil and other.scanned_hash == hash then return scanned end
  local text = other.text
  if other.name:match("%.tmpl$") ~= nil then
    local compiled, _ = Template.compile(text, other.name, { dialects = nil })
    text = compiled or ""
  end
  local names: mut {string} = {}
  local parsed = Node.parsed(text, other.name)
  if keep == true then other.reading = { text = text, parsed = parsed } end
  if #parsed.errors == 0 or other.probe == true then
    for _, site in ipairs(Node.require_sites(parsed.chunk)) do
      names[#names + 1] = site.name
    end
  end
  other.scanned, other.scanned_hash = names, hash
  return names
end

--- Returns the sorted names of the modules `document` reads: the modules in `direct` (which `document` requires) and
--- those they require, from open documents or the stage ([`requires_of_open`]). A module the program already holds is
--- not served again, so the modules served in a check do not show everything the check read.
local function reads_of(checker: Checker, direct: {string}): {string}
  local reads: mut {string:boolean} = {}
  local pending: mut {string} = {}
  for _, name in ipairs(direct) do
    pending[#pending + 1] = name
  end
  while #pending > 0 do
    local name = assert(table.remove(pending))
    if reads[name] == nil then
      reads[name] = true
      local listed = checker.source.modules[name]
      if listed ~= nil then
        local opened = checker.open[listed.file]
        local requires: {string}? = nil
        if opened ~= nil then requires = requires_of_open(opened) end
        for _, further in ipairs(requires or checker.source.requires[listed.source_hash] or {}) do
          pending[#pending + 1] = further
        end
      end
    end
  end
  local names: mut {string} = {}
  for name in pairs(reads) do
    names[#names + 1] = name
  end
  table.sort(names)
  return names
end

--- Returns the digest of the current keys ([`source.key`]) for `names`, using "" for any name with no module.
local function digest_of(checker: Checker, names: {string}): string
  local open = check.open_files(checker)
  local keys: mut {string} = {}
  for _, name in ipairs(names) do
    keys[#keys + 1] = source.key(checker.source, name, open)
  end
  return Hash.hex_sha256(table.concat(keys, "\1"))
end

--- Returns the basis for the check just run on `document`. `hints` is the hints key ([`hints_key`]), and `reads` and
--- `digest` are the modules it reads and their digest ([`reads_of`], [`digest_of`]). All three are read before the
--- check, so a docs database or a module written during the check is seen as changed on the next request instead of
--- already read. The epoch and listing are read after the check, because the check may change them.
local function basis_of(checker: Checker, document: Document, hints: string, reads: {string}, digest: string): Basis
  return { text = document.text, epoch = checker.epoch, listing = listing_of(checker, document),
    hints = hints, reads = reads, digest = digest }
end

--- Returns true if a check of `document` made with `basis` still holds: none of its inputs have changed.
local function stands(checker: Checker, document: Document, basis: Basis): boolean
  if basis.text ~= document.text or basis.epoch ~= checker.epoch then return false end
  if basis.listing ~= listing_of(checker, document) or basis.hints ~= hints_key(checker) then
    return false
  end
  return basis.digest == digest_of(checker, basis.reads)
end

--- Returns the current check of `document`: the kept result if its basis still holds ([`stands`]), otherwise a new
--- check that is kept. A text that does not parse is kept too, with a nil outcome. Marks `document` as the most
--- recently used ([`bounded`]).
local function checked_now(checker: Checker, document: Document): Checked
  local kept = document.kept
  if kept ~= nil and stands(checker, document, kept.basis) then
    bounded(checker, document)
    return kept.checked
  end
  checker.ran[document.name] = (checker.ran[document.name] or 0) + 1
  local hints = hints_key(checker)
  -- What the text requires is what the check will find ([`requires_of_open`]).
  local reads = reads_of(checker, requires_of_open(document, true))
  local digest = digest_of(checker, reads)
  local checked = checked_of(checker, document)
  -- Record the basis after the check, which may advance the epoch (`remember`, [`program_of`]): the next request uses
  -- the same program.
  document.kept = { basis = basis_of(checker, document, hints, reads, digest), checked = checked }
  bounded(checker, document)
  return checked
end

--- Refreshes the stage from disk and returns true if documents can be checked against it, or false in a root with no
--- build. When a build starts in a root that had none, every open document is marked to be checked again against the
--- modules now found; only the check that detects the new build signals this.
local function staged(checker: Checker): boolean
  local outside = source.outside(checker.source)
  source.refresh(checker.source)
  local banner = source.banner(checker.source) or ""
  if banner ~= checker.banner then
    checker.banner = banner
    -- Every other open document shows the banner too, however this stage came about (a save, a change on disk, or a
    -- check that found the stage pending). Mark them to be checked again ([`check.moved`]).
    checker.graph_moved = true
    checker.epoch = checker.epoch + 1
  end
  if source.outside(checker.source) then return false end
  if outside then
    checker.graph_moved = true
    checker.epoch = checker.epoch + 1
  end
  return true
end

--- Returns true if `document` can be checked without a build using only the binary's own modules. That holds when its
--- text requires no other module by literal name (as a script does), or when it fails to lex (which its check
--- reports). `cosmic check` accepts such files without a build too. Templates return false because they name their
--- modules in their own way.
function check.alone(document: Document): boolean
  if document.name:match("%.tmpl$") ~= nil then return false end
  for _, name in ipairs(CodeText.requires(document.text, document.name) or {}) do
    if name:sub(1, 7) ~= "cosmic." then return false end
  end
  return true
end

--- Returns the encoded diagnostics for `document`, with positions counted in `encoding`'s units.
function check.diagnose(checker: Checker, document: Document, encoding: string): {string}
  local none: {string} = {}
  if unread(document) then
    document.published = none
    return none
  end
  if not staged(checker) and not check.alone(document) then
    document.published = none
    return none
  end
  refresh_program(checker)
  checker.checks[document.name] = (checker.checks[document.name] or 0) + 1
  local published = document.published
  local basis = document.published_basis
  if published ~= nil and basis ~= nil and stands(checker, document, basis) then
    return published
  end
  local checked = checked_now(checker, document)
  local text_lines = lines.lines_of(document.text)
  local starts = lines.checker_starts(document.text)
  local out: mut {string} = {}
  --- Returns `at` clamped to the document.
  local function document_byte(at: integer): integer
    -- An offset in a template's generated Teal does not map to a position in the template.
    if checked.generated then return 1 end
    return math.min(math.max(at, 1), #document.text + 1)
  end
  --- Appends the diagnostic for `refusal`, covering the span the checker gave or the word at its line and column if
  --- it gave no span.
  local function add(refusal: plan.Refusal)
    local line = math.min(math.max(refusal.line, 1), #starts)
    local given = refusal.offset
    local offset = document_byte(given or (assert(starts[line]) + math.max(refusal.column, 1) - 1))
    local stop = offset + math.max(#(document.text:match("^[%w_]+", offset) or ""), 1)
    local length = refusal.length
    if given ~= nil and length ~= nil and length > 0 and not checked.generated then
      stop = math.max(document_byte(given + length), offset + 1)
    end
    local related: {protocol.DiagnosticRelatedInformation}? = nil
    local other = refusal.other
    if other ~= nil and not checked.generated then
      local at = document_byte(other)
      local after = at + math.max(#(document.text:match("^[%w_]+", at) or ""), 1)
      local other_length = refusal.other_length
      if other_length ~= nil and other_length > 0 then
        after = math.max(document_byte(other + other_length), at + 1)
      end
      related = { {
        location = { uri = document.uri, range = protocol.range(lines.position(text_lines, at, encoding),
          lines.position(text_lines, after, encoding)) },
        message = "the other place this is about",
      } }
    end
    local diagnostic: protocol.Diagnostic = {
      range = protocol.range(lines.position(text_lines, offset, encoding), lines.position(text_lines, stop, encoding)),
      -- An error, because a build fails on each of these.
      severity = 1,
      source = "cosmic",
      message = refusal.message,
      code = refusal.code,
      relatedInformation = related,
    }
    table.insert(out, (assert(Json.encode_any(diagnostic))))
  end
  for _, refusal in ipairs(checked.refusals) do
    add(refusal)
  end
  document.published = out
  document.published_basis = assert(document.kept).basis
  return out
end

--- Returns the check reading for `document`, reusing the last check if the text and program still match
--- ([`check.diagnose`] runs the same check). Returns nil if nothing was read: for a file no build reads, a file that
--- needs a build when none is present, a template (whose positions are in its Teal), or text that does not parse or
--- has refused `require`s. The result outlives checks of other documents: replacing a module in the program
--- ([`Driver.Build.replace`]) creates a new program and leaves any earlier outcome unchanged.
function check.read(checker: Checker, document: Document): check.Reading?
  if unread(document) or document.name:match("%.tmpl$") ~= nil then return nil end
  if not staged(checker) and not check.alone(document) then return nil end
  refresh_program(checker)
  local checked = checked_now(checker, document)
  local found = checked.outcome
  local declarations = checked.program
  if found == nil or declarations == nil or checked.generated then return nil end
  return { outcome = found, program = declarations }
end

--- Returns the check reading for `text` when `document`'s own check read nothing ([`check.read`]), because text being
--- typed does not parse. `text` is the document's text with a name where the word is being typed, checked as far as
--- the parser recovers its tree. Returns nil if no build reads that text. The check uses its own unopened probe
--- document, so `document`'s last published diagnostics and kept result remain intact, and it does not take a slot
--- from kept document results ([`bounded`]). The last probe is kept so repeated probes of the same text, as an editor
--- asks again for each key typed or for an item's documentation, reuse its result. A probe does not count as a check
--- of `document`, and the program reads `document`'s text again at the next real check ([`held.document`]).
function check.probe(checker: Checker, document: Document, text: string): check.Reading?
  local probe = checker.probed
  if probe == nil or probe.name ~= document.name or probe.text ~= text then
    probe = check.document(document.uri, document.name, text, document.outside)
    probe.probe = true
    checker.probed = probe
  end
  local checks, ran = checker.checks[document.name], checker.ran[document.name]
  local reading = check.read(checker, probe)
  if checks == nil then
    checker.checks[document.name] = nil
  else
    checker.checks[document.name] = checks
  end
  if ran == nil then checker.ran[document.name] = nil else checker.ran[document.name] = ran end
  return reading
end

--- Returns the SHA-256 of `document`'s text.
function check.hash(document: Document): string
  return hash_of(document)
end

return check
