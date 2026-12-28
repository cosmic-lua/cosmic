--- [`cosmic.load`] and [`cosmic.teal`] in a test of a project, in the sandbox that a run of its tests makes.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")

Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" }, { calls = "nest" } } }

--- A project's test has the checker, the library's text and that of the project's modules with no word in its policy.
local function test_a_test_of_a_project_loads_a_file(tmp: string)
  assert(Fs.mkdirs(tmp .. "/lib"))
  assert(Fs.write(tmp .. "/lib/parts.tl", "local record Parts\n  type View = function(text: string): string\n  mut count: integer\nend\n" ..
      "Parts.count = 0\nreturn Parts\n"))
  assert(Fs.write(tmp .. "/lib/help.tl", 'local record Help\n  word: string\nend\nlocal help: Help = { word = "!" }\nreturn help\n'))
  -- The types of `lib.use` are of `lib.types`, whose own are of `lib.deep`, which nothing loads.
  assert(Fs.write(tmp .. "/lib/deep.tl", "local record Deep\n  n: integer\nend\nreturn Deep\n"))
  assert(Fs.write(tmp .. "/lib/types.tl", 'local type Deep = require("lib.deep")\nlocal record Types\n  deep: Deep\nend\nreturn Types\n'))
  assert(Fs.write(tmp .. "/lib/use.tl", 'local type Types = require("lib.types")\nlocal record Use\n' ..
      "  type View = function(types: Types): integer\nend\nreturn Use\n"))
  assert(Fs.write(tmp .. "/two.tl", 'local type Deep = require("lib.deep")\nlocal type Types = require("lib.types")\n' ..
      "return function(types: Types): integer local deep: Deep = types.deep return deep.n end\n"))
  assert(Fs.write(tmp .. "/one.tl", 'local Help = require("lib.help")\nlocal Parts = require("lib.parts")\n' ..
      "return function(text: string): string return text .. Help.word .. tostring(Parts.count) end\n"))
  assert(Fs.write(tmp .. "/one_test.tl", [==[
local Load = require("cosmic.load")
local Parts = require("lib.parts")
local Teal = require("cosmic.teal")
local Test = require("cosmic.test")
Test.policy{ grants = { { path = "one.tl", letters = "r" }, { path = "lib/help.tl", letters = "r" },
  { path = "two.tl", letters = "r" } } }
local type Use = require("lib.use")
local DEEP <const> = Load.file_of("Use.View")
local VIEW <const> = Load.file_of("Parts.View")
local function test_it_loads()
  Parts.count = 5
  local view, why = VIEW:load("one.tl")
  assert(view ~= nil, tostring(why))
  assert(view("hi") == "hi!5", view("hi"))
end
local function test_it_loads_types_of_types()
  local view, why = DEEP:load("two.tl")
  assert(view ~= nil, tostring(why))
  assert(view({ deep = { n = 5 } }) == 5)
end
local function test_it_checks()
  local found = Teal.check('local Json = require("cosmic.json")\nlocal Parts = require("lib.parts")\n' ..
    'local count: string = Parts.count\nprint(count, Json.null)\n')
  assert(#found == 1 and found[1]!.line == 3, tostring(#found))
end
]==]))
  -- In the sandbox also where this test runs without one. macOS has none for a worker: there it loads without.
  local sandboxed = assert(sys.uname()).sysname ~= "Darwin"
  local env = Test.environment()
  env["COSMIC_TEST_SANDBOX"] = if sandboxed then "1" else "0" end
  local started = Test.cosmic({ "test" }, { cwd = tmp, env = env, stdout = "capture", stderr = "capture",
    timeout_ns = Clock.seconds(60) })
  local ran = assert(Child.run(started.argv, started.options))
  local out = (ran.stdout or "") .. (ran.stderr or "")
  assert(ran.code == 0, out)
  assert(not sandboxed or out:find("sandbox: each worker is held to its inputs", 1, true) ~= nil, out)
end
