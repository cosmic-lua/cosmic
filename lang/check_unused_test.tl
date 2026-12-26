--- Tests of [`lang.check.unused`], of the refusal of a method called with `.` and its receiver (`method_dot`), and of the
--- type report by node id.
local Ast = require("lang.ast")
local Programs = require("lang.check_programs")
local Test = require("cosmic.test")

Test.policy{}

--- What nothing uses in `source` and the methods it calls with `.`, as `code line:column`, one string each, in source order.
local function found(source: string, modules?: {string: string}): {string}
  local run = Programs.run(source, modules)
  assert(#run.before == 0, table.concat(run.before, " ") .. " in\n" .. source)
  local out: mut {string} = {}
  for _, e in ipairs(run.result.errors) do
    if e.code == "method_dot" or e.code == "unread" or tostring(e.code):find("^unused_") ~= nil then
      out[#out + 1] = tostring(e.code) .. " " .. tostring(e.y) .. ":" .. tostring(e.x)
    end
  end
  return out
end

local function same(got: {string}, want: {string}, source: string)
  assert(table.concat(got, ", ") == table.concat(want, ", "),
    "wanted [" .. table.concat(want, ", ") .. "], got [" .. table.concat(got, ", ") .. "] in\n" .. source)
end

local function test_a_name_nothing_reads_is_unused_by_what_it_declares()
  local source = "local x = 1\nlocal function f(a: integer, b: integer): integer\n  return b\nend\nlocal function g() end\n" ..
    "local record R\nend\nlocal type T = integer\nlocal enum E\n  \"a\"\nend\nlocal fn = function() end\nreturn f(1, 2)\n"
  same(found(source), {
    "unused_variable 1:7", "unused_argument 2:18", "unused_function 5:16", "unused_type 6:14", "unused_type 8:12",
    "unused_type 9:12", "unused_function 12:7",
  }, source)
end

local function test_a_name_that_is_read_assigned_or_named_as_a_type_is_used()
  local source = "local record R\n  n: integer\nend\nlocal a = 1\nlocal b = a + 1\nlocal c: R = { n = b }\nlocal d: integer = 0\n" ..
    "d = c.n\nlocal function use(x: integer): integer\n  return x\nend\nlocal e = use(d)\nreturn e\n"
  -- `d` is written and read; `R` is only named as a type; `use` is called.
  same(found(source), {}, source)
end

local function test_a_name_that_begins_with_an_underscore_and_self_are_exempt()
  local source = "local _x = 1\nlocal _ = 2\nlocal function f(_a: integer, _: integer) end\nreturn f(1, 2)\n"
  same(found(source), {}, source)
end

local function test_the_variables_of_a_loop_are_held_and_a_vararg_is_not()
  local source = "for i = 1, 3 do end\nfor k, v in ipairs({ 1 }) do end\nlocal function f(...: integer) end\nf()\n"
  same(found(source), { "unused_variable 1:5", "unused_variable 2:5", "unused_variable 2:8" }, source)
end

local function test_a_name_assigned_and_never_read_is_unread_and_not_unused()
  local source = "local x = 1\nx = 2\nlocal function f(a: integer)\n  a = 3\nend\nreturn f(1)\n"
  same(found(source), { "unread 1:7", "unread 3:18" }, source)
  local run = Programs.run(source)
  local first = run.unused[1]
  assert(first ~= nil and first.msg == "variable x (of type integer) is never read", (first and first.msg) or "")
end

local function test_a_function_only_its_own_body_calls_is_unused()
  local source = "local function count(n: integer): integer\n  if n == 0 then\n    return 0\n  end\n  return count(n - 1)\nend\n" ..
    "local function down(n: integer): integer\n  if n == 0 then\n    return 0\n  end\n  return down(n - 1)\nend\nreturn down(3)\n"
  same(found(source), { "unused_function 1:16" }, source)
end

local function test_a_type_declared_inside_another_is_named_through_it_and_never_unused()
  local source = "local record Outer\n  record Inner\n    n: integer\n  end\n  held: integer\nend\nlocal o: Outer = nil\nreturn o\n"
  local run = Programs.run(source)
  assert(#run.before == 0)
  local inner = false
  for _, v in ipairs(run.scoped.list) do
    if v.name == "Inner" then
      inner = v.nested and #v.reads == 0
    end
  end
  assert(inner, "Inner is a nested type nothing reads by its own name")
  for _, e in ipairs(run.unused) do
    assert(not e.msg:find("Inner", 1, true), e.msg)
  end
end

local function test_a_test_that_cannot_fail_by_the_types_is_let_pass_for_the_types_may_only_claim_it()
  -- A value narrowed through a test the checker refuses (`is_on_record` on an `any`) is a record for it, and the test of its
  -- field that tells a bare array from a node is live. Deleting it, as a "dead branch" would say, breaks `classify({1, 2})`.
  local source = "local record N\n  kind: string\nend\nlocal function classify(value: any): boolean\n  if not (value is N) then\n" ..
    "    return false\n  end\n  local kind = value.kind\n  if kind is string then\n    return true\n  end\n  return false\nend\n" ..
    "return classify\n"
  local run = Programs.run(source)
  assert(Programs.codes(run):find("is_on_record", 1, true) ~= nil, Programs.codes(run))
  same(found(source), {}, source)
  -- The guard of an exported function's argument: the type says a string, the caller may not.
  local guard = "local function resolve(name: string): string\n  if not (name is string) then\n    error(\"name must be a string\")\n  end\n" ..
    "  return name\nend\nreturn resolve\n"
  same(found(guard), {}, guard)
  local plain = "local function f(x: integer): integer\n  if x is integer then\n    return 1\n  end\n  return 2\nend\nreturn f(1)\n"
  same(found(plain), {}, plain)
end

local RECORD <const> = "local record R\n  n: integer\n  get: function(self: R): integer\n  twice: function(self: R, k: integer): integer\n" ..
  "  make: function(n: integer): R\nend\n" ..
  "local function new(): R\n  return { n = 1, get = function(self: R): integer return self.n end, " ..
  "twice = function(self: R, k: integer): integer return self.n * k end, make = function(_n: integer): R return new() end }\nend\n" ..
  "local r = new()\n"

local function test_a_method_called_with_a_dot_and_its_receiver_is_refused()
  local source = RECORD .. "local a = r.get(r)\nlocal b = r.twice(r, 3)\nlocal c = r:get()\nlocal d = r.make(3)\nreturn a + b + c + d.n\n"
  same(found(source), { "method_dot 11:11", "method_dot 12:11" }, source)
  local run = Programs.run(source)
  local w = run.errors[2]
  assert(w ~= nil and w.fix == "write `r:twice(3)` and pass the receiver once", (w and w.fix) or "")
end

local function test_a_method_given_another_receiver_or_none_stands_and_a_declaration_value_is_not_a_receiver()
  local source = RECORD .. "local other = new()\nlocal a = r.get(other)\nreturn a\n"
  -- another value of the declaration's type is passed: the receiver is not named twice, and the call stands
  same(found(source), {}, source)
  local record_source = "local record S\n  m: integer\nend\n" .. RECORD .. "local s: S = { m = 1 }\nlocal bad = r.get(s)\nreturn bad\n"
  local run = Programs.run(record_source)
  assert(Programs.codes(run):find("not_assignable", 1, true) ~= nil, Programs.codes(run))
  same(found(record_source), {}, record_source)
end

local function test_a_receiver_that_is_a_call_or_an_index_stands_for_two_calls_are_not_one()
  local source = RECORD .. "local function mk(): R\n  return new()\nend\nlocal list: {R} = { r }\nlocal a = mk().get(mk())\n" ..
    "local b = list[1].get(list[1])\nreturn a + b\n"
  same(found(source), {}, source)
end

local function test_a_receiver_that_is_a_name_or_the_fields_of_one_is_refused()
  local both = "local record Holder\n  get: function(self: Holder): integer\nend\nlocal record Box\n  held: Holder\nend\n" ..
    "local function make(): Holder\n  return { get = function(self: Holder): integer return 1 end }\nend\n" ..
    "local b: Box = { held = make() }\nlocal n = b.held.get(b.held)\nreturn n\n"
  same(found(both), { "method_dot 11:11" }, both)
  local run = Programs.run(both)
  local w = run.errors[1]
  assert(w ~= nil)
  assert(w.fix == "write `b.held:get()` and pass the receiver once", w.fix)
end

local function test_the_type_report_gives_the_overload_a_call_took_for_its_callee()
  local source = "More.run(function(a: string, b: string): string\n  return a\nend)\nMore.run(function(a: string): string\n  return a\nend)\n" ..
    "More.run(function(): string\n  return \"x\"\nend)\n"
  local run = Programs.run(source)
  assert(Programs.codes(run) == "", Programs.codes(run))
  local wanted: mut {integer} = {}
  for _, s in ipairs(run.chunk.body.stats) do
    local call: Ast.CallExp? = nil
    if (s.kind == "CallStat") then
      call = s.call
    end
    if call ~= nil and (call.kind == "Call") then
      local callee = run.result.types[call.callee.id]
      assert(callee ~= nil and (callee.tag == "fn"), "the callee has a function type")
      local param = callee.params[1]
      assert(param ~= nil)
      local taken = param.type
      assert((taken.tag == "fn"))
      wanted[#wanted + 1] = #taken.params
    end
  end
  assert(table.concat(wanted, ",") == "2,1,0", table.concat(wanted, ","))
end

local function test_unused_names_stand_in_source_order_among_the_other_errors()
  local source = "local late = 1\nlocal function f(a: integer, b: integer): integer\n  return 1\nend\nlocal x: integer = 3.5\nprint(f(1, 2))\n"
  local run = Programs.run(source)
  local codes: mut {string} = {}
  for _, e in ipairs(run.result.errors) do
    codes[#codes + 1] = tostring(e.code)
  end
  assert(table.concat(codes, " ") == "unused_variable unused_argument unused_argument unused_variable not_assignable",
    table.concat(codes, " "))
end

--- A `method_dot` in the value of two locals, or in a function that is checked late, takes nothing from what is known of
--- the types around it, and hides no other error.
local function test_a_method_called_with_a_dot_leaves_the_types_around_it_known()
  local tied = "local record Box\n  get: function(self: Box): Box\n  fetch: function(self: Box): (string) | (nil, string)\nend\n" ..
    "local function go(b: Box): integer\n  local v, err = b.get(b):fetch()\n  if err ~= nil then return 0 end\n  return #v\nend\nprint(go)\n"
  assert(Programs.codes(Programs.run(tied)) == "method_dot", Programs.codes(Programs.run(tied)))
  local late = "local record Box\n  get: function(self: Box): integer\nend\nlocal function pair<A, B>(f: function(): A | {B}): integer\n" ..
    "  print(f)\n  return 1\nend\nlocal function go(b: Box): integer\n  return pair(function(): integer return b.get(b) end)\nend\nprint(go)\n"
  assert(Programs.codes(Programs.run(late)) == "cannot_infer method_dot", Programs.codes(Programs.run(late)))
end

--- The value of the `index`th local statement of the program `run` and the checker's result.
local function value_of(run: Programs.Run, index: integer): Ast.Exp
  local seen = 0
  for _, s in ipairs(run.chunk.body.stats) do
    if (s.kind == "Local") then
      seen = seen + 1
      if seen == index then
        local value = s.values[1]
        assert(value ~= nil)
        return value
      end
    end
  end
  error("no local statement " .. tostring(index))
end

local function test_the_type_report_gives_the_type_of_each_expression_by_the_id_of_its_node()
  local run = Programs.run("local a = 1\nlocal b = \"s\"\nlocal c = a + 2\n")
  local binary = value_of(run, 3)
  assert((binary.kind == "Binary"))
  local t = run.result.types[binary.id]
  assert(t ~= nil and t.tag == "integer", "a + 2")
  local left = run.result.types[binary.left.id]
  assert(left ~= nil and left.tag == "integer", "a")
  local text = run.result.types[value_of(run, 2).id]
  assert(text ~= nil and text.tag == "string", "\"s\"")
end

local function test_the_type_report_covers_chains_calls_and_the_values_of_a_call_that_answers_lists()
  local source = "local record R\n  names: {string}\nend\nlocal function two(): integer, string\n  return 1, \"a\"\nend\n" ..
    "local r: R = { names = {} }\nlocal n, s = two()\nlocal count = #r.names\n"
  local run = Programs.run(source)
  assert(#run.before == 0 and #run.errors == 0, Programs.codes(run))
  local types = run.result.types
  local called = types[value_of(run, 2).id]
  assert(called ~= nil and called.tag == "integer", "the first value of the call")
  local measured = value_of(run, 3)
  local length = types[measured.id]
  assert(length ~= nil and length.tag == "integer", "#r.names")
  assert((measured.kind == "Unary"))
  local names = types[measured.operand.id]
  assert(names ~= nil and names.tag == "array", "r.names")
  local object = measured.operand
  assert((object.kind == "Field"))
  local record = types[object.object.id]
  assert(record ~= nil and record.tag == "named", "r")
end
