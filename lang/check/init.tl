--- The checker's expressions and flow: every expression and statement of a module's bodies is typed against the
--- declarations [`lang.declarations`] lowered, using [`lang.relation`] and the facts held by [`lang.flow`].
---
--- [`Check.check`] walks a lowered module in source order. [`lang.check.expressions`] infers each expression using the expected type of
--- its position when there is one. Only literals use the expected type: tables, functions, strings for an enum, and
--- booleans for `true`. The inferred type must be below the expected type. Otherwise, the error names the rule, the
--- place, and the change that fixes it ([`lang.check_codes`]).
---
--- **Its files.** This file holds the spine of the walk: the statements in order, the bodies of declarations and
--- functions, and `if`. [`lang.check.expressions`], [`lang.check.locals`], [`lang.check.assignments`],
--- [`lang.check.returns`] and [`lang.check.loops`] hold the other statements and the expressions. The modules of lang/check/ it requires hold the rest, each requiring only those below it:
--- [`lang.check.context`] (the state of a check), [`lang.check.naming`], then members, refusals, names, values,
--- table_literals, fields, places, writes, tests, functions, operands, calls, narrowing, generic_calls, operators,
--- and entry. A module below the spine calls the walk through `ctx.walk` ([`Context.Ctx.Walk`]), which
--- [`Check.check`] fills with the functions of this file and of [`lang.check.expressions`]. The five modules above call through
--- it what they cannot require.
---
--- **What it checks.** Literals, names, fields, indexes, operators and concatenation; calls, with the first-match
--- rule of overloads; table literals against the expected type (records included); assignments, writes to fields
--- (fixed unless `mut`) and indexes (views are never written, and an array grows by an append); returns against the
--- declared list; conditions (booleans or optionals) and the honest `or` and `and`; numeric keys, views and `mut`
--- collections, records and maps.
---
--- **Generic calls.** Calling a generic function (including a generic overload) instantiates it. Each type parameter
--- is solved from the receiver and arguments, then from the expected return type ([`lang.generics`]), and checked
--- against its bound. The instantiated function is then applied like any other. `pcall`, `xpcall`, `ipairs`, `assert`
--- and `table.insert` are declared this way ([`lang/stdlib.d.tl`]). A generic function is a value of the function
--- types its parameters can be taken from ([`lang.relation`]).
---
--- **Calls.** A method called through a union of declarations is typed when every member declares it alike once the
--- receiver is the union, and reported (`not_callable`) otherwise. The last argument of a call may add values (a call
--- or `...` that ends in `T...`). Those values fill the remaining parameters, each of which may stay empty, so the
--- call is held to `T?` for them and `T` for the rest parameter. Argument literals are checked against the overload
--- taken. A function literal or a string literal fits an overload by its form: the arguments it takes, or the enum
--- that has it.
---
--- **Classes.** A class is a nominal type. A class value is made only by a table literal typed as the class that
--- names every field, including `?` fields as `name = nil` ([`Check.Checked.literals`] tells the code generator which
--- literals make one). There is no other way to make one: a declaration used as a value is a type of its own, and no
--- `setmetatable` call is typed (`setmetatable_call`). A literal or an `is` check of a class is allowed only where
--- the class's table is in reach (`class_scope`). A `<close>` local holds a class or userdata record that declares
--- `__close` as a method, and never nil (`close_not_closable`).
---
--- **Flow.** The walk tracks what is known at the current point ([`lang.flow`]): narrowed places, unassigned locals,
--- and whether control reaches the point. A place is a local, or a path of fixed fields (not `mut`) of a record,
--- class, or interface from a local. A place is narrowed by `x ~= nil`, `x == nil`, the truthiness of an optional,
--- `v is T`, `type(v) == "..."`, a tag compared with a literal (`v.kind == "a"`), `not`, `and` and `or` of these,
--- `assert(c)`, and a branch that ends its block (`return`, `break`, `continue`, or a call of a function declared
--- `never`). An `if` meets the ends of its arms. The locals of `local ok, r = f()` are tied when `f` returns one of
--- several lists (`pcall`, `xpcall`, or a function declared `(T) | (nil, E)`): testing one (`ok`, `not ok`,
--- `ok == true`, `ok == nil`) narrows the others to the remaining lists until one of them is assigned alone
--- ([`Context.Tie`]). A loop is walked to a fixed point, and its head is where the entry and the back edge meet. An
--- assignment drops the facts for the local and any paths from it, then narrows the local to the view of the value's
--- type when that is below the declared type (an initializer does the same). A function starts from the outer flow
--- facts, except those of a local assigned after the function is made ([`Scopes.Capture.after`]). Flow checking
--- reports `missing_return`, `not_assigned` (a local declared with no value, read or named by a function made before
--- every path assigns it), `unreachable`, and `narrowing_dropped`.
---
--- **What it leaves.** A global the declarations lack, and a required module that returns nothing the checker has a
--- type for, are typed `invalid` and reported (`unchecked_binding`). No `invalid` is silent. The only other `invalid`
--- stands for a mistake already reported by this checker or by lowering the declarations.
---
--- **Types of names.** A local, parameter or loop variable has the type its annotation or value gives. A record or
--- class name used as a value ([`Fs.read`]) has the declaration's own type. A module (`require("cosmic.fs")`) is the
--- declaration it returns. A global is the declared global record or the value a declaration file gives it
--- ([`Declarations.Program.values`]).
---
--- **Spines.** A left-leaning chain (`a + b + c`, `a.b.c`, `f()()`) is walked without recursion, so a chain of any
--- length is checked. Nested forms (arguments, the right operand of `..` and `^`, blocks) recurse as deep as the
--- parser allows (200).
local Array = require("cosmic.array")
local Ast = require("lang.ast")
local Codes = require("lang.check_codes")
local Declarations = require("lang.declarations")
local Flow = require("lang.flow")
local Lexer = require("lang.lexer")
local LoadOrder = require("lang.load_order")
local Relation = require("lang.relation")
local Types = require("lang.types")

local type Type = Types.Type
local type Decl = Types.Decl
local type Scopes = require("lang.scopes")

local Context = require("lang.check.context")
local Naming = require("lang.check.naming")
local type Ctx = Context.Ctx
local type Range = Context.Range
local type Lost = Context.Lost
local base_of = Context.base_of
local below = Context.below
local quoted = Context.quoted
local report = Naming.report
local show = Context.show
local subject = Context.subject

local Refusals = require("lang.check.refusals")
local Names = require("lang.check.names")
local ValueLists = require("lang.check.values")
local TableLiterals = require("lang.check.table_literals")
local Unfilled = require("lang.check.unfilled")
local Unused = require("lang.check.unused")
local Fields = require("lang.check.fields")
local Places = require("lang.check.places")
local Writes = require("lang.check.writes")
local Tests = require("lang.check.tests")
local Functions = require("lang.check.functions")
local Narrowing = require("lang.check.narrowing")
local Operators = require("lang.check.operators")
local condition = Narrowing.condition
local expect = Refusals.expect
local function_body = Functions.function_body
local function_type = Functions.function_type
local member_read = Fields.member_read
local merge_all = Places.merge_all
local name_value = Names.name_value
local readable = TableLiterals.readable
local static_words = Fields.static_words
local subsume = Places.subsume
local Expressions = require("lang.check.expressions")
local Locals = require("lang.check.locals")
local Assignments = require("lang.check.assignments")
local Returns = require("lang.check.returns")
local Loops = require("lang.check.loops")

local record Check
  type Error = Codes.Error
  type Argument = Codes.Argument
  type Rewrite = Codes.Rewrite

  --- See [`Context.Narrowed`].
  type Narrowed = Context.Narrowed

  --- See [`Context.Role`].
  type Role = Context.Role

  --- See [`Context.Boundary`].
  type Boundary = Context.Boundary

  --- What checking a module returns.
  record Checked
    --- The errors, in source order.
    errors: {Codes.Error}
    --- The type of each local, parameter and loop variable that was given one, by [`Scopes.Var.id`].
    vars: {integer: Type}
    --- The class of each table literal that constructs a class value, by node id. Each is a class of this module that
    --- the code generator writes as a class literal.
    literals: {integer: Decl}
    --- The field names a table literal with a spread copies from its source, in the order the record declares them,
    --- by the literal's node id. The code generator writes them before the fields given after the spread.
    spreads: {integer: {string}}
    --- The table literals with a spread that copies the entries of a map, by the literal's node id.
    map_spreads: {integer: boolean}
    --- The non-generic record whose function a method call invokes (`v:m(...)` for `function R.m(self: R, ...)`), by
    --- call node id. Because a record value holds only its fields, the code generator writes the call as
    --- `R.m(v, ...)`.
    receivers: {integer: Decl}
    --- How the code generator tests `v is R` for a record `R` distinguished by a run-time tag, by the tested type's
    --- node id. Each entry lists the tag field followed by the strings it holds in `R` (`{ "kind", "circle" }`), or
    --- `{ "" }` when `R` is the only table the value may be (tested with `type(v) == "table"`).
    tags: {integer: {string}}
    --- The reads of a place whose type a test narrowed, in source order: what the checker concluded, for a run
    --- that checks it ([`Check.Narrowed`]).
    narrowed: {Narrowed}
    --- The typed boundaries the program declares, in source order ([`Check.Boundary`]):
    ---
    --- - Parameters of every function whose body was checked, except the variadic parameter, `self`, parameters typed
    ---   `any`, and parameters with no written type (a function literal that takes its parameter types from where it
    ---   is passed).
    --- - Values given by a `return` of a declared list.
    --- - Fields of a record, class or interface written by an assignment.
    --- - Locals of a `local` that declares its types or takes what a Lua library function returns.
    boundaries: {Boundary}
    --- The type of each expression that was typed, by the id of its node (empty where the check was asked not to keep them,
    --- `typed` false; kept by default): the type report the readers of the build take ([`lang.driver`]). A name, a
    --- literal, a call (the first value of the first list it returns), an operator and each link of a chain has one, as the
    --- checker left it after the narrowing there; the callee of a call of an overloaded function has the overload taken. These
    --- have none: the target of an assignment, the string of a `require`, the head name of a `function M.f()` statement, a `...`,
    --- a type name (see [`Declarations.Lowered.types`]) and a node the checker did not reach (a body it skipped).
    types: mut {integer: Type}
    --- The function each call and method call took, by the id of the call node (empty where `typed` is false): the type of
    --- the callee for a call of one function, the overload taken (instantiated, for a generic one) for a call of several.
    --- A method call has no node for its callee, so this is the only place its function type is kept
    --- ([`lang.syntax_contracts`] reads whether a method returns a reason). A call whose callee is no function has none.
    callees: {integer: Type}
  end

  --- Checks `input`, which `program` has lowered into `lowered` ([`Declarations.Program.lower`]), and returns its
  --- errors. The modules it requires must be lowered. A type whose declaration has no body raises
  --- `relation: <declaration> is not defined`. When `typed` is false, node types are not kept
  --- ([`Check.Checked.types`]), which saves the time of recording them. The hints are the same, since they read what
  --- they need as they go.
  check: function(program: Declarations.Program, input: Declarations.Input, lowered: Declarations.Lowered,
                  typed?: boolean): Checked

  --- Every [`Codes.Code`] an error may have, each with its row in [`Check.catalog`].
  codes: {Codes.Code}

  --- The rule behind each code of [`lang.check_codes`].
  catalog: {Codes.Row}

  --- Library advice for declared types, naming their functions, keyed by `<module> <name>`. It is added to the fix
  --- when a value matches none of the arms of a recursive alias, and replaces the generic fix when a table literal is
  --- expected as an interface. A key `<module> <name> .<field>` is added to the fix for a field the type does not
  --- have (a former field).
  advice: {string: string}
end

Check.codes = Codes.codes
Check.catalog = Codes.catalog
Check.advice = Refusals.advice

--- The bodies of the methods of a class, and of the declarations nested in a record, interface or class.
local function declaration_bodies(ctx: Ctx, node: Ast.Node, decl: Decl?)
  local members: {Ast.Member} = {}
  if (node.kind == "Record") or (node.kind == "Interface") or (node.kind == "Class") then
    members = node.members
  end
  local body = if decl ~= nil then decl.body else nil end
  local binder = decl ~= nil and body ~= nil and #body.tparams > 0
  if binder and decl ~= nil and body ~= nil then
    local names: mut {string} = {}
    for _, p in ipairs(body.tparams) do
      names[#names + 1] = p.name
    end
    local tparams = Relation.binder(decl)
    ctx.judge:enter(tparams)
    ctx.binders[#ctx.binders + 1] = names
    ctx.bounds[#ctx.bounds + 1] = tparams
  end
  if decl ~= nil then
    -- Before any body: a method names the others.
    for _, m in ipairs(members) do
      if (m.kind == "Method") then
        LoadOrder.define(ctx.load, decl, m.name.name, m.id)
      end
    end
    -- The interfaces it lists, and those they extend: a method called through one may be a method of this class.
    local to_visit: mut {Type} = {}
    if body ~= nil then
      for _, super in ipairs(body.supers) do
        to_visit[#to_visit + 1] = super
      end
    end
    local seen: mut {Decl: boolean} = {}
    while #to_visit > 0 do
      local super = assert(table.remove(to_visit))
      if (super.tag == "named") and seen[super.decl] ~= true then
        seen[super.decl] = true
        LoadOrder.implement(ctx.load, super.decl, decl)
        local above = super.decl.body
        if above ~= nil then
          for _, next_super in ipairs(above.supers) do
            to_visit[#to_visit + 1] = next_super
          end
        end
      end
    end
  end
  for _, m in ipairs(members) do
    if (m.kind == "Method") then
      local ft = ctx.lowered.types[m.id] or ctx.invalid
      function_body(ctx, m.params, m.body, ft, Declarations.parameter_names(m.typeparams), m, m.rets ~= nil, m.id,
        (if decl ~= nil then decl.name else "?" end) .. "." .. m.name.name)
    elseif (m.kind == "Record") or (m.kind == "Interface") or (m.kind == "Class") then
      local nested = ctx.lowered.decls[m.id]
      if nested ~= nil then
        ctx.declared[nested] = true
      end
      declaration_bodies(ctx, m, nested)
    end
  end
  if binder then
    ctx.judge:leave()
    ctx.binders[#ctx.binders] = nil
    ctx.bounds[#ctx.bounds] = nil
  end
end

--- `function R.m(...)`: the function implements the field `m` of `R`.
local function function_statement(ctx: Ctx, s: Ast.Function)
  local head = s.path[1]
  if head == nil then
    -- The parser said the statement has no name; its body is still checked.
    function_body(ctx, s.fn.params, s.fn.body, function_type(ctx, s.fn, nil, "this function"), {}, s, s.fn.rets ~= nil,
      s.fn.id, "function")
    return
  end
  local owner = name_value(ctx, head)
  local waiting = if owner.tag == "named" then ctx.pending[owner.decl] else nil end
  if #s.path == 2 and head.binding ~= nil and head.binding == ctx.module_table then
    ctx.initialized[s.path[2].text] = true
  end
  if waiting ~= nil and #s.path == 2 then
    if waiting[s.path[2].text] == true then
      ctx.load.waiting = ctx.load.waiting - 1
    end
    waiting[s.path[2].text] = nil
  end
  local text = head.text
  for i = 2, #s.path do
    text = text .. "." .. s.path[i]!.text
  end
  local ft = function_type(ctx, s.fn, nil, quoted(text))
  if (owner.tag == "named") and owner.value and owner.decl.kind == "integer_enum" then
    -- The table of an integer enum is made whole where it is declared: a statement would replace `of` or `name` at run
    -- time with a function the checker does not read as theirs.
    report(ctx, "field_fixed", s, quoted(text) .. " defines a function in the table of the integer enum " ..
        quoted(Types.decl_name(owner.decl)) .. ", which holds its members, `of` and `name` and nothing more",
      "declare the function beside the enum (`local function ...`), and call " .. quoted(Types.decl_name(owner.decl) .. ".of") ..
        " or " .. quoted(Types.decl_name(owner.decl) .. ".name") .. " in it", { show(ctx, owner) })
  elseif owner.tag ~= "invalid" then
    local field_type: Type = owner
    for i = 2, #s.path do
      local part = s.path[i]!
      -- No rewrite: a `function a.b()` names its path, and `!` is no part of a name.
      local base = readable(ctx, s.path[i - 1]!, field_type, "it has no member to define", true)
      if base == nil then
        field_type = ctx.invalid
        break
      end
      field_type = member_read(ctx, part, base, part.text)
      ctx.cands, ctx.cand_node = nil, nil
    end
    if field_type.tag ~= "invalid" then
      -- A field of a generic declaration is typed by its type parameters, whose bounds a method's own must meet.
      local arity = if (owner.tag == "named") then owner.decl.arity else nil end
      local generic = arity ~= nil and arity > 0 and (owner.tag == "named") and owner.decl.body ~= nil
      if generic and (owner.tag == "named") then
        ctx.judge:enter(Relation.binder(owner.decl))
      end
      local _ = expect(ctx, s, ft, field_type, " as the declaration of " .. quoted(text))
      if generic then
        ctx.judge:leave()
      end
    end
  end
  if (owner.tag == "named") and #s.path == 2 then
    LoadOrder.define(ctx.load, owner.decl, s.path[2].text, s.fn.id)
  end
  function_body(ctx, s.fn.params, s.fn.body, ft, Declarations.parameter_names(s.typeparams), s, s.fn.rets ~= nil, s.fn.id, text)
end

--- `if`: each arm is walked under the state where its condition holds and earlier conditions do not. The state after
--- the `if` joins the ends of the arms and the path that took none.
local function if_statement(ctx: Ctx, s: Ast.If)
  local ends: mut {Flow.State} = {}
  local failed: mut {string: boolean} = {}
  local live = ctx.flow.live
  for _, arm in ipairs(s.arms) do
    local told, reached = #ctx.errors, ctx.flow.live or not live
    local _ = condition(ctx, arm.cond)
    Operators.arm_repeats(ctx, arm.cond, failed, reached, #ctx.errors > told)
    local yes, no = Expressions.edges(ctx, ctx.flow, arm.cond)
    ctx.flow = yes
    local waiting: mut {Ast.Node} = {}
    local ranges: mut {Range} = {}
    -- Each array has code of its own that may reach it: what ends the range of one leaves the others.
    local reaching: mut {{Ast.Node}} = {}
    local unsettled = false
    for _, range in ipairs(Writes.ranges_of(arm.cond, arm.body, waiting)) do
      local nodes = Writes.may_reach(ctx, waiting, range.object, range.var, base_of(arm.cond).first, arm.body.last)
      if Loops.may_be_inert(nodes) then
        ranges[#ranges + 1] = range
        reaching[#reaching + 1] = nodes
        unsettled = unsettled or #nodes > 0
      end
    end
    local lost: {Lost} = {}
    local walked = false
    local function walk()
      for _, range in ipairs(ranges) do
        ctx.ranges[#ctx.ranges + 1] = range
      end
      for _, stopped in ipairs(lost) do
        ctx.lost_ranges[#ctx.lost_ranges + 1] = stopped
      end
      ctx.walk.block(ctx, arm.body)
      for _ = 1, #ranges do
        ctx.ranges[#ctx.ranges] = nil
      end
      for _ = 1, #lost do
        ctx.lost_ranges[#ctx.lost_ranges] = nil
      end
    end
    while unsettled and ctx.proving == 0 do
      -- As in a counted loop ([`lang.check.loops`]), a quiet walk with the ranges types the calls, which the condition's
      -- walk has typed already. A range stands if none that may reach its array runs code of the program. Where one
      -- falls, the others were typed with it held, so they are walked again without it.
      ctx.proving = ctx.proving + 1
      Unfilled.quietly(ctx, walk)
      ctx.proving = ctx.proving - 1
      ctx.flow = yes
      walked = true
      local kept: mut {Range} = {}
      local kept_reaching: mut {{Ast.Node}} = {}
      for k, nodes in ipairs(reaching) do
        if Loops.all_inert(ctx, nodes) then
          kept[#kept + 1] = ranges[k]!
          kept_reaching[#kept_reaching + 1] = nodes
        end
      end
      unsettled = #kept < #ranges and #kept > 0
      ranges, reaching = kept, kept_reaching
    end
    lost = Loops.lost_ranges_of(ctx, arm, ranges, walked)
    walk()
    ends[#ends + 1] = ctx.flow
    ctx.flow = no
  end
  local else_body = s.else_body
  if else_body ~= nil then
    ctx.walk.block(ctx, else_body)
  end
  ends[#ends + 1] = ctx.flow
  ctx.flow = merge_all(ctx, ends)
end

local function stat(ctx: Ctx, s: Ast.Stat)
  if (s.kind == "Local") then
    Locals.local_statement(ctx, s, ctx.after)
  elseif (s.kind == "CallStat") then
    local c = s.call
    if (c.kind == "Call") or (c.kind == "MethodCall") then
      local alts = Expressions.lists_of(ctx, c, nil)
      if #alts > 1 then
        ValueLists.ignored(ctx, c, alts, "as a statement it")
      elseif Tests.only_answers(ctx, c) then
        local call = Naming.call(ctx, c)
        report(ctx, "value_unused", c, subject(ctx, c) .. " only returns a value and changes nothing, so as a statement it " ..
            "does nothing",
          "use the value (`local v = " .. call .. "`), delete the statement, or drop the value on purpose, where the call is " ..
            "made to raise: `local _ = " .. call .. "`")
      end
    end
  elseif (s.kind == "Assign") then
    Assignments.assign_statement(ctx, s)
  elseif (s.kind == "If") then
    if_statement(ctx, s)
  elseif (s.kind == "Return") then
    Returns.return_statement(ctx, s)
  elseif (s.kind == "Break") then
    Loops.jump_statement(ctx, true)
  elseif (s.kind == "Continue") then
    Loops.jump_statement(ctx, false)
  elseif (s.kind == "LocalFunction") then
    local ft = function_type(ctx, s.fn, nil, quoted(s.name.name))
    ctx.vars[s.name.id] = ft
    Locals.declare_local(ctx, s.name.id, false)
    if ctx.load.waiting > 0 then
      LoadOrder.hold(ctx.load, s.name.id, s.fn.id)
    end
    function_body(ctx, s.fn.params, s.fn.body, ft, Declarations.parameter_names(s.typeparams), s, s.fn.rets ~= nil, s.fn.id,
      s.name.name)
  elseif (s.kind == "Function") then
    function_statement(ctx, s)
  elseif (s.kind == "While") then
    Loops.while_statement(ctx, s)
  elseif (s.kind == "Repeat") then
    Loops.repeat_statement(ctx, s)
  elseif (s.kind == "Do") then
    ctx.walk.block(ctx, s.body)
  elseif (s.kind == "ForNum") then
    Loops.for_numeric(ctx, s)
  elseif (s.kind == "ForIn") then
    Loops.for_generic(ctx, s)
  elseif (s.kind == "Record") or (s.kind == "Interface") or (s.kind == "Class") then
    local decl = ctx.lowered.decls[s.id]
    if decl ~= nil then
      ctx.declared[decl] = true
    end
    local schema_value = if (s.kind == "Class") then s.schema_value else nil end
    if schema_value ~= nil then
      local _ = expect(ctx, schema_value, Expressions.expr(ctx, schema_value, ctx.store.string), ctx.store.string, " as the DDL of a schema")
    end
    local body = if decl ~= nil and (s.kind == "Class") and s.schema ~= nil then decl.body else nil end
    local ddl = if body ~= nil then body.schema else nil end
    local refusal = if ddl ~= nil then require("lang.sql").schema(ddl) else nil end
    if refusal ~= nil then
      report(ctx, "sql_schema", s.name, "SQLite refuses the DDL of the schema " .. quoted(s.name.name) .. ": " .. refusal,
        "write DDL that SQLite runs, and that creates the tables alone", { refusal })
    end
    declaration_bodies(ctx, s, decl)
  end
end

--- Whether a statement is code that runs, which a type declaration is not.
local function runs(s: Ast.Stat): boolean
  return not ((s.kind == "Record") or (s.kind == "Interface") or (s.kind == "Class") or (s.kind == "Enum") or (s.kind == "Alias") or
    (s.kind == "Import") or (s.kind == "Error"))
end

--- Walks the statements of `b`. If the block was reached, reports the first statement that control cannot reach
--- (`unreachable`). That statement and the rest are walked from the state at the jump.
local function stats(ctx: Ctx, b: Ast.Block)
  local reported = not ctx.flow.live
  for i, s in ipairs(b.stats) do
    if not ctx.flow.live and not reported and runs(s) then
      reported = true
      report(ctx, "unreachable", s, "control never reaches this statement: what comes before it ends the block",
        "remove it, or move it before the `return`, `break`, `continue`, call that never returns, or loop with no exit " ..
          "that ends the block")
    end
    ctx.after = b.stats[i + 1]
    stat(ctx, s)
  end
end

local function block(ctx: Ctx, b: Ast.Block)
  local closers = ctx.closers
  stats(ctx, b)
  Tests.leaves(ctx, closers)
end

--- Returns the local returned by the module's last statement (`return M`) when `M` is a record the module declares.
--- This is the module's table, whose fields are given by statements of the chunk ([`lang.check.assignments`]). Returns nil when
--- the module returns anything else.
local function module_table(input: Declarations.Input, lowered: Declarations.Lowered): integer?
  local export, chunk = lowered.export, input.chunk.body.stats
  local last = chunk[#chunk]
  if export == nil or export.instance == true or export.module ~= input.module or last == nil or
      not ((last.kind == "Return")) or #last.values ~= 1 then
    return nil
  end
  local returned = assert(last.values[1])
  local decl = export.decl
  if not ((returned.kind == "Name")) or returned.binding == nil or decl == nil or decl.kind ~= "record" then
    return nil
  end
  local binding = assert(returned.binding)
  local entry = lowered.entries[binding]
  if entry == nil or entry.decl ~= decl then
    return nil
  end
  return binding
end

function Check.check(program: Declarations.Program, input: Declarations.Input, lowered: Declarations.Lowered,
                     typed?: boolean): Check.Checked
  local store = program.store
  -- What the check before kept would hold its types for as long as the store lives.
  Context.drop_members(store)
  local tops: mut {integer: boolean} = {}
  for _, t in ipairs(input.chunk.body.stats) do
    tops[t.id] = true
  end
  local ctx: Ctx = {
    walk = { expr = Expressions.expr, lists_of = Expressions.lists_of, leaf = Expressions.leaf, evaluate = Expressions.evaluate, edges = Expressions.edges, block = block, stats = stats,
      stat = stat },
    program = program, store = store, judge = program.judge, input = input, lowered = lowered, scoped = input.scoped,
    tokens = input.chunk.tokens, filename = input.filename, errors = {}, body_errors = 0, vars = {}, frames = {}, binders = {},
    bounds = {}, fn_names = Naming.declared(program, input.module), lenient = 0, no_drop = false, members = {}, value_members = {}, pending = {}, within = 0, probes = {}, condition_logic = {},
    load = LoadOrder.new(0, function(_decl: Decl, _name: string): boolean
      return false
    end, function(_node: Ast.Node, _spelled: string, _found: LoadOrder.Found) end),
    literals = {}, spreads = {}, map_spreads = {}, tags = {}, receivers = {}, declared = {}, union_fields = {}, spine = {},
    said_operands = {},
    ternaries = {}, refused_logic = {}, right_types = {}, spare = {}, plain_calls = {}, invalid = store.invalid, nil_type = store:atom("nil"), flow = Flow.start(), unfixed_now = {}, string_subs = {}, annotated = {}, assigning = {}, quiet = 0, muted = 0, proving = 0, closers = 0, callee_module = "", member_module = "", given_by = {}, wanted_by = "", moves = {},
    loops = {}, ranges = {}, lost_ranges = {}, map_reads = {}, positive = {}, ranged = {}, keys = {}, edges = {}, ties = {}, top = tops, module_table = module_table(input, lowered), initialized = {}, given = {}, handed = false, reads = {}, unfixed = {}, narrowed = {}, inert = {}, runs = {}, inferred = {}, boundaries = {}, types = {}, callees = {}, consts = {}, unread_schemas = {}, unfilled = {}, unfilled_literals = {}, united_literals = {}, unfilled_n = 0, body_fills = {}, asking = false, field_maps = {}, discards = {}, written_functions = {}, call_columns = {}, row_lists = {}, row_columns = {}, null_tests = nil, starts = {}, library = {}, typed = typed ~= false, spelled = {},
    nil_starts = {}, nil_starts_n = 0,
    unite = function(a: Type, b: Type): Type
      return store:union({ a, b })
    end,
    covers = function(declared: Type, united: Type): boolean
      return declared == united
    end,
    kept = {},
  }
  ctx.covers = function(declared: Type, united: Type): boolean
    return below(ctx, declared, united)
  end
  -- The join of flow facts unites the same pairs again and again. A pair of closed types is kept by the store's ids.
  -- The store gives an id once until it takes types back ([`Types.taken_back`]), and then the kept pairs are dropped.
  -- A pair with a type variable is judged under the binders entered, like the judge's own memo, and is not kept. A
  -- pair read through an alias whose body comes later is as fresh as the judge's memo of closed pairs, which keeps
  -- its results too.
  local united: mut {integer: Type} = {}
  local united_at = Types.taken_back()
  ctx.unite = function(a: Type, b: Type): Type
    if a.open ~= 0 or b.open ~= 0 then
      return subsume(ctx, store:union({ a, b }))
    end
    local now = Types.taken_back()
    if now ~= united_at then
      united = {}
      united_at = now
    end
    local key = (a.id << 32) | b.id
    local held = united[key]
    if held ~= nil then
      return held
    end
    local made = subsume(ctx, store:union({ a, b }))
    united[key] = made
    return made
  end
  ctx.load = LoadOrder.new(0, function(decl: Decl, name: string): boolean
    local waiting = ctx.pending[decl]
    return waiting ~= nil and waiting[name] == true
  end, function(node: Ast.Node, spelled: string, found: LoadOrder.Found)
    local read = found.read
    local what, statement = static_words(ctx, read.decl, read.name)
    local through = ""
    if #found.via > 0 then
      local names = Array.copy(found.via)
      through = " through " .. table.concat(names, ", ")
    end
    report(ctx, "static_before_definition", node, spelled .. " is called, or handed to code that may call it, as " ..
        "the module loads, and" .. through .. " it reads " .. what .. " (line " ..
        tostring(Lexer.y(ctx.tokens, read.first)) .. ") before the statement that defines it has run",
      "move the statement " .. statement .. " above this use of " .. spelled .. ", or use " ..
        spelled .. " in a function that runs after the module has loaded")
  end)
  -- The locals each function reads from outside, and those an assignment may change after the function is made, from the
  -- captures the scope builder found.
  for _, v in ipairs(ctx.scoped.list) do
    for _, c in ipairs(v.captures) do
      local reads: mut {Scopes.Var} = ctx.reads[c.fn] or {}
      ctx.reads[c.fn] = reads
      reads[#reads + 1] = v
      if c.after then
        local unfixed: mut {integer: boolean} = ctx.unfixed[c.fn] or {}
        ctx.unfixed[c.fn] = unfixed
        unfixed[v.id] = true
      end
    end
  end
  for _, top in ipairs(input.chunk.body.stats) do
    if (top.kind == "Function") and #top.path == 2 then
      local binding = assert(top.path[1]).binding
      local entry = if binding ~= nil then lowered.entries[binding] else nil end
      local decl = if entry ~= nil then entry.decl else nil end
      if decl ~= nil then
        local names = ctx.pending[decl] or {}
        if names[assert(top.path[2]).text] ~= true then
          ctx.load.waiting = ctx.load.waiting + 1
        end
        names[assert(top.path[2]).text] = true
        ctx.pending[decl] = names
      end
    end
  end
  -- A statement `R.f = v` of the chunk gives the declaration's table its field as a function statement does.
  for _, top in ipairs(input.chunk.body.stats) do
    if (top.kind == "Assign") then
      for _, target in ipairs(top.targets) do
        local decl = if (target.kind == "Field") then Assignments.given_to(ctx, target) else nil end
        if decl ~= nil and (target.kind == "Field") then
          local names = ctx.pending[decl] or {}
          if names[target.name] ~= true then
            ctx.load.waiting = ctx.load.waiting + 1
            local given = ctx.given[decl] or {}
            given[target.name] = true
            ctx.given[decl] = given
          end
          names[target.name] = true
          ctx.pending[decl] = names
        end
      end
    end
  end
  ctx.frames[1] = {
    alts = {}, rest = store.string, chunk = true, declared = false, owner = "", unsure = false,
    returned = {}, miscounted = {},
  }
  block(ctx, input.chunk.body)
  Unfilled.finish(ctx)
  Unused.finish(ctx)
  for _, e in ipairs(ctx.spelled) do
    ctx.errors[#ctx.errors + 1] = e
  end
  Writes.move_stray(ctx)
  -- Source order; errors at one place stay in the order they were found.
  local position: mut {Codes.Error: integer} = {}
  for i, e in ipairs(ctx.errors) do
    position[e] = i
  end
  table.sort(ctx.errors, function(a: Codes.Error, b: Codes.Error): boolean
    if a.offset ~= b.offset then
      return a.offset < b.offset
    end
    return (position[a] or 0) < (position[b] or 0)
  end)
  -- An argument of a call is typed again where what the call takes changes with it: one fault is told once.
  local errors: mut {Codes.Error} = {}
  for _, e in ipairs(ctx.errors) do
    local last = errors[#errors]
    if last == nil or last.offset ~= e.offset or last.code ~= e.code or last.msg ~= e.msg then
      errors[#errors + 1] = e
    end
  end
  local narrowed: mut {Check.Narrowed} = {}
  for _, n in pairs(ctx.narrowed) do
    narrowed[#narrowed + 1] = n
  end
  table.sort(narrowed, function(a: Check.Narrowed, b: Check.Narrowed): boolean
    if a.offset ~= b.offset then
      return a.offset < b.offset
    end
    return a.id < b.id
  end)
  local boundaries: mut {Check.Boundary} = {}
  for _, b in pairs(ctx.boundaries) do
    boundaries[#boundaries + 1] = b
  end
  table.sort(boundaries, function(a: Check.Boundary, b: Check.Boundary): boolean
    if a.at ~= b.at then
      return a.at < b.at
    end
    if a.id ~= b.id then
      return a.id < b.id
    end
    return a.param < b.param
  end)
  return {
    errors = errors, vars = ctx.vars, literals = ctx.literals, spreads = ctx.spreads, map_spreads = ctx.map_spreads, tags = ctx.tags, receivers = ctx.receivers, narrowed = narrowed, boundaries = boundaries,
    types = ctx.types, callees = ctx.callees,
  }
end

return Check
