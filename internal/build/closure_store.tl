--- Writing the store of a test module's import closure: what a
--- sandboxed worker of a test whose module does not declare `store` is
--- given at o/cosmic.db in the projection's place ([`internal.build.test_sandbox`]),
--- derived from the projection [`internal.build.writer`] writes and kept by
--- `cosmic test` under the build directory's stores/ by its address ([`internal.build.test_key`]), so an
--- edit to a module outside the closure leaves the store as it was. A
--- test's key holds the store by the digest of its bytes
--- ([`internal.build.declared_key`]'s `store_digest`), not by its address: the
--- address says only where a store is and whether it must be written, so
--- an edit to the code that writes it that leaves its bytes as they were
--- moves no key.
---
--- It is apart from the projection's writer because its code salts
--- every store's address ([`internal.build.test_key`]'s `store_writer`), and that
--- writer's need not. What the writer writes reaches a store only
--- through rows and orderings the address digests
--- ([`closure_store.basis`]): each module's columns, the stored (deflated)
--- source's bytes among them, and each module's own imports, the
--- edges the checker follows from it, names bound, docs, uses, catalog,
--- examples and links in the order the store takes them. The order across
--- modules is this module's (`closed`). So an edit to the writer -- a
--- query of the projection, a table only the projection fills -- moves
--- only the addresses of the stores whose rows it moves.

local Clock = require("cosmic.clock")
local CodeWalk = require("internal.build.code_walk")
local Fs = require("cosmic.fs")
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
  --- The `meta` row that names the keys a store withholds from a test, and
  --- what it holds where the store withholds `image_hash` ([`Store.meta`]
  --- raises for a key it names).
  mut withheld_row: string
  mut withheld_text: string
  mut withheld_names: {string}

  --- What every closure store a projection yields is a function of,
  --- read once from the projection ([`closure_store.basis`]).
  ---
  --- Each module is a line naming its path, kind, file, source hash and
  --- tests, then the digests of its bytecode (as `string.dump` wrote it,
  --- however it is stored), of its source as stored
  --- (deflated, by [`internal.build.writer`]), and of the rows a store carries of
  --- it: its imports, the edges the checker follows from it
  --- (`decl_imports`), the names it binds, its docs, uses, catalog,
  --- examples and links (those it makes), each in the order the store
  --- takes them within the module (or file). Each declaration is a line
  --- naming its path and the digests of its source as stored, of its
  --- docs, of its links, of the names it binds and of its edges, and it
  --- records the declarations it requires. A digest covers what
  --- every store holds alike: the `meta` rows it keeps (`closure_meta`).
  --- The row a store holds only where its closure reads it
  --- (`gated_meta`) has a digest of its own.
  ---
  --- What the compiler made of a module is held by what it made, not by
  --- the compiler's identity ([`internal.build.identity`]'s `Identities`). That moves
  --- with every edit to any module a compile or a parse runs, most of
  --- which change nothing it makes. An edit to the compiler that leaves
  --- every row of a closure as it was leaves its store and its address
  --- too.
  record Basis
    modules: mut {string:string}
    shared: string
    --- The digest of the `gated_meta` row, of "" where the projection has
    --- none. The address and the store hold it only for a closure that
    --- reads it ([`closure_store.address`]).
    image: string
    --- Each module's kind, by path.
    kinds: mut {string:string}
    --- The modules an example can be paired with -- neither tests nor
    --- examples -- sorted (see [`internal.build.writer`]'s `insert_examples`).
    pairable: mut {string}
    --- Each declaration's line, by path.
    decls: mut {string:string}
    --- The declarations each declaration requires, by path
    --- ([`required_by`]).
    decl_requires: mut {string:{string}}
    --- The pure store's ([`closure_store.write`]'s `own`) line of each module,
    --- by path: what it holds of a module but its bytecode -- the kind, file,
    --- tests, and the imports, declaration imports and bound names, each by a
    --- digest. Nothing text-derived: no source, source hash, doc, use, link,
    --- example, catalog row, place or stub.
    pure: mut {string:string}
    --- The digest of each module's bytecode with the debug information
    --- stripped ([`lua_tail.stripped`]), by path: what the pure store holds
    --- of every module but its test's own, numbered by instruction
    --- ([`lua_tail.numbered`], a function of it).
    stripped: mut {string:string}
    --- The digest of each module's whole bytecode, debug information
    --- included (as it was dumped, however it is stored), by path: what the
    --- pure store holds of its test's own module.
    bytecode: mut {string:string}
    --- A declaration's line in the pure store: its source (a declaration is
    --- types, with no bytecode to say what it does), the names it binds and
    --- the edges the checker follows from it; not its docs or links.
    pure_decls: mut {string:string}
    --- What the pure store holds of a module its test names with `local type` ([`type_requires`]),
    --- by path: the digest of its stub, inflated so the compressor moves none; none for a module with no stub.
    --- Empty unless the run holds the pure store.
    texts: mut {string:string}
    --- The standard-library modules (`cosmic.*`) each test and example module names with a top-level
    --- `local type _ = require("cosmic.x")`, by path ([`type_requires`]): what its pure
    --- store keeps the text of.
    type_requires: mut {string:{string}}
    --- The names each module's stub requires, by path ([`required_by`]): the checker types a stub
    --- from the stubs of those, so a module a kept stub requires is kept too.
    text_edges: mut {string:{string}}
    --- Each module with a source, by path, with its digest (inflated, so the compressor moves none) where the run
    --- holds the pure store, and "" otherwise: what a store holds of a module whose source it keeps ([`source_kept`]).
    sources: mut {string:string}
    --- The modules each module requires, by path (the `imports` rows), which [`source_kept`] walks from a
    --- walk's roots.
    edges: mut {string:{string}}
  end
end

--- `value`, bound as TEXT: [`internal.build.bind`]'s `text`, restated rather than
--- required so that what salts a store's address is this module and the
--- schema alone ([`internal.build.test_key`]'s `store_writer`), and an edit to the
--- binds the rest of the build shares moves no address.
local function text(value: string): Sqlite.Value
  return { text = value }
end

--- The `meta` rows of a projection a closure store keeps: none that
--- moves with a module outside the closure. `boot_hash` hashes every
--- file of the tree and `projected` signs every module; `writer` and
--- `written_by` name the projection's writer ([`internal.build.work`]'s
--- `writer_modules`), which holds much of the standard library
--- (cosmic.json among it); `compiler` and `compiled_by` name the
--- importer's. Each left out is found in the tool's own `meta`, the
--- next database [`Store.meta`] searches; what writes a closure store is
--- named in its address instead ([`closure_store.address`]'s `salt`), and
--- a test whose closure reads the compiler's identity is keyed by the
--- tool's ([`internal.build.key_parts`]' `meta_readers`).
local closure_meta <const> = "('main', 'runtime_basis')"

--- The `meta` row a closure store holds only where its import closure holds
--- a module that reads it (`image_hash` in [`internal.build.key_parts`]'
--- `meta_readers`). It is the digest of the core's inputs and the
--- compiler's seed files, so it moves with an edit to any of them: a store
--- that held it for every closure would be written again, and every test
--- run again, for an edit no test of it reads. A worker given none finds no
--- row, and in its place a `withheld_meta` row (`withheld_row`) names it:
--- [`Store.meta`] raises for a key it names, where a nil would read as a row
--- the build never wrote. The marker is the same bytes in every such
--- store, so an edit that moves the row's value moves nothing of it.
local gated_meta <const> = "image_hash"

--- The `meta` row that names the keys a store withholds, and what it holds
--- in a store that withholds `gated_meta`: a list of keys, one a line.
closure_store.withheld_row = "withheld_meta"
closure_store.withheld_text = gated_meta

--- Whether a store of the closure `names` holds the `gated_meta` row.
local function carries_image(names: {string}): boolean
  return key_parts.reads_meta(names, gated_meta)
end

--- The statement that fills a store's `meta`: the rows of `closure_meta`, and
--- the `gated_meta` row where `image`, else the marker that withholds it.
local function meta_statement(image: boolean): string
  if image then
    return "INSERT INTO main.meta SELECT * FROM whole.meta WHERE key IN " .. closure_meta ..
      " OR key = '" .. gated_meta .. "' ORDER BY key"
  end
  return "INSERT INTO main.meta SELECT * FROM whole.meta WHERE key IN " .. closure_meta ..
    " UNION ALL SELECT '" .. closure_store.withheld_row .. "', '" .. closure_store.withheld_text .. "' ORDER BY key"
end

--- The names `source`, a declaration's, requires: each literal name
--- handed to `require` -- `local type t = require("name")`, as a
--- declaration requires another's types -- spelled `require("name")`,
--- `require "name"`, with single quotes, or as a long string
--- (`require [[name]]`). It reads more than a parse would: a name
--- written so in a comment is among them, which only makes a store
--- carry, and its address hold, one declaration more. A declaration
--- cannot require a computed name, since the checker types only a
--- literal one. A spelling it misses fails closed: a store, given a
--- worker in the projection's place, holds only the declarations it
--- carries, so one this leaves out is one no test can read, and a test
--- that types it fails rather than standing. Scanned here rather than taken from the
--- importer's parse, which the projection does not keep of a
--- declaration: a require of [`internal.build.syntax_analyzer`] would salt every store's
--- address with it ([`internal.build.test_key`]'s `store_writer`). [`internal.build.tree_checks`]
--- holds the tree to declarations that require only declarations and modules of the tree (`declarations`).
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

--- `source` less its comments and its long strings, each long string replaced by `""` (the grammar has no
--- long comment), so that what a
--- test spells inside a snippet it checks is no statement of its own. Quoted strings stay, since a
--- `require` names its module in one.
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

--- The standard-library modules (`cosmic.*`) that the test or example `source` names with a top-level
--- `local type _ = require("cosmic.x")` (a `<const>` after the name is allowed), in the order written:
--- the spelling [`cosmic.test`]'s `store` documents for a module a snippet the test type-checks requires.
--- Only those, and not every `require`: a test requires [`cosmic.test`] and the modules it runs by value,
--- which a comment in would run it again for nothing. A statement inside a comment or a long string, such
--- as a snippet the test checks, is none. A `require` after other code on its line is missed, and the test
--- fails naming the module whose stub is withheld.
local function type_requires(source: string): {string}
  local out: mut {string} = {}
  for name in ("\n" .. without_long_text(source)):gmatch("\nlocal type [%w_]+[%s<%w>]-=%s*require%s*%(?%s*[\"']([%w_%.]+)[\"']") do
    if LibraryNames.has(name) then out[#out + 1] = name end
  end
  return out
end

--- One call of [`grouped`], as `read` lists them: the column `owner` names
--- the rows' group, the `columns` (a space-separated list) are digested,
--- `from` is the table (or table and condition) and `order` the ordering.
local record Group
  owner: string
  columns: string
  from: string
  order: string
end

--- The digest of the rows of `from`, the table of a projection `db`
--- holds, by each value of its column `of`: of each row's `columns`,
--- each quoted (`quote`) so no two rows spell one line, in `order`. A
--- text is quoted as a blob of its bytes, since quote() ends a text at
--- its first NUL, which a blob's hex does not.
local function grouped(db: Sqlite.Handle, of: string, columns: {string}, from: string,
                       order: string): {string:string}?, string
  local quoted: mut {string} = {}
  for i, column in ipairs(columns) do
    quoted[i] = "typeof(" .. column .. ") || ':' || quote(CASE WHEN typeof(" .. column ..
      ") = 'text' THEN CAST(" .. column .. " AS BLOB) ELSE " .. column .. " END)"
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

--- Where the basis of the projection at `whole` is kept: beside it.
local function memo_path(whole: string): string
  return whole .. ".basis"
end

--- The identity of the code that makes a basis: the digests of the modules that read a source or a chunk for it, and
--- of the Lua whose `string.dump` strips a chunk (`runtime_basis`). What one code found is taken by no other. Nil where the program holds no
--- bytecode of one.
local function memo_code(pure?: boolean): string?
  local parts: mut {string} = { if pure == true then "basis-memo-6-pure" else "basis-memo-6" end }
  for _, name in ipairs({ "internal.build.closure_store", "internal.build.lua_tail", "internal.cosmic.library_names" }) do
    local code, _ = Store.bytecode(name)
    if code == nil then return nil end
    parts[#parts + 1] = Hash.hex_sha256(code)
  end
  parts[#parts + 1] = Store.meta("runtime_basis") or ""
  return table.concat(parts, " ")
end

--- What says the projection at `whole` is the file a kept basis was made
--- of: the file's size, inode, modification and change times, and the
--- signature its writer recorded in it ([`internal.build.writer`]'s
--- `projected`). Nil where there is nothing to say it by, and nil too for a
--- file with no signature while it is younger than two seconds: a write
--- inside the tick of the clock that stamped it would leave the rest as
--- they were. The writer moves each projection into place whole, so one of
--- other rows has another signature, and the basis read by the run that
--- wrote it is kept for the next. `now_ns` is
--- the time its age is held against, the clock's where nil.
local function memo_token(whole: string, now_ns?: integer): string?
  local st, _ = sys.stat(whole)
  if st == nil then return nil end
  local written = st.mtime * 1000000000 + st.mtime_ns
  local changed = st.ctime * 1000000000 + st.ctime_ns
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

--- What says which rows the projection at `whole` holds ([`memo_token`]) and which code reads them ([`memo_code`]), or
--- nil where nothing does.
function closure_store.identity(whole: string): string?
  local code, token = memo_code(), memo_token(whole)
  if code == nil or token == nil then return nil end
  return code .. " " .. token
end

--- A basis kept beside a projection, and the [`memo_token`] of the projection it was made of.
local record Kept
  basis: closure_store.Basis
  token: string
end

--- Where a read of a kept basis is, and what it made.
local record Reading
  mut at: integer
  mut kept: Kept?
end

--- The basis kept beside `whole` that the code `code` ([`memo_code`]) made, of this projection or an earlier. Nil where
--- none is, or it is of another code, or its body is not the one written.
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
  -- The reading raises on a truncated file; `pcall`'s own results are all
  -- that is taken of it, and what is kept leaves by `reading`.
  local _, _ = pcall(function()
    if next_string() ~= code then return end
    local token, digest = next_string(), next_string()
    if Hash.hex_sha256(data:sub(reading.at)) ~= digest then return end
    local out: closure_store.Basis = {
      modules = {}, shared = next_string(), image = next_string(), kinds = {}, pairable = {}, decls = {}, decl_requires = {},
      pure = {}, stripped = {}, bytecode = {}, pure_decls = {}, texts = {}, text_edges = {}, type_requires = {}, sources = {}, edges = {},
    }
    for _ = 1, next_count() do
      local path = next_string()
      out.modules[path] = next_string()
      out.kinds[path] = next_string()
      out.pure[path] = next_string()
      out.stripped[path] = next_string()
      out.bytecode[path] = next_string()
      out.texts[path] = next_string()
    end
    for _ = 1, next_count() do
      local path = next_string()
      local required: mut {string} = {}
      for i = 1, next_count() do
        required[i] = next_string()
      end
      out.text_edges[path] = required
    end
    for _ = 1, next_count() do
      local path = next_string()
      local required: mut {string} = {}
      for i = 1, next_count() do
        required[i] = next_string()
      end
      out.type_requires[path] = required
    end
    for _ = 1, next_count() do
      local name = next_string()
      out.pairable[#out.pairable + 1] = name
    end
    for _ = 1, next_count() do
      local path = next_string()
      out.decls[path] = next_string()
      local required: mut {string} = {}
      for i = 1, next_count() do
        required[i] = next_string()
      end
      out.decl_requires[path] = required
      out.pure_decls[path] = next_string()
    end
    for _ = 1, next_count() do
      local path = next_string()
      out.sources[path] = next_string()
    end
    for _ = 1, next_count() do
      local path = next_string()
      local required: mut {string} = {}
      for i = 1, next_count() do
        required[i] = next_string()
      end
      out.edges[path] = required
    end
    if reading.at ~= #data + 1 then return end
    reading.kept = { basis = out, token = token }
  end)
  return reading.kept
end

--- Keeps `basis`, which the code `code` made, beside `whole` under `token`, written aside and moved into
--- place so that what is there is whole. A failure costs the next run
--- the work it would have saved, and nothing else.
local function remember(whole: string, code: string, token: string, basis: closure_store.Basis)
  local parts: mut {string} = {}
  local function put_string(value: string) table.insert(parts, string.pack("<s4", value)) end
  local function put_count(value: integer) table.insert(parts, string.pack("<I4", value)) end
  put_string(basis.shared)
  put_string(basis.image)
  -- In the order `pairs` has them: a reader takes them by name.
  local modules = 0
  for _ in pairs(basis.modules) do
    modules = modules + 1
  end
  put_count(modules)
  for path, line in pairs(basis.modules) do
    put_string(path)
    put_string(line)
    put_string(basis.kinds[path] or "")
    put_string(basis.pure[path] or "")
    put_string(basis.stripped[path] or "")
    put_string(basis.bytecode[path] or "")
    put_string(basis.texts[path] or "")
  end
  local edged = 0
  for _ in pairs(basis.text_edges) do
    edged = edged + 1
  end
  put_count(edged)
  for path, required in pairs(basis.text_edges) do
    put_string(path)
    put_count(#required)
    for _, name in ipairs(required) do
      put_string(name)
    end
  end
  local typed = 0
  for _ in pairs(basis.type_requires) do
    typed = typed + 1
  end
  put_count(typed)
  for path, required in pairs(basis.type_requires) do
    put_string(path)
    put_count(#required)
    for _, name in ipairs(required) do
      put_string(name)
    end
  end
  put_count(#basis.pairable)
  for _, path in ipairs(basis.pairable) do
    put_string(path)
  end
  local declared = 0
  for _ in pairs(basis.decls) do
    declared = declared + 1
  end
  put_count(declared)
  for path, line in pairs(basis.decls) do
    put_string(path)
    put_string(line)
    local required = basis.decl_requires[path] or {}
    put_count(#required)
    for _, name in ipairs(required) do
      put_string(name)
    end
    put_string(basis.pure_decls[path] or "")
  end
  local sourced = 0
  for _ in pairs(basis.sources) do
    sourced = sourced + 1
  end
  put_count(sourced)
  for path, digest in pairs(basis.sources) do
    put_string(path)
    put_string(digest)
  end
  local listed = 0
  for _ in pairs(basis.edges) do
    listed = listed + 1
  end
  put_count(listed)
  for path, required in pairs(basis.edges) do
    put_string(path)
    put_count(#required)
    for _, name in ipairs(required) do
      put_string(name)
    end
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

--- The basis of the closure stores of the projection at `whole`, read from
--- every row of it. `earlier` is the basis this code made of another projection, or nil: to strip a chunk and to scan a
--- test's source are most of the work, and a module whose chunk or own columns are as they were there takes what was
--- found then.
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
    -- The rows `closed` carries of each module, as it carries them: by
    -- its path, or, for its examples, by its file.
    local carried: mut {{string:string}} = {}
    local by_file: mut {boolean} = {}
    -- The links', the names' and the edges' digests, which a
    -- declaration's line takes too.
    local linked: {string:string} = {}
    local bound: {string:string} = {}
    local edges: {string:string} = {}
    local groups: {Group} = {
      { owner = "path", columns = "requires", from = "imports", order = "requires" },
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
      if group.from == "links" then linked = digests end
      if group.from == "bound" then bound = digests end
      if group.from == "decl_imports" then edges = digests end
      by_file[#by_file + 1] = group.owner == "file"
    end
    local shared, shared_trouble = db:rows(
      "SELECT coalesce((SELECT group_concat(key || ' ' || lower(hex(value)), char(10) " ..
        "ORDER BY key) FROM meta WHERE key IN " .. closure_meta .. "), '')")
    if shared == nil then return nil, tostring(shared_trouble) end
    local shared_row = assert(shared[1], "the shared meta query answers one row")
    local image, image_trouble = db:rows(
      "SELECT coalesce((SELECT lower(hex(value)) FROM meta WHERE key = '" .. gated_meta .. "'), '')")
    if image == nil then return nil, tostring(image_trouble) end
    local image_row = assert(image[1], "the gated meta query answers one row")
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
    -- Each module's own columns, its source's digest among them, which begin its line.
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
    -- Only for a run that holds the pure store: stripping every chunk is for it alone, and a chunk it refuses
    -- would otherwise stop a run that never reads the result.
    local pure_rows: {Sqlite.Row} = {}
    if pure == true then
      local found, pure_trouble = db:rows(
        "SELECT path, kind, file, lower(hex(sha256(tests))), chunk(bytecode) FROM modules ORDER BY path")
      if found == nil then return nil, tostring(pure_trouble) end
      pure_rows = found
      -- What the checker reads of a standard-library module is its stub ([`internal.build.standard_text`]); the
      -- stub keeps no comment but keeps every token at its source line and column ([`internal.build.syntax_stub`]),
      -- so these digests move with a module's declared types and with a line added or removed above them.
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
    -- The modules a walk of the code that reads module text ([`internal.build.code_walk`]) can keep the source of
    -- ([`source_kept`]), pure store or full. The pure address holds each source's digest; the full one holds the
    -- module's line, which holds its source, so it takes none.
    local digest = if pure == true then "lower(hex(sha256(inflate(source))))" else "''" end
    local hashed, hashed_trouble = db:rows(
      "SELECT path, " .. digest .. " FROM modules WHERE kind NOT IN ('test', 'example') " ..
        "AND length(source) > 0 ORDER BY path")
    if hashed == nil then return nil, tostring(hashed_trouble) end
    for _, row in ipairs(hashed) do
      basis.sources[row:text(1)] = row:text(2)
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
        (edges[row:text(1)] or "")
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

--- The basis of the closure stores of the projection at `whole`: read
--- from the file beside it where an earlier run kept one of this very
--- file ([`memo_token`]), which saves hashing every row of the
--- projection. Where the projection has moved since, the kept one still saves most of the work ([`read_basis`]).
---
--- `pure` makes it also what [`closure_store.address`] and [`closure_store.write`] take for
--- the pure store (`pure`, `stripped`, `bytecode`, `pure_decls`); without it those are empty.
---
--- `now_ns` is the time the file's age is held against, the clock's where
--- nil: a test of what is kept of a file old enough names a later one,
--- where it would otherwise wait the two seconds out.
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

--- Declarations a module reads by other means than `require`, which a closure store carries beside it: the new
--- checker's declarations of the globals and of the standard library, which [`internal.build.checker_declarations`]'s `carried`
--- reads by name ([`Store.source`]) for any compile of a project, such as a test's.
local declared_beside: {string:{string}} = {
  ["internal.build.checker_declarations"] = { "lang.prelude", "lang.stdlib" },
}

--- The modules of `basis` a closure store for `names` -- an import
--- closure's module names ([`test_inputs.modules`]) -- holds, sorted: each
--- that the projection holds. A name only a declaration provides is none:
--- `declared` returns those.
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

--- The declarations of `basis` a closure store for `names` holds,
--- sorted: each that `names` holds -- an import closure holds each
--- declaration a module of it requires by value, and each a test module
--- of it requires by `require` or by `local type ... = require`; a
--- non-test module's type-only edges are not followed
--- ([`test_inputs.modules`]) -- and each that one of
--- them requires, directly or not, so a declaration the checker reads
--- to type another's is carried beside it and its edit moves the
--- address too. The core's raw modules (`internal.cosmic.*`) and
--- [`cosmic.sys`] are so carried only by the closures whose wrappers
--- require them, and an edit to one moves only those stores.
---
--- What it carries beyond the closure's names over-approximates the
--- address: an edit to a declaration carried only this way moves an
--- address no test's verdict need turn on, since what a test reads of a
--- store is what its key holds of it, so this walk keeps a store whole
--- for the checker.
--- It follows declarations alone: a module of the tree one requires is
--- in `names` already, as a test closure that holds the declaration holds
--- it ([`internal.build.test_inputs`]'s `declared_modules`), and
--- [`internal.build.tree_checks`] (`declarations`) refuses a declaration
--- that requires a name the tree has neither of.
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

--- The modules of `basis` whose stub the pure store for `names` keeps because its test names them: each of
--- `roots` ([`type_requires`]) that the store holds and has a stub of, and each of those that a kept stub
--- requires, or a declaration it requires does (as internal/cosmic/hash.d.tl requires cosmic.failure), sorted. What the checker reads to type a snippet that requires them
--- ([`internal.build.standard_text`]), and no more: a module the test imports only otherwise keeps its
--- bytecode, stripped, and no text.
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

--- Whether the test or example whose closure is `names` imports a module that declares it reads `word`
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

--- The modules whose source a store of the closure `names` keeps, pure or full, sorted: those of each walk
--- ([`internal.build.code_walk`]) that a module of `names` declares it reads, the walk taken over the whole projection's
--- imports as the identity takes it of the binary's, so a module a walk reaches by a type alone is kept though the
--- closure leaves it out. A module the walk reaches that the projection holds no source of is left out, as an absent
--- module is of the identity.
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

--- The modules of `basis` the example module `name` could be paired
--- with by its name ([`internal.build.writer`]'s `insert_examples`): each that it
--- is less `_example`, or that it starts with, followed by `_`. Which
--- of them is longest names the module its examples are about.
local function candidates(basis: closure_store.Basis, name: string): {string}
  local stem = name:sub(1, #name - #"_example")
  local out: mut {string} = {}
  for _, path in ipairs(basis.pairable) do
    if path == stem or stem:sub(1, #path + 1) == path .. "_" then out[#out + 1] = path end
  end
  return out
end

--- Each line of a basis by its digest, kept for the life of the process: a
--- test and the examples share most of their modules with the others, and
--- an address digested the whole of each line it names, so the address
--- of every test module in the tree hashed each shared module again:
--- 0.12 s of a run's 0.27. A line's digest stands for it in an address, as
--- `basis.shared` stands for the meta rows: the address moves with any
--- byte of any line, and the memo is by the whole line.
local line_digests: mut {string:string} = {}

--- The hex SHA-256 of `line`, made once.
local function digest_of_line(line: string): string
  local digest = line_digests[line]
  if digest == nil then
    digest = Hash.hex_sha256(line)
    line_digests[line] = digest
  end
  return digest
end

--- The address of the closure store for `names` over `basis`: the
--- digest of everything its bytes follow from -- its modules' lines,
--- the modules each example module among them could be paired with
--- (`candidates`), its declarations' lines (`declared`), the basis's
--- shared digest, the digest of the `gated_meta` row where `names` holds a
--- module that reads it, and `salt`, which names the code that writes it
--- ([`internal.build.test_key`] passes a digest of this module's and internal.build.schema's
--- sources and bytecode, and nothing of the projection's writer, whose
--- edits leave a store's bytes alone). An edit to a module or a
--- declaration outside the closure moves none of these, and neither
--- does adding or removing one, except a module an example of the
--- closure could be paired with. So neither the address nor the store
--- moves. The store holds no trace of its address (`write`), so two
--- addresses of the same rows -- an edit to the writer's comments, say
--- -- name stores of the same bytes, which a key holds alike.
---
--- With `own`, the address of the pure store ([`closure_store.write`]): the
--- digest of what that holds, which is each module's line of `basis.pure`
--- with its bytecode stripped of debug information -- `own`'s, the test's
--- module, with it -- and each declaration's, and the kept stubs. It moves
--- with a module's bytecode and what its rows say. A comment, blank line
--- or moved line moves it only in a module whose stub it keeps, as a
--- stub keeps each token at its line.
---
--- With `bare` and no `own`, the address of the full store without its text ([`closure_store.write`]): the full
--- address with a line that says so.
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

--- Fills a closure store's fresh schema from the projection attached
--- as `whole`, for the modules `temp.wanted` names: their rows, the
--- edges among them, the names they bind, their docs, uses and links
--- (those they make), catalog, stubs, and the examples of the example
--- files among them; the declarations `temp.declared` names
--- (`declared`), the names they bind, their docs and links; and of both,
--- every edge the checker follows (`decl_imports`), which
--- [`internal.build.plans`] reads of a standard-library module on a sealed
--- database ([`internal.build.test_key`]'s `closure_fill`); and the `meta` rows `closure_meta` keeps, and with `image`
--- the `gated_meta` row. The zones, CA
--- roots, components and notices are left out: the core, [`cosmic.time`]
--- and [`internal.build.bom`] read those from the tool's own database alone.
--- Each table's rows go in by what the address digests of them
--- ([`closure_store.basis`]): the docs, catalog and examples by module
--- (and file) first, then in the projection's order within one, which
--- the address digests; the projection's order across modules, which
--- the projection's writer decides and no digest holds, sets no id.
local function closed(uses_from: string, image: boolean, bare: boolean): {string}
  local statements: {string} = {
    meta_statement(image),
    -- Every column but the key, which holds the compiler's identity: no
    -- worker reads a store's keys, and its address holds what the
    -- compiler made instead ([`Basis`]).
    "INSERT INTO main.modules (path, file, kind, source_hash, key, bytecode, tests, source) " ..
      "SELECT path, file, kind, source_hash, X'', bytecode, tests, source FROM whole.modules " ..
      "WHERE path IN temp.wanted ORDER BY path",
    -- The modules whose source it keeps ([`source_kept`]) beside the closure's, as the pure store keeps them: with
    -- no bytecode, so that requiring one is refused as kept for its source alone and runs nothing, and a
    -- worker works out the identity of a walk ([`internal.build.code_identity`]) over the modules the program's does.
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
    -- Which of them a public source covers ([`internal.cosmic.symbols`]'s `public_only`): a worker that reads its
    -- store's docs as a project reads the binary's finds them.
    "INSERT INTO main.public_modules SELECT path FROM whole.public_modules " ..
      "WHERE path IN temp.wanted OR path IN temp.declared ORDER BY path",
    -- The stubs (internal.build.syntax_stub) of its standard-library modules, which a
    -- checker run in the worker (teal.standard_text) reads as a
    -- project's does.
    "INSERT INTO main.stubs SELECT * FROM whole.stubs WHERE path IN temp.wanted ORDER BY path",
    -- Where its modules declare their types and members (`cosmic lsp` reads
    -- them of a sealed database too).
    "INSERT INTO main.places SELECT * FROM whole.places WHERE module IN temp.wanted " ..
      "ORDER BY module, ordinal",
    "INSERT INTO main.docs (module, symbol, source_symbol, exported, kind, signature, " ..
      "text, file, line) SELECT module, symbol, source_symbol, exported, kind, signature, " ..
      "text, file, line FROM whole.docs WHERE module IN temp.wanted " ..
      "OR module IN temp.declared ORDER BY module, id",
    -- `uses_from` names the table the rows come from: the projection's
    -- own, keyed by the referenced symbol first, or [`closure_store.extract`]'s,
    -- which a closure finds by source module without scanning the rest.
    "INSERT INTO main.uses SELECT * FROM " .. uses_from .. " WHERE from_module IN temp.wanted " ..
      "ORDER BY module, symbol, from_module, line",
    -- The links its modules and declarations make: one from
    -- a Markdown, C or Zig file (from_module "") is no module's, so no
    -- closure's.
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
  if not bare then return statements end
  -- Without the text-derived rows: the tables [`withheld_tables`] then drops are left empty here.
  local out: mut {string} = {}
  for _, statement in ipairs(statements) do
    local into = statement:match("^INSERT INTO main%.(%a+)[ (]")
    if not (into == "places" or into == "docs" or into == "uses" or into == "links" or into == "examples" or
        into == "catalog") then
      out[#out + 1] = statement
    end
  end
  return out
end

--- What [`closed`] copies, less everything text-derived: a module's source
--- and source hash are left empty, and no doc, use, link, example, catalog
--- row, place or stub goes in, but for the stub of the modules in `temp.kept` ([`text_kept`]). The bytecode of the modules goes in as the
--- projection has it; [`closure_store.write`] strips the debug information
--- of all but the test's own and numbers it by instruction.
local function closed_pure(image: boolean): {string}
  return {
    meta_statement(image),
    "INSERT INTO main.modules (path, file, kind, source_hash, key, bytecode, tests, source) " ..
      "SELECT path, file, kind, X'', X'', bytecode, tests, X'' FROM whole.modules " ..
      "WHERE path IN temp.wanted ORDER BY path",
    -- What the checker reads of a standard-library module ([`internal.build.standard_text`]).
    "INSERT INTO main.stubs SELECT * FROM whole.stubs WHERE path IN temp.kept ORDER BY path",
    -- The modules whose source it keeps ([`source_kept`]) beside the closure's, with no bytecode where the closure
    -- leaves them out, so that requiring one is refused as kept for its source alone and runs nothing.
    "INSERT INTO main.modules (path, file, kind, source_hash, key, bytecode, tests, source) " ..
      "SELECT path, file, kind, source_hash, X'', X'', tests, source FROM whole.modules " ..
      "WHERE path IN temp.sourced AND path NOT IN temp.wanted ORDER BY path",
    "UPDATE main.modules SET source_hash = (SELECT w.source_hash FROM whole.modules w WHERE w.path = main.modules.path), " ..
      "source = (SELECT w.source FROM whole.modules w WHERE w.path = main.modules.path) " ..
      "WHERE path IN temp.sourced AND path IN temp.wanted",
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
  }
end

--- The tables of text-derived rows a pure store withholds.
closure_store.withheld_names = {
  "docs_words", "docs_fts", "catalog_fts", "examples_fts", "docs", "catalog", "examples", "links", "uses", "places",
}

--- The statement that puts, in the place of the table `name` a store withholds, a view of a table that does not exist.
--- Its name is what SQLite prints after "no such table: main.", so a query of `name` still fails, and the failure says what
--- the test is to declare.
function closure_store.withheld_view(name: string): string
  return "CREATE VIEW main." .. name .. " AS SELECT 1 FROM \"" .. name .. ", which this test's store withholds: " ..
    "the test declares `Test.policy { store_text = true }`, or the module that reads it requires " ..
    "internal.build.reads.all\""
end

--- The statements that leave the tables of text-derived rows out of a pure store ([`closure_store.write`]), the
--- virtual tables first. Each moves with a comment, a blank line or a moved line of the module it describes: `docs`,
--- `examples`, `links` and `uses` hold its comments, examples and lines, `docs_words` the words of the comments, `places` the line and column of each name,
--- and `catalog` the lines of the error sites its modules document (its `code` rows, the checker's static data, are
--- of no test that reads module text). `stubs` stays: it holds the rows of the modules a test names
--- ([`text_kept`]) and the sources withheld otherwise fail ([`Store.withheld`]). The `pure_store` row says so to a
--- reader that would otherwise take a missing table for a missing hint ([`internal.cosmic.symbols`]).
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

--- Writes at `path` a database holding the projection's `uses` rows
--- keyed by the module that makes them, for [`closure_store.write`] to
--- find a closure's by that module: the projection's own table is keyed by
--- the symbol referred to, so each closure's selection scans every row.
--- It is an auxiliary of one run's extraction and not a store, so the
--- index costs no store or shipped database any bytes. A function of the
--- projection's rows alone; replaces a file already at `path`.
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

--- The chunk [`lua_tail.numbered`] made of each module's bytecode, by the module's path and the digest of that
--- bytecode: the same in every pure store that holds the module, and some three times the work of writing the rest
--- of a store where each store numbered its modules again.
local numbered_chunks: mut {string:string} = {}

--- Writes at `out` the closure store for `names` (see
--- [`closure_store.address`]) of the projection at `whole`, whose basis
--- is `basis`: what a sandboxed worker of a test whose module's import
--- closure `names` holds is given at o/cosmic.db in the projection's
--- place ([`internal.build.test_sandbox`]), so an edit outside the closure leaves
--- it as it was. Like the projection, a function of its rows alone: a
--- fresh schema, filled in one order, vacuumed, naming neither its
--- address nor the code that wrote it, so a key holds it by its bytes
--- (internal/build/closure_store_test.tl holds two writes of the same rows to
--- the same bytes); and synced before it is moved into place, since a
--- store is written once and read as it is from then on.
---
--- With `own`, the name of the test module the store is for, it is the
--- pure store instead: nothing in it moves with a comment, a blank line
--- or a moved line but the stubs it keeps, which keep each token at its
--- line. The modules' source and source hash are empty, the
--- stubs, places, docs, uses, links, examples and catalog tables hold no
--- rows, but for the stubs of the standard-library modules the test module names with
--- a top-level `local type _ = require(...)` ([`type_requires`]) and those their stubs require
--- ([`text_kept`]), which the address digests, and every module's bytecode but `own`'s is stripped of its debug
--- information, so a test that reads such a row finds none and fails, and
--- the store's bytes follow from [`closure_store.address`]'s pure address.
--- The stripped bytecode is numbered by instruction ([`lua_tail.numbered`]), a function of the stripped
--- bytecode the address digests, so the coverage hook still sees each instruction an imported module runs, which
--- the runner places at the line of the run's own text ([`internal.build.test_hits`]'s `take`).
---
--- With `bare` and no `own`, it is the full store without its text: the modules, their source, bytecode and stubs as
--- the full store has them, and the tables of text-derived rows left out as the pure store leaves them
--- ([`withheld_tables`]), for a test that starts the program and reads no documentation.
function closure_store.write(whole: string, out: string, names: {string},
                             basis: closure_store.Basis, extraction?: string,
                             own?: string, bare?: boolean): boolean, string
  local image = carries_image(names)
  local withheld = own ~= nil or bare == true
  local function fill(db: schema.Build): boolean, string
    local statements: mut {string} = {}
    statements[#statements + 1] = "CREATE TEMP TABLE wanted (path TEXT PRIMARY KEY)"
    statements[#statements + 1] = "CREATE TEMP TABLE declared (path TEXT PRIMARY KEY)"
    statements[#statements + 1] = "CREATE TEMP TABLE kept (path TEXT PRIMARY KEY)"
    statements[#statements + 1] = "CREATE TEMP TABLE sourced (path TEXT PRIMARY KEY)"
    for _, statement in ipairs(statements) do
      local ok, failure = db:exec(statement)
      if not ok then return false, tostring(failure) end
    end
    for _, name in ipairs(stored(basis, names)) do
      local ok, failure = db:run("INSERT INTO temp.wanted (path) VALUES (?1)",
        { text(name) })
      if not ok then return false, tostring(failure) end
    end
    for _, name in ipairs(declared(basis, names)) do
      local ok, failure = db:run("INSERT INTO temp.declared (path) VALUES (?1)",
        { text(name) })
      if not ok then return false, tostring(failure) end
    end
    if own ~= nil then
      for _, name in ipairs(text_kept(basis, names, basis.type_requires[own] or {})) do
        local ok, failure = db:run("INSERT INTO temp.kept (path) VALUES (?1)", { text(name) })
        if not ok then return false, tostring(failure) end
      end
    end
    for _, name in ipairs(source_kept(basis, names)) do
      local ok, failure = db:run("INSERT INTO temp.sourced (path) VALUES (?1)", { text(name) })
      if not ok then return false, tostring(failure) end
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
      for _, statement in ipairs(if own ~= nil then closed_pure(image) else closed(uses_from, image, bare == true) end) do
        local ok, failure = db:exec(statement)
        if not ok then return nil, Failure.new(tostring(failure)) end
      end
      for _, statement in ipairs(schema.rebuild("main.")) do
        local ok, failure = db:exec(statement)
        if not ok then return nil, Failure.new(tostring(failure)) end
      end
      if withheld then
        -- The tables of text-derived rows are left out, not left empty: a query of one fails ("no such table")
        -- rather than finds nothing, so a test that reads text it was not given cannot pass on an empty result.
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
    -- Written aside under `out`'s one fixed `.building` name, which no
    -- other run writes or sweeps meanwhile: only `cosmic test` writes a
    -- checkout's stores, and one run of it at a time holds the
    -- checkout's rebuild lock (internal.build.rebuild_lock), so a `.building`
    -- that internal.build.test_key's `sweep_stores` finds is one cut short.
    local _, _ = Fs.remove(out .. ".building")
    local vacuumed, vacuum_trouble = db:run("VACUUM INTO ?1", { text(out .. ".building") })
    if not vacuumed then return false, tostring(vacuum_trouble) end
    local synced, sync_trouble = sync(out .. ".building")
    if not synced then return false, sync_trouble end
    local moved, move_why = Fs.rename(out .. ".building", out)
    if not moved then return false, tostring(move_why) end
    return true, ""
  end
  local opened, open_trouble = Sqlite.memory()
  if opened == nil then return false, tostring(open_trouble) end
  local db, hold_trouble = schema.hold(opened)
  if db == nil then
    local _, _ = opened:close()
    return false, tostring(hold_trouble)
  end
  local ok, trouble = fill(db)
  local _, _ = db:close()
  if not ok then return false, trouble end
  return true, ""
end

return closure_store
