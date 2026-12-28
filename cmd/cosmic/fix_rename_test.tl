--- `cosmic fix --rename Old=new` in a project ([`internal.build.fix.rename`]): it renames a member, a field or a method
--- where it is declared, at each place `cosmic uses` finds and at each key, write or call the checker then refuses, and
--- the run builds the tree after. Run in this process ([`cmd.cosmic.invoke`]), as cmd/cosmic/docs_project_test.tl runs its lookups.
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local ProjectFixture = require("cmd.cosmic.project_fixture")

Test.policy{
  grants = { { path = "core", letters = "r" }, { path = "o/cosmic.db", letters = "r" } },
  env = { "COSMIC_TREE" },
}

local cosmic = ProjectFixture.cosmic

local function read(path: string): string
  return assert(Fs.read(path))
end

--- A project of two modules: money, whose `format` a caller reads through an alias beside `string.format`, and shop,
--- whose record `Line` has a field `name` written in a table literal and by assignment.
local function project_in(tmp: string): string
  local project = tmp .. "/project"
  assert(Fs.mkdirs(project))
  assert(Fs.write(project .. "/money.tl",
    "--- [`Money.format`] writes cents with `string.format`.\nlocal record Money\nend\n\n" ..
      "--- `12.34`.\nfunction Money.format(cents: integer): string\n" ..
      "  return string.format(\"%d.%02d\", cents // 100, cents % 100)\nend\n\nreturn Money\n"))
  assert(Fs.write(project .. "/shop.tl",
    "local Cash = require(\"money\")\n\n--- A shop.\nlocal record Shop\n  --- One line.\n  record Line\n" ..
      "    mut name: string\n    cents: integer\n  end\nend\n\n" ..
      "--- A line of `name`.\nfunction Shop.line(name: string, cents: integer): Shop.Line\n" ..
      "  local l: Shop.Line = { name = name, cents = cents }\n  l.name = name\n  return l\nend\n\n" ..
      "--- `name 12.34`.\nfunction Shop.show(l: Shop.Line): string\n" ..
      "  return string.format(\"%s %s\", l.name, Cash.format(l.cents))\nend\n\nreturn Shop\n"))
  assert(Fs.write(project .. "/shop_test.tl",
    "local Shop = require(\"shop\")\n\nlocal function test_show()\n" ..
      "  assert(Shop.show(Shop.line(\"tea\", 1234)) == \"tea 12.34\")\nend\n"))
  local built = cosmic(project, { "build", "--host" })
  assert(built.code == 0, built.stdout .. built.stderr)
  return project
end

--- A member is renamed at its declaration, its link and its use through an alias; `string.format` on the same line
--- stays.
local function test_a_member_is_renamed_through_an_alias(tmp: string)
  local project = project_in(tmp)
  local result = cosmic(project, { "fix", "--rename", "Money.format=render" })
  assert(result.code == 0, result.stdout .. result.stderr)
  local money = read(project .. "/money.tl")
  assert(money:find("function Money.render(cents: integer)", 1, true), money)
  assert(money:find("[`Money.render`] writes cents with `string.format`.", 1, true), money)
  assert(money:find("return string.format(", 1, true), money)
  local shop = read(project .. "/shop.tl")
  assert(shop:find("string.format(\"%s %s\", l.name, Cash.render(l.cents))", 1, true), shop)
  -- The run after it covers the two files written, not shop_test.tl.
  assert((result.stdout .. result.stderr):find("fix: 2 Teal files", 1, true), result.stdout .. result.stderr)
end

--- A file that runs on the pinned release (the CI driver, and what internal/ci/bootstrap-files.txt lists) keeps the old name of a member it
--- does not declare, and each place is told, a key and a link too. One such a file declares is renamed everywhere.
local function test_a_rename_leaves_the_files_of_the_pinned_release(tmp: string)
  local project = project_in(tmp)
  assert(Fs.mkdirs(project .. "/internal/ci"))
  assert(Fs.write(project .. "/internal/ci/bootstrap-files.txt", "# The files.\ntill.tl # a script\n"))
  local till = "local Money = require(\"money\")\n\n--- With [`Money.format`].\nlocal function show(): string\n" ..
    "  return Money.format(1)\nend\n\nreturn show\n"
  assert(Fs.write(project .. "/till.tl", till))
  local job = "local Shop = require(\"shop\")\n\nlocal line: Shop.Line = { name = \"tea\", cents = 1 }\n\nreturn line\n"
  assert(Fs.write(project .. "/internal/ci/job.tl", job))
  assert(Fs.mkdirs(project .. "/cmd/ci"))
  assert(Fs.write(project .. "/cmd/ci/run.tl", job))
  local result = cosmic(project, { "fix", "--rename", "Money.format=render" })
  local said = result.stdout .. result.stderr
  assert(result.code == 1, said)
  assert(read(project .. "/till.tl") == till, "a file of the pinned release was changed")
  assert(read(project .. "/shop.tl"):find("Cash.render(l.cents)", 1, true), said)
  for _, line in ipairs({ 3, 5 }) do
    assert(said:find("--rename left till.tl:" .. tostring(line) .. ": it runs on the pinned release", 1, true), said)
  end
  assert(said:find("has format and not render", 1, true), said)
  assert(Fs.write(project .. "/till.tl", "local record Empty\nend\n\nreturn Empty\n"))
  local keyed = cosmic(project, { "fix", "--rename", "Shop.Line.name=label" })
  said = keyed.stdout .. keyed.stderr
  assert(keyed.code == 1 and read(project .. "/internal/ci/job.tl") == job, said)
  assert(read(project .. "/cmd/ci/run.tl") == job, said)
  for _, file in ipairs({ "internal/ci/job.tl", "cmd/ci/run.tl" }) do
    assert(said:find("--rename left " .. file .. ":3: it runs on the pinned release", 1, true), said)
  end
  assert(Fs.write(project .. "/internal/ci/bootstrap-files.txt", "money.tl\ntill.tl\n"))
  assert(Fs.write(project .. "/internal/ci/job.tl", "local record Empty\nend\n\nreturn Empty\n"))
  assert(Fs.remove(project .. "/cmd/ci/run.tl"))
  assert(Fs.write(project .. "/till.tl", (till:gsub("format", "render"))))
  local own = cosmic(project, { "fix", "--rename", "Money.render=spell" })
  assert(own.code == 0, own.stdout .. own.stderr)
  assert(read(project .. "/till.tl") == till:gsub("format", "spell"), read(project .. "/till.tl"))
end

--- The run after a rename builds each file that binds the module by `require` too, where a use `cosmic uses` missed
--- would hide, and not the others.
local function test_the_run_after_a_rename_covers_the_files_that_require_the_module(tmp: string)
  local project = project_in(tmp)
  assert(Fs.write(project .. "/till.tl", "local Money = require(\"money\")\n\nlocal _ = Money\n"))
  local result = cosmic(project, { "fix", "--rename", "Money.format=render" })
  assert(result.code == 0, result.stdout .. result.stderr)
  assert((result.stdout .. result.stderr):find("fix: 3 Teal files", 1, true), result.stdout .. result.stderr)
end

--- A field is renamed where it is declared and read, and at the key of a table literal and the write, which no use
--- lists: the tree builds after.
local function test_a_field_is_renamed_at_its_keys_and_writes(tmp: string)
  local project = project_in(tmp)
  local result = cosmic(project, { "fix", "--rename", "Shop.Line.name=label" })
  assert(result.code == 0, result.stdout .. result.stderr)
  local shop = read(project .. "/shop.tl")
  assert(shop:find("    mut label: string\n", 1, true), shop)
  assert(shop:find("{ label = name, cents = cents }", 1, true), shop)
  assert(shop:find("l.label = name", 1, true), shop)
  assert(shop:find("l.label, Cash.format(l.cents)", 1, true), shop)
  -- The parameter called name is no field.
  assert(shop:find("function Shop.line(name: string", 1, true), shop)
end

--- A method of a class is renamed in the class, in the links to it and at its calls in another module: on a value, on
--- what a call of it gives, and past an argument that calls a method of the name on another class, which stays. The file of the class names the method nowhere else.
local function test_a_method_of_a_class_is_renamed_at_its_calls(tmp: string)
  local project = project_in(tmp)
  assert(Fs.write(project .. "/pots.tl",
    "--- A pot: [`Pot:open`] lifts its lid.\nlocal class Pot\n  mut lid: boolean\n\n" ..
      "  --- Takes the lid off.\n  function open(self): Pot\n    self.lid = false\n    return self\n  end\n\n" ..
      "  --- Puts it on where `lid` is true.\n  function put(self, lid: boolean): Pot\n    self.lid = lid\n" ..
      "    return self\n  end\nend\n\n--- Kitchen things.\nlocal record Pots\n  type Pot = Pot\nend\n\nreturn Pots\n"))
  assert(Fs.write(project .. "/jars.tl",
    "--- A jar.\nlocal class Jar\n  full: boolean\n\n  --- Opens it.\n  function open(self): boolean\n" ..
      "    return self.full\n  end\n\n  --- Shuts it.\n  function lift(self): boolean\n    return self.full\n  end\nend\n\n" ..
      "--- Jars.\nlocal record Jars\n  type Jar = Jar\nend\n\nreturn Jars\n"))
  assert(Fs.write(project .. "/cook.tl",
    "local Jars = require(\"jars\")\nlocal Pots = require(\"pots\")\n\n--- Cooks.\n" ..
      "local function cook(pot: Pots.Pot, jar: Jars.Jar): Pots.Pot\n" ..
      "  local _ = pot:open():open()\n  return pot:put(jar:open()):open()\nend\n\nreturn cook\n"))
  local result = cosmic(project, { "fix", "--rename", "Pot:open=lift" })
  assert(result.code == 0, result.stdout .. result.stderr)
  local pots = read(project .. "/pots.tl")
  assert(pots:find("function lift(self): Pot", 1, true), pots)
  assert(pots:find("A pot: [`Pot:lift`]", 1, true), pots)
  assert(read(project .. "/jars.tl"):find("function open(self): boolean", 1, true) ~= nil)
  local cook = read(project .. "/cook.tl")
  assert(cook:find("local _ = pot:lift():lift()\n  return pot:put(jar:open()):lift()", 1, true), cook)
end

--- A method is renamed on `self` and on what a call gives, and a variable of its name stays. A call on a value that may be
--- of another class with a method of the name stays too, and the build after names its line.
local function test_a_rename_of_a_method_leaves_a_union_and_a_variable_of_the_name(tmp: string)
  local project = project_in(tmp)
  assert(Fs.write(project .. "/kitchen.tl",
    "--- What opens.\nlocal interface Opens\n  open: function(o: Opens): boolean\nend\n\n" ..
      "--- A pot.\nlocal class Pot\n  lid: boolean\n\n  --- Opens it.\n  function open(self): boolean\n    return self.lid\n  end\n\n" ..
      "  --- Opens it twice.\n  function twice(self): boolean\n    return self:open() and self:open()\n  end\n\n" ..
      "  --- Itself.\n  function same(self): Pot\n    return self\n  end\n\n" ..
      "  --- Opens it by another.\n  function by(self): boolean\n    return self:same():open()\n  end\nend\n\n" ..
      "--- A jar.\nlocal class Jar\n  lid: boolean\n\n  --- Opens it.\n  function open(self): boolean\n    return self.lid\n  end\n\n" ..
      "  --- Lifts it.\n  function lift(self): boolean\n    return not self.lid\n  end\nend\n\n" ..
      "--- Kitchen things.\nlocal record Kitchen\n  type Opens = Opens\n  type Pot = Pot\n  type Jar = Jar\nend\n\n" ..
      "--- Opens either.\nfunction Kitchen.either(p: Pot | Jar): boolean\n  return p:open()\nend\n\n" ..
      "--- Opens `it`.\nfunction Kitchen.use(it: Opens): boolean\n  return it:open()\nend\n\n" ..
      "--- Uses `open`.\nfunction Kitchen.cook(open: Pot): boolean\n  return Kitchen.use(open)\nend\n\nreturn Kitchen\n"))
  local result = cosmic(project, { "fix", "--rename", "Pot:open=lift" })
  local said = result.stdout .. result.stderr
  local kitchen = read(project .. "/kitchen.tl")
  assert(kitchen:find("return self:lift() and self:lift()", 1, true), kitchen .. said)
  assert(kitchen:find("function Kitchen.either(p: Pot | Jar): boolean\n  return p:open()", 1, true), kitchen)
  assert(kitchen:find("return self:same():lift()", 1, true), kitchen)
  local _, line = kitchen:match("^(.-)return p:open%(%)")!:gsub("\n", "")
  assert(said:find("kitchen.tl:" .. tostring(line + 1) .. ":", 1, true) ~= nil, said)
  assert(kitchen:find("return Kitchen.use(open)", 1, true), kitchen)
  assert(result.code ~= 0, said)
end

--- On a line that names the field of two records, the one of the record is renamed and the other stays: no line is left.
local function test_a_rename_tells_two_records_apart_on_one_line(tmp: string)
  local project = project_in(tmp)
  assert(Fs.write(project .. "/both.tl",
    "--- Both.\nlocal record Both\n  --- A jar.\n  record Jar\n    name: string\n  end\n\n  --- A pot.\n  record Pot\n" ..
      "    name: string\n  end\nend\n\n--- Their names.\nfunction Both.names(p: Both.Pot, j: Both.Jar): string\n" ..
      "  return p.name .. j.name\nend\n\n--- The same over two lines.\n" ..
      "function Both.over(p: Both.Pot, j: Both.Jar): string\n  local out = p\n    .name .. j.name\n  return out\nend\n\n" ..
      "return Both\n"))
  local result = cosmic(project, { "fix", "--rename", "Both.Pot.name=label" })
  local said = result.stdout .. result.stderr
  assert(result.code == 0, said)
  assert(read(project .. "/both.tl"):find("return p.label .. j.name", 1, true) ~= nil, said)
  assert(read(project .. "/both.tl"):find("%.label %.%. j%.name\n  return out") ~= nil, said)
  assert(said:find("3 places in 1 file;", 1, true) ~= nil, said)
end

--- Two classes of one name, each with a method of the old name and the other of the new one: a call through the name of
--- the class is not renamed in a file where that name is the other class's.
local function test_a_rename_of_a_method_leaves_another_class_of_the_name(tmp: string)
  local project = project_in(tmp)
  local class_text = "--- A pot.\nlocal class Pot\n  name: string\n\n  --- Opens it.\n  function open(self): string\n" ..
    "    return self.name\n  end\n"
  assert(Fs.write(project .. "/pot.tl", class_text .. "end\n\nreturn Pot\n"))
  assert(Fs.write(project .. "/garden.tl",
    "local Kitchen = require(\"pot\")\n\n" .. class_text ..
      "\n  --- Lifts it.\n  function lift(self): string\n    return self.name .. \"!\"\n  end\nend\n\n--- Garden.\n" ..
      "local record Garden\n  type Pot = Pot\nend\n\n--- Opens both.\n" ..
      "function Garden.both(k: Kitchen, g: Pot): string\n  return Kitchen.open(k) .. Pot.open(g)\nend\n\nreturn Garden\n"))
  local result = cosmic(project, { "fix", "--rename", "pot.open=lift" })
  local said = result.stdout .. result.stderr
  assert(result.code == 0, said)
  assert(read(project .. "/garden.tl"):find("return Kitchen.lift(k) .. Pot.open(g)", 1, true) ~= nil, said)
end

--- A project with a template: a call in a function given to the template is renamed.
local function test_a_rename_of_a_method_reads_no_template_as_teal(tmp: string)
  local project = project_in(tmp)
  assert(Fs.write(project .. "/page.tmpl", "{{type Page from page_data}}{{mode text -}}\nTo open: {{.title}}\n"))
  assert(Fs.write(project .. "/page_data.tl",
    "--- A pot.\nlocal class Pot\n  lid: string\n\n  --- Takes the lid off.\n  function open(self): Pot\n" ..
      "    return self\n  end\nend\n\n--- Data of a page.\nlocal record PageData\n  title: string\n" ..
      "  show: function(Pot): string\nend\n\n--- The module.\nlocal record M\n  type Page = PageData\n" ..
      "  type Pot = Pot\nend\n\nreturn M\n"))
  assert(Fs.write(project .. "/cook.tl",
    "local Page = require(\"page\")\n\n--- Cooks.\nlocal function cook(): string\n" ..
      "  return Page.render({ title = \"a\", show = function(p) return p:open().lid end })\nend\n\nreturn cook\n"))
  local result = cosmic(project, { "fix", "--rename", "Pot:open=lift" })
  local said = result.stdout .. result.stderr
  assert(result.code == 0, said)
  assert(read(project .. "/cook.tl"):find("return p:lift().lid", 1, true) ~= nil, said)
end

--- A function that is a field of its record and is defined after is renamed at both places and at its call.
local function test_a_function_declared_as_a_field_is_renamed_at_both_places(tmp: string)
  local project = project_in(tmp)
  assert(Fs.write(project .. "/lids.tl",
    "--- Lids.\nlocal record Lids\n  --- Opens one.\n  open: function(lid: string): string\nend\n\n" ..
      "function Lids.open(lid: string): string\n  return lid\nend\n\nreturn Lids\n"))
  assert(Fs.write(project .. "/cook.tl",
    "local Lids = require(\"lids\")\n\n--- Cooks.\nlocal function cook(): string\n  return Lids.open(\"a\")\nend\n\n" ..
      "return cook\n"))
  local result = cosmic(project, { "fix", "--rename", "Lids.open=lift" })
  local said = result.stdout .. result.stderr
  assert(result.code == 0, said)
  local lids = read(project .. "/lids.tl")
  assert(lids:find("  lift: function(lid: string): string\n", 1, true), lids)
  assert(lids:find("function Lids.lift(lid: string)", 1, true), lids)
  assert(read(project .. "/cook.tl"):find("Lids.lift(\"a\")", 1, true) ~= nil, said)
end

--- A field of an interface is renamed in each type that lists it: a record that repeats it, one that leaves it out, one
--- below through another interface, and the method of a class. The field of the name of another record stays.
local function test_a_field_of_an_interface_is_renamed_in_the_types_that_list_it(tmp: string)
  local project = project_in(tmp)
  assert(Fs.write(project .. "/shapes.tl",
    "--- Shapes.\nlocal record Shapes\n  --- Named.\n  interface Named\n    name: string\n  end\n\n" ..
      "  --- Sized.\n  interface Sized is Named\n    size: integer\n  end\n\n" ..
      "  --- A dot.\n  record Dot is Named\n    name: string\n  end\n\n" ..
      "  --- A box.\n  record Box is Sized\n    name: string\n    size: integer\n  end\n\n" ..
      "  --- A line.\n  record Line is Named\n    width: integer\n  end\n\n" ..
      "  --- No shape.\n  record Other\n    name: string\n  end\nend\n\nreturn Shapes\n"))
  assert(Fs.write(project .. "/draw.tl",
    "local Shapes = require(\"shapes\")\n\n--- Draws.\n" ..
      "local function draw(n: Shapes.Named, d: Shapes.Dot, b: Shapes.Box, l: Shapes.Line, o: Shapes.Other): string\n" ..
      "  local dot: Shapes.Dot = { name = n.name }\n" ..
      "  local line: Shapes.Line = { name = d.name, width = 1 }\n" ..
      "  return dot.name .. line.name .. b.name .. l.name .. o.name\nend\n\nreturn draw\n"))
  local result = cosmic(project, { "fix", "--rename", "Shapes.Named.name=label" })
  local said = result.stdout .. result.stderr
  assert(result.code == 0, said)
  local shapes = read(project .. "/shapes.tl")
  local _, renamed = shapes:gsub("label: string", "")
  assert(renamed == 3, shapes)
  assert(shapes:find("record Other\n    name: string", 1, true), shapes)
  local draw = read(project .. "/draw.tl")
  assert(draw:find("{ label = n.label }", 1, true), draw)
  assert(draw:find("{ label = d.label, width = 1 }", 1, true), draw)
  assert(draw:find("return dot.label .. line.label .. b.label .. l.label .. o.name", 1, true), draw)
end

--- A read on a union is renamed where every member has the field from the renamed one's interface, and so is a link to
--- the field of a type that declares it again.
local function test_a_field_of_an_interface_is_renamed_on_a_union_and_in_links_below(tmp: string)
  local project = project_in(tmp)
  assert(Fs.write(project .. "/shapes.tl",
    "--- Shapes: [`Dot.name`] and [`Shapes.Line.width`].\nlocal record Shapes\n  --- Named.\n  interface Named\n" ..
      "    name: string\n  end\n\n  --- A dot.\n  record Dot is Named\n    kind: \"dot\"\n    name: string\n  end\n\n" ..
      "  --- A line.\n  record Line is Named\n    kind: \"line\"\n    width: integer\n  end\n\n" ..
      "  --- Either.\n  type Node = Dot | Line\nend\n\n--- Reads either.\n" ..
      "function Shapes.read(n: Shapes.Node): string\n  return n.name\nend\n\nreturn Shapes\n"))
  local result = cosmic(project, { "fix", "--rename", "Shapes.Named.name=label" })
  local said = result.stdout .. result.stderr
  assert(result.code == 0, said)
  local shapes = read(project .. "/shapes.tl")
  assert(shapes:find("return n.label", 1, true), shapes .. said)
  assert(shapes:find("[`Dot.label`] and [`Shapes.Line.width`]", 1, true), shapes .. said)
end

--- A union is renamed by the declarations of its members: one of covered generic types is, and one with another type of
--- a covered type's name is left. A link with no module stays where its file has a type of the name.
local function test_a_rename_tells_types_of_one_name_apart(tmp: string)
  local project = project_in(tmp)
  assert(Fs.write(project .. "/a.tl",
    "--- A.\nlocal record A\n  --- Named.\n  interface Named\n    name: string\n  end\n\n" ..
      "  --- A dot.\n  record Dot<T> is Named\n    kind: \"dot\"\n    name: string\n    held?: T\n  end\n\n" ..
      "  --- A line.\n  record Line is Named\n    kind: \"line\"\n    width: integer\n  end\nend\n\n" ..
      "--- Reads either.\nfunction A.either(n: A.Dot<integer> | A.Line): string\n  return n.name\nend\n\n" ..
      "return A\n"))
  assert(Fs.write(project .. "/b.tl",
    "--- B.\nlocal record B\n  --- No shape.\n  record Dot\n    kind: \"other\"\n    name: string\n  end\nend\n\n" ..
      "return B\n"))
  assert(Fs.write(project .. "/c.tl",
    "--- [`a.Dot.name`] and its own [`Dot.name`].\n--- Through the record: [`A.Dot.name`].\nlocal A = require(\"a\")\nlocal B = require(\"b\")\n\n" ..
      "--- A dot.\nlocal record Dot\n  name: string\nend\n\n--- Reads either.\n" ..
      "local function read(d: A.Line | B.Dot, own: Dot): string\n  return d.name .. own.name\nend\n\nreturn read\n"))
  local result = cosmic(project, { "fix", "--rename", "a.A.Named.name=label" })
  local said = result.stdout .. result.stderr
  assert(read(project .. "/a.tl"):find("return n.label", 1, true), read(project .. "/a.tl") .. said)
  local c = read(project .. "/c.tl")
  assert(c:find("return d.name .. own.name", 1, true), c .. said)
  assert(c:find("its own [`Dot.name`]", 1, true), c .. said)
  assert(c:find("--- [`a.Dot.label`]", 1, true), c .. said)
  assert(c:find("record: [`A.Dot.label`]", 1, true), c .. said)
  -- A.Line has label now, and B.Dot does not: the build names the read for a hand.
  assert(result.code ~= 0 and said:find("c.tl:", 1, true) ~= nil, said)
end

--- A link with no module names the member of the file's own type, where it has one of the renamed one's name.
local function test_a_link_to_a_files_own_type_of_the_renamed_ones_name_stays(tmp: string)
  local project = project_in(tmp)
  assert(Fs.write(project .. "/a.tl",
    "--- A.\nlocal record A\n  --- Named.\n  record Named\n    name: string\n  end\nend\n\n" ..
      "--- Reads it.\nfunction A.read(n: A.Named): string\n  return n.name\nend\n\nreturn A\n"))
  assert(Fs.write(project .. "/c.tl",
    "--- [`a.Named.name`] and its own [`Named.name`].\nlocal A = require(\"a\")\n\n" ..
      "--- Named.\nlocal record Named\n  name: string\nend\n\n--- Reads either.\n" ..
      "local function read(d: A.Named, own: Named): string\n  return A.read(d) .. own.name\nend\n\nreturn read\n"))
  local result = cosmic(project, { "fix", "--rename", "a.A.Named.name=label" })
  local said = result.stdout .. result.stderr
  assert(result.code == 0, said)
  local c = read(project .. "/c.tl")
  assert(c:find("--- [`a.Named.label`] and its own [`Named.name`].", 1, true), c .. said)
end

--- A class writes the method an interface declares: both are renamed, and the calls on either. Where a type has the
--- name from another interface as well, the rename is refused and nothing is written.
local function test_a_method_an_interface_declares_is_renamed_in_its_classes(tmp: string)
  local project = project_in(tmp)
  local pots = "--- What opens.\nlocal interface Opens\n  open: function(o: Opens): boolean\nend\n\n" ..
    "--- What shuts.\nlocal interface Shuts\n  open: function(o: Shuts): boolean\nend\n\n" ..
    "--- A pot.\nlocal class Pot is Opens\n  lid: boolean\n\n  --- Opens it.\n  function open(self): boolean\n" ..
    "    return self.lid\n  end\nend\n\n--- Pots.\nlocal record Pots\n  type Opens = Opens\n  type Shuts = Shuts\n" ..
    "  type Pot = Pot\nend\n\n--- Opens both.\nfunction Pots.both(o: Opens, p: Pot, s: Shuts): boolean\n" ..
    "  return o:open() and p:open() and s:open()\nend\n\nreturn Pots\n"
  assert(Fs.write(project .. "/pots.tl", pots))
  local result = cosmic(project, { "fix", "--rename", "Opens.open=lift" })
  local said = result.stdout .. result.stderr
  local after = read(project .. "/pots.tl")
  assert(result.code == 0, said .. after)
  assert(after:find("  function lift(self): boolean", 1, true), after)
  assert(after:find("o:lift() and p:lift() and s:open()", 1, true), after)
  assert(Fs.write(project .. "/pots.tl", (pots:gsub("%-%-%- A pot.\nlocal class Pot is Opens",
    "--- Both.\nlocal interface Both is Opens, Shuts\nend\n\n--- A pot.\nlocal class Pot is Both"))))
  local kept = cosmic(project, { "fix", "--rename", "Opens.open=lift" })
  assert(kept.code ~= 0 and (kept.stdout .. kept.stderr):find("has open from Shuts too", 1, true) ~= nil,
    kept.stdout .. kept.stderr)
  assert(read(project .. "/pots.tl"):find("local interface Opens\n  open:", 1, true) ~= nil)
end

--- A type below an interface that has the new name already, its own or from another interface, refuses the rename
--- before anything is written.
local function test_a_rename_of_an_interface_field_is_refused_where_a_type_below_has_the_name(tmp: string)
  local project = project_in(tmp)
  local text = "--- Shapes.\nlocal record Shapes\n  --- Named.\n  interface Named\n    mut name: string\n  end\nend\n\n" ..
    "return Shapes\n"
  assert(Fs.write(project .. "/shapes.tl", text))
  assert(Fs.write(project .. "/dot.tl",
    "local Shapes = require(\"shapes\")\n\n--- A dot.\nlocal record Dot is Shapes.Named\n  mut label: string\nend\n\nreturn Dot\n"))
  local result = cosmic(project, { "fix", "--rename", "Shapes.Named.name=label" })
  local said = result.stdout .. result.stderr
  assert(result.code ~= 0 and said:find("Dot has a member label already", 1, true) ~= nil, said)
  assert(read(project .. "/shapes.tl") == text)
  -- The file of the type below names neither field.
  assert(Fs.write(project .. "/marks.tl",
    "--- Marks.\nlocal record Marks\n  --- Labelled.\n  interface Labelled\n    label: string\n  end\nend\n\nreturn Marks\n"))
  assert(Fs.write(project .. "/dot.tl",
    "local Marks = require(\"marks\")\nlocal Shapes = require(\"shapes\")\n\n--- Dots.\nlocal record Dots\n" ..
      "  --- A dot.\n  interface Dot is Shapes.Named, Marks.Labelled\n  end\nend\n\nreturn Dots\n"))
  local inherited = cosmic(project, { "fix", "--rename", "Shapes.Named.name=label" })
  assert(inherited.code ~= 0 and inherited.stderr:find("Dot has a member label already", 1, true) ~= nil,
    inherited.stdout .. inherited.stderr)
  assert(read(project .. "/shapes.tl") == text)
end

--- Two functions each declare a record of one name: the one that lists the interface is renamed, with the function
--- defined in it, and the other stays.
local function test_a_rename_of_an_interface_field_leaves_another_type_of_the_name(tmp: string)
  local project = project_in(tmp)
  local function maker(name: string, lists: string): string
    return "--- Opens.\nfunction Kit." .. name .. "(): string\n  local record Loc" .. lists ..
      "\n    open: function(s: string): string\n  end\n  function Loc.open(s: string): string\n    return s\n  end\n" ..
      "  return Loc.open(\"a\")\nend\n\n"
  end
  assert(Fs.write(project .. "/kit.tl",
    "--- Kit.\nlocal record Kit\n  --- Opens.\n  interface Opens\n    open: function(s: string): string\n  end\nend\n\n" ..
      maker("one", " is Kit.Opens") .. maker("two", "") .. "return Kit\n"))
  local result = cosmic(project, { "fix", "--rename", "Kit.Opens.open=lift" })
  local said = result.stdout .. result.stderr
  local kit = read(project .. "/kit.tl")
  assert(result.code == 0, said .. kit)
  local one, two = kit:match("(function Kit.one.*)(function Kit.two.*)$")
  assert(one ~= nil and two ~= nil and one:find("open", 1, true) == nil, kit)
  assert(two:find("lift", 1, true) == nil, kit)
end

--- A line of a Teal code block of a Markdown file that has the old name is told and not changed; a line of another block
--- or of prose is not told, nor is a file that names neither the module nor its record.
local function test_a_rename_tells_the_lines_of_code_blocks(tmp: string)
  local project = project_in(tmp)
  local readme = "# Shop\n\nCall x.format here.\n\n```teal\nlocal Money = require(\"money\")\n" ..
    "print(Money.format(1))\nprint(Money.formats)\n```\n\n```sh\necho a.format\n```\n"
  assert(Fs.write(project .. "/README.md", readme))
  assert(Fs.write(project .. "/other.md", "# Other\n\n```teal\nprint(string.format(\"a\"))\n```\n"))
  local result = cosmic(project, { "fix", "--rename", "Money.format=render" })
  local said = result.stdout .. result.stderr
  assert(result.code == 0, said)
  assert(said:find("README.md:7: a code block names .format", 1, true), said)
  local _, told = said:gsub("a code block names", "")
  assert(told == 1, said)
  assert(read(project .. "/README.md") == readme)
end

--- A rename that names no member, no new name, a keyword or a name its record has already, is refused before anything
--- is written; `check` takes no rename.
local function test_a_rename_is_refused_where_it_names_nothing(tmp: string)
  local project = project_in(tmp)
  local before = read(project .. "/money.tl")
  local none = cosmic(project, { "fix", "--rename", "Money.nothing=x" })
  assert(none.code ~= 0 and (none.stderr .. none.stdout):find("names no member", 1, true) ~= nil, none.stdout .. none.stderr)
  local bad = cosmic(project, { "fix", "--rename", "Money.format=Money.render" })
  assert(bad.code == 2 and (bad.stderr .. bad.stdout):find("is no name", 1, true) ~= nil, bad.stdout .. bad.stderr)
  local keyword = cosmic(project, { "fix", "--rename", "Money.format=end" })
  assert(keyword.code == 2 and (keyword.stderr .. keyword.stdout):find("keyword", 1, true) ~= nil,
    keyword.stdout .. keyword.stderr)
  local taken = cosmic(project, { "fix", "--rename", "Shop.line=show" })
  assert(taken.code ~= 0 and (taken.stderr .. taken.stdout):find("declared already", 1, true) ~= nil,
    taken.stdout .. taken.stderr)
  local checked = cosmic(project, { "check", "--rename", "Money.format=render" })
  assert(checked.code == 2 and checked.stderr:find("no such option: --rename", 1, true) ~= nil,
    checked.stdout .. checked.stderr)
  assert(read(project .. "/money.tl") == before)
end
