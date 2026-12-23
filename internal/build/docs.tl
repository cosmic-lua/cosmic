--- What the databases say about a symbol, for `cosmic docs` and `cosmic uses` ([`cmd/cosmic/docs.tl`], [`cmd/cosmic/uses.tl`]), as [`cosmic.doc`] reads the shipped
--- `docs`, `uses` and `links` tables, asked of every database the store searches and of a project's own
--- `cosmic.db` when the working directory holds one. What is the tool's alone is here: which databases those are,
--- the tool's verbs as the commands a page shows the options of, and who may require a module of the tree.

local build_paths = require("internal.build.paths")
local Doc = require("cosmic.doc")
local Fs = require("cosmic.fs")
local help_source = require("internal.build.help_source")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local AnalysisSchema = require("internal.build.analysis_schema")
local positions = require("internal.build.positions")
local symbols = require("internal.cosmic.symbols")
local tree = require("internal.build.tree")

local logger = require("internal.build.logger")
local log = logger.log
local bind = require("internal.build.bind")
-- Declares what text this module reads ([`internal.build.code_walk`]'s `markers`): all.
local _ = require("internal.build.reads.all")

local record docs
  --- The databases a lookup reads, in order, and which of them, by
  --- index, are public sources: what `view` takes.
  record Sources
    handles: {Sqlite.Handle}
    public: {boolean}
    --- The handles `databases` opened itself, which its caller closes;
    --- the store's own are not among them.
    opened: {Sqlite.Handle}
  end
  --- What a caller already knows of the project `databases` reads, so it
  --- looks at none of the project's paths: its build directory, nil
  --- where it has none, and whether it is cosmic's own tree.
  record Known
    directory: string?
    own_tree: boolean
  end
end

local text = bind.text

--- What `cosmic docs --json` prints for `words` in `view`: each entry of [`Doc.records`] as a JSON object a line,
--- its absent fields left out, with `stale` true on each where `stale` is set. Nil and a [`Failure`] where a database
--- cannot be read or an entry cannot be encoded; `said` is empty.
function docs.record_lines(view: Doc.View, words: {string}, stale?: boolean): (Doc.Answer) | (nil, Failure)
  local records, trouble = Doc.records(view, words, { stale = stale })
  if records == nil then return nil, trouble end
  local lines: mut {string} = {}
  for _, entry in ipairs(records.entries) do
    local object: mut {string: Json.Value} = {
      query = entry.query, exact = entry.exact, module = entry.module, symbol = entry.symbol, kind = entry.kind,
      signature = entry.signature, text = entry.text,
    }
    local function put(name: string, value: (string | integer | boolean)?)
      if value ~= nil then object[name] = value end
    end
    put("closed", entry.closed)
    put("stale", entry.stale)
    put("file", entry.file)
    put("line", entry.line)
    put("code", entry.code)
    put("verb", entry.verb)
    put("respelled", entry.respelled)
    local line, encode_trouble = Json.encode(object)
    if line == nil then return nil, encode_trouble end
    lines[#lines + 1] = line
  end
  return { lines = lines, found = records.found, said = "" }
end

--- Says once a process, on stderr, that the projection at `path`, which
--- `other` wrote ([`writer.other_code`]), is read none of. `root` is the
--- project it belongs to, where that is known: the directory to build in.
local function tell_other_code(path: string, other: string, root: string?)
  if not require("internal.build.work").first_time("projection other_code " .. other, path) then
    return
  end
  local remedy = "`cosmic test` in the project writes it again"
  local whose = path
  if root ~= nil then
    remedy = "`cd " .. root .. " && cosmic test` writes it again"
    whose = root .. "'s build, " .. path
  end
  log:complain(whose .. " was written by " .. other .. "; reading none of it, which this " ..
      "tool's code may misread, and answering from this tool's own databases: " .. remedy)
end

--- Says once a process, on stderr, that the projection at `path` is read
--- none of, which code wrote it being unread for `trouble`.
local function tell_unread_code(path: string, trouble: string)
  if not require("internal.build.work").first_time("projection other_code unread", path) then
    return
  end
  log:complain(path .. ": reading which code wrote it: " .. trouble .. "; reading none of it, " ..
      "and answering from this tool's own databases")
end

--- The database of a project's documentation at `path`, open, or nil where it cannot be read or other code than this
--- process's wrote it, which is said once. `project` is the project it belongs to, where that is known.
local function project_database(path: string, project: string?): Sqlite.Handle?
  -- The project's own build is best effort: one that cannot be opened
  -- or read (a directory, a file that is not a database, one a build
  -- is rewriting) is left out, so help and docs still read from the
  -- binary's own databases rather than failing on a stale output.
  local own, _ = Sqlite.open(path)
  if own == nil then return nil end
  local readable, _ = Doc.documented(own)
  if readable ~= nil then
    -- One written by other code than this process runs is left out
    -- too, said once: what that code wrote may mean other than this
    -- code takes it to.
    local other, other_trouble = require("internal.build.writer").other_code(own, require("internal.build.rebuild").compiled_by())
    if other == nil and other_trouble == "" then return own end
    if other ~= nil then
      tell_other_code(path, other, project)
    else
      tell_unread_code(path, other_trouble)
    end
  end
  local _, _ = own:close()
  return nil
end

--- The databases a lookup reads, in order: the project's own
--- `cosmic.db` when there is one, with the rows kept of the modules
--- its last build has no rows of ([`internal.build.left_rows`]), then every
--- database the store searches. A module found in an earlier one hides the same module in
--- a later one, so a project's build is responsible for its own
--- modules and the binary for the standard library. The project's own
--- is left out where other code than this process's wrote it
--- ([`writer.other_code`]), as where it cannot be read.
--- @param store the store's databases, [`Store.databases()`] unless the
--- caller hands it others, as a test of databases of its own does
--- @param at the project's directory, the working directory when nil
--- @param known what the caller knows of the project, which `at` is then
---   not read for
function docs.databases(store?: {Sqlite.Handle}, at?: string, known?: docs.Known): docs.Sources
  local out: mut {Sqlite.Handle} = {}
  local public: mut {boolean} = {}
  local opened: mut {Sqlite.Handle} = {}
  local directory: string? = nil
  local own_tree = false
  local project: string? = nil
  if known ~= nil then
    directory, own_tree = known.directory, known.own_tree
  else
    local root, root_trouble = Fs.absolute(at or ".")
    assert(root ~= nil, tostring(root_trouble))
    project = root
    -- A directory with no build directory to have one in has no build of
    -- its own; one whose build directory cannot be named is looked up in
    -- the binary's databases too, as a stale build is below.
    local optional, _ = build_paths.optional(root)
    directory = optional
    local standing, tree_trouble = tree.standing(root)
    assert(standing ~= nil, tree_trouble)
    own_tree = standing.own
  end
  if directory ~= nil then
    local layout = build_paths.under(directory)
    -- The modules the last build has no rows of come after it, which hides those it holds.
    for _, path in ipairs({ layout.projection, layout.left }) do
      local own = if assert(Fs.status(path)).exists then project_database(path, project) else nil end
      -- Where the projection is not read, neither is what is kept beside it, which the same code wrote.
      if own == nil then break end
      out[#out + 1] = own
      public[#public + 1] = false
      opened[#opened + 1] = own
    end
  end
  -- Outside cosmic's own tree the store's databases are public sources:
  -- a project sees its own code and the standard library, never the
  -- build that made the binary.
  local outside = not own_tree
  for _, db in ipairs(store or Store.databases()) do
    out[#out + 1] = db
    public[#public + 1] = outside
  end
  return { handles = out, public = public, opened = opened }
end

--- Who alone may require each module of the tree `db` holds, as [`Doc.Summary`]'s `closed` says it, by module: a
--- module of the `module` kind only, since a guide, a test or a program is required by none, and none the database
--- records as public ([`symbols.public_modules`]); absent for one any module may require. A mark is a hint, not the build's refusal: one that
--- cannot be judged, the database or the module's source not being read, is left off.
local function closed_in(db: Sqlite.Handle): {string: string}
  local out: mut {string: string} = {}
  local rows, _ = db:rows("SELECT path, file, kind FROM modules", {})
  if rows == nil then
    return out
  end
  local files: mut {string} = {}
  for _, row in ipairs(rows) do
    files[#files + 1] = row:text(2)
  end
  local entries = positions.entries(files)
  local read, _ = symbols.public_modules(db)
  local recorded = read or {}
  for _, row in ipairs(rows) do
    local module, file = row:text(1), row:text(2)
    -- What the database records as public any module may require, so it has no mark to judge.
    if row:text(3) == "module" and recorded[module] ~= true then
      -- Only a module of a closed directory is asked, so few sources are inflated. One whose source cannot be read, or
      -- is not held (a row written without it), cannot be judged, and counts as open, which leaves its mark off.
      local for_tree = false
      local reach = positions.reach(file, entries, function(): boolean
        local sources, _ = db:rows(
          "SELECT CAST(inflate(source) AS TEXT) FROM modules WHERE path = ?1 AND length(source) > 0",
          { text(module) })
        if sources == nil or #sources == 0 then return true end
        local source = sources[1]:text(1)
        for_tree = AnalysisSchema.declares_open(source) and not AnalysisSchema.declares_public(source)
        return AnalysisSchema.declares_open(source)
      end)
      if reach == nil and for_tree then
        out[module] = "for this tree alone"
      elseif reach ~= nil then
        local rule = if reach.internal then "internal to " else "private to " end
        out[module] = rule .. reach.within .. "/"
      end
    end
  end
  return out
end

--- [`Doc.view`] over `databases` as the tool asks it: with the tool's verbs for its commands and the modules of
--- a tree marked by who may require them ([`closed_in`]).
--- @param public which databases, by index, are public sources
function docs.view(databases: {Sqlite.Handle}, public?: {boolean}): Doc.View?, string
  local view, trouble = Doc.view(databases, public)
  if view == nil then
    return nil, tostring(trouble)
  end
  view.commands = help_source.verbs().commands
  view.marks = closed_in
  return view, ""
end

return docs
