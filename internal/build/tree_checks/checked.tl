--- What the markers of the tree hold ([`internal.build.ceilings`]). The build judges each module as it compiles it, and
--- refuses a finding no marker holds; a marker that holds more than its line has it keeps beside the compile, and
--- [`tree_checked.compiled`] tells those. The two kinds of file no compile reads have a pass each: the declaration files
--- ([`tree_checked.declarations`]) and the programs under a `testdata/` directory ([`tree_checked.fixtures`]).

local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local check_memo = require("internal.build.check_memo")
local AnalysisSchema = require("internal.build.analysis_schema")
local work_schema = require("internal.build.work_schema")
local type Ast = require("lang.ast")
local Ceilings = require("internal.build.ceilings")
local Markers = require("internal.build.markers")
local Driver = require("internal.build.driver")
local Lexer = require("lang.lexer")
local Parser = require("lang.parser")
local Pipeline = require("internal.build.pipeline")
local Scopes = require("lang.scopes")
local TreeProgram = require("internal.build.tree_program")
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

--- What [`tree_checked.share_checks`] read of the tool, inside [`Store.alone`].
local record Coded
  mut code: string?
  mut trouble: string
end

--- The digest of every byte of the running tool ahead of its database, its core, read once; nil and why where the tool
--- cannot be read.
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

--- The running tool's core as a memo whose result turns on what the core does (its globals, the declarations it
--- carries) names it in its salt ([`check_memo.core_name`]: on CI the digest of every byte of the tool ahead of its
--- database, elsewhere its declarations); nil and why where the tool cannot be read.
function tree_checked.core_digest(): string?, string
  local name = check_memo.core_name(prefix)
  if name == nil then return nil, prefix_trouble end
  return name, ""
end

--- Shares the rows of this process's memoed checks with the host's other checkouts ([`internal.build.check_memo`]), under the
--- code this tool checks with: the bytecode of the modules `cosmic fix` loads, read from the tool's own database and
--- not a projection attached ahead of it, and every byte of the tool ahead of that database. Returns whether they are
--- shared, and why not where the tool could not be read or the shared file not opened; a run that shares none by
--- its environment returns false and "".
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
    coded.code, coded.trouble = check_memo.code_of({ requires = check_memo.tool.requires, bytecode = check_memo.tool.bytecode,
      holds = check_memo.tool.holds, source = check_memo.tool.source, core = core })
  end)
  local code = coded.code
  if code == nil then
    local _, _ = check_memo.share(nil)
    return false, coded.trouble
  end
  return check_memo.share(path, { code = code })
end

--- What [`tree_checked.markers`] found: the lines that refuse, and the markers each file holds of each code, which the ratchet
--- holds to the merge base ([`internal.build.ceilings_base`]).
local record Marked
  mut lines: mut {string}
  --- File to code to the count of findings its markers hold.
  mut counts: mut {string: {string: integer}}
end

--- The markers of the tree at `root`: the counts of each file's markers by `<stage> <code>`, the ratchet's side of the tree.
--- The counts of a file are kept in `memo` under its text and the code that reads markers: lexing every file that mentions
--- one took two seconds of each run.
function tree_checked.markers(root: string, memo?: Sqlite.Handle): Marked
  local out: Marked = { lines = {}, counts = {} }
  local files, trouble = sources_of(root)
  if files == nil then
    out.lines[1] = "reading the sources: " .. trouble
    return out
  end
  local salt = ""
  if memo ~= nil then
    salt = check_memo.salt(root, { "internal/build/markers.tl", "internal/build/check_memo.tl", "internal/build/tree_checks/checked.tl" },
      "markers 1")
    local _, _ = check_memo.prepare(memo, "markers")
  end
  for _, entry in ipairs(files) do
    local file, source = nth(entry, 1), nth(entry, 2)
    if Markers.mentions(source) then
      local key = if memo ~= nil then check_memo.key(salt, file, source) else "" end
      local text = if memo ~= nil then check_memo.get(memo, "markers", key) else nil end
      local held: mut {string: integer} = {}
      if text ~= nil then
        for _, row in ipairs(check_memo.decode(text)) do
          local count = math.tointeger(tonumber(row[2] or ""))
          if row[1] ~= nil and count ~= nil then held[row[1]!] = count end
        end
      else
        local rows: mut {{string}} = {}
        for code, count in pairs(Markers.counts(source, file)) do
          held[code] = count
          rows[#rows + 1] = { code, tostring(count) }
        end
        table.sort(rows, function(a: {string}, b: {string}): boolean
          return (a[1] or "") < (b[1] or "")
        end)
        if memo ~= nil then check_memo.put(memo, "markers", key, check_memo.encode(rows)) end
      end
      if next(held) ~= nil then
        out.counts[file] = held
      end
    end
  end
  if memo ~= nil then
    check_memo.finish(memo, "markers")
  end
  return out
end

--- The stale markers of the modules the build compiled, which each compile kept as it held its module to them
--- (`stale_marks`), from the working database `db` the build has just written: a marker that holds more than its line has.
--- A stage tells only the markers of a file it judges: an `untyped` marker of a test or an example, which no rule of the
--- discipline reads, is not told. A module of the tree with no compile that stands is listed too, since nothing then says what its markers hold.
--- Given `only` (files by their path under the root), it tells those files alone.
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

--- The modules of the `.d.tl` inputs of the working database `db`, in order of file: of those `only` names, where given.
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

--- The build of the inputs of `db` that lowers declarations and checks no body: of cosmic's own tree at `root` where `own`.
local function declared_build(root: string, db: work_schema.Database, own: boolean): Pipeline.Built?, string
  local options, trouble = Pipeline.options(root, own)
  if options == nil then return nil, trouble end
  options.types = false
  return Pipeline.build(db, options)
end

--- The declaration files of the tree at `root`, cosmic's own, from the inputs of the working database `db`: a declaration
--- file is compiled to nothing, so its scopes and declarations are held to its markers here, in the program the build
--- reads ([`internal.build.pipeline`]). A declaration the build writes from a header holds no marker, and is left out. The
--- globals ([`lang/prelude.d.tl`], [`lang/stdlib.d.tl`]) are no input: every module is read with them.
--- Given `only` (files by their path under the root), it judges those files alone, and builds nothing where none is one.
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

--- The errors of the declaration files `only` names (each by its path under `root`) of a project at `root` that is not
--- cosmic's own tree, from the inputs of its working database `db`: no compile reports them, since a declaration file is
--- compiled to nothing, and a module that uses it is not told of them. A project has no markers, so each error is told: a
--- list of lines for each file that has one. A project with no such file costs a query.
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

--- The `.tl` files under `root` the build does not stage (`db` is its working database): the programs under a `testdata/`
--- directory, which a test reads as text or places in a project of its own. Their scopes are held to their markers, and
--- no other stage judges them, or tells a marker of its own there: a file may require what its test's project gives it. Any other file the build does not stage is
--- listed, since nothing compiles or checks it.
--- Given `only` (files by their path under `root`), it judges those files alone.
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
