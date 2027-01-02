--- Checks the tree's markers ([`lang.ceilings`]). The build checks each module as it compiles it and refuses any
--- finding that no marker covers. When a marker allows more than its line has, the build records it beside the
--- compile, and [`tree_checked.compiled`] reports those. The two kinds of file that no compile reads have their own
--- passes: declaration files ([`tree_checked.declarations`]) and programs under a `testdata/` directory
--- ([`tree_checked.fixtures`]).

local Store = require("cosmic.store")
local check_memo = require("internal.build.check_memo")
local AnalysisSchema = require("lang.analysis_schema")
local work_schema = require("internal.build.work_schema")
local type Ast = require("lang.ast")
local Ceilings = require("lang.ceilings")
local Driver = require("lang.driver")
local Lexer = require("lang.lexer")
local Parser = require("lang.parser")
local Pipeline = require("internal.build.pipeline")
local Scopes = require("lang.scopes")
local TreeProgram = require("lang.tree_program")
local Hash = require("cosmic.hash")
local artifact = require("internal.build.artifact")
local _ = require("internal.build.reads.all")
local tree_common = require("internal.build.tree_checks.common")

local nth = tree_common.nth
local sources_of = tree_common.sources_of
local sink_of = tree_common.sink_of
local told_marks = tree_common.told_marks

local record tree_checked
end

--- What [`tree_checked.share_checks`] reads from the tool inside [`Store.alone`].
local record Coded
  mut code: string?
  mut trouble: string
end

--- Digest of every byte of the running tool ahead of its database (its core), read once, or nil and a reason if the
--- tool cannot be read.
local prefix_read = false
local prefix_digest: string? = nil
local prefix_trouble = "the tool's core could not be read"
local function prefix(): string?
  if not prefix_read then
    prefix_read = true
    local head, trouble = artifact.trusted_prefix()
    if head == nil then
      if trouble ~= "" then prefix_trouble = trouble end
    else
      prefix_digest = Hash.hex_sha256(head)
    end
  end
  return prefix_digest
end

--- Returns the name of the running tool's core for salting a memo whose result depends on what the core does (its
--- globals and declarations). Uses [`check_memo.core_name`]: on CI this is the digest of every byte of the tool ahead
--- of its database, and elsewhere its declarations. Returns nil and an error message if the bytes are to name it and the tool cannot be read.
function tree_checked.core_digest(): string?, string
  local name = check_memo.core_name(prefix)
  if name == nil then return nil, prefix_trouble end
  return name, ""
end

--- Shares this process's memoed check rows with the host's other checkouts ([`internal.build.check_memo`]) under the
--- code this tool checks with: the bytecode of the modules `cosmic fix` loads (read from the tool's own database, not
--- a projection attached ahead of it) and every byte of the tool ahead of that database. Returns whether sharing is
--- active, and an error message if the tool could not be read or the shared file could not be opened. A run that does
--- not share according to its environment returns false and "".
function tree_checked.share_checks(): boolean, string
  local path = check_memo.shared_path()
  if path == nil then return check_memo.share(nil) end
  local core, core_trouble = tree_checked.core_digest()
  if core == nil then
    local _, _ = check_memo.share(nil)
    return false, core_trouble
  end
  local coded: Coded = { code = nil, trouble = "" }
  Store.alone(function()
    coded.code, coded.trouble = check_memo.code_of(core)
  end)
  local code = coded.code
  if code == nil then
    local _, _ = check_memo.share(nil)
    return false, coded.trouble
  end
  return check_memo.share(path, { code = code })
end

--- Returns the stale markers recorded in `stale_marks` of the working database `db` for modules the build just
--- compiled: markers that allow more than their line has. A stage reports only the markers of files it checks, so an
--- `untyped` marker in a test or example (which no rule of the discipline reads) is not reported. Also lists any
--- module in the tree with no standing compile, because nothing then says what its markers hold. If `only` is given
--- (a set of file paths under the root), reports only those files.
function tree_checked.compiled(db: work_schema.Database, marking?: Ceilings.Marking, only?: {string: boolean}): {string}
  local compiles = AnalysisSchema.not_declaration("i.kind") .. " AND i.kind <> 'vendor'"
  local files, trouble = db:rows("SELECT i.file, EXISTS (SELECT 1 FROM plan AS p JOIN compiled AS c " ..
      "INDEXED BY compiled_by_checks ON c.key = p.key AND c.seen >= 0 WHERE p.path = i.path) " ..
      "FROM inputs AS i WHERE " .. compiles .. " ORDER BY i.file")
  if files == nil then return { "reading the compiles: " .. tostring(trouble) } end
  local spots, spots_trouble = db:rows("SELECT i.file, s.stage, s.code, s.line, s.count FROM plan AS p " ..
      "JOIN stale_marks AS s ON s.key = p.key JOIN inputs AS i ON i.path = p.path AND " .. compiles ..
      " ORDER BY i.file, s.ordinal")
  if spots == nil then return { "reading the stale markers: " .. tostring(spots_trouble) } end
  local stale: mut {string: mut {Ceilings.Spot}} = {}
  for _, row in ipairs(spots) do
    local file = row:text(1)
    local list = stale[file] or {}
    stale[file] = list
    local spot: Ceilings.Spot = { file = file, stage = row:text(2), code = row:text(3), line = row:integer(4), count = row:integer(5) }
    list[#list + 1] = spot
  end
  local out: mut {string} = {}
  for _, row in ipairs(files) do
    local file = row:text(1)
    if only == nil or only[file] == true then
      if row:integer(2) == 0 then
        out[#out + 1] = file .. ": the build kept no compile of it, so its markers were not judged"
      end
      for _, line in ipairs(told_marks(file, { lines = {}, unmarked = {}, stale = stale[file] or {} }, sink_of(marking))) do
        out[#out + 1] = line
      end
    end
  end
  return out
end

--- Returns the modules for the `.d.tl` inputs in the working database `db`, ordered by file. If `only` is given,
--- includes only the files it names.
local function declaration_modules(db: work_schema.Database, only?: {string: boolean}): {string}?, string
  local rows, trouble = db:rows("SELECT path, file FROM inputs WHERE " .. AnalysisSchema.declaration("kind") ..
      " AND file GLOB '*.d.tl' ORDER BY file")
  if rows == nil then return nil, tostring(trouble) end
  local modules: mut {string} = {}
  for _, row in ipairs(rows) do
    if only == nil or only[row:text(2)] == true then modules[#modules + 1] = row:text(1) end
  end
  return modules, ""
end

--- Returns a build of the inputs of `db` that lowers declarations without checking bodies, treating `root` as
--- cosmic's own tree if `own` is true.
local function declared_build(root: string, db: work_schema.Database, own: boolean): Pipeline.Built?, string
  local options, trouble = Pipeline.options(root, own)
  if options == nil then return nil, trouble end
  options.types = false
  return Pipeline.build(db, options)
end

--- Checks the declaration files of cosmic's own tree at `root` from the inputs of the working database `db`. A
--- declaration file compiles to nothing, so its scopes and declarations are checked against its markers here in the
--- program the build reads ([`internal.build.pipeline`]). A declaration the build writes from a header holds no
--- marker and is excluded. The globals ([`lang/prelude.d.tl`], [`lang/stdlib.d.tl`]) are not inputs: every module is
--- read with them. If `only` is given (files by their path under the root), checks only those files, and builds
--- nothing if none are declaration files.
function tree_checked.declarations(root: string, db: work_schema.Database, marking?: Ceilings.Marking,
                                   only?: {string: boolean}): {string}
  local modules, trouble = declaration_modules(db, only)
  if modules == nil then return { "reading the declaration files: " .. trouble } end
  if #modules == 0 then return {} end
  local built, built_trouble = declared_build(root, db, true)
  if built == nil then return { built_trouble } end
  local out: mut {string} = {}
  built.build:lower(modules)
  for _, module in ipairs(modules) do
    local result = built.build:result(module, false)
    if result == nil then
      out[#out + 1] = module .. ": the build has no such declaration"
    else
      local stale: mut {Ceilings.Spot} = {}
      local lines: mut {Ceilings.Line} = {}
      for _, line in ipairs(built.build:held(result, true, nil, stale)) do
        lines[#lines + 1] = { text = line.text, count = line.count }
      end
      for _, line in ipairs(told_marks(result.source.filename, { lines = lines, unmarked = {}, stale = stale },
          sink_of(marking))) do
        out[#out + 1] = line
      end
    end
  end
  return out
end

--- Returns the errors in the declaration files listed in `only` (each by its path under `root`) for a project at
--- `root` that is not cosmic's own tree, from the inputs of its working database `db`. No compile reports these
--- errors because a declaration file compiles to nothing, and modules that use it do not report them. A project has
--- no markers, so every error is reported, with one list of lines for each file that has an error. A project with no
--- such file costs a query.
function tree_checked.project_declarations(root: string, db: work_schema.Database, only: {string: boolean}): {{string}}
  local modules, trouble = declaration_modules(db, only)
  if modules == nil then return { { "reading the declaration files: " .. trouble } } end
  if #modules == 0 then return {} end
  local built, built_trouble = declared_build(root, db, false)
  if built == nil then return { { built_trouble } } end
  local out: mut {{string}} = {}
  built.build:lower(modules)
  for _, module in ipairs(modules) do
    local result = built.build:result(module, false)
    if result ~= nil then
      local told = Driver.texts(built.build:held(result, false))
      if #told > 0 then out[#out + 1] = told end
    end
  end
  return out
end

--- Checks the `.tl` files under `root` that the build does not stage (`db` is its working database) and returns any
--- findings. The files expected there are the programs under a `testdata/` directory, which a test reads as text or
--- places in a project of its own. Only the scopes of such a file are checked against its markers. No other stage
--- checks these files or reports its markers in them, because a file may require what its test's project gives it.
--- Any other unstaged file is also listed, because nothing compiles or checks it. If `only` is given (files by their
--- path under `root`), checks only those files.
function tree_checked.fixtures(root: string, db: work_schema.Database, marking?: Ceilings.Marking,
                               only?: {string: boolean}): {string}
  local rows, trouble = db:rows("SELECT file FROM inputs")
  if rows == nil then return { "reading the staged files: " .. tostring(trouble) } end
  local staged: mut {string: boolean} = {}
  for _, row in ipairs(rows) do
    staged[row:text(1)] = true
  end
  local files, files_trouble = sources_of(root, function(file: string): boolean
    return staged[file] ~= true and (only == nil or only[file] == true)
  end)
  if files == nil then return { "reading the sources: " .. files_trouble } end
  local given = TreeProgram.tree_globals(root)
  local declared = Driver.globals(given.sources, given.adjust)
  local out: mut {string} = {}
  for _, row in ipairs(files) do
    local file, source = nth(row, 1), nth(row, 2)
    if not TreeProgram.skipped(file) then
      out[#out + 1] = file .. ": the build does not stage it, so nothing compiles or checks it"
    end
    local dialect: Ast.Dialect = if file:match("%.d%.tl$") then "decl" else "tl" end
    local parsed = Parser.parse(Lexer.lex(source, file), file, dialect)
    local findings: mut {Ceilings.Finding} = {}
    for _, e in ipairs(Scopes.build(parsed.chunk, file, declared).errors) do
      findings[#findings + 1] = { code = e.code, y = e.y, x = e.x, msg = e.msg, fix = e.fix }
    end
    for _, line in ipairs(told_marks(file, Ceilings.marked("scoped", file, source, findings, Scopes.codes, "scopes"),
        sink_of(marking))) do
      out[#out + 1] = line
    end
  end
  return out
end

return tree_checked
