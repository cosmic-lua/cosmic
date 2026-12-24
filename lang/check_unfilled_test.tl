--- An empty table with no declared type takes its type from the first thing stored in it: `rows[#rows + 1] = row`,
--- `seen[name] = true`, `c.x = 1` or `table.insert(rows, row)`. A table read before any store has no type, and is refused as before.
local Programs = require("lang.check_programs")
local Test = require("cosmic.test")

Test.policy{ grants = { { path = "lang/stdlib.d.tl", letters = "r" }, { path = "lang/prelude.d.tl", letters = "r" } } }

local refused = Programs.says

local accepted = Programs.accepted

local typed = Programs.typed

local function test_an_append_gives_the_array_of_the_value()
  typed("local out = {}\nout[#out + 1] = \"a\"\n", "out", "mut {string}")
  typed("local out = {}\nfor i = 1, 3 do\n  out[#out + 1] = i\nend\n", "out", "mut {integer}")
end

local function test_a_keyed_store_gives_the_map_of_the_key_and_value()
  typed("local seen = {}\nseen[\"k\"] = true\n", "seen", "mut {string: boolean}")
end

local function test_the_first_store_may_read_the_table_it_fills()
  typed("local counts = {}\nfor _, w in ipairs({\"a\"}) do\n  counts[w] = (counts[w] or 0) + 1\nend\n", "counts",
    "mut {string: integer}")
end

local function test_a_key_may_be_asked_before_the_first_store()
  typed("local seen = {}\nlocal w = \"a\"\nif not seen[w] then\n  seen[w] = true\nend\n", "seen", "mut {string: boolean}")
  refused("local seen = {}\nlocal w = \"a\"\nprint(seen[w])\n", "literal_needs_type")
end

local function test_a_held_read_is_only_a_test()
  refused("local seen = {}\nlocal function get(k: string): integer\n  return seen[k] or 0\nend\nseen[\"a\"] = \"s\"\nprint(get)\n",
    "literal_needs_type")
  accepted("local seen = {}\nlocal w = \"a\"\nif seen[w] == nil then\n  seen[w] = 1\nend\n")
end

local function test_a_store_that_cannot_be_typed_is_refused()
  refused("local t = {}\nlocal k: string? = nil\nt[k] = 1\n", "literal_needs_type")
  refused("local m = {}\nm[#m + 1] = m\n", "literal_needs_type", "holds the table itself")
  refused("local t = {}\nt[#t + 2] = 1\nt[1] = \"s\"\n", "literal_needs_type")
end

--- A first store by field name makes a map of string, whose fields that local writes and reads as keys: a read may be nil.
local function test_a_field_store_gives_the_map_of_string()
  typed("local c = {}\nc.x = 1\n", "c", "mut {string: integer}")
  accepted("local c = {}\nc.x = 1\nc.y = 2\nc.x = nil\nlocal n: integer? = c.y\nprint(n)\n")
  accepted("local c = {}\nc.n = 1\nc.n = (c.n or 0) + 1\nfor k, v in pairs(c) do\n  print(k, v)\nend\n")
  refused("local c = {}\nc.x = 1\nc.y = \"s\"\n", "not_assignable")
  refused("local c = {}\nc.x = 1\nlocal n: integer = c.x\nprint(n)\n", "nil_not_allowed")
  refused("local c = {}\nc.x = nil\n", "literal_needs_type")
  -- A field asked of it before the first store, as a key is.
  typed("local c = {}\nif c.x == nil then\n  c.x = 1\nend\n", "c", "mut {string: integer}")
  typed("local c = {}\nif not c.x then\n  c.x = true\nend\n", "c", "mut {string: boolean}")
  -- Another name for the map reads it by key, as any map is read.
  refused("local c = {}\nc.x = 1\nlocal d = c\nprint(d.x)\n", "map_field")
  -- A map declared so keeps the rule.
  refused("local m: mut {string: integer} = {}\nm.x = 1\n", "map_field")
end

local function test_table_insert_gives_the_array_of_the_value()
  typed("local out = {}\ntable.insert(out, 1)\n", "out", "mut {integer}")
end

local function test_a_comparator_takes_the_element_type()
  accepted("local rows = {}\nfor i = 1, 3 do\n  rows[#rows + 1] = { n = i, name = \"a\" }\nend\n" ..
      "table.sort(rows, function(a, b) return a.n > b.n end)\nprint(#rows)\n")
  accepted("local rows = {}\ntable.insert(rows, { n = 1 })\ntable.sort(rows, function(a, b) return a.n > b.n end)\n")
end

local function test_a_later_store_is_checked_against_the_first()
  refused("local m = {}\nm[\"a\"] = 1\nm[\"b\"] = \"s\"\n", "not_assignable", "`\"s\"` is `string`, where `integer` is wanted")
end

local function test_a_table_read_before_a_store_has_no_type()
  refused("local a = {}\nprint(#a)\n", "literal_needs_type", "`a` is read before anything is stored in it")
  refused("local b = {}\nb[1] = nil\n", "literal_needs_type", "the first value stored in this table is `nil`")
end

local function test_a_table_never_used_is_left_as_it_is()
  accepted("local seen = {}\nprint(1)\n")
  accepted("local function f()\n  local unused = {}\nend\nf()\n")
end

local function test_one_of_several_locals_may_be_unfilled()
  typed("local total, out = 0, {}\nout[#out + 1] = \"a\"\nprint(total)\n", "out", "mut {string}")
  typed("local total, out = 0, {}\nout[#out + 1] = \"a\"\nprint(total)\n", "total", "integer")
  typed("local a, b = {}, {}\na[1] = 1\nb[\"x\"] = true\n", "b", "mut {string: boolean}")
  refused("local a, b = {}, 2\nprint(#a, b)\n", "literal_needs_type", "`a` is read before anything is stored in it")
end

local function test_a_store_of_several_targets_gives_each_table_its_type()
  typed("local c = {}\nc.x, c.y = 1, 2\n", "c", "mut {string: integer}")
  typed("local a, b = {}, {}\na.x, b.y = 1, \"s\"\n", "b", "mut {string: string}")
  typed("local t = {}\nlocal n = 0\nn, t[\"a\"] = 3, true\nprint(n)\n", "t", "mut {string: boolean}")
  refused("local c = {}\nc.x, c.y = 1, \"s\"\n", "not_assignable")
  -- A table that is a target itself is another value after the statement.
  refused("local a = {}\na.x, a = 1, 5\n", "literal_needs_type")
  refused("local a = {}\na, a.x = \"s\", 1\n", "literal_needs_type")
  refused("local a = {}\nlocal b: mut {string} = {}\na[1], a = 1, b\n", "literal_needs_type")
end

--- What another target keeps of the table, itself or a function that reads it, is not typed by what the table holds before
--- its first value is stored.
local function test_a_table_let_out_by_the_statement_that_first_stores_in_it_is_refused()
  refused("local a = {}\nlocal f: function(): string? = function(): string? return nil end\n" ..
      "a.x, f = 1, function(): string? return a[\"x\"] end\n", "literal_needs_type")
  refused("local a = {}\nlocal b: {string: string} = {}\na.x, b = 1, a\n", "literal_needs_type")
  refused("local a = {}\nlocal b: {{string: string}} = {}\na.x, b = 1, { a }\n", "literal_needs_type")
  -- In a loop the table holds a value from the second pass on.
  refused("local a = {}\nlocal s = \"\"\nfor _ = 1, 2 do\n  a.x, s = 1, a.x or \"none\"\nend\nprint(s)\n", "literal_needs_type")
  refused("local a = {}\nlocal n = 0\nlocal function two(m: {string: integer}): (integer, integer)\n  return 1, #\"x\"\nend\n" ..
      "a.x, n = two(a)\nprint(n)\n", "literal_needs_type")
  -- The value that is stored may read it, as in a statement of one target.
  typed("local a = {}\nlocal n = 0\na.x, n = (a.x or 0) + 1, 2\nprint(n)\n", "a", "mut {string: integer}")
  typed("local a = {}\nlocal n = 0\na[#a + 1], n = \"s\", 1\nprint(n)\n", "a", "mut {string}")
  -- A function stored alone may remove itself.
  accepted("local timers = {}\ntimers[\"a\"] = function(): integer\n  timers[\"a\"] = nil\n  return 1\nend\n")
end

--- The value of a first store is checked against the type it gives the table, for the code of it that runs once the value
--- is stored.
local function test_the_value_of_a_first_store_reads_the_table_as_the_store_leaves_it()
  refused("local a = {}\na.x = function(): string? return a[\"x\"] end\n", "not_assignable")
  refused("local a = {}\nfor _ = 1, 2 do\n  a.x = #(a.x or \"s\")\nend\n", "or_mix")
  refused("local kept: mut {{string: string}} = {}\nlocal function keep(t: {string: string}): integer\n" ..
      "  kept[#kept + 1] = t\n  return 1\nend\nlocal a = {}\na.x = keep(a)\n", "not_assignable")
  accepted("local a = {}\na.x = function(): integer return if a.x ~= nil then 1 else 2 end end\n")
  accepted("local groups = {}\nfor _, k in ipairs({ \"a\" }) do\n  groups[k] = groups[k] or { n = 1 }\nend\n")
  -- What its value gets wrong is said once.
  refused("local a = {}\na.n = (a.n or 0) + \"s\"\n", "operand_type")
  refused("local a = {}\na.n = a.n + 1\n", "nil_not_allowed")
end

--- A value that reads its table and has a part with no type is refused for that part.
local function test_a_value_that_reads_its_table_is_refused_for_what_has_no_type()
  refused("local a = {}\na.x = function(v): integer\n  return if a.x ~= nil then 1 else 2 end\nend\n", "param_untyped")
  refused("local a = {}\na.x = { f = a.x ~= nil, g = function(v) end }\n", "param_untyped")
  refused("local a = {}\na[1] = { { l = {}, n = #a } }\n", "literal_needs_type")
  refused("local function mk<T>(): {T}\n  return {}\nend\nlocal a = {}\na.x = { l = mk(), n = a.x == nil }\n", "cannot_infer")
end

--- A loop that starts from a fact is walked quietly until its head settles, and one that starts from none is not. Both are
--- refused alike.
local function test_a_loop_is_refused_alike_with_and_without_a_fact_before_it()
  for _, head in ipairs({ "", "local n = tonumber(\"1\")\nif n == nil then return end\nprint(n)\n" }) do
    local function loop(body: string, codes: string)
      refused(head .. "local a = {}\nfor _ = 1, 2 do\n  " .. body .. "\nend\n", codes)
    end
    loop("print(#a)", "literal_needs_type")
    loop("print(#a)\n  a[#a + 1] = 1", "literal_needs_type")
    loop("a[1] = nil", "literal_needs_type")
    loop("a[#a + 1] = a", "literal_needs_type")
    loop("a.x = function(v): integer return 1 end", "param_untyped")
    loop("a.x = { { l = {} } }", "literal_needs_type")
    accepted(head .. "local a = {}\nfor i = 1, 2 do\n  a[#a + 1] = { n = i, l = { i } }\nend\nprint(#a)\n")
    accepted(head .. "local a = {}\nfor i = 1, 2 do\n  a[#a + 1] = i\n  print(#a)\nend\nprint(#a)\n")
  end
end

--- A test of a field that may be `false` is refused in a loop as it is outside one: the first pass finds the table as the code
--- outside a loop does, and the passes after it find a `false` stored.
local function test_a_condition_on_a_stored_false_is_refused_alike_in_a_loop()
  local bodies = {
    { "if not a.x then a.x = false end", "" },
    { "if not a.x then a.x = false end if a.x then print(1) end", "condition_type" },
    { "a.y = true if not a.x then a.x = false end", "condition_type" },
    { "a.x = false if not a.x then a.x = false end", "condition_type" },
  }
  for _, case in ipairs(bodies) do
    local body, codes = case[1]!, case[2]!
    for _, fact in ipairs({ "", "local n = tonumber(\"1\")\nif n == nil then return end\nprint(n)\n" }) do
      refused(fact .. "local a = {}\n" .. body .. "\n", codes)
      refused(fact .. "local a = {}\nfor _ = 1, 2 do\n" .. body .. "\nend\n", codes)
      refused(fact .. "for _ = 1, 2 do\nlocal a = {}\n" .. body .. "\nend\n", codes)
    end
  end
end

--- A function made in a loop may make the first store, before one in the loop itself: the facts the loop settles on and the
--- type the table gets go by the same store.
local function test_a_first_store_by_a_function_in_a_loop_gives_the_type()
  local head = "local function mk(): integer | string return \"s\" end\nlocal z: integer | string = 1\nlocal c = 0\n"
  local body = "  local f = function() a.x = mk() end\n  f()\n  a.y = 1\n  z = a.x or 0\nend\n"
  local read = "  c = c + 1\n  local i: integer = z\n  print(i + 1)\n"
  refused(head .. "local a = {}\nwhile c < 3 do\n" .. read .. body, "not_assignable", "`z` is `integer | string`")
  refused(head .. "while c < 3 do\n" .. read .. "  local a = {}\n" .. body, "not_assignable", "`z` is `integer | string`")
  refused(head .. "local a = {}\nfor _ = 1, 3 do\n" .. read .. body, "not_assignable", "`z` is `integer | string`")
  -- A function in the function, and a loop in a function that the table is outside of.
  local within = "  local f = function()\n    local g = function() a.x = mk() end\n    g()\n  end\n  f()\n  a.y = 1\n  z = a.x or 0\nend\n"
  refused(head .. "local a = {}\nwhile c < 3 do\n" .. read .. within, "not_assignable", "`z` is `integer | string`")
  refused("local function mk(): integer | string return \"s\" end\nlocal a = {}\nlocal function outer()\n" ..
      "local z: integer | string = 1\nlocal c = 0\nwhile c < 3 do\n" .. read .. body .. "end\nouter()\n", "not_assignable",
    "`z` is `integer | string`")
end

--- A function that collects into a table the loop then reads is taken with and without a fact before the loop.
local function test_a_function_in_a_loop_collects_into_a_table()
  for _, head in ipairs({ "", "local n = tonumber(\"1\")\nif n == nil then return end\nprint(n)\n" }) do
    accepted(head .. "local function visit(k: integer, f: function(integer)) f(k) end\nfor i = 1, 3 do\n  local out = {}\n" ..
        "  visit(i, function(x: integer) out[#out + 1] = x end)\n  for _, v in ipairs(out) do print(v + 1) end\n  print(#out)\nend\n")
    accepted(head .. "local a = {}\nfor _ = 1, 2 do\n  local f = function() a.x = 1 end\n  f()\n  print(a.x)\nend\n")
  end
end

--- A parameter with no type written takes it from the call, which the passes of a loop may give another.
local function test_a_function_in_a_loop_stores_a_parameter_the_call_types()
  refused("local function visit<T>(v: T, f: function(T)) f(v) end\nlocal function mk(): integer | string return \"s\" end\n" ..
      "local z: integer | string = 1\nlocal w: integer | string = 1\nfor _ = 1, 4 do\n  local i: integer = w\n  print(i + 1)\n" ..
      "  local y = z\n  z = mk()\n  local a = {}\n  visit(y, function(v) a.x = v end)\n  w = a.x or 0\nend\n", "not_assignable",
    "`w` is `integer | string`")
end

--- The passes of a loop may give a local the same type and tie it to other types of the lists of its call.
local function test_a_function_in_a_loop_stores_a_local_tied_to_another()
  refused("local function visit(f: function()) f() end\nlocal function mk(): integer | string return \"s\" end\n" ..
      "local function pick<T>(v: T): (true, T) | (false, string) return true, v end\n" ..
      "local z: integer | string = 1\nlocal w: integer | string = 1\nfor _ = 1, 4 do\n  local i: integer = w\n  print(i + 1)\n" ..
      "  local y = z\n  z = mk()\n  local ok, r = pick(y)\n  local a = {}\n  visit(function() if ok then a.x = r end end)\n" ..
      "  w = a.x or 0\nend\n", "not_assignable", "`w` is `integer | string`")
end

--- What a function in a loop stores may have its type only once the loop has settled.
local function test_a_function_in_a_loop_stores_what_the_passes_settle_on()
  local visit = "local function visit(f: function()) f() end\n"
  accepted(visit .. "local prev: string? = nil\nfor _ = 1, 3 do\n  local p = prev\n  if p ~= nil then\n    local out = {}\n" ..
      "    visit(function() out[#out + 1] = p end)\n    print(#out)\n  end\n  prev = \"s\"\nend\n")
  accepted(visit .. "local prev: string? = nil\nfor _ = 1, 3 do\n  local p = prev\n  local out = {}\n" ..
      "  visit(function() if p ~= nil then out[#out + 1] = p end end)\n  print(#out)\n  prev = \"s\"\nend\n")
  accepted(visit .. "local n: integer | string = 1\nfor i = 1, 3 do\n  local cur = n\n  local log = {}\n" ..
      "  visit(function() log[#log + 1] = cur end)\n  print(#log)\n  n = if i == 2 then \"two\" else i end\nend\n")
end

--- A function in a loop is not walked again while what it is asked with stays, so loops and functions may nest.
local function test_functions_nested_in_loops_are_checked_in_time_that_does_not_double()
  local source = "local n = tonumber(\"1\")\nif n == nil then return end\nprint(n)\n"
  local inner, close = "", ""
  for i = 1, 12 do
    source = source .. "local t" .. tostring(i) .. " = {}\n"
    inner = inner .. "for i" .. tostring(i) .. " = 1, 2 do t" .. tostring(i) .. ".x = function() print(t" .. tostring(i) .. ".x ~= nil, i" ..
      tostring(i) .. ")\n"
    close = "end end\n" .. close
  end
  accepted(source .. inner .. close)
end

local function test_an_inserted_call_whose_type_nothing_fixes_is_told_once()
  local r = Programs.run("local function mk<T>(): {T}\n  return {}\nend\nlocal b = {}\ntable.insert(b, mk())\n")
  assert(Programs.codes(r) == "cannot_infer", Programs.codes(r))
end

local function test_a_passed_table_takes_the_type_the_parameter_wants()
  accepted("local function fill(t: mut {string})\n  t[#t + 1] = \"a\"\nend\nlocal out = {}\nfill(out)\n")
end

-- a local that starts nil ---------------------------------------------------------------------------------------------

local NEXT_ONE <const> = "local function next_one(n: integer): string? return if n > 1 then \"a\" else nil end end\n"

local function test_a_local_given_nil_takes_its_type_from_the_first_store()
  typed("local best = nil\nbest = 1\n", "best", "integer?")
  typed("local best = nil\nfor _, x in ipairs({ 3, 1 }) do\n  if best == nil or x > best then best = x end\nend\nprint(best)\n", "best", "integer?")
  typed(NEXT_ONE .. "local s = nil\nfor i = 1, 3 do\n  s = next_one(i)\n  if s ~= nil then break end\nend\nprint(s)\n", "s", "string?")
  typed("local a, b = nil, 0\na, b = \"x\", 1\nprint(a, b)\n", "a", "string?")
  typed("local xs = nil\nxs = { 1, 2 }\nprint(xs)\n", "xs", "mut {integer}?")
  typed("local s = nil\nif #\"a\" > 1 then s = 1 elseif #\"b\" > 1 then s = nil else s = 2 end\nprint(s)\n", "s", "integer?")
  -- Another nil says nothing.
  typed("local s = nil\ns = nil\ns = \"a\"\nprint(s)\n", "s", "string?")
  -- What is stored later is held to it, and so is a read.
  refused("local s = nil\ns = 1\ns = \"a\"\nprint(s)\n", "not_assignable")
  refused("local s = nil\nfor i = 1, 3 do\n  s = i\nend\nprint(s + 1)\n", "nil_not_allowed")
  accepted("local s = nil\ns = 1\nprint(s + 1)\n")
end

local function test_the_code_of_a_loop_before_the_first_store_is_checked_with_the_type()
  -- The second pass compares an integer with a string: the first alone would find a nil that is never compared.
  refused("local best = nil\nfor i = 1, 3 do\n  if best ~= nil and best > \"a\" then print(i) end\n  best = i\nend\n", "operand_type")
  refused("local best = nil\nlocal n = 0\nwhile n < 3 do\n  if best ~= nil then print(best:upper()) end\n  n = n + 1\n  best = n\nend\n", "not_indexable")
  refused("local best = nil\nlocal n = 0\nrepeat\n  for _ = 1, 2 do\n    if best ~= nil then print(#best) end\n  end\n  n = n + 1\n  best = n\nuntil n > 3\n",
    "operand_type")
  -- What the code before the store does where the local is no longer nil reaches the head of the loop.
  refused("local best = nil\nlocal held: string? = \"a\"\nfor i = 1, 3 do\n  if best ~= nil then held = nil end\n  if held ~= nil then print(i) end\n" ..
      "  best = i\nend\nprint(#held)\n", "nil_not_allowed")
end

local function test_a_local_given_nil_that_a_function_may_read_or_write_first_is_declared()
  local fix = "declare `best` optional where it is made: `local best: integer? = nil`"
  refused("local best = nil\nlocal function get(): integer? return best end\nbest = 1\nprint(get())\n", "not_assignable", nil, fix)
  refused("local best = nil\nlocal function set() best = 1 end\nset()\nprint(best)\n", "not_assignable", nil, fix)
  -- One made after the last store reads what is stored.
  accepted("local best = nil\nfor i = 1, 3 do best = i end\nlocal function get(): integer? return best end\nprint(get())\n")
  -- Nothing says a type.
  refused("local v = nil\nlocal function f(x: any) v = x print(v) end\nf(1)\n", "any_use")
  accepted("local v = nil\nprint(v)\n")
end

--- A local that the body of a loop declares starts again in each pass over it, which is no news to the loop.
local function test_a_local_given_nil_in_a_loop_ends_the_passes_over_it()
  accepted("local n = 1\nlocal s: string? = nil\nwhile n < 3 do\n  local x = nil\n  x = n\n  n = n + 1\n  print(x, s)\nend\n")
  accepted("local function f(xs: {integer}?): integer\n  if xs == nil then return 0 end\n  local sum = 0\n  for _, x in ipairs(xs) do\n" ..
      "    local hit = nil\n    if x > 1 then hit = x end\n    if hit ~= nil then sum = sum + hit end\n  end\n  return sum\nend\nprint(f({ 2 }))\n")
  accepted("local last = nil\nfor i = 1, 3 do\n  local best = nil\n  for j = 1, 3 do\n    local near = nil\n    if best == nil or j > best then best = j end\n" ..
      "    near = best\n    print(near)\n  end\n  last = best\n  print(i)\nend\nprint(last)\n")
end
