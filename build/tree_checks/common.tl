--- What the checks of the tree share: the `.tl` sources of a tree, and the lines a check of markers tells.

local Fs = require("cosmic.fs")
local identity = require("build.identity")
local Ast = require("lang.ast")
local Ceilings = require("build.ceilings")
local SyntaxNode = require("build.syntax_node")
local TestReturns = require("build.test_returns")
local String = require("cosmic.string")
local Hash = require("cosmic.hash")
local Sqlite = require("cosmic.sqlite")
local build_paths = require("build.paths")
local work_schema = require("build.work_schema")
local importer = require("build.importer")
local _ = require("build.reads.all")
local TreeProgram = require("build.tree_program")

local record tree_common
end

--- Element `position` of `list`, a position taken from its bounds or from the rows a producer in this file made.
function tree_common.nth<T>(list: {T}, position: integer): T
  return (assert(list[position], "a position is within the list"))
end

--- The value kept under `key` in `map`, a key taken from `map` or set before it is read.
function tree_common.lookup_in<K is Key, V>(map: {K: V}, key: K): V
  return (assert(map[key], "the key is one of the map's"))
end

--- The sink of `marking`, if it has one.
function tree_common.sink_of(marking: Ceilings.Marking?): Ceilings.Sink?
  if marking == nil then
    return nil
  end
  return marking.sink
end

--- The lines that tell what `judged`, the markers of `file` against its findings, found: the findings no marker holds, then
--- each marker that holds what the line lacks, which `cosmic fix` removes. They go to `sink` as well, where it is given.
function tree_common.told_marks(file: string, judged: Ceilings.Judged, sink: Ceilings.Sink?): {string}
  local told: mut {string} = {}
  for _, line in ipairs(judged.lines) do
    told[#told + 1] = line
  end
  -- A caller that mends the stale markers does not tell them.
  if sink == nil or sink.mend ~= true then
    for _, spot in ipairs(judged.stale) do
      local line = file .. ":" .. tostring(spot.line) .. ": its marker holds " .. String.counted(spot.count, "finding") ..
        " of " .. spot.code .. " that the line no longer has; `cosmic fix` removes the marker"
      told[#told + 1] = line
    end
  end
  if sink ~= nil then
    for _, spot in ipairs(judged.unmarked) do
      sink.unmarked[#sink.unmarked + 1] = spot
    end
    for _, spot in ipairs(judged.stale) do
      sink.stale[#sink.stale + 1] = spot
    end
  end
  return told
end

--- The reads [`tree_common.holding`] keeps for its call, by root.
local record Held
  mut sources?: {{string}}
  mut bindings?: {{string}}
end
local held: mut {string: Held} = {}

--- Calls `run` with the tree at `root` read once for it: each check of [`build.tree_checks.checked`] that `run` makes
--- reads the same sources ([`tree_common.sources_of`]) and bindings ([`tree_common.bindings_of`]), which nothing writes
--- while the checks of one run read them.
function tree_common.holding(root: string, run: function())
  local outer = held[root]
  if outer == nil then held[root] = {} end
  local ok, why = pcall(run)
  if outer == nil then held[root] = nil end
  if not ok then error(why, 0) end
end

--- The bindings of C the tree's headers declare ([`build.tree_program`]'s [`bindings_of`]), once for a
--- [`tree_common.holding`] call.
function tree_common.bindings_of(root: string): {{string}}
  local kept = held[root]
  local had = if kept ~= nil then kept.bindings else nil end
  if had ~= nil then return had end
  local made = TreeProgram.bindings_of(root)
  if kept ~= nil then kept.bindings = made end
  return made
end

--- The `.tl` files of the tree at `root`, read from disk ([`tree_common.sources_of`]).
local function read_sources(root: string): {{string}}?, string
  local listed, trouble = Fs.walk(root, { skip = function(relative: string, name: string, kind: Fs.Kind): boolean
    return kind == "dir" and (name:sub(1, 1) == "." or relative == "vendor" or relative == "o" or
      identity.is_foreign_tree(relative))
  end })
  if listed == nil then
    return nil, tostring(trouble)
  end
  local out: mut {{string}} = {}
  for _, file in ipairs(listed) do
    if file:match("%.tl$") ~= nil and file ~= "lang/prelude.d.tl" and file ~= "lang/stdlib.d.tl" then
      local text, read_trouble = Fs.read(root .. "/" .. file)
      if text == nil then
        return nil, tostring(read_trouble)
      end
      out[#out + 1] = { file, text }
    end
  end
  return out, ""
end

--- Every `.tl` file under `root` as `{file, source}` pairs, read from disk: the modules and tests, the declaration files
--- of a tree. The projection is not read, as it holds no declaration file. `vendor/`, the hidden directories,
--- `o/` (never read) and `ci/` hold none the tree owns: `ci/` is a project of its own, whose modules are named from its own
--- root and checked there (`cosmic fix --check` run in `ci/`, which build/ci_check_test.tl runs). The declarations of the globals ([`lang/prelude.d.tl`],
--- [`lang/stdlib.d.tl`]) are left out: they are the globals of every build ([`build.tree_program`]), no module of it.
function tree_common.sources_of(root: string): {{string}}?, string
  local kept = held[root]
  local had = if kept ~= nil then kept.sources else nil end
  if had ~= nil then return had, "" end
  local read, trouble = read_sources(root)
  if read == nil then return nil, trouble end
  if kept ~= nil then kept.sources = read end
  return read, ""
end

--- The modules a source requires by a literal name, as `require("m")` or `pcall(require, "m")`: the parser's own
--- reading of the file `file`. A file that does not parse is read by its text, a name in a comment or a string counting
--- too, which costs a key that moves for no reason and never a missed edge.
local function parsed_requires(source: string, file: string): {string}
  local chunk, _ = SyntaxNode.parse(source, file)
  if chunk ~= nil then
    return SyntaxNode.requires(chunk)
  end
  local out: mut {string} = {}
  local seen: mut {string: boolean} = {}
  for _, name in source:gmatch("require%s*[%(,]?%s*([\"'])([%w_%.%-]+)%1") do
    if seen[name] ~= true then
      seen[name] = true
      out[#out + 1] = name
    end
  end
  return out
end

--- What [`parsed_requires`] returned for each text, by its digest and its dialect, which a path ending in `.d.tl`
--- says: the checks of one run each index the tree ([`build.tree_checks.checked`]), and parsing every file is most of the work of
--- one. `fix` tells it what its own parse of each file found ([`tree_common.knows_parse`]).
local requires_known: mut {string: {string}} = {}

--- The early returns ([`TestReturns`]) of each test file's text, keyed as `requires_known` is, as `fix`'s own parse
--- found them ([`tree_common.knows_parse`]), for [`tree_tests.test_returns`] to read rather than parse it again.
local returns_known: mut {string: {{string}}} = {}

local function requires_key(digest: string, file: string): string
  return digest .. (if file:find("%.d%.tl$") ~= nil then " decl" else " tl" end)
end

--- Keeps what `chunk`, the parse of `source` as the text of `file`, requires, and a test file's early returns, for
--- the checks later in the run to read rather than parse the file again.
function tree_common.knows_parse(source: string, file: string, chunk: Ast.Chunk)
  local returns = if file:match("_test%.tl$") ~= nil then TestReturns.of_chunk(chunk) else nil end
  tree_common.knows(source, file, SyntaxNode.requires(chunk), returns)
end

--- Keeps what the text `source` of `file` requires, and a test file's early returns, as a parse of it found them
--- ([`knows_parse`]), for the checks later in the run to read rather than parse the file.
function tree_common.knows(source: string, file: string, requires: {string}, returns?: {{string}})
  local key = requires_key(Hash.hex_sha256(source), file)
  requires_known[key] = requires
  if returns ~= nil then returns_known[key] = returns end
end

--- What [`knows`] keeps of the text `source` of `file`: what it requires and its early returns, each nil where none
--- is kept.
function tree_common.known_of(source: string, file: string): {string}?, {{string}}?
  local key = requires_key(Hash.hex_sha256(source), file)
  return requires_known[key], returns_known[key]
end

--- The digest of each `.tl` text by what the modules that require it read of it ([`build.shape_key`]), by the hex
--- digest of the text, as the build's own parse of it found ([`tree_common.knows_built`]).
local shapes_known: mut {string: string} = {}

--- The trees whose build [`tree_common.knows_built`] has read in this run.
local built_read: mut {string: boolean} = {}

--- Keeps what the build of the tree at `root` found as it parsed each `.tl` file of the tree ([`build.parse_derive`]):
--- the modules each requires, in order, and the digest the modules that require it read ([`build.shape_key`]). The
--- checks then read these rather than parse the whole tree again, which is most of the time of a check of one file. A row
--- is keyed by the text's hash and is a function of those bytes alone, and the build drops every row when its parser
--- changes ([`build.work_schema`]): what it holds is what a parse here finds once a build has run. The rows are read
--- only where the analyzer that derived them ([`importer.analyzer_identity`]) is the one running, so that a check run
--- before the build caught up with an edit to the parser keeps nothing a parse here would not find. The rows are read
--- once a run; where there is no build, it does not open or its analyzer differs, nothing is kept and each file is
--- parsed as it is met.
function tree_common.knows_built(root: string)
  if built_read[root] == true then return end
  built_read[root] = true
  local db, _ = Sqlite.open(build_paths.resolve(root).working, { schema = work_schema.Database })
  if db == nil then return end
  local named, running = pcall(importer.analyzer_identity)
  local recorded, _ = db:rows("SELECT value FROM meta WHERE key = 'analyzer'")
  if named and recorded ~= nil and #recorded > 0 and recorded[1]:text(1) == running then
    tree_common.knows_rows(db)
  end
  local _, _ = db:close()
end

--- Keeps what the working database `db` holds of the parse of each `.tl` file of its tree, as [`tree_common.knows_built`]
--- does: what each requires, and its shape digest.
function tree_common.knows_rows(db: work_schema.Database)
  local files, _ = db:rows("SELECT path, sha256 FROM files WHERE path GLOB '*.tl'")
  local parsed, _ = db:rows("SELECT p.source_hash, s.digest FROM parsed AS p " ..
      "LEFT JOIN shapes AS s ON s.source_hash = p.source_hash")
  local requires, _ = db:rows("SELECT source_hash, name FROM requires ORDER BY source_hash, ordinal")
  if files == nil or parsed == nil or requires == nil then return end
  local names: mut {string: mut {string}} = {}
  for _, row in ipairs(parsed) do
    local hash = row:text(1)
    names[hash] = {}
    if not row:is_null(2) then shapes_known[hash] = row:text(2) end
  end
  for _, row in ipairs(requires) do
    local list = names[row:text(1)]
    local name = row:text(2)
    if list ~= nil then list[#list + 1] = name end
  end
  -- A text is parsed by the dialect its path names, which is part of the key, and the build parsed it once: a text
  -- that paths of both dialects hold is parsed here.
  local keys: mut {string: string} = {}
  local mixed: mut {string: boolean} = {}
  for _, row in ipairs(files) do
    local hash = row:text(2)
    local key = requires_key(hash, row:text(1))
    if keys[hash] ~= nil and keys[hash] ~= key then mixed[hash] = true end
    keys[hash] = key
  end
  for hash, key in pairs(keys) do
    local list = names[hash]
    if list ~= nil and mixed[hash] ~= true and requires_known[key] == nil then
      requires_known[key] = list
    end
  end
end

--- The digest the build kept of the `.tl` text whose hex digest is `digest` ([`tree_common.knows_built`]), or nil.
function tree_common.built_shape(digest: string): string?
  return shapes_known[digest]
end

function tree_common.required_modules(source: string, file: string, digest: string): {string}
  local key = requires_key(digest, file)
  local known = requires_known[key]
  if known == nil then
    known = parsed_requires(source, file)
    requires_known[key] = known
  end
  return known
end

--- The early returns of the test file `file`, whose text is `text`, as [`tree_common.knows_parse`] kept them, or nil.
function tree_common.known_returns(text: string, file: string): {{string}}?
  return returns_known[requires_key(Hash.hex_sha256(text), file)]
end

return tree_common
