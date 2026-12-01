--- Building a project into portable executables: one file each, the retained
--- multi-core prefix with a database behind it, so it runs on its own with no
--- `cosmic` beside it. The database holds the standard library, the error
--- catalog, the bill of materials and the name of the main module, and of the
--- project's modules those its main requires, directly or through another
--- module, those under its own `cmd/<name>/`, a test or an example aside, and
--- the module it names as its pages ([`pages_named`]): no other program's
--- ([`embed.database`]). It holds the project's documentation too, for the
--- program's users to read: the docs, uses, links and examples of the modules
--- it carries that any module may require, that sit under its own
--- `cmd/<name>/` or that it names as its pages ([`documented_modules`]),
--- and the project's guides, a program's own `cmd/<name>/doc/guides/<guide>.md`
--- among them in place of the project's of the same name.
---
--- A binary is a directory under `cmd/`: `cmd/<name>/main.tl` compiles
--- as `kind = "main"`, and `cosmic build` writes `bin/<name>` in its build directory for
--- each one the tree holds, after building the tree as `cosmic test`
--- does; a tree with no `cmd/` builds and writes nothing. The project's
--- own projection, `cosmic.db`, carries the project and nothing of
--- cosmic's; what the standard library needs at run time is read out of
--- the running binary's own database, by handle, so no format of the
--- executable is parsed here.
---
--- cosmic's own tree is not embedded this way: `bin/zig build boot`
--- builds the tool, and `cosmic build` there prints its path
--- ([`embed.tree_tool`]).

local build_paths = require("build.paths")
local Verb = require("cmd.cosmic.help.build")
local Clock = require("cosmic.clock")
local Compress = require("cosmic.compress")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Sqlite = require("cosmic.sqlite")
local Failure = require("cosmic.failure")
local Store = require("cosmic.store")
local clock = require("build.clock")
local artifact = require("build.artifact")
local type raw_store = require("cosmic.internal.store")
local GrammarMode = require("build.grammar_mode")
local type Ast = require("lang.ast")
local SyntaxNode = require("build.syntax_node")
local importer = require("build.importer")
local rebuild_lock = require("build.rebuild_lock")
local exit_status = require("build.exit_status")
local shared_compiles = require("build.shared_compiles")
local narrow = require("build.narrow")
local schema = require("build.schema")
local tree = require("build.tree")
local work = require("build.work")
local writer = require("build.writer")

local logger = require("build.logger")
local log = logger.log
local bind = require("build.bind")
local verb_spec = require("build.verb_spec")
-- Declares what text this module reads ([`build.code_walk`]'s `markers`): all.
local _ = require("build.reads.all")

local record embed
  --- The verb's registration: see build/verb_spec.tl.
  mut spec: verb_spec.Spec

  --- What [`embed.tree`] tells of a build beyond the programs it wrote.
  record Report
    --- One line per program the build did not make, saying why, with the first line of each diagnostic that holds it out.
    unbuilt: mut {string}
    --- One line per executable removed because its program was not made, in the build directory or `--out`.
    removed: mut {string}
    --- The messages of the modules the checker refused, "" for a tree that compiled whole.
    mut refusal: string
    --- Whether the build stopped, its programs compiled, because the tool carries the host's core alone and they were
    --- to be portable ([`embed.portable_prefix`]).
    mut host_only?: boolean
  end

  --- What a build of a portable program asks of the running tool, which a test supplies in its place.
  record Portable
    --- The tool's prefix ([`artifact.trusted_prefix`]).
    prefix: function(): string?, string
    --- Boots every core and re-enters `argv` ([`reboot.every_core_into`]).
    every_core: function(argv: {string}): string?
  end

  --- What [`embed.tree`] and the `build` verb ask of the running tool.
  mut portable: Portable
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
local module_column_list = table.concat(module_columns, ", ")
local catalog_columns = { "kind", "module", "symbol", "message", "text",
  "file", "line" }

embed.portable = {
  prefix = artifact.trusted_prefix,
  -- Required when asked, as a build that boots nothing never needs it.
  every_core = function(argv: {string}): string?
    return require("build.reboot").every_core_into(argv)
  end,
}

--- The core of the system `name` (`--arch`) that this tool carries, for a host program of that system:
--- from the prefix a portable program is made of ([`artifact.core_of`]). A tool with no such prefix (a host
--- program, which carries its own core alone) has none to give.
--- @param name a system as [`artifact.systems`] names them, such as linux-aarch64
function embed.arch_core(name: string): raw_store.Core?, string
  local prefix, trouble = embed.portable.prefix()
  if prefix == nil then
    return nil, "--arch " .. name .. ": " .. trouble
  end
  local core, core_trouble = artifact.core_of(prefix, name, function(frame: string, length: integer): string?, string
    local bytes, why = Compress.decode("zstd", frame, { max_bytes = length })
    if bytes == nil then return nil, tostring(why) end
    return bytes, ""
  end)
  if core == nil then
    return nil, "--arch " .. name .. ": " .. core_trouble
  end
  return core, ""
end

--- The `<name>` of `cmd/<name>/main.tl`, from its import path.
local function name_of(main: string): string?
  return main:match("^cmd%.([^%.]+)%.main$")
end

--- The prefix a portable program is made of: the running tool's own, which
--- carries a core for every target it runs on. A tool booted for the host's
--- alone (`bin/zig build boot` without `-Dboot-cores=all`) carries a
--- placeholder for each other target's ([`artifact.placeholder`]), and has no
--- such prefix to give: a program made of it would run on this host only, and
--- say nothing of it, so it refuses and names the boot that renews it, which
--- the `build` verb then runs itself where the tool is one that boots
--- ([`reboot.every_core_into`]). `--host` needs no other core.
--- @param prefix what [`artifact.trusted_prefix`] returned, or nil
--- @param trouble and why not, where it returned none
function embed.portable_prefix(prefix: string?, trouble: string): string?, string
  if prefix == nil then return nil, trouble end
  if artifact.host_only(prefix) then
    return nil, "this tool carries the host's core alone, so a portable program made " ..
      "of it would run nowhere else; run bin/zig build boot -Dboot-cores=all in " ..
      "cosmic's checkout to carry every core, or build with --host for this host"
  end
  return prefix, ""
end

--- What of the attached project's documentation a program carries.
local record Readable
  --- Each module whose docs it carries, recorded in its own `public_modules`
  --- as those its `docs` covers.
  public: {string}
  --- Each guide under `doc/guides/` it carries, by the module it compiles as (`doc.guides.<name>`): those whose
  --- name no guide of the program's own takes.
  guides: {string}
  --- Each of the program's own guides, by the module it compiles as (`cmd.<name>.doc.guides.<guide>`), carried
  --- as `doc.guides.<guide>`.
  own_guides: {string}
  --- The prefix of the modules of `own_guides` (`cmd.<name>.doc.guides.`).
  own_guide_prefix: string
end

--- A field of another module a `pages` names ([`pages_named`]), whose value [`strings_of_field`] reads.
local record PagesField
  --- The module, by the name its file `require`s it by.
  module: string
  --- The field's name.
  field: string
end

--- The modules `source`, the text of the module file `file`, names as the `pages` of a [`Flags.Documented`]: each
--- string written as the `pages` field of a table literal (`{ pages = "commands" }`), or held there by a local the
--- file binds to a string (`local PAGES <const> = "commands"`, then `{ pages = PAGES }`); the fields of a
--- `Documented` are fixed, so no later assignment sets one. Such a name reaches its module by no `require`, so
--- [`embed.database`] carries and documents it beside the closure of main. A field of that name in a table that is
--- no `Documented`, naming a module of the project, has that module carried and documented all the same, as has each
--- string a local of that name is bound to anywhere in the file, whatever its scope. A field of a module the file
--- requires (`local Names = require("names")`, then `{ pages = Names.pages }`) names what that module binds the
--- field to ([`strings_of_field`]): given as references, each module and field, which [`embed.database`] reads.
--- A name made at run time names none: it is not known before the program runs. A file that does not parse names
--- none.
---
--- TODO: follow a name a module reaches less directly: a field of a
--- module bound by more than its `require` (`require("names").pages`), a
--- field the other module takes from a third (`{ docs_module =
--- Other.docs_module }`), a field of a field (`Names.a.b`). The program
--- carries no module for it, and the build does not say. It waits on the
--- checker telling the build the value an expression holds.
local function pages_named(source: string, file: string): {string}, {PagesField}
  local chunk, _ = SyntaxNode.parse(source, file, "tl")
  local out: mut {string} = {}
  local fields: mut {PagesField} = {}
  if chunk == nil then return out, fields end
  -- The strings each local name is bound to where a string literal is its value (`local name = "text"`), every
  -- such binding of the name in the file; one bound to anything else adds nothing.
  local bound: mut {string: mut {string}} = {}
  -- And the module each local name is bound to by a `require` of a literal name (`local Names = require("names")`).
  local required: mut {string: mut {string}} = {}
  SyntaxNode.walk(chunk, function(node: Ast.Node)
    if node.kind == "Local" then
      for index, binding in ipairs(node.bindings) do
        local value = node.values[index]
        if value ~= nil and value.kind == "String" then
          local strings = bound[binding.name] or {}
          strings[#strings + 1] = value.value
          bound[binding.name] = strings
        elseif value ~= nil and value.kind == "Call" and value.callee.kind == "Name" and
            value.callee.text == "require" then
          local first = value.args[1]
          if first ~= nil and first.kind == "String" then
            local modules = required[binding.name] or {}
            modules[#modules + 1] = first.value
            required[binding.name] = modules
          end
        end
      end
    end
  end)
  --- Adds what `value` names: a string, or the strings a local of its name is bound to.
  local function add(value: Ast.Exp)
    if value.kind == "String" then
      out[#out + 1] = value.value
    elseif value.kind == "Name" then
      for _, held in ipairs(bound[value.text] or {}) do
        out[#out + 1] = held
      end
    elseif value.kind == "Field" and value.object.kind == "Name" then
      for _, module in ipairs(required[value.object.text] or {}) do
        fields[#fields + 1] = { module = module, field = value.name }
      end
    end
  end
  SyntaxNode.walk(chunk, function(node: Ast.Node)
    if node.kind == "Named" and node.name == "pages" then
      add(node.value)
    end
  end)
  return out, fields
end

--- The strings the module file `file`, of text `source`, binds its field `field` to: each string written as that field
--- of a table literal (`{ pages = "commands" }`), or assigned to it (`names.pages = "commands"`), or held there by a
--- local the file binds to a string, or written as a keyed field (`["pages"] = "commands"`). More than one where the
--- file binds it more than once, all of them; none where it binds it to anything else, or does not parse.
local function strings_of_field(source: string, file: string, field: string): {string}
  local chunk, _ = SyntaxNode.parse(source, file, "tl")
  local out: mut {string} = {}
  if chunk == nil then return out end
  local bound: mut {string: mut {string}} = {}
  SyntaxNode.walk(chunk, function(node: Ast.Node)
    if node.kind == "Local" then
      for index, binding in ipairs(node.bindings) do
        local value = node.values[index]
        if value ~= nil and value.kind == "String" then
          local strings = bound[binding.name] or {}
          strings[#strings + 1] = value.value
          bound[binding.name] = strings
        end
      end
    end
  end)
  --- Adds what `value` holds: a string, or the strings a local of its name is bound to.
  local function add(value: Ast.Exp)
    if value.kind == "String" then
      out[#out + 1] = value.value
    elseif value.kind == "Name" then
      for _, held in ipairs(bound[value.text] or {}) do
        out[#out + 1] = held
      end
    end
  end
  SyntaxNode.walk(chunk, function(node: Ast.Node)
    if node.kind == "Named" and node.name == field then
      add(node.value)
    elseif node.kind == "Keyed" and node.key.kind == "String" and node.key.value == field then
      add(node.value)
    elseif node.kind == "Assign" then
      for index, target in ipairs(node.targets) do
        local value = node.values[index]
        if value ~= nil and target.kind == "Field" and target.name == field then add(value) end
      end
    end
  end)
  return out
end

--- The prefix of the import paths under the program `main`'s own
--- `cmd/<name>/` ("cmd.spam."), or nil when `main` is no `cmd.<name>.main`.
local function own_prefix(main: string): string?
  local name = main:match("^cmd%.([^%.]+)%.main$")
  if name == nil then return nil end
  return "cmd." .. name .. "."
end

--- The modules of the project attached to `out` whose documentation the
--- program `main` carries, of those `out` holds already: each its project
--- records as public, and each module under the program's own
--- `cmd/<name>/` but the main itself, a test, an example and one under an
--- `internal/` directory: only that program can require them, so its users
--- read them as they read a public one; and each it names as its pages
--- ([`pages_named`]) wherever it sits, which the program names to be read. And each guide, a Markdown file
--- directly under `doc/guides/` or the program's own `cmd/<name>/doc/guides/`,
--- its own in place of one of the project's of the same name.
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

--- Copies into `out` the documentation of the attached project that
--- `readable` names, as the tool carries the standard library's
--- ([`build.writer`]'s `carry`): which modules are documented, every doc row of one and each
--- guide's own row, each example of one, and each use and each
--- link to a symbol whose two ends are documented, so where a module the
--- program keeps to itself, or does not carry, calls a function is not told; and the names a
--- documented module binds its requires to, which say what a type it aliases
--- is.
--
-- TODO: carry the rows of a type a public module aliases from a module
-- the project keeps to itself, as [`build.writer`]'s
-- `carried_internal_types` does for `cosmic.internal.*`, so that the
-- alias lists its members in the program's `docs` ([`Flags.dispatch`]);
-- nothing blocks it.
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
  -- The program's own guides, each under the name of the project's it stands in for.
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
    "INSERT INTO bound SELECT * FROM project.bound b WHERE b.path IN carray(?1) ORDER BY path, name", { public })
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

--- The database one executable carries, as bytes: the project's own
--- projection at `project` joined with what the running binary holds
--- that a program needs at run time -- every `cosmic.*` module, every
--- declaration, the error catalog, the time zones -- the project's
--- documentation that its users read ([`documented_modules`]), the bill of
--- materials it ships under, and `main` naming the module the
--- executable runs. Written beside the projection, then vacuumed, so
--- the bytes are a function of the two databases and nothing else.
--- `roots`, when given, is recorded as the roots a request that names
--- none trusts ("minimal" or "mozilla", [`Http.default_roots`]); every
--- root the binary carries goes along either way.
function embed.database(project: string, main: string, roots?: string): string?, string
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
  local building = project .. ".embed"
  local _, _ = Fs.remove(building)
  local _, _ = Fs.remove(building .. ".vacuumed")
  local opened, open_trouble = Sqlite.open(building, { writable = true })
  if opened == nil then
    return nil, building .. ": " .. tostring(open_trouble)
  end
  -- Written aside, read back whole and removed, and begun again from nothing if a build is cut short: a journal
  -- on disk and a sync at each commit would only cost time. MEMORY, not OFF, which a defensive handle refuses.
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

  local made, trouble = out:transact(function(): (true) | (nil, Failure)
    -- The standard library first, so a project's row never stands in
    -- for a `cosmic.*` module; then the project's own modules.
    local copied, copy_trouble = copy_rows(binary, out, "modules",
      module_columns,
      "SELECT " .. module_column_list .. " FROM modules WHERE kind = " ..
        "'module' AND path LIKE 'cosmic.%' ORDER BY path")
    if not copied then
      return nil, Failure.new(copy_trouble)
    end
    copied, copy_trouble = copy_rows(binary, out, "imports",
      { "path", "requires" },
      "SELECT path, requires FROM imports WHERE path LIKE 'cosmic.%' " ..
        "ORDER BY path, requires")
    if not copied then
      return nil, Failure.new(copy_trouble)
    end
    -- A binary written before `decl_imports` existed has no such table,
    -- and one written by a tool that lacked the rows has an empty one:
    -- the project's own rows fill in below for any module it holds
    -- byte for byte.
    local has_edges, edges_trouble = binary:rows(
      "SELECT 1 FROM sqlite_master WHERE name = 'decl_imports'")
    if has_edges == nil then
      return nil, edges_trouble
    end
    if #has_edges > 0 then
      copied, copy_trouble = copy_rows(binary, out, "decl_imports",
        { "path", "requires" },
        "SELECT path, requires FROM decl_imports WHERE path LIKE 'cosmic.%' " ..
          "ORDER BY path, requires")
      if not copied then
        return nil, Failure.new(copy_trouble)
      end
    end
    copied, copy_trouble = copy_rows(binary, out, "decls",
      { "path", "source" }, "SELECT path, source FROM decls ORDER BY path")
    if not copied then
      return nil, Failure.new(copy_trouble)
    end
    -- The time zones [`cosmic.time`] falls back on where the host has
    -- none of its own.
    copied, copy_trouble = copy_rows(binary, out, "zoneinfo",
      { "name", "data" }, "SELECT name, data FROM zoneinfo ORDER BY name")
    if not copied then
      return nil, Failure.new(copy_trouble)
    end
    -- The browser-side files [`cosmic.web`] serves under /_web/.
    -- TODO: carry them only for a program whose closure requires
    -- cosmic.web, as Store.seal does for the zones: the closure of main
    -- below follows the project's edges, and would follow the binary's
    -- `imports` too. Nothing blocks it.
    -- A binary written before `web_assets` existed has no such table:
    -- the program then carries none, and cosmic.web.htmx says to rebuild.
    local has_web, web_trouble = binary:rows(
      "SELECT 1 FROM sqlite_master WHERE name = 'web_assets'")
    if has_web == nil then
      return nil, web_trouble
    end
    if #has_web > 0 then
      copied, copy_trouble = copy_rows(binary, out, "web_assets",
        { "name", "data", "sha256", "sha384", "version" },
        "SELECT name, data, sha256, sha384, version FROM web_assets ORDER BY name")
      if not copied then
        return nil, Failure.new(copy_trouble)
      end
    end
    -- The guidance a program's own errors can match: the standard
    -- library's own extracted rows. It never runs the build, so a row
    -- about the build could only ever match by accident. A row's text
    -- is NULL when it has none of its own: the library's docs are not carried, and
    -- [`Errors.guidance`] names the symbol for `cosmic docs` instead.
    copied, copy_trouble = copy_rows(binary, out, "catalog", catalog_columns,
      "SELECT kind, module, symbol, message, text, file, " ..
        "line FROM catalog WHERE module LIKE 'cosmic.%' ORDER BY id")
    if not copied then
      return nil, Failure.new(copy_trouble)
    end
    -- The bill of materials ([`build.bom`]): the program runs on the same
    -- cores, so it carries the same components and the notices their
    -- licenses ask to travel with a copy.
    -- TODO: name the project itself in it, as `cosmic bom` names cosmic,
    -- once a project declares a name and version a build can read.
    -- TODO: let `cosmic bom <executable>` print these rows: nothing a
    -- program carries prints them, so its notices travel only inside the
    -- database bytes. [`artifact.split`] finds a file's database from its
    -- trailer, as `cosmic refresh --binary` does: open that.
    copied, copy_trouble = copy_rows(binary, out, "components",
      { "name", "kind", "version", "license", "url", "sha256", "sha3_256", "patches" },
      "SELECT name, kind, version, license, url, sha256, sha3_256, patches " ..
        "FROM components ORDER BY name")
    if not copied then
      return nil, Failure.new(copy_trouble)
    end
    copied, copy_trouble = copy_rows(binary, out, "notices",
      { "component", "ordinal", "file", "text" },
      "SELECT component, ordinal, file, text FROM notices " ..
        "ORDER BY component, ordinal")
    if not copied then
      return nil, Failure.new(copy_trouble)
    end
    -- The CA roots ([`build.roots`]): core/http.c reads them out of the
    -- program's own database, so without them it trusts no server.
    copied, copy_trouble = copy_rows(binary, out, "ca_roots",
      { "sha256", "label", "der", "distrust_after" },
      "SELECT sha256, label, der, distrust_after FROM ca_roots ORDER BY sha256")
    if not copied then
      return nil, Failure.new(copy_trouble)
    end
    -- And the certificates OneCRL revokes ([`build.onecrl`]), which it
    -- refuses in a chain.
    copied, copy_trouble = copy_rows(binary, out, "ca_revoked", { "kind", "name", "value" },
      "SELECT kind, name, value FROM ca_revoked ORDER BY rowid")
    if not copied then
      return nil, Failure.new(copy_trouble)
    end
    local attached, attach_trouble = out:run(
      "ATTACH DATABASE ?1 AS project", { text(project) })
    if not attached then
      return nil, attach_trouble
    end
    -- The project's modules that `main` requires, directly or through
    -- another module, and those under its own `cmd/<name>/`, and no other:
    -- another program's main and what only it requires are that program's,
    -- and a test or example no carried module requires is the project's to
    -- keep. A test or example file a
    -- carried module requires is carried, since the program cannot load
    -- without it; its kind is only its file name. An import edge and a
    -- catalog row go with the module they are about.
    -- An edge exists for a `require` of a literal name, `pcall(require,
    -- "<name>")` included (build.syntax_node's requires), and the parser
    -- refuses a computed name, so every file a program loads is carried.
    -- Every module under the program's own `cmd/<name>/` but a test or an
    -- example is a root beside main, whether main requires it or not: no
    -- other program may require it, and a module [`Flags.Documented`]'s
    -- `pages` names by a string alone is often one.
    -- A module a carried one names as the `pages` of a `.dispatch` call
    -- ([`pages_named`]) is a root too, with what it requires, until none is
    -- named that the program does not carry: the call reaches it by a string,
    -- and without it the commands it documents would have no page.
    local own = own_prefix(main)
    if own == nil then
      return nil, Failure.new(main .. " is not a cmd.<name>.main")
    end
    local carry = "WITH RECURSIVE carried(path) AS (SELECT value FROM carray(?1) UNION SELECT path FROM " ..
      "project.modules WHERE kind = 'module' AND substr(path, 1, length(?2)) = ?2 " ..
      "UNION SELECT i.requires FROM project.imports i " ..
      "JOIN carried c ON i.path = c.path) " ..
      "INSERT OR IGNORE INTO modules (" .. module_column_list .. ") " ..
      "SELECT " .. module_column_list .. " FROM project.modules " ..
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
      local named: mut {string: boolean} = {}
      for _, row in ipairs(sources) do
        local path = row:text(1)
        read_list[#read_list + 1] = path
        local source = row:text(3)
        if source:find("pages", 1, true) ~= nil then
          local names, fields = pages_named(source, row:text(2))
          for _, name in ipairs(names) do
            named[name] = true
          end
          -- A field of another module of the project's: what that module binds it to.
          for _, field in ipairs(fields) do
            local held, held_trouble = out:rows(
              "SELECT file, CAST(inflate(source) AS TEXT) FROM project.modules WHERE path = ?1 AND length(source) > 0",
              { text(field.module) })
            if held == nil then
              return nil, held_trouble
            end
            local row_of = held[1]
            if row_of ~= nil then
              for _, name in ipairs(strings_of_field(row_of:text(2), row_of:text(1), field.field)) do
                named[name] = true
              end
            end
          end
        end
      end
      pages_roots = {}
      for name in pairs(named) do
        -- A module of the project's, and none a program would not carry for its own: no test, no example, no
        -- module under `internal/` and none of another program's `cmd/<name>/`. [`cosmic.doc`]'s
        -- `scope_to_program` holds a run from source to the same rule.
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
    -- The project's static assets, which [`cosmic.web.assets`] reads from
    -- the program's own database: those under the program's own
    -- `cmd/<name>/static/`, and those under `static/` it holds none of at
    -- the same path, every row the program's ("").
    local program = "'" .. ((name_of(main) or ""):gsub("'", "''")) .. "'"
    project_rows[#project_rows + 1] = "INSERT INTO payload (program, path, data, sha256, type, gzip, zstd) " ..
      "SELECT '', path, data, sha256, type, gzip, zstd FROM project.payload p WHERE p.program = " .. program ..
      " OR (p.program = '' AND NOT EXISTS (SELECT 1 FROM project.payload o WHERE o.program = " .. program ..
      " AND o.path = p.path)) ORDER BY path"
    for _, rebuild in ipairs(schema.rebuild("")) do
      project_rows[#project_rows + 1] = rebuild
    end
    for _, statement in ipairs(project_rows) do
      local ok, failure = out:exec(statement)
      if not ok then
        return nil, Failure.new(tostring(failure))
      end
    end
    local meta: {MetaRow} = {
      { key = "compiler", value = Store.meta("compiler") or "" },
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

--- The programs of the staged tree that `paths` choose: the import path of each `cmd/<name>/main.tl` and its file.
local function staged_programs(handle: work.Handle, paths: {string}): {Program}?, string
  local rows, trouble = handle.db:rows(
    "SELECT path, file FROM inputs WHERE kind = 'main' ORDER BY path")
  if rows == nil then return nil, tostring(trouble) end
  local programs: mut {Program} = {}
  for _, row in ipairs(rows) do
    if narrow.holds(paths, row:text(2)) then
      programs[#programs + 1] = { path = row:text(1), file = row:text(2) }
    end
  end
  return programs, ""
end

--- What `--out` directories hold of this build's own, so that a program not made removes the copy cosmic wrote and
--- never a file that is the user's: one line per copy, `<directory>\t<name>\t<sha256 of its bytes>`, in a file beside
--- the project's projection. A copy whose bytes have changed since is no longer cosmic's to remove.
local function manifest_path(root: string): string
  return build_paths.resolve(root).projection .. ".out"
end

--- The manifest's lines as a map from `<directory>\t<name>` to the digest.
local function manifest_read(root: string): mut {string:string}
  local held: mut {string:string} = {}
  local bytes, _ = Fs.read(manifest_path(root))
  if bytes == nil then return held end
  for directory, name, digest in bytes:gmatch("([^\t\n]*)\t([^\t\n]*)\t([0-9a-f]+)\n") do
    held[directory .. "\t" .. name] = digest
  end
  return held
end

--- Writes `held` as the manifest, none at all where it is empty.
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

--- Removes the executable of the program `name` from `bin`, and from `out` the copy an earlier build wrote there
--- (`held`, [`manifest_read`]) and that is still byte for byte what it wrote, and says so in `report`: a program that
--- was not made must not leave the one an earlier build made, which would run old code as if it were this tree's. A
--- file of `out` that cosmic did not write is left alone, even under the program's name, and `report` says so.
local function withdraw(name: string, bin: string, out: string?, held: mut {string:string}, why: string,
                        report?: embed.Report)
  local function say(line: string)
    if report ~= nil then report.removed[#report.removed + 1] = line end
  end
  --- Removes `place`; where `key` is given, only a copy `held` names and whose bytes are the ones it wrote.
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

-- The build of [`embed.tree`], under the rebuild lock it takes.
local function build_tree(root: string, host?: boolean, under?: {string},
                          roots?: string, carried?: string, outcome?: importer.Outcome, out?: string,
                          report?: embed.Report, arch?: string): {string}?, string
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
  -- A projection a build that stopped in the middle left behind is no one's.
  local _, _ = Fs.remove(project .. ".partial")
  local paths = under or {}
  local scope, scope_trouble = staged_programs(handle, paths)
  if scope == nil then
    local _, _ = work.close(handle)
    return nil, scope_trouble
  end
  local held = manifest_read(root)
  -- A copy the user has removed is no longer one to remember, or every later build would say it is not ours.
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
  --- Withdraws the executable of each program in `scope` but those `except` names.
  local function withdraw_all(why: string, except?: {string:boolean})
    for _, program in ipairs(scope) do
      local name = name_of(program.path)
      if name ~= nil and (except == nil or except[name] ~= true) then
        withdraw(name, bin, out, held, why, report)
      end
    end
    manifest_write(root, held)
  end
  -- The new checker reads the project in this process.
  local tool = GrammarMode.tool(Store.meta("compiler") or "")
  local asked: importer.Outcome = outcome or { refused = false }
  local result, compile_trouble = importer.compile(handle, tool, false, shared_compiles.for_build(), nil, nil, asked)
  if result == nil then
    local _, _ = work.record(handle, clock.elapsed_ms(started), staged, 0, 0, "FAIL")
    local _, _ = work.close(handle)
    -- The whole tree refused (a cycle, say): no program of it stands. Any other failure says nothing of them.
    if asked.refused then withdraw_all("the tree did not compile", nil) end
    return nil, compile_trouble
  end
  local refusal = ""
  if report ~= nil then report.refusal = "" end
  --- The failure `trouble`, with the refusal named before it where there is one that the report does not carry.
  local function answer(trouble: string): string
    if refusal ~= "" and report == nil then return refusal .. "\n" .. trouble end
    return trouble
  end
  -- A compile with the new checker goes on past a module it refuses, to name them all. A program whose requires all
  -- compiled is made of the modules that did, read from a projection file of its own, so that `cosmic db` and
  -- `docs` go on reading from the last tree that compiled whole.
  local source = project
  if #result.refused > 0 then
    refusal = table.concat(result.refused, "\n")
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
  --- What the build returns once it made what it could.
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
      -- The first line of each diagnostic that holds the program out: its own, or those of the modules it rests on.
      local lines: mut {string} = {}
      for _, position in ipairs((result.refusal_roots or {})[program.file] or {}) do
        local message = result.refused[position]
        if message ~= nil then lines[#lines + 1] = message:match("^[^\n]*") or message end
      end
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
      return nil, answer("no cmd/<name>/main.tl under " .. path)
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
  --- Gives up on the program `name` and those after it, whose builds failed, and returns `trouble`.
  local function failed(name: string, trouble: string): {string}?, string
    local kept: mut {string:boolean} = {}
    for _, built in ipairs(names) do
      kept[built] = true
    end
    tidy()
    withdraw_all("the build of " .. name .. " failed", kept)
    return nil, answer(trouble)
  end
  for _, main in ipairs(mains) do
    local name = name_of(main)
    if name == nil then
      return failed(main, main .. " is not a cmd/<name>/main.tl")
    end
    local database, database_trouble = embed.database(source, main, roots)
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
        return failed(name, "--out " .. out .. " cannot be created: " .. tostring(out_trouble))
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

--- Builds the tree at `root` and writes `bin/<name>` in its build
--- directory ([`build.paths`]) for every `cmd/<name>/main.tl` it holds: a
--- portable program, or with `host` a host program -- this binary's own
--- core with the program's database appended, which the kernel runs
--- directly, with no launcher, only where this core runs. Returns the
--- names written, none for a tree with no `cmd/`.
---
--- A module the checker refuses, a test among them, or one that breaks a
--- position rule or declares a `global`, does not stop the programs whose own
--- requires compile: they are written, and `report` carries the refusals. A
--- caller that gives no `report` gets nil and the refusals once the
--- programs that could be are written, so a refusal is never passed over.
--- What stops the whole tree, for no one module is the culprit, writes no
--- program: an import cycle, a `global` of a declaration file, a source the
--- tool cannot read.
---
--- A program that is not written because it was refused, or because its own
--- build failed, has the executable of an earlier build removed from `bin/`
--- and the copy this build wrote in `out`; a failure of the environment
--- (the tool lacks a core, the build directory cannot be made, the tree cannot
--- be staged) removes nothing, for it says nothing of the programs. Where a
--- refusal and such a failure meet, the result is the failure, with the refusal
--- named in its text.
--- @param under paths relative to `root` that narrow it to the programs
---   whose `main.tl` is under one; each must hold one. None, or nil, is
---   every program
--- @param roots the roots its executables trust by default, as
---   `cosmic build --roots` names them ([`embed.database`]); nil records
---   none, which is "minimal"
--- @param carried the `built_from` the tool carries, as [`tree.standing`] takes it
--- @param outcome set to `refused` where the whole tree is refused and nothing was written
--- @param out a directory, made when the first executable is written to it, to which each executable is also
---   written under its name
--- @param report filled with the refusals, the programs not made and the executables removed
--- @param arch with `host`, the system whose core the host programs carry ([`embed.arch_core`]) instead of this one's
function embed.tree(root: string, host?: boolean, under?: {string},
                    roots?: string, carried?: string, outcome?: importer.Outcome, out?: string,
                    report?: embed.Report, arch?: string): {string}?, string
  -- One build of a tree at a time: two would share `cosmic.db.partial` and the `--out` manifest, and one could
  -- remove what the other reads. A holder that has the lock already (`cosmic test`, a rebuild) goes on under it.
  local took, lock_trouble = rebuild_lock.hold(root, "write", "build")
  if took == nil then return nil, lock_trouble end
  local names, trouble = build_tree(root, host, under, roots, carried, outcome, out, report, arch)
  if took then rebuild_lock.release() end
  if names == nil then return nil, trouble end
  return names, ""
end

--- The directory `--out` names, as an absolute path under `root` when it is relative; or nil and why it will not do: a
--- path that is a file, or one below a file, so that it could never be made. It is not made here: the build makes it
--- when it first writes an executable to it, so that a build that writes none leaves no empty directory.
local function out_directory(root: string, given: string): string?, string
  local path = if given:sub(1, 1) == "/" then given else root .. "/" .. given end
  path = path:gsub("/+$", "")
  if path == "" then path = "/" end
  -- The nearest part of the path that exists decides: a directory, it can hold the rest; anything else cannot.
  local near = path
  while true do
    local there_status, there_trouble = Fs.status(near)
    if there_status == nil then return nil, "--out " .. given .. ": " .. tostring(there_trouble) end
    local there = there_status.exists
    if there then break end
    local parent = near:match("^(.*)/[^/]+$")
    if parent == nil or parent == "" then near = "/" else near = parent end
    if near == "/" then break end
  end
  local directory_status, _ = Fs.status(near)
  local directory = directory_status ~= nil and directory_status.is_dir
  if directory ~= true then
    if near == path then
      return nil, "--out " .. given .. " is not a directory: it takes the directory to write the executables to"
    end
    return nil, "--out " .. given .. " cannot be created: " .. near .. " is not a directory"
  end
  return path, ""
end

--- The tool of cosmic's own tree at `root`, as a boot or a rebuild last wrote it in the tree's build directory
--- ([`build.paths`]): its path, once it is also written to `out/cosmic` where `out` is given. That copy is in no
--- checkout's build directory, so it is held to no tree ([`tree.own_tool`]): it runs a project as a release does,
--- with the cores the tool carries. Nil and why where there is no tool or the copy cannot be written.
--- @param out a directory, made if missing, to write the copy to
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
      return nil, "--out " .. out .. " cannot be created: " .. tostring(made_trouble)
    end
    local copied, copy_trouble = Fs.write(out .. "/cosmic", program, 0x1ed)
    if not copied then return nil, tostring(copy_trouble) end
  end
  return tool, ""
end

--- `cosmic build [--out dir]` in cosmic's own tree, whose one program is the tool itself: prints the tool's path
--- once the tool is as new as the tree, a stale one having rebuilt itself and run the line again
--- ([`reboot.stale_exit`]). A boot chose which cores the tool carries, so `--host`, `--roots` and paths, which
--- choose among a project's programs and how each is made, are refused.
local function run_own(argv: {string}, root: string, parsed: Flags.Parsed, out: string?, started: integer): integer
  if parsed.set["--host"] == true or parsed.values["--arch"] ~= nil or parsed.values["--roots"] ~= nil or
      #parsed.words > 0 then
    log:complain("build: this is cosmic's own tree, whose program is the tool bin/zig build boot builds: " ..
        "it takes --out alone")
    return 2
  end
  local code = require("build.reboot").stale_exit(argv, false, root)
  if code ~= nil then return code end
  local tool, trouble = embed.tree_tool(root, out)
  if tool == nil then
    log:complain("build: " .. trouble)
    return 1
  end
  log:say(tool)
  -- What the running tool carries is what the file holds: the file is the tool that runs.
  local prefix, _ = artifact.trusted_prefix()
  local cores = if prefix ~= nil and artifact.host_only(prefix) then
    " (this host's core alone: bin/zig build boot -Dboot-cores=all builds every core)" else "" end
  local _, _ = logger.summary("build", tool .. cores .. (if out ~= nil then " and " .. out .. "/cosmic" else "" end) ..
      ", " .. clock.took(started))
  return 0
end

--- `cosmic build --host --from program --out dir`: the native form of a program already built, of either
--- kind: this tool's core and the program's database, written to `dir/<name of program>`. Needs no tree.
--- @param from the program's path
--- @param out the directory to write it to
local function run_from(from: string, out: string, started: integer, arch?: string): integer
  local target = out .. "/" .. (from:match("([^/]+)$") or from)
  -- Never write over the program being read: by name, through a link, or as the same file by another name.
  local source = Fs.stat(from)
  local there = Fs.stat(target)
  if source ~= nil and there ~= nil and source.dev == there.dev and source.ino == there.ino then
    log:complain("build: --out " .. out .. " would overwrite " .. from .. ": write to another directory")
    return 2
  end
  local bytes, read_trouble = Fs.read(from)
  if bytes == nil then
    log:complain("build: --from " .. from .. ": " .. tostring(read_trouble))
    return 1
  end
  local parts, split_trouble = artifact.split(bytes)
  if parts == nil then
    log:complain("build: --from " .. from .. ": " .. split_trouble)
    return 1
  end
  local core, core_trouble: raw_store.Core?, string
  if arch ~= nil then
    core, core_trouble = embed.arch_core(arch)
  else
    core, core_trouble = artifact.trusted_core()
  end
  if core == nil then
    log:complain("build: " .. core_trouble)
    return 1
  end
  local program, program_trouble = artifact.host_program(core, parts.database)
  if program == nil then
    log:complain("build: " .. program_trouble)
    return 1
  end
  local made, made_trouble = Fs.mkdirs(out)
  if not made then
    log:complain("build: --out " .. out .. " cannot be created: " .. tostring(made_trouble))
    return 1
  end
  local written, write_trouble = Fs.write(target, program, 0x1ed)
  if not written then
    log:complain("build: " .. tostring(write_trouble))
    return 1
  end
  log:say(target)
  local _, _ = logger.summary("build", target .. " (" .. (arch or "host") .. ", from " .. from .. "), " .. clock.took(started))
  return 0
end

--- `cosmic build [--host] [--roots minimal|mozilla] [--out dir] [path...]`: the tree in the working directory,
--- and its executables in its build directory's `bin/` -- only those whose `main.tl` is
--- under one of the paths, when there are any -- and in `dir` when it is given. Prints each executable it
--- wrote on stdout, a path per line, for a caller to run; its summary on
--- stderr names them again, or says why nothing was written. A file the checker refuses, a test
--- among them, does not keep the programs that do not need it from being written: they are, the
--- refusals and the programs not made are named, the earlier executable of each such program is removed
--- (it would run old code), and the exit status is [`exit_status.uncompiled`]. In cosmic's own tree it prints
--- the tool ([`run_own`]).
--- @param at the tree's root, the working directory by default
--- @param carried the `built_from` the tool carries, as [`tree.standing`] takes it
function embed.run(argv: {string}, at?: string, carried?: string): integer
  local started = Clock.monotonic_ns()
  local parsed, parse_trouble = Flags.parse(argv, 2, assert(Verb.spec))
  if parsed == nil then
    log:complain("build: " .. parse_trouble)
    return 2
  end
  local arch = parsed.values["--arch"]
  local host = parsed.set["--host"] == true or arch ~= nil
  local roots = parsed.values["--roots"]
  if roots ~= nil and roots ~= "minimal" and roots ~= "mozilla" then
    log:complain("build: --roots takes minimal or mozilla, not " .. roots:sub(1, 40))
    return 2
  end
  local from = parsed.values["--from"]
  if from ~= nil then
    local given_out = parsed.values["--out"]
    if not host or #parsed.words > 0 or roots ~= nil or given_out == nil then
      log:complain("build: --from takes --host (or --arch) and --out, and no --roots or path")
      return 2
    end
    local out_root, out_root_trouble = Fs.absolute(at or ".")
    if out_root == nil then
      log:complain("build: " .. tostring(out_root_trouble))
      return 1
    end
    local out_dir, out_trouble = out_directory(out_root, given_out)
    if out_dir == nil then
      log:complain("build: " .. out_trouble)
      return 2
    end
    return run_from(from, out_dir, started, arch)
  end
  local root, root_trouble = Fs.absolute(at or ".")
  if root == nil then
    log:complain("build: " .. tostring(root_trouble))
    return 1
  end
  local out: string? = nil
  local given = parsed.values["--out"]
  if given ~= nil then
    local directory, directory_trouble = out_directory(root, given)
    if directory == nil then
      log:complain("build: " .. directory_trouble)
      return 2
    end
    out = directory
  end
  local standing, standing_trouble = tree.standing(root, carried)
  if standing == nil then
    log:complain("build: " .. standing_trouble)
    return 1
  end
  if standing.own then return run_own(argv, root, parsed, out, started) end
  local outcome: importer.Outcome = { refused = false }
  local report: embed.Report = { unbuilt = {}, removed = {}, refusal = "" }
  local names, trouble = embed.tree(root, host, narrow.paths(root, parsed.words), roots, carried, outcome, out,
    report, arch)
  -- The refusals are named whatever else happens; a failure to read, stage or write is 1 and outranks them
  -- ([`exit_status.uncompiled`] is for a run that failed only because a file did not compile).
  local refused = report.refusal ~= ""
  if names == nil and report.host_only == true then
    -- Nothing is held here: the build has let go of the tree's lock and its database, and what it compiled is kept
    -- for the run the boot enters.
    local booted = embed.portable.every_core(argv)
    if booted ~= nil then
      log:complain(booted)
      return 3
    end
  end
  if names == nil then
    log:complain("build: " .. trouble)
    if refused then log:complain(report.refusal) end
    for _, line in ipairs(report.unbuilt) do
      log:complain(line)
    end
    for _, line in ipairs(report.removed) do
      log:complain(line)
    end
    return if outcome.refused and not refused then exit_status.uncompiled else 1 end
  end
  if refused then log:complain(report.refusal) end
  for _, line in ipairs(report.unbuilt) do
    log:complain(line)
  end
  for _, line in ipairs(report.removed) do
    log:complain(line)
  end
  local outputs: mut {string} = {}
  local bin = build_paths.resolve(root).bin
  for _, name in ipairs(names) do
    log:say(bin .. "/" .. name)
    outputs[#outputs + 1] = bin .. "/" .. name .. (if arch ~= nil then " (" .. arch .. ")" elseif host then " (host)" else "" end) ..
      (if out ~= nil then " and " .. out .. "/" .. name else "" end)
  end
  if refused then
    -- A failed run has no `build: ` summary ([`verb_spec.Spec`]'s `summarizes_failure`); it says what it wrote.
    log:complain("build: not every file compiled: wrote " .. (if #outputs > 0 then table.concat(outputs, ", ") else "no executable" end) ..
        (if #report.unbuilt > 0 then ", and held out " .. tostring(#report.unbuilt) .. " program(s)" else "" end) ..
        ", " .. clock.took(started))
    return exit_status.uncompiled
  end
  local wrote = if #outputs > 0 then table.concat(outputs, ", ") else
    "no executable: no cmd/<name>/main.tl in the tree" end
  local _, _ = logger.summary("build", wrote .. ", " .. clock.took(started))
  return 0
end

--- The `build` verb as [`cmd/cosmic/verb_list.tl`] lists it.
embed.spec = {
  name = "build",
  guide = "none: builds a program for shipping, which doc/guides/internal/portable-runtime.md covers; the quickstart does not",
  tests = { "build.embed_test", "cmd.cosmic.embed_tool_test", "cmd.cosmic.embed_portable_tool_test" },
  run = function(argv: {string}): integer return embed.run(argv) end,
  bare = false,
  takes = "the files or directories to act on",
}

return embed
