--- `cosmic <file>` without a build of the file's tree: the file is checked with only the modules it requires. Run as this
--- program, which a tree run needs whole.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

--- The environment of a file run that neither forces `--standalone` nor forbids it, as a shell gives one (a worker's
--- children are given COSMIC_STANDALONE=1), whose tree, where one is built, is under `home`.
local function file_run_environment(home: string): mut {string:string}
  local env = Test.environment()
  env["COSMIC_STANDALONE"] = ""
  env["COSMIC_BUILD_HOME"] = home
  return env
end

--- `cosmic <file>` runs a file that requires only `cosmic.*` modules as `--standalone` does: no tree is built, its
--- words reach it, and it is still a source run of the module it is: [`Proc.relaunch`] names it as the script to
--- start again.
--- COSMIC_STANDALONE=0 builds the tree around it instead.
local function test_a_file_that_needs_only_the_standard_library_runs_alone(tmp: string)
  local dir = tmp .. "/alone"
  local home = tmp .. "/builds"
  assert(Fs.mkdirs(dir))
  assert(Fs.mkdirs(home))
  local script = dir .. "/script.tl"
  assert(Fs.write(script, [[
local Proc = require("cosmic.proc")
local first = tostring((...))
return function(argv: {string}): integer
  local relaunch = assert(Proc.relaunch())
  print(table.concat(argv, ",") .. "|" .. tostring(relaunch.script) .. "|" .. first)
  return 3
end
]]))
  local resolved = assert(Fs.absolute(script))
  local started = Test.cosmic({ script, "one", "two" }, { cwd = dir, env = file_run_environment(home),
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.code == 3 and result.stdout == "one,two|" .. resolved .. "|one\n",
    tostring(result.stdout) .. tostring(result.stderr))
  assert(#assert(Fs.list(home)) == 0, "a file run that needs no tree built one")
  assert(#assert(Fs.list(dir)) == 1, "a file run that needs no tree wrote beside the file")

  local env = file_run_environment(home)
  env["COSMIC_STANDALONE"] = "0"
  local in_tree = Test.cosmic({ script, "one", "two" }, { cwd = dir, env = env,
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
  local built = assert(Child.run(in_tree.argv, in_tree.options))
  assert(built.code == 3 and built.stdout == "one,two|" .. resolved .. "|one\n",
    tostring(built.stdout) .. tostring(built.stderr))
  assert(#assert(Fs.list(home)) > 0, "COSMIC_STANDALONE=0 built no tree around the file")
end

--- The modules of the tests below: `lib.word` requires `lib.part`, and `lib.broken` is required by none of them.
local PROJECT <const>: {string: string} = {
  ["lib/part.tl"] = 'local record Part\n  word: string\nend\nlocal part: Part = { word = "part" }\nreturn part\n',
  ["lib/word.tl"] = 'local Part = require("lib.part")\nlocal record Word\nend\n' ..
    'function Word.said(): string\n  return Part.word\nend\nreturn Word\n',
  ["lib/broken.tl"] = 'local n: integer = "s"\nreturn n\n',
}

--- Writes `files` below `dir`.
local function put(dir: string, files: {string: string})
  for file, text in pairs(files) do
    assert(Fs.mkdirs(Fs.dirname(dir .. "/" .. file)))
    assert(Fs.write(dir .. "/" .. file, text))
  end
end

--- Runs `file` in `dir`, with its builds under `home`.
local function run(dir: string, home: string, file: string, tree?: boolean): Child.Result
  local env = file_run_environment(home)
  if tree == true then env["COSMIC_STANDALONE"] = "0" end
  local started = Test.cosmic({ file }, { cwd = dir, env = env, stdout = "capture", stderr = "capture",
    timeout_ns = Clock.seconds(60) })
  return (assert(Child.run(started.argv, started.options)))
end

--- A new project below `tmp` with [`PROJECT`]'s modules and `files`, and the folder of its builds.
local function project(tmp: string, files: {string: string}): (string, string)
  local dir, home = tmp .. "/project", tmp .. "/builds"
  assert(Fs.mkdirs(home))
  put(dir, PROJECT)
  put(dir, files)
  return dir, home
end

--- A file that requires modules of its project is checked with them alone: no tree is built, a broken file that it does
--- not require is not told of, and an edit to a module that it reaches through another counts in the next run.
local function test_a_file_runs_with_the_modules_it_requires_and_no_build(tmp: string)
  local dir, home = project(tmp, { ["script.tl"] = 'local Word = require("lib.word")\nprint(Word.said(), arg[0])\n' })
  for _ = 1, 2 do
    local result = run(dir, home, "script.tl")
    assert(result.code == 0 and result.stdout == "part\tscript.tl\n" and result.stderr == "",
      tostring(result.stdout) .. tostring(result.stderr))
  end
  put(dir, { ["lib/part.tl"] = (PROJECT["lib/part.tl"]!:gsub('"part"', '"other"')) })
  local edited = run(dir, home, "script.tl")
  assert(edited.stdout == "other\tscript.tl\n", tostring(edited.stdout) .. tostring(edited.stderr))
  -- `lib.word` did not change, but the type it rests on did.
  put(dir, { ["lib/part.tl"] = "local record Part\n  word: integer\nend\nlocal part: Part = { word = 1 }\nreturn part\n" })
  local refused = run(dir, home, "script.tl")
  assert(refused.code == 4 and (refused.stderr or ""):find("lib/word.tl:", 1, true) ~= nil, tostring(refused.stderr))
  assert(#assert(Fs.list(home)) == 0, "a file run built a tree")
end

--- A run and a build give the program the same: one state for each module, and the place of an error.
local function test_a_run_is_as_that_of_a_build(tmp: string)
  local dir, home = project(tmp, {
    ["lib/count.tl"] = 'local record Count\n  mut n: integer\nend\nlocal count: Count = { n = 0 }\nreturn count\n',
    ["lib/more.tl"] = 'local Count = require("lib.count")\nCount.n = Count.n + 1\nlocal record More\nend\n' ..
      'function More.fail()\n  error("no more")\nend\nreturn More\n',
    ["script.tl"] = 'local Count = require("lib.count")\nlocal More = require("lib.more")\nprint(Count.n)\nMore.fail()\n',
  })
  local alone, built = run(dir, home, "script.tl"), run(dir, home, "script.tl", true)
  assert(alone.code == 1 and alone.stdout == "1\n" and
      (alone.stderr or ""):find('cosmic: at lib/more.tl:6: error("no more")\n', 1, true) ~= nil,
    tostring(alone.stdout) .. tostring(alone.stderr))
  assert(built.code == alone.code and built.stdout == alone.stdout, tostring(built.stdout) .. tostring(built.stderr))
  -- The words of a module, a record's check from another module, and an error that blames the caller.
  put(dir, { ["lib/point.tl"] = 'local Shape = require("cosmic.shape")\nlocal record Point\n  x: integer\nend\n' ..
      'local record M\n  shape: Shape.Typed<Point>\nend\nlocal m: M = { shape = Shape.record_of("Point") }\nreturn m\n',
    ["lib/blame.tl"] = 'local name, second = ...\nprint(name, second)\nlocal record Blame\nend\n' ..
      'function Blame.at(n: any)\n  error("bad " .. tostring(n), 2)\nend\nreturn Blame\n',
    ["blamed.tl"] = 'local Point = require("lib.point")\nlocal Blame = require("lib.blame")\n' ..
      'local point = Point.shape:into({ x = 3 })\nif point ~= nil then print(point.x) end\nBlame.at(1)\n' })
  -- Only a build warns of a broken file.
  assert(Fs.remove(dir .. "/lib/broken.tl"))
  alone, built = run(dir, home, "blamed.tl"), run(dir, home, "blamed.tl", true)
  assert(alone.code == 1 and (alone.stdout or ""):find("\n3\n", 1, true) ~= nil, tostring(alone.stdout) .. tostring(alone.stderr))
  assert(built.stdout == alone.stdout and built.stderr == alone.stderr, tostring(built.stdout) .. tostring(built.stderr) ..
      tostring(alone.stdout) .. tostring(alone.stderr))
end

--- A name the project has no module of is refused with the module it may have meant. One asked for by `pcall` may be
--- absent, and is found once it is there.
local function test_a_module_the_project_does_not_have(tmp: string)
  local dir, home = project(tmp, { ["wrong.tl"] = 'local Part = require("part")\nprint(Part.word)\n',
    ["maybe.tl"] = 'local there, _ = pcall(require, "lib.later")\nprint(there)\n' })
  local wrong = run(dir, home, "wrong.tl")
  assert(wrong.code == 4 and (wrong.stderr or ""):find("did you mean `lib.part` (lib/part.tl)?", 1, true) ~= nil,
    tostring(wrong.stderr))
  assert(run(dir, home, "maybe.tl").stdout == "false\n")
  put(dir, { ["lib/later.tl"] = "return 1\n" })
  local found = run(dir, home, "maybe.tl")
  assert(found.stdout == "true\n", tostring(found.stdout) .. tostring(found.stderr))
end

--- A file that reaches a template or a module with the name of one of the tool's runs in a build of its tree, which
--- makes the one and refuses the other.
local function test_a_module_that_needs_a_build(tmp: string)
  local dir, home = project(tmp, { ["lib/data.tl"] = "local record Data\n  record Page\n    word: string\n  end\nend\nreturn Data\n",
    ["lib/page/init.tmpl"] = "{{type Page from lib.data}}\n<p>{{.word}}</p>\n",
    ["lib/shown.tl"] = 'local Page = require("lib.page")\nlocal kind: string = type(Page)\nreturn kind\n',
    ["page.tl"] = 'local n = require("lib.shown")\nprint(n)\n' })
  local shown, built = run(dir, home, "page.tl"), run(dir, home, "page.tl", true)
  assert(shown.code == 0 and shown.stdout == built.stdout and shown.stderr == built.stderr,
    tostring(shown.stderr) .. tostring(built.stderr))
  assert(#assert(Fs.list(home)) > 0, "the tree was not built")
  put(dir, { ["lang/lexer.tl"] = "return 1\n", ["named.tl"] = 'local n = require("lang.lexer")\nprint(n)\n' })
  local named = run(dir, home, "named.tl")
  assert(named.code == 4 and (named.stderr or ""):find("cosmic has a module `lang.lexer` of its own", 1, true) ~= nil,
    tostring(named.stdout) .. tostring(named.stderr))
  assert(Fs.remove(dir .. "/lang/lexer.tl"))
  put(dir, { ["utf8.tl"] = "return 1\n", ["named.tl"] = 'local n = require("utf8")\nprint(n)\n' })
  local library = run(dir, home, "named.tl")
  assert(library.code == 4 and (library.stderr or ""):find("is named for `utf8`", 1, true) ~= nil,
    tostring(library.stdout) .. tostring(library.stderr))
end

--- A program's main runs in a build of its tree, which has its documentation.
local function test_a_file_that_needs_a_build_runs_in_its_tree(tmp: string)
  local dir, home = project(tmp, { ["cmd/hi/main.tl"] = 'local Word = require("lib.word")\n' ..
      'return function(_argv: {string}): integer\n  print(Word.said())\n  return 0\nend\n',
    ["lib/broken.tl"] = "return 1\n" })
  local result = run(dir, home, "cmd/hi/main.tl")
  assert(result.code == 0 and result.stdout == "part\n", tostring(result.stdout) .. tostring(result.stderr))
  assert(#assert(Fs.list(home)) > 0, "the tree was not built")
end
