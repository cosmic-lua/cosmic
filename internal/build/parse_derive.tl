--- Parses the staged tree: reads each source not yet parsed and writes its rows.
---
--- THIS MODULE IS A ROOT OF THE ANALYZER'S IDENTITY ([`internal.build.code_walk`]'s `analyzer_roots`), which keys
--- every stored parse. A stored parse remains valid while the source of every module reached from here is unchanged.
--- Everything that decides the rows of a parse, or whether a source has any, therefore lives here or is required from
--- here: which files of `inputs` are sources and under what names ([`ParseDerive.entries`], [`SourceParse.tree`]),
--- the lexer and parser ([`lang.source_parse`]), the syntax tree readers and row-writing statements
--- ([`internal.build.syntax_derivation`]), the line reported for a syntax error ([`SourceParse.line`]), and syntax
--- error repair. [`internal.build.importer`] chooses when to run this module and takes no part in what it writes.
---
--- Nothing here requires the checker ([`lang.check`]) or any module that does, including type imports, so editing the
--- checker does not re-parse anything. [`internal.build.pipeline`], [`lang.tree_program`] and [`lang.error_render`]
--- hold the pieces they share with a compile from here.
local Analyzer = require("internal.build.syntax_analyzer")
local Ast = require("lang.ast")
local Declarations = require("lang.declarations")
local ShapeKey = require("internal.build.shape_key")
local Node = require("lang.syntax_node")
local SourceParse = require("lang.source_parse")
local Sqlite = require("cosmic.sqlite")
local SyntaxDerivation = require("internal.build.syntax_derivation")
local Doctest = require("internal.build.doctest")
local type Derivation = require("internal.build.derivation")

local record ParseDerive
  --- Records whether the tree was refused for its contents (a declaration beside its source, a source that does not
  --- parse, or a policy the build cannot read) rather than for an error reading it.
  record Refusal
    mut refused: boolean
  end

  --- What `inputs` stages for the checker: the files and their text (the tree's own and those written from it) as
  --- [`SourceParse.tree`] takes them, and the kind of each file.
  record Staged
    entries: {{string}}
    kinds: {string: string}
  end

  --- Returns the staged entries from `inputs` in `db`. Returns nil and an error message if a row cannot be read or if
  --- [`SourceParse.declared`] refuses the tree; when the tree is refused and `refusal` is given, sets
  --- `refusal.refused`. `own` is true if the tree is cosmic's own.
  entries: function(db: Sqlite.Handle, own: boolean, refusal?: Refusal): Staged?, string

  --- Reads the sources `fresh` ([`internal.build.derivation`]'s `fresh`) as written and writes the rows of each
  --- ([`internal.build.syntax_derivation`]) into `db` beside the others. Counts each in `tally` and lists it in
  --- `made`. A source that does not parse is listed in `broken` when `broken` is given, and otherwise stops the
  --- derive; its message uses [`SourceParse.line`], or the guide's own line for a guide.
  derive: function(db: Sqlite.Handle, own: boolean, fresh: {Derivation.Fresh}, tally: Derivation.Parses,
    made: mut {Derivation.Source}, broken?: mut {Derivation.Broken}, refusal?: Refusal, given?: Staged): boolean, string
end

local skipped = SourceParse.skipped

--- Returns the errors from [`SourceParse.declared`] for `entries`, excluding programs in a `testdata/` directory, or
--- "" if there are none. `own` is true if the tree is cosmic's own.
local function declared(entries: {{string}}, own: boolean): string
  return SourceParse.declared(entries, skipped, own)
end

--- A row of the `inputs` view, under the file it is sorted by.
local record Input
  file: string
  row: Sqlite.Row
end

function ParseDerive.entries(db: Sqlite.Handle, own: boolean, refusal?: ParseDerive.Refusal): ParseDerive.Staged?, string
  -- Sorted here and not by an ORDER BY, which carries every source (31 MB in cosmic's tree) through SQLite's sorter
  -- and spills it to a temp file: 56 ms against 29 ms.
  local rows, trouble = db:rows("SELECT file, path, kind, origin, source FROM inputs WHERE kind <> 'vendor'")
  if rows == nil then
    return nil, tostring(trouble)
  end
  local inputs: mut {Input} = {}
  for _, row in ipairs(rows) do
    inputs[#inputs + 1] = { file = row:text(1), row = row }
  end
  table.sort(inputs, function(a: Input, b: Input): boolean return a.file < b.file end)
  local entries: mut {{string}} = {}
  local kinds: mut {string: string} = {}
  for _, input in ipairs(inputs) do
    local row = input.row
    local file, path, kind, origin, source = input.file, row:text(2), row:text(3), row:text(4), row:text(5)
    if origin == "syscalls" then
      -- The declaration is the file of the module, named for the header it is written from.
      local named = (path:gsub("%.", "/")) .. ".d.tl"
      entries[#entries + 1] = { named, source, path, file }
      kinds[named] = kind
    elseif origin == "tree" then
      entries[#entries + 1] = { file, source }
      kinds[file] = kind
    else
      entries[#entries + 1] = { file, source, path }
      kinds[file] = kind
    end
  end
  local refused = declared(entries, own)
  if refused ~= "" then
    if refusal ~= nil then refusal.refused = true end
    return nil, refused
  end
  return { entries = entries, kinds = kinds }, ""
end

--- Returns [`SourceParse.line`] for `problem` in `source` of `file`. If `source` is a module written from a guide
--- ([`internal.build.doctest`]), reports the guide's own line, or notes when the location is in the code written
--- around the examples.
local function told(file: string, problem: SourceParse.Problem, source: string): string
  if not Doctest.made(source) then return SourceParse.line(file, problem) end
  local said = Doctest.syntax_words(source, problem.msg) .. " (" .. problem.code .. "): " .. Doctest.syntax_words(source, problem.fix)
  local place = Doctest.syntax_place(source, problem.y, problem.x)
  if place == nil then
    return file .. ": the helpers internal/build/doctest/generate.tl adds to every guide, generated line " ..
      tostring(problem.y) .. ":" .. tostring(problem.x) .. ": " .. said
  end
  return file .. ":" .. tostring(place.line) .. ":" .. tostring(place.column) .. ": " .. said
end

--- The most sources that are parsed without the generational collector.
local FEW_SOURCES <const> = 8

--- Restores the garbage collector to the `previous` mode returned when switching to generational mode, or leaves it as
--- it is if `previous` is "".
local function restore_collector(previous: string)
  if previous == "incremental" then
    collectgarbage("incremental")
  end
end

function ParseDerive.derive(db: Sqlite.Handle, own: boolean, fresh: {Derivation.Fresh}, tally: Derivation.Parses,
                            made: mut {Derivation.Source}, broken?: mut {Derivation.Broken}, refusal?: ParseDerive.Refusal,
                            given?: ParseDerive.Staged): boolean, string
  -- `given` is the tree staged by another database, used when parsing into a database that holds no source: a copy of
  -- the process that parses some of the tree's sources into a database of its own ([`internal.build.importer`]'s
  -- `parse_at_once`).
  local staged, trouble: ParseDerive.Staged?, string = given, ""
  if staged == nil then staged, trouble = ParseDerive.entries(db, own, refusal) end
  if staged == nil then
    return false, trouble
  end
  local index = SourceParse.tree(staged.entries, staged.kinds)
  -- A source is found by the name of its file in the database, which for a declaration written from a header is the header's.
  local by_file: mut {string: SourceParse.Source} = {}
  for _, source in ipairs(index.sources) do
    local named = source.filename
    if source.pinned ~= "" then
      named = source.pinned
    end
    by_file[named] = source
  end
  -- Each source is read once and its rows kept: the garbage of one is freed as the next is read, and not when the heap has
  -- doubled. The collector goes back to the mode it was in. Each switch collects the whole heap, which costs more than
  -- it saves when there are few sources.
  local previous = if #fresh > FEW_SOURCES then collectgarbage("generational") else "" end
  for _, one in ipairs(fresh) do
    -- A file the program leaves out (a fixture of a test) is read as written, as a module of its own.
    local source = by_file[one.file]
    if source == nil then
      local dialect: Ast.Dialect = "tl"
      if one.file:match("%.d%.tl$") ~= nil then
        dialect = "decl"
      end
      source = SourceParse.source(Declarations.module_of(one.file), one.file, one.source, dialect)
    end
    local read = SourceParse.parse(source)
    if #read.syntax > 0 then
      local lines: mut {string} = {}
      for _, p in ipairs(read.syntax) do
        lines[#lines + 1] = told(one.file, p, read.text)
      end
      local message = table.concat(lines, "\n")
      if broken == nil then
        restore_collector(previous)
        if refusal ~= nil then refusal.refused = true end
        return false, message
      end
      local repaired = SourceParse.repaired(source, read)
      broken[#broken + 1] = { source_hash = one.source_hash, file = one.file, message = message, repaired = repaired }
    else
      -- A policy the build cannot read is the tree's refusal; a row that cannot be written, the host's failure.
      local scoped = Node.scope(read.chunk, one.file)
      local analysis, unread = Analyzer.analysis_of(read.chunk, scoped, read.text, one.file)
      if analysis == nil then
        restore_collector(previous)
        if refusal ~= nil then refusal.refused = true end
        return false, told(one.file, unread, read.text)
      end
      local put, why = SyntaxDerivation.insert(db, one.source_hash, one.file, read.text, read.chunk, one.mapped, nil,
        { scoped = scoped, analysis = analysis })
      if not put then
        restore_collector(previous)
        return false, why
      end
      -- Records from the current parse what compiling a module that requires this module reads from it
      -- ([`internal.build.plans`]).
      if source.dialect == "tl" then
        local _, _ = db:run("INSERT OR REPLACE INTO shapes (source_hash, digest, reads) VALUES (?1, ?2, ?3)",
          { { text = one.source_hash }, { text = ShapeKey.parsed(read.chunk) }, { text = ShapeKey.reads(read.chunk) } })
      end
      tally.parsed = tally.parsed + 1
      made[#made + 1] = { source_hash = one.source_hash, mapped = one.mapped }
    end
  end
  restore_collector(previous)
  return true, ""
end

return ParseDerive
