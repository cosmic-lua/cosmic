--- Empty tables that take their type from the first thing stored in them (`local rows = {}`, then
--- `rows[#rows + 1] = row`).
---
--- An untyped local initialized with an empty table literal is unfilled until the walk reaches the first statement
--- that stores into it. That store is an index write (`rows[#rows + 1] = row`, `seen[name] = true`), a field write
--- (`c.x = 1`), or `table.insert(rows, row)`. The store gives the local the array or map type of what it stores, as
--- `local rows: mut {T} = {}` would. A field write makes a string-keyed map. Its fields are then string keys, so
--- `c.x` is `c["x"]` and has type `T?` when read. Reading the local before any store, when no array or map is
--- expected, is refused because nothing says what it holds yet.
---
--- An untyped local initialized to `nil` (`local best = nil`) takes its type from the first store of another value.
--- Storing `best = x` gives it type `T?`, as `local best: T? = nil` would. Until then it is nil, which is what a read
--- finds. A loop is walked quietly until no store in it gives a local its type. That way, code before the store is
--- checked with the type a second pass finds. A local that a function names before the last store is left out,
--- because that function runs whenever it is called.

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

--- Returns the empty table literal if the `i`th binding of `s` makes an unfilled table, or nil otherwise. `s` must
--- declare locals with no types written and bind an empty literal (`local seen = {}`, or
--- `local total, seen = 0, {}`).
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

--- Records that the untyped local `b` starts as a literal `nil`, so its first store gives it a type. Ignores a local
--- that nothing stores in, or that a function stores in or may read before the last store.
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

--- Returns the local id that `target` names if its first store is still to come ([`Unfilled.start_nil`]), or nil
--- otherwise.
function Unfilled.waits(ctx: Ctx, target: Ast.Exp): integer?
  local id = if target.kind == "Name" then target.binding else nil end
  return if id ~= nil and ctx.nil_starts[id] == true then id else nil end
end

--- Returns the locals whose first store is still to come.
function Unfilled.waiting(ctx: Ctx): {integer}
  local out: mut {integer} = {}
  for id in pairs(ctx.nil_starts) do
    out[#out + 1] = id
  end
  return out
end

--- Returns whether a store gave any local in `waiting` its type since it was read ([`Unfilled.waiting`]).
function Unfilled.filled_since(ctx: Ctx, waiting: {integer}): boolean
  for _, id in ipairs(waiting) do
    if ctx.nil_starts[id] == nil then return true end
  end
  return false
end

--- Records the first store of type `t` into the nil-initialized local `id`. Returns whether it gives the local its
--- type: another nil says nothing, and `any` does not give a type.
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

--- Returns the id of the unfilled local that `e` names, or nil.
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

--- Returns whether `t` holds `never` as a collection element. Only the type held while a first store is checked does.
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

--- Returns the type of the first value stored as the table's element, widening any literal type.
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

--- Returns the first stores in `s` (`a[k] = v` or `a.k = v`, single or multi-target) into unfilled locals, one per
--- local in target order. A later target for the same local stores into the table that the first target typed.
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

--- Returns whether any value in `s` names the local `id`, or if `beside` is given, any value that supplies a target
--- other than `beside`.
function Unfilled.named(s: Ast.Assign, id: integer, beside: integer?): boolean
  local function names(n: Ast.Node): boolean
    return n.kind == "Name" and n.binding == id
  end
  for i, value in ipairs(s.values) do
    -- The last value may be a call that supplies values for the targets past it.
    local others = i ~= beside or (i == #s.values and #s.targets > i)
    if others and Ast.any(value, names) then
      return true
    end
  end
  return false
end

--- Runs `walk` with its own copy of `ctx.unread_schemas`, so what `walk` sends to a database ends no reads after it.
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

--- Runs `walk` quietly (`ctx.quiet`), ahead of the reporting walk, and restores each local that was unfilled before.
--- That way, the reporting walk reaches any read before a store first. The SQL it sends does not end schema reads for
--- the reporting walk either. The first pass of a loop runs SQL before a schema change against the declared schema.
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

--- Returns the outer locals that `body` names. A local declared inside `body` has no type before `body` is first
--- walked.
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

--- Runs `walk` quietly on `body` (of function `fn_id`, with type `ft`) to give the unfilled locals that `body` names
--- the types `body` gives them. The reporting walk reaches `body` before what follows it and finds the first store
--- there. Results are reused while what `body` starts from ([`Context.BodyFills`]) stays unchanged, as on most passes
--- that settle a loop.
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
  -- What the body reports and the SQL it sends belong to the reporting walk, and a proof inside it is separate from
  -- any outer proof.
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

--- Fills the local `id` from the first value stored in it. Makes an array if the store appends or its key is a whole
--- number; otherwise makes a map of the key's type (string for a field write).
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

--- Returns the type an unfilled table holds while checking the value of its first store. This is an array or map of
--- the key's type with `never` as the element, so `or` takes the other side. Returns nil if the key gives no array or
--- map.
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

--- Returns the provisional type for a read `at` of an element of `e` (`seen[name]` or `c.x`) that only checks whether
--- it is there. When `e` is an unfilled local, the table is held as an array or map of the key with `never` as its
--- element. The read is `never?`, and the table stays unfilled for the store that follows. Returns nil if `e` is not
--- an unfilled local or the key gives no array or map.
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

--- Fills `list` as an array of `value`'s type for `table.insert(list, value)` when `list` is an unfilled local.
function Unfilled.fill_insert(ctx: Ctx, args: {Ast.Exp}, value: Type)
  local list = args[1]
  local id = if list ~= nil then unfilled_name(ctx, list) else nil end
  if id == nil then
    return
  end
  local element = stored(ctx, id, value)
  fill(ctx, id, if element ~= nil then ctx.store:array(element, true) else ctx.invalid end)
end

--- Returns whether the call is `table.insert(list, value)` where `list` is an unfilled local.
function Unfilled.inserts(ctx: Ctx, callee: string, args: {Ast.Exp}): boolean
  return ctx.unfilled_n > 0 and callee == "table.insert" and #args == 2 and unfilled_name(ctx, assert(args[1])) ~= nil
end

--- Fills an unfilled local `e` on read with `expected` if `expected` is a `mut` array or map, and reports an error
--- otherwise.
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
  -- Reported at the literal so the held finding stays where it occurs.
  report(ctx, "literal_needs_type", assert(ctx.unfilled[id], "unfilled"), "this literal has no items and no type to make it from, and " ..
      quoted(e.text) .. " is read before anything is stored in it", FIX)
  fill(ctx, id, ctx.invalid)
end

--- Gives each local still unfilled at the end of the module the `invalid` type. Nothing was stored in it, and at most
--- a test of whether an element is there read it ([`Unfilled.held_by_key`]), so no error is reported here.
function Unfilled.finish(ctx: Ctx)
  if ctx.unfilled_n == 0 then
    return
  end
  for id in pairs(ctx.unfilled) do
    fill(ctx, id, ctx.invalid)
  end
end

return Unfilled
