--- The codes of the checker's expression errors ([`lang.check`]), and
--- the rule behind each. An error has a [`Codes.Code`], the place at fault,
--- what is wrong in one line, and the change that fixes it written against
--- the program's own names. A [`Codes.Row`] is the rule a code stands for,
--- which `cosmic docs <code>` and the error read alike: the rule as the
--- language names it, why the language holds it, and the fix with the
--- placeholders `<...>` the error fills from the program.
---
--- `float_key`, `array_of_optional` and `param_untyped` are also the codes
--- of [`lang.declarations`]: this catalog copies their rows from that one.
local Declarations = require("lang.declarations")
local Scopes = require("lang.scopes")

local record Codes
  --- What an error is, so that a reader does not parse its `msg`.
  enum Code
    -- the relation
    -- a value whose type is not below the type wanted
    "not_assignable"
    -- a value that may be nil where one that is not is wanted
    "nil_not_allowed"
    -- an index read used where the element is wanted
    "index_may_be_nil"
    -- a view where a `mut` collection is wanted
    "view_as_mut"
    -- two `mut` collections whose elements are two types
    "invariant_mut"
    -- a record where a map is wanted, or a map where a record is
    "record_as_map"
    -- a declaration used as a value where a value of it is wanted, or the reverse
    "declaration_value"
    -- untrusted data operated on, or a value stored as untrusted data
    "any_use"
    -- writes
    -- an index of a view assigned
    "view_written"
    -- a field that is not `mut` assigned
    "field_fixed"
    -- an index write that is not an append
    "array_hole"
    -- a literal position below 1 given to `table.insert`
    "insert_position"
    -- a number as an index or key
    "float_key"
    -- names and members
    -- a field the record lacks
    "field_unknown"
    -- `m.k` on a map
    "map_field"
    -- `r[k]` on a record with a key that names no field
    "record_index"
    -- a value that has no fields, indexed
    "not_indexable"
    -- a value that is no function, called
    "not_callable"
    -- an overloaded function used as a value
    "overload_value"
    -- a method of an interface read as a value, or called as a field
    "interface_method_value"
    -- a function of a declaration read as the module loads, before the statement that defines it has run
    "static_before_definition"
    -- calls and returns
    -- too few or too many arguments
    "arity"
    -- no overload takes the arguments
    "overload_none"
    -- a type parameter of a generic function that nothing at the call fixes
    "cannot_infer"
    -- a type parameter that two arguments make two types
    "infer_conflict"
    -- a type argument that lacks the interface its parameter is bounded by
    "bound_unmet"
    -- a return of the wrong number of values
    "return_arity"
    -- a return in a function that returns nothing, or never
    "return_unexpected"
    -- a call that returns nothing, used as a value
    "no_value"
    -- a call with several return lists, used as a value
    "alternatives_as_value"
    -- a call with several return lists, as a statement that drops which one it returned
    "failure_ignored"
    -- a call of the library that does nothing but answer a value, as a statement that drops it
    "value_unused"
    -- more or fewer values than names or targets
    "value_count"
    -- `...` in a function that has no rest parameter
    "vararg_outside"
    -- a `local` with no type and no value
    "local_untyped"
    -- a parameter with no type where no function type gives one
    "param_untyped"
    -- operators
    -- a condition that is not a boolean or an optional
    "condition_type"
    -- `or` or `and` of a mix the language refuses
    "or_mix"
    -- `c and x or y`
    "and_ternary"
    -- two operators whose order a reader must remember, with no parentheses
    "mixed_operators"
    -- `..` of what is not a string
    "concat_type"
    -- an operand an operator does not take
    "operand_type"
    -- `==` of two types that cannot be equal
    "compare_disjoint"
    -- a condition that a test before it, in the same words, decided
    "condition_repeated"
    -- an operator on a type variable
    "generic_op"
    -- `e as T`
    "cast_refused"
    -- `is` on a type a run-time tag cannot tell
    "is_on_record"
    -- `is` of a type the value cannot have
    "is_disjoint"
    -- a literal or an `is` of a class of another module
    "class_scope"
    -- a `<close>` local that holds neither nil nor a class that declares `__close`
    "close_not_closable"
    -- a call of `setmetatable`
    "setmetatable_call"
    -- a string literal that is not a member of the enum wanted
    "enum_member"
    -- table literals and joins
    -- a field the record needs, left out of a literal
    "literal_missing"
    -- a field the record lacks, written in a literal
    "literal_unknown"
    -- a field or a key written twice in a literal, of any type
    "literal_repeated"
    -- a literal with no type to make it from
    "literal_needs_type"
    -- a literal that several members of a union could be
    "literal_ambiguous"
    -- items of the wrong shape for the type, or a type no literal makes
    "literal_shape"
    -- a spread `...r` that is not the first and only one, whose source is no record, or whose literal makes no record
    "literal_spread"
    -- arms or elements with no common type
    "arms_differ"
    -- the elements of an array literal that may be nil
    "array_of_optional"
    -- modules
    -- a `require` of a module the project lacks
    "require_unknown"
    -- a module that returns what no declaration describes
    "export_not_declared"
    -- an entry point that returns what the run cannot call with the command line's words
    "entry_signature"
    -- flow
    -- a function that returns values, or is declared `never`, whose end is reachable
    "missing_return"
    -- a local read before every path assigns it
    "not_assigned"
    -- a statement control cannot reach
    "unreachable"
    -- a value that may be nil because an assignment dropped what a test had shown
    "narrowing_dropped"
    -- a local assigned twice by one statement
    "assign_repeated"
    -- a generic `for` with a fourth expression after `in`, which Lua takes as the value to close
    "iterator_extra"
    -- a generic `for` that names more variables than its iterator returns values
    "iterator_variables"
    -- `for x in list do`, with no `ipairs`
    "list_loop"
    -- a numeric `for` whose bounds and step, as written, never count
    "loop_never_counts"
    -- a literal pattern, replacement, format or key table of the string library that Lua raises on
    "pattern_malformed"
    "format_malformed"
    "pack_malformed"
    "gsub_key"
    -- SQL sent to a handle of a `local schema`, read against it
    "sql_schema"
    "sql_refused"
    "sql_parameters"
    "sql_column"
    -- `is` on a parenthesized place, which narrows nothing
    "paren_is"
    -- a global with no declaration, or a require of a module that returns nothing the checker has a type for
    "unchecked_binding"
    -- a method called with `.` and its receiver named twice, `r.m(r)`
    "method_dot"
    -- a local, loop variable or match binding that nothing reads or assigns
    "unused_variable"
    -- a parameter that nothing reads or assigns
    "unused_argument"
    -- a function that nothing calls or reads, a recursive call apart
    "unused_function"
    -- a type (a record, interface, class, enum or alias, or a module that is one) that nothing names or reads
    "unused_type"
    -- a name that is assigned and never read
    "unread"
  end

  --- The call whose argument an error is about: set on an error filed for a value given to a parameter (a refusal by
  --- the parameter's type, in any code), so that a reader need not parse its message to know it is an argument's.
  record Argument
    --- The callee as the program writes it ([`Fs.read`], `f`, `obj:method`).
    callee: string
    --- The module that declares the callee where the checker knows it (the receiver's, or the module a field is read
    --- from), else "": a local or global function, or a callee whose declaration the checker did not see.
    module: string
    --- Which argument, as the message counts it: from 1, the receiver of a method call not among them.
    position: integer
  end

  --- A rewrite of the place an error is at that keeps what the program means and that the checker passes: the text
  --- to write before the place and after it (`tostring(` and `)`). A fixer ([`lang.rewrite`]) may make it unasked.
  record Rewrite
    before: string
    after: string
    --- Where the place's own text is replaced by this text, between `before` and `after`: the rewrite of `c and x or y`
    --- to its `if` expression replaces the place. Nil where the place's text stays.
    text?: string
    --- The place the rewrite edits where it is not the error's: the declaration of a view that is written, not the
    --- write. Nil for the error's place.
    place?: Scopes.Place
  end

  --- An error: the scope builder's, with the types it is about.
  record Error
    filename: string
    code: Code
    --- What is wrong, in one line.
    msg: string
    --- How to put it right, written against the program's own names.
    fix: string
    y: integer
    x: integer
    --- The byte the place begins at, from 1, and how many bytes it spans.
    offset: integer
    length: integer
    --- The second place the error involves: where a field is declared, where a name was first given.
    other?: Scopes.Place
    --- The types it is about, as the program spells them (`string?`, never `string | nil`).
    types: {string}
    --- Set when the error is a value refused by a parameter of a call; nil for any other.
    argument?: Argument
    --- Set where the error has one rewrite that puts it right with the meaning kept; nil where a fix needs a choice.
    rewrite?: Rewrite
    --- What the fix changes, where one change puts right each error of the code with this text: each write to one view
    --- names the view's declaration.
    cause?: string
  end

  --- The rule behind a code.
  record Row
    code: Code
    --- The rule, named as the language names it.
    rule: string
    --- Why the language holds it.
    why: string
    --- What the fix says, with the placeholders `<...>` the error fills from the program.
    fix: string
  end

  --- Every [`Code`], in the order the enum lists them: the codes of `catalog`.
  codes: {Code}

  --- The rule behind each code, in the order the enum lists them. A code that [`lang.declarations`] also has takes its row
  --- from there.
  catalog: {Row}

  --- The codes whose errors leave every type of the module known: of a name that nothing uses, and of the spelling of a call.
  spelling: {Code}

  --- The row of `code`.
  row: function(code: Code): Row?
end

local UNUSED_FIX <const> = "name it `_` or `_<name>` to say it is meant to be unused, or remove it"

--- The row of `code`, one of the codes [`lang.declarations`] also has, as that catalog words it.
local function shared(code: Codes.Code): Codes.Row
  local name = tostring(code)
  for _, r in ipairs(Declarations.catalog) do
    if tostring(r.code) == name then
      return { code = code, rule = r.rule, why = r.why, fix = r.fix }
    end
  end
  error("lang.declarations has no row of " .. name)
end

Codes.catalog = {
  {
    code = "not_assignable", rule = "the relation",
    why = "a value stands where a type is wanted only if its type is below it: nothing converts, widens or is " ..
      "assumed, so a wrong type is found where it is written and not where it fails",
    fix = "pass a <wanted>, or change the declaration to <got>; a `number` is converted with `math.tointeger(n)` or " ..
      "`math.floor(n)`",
  },
  {
    code = "nil_not_allowed", rule = "nil is its own type",
    why = "a type admits nil only as `T?` or a `name?: T` field, so a value that may be nil cannot be an operand, argument, " ..
      "index base or callee of a type that does not",
    fix = "test it (`if <value> == nil then return nil, why end`), take it with `<value>!`, or declare " ..
      "what receives it `T?`",
  },
  {
    code = "index_may_be_nil", rule = "an index read may be nil",
    why = "Lua returns nil for an index out of range. Only a test of the length against a literal shows an element " ..
      "(`#<xs> ~= 0` for `<xs>[1]`, until code runs that may shorten an array) and the index of a loop `for <i> = 1, " ..
      "#<xs> do` or `for <i> = #<xs>, 1, -1 do` (between a literal of 1 or more and the length, by a literal step, over a " ..
      "local that the body does not shorten), with the keys beside it " ..
      "that the bounds of the loop hold inside the array (`<xs>[<i> - 1]` and `<xs>[<i> + 1]` in `for <i> = 2, #<xs> - 1 " ..
      "do`), and an integer local `<i>` in the block of `if <i> >= 1 and <i> <= #<xs> then`, held to the rule of the " ..
      "loop's body. No other refinement " ..
      "proves it, since any other reference to the collection may change it between a test and the read",
    fix = "iterate with `for _, row in ipairs(<xs>)`, count the keys (`for <i> = 1, #<xs> do`, whose body reads " ..
      "`<xs>[<i>]` as a value while it calls nothing, shortens nothing and assigns neither `<xs>` nor `<i>`), test the " ..
      "index (`if <i> >= 1 and <i> <= #<xs> then`, a block held to the same), read it " ..
      "with `Array.at(<xs>, <i>)` (`cosmic.array`, which raises when it is missing) or `<xs>[<i>]!`, read it " ..
      "into a local and test it (`local row = <xs>[<i>] if row ~= nil then ... end`), or test the length " ..
      "(`if #<xs> ~= 0 then ... <xs>[1] ... end`). `<xs>[<i>] or <default>` turns an out-of-range read into a wrong value",
  },
  {
    code = "view_as_mut", rule = "collections are views unless declared mutable",
    why = "a `{T}` is a read-only view, and a callee that changes a collection declares `mut`, so a view is never " ..
      "passed as `mut`",
    fix = "declare <name> `mut <type>` where it is made or received, or pass a collection made `mut`",
  },
  {
    code = "invariant_mut", rule = "one variance per type constructor",
    why = "a callee could store another element type through a `mut` collection, so `mut {T}` accepts only " ..
      "`mut {T}`",
    fix = "pass a view, or declare the callee's parameter with the element type of the argument",
  },
  {
    code = "record_as_map", rule = "records are not maps",
    why = "a record's fields have types of their own, so a record is never passed where a map is wanted, nor a map " ..
      "where a record is",
    fix = "pass a value of the declared type, or declare a `{K: V}` for the data that is keyed",
  },
  {
    code = "declaration_value", rule = "compiler-written classes",
    why = "a declaration used as a value is the table of its functions, and a record or class value is made by a " ..
      "table literal typed as it or by a function that makes one. The table of a class is its metatable, so no " ..
      "program passes it for a value of the class. A module is not a value of its record, so a place typed with the " ..
      "record (a field `Seatbelt: Seatbelt`, an array `{Child}`, an assignment `Headers.Csp = Csp`) does not hold the " ..
      "module. A program requires the module where it uses it",
    fix = "make a value with a literal typed as <type>, or call a function of <type> that makes one. For a module, " ..
      "require it where it is used",
  },
  {
    code = "any_use", rule = "what any may do",
    why = "`any` is untrusted data: it is passed to a parameter declared `any` and tested, and nothing is read out " ..
      "of it or stored as it",
    fix = "validate it with a [`cosmic.shape`] validator or test its tag (`type(v) == \"string\"`), and use the checked value",
  },
  {
    code = "view_written", rule = "collections are views unless declared mutable",
    why = "an index of a view is never assigned: the owner of the collection may rely on what it holds",
    fix = "declare <name> `mut <type>`",
  },
  {
    code = "field_fixed", rule = "fields are fixed unless declared mutable",
    why = "a field is given its value by the literal that makes the value and is not assigned after, unless it is " ..
      "declared `mut`, so a read of a fixed field can be narrowed",
    fix = "declare `mut <field>: <type>` in <record>, or make a new <record>",
  },
  {
    code = "array_hole", rule = "index writes append, or overwrite what is there",
    why = "`t[#t + 1] = v` and `table.insert` grow an array, and `t[#t] = nil` and `table.remove` shorten it. A value that " ..
      "is not nil written at `1`, or at the index of a `for i = 1, #t do` or `for i = #t, 1, -1 do` that leaves the length of `t` alone, overwrites " ..
      "an element or appends to an empty array, as does the write of `a[i]` in every pass of a loop that counts " ..
      "`i` from 1 by 1 (`for i = 1, n` or `for i in ipairs(t)`) over a list `a` made from `{}` before the loop that " ..
      "nothing else names, in a statement of the body that no `continue` precedes, so no write makes a hole and `#`, " ..
      "`ipairs` and `table.insert` stay defined on a sequence. A value that is not nil written at an integer local `i` in " ..
      "the block of an `if` whose condition holds `i >= 1 and i <= #t` (either side of each comparison, `i > 0` or " ..
      "`i < #t` too) overwrites an element, where the condition and the block call no function but `math`'s, write no nil, write `t` at " ..
      "no other key and assign neither `t` nor `i`, and the write is not in a function the block makes. A value that is " ..
      "not nil written at `t[i]` where a test shows an element (`if t[i] ~= nil then`) of an array with no nil in it overwrites it, while no call that may " ..
      "shorten `t` comes between, so `t[i], t[j] = t[j], t[i]` swaps two elements that were tested. " ..
      "`table.move(a, f, e, t, b)` is the same write for a range of elements: it copies only " ..
      "elements `a` has when `f` is a literal of 1 or more and `e` is at most `#a`, and writes them at `1` or `#b + 1`",
    fix = "append with `<t>[#<t> + 1] = <v>` or `table.insert`, overwrite an element inside " ..
      "`if <t>[<i>] ~= nil then`, copy with `table.move(<a>, 1, #<a>, 1, <b>)` (or to " ..
      "`#<b> + 1`), remove with `table.remove`, or key a map `{integer: T}` for sparse data",
  },
  {
    code = "insert_position", rule = "index writes append, or overwrite what is there",
    why = "the first position of an array is 1, and `table.insert` raises for one below it",
    fix = "write `table.insert(xs, 1, v)` to put the value first",
  },
  shared("float_key"),
  {
    code = "field_unknown", rule = "a record has the fields it declares",
    why = "a read of a name the record does not declare is nil at run time, so the typo is found where it is written",
    fix = "write the field the record declares (<nearest>), or declare <field> in <record>",
  },
  {
    code = "map_field", rule = "records are not maps",
    why = "a map is read by `m[k]` and its keys are values, so `m.k` names a field a map does not have",
    fix = "write `<m>[\"<k>\"]`, or declare a record for the fields",
  },
  {
    code = "record_index", rule = "records are not maps",
    why = "a record type is not an index type: `r[k]` is legal only where `k` is a literal, an enum or a union of " ..
      "them naming fields of the record",
    fix = "write the field (`<r>.<field>`), or index a `{K: V}`",
  },
  {
    code = "not_indexable", rule = "a record has the fields it declares",
    why = "only a record, a class, an interface, a userdata record, a collection or a string has fields or " ..
      "elements to read",
    fix = "read a field of a record, class, interface or userdata, an element of a collection `{T}` or `{K: V}`, or a function of a string (`s:upper()`). Narrow a union to the member that has the field first",
  },
  {
    code = "not_callable", rule = "calls take functions",
    why = "a call runs the function its callee holds, which must be a function type. A value that is not, or is " ..
      "one of several, is not called. A method called through a union of records is one function when every member " ..
      "declares it the same once the receiver is the union, and one of several otherwise",
    fix = "call a function, or narrow the value to one function type first",
  },
  {
    code = "overload_value", rule = "overloads take the first match",
    why = "overloads exist in declarations only, and the call picks the first whose parameters accept the arguments, " ..
      "so a set of overloads has no type of its own to give a variable or a parameter",
    fix = "call it where you use it, or write a function of the one overload you mean",
  },
  {
    code = "interface_method_value", rule = "compiler-written classes",
    why = "a type that lists an interface declares each method with itself as the receiver, so a method read through " ..
      "the interface is the one function of the value's own class, and calling that with another implementer would run " ..
      "one class's code on another's fields. A method of an interface is called on its receiver, `v:m(...)`",
    fix = "call it as `<value>:<method>(...)`",
  },
  {
    code = "static_before_definition", rule = "compiler-written classes",
    why = "a `function R.m(...)` statement gives the table of R its function when it runs, in the order of the module, so a " ..
      "read of `R.m` or a call `v:m(...)` of a class that runs while the module loads, above that statement, finds nil. " ..
      "So does a function that reads it when the module calls that function, or hands it to code that may, as it loads",
    fix = "move the statement above the use, or use the function in a function that runs after the module has loaded",
  },
  {
    code = "arity", rule = "calls take the arguments the function declares",
    why = "a missing argument is nil at run time and a surplus one is dropped, so both are mistakes found at the call",
    fix = "pass <count> arguments, or declare the parameter `name?: T`",
  },
  {
    code = "overload_none", rule = "overloads take the first match",
    why = "a declaration file lists a function's overloads in order, and the call takes the first whose " ..
      "parameters accept the arguments",
    fix = "pass arguments one overload accepts (listed), in its order",
  },
  {
    code = "cannot_infer", rule = "generic inference is local to the call",
    why = "a type parameter is solved at the call from the arguments and the type the call is expected to return, and " ..
      "nothing outlives it, so a parameter neither gives has no type and the call cannot be checked",
    fix = "type the result (`local v: T = <f>(...)`), or pass an argument that has the type",
  },
  {
    code = "infer_conflict", rule = "generic inference is local to the call",
    why = "a type parameter is one type at a call: the arguments in covariant positions grow it to a type all are below, " ..
      "and an invariant position (a `mut` collection, a generic's argument, a map's key) fixes it exactly, so " ..
      "arguments that have no common type, or disagree with the exact one, are refused",
    fix = "pass values of one type to <f>, or convert the argument that differs",
  },
  {
    code = "bound_unmet", rule = "generic bodies compare, pass and store",
    why = "a type parameter bounded by an interface (`T is Shape`) takes only the types that conform to it, since the " ..
      "body does with a `T` only what the interface declares; a type conforms by having each field of the interface as " ..
      "it declares them (of exactly its type, `mut` and omittable alike), or by listing it. `Ordered` takes a number " ..
      "type or a string type, and `Numeric` `integer` or `number`, for the operators the body applies; `Key` takes " ..
      "a type a map is keyed by, and `Some` a type that is never nil",
    fix = "declare the interface's fields in <type>, or pass a type that has them",
  },
  {
    code = "return_arity", rule = "returns are checked against the declared list",
    why = "a function returns the values its return list declares, so a `return` of another number of values is " ..
      "refused at the `return`",
    fix = "return <count> values, or declare the return list the function returns",
  },
  {
    code = "return_unexpected", rule = "a function with no return list returns nothing",
    why = "the signature of a function is what it declares and never depends on a body, so a value returned from " ..
      "a function that declares none is a mistake, and a function declared `never` returns nothing at all",
    fix = "declare the return list (`function f(): T`), or remove the value; a `never` function ends in `error`",
  },
  {
    code = "no_value", rule = "varargs end in nil",
    why = "a call that returns nothing has no value to give where one is wanted",
    fix = "use the call as a statement, or call a function that returns a value",
  },
  {
    code = "alternatives_as_value", rule = "multiple returns are bound and tested",
    why = "a function that returns one of several value lists is told apart by a test of one of its values; used as a value it would " ..
      "return none of them, except where a nil first value tells them apart: then its first value alone is optional",
    fix = "bind its values and test the one that tells them apart, most often the first (`local v, why = <call>`)",
  },
  {
    code = "failure_ignored", rule = "multiple returns are bound and tested",
    why = "a function that returns one of several value lists returns a failure in one of them; a call standing as a " ..
      "statement, or given to one name that begins with `_` and nothing reads, drops which list it returned, so a failure would pass unseen",
    fix = "bind its values and test the one that tells them apart, most often the first (`local v, why = <call>`), or discard them on purpose: " ..
      "`local _, _ = <call>`",
  },
  {
    code = "value_unused", rule = "a statement does something",
    why = "a function of the library that only computes a value changes nothing it is given (`s:upper()` returns a new " ..
      "string and leaves `s` as it was), so a call of it as a statement does nothing, and its value was meant to be used",
    fix = "use the value (`s = s:upper()`, `local up = s:upper()`), delete the statement, or drop the value on purpose where the call " ..
      "is made to raise (`local _ = s:rep(n)`)",
  },
  {
    code = "value_count", rule = "a name has a value",
    why = "a name given fewer values than it needs would be nil at run time, and a value no name takes is dropped",
    fix = "give <count> values, or remove the names or values left over",
  },
  {
    code = "vararg_outside", rule = "varargs end in nil",
    why = "`...` is the values a function takes past its parameters, so a function that declares no rest parameter " ..
      "has none to read",
    fix = "declare the rest parameter `...: T`",
  },
  {
    code = "local_untyped", rule = "assigned before read",
    why = "a local with no value has the type it is declared with, since nothing it is first assigned could give one " ..
      "without the body deciding the signature of a name",
    fix = "write its type: `local <name>: T` (`T?` if it may stay unset), or give it a value",
  },
  shared("param_untyped"),
  {
    code = "condition_type", rule = "conditions, and what `assert` takes, are booleans or optionals",
    why = "a condition is a boolean or a `T?` where `T` is not a boolean nor a type parameter, which may stand for one: " ..
      "any other type is always true or mixes nil with false, and the test it stands for is not written. The first " ..
      "argument of `assert` is held to the same for an optional that may hold a boolean (`boolean?`, an optional union " ..
      "with `boolean` in it, an optional of a type parameter): `assert` raises for " ..
      "false as for nil, so one meant to say the value is there raises where it is there and false",
    fix = "write the test: `s ~= \"\"` for a string, `x ~= nil` or `x == true` for an optional; a number is always true, 0 " ..
      "too, so remove the condition, or declare the number `number?` where it may be nil and write `n ~= nil`; " ..
      "in an `assert`, `assert(x ~= nil)` says the value is there and `assert(x == true)` that it is true, and either " ..
      "leaves `x` not nil after it; `must(x)` takes the value of an optional of a type parameter, raising at nil alone",
  },
  {
    code = "or_mix", rule = "honest `or` and `and`",
    why = "`or` replaces false as well as nil, and `and` returns its left operand when that is false or nil, so " ..
      "the operands are both booleans or the left is a `T?` for a `T` that is not a boolean nor a type parameter. " ..
      "The default is another `T`. It is of another type only where the variable, field, argument, item or result it " ..
      "is written to is declared to take both, as an item of a list of bound values takes `Sqlite.NULL`",
    fix = "write the test: `if <a> == nil then <b> else <a> end`, or make both operands booleans",
  },
  {
    code = "and_ternary", rule = "honest `or` and `and`",
    why = "`c and x or y` returns `y` when `x` is false or nil, so it is not a choice between `x` and `y`",
    fix = "use the `if` expression: `if <c> then <x> else <y> end`",
  },
  {
    code = "mixed_operators", rule = "operators that mix need parentheses",
    why = "few readers know the whole order of the operators, and it is another one in C: `flags & 2 == 2` tests " ..
      "`flags & 2` here and `2 == 2` there. An operator stands without parentheses only as a comparison, a `not` or " ..
      "an `is` under `and` or `or`, as arithmetic or `..` in a comparison, as `*`, `/`, `//` or `%` under `+` or " ..
      "`-`, as `^` in other arithmetic, as a sign, `#` or `~` before one operand, as an " ..
      "`is` or a `not` after `not`, and in a chain of `+` and `-` or of " ..
      "one of `*`, `..`, `and`, `or`, `&`, `|` and `~`. A chain of `/`, `//`, `%`, `^`, `<<` or `>>` needs them too",
    fix = "write `(<operand>)`, as `cosmic fix` does, or put the parentheses where you mean them",
  },
  {
    code = "concat_type", rule = "no implicit conversion or hidden code",
    why = "`..` takes two strings: a number or a boolean is never made text without a call that says so",
    fix = "write `tostring(<value>)` or `string.format(\"%d\", <value>)`",
  },
  {
    code = "operand_type", rule = "no implicit conversion or hidden code",
    why = "arithmetic takes numbers, a bit operator integers, an ordered comparison two numbers or two strings, `#` a " ..
      "string or an array; no operator converts a string or an optional",
    fix = "convert the operand (`tonumber`, `math.tointeger`), or test it first",
  },
  {
    code = "compare_disjoint", rule = "the relation",
    why = "`==` of two types that share no value, or of a literal `s:sub(i, j)` range shorter than the string it is " ..
      "tested against, is never true, which finds the dead test",
    fix = "compare values of one type, or remove the test",
  },
  {
    code = "condition_repeated", rule = "a condition is asked once",
    why = "a test that calls nothing gives the same result the second time, so in one `if` chain, `and` or `or` it decides nothing and " ..
      "most often stands where another test was meant",
    fix = "write the test you mean, or remove the second one",
  },
  {
    code = "generic_op", rule = "generic bodies compare, pass and store",
    why = "a type variable ranges over every type, so an operator is defined on it only through its bound: `Ordered` " ..
      "gives `<` of two of its values, and `Numeric` arithmetic and `<` with any number",
    fix = "bound <parameter> by `Ordered` to compare its values (`T is Ordered`), or by `Numeric` for arithmetic",
  },
  {
    code = "cast_refused", rule = "no casts",
    why = "a type changes only by a check the checker can see: `is`, a guard or a validator",
    fix = "validate the value, test it with `is`, or delete the cast",
  },
  {
    code = "is_on_record", rule = "no casts",
    why = "`is` is a test of a run-time tag: a class is told by its metatable, and a primitive or an enum by its " ..
      "value; a record, an interface or a collection leaves nothing to test, and the contents of `any` are unchecked",
    fix = "test a tag (`x.kind == \"...\"`), declare a class, or validate the data with a [`cosmic.shape`] validator",
  },
  {
    code = "is_disjoint", rule = "no casts",
    why = "`v is T` is true when the run-time tag of `v` is that of `T`, so it narrows a value that may be a `T`: when " ..
      "no type `v` can have is below `T`, or `T` below it, the test is never true and the branch it guards never runs",
    fix = "this test is always false: remove it and the branch it guards, or test a type <value> can have",
  },
  {
    code = "class_scope", rule = "compiler-written classes",
    why = "the compiler attaches the metatable of a class to the literal that makes its value and tests it with " ..
      "`is`, and the table is a local of the module that declares the class, so a module makes and tests the values " ..
      "of its own classes and calls a function of another module's class for the rest",
    fix = "make the value, or test it, in <module> with a function of the class, and call that",
  },
  {
    code = "close_not_closable", rule = "compiler-written classes",
    why = "`<close>` calls the `__close` of the value's metatable at the end of the block and raises where there " ..
      "is none, so the local holds a class or userdata record that declares `__close` as a method " ..
      "(taking the value, and the error object as `any` if it likes, and returning nothing); it closes nothing for nil, " ..
      "so the local is never nil, and an opener that failed is seen where it failed",
    fix = "declare `function __close(self)` as a method on the type <name> holds, or release the value by hand; take a " ..
      "value that may be nil with `<value>!`, or test it first",
  },
  {
    code = "setmetatable_call", rule = "dispatch only through declared types",
    why = "the only metatables on tables a program makes are the compiler's, attached to the literal of a class, " ..
      "so the only code they run is a class's `__close`, `__gc`, `__tostring`, `__lt` and `__le`; a weak table, " ..
      "`setmetatable({}, { __mode = \"k\" })`, only tells the collector what it may drop, and is the `mut` map its place declares",
    fix = "declare a `class` and write the value as a table literal typed as the class; for a temporary change to a " ..
      "shared table, write the keys in place, keep each key's old value, and restore them after; for a weak table, " ..
      "declare the map where it is made (`local m: mut {K: V} = setmetatable({}, { __mode = \"k\" })`)",
  },
  {
    code = "enum_member", rule = "enums are nominal strings",
    why = "an enum is the set of its values, so a string literal is accepted where it is a member",
    fix = "write one of <members>",
  },
  {
    code = "literal_missing", rule = "fields are fixed unless declared mutable",
    why = "a literal gives every field of its record a value, except a `?` field, since a field is not assigned after",
    fix = "add <fields> to the literal",
  },
  {
    code = "literal_unknown", rule = "a record has the fields it declares",
    why = "a literal of a record names the fields the record declares",
    fix = "write the field the record declares (<nearest>), or declare <field> in <record>",
  },
  {
    code = "literal_repeated", rule = "a record has the fields it declares",
    why = "a field or a key is given once: a second value for it would silently replace the first, and the program would " ..
      "run with a value it never wrote",
    fix = "remove the second <field>, or give the two different keys",
  },
  {
    code = "literal_needs_type", rule = "fields are fixed unless declared mutable",
    why = "a literal is a record only where checked against one, and a table with no items has nothing to make its " ..
      "type from",
    fix = "declare the type: `local <name>: mut {T} = {}`",
  },
  {
    code = "literal_ambiguous", rule = "tagged unions",
    why = "a literal checked against a union is the member its tag selects, or the one table-like member",
    fix = "give the tag field of the member, or type the literal first",
  },
  {
    code = "literal_shape", rule = "records are not maps",
    why = "a literal is a record, an array or a map by its items and the type it is checked against; an interface or " ..
      "an enum is made by a class that lists it, and positional items make no record",
    fix = "write items of the shape of <type>, or, for a literal with no declared type, declare one: " ..
      "`{name: string, count: integer}` is a record, `{string: integer}` a map, `{T}` an array and `mut {T}` one you " ..
      "may add to",
  },
  {
    code = "literal_spread", rule = "a copy has the fields its record declares",
    why = "`{ ...r, field = v }` varies a record whose fields are fixed by copying the fields it declares: the spread " ..
      "is the first and only one, and its source is a record value that is not nilable and not a literal; an array, a " ..
      "map or a class has no declared fields to copy, and a record with an array part would lose the array",
    fix = "spread one record value first, and write the fields that differ after it",
  },
  {
    code = "arms_differ", rule = "arms and elements join to a common type",
    why = "the type of `if` arms and literal elements is the type all are below, else the union would hide a " ..
      "mistake: `{1, \"a\"}` is nearly always one",
    fix = "type the result: `local <name>: <type> = ...`, or make the arms one type",
  },
  shared("array_of_optional"),
  {
    code = "require_unknown", rule = "a module is declared",
    why = "a `require` of a module the project lacks has no declarations to check the uses of its value against",
    fix = "require a module of the project",
  },
  {
    code = "export_not_declared", rule = "declarations are the trust boundary",
    why = "a module returns a declaration, a name whose type is written, or a function with a written signature, " ..
      "so an interface never depends on a body",
    fix = "return a record, class, interface or enum, or a local declared with its type",
  },
  {
    code = "entry_signature", rule = "calls take the arguments the function declares",
    why = "a program's `cmd/<name>/main.tl` returns a function, and a file run on its own a function or a record with a " ..
      "`main` function, which the run calls with the command line's words, `{string}`, and whose first value it reads " ..
      "as the exit code: a parameter of another type, or a value that is no exit code, fails only when it runs",
    fix = "declare it `function(argv: {string}): integer`, or take no parameters",
  },
  {
    code = "missing_return", rule = "returns are checked against the declared list",
    why = "a function returns the values its return list declares, so a path that reaches its end returns none: " ..
      "its caller would read nil where a value was declared. A function declared `never` returns on no path",
    fix = "end every path with a `return` of <list> (or `error(...)`), or declare the function without a return list",
  },
  {
    code = "not_assigned", rule = "assigned before read",
    why = "`local x: T` with no value is legal only where every path assigns it before its first read, since a read " ..
      "of it before then is nil where `T` admits none; a function made while it is unset reads it, so it is read " ..
      "where the function is made",
    fix = "assign <name> on every path before the read, give it a value where it is declared, or declare it `T?`, " ..
      "which is nil until assigned and is checked where it is used",
  },
  {
    code = "unreachable", rule = "never is the bottom type",
    why = "a path that ends (a `return`, a `break` or `continue`, a call of a `never` function, a loop with no way " ..
      "out, a place narrowed to `never`) has no successor, so a statement after it is code that cannot run and is " ..
      "most often a mistake in the jump",
    fix = "remove the statement, or move it before the jump",
  },
  {
    code = "narrowing_dropped", rule = "narrowing only what nothing else can change",
    why = "a test narrows a local until the local is assigned, and an assignment of a value that may itself be nil says " ..
      "nothing of the new value, so a value that may be nil after the assignment is read where the test no longer holds",
    fix = "test it again after the assignment, or keep the value in a new local that is not assigned and test that",
  },
  {
    code = "assign_repeated", rule = "narrowing only what nothing else can change",
    why = "`x, x = a, b` leaves the order of the two assignments open in Lua, so the value of `x` after it, and the fact " ..
      "a test held of it, would depend on an order the program does not fix",
    fix = "assign <name> once, or in two statements in the order you mean",
  },
  {
    code = "iterator_extra", rule = "calls take the arguments the function declares",
    why = "a generic `for` calls its iterator with a state and a control value; a fourth value after `in`, whether it is a " ..
      "fourth expression or one a call returns (any number of them, when it returns `T...`), is the value Lua closes when " ..
      "the loop ends, and it raises when that value has no `__close`",
    fix = "write at most three expressions after `in`, and name the values a call returns before the loop if it returns more",
  },
  {
    code = "iterator_variables", rule = "calls take the arguments the function declares",
    why = "a generic `for` binds the values its iterator returns, so a variable past them is always nil",
    fix = "write no more variables than the iterator returns",
  },
  {
    code = "list_loop", rule = "calls take the arguments the function declares",
    why = "a generic `for` calls the value after `in` for each step, and a list cannot be called: Lua raises there",
    fix = "write `for _, x in ipairs(<list>) do`, as `cosmic fix` does",
  },
  {
    code = "loop_never_counts", rule = "a loop can run",
    why = "a numeric `for` counts up unless it has a negative step, so `for i = #xs, 1 do` passes over a list of two items or " ..
      "more in silence, and a step of 0 raises",
    fix = "write the step: `for i = #xs, 1, -1 do` counts down",
  },
  {
    code = "pattern_malformed", rule = "literals of the string library are read",
    why = "Lua reads a pattern, a replacement string and a format while it runs and raises where the literal is wrong, " ..
      "so a literal that no subject or value can make right is found where it is written",
    fix = "write the pattern, replacement or format Lua reads: <what>",
  },
  {
    code = "format_malformed", rule = "literals of the string library are read",
    why = "`string.format` raises on a conversion it does not know, on flags, a width or a precision the conversion does " ..
      "not take, and on a conversion with no value to format, so the literal is held to what Lua accepts",
    fix = "write a conversion Lua reads (`%d`, `%5.2f`, `%s`, `%q`, `%x`, `%c`, `%%`), and a value for each",
  },
  {
    code = "pack_malformed", rule = "literals of the string library are read",
    why = "`string.pack`, `unpack` and `packsize` raise on an unknown option or size, an alignment that is not a " ..
      "power of 2, or a missing value. `packsize` also raises on an option whose size depends on the value",
    fix = "write the options Lua reads (`b B h H i<n> I<n> l L j J T f d n s<n> z c<n> x X < > = !`), and a value for each " ..
      "that takes one",
  },
  {
    code = "gsub_key", rule = "literals of the string library are read",
    why = "`gsub` looks a match up in its table by the first capture, which is a string (the whole match, or the text of " ..
      "`( ... )`) or an integer (the position of `()`), so a table keyed by the other type finds nothing",
    fix = "declare the table with the key type the pattern captures: `{string: ...}` for text, `{integer: ...}` for `()`",
  },
  {
    code = "sql_schema", rule = "SQL on a handle of a schema is read",
    why = "a `local schema` runs its DDL as the program makes the schema, and raises where SQLite " ..
      "refuses it, so DDL that SQLite refuses is found where it is written",
    fix = "write DDL that SQLite runs, and that creates the tables alone",
  },
  {
    code = "sql_refused", rule = "SQL on a handle of a schema is read",
    why = "a handle of a `local schema` (what `Sqlite.open` and `Sqlite.memory` return for `{ schema = S }`) holds its " ..
      "tables. SQL that SQLite cannot prepare against them (a table or " ..
      "column the schema does not create, or a typo) fails when it runs, so it is reported where it is written",
    fix = "name only the tables and columns the schema creates, in SQL that SQLite reads",
  },
  {
    code = "sql_parameters", rule = "SQL on a handle of a schema is read",
    why = "a statement binds one value for each `?N` through the highest, and a values list of another length fails " ..
      "when it runs",
    fix = "give <wanted>, one for each parameter, in order",
  },
  {
    code = "sql_column", rule = "SQL on a handle of a schema is read",
    why = "a row read from SQL on a schema handle has the columns the SQL gives, each of the type its table declares. " ..
      "Reading past the last column, or using a read that raises on every cell of the declared type (`text` of an " ..
      "`INTEGER` column), fails when it runs and is reported where it is written. Every read raises on NULL, so " ..
      "reading a column that may be NULL without testing for NULL anywhere is reported too",
    fix = "read a column the SQL gives with the read of its declared type: <what>, after `row:null(<n>)` where it may be NULL",
  },
  {
    code = "paren_is", rule = "narrowing only what nothing else can change",
    why = "`is` narrows the place it is written on, and a parenthesized name is a value, so `(x) is T` tests and narrows " ..
      "nothing: the branch that relies on it sees `x` as wide as before",
    fix = "write the test without the parentheses: `<place> is <type>`",
  },
  { code = "unchecked_binding", rule = "declarations are the trust boundary",
    why = "a global with no declaration, and a module that returns nothing the checker has a type for, give a value no " ..
      "rule can judge: it is typed `invalid`, which relates to every type, so it is reported where it stands",
    fix = "read the value from a module that declares it (`cosmic docs <name>` finds one), or have the " ..
      "required module return a record it declares" },
  {
    code = "method_dot", rule = "a method is called on its receiver",
    why = "a function that takes its own type as its first parameter is a method, and `r.m(r)` names the receiver twice; " ..
      "`r:m()` passes it once, and cannot pass another by mistake",
    fix = "write <receiver>:<method>(<arguments>)",
  },
  {
    code = "unused_variable", rule = "names are used",
    why = "a local, loop variable or match binding that nothing reads or assigns is dead code, or a name the program " ..
      "meant to use and spelled otherwise",
    fix = UNUSED_FIX,
  },
  {
    code = "unused_argument", rule = "names are used",
    why = "a parameter that nothing reads or assigns is a value the function ignores, or a name the body spelled " ..
      "otherwise",
    fix = UNUSED_FIX,
  },
  {
    code = "unused_function", rule = "names are used",
    why = "a local function that nothing calls or reads (a recursive call of its own body is not a use) is dead code",
    fix = "remove it, or return it from the module if other files call it",
  },
  {
    code = "unused_type", rule = "names are used",
    why = "a type that no annotation names and no code reads is dead code, or a module required for the type it " ..
      "returns and never used",
    fix = "remove it, or use it in the signature or annotation it was meant for",
  },
  {
    code = "unread", rule = "names are used",
    why = "a name that is assigned and never read holds a value nothing looks at, so the assignments are dead, or the " ..
      "read is missing",
    fix = "read <name> where its value is wanted, or remove it and the assignments to it",
  },
}

local codes: mut {Codes.Code} = {}
for i, r in ipairs(Codes.catalog) do
  codes[i] = r.code
end
Codes.codes = codes

Codes.spelling = { "method_dot", "unused_variable", "unused_argument", "unused_function", "unused_type", "unread" }

function Codes.row(code: Codes.Code): Codes.Row?
  for _, r in ipairs(Codes.catalog) do
    if r.code == code then
      return r
    end
  end
  return nil
end

return Codes
