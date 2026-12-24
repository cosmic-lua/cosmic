--- [`internal.build.fix.layout`] over tiny sources: the spacing of a line from the roles of its tokens, checked against
--- the text the previous formatter wrote for the same construct. Every case goes through
--- [`internal.build.fix.layout_check`], which also holds it to the properties of any source: no token, comment or node
--- changes, no break moves, and laying out what is laid out changes nothing. The lines, blocks and comments are
--- [`internal.build.fix.layout_blocks_test`]'s, the lines that continue a statement [`internal.build.fix.continuation_test`]'s, and
--- the properties over many spoilt sources [`internal.build.fix.layout_property_test`]'s.
local Check = require("internal.build.fix.layout_check")
local Layout = require("internal.build.fix.layout")
local Test = require("cosmic.test")

Test.policy{}

local lays = Check.lays

local function test_a_const_attribute_hugs_its_angle_brackets()
  lays("local x <const> = 5\n", "local x <const> = 5\n")
  lays("local    x    <const>    =    5\n", "local x <const> = 5\n")
  lays("local x < const > = 5\n", "local x <const> = 5\n")
end

local function test_an_attribute_comes_before_the_annotation()
  lays("local y < close > : integer = 6\n", "local y <close>: integer = 6\n")
  lays("local a < const > ,b<close>:integer, string=1,\"x\"\n",
    "local a <const>, b <close>: integer, string = 1, \"x\"\n")
end

local function test_operators_and_separators_are_spaced_from_the_roles()
  lays("local s = x+1 ..  \"a\"\n", "local s = x + 1 .. \"a\"\n")
  lays("local z:integer=7\n", "local z: integer = 7\n")
  lays("local t = {1,2 ,  3}\n", "local t = { 1, 2, 3 }\n")
  lays("print( x )\n", "print(x)\n")
  lays("a,b = b ,a\n", "a, b = b, a\n")
  lays("x = a<b and c>=d or e~=f\n", "x = a < b and c >= d or e ~= f\n")
end

local function test_unary_operators_hug_their_operand_but_not()
  lays("local a = -x + not y + #z + ~w\n", "local a = -x + not y + #z + ~w\n")
  lays("local a = - x+ not   y+# z\n", "local a = -x + not y + #z\n")
  lays("x = - -y\n", "x = - -y\n")
  lays("x = a - -b\n", "x = a - -b\n")
  lays("x = - not a\n", "x = -not a\n")
  lays("x = -(a + b) * #(t)\n", "x = -(a + b) * #(t)\n")
end

local function test_a_minus_before_a_minus_keeps_its_space_so_that_no_comment_opens()
  lays("x = - - y\n", "x = - -y\n")
  lays("x = a--b\n", "x = a --b\n")
  lays("x = a - - -b\n", "x = a - - -b\n")
  lays("x = a-- -b\n", "x = a -- -b\n")
end

local function test_other_unary_operators_hug_each_other_unless_they_would_join()
  lays("x = ~ ~a\n", "x = ~~a\n")
  lays("x = # #t\n", "x = ##t\n")
  lays("x = - not a\n", "x = -not a\n")
  lays("x = not - a\n", "x = not -a\n")
  lays("x = not not a\n", "x = not not a\n")
end

local function test_a_table_argument_is_spaced_from_the_function_it_is_passed_to()
  lays("x.y:z {}\n", "x.y:z{}\n")
  lays("f {1}\n", "f{ 1 }\n")
  lays("f  { a = 1 }\n", "f{ a = 1 }\n")
  lays("Test.policy {\n  a = 1,\n}\n", "Test.policy{\n  a = 1,\n}\n")
  lays("local app = Web.app{ routes = { Web.get(\"/\", h) }, mw = Web.log{ q = true } }\n",
    "local app = Web.app{ routes = { Web.get(\"/\", h) }, mw = Web.log{ q = true } }\n")
end

local function test_table_literal_keys_and_brace_gaps()
  lays("local t = { a = 1, [\"b\"] = 2, 3 }\n", "local t = { a = 1, [\"b\"] = 2, 3 }\n")
  lays("local t = {a = 1, 2}\n", "local t = { a = 1, 2 }\n")
  lays("local t = { [ \"b\" ]=2 }\n", "local t = { [\"b\"] = 2 }\n")
  lays("local t = {  }\n", "local t = {}\n")
  lays("local t = {{},{ }}\n", "local t = { {}, {} }\n")
  lays("f({1}, {})\n", "f({ 1 }, {})\n")
  lays("t = { -- c\n}\n", "t = { -- c\n}\n")
  lays("t = { 1, 2, }\n", "t = { 1, 2 }\n")
end

local function test_a_key_or_index_that_begins_with_a_long_string_stands_off_its_brackets()
  lays("x = t[ [[a]] ]\n", "x = t[ [[a]] ]\n")
  lays("x = {[ [=[a]=] ] = 1}\n", "x = { [ [=[a]=] ] = 1 }\n")
  lays("x = t[ \"a\" ]\n", "x = t[\"a\"]\n")
end

local function test_calls_indexes_and_methods_are_closed_up()
  lays("local r = t:m(1, 2) + t.k + t[\"k\"] + f()\n", "local r = t:m(1, 2) + t.k + t[\"k\"] + f()\n")
  lays("local r = t : m ( 1 ) . k [ 2 ] ( 3 )\n", "local r = t:m(1).k[2](3)\n")
  lays("return (f)(x), (a)\n", "return (f)(x), (a)\n")
  lays("f(g(h( 1, 2 ), ...))\n", "f(g(h(1, 2), ...))\n")
end

local function test_a_types_own_spacing_is_kept()
  lays("local v = t as {string: any}\n", "local v = t as {string: any}\n")
  lays("local w = t as {string:any}\n", "local w = t as {string:any}\n")
  lays("local w = t as {  string :  any }\n", "local w = t as {  string :  any }\n")
  lays("local m: metatable<R<K>> = {}\n", "local m: metatable<R<K>> = {}\n")
  lays("local a:  {string}|nil2\n", "local a: {string}|nil2\n")
end

local function test_a_parenthesized_type_keeps_its_parentheses_in_the_type()
  lays("local y = x as (T | U)\n", "local y = x as (T | U)\n")
  lays("local y = x   is  ( T )\n", "local y = x is ( T )\n")
  lays("local b:(integer)=1\n", "local b: (integer) = 1\n")
  lays("local type A=((T | U))\n", "local type A = ((T | U))\n")
  lays("f(x as T)\n", "f(x as T)\n")
end

local function test_a_shift_is_a_binary_operator_and_not_the_close_of_type_arguments()
  lays("x = a>>b\n", "x = a >> b\n")
  lays("x = a as integer\n", "x = a as integer\n")
end

local function test_function_signatures()
  lays("local function f(a:integer,b?:string,...:any)  :  integer, string return a, b end\n",
    "local function f(a: integer, b?: string, ...: any): integer, string return a, b end\n")
  lays("local M = {}\nfunction M.go(self: any) end\n", "local M = {}\nfunction M.go(self: any) end\n")
  lays("local function k<T,U>(t:T):T return t end\n", "local function k<T,U>(t: T): T return t end\n")
  lays("local type Input<P,Q,B> = Types.Input<P,Q,B>\n", "local type Input<P,Q,B> = Types.Input<P,Q,B>\n")
  lays("local type L< X , Y > = {X}\n", "local type L< X , Y > = {X}\n")
  lays("local f = function( a , b ) return a end\n", "local f = function(a, b) return a end\n")
  lays("g(function ( v ) return v end)\n", "g(function(v) return v end)\n")
end

local function test_loops_and_blocks_on_a_line()
  lays("for   i=1,10 ,2 do print(i) end\n", "for i = 1, 10, 2 do\n  print(i)\nend\n")
  lays("for k,v in pairs( t ) do print(k) end\n", "for k, v in pairs(t) do\n  print(k)\nend\n")
  lays("while a>0 do a = a-1 end\n", "while a > 0 do a = a - 1 end\n")
  lays("repeat a = 1 until a>0\n", "repeat a = 1 until a > 0\n")
  lays("do local q = 1 end\n", "do local q = 1 end\n")
  lays("if x then return 1 else return(2) end\n", "if x then return 1 else return (2) end\n")
end

local function test_a_type_alias_and_a_type_bound_require()
  lays("local type T=a.b\n", "local type T = a.b\n")
  lays("local type L<X> =  {X}\n", "local type L<X> = {X}\n")
  lays("local type c = require( \"internal.build.compiler\" )\n", "local type c = require(\"internal.build.compiler\")\n")
end

local function test_the_constructs_the_old_formatter_did_not_have()
  lays("local v = if a  then b  elseif c then d else e end\n", "local v = if a then b elseif c then d else e end\n")
  lays("local v = f(if a then 1 else -1 end)\n", "local v = f(if a then 1 else -1 end)\n")
  lays("match f(x)do\n|(A|B)v then print(v)\n|  _  then print(1) end\n",
    "match f(x) do\n| (A|B) v then print(v)\n| _ then print(1) end\n")
  lays("local b = x   is   string and y is {string}\n", "local b = x is string and y is {string}\n")
  lays("while a do continue end\n", "while a do continue end\n")
  -- A record's body is the author's, as the previous formatter left it.
  local record = "local record R\n  mut items:{string}\n  name ?:string\n  [\"a b\"]?:  T\nend\n"
  lays(record, record)
  lays("local class C\n  function get( self ):integer return 1 end\nend\n",
    "local class C\n  function get(self): integer return 1 end\nend\n")
  lays("local function g(...:string): (integer, string)  return 1, \"\" end\n",
    "local function g(...: string): (integer, string) return 1, \"\" end\n")
end

local function test_a_comment_keeps_its_line_and_a_trailing_one_follows_one_space_after_the_code()
  lays("x=1   -- why\n", "x = 1 -- why\n")
  lays("-- a\nx=1\n--b\n", "-- a\nx = 1\n--b\n")
  lays("f(a,\n b) -- t\n", "f(a,\n  b) -- t\n")
  lays("-- only", "-- only\n")
end

local function test_line_endings_become_breaks_and_blank_runs_become_one_blank_line()
  lays("a=1\r\nb=2\r\n\r\n\r\n\r\nc=3\n", "a = 1\nb = 2\n\nc = 3\n")
  lays("a=1\rb=2\n\rc=3", "a = 1\nb = 2\nc = 3\n")
  lays("\n\n\nx=1\n\n\n", "x = 1\n")
  lays("#!/bin/cosmic -x\n\n\nx=1", "#!/bin/cosmic -x\n\nx = 1\n")
  lays("#!/bin/cosmic\nx=1", "#!/bin/cosmic\nx = 1\n")
  lays("", "")
  lays("\n", "")
end

local function test_a_long_string_keeps_its_bytes()
  lays("x = [[a\r\n  b]]  ..  'c\\\r\nd'\n", "x = [[a\r\n  b]] .. 'c\\\r\nd'\n")
end

local function test_a_source_with_an_error_is_refused_in_the_parsers_words()
  local got, why = Layout.of("x = = 1\n", "bad.tl")
  assert(got == nil and why:find("^bad.tl:1:5: ") ~= nil, why)
  local table_one = Layout.of("x = { 1; 2 }\n", "bad.tl")
  assert(table_one == nil)
end

--- The `!` of `e!` closes on `e`, and what follows it is spaced as after a call.
local function test_a_must_closes_on_its_value()
  lays("x = f() !\n", "x = f()!\n")
  lays("x = f()!:g() .. t[1]!\n", "x = f()!:g() .. t[1]!\n")
  lays("print(a, f()!)\n", "print(a, f()!)\n")
end

--- A `;` that ends a statement is deleted, and a statement after one on its line begins a line.
local function test_a_statements_semicolon_is_deleted()
  lays("x = 1;\n", "x = 1\n")
  lays("x = 1; y = 2;; -- c\nif x then f(); end;\n", "x = 1\ny = 2 -- c\nif x then f() end\n")
  -- One before a `(` stays: Lua could read a call of the value before it.
  lays("local f = g;\n(f)(1)\n", "local f = g;\n(f)(1)\n")
  lays("f(1);; -- c\n(f)(1);\n", "f(1); -- c\n(f)(1)\n")
  lays("local n = g;\n(f)(n); (f)(2)\n", "local n = g;\n(f)(n);\n(f)(2)\n")
  lays("local n = 1; (f)(n) -- checked: cast_refused\n", "local n = 1; (f)(n) -- checked: cast_refused\n")
  -- The break before a deleted `;` moves to the token after it, and a comment before it lines up with that token.
  lays("-- c\n;return\n", "-- c\nreturn\n")
  lays("do\n  x = 1\n  -- c\n  ;y = 2\nend\n", "do\n  x = 1\n  -- c\n  y = 2\nend\n")
  lays("x = 1\n\n;y = 2\n", "x = 1\n\ny = 2\n")
  lays("-- c\n;\nreturn\n", "-- c\nreturn\n")
  -- A blank line before any `;` of a run is kept, whether the run ends its line or not.
  lays("x = 1\n;\n\n;y = 2\n", "x = 1\n\ny = 2\n")
  lays("x = 1\n\n;\n;y = 2\n", "x = 1\n\ny = 2\n")
  lays("x = 1\n\n;\ny = 2\n", "x = 1\n\ny = 2\n")
  lays("x = 1\n;\n\n;\ny = 2\n", "x = 1\n\ny = 2\n")
  -- A comment after a deleted `;` takes the line the `;` began, at the `;`'s column: it lines up with the statement
  -- after it where the `;` did.
  lays("x = 1\n; -- c\ny = 2\n", "x = 1\n-- c\ny = 2\n")
  lays("do\n  x = 1\n  ; -- c\n  y = 2\nend\n", "do\n  x = 1\n  -- c\n  y = 2\nend\n")
  -- or where the comment did; a run's comments each take a line; before `end` the comment keeps the block's column
  lays("do\n  x = 1\n; -- c\n  y = 2\nend\n", "do\n  x = 1\n  -- c\n  y = 2\nend\n")
  lays("x = 1\n; -- a\n; -- b\ny = 2\n", "x = 1\n-- a\n-- b\ny = 2\n")
  lays("do\n  x = 1\n  ; -- c\nend\n", "do\n  x = 1\n  -- c\nend\n")
end

--- A `;` that begins its line keeps the comments before its line's end from the doc comment of a declaration after it,
--- so it stays where deleting it would join them to one.
local function test_a_deleted_semicolon_joins_no_comment_to_a_doc_comment()
  lays("x = 1\n; -- c\nlocal y = 2\n", "x = 1\n; -- c\nlocal y = 2\n")
  lays("x = 1\n-- c\n;local y = 2\n", "x = 1\n-- c\n;\nlocal y = 2\n")
  lays("x = 1\n-- c\n;;\nlocal function f() end\n", "x = 1\n-- c\n;;\nlocal function f() end\n")
  lays("x = 1\n; -- a\n-- b\nlocal y = 2\n", "x = 1\n; -- a\n-- b\nlocal y = 2\n")
  lays("do\n  x = 1\n  ; -- c\n  local y = 2\nend\n", "do\n  x = 1\n  ; -- c\n  local y = 2\nend\n")
  -- A comment after the `;`'s line is the declaration's doc comment already, and stays one.
  lays("x = 1\n;\n-- c\nlocal y = 2\n", "x = 1\n-- c\nlocal y = 2\n")
  -- At the start of the file too; and only the `;` that parts them stays.
  lays("; -- c\nlocal y = 2\n", "; -- c\nlocal y = 2\n")
  lays("x = 1\n;\n; -- c\nlocal y = 2\n", "x = 1\n; -- c\nlocal y = 2\n")
  -- A comment at the end of a line of code is no doc comment.
  lays("x = 1 -- a\n;\nlocal y = 2\n", "x = 1 -- a\nlocal y = 2\n")
  -- A blank line parts them already.
  lays("x = 1\n; -- c\n\nlocal y = 2\n", "x = 1\n-- c\n\nlocal y = 2\n")
  -- Before a statement that is no declaration, nothing is a doc comment.
  lays("x = 1\n; -- c\ny = 2\n", "x = 1\n-- c\ny = 2\n")
end

--- The previous formatter wrote a record, interface or enum body as the author did, and authors align the columns of
--- an enum's values and a record's fields ([`lang/stdlib.d.tl`]'s `OpenMode`). Collapsing the padding would rewrite
--- every such declaration.
local function test_the_body_of_an_enum_or_a_record_keeps_its_alignment()
  local grid = 'local enum OpenMode\n   "r"   "w"   "a"\n  "rb"  "wb"  "ab"\n "*r"  "*w"  "*a"\nend\n'
  lays(grid, grid)
  local fields = "local record R\n  name:    string\n  count:   integer\n  run:     function(): integer\nend\n"
  lays(fields, fields)
  local face = "local interface I\n  a:   integer\n  bb:  string\nend\n"
  lays(face, face)
  -- Around the body the layout is the layout's.
  lays('local   enum   E\n  "a"    "b"\nend\n', 'local enum E\n  "a"    "b"\nend\n')
  lays("local record  R\n    n:    integer\nend\n", "local record R\n    n:    integer\nend\n")
end

local function test_a_comment_that_ends_a_line_of_a_kept_body_keeps_its_gap()
  local fields = "local record R\n  name:    string     -- the name\n  count:   integer    -- how many\nend -- r\n"
  lays(fields, fields)
  lays('local enum E\n  "a"   "b"   -- ab\n  "cc"  "d"    -- cd\nend\n', 'local enum E\n  "a"   "b"   -- ab\n  "cc"  "d"    -- cd\nend\n')
  -- Outside a body a comment is one space after its code.
  lays("local enum E   -- e\n  \"a\"\nend    -- f\n", "local enum E -- e\n  \"a\"\nend -- f\n")
end

local function test_a_body_kept_as_written_moves_with_its_declaration()
  lays('do\nlocal enum E\n   "a"   "b"\n  "cc"  "d"\nend\nend\n', 'do\n  local enum E\n     "a"   "b"\n    "cc"  "d"\n  end\nend\n')
end

--- A body left of its declaration cannot move as far left as it: its lines move together, as far as the leftmost can.
local function test_a_kept_body_moved_past_the_margin_keeps_the_offsets_of_its_lines()
  lays('        local enum E\n  "a"   "b"\n    "cc"  "d"\n        end\n', 'local enum E\n"a"   "b"\n  "cc"  "d"\nend\n')
  -- Its comments are lines of it, the last one too.
  lays("        local record R\n    a: integer\n  -- of b\n      b: integer\n     -- last\n        end\n",
    "local record R\n  a: integer\n-- of b\n    b: integer\n   -- last\nend\n")
  -- A comment that lines up with the `end` goes with it, and holds the body back no further.
  lays("        local record R\n          a: integer\n-- last\nend\n", "local record R\n  a: integer\n-- last\nend\n")
  -- The lines of a type that goes on over several move together too.
  lays("        local f: function(\n  a: integer,\n    b: integer\n  ) = g\n",
    "local f: function(\na: integer,\n  b: integer\n) = g\n")
  -- A comment among them is one of them.
  lays("        local f: function(\n  a: integer,\n    -- c\n  b: integer\n  ) = g\n",
    "local f: function(\na: integer,\n  -- c\nb: integer\n) = g\n")
  -- The token the type begins with is placed as code is, and holds back none of the lines after it.
  lays("    local f:\nfunction(\n      a: integer,\n      b: integer\n    ) = g\n",
    "local f:\n  function(\n  a: integer,\n  b: integer\n) = g\n")
end

local function test_a_comment_in_a_kept_body_and_a_nested_declaration_are_kept_too()
  local source = "local record R\n  -- the name\n  name:    string\n  enum  Mode\n    \"a\"   \"b\"\n  end\n  count:   integer\nend\n"
  lays(source, source)
end

local function test_a_record_with_code_in_its_body_is_laid_out_as_code()
  lays("local class C\n  function go(self, a:integer)\n      return a+1\n  end\nend\n",
    "local class C\n  function go(self, a: integer)\n    return a + 1\n  end\nend\n")
end
