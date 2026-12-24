--- The codes of the lexer ([`lang.lexer`]), the parser ([`lang.parser`]), the scope builder ([`lang.scopes`]) and the
--- generator ([`lang.codegen`]), each stage's enum and the rule behind each code, as [`lang.check_codes`] holds them for
--- the checker's: the rule the code stands for, why the language holds it, and the fix with the placeholders `<...>` the
--- error fills from the program. Each module's `codes` is read from its rows. `cosmic docs <code>` and the error read
--- alike ([`internal.build.error_catalog`]).
--- @computes
local record SyntaxCodes
  --- The lexer's codes ([`lang.lexer`]'s `Code`). Every code is a lexical error and sets the fields of its `Error`.
  enum LexerCode
    -- a label `::name::` (the parser refuses a `goto`)
    "label_or_goto"
    -- a long comment `--[[ ... ]]`
    "long_comment"
    -- a long comment with no closing bracket: the token runs to the end
    "unterminated_long_comment"
    -- a `_` between digits: the token is the number without it
    "digit_separator"
    -- a hexadecimal float: the token is the number
    "hex_float"
    -- a hexadecimal integer of more than 64 bits: the token is the number Lua makes of it
    "hex_wraps"
    -- a numeral Lua reads as one token and cannot convert
    "malformed_number"
    -- a short string with no closing quote before the end of its line
    "unterminated_string"
    -- a long string with no closing bracket: the token runs to the end
    "unterminated_long_string"
    -- a backslash in a short string that is no escape, or a malformed one
    "bad_escape"
    -- a byte, or a run of non-ASCII bytes, that begins no token
    "stray_byte"
    -- source bytes that are not UTF-8 text, where the first is
    "invalid_utf8"
  end

  --- The parser's codes ([`lang.parser`]'s `Code`): the lexer's ([`LexerCode`]) come first, since the parser reports
  --- them too, then its own.
  enum ParserCode
    "label_or_goto" "long_comment" "unterminated_long_comment"
    "digit_separator" "hex_float" "hex_wraps" "malformed_number" "unterminated_string"
    "unterminated_long_string" "bad_escape" "stray_byte" "invalid_utf8"
    -- a long string ended by a closing bracket within the text it was to hold
    "long_string_ended"
    -- a `;` between the items of a table, which `,` separates
    "semicolon"
    -- a reserved word where a name stands
    "reserved_word"
    -- `T | nil`, which is `T?`
    "nil_union"
    -- a method in a `record` or an `interface`, or `function R:m()`
    "method_in_record"
    -- `continue` or `break` outside a loop of its own function
    "continue_outside_loop" "break_outside_loop"
    -- a `continue` in a `repeat` that skips a local the `until` reads
    "continue_skips_local"
    -- a closer missing: the message names the opener and its line
    "unclosed"
    -- any other token missing or in the wrong place
    "expected_token" "expected_name" "expected_expression" "expected_type"
    -- a token no statement begins with
    "unexpected_token"
    -- an expression statement that is no call, and an assignment to what is no place
    "not_a_statement" "bad_target"
    -- a statement after `return`, and a `return` that has none to end
    "statement_after_return"
    -- `T??`, `a is B is C`, and `is` with a union or an optional type
    "chained_optional" "chained_is" "is_union"
    -- `function f()` as a global, `record R` with no `local`, `function a.b.c()`
    "bare_function" "bare_declaration" "function_path"
    -- `global` in a program; `userdata` outside a record of a declaration file
    "global_in_program" "userdata_in_program"
    -- a field declared twice outside the overloads of a declaration file
    "duplicate_field"
    -- a function body, or a statement of no declaration, in a declaration file
    "body_in_declaration" "statement_in_declaration"
    -- the cut forms: `mut` of what is no collection, `f"s"`, `T...`, `? T`, a `readonly` field,
    -- a tuple type, a bare `function` type,
    -- `metamethod`, several supertypes, a type parameter on a function
    -- literal, an attribute that is not `const` or `close`
    "mut_needs_collection" "string_call" "call_on_new_line" "variadic_type" "optional_type" "tuple_type" "readonly_field"
    "bare_function_type" "metamethod" "several_supers"
    "generic_function_literal" "bad_attribute"
    -- `f<T>(x)`, a call with a type argument; a record type in braces whose key is no name, or names a field twice
    "type_argument" "inline_record"
    -- an `if` expression with no `else`
    "if_needs_else"
    -- a method whose first parameter is not `self`, and a method named as if outside its class
    "method_needs_self" "method_path"
    -- a second `<close>` local in one declaration
    "close_repeated"
    -- a comma with nothing after it in a list of parameters
    "trailing_comma"
    -- `match v do | T x then ... end`, a statement that was in cosmic's grammar
    "match_statement"
    -- `obj:goto()`, a method call by a word Lua 5.5 reserves
    "reserved_method"
    -- a suffix on what is not a name or a parenthesis
    "suffix_needs_parens"
    -- a type declaration in an `interface`, `local type X = record`, a narrowing among other return items
    "nested_in_interface" "old_type_declaration" "narrowing_return"
    -- blocks, expressions or types nested past `MAX_NESTING`
    "too_deep"
    -- `require(name)` or `pcall(require, name)` with a name that is no string literal
    "computed_require"
    -- `require` read as a value: aliased, parenthesised or passed anywhere but as the first argument of `pcall`
    "require_value"
    -- `local schema Name = <exp>` whose expression is no constant text
    "schema_not_constant"
    -- a template literal of [`Template.text`] the template compiler refuses (internal/build/template_lower.tl)
    "template_refused"
  end

  --- The scope builder's codes ([`lang.scopes`]'s `Code`).
  enum ScopesCode
    -- a name that no binding and no declared global holds
    "unknown_variable"
    -- a type name that no binding, declared global or primitive holds
    "unknown_type"
    -- a declaration whose name is already visible
    "shadows"
    -- an assignment to a `<const>` or `<close>` variable or a loop's control variable
    "const_assigned"
    -- a type used as a value
    "not_a_value"
    -- a variable, parameter or function used as a type
    "not_a_type"
    -- a narrowing return that names no parameter
    "unknown_parameter"
    -- `_ENV` declared or assigned
    "env_reserved"
    -- a type declared with the name of a primitive type
    "primitive_type_name"
  end

  --- The generator's codes ([`lang.codegen`]'s `Code`): what it refuses to write.
  enum GeneratorCode
    -- a `class` declared inside another type, which has no table of its own at run time
    "class_nested_refused"
  end

  --- The rule behind a code of type `C`.
  record Row<C>
    code: C
    --- The rule, named for what it holds.
    rule: string
    --- Why the language holds it.
    why: string
    --- What the fix says, with the placeholders `<...>` the error fills from the program.
    fix: string
  end

  --- The rule behind each of the lexer's codes, in the order of [`LexerCode`].
  lexer: {Row<LexerCode>}
  --- The rule behind each code the parser alone emits, in the order of [`ParserCode`] after the lexer's.
  parser: {Row<ParserCode>}
  --- The rule behind each of the scope builder's codes, in the order of [`ScopesCode`].
  scopes: {Row<ScopesCode>}
  --- The rule behind each of the generator's codes, in the order of [`GeneratorCode`].
  generator: {Row<GeneratorCode>}

  --- The fix of the row of `code`, for an emit site that adds nothing to it. It raises where no row has the code or
  --- the row's fix has a placeholder `<...>`, which the site fills from the program.
  fix: function(code: string): string
end

local GRAMMAR <const> = "the syntactic grammar"
local LEFT_OUT <const> = "what the grammar leaves out"
local LEXICAL <const> = "the lexical grammar"
local NAMESPACE <const> = "one namespace, a space per binding"

SyntaxCodes.lexer = {
  {
    code = "label_or_goto", rule = LEFT_OUT,
    why = "a label and a `goto` have no form but the `continue` that replaces `goto continue`",
    fix = "delete the label, and write `continue` where a `goto <label>` skipped the rest of a pass of a loop; restructure " ..
      "any other jump with an `if` around the code to skip, or move the code into a function and `return` from it",
  },
  {
    code = "long_comment", rule = LEFT_OUT,
    why = "a long comment `--[[ ... ]]` has no form: a comment is a line comment",
    fix = "write each line of the comment after its own `--`",
  },
  {
    code = "unterminated_long_comment", rule = LEXICAL,
    why = "a long comment without its closing bracket runs to the end of the file and hides every statement after it",
    fix = "close the comment with the bracket that opened it, or write it as line comments",
  },
  {
    code = "digit_separator", rule = LEFT_OUT,
    why = "a `_` between digits is another spelling of the same number, which Lua does not read",
    fix = "write the number without `_`: `<digits>`",
  },
  {
    code = "hex_float", rule = LEFT_OUT,
    why = "a hexadecimal float is a number whose value a reader cannot see, and the language has no use for it",
    fix = "write the value in decimal: `<value>`",
  },
  {
    code = "hex_wraps", rule = LEXICAL,
    why = "an integer has 64 bits, and Lua drops the higher digits of a hexadecimal numeral in silence, so the value is not the " ..
      "one written",
    fix = "write at most 16 hexadecimal digits after `0x`, or the text of the digits as a string",
  },
  {
    code = "malformed_number", rule = LEXICAL,
    why = "Lua reads the numeral as one token and cannot convert it, so it has no value",
    fix = "write a decimal or hexadecimal numeral Lua can convert, with no letters after its digits",
  },
  {
    code = "unterminated_string", rule = LEXICAL,
    why = "a short string ends on its line, so a quote left out takes the rest of the line into the string",
    fix = "close the string with the quote it opened with, or write a long string `[[...]]` for text across lines",
  },
  {
    code = "unterminated_long_string", rule = LEXICAL,
    why = "a long string without its closing bracket runs to the end of the file and hides every statement after it",
    fix = "close the string with the bracket that opened it",
  },
  {
    code = "bad_escape", rule = GRAMMAR,
    why = "a backslash that is no escape of a short string is a mistake in the program, found where it is written",
    fix = "write one of the escapes (`\\n`, `\\t`, `\\\\`, `\\\"`, `\\'`, `\\xXX`, `\\ddd`, `\\u{XXX}`, `\\z`), or double the " ..
      "backslash to write one",
  },
  {
    code = "stray_byte", rule = LEXICAL,
    why = "a byte that begins no token is no part of the language, so the rest of the line cannot be read",
    fix = "delete it, or write it inside a string",
  },
  {
    code = "invalid_utf8", rule = LEXICAL,
    why = "source is UTF-8 text, so a byte that is not part of a character leaves a reader, and a column, with no meaning",
    fix = "save the file as UTF-8, or write the byte as an escape inside a string",
  },
}

SyntaxCodes.parser = {
  {
    code = "long_string_ended", rule = GRAMMAR,
    why = "a long string ends at the first closing bracket of its level, so a text that holds one (a file's text with a " ..
      "`[[ ... ]]` in it) is cut short there, and the rest of it is read as code",
    fix = "write the outer string with a bracket that its text does not hold: `[=[ ... ]=]`",
  },
  {
    code = "semicolon", rule = LEFT_OUT,
    why = "the items of a table are separated by `,`, so a `;` there is a second spelling of what is already written; " ..
      "a `;` may end a statement, as in Lua, and `cosmic fix` deletes it",
    fix = "write `,`: the items of a table are separated by `,`, and a `;` only ends a statement",
  },
  {
    code = "reserved_word", rule = GRAMMAR,
    why = "a reserved word begins a statement or an expression, so a name that is one could not be told from the grammar",
    fix = "rename <what>, for example `<name>_`; the word stays legal as a field name: `t.<word>`, `s:<word>(x)`",
  },
  {
    code = "nil_union", rule = LEFT_OUT,
    why = "a type that may be nil is written `T?`, one spelling, so `T | nil` is not a second",
    fix = "write `<type>?`",
  },
  {
    code = "method_in_record", rule = LEFT_OUT,
    why = "a method is declared in a class, with `function name(self, ...)`, and a record or interface declares it as a " ..
      "field whose function names its receiver",
    fix = "write `class` in place of `record` and declare the method inside it as `function <method>(self, ...)`, or declare " ..
      "it as a field: `<method>: function(self: <type>, ...): <result>`",
  },
  {
    code = "continue_outside_loop", rule = GRAMMAR,
    why = "`continue` skips the rest of a pass of the loop around it, and outside a loop of its own function there is none",
    fix = "move it into the body of a `while`, `for` or `repeat` of the same function; to leave a function write `return`",
  },
  {
    code = "break_outside_loop", rule = GRAMMAR,
    why = "`break` leaves the loop around it, and outside a loop of its own function there is none",
    fix = "move it into the body of a `while`, `for` or `repeat`, or `return` to leave a function",
  },
  {
    code = "continue_skips_local", rule = GRAMMAR,
    why = "Lua cannot jump into the scope of a local, and the `until` of a `repeat` is inside the scope of the locals of its " ..
      "body, so a `continue` that skips a local the `until` reads has no place to go",
    fix = "wrap the code from `local <name>` to the end of the body in `do ... end`, or declare <name> before the `repeat`",
  },
  {
    code = "unclosed", rule = GRAMMAR,
    why = "a closer is missing, so the program ends inside a construct",
    fix = "write `<closer>` where the <construct> on line <n> ends, or delete its `<opener>`",
  },
  {
    code = "expected_token", rule = GRAMMAR,
    why = "a token the grammar needs is missing or in the wrong place, so the rest of the statement is not read",
    fix = "write the token the message names (`then`, `do`, `end`, `)`, `,`) just before the token found, or delete the token found if it belongs to no statement here",
  },
  {
    code = "expected_name", rule = GRAMMAR,
    why = "the program has no name where the grammar needs one",
    fix = "write a name: letters, digits and `_`, not beginning with a digit, and not a reserved word",
  },
  {
    code = "expected_expression", rule = GRAMMAR,
    why = "the program has no expression where the grammar needs one",
    fix = "write a value: a name, a number, a string, `nil`, `true`, `false`, a table `{ ... }`, a call, or " ..
      "`function(...) ... end`",
  },
  {
    code = "expected_type", rule = GRAMMAR,
    why = "the program has no type where the grammar needs one",
    fix = "write a type: a name like `string` or `Reader`, `{T}`, `{K: V}`, `function(x: T): U`, `nil`, `true` or `false`",
  },
  {
    code = "unexpected_token", rule = GRAMMAR,
    why = "a token no statement begins with is a mistake of the program",
    fix = "delete it, or write the statement it belongs to",
  },
  {
    code = "not_a_statement", rule = GRAMMAR,
    why = "an expression that is no call is no statement, and an assignment to what is no place assigns nothing",
    fix = "call it, assign it (`local x = ...`), or delete it",
  },
  {
    code = "bad_target", rule = GRAMMAR,
    why = "an assignment to what is no place assigns nothing",
    fix = "assign to a name, a field `t.k` or an index `t[k]`",
  },
  {
    code = "statement_after_return", rule = GRAMMAR,
    why = "a statement after `return` never runs, and a `return` that has no statement to end is a mistake of the program",
    fix = "move the `return` to the end of the block, or write `do return end` to leave early",
  },
  {
    code = "chained_optional", rule = LEFT_OUT,
    why = "`T?` already admits nil, so a second `?` says nothing",
    fix = "write a single `?`",
  },
  {
    code = "chained_is", rule = GRAMMAR,
    why = "`a is B` is a boolean, so `a is B is C` tests a boolean and not `a`",
    fix = "test each apart: `a is B and a is C`",
  },
  {
    code = "is_union", rule = GRAMMAR,
    why = "`is` tests one type, and a union or an optional is several at once",
    fix = "test each type apart: `x is A or x is B`; for a value that may be nil write `x ~= nil and x is A`",
  },
  {
    code = "bare_function", rule = LEFT_OUT,
    why = "`function f()` with no `local` declares a global, which reaches other modules by no `require`",
    fix = "write `local function <name>(...)`; a module shares a function by returning it for others to `require`",
  },
  {
    code = "bare_declaration", rule = LEFT_OUT,
    why = "`record R` with no `local` declares a type that nothing scopes",
    fix = "write `local <kind> <name>`; a module shares a type by returning it for others to `require`",
  },
  {
    code = "function_path", rule = LEFT_OUT,
    why = "`function a.b.c()` with a path longer than a record and a name has no form: a function is declared on a record " ..
      "or class, or is local",
    fix = "assign the function to the field: `<path> = function(...) ... end`",
  },
  {
    code = "global_in_program", rule = LEFT_OUT,
    why = "`global` declares a name for every module, which reaches them by no `require`: what a build caches and the order it " ..
      "checks modules in are read from requires alone",
    fix = "write `local`; a module shares a value by returning it for others to `require`",
  },
  {
    code = "userdata_in_program", rule = LEFT_OUT,
    why = "`userdata` declares a value made by C, which only a declaration file may do",
    fix = "delete it; a program's types are tables, and a userdata type is declared in a `.d.tl` file",
  },
  {
    code = "duplicate_field", rule = GRAMMAR,
    why = "a field declared twice outside the overloads of a declaration file leaves one of them unreachable",
    fix = "delete one, or give both a function type to declare overloads in a declaration file",
  },
  {
    code = "body_in_declaration", rule = GRAMMAR,
    why = "a declaration file declares types and values and has no code to run",
    fix = "declare the function's type: `<name>: function(x: T): U`",
  },
  {
    code = "statement_in_declaration", rule = GRAMMAR,
    why = "a declaration file declares types and values and has no code to run",
    fix = "declare types and values: `local record R ... end`, `global f <const> = ...`, `local x = require(\"m\")`, and end " ..
      "with `return Name`",
  },
  {
    code = "mut_needs_collection", rule = LEFT_OUT,
    why = "`mut` marks a collection the callee may change, and no other type has elements to change",
    fix = "write `mut {T}` or `mut {K: V}`; a field that is reassigned is `mut <name>: T`",
  },
  {
    code = "string_call", rule = LEFT_OUT,
    why = "`f 'x'` and `f [[x]]` have no form: a call has parentheses",
    fix = "put the string in parentheses: `<callee>(<string>)`",
  },
  {
    code = "call_on_new_line", rule = LEFT_OUT,
    why = "Lua reads a `(` that begins a line after a name, a call or a `)` as a call of it, where the line looks like a statement of its own",
    fix = "for the call, write the `(` on the line where `<value>` ends; for a statement of its own, end the one before it with `;`",
  },
  {
    code = "variadic_type", rule = LEFT_OUT,
    why = "a rest parameter is written `...: T`, one spelling, so `T...` is not a second",
    fix = "write the rest parameter `...: <type>`",
  },
  {
    code = "optional_type", rule = LEFT_OUT,
    why = "a parameter is made omittable by its name, `name?: T`, one spelling, so `? T` is not a second",
    fix = "write `<name>?: <type>`, naming the parameter",
  },
  {
    code = "tuple_type", rule = LEFT_OUT,
    why = "a tuple type has no form: a function answers values or a record answers a record",
    fix = "write a record with a field for each position, or `{A | B}` for an array of either",
  },
  {
    code = "readonly_field", rule = LEFT_OUT,
    why = "a field is fixed unless it is declared `mut`, so `readonly` says nothing a field does not",
    fix = "delete `readonly`: write `<field>: <type>`",
  },
  {
    code = "bare_function_type", rule = LEFT_OUT,
    why = "`function` alone says nothing of its parameters or results, so a caller could not be checked",
    fix = "write the signature: `function(x: T): U`, and `function()` for a function with no parameters",
  },
  {
    code = "metamethod", rule = LEFT_OUT,
    why = "a metamethod is a field of the record or a method of the class that has it, and needs no word of its own",
    fix = "write the field without `metamethod`: `<name>: function(self: T)`, or a method `function <name>(self)` of a class",
  },
  {
    code = "several_supers", rule = LEFT_OUT,
    why = "a type implements one interface, and an interface that extends several is itself an interface",
    fix = "write one interface after `is`; a new interface that extends both can be implemented instead",
  },
  {
    code = "generic_function_literal", rule = LEFT_OUT,
    why = "a type parameter on a function literal has no form: the generic function is a declaration, and its literal takes " ..
      "the types of the declaration",
    fix = "declare a generic function with `local function <name><T>(...)`, or write the literal without `<T>`",
  },
  {
    code = "bad_attribute", rule = LEFT_OUT,
    why = "an attribute other than `<const>` and `<close>` (`<total>`) has no form in cosmic's grammar, so the program is " ..
      "not one",
    fix = "write `<const>` for a local that is not reassigned or `<close>` for one that is closed at the end of its block",
  },
  {
    code = "type_argument", rule = LEFT_OUT,
    why = "a call names no type: the arguments and the type its result is given decide a generic function's types, and " ..
      "`f<T>(x)` already reads as the comparisons `f < T > (x)`",
    fix = "call it with its arguments alone: they and the type the result is given say the type (`local v: T = f(x)`)",
  },
  {
    code = "inline_record", rule = LEFT_OUT,
    why = "a record type in braces names each field once (`{ a: A, b?: B }`): a key that is a type is a map's, and a map " ..
      "has one key type and one value type (`{K: V}`)",
    fix = "write a name before each `:`, once each, or `{K: V}` for a map",
  },
  {
    code = "if_needs_else", rule = GRAMMAR,
    why = "an `if` that gives a value gives one on every path, so it has an `else`",
    fix = "write `else <value>` before `end`; to run statements on a condition, write an `if` statement",
  },
  {
    code = "method_needs_self", rule = GRAMMAR,
    why = "a method of a class takes its receiver as `self`, without a type, so a caller reads it as `obj:name()`",
    fix = "write `function <name>(self, ...)`",
  },
  {
    code = "method_path", rule = GRAMMAR,
    why = "a method is named by its own name inside its class, and the class is the one it is written in",
    fix = "write `function <method>(self, ...)`: drop `<owner>.` and write `self` as the first parameter",
  },
  {
    code = "close_repeated", rule = GRAMMAR,
    why = "a declaration of several locals holds at most one `<close>`, as Lua 5.4 reads it: the Lua written for two would not load",
    fix = "declare each `<close>` local in a statement of its own",
  },
  {
    code = "trailing_comma", rule = GRAMMAR,
    why = "a comma separates two items, so one with nothing after it is a mistake",
    fix = "delete the `,` before the closer",
  },
  {
    code = "match_statement", rule = LEFT_OUT,
    why = "an `if` says the same: `v is T` narrows `v` in its branch, and a function whose every branch returns is refused " ..
      "where a type or an enum member has none",
    fix = "write `if v is T then ... elseif v is U then ... end`, or test the tag (`v.kind == \"a\"`)",
  },
  {
    code = "reserved_method", rule = GRAMMAR,
    why = "Lua 5.5 reserves the word, so `obj:<word>()` is not read as a call",
    fix = "call it as a field of the object: `obj[\"<word>\"](obj, ...)`, or rename the method",
  },
  {
    code = "suffix_needs_parens", rule = GRAMMAR,
    why = "only a name or a parenthesized expression takes a call, an index or a field, as in Lua",
    fix = "write `(<expression>)` and then the suffix",
  },
  {
    code = "nested_in_interface", rule = GRAMMAR,
    why = "an interface holds fields only, so a type declared inside it would have no owner but a list of fields",
    fix = "declare the type before the interface, and name it in the type of a field",
  },
  {
    code = "old_type_declaration", rule = LEFT_OUT,
    why = "a record, interface, class or enum is declared with its own word, one spelling, so `type X = record` is not a second",
    fix = "write `<scope> <kind> <name> ... end`",
  },
  {
    code = "narrowing_return", rule = GRAMMAR,
    why = "a function that narrows its argument returns the narrowing and nothing else, so a caller reads one test",
    fix = "write the narrowing alone, `v is T` or `asserts v is T`, and return the other values by another function",
  },
  {
    code = "too_deep", rule = GRAMMAR,
    why = "blocks, expressions and types nest to a depth the readers of a program (and the parser's own stack) can follow",
    fix = "split the code: name an inner expression with a `local`, or move an inner block into a function",
  },
  {
    code = "computed_require", rule = LEFT_OUT,
    why = "the build reads a module's dependencies from the literal names handed to `require` and to `pcall(require, ...)`, " ..
      "so a name computed at run time is a module that no key, closure or sealed program holds",
    fix = "write the name as a string literal, `require(\"<module>\")` or `pcall(require, \"<module>\")`; to choose between " ..
      "modules, require each by its literal name and pick from a table",
  },
  {
    code = "require_value", rule = LEFT_OUT,
    why = "`require` is a special form of the build, read where it is called directly or handed to `pcall` as its first " ..
      "argument, so a `require` kept in a variable, in parentheses or in another call's arguments is a load the build cannot see",
    fix = "call it by name, `require(\"<module>\")`, or write `pcall(require, \"<module>\")`; to choose between modules, " ..
      "require each by its literal name and pick from a table",
  },
  {
    code = "schema_not_constant", rule = LEFT_OUT,
    why = "the checker reads a schema's DDL where it is written, to read the SQL its handles are sent, so the DDL is " ..
      "text the checker knows: string literals, `<const>` locals of the same block given them, and the `ddl` of " ..
      "another schema, joined with `..`",
    fix = "write string literals, `<const>` locals of the same block given them, and the `ddl` of another schema " ..
      "(`Other.ddl`, `module.Other.ddl`), joined with `..`",
  },
  {
    code = "template_refused", rule = GRAMMAR,
    why = "the build turns the template of a `Template.text` call into code before the checker reads it, so a template " ..
      "it cannot read is refused where it is written, not when the program runs",
    fix = "write the template as the reason says: `{{.field}}`, `{{if .x}}..{{end}}`, `{{range .list}}..{{end}}`, " ..
      "`{{with .x}}..{{end}}`, and `{{\"{{\"}}` for a literal `{{`",
  },
}

SyntaxCodes.scopes = {
  {
    code = "unknown_variable", rule = "a program declares no globals of its own",
    why = "a name that no binding and no declared global holds reads nil at run time, so the typo is found where it is " ..
      "written",
    fix = "declare it with `local <name> = ...` above this use, or require its module with `local <name> = " ..
      "require(\"...\")`; a program declares no globals of its own",
  },
  {
    code = "unknown_type", rule = "types may be declared later in a signature or a type",
    why = "a type name that no binding, declared global or primitive holds names no type",
    fix = "declare it above with `local record <name> ... end`, `local enum <name> ... end` or `local type <name> = ...`, or " ..
      "import it with `local type <name> = require(\"...\")`",
  },
  {
    code = "shadows", rule = "a name is declared once where it is visible",
    why = "a declaration whose name is visible hides the earlier one, and a reader takes the first for the second",
    fix = "rename the new <name>; the old one, declared at <place>, stays visible under its own name",
  },
  {
    code = "const_assigned", rule = "read-only",
    why = "an assignment to a `<const>` or `<close>` variable or a loop's control variable is refused by Lua 5.5, and the " ..
      "checker says why before the compiler does",
    fix = "declare <name> without `<const>` if it changes, or assign a new local",
  },
  {
    code = "not_a_value", rule = NAMESPACE,
    why = "a type used as a value is the table of its functions, which the program cannot use as a value of the type",
    fix = "write <name> where a type goes (`x: <name>`) and a variable or a literal where a value goes",
  },
  {
    code = "not_a_type", rule = NAMESPACE,
    why = "a parameter, a loop variable, a function or a local that holds no module names no type",
    fix = "declare the type instead of the variable: `local type <name> = <module>.<type>`",
  },
  {
    code = "unknown_parameter", rule = NAMESPACE,
    why = "a narrowing return tells callers what to assume of one of the function's parameters, so it names one",
    fix = "write the name of a parameter before `is`: `v is T` or `asserts v is T` for a parameter `v`",
  },
  {
    code = "env_reserved", rule = NAMESPACE,
    why = "`_ENV` is the environment of Lua's own globals, which a program does not have, so a program neither declares " ..
      "nor assigns it",
    fix = "name it something other than `_ENV`: a program has no environment table to replace, so it never needs the name",
  },
  {
    code = "primitive_type_name", rule = NAMESPACE,
    why = "a primitive type name is never a binding, so a type declared with one would be unreachable",
    fix = "rename the <kind>, for example to `<Name>`: in a type, `<name>` always means the primitive",
  },
}

SyntaxCodes.generator = {
  {
    code = "class_nested_refused", rule = "what the generator writes",
    why = "a `class` has a table of its own at run time, which a class declared inside another type would have no place for",
    fix = "declare the class at the top level of the file, and name it in the type of the field that holds it",
  },
}

local function fixes_of(): {string: string}
  local made: mut {string: string} = {}
  for _, row in ipairs(SyntaxCodes.lexer) do
    made[row.code] = row.fix
  end
  for _, row in ipairs(SyntaxCodes.parser) do
    made[row.code] = row.fix
  end
  for _, row in ipairs(SyntaxCodes.scopes) do
    made[row.code] = row.fix
  end
  for _, row in ipairs(SyntaxCodes.generator) do
    made[row.code] = row.fix
  end
  return made
end

local FIXES <const> = fixes_of()

--- Whether `fix` has a placeholder `<...>`: an attribute `<const>` or `<close>` is Lua's own text.
local function placeholder(fix: string): boolean
  for word in fix:gmatch("<([%w_ ]+)>") do
    if word ~= "const" and word ~= "close" then
      return true
    end
  end
  return false
end

function SyntaxCodes.fix(code: string): string
  local fix = FIXES[code]
  if fix == nil then
    error("syntax codes: no row has the code " .. string.format("%q", code), 2)
  elseif placeholder(fix) then
    error("syntax codes: the fix of " .. string.format("%q", code) .. " has a placeholder, which the site fills", 2)
  end
  return fix
end

return SyntaxCodes
