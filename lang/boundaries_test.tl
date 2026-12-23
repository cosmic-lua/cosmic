--- Tests of [`lang.boundaries`]: the kinds each form of type admits, the spelling the worker's `__cosmic_tc` reads, and that
--- the hook takes that spelling. The property over random types is in [`lang.boundaries_fuzz_test`].
local Boundaries = require("lang.boundaries")
local BoundaryChecks = require("lang.boundary_checks")
local Programs = require("lang.types_programs")
local Test = require("cosmic.test")
local Types = require("lang.types")
local worker = require("internal.build.test_worker")
local BoundariesFixture = require("internal.build.boundaries_fixture")

Test.policy{}

local record World
  store: Types.Store
  fixture: Programs.Fixture
end

local function world(): World
  local store = Types.new()
  return { store = store, fixture = Programs.fixture(store) }
end

local function decl_of(w: World, name: string): Types.Decl
  local decl = w.fixture.decls[name]
  if decl == nil then
    error("the fixture declares no " .. name, 2)
  end
  return decl
end

local function named(w: World, name: string, args?: {Types.Type}): Types.Type
  return w.store:named(decl_of(w, name), args)
end

--- The spelling of the kinds of `t`, with "-" for a type that is not checked.
local function spec(t: Types.Type): string
  return Boundaries.spec(Boundaries.kinds(t))
end

local function same(got: string, want: string)
  assert(got == want, "\n   got: " .. got .. "\n  want: " .. want)
end

local function test_the_numbers()
  local w = world()
  same(spec(w.store.integer), "integer")
  same(spec(w.store.number), "number")
  same(spec(w.store:union({ w.store.integer, w.store.string })), "integer|string")
  -- `integer` is in `number`, so the pair is the one `number` and no check of the whole number.
  same(spec(w.store:union({ w.store.integer, w.store.number })), "number")
end

local function test_a_string_and_an_enum_are_strings_and_the_enum_keeps_its_members()
  local w = world()
  same(spec(w.store.string), "string")
  local string_kinds = Boundaries.kinds(w.store.string)
  assert(string_kinds ~= nil and string_kinds.strings == nil, "a string has any text")
  local color = named(w, "Color")
  same(spec(color), "string")
  local kinds = Boundaries.kinds(color)
  assert(kinds ~= nil and kinds.strings ~= nil)
  same(table.concat(kinds.strings, ","), "blue,green,red")
  -- Two enums: the values of both. An enum beside `string` is `string`, which any text satisfies.
  local both = Boundaries.kinds(w.store:union({ color, named(w, "Odd") }))
  assert(both ~= nil and both.strings ~= nil)
  same(table.concat(both.strings, ","), "a\"b,blue,green,ok,red,\255")
  local mixed = Boundaries.kinds(w.store:union({ color, w.store.integer }))
  assert(mixed ~= nil and mixed.strings ~= nil and #mixed.strings == 3)
  same(spec(w.store:union({ color, w.store.string })), "string")
end

local function test_booleans_are_boolean_and_nil_is_there_only_where_the_type_has_it()
  local w = world()
  same(spec(w.store.boolean), "boolean")
  same(spec(w.store:atom("true")), "boolean")
  same(spec(w.store:atom("false")), "boolean")
  same(spec(w.store:atom("nil")), "nil")
  same(spec(w.store.string), "string")
  same(spec(w.store:optional(w.store.string)), "string|nil")
  same(spec(w.store:optional(w.store.integer)), "integer|nil")
  same(spec(w.store:optional(named(w, "Node"))), "table|nil")
  same(spec(w.store:union({ w.store:atom("true"), w.store.integer })), "integer|boolean")
end

local function test_collections_records_and_interfaces_are_tables()
  local w = world()
  same(spec(w.store:array(w.store.integer)), "table")
  same(spec(w.store:array(w.store.integer, true)), "table")
  same(spec(w.store:map(w.store.string, w.store.integer)), "table")
  same(spec(named(w, "Node")), "table")
  same(spec(named(w, "List", { w.store.string })), "table")
  -- A declaration used as a value is the table of its functions.
  same(spec(w.store:named(decl_of(w, "Node"), nil, true)), "table")
  -- A userdata record may implement an interface, so a value of the interface may be one.
  same(spec(named(w, "Stream.Reader")), "table|userdata")
  -- The userdata record used as a value is the table of its functions.
  same(spec(w.store:named(decl_of(w, "Handle"), nil, true)), "table")
  local record_kinds = Boundaries.kinds(named(w, "Node"))
  assert(record_kinds ~= nil and record_kinds.classes == nil)
end

local function test_a_class_is_named_and_beside_another_table_is_a_table()
  local w = world()
  local file = named(w, "File")
  same(spec(file), "class m.File")
  same(spec(w.store:optional(w.store:union({ file, w.store.string }))), "string|class m.File|nil")
  local kinds = Boundaries.kinds(file)
  assert(kinds ~= nil and kinds.classes ~= nil)
  assert(#kinds.classes == 1 and kinds.classes[1] == decl_of(w, "File"))
  -- Where a table of another kind is admitted too, the metatable says nothing.
  local with_record = Boundaries.kinds(w.store:union({ file, named(w, "Node") }))
  assert(with_record ~= nil and with_record.classes == nil and Boundaries.spec(with_record) == "table")
  local with_array = Boundaries.kinds(w.store:union({ file, w.store:array(w.store.integer) }))
  assert(with_array ~= nil and with_array.classes == nil)
  local as_value = Boundaries.kinds(w.store:named(decl_of(w, "File"), nil, true))
  assert(as_value ~= nil and as_value.classes == nil)
  local optional = Boundaries.kinds(w.store:optional(file))
  assert(optional ~= nil and optional.classes ~= nil and #optional.classes == 1)
  -- A spec is split at these characters, which the path of a module may hold.
  local odd = w.store:declare("class", "a;b|c", { "Odd" }, 0)
  w.store:define(odd, { tparams = {}, supers = {}, fields = {}, methods = {}, values = {} })
  same(spec(w.store:named(odd)), "class a,b,c.Odd")
  -- The values of a schema are the database's handles, which are no instances of its table.
  local schema = w.store:declare("class", "m", { "Notes" }, 0)
  w.store:define(schema, { tparams = {}, supers = {}, fields = {}, methods = {}, values = {}, schema = "" })
  same(spec(w.store:named(schema)), "table")
end

local function test_a_userdata_is_a_userdata_and_a_function_a_function()
  local w = world()
  same(spec(named(w, "Handle")), "userdata")
  same(spec(w.store:fn({ params = { { type = w.store.integer } } })), "function")
  same(spec(w.store:union({ named(w, "Handle"), w.store:fn({}), w.store.string })), "string|function|userdata")
end

local function test_a_type_that_says_nothing_of_its_value_is_not_checked()
  local w = world()
  same(spec(w.store.any), "-")
  same(spec(w.store.invalid), "-")
  same(spec(w.store:var(0, 0)), "-")
  assert(Boundaries.kinds(w.store.any) == nil)
  -- A variable inside a union leaves it open, and so does one inside an array no value is read from.
  same(spec(w.store:union({ w.store:var(0, 0), w.store.integer })), "-")
  same(spec(w.store:array(w.store.any)), "table")
  same(spec(w.store:optional(w.store.any)), "-")
end

local function test_never_admits_no_kind()
  local w = world()
  local kinds = Boundaries.kinds(w.store.never)
  assert(kinds ~= nil and #kinds.list == 0)
  same(Boundaries.spec(kinds), "")
end

--- `type Json = string | {Json}`, in the module `m`.
local function json(w: World): Types.Type
  local decl = w.store:declare("alias", "m", { "Json" }, 0)
  local use = w.store:named(decl)
  w.store:define(decl, {
    tparams = {}, supers = {}, fields = {}, methods = {}, values = {},
    alias = w.store:union({ w.store.string, w.store:array(use), w.store:map(w.store.string, use) }),
  })
  return use
end

local function test_a_recursive_alias_is_its_top_level_kinds_and_its_elements_are_not_checked()
  local w = world()
  local value = json(w)
  same(spec(value), "string|table")
  same(spec(w.store:optional(value)), "string|table|nil")
  same(spec(w.store:array(value)), "table")
end

local function test_an_alias_with_no_body_yet_is_not_checked()
  local w = world()
  local decl = w.store:declare("alias", "m", { "Later" }, 0)
  same(spec(w.store:named(decl)), "-")
end

local crossing = BoundariesFixture.crossing

local violations_met = BoundariesFixture.violations_met

--- The spelling is the worker's: a value of a kind the type admits passes the hook, a value of another is one violation
--- that names the declared kinds and the kind it was.
local function test_the_hook_takes_the_spelling()
  local w = world()
  local cross = crossing()
  local text = "f;lang/boundaries_test.tl:1;field;" .. spec(w.store:optional(w.store.integer))
  local before = violations_met()
  cross(text, 1)
  cross(text, nil)
  assert(violations_met() == before, "a value the type admits was recorded")
  cross(text, 1.5)
  cross(text, "text")
  local met = worker.violations()
  assert(violations_met() == before + 2, "two values of other kinds were one violation each")
  local last = met[#met]
  assert(last ~= nil and last.kind == "field" and last.declared == "integer|nil" and last.actual == "string")
  -- A type that is not checked is "-": nothing is held to it.
  local free = "f;lang/boundaries_test.tl:2;field;" .. spec(w.store.any)
  cross(free, "anything")
  cross(free, nil)
  assert(violations_met() == before + 2)
end

--- An integer enum declared in `m`, whose members stand for `numbers`, or for no integer the store keeps where there are
--- none.
local function integer_enum(w: World, name: string, members: mut {string}, numbers?: mut {integer}): Types.Type
  local decl = w.store:declare("integer_enum", "m", { name }, 0)
  w.store:define(decl, { tparams = {}, supers = {}, fields = {}, methods = {}, values = members, numbers = numbers })
  return w.store:named(decl)
end

--- An integer enum admits only its members' integers, so untyped code cannot pass 99 as a `State`: the spelling names
--- them, and the hook records an integer that is no member as it records a value of another kind.
local function test_an_integer_enum_admits_only_its_members()
  local w = world()
  local state = integer_enum(w, "State", { "Idle", "Busy", "Done" }, { 0, 1, 2 })
  same(spec(state), "integer:0,1,2")
  same(spec(w.store:optional(state)), "integer:0,1,2|nil")
  local sparse = integer_enum(w, "Sparse", { "Low", "High" }, { 10, -4 })
  same(spec(w.store:union({ state, sparse })), "integer:-4,0,1,2,10")
  -- Beside `integer` or `number`, any integer is admitted.
  same(spec(w.store:union({ state, w.store.integer })), "integer")
  same(spec(w.store:union({ state, w.store.number })), "number")
  -- An enum whose maker kept no integers is held to "integer" alone, as before the store kept them.
  same(spec(integer_enum(w, "Unkept", { "A" })), "integer")
  -- The table of the members is a table.
  local state_decl = assert(if state.tag == "named" then state.decl else nil end)
  same(spec(w.store:named(state_decl, nil, true)), "table")
  local cross = crossing()
  local text = "f;lang/boundaries_test.tl:4;field;" .. spec(w.store:optional(state))
  local before = violations_met()
  cross(text, 0)
  cross(text, 2)
  cross(text, nil)
  assert(violations_met() == before, "a member was recorded")
  cross(text, 99)
  local met = worker.violations()
  assert(violations_met() == before + 1, "an integer that is no member was not recorded")
  local last = met[#met]
  assert(last ~= nil and last.declared == "integer:0,1,2|nil" and last.actual == "integer 99", last and last.actual)
  cross(text, 1.0)
  assert(violations_met() == before + 2, "a float was admitted")
end

--- The inline test a checked compile writes for an integer enum is true exactly where the hook records: members that
--- leave gaps and are negative, the most negative integer among them, and a spec that lists "number" beside them, which
--- admits any number.
local function test_the_inline_test_of_an_integer_enum_agrees_with_the_hook()
  local w = world()
  local cross = crossing()
  local cases: {{integer}} = { { -4, 3, 7 }, { math.mininteger, 0 }, { -2, -1, 0 } }
  for i, members in ipairs(cases) do
    local names: mut {string} = {}
    local numbers: mut {integer} = {}
    for j, n in ipairs(members) do
      names[j] = "M" .. tostring(j)
      numbers[j] = n
    end
    local t = integer_enum(w, "Agree" .. tostring(i), names, numbers)
    local kinds = assert(Boundaries.kinds(t))
    local test = BoundaryChecks.mismatch("x", kinds)
    local inline = assert(load("local _ENV = { __cosmic_ty = type, __cosmic_mt = math.type } local x = ... return " .. test, "=inline"))
    local text = "f;lang/boundaries_test.tl:" .. tostring(10 + i) .. ";field;" .. Boundaries.spec(kinds)
    for _, expression in ipairs({ "-5", "-4", "-3", "-2", "-1", "0", "1", "3", "7", "8", "math.mininteger",
        "math.maxinteger", "3.0", "0.5", "'3'", "{}" }) do
      local value = assert(load("return " .. expression, "=value"))()
      local before = violations_met()
      cross(text, value)
      local recorded = violations_met() > before
      assert(inline(value) == recorded, test .. " on " .. expression .. ": the hook recorded " .. tostring(recorded))
    end
  end
  -- Beside "number" a spec's members admit any number, as the store's kinds never write.
  local wide = "f;lang/boundaries_test.tl:20;field;integer:1,2|number"
  local before = violations_met()
  cross(wide, 99)
  cross(wide, 0.5)
  assert(violations_met() == before, "a number was recorded where the spec admits any")
end

--- A userdata record of the standard library that is a thread at run time, declared in `m` as the stdlib's is.
local function thread_type(w: World, name: string): Types.Type
  local decl = w.store:declare("userdata", "m", { name }, 0)
  w.store:define(decl, { tparams = {}, supers = {}, fields = {}, methods = {}, values = {} })
  return w.store:named(decl)
end

--- A coroutine is a thread at run time, though the standard library declares `Coroutine` a userdata: a kind of
--- "userdata" would record every real one as a violation.
local function test_a_coroutine_is_not_checked_as_a_userdata()
  local w = world()
  local coroutine_type = thread_type(w, "Coroutine")
  same(spec(coroutine_type), "-")
  same(spec(w.store:optional(coroutine_type)), "-")
  local cross = crossing()
  local before = violations_met()
  cross("f;lang/boundaries_test.tl:3;field;" .. spec(coroutine_type), coroutine.create(function()
  end))
  assert(violations_met() == before, "a real coroutine was recorded")
  -- Another userdata record is a userdata.
  same(spec(named(w, "Handle")), "userdata")
end

--- Aliases that reach each other through their unions are each read once.
local function test_aliases_that_name_each_other_in_their_unions_end()
  local w = world()
  local a = w.store:declare("alias", "m", { "A" }, 0)
  local b = w.store:declare("alias", "m", { "B" }, 0)
  local use_a, use_b = w.store:named(a), w.store:named(b)
  w.store:define(a, { tparams = {}, supers = {}, fields = {}, methods = {}, values = {},
    alias = w.store:union({ use_b, w.store.integer }) })
  w.store:define(b, { tparams = {}, supers = {}, fields = {}, methods = {}, values = {},
    alias = w.store:union({ use_a, w.store.string }) })
  same(spec(use_a), "integer|string")
end

local function test_an_integer_enum_is_an_integer_and_its_table_a_table()
  local w = world()
  local s = w.store
  local decl = s:declare("integer_enum", "m", { "Code" }, 0)
  s:define(decl, { tparams = {}, supers = {}, fields = {}, methods = {}, values = { "OK" } })
  same(spec(s:named(decl)), "integer")
  same(spec(s:optional(s:named(decl))), "integer|nil")
  same(spec(s:named(decl, {}, true)), "table")
end
