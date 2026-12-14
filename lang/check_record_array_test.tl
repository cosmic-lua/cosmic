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

local function test_a_view_array_part_is_not_written()
  refused("local record Rows is {string}\nend\nlocal r: Rows = {}\nr[#r + 1] = \"a\"\n", "view_written",
    "`r[#r + 1]` writes the array part of `Rows`, which is a view",
    "declare the array part `mut` (`record Rows is mut {string}`), or keep the elements in a field declared `mut {T}`")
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
