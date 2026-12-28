--- The refusals of the checker's parser ([`lang.parser`]): each code with
--- a source that raises it, the place of the token at fault and the fix, and
--- how the parser goes on past an error, so that one run reports several.
--- The trees the constructs make are in [`lang.parser_test`]. Every source
--- here is also held to [`lang.parser_cover`].
local Ast = require("lang.ast")
local Cover = require("lang.parser_cover")
local Dump = require("lang.ast_dump")
local Lexer = require("lang.lexer")
local Parser = require("lang.parser")

local record Case
  code: string
  source: string
  --- The place of the first error.
  y: integer
  x: integer
  --- A part of its message, and of its fix.
  says: string
  fix: string
  --- How many errors there are, when not one.
  count?: integer
  decl?: boolean
end

local function parse(source: string, dialect: Ast.Dialect): Parser.Parsed
  local parsed = Parser.parse(Lexer.lex(source, "t.tl"), "t.tl", dialect)
  local ok, why = Cover.check(source, parsed)
  assert(ok, why .. " in " .. source)
  return parsed
end

local CASES <const>: {Case} = {
  { code = "reserved_word", source = "local global = 1", y = 1, x = 7, says = "`global` is a reserved word", fix = "`global_`" },
  { code = "nil_union", source = "local x: T | nil", y = 1, x = 14, says = "`T | nil`", fix = "write `T?`" },
  { code = "nil_union", source = "local x: nil | A | B", y = 1, x = 10, says = "`nil | A | B`", fix = "write `(A | B)?`" },
  { code = "method_in_record", source = "local record R\n  function m(self) end\nend", y = 2, x = 3,
    says = "a record holds fields only", fix = "write `class` in place of `record`" },
  { code = "method_in_record", source = "function R:m() end", y = 1, x = 1,
    says = "`function R:m` is not in the grammar", fix = "inside its class as `function m(self, ...)`" },
  { code = "method_in_record", source = "function R:end() end", y = 1, x = 1,
    says = "`function R:end` is not in the grammar", fix = "under a name that is not a keyword" },
  { code = "method_in_record", source = "local interface I\n  function m(self) end\nend", y = 2, x = 3,
    says = "an interface holds fields only", fix = "`name: function(self: I, ...): T`" },
  { code = "continue_outside_loop", source = "continue", y = 1, x = 1, says = "outside a loop", fix = "`while`, `for` or `repeat`" },
  { code = "continue_outside_loop", source = "while x do\n  local function g() continue end\nend", y = 2, x = 22,
    says = "outside a loop", fix = "of the same function" },
  { code = "break_outside_loop", source = "break", y = 1, x = 1, says = "outside a loop", fix = "`while`, `for` or `repeat`" },
  { code = "continue_skips_local", source = "repeat\n  if c then continue end\n  local y = 1\nuntil y", y = 3, x = 3,
    says = "`y` is declared after the `continue` on line 2", fix = "`until` reads `y`: declare it before the `repeat`" },
  { code = "continue_skips_local", source = "repeat\n  if c then continue end\n  local y = 1\nuntil done", y = 3, x = 3,
    says = "Lua cannot jump into the scope of a local of a `repeat` body", fix = "wrap the code from `local y` to the end of the body in `do ... end`" },
  { code = "unclosed", source = "if x then\n  foo()", y = 2, x = 8,
    says = "to close the `if` on line 1, found the end of the file", fix = "where the `if` on line 1 ends" },
  { code = "unclosed", source = "local function f()\n  if x then\n    foo()\n  end", y = 4, x = 6,
    says = "to close the function `f` on line 1", fix = "where the function `f` on line 1 ends" },
  { code = "unclosed", source = "local x = (1 + 2", y = 1, x = 17, says = "`)` to close the parenthesis on line 1", fix = "delete its `(`" },
  { code = "unclosed", source = "local t = { a = 1", y = 1, x = 18, says = "`}` to close the table on line 1", fix = "delete its `{`" },
  { code = "unclosed", source = "local x = f(1, 2", y = 1, x = 17, says = "`)` to close the call on line 1", fix = "where the call on line 1 ends" },
  { code = "unclosed", source = "local function f<T is A & B>(t: T) end", y = 1, x = 25, says = "`>` to close the list of type", fix = "`>`" },
  { code = "unclosed", source = "repeat\n  x = 1\nend", y = 3, x = 1, count = 1, says = "`until` to close the `repeat` on line 1, found `end`", fix = "write `until`" },
  { code = "expected_token", source = "local a = t:m\n(1)", y = 2, x = 1, says = "expected the arguments of the call `:m`",
    fix = "write the call's arguments in parentheses" },
  { code = "expected_token", source = "if x\n  y()\nend", y = 2, x = 3, says = "expected `then`", fix = "if cond then ... end" },
  { code = "expected_token", source = "local enum E: string\n  A = 0\nend", y = 1, x = 15,
    says = "expected `integer` after `enum E:`, found `string`", fix = "leave out `:` for an enum of strings" },
  { code = "expected_token", source = "local enum E: integer\n  \"a\"\n  B = 1\nend", y = 2, x = 3,
    says = "expected a member `NAME = n` of the enum `E`, found a string", fix = "`NAME = 0`" },
  { code = "expected_token", source = "local enum E: integer\n  A = 1.5\n  B = x\nend", y = 2, x = 7,
    says = "expected a member `NAME = n` of the enum `E`, found `1.5`", fix = "`A = 0`", count = 2 },
  { code = "expected_name", source = "local x = y.\nlocal z = 1", y = 2, x = 1, says = "after `.`, found `local`", fix = "`[\"name\"]`" },
  { code = "expected_name", source = "local a = t:\nthen()", y = 2, x = 1, says = "after `:`, found `then`", fix = "`[\"name\"]`" },
  { code = "trailing_comma", source = "local f = function(a: integer,) end", y = 1, x = 30, says = "list of parameters", fix = "delete the `,`" },
  { code = "trailing_comma", source = "local x: function(a: integer,)", y = 1, x = 29, says = "list of parameters", fix = "delete the `,`" },
  { code = "match_statement", source = "match f() do\n  | A a then g(a)\n  | _ then h()\nend", y = 1, x = 1,
    says = "`match` is not in the grammar", fix = "write `if v is T then ... elseif v is U then ... end`" },
  { code = "reserved_method", source = "local a = t:goto()", y = 1, x = 13, says = "`goto` is a reserved word in Lua 5.5",
    fix = "`obj[\"goto\"](obj, ...)`" },
  { code = "reserved_method", source = "t:global(1)", y = 1, x = 3, says = "`global` is a reserved word in Lua 5.5",
    fix = "`obj[\"global\"](obj, ...)`" },
  { code = "reserved_method", source = "t:end()", y = 1, x = 3, says = "`end` is a reserved word in Lua 5.5",
    fix = "`obj[\"end\"](obj, ...)`" },
  { code = "suffix_needs_parens", source = "local a = {}.z", y = 1, x = 13, says = "`{}` takes no `.` suffix", fix = "write `({})`" },
  { code = "nested_in_interface", source = "local interface I\n  record R\n    a: integer\n  end\nend", y = 2, x = 3,
    says = "cannot declare a `record` inside it", fix = "before the interface" },
  { code = "old_type_declaration", source = "local type X = record\n  a: integer\nend", y = 1, x = 16,
    says = "`type X = record` is not in the grammar", fix = "write `local record X ... end`" },
  { code = "narrowing_return", source = "local record R\n  f: function(v: any): v is T, integer\nend", y = 2, x = 24,
    says = "`v is T` is not in the grammar", fix = "return `boolean`, and test `v` with `is`" },
  { code = "method_path", source = "local class C\n  function C:bump(self) end\nend", y = 2, x = 12,
    says = "`C:bump` names its class", fix = "drop `C:` and write `self`" },
  { code = "unclosed", source = "local record R\n  a: integer\nlocal z = 1", y = 3, x = 1,
    says = "to close the `record R` on line 1, found `local`", fix = "delete its `record`" },
  { code = "long_string_ended", source = "local x = 1\nf([[\nlocal s = [[\n  a\n]]\nreturn s\n]])\nlocal y = 2", y = 2, x = 3, count = 1,
    says = "ends at the `]]` on line 5, within the text it was to hold, and the rest of that text, to line 7, is read as code",
    fix = "write `[=[` here and `]=]` on line 7" },
  { code = "long_string_ended", source = "f(g(h([[\\Ahttps?://[^/]]])))\nlocal y = 2", y = 1, x = 7, count = 1,
    says = "ends at the first `]]` of the `]]]` on line 1, and the last `]` is read as code",
    fix = "write `[=[` here and `]=]` after the text" },
  { code = "long_string_ended", source = "print(t[[[key]]])", y = 1, x = 8, count = 1, says = "begins at the first `[[` of the `[[[`",
    fix = "put a space after the first `[`: `[ [[key]] ]`" },
  { code = "long_string_ended", source = "local t = { [[[a b]]] = 1 }", y = 1, x = 13, count = 1,
    says = "the last `]` is read as code", fix = "`[ [[a b]] ]`" },
  { code = "long_string_ended", source = "f({ old = [[a[b[1]] = 2]], new = 1 })", y = 1, x = 11, count = 1, says = "`]]` on line 1",
    fix = "`[=[`" },
  { code = "long_string_ended", source = "f([=[\nx = [=[ a ]=]\ny = ]==]\nz = b[c[1]]\n]=])", y = 1, x = 3, count = 1,
    says = "ends at the `]=]` on line 2", fix = "write `[===[` here and `]===]` on line 5" },
  { code = "long_string_ended", source = "f([[\nx = [[ a ]]\n-- a ]=] here\n]])", y = 1, x = 3, count = 1, says = "to line 4",
    fix = "write `[==[` here and `]==]` on line 4" },
  { code = "expected_expression", source = "f(t[g()[ [[a [[ b ]]]])\nlocal c = = 2", y = 2, x = 11, count = 1, says = "expected an expression",
    fix = "write a value" },
  -- A whole long string that holds an opening bracket is no part of an error after it.
  { code = "expected_expression", source = "f([[ a [[ b ]])\nlocal x = \nlocal y = a[b[1]]", y = 3, x = 1, count = 1, says = "expected an expression",
    fix = "write a value" },
  { code = "label_or_goto", source = "for i = 1, 3 do goto continue end", y = 1, x = 17, says = "`goto continue`", fix = "write `continue`" },
  { code = "expected_name", source = "local 1", y = 1, x = 7, says = "expected a name for a local, found `1`", fix = "letters, digits and `_`" },
  { code = "expected_name", source = "local x = a.", y = 1, x = 13, says = "expected a field name after `.`", fix = "`[\"name\"]`" },
  { code = "expected_expression", source = "local x = ", y = 1, x = 11, says = "expected an expression, found the end of the file", fix = "write a value" },
  { code = "expected_type", source = "local x: ", y = 1, x = 10, says = "expected a type", fix = "`function(x: T): U`" },
  { code = "unexpected_token", source = "= 1", y = 1, x = 1, says = "unexpected `=` where a statement begins", fix = "begin the statement with one" },
  { code = "unexpected_token", source = "end", y = 1, x = 1, says = "unexpected `end`", fix = "or add what it ends" },
  { code = "unexpected_token", source = "local x: A<B>>", y = 1, x = 13, says = "`>>` closes one list", fix = "once for each `<` that is open" },
  { code = "not_a_statement", source = "x.y\nz = 1", y = 1, x = 1, says = "`x.y` is not a statement", fix = "call it, assign it" },
  { code = "not_a_statement", source = "f(x) == 1\nz = 1", y = 1, x = 1, says = "`f(x) == 1` is not a statement", fix = "call it, assign it" },
  { code = "not_a_statement", source = "f() or g()\nprint(1)", y = 1, x = 1, says = "`f() or g()` is not a statement", fix = "call it, assign it" },
  { code = "not_a_statement", source = "a.n += 1\nprint(1)", y = 1, x = 5, says = "the language has no `+=`", fix = "write `a.n = a.n + 1`" },
  { code = "not_a_statement", source = "a *= b + 1", y = 1, x = 3, says = "the language has no `*=`", fix = "write `a = a * (b + 1)`" },
  { code = "not_a_statement", source = "f()[1] += 1", y = 1, x = 8, says = "the language has no `+=`", fix = "as `a = a + b`" },
  { code = "not_a_statement", source = "a[f{}] += 1", y = 1, x = 8, says = "the language has no `+=`", fix = "as `a = a + b`" },
  { code = "not_a_statement", source = "a[\"k\"] += 1", y = 1, x = 8, says = "the language has no `+=`", fix = "write `a[\"k\"] = a[\"k\"] + 1`" },
  { code = "not_a_statement", source = "a += 1, 2", y = 1, x = 3, says = "the language has no `+=`", fix = "as `a = a + b`" },
  { code = "not_a_statement", source = "s ..= \"x\"", y = 1, x = 3, says = "the language has no `..=`", fix = "write `s = s .. \"x\"`" },
  { code = "bad_target", source = "f() = 1", y = 1, x = 1, says = "`f()` cannot be assigned to", fix = "a field `t.k` or an index `t[k]`" },
  { code = "statement_after_return", source = "return 1\nx = 2", y = 2, x = 1, says = "follows the `return` on line 1", fix = "write `do return end`" },
  { code = "chained_optional", source = "local x: T??", y = 1, x = 12, says = "`??`", fix = "write a single `?`" },
  { code = "type_argument", source = "local v = first<R.Money>(h)", y = 1, x = 24, says = "`first<R.Money> (...)` reads as two comparisons",
    fix = "`local v: T = f(x)`" },
  { code = "inline_record", source = "local function f(x: { {string}: integer, n: string }) end", y = 1, x = 23,
    says = "names its fields, and this key is a type", fix = "with a name before each `:`" },
  { code = "inline_record", source = "local function f(x: { m: integer, m: string }) end", y = 1, x = 35,
    says = "the field `m` is named twice", fix = "name each field once" },
  { code = "inline_record", source = "local function f(x: { m: integer, string }) end", y = 1, x = 35,
    says = "a field of a record type in braces is `name: T`", fix = "name each field" },
  { code = "inline_record", source = "local function f(x: { m: integer, {string}: integer }) end", y = 1, x = 35,
    says = "a field of a record type in braces is `name: T`", fix = "name each field" },
  { code = "inline_record", source = "local function f(x: { a?: integer }) end", y = 1, x = 23,
    says = "two or more fields, and a map's key type is never optional", fix = "declare a record" },
  { code = "unclosed", source = "local function f(c: boolean): integer\n  return if c then 1 else 2\nend\nlocal x = 1", y = 3, x = 1,
    says = "the `if` expression on line 2 has no `end`", fix = "`if cond then a else b end`", count = 1 },
  { code = "unclosed", source = "local function f(c: boolean)\n  local x = if c then \"a\" else \"b\"\n  local y = 1\nend", y = 2, x = 32,
    says = "its `else` value ends at `\"b\"` on line 2", fix = "write `end` after `\"b\"` on line 2", count = 1 },
  { code = "unclosed", source = "local function f(c: boolean)\n  print(\"a\" .. if c then \"x\" else \"y\"\n  )\nend", y = 2, x = 35,
    says = "ends at `\"y\"` on line 2, and the next token is `)` on line 3", fix = "write `end` after `\"y\"` on line 2", count = 1 },
  { code = "unclosed", source = "local function f(c: boolean)\n  local x = if c then 1 else 2\n  return x\nend", y = 2, x = 30,
    says = "`return` begins a statement, which cannot continue an expression", fix = "`if cond then a else b end`", count = 1 },
  { code = "chained_is", source = "local y = a is B is C", y = 1, x = 18, says = "`is` does not chain", fix = "`a is B and a is C`" },
  { code = "is_union", source = "local y = a is B | C", y = 1, x = 18, says = "`is` takes one type", fix = "`x is A or x is B`" },
  { code = "bare_function", source = "function f() end", y = 1, x = 1, says = "`function f(...)` declares a global", fix = "write `local function f(...)`, or `f = function(...)` where a local `f` is declared above" },
  { code = "bare_declaration", source = "record R\nend", y = 1, x = 1, says = "`record R` declares a type with no scope", fix = "write `local record R`" },
  { code = "function_path", source = "function a.b.c() end", y = 1, x = 1, says = "more than one dot", fix = "`a.b.c = function(...) ... end`" },
  { code = "computed_require", source = "local m = require(name)", y = 1, x = 19, says = "`require(name)` names its module by an expression",
    fix = "write the module's name as a string: `require(\"cosmic.fs\")`" },
  { code = "computed_require", source = "local ok = pcall(require, \"a\" .. b)", y = 1, x = 27,
    says = "`pcall(require, \"a\" .. b)` names its module by an expression", fix = "`pcall(require, \"cosmic.fs\")`" },
  { code = "require_value", source = "local r = require\nlocal m = r(\"x\")", y = 1, x = 11, says = "`require` is read as a value here",
    fix = "call it: `require(\"cosmic.fs\")`" },
  { code = "require_value", source = "local m = (require)(\"x\")", y = 1, x = 12, says = "`require` is read as a value here",
    fix = "call it: `require(\"cosmic.fs\")`" },
  { code = "require_value", source = "local f: function(string): any = require", y = 1, x = 34, says = "`require` is read as a value here",
    fix = "call it: `require(\"cosmic.fs\")`" },
  { code = "require_value", source = "local ok = pcall((require), \"x\")", y = 1, x = 19, says = "`require` is read as a value here",
    fix = "call it: `require(\"cosmic.fs\")`" },
  { code = "schema_not_constant", source = "local t = \"(x)\"\nlocal schema S = \"CREATE TABLE a \" .. t", y = 2, x = 18,
    says = "the DDL of the schema `S` is not constant text", fix = "`<const>` locals of the same block given them" },
  { code = "schema_not_constant", source = "local T <const> = \"CREATE TABLE a (x)\"\nlocal function f(T: string)\n  local schema S = T\nend",
    y = 3, x = 20, says = "the DDL of the schema `S` is not constant text", fix = "joined with `..`" },
  { code = "schema_not_constant", source = "local T <const> = \"CREATE TABLE a (x)\"\nlocal T = \"y\"\nlocal schema S = T",
    y = 3, x = 18, says = "the DDL of the schema `S` is not constant text", fix = "joined with `..`" },
  { code = "schema_not_constant", source = "local T <const> = \"CREATE TABLE a (x)\"\nlocal enum T: integer\n  A = 1\nend\nlocal schema S = T",
    y = 5, x = 18, says = "the DDL of the schema `S` is not constant text", fix = "joined with `..`" },
  { code = "schema_not_constant", source = "local schema S = (f()).ddl .. \"CREATE TABLE a (x)\"", y = 1, x = 18,
    says = "the DDL of the schema `S` is not constant text", fix = "`Other.ddl`" },
  { code = "schema_not_constant", source = "local schema S = a.b.c.ddl", y = 1, x = 18,
    says = "the DDL of the schema `S` is not constant text", fix = "`Other.ddl`" },
  { code = "schema_not_constant", source = "local schema S = \"CREATE TABLE z (q)\\0\" .. A.ddl", y = 1, x = 18,
    says = "the DDL of the schema `S` is not constant text", fix = "`Other.ddl`" },
  { code = "require_value", source = "local ok = xpcall(require, print, \"x\")", y = 1, x = 19, says = "`require` is read as a value here",
    fix = "call it: `require(\"cosmic.fs\")`" },
  { code = "global_in_program", source = "global x = 1", y = 1, x = 1, says = "`global` declares a global", fix = "write `local`" },
  { code = "userdata_in_program", source = "local record R\n  userdata\nend", y = 2, x = 3, says = "`userdata` marks a record of a declaration file", fix = "`.d.tl` file" },
  { code = "userdata_in_program", source = "local interface I\n  userdata\nend", y = 2, x = 3, decl = true,
    says = "`userdata` marks a record", fix = "`.d.tl` file" },
  { code = "duplicate_field", source = "local record R\n  a: integer\n  a: string\nend", y = 3, x = 3,
    says = "the field `a` is declared twice", fix = "overloads, which repeat a function-typed field, are declared in a declaration file" },
  { code = "duplicate_field", source = "local record R\n  a: function()\n  a: string\nend", y = 3, x = 3, decl = true,
    says = "the field `a` is declared twice", fix = "give both a function type to declare overloads" },
  { code = "body_in_declaration", source = "local class C\n  function m(self) end\nend", y = 2, x = 3, decl = true,
    says = "no function bodies", fix = "`name: function(x: T): U`" },
  { code = "statement_in_declaration", source = "x = 1", y = 1, x = 1, decl = true, says = "a declaration file holds declarations", fix = "end with `return Name`" },
  { code = "mut_needs_collection", source = "local x: mut A", y = 1, x = 14, says = "`mut` applies to an array or a map type", fix = "`mut {T}` or `mut {K: V}`; a field that is reassigned is `mut name: T`, and a local needs no `mut` for that: `local name: T`" },
  { code = "mut_needs_collection", source = "local record R is mut I\nend", y = 1, x = 23, says = "`mut` applies to the array part of a record", fix = "`is mut {T}`" },
  { code = "string_call", source = "local x = f\"s\"", y = 1, x = 12, says = "a string in place of its arguments", fix = "`f(\"s\")`" },
  { code = "call_on_new_line", source = "local x = f()\n(g)()", y = 2, x = 1, says = "calls the value before it in Lua, `f()`",
    fix = "write the `(` on the line where `f()` ends" },
  { code = "variadic_type", source = "local x: function(T...)", y = 1, x = 20, says = "`T...` is not in the grammar", fix = "`...: T`" },
  { code = "optional_type", source = "local x: function(? T)", y = 1, x = 19, says = "`? T` is not in the grammar", fix = "write `name?: T`" },
  { code = "variadic_type", source = "local function f(a: integer...)\nend", y = 1, x = 28, says = "`T...` is not in the grammar",
    fix = "write the rest parameter `...: integer`" },
  { code = "optional_type", source = "local function f(? integer)\nend", y = 1, x = 18, says = "`? T` is not in the grammar",
    fix = "write `name?: T`" },
  { code = "readonly_field", source = "local record R\n  readonly f: integer\nend", y = 2, x = 3,
    says = "`readonly` is not in the grammar", fix = "delete `readonly`: write `f: T`" },
  { code = "tuple_type", source = "local x: {A, B}", y = 1, x = 12, says = "a tuple type `{A, B}`", fix = "`{A | B}` for an array of either" },
  { code = "bare_function_type", source = "local x: function", y = 1, x = 18, says = "a bare `function` is not a type", fix = "write the signature: `function(x: T): U`" },
  { code = "metamethod", source = "local record R\n  metamethod __close: function(R)\nend", y = 2, x = 3,
    says = "`metamethod` is not in the grammar", fix = "write the field without it" },
  { code = "several_supers", source = "local record R is A, B\nend", y = 1, x = 20, says = "a record implements one interface", fix = "write one interface after `is`" },
  { code = "generic_function_literal", source = "local x = function<T>(a: T) end", y = 1, x = 19,
    says = "a function literal takes no type parameters", fix = "`local function f<T>(...)`" },
  { code = "bad_attribute", source = "local d <foo> = 1", y = 1, x = 10, says = "`<foo>` is not an attribute", fix = "`<const>`" },
  { code = "if_needs_else", source = "local x = if a then b end", y = 1, x = 23, says = "an `if` expression has no `else`", fix = "write `else <value>`" },
  { code = "close_repeated", source = "local a <close>, b <close> = nil, nil", y = 1, x = 18, says = "`b` is a second `<close>` local", fix = "statement of its own" },
  { code = "close_repeated", source = "local a, b <close>, c <close> = nil, nil, nil", y = 1, x = 21, says = "`c` is a second `<close>` local", fix = "statement of its own" },
  { code = "method_needs_self", source = "local class C\n  function m(a) end\nend", y = 2, x = 13, says = "first parameter of a method is `self`", fix = "`function m(self, ...)`" },
  { code = "too_deep", source = "local x = " .. ("("):rep(250) .. "1", y = 1, x = 210, says = "more than 200 levels of nesting", fix = "move an inner block into a function" },
  { code = "label_or_goto", source = "goto done", y = 1, x = 1, says = "`goto done` is not in the grammar", fix = "write `continue`" },
  { code = "semicolon", source = "t = { 1; 2 }", y = 1, x = 8, says = "`;` separates the items of a table", fix = "write `,`" },
  { code = "label_or_goto", source = "goto = 1", y = 1, x = 1, says = "`goto` is not in the grammar", fix = "write `continue`" },
}

local function first_error(case: Case): Parser.Error
  local parsed = parse(case.source, if case.decl == true then "decl" else "tl" end)
  local e = parsed.errors[1]
  assert(e ~= nil, "no error for " .. case.source)
  assert(#parsed.errors == (case.count or 1), tostring(#parsed.errors) .. " errors for " .. case.source .. ", the first " .. e.code .. ": " .. e.msg)
  return e
end

local function test_each_refusal_has_its_code_its_place_and_its_fix()
  for _, case in ipairs(CASES) do
    local e = first_error(case)
    local what = case.code .. " for " .. case.source
    assert(tostring(e.code) == case.code, what .. ": got " .. e.code .. ": " .. e.msg)
    assert(e.y == case.y and e.x == case.x, what .. ": at " .. tostring(e.y) .. ":" .. tostring(e.x) .. ", not " .. tostring(case.y) .. ":" .. tostring(case.x))
    assert(e.msg:find(case.says, 1, true), what .. ": message " .. e.msg)
    assert(e.fix:find(case.fix, 1, true), what .. ": fix " .. e.fix)
    assert(e.filename == "t.tl")
  end
end

--- An `if` expression that has its `end` is not blamed for the error after it, however the `end` is indented.
local function test_an_if_expression_with_its_end_keeps_the_error_after_it()
  local parsed = parse("local function f(c: boolean): integer\n  return\n    if c then 1\n    else 2\n  end\n  print(\"after\")\nend\n", "tl")
  local e = assert(parsed.errors[1])
  assert(tostring(e.code) == "statement_after_return", e.msg)
end

local function test_an_if_expression_with_no_else_is_not_told_of_an_else_value()
  local parsed = parse("local function f(c: boolean)\n  local x = if c then 1\n  local y = 2\nend", "tl")
  for _, e in ipairs(parsed.errors) do
    assert(not tostring(e.msg):find("`else` value", 1, true), e.msg)
  end
end

local function test_an_else_value_with_its_end_on_a_later_line_parses()
  local parsed = parse("local function f(c: boolean): integer\n  return if c then 1\n    else 2\n  end\nend\n", "tl")
  assert(#parsed.errors == 0, "unexpected error")
end

local function test_a_one_line_if_expression_with_its_end_parses()
  local parsed = parse("local function f(c: boolean): string\n  local x = if c then \"a\" else \"b\" end\n  return print(\"a\" .. if c then x else \"y\" end .. \"z\")\nend\n", "tl")
  assert(#parsed.errors == 0, "unexpected error")
end

local function test_every_code_of_the_parser_has_a_case()
  local covered: mut {string: boolean} = {}
  for _, case in ipairs(CASES) do
    covered[case.code] = true
  end
  local lexer: mut {string: boolean} = {}
  for _, code in ipairs(Lexer.codes) do
    lexer[code] = true
  end
  -- A code the build emits for the parser, whose cases are its own: `template_refused` is a template the lowering of a
  -- module refused before the checker ([`internal.build.template_lower`]), tested in internal/build/template_lower_test.tl.
  local lowered: {string: boolean} = { template_refused = true }
  for _, code in ipairs(Parser.codes) do
    assert(covered[code] == true or lexer[code] == true or lowered[code] == true, "no case for " .. code)
  end
end

--- The old Teal forms each get the one finding that names their fix, and the field named `readonly` is still a field.
local function test_old_teal_forms_get_one_finding_and_a_field_named_readonly_is_none()
  local function codes_of(source: string): string
    local found: mut {string} = {}
    for i, e in ipairs(parse(source, "tl").errors) do
      found[i] = e.code
    end
    return table.concat(found, " ")
  end
  for _, source in ipairs({ "local record R\n  readonly: boolean\nend", "local record R\n  readonly?: boolean\nend",
      "local record R\n  mut readonly: boolean\nend" }) do
    assert(codes_of(source) == "", codes_of(source) .. " in\n" .. source)
  end
  -- `readonly` alone on its line is a field missing its type, not the old form.
  assert(codes_of("local record R\n  readonly\n  f: integer\nend") ~= "readonly_field")
  assert(codes_of("local record R\n  readonly mut f: {integer}\nend") == "readonly_field")
  assert(codes_of("local class C\n  readonly f: integer\nend") == "readonly_field")
  -- The parameters after an old form parse as they are.
  assert(codes_of("local function f(? integer, b: string)\nend") == "optional_type")
  assert(codes_of("local function f(a: string, b: integer...)\nend") == "variadic_type")
  assert(codes_of("local function f(? integer...)\nend") == "optional_type")
end

local function test_the_parser_goes_on_past_an_error_to_the_next_statement()
  local parsed = parse("local x = = 1\nlocal y = 2\nlocal z: T | nil\nlocal w = 3", "tl")
  local codes: mut {string} = {}
  for i, e in ipairs(parsed.errors) do
    codes[i] = e.code
  end
  assert(table.concat(codes, " ") == "expected_expression nil_union", table.concat(codes, " "))
  local parts: mut {string} = {}
  for i, stat in ipairs(parsed.chunk.body.stats) do
    parts[i] = Dump.dump(stat)
  end
  assert(table.concat(parts, " ") ==
      "(Local \"local\" [(Binding \"x\")] _ [(Error)]) (Error) (Local \"local\" [(Binding \"y\")] _ [(Integer 2)]) " ..
      "(Local \"local\" [(Binding \"z\")] [(TypeUnion [(TypeName [\"T\"]) (TypeNil)])]) (Local \"local\" [(Binding \"w\")] _ [(Integer 3)])",
    table.concat(parts, " "))
end

--- The codes of the errors of `source`, space apart, and its statements as text.
local function outcome(source: string): string, string
  local parsed = parse(source, "tl")
  local codes: mut {string} = {}
  for i, e in ipairs(parsed.errors) do
    codes[i] = e.code
  end
  local parts: mut {string} = {}
  for i, stat in ipairs(parsed.chunk.body.stats) do
    parts[i] = Dump.dump(stat)
  end
  return table.concat(codes, " "), table.concat(parts, " ")
end

local function test_a_missing_end_names_the_construct_it_closes_and_its_line()
  local parsed = parse("local function f()\n  while x do\n    y()\n  end\n", "tl")
  local e = parsed.errors[1]
  assert(e ~= nil and #parsed.errors == 1 and e.code == "unclosed")
  assert(e.msg:find("function `f` on line 1", 1, true), e.msg)
  assert(e.y == 5 and e.x == 1, "at the end of the file")
end

local function test_a_missing_colon_in_a_field_still_reads_its_type()
  local codes, trees = outcome("local record R\n  a: integer\n  b integer\n  c: string\nend\nlocal x = 1")
  assert(codes == "expected_token", codes)
  assert(trees:find("(FieldDecl (Binding \"b\") _ _ (TypeName [\"integer\"]))", 1, true), trees)
  assert(trees:find("(FieldDecl (Binding \"c\")", 1, true) and trees:find("(Local \"local\" [(Binding \"x\")]", 1, true), trees)
end

local function test_a_missing_closer_leaves_the_next_statement_alone()
  local codes, trees = outcome("foo(1,\nlocal y = 2")
  assert(codes == "expected_expression", codes)
  assert(trees == "(CallStat (Call (Name \"foo\") [(Integer 1) (Error)])) (Local \"local\" [(Binding \"y\")] _ [(Integer 2)])", trees)
end

local function test_junk_is_skipped_to_the_next_statement_as_one_error()
  local codes, trees = outcome("while x do\n  ) ) )\n  y = 1\nend\nlocal v = 1")
  assert(codes == "unexpected_token", codes)
  assert(trees:find("(Block [(Error) (Assign [(Name \"y\")] [(Integer 1)])])", 1, true), trees)
end

local function test_the_errors_of_the_lexer_and_the_parser_come_in_source_order_and_a_lexical_error_is_reported_once()
  local source = "local a = @\nlocal b = 'c\nlocal c = 3 +\nlocal d = 4"
  local parsed = parse(source, "tl")
  local codes: mut {string} = {}
  for i, e in ipairs(parsed.errors) do
    codes[i] = e.code
  end
  assert(table.concat(codes, " ") == "stray_byte unterminated_string expected_expression", table.concat(codes, " "))
  local expected = parsed.chunk.body.stats[4]
  assert(expected ~= nil and expected.kind == "Local", "the statement after the errors is intact")
end

local function test_input_nested_past_the_limit_is_refused_not_overflowed()
  local depth = 300
  local sources: {string} = {
    "local x = " .. ("("):rep(depth) .. "1" .. (")"):rep(depth),
    ("do "):rep(depth) .. ("end "):rep(depth),
    "local x: " .. ("{"):rep(depth) .. "A" .. ("}"):rep(depth),
    "local x = " .. ("- "):rep(depth) .. "1",
    "local x = a" .. (" .. a"):rep(depth),
    "local x = " .. ("f("):rep(depth) .. (")"):rep(depth),
    "local x = " .. ("{"):rep(depth) .. ("}"):rep(depth),
    ("if a then "):rep(depth) .. ("end "):rep(depth),
  }
  for i, source in ipairs(sources) do
    local parsed = parse(source, "tl")
    local first = parsed.errors[1]
    assert(first ~= nil and first.code == "too_deep", "source " .. tostring(i) .. " is refused")
    assert(#parsed.errors == 1, "source " .. tostring(i) .. ": " .. tostring(#parsed.errors) .. " errors, the rest is not reported")
  end
  local ok = parse("local x = " .. ("("):rep(150) .. "1" .. (")"):rep(150), "tl")
  assert(#ok.errors == 0, "150 levels are fine")
end

--- A fix that is a respelling, which moves no token, or the `end` of an `if` expression, is carried as an edit: the text
--- with it written in parses. Where another fix would move a token, the error carries none.
local function test_an_error_whose_fix_is_an_edit_carries_it()
  local cases: {{string}} = {
    { "local x = if c then 1 else 2\nlocal y = 1", "local x = if c then 1 else 2 end\nlocal y = 1" },
    { "local x = if c then 1 else 2", "local x = if c then 1 else 2 end" },
    { "f(if c then 1 else g(2), 3)", "f(if c then 1 else g(2) end, 3)" },
    { "f(if c then 1 else 2)", "f(if c then 1 else 2 end)" },
    { "local t = { a = if c then 1 else 2 }", "local t = { a = if c then 1 else 2 end }" },
    { "local t = u[if c then 1 else 2]", "local t = u[if c then 1 else 2 end]" },
    { "local x = f(g([[\\A[^/]]]))\nlocal y = 1", "local x = f(g([=[\\A[^/]]=]))\nlocal y = 1" },
    { "local x = [[\n a[b]]]\nlocal y = 1", "local x = [=[\n a[b]]=]\nlocal y = 1" },
    { "local x = [[a]] ]" },
    { "print(t[[[key]]])" },
    { "local x = [[a[b]] ]" },
    { "local function f()\n  local x = if c then 1 else 2\nend\nlocal y = 1", "local function f()\n  local x = if c then 1 else 2 end\nend\nlocal y = 1" },
    { "local function f(): integer\n  return if c then 1 else 2 -- two\nend\nlocal y = 1",
      "local function f(): integer\n  return if c then 1 else 2 end -- two\nend\nlocal y = 1" },
    -- what follows is no end of a value, or the value is missing
    { "f(if c then 1 else 2 3)" },
    { "f(if c then 1 else)" },
    { "f(if c then 1)" },
    { "local x: T | nil = 1", "local x: T?      = 1" },
    { "local x: T? | nil", "local x: T?      " },
    { "local x: {string: A.B|nil}", "local x: {string: A.B?   }" },
    { "local x: {A<B | nil>}", "local x: {A<B?     >}" },
    { "local x: T??", "local x: T? " },
    { "local t = { 1; 2, 3; }", "local t = { 1, 2, 3, }" },
    { "local f = function(a: integer,) end", "local f = function(a: integer ) end" },
    { "global x = 1", "local  x = 1" },
    { "local x = a != b and c!= d", "local x = a ~= b and c~= d" },
    { "local x: functional | nil", "local x: functional?     " },
    { "local x: nil | T" },
    { "local x: A | B | nil" },
    { "local x: T\n  | nil" },
    { "local x: (function(): T) | nil", "local x: (function(): T)?     " },
    { "local x = a ! = b" },
    { "local v = f<integer>(2, function(k: string) end)", "local v = f         (2, function(k: string) end)" },
    { "local v = 1 + f<{string}>(2).x", "local v = 1 + f          (2).x" },
    { "local v = f<\ninteger>(2)" },
    { "local class C\n  function m(self: C, a: A) end\nend", "local class C\n  function m(self   , a: A) end\nend" },
    { "local class C\n  function m(a: A) end\nend" },
    { "local type X = record\n  a: A\nend", "local record X       \n  a: A\nend" },
    { "local type X<T> = interface\n  a: T\nend", "local interface X<T>       \n  a: T\nend" },
    { "local type X = enum\n  'a'\nend", "local enum X       \n  'a'\nend" },
    { "local type X =\n  record\nend" },
    { "local a: A, b: B = f()" },
    -- values compared, whose text is no type
    { "local ok = id < n > (2)" },
    { "local ok = limit < count + 1 > (top)" },
    { "local ok = id < m.n > (2)" },
    { "local ok = id < LIMIT > (2)" },
    { "local ok = id < m.Max > (2)" },
  }
  for _, case in ipairs(cases) do
    local source, want = assert(case[1]), case[2]
    local errors = Parser.parse(Lexer.lex(source, "t.tl"), "t.tl", "tl").errors
    assert(#errors > 0, source .. " parses")
    local text = source
    local whole = true
    for _, e in ipairs(errors) do
      local repair = e.repair
      if repair == nil then
        whole = false
      else
        text = text:sub(1, repair.offset - 1) .. repair.text .. text:sub(repair.offset + repair.length)
      end
    end
    assert(whole == (want ~= nil), source .. ": " .. text)
    if want ~= nil then
      assert(text == want, source .. ": " .. text)
      assert(#Parser.parse(Lexer.lex(text, "t.tl"), "t.tl", "tl").errors == 0, text .. " does not parse")
    end
  end
end

--- The form to write for a union with `nil` is one the grammar takes, whatever `?` its type has already.
local function test_a_nil_union_of_an_optional_type_is_told_to_write_one_mark()
  local errors = Parser.parse(Lexer.lex("local x: T?? | nil", "t.tl"), "t.tl", "tl").errors
  assert(#errors == 2 and assert(errors[2]).code == "nil_union" and assert(errors[2]).fix == "write `T?`", assert(errors[2]).fix)
end

--- Each name of a `local` typed where it stands is one error, which writes the types after the names, and the values are read.
local function test_a_local_that_types_each_name_is_one_error_with_the_form_to_write()
  local cases: {{string}} = {
    { "local a: string?, b: string? = (\"x\"):match(\"(.)(.)\")", "local a, b: string?, string?" },
    { "local a: A, b: {string: B}, c: C = f(function() end)", "local a, b, c: A, {string: B}, C" },
    { "local a, b: A, B, c: C", "local a, b, c: A, B, C" },
    { "local a <const>: A, b: B = 1, 2", "local a <const>, b: A, B" },
    { "local a <const>: A, b <const>: B = 1, 2", "local a <const>, b <const>: A, B" },
  }
  for _, source in ipairs({ "local c: integer, d: string, e = 1", "local n: integer, o: = 1", "local r: integer | nil, s: string = 1",
      "local h: function(integer): string, i: integer = tostring, 1" }) do
    local errors = parse(source, "tl").errors
    local general = false
    for _, e in ipairs(errors) do
      general = general or e.fix == "write a type for each name, after the last name: `local a, b: A, B`"
    end
    assert(general, source)
  end
  for _, case in ipairs(cases) do
    local source, want = assert(case[1]), assert(case[2])
    local errors = Parser.parse(Lexer.lex(source .. "\nprint(a)", "t.tl"), "t.tl", "tl").errors
    local first = assert(errors[1], source)
    assert(#errors == 1 and first.code == "unexpected_token", source .. ": " .. tostring(#errors))
    assert(first.fix == "write `" .. want .. "`", first.fix)
    assert(#Parser.parse(Lexer.lex(want, "t.tl"), "t.tl", "tl").errors == 0, want .. " does not parse")
  end
end

--- A function in a class with no `self` may be a constructor, whose place is after the class.
local function test_a_function_of_a_class_with_no_receiver_is_told_where_a_constructor_stands()
  local function fix(source: string): string
    local errors = Parser.parse(Lexer.lex(source, "t.tl"), "t.tl", "tl").errors
    assert(#errors == 1, source)
    return assert(errors[1]).fix
  end
  local made = fix("local class C\n  function new(name: string): C\n    return C{ name = name }\n  end\nend")
  assert(made == "write `function new(self, ...)`; a function with no receiver, such as one that makes a `C`, is declared " ..
      "after the class: `function C.new(...)`", made)
  local typed = fix("local class C\n  function name(self: C): string\n    return self.n\n  end\nend")
  assert(typed == "write `function name(self, ...)`", typed)
  -- a function of a nested class has no such statement
  local nested = fix("local record M\n  class C\n    function new(name: string): C\n    end\n  end\nend")
  assert(nested == "write `function new(self, ...)`", nested)
end

--- `!=` is one error, however it is spaced, and what follows it is read.
local function test_a_not_equal_of_c_is_one_error()
  for _, source in ipairs({ "if a != b then f() end", "return x == 1 or y ! = 2", "local z = -a != b + 1", "f() != 3",
      "do f() != 3 end" }) do
    local errors = Parser.parse(Lexer.lex(source, "t.tl"), "t.tl", "tl").errors
    assert(#errors == 1 and assert(errors[1]).code == "stray_byte", source .. ": " .. tostring(#errors))
  end
end

local function test_a_declaration_file_holds_only_what_the_draft_lists()
  local good: {string} = {
    "local x = require(\"m\")\nlocal type t = require(\"n\")\nlocal record R\nend\nreturn R",
    "global assert <const> = Library.assert\nglobal record io\nend\ndo\n  local enum E \"a\" end\nend",
  }
  for _, source in ipairs(good) do
    assert(#parse(source, "decl").errors == 0, source)
  end
  local bad: {string} = {
    "local x = 1", "local x, y = require(\"m\")", "local x: T = require(\"m\")", "return 1", "return a, b",
    "do\n  return R\nend", "x = 1", "f()", "if x then end",
  }
  for _, source in ipairs(bad) do
    local e = parse(source, "decl").errors[1]
    assert(e ~= nil and e.code == "statement_in_declaration", "refused: " .. source)
  end
  assert(#parse("local x = 1\nreturn x", "tl").errors == 0, "a program may")
  local body = parse("global f <const> = function() end", "decl")
  local refusal = body.errors[1]
  assert(refusal ~= nil and refusal.code == "body_in_declaration", "no body in a declaration file")
end
