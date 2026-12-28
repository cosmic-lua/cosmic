--- Builds a project into portable executables. Each executable is one file: the retained multi-core prefix followed
--- by a database, so it runs on its own with no `cosmic` beside it.
---
--- Each executable's database ([`embed.database`]) holds:
---
--- - the standard library modules the program requires, their error catalog, the bill of materials, and the name of
---   the main module
--- - the project modules its main requires (directly or through another module), the modules under its own
---   `cmd/<name>/` (excluding tests and examples), and the module it names as its pages ([`PagesNamed.of`]), with no
---   other program's modules
--- - the docs, uses, links, and examples of the carried modules that any module may require, that sit under its own
---   `cmd/<name>/`, or that it names as its pages ([`documented_modules`]), for the program's users to read
--- - the project's guides, with a program's own `cmd/<name>/doc/guides/<guide>.md` replacing the project's guide of
---   the same name
---
--- A binary is a directory under `cmd/`: `cmd/<name>/main.tl` compiles as `kind = "main"`. After building the tree as
--- `cosmic test` does, `cosmic build` writes `bin/<name>` in its build directory for each binary in the tree. A tree
--- with no `cmd/` builds and writes nothing. The project's own projection, `cosmic.db`, carries the project and
--- nothing of cosmic's. What the standard library needs at run time is read from the running binary's own database by
--- handle, so no format of the executable is parsed here.
---
--- cosmic's own tree is not embedded this way: `bin/zig build boot`
--- builds the tool, and `cosmic build` there prints its path
--- ([`embed.tree_tool`]).

local Findings = require("internal.build.findings")
local build_paths = require("internal.build.paths")
local Clock = require("cosmic.clock")
local Compress = require("cosmic.compress")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Sqlite = require("cosmic.sqlite")
local Failure = require("cosmic.failure")
local Store = require("cosmic.store")
local Flags = require("cosmic.flags")
local String = require("cosmic.string")
local clock = require("internal.build.clock")
local artifact = require("internal.build.artifact")
local commit_stamp = require("internal.build.commit_stamp")
local type raw_store = require("internal.cosmic.store")
local Ast = require("lang.ast")
local PagesNamed = require("internal.build.pages_named")
local SyntaxNode = require("lang.syntax_node")
local importer = require("internal.build.importer")
local rebuild_lock = require("internal.build.rebuild_lock")
local shared_compiles = require("internal.build.shared_compiles")
local narrow = require("internal.build.narrow")
local schema = require("internal.build.schema")
local tree = require("internal.build.tree")
local work = require("internal.build.work")
local writer = require("internal.build.writer")
local symbols = require("internal.cosmic.symbols")

local bind = require("internal.build.bind")
-- Declares what text this module reads ([`internal.build.code_walk`]'s `markers`): all.
local _ = require("internal.build.reads.all")
local LibraryNames = require("internal.cosmic.library_names")
local LibraryByName = require("internal.build.library_by_name")

local record embed
  --- What [`embed.tree`] reports about a build beyond the programs it wrote.
  record Report
    --- One line per program the build did not make, stating why, with the first line of each diagnostic that
    --- prevented it.
    unbuilt: mut {string}
    --- One line per executable removed because its program was not made, in the build directory or `-o`.
    removed: mut {string}
    --- Messages from modules the checker refused, or "" if the whole tree compiled.
    mut refusal: string
    --- True if the build stopped after compiling the programs because the tool carries only the host's core and
    --- portable programs were requested ([`embed.portable_prefix`]).
    mut host_only?: boolean
  end

  --- What a portable program build needs from the running tool, which a test supplies in its place.
  record Portable
    --- Returns the tool's prefix ([`artifact.portable_prefix`]): the retained prefix, or the prefix kept by a host
    --- program that pack wrote.
    prefix: function(): string?, string
    --- Boots every core and re-enters `argv` ([`reboot.every_core_into`]).
    every_core: function(argv: {string}): string?
  end

  --- What [`embed.tree`] and the `build` verb ask of the running tool.
  mut portable: Portable

  --- Returns a core, or nil and an error message if none is available.
  type CoreFor = function(): raw_store.Core?, string

  --- Returns `core` encoded as the zstd frame a release stores ([`artifact.zstd_level`]).
  zstd_frame: function(core: string): string?, string
  --- Returns the `length` bytes that `frame` decodes to.
  zstd_expand: function(frame: string, length: integer): string?, string
end

local text = bind.text

--- A row of the `meta` table a program's database carries.
local record MetaRow
  key: string
  value: string
end

--- Copies every row `sql` yields from one database into a table of
--- another, column for column, each value bound as the kind it was
--- read as ([`Sqlite.Row.value`]). `columns` names the destination
--- columns in `sql`'s order.
local function copy_rows(from: Sqlite.Handle, into: Sqlite.Handle,
                         table_name: string, columns: {string},
                         sql: string): boolean, string
  local slots: mut {string} = {}
  for index = 1, #columns do
    slots[index] = "?" .. tostring(index)
  end
  local insert, insert_trouble = into:prepare("INSERT OR IGNORE INTO " .. table_name .. " (" ..
      table.concat(columns, ", ") .. ") VALUES (" .. table.concat(slots, ", ") .. ")")
  if insert == nil then
    return false, table_name .. ": " .. tostring(insert_trouble)
  end
  local rows, trouble = from:query(sql)
  if rows == nil then
    insert:close()
    return false, table_name .. ": " .. tostring(trouble)
  end
  for row in rows:each() do
    local values: mut {Sqlite.Param} = {}
    for index = 1, #columns do
      values[index] = row:value(index)
    end
    local ok, why = insert:run(values)
    if not ok then
      local _, _ = rows:close()
      insert:close()
      return false, table_name .. ": " .. tostring(why)
    end
  end
  insert:close()
  local failure = rows:failure()
  if failure ~= nil then
    return false, table_name .. ": " .. tostring(failure)
  end
  return true, ""
end

local module_columns = { "path", "file", "kind", "source_hash", "key",
  "bytecode", "tests", "source" }
--- Columns read for a program's modules, matching `module_columns` except the key, which only a build reads
--- ([`internal.build.writer`]). Copying the key would read this program in a way no part of a test's key covers
--- ([`internal.build.declared_key`]'s "keys of modules").
local module_values = "path, file, kind, source_hash, X'', bytecode, tests, source"
local module_column_list = table.concat(module_columns, ", ")
local catalog_columns = { "kind", "module", "symbol", "message", "text",
  "file", "line" }

function embed.zstd_frame(core: string): string?, string
  local frame, why = Compress.encode("zstd", core, { level = artifact.zstd_level() })
  if frame == nil then return nil, tostring(why) end
  return frame, ""
end

function embed.zstd_expand(frame: string, length: integer): string?, string
  local bytes, why = Compress.decode("zstd", frame, { max_bytes = length })
  if bytes == nil then return nil, tostring(why) end
  return bytes, ""
end

-- Cached prefix of the running tool. A host program written by `cosmic pack` returns its kept prefix by recompressing
-- its core, which is slow.
local found_prefix: string? = nil

embed.portable = {
  prefix = function(): string?, string
    local found = found_prefix
    if found ~= nil then return found, "" end
    local prefix, trouble = artifact.portable_prefix(embed.zstd_frame)
    if prefix == nil then return nil, trouble end
    found_prefix = prefix
    return prefix, ""
  end,
  -- Required on demand, because a build that boots nothing never needs it.
  every_core = function(argv: {string}): string?
    return require("internal.build.reboot").every_core_into(argv)
  end,
}

--- Returns the core for system `name` (`--arch`) carried by this tool, taken from the portable prefix
--- ([`artifact.core_of`]), to build a host program for that system. A tool without a portable prefix (a host program,
--- which carries only its own core) has no core to return. `name` is a system name from [`artifact.systems`], such as
--- linux-aarch64.
function embed.arch_core(name: string): raw_store.Core?, string
  local prefix, trouble = embed.portable.prefix()
  if prefix == nil then
    return nil, "--arch " .. name .. ": " .. trouble
  end
  local core, core_trouble = artifact.core_of(prefix, name, embed.zstd_expand)
  if core == nil then
    return nil, "--arch " .. name .. ": " .. core_trouble
  end
  return core, ""
end

--- Returns an error message if `name` (`--arch`) is not a system this tool carries. Returns nil if `name` matches a
--- carried system, or if the tool has no portable prefix to check (in which case [`embed.arch_core`] reports the
--- reason). Called before anything compiles so a misspelled system does not trigger a build.
function embed.unknown_arch(name: string): string?
  local prefix, _ = embed.portable.prefix()
  if prefix == nil then return nil end
  local known = artifact.systems(prefix)
  if #known == 0 then return nil end
  for _, each in ipairs(known) do
    if each == name then return nil end
  end
  return "--arch " .. name .. ": no such system; this tool carries " .. table.concat(known, ", ")
end

--- Returns the `<name>` of `cmd/<name>/main.tl` from its import path.
local function name_of(main: string): string?
  return main:match("^cmd%.([^%.]+)%.main$")
end

--- Returns the prefix used to build a portable program: the running tool's own prefix, which carries a core for every
--- target it runs on. A tool booted for only the host (`bin/zig build boot` without `-Dboot-cores=all`) carries a
--- placeholder for every other target ([`artifact.placeholder`]) and has no portable prefix to return. A program
--- built from it would run only on this host without warning, so this function refuses and names the boot command
--- that rebuilds it. The `build` verb runs that command itself if the tool can boot ([`reboot.every_core_into`]).
--- `--host` needs no other core. `prefix` is the value returned by [`artifact.portable_prefix`] (or nil), and
--- `trouble` is the error message when `prefix` is nil.
function embed.portable_prefix(prefix: string?, trouble: string): string?, string
  if prefix == nil then return nil, trouble end
  if artifact.host_only(prefix) then
    return nil, "this tool carries the host's core alone, so a portable program made " ..
      "of it would run nowhere else; run bin/zig build boot -Dboot-cores=all in " ..
      "cosmic's checkout to carry every core, or build with --host for this host"
  end
  return prefix, ""
end

--- The attached project's documentation that a program carries.
local record Readable
  --- Modules whose docs the program carries, recorded in the program's `public_modules` as those its `docs` covers.
  public: {string}
  --- Project guides under `doc/guides/` that the program carries, listed by compiled module (`doc.guides.<name>`),
  --- excluding any name taken by a guide of the program's own.
  guides: {string}
  --- The program's own guides, by the module each compiles as (`cmd.<name>.doc.guides.<guide>`), carried as
  --- `doc.guides.<guide>`.
  own_guides: {string}
  --- The prefix of the modules of `own_guides` (`cmd.<name>.doc.guides.`).
  own_guide_prefix: string
end

--- Returns the import path prefix under the program `main`'s own `cmd/<name>/` ("cmd.spam."), or nil if `main` is not
--- a `cmd.<name>.main`.
local function own_prefix(main: string): string?
  local name = main:match("^cmd%.([^%.]+)%.main$")
  if name == nil then return nil end
  return "cmd." .. name .. "."
end

--- Returns the modules and guides of the project attached to `out` whose documentation the program `main` carries,
--- from those `out` already holds:
---
--- - each module the project records as public;
--- - each module under the program's own `cmd/<name>/`, except `main` itself, tests, examples, and modules under an
---   `internal/` directory (only that program can require them, so its users read them as they read public modules);
--- - each module the program names as its pages ([`PagesNamed.of`]), wherever it sits, which the program names to be
---   read;
--- - each guide, a Markdown file directly under `doc/guides/` or the program's own `cmd/<name>/doc/guides/`, with the
---   program's own guide taking the place of a project guide of the same name.
local function documented_modules(out: Sqlite.Handle, main: string, own: string, paged: {string}): Readable?, string
  local rows, trouble = out:rows(
    "SELECT m.path, p.file, m.path IN (SELECT path FROM project.public_modules) FROM main.modules m " ..
      "JOIN project.modules p ON p.path = m.path WHERE m.path IN (SELECT path FROM project.public_modules) OR " ..
      "(substr(m.path, 1, length(?1)) = ?1 AND m.path <> ?2 AND p.kind = 'module') OR " ..
      "(m.path IN carray(?3) AND p.kind = 'module') ORDER BY m.path",
    { text(own), text(main), { texts = paged } })
  if rows == nil then
    return nil, tostring(trouble)
  end
  local public: mut {string} = {}
  for _, row in ipairs(rows) do
    local file = row:text(2)
    if row:integer(3) == 1 or ("/" .. file):find("/internal/", 1, true) == nil then
      public[#public + 1] = row:text(1)
    end
  end
  local found, guide_trouble = out:rows(
    "SELECT path, file FROM project.modules WHERE file GLOB 'doc/guides/*.md' OR file GLOB 'cmd/*/doc/guides/*.md' " ..
      "ORDER BY path")
  if found == nil then
    return nil, tostring(guide_trouble)
  end
  local prefix = own .. "doc.guides."
  local own_dir = "cmd/" .. own:sub(5, -2) .. "/doc/guides/"
  local own_guides: mut {string} = {}
  local named: mut {string: boolean} = {}
  for _, row in ipairs(found) do
    local file = row:text(2)
    if file:sub(1, #own_dir) == own_dir and file:sub(#own_dir + 1):match("^[^/]+%.md$") ~= nil and
        row:text(1):sub(1, #prefix) == prefix then
      own_guides[#own_guides + 1] = row:text(1)
      named[row:text(1):sub(#prefix + 1)] = true
    end
  end
  local guides: mut {string} = {}
  for _, row in ipairs(found) do
    if row:text(2):match("^doc/guides/[^/]+%.md$") ~= nil and named[row:text(1):sub(12)] == nil then
      guides[#guides + 1] = row:text(1)
    end
  end
  return { public = public, guides = guides, own_guides = own_guides, own_guide_prefix = prefix }, ""
end

--- Copies into `out` the documentation of the attached project that `readable` names, as the tool carries the
--- standard library's documentation ([`internal.build.writer`]'s `carry`):
---
--- - which modules are documented, every doc row of each, each guide's own row, and each example;
--- - each use and each link to a symbol whose two ends are documented. A call from a module the program keeps to
---   itself, or does not carry, is omitted;
--- - the rows of a type a documented module aliases from a module the project keeps to itself, and of what is
---   declared under that type ([`symbols.named_types`]). The alias's page in the program's `docs`
---   ([`Flags.dispatch`]) lists them, though no query finds them on their own ([`symbols.shown_docs`]);
--- - the names each module in those rows binds to the modules it requires, which say what an aliased type is.
local function copy_documentation(out: Sqlite.Handle, readable: Readable): boolean, string
  local public: Sqlite.Value = { texts = readable.public }
  local guides: Sqlite.Value = { texts = readable.guides }
  local ok, trouble = out:run(
    "INSERT INTO public_modules (path) SELECT value FROM carray(?1) ORDER BY value", { public })
  if not ok then
    return false, tostring(trouble)
  end
  ok, trouble = out:run(
    "INSERT INTO docs (module, symbol, source_symbol, exported, kind, signature, text, file, line) " ..
      "SELECT module, symbol, source_symbol, exported, kind, signature, text, file, line FROM project.docs d " ..
      "WHERE d.module IN carray(?1) OR (d.symbol = '' AND d.module IN carray(?2)) ORDER BY id",
    { public, guides })
  if not ok then
    return false, tostring(trouble)
  end
  ok, trouble = out:run(
    "INSERT INTO docs (module, symbol, source_symbol, exported, kind, signature, text, file, line) " ..
      "SELECT module, symbol, source_symbol, exported, kind, signature, text, file, line FROM project.docs d " ..
      "WHERE d.module NOT IN carray(?1) AND d.id IN (" .. symbols.named_types("project.", "p.module IN carray(?1)") .. ") " ..
      "ORDER BY id",
    { public })
  if not ok then
    return false, tostring(trouble)
  end
  -- The program's own guides, each stored under the name of the project guide it replaces.
  ok, trouble = out:run(
    "INSERT INTO docs (module, symbol, source_symbol, exported, kind, signature, text, file, line) " ..
      "SELECT 'doc.guides.' || substr(module, length(?2) + 1), symbol, source_symbol, exported, kind, signature, " ..
      "text, file, line FROM project.docs d WHERE d.symbol = '' AND d.module IN carray(?1) ORDER BY id",
    { { texts = readable.own_guides }, text(readable.own_guide_prefix) })
  if not ok then
    return false, tostring(trouble)
  end
  ok, trouble = out:run(
    "INSERT INTO uses SELECT * FROM project.uses u WHERE u.module IN carray(?1) AND " ..
      "u.from_module IN carray(?1) ORDER BY module, symbol, from_module, line", { public })
  if not ok then
    return false, tostring(trouble)
  end
  ok, trouble = out:run(
    "INSERT INTO links SELECT * FROM project.links l WHERE l.kind = 'symbol' AND l.module IN carray(?1) AND " ..
      "l.from_module IN carray(?1) ORDER BY module, symbol, path, anchor, from_file, line, column", { public })
  if not ok then
    return false, tostring(trouble)
  end
  ok, trouble = out:run(
    "INSERT INTO bound SELECT * FROM project.bound b WHERE b.path IN carray(?1) OR " ..
      "b.path IN (SELECT module FROM docs WHERE symbol <> '') ORDER BY path, name", { public })
  if not ok then
    return false, tostring(trouble)
  end
  local answered, answer_why = out:run(
    "INSERT INTO examples (module, name, text, file, line, source) " ..
      "SELECT module, name, text, file, line, source FROM project.examples e " ..
      "WHERE e.module IN carray(?1) ORDER BY id", { public })
  if not answered then return false, tostring(answer_why) end
  return answered, ""
end

--- Returns the names of the modules and declarations that [`copy_library`] copies from `binary` (the running
--- program's database), including modules of every kind, matching the edges it copies. Returns nil and an error
--- message if they cannot be listed.
local function library_names(binary: Sqlite.Handle): {string}?, string
  local listed, trouble = binary:rows("SELECT path FROM modules WHERE " .. LibraryNames.carried("path") ..
      " UNION ALL SELECT path FROM decls")
  if listed == nil then return nil, tostring(trouble) end
  local names: mut {string} = {}
  for _, row in ipairs(listed) do
    names[#names + 1] = row:text(1)
  end
  return names, ""
end

--- Copies into `out` the standard library from `binary` (the running program's database): its modules, what each
--- requires, and every declaration. Reads are recorded under `names` ([`library_names`]) so a test that builds a
--- program sees reads of those names rather than every module in `binary` (such as the build's own), keeping the name
--- lists distinct. Returns false and an error message if a table cannot be copied.
local function copy_library(binary: Sqlite.Handle, out: Sqlite.Handle, names: {string}): boolean, string
  local library = LibraryNames.carried("path")
  -- A binary written before `decl_imports` existed has no such table, and one written by a tool that lacked the rows
  -- has an empty table. The project's own rows fill in for any module it holds byte for byte.
  local has_edges, edges_trouble = binary:rows("SELECT 1 FROM sqlite_master WHERE name = 'decl_imports'")
  if has_edges == nil then return false, tostring(edges_trouble) end
  local copied, why = false, ""
  local _ = artifact.read_as(names, function(): boolean
    copied, why = copy_rows(binary, out, "modules", module_columns,
      "SELECT " .. module_values .. " FROM modules WHERE kind = 'module' AND " .. library .. " ORDER BY path")
    if copied then
      copied, why = copy_rows(binary, out, "imports", { "path", "requires" },
        "SELECT path, requires FROM imports WHERE " .. library .. " ORDER BY path, requires")
    end
    if copied and #has_edges > 0 then
      copied, why = copy_rows(binary, out, "decl_imports", { "path", "requires" },
        "SELECT path, requires FROM decl_imports WHERE " .. library .. " ORDER BY path, requires")
    end
    if copied then
      copied, why = copy_rows(binary, out, "decls", { "path", "source" }, "SELECT path, source FROM decls ORDER BY path")
    end
    return copied
  end)
  if not copied then return false, why end
  return true, ""
end

--- Returns the SQL statements that prune a program's database once it holds the project's modules and every `imports`
--- row. They keep only the standard library modules required directly or indirectly by the project, plus those
--- reached by name ([`internal.build.library_by_name`]), along with their `imports`, `decl_imports`, and `catalog`
--- rows. The parser refuses a computed name, so everything a program loads is among them ([`embed.database`]). A
--- program whose project requires [`cosmic.store`] may read any module by name and keeps all standard library modules
--- except those that check Teal ([`LibraryByName.CHECKING`]); a program that requires any of those keeps all of them.
--- All declarations stay; they are small and `imports` does not name them. `temp.copied` holds the names of the
--- standard library's modules.
local function keep_required_library(): {string}
  local asked: mut {string} = {}
  for index, name in ipairs(LibraryByName.ASKED) do
    asked[index] = "(" .. Sqlite.literal(name) .. ")"
  end
  local function listed(names: {string}): string
    local out: mut {string} = {}
    for index, name in ipairs(names) do
      out[index] = Sqlite.literal(name)
    end
    return table.concat(out, ", ")
  end
  -- A project's own module may be under `lang/` too, so the names are those that the program copied.
  local function of_library(column: string): string
    return "(" .. LibraryNames.carried(column) .. " AND " .. column .. " IN (SELECT path FROM temp.copied))"
  end
  local checking, with = listed(LibraryByName.CHECKING), listed(LibraryByName.CHECKING_WITH)
  local function asked_by_project(names: string): string
    return "EXISTS (SELECT 1 FROM main.imports WHERE requires IN (" .. names .. ") AND NOT " .. of_library("imports.path") .. ")"
  end
  return {
    "CREATE TEMP TABLE unrequired (path TEXT PRIMARY KEY) WITHOUT ROWID",
    "WITH RECURSIVE required(path) AS (VALUES " .. table.concat(asked, ", ") ..
      " UNION SELECT path FROM main.modules WHERE NOT " .. of_library("path") ..
      " OR (" .. LibraryNames.where("path") .. " AND path NOT IN (" .. checking .. ", " .. with .. ") AND " ..
      asked_by_project("'cosmic.store', " .. checking) .. ")" ..
      " UNION SELECT i.requires FROM main.imports i JOIN required r ON i.path = r.path" ..
      " UNION SELECT " .. Sqlite.literal(LibraryByName.RELAY) .. " FROM required WHERE path = 'cosmic.child') " ..
      "INSERT INTO temp.unrequired SELECT path FROM main.modules WHERE path NOT IN (SELECT path FROM required)",
    "DELETE FROM main.modules WHERE path IN (SELECT path FROM temp.unrequired)",
    "DELETE FROM main.imports WHERE path IN (SELECT path FROM temp.unrequired)",
    "DELETE FROM main.decl_imports WHERE path IN (SELECT path FROM temp.unrequired)",
    "DELETE FROM main.catalog WHERE module IN (SELECT path FROM temp.unrequired)",
    "DROP TABLE temp.unrequired",
  }
end

--- A table a program's database begins with, whole or by a fixed choice of rows, and how they are read.
local record CommonTable
  name: string
  columns: {string}
  select: string
end

--- The tables besides the library's own that a program's database begins with, regardless of what its project holds.
--- All stay whole except `catalog` ([`keep_required_library`]).
local common_tables: {CommonTable} = {
  -- The time zones [`cosmic.time`] falls back on when the host has none of its own.
  { name = "zoneinfo", columns = { "name", "data" }, select = "SELECT name, data FROM zoneinfo ORDER BY name" },
  -- The guidance a program's own errors can match: the standard library's extracted rows. A built program never runs
  -- the build, so a row about the build could only match by accident. A row's text is NULL when it has no text of its
  -- own; the library's docs are not carried, and [`Errors.guidance`] names the symbol for `cosmic docs` instead.
  { name = "catalog", columns = catalog_columns, select = "SELECT kind, module, symbol, message, text, file, " ..
      "line FROM catalog WHERE " .. LibraryNames.where("module") .. " ORDER BY id" },
  -- The bill of materials ([`internal.build.bom`]): the program runs on the same
  -- cores, so it carries the same components and the notices their
  -- licenses ask to travel with a copy.
  -- TODO: name the project itself in it, as `cosmic bom` names cosmic,
  -- once a project declares a name and version a build can read.
  { name = "components", columns = { "name", "kind", "version", "license", "url", "sha256", "sha3_256", "patches" },
    select = "SELECT name, kind, version, license, url, sha256, sha3_256, patches FROM components ORDER BY name" },
  { name = "notices", columns = { "component", "ordinal", "file", "text" },
    select = "SELECT component, ordinal, file, text FROM notices ORDER BY component, ordinal" },
  -- The CA roots ([`internal.build.roots`]): core/trust.c reads them out of the
  -- program's own database, so without them it trusts no server.
  { name = "ca_roots", columns = { "sha256", "label", "der", "distrust_after" },
    select = "SELECT sha256, label, der, distrust_after FROM ca_roots ORDER BY sha256" },
  -- And the certificates OneCRL revokes ([`internal.build.onecrl`]), which it
  -- refuses in a chain.
  { name = "ca_revoked", columns = { "kind", "name", "value" },
    select = "SELECT kind, name, value FROM ca_revoked ORDER BY rowid" },
}

--- Copies into `out` the rows from `binary` (the running program's database) that every program's database begins
--- with, regardless of what its project holds: the standard library (`names` from [`library_names`]) and
--- [`common_tables`]. Returns false and an error message if a table cannot be copied.
local function copy_common(binary: Sqlite.Handle, out: Sqlite.Handle, names: {string}): boolean, string
  local copied, copy_trouble = copy_library(binary, out, names)
  if not copied then
    return false, copy_trouble
  end
  for _, common in ipairs(common_tables) do
    copied, copy_trouble = copy_rows(binary, out, common.name, common.columns, common.select)
    if not copied then
      return false, copy_trouble
    end
  end
  return true, ""
end

--- Returns an identifier for the running program used to cache the rows copied by [`copy_common`]. It combines the
--- boot hash with the identity and timestamps of the executable file, so another tool, or one whose CA roots changed
--- via `cosmic pack --refresh`, does not reuse the cached rows. Returns nil if the rows cannot be cached: when no
--- executable file is retained, or when the database being read is not the one the binary carries (such as a test's
--- closure store), which alone records its boot hash.
local function program_identity(): string?
  local boot = Store.meta("boot_hash") or ""
  local file, _ = artifact.trusted_file(false)
  if boot == "" or file == nil then return nil end
  return table.concat({ boot, tostring(file.dev), tostring(file.ino), tostring(file.size), tostring(file.mtime),
    tostring(file.mtime_ns), tostring(file.ctime), tostring(file.ctime_ns) }, " ")
end

--- Creates and returns a database at `building` holding only the rows from `binary` that every program begins with
--- ([`copy_common`]). Those rows are cached at `keeping` as the resulting database file, preceded by a header line
--- containing the running program's identity ([`program_identity`]) and the file's digest. A build that finds a valid
--- cache starts from a copy; any other file at `keeping`, including one that was truncated or altered, is rewritten.
--- Returns nil and an error message if the database cannot be made.
local function begun(binary: Sqlite.Handle, building: string, keeping: string): schema.Build?, string
  local _, _ = Fs.remove(building)
  local _, _ = Fs.remove(building .. ".vacuumed")
  local names, names_trouble = library_names(binary)
  if names == nil then
    return nil, names_trouble
  end
  local identity = program_identity()
  local held: string? = nil
  if identity ~= nil then
    local bytes, _ = Fs.read(keeping)
    if bytes ~= nil and bytes:sub(1, #identity + 1) == identity .. " " then
      local digest, start = bytes:match("^(%x+)\n()", #identity + 2)
      local rows = if start ~= nil then bytes:sub(start) else "" end
      if Hash.hex_sha256(rows) == digest then held = rows end
    end
  end
  if held ~= nil then
    -- Record the reads this cached copy stands for: the library by name, and each other table whole.
    local told: mut {string} = {}
    for _, name in ipairs(names) do
      told[#told + 1] = name
    end
    for _, common in ipairs(common_tables) do
      told[#told + 1] = "table " .. common.name
    end
    local _ = artifact.read_as(told, function(): boolean return true end)
    local put, put_trouble = Fs.write(building, held)
    if not put then
      return nil, tostring(put_trouble)
    end
  end
  local opened, open_trouble = Sqlite.open(building, { writable = true })
  if opened == nil then
    return nil, tostring(open_trouble)
  end
  -- This database is written aside, read back whole, removed, and rebuilt from scratch if a build is cut short, so an
  -- on-disk journal and sync on commit would only cost time. Use MEMORY, not OFF, which a defensive handle refuses.
  for _, statement in ipairs({ "PRAGMA journal_mode = MEMORY", "PRAGMA synchronous = OFF" }) do
    local ok, failure = opened:exec(statement)
    if not ok then
      local _, _ = opened:close()
      return nil, tostring(failure)
    end
  end
  local out, hold_trouble = schema.hold(opened)
  if out == nil then
    local _, _ = opened:close()
    return nil, building .. ": " .. tostring(hold_trouble)
  end

  if held == nil then
    local copied, copy_trouble = out:transact(function(): (true) | (nil, Failure)
      local ok, why = copy_common(binary, out, names)
      if not ok then return nil, Failure.new(why) end
      return true
    end)
    if not copied then
      local _, _ = out:close()
      return nil, tostring(copy_trouble)
    end
    if identity ~= nil then
      -- Cache the file as committed, which is what a build that finds the cache begins from; both write the same
      -- program.
      local bytes, _ = Fs.read(building)
      if bytes ~= nil then
        local _, _ = Fs.write(keeping, identity .. " " .. Hash.hex_sha256(bytes) .. "\n" .. bytes)
      end
    end
  end
  return out, ""
end

--- Returns the strings assigned to `field` in a table across `sources` (rows of a module's path, file, and text)
--- using [`PagesNamed.of`]. Returns nil and a failure if a module reached while resolving a name cannot be read.
--- `out` has the project's database attached as `project`.
local function named_in(out: Sqlite.Handle, sources: Sqlite.Rows, field: string): {string:boolean}?, Failure?
  local named: mut {string: boolean} = {}
  for _, row in ipairs(sources) do
    local source = row:text(3)
    if source:find(field, 1, true) ~= nil then
      -- The first error encountered when reading a module reached while resolving a name.
      local unread: Failure? = nil
      local names = PagesNamed.of(source, row:text(2), function(module: string): PagesNamed.Source?
        local held, held_trouble = out:rows(
          "SELECT file, CAST(inflate(source) AS TEXT) FROM project.modules WHERE path = ?1 AND length(source) > 0",
          { text(module) })
        if held == nil then
          unread = unread or held_trouble
          return nil
        end
        local row_of = held[1]
        return if row_of ~= nil then { file = row_of:text(1), text = row_of:text(2) } else nil end
      end, field)
      if unread ~= nil then return nil, unread end
      for _, name in ipairs(names) do
        named[name] = true
      end
    end
  end
  return named, nil
end

--- Returns true if `file` (with text `source`) has the `main` of [`cosmic.cloudflare`]. A module that contains only
--- an app's definition may be part of a Worker's own program, which deploys nothing.
local function runs_deploy(source: string, file: string): boolean
  if source:find("cosmic.cloudflare", 1, true) == nil then return false end
  local chunk, _ = SyntaxNode.parse(source, file, "tl")
  if chunk == nil then return false end
  local function required(value: Ast.Exp): boolean
    if value.kind ~= "Call" or value.callee.kind ~= "Name" or value.callee.text ~= "require" then
      return false
    end
    local name = value.args[1]
    return name ~= nil and name.kind == "String" and name.value == "cosmic.cloudflare"
  end
  local locals: mut {string:boolean} = {}
  SyntaxNode.walk(chunk, function(node: Ast.Node)
    if node.kind == "Local" then
      for index, binding in ipairs(node.bindings) do
        local value = node.values[index]
        if value ~= nil and required(value) then locals[binding.name] = true end
      end
    end
  end)
  local found = false
  SyntaxNode.walk(chunk, function(node: Ast.Node)
    if node.kind == "Field" and node.name == "main" then
      local object = node.object
      found = found or required(object) or (object.kind == "Name" and locals[object.text] == true)
    end
  end)
  return found
end

--- Writes into `out` (which holds a program's modules) what [`Cloudflare.main`] uploads if the program carries it:
--- each Worker program named by a [`Cloudflare.Worker`], built for wasm on the core `wasm` gives, and the
--- accompanying scripts from `binary`. A program that deploys nothing ([`runs_deploy`]) receives none. Returns "" on
--- success, or an error message on failure.
local function carry_workers(out: Sqlite.Handle, binary: Sqlite.Handle, project: string, wasm: embed.CoreFor): string
  local sources, unread = out:rows(
    "SELECT m.path, p.file, CAST(inflate(p.source) AS TEXT) FROM main.modules m JOIN project.modules p " ..
      "ON p.path = m.path WHERE length(p.source) > 0 ORDER BY m.path")
  if sources == nil then return tostring(unread) end
  local deploys = false
  for _, row in ipairs(sources) do
    deploys = deploys or runs_deploy(row:text(3), row:text(2))
  end
  if not deploys then return "" end
  local named, unnamed = named_in(out, sources, "program")
  if named == nil then return tostring(unnamed) end
  local programs: mut {string} = {}
  for path in pairs(named) do
    local name = ("/" .. path):match("/cmd/([^/]+)/?$")
    if name ~= nil then programs[#programs + 1] = name end
  end
  if #programs == 0 then return "" end
  table.sort(programs)
  local core, coreless = wasm()
  if core == nil then return coreless end
  for _, name in ipairs(programs) do
    local main = "cmd." .. name .. ".main"
    local there, unasked = out:rows("SELECT 1 FROM project.modules WHERE path = ?1", { text(main) })
    if there == nil then return tostring(unasked) end
    if #there == 0 then
      return "cmd/" .. name .. ", which it puts at Cloudflare, has no main.tl that compiles"
    end
    -- Build with no roots and no stamp, matching a deploy run from source: both upload the same bytes to Cloudflare.
    local database, unmade = embed.database(project, main)
    if database == nil then return "cmd/" .. name .. ": " .. unmade end
    local module, unwritten = artifact.host_program(core, database)
    if module == nil then return "cmd/" .. name .. ": " .. unwritten end
    local frame, unpacked = Compress.encode("zstd", module)
    if frame == nil then return "cmd/" .. name .. ": " .. tostring(unpacked) end
    -- As [`cosmic.cloudflare.deploy`] reads them.
    local held, unheld = out:run("INSERT OR REPLACE INTO payload (program, path, data, sha256, type) " ..
        "VALUES ('worker', ?1, ?2, ?3, 'application/zstd')", { text(name), { blob = frame }, text(Hash.hex_sha256(frame)) })
    if not held then return tostring(unheld) end
  end
  local _, uncopied = copy_rows(binary, out, "payload", { "program", "path", "data", "sha256", "type" },
    "SELECT program, path, data, sha256, type FROM payload WHERE program = 'cosmic' AND path GLOB 'worker/*' ORDER BY path")
  return uncopied
end

--- Builds and returns the database bytes carried by an executable. It joins the project's projection at `project`
--- with what the running binary holds for run time:
---
--- - the `cosmic.*` modules the program requires (directly or indirectly), or all of them
---   ([`keep_required_library`]), every declaration, the error catalog of those modules, and the time zones;
--- - the project's documentation that its users read ([`documented_modules`]);
--- - the bill of materials it ships under;
--- - `main`, naming the module the executable runs.
---
--- The database is written beside the projection and then vacuumed, so the bytes are a function of the two databases
--- and nothing else. When `roots` is given ("minimal" or "mozilla", [`Http.default_roots`]), it is recorded as the
--- roots trusted by a request that names none; every root the binary carries is included either way. When `stamp` is
--- given, it is recorded as the `commit_stamp` row [`Store.stamp`] reads ([`internal.build.commit_stamp`]). When
--- `wasm` is given, the program carries the Workers it deploys ([`carry_workers`]).
function embed.database(project: string, main: string, roots?: string, stamp?: string, wasm?: embed.CoreFor): string?, string
  local databases = Store.databases()
  local binary = databases[#databases]
  if binary == nil then
    return nil, "the running artifact has no database"
  end
  local runtime_basis = Store.meta("runtime_basis")
  if runtime_basis == nil or runtime_basis == "" then
    return nil, "the running binary names no runtime basis"
  end
  local basis: string = runtime_basis
  -- A program carried by another is built while the outer program is being built.
  local building = project .. (if wasm ~= nil then ".embed" else ".embed.inner" end)
  -- The rows of this tool first, so a project's row never stands in for a `cosmic.*` module.
  local out, begin_trouble = begun(binary, building, project .. ".common")
  if out == nil then
    return nil, begin_trouble
  end

  local made, trouble = out:transact(function(): (true) | (nil, Failure)
    local attached, attach_trouble = out:run(
      "ATTACH DATABASE ?1 AS project", { text(project) })
    if not attached then
      return nil, attach_trouble
    end
    -- Carry only the project's modules that `main` requires (directly or through another module) and those under its
    -- own `cmd/<name>/`. Another program's main and what only it requires belong to that program, and a test or
    -- example that no carried module requires stays in the project. A test or example file that a carried module
    -- requires is carried, because the program cannot load without it; its kind is only its file name. An import edge
    -- and a catalog row go with the module they are about.
    --
    -- An edge exists for a `require` of a literal name, including `pcall(require, "<name>")` (lang.syntax_node's
    -- requires). The parser refuses a computed name, so every file a program loads is carried.
    --
    -- Every module under the program's own `cmd/<name>/` except tests and examples is a root beside `main`, whether
    -- `main` requires it or not. No other program may require it, and a module that [`Flags.Documented`]'s `pages`
    -- names by a string alone is often one. A module that a carried module names as the `pages` of a table
    -- ([`PagesNamed.of`]) is also a root, along with what it requires, until every named module is carried. The
    -- program reaches it by a string, and without it the commands it documents would have no page.
    local own = own_prefix(main)
    if own == nil then
      return nil, Failure.new(main .. " is not a cmd.<name>.main")
    end
    local carry = "WITH RECURSIVE carried(path) AS (SELECT value FROM carray(?1) UNION SELECT path FROM " ..
      "project.modules WHERE kind = 'module' AND substr(path, 1, length(?2)) = ?2 " ..
      "UNION SELECT i.requires FROM project.imports i " ..
      "JOIN carried c ON i.path = c.path) " ..
      "INSERT OR IGNORE INTO modules (" .. module_column_list .. ") " ..
      "SELECT " .. module_values .. " FROM project.modules " ..
      "WHERE path IN (SELECT path FROM carried) ORDER BY path"
    local pages_roots: mut {string} = { main }
    local read_list: mut {string} = {}
    local paged: mut {string} = {}
    local paged_set: mut {string: boolean} = {}
    while #pages_roots > 0 do
      local carried, carried_trouble = out:run(carry, { { texts = pages_roots }, text(own) })
      if not carried then
        return nil, carried_trouble
      end
      local sources, sources_trouble = out:rows(
        "SELECT m.path, p.file, CAST(inflate(p.source) AS TEXT) FROM main.modules m JOIN project.modules p " ..
          "ON p.path = m.path WHERE length(p.source) > 0 AND m.path NOT IN carray(?1) ORDER BY m.path",
        { { texts = read_list } })
      if sources == nil then
        return nil, sources_trouble
      end
      for _, row in ipairs(sources) do
        local path = row:text(1)
        read_list[#read_list + 1] = path
      end
      local named, unnamed = named_in(out, sources, "pages")
      if named == nil then
        return nil, unnamed or Failure.new("a module that names pages cannot be read")
      end
      pages_roots = {}
      for name in pairs(named) do
        -- Only project modules that a program carries for itself: no tests, no examples, no modules under
        -- `internal/`, and no modules from another program's `cmd/<name>/`. [`cosmic.doc`]'s `scope_to_program`
        -- applies the same rule to a run from source.
        local held, held_trouble = out:rows(
          "SELECT 1 FROM project.modules WHERE path = ?1 AND kind = 'module' AND " ..
            "instr('/' || file, '/internal/') = 0 AND (path NOT GLOB 'cmd.*' OR substr(path, 1, length(?2)) = ?2)",
          { text(name), text(own) })
        if held == nil then
          return nil, held_trouble
        end
        if #held > 0 then
          if paged_set[name] == nil then
            paged_set[name] = true
            paged[#paged + 1] = name
          end
          local carried_already, already_trouble = out:rows("SELECT 1 FROM main.modules WHERE path = ?1",
            { text(name) })
          if carried_already == nil then
            return nil, already_trouble
          end
          if #carried_already == 0 then pages_roots[#pages_roots + 1] = name end
        end
      end
      table.sort(pages_roots)
    end
    local readable, readable_trouble = documented_modules(out, main, own, paged)
    if readable == nil then
      return nil, Failure.new(readable_trouble)
    end
    local documented, documented_trouble = copy_documentation(out, readable)
    if not documented then
      return nil, Failure.new(documented_trouble)
    end
    local project_rows: mut {string} = {
      "INSERT OR IGNORE INTO imports SELECT * FROM project.imports " ..
        "WHERE path IN (SELECT path FROM main.modules) " ..
        "ORDER BY path, requires",
      "INSERT OR IGNORE INTO decl_imports SELECT d.path, d.requires " ..
        "FROM project.decl_imports d WHERE " ..
        "CASE WHEN EXISTS (SELECT 1 FROM main.decls x WHERE x.path = d.path) " ..
        "THEN EXISTS (SELECT 1 FROM main.decls x JOIN project.decls y " ..
        "ON y.path = x.path AND y.source = x.source WHERE x.path = d.path) " ..
        "ELSE EXISTS (SELECT 1 FROM main.modules m JOIN project.modules p " ..
        "ON p.path = m.path AND p.source_hash = m.source_hash " ..
        "WHERE m.path = d.path) END " ..
        "ORDER BY d.path, d.requires",
      "INSERT INTO catalog (kind, module, symbol, message, text, file, " ..
        "line) SELECT kind, module, symbol, message, " ..
        "text, file, line " ..
        "FROM project.catalog " ..
        "WHERE module IN (SELECT path FROM main.modules) ORDER BY id",
    }
    -- The project's static assets that [`cosmic.web.assets`] reads from the program's database: assets under the
    -- program's `cmd/<name>/static/`, plus assets under `static/` with no matching path there. Every copied row is
    -- stored as the program's ("").
    local program = "'" .. ((name_of(main) or ""):gsub("'", "''")) .. "'"
    project_rows[#project_rows + 1] = "INSERT INTO payload (program, path, data, sha256, type, gzip, zstd) " ..
      "SELECT '', path, data, sha256, type, gzip, zstd FROM project.payload p WHERE p.program = " .. program ..
      " OR (p.program = '' AND NOT EXISTS (SELECT 1 FROM project.payload o WHERE o.program = " .. program ..
      " AND o.path = p.path)) ORDER BY path"
    local names, names_trouble = library_names(binary)
    if names == nil then
      return nil, Failure.new(names_trouble)
    end
    local listed, listed_trouble = out:exec("CREATE TEMP TABLE copied (path TEXT PRIMARY KEY) WITHOUT ROWID")
    if listed then
      listed, listed_trouble = out:run("INSERT OR IGNORE INTO temp.copied SELECT value FROM carray(?1)", { { texts = names } })
    end
    if not listed then
      return nil, Failure.new(tostring(listed_trouble))
    end
    for _, statement in ipairs(keep_required_library()) do
      project_rows[#project_rows + 1] = statement
    end
    for _, rebuild in ipairs(schema.rebuild("")) do
      project_rows[#project_rows + 1] = rebuild
    end
    for _, statement in ipairs(project_rows) do
      local ok, failure = out:exec(statement)
      if not ok then
        return nil, Failure.new(tostring(failure))
      end
    end
    if wasm ~= nil then
      local why = carry_workers(out, binary, project, wasm)
      if why ~= "" then return nil, Failure.new(why) end
    end
    -- The browser-side files [`cosmic.web`] serves under /_web/, carried as in [`Store.seal`], only for a program
    -- whose import closure requires [`cosmic.web.htmx`]. Both project and standard library edges are now in
    -- `imports`, from each project module the program carries (main, modules under its own `cmd/<name>/`, and the
    -- pages it names). If the binary has no `web_assets` table, the program carries no web assets and cosmic.web.htmx
    -- says to rebuild.
    local wants_web, wants_trouble = out:rows(
      "WITH RECURSIVE reached(path) AS (SELECT path FROM main.modules WHERE NOT " .. LibraryNames.where("path") .. " " ..
        "UNION SELECT i.requires FROM main.imports i JOIN reached r ON i.path = r.path) " ..
        "SELECT 1 FROM reached WHERE path = 'cosmic.web.htmx' LIMIT 1")
    if wants_web == nil then
      return nil, wants_trouble
    end
    local has_web, web_trouble = binary:rows(
      "SELECT 1 FROM sqlite_master WHERE name = 'web_assets'")
    if has_web == nil then
      return nil, web_trouble
    end
    if #wants_web > 0 and #has_web > 0 then
      local copied, copy_trouble = copy_rows(binary, out, "web_assets",
        { "name", "data", "sha256", "sha384", "version" },
        "SELECT name, data, sha256, sha384, version FROM web_assets ORDER BY name")
      if not copied then
        return nil, Failure.new(copy_trouble)
      end
    end
    -- Library stubs that the checker reads in place of library source, and the modules a file may require, only for a
    -- program that carries the checker.
    local checks, checks_trouble = out:rows("SELECT 1 FROM main.modules WHERE path = 'lang.standard_text'")
    if checks == nil then
      return nil, checks_trouble
    end
    if #checks > 0 then
      local copied, copy_trouble = copy_rows(binary, out, "stubs", { "path", "source" },
        "SELECT path, source FROM stubs ORDER BY path")
      if copied then
        copied, copy_trouble = copy_rows(binary, out, "public_modules", { "path" },
          "SELECT path FROM public_modules WHERE " .. LibraryNames.where("path") .. " ORDER BY path")
      end
      if not copied then
        return nil, Failure.new(copy_trouble)
      end
    end
    local meta: {MetaRow} = {
      { key = "runtime_basis", value = basis },
      { key = "main", value = main },
    }
    for _, pair in ipairs(meta) do
      local ok, failure = out:run(
        "INSERT INTO meta (key, value) VALUES (?1, ?2)",
        { text(pair.key), text(pair.value) })
      if not ok then
        return nil, failure
      end
    end
    if roots ~= nil then
      local ok, failure = out:run(
        "INSERT INTO meta (key, value) VALUES ('ca_roots_default', ?1)", { text(roots) })
      if not ok then
        return nil, failure
      end
    end
    if stamp ~= nil then
      local ok, failure = out:run(
        "INSERT INTO meta (key, value) VALUES (?1, ?2)", { text(commit_stamp.KEY), text(stamp) })
      if not ok then
        return nil, failure
      end
    end
    return true
  end)
  if not made then
    local _, _ = out:close()
    return nil, tostring(trouble)
  end
  local _, _ = out:exec("DETACH DATABASE project")
  local vacuumed, vacuum_trouble = out:run("VACUUM INTO ?1",
    { text(building .. ".vacuumed") })
  local _, _ = out:close()
  if not vacuumed then
    return nil, tostring(vacuum_trouble)
  end
  local bytes, read_trouble = Fs.read(building .. ".vacuumed")
  local _, _ = Fs.remove(building)
  local _, _ = Fs.remove(building .. ".vacuumed")
  if bytes == nil then
    return nil, tostring(read_trouble)
  end
  return bytes, ""
end

--- A program of the staged tree: the import path of its `cmd/<name>/main.tl` and the file.
local record Program
  path: string
  file: string
end

--- Returns the programs in the staged tree (the import path and file of each `cmd/<name>/main.tl`), or nil and an
--- error message if the query fails.
local function staged_programs(handle: work.Handle): {Program}?, string
  local rows, trouble = handle.db:rows(
    "SELECT path, file FROM inputs WHERE kind = 'main' ORDER BY path")
  if rows == nil then return nil, tostring(trouble) end
  local programs: mut {Program} = {}
  for _, row in ipairs(rows) do
    programs[#programs + 1] = { path = row:text(1), file = row:text(2) }
  end
  return programs, ""
end

--- Returns the suffix of the refusal message for a `path` that holds no program: the program matching its last
--- component, programs with nearby names, or at most `most` available programs.
local function program_choices(path: string, programs: {Program}): string
  local most <const> = 8
  local directories: mut {string} = {}
  local names: mut {string} = {}
  local directory_of: mut {string:string} = {}
  for _, program in ipairs(programs) do
    local directory = Fs.dirname(program.file)
    local name = Fs.basename(directory)
    directories[#directories + 1] = directory
    names[#names + 1] = name
    directory_of[name] = directory
  end
  if #directories == 0 then return "" end
  local asked = Fs.basename((path:gsub("/main%.tl$", "")))
  local named = directory_of[asked]
  if named ~= nil then return "; did you mean " .. named .. "?" end
  local near: mut {string} = {}
  for _, name in ipairs(Flags.nearest(asked, names)) do
    near[#near + 1] = assert(directory_of[name], "a near name is one of names")
  end
  if #near > 0 then return "; did you mean " .. String.listed(near, "or") .. "?" end
  if #directories == 1 then return "; the one program is in " .. String.listed(directories) end
  local shown: mut {string} = {}
  for _, directory in ipairs(directories) do
    if #shown < most then shown[#shown + 1] = directory end
  end
  if #directories > most then shown[#shown + 1] = tostring(#directories - most) .. " more" end
  return "; the programs are in " .. String.listed(shown)
end

--- Returns the path to the manifest beside the project's projection. The manifest records each file this build wrote
--- to `-o` directories as one line: `<directory>\t<name>\t<sha256 of its bytes>`. When a program is not built, cosmic
--- removes only copies it wrote and never a user's file; a copy whose bytes have changed is not cosmic's to remove.
local function manifest_path(root: string): string
  return build_paths.resolve(root).projection .. ".out"
end

--- Returns the manifest's lines as a map from `<directory>\t<name>` to the digest.
local function manifest_read(root: string): mut {string:string}
  local held: mut {string:string} = {}
  local bytes, _ = Fs.read(manifest_path(root))
  if bytes == nil then return held end
  for directory, name, digest in bytes:gmatch("([^\t\n]*)\t([^\t\n]*)\t([0-9a-f]+)\n") do
    held[directory .. "\t" .. name] = digest
  end
  return held
end

--- Writes `held` as the manifest, or removes the manifest if `held` is empty.
local function manifest_write(root: string, held: {string:string})
  local keys: mut {string} = {}
  for key, _ in pairs(held) do
    keys[#keys + 1] = key
  end
  table.sort(keys)
  if #keys == 0 then
    local _, _ = Fs.remove(manifest_path(root))
    return
  end
  local lines: mut {string} = {}
  for _, key in ipairs(keys) do
    lines[#lines + 1] = key .. "\t" .. (held[key] or "") .. "\n"
  end
  local _, _ = Fs.write(manifest_path(root), table.concat(lines))
end

--- Removes the executable for program `name` from `bin` and records the removal in `report`. Also removes the copy in
--- `out` if an earlier build wrote it (`held`, [`manifest_read`]) and its bytes still match. A program that is not
--- built must not leave an older executable behind to run stale code as if it came from this tree. A file in `out`
--- that cosmic did not write is left alone, even under the program's name, and `report` records that.
local function withdraw(name: string, bin: string, out: string?, held: mut {string:string}, why: string,
                        report?: embed.Report)
  local function say(line: string)
    if report ~= nil then report.removed[#report.removed + 1] = line end
  end
  --- Removes `place`. If `key` is given, removes `place` only if `held` lists `key` and its bytes match the recorded
  --- digest.
  local function drop(place: string, key?: string)
    local stat, _ = Fs.stat(place)
    if stat == nil or stat.kind == "dir" then return end
    if key ~= nil then
      local bytes, _ = Fs.read(place)
      local digest = held[key]
      if bytes == nil or digest == nil or Hash.hex_sha256(bytes) ~= digest then
        say(place .. " is not a file this build wrote, so it is left as it is (" .. why .. ")")
        return
      end
    end
    local gone, trouble = Fs.remove(place)
    if gone and key ~= nil then held[key] = nil end
    say(if gone
      then "removed " .. place .. ": " .. why .. ", and an earlier build's executable must not stand for it"
      else "could not remove " .. place .. " (" .. why .. "): " .. tostring(trouble) end)
  end
  drop(bin .. "/" .. name)
  if out ~= nil then drop(out .. "/" .. name, out .. "\t" .. name) end
end

-- Runs the build for [`embed.tree`] while holding the rebuild lock.
local function build_tree(root: string, host?: boolean, under?: {string},
                          roots?: string, carried?: string, outcome?: importer.Outcome, out?: string,
                          report?: embed.Report, arch?: string, stamp?: string): {string}?, string
  -- A failure before the programs are known (the tree's standing, the working database, the staging) says nothing
  -- of any program, and withdraws none.
  local standing, standing_trouble = tree.standing(root, carried)
  if standing == nil then return nil, standing_trouble end
  if standing.own then
    return nil, "this is cosmic's own tree, which bin/zig build boot builds"
  end
  local started = Clock.monotonic_ns()
  local handle, open_trouble = work.open(root, nil, "build")
  if handle == nil then
    return nil, open_trouble
  end
  local staged, stage_trouble = work.stage(handle, standing)
  if staged == nil then
    local _, _ = work.close(handle)
    return nil, stage_trouble
  end
  local project = build_paths.resolve(root).projection
  local bin = build_paths.resolve(root).bin
  -- A partial projection left behind by an interrupted build belongs to no active build.
  local _, _ = Fs.remove(project .. ".partial")
  local paths = under or {}
  local programs, programs_trouble = staged_programs(handle)
  if programs == nil then
    local _, _ = work.close(handle)
    return nil, programs_trouble
  end
  local scope: mut {Program} = {}
  for _, program in ipairs(programs) do
    if narrow.holds(paths, program.file) then scope[#scope + 1] = program end
  end
  local held = manifest_read(root)
  -- Forget a copy that the user has removed; otherwise every later build would report that it is not cosmic's file.
  local gone: mut {string} = {}
  for key, _ in pairs(held) do
    local directory, name = key:match("^(.*)\t([^\t]*)$")
    if directory ~= nil and name ~= nil then
      local there, _ = Fs.status(directory .. "/" .. name)
      if there ~= nil and not there.exists then gone[#gone + 1] = key end
    end
  end
  for _, key in ipairs(gone) do
    held[key] = nil
  end
  if #gone > 0 then manifest_write(root, held) end
  --- Withdraws the executable of each program in `scope`, except those listed in `except`.
  local function withdraw_all(why: string, except?: {string:boolean})
    for _, program in ipairs(scope) do
      local name = name_of(program.path)
      if name ~= nil and (except == nil or except[name] ~= true) then
        withdraw(name, bin, out, held, why, report)
      end
    end
    manifest_write(root, held)
  end
  -- The checker reads the project in this process.
  local tool = require("internal.build.code_identity").coded()
  local asked: importer.Outcome = outcome or { refused = false }
  local result, compile_trouble = importer.compile(handle, tool, false, shared_compiles.for_build(), nil, nil, asked)
  if result == nil then
    local _, _ = work.record(handle, clock.elapsed_ms(started), staged, 0, 0, "FAIL")
    local _, _ = work.close(handle)
    -- If the whole tree is refused (such as for an import cycle), no program in it stands. Any other failure says
    -- nothing about the programs.
    if asked.refused then withdraw_all("the tree did not compile", nil) end
    return nil, compile_trouble
  end
  local refusal = ""
  if report ~= nil then report.refusal = "" end
  --- Returns `trouble`, prefixed with `refusal` if a refusal occurred and no `report` carries it.
  local function answer(trouble: string): string
    if refusal ~= "" and report == nil then return refusal .. "\n" .. trouble end
    return trouble
  end
  -- A compile with the checker continues past a refused module to report all refusals. A program whose required
  -- modules all compiled is built from those modules using a separate projection file, so `sql` and `docs` keep
  -- reading from the last tree that compiled whole.
  local source = project
  if #result.refused > 0 then
    refusal = Findings.text(table.concat(result.refused, "\n"), build_paths.resolve(root).findings)
    if report ~= nil then report.refusal = refusal end
    source = project .. ".partial"
    local _, _ = work.record(handle, clock.elapsed_ms(started), staged, result.compiled, result.cached, "FAIL")
    local written, write_trouble = writer.write_result(handle, source, result)
    local _, _ = work.close(handle)
    if not written then
      return nil, answer(write_trouble)
    end
  else
    local written, write_trouble = writer.write_recorded(handle, project, result, started, staged)
    local _, _ = work.close(handle)
    if not written then
      return nil, write_trouble
    end
  end
  --- Removes the partial projection, if this build made one.
  local function tidy()
    if source ~= project then local _, _ = Fs.remove(source) end
  end
  --- Cleans up and returns `names`, or nil and the refusal if a refusal occurred without a `report`.
  local function finished(names: {string}): {string}?, string
    tidy()
    if refusal ~= "" and report == nil then
      return nil, refusal
    end
    return names, ""
  end

  local compiled: mut {string:boolean} = {}
  for _, m in ipairs(result.modules) do
    compiled[m.path] = true
  end
  local mains: mut {string} = {}
  local made: mut {string:boolean} = {}
  for _, program in ipairs(scope) do
    local name = name_of(program.path)
    if compiled[program.path] == true then
      mains[#mains + 1] = program.path
      if name ~= nil then made[name] = true end
    elseif name ~= nil and report ~= nil then
      -- First line of the first diagnostics blocking the program, either its own or from modules it depends on.
      local lines: mut {string} = {}
      local causes = (result.refusal_roots or {})[program.file] or {}
      for _, position in ipairs(causes) do
        local message = result.refused[position]
        if message ~= nil and #lines < 3 then
          lines[#lines + 1] = message:match("^[^\n]*") or message
        end
      end
      if #causes > 3 then lines[#lines + 1] = "and " .. tostring(#causes - 3) .. " more" end
      local line = name .. " (" .. program.file .. ") was not built" ..
        (if #lines > 0 then ": " .. table.concat(lines, "; ") else "" end)
      report.unbuilt[#report.unbuilt + 1] = line
    end
  end
  table.sort(mains)
  for _, path in ipairs(paths) do
    local held_path = false
    for _, program in ipairs(scope) do
      if narrow.holds({ path }, program.file) then held_path = true end
    end
    if not held_path then
      tidy()
      return nil, answer("no cmd/<name>/main.tl under " .. path .. program_choices(path, programs))
    end
  end
  withdraw_all("its program was not built", made)
  if #mains == 0 then
    return finished({})
  end

  local prefix, core: string?, raw_store.Core?
  local source_trouble: string
  if host == true and arch ~= nil then
    core, source_trouble = embed.arch_core(arch)
    -- A tool that carries only the host core has a placeholder in place of the target system's core. A boot of every
    -- core supplies it, just as it does for a portable program.
    if core == nil and report ~= nil then
      local trusted, _ = embed.portable.prefix()
      report.host_only = trusted ~= nil and artifact.host_only(trusted)
    end
  elseif host == true then
    core, source_trouble = artifact.trusted_core()
  else
    local trusted, trusted_trouble = embed.portable.prefix()
    prefix, source_trouble = embed.portable_prefix(trusted, trusted_trouble)
    if report ~= nil then report.host_only = trusted ~= nil and prefix == nil end
  end
  if prefix == nil and core == nil then
    tidy()
    return nil, answer(source_trouble)
  end
  local made_dir, mkdir_trouble = Fs.mkdirs(bin)
  if not made_dir then
    tidy()
    return nil, answer(tostring(mkdir_trouble))
  end
  local names: mut {string} = {}
  --- Cleans up, withdraws `name` and the programs not yet built, and returns nil and `trouble` (with any unreported
  --- refusal).
  local function failed(name: string, trouble: string): {string}?, string
    local kept: mut {string:boolean} = {}
    for _, built in ipairs(names) do
      kept[built] = true
    end
    tidy()
    withdraw_all("the build of " .. name .. " failed", kept)
    return nil, answer(trouble)
  end
  --- Returns the Workers core that a program carries, loading it once, or nil and an error message if it is
  --- unavailable.
  local for_workers: raw_store.Core? = nil
  local coreless = false
  local function wasm_core(): raw_store.Core?, string
    if for_workers ~= nil then return for_workers, "" end
    local found, why = embed.arch_core(artifact.wasm_system)
    if found == nil and report ~= nil then
      -- A tool that carries only the host core requires a boot of every core, as for `--arch`.
      local trusted, _ = embed.portable.prefix()
      report.host_only = trusted ~= nil and artifact.host_only(trusted)
    end
    if found == nil then
      coreless = true
      return nil, why
    end
    for_workers = found
    return found, ""
  end
  for _, main in ipairs(mains) do
    local name = name_of(main)
    if name == nil then
      return failed(main, main .. " is not a cmd/<name>/main.tl")
    end
    local database, database_trouble = embed.database(source, main, roots, stamp,
      -- A wasm program runs as a Worker and deploys no Workers.
      if arch == artifact.wasm_system then nil else wasm_core end)
    if database == nil and coreless then
      -- The tool lacks a core, which says nothing of the programs.
      tidy()
      return nil, answer(name .. ": " .. database_trouble)
    end
    if database == nil then
      return failed(name, name .. ": " .. database_trouble)
    end
    local target = bin .. "/" .. name
    local program, program_trouble: string?, string
    if core ~= nil then
      program, program_trouble = artifact.host_program(core, database)
    elseif prefix ~= nil then
      program, program_trouble = artifact.program(prefix, database)
    else
      return failed(name, source_trouble)
    end
    if program == nil then
      return failed(name, target .. ": " .. program_trouble)
    end
    local published, publish_trouble = Fs.write(target, program, 0x1ed)
    if not published then
      return failed(name, tostring(publish_trouble))
    end
    if out ~= nil then
      local made_out, out_trouble = Fs.mkdirs(out)
      if not made_out then
        return failed(name, "-o " .. out .. " cannot be created: " .. tostring(out_trouble))
      end
      local copied, copy_trouble = Fs.write(out .. "/" .. name, program, 0x1ed)
      if not copied then
        return failed(name, tostring(copy_trouble))
      end
      held[out .. "\t" .. name] = Hash.hex_sha256(program)
      manifest_write(root, held)
    end
    names[#names + 1] = name
  end
  return finished(names)
end

--- Builds the tree at `root` and writes `bin/<name>` in its build directory ([`internal.build.paths`]) for every
--- `cmd/<name>/main.tl` in the tree. Writes a portable program by default, or a host program when `host` is true. A
--- host program appends the program's database to this binary's own core; the kernel runs it directly with no
--- launcher, only where this core runs. Returns the names written, or no names for a tree with no `cmd/`.
---
--- A module refused by the checker (including a test, a module that breaks a position rule, or one that declares a
--- `global`) does not stop programs whose required modules compile. Those programs are written, and `report` carries
--- the refusals. A caller that gives no `report` gets nil and the refusals after the build writes the programs that
--- compile, so a refusal is never passed over. Errors that stop the whole tree because no single module is the
--- culprit write no program: an import cycle, a `global` in a declaration file, or a source the tool cannot read.
---
--- If a program is not written because it was refused or its own build failed, its executable from an earlier build
--- is removed from `bin/`, along with the copy this build wrote in `out`. An environment failure (the tool lacks a
--- core, the build directory cannot be created, or the tree cannot be staged) removes nothing, because it says
--- nothing about the programs. If a refusal and such a failure both occur, the result is the failure with the refusal
--- included in its text.
---
--- `under` gives paths relative to `root` that narrow the build to programs whose `main.tl` is under one of those
--- paths; each path must contain a program. An empty list or nil builds every program. `roots` sets the roots that
--- the executables trust by default, as `cosmic build --roots` names them ([`embed.database`]); nil records none,
--- which is "minimal". `carried` is the `built_from` the tool carries, as [`tree.standing`] takes it. `outcome` is
--- set to `refused` if the whole tree is refused and nothing was written. `out` is a directory to which each
--- executable is also written under its name; it is created when the first executable is written. With `host`, `arch`
--- names the system whose core the host programs carry ([`embed.arch_core`]) instead of this host's core. `stamp` is
--- what each program's database records as its `commit_stamp` ([`internal.build.commit_stamp`]); nil records none.
function embed.tree(root: string, host?: boolean, under?: {string},
                    roots?: string, carried?: string, outcome?: importer.Outcome, out?: string,
                    report?: embed.Report, arch?: string, stamp?: string): {string}?, string
  -- One build of a tree at a time: two would share `cosmic.db.partial` and the `-o` manifest, and one could
  -- remove what the other reads. A holder that has the lock already (`cosmic test`, a rebuild) goes on under it.
  local took, lock_trouble = rebuild_lock.hold(root, "write", "build")
  if took == nil then return nil, lock_trouble end
  local names, trouble = build_tree(root, host, under, roots, carried, outcome, out, report, arch, stamp)
  if took then rebuild_lock.release() end
  if names == nil then return nil, trouble end
  return names, ""
end

--- Returns the path to the tool in cosmic's own tree at `root`, as a boot or rebuild last wrote it in the tree's
--- build directory ([`internal.build.paths`]). If `out` is given, creates `out` if missing and also writes a copy to
--- `out/cosmic`. That copy is outside any checkout's build directory, so it is tied to no tree ([`tree.own_tool`])
--- and runs a project as a release does, with the cores the tool carries. Returns nil and an error message if there
--- is no tool or the copy cannot be written.
function embed.tree_tool(root: string, out?: string): string?, string
  local tool = build_paths.resolve(root).tool
  local st, stat_trouble = Fs.stat(tool)
  if st == nil or st.kind ~= "file" then
    return nil, "no tool at " .. tool .. " (" .. (if st == nil then tostring(stat_trouble) else "not a file" end) ..
      "); run bin/zig build boot"
  end
  if out ~= nil then
    local program, read_trouble = Fs.read(tool)
    if program == nil then return nil, tostring(read_trouble) end
    local made, made_trouble = Fs.mkdirs(out)
    if not made then
      return nil, "-o " .. out .. " cannot be created: " .. tostring(made_trouble)
    end
    local copied, copy_trouble = Fs.write(out .. "/cosmic", program, 0x1ed)
    if not copied then return nil, tostring(copy_trouble) end
  end
  return tool, ""
end

return embed
