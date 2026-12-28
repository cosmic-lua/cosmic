--- Reads a project's modules for `cosmic lsp` ([`internal.build.lsp`]) from two places: the workspace root's working
--- database (`build.db` in its build directory, [`internal.build.paths`]), as a build reads them, and the open
--- documents whose text the editor sends over the protocol. When a text lacks derived rows from the current analyzer
--- (an edited open document, or a file whose rows belong to another analyzer), this module derives them into a
--- private in-memory database that only this process reads ([`source.places`]). No unsaved text or scratch row is
--- written to `build.db` (only the build's own staging of files on disk writes to it), so nothing a `cosmic test`
--- holds `build.db` for waits on the session, and no build sees unsaved text.
---
--- The build's own staging ([`rebuild.stage`]: [`work.stage`], then [`importer.derive`]) updates the database from
--- the files on disk. It runs before the first check and when the editor reports that files changed on disk (a save
--- or a watched file), and at no other time. Nothing here reads a project file, lists a directory or stats a path, so
--- a file changed on disk without notice from the editor is read as it was staged. A module is what the `inputs` view
--- lists (a declaration ahead of a source with the same import path, a directory's `init.tl`, or a template's Teal),
--- and an open document stands in for its file. A name that the database does not list is not found, whatever is
--- open. The binary's own `cosmic.*` modules come from the checker ([`internal.build.lsp.check`]), and the tool's
--- database that carries them also records where each declares its types and members ([`source.places`]), which a
--- project's database does not list. A root that is not a project ([`rebuild.stage`]) is never staged, because a
--- lookup never starts a tree of its own: a build would find its modules, and this module finds none, so nothing is
--- checked there ([`source.outside`]). Each refresh checks again whether a build was started there, looking only at
--- the build directory's own files ([`rebuild.started`]), and the first refresh that finds one stages the tree.
---
--- Staging also determines whether the root is cosmic's own tree and where its build directory is, so nothing else
--- here inspects the root. The database is the file in the build directory. A run that finds its schema stale
--- recreates the file ([`work.open`]), and a handle to the old file would keep reading it forever. Each refresh
--- compares the file at the path with the file the handle reads, and reopens it when they differ.
---
--- A module is served as its stub ([`internal.build.syntax_stub`]) if it has one, as cosmic serves its standard
--- library. The checker reads a fraction of it, and the stub types a `require` of the module the same as its source
--- does. A body cannot declare past its module, because a build refuses a function or field added to a record that
--- the module does not declare (`field_unknown`), so a dependent never lacks a field that the build would give it. A
--- file's stub is the `stubs` row for its `source_hash` derived by staging, as long as the database's rows belong to
--- the running analyzer: the analyzer that this session's stage recorded in the `meta` row `analyzer`, or before any
--- stage, the binary's ([`importer.analyzer_identity`]). Otherwise, and for an open document, the stub is the `stubs`
--- row derived in the scratch database ([`source.places`]) once per text, or generated from the text if there is no
--- scratch row. Another run may re-derive the rows with another analyzer at any time, so the `analyzer` row is read
--- again at every refresh, and a served module's key records which of the two it was served as ([`source.key`]).
---
--- Reading waits on no lock. The database is in write-ahead mode ([`work.open`]), so the read handle reads the last
--- commit immediately while another run holds the write lock for minutes (for example, a `cosmic test` compiling).
--- Staging is a write and does not wait for another run either ([`rebuild.stage`]). If another run holds the write
--- lock, the session reports this, skips staging, and serves from the last committed tree; that other run stages the
--- same tree and its commit updates the database. The session stages again at its next check. If the database has
--- another tool's schema, the session neither stages nor reads it, reports this, and finds no modules in it until a
--- run of this tool recreates it (found by a stage, or when the file is recreated under the session). The session
--- also reports and finds no modules in a database last staged by other code ([`work.other_code`]), such as a newer
--- or older tool, until this tool's code stages it again. Which code staged the database is read again at every
--- refresh, as the analyzer is.

local AnalysisSchema = require("lang.analysis_schema")
local Ast = require("lang.ast")
local Declarations = require("lang.declarations")
local Fs = require("cosmic.fs")
local GenSyscalls = require("internal.build.gen_syscalls")
local Hash = require("cosmic.hash")
local Derivation = require("internal.build.syntax_derivation")
local LibraryNames = require("internal.cosmic.library_names")
local Driver = require("lang.driver")
local Node = require("lang.syntax_node")
local Places = require("internal.build.syntax_places")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local Template = require("cosmic.template")
local TreeProgram = require("lang.tree_program")
local build_paths = require("internal.build.paths")
local importer = require("internal.build.importer")
local rebuild = require("internal.build.rebuild")
local type tree = require("internal.build.tree")
local syntax_read = require("internal.build.lsp.syntax_read")
local work = require("internal.build.work")
-- Declares what text this module reads ([`internal.build.code_walk`]'s `markers`): all.
local _ = require("internal.build.reads.all")

local record source
  --- A module as the working database lists it (the `inputs` view).
  record Module
    path: string
    file: string
    kind: string
    source_hash: string
    --- Where the source comes from: `tree` for a staged file, else the kind of generator that made it from `file`
    --- (`syscalls`, `doctest`, `template`).
    origin: string
  end

  --- The module data served to the checker: the file name the checker reads the module under, the text (its stub, a
  --- template's Teal, or its source), and a key for what the module was served from, which matches again exactly when
  --- the text would be the same ([`source.key`]).
  record Served
    file: string
    text: string
    key: string
  end

  --- Counts of how modules were served and what the session did to read them, used by tests to verify which paths
  --- were taken.
  record Tally
    --- Served as the stub the stage derived (its `stubs` row).
    mut database_stubs: integer
    --- Served as a stub made in this process, of an open document or of
    --- a source whose `stubs` rows are not the running analyzer's.
    mut made_stubs: integer
    --- Served as its source: a declaration, or a module that has no stub.
    mut sources: integer
    --- Served as a template's Teal.
    mut templates: integer
    --- Documents whose [`Shape.record_of`] calls were found in the whole
    --- text.
    mut whole_splices: integer
    --- Stages run, and times the database was found recreated and reopened.
    mut stages: integer
    mut reopened: integer
    --- Texts derived into the scratch database ([`source.places`]): an open document that differs from the staged
    --- file, or a file whose rows are not the running analyzer's. A text that does not parse is counted for the
    --- places of its recovered tree; a text whose rows fail to write is not.
    mut derived: integer
    --- Completions of a module's members read from the `members` rows ([`source.members`]), and from the checker's
    --- declarations of its stub when there are no rows.
    mut member_rows: integer
    mut member_declarations: integer
    --- Of the stubs counted in `made_stubs`, how many were read from the scratch database's `stubs` row for an open
    --- document's text. `scratch_requires` counts how many times an open document's `requires` were read from its
    --- `requires` rows in the scratch database ([`source.requires_of`]) instead of being made from its text.
    mut scratch_stubs: integer
    mut scratch_requires: integer
    --- Times a module's text was read from the database for a request for its places ([`source.places`]). An open
    --- document's text is already held, and a place on an ASCII line (`plain`) does not need the text.
    mut texts_read: integer
    --- Texts derived from a parse and analysis that the check already produced ([`source.requires_of`]), without
    --- redoing them.
    mut shared_parses: integer
  end

  --- A module's text as stored in its file, rather than as served to the checker (a stub or a template's Teal). Used
  --- when locating a place in the module for a person ([`internal.build.lsp.definition`]).
  record Written
    --- The module's file, below the root.
    file: string
    text: string
  end

  --- Where a name is declared in a module's text: the 1-based line, the column, and the length in bytes, using the
  --- checker's coordinates ([`lang.lexer`]'s `y` and `x`).
  record Spot
    line: integer
    column: integer
    length: integer
    --- True if the protocol's character is the column minus one ([`internal.build.syntax_places`]'s `plain`). When
    --- true, the module text is not needed to put the place in the protocol's units.
    plain: boolean
  end

  --- Declaration places for a module's types and their members, indexed by dotted symbol
  --- ([`internal.build.syntax_places`]), together with the file and text they come from.
  record Placed
    --- The module's file, below the root.
    file: string
    --- Returns the module text the places come from, reading it once on first call, or nil if it cannot be read.
    text: function(): string?
    --- The first place of each symbol.
    spots: {string:Spot}
    --- The SHA-256 of the text as hex if the module is the binary's own ([`source.places`]) and `file` is not below
    --- any root ([`source.extracted`]). Nil for a module of the root.
    carried?: string
  end

  --- One member of a declared type from the `members` rows ([`internal.build.syntax_members`]), with that symbol's
  --- documentation from the `docs` rows.
  record MemberRow
    name: string
    --- "field", "method", "function" or "value".
    kind: string
    --- "instance", "value" or "both".
    scope: string
    --- The type as written, "" for an enum's value.
    type: string
    doc: string
  end

  --- A type from the `members` rows: its kind ("record", "class", "interface" or "enum"), the interfaces it lists as
  --- written, and its members in row order.
  record MemberOwner
    kind: string
    supers: {string}
    members: {MemberRow}
  end

  --- The types a text declares, by dotted symbol ([`internal.build.syntax_places`]).
  type Members = {string:MemberOwner}

  --- The `members` of a binary's module, paired with the SHA-256 of the text they were derived from.
  record CarriedRows
    hash: string
    rows: Members
  end

  --- An open document's text, and its SHA-256.
  record Text
    text: string
    hash: string
  end

  --- Returns the open document for `file` below the root, or nil if that file is not open.
  type Open = function(file: string): Text?

  --- One session's view of the database.
  record View
    root: string
    --- The `built_from` value the tool carries. Defaults to the binary's ([`tree.standing`]).
    carried: string?
    --- The databases used to read the binary's own modules, with the tool's own database last. Defaults to
    --- [`Store.databases`] when nil.
    store: {Sqlite.Handle}?
    --- A read handle on `build.db`, nil until there is one to read, and
    --- the device and inode of the file it reads.
    mut db: Sqlite.Handle?
    mut identity: string
    --- The database's path, once a stage has found the build directory.
    mut working: string?
    --- What the last stage found for the root, or nil before the first stage.
    mut where: rebuild.Where?
    --- Each module by its import path, and by its file.
    mut modules: {string:Module}
    mut files: {string:Module}
    --- What each source requires, by its `source_hash` (the `requires`
    --- rows), in order.
    mut requires: {string:{string}}
    --- Whether the `stubs` rows belong to the running analyzer, and the analyzer recorded by this session's last
    --- stage (nil before any stage).
    mut stubs: boolean
    mut analyzer: string?
    --- Why the last stage staged nothing, or "" if it staged. A document in a pair the stage refused gets this
    --- message ([`source.refusal`]).
    mut trouble: string
    --- True if `trouble` is the tree's own refusal (what the derive found in the sources) rather than a host error. A
    --- stage that could not run (database could not be opened, read or written) reports that separately
    --- ([`source.banner`]).
    mut refusing: boolean
    --- Whether a stage has staged the tree in this session, so that the modules are the tree as it was then ([`source.banner`]).
    mut staged_once: boolean
    --- Whether the tree is yet to be staged: before the first check, or
    --- since a stage that found the database busy.
    mut pending: boolean
    --- Whether the session has said the database is busy, since it last
    --- staged.
    mut told_busy: boolean
    --- The stub made here for each text, indexed by SHA-256, or "" for a text with no stub.
    mut made: mut {string:string}
    --- The places read for the binary's own modules ([`source.places`]), indexed by module, each for its `carried`
    --- hash. Holds at most `MADE_HELD` entries; all are cleared when another would exceed `MADE_HELD`.
    mut carried_held: mut {string:Placed}
    mut carried_count: integer
    --- The `members` read for the binary's own modules ([`source.members`]), indexed by module, for the `carried`
    --- hash of their text. Bounded the same way as `carried_held`.
    mut carried_rows: mut {string:CarriedRows}
    mut carried_rows_count: integer
    --- Whether extracted texts for binary modules that no module in the running tool names have been removed
    --- ([`source.extracted`]). This pruning runs once.
    mut pruned: boolean
    --- The SHA-256 hashes of texts that have only a `stubs` row in `scratch` ([`scratch_stub`]), holding at most
    --- `MADE_HELD` entries. A text derived whole later removes its `stubs` row first, and all entries are cleared
    --- when another would exceed `MADE_HELD`.
    mut stub_only: mut {string:boolean}
    --- A private in-memory database of the analysis tables ([`AnalysisSchema.statements`] except the `inputs` view),
    --- created when the first text is derived here. No `build.db` row is ever written to it or read from it as its
    --- own.
    mut scratch: Sqlite.Handle?
    --- The SHA-256 hashes of texts derived (or tried) into `scratch` for each file below the root, newest first, at
    --- most `SCRATCHED` per file. Both the text a check read and the text the document holds now are kept: a request
    --- for either does not drop the other's rows. A hash's rows are dropped when no file holds it.
    mut scratched: mut {string:{string}}
    --- The SHA-256 hashes of texts that a quiet derive ([`derive`]) left alone, each mapped to `unparsed` or `failed`
    --- (could not write its rows). Holds at most `MADE_HELD` entries.
    mut underived: mut {string:string}
    tally: Tally
    --- Callback for error messages, passed without a trailing newline.
    err: function(line: string)
  end
end

local type Module = source.Module
local type Served = source.Served
local type Written = source.Written
local type Spot = source.Spot
local type Tally = source.Tally

--- The maximum number of texts per file whose rows the scratch database holds.
local SCRATCHED <const> = 2

--- The maximum number of stubs kept for texts made here. Every edit to an open module creates one.
local MADE_HELD <const> = 64

--- The running analyzer's name, found once.
local record Analyzer
  mut identity: string?
end

local running: Analyzer = { identity = nil }

local function analyzer_identity(): string
  local identity = running.identity
  if identity == nil then
    identity = importer.analyzer_identity()
    running.identity = identity
  end
  return identity
end

--- Returns a source view for the tree at `root`, staged on its first [`source.refresh`].
function source.new(root: string, err: function(line: string), carried?: string, store?: {Sqlite.Handle}): source.View
  local tally: Tally = { database_stubs = 0, made_stubs = 0, sources = 0, templates = 0,
    whole_splices = 0, stages = 0, reopened = 0, derived = 0, member_rows = 0,
    member_declarations = 0, scratch_stubs = 0, scratch_requires = 0, texts_read = 0,
    shared_parses = 0 }
  return {
    root = root,
    carried = carried,
    store = store,
    db = nil,
    identity = "",
    working = nil,
    where = nil,
    modules = {},
    files = {},
    requires = {},
    stubs = false,
    analyzer = nil,
    pending = true,
    told_busy = false,
    trouble = "",
    refusing = false,
    staged_once = false,
    made = {},
    carried_held = {},
    carried_count = 0,
    carried_rows = {},
    carried_rows_count = 0,
    pruned = false,
    stub_only = {},
    scratch = nil,
    scratched = {},
    underived = {},
    tally = tally,
    err = err,
  }
end

--- Returns the root's standing to the running tool as the last stage found it, or a project before any stage.
function source.standing(src: source.View): tree.Standing
  local where = src.where
  if where == nil then return { own = false } end
  return where.standing
end

--- Returns true if the root is not a project as the last refresh found it ([`rebuild.stage`]). No build was started
--- there, so none of its modules are found.
function source.outside(src: source.View): boolean
  local where = src.where
  return where ~= nil and not where.project
end

--- Returns the read handle on the database, opening it once a database exists. It does not wait on any lock: in
--- write-ahead mode a read never needs to. In rollback mode (a file no run of this tool has opened since an older
--- tool made it, or a file on a file system with no shared memory), a read blocked by a writer fails at once and
--- reports it rather than holding up the session. For a file with another tool's schema, whose rows this tool's code
--- may misread, it opens no handle and returns nil and that schema, having read nothing of the file except its
--- schema.
local function database(src: source.View): Sqlite.Handle?, string
  local db = src.db
  if db ~= nil then return db, "" end
  local path = src.working
  if path == nil then return nil, "" end
  local identity = work.identity_of(path)
  if identity == "" then return nil, "" end
  local opened, trouble = Sqlite.open(path)
  if opened == nil then
    src.err("cosmic: lsp: " .. tostring(trouble))
    return nil, ""
  end
  opened:busy_timeout(0)
  local other, _ = work.other_schema(opened)
  if other ~= nil then
    local _, _ = opened:close()
    return nil, other
  end
  src.db, src.identity = opened, identity
  return opened, ""
end

--- Reads whether the database's stubs belong to the running analyzer, and records the analyzer that derived them if
--- this session `staged` them.
local function trusted(src: source.View, staged: boolean)
  local db, _ = database(src)
  if db == nil then return end
  local named, _ = db:rows("SELECT value FROM meta WHERE key = 'analyzer'")
  local recorded: string? = nil
  if named ~= nil then
    local row = named[1]
    if row ~= nil then recorded = row:text(1) end
  end
  if staged and recorded ~= nil then src.analyzer = recorded end
  src.stubs = recorded ~= nil and recorded == (src.analyzer or analyzer_identity())
end

--- Returns true if code other than this session's staged `db` ([`work.other_code`]), treating a failed read the same
--- way. Reports each other code found, and a failed read, once per process ([`work.first_time`]).
local function staged_by_other(src: source.View, db: Sqlite.Handle): boolean
  local other, trouble = work.other_code(db)
  local working = tostring(src.working)
  if other == nil and trouble ~= "" then
    if work.first_time("lsp other_code unread", working) then
      src.err("cosmic: lsp: " .. working .. ": reading which code staged it: " .. trouble ..
          "; skipping its modules until it can be read")
    end
    return true
  end
  if other == nil then return false end
  if work.first_time("lsp other_code " .. other, working) then
    src.err("cosmic: lsp: " .. working .. " was staged by " .. work.code_name(other) ..
        ", not this tool's; skipping its modules, since this tool may misread it, " ..
        "until this tool stages it")
  end
  return true
end

--- Reads the modules listed in the database, what each requires, and whether its stubs belong to the running analyzer
--- ([`trusted`]). Reads none of them if code other than this session's staged the database ([`staged_by_other`]).
local function listed(src: source.View, staged: boolean)
  local db, _ = database(src)
  if db == nil then return end
  -- Do not read rows from other code. Each query returns no rows.
  local own = 1
  if staged_by_other(src, db) then own = 0 end
  local rows, trouble = db:rows(
    "SELECT path, file, kind, source_hash, origin FROM inputs WHERE ?1 = 1 " ..
      "ORDER BY path, " .. AnalysisSchema.declaration("kind") .. " DESC, file", { { integer = own } })
  if rows == nil then
    src.err("cosmic: lsp: the staged tree: " .. tostring(trouble))
    return
  end
  local modules: mut {string:Module} = {}
  local files: mut {string:Module} = {}
  for _, row in ipairs(rows) do
    local found: Module = { path = row:text(1), file = row:text(2), kind = row:text(3),
      source_hash = row:text(4), origin = row:text(5) }
    if modules[found.path] == nil then modules[found.path] = found end
    files[found.file] = found
  end
  local requires: mut {string:mut {string}} = {}
  local named_rows, _ = db:rows(
    "SELECT source_hash, name FROM requires WHERE ?1 = 1 ORDER BY source_hash, ordinal",
    { { integer = own } })
  if named_rows ~= nil then
    for _, row in ipairs(named_rows) do
      local hash = row:text(1)
      local names = requires[hash] or {}
      requires[hash] = names
      local second = row:text(2)
      names[#names + 1] = second
    end
  end
  src.modules, src.files, src.requires = modules, files, requires
  trusted(src, staged)
end

--- Records what a stage found for the root.
local function adopt(src: source.View, where: rebuild.Where)
  src.where = where
  local directory = where.directory
  if where.project and directory ~= nil then
    src.working = build_paths.under(directory).working
  else
    src.working = nil
  end
end

--- Closes the read handle if one is open, so the next read reopens the file.
local function let_go(src: source.View)
  local db = src.db
  if db ~= nil then
    local _, _ = db:close()
  end
  src.db = nil
end

--- Result of [`reopened`]: kept the handle because the file is unchanged, reopened and read the file, or found
--- another schema and read nothing from it.
local enum Reopening
  "kept"
  "read"
  "other"
end

--- Reopens the database if the file at its path differs from the one the handle reads (recreated by another run), and
--- reads what it lists unless it now uses another schema ([`database`]). If no handle is open, opens one and does the
--- same.
local function reopened(src: source.View): Reopening
  local db, path = src.db, src.working
  if path == nil then return "kept" end
  if db ~= nil then
    local identity = work.identity_of(path)
    if identity == "" or identity == src.identity then return "kept" end
    let_go(src)
    src.tally.reopened = src.tally.reopened + 1
  end
  local _, other = database(src)
  if other ~= "" then return "other" end
  if db == nil then return "kept" end
  listed(src, false)
  return "read"
end

--- Message shown for a tree that the tool was not checked against ([`rebuild.Where`]'s `unchecked`).
local unchecked_line <const> = "this tool was not checked against the tree at startup " ..
  "because another cosmic run held the build or another tool owned the database. Its " ..
  "code may be older than the tree's. Until an opened or saved document finds that run ended and checks " ..
  "the tool against the tree, it stages nothing " ..
  "and uses what the tree last staged, or finds no module where another tool's code " ..
  "staged it"

--- Stages the tree if it is still pending ([`source.View`]'s `pending`) and reads what the database lists. Otherwise,
--- rereads the database if another run recreated it, and always checks whether its stubs belong to the running
--- analyzer.
local function refreshed(src: source.View)
  local where = src.where
  if where ~= nil and not where.project then
    local directory = where.directory
    if directory == nil then return end
    local started, _ = rebuild.started(directory)
    if started ~= true then return end
    src.pending = true
  end
  -- A database file recreated with another schema goes to the stage, which detects and reports that schema.
  local again = reopened(src)
  if not src.pending and again ~= "other" then
    -- Data staged by another run is read only if this session's code staged it. If other code staged it, this session
    -- stages the tree again with its own code (like a change on disk) so its modules are found again at once; a
    -- session that stages nothing ([`source.unchecked`]) drops the modules it held. If this session's code staged it
    -- and no modules are held (an empty tree, or one staged by other code earlier), read the module list again.
    local db = src.db
    if again ~= "kept" or db == nil then return end
    local found = next(src.modules) ~= nil
    local other = staged_by_other(src, db)
    if other and not (where ~= nil and where.unchecked) then
      -- Staged below, as a pending stage is.
    elseif other == found then
      listed(src, false)
      return
    else
      trusted(src, false)
      return
    end
  end
  local staged, trouble = rebuild.stage(src.root, src.carried)
  if staged ~= nil then adopt(src, staged) end
  -- A database with another schema belongs to another tool, whose rows this tool's code may misread: nothing is read
  -- from it and no modules are found. Staging is retried on every check, and the file is read once a run of this tool
  -- recreates it. This is reported once for each stage that finds a different schema from the previous one (`where`,
  -- from before this stage).
  local other: string? = nil
  if staged ~= nil then other = staged.other_schema end
  if other ~= nil then let_go(src) end
  if staged ~= nil and (not staged.project or other ~= nil) then
    src.pending = other ~= nil
    src.modules, src.files, src.requires = {}, {}, {}
    -- No modules are held now, and any earlier refusal does not apply: a directory that is not a project has no
    -- refusal, and a database with another schema is one the editor could not stage ([`source.banner`]).
    src.staged_once = false
    src.refusing = false
    if other ~= nil then
      src.trouble = tostring(src.working) .. " uses schema " .. other .. ", another tool's; not staging or reading it " ..
        "until `cosmic test` of this tool recreates it"
    else
      src.trouble = ""
    end
    if other ~= nil and (where == nil or where.other_schema ~= other) then
      src.err("cosmic: lsp: " .. tostring(src.working) .. " uses schema " .. other ..
          ", another tool's; not staging or reading it until a `cosmic test` of this tool makes it again")
    end
    return
  end
  if staged ~= nil and staged.unchecked then
    -- Stubs stay as last staged for the session, which reports why once ([`source.unchecked`]). The stage requested
    -- at each check stages nothing, and there is no refusal to report: none was found because the tool never staged.
    src.trouble, src.refusing = "", false
    listed(src, false)
    return
  end
  if staged ~= nil and staged.busy then
    if not src.told_busy then
      src.err("cosmic: lsp: " .. work.holding(tostring(src.working)) ..
          "; not staging; using the tree as last committed")
      src.told_busy = true
    end
    -- What the last stage reported stands: this one did not look at the tree, so it neither clears the refusal nor adds one.
    listed(src, false)
    return
  end
  -- The stage staged nothing, either from a host error or from the derive refusing the sources (using the build's own
  -- message).
  local refusing = staged ~= nil and staged.refused ~= ""
  if staged == nil or refusing then
    if staged ~= nil then trouble = staged.refused end
    src.err("cosmic: lsp: not staged; using the tree as last staged: " .. trouble)
    src.trouble, src.refusing = trouble, refusing
  else
    src.tally.stages = src.tally.stages + 1
    src.trouble, src.refusing, src.staged_once = "", false, true
  end
  src.pending, src.told_busy = false, false
  listed(src, staged ~= nil and not refusing)
end

--- Returns the banner for every open document the build reads while the last stage staged nothing, or nil if it
--- staged the tree. The banner gives the stage's own text, worded as a refusal if the derive refused the sources or
--- as an editor error if the stage could not run. It also states whether modules come from the last staged tree or
--- none are staged yet. A document named by a refusal shows [`source.refusal`] instead.
function source.banner(src: source.View): string?
  if src.trouble == "" then return nil end
  local held = if src.staged_once or next(src.modules) ~= nil then "modules are as last staged" else "no module is staged yet" end
  local who = if src.refusing then "the build refuses this tree" else "the editor could not stage this tree" end
  return who .. ": " .. src.trouble .. "; " .. held
end

--- Returns the refusal message shown at the first line of the file `name` (below the root), or nil. When the last
--- stage staged nothing, this matches if `name` is part of a conflicting pair on disk for one module (a declaration
--- and a source, two sources, or two declarations) and the stage reported that pair in its text. The pair is found
--- using the files a module may be written in ([`lang.driver.candidates`]), as in a build. Also returns a message if
--- `name` is a declaration file whose open `text` names no kind ([`lang.driver.naming`]).
function source.refusal(src: source.View, name: string, text?: string): string?
  -- A test fixture is not part of the program, as in a build ([`lang.tree_program.skipped`]).
  if TreeProgram.skipped(name) then return nil end
  local module = Declarations.module_of(name)
  local declaration: string? = nil
  local second: string? = nil
  local code: string? = nil
  local other_code: string? = nil
  for _, file in ipairs(Driver.candidates(module)) do
    local there_status, _ = Fs.status(src.root .. "/" .. file)
    local there = there_status ~= nil and there_status.exists
    if there == true then
      if file:match("%.d%.tl$") ~= nil then
        if declaration == nil then declaration = file elseif second == nil then second = file end
      elseif code == nil then
        code = file
      elseif other_code == nil then
        other_code = file
      end
    end
  end
  -- A pair gets its own message only if the stage reported it. A stage reports the first refusal it meets, so a
  -- document in another pair on disk shows the stage's banner ([`source.banner`]) until its pair is first.
  local function reported(message: string): boolean
    return src.refusing and src.trouble:find(message, 1, true) ~= nil
  end
  -- `x.tl` and `x/init.tl`, or two declarations: the derive refused them and the stage staged nothing.
  if code ~= nil and other_code ~= nil and (name == code or name == other_code) then
    local message = AnalysisSchema.sharing(code .. " and " .. other_code, module)
    if reported(message) then return message end
  end
  if declaration ~= nil and code ~= nil and (name == declaration or name == code) then
    local message = Driver.pairing(declaration, code, module)
    if reported(message) then return message end
  end
  if declaration ~= nil and second ~= nil and (name == declaration or name == second) then
    local message = AnalysisSchema.sharing(declaration .. " and " .. second, module)
    if reported(message) then return message end
  end
  if text ~= nil and name:match("%.d%.tl$") ~= nil then
    local unnamed = Driver.naming(name, text, source.standing(src).own)
    if unnamed ~= "" then return unnamed end
  end
  return nil
end

--- Returns the message to show once, on stderr and to the user, if the session's tool was not checked against its
--- tree so the stage stages nothing ([`rebuild.Where`]'s `unchecked`). Returns nil otherwise.
function source.unchecked(src: source.View): string?
  local where = src.where
  if where ~= nil and where.unchecked then return unchecked_line end
  return nil
end

--- Marks the tree to be staged again at the next [`source.refresh`] after files change on disk.
function source.stale(src: source.View)
  src.pending = true
end

--- Returns the module for `file` (below the root), or nil if the database lists no module for it.
function source.module(src: source.View, file: string): Module?
  return src.files[file]
end

--- Returns a key identifying the text currently served for module `name`, or "" if the module is not found. The key
--- combines the file path and text hash, and for a module read from the database, whether it uses the stage's derived
--- stub ([`source.View`]'s `stubs`).
function source.key(src: source.View, name: string, open: source.Open): string
  local found = src.modules[name]
  if found == nil then return "" end
  local opened = open(found.file)
  if opened ~= nil then return found.file .. "\0" .. opened.hash end
  return found.file .. "\0" .. found.source_hash .. "\0" .. (if src.stubs then "derived" else "made" end)
end

--- Returns the stub built locally from `text` for `file` (whose SHA-256 is `hash`). Returns nil if `text` does not
--- parse or returns nothing at its top level, which has no stub ([`internal.build.derivation`]).
local function made_stub(src: source.View, file: string, text: string, hash: string): string?
  local held = src.made[hash]
  if held == nil then
    held = syntax_read.stub_of(file, text)
    local count = 0
    for _ in pairs(src.made) do
      count = count + 1
    end
    if count >= MADE_HELD then src.made = {} end
    src.made[hash] = held
  end
  if held == "" then return nil end
  return held
end

--- Returns the first column of the first row that `sql` finds for `value`, or nil.
local function first(db: Sqlite.Handle, sql: string, value: string): string?
  local rows, _ = db:rows(sql, { { text = value } })
  if rows == nil then return nil end
  local row = rows[1]
  if row == nil then return nil end
  return row:text(1)
end

--- Returns the staged text of the file that the generated module `name` was generated from ([`Module`]'s `origin`).
--- The module's places are lines of that file. An open document for that file is not read, because the places are
--- from the staged text. Returns nil if the database lists no such module or if the file cannot be read, as when
--- [`source.served`] cannot.
local function written_of(src: source.View, found: Module): Written?
  local db, _ = database(src)
  if db == nil or staged_by_other(src, db) then return nil end
  local data = first(db, "SELECT CAST(data AS TEXT) FROM files WHERE path = ?1", found.file)
  if data == nil then return nil end
  return { file = found.file, text = data }
end

--- Returns the scratch database, creating it on first use with the analysis tables of [`lang.analysis_schema`]
--- (excluding the `inputs` view, which reads the `files` table that only a working database has). It uses its own
--- handle so [`Derivation.insert`] can write to it using unqualified table names, just like a working database.
--- Reports the error and returns nil if the database cannot be created.
local function scratch_of(src: source.View): Sqlite.Handle?
  local held = src.scratch
  if held ~= nil then return held end
  local made, trouble = Sqlite.memory()
  if made == nil then
    src.err("cosmic: lsp: the scratch database: " .. tostring(trouble))
    return nil
  end
  for _, statement in ipairs(AnalysisSchema.statements) do
    if statement:find("^%s*CREATE VIEW") == nil then
      local ok, why = made:exec(statement)
      if not ok then
        src.err("cosmic: lsp: the scratch database: " .. tostring(why))
        local _, _ = made:close()
        return nil
      end
    end
  end
  src.scratch = made
  return made
end

--- Returns `held`, or an empty table if `held` has at least `MADE_HELD` entries.
local function bounded(held: mut {string:string}): mut {string:string}
  local count = 0
  for _ in pairs(held) do
    count = count + 1
  end
  if count >= MADE_HELD then return {} end
  return held
end

--- Returns true if a file other than `except` holds the text with SHA-256 `hash` in the scratch database.
local function held_by_another(src: source.View, hash: string, except: string): boolean
  for file, held in pairs(src.scratched) do
    if file ~= except then
      for _, each in ipairs(held) do
        if each == hash then return true end
      end
    end
  end
  return false
end

--- Returns true if `held` (a file's texts in the scratch database) contains `hash`.
local function holds(held: {string}, hash: string): boolean
  for _, each in ipairs(held) do
    if each == hash then return true end
  end
  return false
end

--- Removes `hash` from the texts recorded for `file` in the scratch database, without dropping its rows.
local function unmark(src: source.View, file: string, hash: string)
  local held = src.scratched[file]
  if held == nil then return end
  local kept: mut {string} = {}
  for _, each in ipairs(held) do
    if each ~= hash then kept[#kept + 1] = each end
  end
  if #kept == 0 then
    src.scratched[file] = nil
  else
    src.scratched[file] = kept
  end
end

--- Drops the rows of the text `hash` from every analysis table of the scratch database.
local function forget_rows(scratch: Sqlite.Handle, hash: string)
  for _, name in ipairs(AnalysisSchema.tables) do
    local _, _ = scratch:run("DELETE FROM " .. name .. " WHERE source_hash = ?1", { { text = hash } })
  end
end

--- Releases what the scratch database holds for `file`, such as when a document closes or its text now matches the
--- staged file served by `build.db`. Rows for a text stay while another file still holds the same text.
function source.release(src: source.View, file: string)
  local old = src.scratched[file]
  if old == nil then return end
  src.scratched[file] = nil
  local scratch = src.scratch
  if scratch == nil then return end
  for _, each in ipairs(old) do
    if not held_by_another(src, each, file) then forget_rows(scratch, each) end
  end
end

--- Derives `text` of `file` (SHA-256 `hash`) into the scratch database once per text. The first read after an edit
--- writes the full analysis with [`Derivation.insert`], as a stage does. Older texts for `file` beyond the latest
--- `SCRATCHED` are dropped. If `text` does not parse, only its places are written from the parser's recovered tree. A
--- text is not tried again while any file holds it. When `quiet` is true (only a stub or `requires` is wanted, not
--- places), an unparseable text is not derived and a row-write failure is not reported because the check reports the
--- refusal. Neither is marked as derived, so a later request for places derives it and reports the error; such texts
--- are recorded in `underived` so later quiet requests do not parse them again.
local function derive(src: source.View, scratch: Sqlite.Handle, file: string, text: string, hash: string, quiet?: boolean,
                      parsed?: Ast.Chunk, known?: Derivation.Known)
  local old: {string} = src.scratched[file] or {}
  if holds(old, hash) then
    -- Move `hash` to the front as the most recent text so an untouched text from another request is evicted first.
    if old[1] ~= hash then
      local reordered: mut {string} = { hash }
      for _, each in ipairs(old) do
        if each ~= hash then reordered[#reordered + 1] = each end
      end
      src.scratched[file] = reordered
    end
    return
  end
  local tried = held_by_another(src, hash, file)
  if quiet == true and not tried and src.underived[hash] ~= nil then return end
  -- Do not use the check's chunk, which parses the text with its splices inserted. `parsed` and `known` are the parse
  -- and analysis of this exact text from the caller, reused without recomputing them.
  local chunk: Ast.Chunk? = parsed
  if known == nil then chunk = nil end
  if not tried and chunk == nil then
    local reparsed, _ = Node.parse(text, file)
    chunk = reparsed
    if chunk == nil and quiet == true then
      src.underived = bounded(src.underived)
      src.underived[hash] = "unparsed"
      return
    end
  end
  local now: mut {string} = { hash }
  for n, each in ipairs(old) do
    if n < SCRATCHED then
      now[#now + 1] = each
    elseif not held_by_another(src, each, file) then
      forget_rows(scratch, each)
    end
  end
  src.scratched[file] = now
  if tried then return end
  if chunk == nil then
    -- Unparseable text (such as a file being typed) writes only the places from the parser's recovered tree, because
    -- a partial tree is unsafe for the rest of the analysis. It gets no `parsed` row, so it does not count as a
    -- parse.
    local dialect: Ast.Dialect = "tl"
    if file:match("%.d%.tl$") ~= nil then dialect = "decl" end
    local recovered = Driver.parse(Driver.source(file, file, text, dialect)).chunk
    for ordinal, place in ipairs(Places.found(recovered, text)) do
      local ok, _ = scratch:run(
        "INSERT INTO places (source_hash, ordinal, symbol, kind, line, column, length, plain) " ..
          "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
        { { text = hash }, { integer = ordinal }, { text = place.symbol }, { text = place.kind },
          { integer = place.line }, { integer = place.column }, { integer = place.length },
          { integer = if place.plain then 1 else 0 end } })
      if not ok then
        forget_rows(scratch, hash)
        return
      end
    end
    src.tally.derived = src.tally.derived + 1
    return
  end
  if src.stub_only[hash] == true then
    src.stub_only[hash] = nil
    forget_rows(scratch, hash)
  end
  local ok, why = Derivation.insert(scratch, hash, file, text, chunk, false, nil, known)
  if not ok then
    forget_rows(scratch, hash)
    if quiet == true then
      unmark(src, file, hash)
      src.underived = bounded(src.underived)
      src.underived[hash] = "failed"
    else
      src.err("cosmic: lsp: deriving " .. file .. ": " .. why)
    end
    return
  end
  src.tally.derived = src.tally.derived + 1
  if known ~= nil then src.tally.shared_parses = src.tally.shared_parses + 1 end
end

--- Returns the first place for each symbol in `rows`, whose columns are symbol, line, column, length and `plain`.
local function spots_of(rows: Sqlite.Rows): {string:Spot}
  local held: mut {string:Spot} = {}
  for _, row in ipairs(rows) do
    local symbol = row:text(1)
    if held[symbol] == nil then
      held[symbol] = { line = row:integer(2), column = row:integer(3), length = row:integer(4),
        plain = row:integer(5) == 1 }
    end
  end
  return held
end

--- Returns the first place for each symbol that `db` holds for `hash`, and whether `db` has `places` or `parsed` rows
--- for `hash`. Returns nil and false if the read fails.
local function read_places(db: Sqlite.Handle, hash: string): {string:Spot}?, boolean
  local rows, _ = db:rows(
    "SELECT symbol, line, column, length, plain FROM places WHERE source_hash = ?1 ORDER BY ordinal",
    { { text = hash } })
  if rows == nil then return nil, false end
  local derived = #rows > 0
  if not derived then
    local parsed, _ = db:rows("SELECT 1 FROM parsed WHERE source_hash = ?1", { { text = hash } })
    if parsed == nil then return nil, false end
    derived = #parsed > 0
  end
  return spots_of(rows), derived
end

--- Returns true if `db` holds a parse of `hash` (the stage could read it, and so could the local derivation).
local function parsed_in(db: Sqlite.Handle, hash: string): boolean
  local parsed, _ = db:rows("SELECT 1 FROM parsed WHERE source_hash = ?1", { { text = hash } })
  return parsed ~= nil and #parsed > 0
end

--- Returns the database holding analysis rows for an open document `text` (SHA-256 `hash`) of the staged module
--- `found`, or nil if neither database can be read. Returns `build.db` if `text` matches the staged file and its rows
--- were written by the running analyzer. Otherwise derives `text` once into the scratch database ([`derive`]) quietly
--- (leaving any failure for the check to report), reusing `parsed` and `known` if the caller provided them.
local function rows_for(src: source.View, found: Module, text: string, hash: string, parsed?: Ast.Chunk,
                        known?: Derivation.Known): Sqlite.Handle?
  if hash == found.source_hash and src.stubs then
    local db, _ = database(src)
    if db ~= nil and not staged_by_other(src, db) and parsed_in(db, hash) then return db end
  end
  local scratch = scratch_of(src)
  if scratch == nil then return nil end
  derive(src, scratch, found.file, text, hash, true, parsed, known)
  return scratch
end

--- Returns the module names that the open document `found` requires, in order, from its analysis rows ([`rows_for`]).
--- Returns nil if there are no rows to read: an unparseable text, a declaration (nothing requires one), a template
--- (its Teal is separate text), or a module generated from another file. If `parsed` and `known` from the check
--- ([`internal.build.lsp.plan`]'s `Planned`) are given, an edit is derived from them without re-reading `text`. These
--- are the same names the check reads from the syntax tree ([`internal.build.lsp.syntax_read`]'s `plan_of`), which it
--- still reads for the places of each `require`.
function source.requires_of(src: source.View, found: Module, text: string, hash: string, parsed?: Ast.Chunk,
                            known?: Derivation.Known): {string}?
  if found.origin ~= "tree" or found.file:match("%.tmpl$") ~= nil or AnalysisSchema.is_declaration(found.kind) then
    return nil
  end
  local held = rows_for(src, found, text, hash, parsed, known)
  if held == nil or not parsed_in(held, hash) then return nil end
  local rows, _ = held:rows("SELECT name FROM requires WHERE source_hash = ?1 ORDER BY ordinal",
    { { text = hash } })
  if rows == nil then return nil end
  if held == src.scratch then src.tally.scratch_requires = src.tally.scratch_requires + 1 end
  local names: mut {string} = {}
  for _, row in ipairs(rows) do
    names[#names + 1] = row:text(1)
  end
  return names
end

--- Returns the stub for `text` of `file` (SHA-256 `hash`) when `build.db` does not hold `stubs` rows from the running
--- analyzer. On first use, writes the `stubs` row to the scratch database from the parse alone
--- ([`Derivation.insert_stub`]) instead of building it locally ([`made_stub`]). A row from a full derivation stays as
--- is, and a row written here is removed before a full derivation ([`derive`]). Returns nil if `text` does not parse
--- or returns nothing at its top level, and falls back to [`made_stub`] if the scratch database cannot be written.
local function scratch_stub(src: source.View, file: string, text: string, hash: string): string?
  if src.made[hash] == "" then return nil end
  local scratch = scratch_of(src)
  if scratch == nil then return made_stub(src, file, text, hash) end
  local held = first(scratch, "SELECT text FROM stubs WHERE source_hash = ?1", hash)
  if held ~= nil then return held end
  local chunk, _ = Node.parse(text, file)
  if chunk ~= nil then
    local ok, _ = Derivation.insert_stub(scratch, hash, file, chunk)
    if not ok then return made_stub(src, file, text, hash) end
  end
  local stub = first(scratch, "SELECT text FROM stubs WHERE source_hash = ?1", hash)
  if stub == nil then
    src.made = bounded(src.made)
    src.made[hash] = ""
    return nil
  end
  local count = 0
  for _ in pairs(src.stub_only) do
    count = count + 1
  end
  if count >= MADE_HELD then
    for each in pairs(src.stub_only) do
      if not held_by_another(src, each, "") then forget_rows(scratch, each) end
    end
    src.stub_only = {}
  end
  src.stub_only[hash] = true
  return stub
end

--- A stub and how it was found ([`open_stub`]). `kind` is `database` for a row in `build.db`, `scratch` for a row in
--- the scratch database, or `made` for a stub built from the text.
local record Stubbed
  text: string
  kind: string
end

--- Returns the stub for the open document `found` with `text` (SHA-256 `hash`), or nil if it has no stub. Reads the
--- stub from `build.db` or the scratch database, or builds it from `text` if neither holds a parse of `text`.
local function open_stub(src: source.View, found: Module, text: string, hash: string): Stubbed?
  if found.origin == "tree" then
    local held = rows_for(src, found, text, hash)
    if src.underived[hash] == "unparsed" then return nil end
    if held ~= nil and parsed_in(held, hash) then
      local stubbed = first(held, "SELECT text FROM stubs WHERE source_hash = ?1", hash)
      if stubbed == nil then return nil end
      if held == src.scratch then return { text = stubbed, kind = "scratch" } end
      return { text = stubbed, kind = "database" }
    end
  end
  local made = made_stub(src, found.file, text, hash)
  if made == nil then return nil end
  return { text = made, kind = "made" }
end

--- Returns what the checker reads for module `name`, or nil if the database lists no such module or it is a template
--- that does not compile. Counts the result in [`source.Tally`] unless `uncounted` is true, so the tally counts what
--- is served rather than what is inspected.
function source.served(src: source.View, name: string, open: source.Open, uncounted?: boolean): Served?
  local found = src.modules[name]
  if found == nil then return nil end
  local template = found.file:match("%.tmpl$") ~= nil
  -- Use the path the module would have on disk below the root, as a build does, so messages name it the same way:
  -- `.d.tl` for a declaration and a name ending in `tl` even for a template or a generated declaration.
  local stem = src.root .. "/" .. found.path:gsub("%.", "/")
  local file = stem .. ".tl"
  if AnalysisSchema.is_declaration(found.kind) then file = stem .. ".d.tl" end
  local tally = src.tally
  --- Returns the module served as `text` and records it under `kind` in [`source.Tally`].
  local function serving_as(kind: string, text: string, key: string): Served
    if uncounted == true then
      return { file = file, text = text, key = key }
    elseif template then
      tally.templates = tally.templates + 1
    elseif kind == "database" then
      tally.database_stubs = tally.database_stubs + 1
    elseif kind == "made" or kind == "scratch" then
      tally.made_stubs = tally.made_stubs + 1
      if kind == "scratch" then tally.scratch_stubs = tally.scratch_stubs + 1 end
    else
      tally.sources = tally.sources + 1
    end
    return { file = file, text = text, key = key }
  end
  local opened = open(found.file)
  if opened ~= nil then
    local text, hash = opened.text, opened.hash
    local key = found.file .. "\0" .. hash
    if template then
      local compiled, _ = Template.compile(text, found.file, { dialects = nil })
      if compiled == nil then return nil end
      return serving_as("source", compiled, key)
    end
    if not AnalysisSchema.is_declaration(found.kind) then
      local stubbed = open_stub(src, found, text, hash)
      if stubbed ~= nil then return serving_as(stubbed.kind, stubbed.text, key) end
    end
    return serving_as("source", text, key)
  end
  local db, _ = database(src)
  if db == nil then return nil end
  -- Serve nothing from a stage committed by other code since the last refresh.
  if staged_by_other(src, db) then return nil end
  local key = source.key(src, name, open)
  if not AnalysisSchema.is_declaration(found.kind) and src.stubs then
    local stubbed = first(db, "SELECT text FROM stubs WHERE source_hash = ?1", found.source_hash)
    if stubbed ~= nil then return serving_as("database", stubbed, key) end
  end
  local held = first(db, "SELECT source FROM inputs WHERE file = ?1", found.file)
  if held == nil then return nil end
  if not AnalysisSchema.is_declaration(found.kind) and not src.stubs then
    local stubbed = scratch_stub(src, found.file, held, found.source_hash)
    if stubbed ~= nil then return serving_as("scratch", stubbed, key) end
  end
  return serving_as("source", held, key)
end

--- Returns the byte column where `name` first appears as a whole word on `line` of `text`, or 1 if it does not appear
--- there. A word right after `@` is an annotation tag (`---@field`), not the name.
local function column_in(text: string, line: integer, name: string): integer, integer
  local at = 1
  for _ = 2, line do
    local newline = text:find("\n", at, true)
    if newline == nil then return 1, 0 end
    at = newline + 1
  end
  local stop = text:find("\n", at, true) or (#text + 1)
  local row = text:sub(at, stop - 1)
  local pattern = "%f[%w_]" .. name:gsub("%p", "%%%0") .. "%f[^%w_]"
  local search = 1
  while true do
    local from, to = row:find(pattern, search)
    if from == nil or to == nil then return 1, 0 end
    if from == 1 or row:sub(from - 1, from - 1) ~= "@" then return from, to - from + 1 end
    search = to + 1
  end
end

--- Keeps the places `placed` for the binary's module `name`, up to [`MADE_HELD`] modules.
local function keep_carried(src: source.View, name: string, placed: source.Placed)
  if src.carried_held[name] == nil then
    if src.carried_count >= MADE_HELD then
      src.carried_held = {}
      src.carried_count = 0
    end
    src.carried_count = src.carried_count + 1
  end
  src.carried_held[name] = placed
end

--- Returns where the binary's own module `name` (generated from a header in `origins`) declares its types and their
--- members. Each entry uses the header line from the tool's `places` ([`internal.build.syntax_derivation`]'s
--- `origin_lines`), with the column of the symbol's last name on that line in the header text the tool carries.
--- Returns nil if the tool carries no header or no places for the module.
local function carried_origin(src: source.View, held: Sqlite.Handle, name: string): source.Placed?
  local named, _ = held:rows("SELECT sha256 FROM origins WHERE module = ?1", { { text = name } })
  if named == nil then return nil end
  local first_row = named[1]
  if first_row == nil then return nil end
  local kept = src.carried_held[name]
  if kept ~= nil and kept.carried == first_row:text(1) then return kept end
  local origin, _ = held:rows(
    "SELECT sha256, file, CAST(inflate(source) AS TEXT) FROM origins WHERE module = ?1", { { text = name } })
  if origin == nil then return nil end
  local row = origin[1]
  if row == nil then return nil end
  local rows, _ = held:rows(
    "SELECT symbol, line, column, length, plain FROM places WHERE module = ?1 ORDER BY ordinal", { { text = name } })
  if rows == nil or #rows == 0 then return nil end
  local inflated = row:text(3)
  local spots: mut {string:Spot} = {}
  for symbol, spot in pairs(spots_of(rows)) do
    local last = symbol:match("([^.]+)$") or symbol
    local column, length = column_in(inflated, spot.line, last)
    spots[symbol] = { line = spot.line, column = column, length = length, plain = false }
  end
  local placed: source.Placed = { file = row:text(2), text = function(): string? return inflated end, spots = spots,
    carried = row:text(1) }
  keep_carried(src, name, placed)
  return placed
end

--- Returns where the binary's own module `name` declares its types and their members, in the text the tool carries
--- for it. Reads `places` ([`internal.build.writer`]'s `insert_places`) and the module's `source` from the last
--- database in the view's `store` (the tool's own database), in the units of the file it was parsed from. Returns nil
--- if `name` is not a `cosmic.*` module, if the tool carries no places for the module (a module generated from
--- another file has none, nor does a module with no declaration), or if the database cannot be read (such as a tool
--- without that table).
local function carried_places(src: source.View, name: string): source.Placed?
  if not LibraryNames.has(name) then return nil end
  local databases = src.store or Store.databases()
  local held = databases[#databases]
  if held == nil then return nil end
  local named, _ = held:rows("SELECT CAST(source_hash AS TEXT) FROM modules WHERE path = ?1",
    { { text = name } })
  if named == nil then return nil end
  local first_row = named[1]
  if first_row == nil then return carried_origin(src, held, name) end
  local kept = src.carried_held[name]
  if kept ~= nil and kept.carried == first_row:text(1) then return kept end
  local module, _ = held:rows(
    "SELECT CAST(source_hash AS TEXT), file, CAST(inflate(source) AS TEXT) FROM modules WHERE path = ?1",
    { { text = name } })
  if module == nil then return nil end
  local row = module[1]
  if row == nil then return nil end
  local rows, _ = held:rows(
    "SELECT symbol, line, column, length, plain FROM places WHERE module = ?1 ORDER BY ordinal", { { text = name } })
  if rows == nil or #rows == 0 then return nil end
  local inflated = row:text(3)
  local placed: source.Placed = { file = row:text(2), text = function(): string? return inflated end,
    spots = spots_of(rows), carried = row:text(1) }
  keep_carried(src, name, placed)
  return placed
end

--- Returns the places of the module generated from the header `file` using the open document text `header`. Runs the
--- generator ([`internal.build.gen_syscalls`]) on `header` and derives the generated module's places as the stage
--- does ([`internal.build.syntax_derivation`]'s `rows_of`), each with the column of the symbol's last name on its
--- line in `header`. Writes nothing to the scratch database; each request recomputes the rows from the text alone.
--- Returns nil if `file` is not a header that generates a module, or if the generator cannot read `header` (for
--- example, while it is being typed).
local function buffer_places(file: string, header: string): {string:Spot}?
  for _, target in ipairs(GenSyscalls.targets) do
    if target.target.header == file then
      local generated, _ = GenSyscalls.declaration(header, target.target)
      if generated == nil then return nil end
      local name = target.path:gsub("%.", "/") .. ".d.tl"
      local chunk, _ = Node.parse(generated, name)
      if chunk == nil then return nil end
      local rows, _ = Derivation.rows_of(chunk, generated, name, true)
      if rows == nil then return nil end
      local spots: mut {string:Spot} = {}
      for _, place in ipairs(rows.places) do
        if spots[place.symbol] == nil then
          local last = place.symbol:match("([^.]+)$") or place.symbol
          local column, length = column_in(header, place.line, last)
          spots[place.symbol] = { line = place.line, column = column, length = length, plain = false }
        end
      end
      return spots
    end
  end
  return nil
end

--- Returns the places of a module generated from another file ([`internal.build.syntax_derivation`]'s
--- `origin_lines`), in that file's text `written`. Uses the stage's rows, each at its line in the file with the
--- column of the symbol's last name on that line. Uses only rows from the running analyzer, or none; a generated
--- module is never derived here.
local function mapped_places(src: source.View, found: Module, written: Written): source.Placed?
  local spots: mut {string:Spot} = {}
  if src.stubs then
    local db, _ = database(src)
    if db == nil then return nil end
    local held, _ = read_places(db, found.source_hash)
    if held == nil then return nil end
    for symbol, spot in pairs(held) do
      local last = symbol:match("([^.]+)$") or symbol
      local column, length = column_in(written.text, spot.line, last)
      spots[symbol] = { line = spot.line, column = column, length = length, plain = false }
    end
  end
  local text = written.text
  return { file = written.file, text = function(): string? return text end, spots = spots }
end

--- Returns a function that reads the text of module `found` once, from the open document if open or from the working
--- database otherwise. The returned function returns nil if the database cannot be read, as [`source.served`] does. A
--- database read is counted ([`source.Tally`]).
local function reader_of(src: source.View, found: Module, opened: source.Text?): function(): string?
  local held: string? = nil
  local read = false
  return function(): string?
    if read then return held end
    read = true
    if opened ~= nil then
      held = opened.text
      return held
    end
    local db, _ = database(src)
    if db == nil or staged_by_other(src, db) then return nil end
    src.tally.texts_read = src.tally.texts_read + 1
    held = first(db, "SELECT source FROM inputs WHERE file = ?1", found.file)
    return held
  end
end

--- Returns the text of the module at `file`, from the open document if open or from the working database otherwise.
--- Returns nil if the database lists no such module or cannot be read.
function source.text_of(src: source.View, file: string, open: source.Open): string?
  local found = src.files[file]
  if found == nil then return nil end
  return reader_of(src, found, open(file))()
end

--- Returns where module `name` declares its types and their members ([`internal.build.syntax_places`]), in its text
--- as written (the open document if open, or the working database otherwise), or nil if none exist. Uses the stage's
--- `places` rows when the text matches the staged file (not open, or open with the same text) and the rows belong to
--- the running analyzer. Any other text (an edited open document, a file whose rows belong to another analyzer, or a
--- file the stage could not parse, which has no `parsed` row) is derived once per text into the scratch database
--- ([`View`]'s `scratch`), and has no places if it does not parse here either. The text itself is read only when
--- requested (`text` of [`source.Placed`]); a place on an ASCII line (`plain`) does not need it. A module generated
--- from another file (`mapped`) uses the rows from its `-- line` map in that file's text ([`mapped_places`]), or the
--- generator's rows when that file is open and differs from the staged file ([`buffer_places`]). If the file is not
--- staged, or if the database lists no module for `name`, looks among the binary's own modules, including the headers
--- the tool carries for generated modules ([`carried_origin`]).
function source.places(src: source.View, name: string, open: source.Open): source.Placed?
  local found = src.modules[name]
  if found == nil then return carried_places(src, name) end
  if found.file:match("%.tmpl$") ~= nil then return nil end
  if found.origin ~= "tree" then
    local opened = open(found.file)
    local written = written_of(src, found)
    if opened ~= nil and (written == nil or written.text ~= opened.text) then
      -- A header edited and not saved: its lines are not the stage's.
      local spots = buffer_places(found.file, opened.text)
      -- The staged lines are not this text's: a header the generator does not read has no places here.
      if spots == nil then return nil end
      local text = opened.text
      return { file = found.file, text = function(): string? return text end, spots = spots }
    end
    if written == nil then return carried_places(src, name) end
    return mapped_places(src, found, written)
  end
  local opened = open(found.file)
  local hash = found.source_hash
  if opened ~= nil then hash = opened.hash end
  local text = reader_of(src, found, opened)
  if opened == nil then
    local db, _ = database(src)
    if db == nil or staged_by_other(src, db) then return nil end
  end
  if hash == found.source_hash and src.stubs then
    local db, _ = database(src)
    if db == nil then return nil end
    local spots, derived = read_places(db, hash)
    if spots == nil then return nil end
    if derived then
      source.release(src, found.file)
      return { file = found.file, text = text, spots = spots }
    end
  end
  local scratch = scratch_of(src)
  if scratch == nil then return nil end
  local written = text()
  if written == nil then return nil end
  derive(src, scratch, found.file, written, hash)
  local spots, _ = read_places(scratch, hash)
  return { file = found.file, text = text, spots = spots or {} }
end

--- Removes subdirectories of `directory` (a build directory's `cosmic_source`) named for a text that no module in the
--- running tool has. Rebuilding the tool leaves behind the extracted text of each module it changed. Inspects only
--- directories named with 64 lowercase hex digits (as [`source.extracted`] creates them) and removes links without
--- following them ([`Fs.remove_tree`]). Removes nothing if the tool's modules cannot be read. If another tool's
--- session extracted its own text in the meantime, [`source.extracted`] recreates it on the next request and reports
--- if it cannot.
local function prune_extracted(src: source.View, directory: string)
  local databases = src.store or Store.databases()
  local held = databases[#databases]
  if held == nil then return end
  local rows, _ = held:rows("SELECT CAST(source_hash AS TEXT) FROM modules")
  if rows == nil then return end
  local named: mut {string:boolean} = {}
  for _, row in ipairs(rows) do
    named[row:text(1)] = true
  end
  local entries, _ = Fs.list(directory)
  if entries == nil then return end
  for _, entry in ipairs(entries) do
    if #entry == 64 and entry:find("^[0-9a-f]+$") ~= nil and named[entry] == nil then
      local removed, trouble = Fs.remove_tree(directory .. "/" .. entry)
      if not removed then
        src.err("cosmic: lsp: removing the source of an unused binary: " .. tostring(trouble))
      end
    end
  end
end

--- Returns the path to a file holding the text of the binary's module `placed` ([`source.places`]). Places the file
--- under the build directory's `cosmic_source` ([`internal.build.paths`]) in a directory named for the text's
--- SHA-256, so each path permanently names one text. On the first request, removes directories for texts that no
--- module in the running tool has ([`prune_extracted`]). Writes the file read-only if it does not exist or its bytes
--- do not match the text (replacing a modified file), so an editor shows the binary's version and refuses saves.
--- Writes the file whole or not at all ([`Fs.write`]), so a reader never sees a partial file. Returns nil if the root
--- has no build directory, or if creating the file fails (which is reported).
function source.extracted(src: source.View, placed: source.Placed): string?
  local hash = placed.carried
  if hash == nil or hash:find("^%x+$") == nil then return nil end
  local file = placed.file
  if file:sub(1, 1) == "/" or file:find("..", 1, true) ~= nil then return nil end
  local where = src.where
  if where == nil or where.directory == nil then return nil end
  local root = build_paths.under(where.directory).cosmic_source
  if not src.pruned then
    src.pruned = true
    prune_extracted(src, root)
  end
  local path = root .. "/" .. hash .. "/" .. file
  local there, _ = Fs.read(path)
  if there ~= nil and Hash.hex_sha256(there) == hash then return path end
  local made, made_why = Fs.mkdirs(Fs.dirname(path))
  local text = placed.text()
  if text == nil then return nil end
  local trouble = if made then "" else tostring(made_why) end
  if made then
    local wrote_ok, wrote_why = Fs.write(path, text, 0x124)
    made, trouble = wrote_ok, if wrote_ok then "" else tostring(wrote_why) end
  end
  if not made then
    src.err("cosmic: lsp: source " .. file .. " in the binary: " .. trouble)
    return nil
  end
  return path
end

--- Returns the types and members listed in `rows`, grouped by owner; each row has columns
--- `owner, name, kind, scope, type, doc`.
local function members_of_rows(rows: {Sqlite.Row}): source.Members
  local kinds: mut {string:string} = {}
  local supers: mut {string:mut {string}} = {}
  local members: mut {string:mut {source.MemberRow}} = {}
  for _, row in ipairs(rows) do
    local owner = row:text(1)
    local name = row:text(2)
    local interfaces = supers[owner] or {}
    supers[owner] = interfaces
    local held = members[owner] or {}
    members[owner] = held
    if name == "" then
      kinds[owner] = row:text(3)
      for each in row:text(5):gmatch("[^,]+") do
        local trimmed = each:gsub("^%s+", ""):gsub("%s+$", "")
        interfaces[#interfaces + 1] = trimmed
      end
    else
      local made: source.MemberRow = { name = name, kind = row:text(3), scope = row:text(4), type = row:text(5),
        doc = row:text(6) }
      held[#held + 1] = made
    end
  end
  local out: mut {string:source.MemberOwner} = {}
  for owner, list in pairs(members) do
    out[owner] = { kind = kinds[owner] or "", supers = supers[owner] or {}, members = list }
  end
  return out
end

--- Returns the `members` rows for the text `hash` from `db`, grouped by owner with the docs of the same symbols.
--- Returns nil if `db` holds no parse for `hash` or cannot be read.
local function read_members(db: Sqlite.Handle, hash: string): source.Members?
  local parsed, _ = db:rows("SELECT 1 FROM parsed WHERE source_hash = ?1", { { text = hash } })
  if parsed == nil or #parsed == 0 then return nil end
  local rows, _ = db:rows(
    "SELECT owner, name, kind, scope, type, coalesce((SELECT text FROM docs WHERE docs.source_hash = members.source_hash " ..
      "AND docs.source_symbol IN (members.owner || '.' || members.name, members.owner || ':' || members.name) " ..
      "ORDER BY length(text) DESC LIMIT 1), '') FROM members WHERE source_hash = ?1 ORDER BY ordinal",
    { { text = hash } })
  if rows == nil then return nil end
  return members_of_rows(rows)
end

--- Returns the types and members declared by the binary's own module `name`, from `members` in the tool's database
--- ([`internal.build.writer`]'s `insert_members`), with the docs of their symbols. Reads from the last database in
--- the view's `store` (the tool's own database). Caches rows by module and module hash, so a hit reads only the hash.
--- Returns nil if `name` is not a `cosmic.*` module, if the tool carries no members for the module (a module
--- generated from another file has none), or if the database cannot be read (such as a tool without that table).
local function carried_members(src: source.View, name: string): source.Members?
  if not LibraryNames.has(name) then return nil end
  local databases = src.store or Store.databases()
  local held = databases[#databases]
  if held == nil then return nil end
  local named, _ = held:rows("SELECT CAST(source_hash AS TEXT) FROM modules WHERE path = ?1",
    { { text = name } })
  if named == nil then return nil end
  local first_row = named[1]
  if first_row == nil then return nil end
  local kept = src.carried_rows[name]
  if kept ~= nil and kept.hash == first_row:text(1) then return kept.rows end
  local rows, _ = held:rows(
    "SELECT owner, name, kind, scope, type, doc FROM members WHERE module = ?1 ORDER BY ordinal", { { text = name } })
  if rows == nil or #rows == 0 then return nil end
  local made = members_of_rows(rows)
  if src.carried_rows[name] == nil then
    if src.carried_rows_count >= MADE_HELD then
      src.carried_rows = {}
      src.carried_rows_count = 0
    end
    src.carried_rows_count = src.carried_rows_count + 1
  end
  src.carried_rows[name] = { hash = first_row:text(1), rows = made }
  return made
end

--- Returns the types and members declared by module `name`, from the rows derived from its text: `given` if supplied
--- (the text a check read, not text being typed), otherwise the open document if open or the working database
--- otherwise. Uses the staged file's rows when the text matches the staged file and the rows belong to the running
--- analyzer; any other text is derived once per text into the scratch database, as [`source.places`] does. A module
--- generated from another file (`mapped`) uses the rows of its text. If the database lists no module for `name`,
--- looks among the binary's own modules in the rows the tool carries ([`carried_members`]). Returns nil if the module
--- is not listed or the text does not parse.
function source.members(src: source.View, name: string, open: source.Open, given?: string): source.Members?
  local found = src.modules[name]
  if found == nil then return carried_members(src, name) end
  if found.file:match("%.tmpl$") ~= nil then return nil end
  local opened = open(found.file)
  local text: string? = nil
  if found.origin ~= "tree" then
    local written = written_of(src, found)
    if written ~= nil then text = written.text end
  else
    text = reader_of(src, found, opened)()
  end
  if text == nil then return nil end
  local hash = found.source_hash
  if opened ~= nil then hash = opened.hash end
  if given ~= nil and given ~= text then
    text = given
    hash = Hash.hex_sha256(given)
  end
  if hash == found.source_hash and src.stubs then
    local db, _ = database(src)
    if db == nil then return nil end
    local held = read_members(db, hash)
    if held ~= nil then return held end
  end
  local scratch = scratch_of(src)
  if scratch == nil then return nil end
  derive(src, scratch, found.file, text, hash)
  return read_members(scratch, hash)
end

--- Releases scratch database entries for files whose text now matches the staged file, so `build.db` rows serve them
--- ([`source.places`]), such as after a stage or a document save.
local function settle(src: source.View)
  for file, held in pairs(src.scratched) do
    local staged = src.files[file]
    if staged == nil then
      -- A file absent from the tree (deleted or renamed) has no module to serve.
      source.release(src, file)
    elseif src.stubs and holds(held, staged.source_hash) then
      local db, _ = database(src)
      if db == nil then return end
      local _, derived = read_places(db, staged.source_hash)
      if derived then
        -- Only the staged text: the edit beside it keeps its rows.
        unmark(src, file, staged.source_hash)
        local scratch = src.scratch
        if scratch ~= nil and not held_by_another(src, staged.source_hash, file) then
          forget_rows(scratch, staged.source_hash)
        end
      end
    end
  end
end

--- Updates the session's view of the database as [`refreshed`] does, then releases scratch database entries for texts
--- now in the staged tree ([`settle`]).
function source.refresh(src: source.View)
  refreshed(src)
  settle(src)
end

--- Closes the databases. The working database is reopened on the next read, and the scratch database is recreated.
function source.close(src: source.View)
  local db = src.db
  if db ~= nil then
    local _, _ = db:close()
    src.db = nil
  end
  local scratch = src.scratch
  if scratch ~= nil then
    local _, _ = scratch:close()
    src.scratch = nil
  end
  src.scratched = {}
  src.underived = {}
  src.stub_only = {}
end

return source
