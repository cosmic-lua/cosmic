--- A record that extends what a required module returns: `local Came = require(...)`, `local record Win is Came`. What the
--- checker accepts and refuses of it, and what the program does when it runs ([`Programs.execute`]).
local Programs = require("lang.check_programs")
local Test = require("cosmic.test")

Test.policy{ grants = { { path = "lang/stdlib.d.tl", letters = "r" }, { path = "lang/prelude.d.tl", letters = "r" } } }

--- The module that the programs extend: types, fields, and functions of statements.
local CAME <const> = [[
local record Win
  record Window
    id: integer
  end
  enum Side: integer
    LEFT = 1
    RIGHT = 2
  end
  color: string
  hook: function(n: integer): integer
  --- No statement gives the table this one.
  missing: function(): string
end
Win.color = "red"
function Win.hook(n: integer): integer
  return n
end
function Win.open(id: integer): Win.Window
  return { id = id }
end
function Win.twice(w: Win.Window): integer
  return Win.hook(w.id) * 2
end
return Win
]]

local HEAD <const> = "local Came = require(\"came\")\n"

--- Checks that `body` after the `require` is taken, runs, and prints `want` (the lines joined by commas).
local function prints(body: string, want: string, modules?: {string: string})
  local x = Programs.execute(HEAD .. body, false, modules or { came = CAME })
  assert(#x.run.before == 0, table.concat(x.run.before, " ") .. " in\n" .. body)
  local first = x.run.errors[1]
  assert(x.ran, Programs.codes(x.run) .. " " .. (if first ~= nil then first.msg else "" end) .. " in\n" .. body)
  assert(x.fault == nil, tostring(x.fault) .. " in\n" .. x.lua)
  assert(table.concat(x.printed, ",") == want, table.concat(x.printed, ",") .. ", wanted " .. want .. " in\n" .. x.lua)
end

--- Checks that `body` after the `require` is refused with exactly `codes`.
local function refused(body: string, codes: string)
  local r = Programs.run(HEAD .. body, { came = CAME })
  assert(#r.before == 0, table.concat(r.before, " ") .. " in\n" .. body)
  assert(Programs.codes(r) == codes, "wanted " .. codes .. ", got " .. Programs.codes(r) .. " in\n" .. body)
end

--- Checks that the declarations of `body` after the `require` are refused with exactly `codes`.
local function undeclared(body: string, codes: string)
  local r = Programs.run(HEAD .. body, { came = CAME })
  assert(table.concat(r.before, " ") == codes, "wanted " .. codes .. ", got " .. table.concat(r.before, " ") .. " in\n" .. body)
end

local function test_the_record_has_the_functions_fields_and_types_of_the_module_and_its_own()
  prints("local record Win is Came\n  size: integer\nend\nWin.size = 4\nfunction Win.three(w: Win.Window): integer\n" ..
      "  return Win.twice(w) + w.id\nend\nlocal w: Win.Window = Win.open(5)\n" ..
      "print(Win.three(w), Win.color, Win.size, Win.Side.RIGHT, Win.hook(7))\nreturn Win\n", "15\tred\t4\t2\t7")
end

local function test_what_the_record_writes_itself_replaces_what_came_and_the_module_keeps_its_own()
  prints("local record Win is Came\n  enum Side: integer\n    LEFT = 7\n  end\n  color: integer\nend\nWin.color = 9\n" ..
      "function Win.hook(n: integer): integer\n  return n + 100\nend\n" ..
      "function Win.open(id: string): string\n  return id .. tostring(Came.open(3).id)\nend\n" ..
      "print(Win.open(\"a\"), Win.hook(1), Win.color, Win.Side.LEFT)\n" ..
      "print(Came.hook(1), Came.color, Came.Side.LEFT, Win.twice({ id = 1 }))\nreturn Win\n", "a3\t101\t9\t7,1\tred\t1\t2")
end

local function test_a_program_that_requires_the_extending_module_reads_both_and_shares_the_types()
  local win = "local Came = require(\"came\")\nlocal record Win is Came end\nfunction Win.more(w: Came.Window): integer\n" ..
    "  return w.id + 1\nend\nreturn Win\n"
  prints("local Win = require(\"win\")\nlocal w: Win.Window = Came.open(2)\nprint(Win.more(w), Came.twice(w), Win.color)\n",
    "3\t4\tred", { came = CAME, win = win })
  -- Once more, over what extends already.
  prints("local Win = require(\"win\")\nlocal record Top is Win end\nlocal w: Top.Window = Came.open(2)\n" ..
      "print(Top.more(w), Top.twice(w), Top.Side.LEFT)\n", "3\t4\t1", { came = CAME, win = win })
end

local function test_an_import_of_types_is_kept_for_the_record_that_extends_it()
  local x = Programs.execute("local type Came = require(\"came\")\nlocal record Win is Came end\nprint(Win.hook(3))\n", false,
    { came = CAME })
  assert(x.ran and x.fault == nil and x.printed[1] == "3", tostring(x.fault) .. Programs.codes(x.run) .. "\n" .. x.lua)
end

local function test_what_the_module_does_not_have_or_has_with_another_type_is_refused()
  refused("local record Win is Came end\nprint(Win.nothing)\n", "field_unknown")
  refused("local record Win is Came end\nprint(Win.missing())\n", "field_unknown")
  undeclared("local record Win is Came end\nlocal w: Win.Other? = nil\nprint(w)\n", "member_missing")
  refused("local record Win is Came end\nprint(Win.open(\"a\"))\n", "not_assignable")
end

local function test_only_the_record_of_a_required_module_is_extended_and_only_at_the_top_level()
  local own = "local record A\n  x: integer\nend\n"
  undeclared(own .. "local record B is A end\nlocal b: B? = nil\nprint(b, Came)\n", "super_not_interface")
  undeclared("local record B is Came.Window end\nlocal b: B? = nil\nprint(b)\n", "super_not_interface")
  undeclared("local record B<T> is Came\n  x: T\nend\nlocal b: B<integer>? = nil\nprint(b)\n", "super_not_interface")
  undeclared("do\n  local record B is Came end\n  local b: B? = nil\n  print(b)\nend\n", "super_not_interface")
  undeclared("local class B is Came end\nlocal b: B? = nil\nprint(b)\n", "super_not_interface")
  -- The table of the module is there only after the `require`.
  local late = Programs.run("local record Win is Came end\nlocal Came = require(\"came\")\nprint(Win, Came)\n", { came = CAME })
  assert(late.before[1] == "super_not_interface", table.concat(late.before, " "))
end

local function test_a_module_that_returns_a_value_of_a_record_is_extended_with_its_fields()
  prints("local record Win is Came end\nfunction Win.twice(): integer\n  return Win.size * 2\nend\nprint(Win.twice(), Win.name)\n",
    "8\tx", { came = "local record Sizes\n  size: integer\n  name: string\nend\nlocal it: Sizes = { size = 4, name = \"x\" }\nreturn it\n" })
end
