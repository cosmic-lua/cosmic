--- The checker's rewrites ([`Codes.Rewrite`]) and what [`Rewrite.apply`] makes of them: each puts its error right, so
--- the program it makes is checked with no error, and runs as the one written meant.
local Array = require("cosmic.array")
local Programs = require("lang.check_programs")
local Rewrite = require("lang.rewrite")
local Test = require("cosmic.test")

Test.policy{}

local function test_splices_are_made_in_the_order_given()
  assert(Rewrite.splice("abc", {}) == "abc")
  local made = Rewrite.splice("abcdef", {
    { offset = 2, length = 2, text = "X" }, { offset = 5, length = 0, text = "1" }, { offset = 5, length = 0, text = "2" },
    { offset = 7, length = 0, text = "!" },
  })
  assert(made == "aXd12ef!", made)
end

local function test_texts_put_in_at_one_place_are_all_made_once()
  local function put(text: string): Rewrite.Edit
    return Rewrite.edit("c", 1, 1, 1, 1, { before = "", after = "", text = text, place = { y = 1, x = 1, offset = 1, length = 0 } })
  end
  local made = Rewrite.apply("x", { put("b\n\n"), put("a\n\n"), put("c\n\n"), put("a\n\n") })
  assert(made.text == "a\nb\nc\n\nx" and #made.made == 3, made.text)
  made = Rewrite.apply("x", { put("\nb"), put("\na") })
  assert(made.text == "\na\nbx", made.text)
end

--- The edits the checker's errors in `r` hold.
local function edits_in(r: Programs.Run): {Rewrite.Edit}
  local out: mut {Rewrite.Edit} = {}
  for _, e in ipairs(r.errors) do
    local w = e.rewrite
    if w ~= nil then
      out[#out + 1] = Rewrite.edit(tostring(e.code), e.y, e.x, e.offset, e.length, w)
    end
  end
  return out
end

--- The edits the checker's errors of `source` hold, and how many errors it has.
local function edits_of(source: string): {Rewrite.Edit}, integer
  local r = Programs.run(source)
  return edits_in(r), #r.errors
end

--- `source` with every error rewritten: it must have errors, each with a rewrite, and the text made must check with
--- none. Returns the text made and the lines that tell of it.
local function rewritten(source: string): string, {string}
  local edits, errors = edits_of(source)
  assert(errors > 0 and #edits == errors, source .. ": " .. tostring(#edits) .. " rewrites of " .. tostring(errors) ..
      " errors")
  -- In rounds, as the agent's worker and `cosmic fix` make them: each round's text is checked again, and the check
  -- returned is of the text returned.
  local applied = Rewrite.fixed(source, function(t: string): Programs.Run
    return Programs.run(t)
  end, function(r: Programs.Run): {Rewrite.Edit}
    local found = edits_in(r)
    assert(#found == #r.errors, tostring(#found) .. " rewrites of " .. tostring(#r.errors) .. " errors")
    return found
  end, 4)
  local text, again = applied.text, applied.checked
  assert(#again.errors == 0 and #again.before == 0, text .. ": " .. Programs.codes(again) .. " " ..
      table.concat(again.before, " "))
  return text, Rewrite.told("a.tl", applied.made)
end

local function test_a_string_key_map_field_is_written_as_an_index()
  local text, told = rewritten("local m: {string: integer} = { foo = 4 }\nprint(m.foo)\n")
  assert(text == "local m: {string: integer} = { foo = 4 }\nprint(m[\"foo\"])\n", text)
  assert(#told == 1 and told[1] == "a.tl:2:7: map_field: `m.foo` -> `m[\"foo\"]`", table.concat(told, "\n"))
  local chained = rewritten("local m: {string: {string: integer}} = { inner = { value = 2 } }\nprint(m.inner.value)\n")
  assert(chained == "local m: {string: {string: integer}} = { inner = { value = 2 } }\nprint(m[\"inner\"]![\"value\"])\n", chained)
end

--- Pins what the general rule for a field read already gives where the map is what a call returns.
local function test_a_map_field_of_what_a_call_returns_is_written_as_an_index()
  local id = "local function id<T>(x: T): T\n  return x\nend\nlocal m: {string: integer} = { foo = 4 }\n"
  local text = rewritten(id .. "print(id(m).foo)\n")
  assert(text == id .. "print(id(m)[\"foo\"])\n", text)
  local class = "local class O\n  n: integer\n  function g(self): {string: integer}\n    return { foo = self.n }\n  end\nend\n" ..
    "local function mk(): O\n  return { n = 1 }\nend\n"
  text = rewritten(class .. "print(mk():g().foo)\n")
  assert(text == class .. "print(mk():g()[\"foo\"])\n", text)
end

local function test_a_map_field_with_a_non_string_key_or_a_comment_has_no_rewrite()
  local non_string, errors = edits_of("local m: {integer: string} = {}\nprint(m.foo)\n")
  assert(errors > 0 and #non_string == 0, tostring(errors) .. " errors, " .. tostring(#non_string) .. " rewrites")
  local comment, commented = edits_of("local m: {string: integer} = {}\nprint(m -- keep this comment\n.foo)\n")
  assert(commented > 0 and #comment == 0, tostring(commented) .. " errors, " .. tostring(#comment) .. " rewrites")
end

--- A `<close>` local that may be nil and that the next statement tests is opened under a name of its own.
local function test_a_close_local_tested_after_it_is_opened_under_a_name_of_its_own()
  local head = "local class G\n  n: integer\n  function __close(self) print(self.n) end\nend\n" ..
    "local function open(n: integer): (G) | (nil, string)\n  if n < 0 then return nil, \"low\" end\n  local g: G = { n = n }\n  return g\nend\n"
  local function edited(body: string): string
    return head .. "local function f(n: integer): (integer) | (nil, string)\n" .. body .. "  return n\nend\nprint(f(1))\n"
  end
  local text, told = rewritten(edited("  local g <close>, why = open(n)\n  if g == nil then error(why) end\n  print(g.n)\n"))
  assert(text == edited("  local g_opened, why = open(n)\n  if g_opened == nil then error(why) end\n  local g <close> = g_opened\n" ..
      "  print(g.n)\n"), text)
  assert(#told == 1 and assert(told[1]):find("\n", 1, true) == nil, table.concat(told, "|"))
  local looped = rewritten(edited("  for i = 1, n do\n    local g <close> = open(i)\n\n    if g == nil then\n      continue\n    end\n    print(g.n)\n  end\n"))
  assert(looped == edited("  for i = 1, n do\n    local g_opened = open(i)\n\n    if g_opened == nil then\n      continue\n    end\n" ..
      "    local g <close> = g_opened\n    print(g.n)\n  end\n"), looped)
  local unread = rewritten(edited("  local g <close>, why = open(n)\n  if g == nil then error(why) end\n"))
  assert(unread:find("  local _g <close> = g_opened\n", 1, true) ~= nil, unread)
  for _, body in ipairs({
      "  local _g = n\n  local g <close>, why = open(n)\n  if g == nil then error(why) end\n  print(_g)\n",
      "  repeat\n    local g <close> = open(n)\n    if g == nil then continue end\n    print(g.n)\n  until n > 0\n",
      "  local g <close>, why = open(n)\n  if g == nil then error(why) end -- a comment\n  print(g.n)\n",
      "  local g <close>, why = open(n)\n  if g == nil then error(why) end\n  if g ~= nil then print(g.n) end\n",
      "  local g <close>, why = open(n)\n  print(why)\n  if g == nil then error(\"\") end\n",
      "  local g <close>, why = open(n)\n  if g == nil then print(why) end\n",
      "  local g <close>, why = open(n)\n  if g ~= nil then print(why) return 1 end\n",
      "  local g <close>, why = open(n)\n  if g == nil then print(g) error(why) end\n",
      "  local g <close>, why = open(n) -- a comment\n  if g == nil then error(why) end\n",
      "  local g_opened = 1\n  local g <close>, why = open(g_opened)\n  if g == nil then error(why) end\n",
  }) do
    local edits, errors = edits_of(edited(body))
    assert(errors > 0 and #edits == 0, body .. ": " .. tostring(#edits) .. " rewrites of " .. tostring(errors) .. " errors")
  end
end

local function test_a_mixed_or_in_a_condition_tests_the_optional_rhs()
  local source = "local function f(a: boolean, s: string?)\n  if a or s then print(1) end\nend\n"
  local text, told = rewritten(source)
  assert(text == "local function f(a: boolean, s: string?)\n  if a or s ~= nil then print(1) end\nend\n", text)
  assert(#told == 1 and told[1]:find("or_mix", 1, true) ~= nil, table.concat(told, "\n"))
  local chained = rewritten("local function f(a: boolean, b: boolean, s: string?)\n" ..
      "  if a or b or s then print(1) end\nend\n")
  assert(chained == "local function f(a: boolean, b: boolean, s: string?)\n" ..
      "  if a or b or s ~= nil then print(1) end\nend\n", chained)
end

local function test_a_mixed_or_in_a_while_condition_or_under_not_tests_the_optional_rhs()
  local text = rewritten("local function f(a: boolean, s: string?)\n  while a or s do return end\nend\n")
  assert(text == "local function f(a: boolean, s: string?)\n  while a or s ~= nil do return end\nend\n", text)
  local negated = rewritten("local function f(a: boolean, s: string?)\n  if not (a or s) then print(1) end\nend\n")
  assert(negated == "local function f(a: boolean, s: string?)\n  if not (a or s ~= nil) then print(1) end\nend\n", negated)
end

local function test_a_mixed_or_whose_rhs_may_be_false_has_no_rewrite()
  local edits, n = edits_of("local function f(a: boolean, b: boolean?)\n  if a or b then print(1) end\nend\n")
  assert(#edits == 0, tostring(n) .. " errors, " .. tostring(#edits) .. " rewrites")
end

local function test_a_map_field_written_is_written_as_an_index()
  local text = rewritten("local m: mut {string: integer} = {}\nm.foo = 4\nprint(m[\"foo\"])\n")
  assert(text == "local m: mut {string: integer} = {}\nm[\"foo\"] = 4\nprint(m[\"foo\"])\n", text)
end

local function test_a_mixed_or_not_used_only_as_a_condition_has_no_rewrite()
  local value, n = edits_of("local a = false\nlocal s: string? = nil\nlocal v = a or s\nprint(v)\n")
  assert(n > 0 and #value == 0, tostring(n) .. " errors, " .. tostring(#value) .. " rewrites")
  local commented, count = edits_of("local function f(a: boolean, s: string?)\n" ..
      "if a or -- keep this comment\ns then print(1) end\nend\n")
  assert(count > 0 and #commented == 0, tostring(count) .. " errors, " .. tostring(#commented) .. " rewrites")
end

local function test_a_number_or_boolean_in_concat_is_written_with_tostring()
  local text, told = rewritten("local n = 1\nlocal b = n > 0\nlocal s = \"a\" .. n .. \"b\" .. b .. (n + 1)\nprint(s)\n")
  assert(text == "local n = 1\nlocal b = n > 0\nlocal s = \"a\" .. tostring(n) .. \"b\" .. tostring(b) .. " ..
      "tostring((n + 1))\nprint(s)\n", text)
  assert(#told == 3 and told[1] == "a.tl:3:18: concat_type: `n` -> `tostring(n)`", table.concat(told, "\n"))
  -- `..` binds less tightly than `+`, so the sum is the operand, whole.
  local sum = rewritten("local n = 1\nprint(\"a\" .. n + 1)\n")
  assert(sum == "local n = 1\nprint(\"a\" .. tostring(n + 1))\n", sum)
end

local function test_an_optional_boolean_condition_is_tested_with_equals_true()
  local source = "local function f(): boolean? return nil end\nlocal function g(v: boolean?)\n" ..
    "  if v then print(1) end\n  while f() do end\n  if not v then print(2) end\n  assert(v)\n" ..
    "  local w = v or true\n  print(w)\nend\ng(f())\n"
  local text = rewritten(source)
  assert(text == "local function f(): boolean? return nil end\nlocal function g(v: boolean?)\n" ..
      "  if v == true then print(1) end\n  while f() == true do end\n  if not (v == true) then print(2) end\n" ..
      "  assert(v == true)\n  local w = v or true\n  print(w)\nend\ng(f())\n", text)
end

--- A value that may be nil, read where Lua raises for nil (an operand of an ordering, arithmetic or `..`, or what is
--- indexed), is taken with `!`, which raises there too.
local function test_a_value_that_may_be_nil_where_lua_raises_is_taken_with_must()
  local text = rewritten("local function g(m: {string: integer}, t: {string}, a: string, b: string): string\n" ..
      "  if m[a] > m[b] then return t[1]:upper() end\n  return \"n\" .. t[2] .. tostring(m[a] + 1)\nend\n" ..
      "print(g({}, {}, \"a\", \"b\"))\n")
  assert(text == "local function g(m: {string: integer}, t: {string}, a: string, b: string): string\n" ..
      "  if m[a]! > m[b]! then return t[1]!:upper() end\n  return \"n\" .. t[2]! .. tostring(m[a]! + 1)\nend\n" ..
      "print(g({}, {}, \"a\", \"b\"))\n", text)
end

--- A union that holds a boolean and another type is no `boolean?`: `"a"` holds as a condition and is not `true`, so
--- there is no rewrite.
local function test_a_union_with_a_boolean_has_no_rewrite()
  local edits, errors = edits_of("local function g(x: string | boolean | nil)\n  if x then print(1) end\n  assert(x)\nend\n" ..
      "g(\"a\")\n")
  assert(errors == 2 and #edits == 0, tostring(errors) .. " errors, " .. tostring(#edits) .. " rewrites")
end

--- The left of an `and` is the value of the whole where it fails: `nil` there is not `false`, so no rewrite is made.
--- Nor of the call `assert` is given alone, whose other values `==` would drop.
local function test_a_function_defined_on_a_value_that_may_be_nil_has_no_rewrite()
  local edits, errors = edits_of("local record R\n  m: function(): integer\nend\nlocal r: R? = nil\n" ..
      "function r.m(): integer return 1 end\n")
  assert(errors >= 1 and #edits == 0, tostring(errors) .. " errors, " .. tostring(#edits) .. " rewrites")
end

local function test_an_optional_boolean_that_and_or_assert_passes_on_has_no_rewrite()
  local edits, errors = edits_of("local function g(v: boolean?): integer?\n  return v and 1\nend\nprint(g(nil))\n")
  assert(errors == 1 and #edits == 0, tostring(errors))
  local called, called_errors = edits_of("local function f(): boolean?, string return nil, \"\" end\nassert(f())\n")
  assert(called_errors == 1 and #called == 0, tostring(called_errors))
end

--- A loop over the list itself is written as one over `ipairs`, with its one name as the value; one with two names, or a
--- comment in what is written again, has no rewrite.
local function test_a_loop_over_a_list_is_written_over_ipairs()
  local text, told = rewritten("local xs = { 1, 2 }\nfor x in xs do print(x) end\nfor y  in { 3,\n  4 } do print(y) end\n")
  assert(text == "local xs = { 1, 2 }\nfor _, x in ipairs(xs) do print(x) end\nfor _, y in ipairs({ 3, 4 }) do print(y) end\n", text)
  assert(told[1] == "a.tl:2:5: list_loop: `x in xs` -> `_, x in ipairs(xs)`", told[1])
  local hidden = rewritten("local xs = { 1, 2 }\nlocal _ = 5\nfor x in xs do print(x, _) end\n")
  assert(hidden:find("\nfor _i, x in ipairs(xs) do print(x, _) end\n", 1, true) ~= nil, hidden)
  local called = rewritten("local function f(): {string}, string return { \"a\" }, \"b\" end\nfor x in f() do print(x) end\n")
  assert(called:find("\nfor _, x in ipairs((f())) do print(x) end\n", 1, true) ~= nil, called)
  for _, kept in ipairs({ "for i, x in xs do print(i, x) end\n", "for x -- each\n  in xs do print(x) end\n" }) do
    local edits, errors = edits_of("local xs = { 1, 2 }\n" .. kept)
    assert(errors == 1 and #edits == 0, tostring(errors) .. " errors, " .. tostring(#edits) .. " rewrites: " .. kept)
  end
end

--- `c and x or y` is `if c then x else y end` where `x` is never false or nil; the `if` is written whole, with its `end`.
local function test_a_ternary_whose_middle_is_never_false_is_written_as_an_if_expression()
  local text, told = rewritten("local a = true\nlocal n: string = \"q\"\nlocal s = a and n or \"z\"\nprint(s)\n")
  assert(text == "local a = true\nlocal n: string = \"q\"\nlocal s = if a then n else \"z\" end\nprint(s)\n", text)
  assert(told[1] == "a.tl:3:11: and_ternary: `a and n or \"z\"` -> `if a then n else \"z\" end`", told[1])
  -- as an argument, and over several lines
  local called = rewritten("local a = true\nprint(a and \"x\" or \"y\")\nprint(a and\n  \"x\" or \"y\")\n")
  assert(called == "local a = true\nprint(if a then \"x\" else \"y\" end)\nprint(if a then \"x\" else \"y\" end)\n", called)
  -- a middle that may be false or nil keeps the refusal: the `if` expression answers it differently
  local edits, errors = edits_of("local function pick(a: boolean, b: boolean | string): string | boolean\n  return a and b or \"z\"\nend\nprint(pick(true, false))\n")
  assert(errors >= 1 and #edits == 0, tostring(errors) .. " errors, " .. tostring(#edits) .. " rewrites")
  assert(Programs.codes(Programs.run("local function pick(a: boolean, b: boolean | string): string | boolean\n" ..
      "  return a and b or \"z\"\nend\nprint(pick(true, false))\n")):find("and_ternary", 1, true) ~= nil, "no and_ternary")
  local maybe, maybe_errors = edits_of("local a = true\nlocal n: string? = nil\nlocal s = a and n or \"z\"\nprint(s)\n")
  assert(maybe_errors >= 1 and #maybe == 0, tostring(maybe_errors) .. " errors, " .. tostring(#maybe) .. " rewrites") -- a comment inside would be dropped by the `if` written again, so none is offered
  local commented, commented_errors = edits_of("local a = true\nlocal s = a and -- why\n  \"x\" or \"y\"\nprint(s)\n")
  assert(commented_errors == 1 and #commented == 0, tostring(commented_errors) .. " errors, " .. tostring(#commented) .. " rewrites")
end

--- Operators whose order a reader must remember are given the parentheses that Lua reads there, so the program means the
--- same: `a - (b - c)`, say, is never written for `a - b - c`.
local function test_operators_that_mix_are_given_the_parentheses_lua_reads()
  local head = "local a, b, c = 6, 3, 2\nlocal p, q, r = true, false, true\nlocal m: integer? = nil\nlocal u: integer | string = 1\n"
  local cases: {{string}} = {
    { "a & b == c", "(a & b) == c" }, { "a == b | c", "a == (b | c)" }, { "a << b | c", "(a << b) | c" },
    { "a & b + c", "a & (b + c)" }, { "a ~ b | c", "(a ~ b) | c" }, { "a << b << c", "(a << b) << c" },
    { "a * b // c", "(a * b) // c" }, { "a / b / c", "(a / b) / c" }, { "a % b % c", "(a % b) % c" },
    { "a ^ b ^ c", "a ^ (b ^ c)" }, { "-a ^ b", "-(a ^ b)" }, { "p and q or r", "(p and q) or r" },
    { "p or q and r", "p or (q and r)" }, { "not p == q", "(not p) == q" }, { "p == not q", "p == (not q)" },
    { "m or a + b", "m or (a + b)" }, { "a // b % c // b", "((a // b) % c) // b" },
    { "a & b == c or p and q", "(a & b) == c or (p and q)" },
    { "p == u is integer", "p == (u is integer)" },
    -- deeper than the rounds that `cosmic fix` makes: one round makes them all
    { "a // 2 // 2 // 2 // 2 // 2 // 2", "(((((a // 2) // 2) // 2) // 2) // 2) // 2" },
  }
  for _, case in ipairs(cases) do
    local text = rewritten(head .. "print(" .. Array.at(case, 1) .. ")\n")
    assert(text == head .. "print(" .. Array.at(case, 2) .. ")\n", text)
  end
  -- over two lines, with a comment between: nothing in the operand is written again
  local text = rewritten(head .. "print(p and -- why\n  q or r)\n")
  assert(text == head .. "print((p and -- why\n  q) or r)\n", text)
end

--- A range shorter than the string it is tested against is made as long as the string.
local function test_a_range_shorter_than_its_string_is_made_as_long()
  local text, told = rewritten("local line = \"local function test_x\"\n" ..
      "if line:sub(1, 19) == \"local function test_\" then print(line) end\n")
  assert(text == "local line = \"local function test_x\"\n" ..
      "if line:sub(1, 20) == \"local function test_\" then print(line) end\n", text)
  assert(told[1] == "a.tl:2:4: compare_disjoint: `line:sub(1, 19) == \"local function test_\"` -> " ..
      "`line:sub(1, 20) == \"local function test_\"`", told[1])
  -- the string first, a range from the end, and `~=`
  local from_end = rewritten("local l = \"abc\"\nprint(\"_test.tl\" ~= l:sub(-3))\n")
  assert(from_end == "local l = \"abc\"\nprint(\"_test.tl\" ~= l:sub(-8))\n", from_end) -- none where a comment stands inside the test
  local edits, errors = edits_of("local l = \"abc\"\nprint(\"_test.tl\" ~= -- the suffix\n  l:sub(-3))\n")
  assert(errors == 1 and #edits == 0, tostring(errors) .. " errors, " .. tostring(#edits) .. " rewrites")
end

--- A view that a local of the text declares and the text writes is declared `mut` where it is made.
local function test_a_written_view_is_declared_mut_where_it_is_made()
  local text, told = rewritten("local sums: {string: integer} = {}\nlocal list: {string} = {}\nsums[\"a\"] = 0\n" ..
      "list[#list + 1] = \"x\"\nprint(sums, list)\n")
  assert(text == "local sums: mut {string: integer} = {}\nlocal list: mut {string} = {}\nsums[\"a\"] = 0\n" ..
      "list[#list + 1] = \"x\"\nprint(sums, list)\n", text)
  assert(#told == 2 and told[1]:find("view_written", 1, true) ~= nil, table.concat(told, "\n"))
  -- a parameter is declared by its caller: a choice, no rewrite
  local edits, errors = edits_of("local function f(t: {string})\n  t[#t + 1] = \"x\"\nend\nf({})\n")
  assert(errors >= 1 and #edits == 0, tostring(errors) .. " errors, " .. tostring(#edits) .. " rewrites")
  -- a local made from a view needs a copy, not `mut`: that would swap this error for view_as_mut
  local copied, copy_errors = edits_of("local function f(p: {string}): {string}\n  local copy: {string} = p\n" ..
      "  copy[#copy + 1] = \"x\"\n  return copy\nend\nprint(f({}))\n")
  assert(copy_errors >= 1 and #copied == 0, tostring(copy_errors) .. " errors, " .. tostring(#copied) .. " rewrites")
end

local function test_overlapping_and_repeated_edits_are_made_once()
  local text = "abcdef"
  local applied = Rewrite.apply(text, {
    { code = "x", y = 1, x = 3, offset = 3, length = 2, before = "[", after = "]" },
    { code = "x", y = 1, x = 1, offset = 1, length = 4, before = "(", after = ")" },
    { code = "x", y = 1, x = 1, offset = 1, length = 4, before = "(", after = ")" },
    { code = "x", y = 1, x = 6, offset = 6, length = 1, before = "<", after = ">" },
  })
  assert(applied.text == "(abcd)e<f>" and #applied.made == 2, applied.text)
  -- parentheses inside a place whose text stays are made in the same round, and not inside one that is replaced
  local nested: {Rewrite.Edit} = {
    { code = "x", y = 1, x = 1, offset = 1, length = 5, before = "f(", after = ")" },
    { code = "x", y = 1, x = 1, offset = 1, length = 3, before = "(", after = ")" },
    { code = "x", y = 1, x = 1, offset = 1, length = 2, before = "(", after = ")" },
    { code = "x", y = 1, x = 1, offset = 1, length = 2, before = "(", after = ")" },
    { code = "x", y = 1, x = 4, offset = 4, length = 2, before = "(", after = ")" },
    { code = "x", y = 1, x = 6, offset = 6, length = 1, before = "", after = "", text = "z" },
  }
  local together = Rewrite.apply(text, nested)
  assert(together.text == "f(((ab)c)(de))z" and #together.made == 5, together.text)
  local replaced = Rewrite.apply(text, {
    { code = "x", y = 1, x = 1, offset = 1, length = 4, before = "", after = "", text = "z" },
    { code = "x", y = 1, x = 2, offset = 2, length = 2, before = "(", after = ")" },
  })
  assert(replaced.text == "zef" and #replaced.made == 1, replaced.text)
end
