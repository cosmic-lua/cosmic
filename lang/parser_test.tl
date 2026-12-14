--- The parser of the new checker's grammar ([`lang.parser`]): the tree each
--- construct makes, written as the text [`lang.ast_dump`] gives it, and the
--- places where the draft's lookahead rules decide. The refusals and the
--- recovery are in [`lang.parser_error_test`]. Every source here is also held
--- to [`lang.parser_cover`], which asks that its tree tile its tokens.
local Ast = require("lang.ast")
local Cover = require("lang.parser_cover")
local Dump = require("lang.ast_dump")
local Lexer = require("lang.lexer")
local Parser = require("lang.parser")

local record Case
  source: string
  want: string
end

--- The parse of `source`, which is held to the cover check.
local function parse(source: string, dialect?: Ast.Dialect): Parser.Parsed
  local parsed = Parser.parse(Lexer.lex(source, "t.tl"), "t.tl", dialect or "tl")
  local ok, why = Cover.check(source, parsed)
  assert(ok, why .. " in " .. source)
  return parsed
end

--- The parse of `source`, which has no error.
local function clean(source: string, dialect?: Ast.Dialect): Parser.Parsed
  local parsed = parse(source, dialect)
  local first = parsed.errors[1]
  assert(first == nil, "error " .. (first and first.code or "") .. ": " .. (first and first.msg or "") .. " in " .. source)
  return parsed
end

--- The statements of `source` as text, one after the other.
local function tree(source: string, dialect?: Ast.Dialect): string
  local stats = clean(source, dialect).chunk.body.stats
  local parts: mut {string} = {}
  for i, stat in ipairs(stats) do
    parts[i] = Dump.dump(stat)
  end
  return table.concat(parts, " ")
end

--- The first local of `source`, which is `local x ... = ...` and nothing else.
local function the_local(source: string): Ast.Local
  local stat = assert(clean(source).chunk.body.stats[1])
  assert((stat.kind == "Local"), "not a local: " .. source)
  return stat
end

local function same(got: string, want: string, source: string)
  assert(got == want, source .. "\n   got: " .. got .. "\n  want: " .. want)
end

-- statements
local STATEMENTS <const>: {Case} = {
  { source = "local a",
    want = "(Local \"local\" [(Binding \"a\")])" },
  { source = "local a, b <const>, c <close>: T, U = f()",
    want = "(Local \"local\" [(Binding \"a\") (Binding \"b\" \"const\") (Binding \"c\" \"close\")] [(TypeName [\"T\"]) (TypeName [\"U\"])] [(Call (Name \"f\"))])" },
  { source = "x, t.k, t[i] = 1, 2",
    want = "(Assign [(Name \"x\") (Field (Name \"t\") \"k\") (Index (Name \"t\") (Name \"i\"))] [(Integer 1) (Integer 2)])" },
  { source = "f(x)\nobj:m(y)",
    want = "(CallStat (Call (Name \"f\") [(Name \"x\")])) (CallStat (MethodCall (Name \"obj\") \"m\" [(Name \"y\")]))" },
  { source = "do local x = 1 end",
    want = "(Do (Block [(Local \"local\" [(Binding \"x\")] _ [(Integer 1)])]))" },
  { source = "while a < b do a = a + 1 end",
    want = "(While (Binary \"<\" (Name \"a\") (Name \"b\")) (Block [(Assign [(Name \"a\")] [(Binary \"+\" (Name \"a\") (Integer 1))])]))" },
  { source = "repeat local done = f() until done",
    want = "(Repeat (Block [(Local \"local\" [(Binding \"done\")] _ [(Call (Name \"f\"))])]) (Name \"done\"))" },
  { source = "if a then b() elseif c then d() else e() end",
    want = "(If [(Arm (Name \"a\") (Block [(CallStat (Call (Name \"b\")))])) (Arm (Name \"c\") (Block [(CallStat (Call (Name \"d\")))]))] (Block [(CallStat (Call (Name \"e\")))]))" },
  { source = "for i = 1, 10, 2 do end",
    want = "(ForNum (Binding \"i\") (Integer 1) (Integer 10) (Integer 2) (Block))" },
  { source = "for k, v in pairs(t) do print(k, v) end",
    want = "(ForIn [(Binding \"k\") (Binding \"v\")] [(Call (Name \"pairs\") [(Name \"t\")])] (Block [(CallStat (Call (Name \"print\") [(Name \"k\") (Name \"v\")]))]))" },
  { source = "return",
    want = "(Return)" },
  { source = "return 1, f()",
    want = "(Return [(Integer 1) (Call (Name \"f\"))])" },
  { source = "local function f<T>(a: T, ...: any): T return a end",
    want = "(LocalFunction (Binding \"f\") [(TypeParam (Binding \"T\"))] (Fn [(Param (Binding \"a\") _ (TypeName [\"T\"])) (Param _ _ (TypeName [\"any\"]) variadic)] (Rets [[(TypeName [\"T\"])]]) (Block [(Return [(Name \"a\")])])))" },
  { source = "function Stack.push(s: Stack, v: any) end",
    want = "(Function [(Name \"Stack\") (Name \"push\")] _ (Fn [(Param (Binding \"s\") _ (TypeName [\"Stack\"])) (Param (Binding \"v\") _ (TypeName [\"any\"]))] _ (Block)))" },
  { source = "for _, x in ipairs(xs) do if x == skip then continue end n = n + 1 end",
    want = "(ForIn [(Binding \"_\") (Binding \"x\")] [(Call (Name \"ipairs\") [(Name \"xs\")])] (Block [(If [(Arm (Binary \"==\" (Name \"x\") (Name \"skip\")) (Block [(Continue)]))]) (Assign [(Name \"n\")] [(Binary \"+\" (Name \"n\") (Integer 1))])]))" },
  { source = "while true do break end",
    want = "(While (Boolean true) (Block [(Break)]))" },
  { source = "repeat if c then continue end until c",
    want = "(Repeat (Block [(If [(Arm (Name \"c\") (Block [(Continue)]))])]) (Name \"c\"))" },
  { source = "match fetch() do\n  | (true, body) then print(body)\n  | (false, why) then print(\"failed: \" .. why)\nend",
    want = "(Match (Call (Name \"fetch\")) [(MatchArm [(PatBool true) (PatBind (Binding \"body\"))] (Block [(CallStat (Call (Name \"print\") [(Name \"body\")]))])) (MatchArm [(PatBool false) (PatBind (Binding \"why\"))] (Block [(CallStat (Call (Name \"print\") [(Binary \"..\" (String \"failed: \") (Name \"why\"))]))]))])" },
  { source = "match s:read() do\n  | (true, _, n) then return n\n  | (false, e) then error(e)\nend",
    want = "(Match (MethodCall (Name \"s\") \"read\") [(MatchArm [(PatBool true) (PatBind (Binding \"_\")) (PatBind (Binding \"n\"))] (Block [(Return [(Name \"n\")])])) (MatchArm [(PatBool false) (PatBind (Binding \"e\"))] (Block [(CallStat (Call (Name \"error\") [(Name \"e\")]))]))])" },
  { source = "match parse() do\n  | (nil, why) then error(why)\n  | (n) then return n\nend",
    want = "(Match (Call (Name \"parse\")) [(MatchArm [(PatNil) (PatBind (Binding \"why\"))] (Block [(CallStat (Call (Name \"error\") [(Name \"why\")]))])) (MatchArm [(PatBind (Binding \"n\"))] (Block [(Return [(Name \"n\")])]))])" },
  { source = "local y = if a then 1 else 2 end\n",
    want = "(Local \"local\" [(Binding \"y\")] _ [(IfExp [(ExpArm (Name \"a\") (Integer 1))] (Integer 2))])" },
}

local function test_each_statement_makes_its_tree()
  for _, case in ipairs(STATEMENTS) do
    same(tree(case.source), case.want, case.source)
  end
end

-- expressions: `local x = <source>`, the one value
local EXPRESSIONS <const>: {Case} = {
  { source = "a or b and c",
    want = "(Binary \"or\" (Name \"a\") (Binary \"and\" (Name \"b\") (Name \"c\")))" },
  { source = "a < b == c",
    want = "(Binary \"==\" (Binary \"<\" (Name \"a\") (Name \"b\")) (Name \"c\"))" },
  { source = "a | b ~ c & d << e .. f + g * h",
    want = "(Binary \"|\" (Name \"a\") (Binary \"~\" (Name \"b\") (Binary \"&\" (Name \"c\") (Binary \"<<\" (Name \"d\") (Binary \"..\" (Name \"e\") (Binary \"+\" (Name \"f\") (Binary \"*\" (Name \"g\") (Name \"h\"))))))))" },
  { source = "a .. b .. c",
    want = "(Binary \"..\" (Name \"a\") (Binary \"..\" (Name \"b\") (Name \"c\")))" },
  { source = "a - b - c",
    want = "(Binary \"-\" (Binary \"-\" (Name \"a\") (Name \"b\")) (Name \"c\"))" },
  { source = "a // b % c / d",
    want = "(Binary \"/\" (Binary \"%\" (Binary \"//\" (Name \"a\") (Name \"b\")) (Name \"c\")) (Name \"d\"))" },
  { source = "-a ^ 2",
    want = "(Unary \"-\" (Binary \"^\" (Name \"a\") (Integer 2)))" },
  { source = "a ^ b ^ c",
    want = "(Binary \"^\" (Name \"a\") (Binary \"^\" (Name \"b\") (Name \"c\")))" },
  { source = "2 ^ -3",
    want = "(Binary \"^\" (Integer 2) (Unary \"-\" (Integer 3)))" },
  { source = "not a == b",
    want = "(Binary \"==\" (Unary \"not\" (Name \"a\")) (Name \"b\"))" },
  { source = "#t + 1",
    want = "(Binary \"+\" (Unary \"#\" (Name \"t\")) (Integer 1))" },
  { source = "~a ~ ~b",
    want = "(Binary \"~\" (Unary \"~\" (Name \"a\")) (Unary \"~\" (Name \"b\")))" },
  { source = "- - a",
    want = "(Unary \"-\" (Unary \"-\" (Name \"a\")))" },
  { source = "a + b < c .. d",
    want = "(Binary \"<\" (Binary \"+\" (Name \"a\") (Name \"b\")) (Binary \"..\" (Name \"c\") (Name \"d\")))" },
  { source = "not a is T",
    want = "(Unary \"not\" (IsTest (Name \"a\") (TypeName [\"T\"])))" },
  { source = "a == b is T",
    want = "(Binary \"==\" (Name \"a\") (IsTest (Name \"b\") (TypeName [\"T\"])))" },
  { source = "a is {string}",
    want = "(IsTest (Name \"a\") (TypeArray (TypeName [\"string\"])))" },
  { source = "a as any as integer",
    want = "(Cast (Cast (Name \"a\") (TypeName [\"any\"])) (TypeName [\"integer\"]))" },
  { source = "(a + b) * c",
    want = "(Binary \"*\" (Paren (Binary \"+\" (Name \"a\") (Name \"b\"))) (Name \"c\"))" },
  { source = "a.b.c[d](e):f(g).h",
    want = "(Field (MethodCall (Call (Index (Field (Field (Name \"a\") \"b\") \"c\") (Name \"d\")) [(Name \"e\")]) \"f\" [(Name \"g\")]) \"h\")" },
  { source = "f{ 1, 2 }",
    want = "(Call (Name \"f\") [(Table [(Positional (Integer 1)) (Positional (Integer 2))])])" },
  { source = "{ 1, [k] = 2, n = 3, f = function() end, }",
    want = "(Table [(Positional (Integer 1)) (Keyed (Name \"k\") (Integer 2)) (Named \"n\" (Integer 3)) (Named \"f\" (FunctionLit (Fn _ _ (Block))))])" },
  { source = "if a then b elseif c then d else e end",
    want = "(IfExp [(ExpArm (Name \"a\") (Name \"b\")) (ExpArm (Name \"c\") (Name \"d\"))] (Name \"e\"))" },
  { source = "function(a, b?: T, ...: any): R return a end",
    want = "(FunctionLit (Fn [(Param (Binding \"a\")) (Param (Binding \"b\") optional (TypeName [\"T\"])) (Param _ _ (TypeName [\"any\"]) variadic)] (Rets [[(TypeName [\"R\"])]]) (Block [(Return [(Name \"a\")])])))" },
  { source = "0xFF + 1.5 + 2e3 + .5",
    want = "(Binary \"+\" (Binary \"+\" (Binary \"+\" (Integer 255) (Float 1.5)) (Float 2000.0)) (Float 0.5))" },
  { source = "\"a\\n\" .. 'b' .. [[c]] .. [==[d]==]",
    want = "(Binary \"..\" (String \"a\\n\") (Binary \"..\" (String \"b\") (Binary \"..\" (String \"c\" long) (String \"d\" long))))" },
  { source = "nil, true, false, ...",
    want = "(Nil) (Boolean true) (Boolean false) (Vararg)" },
  { source = "a and b or c",
    want = "(Binary \"or\" (Binary \"and\" (Name \"a\") (Name \"b\")) (Name \"c\"))" },
  { source = "a >> b > c\n\n",
    want = "(Binary \">\" (Binary \">>\" (Name \"a\") (Name \"b\")) (Name \"c\"))" },
}

local function test_each_expression_makes_its_tree_with_its_precedence_and_associativity()
  for _, case in ipairs(EXPRESSIONS) do
    local values = the_local("local x = " .. case.source).values
    local parts: mut {string} = {}
    for i, value in ipairs(values) do
      parts[i] = Dump.dump(value)
    end
    same(table.concat(parts, " "), case.want, case.source)
  end
end

-- types: `local x: <source>`, the one type
local TYPES <const>: {Case} = {
  { source = "string",
    want = "(TypeName [\"string\"])" },
  { source = "Stream.Reader",
    want = "(TypeName [\"Stream\" \"Reader\"])" },
  { source = "Cache<K, List<V>>",
    want = "(TypeName [\"Cache\"] [(TypeName [\"K\"]) (TypeName [\"List\"] [(TypeName [\"V\"])])])" },
  { source = "Map<string, Cache<K, List<V>>>",
    want = "(TypeName [\"Map\"] [(TypeName [\"string\"]) (TypeName [\"Cache\"] [(TypeName [\"K\"]) (TypeName [\"List\"] [(TypeName [\"V\"])])])])" },
  { source = "T?",
    want = "(TypeOptional (TypeName [\"T\"]))" },
  { source = "A | B",
    want = "(TypeUnion [(TypeName [\"A\"]) (TypeName [\"B\"])])" },
  { source = "A | B?",
    want = "(TypeUnion [(TypeName [\"A\"]) (TypeOptional (TypeName [\"B\"]))])" },
  { source = "(A | B)?",
    want = "(TypeOptional (TypeUnion [(TypeName [\"A\"]) (TypeName [\"B\"])]))" },
  { source = "{T}",
    want = "(TypeArray (TypeName [\"T\"]))" },
  { source = "{T}?",
    want = "(TypeOptional (TypeArray (TypeName [\"T\"])))" },
  { source = "{K: V}",
    want = "(TypeMap (TypeName [\"K\"]) (TypeName [\"V\"]))" },
  { source = "mut {T}",
    want = "(TypeMut (TypeArray (TypeName [\"T\"])))" },
  { source = "mut {T}?",
    want = "(TypeOptional (TypeMut (TypeArray (TypeName [\"T\"]))))" },
  { source = "nil",
    want = "(TypeNil)" },
  { source = "true | false",
    want = "(TypeUnion [(TypeBool true) (TypeBool false)])" },
  { source = "function()",
    want = "(TypeFunction)" },
  { source = "function(a: A, b?: B, ...: C): R",
    want = "(TypeFunction _ [(PType \"a\" _ _ (TypeName [\"A\"])) (PType \"b\" optional _ (TypeName [\"B\"])) (PType _ _ variadic (TypeName [\"C\"]))] (Rets [[(TypeName [\"R\"])]]))" },
  { source = "function(A, B): R",
    want = "(TypeFunction _ [(PType _ _ _ (TypeName [\"A\"])) (PType _ _ _ (TypeName [\"B\"]))] (Rets [[(TypeName [\"R\"])]]))" },
  { source = "function<T, U is Ordered>(x: T): U",
    want = "(TypeFunction [(TypeParam (Binding \"T\")) (TypeParam (Binding \"U\") [(TypeName [\"Ordered\"])])] [(PType \"x\" _ _ (TypeName [\"T\"]))] (Rets [[(TypeName [\"U\"])]]))" },
  { source = "function<T is Ordered & Key & m.Named>(x: T): T",
    want = "(TypeFunction [(TypeParam (Binding \"T\") [(TypeName [\"Ordered\"]) (TypeName [\"Key\"]) (TypeName [\"m\" \"Named\"])])] [(PType \"x\" _ _ (TypeName [\"T\"]))] (Rets [[(TypeName [\"T\"])]]))" },
  { source = "function(): A, B",
    want = "(TypeFunction _ _ (Rets [[(TypeName [\"A\"]) (TypeName [\"B\"])]]))" },
  { source = "function(): A, B...",
    want = "(TypeFunction _ _ (Rets [[(TypeName [\"A\"]) (TypeName [\"B\"])]] [variadic]))" },
  { source = "function(): (A, B)",
    want = "(TypeFunction _ _ (Rets [[(TypeName [\"A\"]) (TypeName [\"B\"])]]))" },
  { source = "function(): (true, R) | (false, E)",
    want = "(TypeFunction _ _ (Rets [[(TypeBool true) (TypeName [\"R\"])] [(TypeBool false) (TypeName [\"E\"])]]))" },
  { source = "function(): ()",
    want = "(TypeFunction _ _ (Rets [[]]))" },
  { source = "function(): (true, R...) | (false, E)",
    want = "(TypeFunction _ _ (Rets [[(TypeBool true) (TypeName [\"R\"])] [(TypeBool false) (TypeName [\"E\"])]] [variadic _]))" },
  { source = "function(): (false, E) | (true, R...)",
    want = "(TypeFunction _ _ (Rets [[(TypeBool false) (TypeName [\"E\"])] [(TypeBool true) (TypeName [\"R\"])]] [_ variadic]))" },
  { source = "function(): () | (string)",
    want = "(TypeFunction _ _ (Rets [[] [(TypeName [\"string\"])]]))" },
  { source = "function(): (A | B)?",
    want = "(TypeFunction _ _ (Rets [[(TypeOptional (TypeUnion [(TypeName [\"A\"]) (TypeName [\"B\"])]))]]))" },
  { source = "function(): (A)?",
    want = "(TypeFunction _ _ (Rets [[(TypeOptional (TypeName [\"A\"]))]]))" },
  { source = "function(f: function(): A, b: B)",
    want = "(TypeFunction _ [(PType \"f\" _ _ (TypeFunction _ _ (Rets [[(TypeName [\"A\"])]]))) (PType \"b\" _ _ (TypeName [\"B\"]))])" },
  { source = "function(f: function(): A, B)",
    want = "(TypeFunction _ [(PType \"f\" _ _ (TypeFunction _ _ (Rets [[(TypeName [\"A\"]) (TypeName [\"B\"])]])))])" },
  { source = "function(v: any): v is Reader",
    want = "(TypeFunction _ [(PType \"v\" _ _ (TypeName [\"any\"]))] (Rets [[(Narrows \"v\" (TypeName [\"Reader\"]))]]))" },
  { source = "function(v: T?, message?: string): asserts v is T",
    want = "(TypeFunction _ [(PType \"v\" _ _ (TypeOptional (TypeName [\"T\"]))) (PType \"message\" optional _ (TypeName [\"string\"]))] (Rets [[(Narrows \"v\" (TypeName [\"T\"]) asserts)]]))" },
  { source = "function(): ({T}, {K: V})",
    want = "(TypeFunction _ _ (Rets [[(TypeArray (TypeName [\"T\"])) (TypeMap (TypeName [\"K\"]) (TypeName [\"V\"]))]]))" },
  { source = "{function(x: T): U}",
    want = "(TypeArray (TypeFunction _ [(PType \"x\" _ _ (TypeName [\"T\"]))] (Rets [[(TypeName [\"U\"])]])))" },
  { source = "function(x: T): function(y: U): V\n",
    want = "(TypeFunction _ [(PType \"x\" _ _ (TypeName [\"T\"]))] (Rets [[(TypeFunction _ [(PType \"y\" _ _ (TypeName [\"U\"]))] (Rets [[(TypeName [\"V\"])]]))]]))" },
}

local function test_a_word_lua_reserves_names_a_field()
  -- After `.` or `:`, as a key of a table literal and as a field of a declaration, where `end`, `if` and `local` would
  -- otherwise close the body or begin a statement.
  for _, source in ipairs({
      "local record R\n  end: integer\n  if?: string\n  local: boolean\nend",
      "local interface I\n  do?: integer\n  return: string\nend",
      "local t = { end = 1, nil = 2, while = 3 }\nprint(t.end, t.nil, t.while)",
      "local M = {}\nfunction M.repeat(): integer\n  return 1\nend",
  }) do
    local _ = clean(source)
  end
end

local function test_each_type_makes_its_tree()
  for _, case in ipairs(TYPES) do
    same(Dump.dump(assert(the_local("local x: " .. case.source).types[1])), case.want, case.source)
  end
end

-- declarations
local DECLARATIONS <const>: {Case} = {
  { source = "local record Point\n  x: integer\n  mut y: integer\n  tag?: string\n  [\"end\"]: string\nend",
    want = "(Record \"local\" (Binding \"Point\") _ _ _ [(FieldDecl (Binding \"x\") _ _ (TypeName [\"integer\"])) (FieldDecl (Binding \"y\") mut _ (TypeName [\"integer\"])) (FieldDecl (Binding \"tag\") _ omittable (TypeName [\"string\"])) (FieldDecl (Binding \"end\") _ _ (TypeName [\"string\"]))])" },
  { source = "local record Node is {Node}\nend",
    want = "(Record \"local\" (Binding \"Node\") _ (TypeArray (TypeName [\"Node\"])))" },
  { source = "local record Rows is mut {string}\nend",
    want = "(Record \"local\" (Binding \"Rows\") _ (TypeMut (TypeArray (TypeName [\"string\"]))))" },
  { source = "local record Rows is {string}, Sized\nend",
    want = "(Record \"local\" (Binding \"Rows\") _ (TypeArray (TypeName [\"string\"])) [(TypeName [\"Sized\"])])" },
  { source = "local record Pair<K, V is Ordered> is Base<K>\n  key: K\n  record Inner\n    n: integer\n  end\n  enum Kind \"a\" \"b\" end\n  type Alias = {K}\nend",
    want = "(Record \"local\" (Binding \"Pair\") [(TypeParam (Binding \"K\")) (TypeParam (Binding \"V\") [(TypeName [\"Ordered\"])])] _ [(TypeName [\"Base\"] [(TypeName [\"K\"])])] [(FieldDecl (Binding \"key\") _ _ (TypeName [\"K\"])) (Record _ (Binding \"Inner\") _ _ _ [(FieldDecl (Binding \"n\") _ _ (TypeName [\"integer\"]))]) (Enum _ (Binding \"Kind\") [(EnumValue \"a\") (EnumValue \"b\")]) (Alias _ (Binding \"Alias\") _ (TypeArray (TypeName [\"K\"])))])" },
  { source = "local interface Conn is Stream.Reader, Stream.Writer\n  name: string\n  read: function(self: Conn, n: integer): string?\nend",
    want = "(Interface \"local\" (Binding \"Conn\") _ [(TypeName [\"Stream\" \"Reader\"]) (TypeName [\"Stream\" \"Writer\"])] [(FieldDecl (Binding \"name\") _ _ (TypeName [\"string\"])) (FieldDecl (Binding \"read\") _ _ (TypeFunction _ [(PType \"self\" _ _ (TypeName [\"Conn\"])) (PType \"n\" _ _ (TypeName [\"integer\"]))] (Rets [[(TypeOptional (TypeName [\"string\"]))]])))])" },
  { source = "local class Counter is Resettable\n  label: string\n  mut count: integer\n  seen: mut {string}\n  function bump(self, by: integer): integer\n    self.count = self.count + by\n    return self.count\n  end\n  function __close(self) end\nend",
    want = "(Class \"local\" (Binding \"Counter\") _ [(TypeName [\"Resettable\"])] [(FieldDecl (Binding \"label\") _ _ (TypeName [\"string\"])) (FieldDecl (Binding \"count\") mut _ (TypeName [\"integer\"])) (FieldDecl (Binding \"seen\") _ _ (TypeMut (TypeArray (TypeName [\"string\"])))) (Method (Binding \"bump\") _ [(Param (Binding \"self\")) (Param (Binding \"by\") _ (TypeName [\"integer\"]))] (Rets [[(TypeName [\"integer\"])]]) (Block [(Assign [(Field (Name \"self\") \"count\")] [(Binary \"+\" (Field (Name \"self\") \"count\") (Name \"by\"))]) (Return [(Field (Name \"self\") \"count\")])])) (Method (Binding \"__close\") _ [(Param (Binding \"self\"))] _ (Block))])" },
  { source = "local class Bag\n  function map<U>(self, f: function(integer): U): U return f(1) end\nend",
    want = "(Class \"local\" (Binding \"Bag\") _ _ [(Method (Binding \"map\") [(TypeParam (Binding \"U\"))] [(Param (Binding \"self\")) (Param (Binding \"f\") _ (TypeFunction _ [(PType _ _ _ (TypeName [\"integer\"]))] (Rets [[(TypeName [\"U\"])]])))] (Rets [[(TypeName [\"U\"])]]) (Block [(Return [(Call (Name \"f\") [(Integer 1)])])]))])" },
  { source = "local class Box<T>\n  mut item: T\n  function get(self): T return self.item end\nend",
    want = "(Class \"local\" (Binding \"Box\") [(TypeParam (Binding \"T\"))] _ [(FieldDecl (Binding \"item\") mut _ (TypeName [\"T\"])) (Method (Binding \"get\") _ [(Param (Binding \"self\"))] (Rets [[(TypeName [\"T\"])]]) (Block [(Return [(Field (Name \"self\") \"item\")])]))])" },
  { source = "local enum Mode\n  -- the read mode\n  \"r\"\n  \"w\"\nend",
    want = "(Enum \"local\" (Binding \"Mode\") [(EnumValue \"r\") (EnumValue \"w\")])" },
  { source = "local enum Code: integer\n  OK = 0\n  -- gone\n  LOST = -2\n  BIG = 0x10\nend",
    want = "(Enum \"local\" (Binding \"Code\") [(EnumValue \"OK\" 0) (EnumValue \"LOST\" -2) (EnumValue \"BIG\" 16)] numeric)" },
  { source = "local record M\n  enum Code: integer\n    OK = 0\n  end\n  code: Code\nend",
    want = "(Record \"local\" (Binding \"M\") _ _ _ [(Enum _ (Binding \"Code\") [(EnumValue \"OK\" 0)] numeric) (FieldDecl (Binding \"code\") _ _ (TypeName [\"Code\"]))])" },
  { source = "local type Key<T> = Types.Key<T>",
    want = "(Alias \"local\" (Binding \"Key\") [(TypeParam (Binding \"T\"))] (TypeName [\"Types\" \"Key\"] [(TypeName [\"T\"])]))" },
  { source = "local type Reply = function(): (true, string) | (false, string)",
    want = "(Alias \"local\" (Binding \"Reply\") _ (TypeFunction _ _ (Rets [[(TypeBool true) (TypeName [\"string\"])] [(TypeBool false) (TypeName [\"string\"])]])))" },
  { source = "local A <const> = \"CREATE TABLE a (x);\"\nlocal schema S = A .. (\" CREATE TABLE b (y)\")",
    want = "(Local \"local\" [(Binding \"A\" \"const\")] _ [(String \"CREATE TABLE a (x);\")]) (Class \"local\" (Binding \"S\") _ _ _ \"CREATE TABLE a (x); CREATE TABLE b (y)\" (Binary \"..\" (Name \"A\") (Paren (String \" CREATE TABLE b (y)\"))))" },
  { source = "local schema\nx = 2",
    want = "(Local \"local\" [(Binding \"schema\")]) (Assign [(Name \"x\")] [(Integer 2)])" },
  { source = "local schema Notes [[CREATE TABLE notes (id)]]\nlocal schema = 1",
    want = "(Class \"local\" (Binding \"Notes\") _ _ _ \"CREATE TABLE notes (id)\") (Local \"local\" [(Binding \"schema\")] _ [(Integer 1)])" },
  { source = "local type sqlite = require(\"cosmic.internal.sqlite\")",
    want = "(Import \"local\" (Binding \"sqlite\") \"cosmic.internal.sqlite\")" },
  { source = "local class = 1\nlocal type, x = 2, 3\nlocal record, interface = 4, 5",
    want = "(Local \"local\" [(Binding \"class\")] _ [(Integer 1)]) (Local \"local\" [(Binding \"type\") (Binding \"x\")] _ [(Integer 2) (Integer 3)]) (Local \"local\" [(Binding \"record\") (Binding \"interface\")] _ [(Integer 4) (Integer 5)])" },
  { source = "local record R\n  userdata: boolean\n  match?: integer\n  mut mut: T\n  goto: V\n  record: W\nend",
    want = "(Record \"local\" (Binding \"R\") _ _ _ [(FieldDecl (Binding \"userdata\") _ _ (TypeName [\"boolean\"])) (FieldDecl (Binding \"match\") _ omittable (TypeName [\"integer\"])) (FieldDecl (Binding \"mut\") mut _ (TypeName [\"T\"])) (FieldDecl (Binding \"goto\") _ _ (TypeName [\"V\"])) (FieldDecl (Binding \"record\") _ _ (TypeName [\"W\"]))])" },
  { source = "local record M\n  mut: U\nend",
    want = "(Record \"local\" (Binding \"M\") _ _ _ [(FieldDecl (Binding \"mut\") _ _ (TypeName [\"U\"]))])" },
  { source = "local record R\n  mut [\"k\"]: T\n  mut a?: T\nend\n",
    want = "(Record \"local\" (Binding \"R\") _ _ _ [(FieldDecl (Binding \"k\") mut _ (TypeName [\"T\"])) (FieldDecl (Binding \"a\") mut omittable (TypeName [\"T\"]))])" },
}

local function test_each_declaration_makes_its_tree()
  for _, case in ipairs(DECLARATIONS) do
    same(tree(case.source), case.want, case.source)
  end
end

-- the same grammar in a declaration file
local DECLARATION_FILES <const>: {Case} = {
  { source = "local record hash\n  record Hasher\n    userdata\n    update: function(Hasher, data: string)\n    digest: function(Hasher): string?, string\n  end\n  next: function<K, V>({K: V}, K?): (K, V)\n  next: function<A>({A}, integer?): (integer, A)\n  digest: function(algorithm: string, data: string): string\nend\nreturn hash",
    want = "(Record \"local\" (Binding \"hash\") _ _ _ [(Record _ (Binding \"Hasher\") _ _ _ [(Userdata) (FieldDecl (Binding \"update\") _ _ (TypeFunction _ [(PType _ _ _ (TypeName [\"Hasher\"])) (PType \"data\" _ _ (TypeName [\"string\"]))])) (FieldDecl (Binding \"digest\") _ _ (TypeFunction _ [(PType _ _ _ (TypeName [\"Hasher\"]))] (Rets [[(TypeOptional (TypeName [\"string\"])) (TypeName [\"string\"])]])))]) (FieldDecl (Binding \"next\") _ _ (TypeFunction [(TypeParam (Binding \"K\")) (TypeParam (Binding \"V\"))] [(PType _ _ _ (TypeMap (TypeName [\"K\"]) (TypeName [\"V\"]))) (PType _ _ _ (TypeOptional (TypeName [\"K\"])))] (Rets [[(TypeName [\"K\"]) (TypeName [\"V\"])]]))) (FieldDecl (Binding \"next\") _ _ (TypeFunction [(TypeParam (Binding \"A\"))] [(PType _ _ _ (TypeArray (TypeName [\"A\"]))) (PType _ _ _ (TypeOptional (TypeName [\"integer\"])))] (Rets [[(TypeName [\"integer\"]) (TypeName [\"A\"])]]))) (FieldDecl (Binding \"digest\") _ _ (TypeFunction _ [(PType \"algorithm\" _ _ (TypeName [\"string\"])) (PType \"data\" _ _ (TypeName [\"string\"]))] (Rets [[(TypeName [\"string\"])]])))]) (Return [(Name \"hash\")])" },
  { source = "global record coroutine\n  type Function = function(...: any): any...\n  close: function(thread): boolean, string\nend\nglobal assert <const> = Library.assert\nlocal sqlite = require(\"cosmic.internal.sqlite\")\nlocal type Row = require(\"cosmic.row\")",
    want = "(Record \"global\" (Binding \"coroutine\") _ _ _ [(Alias _ (Binding \"Function\") _ (TypeFunction _ [(PType _ _ variadic (TypeName [\"any\"]))] (Rets [[(TypeName [\"any\"])]] [variadic]))) (FieldDecl (Binding \"close\") _ _ (TypeFunction _ [(PType _ _ _ (TypeName [\"thread\"]))] (Rets [[(TypeName [\"boolean\"]) (TypeName [\"string\"])]])))]) (Local \"global\" [(Binding \"assert\" \"const\")] _ [(Field (Name \"Library\") \"assert\")]) (Local \"local\" [(Binding \"sqlite\")] _ [(Call (Name \"require\") [(String \"cosmic.internal.sqlite\")])]) (Import \"local\" (Binding \"Row\") \"cosmic.row\")" },
  { source = "do\n  local enum FileMode\n    \"a\" \"l\"\n  end\n  global interface Closer\n    close: function(self: Closer)\n  end\nend\nreturn Library\n",
    want = "(Do (Block [(Enum \"local\" (Binding \"FileMode\") [(EnumValue \"a\") (EnumValue \"l\")]) (Interface \"global\" (Binding \"Closer\") _ _ [(FieldDecl (Binding \"close\") _ _ (TypeFunction _ [(PType \"self\" _ _ (TypeName [\"Closer\"]))]))])])) (Return [(Name \"Library\")])" },
}

local function test_each_declaration_file_makes_its_tree()
  for _, case in ipairs(DECLARATION_FILES) do
    same(tree(case.source, "decl"), case.want, case.source)
  end
end

-- places where a token decides what follows

local function test_a_call_opens_on_its_line()
  -- A `(` that begins a line begins a statement, so a call is not continued
  -- onto the next line by accident.
  same(tree("local x = f()\n(g)()"),
    "(Local \"local\" [(Binding \"x\")] _ [(Call (Name \"f\"))]) (CallStat (Call (Paren (Name \"g\"))))", "newline")
  same(tree("local x = f()(g)"),
    "(Local \"local\" [(Binding \"x\")] _ [(Call (Call (Name \"f\")) [(Name \"g\")])])", "same line")
end

--- `e!` is a call of `assert` on `e`, whose name holds no token, and the suffixes after it read on.
local function test_a_must_is_a_call_of_must()
  same(tree("local x = f()!"), "(Local \"local\" [(Binding \"x\")] _ [(Call (Name \"must\") [(Call (Name \"f\"))])])",
    "a call")
  same(tree("local x = t.a!:upper()"),
    "(Local \"local\" [(Binding \"x\")] _ [(MethodCall (Call (Name \"must\") [(Field (Name \"t\") \"a\")]) \"upper\")])",
    "a method after it")
end

local function test_a_token_that_spans_lines_ends_on_the_line_the_next_token_may_continue_from()
  -- The string ends on the line of the `(`, so the `(` is a suffix of it, which is refused, and no statement of its own.
  local parsed = Parser.parse(Lexer.lex("local x = [[a\nb]](g)", "t.tl"), "t.tl", "tl")
  local codes = ""
  for _, e in ipairs(parsed.errors) do
    codes = codes .. tostring(e.code) .. " "
  end
  assert(codes == "suffix_needs_parens ", codes)
end

local function test_a_bar_that_begins_a_line_in_a_match_arm_starts_the_next_arm()
  -- Else `return v` would take `| (false, e)` for a bitwise or.
  same(tree("match f() do\n  | (true, v) then return v\n  | (false, e) then error(e)\nend"),
    "(Match (Call (Name \"f\")) [(MatchArm [(PatBool true) (PatBind (Binding \"v\"))] (Block [(Return [(Name \"v\")])])) " ..
      "(MatchArm [(PatBool false) (PatBind (Binding \"e\"))] (Block [(CallStat (Call (Name \"error\") [(Name \"e\")]))]))])",
    "arms")
  -- A type alias before the next arm does not take the bar for a union.
  local arms = assert(clean("match f() do\n  | (true, v) then local type A = T?\n  | (false, e) then local type B = function(): (X)\nend").chunk.body.stats[1])
  assert((arms.kind == "Match") and #arms.arms == 2, "two arms")
  same(tree("local x = a\n| b"), "(Local \"local\" [(Binding \"x\")] _ [(Binary \"|\" (Name \"a\") (Name \"b\"))])", "outside a match")
  same(tree("match f() do\n  | (true, v) then local g = function() return v\n    | w end\nend"),
    "(Match (Call (Name \"f\")) [(MatchArm [(PatBool true) (PatBind (Binding \"v\"))] (Block [(Local \"local\" [(Binding \"g\")] _ " ..
      "[(FunctionLit (Fn _ _ (Block [(Return [(Binary \"|\" (Name \"v\") (Name \"w\"))])])))])]))])", "in a function in an arm")
end

local function test_a_reserved_word_stands_where_a_field_name_does()
  same(tree("s:match(p)\nt.continue = t.userdata\nx.goto = x.as"),
    "(CallStat (MethodCall (Name \"s\") \"match\" [(Name \"p\")])) " ..
      "(Assign [(Field (Name \"t\") \"continue\")] [(Field (Name \"t\") \"userdata\")]) " ..
      "(Assign [(Field (Name \"x\") \"goto\")] [(Field (Name \"x\") \"as\")])", "after . and :")
  same(Dump.dump(assert(the_local("local t = { match = 1, as = 2, goto = 3, ['k'] = 4 }").values[1])),
    "(Table [(Named \"match\" (Integer 1)) (Named \"as\" (Integer 2)) (Named \"goto\" (Integer 3)) (Keyed (String \"k\") (Integer 4))])",
    "before =")
end

local function test_a_name_followed_by_an_equals_in_a_table_is_a_key_and_any_other_name_begins_an_expression()
  same(Dump.dump(assert(the_local("local t = { a == 1, a = 1, a }").values[1])),
    "(Table [(Positional (Binary \"==\" (Name \"a\") (Integer 1))) (Named \"a\" (Integer 1)) (Positional (Name \"a\"))])", "table")
end

local function test_a_spread_item_is_the_dots_before_an_expression_and_a_lone_vararg_stays_a_vararg()
  local function table_of(source: string): string
    return Dump.dump(assert(the_local("local t = " .. source).values[1]))
  end
  same(table_of("{ ...r, a = 1 }"), "(Table [(Spread (Name \"r\")) (Named \"a\" (Integer 1))])", "spread then a field")
  same(table_of("{ ...f(x).y }"), "(Table [(Spread (Field (Call (Name \"f\") [(Name \"x\")]) \"y\"))])", "a call and a field")
  same(table_of("{ ...(r) }"), "(Table [(Spread (Paren (Name \"r\")))])", "a parenthesized spread")
  same(table_of("{ a = 1, ...r }"), "(Table [(Named \"a\" (Integer 1)) (Spread (Name \"r\"))])", "a spread is parsed wherever it stands")
  same(table_of("{ ...r, ...s }"), "(Table [(Spread (Name \"r\")) (Spread (Name \"s\"))])", "two spreads are parsed")
  -- Lua's varargs: the dots followed by `,`, `}` or an operator are the vararg value.
  same(table_of("{ ... }"), "(Table [(Positional (Vararg))])", "a lone vararg")
  same(table_of("{ 1, ... }"), "(Table [(Positional (Integer 1)) (Positional (Vararg))])", "a vararg last")
  same(table_of("{ ..., 1 }"), "(Table [(Positional (Vararg)) (Positional (Integer 1))])", "a vararg first")
  same(table_of("{ ... - 1 }"), "(Table [(Positional (Binary \"-\" (Vararg) (Integer 1)))])", "a vararg minus one")
  same(table_of("{ ... .. 'x' }"), "(Table [(Positional (Binary \"..\" (Vararg) (String \"x\")))])", "a vararg concatenated")
end

local function test_a_comma_in_a_type_list_ends_it_where_a_parameter_begins()
  -- The type of `f` returns `A, B` and `c` is the next parameter.
  same(Dump.dump(assert(the_local("local x: function(f: function(): A, B, c: C)").types[1])),
    "(TypeFunction _ [(PType \"f\" _ _ (TypeFunction _ _ (Rets [[(TypeName [\"A\"]) (TypeName [\"B\"])]]))) (PType \"c\" _ _ (TypeName [\"C\"]))])",
    "name and colon")
  same(Dump.dump(assert(the_local("local x: function(f: function(): A, c?: C)").types[1])),
    "(TypeFunction _ [(PType \"f\" _ _ (TypeFunction _ _ (Rets [[(TypeName [\"A\"])]]))) (PType \"c\" optional _ (TypeName [\"C\"]))])",
    "name, question mark and colon")
  same(Dump.dump(assert(the_local("local x: function(f: function(): A, ...: C)").types[1])),
    "(TypeFunction _ [(PType \"f\" _ _ (TypeFunction _ _ (Rets [[(TypeName [\"A\"])]]))) (PType _ _ variadic (TypeName [\"C\"]))])",
    "rest")
  same(Dump.dump(assert(the_local("local a, b: integer, string = f()").types[1])), "(TypeName [\"integer\"])", "in a local")
end

-- the tree around the nodes

local function the_record(source: string): Ast.Record
  local stat = assert(clean(source).chunk.body.stats[1])
  assert((stat.kind == "Record"), "not a record: " .. source)
  return stat
end

local function lines(comments: {Lexer.Comment}?): string
  local texts: mut {string} = {}
  for i, c in ipairs(comments or {}) do
    texts[i] = c.text
  end
  return table.concat(texts, "|")
end

local function test_a_doc_comment_is_the_run_of_comments_on_the_lines_before_a_declaration()
  same(lines(assert(the_local("-- a\n-- b\nlocal x = 1").bindings[1]).doc), "-- a|-- b", "local")
  same(lines(assert(the_local("-- a\n\nlocal x = 1").bindings[1]).doc), "", "a blank line ends the run")
  same(lines(assert(the_local("-- a\n\n-- b\nlocal x = 1").bindings[1]).doc), "-- b", "only the last run")
  local after = assert(clean("local y = 1 -- trailing\nlocal x = 2").chunk.body.stats[2])
  assert((after.kind == "Local"))
  same(lines(assert(after.bindings[1]).doc), "", "the end of a line of code is no doc")
  same(lines(the_record("-- the record\nlocal record R\n  -- the field\n  a: integer\nend").name.doc), "-- the record", "record")
  local r = the_record("local record R\n  -- the field\n  a: integer\n  -- never\n\n  b: integer\nend")
  local a, b = assert(r.members[1]), assert(r.members[2])
  assert((a.kind == "FieldDecl") and (b.kind == "FieldDecl"))
  same(lines(a.doc), "-- the field", "field")
  same(lines(b.doc), "", "field after a blank line")
  local c = assert(clean("local class C\n  -- the method\n  function m(self) end\nend").chunk.body.stats[1])
  assert((c.kind == "Class"))
  local m = assert(c.members[1])
  assert((m.kind == "Method"))
  same(lines(m.doc), "-- the method", "method")
  local e = assert(clean("local enum E\n  -- first\n  \"a\"\n  \"b\"\nend").chunk.body.stats[1])
  assert((e.kind == "Enum"))
  same(lines(assert(e.values[1]).doc) .. "/" .. lines(assert(e.values[2]).doc), "-- first/", "enum values")
  local n = assert(clean("local enum N: integer\n  -- zero\n  A = 0\n  B = 1\nend").chunk.body.stats[1])
  assert((n.kind == "Enum"))
  same(lines(assert(n.values[1]).doc) .. "/" .. lines(assert(n.values[2]).doc), "-- zero/", "integer enum members")
  local f = assert(clean("-- the function\nlocal function f() end").chunk.body.stats[1])
  assert((f.kind == "LocalFunction"))
  same(lines(f.name.doc), "-- the function", "local function")
end

--- The node with `id` below `node`, or nil.
local function find(node: Ast.Node, id: integer): Ast.Node?
  local base: Ast.Base = node
  if base.id == id then
    return node
  end
  local found: Ast.Node? = nil
  Ast.children(node, function(child: Ast.Node)
    if found == nil then
      found = find(child, id)
    end
  end)
  return found
end

local function test_nodes_are_numbered_in_a_pre_order_walk_from_the_chunk()
  local chunk = clean("local a = 1 + 2").chunk
  local local_stat = assert(chunk.body.stats[1])
  assert((local_stat.kind == "Local"))
  local value = assert(local_stat.values[1])
  assert((value.kind == "Binary"))
  assert(chunk.id == 1 and chunk.body.id == 2 and local_stat.id == 3, "chunk, block, local")
  assert(assert(local_stat.bindings[1]).id == 4 and value.id == 5 and value.left.id == 6, "binding, binary, left")
  local right = value.right
  local last: Ast.Base = right
  assert(last.id == 7, "right is the last node")
  assert(Ast.number(chunk) == 7, "number answers how many")
end

local function test_a_require_with_a_literal_module_is_listed_with_its_node()
  local chunk = clean("local a = require(\"m.one\")\nlocal type t = require(\"m.two\")\nrequire(\"m.three\").f()\n" ..
      "local ok = pcall(require, \"m.four\")").chunk
  local modules: mut {string} = {}
  for i, r in ipairs(chunk.requires) do
    modules[i] = r.module
    local node = find(chunk, r.node)
    assert(node, "no node " .. tostring(r.node) .. " of " .. r.module)
    assert((node.kind == "Call") or (node.kind == "Import"), "node " .. tostring(r.node) .. " of " .. r.module)
  end
  same(table.concat(modules, " "), "m.one m.two m.three m.four", "requires")
end

local function test_a_node_spans_its_tokens_and_a_block_its_terminator()
  local chunk = clean("local x = f(1)\nif x then\n  y()\nend").chunk
  local first = assert(chunk.body.stats[1])
  local second = assert(chunk.body.stats[2])
  assert((first.kind == "Local") and (second.kind == "If"))
  local call = assert(first.values[1])
  local span = Ast.span(chunk, call)
  assert(span.y == 1 and span.x == 11 and span.yend == 1 and span.xend == 14, "the call f(1)")
  span = Ast.span(chunk, first)
  assert(span.x == 1 and span.xend == 14, "the local")
  local body = assert(second.arms[1]).body
  span = Ast.span(chunk, body)
  assert(span.y == 3 and span.yend == 4 and span.x == 3 and span.xend == 3, "the block ends at the end")
  assert(body.close == body.last and chunk.tokens.text[body.close] == "end", "close is the terminator")
  span = Ast.span(chunk, second)
  assert(span.y == 2 and span.yend == 4, "the if")
  assert(chunk.first == 1 and chunk.last == #chunk.tokens.kind and chunk.body.last == #chunk.tokens.kind, "the chunk ends at EOF")
end

local function test_the_elseif_arms_of_an_if_do_not_overlap()
  local stat = assert(clean("if a then b() elseif c then d() else e() end").chunk.body.stats[1])
  assert((stat.kind == "If"))
  local else_body = stat.else_body
  assert(else_body ~= nil)
  local one, two = assert(stat.arms[1]), assert(stat.arms[2])
  assert(one.last < two.first, "an arm ends at its `elseif` and the next begins after it")
  assert(two.last < else_body.first, "the last arm ends at `else`")
end

local function test_the_inner_type_ends_at_the_token_that_closes_two_lists()
  local t = assert(the_local("local x: A<B<C>>").types[1])
  assert((t.kind == "TypeName"))
  local inner = assert(t.args[1])
  assert((inner.kind == "TypeName"))
  assert(inner.last == t.last, "both end at the one `>>`")
end

local function test_a_function_with_a_colon_or_a_long_path_is_a_function_statement_in_the_tree()
  local colon = parse("function R:m() end")
  assert(assert(colon.errors[1]).code == "method_in_record")
  assert(Dump.dump(assert(colon.chunk.body.stats[1])) == "(Function [(Name \"R\") (Name \"m\")] _ (Fn _ _ (Block)))", "still a Function")
end

local function test_every_code_is_catalogued_once_with_the_lexers_first()
  local seen: mut {string: boolean} = {}
  for _, code in ipairs(Parser.codes) do
    assert(seen[code] ~= true, "twice: " .. code)
    seen[code] = true
  end
  for i, code in ipairs(Lexer.codes) do
    assert(tostring(Parser.codes[i]) == tostring(code), "the lexer's codes come first: " .. code)
  end
  assert(#Parser.codes > #Lexer.codes)
end

local function test_a_node_of_no_token_is_empty_at_the_token_it_stands_before()
  local parsed = parse("local x =\nlocal y = 1")
  local stat = assert(parsed.chunk.body.stats[1])
  assert((stat.kind == "Local"))
  local missing = assert(stat.values[1])
  assert((missing.kind == "Error"))
  local span = Ast.span(parsed.chunk, missing)
  assert(span.y == 2 and span.x == 1 and span.yend == 2 and span.xend == 0, "empty before `local`")
end

--- `require` is a special form: a call by its name, a `pcall` that takes it first, and a field or key named `require`
--- are all fine; a parenthesised literal is a literal.
local function test_require_as_a_special_form_accepts_only_its_direct_uses()
  local chunk = clean("local a = require((\"m.one\"))\nlocal ok = pcall(require, \"m.two\")\nlocal t = { require = 1 }\n" ..
      "local u = t.require\nlocal v = t:require()\nreturn a, ok, u, v").chunk
  local modules: mut {string} = {}
  for _, r in ipairs(chunk.requires) do
    modules[#modules + 1] = r.module
  end
  same(table.concat(modules, " "), "m.one m.two", "requires")
end
