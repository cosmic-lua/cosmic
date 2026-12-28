--- The types of functions: their parameters, what they return, and the narrowing a function proves.

local Ast = require("lang.ast")
local Flow = require("lang.flow")
local Lexer = require("lang.lexer")
local Types = require("lang.types")
local Context = require("lang.check.context")
local Naming = require("lang.check.naming")
local Names = require("lang.check.names")
local Returned = require("lang.check.returned")
local Unfilled = require("lang.check.unfilled")
local type Type = Types.Type
local type Fn = Types.Fn
local type Alt = Types.Alt
local type Ctx = Context.Ctx
local lists_text = Returned.lists_text
local quoted = Context.quoted
local report = Naming.report
local show = Context.show
local text_of = Context.text_of
local tq = Context.tq
local unknown_lists = Names.unknown_lists

local record Functions
end

--- Returns the return alternatives for `rets`, using the lowered types of its items.
function Functions.alts_of_rets(ctx: Ctx, rets: Ast.Rets): {Alt}
  local alts: mut {Alt} = {}
  for l, list in ipairs(rets.lists) do
    local items: mut {Type} = {}
    local tail: Type? = nil
    local variadic = rets.variadic[l] == true
    local never = false
    for i, item in ipairs(list) do
      local t = ctx.lowered.types[item.id] or ctx.invalid
      if t.tag == "never" then
        never = true
      elseif variadic and i == #list then
        tail = t
      else
        items[#items + 1] = t
      end
    end
    if not never then
      alts[#alts + 1] = { items = items, tail = tail }
    end
  end
  return alts
end
local alts_of_rets = Functions.alts_of_rets

--- Returns the function type of `expected` (directly or unwrapped from an optional), or nil.
local function expected_function(ctx: Ctx, expected: Type?): Fn?
  if expected == nil then
    return nil
  end
  local t = ctx.store:non_nil(expected)
  if (t.tag == "fn") and #t.tparams == 0 then
    return t
  end
  return nil
end

--- Returns the type of `fn`. Parameters take their types from annotations, or from `expected` when a function literal
--- omits an annotation. If `fn` omits its return list, it uses the return list from `expected`. A parameter with
--- neither annotation nor expected type is `invalid` and reported.
function Functions.function_type(ctx: Ctx, fn: Ast.Fn, expected: Type?, name: string): Type
  local ex = expected_function(ctx, expected)
  local lowered = ctx.lowered.types[fn.id]
  if lowered ~= nil and (fn.rets ~= nil or ex == nil) then
    return lowered
  end
  local params: mut {Types.Param} = {}
  local rest: Type? = nil
  local ex_rest = if ex ~= nil then ex.rest else nil end
  for _, p in ipairs(fn.params) do
    local given = p.type
    local written = if given ~= nil then ctx.lowered.types[given.id] else nil end
    local j = #params + 1
    local t = ctx.invalid
    local omittable = p.optional
    if written ~= nil then
      t = written
    elseif not p.variadic and ex ~= nil and ex.params[j] ~= nil then
      t = ex.params[j].type
      omittable = omittable or ex.params[j].omittable == true
    elseif p.variadic and ex_rest ~= nil then
      t = ex_rest
    else
      if ctx.lenient == 0 then
        local binding = p.name
        report(ctx, "param_untyped", p, "the parameter " .. quoted(if binding ~= nil then binding.name else "..." end) .. " of " ..
            name .. " has no type, and no function type is expected here to give it one",
          "write the type: `" .. (if binding ~= nil then binding.name else "..." end) .. ": T`; a function literal passed " ..
            "where a function type is expected takes its parameter types from it")
      end
    end
    if p.variadic then
      rest = t
    else
      params[#params + 1] = { type = t, omittable = omittable }
    end
  end
  local alts: {Alt}? = nil
  local written_rets = fn.rets
  if written_rets ~= nil then
    alts = alts_of_rets(ctx, written_rets)
  elseif ex ~= nil then
    alts = ex.rets
  end
  return ctx.store:fn({ params = params, rest = rest, rets = alts })
end

--- Whether a function that returns `alts` may return no value: one of its lists is empty.
local function may_end(alts: {Alt}): boolean
  for _, alt in ipairs(alts) do
    if #alt.items == 0 then
      return true
    end
  end
  return false
end

--- Returns a value read by the first condition of `at` (the function's last statement) and the members of it that
--- reach the function's end. For example, it returns `v` and `C` when the branches for `A` and `B` return. Returns
--- nil if `at` is not an `if`, has an `else`, or every member may reach the end.
local function left_out(ctx: Ctx, at: Ast.Node): string?, Type?
  if at.kind ~= "If" or at.else_body ~= nil then return nil, nil end
  local place, left: string?, Type? = nil, nil
  local first = at.arms[1]
  if first == nil then return nil, nil end
  local _ = Ast.any(first.cond, function(n: Ast.Node): boolean
    if n.kind ~= "Name" and n.kind ~= "Field" then return false end
    local key = Context.path_key(ctx, n)
    local fact = if key ~= nil then Flow.fact(ctx.flow, key) else nil end
    -- A value whose tests left one or more of its members, not one that a test showed to be nil or not.
    if fact ~= nil and fact.type.tag ~= "never" and fact.type.tag ~= "nil" and
        ctx.store:non_nil(fact.type) ~= ctx.store:non_nil(fact.declared) then
      place, left = text_of(ctx, n), fact.type
      return true
    end
    return false
  end)
  return place, left
end

--- Returns the fix message for reading the local `name` (of type `t`) before it is assigned. When a function is
--- declared ahead for another function that calls it before its definition, the fix suggests putting the functions on
--- a record, where one body may call another before it is defined.
function Functions.assign_fix(ctx: Ctx, name: string, t: Type, own: boolean): string
  if (t.tag == "fn") and own then
    return "declare " .. quoted(name) .. " where it is defined, `local function " .. name .. "(...)`, which a function " ..
      "may call itself in"
  elseif (t.tag == "fn") then
    return "define " .. quoted(name) .. " before the function that names it is made, or make the functions that call " ..
      "each other the functions of a record declared first (`local record Walk end`, `function Walk.visit(...)`)"
  end
  return "assign " .. quoted(name) .. " on every path before this read, give it a value where it is declared (`local " ..
    name .. ": " .. show(ctx, t) .. " = ...`), or declare it `" .. show(ctx, ctx.store:optional(t)) .. "`, which is nil " ..
    "until assigned and is checked where it is used"
end
local assign_fix = Functions.assign_fix

--- Records that creating the function `fn_id` reads each outer local it names. Reports any such local that no path
--- has assigned yet, unless no path creates the function.
local function read_at_creation(ctx: Ctx, fn_id: integer, whole: Ast.Node)
  local list = ctx.reads[fn_id]
  if list == nil or ctx.flow.unsets == 0 then
    return
  end
  local tokens = ctx.tokens
  for _, v in ipairs(list) do
    if ctx.flow.unset[v.id] == true then
      if ctx.flow.live then
        local t = ctx.vars[v.id]
        report(ctx, "not_assigned", whole, "this function names " .. quoted(v.name) .. ", which no path has assigned yet, and " ..
            "making a function reads what it names",
          if t ~= nil then assign_fix(ctx, v.name, t, ctx.assigning[v.id] == true) else ("assign " .. quoted(v.name) .. " before this function is made") end,
          { if t ~= nil then show(ctx, t) else "" end },
          Lexer.place(tokens, v.declared))
      end
      ctx.flow = Flow.assigned(ctx.flow, v.id)
    end
  end
end

--- Walks the function body that [`Functions.function_body`] checks.
local function walk_body(ctx: Ctx, params: {Ast.Param}, body: Ast.Block, ft: Type, names: {string}, whole: Ast.Node,
                         declared: boolean, fn_id: integer, owner: string)
  local f: Fn? = if ft.tag == "fn" then ft else nil end
  local generic = f ~= nil and #f.tparams > 0
  if generic and f ~= nil then
    ctx.fn_names[f.id] = Types.kept_names(ctx.fn_names[f.id], names)
    ctx.judge:enter(f.tparams)
    ctx.binders[#ctx.binders + 1] = names
    ctx.bounds[#ctx.bounds + 1] = f.tparams
  end
  local j = 0
  local alts: {Alt} = if f ~= nil then f.rets else unknown_lists(ctx) end
  for _, p in ipairs(params) do
    if not p.variadic then
      j = j + 1
      local binding = p.name
      if binding ~= nil then
        ctx.vars[binding.id] = if f ~= nil and f.params[j] ~= nil then f.params[j].type else ctx.invalid end
        local given: Types.Param? = nil
        if f ~= nil then
          given = f.params[j]
        end
        -- A function literal parameter that takes its type from context (`table.sort(t, function(a, b) ... end)`) is
        -- held to that type like an annotated parameter: the caller was promised that type. A parameter named `_` is
        -- never read, so there is nothing to hold.
        if given ~= nil and given.type.tag ~= "any" and binding.name ~= "self" and
            (p.type ~= nil or binding.name ~= "_") then
          ctx.boundaries[binding.id] = {
            id = fn_id, role = "parameter", name = binding.name, param = j, owner = owner, type = given.type,
            optional = p.optional or given.omittable == true, at = Lexer.offset(ctx.tokens, whole.first),
            y = Lexer.y(ctx.tokens, whole.first),
          }
        end
      end
    end
  end
  local rest: Type? = ctx.invalid
  if f ~= nil then
    rest = f.rest
  end
  ctx.frames[#ctx.frames + 1] = {
    alts = alts, rest = rest, chunk = false, declared = declared, owner = owner, unsure = false,
    returned = {}, miscounted = {},
  }
  local errors, body_errors = #ctx.errors, ctx.body_errors
  local saved = ctx.lenient
  ctx.lenient = 0
  local outer_within = ctx.within
  ctx.within = fn_id
  local outer, outer_loops, outer_ranges, outer_lost = ctx.flow, ctx.loops, ctx.ranges, ctx.lost_ranges
  ctx.flow, ctx.loops, ctx.ranges, ctx.lost_ranges = Flow.enter(outer, ctx.unfixed[fn_id]), {}, {}, {}
  local outer_unfixed = ctx.unfixed_now
  local unfixed_now: mut {integer: boolean} = {}
  for id in pairs(outer_unfixed) do
    unfixed_now[id] = true
  end
  for id in pairs(ctx.unfixed[fn_id] or {}) do
    unfixed_now[id] = true
  end
  ctx.unfixed_now = unfixed_now
  -- The scope of a `<close>` local around the function is not open while it runs.
  local outer_closers = ctx.closers
  ctx.closers = 0
  ctx.walk.block(ctx, body)
  ctx.closers = outer_closers
  ctx.unfixed_now = outer_unfixed
  local ends = ctx.flow.live
  if ends then
    local last = body.stats[#body.stats]
    local at: Ast.Node = if last ~= nil then last else whole end
    if f ~= nil and not may_end(alts) then
      if #alts == 0 then
        report(ctx, "missing_return", at, "this function is declared `never`, and control can reach its end",
          "end every path with `error(...)` or a call of a function that never returns, or declare the return list the " ..
            "function answers")
      else
        local lists = lists_text(ctx, alts)
        local place, left = left_out(ctx, at)
        report(ctx, "missing_return", at, "control can reach the end of this function, which returns " .. lists .. ", with no " ..
            "`return`" .. (if place ~= nil and left ~= nil then ": there " .. quoted(place) .. " may be " .. tq(ctx, left) else "" end),
          (if place ~= nil and left ~= nil then "return where " .. quoted(place) .. " is " .. tq(ctx, left) .. ", or " else "" end) .. "end every path with a `return` of " .. lists .. " (or `error(...)`), or declare the function without a return list",
          { lists })
      end
    end
  end
  ctx.flow, ctx.loops, ctx.ranges, ctx.lost_ranges = outer, outer_loops, outer_ranges, outer_lost
  ctx.lenient = saved
  ctx.within = outer_within
  local frame = ctx.frames[#ctx.frames]!
  Returned.report(ctx, frame, ends)
  if frame.unsure ~= true then
    ctx.body_errors = body_errors + #ctx.errors - errors
  end
  ctx.frames[#ctx.frames] = nil
  if generic then
    ctx.judge:leave()
    ctx.binders[#ctx.binders] = nil
    ctx.bounds[#ctx.bounds] = nil
  end
end

--- Checks a function body. Its parameters take their types from `ft`, and its `return`s are checked against `ft`'s
--- return list. `names` holds the type parameter names of a generic function for display. The body starts from the
--- outer flow facts that hold inside it ([`Flow.State`]'s `enter`). For a function that must return values, or
--- is declared `never`, an end that control can reach is reported (`missing_return`). A quiet walk reports nothing, so it asks the body only for
--- the types it gives outer tables that have none yet ([`Unfilled.asked_of_body`]).
function Functions.function_body(ctx: Ctx, params: {Ast.Param}, body: Ast.Block, ft: Type, names: {string}, whole: Ast.Node,
                                 declared: boolean, fn_id: integer, owner: string)
  read_at_creation(ctx, fn_id, whole)
  if ctx.quiet > 0 then
    Unfilled.asked_of_body(ctx, fn_id, ft, body, function()
      walk_body(ctx, params, body, ft, names, whole, declared, fn_id, owner)
    end)
  else
    walk_body(ctx, params, body, ft, names, whole, declared, fn_id, owner)
  end
end

return Functions
