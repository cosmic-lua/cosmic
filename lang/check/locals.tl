--- What the checker makes of a `local`: the count of its values, what closes it, and the names whose values are tied.

local Ast = require("lang.ast")
local Codes = require("lang.check_codes")
local Declarations = require("lang.declarations")
local Flow = require("lang.flow")
local Lexer = require("lang.lexer")
local LoadOrder = require("lang.load_order")
local Types = require("lang.types")
local type Type = Types.Type
local type Alt = Types.Alt
local type Decl = Types.Decl
local type Scopes = require("lang.scopes")
local Context = require("lang.check.context")
local Naming = require("lang.check.naming")
local type Ctx = Context.Ctx
local type Tie = Context.Tie
local below = Context.below
local id_key = Context.id_key
local nilable = Context.nilable
local peel = Ast.peel
local quoted = Context.quoted
local report = Naming.report
local show = Context.show
local subject = Context.subject
local text_of = Context.text_of
local tq = Context.tq
local untrusted = Context.untrusted
local view = Context.view
local Refusals = require("lang.check.refusals")
local ValueLists = require("lang.check.values")
local TableLiterals = require("lang.check.table_literals")
local Unfilled = require("lang.check.unfilled")
local Places = require("lang.check.places")
local Writes = require("lang.check.writes")
local Tests = require("lang.check.tests")
local Calls = require("lang.check.calls")
local Narrowing = require("lang.check.narrowing")
local PLACE_KINDS = Places.PLACE_KINDS
local type Values = ValueLists.Values
local expect = Refusals.expect
local first_value = ValueLists.first_value
local place_of = Places.place_of
local plural = Calls.plural
local tie_key = Narrowing.tie_key
local value_at = Writes.value_at
local values_of = ValueLists.values_of
local Expressions = require("lang.check.expressions")

local record Locals
end

--- The fix for names given no value by `values`: a lone call that returns nothing is a statement.
local function no_value_fix(ctx: Ctx, values: {Ast.Exp}, n: integer, what: string): string
  local only = values[1]
  if #values == 1 and only ~= nil then
    local name: string? = nil
    if (only.kind == "Call") then
      name = text_of(ctx, only.callee)
    elseif (only.kind == "MethodCall") then
      name = text_of(ctx, only.object) .. ":" .. only.name
    end
    if name ~= nil then
      return quoted(name) .. " returns nothing: write the call as a statement, " .. subject(ctx, only)
    end
  end
  return "give " .. plural(n, "value") .. ", or remove the " .. what .. "s that have none"
end

--- Returns whether the assignment `s` gives `held` a value that nothing reads. That holds when every read is before
--- `s` in the declaring function, and no loop that began after `held` was declared can reach a read again.
local function unread_after(ctx: Ctx, s: Ast.Node, held: Scopes.Var): boolean
  if #held.captures > 0 or #held.reads == 0 then
    return #held.reads == 0
  end
  local last = Writes.privacy(ctx).last_reads[held.id] or 0
  if last >= s.first then
    return false
  end
  for _, loop in ipairs(Writes.privacy(ctx).loops) do
    if loop.first > held.declared and loop.first <= last and loop.last >= s.first then
      return false
    end
  end
  return true
end

--- Returns the name through which `node` drops its `i`-th value, or nil. A name drops a value if it is a local
--- starting with `_` that nothing reads, or nothing reads after an assignment. A `<close>` local is read when its
--- block ends.
local function dropping_name(ctx: Ctx, node: Ast.Node, i: integer): string?
  local id: integer? = nil
  if node.kind == "Local" then
    local b = node.bindings[i]
    id = if b ~= nil and b.attr ~= "close" then b.id else nil end
  elseif node.kind == "Assign" then
    local target = node.targets[i]
    id = if target ~= nil and target.kind == "Name" then target.binding else nil end
  end
  local held = if id ~= nil then ctx.scoped.vars[id] else nil end
  if held == nil or held.name:sub(1, 1) ~= "_" then
    return nil
  end
  local unread = if node.kind == "Assign" then unread_after(ctx, node, held) else #held.reads == 0 end
  return if unread then held.name else nil end
end

--- Reports each expression in `values` (given by `node` to `n` names) that is a call whose lists of values an unread
--- name drops. Lua keeps only the first value of: a parenthesized call, a call before the last value ([`Ctx.kept`]),
--- or the last value (whose lists are `lists`) when no name is left for the rest. [`check_counts`] handles a call
--- given to a lone name.
---
--- The value of an `if` expression, the right operand of `or`, and `f() or nil` give the name what the call inside
--- them kept. The left operand of another `or` drops nothing unseen: the program says what stands in for the value.
function Locals.check_dropped(ctx: Ctx, node: Ast.Node, n: integer, lists: {Alt}?, values: {Ast.Exp})
  for i, value in ipairs(values) do
    local function look(given: Ast.Exp)
      local at = peel(given)
      if at.kind == "IfExp" then
        for _, arm in ipairs(at.arms) do
          look(arm.value)
        end
        look(at.else_value)
      elseif at.kind == "Binary" and at.op == "or" then
        if peel(at.right).kind == "Nil" then look(at.left) end
        look(at.right)
      else
        local expanded = at == value and i == #values
        local several = if not expanded then ctx.kept[at.id] elseif i == n and n > 1 then lists else nil end
        local dropped = if several ~= nil then dropping_name(ctx, node, i) else nil end
        if several ~= nil and dropped ~= nil then
          ValueLists.ignored(ctx, at, several, "given to " .. quoted(dropped) .. " alone it")
        end
      end
    end
    look(value)
  end
end

--- Checks that `n` names or targets are given `vals`, reporting the names left without a value and the values no name
--- takes. `values` are the expressions written.
function Locals.check_counts(ctx: Ctx, node: Ast.Node, n: integer, vals: Values, values: {Ast.Exp}, what: string): boolean
  local written = #values
  local given = #vals.types
  local open = vals.tail ~= nil or vals.lists ~= nil
  local several, last = vals.lists, vals.last
  if several ~= nil and last ~= nil and n == 1 and written == 1 then
    local dropped = dropping_name(ctx, node, 1)
    if dropped ~= nil then
      ValueLists.ignored(ctx, last, several, "given to " .. quoted(dropped) .. " alone it")
      return false
    end
    local bound = if node.kind == "Local" then node.bindings[1] else nil end
    if bound ~= nil and bound.attr ~= "close" then
      ctx.discards[bound.id] = "local " .. Naming.bound(several, true) .. " = " .. Naming.call(ctx, last)
    end
    -- One name keeps only the first value: `string?` from `Fs.read(path)`, or is refused when the lists cannot be
    -- told apart.
    local first = ValueLists.kept_value(ctx, last, several)
    if first.tag == "invalid" then
      return false
    end
    vals.types[1] = first
    vals.lists = nil
    return true
  elseif several ~= nil and last ~= nil and n == 1 then
    local _ = first_value(ctx, last, several)
    return false
  end
  if written > n then
    report(ctx, "value_count", node, "this gives " .. plural(written, "value") .. " to " .. plural(n, what) ..
        ", so the " .. (if written - n == 1 then "value" else "values" end) .. " after the last " .. what .. " are dropped",
      "remove the extra " .. (if written - n == 1 then "value" else "values" end) .. ", or add the " .. what .. "s that take them")
    return false
  elseif given < n and not open then
    report(ctx, "value_count", node, "this gives " .. plural(given, "value") .. " to " .. plural(n, what) ..
        ", so the last " .. (if n - given == 1 then what .. " is" else what .. "s are" end) .. " nil",
      if given == 0 then no_value_fix(ctx, values, n, what) else "give " .. plural(n, "value") .. ", or remove the " ..
          what .. "s that have none" end)
    return false
  end
  return true
end

--- Returns whether `t` is a class or userdata record declaring `__close` with Lua's signature
--- ([`Declarations.close_is_callable`], which class declarations must also pass). The method takes the value,
--- optionally the error object, and returns nothing; every overload must match. That is what a `<close>` local holds.
--- A userdata record's declaration is trusted; whether a declaration matches its implementation is outside this rule.
--- A record or interface is made by a table literal and may lack the member. `invalid` and `never` represent errors
--- already reported. Nil is left for [`check_closable`] to refuse.
local function closable(t: Type): boolean
  local tag = t.tag
  if tag == "nil" or tag == "invalid" or tag == "never" then
    return true
  elseif (t.tag == "named") then
    local body = t.decl.body
    local kind = t.decl.kind
    if t.value or body == nil or (kind ~= "class" and kind ~= "userdata") then
      return false
    end
    local found = false
    for _, m in ipairs(body.methods) do
      if m.name == "__close" then
        if not Declarations.close_is_callable(m.type) then
          return false
        end
        found = true
      end
    end
    return found
  elseif (t.tag == "union") then
    for _, m in ipairs(t.members) do
      if not closable(m) then
        return false
      end
    end
    return true
  end
  return false
end

--- Returns whether control leaves block `b` at its last statement via a jump or a call to `error`.
local function ends_in_jump(b: Ast.Block): boolean
  local last = b.stats[#b.stats]
  if last == nil then return false end
  if last.kind == "CallStat" then
    local call = last.call
    local callee = if call.kind == "Call" then peel(call.callee) else nil end
    return callee ~= nil and callee.kind == "Name" and callee.binding == nil and callee.text == "error"
  end
  return last.kind == "Return" or last.kind == "Break" or last.kind == "Continue"
end

--- Returns a rewrite for `local b <close>, why = f()` in `s` when `after` is `if b == nil then ... end` and control
--- leaves the block. The rewrite binds the value to `b_opened`, tests `b_opened`, and puts
--- `local b <close> = b_opened` after the test (using `_b` if nothing else reads `b`). Returns nil if:
--- - `after` is another statement,
--- - the block mentions `b`,
--- - a comment appears in the text or after it on the same line,
--- - the program already uses the new name,
--- - `b` is compared with nil again (the new local is never nil), or
--- - the block may `continue` a `repeat` past the new local.
local function opened_rewrite(ctx: Ctx, s: Ast.Local, b: Ast.Binding, after: Ast.Stat?): Codes.Rewrite?
  if after == nil or after.kind ~= "If" or #after.arms ~= 1 or after.else_body ~= nil then
    return nil
  end
  local arm = assert(after.arms[1])
  local cond = arm.cond
  if cond.kind ~= "Binary" or cond.op ~= "==" or cond.right.kind ~= "Nil" or cond.left.kind ~= "Name" or
      cond.left.binding ~= b.id or not ends_in_jump(arm.body) then
    return nil
  end
  local tokens = ctx.tokens
  local opened = b.name .. "_opened"
  local held = ctx.scoped.vars[b.id]
  local made = if held ~= nil and #held.reads == 1 then "_" .. b.name else b.name end
  for _, text in ipairs(tokens.text) do
    if text == opened or (made ~= b.name and text == made) then return nil end
  end
  local loop = ctx.loops[#ctx.loops]
  local scoped = loop ~= nil and loop.scoped == true
  local trailing = tokens.comments[after.last + 1]
  if trailing ~= nil and trailing[1] ~= nil and trailing[1].y == Lexer.yend(tokens, after.last) then
    return nil
  end
  for at = after.last + 1, if held ~= nil then held.to else after.last end do
    local compared = tokens.text[at + 1]
    if tokens.text[at] == b.name and (compared == "==" or compared == "~=") and tokens.text[at + 2] == "nil" then
      return nil
    end
  end
  local parts: mut {string} = {}
  local i = s.first
  while i <= after.last do
    if i > s.first then
      if tokens.comments[i] ~= nil then return nil end
      local breaks = Lexer.y(tokens, i) - Lexer.yend(tokens, i - 1)
      parts[#parts + 1] = if breaks > 0 then ("\n"):rep(breaks) .. (" "):rep(Lexer.x(tokens, i) - 1) else
        (" "):rep(Lexer.offset(tokens, i) - Lexer.stop(tokens, i - 1)) end
    end
    if i == b.first then
      parts[#parts + 1] = opened
      i = b.last
    elseif i == cond.left.first then
      parts[#parts + 1] = opened
    else
      local text = Lexer.text(tokens, i)
      if i > cond.last and (text == b.name or (scoped and text == "continue")) then return nil end
      parts[#parts + 1] = text
    end
    i = i + 1
  end
  parts[#parts + 1] = "\n" .. (" "):rep(Lexer.x(tokens, s.first) - 1) .. "local " ..
    made .. " <close> = " .. opened
  return { before = "", after = "", text = table.concat(parts), place = Lexer.span(tokens, s.first, after.last) }
end

--- Reports the `<close>` local `b` (of type `t`) unless it holds a non-nil class or userdata record that declares
--- `__close` as a method. Lua closes nothing for nil, so a failed opener would go unseen. `written` is the value it
--- is given, and `declared` is the type of that value when `t` is a type the program wrote. `rewrite` fixes a local
--- that may be nil ([`opened_rewrite`]).
local function check_closable(ctx: Ctx, b: Ast.Binding, t: Type, written?: Ast.Exp, declared?: Type, rewrite?: Codes.Rewrite)
  if closable(t) then
    if t.tag == "nil" or nilable(t) then
      local kind = show(ctx, ctx.store:non_nil(t))
      if t.tag ~= "nil" and written ~= nil and declared ~= nil and declared.tag ~= "nil" and not nilable(declared) then
        report(ctx, "close_not_closable", b, quoted(b.name) .. " is a `<close>` local declared " .. tq(ctx, t) ..
            ", which may be nil, and Lua closes nothing for nil",
          "declare it " .. quoted(kind), { show(ctx, t) })
        return
      end
      local call = if written ~= nil then peel(written) else nil end
      local made = if call ~= nil and (call.kind == "Call" or call.kind == "MethodCall") then Naming.call(ctx, call) else nil end
      report(ctx, "close_not_closable", b, quoted(b.name) .. " is a `<close>` local of " .. tq(ctx, t) .. ", which may be nil, and " ..
          "Lua closes nothing for nil: a value that was not made would pass unseen",
        (if made ~= nil then "take the value with `" .. made .. "!`, which raises where there is none, or bind it and test it " ..
            "first" else "test the value first" end) .. " (`if v ~= nil then local " .. b.name .. " <close> = v ... end`)" ..
          (if t.tag == "nil" then "" elseif declared ~= nil then ", and declare the local " .. quoted(kind) else
            ", so that the local is " .. quoted(kind) end), { show(ctx, t) }, nil, rewrite)
    end
    return
  end
  --- Returns the type that `closable` refused in `ty` (`ty` itself, or the first non-closable member of a union) if
  --- it is an interface or record with a declared or inherited `__close` function. This catches types a library meant
  --- to be closed without making them a class. Returns nil for any other type.
  local function close_without_class(ty: Type): Type?
    if ty.tag == "union" then
      for _, m in ipairs(ty.members) do
        if not closable(m) then
          return close_without_class(m)
        end
      end
      return nil
    end
    if ty.tag ~= "named" or ty.value then
      return nil
    end
    local to_visit: mut {Type} = { ty }
    local seen: mut {Decl: boolean} = {}
    local next_at = 1
    while next_at <= #to_visit do
      local at = to_visit[next_at]
      next_at = next_at + 1
      if at ~= nil and at.tag == "named" and seen[at.decl] ~= true then
        seen[at.decl] = true
        local body = at.decl.body
        if body ~= nil and (at.decl.kind == "interface" or at.decl.kind == "record") then
          for _, m in ipairs(body.methods) do
            if m.name == "__close" and m.type.tag == "fn" then
              return ty
            end
          end
          for _, f in ipairs(body.fields) do
            if f.name == "__close" and f.type.tag == "fn" then
              return ty
            end
          end
          for _, super in ipairs(body.supers) do
            to_visit[#to_visit + 1] = super
          end
        end
      end
    end
    return nil
  end
  -- Returns why `held` (which `closable` refused) cannot be the type of a `<close>` local, using the first
  -- non-closable member for a union.
  local function because(held: Type): string
    if held.tag == "union" then
      for _, m in ipairs(held.members) do
        if not closable(m) then
          return "the member " .. tq(ctx, m) .. (if m.tag == "named" then " (of " .. m.decl.module .. ")" else "" end) ..
            " of the union is not closable: " .. because(m)
        end
      end
    end
    if (held.tag == "named") and not held.value and (held.decl.kind == "class" or held.decl.kind == "userdata") then
      local what = if held.decl.kind == "class" then "the class " else "the userdata record " end
      local body = held.decl.body
      if body == nil then
        return what .. tq(ctx, held) .. " has no declared body, so it declares no `__close`"
      end
      for _, m in ipairs(body.methods) do
        if m.name == "__close" and not Declarations.close_is_callable(m.type) then
          return what .. tq(ctx, held) .. " declares a `__close` that is not what Lua calls: it must take the value, " ..
            "and the error object as `any` if needed, and return nothing"
        end
      end
      for _, f in ipairs(body.fields) do
        if f.name == "__close" then
          return what .. tq(ctx, held) .. " declares `__close` as a field and not a method: a method's first parameter is " ..
            "the record itself (not `any`, a supertype or `mut`), and the member is neither optional nor `mut`"
        end
      end
      return what .. tq(ctx, held) .. " declares no `__close` method"
    end
    local without = close_without_class(held)
    if without ~= nil and without.tag == "named" then
      return tq(ctx, held) .. " is not a class: it is " .. (if without.decl.kind == "interface" then "an " else "a " end) ..
        without.decl.kind .. " with a `__close`, and a `<close>` local needs a class or a userdata record"
    end
    return tq(ctx, held) .. " is not a class or a userdata record"
  end
  local without = close_without_class(t)
  report(ctx, "close_not_closable", b, quoted(b.name) .. " is a `<close>` local of " .. tq(ctx, t) .. ", and " ..
      because(t) .. ": Lua would raise at the declaration, since the value has no `__close` to call at the end of the block",
    (if without ~= nil and without.tag == "named" then
      (if without.decl.module:gsub("@.*$", "") == ctx.input.module then
        "declare " .. tq(ctx, without) .. " as a class with `function __close(self)`, or call its close function by hand and " ..
          "make " .. quoted(b.name) .. " an ordinary local"
        else
        "the library that declares " .. tq(ctx, without) .. " must declare it as a class with `function __close(self)`; until " ..
          "it does, call its close function by hand and make " .. quoted(b.name) .. " an ordinary local"
        end)
      else
      "declare `function __close(self)` as a method on the class or userdata record " .. quoted(b.name) .. " holds, " ..
        "or release the value by hand and make " .. quoted(b.name) .. " an ordinary local"
      end), { show(ctx, t) })
end

--- Returns the narrowed type of a local declared `declared` after it receives a value of type `t`: the view of `t` if
--- it is below `declared`, else nil. `mut` is a capability rather than a fact about a value, so a fresh `mut {T}`
--- held by a `{T}` stays a view.
function Locals.value_narrowing(ctx: Ctx, t: Type, declared: Type): Type?
  local seen = view(ctx.store, t)
  local tag = seen.tag
  if tag == "invalid" or tag == "never" or declared.tag == "invalid" or seen == declared or not below(ctx, seen, declared) then
    return nil
  end
  return seen
end

--- Declares local `id` as a new place separate from any earlier local of the same name, with no facts, and unset when
--- it has no value.
function Locals.declare_local(ctx: Ctx, id: integer, unset: boolean)
  ctx.flow = Flow.declare(ctx.flow, id, unset)
end

--- Whether `a` and `b` are the same lists of values in the same order.
local function same_lists(a: {Alt}, b: {Alt}): boolean
  if #a ~= #b then
    return false
  end
  for i, one in ipairs(a) do
    local two = b[i]
    if two == nil or #one.items ~= #two.items or one.tail ~= two.tail then
      return false
    end
    for k, item in ipairs(one.items) do
      if two.items[k] ~= item then
        return false
      end
    end
  end
  return true
end

--- Ties the locals `ids` that receive all values `vals` from a call `value` returning one of several lists
--- (`local ok, r = pcall(f)`). Testing one local narrows the others to the types from the lists not ruled out, until
--- one of the locals is assigned alone ([`Narrowing.tie_edges`]). The tie is a fact of each local, so it ends
--- wherever a fact of a local ends. Two calls giving the same locals the same lists make the same tie, so it holds
--- after both branches of an `if`. A local assigned by a function is not a place and ties nothing.
local function tie_locals(ctx: Ctx, ids: {integer}, value: Ast.Exp, alts: {Alt})
  local call = peel(value)
  -- An argument whose type was refused (`invalid`) may have caused overload resolution to pick an overload from the
  -- remaining arguments, or solved a type parameter from it. Those lists say nothing about the function, so tying
  -- them would cascade the error into tests of the results. A call to a single plain function has its own lists
  -- regardless of its arguments.
  if (call.kind == "Call" or call.kind == "MethodCall") and ctx.plain_calls[call.id] == nil then
    for _, given in ipairs(call.args) do
      local at = peel(given)
      local id = if at.kind == "Name" then at.binding else nil end
      local held = if id ~= nil then ctx.vars[id] else nil end
      if held ~= nil and held.tag == "invalid" then
        return
      end
    end
  end
  for _, id in ipairs(ids) do
    local v = ctx.scoped.vars[id]
    if v == nil or v.closure_assigned or PLACE_KINDS[v.kind] ~= true then
      return
    end
  end
  local first = assert(ids[1], "a tie has locals")
  local tie: Tie? = nil
  for _, made in ipairs(ctx.ties[first] or {}) do
    if table.concat(made.ids, " ") == table.concat(ids, " ") and same_lists(made.lists, alts) then
      tie = made
    end
  end
  if tie == nil then
    tie = { mark = tostring(first) .. "_" .. tostring(#(ctx.ties[first] or {})), ids = ids, lists = alts, ruled_out = {} }
    for _, id in ipairs(ids) do
      local made = ctx.ties[id] or {}
      made[#made + 1] = tie
      ctx.ties[id] = made
    end
  end
  for _, id in ipairs(ids) do
    ctx.flow = Flow.narrow(ctx.flow, tie_key(ctx, tie, id), ctx.store.boolean, ctx.store.integer)
  end
end

--- Returns whether the lists returned by `value` match what its function declares, given that `reported` errors were
--- reported before checking it. An error in an argument (`sleep(n // 10 * 9)`) leaves a plain function's lists
--- intact, so locals receiving them must not get a second error. An error in the expression that produced the
--- function (`make(x):get()`) may have affected its type.
function Locals.lists_stand(ctx: Ctx, value: Ast.Exp?, reported: integer): boolean
  return untrusted(ctx) == reported or (value ~= nil and ctx.plain_calls[peel(value).id] == reported)
end

--- Ties the locals the assignment `s` gives the values `vals` of one call ([`tie_locals`]). Each keeps the type it is
--- declared with, so a list gives it no `mut` that its type does not have.
function Locals.tie_assigned(ctx: Ctx, s: Ast.Assign, vals: Values)
  local alts, value = vals.lists, s.values[1]
  if alts == nil or #alts < 2 or value == nil or #s.values ~= 1 or #s.targets < 2 then
    return
  end
  local ids: mut {integer} = {}
  local given: mut {integer: boolean} = {}
  for _, target in ipairs(s.targets) do
    local id = if target.kind == "Name" then target.binding else nil end
    if id == nil or given[id] == true then
      return
    end
    given[id] = true
    ids[#ids + 1] = id
  end
  local lists: mut {Alt} = {}
  for _, alt in ipairs(alts) do
    local items: mut {Type} = {}
    for i, item in ipairs(alt.items) do
      local id = ids[i]
      local declared = if id ~= nil then ctx.vars[id] else nil end
      local seen = view(ctx.store, item)
      items[i] = if declared ~= nil and below(ctx, seen, declared) then seen else item end
    end
    lists[#lists + 1] = { items = items, tail = if alt.tail ~= nil then view(ctx.store, alt.tail) else nil end }
  end
  tie_locals(ctx, ids, value, lists)
end

--- Returns whether `e` is a literal, whose kind the checker sees directly and no code can falsify.
function Locals.literal_kind(e: Ast.Exp): boolean
  local k = e.kind
  return k == "Nil" or k == "Boolean" or k == "Integer" or k == "Float" or k == "String" or k == "Table" or k == "FunctionLit"
end

--- Whether `e` calls a function of the Lua library by its global name: `next(t)`, `math.floor(x)`. `pcall` and `xpcall`
--- return what the function they are given does, which is checked at its own `return`.
local function calls_library(e: Ast.Exp): boolean
  local call = peel(e)
  if call.kind ~= "Call" then
    return false
  end
  local callee = peel(call.callee)
  while callee.kind == "Field" do
    callee = peel(callee.object)
  end
  return callee.kind == "Name" and callee.binding == nil and callee.text ~= "pcall" and callee.text ~= "xpcall"
end

--- Records the names in `local` `s` that a checked run verifies after it runs ([`Check.Boundary`]). This includes
--- each name with a declared type and each name receiving a Lua library call's return value (whose type is only
--- declared). A name given a literal is excluded.
local function local_boundaries(ctx: Ctx, s: Ast.Local, wants: {integer: Type})
  if ctx.quiet > 0 then
    return
  end
  local at, y = Lexer.offset(ctx.tokens, s.first), Lexer.y(ctx.tokens, s.first)
  for i, b in ipairs(s.bindings) do
    local value = s.values[math.min(i, #s.values)]
    local want = wants[i]
    if want == nil and value ~= nil and calls_library(value) then
      want = ctx.vars[b.id]
    end
    -- `local _, _ = f()`: the name is the later one's.
    local hidden = false
    for j, other in ipairs(s.bindings) do
      hidden = hidden or (j > i and other.name == b.name)
    end
    if value ~= nil and want ~= nil and want.tag ~= "any" and not hidden and not (i <= #s.values and Locals.literal_kind(value)) then
      ctx.boundaries[b.id] = { id = s.id, role = "local", name = b.name, param = i, owner = "", type = want,
        optional = false, at = at, y = y }
    end
  end
end

--- `local a, b: T, U = f(), g()`. `after` is the statement that stands after it in its block.
function Locals.local_statement(ctx: Ctx, s: Ast.Local, after: Ast.Stat?)
  local n = #s.bindings
  local wants: mut {integer: Type} = {}
  for i, t in ipairs(s.types) do
    wants[i] = ctx.lowered.types[t.id] or ctx.invalid
    local b = s.bindings[i]
    -- Only a local made empty or from a table literal can take `mut ` as its fix; one made from a view needs a copy.
    local value = s.values[i]
    if b ~= nil and (#s.values == 0 or (value ~= nil and peel(value).kind == "Table")) then
      ctx.annotated[b.id] = t
    end
  end
  if #s.values == 0 then
    for i, b in ipairs(s.bindings) do
      ctx.vars[b.id] = wants[i] or ctx.invalid
      -- A type that admits nil is nil until assigned; any other has no value until a path assigns it.
      local want = wants[i]
      Locals.declare_local(ctx, b.id, want ~= nil and want.tag ~= "invalid" and not nilable(want))
      if wants[i] == nil then
        report(ctx, "local_untyped", b, quoted(b.name) .. " has no type and no value",
          if b.attr == "close" then "give it a value: a `<close>` local is never assigned" else
            "write its type: `local " .. b.name .. ": T` (`T?` if it may stay unset), or give it a value" end)
      elseif b.attr == "close" and want ~= nil and closable(ctx.store:non_nil(want)) and
          want.tag ~= "invalid" and want.tag ~= "never" and want.tag ~= "nil" then
        report(ctx, "close_not_closable", b, quoted(b.name) .. " is a `<close>` local with no value, and Lua closes nothing for nil",
          "give it a value of type " .. quoted(show(ctx, ctx.store:non_nil(want))) .. " where it is declared, since a `<close>` " ..
            "local is never assigned", { show(ctx, want) })
        Tests.closes(ctx)
      elseif b.attr == "close" then
        check_closable(ctx, b, wants[i]!)
        Tests.closes(ctx)
      end
    end
    return
  end
  if ctx.load.waiting > 0 then
    for i, b in ipairs(s.bindings) do
      local given = s.values[i]
      if given ~= nil then
        LoadOrder.bind(ctx.load, b.id, given)
      end
    end
  end
  local unfilled: mut {integer: boolean} = {}
  if next(wants) == nil then
    for i, b in ipairs(s.bindings) do
      local lit = Unfilled.candidate(ctx, s, i)
      if lit ~= nil then
        Unfilled.declare(ctx, b.id, lit)
        unfilled[i] = true
      end
    end
    if unfilled[1] == true and #s.bindings == 1 and #s.values == 1 then
      Locals.declare_local(ctx, assert(s.bindings[1], "one binding").id, false)
      return
    end
  end
  local reported = untrusted(ctx)
  local vals = values_of(ctx, s.values, wants, nil)
  local counted = Locals.check_counts(ctx, s, n, vals, s.values, "name")
  Locals.check_dropped(ctx, s, n, vals.lists, s.values)
  for i, b in ipairs(s.bindings) do
    if unfilled[i] == true then
      Locals.declare_local(ctx, b.id, false)
      continue
    end
    local t = value_at(ctx, vals, i)
    local want = wants[i]
    local written = s.values[i]
    local held = ctx.scoped.vars[b.id]
    if written ~= nil and want == nil then
      local literal = peel(written)
      local from = if t ~= nil and t.tag == "fn" and (literal.kind == "Field" or literal.kind == "Name") then
        Expressions.declared_by(ctx, literal) else "" end
      if Naming.fixed(ctx, from) then ctx.given_by[b.id] = from end
      if literal.kind == "Integer" or (literal.kind == "Unary" and literal.op == "-" and peel(literal.operand).kind == "Integer") then
        ctx.starts[b.id] = text_of(ctx, literal)
      end
    end
    if written ~= nil and held ~= nil and not held.assigned then
      local literal = peel(written)
      if literal.kind == "FunctionLit" and want == nil then ctx.written_functions[b.id] = true end
      if (literal.kind == "String") then
        ctx.consts[b.id] = literal.value
      else
        local named = Calls.library_value(ctx, literal)
        if named ~= nil then ctx.library[b.id] = named end
        local columns, many = Calls.result_columns(ctx, literal)
        if columns ~= nil then
          if many then
            ctx.row_lists[b.id] = columns
          else
            ctx.row_columns[b.id] = columns
          end
        end
      end
    end
    if want ~= nil then
      if t ~= nil and counted then
        local at = s.values[math.min(i, #s.values)]!
        local _ = expect(ctx, at, t, want, " as the value of " .. quoted(b.name))
      end
      ctx.vars[b.id] = want
    elseif t ~= nil and counted then
      -- A local the program assigns may take another string than the literal a test narrowed its value to.
      local from = if written ~= nil and held ~= nil and held.assigned then place_of(ctx, ctx.flow, written) else nil end
      ctx.vars[b.id] = if held ~= nil and held.assigned then TableLiterals.widened(ctx, t, if from ~= nil then from.declared
        else nil end) else t end
      if written ~= nil then Unfilled.start_nil(ctx, b, written) end
    else
      ctx.vars[b.id] = ctx.invalid
    end
    Locals.declare_local(ctx, b.id, false)
    local given = if want ~= nil and t ~= nil and counted and not (held ~= nil and held.closure_assigned) then
      Locals.value_narrowing(ctx, t, want) else nil end
    if given ~= nil and want ~= nil then
      ctx.flow = Flow.narrow(ctx.flow, id_key(ctx, b.id), given, want)
    end
    if b.attr == "close" then
      check_closable(ctx, b, ctx.vars[b.id]!, written, if want ~= nil then t else nil end,
        opened_rewrite(ctx, s, b, after))
      Tests.closes(ctx)
    end
  end
  local alts, only = vals.lists, s.values[1]
  if counted and next(wants) == nil and alts ~= nil and #alts > 1 and only ~= nil and #s.values == 1 and #s.bindings > 1 and
      Locals.lists_stand(ctx, only, reported) then
    local ids: mut {integer} = {}
    for i, b in ipairs(s.bindings) do
      ids[i] = b.id
    end
    tie_locals(ctx, ids, only, alts)
  end
  local_boundaries(ctx, s, wants)
end

return Locals
