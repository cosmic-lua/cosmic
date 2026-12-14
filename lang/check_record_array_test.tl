--- A record's array part (`record Rows is {T}`) is a view of its elements unless declared `mut` (`is mut {T}`), as a
--- collection is; after it the record may name the one interface it implements (`is {T}, I`).
local Programs = require("lang.check_programs")
local Test = require("cosmic.test")

Test.policy{ grants = { { path = "lang/stdlib.d.tl", letters = "r" }, { path = "lang/prelude.d.tl", letters = "r" } } }

local refused = Programs.says

local ROWS <const> = "local record Rows is mut {string}\n  label: string\nend\nlocal r: Rows = { label = \"l\" }\n"

local function test_a_mut_array_part_is_written_as_a_mut_array_is()
  Programs.stands(ROWS .. "r[#r + 1] = \"a\"\nr[#r + 1] = \"b\"\nr[1] = \"c\"\nr[#r] = nil\nprint(#r, r[1])\n", "1\tc")
  refused(ROWS .. "r[#r + 1] = 1\n", "not_assignable")
  refused(ROWS .. "r[#r + 2] = \"a\"\n", "array_hole")
end

--- A `mut` array part is a `mut {T}` of its very elements, so `table.insert` and `table.remove` take it, and it is
--- invariant in a type parameter it holds; a view part is neither.
local function test_a_mut_array_part_is_a_mut_array_of_its_elements()
  Programs.stands(ROWS .. "table.insert(r, \"a\")\ntable.insert(r, \"b\")\nlocal last = table.remove(r)\nprint(#r, last)\n",
    "1\tb")
  refused(ROWS .. "local function f(xs: mut {string | integer})\n  xs[#xs + 1] = 1\nend\nf(r)\n", "invariant_mut")
  refused("local record Rows is {string}\nend\nlocal r: Rows = {}\ntable.insert(r, \"a\")\n", "overload_none")
  local stack = "local record S<T> is mut {T}\nend\n"
  refused(stack .. "local function f(s: S<integer | string>)\n  s[#s + 1] = \"x\"\nend\nlocal a: S<integer> = {}\nf(a)\n",
    "not_assignable")
  -- A view part is covariant: it is only read.
  Programs.stands("local record S<T> is {T}\nend\nlocal function f(s: S<integer | string>): integer\n  return #s\nend\n" ..
      "local a: S<integer> = { 1 }\nprint(f(a))\n", "1")
end

local function test_a_view_array_part_is_not_written()
  refused("local record Rows is {string}\nend\nlocal r: Rows = {}\nr[#r + 1] = \"a\"\n", "view_written",
    "`r[#r + 1]` writes the array part of `Rows`, which is a view",
    "declare the array part of `Rows` `mut` (`is mut {T}`), or keep the elements in a field declared `mut {T}`")
end

local function test_a_generic_mut_array_part_holds_its_argument()
  Programs.stands("local record Stack<T> is mut {T}\nend\nlocal s: Stack<integer> = {}\ns[#s + 1] = 4\nprint(s[1])\n",
    "4")
  refused("local record Stack<T> is mut {T}\nend\nlocal s: Stack<integer> = {}\ns[#s + 1] = \"a\"\n", "not_assignable")
end

local IFACE <const> = "local interface Sized\n  size: function(Sized): integer\nend\n"

local function test_an_array_part_goes_with_an_interface()
  local bag = IFACE .. "local record Bag is mut {integer}, Sized\n  size: function(Bag): integer\nend\n" ..
    "local b: Bag = { size = function(x: Bag): integer return #x end }\nb[#b + 1] = 7\n" ..
    "local function measure(s: Sized): integer\n  return s:size()\nend\nprint(measure(b))\n"
  Programs.stands(bag, "1")
  -- The record holds the interface's fields, as a record that lists it does; one that does not list it is not one.
  refused(IFACE .. "local record Bag is {integer}, Sized\nend\nlocal b: Bag = {}\nprint(b)\n", "literal_missing")
  refused(IFACE .. "local record Bag is {integer}\nend\nlocal b: Bag = {}\nlocal s: Sized = b\nprint(s)\n",
    "not_assignable")
end
