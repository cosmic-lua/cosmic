--- The databases `require` reads its modules from, for test and build
--- tooling: attach a project's database, and read a module's compiled
--- bytes, its source, its imports, or the binary's own tables. An
--- ordinary program has no use for it.

-- The raw module behind this one lives under `internal.cosmic.`, a reserved namespace that never satisfies an
-- ordinary `require`. `require` caches results by name, so a value that must be checked on every access cannot be
-- cached there; otherwise the first caller's access would decide for every caller after it. Instead, the searcher
-- hands the raw module here directly as the second argument `require` passes a loader. That argument is present only
-- because this module was loaded, trusted, from the binary's own tree. Boot mode, before any such check exists, falls
-- back to requiring it by name, which only boot's own preload resolves.

local type raw_store = require("internal.cosmic.store")
local Array = require("cosmic.array")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Sqlite = require("cosmic.sqlite")
local layout = require("internal.cosmic.artifact_layout")
local LibraryNames = require("internal.cosmic.library_names")
local StampRows = require("internal.cosmic.stamp_rows")
local StartFiles = require("internal.cosmic.start_files")

local extra: any = select(2, ...) -- checked: any_use
local store: raw_store
if type(extra) == "table" then
  store = extra as raw_store -- checked: cast_refused
else
  store = require("internal.cosmic.store")
end

--- What a query of the binary's database returned, treated as a read of one module ([`raw_store`]'s `observed_as`).
local record Read
  rows: {Sqlite.Row}?
  trouble: string
end

local record Store
  --- The commit a program was built from, as `cosmic build --stamp`
  --- recorded it ([`Store.stamp`]).
  record Stamp
    --- The commit: 40 lowercase hex digits.
    commit: string
    --- The UTC day of the commit's committer date, `YYYYMMDD`.
    day: string
    --- Whether a file under the project differed from the commit, or
    --- was in neither the commit nor .gitignore, when it was built.
    modified: boolean
    --- `YYYYMMDD-<commit>`, with `+modified` after where `modified`: how
    --- cosmic names a release.
    version: string
  end

  --- How [`Store.closure`] follows requires.
  record ClosureOptions
    --- Follows the requires a module makes only to name types
    --- (`local type t = require("x")`, which Teal erases) as well. Off by
    --- default: a program that runs never loads such a module.
    types?: boolean
  end

  --- What [`Store.seal`] is told beyond the modules to carry.
  record SealOptions
    --- The module the sealed program runs, recorded as the database's
    --- `main`. It must be one of the sealed names. Without it the database
    --- names no main.
    main?: string
    --- A module the store does not hold, carried as well and recorded as
    --- the database's `main` (so `main` is left out): a script compiled
    --- this run. Its name is none of the sealed names.
    extra?: Store.Extra
    --- Required, and `true`, with `extra`: the bytecode of `extra` is
    --- loaded as given, which nothing checks. See [`Store.attach`].
    unchecked_bytecode?: boolean
    --- Whether to carry the data the sealed names call for: the time zones
    --- for [`cosmic.time`], the CA roots for [`cosmic.http`] and
    --- [`cosmic.tls`], and the files of [`cosmic.web.htmx`]. True by default; `false` leaves them out,
    --- for a program that requires those modules but never reads the data
    --- (a time zone by name, a TLS peer's roots, a served file). The
    --- closure of [`cosmic.net`] holds what reads the roots too, so a
    --- program that dials no TLS peer saves about 330 KB with `false`.
    data?: boolean
  end

  --- What [`Store.attach`] is told beyond the path.
  record AttachOptions
    --- Required, and `true`: the database's bytecode is loaded as given.
    unchecked_bytecode: boolean
  end

  --- A file the binary carries for [`cosmic.web`] to serve, from [`Store.web_asset`].
  record WebAsset
    --- The file's bytes.
    data: string
    --- Their SHA-256, in lower case hexadecimal.
    sha256: string
    --- Their SHA-384 in base64: the value after `sha384-` in an `integrity` attribute.
    sha384: string
    --- The version of the library the file belongs to.
    version: string
  end

  --- A module's file and its text, from [`Store.module_source`].
  record Source
    --- The file, by its path from the root of the tree it was built in.
    file: string
    --- The file's Teal.
    text: string
  end

  --- A module passed to [`Store.seal`] instead of found in the store. It holds the same fields as a store row: the
  --- compiled chunk and its source.
  record Extra
    --- The module's name, which a `require` of it asks for.
    name: string
    --- The chunk `string.dump` writes and the core loads for the name. It returns the module's value, or a function
    --- for a main. [`Store.seal`] stores it as it is.
    bytecode: string
    --- The text the chunk was compiled from, which an error's line is
    --- read from.
    source: string
    --- The modules this module requires by literal name. Entries that are among the sealed names are kept, like the
    --- `imports` rows of other modules.
    requires: {string}
  end
end

--- Opens a projected module database and searches it ahead of every other.
---
--- The store loads the database's modules as the bytecode it holds, without checking it. Lua has no bytecode
--- verifier, so bytecode that lies about its own types runs as the program the user chose to run.
--- `opts.unchecked_bytecode` must be `true`, or [`Store.attach`] raises naming it, so each caller acknowledges it. A
--- project build refuses an attach without that literal option, and refuses [`Store.attach`] used as a value. That
--- gate applies only to checked code. Unchecked code can still call [`Store.attach`] directly.
function Store.attach(path: string, opts?: Store.AttachOptions): (true) | (nil, Failure)
  if opts == nil or opts.unchecked_bytecode ~= true then
    error("store: attach: the database's bytecode is loaded unchecked; " ..
        "pass unchecked_bytecode = true in the options to say so", 2)
  end
  local ok, trouble = store.attach(path)
  if not ok then return nil, Failure.new(path .. ": " .. trouble) end
  return true
end

--- Returns a module's compiled bytes, as written by `string.dump`, for a caller that must load the chunk in its own
--- environment. Returns nil and a Failure if no such module exists. A database stores the bytes raw, or deflated if
--- an older build wrote it. This function always returns them inflated.
function Store.bytecode(name: string): (string) | (nil, Failure)
  local value, why = store.bytecode(name)
  if value == nil then return nil, Failure.new(why) end
  return value
end

--- Returns one entry from the meta table, where a build records what it decided, or nil if no database holds `key`.
--- Raises if the store withholds `key`. A test's store lists the rows it leaves out in its `withheld_meta` row, one
--- key per line. Reading a withheld key raises instead of returning nil, so a caller does not mistake it for a
--- missing row.
function Store.meta(key: string): string?
  local withheld = store.meta("withheld_meta")
  if withheld ~= nil and key ~= "withheld_meta" then
    for name in withheld:gmatch("[^\n]+") do
      if name == key then
        error("meta " .. key .. " is withheld from this test's store: a module that reads it " ..
            "is declared in internal/build/key_parts.tl's meta_readers", 2)
      end
    end
  end
  return store.meta(key)
end

--- Returns the Teal source of a module or declaration from the binary's own database, and no other. A checker
--- building another tree uses this to type a `require` of this binary's modules. The source is stored deflated and
--- inflated here. Returns nil and a Failure if the row does not exist, carries no source ([`Store.withheld`]), or
--- fails to inflate.
function Store.source(name: string): (string) | (nil, Failure)
  local value, why = store.source(name)
  if value == nil then return nil, Failure.new(why) end
  return value
end

--- Returns the store's connections in search order, each as a handle for [`cosmic.sqlite`].
local function borrowed(): {Sqlite.Handle}
  local out: mut {Sqlite.Handle} = {}
  for index, connection in ipairs(store.databases()) do
    out[index] = Sqlite.borrowed(connection)
  end
  return out
end

--- Returns the reason [`Store.source`] gave no text for `name` when the binary's database holds its row without
--- source (such as a test's pure store). Returns `false` if the database holds the source, has no row for `name`, or
--- does not exist. This distinguishes a withheld module from an absent one, since [`Store.source`] fails in both
--- cases. Returns nil and a Failure if the query fails.
function Store.withheld(name: string): (string | false) | (nil, Failure)
  local databases = borrowed()
  local binary = databases[#databases]
  if binary == nil then return false end -- a boot carries none, so holds nothing withheld
  local read = store.observed_as({ name }, function(): Read
    local rows, trouble = binary:rows(
      "SELECT 1 FROM decls WHERE path = ?1 AND length(source) = 0 UNION ALL " ..
        "SELECT 1 FROM modules WHERE path = ?1 AND length(source) = 0",
      { { text = name } })
    return { rows = rows, trouble = tostring(trouble) }
  end)
  local rows = read.rows
  if rows == nil then return nil, Failure.new("withheld: " .. read.trouble) end
  if #rows == 0 then return false end
  local source, why = store.source(name)
  if source ~= nil then return false end
  return why
end

--- Returns whether the binary's database holds a module or declaration named `name`, with or without its source.
--- Returns false if no row matches (the case where [`Store.source`] fails because the name is absent) or if the
--- binary carries no database (a boot). Returns nil and a Failure if the query fails.
function Store.holds(name: string): (boolean) | (nil, Failure)
  local databases = borrowed()
  local binary = databases[#databases]
  if binary == nil then return false end
  local read = store.observed_as({ name }, function(): Read
    local rows, trouble = binary:rows(
      "SELECT 1 FROM decls WHERE path = ?1 UNION ALL SELECT 1 FROM modules WHERE path = ?1", { { text = name } })
    return { rows = rows, trouble = tostring(trouble) }
  end)
  local rows = read.rows
  if rows == nil then return nil, Failure.new("holds: " .. read.trouble) end
  return #rows > 0
end

--- Returns true if no database in the store records a `boot_hash`. This is true during a boot (whose code comes from
--- the tree), in a test's closure store, and in any program whose database was not built as a tool.
function Store.booting(): boolean
  return Store.meta("boot_hash") == nil
end

--- Returns whether the binary's database carries stamps of its own rows, where its `stamp_of` row is the digest of
--- the rows those stamps depend on. Returns false if it carries no stamps or has no database (a boot).
---
--- Computing the digest reads every module's source hash, but a test running this program is told it read no modules
--- ([`Store.stub`] records a read by name). This relies on a build invariant: the build writes the stamps together
--- with the rows they digest, so the result is the same regardless of module contents. A stamp read after this check
--- stands for the modules it covers. A stamp of every module reports that through [`Store.reads`].
function Store.stamped(): boolean
  local databases = borrowed()
  local binary = databases[#databases]
  if binary == nil then return false end
  return store.observed_as({}, function(): boolean
    local of, _ = binary:rows("SELECT value FROM meta WHERE key = ?1", { { text = StampRows.of } })
    local of_row = if of ~= nil then of[1] else nil end
    if of_row == nil then return false end
    local bound_to = of_row:as_text(1)
    if bound_to == "" then return false end
    local content, _ = binary:rows(StampRows.content)
    local content_row = if content ~= nil then content[1] else nil end
    return content_row ~= nil and content_row:text(1) == bound_to
  end)
end

--- Records module reads for a test that started this process, when the program reads a value that stands for modules
--- (such as a stamp of their rows) that the store cannot observe directly. Pass the module `names`, and optionally
--- `every` to explain why all modules were read. This only adds to the recorded reads, so the test reruns when any
--- listed module changes.
function Store.reads(names: {string}, every?: string)
  store.observe(names)
  if every ~= nil then store.observe_all(every) end
end

--- Returns the stub the binary carries for the standard-library module `name`, which the checker reads in place of
--- source when no declaration exists for `name`. Returns false if no such stub exists or if the binary carries no
--- database (a boot). Recorded as a read of `name` alone. Returns nil and a Failure if the query fails.
function Store.stub(name: string): (string | false) | (nil, Failure)
  local databases = borrowed()
  local binary = databases[#databases]
  if binary == nil then return false end
  local read = store.observed_as({ name }, function(): Read
    local rows, trouble = binary:rows(
      "SELECT inflate(source) FROM stubs WHERE path = ?1 AND path NOT IN (SELECT path FROM decls)", { { text = name } })
    return { rows = rows, trouble = tostring(trouble) }
  end)
  local rows = read.rows
  if rows == nil then return nil, Failure.new("stub: " .. read.trouble) end
  local row = rows[1]
  if row == nil then return false end
  return row:bytes(1)
end

--- Returns the sorted module names that `name` requires according to the binary's own `imports` table, or an empty
--- list if no row exists. Returns nil and a Failure if the query fails. This walks the binary's module graph without
--- a handle on every module's rows (`databases`).
function Store.requires(name: string): ({string}) | (nil, Failure)
  local value, why = store.requires(name)
  if value == nil then return nil, Failure.new(why) end
  return value
end

--- Returns every database `require` searches, in search order. A project's own database comes ahead of the binary's,
--- which is always last. Each handle is read through [`cosmic.sqlite`] and never closed. Verbs that inspect the
--- shipped tables (`docs`, `uses`, `catalog`) query these handles.
function Store.databases(): {Sqlite.Handle}
  return borrowed()
end

--- Returns the file path and Teal source of `name` from the first database in search order that holds it with source.
--- [`Errors.position`] reads this source to show an uncaught error's line. Returns nil if no database holds `name`
--- with source.
function Store.module_source(name: string): Store.Source?
  local found = store.observed_as({ name }, function(): {Store.Source}
    for _, handle in ipairs(borrowed()) do
      local rows, _ = handle:rows(
        "SELECT ifnull(file, path), inflate(source) FROM main.modules WHERE path = ?1 AND length(source) > 0",
        { { text = name } })
      local row = if rows ~= nil then rows[1] else nil end
      if row ~= nil then
        return { { file = row:text(1), text = row:bytes(2) } }
      end
    end
    return {}
  end)
  return found[1]
end

--- Returns the TZif file (RFC 8536) for the IANA time zone `name` from the binary's own tz database. These are the
--- only zone rules [`cosmic.time`] reads. Returns nil and a Failure if the zone is missing or the query fails. Use
--- [`zone_names`] to tell the two apart.
function Store.zoneinfo(name: string): (string) | (nil, Failure)
  local value, why = store.zoneinfo(name)
  if value == nil then return nil, Failure.new(why) end
  return value
end

--- Returns a browser-side library file (`htmx.min.js`, `htmx-ext-sse.min.js`) with its hashes and version from the
--- binary's own database, for [`cosmic.web`] to serve. Returns nil and a Failure if the file is missing or the query
--- fails.
function Store.web_asset(name: string): (Store.WebAsset) | (nil, Failure)
  local databases = borrowed()
  -- The binary's own database is always the last of them.
  local rows, trouble = Array.at(databases, #databases):rows(
    "SELECT data, sha256, sha384, version FROM web_assets WHERE name = ?1",
    { { text = name } })
  if rows == nil then return nil, Failure.new(tostring(trouble)) end
  local row = rows[1]
  if row == nil then
    return nil, Failure.new("the binary carries no web asset " .. name)
  end
  return { data = row:bytes(1),
    sha256 = row:text(2), sha384 = row:text(3), version = row:text(4) }
end

--- Returns every time zone name in the binary's own database as a set, or nil and a Failure if the query fails.
function Store.zone_names(): ({string:boolean}) | (nil, Failure)
  local names, why = store.zone_names()
  if names == nil then return nil, Failure.new(why) end
  return names
end

--- Returns the file paths the runtime holds open for the store, and no others. For each file-backed database from
--- [`Store.databases`], this includes the database file, its write-ahead log (`-wal`), and its shared-memory file
--- (`-shm`), which SQLite opens beside it whether or not they exist yet. [`Sandbox.restrict`] grants these paths on
--- macOS, where Seatbelt checks a path at every open.
function Store.paths(): {string}
  return store.paths()
end

--- Returns the commit this program was built from, as recorded in its database by `cosmic build --stamp`
--- (`cosmic help build`). Returns nil for a program built without `--stamp`, or for code running from source, `-e`,
--- or a test. A program that wants a label for an unstamped build, such as `unstamped`, supplies it itself.
---
---     local stamp = Store.stamp()
---     print(if stamp ~= nil then stamp.version else "unstamped" end)
--- @entry a program built with `cosmic build --stamp` calls it to name its version
function Store.stamp(): Store.Stamp?
  -- core/store.c reads this row from the program's own database alone: one searched ahead of it names no commit.
  local value = store.meta("commit_stamp")
  if value == nil then return nil end
  local day, commit, rest = value:match("^(%d%d%d%d%d%d%d%d)%-(%x+)(.*)$")
  if day == nil or commit == nil or #commit ~= 40 or (rest ~= "" and rest ~= "+modified") then
    error("this program's commit_stamp row is no YYYYMMDD-<commit>[+modified]: " .. value)
  end
  return { commit = commit, day = day, modified = rest == "+modified", version = value }
end

--- Returns the database bytes this program carries, as written by [`Store.seal`]. Pass these bytes to
--- [`Store.host_program`] so a portable program can build a native one of itself. Returns nil and a Failure for a
--- bare core started on a database, which carries no database of its own.
---
---     local program = assert(Store.host_program(assert(Store.own_database())))
---     assert(Fs.write("self-host", program, tonumber("755", 8)))
function Store.own_database(): (string) | (nil, Failure)
  local database, trouble = store.trusted_database()
  if database == nil then return nil, Failure.new(trouble) end
  return database
end

--- Returns a program combining the running core and `database`, as bytes, laid out like `cosmic build --host`. The
--- core comes first, which the kernel runs directly with no launcher or shell, followed by the database it runs (its
--- `main`). It runs only where this core runs. Write it with [`Fs.write`] and mode 0755 to run it. In a web page,
--- where the core is not a file, the program is `database` alone. `database` must be a SQLite database's bytes, as
--- [`Store.seal`] writes them. Returns nil and a Failure if `database` is not a SQLite database, or if this process
--- has no artifact of its own to take its core from (a bare core started on a database).
---
--- The program's modules run as the binary's own, trusted and with raw bindings included, whatever their names. Make
--- a program only from a database the user chose to run, as [`Store.seal`] says of what it seals.
---
---     local names = Store.closure({ "hello" })
---     assert(Store.seal(names, "hello.db", { main = "hello" }))
---     local program = assert(Store.host_program(assert(Fs.read("hello.db"))))
---     assert(Fs.write("hello", program, tonumber("755", 8)))
function Store.host_program(database: string): (string) | (nil, Failure)
  local core, trouble = store.trusted_core()
  if core == nil then return nil, Failure.new("no core to make a program of: " .. trouble) end
  -- The core of a web page is no file, and runs a database as its program.
  if core.bytes == "" and database:sub(1, #layout.sqlite_header) == layout.sqlite_header then
    return database
  end
  local program, layout_trouble = layout.host_program(core, database, Hash.sha256)
  if program == nil then return nil, Failure.new(layout_trouble) end
  return program
end

--- Calls `fn` while searching only the binary's own database, as if no other database were attached. This applies to
--- `require`, `meta`, `source`, and `databases`. When `fn` returns or raises, every other database is restored to its
--- place. Nothing can be attached while `fn` runs.
function Store.alone(fn: function())
  store.alone(fn)
end

local type Handle = Sqlite.Handle

local function text(value: string): Sqlite.Value
  return { text = value }
end

--- Returns whether the searcher resolves `name` from the binary's own database ahead of any other. This holds for
--- everything under `cosmic.*` and `internal.cosmic.*`, and for each wrapper of a raw binding. Only the searcher
--- knows the wrappers, because it hands a wrapper a second value when it loads it. Assumes the store's searcher is
--- the last entry of `package.searchers`, where the core installs it.
local function reserved(name: string): boolean
  if LibraryNames.has(name) then
    return true
  end
  -- Only the binary's own tree has wrappers. Calling the searcher loads the returned chunk, so skip other names.
  if name:sub(1, 15) ~= "internal.build." then
    return false
  end
  local search = Array.at(package.searchers, #package.searchers)
  local _, raw = search(name)
  return raw is table
end

--- Returns the database whose row for `name` the search order finds. Returns nil and an error message if no database
--- holds `name` or if a query fails.
local function locate(name: string, required?: string): Handle?, string
  local databases = Store.databases()
  local count = #databases
  local binary_first = reserved(name)
  for step = 1, count do
    -- `step` runs 1 to `count`, so either index is one of the databases.
    local db = Array.at(databases, if binary_first then count + 1 - step else step end)
    local rows, trouble = db:rows(
      "SELECT 1 FROM modules WHERE path = ?1", { text(name) })
    if rows == nil then
      return nil, tostring(trouble)
    end
    if #rows > 0 then
      return db, ""
    end
  end
  return nil, "no module of that name in the store" ..
    (if required ~= nil then ", required by " .. required else "" end)
end

--- Calls [`locate`] and raises if it fails. A name no database holds is an invalid argument. The error names `name`
--- and who `required` it.
local function located(name: string, required?: string): Handle
  local db, trouble = locate(name, required)
  if db == nil then
    error("store: " .. name .. ": " .. trouble, 3)
  end
  return db
end

--- Returns the names `name` requires according to `db`'s `imports` rows. When `types` is false, drops an edge if the
--- importer's bytecode lacks the required name as a string constant (what Teal leaves of a type-only require). This
--- matches the `erased` rule in internal/build/test_key.tl, so a sealed program holds the same modules its tests ran
--- against. Keep the two in step.
local function requires_of(db: Handle, name: string, types: boolean): {string}
  local read = store.observed_as({ name }, function(): Read
    local rows, trouble = db:rows(
      "SELECT i.requires FROM imports i WHERE i.path = ?1 AND (?2 = 1 OR " ..
        "NOT EXISTS (SELECT 1 FROM modules m WHERE m.path = i.path AND " ..
        "m.kind IN ('module', 'main') AND " ..
        "instr(chunk(m.bytecode), CAST(i.requires AS BLOB)) = 0)) ORDER BY i.requires",
      { text(name), { integer = if types then 1 else 0 end } })
    return { rows = rows, trouble = tostring(trouble) }
  end)
  local rows = read.rows
  if rows == nil then
    error("store: " .. name .. ": " .. read.trouble, 3)
  end
  local out: mut {string} = {}
  for index, row in ipairs(rows) do
    out[index] = row:text(1)
  end
  return out
end

--- Returns every module in `roots` and every module they require, directly or indirectly, sorted. Reads each module's
--- `imports` rows from the database the search order finds it in ([`Store.databases`], so a test declares `store`).
---
--- Omits `local type` requires unless `opts.types` is true, because Teal erases them and the program never loads
--- them. Because `imports` rows do not mark them, a require is treated as erased when the importer's bytecode does
--- not contain the name (the rule the test runner's closures follow). If the name also appears as a string constant
--- in that bytecode, the edge is followed.
---
--- Only `imports` rows count as edges, and they hold only literal names passed to `require` and
--- `pcall(require, ...)`. A name computed at run time is not an edge. The build refuses one (`computed_require`), and
--- a program that gets one past the build fails when it runs sealed.
---
--- Raises if no searched database holds a root or a module a root requires, naming the missing module.
---
---     local names = Store.closure({ "cosmic.json" })
---     print(#names, names[1])
function Store.closure(roots: {string}, opts?: Store.ClosureOptions): {string}
  local types = opts ~= nil and opts.types == true
  local seen: mut {string:boolean} = {}
  local names: mut {string} = {}
  local stack: mut {string} = {}
  local required_by: mut {integer: string} = {}
  for _, root in ipairs(roots) do
    stack[#stack + 1] = root
  end
  while true do
    local required = required_by[#stack]
    required_by[#stack] = nil
    local name = table.remove(stack)
    if name == nil then break end
    if seen[name] ~= true then
      seen[name] = true
      names[#names + 1] = name
      for _, next_name in ipairs(requires_of(located(name, required), name, types)) do
        stack[#stack + 1] = next_name
        required_by[#stack] = name
      end
    end
  end
  table.sort(names)
  return names
end

--- Copies every row `query` yields from `from` (bound to `values`) into `table_name` in `into`, preserving each
--- value's type. `columns` lists the destination columns in `query`'s order. Returns false and an error message if a
--- statement fails.
local function copy_rows(from: Handle, into: Handle, table_name: string,
                         columns: {string}, query: string,
                         values?: {Sqlite.Value}): boolean, string
  local rows, trouble = from:rows(query, values)
  if rows == nil then
    return false, table_name .. ": " .. tostring(trouble)
  end
  local slots: mut {string} = {}
  for index = 1, #columns do
    slots[index] = "?" .. tostring(index)
  end
  local insert = "INSERT OR IGNORE INTO " .. table_name .. " (" ..
    table.concat(columns, ", ") .. ") VALUES (" .. table.concat(slots, ", ") .. ")"
  for _, row in ipairs(rows) do
    local bound: mut {Sqlite.Value} = {}
    for index = 1, row:count() do
      bound[index] = row:value(index)
    end
    local ok, why = into:run(insert, bound)
    if not ok then
      return false, table_name .. ": " .. tostring(why)
    end
  end
  return true, ""
end

--- The tables of a program database as the core reads them (core/store.c):
---
--- - module rows and their requires
--- - every edge a type checker follows (which a project compile reads for imported standard-library modules)
--- - declaration sources (empty here; only a type checker reads them)
--- - fallback time zones and CA roots
--- - metadata recorded when writing
---
--- Their columns match internal/build/schema.tl, so a database written here and one written by the build return the
--- same rows for the same queries.
local seal_schema: {string} = {
  "PRAGMA page_size = 4096",
  "PRAGMA auto_vacuum = 0",
  "PRAGMA encoding = 'UTF-8'",
  "CREATE TABLE meta (key TEXT PRIMARY KEY, value BLOB) WITHOUT ROWID",
  [[CREATE TABLE modules (path TEXT PRIMARY KEY NOT NULL, file TEXT NOT NULL,
    kind TEXT NOT NULL, source_hash BLOB NOT NULL, key BLOB NOT NULL,
    bytecode BLOB NOT NULL, tests TEXT NOT NULL, source BLOB NOT NULL)]],
  [[CREATE TABLE imports (path TEXT NOT NULL, requires TEXT NOT NULL,
    PRIMARY KEY (path, requires)) WITHOUT ROWID]],
  [[CREATE TABLE decl_imports (path TEXT NOT NULL, requires TEXT NOT NULL,
    PRIMARY KEY (path, requires)) WITHOUT ROWID]],
  "CREATE TABLE decls (path TEXT PRIMARY KEY, source BLOB NOT NULL) WITHOUT ROWID",
  "CREATE TABLE zoneinfo (name TEXT PRIMARY KEY, data BLOB NOT NULL)",
  [[CREATE TABLE web_assets (name TEXT PRIMARY KEY NOT NULL, data BLOB NOT NULL,
    sha256 TEXT NOT NULL, sha384 TEXT NOT NULL, version TEXT NOT NULL) WITHOUT ROWID]],
  "CREATE TABLE ca_roots (sha256 BLOB NOT NULL, label TEXT NOT NULL, der BLOB NOT NULL, " ..
    "distrust_after TEXT NOT NULL)",
  "CREATE TABLE ca_revoked (kind TEXT NOT NULL, name BLOB NOT NULL, value BLOB NOT NULL)",
}

local module_columns <const> = { "path", "file", "kind", "source_hash", "key",
  "bytecode", "tests", "source" }

--- A row of the `meta` table a sealed program records.
local record MetaRow
  key: string
  value: string
end

--- Writes the database for `names` at `file` (see [`Store.seal`]), with the `identity` meta rows and `main`. Returns
--- false and an error message on failure.
local function write_database(names: {string}, file: string, main: string?,
                              identity: {MetaRow}, script: Store.Extra?,
                              data: boolean): boolean, string
  local binary = Store.databases()
  -- The binary's own database is always the last of them.
  local binary_db = Array.at(binary, #binary)
  local present: mut {string:boolean} = {}
  for _, name in ipairs(names) do
    present[name] = true
  end
  -- The file is read back at once and removed, so no write of it waits for the disk.
  local out, open_trouble = Sqlite.open(file, { writable = true, synchronous = "off" })
  if out == nil then
    return false, tostring(open_trouble)
  end
  local db: Handle = out
  local function fill(): boolean, string
    for _, statement in ipairs(seal_schema) do
      local ok, why = db:exec(statement)
      if not ok then
        return false, tostring(why)
      end
    end
    local transacted, transact_why = db:transact(function(): (true) | (nil, Failure)
      local zones, roots, web = false, false, false
      for _, name in ipairs(names) do
        local source, locate_trouble = locate(name)
        if source == nil then
          return nil, Failure.new(name .. ": " .. locate_trouble)
        end
        -- Leave `key` and `tests` empty so the bytes depend only on what the program runs and its source. `key` is
        -- usable only by the tree that compiled the module, and `tests` lists the tree's tests, which a program never
        -- runs.
        local copied, why = copy_rows(source, db, "modules", module_columns,
          "SELECT path, file, kind, source_hash, X'', bytecode, '', source " ..
            "FROM modules WHERE path = ?1", { text(name) })
        if not copied then
          return nil, Failure.new(why)
        end
        -- Copy every edge from the source database, whether in the set or not, because a compile that resolves the
        -- module follows each one. A database the core reads (such as one attached by hand) need not have this table
        -- and contributes no edges.
        local has_edges, has_trouble = source:rows(
          "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'decl_imports'")
        if has_edges == nil then
          return nil, Failure.new("decl_imports: " .. tostring(has_trouble))
        end
        if #has_edges > 0 then
          local edges_copied, edges_why = copy_rows(source, db, "decl_imports",
            { "path", "requires" },
            "SELECT path, requires FROM decl_imports WHERE path = ?1 ORDER BY requires",
            { text(name) })
          if not edges_copied then
            return nil, Failure.new(edges_why)
          end
        end
        -- Copy only edges within the set. An edge to a module left out (such as a type-only import) would dangle, and
        -- a closure of the sealed program would raise on it.
        local edges, edge_trouble = source:rows(
          "SELECT requires FROM imports WHERE path = ?1 ORDER BY requires",
          { text(name) })
        if edges == nil then
          return nil, Failure.new("imports: " .. tostring(edge_trouble))
        end
        for _, edge in ipairs(edges) do
          if present[edge:text(1)] == true then
            local inserted, insert_trouble = db:run(
              "INSERT OR IGNORE INTO imports (path, requires) VALUES (?1, ?2)",
              { text(name), text(edge:text(1)) })
            if not inserted then
              return nil, Failure.new("imports: " .. tostring(insert_trouble))
            end
          end
        end
        zones = data and (zones or name == "cosmic.time")
        -- internal.cosmic.trust reads them for cosmic.tls, which a program may hold without cosmic.http.
        roots = data and (roots or name == "cosmic.http" or name == "internal.cosmic.trust")
        web = data and (web or name == "cosmic.web.htmx")
      end
      if script ~= nil then
        -- Last, so the rows' order is the same whatever the script is.
        local added, why = db:run(
          "INSERT INTO modules (path, file, kind, source_hash, key, bytecode, tests, source) " ..
            "VALUES (?1, ?2, 'main', ?3, X'', ?4, '', deflate(?5))",
          { text(script.name), text(script.name), { blob = Hash.sha256(script.source) },
            { blob = script.bytecode }, { blob = script.source } })
        if not added then
          return nil, Failure.new(script.name .. ": " .. tostring(why))
        end
        for _, edge in ipairs(script.requires) do
          if present[edge] == true then
            local inserted, insert_trouble = db:run(
              "INSERT OR IGNORE INTO imports (path, requires) VALUES (?1, ?2)",
              { text(script.name), text(edge) })
            if not inserted then
              return nil, Failure.new("imports: " .. tostring(insert_trouble))
            end
          end
        end
      end
      -- Carry the time zones cosmic.time falls back on (when the host has none), the CA roots core/trust.c trusts,
      -- and the files cosmic.web serves only when the program holds the module that reads them.
      if zones then
        local copied, why = copy_rows(binary_db, db, "zoneinfo", { "name", "data" },
          "SELECT name, data FROM zoneinfo ORDER BY name")
        if not copied then
          return nil, Failure.new(why)
        end
      end
      if web then
        -- A binary without this table has no files to carry.
        local has_web, has_trouble = binary_db:rows(
          "SELECT 1 FROM sqlite_master WHERE name = 'web_assets'")
        if has_web == nil then
          return nil, has_trouble
        end
        if #has_web > 0 then
          local copied, why = copy_rows(binary_db, db, "web_assets",
            { "name", "data", "sha256", "sha384", "version" },
            "SELECT name, data, sha256, sha384, version FROM web_assets ORDER BY name")
          if not copied then
            return nil, Failure.new(why)
          end
        end
      end
      if roots then
        local copied, why = copy_rows(binary_db, db, "ca_roots",
          { "sha256", "label", "der", "distrust_after" },
          "SELECT sha256, label, der, distrust_after FROM ca_roots ORDER BY sha256")
        if not copied then
          return nil, Failure.new(why)
        end
        copied, why = copy_rows(binary_db, db, "ca_revoked", { "kind", "name", "value" },
          "SELECT kind, name, value FROM ca_revoked ORDER BY rowid")
        if not copied then
          return nil, Failure.new(why)
        end
      end
      -- What the program was made to run on and as.
      for _, pair in ipairs(identity) do
        local inserted, trouble = db:run(
          "INSERT INTO meta (key, value) VALUES (?1, ?2)", { text(pair.key), text(pair.value) })
        if not inserted then
          return nil, trouble
        end
      end
      if main ~= nil then
        return db:run("INSERT INTO meta (key, value) VALUES ('main', ?1)",
          { text(main) })
      end
      return true
    end)
    if not transacted then return false, tostring(transact_why) end
    return true, ""
  end
  -- Of the modules it reads the rows of `names` alone.
  local ok, why = false, ""
  local _ = store.observed_as(names, function(): boolean
    ok, why = fill()
    return ok
  end)
  local _, _ = db:close()
  if not ok then
    return false, why
  end
  return true, ""
end

--- Writes a database holding exactly the modules in `names` and returns the hex SHA-256 digest of its bytes. A
--- process started on this database searches it in place of the tree's store.
---
--- Each module's row comes from the database the search order finds it in: attached databases first, or the binary's
--- own database for `cosmic.*` and wrappers of raw bindings. The sealed database carries only the `imports` rows
--- between modules in `names`, plus the `meta` rows a program needs to run:
---
--- - `core_sha256`: the digest of the sealing core (a core started on the file refuses to run unless it matches).
--- - `runtime_basis` and `image_hash` (if the store withholds `image_hash` from a test, it seals `withheld_meta` in
---   its place).
--- - `main`, when `opts.main` names the module to run (must be in `names`).
---
--- Nothing else from the store is included (no docs, tests, catalog, or notices), with two exceptions. Time zones are
--- included only when `names` contains [`cosmic.time`]. CA roots are included only when `names` contains
--- [`cosmic.http`] or [`cosmic.tls`]'s own reader (which the closures of [`cosmic.tls`] and [`cosmic.net`] include).
---
--- `names` is treated as the whole program, so callers usually pass the result of [`Store.closure`]. The program
--- cannot load any required module left out of `names`.
---
--- The file's bytes depend only on the rows, which are written in order and vacuumed. Sealing the same names twice in
--- any checkout of the same tree writes the same file, as long as the same core runs it. The core's SQLite version is
--- in the file's header. A module's `source` is among the rows because an error's line is read from it. An edit to a
--- comment therefore moves the digest, while the tests that name a module and its compile key do not. The file is
--- written at `path`, whole or not at all. The caller owns it and removes it once no run needs it.
---
--- `opts.data = false` leaves out the time zones, CA roots and web files that `names` would otherwise carry.
---
--- `opts.extra` adds one module the store does not hold, a script compiled this run, as the main module (kind `main`,
--- after the others). `names` may then be empty, and nothing else in the row comes from the store. Sealing raises
--- rather than shadow a sealed name, a module in any searched database, or a name under `cosmic.`.
---
--- `opts.extra` is bytecode the caller made, which nothing checks (as [`Store.attach`] explains). It also needs
--- `opts.unchecked_bytecode = true`, or sealing raises and names it. A project build refuses `extra`.
---
--- The modules in a sealed database run with the same trust as any program the user can read, including raw bindings.
--- Seal only what the user chose to run.
---
--- Raises if `names` is empty, if `names` includes a module no searched database holds, or if `opts.main` is not
--- among them. Returns nil and a Failure if writing fails, if the store records no `runtime_basis`, or if this
--- process has no core digest to record (such as a process run from source).
---
---     local names = Store.closure({ "cosmic.json" })
---     local digest = assert(Store.seal(names, "json.db"))
function Store.seal(names: {string}, path: string,
                    opts?: Store.SealOptions): (string) | (nil, Failure)
  local script = if opts ~= nil then opts.extra else nil end
  if #names == 0 and script == nil then
    error("store: seal: names is a non-empty list of module names", 2)
  end
  local sorted: mut {string} = {}
  local present: mut {string:boolean} = {}
  for _, name in ipairs(names) do
    if present[name] ~= true then
      present[name] = true
      sorted[#sorted + 1] = name
    end
  end
  table.sort(sorted)
  local main = if opts ~= nil then opts.main else nil end
  if script ~= nil then
    if opts ~= nil and opts.unchecked_bytecode ~= true then
      error("store: seal: extra is bytecode loaded unchecked; " ..
          "pass unchecked_bytecode = true in the options to say so", 2)
    end
    if main ~= nil then
      error("store: seal: main and extra are both given: the extra module is the main", 2)
    end
    if type(script.name) ~= "string" or type(script.bytecode) ~= "string" or
        type(script.source) ~= "string" then
      error("store: seal: extra holds a name, bytecode and source, all text", 2)
    end
    if present[script.name] == true then
      error("store: seal: extra " .. script.name .. " is also one of the names sealed", 2)
    end
    -- A name a program's own `require` would find in the store (or in the
    -- core's namespace) is not one to take over.
    local holder, _ = locate(script.name)
    if LibraryNames.has(script.name) or holder ~= nil then
      error("store: seal: extra " .. script.name .. " is a module the store holds or the " ..
          "core's namespace, which a main must not shadow", 2)
    end
    main = script.name
  elseif main ~= nil and present[main] ~= true then
    error("store: seal: main " .. main .. " is not among the modules sealed", 2)
  end
  for _, name in ipairs(sorted) do
    local _ = located(name)
  end
  local basis = Store.meta("runtime_basis")
  if basis == nil or basis == "" then
    return nil, Failure.new("the store records no runtime basis")
  end
  -- The core's digest is what the core started on this file checks
  -- (`core_sha256`): the database is for the core that sealed it.
  local core = Store.meta("host_image")
  if core == nil or core == "" then
    return nil, Failure.new("this process has no core digest to record")
  end
  local identity: mut {MetaRow} = {
    { key = "core_sha256", value = core }, { key = "runtime_basis", value = basis } }
  -- Read the rows raw as the store holds them. A test store that withholds `image_hash` (via its `withheld_meta` row)
  -- seals that marker in its place. A store that holds the value seals the value.
  local withheld = store.meta("withheld_meta")
  local image = store.meta("image_hash")
  if withheld ~= nil then
    table.insert(identity, 1, { key = "withheld_meta", value = withheld })
  elseif image ~= nil then
    table.insert(identity, 1, { key = "image_hash", value = image })
  end
  local made_scratch, scratch_trouble = StartFiles.mkdtemp("seal-")
  if made_scratch == nil then return nil, scratch_trouble end
  local scratch: string = made_scratch
  local function build(): string?, string
    local written, write_trouble = write_database(sorted, scratch .. "/building.db",
      main, identity, script, opts == nil or opts.data ~= false)
    if not written then
      return nil, write_trouble
    end
    local vacuumed, open_trouble = Sqlite.open(scratch .. "/building.db")
    if vacuumed == nil then
      return nil, tostring(open_trouble)
    end
    local moved, why = vacuumed:snapshot(scratch .. "/sealed.db")
    local _, _ = vacuumed:close()
    if not moved then
      return nil, tostring(why)
    end
    local bytes, read_trouble = Fs.read(scratch .. "/sealed.db")
    if bytes == nil then
      return nil, tostring(read_trouble)
    end
    local digest = Hash.hex_sha256(bytes)
    local saved, save_trouble = Fs.write(path, bytes)
    if not saved then
      return nil, tostring(save_trouble)
    end
    return digest, ""
  end
  local digest, trouble = build()
  local _, _ = Fs.remove_tree(scratch)
  if digest == nil then
    return nil, Failure.new(trouble .. " (it is sealed in " .. Fs.dirname(scratch) .. ", then written to " .. path .. ")")
  end
  return digest
end

return Store
