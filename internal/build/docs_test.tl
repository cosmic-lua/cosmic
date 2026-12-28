local Bench = require("cosmic.bench")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local Test = require("cosmic.test")
local dataset = require("internal.build.dataset")
local docs = require("internal.build.docs")
local Doc = require("cosmic.doc")
local rebuild = require("internal.build.rebuild")
local sys = require("cosmic.sys")
local fixture = require("internal.build.docs_fixture")
local schema = require("internal.build.schema")
local symbols = require("internal.cosmic.symbols")
local support = require("internal.build.test_support_fixture")
local help_source = require("internal.build.help_source")

-- The verbs these fixtures name, as [`cmd/cosmic/dispatch.tl`] provides the tool's: no test of internal/build/ loads it.
help_source.provide_verbs(function(): help_source.Verbs
  local names <const> = { "archive", "codec", "docs", "json", "sandbox", "sql", "test", "time" }
  local commands: mut {Doc.Command} = {}
  for _, verb in ipairs(names) do
    commands[#commands + 1] = { name = verb, module = "cmd.cosmic.help." .. verb, symbol = "" }
  end
  return { order = names, commands = commands }
end)

--- Whether the tree is cosmic's own. No test here reads the binary's
--- own databases, or the tree's o/cosmic.db, whole: [`docs.databases`]
--- is handed databases of the test's own in the store's place.
Test.policy{ grants = { { path = "core", letters = "r" } } }

--- Lines as one source file's text.
local function source(...: string): string
  return table.concat({ ... }, "\n") .. "\n"
end

--- The shipped database the tree `files` builds to, rows and all, as
--- [`internal.build.docs_fixture`] makes it with the build's own code.
local function built(dir: string, files: {string: string}): Sqlite.Handle
  return fixture.database(dir, files)
end

--- One in-memory shipped database holding rows written by hand, for a
--- shape the build's projection of a tree never writes (each caller says
--- which). A row's eighth field is "private" for an unexported symbol,
--- its ninth its `source_symbol` when that differs from its symbol.
local function database(rows: {{string}}, uses: {{string}},
                        modules?: {string}, public?: {string}): Sqlite.Handle
  local db = assert(schema.hold(assert(Sqlite.memory())))
  local members: mut {string: boolean} = {}
  if modules ~= nil then
    for _, module in ipairs(modules) do
      members[module] = true
    end
  else
    for _, row in ipairs(rows) do
      members[support.nth(row, 1)] = true
    end
    for _, row in ipairs(uses) do
      members[support.nth(row, 3)] = true
    end
  end
  for module in pairs(members) do
    assert(db:run(
      "INSERT INTO modules (path, file, kind, source_hash, key, source, " ..
        "bytecode, tests) VALUES (?1, ?2, 'module', '', '', '', '', '')",
      { { text = module }, { text = module:gsub("%.", "/") .. ".tl" } }))
  end
  for _, row in ipairs(rows) do
    assert(db:run(
      "INSERT INTO docs (module, symbol, source_symbol, exported, kind, " ..
        "signature, text, file, line) " ..
        "VALUES (?1, ?2, ?9, ?8, ?3, ?4, ?5, ?6, ?7)",
      { { text = row[1] }, { text = row[2] }, { text = row[3] }, { text = row[4] },
        { text = row[5] }, { text = row[6] }, { integer = math.tointeger(tonumber(row[7])) },
        { integer = if row[8] == "private" then 0 else 1 end }, { text = row[9] or row[2] } }))
  end
  for _, row in ipairs(uses) do
    assert(db:run(
      "INSERT INTO uses (module, symbol, from_module, from_file, line) " ..
        "VALUES (?1, ?2, ?3, ?4, ?5)",
      { { text = row[1] }, { text = row[2] }, { text = row[3] }, { text = row[4] },
        { integer = math.tointeger(tonumber(row[5])) } }))
  end
  if public ~= nil then
    for _, module in ipairs(public) do
      assert(db:run("INSERT INTO public_modules (path) VALUES (?1)", { { text = module } }))
    end
  else
    -- As cosmic's own projection records it: the library, by name.
    assert(db:exec("INSERT OR IGNORE INTO public_modules SELECT path FROM (SELECT path FROM modules UNION SELECT module FROM docs " ..
        "UNION SELECT module FROM uses UNION SELECT from_module FROM uses) WHERE " .. symbols.library_modules("path")))
  end
  assert(db:exec("INSERT INTO docs_fts(docs_fts) VALUES ('rebuild')"))
  assert(db:exec("INSERT INTO examples_fts(examples_fts) VALUES ('rebuild')"))
  return db
end

local function view(databases: {Sqlite.Handle}): Doc.View
  return (assert(docs.view(databases)))
end

--- [`cosmic.fs`], documented, and two modules that each read a file
--- through it: [`internal/build/boot.tl`] on its line 3, [`internal/build/test.tl`] on its 4.
local function fs_tree(extra?: {string: string}): {string: string}
  local files: mut {string: string} = {
    ["cosmic/fs.tl"] = source(
      "--- Files and directories.",
      "",
      "local record Fs",
      "end",
      "",
      "--- The whole of a file.",
      "function Fs.read(path: string): string?, string",
      "  return nil, path",
      "end",
      "",
      "--- Writes the whole of a file.",
      "--- Creates no parent directory.",
      "function Fs.write(path: string, data: string): boolean, string",
      "  return false, path .. data",
      "end",
      "",
      "return Fs"),
    ["internal/build/boot.tl"] = source(
      "local Fs = require(\"cosmic.fs\")",
      "",
      "local text = Fs.read(\"boot\")",
      "return text"),
    ["internal/build/test.tl"] = source(
      "local Fs = require(\"cosmic.fs\")",
      "",
      "",
      "local text = Fs.read(\"test\")",
      "return text"),
  }
  for path, text in pairs(extra or {}) do
    files[path] = text
  end
  return files
end

--- A worked example for [`cosmic.fs`]: `Example.<name>`, its doc comment
--- `text`, its body `body`, declared on line 8 of its file.
local function fs_example(name: string, text: string, body: string): string
  return source(
    "local Fs = require(\"cosmic.fs\")",
    "local Hash = require(\"cosmic.hash\")",
    "",
    "local record Example",
    "end",
    "",
    "--- " .. text,
    "function Example." .. name .. "()",
    body,
    "end",
    "",
    "return Example")
end

--- A symbol as declared is found by name, with its use count.
local function test_looks_up_a_symbol_as_declared(dir: string)
  local db = built(dir, fs_tree())
  local found, trouble = Doc.lookup(view({ db }), "Fs.read")
  local exact = found ~= nil and found.exact
  assert(found ~= nil, trouble)
  assert(exact, "a declared name was not an exact match")
  assert(#found == 1 and support.nth(found, 1).source_symbol == "Fs.read", tostring(#found))
  assert(support.nth(found, 1).symbol == "read", support.nth(found, 1).symbol)
  assert(support.nth(found, 1).uses == 2, tostring(support.nth(found, 1).uses))
end

--- A function a module exports under another name than its local one (a
--- local cannot be called `goto`) is documented on the record's field,
--- which is the name a caller looks up.
local function test_a_function_exported_under_another_name_is_documented_on_its_field(dir: string)
  local db = built(dir, { ["lib/ast/found.tl"] = source(
    "local function matched(pattern: string): boolean",
    "  return pattern ~= \"\"",
    "end",
    "",
    "local record Found",
    "  --- Whether `pattern` is not empty.",
    "  match: function(pattern: string): boolean",
    "end",
    "",
    "local M: Found = { match = matched }",
    "",
    "return M") })
  local found, trouble = Doc.lookup(view({ db }), "lib.ast.found.match")
  assert(found ~= nil, trouble)
  local entry = found[1]
  assert(entry ~= nil, "no entry")
  local text = table.concat(assert(Doc.render(view({ db }), entry)), "\n")
  assert(text:find("Whether `pattern` is not empty.", 1, true), text)
end

--- [`Doc.taking`] finds the exported functions with a parameter of the name, first or later, optional or not, and no
--- unexported one, no field, and no parameter whose name only begins with it.
local function test_the_functions_that_take_a_parameter_of_a_name_are_found()
  local db = database({
    { "cosmic.fs", "Fs.basename", "function", "function Fs.basename(path: string): string", "", "cosmic/fs.tl", "1" },
    { "cosmic.fs", "Fs.write", "function", "function Fs.write(path: string, data: string): boolean", "", "cosmic/fs.tl", "2" },
    { "cosmic.fs", "Fs.chmod", "function", "function Fs.chmod(mode: integer, path?: string): boolean", "", "cosmic/fs.tl", "3" },
    { "cosmic.fs", "Fs.join", "function", "function Fs.join(paths: {string}): string", "", "cosmic/fs.tl", "4" },
    { "cosmic.fs", "Fs.hidden", "function", "function Fs.hidden(path: string): string", "", "cosmic/fs.tl", "5", "private" },
    { "cosmic.fs", "Fs.Dir.path", "field", "path: string", "", "cosmic/fs.tl", "6" },
    -- A callback's parameter is the callback's, not the function's.
    { "cosmic.fs", "Fs.reserved", "function", "function Fs.reserved(entries: {string}, skip: function(path: string): boolean)",
      "", "cosmic/fs.tl", "7" },
    { "cosmic.fs", "Fs.each", "function", "function Fs.each(f: (function(n: integer, path: string))?): integer", "",
      "cosmic/fs.tl", "8" },
  }, {})
  local found = assert(Doc.taking(view({ db }), "path"))
  local symbols_found: mut {string} = {}
  for _, t in ipairs(found) do
    symbols_found[#symbols_found + 1] = t.module .. " " .. t.symbol
  end
  local listed = table.concat(symbols_found, ", ")
  assert(listed == "cosmic.fs Fs.basename, cosmic.fs Fs.chmod, cosmic.fs Fs.write", listed)
end

--- A symbol's last name alone finds every symbol ending in it.
local function test_looks_up_a_symbol_by_its_last_name(dir: string)
  local db = built(dir, fs_tree())
  local found = assert(Doc.lookup(view({ db }), "read"))
  assert(#found == 1 and support.nth(found, 1).source_symbol == "Fs.read", tostring(#found))
end

--- A module's own name finds its module row; rendering it lists what
--- the module declares.
local function test_looks_up_a_module_and_lists_its_symbols(dir: string)
  local db = built(dir, fs_tree())
  local found = assert(Doc.lookup(view({ db }), "cosmic.fs"))
  assert(#found == 1 and support.nth(found, 1).kind == "module", tostring(#found))
  local lines = assert(Doc.render(view({ db }), support.nth(found, 1)))
  assert(lines[1] == "cosmic.fs (cosmic/fs.tl)", lines[1])
  assert(lines[2] == "  Files and directories.", lines[2])
  assert(lines[3] == "", lines[3])
  assert(lines[4] == "  record Fs", lines[4])
  assert(lines[5] == "  function Fs.read(path: string): string?, string -- The whole of a file.  " ..
      "(2 uses)", lines[5])
  assert(lines[6] == "  function Fs.write(path: string, data: string): boolean, string -- " ..
      "Writes the whole of a file.",
    lines[6])
end

--- A module's listing shows each call with the first sentence of its
--- doc, cut short past a glance, and the page ends by naming how to see
--- a member's own page: through a call with an example where one has
--- one, as that page shows it, though another is used more.
local function test_a_module_listing_says_what_each_call_does(dir: string)
  local long = string.rep("word ", 30)
  local db = built(dir, fs_tree({
    ["cosmic/fs_example.tl"] = fs_example("put", "Writes a file.",
      "  print(Fs.write(\"x\", \"y\"))"),
    ["cosmic/fs.tl"] = source(
      "--- Files and directories.",
      "",
      "local record Fs",
      "end",
      "",
      "--- " .. long .. "and more. A second sentence.",
      "function Fs.read(path: string): string?, string",
      "  return nil, path",
      "end",
      "",
      "--- Writes the whole of a file.",
      "--- Creates no parent directory.",
      "function Fs.write(path: string, data: string): boolean, string",
      "  return false, path .. data",
      "end",
      "",
      "return Fs"),
  }))
  local found = assert(Doc.lookup(view({ db }), "cosmic.fs"))
  local lines = assert(Doc.render(view({ db }), support.nth(found, 1)))
  local read = assert(support.nth(lines, 5):match("^  function Fs%.read%(path: string%): string%?, string %-%- (.*)$"),
    lines[5])
  assert(read:find("^word word") ~= nil and read:find("…", 1, true) ~= nil and not read:find("second", 1, true),
    read)
  assert(support.nth(lines, 6):find(" -- Writes the whole of a file.  (", 1, true) ~= nil and
      not support.nth(lines, 6):find("Creates", 1, true), lines[6])
  assert(lines[4] == "  record Fs  (1 example)", lines[4])
  assert(lines[#lines] ==
      "  a symbol's own page has its whole doc and its examples: cosmic docs Fs.write", lines[#lines])
end

--- A module that lists no call names none to see: its first
--- declaration, its own record here, stands as the module itself.
local function test_a_module_page_with_no_call_points_at_nothing(dir: string)
  local db = built(dir, { ["cosmic/consts.tl"] = source(
    "--- Constants.",
    "",
    "local record consts",
    "  --- The most.",
    "  limit: integer",
    "end",
    "",
    "return consts") })
  local found = assert(Doc.lookup(view({ db }), "cosmic.consts"))
  local text = table.concat(assert(Doc.render(view({ db }), support.nth(found, 1))), "\n")
  assert(not text:find("own page", 1, true), text)
end

--- A module's listing shows each function's signature, so a reader need
--- not infer its arguments from examples; a record stays kind and name,
--- and the listing comes before the rest of the module's prose.
local function test_a_module_listing_shows_signatures(dir: string)
  local db = built(dir, fs_tree({ ["cosmic/fs.tl"] = source(
    "--- Files and directories.",
    "---",
    "--- Long prose after the first paragraph.",
    "",
    "local record Fs",
    "  record Opts",
    "    mode: integer",
    "  end",
    "end",
    "",
    "function Fs.read(path: string, opts?: Fs.Opts): string?, string",
    "  return nil, path",
    "end",
    "",
    "return Fs") }))
  local found = assert(Doc.lookup(view({ db }), "cosmic.fs"))
  local lines = assert(Doc.render(view({ db }), support.nth(found, 1)))
  local text = table.concat(lines, "\n")
  assert(text:find("  function Fs.read(path: string, opts?: Fs.Opts): string?, string",
    1, true), text)
  assert(not text:find("function Fs.read (", 1, true), text)
  assert(text:find("  record Fs\n", 1, true), text)
  assert(not text:find("record Fs {", 1, true), text)
  assert(text:find("  record Fs.Opts\n    mode: integer\n", 1, true), text)
  local listing = text:find("  function Fs.read(", 1, true)
  local prose = text:find("Long prose after", 1, true)
  assert(listing ~= nil and prose ~= nil and listing < prose, text)
end

--- A module whose own record declares its calls as function-typed
--- fields (as [`cosmic.sys`] does) lists each with its signature, as a
--- function, ahead of the prose.
local function test_a_module_listing_shows_function_typed_fields(dir: string)
  local db = built(dir, { ["cosmic/calls.tl"] = source(
    "--- A table of calls.",
    "---",
    "--- Long prose after the first paragraph.",
    "",
    "local record calls",
    "  --- What a path is.",
    "  record Stat",
    "    size: integer",
    "    visit: function(path: string): boolean",
    "  end",
    "",
    "  --- Whether a path exists.",
    "  exists: function(path: string): boolean, string, integer",
    "  --- No parameters, no results.",
    "  tick: function()",
    "end",
    "",
    "return calls") })
  local found = assert(Doc.lookup(view({ db }), "cosmic.calls"))
  local lines = assert(Doc.render(view({ db }), support.nth(found, 1)))
  local text = table.concat(lines, "\n")
  assert(text:find("\n  function calls.exists(path: string): boolean, string, integer",
    1, true), text)
  assert(text:find("\n  function calls.tick()", 1, true), text)
  local listing = text:find("  function calls.exists(", 1, true)
  local prose = text:find("Long prose after", 1, true)
  assert(listing ~= nil and prose ~= nil and listing < prose, text)
  -- A function-typed field of a nested record is that record's, not
  -- the module's call: listed under it, as a field.
  assert(not text:find("function calls.visit", 1, true), text)
  assert(text:find("\n  record calls.Stat\n    size: integer\n    visit: function", 1, true),
    text)
end

--- A function-typed field written over several lines is listed with its
--- whole signature.
local function test_a_module_listing_shows_a_multi_line_field_signature(dir: string)
  local db = built(dir, { ["cosmic/calls.tl"] = source(
    "--- A table of calls.",
    "",
    "local record calls",
    "  gen: function(input: string, env: string,",
    "                options: any): string",
    "  exists: function(path: string): boolean",
    "end",
    "",
    "return calls") })
  local found = assert(Doc.lookup(view({ db }), "cosmic.calls"))
  local lines = assert(Doc.render(view({ db }), support.nth(found, 1)))
  local text = table.concat(lines, "\n")
  assert(text:find("  function calls.exists(path: string): boolean", 1, true), text)
  assert(text:find("\n  function calls.gen(input: string, env: string, options: any): string",
    1, true), text)
  assert(not text:find("field calls.gen", 1, true), text)
end

--- A record's plain data field is not a function: only a field whose
--- type is a function is listed as one. The data fields go under their
--- record instead, one line each with its first sentence.
local function test_a_module_listing_lists_data_fields_under_their_record(dir: string)
  local db = built(dir, { ["cosmic/calls.tl"] = source(
    "--- A table of calls.",
    "",
    "local record calls",
    "  --- The most it takes. More words.",
    "  limit: integer",
    "  name: string",
    "  callbacks: {function(): boolean}",
    "  exists: function(path: string): boolean",
    "end",
    "",
    "return calls") })
  local found = assert(Doc.lookup(view({ db }), "cosmic.calls"))
  local lines = assert(Doc.render(view({ db }), support.nth(found, 1)))
  local text = table.concat(lines, "\n")
  assert(text:find("  function calls.exists(path: string): boolean", 1, true), text)
  assert(not text:find("function calls.limit", 1, true) and
      not text:find("function calls.name", 1, true), text)
  assert(text:find("\n  record calls\n    limit: integer -- The most it takes.\n" ..
      "    name: string\n    callbacks: {function(): boolean}\n", 1, true), text)
  assert(not text:find("More words", 1, true), text)
end

--- A type's page lists its own fields: not those of a type whose name begins with its name, nor those of a type
--- declared inside it.
local function test_a_types_page_lists_its_own_fields_alone(dir: string)
  local db = built(dir, { ["cosmic/calls.tl"] = source(
    "--- A table of calls.",
    "",
    "local record calls",
    "  record Op",
    "    --- The name of it. More words.",
    "    name: string",
    "    record Part",
    "      depth: integer",
    "    end",
    "  end",
    "  record Open",
    "    path: string",
    "  end",
    "end",
    "",
    "return calls") })
  local found = assert(Doc.lookup(view({ db }), "calls.Op"))
  local text = table.concat(assert(Doc.render(view({ db }), support.nth(found, 1))), "\n")
  assert(text:find("\n  fields:\n    name: string -- The name of it.", 1, true), text)
  assert(not text:find("depth: integer", 1, true) and not text:find("path: string", 1, true), text)
end

--- The page of one type of a module that declares many, as `cosmic docs Module.Type` renders it.
local function bench_the_page_of_one_type_of_forty(b: Bench.B)
  local rows: mut {{string}} = { { "cosmic.calls", "", "module", "", "Calls.", "cosmic/calls.tl", "1" } }
  for at = 1, 40 do
    local name = "calls.T" .. tostring(at)
    rows[#rows + 1] = { "cosmic.calls", name, "record", "record " .. name, "A type.", "cosmic/calls.tl", tostring(at * 20) }
    for field = 1, 10 do
      local member = "f" .. tostring(field)
      rows[#rows + 1] = { "cosmic.calls", name .. "." .. member, "field", member .. ": string", "What it holds.",
        "cosmic/calls.tl", tostring(at * 20 + field) }
    end
  end
  local seen = view({ database(rows, {}) })
  local entry = support.nth(assert(Doc.lookup(seen, "calls.T20")), 1)
  b.reset()
  for _ = 1, b.n do
    assert(#assert(Doc.render(seen, entry)) > 10)
  end
end

--- A module's listing puts its functions before its types, so an output cut to its start keeps the calls.
local function test_a_module_listing_lists_its_functions_first(dir: string)
  local db = built(dir, { ["cosmic/firsts.tl"] = source(
    "--- Calls after records.",
    "",
    "local record firsts",
    "  --- What it takes.",
    "  record Options",
    "    size: integer",
    "  end",
    "end",
    "",
    "--- Makes one.",
    "function firsts.make(opts: firsts.Options): integer return opts.size end",
    "",
    "return firsts") })
  local found = assert(Doc.lookup(view({ db }), "cosmic.firsts"))
  local text = table.concat(assert(Doc.render(view({ db }), support.nth(found, 1))), "\n")
  local call = text:find("function firsts.make", 1, true)
  local record = text:find("record firsts.Options", 1, true)
  assert(call ~= nil and record ~= nil and call < record, text)
end

--- An optional field (`name?: T`) is listed under its record as written,
--- the `?` kept, with its first sentence.
local function test_a_module_listing_shows_an_optional_field(dir: string)
  local db = built(dir, { ["cosmic/calls.tl"] = source(
    "--- A table of calls.",
    "",
    "local record calls",
    "  --- The most it takes. More words.",
    "  limit?: integer",
    "  name: string",
    "  [\"a b\"]?: {string}",
    "end",
    "",
    "return calls") })
  local found = assert(Doc.lookup(view({ db }), "cosmic.calls"))
  local lines = assert(Doc.render(view({ db }), support.nth(found, 1)))
  local text = table.concat(lines, "\n")
  assert(text:find("\n  record calls\n    limit?: integer -- The most it takes.\n" ..
      "    name: string\n    [\"a b\"]?: {string}", 1, true), text)
end

--- A callable module's own `metamethod` is listed with its signature,
--- and documented; a nested record's (`__close`) stays that record's.
local function test_a_module_listing_shows_its_metamethods(dir: string)
  local db = built(dir, { ["cosmic/callable.tl"] = source(
    "--- A callable module.",
    "",
    "local record callable",
    "  --- Calls the module.",
    "  __call: function(callable, string): boolean",
    "  record Handle",
    "    __close: function(Handle)",
    "  end",
    "end",
    "",
    "return callable") })
  local found = assert(Doc.lookup(view({ db }), "cosmic.callable"))
  local lines = assert(Doc.render(view({ db }), support.nth(found, 1)))
  local text = table.concat(lines, "\n")
  assert(text:find("\n  __call: function(callable, string): boolean",
    1, true), text)
  assert(not text:find("__close", 1, true), text)
  local call = assert(Doc.lookup(view({ db }), "callable.__call"))
  assert(#call == 1 and support.nth(call, 1).kind == "metamethod", tostring(#call))
  local rendered = assert(Doc.render(view({ db }), support.nth(call, 1)))
  assert(table.concat(rendered, "\n"):find("Calls the module.", 1, true))
end

--- A bare lowercase name that ends a public module's name is that
--- module, not an internal record or symbol of the same name; a name
--- that is no module's still finds its symbols.
local function test_a_short_module_name_finds_the_public_module(dir: string)
  local db = built(dir, fs_tree({
    ["internal/cosmic/fs.d.tl"] = source(
      "--- @kind binding",
      "local record fs",
      "end",
      "",
      "return fs"),
  }))
  local plain = assert(Doc.lookup(view({ db }), "fs"))
  assert(plain.exact and #plain == 1, tostring(#plain))
  assert(support.nth(plain, 1).kind == "module" and support.nth(plain, 1).module == "cosmic.fs", support.nth(plain, 1).module)
  local full = assert(Doc.lookup(view({ db }), "cosmic.fs"))
  assert(#full == 1 and support.nth(full, 1).module == "cosmic.fs", tostring(#full))
  local read = assert(Doc.lookup(view({ db }), "read"))
  assert(#read == 1 and support.nth(read, 1).source_symbol == "Fs.read", tostring(#read))
end

--- A function a record declares as a field and its file defines is one
--- declaration, though docs holds a row of the field and one of the
--- definition: a lookup finds it once, the field's row. Each overload of
--- a field is a row of its own still.
local function test_a_field_function_its_file_defines_is_found_once(dir: string)
  local db = built(dir, {
    ["lib/rundb.tl"] = source(
      "--- Runs.",
      "local record RunDb",
      "  --- The years.",
      "  years: function(): integer",
      "end",
      "",
      "function RunDb.years(): integer",
      "  return 1",
      "end",
      "",
      "return RunDb"),
    ["lib/loads.d.tl"] = source(
      "--- Loads.",
      "--- @kind binding",
      "local record Loads",
      "  --- Loads text.",
      "  load: function(string): integer",
      "  --- Loads text with a name.",
      "  load: function(string, string): integer",
      "end",
      "",
      "return Loads"),
  })
  for _, query in ipairs({ "years", "RunDb.years" }) do
    local found = assert(Doc.lookup(view({ db }), query))
    local said: mut {string} = {}
    for _, entry in ipairs(found) do
      said[#said + 1] = entry.module .. " " .. entry.symbol
    end
    assert(#found == 1 and support.nth(found, 1).exported, query .. ": " .. table.concat(said, ", "))
  end
  local loads = assert(Doc.lookup(view({ db }), "Loads.load"))
  assert(#loads == 2, tostring(#loads))
end

--- A module's member written in full is found exactly, a field of
--- the record its value is typed as among them, and so is a member of a
--- type an alias stands for, spelled from its module. `cosmic docs`
--- finds the member spelled from the module's last name too.
local function test_a_modules_member_in_full_is_exact(dir: string)
  local db = built(dir, {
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
      "--- What a thing answers.",
      "local record Result",
      "  --- Whether it did.",
      "  ok: boolean",
      "end",
      "",
      "local record Module",
      "  --- The order.",
      "  order: {string}",
      "  --- A box.",
      "  type Box = raw.Box",
      "  --- Runs one.",
      "  run: function(): Result",
      "end",
      "",
      "local module: Module = { order = {}, run = function(): Result return { ok = true } end }",
      "",
      "return module"),
  })
  local function exact(query: string): {string}
    local out: mut {string} = {}
    for _, entry in ipairs((assert(Doc.exact(view({ db }), query)))) do
      out[#out + 1] = entry.module .. " " .. entry.symbol
    end
    return out
  end
  local order = table.concat(exact("cosmic.thing.order"), ", ")
  assert(order == "cosmic.thing Module.order", order)
  local grow = table.concat(exact("cosmic.thing.Box.grow"), ", ")
  assert(grow == "cosmic.thing Module.Box.grow", grow)
  -- `cosmic docs` reads a module's last name as a caller's alias does.
  for _, query in ipairs({ "cosmic.thing.order", "Thing.order", "thing.order" }) do
    local found = assert(Doc.lookup(view({ db }), query))
    assert(found.exact and #found == 1 and support.nth(found, 1).source_symbol == "Module.order",
      query .. ": " .. tostring(#found))
  end
  -- `Result` is exported, as `run` hands it out, but the value is not one.
  local ok = table.concat(exact("cosmic.thing.ok"), ", ")
  assert(ok == "", ok)
  for _, query in ipairs({ "cosmic.thing.ok", "Thing.ok" }) do
    local found = assert(Doc.lookup(view({ db }), query))
    assert(not found.exact, query)
  end
  assert(db:close())
end

--- `cosmic uses` finds a member of the record a module's value is typed
--- as by the module's name, and lists its uses and the links to it --
--- that module's alone, not another's `Module.order` -- and the page
--- names that command.
local function test_uses_of_a_typed_values_member_are_that_modules(dir: string)
  local function verbs(name: string): string
    return source(
      "--- " .. name .. ".",
      "local record Module",
      "  --- The order.",
      "  order: {string}",
      "end",
      "",
      "local module: Module = { order = {} }",
      "",
      "return module")
  end
  local db = built(dir, {
    ["cosmic/thing.tl"] = verbs("Things"),
    ["cosmic/other.tl"] = verbs("Others"),
    ["internal/build/boot.tl"] = source(
      "local Thing = require(\"cosmic.thing\")",
      "local Other = require(\"cosmic.other\")",
      "",
      "-- Counts [`Thing.order`] and [`Other.order`].",
      "local n = #Thing.order + #Other.order",
      "return n"),
  })
  for _, query in ipairs({ "cosmic.thing.order", "Thing.order" }) do
    local listed: mut {string} = {}
    for _, use in ipairs((assert(Doc.uses(view({ db }), query)))) do
      listed[#listed + 1] = use.module .. " " .. use.from_file .. ":" .. tostring(use.line) ..
        (if use.link then " link" else "" end)
    end
    local got = table.concat(listed, ", ")
    assert(got == "cosmic.thing internal/build/boot.tl:4 link, cosmic.thing internal/build/boot.tl:5" or
        got == "cosmic.thing internal/build/boot.tl:5, cosmic.thing internal/build/boot.tl:4 link", query .. ": " .. got)
  end
  local page = table.concat(assert(Doc.render(view({ db }),
    support.nth(assert(Doc.lookup(view({ db }), "Thing.order")), 1))), "\n")
  assert(page:find("used in 1 place and linked from 1; cosmic uses cosmic.thing.order", 1, true),
    page)
  assert(db:close())
end

--- `cosmic uses` lists a use through a typed value, whatever the value is called: a method called on it, and a field
--- read from it in the module that declares its type and in another.
local function test_uses_through_a_typed_value_are_listed(dir: string)
  local db = fixture.compiled(dir, {
    ["box.tl"] = source(
      "--- Boxes.",
      "local record Box",
      "  --- One box.",
      "  record Item",
      "    --- Its width.",
      "    width: integer",
      "    --- Widens it.",
      "    widen: function(self: Item, by: integer): integer",
      "  end",
      "  --- Makes one.",
      "  make: function(): Item",
      "end",
      "",
      "function Box.make(): Box.Item",
      "  return { width = 1, widen = function(self: Box.Item, by: integer): integer return self.width + by end }",
      "end",
      "",
      "return Box"),
    ["user.tl"] = source(
      "local Box = require(\"box\")",
      "local made = Box.make()",
      "local user = { total = made:widen(2) + made.width }",
      "print(user.total)"),
  })
  local function used(query: string): string
    local out: mut {string} = {}
    for _, use in ipairs((assert(Doc.uses(view({ db }), query)))) do
      out[#out + 1] = use.from_file .. ":" .. tostring(use.line)
    end
    return table.concat(out, " ")
  end
  assert(used("box.Item.widen") == "user.tl:3", used("box.Item.widen"))
  assert(used("box.Item.width") == "box.tl:15 user.tl:3", used("box.Item.width"))
  assert(db:close())
end

--- A bare name that is a module and a verb finds the module, and the
--- verb is a see-also line after it: `docs test` shows [`cosmic.test`], then
--- points to [`cmd/cosmic/help/test.tl`].
local function test_a_short_module_name_leads_and_its_verb_is_a_see_also(dir: string)
  local db = built(dir, {
    ["cosmic/test.tl"] = source(
      "--- Test support.",
      "",
      "local record Test",
      "end",
      "",
      "return Test"),
    ["cmd/cosmic/help/test.tl"] = source(
      "--- Runs tests.",
      "--- @public",
      "",
      "local command = { about = \"tests\" }",
      "",
      "return command"),
  })
  local found = assert(Doc.lookup(view({ db }), "test"))
  assert(found.exact and #found == 1, tostring(#found))
  local first, verb = assert(found[1]), assert(found.verb)
  assert(first.module == "cosmic.test" and first.kind == "module", first.module)
  assert(verb.module == "cmd.cosmic.help.test" and verb.symbol == "", verb.module)
  local answer = assert(Doc.answer(view({ db }), { "test" }))
  local text = table.concat(answer.lines, "\n")
  local module_at = assert(text:find("cosmic.test (", 1, true))
  local also_at = assert(text:find("See also: the command `cosmic test`", 1, true), text)
  assert(module_at < also_at and not text:find("Runs tests.", 1, true), text)
  assert(text:find("`cosmic docs cmd.cosmic.help.test`", 1, true) and text:find("`cosmic help test`", 1, true), text)
  assert(answer.said == "1 named", answer.said)
end

--- A module of a tool or a project that shares a verb's name is no library
--- module: the verb comes first, as `docs sql` says, and no see-also line
--- is added.
local function test_a_non_library_module_of_a_verbs_name_keeps_the_verb_first(dir: string)
  local db = built(dir, {
    ["internal/build/sql.tl"] = source("--- The tool.", "", "local record Sql", "end", "", "return Sql"),
    ["cmd/cosmic/help/sql.tl"] = source("--- Runs SQL.", "--- @public", "", "local command = { about = \"x\" }", "", "return command"),
  })
  local found = assert(Doc.lookup(view({ db }), "sql"))
  local verb, tool = assert(found[1]), assert(found[2])
  assert(#found == 2 and verb.module == "cmd.cosmic.help.sql" and tool.module == "internal.build.sql", tostring(#found))
  assert(found.verb == nil)
  local text = table.concat(assert(Doc.answer(view({ db }), { "sql" })).lines, "\n")
  assert(not text:find("See also", 1, true), text)
  assert(db:close())
end

--- Every name a verb and a module share, `docs <name>` shows the module
--- first.
local function test_every_shared_verb_and_module_name_leads_with_the_module(dir: string)
  for _, name in ipairs({ "archive", "codec", "json", "sandbox", "test", "time" }) do
    local db = built(dir, {
      ["cosmic/" .. name .. ".tl"] = source("--- The module.", "", "local record M", "end", "", "return M"),
      ["cmd/cosmic/help/" .. name .. ".tl"] = source("--- The verb.", "--- @public", "", "local command = { about = \"x\" }", "",
        "return command"),
    })
    local found = assert(Doc.lookup(view({ db }), name))
    assert(assert(found[1]).module == "cosmic." .. name and found.verb ~= nil, name)
    assert(db:close())
  end
end

--- Asked nothing, docs lists every module with the first sentence of
--- its documentation (its record's when that is where it is said), an
--- undocumented one too, and no test or example;
--- a public source lists only the standard library.
local function test_the_index_lists_every_module_by_its_first_sentence(dir: string)
  local db = built(dir, fs_tree({
    ["cosmic/hash.tl"] = source(
      "--- Digests. Each answers bytes,",
      "--- never text.",
      "",
      "local record Hash",
      "end",
      "",
      "return Hash"),
    ["internal/build/tree.tl"] = source(
      "--- The tree, read by",
      "--- position.",
      "",
      "local record tree",
      "end",
      "",
      "return tree"),
    ["cosmic/fs_test.tl"] = source(
      "--- Proves Fs.",
      "",
      "local function test_read()",
      "end"),
    ["cosmic/fs_example.tl"] = fs_example("read", "Reads a file.", "  local _ = Fs.read"),
    ["lib/bare.tl"] = source("return {}"),
    ["lib/tworec.tl"] = source(
      "local x = 1",
      "",
      "--- Not the module's: a record further down.",
      "local record A",
      "  y: integer",
      "end",
      "",
      "return { x = x, a = A }"),
    ["lib/sentence.tl"] = source(
      "--- ",
      "--- Reads, e.g. a file, with `a. b` inside. Then more.",
      "",
      "return {}"),
    ["lib/ontype.tl"] = source(
      "--- Said on a type. More.",
      "local type Fs = require(\"cosmic.fs\")",
      "",
      "return {}"),
    ["lib/onrecord.tl"] = source(
      "--- Said on the record. More.",
      "local record onrecord",
      "  --- A field.",
      "  x: integer",
      "end",
      "",
      "return onrecord"),
  }))
  local index = assert(Doc.index(view({ db })))
  local lines: mut {string} = {}
  for _, summary in ipairs(index) do
    lines[#lines + 1] = summary.module .. "|" .. summary.text
  end
  local all = table.concat(lines, "\n")
  assert(all == "cosmic.fs|Files and directories.\n" ..
      "cosmic.hash|Digests.\ninternal.build.boot|\ninternal.build.test|\ninternal.build.tree|The tree, read by position.\n" ..
      "lib.bare|\nlib.onrecord|Said on the record.\n" ..
      "lib.ontype|Said on a type.\n" ..
      "lib.sentence|Reads, e.g. a file, with `a. b` inside.\nlib.tworec|", all)
  local public = assert(Doc.index((assert(docs.view({ db }, { true })))))
  assert(#public == 2 and public[1].module == "cosmic.fs" and
      public[2].module == "cosmic.hash", tostring(#public))
end

--- The index marks a module of the tree no file outside its directory may require, by the rule a build refuses such a
--- require by ([`lang.positions`]): the member of a package beside its `init.tl`, a package nested in a closed one,
--- and one an `internal` directory scopes. A package's entry, a flat module, a member of a top-level namespace, one that
--- says `--- @public` and a guide (which nothing requires) are not marked. The standard library is held to the same
--- rule: cosmic's own tree marks a module of it that a closed directory keeps, and a public source (the library a
--- project builds with) does not list one.
local function test_the_index_marks_a_module_private_to_its_package(dir: string)
  local db = built(dir, {
    ["rules/returns/init.tl"] = source("--- Returns.", "local record R", "end", "return R"),
    ["rules/returns/paths.tl"] = source("--- Paths.", "local record P", "end", "return P"),
    ["rules/returns/open.tl"] = source("--- Open.", "--- @public", "local record O", "end", "return O"),
    ["rules/returns/tree.tl"] = source("--- Tree.", "--- @tree", "local record T", "end", "return T"),
    ["rules/returns/bare.tl"] = source("local x = 1", "return x"),
    ["rules/returns/deep/init.tl"] = source("--- Deep.", "local record D", "end", "return D"),
    ["rules/returns/deep/leaf.tl"] = source("--- Leaf.", "local record E", "end", "return E"),
    ["returns_paths.tl"] = source("--- Flat.", "local record F", "end", "return F"),
    ["lib/part.tl"] = source("--- A part.", "local record L", "end", "return L"),
    ["app/internal/store.tl"] = source("--- A store.", "local record S", "end", "return S"),
    ["app/internal/deep/init.tl"] = source("--- Deep inside.", "local record D", "end", "return D"),
    ["app/internal/deep/tree.tl"] = source("--- A tree inside.", "--- @tree", "local record T", "end", "return T"),
    ["doc/guides/notes.md"] = "# notes\n\nA guide.\n",
    ["cosmic/web/init.tl"] = source("--- The web.", "local record W", "end", "return W"),
    ["cosmic/web/secret.tl"] = source("--- Secrets.", "local record S", "end", "return S"),
  })
  local library = built(dir, {
    ["cosmic/http/init.tl"] = source("--- HTTP.", "local record H", "end", "return H"),
    ["cosmic/http/wire.tl"] = source("--- The wire.", "local record W", "end", "return W"),
    ["cosmic/http/server.tl"] = source("--- A server.", "--- @public", "local record S", "end", "return S"),
    ["cosmic/http/shared.tl"] = source("--- Shared.", "--- @tree", "local record S", "end", "return S"),
  })
  local both = assert(docs.view({ db, library }, { false, true }))
  local lines = assert(Doc.answer(both, {})).lines
  local shown: mut {string} = {}
  for _, line in ipairs(lines) do
    local module = line:match("^(%S+)")
    if module ~= nil and module ~= "`cosmic" then shown[#shown + 1] = (line:gsub("  +", "  ")) end
  end
  local all = table.concat(shown, "\n")
  assert(all == table.concat({
    "app.internal.deep  (internal to app/) Deep inside.",
    "app.internal.deep.tree  (internal to app/) A tree inside.",
    "app.internal.store  (internal to app/) A store.",
    "cosmic.web  The web.",
    "cosmic.web.secret  (private to cosmic/web/) Secrets.",
    "doc.guides.notes  A guide.",
    "lib.part  A part.",
    "returns_paths  Flat.",
    "rules.returns  Returns.",
    "rules.returns.bare  (private to rules/returns/)",
    "rules.returns.deep  (private to rules/returns/) Deep.",
    "rules.returns.deep.leaf  (private to rules/returns/deep/) Leaf.",
    "rules.returns.open  Open.",
    "rules.returns.paths  (private to rules/returns/) Paths.",
    "rules.returns.tree  (for this tree alone) Tree.",
    "cosmic.http  HTTP.",
    "cosmic.http.server  A server.",
  }, "\n"), all)
  local records = assert(docs.record_lines(both, {})).lines
  local marked = 0
  for _, line in ipairs(records) do
    local object = assert(Json.decode_object(line))
    if object["module"] == "rules.returns.paths" then
      assert(object["closed"] == "private to rules/returns/", line)
      marked = marked + 1
    elseif object["module"] == "cosmic.web.secret" then
      assert(object["closed"] == "private to cosmic/web/", line)
      marked = marked + 1
    elseif object["module"] == "rules.returns" or object["module"] == "cosmic.http.server" then
      assert(object["closed"] == nil, line)
      marked = marked + 1
    end
    -- The library keeps its own closed directories as a project does: the binary covers no module of one
    -- that does not say `--- @public`.
    assert(object["module"] ~= "cosmic.http.wire" and object["module"] ~= "cosmic.http.shared", line)
  end
  assert(marked == 4, tostring(marked))
  for _, summary in ipairs((assert(Doc.index(both)))) do
    assert(summary.closed == "", "the index itself judges no mark: " .. summary.module)
  end
end

--- The list shows no more than 100 bytes of a module's first sentence, so that the whole list stays short.
local function test_the_list_cuts_a_long_first_sentence()
  local long = "A sentence" .. (" that goes on"):rep(20) .. "."
  local db = database({ { "flat", "", "module", "", long, "flat.tl", "1" } }, {})
  local line = assert(assert(Doc.answer(view({ db }), {})).lines[1])
  assert(line:find("A sentence that goes on", 1, true) ~= nil and line:find("…", 1, true) ~= nil, line)
  assert(#line <= #"flat" + 2 + 100 + #"…", line)
end

--- A mark the index cannot judge is left off: a member of a package whose row holds no source may say `--- @public`
--- for all the index knows, so it is not called private.
local function test_the_index_leaves_off_a_mark_it_cannot_judge()
  local db = database({
    { "pkg.init", "", "module", "", "A package.", "pkg/init.tl", "1" },
    { "pkg.part", "", "module", "", "A part.", "pkg/part.tl", "1" },
  }, {})
  local lines = assert(Doc.answer(view({ db }), {})).lines
  local all = table.concat(lines, "\n")
  assert(all:find("pkg.part", 1, true) ~= nil and all:find("(private", 1, true) == nil, all)
end

--- A module's listing leaves out the functions its returned value never
--- reaches, and the `local` types no signature of it names, but keeps the
--- types its signatures use; a private function is still found by its
--- own name.
local function test_a_module_listing_leaves_out_private_functions(dir: string)
  local db = built(dir, { ["cosmic/fs.tl"] = source(
    "--- Files and directories.",
    "",
    "local record Stat",
    "end",
    "",
    "local record Cursor",
    "end",
    "",
    "local record Fs",
    "end",
    "",
    "local function write_all(fd: integer)",
    "end",
    "",
    "function Fs.stat(path: string): Stat",
    "  return path",
    "end",
    "",
    "return Fs") })
  local found = assert(Doc.lookup(view({ db }), "cosmic.fs"))
  local lines = assert(Doc.render(view({ db }), support.nth(found, 1)))
  assert(lines[4] == "  record Stat", lines[4])
  assert(lines[5] == "  record Fs", lines[5])
  assert(lines[6] == "  function Fs.stat(path: string): Stat", lines[6])
  assert(lines[7] == "  a symbol's own page has its whole doc and its examples: cosmic docs Fs.stat",
    lines[7])
  assert(lines[8] == nil, lines[8])
  local helper = assert(Doc.lookup(view({ db }), "write_all"))
  assert(#helper == 1 and support.nth(helper, 1).symbol == "write_all", tostring(#helper))
end

--- A module and a symbol that both match: the module first, then the
--- symbol, and an internal record only sharing the module's name left out.
local function test_a_short_module_name_keeps_its_symbols(dir: string)
  local db = built(dir, {
    ["cosmic/string.tl"] = source(
      "--- Strings.",
      "",
      "local record String",
      "end",
      "",
      "return String"),
    ["cosmic/shape.tl"] = source(
      "--- Shapes.",
      "",
      "local record Shape",
      "  --- A string shape.",
      "  string: string",
      "end",
      "",
      "local module: Shape = { string = \"s\" }",
      "",
      "return module"),
    ["internal/cosmic/string.d.tl"] = source(
      "--- @kind binding",
      "local record string",
      "end",
      "",
      "return string"),
  })
  local found = assert(Doc.lookup(view({ db }), "string"))
  assert(found.exact and #found == 2 and found.named == 2, tostring(#found))
  assert(support.nth(found, 1).module == "cosmic.string" and support.nth(found, 1).kind == "module", support.nth(found, 1).module)
  assert(support.nth(found, 2).source_symbol == "Shape.string", support.nth(found, 2).source_symbol)
end

--- Test, example and internal modules are no short name's module.
local function test_a_short_module_name_skips_test_example_and_internal(dir: string)
  local db = built(dir, {
    ["cosmic/fs.tl"] = source("--- Files.", "", "local record Fs", "end", "", "return Fs"),
    ["internal/cosmic/only.tl"] = source("--- Inside.", "", "local record Only", "end",
      "", "return Only"),
    ["cosmic/fs_test.tl"] = source("--- Tests.", "", "local record T", "end", "", "return T"),
    ["cosmic/thing_example.tl"] = source("--- Shows.", "", "local record E", "end", "",
      "return E"),
  })
  for _, name in ipairs({ "only", "fs_test", "thing_example", "example", "test" }) do
    local found = assert(Doc.lookup(view({ db }), name))
    for _, entry in ipairs(found) do
      assert(entry.kind ~= "module" or found.exact == false,
        name .. " answered module " .. entry.module)
    end
  end
  local fs = assert(Doc.lookup(view({ db }), "fs"))
  assert(#fs >= 1 and support.nth(fs, 1).module == "cosmic.fs", support.nth(fs, 1).module)
end

--- A project's own module is found by a short name too, ahead of the
--- standard library's, and its own symbols follow.
local function test_a_short_module_name_finds_a_projects_module(dir: string)
  local db = built(dir, {
    ["myproj/util.tl"] = source("--- Helpers.", "", "local record Util", "end", "",
      "return Util"),
    ["cosmic/util.tl"] = source("--- Library helpers.", "", "local record Lib", "end",
      "", "return Lib"),
  })
  local found = assert(Doc.lookup(view({ db }), "util"))
  assert(#found == 2 and support.nth(found, 1).module == "myproj.util" and
      support.nth(found, 2).module == "cosmic.util", tostring(#found))
end

--- A query that is not lowercase-and-bare takes the symbol route: exact
--- symbols only, and a qualified name is found by its symbol.
local function test_a_capitalized_name_takes_the_symbol_route(dir: string)
  local db = built(dir, fs_tree())
  local found = assert(Doc.lookup(view({ db }), "Fs"))
  assert(#found == 1 and support.nth(found, 1).kind == "record", tostring(#found))
  local qualified = assert(Doc.lookup(view({ db }), "Fs.read"))
  assert(#qualified == 1 and support.nth(qualified, 1).source_symbol == "Fs.read")
end

--- The listing is placed after the first paragraph, and after the block
--- a colon-ended paragraph introduces; a text with no blank line gets it last.
local function test_the_listing_keeps_a_colon_and_its_example_together(dir: string)
  local function listing_at(text: {string}): {string}
    local sub = dir .. "/" .. tostring(#text)
    assert(Fs.mkdirs(sub))
    local db = built(sub, { ["cosmic/fs.tl"] = table.concat(text, "\n") .. "\n" .. source(
      "",
      "local record Fs",
      "end",
      "",
      "function Fs.read(path: string): string",
      "  return path",
      "end",
      "",
      "return Fs") })
    local found = assert(Doc.lookup(view({ db }), "cosmic.fs"))
    return (assert(Doc.render(view({ db }), support.nth(found, 1))))
  end
  local function at(lines: {string}, needle: string): integer
    for i, line in ipairs(lines) do
      if line:find(needle, 1, true) then return i end
    end
    return 0
  end
  local colon = listing_at({ "--- Files, for example:", "---", "--- `Fs.read(p)`", "---",
    "--- More prose." })
  assert(at(colon, "Fs.read(p)") < at(colon, "function Fs.read("), table.concat(colon, "\n"))
  assert(at(colon, "function Fs.read(") < at(colon, "More prose"), table.concat(colon, "\n"))
  local plain = listing_at({ "--- Files.", "---", "--- More prose." })
  assert(at(plain, "Files.") < at(plain, "function Fs.read(") and
      at(plain, "function Fs.read(") < at(plain, "More prose"), table.concat(plain, "\n"))
  local one = listing_at({ "--- Just one paragraph." })
  assert(at(one, "Just one") < at(one, "function Fs.read("), table.concat(one, "\n"))
end

--- A colon-ended paragraph keeps a multi-block example together: the
--- listing follows the whole run of indented blocks, not the first.
local function test_the_listing_follows_a_multi_block_example(dir: string)
  local db = built(dir, { ["cosmic/fs.tl"] = source(
    "--- Files, for example:",
    "---",
    "---     l1",
    "---",
    "---     l2",
    "---",
    "--- More prose.",
    "",
    "local record Fs",
    "end",
    "",
    "function Fs.read(path: string): string",
    "  return path",
    "end",
    "",
    "return Fs") })
  local found = assert(Doc.lookup(view({ db }), "cosmic.fs"))
  local lines = assert(Doc.render(view({ db }), support.nth(found, 1)))
  local text = table.concat(lines, "\n")
  local l2 = text:find("l2", 1, true)
  local listing = text:find("function Fs.read(", 1, true)
  local prose = text:find("More prose", 1, true)
  assert(l2 ~= nil and listing ~= nil and prose ~= nil and l2 < listing and
      listing < prose, text)
end

--- Words that name no symbol search the documentation, every word
--- required, and a name nothing matches finds nothing.
local function test_searches_the_documentation_for_words(dir: string)
  local db = built(dir, fs_tree())
  local words = assert(Doc.lookup(view({ db }), "whole file"))
  local exact = words.exact
  assert(words ~= nil) -- checked: compare_disjoint
  assert(not exact)
  assert(#words == 2, tostring(#words))
  local one = assert(Doc.lookup(view({ db }), "parent directory"))
  assert(#one == 1 and support.nth(one, 1).source_symbol == "Fs.write")
  local none = assert(Doc.lookup(view({ db }), "nothing_like_this"))
  assert(#none == 0)
end

--- A doc's `@entry` line, a tag for the dead-code check that no reader is shown, is no part of what a search matches:
--- words only the tag says find nothing, and the doc's own words still find it.
local function test_a_search_does_not_match_the_entry_tag(dir: string)
  local db = built(dir, {
    ["lib/hosted.tl"] = source(
      "--- Hosted calls.",
      "local record Hosted",
      "end",
      "",
      "--- Reads a ledger.",
      "---",
      "--- @entry an agent's snippet calls it by name",
      "function Hosted.ledger(): string",
      "  return \"\"",
      "end",
      "",
      "--- @entry emitted code calls it",
      "--- Counts the tallies.",
      "function Hosted.tally(): integer",
      "  return 0",
      "end",
      "",
      "return Hosted"),
  })
  for _, words in ipairs({ "snippet", "agent snippet", "emitted" }) do
    local found = assert(Doc.lookup(view({ db }), words))
    assert(#found == 0, words .. ": " .. tostring(#found) .. " " .. tostring(found[1] and support.nth(found, 1).symbol))
  end
  local ledger = assert(Doc.lookup(view({ db }), "ledger reads"))
  assert(#ledger == 1 and support.nth(ledger, 1).symbol == "ledger", tostring(#ledger))
  local tally = assert(Doc.lookup(view({ db }), "counts tallies"))
  assert(#tally == 1 and support.nth(tally, 1).symbol == "tally", tostring(#tally))
  -- Nor is a word only the tag says one a misspelling may have meant.
  local rows = assert(db:rows("SELECT word FROM docs_words WHERE word IN ('snippet', 'emitted', 'ledger')"))
  local listed: mut {string} = {}
  for _, row in ipairs(rows) do
    listed[#listed + 1] = row:text(1)
  end
  assert(table.concat(listed, ",") == "ledger", table.concat(listed, ","))
end

--- Nor does the tag rank a doc: a member whose tag alone says the words together, or says one as code, comes after one
--- whose shown text says them.
local function test_a_search_does_not_rank_by_the_entry_tag(dir: string)
  local db = built(dir, {
    ["lib/hosted.tl"] = source(
      "--- Hosted calls.",
      "local record Hosted",
      "end",
      "",
      "--- A ledger, read. Reads it.",
      "---",
      "--- @entry a snippet that must read ledger rows, by `ledger`",
      "function Hosted.alpha(): string",
      "  return \"\"",
      "end",
      "",
      "--- Goes over what the many clerks of the house have written, one by one, to read ledger rows, as `ledger` would.",
      "function Hosted.beta(): string",
      "  return \"\"",
      "end",
      "",
      "return Hosted"),
  })
  for _, words in ipairs({ "read ledger", "ledger" }) do
    local found = assert(Doc.lookup(view({ db }), words))
    assert(#found == 2 and support.nth(found, 1).symbol == "beta", words .. ": " .. support.nth(found, 1).symbol)
  end
  -- A module leads for the word its first paragraph says, not for one its tag says there.
  local module = database({
    { "lib.port", "", "module", "", "Calls.\n@entry the zeppelin\n\n" .. string.rep("Much else is said here of other matters. ", 20) .. "A zeppelin.", "lib/port.tl", "1" },
    { "lib.port", "fly", "function", "function fly()", "Flies a zeppelin.", "lib/port.tl", "9" },
  }, {}, { "lib.port" })
  local led = assert(Doc.lookup(view({ module }), "zeppelin"))
  assert(#led == 2 and support.nth(led, 1).symbol == "fly", support.nth(led, 1).symbol)
end

--- A search stems its words, so "writing" finds a comment that says
--- "Writes". When no member carries every word, the closest ones follow:
--- those with at least half of them, and never on one word alone.
local function test_a_search_stems_and_offers_the_closest_when_none_has_every_word(dir: string)
  local db = built(dir, fs_tree())
  local stemmed = assert(Doc.lookup(view({ db }), "writing"))
  assert(support.nth(stemmed, 1).source_symbol == "Fs.write", tostring(support.nth(stemmed, 1).source_symbol))
  local some = assert(Doc.lookup(view({ db }), "create parent unheard whole"))
  assert(some.closest and not some.exact)
  assert(support.nth(some, 1).source_symbol == "Fs.write", support.nth(some, 1).source_symbol)
  local seen: mut {string:boolean} = {}
  for _, entry in ipairs(some) do
    assert(seen[entry.source_symbol] ~= true, "repeated " .. entry.source_symbol)
    seen[entry.source_symbol] = true
  end
  assert(seen["Fs.read"] == nil, "one word of four is not enough")
  local junk = assert(Doc.lookup(view({ db }), "unheard whole"))
  assert(#junk == 0, "one of two words is not enough")
  local whole = assert(Doc.lookup(view({ db }), "whole file"))
  assert(support.nth(whole, 1).symbol == "read", "a member comes before its module: " .. support.nth(whole, 1).symbol)
end

--- The lines of `answer` as one text, for a search of it.
local function answered(answer: Doc.Answer): string
  return table.concat(answer.lines, "\n")
end

--- Several qualified names are each looked up as they would be alone,
--- in the order given, where bare words -- which often each name
--- something too ("read", "write") -- are still searched for together.
local function test_several_qualified_names_are_each_looked_up(dir: string)
  local db = built(dir, fs_tree())
  local both = assert(Doc.answer(view({ db }), { "Fs.write", "Fs.read" }))
  local text = answered(both)
  assert(both.found and both.said == "2 named", both.said)
  assert(not text:find("No exact symbol match", 1, true), text)
  local write = text:find("cosmic.fs Fs.write (", 1, true)
  local read = text:find("cosmic.fs Fs.read (", 1, true)
  assert(write ~= nil and read ~= nil and write < read, text)
  local bare = assert(Doc.answer(view({ db }), { "read", "write" }))
  assert(bare.said == "nothing named or documented as 'read write'", bare.said)
  local missing = assert(Doc.answer(view({ db }), { "Fs.read", "Nope.unheard" }))
  assert(not missing.found, missing.said)
  assert(missing.said == "nothing named or documented as 'Nope.unheard', 1 named", missing.said)
  assert(answered(missing):find("cosmic.fs Fs.read (", 1, true), answered(missing))
  assert(answered(missing):find("\nNothing named or documented as 'Nope.unheard'.", 1, true),
    answered(missing))
end

--- A brief search is a line a function: its signature and first sentence, no page.
local function test_brief_lists_a_line_a_function(dir: string)
  local db = built(dir, fs_tree())
  local brief = assert(Doc.brief(view({ db }), { "read" }))
  assert(brief.found and #brief.lines == 1, answered(brief))
  local line = assert(brief.lines[1])
  assert(line:find("cosmic.fs Fs.read(path: string)", 1, true) == 1, line)
  assert(line:find(" -- The whole of a file.", 1, true), line)
  local both = assert(Doc.brief(view({ db }), { "Fs.write", "Fs.read" }))
  assert(#both.lines == 2, answered(both))
  assert(assert(both.lines[1]):find("Fs.write", 1, true) ~= nil, answered(both))
  local none = assert(Doc.brief(view({ db }), { "unheardword" }))
  assert(not none.found and #none.lines == 0)
  assert(db:close())
end

--- The compact page of the module `query` names in `db`, in `most` bytes.
local function compact(db: Sqlite.Handle, query: string, most: integer): string
  local page, why = Doc.compact(view({ db }), query, most)
  if page == nil then error(tostring(why)) end
  if page == false then error("no compact page of " .. query) end
  return page
end

--- A brief search lists a field a reader calls too: a generic one, an optional one and one typed by a name for a function,
--- where the module hands it out, and a method; not a function a record only holds. The listing points at the first.
local function test_brief_lists_the_fields_a_reader_calls(dir: string)
  local db = built(dir, fs_tree({
    ["lib/other.tl"] = source("--- Other.", "", "local record Other", "  type Hop = function(): integer", "end", "", "return Other"),
    ["lib/called.tl"] = source("--- Typed.", "", "local Other = require(\"lib.other\")", "",
      "--- A door.", "local record Door", "  --- Shuts.", "  shut: function(Door): boolean",
      "  --- Swings.", "  swing: function(self: Door)", "end", "",
      "function Door.shut(self: Door): boolean", "  return true", "end", "", "local record Called", "  type Fn = function(x: integer): integer",
      "  record Box", "    --- Boxed turn.", "    turn: function(Box, x: integer): integer",
      "    --- Reels.", "    mut reel: function(Box)", "  end",
      "  record Options", "    --- Held turn.", "    turn?: function(x: integer): integer", "  end",
      "  --- Generic turn.", "  turn: function<T>(x: T): T", "  --- Maybe spins.", "  spin?: function(): integer",
      "  --- Named whirl.", "  whirl: Fn", "  --- Hops.", "  hop: Other.Hop", "  --- Maybe twirls.", "  twirl?: Fn", "  --- A plain number.", "  whirls: integer", "end", "",
      "local function turn<T>(x: T): T", "  return x", "end", "",
      "local exported: Called = { turn = turn, whirl = function(x: integer): integer return x end, whirls = 1 }",
      "return exported"),
  }))
  local brief = assert(Doc.brief(view({ db }), { "turn" }))
  local said = table.concat(brief.lines, "\n")
  assert(said:find("lib.called Called.turn<T>(x: T): T -- Generic turn.", 1, true) ~= nil and
      said:find("lib.called Called.Box.turn(Box, x: integer): integer -- Boxed turn.", 1, true) ~= nil and
      said:find("Held turn", 1, true) == nil, said)
  local spin = assert(Doc.listing(assert(Doc.brief(view({ db }), { "spin" }))))
  assert(spin == "lib.called Called.spin?(): integer -- Maybe spins.\n(print(Host.docs(\"Called.spin\")) shows one whole)", spin)
  local whirl = assert(Doc.listing(assert(Doc.brief(view({ db }), { "whirl" }))))
  assert(whirl:find("lib.called Called.whirl: Fn -- Named whirl.", 1, true) == 1 and
      whirl:find('Host.docs("Called.whirl")', 1, true) ~= nil and whirl:find("whirls", 1, true) == nil, whirl)
  local twirl = assert(Doc.listing(assert(Doc.brief(view({ db }), { "twirl" }))))
  assert(twirl == "lib.called Called.twirl?: Fn -- Maybe twirls.\n(print(Host.docs(\"Called.twirl\")) shows one whole)", twirl)
  local reel = table.concat(assert(Doc.brief(view({ db }), { "reel" })).lines, "\n")
  assert(reel == "lib.called Called.Box.reel(Box) -- Reels.", reel)
  -- A method that the record declares and the module defines is one line.
  local shut = table.concat(assert(Doc.brief(view({ db }), { "shut" })).lines, "\n")
  assert(shut:find("shut", 1, true) ~= nil and shut:find("\n", 1, true) == nil, shut)
  local swing = table.concat(assert(Doc.brief(view({ db }), { "swing" })).lines, "\n")
  assert(swing == "lib.called Door.swing(self: Door) -- Swings.", swing)
  local hop = assert(Doc.listing(assert(Doc.brief(view({ db }), { "hop" }))))
  assert(hop:find("lib.called Called.hop: Other.Hop -- Hops.", 1, true) == 1, hop)
  local generic = assert(Doc.listing({ lines = { "lib.called Called.turn<T>(x: T): T", "cosmic.fs Fs.read(): string" }, found = true, said = "" }))
  assert(generic:find('Host.docs("Called.turn")', 1, true) ~= nil, generic)
  local page = compact(db, "lib.called", 4000)
  assert(page:find("\nCalled.turn<T>(x: T): T -- Generic turn.\nCalled.spin?(): integer -- Maybe spins.\n" ..
      "Called.whirl: Fn -- Named whirl.\nCalled.hop: Other.Hop -- Hops.\nCalled.twirl?: Fn -- Maybe twirls.\n", 1, true) ~= nil, page)
  assert(db:close())
end

--- A listing is a brief's lines and a pointer to the first function's page; a brief of modules alone has none, so
--- Host.docs shows the module's page instead.
local function test_a_listing_names_a_function_and_none_for_modules_alone(dir: string)
  local db = built(dir, fs_tree())
  local listing = assert(Doc.listing(assert(Doc.brief(view({ db }), { "read" }))))
  assert(listing:find("cosmic.fs Fs.read(path: string)", 1, true) == 1, listing)
  assert(listing:sub(-#'\n(print(Host.docs("Fs.read")) shows one whole)') ==
      '\n(print(Host.docs("Fs.read")) shows one whole)', listing)
  assert(Doc.listing({ lines = { "cosmic.fs -- Files.", "cosmic.csv" }, found = true, said = "" }) == nil)
  assert(Doc.listing({ lines = {}, found = false, said = "" }) == nil)
  assert(db:close())
end

--- A compact page is the first paragraph, a line a call and the types' names, in the bytes asked: the notes are cut and
--- then dropped, and past that the signatures. What is no module, or offers no call, has none.
local function test_a_compact_page_fits_the_bytes_asked(dir: string)
  local db = built(dir, fs_tree({
    ["lib/bare.tl"] = source("--- Holds nothing.", "", "return {}"),
    ["lib/kinds.tl"] = source("--- Kinds of thing.", "---", "--- More of them.", "", "local record Kinds", "  record One",
      "    x: integer", "  end", "end", "", "--- Makes one.", "function Kinds.make(x: integer): Kinds.One",
      "  return { x = x }", "end", "", "return Kinds"),
    ["lib/top.tl"] = source("--- Typed.", "", "local record Held", "  y: integer", "end", "", "local record Top",
      "  type Held = Held", "  record Spec<T>", "    make: function(): T", "  end",
      "  --- Takes one.", "  into: function<T>(x: T): T", "  --- Names one.", "  name: function(): string", "end", "",
      "local function into<T>(x: T): T", "  return x", "end", "",
      "local exported: Top = { into = into, name = function(): string return \"n\" end }", "return exported"),
  }))
  local whole = compact(db, "cosmic.fs", 4000)
  assert(whole:find("cosmic.fs (cosmic/fs.tl)\nFiles and directories.\n", 1, true) == 1, whole)
  assert(whole:find("\nFs.read(path: string): string?, string -- The whole of a file.\n", 1, true) ~= nil, whole)
  assert(whole:sub(-#'shows one whole)') == "shows one whole)", whole)
  local bare = compact(db, "cosmic.fs", #whole - 1)
  assert(#bare < #whole and bare:find("Fs.read(path: string)", 1, true) ~= nil, bare)
  local names = compact(db, "cosmic.fs", 1)
  assert(names:find("Fs.read, ", 1, true) ~= nil, names)
  local kinds = compact(db, "lib.kinds", 4000)
  assert(kinds:find("\ntypes: Kinds.One\n", 1, true) ~= nil and
      kinds:find("More of them", 1, true) == nil, kinds)
  -- A module that returns a value of its record gives the record's calls, a generic one too, and every type.
  local top = compact(db, "lib.top", 4000)
  assert(top:find("\nTop.into<T>(x: T): T -- Takes one.\nTop.name(): string -- Names one.\n", 1, true) ~= nil, top)
  assert(top:find("Spec.make", 1, true) == nil and top:find("\ntypes: ", 1, true) ~= nil and
      top:find("Top.Spec", 1, true) ~= nil and top:find("Top.Held", 1, true) ~= nil, top)
  for _, query in ipairs({ "Fs.read", "lib.bare", "unheardword" }) do
    assert(Doc.compact(view({ db }), query, 4000) == false, query)
  end
  assert(db:close())
end

--- Doc.text answers a page for one function and says why where it has nothing to show.
local function test_text_answers_a_page_or_says_why(dir: string)
  local db = built(dir, fs_tree())
  local page = assert(Doc.text(view({ db }), "Fs.read"))
  assert(page:find("The whole of a file.", 1, true), page)
  local none, why = Doc.text(view({ db }), "unheardword")
  assert(none == nil)
  assert(tostring(why):find("nothing found", 1, true) ~= nil, tostring(why))
  local empty, empty_why = Doc.text(view({ db }), "  ")
  assert(empty == nil)
  assert(tostring(empty_why):find("name a module", 1, true) ~= nil, tostring(empty_why))
  assert(db:close())
end

--- Doc.library lists each cosmic module a line and leaves out what `skip` names.
local function test_library_lists_a_line_a_module_but_the_skipped()
  local text = Doc.library({
    { module = "cosmic.fs", text = "Files and directories.", closed = "" },
    { module = "cosmic.test", text = "Tests.", closed = "" },
    { module = "cosmic.web.route", text = "Routes.", closed = "" },
  }, { test = true })
  assert(text == "cosmic.fs: Files and directories", text)
end

--- `--json` prints the entries a lookup finds, as [`Doc.answer`] would
--- show them, one JSON object per line, qualified names in the order given.
local function test_records_are_one_json_object_per_entry(dir: string)
  local db = built(dir, fs_tree())
  local both = assert(docs.record_lines(view({ db }), { "Fs.write", "Fs.read" }))
  local lines = both.lines
  assert(both.found and #lines == 2, tostring(#lines))
  local write = assert(Json.decode_object(support.nth(lines, 1)))
  local read = assert(Json.decode_object(support.nth(lines, 2)))
  assert(write["symbol"] == "Fs.write" and write["module"] == "cosmic.fs", support.nth(lines, 1))
  assert(read["symbol"] == "Fs.read" and read["exact"] == true, support.nth(lines, 2))
  assert(read["file"] == "cosmic/fs.tl" and math.type(read["line"]) == "integer", support.nth(lines, 2))
  assert(type(read["signature"]) == "string" and type(read["text"]) == "string", support.nth(lines, 2))
  local missing = assert(docs.record_lines(view({ db }), { "Fs.read", "Nope.unheard" }))
  assert(not missing.found, "a query that finds nothing fails the run")
end

--- An example's entry carries its code as the page prints it under the
--- heading, and a guide section's or module's text has its links
--- unlinked as the page prints it.
local function test_records_carry_an_examples_code_and_unlink_text(dir: string)
  local db = built(dir, fs_tree({
    ["cosmic/fs_example.tl"] = fs_example("read", "Reads a file back.",
      "  print(Fs.read(\"x\"))"),
    ["cosmic/linked.tl"] = source("--- Wraps [`Fs.read`] for callers.", "", "local record Linked", "end", "",
      "return Linked"),
  }))
  local read = assert(Doc.lookup(view({ db }), "Fs.read"))
  local shown = assert(Doc.render(view({ db }), support.nth(read, 1)))
  local found = assert(docs.record_lines(view({ db }), { "file", "back" }))
  local code: string? = nil
  for _, line in ipairs(found.lines) do
    local object = assert(Json.decode_object(line))
    if object["kind"] == "example" then code = tostring(object["code"]) end
  end
  assert(code ~= nil, "an example entry has code")
  assert(code:find('function Example.read()', 1, true), code)
  for line in code:gmatch("[^\n]+") do
    assert(table.concat(shown, "\n"):find("    " .. line, 1, true), line)
  end
  local module = assert(docs.record_lines(view({ db }), { "cosmic.linked" }))
  assert(#module.lines > 0, "the module is found")
  for _, line in ipairs(module.lines) do
    assert(not line:find("[`", 1, true), line)
  end
end

--- With no words `--json` lists every module the page lists, and with
--- `cosmic` the standard library's alone, as modules and not as a search
--- for the word.
local function test_records_list_the_modules_as_the_page_does(dir: string)
  local db = built(dir, fs_tree())
  local all = assert(docs.record_lines(view({ db }), {}))
  local library = assert(docs.record_lines(view({ db }), { "cosmic" }))
  assert(all.found and library.found)
  local names: mut {string} = {}
  for _, line in ipairs(all.lines) do
    local object = assert(Json.decode_object(line))
    assert(object["kind"] == "module" and object["symbol"] == "", line)
    names[#names + 1] = tostring(object["module"])
  end
  assert(#names == #assert(Doc.index(view({ db }))), table.concat(names, ","))
  assert(#library.lines > 0 and #library.lines < #all.lines,
    tostring(#library.lines) .. " of " .. tostring(#all.lines))
  for _, line in ipairs(library.lines) do
    assert(line:find('"module":"cosmic.', 1, true), line)
  end
end

--- The pipeline the help shows, `cosmic docs --json ... | cosmic sql ...
--- docs=-`, run in-process: the records load as the `docs` table and the
--- query gives a row per function.
local function test_records_load_as_a_table_sql_can_filter(dir: string)
  local db = built(dir, fs_tree())
  local records = assert(docs.record_lines(view({ db }), { "Fs.read", "Fs.write" }))
  local handle = assert(Sqlite.memory())
  assert(dataset.load_text(handle, "docs", "ndjson",
    table.concat(records.lines, "\n") .. "\n"))
  local q = assert(handle:query(
    "SELECT symbol, line FROM docs WHERE kind = 'function' ORDER BY symbol"))
  local seen: mut {string} = {}
  for row in q:each() do
    seen[#seen + 1] = row:text(1)
  end
  local _, _ = q:close()
  assert(table.concat(seen, ",") == "Fs.read,Fs.write", table.concat(seen, ","))
end

--- `cosmic` alone, which a search finds in nearly every comment, lists
--- the standard library's modules instead, a line each, ahead of a name
--- a tree's own module gives a symbol; no words list every module.
local function test_cosmic_alone_lists_the_standard_library(dir: string)
  local db = built(dir, fs_tree({
    ["internal/build/tool.tl"] = source(
      "--- A tool of the tree's own.",
      "local record Tool",
      "end",
      "",
      "--- Starts cosmic.",
      "function Tool.cosmic()",
      "end",
      "",
      "return Tool"),
  }))
  local all = assert(Doc.answer(view({ db }), {}))
  assert(all.found and all.said == "4 modules", all.said)
  assert(answered(all):find("internal.build.tool  A tool of the tree's own.", 1, true), answered(all))
  for _, word in ipairs({ "cosmic", "cosmic." }) do
    local answer = assert(Doc.answer(view({ db }), { word }))
    local text = answered(answer)
    assert(answer.found and answer.said == "1 module", answer.said)
    assert(text:find("cosmic.fs  Files and directories.", 1, true), text)
    assert(not text:find("build.", 1, true), text)
    assert(not text:find("Tool.cosmic", 1, true), text)
  end
end

--- A search with several matches lists each on a line and shows none whole, so a broad word's results fit in a page. A
--- search with one match shows it whole.
local function test_a_search_lists_a_line_a_match_and_shows_a_single_match_whole(dir: string)
  local lines: mut {string} = { "--- Many things.", "local record Many", "end", "" }
  for at = 1, 8 do
    lines[#lines + 1] = "--- Sentinel number " .. tostring(at) .. ". Then more words" .. (if at == 8 then ", alone." else "." end)
    lines[#lines + 1] = "function Many.f" .. tostring(at) .. "(): integer"
    lines[#lines + 1] = "  return " .. tostring(at)
    lines[#lines + 1] = "end"
    lines[#lines + 1] = ""
  end
  lines[#lines + 1] = "return Many"
  local db = built(dir, { ["cosmic/many.tl"] = source(table.unpack(lines)) })
  local answer = assert(Doc.answer(view({ db }), { "sentinel" }))
  local text = answered(answer)
  assert(answer.found and answer.said == "8 found", answer.said)
  assert(text:find("No exact symbol match for 'sentinel'", 1, true), text)
  local listed = 0
  for _, line in ipairs(answer.lines) do
    if line:match("^cosmic%.many Many%.f%d%(%): integer %-%- Sentinel number %d%.$") then
      listed = listed + 1
    end
  end
  assert(listed == 8, tostring(listed) .. " listed:\n" .. text)
  assert(text:find("`cosmic docs Many.f1` shows one whole.", 1, true) ~= nil and not text:find("Then more words", 1, true), text)
  local single = answered(assert(Doc.answer(view({ db }), { "sentinel", "alone" })))
  assert(single:find("cosmic.many Many.f8 (cosmic/many.tl:", 1, true) ~= nil and
      single:find("Then more words, alone.", 1, true) ~= nil and not single:find("shows one whole", 1, true), single)
  local near = assert(Doc.answer(view({ db }), { "sentinel", "number", "unheard" }))
  assert(answered(near):find("No entry has every word of 'sentinel number unheard'; closest matches:",
    1, true), answered(near))
end

--- A name that several things have lists them, each by a name of its own; a module of the name is shown whole first.
local function test_a_shared_name_lists_what_has_it(_: string)
  local db = database({
    { "cosmic.door", "", "module", "", "Doors.", "cosmic/door.tl", "1" },
    { "cosmic.door", "Door.open", "function", "function Door.open()", "Opens a door.\n\nSlowly.", "cosmic/door.tl", "3" },
    { "cosmic.shop", "", "module", "", "Shops.", "cosmic/shop.tl", "1" },
    { "cosmic.shop", "Shop.open", "function", "function Shop.open()", "Opens a shop.", "cosmic/shop.tl", "3" },
    { "cosmic.shop", "Shop.door", "function", "function Shop.door()", "Finds its door.", "cosmic/shop.tl", "9" },
  }, {}, { "cosmic.door", "cosmic.shop" })
  local open = answered(assert(Doc.answer(view({ db }), { "open" })))
  assert(open == "cosmic.door Door.open() -- Opens a door.\ncosmic.shop Shop.open() -- Opens a shop.\n\n" ..
      "`cosmic docs Door.open` shows one whole.\n", open)
  -- A qualified name shows each thing of that name whole, because no name is more exact.
  local twice = database({
    { "cosmic.shop", "Shop.File", "record", "record File", "A file.\n\nOpen.", "cosmic/shop.tl", "1" },
    { "cosmic.shop", "Shop.File", "field", "type File = File", "Its file.\n\nNamed.", "cosmic/shop.tl", "3" },
    { "cosmic.shop", "File:shut", "method", "function shut(self): boolean", "Shuts it.", "cosmic/shop.tl", "5" },
    { "cosmic.shop", "Shop.shut", "function", "function Shop.shut()", "Shuts up.", "cosmic/shop.tl", "7" },
  }, {}, { "cosmic.shop" })
  local bare = answered(assert(Doc.answer(view({ twice }), { "File" })))
  assert(bare:find("cosmic.shop record Shop.File -- A file.\ncosmic.shop type Shop.File = File -- Its file.\n", 1, true) == 1 and
      bare:find("`cosmic docs Shop.File` shows one whole.", 1, true) ~= nil, bare)
  local each = answered(assert(Doc.answer(view({ twice }), { "Shop.File" })))
  assert(each:find("Open.", 1, true) ~= nil and each:find("Named.", 1, true) ~= nil, each)
  local shut = answered(assert(Doc.answer(view({ twice }), { "shut" })))
  assert(shut:find("cosmic.shop File:shut(self): boolean -- Shuts it.\n", 1, true) == 1, shut)
  assert(twice:close())
  local door = answered(assert(Doc.answer(view({ db }), { "door" })))
  -- The brief and the compact page of a module say which symbols share its name.
  local brief = answered(assert(Doc.brief(view({ db }), { "door" })))
  assert(brief == "cosmic.door -- Doors.\ncosmic.door Door.open() -- Opens a door.\ncosmic.shop Shop.door() -- Finds its door.", brief)
  local small = compact(db, "door", 4000)
  assert(small:find("Door.open() -- Opens a door.", 1, true) ~= nil and small:sub(-27) == "\nalso named door: Shop.door", small)
  -- A program's command of the name leads and is whole.
  local commanded = assert(docs.view({ db }))
  commanded.commands = { { module = "cosmic.shop", symbol = "Shop.open", name = "open" } }
  local open_page = answered(assert(Doc.answer(commanded, { "open" })))
  assert(open_page:find("cosmic.shop Shop.open (", 1, true) == 1 and
      open_page:find("\n1 more:\ncosmic.door Door.open()", 1, true) ~= nil, open_page)
  assert(door:find("cosmic.door (cosmic/door.tl)\n  Doors.", 1, true) == 1 and
      door:find("\n1 more:\ncosmic.shop Shop.door() -- Finds its door.\n", 1, true) ~= nil, door)
  assert(db:close())
end

--- A qualified name that nothing has finds a member it may be a mistyping of, then what has its last part as a name,
--- and otherwise nothing: not the entries that only say its parts.
local function test_a_qualified_name_that_nothing_has_finds_no_unrelated_words(_: string)
  local db = database({
    { "cosmic.shop", "", "module", "", "Shops. What the links take is told here, as `clerk.toml` says.", "cosmic/shop.tl", "1" },
    { "cosmic.shop", "Shop.open", "function", "function Shop.open()", "Opens a shop.", "cosmic/shop.tl", "3" },
    { "cosmic.shop", "Shop.close", "function", "function Shop.close()", "Closes a shop.", "cosmic/shop.tl", "9" },
  }, {}, { "cosmic.shop" })
  local typed = assert(Doc.lookup(view({ db }), "Shop.opne"))
  assert(#typed == 1 and support.nth(typed, 1).source_symbol == "Shop.open" and not typed.exact, tostring(#typed))
  local by_module = assert(Doc.lookup(view({ db }), "cosmic.shop.opne"))
  assert(#by_module == 1 and support.nth(by_module, 1).source_symbol == "Shop.open", tostring(#by_module))
  -- A module's functions are the last resort.
  local under = assert(Doc.lookup(view({ db }), "cosmic.shop.wander"))
  assert(#under == 2 and under.respelled == nil, tostring(#under))
  local far = assert(Doc.lookup(view({ db }), "Shop.wander"))
  assert(#far == 2, tostring(#far))
  local other = assert(Doc.lookup(view({ db }), "Link.open"))
  assert(#other == 1 and support.nth(other, 1).source_symbol == "Shop.open" and not other.exact and
      other.respelled == "open", tostring(#other))
  local none = assert(Doc.answer(view({ db }), { "Link.take" }))
  assert(not none.found and #none.lines == 0, answered(none))
  local written = assert(Doc.lookup(view({ db }), "clerk.toml"))
  assert(#written == 1 and support.nth(written, 1).module == "cosmic.shop", tostring(#written))
  assert(db:close())
end

--- A list names an example so that the name shows that example whole, though a symbol has its last name.
local function test_a_listed_example_is_looked_up_by_its_whole_name(dir: string)
  local db = built(dir, fs_tree({
    ["cosmic/fs_example.tl"] = fs_example("read", "Loads the sentinel page.", "  local _ = Fs.read(\"x\")"),
    ["cosmic/fs_two_example.tl"] = fs_example("write", "Saves the sentinel page.", "  local _ = Fs.write(\"x\", \"y\")"),
  }))
  local listed = answered(assert(Doc.answer(view({ db }), { "sentinel" })))
  assert(listed:find("\ncosmic.fs Example.read -- Loads the sentinel page.\n", 1, true) ~= nil and
      listed:find("`cosmic docs cosmic.fs.Example.read` shows one whole.", 1, true) ~= nil, listed)
  for _, name in ipairs({ "cosmic.fs.Example.read", "Example.read" }) do
    local found = assert(Doc.lookup(view({ db }), name))
    assert(found.exact and #found == 1 and support.nth(found, 1).kind == "example", name .. ": " .. tostring(#found))
  end
  assert(not assert(Doc.lookup(view({ db }), "cosmic.other.Example.read")).exact)
  assert(db:close())
end

--- A brief of one module lists the calls it offers and its types, and a shared name stays a line for each.
local function test_brief_lists_what_a_module_offers(dir: string)
  local db = built(dir, fs_tree())
  for _, query in ipairs({ "cosmic.fs", "fs" }) do
    local brief = assert(Doc.brief(view({ db }), { query }))
    local text = answered(brief)
    assert(text:find("cosmic.fs -- ", 1, true) == 1 and text:find("\ncosmic.fs Fs.read(path: string)", 1, true) ~= nil and
        text:find("\ncosmic.fs Fs.write(", 1, true) ~= nil, text)
  end
  local both = assert(Doc.brief(view({ db }), { "Fs.read", "Nope.unheard" }))
  assert(#both.lines == 1 and not both.found, answered(both))
  -- A name whose line is printed already is found all the same.
  local again = assert(Doc.brief(view({ db }), { "cosmic.fs", "Fs.read" }))
  assert(again.found, answered(again))
  assert(db:close())
end

--- A name counts as documented by an example only when the example
--- spells it whole: the index stems words, so `Fs.reads` reaches an
--- example of [`Fs.read`], which the compiler's hint must not follow.
local function test_a_misspelt_name_is_not_a_known_example(dir: string)
  local db = built(dir, fs_tree({
    ["cosmic/fs_example.tl"] = fs_example("load", "Loads a file.", "  local _ = Fs.read(\"x\")"),
  }))
  assert(symbols.has_example_query({ db }, { false }, "Fs.read"))
  assert(not symbols.has_example_query({ db }, { false }, "Fs.reads"))
end

--- A qualified name that names nothing falls back to its qualifier:
--- the members whose documentation carries the last name, or every
--- exported function when none does -- never what another module's
--- documentation happens to say.
local function test_a_qualified_miss_answers_from_its_qualifier(dir: string)
  local db = built(dir, {
    ["cosmic/fs.tl"] = source(
      "--- Files and directories.",
      "",
      "local record Fs",
      "end",
      "",
      "--- The whole of a file.",
      "function Fs.read(path: string): string",
      "  return path",
      "end",
      "",
      "--- Writes the whole of a file.",
      "--- Creates no parent directory.",
      "function Fs.write(path: string, data: string): boolean",
      "  return path == data",
      "end",
      "",
      "--- Copies a file's bytes.",
      "local function copy_bytes(fd: integer)",
      "end",
      "",
      "return Fs"),
    ["cosmic/proc.tl"] = source(
      "local record Proc",
      "end",
      "",
      "--- Where a program runs from, as `which` finds it; every file on the PATH is read.",
      "function Proc.find(name: string): string",
      "  return name",
      "end",
      "",
      "return Proc"),
  })
  local near = assert(Doc.lookup(view({ db }), "Fs.parent"))
  assert(not near.exact)
  assert(#near == 1 and support.nth(near, 1).source_symbol == "Fs.write", tostring(#near))
  local all = assert(Doc.lookup(view({ db }), "Fs.slurp"))
  assert(#all == 2 and support.nth(all, 1).source_symbol == "Fs.read" and
      support.nth(all, 2).source_symbol == "Fs.write", tostring(#all))
  local which = assert(Doc.lookup(view({ db }), "Proc.which"))
  assert(#which == 1 and support.nth(which, 1).source_symbol == "Proc.find", tostring(#which))
  -- "file" is in Fs's documentation too; Proc's qualifier keeps it out.
  local file = assert(Doc.lookup(view({ db }), "Proc.file"))
  assert(#file == 1 and support.nth(file, 1).source_symbol == "Proc.find", tostring(#file))
  -- A private helper is not something the qualifier offers.
  local bytes = assert(Doc.lookup(view({ db }), "Fs.bytes"))
  for _, entry in ipairs(bytes) do
    assert(entry.symbol ~= "copy_bytes", "a private helper was offered")
  end
end

--- A word the documentation spells as code outranks one it only uses,
--- unless that word is one of the function's own parameters, which
--- documentation spells as code everywhere.
local function test_a_search_ranks_what_a_function_stands_in_for(dir: string)
  local db = built(dir, {
    ["cosmic/proc.tl"] = source(
      "local record Proc",
      "end",
      "",
      "--- Where a program runs from, as `which` finds it; `name` itself when it holds",
      "--- a slash.",
      "function Proc.find(name: string): string",
      "  return name",
      "end",
      "",
      "return Proc"),
    ["cosmic/time.tl"] = source(
      "local record Time",
      "  --- The clock which steps.",
      "  CLOCK: integer",
      "end",
      "",
      "return Time"),
    ["cosmic/env.tl"] = source(
      "local record Env",
      "end",
      "",
      "--- A variable's value, looked up by its exact `name` in this process's",
      "--- environment as it stands when called, or nil when it is unset.",
      "function Env.get(name: string): string",
      "  return name",
      "end",
      "",
      "--- Each variable name.",
      "function Env.names(): {string}",
      "  return {}",
      "end",
      "",
      "return Env"),
  })
  local which = assert(Doc.lookup(view({ db }), "which"))
  assert(support.nth(which, 1).source_symbol == "Proc.find", support.nth(which, 1).source_symbol)
  -- Both spell `name` as code, but as their parameter: neither is
  -- boosted over the shorter match.
  local name = assert(Doc.lookup(view({ db }), "name variable"))
  assert(support.nth(name, 1).source_symbol == "Env.names", support.nth(name, 1).source_symbol)
end

--- A one-letter word is a flag no documentation spells alone, so a
--- search leaves it out rather than finding nothing.
local function test_a_search_leaves_out_one_letter_words(dir: string)
  local db = built(dir, fs_tree())
  local found = assert(Doc.lookup(view({ db }), "parent directory -p"))
  assert(#found == 1 and support.nth(found, 1).source_symbol == "Fs.write", tostring(#found))
  -- A query of nothing else still searches for what it has.
  local lone = built(dir, { ["cosmic/fs.tl"] = source(
    "local record Fs",
    "end",
    "",
    "--- Axis x.",
    "function Fs.x()",
    "end",
    "",
    "return Fs") })
  local x = assert(Doc.lookup(view({ lone }), "x -"))
  assert(#x == 1, tostring(#x))
end

--- A symbol renders as where it is, its signature, its documentation
--- line by line, and how it is used.
local function test_renders_a_symbol(dir: string)
  local db = built(dir, fs_tree())
  local found = assert(Doc.lookup(view({ db }), "Fs.write"))
  local lines = assert(Doc.render(view({ db }), support.nth(found, 1)))
  assert(lines[1] == "cosmic.fs Fs.write (cosmic/fs.tl:13)", lines[1])
  assert(lines[2] == "  function Fs.write(path: string, data: string): boolean, string", lines[2])
  assert(lines[3] == "  Writes the whole of a file.", lines[3])
  assert(lines[4] == "  Creates no parent directory.", lines[4])
  assert(#lines == 4, tostring(#lines))
  local read = assert(Doc.lookup(view({ db }), "Fs.read"))
  local read_lines = assert(Doc.render(view({ db }), support.nth(read, 1)))
  assert(read_lines[#read_lines] == "  used in 2 places; cosmic uses Fs.read",
    read_lines[#read_lines])
end

--- A shortcut link shows as its code span alone, a module's first
--- sentence included, and a definition's line not at all.
local function test_a_link_renders_as_its_code_span(dir: string)
  local db = built(dir, {
    ["cosmic/box.tl"] = source(
      "--- Boxes, which [`Box.grow`] grows.",
      "local record Box",
      "end",
      "",
      "--- Grows a box as [`Box.shrink`] shrinks one; see [the guide][g], and",
      "--- `` [`x`] `` as written.",
      "---",
      "--- [g]: doc/guide.md",
      "--- [`Box.shrink`]: cosmic/box.tl",
      "function Box.grow(): boolean",
      "  return true",
      "end",
      "",
      "--- Shrinks.",
      "function Box.shrink(): boolean",
      "  return true",
      "end",
      "",
      "return Box"),
  })
  local found = assert(Doc.lookup(view({ db }), "Box.grow"))
  local lines = assert(Doc.render(view({ db }), support.nth(found, 1)))
  local shown = table.concat(lines, "\n", 3, 6)
  local want = "  Grows a box as `Box.shrink` shrinks one; see [the guide][g], and\n" ..
    "  `` [`x`] `` as written.\n\n  [g]: doc/guide.md"
  assert(shown == want, shown)
  local index = assert(Doc.index(view({ db })))
  assert(support.nth(index, 1).text == "Boxes, which `Box.grow` grows.", support.nth(index, 1).text)
end

--- A symbol with a worked example renders its own doc comment and its
--- source, in that order, under [`Fs.read`]'s own doc comment; a
--- module's own listing marks which of its symbols have one. The
--- example is matched to [`Fs.read`] by its own code calling it, not by
--- its function name (`read`, here, could have been anything). An
--- example's own call is a use, as any module's is.
local function test_renders_a_symbols_example(dir: string)
  local db = built(dir, fs_tree({
    ["cosmic/fs_example.tl"] = fs_example("read", "Reads a file back.",
      "  print(Fs.read(\"x\"))"),
  }))
  local read = assert(Doc.lookup(view({ db }), "Fs.read"))
  local lines = assert(Doc.render(view({ db }), support.nth(read, 1)))
  assert(lines[#lines - 6] == "  example read (cosmic/fs_example.tl:8):",
    lines[#lines - 6])
  assert(lines[#lines - 5] == "  Reads a file back.", lines[#lines - 5])
  assert(lines[#lines - 4] == "    local Fs = require(\"cosmic.fs\")", lines[#lines - 4])
  assert(lines[#lines - 3] == "", lines[#lines - 3])
  assert(lines[#lines - 2] == "    function Example.read()", lines[#lines - 2])
  assert(lines[#lines - 1] == "      print(Fs.read(\"x\"))", lines[#lines - 1])
  assert(lines[#lines] == "    end", lines[#lines])

  local module = assert(Doc.lookup(view({ db }), "cosmic.fs"))
  local module_lines = assert(Doc.render(view({ db }), support.nth(module, 1)))
  assert(module_lines[5] == "  function Fs.read(path: string): string?, string -- The whole of a file.  " ..
      "(3 uses, 1 example)",
    module_lines[5])
  assert(module_lines[6] == "  function Fs.write(path: string, data: string): boolean, string -- " ..
      "Writes the whole of a file.",
    module_lines[6])
end

--- A worked example is named exactly by its own name, which the
--- compiler's see-also hints print (`cosmic docs missing_file`): the
--- lookup is exact and finds the example itself, though a module's prose
--- matches the words better.
local function test_a_worked_example_is_found_by_its_own_name(dir: string)
  local db = built(dir, fs_tree({
    ["cosmic/fs_example.tl"] = source(
      "local Fs = require(\"cosmic.fs\")",
      "",
      "local record Example",
      "end",
      "",
      "--- Reads a file that is not there.",
      "function Example.missing_file()",
      "  local ok = Fs.read(\"none\")",
      "end",
      "",
      "return Example"),
    ["cosmic/files.tl"] = source(
      "--- A missing file, a missing_file, and what to do about a missing file.",
      "local record files",
      "end",
      "return files"),
  }))
  local found = assert(Doc.lookup(view({ db }), "missing_file"))
  assert(found.exact and #found >= 1, tostring(#found))
  local first = support.nth(found, 1)
  assert(first.kind == "example" and first.symbol == "Example.missing_file" and first.module == "cosmic.fs",
    first.kind .. " " .. first.module .. " " .. first.symbol)
  -- An uppercase or dotted query names no example.
  local dotted = assert(Doc.lookup(view({ db }), "Fs.missing_file"))
  assert(not dotted.exact, tostring(#dotted))
  -- A symbol of the name wins: the example named for it is on its page.
  assert(Fs.mkdirs(dir .. "/named"))
  local named = built(dir .. "/named", fs_tree({
    ["cosmic/fs_example.tl"] = source(
      "local Fs = require(\"cosmic.fs\")",
      "",
      "local record Example",
      "end",
      "",
      "--- Reads a file.",
      "function Example.read()",
      "  print(Fs.read(\"notes.txt\"))",
      "end",
      "",
      "return Example"),
  }))
  local read = assert(Doc.exact(view({ named }), "read"))
  assert(#read == 1 and support.nth(read, 1).kind == "function", tostring(#read))
end

--- Many examples can be for one symbol: each is matched independently
--- by its own code, so nothing caps how many turn up, and each keeps
--- its own name in the rendering to tell them apart.
local function test_many_examples_for_one_symbol(dir: string)
  local db = built(dir, fs_tree({
    ["cosmic/fs_example.tl"] = source(
      "local Fs = require(\"cosmic.fs\")",
      "",
      "local record Example",
      "end",
      "",
      "function Example.basic()",
      "  print(Fs.read(\"notes.txt\"))",
      "end",
      "",
      "function Example.missing_file()",
      "  local ok = Fs.read(\"none\")",
      "end",
      "",
      "return Example"),
  }))
  local read = assert(Doc.lookup(view({ db }), "Fs.read"))
  local lines = assert(Doc.render(view({ db }), support.nth(read, 1)))
  local headers: mut {string} = {}
  for _, line in ipairs(lines) do
    if line:match("^  example ") then
      headers[#headers + 1] = line
    end
  end
  assert(#headers == 2, table.concat(headers, " | "))
  assert(headers[1] == "  example basic (cosmic/fs_example.tl:6):", headers[1])
  assert(headers[2] == "  example missing_file (cosmic/fs_example.tl:10):", headers[2])

  local module = assert(Doc.lookup(view({ db }), "cosmic.fs"))
  local module_lines = assert(Doc.render(view({ db }), support.nth(module, 1)))
  assert(module_lines[5] == "  function Fs.read(path: string): string?, string -- The whole of a file.  " ..
      "(4 uses, 2 examples)",
    module_lines[5])
end

--- A module's examples can be split by topic: `cosmic/fs_config_example.tl`
--- pairs with [`cosmic.fs`] as [`cosmic/fs_example.tl`] does, and each file's
--- `Example.read` is kept, the name being free in each.
local function test_a_topic_example_pairs_with_its_module(dir: string)
  local db = built(dir, fs_tree({
    ["cosmic/fs_example.tl"] = fs_example("read", "Reads a file back.",
      "  print(Fs.read(\"aa\"))"),
    ["cosmic/fs_config_example.tl"] = fs_example("read", "Reads a config file.",
      "  print(Fs.read(\"bb\"))"),
  }))
  local read = assert(Doc.lookup(view({ db }), "Fs.read"))
  local headers: mut {string} = {}
  for _, line in ipairs((assert(Doc.render(view({ db }), support.nth(read, 1))))) do
    if line:match("^  example ") then headers[#headers + 1] = line end
  end
  assert(#headers == 2, table.concat(headers, " | "))
  assert(headers[1] == "  example read (cosmic/fs_config_example.tl:8):", headers[1])
  assert(headers[2] == "  example read (cosmic/fs_example.tl:8):", headers[2])
end

--- The module an example pairs with, by its file, from the examples
--- the tree `files` ships.
local function paired(dir: string, files: {string: string}): {string: string}
  local db = built(dir, files)
  local out: mut {string: string} = {}
  for _, row in ipairs((assert(db:rows("SELECT file, module FROM examples")))) do
    out[row:text(1)] = row:text(2)
  end
  return out
end

--- A worked example `Example.<name>` that calls nothing: each file's
--- own name, as the fixture keys a compile by its source.
local function bare_example(name: string): string
  return source("local record Example", "end", "", "function Example." .. name .. "()", "end",
    "", "return Example")
end

--- A topic example pairs with the longest module or declaration its
--- name starts with, on a `_` boundary: `cosmic.json_yaml` over
--- `cosmic.json`, a test ([`cosmic.json_test`]) never, and
--- `cosmic/jsonx_example.tl` and `cosmic/js_example.tl` with neither.
local function test_a_topic_example_pairs_with_the_longest_module(dir: string)
  local found = paired(dir, {
    ["cosmic/json.tl"] = source("return { json = true }"),
    ["cosmic/json_yaml.tl"] = source("return { yaml = true }"),
    ["cosmic/json_test.tl"] = source("local function test_it() end"),
    ["cosmic/json_test_helpers_example.tl"] = bare_example("helpers"),
    ["cosmic/sys.d.tl"] = source("--- @kind binding", "local record sys", "end", "return sys"),
    ["cosmic/sys_socket_example.tl"] = bare_example("socket"),
    ["cosmic/json_example.tl"] = bare_example("plain"),
    ["cosmic/json_flow_example.tl"] = bare_example("flow"),
    ["cosmic/json_yaml_example.tl"] = bare_example("yaml"),
    ["cosmic/json_yaml_flow_example.tl"] = bare_example("yaml_flow"),
    ["cosmic/jsonx_example.tl"] = bare_example("jsonx"),
    ["cosmic/js_example.tl"] = bare_example("js"),
  })
  assert(found["cosmic/json_example.tl"] == "cosmic.json", found["cosmic/json_example.tl"])
  assert(found["cosmic/json_flow_example.tl"] == "cosmic.json",
    found["cosmic/json_flow_example.tl"])
  assert(found["cosmic/json_yaml_example.tl"] == "cosmic.json_yaml",
    found["cosmic/json_yaml_example.tl"])
  assert(found["cosmic/json_yaml_flow_example.tl"] == "cosmic.json_yaml",
    found["cosmic/json_yaml_flow_example.tl"])
  assert(found["cosmic/jsonx_example.tl"] == nil, found["cosmic/jsonx_example.tl"])
  assert(found["cosmic/js_example.tl"] == nil, found["cosmic/js_example.tl"])
  assert(found["cosmic/json_test_helpers_example.tl"] == "cosmic.json",
    found["cosmic/json_test_helpers_example.tl"])
  assert(found["cosmic/sys_socket_example.tl"] == "cosmic.sys",
    found["cosmic/sys_socket_example.tl"])
end

--- Examples from several files of one module list by file, then line,
--- whatever order their rows were written in: written by hand, since
--- the build writes them in that order already.
local function test_examples_list_by_file_then_line()
  local db = database({
    { "cosmic.fs", "read", "function", "function Fs.read()", "Reads.", "cosmic/fs.tl", "3",
      "public", "Fs.read" },
  }, {})
  for _, row in ipairs({ { "cosmic/fs_tls_example.tl", "1" }, { "cosmic/fs_example.tl", "5" } }) do
    assert(db:run(
      "INSERT INTO examples (module, name, text, file, line, source) " ..
        "VALUES ('cosmic.fs', 'read', 'A sentinel read.', ?1, ?2, " ..
        "'function Example.read() Fs.read(\"x\") end')",
      { { text = row[1] }, { integer = math.tointeger(tonumber(row[2])) } }))
  end
  assert(db:exec("INSERT INTO examples_fts(examples_fts) VALUES ('rebuild')"))
  local read = assert(Doc.lookup(view({ db }), "Fs.read"))
  local headers: mut {string} = {}
  for _, line in ipairs((assert(Doc.render(view({ db }), support.nth(read, 1))))) do
    if line:match("^  example ") then headers[#headers + 1] = line end
  end
  assert(#headers == 2, table.concat(headers, " | "))
  assert(headers[1] == "  example read (cosmic/fs_example.tl:5):", headers[1])
  assert(headers[2] == "  example read (cosmic/fs_tls_example.tl:1):", headers[2])
  local searched = assert(Doc.lookup(view({ db }), "sentinel"))
  assert(#searched == 2, tostring(#searched))
  assert(support.nth(searched, 1).file == "cosmic/fs_example.tl", support.nth(searched, 1).file)
  assert(support.nth(searched, 2).file == "cosmic/fs_tls_example.tl", support.nth(searched, 2).file)
end

--- FTS5 tokenizes on `_`, so `Hash.hex` and [`Hash.hex_sha256`] share
--- their first two tokens; an example that only ever calls
--- [`Hash.hex_sha256`] must not also match `Hash.hex`.
local function test_examples_do_not_match_a_shorter_symbol_sharing_a_prefix(dir: string)
  local db = built(dir, {
    ["cosmic/hash.tl"] = source(
      "local record Hash",
      "end",
      "",
      "--- Hex encodes a digest.",
      "function Hash.hex(digest: string): string",
      "  return digest",
      "end",
      "",
      "--- The hexadecimal SHA-256 of some bytes.",
      "function Hash.hex_sha256(data: string): string",
      "  return data",
      "end",
      "",
      "return Hash"),
    ["cosmic/hash_example.tl"] = source(
      "local Hash = require(\"cosmic.hash\")",
      "",
      "local record Example",
      "end",
      "",
      "function Example.hex_sha256()",
      "  print(Hash.hex_sha256(\"x\"))",
      "end",
      "",
      "return Example"),
  })
  local hex = assert(Doc.lookup(view({ db }), "Hash.hex"))
  assert(#hex == 1 and support.nth(hex, 1).examples == 0, tostring(support.nth(hex, 1).examples))
  for _, line in ipairs((assert(Doc.render(view({ db }), support.nth(hex, 1))))) do
    assert(not line:match("^  example "),
      "Hash.hex wrongly matched an example for Hash.hex_sha256: " .. line)
  end

  local hex_sha256 = assert(Doc.lookup(view({ db }), "Hash.hex_sha256"))
  assert(#hex_sha256 == 1 and support.nth(hex_sha256, 1).examples == 1)
end

--- A word only a worked example's own code or its own doc comment
--- mentions -- never in [`Fs.read`]'s own doc comment -- still finds
--- [`cosmic.fs`], and renders the matching comment and checked source.
local function test_searches_finds_a_word_only_in_an_example(dir: string)
  local db = built(dir, fs_tree({
    ["cosmic/fs_example.tl"] = fs_example("read", "Reads a digest.",
      "  print(Hash.hex_sha256(Fs.read(\"x\")))"),
  }))
  local found = assert(Doc.lookup(view({ db }), "hex_sha256"))
  local exact = found.exact
  assert(found ~= nil) -- checked: compare_disjoint
  assert(not exact)
  assert(#found == 1 and support.nth(found, 1).module == "cosmic.fs" and
      support.nth(found, 1).symbol == "Example.read",
    tostring(#found))
  local lines = assert(Doc.render(view({ db }), support.nth(found, 1)))
  assert(lines[1] == "cosmic.fs example read (cosmic/fs_example.tl:8)", lines[1])
  assert(table.concat(lines, "\n"):find("Hash.hex_sha256(Fs.read", 1, true) ~= nil)

  local db2 = built(dir, fs_tree({
    ["cosmic/fs_example.tl"] = fs_example("read",
      "Demonstrates reading a config file.", ""),
  }))
  local by_text = assert(Doc.lookup(view({ db2 }), "config"))
  assert(#by_text == 1 and support.nth(by_text, 1).module == "cosmic.fs" and
      support.nth(by_text, 1).symbol == "Example.read",
    tostring(#by_text))
  local text_lines = assert(Doc.render(view({ db2 }), support.nth(by_text, 1)))
  assert(table.concat(text_lines, "\n"):find(
    "Demonstrates reading a config file.", 1, true) ~= nil)
end

--- A documentation comment ranks first, while the matching worked example is
--- also returned under its own identity and rendered only there.
local function test_search_keeps_docs_and_example_identities(dir: string)
  local db = built(dir, fs_tree({
    ["cosmic/fs_example.tl"] = fs_example("read_config", "Reads a whole config file.",
      "  Fs.read(\"config\")"),
  }))
  local found = assert(Doc.lookup(view({ db }), "whole config"))
  assert(#found == 1, "expected one example result")
  assert(support.nth(found, 1).symbol == "Example.read_config", support.nth(found, 1).symbol)
  local rendered = table.concat(assert(Doc.render(view({ db }), support.nth(found, 1))), "\n")
  assert(rendered:find("function Example.read_config()", 1, true) ~= nil, rendered)
end

--- Examples obey the same whole-module project precedence as docs: a
--- project's replacement is shown and the binary's older example is hidden.
local function test_example_search_obeys_module_ownership(dir: string)
  local project = built(dir, fs_tree({
    ["cosmic/fs_example.tl"] = fs_example("new_read", "current sentinel contract", ""),
  }))
  local binary = built(dir, fs_tree({
    ["cosmic/fs_example.tl"] = fs_example("old_read", "legacy sentinel contract", ""),
  }))
  local current = assert(Doc.lookup(view({ project, binary }), "current sentinel"))
  assert(#current == 1)
  assert(table.concat(assert(Doc.render(view({ project, binary }), support.nth(current, 1))), "\n"):
      find("Example.new_read", 1, true) ~= nil)
  assert(#assert(Doc.lookup(view({ project, binary }), "legacy sentinel")) == 0)
end

--- The uses of a symbol, by either name.
local function test_lists_uses(dir: string)
  local db = built(dir, fs_tree())
  local found = assert(Doc.uses(view({ db }), "read"))
  assert(#found == 2 and found[1].from_file == "internal/build/boot.tl", tostring(#found))
  assert(support.nth(found, 1).line == 3, tostring(support.nth(found, 1).line))
  assert(#assert(Doc.uses(view({ db }), "Fs.read")) == 2)
  assert(#assert(Doc.uses(view({ db }), "Fs.write")) == 0)
end

--- A name spelled from a module's record down is a use of the member
--- it ends in, and of nothing else with the same last name: a use is
--- recorded without the module's own record (`write`, [`Writer.write`]).
--- Written by hand: `Writer.add_file` is a use through a typed
--- value, which only a compile finds, in a `cosmic.*` module, which
--- [`internal.build.docs_fixture`] compiles none of.
local function test_a_qualified_name_lists_only_its_own_uses()
  local db = database({}, {
    { "cosmic.fs", "write", "internal.build.boot", "internal/build/boot.tl", "10" },
    { "cosmic.stream", "Writer.write", "internal.build.test", "internal/build/test.tl", "20" },
    { "cosmic.zip", "Writer.add_file", "internal.build.boot", "internal/build/boot.tl", "30" },
  })
  local writer = assert(Doc.uses(view({ db }), "Stream.Writer.write"))
  assert(#writer == 1 and writer[1].module == "cosmic.stream", tostring(#writer))
  local fs = assert(Doc.uses(view({ db }), "Fs.write"))
  assert(#fs == 1 and fs[1].module == "cosmic.fs", tostring(#fs))
  local method = assert(Doc.uses(view({ db }), "Fs:write"))
  assert(#method == 1 and method[1].module == "cosmic.fs", tostring(#method))
  assert(#assert(Doc.uses(view({ db }), "write")) == 2, "a last name finds both")
  -- `Writer` is no module's own record here, so it is a use of the
  -- [`Writer.write`] recorded as such and of no bare `write`.
  assert(#assert(Doc.uses(view({ db }), "Writer.write")) == 1)
  assert(#assert(Doc.uses(view({ db }), "Zip.Writer.add_file")) == 1)
  assert(#assert(Doc.uses(view({ db }), "cosmic.Zip.Writer.add_file")) == 0,
    "one name past the record, and no more")
end

--- A qualifier is the record of the module the use is of: [`Fs.read`] is
--- not a use of another module's `read`, though both are recorded as
--- `read`; the module's last name works too, in either case, and a
--- bare `read` still finds every one.
local function test_a_qualifier_names_the_module_it_is_a_use_of(dir: string)
  local db = built(dir, {
    ["cosmic/fs.tl"] = source(
      "local record Fs",
      "end",
      "--- Reads.",
      "function Fs.read(): string return '' end",
      "return Fs"),
    ["cosmic/csv.tl"] = source(
      "local record Csv",
      "end",
      "--- Reads rows.",
      "function Csv.read(): string return '' end",
      "return Csv"),
    ["app/main.tl"] = source(
      "local Fs = require('cosmic.fs')",
      "local Csv = require('cosmic.csv')",
      "local _ = Fs.read()",
      "local _ = Csv.read()",
      "local _ = Csv.read()"),
  })
  local function modules(query: string): string
    local out: mut {string} = {}
    for _, use in ipairs((assert(Doc.uses(view({ db }), query)))) do
      out[#out + 1] = use.module
    end
    return table.concat(out, ",")
  end
  assert(modules("Fs.read") == "cosmic.fs", modules("Fs.read"))
  assert(modules("fs.read") == "cosmic.fs", modules("fs.read"))
  assert(modules("Csv.read") == "cosmic.csv,cosmic.csv", modules("Csv.read"))
  -- In file and line order, whatever each is a use of.
  assert(modules("read") == "cosmic.fs,cosmic.csv,cosmic.csv", modules("read"))
  assert(modules("Sys.read") == "", modules("Sys.read"))
  -- What `docs` counts is what `uses` lists.
  local found = assert(Doc.lookup(view({ db }), "Csv.read"))
  assert(support.nth(found, 1).uses == 2, tostring(support.nth(found, 1).uses))
end

--- A method on a nested record is found by the name its uses are
--- recorded under (`Box.grow`), and counts them. The use is written by
--- hand: it is through a typed value, which only a compile finds.
local function test_a_nested_record_method_meets_its_uses(dir: string)
  local thing = built(dir, { ["app/thing.tl"] = source(
    "local record Thing",
    "  class Box",
    "    --- Grows the box.",
    "    function grow(self)",
    "    end",
    "",
    "    class Lid",
    "      --- Opens the lid.",
    "      function open(self)",
    "      end",
    "    end",
    "  end",
    "end",
    "",
    "return Thing") })
  local caller = database({}, {
    { "app.thing", "Box.grow", "app.main", "app/main.tl", "3" },
  }, { "app.main" })
  local found = assert(Doc.lookup(view({ thing, caller }), "Box.grow"))
  assert(found.exact and #found == 1, tostring(#found))
  assert(support.nth(found, 1).source_symbol == "Thing.Box:grow", support.nth(found, 1).source_symbol)
  assert(support.nth(found, 1).uses == 1, tostring(support.nth(found, 1).uses))
  -- A method is called with `:`, and found spelled so too.
  for _, query in ipairs({ "Thing.Box:grow", "Box:grow" }) do
    local called = assert(Doc.lookup(view({ thing }), query))
    assert(called.exact and #called == 1, query)
  end
  local lid = assert(Doc.lookup(view({ thing }), "Lid:open"))
  assert(lid.exact and #lid == 1 and support.nth(lid, 1).symbol == "Box.Lid.open", "Lid:open")
  -- `cosmic docs` points at `cosmic uses <source_symbol>`, which must resolve.
  for _, query in ipairs({ "Thing.Box.grow", "Thing.Box:grow", "Box:grow", "grow" }) do
    assert(#assert(Doc.uses(view({ thing, caller }), query)) == 1, query)
  end
  assert(#assert(Doc.uses(view({ thing, caller }), "Lid:grow")) == 0)
end

--- An earlier database owns a module as a whole: symbols removed by the
--- replacement cannot reappear from a later database.
local function test_an_earlier_database_hides_a_module_in_a_later_one(dir: string)
  local project = built(dir, { ["cosmic/fs.tl"] = source(
    "local record Fs",
    "end",
    "",
    "--- The project's own.",
    "function Fs.read(path: string): string",
    "  return path",
    "end",
    "",
    "return Fs") })
  local binary = built(dir, fs_tree())
  local read = assert(Doc.lookup(view({ project, binary }), "read"))
  assert(#read == 1 and support.nth(read, 1).text == "The project's own.", tostring(#read))
  local write = assert(Doc.lookup(view({ project, binary }), "Fs.write"))
  for _, entry in ipairs(write) do
    assert(entry.source_symbol ~= "Fs.write",
      "a removed symbol reappeared from the older module")
  end
end

--- An earlier database owns a module it holds even when the module
--- documents nothing: a later database's symbols and examples of it stay
--- hidden.
local function test_an_undocumented_module_hides_old_docs_and_examples(dir: string)
  local project = built(dir, { ["cosmic/fs.tl"] = source("return {}") })
  local binary = built(dir, fs_tree({
    ["cosmic/fs_example.tl"] = fs_example("read", "legacy example", "  Fs.read(\"x\")"),
  }))
  local layered = view({ project, binary })
  assert(#assert(Doc.lookup(layered, "Fs.read")) == 0)
  assert(#assert(Doc.lookup(layered, "legacy example")) == 0)
end

--- Uses belong to their calling module. Independent callers in later
--- databases survive, while a replaced caller's older positions do not.
local function test_uses_merge_active_calling_modules(dir: string)
  local project = built(dir, { ["app/main.tl"] = source(
    "local Api = require(\"external.api\")",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "Api.call()") })
  local binary = built(dir, {
    ["external/api.tl"] = source(
      "local record Api",
      "end",
      "",
      "--- Calls the API.",
      "function Api.call()",
      "end",
      "",
      "return Api"),
    ["app/main.tl"] = source(
      "local Api = require(\"external.api\")",
      "",
      "",
      "Api.call()"),
    ["lib/helper.tl"] = source(
      "local Api = require(\"external.api\")",
      "",
      "Api.call()"),
  })
  local found = assert(Doc.uses(view({ project, binary }), "Api.call"))
  assert(#found == 2, tostring(#found))
  assert(support.nth(found, 1).from_file == "app/main.tl" and support.nth(found, 1).line == 9,
    support.nth(found, 1).from_file .. ":" .. tostring(support.nth(found, 1).line))
  assert(support.nth(found, 2).from_file == "lib/helper.tl", support.nth(found, 2).from_file)
  local entry = assert(Doc.lookup(view({ project, binary }), "Api.call"))[1]
  assert(entry ~= nil and entry.uses == 2, tostring(entry and entry.uses))
end

--- From outside cosmic's own tree, the binary's database is a public
--- source: it covers the standard library's own modules and
--- nothing behind them -- not the build, not `internal.cosmic.*`, not
--- a test -- and counts only the uses those modules make.
local function test_a_public_source_answers_only_for_the_standard_library(dir: string)
  local db = built(dir, {
    ["cosmic/fs.tl"] = source(
      "--- Files and directories.",
      "",
      "local record Fs",
      "end",
      "",
      "--- The whole of a file.",
      "function Fs.read(path: string): string?, string",
      "  return nil, path",
      "end",
      "",
      "return Fs"),
    ["internal/build/importer.tl"] = source(
      "--- The tree, read by position.",
      "",
      "local record importer",
      "end",
      "",
      "--- The whole of a file, staged.",
      "function importer.read(path: string): string",
      "  return path",
      "end",
      "",
      "return importer"),
    ["internal/cosmic/sqlite.d.tl"] = source(
      "--- SQLite at the Lua boundary.",
      "--- @kind binding",
      "",
      "local record sqlite",
      "  --- A raw read.",
      "  read: function(Statement): string",
      "end",
      "",
      "return sqlite"),
    ["cosmic/coverage_test.tl"] = source(
      "--- Proves coverage.",
      "",
      "--- Reads the whole of a file.",
      "local function test_read()",
      "end"),
    ["internal/build/boot.tl"] = source(
      "local Fs = require(\"cosmic.fs\")",
      "",
      "local text = Fs.read(\"boot\")",
      "return text"),
    ["cosmic/hash.tl"] = source(
      "local Fs = require(\"cosmic.fs\")",
      "",
      "local text = Fs.read(\"hash\")",
      "return text"),
  })

  local everything = assert(docs.view({ db }))
  assert(#assert(Doc.lookup(everything, "read")) == 3)
  assert(#assert(Doc.uses(everything, "read")) == 2)

  -- A module's own row, whose source spelling is empty, is among what
  -- its name matches.
  local own = assert(db:rows("SELECT d.kind FROM docs d WHERE " ..
      symbols.named_where("d"), { { text = "cosmic.fs" } }))
  assert(#own == 1 and own[1]:text(1) == "module", tostring(#own))
  local public = assert(docs.view({ db }, { true }))
  local found = assert(Doc.lookup(public, "read"))
  assert(#found == 1 and support.nth(found, 1).module == "cosmic.fs", tostring(#found))
  assert(support.nth(found, 1).uses == 1, "only the standard library's own use counts: " .. tostring(support.nth(found, 1).uses))
  assert(#assert(Doc.lookup(public, "internal.build.importer")) == 0, "the build is not a public module")
  local searched = assert(Doc.lookup(public, "whole file"))
  assert(#searched == 1 and support.nth(searched, 1).module == "cosmic.fs", tostring(#searched))
  local referring = assert(Doc.uses(public, "Fs.read"))
  assert(#referring == 1 and referring[1].from_module == "cosmic.hash")
  local listed = assert(Doc.render(public, support.nth(assert(Doc.lookup(public, "cosmic.fs")), 1)))
  assert(support.nth(listed, #listed):find("Fs.read", 1, true) ~= nil, listed[#listed])
end

--- Counts use the same public target-and-caller boundary as the listed rows.
--- A binary row aimed at a private build name must not inflate an unrelated
--- project module that happens to own that path.
local function test_public_use_count_matches_list_across_project_collision(dir: string)
  local project = built(dir, { ["internal/build/helper.tl"] = source(
    "local record Helper",
    "end",
    "",
    "--- Runs the project helper.",
    "function Helper.run()",
    "end",
    "",
    "return Helper") })
  local binary = built(dir, { ["cosmic/fs.tl"] = source(
    "local Helper = require(\"internal.build.helper\")",
    "",
    "local record Fs",
    "end",
    "",
    "--- Reads a file.",
    "function Fs.read()",
    "  Helper.run()",
    "end",
    "",
    "return Fs") })
  local layered = assert(docs.view({ project, binary }, { false, true }))
  local entry = support.nth(assert(Doc.lookup(layered, "Helper.run")), 1)
  assert(entry.uses == 0, tostring(entry.uses))
  assert(#assert(Doc.uses(layered, "Helper.run")) == 0)
end

--- A module that is only a declaration -- [`cosmic.sys`], generated from
--- a C header -- is owned through `decls`, and its rows, which carry
--- no line of their own, render without one. Written by hand: which
--- rows carry no line is the header generator's own line map's to say,
--- and this pins how such a row renders, whatever the header holds.
local function test_a_declared_module_is_found_without_a_line()
  local rows: {{string}} = {
    { "cosmic.sys", "syscalls.lstat", "field",
      "lstat: function(path: string): Stat?, string, integer",
      "Describes a path, not a link's target.", "core/syscalls.h", "0" },
  }
  local db = database(rows, {}, {})
  assert(db:exec("INSERT INTO decls (path, source) VALUES ('cosmic.sys', '')"))
  local found = assert(Doc.lookup(view({ db }), "lstat"))
  assert(#found == 1 and support.nth(found, 1).module == "cosmic.sys", tostring(#found))
  local lines = assert(Doc.render(view({ db }), support.nth(found, 1)))
  assert(lines[1] == "cosmic.sys syscalls.lstat (core/syscalls.h)", lines[1])
end

--- A database that copied a declaration without its documentation --
--- an executable's own, which carries every declaration it was built
--- against -- does not hide the database that documents it. Written by
--- hand: that copy is [`internal.build.embed`]'s shape, not the build's.
local function test_an_undocumented_declaration_does_not_hide_a_documented_one()
  local copy = database({}, {}, {})
  assert(copy:exec("INSERT INTO decls (path, source) VALUES ('cosmic.sys', '')"))
  local rows: {{string}} = {
    { "cosmic.sys", "syscalls.lstat", "field", "lstat: function(path: string)",
      "Describes a path.", "core/syscalls.h", "154" },
  }
  local documented = database(rows, {}, {})
  assert(documented:exec("INSERT INTO decls (path, source) VALUES ('cosmic.sys', '')"))
  local found = assert(Doc.lookup(view({ copy, documented }), "lstat"))
  assert(#found == 1 and support.nth(found, 1).line == 154, tostring(#found))
end

--- A project's own o/cosmic.db that is not a database is left out,
--- rather than failing every lookup: help and docs still read from
--- the store's databases, here one of the test's own.
local function test_an_unreadable_own_database_is_left_out(dir: string)
  local store = built(dir, fs_tree())
  assert(Fs.mkdirs(dir .. "/o"))
  assert(Fs.write(dir .. "/o/cosmic.db", "not a database"))
  local before = assert(sys.getcwd())
  assert(sys.chdir(dir))
  local sources = docs.databases({ store })
  assert(sys.chdir(before))
  assert(#sources.handles == 1 and sources.handles[1] == store, tostring(#sources.handles))
  local looked = assert(docs.view(sources.handles, sources.public))
  local found = assert(Doc.lookup(looked, "Fs.read"))
  assert(#found > 0 and found.exact)
end

--- A record's page lists each field with its type and the first
--- sentence of what it says, and an enum's page its values.
local function test_a_record_page_lists_its_fields_and_an_enum_its_values(dir: string)
  local db = built(dir, { ["cosmic/thing.tl"] = source(
    "--- Things.",
    "",
    "local record Thing",
    "  --- What `make` may be told. Every field is optional.",
    "  record Options",
    "    --- How many to make. It defaults to one.",
    "    count: integer",
    "    label: string",
    "  end",
    "  --- The shapes there are.",
    "  enum Shape",
    "    \"round\"",
    "    \"flat\"",
    "  end",
    "end",
    "",
    "function Thing.make(opts?: Thing.Options): Thing.Shape",
    "  return \"round\"",
    "end",
    "",
    "return Thing") })
  local looked = view({ db })
  local options = assert(Doc.lookup(looked, "Thing.Options"))
  local shown = table.concat(assert(Doc.render(looked, support.nth(options, 1))), "\n")
  assert(shown:find("  fields:\n    count: integer -- How many to make.\n    label: string",
    1, true), shown)
  local shape = assert(Doc.lookup(looked, "Thing.Shape"))
  shown = table.concat(assert(Doc.render(looked, support.nth(shape, 1))), "\n")
  assert(shown:find("  values:\n    \"round\"\n    \"flat\"", 1, true), shown)
  local page = assert(Doc.lookup(looked, "cosmic.thing"))
  shown = table.concat(assert(Doc.render(looked, support.nth(page, 1))), "\n")
  assert(shown:find("\n  record Thing.Options\n    count: integer -- How many to make.\n" ..
      "    label: string", 1, true), shown)
end

--- A public source shows none of a module's own: a `local` record and
--- its fields, a `local` function, a `_` field. Another source shows them
--- by name, but a module's listing never does.
local function test_a_public_source_hides_a_modules_own_symbols(dir: string)
  local db = built(dir, { ["cosmic/thing.tl"] = source(
    "--- Things.",
    "",
    "local record Cursor",
    "  at: integer",
    "end",
    "",
    "local record Thing",
    "  record Options",
    "    count: integer",
    "    _cache: string",
    "  end",
    "end",
    "",
    "local function step(cursor: Cursor)",
    "end",
    "",
    "local function walk()",
    "end",
    "",
    "function Thing.walk(): string",
    "  walk()",
    "  return \"\"",
    "end",
    "",
    "function Thing.make(opts?: Thing.Options): string",
    "  step({ at = 1 })",
    "  return \"\"",
    "end",
    "",
    "return Thing") })
  local public = assert(docs.view({ db }, { true }))
  for _, name in ipairs({ "Cursor", "Cursor.at", "step", "Options._cache" }) do
    local found = assert(Doc.lookup(public, name))
    assert(#found == 0 or support.nth(found, 1).source_symbol ~= name, name)
  end
  local options = assert(Doc.lookup(public, "Thing.Options"))
  local shown = table.concat(assert(Doc.render(public, support.nth(options, 1))), "\n")
  assert(shown:find("    count: integer", 1, true) ~= nil and not shown:find("_cache", 1, true), shown)
  local page = assert(Doc.lookup(public, "cosmic.thing"))
  shown = table.concat(assert(Doc.render(public, support.nth(page, 1))), "\n")
  assert(not shown:find("Cursor", 1, true) and not shown:find("_cache", 1, true), shown)
  -- A public function is not hidden by a private one of the same name.
  assert(shown:find("function Thing.walk(): string", 1, true), shown)
  local walked = assert(Doc.lookup(public, "walk"))
  assert(#walked == 1 and support.nth(walked, 1).source_symbol == "Thing.walk", tostring(#walked))

  local own = view({ db })
  assert(#assert(Doc.lookup(own, "Cursor")) == 1)
  assert(#assert(Doc.lookup(own, "step")) == 1)
  page = assert(Doc.lookup(own, "cosmic.thing"))
  shown = table.concat(assert(Doc.render(own, support.nth(page, 1))), "\n")
  assert(not shown:find("Cursor", 1, true), shown)
end

--- A count of one is written in the singular, in a listing and on a
--- symbol's page.
local function test_a_count_of_one_is_singular(dir: string)
  local db = built(dir, {
    ["cosmic/fs.tl"] = source(
      "--- Files.",
      "",
      "local record Fs",
      "end",
      "",
      "--- The whole of a file.",
      "function Fs.read(path: string): string",
      "  return path",
      "end",
      "",
      "return Fs"),
    ["internal/build/boot.tl"] = source(
      "local Fs = require(\"cosmic.fs\")",
      "",
      "local text = Fs.read(\"boot\")",
      "return text"),
  })
  local looked = view({ db })
  local page = assert(Doc.lookup(looked, "cosmic.fs"))
  local text = table.concat(assert(Doc.render(looked, support.nth(page, 1))), "\n")
  assert(text:find("(1 use)", 1, true) ~= nil and not text:find("1 uses", 1, true), text)
  local read = assert(Doc.lookup(looked, "Fs.read"))
  text = table.concat(assert(Doc.render(looked, support.nth(read, 1))), "\n")
  assert(text:find("used in 1 place;", 1, true), text)
end

--- A module page cuts a field's note at a word near 100 characters; the
--- record's own page keeps the sentence.
local function test_a_module_page_truncates_a_long_field_note(dir: string)
  local words = string.rep("word ", 30)
  local db = built(dir, { ["cosmic/thing.tl"] = source(
    "--- Things.",
    "",
    "local record Thing",
    "  record Options",
    "    --- " .. words .. "end.",
    "    count: integer",
    "  end",
    "end",
    "",
    "function Thing.make(opts?: Thing.Options): string",
    "  return \"\"",
    "end",
    "",
    "return Thing") })
  local looked = view({ db })
  local page = assert(Doc.lookup(looked, "cosmic.thing"))
  local shown = table.concat(assert(Doc.render(looked, support.nth(page, 1))), "\n")
  local line = assert(shown:match("\n    (count: integer[^\n]*)"))
  assert(#line < 130 and line:sub(-3) == "…", line)
  assert(not line:find("end.", 1, true), line)
  local options = assert(Doc.lookup(looked, "Thing.Options"))
  shown = table.concat(assert(Doc.render(looked, support.nth(options, 1))), "\n")
  assert(shown:find("word end.", 1, true), shown)
end

--- A worked example is copied out of its file, so its page shows the
--- file's `require` lines the body uses, above the function: `Fs` here,
--- but not `Hash`, which the body never names.
local function test_an_example_shows_the_requires_it_uses(dir: string)
  local db = built(dir, fs_tree({
    ["cosmic/fs_example.tl"] = fs_example("read", "Reads a file back.",
      "  print(Fs.read(\"x\"))"),
  }))
  local looked = view({ db })
  local page = table.concat(assert(Doc.render(looked,
    support.nth(assert(Doc.lookup(looked, "Fs.read")), 1))), "\n")
  local at = assert(page:find("    local Fs = require(\"cosmic.fs\")\n", 1, true), page)
  local body = assert(page:find("    function Example.read()", 1, true), page)
  assert(at < body, page)
  assert(not page:find("cosmic.hash", 1, true), page)
end

--- An example is attached to every symbol it calls, so [`Fs.read`] is
--- called by a `truncate` example too: the one named `read` comes first
--- however the file orders them, and a page shows two, naming the rest.
local function test_examples_rank_by_name_and_are_capped(dir: string)
  local function example(name: string, body: string): string
    return source("--- About " .. name .. ".", "function Example." .. name .. "()",
      body, "end", "")
  end
  local db = built(dir, fs_tree({
    ["cosmic/fs_example.tl"] = source(
      "local Fs = require(\"cosmic.fs\")",
      "",
      "local record Example",
      "end",
      "") ..
      example("truncate", "  Fs.write(\"a\", \"b\")\n  print(Fs.read(\"a\"))\n  print(Fs.read(\"a\"))") ..
      example("copy_tree", "  print(Fs.read(\"a\"))") ..
      example("write", "  print(Fs.read(\"a\"))\n  print(Fs.read(\"a\"))\n  print(Fs.read(\"a\"))") ..
      example("read", "  print(Fs.read(\"a\"))") ..
      "\nreturn Example\n",
  }))
  local looked = view({ db })
  local shown = assert(Doc.render(looked, support.nth(assert(Doc.lookup(looked, "Fs.read")), 1)))
  local headers: mut {string} = {}
  local more = ""
  for _, line in ipairs(shown) do
    if line:match("^  example ") then headers[#headers + 1] = line end
    if line:match("^  %d+ more example") then more = line end
  end
  assert(#headers == 2, table.concat(headers, " | "))
  assert(support.nth(headers, 1):match("^  example read "), headers[1])
  assert(support.nth(headers, 2):match("^  example write "), headers[2])
  assert(more:match("^  2 more examples: "), more)
  assert(more:find("truncate", 1, true) and more:find("copy_tree", 1, true), more)
end

--- A top-level call in an example file, as cosmic/test_example.tl's
--- [`Test.policy`] is, sits outside every example, so the file's first
--- example carries it: the function called has an example, and it
--- shows the call.
local function test_a_top_level_call_is_carried_by_the_first_example(dir: string)
  local db = built(dir, {
    ["cosmic/thing.tl"] = source(
      "--- Things.",
      "",
      "local record Thing",
      "end",
      "",
      "--- Declares something.",
      "function Thing.declare(value: string)",
      "end",
      "",
      "--- Does another thing.",
      "function Thing.other()",
      "end",
      "",
      "return Thing"),
    ["cosmic/thing_example.tl"] = source(
      "local Thing = require(\"cosmic.thing\")",
      "local Fs = require(\"cosmic.fs\")",
      "",
      "Thing.declare{ value = \"x\" }",
      "",
      "local record Example",
      "end",
      "",
      "--- The call at the top.",
      "function Example.first()",
      "  print(Fs)",
      "  Thing.other()",
      "end",
      "",
      "function Example.second()",
      "  print(1)",
      "end",
      "",
      "return Example"),
  })
  local looked = view({ db })
  local page = table.concat(assert(Doc.render(looked,
    support.nth(assert(Doc.lookup(looked, "Thing.declare")), 1))), "\n")
  assert(page:find("example first", 1, true), page)
  assert(page:find("    Thing.declare{ value = \"x\" }\n", 1, true), page)
  assert(page:find("    local Thing = require(\"cosmic.thing\")\n", 1, true), page)
  assert(page:find("    local Fs = require", 1, true), page)
  assert(not page:find("example second", 1, true), page)
  -- Another symbol the same first example shows is not one the call is about.
  local other = table.concat(assert(Doc.render(looked,
    support.nth(assert(Doc.lookup(looked, "Thing.other")), 1))), "\n")
  assert(other:find("example first", 1, true) ~= nil and not other:find("Thing.declare", 1, true), other)
  assert(other:find("local Thing = require", 1, true) and other:find("local Fs = require", 1, true), other)
end

--- A name that only ends in the symbol's is no call of it, and a method
--- is a call through any value: `MyFs.read` does not lead [`Fs.read`]'s
--- page, and `db:exec` counts for [`Sqlite.Handle.exec`].
local function test_example_ranking_reads_whole_names_and_method_calls(dir: string)
  local db = built(dir, fs_tree({
    ["cosmic/fs_example.tl"] = source(
      "local Fs = require(\"cosmic.fs\")",
      "",
      "local record Example",
      "end",
      "",
      "function Example.alpha()",
      "  print(MyFs.read(1))",
      "  print(MyFs.read(2))",
      "end",
      "",
      "function Example.beta()",
      "  print(Fs.read(3))",
      "end",
      "",
      "return Example"),
  }))
  local looked = view({ db })
  local shown = assert(Doc.render(looked, support.nth(assert(Doc.lookup(looked, "Fs.read")), 1)))
  local headers: mut {string} = {}
  for _, line in ipairs(shown) do
    if line:match("^  example ") then headers[#headers + 1] = line end
  end
  assert(headers[1] and support.nth(headers, 1):match("^  example beta "), table.concat(headers, " | "))
end

--- Methods and fields a public type takes from an internal record, by
--- alias (`type Box = raw.Box`) or by extending it, are listed on the
--- public type's page with their notes, and each is found by its own
--- dotted name. A same-module alias (`type Config = Config`) lists the
--- record's fields, and an alias of a class (`type Lid = Lid`) its methods too.
local function test_a_public_type_lists_what_it_takes_from_another(dir: string)
  local db = built(dir, {
    ["internal/cosmic/raw.tl"] = source(
      "--- Raw things.",
      "",
      "local record raw",
      "  --- One box.",
      "  record Box",
      "    --- Grows the box by `n`.",
      "    grow: function(Box, n: integer): boolean",
      "    --- How many things it holds.",
      "    size: integer",
      "    _hidden: integer",
      "  end",
      "  interface Base",
      "    --- The label.",
      "    label: string",
      "  end",
      "end",
      "",
      "return raw"),
    ["cosmic/thing.tl"] = source(
      "--- Things.",
      "",
      "local type raw = require(\"internal.cosmic.raw\")",
      "",
      "local record Config",
      "  --- The depth.",
      "  depth: integer",
      "end",
      "",
      "local class Lid",
      "  --- How tight it is.",
      "  tight: integer",
      "  --- Opens it by `n` turns.",
      "  function open(self, n: integer): boolean",
      "    return n > self.tight",
      "  end",
      "  function _peek(self): integer",
      "    return self.tight",
      "  end",
      "end",
      "",
      "local record Thing",
      "  --- A box.",
      "  type Box = raw.Box",
      "  --- Settings.",
      "  type Config = Config",
      "  --- A lid.",
      "  type Lid = Lid",
      "  --- Named settings.",
      "  record Named is raw.Base",
      "    --- Its own.",
      "    own: string",
      "  end",
      "end",
      "",
      "return Thing"),
  })
  local looked = assert(docs.view({ db }, { true }))
  local function page(query: string): string
    return table.concat(assert(Doc.render(looked, support.nth(assert(Doc.lookup(looked, query)), 1))), "\n")
  end
  local box = page("Thing.Box")
  assert(box:find("  methods:\n    grow(n: integer): boolean -- Grows the box by `n`.", 1, true), box)
  assert(box:find("    size: integer -- How many things it holds.", 1, true), box)
  assert(not box:find("_hidden", 1, true), box)
  local config = page("Thing.Config")
  assert(config:find("  fields:\n    depth: integer -- The depth.", 1, true), config)
  local lid = page("Thing.Lid")
  assert(lid:find("  fields:\n    tight: integer -- How tight it is.\n\n  methods:\n" ..
      "    open(n: integer): boolean -- Opens it by `n` turns.", 1, true), lid)
  assert(not lid:find("_peek", 1, true), lid)
  local open = assert(Doc.lookup(looked, "Thing.Lid.open"))
  assert(#open == 1, tostring(#open))
  local named = page("Thing.Named")
  assert(named:find("    own: string -- Its own.", 1, true), named)
  assert(named:find("  inherited fields:\n    label: string -- The label.", 1, true), named)
  local grow = assert(Doc.lookup(looked, "Thing.Box.grow"))
  assert(#grow == 1 and support.nth(grow, 1).source_symbol == "Thing.Box.grow", tostring(#grow))
  local depth = assert(Doc.lookup(looked, "Thing.Config.depth"))
  assert(#depth == 1 and support.nth(depth, 1).signature == "depth: integer", tostring(#depth))
end

--- The page of an alias lists the types nested in the one it stands for, each with a page of its own under the
--- alias, through an alias of that alias too. It lists the members of that type's bases, each name once, and a
--- generic method of a class among its methods. A method is found by its class and name with a `.`, as a link
--- writes it.
local function test_an_alias_page_lists_nested_types_and_generic_methods(dir: string)
  local db = built(dir, {
    ["cosmic/base.tl"] = source(
      "--- Bases.",
      "local class Box",
      "  --- Its size.",
      "  size: integer",
      "",
      "  --- Each thing, mapped.",
      "  function map<T>(self, by: function(integer): T): T",
      "    return by(self.size)",
      "  end",
      "",
      "  --- Shuts it.",
      "  function shut(self): boolean",
      "    return true",
      "  end",
      "end",
      "",
      "--- An entry of the file's own.",
      "local record Entry",
      "  --- Its stripes.",
      "  zebra: integer",
      "end",
      "",
      "local record Base",
      "  type Box = Box",
      "  --- What closes.",
      "  interface Closing",
      "    --- Closes it.",
      "    close: function(Base.Closing): boolean",
      "    --- Says it, as what closes does.",
      "    say: function(Base.Closing): string",
      "  end",
      "  --- What writes.",
      "  interface Writer is Base.Closing",
      "    --- Writes to it.",
      "    write: function(Base.Writer, text: string): boolean",
      "    --- Says it, as what writes does.",
      "    say: function(Base.Writer): string",
      "  end",
      "  --- What does both, with a base of its base named again.",
      "  interface Both is Base.Writer, Base.Closing end",
      "  --- What does both, its bases on lines of their own.",
      "  interface Split is",
      "    Base.Writer, -- The first.",
      "    Base.Closing",
      "  end",
      "  --- What writes, with a member on its line.",
      "  interface Line is Base.Writer width: integer end",
      "  --- What holds words.",
      "  record List is",
      "    {string}",
      "    count: integer",
      "  end",
      "  --- One entry.",
      "  record Entry",
      "    --- Its path.",
      "    path: string",
      "    --- Its mark.",
      "    record Mark",
      "      --- How deep the mark is.",
      "      depth: integer",
      "    end",
      "  end",
      "end",
      "",
      "--- The stripes of an entry of the file's own.",
      "function Base.own(): integer",
      "  local entry: Entry = { zebra = 1 }",
      "  return entry.zebra",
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
      "  --- A writer, as the base has it.",
      "  type Out = B.Writer",
      "end",
      "",
      "return User"),
    ["cosmic/third.tl"] = source(
      "--- Thirds.",
      "local type U = require(\"cosmic.user\")",
      "",
      "local record Third",
      "  --- The user's entry.",
      "  type Entry = U.Entry",
      "end",
      "",
      "return Third"),
  })
  local looked = assert(docs.view({ db }, { true }))
  local function page(query: string): string
    local found = assert(Doc.lookup(looked, query))
    assert(found.exact and #found == 1, query .. ": " .. tostring(#found))
    return table.concat(assert(Doc.render(looked, support.nth(found, 1))), "\n")
  end
  for _, owner in ipairs({ "User", "Third" }) do
    local entry = page(owner .. ".Entry")
    assert(entry:find("  types:\n    record Mark -- Its mark.", 1, true) and not entry:find("zebra", 1, true), entry)
    local mark = page(owner .. ".Entry.Mark")
    assert(mark:find("cosmic." .. owner:lower() .. " " .. owner .. ".Entry.Mark ", 1, true) == 1 and
        mark:find("  fields:\n    depth: integer -- How deep the mark is.", 1, true) ~= nil, mark)
    local depth = page(owner .. ".Entry.Mark.depth")
    assert(depth:find("How deep the mark is.", 1, true), depth)
  end
  -- An alias takes the members of the type's bases too, the nearest of a name.
  local out = page("User.Out")
  assert(out:find("  fields:\n    write: function(Base.Writer, text: string): boolean -- Writes to it.\n" ..
      "    say: function(Base.Writer): string -- Says it, as what writes does.\n" ..
      "    close: function(Base.Closing): boolean -- Closes it.", 1, true), out)
  assert(not out:find("as what closes does", 1, true), out)
  assert(page("User.Out.close"):find("Closes it.", 1, true), page("User.Out.close"))
  assert(page("User.Out.say"):find("as what writes does", 1, true), page("User.Out.say"))
  -- Of several bases that hand one name, the first does, to the page and to the member's own.
  local both = page("Base.Both")
  local _, closes = both:gsub("Closes it%.", "")
  assert(closes == 1 and not both:find("as what closes does", 1, true), both)
  assert(both:find("as what writes does", 1, true), both)
  assert(page("Base.Both.close"):find("Closes it.", 1, true), page("Base.Both.close"))
  assert(page("Base.Both.say"):find("as what writes does", 1, true), page("Base.Both.say"))
  -- The base list ends where the source ends it, on whatever line.
  local split = page("Base.Split")
  assert(split:find("interface Split is Base.Writer, Base.Closing\n", 1, true), split)
  assert(split:find("Closes it.", 1, true) and split:find("as what writes does", 1, true), split)
  assert(page("Base.Split.close"):find("Closes it.", 1, true), page("Base.Split.close"))
  local line = page("Base.Line")
  assert(line:find("interface Line is Base.Writer\n", 1, true) and
      line:find("Closes it.", 1, true), line)
  local list = page("Base.List")
  assert(list:find("record List is {string}\n", 1, true), list)
  local box = page("Base.Box")
  assert(box:find("  methods:\n    map<T>(by: function(integer): T): T -- Each thing, mapped.\n    shut(): boolean -- Shuts it.",
    1, true), box)
  assert(page("Box.shut") == page("Box:shut"), page("Box.shut"))
end

--- A type of one public module aliased or extended in another, under
--- whatever name that module binds its module to (`B`, not `Base`), as
--- `type Entry = B.Entry` and `record Item is B.Entry`: the page lists
--- what it takes, each member is found by its own dotted name once, an
--- alias of that alias in a third module follows on, and a cycle of
--- aliases across modules names nothing. A type the module declares
--- under the bound name, in a record enclosing the reference, hides the
--- bound module there.
local function test_a_type_takes_members_through_a_required_module(dir: string)
  local db = built(dir, {
    ["cosmic/base.tl"] = source(
      "--- Bases.",
      "local record Base",
      "  --- One entry.",
      "  interface Entry",
      "    --- Its path.",
      "    path: string",
      "    --- Its body.",
      "    open: function(Entry): string",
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
      "    --- Its size.",
      "    size: integer",
      "  end",
      "end",
      "",
      "return User"),
    ["cosmic/shadow.tl"] = source(
      "--- Shadows.",
      "local B = require(\"cosmic.base\")",
      "",
      "local record Shadow",
      "  --- Its own B.",
      "  record B",
      "    --- Its own entry.",
      "    record Entry",
      "      --- Its mark.",
      "      mark: integer",
      "    end",
      "  end",
      "  --- The nested B's entry.",
      "  type Entry = B.Entry",
      "end",
      "",
      "return Shadow"),
    ["cosmic/third.tl"] = source(
      "--- Thirds.",
      "local type U = require(\"cosmic.user\")",
      "",
      "local record Third",
      "  --- The user's entry.",
      "  type Entry = U.Entry",
      "end",
      "",
      "return Third"),
    ["cosmic/loop_a.tl"] = source(
      "--- One side.",
      "local LB = require(\"cosmic.loop_b\")",
      "",
      "local record LoopA",
      "  --- The other side's.",
      "  type A = LB.B",
      "end",
      "",
      "return LoopA"),
    ["cosmic/loop_b.tl"] = source(
      "--- The other side.",
      "local LA = require(\"cosmic.loop_a\")",
      "",
      "local record LoopB",
      "  --- The first side's.",
      "  type B = LA.A",
      "end",
      "",
      "return LoopB"),
  })
  local looked = assert(docs.view({ db }, { true }))
  local function page(query: string): string
    return table.concat(assert(Doc.render(looked, support.nth(assert(Doc.lookup(looked, query)), 1))), "\n")
  end
  local entry = page("User.Entry")
  assert(entry:find("  fields:\n    path: string -- Its path.", 1, true), entry)
  assert(entry:find("  methods:\n    open(): string -- Its body.", 1, true), entry)
  local item = page("User.Item")
  assert(item:find("    size: integer -- Its size.", 1, true), item)
  assert(item:find("  inherited fields:\n    path: string -- Its path.", 1, true), item)
  local function found(query: string): string
    local rows = assert(Doc.lookup(looked, query))
    local out: mut {string} = {}
    if not rows.exact then return "" end
    for _, row in ipairs(rows) do
      out[#out + 1] = row.module .. " " .. row.source_symbol .. " " .. row.signature
    end
    return table.concat(out, " | ")
  end
  assert(found("User.Entry.path") == "cosmic.user User.Entry.path path: string",
    found("User.Entry.path"))
  assert(found("User.Item.path") == "cosmic.user User.Item.path path: string",
    found("User.Item.path"))
  assert(found("Third.Entry.open") == "cosmic.third Third.Entry.open open: function(Entry): string",
    found("Third.Entry.open"))
  assert(found("LoopA.A.path") == "", found("LoopA.A.path"))
  assert(found("Shadow.Entry.mark") == "cosmic.shadow Shadow.Entry.mark mark: integer",
    found("Shadow.Entry.mark"))
  -- Base.Entry.path, which is found by its last names, is not Shadow's.
  assert(not found("Shadow.Entry.path"):find("cosmic.shadow", 1, true),
    found("Shadow.Entry.path"))
end

--- A base with type arguments, one listed after an array part, and an alias of a type with arguments hand on what the
--- type itself declares.
local function test_a_type_takes_members_from_a_base_with_type_arguments(dir: string)
  local db = built(dir, {
    ["cosmic/hold.tl"] = source(
      "--- Holds.",
      "local record Hold",
      "  --- Something that holds a value.",
      "  interface Holds<T>",
      "    --- What it holds.",
      "    held: T",
      "    --- Takes the value out.",
      "    take: function(self: Holds<T>, wait: integer): T",
      "  end",
      "  --- Two values.",
      "  interface Pair<A, B>",
      "    --- The second.",
      "    second: B",
      "  end",
      "end",
      "",
      "return Hold"),
    ["cosmic/user.tl"] = source(
      "--- Users.",
      "local Hold = require(\"cosmic.hold\")",
      "",
      "local record User",
      "  --- One of its own module.",
      "  interface Near<T is string>",
      "    --- How near.",
      "    near: integer",
      "  end",
      "  --- A string, held.",
      "  interface G is Hold.Holds<string>",
      "  end",
      "  --- Nested arguments, and a base after them.",
      "  interface Both<T is string> is Hold.Pair<Hold.Holds<string>, integer>, Near<string>",
      "  end",
      "  --- A list that holds a string.",
      "  record List is {string}, Hold.Holds<string>",
      "  end",
      "  --- The type under another name.",
      "  type Alias = Hold.Holds<string>",
      "end",
      "",
      "return User"),
  })
  local looked = assert(docs.view({ db }, { true }))
  local function page(query: string): string
    return table.concat(assert(Doc.render(looked, support.nth(assert(Doc.lookup(looked, query)), 1))), "\n")
  end
  for _, name in ipairs({ "User.G", "User.List" }) do
    local shown = page(name)
    assert(shown:find("  inherited fields:\n    held: T -- What it holds.", 1, true), shown)
    assert(shown:find("  inherited methods:\n    take(wait: integer): T -- Takes the value out.", 1, true), shown)
  end
  local alias = page("User.Alias")
  assert(alias:find("  fields:\n    held: T -- What it holds.", 1, true), alias)
  local both = page("User.Both")
  assert(both:find("    second: B -- The second.", 1, true) and both:find("    near: integer -- How near.", 1, true), both)
  assert(#assert(Doc.lookup(looked, "User.G.held")) == 1)
  -- What a public declaration names is found in SQL by the same rule.
  local rows = assert(db:rows("SELECT d.source_symbol FROM docs d WHERE d.module = 'cosmic.hold' AND d.id IN (" ..
      symbols.named_types("main.", "p.module = 'cosmic.user'") .. ") ORDER BY d.id"))
  local named: mut {string} = {}
  for _, row in ipairs(rows) do
    named[#named + 1] = row:text(1)
  end
  assert(table.concat(named, " ") == "Hold.Holds Hold.Holds.held Hold.Holds.take Hold.Pair Hold.Pair.second",
    table.concat(named, " "))
end

--- Each member of a type written on one line is shown as it is declared, not as the line.
local function test_a_type_on_one_line_shows_each_member_alone(dir: string)
  local db = built(dir, {
    ["cosmic/line.tl"] = source(
      "--- Lines.",
      "local record Line",
      "  --- A place.",
      "  record Point x: integer mut y?: integer end",
      "  --- What names it.",
      "  record Names type P = Line.Point end",
      "  --- A list, wrapped.",
      "  type Points = {",
      "    Line.Point -- one of them",
      "  }",
      "  interface Base plain: string end",
      "  record Outer interface In is Line.Base end end",
      "end",
      "",
      "return Line"),
  })
  local rows = assert(db:rows("SELECT symbol, signature FROM docs WHERE module = 'cosmic.line' AND symbol GLOB '[NP]*' ORDER BY id"))
  local found: mut {string} = {}
  for _, row in ipairs(rows) do
    found[#found + 1] = row:text(1) .. " = " .. row:text(2)
  end
  local want = {
    "Point = record Point x: integer mut y?: integer end",
    "Point.x = x: integer",
    "Point.y = mut y?: integer",
    "Names = record Names type P = Line.Point end",
    "Names.P = type P = Line.Point",
    "Points = type Points = { Line.Point }",
  }
  assert(table.concat(found, "\n") == table.concat(want, "\n"), table.concat(found, "\n"))
  local looked = assert(docs.view({ db }, { true }))
  local page = table.concat(assert(Doc.render(looked, support.nth(assert(Doc.lookup(looked, "Names.P")), 1))), "\n")
  assert(page:find("    x: integer", 1, true), page)
  -- The base is the nested type's, not the outer record's.
  page = table.concat(assert(Doc.render(looked, support.nth(assert(Doc.lookup(looked, "Line.Outer")), 1))), "\n")
  assert(not page:find("plain", 1, true), page)
  page = table.concat(assert(Doc.render(looked, support.nth(assert(Doc.lookup(looked, "Outer.In")), 1))), "\n")
  assert(page:find("plain", 1, true), page)
end

--- A public source covers the modules its database records as public
--- and no other, whatever they are named: a module of the library's
--- namespace it does not record is not listed or found, and one of a
--- project's that it does record is, as a program's database holds its
--- project's.
local function test_a_public_source_answers_for_what_its_database_records(_: string)
  local db = database({
    { "cosmic.fs", "", "module", "", "Files.", "cosmic/fs.tl", "1" },
    { "cosmic.hidden", "", "module", "", "Unrecorded concealment.", "cosmic/hidden.tl", "1" },
    { "cosmic.hidden", "Hidden.veil", "function", "function Hidden.veil()", "Draws the veil.", "cosmic/hidden.tl", "3" },
    { "greet", "", "module", "", "Greetings.", "greet.tl", "1" },
    { "greet", "Greet.hello", "function", "function Greet.hello()", "Says a salutation.", "greet.tl", "3" },
  }, {}, nil, { "cosmic.fs", "greet" })
  local public = assert(docs.view({ db }, { true }))
  local listed: mut {string} = {}
  for _, summary in ipairs((assert(Doc.index(public)))) do
    listed[#listed + 1] = summary.module
  end
  assert(table.concat(listed, " ") == "cosmic.fs greet", table.concat(listed, " "))
  assert(#assert(Doc.lookup(public, "veil")) == 0, "a module the database does not record answers")
  assert(#assert(Doc.lookup(public, "cosmic.hidden")) == 0, "a module the database does not record is found by name")
  assert(#assert(Doc.lookup(public, "hidden")) == 0, "a module the database does not record is found by its last name")
  local found = assert(Doc.lookup(public, "salutation"))
  assert(#found == 1 and support.nth(found, 1).source_symbol == "Greet.hello", tostring(#found))
  -- Read as the tree's own, the same database covers everything.
  local own = assert(docs.view({ db }))
  assert(#assert(Doc.lookup(own, "veil")) == 1)
end

--- A project's own public modules are not the standard library's. In a
--- project with a module named for a verb, `cosmic docs sql` still shows
--- the verb first, and `cosmic docs cosmic` lists the library alone.
local function test_a_project_s_public_module_is_not_the_library_s(dir: string)
  local project = database({
    { "app.sql", "", "module", "", "The project's queries.", "app/sql.tl", "1" },
  }, {}, nil, { "app.sql" })
  local binary = built(dir, {
    ["cmd/cosmic/help/sql.tl"] = source("--- Runs SQL.", "--- @public", "", "local command = { about = \"x\" }", "", "return command"),
    ["cosmic/fs.tl"] = source("--- Files.", "", "local record Fs", "end", "", "return Fs"),
  })
  local seen = assert(docs.view({ project, binary }, { false, true }))
  local found = assert(Doc.lookup(seen, "sql"))
  local got: mut {string} = {}
  for _, entry in ipairs(found) do
    got[#got + 1] = entry.module .. "|" .. entry.symbol .. "|" .. entry.source_symbol
  end
  assert(support.nth(found, 1).module == "cmd.cosmic.help.sql", "the verb comes first: " .. table.concat(got, ", "))
  assert(found.verb == nil, "a project's module of a verb's name stands in for the verb")
  local library = assert(Doc.answer(seen, { "cosmic" }))
  local text = table.concat(library.lines, "\n")
  assert(library.said == "1 module", library.said)
  assert(text:find("cosmic.fs", 1, true) ~= nil and text:find("The project's queries", 1, true) == nil, text)
end

--- With no words a project's own modules come first, whatever their names, then the standard library's. The help pages
--- of the `cosmic` verbs, which a binary carries as public, are not listed; cosmic's own tree lists them.
local function test_a_project_lists_its_own_modules_then_the_library(dir: string)
  local project = database({
    { "zebra", "", "module", "", "Stripes.", "zebra.tl", "1" },
    { "app.main", "", "module", "", "The program.", "app/main.tl", "1" },
  }, {})
  local binary = built(dir, {
    ["cmd/cosmic/help/sql.tl"] = source("--- Runs SQL.", "--- @public", "", "local command = { about = \"x\" }", "", "return command"),
    ["cosmic/fs.tl"] = source("--- Files.", "", "local record Fs", "end", "", "return Fs"),
  })
  local function listed(seen: Doc.View): string
    local names: mut {string} = {}
    for _, line in ipairs(assert(Doc.answer(seen, {})).lines) do
      if line == "" then break end
      names[#names + 1] = line:match("^%S+")!
    end
    local brief: mut {string} = {}
    for _, line in ipairs(assert(Doc.brief(seen, {})).lines) do
      brief[#brief + 1] = line:match("^%S+")!
    end
    local all = table.concat(names, " ")
    assert(table.concat(brief, " ") == all, table.concat(brief, " "))
    return all
  end
  local outside = listed((assert(docs.view({ project, binary }, { false, true }))))
  assert(outside == "app.main zebra cosmic.fs", outside)
  local own = listed(view({ binary }))
  assert(own == "cmd.cosmic.help.sql cosmic.fs", own)
end

--- A guide that opens with front matter is a file for another program, so its page is the text as written, alone, to be
--- kept in a file. The list of modules shows its description.
local function test_a_guide_with_front_matter_is_printed_as_written(_: string)
  local page = "---\nname: cosmic\ndescription: >\n  Writes\n  programs. Use it for Teal.\n---\n\n# cosmic\n\nRead `Fs`.\n\n    code"
  local db = database({
    { "doc.guides.skill", "", "module", "", page, "doc/guides/skill.md", "1" },
    { "doc.guides.other", "", "module", "", "A guide.", "doc/guides/other.md", "1" },
  }, {}, {})
  local public = assert(docs.view({ db }, { true }))
  local shown = assert(Doc.answer(public, { "skill" }))
  assert(shown.found and table.concat(shown.lines, "\n") == page .. "\n", table.concat(shown.lines, "\n"))
  local other = assert(Doc.answer(public, { "other" }))
  assert(assert(other.lines[1]) == "doc.guides.other (doc/guides/other.md)", other.lines[1])
  for _, summary in ipairs(assert(Doc.index(public))) do
    assert(summary.text == (if summary.module == "doc.guides.skill" then "Writes programs." else "A guide." end),
      summary.text)
  end
end

--- Front matter that is refused is not shown as prose: the list says why, for its writer to see.
local function test_a_guide_with_refused_front_matter_says_why(_: string)
  local page = "---\nname: x\ndescription: Use it: now.\n---\n\n# x\n"
  local db = database({ { "doc.guides.skill", "", "module", "", page, "doc/guides/skill.md", "1" } }, {}, {})
  local public = assert(docs.view({ db }, { true }))
  local summary = assert(assert(Doc.index(public))[1])
  assert(summary.text:find("^yaml: line 3, column 20: ") ~= nil, summary.text)
end

--- A binary carries a user guide as its own doc row, with no module
--- row beside it. A public source lists it with the guide's first
--- sentence, finds it by its bare name, and shows the whole prose; a
--- guide under `doc/guides/internal/` is not there.
local function test_a_public_source_lists_and_finds_a_user_guide(_: string)
  local db = database({
    { "cosmic.fs", "", "module", "", "Files.", "cosmic/fs.tl", "1" },
    { "doc.guides.quickstart", "", "module", "",
      "A tour of the library. It shows each module.\n\n## first step\n\nDo this.",
      "doc/guides/quickstart.md", "1" },
    { "doc.guides.internal.portable-runtime", "", "module", "", "How it is built.",
      "doc/guides/internal/portable-runtime.md", "1" },
    { "doc.guides.newcomer", "", "module", "", "A guide no list names.", "doc/guides/newcomer.md", "1" },
  }, {}, { "cosmic.fs" })
  local public = assert(docs.view({ db }, { true }))
  local listed: mut {string} = {}
  for _, summary in ipairs((assert(Doc.index(public)))) do
    listed[#listed + 1] = summary.module .. "|" .. summary.text
  end
  -- Position alone makes a guide public: `newcomer` is named nowhere.
  assert(table.concat(listed, "\n") == "cosmic.fs|Files.\n" ..
      "doc.guides.newcomer|A guide no list names.\n" ..
      "doc.guides.quickstart|A tour of the library.", table.concat(listed, "\n"))
  local found = assert(Doc.lookup(public, "quickstart"))
  assert(#found == 1 and support.nth(found, 1).module == "doc.guides.quickstart", tostring(#found))
  local lines = table.concat(assert(Doc.render(public, support.nth(found, 1))), "\n")
  assert(lines:find("## first step", 1, true) ~= nil, lines)
  assert(#assert(Doc.lookup(public, "portable-runtime")) == 0, "an internal guide is public")
  local tree = assert(docs.view({ db }, { false }))
  local hyphened = assert(Doc.lookup(tree, "portable-runtime"))
  assert(hyphened.exact and #hyphened == 1 and
      support.nth(hyphened, 1).module == "doc.guides.internal.portable-runtime", tostring(#hyphened))
end

--- A guide whose name has a hyphen is found by that name, as any module is by its last.
local function test_a_guide_with_a_hyphen_in_its_name_is_found_by_it(_: string)
  local db = database({
    { "cosmic.fs", "", "module", "", "Files, on the command line.", "cosmic/fs.tl", "1" },
    { "doc.guides.command-line", "", "module", "", "Options and verbs.", "doc/guides/command-line.md", "1" },
  }, {}, { "cosmic.fs" })
  for _, public in ipairs({ true, false }) do
    local looked = assert(docs.view({ db }, { public }))
    local found = assert(Doc.lookup(looked, "command-line"))
    assert(found.exact and #found == 1 and support.nth(found, 1).module == "doc.guides.command-line", tostring(#found))
    local exact = assert(Doc.exact(looked, "command-line"))
    assert(#exact == 1 and support.nth(exact, 1).module == "doc.guides.command-line", tostring(#exact))
  end
end

--- What each database covers is read by a lookup of each declaration in the docs, not by a scan of the docs.
local function test_the_modules_a_view_owns_are_read_without_a_scan_of_the_docs(_: string)
  local db = database({ { "cosmic.fs", "", "module", "", "Files.", "cosmic/fs.tl", "1" } }, {}, { "cosmic.fs" })
  local steps = assert(db:rows("EXPLAIN QUERY PLAN " .. symbols.owned_modules("")))
  for _, row in ipairs(steps) do
    local step = row:text(row:count())
    assert(step:find("SCAN docs", 1, true) == nil and step:find("SCAN d ", 1, true) == nil, step)
  end
end

--- The helpers an example carries show between its requires and its
--- function, on the page of a symbol it calls and on another's, and only
--- the function counts toward "the shorter" in the ranking.
local function test_an_example_page_shows_its_helpers_above_the_function(dir: string)
  local db = built(dir, fs_tree({
    ["cosmic/fs_example.tl"] = source(
      "local Fs = require(\"cosmic.fs\")",
      "",
      "local record Example",
      "end",
      "",
      "local function path(): string",
      "  return \"x\"",
      "end",
      "",
      "--- Reads a file back.",
      "function Example.read()",
      "  print(Fs.read(path()))",
      "end",
      "",
      "return Example"),
  }))
  local looked = view({ db })
  local page = table.concat(assert(Doc.render(looked,
    support.nth(assert(Doc.lookup(looked, "Fs.read")), 1))), "\n")
  assert(page:find('    local Fs = require("cosmic.fs")\n\n    local function path(): string\n' ..
      '      return "x"\n    end\n\n    function Example.read()', 1, true), page)
end

--- With a top-level call also carried, a page of a symbol the call is
--- not about keeps the helpers and drops the call.
local function test_helpers_stay_when_the_calls_are_dropped(dir: string)
  local db = built(dir, {
    ["cosmic/thing.tl"] = source(
      "--- Things.",
      "",
      "local record Thing",
      "end",
      "",
      "--- Declares something.",
      "function Thing.declare(value: string)",
      "end",
      "",
      "--- Does another thing.",
      "function Thing.other()",
      "end",
      "",
      "return Thing"),
    ["cosmic/thing_example.tl"] = source(
      "local Thing = require(\"cosmic.thing\")",
      "",
      "Thing.declare{ value = \"x\" }",
      "",
      "local record Example",
      "end",
      "",
      "local function again()",
      "  Thing.other()",
      "end",
      "",
      "--- The call at the top.",
      "function Example.first()",
      "  again()",
      "end",
      "",
      "return Example"),
  })
  local looked = view({ db })
  local other = table.concat(assert(Doc.render(looked,
    support.nth(assert(Doc.lookup(looked, "Thing.other")), 1))), "\n")
  assert(not other:find("Thing.declare", 1, true), other)
  assert(other:find('    local Thing = require("cosmic.thing")\n\n    local function again()', 1, true), other)
end

--- What a lookup finds, an entry to a line, in order.
local function listed(found: Doc.Lookup): string
  local lines: mut {string} = { tostring(found.exact) }
  for _, entry in ipairs(found) do
    lines[#lines + 1] = entry.module .. " " .. entry.symbol .. " " .. entry.source_symbol ..
      " " .. entry.kind .. " " .. tostring(entry.uses)
  end
  return table.concat(lines, "\n")
end

--- A lookup finds the same rows through the indexes of `docs` as with
--- none, as in a database written before they existed, a public view's
--- hiding of a module's `local` declarations included; and finding a
--- name reads its candidates through the index of last names. A local
--- declaration hides only its own module's symbols (cosmic.box's `Fs`
--- leaves [`Fs.read`] shown), and a module's own name finds its page.
local function test_a_lookup_answers_alike_with_the_indexes_or_without(dir: string)
  local db = built(dir, fs_tree({
    ["cosmic/box.tl"] = source(
      "local class Box",
      "  --- Makes it larger.",
      "  function grow(self, by: integer)",
      "  end",
      "end",
      "",
      "--- Reads it, privately.",
      "local function read(): string",
      "  return \"\"",
      "end",
      "",
      "--- Named as another module's record is.",
      "local function Fs(): string",
      "  return \"\"",
      "end",
      "",
      "--- Reads it.",
      "function Box.read(): string",
      "  return read() .. Fs()",
      "end",
      "",
      "return Box"),
  }))
  local plan = assert(db:rows("EXPLAIN QUERY PLAN SELECT d.symbol FROM docs d WHERE " ..
      symbols.named_where("d"), { { text = "grow" } }))
  local steps: mut {string} = {}
  for _, row in ipairs(plan) do
    steps[#steps + 1] = row:text(row:count())
  end
  assert(table.concat(steps, "\n"):find("docs_by_last_name", 1, true) ~= nil,
    table.concat(steps, "\n"))
  local queries = { "read", "Fs.read", "grow", "Box.grow", "Box:grow", "cosmic.fs", "fs", "box",
    "cosmic.box", "write", "Box", "nothing" }
  local function every(public: boolean): {string}
    local out: mut {string} = {}
    local looked = assert(docs.view({ db }, { public }))
    for _, query in ipairs(queries) do
      local found, trouble = Doc.lookup(looked, query)
      out[#out + 1] = query .. ": " .. (if found ~= nil then listed(found) else "nil " .. tostring(trouble) end)
    end
    return out
  end
  local public = assert(docs.view({ db }, { true }))
  local read = assert(Doc.lookup(public, "Fs.read"))
  assert(read.exact and #read == 1 and support.nth(read, 1).module == "cosmic.fs", listed(read))
  local page = assert(Doc.lookup(public, "cosmic.fs"))
  assert(page.exact and #page == 1 and support.nth(page, 1).kind == "module", listed(page))
  local indexed_public, indexed_private = every(true), every(false)
  local names = assert(db:rows(
    "SELECT name FROM sqlite_schema WHERE type = 'index' AND tbl_name = 'docs' AND sql IS NOT NULL"))
  local present: mut {string: boolean} = {}
  for _, row in ipairs(names) do
    present[row:text(1)] = true
  end
  assert(present["docs_by_last_name"] == true and present[symbols.local_index] == true, table.concat(
    (function(): {string}
      local all: mut {string} = {}
      for name in pairs(present) do
        all[#all + 1] = name
      end
      return all
    end)(), " "))
  -- The fixture's handle is read-only; a writable one on its file drops
  -- them, which the read-only handle reads on its next query.
  local files = assert(Fs.list(dir))
  local path: string? = nil
  for _, name in ipairs(files) do
    if name:match("^cosmic%-%d+%.db$") then path = dir .. "/" .. name end
  end
  local writable = assert(Sqlite.open(assert(path), { writable = true }))
  for _, row in ipairs(names) do
    assert(writable:exec("DROP INDEX " .. row:text(1)))
  end
  assert(writable:close())
  local plain_public, plain_private = every(true), every(false)
  for index, line in ipairs(indexed_public) do
    assert(line == plain_public[index], line .. "\n--\n" .. support.nth(plain_public, index))
    assert(indexed_private[index] == plain_private[index], indexed_private[index])
  end
end

--- A project's own projection is read only where the code that wrote
--- it, its writer and its compiler ([`writer.other_code`]), is this
--- tool's: one either of another tool's wrote is left out, as one that
--- cannot be read is, and the store's databases are read alone.
local function test_a_projection_other_code_wrote_is_left_out(dir: string)
  local store = built(dir, fs_tree())
  local directory = dir .. "/build"
  assert(Fs.mkdirs(directory))
  local projection = assert(schema.hold(assert(Sqlite.open(directory .. "/cosmic.db", { writable = true }))))
  -- What this process names its writer: the one it carries, or,
  -- carrying no boot hash, the tree's, which the projection records.
  local boot_hash = Store.meta("boot_hash")
  local own_writer = "the tree's writer"
  if boot_hash ~= nil then own_writer = Store.meta("writer") or ("boot " .. boot_hash) end
  assert(projection:run(
    "INSERT INTO meta (key, value) VALUES ('written_by', ?1), ('writer', ?1), ('compiled_by', ?2)",
    { { text = own_writer }, { text = rebuild.compiled_by() } }))
  local known: docs.Known = { directory = directory, own_tree = false }
  local function read(): integer
    local sources = docs.databases({ store }, dir, known)
    for _, opened in ipairs(sources.opened) do
      assert(opened:close())
    end
    return #sources.handles
  end
  assert(read() == 2, "a projection this tool's code wrote is left out")
  for _, key in ipairs({ "written_by", "compiled_by" }) do
    assert(projection:run("UPDATE meta SET value = 'another ' || value WHERE key = ?1",
      { { text = key } }))
    assert(read() == 1, "a projection whose " .. key .. " is another tool's is read")
    assert(projection:run("UPDATE meta SET value = substr(value, 9) WHERE key = ?1",
      { { text = key } }))
  end
  assert(read() == 2, "a projection this tool's code wrote is left out")
  assert(projection:close())
end

--- A single word names a topic: the module whose prose says it comes before
--- a member that only mentions it in passing (`db: Sqlite.Handle` is the
--- parameter of each function that takes one), though the member's prose is
--- shorter. `docs Db` shows the module about databases first.
local function test_a_module_whose_prose_says_the_word_beats_members_that_take_its_handle()
  local db = database({
    { "cosmic.vector", "Vector.load", "function", "function Vector.load(db: Sqlite.Handle, name: string): Vector?",
      "Loads one vector by name from the `db`.", "cosmic/vector.tl", "10" },
    { "cosmic.session", "Session.store", "function", "function Session.store(db: Sqlite.Handle): Session",
      "Keeps sessions in a db.", "cosmic/session.tl", "20" },
    { "cosmic.sqlite", "", "module", "",
      "SQLite, typed: an embedded database, a `db` in one file or in memory, with no server to run.",
      "cosmic/sqlite.tl", "1" },
    { "cosmic.sqlite", "Sqlite.Handle", "type", "type Handle = raw.Handle", "An open database.",
      "cosmic/sqlite.tl", "5" },
  }, {})
  local found = assert(Doc.lookup(view({ db }), "Db"))
  local first = assert(found[1])
  assert(first.module == "cosmic.sqlite" and first.symbol == "", first.module .. " " .. first.symbol)
  assert(db:close())
end

--- A module leads a one-word search only when the word is in its name or
--- the first paragraph of its documentation: one that mentions the word
--- further down is not about it. `docs transaction` keeps the function
--- that runs one ahead of the modules that only describe one in passing.
local function test_a_module_that_mentions_the_word_late_does_not_lead_the_member_named_for_it()
  local db = database({
    { "cosmic.sqlite", "", "module", "", "SQLite, typed: an embedded database.\n\nA transaction groups statements.",
      "cosmic/sqlite.tl", "1" },
    { "cosmic.sqlite", "transact", "function", "function Sqlite.transact(work: function): boolean",
      "Runs `work` inside a transaction and commits when it answers `true`.", "cosmic/sqlite.tl", "9", "public",
      "Sqlite.transact" },
    { "cosmic.web.session.sqlite", "", "module", "", "The SQLite store of sessions.\n\nEach write is one transaction.",
      "cosmic/web/session/sqlite.tl", "1" },
  }, {})
  local found = assert(Doc.lookup(view({ db }), "transaction"))
  local first = assert(found[1])
  assert(first.source_symbol == "Sqlite.transact", first.module .. " " .. first.source_symbol)
  assert(db:close())
end

--- A guide's section is offered only for a word in its heading or a word of
--- its own in its text: "sorted" is not "sort".
local function test_a_guide_section_that_only_has_a_longer_word_is_not_offered()
  local page = "Intro.\n\n## order\n\nThe rows come back sorted by name."
  local db = database({
    { "doc.guides.language", "", "module", "", page, "doc/guides/language.md", "1" },
  }, {})
  local found = assert(Doc.lookup(view({ db }), "sort"))
  for _, entry in ipairs(found) do
    assert(entry.kind ~= "section", entry.source_symbol)
  end
  assert(db:close())
end

--- A word of under four letters is a word of its own in a guide's section:
--- "db" is not in "sandbox". A heading said twice takes `-1` as its anchor,
--- as GitHub makes it.
local function test_a_short_word_matches_whole_words_and_a_repeated_heading_is_numbered()
  local page = "Intro.\n\n## sandbox\n\nThe sandbox holds a program.\n\n## again\n\nFirst.\n\n## again\n\nSecond: a `db` here."
  local db = database({
    { "doc.guides.language", "", "module", "", page, "doc/guides/language.md", "1" },
  }, {})
  local found = assert(Doc.lookup(view({ db }), "db"))
  assert(#found == 1, tostring(#found))
  assert(assert(found[1]).source_symbol == "doc.guides.language#again-1", assert(found[1]).source_symbol)
  assert(db:close())
end

--- A guide is searched by its sections: a word that a page says in one of
--- its `##` sections finds that section, named by the guide and the
--- heading, with its text, in spite of the page's length.
local function test_a_search_finds_the_section_of_a_guide_that_says_the_word()
  local filler: mut {string} = {}
  for index = 1, 200 do
    filler[index] = "A sentence about nothing in particular, number " .. tostring(index) .. "."
  end
  local page = "Rules of the language.\n\n## fields are fixed\n\nA field is fixed unless it is `mut`.\n\n" ..
    "## narrowing\n\nA test narrows a value in the branch it guards. A ```mut``` field narrows nothing.\n\n" ..
    "```teal\n## not a heading\n```\n\n## discarding a result on purpose\n\nWrite `local _, _ = f()`.\n\n" ..
    "## more\n\n" .. table.concat(filler, " ")
  local db = database({
    { "doc.guides.language", "", "module", "", page, "doc/guides/language.md", "1" },
    { "cosmic.a", "A.one", "function", "function A.one()", "Narrowing one.", "cosmic/a.tl", "1" },
    { "cosmic.a", "A.two", "function", "function A.two()", "Narrowing two.", "cosmic/a.tl", "2" },
    { "cosmic.a", "A.three", "function", "function A.three()", "Narrowing three.", "cosmic/a.tl", "3" },
    { "cosmic.a", "A.four", "function", "function A.four()", "Narrowing four.", "cosmic/a.tl", "4" },
  }, {})
  local narrowing = assert(Doc.lookup(view({ db }), "narrowing"))
  local section: Doc.Entry? = nil
  for _, entry in ipairs(narrowing) do
    if entry.kind == "section" and section == nil then section = entry end
  end
  section = assert(section, "no section offered")
  assert(section.kind == "section" and section.source_symbol == "doc.guides.language#narrowing",
    section.kind .. " " .. section.source_symbol)
  assert(section.text:find("branch it guards", 1, true) ~= nil and not section.text:find("fixed unless", 1, true),
    section.text)
  local discard = assert(Doc.lookup(view({ db }), "discard result"))
  assert(assert(discard[1]).source_symbol == "doc.guides.language#discarding-a-result-on-purpose",
    assert(discard[1]).source_symbol)
  local seen = 0
  for _, entry in ipairs(narrowing) do
    if entry.source_symbol == "doc.guides.language#narrowing" then seen = seen + 1 end
  end
  assert(seen == 1, "a section is offered once, not " .. tostring(seen))
  local text = table.concat(assert(Doc.answer(view({ db }), { "narrowing" })).lines, "\n")
  assert(text:find("\ndoc.guides.language#narrowing -- A test narrows a value in the branch it guards.\n", 1, true) ~= nil, text)
  -- The line names the section, and its name shows the section alone.
  for _, name in ipairs({ "doc.guides.language#narrowing", "language#narrowing" }) do
    local whole = table.concat(assert(Doc.answer(view({ db }), { name })).lines, "\n")
    assert(whole:find("doc.guides.language#narrowing (doc/guides/language.md)", 1, true) == 1, whole)
    assert(whole:find("field narrows nothing", 1, true) ~= nil and not whole:find("fixed unless", 1, true), whole)
  end
  assert(text:find("A test narrows a value", 1, true) ~= nil and not text:find("Rules of the language", 1, true), text)
  assert(db:close())
end

--- A program's commands, as its tree documents them: a record whose fields are the commands.
local function commands_tree(): {string: string}
  return {
    ["ledger/commands.tl"] = source(
      "--- What the ledger does.",
      "local record Commands",
      "  --- Writes an entry down.",
      "  add: function()",
      "  --- Lists what was written.",
      "  list: function()",
      "end",
      "return Commands"),
  }
end

--- The commands a view shows the options of are the caller's, not the tool's verbs: a view of a program's
--- database, told which row documents its `add`, shows that command's options under the row and finds it by a
--- word only they hold.
local function test_a_view_shows_and_searches_the_options_of_the_commands_it_is_given(dir: string)
  local db = built(dir, commands_tree())
  local seen = assert(Doc.view({ db }))
  seen.commands = {
    { name = "spend", module = "ledger.commands", symbol = "add", options = "  --amount <cents>  what was spent" },
    { name = "list", module = "ledger.commands", symbol = "list" },
  }
  local found = assert(Doc.lookup(seen, "Commands.add"))
  assert(#found == 1, tostring(#found))
  local page = table.concat(assert(Doc.render(seen, support.nth(found, 1))), "\n")
  assert(page:find("\n  options:\n    --amount <cents>  what was spent", 1, true), page)
  local searched = assert(Doc.lookup(seen, "spent"))
  assert(#searched == 1 and support.nth(searched, 1).source_symbol == "Commands.add", tostring(#searched))
  -- A command with no options shows none, and no word finds it by them.
  local bare = assert(Doc.lookup(seen, "Commands.list"))
  local plain = table.concat(assert(Doc.render(seen, support.nth(bare, 1))), "\n")
  assert(not plain:find("options:", 1, true), plain)
  -- The list of every module marks what the view's own judge says of each.
  seen.marks = function(_: Sqlite.Handle): {string: string}
    return { ["ledger.commands"] = "private to ledger/" }
  end
  local index = table.concat(assert(Doc.answer(seen, {})).lines, "\n")
  assert(index:find("ledger.commands  (private to ledger/) What the ledger does.", 1, true), index)
  assert(db:close())
end

--- A command's help (its about, usage line and examples) is searched with its row and shown under it, in the
--- order its help prints it: those whose row, about or usage carry the words come before those that needed an
--- example, and a word every usage holds, the program's name, finds none.
local function test_a_view_searches_and_shows_what_a_command_s_help_says(dir: string)
  local db = built(dir, commands_tree())
  local seen = assert(Doc.view({ db }))
  seen.program = "books"
  seen.commands = {
    { name = "add", module = "ledger.commands", symbol = "add", usage = "books add <cents>",
      examples = "  books add 250  note a coffee" },
    { name = "list", module = "ledger.commands", symbol = "list", about = "show every coffee",
      usage = "books list\n  books list --all" },
  }
  local searched = assert(Doc.lookup(seen, "coffee"))
  assert(#searched == 2 and support.nth(searched, 1).source_symbol == "Commands.list" and
      support.nth(searched, 2).source_symbol == "Commands.add", tostring(#searched))
  assert(#assert(Doc.lookup(seen, "books")) == 0, "the program's name found its commands")
  local add = table.concat(assert(Doc.render(seen, support.nth(assert(Doc.lookup(seen, "Commands.add")), 1))), "\n")
  assert(add:find("Writes an entry down.\n  usage: books add <cents>\n  examples:\n    books add 250  note a coffee",
    1, true) ~= nil, add)
  local list = table.concat(assert(Doc.render(seen, support.nth(assert(Doc.lookup(seen, "Commands.list")), 1))), "\n")
  assert(list:find("\n  usage: books list\n      books list --all\n  show every coffee", 1, true) ~= nil and
      not list:find("examples:", 1, true), list)
  assert(db:close())
end

--- A view given no commands and no marks works from the rows alone: the same row has no options under it, no
--- word of them finds it, and the list of every module marks none.
local function test_a_view_given_nothing_of_the_tool_answers_from_the_rows_alone(dir: string)
  local db = built(dir, commands_tree())
  local seen = assert(Doc.view({ db }))
  local found = assert(Doc.lookup(seen, "Commands.add"))
  local page = table.concat(assert(Doc.render(seen, support.nth(found, 1))), "\n")
  assert(page:find("Writes an entry down.", 1, true) ~= nil and not page:find("options:", 1, true), page)
  assert(#assert(Doc.lookup(seen, "spent")) == 0, "a word of no row was found")
  local index = table.concat(assert(Doc.answer(seen, {})).lines, "\n")
  assert(index:find("ledger.commands  What the ledger does.", 1, true), index)
  assert(db:close())
end

--- A test's pure store holds no documentation, and a view of it raises, naming the declaration that gives the
--- test the text.
local function test_a_view_of_a_pure_store_raises_naming_store_text()
  local db = database({}, {})
  assert(db:exec("DROP TABLE docs"))
  assert(db:run("INSERT INTO meta (key, value) VALUES ('pure_store', X'31')", {}))
  local ok, raised = pcall(function()
    local _, _ = Doc.view({ db })
  end)
  assert(not ok and tostring(raised):find("store_text = true", 1, true) ~= nil, tostring(raised))
  -- A database that lacks the table and is no test's store is a trouble to report, not a raise.
  assert(db:run("DELETE FROM meta WHERE key = 'pure_store'", {}))
  local seen, trouble = Doc.view({ db })
  assert(seen == nil and tostring(trouble):find("docs", 1, true) ~= nil and trouble.kind == "library" and
      trouble.code ~= nil, tostring(trouble))
  assert(db:close())
end

--- A module whose documentation holds the words a misspelled query means.
local function ledger_tree(): {string: string}
  return {
    ["ledger/entries.tl"] = source(
      "--- The entries of a ledger.",
      "local record Entries",
      "end",
      "--- Reconciles the entries against a bank statement.",
      "function Entries.settle() end",
      "--- Applies a policy to every entry of the database, or raises.",
      "function Entries.govern() end",
      "--- Compares one entry with another.",
      "function Entries.weigh() end",
      "--- Compresses the old entries, and compresses them again.",
      "function Entries.pack() end",
      "--- Squeezes what the pack left, in the house style.",
      "function Entries.press() end",
      "return Entries"),
    ["ledger/bank.tl"] = source(
      "--- A bank, which holds accounts.",
      "local record Bank",
      "end",
      "return Bank"),
  }
end

--- The one entry `found` holds, by its name as its file declares it.
local function only(found: Doc.Lookup): string
  assert(#found == 1, tostring(#found) .. " entries")
  return support.nth(found, 1).source_symbol
end

--- A word no documentation holds is looked up again as the nearest word one does: the lookup finds the row,
--- says what it looked up, and the page and the JSON record say so too.
local function test_a_misspelled_word_finds_the_documentation_of_the_word_meant(dir: string)
  local db = built(dir, ledger_tree())
  local seen = view({ db })
  local found = assert(Doc.lookup(seen, "reconclies"))
  assert(only(found) == "Entries.settle" and not found.exact and found.respelled == "reconciles",
    tostring(found.respelled))
  local answer = assert(Doc.answer(seen, { "reconclies" }))
  local page = table.concat(answer.lines, "\n")
  assert(answer.found and page:find("Nothing named or documented as 'reconclies'; showing 'reconciles':\n", 1, true) == 1,
    page)
  local records = assert(docs.record_lines(seen, { "reconclies" }))
  assert(support.nth(records.lines, 1):find('"respelled":"reconciles"', 1, true) ~= nil, support.nth(records.lines, 1))
  -- A word found as given is looked up as given, in whatever form the index stems alike.
  for _, given in ipairs({ "reconciles", "reconciling" }) do
    local as_given = assert(Doc.lookup(seen, given))
    assert(only(as_given) == "Entries.settle" and as_given.respelled == nil, given)
  end
  -- A capital letter is no misspelling.
  assert(assert(Doc.lookup(seen, "Reconclies")).respelled == "reconciles")
  assert(db:close())
end

--- The word meant is a whole word of the documentation, not the stem its index lists it under, so the lookup
--- of it finds what the stem alone would not ("database" is indexed as "databas", "policy" as "polici",
--- "raises" as "rais"), and one misspelled word of several is put right among the others.
local function test_a_misspelling_is_put_right_as_a_whole_word(dir: string)
  local db = built(dir, ledger_tree())
  local seen = view({ db })
  for misspelled, meant in pairs({ databse = "database", polcy = "policy", riases = "raises" }) do
    local found = assert(Doc.lookup(seen, misspelled))
    assert(only(found) == "Entries.govern" and found.respelled == meant, misspelled .. ": " .. tostring(found.respelled))
  end
  local both = assert(Doc.lookup(seen, "bnak statement"))
  assert(only(both) == "Entries.settle" and both.respelled == "bank statement", tostring(both.respelled))
  assert(db:close())
end

--- A word put right is looked up as that word alone would be, by name before by search: the module a bare
--- name ends is found by its misspelling as by the name.
local function test_a_word_put_right_is_looked_up_as_the_word_itself(dir: string)
  local db = built(dir, ledger_tree())
  local seen = view({ db })
  local named = assert(Doc.lookup(seen, "bank"))
  local respelled = assert(Doc.lookup(seen, "bnak"))
  assert(named.exact and support.nth(named, 1).module == "ledger.bank", "the name does not lead with its module")
  assert(respelled.respelled == "bank" and respelled.exact and #respelled == #named and
      support.nth(respelled, 1).module == "ledger.bank", tostring(#respelled))
  -- Where the words put right are carried by no one row, the rows that carry some of them are found.
  local some = assert(Doc.lookup(seen, "sqeezes house statement"))
  assert(some.respelled == "squeezes house statement" and some.closest and
      support.nth(some, 1).source_symbol == "Entries.press", tostring(#some))
  local page = table.concat(assert(Doc.answer(seen, { "sqeezes", "house", "statement" })).lines, "\n")
  assert(page:find("No entry has every word of 'squeezes house statement'; closest matches:", 1, true) ~= nil, page)
  assert(db:close())
end

--- Nothing is respelled that should not be: a word too far from every word documented, a word too short to
--- say which was meant, a word a search never requires, and a name with an underscore or a digit, which is code and is
--- looked up as written though a word within reach of it is documented.
local function test_a_word_out_of_reach_or_written_as_code_is_not_respelled(dir: string)
  local db = built(dir, ledger_tree())
  local seen = view({ db })
  for _, query in ipairs({ "zzqqxx", "bk", "bnk", "bnak_", "bnak2", "statemnt_" }) do
    local found = assert(Doc.lookup(seen, query))
    assert(#found == 0 and found.respelled == nil, query .. ": " .. tostring(#found) .. " " .. tostring(found.respelled))
  end
  assert(db:close())
end

--- A database that lists no words has none to offer: a misspelled word finds nothing in it.
local function test_a_database_that_lists_no_words_respells_none()
  local db = database({ { "ledger.entries", "settle", "function", "", "Reconciles the entries.", "ledger/entries.tl", "4" } }, {})
  local seen = view({ db })
  assert(#assert(Doc.lookup(seen, "reconclies")) == 0, "a word was respelled from words no build listed")
  assert(db:exec("INSERT INTO docs_words (word, rows) VALUES ('reconciles', 1)"))
  assert(assert(Doc.lookup(seen, "reconclies")).respelled == "reconciles")
  assert(db:exec("DROP TABLE docs_words"))
  assert(#assert(Doc.lookup(seen, "reconclies")) == 0, "a word was respelled from no list of words")
  assert(db:close())
end

--- A hand-made database of one documented function whose text is `written`, listing `words` as a build would.
local function listing(module: string, written: string, words: {string: integer}): Sqlite.Handle
  local db = database({ { module, "f", "function", "", written, "x.tl", "1" } }, {})
  for word, rows in pairs(words) do
    assert(db:run("INSERT INTO docs_words (word, rows) VALUES (?1, ?2)", { { text = word }, { integer = rows } }))
  end
  return db
end

--- The word meant is the one the fewest edits away; of several as near, the one more rows carry, then the
--- first by spelling.
local function test_the_nearest_word_is_the_one_fewest_edits_away_then_the_commonest()
  local db = listing("app.till", "A cash cast case compares compress.",
    { cash = 5, cast = 5, case = 2, compares = 1, compress = 9 })
  local seen = view({ db })
  -- "comparse" is one swap from "compares" and two edits from "compress", which more rows carry.
  assert(assert(Doc.lookup(seen, "comparse")).respelled == "compares")
  -- "casz" is one edit from all three: "case" has fewer rows, and "cash" is spelled before "cast".
  assert(assert(Doc.lookup(seen, "casz")).respelled == "cash")
  assert(db:exec("UPDATE docs_words SET rows = 6 WHERE word = 'cast'"))
  assert(assert(Doc.lookup(seen, "casz")).respelled == "cast")
  assert(db:close())
end

--- The rows that carry a word are counted over every database, so a word two databases each hold a little of
--- is meant before one a single database holds more of.
local function test_the_rows_that_carry_a_word_are_counted_over_every_database()
  local first = listing("app.one", "A form and a fort.", { form = 2, fort = 3 })
  local second = listing("app.two", "A form again.", { form = 2 })
  local found = assert(Doc.lookup(view({ first, second }), "forx"))
  assert(found.respelled == "form", tostring(found.respelled))
  assert(first:close())
  assert(second:close())
end

--- A program's view finds the row that documents a member of a module whether or not the module has a comment
--- of its own, covers no module of the standard library, and counts no uses.
local function test_a_programs_view_finds_a_member_and_answers_for_the_program_alone()
  -- Rows by hand: a project's module that has no row of its own, which the fixture's tree, cosmic's own, cannot
  -- record as public.
  local db = database({
    { "pages", "Pages", "record", "record Pages", "The pages.", "pages.tl", "3", "", "Pages" },
    { "pages", "Pages.add", "field", "add: string", "Adds an entry; see [`Pages.list`].", "pages.tl", "5", "", "Pages.add" },
    { "pages", "Pages.list", "field", "list: string", "Lists the entries.", "pages.tl", "7", "", "Pages.list" },
    { "cosmic.fs", "", "module", "", "Files.", "cosmic/fs.tl", "1" },
    { "cosmic.fs", "basename", "function", "function Fs.basename(path: string): string", "The last name of a path.",
      "cosmic/fs.tl", "5", "", "Fs.basename" },
  }, {}, nil, { "pages", "cosmic.fs" })
  local seen = assert(Doc.program({ db }, "prog"))
  local row, row_trouble = Doc.member(seen, "pages", "add")
  assert(row is Doc.Entry, tostring(row_trouble))
  assert(row.source_symbol == "Pages.add" and Doc.shown(row.text) == "Adds an entry; see `Pages.list`.", row.text)
  local none, trouble = Doc.member(seen, "pages", "remove")
  assert(none == false and trouble == nil, tostring(trouble))
  -- The standard library's module is in the database and is not the program's to cover.
  assert(#assert(Doc.lookup(seen, "Fs.basename")) == 0, "a program's view answered for the standard library")
  assert(#assert(Doc.lookup(view({ db }), "Fs.basename")) == 1)
  assert(db:close())
end
