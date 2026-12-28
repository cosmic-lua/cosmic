--- Shared compiles and parses across checkouts, stored in a SQLite database under the cosmic cache directory beside
--- the `compiled` table and parse tables each checkout keeps in `build.db`. By default the file is `build/cache.db`
--- in [`Fs.cache_dir`]'s `$XDG_CACHE_HOME/cosmic` (`~/.cache/cosmic`). Set `COSMIC_BUILD_CACHE` to an absolute path
--- to move it, or to `0` to turn the cache off. A module's key ([`internal.build.importer`]) names no path; it covers
--- the module's import graph by name and content, and the compiler's identity. A compile from one checkout therefore
--- applies to another with the same content, and a fresh worktree compiles only what no sibling has already compiled.
---
--- A row's key includes the local key (`key`) plus the extra conditions that decide whether a compile is accepted,
--- which a checkout's own cache omits: whether the tree is cosmic's own (lang.syntax_contracts runs only there) and
--- whether the module was extracted from a doc. Because of this, a cached row is never reused where a local compile
--- would refuse it. The file the module is read from is already in the local key. A refused compile kept only for the
--- run that made it (an unjudged run, `seen = -1`) is never shared.
---
--- A compile row holds what a local compile writes: the Lua, the bytecode, and the record-field uses its checker
--- found (`typed_refs`), so a projection built from shared rows matches what a local compile would produce. Each row
--- also stores a digest of those three values. A row whose decoded contents do not match its digest is treated as a
--- miss and deleted.
---
--- Parses are shared the same way, with one row per source holding what a parse writes to every table filled by
--- [`internal.build.derivation`]. Each row is keyed by the analyzer that parsed it ([`importer.analyzer_identity`]),
--- the source's hash, and whether its doc lines are mapped to a file it was generated from (`origin_lines` in
--- [`internal.build.syntax_derivation`]), along with a digest of the row. `derive` in [`internal.build.importer`]
--- decides when a cached row stands in for a parse.
---
--- A static file's gzip and zstd outputs (`compressed` in [`internal.build.writer`]) are shared too. Each row is
--- keyed by the file's path, SHA-256, the rules that chose the compression, and the core that compressed it, along
--- with a digest of the row. As the projection's payload is filled, a write reads any pair its checkout lacks and
--- stores each pair it produces in its own short transaction.
---
--- A row's bytecode is executed (a build of cosmic's own tree carries the bytecode of `build.*` modules in its tool),
--- so anyone who can write the cache file can run code as every user of it. Wherever the file lives, both the file
--- and its directory must meet the same rules [`Fs.cache_dir`] enforces: owned by the current user and not writable
--- by anyone else.
---
--- Many builds share the file at once. It uses WAL mode, so readers never wait on writers. A build reads one row at a
--- time and writes what it compiled and parsed in one short transaction when compiling ends; two writers for the same
--- key write the same bytes. The cache is bounded: rows unused for `kept_ns` are removed, and past `kept_bytes`, the
--- least recently used rows across all tables are removed first. If the cache cannot be opened, read, or written,
--- cosmic reports the error once and continues without it; cache errors never fail a build.

local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Log = require("cosmic.log")
local Compress = require("cosmic.compress")
local Sqlite = require("cosmic.sqlite")
local Clock = require("cosmic.clock")
local sys = require("cosmic.sys")
local type importer = require("internal.build.importer")
local type SyntaxReceivers = require("internal.build.syntax_receivers")
local shared_sqlite = require("internal.build.shared_sqlite")
local type Markers = require("lang.markers")
local fanout = require("internal.build.compile_fanout")
local plural = require("lang.plural")
local Proc = require("cosmic.proc")
local cache_formats = require("internal.build.cache_formats")

local record shared_compiles
  --- An open cache.
  record Cache
    db: Sqlite.Handle
    path: string
  end

  --- One compile to keep, under its shared key.
  record Kept
    key: string
    lua: string
    bytecode: string
    references: {SyntaxReceivers.Reference}
    fact_wraps: integer
    parameter_checks: integer
    stale: {Markers.Spot}
  end

  --- The key a parse is shared under: the analyzer that made it, the source's hash, and whether its doc lines are
  --- mapped.
  record ParseKey
    analyzer: string
    source_hash: string
    mapped: boolean
  end

  --- One parse to keep, under its key.
  record Parsed
    key: ParseKey
    made: importer.Shared.Parse
  end

  --- What a build owes the cache when its compile ends.
  record Owed
    kept: mut {Kept}
    --- Keys of cached compiles the build used, which stay in the cache longer as a result.
    used: mut {string}
    --- Parses produced by this build; nil if there are none.
    parses?: mut {Parsed}
    --- Keys of cached parses the build used, which stay in the cache longer as a result; nil if there are none.
    parses_used?: mut {ParseKey}
  end
end

--- Environment variable that sets the cache path, or disables the cache when set to `0`.
local variable <const>: Env.Name = "COSMIC_BUILD_CACHE"

--- Maximum size of cached compiles in bytes: about twenty whole states of cosmic's own tree.
local kept_bytes <const> = 256 * 1024 * 1024

--- Duration an unused row is kept.
local kept_ns <const> = shared_sqlite.KEPT_NS

--- Table names versioned by format. Any change to a table's schema or row contents bumps the version. A newer format
--- uses its own table, so a newer binary sharing the cache file never clears the current format's table. `prepare`
--- drops tables from earlier formats, because only an older binary reads them and the current format's rows replace
--- them.
local compiled <const> = cache_formats.compiled
local parsed <const> = cache_formats.parsed
local compressed <const> = cache_formats.compressed
local formats <const> = cache_formats.compile_versions

local log = Log.new("cosmic")

local function text(value: string): Sqlite.Value
  return { text = value }
end

--- Returns the cache path: `COSMIC_BUILD_CACHE` if it names a path, otherwise `cache.db` in `Fs.cache_dir("build")`
--- ([`shared_sqlite.location`]).
local function location(environment?: {string:string}): string?, string
  return shared_sqlite.location(variable, "build", "cache.db", environment)
end

--- Returns the shared cache key for a compile from the module's own key (`importer.Module.key`), the extra acceptance
--- flags (`own_tree`, `generated`), and the format table (`format`, defaulting to the current format).
---
--- The file the module is read from is not added separately here because the module's own key already includes it
--- (`dependency_keys` in internal.build.plans), so a cached compile is never reused after a file moves. For each
--- required module, that key includes only the names this module references from it
--- ([`internal.build.compile_reads`]), so a cached compile is still reused when anything else in a required module
--- changes.
function shared_compiles.key(key: string, own_tree: boolean, generated?: boolean,
                             format?: string): string
  return Hash.hex_sha256((format or compiled) .. "\n" .. key .. "\n" ..
      (if own_tree then "own" else "project" end) .. "\n" ..
      (if generated == true then "doctest" else "tree" end))
end

local schema <const> = cache_formats.compiles

--- Encodes the record-field uses, check counts, and stale markers into tab-separated lines. If `fact_wraps` or
--- `parameter_checks` is greater than 0, the first line is `#checks` followed by those two counts; this line is
--- included in the row's digest, and its absence means 0 checks. Next comes a `#stale` line for each stale marker
--- with its stage, code, line, and count (omitting the file, which is already in the compile's key). Finally come the
--- record-field uses, one per line with module, member, and line.
local function packed(references: {SyntaxReceivers.Reference}, fact_wraps: integer, parameter_checks: integer,
                      stale: {Markers.Spot}): string
  local out: mut {string} = {}
  if fact_wraps > 0 or parameter_checks > 0 then
    out[1] = "#checks\t" .. tostring(fact_wraps) .. "\t" .. tostring(parameter_checks) .. "\n"
  end
  for _, spot in ipairs(stale) do
    out[#out + 1] = "#stale\t" .. spot.stage .. "\t" .. spot.code .. "\t" .. tostring(spot.line) .. "\t" ..
      tostring(spot.count) .. "\n"
  end
  for _, r in ipairs(references) do
    out[#out + 1] = r.module .. "\t" .. r.member .. "\t" .. tostring(r.line) .. "\n"
  end
  return table.concat(out)
end

--- Returns the fact-wrap and parameter-check counts encoded by `packed` at the start of `refs`, or 0 and 0 if absent.
local function checks_of(refs: string): integer, integer
  local wraps_text, checks_text = refs:match("^#checks\t(%d+)\t(%d+)\n")
  return math.tointeger(tonumber(wraps_text or "0")) or 0, math.tointeger(tonumber(checks_text or "0")) or 0
end

--- Returns the stale markers that `packed` encoded in `refs`, attaching `file` to each marker.
local function stale_of(refs: string, file: string): {Markers.Spot}
  local out: mut {Markers.Spot} = {}
  for stage, code, line, count in refs:gmatch("#stale\t([^\t\n]*)\t([^\t\n]*)\t(%d+)\t(%d+)\n") do
    out[#out + 1] = { file = file, stage = stage, code = code, line = math.tointeger(tonumber(line)) or 0,
      count = math.tointeger(tonumber(count)) or 0 }
  end
  return out
end

--- Returns the record-field uses encoded by `packed` in `refs`, or nil if `refs` is not valid `packed` output.
local function unpacked(refs: string): {SyntaxReceivers.Reference}?
  local out: mut {SyntaxReceivers.Reference} = {}
  local uses = refs:gsub("^#checks\t%d+\t%d+\n", "", 1):gsub("#stale\t[^\t\n]*\t[^\t\n]*\t%d+\t%d+\n", "")
  local rest = uses:gsub("([^\t\n]*)\t([^\t\n]*)\t(%d+)\n", function(module: string,
                                                                     member: string,
                                                                     line: string): string
    table.insert(out, { module = module, member = member,
      line = math.tointeger(tonumber(line)) or 0 })
    return ""
  end)
  if rest ~= "" then return nil end
  return out
end

--- Returns a compile row's digest over `lua`, `bytecode`, and `refs`, prefixing all but the last with its length so
--- parts cannot run together.
local function digest_of(lua: string, bytecode: string, refs: string): string
  return Hash.hex_sha256(tostring(#lua) .. "\n" .. lua .. tostring(#bytecode) .. "\n" .. bytecode .. refs)
end

--- Encodes the required module names of a parse, one per line.
local function packed_requires(names: {string}): string
  local out: mut {string} = {}
  for _, name in ipairs(names) do
    out[#out + 1] = name .. "\n"
  end
  return table.concat(out)
end

--- Decodes `requires` written by [`packed_requires`], or returns nil if `requires` is malformed.
local function unpacked_requires(requires: string): {string}?
  local out: mut {string} = {}
  local rest = requires:gsub("([^\n]+)\n", function(name: string): string
    out[#out + 1] = name
    return ""
  end)
  if rest ~= "" then return nil end
  return out
end

--- Returns a parse row's digest over `key`, its packed `requires`, and `rows`, prefixing all but the last with its
--- length.
local function parse_digest(key: shared_compiles.ParseKey, requires: string,
                            rows: string): string
  return Hash.hex_sha256(tostring(#key.analyzer) .. "\n" .. key.analyzer .. key.source_hash .. "\n" ..
      (if key.mapped then "mapped" else "own" end) .. "\n" .. tostring(#requires) .. "\n" .. requires .. rows)
end

--- Returns true if `path` has type `kind` ("dir" or "file"), is owned by the current user, and is not writable by
--- anyone else (the same rules [`Fs.cache_dir`] enforces). Returns false and an error message otherwise. A file is
--- not followed through a symlink, because SQLite writes its log beside the symlink target, which is not the
--- directory that was checked.
local function private(path: string, kind: sys.Kind): boolean, string
  local look = if kind == "file" then sys.lstat else sys.stat end
  local st, trouble = look(path)
  if st == nil then return false, path .. ": " .. trouble end
  if st.kind == "link" then return false, path .. ": a symbolic link" end
  if st.kind ~= kind then
    return false, path .. ": not a " .. (if kind == "dir" then "directory" else kind end)
  end
  if st.uid ~= sys.getuid() then return false, path .. ": owned by another user" end
  if (st.mode & 0x12) ~= 0 then return false, path .. ": writable by its group or others" end
  return true, ""
end

--- Creates each current format's table if missing and drops any table from an earlier format, all in one transaction.
--- If no changes are needed, the database is only read.
local function prepare(db: Sqlite.Handle): boolean, string
  local rows, trouble = db:rows(
    "SELECT name FROM sqlite_schema WHERE type = 'table' AND " ..
      "(name GLOB 'compiled_v*' OR name GLOB 'parsed_v*' OR name GLOB 'compressed_v*')")
  if rows == nil then return false, tostring(trouble) end
  local stale: mut {string} = {}
  local current = 0
  for _, row in ipairs(rows) do
    local name = row:text(1)
    for _, format in ipairs(formats) do
      local prefix, number = format.prefix, format.number
      local found = math.tointeger(tonumber(name:match("^" .. prefix .. "(%d+)$")))
      if found == number then
        current = current + 1
      elseif found ~= nil and found < number then
        stale[#stale + 1] = name
      end
    end
  end
  if current == #formats and #stale == 0 then return true, "" end
  return shared_sqlite.transact(db, function(): boolean, string
    for _, name in ipairs(stale) do
      local ok, drop_trouble = db:exec("DROP TABLE IF EXISTS " .. name)
      if not ok then return false, tostring(drop_trouble) end
    end
    for _, statement in ipairs(schema) do
      local ok, statement_trouble = db:exec(statement)
      if not ok then return false, tostring(statement_trouble) end
    end
    return true, ""
  end)
end

--- Opens the cache at `path` in write-ahead mode ([`shared_sqlite.open`]), creating the file and its directory if
--- missing. The directory is created with mode 0700 and the file with mode 0600 before SQLite opens it, so neither is
--- ever visible with wider permissions. Both the file and its directory must pass `private`, including when they
--- already exist.
function shared_compiles.open(path: string): shared_compiles.Cache?, string
  local dir = Fs.dirname(path)
  local made, made_trouble = Fs.mkdirs(Fs.dirname(dir))
  if not made then return nil, tostring(made_trouble) end
  local _, _, _ = sys.mkdir(dir, 0x1c0)
  local dir_held, dir_trouble = private(dir, "dir")
  if not dir_held then return nil, dir_trouble end
  -- Create the file here even if another process is also creating it. O_EXCL does not follow a symlink, and a file
  -- that already exists is checked below.
  local fd, create_trouble, number = sys.open(path, sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL, 0x180)
  if fd ~= nil then
    local _, _ = sys.close(fd)
  elseif number ~= sys.EEXIST then
    return nil, path .. ": " .. create_trouble
  end
  local file_held, file_trouble = private(path, "file")
  if not file_held then return nil, file_trouble end
  local db, trouble = shared_sqlite.open(path, prepare)
  if db == nil then return nil, trouble end
  return { db = db, path = path }, ""
end

function shared_compiles.close(cache: shared_compiles.Cache)
  local _, _ = cache.db:close()
end

--- Returns the bytes of column `index` of `row` if it holds text or a blob, or nil otherwise. A damaged row can hold
--- any type, and is a miss, not a failure.
local function bytes_at(row: Sqlite.Row, index: integer): string?
  local kind = row:kind(index)
  if kind == "blob" or kind == "text" then return row:bytes(index) end
  return nil
end

--- Returns the text of column `index` of `row`, or nil if it holds another type.
local function text_at(row: Sqlite.Row, index: integer): string?
  if row:kind(index) == "text" then return row:text(index) end
  return nil
end

--- Returns the compile kept under the shared `key` for the module read from `file`, or nil on a miss. Returns nil and
--- an error message if the cache cannot be read. A row that does not decode to what its digest says (damaged, or
--- written by something else) is a miss and is deleted so a compile made here takes its place.
function shared_compiles.look(cache: shared_compiles.Cache, key: string,
                              file: string): importer.Shared.Compile?, string
  local rows, trouble = cache.db:rows(
    "SELECT lua, bytecode, refs, digest FROM " .. compiled .. " WHERE key = ?1", { text(key) })
  if rows == nil then return nil, tostring(trouble) end
  local row = rows[1]
  if row == nil then return nil, "" end
  local function inflated_part(index: integer): string?
    local packed_part = bytes_at(row, index)
    if packed_part == nil then return nil end
    local inflated, _ = Compress.decode("raw", packed_part)
    return inflated
  end
  -- Each part is read only if the parts before it were found.
  local lua_text = inflated_part(1)
  local bytecode_text = if lua_text ~= nil then inflated_part(2) else nil end
  local refs_text = if bytecode_text ~= nil then inflated_part(3) else nil end
  local references: {SyntaxReceivers.Reference}? = nil
  local fact_wraps, parameter_checks = 0, 0
  if refs_text ~= nil then
    references = unpacked(refs_text)
    fact_wraps, parameter_checks = checks_of(refs_text)
  end
  local stored = text_at(row, 4)
  if references == nil or lua_text == nil or bytecode_text == nil or refs_text == nil or
      stored ~= digest_of(lua_text, bytecode_text, refs_text) then
    -- Delete only the row that was read, matching by its digest, so a good row written under the key meanwhile stays.
    -- This is best effort: a busy file leaves the row for the next build that looks, and the cache stays on.
    local _, _ = cache.db:run(
      "DELETE FROM " .. compiled .. " WHERE key = ?1 AND digest IS ?2",
      { text(key), if stored ~= nil then text(stored) else {} end })
    return nil, ""
  end
  return { lua = lua_text, bytecode = bytecode_text, references = references, fact_wraps = fact_wraps,
    parameter_checks = parameter_checks, stale = stale_of(refs_text, file) }, ""
end

--- Returns true if a compile is kept under the shared `key`, without reading its row. Returns false if no compile is
--- kept or the cache cannot be read, so a build that asks before it compiles still compiles.
local function known(cache: shared_compiles.Cache, key: string): boolean
  local rows, _ = cache.db:rows("SELECT 1 FROM " .. compiled .. " WHERE key = ?1", { text(key) })
  return rows ~= nil and rows[1] ~= nil
end

--- Returns the parse kept under `key`, or nil on a miss. Returns nil and an error message if the cache cannot be
--- read. A row that does not decode to what its digest says is a miss and is deleted, as `look` deletes a compile
--- row.
function shared_compiles.look_parse(cache: shared_compiles.Cache,
                                    key: shared_compiles.ParseKey): importer.Shared.Parse?, string
  local where: mut {Sqlite.Value} = { text(key.analyzer), text(key.source_hash),
    { integer = if key.mapped then 1 else 0 end } }
  local rows, trouble = cache.db:rows(
    "SELECT requires, rows, digest FROM " .. parsed ..
      " WHERE analyzer = ?1 AND source_hash = ?2 AND mapped = ?3", where)
  if rows == nil then return nil, tostring(trouble) end
  local row = rows[1]
  if row == nil then return nil, "" end
  local requires = bytes_at(row, 1)
  local packed_rows = bytes_at(row, 2)
  local inflated: string? = nil
  if packed_rows ~= nil then
    local out, _ = Compress.decode("raw", packed_rows)
    inflated = out
  end
  local names = if requires ~= nil then unpacked_requires(requires) else nil end
  local stored = text_at(row, 3)
  if names == nil or inflated == nil or requires == nil or
      stored ~= parse_digest(key, requires, inflated) then
    local digest: Sqlite.Value = if stored ~= nil then text(stored) else {} end
    where[#where + 1] = digest
    local _, _ = cache.db:run("DELETE FROM " .. parsed ..
        " WHERE analyzer = ?1 AND source_hash = ?2 AND mapped = ?3 AND digest IS ?4", where)
    return nil, ""
  end
  return { requires = names, rows = inflated }, ""
end

--- Drops expired and excess rows from the cache at `now_ns`: first rows in any table unused for thirty days, then the
--- least recently used rows across all tables past `bound_bytes`. Row sizes are read only if the file's pages in use
--- exceed `bound_bytes`, because a row takes at least its own size in used pages. Reading each row's size walks past
--- its blobs, taking about 0.4 s for a 60 MB cache.
local function evict(db: Sqlite.Handle, now_ns: integer, bound_bytes: integer): boolean, string
  for _, name in ipairs({ compiled, parsed, compressed }) do
    local aged, age_trouble = db:run("DELETE FROM " .. name .. " WHERE used_ns < ?1",
      { { integer = now_ns - kept_ns } })
    if not aged then return false, tostring(age_trouble) end
  end
  local used, used_trouble = db:one("SELECT (p.page_count - f.freelist_count) * s.page_size " ..
      "FROM pragma_page_count p, pragma_freelist_count f, pragma_page_size s")
  if used == nil then return false, tostring(used_trouble) end
  if used:integer(1) <= bound_bytes then return true, "" end
  local function sizes(name: string): string
    return "SELECT '" .. name .. "' AS tab, rowid AS id, size, used_ns FROM " .. name
  end
  local over, trouble = db:rows(
    "SELECT tab, json_group_array(id) FROM (SELECT tab, id, SUM(size) OVER (ORDER BY used_ns DESC, tab, id) AS total " ..
      "FROM (" .. sizes(compiled) .. " UNION ALL " .. sizes(parsed) .. " UNION ALL " .. sizes(compressed) ..
      ")) WHERE total > ?1 GROUP BY tab", { { integer = bound_bytes } })
  if over == nil then return false, tostring(trouble) end
  for _, row in ipairs(over) do
    local dropped, drop_trouble = db:run("DELETE FROM " .. row:text(1) ..
        " WHERE rowid IN (SELECT value FROM json_each(?1))", { text(row:text(2)) })
    if not dropped then return false, tostring(drop_trouble) end
  end
  return true, ""
end

--- Returns the digest of a row in the static files table ([`cache_formats.compressed`]) as [`internal.build.writer`]
--- keeps it: the key, and the gzip and zstd values, each nil if it is not worth keeping.
local function compressed_digest(row: importer.Shared.Compressed): string
  local function part(value?: string): string
    if value == nil then return "-\n" end
    return tostring(#value) .. "\n" .. value
  end
  return Hash.hex_sha256(row.path .. "\0" .. row.sha256 .. "\0" .. row.rules .. "\0" .. row.core .. "\0" ..
      part(row.gzip) .. part(row.zstd))
end

--- Returns the gzip and zstd that another checkout kept for the static file named by `key` (using its path, SHA-256,
--- rules and core; `gzip` and `zstd` on `key` are unread). Returns nil and "" if no row is kept, or if the row does
--- not match its digest (in which case the row is deleted). Returns nil and an error message if the cache cannot be
--- read.
function shared_compiles.look_compressed(cache: shared_compiles.Cache, key: importer.Shared.Compressed):
    importer.Shared.Compressed?, string
  local where: {Sqlite.Value} = { text(key.path), text(key.sha256), text(key.rules), text(key.core) }
  local rows, trouble = cache.db:rows("SELECT gzip, zstd, digest FROM " .. compressed ..
      " WHERE path = ?1 AND sha256 = ?2 AND rules = ?3 AND core = ?4", where)
  if rows == nil then return nil, tostring(trouble) end
  local row = rows[1]
  if row == nil then return nil, "" end
  local found: importer.Shared.Compressed = { path = key.path, sha256 = key.sha256, rules = key.rules, core = key.core,
    gzip = if row:null(1) then nil else bytes_at(row, 1) end,
    zstd = if row:null(2) then nil else bytes_at(row, 2) end }
  if (not row:null(1) and found.gzip == nil) or (not row:null(2) and found.zstd == nil) or
      text_at(row, 3) ~= compressed_digest(found) then
    local _, _ = cache.db:run("DELETE FROM " .. compressed ..
        " WHERE path = ?1 AND sha256 = ?2 AND rules = ?3 AND core = ?4", where)
    return nil, ""
  end
  return found, ""
end

--- Stores each entry in `made` (a static file's gzip and zstd made here) if no row holds its key yet, and marks each
--- entry in `used` (taken from the cache) as most recently used at `now_ns`, all in one transaction. If anything was
--- written, drops expired and excess rows ([`evict`]) under `bound_bytes` (256 MB by default).
function shared_compiles.keep_compressed(cache: shared_compiles.Cache, made: {importer.Shared.Compressed},
                                         used: {importer.Shared.Compressed}, now_ns: integer,
                                         bound_bytes?: integer): boolean, string
  if #made == 0 and #used == 0 then return true, "" end
  local db = cache.db
  return shared_sqlite.transact(db, function(): boolean, string
    local null: Sqlite.Value = {}
    for _, row in ipairs(made) do
      local gzip, zstd = row.gzip, row.zstd
      local ok, trouble = db:run("INSERT OR IGNORE INTO " .. compressed ..
          " (path, sha256, rules, core, gzip, zstd, digest, size, used_ns) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
        { text(row.path), text(row.sha256), text(row.rules), text(row.core),
          if gzip ~= nil then { blob = gzip } else null end, if zstd ~= nil then { blob = zstd } else null end,
          text(compressed_digest(row)),
          { integer = #row.path + #row.sha256 + #row.rules + #row.core + #(gzip or "") + #(zstd or "") },
          { integer = now_ns } })
      if not ok then return false, tostring(trouble) end
    end
    for _, row in ipairs(used) do
      local ok, trouble = db:run("UPDATE " .. compressed .. " SET used_ns = ?1 " ..
          "WHERE path = ?2 AND sha256 = ?3 AND rules = ?4 AND core = ?5",
        { { integer = now_ns }, text(row.path), text(row.sha256), text(row.rules), text(row.core) })
      if not ok then return false, tostring(trouble) end
    end
    if #made == 0 then return true, "" end
    return evict(db, now_ns, bound_bytes or kept_bytes)
  end)
end

--- Writes what a build owes the cache at `now_ns` in one transaction. It stores each compile if no row holds its key
--- yet, stores each parse over any existing row for its key, and marks each used row as most recently used. If
--- anything was written, it drops expired and excess rows (`evict`) under `bound_bytes` (256 MB by default). A parse
--- replaces its key's row because it was made here when no row could be read whole.
function shared_compiles.settle(cache: shared_compiles.Cache, owed: shared_compiles.Owed,
                                now_ns: integer, bound_bytes?: integer): boolean, string
  local parses = owed.parses or {}
  local parses_used = owed.parses_used or {}
  if #owed.kept == 0 and #owed.used == 0 and #parses == 0 and #parses_used == 0 then
    return true, ""
  end
  local db = cache.db
  return shared_sqlite.transact(db, function(): boolean, string
    for _, kept in ipairs(owed.kept) do
      local refs = packed(kept.references, kept.fact_wraps, kept.parameter_checks, kept.stale)
      local ok, trouble = db:run(
        "INSERT OR IGNORE INTO " .. compiled .. " (key, lua, bytecode, refs, digest, size, " ..
          "used_ns) VALUES (?1, deflate(?2), deflate(?3), deflate(?4), ?5, 0, ?6)",
        { text(kept.key), { blob = kept.lua }, { blob = kept.bytecode }, { blob = refs },
          text(digest_of(kept.lua, kept.bytecode, refs)), { integer = now_ns } })
      if not ok then return false, tostring(trouble) end
      ok, trouble = db:run("UPDATE " .. compiled ..
          " SET size = length(key) + length(lua) + length(bytecode) + length(refs) " ..
          "WHERE key = ?1 AND size = 0", { text(kept.key) })
      if not ok then return false, tostring(trouble) end
    end
    for _, key in ipairs(owed.used) do
      local ok, trouble = db:run("UPDATE " .. compiled .. " SET used_ns = ?1 WHERE key = ?2",
        { { integer = now_ns }, text(key) })
      if not ok then return false, tostring(trouble) end
    end
    for _, one in ipairs(parses) do
      local key = one.key
      local analyzer_value = text(key.analyzer)
      local source_value = text(key.source_hash)
      local mapped_value: Sqlite.Value = { integer = if key.mapped then 1 else 0 end }
      local where: {Sqlite.Value} = { analyzer_value, source_value, mapped_value }
      local requires = packed_requires(one.made.requires)
      local ok, trouble = db:run(
        "INSERT OR REPLACE INTO " .. parsed .. " (analyzer, source_hash, mapped, requires, rows, " ..
          "digest, size, used_ns) VALUES (?1, ?2, ?3, ?4, deflate(?5), ?6, 0, ?7)",
        { analyzer_value, source_value, mapped_value, text(requires), { blob = one.made.rows },
          text(parse_digest(key, requires, one.made.rows)), { integer = now_ns } })
      if not ok then return false, tostring(trouble) end
      ok, trouble = db:run("UPDATE " .. parsed ..
          " SET size = length(analyzer) + length(source_hash) + length(requires) + length(rows) " ..
          "WHERE analyzer = ?1 AND source_hash = ?2 AND mapped = ?3 AND size = 0", where)
      if not ok then return false, tostring(trouble) end
    end
    for _, key in ipairs(parses_used) do
      local ok, trouble = db:run("UPDATE " .. parsed .. " SET used_ns = ?1 " ..
          "WHERE analyzer = ?2 AND source_hash = ?3 AND mapped = ?4",
        { { integer = now_ns }, text(key.analyzer), text(key.source_hash),
          { integer = if key.mapped then 1 else 0 end } })
      if not ok then return false, tostring(trouble) end
    end
    if #owed.kept == 0 and #parses == 0 then return true, "" end
    return evict(db, now_ns, bound_bytes or kept_bytes)
  end)
end

--- Peak memory of a copy that compiles cosmic's own tree, with room to spare: 450 MB measured for a cold
--- `cosmic check .` in two copies, and 200 MB for a copy that parses. A host runs no more copies than it has memory
--- for ([`fanout.copies`]).
local copy_bytes <const> = 768 * 1024 * 1024

--- A size no copy's file reaches, so nothing is evicted from it.
local unbounded <const> = 1 << 40

--- Logs that `late` copies of the process were ended while `doing` their share, and that the build does that work
--- itself.
local function said_late(late: integer, doing: string)
  if late == 0 then return end
  log:complain("build: " .. plural.count(late, "copy", "copies") .. " of the process still " .. doing ..
      " after " .. plural.count(fanout.patience_ns // (60 * 1000000000), "minute") .. " " ..
      (if late == 1 then "was" else "were" end) .. " ended; the build does that work itself")
end

--- Compiles `due` in copies of this process ([`internal.build.compile_fanout`]). `make` compiles one module, and
--- `own_tree` sets how a shared compile is keyed. Returns what [`importer.Shared`]'s `fan` returns, or nil if no copy
--- is started (too few modules, or one processor).
---
--- A module's compile depends only on the tree the build has read and that module. In one process, a build compiles
--- modules one after another: 1200 modules take 53 s of a cold boot on a four-core host. Each copy holds the tree as
--- the process read it, compiles every n-th module, writes its results to its own file in this module's format, and
--- exits. `look` reads a module's compile from the file of the copy that made it.
---
--- Nothing a copy does reaches the build except its file. A compile that a copy could not make is not kept, and any
--- compile from a copy that exited badly is not read. The build compiles each of those itself and reports the
--- checker's output once, so fanning out only saves time.
local function fan(due: {importer.Module}, own_tree: boolean,
                   make: function(m: importer.Module, rest: {string:boolean}): importer.Shared.Compile?,
                   watch?: function()): importer.Shared.Fanned?
  local copies = fanout.copies(#due, Proc.cpu_count(), copy_bytes)
  if copies == 0 then return nil end
  local dir, _ = Fs.mkdtemp("cosmic-compile-")
  if dir == nil then return nil end
  local function path_of(copy: integer): string
    return dir .. "/copies/" .. tostring(copy) .. ".db"
  end
  local function key_of(m: importer.Module): string
    return shared_compiles.key(assert(m.key), own_tree, m.generated)
  end
  local ran = fanout.run(copies, function(copy: integer)
    local cache = assert(shared_compiles.open(path_of(copy)))
    local kept: mut {shared_compiles.Kept} = {}
    -- Modules this copy still has to compile, passed to `make` so it forgets the rest.
    local rest: mut {string:boolean} = {}
    for index = copy, #due, copies do
      rest[assert(due[index], "an index within the list is a module").path] = true
    end
    for index = copy, #due, copies do
      local m = assert(due[index], "an index within the list is a module")
      rest[m.path] = nil
      local made = make(m, rest)
      if made ~= nil then
        kept[#kept + 1] = { key = key_of(m), lua = made.lua, bytecode = made.bytecode,
          references = made.references, fact_wraps = made.fact_wraps, parameter_checks = made.parameter_checks,
          stale = made.stale }
      end
    end
    assert(shared_compiles.settle(cache, { kept = kept, used = {} }, Clock.now_ns(), unbounded))
    shared_compiles.close(cache)
  end, watch)
  said_late(ran.late, "compiling")
  local ended = ran.ended
  local opened: mut {integer:shared_compiles.Cache} = {}
  for copy = 1, copies do
    if ended[copy] == true then
      local cache, _ = shared_compiles.open(path_of(copy))
      if cache ~= nil then opened[copy] = cache end
    end
  end
  local copy_of: mut {string:integer} = {}
  for index, m in ipairs(due) do
    copy_of[m.path] = (index - 1) % copies + 1
  end
  return {
    look = function(m: importer.Module): importer.Shared.Compile?
      local copy = copy_of[m.path]
      local cache = if copy ~= nil then opened[copy] else nil end
      if cache == nil then return nil end
      local found, _ = shared_compiles.look(cache, key_of(m), m.file)
      return found
    end,
    close = function()
      for _, cache in pairs(opened) do
        shared_compiles.close(cache)
      end
      local _, _ = Fs.remove_tree(dir)
    end,
  }
end

--- The analyzer name under which a copy stores parses in its own file. It is not a real analyzer name because only
--- the build that started the copy reads the file.
local copy_analyzer <const> = "a copy of the build"

--- Parses `count` sources in copies of this process, as `fan` compiles modules. Returns what [`importer.Shared`]'s
--- [`fan_parses`] returns, or nil if no copy is started. Each copy writes the parses that `make` returns to its own
--- file in the shared-parse format, and `look` reads each source's parse from the copy that made it. A copy that
--- parses uses less memory than a copy that compiles, but is counted against the host's memory in the same way.
local function fan_parses(count: integer,
                          make: function(copy: integer, copies: integer): {importer.Shared.ParseMade}):
    importer.Shared.ParsesFanned?
  local copies = fanout.copies(count, Proc.cpu_count(), copy_bytes)
  if copies == 0 then return nil end
  local dir, _ = Fs.mkdtemp("cosmic-parse-")
  if dir == nil then return nil end
  local function path_of(copy: integer): string
    return dir .. "/copies/" .. tostring(copy) .. ".db"
  end
  local ran = fanout.run(copies, function(copy: integer)
    local parses: mut {shared_compiles.Parsed} = {}
    for _, one in ipairs(make(copy, copies)) do
      parses[#parses + 1] = { key = { analyzer = copy_analyzer, source_hash = one.source_hash, mapped = one.mapped },
        made = one.parse }
    end
    local cache = assert(shared_compiles.open(path_of(copy)))
    assert(shared_compiles.settle(cache, { kept = {}, used = {}, parses = parses }, Clock.now_ns(), unbounded))
    shared_compiles.close(cache)
  end)
  said_late(ran.late, "parsing")
  local ended = ran.ended
  local opened: mut {shared_compiles.Cache} = {}
  for copy = 1, copies do
    if ended[copy] == true then
      local cache, _ = shared_compiles.open(path_of(copy))
      if cache ~= nil then opened[#opened + 1] = cache end
    end
  end
  return {
    look = function(source_hash: string, mapped: boolean): importer.Shared.Parse?
      for _, cache in ipairs(opened) do
        local found, _ = shared_compiles.look_parse(cache,
          { analyzer = copy_analyzer, source_hash = source_hash, mapped = mapped })
        if found ~= nil then return found end
      end
      return nil
    end,
    close = function()
      for _, cache in ipairs(opened) do
        shared_compiles.close(cache)
      end
      local _, _ = Fs.remove_tree(dir)
    end,
  }
end

--- The cache a build holds open, which a failure closes and drops.
local record Opened
  mut cache: shared_compiles.Cache?
  --- True if the cache was dropped as broken. A cache dropped during a build is not opened again for its write.
  mut dropped?: boolean
end

--- Opens the static-file compression cache at `path` for one projection write. Returns nil if the cache cannot be
--- opened, reports the error, and the write compresses what its own checkout lacks. Any later read or write failure
--- is reported once, and the write continues without the cache.
local function statics_at(path?: string): importer.Shared.Statics?
  if path == nil then return nil end
  local opened, trouble = shared_compiles.open(path)
  local open: Opened = { cache = opened }
  local function drop(why: string)
    local cache = open.cache
    if cache ~= nil then
      shared_compiles.close(cache)
      open.cache = nil
    end
    if why:find(path, 1, true) == nil then why = path .. ": " .. why end
    why = why .. shared_sqlite.mend(path, why)
    log:complain("build: shared compressions: " .. why ..
        "; writing without them (" .. variable .. "=0 turns them off)")
  end
  if opened == nil then
    drop(trouble)
    return nil
  end
  local made: mut {importer.Shared.Compressed} = {}
  local used: mut {importer.Shared.Compressed} = {}
  return {
    look = function(key: importer.Shared.Compressed): importer.Shared.Compressed?
      local cache = open.cache
      if cache == nil then return nil end
      local found, look_trouble = shared_compiles.look_compressed(cache, key)
      if found == nil then
        if look_trouble ~= "" then drop(look_trouble) end
        return nil
      end
      used[#used + 1] = found
      return found
    end,
    keep = function(row: importer.Shared.Compressed)
      if open.cache ~= nil then made[#made + 1] = row end
    end,
    finish = function()
      local cache = open.cache
      if cache == nil then return end
      local kept, keep_trouble = shared_compiles.keep_compressed(cache, made, used, Clock.now_ns())
      if not kept then
        drop(keep_trouble)
        return
      end
      shared_compiles.close(cache)
      open.cache = nil
    end,
  }
end

--- Opens and returns the shared cache for one build, as [`importer.derive`] and [`importer.compile`] expect. Returns
--- nil if the cache is turned off or cannot be opened. An open failure is reported once, as is any later read or
--- write failure, and the build continues without the cache.
function shared_compiles.for_build(environment?: {string:string}): importer.Shared?
  local path, trouble = location(environment)
  local open: Opened = { cache = nil }
  if path ~= nil then open.cache, trouble = shared_compiles.open(path) end
  local function drop(why: string)
    local cache = open.cache
    if cache ~= nil then
      shared_compiles.close(cache)
      open.cache = nil
    end
    open.dropped = true
    if path ~= nil then
      if why:find(path, 1, true) == nil then why = path .. ": " .. why end
      why = why .. shared_sqlite.mend(path, why)
    end
    log:complain("build: shared compiles: " .. why ..
        "; building without them (" .. variable .. "=0 turns them off)")
  end
  if open.cache == nil then
    if trouble ~= "" then drop(trouble) end
    return nil
  end
  local owed: shared_compiles.Owed = { kept = {}, used = {}, parses = {}, parses_used = {} }
  return {
    look = function(m: importer.Module, own_tree: boolean): importer.Shared.Compile?
      local held = open.cache
      if held == nil then return nil end
      local key = shared_compiles.key(assert(m.key), own_tree, m.generated)
      local found, look_trouble = shared_compiles.look(held, key, m.file)
      if found == nil then
        if look_trouble ~= "" then drop(look_trouble) end
        return nil
      end
      owed.used[#owed.used + 1] = key
      return found
    end,
    fan = fan,
    fan_parses = fan_parses,
    known = function(m: importer.Module, own_tree: boolean): boolean
      local held = open.cache
      if held == nil then return false end
      return known(held, shared_compiles.key(assert(m.key), own_tree, m.generated))
    end,
    keep = function(m: importer.Module, own_tree: boolean, made: importer.Shared.Compile)
      if open.cache == nil then return end
      table.insert(owed.kept, {
        key = shared_compiles.key(assert(m.key), own_tree, m.generated),
        lua = made.lua, bytecode = made.bytecode, references = made.references,
        fact_wraps = made.fact_wraps, parameter_checks = made.parameter_checks, stale = made.stale,
      })
    end,
    parse = function(analyzer: string, source_hash: string,
                     mapped: boolean): importer.Shared.Parse?
      local cache = open.cache
      if cache == nil then return nil end
      local key: shared_compiles.ParseKey = {
        analyzer = analyzer, source_hash = source_hash, mapped = mapped,
      }
      local found, look_trouble = shared_compiles.look_parse(cache, key)
      if found == nil then
        if look_trouble ~= "" then drop(look_trouble) end
        return nil
      end
      table.insert(assert(owed.parses_used), key)
      return found
    end,
    offer = function(analyzer: string, source_hash: string, mapped: boolean,
                     made: importer.Shared.Parse)
      if open.cache == nil then return end
      table.insert(assert(owed.parses), {
        key = { analyzer = analyzer, source_hash = source_hash, mapped = mapped },
        made = made,
      })
    end,
    statics = function(): importer.Shared.Statics?
      if open.dropped == true then return nil end
      return statics_at(path)
    end,
    finish = function()
      local held = open.cache
      if held == nil then return end
      local settled, settle_trouble = shared_compiles.settle(held, owed, Clock.now_ns())
      if not settled then
        drop(settle_trouble)
        return
      end
      shared_compiles.close(held)
      open.cache = nil
    end,
  }
end

return shared_compiles
