--- Tests of [`internal.build.writer`]: `write_result` must trust only the projection
--- already sitting at `out`, never a record kept somewhere else. The
--- working database's own `meta` table can drift from the file on disk:
--- [`internal/build/boot.tl`] reuses one working database across several output
--- paths, and a snapshot of `o/build.db` restored after `o/cosmic.db`
--- moved on both leave a row that no longer describes the file.

local Clock = require("cosmic.clock")
local Compress = require("cosmic.compress")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Sqlite = require("cosmic.sqlite")
local Stream = require("cosmic.stream")
local importer = require("internal.build.importer")
local schema = require("internal.build.schema")
local symbols = require("internal.cosmic.symbols")
local work = require("internal.build.work")
local writer = require("internal.build.writer")
local shared_compiles = require("internal.build.shared_compiles")
local cache_formats = require("internal.build.cache_formats")
local fixture = require("internal.build.docs_fixture")
local support = require("internal.build.test_support_fixture")

--- Compiles the project at `root` and writes it to `out`, returning the
--- open working handle and its compiled result so the caller can write
--- again against it.
local function build_and_write(root: string, whom: string, out: string,
                               tool?: string): work.Handle, importer.Result
  support.write_project(root, whom)
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = false }))
  local result = assert(importer.compile(handle, tool or "writer-test"))
  assert(writer.write_result(handle, out, result))
  return handle, result
end

--- Cosmic's own tree's tool carries neither a scratch script at the root nor another app under cmd/, and starts in
--- cmd/cosmic's main whichever main the tree compiled last; a module it carries that requires such a file is refused,
--- since an edit to that file would move no fingerprint.
local function test_the_tool_carries_no_root_script_or_other_app(tmp: string)
  local root = tmp .. "/a"
  assert(Fs.mkdirs(root .. "/cmd/cosmic"))
  assert(Fs.mkdirs(root .. "/cmd/zoo"))
  assert(Fs.write(root .. "/cmd/cosmic/main.tl", "return function(): integer return 0 end\n"))
  assert(Fs.write(root .. "/cmd/zoo/main.tl", "return function(): integer return 1 end\n"))
  assert(Fs.write(root .. "/scratch.tl", "local record scratch\nend\n\nreturn scratch\n"))
  local handle = build_and_write(root, "world", tmp .. "/whole.db")
  assert(work.close(handle))
  assert(writer.carried(tmp .. "/whole.db", tmp .. "/carried.db"))
  local db = assert(Sqlite.open(tmp .. "/carried.db"))
  local carried = assert(db:rows("SELECT path FROM modules WHERE path IN ('scratch', 'cmd.zoo.main', 'cmd.cosmic.main')"))
  local main = assert(db:rows("SELECT value FROM meta WHERE key = 'main'"))
  assert(db:close())
  assert(#carried == 1 and support.nth(carried, 1):text(1) == "cmd.cosmic.main", tostring(#carried))
  assert(#main == 1 and support.nth(main, 1):text(1) == "cmd.cosmic.main", "the tool starts in cmd/cosmic")

  local again = tmp .. "/b"
  assert(Fs.mkdirs(again .. "/cmd/cosmic"))
  assert(Fs.write(again .. "/cmd/cosmic/main.tl",
    'local scratch = require("scratch")\nreturn function(): integer return scratch.n end\n'))
  assert(Fs.write(again .. "/scratch.tl", "local record scratch\n  n: integer\nend\nscratch.n = 0\n\nreturn scratch\n"))
  local other = build_and_write(again, "world", tmp .. "/again.db")
  assert(work.close(other))
  local ok, why = writer.carried(tmp .. "/again.db", tmp .. "/again-carried.db")
  assert(not ok and why:find("requires scratch.tl, which the tool is not made of", 1, true) ~= nil, why)
end

--- The signature a projection at `path` carries in its own `meta`
--- table, or "" when it has none.
local function projected(path: string): string
  local db = assert(Sqlite.open(path))
  local rows = assert(db:rows(
    "SELECT value FROM meta WHERE key = 'projected'"))
  assert(db:close())
  if #rows == 0 then
    return ""
  end
  return rows[1]:text(1)
end

--- A file at `out` that some other write replaced -- a different
--- tree's projection entirely, standing in for a restored working
--- database or a stray copy -- is never mistaken for the current
--- signature just because a working database still agrees with it:
--- write_result must render and write a fresh file.
local function test_a_drifted_file_is_rewritten(tmp: string)
  local handle, result = build_and_write(tmp .. "/a", "world", tmp .. "/out.db")
  local original = projected(tmp .. "/out.db")
  assert(original ~= "", "the file must carry its own signature")

  -- A second, different tree's projection lands at the same path,
  -- behind the first handle's back -- the drift itself.
  local other_handle = build_and_write(tmp .. "/b", "moon", tmp .. "/out.db")
  assert(work.close(other_handle))
  local drifted = projected(tmp .. "/out.db")
  assert(drifted ~= original, "the fixture must actually differ")

  -- The original handle still names the original signature; the file
  -- now holds a different one. write_result must not trust that they
  -- once agreed and must write the current projection back.
  assert(writer.write_result(handle, tmp .. "/out.db", result))
  assert(work.close(handle))
  assert(projected(tmp .. "/out.db") == original,
    "a drifted file must be rewritten back to the current projection")
end

--- Once the file at `out` already is the current projection, a second
--- `write_result` call for the same inputs leaves it untouched.
local function test_an_unchanged_file_is_not_rewritten(tmp: string)
  local handle, result = build_and_write(tmp .. "/a", "world", tmp .. "/out.db")
  local before = assert(Fs.stat(tmp .. "/out.db"))

  assert(writer.write_result(handle, tmp .. "/out.db", result))
  assert(work.close(handle))
  local after = assert(Fs.stat(tmp .. "/out.db"))
  assert(before.mtime_ns == after.mtime_ns and before.size == after.size,
    "an unchanged projection must not be rewritten")
end

--- A projection a different binary wrote -- a stale tool rebuilding
--- itself writes `o/cosmic.db` with its own, older writer before the
--- new tool re-enters -- is not this binary's projection, even of the
--- same tree: write_result must write it again.
local function test_a_file_another_binary_wrote_is_rewritten(tmp: string)
  local handle, result = build_and_write(tmp .. "/a", "world", tmp .. "/out.db")
  local older = assert(writer.signature(handle, result, "an older binary"))
  assert(older ~= projected(tmp .. "/out.db"), "the binary must be part of the signature")

  local db = assert(Sqlite.open(tmp .. "/out.db", { writable = true }))
  -- An older binary's writer names its own code too ([`internal.build.writer`]'s `usable_base`).
  assert(db:run("UPDATE meta SET value = ?1 WHERE key IN ('projected', 'projected_code')",
    { { text = older } }))
  assert(db:exec("INSERT INTO meta (key, value) VALUES ('older', 'x')"))
  assert(db:close())

  assert(writer.write_result(handle, tmp .. "/out.db", result))
  assert(work.close(handle))
  local out = assert(Sqlite.open(tmp .. "/out.db"))
  local rows = assert(out:rows("SELECT key FROM meta WHERE key = 'older'"))
  assert(out:close())
  assert(#rows == 0, "a file another binary wrote must be rewritten")
end

--- A lean write holds the code a tool runs on and none of what a reader asks for, and says so: it is signed apart, so
--- a whole write of the same result writes the file again rather than take it for itself, and that write drops the mark.
local function test_a_lean_write_holds_the_code_alone_and_is_never_taken_for_a_whole_one(tmp: string)
  -- cmd/cosmic/dispatch.tl asks for this row by its literal name, and internal/build/fresh_tool.tl by its own, so as
  -- not to load the writer on every run.
  assert(writer.lean_key == "lean", "dispatch names the lean mark \"lean\": " .. writer.lean_key)
  assert(require("internal.build.fresh_tool").lean_key == writer.lean_key,
    "fresh_tool names the lean mark " .. require("internal.build.fresh_tool").lean_key)
  assert(Fs.mkdirs(tmp .. "/a"))
  assert(Fs.write(tmp .. "/a/clock.d.tl", "--- @kind binding\nlocal record clock\n  --- Seconds since the epoch.\n" ..
      "  now: function(): integer\nend\nreturn clock\n"))
  local handle, result = build_and_write(tmp .. "/a", "world", tmp .. "/whole.db")
  local whole = projected(tmp .. "/whole.db")
  assert(writer.write_result(handle, tmp .. "/out.db", result, nil, nil, nil, true))
  local function counts(path: string): {string:integer}
    local db = assert(Sqlite.open(path))
    local found: mut {string:integer} = {}
    for _, name in ipairs({ "modules", "docs" }) do
      local rows = assert(db:rows("SELECT count(*) FROM " .. name))
      found[name] = support.nth(rows, 1):integer(1)
    end
    local marked = assert(db:rows("SELECT count(*) FROM meta WHERE key = ?1", { { text = writer.lean_key } }))
    found["lean"] = support.nth(marked, 1):integer(1)
    assert(db:close())
    return found
  end
  local lean = counts(tmp .. "/out.db")
  assert(lean["modules"]! > 0 and lean["docs"] == 0 and lean["lean"] == 1,
    "lean: " .. tostring(lean["modules"]!) .. " modules, " .. tostring(lean["docs"]!) .. " docs, mark " .. tostring(lean["lean"]!))
  assert(projected(tmp .. "/out.db") ~= whole, "a lean write is signed as the whole one")
  assert(counts(tmp .. "/whole.db")["docs"]! > 0, "the whole write holds no docs to leave out")
  assert(writer.write_result(handle, tmp .. "/out.db", result))
  assert(work.close(handle))
  local rewritten = counts(tmp .. "/out.db")
  assert(projected(tmp .. "/out.db") == whole and rewritten["docs"]! > 0 and rewritten["lean"] == 0,
    "a whole write took the lean file for itself: " .. tostring(projected(tmp .. "/out.db") == whole) .. " " ..
      tostring(rewritten["docs"]) .. " " .. tostring(rewritten["lean"]))
end

--- A project's own declaration ships its documentation alongside its
--- modules', so `cosmic docs` covers a module the project only
--- declares.
local function test_a_declaration_ships_its_docs(tmp: string)
  assert(Fs.mkdirs(tmp .. "/a"))
  assert(Fs.write(tmp .. "/a/clock.d.tl", table.concat({
    "--- @kind binding",
    "local record clock",
    "  --- Seconds since the epoch.",
    "  now: function(): integer",
    "end",
    "return clock",
    "",
  }, "\n")))
  local handle = build_and_write(tmp .. "/a", "world", tmp .. "/out.db")
  assert(work.close(handle))
  local out = assert(Sqlite.open(tmp .. "/out.db"))
  local rows = assert(out:rows(
    "SELECT text, file, line FROM docs WHERE module = 'clock' AND symbol = 'now'"))
  assert(out:close())
  assert(#rows == 1, tostring(#rows))
  assert(support.nth(rows, 1):text(1) == "Seconds since the epoch." and support.nth(rows, 1):text(2) == "clock.d.tl" and
      support.nth(rows, 1):integer(3) == 4, table.concat(support.nth(rows, 1):as_texts(), " "))
end

--- What the tool carries is the projection without the tree's own
--- tests and examples, and without a row about one -- but with a test
--- or example file a carried module requires, which the tool could not
--- load without -- written the same bytes every time.
local function test_the_carried_database_leaves_the_tree_s_tests_out(tmp: string)
  local root = tmp .. "/a"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/greet_test.tl", table.concat({
    'local greet = require("greet")',
    "local function greeting(): string?, string",
    '  if greet.hello() ~= "hello, world" then',
    '    return nil, "greet_test: the greeting changed"',
    "  end",
    '  return greet.hello(), ""',
    "end",
    "--- Checks the greeting.",
    "local function test_hello()",
    "  assert(greeting())",
    "end",
    "",
  }, "\n")))
  assert(Fs.write(root .. "/greet_example.tl", table.concat({
    'local greet = require("greet")',
    "local record Example",
    "end",
    "--- Greets.",
    "function Example.hello()",
    '  assert(greet.hello() == "hello, world")',
    "end",
    "return Example",
    "",
  }, "\n")))
  assert(Fs.write(root .. "/shared.tl", table.concat({
    'local fixture = require("fixture_test")',
    "local record shared",
    "end",
    "function shared.name(): string",
    "  return fixture.name",
    "end",
    "return shared",
    "",
  }, "\n")))
  assert(Fs.write(root .. "/fixture_test.tl", 'local record Fixture\n  name: string\nend\nlocal fixture: Fixture = { name = "x" }\nreturn fixture\n'))
  local handle = build_and_write(root, "world", tmp .. "/whole.db")
  assert(work.close(handle))
  -- A bill of materials, as cosmic's own tree's projection holds one.
  local whole_db = assert(Sqlite.open(tmp .. "/whole.db", { writable = true }))
  assert(whole_db:exec("INSERT INTO components VALUES ('zlib', 'library', '1.3', 'Zlib', " ..
      "'https://zlib.net/z.tar.gz', '', '', ''); INSERT INTO notices VALUES ('zlib', 1, " ..
      "'LICENSE', '(C) 1995 Jean-loup Gailly and Mark Adler' || char(10)); " ..
      "INSERT INTO ca_roots VALUES (sha256(x'0506'), 'A Root', x'0506', '')"))
  assert(whole_db:close())
  assert(writer.carried(tmp .. "/whole.db", tmp .. "/carried.db"))
  assert(writer.carried(tmp .. "/whole.db", tmp .. "/again.db"))
  assert(assert(Fs.read(tmp .. "/carried.db")) == assert(Fs.read(tmp .. "/again.db")),
    "the carried database is a function of the projection")
  -- A tool that writes its stamps alone ([`writer.restamped`]) over the database it carries lands on the bytes a
  -- carry with them from the projection writes, as a boot's does: carrying again keeps every row of a carried one.
  local function finish(db: Sqlite.Handle): boolean, string
    local ok, why = db:exec("INSERT INTO meta (key, value) VALUES ('stamp_of', 'bound')")
    if not ok then return false, tostring(why) end
    return true, ""
  end
  assert(writer.carried(tmp .. "/whole.db", tmp .. "/stamped.db", finish))
  assert(writer.restamped(assert(Fs.read(tmp .. "/carried.db")), tmp .. "/restamped.db", finish))
  assert(assert(Fs.read(tmp .. "/restamped.db")) == assert(Fs.read(tmp .. "/stamped.db")),
    "a database stamped alone is not the one a carry with its stamps writes")
  local left, _ = Fs.status(tmp .. "/restamped.db.unstamped")
  assert(left == nil or not left.exists, "the copy a restamp works on was left behind")

  local function rows(path: string, sql: string): Sqlite.Rows
    local db = assert(Sqlite.open(path))
    local found = assert(db:rows(sql))
    assert(db:close())
    return found
  end
  local whole = rows(tmp .. "/whole.db",
    "SELECT group_concat(path, ' ') FROM (SELECT path FROM modules ORDER BY path)")
  assert(support.nth(whole, 1):text(1) ==
      "cmd.hello.main fixture_test greet greet_example greet_test shared",
    support.nth(whole, 1):text(1))
  local carried = rows(tmp .. "/carried.db",
    "SELECT group_concat(path, ' ') FROM (SELECT path FROM modules ORDER BY path)")
  assert(support.nth(carried, 1):text(1) == "cmd.hello.main fixture_test greet shared", support.nth(carried, 1):text(1))
  local about_dropped = rows(tmp .. "/carried.db",
    "SELECT (SELECT count(*) FROM docs WHERE module IN ('greet_test', 'greet_example')) " ..
      "+ (SELECT count(*) FROM uses WHERE from_module IN ('greet_test', 'greet_example')) " ..
      "+ (SELECT count(*) FROM imports WHERE path IN ('greet_test', 'greet_example') " ..
      "OR requires IN ('greet_test', 'greet_example')) " ..
      "+ (SELECT count(*) FROM catalog WHERE module IN ('greet_test', 'greet_example'))")
  local in_whole = rows(tmp .. "/whole.db",
    "SELECT count(*) FROM catalog WHERE module = 'greet_test'")
  assert(support.nth(in_whole, 1):integer(1) == 1, "the projection holds the test's catalog row")
  assert(support.nth(about_dropped, 1):integer(1) == 0, "a row about a dropped module is carried")
  -- `greet` is a module any module of this project may require, which its
  -- projection records as public, so its docs and the example about it
  -- are carried: `test_the_carried_docs_*` below covers which rows are.
  local kept = rows(tmp .. "/carried.db",
    "SELECT (SELECT count(*) FROM examples WHERE module = 'greet'), " ..
      "(SELECT count(*) FROM docs WHERE module = 'greet'), " ..
      "(SELECT value FROM meta WHERE key = 'main')")
  local documented = rows(tmp .. "/whole.db",
    "SELECT (SELECT count(*) FROM examples WHERE module = 'greet'), " ..
      "(SELECT count(*) FROM docs WHERE module = 'greet')")
  assert(support.nth(documented, 1):integer(1) == 1 and support.nth(documented, 1):integer(2) > 0,
    "the projection documents greet")
  assert(support.nth(kept, 1):integer(1) == 1 and support.nth(kept, 1):integer(2) == support.nth(documented, 1):integer(2),
    "the docs of a module the projection records as public are carried")
  assert(support.nth(kept, 1):text(3) == "cmd.hello.main", "meta is carried")
  local materials = rows(tmp .. "/carried.db",
    "SELECT c.name, c.license, n.text FROM components c JOIN notices n ON n.component = c.name")
  assert(#materials == 1 and materials[1]:text(1) == "zlib" and support.nth(materials, 1):text(2) == "Zlib" and
      support.nth(materials, 1):text(3) == "(C) 1995 Jean-loup Gailly and Mark Adler\n",
    "the tool carries the projection's bill of materials")
  local trusted = rows(tmp .. "/carried.db", "SELECT label, hex(der) FROM ca_roots")
  assert(#trusted == 1 and trusted[1]:text(1) == "A Root" and support.nth(trusted, 1):text(2) == "0506",
    "the tool carries the projection's CA roots")
end

--- An edit to a test moves the projection and its signature, but not
--- the database the tool carries, which leaves the test out: it carries
--- none of the projection's `projected` row, so a tool built from the
--- tree before the edit and one built after are the same bytes, and so
--- is what a verdict keyed by them (CI's fixtures) turns on.
local function test_an_edit_to_a_test_moves_nothing_the_tool_carries(tmp: string)
  local root = tmp .. "/a"
  local function edit(body: string)
    assert(Fs.mkdirs(root))
    assert(Fs.write(root .. "/greet_test.tl", table.concat({
      'local greet = require("greet")',
      "-- " .. body,
      "local function test_hello()",
      '  assert(greet.hello() == "hello, world")',
      "end",
      "",
    }, "\n")))
  end
  edit("before")
  local handle = build_and_write(root, "world", tmp .. "/before.db")
  assert(work.close(handle))
  edit("after")
  handle = build_and_write(root, "world", tmp .. "/after.db")
  assert(work.close(handle))
  local signed = projected(tmp .. "/before.db")
  assert(signed ~= "" and projected(tmp .. "/after.db") ~= signed,
    "the edit to the test must move the projection's signature")
  assert(writer.carried(tmp .. "/before.db", tmp .. "/carried_before.db"))
  assert(writer.carried(tmp .. "/after.db", tmp .. "/carried_after.db"))
  assert(projected(tmp .. "/carried_before.db") == "",
    "the tool carries the projection's signature")
  assert(assert(Fs.read(tmp .. "/carried_before.db")) == assert(Fs.read(tmp .. "/carried_after.db")),
    "an edit to a test moved the database the tool carries")
end

--- A projection ships what a reader of it loads -- each module's
--- bytecode and its Teal source, deflated -- and not the Lua tl
--- generated on the way, which only the working database's `compiled`
--- needs.
local function test_a_module_ships_its_bytecode_and_not_its_lua(tmp: string)
  local handle = build_and_write(tmp .. "/a", "world", tmp .. "/out.db")
  assert(work.close(handle))
  local out = assert(Sqlite.open(tmp .. "/out.db"))
  local columns = assert(out:rows(
    "SELECT name FROM pragma_table_info('modules') WHERE name = 'lua'"))
  local rows = assert(out:rows(
    "SELECT length(bytecode) > 0, " ..
      "instr(CAST(inflate(source) AS TEXT), 'hello, world') > 0, " ..
      "instr(CAST(source AS TEXT), 'function greet.hello') = 0 " ..
      "FROM modules WHERE path = 'greet'"))
  assert(out:close())
  assert(#columns == 0, "the shipped modules table carries generated Lua")
  assert(#rows == 1 and rows[1]:integer(1) == 1 and support.nth(rows, 1):integer(2) == 1,
    tostring(#rows))
  assert(support.nth(rows, 1):integer(3) == 1, "the source is stored deflated")
end

--- The zones the working database holds ship in the projection, and are
--- part of what it is a function of: new zones write it again.
local function test_the_zones_ship_and_sign_the_projection(tmp: string)
  local out = tmp .. "/out.db"
  local handle, result = build_and_write(tmp .. "/a", "world", out)
  local before = projected(out)
  assert(work.put_zoneinfo(handle, { ["Test/Zone"] = "TZif\0test", ["A/Zone"] = "TZif a" }))
  assert(writer.write_result(handle, out, result))
  assert(work.close(handle))
  assert(projected(out) ~= before, "new zones sign a new projection")
  local db = assert(Sqlite.open(out))
  local rows = assert(db:rows(
    "SELECT group_concat(name || ' ' || typeof(data) || ' ' || length(data), ',' ORDER BY rowid) " ..
      "FROM zoneinfo"))
  assert(db:close())
  assert(support.nth(rows, 1):text(1) == "A/Zone blob 6,Test/Zone blob 9", support.nth(rows, 1):text(1))
  -- And the tool built from the projection carries them too.
  assert(writer.carried(out, tmp .. "/carried.db"))
  local carried = assert(Sqlite.open(tmp .. "/carried.db"))
  local kept = assert(carried:rows(
    "SELECT group_concat(name || ' ' || typeof(data), ',' ORDER BY rowid) FROM zoneinfo"))
  assert(carried:close())
  assert(support.nth(kept, 1):text(1) == "A/Zone blob,Test/Zone blob", support.nth(kept, 1):text(1))
end

--- The web assets the working database holds ship in the projection and
--- the tool built from it, and are part of what it is a function of.
local function test_the_web_assets_ship_and_sign_the_projection(tmp: string)
  local out = tmp .. "/out.db"
  local handle, result = build_and_write(tmp .. "/a", "world", out)
  local before = projected(out)
  assert(work.put_web_assets(handle, {
    { name = "b.js", data = "bee\0", sha256 = "s2", sha384 = "t2", version = "2" },
    { name = "a.js", data = "ay", sha256 = "s1", sha384 = "t1", version = "1" } }))
  assert(writer.write_result(handle, out, result))
  assert(work.close(handle))
  assert(projected(out) ~= before, "new web assets sign a new projection")
  local function listed(path: string): string
    local db = assert(Sqlite.open(path))
    local rows = assert(db:rows(
      "SELECT group_concat(name || ' ' || typeof(data) || ' ' || length(data) || ' ' || " ..
        "sha256 || ' ' || sha384 || ' ' || version, ',' ORDER BY name) FROM web_assets"))
    assert(db:close())
    return support.nth(rows, 1):text(1)
  end
  local expected = "a.js blob 2 s1 t1 1,b.js blob 4 s2 t2 2"
  assert(listed(out) == expected, listed(out))
  assert(writer.carried(out, tmp .. "/carried.db"))
  assert(listed(tmp .. "/carried.db") == expected, listed(tmp .. "/carried.db"))
end

--- Of a projection's docs, uses and examples, the tool carries what a
--- reader asks it for outside cosmic's own tree -- the public standard
--- library's -- and, of every other doc row, the internal type a
--- public alias names through the module it binds. A dropped module's
--- rows go even so.
local function test_the_carried_docs_are_the_public_standard_library_s(tmp: string)
  local whole = tmp .. "/whole.db"
  local db = assert(schema.hold(assert(Sqlite.open(whole, { writable = true }))))
  for _, statement in ipairs({
      "INSERT INTO modules (path, file, kind, source_hash, key, bytecode, tests, source) " ..
        "VALUES ('cosmic.fs', 'cosmic/fs.tl', 'module', '', '', '', '', ''), " ..
        "('cosmic.fs_example', 'cosmic/fs_example.tl', 'example', '', '', '', '', ''), " ..
        "('internal.build.work', 'internal/build/work.tl', 'module', '', '', '', '', ''), " ..
        "('internal.build.tree', 'internal/build/tree.tl', 'module', '', '', '', '', '')",
      "INSERT INTO docs (module, symbol, source_symbol, exported, kind, signature, " ..
        "text, file, line) VALUES " ..
        "('cosmic.fs', 'Fs.read', 'Fs.read', 1, 'function', '', 'Reads a file.', 'f', 1), " ..
        "('internal.cosmic.fs', 'raw', 'raw', 1, 'function', '', 'Raw.', 'f', 1), " ..
        "('internal.cosmic.fs', 'Stat', 'raw.Stat', 1, 'record', '', 'A stat.', 'f', 1), " ..
        "('internal.cosmic.fs', 'Stat.size', 'raw.Stat.size', 1, 'field', '', 'Its size.', 'f', 1), " ..
        "('internal.cosmic.fs', 'open', 'raw.open', 1, 'field', '', 'Opens.', 'f', 1), " ..
        "('internal.cosmic.fs', 'Other', 'raw.Other', 1, 'record', '', 'Unreached.', 'f', 1), " ..
        "('internal.cosmic.fs', 'Other.n', 'raw.Other.n', 1, 'field', '', 'Unreached.', 'f', 1), " ..
        "('cosmic.fs', 'Fs.Stat', 'Fs.Stat', 1, 'field', 'type Stat = Native.Stat', 'A stat.', " ..
        "'f', 1), " ..
        "('cosmic.fs_example', 'Example.read', 'Example.read', 1, 'function', '', " ..
        "'Shows it.', 'f', 1), " ..
        "('internal.build.work', 'work.open', 'work.open', 1, 'function', '', " ..
        "'Opens the working database.', 'f', 1), " ..
        "('internal.build.tree', 'tree.standing', 'tree.standing', 1, 'function', '', " ..
        "'Whether a tree is cosmic.', 'f', 1)",
      -- The name cosmic.fs binds the internal module to is no spelling of
      -- the module's own.
      "INSERT INTO bound (path, name, requires) VALUES " ..
        "('cosmic.fs', 'Native', 'internal.cosmic.fs'), " ..
        "('cosmic.fs_example', 'Fs', 'cosmic.fs')",
      "INSERT INTO catalog (kind, module, symbol, message, text, file, line) " ..
        "VALUES ('error', 'internal.build.work', 'work.open', 'cannot open', NULL, 'f', 1)",
      "INSERT INTO uses (module, symbol, from_module, from_file, line) VALUES " ..
        "('cosmic.fs', 'read', 'cosmic.fs', 'f', 1), " ..
        "('cosmic.fs', 'read', 'internal.build.work', 'f', 2), " ..
        "('internal.build.tree', 'standing', 'internal.build.work', 'f', 3), " ..
        "('cosmic.fs', 'read', 'cosmic.fs_example', 'f', 4)",
      "INSERT INTO examples (module, name, text, file, line, source) VALUES " ..
        "('cosmic.fs', 'read', 'Reads.', 'f', 1, 'Fs.read(p)'), " ..
        "('internal.build.tree', 'own', 'Owns.', 'f', 1, 'tree.standing(r)')",
      "INSERT INTO links (module, symbol, path, anchor, from_file, line, column, from_module, " ..
        "kind, form, source, text) VALUES " ..
        "('cosmic.fs', 'read', '', '', 'f', 5, 1, 'cosmic.fs', 'symbol', 'shortcut', 'doc', 'r'), " ..
        "('cosmic.fs', 'read', '', '', 'f', 6, 1, 'internal.build.work', 'symbol', 'shortcut', 'doc', 'r'), " ..
        "('', '', 'doc/a.md', '', 'f', 7, 1, 'cosmic.fs', 'file', 'inline', 'doc', 'a'), " ..
        "('cosmic.fs', 'read', '', '', 'f', 8, 1, 'cosmic.fs_example', 'symbol', 'shortcut', " ..
        "'doc', 'r')",
  }) do
    assert(db:exec(statement))
  end
  assert(db:exec("INSERT OR IGNORE INTO public_modules SELECT path FROM (SELECT path FROM modules UNION SELECT module FROM docs " ..
      "UNION SELECT module FROM uses UNION SELECT from_module FROM uses) WHERE " .. symbols.library_modules("path")))
  assert(db:close())
  assert(writer.carried(whole, tmp .. "/carried.db"))
  local out = assert(Sqlite.open(tmp .. "/carried.db"))
  local function column(sql: string): string
    local found = assert(out:rows(
      "SELECT coalesce(group_concat(v, ' '), '') FROM (" .. sql .. ")"))
    return support.nth(found, 1):text(1)
  end
  local docs = column("SELECT module AS v FROM docs ORDER BY id")
  local uses = column("SELECT from_module || '>' || module AS v FROM uses " ..
      "ORDER BY module, symbol, from_module, line")
  local examples = column("SELECT module AS v FROM examples ORDER BY id")
  local bound = column("SELECT path || ':' || name AS v FROM bound ORDER BY path")
  local linked = column("SELECT from_module || ':' || line || '>' || module || path AS v " ..
      "FROM links ORDER BY from_file, line")
  local indexed = column("SELECT d.module AS v FROM docs_fts JOIN docs d " ..
      "ON d.id = docs_fts.rowid WHERE docs_fts MATCH 'opens OR reads' ORDER BY d.id")
  assert(out:close())
  -- The internal rows carried are the nested type and its member, which a
  -- public alias's page lists, not the module's own function or field.
  assert(docs == "cosmic.fs internal.cosmic.fs internal.cosmic.fs cosmic.fs",
    "the docs carried: " .. docs)
  assert(uses == "cosmic.fs>cosmic.fs", "the uses carried: " .. uses)
  assert(examples == "cosmic.fs", "the examples carried: " .. examples)
  assert(bound == "cosmic.fs:Native", "the names bound carried: " .. bound)
  -- A link to a file names one of the tree's own, which a project lacks.
  assert(linked == "cosmic.fs:5>cosmic.fs", "the links carried: " .. linked)
  assert(indexed == "cosmic.fs", "the docs index: " .. indexed)
end

--- An internal type is carried when a public declaration names it through
--- the name its own module binds: as an alias's whole target, or as one of
--- the bases a record or interface lists, and so is each of its members.
--- A name that only ends in the bound one, a
--- binding to another internal module, and a declaration outside the
--- public standard library reach nothing, however many internal rows there
--- are to ask about.
local function test_the_carried_internal_types_are_the_ones_a_public_signature_names(tmp: string)
  local whole = tmp .. "/whole.db"
  local db = assert(schema.hold(assert(Sqlite.open(whole, { writable = true }))))
  local function internal(module: string, type_name: string): string
    return "('" .. module .. "', '" .. type_name .. "', 'raw." .. type_name ..
      "', 1, 'record', '', 'A type.', 'f', 1)"
  end
  for _, statement in ipairs({
      "INSERT INTO docs (module, symbol, source_symbol, exported, kind, signature, " ..
        "text, file, line) VALUES " ..
        internal("internal.cosmic.net", "Alias") .. ", " ..
        internal("internal.cosmic.net", "First") .. ", " ..
        internal("internal.cosmic.net", "Second") .. ", " ..
        internal("internal.cosmic.net", "Suffixed") .. ", " ..
        internal("internal.cosmic.other", "Elsewhere") .. ", " ..
        internal("internal.cosmic.net", "Hidden") .. ", " ..
        internal("internal.cosmic.net", "Base") .. ", " ..
        "('internal.cosmic.net', 'Alias.size', 'raw.Alias.size', 1, 'field', '', " ..
        "'A member.', 'f', 1), " ..
        "('internal.cosmic.net', 'Hidden.size', 'raw.Hidden.size', 1, 'field', '', " ..
        "'Not reached.', 'f', 1), " ..
        "('cosmic.net', 'Net.Alias', 'Net.Alias', 1, 'field', 'type Alias = Native.Alias', " ..
        "'An alias.', 'f', 1), " ..
        "('cosmic.net', 'Net.Options', 'Net.Options', 1, 'record', " ..
        "'record Options is Native.First, Native.Second', 'Options.', 'f', 1), " ..
        "('cosmic.net', 'Net.Suffixed', 'Net.Suffixed', 1, 'field', " ..
        "'type Suffixed = NotNative.Suffixed', 'Not it.', 'f', 1), " ..
        "('cosmic.net', 'Net.Elsewhere', 'Net.Elsewhere', 1, 'field', " ..
        "'type Elsewhere = Native.Elsewhere', 'Not it.', 'f', 1), " ..
        "('internal.build.net', 'net.Hidden', 'net.Hidden', 1, 'field', " ..
        "'type Hidden = Native.Hidden', 'Not public.', 'f', 1), " ..
        "('cosmic.net', 'Net.Shape', 'Net.Shape', 1, 'interface', " ..
        "'interface Shape is Native.Base', 'A shape.', 'f', 1), " ..
        -- A module its closed directory keeps, which the projection does not record as public.
        internal("cosmic.net.wire", "Frame") .. ", " ..
        internal("cosmic.net.wire", "Unreached") .. ", " ..
        "('cosmic.net.wire', 'Frame.size', 'raw.Frame.size', 1, 'field', '', 'A member.', 'f', 1), " ..
        "('cosmic.net', 'Net.Frame', 'Net.Frame', 1, 'field', 'type Frame = Wire.Frame', 'A frame.', 'f', 1)",
      "INSERT INTO bound (path, name, requires) VALUES " ..
        "('cosmic.net', 'Native', 'internal.cosmic.net'), " ..
        "('cosmic.net', 'Wire', 'cosmic.net.wire'), " ..
        "('internal.build.net', 'Native', 'internal.cosmic.net')",
  }) do
    assert(db:exec(statement))
  end
  assert(db:exec("INSERT OR IGNORE INTO public_modules SELECT path FROM (SELECT path FROM modules UNION SELECT module FROM docs " ..
      "UNION SELECT module FROM uses UNION SELECT from_module FROM uses) WHERE " .. symbols.library_modules("path")))
  assert(db:exec("DELETE FROM public_modules WHERE path = 'cosmic.net.wire'"))
  assert(db:close())
  assert(writer.carried(whole, tmp .. "/carried.db"))
  local out = assert(Sqlite.open(tmp .. "/carried.db"))
  local found = assert(out:rows(
    "SELECT coalesce(group_concat(symbol, ' '), '') FROM (SELECT symbol FROM docs " ..
      "WHERE module LIKE 'internal.cosmic.%' ORDER BY id)"))
  local kept = assert(out:rows(
    "SELECT coalesce(group_concat(symbol, ' '), '') FROM (SELECT symbol FROM docs " ..
      "WHERE module = 'cosmic.net.wire' ORDER BY id)"))
  assert(out:close())
  assert(support.nth(kept, 1):text(1) == "Frame Frame.size",
    "the types of a module its directory keeps, where a public alias names them: " .. support.nth(kept, 1):text(1))
  assert(support.nth(found, 1):text(1) == "Alias First Second Base Alias.size", "the internal types carried: " .. support.nth(found, 1):text(1))
end

--- A user guide is a generated test module, which the tool does not
--- carry, but its prose is what `cosmic docs quickstart` shows:
--- its own doc row is carried, not the helpers its module declares, and
--- a guide under `doc/guides/internal/` is left to the tree.
local function test_the_carried_docs_hold_the_user_guides_prose(tmp: string)
  local whole = tmp .. "/whole.db"
  local db = assert(schema.hold(assert(Sqlite.open(whole, { writable = true }))))
  for _, statement in ipairs({
      "INSERT INTO modules (path, file, kind, source_hash, key, bytecode, tests, source) " ..
        "VALUES ('doc.guides.quickstart', 'doc/guides/quickstart.md', 'test', '', '', '', '', ''), " ..
        "('doc.guides.internal.portable-runtime', 'doc/guides/internal/portable-runtime.md', 'test', '', '', '', '', '')",
      "INSERT INTO docs (module, symbol, source_symbol, exported, kind, signature, " ..
        "text, file, line) VALUES " ..
        "('doc.guides.quickstart', '', '', 1, 'module', '', 'A tour.', 'f', 1), " ..
        "('doc.guides.quickstart', '__doctest_write', '__doctest_write', 0, 'function', '', " ..
        "'A helper.', 'f', 1), " ..
        "('doc.guides.internal.portable-runtime', '', '', 1, 'module', '', 'How it is built.', 'f', 1), " ..
        "('doc.guides.newcomer', '', '', 1, 'module', '', 'Named in no list.', 'f', 1)",
  }) do
    assert(db:exec(statement))
  end
  assert(db:exec("INSERT OR IGNORE INTO public_modules SELECT path FROM (SELECT path FROM modules UNION SELECT module FROM docs " ..
      "UNION SELECT module FROM uses UNION SELECT from_module FROM uses) WHERE " .. symbols.library_modules("path")))
  assert(db:close())
  assert(writer.carried(whole, tmp .. "/carried.db"))
  local out = assert(Sqlite.open(tmp .. "/carried.db"))
  local found = assert(out:rows(
    "SELECT coalesce(group_concat(module || '|' || text, ' '), '') FROM docs"))
  assert(out:close())
  assert(support.nth(found, 1):text(1) == "doc.guides.quickstart|A tour. doc.guides.newcomer|Named in no list.",
    support.nth(found, 1):text(1))
end

--- Rebuilding the projection from the same source assigns the same
--- rowids regardless of the output path or the working database.
local function test_a_project_is_reproducible(tmp: string)
  assert(work.close((build_and_write(tmp .. "/one", "world", tmp .. "/one.db"))))
  assert(work.close((build_and_write(tmp .. "/two", "world", tmp .. "/two.db"))))
  assert(assert(Fs.read(tmp .. "/one.db")) == assert(Fs.read(tmp .. "/two.db")),
    "equivalent projects produced different projections")
end

--- The compressed sources a projection ships are kept in the working
--- database by source, so an edit compresses only what it changed: a
--- projection written again after one is the very bytes a fresh working
--- database writes, carries the edited text and not the old, and the
--- cache holds no source the tree no longer has.
local function test_an_edited_source_is_not_served_from_the_deflate_cache(tmp: string)
  local handle = build_and_write(tmp .. "/a", "world", tmp .. "/first.db")
  local before = assert(handle.db:rows("SELECT count(*) FROM deflated"))
  assert(assert(before[1]):integer(1) ~= 0, "writing a projection fills the cache")

  support.write_project(tmp .. "/a", "moon")
  assert(work.stage(handle, { own = false }))
  local result = assert(importer.compile(handle, "writer-test"))
  assert(writer.write_result(handle, tmp .. "/second.db", result))
  local stale = assert(handle.db:rows(
    "SELECT count(*) FROM deflated WHERE source_hash NOT IN (SELECT source_hash FROM inputs)"))
  assert(assert(stale[1]):integer(1) == 0, "the cache holds a source no input has")
  assert(work.close(handle))

  assert(work.close((build_and_write(tmp .. "/b", "moon", tmp .. "/fresh.db"))))
  assert(assert(Fs.read(tmp .. "/second.db")) == assert(Fs.read(tmp .. "/fresh.db")),
    "a projection served from the cache differs from a fresh one")
  local out = assert(Sqlite.open(tmp .. "/second.db"))
  local rows = assert(out:rows(
    "SELECT instr(CAST(inflate(source) AS TEXT), 'hello, moon') > 0, " ..
      "instr(CAST(inflate(source) AS TEXT), 'hello, world') > 0 " ..
      "FROM modules WHERE path = 'greet'"))
  assert(out:close())
  local shipped = assert(rows[1])
  assert(shipped:integer(1) == 1 and shipped:integer(2) == 0, "the edited source was not shipped")
end

--- A compressed source is kept for the core that compressed it: a
--- projection written by a core of another image never ships bytes the
--- first made, and the cache drops what that core made.
local function test_a_source_is_deflated_again_by_a_core_of_another_image(tmp: string)
  local handle = build_and_write(tmp .. "/a", "world", tmp .. "/first.db")
  assert(handle.db:exec("UPDATE deflated SET data = x'00'"))
  assert(handle.db:exec("INSERT OR REPLACE INTO meta (key, value) VALUES ('image_hash', 'other-core')"))
  assert(work.stage(handle, { own = false }))
  local result = assert(importer.compile(handle, "writer-test"))
  assert(writer.write_result(handle, tmp .. "/second.db", result))
  local cores = assert(handle.db:rows("SELECT DISTINCT core FROM deflated"))
  assert(#cores == 1 and assert(cores[1]):text(1) == "6f746865722d636f7265",
    "the cache holds a core's bytes that is not the writing core's")
  assert(work.close(handle))
  local out = assert(Sqlite.open(tmp .. "/second.db"))
  local rows = assert(out:rows(
    "SELECT instr(CAST(inflate(source) AS TEXT), 'hello, world') > 0 FROM modules WHERE path = 'greet'"))
  assert(out:close())
  assert(assert(rows[1]):integer(1) == 1, "another core's compressed source was shipped")
end

--- The bytecode a projection ships is kept in the working database by
--- compile key, as `string.dump` wrote it: its modules carry the kept
--- bytes, an edit's compile is kept and the old one dropped. No core's
--- compressor made them, so none is another core's to refuse: what a core
--- of another image deflates again is the sources
--- ([`test_a_source_is_deflated_again_by_a_core_of_another_image`]).
local function test_bytecode_is_kept_once_per_compile(tmp: string)
  local handle = build_and_write(tmp .. "/a", "world", tmp .. "/first.db")
  local keys = assert(handle.db:rows("SELECT count(*), sum(substr(data, 1, 4) = CAST(x'1b4c7561' AS BLOB)) FROM kept_bytecode"))
  assert(assert(keys[1]):integer(1) ~= 0, "writing a projection keeps its bytecode")
  assert(assert(keys[1]):integer(1) == assert(keys[1]):integer(2), "each is a chunk as it was dumped")

  -- Bytes the table holds are what ships: a planted row would show.
  assert(handle.db:exec("UPDATE kept_bytecode SET data = x'00'"))
  assert(work.stage(handle, { own = false }))
  local result = assert(importer.compile(handle, "writer-test"))
  assert(writer.write_result(handle, tmp .. "/planted.db", result))
  local planted = assert(Sqlite.open(tmp .. "/planted.db"))
  local shipped = assert(planted:rows(
    "SELECT count(*) FROM modules WHERE bytecode = x'00'"))
  assert(planted:close())
  assert(assert(shipped[1]):integer(1) ~= 0, "a kept chunk was not shipped")
  assert(handle.db:exec("DELETE FROM kept_bytecode"))

  support.write_project(tmp .. "/a", "moon")
  assert(work.stage(handle, { own = false }))
  result = assert(importer.compile(handle, "writer-test"))
  assert(writer.write_result(handle, tmp .. "/second.db", result))
  local stale = assert(handle.db:rows(
    "SELECT count(*) FROM kept_bytecode WHERE key NOT IN (SELECT key FROM plan)"))
  assert(assert(stale[1]):integer(1) == 0, "the table holds a compile no module names")
  assert(work.close(handle))

  assert(work.close((build_and_write(tmp .. "/b", "moon", tmp .. "/fresh.db"))))
  local second = assert(Sqlite.open(tmp .. "/second.db"))
  local fresh = assert(Sqlite.open(tmp .. "/fresh.db"))
  local function chunks(db: Sqlite.Handle): string
    local rows = assert(db:rows(
      "SELECT group_concat(hex(chunk(bytecode)), ',') FROM (SELECT bytecode FROM modules ORDER BY path)"))
    return assert(rows[1]):text(1)
  end
  assert(chunks(second) == chunks(fresh), "a projection served from the kept bytecode ships other than a fresh one")
  assert(second:close())
  assert(fresh:close())
end

--- A declaration has no code to run, so its documentation and the links in it are rows of the declaration's file.
local function test_a_declarations_docs_and_links_are_attributed_to_its_file(tmp: string)
  local db = fixture.database(tmp, {
    ["dep.tl"] = "local record Dep\n  declared: integer\nend\nreturn Dep\n",
    ["foo.d.tl"] = '--- @kind binding\nlocal Dep = require("dep")\n' ..
      "--- Public interface.\n--- See [`Dep.declared`].\nlocal record Foo\n  answer: integer\nend\nreturn Foo\n",
  })
  local docs = assert(db:rows("SELECT file, text FROM docs WHERE module = 'foo' AND symbol = 'Foo'"))
  assert(#docs == 1 and docs[1]:text(1) == "foo.d.tl" and support.nth(docs, 1):text(2):find("Public interface.", 1, true) ~= nil)
  local links = assert(db:rows(
    "SELECT module, symbol, from_file FROM links WHERE from_module = 'foo'"))
  assert(#links == 1 and links[1]:text(1) == "dep" and support.nth(links, 1):text(2) == "declared" and
      support.nth(links, 1):text(3) == "foo.d.tl")
  assert(support.nth(assert(db:rows("SELECT count(*) FROM modules WHERE path = 'foo'")), 1):integer(1) == 0,
    "a declaration is no module to run")
  assert(db:close())
end

--- The uses in a guide are at the guide's own lines, and those of the helpers written around its examples are none.
local function test_a_guide_s_uses_are_at_its_own_lines(tmp: string)
  local db = fixture.compiled(tmp, {
    ["dep.tl"] = "local record Dep\n  record Box\n    size: integer\n  end\n  make: function(): Dep.Box\nend\n" ..
      "function Dep.make(): Dep.Box\n  return { size = 1 }\nend\nreturn Dep\n",
    ["doc/guides/tour.md"] = table.concat({
      "# A tour", "", "<!-- policy: timeout = 5 -->", "",
      "```teal file=a.txt", "hi", "```", "",
      "```teal", 'local Dep = require("dep")', "local box = Dep.make()", "```", "",
      "Then:", "", "```teal continue", "", "print(box.size)", "```", "",
      "```output", "1", "```", "",
    }, "\n"),
  })
  local rows = assert(db:rows("SELECT module || ' ' || symbol || ' ' || line FROM uses " ..
      "WHERE from_module = 'doc.guides.tour' ORDER BY line, module, symbol"))
  local found: mut {string} = {}
  for _, row in ipairs(rows) do
    found[#found + 1] = row:text(1)
  end
  assert(table.concat(found, ", ") == "cosmic.test policy 3, dep  10, dep make 11, dep Box.size 18", table.concat(found, ", "))
  assert(db:close())
end

--- No use of a template is past its last line, where the module made of it ends.
local function test_a_template_s_uses_are_at_its_own_lines(tmp: string)
  local db = fixture.compiled(tmp, {
    ["data.tl"] = "local record Data\n  record Page\n    title: string\n  end\nend\nreturn Data\n",
    ["ended.tmpl"] = "{{type Page from data}}{{mode text}}\n<p>{{.title}}</p>\n",
    ["open.tmpl"] = "{{type Page from data}}{{mode text}}\n<p>{{.title}}</p>",
  })
  for _, from in ipairs({ "ended", "open" }) do
    local row = assert(db:one("SELECT max(line) FROM uses WHERE from_module = ?1 AND module = 'data'", { { text = from } }))
    assert(row:integer(1) == 2, from .. ": " .. tostring(row:integer(1)))
  end
  assert(db:close())
end

--- A module's edge to a name the plan does not ship, a declaration with
--- no implementation, is kept for the checker in `decl_imports` and
--- left out of `imports`, which the program's closures are made of.
local function test_an_edge_to_a_declaration_is_kept_beside_the_runtime_edges(tmp: string)
  local db = fixture.database(tmp, {
    ["only.d.tl"] = "--- @kind binding\nlocal record Only\n  n: integer\nend\nreturn Only\n",
    ["dep.tl"] = "local record Dep\nend\nreturn Dep\n",
    ["paired.d.tl"] = '--- @kind binding\nlocal type Dep = require("dep")\nlocal record Paired\n  dep: Dep\nend\nreturn Paired\n',
    ["foo.tl"] = 'local type Only = require("only")\nlocal Dep = require("dep")\n' ..
      "local record Foo\n  only: Only\nend\nreturn Foo\n",
  })
  local function names(table_name: string): string
    local rows = assert(db:rows(
      "SELECT requires FROM " .. table_name .. " WHERE path = 'foo' AND requires <> '' " ..
        "ORDER BY requires"))
    local out: mut {string} = {}
    for index, row in ipairs(rows) do
      out[index] = row:text(1)
    end
    return table.concat(out, ",")
  end
  assert(names("imports") == "dep", names("imports"))
  assert(names("decl_imports") == "dep,only", names("decl_imports"))
  local paired = assert(db:rows(
    "SELECT requires FROM decl_imports WHERE path = 'paired' AND requires <> ''"))
  assert(#paired == 1 and paired[1]:text(1) == "dep", "a declaration keeps its edges")
  local leaf = assert(db:rows(
    "SELECT requires FROM decl_imports WHERE path = 'dep'"))
  assert(#leaf == 1 and leaf[1]:text(1) == "", "a module with no edge has the empty row")
  assert(db:close())
end

--- A projection failure rolls back the working transaction and discards
--- the attached snapshot, so the same handle can stage and publish again.
local function test_a_failed_projection_can_be_retried(tmp: string)
  support.write_project(tmp, "retry")
  local handle = assert(work.open(tmp))
  assert(work.stage(handle, { own = false }))
  local result = assert(importer.compile(handle, "writer-test"))
  assert(handle.db:exec("DROP TABLE compiled"))
  local out = tmp .. "/out.db"
  local written, trouble = writer.write_result(handle, out, result)
  assert(not written and trouble:find("compiled", 1, true) ~= nil, trouble)
  assert(not handle.inside, "the failed projection left its transaction open")
  assert(not assert(Fs.status(out)).exists, "the failed projection published a file")
  assert(handle.db:exec("ATTACH ':memory:' AS out")) -- the failed snapshot stayed attached
  assert(handle.db:exec("DETACH out"))
  assert(work.begin(handle))
  assert(work.stage(handle, { own = false }))
  local retried = assert(importer.compile(handle, "writer-test"))
  assert(writer.write_result(handle, out, retried))
  assert(work.close(handle))
  assert(projected(out) ~= "", "the retry did not publish a signed projection")
end

--- Writes the static files of the project at `root`: text worth gzipping,
--- an image, and Teal and a template that are assets, not modules.
local function write_static(root: string, css: string)
  assert(Fs.mkdirs(root .. "/static/css"))
  assert(Fs.mkdirs(root .. "/static/.hidden"))
  assert(Fs.write(root .. "/static/css/app.css", css))
  assert(Fs.write(root .. "/static/logo.png", "\137PNG\0\1\2"))
  assert(Fs.write(root .. "/static/notes.tl", "this is no Teal, and no module {{"))
  assert(Fs.write(root .. "/static/page.tmpl", "{{ this is no template"))
  assert(Fs.write(root .. "/static/.hidden/secret", "x"))
end

--- Compiles the project at `root` and writes its projection to `out`.
local function write_projection(root: string, out: string)
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = false }))
  local result = assert(importer.compile(handle, "writer-test"))
  assert(writer.write_result(handle, out, result))
  assert(work.close(handle))
end

--- The files under `static/` are the projection's `payload`, with the
--- hash, type, gzip and zstd a program serves them by; a `.tl` or `.tmpl`
--- under it is an asset and no module, and a hidden file is left out.
local function test_static_files_ship_as_payload_not_as_modules(tmp: string)
  local css = ("a { color: red }\n"):rep(200)
  support.write_project(tmp .. "/p", "world")
  write_static(tmp .. "/p", css)
  write_projection(tmp .. "/p", tmp .. "/p.db")
  local db = assert(Sqlite.open(tmp .. "/p.db"))
  local rows = assert(db:rows(
    "SELECT path, sha256, type, gzip IS NOT NULL, length(data), zstd IS NOT NULL FROM payload ORDER BY path"))
  assert(#rows == 4, tostring(#rows) .. " payload rows")
  assert(support.nth(rows, 1):text(1) == "css/app.css" and support.nth(rows, 1):text(2) == Hash.hex_sha256(css))
  assert(support.nth(rows, 1):text(3) == "text/css; charset=utf-8" and support.nth(rows, 1):integer(4) == 1 and support.nth(rows, 1):integer(5) == #css)
  assert(support.nth(rows, 1):integer(6) == 1 and support.nth(rows, 2):integer(6) == 0 and support.nth(rows, 3):integer(6) == 0,
    "zstd is held for the stylesheet alone, as gzip is")
  assert(support.nth(rows, 2):text(1) == "logo.png" and support.nth(rows, 2):text(3) == "image/png" and support.nth(rows, 2):integer(4) == 0)
  assert(support.nth(rows, 3):text(1) == "notes.tl" and support.nth(rows, 3):text(3) == "application/octet-stream")
  assert(support.nth(rows, 4):text(1) == "page.tmpl")
  local packed = assert(db:rows("SELECT gzip FROM payload WHERE path = 'css/app.css'"))
  assert(assert(Compress.decode("gzip", support.nth(packed, 1):blob(1))) == css)
  local squeezed = assert(db:rows("SELECT zstd FROM payload WHERE path = 'css/app.css'"))
  local expanded = assert(Stream.run(assert(Compress.decoder("zstd")), support.nth(squeezed, 1):blob(1)))
  assert(expanded == css and #support.nth(squeezed, 1):blob(1) < #css)
  local bytes = assert(db:rows("SELECT data FROM payload WHERE path = 'logo.png'"))
  assert(support.nth(bytes, 1):blob(1) == "\137PNG\0\1\2", "binary bytes, a NUL among them, are kept")
  local modules = assert(db:rows(
    "SELECT count(*) FROM modules WHERE path LIKE 'static%' OR path LIKE '%notes%' OR path LIKE '%page%'"))
  assert(support.nth(modules, 1):integer(1) == 0)
  assert(db:close())
end

--- Equal trees project equal bytes, and an edit to an asset moves the
--- projection although no module changed.
local function test_an_edit_to_an_asset_moves_the_projection(tmp: string)
  for _, name in ipairs({ "one", "two" }) do
    support.write_project(tmp .. "/" .. name, "world")
    write_static(tmp .. "/" .. name, "body {}")
    write_projection(tmp .. "/" .. name, tmp .. "/" .. name .. ".db")
  end
  assert(assert(Fs.read(tmp .. "/one.db")) == assert(Fs.read(tmp .. "/two.db")), "equal trees, unequal projections")
  local before = projected(tmp .. "/one.db")
  assert(Fs.write(tmp .. "/one/static/css/app.css", "body { margin: 0 }"))
  write_projection(tmp .. "/one", tmp .. "/one.db")
  assert(projected(tmp .. "/one.db") ~= before)
  local db = assert(Sqlite.open(tmp .. "/one.db"))
  local rows = assert(db:rows("SELECT data FROM payload WHERE path = 'css/app.css'"))
  assert(support.nth(rows, 1):bytes(1) == "body { margin: 0 }")
  assert(db:close())
end

--- Writes the projection of the tree `handle` holds to `out`.
local function write_again(handle: work.Handle, out: string)
  assert(work.stage(handle, { own = false }))
  local result = assert(importer.compile(handle, "writer-test"))
  assert(writer.write_result(handle, out, result))
end

--- The text of the first column of the one row `sql` finds in `db`.
local function scalar(db: Sqlite.Handle, sql: string): string
  return (assert(support.nth(assert(db:rows(sql)), 1):as_text(1), sql .. " is NULL"))
end

--- The integer of the first column of the one row `sql` finds in `db`: a count or a truth.
local function integer_of(db: Sqlite.Handle, sql: string): integer
  return support.nth(assert(db:rows(sql)), 1):integer(1)
end

--- The `column` a projection at `out` ships for `path`.
local function shipped_column(out: string, column: string, path: string): string
  local db = assert(Sqlite.open(out))
  local packed = scalar(db, "SELECT " .. column .. " FROM payload WHERE path = '" .. path .. "'")
  assert(db:close())
  return packed
end

--- The gzip a projection at `out` ships for `path`.
local function shipped_gzip(out: string, path: string): string
  return shipped_column(out, "gzip", path)
end

--- A write compresses the static files it has not compressed before, and
--- only those: the pair is kept by the file's path and bytes, the mime
--- rules and the core. Reuse is told by marking the kept gzip: a file served
--- from the cache ships the mark, one compressed afresh ships real gzip. An
--- edited file is compressed again alone, a change to the rules compresses
--- all, and what no file uses is dropped. The projection is the bytes an
--- uncached write gives.
local function test_static_files_are_compressed_once_per_content(tmp: string)
  support.write_project(tmp .. "/p", "world")
  write_static(tmp .. "/p", ("a { color: red }\n"):rep(200))
  assert(Fs.write(tmp .. "/p/static/other.css", ("b { color: blue }\n"):rep(200)))
  local handle = assert(work.open(tmp .. "/p"))

  write_again(handle, tmp .. "/cold.db")
  assert(integer_of(handle.db, "SELECT count(*) FROM compressed") == 5, "a cold write keeps every file")
  assert(integer_of(handle.db, "SELECT count(*) FROM compressed WHERE gzip IS NULL AND zstd IS NULL") == 3,
    "a file not worth compressing is kept as NULLs")

  assert(handle.db:exec("UPDATE compressed SET gzip = x'6d61726b', zstd = x'7a6d61726b' WHERE gzip IS NOT NULL"))
  write_again(handle, tmp .. "/warm.db")
  assert(shipped_gzip(tmp .. "/warm.db", "css/app.css") == "mark", "a warm write compressed again")
  assert(shipped_gzip(tmp .. "/warm.db", "other.css") == "mark", "a warm write compressed again")
  assert(shipped_column(tmp .. "/warm.db", "zstd", "css/app.css") == "zmark", "a warm write zstd-compressed again")
  assert(shipped_column(tmp .. "/warm.db", "zstd", "other.css") == "zmark", "a warm write zstd-compressed again")

  assert(Fs.write(tmp .. "/p/static/other.css", ("c { color: green }\n"):rep(200)))
  write_again(handle, tmp .. "/edit.db")
  assert(shipped_gzip(tmp .. "/edit.db", "css/app.css") == "mark", "an edit compressed an unchanged file")
  assert(shipped_gzip(tmp .. "/edit.db", "other.css") ~= "mark", "an edited file came from the cache")
  assert(integer_of(handle.db, "SELECT count(*) FROM compressed") == 5, "the edited file's old row stayed")

  assert(handle.db:exec("UPDATE compressed SET rules = 'older rules', gzip = x'6d61726b' WHERE gzip IS NOT NULL"))
  write_again(handle, tmp .. "/rules.db")
  assert(shipped_gzip(tmp .. "/rules.db", "css/app.css") ~= "mark", "rows of other rules were served")
  assert(integer_of(handle.db, "SELECT count(*) FROM compressed WHERE rules = 'older rules'") == 0,
    "the old rules' rows stayed")

  assert(handle.db:exec("UPDATE compressed SET core = 'another core', gzip = x'6d61726b' WHERE gzip IS NOT NULL"))
  write_again(handle, tmp .. "/core.db")
  assert(shipped_gzip(tmp .. "/core.db", "css/app.css") ~= "mark", "another core's rows were served")
  assert(integer_of(handle.db, "SELECT count(*) FROM compressed WHERE core = 'another core'") == 0,
    "another core's rows stayed")

  assert(Fs.remove(tmp .. "/p/static/other.css"))
  write_again(handle, tmp .. "/gone.db")
  assert(integer_of(handle.db, "SELECT count(*) FROM compressed WHERE path = 'static/other.css'") == 0,
    "a row no file uses was kept")
  assert(work.close(handle))

  local fresh = assert(work.open(tmp .. "/p"))
  write_again(fresh, tmp .. "/fresh.db")
  assert(work.close(fresh))
  assert(assert(Fs.read(tmp .. "/gone.db")) == assert(Fs.read(tmp .. "/fresh.db")), "a cached write differs from an uncached one")
end

--- A warm write ships a file not worth compressing as a cold one does,
--- with NULL variants, not the empty ones a text read of its NULL cached
--- row would give: the projection is the bytes a cold write of an equal
--- tree gives.
local function test_a_warm_write_keeps_null_variants_null(tmp: string)
  for _, name in ipairs({ "cold", "warm" }) do
    support.write_project(tmp .. "/" .. name, "world")
    write_static(tmp .. "/" .. name, ("a { color: red }\n"):rep(200))
  end
  write_projection(tmp .. "/cold", tmp .. "/cold.db")
  local handle = assert(work.open(tmp .. "/warm"))
  write_again(handle, tmp .. "/first.db")
  assert(integer_of(handle.db, "SELECT count(*) FROM compressed WHERE path = 'static/logo.png' AND gzip IS NULL AND zstd IS NULL") == 1,
    "the cache holds no NULL row for the image")
  write_again(handle, tmp .. "/warm.db")
  assert(work.close(handle))
  local db = assert(Sqlite.open(tmp .. "/warm.db"))
  assert(integer_of(db, "SELECT gzip IS NULL AND zstd IS NULL FROM payload WHERE path = 'logo.png'") == 1,
    "a warm write shipped empty variants")
  assert(integer_of(db, "SELECT count(*) FROM payload WHERE gzip = '' OR zstd = ''") == 0, "a warm write shipped empty variants")
  assert(db:close())
  assert(assert(Fs.read(tmp .. "/warm.db")) == assert(Fs.read(tmp .. "/cold.db")), "a warm write differs from a cold one")
end

--- A checkout that has not compressed a static file takes the pair another checkout kept in the cache they share
--- ([`internal.build.shared_compiles`]), and one it compresses itself is kept there for the next: a fresh worktree compresses
--- only what no sibling has. A shared row that does not hold what its digest says is a miss, and is dropped.
local function test_static_files_compressed_in_one_checkout_serve_another(tmp: string)
  local environment = { COSMIC_BUILD_CACHE = tmp .. "/cache/cache.db" }
  local function write_shared(root: string, out: string)
    support.write_project(root, "world")
    write_static(root, ("a { color: red }\n"):rep(200))
    local handle = assert(work.open(root))
    assert(work.stage(handle, { own = false }))
    local result = assert(importer.compile(handle, "writer-test", false, shared_compiles.for_build(environment)))
    assert(writer.write_result(handle, out, result))
    assert(work.close(handle))
  end
  local table_name = cache_formats.compressed
  write_shared(tmp .. "/a", tmp .. "/a.db")
  local cache = assert(shared_compiles.open(tmp .. "/cache/cache.db"))
  local kept = integer_of(cache.db, "SELECT count(*) FROM " .. table_name)
  assert(kept == 4, "the cold write kept each static file in the shared cache: " .. tostring(kept))
  -- The pair of app.css is marked, as only a row taken from the cache would ship it.
  local key = assert(support.nth(assert(cache.db:rows("SELECT path, sha256, rules, core FROM " .. table_name ..
      " WHERE gzip IS NOT NULL")), 1))
  local marked: importer.Shared.Compressed = { path = key:text(1), sha256 = key:text(2), rules = key:text(3),
    core = key:text(4), gzip = "mark", zstd = "zmark" }
  assert(cache.db:exec("DELETE FROM " .. table_name .. " WHERE gzip IS NOT NULL"))
  -- Kept now: a row unused for thirty days goes when the next build settles.
  assert(shared_compiles.keep_compressed(cache, { marked }, {}, Clock.now_ns()))
  shared_compiles.close(cache)
  write_shared(tmp .. "/b", tmp .. "/b.db")
  assert(shipped_gzip(tmp .. "/b.db", "css/app.css") == "mark", "a fresh checkout compressed what the cache held")
  assert(shipped_column(tmp .. "/b.db", "zstd", "css/app.css") == "zmark", "a fresh checkout zstd-compressed again")
  -- A row whose bytes moved under its digest is compressed afresh, and the row the write made stands in its place.
  cache = assert(shared_compiles.open(tmp .. "/cache/cache.db"))
  assert(cache.db:exec("UPDATE " .. table_name .. " SET gzip = x'6261646d61726b' WHERE gzip IS NOT NULL"))
  shared_compiles.close(cache)
  write_shared(tmp .. "/c", tmp .. "/c.db")
  assert(shipped_gzip(tmp .. "/c.db", "css/app.css") == shipped_gzip(tmp .. "/a.db", "css/app.css"),
    "a damaged shared row was served")
  assert(shipped_column(tmp .. "/c.db", "zstd", "css/app.css") == shipped_column(tmp .. "/a.db", "zstd", "css/app.css"),
    "a damaged shared row was served")
  cache = assert(shared_compiles.open(tmp .. "/cache/cache.db"))
  assert(integer_of(cache.db, "SELECT count(*) FROM " .. table_name .. " WHERE gzip = x'6261646d61726b'") == 0,
    "the damaged row stayed")
  assert(integer_of(cache.db, "SELECT count(*) FROM " .. table_name .. " WHERE gzip IS NOT NULL") == 1,
    "the write did not keep its own pair")
  shared_compiles.close(cache)
end

--- A tree with no `static/` has an empty payload.
local function test_a_tree_without_static_has_no_payload(tmp: string)
  support.write_project(tmp .. "/p", "world")
  write_projection(tmp .. "/p", tmp .. "/p.db")
  local db = assert(Sqlite.open(tmp .. "/p.db"))
  local rows = assert(db:rows("SELECT count(*) FROM payload"))
  assert(support.nth(rows, 1):integer(1) == 0)
  assert(db:close())
end
