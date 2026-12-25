--- Holds [`cmd.cosmic.repl`] and the sessions of [`internal.build.repl`]: what an entry gives, what it leaves for the next,
--- and what a refused one, a raising one and one that is not whole leave alone.

local type _ = require("cosmic.json")
local type _ = require("cosmic.fs")
local type _ = require("cosmic.defer")
local Repl = require("internal.build.repl")
local Stream = require("cosmic.stream")
local verb = require("cmd.cosmic.repl")

local function same(got: string, wanted: string)
  assert(got == wanted, "got " .. got .. ", not " .. wanted)
end

local function matches(text: string, pattern: string)
  assert(text:find(pattern) ~= nil, text .. " has no " .. pattern)
end

--- What the entries of `text` print, and what they complain of.
local function talked(text: string, prompt?: boolean): string, string
  local out: mut {string} = {}
  local err: mut {string} = {}
  local code = verb.talk({
    out = function(said: string): boolean, string
      out[#out + 1] = said
      return true, ""
    end,
    err = function(line: string) err[#err + 1] = line end,
    lines = Stream.lines(Stream.from_string(text)),
  }, prompt == true)
  assert(code == 0)
  return table.concat(out), table.concat(err, "\n")
end

local function test_names_stay()
  local out, err = talked([[
local x = 20
x + 1
x = x + 5
local function add(n: integer): integer
  return x + n
end
add(1)
x = 100
add(1)
:names
]])
  same(err, "")
  same(out, "21\n26\n101\nadd x\n")
end

local function test_exit_ends_it_unless_an_entry_declared_the_name()
  for _, word in ipairs({ "exit()", "exit", "quit()", " quit ", ":quit", ":q" }) do
    local out, err = talked("1 + 1\n" .. word .. "\n2 + 2\n")
    same(err, "")
    same(out, "2\n")
  end
  local whole = talked("exit(\n1)\n2 + 2\n")
  assert(whole:find("4\n", 1, true) ~= nil, "half a call ended it: " .. whole)
  local out, err = talked("local function exit(): string return \"mine\" end\nexit()\n2 + 2\n")
  same(err, "")
  same(out, "\"mine\"\n4\n")
end

local function test_a_name_declared_again_leaves_the_old_one_to_its_function()
  local out, err = talked([[
local x = 1
local function old(): integer return x end
local x = tostring(x) .. "!"
x
old()
]])
  same(err, "")
  same(out, "\"1!\"\n1\n")
end

--- An entry that names a module nothing required yet may begin with `local` too.
local function test_an_entry_that_requires_a_module_leaves_the_next_alone()
  local out, err = talked("local _, _ = Json.encode({ 1 })\n1 + 1\n")
  same(err, "")
  same(out, "2\n")
end

local function test_values_are_shown()
  local out, err = talked([[
1, "a\nb", nil
{ a = 1, b = { 2, 3 } }
Json.encode({ 1 })
Fs.read("/nope/nope")
print("said")
]])
  same(err, "")
  same(out, "1, \"a\\nb\", nil\n{ a = 1, b = { 2, 3 } }\n\"[1]\"\nnil, /nope/nope: No such file or directory\n")
end

local function test_what_goes_wrong_leaves_the_session()
  local out, err = talked([[
local x = 1
local y: string = x
local z = error("boom")
z
return 4
x
]])
  same(out, "1\n")
  matches(err, "^1:19: `x` is `integer`")
  matches(err, "repl:1: boom\n1:1: `z` is not declared")
  matches(err, "nothing to return to")
end

local function test_an_entry_goes_on()
  local out, err = talked("local s = [[a\nb]]\ns\nfor i = 1, 2 do\n\n1\n", true)
  same(err, "")
  same(out, "> | > \"a\\nb\"\n> | > 1\n> ")
end

local function test_a_name_is_stored_in_before_it_is_read()
  local out, err = talked("local s = 1\ns = 2\ns\n")
  same(err, "")
  same(out, "2\n")
end

--- Two values of two types never share a name's place, in one entry or in two.
local function test_a_name_declared_again_has_a_place_of_its_own()
  local out, err = talked([[
local x = 1 local function f(): integer return x end local x = "s"
f() + 1
x
local x = { get = function(): string return x end } local y = x.get()
y .. x.get()
local x = 5
local function g(): integer return x end x = 6 local x = "a" .. tostring(x)
tostring(g()) .. x
local x = function(x: integer): integer return x end
x(3)
local class A n: integer function one(self): integer return self.n end end local a: A = { n = 1 }
local function h(): integer return a:one() end local class A s: string end
h()
local n = 1 local t = { n = 2, f = function(): integer return -n end } local n, m = #"four", (t.f())
n + m
local tostring = tostring
tostring(1)
]])
  same(err, "")
  same(out, '2\n"s"\n"ss"\n"6a6"\n3\n1\n3\n"1"\n')
end

local function test_a_name_of_the_session_is_not_closed()
  local out, err = talked([[
local d <close> = Defer.new(function() end)
local n = 0
do local d <close> = Defer.new(function() n = n + 1 end) end
local f = function() local d <close> = Defer.new(function() n = n + 1 end) end
f()
n
]])
  same(out, "2\n")
  matches(err, "never closed: write `do local d <close>")
end

--- An error names its line, whatever stands before it.
local function test_an_error_in_a_later_piece_has_its_line()
  local _, err = talked("do\nlocal _ = 1\nend local a = 1 local b = {\na,\n} local c = 2 error(\"here\")\n")
  matches(err, "repl:5: here")
end

local function test_a_value_that_raises_as_it_is_shown_leaves_the_session()
  local out, err = talked([[
local class Bad
  function __tostring(self): string error("no words") end
end
local b: Bad = {}
b
error(b)
1
]])
  same(out, "1\n")
  matches(err, "no words\n.*raises when it is shown")
end

local function test_an_empty_line_of_a_pipe_is_a_part_of_its_entry()
  local out, err = talked("local function f(): integer\n  local x = 1\n\n  return x\nend\nf()\nfor i = 1, 3 do\nprint(i)\n")
  same(out, "1\n")
  matches(err, "the input ends inside an entry")
end

local function test_a_module_is_no_name_of_the_session()
  local out, _ = talked("Json.encode({ 1 })\nlocal n = 1\n:names\n")
  same(out, "\"[1]\"\nn\n")
end

local function test_a_type_and_a_kept_checker()
  local session = assert(Repl.new())
  same(session:enter("local record P\n  n: integer\nend").outcome, "ran")
  same(session:enter("local p: P = { n = 3 }").text, "")
  same(session:enter("p.n + 1").text, "4")
  same(session:enter("p.m").outcome, "refused")
  same(session:enter("local q <const>, r = 1").outcome, "refused")
  same(session:enter("local q <const>, r = 1, 2").outcome, "ran")
  same(session:enter("q + r").text, "3")
end
