--- [`cosmic.load`] in a program that `cosmic` runs from its source.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local type _ = require("cosmic.load")
local Test = require("cosmic.test")

--- The program itself, which builds the tree around the file it runs.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

--- What each program begins with: `try` loads the view and prints what it makes of "hi", or why there is none.
local HEAD <const> = [==[
local Fs = require("cosmic.fs")
local Load = require("cosmic.load")
local Parts = require("lib.parts")
local VIEW <const> = Load.file_of("Parts.View")
local function put(path: string, text: string)
  assert(Fs.write(path, text))
end
local function try(path?: string)
  local view, why = VIEW:load(path or "views/one.tl")
  if view == nil then
    print(why)
  else
    local ran, text = pcall(view, "hi")
    print(ran, text)
  end
end
Parts.count = Parts.count + 1
-- A program must use what it declares.
if Parts.count > 1 then
  put("never", "")
  try()
end
]==]

local PARTS <const> = [==[
local record Parts
  type View = function(text: string): string
  mut count: integer
end
Parts.count = 0
return Parts
]==]

--- What `body` prints as the main file of a project that holds `files`.
local function printed(tmp: string, files: {string: string}, body: string): string
  local all: mut {string: string} = { ["lib/parts.tl"] = PARTS, ["main.tl"] = HEAD .. body }
  for path, text in pairs(files) do
    all[path] = text
  end
  for path, text in pairs(all) do
    assert(Fs.mkdirs(Fs.dirname(tmp .. "/" .. path)))
    assert(Fs.write(tmp .. "/" .. path, text))
  end
  local started = Test.cosmic({ "main.tl" }, { cwd = tmp, env = Test.environment(), stdout = "capture", stderr = "capture",
    timeout_ns = Clock.seconds(60) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.code == 0, result.stderr)
  return result.stdout or ""
end

local function expect(got: string, want: string)
  assert(got == want, "got:\n" .. got .. "\nwant:\n" .. want)
end

local ONE <const> = 'local Help = require("lib.help")\nlocal Parts = require("lib.parts")\n' ..
  'return function(text: string): string return text .. Help.word .. tostring(Parts.count) end\n'

local function help(word: string): string
  return 'local record Help\n  word: string\nend\nlocal help: Help = { word = "' .. word .. '" }\nreturn help\n'
end

--- The view shares `lib.parts` with the program, and `lib.help`, which only it requires, is read from the disk.
local function test_a_file_is_loaded_again_when_it_or_what_it_requires_changes(tmp: string)
  expect(printed(tmp, { ["views/one.tl"] = ONE, ["lib/help.tl"] = help("!") }, [==[
try()
put("lib/help.tl", (assert(Fs.read("lib/help.tl")):gsub("!", "?")))
try()
put("views/one.tl", "return function(text: string): string return text:upper() end\n")
try()
local first, _ = VIEW:load("views/one.tl")
local second, _ = VIEW:load("views/one.tl")
print(first ~= nil and first == second)
]==]), "true\thi!1\ntrue\thi?1\ntrue\tHI\ntrue\n")
end

local function test_a_fault_is_a_value_that_names_the_file_and_the_line(tmp: string)
  local out = printed(tmp, { ["views/one.tl"] = ONE, ["lib/help.tl"] = help("!") }, [==[
put("views/one.tl", "return function(text: string): string return text .. 1 end\n")
try()
put("views/one.tl", "\nreturn function(text: string): integer return #text end\n")
try()
put("views/one.tl", "local one = 1\nprint(one)\n")
try()
put("views/one.tl", "local function fail() error('boom') end\nfail()\nreturn function(text: string): string return text end\n")
try()
put("views/one.tl", "local none: {string} = {}\nif #none == 0 then error(none) end\nreturn function(text: string): string return text end\n")
try()
put("views/one.tl", "return function(text: string): string error('late ' .. text) end\n")
try()
try("views/none.tl")
]==])
  local lines: mut {string} = {}
  for line in out:gmatch("[^\n]+") do
    lines[#lines + 1] = line
  end
  local want: {string} = {
    "load: views/one.tl:1:54: `1` is `integer`, and `..` takes strings",
    "load: views/one.tl:2:1: it returns `function(string): integer`, where `function(string): string` is wanted",
    "load: views/one.tl: it returns no value of a type that is written out",
    "load: views/one.tl:1: boom",
    "views/one.tl: load: it raised: table: ",
    "false\tviews/one.tl:1: late hi",
    "views/none.tl: load: No such file or directory",
  }
  assert(#lines >= #want, out)
  for i, begins in ipairs(want) do
    local line = lines[i] or ""
    assert(line:sub(1, #begins) == begins, "got:\n" .. line .. "\nwant:\n" .. begins)
  end
end

--- The types of the program are those it was built with, so a view is held to them and not to a newer text.
local function test_a_module_of_the_program_stays_as_it_was_built(tmp: string)
  local out = printed(tmp, { ["views/one.tl"] = ONE, ["lib/help.tl"] = help("!") }, [==[
put("lib/parts.tl", (assert(Fs.read("lib/parts.tl")):gsub("count", "sum")))
try()
put("views/one.tl", (assert(Fs.read("views/one.tl")):gsub("count", "sum")))
try()
]==])
  assert(out:find("true\thi!1\n", 1, true) == 1, out)
  assert(out:find("load: views/one.tl:3:", 1, true) ~= nil, out)
  assert(out:find("the program still has the lib/parts.tl it started with: start it again", 1, true) ~= nil, out)
end

--- The calls that the build completes are completed in a loaded file and in what it requires.
local function test_a_loaded_file_may_name_records(tmp: string)
  expect(printed(tmp, {
    ["views/one.tl"] = 'local Read = require("lib.read")\nreturn function(text: string): string return Read.word(text) end\n',
    ["lib/read.tl"] = [==[
local Shape = require("cosmic.shape")
local record Read
  record Word
    word: string
  end
end
local WORD <const> = Shape.record_of("Read.Word")
function Read.word(text: string): string
  local word, why = WORD:into({ word = text })
  return if word ~= nil then word.word else tostring(why) end
end
return Read
]==],
  }, "try()\n"), "true\thi\n")
end

--- `root` is where the names in the file begin.
local function test_a_root_of_its_own(tmp: string)
  expect(printed(tmp, { ["home/views/one.tl"] = 'local Help = require("lib.help")\n' ..
      "return function(text: string): string return text .. Help.word end\n", ["home/lib/help.tl"] = help("#") }, [==[
local view, why = VIEW:load("home/views/one.tl", { root = "home" })
print(if view ~= nil then view("hi") else tostring(why) end)
]==]), "hi#\n")
end

--- A module that is still being loaded has no value yet, so a circle is refused, by any of its names.
local function test_files_that_require_one_another_are_refused(tmp: string)
  -- They are written by the program: a project with a circle in it does not start.
  local out = printed(tmp, {}, [==[
assert(Fs.mkdirs("views"))
put("views/one.tl", 'local A = require("lib.a")\nreturn function(text: string): string return text .. A.word end\n')
put("lib/a.tl", 'local B = require("lib.b")\nlocal record A\n  word: string\nend\nlocal a: A = { word = B.word }\nreturn a\n')
put("lib/b.tl", 'local A = require("lib.a")\nlocal record B\n  word: string\nend\nlocal b: B = { word = A.word }\nreturn b\n')
try()
put("lib/b.tl", (assert(Fs.read("lib/b.tl")):gsub("lib%.a", "the loaded file")))
try()
]==])
  local _, circles = out:gsub("a cycle of imports", "")
  assert(circles == 2, out)
end

--- The type of the nested call would be of a module that the program does not have.
local function test_a_loaded_file_loads_only_as_a_type_of_the_program(tmp: string)
  local nested = [==[
local Load = require("cosmic.load")
local Parts = require("LIB")
local INNER <const> = Load.file_of("Parts.View")
return function(text: string): string
  local inner, why = INNER:load("views/two.tl")
  return if inner ~= nil then inner(text) else tostring(why) end
end
]==]
  local out = printed(tmp, {
    ["views/one.tl"] = nested:gsub("LIB", "lib.parts"),
    ["views/two.tl"] = "return function(text: string): string return text:rep(2) end\n",
    ["lib/other.tl"] = PARTS,
  }, [==[
try()
put("views/one.tl", (assert(Fs.read("views/one.tl")):gsub("lib%.parts", "lib.other")))
try()
]==])
  assert(out:find("true\thihi\n", 1, true) == 1, out)
  assert(out:find("`lib.other` is none: require it in the program", 1, true) ~= nil, out)
end

--- What is kept is of the file, not of the words that named it.
local function test_a_relative_path_is_of_the_directory_the_program_is_in(tmp: string)
  local function says(word: string): string
    return 'return function(text: string): string return text .. "' .. word .. '" end\n'
  end
  expect(printed(tmp, { ["views/one.tl"] = says("1"), ["other/views/one.tl"] = says("2") }, [==[
try()
assert(require("cosmic.sys").chdir("other"))
try()
]==]), "true\thi1\ntrue\thi2\n")
end

--- A file that waits as it starts leaves the program to another task, which asks for the same file.
local function test_two_tasks_are_given_one_value(tmp: string)
  expect(printed(tmp, { ["views/one.tl"] = 'local Clock = require("cosmic.clock")\n' ..
      "local _, _ = Clock.sleep(Clock.ms(50))\nreturn function(text: string): string return text end\n" }, [==[
local Poll = require("cosmic.poll")
local function one(): Parts.View
  local view, why = VIEW:load("views/one.tl")
  if view == nil then error(why) end
  return view
end
local first: mut {Parts.View} = {}
local function add()
  local view = one()
  first[#first + 1] = view
end
Poll.run(function()
  local tasks = { Poll.spawn(add), Poll.spawn(add) }
  for _, task in ipairs(tasks) do assert(task:join()) end
end)
print(#first == 2 and first[1] == first[2])
]==]), "true\n")
end

local function test_a_module_that_is_nowhere_is_told_where_it_was_looked_for(tmp: string)
  local out = printed(tmp, { ["views/one.tl"] = 'local Gone = require("lib.gone")\nreturn Gone\n' }, "try()\n")
  assert(out:find("lib.gone", 1, true) ~= nil and out:find("the files below `.`", 1, true) ~= nil, out)
end

--- A module may have any name a file can have, and still be one that a loaded file requires.
local function test_a_module_has_no_name_that_the_checker_keeps(tmp: string)
  expect(printed(tmp, { ["lone.tl"] = help("+"), ["views/one.tl"] = 'local Lone = require("lone")\n' ..
      "return function(text: string): string return text .. Lone.word end\n" }, "try()\n"), "true\thi+\n")
end
