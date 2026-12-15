--- `cosmic docs` and `cosmic uses` in a project: they build it first, as
--- `cosmic test` does, so what they print is the tree as it stands, and
--- every module they list is found by its own name. Run in this process
--- ([`cmd.cosmic.invoke`]), which reads every module's rows; kept apart so the
--- tests of the verbs' contract (cmd/cosmic/verbs_store_test.tl) stand while
--- the build's cache is out of their keys.

local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local build_paths = require("internal.build.paths")
local invoke = require("cmd.cosmic.invoke")

Test.policy{
  grants = { { path = "core", letters = "r" }, { path = "o/cosmic.db", letters = "r" } },
  env = { "COSMIC_TREE" },
}

--- `cosmic <args>` in `dir`, built without the shared cache, which lives
--- outside the test's own directory.
local function cosmic(dir: string, args: {string}): invoke.Result
  return invoke.run(args, { cwd = dir,
    env = { COSMIC_BUILD_CACHE = "0", COSMIC_BUILD_HOME = assert(Env.get("COSMIC_BUILD_HOME")) } })
end

local function docs_in(dir: string, ...: string): string
  local words: {string} = { "docs", ... }
  local result = cosmic(dir, words)
  assert(result.code == 0, table.concat(words, " ") .. ": " .. result.stdout .. result.stderr)
  return result.stdout
end

--- `docs` reads the project as it stands: an edit to a doc
--- comment shows with no build between, and a directory of no project
--- is left as it was.
local function test_docs_answers_from_the_tree_as_it_stands(tmp: string)
  local project = tmp .. "/project"
  assert(Fs.mkdirs(project))
  local function module(word: string): string
    return "--- " .. word .. " words.\nlocal record Thing\nend\nreturn Thing\n"
  end
  assert(Fs.write(project .. "/thing.tl", module("First")))
  local built = cosmic(project, { "build", "--host" })
  assert(built.code == 0, built.stdout .. built.stderr)
  local first = docs_in(project, "thing")
  assert(first:find("First words.", 1, true), first)
  assert(Fs.write(project .. "/thing.tl", module("Second")))
  local second = docs_in(project, "thing")
  assert(second:find("Second words.", 1, true), second)
  assert(not second:find("First words.", 1, true), second)
  local empty = tmp .. "/nothing"
  assert(Fs.mkdirs(empty))
  local _ = cosmic(empty, { "docs", "Fs.read" })
  local made = assert(Fs.status(build_paths.required(empty))).exists
  assert(not made, "a directory of no project gets a build directory")
end

--- A directory no build has been made of is not built by a lookup, even
--- one holding a stray `.tl`: it gets no build directory, and is told to build.
local function test_a_lookup_builds_nothing_in_an_unbuilt_directory(tmp: string)
  local stray = tmp .. "/stray"
  assert(Fs.mkdirs(stray))
  assert(Fs.write(stray .. "/notes.tl", "--- Notes.\nlocal record Notes\nend\nreturn Notes\n"))
  local result = cosmic(stray, { "docs", "Fs.read" })
  assert(result.code == 0, result.stdout .. result.stderr)
  local made = assert(Fs.status(build_paths.required(stray))).exists
  assert(not made, "a directory never built gets a build directory")
  assert(result.stderr:find("note: answering without this directory's modules, which no build has made yet; `cosmic build`, " ..
      "`cosmic test` or `cosmic fix` builds them", 1, true), result.stderr)
  assert(not result.stdout:find("Notes", 1, true), result.stdout)
end

--- `docs` in a directory that can have no build directory, the build
--- home being beneath it, reads from the binary's own databases: it
--- names no build directory to ask whether it is one a check left
--- unchecked ([`reboot.unchecked`]).
local function test_a_lookup_answers_where_the_build_home_is_beneath_the_directory(tmp: string)
  local work = tmp .. "/work"
  assert(Fs.mkdirs(work))
  local result = invoke.run({ "docs", "Fs.read" }, { cwd = work,
    env = { COSMIC_BUILD_CACHE = "0", COSMIC_BUILD_HOME = work .. "/build" } })
  assert(result.code == 0, result.stdout .. result.stderr)
  assert(result.stdout:find("Fs.read", 1, true), result.stdout)
end

--- The archive entries' pages list every field of [`Stream.ArchiveEntry`]:
--- Archive.Entry, an alias, the interface's own, each with its doc, and
--- Tar.Entry and Zip.Entry their own, which redeclare each. Archive.Reader
--- lists the reader's methods.
local function test_the_archive_entry_pages_list_the_interfaces_fields(tmp: string)
  local work = tmp .. "/work"
  assert(Fs.mkdirs(work))
  local function page(query: string): string
    local result = invoke.run({ "docs", query }, { cwd = work,
      env = { COSMIC_BUILD_CACHE = "0", COSMIC_BUILD_HOME = work .. "/build" } })
    assert(result.code == 0, query .. ": " .. result.stdout .. result.stderr)
    return result.stdout
  end
  for _, query in ipairs({ "Archive.Entry", "Tar.Entry", "Zip.Entry" }) do
    local said = page(query)
    for _, field in ipairs({ "\n    path: string", "\n    kind: ", "\n    mode: integer", "\n    size: integer",
        "\n    mtime: integer", "\n    linkpath: string", "\n    open" }) do
      assert(said:find(field, 1, true) ~= nil, query .. " lists no" .. field .. ":\n" .. said)
    end
  end
  local alias = page("Archive.Entry")
  assert(alias:find("path: string -- The entry's path as the archive stores it.", 1, true) ~= nil, alias)
  local reader = page("Archive.Reader")
  assert(reader:find("\n    next()", 1, true) ~= nil and reader:find("\n    close()", 1, true) ~= nil, reader)
end

--- Every module `cosmic docs` lists is found by `cosmic docs <module>`,
--- one that returns a function (a command's `main`) with no record to
--- hold its comment among them.
local function test_a_listed_function_module_answers_its_name(tmp: string)
  local project = tmp .. "/project"
  assert(Fs.mkdirs(project .. "/cmd/greet"))
  assert(Fs.write(project .. "/cmd/greet/main.tl",
    "--- Says hello.\nlocal function main(_argv: {string}): integer\n" ..
      "  return 0\nend\nreturn main\n"))
  local built = cosmic(project, { "build", "--host" })
  assert(built.code == 0, built.stdout .. built.stderr)
  local index = docs_in(project)
  assert(index:find("cmd.greet.main", 1, true), index)
  local page = docs_in(project, "cmd.greet.main")
  assert(page:find("Says hello.", 1, true), page)
end

--- A project's links to the standard library, in its comments and its
--- Markdown, are its own: `cosmic uses` lists each once, beside the
--- project's uses, and the symbol's page counts them.
local function test_uses_lists_a_projects_links_to_the_standard_library(tmp: string)
  local project = tmp .. "/project"
  assert(Fs.mkdirs(project))
  assert(Fs.write(project .. "/greet.tl",
    "local Fs = require(\"cosmic.fs\")\n\n" ..
      "--- Reads its greeting with [`Fs.read`].\nlocal record greet\nend\n\n" ..
      "--- Says hello.\nfunction greet.hello(): string\n" ..
      "  local text, why = Fs.read(\"hello\") if text == nil then return tostring(why) end return text\nend\n\nreturn greet\n"))
  assert(Fs.write(project .. "/README.md", "# Greet\n\nIt reads with [`cosmic.fs.read`].\n"))
  local built = cosmic(project, { "build", "--host" })
  assert(built.code == 0, built.stdout .. built.stderr)
  local result = cosmic(project, { "uses", "cosmic.fs.read" })
  assert(result.code == 0, result.stdout .. result.stderr)
  local mine: mut {string} = {}
  for line in result.stdout:gmatch("[^\n]+") do
    if line:match("^greet%.tl:") or line:match("^README%.md:") then mine[#mine + 1] = line end
  end
  local listed = table.concat(mine, "\n")
  assert(listed == "README.md:3: link cosmic.fs read\ngreet.tl:3: link cosmic.fs read\n" ..
      "greet.tl:9: cosmic.fs read", result.stdout)
  local linked = 0
  for _ in result.stdout:gmatch(": link cosmic%.fs read\n") do
    linked = linked + 1
  end
  local page = docs_in(project, "cosmic.fs.read")
  assert(page:find("linked from " .. tostring(linked) .. ";", 1, true), tostring(linked) .. " links listed:\n" .. page)
  -- With --json each place is a line of JSON: a link to a symbol, a link to a file, and code.
  local json = cosmic(project, { "uses", "--json", "cosmic.fs.read", "greet.tl" })
  assert(json.code == 0, json.stdout .. json.stderr)
  assert(json.stdout == '{"anchor":"","file":"","line":3,"link":true,"module":"cosmic.fs","path":"greet.tl",' ..
      '"symbol":"read"}\n{"anchor":"","file":"","line":9,"link":false,"module":"cosmic.fs","path":"greet.tl",' ..
      '"symbol":"read"}\n', json.stdout)
  -- Nothing refers to it: no line, and the exit is 1 as without --json.
  local none = cosmic(project, { "uses", "--json", "nothing_has_this" })
  assert(none.code == 1 and none.stdout == "", none.stdout .. none.stderr)
end

--- While another run holds the project's working database, as a `cosmic
--- test` does through its build, `docs` and `uses` wait for it no more
--- than to find it held: they read from what it last committed, and
--- say so once.
local function test_a_lookup_waits_for_no_run_holding_the_database(tmp: string)
  local project = tmp .. "/project"
  assert(Fs.mkdirs(project))
  local function module(word: string): string
    return "local Fs = require(\"cosmic.fs\")\n\n--- " .. word .. " words.\nlocal record thing\nend\n\n" ..
      "--- Reads.\nfunction thing.read(): string\n  local text, why = Fs.read(\"x\") if text == nil then return tostring(why) end return text\nend\n\nreturn thing\n"
  end
  assert(Fs.write(project .. "/thing.tl", module("First")))
  local built = cosmic(project, { "build", "--host" })
  assert(built.code == 0, built.stdout .. built.stderr)
  assert(Fs.write(project .. "/thing.tl", module("Second")))
  local held = assert(Sqlite.open(build_paths.required(project) .. "/build.db", { writable = true }))
  assert(held:exec("BEGIN IMMEDIATE"))
  for _, words in ipairs({ { "docs", "thing" }, { "uses", "cosmic.fs.read" } }) do
    local started = Clock.monotonic_ns()
    local result = cosmic(project, words)
    local took = Clock.monotonic_ns() - started
    assert(result.code == 0, result.stdout .. result.stderr)
    assert(took < Clock.seconds(10), table.concat(words, " ") .. " took " .. tostring(took) .. " ns")
    -- Said once a process, and both run in this one ([`cmd.cosmic.invoke`]).
    local _, told = result.stderr:gsub("not waiting for it", "")
    assert(told == (if words[1] == "docs" then 1 else 0 end), result.stderr)
    if words[1] == "docs" then
      assert(result.stdout:find("First words.", 1, true), result.stdout)
    else
      assert(result.stdout:find("thing.tl:", 1, true), result.stdout)
    end
  end
  assert(held:exec("ROLLBACK"))
  assert(held:close())
  assert(docs_in(project, "thing"):find("Second words.", 1, true))
end

--- `cosmic uses --unused` lists each exported function that no other
--- file uses, with where it is used. A use in the function's own file
--- or in a test does not count, a `main` is the launcher's, and a path
--- narrows the list.
local function test_unused_lists_the_exports_no_other_file_uses(tmp: string)
  local project = tmp .. "/project"
  assert(Fs.mkdirs(project))
  assert(Fs.write(project .. "/calc.tl",
    "--- Sums.\nlocal record calc\nend\n\n" ..
      "--- Adds.\nfunction calc.add(a: integer, b: integer): integer return a + b end\n\n" ..
      "--- Doubles.\nfunction calc.double(a: integer): integer return calc.add(a, a) end\n\n" ..
      "return calc\n"))
  assert(Fs.write(project .. "/app.tl",
    "local calc = require(\"calc\")\n\n--- Runs.\nlocal record app\nend\n\n" ..
      "--- Prints.\nfunction app.run(): integer return calc.double(2) end\n\n" ..
      "--- Starts.\nfunction app.main(): integer return app.run() end\n\n" ..
      "--- Idles.\nfunction app.idle() end\n\nreturn app\n"))
  assert(Fs.write(project .. "/calc_test.tl",
    "local calc = require(\"calc\")\n\nlocal function test_add() assert(calc.add(1, 2) == 3) end\n"))
  assert(Fs.mkdirs(project .. "/cmd/app"))
  assert(Fs.write(project .. "/cmd/app/main.tl", "return function(): integer print(\"hi\") return 0 end\n"))
  -- No build has been made: uses makes the first, though a portable program of this tool's one core would fail.
  local result = cosmic(project, { "uses", "--unused" })
  assert(result.code == 0, result.stdout .. result.stderr)
  assert(result.stdout:find("calc.tl:6: calc.add (used by its own file and tests)\n", 1, true), result.stdout)
  assert(result.stdout:find("app.tl:8: app.run (used by its own file)\n", 1, true), result.stdout)
  assert(result.stdout:find("app.tl:14: app.idle (used nowhere)\n", 1, true), result.stdout)
  assert(not result.stdout:find("app.main", 1, true), result.stdout)
  assert(not result.stdout:find("calc.double", 1, true), result.stdout)
  assert(not result.stdout:find("test_add", 1, true), result.stdout)
  local narrowed = cosmic(project, { "uses", "--unused", "app.tl" })
  assert(narrowed.code == 0, narrowed.stdout .. narrowed.stderr)
  assert(narrowed.stdout:find("app.run", 1, true), narrowed.stdout)
  assert(not narrowed.stdout:find("calc.add", 1, true), narrowed.stdout)
  local json = cosmic(project, { "uses", "--json", "--unused", "app.tl" })
  assert(json.code == 0, json.stdout .. json.stderr)
  assert(json.stdout == '{"line":8,"module":"app","own_file":true,"path":"app.tl","symbol":"app.run","tests":false}\n' ..
      '{"line":14,"module":"app","own_file":false,"path":"app.tl","symbol":"app.idle","tests":false}\n', json.stdout)
end
