--- Tests of [`lang.boundary_checks`] and of the list of typed parameters the checker keeps ([`Check.Checked.boundaries`]):
--- which parameters are listed, what each is named for, and the statement written for a function. What the code generator
--- does with the statements is in [`lang.codegen_test`]; the run end to end in [`internal.build.boundary_hook_tool_test`].
local BoundaryChecks = require("lang.boundary_checks")
local Boundaries = require("lang.boundaries")
local Codegen = require("lang.codegen")
local Hash = require("cosmic.hash")
local Programs = require("lang.check_programs")
local Test = require("cosmic.test")

Test.policy{}

--- The rows of `source` as `<owner>.<parameter>=<kinds>`, in order.
local function listed(source: string): string
  local run = Programs.run(source)
  assert(Programs.codes(run) == "", Programs.codes(run))
  local out: mut {string} = {}
  for _, row in ipairs(run.result.boundaries) do
    if row.role == "parameter" then
      out[#out + 1] = row.owner .. "." .. row.name .. "=" .. Boundaries.spec(Boundaries.kinds(row.type))
    end
  end
  return table.concat(out, " ")
end

local function test_each_typed_parameter_of_a_function_is_listed_with_the_kinds_its_type_admits()
  assert(listed(table.concat({
    "local function f(a: integer, b: string?, c?: boolean, d: {string}): integer",
    "  return a",
    "end",
    "",
  }, "\n")) == "f.a=integer f.b=string|nil f.c=boolean|nil f.d=table")
end

local function test_a_variadic_parameter_self_and_an_any_parameter_are_not_listed()
  assert(listed(table.concat({
    "local record R",
    "  n: integer",
    "end",
    "local function g(a: any, ...: integer) end",
    "function R.m(self: R, by: integer) end",
    "",
  }, "\n")) == "R.m.by=integer")
end

local function test_the_owner_is_the_name_the_program_calls_the_function_by()
  assert(listed(table.concat({
    "local record R",
    "end",
    "local class C",
    "  function add(self: C, by: integer) end",
    "end",
    "function R.make(n: integer) end",
    "local run = function(s: string) end",
    "",
  }, "\n")) == "C.add.by=integer R.make.n=integer function.s=string")
end

local function test_a_function_with_no_checked_parameter_has_no_statement()
  local source = "local function g(a: any, ...: integer) end\nlocal function h(x: integer) end\n"
  local run = Programs.run(source)
  local checks = BoundaryChecks.of(run.result.boundaries, "t.tl", run.scoped).functions
  local rows = run.result.boundaries
  assert(#rows == 1)
  local row = assert(rows[1])
  assert(checks[row.id] == 'if _ENV.__cosmic_tc and _ENV.__cosmic_mt(x) ~= "integer" then _ENV.__cosmic_tc(2, "p;t.tl:2;h;x=integer", x) end', tostring(checks[row.id]))
  local count = 0
  for _ in pairs(checks) do
    count = count + 1
  end
  assert(count == 1)
end

local function test_a_semicolon_in_a_file_name_does_not_split_the_spec()
  local source = "local function h(x: integer) end\n"
  local run = Programs.run(source)
  local checks = BoundaryChecks.of(run.result.boundaries, "a;b.tl", run.scoped).functions
  local row = assert(run.result.boundaries[1])
  assert(checks[row.id] == 'if _ENV.__cosmic_tc and _ENV.__cosmic_mt(x) ~= "integer" then _ENV.__cosmic_tc(2, "p;a,b.tl:1;h;x=integer", x) end', tostring(checks[row.id]))
end

--- A function literal's parameter takes its type from where the literal is passed, and is held to it: the caller was
--- promised that type.
local function test_a_parameter_typed_by_where_its_literal_is_passed_is_checked()
  local source = table.concat({
    "local function each(items: {string}, visit: function(string, integer))",
    "end",
    "each({ \"a\" }, function(s, i) end)",
    "each({ \"b\" }, function(_, j) end)",
    "",
  }, "\n")
  local got = listed(source)
  assert(got == "each.items=table each.visit=function function.s=string function.i=integer function.j=integer", got)
end

local function test_two_parameters_of_one_name_are_not_passed_on()
  local source = "local function h(_: string, _: integer, x: integer) end\n"
  local run = Programs.run(source)
  local checks = BoundaryChecks.of(run.result.boundaries, "t.tl", run.scoped).functions
  local row = assert(run.result.boundaries[1])
  assert(checks[row.id] == 'if _ENV.__cosmic_tc and _ENV.__cosmic_mt(x) ~= "integer" then _ENV.__cosmic_tc(2, "p;t.tl:1;h;x=integer", x) end', tostring(checks[row.id]))
end

--- The checks of `source`, the module `t`, of `modules` it may require.
local function checks_of(source: string, modules?: {string: string}): BoundaryChecks.Checks, Programs.Run
  local run = Programs.run(source, modules)
  assert(Programs.codes(run) == "", Programs.codes(run))
  return BoundaryChecks.of(run.result.boundaries, "t.tl", run.scoped, run.lowered.decls), run
end

--- The statement that checks the parameters of the function `owner` of `source`, the module `t`, or "" where it has none.
local function statement_of(source: string, owner: string, modules?: {string: string}): string
  local checks, run = checks_of(source, modules)
  for _, row in ipairs(run.result.boundaries) do
    if row.role == "parameter" and row.owner == owner then
      return checks.functions[row.id] or ""
    end
  end
  return ""
end

--- The one statement of `kept` but for that of the module `M`, a local that `require` gives.
local function sole(kept: {integer: string}): string
  local out: mut {string} = {}
  for _, each in pairs(kept) do
    if each:find(";;M=", 1, true) == nil then
      out[#out + 1] = each
    end
  end
  assert(#out == 1, table.concat(out, "\n"))
  return out[1]!
end

local function test_a_parameter_of_a_class_is_held_to_the_name_of_its_metatable()
  local source = table.concat({
    "local class A",
    "  n: integer",
    "end",
    "local class B",
    "  s: string",
    "end",
    "local type Either = A | B",
    "local function one(a: A, n: integer) end",
    "local function some(e?: Either) end",
    "local function mixed(a: A | string) end",
    "",
  }, "\n")
  local one = statement_of(source, "one")
  assert(one == 'if _ENV.__cosmic_tc and (_ENV.__cosmic_cl[@a] ~= "t.A" or _ENV.__cosmic_mt(n) ~= "integer") then ' ..
      '_ENV.__cosmic_tc(2, "p;t.tl:8;one;a=class t.A;n=integer", a, n) end', one)
  local some = statement_of(source, "some")
  assert(some == 'if _ENV.__cosmic_tc and (e ~= nil and _ENV.__cosmic_cl[@e] ~= "t.A" and _ENV.__cosmic_cl[@e] ~= "t.B") then ' ..
      '_ENV.__cosmic_tc(2, "p;t.tl:9;some;e=class t.A|class t.B|nil", e) end', some)
  local mixed = statement_of(source, "mixed")
  assert(mixed:find('(_ENV.__cosmic_ty(a) ~= "string" and _ENV.__cosmic_cl[@a] ~= "t.A")', 1, true) ~= nil and
      mixed:find("a=string|class t.A", 1, true) ~= nil, mixed)
  local names = checks_of(source).fields
  local named: mut {string} = {}
  for _, each in pairs(names) do
    named[#named + 1] = each
  end
  table.sort(named)
  assert(table.concat(named, "\n") == 'if _ENV.__cosmic_tc then _ENV.__cosmic_cl[A] = "t.A" end\n' ..
      'if _ENV.__cosmic_tc then _ENV.__cosmic_cl[B] = "t.B" end', table.concat(named, "\n"))
end

--- A class of another module, one declared below and one a local hides are each known by name, and a `schema` by none.
local function test_a_class_the_code_cannot_name_is_checked_too()
  local m = { m = "local class C\n  n: integer\nend\nlocal record M\n  type C = C\nend\nreturn M\n" }
  local other = statement_of("local M = require(\"m\")\nlocal function f(c: M.C) end\n", "f", m)
  assert(other:find('_ENV.__cosmic_cl[@c] ~= "m.C"', 1, true) ~= nil, other)
  local above = statement_of("local function f(c: C) end\nlocal class C\n  n: integer\nend\n", "f")
  assert(above:find('_ENV.__cosmic_cl[@c] ~= "t.C"', 1, true) ~= nil, above)
  local hidden = statement_of("local class _C\n  n: integer\nend\nlocal function f(_C: _C) end\n", "f")
  assert(hidden:find('_ENV.__cosmic_cl[@_C] ~= "t._C"', 1, true) ~= nil, hidden)
  local stored = "local schema S [[CREATE TABLE t (id INTEGER PRIMARY KEY)]]\nlocal function f(c: S) end\n"
  local schema = statement_of(stored, "f")
  assert(schema:find('_ENV.__cosmic_ty(c) ~= "table"', 1, true) ~= nil and schema:find("@", 1, true) == nil, schema)
  assert(next(checks_of(stored).fields) == nil)
end

--- A run that named a class declared in a block would keep the table of each time the block ran, and what its methods hold.
local function test_a_class_of_a_block_is_not_named_to_the_run()
  local source = "do\n  local class C\n    s: string\n  end\n  local function f(c: C) end\nend\n"
  assert(next(checks_of(source).fields) == nil)
  assert(statement_of(source, "f"):find('_ENV.__cosmic_cl[@c] ~= "t@', 1, true) ~= nil)
end

--- What names a class follows its last method, on the line of its `end`, and no line moves.
local function test_a_class_is_named_after_its_methods_and_no_line_moves()
  local source = "local class Box<T>\n  v: T\n  function get(self): T\n    return self.v\n  end\nend\nlocal after = 1\n"
  local checks, run = checks_of(source)
  local with = Codegen.generate(run.chunk, run.scoped, { fields = checks.fields }).text
  local without = Codegen.generate(run.chunk, run.scoped).text
  local named = ' if _ENV.__cosmic_tc then _ENV.__cosmic_cl[Box] = "t.Box" end'
  local at, last = with:find(named, 1, true)
  assert(at ~= nil and last ~= nil, with)
  assert(with:sub(1, at - 1) .. with:sub(last + 1) == without, with)
  assert(with:sub(last + 1):find("^\n+local after") ~= nil, with)
end

local function test_a_return_a_field_and_a_local_are_held_to_a_class()
  local m = { m = "local class C\n  n: integer\nend\nlocal record M\n  type C = C\nend\nreturn M\n" }
  local head = "local M = require(\"m\")\nlocal record R\n  mut c: M.C\nend\n"
  local returned: mut {integer: string} = {}
  for id, bound in pairs(checks_of(head .. "local function f(r: R): M.C return r.c end\n", m).returns) do
    returned[id] = bound.statement
  end
  local want = '_ENV.__cosmic_cl[@%s] ~= "m.C" then _ENV.__cosmic_tc(2, "%s", %s) end'
  local gave = sole(returned)
  assert(gave:find(want:format("__cosmic_r1", "r;t.tl:5;f;class m.C", "__cosmic_r1"), 1, true) ~= nil, gave)
  local wrote = sole(checks_of(head .. "local function f(r: R, c: M.C) r.c = c end\n", m).fields)
  assert(wrote:find(want:format("__cosmic_f1", "f;t.tl:5;R.c;class m.C", "__cosmic_f1"), 1, true) ~= nil, wrote)
  local kept = sole(checks_of(head .. "local function f(r: R) local c: M.C = r.c end\n", m).fields)
  assert(kept:find(want:format("c", "l;t.tl:5;;c=class m.C", "c"), 1, true) ~= nil, kept)
end

local function test_a_boundary_row_is_kept_once_whatever_the_number_of_passes()
  local source = table.concat({
    "local function outer(a: integer)",
    "  for _ = 1, 2 do",
    "    local inner = function(b: string) end",
    "    inner(\"s\")",
    "  end",
    "end",
    "",
  }, "\n")
  assert(listed(source) == "outer.a=integer function.b=string")
end

--- The return values of `source` as `<owner>:<position>=<kinds>`, in order.
local function returned(source: string): string
  local run = Programs.run(source)
  assert(Programs.codes(run) == "", Programs.codes(run))
  local out: mut {string} = {}
  for _, row in ipairs(run.result.boundaries) do
    if row.role == "return" then
      out[#out + 1] = row.owner .. ":" .. tostring(row.param) .. "=" .. Boundaries.spec(Boundaries.kinds(row.type))
    end
  end
  return table.concat(out, " ")
end

local function test_each_value_a_return_gives_of_a_declared_list_is_listed()
  assert(returned(table.concat({
    "local function f(a: integer, s: string): integer, string",
    "  return a, s",
    "end",
    "",
  }, "\n")) == "f:1=integer f:2=string")
end

--- A program's integer enum is held to its members' integers, which the declaration keeps in the store.
local function test_an_integer_enum_of_a_program_is_held_to_its_members()
  local source = table.concat({
    "local enum State: integer",
    "  Idle = 0",
    "  Busy = 1",
    "  Gone = 5",
    "end",
    "local function f(s: State): State",
    "  return s",
    "end",
    "return f",
    "",
  }, "\n")
  assert(listed(source) == "f.s=integer:0,1,5", listed(source))
  assert(returned(source) == "f:1=integer:0,1,5", returned(source))
end

--- A literal's kind is seen by the checker, and a last call or `...` may give several values, so none is listed; nor is a
--- `return` of a function whose return list is not written, or of a module.
local function test_a_literal_a_last_call_and_an_undeclared_list_are_not_listed()
  assert(returned(table.concat({
    "local function g(): string",
    "  return \"x\"",
    "end",
    "local function f(a: integer?): integer?, string",
    "  if a == nil then",
    "    return nil, g()",
    "  end",
    "  return a, g()",
    "end",
    "local h: function(integer): integer = function(n) return n end",
    "local _ = h",
    "return f",
    "",
  }, "\n")) == "f:1=integer|nil")
end

--- A position wants what every list of its length, or longer, declares there (a last call may give the rest): a `return`
--- of one value of a function that answers `(integer) | (nil, string)` holds it to `integer | nil`, and one of two to the
--- second list alone.
--- A position wants what the lists of the return's length declare there; a return of names only (`return a, why`),
--- which passes values on, wants what every list allows, since a run sees a shorter list as one with nils after its
--- values.
local function test_a_position_wants_what_the_lists_of_the_return_s_length_declare()
  local got = returned(table.concat({
    "local function f(a: integer, why: string): integer | nil, string",
    "  if a > 0 then",
    "    return a, why",
    "  end",
    "  return a, why",
    "end",
    "local function g(a: integer, why: string): (integer) | (nil, string)",
    "  if a > 0 then",
    "    return a",
    "  end",
    "  local none: nil = nil",
    "  return none, why",
    "end",
    "local function h(a: integer?, why: string): (integer) | (nil, string)",
    "  if a == nil then",
    "    return nil, why",
    "  end",
    "  return a",
    "end",
    "",
  }, "\n"))
  assert(got == "f:1=integer|nil f:2=string f:1=integer|nil f:2=string g:1=integer|nil g:1=integer|nil g:2=string|nil " ..
      "h:2=string h:1=integer|nil", got)
end

local function test_a_return_binds_the_values_up_to_the_last_checked_and_checks_them()
  local source = table.concat({
    "local function g(): string return \"x\" end",
    "local function f(t: {string}, a: integer): {string}, boolean, integer, string",
    "  return t, true, a, g()",
    "end",
    "",
  }, "\n")
  local run = Programs.run(source)
  local returns = BoundaryChecks.of(run.result.boundaries, "t.tl", run.scoped).returns
  local found: mut {BoundaryChecks.Bound} = {}
  for _, check in pairs(returns) do
    found[#found + 1] = check
  end
  assert(#found == 1, tostring(#found))
  local check = assert(found[1])
  assert(check.count == 3, tostring(check.count))
  assert(check.statement == 'if _ENV.__cosmic_tc and (_ENV.__cosmic_ty(__cosmic_r1) ~= "table" or _ENV.__cosmic_mt(__cosmic_r3) ~= "integer") ' ..
      'then _ENV.__cosmic_tc(2, "r;t.tl:3;f;table;-;integer", __cosmic_r1, __cosmic_r2, __cosmic_r3) end', check.statement)
end

--- The fields of `source` written, as `<field>:<position>=<kinds>`, in order.
local function written(source: string): string
  local run = Programs.run(source)
  assert(Programs.codes(run) == "", Programs.codes(run))
  local out: mut {string} = {}
  for _, row in ipairs(run.result.boundaries) do
    if row.role == "field" then
      out[#out + 1] = row.name .. ":" .. tostring(row.param) .. "=" .. Boundaries.spec(Boundaries.kinds(row.type))
    end
  end
  return table.concat(out, " ")
end

--- A field of a record or class an assignment writes is listed by its target's position, and a literal value, a local and
--- a map's key are not.
local function test_each_field_of_a_record_an_assignment_writes_is_listed()
  assert(written(table.concat({
    "local record R",
    "  mut n: integer",
    "  mut s: string?",
    "end",
    "local class C",
    "  mut total: number",
    "  function add(self: C, by: number)",
    "    self.total = self.total + by",
    "  end",
    "end",
    "local function f(r: R, m: mut {string: integer}, k: integer, t: string)",
    "  local x = 1",
    "  r.n, x, r.s = k, k, t",
    "  r.n = 2",
    "  m[\"a\"] = k",
    "  print(x)",
    "end",
    "local _ = f",
    "",
  }, "\n")) == "C.total:1=number R.n:1=integer R.s:3=string|nil")
end

local function test_the_check_of_an_assignment_tests_each_field_it_writes()
  local source = table.concat({
    "local record R",
    "  mut n: integer",
    "  mut s: string?",
    "end",
    "local function f(r: R, k: integer, t: string)",
    "  r.n, r.s = k, t",
    "end",
    "local _ = f",
    "",
  }, "\n")
  local run = Programs.run(source)
  local fields = BoundaryChecks.of(run.result.boundaries, "t.tl", run.scoped).fields
  local found: mut {string} = {}
  for _, check in pairs(fields) do
    found[#found + 1] = check
  end
  assert(#found == 1, tostring(#found))
  assert(found[1] == 'if _ENV.__cosmic_tc and _ENV.__cosmic_mt(__cosmic_f1) ~= "integer" then _ENV.__cosmic_tc(2, "f;t.tl:6;R.n;integer", ' ..
      '__cosmic_f1) end if _ENV.__cosmic_tc and (__cosmic_f2 ~= nil and _ENV.__cosmic_ty(__cosmic_f2) ~= "string") then ' ..
      '_ENV.__cosmic_tc(2, "f;t.tl:6;R.s;string|nil", __cosmic_f2) end', found[1])
end

--- The kinds of `list`, whose integers are `integers`, that name no class.
local function kinds_of(list: {string}, integers?: {integer}): Boundaries.Kinds
  return { list = list, strings = nil, integers = integers, classes = nil }
end

--- An integer enum's members are tested inline as the hook tests them: a range where they follow each other, each one
--- where they do not, and no other integer, float or kind passes.
local function test_the_inline_test_of_an_integer_enum_admits_its_members_alone()
  local cases: {{integer}} = { { 0, 1, 2 }, { 5 }, { -3, 1, 4 }, { -2, -1 } }
  for _, members in ipairs(cases) do
    local test = BoundaryChecks.mismatch("x", kinds_of({ "integer", "nil" }, members))
    local f = assert(load("local _ENV = { __cosmic_ty = type, __cosmic_mt = math.type } local x = ... return " .. test, "=sample"))
    local set: mut {integer: boolean} = {}
    for _, n in ipairs(members) do
      set[n] = true
    end
    for _, expression in ipairs({ "-4", "-3", "-2", "-1", "0", "1", "2", "3", "4", "5", "6", "1.0", "1.5", "'1'", "{}" }) do
      local value = assert(load("return " .. expression, "=value"))()
      local n = math.tointeger(value)
      local admitted = math.type(value) == "integer" and n ~= nil and set[n] == true
      assert(f(value) == (not admitted), test .. " on " .. expression)
    end
    assert(f(nil) == false, test .. " on nil")
  end
end

local ALL_KINDS <const>: {string} = { "integer", "number", "string", "boolean", "table", "function", "userdata", "nil" }

-- Values of every kind the hook tells apart, as the text of the expressions that make them: a float that is whole, a
-- userdata and a thread among them, and the nil that is no value but a parameter's absence.
local SAMPLES <const>: {string} = {
  "1", "0", "-3", "1.5", "2.0", "'s'", "''", "true", "false", "{}", "function() end", "hasher",
  "coroutine.create(function() end)", "nil",
}

-- The statement's test is the hook's own: for every set of kinds a parameter may be declared with and every kind of
-- value, the test is true exactly where the worker's hook would record a violation (a value none of the kinds admits;
-- "integer" admits no float, whole or not). [`internal.build.boundary_hook_tool_test`] and [`lang.boundaries_fuzz_test`] hold the
-- hook itself to the same kinds; this test plants no row of its own in a checked run's report.
local function test_the_inline_test_is_true_exactly_where_the_hook_records_a_violation()
  local hasher = assert(Hash.hasher("sha256"))
  local cases = 0
  for mask = 1, (1 << #ALL_KINDS) - 1 do
    local list: mut {string} = {}
    local number, integer = false, false
    for i, kind in ipairs(ALL_KINDS) do
      if (mask & (1 << (i - 1))) ~= 0 then
        list[#list + 1] = kind
        number = number or kind == "number"
        integer = integer or kind == "integer"
      end
    end
    -- "integer" is left out of a list that holds "number" ([`Boundaries.Kinds`]).
    if not (number and integer) then
      local test = BoundaryChecks.mismatch("x", kinds_of(list))
      for _, expression in ipairs(SAMPLES) do
        local source = "local f, hasher = ... local _ENV = { __cosmic_ty = type, __cosmic_mt = math.type, coroutine = coroutine } local x = " .. expression ..
          " f(x, " .. test .. ")"
        local feed = assert(load(source, "=sample"))
        feed(function(value: any, answer: boolean)
          -- What the hook admits ([`internal.build.test_worker`]'s): a value of one of the kinds, "integer" for a number that
          -- `math.type` says is one.
          local admitted = false
          for _, kind in ipairs(list) do
            if kind == "integer" then
              admitted = admitted or math.type(value) == "integer"
            else
              admitted = admitted or type(value) == kind
            end
          end
          assert(answer == (not admitted), source .. " on " .. expression .. ": admitted is " .. tostring(admitted))
        end, hasher)
        cases = cases + 1
      end
    end
  end
  assert(cases > 1000, tostring(cases))
  -- No kind admits no value.
  assert(BoundaryChecks.mismatch("x", kinds_of({})) == "true")
end
