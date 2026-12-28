--- The lists of values an expression gives: `...`, the first value of a call, and the values a list of expressions spreads.

local Ast = require("lang.ast")
local Types = require("lang.types")
local Context = require("lang.check.context")
local Naming = require("lang.check.naming")
local type Type = Types.Type
local type Alt = Types.Alt
local type Ctx = Context.Ctx
local base_of = Context.base_of
local below = Context.below
local report = Naming.report
local subject = Context.subject

--- The values of an expression list.
local record Values
  --- One type for each value, a call or `...` at the end expanded to what it returns.
  types: mut {Type}
  --- Set when the last expression ends in `T...` or is `...`: any number of extra values of this type.
  mut tail?: Type
  --- Set when the last expression is a call returning several value lists, which are not values.
  mut lists?: {Alt}
  --- The last expression, when it was expanded.
  mut last?: Ast.Exp
end

local record ValueLists
  type Values = Values
end

--- Returns the type of boolean literal `e`: `true` or `false` when `expected` wants that literal type rather than
--- `boolean`, and `boolean` otherwise.
function ValueLists.boolean_literal(ctx: Ctx, e: Ast.Boolean, expected: Type?): Type
  local store = ctx.store
  if expected ~= nil and not below(ctx, store.boolean, expected) then
    local exact = store:atom(if e.value then "true" else "false" end)
    if below(ctx, exact, expected) then
      return exact
    end
  end
  return store.boolean
end

--- Returns the type of `...` in the function being checked, and reports an error if the function has no rest
--- parameter.
function ValueLists.vararg_rest(ctx: Ctx, e: Ast.Node): Type
  local rest = ctx.frames[#ctx.frames]!.rest
  if rest == nil then
    report(ctx, "vararg_outside", e, "`...` is used in a function that has no rest parameter",
      "declare the rest parameter `...: T`")
    return ctx.invalid
  end
  return rest
end
local vararg_rest = ValueLists.vararg_rest

--- Returns whether no value of `t` is nil ([`Types.present`]). A type parameter in scope is never nil once it has a
--- bound, because each bound is below `Some`, which holds no `nil`.
function ValueLists.present(ctx: Ctx, t: Type): boolean
  return Types.present_where(t, function(v: Types.Var): boolean
    return ctx.judge:subtype(v, ctx.store:atom("Some"))
  end)
end

--- Returns the single list in `alts` that `assert` lets pass. Its first value is never nil or false, and every other
--- list's first value is only `nil` or `false` so `assert` raises on them. Returns nil if there is no such list, more
--- than one, or a list whose first value may be either (`boolean`, an optional, or `any`).
---
--- When `by_nil` is true, returns the list that `must` (called by `e!`) lets pass. Its first value is never nil (it
--- may be `false`), and every other list's first value is `nil`. So `Json.decode(text)!` is the value, which may be
--- `false`.
function ValueLists.asserted(ctx: Ctx, alts: {Alt}, by_nil?: boolean): Alt?
  local passed: Alt? = nil
  for _, alt in ipairs(alts) do
    local first = alt.items[1]
    if first == nil then
      return nil
    elseif ValueLists.present(ctx, first) and (by_nil == true or not Types.may_be_false(first)) then
      if passed ~= nil then
        return nil
      end
      passed = alt
    elseif first.tag ~= "nil" and (by_nil == true or first.tag ~= "false") then
      return nil
    end
  end
  return passed
end

--- Returns the first value's type for a call returning `alts` where Lua keeps only that value
--- (`local text = Fs.read(path)`, an argument before the last, or an operand). When one list's first value is never
--- nil and every other list's first value is `nil`, returns an optional of that first value. For example,
--- `Fs.read(path)` returns `(string)` or `(nil, Failure)`, so its single value is `string?` and the failure is
--- dropped. Returns nil if the lists cannot be told apart this way, as with `pcall` (`true` or `false` first).
function ValueLists.optional_first(ctx: Ctx, alts: {Alt}): Type?
  local passed = ValueLists.asserted(ctx, alts, true)
  local first = if passed ~= nil then passed.items[1] else nil end
  if first == nil then
    return nil
  end
  return ctx.store:optional(first)
end

--- Returns the type of the first value from a call that returns one of `alts`, whichever it is.
function ValueLists.any_first(ctx: Ctx, alts: {Alt}): Type
  local store = ctx.store
  local firsts: mut {Type} = {}
  local booleans = true
  for _, alt in ipairs(alts) do
    local tail = alt.tail
    local first = alt.items[1] or (if tail ~= nil then store:optional(tail) else ctx.nil_type end)
    if first.tag == "invalid" then return first end
    booleans = booleans and (first.tag == "true" or first.tag == "false" or first.tag == "boolean")
    firsts[#firsts + 1] = first
  end
  return if booleans then store.boolean else store:union(firsts) end
end

--- Returns what a fix suggests testing among the locals bound to a call returning `alts`. This is "the first" when
--- the first value tells the lists apart. Otherwise, it is the name of the first value that is `true` in one list and
--- `false` in another, or nil in one and never nil in another.
local function telling(ctx: Ctx, alts: {Alt}): string
  for i, name in ipairs(Naming.names_of(alts)) do
    local yes, no, none, some = false, false, false, false
    for _, alt in ipairs(alts) do
      local item = alt.items[i]
      yes = yes or (item ~= nil and item.tag == "true")
      no = no or (item ~= nil and item.tag == "false")
      none = none or item == nil or item.tag == "nil"
      some = some or (item ~= nil and ValueLists.present(ctx, item))
    end
    if (yes and no) or (none and some) then
      return if i == 1 then "the first" else "`" .. name .. "`" end
    end
  end
  return "the first"
end

--- Returns the single value of a call returning `alts` where a value is wanted.
function ValueLists.first_value(ctx: Ctx, node: Ast.Node, alts: {Alt}): Type
  if #alts == 0 then
    return ctx.store.never
  elseif #alts > 1 then
    local call = Naming.call(ctx, node)
    -- A protected call in a test usually checks that a call raises, which [`Test.raises`] does in one step, so
    -- suggest it first.
    local raises = ""
    if ctx.filename:sub(-8) == "_test.tl" and call:find("^x?pcall%(") ~= nil then
      raises = "to check that a call raises, write `Test.raises(function() f(x) end, says?)`, which runs it and returns " ..
        "the message it raised; else "
    end
    -- Where `must` tells the lists apart, `call!` takes the value, raising with the failure's reason.
    local protected = call:find("^x?pcall%(") ~= nil
    local taken = if not protected and ValueLists.asserted(ctx, alts, true) ~= nil then ", or take the value with `" .. call .. "!`, which raises " ..
        "where it fails" else "" end
    report(ctx, "alternatives_as_value", node, subject(ctx, node) .. " returns one of " .. tostring(#alts) ..
        " lists of values, which is not a value",
      raises .. "bind its values and test " .. telling(ctx, alts) .. " (`local " .. Naming.bound(alts) .. " = " .. call .. "`)" .. taken ..
        Naming.json_hint(call))
    return Context.kept(ctx, node, ValueLists.any_first(ctx, alts))
  end
  local alt = alts[1]
  if #alt.items > 1 or alt.tail ~= nil then
    ctx.spare[base_of(node).id] = true
  end
  local first = alt.items[1]
  if first ~= nil then
    return first
  end
  local tail = alt.tail
  if tail ~= nil then
    return if tail.tag == "invalid" then tail else ctx.store:optional(tail) end
  end
  report(ctx, "no_value", node, subject(ctx, node) .. " returns nothing, so it has no value here",
    "use the call as a statement, or call a function that returns a value")
  return ctx.invalid
end

--- Reports the call `node`, which returns one of the lists `alts`, where `how` ("as a statement it") drops which one.
function ValueLists.ignored(ctx: Ctx, node: Ast.Node, alts: {Alt}, how: string)
  local call = Naming.call(ctx, node)
  report(ctx, "failure_ignored", node, subject(ctx, node) .. " returns one of " .. tostring(#alts) .. " lists of values, " ..
      "one of which may be a failure, and " .. how .. " drops which one it returned, so a failure would pass unseen",
    "bind its values and test " .. telling(ctx, alts) .. " (`local " .. Naming.bound(alts) .. " = " .. call .. "`), " ..
      (if ValueLists.asserted(ctx, alts, true) ~= nil then "raise where it fails with `" .. call .. "!`, " else "" end) ..
      "or discard them on purpose: `local " .. Naming.bound(alts, true) .. " = " .. call .. "`")
end

--- Returns the value of a call returning `alts` where Lua keeps only its first value: an operand, an argument before
--- the last, a parenthesized call, or the value of one name. If a nil first value tells the lists apart
--- ([`ValueLists.optional_first`]), returns an optional of the value and drops the failure; otherwise behaves like
--- [`ValueLists.first_value`]. A call at the end of a value list passes all its values, so it is not kept alone.
function ValueLists.kept_value(ctx: Ctx, node: Ast.Node, alts: {Alt}): Type
  if #alts > 1 and Naming.call(ctx, node):find("^x?pcall%(") == nil then
    local optional = ValueLists.optional_first(ctx, alts)
    if optional ~= nil then
      ctx.spare[base_of(node).id] = true
      ctx.kept[base_of(node).id] = alts
      return optional
    end
  end
  return ValueLists.first_value(ctx, node, alts)
end

--- Returns the types of the expressions in `list`, each checked against `wants[i]` or `rest_want`. The last
--- expression is expanded when it is a call or `...`.
function ValueLists.values_of(ctx: Ctx, list: {Ast.Exp}, wants: {integer: Type}?, rest_want: Type?): Values
  local out: Values = { types = {} }
  local n = #list
  for i, e in ipairs(list) do
    local want = rest_want
    if wants ~= nil and wants[i] ~= nil then
      want = wants[i]
    end
    if i < n then
      local t = ctx.walk.expr(ctx, e, want)
      out.types[#out.types + 1] = t
    elseif (e.kind == "Call") or (e.kind == "MethodCall") then
      local alts = ctx.walk.lists_of(ctx, e, want)
      out.last = e
      if #alts == 1 then
        for _, item in ipairs(alts[1].items) do
          out.types[#out.types + 1] = item
        end
        out.tail = alts[1]!.tail
      elseif #alts == 0 then
        out.types[#out.types + 1] = ctx.store.never
      else
        out.lists = alts
      end
    elseif (e.kind == "Vararg") then
      out.last = e
      out.tail = vararg_rest(ctx, e)
    else
      local t = ctx.walk.expr(ctx, e, want)
      out.types[#out.types + 1] = t
    end
  end
  return out
end

return ValueLists
