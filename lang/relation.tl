--- The checker's subtype relation. It decides whether a value of one type in a [`lang.types`] store may be used where
--- another type is expected. When it may not, it returns a structured reason that a later error renders in the
--- program's own terms.
---
--- A [`Relation.Judge`] belongs to one store. [`Relation.Judge.subtype`] returns a boolean. [`Relation.Judge.refuse`]
--- returns nil if the relation holds and a [`Relation.Refusal`] if it does not. [`Relation.Judge.accepts`] and
--- [`Relation.Judge.refuse_argument`] handle the one position where a value may reach `any`: an argument to a
--- parameter declared `any`.
---
--- **The rules** operate over the interned types of the store, so type identity is `==`:
---
--- - `never` is below every type and nothing else is below `never`. `nil` is below `nil` and any type with the nil
---   flag. No other type admits `nil`, including a type variable.
--- - `integer` is below `number`, an enum is below `string`, and `true` and `false` are below `boolean`. Nothing else
---   is below an atom.
--- - A union is below a type when each member and its `nil` are below that type. A type is below a union when it is
---   below a member.
--- - A view `{A}` or `{K: V}` is covariant in its element and value, and a map's key is invariant even in a view. A
---   `mut` collection is below a view and below the same `mut` collection, and nothing else: its element, key and
---   value must be the same type. A view is never below a `mut` collection. A record with an array part `T` is below
---   `{T}`.
--- - A recursive alias (a [`Named`] of kind `alias`) is below what its body is below and above what is below its
---   body, read one level at a time. Two aliases are related only when they are the same alias, and a record, class
---   or interface is below no alias.
--- - A named type is nominal. Two uses of one declaration are related by how the declaration uses each type
---   parameter, read from its body ([`Variance.of`]). An argument the declaration only reads out (a non-`mut` field,
---   a return, or an element of a view) must be below the other's. An argument it only takes in (a parameter of a
---   function field or method, excluding a method's receiver) must be above the other's. An argument it both reads
---   and takes in (a `mut` field, a `mut` collection, or a map's key), or does not use (including an opaque
---   declaration), must be the same type. A declaration that names itself is read until the uses hold. A use is below
---   an interface when its declaration lists the interface, or one that extends it, with `is`, with the arguments of
---   each listing read through the declaration. A record, class or interface that lists no such interface is below
---   the interface when it has each field and method of the interface and of what the interface extends, with the
---   same type, `mut` and omittable as declared there, and with the interface's receiver read as the type. A record
---   is not a map and a map is not a record. A declaration used as a value (a [`Named`] with `value`) is below itself
---   alone: it is not an instance of the declaration, has no fields, lists no interface and has no array part.
--- - A function is below another when it accepts every argument count the other takes, each parameter of the other is
---   below the matching parameter here, and each return alternative here is below one of the other's with the same
---   number of values. For argument counts, a parameter the other may omit or does not have must be omittable here,
---   and a rest parameter must be met by a rest parameter. A function that never returns has no alternative and is
---   below every function of its parameters. A method has no receiver exemption.
--- - A generic function is below a non-generic function type when its type parameters can be inferred from that type:
---   each from the matching parameter of the expected type, or else from its return type, with each meeting its bound
---   ([`lang.generics`]). A type parameter not constrained there becomes `never`, the instance that asks least of
---   what `b` passes (`function<T>(x: integer | T)` where `function(x: integer)` is expected). However, if a result
---   names that type parameter, the relation refuses the function, because a result of type `never` would drop its
---   alternative and a cast or declaration needs a real value there. The instantiated function is then compared like
---   any other: any instance below the expected type shows the generic function is below it. An expected generic
---   function type is met only by itself.
--- - A type variable is below itself and what its bound is below. The bounds are read from the binders
---   [`Relation.Judge.enter`] has entered.
--- - `any` is below `any`, and nothing is below `any` except `never`.
---
--- **Refusals.** A [`Relation.Refusal`] has the `code` of the rule that failed, the `path` from the compared pair to
--- the failing parts, and those parts as `sub` and `super`. A `parameter`, `rest` or `argument_in` step swaps the
--- roles, so the leaf's `sub` is a part of the target type. The refusal is built only on request, so a check that
--- succeeds or does not ask for a refusal builds nothing.
---
--- **Caching.** A judge caches every pair it settles, keyed by the two type ids. A pair of closed types is cached
--- permanently, and a pair that mentions a type variable is cached for the binders it was asked under. The judge also
--- caches what a declaration lists. It assumes the declarations it has read are final, so a type can be related only
--- after the declarations it names are defined: a type whose declaration has no body to read raises `relation:
--- <declaration> is not defined`. Its caches are keyed by the ids of the store, which a
--- refused decode reuses, so a judge raises `relation: a decode is open` when a type is related while a decode is
--- open (a [`lang.types`] loader that relates types would leave the judge with ids that mean other types). A judge is
--- not re-entrant.

local Generics = require("lang.generics")
local Types = require("lang.types")

local type Type = Types.Type
local type Atom = Types.Atom
local type Named = Types.Named
local type Array = Types.Array
local type Map = Types.Map
local type Union = Types.Union
local type Var = Types.Var
local type Fn = Types.Fn
local type Alt = Types.Alt
local type Store = Types.Store

local record Relation
  --- The rule a refusal is about, at the leaf of its path:
  ---
  --- - `mismatch`: no rule relates the two forms. `nominal`: two declarations, and the target is not an interface.
  ---   `not_listed`: the target is an interface that the source's declaration neither lists nor has all fields of;
  ---   `field` is the first missing field. `mut_as_fixed`: the target declares `field` fixed (which a test may
  ---   narrow), and the record of a literal has it `mut`. `declaration_value`: a declaration used as a value (the
  ---   table of its functions) when a value of that declaration is wanted, or the reverse. `variable`: a type
  ---   variable, below only itself and its bound.
  --- - `nil`: the source is `nil` and the target does not admit `nil`. `number_for_integer`: a `number` where an
  ---   `integer` is wanted. `never_target`: nothing is below `never`.
  --- - `any_source`: the data of `any` is not another type. `any_sink`: a value reaches `any` only as an argument to
  ---   a parameter declared `any`.
  --- - `view_as_mut`: a view, or a record's array part, where a `mut` collection is wanted. `invariant_mut`: the
  ---   elements, keys or values of two `mut` collections are different types. `invariant_key`: the keys of two maps
  ---   are different types. `invariant_generic`: the arguments of two uses of one declaration are different types.
  --- - `record_as_map` and `map_as_record`: a record is not a map and a map is not a record.
  --- - `union_none`: no member of the target union takes the source; `alternatives` says why for each.
  --- - `generic_function`: a generic function type is below only itself and the function types its type parameters
  ---   can be solved from; a wanted generic function type is met only by itself.
  --- - `arity`: the functions disagree on whether the argument at `index` is passed. `may_return`: the function may
  ---   return when the target never does. `return_unmatched`: no alternative of the target takes an alternative of
  ---   the source. `return_length`: the lists differ in length or in whether one ends in `T...`. [`loop_fills`]: a
  ---   `for` over the target would pass a value that the source returns to the source's second parameter, which the
  ---   target omits and which does not take that value.
  enum Code
    "mismatch"
    "nominal"
    "nil"
    "number_for_integer"
    "never_target"
    "any_source"
    "any_sink"
    "view_as_mut"
    "invariant_mut"
    "invariant_key"
    "invariant_generic"
    "not_listed"
    "mut_as_fixed"
    "declaration_value"
    "record_as_map"
    "map_as_record"
    "variable"
    "union_none"
    "generic_function"
    "arity"
    "may_return"
    "return_unmatched"
    "return_length"
    "loop_fills"
  end

  --- A part of a type that a refusal descends into. `argument_in` is a type argument a declaration passes in (a
  --- parameter of its functions), which swaps the roles as a `parameter` step does. `nil` is the nil of a source
  --- union, `bound` is the bound of a type variable, `array_part` is the array part of a record, and `tail` is the
  --- `T...` of a list. `rest` is the rest parameter of the target function, standing at every position from `index`
  --- on.
  enum StepKind
    "element"
    "key"
    "value"
    "member"
    "nil"
    "target_alternative"
    "argument"
    "argument_in"
    "array_part"
    "parameter"
    "rest"
    "alternative"
    "item"
    "tail"
    "bound"
  end

  --- One step from a compared pair to a pair inside it. `index` counts from 1: the member of a source union, the type
  --- argument, the parameter, the alternative of the given function (`alternative`) or of the target function
  --- (`target_alternative`), or the item of a return list.
  record Step
    kind: StepKind
    index?: integer
  end

  --- Why `sub` is not below `super`.
  record Refusal
    code: Code
    --- From the pair that was compared to the parts that failed.
    path: {Step}
    --- The parts that failed, as they were compared.
    sub: Type
    super: Type
    --- For `arity`, the 1-based parameter index that the functions disagree on.
    mut index?: integer
    --- For `union_none`, why each member of the target refused (up to the first sixteen). For `return_unmatched`, why
    --- each alternative of the target function refused. Each has the path from the pair of its own members.
    alternatives?: {Refusal}
    --- For `not_listed`, every interface that the declaration of `sub` lists, directly or through interfaces it
    --- extends, as the uses its arguments make.
    lists?: {Type}
    --- For `not_listed`, `field` is the first interface field that `sub` does not have as declared, with the type
    --- `sub` would have it at. `has_name` is whether `sub` has a field or method of that name at all.
    field?: Types.Field
    has_name?: boolean
  end

  --- The binders a judge reads the bounds of type variables from, and what it settled
  --- under them.
  record Scope
    tparams: {Types.TParam}
    memo: mut {integer: boolean}
  end

  --- What a declaration lists.
  record Closure
    set: mut {integer: boolean}
    list: mut {Type}
    --- Whether every listing is in `list`: false if `MAX_LISTED` stopped it or a listing would nest past the store's
    --- depth.
    mut complete: boolean
    --- The uses in `list`, by declaration.
    by_decl: mut {Types.Decl: mut {Named}}
  end

  --- What a declaration lists ([`Relation.Judge.listed`]).
  record Listing
    types: {Type}
    --- Whether `types` holds all listings. False if the closure reaches the judge's limit (4096) or a listing would
    --- nest deeper than a store allows ([`Types.max_depth`]). In that case, the relation holds for the listings in
    --- `types` alone.
    complete: boolean
  end

  --- The relation of one store.
  interface Judge
    store: Store
    --- Pairs of closed types, and pairs of types that mention a variable under no binder.
    closed: mut {integer: boolean}
    free: mut {integer: boolean}
    scopes: mut {Scope}
    closures: mut {integer: Closure}
    --- How each declaration uses its type parameters, as bits: 1 read out, 2 passed in.
    variances: mut {Types.Decl: {integer: integer}}
    sets: mut {integer: {integer: boolean}}
    --- The reasons built by the request in progress, by pair.
    mut explained: mut {integer: Refusal}
    --- Shared refusal returned when no reason is wanted, to avoid allocation.
    none: Refusal
    nil_type: Type

    --- Returns true if `a` is below `b`. Raises for a type from another store.
    subtype: function(Judge, a: Type, b: Type): boolean
    --- Returns nil if `a` is below `b`, or a refusal explaining why not.
    refuse: function(Judge, a: Type, b: Type): Refusal?
    --- Returns true if `argument` may be passed to a parameter of type `param`: either `argument` is below `param`,
    --- or `param` is declared `any`.
    accepts: function(Judge, argument: Type, param: Type): boolean
    --- Returns nil if `argument` may be passed to `param`, or a refusal explaining why not.
    refuse_argument: function(Judge, argument: Type, param: Type): Refusal?
    --- Returns every interface that the declaration of `n` lists after `is`, and every interface those extend, with
    --- each listing's arguments read through the declarations, in the order the listings are met. Raises if a
    --- declaration it reads is not defined.
    listed: function(Judge, n: Named): Listing
    --- Enters a binder: until [`Relation.Judge.leave`], `tparams` bounds the type variables of compared types, with
    --- the nearest binder at depth 0. Each bound must be an interface used with no arguments, as a store requires;
    --- anything else raises.
    enter: function(Judge, tparams: {Types.TParam})
    --- Leaves the binder entered last.
    leave: function(Judge)
  end

  --- Returns a judge for the types of `store`.
  new: function(store: Store): Judge

  --- Returns `t` (written inside a declaration with type parameters) with each type parameter replaced by the
  --- matching type from `args`, which stand where the declaration is used. Returns nil if the resulting type would
  --- nest deeper than the store allows ([`Types.max_depth`]). Raises if `t` names a variable of a binder other than
  --- the declaration's, or if `args` belongs to another store.
  instantiate: function(store: Store, t: Type, args: {Type}): Type?

  --- Returns the binder of `decl`: its type parameters and their bounds. Raises if `decl` has no body.
  binder: function(decl: Types.Decl): {Types.TParam}

  --- Returns the type of a field of interface `x` as `self_type` has it, with `x`'s arguments substituted and the
  --- receiver of a function field (which is `x`) replaced by `self_type`. Returns nil if the arguments cannot be
  --- substituted.
  as_listed: function(store: Store, x: Named, field_type: Type, self_type: Type): Type?

  --- Returns `t` with each variable that reaches past its binders shifted `by` binders further out, such as a class's
  --- type written one binder further in inside a generic method's signature.
  shifted: function(store: Store, t: Type, by: integer): Type

  --- Returns true if `decl`, when it leaves `f` out of an interface it lists, has `f` from the interface. `listed` is
  --- `f`'s type as `self_type` has it ([`as_listed`]). A class writes a method for each fixed function field whose
  --- first parameter is then `self_type` (the interface as listed), and has every other field.
  brought_in: function(store: Store, decl: Types.Decl, f: Types.Field, listed: Type?, self_type: Type): boolean

  --- Returns pairs of types for each field of interface `pattern` and of the interfaces `pattern` lists: first the
  --- field's type as `pattern` declares it (with `pattern`'s arguments substituted and any function field's receiver
  --- set to `actual`), then the field's type as `actual` has it. Returns nil if `actual` is not a record, class or
  --- interface, or lacks any of those fields. A solver reads `pattern`'s arguments from these pairs when `actual`
  --- conforms by its fields.
  field_pairs: function(judge: Judge, pattern: Named, actual: Named): {Type}?

  --- Returns the generic function type `f` with each type parameter replaced by the matching type from `args` (which
  --- stand where the function is used), producing a function type with no type parameters. Returns nil if the
  --- resulting type would nest deeper than the store allows. Variables of the binders around `f` keep their meaning.
  specialize: function(store: Store, f: Fn, args: {Type}): Fn?

  --- Returns `r`'s code and path on one line, for a test or a log (not what an error prints).
  trace: function(r: Refusal): string
end

--- Maximum number of target union members a refusal explains.
local MAX_ALTERNATIVES <const> = 16

--- Maximum number of interfaces a closure holds. A store refuses a declaration that lists itself, so a closure is
--- finite. However, a ladder of declarations that each list the next twice with different arguments doubles the
--- closure at each step. The judge stops here, and [`Relation.Judge.listed`] reports that it did, so
--- [`lang.declarations`] refuses the declaration.
local MAX_LISTED <const> = 4096

-- Results ------------------------------------------------------------------------------------

--- Returns a refusal for `a` and `b`, or the judge's shared refusal if no reason is wanted.
local function leaf(j: Relation.Judge, why: boolean, code: Relation.Code, a: Type, b: Type): Relation.Refusal
  if not why then
    return j.none
  end
  return { code = code, path = {}, sub = a, super = b }
end

--- Returns `r` as seen from a pair that holds `r`'s pair at `kind`. A refusal is never changed, because the reasons
--- of one request are shared.
local function through(why: boolean, kind: Relation.StepKind, index: integer?, r: Relation.Refusal): Relation.Refusal
  if not why then
    return r
  end
  local path: mut {Relation.Step} = { { kind = kind, index = index } }
  for _, step in ipairs(r.path) do
    path[#path + 1] = step
  end
  return {
    code = r.code, path = path, sub = r.sub, super = r.super, index = r.index,
    alternatives = r.alternatives, lists = r.lists, field = r.field, has_name = r.has_name,
  }
end

-- Instantiation -------------------------------------------------------------------------------

--- Returns `t` rebuilt with `on_var` replacing each variable that reaches `level` or more binders out. `level` is the
--- number of `t`'s own binders that the walk is inside. A type that reaches fewer binders is returned unchanged.
local function rewrite(
    store: Store, t: Type, level: integer, on_var: function(v: Var, level: integer): Type, memo: mut {string: Type}
): Type
  if t.open <= level then
    return t
  end
  local key = tostring(t.id) .. ":" .. tostring(level)
  local held = memo[key]
  if held ~= nil then
    return held
  end
  local out: Type
  if (t.tag == "var") then
    out = on_var(t, level)
  elseif (t.tag == "named") then
    local args: mut {Type} = {}
    for i, part in ipairs(t.args) do
      args[i] = rewrite(store, part, level, on_var, memo)
    end
    out = store:named(t.decl, args, t.value)
  elseif (t.tag == "array") then
    out = store:array(rewrite(store, t.element, level, on_var, memo), t.mut)
  elseif (t.tag == "map") then
    out = store:map(rewrite(store, t.key, level, on_var, memo), rewrite(store, t.value, level, on_var, memo), t.mut)
  elseif (t.tag == "union") then
    local members: mut {Type} = {}
    for i, m in ipairs(t.members) do
      members[i] = rewrite(store, m, level, on_var, memo)
    end
    if t.nilable then
      members[#members + 1] = store:atom("nil")
    end
    out = store:union(members)
  elseif (t.tag == "fn") then
    local inside = if #t.tparams > 0 then level + 1 else level end
    local tparams: mut {Types.TParam} = {}
    for i, tp in ipairs(t.tparams) do
      local bound = tp.bound
      tparams[i] = { bound = if bound ~= nil then rewrite(store, bound, inside, on_var, memo) else nil end }
    end
    local params: mut {Types.Param} = {}
    for i, p in ipairs(t.params) do
      params[i] = { type = rewrite(store, p.type, inside, on_var, memo), omittable = p.omittable }
    end
    local rest = t.rest
    local rets: mut {Alt} = {}
    for i, alt in ipairs(t.rets) do
      local items: mut {Type} = {}
      for k, item in ipairs(alt.items) do
        items[k] = rewrite(store, item, inside, on_var, memo)
      end
      local tail = alt.tail
      rets[i] = {
        items = items,
        tail = if tail ~= nil then rewrite(store, tail, inside, on_var, memo) else nil end,
      }
    end
    out = store:fn({
      tparams = tparams, params = params,
      rest = if rest ~= nil then rewrite(store, rest, inside, on_var, memo) else nil end,
      rets = rets,
    })
  else
    out = t
  end
  memo[key] = out
  return out
end

--- Returns `t` with each variable that reaches past its binders shifted `by` binders further out.
local function shift(store: Store, t: Type, by: integer): Type
  if by == 0 or t.open == 0 then
    return t
  end
  return rewrite(store, t, 0, function(v: Var, _: integer): Type
    return store:var(v.depth + by, v.index)
  end, {})
end

--- Returns `t`, written inside a declaration with type parameters, with each type parameter replaced by the matching
--- type in `args` from where the declaration is used.
local function instantiate(store: Store, t: Type, args: {Type}): Type
  if t.open == 0 then
    return t
  end
  return rewrite(store, t, 0, function(v: Var, level: integer): Type
    -- The body of a declaration names its own binder and no other.
    assert(v.depth == level, "relation: a declaration's body names a variable of no binder")
    local given = args[v.index + 1]
    if given == nil then
      return store.invalid
    end
    return shift(store, given, level)
  end, {})
end

--- Returns what `make` produces for `t` and `args`, or nil if a type it makes would nest deeper than the store
--- allows.
local function within<T>(make: function(Store, T, {Type}): T, store: Store, t: T, args: {Type}): T?
  local ok, made = pcall(make, store, t, args)
  if ok then return made end
  if tostring(made):find("types: a type nested deeper", 1, true) == nil then
    error(made, 0)
  end
  return nil
end

--- Returns the result of [`instantiate`], or nil if the type it makes would nest deeper than the store allows.
-- TODO: once the lowering checks the height that each listing chain adds, refuse any use of a declaration in
-- [`lang.declarations`] whose arguments would make a listing or an array part nest past the store's depth, and drop
-- this. Until then, such a listing or array part is dropped, and a pair that holds by it is refused.
local function instantiate_within(store: Store, t: Type, args: {Type}): Type?
  return within(instantiate, store, t, args)
end

--- Raises if the declaration of `n` has no body to read.
local function defined(n: Named)
  if n.decl.body == nil then
    error("relation: " .. n.decl.name .. " is not defined", 0)
  end
end

-- What a declaration lists --------------------------------------------------------------------

--- Returns every interface that the declaration of `n` lists after `is`, and every interface those extend, with the
--- arguments of `n` substituted.
local function closure_of(j: Relation.Judge, n: Named): Relation.Closure
  local held = j.closures[n.id]
  if held ~= nil then
    return held
  end
  local closure: Relation.Closure = { set = {}, list = {}, by_decl = {}, complete = true }
  local queue: mut {Named} = { n }
  -- The walk takes the uses it adds, which `ipairs` meets as they are appended.
  for _, x in ipairs(queue) do
    defined(x)
    local body = x.decl.body
    if body ~= nil then
      for _, super in ipairs(body.supers) do
        local listed: Type? = super
        if #x.args > 0 then
          listed = instantiate_within(j.store, super, x.args)
        end
        if listed == nil then
          closure.complete = false
        elseif (listed.tag == "named") and closure.set[listed.id] ~= true then
          if #closure.list >= MAX_LISTED then
            closure.complete = false
          else
            closure.set[listed.id] = true
            closure.list[#closure.list + 1] = listed
            local same: mut {Named} = closure.by_decl[listed.decl] or {}
            same[#same + 1] = listed
            closure.by_decl[listed.decl] = same
            queue[#queue + 1] = listed
          end
        end
      end
    end
  end
  j.closures[n.id] = closure
  return closure
end

--- Returns true if the interface `target` is in `closure`, or if `closure` has a use of `target`'s declaration whose
--- arguments match `target`'s except for `invalid` (a mistake already reported).
local function lists(closure: Relation.Closure, target: Named): boolean
  if closure.set[target.id] == true then
    return true
  end
  for _, listed in ipairs(closure.by_decl[target.decl] or {}) do
    local same = true
    for i, held in ipairs(listed.args) do
      local other = target.args[i]
      if held ~= other and held.tag ~= "invalid" and other ~= nil and other.tag ~= "invalid" then
        same = false
        break
      end
    end
    if same then
      return true
    end
  end
  return false
end

--- Returns the array part type of `n`'s declaration with the arguments of `n` substituted, or nil.
local function array_part_of(j: Relation.Judge, n: Named): Type?
  defined(n)
  local body = n.decl.body
  if body == nil then
    return nil
  end
  local part = body.array
  if part == nil then
    return nil
  end
  if #n.args > 0 then
    return instantiate_within(j.store, part, n.args)
  end
  return part
end

--- Returns the function type `f` with its own variables replaced by `args`. Variables of enclosing binders are
--- numbered one binder nearer because `f`'s binder is removed.
local function specialize(store: Store, f: Fn, args: {Type}): Fn
  local memo: mut {string: Type} = {}
  local function on_var(v: Var, level: integer): Type
    if v.depth == level then
      local given = args[v.index + 1]
      if given == nil then
        return store.invalid
      end
      return shift(store, given, level)
    end
    return store:var(v.depth - 1, v.index)
  end
  local function part(t: Type): Type
    return rewrite(store, t, 0, on_var, memo)
  end
  local params: mut {Types.Param} = {}
  for i, p in ipairs(f.params) do
    params[i] = { type = part(p.type), omittable = p.omittable }
  end
  local rest = f.rest
  local rets: mut {Alt} = {}
  for i, alt in ipairs(f.rets) do
    local items: mut {Type} = {}
    for k, item in ipairs(alt.items) do
      items[k] = part(item)
    end
    local tail = alt.tail
    rets[i] = {
      items = items,
      tail = if tail ~= nil then part(tail) else nil end,
    }
  end
  local made = store:fn({ tparams = {}, params = params, rest = if rest ~= nil then part(rest) else nil end, rets = rets })
  if not ((made.tag == "fn")) then
    error("relation: a function type is a function type")
  end
  return made
end

--- Returns the result of [`specialize`], or nil if the type it makes would nest deeper than the store allows.
local function specialize_within(store: Store, f: Fn, args: {Type}): Fn?
  return within(specialize, store, f, args)
end

-- The relation ---------------------------------------------------------------------------------

--- The rule of two types, which the rules of their parts call before it is written.
local record Rules
end

--- How declarations use their type parameters ([`Variance.args_below`]), defined below the relation.
local record Variance
end

--- Returns the memo that a pair may be kept in.
local function memo_of(j: Relation.Judge, a: Type, b: Type): mut {integer: boolean}
  if a.open == 0 and b.open == 0 then
    return j.closed
  end
  local top = j.scopes[#j.scopes]
  if top ~= nil then
    return top.memo
  end
  return j.free
end

--- Returns the bound of the type variable `v` under the binders entered, or nil if it has none.
local function bound_of(j: Relation.Judge, v: Var): Type?
  local scope = j.scopes[#j.scopes - v.depth]
  if scope == nil then
    return nil
  end
  local tparam = scope.tparams[v.index + 1]
  if tparam == nil then
    return nil
  end
  return tparam.bound
end

--- Returns the ids of the members of a union.
local function member_set(j: Relation.Judge, u: Union): {integer: boolean}
  local held = j.sets[u.id]
  if held ~= nil then
    return held
  end
  local set: mut {integer: boolean} = {}
  for _, m in ipairs(u.members) do
    set[m.id] = true
  end
  j.sets[u.id] = set
  return set
end

local function from_union(j: Relation.Judge, a: Union, b: Type, why: boolean): Relation.Refusal?
  for i, m in ipairs(a.members) do
    local r = Rules.rel(j, m, b, why)
    if r ~= nil then
      return through(why, "member", i, r)
    end
  end
  if a.nilable then
    local r = Rules.rel(j, j.nil_type, b, why)
    if r ~= nil then
      return through(why, "nil", nil, r)
    end
  end
  return nil
end

--- Returns true if each string of the enum `a` is a value of one of the enums in `among`. A string literal type is an
--- enum of its value alone, so `"circle" | "square"` holds `Kind` if `Kind` has those two values.
local function enum_within(a: Named, among: {Type}): boolean
  local body = a.decl.body
  if body == nil then
    return false
  end
  local held: mut {string: boolean} = {}
  for _, m in ipairs(among) do
    local other = if (m.tag == "named") and not m.value and m.decl.kind == "enum" then m.decl.body else nil end
    if other ~= nil then
      for _, v in ipairs(other.values) do
        held[v] = true
      end
    end
  end
  for _, v in ipairs(body.values) do
    if held[v] ~= true then
      return false
    end
  end
  return true
end

-- TODO: index the members of a target union by form once the type report shows a union of many arrays, maps or
-- functions in the tree. A type below none of n members, or below only the last member, is compared with each, and n
-- such types make n^2 comparisons. A member that is in the target union is found by its id, so a union checked
-- against a superset costs n.
local function into_union(j: Relation.Judge, a: Type, b: Union, why: boolean): Relation.Refusal?
  if a.tag == "nil" then
    if b.nilable then
      return nil
    end
    return leaf(j, why, "nil", a, b)
  end
  if member_set(j, b)[a.id] == true then
    return nil
  end
  for _, m in ipairs(b.members) do
    if Rules.rel(j, a, m, false) == nil then
      return nil
    end
  end
  if (a.tag == "named") and not a.value and a.decl.kind == "enum" and enum_within(a, b.members) then
    -- No member holds each string of the enum, and the members together do.
    return nil
  end
  if not why then
    return j.none
  end
  local alternatives: mut {Relation.Refusal} = {}
  for i, m in ipairs(b.members) do
    if i > MAX_ALTERNATIVES then
      break
    end
    local r = Rules.rel(j, a, m, true)
    if r ~= nil then
      alternatives[#alternatives + 1] = through(true, "target_alternative", i, r)
    end
  end
  return { code = "union_none", path = {}, sub = a, super = b, alternatives = alternatives }
end

--- Returns true if `t` is a recursive alias ([`Types.DeclKind`] `alias`), which is what it names and nothing else.
local function is_alias(t: Type): boolean
  return (t.tag == "named") and t.decl.kind == "alias"
end

--- Checks whether `a` is below `b` when one of them is a recursive alias. The alias is unfolded one level to the type
--- it names, and the pair is compared again. The comparison terminates because the other type is finite and an alias
--- body names its alias only inside an array or a map. Each unfolding steps into the other type's element or value,
--- making the other side one level smaller. Two cases that could loop are closed. Two aliases are not compared by
--- their bodies (a body mentioning its own alias would loop forever) and are unrelated, like two declarations. A type
--- that holds itself (such as a record whose array part is the record) does not get smaller, so a record, a class or
--- an interface is refused here before the alias is unfolded. The refusal names the alias as it was written.
local function from_alias(j: Relation.Judge, a: Type, b: Type, why: boolean): Relation.Refusal?
  local a_alias, b_alias = is_alias(a), is_alias(b)
  if a_alias and b_alias then
    return leaf(j, why, "nominal", a, b)
  end
  -- A record, a class or an interface is never an arm of an alias. A record with an array part is below `{T}`, but it
  -- may also have fields and methods (an encoder would meet a table with mixed keys), so only the arrays and maps an
  -- alias names stand for it. A record inferred for a literal of named items, or a record type in braces, has its
  -- fields and no others. It is below the read-only map of those fields as in [`from_named`], so
  -- `{ id = "x", usage = { n = 1 } }` is a [`Json.Value`].
  if b_alias and (a.tag == "named") and (a.decl.kind == "record" or a.decl.kind == "class" or a.decl.kind == "interface") and
      not (a.decl.kind == "record" and not a.value and (Types.inferred_record(a.decl) or Types.shape_record(a.decl))) then
    return leaf(j, why, "mismatch", a, b)
  end
  local ua, ub = Types.unfold(a), Types.unfold(b)
  if ua == a and ub == b then
    error("relation: " .. Types.display(if a_alias then a else b end) .. " is not defined", 0)
  end
  if a_alias and (b.tag == "union") and member_set(j, b)[a.id] == true then
    return nil
  end
  local r = Rules.rel(j, ua, ub, why)
  if r == nil or not why then
    return r
  end
  return {
    code = r.code, path = r.path, sub = if r.sub == ua then a else r.sub end, super = if r.super == ub then b else r.super end,
    index = r.index, alternatives = r.alternatives, lists = r.lists, field = r.field, has_name = r.has_name,
  }
end

local function from_atom(j: Relation.Judge, a: Atom, b: Type, why: boolean): Relation.Refusal?
  local tag = a.tag
  if tag == "nil" then
    return leaf(j, why, "nil", a, b)
  elseif tag == "integer" and b.tag == "number" then
    return nil
  elseif (tag == "true" or tag == "false") and b.tag == "boolean" then
    return nil
  elseif tag == "number" and b.tag == "integer" then
    return leaf(j, why, "number_for_integer", a, b)
  elseif tag == "Numeric" and b.tag == "number" then
    -- A parameter bounded by `Numeric` is `integer` or `number`, both below `number`.
    return nil
  end
  return leaf(j, why, "mismatch", a, b)
end

--- Returns `f` with `receiver` as the type of its first parameter.
local function with_receiver(store: Store, f: Fn, receiver: Type): Type
  local params: mut {Types.Param} = {}
  for i, p in ipairs(f.params) do
    params[i] = { type = if i == 1 then receiver else p.type end, omittable = p.omittable }
  end
  return store:fn({ tparams = f.tparams, params = params, rest = f.rest, rets = f.rets })
end

--- Returns the field type `t` with a function's receiver replaced by `self_type` if the receiver is in `receivers`.
local function with_receiver_of(store: Store, t: Type, receivers: {integer: boolean}, self_type: Type): Type
  -- An omittable function field is `function(...)?`: the receiver is the function's.
  local optional = (t.tag == "union") and t.nilable
  local callable: Type = t
  if optional then
    callable = store:non_nil(t)
  end
  local receiver: Types.Param? = nil
  if callable.tag == "fn" then
    receiver = callable.params[1]
  end
  if not ((callable.tag == "fn")) or receiver == nil then
    return t
  end
  -- A generic function's receiver is written under its own binder, one level deeper than the field. It is the
  -- interface if it names none of that binder's parameters and matches the interface one binder out.
  local written = receiver.type
  local here = self_type
  if #callable.tparams > 0 then
    local own = false
    written = rewrite(store, written, 0, function(v: Var, level: integer): Type
      if v.depth < level then
        return v
      elseif v.depth == level then
        own = true
        return v
      end
      return store:var(v.depth - 1, v.index)
    end, {})
    if own then
      return t
    end
    here = shift(store, self_type, 1)
  end
  if receivers[written.id] == true then
    local replaced = with_receiver(store, callable, here)
    if optional then
      return store:optional(replaced)
    end
    return replaced
  end
  return t
end

function Relation.shifted(store: Store, t: Type, by: integer): Type
  return shift(store, t, by)
end

function Relation.as_listed(store: Store, x: Named, field_type: Type, self_type: Type): Type?
  local instance: Type? = field_type
  if #x.args > 0 then
    instance = instantiate_within(store, field_type, x.args)
  end
  if instance == nil then
    return nil
  end
  return with_receiver_of(store, instance, { [x.id] = true }, self_type)
end

--- Returns true if a declaration `decl` that lists an interface declaring `f`, and leaves `f` out, has `f` from the
--- interface. An interface or a record has every such field. A class has every such field except a fixed function
--- field whose first parameter is the interface as listed (`listed` takes `self_type` first), which the class meets
--- with a method of its own. A field that takes another type first, or the interface with other arguments, is data
--- the class holds.
function Relation.brought_in(store: Store, decl: Types.Decl, f: Types.Field, listed: Type?, self_type: Type): boolean
  if decl.kind ~= "class" or f.mut == true or f.type.tag ~= "fn" or listed == nil or listed.tag ~= "fn" then
    return true
  end
  local first = listed.params[1]
  local here = if #listed.tparams > 0 then shift(store, self_type, 1) else self_type end
  return first == nil or first.type ~= here
end

--- A field or method that `n` has, with the arguments of `n` put in.
local record Supplied
  type: Type
  mut: boolean
  omittable: boolean
end

--- Returns the fields and methods named `name` from `n`'s declaration, plus the fields it has from the interfaces it
--- lists. For an interface, this includes every matching field from listed interfaces. For a record or class, it
--- includes only the fields the declaration leaves out.
local function supplied(j: Relation.Judge, n: Named, name: string): {Supplied}
  local out: mut {Supplied} = {}
  local body = n.decl.body
  if body == nil then
    return out
  end
  local function add(t: Type?, is_mut: boolean, omittable: boolean)
    if t ~= nil then
      out[#out + 1] = { type = t, mut = is_mut, omittable = omittable }
    end
  end
  local function own(t: Type): Type?
    if #n.args > 0 then
      return instantiate_within(j.store, t, n.args)
    end
    return t
  end
  for _, f in ipairs(body.fields) do
    if f.name == name then
      add(own(f.type), f.mut == true, f.omittable == true)
    end
  end
  for _, m in ipairs(body.methods) do
    if m.name == name then
      add(own(m.type), false, false)
    end
  end
  local kind = n.decl.kind
  if kind == "interface" or (#out == 0 and (kind == "record" or kind == "class")) then
    -- What the declaration leaves out it has from the interfaces it lists ([`Relation.brought_in`]).
    for _, x in ipairs(closure_of(j, n).list) do
      local xbody: Types.Body? = nil
      if (x.tag == "named") then
        xbody = x.decl.body
      end
      if (x.tag == "named") and xbody ~= nil then
        for _, f in ipairs(xbody.fields) do
          if f.name == name then
            local listed = Relation.as_listed(j.store, x, f.type, n)
            if kind == "interface" or Relation.brought_in(j.store, n.decl, f, listed, n) then
              add(listed, f.mut == true, f.omittable == true)
            end
          end
        end
      end
    end
  end
  return out
end

--- Returns a copy of `list`, which a refusal hands to code that may change it.
local function copy_of(list: {Type}): {Type}
  local out: mut {Type} = {}
  for i, t in ipairs(list) do
    out[i] = t
  end
  return out
end

--- Returns the interface `b` and the interfaces it lists (whose fields a type below `b` has), along with the set of
--- all their ids. A function field takes as its receiver the interface that declares it, or an interface that it
--- lists.
local function wanted_of(j: Relation.Judge, b: Named): {Named}, {integer: boolean}
  defined(b)
  local wanted: mut {Named} = { b }
  local receivers: mut {integer: boolean} = { [b.id] = true }
  for _, x in ipairs(closure_of(j, b).list) do
    if (x.tag == "named") then
      wanted[#wanted + 1] = x
      receivers[x.id] = true
    end
  end
  return wanted, receivers
end

--- Returns the fields that the declaration of `n` declares itself.
local function own_fields(n: Named): {Types.Field}
  local body = n.decl.body
  return if body ~= nil then body.fields else {} end
end

--- Checks whether a value of `sub` has every field of the interface `b` and of the interfaces `b` lists, matching how
--- they declare it. Each field must have the exact type (with a function field's receiver set to the type that has
--- it), the same `mut` flag and the same omittable flag. This is the same rule a listing with `is` is held to
--- ([`lang.declarations`]). `sub` is a record, class or interface, and `listed_by` is what `sub` lists. Returns nil
--- if `sub` conforms, or a refusal naming the first field it lacks.
local function conforms(j: Relation.Judge, sub: Named, b: Named, why: boolean, listed_by: {Type}): Relation.Refusal?
  local wanted, receivers = wanted_of(j, b)
  local bbody = b.decl.body
  if bbody ~= nil and bbody.array ~= nil then
    -- An interface with an array part, which only a store's caller can build (the grammar has none), is met only by a
    -- listing, which checks the part.
    return if why then { code = "not_listed", path = {}, sub = sub, super = b, lists = copy_of(listed_by) } else j.none end
  end
  for _, x in ipairs(wanted) do
    for _, f in ipairs(own_fields(x)) do
      local ok = false
      defined(sub)
      local listed = Relation.as_listed(j.store, x, f.type, sub)
      local expected = if listed ~= nil then with_receiver_of(j.store, listed, receivers, sub) else nil end
      local has = supplied(j, sub, f.name)
      for _, s in ipairs(has) do
        -- `invalid` stands for a mistake already reported, and for whatever type was meant.
        local same = expected ~= nil and (s.type == expected or s.type.tag == "invalid" or expected.tag == "invalid")
        if same and s.mut == (f.mut == true) and s.omittable == (f.omittable == true) then
          ok = true
          break
        end
      end
      if not ok then
        if not why then
          return j.none
        end
        return {
          code = "not_listed", path = {}, sub = sub, super = b, lists = copy_of(listed_by),
          field = { name = f.name, type = expected or f.type, mut = f.mut, omittable = f.omittable }, has_name = #has > 0,
        }
      end
    end
  end
  return nil
end

--- Returns, for the solver, each field of the interface `b` and of the interfaces `b` lists as pairs of the type `b`
--- declares and the type `a` has. Returns nil if `a` is not a record, class or interface, or if `a` lacks a field by
--- name.
local function field_pairs(j: Relation.Judge, b: Named, a: Named): {Type}?
  local kind = a.decl.kind
  if a.value or (kind ~= "record" and kind ~= "class" and kind ~= "interface" and kind ~= "userdata") then
    return nil
  end
  defined(a)
  local wanted, receivers = wanted_of(j, b)
  local out: mut {Type} = {}
  for _, x in ipairs(wanted) do
    for _, f in ipairs(own_fields(x)) do
      local listed = Relation.as_listed(j.store, x, f.type, a)
      local found = supplied(j, a, f.name)[1]
      if listed == nil or found == nil then
        -- A type that lacks a field conforms to no use of the interface: nothing is read from the rest.
        return nil
      end
      out[#out + 1] = with_receiver_of(j.store, listed, receivers, a)
      out[#out + 1] = found.type
    end
  end
  return out
end

--- Returns true if a test may show more of a value of `t` than its type says: which member of a union or an enum it
--- is, which class an interface holds, or the same for a fixed field of a record or class along a path through it.
local function testable(t: Type, seen: mut {integer: boolean}): boolean
  if t.tag == "union" or t.tag == "var" then
    return true
  elseif not (t.tag == "named") or t.value or seen[t.id] == true then
    return false
  end
  seen[t.id] = true
  local kind, body = t.decl.kind, t.decl.body
  if kind == "enum" or kind == "interface" then
    return true
  elseif body == nil or not (kind == "record" or kind == "class") then
    return false
  end
  for _, f in ipairs(body.fields) do
    if testable(f.type, seen) then
      return true
    end
  end
  return false
end

--- Checks whether `a` is below the record `b` (declared, inferred or in braces) as a literal would be. `a` is a
--- record inferred for a literal of named items ([`Types.inferred_record`]) or a record type in braces
--- ([`Types.shape`]). `a` must have every field of `b` that is not omittable or nilable, and no field that `b` lacks.
--- A field `b` declares `mut` must have the exact type declared in `b`, because a write through `b` would store a
--- value of that type. Any other field must be below `b`'s field type, and must not be `mut` in `a` if a test of it
--- narrows its type. Returns nil if `a` is below `b`, or a refusal naming the first field that differs.
local function shaped(j: Relation.Judge, a: Named, b: Named, why: boolean): Relation.Refusal?
  defined(b)
  local abody = assert(a.decl.body, "an inferred record is defined where it is made")
  local bbody = assert(b.decl.body, "`defined` holds a body")
  if b.decl.kind ~= "record" or bbody.array ~= nil or #bbody.methods > 0 then
    return leaf(j, why, "nominal", a, b)
  end
  local have: mut {string: Types.Field} = {}
  for _, f in ipairs(abody.fields) do
    have[f.name] = f
  end
  local wanted: mut {string: boolean} = {}
  local function refused(f: Types.Field, found: boolean): Relation.Refusal
    if not why then
      return j.none
    end
    return { code = "not_listed", path = {}, sub = a, super = b, lists = {}, field = f, has_name = found }
  end
  for _, f in ipairs(bbody.fields) do
    wanted[f.name] = true
    local s = supplied(j, b, f.name)[1]
    local mine = have[f.name]
    if s ~= nil then
      local field: Types.Field = { name = f.name, type = s.type, mut = s.mut, omittable = s.omittable }
      if mine == nil then
        -- A field written through `b` would be one the record does not know of, and a read of it as a map would miss.
        if s.mut or (not s.omittable and not (s.type.tag == "nil" or ((s.type.tag == "union") and s.type.nilable))) then
          return refused(field, false)
        end
      elseif s.mut then
        -- A write through `b` changes the field behind what the program knows of it through its own fixed field.
        if mine.type.tag ~= "invalid" and s.type.tag ~= "invalid" and (mine.mut ~= true or mine.type ~= s.type) then
          return refused(field, true)
        end
      elseif Rules.rel(j, if mine.omittable == true then j.store:optional(mine.type) else mine.type end,
          if s.omittable then j.store:optional(s.type) else s.type end, false) ~= nil then
        return refused(field, true)
      elseif mine.mut == true and testable(mine.type, {}) then
        -- A test of the fixed field holds across a call, and a write through the record's own name would undo it.
        if not why then
          return j.none
        end
        return { code = "mut_as_fixed", path = {}, sub = a, super = b, field = field, has_name = true }
      end
    end
  end
  for _, f in ipairs(abody.fields) do
    if wanted[f.name] ~= true then
      return leaf(j, why, "nominal", a, b)
    end
  end
  return nil
end

local function from_named(j: Relation.Judge, a: Named, b: Type, why: boolean): Relation.Refusal?
  local a_body = a.decl.body
  if a.value and (b.tag == "named") and not b.value and a_body ~= nil and a_body.schema ~= nil and
      b.decl.module == "cosmic.sqlite" and b.decl.name == "Schema" then
    -- A `local schema` used as a value is the value of [`Sqlite.schema`] of its DDL.
    return nil
  end
  if (b.tag == "named") and a.value ~= b.value then
    return leaf(j, why, "declaration_value", a, b)
  elseif a.value then
    -- The table of a declaration's functions lists no interface, is not an enum and has no array part.
    if not ((b.tag == "named")) then
      return leaf(j, why, "mismatch", a, b)
    end
  end
  if (b.tag == "named") then
    if a.decl == b.decl then
      if #a.args ~= #b.args then
        -- The count is not known until the declaration is defined.
        error("relation: " .. a.decl.name .. " is not defined", 0)
      end
      if a.value then
        -- The table of a declaration's functions is below itself alone.
        for i, held in ipairs(a.args) do
          local other = b.args[i]
          if held ~= other and held.tag ~= "invalid" and other ~= nil and other.tag ~= "invalid" then
            return through(why, "argument", i, leaf(j, why, "invariant_generic", held, other))
          end
        end
        return nil
      end
      return Variance.args_below(j, a.decl, a.args, b.args, why)
    end
    -- A record type in braces is below another record type in braces as a literal of its fields would be, and stays
    -- apart from a declared record, which is a type of its own.
    if not a.value and not b.value and b.decl.kind ~= "interface" and
        (Types.inferred_record(a.decl) or (Types.shape_record(a.decl) and Types.shape_record(b.decl))) then
      return shaped(j, a, b, why)
    end
    if not a.value and a.decl.kind == "enum" and b.decl.kind == "enum" then
      -- An enum is the set of its strings, and is below an enum that holds each of them: `"circle"` is below `Kind`.
      if enum_within(a, { b }) then
        return nil
      end
      return leaf(j, why, "nominal", a, b)
    end
    if b.decl.kind == "interface" then
      local closure = closure_of(j, a)
      if lists(closure, b) then
        return nil
      end
      -- A listed interface with different arguments is below `b` according to how the interface uses its parameters.
      for _, listed in ipairs(closure.by_decl[b.decl] or {}) do
        if Variance.args_below(j, b.decl, listed.args, b.args, false) == nil then
          return nil
        end
      end
      -- A type that lists no interface of `b`'s declaration conforms to `b` by having `b`'s fields.
      local kind = a.decl.kind
      if kind ~= "record" and kind ~= "class" and kind ~= "interface" and kind ~= "userdata" then
        return if why then { code = "not_listed", path = {}, sub = a, super = b, lists = copy_of(closure.list) } else j.none end
      end
      return conforms(j, a, b, why, closure.list)
    end
    if not a.value and not b.value and a_body ~= nil and a_body.schema ~= nil and lists(closure_of(j, a), b) then
      -- A handle of a `local schema` is a handle of [`cosmic.sqlite`], whose class it lists.
      return nil
    end
    return leaf(j, why, "nominal", a, b)
  elseif b.tag == "string" and a.decl.kind == "enum" then
    return nil
  elseif (b.tag == "integer" or b.tag == "number") and a.decl.kind == "integer_enum" then
    return nil
  elseif (b.tag == "array") then
    local part = array_part_of(j, a)
    if part == nil then
      return leaf(j, why, "mismatch", a, b)
    end
    if b.mut then
      -- A `mut` array part is a `mut {T}` only for its exact element type, like a `mut` array.
      local body = a.decl.body
      if body == nil or body.array_mut ~= true then
        return leaf(j, why, "view_as_mut", a, b)
      end
      if part ~= b.element and part.tag ~= "invalid" and b.element.tag ~= "invalid" then
        return through(why, "array_part", nil, leaf(j, why, "invariant_mut", part, b.element))
      end
      return nil
    end
    local r = Rules.rel(j, part, b.element, why)
    if r ~= nil then
      return through(why, "array_part", nil, r)
    end
    return nil
  elseif (b.tag == "map") and not a.value and (Types.inferred_record(a.decl) or Types.shape_record(a.decl)) then
    -- A record inferred for a literal of named items, or a record in braces, is a read-only map from strings to a
    -- type that each field is below. A write through the map would add a key or change a field's type.
    if b.mut then
      return leaf(j, why, "view_as_mut", a, b)
    end
    if b.key ~= j.store.string then
      local r = if (b.key.tag == "var") then Rules.rel(j, j.store.string, b.key, why) else leaf(j, why, "record_as_map", a, b) end
      if r ~= nil then
        return through(why, "key", nil, r)
      end
    end
    for _, f in ipairs(assert(a.decl.body, "an inferred record or a shape is defined where it is made").fields) do
      -- A field that may be nil is like a key that may be missing. Reading the map treats both the same.
      local held = f.type
      if (held.tag == "union") and held.nilable then
        held = j.store:non_nil(held)
      end
      local r = Rules.rel(j, held, b.value, why)
      if r ~= nil then
        return through(why, "value", nil, r)
      end
    end
    return nil
  elseif (b.tag == "map") then
    return leaf(j, why, "record_as_map", a, b)
  end
  return leaf(j, why, "mismatch", a, b)
end

local function from_array(j: Relation.Judge, a: Array, b: Type, why: boolean): Relation.Refusal?
  if not ((b.tag == "array")) then
    return leaf(j, why, "mismatch", a, b)
  end
  if b.mut then
    if not a.mut then
      return leaf(j, why, "view_as_mut", a, b)
    end
    if a.element ~= b.element and a.element.tag ~= "invalid" and b.element.tag ~= "invalid" then
      return through(why, "element", nil, leaf(j, why, "invariant_mut", a.element, b.element))
    end
    return nil
  end
  local r = Rules.rel(j, a.element, b.element, why)
  if r ~= nil then
    return through(why, "element", nil, r)
  end
  return nil
end

local function from_map(j: Relation.Judge, a: Map, b: Type, why: boolean): Relation.Refusal?
  if (b.tag == "named") then
    return leaf(j, why, "map_as_record", a, b)
  elseif not ((b.tag == "map")) then
    return leaf(j, why, "mismatch", a, b)
  end
  if b.mut and not a.mut then
    return leaf(j, why, "view_as_mut", a, b)
  end
  if a.key ~= b.key and a.key.tag ~= "invalid" and b.key.tag ~= "invalid" then
    return through(why, "key", nil, leaf(j, why, if b.mut then "invariant_mut" else "invariant_key" end, a.key, b.key))
  end
  if b.mut then
    if a.value ~= b.value and a.value.tag ~= "invalid" and b.value.tag ~= "invalid" then
      return through(why, "value", nil, leaf(j, why, "invariant_mut", a.value, b.value))
    end
    return nil
  end
  local r = Rules.rel(j, a.value, b.value, why)
  if r ~= nil then
    return through(why, "value", nil, r)
  end
  return nil
end

--- Returns the type of parameter `i` of `f`, whether a call may omit it, and whether it is the rest parameter, which
--- stands at every position past the last parameter. Returns nil if `f` takes no parameter at `i`.
local function slot(f: Fn, i: integer): Type?, boolean, boolean
  local p = f.params[i]
  if p ~= nil then
    return p.type, p.omittable == true, false
  end
  local rest = f.rest
  if rest ~= nil then
    return rest, true, true
  end
  return nil, false, false
end

--- Returns the refusal for parameter `i` when `f` and `g` disagree on whether an argument may be given.
local function arity(j: Relation.Judge, why: boolean, f: Fn, g: Fn, i: integer): Relation.Refusal
  local r = leaf(j, why, "arity", f, g)
  if why then
    r.index = i
  end
  return r
end

--- Returns nil if a parameter of type `takes` accepts a value of type `passed`, or a refusal otherwise. A parameter
--- of type `any` accepts every value, as it does in a call ([`Relation.Judge.accepts`]).
local function parameter_takes(j: Relation.Judge, passed: Type, takes: Type, why: boolean): Relation.Refusal?
  if takes.tag == "any" then return nil end
  return Rules.rel(j, passed, takes, why)
end

--- Returns nil if `f` accepts every argument list that callers of `g` pass, parameter by parameter, or a refusal
--- otherwise.
---
--- With `drop`, `f` may take fewer parameters than `g` passes, because Lua drops arguments past the last parameter
--- and `f` never reads them. Only trailing parameters are dropped. The kept parameters are compared here, and the
--- rest parameter of `g` is held below. Dropping is allowed only for a function whose own parameter list is known
--- (see [`Relation.subtype_known`]).
local function parameters_below(j: Relation.Judge, f: Fn, g: Fn, why: boolean, drop?: boolean): Relation.Refusal?
  local widest = math.max(#f.params, #g.params)
  for i = 1, widest do
    local gt, g_may_omit, g_is_rest = slot(g, i)
    local ft, f_may_omit = slot(f, i)
    if gt ~= nil then
      if ft == nil and drop ~= true then
        return arity(j, why, f, g, i)
      end
      if ft ~= nil then
        if g_may_omit and not f_may_omit then
          return arity(j, why, f, g, i)
        end
        local r = parameter_takes(j, gt, ft, why)
        if r ~= nil then
          if g_is_rest then
            return through(why, "rest", i, r)
          end
          return through(why, "parameter", i, r)
        end
      end
    elseif not f_may_omit then
      return arity(j, why, f, g, i)
    end
  end
  local g_rest = g.rest
  if g_rest ~= nil then
    local f_rest = f.rest
    if f_rest == nil then
      return arity(j, why, f, g, widest + 1)
    end
    local r = parameter_takes(j, g_rest, f_rest, why)
    if r ~= nil then
      return through(why, "rest", widest + 1, r)
    end
  end
  return nil
end

--- Returns nil if alternative `fa` of `f` is below alternative `ga` of `g`, or a refusal otherwise. Each value in
--- `fa` must be below the matching value in `ga`, and `fa` must have the same number of values if `ga` has no tail. A
--- tail (`T...`) is any number of values, so a value past the items of `ga` is matched with the tail, and `fa` may
--- have no tail of its own.
local function alternative_below(
    j: Relation.Judge, f: Fn, g: Fn, fa: Alt, ga: Alt, why: boolean
): Relation.Refusal?
  if #fa.items < #ga.items or (ga.tail == nil and (#fa.items > #ga.items or fa.tail ~= nil)) then
    return leaf(j, why, "return_length", f, g)
  end
  for k, item in ipairs(fa.items) do
    local other = ga.items[k] or ga.tail
    if other == nil then
      return leaf(j, why, "return_length", f, g)
    end
    local r = Rules.rel(j, item, other, why)
    if r ~= nil then
      return through(why, "item", k, r)
    end
  end
  local f_tail, g_tail = fa.tail, ga.tail
  if f_tail ~= nil and g_tail ~= nil then
    local r = Rules.rel(j, f_tail, g_tail, why)
    if r ~= nil then
      return through(why, "tail", nil, r)
    end
  end
  return nil
end

-- TODO: index the target function's alternatives by their first item once a declaration with many alternatives
-- appears in the tree. An alternative below none of the n target alternatives, or only the last, is compared with
-- each. The tree's functions have two or three.
local function returns_below(j: Relation.Judge, f: Fn, g: Fn, why: boolean): Relation.Refusal?
  for i, fa in ipairs(f.rets) do
    local matched = false
    for _, ga in ipairs(g.rets) do
      if alternative_below(j, f, g, fa, ga, false) == nil then
        matched = true
        break
      end
    end
    if not matched then
      if not why then
        return j.none
      end
      if #g.rets == 0 then
        return through(true, "alternative", i, leaf(j, true, "may_return", f, g))
      end
      if #g.rets == 1 then
        local r = alternative_below(j, f, g, fa, g.rets[1], true)
        if r ~= nil then
          return through(true, "alternative", i, r)
        end
      end
      local alternatives: mut {Relation.Refusal} = {}
      for k, ga in ipairs(g.rets) do
        if k > MAX_ALTERNATIVES then
          break
        end
        local r = alternative_below(j, f, g, fa, ga, true)
        if r ~= nil then
          alternatives[#alternatives + 1] = through(true, "target_alternative", k, r)
        end
      end
      return through(true, "alternative", i, {
        code = "return_unmatched", path = {}, sub = f, super = g, alternatives = alternatives,
      })
    end
  end
  return nil
end

--- Returns the hooks that [`lang.generics`] uses to read the judge's declarations.
local function hooks_of(j: Relation.Judge): Generics.Hooks
  return {
    below = function(a: Type, b: Type): boolean
      return Rules.rel(j, a, b, false) == nil
    end,
    listed = function(n: Named): {Type}
      return closure_of(j, n).list
    end,
    array_part = function(n: Named): Type?
      return array_part_of(j, n)
    end,
    array_part_mut = function(n: Named): boolean
      local body = n.decl.body
      return body ~= nil and body.array_mut == true
    end,
    fields = function(pattern: Named, actual: Named): {Type}?
      return field_pairs(j, pattern, actual)
    end,
  }
end

--- Returns a refusal if a `for` loop over `g` would give the function `f` behind it a value that `f` does not accept,
--- or nil otherwise. The loop passes the first value of each iteration back as the second argument and holds it to
--- the parameters that `g` shows ([`lang.check`]). `f` may have an optional second parameter that `g` omits. If `g`'s
--- first parameter does not accept nil, this returns nil, because a loop must name a state for `g` and the checker
--- refuses that loop.
local function loop_fills(j: Relation.Judge, f: Fn, g: Fn, why: boolean): Relation.Refusal?
  local taken = slot(f, 2)
  if taken == nil or taken.tag == "any" or slot(g, 2) ~= nil then return nil end
  local state, omittable = slot(g, 1)
  if state ~= nil and not omittable and Rules.rel(j, j.store:atom("nil"), state, false) ~= nil then
    return nil
  end
  for _, alt in ipairs(f.rets) do
    local first = alt.items[1] or alt.tail
    if first ~= nil and first.tag ~= "nil" then
      if Rules.rel(j, j.store:non_nil(first), taken, false) ~= nil then
        return leaf(j, why, "loop_fills", f, g)
      end
    end
  end
  return nil
end

--- Returns nil if the generic function `a` can be instantiated below the function type `b`, or a refusal otherwise.
--- Type parameters of `a` are solved from the corresponding parameters of `b` (the value `b` passes is what `a`
--- takes), or else from the values `b` returns, and each must meet its bound.
local function from_generic(j: Relation.Judge, a: Fn, b: Fn, why: boolean): Relation.Refusal?
  local solver = Generics.new(j.store, a, hooks_of(j))
  for i, p in ipairs(a.params) do
    local wanted = b.params[i]
    local given = if wanted ~= nil then wanted.type else b.rest end
    if given ~= nil then
      Generics.match(solver, p.type, given, "into", i)
    end
  end
  local a_rest, b_rest = a.rest, b.rest
  if a_rest ~= nil and b_rest ~= nil then
    Generics.match(solver, a_rest, b_rest, "into", 0)
  end
  if #a.rets == 1 and #b.rets == 1 then
    local ours, theirs = a.rets[1], b.rets[1]
    for k, item in ipairs(ours.items) do
      local wanted = theirs.items[k]
      if wanted ~= nil then
        Generics.match(solver, item, wanted, "from", 0)
      end
    end
    local ours_tail, theirs_tail = ours.tail, theirs.tail
    if ours_tail ~= nil and theirs_tail ~= nil then
      Generics.match(solver, ours_tail, theirs_tail, "from", 0)
    end
  end
  -- Collect the type parameters named in `a`'s results. If one is unsolved, refuse: as `never` it would drop its
  -- alternative from the store, and a body that casts (`v as T`) or a declared generic returns a value that `never`
  -- does not stand for.
  local answered: mut {integer: boolean} = {}
  for _, alt in ipairs(a.rets) do
    local parts: mut {Type} = {}
    for _, item in ipairs(alt.items) do
      parts[#parts + 1] = item
    end
    local tail = alt.tail
    if tail ~= nil then parts[#parts + 1] = tail end
    for _, part in ipairs(parts) do
      for index in pairs(Generics.names(part)) do
        answered[index] = true
      end
    end
  end
  local args: mut {Type} = {}
  for i = 1, #a.tparams do
    -- An unsolved type parameter not named in any result becomes `never`. The instance is still compared below, so
    -- this choice only admits what an instance shows.
    local solved = Generics.value(solver, i)
    if solved == nil then
      if answered[i] == true then
        return leaf(j, why, "generic_function", a, b)
      end
      solved = j.store.never
    end
    args[i] = solved
  end
  if #solver.conflicts > 0 then
    return leaf(j, why, "generic_function", a, b)
  end
  for i, tp in ipairs(a.tparams) do
    local solved = args[i]
    if solved == nil then
      return leaf(j, why, "generic_function", a, b)
    end
    local bound = tp.bound
    if bound ~= nil then
      if Rules.rel(j, solved, bound, false) ~= nil then
        return leaf(j, why, "generic_function", a, b)
      end
    end
  end
  local instance = specialize_within(j.store, a, args)
  if instance == nil then
    return leaf(j, why, "generic_function", a, b)
  end
  local r = parameters_below(j, instance, b, why)
  if r ~= nil then
    return r
  end
  return returns_below(j, instance, b, why) or loop_fills(j, instance, b, why)
end

local function from_fn(j: Relation.Judge, a: Fn, b: Type, why: boolean): Relation.Refusal?
  if not ((b.tag == "fn")) then
    return leaf(j, why, "mismatch", a, b)
  end
  if #b.tparams > 0 then
    return leaf(j, why, "generic_function", a, b)
  elseif #a.tparams > 0 then
    return from_generic(j, a, b, why)
  end
  local r = parameters_below(j, a, b, why)
  if r ~= nil then
    return r
  end
  return returns_below(j, a, b, why) or loop_fills(j, a, b, why)
end

--- Returns nil if type variable `a`'s bound is below `b`, or a refusal otherwise.
local function from_var(j: Relation.Judge, a: Var, b: Type, why: boolean): Relation.Refusal?
  local bound = bound_of(j, a)
  if bound == nil or (b.tag == "var") then
    return leaf(j, why, "variable", a, b)
  end
  local r = Rules.rel(j, bound, b, why)
  return if r ~= nil then through(why, "bound", nil, r) else nil end
end

--- Returns nil if `a` is below the built-in bound `b`, or a refusal otherwise.
---
--- - `Numeric` holds `integer` and `number`, for which `+`, `-`, `*`, `%`, `//` and unary `-` produce the type of
---   their operands. An integer enum is not `Numeric`, because the sum of two members is not a member.
--- - `Ordered` holds a type whose values are all numbers or all strings, so `<` on two of its values never raises. A
---   union of a number and a string is not `Ordered`, while a class that declares `__lt` and `__le` is `Ordered`.
---   `Numeric` is below `Ordered`.
--- - `Key` holds the types that can key a map ([`Types.keys_a_map`]), including interfaces.
--- - `Some` holds every type that is never nil ([`Types.present`]), and every other built-in bound.
---
--- A type variable is below a bound if its own bound is below that bound.
local function into_builtin(j: Relation.Judge, a: Type, b: Type, why: boolean): Relation.Refusal?
  if (a.tag == "var") then
    return from_var(j, a, b, why)
  elseif a.tag == "Numeric" and b.tag == "Ordered" then
    return nil
  elseif b.tag == "Numeric" then
    if a.tag == "integer" or a.tag == "number" then
      return nil
    end
  elseif b.tag == "Key" then
    if Types.keys_a_map(a) then
      return nil
    end
  elseif b.tag == "Some" then
    -- Every bound holds only types that are never nil, so a bounded type variable is below `Some` too ([`from_var`]).
    if Types.present(a) or Types.builtin_bound(a) then
      return nil
    end
  elseif Types.declares_method(a, "__lt") and Types.declares_method(a, "__le") then
    -- A class that declares `__lt` and `__le` compares two of its values with each of `<`, `<=`, `>` and `>=`.
    return nil
  elseif not Types.builtin_bound(a) and
      (Rules.rel(j, a, j.store.number, false) == nil or Rules.rel(j, a, j.store.string, false) == nil) then
    return nil
  end
  return leaf(j, why, "mismatch", a, b)
end

--- Returns true if every value of type `t` is a Lua table. Interfaces return false, because a userdata may be a value
--- of an interface.
local function is_table(t: Type): boolean
  if t.tag == "named" then
    return t.value or t.decl.kind == "record" or t.decl.kind == "class"
  end
  return t.tag == "array" or t.tag == "map"
end

--- Returns nil if `a` is below `b`, or a refusal otherwise, when `a` and `b` are different types, neither is
--- `invalid`, `a` is not `never`, and the result is not yet known.
local function rule(j: Relation.Judge, a: Type, b: Type, why: boolean): Relation.Refusal?
  if b.tag == "never" then
    return leaf(j, why, "never_target", a, b)
  elseif a.tag == "any" then
    return leaf(j, why, "any_source", a, b)
  elseif b.tag == "any" then
    return leaf(j, why, "any_sink", a, b)
  elseif is_table(a) and Types.any_table(b) then
    return nil
  elseif Types.builtin_bound(b) and not is_alias(a) then
    return into_builtin(j, a, b, why)
  elseif (a.tag == "union") then
    return from_union(j, a, b, why)
  elseif is_alias(a) or is_alias(b) then
    return from_alias(j, a, b, why)
  elseif (b.tag == "union") then
    return into_union(j, a, b, why)
  elseif (b.tag == "var") and not ((a.tag == "var")) and a.tag ~= "nil" then
    return leaf(j, why, "variable", a, b)
  elseif (a.tag == "named") then
    return from_named(j, a, b, why)
  elseif (a.tag == "array") then
    return from_array(j, a, b, why)
  elseif (a.tag == "map") then
    return from_map(j, a, b, why)
  elseif (a.tag == "fn") then
    return from_fn(j, a, b, why)
  elseif (a.tag == "var") then
    return from_var(j, a, b, why)
  end
  return from_atom(j, a, b, why)
end

function Rules.rel(j: Relation.Judge, a: Type, b: Type, why: boolean): Relation.Refusal?
  if a == b then
    return nil
  end
  local ta = a.tag
  if ta == "never" or ta == "invalid" or b.tag == "invalid" then
    return nil
  end
  local memo = memo_of(j, a, b)
  local key = (a.id << 32) | b.id
  local known = memo[key]
  if known == true then
    return nil
  elseif known == false and not why then
    return j.none
  end
  if why then
    local explained = j.explained[key]
    if explained ~= nil then
      return explained
    end
  end
  local r = rule(j, a, b, why)
  memo[key] = r == nil
  if why and r ~= nil then
    j.explained[key] = r
  end
  return r
end

-- Variance -----------------------------------------------------------------------------------

--- Bit flags for how a declaration uses a type parameter. `COVARIANT` is set when a value of that type is read out (a
--- field that is not `mut`, a return, an element of a view). `CONTRAVARIANT` is set when a value is passed in (a
--- parameter). Both bits are set when a value is written and read (a `mut` field, the element of a `mut` collection,
--- a map's key). Neither bit is set when the type parameter is unused.
local COVARIANT <const> = 1
local CONTRAVARIANT <const> = 2
local INVARIANT <const> = 3

--- Returns the combined variance of a parameter used as `inner` inside a type that is used as `outer`.
local function compose(outer: integer, inner: integer): integer
  if inner == 0 or outer == 0 then
    return 0
  elseif inner == INVARIANT or outer == INVARIANT then
    return INVARIANT
  elseif inner == COVARIANT then
    return outer
  end
  return if outer == COVARIANT then CONTRAVARIANT else COVARIANT end
end

--- Adds to `uses` how `t` uses each type parameter of `self_decl`, given that `t` stands in a position with variance
--- `at`. `level` is the number of enclosing generic function binders. `current` holds the variances computed for
--- `self_decl` so far. When `receiver` is true, `t` is a method type. If its first parameter is `self_decl` with its
--- own type parameters, that parameter is the receiver and does not contribute to their variance.
function Variance.uses_in(j: Relation.Judge, t: Type, at: integer, level: integer, uses: mut {integer: integer}, self_decl: Types.Decl,
                          current: {integer: integer}, receiver?: boolean)
  if at == 0 or t.open <= level then
    return
  end
  if (t.tag == "var") then
    if t.depth == level then
      uses[t.index + 1] = (uses[t.index + 1] or 0) | at
    end
  elseif (t.tag == "named") then
    local given = if t.decl == self_decl then current else Variance.of(j, t.decl) end
    for i, each in ipairs(t.args) do
      Variance.uses_in(j, each, compose(at, if t.value then INVARIANT else (given[i] or INVARIANT) end), level, uses, self_decl,
        current)
    end
  elseif (t.tag == "array") then
    Variance.uses_in(j, t.element, if t.mut then INVARIANT else at end, level, uses, self_decl, current)
  elseif (t.tag == "map") then
    Variance.uses_in(j, t.key, INVARIANT, level, uses, self_decl, current)
    Variance.uses_in(j, t.value, if t.mut then INVARIANT else at end, level, uses, self_decl, current)
  elseif (t.tag == "union") then
    for _, m in ipairs(t.members) do
      Variance.uses_in(j, m, at, level, uses, self_decl, current)
    end
  elseif (t.tag == "fn") then
    local inside = level + (if #t.tparams > 0 then 1 else 0 end)
    local passed = compose(at, CONTRAVARIANT)
    for _, tp in ipairs(t.tparams) do
      local bound = tp.bound
      if bound ~= nil then
        Variance.uses_in(j, bound, INVARIANT, inside, uses, self_decl, current)
      end
    end
    for k, p in ipairs(t.params) do
      local own = false
      local pt = p.type
      if k == 1 and receiver == true and (pt.tag == "named") and pt.decl == self_decl and not pt.value then
        own = true
        for i, each in ipairs(pt.args) do
          own = own and (each.tag == "var") and each.depth == inside and each.index == i - 1
        end
      end
      if not own then
        Variance.uses_in(j, pt, passed, inside, uses, self_decl, current)
      end
    end
    local rest = t.rest
    if rest ~= nil then
      Variance.uses_in(j, rest, passed, inside, uses, self_decl, current)
    end
    for _, alt in ipairs(t.rets) do
      for _, item in ipairs(alt.items) do
        Variance.uses_in(j, item, at, inside, uses, self_decl, current)
      end
      local tail = alt.tail
      if tail ~= nil then
        Variance.uses_in(j, tail, at, inside, uses, self_decl, current)
      end
    end
  end
end

--- Returns how `decl` uses each of its type parameters across its fields, array part, methods (excluding their
--- receiver), listed interfaces, and alias type. Starting from unused, this iterates to a fixed point for a
--- declaration that references itself. If `decl` references another declaration whose variance is currently being
--- computed, it treats that declaration's parameters as invariant.
function Variance.of(j: Relation.Judge, decl: Types.Decl): {integer: integer}
  local known = j.variances[decl]
  if known ~= nil then
    return known
  end
  local body = decl.body
  if body == nil then
    -- A declaration not yet defined is treated as invariant, because comparing uses of it with the same arguments
    -- needs no body.
    return {}
  end
  local open: mut {integer: integer} = {}
  for i = 1, #body.tparams do
    open[i] = INVARIANT
  end
  -- While `decl` is being computed, any other declaration that references `decl` treats `decl`'s parameters as
  -- invariant.
  j.variances[decl] = open
  local current: mut {integer: integer} = {}
  for i = 1, #body.tparams do
    current[i] = 0
  end
  while true do
    local uses: mut {integer: integer} = {}
    for i = 1, #body.tparams do
      uses[i] = 0
    end
    for _, f in ipairs(body.fields) do
      -- A function field may be called with any value as its first argument (`b.f(other)`), so its first parameter
      -- counts even if it is the declaring type.
      Variance.uses_in(j, f.type, if f.mut == true then INVARIANT else COVARIANT end, 0, uses, decl, current)
    end
    local array = body.array
    if array ~= nil then
      Variance.uses_in(j, array, if body.array_mut == true then INVARIANT else COVARIANT end, 0, uses, decl, current)
    end
    for _, s in ipairs(body.supers) do
      Variance.uses_in(j, s, COVARIANT, 0, uses, decl, current)
    end
    local alias = body.alias
    if alias ~= nil then
      Variance.uses_in(j, alias, COVARIANT, 0, uses, decl, current)
    end
    for _, m in ipairs(body.methods) do
      Variance.uses_in(j, m.type, COVARIANT, 0, uses, decl, current, true)
    end
    local same = true
    for i = 1, #body.tparams do
      same = same and uses[i] == current[i]
    end
    current = uses
    if same then
      break
    end
  end
  -- An unused type parameter is invariant, because a tag (`Tagged<Meters>`) distinguishes types by its name alone.
  for i = 1, #body.tparams do
    if current[i] == 0 then
      current[i] = INVARIANT
    end
  end
  j.variances[decl] = current
  return current
end

--- Returns nil if the type arguments `held` are below `other` for `decl`, or a refusal otherwise. Each pair of
--- arguments is compared according to how `decl` uses its parameter:
---
--- - unused: either direction holds
--- - read out (covariant): `held` must be below `other`
--- - passed in (contravariant): `held` must be above `other`
--- - both (invariant): the two types must be the same
function Variance.args_below(j: Relation.Judge, decl: Types.Decl, held: {Type}, other: {Type}, why: boolean): Relation.Refusal?
  local uses = Variance.of(j, decl)
  for i, x in ipairs(held) do
    local y = other[i]
    if y ~= nil and x ~= y and x.tag ~= "invalid" and y.tag ~= "invalid" then
      local use = uses[i] or INVARIANT
      local r: Relation.Refusal? = nil
      local step: Relation.StepKind = "argument"
      if use == COVARIANT then
        r = Rules.rel(j, x, y, why)
      elseif use == CONTRAVARIANT then
        r, step = Rules.rel(j, y, x, why), "argument_in"
      elseif use == INVARIANT then
        r = leaf(j, why, "invariant_generic", x, y)
      end
      if r ~= nil then
        return through(why, step, i, r)
      end
    end
  end
  return nil
end

-- The judge ---------------------------------------------------------------------------------------

local function owned(j: Relation.Judge, t: Type)
  if j.store.transactions > 0 then
    error("relation: a decode is open", 3)
  end
  if not Types.holds(j.store.owner, t.owner) then
    error("relation: a type of another store", 3)
  end
end

--- Returns true if function `a` is below function `b` with trailing parameters dropped.
local function known_below(j: Relation.Judge, a: Type, b: Type): boolean
  if a.tag ~= "fn" or #a.tparams > 0 then
    return false
  end
  local targets: {Type} = { b }
  if b.tag == "union" then
    targets = b.members
  end
  for _, m in ipairs(targets) do
    if m.tag == "fn" and #m.tparams == 0 and parameters_below(j, a, m, false, true) == nil and
        loop_fills(j, a, m, false) == nil and returns_below(j, a, m, false) == nil then
      return true
    end
  end
  return false
end

--- Returns true if `a` is below `b`, where `a` is a function whose own parameter list is known (a function literal or
--- a declared function that is never assigned). Such a function may take fewer trailing parameters than `b` (or a
--- member of union `b`) passes, and only at this top level.
---
--- A function-typed variable, field, parameter or return has its declared type, which may omit parameters that the
--- underlying value takes, so it never drops a parameter. `function(x?: integer)` is below `function()`. If
--- `function()` were also below `function(x: string)`, a caller could put a string in `x`.
function Relation.subtype_known(self: Relation.Judge, a: Type, b: Type): boolean
  owned(self, a)
  owned(self, b)
  return Rules.rel(self, a, b, false) == nil or known_below(self, a, b)
end

--- Returns nil if [`Relation.subtype_known`] holds, or the refusal from the strict relation otherwise.
function Relation.refuse_known(self: Relation.Judge, a: Type, b: Type): Relation.Refusal?
  owned(self, a)
  owned(self, b)
  local r = self:refuse(a, b)
  if r ~= nil and known_below(self, a, b) then
    return nil
  end
  return r
end

function Relation.field_pairs(self: Relation.Judge, pattern: Named, actual: Named): {Type}?
  owned(self, pattern)
  owned(self, actual)
  return field_pairs(self, pattern, actual)
end

function Relation.instantiate(store: Store, t: Type, args: {Type}): Type?
  for _, a in ipairs(args) do
    if not Types.holds(store.owner, a.owner) then
      error("relation: a type of another store", 2)
    end
  end
  if not Types.holds(store.owner, t.owner) then
    error("relation: a type of another store", 2)
  end
  return instantiate_within(store, t, args)
end

function Relation.specialize(store: Store, f: Fn, args: {Type}): Fn?
  for _, a in ipairs(args) do
    if not Types.holds(store.owner, a.owner) then
      error("relation: a type of another store", 2)
    end
  end
  return specialize_within(store, f, args)
end

function Relation.binder(decl: Types.Decl): {Types.TParam}
  local out: mut {Types.TParam} = {}
  local body = decl.body
  if body == nil then
    error("relation: " .. decl.name .. " is not defined", 0)
  end
  for i, tp in ipairs(body.tparams) do
    local bound = tp.bound
    if bound ~= nil then
      if not Types.holds(decl.owner, bound.owner) then
        error("relation: a type of another store", 2)
      end
    end
    out[i] = { bound = bound }
  end
  return out
end

function Relation.trace(r: Relation.Refusal): string
  local parts: mut {string} = {}
  for _, step in ipairs(r.path) do
    local index = step.index
    parts[#parts + 1] = if index ~= nil then step.kind .. " " .. tostring(index) else step.kind end
  end
  local where = if #parts > 0 then table.concat(parts, " > ") else "here" end
  return r.code .. " at " .. where .. ": " .. Types.display(r.sub) .. " is not below " .. Types.display(r.super)
end

--- The Judge that [`Relation.new`] makes.
local class Made is Relation.Judge
  function subtype(self, a: Type, b: Type): boolean
    owned(self, a)
    owned(self, b)
    return Rules.rel(self, a, b, false) == nil
  end

  function refuse(self, a: Type, b: Type): Relation.Refusal?
    owned(self, a)
    owned(self, b)
    self.explained = {}
    local r = Rules.rel(self, a, b, true)
    self.explained = {}
    return r
  end

  function accepts(self, argument: Type, param: Type): boolean
    owned(self, argument)
    owned(self, param)
    return param.tag == "any" or Rules.rel(self, argument, param, false) == nil
  end

  function refuse_argument(self, argument: Type, param: Type): Relation.Refusal?
    if param.tag == "any" then
      owned(self, argument)
      owned(self, param)
      return nil
    end
    return self:refuse(argument, param)
  end

  function listed(self, n: Named): Relation.Listing
    owned(self, n)
    local closure = closure_of(self, n)
    local copied: mut {Type} = {}
    for i, listed in ipairs(closure.list) do
      copied[i] = listed
    end
    return { types = copied, complete = closure.complete }
  end

  function enter(self, tparams: {Types.TParam})
    local copied: mut {Types.TParam} = {}
    for i, tp in ipairs(tparams) do
      local bound = tp.bound
      if bound ~= nil then
        owned(self, bound)
        -- The bound is read as it is, with no variable of a binder outside it to shift.
        if not Types.builtin_bound(bound) and (not ((bound.tag == "named")) or bound.decl.kind ~= "interface" or
            #bound.args > 0) then
          error("relation: a bound is an interface used with no arguments, `Ordered`, `Numeric`, `Key` or `Some`, not " ..
              Types.display(bound), 2)
        end
      end
      copied[i] = tp
    end
    self.scopes[#self.scopes + 1] = { tparams = copied, memo = {} }
  end

  function leave(self)
    if #self.scopes == 0 then
      error("relation: leave without enter", 2)
    end
    self.scopes[#self.scopes] = nil
  end
end

function Relation.new(store: Store): Relation.Judge
  local judge: Made = {
    store = store, closed = {}, free = {}, scopes = {}, closures = {}, variances = {}, sets = {}, explained = {},
    none = { code = "mismatch", path = {}, sub = store.invalid, super = store.invalid },
    nil_type = store:atom("nil"),
  }
  return judge
end

return Relation
