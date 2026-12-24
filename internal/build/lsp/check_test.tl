--- What `cosmic lsp` publishes of a document as a build refuses it
--- ([`internal.build.lsp.check`], [`internal.build.lsp.graph`]): a `require` position
--- refuses, a cycle of imports, a template, a global an earlier text
--- declared, the wording of a refused type-only `require`, cosmic's own
--- tree's stubs, and the name a declaration is read under; and the other
--- open documents a change or a close checks again
--- ([`internal.build.lsp.publish`]).

local Fs = require("cosmic.fs")
local check = require("internal.build.lsp.check")
local tree = require("internal.build.tree")
local session_fixture = require("internal.build.lsp.session_fixture")
-- Names the package a test below requires a private module of, so that the test's store carries it.
local type _ = require("cosmic.web")

local change, close, counts = session_fixture.change, session_fixture.close, session_fixture.counts
local edge = session_fixture.edge
local initialize, messages_of = session_fixture.initialize, session_fixture.messages_of
local nth, only, open = session_fixture.nth, session_fixture.only, session_fixture.open
local project, publications = session_fixture.project, session_fixture.publications
local served, serving = session_fixture.served, session_fixture.serving

--- A module with nothing in it, and one with a number in it, written as
--- the checker takes a module: its value is declared by a record.
local EMPTY <const> = "local record empty\nend\nlocal e: empty = {}\nreturn e\n"
local NUMBER <const> = "local record count\n  n: integer\nend\nlocal v: count = { n = 1 }\nreturn v\n"

--- A module that requires `name` and returns a record of its own.
local function importing(name: string): string
  return 'local ' .. name .. ' = require("' .. name .. '")\nprint(' .. name .. ')\n' ..
    "local record shape\nend\nlocal s: shape = {}\nreturn s\n"
end

local function test_a_require_into_a_closed_directory_is_refused_at_it()
  local root = project()
  assert(Fs.mkdirs(root .. "/lib/priv"))
  assert(Fs.write(root .. "/lib/priv/init.tl", EMPTY))
  assert(Fs.write(root .. "/lib/priv/x.tl", NUMBER))
  local text = 'local x = require("lib.priv.x")\nlocal n: integer = x.n\nreturn n\n'
  local refused = only(nth(served(root, { initialize(root), open(root, "main.tl", text) }), 1))
  assert(refused.message == "lib.priv.x is private to lib/priv/; only a file inside it may import " ..
      "it (its entry is lib/priv/init.tl), or the module can say `--- @public`, " ..
      "or `--- @tree` to be open to this tree's modules alone", refused.message)
  local start = edge(refused, "start")
  assert(start.line == 0 and start.character == 18, tostring(start.line) .. ":" .. tostring(start.character))
  local inside = served(root, { initialize(root), open(root, "lib/priv/y.tl", text) })
  assert(counts(inside) == "0", messages_of(nth(inside, 1)))
end

--- A member of a closed directory that says `--- @public` is open to every importer, as a build has it: the document that
--- requires it is told its own faults and no refusal, and a bare name is told of it. An open document's text says it, not
--- its file's.
local function test_a_require_of_a_public_member_of_a_closed_directory_is_fine()
  local root = project()
  assert(Fs.mkdirs(root .. "/lib/priv"))
  assert(Fs.write(root .. "/lib/priv/init.tl", EMPTY))
  assert(Fs.write(root .. "/lib/priv/x.tl", "--- A count.\n--- @public\n\n" .. NUMBER))
  assert(Fs.write(root .. "/lib/priv/kept.tl", NUMBER))
  local text = 'local x = require("lib.priv.x")\nlocal n: string = x.n\nreturn n\n'
  local fault = only(nth(served(root, { initialize(root), open(root, "main.tl", text) }), 1))
  assert(fault.code == "not_assignable", fault.message)
  -- The other require of the same document is still refused, at its own place.
  local both = 'local x = require("lib.priv.x")\nlocal k = require("lib.priv.kept")\nreturn x.n + k.n\n'
  local refused = only(nth(served(root, { initialize(root), open(root, "main.tl", both) }), 1))
  assert(refused.message:find("lib.priv.kept is private to lib/priv/", 1, true) == 1, refused.message)
  assert(edge(refused, "start").line == 1, tostring(edge(refused, "start").line))
  local bare = only(nth(served(root, { initialize(root), open(root, "main.tl", 'local x = require("x")\nprint(x)\n') }), 1))
  assert(bare.message:find("did you mean `lib.priv.x` (lib/priv/x.tl)?", 1, true) ~= nil, bare.message)
  -- The document's own name among its requires leaves the refusal of another at its place.
  local mine = 'local m = require("main")\nlocal k = require("lib.priv.kept")\nprint(m)\nreturn k.n\n'
  local own = only(nth(served(root, { initialize(root), open(root, "main.tl", mine) }), 1))
  assert(own.message:find("lib.priv.kept is private to", 1, true) == 1 and edge(own, "start").line == 1, own.message)
  local edited = served(root, { initialize(root), open(root, "lib/priv/x.tl", "--- closed\n\n" .. NUMBER),
    open(root, "main.tl", text), change(root, "lib/priv/x.tl", "--- @public\n\n" .. NUMBER) })
  local of_main: mut {string} = {}
  for _, one in ipairs(publications(edited)) do
    if one.uri:sub(-8) == "/main.tl" then of_main[#of_main + 1] = messages_of(one.diagnostics) end
  end
  assert(#of_main == 2, table.concat(of_main, " | "))
  assert(assert(of_main[1]):find("is private to lib/priv/", 1, true) ~= nil, of_main[1])
  assert(assert(of_main[2]):find("is private to", 1, true) == nil, of_main[2])
end

--- A `require` is found as a build finds one: a name in long brackets,
--- but not a field named `require`; with no parentheses it is no call.
local function test_a_require_is_found_as_a_build_finds_it()
  local root = project()
  assert(Fs.mkdirs(root .. "/lib/priv"))
  assert(Fs.write(root .. "/lib/priv/init.tl", EMPTY))
  assert(Fs.write(root .. "/lib/priv/x.tl", NUMBER))
  local field = "local record object\n  require: function(string): integer\nend\n" ..
    "local o: object = { require = function(_: string): integer return 1 end }\n" ..
    'local n: integer = o.require("lib.priv.x")\nreturn n\n'
  local fine = served(root, { initialize(root), open(root, "main.tl", field) })
  assert(counts(fine) == "0", messages_of(nth(fine, 1)))
  local long = "local x = require([[lib.priv.x]])\nlocal n: integer = x.n\nreturn n\n"
  local refused = only(nth(served(root, { initialize(root), open(root, "main.tl", long) }), 1))
  assert(refused.message:find("lib.priv.x is private to lib/priv/", 1, true) == 1, refused.message)
  assert(edge(refused, "start").character == 18, tostring(edge(refused, "start").character))
  -- A call with a string in place of its arguments is not in the grammar,
  -- so a `require` with no parentheses is no require: the grammar refuses it.
  for _, argument in ipairs({ '"lib.priv.x"', "[[lib.priv.x]]" }) do
    local text = "local x = require " .. argument .. "\nlocal n: integer = x.n\nreturn n\n"
    local found = only(nth(served(root, { initialize(root), open(root, "main.tl", text) }), 1))
    assert(found.message == "a call with a string in place of its arguments is not in the grammar " ..
        "(string_call): put the string in parentheses: `f(" .. argument .. ")`", found.message)
  end
end

--- A project's `require` of a module the standard library keeps to its directory is refused at it, as a build
--- refuses it, and one of the package's entry is not.
local function test_a_require_of_a_private_library_module_is_refused_at_it()
  local root = project()
  local text = 'local router = require("cosmic.web.router")\nprint(router)\n'
  local refused = only(nth(served(root, { initialize(root), open(root, "main.tl", text) }), 1))
  assert(refused.message == "cosmic.web.router is private to its directory in the standard library, and a project " ..
      "may not require it: require cosmic.web in its place, or ask that the module say `--- @public`",
    refused.message)
  assert(edge(refused, "start").character == 23, tostring(edge(refused, "start").character))
  local entry = served(root, { initialize(root), open(root, "main.tl", 'local web = require("cosmic.web")\nprint(web)\n') })
  assert(counts(entry) == "0", messages_of(nth(entry, 1)))
end

local function test_cosmics_own_library_never_requires_the_tool()
  local root = assert(Fs.mkdtemp("cosmic-lsp-"))
  -- What tells cosmic's own tree ([`internal.build.tree`]).
  assert(Fs.mkdirs(root .. "/core"))
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.write(root .. "/internal/build/importer.tl", EMPTY))
  local text = 'local importer = require("internal.build.importer")\nreturn importer\n'
  local built = assert(tree.built_from(root))
  local refused = only(nth(served(root, { initialize(root), open(root, "lang/thing.tl", text) }, nil, built), 1))
  assert(refused.message == "internal.build.importer is outside the library (cosmic/, internal/cosmic/, lang/); in cosmic's own tree a module of " ..
      "the library requires only the library, which sits below the tool and everything else: drop the require, or " ..
      "move lang/thing.tl out of the library", refused.message)
  local test = served(root, { initialize(root), open(root, "lang/thing_test.tl",
    'local importer = require("internal.build.importer")\nlocal function test_it() assert(importer) end\n') }, nil, built)
  assert(counts(test) == "0", messages_of(nth(test, 1)))
end

--- Cosmic's own tree is checked as its build checks it: an error that a marker of its line holds is none, in the document and
--- in a module it requires, and its library requires its own internals. A project's marker holds nothing.
local function test_cosmics_own_tree_is_held_by_its_markers()
  local root = assert(Fs.mkdtemp("cosmic-lsp-"))
  assert(Fs.mkdirs(root .. "/core"))
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.write(root .. "/internal/build/importer.tl", EMPTY))
  assert(Fs.mkdirs(root .. "/cosmic"))
  local threaded = "local record Held\n  co: thread? -- declared: thread_type\nend\nlocal h: Held = { co = nil }\nreturn h\n"
  assert(Fs.write(root .. "/cosmic/held.tl", threaded))
  assert(Fs.write(root .. "/cosmic/bare.tl", (threaded:gsub(" %-%- declared: thread_type", ""))))
  local built = assert(tree.built_from(root))
  --- What `text` is told as the file `name` of the tree.
  local function told(name: string, text: string): string
    return messages_of(nth(served(root, { initialize(root), open(root, name, text) }, nil, built), 1))
  end
  assert(told("cosmic/held.tl", threaded) == "", told("cosmic/held.tl", threaded))
  local wrong = 'local n: integer = "a"'
  assert(told("internal/build/one.tl", wrong .. " -- checked: not_assignable\nprint(n)\n") == "")
  assert(told("internal/build/one.tl", wrong .. "\nprint(n)\n"):find("not_assignable", 1, true) ~= nil)
  -- A marker that holds nothing is told, at the marker.
  local idle = "print(1) -- checked: not_assignable\n"
  local stale = only(nth(served(root, { initialize(root), open(root, "internal/build/one.tl", idle) }, nil, built), 1))
  assert(stale.message:find("its marker holds 1 finding of not_assignable", 1, true) == 1, stale.message)
  assert(edge(stale, "start").character == 9 and edge(stale, "end").character == #idle - 1, stale.message)
  -- Not beside an error, which may be why the finding is gone.
  local needed = 'local function f(): string\n  return "a"\nend\nlocal n: integer = f() -- checked: not_assignable\nprint(n)\n'
  assert(told("internal/build/one.tl", needed) == "")
  local typo = told("internal/build/one.tl", (needed:gsub("string", "strin")))
  assert(typo ~= "" and typo:find("its marker holds", 1, true) == nil, typo)
  local outside = project()
  local marked = only(nth(served(outside, { initialize(outside),
    open(outside, "one.tl", wrong .. " -- checked: not_assignable\nprint(n)\n") }), 1))
  assert(marked.code == "not_assignable", marked.message)
  assert(#nth(served(outside, { initialize(outside), open(outside, "one.tl", idle) }), 1) == 0)
  assert(told("internal/build/one.tl", 'local h = require("cosmic.held")\nprint(h)\n') == "")
  local bare = told("internal/build/one.tl", 'local h = require("cosmic.bare")\nprint(h)\n')
  assert(bare:find("cosmic.bare is refused (cosmic/bare.tl:2:", 1, true) == 1, bare)
  local inside = told("cosmic/two.tl", 'local errors = require("internal.cosmic.errors")\nprint(errors)\n')
  assert(inside:find("a project may require", 1, true) == nil, inside)
end

local function test_a_cycle_of_imports_is_refused_in_each_document_of_it()
  local root = project()
  assert(Fs.write(root .. "/a.tl", importing("b")))
  assert(Fs.write(root .. "/b.tl", importing("a")))
  local send = serving(root)
  local first = send({ initialize(root), open(root, "a.tl", importing("b")),
    open(root, "b.tl", importing("a")) })
  local in_a, in_b = only(nth(first, 1)), only(nth(first, 2))
  assert(in_a.message == "a cycle of imports reaches a", in_a.message)
  -- Worded as the build words it, whichever document is checked: the
  -- build visits modules by import path.
  assert(in_b.message == "a cycle of imports reaches a", in_b.message)
  assert(edge(in_a, "start").character == 18, tostring(edge(in_a, "start").character))
  -- b no longer requires a: both documents are published again, clear.
  local after = publications(send({ change(root, "b.tl", EMPTY) }))
  assert(#after == 4, tostring(#after))
  local b, a = assert(after[3]), assert(after[4])
  assert(b.uri:sub(-5) == "/b.tl" and #b.diagnostics == 0, b.uri)
  assert(a.uri:sub(-5) == "/a.tl" and #a.diagnostics == 0, a.uri)
end

local function test_a_template_is_checked_as_a_build_checks_one()
  local root = project()
  assert(Fs.write(root .. "/data.tl", "local record data\n  record Page\n    title: string\n  end\nend\nreturn data\n"))
  local good = "{{type Page from data}}{{mode text}}one {{.title}}"
  assert(Fs.write(root .. "/page.tmpl", good))
  local valid = served(root, { initialize(root), open(root, "page.tmpl", good) })
  assert(counts(valid) == "0", messages_of(nth(valid, 1)))
  local wrong = only(nth(served(root, { initialize(root),
    open(root, "page.tmpl", "{{type Page from data}}{{mode text}}one {{.nope}}") }), 1))
  assert(wrong.message == "`data.Page` has no field `nope` (field_unknown): declare `nope` in `data.Page`; the members of `data.Page` are `title`",
    wrong.message)
  -- A place in the template's Teal is none in the template: its start.
  assert(edge(wrong, "start").line == 0 and edge(wrong, "start").character == 0)
  local broken = only(nth(served(root, { initialize(root),
    open(root, "page.tmpl", "{{type Page from data}}\n{{mode text}}one {{.title") }), 1))
  assert(broken.message == "unterminated action: no closing }}", broken.message)
  assert(edge(broken, "start").line == 1 and edge(broken, "start").character == 17,
    tostring(edge(broken, "start").line) .. ":" .. tostring(edge(broken, "start").character))
end

--- A global an earlier text declared is no longer declared: neither its
--- own document's next text nor another document is checked against it.
local function test_a_global_an_earlier_text_declared_is_gone()
  local root = project()
  local ran = served(root, { initialize(root),
    open(root, "a.tl", "global G_X: integer\n" .. EMPTY),
    change(root, "a.tl", "global G_X: string\n" .. EMPTY),
    open(root, "b.tl", "global G_X: boolean\n" .. EMPTY),
  })
  assert(counts(ran) == "1,1,1", counts(ran) .. "\n" .. messages_of(nth(ran, 2)) .. "\n" ..
      messages_of(nth(ran, 3)))
  assert(messages_of(nth(ran, 3)) == "`global` declares a global, which a program may not " ..
      "(global_in_program): write `local`; a module shares a value by returning it for others to `require`", messages_of(nth(ran, 3)))
end

local function test_a_refused_type_require_is_worded_as_a_build_words_it()
  local root = project()
  assert(Fs.write(root .. "/ledger.tl", "local total: integer = 1\nreturn total\n"))
  local text = 'local type L = require("ledger")\nlocal m: L.Month = { n = 1 }\nreturn m\n'
  local found = only(nth(served(root, { initialize(root), open(root, "main.tl", text) }), 1))
  assert(found.message == "the module `ledger` returns no declaration, so `L.Month` names no type " ..
      "(member_missing): return a record, class, interface or enum from `ledger` (`return Name`), " ..
      "or import a module that does", found.message)
  assert(edge(found, "start").line == 1 and edge(found, "start").character == 9,
    tostring(edge(found, "start").line) .. ":" .. tostring(edge(found, "start").character))
end

--- A standard-library module of cosmic's own tree is held to its stub:
--- it must end by returning a name whose last declaration spells its type.
--- The checker already refuses a module that returns anything else
--- (`export_not_declared`), wherever it stands, so no module it accepts
--- has a stub that keeps every statement.
local function test_cosmics_own_tree_holds_a_standard_module_to_its_stub()
  local root = project()
  local unpruned = "local x = 1\nreturn { x = x }\n"
  local refusal = "this module returns `{ x = x }`, which no declaration describes (export_not_declared): " ..
    "return a record, class, interface or enum of the module, or a local declared with its type"
  local elsewhere = only(nth(served(root, { initialize(root), open(root, "cosmic/thing.tl", unpruned) }), 1))
  assert(elsewhere.message == refusal, elsewhere.message)
  -- What tells cosmic's own tree ([`internal.build.tree`]).
  assert(Fs.mkdirs(root .. "/core"))
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.write(root .. "/internal/build/importer.tl", EMPTY))
  local own = only(nth(served(root, { initialize(root), open(root, "cosmic/thing.tl", unpruned) }), 1))
  assert(own.message == refusal, own.message)
  local pruned = "--- Things.\nlocal record thing\nend\n\n--- Twice `n`.\n" ..
    "function thing.double(n: integer): integer\n  return n * 2\nend\n\nreturn thing\n"
  local good = served(root, { initialize(root), open(root, "cosmic/thing.tl", pruned) })
  assert(counts(good) == "0", messages_of(nth(good, 1)))
end

--- A declaration is read under its own `.d.tl` below the root, as a
--- build reads it: the module is the type it declares.
local function test_a_declaration_is_read_under_its_own_name()
  local root = project()
  assert(Fs.mkdirs(root .. "/lib"))
  assert(Fs.write(root .. "/lib/decl.d.tl", "--- @kind binding\nlocal record Decl\n  list: {integer}\nend\nreturn Decl\n"))
  local text = 'local d = require("lib.decl")\nlocal s: string = d.list\nreturn s\n'
  local found = only(nth(served(root, { initialize(root), open(root, "main.tl", text) }), 1))
  assert(found.message == "`d.list` is `{integer}`, where `string` is wanted as the value of `s` " ..
      "(not_assignable): pass a value of type `string`, or change the declaration to `{integer}`", found.message)
end

--- A project file named for a module of the language is never what a `require` of it reads, as in a build: the module is the
--- binary's own, which is a global.
local function test_a_file_named_for_a_module_of_the_language_is_not_what_its_require_reads()
  local root = project()
  assert(Fs.write(root .. "/math.d.tl", "--- @kind binding\nlocal record M\n  abs: function(integer): string\nend\nreturn M\n"))
  local text = 'local s: string = require("math").abs(-1)\nreturn s\n'
  local found = only(nth(served(root, { initialize(root), open(root, "main.tl", text) }), 1))
  assert(found.message:find("the project has no module `math` (require_unknown)", 1, true) ~= nil, found.message)
  assert(found.message:find("`math` is a global the language declares, available without `require`", 1, true) ~= nil,
    found.message)
end

--- A module is required by its whole name, the one the run time resolves: the editor refuses `require("m")` of `b/m.tl` on the
--- requiring document, and accepts `require("b.m")`.
local function test_a_bare_last_segment_of_a_module_is_refused_on_the_requiring_document()
  local root = project()
  assert(Fs.mkdirs(root .. "/b"))
  assert(Fs.write(root .. "/b/m.tl", "local record M\n  n: integer\nend\nreturn M\n"))
  local bare = 'local m = require("m")\nprint(m)\n'
  local found = only(nth(served(root, { initialize(root), open(root, "main.tl", bare) }), 1))
  assert(found.message:find("the project has no module `m`; did you mean `b.m` (b/m.tl)? (require_unknown)", 1, true) == 1,
    found.message)
  assert(edge(found, "start").line == 0, tostring(edge(found, "start").line))
  local whole = 'local M = require("b.m")\nlocal m: M = { n = 1 }\nreturn m\n'
  local good = served(root, { initialize(root), open(root, "main.tl", whole) })
  assert(counts(good) == "0", messages_of(nth(good, 1)))
  -- Nor is the document's own module: `b/m.tl` requiring `m` would be told `b.m`, a cycle.
  assert(Fs.write(root .. "/b/m.tl", 'local m = require("m")\nprint(m)\n'))
  local own = only(nth(served(root, { initialize(root), open(root, "b/m.tl", 'local m = require("m")\nprint(m)\n') }), 1))
  assert(own.message:find("the project has no module `m` (require_unknown)", 1, true) == 1, own.message)
  -- A module the document may not require is no hint: `x/y/m.tl` is private to `x/y/`.
  assert(Fs.mkdirs(root .. "/x/y"))
  assert(Fs.write(root .. "/x/y/m.tl", "local record M\n  n: integer\nend\nreturn M\n"))
  local private = 'local m = require("y.m")\nprint(m)\n'
  local told = only(nth(served(root, { initialize(root), open(root, "main.tl", private) }), 1))
  assert(told.message:find("the project has no module `y.m` (require_unknown)", 1, true) == 1, told.message)
end

--- A `.d.tl` beside a `.tl` of its module is refused by the build, and each of the two documents is told so at its first
--- line, in the words the build uses ([`internal.build.driver.pairing`]); deleting the declaration clears it, though the pair was cached.
local function test_a_declaration_beside_its_source_is_refused_in_each_document_of_the_pair()
  local root = project()
  assert(Fs.mkdirs(root .. "/lib"))
  local declaration = "local record M\n  n: integer\nend\nreturn M\n"
  local source = "local record M\n  n: integer\nend\nlocal m: M = { n = 1 }\nreturn m\n"
  assert(Fs.write(root .. "/lib/m.d.tl", declaration))
  assert(Fs.write(root .. "/lib/m.tl", source))
  local send = serving(root)
  local first = send({ initialize(root), open(root, "lib/m.tl", source), open(root, "lib/m.d.tl", declaration) })
  local words = "lib/m.tl is already the module lib.m. A .d.tl is only for a module implemented in C, and the .tl is what " ..
    "is checked, so one module cannot have both. If the .tl is the module, delete lib/m.d.tl. To keep both, rename " ..
    "one of them so that they are different modules."
  local in_source, in_declaration = only(nth(first, 1)), only(nth(first, 2))
  assert(in_source.message == words, in_source.message)
  assert(in_declaration.message == words, in_declaration.message)
  assert(edge(in_source, "start").line == 0 and edge(in_source, "start").character == 0)
  -- The declaration is deleted and its document closed: the pair is gone, and the source is published clear.
  assert(Fs.remove(root .. "/lib/m.d.tl"))
  local after = send({ close(root, "lib/m.d.tl"), session_fixture.changed_on_disk(root, "lib/m.d.tl"),
    change(root, "lib/m.tl", source .. "\n") })
  local last = publications(after)
  local final = assert(last[#last])
  assert(final.uri:sub(-9) == "/lib/m.tl" and #final.diagnostics == 0, final.uri .. " " .. tostring(#final.diagnostics))
end

--- `x.tl` beside `x/init.tl` are one module, which the build refuses ([`internal.build.analysis_schema.sharing`]): each of the two documents
--- is told so at its first line, in the build's words, whichever is open, both from the first stage (cold) and when the pair
--- appears after a good stage (warm); deleting one file clears it. A file that requires `x` finds no module cold, but warm still
--- reads the `x.tl` last staged, and says so ([`internal.build.lsp.source.banner`]).
local function test_two_files_of_one_module_are_refused_in_each_document()
  local words = "x.tl and x/init.tl both answer to import path 'x'; delete or rename one"
  local outer = "local record X\n  n: integer\nend\nreturn X\n"
  local inner = "local record X\n  m: string\nend\nreturn X\n"
  local user = 'local X = require("x")\nlocal v: X = { n = 1 }\nreturn v\n'
  -- The last publication of each file by its last path segment: its first message, "|", and how many it holds.
  local function last_told(ran: session_fixture.Ran): {string:string}
    local seen: mut {string:string} = {}
    for _, published in ipairs(publications(ran)) do
      local d = published.diagnostics[1]
      seen[assert(published.uri:match("[^/]*$"))] = (if d ~= nil then d.message else "" end) .. "|" ..
        tostring(#published.diagnostics)
    end
    return seen
  end
  for _, cold in ipairs({ true, false }) do
    local label = (if cold then "cold" else "warm" end)
    local root = project()
    assert(Fs.mkdirs(root .. "/x"))
    assert(Fs.write(root .. "/x.tl", outer))
    assert(Fs.write(root .. "/main.tl", user))
    local send = serving(root)
    local opened = { open(root, "x.tl", outer), open(root, "x/init.tl", inner), open(root, "main.tl", user) }
    if cold then
      assert(Fs.write(root .. "/x/init.tl", inner))
      local ran = send({ initialize(root), table.unpack(opened) })
      local in_outer, in_inner = only(nth(ran, 1)), only(nth(ran, 2))
      assert(in_outer.message == words, label .. ": " .. in_outer.message)
      assert(in_inner.message == words, label .. ": " .. in_inner.message)
      assert(edge(in_outer, "start").line == 0 and edge(in_outer, "start").character == 0)
      local requiring = messages_of(nth(ran, 3))
      assert(requiring:find("the project has no module `x` (require_unknown)", 1, true) ~= nil, label .. ": " .. requiring)
    else
      local good = send({ initialize(root), open(root, "x.tl", outer), open(root, "main.tl", user) })
      assert(counts(good) == "0,0", messages_of(nth(good, 1)) .. messages_of(nth(good, 2)))
      assert(Fs.write(root .. "/x/init.tl", inner))
      local seen = last_told(send({ session_fixture.changed_on_disk(root, "x/init.tl"), table.unpack(opened) }))
      assert(seen["x.tl"] == words .. "|1" and seen["init.tl"] == words .. "|1", label .. ": " .. tostring(seen["x.tl"]))
      -- The requiring file still reads the stage before the pair, and says so.
      assert(seen["main.tl"] == "the build refuses this tree: " .. words .. "; modules are as last staged|1",
        label .. ": " .. tostring(seen["main.tl"]))
    end
    -- One file is deleted: the pair is gone and the requiring file reads the one that is left.
    assert(Fs.remove(root .. "/x/init.tl"))
    local after = send({ close(root, "x/init.tl"), session_fixture.changed_on_disk(root, "x/init.tl"),
      change(root, "x.tl", outer .. "\n"), change(root, "main.tl", user) })
    local seen = last_told(after)
    assert(seen["x.tl"] == "|0" and seen["main.tl"] == "|0", label .. ": " .. tostring(seen["x.tl"]) .. "," .. tostring(seen["main.tl"]))
  end
end

--- While the stage is refused every open document of the project is told the build's refusal at its first line, one error, and
--- what it is served from: the modules as last staged, or, cold, none. The banner changes with the refusal and clears with it,
--- on every document. A document the refusal names is told its own message alone.
local function test_every_open_document_is_told_the_refusal_while_the_stage_is_refused()
  local record = "local record X\n  n: integer\nend\nreturn X\n"
  local other_record = "local record X\n  m: string\nend\nreturn X\n"
  local clean = "local n: integer = 1\nreturn n\n"
  local user = 'local X = require("x")\nlocal v: X = { n = 1 }\nreturn v\n'
  local x_said = "the build refuses this tree: x.tl and x/init.tl both answer to import path 'x'; delete or rename one; "
  local z_said = "the build refuses this tree: z.tl and z/init.tl both answer to import path 'z'; delete or rename one; "
  local function last_told(ran: session_fixture.Ran): {string:string}
    local seen: mut {string:string} = {}
    for _, published in ipairs(publications(ran)) do
      local d = published.diagnostics[1]
      seen[assert(published.uri:match("[^/]*$"))] = (if d ~= nil then d.message else "" end) .. "|" ..
        tostring(#published.diagnostics)
    end
    return seen
  end
  -- Warm: a good stage, then the pair appears.
  local root = project()
  assert(Fs.mkdirs(root .. "/x"))
  assert(Fs.write(root .. "/x.tl", record))
  assert(Fs.write(root .. "/main.tl", user))
  assert(Fs.write(root .. "/clean.tl", clean))
  local send = serving(root)
  local good = send({ initialize(root), open(root, "x.tl", record), open(root, "main.tl", user),
    open(root, "clean.tl", clean) })
  assert(counts(good) == "0,0,0", messages_of(nth(good, 1)) .. messages_of(nth(good, 2)) .. messages_of(nth(good, 3)))
  assert(Fs.write(root .. "/x/init.tl", other_record))
  local warm = last_told(send({ session_fixture.changed_on_disk(root, "x/init.tl") }))
  assert(warm["clean.tl"] == x_said .. "modules are as last staged|1", tostring(warm["clean.tl"]))
  assert(warm["main.tl"] == x_said .. "modules are as last staged|1", tostring(warm["main.tl"]))
  assert(warm["x.tl"] == "x.tl and x/init.tl both answer to import path 'x'; delete or rename one|1", tostring(warm["x.tl"]))
  -- The refusal changes: the banner is the new one on every document.
  assert(Fs.remove(root .. "/x/init.tl"))
  assert(Fs.mkdirs(root .. "/z"))
  assert(Fs.write(root .. "/z.tl", record))
  assert(Fs.write(root .. "/z/init.tl", other_record))
  local changed = last_told(send({ session_fixture.changed_on_disk(root, "x/init.tl"),
    session_fixture.changed_on_disk(root, "z.tl") }))
  assert(changed["clean.tl"] == z_said .. "modules are as last staged|1", tostring(changed["clean.tl"]))
  assert(changed["main.tl"] == z_said .. "modules are as last staged|1", tostring(changed["main.tl"]))
  -- It clears: every document is clear again.
  assert(Fs.remove(root .. "/z/init.tl"))
  local cleared = last_told(send({ session_fixture.changed_on_disk(root, "z/init.tl") }))
  assert(cleared["clean.tl"] == "|0" and cleared["main.tl"] == "|0", tostring(cleared["clean.tl"]) .. "," .. tostring(cleared["main.tl"]))
  -- Cold: the pair is there from the first stage, so no module is staged and a clean file says why.
  local cold_root = project()
  assert(Fs.mkdirs(cold_root .. "/x"))
  assert(Fs.write(cold_root .. "/x.tl", record))
  assert(Fs.write(cold_root .. "/x/init.tl", other_record))
  assert(Fs.write(cold_root .. "/clean.tl", clean))
  local cold_send = serving(cold_root)
  local cold = last_told(cold_send({ initialize(cold_root), open(cold_root, "clean.tl", clean) }))
  assert(cold["clean.tl"] == x_said .. "no module is staged yet|1", tostring(cold["clean.tl"]))
  assert(Fs.remove(cold_root .. "/x/init.tl"))
  local cold_cleared = last_told(cold_send({ session_fixture.changed_on_disk(cold_root, "x/init.tl") }))
  assert(cold_cleared["clean.tl"] == "|0", tostring(cold_cleared["clean.tl"]))
end

--- Two declaration files of one module are told in the words of the derive that refused them, as two sources are.
local function test_two_declaration_files_of_one_module_are_told_the_derives_words()
  local root = project()
  assert(Fs.mkdirs(root .. "/x"))
  local declaration = "--- @kind binding\nlocal record X\n  n: integer\nend\nreturn X\n"
  assert(Fs.write(root .. "/x.d.tl", declaration))
  assert(Fs.write(root .. "/x/init.d.tl", declaration))
  local ran = served(root, { initialize(root), open(root, "x.d.tl", declaration), open(root, "x/init.d.tl", declaration) })
  local words = "x.d.tl and x/init.d.tl both answer to import path 'x'; delete or rename one"
  assert(only(nth(ran, 1)).message == words, messages_of(nth(ran, 1)))
  assert(only(nth(ran, 2)).message == words, messages_of(nth(ran, 2)))
end

--- The first message of the last publication of the file `name`.
local function last_banner(ran: session_fixture.Ran, name: string): string
  local found = ""
  for _, published in ipairs(publications(ran)) do
    if published.uri:match("[^/]*$") == name then
      local d = published.diagnostics[1]
      found = (if d ~= nil then d.message else "" end)
    end
  end
  return found
end

--- A document is told its own pair's message only where that is what the stage reported: with `x.tl` beside `x/init.tl` and `z.tl`
--- beside a `z.d.tl`, the stage reports `x`, so the documents of `z` are told that, and once `x` is mended they are told theirs. One
--- the stage reports together with another still names it.
local function test_a_pair_is_told_its_own_message_only_where_the_stage_reported_it()
  local record = "local record X\n  n: integer\nend\nreturn X\n"
  local declaration = "--- @kind binding\n" .. record
  local root = project()
  assert(Fs.mkdirs(root .. "/x"))
  assert(Fs.write(root .. "/x.tl", record))
  assert(Fs.write(root .. "/x/init.tl", record))
  assert(Fs.write(root .. "/z.tl", record))
  assert(Fs.write(root .. "/z.d.tl", declaration))
  local send = serving(root)
  local x_words = "x.tl and x/init.tl both answer to import path 'x'; delete or rename one"
  local ran = send({ initialize(root), open(root, "x.tl", record), open(root, "z.tl", record),
    open(root, "z.d.tl", declaration) })
  local banner = "the build refuses this tree: " .. x_words .. "; no module is staged yet"
  assert(only(nth(ran, 1)).message == x_words, messages_of(nth(ran, 1)))
  assert(only(nth(ran, 2)).message == banner, messages_of(nth(ran, 2)))
  assert(only(nth(ran, 3)).message == banner, messages_of(nth(ran, 3)))
  -- `x` is mended: the stage now reports the pair of `z`, and its documents are told it.
  assert(Fs.remove(root .. "/x/init.tl"))
  local mended = send({ session_fixture.changed_on_disk(root, "x/init.tl") })
  local seen: mut {string:string} = {}
  for _, published in ipairs(publications(mended)) do
    local d = published.diagnostics[1]
    seen[assert(published.uri:match("[^/]*$"))] = (if d ~= nil then d.message else "" end)
  end
  local told = assert(seen["z.tl"])
  assert(told:find("z.tl is already the module z. A .d.tl is only", 1, true) == 1, told)
  assert(seen["z.d.tl"] == told, tostring(seen["z.d.tl"]))
  -- The document of `x` is clear of its own pair now and is told the one the stage reports.
  assert(assert(seen["x.tl"]):find("the build refuses this tree: z.d.tl: z.tl is already the module z.", 1, true) == 1, seen["x.tl"])
  -- An untagged `u.d.tl` joins what the stage reports, which holds the pair of `z` still: its documents keep their message.
  assert(Fs.write(root .. "/u.d.tl", record))
  local both = last_banner(send({ session_fixture.changed_on_disk(root, "u.d.tl") }), "z.tl")
  assert(both:find("z.tl is already the module z. A .d.tl is only", 1, true) == 1, both)
end

--- A third file of the module (`x.d.tl` beside `x.tl` and `x/init.tl`) leaves each document one message: the stage reports the
--- two sources, so they are told that, and the declaration is told the stage's text, not a pairing the stage did not report.
local function test_three_files_of_one_module_leave_each_document_one_message()
  local root = project()
  assert(Fs.mkdirs(root .. "/x"))
  local declaration = "--- @kind binding\nlocal record X\n  n: integer\nend\nreturn X\n"
  local outer = "local record X\n  n: integer\nend\nreturn X\n"
  local inner = "local record X\n  m: string\nend\nreturn X\n"
  assert(Fs.write(root .. "/x.d.tl", declaration))
  assert(Fs.write(root .. "/x.tl", outer))
  assert(Fs.write(root .. "/x/init.tl", inner))
  local ran = served(root, { initialize(root), open(root, "x.d.tl", declaration), open(root, "x.tl", outer),
    open(root, "x/init.tl", inner) })
  local sharing = "x.tl and x/init.tl both answer to import path 'x'; delete or rename one"
  assert(only(nth(ran, 1)).message == "the build refuses this tree: " .. sharing .. "; no module is staged yet",
    messages_of(nth(ran, 1)))
  assert(only(nth(ran, 2)).message == sharing, messages_of(nth(ran, 2)))
  assert(only(nth(ran, 3)).message == sharing, messages_of(nth(ran, 3)))
end

--- A `.d.tl` that names no kind is refused by the build, and its document is told so at its first line, in the words the build
--- uses ([`internal.build.driver.naming`]); tagged a binding it is published clear, and tagged `language` outside the two files of
--- the globals it is refused again.
local function test_a_declaration_that_names_nothing_is_refused_in_its_document()
  local root = project()
  assert(Fs.mkdirs(root .. "/lib"))
  local record_text = "local record M\n  n: integer\nend\nreturn M\n"
  assert(Fs.write(root .. "/lib/m.d.tl", record_text))
  local send = serving(root)
  local first = send({ initialize(root), open(root, "lib/m.d.tl", record_text) })
  local told = only(nth(first, 1))
  assert(told.message == "a .d.tl must name what it is, and this one names nothing. If it declares a module " ..
      "implemented in C, add the line `--- @kind binding` to its leading comment; otherwise write it as a .tl (types and " ..
      "code in a .tl are checked and real at run time).", told.message)
  assert(edge(told, "start").line == 0 and edge(told, "start").character == 0)
  -- Tagged a binding, the document is published clear.
  local tagged = "--- @kind binding\n" .. record_text
  assert(Fs.write(root .. "/lib/m.d.tl", tagged))
  local after = send({ session_fixture.changed_on_disk(root, "lib/m.d.tl"), change(root, "lib/m.d.tl", tagged) })
  local last = assert(publications(after)[#publications(after)])
  assert(last.uri:sub(-11) == "/lib/m.d.tl" and #last.diagnostics == 0, last.uri .. " " .. tostring(#last.diagnostics))
  -- Tagged for the language, outside the two files of the globals, it is refused.
  local language = "--- @kind language\n" .. record_text
  assert(Fs.write(root .. "/lib/m.d.tl", language))
  local again = send({ session_fixture.changed_on_disk(root, "lib/m.d.tl"), change(root, "lib/m.d.tl", language) })
  local refused = assert(publications(again)[#publications(again)])
  local message = assert(refused.diagnostics[1]).message
  assert(#refused.diagnostics == 1 and message:find("`--- @kind language` is accepted only when building cosmic's own tree", 1, true) == 1, message)
end

--- The two files of the language's globals are accepted when they are opened in cosmic's own tree, and a project's file at the
--- same path is refused for the kind.
local function test_the_language_files_are_accepted_in_the_own_tree_and_refused_in_a_project()
  local text = "--- @kind language\nglobal thing: integer\n"
  local root = assert(Fs.mkdtemp("cosmic-lsp-"))
  assert(Fs.mkdirs(root .. "/core"))
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.mkdirs(root .. "/lang"))
  assert(Fs.write(root .. "/internal/build/importer.tl", EMPTY))
  assert(Fs.write(root .. "/lang/stdlib.d.tl", text))
  local built = assert(tree.built_from(root))
  local own = served(root, { initialize(root), open(root, "lang/stdlib.d.tl", text) }, nil, built)
  assert(counts(own) == "0", messages_of(nth(own, 1)))
  for _, file in ipairs({ "lang/stdlib.d.tl", "lang/prelude.d.tl" }) do
    local project_root = project()
    assert(Fs.mkdirs(project_root .. "/lang"))
    assert(Fs.write(project_root .. "/" .. file, text))
    local told = only(nth(served(project_root, { initialize(project_root), open(project_root, file, text) }), 1))
    assert(told.message:find("`--- @kind language` is accepted only when building cosmic's own tree", 1, true) == 1, told.message)
  end
end

--- A pair that appears after a good stage, and one that is gone, are told with no change to the text of the open document:
--- the stage moves what the check was of, so the publish kept is made again.
local function test_a_pair_that_comes_and_goes_on_disk_moves_a_document_that_did_not_change()
  local root = project()
  assert(Fs.mkdirs(root .. "/lib"))
  local declaration = "local record M\n  n: integer\nend\nreturn M\n"
  local source = "local record M\n  n: integer\nend\nlocal m: M = { n = 1 }\nreturn m\n"
  assert(Fs.write(root .. "/lib/m.tl", source))
  local send = serving(root)
  local good = send({ initialize(root), open(root, "lib/m.tl", source) })
  assert(counts(good) == "0", messages_of(nth(good, 1)))
  -- The declaration appears on disk beside the source; the document is the same text.
  assert(Fs.write(root .. "/lib/m.d.tl", declaration))
  local refused = publications(send({ session_fixture.changed_on_disk(root, "lib/m.d.tl"),
    change(root, "lib/m.tl", source) }))
  local told = assert(refused[#refused])
  assert(told.uri:sub(-9) == "/lib/m.tl" and #told.diagnostics == 1, told.uri .. " " .. tostring(#told.diagnostics))
  -- It is deleted again; the document is still the same text.
  assert(Fs.remove(root .. "/lib/m.d.tl"))
  local cleared = publications(send({ session_fixture.changed_on_disk(root, "lib/m.d.tl"),
    change(root, "lib/m.tl", source) }))
  local clear = assert(cleared[#cleared])
  assert(clear.uri:sub(-9) == "/lib/m.tl" and #clear.diagnostics == 0, clear.uri .. " " .. tostring(#clear.diagnostics))
end

--- A pair under `testdata/` is a fixture of a test, left out of the program, and its documents are told nothing, though
--- another pair of the tree is refused.
local function test_a_pair_under_testdata_is_told_nothing_though_another_pair_is_refused()
  local root = project()
  assert(Fs.mkdirs(root .. "/lib"))
  assert(Fs.mkdirs(root .. "/testdata"))
  local declaration = "local record M\n  n: integer\nend\nreturn M\n"
  local source = "local record M\n  n: integer\nend\nlocal m: M = { n = 1 }\nreturn m\n"
  for _, dir in ipairs({ "lib", "testdata" }) do
    assert(Fs.write(root .. "/" .. dir .. "/m.d.tl", declaration))
    assert(Fs.write(root .. "/" .. dir .. "/m.tl", source))
  end
  local ran = served(root, { initialize(root), open(root, "lib/m.tl", source), open(root, "testdata/m.tl", source),
    open(root, "testdata/m.d.tl", declaration) })
  assert(#nth(ran, 1) == 1, messages_of(nth(ran, 1)))
  assert(#nth(ran, 2) == 0, messages_of(nth(ran, 2)))
  assert(#nth(ran, 3) == 0, messages_of(nth(ran, 3)))
end

--- Closing a document that stood for its file with another text checks
--- the other open documents again: the cycle of imports it closed is gone
--- with it.
local function test_closing_an_unsaved_document_checks_the_others_again()
  local root = project()
  local a = importing("b")
  assert(Fs.write(root .. "/a.tl", a))
  assert(Fs.write(root .. "/b.tl", importing("c")))
  assert(Fs.write(root .. "/c.tl", EMPTY))
  local send = serving(root)
  local first = send({ initialize(root), open(root, "a.tl", a),
    open(root, "c.tl", importing("a")) })
  assert(counts(first) == "0,1,1", counts(first))
  assert(only(nth(first, 3)).message == "a cycle of imports reaches a", messages_of(nth(first, 3)))
  local closed = publications(send({ close(root, "c.tl") }))
  assert(#closed == 5, tostring(#closed))
  local c, a_again = assert(closed[4]), assert(closed[5])
  assert(c.uri:sub(-5) == "/c.tl" and #c.diagnostics == 0, c.uri)
  assert(a_again.uri:sub(-5) == "/a.tl" and #a_again.diagnostics == 0, a_again.uri)
end

--- A change of an open module checks again the open documents that
--- require it, once its own check is published, and so does closing it;
--- changes read together are checked as their last.
local function test_the_dependents_of_a_changed_or_closed_document_are_checked_again()
  local root = project()
  local integer = "local record helper\nend\n\nfunction helper.twice(n: integer): integer\n  return n * 2\nend\n\nreturn helper\n"
  local text = "local record helper\nend\n\nfunction helper.twice(n: integer): string\n  return tostring(n * 2)\nend\n\n" ..
    "return helper\n"
  assert(Fs.write(root .. "/helper.tl", integer))
  local main = 'local helper = require("helper")\nlocal n: integer = helper.twice(2)\nreturn n\n'
  local send = serving(root)
  assert(counts(send({ initialize(root), open(root, "helper.tl", integer), open(root, "main.tl", main) })) ==
      "0,0")
  local changed = publications(send({ change(root, "helper.tl", text) }))
  assert(#changed == 4, tostring(#changed))
  local dependent = assert(changed[4])
  assert(dependent.uri:sub(-8) == "/main.tl", dependent.uri)
  assert(only(dependent.diagnostics).message == "`helper.twice(2)` is `string`, where `integer` is wanted " ..
      "as the value of `n` (not_assignable): pass a value of type `integer`, or change the declaration to `string`",
    messages_of(dependent.diagnostics))
  local closed = publications(send({ close(root, "helper.tl") }))
  assert(#closed == 6, tostring(#closed))
  local cleared = assert(closed[6])
  assert(cleared.uri:sub(-8) == "/main.tl" and #cleared.diagnostics == 0, cleared.uri)
  -- Read together, a change and its undoing are one change, to the text
  -- main was checked against: helper alone is published.
  local again = serving(root)
  again({ initialize(root), open(root, "helper.tl", integer), open(root, "main.tl", main) })
  local undone = publications(again({ change(root, "helper.tl", text), change(root, "helper.tl", integer) }))
  assert(#undone == 3, tostring(#undone))
end

--- The dependents of a changed document are every open document that
--- reaches it through the modules on disk: one that requires a module
--- that requires it, and one the stage does not list, which requires one
--- that does.
local function test_a_dependent_reached_through_another_module_is_checked_again()
  local root = project()
  local integer = "local record helper\n  record Item\n    n: integer\n  end\nend\n\nreturn helper\n"
  local text = "local record helper\n  record Item\n    n: string\n  end\nend\n\nreturn helper\n"
  assert(Fs.write(root .. "/helper.tl", integer))
  assert(Fs.write(root .. "/mid.tl", 'local helper = require("helper")\nlocal type Item = helper.Item\n\n' ..
      "local record mid\nend\n\nfunction mid.item(): Item\n  return { n = 1 }\nend\n\nreturn mid\n"))
  local top = 'local mid = require("mid")\nlocal item = mid.item()\nlocal n: integer = item.n\nreturn n\n'
  assert(Fs.write(root .. "/top.tl", top))
  local send = serving(root)
  -- fresh.tl is on no disk: the stage lists no module of it.
  assert(counts(send({ initialize(root), open(root, "helper.tl", integer), open(root, "top.tl", top),
    open(root, "fresh.tl", top) })) == "0,0,0")
  local changed = publications(send({ change(root, "helper.tl", text) }))
  -- What each document was told after the change, by its file's name.
  local told: mut {string:string} = {}
  for i = 4, #changed do
    local publication = assert(changed[i])
    told[publication.uri:match("[^/]+$") or ""] = messages_of(publication.diagnostics)
  end
  local wrong = "`item.n` is `string`, where `integer` is wanted as the value of `n` (not_assignable): " ..
    "pass a value of type `integer`, or change the declaration to `string`"
  assert(told["top.tl"] == wrong, "the open document requiring mid, which requires helper: " ..
      (told["top.tl"] or "not published"))
  assert(told["fresh.tl"] == wrong, "the open document no stage lists, requiring mid: " ..
      (told["fresh.tl"] or "not published"))
end

--- A document that is no file below the root publishes nothing, which
--- no build there reads: one of another directory, an `untitled:` one,
--- and one whose path leaves the root by `..`. One below the root that
--- the stage does not list yet is the root's, and is checked, as is one
--- whose path leaves the root and comes back.
local function test_a_document_that_is_no_file_below_the_root_publishes_nothing()
  local root = project()
  local elsewhere = assert(Fs.mkdtemp("cosmic-lsp-"))
  local bad = 'local n: integer = "no"\nreturn n\n'
  local untitled = '{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":' ..
    '{"uri":"untitled:Untitled-1.tl","languageId":"teal","version":1,"text":' ..
    '"local n: integer = \\"no\\"\\nreturn n\\n"}}}'
  local ran = served(root, { initialize(root), open(elsewhere, "y.tl", bad), untitled,
    open(root, "../" .. (elsewhere:match("[^/]+$") or "") .. "/y.tl", bad), open(root, "sub/../new.tl", bad),
    open(root, "../" .. (root:match("[^/]+$") or "") .. "/back.tl", bad) })
  assert(counts(ran) == "0,0,0,1,1", counts(ran))
  local new = assert(publications(ran)[4])
  assert(new.uri:sub(-14) == "/sub/../new.tl", new.uri)
end

local function test_the_probe_made_for_a_document_goes_when_the_document_is_closed()
  local root = project()
  local checker = check.new(root, function(_: string) end, function(): check.Hinted
    return { databases = {}, public = {} }
  end)
  local document = check.document("file://" .. root .. "/main.tl", "main.tl", "local a = 1\nreturn a\n")
  check.opened(checker, document)
  assert(check.probe(checker, document, "local a = 2\nreturn a\n") ~= nil)
  assert(checker.probed ~= nil)
  -- The probe of another document stays.
  local other = check.document("file://" .. root .. "/other.tl", "other.tl", "return 1\n")
  check.opened(checker, other)
  check.closed(checker, other)
  assert(checker.probed ~= nil)
  check.closed(checker, document)
  assert(checker.probed == nil)
  check.close(checker)
end

--- A syntax error that names a second place links it, as a finding about two places does: the `if` an `end` is missing
--- for, the `return` a statement follows.
local function test_a_syntax_error_links_the_opener_it_names()
  local root = project()
  local cases: {{string}} = {
    { "print(1)\nif 1 > 0 then\n  print(2)\n", "1:0" },
    { "local function f(): integer\n  return 1\n  print(2)\nend\nprint(f())\n", "1:2" },
  }
  for _, case in ipairs(cases) do
    local text, want = assert(case[1]), assert(case[2])
    local told = nth(served(root, { initialize(root), open(root, "main.tl", text) }), 1)
    assert(#told == 1, messages_of(told))
    local d = assert(told[1])
    local related = assert((d.relatedInformation or {})[1], "no related place: " .. messages_of(told))
    local first = assert(related.location.range["start"])
    local got = tostring(first.line) .. ":" .. tostring(first.character)
    assert(related.location.uri:sub(-8) == "/main.tl" and got == want, got .. " " .. messages_of(told))
  end
end

--- A diagnostic of the checker spans the place it names, not one word from its column; a finding about two places links the
--- second; a warning is published as one, though a build refuses it too.
local function test_a_checker_diagnostic_carries_its_span_its_other_place_and_its_kind()
  local root = project()
  local text = 'local n: integer = "abc"\nlocal unused = 1\nprint(n)\n' ..
    "local function g(): integer return 1 end\nlocal function g(): integer return 2 end\nprint(g())\n"
  local told = nth(served(root, { initialize(root), open(root, "main.tl", text) }), 1)
  local by_code: mut {string: session_fixture.Diagnostic} = {}
  for _, d in ipairs(told) do
    local code = d.code
    if code ~= nil then by_code[code] = d end
  end
  local wrong = assert(by_code["not_assignable"], messages_of(told))
  local start, stop = edge(wrong, "start"), edge(wrong, "end")
  assert(start.line == 0 and start.character == 19 and stop.line == 0 and stop.character == 24,
    tostring(start.character) .. "-" .. tostring(stop.character))
  assert(wrong.severity == 1, tostring(wrong.severity))
  local unused = assert(by_code["unused_variable"], messages_of(told))
  assert(unused.severity == 2, tostring(unused.severity))
  local shadows = assert(by_code["shadows"], messages_of(told))
  local related = assert((shadows.relatedInformation or {})[1], "no related place")
  local first = assert(related.location.range["start"])
  assert(related.location.uri:sub(-8) == "/main.tl" and first.line == 3 and first.character == 15,
    related.location.uri .. " " .. tostring(first.line) .. ":" .. tostring(first.character))
end
