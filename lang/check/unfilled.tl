--- Empty tables that take their type from the first thing stored in them (`local rows = {}`, then `rows[#rows + 1] = row`).
---
--- A local made from an empty literal that no type is written for is unfilled until the walk reaches the first statement
--- that stores into it: an index write (`rows[#rows + 1] = row`, `seen[name] = true`), a field write (`c.x = 1`), or
--- `table.insert(rows, row)`. That store gives the local the array or map of what it stores, as a declaration `local rows:
--- mut {T} = {}` would. A field write makes a map of string. That local's fields are then the keys of their names, so
--- `c.x` is `c["x"]` and is `T?` where read. A read of the local before any store, with no array or map expected of it,
--- is refused: nothing says what it holds yet.
---
--- A local given `nil` and no type (`local best = nil`) takes its type from the first store of another value: `best = x` makes it
--- a `T?`, as the declaration `local best: T? = nil` would. Until then it is nil, which is what a read of it finds. A loop is
--- walked quietly until no store in it gives such a type, so that the code before the store is checked with the type that a
--- second pass finds there. A local that a function names before the last store is left out: that function runs whenever it
--- is called.

local Ast = require("lang.ast")
local Flow = require("lang.flow")
local Types = require("lang.types")
local Context = require("lang.check.context")
local Naming = require("lang.check.naming")
local TableLiterals = require("lang.check.table_literals")
local type Type = Types.Type
local type Ctx = Context.Ctx
local nilable = Context.nilable
local peel = Ast.peel
local quoted = Context.quoted
local report = Naming.report
local show = Context.show

local record Unfilled
  --- The first store of a statement into an unfilled local.
  record Store
    target: Ast.Exp
    id: integer
    --- Which target of the statement it is.
    at: integer
    --- The empty literal the local was made from.
    lit: Ast.Table
  end
end

local FIX = "declare the type: `local name: mut {T} = {}` (or `mut {K: V}`), or store a value first"

--- Whether the `i`th binding of `s`, a statement that declares locals with no types written, makes an unfilled table: its
--- value is an empty literal (`local seen = {}`, or `local total, seen = 0, {}`). Returns the literal.
function Unfilled.candidate(ctx: Ctx, s: Ast.Local, i: integer): Ast.Table?
  local b = s.bindings[i]
  local given = s.values[i]
  if #s.types > 0 or b == nil or given == nil or b.attr ~= nil or ctx.lenient > 0 then
    return nil
  end
  local value = peel(given)
  if value.kind ~= "Table" or TableLiterals.shape_of(value.items) ~= "empty" then
    return nil
  end
  return value
end

--- Makes the local `id` unfilled, from the literal `lit`.
function Unfilled.declare(ctx: Ctx, id: integer, lit: Ast.Table)
  if ctx.unfilled[id] == nil then
    ctx.unfilled_n = ctx.unfilled_n + 1
  end
  ctx.unfilled[id] = lit
  ctx.unfilled_literals[lit.id] = true
  ctx.vars[id] = ctx.invalid
end

--- Notes that the local `b`, declared by a statement that writes no type, is given a literal `nil`, so that its first store gives it a
--- type. Not one that nothing stores in, nor one that a function stores in or may read before the last store.
function Unfilled.start_nil(ctx: Ctx, b: Ast.Binding, given: Ast.Exp)
  local v = ctx.scoped.vars[b.id]
  if peel(given).kind ~= "Nil" or b.attr ~= nil or v == nil or not v.assigned or v.closure_assigned then
    return
  end
  for _, capture in ipairs(v.captures) do
    if capture.after then return end
  end
  if ctx.nil_starts[b.id] == nil then ctx.nil_starts_n = ctx.nil_starts_n + 1 end
  ctx.nil_starts[b.id] = true
end

--- The local that the assignment target `target` names, where its first store is still to come ([`Unfilled.start_nil`]).
function Unfilled.waits(ctx: Ctx, target: Ast.Exp): integer?
  local id = if target.kind == "Name" then target.binding else nil end
  return if id ~= nil and ctx.nil_starts[id] == true then id else nil end
end

--- The locals whose first store is still to come.
function Unfilled.waiting(ctx: Ctx): {integer}
  local out: mut {integer} = {}
  for id in pairs(ctx.nil_starts) do
    out[#out + 1] = id
  end
  return out
end

--- Whether a store gave one of the locals `waiting` its type since it was read ([`Unfilled.waiting`]).
function Unfilled.filled_since(ctx: Ctx, waiting: {integer}): boolean
  for _, id in ipairs(waiting) do
    if ctx.nil_starts[id] == nil then return true end
  end
  return false
end

--- The first store of a value of type `t` in the local `id`, which was nil. Returns whether it gives the local its type: another
--- nil says nothing, and `any` is no type that a store gives.
function Unfilled.store_first(ctx: Ctx, id: integer, t: Type): boolean
  local value = if t.tag == "union" then ctx.store:non_nil(t) else t end
  if value.tag == "nil" or value.tag == "never" or value.tag == "any" or (value.tag == "invalid" and ctx.quiet > 0) then
    return false
  end
  ctx.nil_starts[id] = nil
  ctx.nil_starts_n = ctx.nil_starts_n - 1
  ctx.vars[id] = if value.tag == "invalid" then value else ctx.store:optional(TableLiterals.widened(ctx, value, nil)) end
  return true
end

--- Gives the unfilled local `id` the type `t` (invalid where its first use is refused).
local function fill(ctx: Ctx, id: integer, t: Type)
  local lit = ctx.unfilled[id]
  if lit == nil then
    return
  end
  ctx.unfilled[id] = nil
  ctx.unfilled_literals[lit.id] = nil
  ctx.unfilled_n = ctx.unfilled_n - 1
  ctx.vars[id] = t
  if ctx.typed then
    ctx.types[lit.id] = t
  end
end

--- Whether `e` names an unfilled local: its id.
local function unfilled_name(ctx: Ctx, e: Ast.Exp): integer?
  if ctx.unfilled_n == 0 then
    return nil
  end
  local name = peel(e)
  local id = if name.kind == "Name" then name.binding else nil end
  if id ~= nil and ctx.unfilled[id] ~= nil then
    return id
  end
  return nil
end

--- Whether `t` holds `never` as the element of a collection: only the type held while a first store is checked does.
local function holds_never(t: Type, depth: integer): boolean
  if depth > 6 then
    return false
  end
  if t.tag == "array" then
    return t.element.tag == "never" or holds_never(t.element, depth + 1)
  elseif t.tag == "map" then
    return t.value.tag == "never" or holds_never(t.value, depth + 1) or holds_never(t.key, depth + 1)
  elseif t.tag == "union" then
    for _, m in ipairs(t.members) do
      if holds_never(m, depth + 1) then
        return true
      end
    end
  end
  return false
end

--- The type of the first value stored, as the element of the table: a literal type is its wide type.
local function stored(ctx: Ctx, id: integer, value: Type): Type?
  local lit = assert(ctx.unfilled[id], "the local is unfilled")
  if value.tag == "invalid" then
    return nil
  end
  if holds_never(value, 0) then
    report(ctx, "literal_needs_type", lit, "the first value stored in this table holds the table itself, which has no type yet",
      FIX)
    return nil
  end
  if nilable(value) or value.tag == "never" then
    report(ctx, "literal_needs_type", lit, "the first value stored in this table is " .. Context.tq(ctx, value) ..
        ", which says no type for what it holds", FIX, { show(ctx, value) })
    return nil
  end
  return TableLiterals.widened(ctx, value, nil)
end

--- The first stores of the statement `s` (`a[k] = v` or `a.k = v`, one of several targets or the only one) into the
--- unfilled locals it stores in, one for each local, in the order of the targets. A later target of the same local is a
--- store in the table the first gave a type.
function Unfilled.stores(ctx: Ctx, s: Ast.Assign): {Unfilled.Store}
  local out: mut {Unfilled.Store} = {}
  if ctx.unfilled_n == 0 then
    return out
  end
  -- A local that is a target itself is another value after the statement, so no store in it says what it holds.
  local seen: mut {integer: boolean} = {}
  for _, target in ipairs(s.targets) do
    local id = unfilled_name(ctx, target)
    if id ~= nil then
      seen[id] = true
    end
  end
  for at, target in ipairs(s.targets) do
    if target.kind == "Index" or target.kind == "Field" then
      local id = unfilled_name(ctx, target.object)
      if id ~= nil and seen[id] ~= true then
        seen[id] = true
        out[#out + 1] = { target = target, id = id, at = at, lit = assert(ctx.unfilled[id], "unfilled") }
      end
    end
  end
  return out
end

--- Whether a value of the statement `s` names the local `id`: any value, or one that gives a target other than `beside`.
function Unfilled.named(s: Ast.Assign, id: integer, beside: integer?): boolean
  local function names(n: Ast.Node): boolean
    return n.kind == "Name" and n.binding == id
  end
  for i, value in ipairs(s.values) do
    -- The last value may be a call that gives the targets past it theirs.
    local others = i ~= beside or (i == #s.values and #s.targets > i)
    if others and Ast.any(value, names) then
      return true
    end
  end
  return false
end

--- Runs `walk` with schemas of its own to stop reading (`ctx.unread_schemas`): what it sends a database ends no reads after it.
function Unfilled.own_schemas(ctx: Ctx, walk: function())
  local unread = ctx.unread_schemas
  local own: mut {Types.Decl: boolean} = {}
  for decl, on in pairs(unread) do
    own[decl] = on
  end
  ctx.unread_schemas = own
  walk()
  ctx.unread_schemas = unread
end
local own_schemas = Unfilled.own_schemas

--- Walks quietly (`ctx.quiet`), ahead of the walk that reports, and leaves each local that was unfilled before as it was: the
--- walk that reports then reaches a read before a store first. The SQL it sends ends no reads of a schema for the walk that
--- reports either: the first pass of a loop runs the SQL before a change of the schema on the schema as it was declared.
--- SQL that a condition keeps out of that pass is held to the declared schema all the same, in a loop or out of one.
function Unfilled.quietly(ctx: Ctx, walk: function())
  local before: mut {integer: Ast.Table} = {}
  if ctx.unfilled_n > 0 then
    for id, lit in pairs(ctx.unfilled) do
      before[id] = lit
    end
  end
  ctx.quiet = ctx.quiet + 1
  own_schemas(ctx, walk)
  ctx.quiet = ctx.quiet - 1
  for id, lit in pairs(before) do
    Unfilled.declare(ctx, id, lit)
  end
end

--- The locals of the code around the function with the body `body` that it names. One declared in the body has no type before
--- the first walk of it.
local function names_of(ctx: Ctx, body: Ast.Block): {integer}
  local out: mut {integer} = {}
  local seen: mut {integer: boolean} = {}
  local _ = Ast.any(body, function(n: Ast.Node): boolean
    local id = if n.kind == "Name" then n.binding else nil end
    if id ~= nil and seen[id] == nil and ctx.vars[id] ~= nil then
      seen[id] = true
      out[#out + 1] = id
    end
    return false
  end)
  return out
end

--- Gives the unfilled locals that the body `body` of the function `fn_id` names the types the body gives them, in a quiet
--- walk: the walk that reports reaches the body before what follows it, and finds the first store there. `walk` walks the
--- body of the function, whose type is `ft`. It is not done again while what the body starts from
--- ([`Context.BodyFills`]) stays, as it does on most passes that settle a loop.
function Unfilled.asked_of_body(ctx: Ctx, fn_id: integer, ft: Type, body: Ast.Block, walk: function())
  if ctx.unfilled_n == 0 or ctx.asking then
    return
  end
  local asked = ctx.body_fills[fn_id]
  if asked == nil then
    asked = { names = names_of(ctx, body), fn = ft, flow = nil, types = {}, fills = {} }
    ctx.body_fills[fn_id] = asked
  end
  local types: mut {integer: Type} = {}
  local open: mut {integer} = {}
  for _, id in ipairs(asked.names) do
    types[id] = ctx.vars[id] or ctx.invalid
    if ctx.unfilled[id] ~= nil then
      open[#open + 1] = id
    end
  end
  if #open == 0 then
    return
  end
  local flow = asked.flow
  local known = asked.fn == ft and flow ~= nil and Flow.same(flow, ctx.flow)
  for _, id in ipairs(asked.names) do
    known = known and asked.types[id] == types[id] and (ctx.unfilled[id] ~= nil) == (asked.fills[id] ~= nil)
  end
  if known then
    for _, id in ipairs(open) do
      local t = asked.fills[id]
      if t ~= nil and t ~= false then
        fill(ctx, id, t)
      end
    end
    return
  end
  local before = ctx.flow
  -- What the body reports and the SQL it sends are for the walk that reports, and a proof in it is no part of one around it.
  local muted, proving = ctx.muted, ctx.proving
  ctx.proving = 0
  own_schemas(ctx, walk)
  ctx.muted, ctx.proving = muted, proving
  local fills: mut {integer: Type | false} = {}
  for _, id in ipairs(open) do
    local t = ctx.vars[id]
    fills[id] = if ctx.unfilled[id] == nil and t ~= nil then t else false end
  end
  asked.fn, asked.flow, asked.types, asked.fills = ft, before, types, fills
end

--- Holds the unfilled local `id` at the type `t` while the values of its first store are checked; [`Unfilled.release`]
--- makes it unfilled again.
function Unfilled.hold(ctx: Ctx, id: integer, t: Type)
  ctx.unfilled[id] = nil
  ctx.unfilled_n = ctx.unfilled_n - 1
  ctx.vars[id] = t
end

function Unfilled.release(ctx: Ctx, id: integer, lit: Ast.Table)
  ctx.unfilled[id] = lit
  ctx.unfilled_n = ctx.unfilled_n + 1
  ctx.vars[id] = ctx.invalid
end

--- Fills the local `id` from the first value stored in it: an array where the store appends or its key is a whole number, a
--- map of the key's type otherwise (of string where the store writes a field).
function Unfilled.fill_store(ctx: Ctx, id: integer, value: Type, appends: boolean,
                             key: (function(): Type)?)
  if ctx.unfilled[id] == nil then
    return
  end
  local element = stored(ctx, id, value)
  if element == nil then
    fill(ctx, id, ctx.invalid)
    return
  end
  local store = ctx.store
  if appends then
    fill(ctx, id, store:array(element, true))
    return
  end
  local k = if key ~= nil then key() else ctx.invalid end
  if k.tag ~= "invalid" and nilable(k) then
    report(ctx, "literal_needs_type", assert(ctx.unfilled[id], "unfilled"), "the key of the first store in this table is " ..
        Context.tq(ctx, k) .. ", which may be nil and is not a key of a map", FIX, { show(ctx, k) })
  end
  if k.tag == "invalid" or nilable(k) then
    fill(ctx, id, ctx.invalid)
    return
  end
  if Context.below(ctx, k, store.integer) then
    fill(ctx, id, store:array(element, true))
  elseif Types.keys_a_map(k) then
    fill(ctx, id, store:map(TableLiterals.widened(ctx, k, nil), element, true))
  else
    report(ctx, "literal_needs_type", assert(ctx.unfilled[id], "unfilled"), "the key of the first store in this table is " ..
        Context.tq(ctx, k) .. ", which is not a key of a map", FIX, { show(ctx, k) })
    fill(ctx, id, ctx.invalid)
  end
end

--- The type the unfilled table holds while the value of its first store is checked: an array or a map of the key's type,
--- with `never` as the element, which `or` gives up for the other side. Nil where the key says no array or map.
function Unfilled.provisional(ctx: Ctx, appends: boolean, key: function(): Type): Type?
  local store = ctx.store
  if appends then
    return store:array(store.never, true)
  end
  local k = key()
  if k.tag == "invalid" or nilable(k) then
    return nil
  end
  if Context.below(ctx, k, store.integer) then
    return store:array(store.never, true)
  elseif Types.keys_a_map(k) then
    return store:map(TableLiterals.widened(ctx, k, nil), store.never, true)
  end
  return nil
end

--- A read `at` of one element of the name `e` (`seen[name]`, or a field, `c.x`), only asked whether it is there, where `e`
--- is an unfilled local: the table is held as an array or map of the key, with `never` as its element, so the read is
--- `never?` and the table stays unfilled for the store that follows. Nil where `e` is no unfilled local or the key says
--- no array or map.
function Unfilled.held_by_key(ctx: Ctx, e: Ast.Exp, at: Ast.Exp, key: function(): Type): Type?
  local id = unfilled_name(ctx, e)
  if id == nil or e.kind ~= "Name" or ctx.probes[at.id] ~= true then
    return nil
  end
  local held = Unfilled.provisional(ctx, false, key)
  if held ~= nil and at.kind == "Field" then
    -- A field asked of it (`if c.x == nil`) is a key from here, as after a store by field name.
    ctx.field_maps[id] = true
  end
  return held
end

--- `table.insert(list, value)` where `list` is an unfilled local: the local is an array of the value's type.
function Unfilled.fill_insert(ctx: Ctx, args: {Ast.Exp}, value: Type)
  local list = args[1]
  local id = if list ~= nil then unfilled_name(ctx, list) else nil end
  if id == nil then
    return
  end
  local element = stored(ctx, id, value)
  fill(ctx, id, if element ~= nil then ctx.store:array(element, true) else ctx.invalid end)
end

--- Whether `table.insert(list, value)` is the call: its first argument names an unfilled local.
function Unfilled.inserts(ctx: Ctx, callee: string, args: {Ast.Exp}): boolean
  return ctx.unfilled_n > 0 and callee == "table.insert" and #args == 2 and unfilled_name(ctx, assert(args[1])) ~= nil
end

--- A read of the name `e`: where `e` is an unfilled local, it is given the array or map `expected` where that is a
--- `mut` collection, and refused otherwise.
function Unfilled.read(ctx: Ctx, e: Ast.Name, expected: Type?)
  local id = e.binding
  if id == nil or ctx.unfilled[id] == nil then
    return
  end
  local want = if expected ~= nil then ctx.store:non_nil(expected) else nil end
  if want ~= nil and (want.tag == "array" or want.tag == "map") and want.mut and want.open == 0 then
    fill(ctx, id, want)
    return
  end
  -- Reported where the literal is, as it was before: a held finding stays held where it occurs.
  report(ctx, "literal_needs_type", assert(ctx.unfilled[id], "unfilled"), "this literal has no items and no type to make it from, and " ..
      quoted(e.text) .. " is read before anything is stored in it", FIX)
  fill(ctx, id, ctx.invalid)
end

--- At the end of the module: a table nothing was stored in nor read from is left as it is, like any other local the
--- program does not read.
function Unfilled.finish(ctx: Ctx)
  if ctx.unfilled_n == 0 then
    return
  end
  for id in pairs(ctx.unfilled) do
    fill(ctx, id, ctx.invalid)
  end
end

return Unfilled
