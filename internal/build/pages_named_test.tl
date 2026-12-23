--- Tests of [`internal.build.pages_named`]: which modules a source names as its pages.
local PagesNamed = require("internal.build.pages_named")
local Test = require("cosmic.test")

Test.policy{}

--- The names `source` gives as `pages`, joined by a space, where the project holds `modules`, by name.
local function named(source: string, modules?: {string: string}): string
  return table.concat(PagesNamed.of(source, "main.tl", function(name: string): PagesNamed.Source?
    local text = (modules or {})[name]
    return if text ~= nil then { file = name .. ".tl", text = text } else nil end
  end), " ")
end

--- A string, a local bound to one, whatever its scope, and no value a call makes.
local function test_a_name_the_file_writes_is_found()
  assert(named('f({ pages = "a" })\nf({ pages = ("b") })\n') == "a b")
  assert(named('local P <const> = "a"\nf({ pages = P })\ndo local P = "b" end\n') == "a b")
  assert(named('f({ pages = make("a") }, { page = "b" })\n') == "")
  assert(named("f({ pages = P })\n") == "")
  assert(named("local function\n") == "", "a file that does not parse names none")
end

--- Only a table literal gives a `pages`: an assignment to a field of that name is of another record.
local function test_an_assigned_field_is_no_pages()
  assert(named('State.pages = "a"\nf({ ["pages"] = "b" })\n') == "b")
end

--- The operators that pass a value on, an index by a string, and a local given its value after it is declared.
local function test_a_value_that_is_one_of_several_is_each()
  assert(named('f({ pages = if c then "a" elseif d then "b" else "c" end })\n') == "a b c")
  assert(named('local Names = { page = "a" }\nf({ pages = Names.page or "b" })\nf({ pages = Names.page! })\n') == "a b")
  assert(named('f({ pages = on and "a" or nil })\n') == "a")
  assert(named('local row = { title = "a" }\nf({ pages = row["title"] })\n') == "a")
  assert(named('local page: string = ""\npage = "a"\nf({ pages = page })\n') == " a")
end

--- A field of a module, by a local, by the `require` itself, in parentheses, and in every way the module binds it.
local function test_a_field_of_a_module_is_followed()
  local modules = {
    names = 'local record names\n  pages: string\nend\nnames.pages = "a"\nreturn names\n',
    literal = 'local P = "b"\nreturn { pages = P, other = "c" }\n',
  }
  assert(named('local Names = require("names")\nf({ pages = Names.pages })\n', modules) == "a")
  assert(named('f({ pages = require("names").pages })\n', modules) == "a")
  assert(named('f({ pages = (require("literal")).pages })\n', modules) == "b")
  assert(named('f({ pages = require("absent").pages })\n', modules) == "")
end

--- A field the module takes from a third, and a field of a field, in one module or across them.
local function test_a_name_reached_through_several_steps_is_followed()
  local modules = {
    names = 'local Other = require("other")\nreturn { pages = Other.docs_module, other = Other, own = { deep = "a" } }\n',
    other = 'local other = { docs_module = "b" }\nreturn other\n',
  }
  local head = 'local Names = require("names")\n'
  assert(named(head .. "f({ pages = Names.pages })\n", modules) == "b")
  assert(named(head .. "f({ pages = Names.own.deep })\n", modules) == "a")
  assert(named(head .. "f({ pages = Names.other.docs_module })\n", modules) == "b")
  assert(named(head .. "local other = Names.other\nlocal page = other.docs_module\nf({ pages = page })\n", modules) == "b")
  assert(named('local own = { page = "c" }\nf({ pages = own.page })\n') == "c")
end

--- A module that returns another's table, whole or spread into its own, has its fields; so has one that assigns a field
--- by its name in brackets.
local function test_a_module_that_returns_anothers_table_has_its_fields()
  local modules = {
    third = 'return { page = "a" }\n',
    whole = 'local Third = require("third")\nlocal v = Third\nreturn v\n',
    spread = 'local Third = require("third")\nreturn { ...Third, own = "b" }\n',
    late = 'local late = {}\nlate["page"] = "c"\nreturn late\n',
  }
  assert(named('f({ pages = require("whole").page })\n', modules) == "a")
  assert(named('f({ pages = require("spread").page })\nf({ pages = require("spread").own })\n', modules) == "a b")
  assert(named('f({ pages = require("late").page })\n', modules) == "c")
end

--- Names bound through each other end, and give every string on the way.
local function test_names_bound_in_a_circle_end()
  assert(named('local a = b\nlocal b = a\nlocal b = "x"\nlocal a = a\nf({ pages = a })\n') == "x")
  local modules = {
    one = 'local two = require("two")\nreturn { pages = two.pages }\n',
    two = 'local one = require("one")\nlocal two = { pages = one.pages }\ntwo.pages = "y"\nreturn two\n',
  }
  assert(named('f({ pages = require("one").pages })\n', modules) == "y")
  -- Each name takes a field of the one before it.
  assert(named('local node = { next = "z" }\n' .. ("local node = node.next\n"):rep(200) .. "f({ pages = node })\n") == "z")
  -- Every value of each name reaches every other.
  local lines: mut {string} = {}
  for n = 1, 300 do
    lines[#lines + 1] = 'local a = a.text\nlocal t = { text = "s' .. tostring(n) .. '" }\nlocal a = { text = a or t.text }\n'
  end
  local all = named(table.concat(lines) .. "f({ pages = a })\n")
  local _, count = all:gsub("s%d+", "")
  assert(count == 300, tostring(count))
end
