--- Places that flow facts apply to (a local, or a path of fixed fields from one), and how two flows merge.

local Ast = require("lang.ast")
local Flow = require("lang.flow")
local Scopes = require("lang.scopes")
local Types = require("lang.types")
local Context = require("lang.check.context")
local Lookup = require("lang.check.members")
local Fields = require("lang.check.fields")
local type Type = Types.Type
local type Decl = Types.Decl
local type Ctx = Context.Ctx
local below = Context.below
local members_of = Context.members_of
local path_key = Context.path_key
local peel = Ast.peel
local member_types = Fields.member_types
local put_in = Lookup.put_in

--- A place that flow facts may apply to: a local, or a path of fixed fields from one.
local record Place
  key: string
  --- What the program declared it with.
  declared: Type
end

local record Places
  type Place = Place
  PLACE_KINDS: {Scopes.Kind: boolean}
end

--- Returns the union `t` without any member that is below another. Joining two facts then keeps the wider type (`{T}`
--- for `mut {T} | {T}`, or the interface for a class that lists it). A fact never carries a type its edges do not
--- need.
function Places.subsume(ctx: Ctx, t: Type): Type
  if not ((t.tag == "union")) then
    return t
  end
  local members = members_of(ctx.store, t)
  -- A record or class is below another only when both share a declaration ([`lang.relation`]). If all members are
  -- `nil` or records and classes with distinct declarations (such as a tagged union), none is below another, so pair
  -- checks are skipped. For a large union, that is all the cost of a join: a left fold of joins otherwise checks
  -- every pair in every union it builds.
  local declared: mut {Decl: boolean} = {}
  local apart = true
  for _, m in ipairs(members) do
    if m.tag == "nil" then
      -- Kept, whatever it is beside.
    elseif m.tag == "named" and not m.value and (m.decl.kind == "record" or m.decl.kind == "class") and
        declared[m.decl] == nil then
      declared[m.decl] = true
    else
      apart = false
      break
    end
  end
  if apart then
    return t
  end
  local kept: mut {Type} = {}
  for i, m in ipairs(members) do
    local covered = false
    for j, n in ipairs(members) do
      if m.tag == "invalid" or n.tag == "invalid" then
        return t
      elseif i ~= j and m.tag ~= "nil" and below(ctx, m, n) and (j < i or not below(ctx, n, m)) then
        covered = true
        break
      end
    end
    if not covered then
      kept[#kept + 1] = m
    end
  end
  if #kept < #members then
    return ctx.store:union(kept)
  end
  return t
end

--- The state where `a` and `b` meet.
function Places.merge(ctx: Ctx, a: Flow.State, b: Flow.State): Flow.State
  return Flow.join(a, b, ctx.unite, ctx.covers)
end
local merge = Places.merge

--- The state where all of `list` meet; the first where there is one.
function Places.merge_all(ctx: Ctx, list: {Flow.State}): Flow.State
  local at = list[1]!
  for i, state in ipairs(list) do
    if i > 1 then at = merge(ctx, at, state) end
  end
  return at
end

--- The type of `place` in `f`: what it was narrowed to, else what it was declared with.
function Places.current(f: Flow.State, place: Place): Type
  local fact = Flow.fact(f, place.key)
  if fact ~= nil then
    return fact.type
  end
  return place.declared
end
local current = Places.current

--- The kinds of binding a place may be.
local PLACE_KINDS <const>: {Scopes.Kind: boolean} = {
  ["local"] = true, ["function"] = true, param = true, loop = true,
}
Places.PLACE_KINDS = PLACE_KINDS

--- Returns the place that `e` names in state `f`, or nil. A place is a local, or a path `a.b.c` of fixed (non-`mut`)
--- fields of a record, class, or interface from a local. Each field is looked up through the flow type of what
--- precedes it. Globals, `mut` fields, indexes, and fields of other types are not places, because code between a test
--- and a use can change them. A local assigned by any function ([`Scopes.Var.closure_assigned`]) is also not a place,
--- because a call between a test and a use may run the assignment. That flag is known for the whole scope before the
--- first test, wherever the function is made.
function Places.place_of(ctx: Ctx, f: Flow.State, e: Ast.Node): Place?
  local at = peel(e)
  if (at.kind == "Name") then
    local id = at.binding
    if id == nil then
      return nil
    end
    local v = ctx.scoped.vars[id]
    local declared = ctx.vars[id]
    local key = path_key(ctx, at)
    if v == nil or declared == nil or key == nil or PLACE_KINDS[v.kind] ~= true or v.closure_assigned or
        ctx.unfixed_now[id] == true then
      return nil
    end
    return { key = key, declared = declared }
  elseif (at.kind == "Field") then
    local base = Places.place_of(ctx, f, at.object)
    if base == nil then
      return nil
    end
    local owner = ctx.store:non_nil(current(f, base))
    if not ((owner.tag == "named")) or owner.value then
      return nil
    end
    local kind = owner.decl.kind
    if kind ~= "record" and kind ~= "class" and kind ~= "interface" then
      return nil
    end
    local list = member_types(ctx, owner, at.name)
    local m = if list ~= nil then list[1] else nil end
    if list == nil or m == nil or #list ~= 1 or m.method or m.mut then
      return nil
    end
    return { key = base.key .. "." .. at.name, declared = put_in(ctx, owner, m.type) }
  end
  return nil
end

return Places
