--- [`internal.build.code_hash`]'s `identity`, the one way each identity of the code that reads names its modules: by name and
--- code text, so that a comment or layout moves no key and an edit to the code does.
local CodeHash = require("internal.build.code_hash")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local identity = require("internal.build.identity")
local importer = require("internal.build.importer")
local support = require("internal.build.test_support_fixture")
local work = require("internal.build.work")
local writer = require("internal.build.writer")

Test.policy{ grants = { { path = "core/process.h", letters = "r" }, { path = "lang/prelude.d.tl", letters = "r" },
  { path = "lang/stdlib.d.tl", letters = "r" } } }

local function named_of(sources: {string:string}): function(name: string): string?, string
  return function(name: string): string?, string
    return sources[name], ""
  end
end

local function hash_of(sources: {string:string}, names: {string}): string
  local hash, trouble = CodeHash.identity({ names = names, hash = CodeHash.of(named_of(sources)) })
  assert(hash ~= nil, trouble)
  return hash
end

local function test_a_comment_or_layout_moves_no_identity()
  local names = { "internal.build.a", "internal.build.b" }
  local plain = hash_of({ ["internal.build.a"] = "local x = 1\nreturn x\n", ["internal.build.b"] = "return 2\n" }, names)
  local commented = hash_of({ ["internal.build.a"] = "-- a note\nlocal x =   1\nreturn x -- why\n", ["internal.build.b"] = "return 2\n" }, names)
  assert(plain == commented, "a comment and spaces moved the identity")
  local edited = hash_of({ ["internal.build.a"] = "local x = 2\nreturn x\n", ["internal.build.b"] = "return 2\n" }, names)
  assert(plain ~= edited, "an edit to the code left the identity where it was")
end

local function test_the_order_of_the_names_moves_no_identity()
  local sources = { ["internal.build.a"] = "return 1\n", ["internal.build.b"] = "return 2\n" }
  assert(hash_of(sources, { "internal.build.a", "internal.build.b" }) == hash_of(sources, { "internal.build.b", "internal.build.a" }),
    "the order of the names moved the identity")
end

local function test_a_module_moved_to_another_name_moves_the_identity()
  assert(hash_of({ ["internal.build.a"] = "return 1\n" }, { "internal.build.a" }) ~= hash_of({ ["internal.build.b"] = "return 1\n" }, { "internal.build.b" }),
    "the identity names the code alone, not the module that holds it")
end

local function test_the_head_is_held()
  local sources = { ["internal.build.a"] = "return 1\n" }
  local one, _ = CodeHash.identity({ names = { "internal.build.a" }, hash = CodeHash.of(named_of(sources)), head = "basis 1" })
  local two, _ = CodeHash.identity({ names = { "internal.build.a" }, hash = CodeHash.of(named_of(sources)), head = "basis 2" })
  assert(one ~= nil and two ~= nil and one ~= two, "the head is not in the identity")
end

local function test_the_tail_is_held()
  local hash = CodeHash.of(named_of({ ["internal.build.a"] = "return 1\n" }))
  local one, _ = CodeHash.identity({ names = { "internal.build.a" }, hash = hash, tail = "image 1" })
  local two, _ = CodeHash.identity({ names = { "internal.build.a" }, hash = hash, tail = "image 2" })
  assert(one ~= nil and two ~= nil and one ~= two, "the tail is not in the identity")
end

local function test_a_module_with_no_source_is_left_out_or_names_the_binary()
  local sources = { ["internal.build.a"] = "return 1\n" }
  assert(hash_of(sources, { "internal.build.a", "cosmic.native" }) == hash_of(sources, { "internal.build.a" }),
    "a module with no source moved the identity")
  local whole, _ = CodeHash.identity({ names = { "internal.build.a", "cosmic.native" }, hash = CodeHash.of(named_of(sources)), whole = true })
  assert(whole == CodeHash.whole(), "a module with no source did not name the binary whole: " .. tostring(whole))
end

local function test_a_refused_module_refuses_the_identity()
  local hash, trouble = CodeHash.identity({ names = { "internal.build.a" }, hash = CodeHash.of(function(_: string): string?, string
    return nil, "internal.build.a is held without its source"
  end), whole = true })
  assert(hash == nil, "a refused module was named")
  assert(trouble == "internal.build.a is held without its source", trouble)
end

local function test_text_hash_is_of_the_code_text()
  assert(CodeHash.text_hash("return 1 -- one\n", "internal/build/a.tl") == CodeHash.text_hash("return   1\n", "internal/build/a.tl"),
    "a comment moved a module's code hash")
end

--- The text of a column of the rows `sql` finds in `db` for `name`.
local function column(db: Sqlite.Handle, sql: string, name: string): {string}
  local out: mut {string} = {}
  for _, row in ipairs((assert(db:rows(sql, { { text = name } })))) do
    out[#out + 1] = row:text(1)
  end
  return out
end

--- Of two files of one import path, both the source and the requires are the first's, in whatever order they were staged: a
--- rebuild that fails on them says by it whether the code that compiles moved ([`internal.build.reboot`]).
local function test_of_two_files_of_one_path_the_first_is_read(tmp: string)
  local root = assert(Fs.absolute(tmp)) .. "/tree"
  assert(Fs.mkdirs(root .. "/a"))
  assert(Fs.mkdirs(root .. "/b"))
  local first, second = "local c = require(\"c\")\nreturn { c }\n", "return {}\n"
  assert(Fs.write(root .. "/c.tl", "return {}\n"))
  assert(Fs.write(root .. "/a.tl", first))
  assert(Fs.write(root .. "/b/init.tl", second))
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = true }))
  assert(Fs.write(root .. "/a/init.tl", second))
  assert(Fs.write(root .. "/b.tl", first))
  assert(work.stage(handle, { own = true }))
  local staged = CodeHash.staged(handle.db)
  for _, name in ipairs({ "a", "b" }) do
    assert(staged.source(name) == first, name .. " is read from the second file")
    assert(table.concat((assert(staged.requires(name))), " ") == "c", name .. "'s requires are the second file's")
  end
  work.close(handle)
end

--- What the staged tree and the binary a build writes from it say of the code is the same, whatever the build makes a
--- source from: a template is the Teal compiled from it, a C header the declaration generated from it, and neither
--- holds an edge to a declaration, so every identity's walk reaches the same modules in both.
local function test_the_staged_code_is_the_code_the_binary_carries(tmp: string)
  local root = assert(Fs.absolute(tmp)) .. "/tree"
  local files: {string:string} = {
    ["lang/prelude.d.tl"] = assert(Fs.read("lang/prelude.d.tl")),
    ["lang/stdlib.d.tl"] = assert(Fs.read("lang/stdlib.d.tl")),
    ["core/process.h"] = assert(Fs.read("core/process.h")),
    ["internal/build/raw.d.tl"] = "--- @kind binding\nlocal record raw\n  n: integer\nend\nreturn raw\n",
    ["internal/build/page.tmpl"] = "{{type Page from internal.build.page_data}}{{mode text -}}\nTitle: {{.title}}\n",
    ["internal/build/page_data.tl"] = "local record page_data\n  record Page\n    title: string\n  end\nend\nreturn page_data\n",
    ["internal/build/stamps.tl"] = "local raw = require(\"internal.build.raw\")\n" ..
      "local record stamps\nend\nlocal _ = raw\nreturn stamps\n",
    ["internal/build/link_index.tl"] = "local raw = require(\"internal.build.raw\")\n" ..
      "local record link_index\nend\nlocal _ = raw\nreturn link_index\n",
    ["internal/build/writer.tl"] = "local page = require(\"internal.build.page\")\n" ..
      "local process = require(\"internal.cosmic.process\")\nlocal raw = require(\"internal.build.raw\")\n" ..
      "local record writer\nend\nlocal _, _, _ = page, process, raw\nreturn writer\n",
  }
  for path, text in pairs(files) do
    assert(Fs.mkdirs(root .. "/" .. (assert(Fs.dirname(path)))))
    assert(Fs.write(root .. "/" .. path, text))
  end
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = true }))
  assert(importer.derive(handle))
  local identities = assert(identity.record_identities(handle.db))
  local result = assert(importer.compile(handle, "code-hash-test"))
  assert(#result.refused == 0, table.concat(result.refused, "\n"))
  local projection = support.build_dir(root) .. "/cosmic.db"
  assert(writer.write_result(handle, projection, result))
  local binary = assert(Sqlite.open(projection))
  local staged = CodeHash.staged(handle.db)

  for _, name in ipairs({ "internal.build.page", "internal.cosmic.process", "internal.build.raw", "internal.build.writer" }) do
    local carried = column(binary, "SELECT CAST(inflate(source) AS TEXT) FROM (SELECT path, source FROM decls " ..
        "UNION ALL SELECT path, source FROM modules) WHERE path = ?1", name)
    assert(#carried == 1, "the binary holds " .. tostring(#carried) .. " sources of " .. name)
    assert(assert(staged.source(name)) == carried[1], name .. " is staged as another text than the binary carries")
    local requires = column(binary, "SELECT requires FROM imports WHERE path = ?1 ORDER BY requires", name)
    assert(table.concat((assert(staged.requires(name))), " ") == table.concat(requires, " "),
      name .. " is staged with other requires than the binary records")
  end
  assert(assert(staged.source("internal.build.page")) ~= files["internal/build/page.tmpl"], "the template is staged raw")
  local walked = table.concat((assert(identity.modules("writer", staged.requires))), " ")
  assert(walked == "internal.build.identity internal.build.page internal.build.page_data internal.build.writer", walked)

  assert(binary:close())
  work.close(handle)

  -- A declaration says what C the core's image holds, and is no code a walk reaches.
  assert(Fs.write(root .. "/internal/build/raw.d.tl",
    "--- @kind binding\nlocal record raw\n  n: integer\n  m: integer\nend\nreturn raw\n"))
  handle = assert(work.open(root))
  assert(work.stage(handle, { own = true }))
  assert(importer.derive(handle))
  local after = assert(identity.record_identities(handle.db))
  assert(after.writer == identities.writer, "an edit to a declaration moved the writer's identity")
  assert(after.stamper == identities.stamper, "an edit to a declaration moved the stamping code's identity")
  assert(after.linker == identities.linker, "an edit to a declaration moved the links' code identity")
  work.close(handle)
end
