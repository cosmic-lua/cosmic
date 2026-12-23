local Array = require("cosmic.array")
--- [`Store.closure`] and [`Store.seal`], over databases of the test's own
--- attached ahead of the binary's, and the binary's for what only it
--- carries. It reads the store's handles ([`Store.databases()`]), as
--- cosmic/store_handles_test.tl does.

local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local schema = require("internal.build.schema")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local Test = require("cosmic.test")

--- `store`: both read every module's rows through [`Store.databases()`].
Test.policy{ grants = { { path = "o/cosmic.db", letters = "r" } } }

local function text(value: string): Sqlite.Value
  return { text = value }
end

--- A database of modules `fixture.*`: `app` requires `lib` by value and
--- `shapes` by type alone (its bytecode does not name it), `lib` requires
--- `leaf`, and `loop_a` and `loop_b` require each other. Attached ahead
--- of the binary's, once; a fixture module is never in the binary.
local attached: boolean = false
local function attach(tmp: string)
  if attached then
    return
  end
  local path = tmp .. "/fixture.db"
  local db = assert(Sqlite.open(path, { writable = true }))
  for _, statement in ipairs({
      "CREATE TABLE meta (key TEXT PRIMARY KEY, value BLOB) WITHOUT ROWID",
      [[CREATE TABLE modules (path TEXT PRIMARY KEY NOT NULL, file TEXT NOT NULL,
      kind TEXT NOT NULL, source_hash BLOB NOT NULL, key BLOB NOT NULL,
      bytecode BLOB NOT NULL, tests TEXT NOT NULL, source BLOB NOT NULL)]],
      [[CREATE TABLE imports (path TEXT NOT NULL, requires TEXT NOT NULL,
      PRIMARY KEY (path, requires)) WITHOUT ROWID]],
  }) do
    assert(db:exec(statement))
  end
  local function module(name: string, bytecode: string)
    assert(db:run("INSERT INTO modules VALUES (?1, ?2, 'module', X'00', X'0102', deflate(?3), '', X'')",
      { text(name), text(name .. ".tl"), { blob = bytecode } }))
  end
  local function requires(name: string, other: string)
    assert(db:run("INSERT INTO imports VALUES (?1, ?2)", { text(name), text(other) }))
  end
  module("fixture.app", "calls fixture.lib")
  module("fixture.lib", "calls fixture.leaf")
  module("fixture.leaf", "nothing")
  module("fixture.shapes", "nothing")
  module("fixture.loop_a", "fixture.loop_b")
  module("fixture.loop_b", "fixture.loop_a")
  requires("fixture.app", "fixture.lib")
  requires("fixture.app", "fixture.shapes")
  requires("fixture.lib", "fixture.leaf")
  requires("fixture.loop_a", "fixture.loop_b")
  requires("fixture.loop_b", "fixture.loop_a")
  assert(db:close())
  assert(Store.attach(path, { unchecked_bytecode = true }))
  attached = true
end

--- With type-only edges followed, a closure is every module a root
--- requires, transitively, by the store's own `requires`, and sorted; a
--- cycle ends. Without them it is a subset of that.
local function test_closure_follows_requires_transitively(tmp: string)
  attach(tmp)
  assert(table.concat(Store.closure({ "fixture.lib" }), " ") == "fixture.leaf fixture.lib")
  assert(table.concat(Store.closure({ "fixture.loop_a" }), " ") ==
      "fixture.loop_a fixture.loop_b")
  local expected: mut {string:boolean} = {}
  local stack: mut {string} = { "cosmic.acme" }
  while #stack > 0 do
    local name = assert(table.remove(stack), "the stack is not empty inside the loop")
    if expected[name] ~= true then
      expected[name] = true
      for _, required in ipairs((assert(Store.requires(name)))) do
        stack[#stack + 1] = required
      end
    end
  end
  local all = Store.closure({ "cosmic.acme" }, { types = true })
  local count = 0
  for _, name in ipairs(all) do
    assert(expected[name] == true, name .. " is not required, transitively, by cosmic.acme")
    count = count + 1
  end
  local wanted = 0
  for _ in pairs(expected) do
    wanted = wanted + 1
  end
  assert(count == wanted, "a module cosmic.acme requires is missing")
  local sorted = { table.unpack(all) }
  table.sort(sorted)
  assert(table.concat(sorted, " ") == table.concat(all, " "), "not sorted")
  local loaded = Store.closure({ "cosmic.acme" })
  assert(#loaded < #all, "cosmic.acme requires cosmic.http.server only for its types")
  for _, name in ipairs(loaded) do
    assert(expected[name] == true)
  end
end

--- An edge made by type alone, which the importer's bytecode shows by
--- not naming the module, is left out unless `types` asks for it.
local function test_closure_leaves_type_only_edges_out(tmp: string)
  attach(tmp)
  assert(table.concat(Store.closure({ "fixture.app" }), " ") ==
      "fixture.app fixture.leaf fixture.lib")
  assert(table.concat(Store.closure({ "fixture.app" }, { types = true }), " ") ==
      "fixture.app fixture.leaf fixture.lib fixture.shapes")
end

local function test_closure_of_a_missing_root_raises(tmp: string)
  attach(tmp)
  Test.raises(function() Store.closure({ "fixture.nowhere" }) end, "fixture.nowhere")
end

local function modules_of(path: string): string
  local db = assert(Sqlite.open(path))
  local rows = assert(db:rows("SELECT path FROM modules ORDER BY path"))
  assert(db:close())
  local names: mut {string} = {}
  for _, row in ipairs(rows) do
    names[#names + 1] = row:text(1)
  end
  return table.concat(names, " ")
end

local function count_of(path: string, table_name: string): integer
  local db = assert(Sqlite.open(path))
  local rows = assert(db:rows("SELECT count(*) FROM " .. table_name))
  assert(db:close())
  return Array.at(rows, 1):integer(1)
end

--- Two seals of one set, even in another order or with a name twice,
--- are the same bytes, and the digest returned is theirs.
local function test_seal_is_deterministic(tmp: string)
  attach(tmp)
  local first = assert(Store.seal({ "fixture.lib", "fixture.leaf" }, tmp .. "/one.db"))
  local second = assert(Store.seal({ "fixture.leaf", "fixture.lib", "fixture.leaf" },
    tmp .. "/two.db"))
  local one, two = assert(Fs.read(tmp .. "/one.db")), assert(Fs.read(tmp .. "/two.db"))
  assert(one == two, "the files differ")
  assert(first == second and first == Hash.hex_sha256(one), "the digest is of the bytes")
end

--- The file holds the named modules and their imports, the runtime's
--- identity and the main asked for, and no module that was not named.
local function test_seal_holds_exactly_the_named_modules(tmp: string)
  attach(tmp)
  local path = tmp .. "/exact.db"
  assert(Store.seal({ "fixture.lib", "fixture.leaf" }, path, { main = "fixture.lib" }))
  assert(modules_of(path) == "fixture.leaf fixture.lib")
  assert(count_of(path, "imports") == 1)
  local db = assert(Sqlite.open(path))
  local rows = assert(db:rows("SELECT key, value FROM meta ORDER BY key"))
  assert(db:close())
  local meta: mut {string:string} = {}
  for _, row in ipairs(rows) do
    meta[row:text(1)] = row:text(2)
  end
  assert(meta.main == "fixture.lib") -- checked: map_field
  assert(meta.runtime_basis ~= nil and meta.runtime_basis == Store.meta("runtime_basis")) -- checked: map_field*2
  assert(count_of(path, "zoneinfo") == 0 and count_of(path, "ca_roots") == 0)
  local keys = assert(assert(Sqlite.open(path)):rows("SELECT hex(key) FROM modules"))
  assert(Array.at(keys, 1):text(1) == "", "a module's compile key is not carried")
end

--- The binary's modules are copied from the binary, not from an
--- attached database that holds a module of the same name.
local function test_seal_takes_a_reserved_name_from_the_binary(tmp: string)
  -- TODO: check this on a checked run too. It waits on a way to read the
  -- tree's projection and the binary's own modules there, as the checked
  -- worker is given the checked ones (internal/build/test.tl's TODO on the same).
  if Test.mode().types_checked then
    Test.skip("a checked run's modules carry checks, so their bytecode is not the binary's")
  end
  attach(tmp)
  local path = tmp .. "/binary.db"
  assert(Store.seal({ "cosmic.codec" }, path))
  local db = assert(Sqlite.open(path))
  local rows = assert(db:rows("SELECT chunk(bytecode) FROM modules"))
  assert(db:close())
  assert(Array.at(rows, 1):blob(1) == assert(Store.bytecode("cosmic.codec")), "the binary's own bytecode")
end

--- A sealed module's bytecode is stored as it is loaded, so that a start
--- on the store inflates none of it: a module of the binary as the binary
--- stores it, and the main a caller gives as it was given. That the core
--- loads what is stored is cosmic/store_tool_test.tl's.
local function test_seal_stores_bytecode_as_it_is_loaded(tmp: string)
  attach(tmp)
  local extra: Store.Extra = { name = "main", source = "return ...\n", requires = {},
    bytecode = string.dump(function(...: any): any return ... end, true) }
  local path = tmp .. "/stored.db"
  assert(Store.seal({ "cosmic.codec" }, path, { extra = extra, unchecked_bytecode = true }))
  local db = assert(Sqlite.open(path))
  local rows = assert(db:rows(
    "SELECT path, bytecode, chunk(bytecode) FROM modules ORDER BY path"))
  assert(db:close())
  assert(#rows == 2)
  local codec, main = assert(rows[1]), assert(rows[2])
  assert(codec:text(1) == "cosmic.codec" and main:text(1) == "main")
  assert(codec:blob(2) == codec:blob(3), "a module of the binary is stored some other way than as it is loaded")
  assert(codec:blob(3):sub(1, 4) == "\27Lua", "which is a chunk")
  assert(main:blob(2) == extra.bytecode and main:blob(3) == extra.bytecode, "the chunk is stored as it went in")
end

--- The tz database goes only with cosmic.time, the CA roots only with
--- cosmic.http and with cosmic.tls, whose closure holds what reads them.
local function test_seal_carries_zones_and_roots_only_for_their_modules(tmp: string)
  local zoned = tmp .. "/zoned.db"
  assert(Store.seal({ "cosmic.time" }, zoned))
  assert(count_of(zoned, "zoneinfo") > 0 and count_of(zoned, "ca_roots") == 0)
  local trusting = tmp .. "/trusting.db"
  assert(Store.seal({ "cosmic.http" }, trusting))
  assert(count_of(trusting, "ca_roots") > 0 and count_of(trusting, "zoneinfo") == 0)
  -- And with the roots, the certificates OneCRL revokes, which it refuses.
  assert(count_of(trusting, "ca_revoked") > 0 and count_of(zoned, "ca_revoked") == 0)
  local verifying = tmp .. "/verifying.db"
  local closure = Store.closure({ "cosmic.tls" })
  for _, name in ipairs(closure) do
    assert(name ~= "cosmic.http", "cosmic.tls requires cosmic.http")
  end
  assert(Store.seal(closure, verifying))
  assert(count_of(verifying, "ca_roots") == count_of(trusting, "ca_roots") and count_of(verifying, "ca_revoked") > 0)
  assert(count_of(zoned, "web_assets") == 0 and count_of(trusting, "web_assets") == 0)
end

--- `data = false` leaves the zones, roots and web files out, though the
--- modules that call for them are sealed.
local function test_seal_without_data_carries_none_of_it(tmp: string)
  local path = tmp .. "/bare.db"
  assert(Store.seal({ "cosmic.time", "cosmic.http", "cosmic.web.htmx" }, path, { data = false }))
  for _, table_name in ipairs({ "zoneinfo", "ca_roots", "ca_revoked", "web_assets" }) do
    assert(count_of(path, table_name) == 0, table_name)
  end
  assert(count_of(path, "modules") >= 3)
end

--- The files cosmic.web serves go only with the module that reads them,
--- with the hashes the binary computed.
local function test_seal_carries_the_web_assets_only_for_cosmic_web_htmx(tmp: string)
  local path = tmp .. "/web.db"
  assert(Store.seal({ "cosmic.web.htmx" }, path))
  assert(count_of(path, "web_assets") == 2 and count_of(path, "zoneinfo") == 0)
  local db = assert(Sqlite.open(path))
  local rows = assert(db:rows(
    "SELECT name, sha256, sha384, version FROM web_assets ORDER BY name"))
  assert(db:close())
  assert(Array.at(rows, 2):text(1) == "htmx.min.js")
  local own = assert(Store.web_asset("htmx.min.js"))
  assert(Array.at(rows, 2):text(2) == own.sha256 and Array.at(rows, 2):text(3) == own.sha384 and Array.at(rows, 2):text(4) == own.version)
end

local function test_seal_refuses_what_it_cannot_carry(tmp: string)
  attach(tmp)
  Test.raises(function() local _, _ = Store.seal({}, tmp .. "/none.db") end, "non-empty")
  Test.raises(function() local _, _ = Store.seal({ "fixture.nowhere" }, tmp .. "/gone.db") end,
    "fixture.nowhere")
  Test.raises(function()
    local _, _ = Store.seal({ "fixture.leaf" }, tmp .. "/main.db", { main = "fixture.app" })
  end,
    "fixture.app")
  assert(not assert(Fs.status(tmp .. "/gone.db")).exists, "a failed seal leaves no file")
end

--- A seal replaces a file whole: a failure before the rename leaves the old
--- one, and no temporary file is left beside the result.
local function test_seal_writes_whole_or_leaves_the_old_file(tmp: string)
  attach(tmp)
  local dir = tmp .. "/out"
  assert(Fs.mkdirs(dir))
  assert(Fs.write(dir .. "/p.db", "old"))
  assert(Store.seal({ "fixture.leaf" }, dir .. "/p.db"))
  assert(modules_of(dir .. "/p.db") == "fixture.leaf")
  local listing = assert(Fs.list(dir))
  assert(#listing == 1 and listing[1] == "p.db", "only the result is left")
  assert(Fs.mkdirs(dir .. "/blocked"))
  local ok, why = Store.seal({ "fixture.leaf" }, dir .. "/blocked")
  assert(ok == nil, "a directory is no place for a database: " .. tostring(why))
  assert(#assert(Fs.list(dir)) == 2)
end

--- A module the store does not hold goes in as the main, after the
--- others, with its edges to the sealed names; the same script seals the
--- same bytes, and a name already sealed or a main beside it is refused.
local function test_seal_carries_an_extra_module_as_the_main(tmp: string)
  attach(tmp)
  local extra: Store.Extra = { name = "main", bytecode = string.dump((assert(load("return 1")))), -- checked: not_assignable
    source = "return 1\n", requires = { "fixture.leaf", "fixture.nowhere" } }
  local path = tmp .. "/extra.db"
  local digest = assert(Store.seal({ "fixture.leaf" }, path, { extra = extra, unchecked_bytecode = true }))
  assert(modules_of(path) == "fixture.leaf main")
  assert(count_of(path, "imports") == 1, "its edge to a name left out is no row")
  local db = assert(Sqlite.open(path))
  local rows = assert(db:rows(
    "SELECT kind, chunk(bytecode) = ?1, inflate(source) FROM modules WHERE path = 'main' " ..
      "UNION ALL SELECT value, '', '' FROM meta WHERE key = 'main'", { { blob = extra.bytecode } }))
  assert(db:close())
  assert(Array.at(rows, 1):text(1) == "main" and Array.at(rows, 1):integer(2) == 1 and Array.at(rows, 1):bytes(3) == "return 1\n")
  assert(Array.at(rows, 2):text(1) == "main", "the extra module is the database's main")
  assert(digest == (assert(Store.seal({ "fixture.leaf" }, tmp .. "/again.db", { extra = extra, unchecked_bytecode = true }))))
  -- A script that requires nothing is a program of no sealed names.
  assert(Store.seal({}, tmp .. "/alone.db", { extra = extra, unchecked_bytecode = true }))
  assert(modules_of(tmp .. "/alone.db") == "main")
  Test.raises(function()
    local _, _ = Store.seal({ "fixture.leaf", "main" }, tmp .. "/x.db", { extra = extra, unchecked_bytecode = true })
  end, "also one of the names")
  Test.raises(function()
    local _, _ = Store.seal({ "fixture.leaf" }, tmp .. "/y.db", { extra = extra, main = "fixture.leaf", unchecked_bytecode = true })
  end, "both given")
  -- It may not shadow a module the store holds, or any of `cosmic.`.
  for _, name in ipairs({ "fixture.app", "cosmic.fs", "cosmic.nothing" }) do
    Test.raises(function()
      local _, _ = Store.seal({ "fixture.leaf" }, tmp .. "/z.db", { unchecked_bytecode = true, extra = {
        name = name, bytecode = extra.bytecode, source = "", requires = {} } })
    end, "must not shadow")
  end
end

--- Bytecode the store loads is bytecode nothing checked, so a caller says it
--- takes that: an attach without the option, or a seal of `extra` without it,
--- raises naming the option, and nothing is attached or written.
local function test_attach_and_extra_name_the_unchecked_bytecode_option(tmp: string)
  attach(tmp)
  local before = #Store.databases()
  Test.raises(function() local _, _ = Store.attach(tmp .. "/fixture.db") end, "unchecked_bytecode")
  Test.raises(function()
    local _, _ = Store.attach(tmp .. "/fixture.db", { unchecked_bytecode = false })
  end, "unchecked_bytecode")
  assert(#Store.databases() == before, "a refused attach opens nothing")
  local extra: Store.Extra = { name = "main", bytecode = assert(Store.bytecode("cosmic.acme")),
    source = "return 1\n", requires = {} }
  local path = tmp .. "/unflagged.db"
  Test.raises(function() local _, _ = Store.seal({ "fixture.leaf" }, path, { extra = extra }) end,
    "unchecked_bytecode")
  Test.raises(function()
    local _, _ = Store.seal({ "fixture.leaf" }, path, { extra = extra, unchecked_bytecode = false })
  end, "unchecked_bytecode")
  assert(not assert(Fs.status(path)).exists, "a refused seal writes nothing")
  -- The option is for `extra` alone: sealing the store's own rows needs none.
  assert(Store.seal({ "fixture.leaf" }, tmp .. "/plain.db"))
end

--- The tests that name a module are not carried, so adding one moves no
--- digest; and an edge to a module left out of the set is not a row.
local function test_seal_digest_ignores_tests_and_drops_dangling_edges(tmp: string)
  attach(tmp)
  local set = { "fixture.app", "fixture.lib", "fixture.leaf" }
  local before = assert(Store.seal(set, tmp .. "/before.db"))
  assert(count_of(tmp .. "/before.db", "imports") == 2, "the edge to fixture.shapes dangles")
  local path = tmp .. "/tested.db"
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec("CREATE TABLE meta (key TEXT PRIMARY KEY, value BLOB) WITHOUT ROWID"))
  assert(db:exec("CREATE TABLE modules (path TEXT PRIMARY KEY NOT NULL, file TEXT NOT NULL, " ..
      "kind TEXT NOT NULL, source_hash BLOB NOT NULL, key BLOB NOT NULL, " ..
      "bytecode BLOB NOT NULL, tests TEXT NOT NULL, source BLOB NOT NULL)"))
  assert(db:exec("CREATE TABLE imports (path TEXT NOT NULL, requires TEXT NOT NULL, " ..
      "PRIMARY KEY (path, requires)) WITHOUT ROWID"))
  assert(db:run("INSERT INTO modules VALUES ('fixture.leaf', 'fixture.leaf.tl', " ..
      "'module', X'00', X'0102', deflate(CAST('nothing' AS BLOB)), 'fixture/leaf_test.tl', X'')"))
  assert(db:close())
  assert(Store.attach(path, { unchecked_bytecode = true }))
  local after = assert(Store.seal(set, tmp .. "/after.db"))
  assert(before == after, "a test moved the digest")
end

--- A sealed module carries every edge the checker follows from it, as
--- the database it came from holds them, an edge to a name left out
--- among them: a compile of a project on the sealed database resolves
--- the standard library by them ([`internal.build.plans`]).
local function test_seal_carries_the_checkers_edges(tmp: string)
  local path = tmp .. "/edges.db"
  assert(Store.seal({ "cosmic.time" }, path))
  local query = "SELECT requires FROM decl_imports WHERE path = 'cosmic.time' ORDER BY requires"
  local databases = Store.databases()
  local want = assert(Array.at(databases, #databases):rows(query))
  local sealed = assert(Sqlite.open(path))
  local got = assert(sealed:rows(query))
  assert(sealed:close())
  assert(#want > 1, "cosmic.time requires nothing")
  assert(#got == #want, "the sealed database holds " .. tostring(#got) .. " edges, not " .. tostring(#want))
  for index, row in ipairs(want) do
    assert(Array.at(got, index):text(1) == row:text(1), row:text(1))
  end
end

--- The tables the core reads, as the build's own schema makes them.
local function test_seal_schema_is_the_builds(tmp: string)
  local path = tmp .. "/schema.db"
  assert(Store.seal({ "cosmic.time", "cosmic.http" }, path))
  local reference = assert(schema.hold(assert(Sqlite.memory())))
  local sealed = assert(Sqlite.open(path))
  for _, name in ipairs({ "meta", "modules", "imports", "decl_imports", "decls", "zoneinfo",
      "ca_roots", "ca_revoked", "web_assets" }) do
    local query = "SELECT name, type, \"notnull\", pk FROM pragma_table_info('" .. name .. "')"
    local want = assert(reference:rows(query))
    local got = assert(sealed:rows(query))
    assert(#want > 0, name .. " is not a table of the schema")
    assert(#want == #got, name .. ": columns differ")
    for index, row in ipairs(want) do
      assert(table.concat(row:as_texts(), " ") == table.concat(Array.at(got, index):as_texts(), " "), name .. ": " .. row:text(1))
    end
  end
  for _, pragma in ipairs({ "page_size", "auto_vacuum" }) do
    assert(Array.at(assert(reference:rows("SELECT * FROM pragma_" .. pragma)), 1):integer(1) ==
        Array.at(assert(sealed:rows("SELECT * FROM pragma_" .. pragma)), 1):integer(1), pragma)
  end
  assert(sealed:close())
  assert(reference:close())
end
