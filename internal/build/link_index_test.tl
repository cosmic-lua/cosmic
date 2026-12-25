local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local docs = require("internal.build.docs")
local Doc = require("cosmic.doc")
local fixture = require("internal.build.docs_fixture")
local importer = require("internal.build.importer")
local link_index = require("internal.build.link_index")
local link_files = require("internal.build.link_files")
local work = require("internal.build.work")
local writer = require("internal.build.writer")
local support = require("internal.build.test_support_fixture")
local StringListFixture = require("internal.build.string_list_fixture")

--- The docs fixture and the projects here build with the tree's own code.
Test.policy{ grants = { { path = "core", letters = "r" }, { path = "lang/prelude.d.tl", letters = "r" },
  { path = "lang/stdlib.d.tl", letters = "r" } } }

--- Lines as one source file's text.
local function source(...: string): string
  return table.concat({ ... }, "\n") .. "\n"
end

--- The rows of `sql` over `db`, each row's cells joined by spaces.
local function rows(db: Sqlite.Handle, sql: string): {string}
  local out: mut {string} = {}
  for _, row in ipairs((assert(db:rows(sql)))) do
    out[#out + 1] = table.concat(row:as_texts(), " ")
  end
  return out
end

local same = StringListFixture.check_same

--- Modules whose comments link to another's symbols, to their own, to
--- a file and to a heading of one, beside links that name
--- nothing, a URL and a parameter, which are left out.
local function linking_tree(dir: string): Sqlite.Handle
  return fixture.database(dir, {
    ["doc/meta.md"] = source("# Meta", "", "## Every example runs", ""),
    ["cosmic/fs.tl"] = source(
      "--- Files and directories.",
      "",
      "local record Fs",
      "end",
      "",
      "--- The whole of a file; [`Fs.write`] writes one, as",
      "--- [the rule](../doc/meta.md#every-example-runs) shows.",
      "function Fs.read(path: string): string?, string",
      "  return nil, path",
      "end",
      "",
      "--- Writes the whole of `data` to [`path`].",
      "function Fs.write(path: string, data: string): boolean, string",
      "  return false, path .. data",
      "end",
      "",
      "return Fs"),
    ["internal/build/boot.tl"] = source(
      "local Fs = require(\"cosmic.fs\")",
      "",
      "-- Reads with [`Fs.read`], as [`cosmic.fs`] says; see [the notes][notes].",
      "-- [notes]: /doc/meta.md",
      "local text = Fs.read(\"boot\")",
      "",
      "-- Not [here](nowhere.md), nor [`nothing`]; [the web](https://example.com).",
      "-- Twice on a line: [`Fs.write`], [again](Fs.write).",
      "return text"),
    ["cosmic/raw.d.tl"] = source(
      "--- Raw calls, which [`cosmic.fs.read`] wraps.",
      "--- @kind binding",
      "local type Fs = require(\"cosmic.fs\")",
      "local record raw",
      "  --- Opens.",
      "  open: function(path: string): integer",
      "end",
      "",
      "return raw"),
  })
end

--- Each link that resolves is a row: what it names, where it is, its
--- form and its source. One to a file is kept by its path from the root,
--- and one in a declaration under the module the declaration is.
local function test_a_resolved_link_is_a_row(dir: string)
  local db = linking_tree(dir)
  same(rows(db, "SELECT from_file, line, column, kind, module, symbol, path, anchor, " ..
      "form, source, text FROM links ORDER BY from_file, line, column"), {
        "cosmic/fs.tl 6 26 symbol cosmic.fs write   shortcut doc `Fs.write`",
        "cosmic/fs.tl 7 5 anchor   doc/meta.md every-example-runs inline doc the rule",
        "cosmic/raw.d.tl 1 22 symbol cosmic.fs read   shortcut doc `cosmic.fs.read`",
        "internal/build/boot.tl 3 15 symbol cosmic.fs read   shortcut comment `Fs.read`",
        "internal/build/boot.tl 3 31 symbol cosmic.fs    shortcut comment `cosmic.fs`",
        "internal/build/boot.tl 3 55 file   doc/meta.md  reference comment the notes",
        "internal/build/boot.tl 8 21 symbol cosmic.fs write   shortcut comment `Fs.write`",
        "internal/build/boot.tl 8 35 symbol cosmic.fs write   inline comment again",
      })
  same(rows(db, "SELECT DISTINCT from_module FROM links WHERE from_file = 'cosmic/raw.d.tl'"),
    { "cosmic.raw" })
  assert(db:close())
end

--- `cosmic uses` lists a symbol's links beside its uses, and a file's
--- links by its path, with a heading's anchor or without.
local function test_uses_lists_links_to_a_symbol_and_a_file(dir: string)
  local db = linking_tree(dir)
  local view = assert(docs.view({ db }))
  local function listed(query: string): {string}
    local out: mut {string} = {}
    for _, use in ipairs((assert(Doc.uses(view, query)))) do
      out[#out + 1] = use.from_file .. ":" .. tostring(use.line) .. (if use.link then " link " else " " end) ..
        use.module .. " " .. use.symbol .. " " .. use.path .. "#" .. use.anchor
    end
    return out
  end
  -- Uses and links by where they are.
  same(listed("Fs.read"), {
    "cosmic/raw.d.tl:1 link cosmic.fs read #",
    "internal/build/boot.tl:3 link cosmic.fs read #",
    "internal/build/boot.tl:5 cosmic.fs read #",
  })
  -- Two links on one line to one symbol are one place.
  same(listed("Fs.write"), {
    "cosmic/fs.tl:6 link cosmic.fs write #",
    "internal/build/boot.tl:8 link cosmic.fs write #",
  })
  -- A module's own: each `require` of it, and each link.
  local module = { "cosmic/raw.d.tl:3 cosmic.fs  #", "internal/build/boot.tl:1 cosmic.fs  #", "internal/build/boot.tl:3 link cosmic.fs  #" }
  same(listed("cosmic.fs"), module)
  -- A module's last name, as `cosmic docs` reads a bare name.
  same(listed("fs"), module)
  same(listed("doc/meta.md#every-example-runs"), {
    "cosmic/fs.tl:7 link   doc/meta.md#every-example-runs",
  })
  same(listed("./doc/meta.md"), {
    "cosmic/fs.tl:7 link   doc/meta.md#every-example-runs",
    "internal/build/boot.tl:3 link   doc/meta.md#",
  })
  same(listed("doc/meta.md#meta"), {})
  assert(db:close())
end

--- A symbol's page says how many links name it, beside its uses.
local function test_a_page_counts_the_links_to_its_symbol(dir: string)
  local db = linking_tree(dir)
  local view = assert(docs.view({ db }))
  local function page(query: string): string
    local found = assert(Doc.lookup(view, query))
    assert(#found == 1, query .. ": " .. tostring(#found))
    return table.concat(assert(Doc.render(view, Array.at(found, 1))), "\n")
  end
  -- Two links on one line count once, as `cosmic uses` lists them.
  local write = page("Fs.write")
  assert(write:find("\n  linked from 2 places; cosmic uses Fs.write", 1, true) ~= nil, write)
  local read = page("Fs.read")
  assert(read:find("\n  used in 1 place and linked from 2; cosmic uses Fs.read", 1, true) ~= nil,
    read)
  local module = page("cosmic.fs")
  assert(module:find("(1 use, 2 links)", 1, true) ~= nil, module)
  assert(module:find("(2 links)", 1, true) ~= nil, module)
  assert(module:find("\n  used in 2 places and linked from 1; cosmic uses cosmic.fs", 1, true) ~= nil, module)
  assert(db:close())
end

--- A project on disk at `root`: `greet`, whose comment links to
--- `target` and to a heading of notes.md, and whose farewell is named
--- `bye`; and `wave`, whose comment links to `greet.bye`.
local function write_project(root: string, target: string, bye: string)
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/greet.tl", source(
    "--- Greets; see [`" .. target .. "`] and [the notes](notes.md#usage).",
    "local record greet",
    "end",
    "",
    "--- Says hello.",
    "function greet.hello(): string",
    "  return \"hello\"",
    "end",
    "",
    "--- Says goodbye.",
    "function greet." .. bye .. "(): string",
    "  return \"bye\"",
    "end",
    "",
    "return greet")))
  assert(Fs.write(root .. "/wave.tl", source(
    "local greet = require(\"greet\")",
    "-- Waves as [`greet.bye`] does.",
    "local wave: function(): string = greet.hello",
    "return wave")))
end

--- Builds the project `handle` holds into `out`, its links naming no
--- standard library ([`link_index.none`]), and returns its links,
--- each as `file:line kind symbol path#anchor`. A module of the project
--- the build refuses fails the test with the refusal, rather than show
--- as links that are missing.
local function build_links(handle: work.Handle, out: string): {string}
  assert(work.stage(handle, { own = false }))
  local result = assert(importer.compile(handle, "link-index-test"))
  assert(#result.refused == 0, "the fixture project did not build: " .. table.concat(result.refused, "\n"))
  assert(writer.write_result(handle, out, result, nil, link_index.none))
  local db = assert(Sqlite.open(out))
  local found = rows(db, "SELECT from_file || ':' || line, kind, symbol, path || '#' || anchor " ..
      "FROM links ORDER BY from_file, line, column")
  assert(db:close())
  return found
end

--- A row follows what it is a function of: a comment's link edited, a
--- file it names coming to be and going, and the symbol it names
--- renamed in another module, each move the projection's rows at the
--- next build, though no module's key moves for the file.
local function test_a_row_follows_its_link_and_its_file(tmp: string)
  local root = assert(Fs.absolute(tmp)) .. "/project"
  write_project(root, "greet.hello", "bye")
  local handle = assert(work.open(root))
  local out = support.build_dir(root) .. "/cosmic.db"
  same(build_links(handle, out), { "greet.tl:1 symbol hello #", "wave.tl:2 symbol bye #" })
  assert(Fs.write(root .. "/notes.md", source("# Usage")))
  same(build_links(handle, out), { "greet.tl:1 symbol hello #", "greet.tl:1 anchor  notes.md#usage",
    "wave.tl:2 symbol bye #" })
  write_project(root, "greet.bye", "bye")
  same(build_links(handle, out), { "greet.tl:1 symbol bye #", "greet.tl:1 anchor  notes.md#usage",
    "wave.tl:2 symbol bye #" })
  assert(Fs.remove(root .. "/notes.md"))
  same(build_links(handle, out), { "greet.tl:1 symbol bye #", "wave.tl:2 symbol bye #" })
  -- `bye` renamed: wave.tl, unedited, names nothing any more.
  write_project(root, "greet.hello", "farewell")
  same(build_links(handle, out), { "greet.tl:1 symbol hello #" })
  assert(work.close(handle))
end

--- A member of a type an alias stands for is a row under the alias's
--- module, whether the link spells it from the alias, from its module
--- or through a required module, as `cosmic docs` reads it; so is a
--- field of the record a module's value is typed as, and not one of
--- another record the module exports.
local function test_a_member_through_an_alias_or_a_typed_value_is_a_row(dir: string)
  local db = fixture.database(dir, {
    ["internal/cosmic/raw.tl"] = source(
      "--- Raw things.",
      "local record raw",
      "  --- One box.",
      "  record Box",
      "    --- Grows the box.",
      "    grow: function(Box, n: integer): boolean",
      "  end",
      "end",
      "",
      "return raw"),
    ["cosmic/thing.tl"] = source(
      "--- Things.",
      "local type raw = require(\"internal.cosmic.raw\")",
      "",
      "local record Thing",
      "  --- A box.",
      "  type Box = raw.Box",
      "end",
      "",
      "return Thing"),
    ["cosmic/verbs.tl"] = source(
      "--- Verbs.",
      "--- What a verb answers.",
      "local record Result",
      "  --- Whether it did.",
      "  ok: boolean",
      "end",
      "",
      "local record Module",
      "  --- The order.",
      "  order: {string}",
      "  --- Runs one.",
      "  run: function(): Result",
      "end",
      "",
      "local module: Module = { order = {}, run = function(): Result return { ok = true } end }",
      "",
      "return module"),
    ["internal/build/boot.tl"] = source(
      "local Thing = require(\"cosmic.thing\")",
      "local Verbs = require(\"cosmic.verbs\")",
      "",
      "-- [`Thing.Box.grow`], [`cosmic.thing.Box.grow`]; not [`Thing.Box.shrink`].",
      "-- [`Verbs.order`], [`cosmic.verbs.order`]; not [`Verbs.chaos`], [`Verbs.ok`].",
      "return Thing"),
  })
  same(rows(db, "SELECT from_file, line, column, module, symbol FROM links " ..
      "WHERE from_file = 'internal/build/boot.tl' ORDER BY line, column"), {
        "internal/build/boot.tl 4 4 cosmic.thing Box.grow",
        "internal/build/boot.tl 4 24 cosmic.thing Box.grow",
        "internal/build/boot.tl 5 4 cosmic.verbs Module.order",
        "internal/build/boot.tl 5 21 cosmic.verbs Module.order",
      })
  assert(db:close())
end

--- A member a type takes from another module's type, through the name
--- its module binds that module to, is a row under the type's module.
local function test_a_member_through_a_required_modules_type_is_a_row(dir: string)
  local db = fixture.database(dir, {
    ["cosmic/base.tl"] = source(
      "--- Bases.",
      "local record Base",
      "  --- One entry.",
      "  interface Entry",
      "    --- Its path.",
      "    path: string",
      "  end",
      "end",
      "",
      "return Base"),
    ["cosmic/user.tl"] = source(
      "--- Users.",
      "local B = require(\"cosmic.base\")",
      "",
      "local record User",
      "  --- An entry, as the base has it.",
      "  type Entry = B.Entry",
      "  --- An entry of its own.",
      "  record Item is B.Entry",
      "  end",
      "end",
      "",
      "return User"),
    ["internal/build/boot.tl"] = source(
      "local User = require(\"cosmic.user\")",
      "",
      "-- [`User.Entry.path`], [`cosmic.user.Item.path`]; not [`User.Item.size`].",
      "return User"),
  })
  same(rows(db, "SELECT from_file, line, column, module, symbol FROM links " ..
      "WHERE from_file = 'internal/build/boot.tl' ORDER BY line, column"), {
        "internal/build/boot.tl 3 4 cosmic.user Entry.path",
        "internal/build/boot.tl 3 25 cosmic.user Item.path",
      })
  assert(db:close())
end

--- The links of `out`'s files that are no module, each as
--- `file:line:column source kind symbol path#anchor`.
local function file_links(out: string): {string}
  local db = assert(Sqlite.open(out))
  local found = rows(db, "SELECT from_file || ':' || line || ':' || column, source, kind, " ..
      "symbol, path || '#' || anchor FROM links WHERE from_module = '' " ..
      "ORDER BY from_file, line, column")
  assert(db:close())
  return found
end

--- What `cosmic uses` lists for `query` in the projection at `out`, each
--- as `file:line`.
local function places(out: string, query: string): {string}
  local db = assert(Sqlite.open(out))
  local found: mut {string} = {}
  for _, use in ipairs((assert(Doc.uses(assert(docs.view({ db })), query)))) do
    found[#found + 1] = use.from_file .. ":" .. tostring(use.line) .. (if use.link then " link" else "" end)
  end
  assert(db:close())
  return found
end

--- Sets the modification time of each of `paths` under `root` to one
--- long past, the same for each call with the same `at`, so that a stage
--- trusts a stat of it.
local function settle(root: string, at: integer, paths: {string})
  for _, path in ipairs(paths) do
    assert(Fs.set_mtime(root .. "/" .. path, 1000000000 + at))
  end
end

--- A project's Markdown, wherever `cosmic fix` reads it (doc/'s prose
--- too, which the build reads nothing else of), and its Zig are indexed
--- as a module's comments are, each link under its file and no module,
--- and `cosmic uses` lists them.
local function test_a_markdown_or_zig_files_links_are_rows(tmp: string)
  local root = assert(Fs.absolute(tmp)) .. "/project"
  write_project(root, "greet.hello", "bye")
  assert(Fs.mkdirs(root .. "/doc"))
  assert(Fs.mkdirs(root .. "/.hidden"))
  assert(Fs.write(root .. "/README.md", source("# Greet", "",
    "Say it with [`greet.hello`], as [the notes](doc/notes.md#usage) say.")))
  assert(Fs.write(root .. "/doc/notes.md", source("# Usage", "", "Then [`greet.bye`].")))
  assert(Fs.write(root .. "/build.zig", source("// Builds what [`greet.hello`] greets.")))
  assert(Fs.write(root .. "/.hidden/away.md", source("Not [`greet.hello`].")))
  local handle = assert(work.open(root))
  local out = support.build_dir(root) .. "/cosmic.db"
  build_links(handle, out)
  assert(work.close(handle))
  same(file_links(out), {
    "README.md:3:13 text symbol hello #",
    "README.md:3:33 text anchor  doc/notes.md#usage",
    "build.zig:1:16 comment symbol hello #",
    "doc/notes.md:3:6 text symbol bye #",
  })
  same(places(out, "greet.hello"),
    { "README.md:3 link", "build.zig:1 link", "greet.tl:1 link", "wave.tl:3" })
  same(places(out, "doc/notes.md"), { "README.md:3 link" })
end

--- A file's links are read once for each text it holds: a stage that
--- finds every file as it was reads none of them again, and the
--- projection's signature stands. What signs it is what the index
--- holds of a file: an edit to its prose that moves no link leaves the
--- signature, and one that moves a link moves it.
local function test_a_files_links_sign_the_projection(tmp: string)
  local root = assert(Fs.absolute(tmp)) .. "/project"
  write_project(root, "greet.hello", "bye")
  local function readme(...: string)
    assert(Fs.write(root .. "/README.md", source("# Greet", "",
      "Say it with [`greet.hello`], as [usage](notes.md#usage) says.", ...)))
  end
  local function notes(heading: string, ...: string)
    assert(Fs.write(root .. "/notes.md", source("# " .. heading, "", ...)))
  end
  readme()
  notes("Usage", "Greet.")
  settle(root, 1, { "greet.tl", "wave.tl", "README.md", "notes.md" })
  local handle = assert(work.open(root))
  local function staged(): work.Staged
    -- Modification and change times must both be past their timestamp tick.
    local now = Clock.now_ns
    Clock.now_ns = function(): integer return now() + Clock.seconds(3) end -- checked: field_fixed
    local ok, stage, trouble = pcall(work.stage, handle, { own = false })
    Clock.now_ns = now -- checked: field_fixed
    assert(ok, tostring(stage))
    assert(stage, trouble)
    assert(work.commit(handle))
    return stage
  end
  local function signed(): string
    local result = assert(importer.compile(handle, "link-index-test"))
    return (assert(writer.signature(handle, result, "a writer", link_index.none)))
  end
  assert(staged().read == 4)
  local first = signed()
  same(rows(handle.db, "SELECT count(*) FROM linked_texts"), { "2" })
  -- Nothing moved: nothing is read again, and the signature stands.
  assert(staged().read == 0)
  assert(signed() == first)
  -- Prose alone moved, in the linking file and in the file linked to.
  readme("", "Loudly.")
  notes("Usage", "Greet, then wave.")
  settle(root, 2, { "README.md", "notes.md" })
  assert(staged().read == 2)
  assert(signed() == first)
  -- A link moved.
  assert(Fs.write(root .. "/README.md", source("# Greet", "", "Say it with [`greet.bye`].")))
  settle(root, 3, { "README.md" })
  assert(staged().read == 1)
  assert(signed() ~= first)
  local out = support.build_dir(root) .. "/cosmic.db"
  build_links(handle, out)
  same(file_links(out), { "README.md:3:13 text symbol bye #" })
  assert(work.close(handle))
end

--- A write takes the links of what stands from the projection it replaces: after an edit to a body, or one that moves
--- lines, those of the module edited alone are resolved, and after a symbol is renamed, or a file comes or goes, every one
--- is. Each write holds the rows a write of the whole would. (The rows of the projection are poisoned to tell one taken
--- from one resolved.)
local function test_links_are_taken_from_the_projection_only_where_nothing_they_follow_moved(tmp: string)
  local root = assert(Fs.absolute(tmp)) .. "/project"
  write_project(root, "greet.hello", "bye")
  assert(Fs.write(root .. "/notes.md", source("See [`greet.hello`].")))
  assert(Fs.write(root .. "/raw.d.tl", source("--- Raw, as [`greet.hello`] is not.", "--- @kind binding", "local record raw", "end", "return raw")))
  local handle = assert(work.open(root))
  local out = support.build_dir(root) .. "/cosmic.db"
  --- The files whose links the next write takes as they are.
  local function taken(what: string): {string}
    local db = assert(Sqlite.open(out, { writable = true }))
    assert(db:exec("UPDATE links SET text = 'poison'"))
    assert(db:close())
    build_links(handle, out)
    db = assert(Sqlite.open(out))
    local found = rows(db, "SELECT DISTINCT from_file FROM links WHERE text = 'poison' ORDER BY 1")
    local quoted = "SELECT module, symbol, path, anchor, from_file, line, column, from_module, kind, form, source FROM links"
    local written = rows(db, quoted)
    assert(db:close())
    assert(Fs.remove(out))
    build_links(handle, out)
    db = assert(Sqlite.open(out))
    local whole = rows(db, quoted)
    assert(db:close())
    assert(#whole > 0, what)
    same(written, whole)
    return found
  end
  build_links(handle, out)
  -- A body.
  local greet = assert(Fs.read(root .. "/greet.tl"))
  assert(Fs.write(root .. "/greet.tl", (greet:gsub('return "hello"', 'return "hello, there"'))))
  same(taken("a body"), { "notes.md", "raw.d.tl", "wave.tl" })
  -- Lines, in the module others name.
  assert(Fs.write(root .. "/greet.tl", "\n\n" .. greet))
  same(taken("lines"), { "notes.md", "raw.d.tl", "wave.tl" })
  -- A declaration's comment.
  assert(Fs.write(root .. "/raw.d.tl", source("--- Raw: not [`greet.hello`].", "--- @kind binding", "local record raw", "end", "return raw")))
  same(taken("a declaration"), { "greet.tl", "notes.md", "wave.tl" })
  -- A symbol, which wave.tl names and which only greet.tl declares.
  assert(Fs.write(root .. "/greet.tl", (greet:gsub("greet%.bye", "greet.ciao"))))
  same(taken("a symbol"), {})
  -- A file that comes, a link in one that is no module, and a file that goes.
  assert(Fs.write(root .. "/usage.md", source("# Usage")))
  same(taken("a file came"), {})
  assert(Fs.write(root .. "/notes.md", source("See", "[`greet.hello`].")))
  same(taken("a Markdown link moved"), {})
  assert(Fs.remove(root .. "/usage.md"))
  same(taken("a file went"), {})
  -- A module that comes.
  assert(Fs.write(root .. "/more.tl", source("-- As [`greet.hello`].", "local record more", "end", "return more")))
  same(taken("a module came"), {})
  assert(work.close(handle))
end

--- An edit to a body leaves the digest; a Markdown file that comes, and one renamed, move it though no link asked for it.
local function test_the_digest_follows_the_files_and_not_their_text(tmp: string)
  local root = assert(Fs.absolute(tmp)) .. "/project"
  write_project(root, "greet.hello", "bye")
  local handle = assert(work.open(root))
  local function digest(): string
    assert(work.stage(handle, { own = false }))
    local found = assert(link_index.digest(handle.db, link_index.none))
    assert(assert(link_index.pending(handle.db, link_index.none)).digest == found, "a write signs another digest")
    return found
  end
  local first = digest()
  local greet = assert(Fs.read(root .. "/greet.tl"))
  assert(Fs.write(root .. "/greet.tl", (greet:gsub('return "hello"', 'return "hello, there"'))))
  assert(digest() == first, "an edit to a body moved it")
  assert(Fs.write(root .. "/notes.md", source("# Usage")))
  local came = digest()
  assert(came ~= first, "a file that came did not move it")
  assert(Fs.rename(root .. "/notes.md", root .. "/other.md"))
  assert(digest() ~= came, "a file renamed did not move it")
  assert(Fs.remove(root .. "/other.md"))
  assert(digest() == first, "the tree as it was gives another")
  -- A file that nothing but its TODOs is read of counts where a link ends in its name.
  assert(Fs.write(root .. "/day.csv", "a,b\n"))
  assert(digest() == first, "a file of data that no link names moved it")
  assert(Fs.write(root .. "/notes.md", source("See [the night](night.csv).")))
  local linked = digest()
  assert(Fs.write(root .. "/night.csv", "a,b\n"))
  assert(digest() ~= linked, "a file of data that a link names did not move it")
  assert(work.close(handle))
end

--- A link to a directory above a staged file is a row, and one to a file no stage finds is none.
local function test_a_directory_is_a_row_and_an_unstaged_file_is_none(tmp: string)
  local root = assert(Fs.absolute(tmp)) .. "/project"
  write_project(root, "greet.hello", "bye")
  assert(Fs.mkdirs(root .. "/doc/deep"))
  assert(Fs.mkdirs(root .. "/vendor/lib"))
  assert(Fs.write(root .. "/doc/deep/a.md", source("# A")))
  assert(Fs.write(root .. "/vendor/lib/README.md", source("# Lib")))
  assert(Fs.mkdirs(root .. "/data/day"))
  assert(Fs.write(root .. "/data/day/a.csv", "a,b\n"))
  assert(Fs.write(root .. "/README.md", source("See [docs](doc), [deep](doc/deep/) and [lib](vendor/lib/README.md).",
    "See [data](data/), [day](data/day?plain=1) and [a](./data/day/a.csv).")))
  local handle = assert(work.open(root))
  local out = support.build_dir(root) .. "/cosmic.db"
  build_links(handle, out)
  assert(work.close(handle))
  same(file_links(out), { "README.md:1:5 text file  doc#", "README.md:1:18 text file  doc/deep#",
    "README.md:2:5 text file  data#", "README.md:2:20 text file  data/day#", "README.md:2:48 text file  data/day/a.csv#" })
end

--- A file that goes, or is renamed, takes its rows with it, and moves
--- the signature.
local function test_a_file_gone_or_renamed_takes_its_rows(tmp: string)
  local root = assert(Fs.absolute(tmp)) .. "/project"
  write_project(root, "greet.hello", "bye")
  assert(Fs.write(root .. "/README.md", source("Say it with [`greet.hello`].")))
  assert(Fs.write(root .. "/other.md", source("Or [`greet.bye`].")))
  local handle = assert(work.open(root))
  local out = support.build_dir(root) .. "/cosmic.db"
  local function signed(): string
    assert(work.stage(handle, { own = false }))
    local result = assert(importer.compile(handle, "link-index-test"))
    local signature = assert(writer.signature(handle, result, "a writer", link_index.none))
    assert(writer.write_result(handle, out, result, nil, link_index.none))
    return signature
  end
  local first = signed()
  same(file_links(out), { "README.md:1:13 text symbol hello #", "other.md:1:4 text symbol bye #" })
  assert(Fs.rename(root .. "/README.md", root .. "/doc.md"))
  local renamed = signed()
  assert(renamed ~= first)
  same(file_links(out), { "doc.md:1:13 text symbol hello #", "other.md:1:4 text symbol bye #" })
  assert(Fs.remove(root .. "/other.md"))
  assert(signed() ~= renamed)
  same(file_links(out), { "doc.md:1:13 text symbol hello #" })
  same(rows(handle.db, "SELECT path FROM linked"), { "doc.md" })
  same(rows(handle.db, "SELECT count(*) FROM linked_texts"), { "1" })
  same(rows(handle.db, "SELECT count(*) FROM linked_found"), { "1" })
  assert(work.close(handle))
end

--- A tree nested in this one is its own: neither the walk `cosmic fix`
--- checks links by nor the index enters a checkout of its own (a
--- worktree under `.claude/`, one anywhere else) or any build output or
--- vendored tree, at any depth; of `.claude/`, only its skills are read.
local function test_a_nested_tree_is_not_indexed(tmp: string)
  local root = assert(Fs.absolute(tmp)) .. "/project"
  write_project(root, "greet.hello", "bye")
  local link = source("See [`greet.hello`].")
  for _, path in ipairs({ ".claude/skills/greet/SKILL.md", ".claude/worktrees/x/o/n.md",
      ".claude/worktrees/x/vendor/lib/README.md", ".claude/notes.md", "sub/o/n.md",
      "sub/vendor/lib/README.md", "sub/patch/p.md", "nested/README.md", "nested/deep/er/README.md",
      "static/deep/a.md", "kept/README.md" }) do
    assert(Fs.mkdirs(Fs.dirname(root .. "/" .. path)))
    assert(Fs.write(root .. "/" .. path, link))
  end
  assert(Fs.write(root .. "/nested/.git", "gitdir: elsewhere\n"))
  same(assert(link_files.walk(root)), { ".claude/skills/greet/SKILL.md", "greet.tl",
    "kept/README.md", "wave.tl" })
  local handle = assert(work.open(root))
  local out = support.build_dir(root) .. "/cosmic.db"
  build_links(handle, out)
  assert(work.close(handle))
  same(file_links(out), { ".claude/skills/greet/SKILL.md:1:5 text symbol hello #",
    "kept/README.md:1:5 text symbol hello #" })
end

--- A standard library standing in for the binary's, named `identity`:
--- [`cosmic.fs`], whose `write` it carries only `with_write`, linking to
--- its own `read`, and an internal module no project sees.
local function library(dir: string, identity: string, with_write: boolean): link_index.Library
  local lines = { "--- Files.", "local record Fs", "end", "",
    "--- Reads; [`Fs.read`] is where every read starts.",
    "function Fs.read(path: string): string", "  return path", "end", "" }
  if with_write then
    for _, line in ipairs({ "--- Writes.", "function Fs.write(path: string): string",
        "  return path", "end", "" }) do
      lines[#lines + 1] = line
    end
  end
  lines[#lines + 1] = "return Fs"
  local db = fixture.database(dir, {
    ["cosmic/fs.tl"] = source(table.unpack(lines)),
    ["internal/cosmic/raw.tl"] = source("--- Raw.", "local record raw", "end", "",
      "--- Opens.", "function raw.open(): integer", "  return 0", "end", "", "return raw"),
  })
  return { identity = identity,
    databases = function(): {Sqlite.Handle}?, string return { db }, "" end }
end

--- A project whose module and README link to the standard library.
local function write_linking_project(root: string)
  write_project(root, "greet.hello", "bye")
  assert(Fs.write(root .. "/greet.tl", source(
    "--- Greets; reads with [`cosmic.fs.read`] and [`Fs.write`],",
    "--- never [`internal.cosmic.raw.open`] or [`cosmic.fs.gone`].",
    "local record greet",
    "end",
    "",
    "--- Says hello.",
    "function greet.hello(): string",
    "  return \"hello\"",
    "end",
    "",
    "return greet")))
  assert(Fs.write(root .. "/README.md", source("Read with [`cosmic.fs.read`].")))
end

--- A project's links to the standard library are rows of its
--- projection, resolved against the library the binary carries as
--- `cosmic fix` resolves them, a module `cosmic docs` hides from a
--- project named by none; `cosmic uses` lists them and a page counts
--- them, once each, beside the library's own.
local function test_a_projects_links_to_the_standard_library_are_rows(tmp: string)
  local root = assert(Fs.absolute(tmp)) .. "/project"
  write_linking_project(root)
  local handle = assert(work.open(root))
  local out = support.build_dir(root) .. "/cosmic.db"
  assert(work.stage(handle, { own = false }))
  local result = assert(importer.compile(handle, "link-index-test"))
  local stdlib = library(tmp, "docs one", true)
  assert(writer.write_result(handle, out, result, nil, stdlib))
  assert(work.close(handle))
  local db = assert(Sqlite.open(out))
  same(rows(db, "SELECT from_file, line, column, from_module, module, symbol FROM links " ..
      "ORDER BY from_file, line, column"), {
        "README.md 1 11  cosmic.fs read",
        "greet.tl 1 24 greet cosmic.fs read",
        "greet.tl 1 47 greet cosmic.fs write",
      })
  local handles = assert(assert(stdlib.databases)())
  -- `library` lists the one database it was given.
  local view = assert(docs.view({ db, Array.at(handles, 1) }, { false, true }))
  local listed: mut {string} = {}
  for _, use in ipairs((assert(Doc.uses(view, "cosmic.fs.read")))) do
    listed[#listed + 1] = use.from_file .. ":" .. tostring(use.line) .. (if use.link then " link" else "" end)
  end
  same(listed, { "README.md:1 link", "cosmic/fs.tl:5 link", "greet.tl:1 link" })
  local found = assert(Doc.lookup(view, "cosmic.fs.read"))
  local page = table.concat(assert(Doc.render(view, Array.at(found, 1))), "\n")
  assert(page:find("\n  linked from 3 places; cosmic uses Fs.read", 1, true) ~= nil, page)
  assert(db:close())
end

--- A project's type that extends a standard library type, and a link
--- to a member a library type takes from another library module's, are
--- resolved through the names each module binds: the project's own,
--- from its projection, and the library's, from the library.
local function test_a_projects_links_through_required_modules_are_rows(tmp: string)
  local stdlib = fixture.database(tmp, {
    ["cosmic/stream.tl"] = source(
      "--- Streams.",
      "local record Stream",
      "  --- One entry.",
      "  interface ArchiveEntry",
      "    --- Its path.",
      "    path: string",
      "  end",
      "end",
      "",
      "return Stream"),
    ["cosmic/archive.tl"] = source(
      "--- Archives.",
      "local Stream = require(\"cosmic.stream\")",
      "",
      "local record Archive",
      "  --- An entry.",
      "  type Entry = Stream.ArchiveEntry",
      "end",
      "",
      "return Archive"),
  })
  local streams: link_index.Library = { identity = "docs streams",
    databases = function(): {Sqlite.Handle}?, string return { stdlib }, "" end }
  local root = assert(Fs.absolute(tmp)) .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/greet.tl", source(
    "--- Greets each [`greet.Entry.path`]; see [`cosmic.archive.Entry.path`].",
    "local S = require(\"cosmic.stream\")",
    "local type Failure = require(\"cosmic.failure\")",
    "",
    "local record greet",
    "  --- An entry it greets.",
    "  record Entry is S.ArchiveEntry",
    "    path: string",
    "    kind: S.EntryKind",
    "    mode: integer",
    "    size: integer",
    "    mtime: integer",
    "    linkpath: string",
    "    open: function(Entry): (S.Reader) | (nil, Failure)",
    "  end",
    "end",
    "",
    "return greet")))
  local handle = assert(work.open(root))
  local out = support.build_dir(root) .. "/cosmic.db"
  assert(work.stage(handle, { own = false }))
  local result = assert(importer.compile(handle, "link-index-test"))
  assert(writer.write_result(handle, out, result, nil, streams))
  assert(work.close(handle))
  local db = assert(Sqlite.open(out))
  same(rows(db, "SELECT from_file, line, column, module, symbol FROM links " ..
      "ORDER BY from_file, line, column"), {
        "greet.tl 1 17 greet Entry.path",
        "greet.tl 1 43 cosmic.archive Entry.path",
      })
  assert(db:close())
  assert(stdlib:close())
end

--- What determines the library's docs signs a project's projection: a
--- binary carrying the same writes nothing again, and one carrying
--- other docs writes the projection again, its rows resolved against
--- them. A project none of whose links asks for a symbol reads nothing
--- of the library.
local function test_the_librarys_docs_sign_a_projects_projection(tmp: string)
  local root = assert(Fs.absolute(tmp)) .. "/project"
  write_linking_project(root)
  local one = library(tmp, "docs one", true)
  local again = library(tmp, "docs one", true)
  local two = library(tmp, "docs two", false)
  local handle = assert(work.open(root))
  local out = support.build_dir(root) .. "/cosmic.db"
  assert(work.stage(handle, { own = false }))
  local result = assert(importer.compile(handle, "link-index-test"))
  local first = assert(writer.signature(handle, result, "a writer", one))
  assert(writer.signature(handle, result, "a writer", again) == first)
  assert(writer.signature(handle, result, "a writer", two) ~= first)
  local function written(stdlib: link_index.Library): {string}
    assert(writer.write_result(handle, out, result, nil, stdlib))
    local db = assert(Sqlite.open(out))
    local found = rows(db, "SELECT from_file || ':' || line, symbol FROM links " ..
        "UNION ALL SELECT 'kept', value FROM meta WHERE key = 'kept' ORDER BY 1, 2")
    assert(db:close())
    return found
  end
  same(written(one), { "README.md:1 read", "greet.tl:1 read", "greet.tl:1 write" })
  -- A row the write would not leave says whether the file was written.
  local db = assert(Sqlite.open(out, { writable = true }))
  assert(db:exec("INSERT INTO meta (key, value) VALUES ('kept', 'yes')"))
  assert(db:close())
  same(written(again), { "README.md:1 read", "greet.tl:1 read", "greet.tl:1 write", "kept yes" })
  same(written(two), { "README.md:1 read", "greet.tl:1 read" })
  -- No link asks for a symbol: the library is not read.
  assert(Fs.write(root .. "/greet.tl", source("--- Greets.", "return {}")))
  assert(Fs.remove(root .. "/README.md"))
  assert(Fs.remove(root .. "/wave.tl"))
  assert(work.stage(handle, { own = false }))
  local plain = assert(importer.compile(handle, "link-index-test"))
  local refusing: link_index.Library = { identity = "docs three",
    databases = function(): {Sqlite.Handle}?, string return nil, "not read" end }
  assert(writer.write_result(handle, out, plain, nil, refusing))
  assert(work.close(handle))
end

--- A tool names its library by what a link reads of its docs: a comment reworded or a line moved leaves the digest as
--- it was, and a changed signature, a new symbol or a new module moves it.
local function test_the_library_digest_moves_with_what_a_link_reads(tmp: string)
  local function digest_of(files: {string:string}): string
    local db = fixture.database(tmp, files)
    local digest = assert(link_index.library_digest(db))
    assert(db:close())
    return digest
  end
  local function files_of(comment: string, signature: string, extra?: string): {string}
    return { comment, "local record Fs", "end", "", "--- Reads.", signature, "  return path", "end", "",
      extra or "", "return Fs" }
  end
  local takes = "function Fs.read(path: string): string"
  local function fs(lines: {string}): string return source(table.unpack(lines)) end
  local first = digest_of({ ["cosmic/fs.tl"] = fs(files_of("--- Files.", takes)) })
  assert(digest_of({ ["cosmic/fs.tl"] = fs(files_of("--- Files, reworded\n--- over two lines.", takes)) }) == first,
    "a comment moved it")
  local moved: {{string:string}} = {
    { ["cosmic/fs.tl"] = fs(files_of("--- Files.", "function Fs.read(path: string, limit?: integer): string")) },
    { ["cosmic/fs.tl"] = fs(files_of("--- Files.", takes, "--- Writes.\nfunction Fs.write() end\n")) },
    { ["cosmic/fs.tl"] = fs(files_of("--- Files.", takes)), ["cosmic/io.tl"] = source("--- Io.", "return {}") },
  }
  for i, files in ipairs(moved) do
    assert(digest_of(files) ~= first, "change " .. tostring(i) .. " did not move it")
  end
  -- A row of each table a link is resolved from, and a module's being public.
  for i, change in ipairs({ "INSERT INTO bound VALUES ('cosmic.fs', 'Io', 'cosmic.io')", "INSERT INTO public_modules VALUES ('cosmic.other')",
      "UPDATE docs SET exported = 1 - exported", "UPDATE docs SET file = 'cosmic/other.tl'" }) do
    local whole = fixture.database(tmp, { ["cosmic/fs.tl"] = fs(files_of("--- Files.", takes)) })
    local path = tmp .. "/changed-" .. tostring(i) .. ".db"
    assert(whole:run("VACUUM INTO ?1", { { text = path } }))
    assert(whole:close())
    local db = assert(Sqlite.open(path, { writable = true }))
    assert(link_index.library_digest(db) == first)
    assert(db:exec(change))
    assert(link_index.library_digest(db) ~= first, change .. " did not move it")
    assert(db:close())
  end
end

--- cosmic's own tree documents its standard library itself: its links
--- are resolved against its own projection, whatever the binary
--- building it carries.
local function test_cosmics_own_tree_reads_no_library(tmp: string)
  local root = assert(Fs.absolute(tmp)) .. "/tree"
  write_linking_project(root)
  assert(Fs.mkdirs(root .. "/core"))
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.write(root .. "/internal/build/importer.tl", source("return {}")))
  assert(Fs.mkdirs(root .. "/lang"))
  assert(Fs.write(root .. "/lang/prelude.d.tl", (assert(Fs.read("lang/prelude.d.tl")))))
  assert(Fs.write(root .. "/lang/stdlib.d.tl", (assert(Fs.read("lang/stdlib.d.tl")))))
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = true }))
  local result = assert(importer.compile(handle, "link-index-test"))
  local refusing: link_index.Library = { identity = "docs three",
    databases = function(): {Sqlite.Handle}?, string return nil, "not read" end }
  assert(writer.signature(handle, result, "a writer", refusing) ==
      writer.signature(handle, result, "a writer", library(tmp, "docs one", true)))
  local out = support.build_dir(root) .. "/cosmic.db"
  assert(writer.write_result(handle, out, result, nil, refusing))
  assert(work.close(handle))
  local db = assert(Sqlite.open(out))
  same(rows(db, "SELECT count(*) FROM links WHERE module = 'cosmic.fs'"), { "0" })
  assert(db:close())
end

--- A project whose links name only its own symbols builds with the
--- running binary's library: a link settled by the project's own modules
--- reads nothing of the library.
local function test_a_projects_own_links_read_no_library(tmp: string)
  local root = assert(Fs.absolute(tmp)) .. "/project"
  write_project(root, "greet.hello", "bye")
  assert(Fs.write(root .. "/other.tl", source(
    "--- Other things.",
    "local record other",
    "end",
    "",
    "--- Does one.",
    "function other.fn(): integer",
    "  return 1",
    "end",
    "",
    "return other")))
  assert(Fs.write(root .. "/README.md", source("See [`other.fn`].")))
  local handle = assert(work.open(root))
  local out = support.build_dir(root) .. "/cosmic.db"
  assert(work.stage(handle, { own = false }))
  local result = assert(importer.compile(handle, "link-index-test"))
  assert(writer.write_result(handle, out, result))
  local db = assert(Sqlite.open(out))
  same(rows(db, "SELECT from_file || ':' || line, module, symbol FROM links " ..
      "ORDER BY from_file, line, column"), {
        "README.md:1 other fn",
        "greet.tl:1 greet hello",
        "wave.tl:2 greet bye",
      })
  assert(db:close())
  assert(work.close(handle))
end

--- In cosmic's own tree C is indexed too, at the column of its file a
--- link is at.
local function test_a_c_comments_links_are_rows(tmp: string)
  local root = assert(Fs.absolute(tmp)) .. "/tree"
  write_project(root, "greet.hello", "bye")
  assert(Fs.mkdirs(root .. "/core"))
  assert(Fs.write(root .. "/core/greet.c", source(
    "/* Greets as [`greet.hello`] does. */",
    "int greet (void);",
    "",
    "  // Then [`greet.bye`].")))
  -- What a tree of cosmic's own is compiled against.
  assert(Fs.mkdirs(root .. "/lang"))
  assert(Fs.write(root .. "/lang/prelude.d.tl", (assert(Fs.read("lang/prelude.d.tl")))))
  assert(Fs.write(root .. "/lang/stdlib.d.tl", (assert(Fs.read("lang/stdlib.d.tl")))))
  assert(Fs.mkdirs(root .. "/internal/build"))
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = true }))
  local result = assert(importer.compile(handle, "link-index-test"))
  local out = support.build_dir(root) .. "/cosmic.db"
  assert(writer.write_result(handle, out, result, nil, link_index.none))
  assert(work.close(handle))
  same(file_links(out), {
    "core/greet.c:1:14 comment symbol hello #",
    "core/greet.c:4:11 comment symbol bye #",
  })
  same(places(out, "greet.hello"), { "core/greet.c:1 link", "greet.tl:1 link", "wave.tl:3" })
end
