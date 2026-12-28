--- Writes the store for a test module's import closure. A sandboxed worker for a test that does not declare `store`
--- receives this store at o/cosmic.db instead of the full projection ([`internal.build.test_sandbox`]). `cosmic test`
--- derives it from the projection written by [`internal.build.writer`] and caches it under the build directory's
--- stores/ by its address ([`internal.build.test_key`]), so editing a module outside the closure leaves the store
--- unchanged. A test's key includes the store by that address ([`internal.build.declared_key`]'s [`closure_store`]),
--- so any change to a store's contents must change its address. internal/build/closure_store_test.tl mutates each
--- projection row in turn to verify this.
---
--- This module is separate from [`internal.build.writer`] because its code salts every store's address
--- ([`internal.build.test_key`]'s `store_writer`), while the projection writer's code does not. Data from the
--- projection writer reaches a store only through rows and orderings digested into the address
--- ([`closure_store.basis`]): each module's columns (including the stored, deflated source bytes), its imports, the
--- edges the checker follows from it, bound names, docs, uses, catalog, examples, and links in store order. This
--- module controls the order across modules (`closed`). As a result, an edit to the projection writer (such as a
--- projection query or a projection-only table) changes only the addresses of stores whose rows change.

local Clock = require("cosmic.clock")
local CodeWalk = require("internal.build.code_walk")
local Fs = require("cosmic.fs")
local file_time = require("internal.build.file_time")
local Hash = require("cosmic.hash")
local key_parts = require("internal.build.key_parts")
local lua_tail = require("internal.build.lua_tail")
local Proc = require("cosmic.proc")
local Store = require("cosmic.store")
local sys = require("cosmic.sys")
local Sqlite = require("cosmic.sqlite")
local Failure = require("cosmic.failure")
local schema = require("internal.build.schema")
local LibraryNames = require("internal.cosmic.library_names")

local record closure_store
  --- The `meta` row that lists the keys a store withholds from a test, and its value when the store withholds
  --- `image_hash` ([`Store.meta`] raises for any key listed there).
  mut withheld_row: string
  mut withheld_text: string
  mut withheld_names: {string}

  --- All projection data that closure stores depend on, read once from the projection ([`closure_store.basis`]).
  ---
  --- Each module entry is a line listing its path, kind, file, source hash, and tests, followed by digests of its
  --- bytecode (as `string.dump` wrote it, regardless of storage format) and its stored source (deflated by
  --- [`internal.build.writer`]). It also includes digests of the module's store rows: imports, checker edges
  --- (`decl_imports`), bound names, docs, uses, catalog, examples, and outgoing links, each in store order within the
  --- module or file. Each declaration entry is a line listing its path and digests of its stored source, docs, links,
  --- bound names, and edges, along with the declarations it requires. One digest covers the `meta` rows common to
  --- every store (`closure_meta`). The `gated_meta` row, included only when a closure reads it, has its own digest.
  ---
  --- Compiler output is tracked by the output itself rather than by the compiler's identity
  --- ([`internal.build.code_identity`]). The compiler's identity changes on any edit to a module used during
  --- compilation or parsing, even when the output does not change. Tracking the output means a compiler edit that
  --- leaves a closure's rows unchanged also leaves its store and address unchanged.
  record Basis
    modules: mut {string:string}
    shared: string
    --- The digest of the `gated_meta` row, or "" if the projection has none. Included in the address and store only
    --- for a closure that reads it ([`closure_store.address`]).
    image: string
    --- Each module's kind, by path.
    kinds: mut {string:string}
    --- Sorted list of modules an example can be paired with (excluding tests and examples; see
    --- [`internal.build.writer`]'s `insert_examples`).
    pairable: mut {string}
    --- Each declaration's line, by path.
    decls: mut {string:string}
    --- The declarations each declaration requires, by path
    --- ([`required_by`]).
    decl_requires: mut {string:{string}}
    --- Each module's pure-store line ([`closure_store.write`]'s `own`), by path. It holds everything the pure store
    --- keeps for a module except its bytecode: the kind, file, tests, and digests of its imports, declaration imports
    --- and bound names. Nothing text-derived is included: no source, source hash, doc, use, link, example, catalog
    --- row, place or stub.
    pure: mut {string:string}
    --- The digest of each module's bytecode with debug information stripped ([`lua_tail.stripped`]), by path. The
    --- pure store holds this for every module except its test's own module, numbered by instruction
    --- ([`lua_tail.numbered`], a function of the stripped bytecode).
    stripped: mut {string:string}
    --- The digest of each module's whole bytecode, including debug information (as it was dumped, however it is
    --- stored), by path. The pure store holds this for its test's own module.
    bytecode: mut {string:string}
    --- A declaration's line in the pure store: its source (a declaration is types, with no bytecode to say what it
    --- does), the names it binds and the edges the checker follows from it. Its docs and links are excluded.
    pure_decls: mut {string:string}
    --- The digest of each stub kept by the pure store for a module its test names with `local type`
    --- ([`type_requires`]), by path. Each stub is inflated before digesting so the compressor changes no digest. A
    --- module with no stub has no entry, and the map is empty unless the run holds the pure store.
    texts: mut {string:string}
    --- The standard-library modules (`cosmic.*`) each test and example module names with a top-level
    --- `local type _ = require("cosmic.x")`, by path ([`type_requires`]). The pure store keeps the text of these
    --- modules.
    type_requires: mut {string:{string}}
    --- The names each module's stub requires, by path ([`required_by`]). The checker types a stub from their stubs,
    --- so any module that a kept stub requires is kept too.
    text_edges: mut {string:{string}}
    --- Each module with a source, by path, mapped to what a store holds of a module whose source it keeps
    --- ([`source_kept`]). In a pure store, the value holds the module's kind, file and tests, plus the digest of its
    --- source (inflated so the compressor changes no digest) and of its imports. The value is "" if the run holds no
    --- pure store.
    sources: mut {string:string}
    --- The modules each module requires, by path (the `imports` rows), which [`source_kept`] walks from a
    --- walk's roots.
    edges: mut {string:{string}}
  end
end

--- Returns `value` bound as TEXT. This restates [`internal.build.bind`]'s `text` rather than requiring it, so only
--- this module and the schema salt a store's address ([`internal.build.test_key`]'s `store_writer`) and an edit to
--- the binds the rest of the build shares changes no address.
local function text(value: string): Sqlite.Value
  return { text = value }
end

--- The `meta` rows of a projection that a closure store keeps, excluding any row that changes with a module outside
--- the closure. `boot_hash` hashes every file of the tree, and `projected` signs every module. `writer` and
--- `written_by` name the projection's writer ([`internal.build.work`]'s `writer_modules`), which holds much of the
--- standard library (including cosmic.json), and `compiled_by` names the importer's. Each omitted row is found in the
--- tool's own `meta`, the next database [`Store.meta`] searches. What writes a closure store is named in its address
--- instead ([`closure_store.address`]'s `salt`). A test whose closure reads the compiler's identity is keyed by the
--- tool's ([`internal.build.key_parts`]' `meta_readers`).
local closure_meta <const> = "('main', 'runtime_basis')"

--- The `meta` row a closure store holds only if its import closure includes a module that reads it (`image_hash` in
--- [`internal.build.key_parts`]' `meta_readers`). It is the digest of the core's inputs and the compiler's seed
--- files, so it changes with an edit to any of them. A store that held it for every closure would be rewritten, and
--- every test rerun, for an edit no test in that closure reads. A worker without it finds no row for it, and instead
--- finds a `withheld_meta` row (`withheld_row`) naming it. [`Store.meta`] raises for any key named there. A nil would
--- read as a row the build never wrote. The marker has the same bytes in every such store, so an edit that changes
--- the row's value changes nothing in the store.
local gated_meta <const> = "image_hash"

--- The `meta` row that names the keys a store withholds, and its value in a store that withholds `gated_meta`: a list
--- of keys, one per line.
closure_store.withheld_row = "withheld_meta"
closure_store.withheld_text = gated_meta

--- Returns true if a store for the closure `names` holds the `gated_meta` row.
local function carries_image(names: {string}): boolean
  return key_parts.reads_meta(names, gated_meta)
end

--- Returns the SQL statement that fills a store's `meta`: the rows of `closure_meta`, plus the `gated_meta` row if
--- `image` is true, or the marker that withholds it otherwise.
local function meta_statement(image: boolean): string
  if image then
    return "INSERT INTO main.meta SELECT * FROM whole.meta WHERE key IN " .. closure_meta ..
      " OR key = '" .. gated_meta .. "' ORDER BY key"
  end
  return "INSERT INTO main.meta SELECT * FROM whole.meta WHERE key IN " .. closure_meta ..
    " UNION ALL SELECT '" .. closure_store.withheld_row .. "', '" .. closure_store.withheld_text .. "' ORDER BY key"
end

--- Returns the module names that declaration `source` requires. It matches each literal name passed to `require`
--- (such as `local type t = require("name")`, as a declaration requires another's types), spelled `require("name")`,
--- `require "name"`, with single quotes, or as a long string (`require [[name]]`).
---
--- This scan reads more than a parse would. A matching `require` in a comment is included, which only makes a store
--- carry, and its address hold, one extra declaration. A declaration cannot require a computed name, because the
--- checker types only a literal name. A spelling this scan misses fails closed: a store given to a worker in place of
--- the projection holds only the declarations it carries, so no test can read an omitted declaration, and a test that
--- types it fails rather than passing.
---
--- This module scans `source` itself instead of using the importer's parse, which the projection does not keep for
--- declarations. Requiring [`internal.build.syntax_analyzer`] here would salt every store's address with it
--- ([`internal.build.test_key`]'s `store_writer`). [`internal.build.tree_checks`] holds the tree to declarations that
--- require only declarations and modules of the tree (`declarations`).
function closure_store.required_by(source: string): {string}
  local out: mut {string} = {}
  for _, pattern in ipairs({ "require%s*%(?%s*[\"']([%w_%.]+)[\"']",
      "require%s*%(?%s*%[(=*)%[([%w_%.]+)%]%1%]" }) do
    for first, second in source:gmatch(pattern) do
      out[#out + 1] = second or first
    end
  end
  return out
end

--- Returns `source` without its comments and long strings, replacing each long string with `""` (the grammar has no
--- long comment), so what a test writes inside a snippet it checks is not a statement of its own. Quoted strings
--- stay, because a `require` names its module in a quoted string.
local function without_long_text(source: string): string
  local out: mut {string} = {}
  local size = #source
  local at = 1
  while at <= size do
    local next_at = source:find("[%-%[\"']", at)
    if next_at == nil then
      out[#out + 1] = source:sub(at)
      break
    end
    out[#out + 1] = source:sub(at, next_at - 1)
    at = next_at
    local here = source:sub(at, at)
    if here == "-" and source:sub(at + 1, at + 1) == "-" then
      at = source:find("\n", at, true) or (size + 1)
    elseif here == "[" then
      local _, open_stop, level = source:find("^%[(=*)%[", at)
      if open_stop ~= nil and level ~= nil then
        local _, close_stop = source:find("]" .. level .. "]", open_stop + 1, true)
        at = (close_stop or size) + 1
        out[#out + 1] = '""'
      else
        out[#out + 1] = here
        at = at + 1
      end
    elseif here == "-" then
      out[#out + 1] = here
      at = at + 1
    else
      local finish = at + 1
      while finish <= size do
        local char = source:sub(finish, finish)
        if char == "\\" then
          finish = finish + 2
        elseif char == here or char == "\n" then
          break
        else
          finish = finish + 1
        end
      end
      out[#out + 1] = source:sub(at, finish)
      at = finish + 1
    end
  end
  return table.concat(out)
end

--- Returns the standard-library modules (`cosmic.*`) that test or example `source` names with a top-level
--- `local type _ = require("cosmic.x")` (a `<const>` after the name is allowed), in the order written. This is the
--- spelling [`cosmic.test`]'s `store` documents for a module required by a snippet the test type-checks. Only those
--- `require` calls are included, not every `require`: a test requires [`cosmic.test`] and the modules it runs by
--- value, where a comment edit would otherwise rerun the test for nothing. A statement inside a comment or a long
--- string, such as a snippet the test checks, is ignored. A `require` after other code on its line is missed, and the
--- test fails naming the module whose stub is withheld.
local function type_requires(source: string): {string}
  local out: mut {string} = {}
  for name in ("\n" .. without_long_text(source)):gmatch("\nlocal type [%w_]+[%s<%w>]-=%s*require%s*%(?%s*[\"']([%w_%.]+)[\"']") do
    if LibraryNames.has(name) then out[#out + 1] = name end
  end
  return out
end

--- Parameters for one call of [`grouped`], as `read` lists them. `owner` names the grouping column, `columns` (a
--- space-separated list) are digested, `from` is the table (or table and condition) and `order` is the ordering.
local record Group
  owner: string
  columns: string
  from: string
  order: string
end

--- Returns a map from each value of column `of` to the digest of its rows in `from` of projection `db`, ordered by
--- `order`. Each row's `columns` are prefixed with their length in bytes (`-` for NULL) so no two rows spell the same
--- line. The digest does not include a value's type: column affinity fixes it except for text and a blob with the
--- same bytes, which one writer never puts in one column. Using `quote` would include the type, at twice the time. A
--- run digests about 400,000 rows of cosmic's own tree.
local function grouped(db: Sqlite.Handle, of: string, columns: {string}, from: string,
                       order: string): {string:string}?, string
  local quoted: mut {string} = {}
  for i, column in ipairs(columns) do
    quoted[i] = "coalesce(octet_length(" .. column .. ") || ':' || " .. column .. ", '-')"
  end
  local rows, trouble = db:rows(
    "SELECT " .. of .. ", lower(hex(sha256(group_concat(" ..
      table.concat(quoted, " || ',' || ") .. ", char(10) ORDER BY " .. order .. ")))) " ..
      "FROM " .. from .. " GROUP BY " .. of)
  if rows == nil then return nil, tostring(trouble) end
  local out: mut {string:string} = {}
  for _, row in ipairs(rows) do
    out[row:text(1)] = row:text(2)
  end
  return out, ""
end

--- Returns the path where the basis of the projection at `whole` is kept, beside `whole`.
local function memo_path(whole: string): string
  return whole .. ".basis"
end

--- Returns the identity of the code that makes a basis: the digests of the modules that read a source or chunk for
--- it, and of the Lua whose `string.dump` strips a chunk (`runtime_basis`). A basis made by one code is not used by
--- any other. Returns nil if the program holds no bytecode for one of those modules.
local function memo_code(pure?: boolean): string?
  local parts: mut {string} = { if pure == true then "basis-memo-7-pure" else "basis-memo-7" end }
  for _, name in ipairs({ "internal.build.closure_store", "internal.build.lua_tail", "internal.cosmic.library_names" }) do
    local code, _ = Store.bytecode(name)
    if code == nil then return nil end
    parts[#parts + 1] = Hash.hex_sha256(code)
  end
  parts[#parts + 1] = Store.meta("runtime_basis") or ""
  return table.concat(parts, " ")
end

--- Returns a token identifying the projection file at `whole` for a kept basis: its size, inode, modification and
--- change times, and the signature its writer recorded in it ([`internal.build.writer`]'s `projected`). Returns nil
--- if those values cannot be read, or if the file has no signature and is younger than two seconds. A write inside
--- the clock tick that stamped an unsigned file would leave the other fields unchanged. The writer moves each
--- projection into place whole, so a projection with different rows has a different signature, and the basis read by
--- the run that wrote it is kept for the next run. `now_ns` is the time the file's age is measured against; if nil,
--- the clock time is used.
local function memo_token(whole: string, now_ns?: integer): string?
  local st, _ = sys.stat(whole)
  if st == nil then return nil end
  local written = file_time.ns(st.mtime, st.mtime_ns)
  local changed = file_time.ns(st.ctime, st.ctime_ns)
  local db, _ = Sqlite.open(whole)
  if db == nil then return nil end
  local row, _ = db:one("SELECT value FROM meta WHERE key = 'projected'")
  local _, _ = db:close()
  local signature = if row ~= nil then row:as_text(1) or "" else "" end
  if signature == "" and (now_ns or Clock.now_ns()) - math.max(written, changed) < 2000000000 then
    return nil
  end
  return table.concat({ st.size, st.ino, st.dev, written, changed, signature }, " ")
end

--- A basis kept beside a projection, and the [`memo_token`] of the projection it was made of.
local record Kept
  basis: closure_store.Basis
  token: string
end

--- Cursor position and result for reading a kept basis.
local record Reading
  mut at: integer
  mut kept: Kept?
end

--- Returns the basis kept beside `whole` that `code` ([`memo_code`]) made, for this projection or an earlier one.
--- Returns nil if no kept basis exists, if it was made by another code, or if its body does not match what was
--- written.
local function remembered(whole: string, code: string): Kept?
  local bytes, _ = Fs.read(memo_path(whole))
  if bytes == nil then return nil end
  local data: string = bytes
  local reading: Reading = { at = 1, kept = nil }
  local function next_string(): string
    local value: string
    value, reading.at = string.unpack("<s4", data, reading.at)
    return value
  end
  local function next_count(): integer
    local value: integer
    value, reading.at = string.unpack("<I4", data, reading.at)
    return value
  end
  local function next_strings(): mut {string}
    local out: mut {string} = {}
    for i = 1, next_count() do
      out[i] = next_string()
    end
    return out
  end
  local function next_map(): mut {string:string}
    local out: mut {string:string} = {}
    for _ = 1, next_count() do
      local path = next_string()
      out[path] = next_string()
    end
    return out
  end
  local function next_lists(): mut {string:{string}}
    local out: mut {string:{string}} = {}
    for _ = 1, next_count() do
      local path = next_string()
      out[path] = next_strings()
    end
    return out
  end
  -- Reading raises on a truncated file; `pcall` ignores the error and the parsed result is stored in `reading`.
  local _, _ = pcall(function()
    if next_string() ~= code then return end
    local token, digest = next_string(), next_string()
    if Hash.hex_sha256(data:sub(reading.at)) ~= digest then return end
    local out: closure_store.Basis = {
      shared = next_string(), image = next_string(), pairable = next_strings(), texts = next_map(), sources = next_map(),
      decls = next_map(), pure_decls = next_map(), decl_requires = next_lists(), text_edges = next_lists(),
      type_requires = next_lists(), edges = next_lists(), modules = {}, kinds = {}, pure = {}, stripped = {}, bytecode = {},
    }
    for _ = 1, next_count() do
      local path = next_string()
      out.modules[path] = next_string()
      out.kinds[path] = next_string()
      out.pure[path] = next_string()
      out.stripped[path] = next_string()
      out.bytecode[path] = next_string()
    end
    if reading.at ~= #data + 1 then return end
    reading.kept = { basis = out, token = token }
  end)
  return reading.kept
end

--- Saves `basis` (made by `code`) beside `whole` under `token`. It is written aside and moved into place so the file
--- is always whole. A failure costs the next run the work it would have saved, and nothing else.
local function remember(whole: string, code: string, token: string, basis: closure_store.Basis)
  local parts: mut {string} = {}
  local function put_string(value: string) table.insert(parts, string.pack("<s4", value)) end
  local function put_count(value: integer) table.insert(parts, string.pack("<I4", value)) end
  local function put_strings(values: {string})
    put_count(#values)
    for _, value in ipairs(values) do
      put_string(value)
    end
  end
  local function put_size<T>(map: {string:T})
    local size = 0
    for _ in pairs(map) do
      size = size + 1
    end
    put_count(size)
  end
  -- Writes each map in `pairs` order because the reader looks up rows by name.
  put_string(basis.shared)
  put_string(basis.image)
  put_strings(basis.pairable)
  for _, map in ipairs({ basis.texts, basis.sources, basis.decls, basis.pure_decls }) do
    put_size(map)
    for path, value in pairs(map) do
      put_string(path)
      put_string(value)
    end
  end
  for _, map in ipairs({ basis.decl_requires, basis.text_edges, basis.type_requires, basis.edges }) do
    put_size(map)
    for path, required in pairs(map) do
      put_string(path)
      put_strings(required)
    end
  end
  put_size(basis.modules)
  for path, line in pairs(basis.modules) do
    put_string(path)
    put_string(line)
    put_string(basis.kinds[path] or "")
    put_string(basis.pure[path] or "")
    put_string(basis.stripped[path] or "")
    put_string(basis.bytecode[path] or "")
  end
  local aside = memo_path(whole) .. "." .. tostring(Proc.pid()) .. ".building"
  local body = table.concat(parts)
  local written, _ = Fs.write(aside, string.pack("<s4s4s4", code, token, Hash.hex_sha256(body)) .. body)
  if written then
    local moved, _ = Fs.rename(aside, memo_path(whole))
    if moved then return end
  end
  local _, _ = Fs.remove(aside)
end

--- Returns the basis for the closure stores of the projection at `whole`, read from every row. `earlier` is a basis
--- built from another projection, or nil. Stripping a chunk and scanning a test's source take most of the work. A
--- module whose chunk or own columns match `earlier` reuses what `earlier` found.
local function read_basis(whole: string, pure?: boolean, earlier?: closure_store.Basis): closure_store.Basis?, string
  local opened, trouble = Sqlite.open(whole)
  if opened == nil then return nil, tostring(trouble) end
  local db: Sqlite.Handle = opened
  local function read(): closure_store.Basis?, string
    local rows, rows_trouble = db:rows(
      "SELECT path, path || char(9) || kind || char(9) || file || char(9) || " ..
        "lower(hex(source_hash)) || char(9) || lower(hex(sha256(chunk(bytecode)))) || char(9) || " ..
        "lower(hex(sha256(tests))) || char(9) || lower(hex(sha256(source))), file " ..
        "FROM modules ORDER BY path")
    if rows == nil then return nil, tostring(rows_trouble) end
    -- The rows `closed` carries for each module, keyed by path, or by file for examples.
    local carried: mut {{string:string}} = {}
    local by_file: mut {boolean} = {}
    -- Digests of links, names and edges, which a declaration's line also includes.
    local linked: {string:string} = {}
    local bound: {string:string} = {}
    local edges: {string:string} = {}
    local imports: {string:string} = {}
    local public: {string:string} = {}
    local groups: {Group} = {
      -- Includes whether a module exists under the required name. A store omits an import of a module outside its
      -- closure, and keeps an import of a name that is not a module ([`closed`]).
      { owner = "path", columns = "requires held", from = "(SELECT path, requires, requires IN (SELECT path FROM modules) " ..
          "AS held FROM imports)", order = "requires" },
      { owner = "path", columns = "requires", from = "decl_imports", order = "requires" },
      { owner = "path", columns = "name requires", from = "bound", order = "name" },
      { owner = "module", columns = "symbol source_symbol exported kind signature text file line", from = "docs", order = "id" },
      { owner = "from_module", columns = "module symbol from_file line", from = "uses", order = "module, symbol, line" },
      { owner = "module", columns = "kind symbol message text file line", from = "catalog", order = "id" },
      { owner = "file", columns = "module name text line source", from = "examples", order = "id" },
      { owner = "from_module", columns = "module symbol path anchor from_file line column kind form source text", from = "links", order = "module, symbol, path, anchor, from_file, line, column" },
      { owner = "path", columns = "source", from = "stubs", order = "path" },
      { owner = "module", columns = "ordinal symbol kind line column length plain", from = "places", order = "ordinal" },
      { owner = "path", columns = "path", from = "public_modules", order = "path" },
    }
    for _, group in ipairs(groups) do
      local columns: mut {string} = {}
      for column in group.columns:gmatch("%S+") do
        columns[#columns + 1] = column
      end
      local digests, group_trouble = grouped(db, group.owner, columns, group.from, group.order)
      if digests == nil then return nil, group_trouble end
      carried[#carried + 1] = digests
      if #carried == 1 then imports = digests end
      if group.from == "public_modules" then public = digests end
      if group.from == "links" then linked = digests end
      if group.from == "bound" then bound = digests end
      if group.from == "decl_imports" then edges = digests end
      by_file[#by_file + 1] = group.owner == "file"
    end
    local shared, shared_trouble = db:rows(
      "SELECT coalesce((SELECT group_concat(key || ' ' || lower(hex(value)), char(10) " ..
        "ORDER BY key) FROM meta WHERE key IN " .. closure_meta .. "), '')")
    if shared == nil then return nil, tostring(shared_trouble) end
    local shared_row = assert(shared[1], "the shared meta query returns one row")
    local image, image_trouble = db:rows(
      "SELECT coalesce((SELECT lower(hex(value)) FROM meta WHERE key = '" .. gated_meta .. "'), '')")
    if image == nil then return nil, tostring(image_trouble) end
    local image_row = assert(image[1], "the gated meta query returns one row")
    local decl_rows, decl_trouble = db:rows(
      "SELECT path, lower(hex(sha256(source))), CAST(inflate(source) AS TEXT) FROM decls " ..
        "ORDER BY path")
    if decl_rows == nil then return nil, tostring(decl_trouble) end
    local declared, declared_trouble = grouped(db, "module",
      { "symbol", "source_symbol", "exported", "kind", "signature", "text", "file", "line" },
      "docs WHERE module IN (SELECT path FROM decls)", "id")
    if declared == nil then return nil, declared_trouble end
    local names, names_trouble = db:rows(
      "SELECT path FROM modules WHERE kind NOT IN ('test', 'example') ORDER BY path")
    if names == nil then return nil, tostring(names_trouble) end
    local basis: closure_store.Basis = {
      modules = {}, shared = Hash.hex_sha256("closure-store-9\n" .. shared_row:text(1)),
      image = Hash.hex_sha256("closure-store-9 " .. gated_meta .. "\n" .. image_row:text(1)),
      kinds = {}, pairable = {}, decls = {}, decl_requires = {},
      pure = {}, stripped = {}, bytecode = {}, pure_decls = {}, texts = {}, text_edges = {}, type_requires = {}, sources = {}, edges = {},
    }
    -- Each module's own columns, including its source digest, which start its line.
    local own: mut {string:string} = {}
    for _, row in ipairs(rows) do
      own[row:text(1)] = row:text(2) .. "\t"
      local line: mut {string} = { row:text(2) }
      for i, digests in ipairs(carried) do
        line[#line + 1] = digests[if by_file[i] == true then row:text(3) else row:text(1) end] or ""
      end
      basis.modules[row:text(1)] = table.concat(line, "\t")
      local kind = row:text(2):match("^[^\t]*\t([^\t]*)")
      assert(kind ~= nil, "the second column of a module's row holds its kind")
      basis.kinds[row:text(1)] = kind
    end
    for _, row in ipairs(names) do
      local name = row:text(1)
      basis.pairable[#basis.pairable + 1] = name
    end
    -- The first three groups are the imports, the declaration imports and the bound names.
    local kept: mut {{string:string}} = {}
    for i = 1, 3 do
      kept[i] = assert(carried[i], "the first three groups are read")
    end
    -- Only for a run that holds the pure store. Stripping every chunk is only for the pure store, and a refused chunk
    -- would otherwise stop a run that never reads the result.
    local pure_rows: {Sqlite.Row} = {}
    if pure == true then
      local found, pure_trouble = db:rows(
        "SELECT path, kind, file, lower(hex(sha256(tests))), chunk(bytecode) FROM modules ORDER BY path")
      if found == nil then return nil, tostring(pure_trouble) end
      pure_rows = found
      -- The checker reads a standard-library module's stub ([`lang.standard_text`]). A stub drops comments but keeps
      -- every token at its source line and column ([`internal.build.syntax_stub`]), so these digests change with a
      -- module's declared types and with any line added or removed above them.
      local stubbed, stubbed_trouble = db:rows(
        "SELECT path, lower(hex(sha256(inflate(source)))), CAST(inflate(source) AS TEXT) FROM stubs ORDER BY path")
      if stubbed == nil then return nil, tostring(stubbed_trouble) end
      for _, row in ipairs(stubbed) do
        basis.texts[row:text(1)] = row:text(2)
        basis.text_edges[row:text(1)] = closure_store.required_by(row:text(3))
      end
      local sourced, sourced_trouble = db:rows(
        "SELECT path FROM modules WHERE kind IN ('test', 'example') ORDER BY path")
      if sourced == nil then return nil, tostring(sourced_trouble) end
      for _, row in ipairs(sourced) do
        local path = row:text(1)
        local before = if earlier ~= nil then earlier.type_requires[path] else nil end
        local columns = assert(own[path])
        if earlier ~= nil and before ~= nil and (earlier.modules[path] or ""):sub(1, #columns) == columns then
          basis.type_requires[path] = before
        else
          local source, source_trouble = db:one("SELECT CAST(inflate(source) AS TEXT) FROM modules WHERE path = ?1",
            { text(path) })
          if source == nil then return nil, tostring(source_trouble) end
          basis.type_requires[path] = type_requires(source:text(1))
        end
      end
    end
    -- Modules whose source a walk of code that reads module text ([`internal.build.code_walk`]) can keep
    -- ([`source_kept`]), for either a pure or full store. The pure address holds each source's digest, the columns
    -- its row keeps beside it and its imports' digest. The full address already holds the module's line, which
    -- includes its source, so it stores an empty string.
    local digest = if pure == true then "kind || char(9) || file || char(9) || lower(hex(sha256(tests))) || char(9) || " ..
        "lower(hex(sha256(inflate(source))))" else "''" end
    local hashed, hashed_trouble = db:rows(
      "SELECT path, " .. digest .. " FROM modules WHERE kind NOT IN ('test', 'example') " ..
        "AND length(source) > 0 ORDER BY path")
    if hashed == nil then return nil, tostring(hashed_trouble) end
    for _, row in ipairs(hashed) do
      basis.sources[row:text(1)] = if pure == true then row:text(2) .. "\t" .. (imports[row:text(1)] or "") else "" end
    end
    local imported, imported_trouble = db:rows("SELECT path, requires FROM imports ORDER BY path, requires")
    if imported == nil then return nil, tostring(imported_trouble) end
    local lists: mut {string:mut {string}} = {}
    for _, row in ipairs(imported) do
      local list: mut {string} = lists[row:text(1)] or {}
      lists[row:text(1)] = list
      table.insert(list, row:text(2))
    end
    for path, list in pairs(lists) do
      basis.edges[path] = list
    end
    for _, row in ipairs(pure_rows) do
      local path = row:text(1)
      local line: mut {string} = { path, row:text(2), row:text(3), row:text(4) }
      for _, digests in ipairs(kept) do
        line[#line + 1] = digests[path] or ""
      end
      basis.pure[path] = table.concat(line, "\t")
      local code = row:blob(5)
      local dumped = Hash.hex_sha256(code)
      basis.bytecode[path] = dumped
      local before = if earlier ~= nil and earlier.bytecode[path] == dumped then earlier.stripped[path] else nil end
      if before ~= nil then
        basis.stripped[path] = before
      else
        local stripped, why = lua_tail.stripped(code, path)
        if stripped == nil then return nil, why end
        basis.stripped[path] = Hash.hex_sha256(stripped)
      end
    end
    for _, row in ipairs(decl_rows) do
      basis.decls[row:text(1)] = "decl " .. row:text(1) .. " " .. row:text(2) .. " " .. (declared[row:text(1)] or "") ..
        " " .. (linked[row:text(1)] or "") .. " " .. (bound[row:text(1)] or "") .. " " ..
        (edges[row:text(1)] or "") .. " " .. (public[row:text(1)] or "")
      basis.decl_requires[row:text(1)] = closure_store.required_by(row:text(3))
      basis.pure_decls[row:text(1)] = "decl " .. row:text(1) .. " " .. row:text(2) .. " " ..
        (bound[row:text(1)] or "") .. " " .. (edges[row:text(1)] or "")
    end
    return basis, ""
  end
  local basis, read_trouble = read()
  local _, _ = db:close()
  if basis == nil then return nil, whole .. ": " .. read_trouble end
  return basis, ""
end

--- Returns the basis for the closure stores of the projection at `whole`, or nil and an error message if reading
--- fails. If an earlier run saved a basis for this exact file beside it ([`memo_token`]), returns that basis instead
--- of hashing every row of the projection. If the projection has changed since, the saved basis still avoids most of
--- the work ([`read_basis`]).
---
--- When `pure` is true, also populates the fields that [`closure_store.address`] and [`closure_store.write`] take for
--- the pure store (`pure`, `stripped`, `bytecode`, `pure_decls`). Without `pure`, those fields are empty.
---
--- `now_ns` is the timestamp used to check the file's age, defaulting to the current clock time. A test for caching
--- an old-enough file can pass a later timestamp instead of waiting two seconds.
function closure_store.basis(whole: string, pure?: boolean, now_ns?: integer): closure_store.Basis?, string
  local code = memo_code(pure)
  local token = memo_token(whole, now_ns)
  local kept = if code ~= nil then remembered(whole, code) else nil end
  if kept ~= nil and kept.token == token then return kept.basis, "" end
  local made, made_trouble = read_basis(whole, pure, if kept ~= nil then kept.basis else nil end)
  if made == nil then return nil, made_trouble end
  if code ~= nil and token ~= nil then remember(whole, code, token, made) end
  return made, ""
end

--- Declarations that a module reads without `require`, which a closure store carries beside it. These are the new
--- checker's declarations of globals and the standard library, which [`lang.checker_declarations`]'s `carried` reads
--- by name ([`Store.source`]) when compiling a project, such as a test.
local declared_beside: {string:{string}} = {
  ["lang.checker_declarations"] = { "lang.prelude", "lang.stdlib" },
}

--- Returns the sorted module names from `names` (an import closure's module names, [`test_inputs.modules`]) that the
--- projection in `basis` holds. Names provided only by a declaration are omitted. `declared` returns those.
local function stored(basis: closure_store.Basis, names: {string}): {string}
  local seen: mut {string:boolean} = {}
  local out: mut {string} = {}
  local function add(name: string)
    if seen[name] == true or basis.modules[name] == nil then return end
    seen[name] = true
    out[#out + 1] = name
  end
  for _, name in ipairs(names) do
    add(name)
  end
  table.sort(out)
  return out
end

--- Returns the sorted declaration names from `basis` that a closure store for `names` holds. This includes each
--- declaration in `names` and each declaration they require, directly or indirectly, so any declaration the checker
--- reads to type another is carried beside it and editing it changes the address. An import closure holds each
--- declaration a module in it requires by value, and each declaration a test module in it requires by `require` or
--- `local type ... = require`. A non-test module's type-only edges are not followed ([`test_inputs.modules`]). The
--- core's raw modules (`internal.cosmic.*`) and [`cosmic.sys`] are carried only by closures whose wrappers require
--- them, and editing one changes only those stores.
---
--- Declarations carried beyond `names` over-approximate the address. Editing a declaration carried only this way
--- changes the address and runs tests even if no test reads it. This walk keeps a store complete for the checker. It
--- follows declarations only. Any tree module that a declaration requires is already in `names`, because a test
--- closure holding the declaration also holds that module ([`internal.build.test_inputs`]'s `declared_modules`).
--- [`internal.build.tree_checks`] (`declarations`) refuses a declaration that requires a name that is neither a
--- module nor a declaration in the tree.
local function declared(basis: closure_store.Basis, names: {string}): {string}
  local roots: mut {string} = {}
  for _, name in ipairs(names) do
    roots[#roots + 1] = name
    for _, beside in ipairs(declared_beside[name] or {}) do
      roots[#roots + 1] = beside
    end
  end
  local reached, _ = CodeWalk.walk(roots, function(name: string): ({string}) | (nil, Failure)
    if basis.decls[name] == nil then return {} end
    local requires = assert(basis.decl_requires[name], "a declaration is stored with its requires")
    return requires
  end)
  local out: mut {string} = {}
  for _, name in ipairs(reached or {}) do
    if basis.decls[name] ~= nil then out[#out + 1] = name end
  end
  return out
end

--- Returns the sorted module names from `basis` whose stubs the pure store for `names` keeps because the test names
--- them. This includes each module in `roots` ([`type_requires`]) that the store holds and that has a stub, plus any
--- such module required by a kept stub or by a declaration that a kept stub requires (such as
--- internal/cosmic/hash.d.tl requiring cosmic.failure). These are the stubs the checker reads to type a snippet that
--- requires them ([`lang.standard_text`]), and no more. A module that the test imports only in other ways keeps its
--- stripped bytecode and no text.
local function text_kept(basis: closure_store.Basis, names: {string}, roots: {string}): {string}
  local held: mut {string:boolean} = {}
  for _, name in ipairs(stored(basis, names)) do
    held[name] = true
  end
  local seen: mut {string:boolean} = {}
  local out: mut {string} = {}
  local stack: mut {string} = {}
  for _, name in ipairs(roots) do
    stack[#stack + 1] = name
  end
  while #stack > 0 do
    local name = table.remove(stack)
    if name ~= nil and seen[name] ~= true and basis.decls[name] ~= nil then
      -- A declaration has no stub of its own: the checker reads it, and the stubs of what it requires.
      seen[name] = true
      for _, required in ipairs(basis.decl_requires[name] or {}) do
        stack[#stack + 1] = required
      end
    elseif name ~= nil and seen[name] ~= true and held[name] == true and basis.texts[name] ~= nil then
      seen[name] = true
      out[#out + 1] = name
      for _, required in ipairs(basis.text_edges[name] or {}) do
        stack[#stack + 1] = required
      end
    end
  end
  table.sort(out)
  return out
end

--- Returns true if the test or example whose closure is `names` imports a module that declares it reads `word`
--- ([`internal.build.code_walk`]'s `markers`).
local function declares(names: {string}, word: string): boolean
  local present: mut {string:boolean} = {}
  for _, name in ipairs(names) do
    present[name] = true
  end
  for marker, spelled in pairs(CodeWalk.markers) do
    if spelled == word and present[marker] == true then return true end
  end
  return false
end

--- Returns the sorted module names whose source a pure or full store for `names` keeps. This includes the modules
--- reached by each walk ([`internal.build.code_walk`]) that a module in `names` declares it reads. The walk follows
--- the whole projection's imports, just as the identity walks the binary's imports, so a module reached by a type
--- alone is kept even when the closure omits it. A reached module with no source in the projection is omitted, just
--- as an absent module is omitted from the identity.
local function source_kept(basis: closure_store.Basis, names: {string}): {string}
  local seen: mut {string:boolean} = {}
  local out: mut {string} = {}
  for _, word in ipairs(CodeWalk.walks) do
    if declares(names, word) then
      local reached, _ = CodeWalk.reach(word, function(name: string): ({string}) | (nil, Failure)
        return basis.edges[name] or {}
      end)
      for _, name in ipairs(reached or {}) do
        if seen[name] ~= true and (basis.sources[name] ~= nil or basis.decls[name] ~= nil) then
          seen[name] = true
          out[#out + 1] = name
        end
      end
    end
  end
  table.sort(out)
  return out
end

--- Returns the modules in `basis` that the example module `name` could be paired with by name
--- ([`internal.build.writer`]'s `insert_examples`). With `_example` removed from `name`, a module matches if it
--- equals the result or if the result starts with the module name followed by `_`. The longest match names the module
--- that `name`'s examples are about.
local function candidates(basis: closure_store.Basis, name: string): {string}
  local stem = name:sub(1, #name - #"_example")
  local out: mut {string} = {}
  for _, path in ipairs(basis.pairable) do
    if path == stem or stem:sub(1, #path + 1) == path .. "_" then out[#out + 1] = path end
  end
  return out
end

--- Maps each basis line to its digest for the life of the process. Tests and examples share most of their modules.
--- Without this map, every test module's address hashes each shared module again (0.12 s of a 0.27 s run). A line's
--- digest stands for the line in an address, as `basis.shared` stands for the meta rows. The address changes with any
--- byte of any line, and the cache keys on the whole line.
local line_digests: mut {string:string} = {}

--- Returns the hex SHA-256 digest of `line`, computed once.
local function digest_of_line(line: string): string
  local digest = line_digests[line]
  if digest == nil then
    digest = Hash.hex_sha256(line)
    line_digests[line] = digest
  end
  return digest
end

--- Returns the address of the closure store for `names` over `basis`. The address is the digest of everything the
--- store's bytes depend on: its modules' lines, the modules each example module in `names` could be paired with
--- (`candidates`), its declarations' lines (`declared`), the basis's shared digest, the `gated_meta` row digest if
--- `names` holds a module that reads it, and `salt`. `salt` identifies the code that writes the store.
--- [`internal.build.test_key`] passes a digest of the stripped bytecode of this module, internal.build.schema and
--- what they require, excluding the projection's writer whose edits do not change a store's bytes. Editing, adding or
--- removing a module or declaration outside the closure changes none of these, so neither the address nor the store
--- changes. The one exception is to add or remove a module that an example in the closure could be paired with.
--- Because a key references the store by its address, any row included in the store but omitted here would let a test
--- stay cached when it should run.
---
--- With `own`, returns the address of the pure store ([`closure_store.write`]). This is the digest of each module's
--- line in `basis.pure` (with bytecode stripped of debug information, except for the test's own module `own`, which
--- keeps it), each declaration's line, and the kept stubs. It changes with a module's bytecode and its row contents.
--- A comment, blank line or moved line changes the address only in a module whose stub is kept, because a stub keeps
--- each token at its source line.
---
--- With `bare` and no `own`, returns the address of the full store without its text ([`closure_store.write`]), which
--- is the full address with a line marking it as bare.
function closure_store.address(basis: closure_store.Basis, names: {string},
                               salt: string, own?: string, bare?: boolean): string
  if own ~= nil then
    local pure: mut {string} = { basis.shared, salt, "pure " .. own }
    if carries_image(names) then pure[#pure + 1] = "meta " .. gated_meta .. " " .. basis.image end
    for _, name in ipairs(text_kept(basis, names, basis.type_requires[own] or {})) do
      pure[#pure + 1] = digest_of_line("text " .. name .. " " .. assert(basis.texts[name], "a stored name has its text's digest"))
    end
    for _, name in ipairs(source_kept(basis, names)) do
      local held = basis.pure_decls[name] or assert(basis.sources[name], "a kept source has its digest")
      pure[#pure + 1] = digest_of_line("source " .. name .. " " .. held)
    end
    for _, name in ipairs(stored(basis, names)) do
      local held = if name == own then basis.bytecode[name] else basis.stripped[name] end
      pure[#pure + 1] = digest_of_line(assert(basis.pure[name], "a stored name has its pure line") ..
          "\t" .. assert(held, "a stored name has its bytecode's digest"))
    end
    for _, name in ipairs(declared(basis, names)) do
      pure[#pure + 1] = digest_of_line((assert(basis.pure_decls[name], "a declared name has its pure line")))
    end
    return Hash.hex_sha256(table.concat(pure, "\n"))
  end
  local lines: mut {string} = { basis.shared, salt }
  if bare == true then lines[#lines + 1] = "bare" end
  if carries_image(names) then lines[#lines + 1] = "meta " .. gated_meta .. " " .. basis.image end
  local held: mut {string:boolean} = {}
  for _, name in ipairs(stored(basis, names)) do
    held[name] = true
    lines[#lines + 1] = digest_of_line((assert(basis.modules[name], "a stored name has its line")))
    if basis.kinds[name] == "example" then
      lines[#lines + 1] = "pairs " .. name .. " " .. table.concat(candidates(basis, name), " ")
    end
  end
  for _, name in ipairs(source_kept(basis, names)) do
    if held[name] == nil then
      local line = basis.modules[name] or assert(basis.decls[name], "a kept source has its line")
      lines[#lines + 1] = digest_of_line("source " .. line)
    end
  end
  for _, name in ipairs(declared(basis, names)) do
    lines[#lines + 1] = digest_of_line((assert(basis.decls[name], "a declared name has its line")))
  end
  return Hash.hex_sha256(table.concat(lines, "\n"))
end

--- Returns the statements that fill a closure store's fresh schema from the projection attached as `whole`, except
--- for its text-derived rows ([`closed_text`]):
---
--- - For modules in `temp.wanted`: their rows, the edges among them and the names they bind.
--- - The declarations in `temp.declared` (`declared`) and the names they bind.
--- - For both: every edge the checker follows (`decl_imports`), which [`internal.build.plans`] reads for a
---   standard-library module on a sealed database ([`internal.build.test_key`]'s `closure_fill`).
--- - The stubs of modules in `temp.kept`.
--- - The `meta` rows kept by `closure_meta`, plus the `gated_meta` row when `image` is true.
---
--- Zones, CA roots, components and notices are omitted, because the core, [`cosmic.time`] and [`internal.build.bom`]
--- read those only from the tool's own database.
---
--- A `pure` store omits source and source hash except for modules in `temp.sourced`. Bytecode is copied as stored in
--- the projection. [`closure_store.write`] strips debug information from all modules except the test's own and
--- numbers it by instruction.
local function closed(image: boolean, pure: boolean): {string}
  local function long(column: string): string
    return if pure then "CASE WHEN path IN temp.sourced THEN " .. column .. " ELSE X'' END" else column end
  end
  local statements: mut {string} = {
    meta_statement(image),
    -- Copies every column except the key, which holds the compiler's identity. No worker reads a store's keys, and
    -- the store's address holds what the compiler made instead ([`Basis`]).
    "INSERT INTO main.modules (path, file, kind, source_hash, key, bytecode, tests, source) " ..
      "SELECT path, file, kind, " .. long("source_hash") .. ", X'', bytecode, tests, " .. long("source") ..
      " FROM whole.modules WHERE path IN temp.wanted ORDER BY path",
    -- Modules kept for their source beside the closure ([`source_kept`]). They have no bytecode, so requiring one is
    -- refused as kept for its source alone and runs nothing. A worker computes the identity of a walk
    -- ([`internal.build.code_identity`]) over the same modules as the program.
    "INSERT INTO main.modules (path, file, kind, source_hash, key, bytecode, tests, source) " ..
      "SELECT path, file, kind, source_hash, X'', X'', tests, source FROM whole.modules " ..
      "WHERE path IN temp.sourced AND path NOT IN temp.wanted ORDER BY path",
    "INSERT INTO main.imports SELECT * FROM whole.imports " ..
      "WHERE (path IN temp.wanted OR path IN temp.sourced) AND (requires IN temp.wanted OR requires IN temp.sourced OR " ..
      "requires NOT IN (SELECT path FROM whole.modules)) " ..
      "ORDER BY path, requires",
    "INSERT INTO main.decl_imports SELECT * FROM whole.decl_imports " ..
      "WHERE path IN temp.wanted OR path IN temp.declared ORDER BY path, requires",
    "INSERT INTO main.bound SELECT * FROM whole.bound " ..
      "WHERE path IN temp.wanted OR path IN temp.declared ORDER BY path, name",
    "INSERT INTO main.decls SELECT * FROM whole.decls WHERE path IN temp.declared " ..
      "ORDER BY path",
    "INSERT OR IGNORE INTO main.decls SELECT * FROM whole.decls WHERE path IN temp.sourced ORDER BY path",
    -- Stubs (internal.build.syntax_stub) for the store's standard-library modules, which a checker running in the
    -- worker ([`lang.standard_text`]) reads the same way a project's checker does.
    "INSERT INTO main.stubs SELECT * FROM whole.stubs WHERE path IN temp.kept ORDER BY path",
  }
  if not pure then
    -- Modules covered by a public source ([`internal.cosmic.symbols`]'s `public_only`). A worker reading its store's
    -- docs finds them the same way a project reads the binary's docs.
    statements[#statements + 1] = "INSERT INTO main.public_modules SELECT path FROM whole.public_modules " ..
      "WHERE path IN temp.wanted OR path IN temp.declared ORDER BY path"
  end
  return statements
end

--- Returns the statements that copy the text-derived rows from the tables that [`withheld_tables`] removes from other
--- stores. `uses_from` names the table the uses come from: the projection's own table (keyed by the referenced symbol
--- first) or [`closure_store.extract`]'s table, which a closure looks up by source module without scanning the rest.
---
--- Each table's rows are inserted in the order that the address digests ([`closure_store.basis`]). Docs, catalog and
--- examples go in by module (and file) first, then in the projection's order within a module, which the address
--- digests. The projection's order across modules, which the projection's writer decides and no digest holds, sets no
--- id.
local function closed_text(uses_from: string): {string}
  return {
    -- Where the store's modules declare their types and members (`cosmic lsp` reads them from a sealed database too).
    "INSERT INTO main.places SELECT * FROM whole.places WHERE module IN temp.wanted " ..
      "ORDER BY module, ordinal",
    "INSERT INTO main.docs (module, symbol, source_symbol, exported, kind, signature, " ..
      "text, file, line) SELECT module, symbol, source_symbol, exported, kind, signature, " ..
      "text, file, line FROM whole.docs WHERE module IN temp.wanted " ..
      "OR module IN temp.declared ORDER BY module, id",
    "INSERT INTO main.uses SELECT * FROM " .. uses_from .. " WHERE from_module IN temp.wanted " ..
      "ORDER BY module, symbol, from_module, line",
    -- Links made by the store's modules and declarations. A link from a Markdown, C or Zig file (from_module "")
    -- belongs to no module, so no closure includes it.
    "INSERT INTO main.links SELECT * FROM whole.links WHERE from_module IN temp.wanted " ..
      "OR from_module IN temp.declared " ..
      "ORDER BY module, symbol, path, anchor, from_file, line, column",
    "INSERT INTO main.examples (module, name, text, file, line, source) " ..
      "SELECT module, name, text, file, line, source FROM whole.examples " ..
      "WHERE file IN (SELECT file FROM whole.modules WHERE path IN temp.wanted) " ..
      "ORDER BY module, file, id",
    "INSERT INTO main.catalog (kind, module, symbol, message, text, file, line) " ..
      "SELECT kind, module, symbol, message, text, file, line FROM whole.catalog " ..
      "WHERE module IN temp.wanted ORDER BY module, id",
  }
end

--- The tables of text-derived rows a pure store withholds.
closure_store.withheld_names = {
  "docs_words", "docs_fts", "catalog_fts", "examples_fts", "docs", "catalog", "examples", "links", "uses", "places",
}

--- Returns the statement that replaces the withheld table `name` with a view of a table that does not exist. SQLite
--- prints that table's name after "no such table: main.", so querying `name` still fails and the failure tells the
--- test what to declare.
function closure_store.withheld_view(name: string): string
  return "CREATE VIEW main." .. name .. " AS SELECT 1 FROM \"" .. name .. ", which this test's store withholds: " ..
    "the test declares `Test.policy { store_text = true }`, or the module that reads it requires " ..
    "internal.build.reads.all\""
end

--- Statements that remove the tables of text-derived rows from a pure store ([`closure_store.write`]), dropping
--- virtual tables first. Each removed table changes with a comment, a blank line or a moved line in the module it
--- describes. `docs`, `examples`, `links` and `uses` hold comments, examples and lines. `docs_words` holds the words
--- of the comments. `places` holds the line and column of each name. `catalog` holds the lines of the error sites its
--- modules document (its `code` rows, the checker's static data, are of no test that reads module text).
---
--- `stubs` stays: it holds the rows of the modules a test names ([`text_kept`]). Reading a module's withheld source
--- still fails ([`Store.withheld`]). The `pure_store` row marks the store as pure for readers that would otherwise
--- mistake a missing table for a missing hint ([`internal.cosmic.symbols`]).
local withheld_tables: mut {string} = {
  "DROP TABLE main.docs_words",
  "DROP TABLE main.docs_fts", "DROP TABLE main.catalog_fts", "DROP TABLE main.examples_fts",
  "DROP TABLE main.docs", "DROP TABLE main.catalog", "DROP TABLE main.examples", "DROP TABLE main.links",
  "DROP TABLE main.uses", "DROP TABLE main.places",
  "INSERT OR REPLACE INTO main.meta (key, value) VALUES ('pure_store', X'31')",
}
for _, name in ipairs(closure_store.withheld_names) do
  local view = closure_store.withheld_view(name)
  withheld_tables[#withheld_tables + 1] = view
end

--- Writes a database at `path` holding the projection's `uses` rows keyed by the module that makes them.
--- [`closure_store.write`] uses it to find a closure's rows by source module, because the projection's own table is
--- keyed by the referenced symbol and would scan every row. This database is an auxiliary for one extraction run and
--- not a store, so the index adds no bytes to any store or shipped database. Its contents depend only on the
--- projection's rows, and it replaces any file already at `path`.
function closure_store.extract(whole: string, path: string): boolean, string
  local _, _ = Fs.remove(path)
  local opened, open_trouble = Sqlite.open(path, { writable = true, create = true })
  if opened == nil then return false, tostring(open_trouble) end
  local db: Sqlite.Handle = opened
  local function fill(handle: Sqlite.Handle): boolean, string
    local attached, attach_trouble = handle:run("ATTACH DATABASE ?1 AS whole",
      { text(whole) })
    if not attached then return false, tostring(attach_trouble) end
    local statements = {
      "PRAGMA main.journal_mode = MEMORY",
      "PRAGMA synchronous = OFF",
      "CREATE TABLE main.uses (module TEXT NOT NULL, symbol TEXT NOT NULL, " ..
        "from_module TEXT NOT NULL, from_file TEXT NOT NULL, line INTEGER NOT NULL, " ..
        "PRIMARY KEY (from_module, module, symbol, line)) WITHOUT ROWID",
      "INSERT INTO main.uses (module, symbol, from_module, from_file, line) " ..
        "SELECT module, symbol, from_module, from_file, line FROM whole.uses",
      "DETACH whole",
    }
    for _, statement in ipairs(statements) do
      local ok, failure = handle:exec(statement)
      if not ok then return false, tostring(failure) end
    end
    return true, ""
  end
  local ok, trouble = fill(db)
  local _, _ = db:close()
  if not ok then
    local _, _ = Fs.remove(path)
    return false, trouble
  end
  return true, ""
end

--- Flushes the file at `path` to the disk: `VACUUM INTO` leaves its
--- output unsynced, and a store cut short by a crash after its rename
--- would stand at its address for good.
local function sync(path: string): boolean, string
  local fd, trouble = sys.open(path, sys.O_RDONLY)
  if fd == nil then return false, path .. ": " .. trouble end
  local synced, sync_trouble = sys.fsync(fd)
  local _, _ = sys.close(fd)
  if not synced then return false, path .. ": " .. sync_trouble end
  return true, ""
end

--- Cached chunks produced by [`lua_tail.numbered`] for each module's bytecode, keyed by the module's path and
--- bytecode digest. The chunk is the same in every pure store that holds the module, and numbering each store's
--- modules again would take about three times the work of writing the rest of the store.
local numbered_chunks: mut {string:string} = {}

--- Writes the closure store for `names` (see [`closure_store.address`]) at `out` from the projection at `whole` with
--- basis `basis`. A sandboxed worker for a test whose module's import closure is `names` receives this store at
--- o/cosmic.db in place of the projection ([`internal.build.test_sandbox`]), so an edit outside the closure leaves
--- the store unchanged. Like the projection, the store is a function of its rows alone: a fresh schema filled in one
--- order and vacuumed, naming neither its address nor the code that wrote it (internal/build/closure_store_test.tl
--- holds two writes of the same rows to the same bytes). The file is synced before it is moved into place, because a
--- store is written once and read as it is from then on.
---
--- When `own` (the name of the test module) is given, writes the pure store instead. Nothing in a pure store changes
--- with a comment, a blank line or a moved line except the stubs it keeps, which keep each token at its line. The
--- modules' source and source hash are empty. The stubs, places, docs, uses, links, examples and catalog tables hold
--- no rows, except the stubs of the standard-library modules the test module names with a top-level
--- `local type _ = require(...)` ([`type_requires`]) and the modules their stubs require ([`text_kept`]), which the
--- address digests. Every module's bytecode except `own`'s is stripped of its debug information, so a test that reads
--- such a row finds none and fails, and the store's bytes follow from [`closure_store.address`]'s pure address. The
--- stripped bytecode is numbered by instruction ([`lua_tail.numbered`]), a function of the stripped bytecode that the
--- address digests, so the coverage hook still sees each instruction an imported module runs and the runner places it
--- at the line of the run's own text ([`internal.build.test_hits`]'s `take`).
---
--- When `bare` is true and `own` is nil, writes the full store without its text: the modules, their source, bytecode
--- and stubs match the full store, and the tables of text-derived rows are omitted as in the pure store
--- ([`withheld_tables`]). This is for a test that starts the program and reads no documentation.
function closure_store.write(whole: string, out: string, names: {string},
                             basis: closure_store.Basis, extraction?: string,
                             own?: string, bare?: boolean): boolean, string
  local image = carries_image(names)
  local withheld = own ~= nil or bare == true
  local function fill(db: schema.Build): boolean, string
    local wanted = stored(basis, names)
    local lists: {{table_name: string, names: {string}}} = {
      { table_name = "wanted", names = wanted },
      { table_name = "declared", names = declared(basis, names) },
      { table_name = "sourced", names = source_kept(basis, names) },
      { table_name = "kept",
        names = if own ~= nil then text_kept(basis, names, basis.type_requires[own] or {}) else wanted end },
    }
    for _, list in ipairs(lists) do
      local ok, failure = db:exec("CREATE TEMP TABLE " .. list.table_name .. " (path TEXT PRIMARY KEY)")
      if not ok then return false, tostring(failure) end
      for _, name in ipairs(list.names) do
        local put, refused = db:run("INSERT INTO temp." .. list.table_name .. " (path) VALUES (?1)", { text(name) })
        if not put then return false, tostring(refused) end
      end
    end
    local attached, attach_trouble = db:run("ATTACH DATABASE ?1 AS whole",
      { text(whole) })
    if not attached then return false, tostring(attach_trouble) end
    local uses_from = "whole.uses"
    if extraction ~= nil and not withheld then
      local extracted, extract_trouble = db:run("ATTACH DATABASE ?1 AS extracted",
        { text(extraction) })
      if not extracted then
        local _, _ = db:exec("DETACH whole")
        return false, tostring(extract_trouble)
      end
      uses_from = "extracted.uses"
    end
    -- Deferred: the writes land in the memory database; an immediate begin would also take the write lock
    -- of the attached `whole` and `extracted` files, which forked copies (internal.build.test_key) share.
    local made, refused = db:transact(function(): (true) | (nil, Failure)
      for _, statement in ipairs(closed(image, own ~= nil)) do
        local ok, failure = db:exec(statement)
        if not ok then return nil, Failure.new(tostring(failure)) end
      end
      if not withheld then
        for _, statement in ipairs(closed_text(uses_from)) do
          local ok, failure = db:exec(statement)
          if not ok then return nil, Failure.new(tostring(failure)) end
        end
      end
      for _, statement in ipairs(schema.rebuild("main.")) do
        local ok, failure = db:exec(statement)
        if not ok then return nil, Failure.new(tostring(failure)) end
      end
      if withheld then
        -- The tables of text-derived rows are dropped rather than left empty: querying one fails ("no such table")
        -- instead of returning no rows, so a test that reads text it was not given cannot pass on an empty result.
        for _, statement in ipairs(withheld_tables) do
          local ok, failure = db:exec(statement)
          if not ok then return nil, Failure.new(tostring(failure)) end
        end
      end
      if own ~= nil then
        local held, held_trouble = db:rows(
          "SELECT path, chunk(bytecode) FROM main.modules WHERE path <> ?1 AND path IN temp.wanted", { text(own) })
        if held == nil then return nil, held_trouble end
        for _, row in ipairs(held) do
          local code = row:blob(2)
          local chunk_key = row:text(1) .. "\0" .. Hash.hex_sha256(code)
          local numbered = numbered_chunks[chunk_key]
          if numbered == nil then
            local made, why = lua_tail.numbered(code, row:text(1))
            if made == nil then return nil, Failure.new(why) end
            numbered_chunks[chunk_key] = made
            numbered = made
          end
          local ok, failure = db:run("UPDATE main.modules SET bytecode = ?1 WHERE path = ?2",
            { { blob = numbered }, text(row:text(1)) })
          if not ok then return nil, failure end
        end
      end
      return true
    end, "deferred")
    local _, _ = db:exec("DETACH whole")
    if extraction ~= nil and not withheld then local _, _ = db:exec("DETACH extracted") end
    if not made then return false, tostring(refused) end
    -- Written to `out`'s fixed `.building` name, which no other run writes or sweeps concurrently. Only `cosmic test`
    -- writes a checkout's stores, and only one run holds the checkout's rebuild lock (internal.build.rebuild_lock) at
    -- a time, so any `.building` file that internal.build.test_key's `sweep_stores` finds was cut short.
    local _, _ = Fs.remove(out .. ".building")
    local vacuumed, vacuum_trouble = db:run("VACUUM INTO ?1", { text(out .. ".building") })
    if not vacuumed then return false, tostring(vacuum_trouble) end
    local synced, sync_trouble = sync(out .. ".building")
    if not synced then return false, sync_trouble end
    local moved, move_why = Fs.rename(out .. ".building", out)
    if not moved then return false, tostring(move_why) end
    return true, ""
  end
  return schema.in_memory(fill)
end

return closure_store
