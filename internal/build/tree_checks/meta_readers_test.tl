--- [`internal.build.tree_checks.readers`]' `meta_readers` on a fixture tree: which lines
--- read the compiler's identity or `image_hash` through [`Store.meta`],
--- and which modules the lists miss or name in vain. The tree's own
--- readers are held to [`internal.build.key_parts`]' `meta_readers` by `cosmic
--- check .`, not here.

local fixture = require("internal.build.docs_fixture")
local tree_readers = require("internal.build.tree_checks.readers")
local type meta_keys = require("internal.build.meta_keys")
local support = require("internal.build.test_support_fixture")

--- A module of one line, `line`, after its require.
local function module_of(line: string): string
  return "local Store = require(\"cosmic.store\")\n" .. line .. "\nreturn {}\n"
end

--- A read by a quoted name of either identity (`compiler`,
--- `compiled_by`), or by a name that is no string literal, is seen. A
--- function's declaration, and a read of another row, are not.
local function test_a_read_of_the_compiler_is_seen(dir: string)
  -- Spelled apart, so this module's own source reads nothing.
  local call = "Store.meta"
  local db = fixture.database(dir, {
    ["internal/build/tool.tl"] = module_of("local tool = " .. call .. '("compiler") or ""'),
    ["internal/build/by.tl"] = module_of("local by = " .. call .. "( 'compiled_by' )"),
    ["internal/build/keyed.tl"] = module_of("local key = 'x'\nlocal value = " .. call .. "(key)"),
    ["internal/build/declares.tl"] = module_of("function " .. call .. "(key: string): string? end"),
    ["internal/build/runtime.tl"] = module_of("local runtime = " .. call .. '("runtime")'),
  })
  local found = tree_readers.meta_readers(db, "compiler", { "internal.build.tool", "internal.build.by", "internal.build.gone" })
  assert(#found == 2, table.concat(found, "\n"))
  assert(found[1]:find("^internal%.build%.keyed reads the meta row compiler/compiled_by, but") ~= nil, found[1])
  assert(found[2]:find("^internal%.build%.gone is named in") ~= nil, found[2])
  assert(#tree_readers.meta_readers(db, "compiler", { "internal.build.tool", "internal.build.by", "internal.build.keyed" }) == 0)
end

--- A read of `image_hash` by a quoted name, through [`Store.meta`] or a
--- function that passes the name on, is seen; so is one by a name that is
--- no string literal, one by a name joined to more, and [`Store.meta`] taken
--- as a value (an alias). A module the group's lists name, as a reader or a
--- carrier, is not refused, and one they name that reads none is stale. A
--- read of the compiler's identity by its name is no read of the image.
local function test_a_read_of_the_image_hash_is_seen(dir: string)
  local call = "Store.meta"
  local db = fixture.database(dir, {
    ["internal/build/reader.tl"] = module_of("local image = " .. call .. '("image_hash") or ""'),
    ["internal/build/quoted.tl"] = module_of("local image = " .. call .. "( 'image_hash' )"),
    ["internal/build/passed.tl"] = module_of("local image = meta_of" .. '("image_hash", seen)'),
    ["internal/build/keyed.tl"] = module_of("local key = 'x'\nlocal value = " .. call .. "(key)"),
    ["internal/build/joined.tl"] = module_of("local value = " .. call .. '("image_" .. rest)'),
    ["internal/build/aliased.tl"] = module_of("local meta = " .. call .. "\nlocal value = meta(\"x\")"),
    ["internal/build/compiler.tl"] = module_of("local tool = " .. call .. '("compiler")'),
    ["internal/build/declares.tl"] = module_of("function " .. call .. "(key: string): string? end"),
    ["internal/build/quiet.tl"] = module_of("-- " .. call .. " is the store's, and " .. call .. "(x) in a comment"),
  })
  local named = { "internal.build.reader", "internal.build.quoted", "internal.build.passed", "internal.build.gone" }
  local found = tree_readers.meta_readers(db, "image_hash", named)
  assert(#found == 5, table.concat(found, "\n"))
  local wanted = { "aliased", "joined", "keyed" }
  for i, name in ipairs(wanted) do
    assert(support.nth(found, i):find("^internal%.build%." .. name .. " reads the meta row image_hash, but") ~= nil,
      table.concat(found, "\n"))
  end
  assert(support.nth(found, 5):find("^internal%.build%.gone is named in") ~= nil, table.concat(found, "\n"))
  assert(support.nth(found, 4):find("^internal%.build%.quiet reads") ~= nil, table.concat(found, "\n"))
  local all = { "internal.build.reader", "internal.build.quoted", "internal.build.passed", "internal.build.keyed", "internal.build.joined", "internal.build.aliased",
    "internal.build.quiet" }
  assert(#tree_readers.meta_readers(db, "image_hash", all) == 0)
  local compiler = tree_readers.meta_readers(db, "compiler", { "internal.build.compiler", "internal.build.keyed", "internal.build.joined",
    "internal.build.aliased", "internal.build.quiet" })
  assert(#compiler == 0, table.concat(compiler, "\n"))
end

--- A module that refers to [`Store.databases`] and quotes a row's name reads it in SQL over the store's handle, whether
--- the statement holds the name or a value bound to it. The same statement in a module that opens no handle of the
--- store is over another database, and a module that opens one and names another row, or this one in a comment, reads
--- none.
local function test_a_read_in_sql_over_a_store_handle_is_seen(dir: string)
  local key = "image" .. "_hash"
  local opened = "local handles = Store.databases()\n"
  local query = "local q = \"SELECT value FROM meta WHERE key = '" .. key .. "'\""
  local db = fixture.database(dir, {
    ["internal/build/handle.tl"] = module_of(opened .. query),
    ["internal/build/bound.tl"] = module_of(opened .. "local q = \"SELECT value FROM meta WHERE key = ?1\"\nlocal k = \"" .. key .. "\""),
    ["internal/build/elsewhere.tl"] = module_of(query),
    ["internal/build/other.tl"] = module_of(opened .. "local q = \"SELECT value FROM meta WHERE key = 'boot_hash'\""),
    ["internal/build/comment.tl"] = module_of(opened .. "-- " .. query),
  })
  local found = tree_readers.meta_readers(db, "image_hash", {})
  assert(#found == 2, table.concat(found, "\n"))
  assert(support.nth(found, 1):find("^internal%.build%.bound reads the meta row image_hash, but") ~= nil, found[1])
  assert(support.nth(found, 2):find("^internal%.build%.handle reads the meta row image_hash, but") ~= nil, found[2])
  assert(#tree_readers.meta_readers(db, "image_hash", { "internal.build.bound", "internal.build.handle" }) == 0)
end

--- A group the map does not have is reported, not read as empty.
local function test_a_group_the_map_lacks_is_reported(dir: string)
  local db = fixture.database(dir, { ["internal/build/reader.tl"] = module_of("local x = 1") })
  local found = tree_readers.meta_readers(db, "no_such_group")
  assert(#found == 1 and found[1]:find("^no_such_group is no group of") ~= nil, table.concat(found, "\n"))
end

--- A module that quotes a row the registry leaves out of a key is refused
--- unless the row's readers name it, in SQL or through [`Store.meta`],
--- either quote; one named that no longer quotes it is stale. A comment, a
--- test and a fixture are no readers.
local function test_a_reader_of_a_left_out_row_is_named(dir: string)
  local key = "boot" .. "_hash"
  -- Spelled apart, so this module's own source reads nothing.
  local call = "Store.meta"
  local db = fixture.database(dir, {
    ["internal/build/sql.tl"] = module_of('local q = "SELECT value FROM meta WHERE key = \'' .. key .. '\'"'),
    ["internal/build/call.tl"] = module_of("local v = " .. call .. '("' .. key .. '")'),
    ["internal/build/named.tl"] = module_of("local named = " .. call .. '("' .. key .. '")'),
    ["internal/build/comment.tl"] = module_of("-- " .. call .. '("' .. key .. '")'),
    ["internal/build/other_test.tl"] = module_of("local tested = " .. call .. '("' .. key .. '")'),
    ["internal/build/other_fixture.tl"] = module_of("local fixed = " .. call .. '("' .. key .. '")'),
  })
  local rows: {meta_keys.Row} = { { key = key, class = "tree_wide", readers = { "internal.build.named", "internal.build.gone" }, why = "" } }
  local found = tree_readers.left_out_readers(db, rows)
  assert(#found == 3, table.concat(found, "\n"))
  assert(support.nth(found, 1):find("^internal%.build%.call quotes the meta row " .. key) ~= nil, table.concat(found, "\n"))
  assert(support.nth(found, 2):find("^internal%.build%.sql quotes the meta row " .. key) ~= nil, table.concat(found, "\n"))
  assert(support.nth(found, 3):find("^internal%.build%.gone is named among the readers") ~= nil, table.concat(found, "\n"))
  local all = { "internal.build.named", "internal.build.call", "internal.build.sql" }
  local listed: {meta_keys.Row} = { { key = key, class = "tree_wide", readers = all, why = "" } }
  local none = tree_readers.left_out_readers(db, listed)
  assert(#none == 0, table.concat(none, "\n"))
end
