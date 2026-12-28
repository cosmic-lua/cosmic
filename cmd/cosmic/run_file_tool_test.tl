--- `cosmic <file.tl> [args]`, run as this program: the file's words
--- reach its top level in `arg` and its `...`, as `lua file a b` gives
--- them, beside the function it returns (cmd/cosmic/dispatch.tl's `run`).

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

--- The program itself, which builds the tree around the file it runs.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

--- A file that needs its tree, one that runs alone (`COSMIC_STANDALONE` unset) and one told to build its tree find
--- the same words, and a module the file requires finds its own name.
local function test_a_file_finds_its_words_at_its_top_level(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  local body = 'print((arg[0] or "") .. "|" .. table.concat(arg, ","))\nprint(select("#", ...), ...)\n' ..
    'return function(argv: {string}): integer\n  print(table.concat(argv, ","))\n' ..
    '  return 0\nend\n'
  assert(Fs.write(root .. "/top.tl", body))
  assert(Fs.write(root .. "/needs.tl", 'local named = require("named")\nprint(named.word)\n' .. body))
  assert(Fs.write(root .. "/named.tl",
    'local record Named\n  word: string\nend\nlocal named: Named = { word = (...) or "none" }\nreturn named\n'))
  local function check(file: string, standalone: string?, ahead: string)
    local env = Test.environment()
    if standalone ~= nil then env["COSMIC_STANDALONE"] = standalone end
    local words: {{string}} = { { "one", "two" }, {} }
    for _, given in ipairs(words) do
      local line: mut {string} = { file }
      for _, word in ipairs(given) do
        line[#line + 1] = word
      end
      local started = Test.cosmic(line, { cwd = root, env = env, stdout = "capture", stderr = "capture",
        timeout_ns = Clock.seconds(60) })
      local result = assert(Child.run(started.argv, started.options))
      local joined = table.concat(given, ",")
      local dots = tostring(#given) .. (if #given > 0 then "\t" .. table.concat(given, "\t") else "" end)
      assert(result.code == 0 and
          result.stdout == ahead .. file .. "|" .. joined .. "\n" .. dots .. "\n" .. joined .. "\n",
        tostring(result.stdout) .. tostring(result.stderr))
    end
  end
  check("top.tl", nil, "")
  check("top.tl", "0", "")
  check("needs.tl", nil, "named\n")
end

--- Runs `file` in `root` as this program, with no compile cache shared
--- across trees, so each case compiles what it holds. The cases are of a
--- run that builds the tree, which COSMIC_STANDALONE=0 makes of a file
--- that requires only `cosmic.*` modules too.
local function run_in(root: string, file: string): Child.Result
  local env = Test.environment()
  env.COSMIC_BUILD_CACHE = "0" -- checked: map_field
  env["COSMIC_STANDALONE"] = "0"
  local started = Test.cosmic({ file }, { cwd = root, env = env,
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
  return (assert(Child.run(started.argv, started.options)))
end

--- A declaration beside its source stops a file run, naming both files; the run goes on once the declaration is deleted.
local function test_a_declaration_beside_its_source_stops_a_file_run(tmp: string)
  local root = tmp .. "/paired"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/foo.d.tl", "local record Foo\n  answer: integer\nend\nreturn Foo\n"))
  assert(Fs.write(root .. "/foo.tl",
    "local record Foo\n  answer: integer\nend\nlocal foo: Foo = { answer = 42 }\nreturn foo\n"))
  assert(Fs.write(root .. "/main.tl", 'local Foo = require("foo")\nprint(Foo.answer)\n'))
  local refused = run_in(root, "main.tl")
  assert(refused.code == 4 and refused.stdout == "", (refused.stdout or "") .. (refused.stderr or ""))
  assert((refused.stderr or ""):find("foo.d.tl: foo.tl is already the module foo", 1, true) ~=
      nil, refused.stderr)
  assert(Fs.remove(root .. "/foo.d.tl"))
  local result = run_in(root, "main.tl")
  assert(result.code == 0 and result.stdout == "42\n", (result.stdout or "") .. (result.stderr or ""))
end

--- An error a file raises at level 2 of its top level, or of the function it returns, names no line, as one of a module
--- under `require` does: the caller is no file of the project, so none of cosmic's own is blamed.
local function test_a_level_two_error_at_the_top_level_blames_no_file(tmp: string)
  local root = tmp .. "/raises"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/named.tl", 'local record Named\n  word: string\nend\nlocal named: Named = { word = "w" }\n' ..
      "return named\n"))
  assert(Fs.write(root .. "/main.tl", 'local named = require("named")\nerror("boom " .. named.word, 2)\n'))
  local result = run_in(root, "main.tl")
  assert(result.code == 1 and (result.stderr or ""):match("^cosmic: boom w\n") ~= nil, result.stderr)
  assert(Fs.write(root .. "/main.tl", 'local named = require("named")\nreturn function(_argv: {string}): integer\n' ..
      '  error("boom " .. named.word, 2)\nend\n'))
  local returned = run_in(root, "main.tl")
  assert(returned.code == 1 and (returned.stderr or ""):match("^cosmic: boom w\n") ~= nil, returned.stderr)
end

--- A module of the project is where its error was raised, though the tool has modules under the same name.
local function test_an_error_of_a_module_named_as_the_tools_is_placed_there(tmp: string)
  local root = tmp .. "/own"
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.write(root .. "/internal/build/parse_words.tl", 'local record Parse\nend\nfunction Parse.go()\n' ..
      '  error("bad input", 0)\nend\nreturn Parse\n'))
  assert(Fs.write(root .. "/main.tl", 'local Parse = require("internal.build.parse_words")\nParse.go()\n'))
  local result = run_in(root, "main.tl")
  assert(result.code == 1 and (result.stderr or ""):find('cosmic: at internal/build/parse_words.tl:4: error("bad input", 0)\n',
    1, true) ~= nil, result.stderr)
end

--- A recursion without an end, all in one module named as the tool's are, is told at once and placed in it.
local function test_a_deep_stack_under_the_tools_names_is_placed(tmp: string)
  local root = tmp .. "/deep"
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.write(root .. "/internal/build/deep.tl", "local function f(n: integer): integer\n  return 1 + f(n + 1)\nend\n" ..
      "print(f(1))\n"))
  local result = run_in(root, "internal/build/deep.tl")
  local said = result.stderr or ""
  assert(result.code == 1 and said:find("stack overflow", 1, true) ~= nil and
      said:find("internal/build/deep.tl:2: return 1 + f(n + 1)\n", 1, true) ~= nil, said:sub(1, 2000))
end

--- A tree of `files`, by name, under `tmp`.
local function tree_of(tmp: string, name: string, files: {string:string}): string
  local root = tmp .. "/" .. name
  assert(Fs.mkdirs(root))
  for file, source in pairs(files) do
    assert(Fs.mkdirs(Fs.dirname(root .. "/" .. file)))
    assert(Fs.write(root .. "/" .. file, source))
  end
  return root
end

--- A module that returns a word, for a file run to print.
local LIB_ONE <const> = 'local record Lib\n  word: string\nend\nlocal lib: Lib = { word = "one" }\nreturn lib\n'
local SYNTAX_ERROR <const> = "local function f(...x: string) end\nreturn f\n"
local TYPE_ERROR <const> = "local n: integer = \"s\"\nreturn n\n"

--- A broken file the run's file does not require -- one that does not
--- parse, or does not type-check -- is left out with one warning, and the
--- file runs; so is a sibling that requires the broken one, with no line
--- of its own.
local function test_a_broken_sibling_does_not_stop_a_file_run(tmp: string)
  for name, broken in pairs({ syntax = SYNTAX_ERROR, types = TYPE_ERROR }) do
    local root = tree_of(tmp, name, { ["good.tl"] = 'print("ok")\n', ["bad.tl"] = broken,
      ["other.tl"] = 'local b = require("bad")\nprint(b)\n' })
    local result = run_in(root, "good.tl")
    local said = tostring(result.stdout) .. tostring(result.stderr)
    assert(result.code == 0 and result.stdout == "ok\n", said)
    local _, lines = (result.stderr or ""):gsub("\n", "")
    assert(lines == 1 and (result.stderr or ""):find(
      "warning: bad.tl is left out of this run, which does not require it: bad.tl:1:", 1, true) ~= nil, said)
  end
end

--- A broken file the run's file requires, itself or through another,
--- still stops the run with the refusal a whole build gives.
local function test_a_broken_required_file_still_stops_a_file_run(tmp: string)
  local direct = 'local b = require("bad")\nprint(b)\n'
  local through = 'local m = require("mid")\nprint(m)\n'
  local mid = 'local b = require("bad")\nreturn b\n'
  local record Case
    name: string
    files: {string:string}
  end
  local cases: {Case} = {
    { name = "direct-syntax", files = { ["good.tl"] = direct, ["bad.tl"] = SYNTAX_ERROR } },
    { name = "direct-types", files = { ["good.tl"] = direct, ["bad.tl"] = TYPE_ERROR } },
    { name = "through-syntax", files = { ["good.tl"] = through, ["mid.tl"] = mid, ["bad.tl"] = SYNTAX_ERROR } },
    { name = "through-types", files = { ["good.tl"] = through, ["mid.tl"] = mid, ["bad.tl"] = TYPE_ERROR } },
  }
  for _, case in ipairs(cases) do
    local name, files = case.name, case.files
    local refusal = if files["bad.tl"] == SYNTAX_ERROR then "bad.tl:1:21: expected `:` after `...`, found `x` (expected_token)" else
      "bad.tl: the compiler refused it" end
    local result = run_in(tree_of(tmp, name, files), "good.tl")
    local said = tostring(result.stdout) .. tostring(result.stderr)
    assert(result.code == 4 and result.stdout == "", said)
    assert((result.stderr or ""):find(refusal, 1, true) ~= nil and
        (result.stderr or ""):find("left out", 1, true) == nil, said)
    -- A person reads the refusal: the source line is under it, a caret under the column.
    local shown = if files["bad.tl"] == SYNTAX_ERROR then "  1 | local function f(...x: string) end\n    |                     ^" else
      '  1 | local n: integer = "s"\n    |                    ^' end
    assert((result.stderr or ""):find(shown, 1, true) ~= nil, said)
  end
end

--- What `foo` (the file `file`, a `.tl` or a `.d.tl` that declares itself a binding) requires is reached as what a
--- source requires is: a caller is checked against it, so a broken module only it requires stops the run.
local function broken_file_stops_a_file_run(tmp: string, file: string)
  local record_text = 'local types = require("types")\nlocal record Foo\n  answer: types.N\nend\n'
  local foo = if file == "foo.d.tl" then "--- @kind binding\n" .. record_text .. "return Foo\n" else record_text .. "return Foo\n" end
  local root = tree_of(tmp, "declared-" .. file, {
    ["good.tl"] = 'local foo = require("foo")\nprint(foo.answer)\n',
    [file] = foo,
    ["types.tl"] = 'local record types\n  type N = integer\nend\nlocal n: integer = "s"\nprint(n)\nreturn types\n',
  })
  local result = run_in(root, "good.tl")
  local said = tostring(result.stdout) .. tostring(result.stderr)
  assert(result.code == 4 and (result.stderr or ""):find("types.tl: the compiler refused it", 1, true) ~= nil and
      (result.stderr or ""):find("left out", 1, true) == nil, said)
end

local function test_a_broken_file_a_declaration_requires_stops_a_file_run(tmp: string)
  broken_file_stops_a_file_run(tmp, "foo.d.tl")
end

--- A type-only module is a `.tl`, whose requires are reached the same way.
local function test_a_broken_file_a_type_module_requires_stops_a_file_run(tmp: string)
  broken_file_stops_a_file_run(tmp, "foo.tl")
end

--- Files alike are one source to the build; each broken one is told of.
local function test_each_broken_file_of_one_source_is_told(tmp: string)
  local root = tree_of(tmp, "alike", { ["good.tl"] = 'print("ok")\n', ["bad.tl"] = SYNTAX_ERROR,
    ["copy.tl"] = SYNTAX_ERROR })
  local result = run_in(root, "good.tl")
  local stderr = result.stderr or ""
  assert(result.code == 0 and result.stdout == "ok\n" and
      stderr:find("warning: bad.tl is left out of this run, which does not require it: bad.tl:1:21:", 1, true) ~= nil and
      stderr:find("warning: copy.tl is left out of this run, which does not require it: copy.tl:1:21:", 1, true) ~= nil,
    tostring(result.stdout) .. stderr)
end

--- Runs `file` in `root` as this program, building the tree as [`run_in`] does.
local function run_new_in(root: string, file: string): Child.Result
  local env = Test.environment()
  env["COSMIC_BUILD_CACHE"] = "0"
  env["COSMIC_STANDALONE"] = "0"
  local started = Test.cosmic({ file }, { cwd = root, env = env,
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
  return (assert(Child.run(started.argv, started.options)))
end

--- The file run with the checker: a broken sibling it does not reach is left out in the checker's words, one it reaches
--- stops the run with them, and a file that is whole runs.
local function test_a_file_run_with_the_checker_is_told_a_refusal_in_its_words(tmp: string)
  local root = tree_of(tmp, "new", { ["good.tl"] = 'print("ok")\n', ["bad.tl"] = TYPE_ERROR,
    ["other.tl"] = 'local b = require("bad")\nprint(b)\n' })
  local result = run_new_in(root, "good.tl")
  local said = tostring(result.stdout) .. tostring(result.stderr)
  assert(result.code == 0 and result.stdout == "ok\n", said)
  assert((result.stderr or ""):find("warning: bad.tl is left out of this run, which does not require it: bad.tl:1:", 1, true) ~= nil and
      (result.stderr or ""):find("(not_assignable)", 1, true) ~= nil, said)
  local needing = tree_of(tmp, "new-needed", { ["good.tl"] = 'local b = require("bad")\nprint(b)\n', ["bad.tl"] = TYPE_ERROR })
  local stopped = run_new_in(needing, "good.tl")
  local stopped_said = tostring(stopped.stdout) .. tostring(stopped.stderr)
  assert(stopped.code == 4 and stopped.stdout == "" and (stopped.stderr or ""):find("bad.tl: the compiler refused it", 1, true) ~= nil and
      (stopped.stderr or ""):find("(not_assignable)", 1, true) ~= nil, stopped_said)
end

--- A script's `#!/usr/bin/env cosmic` first line is skipped, as Lua skips it, and the lines after it keep their numbers: the
--- run's output, a runtime error's line and a refusal's line are the file's.
local function test_a_script_with_a_hashbang_line_runs_and_keeps_its_line_numbers(tmp: string)
  local hashbang = "#!/usr/bin/env cosmic\n"
  local root = tree_of(tmp, "hashbang", {
    ["ok.tl"] = hashbang .. 'print("ran")\n',
    ["fails.tl"] = hashbang .. 'local n: integer = 1\nerror("boom " .. tostring(n))\n',
    ["refused.tl"] = hashbang .. '\nlocal n: integer = "s"\nreturn n\n',
  })
  local ran = run_in(root, "ok.tl")
  assert(ran.code == 0 and ran.stdout == "ran\n", tostring(ran.stdout) .. tostring(ran.stderr))
  local failed = run_in(root, "fails.tl")
  assert(failed.code ~= 0 and (failed.stderr or ""):find("fails:3: boom 1", 1, true) ~= nil, tostring(failed.stderr))
  local refused = run_in(root, "refused.tl")
  assert(refused.code == 4 and (refused.stderr or ""):find("refused.tl:3:", 1, true) ~= nil and
      (refused.stderr or ""):find("(not_assignable)", 1, true) ~= nil, tostring(refused.stderr))
end

--- A file that is Lua is not run, nor is any file that is not Teal: cosmic runs Teal, checked, and says so with
--- what to do, before it builds anything or runs a word of the file.
local function test_a_lua_file_is_refused_and_not_run(tmp: string)
  local root = tmp .. "/lua"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/hello.lua", 'print("ran as lua")\n'))
  assert(Fs.write(root .. "/notes.txt", "words\n"))
  for _, named in ipairs({ "hello.lua", "./hello.lua", root .. "/hello.lua" }) do
    local result = run_in(root, named)
    assert(result.code == 5 and result.stdout == "", named .. ": " .. tostring(result.stdout) ..
        tostring(result.stderr))
    local said = result.stderr or ""
    assert(said:find("is Lua, and cosmic runs Teal, checked", 1, true) ~= nil and
        said:find("rename it to hello.tl", 1, true) ~= nil and said:find("cosmic fix", 1, true) ~= nil, said)
  end
  local other = run_in(root, "./notes.txt")
  assert(other.code == 5 and other.stdout == "" and
      (other.stderr or ""):find("is not a Teal source: cosmic runs a file that ends in .tl", 1, true) ~= nil,
    tostring(other.stderr))
end

--- A folder that holds a main.tl runs that file with the words after it, in a tree run and in a
--- standalone one, and a verb of the same name comes first.
local function test_a_folder_runs_its_main(tmp: string)
  local body = 'return function(argv: {string}): integer\n  print(argv[0], table.unpack(argv))\n  return #argv\nend\n'
  local root = tree_of(tmp, "folders", { ["cmd/hi/main.tl"] = 'local word = require("word")\nprint(word)\n' .. body,
    ["word.tl"] = 'local word: string = "own"\nreturn word\n', ["build/main.tl"] = body })
  local function said(line: {string}, code: integer, out: string, alone?: string)
    local env = Test.environment()
    if alone ~= nil then env["COSMIC_STANDALONE"] = alone end
    local started = Test.cosmic(line, { cwd = root, env = env, stdout = "capture", stderr = "capture",
      timeout_ns = Clock.seconds(60) })
    local result = assert(Child.run(started.argv, started.options))
    assert(result.code == code and result.stdout == out,
      table.concat(line, " ") .. ": " .. tostring(result.stdout) .. tostring(result.stderr))
  end
  said({ "cmd/hi", "a", "--help" }, 2, "own\ncmd/hi/main.tl\ta\t--help\n")
  said({ "./cmd/hi/" }, 0, "own\n./cmd/hi/main.tl\n")
  said({ "./build", "a" }, 1, "./build/main.tl\ta\n")
  said({ "--standalone", "build", "a" }, 1, "build/main.tl\ta\n")
  said({ "./build", "a" }, 1, "./build/main.tl\ta\n", "1")
  -- A standalone run finds no module of the project.
  said({ "cmd/hi" }, 4, "", "1")
  local verb = run_in(root, "build")
  assert((verb.stdout or ""):find("/bin/hi", 1, true) ~= nil or
      (verb.stderr or ""):find("build: ", 1, true) ~= nil, tostring(verb.stdout) .. tostring(verb.stderr))
end

--- A word that names no program is refused with what to run instead.
local function test_a_folder_without_a_main_says_what_to_run(tmp: string)
  local root = tree_of(tmp, "none", { ["cmd/hi/main.tl"] = "return 0\n", ["sub/one/main.tl"] = "return 0\n",
    ["sub/two/main.tl"] = "return 0\n",
    ["lib/a.tl"] = "return 1\n", ["hi/a.tl"] = "return 1\n", ["dir.tl/main.tl"] = "return 0\n",
    ["cmd/main.tl"] = "return 0\n", ["empty.tl/a.txt"] = "" })
  local cases: {string:string} = {
    ["sub"] = "sub is a folder with no main.tl, so it is not a program; the programs in it: sub/one, sub/two\n",
    ["lib"] = "lib is a folder with no main.tl, so it is not a program: name a .tl file in it, or write its main.tl\n",
    ["hi/"] = "hi/ is a folder with no main.tl, so it is not a program; did you mean cmd/hi?\n",
    ["."] = ". is a folder with no main.tl, so it is not a program; the programs in it: ./cmd, ./dir.tl\n",
    ["empty.tl"] = "empty.tl is a folder with no main.tl, so it is not a program: name a .tl file in it, or",
    ["cmd/no"] = "cmd/no: No such file or directory\n",
  }
  for word, why in pairs(cases) do
    local result = run_in(root, word)
    assert(result.code == 5 and (result.stderr or ""):find(why, 1, true) ~= nil, word .. ": " .. tostring(result.stderr))
  end
end

--- A `.lua` file beside a Teal module is no module of the program: the build stages Teal, so a `require` of it is
--- refused as any module the project does not have.
local function test_a_lua_module_beside_a_teal_one_is_no_module(tmp: string)
  local root = tmp .. "/beside"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/helper.lua", "return { answer = 42 }\n"))
  assert(Fs.write(root .. "/main.tl", 'local Helper = require("helper")\nprint(Helper.answer)\n'))
  local result = run_in(root, "main.tl")
  assert(result.code == 4 and result.stdout == "", tostring(result.stdout) .. tostring(result.stderr))
  assert((result.stderr or ""):find("helper", 1, true) ~= nil, tostring(result.stderr))
end

--- `--standalone` takes the file's name as it is given, and checks and compiles what it holds as Teal whatever it is
--- called: a `.lua` file with Lua's looseness is refused by the checker, not run as Lua.
local function test_a_lua_file_run_standalone_is_checked_as_teal(tmp: string)
  local file = tmp .. "/loose.lua"
  assert(Fs.write(file, "local function twice(n) return n * 2 end\nprint(twice(21))\n"))
  local started = Test.cosmic({ "--standalone", file }, { env = Test.environment(),
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.code == 4 and result.stdout == "" and (result.stderr or ""):find("param_untyped", 1, true) ~= nil,
    tostring(result.stdout) .. tostring(result.stderr))
end

local BAD_TEMPLATE <const> = "oops\n"

--- A file that no file of the run reaches but that stops the build around it is told apart from the file run: the
--- run says `--standalone` runs the file alone.
local function test_a_refused_file_beside_the_one_run_names_standalone(tmp: string)
  local root = tree_of(tmp, "beside", { ["x.tl"] = 'print("hi")\n', ["a.tmpl"] = BAD_TEMPLATE })
  local result = run_in(root, "x.tl")
  local said = tostring(result.stdout) .. tostring(result.stderr)
  assert(result.code == 4, said)
  assert((result.stderr or ""):find("a.tmpl:1:1: a template starts with", 1, true) ~= nil, said)
  assert((result.stderr or ""):find("cosmic --standalone x.tl", 1, true) ~= nil, said)
  assert((result.stderr or ""):find("COSMIC_STANDALONE=1", 1, true) ~= nil, said)
end

--- The hint is wrong where the run file requires a project module, directly or through another, and where the refused
--- file is the one run: `--standalone` finds no project module.
local function test_the_standalone_hint_is_left_off_where_it_would_not_work(tmp: string)
  local cases: {string: {string:string}} = {
    direct = { ["x.tl"] = 'local a = require("a")\nprint(a)\n', ["a.tmpl"] = BAD_TEMPLATE },
    stray = { ["x.tl"] = 'local b = require("b")\nprint(b)\n', ["b.tl"] = "return 1\n",
      ["a.tmpl"] = BAD_TEMPLATE },
    long = { ["x.tl"] = 'local b = require("b")\nprint(b)\n', ["b.tl"] = 'return require("a")\n',
      ["a.tmpl"] = BAD_TEMPLATE },
    itself = { ["x.tl"] = SYNTAX_ERROR },
  }
  for name, files in pairs(cases) do
    local result = run_in(tree_of(tmp, name, files), "x.tl")
    assert(result.code == 4, name .. ": " .. tostring(result.stderr))
    assert((result.stderr or ""):find("--standalone", 1, true) == nil, name .. ": " .. tostring(result.stderr))
  end
end

--- A file run that requires only the standard library keeps the hint.
local function test_the_standalone_hint_stays_for_a_file_that_requires_only_cosmic(tmp: string)
  local root = tree_of(tmp, "stdlib", { ["x.tl"] = 'local Fs = require("cosmic.fs")\nprint(Fs.basename("a/b"))\n',
    ["a.tmpl"] = BAD_TEMPLATE })
  local result = run_in(root, "x.tl")
  assert(result.code == 4 and (result.stderr or ""):find("cosmic --standalone x.tl", 1, true) ~= nil,
    tostring(result.stderr))
end

--- A file run that requires a module of a project from below its root, or from outside it, builds a smaller tree,
--- which holds no such module: the refusal names the tree it built and the rule that chose it.
local function test_a_require_the_tree_does_not_hold_names_the_tree_and_its_rule(tmp: string)
  local root = tree_of(tmp, "rooted", { ["m.tl"] = "local record M\n  n: integer\nend\nlocal m: M = { n = 1 }\nreturn m\n",
    ["scratch/x.tl"] = 'local m = require("m")\nprint(m.n)\n' })
  assert(Fs.mkdirs(tmp .. "/elsewhere"))
  local from_root = run_in(root, "scratch/x.tl")
  assert(from_root.code == 0 and from_root.stdout == "1\n", tostring(from_root.stdout) .. tostring(from_root.stderr))
  local below = run_in(root .. "/scratch", "x.tl")
  local said = tostring(below.stderr)
  assert(below.code == 4 and said:find("(require_unknown)", 1, true) ~= nil, said)
  assert(said:find("this run found modules in the tree [^\n]*/rooted/scratch, the working directory, which holds the file; " ..
      "a module is named from the tree's root, so if the file belongs to a project elsewhere, run it from that " ..
      "project's root\n") ~= nil, said)
  local outside = run_in(tmp .. "/elsewhere", root .. "/scratch/x.tl")
  said = tostring(outside.stderr)
  assert(outside.code == 4 and said:find("this run found modules in the tree [^\n]*/rooted/scratch, the file's own directory, " ..
      "since the working directory does not hold the file;") ~= nil, said)
end

--- A file run from `/`, as cron and a service start one, builds the file's own directory, and a refusal says so.
local function test_a_file_run_from_the_root_directory_builds_its_own_directory(tmp: string)
  local root = tree_of(tmp, "lone", { ["m.tl"] = "local record M\n  n: integer\nend\nlocal m: M = { n = 1 }\nreturn m\n",
    ["x.tl"] = 'local m = require("m")\nprint(m.n)\n', ["y.tl"] = 'local _ = require("nowhere")\n' })
  local result = run_in("/", root .. "/x.tl")
  assert(result.code == 0 and result.stdout == "1\n", tostring(result.stdout) .. tostring(result.stderr))
  local missing = run_in("/", root .. "/y.tl")
  local said = tostring(missing.stderr)
  assert(missing.code == 4 and said:find("/lone, the file's own directory, since the working directory is `/`;", 1, true) ~= nil,
    said)
end

--- A refusal of another code gets no tree hint: the tree held every module the file names.
local function test_the_tree_hint_is_left_off_a_refusal_of_another_code(tmp: string)
  local result = run_in(tree_of(tmp, "typed", { ["x.tl"] = TYPE_ERROR }), "x.tl")
  assert(result.code == 4 and (result.stderr or ""):find("this run found modules in the tree", 1, true) == nil,
    tostring(result.stderr))
end

--- A file run that starts itself again by [`Proc.relaunch_command`] runs the same file with the words it gives: the
--- relaunch's `argv` alone starts cosmic, whose dispatcher would take the program's own word for a verb.
local function test_a_file_run_relaunched_with_its_script_runs_the_file_again(tmp: string)
  local root = tree_of(tmp, "relaunched", { ["r.tl"] = [[
local Child = require("cosmic.child")
local Proc = require("cosmic.proc")
return function(argv: {string}): integer
  if argv[1] == "shard" then
    print("shard of " .. tostring(arg[0]))
    return 0
  end
  local again, env, fds, cwd = Proc.relaunch_command({ "shard" })
  if again == nil then error(tostring(env)) end
  local result = assert(Child.run(again, { timeout_ns = Child.FOREVER, env = env, fds = fds, cwd = cwd,
    stdout = "capture", stderr = "capture" }))
  print(assert(Proc.relaunch()).script)
  print(result.code, result.stdout, result.stderr)
  return 0
end
]] })
  local result = run_in(root, "r.tl")
  local said = tostring(result.stdout) .. tostring(result.stderr)
  local script = said:match("^([^\n]+)\n")
  assert(result.code == 0 and script ~= nil and script:sub(1, 1) == "/" and script:sub(-#"/relaunched/r.tl") ==
      "/relaunched/r.tl", said)
  assert(said:find("0\tshard of " .. script .. "\n", 1, true) ~= nil, said)
end

--- A file below its project's root, relaunched from another working directory, reaches the project's modules when the
--- child starts in the directory [`Proc.relaunch_command`] answers: started where the parent now is, it would build
--- another tree.
local function test_a_relaunched_file_run_started_in_its_cwd_builds_the_same_tree(tmp: string)
  local root = tree_of(tmp, "below", {
    ["lib/w.tl"] = "local record W\n  word: string\nend\nlocal w: W = { word = \"from lib\" }\nreturn w\n",
    ["tools/r.tl"] = [[
local Child = require("cosmic.child")
local Proc = require("cosmic.proc")
local sys = require("cosmic.sys")
local w = require("lib.w")
return function(argv: {string}): integer
  if argv[1] == "shard" then
    print("shard " .. w.word)
    return 0
  end
  assert(sys.chdir("tools"))
  local again, env, fds, cwd = Proc.relaunch_command({ "shard" })
  if again == nil then error(tostring(env)) end
  local result = assert(Child.run(again, { timeout_ns = Child.FOREVER, env = env, fds = fds, cwd = cwd,
    stdout = "capture", stderr = "capture" }))
  print(result.code, result.stdout, result.stderr)
  return 0
end
]],
  })
  local result = run_in(root, "tools/r.tl")
  local said = tostring(result.stdout) .. tostring(result.stderr)
  assert(result.code == 0 and said:find("0\tshard from lib\n", 1, true) ~= nil, said)
end

--- `script` names a file run's file alone: under `-e` and `--standalone`, which build no tree, it is nil.
local function test_script_is_nil_outside_a_file_run(tmp: string)
  local check = 'local Proc = require("cosmic.proc")\nprint(assert(Proc.relaunch()).script == nil)\n'
  assert(Fs.mkdirs(tmp .. "/alone"))
  assert(Fs.write(tmp .. "/alone/s.tl", check))
  for _, words in ipairs({ { "-e", check }, { "--standalone", "s.tl" } }) do
    local started = Test.cosmic(words, { cwd = tmp .. "/alone", env = Test.environment(),
      stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
    local result = assert(Child.run(started.argv, started.options))
    assert(result.code == 0 and result.stdout == "true\n", table.concat(words, " ") .. ": " .. tostring(result.stdout) ..
        tostring(result.stderr))
  end
end

--- How many builds of the tree at `root` its working database records ([`work.record`]): a run that builds the tree
--- records one, and one that runs the last build's projection records none.
local function builds_of(root: string): integer
  local Sqlite = require("cosmic.sqlite")
  local layout = require("internal.build.paths").resolve(root, Test.environment())
  local db = assert(Sqlite.open(layout.working))
  local rows = assert(db:rows("SELECT count(*) FROM builds"))
  local _, _ = db:close()
  return assert(rows[1]):integer(1)
end

--- A run of a tree nothing in has moved since its last good run runs the projection that run wrote, building nothing;
--- an edit to a module the file requires builds the tree again, and the run says what the edit says.
local function test_an_unchanged_tree_runs_its_last_build(tmp: string)
  local root = tree_of(tmp, "unchanged", { ["lib.tl"] = LIB_ONE,
    ["main.tl"] = 'local lib = require("lib")\nprint(lib.word)\n' })
  local first = run_in(root, "main.tl")
  assert(first.code == 0 and first.stdout == "one\n", tostring(first.stdout) .. tostring(first.stderr))
  local built = builds_of(root)
  local second = run_in(root, "main.tl")
  assert(second.code == 0 and second.stdout == "one\n", tostring(second.stdout) .. tostring(second.stderr))
  assert(builds_of(root) == built, "a run of an unchanged tree built it")
  assert(Fs.write(root .. "/lib.tl", (LIB_ONE:gsub('"one"', '"two"'))))
  local edited = run_in(root, "main.tl")
  assert(edited.code == 0 and edited.stdout == "two\n", tostring(edited.stdout) .. tostring(edited.stderr))
  assert(builds_of(root) == built + 1, "a run of an edited tree did not build it")
end

--- Runs `file` in `root` as [`run_in`] does, stopped after `limit_ns`.
local function run_within(root: string, file: string, limit_ns: integer): Child.Result
  local env = Test.environment()
  env["COSMIC_BUILD_CACHE"] = "0"
  env["COSMIC_STANDALONE"] = "0"
  local started = Test.cosmic({ file }, { cwd = root, env = env,
    stdout = "capture", stderr = "capture", timeout_ns = limit_ns })
  return (assert(Child.run(started.argv, started.options)))
end

--- A run of a tree nothing in has moved since its last good run does not wait for another run that holds the working
--- database's write lock, as a build does: it reads what that run last committed and runs the projection it finds
--- standing, building nothing. Here this test is that other run. An edit makes the run wait for the lock, since only
--- a build under it can say what the edit does, and the run says it once the lock is free.
local function test_an_unchanged_tree_runs_while_another_run_holds_its_lock(tmp: string)
  local Sqlite = require("cosmic.sqlite")
  local root = tree_of(tmp, "held", { ["lib.tl"] = LIB_ONE, ["main.tl"] = 'local lib = require("lib")\nprint(lib.word)\n' })
  local first = run_in(root, "main.tl")
  assert(first.code == 0 and first.stdout == "one\n", tostring(first.stdout) .. tostring(first.stderr))
  local built = builds_of(root)
  local writer_db = assert(Sqlite.open(require("internal.build.paths").resolve(root, Test.environment()).working,
    { writable = true }))
  local ok, failure = pcall(function()
    assert(writer_db:exec("BEGIN IMMEDIATE"))
    local held = run_within(root, "main.tl", Clock.seconds(10))
    local said = tostring(held.stdout) .. tostring(held.stderr)
    assert(not held.timed_out, "waited for the lock: " .. said)
    assert(held.code == 0 and held.stdout == "one\n", said)
    assert(Fs.write(root .. "/lib.tl", (LIB_ONE:gsub('"one"', '"two"'))))
    local edited = run_within(root, "main.tl", Clock.seconds(3))
    assert(edited.timed_out, "an edited tree ran without the lock: " .. tostring(edited.stdout) .. tostring(edited.stderr))
  end)
  local _, _ = writer_db:exec("ROLLBACK")
  local _, _ = writer_db:close()
  if not ok then error(failure, 0) end
  assert(builds_of(root) == built, "a run under another's lock built the tree")
  local freed = run_in(root, "main.tl")
  assert(freed.code == 0 and freed.stdout == "two\n", tostring(freed.stdout) .. tostring(freed.stderr))
end

--- A run that left a broken sibling out builds the tree on every run, so each says the warning again.
local function test_a_left_out_sibling_is_told_on_every_run(tmp: string)
  local root = tree_of(tmp, "left", { ["good.tl"] = 'print("ok")\n', ["bad.tl"] = TYPE_ERROR })
  for _ = 1, 2 do
    local result = run_in(root, "good.tl")
    local said = tostring(result.stdout) .. tostring(result.stderr)
    assert(result.code == 0 and result.stdout == "ok\n", said)
    assert((result.stderr or ""):find("warning: bad.tl is left out of this run", 1, true) ~= nil, said)
  end
end

--- What a run left out keeps its last good documentation, for as long as its file is in the tree: a broken module, what
--- requires it, the uses each makes of the others and the links other files make to it. The next whole build leaves
--- nothing of it behind.
local function test_a_left_out_module_keeps_its_last_good_documentation(tmp: string)
  local function lib(name: string, before: string, value: string): string
    return "--- The module " .. name .. ".\n" .. before .. "local record M\nend\n--- Answers of " .. name ..
      ".\nfunction M." .. name .. "(): integer return " .. value .. " end\nreturn M\n"
  end
  local bad <const> = 'local Good = require("good")\n'
  local root = tree_of(tmp, "kept", { ["good.tl"] = lib("one", "", "1"), ["bad.tl"] = lib("two", bad, "Good.one()"),
    ["leans.tl"] = lib("three", 'local Bad = require("bad")\n', "Bad.two()"),
    ["kit/leans.tl"] = lib("five", 'local Bad = require("bad")\n', "Bad.two()"),
    ["linker.tl"] = lib("four", "-- See [`bad.two`] and [`good.one`].\n", "4"):gsub("return M\n$",
      "--- Tried by a test alone.\nfunction M.tried(): integer return 4 end\nreturn M\n"),
    ["late.tl"] = lib("six", "-- See [`bad.two`].\n", "6"),
    ["leans_test.tl"] = 'local Bad = require("bad")\nlocal Linker = require("linker")\n' ..
      'local function test_both()\n  assert(Bad.two() < Linker.tried())\nend\ntest_both()\n',
    ["main.tl"] = 'print(require("good").one() - require("linker").four() + 4)\n' })
  local readme <const> = "# Notes\n\n[`kit.leans`] uses [`bad.two`].\nSee [it](bad.two), [it](good.one).\n"
  assert(Fs.write(root .. "/README.md", readme))
  local function said(words: {string}): string
    local env = Test.environment()
    -- `cosmic test` cannot hold workers of its own inside this one's sandbox.
    env["COSMIC_TEST_SANDBOX"] = "0"
    local started = Test.cosmic(words, { cwd = root, env = env, stdout = "capture", stderr = "capture",
      timeout_ns = Clock.seconds(60) })
    local result = assert(Child.run(started.argv, started.options))
    return tostring(result.stdout) .. tostring(result.stderr)
  end
  local left = require("internal.build.paths").resolve(root, Test.environment()).left
  local function expect(words: {string}, wanted: string, held: boolean)
    local got = said(words)
    assert((got:find(wanted, 1, true) ~= nil) == held, table.concat(words, " ") .. " said " .. got)
  end
  assert(run_in(root, "main.tl").code == 0)
  assert(not assert(Fs.status(left)).exists, "a whole build kept rows of a module left out")
  assert(Fs.write(root .. "/bad.tl", lib("two", bad, 'Good.one() + "x"')))
  -- The second run replaces a projection that holds the broken module's rows no more.
  for _, value in ipairs({ "1", "4" }) do
    assert(Fs.write(root .. "/good.tl", lib("one", "", value)))
    local ran = run_in(root, "main.tl")
    assert(ran.code == 0 and ran.stdout == value .. "\n", tostring(ran.stdout) .. tostring(ran.stderr))
    expect({ "docs", "bad.two" }, "Answers of two.", true)
    expect({ "docs", "leans.three" }, "Answers of three.", true)
    expect({ "uses", "good.one" }, "bad.tl:", true)
    expect({ "uses", "bad.two" }, "leans.tl:", true)
    expect({ "uses", "kit.leans" }, "README.md:3: link kit.leans\n", true)
    expect({ "uses", "bad.two" }, "README.md:3: link bad two\n", true)
    expect({ "uses", "bad.two" }, "\nlinker.tl:2: link bad two\n", true)
    expect({ "docs", "bad.two" }, "linked from 4; ", true)
    -- The modules left out alone use it.
    expect({ "uses", "--unused" }, "good.tl:", false)
    expect({ "uses", "--unused" }, "leans.tl:", true)
    expect({ "uses", "--unused" }, "M.tried (used by tests)", true)
  end
  -- A module that breaks after one it links to keeps that link.
  assert(Fs.write(root .. "/late.tl", lib("six", "-- See [`bad.two`].\n", '6 + "x"')))
  assert(Fs.write(root .. "/good.tl", lib("one", "", "7")))
  assert(run_in(root, "main.tl").code == 0)
  expect({ "docs", "late.six" }, "Answers of six.", true)
  expect({ "uses", "bad.two" }, "\nlate.tl:2: link bad two\n", true)
  -- A link follows its line, goes with it, and names what its target does now.
  assert(Fs.write(root .. "/README.md", "\n" .. readme:gsub("%[`kit.leans`%]", "It", 1):gsub("%[`bad.two`%]", "[`good.one`]", 1) ..
      "[`bad.two`]\n"))
  assert(Fs.write(root .. "/good.tl", lib("one", "", "6")))
  assert(run_in(root, "main.tl").code == 0)
  expect({ "uses", "bad.two" }, "README.md:4:", false)
  expect({ "uses", "bad.two" }, "README.md:6: link bad two\n", true)
  expect({ "uses", "bad.two" }, "README.md:5: link bad two\n", true)
  expect({ "uses", "kit.leans" }, "README.md:", false)
  -- `cosmic test` refuses the broken module where a file run leaves it out.
  assert(Fs.write(root .. "/good.tl", lib("one", "", "5")))
  expect({ "test" }, "bad.tl:", true)
  expect({ "docs", "bad.two" }, "Answers of two.", true)
  expect({ "docs", "leans.three" }, "Answers of three.", true)
  -- Its file gone, a module is none of the tree's, though nothing the projection holds has moved.
  assert(run_in(root, "main.tl").code == 0)
  assert(Fs.remove(root .. "/leans.tl"))
  assert(Fs.remove(root .. "/kit/leans.tl"))
  assert(Fs.remove(root .. "/leans_test.tl"))
  assert(run_in(root, "main.tl").code == 0)
  expect({ "docs", "leans.three" }, "Answers of three.", false)
  expect({ "docs", "bad.two" }, "Answers of two.", true)
  -- One that breaks as the module it links to is whole again keeps the link too.
  assert(Fs.write(root .. "/late.tl", lib("six", "-- See [`bad.two`].\n", "6")))
  assert(run_in(root, "main.tl").code == 0)
  assert(Fs.write(root .. "/bad.tl", lib("two", bad, "Good.one()")))
  assert(Fs.write(root .. "/late.tl", lib("six", "-- See [`bad.two`].\n", '6 + "x"')))
  assert(run_in(root, "main.tl").code == 0)
  expect({ "uses", "bad.two" }, "\nlate.tl:2: link bad two\n", true)
  assert(Fs.write(root .. "/late.tl", lib("six", "-- See [`bad.two`].\n", "6")))
  assert(run_in(root, "main.tl").code == 0)
  assert(not assert(Fs.status(left)).exists, "a whole build left the kept rows behind")
  -- The tree a lookup last answered from whole is there again once the module added since, and broken, is deleted.
  assert(Fs.remove(root .. "/bad.tl"))
  expect({ "docs", "good.one" }, "Answers of one.", true)
  assert(Fs.write(root .. "/bad.tl", lib("two", bad, "Good.one()")))
  assert(run_in(root, "main.tl").code == 0)
  assert(Fs.write(root .. "/bad.tl", lib("two", bad, 'Good.one() + "x"')))
  assert(run_in(root, "main.tl").code == 0)
  expect({ "docs", "bad.two" }, "Answers of two.", true)
  assert(Fs.remove(root .. "/bad.tl"))
  expect({ "docs", "bad.two" }, "Answers of two.", false)
end

--- A tree whose projection is gone since its last good run builds it again.
local function test_a_run_whose_projection_is_gone_builds_again(tmp: string)
  local root = tree_of(tmp, "gone", { ["lib.tl"] = LIB_ONE, ["main.tl"] = 'local lib = require("lib")\nprint(lib.word)\n' })
  local first = run_in(root, "main.tl")
  assert(first.code == 0 and first.stdout == "one\n", tostring(first.stdout) .. tostring(first.stderr))
  local built = builds_of(root)
  assert(Fs.remove(require("internal.build.paths").resolve(root, Test.environment()).projection))
  local again = run_in(root, "main.tl")
  assert(again.code == 0 and again.stdout == "one\n", tostring(again.stdout) .. tostring(again.stderr))
  assert(builds_of(root) == built + 1, "a run whose projection was gone did not build the tree")
end

--- A record type written in braces is one type in every file of a tree: a module's function that takes and returns
--- `{x: number, y: number}` meets the braces its caller writes, in any order of the fields, and a literal of no written
--- type fits it by its fields.
local function test_a_record_in_braces_is_one_type_across_the_files_of_a_tree(tmp: string)
  local geo = "local record Geo\n  dist: function(a: {x: number, y: number}, b: {y: number, x: number}): number\n" ..
    "  origin: function(): {x: number, y: number}\nend\n" ..
    "function Geo.dist(a: {x: number, y: number}, b: {y: number, x: number}): number\n" ..
    "  return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2)\nend\n" ..
    "function Geo.origin(): {x: number, y: number}\n  return { x = 0, y = 0 }\nend\nreturn Geo\n"
  local main = "local Geo = require(\"lib.geo\")\nlocal p: {y: number, x: number} = { x = 3, y = 4 }\n" ..
    "print(Geo.dist(Geo.origin(), p))\nlocal t = { x = 0.0, y = 0.0 }\nprint(Geo.dist(t, p))\n"
  local result = run_in(tree_of(tmp, "shapes", { ["lib/geo.tl"] = geo, ["main.tl"] = main }), "main.tl")
  assert(result.code == 0 and result.stdout == "5.0\n5.0\n", tostring(result.stdout) .. tostring(result.stderr))
end
