--- What a test of a value proves: its kinds, its tags, its length, and the calls that run no code of the program.

local Ast = require("lang.ast")
local Declarations = require("lang.declarations")
local Flow = require("lang.flow")
local Types = require("lang.types")
local Context = require("lang.check.context")
local Naming = require("lang.check.naming")
local TableLiterals = require("lang.check.table_literals")
local Places = require("lang.check.places")
local ValueLists = require("lang.check.values")
local type Type = Types.Type
local type Named = Types.Named
local type Ctx = Context.Ctx
local below = Context.below
local members_of = Context.members_of
local nilable = Context.nilable
local peel = Ast.peel
local report = Naming.report
local subject = Context.subject
local text_of = Context.text_of
local type Place = Places.Place
local current = Places.current
local place_of = Places.place_of

--- The tests of a type: what Lua value it is, which strings, tables and tags it holds, and what a test of a place leaves of it.
local record Tests
  lua_kind: function(t: Type): string
  kinds_of: function(ctx: Ctx, t: Type): {string: boolean}?
  enum_strings: function(ctx: Ctx, t: Type): {string}?
  table_members: function(ctx: Ctx, t: Type): {Type}?
  tag_field: function(ctx: Ctx, list: {Type}): string?, {string}?
  tag_values: function(ctx: Ctx, m: Type, name: string): {string}?
  nil_of: function(ctx: Ctx, cur: Type): Type
  not_nil_of: function(ctx: Ctx, cur: Type): Type
  by_kind: function(ctx: Ctx, cur: Type, kind: string, keep: boolean): Type
  keep_is: function(ctx: Ctx, cur: Type, tested: Type): Type
  drop_is: function(ctx: Ctx, cur: Type, tested: Type): Type
  by_literal: function(ctx: Ctx, cur: Type, lit: string, keep: boolean): Type
  record_tag: function(ctx: Ctx, value: Type, r: Type): {string}?
  --- Reports `(x) is T` where `x` is a place, which the parentheses make a value.
  parenthesized: function(ctx: Ctx, node: Ast.IsTest)
  --- Returns the place that `e` measures if `e` is `#place` and that place holds an array.
  counted: function(ctx: Ctx, f: Flow.State, e: Ast.Node): Place?
  --- Returns `f` with the array at `p` known to have at least `n` elements. Records no length inside the scope of a
  --- `<close>` local, because its close handler may shorten the array when the scope ends.
  know_length: function(ctx: Ctx, f: Flow.State, p: Place, n: integer): Flow.State
  --- Returns the true and false flow states for `left op right` (other than `~=`) when one side is `#place` on an
  --- array and the other is an integer literal. Each state records the minimum array length implied by that branch.
  length_edges: function(ctx: Ctx, f: Flow.State, op: string, left: Ast.Node, right: Ast.Node): Flow.State, Flow.State
  --- Returns the flow state where `e`, an array read `object[key]`, is not nil, or `f` itself when `e` is not such a
  --- read. When `key` is an integer literal of 1 or more or `#object`, the array is at least that long. When `key` is
  --- a local, the state records that the array holds that key, which only a read with that local relies on.
  has_element: function(ctx: Ctx, f: Flow.State, e: Ast.Node): Flow.State
  --- Returns whether an array of `element` holds every key from 1 to its length, meaning no member of `element` can
  --- be nil at run time. Every length fact and counted loop relies on this. `any` may be nil, and so may an unbounded
  --- type variable (for example, `mark<T>(...: T)` called with an optional), so `{ ... }` of such a vararg may have
  --- holes. A type variable bounded by `Some`, directly or through another bound, is never nil.
  dense: function(ctx: Ctx, element: Type): boolean
  --- Returns whether the array read `object[key]` is guaranteed to be present. This holds when `key` is an integer
  --- literal or `#object` within the array's known length, or when `key` is a local that the flow knows the array
  --- holds.
  length_proves: function(ctx: Ctx, object: Ast.Exp, key: Ast.Exp): boolean
  --- Returns whether assigning a non-nil value to `target` (an index into array type `base`) overwrites an element
  --- already proven present, such as `t[i], t[j] = t[j], t[i]` inside `if t[i] ~= nil and t[j] ~= nil`. The statement
  --- must not call program code, which could shorten the array after the key is computed.
  overwrites: function(ctx: Ctx, target: Ast.Index, base: Type): boolean
  --- Returns whether `if t[i] ~= nil then` would prove the element written by `target` (an index of `base`). This
  --- requires that the flow tracks the array, none of its elements can be nil, and no `<close>` local scope is open.
  element_shown: function(ctx: Ctx, target: Ast.Index, base: Type): boolean
  --- Returns whether calling `callee` runs no program code regardless of its arguments (`assert` and `type` from the
  --- standard library).
  quiet_callee: function(callee: Ast.Exp?): boolean
  --- Returns whether `t` holds only values through which standard library functions cannot run program code: scalars,
  --- enums, and arrays and maps of them. A class value may define `__tostring`, which `tostring` and `string.format`
  --- run.
  plain: function(ctx: Ctx, t: Type): boolean
  --- Returns whether `callee` (nil for a method call) is a standard library function that runs program code only
  --- through a value or function passed to it. This covers `tostring`, `tonumber`, `select`, `rawlen`, `print`,
  --- `string.*`, `math.*`, `utf8.*`, `table.concat`, `table.unpack`, and table walkers ([`Tests.table_walker`]). A
  --- program-declared name never matches.
  inert_callee: function(callee: Ast.Exp?): boolean
  --- Returns whether the checked `call` only returns a value: neither `call` nor any call in its arguments runs
  --- program code (`ctx.inert`) or performs an action itself (`acts`).
  only_answers: function(ctx: Ctx, call: Ast.Call | Ast.MethodCall): boolean
  --- Returns whether `callee` is `ipairs`, `pairs` or `table.insert` from the standard library. Given a table with no
  --- metatable (an array or map), none of them runs program code or removes a key, regardless of what the table
  --- holds. `ipairs` and `pairs` return C iterators (`ipairs`'s own and `next`) that only read the table.
  --- `table.insert` adds an element and shifts later elements up, keeping every existing key. Arrays and maps have no
  --- metatable (`setmetatable_call` refuses `setmetatable`, and a weak map's metatable has only `__mode`).
  --- core/surface.c marks these functions and iterators to the VM as running no pending finalizer.
  table_walker: function(callee: Ast.Exp?): boolean
  --- Returns whether `node` contains a non-inert call (using `inert` on the context, set when each call is checked).
  --- Walks the tree with a list so a chain of any depth needs no recursion.
  has_call: function(ctx: Ctx, node: Ast.Node): boolean
  --- Records that a `<close>` local is declared, so array lengths are not tracked until its scope ends.
  closes: function(ctx: Ctx)
  --- Records that a scope entered with `closers` open has ended, so the handlers of its `<close>` locals have run.
  leaves: function(ctx: Ctx, closers: integer)
end

function Tests.parenthesized(ctx: Ctx, node: Ast.IsTest)
  local written = node.value
  if not ((written.kind == "Paren")) then
    return
  end
  local inner = peel(written)
  if (inner.kind == "Name") or (inner.kind == "Field") then
    report(ctx, "paren_is", written, "`" .. text_of(ctx, written) .. " is ...` tests a value: the parentheses make " ..
        subject(ctx, inner) .. " not a place, so the test narrows nothing",
      "write `" .. text_of(ctx, inner) .. " is " .. text_of(ctx, node.type) .. "` without the parentheses, so that the test narrows it")
  end
end

--- Returns the Lua value kind for type `t`, or "" when `t` does not fix one (`any`, a type variable, or a union).
function Tests.lua_kind(t: Type): string
  local tag = t.tag
  if tag == "integer" or tag == "number" then
    return "number"
  elseif tag == "string" then
    return "string"
  elseif tag == "boolean" or tag == "true" or tag == "false" then
    return "boolean"
  elseif tag == "nil" then
    return "nil"
  elseif tag == "fn" then
    return "function"
  elseif tag == "array" or tag == "map" then
    return "table"
  elseif (t.tag == "named") then
    local kind = t.decl.kind
    if kind == "enum" then
      return "string"
    elseif kind == "integer_enum" and not t.value then
      return "number"
    elseif kind == "userdata" then
      return "userdata"
    end
    return "table"
  end
  return ""
end

--- Returns the Lua value kinds that type `t` may hold, or nil when `t` may be any kind.
function Tests.kinds_of(ctx: Ctx, t: Type): {string: boolean}?
  local out: mut {string: boolean} = {}
  for _, m in ipairs(members_of(ctx.store, t)) do
    local kind = Tests.lua_kind(m)
    if kind ~= "" then
      out[kind] = true
    elseif m.tag ~= "never" then
      return nil
    end
  end
  return out
end

--- Returns the enum values of field `name` on `m`, or nil if `m` has no such enum field or the field is `mut`.
function Tests.tag_values(ctx: Ctx, m: Type, name: string): {string}?
  if not ((m.tag == "named")) or m.value or (m.decl.kind ~= "record" and m.decl.kind ~= "class") then
    return nil
  end
  local field = TableLiterals.plain_field(ctx, m, name)
  if field ~= nil and field.mut == true then
    return nil
  end
  local t = if field ~= nil then field.type else nil end
  local body = if t ~= nil and t.tag == "named" and t.decl.kind == "enum" then t.decl.body else nil end
  return if body ~= nil then body.values else nil end
end

--- Returns the enum string values that `t` may hold when every string member of `t` is an enum, or nil otherwise.
function Tests.enum_strings(ctx: Ctx, t: Type): {string}?
  local out: mut {string} = {}
  local seen: mut {string: boolean} = {}
  for _, m in ipairs(members_of(ctx.store, t)) do
    if Tests.lua_kind(m) == "string" then
      local body: Types.Body? = nil
      if (m.tag == "named") and m.decl.kind == "enum" then
        body = m.decl.body
      end
      if body == nil then
        return nil
      end
      for _, v in ipairs(body.values) do
        if seen[v] ~= true then
          seen[v] = true
          out[#out + 1] = v
        end
      end
    end
  end
  table.sort(out)
  return if #out > 0 then out else nil end
end

--- Returns the table members of `t`, or nil when `t` may be a table of any kind (`any` or a type variable).
function Tests.table_members(ctx: Ctx, t: Type): {Type}?
  local out: mut {Type} = {}
  for _, m in ipairs(members_of(ctx.store, t)) do
    local kind = Tests.lua_kind(m)
    if kind == "" and m.tag ~= "never" then
      return nil
    elseif kind == "table" then
      out[#out + 1] = m
    end
  end
  return out
end

--- Returns how a run-time test tells that a value of type `value` is the record `r`:
--- - `{ "" }` when `r` is the only table `value` can be
--- - the tag field and its strings in `r` when a tag tells the tables apart
--- - the one field `r` alone has when that tells them apart ([`Tests.presence_field`])
--- - nil when no test can tell (a table of another kind, `any`, a type variable, or a record with type arguments,
---   which no tag tells)
function Tests.record_tag(ctx: Ctx, value: Type, r: Type): {string}?
  if not ((r.tag == "named")) or r.value or #r.args > 0 then
    return nil
  end
  local tables = Tests.table_members(ctx, value)
  if tables == nil then
    return nil
  end
  local found = false
  for _, m in ipairs(tables) do
    found = found or m == r
  end
  if not found then
    return nil
  elseif #tables == 1 then
    return { "" }
  end
  local field = Tests.tag_field(ctx, tables)
  if field == nil then
    local alone = Tests.presence_field(ctx, tables, r)
    return if alone ~= nil then { alone } else nil end
  end
  local values = Tests.tag_values(ctx, r, field)
  if values == nil then
    return nil
  end
  local out: mut {string} = { field }
  for _, v in ipairs(values) do
    out[#out + 1] = v
  end
  return out
end

--- Returns the field that tells the record `r` apart from the other records in `tables` by being present
--- ([`Declarations.presence_field`]). Returns nil if a member of `tables` is not a record or `r` has no such field.
function Tests.presence_field(ctx: Ctx, tables: {Type}, r: Named): string?
  local records: mut {Named} = {}
  for _, m in ipairs(tables) do
    if not ((m.tag == "named")) or m.value or m.decl.kind ~= "record" or m.decl.body == nil then
      return nil
    end
    records[#records + 1] = m
  end
  return Declarations.presence_field(ctx.store, ctx.judge, records, r)
end

--- Returns the field that tells the types in `list` apart, and the values of those enums. Every type in `list` must
--- declare that field with an enum, and no value may appear in two of them.
function Tests.tag_field(ctx: Ctx, list: {Type}): string?, {string}?
  local first = list[1]
  if first == nil or not ((first.tag == "named")) or first.decl.body == nil then
    return nil, nil
  end
  for _, f in ipairs(Declarations.fields_of(ctx.store, ctx.judge, first.decl)) do
    local values: mut {string} = {}
    local seen: mut {string: boolean} = {}
    local apart = true
    for _, m in ipairs(list) do
      local v = Tests.tag_values(ctx, m, f.name)
      if v == nil then
        apart = false
        break
      end
      for _, value in ipairs(v) do
        if seen[value] == true then
          apart = false
        end
        seen[value] = true
        values[#values + 1] = value
      end
    end
    -- "" is not a tag: `tags` in [`Check.Checked`] uses it to mark the one table a value may be.
    if apart and #values > 0 and f.name ~= "" then
      return f.name, values
    end
  end
  return nil, nil
end

--- Returns the narrowed type of `cur` when a test says a value is `tested`. Keeps the members that are `tested`,
--- replaces any member that `tested` is more specific than with `tested` (`any` and an interface become the class
--- tested), and drops the rest.
function Tests.keep_is(ctx: Ctx, cur: Type, tested: Type): Type
  if cur.tag == "invalid" or tested.tag == "invalid" then
    return cur
  end
  local store = ctx.store
  local out: mut {Type} = {}
  local tested_members = members_of(store, tested)
  for _, m in ipairs(members_of(store, cur)) do
    if m.tag == "invalid" then
      out[#out + 1] = m
    elseif m.tag == "any" or (m.tag == "var") then
      for _, tm in ipairs(tested_members) do
        out[#out + 1] = tm
      end
    elseif below(ctx, m, tested) then
      out[#out + 1] = m
    else
      for _, tm in ipairs(tested_members) do
        if below(ctx, tm, m) then
          out[#out + 1] = tm
        end
      end
    end
  end
  return store:union(out)
end

--- Returns the narrowed type of `cur` when a test says a value is not `tested`: the members that are not below
--- `tested`. `any`, an interface and a type variable stay, since none is below a class.
function Tests.drop_is(ctx: Ctx, cur: Type, tested: Type): Type
  if cur.tag == "invalid" or tested.tag == "invalid" then
    return cur
  end
  local store = ctx.store
  local out: mut {Type} = {}
  local strings = Tests.enum_strings(ctx, tested)
  for _, m in ipairs(members_of(store, cur)) do
    local body = if (m.tag == "named") and not m.value and m.decl.kind == "enum" then m.decl.body else nil end
    if body ~= nil and strings ~= nil and not below(ctx, m, tested) then
      -- An enum keeps the strings the tested type does not hold, each as its literal type.
      local dropped: mut {string: boolean} = {}
      for _, v in ipairs(strings) do
        dropped[v] = true
      end
      local kept: mut {Type} = {}
      for _, v in ipairs(body.values) do
        if dropped[v] ~= true then
          kept[#kept + 1] = Types.literal(store, v)
        end
      end
      out[#out + 1] = if #kept == #body.values then m else store:union(kept) end
    elseif m == store.boolean and not below(ctx, m, tested) and below(ctx, store:atom("true"), tested) then
      -- `boolean` is `true | false`: a test of one leaves the other.
      out[#out + 1] = store:atom("false")
    elseif m == store.boolean and not below(ctx, m, tested) and below(ctx, store:atom("false"), tested) then
      out[#out + 1] = store:atom("true")
    elseif m.tag == "invalid" or not below(ctx, m, tested) then
      out[#out + 1] = m
    end
  end
  return store:union(out)
end

--- Returns the narrowed type of `cur` when a test says a value is nil.
function Tests.nil_of(ctx: Ctx, cur: Type): Type
  if cur.tag == "invalid" then
    return cur
  elseif nilable(cur) or cur.tag == "any" or (cur.tag == "var") then
    return ctx.nil_type
  end
  return ctx.store.never
end

--- Returns the narrowed type of `cur` when a test says a value is not nil.
function Tests.not_nil_of(ctx: Ctx, cur: Type): Type
  if cur.tag == "invalid" or cur.tag == "any" then
    return cur
  end
  return ctx.store:non_nil(cur)
end

--- Returns the members of `cur` of Lua type `kind` (`type(x) == "string"`), or excludes them when `keep` is false.
--- `any` becomes the type that `kind` names, if there is one.
function Tests.by_kind(ctx: Ctx, cur: Type, kind: string, keep: boolean): Type
  local store = ctx.store
  local out: mut {Type} = {}
  for _, m in ipairs(members_of(store, cur)) do
    local k = Tests.lua_kind(m)
    if m.tag == "any" and keep then
      if kind == "string" then
        out[#out + 1] = store.string
      elseif kind == "number" then
        out[#out + 1] = store.number
      elseif kind == "boolean" then
        out[#out + 1] = store.boolean
      elseif kind == "nil" then
        out[#out + 1] = ctx.nil_type
      else
        out[#out + 1] = m
      end
    elseif k == "" then
      out[#out + 1] = m
    elseif (k == kind) == keep then
      out[#out + 1] = m
    end
  end
  return store:union(out)
end

function Tests.counted(ctx: Ctx, f: Flow.State, e: Ast.Node): Place?
  local at = peel(e)
  if not ((at.kind == "Unary") and at.op == "#") then
    return nil
  end
  local p = place_of(ctx, f, at.operand)
  if p ~= nil and ctx.store:non_nil(current(f, p)).tag == "array" then
    return p
  end
  return nil
end

function Tests.know_length(ctx: Ctx, f: Flow.State, p: Place, n: integer): Flow.State
  if ctx.closers > 0 then
    return f
  end
  return Flow.know_length(f, p.key, n, ctx.store.boolean, ctx.store.integer)
end

function Tests.length_edges(ctx: Ctx, f: Flow.State, op: string, left: Ast.Node, right: Ast.Node): Flow.State, Flow.State
  local test = op
  local literal = peel(right)
  local p = Tests.counted(ctx, f, left)
  if p == nil then
    -- `n op #t` is `#t op' n`.
    p = Tests.counted(ctx, f, right)
    literal = peel(left)
    if op == "<" then
      test = ">"
    elseif op == ">" then
      test = "<"
    elseif op == "<=" then
      test = ">="
    elseif op == ">=" then
      test = "<="
    end
  end
  if p == nil or literal.kind ~= "Integer" then
    return f, f
  end
  -- Clamps an out-of-range literal to the bounds so `n + 1` stays in range. The minimum length it gives is still past
  -- what a fact tracks, or below zero.
  local n = math.max(-1, math.min(literal.value, 65536))
  local yes, no = 0, 0
  if test == "==" then
    yes = n
    -- A length is not below zero, so `#t ~= 0` is a first element.
    if literal.value == 0 then
      no = 1
    end
  elseif test == ">=" then
    yes = n
  elseif test == ">" then
    yes = n + 1
  elseif test == "<" then
    no = n
  elseif test == "<=" then
    no = n + 1
  end
  return Tests.know_length(ctx, f, p, yes), Tests.know_length(ctx, f, p, no)
end

function Tests.has_element(ctx: Ctx, f: Flow.State, e: Ast.Node): Flow.State
  local at = peel(e)
  if not (at.kind == "Index") or ctx.closers > 0 then
    return f
  end
  local p = place_of(ctx, f, at.object)
  if p == nil then
    return f
  end
  if not (ctx.store:non_nil(current(f, p)).tag == "array") then
    return f
  end
  local key = peel(at.key)
  if (key.kind == "Integer") and key.value >= 1 then
    return Tests.know_length(ctx, f, p, key.value)
  elseif (key.kind == "Unary") and key.op == "#" then
    local same = place_of(ctx, f, key.operand)
    if same ~= nil and same.key == p.key then
      return Tests.know_length(ctx, f, p, 1)
    end
  elseif (key.kind == "Name") then
    local id = key.binding
    if id ~= nil then
      -- Only the read of the same key: the local may hold 0 where an array is not dense.
      return Flow.know_key(f, p.key, id, ctx.store.boolean, ctx.store.integer)
    end
  end
  return f
end

function Tests.dense(ctx: Ctx, element: Type): boolean
  return ValueLists.present(ctx, element)
end

function Tests.length_proves(ctx: Ctx, object: Ast.Exp, key: Ast.Exp): boolean
  local f = ctx.flow
  if next(f.lens) == nil then
    return false
  end
  local p = place_of(ctx, f, object)
  if p == nil then
    return false
  end
  local at = peel(key)
  if at.kind == "Integer" then
    return Flow.knows_length(f, p.key, at.value)
  elseif (at.kind == "Unary") and at.op == "#" then
    -- The last element is there where the first is.
    local same = place_of(ctx, f, at.operand)
    return same ~= nil and same.key == p.key and Flow.knows_length(f, p.key, 1)
  elseif (at.kind == "Name") then
    local id = at.binding
    return id ~= nil and Flow.knows_key(f, p.key, id)
  end
  return false
end

function Tests.overwrites(ctx: Ctx, target: Ast.Index, base: Type): boolean
  return base.tag == "array" and Tests.dense(ctx, base.element) and Tests.length_proves(ctx, target.object, target.key)
end

function Tests.element_shown(ctx: Ctx, target: Ast.Index, base: Type): boolean
  return ctx.closers == 0 and base.tag == "array" and Tests.dense(ctx, base.element) and place_of(ctx, ctx.flow, target.object) ~= nil
end

function Tests.quiet_callee(callee: Ast.Exp?): boolean
  return callee ~= nil and (callee.kind == "Name") and callee.binding == nil and (callee.text == "assert" or callee.text == "must" or
    callee.text == "type")
end

function Tests.plain(ctx: Ctx, t: Type): boolean
  if t.atom then
    return t.tag ~= "any" and t.tag ~= "invalid"
  end
  -- A recursive alias reaches itself through an array, so skip any type already seen; that type is plain if the rest
  -- is.
  local seen: mut {integer: boolean} = {}
  local waiting: mut {Type} = { t }
  while #waiting > 0 do
    local at = assert(waiting[#waiting])
    waiting[#waiting] = nil
    for _, m in ipairs(members_of(ctx.store, at)) do
      if seen[m.id] ~= true then
        seen[m.id] = true
        if (m.tag == "array") then
          waiting[#waiting + 1] = m.element
        elseif (m.tag == "map") then
          waiting[#waiting + 1] = m.key
          waiting[#waiting + 1] = m.value
        elseif (m.tag == "named") then
          if (m.decl.kind ~= "enum" and m.decl.kind ~= "integer_enum") or m.value then
            return false
          end
        elseif not m.atom or m.tag == "any" or m.tag == "invalid" then
          -- A function or a type variable, and any form not listed here, is not trusted.
          return false
        end
      end
    end
  end
  return true
end

function Tests.inert_callee(callee: Ast.Exp?): boolean
  if callee == nil then
    return true
  elseif (callee.kind == "Name") then
    local name = callee.text
    return (callee.binding == nil and (name == "tostring" or name == "tonumber" or name == "select" or name == "rawlen" or
      name == "print")) or Tests.table_walker(callee)
  elseif (callee.kind == "Field") and (callee.object.kind == "Name") and callee.object.binding == nil then
    local library = callee.object.text
    return library == "string" or library == "math" or library == "utf8" or
      (library == "table" and (callee.name == "concat" or callee.name == "unpack")) or Tests.table_walker(callee)
  end
  return false
end

--- Returns whether the library function `callee` (in a call that runs no program code) raises on purpose, writes to
--- output or a table, or advances the `math.random` generator.
local function acts(callee: Ast.Exp): boolean
  if callee.kind == "Name" then
    return callee.text == "assert" or callee.text == "must" or callee.text == "print"
  elseif callee.kind == "Field" then
    return callee.name == "insert" or callee.name == "random" or callee.name == "randomseed"
  end
  return false
end

function Tests.only_answers(ctx: Ctx, call: Ast.Call | Ast.MethodCall): boolean
  return not Ast.any(call, function(at: Ast.Node): boolean
    if at.kind == "Binary" then
      return ctx.runs[at.id] == true
    elseif at.kind ~= "Call" and at.kind ~= "MethodCall" then
      return false
    end
    return ctx.inert[at.id] ~= true or (at.kind == "Call" and acts(at.callee))
  end, function(at: Ast.Node): boolean
    -- A function made here runs when it is called, and that call is a call.
    return at.kind ~= "FunctionLit"
  end)
end

function Tests.table_walker(callee: Ast.Exp?): boolean
  if callee == nil then
    return false
  elseif (callee.kind == "Name") then
    return callee.binding == nil and (callee.text == "ipairs" or callee.text == "pairs")
  elseif (callee.kind == "Field") and (callee.object.kind == "Name") and callee.object.binding == nil then
    return callee.object.text == "table" and callee.name == "insert"
  end
  return false
end

function Tests.has_call(ctx: Ctx, node: Ast.Node): boolean
  return Ast.any(node, function(at: Ast.Node): boolean
    return ((at.kind == "Call" or at.kind == "MethodCall") and ctx.inert[at.id] ~= true) or
      ((at.kind == "Binary") and ctx.runs[at.id] == true)
  end, function(at: Ast.Node): boolean
    -- A function made here runs when it is called, and that call is a call.
    return at.kind ~= "FunctionLit"
  end)
end

function Tests.closes(ctx: Ctx)
  ctx.closers = ctx.closers + 1
  ctx.flow = Flow.forget_lengths(ctx.flow)
end

function Tests.leaves(ctx: Ctx, closers: integer)
  if ctx.closers ~= closers then
    ctx.closers = closers
    ctx.flow = Flow.forget_lengths(ctx.flow)
  end
end

--- Returns the narrowed type of `cur` when a test says a value is the string `lit` (`keep` is true) or is not (`keep`
--- is false). An enum that holds `lit` splits into the literal type of `lit` and the literal types of its other
--- values. `string` holds `lit` and the rest. A member that cannot be a string stays when the test fails, and a
--- member the test says nothing about stays in both cases.
function Tests.by_literal(ctx: Ctx, cur: Type, lit: string, keep: boolean): Type
  if cur.tag == "invalid" then
    return cur
  end
  local store = ctx.store
  local out: mut {Type} = {}
  for _, m in ipairs(members_of(store, cur)) do
    local body = if (m.tag == "named") and not m.value and m.decl.kind == "enum" then m.decl.body else nil end
    if body ~= nil then
      local holds = false
      for _, v in ipairs(body.values) do
        holds = holds or v == lit
      end
      if keep and holds then
        out[#out + 1] = Types.literal(store, lit)
      elseif not keep and not holds then
        out[#out + 1] = m
      elseif not keep then
        for _, v in ipairs(body.values) do
          if v ~= lit then
            out[#out + 1] = Types.literal(store, v)
          end
        end
      end
    elseif m.tag == "string" then
      out[#out + 1] = if keep then Types.literal(store, lit) else m end
    elseif m.atom == true and m.tag ~= "any" and m.tag ~= "invalid" then
      -- A number, a boolean or nil is no string.
      if not keep then
        out[#out + 1] = m
      end
    elseif (m.tag == "array") or (m.tag == "map") or (m.tag == "fn") or ((m.tag == "named") and m.decl.kind ~= "userdata") then
      if not keep then
        out[#out + 1] = m
      end
    else
      out[#out + 1] = m
    end
  end
  return store:union(out)
end

return Tests
