--- The checks of the tree read what the build's own parse of each file found ([`tree_common.knows_rows`]) as what a
--- parse of it here would find.

local Sqlite = require("cosmic.sqlite")
local Hash = require("cosmic.hash")
local Test = require("cosmic.test")
local build_paths = require("internal.build.paths")
local importer = require("internal.build.importer")
local ShapeKey = require("internal.build.shape_key")
local tree_common = require("internal.build.tree_checks.common")
local work_schema = require("internal.build.work_schema")
local type work = require("internal.build.work")

Test.policy{
  grants = {
    { path = "lang/stdlib.d.tl", letters = "r" }, { path = "lang/prelude.d.tl", letters = "r" },
  },
}

--- A working database of the tree `files` (path to text), derived as a build derives it: its parses kept.
local function derived(dir: string, files: {string: string}): work_schema.Database
  local db = assert(Sqlite.memory({ schema = work_schema.Database }))
  for path, text in pairs(files) do
    assert(db:run(
      "INSERT INTO files (path, size, mtime_ns, ino, dev, sha256, data) " ..
        "VALUES (?1, length(CAST(?2 AS BLOB)), 0, 0, 0, lower(hex(sha256(?2))), ?2)",
      { { text = path }, { text = text } }))
  end
  local handle: work.Handle = { db = db, root = dir, dir = build_paths.required(dir), run = 1, inside = false,
    standing = { own = true } }
  local parses, trouble = importer.derive(handle)
  assert(parses ~= nil, trouble)
  return db
end

--- What the build kept of each file is what the checks' own parse finds: the modules it requires, in order, and the
--- digest of its shape.
local function test_the_build_s_parse_is_the_checks_parse(dir: string)
  local lib = "local M = {}\n--- One.\nfunction M.one(): integer return 1 end\nreturn M\n"
  local user = "local lib = require(\"internal.build.kb_lib\")\nlocal ok, other = pcall(require, \"internal.build.kb_absent\")\n" ..
    "print(lib.one(), ok, other)\n"
  local db = derived(dir, { ["internal/build/kb_lib.tl"] = lib, ["internal/build/kb_user.tl"] = user })
  tree_common.knows_rows(db)
  assert(db:close())
  for file, text in pairs({ ["internal/build/kb_lib.tl"] = lib, ["internal/build/kb_user.tl"] = user }) do
    local hash = Hash.hex_sha256(text)
    assert(tree_common.built_shape(hash) == ShapeKey.digest(text, file), file)
  end
  local required = tree_common.required_modules(user, "internal/build/kb_user.tl", Hash.hex_sha256(user))
  assert(table.concat(required, " ") == "internal.build.kb_lib internal.build.kb_absent", table.concat(required, " "))
end

--- The rows kept are read in place of a parse; a text that paths of two dialects hold, which the build parsed once, is
--- parsed here.
local function test_kept_rows_stand_for_a_parse()
  local db = assert(Sqlite.memory({ schema = work_schema.Database }))
  local alone = "print('kept rows stand for this one')\n"
  local both = "print('two dialects hold this one')\n"
  for _, file in ipairs({ { "internal/build/kb_alone.tl", alone }, { "internal/build/kb_both.tl", both }, { "internal/build/kb_both.d.tl", both } }) do
    local text = assert(file[2])
    assert(db:run("INSERT INTO files (path, size, ino, dev, sha256, data) VALUES (?1, 0, 0, 0, ?2, ?3)",
      { { text = assert(file[1]) }, { text = Hash.hex_sha256(text) }, { text = text } }))
  end
  for _, text in ipairs({ alone, both }) do
    local hash = Hash.hex_sha256(text)
    assert(db:run("INSERT INTO parsed (source_hash, has_return, export) VALUES (?1, 0, '')", { { text = hash } }))
    assert(db:run("INSERT INTO requires (source_hash, ordinal, name) VALUES (?1, 1, 'kept.one')", { { text = hash } }))
  end
  tree_common.knows_rows(db)
  assert(db:close())
  local kept = tree_common.required_modules(alone, "internal/build/kb_alone.tl", Hash.hex_sha256(alone))
  assert(table.concat(kept, " ") == "kept.one", table.concat(kept, " "))
  local parsed = tree_common.required_modules(both, "internal/build/kb_both.tl", Hash.hex_sha256(both))
  assert(#parsed == 0, table.concat(parsed, " "))
  assert(tree_common.built_shape(Hash.hex_sha256(alone)) == nil, "no shape row was kept")
end
