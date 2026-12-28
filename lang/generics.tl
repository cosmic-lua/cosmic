--- Infers the type parameters of a generic function at a single call. Each parameter is solved from the argument
--- types, or from the expected return type if no argument fixes it. Nothing outlives the call. Each
--- [`Generics.Solver`] belongs to one call.
---
--- A pattern is a type written in the function, with its own variables at depth 0 ([`lang.types`]). The found type
--- comes from the code around the call. [`Generics.match`] walks both types. For each variable in the pattern, it
--- records the found type and how values flow through that position:
---
--- * `into`: the found type is passed to the pattern (an argument to a parameter). The variable gets a *lower* bound.
---   Multiple lower bounds grow to a type all are below, or conflict.
--- * `from`: the pattern is passed to the found type (a result to an expected type, or a parameter of a function
---   argument). The variable gets an *upper* bound. Two upper bounds narrow to the one that is below the other.
--- * `both`: the position is invariant (a `mut` collection or a map's key), or a generic type argument. The solver
---   treats generic arguments as exact even where the relation is covariant or contravariant. The variable must be
---   that exact type, and two exact types must match or conflict.
---
--- A variable resolves to its exact type, else its lower bound, else its upper bound. An upper bound of `any` imposes
--- no constraint because a function that takes `any` accepts every type. It gives the variable a type only when
--- nothing else does. A solution is never trusted. The caller substitutes it into the parameters and checks every
--- argument, so a wrong guess fails there and never leaves a hole. If the found type lacks the pattern's shape (a
--- view where a `mut` collection is wanted), the pattern's variables are tainted. Tainted variables are not reported
--- as unsolved, so the argument check reports the mistake once.
local Types = require("lang.types")

local type Type = Types.Type
local type Named = Types.Named
local type Fn = Types.Fn
local type Store = Types.Store

local record Generics
  --- How a value flows through the position of a pattern.
  enum Direction
    "into"
    "from"
    "both"
  end

  --- What the caller supplies about types it alone can read.
  record Hooks
    --- Whether `a` is below `b`.
    below: function(a: Type, b: Type): boolean
    --- The interfaces the declaration of `n` lists, with their arguments, as types.
    listed: function(n: Named): {Type}
    --- The element type of the array part of the record `n`, or nil.
    array_part: function(n: Named): Type?
    --- Whether the array part of the record `n` is `mut` (`is mut {T}`).
    array_part_mut: function(n: Named): boolean
    --- Returns pairs of types for each field of the interface `pattern`: its type in `pattern`, followed by its type
    --- in `actual`. In `pattern`'s type, its arguments are substituted and any function field's receiver is `actual`.
    --- Returns nil if `actual` is not a record, class, or interface, or lacks a field by name.
    fields: function(pattern: Named, actual: Named): {Type}?
  end

  --- Two types that have no single solution for a variable.
  record Conflict
    --- The type parameter, from 1.
    index: integer
    first: Type
    second: Type
    --- The `at` of the match that produced each bound, or nil for a bound from the call's expected type
    --- ([`Generics.expect`]).
    first_at: integer?
    second_at: integer?
    --- Whether one was required to be the variable exactly.
    exact: boolean
  end

  --- What is known of the type parameters of one function at one call.
  record Solver
    store: Store
    fn: Fn
    hooks: Hooks
    lower: mut {integer: Type}
    upper: mut {integer: Type}
    exact: mut {integer: Type}
    lower_at: mut {integer: integer}
    upper_at: mut {integer: integer}
    exact_at: mut {integer: integer}
    --- Pattern variables whose shape the found type lacked.
    tainted: mut {integer: boolean}
    mut conflicts: mut {Conflict}
    --- Variables matched against an `invalid` type. An `invalid` type is created only where an error is reported (in
    --- this module or an imported one). Because the mistake is already reported, these variables are not reported as
    --- unsolved. A variable not touched by an `invalid` type is still reported if nothing solves it.
    invalid_at: mut {integer: boolean}
    --- Types from the expected type, kept separate. They fill a variable that nothing else fixed. A variable given
    --- only by arguments below the expected type takes the exact type it requires (`hint`).
    fallback: mut {integer: Type}
    hint: mut {integer: Type}
    --- A separate solver for functions with several result lists ([`Generics.settle_lists`]). Nil until such a
    --- function is met, and nil inside that solver.
    mut lists: Solver?
    --- Whether this is that solver.
    aside: boolean
  end

  --- Returns a solver for the type parameters of `fn`, a generic function type.
  new: function(store: Store, fn: Fn, hooks: Hooks): Solver

  --- Records what the type `actual` found at a position says about the variables of `pattern`. `at` labels the source
  --- (such as an argument's position) for a conflict to name.
  match: function(s: Solver, pattern: Type, actual: Type, dir: Direction, at: integer)

  --- Records what the call's `expected` type says about the variables of `pattern`, for variables that nothing else
  --- fixed.
  expect: function(s: Solver, pattern: Type, expected: Type)

  --- Returns the type of parameter `index` (from 1): its exact type, else its lower bound, else its upper bound, else
  --- what the expected type gave. Returns nil if nothing fixed it. A bound that disagrees with the chosen type is a
  --- conflict.
  value: function(s: Solver, index: integer): Type?

  --- Assigns each parameter that [`Generics.value`] has no type for the type from functions with several result
  --- lists. An example is `use(read)`, where `use` takes `function(): (T) | (nil, Failure)`. Two arguments with no
  --- type between them are a conflict, while two lists of one argument are not. This stays separate because matching
  --- a found list to a parameter's list is a guess, so it settles nothing that anything else settles.
  settle_lists: function(s: Solver)

  --- Returns whether `pattern` still names a variable that [`Generics.value`] has no type for.
  unsolved: function(s: Solver, pattern: Type): boolean

  --- Returns whether `pattern` still names a variable with no type, or with `any` only because a function takes `any`
  --- there. A literal of its own type gives the variable a better type.
  open: function(s: Solver, pattern: Type): boolean

  --- Returns the own variables `t` names (depth 0 at the top; a generic function type inside `t` has its own).
  names: function(t: Type): {integer: boolean}

  --- Returns the type parameters of `f`, from 1, that none of its parameters or results names. A bound does not
  --- count: a parameter mentioned only in another parameter's bound is fixed by no argument and no result.
  unused: function(f: Fn): {integer}
end

-- Variables ------------------------------------------------------------------------------------

--- Calls `visit` with the index of each variable of the binder `level` binders out that `t` names.
local function walk(t: Type, level: integer, visit: function(index: integer))
  if t.open <= level then
    return
  end
  if (t.tag == "var") then
    if t.depth == level then
      visit(t.index + 1)
    end
    return
  end
  local inside = if ((t.tag == "fn") and #t.tparams > 0) then level + 1 else level end
  for _, part in ipairs(Types.parts(t)) do
    walk(part, inside, visit)
  end
end

function Generics.names(t: Type): {integer: boolean}
  local out: mut {integer: boolean} = {}
  walk(t, 0, function(index: integer)
    out[index] = true
  end)
  return out
end

function Generics.unused(f: Fn): {integer}
  local used: mut {integer: boolean} = {}
  for _, t in ipairs(Types.signature(f)) do
    walk(t, 0, function(index: integer)
      used[index] = true
    end)
  end
  local out: mut {integer} = {}
  for i = 1, #f.tparams do
    if used[i] ~= true then
      out[#out + 1] = i
    end
  end
  return out
end

-- The solver ------------------------------------------------------------------------------------

local function solver_of(store: Store, fn: Fn, hooks: Generics.Hooks, aside: boolean): Generics.Solver
  return {
    store = store, fn = fn, hooks = hooks, lower = {}, upper = {}, exact = {}, lower_at = {}, upper_at = {}, exact_at = {},
    tainted = {}, conflicts = {}, invalid_at = {}, fallback = {}, hint = {},
    lists = nil, aside = aside,
  }
end

function Generics.new(store: Store, fn: Fn, hooks: Generics.Hooks): Generics.Solver
  return solver_of(store, fn, hooks, false)
end

--- Records that the bounds `first` and `second` of variable `index` disagree. A bound has no position when the call's
--- expected type set it ([`Generics.expect`]).
local function conflict(s: Generics.Solver, index: integer, first: Type, second: Type, first_at: integer?, second_at: integer?,
                        exact: boolean)
  for _, c in ipairs(s.conflicts) do
    if c.index == index then
      return
    end
  end
  s.conflicts[#s.conflicts + 1] = {
    index = index, first = first, second = second, first_at = first_at, second_at = second_at, exact = exact,
  }
end

--- Returns the type that both `a` and `b` are below, or nil. `nil` and a type make that type optional.
local function join(s: Generics.Solver, a: Type, b: Type): Type?
  if a == b then
    return a
  elseif a.tag == "nil" then
    return s.store:optional(b)
  elseif b.tag == "nil" then
    return s.store:optional(a)
  elseif s.hooks.below(a, b) then
    return b
  elseif s.hooks.below(b, a) then
    return a
  end
  return nil
end

--- Returns whether `t` is within the upper bound `upper`. A position that takes `any` takes every type.
local function within(s: Generics.Solver, t: Type, upper: Type): boolean
  return upper.tag == "any" or s.hooks.below(t, upper)
end

--- Returns the type that is within both `a` and `b`, or nil.
local function meet(s: Generics.Solver, a: Type, b: Type): Type?
  if within(s, a, b) then
    return a
  elseif within(s, b, a) then
    return b
  end
  return nil
end

local function bind(s: Generics.Solver, index: integer, actual: Type, dir: Generics.Direction, at: integer)
  local tag = actual.tag
  if tag == "invalid" then
    s.invalid_at[index] = true
    return
  end
  if dir == "into" then
    if tag == "never" then
      return
    end
    local held = s.lower[index]
    if held == nil then
      s.lower[index], s.lower_at[index] = actual, at
      return
    end
    local joined = join(s, held, actual)
    if joined == nil then
      conflict(s, index, held, actual, s.lower_at[index], at, false)
    else
      s.lower[index] = joined
    end
  elseif dir == "from" then
    local held = s.upper[index]
    if held == nil then
      s.upper[index], s.upper_at[index] = actual, at
      return
    end
    local met = meet(s, held, actual)
    if met == nil then
      conflict(s, index, held, actual, s.upper_at[index], at, false)
    else
      s.upper[index] = met
    end
  else
    local held = s.exact[index]
    if held == nil then
      s.exact[index], s.exact_at[index] = actual, at
    elseif held ~= actual then
      conflict(s, index, held, actual, s.exact_at[index], at, true)
    end
  end
end

--- Returns `dir` reversed, for a position that reverses direction (such as a function parameter).
local function flip(dir: Generics.Direction): Generics.Direction
  if dir == "into" then
    return "from"
  elseif dir == "from" then
    return "into"
  end
  return "both"
end

--- Marks the variables of `pattern` as tainted so they are not solved from a shape that the found type lacks.
local function taint(s: Generics.Solver, pattern: Type)
  walk(pattern, 0, function(index: integer)
    s.tainted[index] = true
  end)
end

--- Returns whether `t` is `invalid` or holds an `invalid` part.
local function mentions_invalid(t: Type): boolean
  if t.tag == "invalid" then return true end
  for _, part in ipairs(Types.parts(t)) do
    if mentions_invalid(part) then return true end
  end
  return false
end

--- Marks all variables of `pattern`, because the type found for `pattern` is `invalid` or a union that holds an
--- `invalid` part.
local function mark_invalid(s: Generics.Solver, pattern: Type)
  walk(pattern, 0, function(index: integer)
    s.invalid_at[index] = true
  end)
end

--- Returns the element type and mutability of `t` when it is an array or a record with an array part, or nil.
local function array_of(s: Generics.Solver, t: Type): Type?, boolean
  if (t.tag == "array") then
    return t.element, t.mut
  elseif (t.tag == "named") and not t.value then
    local part = s.hooks.array_part(t)
    if part ~= nil then
      return part, s.hooks.array_part_mut(t)
    end
  end
  return nil, false
end

--- Forward declaration for the type matcher, which part matchers call before it is defined.
local record Match
end

--- Matches a union pattern that has one member naming variables (`A?`, `{A} | string`). Matches that member against
--- what `actual` has beside the members the pattern spells out.
local function visit_union(s: Generics.Solver, pattern: Types.Union, actual: Type, dir: Generics.Direction, at: integer)
  local open: Type? = nil
  local plain: mut {Type} = {}
  for _, m in ipairs(pattern.members) do
    if m.open > 0 then
      if open ~= nil then
        taint(s, pattern)
        return
      end
      open = m
    else
      plain[#plain + 1] = m
    end
  end
  if open == nil then
    return
  end
  if dir == "from" then
    -- The pattern flows to `actual`: the member that names variables is below `actual`, apart from the nil that
    -- `pattern` adds.
    local target = actual
    if pattern.nilable and (actual.tag == "union") and actual.nilable then
      target = s.store:non_nil(actual)
    end
    Match.visit(s, open, target, dir, at)
    return
  end
  local rest: mut {Type} = {}
  local members: {Type}
  if actual.tag == "union" then
    members = actual.members
  else
    members = { actual }
  end
  for _, m in ipairs(members) do
    local covered = false
    for _, p in ipairs(plain) do
      covered = covered or s.hooks.below(m, p)
    end
    if not covered then
      rest[#rest + 1] = m
    end
  end
  if (actual.tag == "union") and actual.nilable and not pattern.nilable then
    rest[#rest + 1] = s.store:atom("nil")
  end
  if #rest == 0 then
    return
  end
  Match.visit(s, open, s.store:union(rest), dir, at)
end

--- Matches the values of the list `a` against those of the list `p`, in order.
local function visit_list(s: Generics.Solver, p: Types.Alt, a: Types.Alt, dir: Generics.Direction, at: integer)
  for i, item in ipairs(p.items) do
    local found = a.items[i]
    if found ~= nil then
      Match.visit(s, item, found, dir, at)
    end
  end
  local p_tail, a_tail = p.tail, a.tail
  if p_tail ~= nil and a_tail ~= nil then
    Match.visit(s, p_tail, a_tail, dir, at)
  end
end

--- Returns the entry in `lists` that `a` can stand for, or nil if none or more than one fits. A matching entry has
--- the same length as `a`, and each value naming no variable is on the right side of the corresponding value in `a`.
--- A standalone nil fits only where the value may be nil: `(nil, string)` is not `(T, string)`.
local function list_for(s: Generics.Solver, lists: {Types.Alt}, a: Types.Alt, dir: Generics.Direction): Types.Alt?
  local one: Types.Alt? = nil
  for _, p in ipairs(lists) do
    local fits = #p.items == #a.items
    for i, item in ipairs(p.items) do
      local found = a.items[i]
      if found == nil then
        fits = false
      elseif item.open > 0 then
        fits = fits and (found.tag ~= "nil" or (item.tag == "union" and item.nilable))
      elseif dir == "from" then
        fits = fits and s.hooks.below(item, found)
      else
        fits = fits and s.hooks.below(found, item)
      end
    end
    if fits then
      if one ~= nil then return nil end
      one = p
    end
  end
  return one
end

function Match.visit(s: Generics.Solver, pattern: Type, actual: Type, dir: Generics.Direction, at: integer)
  if pattern.open == 0 then
    return
  end
  if actual.tag == "invalid" then
    mark_invalid(s, pattern)
    taint(s, pattern)
    return
  elseif actual.tag == "union" and mentions_invalid(actual) then
    -- A union with an `invalid` member stands for the mistake in it too.
    mark_invalid(s, pattern)
  end
  if (actual.tag == "union") and not ((pattern.tag == "var")) and not ((pattern.tag == "union")) then
    -- Matches a union of shapes (`{integer} | {string}` for `{T}`) member by member. The members give `T` the type
    -- they agree on or conflict, and the argument check refuses any nil member.
    for _, m in ipairs(actual.members) do
      Match.visit(s, pattern, m, dir, at)
    end
    return
  end
  if (pattern.tag == "var") then
    if pattern.depth == 0 then
      bind(s, pattern.index + 1, actual, dir, at)
    end
  elseif (pattern.tag == "union") then
    visit_union(s, pattern, actual, dir, at)
  elseif (pattern.tag == "array") then
    local element, changes = array_of(s, actual)
    if element == nil then
      taint(s, pattern)
    elseif pattern.mut then
      if changes then
        Match.visit(s, pattern.element, element, "both", at)
      elseif dir == "from" then
        Match.visit(s, pattern.element, element, "from", at)
      else
        taint(s, pattern)
      end
    elseif dir == "from" and changes then
      taint(s, pattern)
    else
      Match.visit(s, pattern.element, element, dir, at)
    end
  elseif (pattern.tag == "map") then
    local body = if (actual.tag == "named") and not actual.value and
        (Types.inferred_record(actual.decl) or Types.shape_record(actual.decl)) then actual.decl.body else nil end
    if body ~= nil and not pattern.mut then
      -- A record inferred for a literal of named items, or one in braces, is a map of strings to its fields, read only.
      Match.visit(s, pattern.key, s.store.string, "both", at)
      for _, f in ipairs(body.fields) do
        Match.visit(s, pattern.value, s.store:non_nil(f.type), dir, at)
      end
    elseif not ((actual.tag == "map")) then
      taint(s, pattern)
    elseif pattern.mut then
      if actual.mut then
        Match.visit(s, pattern.key, actual.key, "both", at)
        Match.visit(s, pattern.value, actual.value, "both", at)
      elseif dir == "from" then
        Match.visit(s, pattern.key, actual.key, "both", at)
        Match.visit(s, pattern.value, actual.value, "from", at)
      else
        taint(s, pattern)
      end
    elseif dir == "from" and actual.mut then
      taint(s, pattern)
    else
      Match.visit(s, pattern.key, actual.key, "both", at)
      Match.visit(s, pattern.value, actual.value, dir, at)
    end
  elseif (pattern.tag == "named") then
    if not ((actual.tag == "named")) or actual.value ~= pattern.value then
      taint(s, pattern)
    elseif actual.decl == pattern.decl then
      for i, p in ipairs(pattern.args) do
        local a = actual.args[i]
        if a ~= nil then
          Match.visit(s, p, a, "both", at)
        end
      end
    elseif dir == "into" and pattern.decl.kind == "interface" then
      local found = false
      for _, listed in ipairs(s.hooks.listed(actual)) do
        if (listed.tag == "named") and listed.decl == pattern.decl then
          found = true
          for i, p in ipairs(pattern.args) do
            local a = listed.args[i]
            if a ~= nil then
              Match.visit(s, p, a, "both", at)
            end
          end
          break
        end
      end
      -- A type that lists no use of the interface conforms to it by its fields, which give the arguments.
      local pairs_of = if found then nil else s.hooks.fields(pattern, actual) end
      if pairs_of ~= nil then
        for k = 1, #pairs_of - 1, 2 do
          local p, a = pairs_of[k], pairs_of[k + 1]
          if p ~= nil and a ~= nil then
            Match.visit(s, p, a, "both", at)
          end
        end
      elseif not found then
        taint(s, pattern)
      end
    else
      taint(s, pattern)
    end
  elseif (pattern.tag == "fn") then
    if not ((actual.tag == "fn")) or #actual.tparams > 0 or #pattern.tparams > 0 then
      taint(s, pattern)
      return
    end
    for i, p in ipairs(pattern.params) do
      local a = actual.params[i]
      if a ~= nil then
        Match.visit(s, p.type, a.type, flip(dir), at)
      end
    end
    local rest, actual_rest = pattern.rest, actual.rest
    if rest ~= nil and actual_rest ~= nil then
      Match.visit(s, rest, actual_rest, flip(dir), at)
    end
    if #pattern.rets == 1 and #actual.rets == 1 then
      visit_list(s, pattern.rets[1]!, actual.rets[1]!, dir, at)
    else
      -- Each result list `actual` may return gives the variables of the one pattern list it can stand for.
      local into = s
      if not s.aside then
        into = s.lists or solver_of(s.store, s.fn, s.hooks, true)
        s.lists = into
      end
      for _, a in ipairs(actual.rets) do
        local p = list_for(s, pattern.rets, a, dir)
        if p ~= nil then visit_list(into, p, a, dir, at) end
      end
    end
  end
end

function Generics.match(s: Generics.Solver, pattern: Type, actual: Type, dir: Generics.Direction, at: integer)
  Match.visit(s, pattern, actual, dir, at)
end

function Generics.expect(s: Generics.Solver, pattern: Type, expected: Type)
  if pattern.open == 0 then
    return
  elseif expected.tag == "invalid" then
    -- The place was reported when it was made, and a variable only it could fix is not reported again.
    mark_invalid(s, pattern)
    taint(s, pattern)
    return
  elseif expected.tag == "any" then
    -- What a parameter that takes every value expects says nothing about the type.
    return
  end
  -- Matched in a solver of its own, so that nothing it finds conflicts with what the arguments said.
  local aside = Generics.new(s.store, s.fn, s.hooks)
  local target = expected
  if not ((pattern.tag == "union")) then
    if (target.tag == "union") then
      target = s.store:non_nil(target)
    end
    -- An array or map pattern matches the single member of its kind in a union. A generic `array<T>(): {T}` called
    -- where `string | {V}` is wanted returns `{V}`.
    local open = Types.unfold(target)
    if (open.tag == "union") and (pattern.tag == "array" or pattern.tag == "map") then
      local only: Type? = nil
      local count = 0
      for _, member in ipairs(Types.parts(open)) do
        local m = Types.unfold(member)
        if m.tag == pattern.tag then
          only, count = m, count + 1
        end
      end
      if only ~= nil and count == 1 then
        target = only
      end
    end
    -- A view returned where a `mut` collection is wanted is refused for that, and not for a parameter with no type.
    local wanted = Types.unfold(target)
    if pattern.tag == "array" and not pattern.mut and wanted.tag == "array" and wanted.mut then
      target = s.store:array(wanted.element)
    elseif pattern.tag == "map" and not pattern.mut and wanted.tag == "map" and wanted.mut then
      target = s.store:map(wanted.key, wanted.value)
    end
  end
  Match.visit(aside, pattern, target, "from", 0)
  for index in pairs(aside.invalid_at) do
    s.invalid_at[index] = true
  end
  if #aside.conflicts > 0 then
    return
  end
  for i, tp in ipairs(s.fn.tparams) do
    local held = Generics.value(aside, i)
    -- A hint the parameter's bounds refuse says nothing: `table.concat(sorted(xs))` expects `{string | number}`, and
    -- the arguments still fix `T is Ordered`.
    local bound = tp.bound
    if bound ~= nil then
      if held ~= nil and not s.hooks.below(held, bound) then
        held = nil
      end
    end
    if held ~= nil then
      s.fallback[i] = held
      local fixed = aside.exact[i]
      if fixed ~= nil then
        s.hint[i] = fixed
      else
        s.hint[i] = nil
      end
    end
  end
  -- Arguments that have no type between them are both below the one the position wants.
  local kept: mut {Generics.Conflict} = {}
  for _, c in ipairs(s.conflicts) do
    local want = s.hint[c.index] or s.fallback[c.index]
    -- When a `mut` collection fixes the parameter exactly to a type the expected type is not below, the expected type
    -- settles nothing. The arguments' own conflict stands, naming the two arguments rather than the expected type.
    local exact = s.exact[c.index]
    if want ~= nil and not c.exact and (exact == nil or s.hooks.below(want, exact)) and s.hooks.below(c.first, want) and
        s.hooks.below(c.second, want) then
      s.lower[c.index], s.lower_at[c.index] = want, nil
    else
      kept[#kept + 1] = c
    end
  end
  s.conflicts = kept
end

function Generics.value(s: Generics.Solver, index: integer): Type?
  local exact, lower, upper = s.exact[index], s.lower[index], s.upper[index]
  if exact ~= nil then
    if lower ~= nil and not s.hooks.below(lower, exact) then
      conflict(s, index, exact, lower, s.exact_at[index], s.lower_at[index], true)
    elseif upper ~= nil and not within(s, exact, upper) then
      conflict(s, index, upper, exact, s.upper_at[index], s.exact_at[index], true)
    end
    return exact
  elseif lower ~= nil then
    local hint = s.hint[index]
    if hint ~= nil and s.hooks.below(lower, hint) and (upper == nil or within(s, hint, upper)) then
      return hint
    end
    if upper ~= nil and not within(s, lower, upper) then
      conflict(s, index, lower, upper, s.lower_at[index], s.upper_at[index], false)
    end
    return lower
  end
  if upper ~= nil and upper.tag == "any" then
    return s.fallback[index] or upper
  end
  return upper or s.fallback[index]
end

function Generics.settle_lists(s: Generics.Solver)
  local lists = s.lists
  if lists == nil then return end
  for index = 1, #s.fn.tparams do
    if Generics.value(s, index) == nil then
      local held = Generics.value(lists, index)
      local found: Generics.Conflict? = nil
      for _, c in ipairs(lists.conflicts) do
        if found == nil and c.index == index then found = c end
      end
      if held ~= nil and (found == nil or found.first_at ~= found.second_at) then
        local at = lists.lower_at[index]
        s.lower[index] = held
        if at ~= nil then s.lower_at[index] = at end
        if found ~= nil then s.conflicts[#s.conflicts + 1] = found end
      end
    end
  end
end

function Generics.open(s: Generics.Solver, pattern: Type): boolean
  for index in pairs(Generics.names(pattern)) do
    local upper = s.upper[index]
    if s.exact[index] == nil and s.lower[index] == nil and s.fallback[index] == nil and
        (upper == nil or upper.tag == "any") then
      return true
    end
  end
  return false
end

function Generics.unsolved(s: Generics.Solver, pattern: Type): boolean
  for index in pairs(Generics.names(pattern)) do
    if Generics.value(s, index) == nil then
      return true
    end
  end
  return false
end

return Generics
