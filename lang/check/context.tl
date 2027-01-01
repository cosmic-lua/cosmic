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
  by_name: mut {string: mut {Member}}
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

--- Bounds known in a numeric loop `for i = a, #t - b do` or `for i = #t - b, a, -1 do` whose body leaves the length
--- of `t` unchanged. While the body runs, `i` is an integer from `from` to the length of `t` minus `slack`. A read
--- `t[i + c]` is an existing element of `t` when `from + c` is 1 or more and `c` is at most `slack`
--- ([`Writes.counted_read`]).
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

--- Arrays `a` filled by a loop whose index counts 1, 2, 3 and so on and writes `a[i]` in every pass before any
--- `continue` ([`Writes.grow_in`]). At each write, the array has at least keys 1 to `i - 1`, so writing a non-nil
--- value at `i` either overwrites a key or appends ([`Writes.leaves_no_hole`]).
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
  --- The earliest code in the loop body, or in the `if` condition and block, that may change `t` or the index. It is
  --- a call, a comparison, a generic `for`, a `<close>` local or an assignment.
  node: Ast.Node
  --- Whether a range test was stopped, not a loop.
  ranged?: boolean
end

--- A range given to `table.unpack` that may reach past the array, recording which bounds are inside so the fix leaves
--- them.
local record Ranged
  --- Whether each key is a single integer shown in the call, not given by a function of the program.
  plain: boolean
  --- Whether the first key is 1 or more.
  starts: boolean
  --- Whether the last key is at most the length of the array.
  ends: boolean
end

--- A loop being walked: where its `break`s and `continue`s leave from.
local record Loop
  --- The states at the `break`s, met: nil where none.
  mut breaks?: Flow.State
  --- The states at the `continue`s, met.
  mut continues?: Flow.State
  --- What the loop knows of the arrays it fills in order, where it counts from 1 by 1.
  grow: Grow?
  --- What the loop knows of the keys around its index, where it counts the keys of an array.
  span: Span?
  --- What stopped the proof when the loop has the form of one that counts an array's keys, but its body may change
  --- the array. The hint for a read at the loop index names it.
  lost?: Lost
  --- Whether the loop is a `repeat`, whose condition sees the locals of its body. No `continue` may stand before one
  --- of those locals.
  mut scoped?: boolean
end

--- The edges of an `and` or an `or`: the state after it, and the states where it is true and false.
local record Edges
  post: Flow.State
  yes: Flow.State
  no: Flow.State
end

--- Locals assigned by a `local` statement or assignment from one call that returns one of several lists (such as
--- `local ok, r = pcall(f)`, or `v, why = f()` for a call returning `(T) | (nil, E)`). When a test of one local rules
--- out some lists, the other locals get the types from the lists that pass.
local record Tie
  --- Unique identifier for this tie, used in the keys of its facts ([`Narrowing.tie_key`]).
  mark: string
  --- The ids of the locals, in order.
  ids: {integer}
  --- The lists the call may return.
  lists: {Alt}
  --- The line of the test that ruled out each list, by the list's number, or 0 when tests on several lines did.
  ruled_out: mut {integer: integer}
end

--- Types that a function body gives to untyped outer locals, along with the inputs the body was walked with.
local record BodyFills
  --- The locals around the function that the body, or a function in it, names.
  names: {integer}
  --- The inputs the body was walked with: the function's own type (which its call may supply), the flow facts (nil
  --- before the first walk), and the types of `names`.
  mut fn: Type
  mut flow: Flow.State?
  mut types: {integer: Type}
  --- The locals in `names` that had no type yet, each with the type the body gave it. Holds invalid if the body
  --- refused it, or false if the body gave none.
  mut fills: {integer: Type | false}
end

--- A function being checked.
local record Frame
  --- What it may return: a set of lists. Empty, it never returns.
  alts: {Alt}
  --- The type of each value `...` stands for, or nil where it has no rest parameter.
  rest: Type?
  --- Whether it is the module's own chunk, whose `return` is what `require` returns.
  chunk: boolean
  --- Whether the return list was written, used for error messages and to decide whether each `return` is a boundary
  --- to check.
  declared: boolean
  --- The function as the program calls it ([`Boundary`]'s `owner`); "" for the chunk.
  owner: string
  --- Whether a `return` gave a value when no return list was written, meaning the function's type is not what was
  --- meant.
  mut unsure: boolean
  --- The values each `return` walked so far gives, and the returns with a different number of values than the
  --- function declares. [`lang.check.returned`] reports both at the end of the function.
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
  --- Walker callbacks defined by lang/check/init.tl for the lang/check/ modules it requires. They compute an
  --- expression's type and value lists, the edges out of a condition, and the walk of statements.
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
  --- The names of the in-scope binders' type parameters (outermost first, for display) and their bounds.
  binders: mut {{string}}
  bounds: mut {{Types.TParam}}
  --- Type parameter names for generic functions declared in this module, keyed by each function type's id. Errors use
  --- them to show the author's names (`function<Item>(Item): Item`) instead of letters.
  fn_names: mut {integer: {string}}
  --- How many generic-call arguments are being checked: a literal there has no type to be checked against.
  mut lenient: integer
  --- The `==` or `~=` whose operand is being checked against the other operand's type. A string literal there that is
  --- not an enum member makes the test always false (or true).
  mut comparing?: Ast.Binary
  --- The `and` or `or` whose right operand is being checked. A test there that the left operand already decided
  --- (`k ~= "a" or k ~= "b"`) is told the other operator.
  mut joining?: Ast.Binary
  --- What is known before `joining`: the types that its operands may find.
  mut joining_from?: Flow.State
  --- Set while checking the arguments of a generic call. A function argument there is held to its instantiated
  --- parameter types, which no declaration spells, so it never drops a trailing parameter.
  mut no_drop: boolean
  members: mut {Decl: Members}
  --- The same for a declaration used as a value, which also has its statics.
  value_members: mut {Decl: Members}
  --- The `function R.m(...)` statements at the top of the module that the walk has not passed, by declaration and name.
  pending: mut {Decl: mut {string: boolean}}
  --- What the functions read of those statics, for the functions the module runs as it loads ([`lang.load_order`]).
  mut load: LoadOrder.State
  --- The local returned by the module's last statement when it is a record of the module's own (the module's table),
  --- or nil otherwise. The ids of statements in the chunk itself, not in a block or function within it. The fields of
  --- the table that a statement has given (`inits_module` in [`lang.check`]).
  module_table: integer?
  top: {integer: boolean}
  initialized: mut {string: boolean}
  --- The fields of the module's table assigned by a chunk-level `M.f = v` statement, tracked in `pending` like
  --- function statements. Also whether the walk has passed a chunk-level `return` outside any function, which may
  --- have handed the table out before the last statement.
  given: mut {Decl: mut {string: boolean}}
  mut handed: boolean
  --- The id of the function being walked, 0 in the chunk.
  mut within: integer
  --- The class for each class table literal, by node id.
  literals: mut {integer: Decl}
  --- The fields each table literal with a spread copies, by the id of its node.
  spreads: mut {integer: {string}}
  --- The table literals whose spread copies the entries of a map, by the id of the node.
  map_spreads: mut {integer: boolean}
  --- The record each method call of one of its functions takes, by the id of the call ([`Check.Checked`]'s `receivers`).
  receivers: mut {integer: Decl}
  --- The tests of a record by its tag, by the id of the tested type's node ([`Check.Checked`]'s `tags`).
  tags: mut {integer: {string}}
  --- The classes whose declaration the walk has passed. A literal or test of a class before its declaration reads a
  --- name that is not yet its table.
  declared: mut {Decl: boolean}
  --- The type of a field read through a union, by the union and the field.
  union_fields: mut {string: Type}
  --- Field reads that only test whether a method exists (`a.cb ~= nil`, `if a.cb then`). Nothing of the method
  --- escapes through them, so they do not use it as a value.
  probes: mut {integer: boolean}
  --- Logical expressions whose value is consumed only as a condition.
  condition_logic: mut {integer: boolean}
  --- The nodes a left-leaning chain visits and has not yet applied, the innermost last.
  spine: mut {Ast.Exp}
  --- The overloads the callee last found, and the node that found them.
  mut cands?: {Type}
  mut cand_node?: Ast.Node
  --- Locals assigned a function literal with no written type, by id. Their type shows each parameter.
  written_functions: mut {integer: boolean}
  --- The statement after the current one in a block walk, as the current statement begins.
  mut after?: Ast.Stat
  --- The `or` that has an `and` for its left operand, by the id of the `and`.
  ternaries: mut {integer: Ast.Binary}
  --- The `and` and `or` operators that were refused, by id. An enclosing condition reports nothing more about one
  --- when it still has a type ([`Context.kept`]).
  refused_logic: mut {integer: boolean}
  --- What the operands of an `and` or an `or` said, by the id of the operator, until the operator around it takes them
  --- ([`Operators.repeats`]).
  said_operands: mut {integer: mut {string: boolean}}
  --- The type of the right operand of each `and` and `or`, by the id of the operator. As a condition, the right
  --- operand is the one whose value is asked. The left is checked where it is walked.
  right_types: mut {integer: Type}
  --- The calls where one value was taken though they may return more, by id. An `or` after one cuts the rest.
  spare: mut {integer: boolean}
  --- Calls to one function that is neither overloaded nor generic, by id. Their lists are the function's own,
  --- whatever their arguments are ([`Calls.dispatch`]). Each holds the errors reported that may say a type is wrong
  --- ([`Context.untrusted`]) before its arguments were checked.
  plain_calls: mut {integer: integer}
  --- The offsets of the names the scope builder reported unknown, once asked for.
  mut unknown?: {integer: boolean}
  invalid: Type
  nil_type: Type
  --- What is known at the current point in the walk ([`lang.flow`]), and how many settling passes of a loop are open.
  --- Settling passes report nothing, because the pass that follows reports. They enter a function body only for the
  --- types it gives tables that have none yet ([`Unfilled.asked_of_body`]).
  mut flow: Flow.State
  --- Locals of the enclosing code that an assignment may change after the function being walked is made. Inside the
  --- function such a local is not a place, because a test there narrows only a local that is fixed from then on.
  mut unfixed_now: {integer: boolean}
  --- The locals the assignment being checked assigns, whose function literals name them while they are unset.
  mut assigning: {integer: boolean}
  mut quiet: integer
  --- How many reports the quiet walks dropped.
  mut muted: integer
  --- How many quiet walks testing a proof of keys ([`Writes.keeps_length`] with calls pending) the walk is inside. A
  --- loop or range test within one takes its proof on trust, and the walk after tests it. This keeps the cost of
  --- nested proofs linear in their depth.
  mut proving: integer
  --- How many `<close>` local scopes the walk is inside. A handler runs when the scope ends, so no test of an array's
  --- length is believed there ([`Tests.length_edges`]).
  mut closers: integer
  --- The module that declares the callee of the call being dispatched, "" where the walk does not know it.
  mut callee_module: string
  --- The library module that a node was given by, by node id. Holds only the function a call calls or a local names
  --- (`local run = Child.run`), what wants the table literal, and the member read or written.
  given_by: mut {integer: string}
  --- The module of the declaration the last member read took its member from, "" where it had none.
  mut member_module: string
  --- The expression that read it.
  mut member_node?: Ast.Node
  --- The call argument being checked: [`Naming.report`] gives it to the error it files.
  mut argument?: Codes.Argument
  --- The module of the declaration that wants the value being checked, when that value is a field of a literal or a
  --- receiver and not an `argument`. Set to "" for any other.
  mut wanted_by: string
  --- Added to the fix of an error reported now: what a call spilling values into later parameters did ([`Calls.spill_note`]).
  mut spill?: string
  --- The loops being walked, innermost last.
  mut loops: mut {Loop}
  --- Map reads, by node id. An index read that may be nil there is a missing key, not a key past the end (`index_fix`
  --- in [`lang.check`]).
  map_reads: mut {integer: boolean}
  --- The range tests of the `if` arms being walked ([`Writes.ranges_of`]), innermost last. Writes
  --- ([`Writes.leaves_no_hole`]) and reads ([`Writes.counted_read`]) at the tested index rely on them.
  mut ranges: mut {Range}
  --- Range tests of the `if` arms being walked whose condition or block stopped them from proving the keys of the
  --- array they test ([`Writes.range_tests`]), innermost last. The hint of a read at the tested index names these.
  mut lost_ranges: mut {Lost}
  --- Loop index bindings that count up from 1 or more, over `ipairs` or by number, by binding id. Each is an integer
  --- of 1 or more for as long as it lives, because nothing assigns it.
  positive: mut {integer: boolean}
  --- The calls of `table.unpack`, by the id of the node, whose range may reach past the array ([`Calls.unpacked`]).
  ranged: mut {integer: Ranged}
  --- The key of each local's place, by id.
  keys: mut {integer: string}
  --- The edges of the `and`s and `or`s evaluated, by the id of the node.
  edges: mut {integer: Edges}
  --- The ties each local has been in ([`Tie`]), by its id. The one it is in at a place is the one whose fact stands there.
  ties: mut {integer: mut {Tie}}
  --- By function id: the outer locals the function reads (named where it is made), and those an assignment may change
  --- after it is made ([`Scopes.Capture.after`]). No fact from the enclosing code holds inside the function for those
  --- unfixed locals.
  reads: mut {integer: mut {Scopes.Var}}
  unfixed: mut {integer: mut {integer: boolean}}
  --- What the program does with the locals that hold a table literal ([`Writes.privacy`]), worked out the first time a write
  --- asks.
  mut privacy?: Privacy
  --- The field names the program writes on each table literal assigned to a local, by literal node id
  --- ([`TableLiterals.writes`]). Computed the first time a literal asks.
  mut literal_writes?: {integer: {string: boolean}}
  --- The records inferred for literals with named items, by the text of their fields ([`TableLiterals.inferred`]).
  inferred: mut {string: Decl}
  --- The reads of narrowed places, by the id of the node of the read.
  narrowed: mut {integer: Narrowed}
  --- Calls that run no code of the program, by node id ([`Tests.inert_callee`]). Facts about an array's length stand
  --- through them.
  inert: mut {integer: boolean}
  --- Comparisons that run program code as a call does, by node id. They compare two values of a class (calling `__lt`
  --- or `__le`) or two of a type parameter bounded by `Ordered`, which a class may meet.
  runs: mut {integer: boolean}
  --- Parameters of checked functions, by parameter binding id. Also holds return values and written fields, by the id
  --- of the value expression or target.
  boundaries: mut {integer: Boundary}
  --- The type of each expression typed, by the id of its node.
  types: mut {integer: Type}
  --- The function each call took, by the id of the call node ([`Check.Checked.callees`]).
  callees: mut {integer: Type}
  --- The text of each local given a string literal and never assigned, by id. Used for a literal pattern or format
  --- held in a local.
  consts: mut {integer: string}
  --- Schemas whose handles' SQL the rest of the module stops reading. A handle of such a schema was sent SQL that may
  --- create a table or attach a database, or was migrated ([`Calls.sql_arguments`]).
  mut unread_schemas: mut {Decl: boolean}
  --- Locals given `nil` with no type, by id, until the first store of another value gives each a type, and their
  --- count ([`Unfilled.start_nil`]).
  nil_starts: mut {integer: boolean}
  mut nil_starts_n: integer
  --- The locals made from an empty literal with no type, by id, until the first store in each gives it one ([`lang.check.unfilled`]).
  unfilled: mut {integer: Ast.Table}
  --- The literals of the locals in `unfilled`, by id: they take no type of their own.
  unfilled_literals: mut {integer: boolean}
  --- Literals, by id, given as an argument where a type parameter only they fix is wanted
  --- (`Json.array({ 1, Json.null })`). Also includes literals that are items of one, written alone or in parentheses.
  --- Items with no common type form the union of their types, which solves the type parameter.
  united_literals: mut {integer: boolean}
  mut unfilled_n: integer
  --- What a quiet walk last found each function body gives the unfilled locals it names, by function id
  --- ([`Unfilled.asked_of_body`]).
  body_fills: mut {integer: BodyFills}
  --- Whether the value of a first store is being walked for its type alone, which no function body inside it changes.
  --- The walk that checks the value comes after.
  mut asking: boolean
  --- Locals that a first store by field name (`c.x = v`) turned into a map of string, by id. A field of such a local
  --- is written and read as the key of its name ([`lang.check.unfilled`]).
  field_maps: mut {integer: boolean}
  --- The statement that drops every value of a call on purpose, by the id of the single local assigned a call that
  --- may return a failure. The error for an unread local names this statement.
  discards: mut {integer: string}
  --- The lists of each call whose first value alone was kept, by the id of its node ([`ValueLists.kept_value`]).
  kept: mut {integer: {Types.Alt}}
  --- Result columns of each `rows` or `one` call on a `local schema` handle with literal SQL that SQLite prepares
  --- against it, by call id.
  call_columns: mut {integer: {Sql.Column}}
  --- The result columns of the rows each local holds, by id: a local given `db:rows(sql)` of a handle
  --- of a `local schema` ([`Calls.result_columns`]).
  row_lists: mut {integer: {Sql.Column}}
  --- The result columns of the row each local holds, by id. Applies to a local given `db:one(sql)`, a `for` variable
  --- over a list in [`Ctx.row_lists`], or the parameter of the function given to `db:map`.
  row_columns: mut {integer: {Sql.Column}}
  --- The columns the module tests for NULL (`row:null(3)`, `row:kind(3)`), whatever the row. A helper may test it
  --- under another name. 0 stands for a column that is not a literal. Built at the first read of a column that may be
  --- NULL.
  mut null_tests: {integer: boolean}?
  --- The integer literal as written (`0`) that starts each local declared without a type, by binding. This marks an
  --- `integer` the program may mean as a `number`.
  starts: mut {integer: string}
  --- The name the assignment being checked writes, which `refused` in [`lang.check`] reads for the fix of a `number` it refuses.
  mut written?: Ast.Name
  --- The string library function name held by each local that is given one and never assigned, by id.
  library: mut {integer: string}
  --- The type each local declares in its statement, by its binding id. Shows where a view is declared when code
  --- writes to it ([`Writes.view_rewrite`]).
  annotated: mut {integer: Ast.Type}
  --- Each `s:sub(...)` where `s` is a string, by the call's id. Its bounds limit what it returns
  --- ([`Operators.short_range`]).
  string_subs: mut {integer: boolean}
  --- The reads of `table.move` not yet taken as the callee of a call, by the id of the node ([`Writes.move_stray`]).
  moves: mut {integer: Ast.Node}
  --- Whether the type of each node is kept in `types`.
  typed: boolean
  --- The last field read in a chain and the type of the value it was read from, used to refuse a method called with
  --- `.`.
  mut field_node?: Ast.Node
  mut field_base?: Type
  --- The errors that leave every type known, kept apart from `errors` until the module is checked.
  spelled: mut {Codes.Error}
  mut unite: function(Type, Type): Type
  mut covers: function(Type, Type): boolean
  --- What [`lang.generics`] reads types through, made when a generic call first needs it.
  mut hooks?: Generics.Hooks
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

--- Returns `t` as a program writes it. A part refused where it is written has no type and appears as `...`.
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

--- Returns the type of an expression refused at `node`, whose type would be `t` if allowed. Normally it has no type,
--- so one mistake is reported once. Where a marker holds the refusal ([`Declarations.Input.held`]), it keeps `t` so
--- the program continues with its value and a wrong use of it is another mistake.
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

--- Returns the full token text of `node`, with spaces between tokens collapsed to one and no comments. Used by
--- rewrites that write the node again.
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

--- Whether a comment appears between the tokens of `node`. A rewrite using [`full_text`] would drop the comment, so
--- no rewrite is offered there.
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

--- Whether `node` reads or writes a field of a local that became a map with string keys on its first field store
--- (`ctx.field_maps`). The field name is the key.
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

--- Returns the place key for a name or a field chain starting from a name, regardless of what facts hold for it. The
--- key is the local's id followed by `.` and each field, or nil for any other expression.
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

--- Returns where an assignment dropped the fact held for the place of `node`, or nil.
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

--- Whether `t` is a value of an integer enum, which acts as an `integer` for every operator. The enum's table is not
--- one.
function Context.is_integer_enum(t: Type): boolean
  return (t.tag == "named") and t.decl.kind == "integer_enum" and not t.value
end

--- Returns `t` as seen by a reader of the enclosing collection. Every `mut` collection in `t` becomes a view,
--- recursing through arrays, maps and unions, but not through named types.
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
  --- [`Types.taken_back`] when the lists were built. Once it changes, a cached list may reference a type or body that
  --- was taken back.
  taken_back: integer
  --- The list for each type asked for, by its id. A store gives each id once until it takes types back.
  lists: mut {integer: {Type}}
  --- The type each list belongs to, by its id. A type from another store, which has its own ids, is not given that
  --- list.
  of: mut {integer: Type}
end
--- The memo for each store, keyed weakly by store. A tag test on a union of 60 records asks for the same list
--- repeatedly. A memo holds types that the store holds only weakly, so each check drops the previous check's memo
--- ([`drop_members`]).
local members_memo: mut {Store: MembersMemo} = setmetatable({}, { __mode = "k" })

--- Drops the lists [`members_of`] keeps for `store`, and the types they hold.
function Context.drop_members(store: Store)
  members_memo[store] = nil
end

--- Whether `t` is an alias whose body is not known yet, so [`Types.unfold`] returns it unchanged.
local function unread_alias(t: Type): boolean
  return (t.tag == "named") and t.decl.kind == "alias"
end

--- Returns the members of a union (including `nil` for the nil flag), or `t` alone. A recursive alias is expanded one
--- level to the type it names, including when it is a member of a union, so a test or literal sees the forms a value
--- can have. Types inside a member (`{Json.Value}`) are left as they are.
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

--- Returns the name in `names` nearest to `name`, within an edit or two, or "".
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

--- Returns the count of reported errors that may mean a type is not what the program intended. Errors inside a
--- function body leave its written type intact.
function Context.untrusted(ctx: Ctx): integer
  return #ctx.errors - ctx.body_errors
end

return Context
