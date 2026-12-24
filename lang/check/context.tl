--- What one check of a module holds ([`Context.Ctx`]) and the helpers every part of the checker ([`lang.check`]) reads it
--- with: how a type and a node are shown, the keys of places, and the relations of types the parts ask most.

local Ast = require("lang.ast")
local Codes = require("lang.check_codes")
local Declarations = require("lang.declarations")
local Flow = require("lang.flow")
local Generics = require("lang.generics")
local Lexer = require("lang.lexer")
local LoadOrder = require("lang.load_order")
local NearNames = require("lang.near_names")
local Relation = require("lang.relation")
local Scopes = require("lang.scopes")
local Types = require("lang.types")
local Warnings = require("lang.warnings")
local type Sql = require("lang.sql")
local type Type = Types.Type
local type Alt = Types.Alt
local type Decl = Types.Decl
local type Store = Types.Store

--
-- TODO: record in [`Narrowed`] the facts it leaves out, and have [`lang.fact_wraps`] pass them: a number that a test took
-- to be an integer or a float ([`Tests.lua_kind`] maps both to `"number"`), a `thread` (`LUA_KINDS` has none), an enum or
-- a string that an `==` test narrowed (no read is wrapped), and `true` against `false` of a boolean. A run misses a
-- false conclusion of these and refuses nothing valid. Once a full `cosmic test --check-types` run (CI's two `checked-narrowing`
-- shares together) has a time to compare, so that the cost of a call per read of each decides which are worth it.
--- A read of a local, of a path of fixed fields from one, or of an element a length test proved, whose type a test
--- narrowed. The checker took the value to have none of the kinds of Lua value in `taken`, and the values of the enums,
--- classes and tags the other fields name, which a run can check at the read.
local record Narrowed
  --- The id of the node of the read, and where the place is read: the offset of its first token, its line and column
  --- (from 1, the column in bytes), and its length in bytes.
  id: integer
  offset: integer
  y: integer
  x: integer
  length: integer
  --- The place as the program writes it.
  text: string
  --- The kinds of value (`nil`, `number`, `string`, `boolean`, `table`, `function`, `userdata`) the read has none of.
  taken: {string}
  --- Where the read is of an enum: the strings a string there is one of. Nil where the type says no more of a string.
  strings: {string}?
  --- Where the read is of classes: their names, a table there has the metatable of one. Nil where it says no more.
  classes: {string}?
  --- Where the read is of members of a union that a field with values of its own in each tells apart: the field, and
  --- the values of the members the read is of (all of a member's, where its enum has several).
  tag: string?
  tags: {string}?
  --- Where the read is of members of a union of records that no tag tells apart: for each member the read is of, the
  --- field it alone requires ([`Declarations.presence_field`]). A table there has one of them. Nil where it says no more.
  present: {string}?
end

local enum Role
  "parameter"
  "return"
  "field"
  "local"
end

--- A value that crosses a typed boundary of the program, for a run that checks it at the boundary
--- ([`lang.boundary_checks`]): a parameter of a function, or a value a `return` gives of one whose return list the program
--- writes. For a parameter `id` is the id of the node of the function (its [`Types.Fn`], or the `Method` of a class), and a
--- function with several checked parameters has a row for each, by `param`. For a return value `id` is the id of the
--- [`Ast.Return`], and a `return` has a row for each value it checks, by `param`: only the values written before a last
--- call or `...` (which may give several), and not a literal, whose kind the checker has seen. For a field written `id` is
--- the id of the [`Ast.Assign`], and an assignment has a row for each field of a record, class or interface it writes, by
--- the position of the target, `name` the field as `R.f`; a literal value is not checked.
local record Boundary
  id: integer
  role: Role
  --- The name of the parameter (`""` for a return value, `R.f` for a field) or the local, and its position among the
  --- function's parameters, the values of the `return`, the targets of the assignment or the locals of the statement, from 1.
  name: string
  param: integer
  --- The function as the program calls it (`f`, `R.m`, `C.m`, or `function` for one with no name).
  owner: string
  --- The type the program declares there, and whether the parameter is optional (`name?: T`), which admits nil as well. It
  --- is turned into the kinds of Lua value only where a run checks it ([`lang.boundaries`]'s `kinds`). For a return value
  --- it is what the position wants of every list the function answers with that many values.
  type: Type
  optional: boolean
  --- The offset and the line of the first token of the function, the `return`, the assignment or the `local`.
  at: integer
  y: integer
end

-- State ----------------------------------------------------------------------------------

--- The members called one name in a declaration, in the order they are declared.
local record Member
  type: Type
  mut: boolean
  method: boolean
  --- The names its parameters were declared with, where it is a function ([`Types.Field.params`]).
  params?: {string}
end

--- A declaration's members by name, and its array part.
local record Members
  --- The functions of the declaration used as a value that take a value of the declaration first, by name: the shape of a
  --- method, whether or not a value of the declaration can reach it.
  selfish: mut {string: boolean}
  --- The functions of a record that is no generic one that take a value of it first, by name: what `v:m(...)` calls on a
  --- value of the record, which the code generator writes as `R.m(v, ...)`. Not members of the value: a read of `v.m`, an
  --- interface the record lists and a relation of types do not see them.
  receiving: mut {string: Member}
  by_name: mut {string: {Member}}
  array: Type?
  --- Whether the array part is `mut` (`record R is mut {T}`).
  array_mut: boolean
end

--- Where the program lets a table out of the local that names it, for each local that holds a table literal.
local record Privacy
  record Span
    first: integer
    last: integer
  end
  --- The locals declared with a table literal, by the id of the binding.
  literal: mut {integer: boolean}
  --- The locals declared with a table literal that has no item (`{}`).
  empty: mut {integer: boolean}
  --- The first token of each read of such a local that [`Writes.stays_private`] does not allow, by the id of the binding.
  escapes: mut {integer: mut {integer}}
  --- The first and last token of each loop.
  loops: mut {Privacy.Span}
  --- The first token of the last read of each local whose name begins with `_`, by the id of the binding.
  last_reads: mut {integer: integer}
end

--- What a range test `i >= 1 and i <= #t` knows ([`Writes.ranges_of`]): `i` is a key `t` has for as long as the block runs.
local record Range
  --- The id of the binding of `i`.
  var: integer
  --- The local `t`, as the test writes it.
  object: Ast.Exp
end

--- What a numeric loop `for i = a, #t - b do`, or `for i = #t - b, a, -1 do`, whose body leaves the length of `t` alone
--- knows: `i` is an integer from `from` to the length of `t` less `slack` for as long as the body runs, so `t[i + c]` is an element `t` has where
--- `from + c` is 1 or more and `c` is at most `slack` ([`Writes.counted_read`]).
local record Span
  --- The id of the binding of `i`.
  var: integer
  --- The local `t`, as the loop writes it.
  object: Ast.Exp
  --- The literal `a` the loop starts at, or counts down to, 1 or more.
  from: integer
  --- The literal `b` that keeps the loop short of `#t`, 0 where it reaches `#t`.
  slack: integer
end

--- What a loop whose index counts 1, 2, 3 and so on, and writes `a[i]` in every pass before any `continue`, knows of the
--- arrays `a` it fills ([`Writes.grow_in`]): at each write the array has the keys 1 to `i - 1` at least, so a value that is
--- not nil written at `i` overwrites a key or appends ([`Writes.leaves_no_hole`]).
local record Grow
  --- The id of the binding of `i`.
  var: integer
  --- The ids of the bindings of the arrays the loop fills.
  arrays: {integer: boolean}
end

--- What stopped a numeric loop over `#t`, or a range test `i >= 1 and i <= #t`, from proving the keys of `t`
--- ([`Writes.length_breaker`]).
local record Lost
  --- The id of the binding of the loop's index, or of the local the range test bounds.
  var: integer
  --- The local `t`.
  object: Ast.Exp
  --- The earliest code of the loop's body, or of the `if`'s condition and block, that may change `t` or the index: a
  --- call, a comparison, a generic `for`, a `<close>` local or an assignment.
  node: Ast.Node
  --- Whether a range test was stopped, not a loop.
  ranged?: boolean
end

--- A range given to `table.unpack` that may reach past the array: what of it is inside, for the fix to leave.
local record Ranged
  --- Whether each key is one integer that the call shows, given by no function of the program.
  plain: boolean
  --- Whether the first key is 1 or more.
  starts: boolean
  --- Whether the last key is at most the length of the array.
  ends: boolean
end

--- A loop being walked: where its `break`s and `continue`s leave from.
local record Loop
  --- The states at the `break`s, met: nil where none.
  breaks: Flow.State?
  --- The states at the `continue`s, met.
  continues: Flow.State?
  --- What the loop knows of the arrays it fills in order, where it counts from 1 by 1.
  grow: Grow?
  --- What the loop knows of the keys around its index, where it counts the keys of an array.
  span: Span?
  --- Where the loop has the form of one that counts the keys of an array but its body may change the array: what stopped
  --- the proof, which the hint of a read at its index names.
  lost?: Lost
  --- Whether it is a `repeat`, whose condition sees the locals of its body: no `continue` stands before one of them.
  mut scoped?: boolean
end

--- A call that tests a value: the argument it narrows, and the type it takes it to ([`Types.Narrows`]).
local record Guarded
  arg: Ast.Exp
  to: Type
end

--- The edges of an `and` or an `or`: the state after it, and the states where it is true and false.
local record Edges
  post: Flow.State
  yes: Flow.State
  no: Flow.State
end

--- The locals a `local` statement or an assignment gave the values of one call that returns one of several lists (`local ok,
--- r = pcall(f)`, or `v, why = f()` of a call that returns `(T) | (nil, E)`): a test of one that some of the lists fail
--- leaves the others what the lists that pass it give them.
local record Tie
  --- What tells it from every other tie, in the keys of its facts ([`Narrowing.tie_key`]).
  mark: string
  --- The ids of the locals, in order.
  ids: {integer}
  --- The lists the call may return.
  lists: {Alt}
  --- The line of the test that left each list out, by the list's number: 0 where tests of several lines did.
  ruled_out: mut {integer: integer}
end

--- What the body of a function gives the locals of the code around it that have no type yet, and what it was asked with.
local record BodyFills
  --- The locals around the function that the body, or a function in it, names.
  names: {integer}
  --- What the body was walked with: the function's own type, which its call may give it, the facts (nil before the first
  --- walk), and the types of `names`.
  mut fn: Type
  mut flow: Flow.State?
  mut types: {integer: Type}
  --- The locals of `names` that had no type yet then, each with the type the body gave it: invalid where it refused it, false
  --- where it gave none.
  mut fills: {integer: Type | false}
end

--- A function being checked.
local record Frame
  --- What it may return: a set of lists. Empty, it never returns.
  alts: {Alt}
  --- The narrowing declaration it makes good, the id of the parameter it names and the type that parameter was
  --- declared with, or nil.
  narrows: Types.Narrows?
  narrowed_id: integer
  narrowed_name: string
  narrowed_type: Type?
  --- The type of each value `...` stands for, or nil where it has no rest parameter.
  rest: Type?
  --- Whether it is the module's own chunk, whose `return` is what `require` returns.
  chunk: boolean
  --- Whether the return list was written, for the message, and so whether a `return` is a boundary to check.
  declared: boolean
  --- The function as the program calls it ([`Boundary`]'s `owner`); "" for the chunk.
  owner: string
  --- Whether a `return` returned a value where no return list is written: the function's type is then not what was meant.
  mut unsure: boolean
  --- What each `return` walked so far gives, and those that give another number of values than the function declares:
  --- [`lang.check.returned`] tells of both at the function's end.
  returned: mut {Returning}
  miscounted: mut {Miscounted}
end

--- A `return` of a function, and the lists of values it may give.
local record Returning
  at: Ast.Return
  lists: {Types.Alt}
end

--- A `return_arity` that waits for the end of its function: the fix, and what is added after the return list it offers.
local record Miscounted
  at: Ast.Node
  msg: string
  fix: string
  cut: string
end

--- What one `check` holds.
local record Ctx
  --- The walk's own functions, which lang/check/init.tl defines, for the modules of lang/check/ it requires to call:
  --- an expression's type and its lists of values, the edges out of a condition, and the walk of statements.
  record Walk
    expr: function(ctx: Ctx, e: Ast.Exp, expected: Type?): Type
    lists_of: function(ctx: Ctx, e: Ast.Exp, expected: Type?): {Alt}
    leaf: function(ctx: Ctx, e: Ast.Exp, expected: Type?): Type
    evaluate: function(ctx: Ctx, e: Ast.Exp, expected: Type?, wants_lists: boolean): Type, {Alt}?
    edges: function(ctx: Ctx, f: Flow.State, e: Ast.Node): Flow.State, Flow.State
    block: function(ctx: Ctx, b: Ast.Block)
    stats: function(ctx: Ctx, b: Ast.Block)
    stat: function(ctx: Ctx, s: Ast.Stat)
  end
  walk: Walk
  program: Declarations.Program
  store: Store
  judge: Relation.Judge
  input: Declarations.Input
  lowered: Declarations.Lowered
  scoped: Scopes.Scoped
  tokens: Lexer.Tokens
  filename: string
  errors: mut {Codes.Error}
  --- How many of `errors` are in the bodies of functions, where they say nothing of the type of the function.
  mut body_errors: integer
  vars: mut {integer: Type}
  frames: mut {Frame}
  --- The names of the type parameters of the binders in scope, outermost first, for display, and their bounds.
  binders: mut {{string}}
  bounds: mut {{Types.TParam}}
  --- The names of the type parameters of the generic functions this module declares, by the id of each one's type, so
  --- an error shows a function with its author's names (`function<Item>(Item): Item`), not letters.
  fn_names: mut {integer: {string}}
  --- How many generic-call arguments are being checked: a literal there has no type to be checked against.
  mut lenient: integer
  --- The `==` or `~=` an operand of which is being checked against the other's type: a string literal there that is no
  --- member of an enum makes a test that is always false (or true).
  mut comparing?: Ast.Binary
  --- The `and` or `or` whose right operand is being checked, so that a test there that the left one decided (`k ~= "a" or k ~=
  --- "b"`) is told the other operator.
  mut joining?: Ast.Binary
  --- What is known before `joining`: the types that its operands may find.
  mut joining_from?: Flow.State
  --- Set while the arguments of a generic call are checked: a function there is held to the parameters of the type it is
  --- instantiated to, which no declaration spells, so it never drops a trailing parameter.
  mut no_drop: boolean
  members: mut {Decl: Members}
  --- The same for a declaration used as a value, which also has its statics.
  value_members: mut {Decl: Members}
  --- The `function R.m(...)` statements at the top of the module that the walk has not passed, by declaration and name.
  pending: mut {Decl: mut {string: boolean}}
  --- What the functions read of those statics, for the functions the module runs as it loads ([`lang.load_order`]).
  mut load: LoadOrder.State
  --- The local the module's last statement returns where it is a record of the module's own, the module's table, and nil
  --- where it is not; the statements of the chunk itself, not of a block or function within it, by id; and the fields of
  --- the table a statement has given (`inits_module` in [`lang.check`]).
  module_table: integer?
  top: {integer: boolean}
  initialized: mut {string: boolean}
  --- The fields of the module's table that a statement `M.f = v` of the chunk gives, which `pending` names as a function
  --- statement's are named; and whether a `return` of the chunk outside any function has been passed, which may have handed
  --- the table out before the last statement.
  given: mut {Decl: mut {string: boolean}}
  mut handed: boolean
  --- The id of the function being walked, 0 in the chunk.
  mut within: integer
  --- The class each table literal of a class is a literal of, by the id of its node.
  literals: mut {integer: Decl}
  --- The fields each table literal with a spread copies, by the id of its node.
  spreads: mut {integer: {string}}
  --- The record each method call of one of its functions takes, by the id of the call ([`Check.Checked`]'s `receivers`).
  receivers: mut {integer: Decl}
  --- The tests of a record by its tag, by the id of the tested type's node ([`Check.Checked`]'s `tags`).
  tags: mut {integer: {string}}
  --- The classes whose declaration the walk has passed: a literal or a test of a class before that reads a name that
  --- is not yet its table.
  declared: mut {Decl: boolean}
  --- The type of a field read through a union, by the union and the field.
  union_fields: mut {string: Type}
  --- The field reads that only ask whether a method is there (`a.cb ~= nil`, `if a.cb then`): nothing of the method
  --- escapes through them, so they are no use of it as a value.
  probes: mut {integer: boolean}
  --- Logical expressions whose value is consumed only as a condition.
  condition_logic: mut {integer: boolean}
  --- The nodes a left-leaning chain visits and has not yet applied, the innermost last.
  spine: mut {Ast.Exp}
  --- The overloads the callee last found, and the node that found them.
  mut cands: {Type}?
  mut cand_node: Ast.Node?
  --- The locals that a function literal is given to and no type is written for, by id: their type shows each parameter.
  written_functions: mut {integer: boolean}
  --- The statement after the one that the walk of a block is at, as that one begins.
  mut after: Ast.Stat?
  --- The `or` that has an `and` for its left operand, by the id of the `and`.
  ternaries: mut {integer: Ast.Binary}
  --- The `and` and `or` operators that were refused, by id: what holds one as a condition says nothing more of it, where
  --- it still has a type ([`Context.kept`]).
  refused_logic: mut {integer: boolean}
  --- What the operands of an `and` or an `or` said, by the id of the operator, until the operator around it takes them
  --- ([`Operators.repeats`]).
  said_operands: mut {integer: mut {string: boolean}}
  --- The type of the right operand of each `and` and `or`, by the id of the operator: as a condition, the right operand
  --- is the one whose value is asked (the left is checked where it is walked).
  right_types: mut {integer: Type}
  --- The calls whose one value was taken where they may return more, by id: `or` after one cuts the rest.
  spare: mut {integer: boolean}
  --- The calls of one function that is neither overloaded nor generic, by id: their lists are the function's own, whatever
  --- their arguments are ([`Calls.dispatch`]). Each has the errors told that may say a type is wrong
  --- ([`Context.untrusted`]) before its arguments were checked.
  plain_calls: mut {integer: integer}
  --- The offsets of the names the scope builder reported unknown, once asked for.
  mut unknown: {integer: boolean}?
  invalid: Type
  nil_type: Type
  --- What is known at the point the walk has reached ([`lang.flow`]), and how many passes of a loop that is
  --- settling are open. They report nothing, since the pass that follows reports, and enter the body of a function only
  --- for the types it gives the tables that have none yet ([`Unfilled.asked_of_body`]).
  mut flow: Flow.State
  --- The locals of the code around the function being walked that an assignment may change after the function is made:
  --- no place inside it, for a test there narrows only a local that is fixed from then on.
  mut unfixed_now: {integer: boolean}
  --- The locals the assignment being checked assigns, whose function literals name them while they are unset.
  mut assigning: {integer: boolean}
  mut quiet: integer
  --- How many reports the quiet walks dropped.
  mut muted: integer
  --- How many quiet walks that test a proof of keys ([`Writes.keeps_length`] with calls pending) the walk is inside: a
  --- loop or a range test within one takes its proof on trust, and the walk after tests it, so the cost of nested proofs
  --- stays linear in their depth.
  mut proving: integer
  --- How many `<close>` locals the walk is inside the scope of: a handler runs when the scope ends, so no test of the
  --- length of an array is believed there ([`Tests.length_edges`]).
  mut closers: integer
  --- The module that declares the callee of the call being dispatched, "" where the walk does not know it.
  mut callee_module: string
  --- The library module that a node was given by, by the node's id: the function that a call calls or that a local is a name
  --- of (`local run = Child.run`), what wants the table literal, and the member read or written. No other node is here.
  given_by: mut {integer: string}
  --- The module of the declaration the last member read took its member from, "" where it had none.
  mut member_module: string
  --- The expression that read it.
  mut member_node: Ast.Node?
  --- The call argument being checked: [`Naming.report`] gives it to the error it files.
  mut argument: Codes.Argument?
  --- The module of the declaration that wants the value being checked, where that value is a field of a literal or a
  --- receiver and not an `argument`; "" for any other.
  mut wanted_by: string
  --- Added to the fix of an error reported now: what a call spilling values into later parameters did ([`Calls.spill_note`]).
  mut spill: string?
  --- The loops being walked, innermost last.
  mut loops: mut {Loop}
  --- The reads of a map, by the id of the node: an index read that may be nil there is a missing key, not a key past
  --- the end (`index_fix` in [`lang.check`]).
  map_reads: mut {integer: boolean}
  --- The range tests of the arms of `if` being walked ([`Writes.ranges_of`]), innermost last: what a write
  --- ([`Writes.leaves_no_hole`]) and a read ([`Writes.counted_read`]) at the index tested stand on.
  mut ranges: mut {Range}
  --- The range tests of the arms of `if` being walked that their condition or block stopped from proving the keys of
  --- the array they test ([`Writes.range_tests`]), innermost last: what the hint of a read at the index tested names.
  mut lost_ranges: mut {Lost}
  --- The indexes, by id of the binding, of the loops that count up from 1 or more, over `ipairs` or by number: each is an integer
  --- of 1 or more for as long as it lives, since nothing assigns it.
  positive: mut {integer: boolean}
  --- The calls of `table.unpack`, by the id of the node, whose range may reach past the array ([`Calls.unpacked`]).
  ranged: mut {integer: Ranged}
  --- The key of each local's place, by id.
  keys: mut {integer: string}
  --- The edges of the `and`s and `or`s evaluated, by the id of the node.
  edges: mut {integer: Edges}
  --- The calls that narrow an argument, by the id of the node.
  guards: mut {integer: Guarded}
  --- The ties each local has been in ([`Tie`]), by its id. The one it is in at a place is the one whose fact stands there.
  ties: mut {integer: mut {Tie}}
  --- By the id of a function: the locals it reads from outside (named where it is made), and those an assignment may
  --- change after it is made ([`Scopes.Capture.after`]), which no fact of the code around it holds inside it.
  reads: mut {integer: {Scopes.Var}}
  unfixed: mut {integer: {integer: boolean}}
  --- What the program does with the locals that hold a table literal ([`Writes.privacy`]), worked out the first time a write
  --- asks.
  mut privacy: Privacy?
  --- The names of the fields the program writes of each table literal it gives a local, by the id of the literal's node
  --- ([`TableLiterals.writes`]), worked out the first time a literal asks.
  mut literal_writes: {integer: {string: boolean}}?
  --- The records inferred for literals with named items, by the text of their fields ([`TableLiterals.inferred`]).
  inferred: mut {string: Decl}
  --- The reads of narrowed places, by the id of the node of the read.
  narrowed: mut {integer: Narrowed}
  --- The calls, by the id of the node, that run no code of the program ([`Tests.inert_callee`]): the facts about the length of
  --- an array stand through them.
  inert: mut {integer: boolean}
  --- The comparisons, by the id of the node, that run code of the program, as a call does: of two values of a class,
  --- which call its `__lt` or `__le`, and of two of a type parameter bounded by `Ordered`, which a class may meet.
  runs: mut {integer: boolean}
  --- The parameters of the functions checked, by the id of the binding of the parameter, and the return values and fields
  --- written, by the id of the value's expression or the target's.
  boundaries: mut {integer: Boundary}
  --- The type of each expression typed, by the id of its node, and the warnings found.
  types: mut {integer: Type}
  --- The function each call took, by the id of the call node ([`Check.Checked.callees`]).
  callees: mut {integer: Type}
  --- The text of each local that is given a string literal and never assigned, by id: what a literal pattern or format
  --- held in a local says.
  consts: mut {integer: string}
  --- The schemas whose handles' SQL the rest of the module no longer reads: a handle of one was sent SQL that may
  --- make a table or attach a database, or was migrated ([`Calls.sql_arguments`]).
  mut unread_schemas: mut {Decl: boolean}
  --- The locals given `nil` and no type, by id, until the first store of another value in each gives it one, and how many
  --- there are ([`Unfilled.start_nil`]).
  nil_starts: mut {integer: boolean}
  mut nil_starts_n: integer
  --- The locals made from an empty literal with no type, by id, until the first store in each gives it one ([`lang.check.unfilled`]).
  unfilled: mut {integer: Ast.Table}
  --- The literals of the locals in `unfilled`, by id: they take no type of their own.
  unfilled_literals: mut {integer: boolean}
  --- The literals, by id, given as an argument where a type parameter only they fix is wanted (`Json.array({ 1,
  --- Json.null })`), and the literals that are items of one, written alone or in parentheses: items with no common type
  --- make the union of their types, which the parameter is solved as.
  united_literals: mut {integer: boolean}
  mut unfilled_n: integer
  --- What a quiet walk last found the body of each function to give the unfilled locals it names, by the function's id
  --- ([`Unfilled.asked_of_body`]).
  body_fills: mut {integer: BodyFills}
  --- Whether the value of a first store is being walked for its type alone, which no body of a function in it changes: the
  --- walk that checks it comes after.
  mut asking: boolean
  --- The locals, by id, that a first store by field name (`c.x = v`) made a map of string: a field of one is written and
  --- read as the key of its name ([`lang.check.unfilled`]).
  field_maps: mut {integer: boolean}
  --- The statement that drops every value of the call on purpose, by the id of the one local that a call which may return a
  --- failure is given to: what the warning of one that nothing reads names.
  discards: mut {integer: string}
  --- The lists of each call whose first value alone was kept, by the id of its node ([`ValueLists.kept_value`]).
  kept: mut {integer: {Types.Alt}}
  --- The result columns of each call of `rows` or `one` on a handle of a `local schema` with literal SQL
  --- that SQLite prepares against it, by the id of the call.
  call_columns: mut {integer: {Sql.Column}}
  --- The result columns of the rows each local holds, by id: a local given `db:rows(sql)` of a handle
  --- of a `local schema` ([`Calls.result_columns`]).
  row_lists: mut {integer: {Sql.Column}}
  --- The result columns of the row each local holds, by id: one given `db:one(sql)`, a `for` variable
  --- over a list [`Ctx.row_lists`] holds, or the parameter of the function given `db:map`.
  row_columns: mut {integer: {Sql.Column}}
  --- The columns that the module tests for NULL (`row:null(3)`, `row:kind(3)`), whatever the row: a helper may test it under
  --- another name. 0 stands for a column that is no literal. Made at the first read of a column that may be NULL.
  mut null_tests: {integer: boolean}?
  --- The integer literal as written (`0`) that starts each local declared without a type, by binding: an `integer` the
  --- program may mean as a `number`.
  starts: mut {integer: string}
  --- The name the assignment being checked writes, which `refused` in [`lang.check`] reads for the fix of a `number` it refuses.
  mut written: Ast.Name?
  --- The name of the function of the string library each local that is given one and never assigned holds, by id.
  library: mut {integer: string}
  --- The type each local declares in its statement, by the id of the local's binding: where a view that is written is
  --- declared ([`Writes.view_rewrite`]).
  annotated: mut {integer: Ast.Type}
  --- Each `s:sub(...)` whose `s` is a string, by the call's id: its bounds bound what it answers ([`Operators.short_range`]).
  string_subs: mut {integer: boolean}
  --- The reads of `table.move` not yet taken as the callee of a call, by the id of the node ([`Writes.move_stray`]).
  moves: mut {integer: Ast.Node}
  --- Whether the type of each node is kept in `types`.
  typed: boolean
  --- The field read last in a chain and the type of the value it was read from, for the hint of a method called with `.`.
  mut field_node: Ast.Node?
  mut field_base: Type?
  warnings: {Warnings.Warning}
  mut unite: function(Type, Type): Type
  mut covers: function(Type, Type): boolean
  --- What [`lang.generics`] reads types through, made when a generic call first needs it.
  mut hooks: Generics.Hooks?
end

-- Helpers ------------------------------------------------------------------------------------

local record Context
  type Narrowed = Narrowed
  type Role = Role
  type Boundary = Boundary
  type Member = Member
  type Members = Members
  type Privacy = Privacy
  type Range = Range
  type Span = Span
  type Grow = Grow
  type Loop = Loop
  type Lost = Lost
  type Guarded = Guarded
  type Edges = Edges
  type Tie = Tie
  type Ranged = Ranged
  type BodyFills = BodyFills
  type Frame = Frame
  type Returning = Returning
  type Ctx = Ctx
end

function Context.base_of(node: Ast.Node): Ast.Base
  return node
end
local base_of = Context.base_of

function Context.quoted(s: string): string
  return "`" .. s .. "`"
end
local quoted = Context.quoted

--- Whether the type `t` names `invalid` anywhere.
function Context.names_invalid(t: Type): boolean
  if t.tag == "invalid" then
    return true
  end
  for _, part in ipairs(Types.parts(t)) do
    if Context.names_invalid(part) then
      return true
    end
  end
  return false
end

--- `t` as a program writes it. A part that was refused where it is written, and so has no type, is `...`.
function Context.show(ctx: Ctx, t: Type): string
  local text = Types.display(t, ctx.binders, ctx.fn_names)
  if text:find("invalid", 1, true) ~= nil and Context.names_invalid(t) then
    return (text:gsub("%f[%w_]invalid%f[^%w_]", "..."))
  end
  return text
end
local show = Context.show

function Context.tq(ctx: Ctx, t: Type): string
  return quoted(show(ctx, t))
end

--- The type of an expression refused at `node`, which is `t` were it let stand. It has none, so that one mistake is told
--- once, but where a marker holds the refusal: then the program goes on with its value, and a wrong use of it is another
--- mistake ([`Declarations.Input.held`]).
function Context.kept(ctx: Ctx, node: Ast.Node, t: Type): Type
  return if Context.on_held_line(ctx, node) then t else ctx.invalid end
end

--- Whether `node` begins on a line where a marker holds what the checker finds.
function Context.on_held_line(ctx: Ctx, node: Ast.Node): boolean
  local held = ctx.input.held
  return held ~= nil and held[Lexer.y(ctx.tokens, base_of(node).first)] == true
end

--- The text of the tokens of `node`, cut at a length a message can hold.
function Context.text_of(ctx: Ctx, node: Ast.Node): string
  local b = base_of(node)
  -- The `must` of `e!` is written nowhere: its name is its text.
  if b.last < b.first and node.kind == "Name" then
    return node.text
  end
  local tokens = ctx.tokens
  local last = math.min(b.last, b.first + 24)
  local parts: mut {string} = {}
  for i = b.first, last do
    if i > b.first and Lexer.offset(tokens, i) > Lexer.stop(tokens, i - 1) then
      parts[#parts + 1] = " "
    end
    parts[#parts + 1] = Lexer.text(tokens, i)
  end
  local text = table.concat(parts)
  if last < b.last or #text > 60 then
    text = text:sub(1, 57) .. "..."
  end
  return text
end
local text_of = Context.text_of

--- The text of the tokens of `node`, whole: spaces between tokens as one, and no comment. For a rewrite that writes the
--- node again.
function Context.full_text(ctx: Ctx, node: Ast.Node): string
  local b = base_of(node)
  if b.last < b.first then
    return text_of(ctx, node)
  end
  local tokens = ctx.tokens
  local parts: mut {string} = {}
  for i = b.first, b.last do
    if i > b.first and Lexer.offset(tokens, i) > Lexer.stop(tokens, i - 1) then
      parts[#parts + 1] = " "
    end
    parts[#parts + 1] = Lexer.text(tokens, i)
  end
  return table.concat(parts)
end

--- Whether a comment stands between the tokens of `node`: a rewrite that writes the node again from [`full_text`] would
--- drop it, so none is offered there.
function Context.holds_comment(ctx: Ctx, node: Ast.Node): boolean
  local b = base_of(node)
  local comments = ctx.tokens.comments
  for i = b.first + 1, b.last do
    if comments[i] ~= nil then
      return true
    end
  end
  return false
end

function Context.subject(ctx: Ctx, node: Ast.Node): string
  return quoted(text_of(ctx, node))
end

local peel = Ast.peel

--- Whether `node` reads or writes a field of a local that a first store by field name made a map of string
--- (`ctx.field_maps`): the field is the key of its name.
function Context.field_of_map(ctx: Ctx, node: Ast.Node): boolean
  if node.kind ~= "Field" then
    return false
  end
  local object = peel(node.object)
  if object.kind ~= "Name" then
    return false
  end
  local id = object.binding
  return id ~= nil and ctx.field_maps[id] == true
end

--- The key of the place of the local `id`.
function Context.id_key(ctx: Ctx, id: integer): string
  local key = ctx.keys[id]
  if key == nil then
    key = tostring(id)
    ctx.keys[id] = key
  end
  return key
end
local id_key = Context.id_key

--- The key of the place a name or a chain of fields from a name is, whatever the facts hold of it: a local's id, then
--- `.` and each field. Nil for any other expression.
function Context.path_key(ctx: Ctx, e: Ast.Exp): string?
  local at = peel(e)
  if (at.kind == "Name") then
    local id = at.binding
    return if id ~= nil then id_key(ctx, id) else nil end
  elseif (at.kind == "Field") then
    local base = Context.path_key(ctx, at.object)
    return if base ~= nil then base .. "." .. at.name else nil end
  end
  return nil
end
local path_key = Context.path_key

--- Where an assignment dropped the fact the place of `node` had, or nil.
function Context.dropped_by(ctx: Ctx, node: Ast.Node): Scopes.Place?
  if next(ctx.flow.gone) == nil then
    return nil
  end
  local at = peel(node)
  if (at.kind == "Name") or (at.kind == "Field") then
    local key = path_key(ctx, at)
    return if key ~= nil then ctx.flow.gone[key] else nil end
  end
  return nil
end

--- Whether `t` is `nil` or has the nil flag.
function Context.nilable(t: Type): boolean
  return t.tag == "nil" or ((t.tag == "union") and t.nilable)
end

function Context.is_bool(t: Type): boolean
  local tag = t.tag
  return tag == "boolean" or tag == "true" or tag == "false"
end

function Context.is_text(t: Type): boolean
  return t.tag == "string" or ((t.tag == "named") and t.decl.kind == "enum" and not t.value)
end

--- Whether `t` is a string whichever value it holds: [`Context.is_text`], or a union of enums and strings with no nil in it.
function Context.all_text(t: Type): boolean
  if Context.is_text(t) then
    return true
  elseif (t.tag == "union") and not t.nilable then
    for _, m in ipairs(t.members) do
      if not Context.is_text(m) then
        return false
      end
    end
    return true
  end
  return false
end

function Context.is_enum(t: Type): boolean
  return (t.tag == "named") and t.decl.kind == "enum"
end
local is_enum = Context.is_enum

--- Whether `t` is a value of an integer enum, an `integer` to every operator; the enum's table is not one.
function Context.is_integer_enum(t: Type): boolean
  return (t.tag == "named") and t.decl.kind == "integer_enum" and not t.value
end

--- `t` as a reader of the collection it is through sees it: a `mut` collection in it is a view, through arrays,
--- maps and unions and not through a named type.
function Context.view(store: Store, t: Type): Type
  if not t.has_mut then
    return t
  elseif (t.tag == "array") then
    return store:array(Context.view(store, t.element), false)
  elseif (t.tag == "map") then
    return store:map(t.key, Context.view(store, t.value), false)
  elseif (t.tag == "union") then
    local members: mut {Type} = {}
    for i, m in ipairs(t.members) do
      members[i] = Context.view(store, m)
    end
    if t.nilable then
      members[#members + 1] = store:atom("nil")
    end
    return store:union(members)
  end
  return t
end

local record MembersMemo
  --- [`Types.taken_back`] when the lists were made: once it moves, a list may name a type or read a body taken back.
  taken_back: integer
  --- The list of each type asked for, by its id: a store gives an id once, until it takes types back.
  lists: mut {integer: {Type}}
  --- The type each list is of, by its id: a type of another store, with an id of its own, is not given its list.
  of: mut {integer: Type}
end
--- The memo of each store, weak by the store. A tag test on a union of 60 records asks for the same list again and again.
--- A memo holds its types, which the store holds only weakly, so a check drops the one the last check of the store made
--- ([`drop_members`]).
local members_memo: mut {Store: MembersMemo} = setmetatable({}, { __mode = "k" })

--- Drops the lists [`members_of`] keeps for `store`, and the types they hold.
function Context.drop_members(store: Store)
  members_memo[store] = nil
end

--- Whether `t` is an alias whose body is not known yet: [`Types.unfold`] gives it back as it is.
local function unread_alias(t: Type): boolean
  return (t.tag == "named") and t.decl.kind == "alias"
end

--- The members of a union (the nil flag as `nil`), or the type alone. A recursive alias is read as the type it
--- names, one level: its members stand for it, a member of a union that is one as well, so a test or a literal sees
--- the forms a value of it is. What a member of that holds (`{Json.Value}`) is left as it is.
function Context.members_of(store: Store, t: Type): {Type}
  local taken_back = Types.taken_back()
  local memo = members_memo[store]
  if memo == nil or memo.taken_back ~= taken_back then
    memo = { taken_back = taken_back, lists = {}, of = {} }
    members_memo[store] = memo
  end
  local held = memo.lists[t.id]
  if held ~= nil and memo.of[t.id] == t then
    return held
  end
  -- A list read through an alias with no body yet would change once the body comes, so it is not kept.
  local keep = true
  local out: mut {Type} = {}
  local function add(m: Type)
    if unread_alias(m) then
      keep = false
    end
    if (m.tag == "union") then
      for _, inner in ipairs(m.members) do
        out[#out + 1] = inner
      end
      if m.nilable then
        table.insert(out, store:atom("nil"))
      end
    else
      out[#out + 1] = m
    end
  end
  local whole = Types.unfold(t)
  if (whole.tag == "union") then
    for _, m in ipairs(whole.members) do
      add(Types.unfold(m))
    end
    if whole.nilable then
      table.insert(out, store:atom("nil"))
    end
  else
    add(whole)
  end
  if keep then
    memo.lists[t.id] = out
    memo.of[t.id] = t
  end
  return out
end
local members_of = Context.members_of

--- Whether `t` is an enum, or a union with one.
function Context.has_enum(ctx: Ctx, t: Type): boolean
  for _, m in ipairs(members_of(ctx.store, t)) do
    if is_enum(m) then
      return true
    end
  end
  return false
end

--- Whether `a` is below `b`, as the program's judge says.
function Context.below(ctx: Ctx, a: Type, b: Type): boolean
  if a == b or a.tag == "invalid" or b.tag == "invalid" or a.tag == "never" then
    return true
  end
  return ctx.judge:subtype(a, b)
end
local below = Context.below

--- Whether `a` may be passed to a parameter of type `b`.
function Context.accepts(ctx: Ctx, a: Type, b: Type): boolean
  return b.tag == "any" or below(ctx, a, b)
end

--- A text for the list of `items` joined by ", " and a last `joiner` ("or" by default).
function Context.listed(items: {string}, joiner?: string): string
  if #items <= 1 then
    return items[1] or ""
  end
  local head: mut {string} = {}
  for i = 1, #items - 1 do
    head[i] = assert(items[i])
  end
  return table.concat(head, ", ") .. " " .. (joiner or "or") .. " " .. items[#items]
end

--- The name of `names` nearest to `name`, within an edit or two, or "".
function Context.nearest(name: string, names: {string}): string
  local limit = NearNames.allowed(name)
  local best, found = limit + 1, ""
  for _, other in ipairs(names) do
    if other ~= name then
      local d = NearNames.distance(name, other, limit)
      if d < best or (d == best and found ~= "" and other < found) then
        best, found = d, other
      end
    end
  end
  return found
end

--- How many errors are reported that may say a type is not what the program meant: those in the body of a function leave its
--- type as it is written.
function Context.untrusted(ctx: Ctx): integer
  return #ctx.errors - ctx.body_errors
end

return Context
