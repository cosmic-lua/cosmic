--- What the checker makes of an expression: a name, a call, a method call, `and` and `or`, and a list of them.

local Ast = require("lang.ast")
local Flow = require("lang.flow")
local Lexer = require("lang.lexer")
local LoadOrder = require("lang.load_order")
local Types = require("lang.types")
local type Type = Types.Type
local type Alt = Types.Alt
local Context = require("lang.check.context")
local Naming = require("lang.check.naming")
local type Ctx = Context.Ctx
local base_of = Context.base_of
local nilable = Context.nilable
local path_key = Context.path_key
local peel = Ast.peel
local quoted = Context.quoted
local report = Naming.report
local show = Context.show
local subject = Context.subject
local text_of = Context.text_of
local Names = require("lang.check.names")
local ValueLists = require("lang.check.values")
local TableLiterals = require("lang.check.table_literals")
local Unfilled = require("lang.check.unfilled")
local Fields = require("lang.check.fields")
local Places = require("lang.check.places")
local Writes = require("lang.check.writes")
local Tests = require("lang.check.tests")
local Functions = require("lang.check.functions")
local GenericCalls = require("lang.check.generic_calls")
local Calls = require("lang.check.calls")
local Narrowing = require("lang.check.narrowing")
local Operators = require("lang.check.operators")
local assign_fix = Functions.assign_fix
local boolean_literal = ValueLists.boolean_literal
local function_literal = Calls.function_literal
local index_read = Narrowing.index_read
local member_read = Fields.member_read
local merge = Places.merge
local module_value = Names.module_value
local name_value = Names.name_value
local place_of = Places.place_of
local readable = TableLiterals.readable
local string_literal = Names.string_literal
local unchecked_arguments = Names.unchecked_arguments
local union_method = GenericCalls.union_method
local unknown_lists = Names.unknown_lists
local vararg_rest = ValueLists.vararg_rest

local record Expressions
end

-- A literal given to a parameter declared `any` is checked item by item, each item as given to `any`, and typed with no
-- join of its items ([`TableLiterals.literal_inferred`]; doc/guides/project.md says the rule).

-- What a test of the length of an array shows, and what an index read may rely on.
--
-- When an array's element is never nil at run time ([`Tests.dense`]), the array holds the keys 1 to `#t` and no
-- others (`array_of_optional` and `array_hole` keep it so). So `t[n]` is an element whenever `#t` is at least `n`.
--
-- Testing `#place` against an integer literal records that fact for the first indexes ([`Flow.know_length`]) of an
-- array place (a local, or fixed fields from one). Testing that `place[k]` is not nil ([`Tests.has_element`]) does
-- the same when `k` is a literal of 1 or more or `#place`. When `k` is a local, it records that the array has the key
-- `k` holds ([`Flow.know_key`]), until `k` is assigned.
--
-- The fact stands until code runs that may shorten an array:
--
-- - a call, except `assert`, `type` and an inert call ([`Tests.inert_callee`]), which run no code of the program
-- - a write of a literal nil to an index (the array may be under another name)
-- - the iterator of a generic `for`
-- - the scope of a `<close>` local, whose handler runs when the scope ends
--
-- A function made at that point does not inherit the fact ([`Flow.enter`]), and an assignment to the place clears it
-- like any fact of the place.
--
-- A `table.move` that may copy a nil or leave a hole is refused (`array_hole`, [`Writes.move_dense`]), so a move keeps the
-- density this relies on.

--- Returns the states where condition `e` is true and where it is false, starting from state `f`. Testing a place
--- narrows it. `not`, `and` and `or` combine their operands' states, with the right operand under the left's edge. A
--- literal `true` or `false` leaves one edge unreachable.
function Expressions.edges(ctx: Ctx, f: Flow.State, e: Ast.Node): Flow.State, Flow.State
  local at = peel(e)
  if (at.kind == "Unary") then
    if at.op == "not" then
      local yes, no = Expressions.edges(ctx, f, at.operand)
      return no, yes
    end
  elseif (at.kind == "Binary") then
    local op = at.op
    if op == "and" or op == "or" then
      local held = ctx.edges[at.id]
      if held ~= nil and held.post == f then
        return held.yes, held.no
      end
      local ly, ln = Expressions.edges(ctx, f, at.left)
      if op == "and" then
        local ry, rn = Expressions.edges(ctx, ly, at.right)
        return ry, merge(ctx, ln, rn)
      end
      local ry, rn = Expressions.edges(ctx, ln, at.right)
      return merge(ctx, ly, ry), rn
    elseif op == "==" or op == "~=" then
      return Narrowing.compare_edges(ctx, f, at)
    elseif op == "<" or op == "<=" or op == ">" or op == ">=" then
      return Tests.length_edges(ctx, f, op, at.left, at.right)
    end
  elseif (at.kind == "IsTest") then
    local p = place_of(ctx, f, at.value)
    local tested = ctx.lowered.types[at.type.id]
    if p ~= nil and tested ~= nil then
      return Narrowing.is_edges(ctx, f, p, tested)
    end
  elseif (at.kind == "Name") or (at.kind == "Field") or (at.kind == "Index") then
    return Narrowing.truthy_edges(ctx, f, at)
  elseif (at.kind == "Boolean") then
    if at.value then
      return f, Flow.dead(f)
    end
    return Flow.dead(f), f
  end
  return f, f
end

--- What a call that has returned shows. A function declared `never` does not return, so the state after it is
--- unreachable. `assert(c)` returns only where `c` holds, and `must(v)` only where `v` is not nil: the state after is
--- that one. No other function narrows what it is given.
local function after_call(ctx: Ctx, node: Ast.Node, callee: Ast.Exp?, alts: {Alt}, args: {Ast.Exp})
  local id = base_of(node).id
  if #alts == 0 then
    ctx.inert[id] = nil
    ctx.flow = Flow.dead(ctx.flow)
    return
  end
  if Tests.quiet_callee(callee) or (ctx.inert[id] == true and Tests.inert_callee(callee)) then
    ctx.inert[id] = true
  else
    ctx.inert[id] = nil
    ctx.flow = Flow.forget_lengths(ctx.flow)
  end
  local first = args[1]
  if callee ~= nil and (callee.kind == "Name") and callee.binding == nil and callee.text == "must" and first ~= nil then
    -- `must(v)` (`v!`) passes where `v` is not nil, `false` too: it narrows as `v ~= nil` does.
    local absent: Ast.Nil = { kind = "Nil", id = 0, first = base_of(first).last + 1, last = base_of(first).last }
    local test: Ast.Binary = { kind = "Binary", id = 0, first = base_of(first).first, last = base_of(first).last,
      op = "~=", left = first, right = absent }
    local yes, _ = Narrowing.compare_edges(ctx, ctx.flow, test)
    -- As for `assert` below: a call among the arguments may have shortened an array the test reads.
    for _, given in ipairs(args) do
      if Tests.has_call(ctx, given) then
        yes = Flow.forget_lengths(yes)
        break
      end
    end
    ctx.flow = yes
    return
  end
  if callee ~= nil and (callee.kind == "Name") and callee.binding == nil and callee.text == "assert" and first ~= nil then
    local yes, _ = Expressions.edges(ctx, ctx.flow, first)
    -- The test is read in the state after the arguments, and a call among them (the test's own or one after it) may
    -- have shortened an array the test showed to be long. The length facts are only what the arguments leave, not
    -- what the test adds.
    for _, given in ipairs(args) do
      if Tests.has_call(ctx, given) then
        yes = Flow.forget_lengths(yes)
        break
      end
    end
    ctx.flow = yes
  end
end

--- Calls [`Calls.dispatch`] with `module` (the module declaring the callee, or "" where the walk did not read one)
--- set for argument errors, then restores the enclosing call's module.
local function dispatch_call(ctx: Ctx, node: Ast.Node, callee_node: Ast.Node, callee: string, module: string, ft: Type,
                             cands: {Type}?, args: {Ast.Exp}, recv: Type?, recv_node: Ast.Node?, expected: Type?): {Alt}
  local outer = ctx.callee_module
  ctx.callee_module = module
  -- What a type parameter wants of an argument is what the program gives it elsewhere.
  if cands == nil and ft.tag == "fn" and #ft.tparams == 0 then
    for _, given in ipairs(args) do
      Naming.wants(ctx, module, given)
    end
  end
  if Naming.fixed(ctx, module) then ctx.given_by[base_of(node).id] = module end
  local alts = Calls.dispatch(ctx, node, callee_node, callee, ft, cands, args, recv, recv_node, expected)
  ctx.callee_module = outer
  return alts
end

--- The module that declares the function `e` names, just read: "" where the walk does not know it.
function Expressions.declared_by(ctx: Ctx, e: Ast.Exp): string
  local at = peel(e)
  if at.kind ~= "Name" then
    -- The read of a field was the last member read, and left its declaration's module.
    return if ctx.member_node == at then ctx.member_module else ctx.given_by[at.id] or "" end
  end
  local bound = at.binding
  return if bound == nil then Naming.GLOBALS else ctx.given_by[bound] or "" end
end

--- A call `callee(args)` whose callee has type `ft`.
local function apply_call(ctx: Ctx, node: Ast.Call, ft: Type, expected: Type?): {Alt}
  local callee = node.callee
  local cands: {Type}? = nil
  if ctx.cand_node == callee then
    cands = ctx.cands
  end
  ctx.cands, ctx.cand_node = nil, nil
  local module = Expressions.declared_by(ctx, callee)
  local callee_text = text_of(ctx, callee)
  if (callee.kind == "Name") and callee.binding == nil then
    local mode = if callee.text == "setmetatable" then Calls.weak_mode(node.args) else nil end
    if mode ~= nil then
      -- A weak table: an empty literal with `{ __mode = ... }`, which only tells the collector what it may drop. It is
      -- the map that its place declares.
      local wanted = if expected ~= nil then ctx.store:non_nil(expected) else nil end
      if wanted ~= nil and (((wanted.tag == "map") and wanted.mut) or wanted == ctx.invalid) then
        -- An invalid type was refused where it is written.
        if (ft.tag == "fn") and ctx.typed then
          ctx.callees[base_of(node).id] = ft
        end
        return { { items = { wanted } } }
      end
      report(ctx, "setmetatable_call", node, "a weak table is a `mut` map, and nothing here says which",
        "declare the map where it is made: `local m: mut {K: V} = setmetatable({}, { __mode = \"" ..
          mode .. "\" })`")
      return unknown_lists(ctx)
    elseif callee.text == "setmetatable" then
      report(ctx, "setmetatable_call", node, "a program has no `setmetatable`: the metatable of a value is the compiler's, " ..
          "attached to the literal that makes the value of a class",
        "declare a `class` with the methods and write the value as a table literal typed as the class " ..
          "(`local v: C = { field = value }`); for a temporary change to a shared table (an overlay through " ..
          "`__index`), write the keys into the table in place, keep each key's old value, and restore them after")
      local given = unchecked_arguments(ctx, node.args)
      return { { items = { Context.kept(ctx, node, expected or given) } } }
    elseif callee.text == "require" then
      local named = node.args[1]
      if named ~= nil and (named.kind == "String") and #node.args == 1 then
        return { { items = { module_value(ctx, node, named.value) } } }
      end
    end
  end
  return dispatch_call(ctx, node, callee, callee_text, module, ft, cands, node.args, nil, nil, expected)
end

--- Returns the type of reading `node` from a value of type `t` that cannot be read. For untrusted data, the result is
--- untrusted data where a marker holds the read ([`Context.kept`]), or what its place expects.
local function of_any(ctx: Ctx, node: Ast.Node, t: Type, expected: Type?): Type
  return if t.tag == "any" then Context.kept(ctx, node, expected or t) else ctx.invalid end
end

--- A method call `object:name(args)` whose object has type `object`.
local function apply_method(ctx: Ctx, node: Ast.MethodCall, object: Type, expected: Type?): {Alt}
  local text = text_of(ctx, node.object) .. ":" .. node.name
  -- Walking the call again (in a loop's quiet rounds) decides afresh whether it calls a record's function.
  ctx.receivers[node.id] = nil
  local t = readable(ctx, node.object, object, "it has no method " .. quoted(node.name) .. " to call")
  if t == nil then
    unchecked_arguments(ctx, node.args)
    return if object.tag == "any" then Calls.of_any(ctx, node, expected) else unknown_lists(ctx) end
  end
  ctx.cands, ctx.cand_node = nil, nil
  local ft: Type
  local cands: {Type}? = nil
  local module = ""
  if (t.tag == "union") then
    local common, overloads = union_method(ctx, node, t)
    if common == nil then
      unchecked_arguments(ctx, node.args)
      return unknown_lists(ctx)
    end
    ft, cands = common, overloads
    module = Naming.library_member(ctx, t.members) or ""
  else
    if node.name == "sub" and (t.tag == "string") then ctx.string_subs[node.id] = true end
    ft = member_read(ctx, node, t, node.name)
    module = ctx.member_module
    if ctx.cand_node == node then
      cands = ctx.cands
    end
    ctx.cands, ctx.cand_node = nil, nil
    if ctx.flow.paths > 0 and nilable(ft) then
      -- An optional method that a test showed is there (`if a.cb ~= nil then a:cb() end`): the place `a.cb` holds the fact.
      local base = path_key(ctx, node.object)
      if base ~= nil then
        local fact = Flow.fact(ctx.flow, base .. "." .. node.name)
        if fact ~= nil then
          ft = fact.type
        end
      end
    end
  end
  return dispatch_call(ctx, node, node, text, module, ft, cands, node.args, t, node.object, expected)
end

-- Expressions: the spine --------------------------------------------------------------------

--- Returns the type of reading a name: the type the facts hold for it, else its declared type. A local that no path
--- has assigned yet is refused (`not_assigned`) and treated as assigned from there on. Where no path reaches, such as
--- the condition of a `repeat` whose body always returns, no path leaves it unassigned.
local function read_name(ctx: Ctx, e: Ast.Name, expected: Type?): Type
  if ctx.unfilled_n > 0 then
    Unfilled.read(ctx, e, expected)
  end
  local t = name_value(ctx, e)
  local id = e.binding
  if id == nil then
    return t
  end
  if ctx.load.waiting > 0 and ((t.tag == "fn") or (t.tag == "union")) and ctx.load.given[e.id] ~= true then
    LoadOrder.mention(ctx.load, ctx.within, e, LoadOrder.of_local(id, quoted(e.text)))
  end
  if ctx.flow.live and ctx.flow.unsets > 0 and ctx.flow.unset[id] == true then
    local v = ctx.scoped.vars[id]
    local tokens = ctx.tokens
    local name = quoted(e.text)
    report(ctx, "not_assigned", e, name .. " is read before every path assigns it: `local " .. e.text .. "` was given no value",
      assign_fix(ctx, e.text, t, false), { show(ctx, t) },
      if v ~= nil then Lexer.place(tokens, v.declared) else nil end)
    ctx.flow = Flow.assigned(ctx.flow, id)
  end
  if Flow.has_facts(ctx.flow) then
    local key = path_key(ctx, e)
    local fact = if key ~= nil then Flow.fact(ctx.flow, key) else nil end
    if fact ~= nil then
      Narrowing.note_narrowed(ctx, e, fact.declared, fact.type)
      return fact.type
    end
  end
  return t
end

--- The type of an expression that is not a chain: a name, a literal, a function, a table, a unary operator or an `if`.
function Expressions.leaf(ctx: Ctx, e: Ast.Exp, expected: Type?): Type
  local store = ctx.store
  if (e.kind == "Name") then
    return read_name(ctx, e, expected)
  elseif (e.kind == "Integer") then
    return store.integer
  elseif (e.kind == "Float") then
    return store.number
  elseif (e.kind == "String") then
    return string_literal(ctx, e, expected)
  elseif (e.kind == "Boolean") then
    return boolean_literal(ctx, e, expected)
  elseif (e.kind == "Nil") then
    return ctx.nil_type
  elseif (e.kind == "Paren") then
    return ctx.walk.expr(ctx, e.inner, expected)
  elseif (e.kind == "Table") then
    return TableLiterals.table_literal(ctx, e, expected)
  elseif (e.kind == "FunctionLit") then
    return function_literal(ctx, e, expected)
  elseif (e.kind == "Unary") then
    return Operators.unary(ctx, e, ctx.walk.expr(ctx, e.operand, nil))
  elseif (e.kind == "IfExp") then
    return Operators.if_expression(ctx, e, expected)
  elseif (e.kind == "Vararg") then
    local rest = vararg_rest(ctx, e)
    return if rest.tag == "invalid" then rest else store:optional(rest) end
  end
  return ctx.invalid
end

--- Applies the chain node `n` to the type `t` of its first operand.
local function apply(ctx: Ctx, n: Ast.Exp, t: Type, expected: Type?, wants_lists: boolean): Type, {Alt}?
  if (n.kind == "Binary") then
    return Operators.binary(ctx, n, t, expected), nil
  elseif (n.kind == "Field") then
    ctx.field_node, ctx.field_base = n, t
    local base = readable(ctx, n.object, t, "it has no field " .. quoted(n.name) .. " to read")
    if base == nil then
      return of_any(ctx, n, t, expected), nil
    end
    local read = member_read(ctx, n, base, n.name)
    Writes.note_move(ctx, n, base, n.name)
    if ctx.flow.paths > 0 and read.tag ~= "invalid" then
      local key = path_key(ctx, n)
      local fact = if key ~= nil then Flow.fact(ctx.flow, key) else nil end
      if fact ~= nil then
        Narrowing.note_narrowed(ctx, n, fact.declared, fact.type)
        return fact.type, nil
      end
    end
    return read, nil
  elseif (n.kind == "Index") then
    local read = index_read(ctx, n, t)
    return if t.tag == "any" then of_any(ctx, n, t, expected) else read end, nil
  elseif (n.kind == "Call") then
    local saved = ctx.lenient
    ctx.lenient = 0
    local object: Type? = nil
    if ctx.field_node == n.callee then
      object = ctx.field_base
    end
    ctx.inert[n.id] = nil
    local alts = apply_call(ctx, n, t, expected)
    ctx.lenient = saved
    if ctx.moves[n.callee.id] ~= nil then
      ctx.moves[n.callee.id] = nil
      if not Writes.move_dense(n.args) then
        Writes.move_refuse(ctx, n)
      end
    end
    after_call(ctx, n, n.callee, alts, n.args)
    if object ~= nil then
      Calls.method_dot(ctx, n, t, object)
    end
    if wants_lists then
      return ctx.invalid, alts
    end
    return ValueLists.kept_value(ctx, n, alts), nil
  elseif (n.kind == "MethodCall") then
    local saved = ctx.lenient
    ctx.lenient = 0
    ctx.inert[n.id] = nil
    local alts = apply_method(ctx, n, t, expected)
    ctx.lenient = saved
    after_call(ctx, n, nil, alts, n.args)
    if wants_lists then
      return ctx.invalid, alts
    end
    return ValueLists.kept_value(ctx, n, alts), nil
  elseif (n.kind == "IsTest") then
    return Operators.is_test(ctx, n, t), nil
  elseif (n.kind == "Cast") then
    report(ctx, "cast_refused", n, "`as` is not in the language: " .. subject(ctx, n) .. " changes a type without a check",
      "validate the value with a [`cosmic.shape`] validator, test it with `is` or a guard, or delete the cast")
    return Context.kept(ctx, n, ctx.lowered.types[n.type.id] or ctx.invalid), nil
  end
  return ctx.invalid, nil
end

--- Returns the type of `key` for a first store into an unfilled table, checked ahead of the store. Its errors are
--- dropped because the store check reports them again. They are kept if `key` itself filled or refused an unfilled
--- local, which is not checked again.
function Expressions.quiet_key(ctx: Ctx, key: Ast.Exp): Type
  local mark, held, body_errors = #ctx.errors, ctx.unfilled_n, ctx.body_errors
  local k = ctx.walk.expr(ctx, key, nil)
  if ctx.unfilled_n == held then
    while #ctx.errors > mark do
      table.remove(ctx.errors)
    end
    ctx.body_errors = body_errors
  end
  return k
end

--- Returns the type of `e`, and the lists it returns when `wants_lists` is true and `e` is a call.
function Expressions.evaluate(ctx: Ctx, e: Ast.Exp, expected: Type?, wants_lists: boolean): Type, {Alt}?
  local base = #ctx.spine
  local node: Ast.Exp = e
  while true do
    local nxt = Ast.left_of(node)
    if nxt == nil then
      break
    end
    if (node.kind == "Binary") and node.op == "or" and (nxt.kind == "Binary") and nxt.op == "and" then
      ctx.ternaries[nxt.id] = node
    end
    if (node.kind == "Binary") and (node.op == "==" or node.op == "~=") then
      -- A field compared with nil only asks whether it is there.
      local left, right = peel(nxt), peel(node.right)
      if (left.kind == "Field" or left.kind == "Index") and (right.kind == "Nil") then
        ctx.probes[left.id] = true
      elseif (left.kind == "Nil") and (right.kind == "Field" or right.kind == "Index") then
        ctx.probes[right.id] = true
      end
    end
    ctx.spine[#ctx.spine + 1] = node
    node = nxt
  end
  -- The `and` of a ternary held by a marker gets the whole expression's expected type, because its middle operand is
  -- one of its results.
  local outer = ctx.spine[base + 1]
  local ternary: Ast.Exp? = nil
  if expected ~= nil and outer ~= nil and outer.kind == "Binary" and outer.op == "or" and Context.on_held_line(ctx, outer) then
    local left = peel(outer.left)
    if left.kind == "Binary" and left.op == "and" then ternary = outer.left end
  end
  local t: Type = ctx.invalid
  local at = ctx.spine[#ctx.spine]
  local held = if ctx.unfilled_n > 0 and at ~= nil and #ctx.spine > base and (at.kind == "Index" or at.kind == "Field") and
      at.object == node then
    Unfilled.held_by_key(ctx, node, at, function(): Type
      return if (at.kind == "Index") then Expressions.quiet_key(ctx, at.key) else ctx.store:atom("string") end
    end)
    else
    nil
    end
  if held ~= nil then
    t = held
  else
    t = Expressions.leaf(ctx, node, if #ctx.spine == base or node == ternary then expected else nil end)
  end
  local types = ctx.types
  local typed = ctx.typed
  if typed then
    types[base_of(node).id] = t
  end
  local alts: {Alt}? = nil
  for i = #ctx.spine, base + 1, -1 do
    local n = ctx.spine[i]!
    ctx.spine[#ctx.spine] = nil
    t, alts = apply(ctx, n, t, if i == base + 1 or n == ternary then expected else nil end, wants_lists and i == base + 1)
    if typed then
      types[base_of(n).id] = t
    end
  end
  if ctx.cand_node == e then
    local cands = ctx.cands
    ctx.cands, ctx.cand_node = nil, nil
    -- A place declared as one function type picks the overload that fits it, and `any` takes the function whole.
    local want = if expected ~= nil then Types.unfold(expected) else nil end
    if want ~= nil and want.tag == "any" then return want, alts end
    if cands ~= nil and want ~= nil and want.tag == "fn" then
      for _, cand in ipairs(cands) do
        if ctx.judge:subtype(cand, want) then return want, alts end
      end
    end
    report(ctx, "overload_value", e, subject(ctx, e) .. " has several overloads, which are not a value: a call picks one, or the type of the place does",
      "call it where you use it, or write a function of the one you mean: `function(...) return " .. text_of(ctx, e) ..
        "(...) end`")
    return ctx.invalid, alts
  end
  return t, alts
end

function Expressions.expr(ctx: Ctx, e: Ast.Exp, expected: Type?): Type
  local t, _ = Expressions.evaluate(ctx, e, expected, false)
  return t
end

function Expressions.lists_of(ctx: Ctx, e: Ast.Exp, expected: Type?): {Alt}
  local t, alts = Expressions.evaluate(ctx, e, expected, true)
  if alts ~= nil then
    if ctx.typed then
      -- A call that returns lists has the type of the first value of its lists, for the type report.
      local first: mut {Type} = {}
      for _, alt in ipairs(alts) do
        local item = ctx.nil_type
        local head, tail = alt.items[1], alt.tail
        if head ~= nil then
          item = head
        elseif tail ~= nil then
          item = ctx.store:optional(tail)
        end
        first[#first + 1] = item
      end
      ctx.types[base_of(e).id] = ctx.store:union(first)
    end
    return alts
  end
  return { { items = { t } } }
end

return Expressions
