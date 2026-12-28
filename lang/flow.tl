--- The checker's flow state: what a function's body knows at a given point. [`lang.check`] keeps it during its walk
--- and replaces it where control branches, joins and loops.
---
--- A [`Flow.State`] tracks four things about places in the body, all keyed by binding ([`Scopes.Var.id`]) so a
--- redeclared name is a different place:
---
--- * **facts**: a narrowed place and its narrowed type. A place is a local (`17`) or a path of fixed fields from one
---   (`17.a.b`). A fact keeps the declared type beside the narrowed one without changing it, so a join that learns
---   nothing drops the fact. Facts live in a [`Flow.Facts`] and are read with [`Flow.fact`]. Each narrowing shares
---   the prior facts, so narrowing k places costs about k log k instead of k squared.
--- * **lengths**: for an array place, the minimum number of elements it is known to have ([`Flow.know_length`]).
---   Lengths stay separate from facts because running code can shorten any array. [`Flow.forget_lengths`] returns a
---   state sharing the other tables at a cost that does not depend on the facts held or how often it is called.
--- * **unset**: locals declared without a value that no path has assigned yet (definite assignment).
--- * **gone**: for a place whose fact was dropped by an assignment, the location of that assignment, so a use that
---   relied on the fact can report which assignment dropped it.
---
--- `live` says whether control reaches the point. A dead state keeps the facts from the jump, and code after the jump
--- is checked against them. Joining a live state and a dead state returns the live one.
---
--- A state is an immutable value. Every function here returns a new state, or the input state itself when nothing
--- changes, and mutates none. A saved flow edge (a loop head, a branch, a function entry) is unaffected by other
--- paths, and checking whether anything changed is an identity test.
local Scopes = require("lang.scopes")
local Types = require("lang.types")

local type Type = Types.Type

local record Flow
  --- A narrowed place.
  record Fact
    --- What it has been narrowed to.
    type: Type
    --- What it was declared with: the facts hold nothing wider.
    declared: Type
  end

  --- The facts of a state, keyed by place: a local's id followed by `.` and the field name for each path step. Facts
  --- are stored in immutable table levels, oldest first, each at least twice the size of the next. A newer level's
  --- fact for a place overrides an older one's.
  ---
  --- A narrowing adds a single-fact level and merges levels smaller than twice its size, like a binary counter
  --- carrying. A sequence of narrowings costs about log of the facts held each, and a lookup reads each level once. A
  --- removal rebuilds the levels containing removed facts and shares every other level that stays at least twice the
  --- size of the next. A removal that drops a large share of the facts collapses the rest into one level.
  record Facts
    --- The levels, the oldest first.
    levels: {{string: Fact}}
    --- How many facts each level holds, by its index.
    sizes: {integer}
    --- The locals that each level holds a fact rooted in, by level index. Removing a local's facts ([`Flow.assign`],
    --- [`Flow.declare`]) skips walking any levels if none names that local.
    roots: {{integer: boolean}}
    --- How many places have a fact.
    count: integer
    --- The facts in one table, once something has walked them: nil until then.
    mut flat?: {string: Fact}
  end

  --- The state at a point.
  record State
    live: boolean
    --- The facts, by place.
    facts: Facts
    --- How many keys of `facts` are paths.
    paths: integer
    --- Array length facts, keyed by the array's key followed by `.#len.` and the known element count (the first few).
    --- Length facts are not in `facts`, and `paths` counts none of them.
    lens: {string: Fact}
    --- The locals not yet assigned, by id, and how many.
    unset: {integer: boolean}
    unsets: integer
    --- The assignment that dropped the fact of each place that has none now.
    gone: {string: Scopes.Place}
  end

  --- Returns the state for a body's first statement: live, with nothing known.
  start: function(): State

  --- Returns how many facts state walks have read since the process began. Each walk over a state's facts (gathering
  --- levels into one table, removing, joining, entering, comparing, merging levels, or copying lengths, tombstones or
  --- unset locals) adds the entries it visits, and each lookup adds the levels it reads. Because this counts work
  --- rather than time, a speed test ([`lang.check_speed_test`]) bounds walk cost to the input's size on any machine,
  --- regardless of load. It counts only what this module walks, not the checker around it.
  visits: function(): integer

  --- The fact of the place `key`, or nil.
  get: function(f: State, key: string): Fact?

  --- Returns the narrowing fact for the place `key`, or nil. Same as [`Flow.get`], without length facts.
  fact: function(f: State, key: string): Fact?

  --- Returns whether `f` holds a fact for any place, excluding length facts.
  has_facts: function(f: State): boolean

  --- Returns `f` with the place `key` (declared as `declared`) narrowed to `narrowed`. Returns `f` unchanged if `f`
  --- already holds that fact, or a state with no fact for `key` if `narrowed` is `declared`.
  narrow: function(f: State, key: string, narrowed: Type, declared: Type): State

  --- `f` where control does not arrive.
  dead: function(f: State): State

  --- Returns `f` after an assignment to the local `id` ([`Scopes.Var.id`]). Removes the fact for `id`, facts for
  --- paths from `id`, and facts that an array has the key `id` holds. Marks `id` assigned, with `why` recording
  --- where.
  assign: function(f: State, id: integer, why: Scopes.Place?): State

  --- Returns `f` after the local `id` is declared. Gives `id` a fresh place with no fact and no memory of an
  --- assignment, and marks `id` unset if `unset` is true.
  declare: function(f: State, id: integer, unset: boolean): State

  --- Returns `f` with the local `id` marked assigned, used after an error has reported that `id` is not.
  assigned: function(f: State, id: integer): State

  --- Returns the starting state for a function body created at `f`. The state is live with nothing unset. It keeps
  --- the facts of `f`, excluding places rooted in a local in `unfixed` (assigned after the function is created).
  enter: function(f: State, unfixed: {integer: boolean}?): State

  --- `f` without any fact, for a loop that does not settle.
  forget: function(f: State): State

  --- Returns the state where edges `a` and `b` meet. A dead edge is the identity. A place keeps a fact only if both
  --- edges hold one, using the type `unite` returns for the two types. That fact is dropped if
  --- `covers(declared, united)` says the union adds nothing to the declared type. A local is unset if either edge
  --- leaves it unset. A drop recorded for a place on either edge is kept if the result holds no fact for that place.
  join: function(a: State, b: State, unite: function(Type, Type): Type, covers: function(Type, Type): boolean): State

  --- Whether `a` and `b` hold the same facts and the same unset locals, and are both live or both dead.
  same: function(a: State, b: State): boolean

  --- The id of the local a place key is rooted in.
  root: function(key: string): integer

  --- Returns `f` recording that the array at `key` has at least `n` elements, up to a small index cap for literal
  --- reads. Each length fact is rooted in `key`, so assigning to `key` removes it and a join keeps only facts held on
  --- both edges. `marker` is the narrowed type, and `declared` is the unnarrowed type. Running code can shorten any
  --- array, so [`Flow.forget_lengths`] clears all length facts, and functions created here do not inherit them
  --- ([`Flow.enter`]).
  know_length: function(f: State, key: string, n: integer, marker: Type, declared: Type): State

  --- Whether `f` knows the array at the place `key` has at least `n` elements.
  knows_length: function(f: State, key: string, n: integer): boolean

  --- Returns `f` recording that the array at `key` has the key held in local `id`. This is a length fact like
  --- [`Flow.know_length`], and assigning to `id` also removes it.
  know_key: function(f: State, key: string, id: integer, marker: Type, declared: Type): State

  --- Whether `f` knows the array at the place `key` has the key the local `id` holds.
  knows_key: function(f: State, key: string, id: integer): boolean

  --- Returns `f` without array length facts, for when control passes code that may shorten any array.
  forget_lengths: function(f: State): State
end

local EMPTY: {string: Flow.Fact} = {}
local NONE: Flow.Facts = { levels = {}, sizes = {}, roots = {}, count = 0 }
local NO_LENS: {string: Flow.Fact} = {}
local NO_UNSET: {integer: boolean} = {}
local NO_GONE: {string: Scopes.Place} = {}

--- The facts walked so far ([`Flow.visits`]).
local visited = 0

function Flow.visits(): integer
  return visited
end

local function is_path(key: string): boolean
  return key:find(".", 1, true) ~= nil
end

--- Suffix appended to a place key for a length fact.
local LENGTH <const> = ".#len"

--- Maximum array length tracked by length facts. A literal index past this is not proved.
local MOST <const> = 16

function Flow.knows_length(f: Flow.State, key: string, n: integer): boolean
  return n >= 1 and n <= MOST and next(f.lens) ~= nil and f.lens[key .. LENGTH .. tostring(n)] ~= nil
end

--- The key of the fact that the array at `key` has the key the local `id` holds.
local function key_fact(key: string, id: integer): string
  return key .. LENGTH .. ".@" .. tostring(id)
end

function Flow.knows_key(f: Flow.State, key: string, id: integer): boolean
  return next(f.lens) ~= nil and f.lens[key_fact(key, id)] ~= nil
end

function Flow.root(key: string): integer
  local dot = key:find(".", 1, true)
  return math.tointeger(tonumber(if dot ~= nil then key:sub(1, dot - 1) else key end)) or 0
end

local function made(live: boolean, facts: Flow.Facts, paths: integer, lens: {string: Flow.Fact},
                    unset: {integer: boolean}, unsets: integer, gone: {string: Scopes.Place}): Flow.State
  return { live = live, facts = facts, paths = paths, lens = lens, unset = unset, unsets = unsets, gone = gone }
end

function Flow.start(): Flow.State
  return made(true, NONE, 0, NO_LENS, NO_UNSET, 0, NO_GONE)
end

--- The fact of `key` in `facts`, the newest level first.
local function lookup(facts: Flow.Facts, key: string): Flow.Fact?
  local levels = facts.levels
  visited = visited + #levels
  for i = #levels, 1, -1 do
    local fact = levels[i]![key]
    if fact ~= nil then
      return fact
    end
  end
  return nil
end

function Flow.fact(f: Flow.State, key: string): Flow.Fact?
  return lookup(f.facts, key)
end

function Flow.has_facts(f: Flow.State): boolean
  return f.facts.count > 0
end

function Flow.get(f: Flow.State, key: string): Flow.Fact?
  return lookup(f.facts, key) or f.lens[key]
end

--- Returns a new table with `older` overlaid by `newer`, and the number of places it holds.
local function merged(older: {string: Flow.Fact}, newer: {string: Flow.Fact}): {string: Flow.Fact}, integer
  local out: mut {string: Flow.Fact} = {}
  local n = 0
  for k, v in pairs(older) do
    out[k] = v
    n = n + 1
  end
  for k, v in pairs(newer) do
    if out[k] == nil then
      n = n + 1
    end
    out[k] = v
  end
  visited = visited + n
  return out, n
end

--- The locals the places of `level` are rooted in.
local function roots_of(level: {string: Flow.Fact}): {integer: boolean}
  local out: mut {integer: boolean} = {}
  local n = 0
  for k in pairs(level) do
    out[Flow.root(k)] = true
    n = n + 1
  end
  visited = visited + n
  return out
end

--- Returns all facts in `facts` as one read-only table.
local function flat(facts: Flow.Facts): {string: Flow.Fact}
  local levels = facts.levels
  if #levels == 0 then
    return EMPTY
  elseif #levels == 1 then
    return levels[1]
  end
  local held = facts.flat
  if held ~= nil then
    return held
  end
  local out: mut {string: Flow.Fact} = {}
  for _, level in ipairs(levels) do
    for k, v in pairs(level) do
      out[k] = v
    end
  end
  visited = visited + facts.count
  facts.flat = out
  return out
end

--- Wraps the read-only table `t` as a single level.
local function one_level(t: {string: Flow.Fact}, count: integer): Flow.Facts
  if count == 0 then
    return NONE
  end
  return { levels = { t }, sizes = { count }, roots = { roots_of(t) }, count = count }
end

local function copy_unset(unset: {integer: boolean}): mut {integer: boolean}
  local out: mut {integer: boolean} = {}
  local n = 0
  for k, v in pairs(unset) do
    out[k] = v
    n = n + 1
  end
  visited = visited + n
  return out
end

--- The levels of a [`Flow.Facts`] being made, the oldest first.
local record Stack
  levels: mut {{string: Flow.Fact}}
  sizes: mut {integer}
  roots: mut {{integer: boolean}}
end

--- Puts `level` on `stack` and merges it with the levels there that are under twice its size. Nothing writes to
--- `level`. It holds `size` facts, at least one, rooted in `rooted`.
local function push(stack: Stack, level: {string: Flow.Fact}, size: integer, rooted: {integer: boolean})
  local levels, sizes, roots = stack.levels, stack.sizes, stack.roots
  while #levels > 0 and sizes[#levels]! < 2 * size do
    local both = copy_unset(roots[#roots]!)
    local n = 0
    for r in pairs(rooted) do
      both[r] = true
      n = n + 1
    end
    visited = visited + n
    rooted = both
    level, size = merged(levels[#levels]!, level)
    levels[#levels] = nil
    sizes[#sizes] = nil
    roots[#roots] = nil
  end
  levels[#levels + 1] = level
  sizes[#sizes + 1] = size
  roots[#roots + 1] = rooted
end

--- Returns `facts` with `key` narrowed to `fact`. `held` says whether `facts` already held a fact for `key`.
local function put(facts: Flow.Facts, key: string, fact: Flow.Fact, held: boolean): Flow.Facts
  local stack: Stack = { levels = {}, sizes = {}, roots = {} }
  for i, level in ipairs(facts.levels) do
    stack.levels[#stack.levels + 1] = level
    stack.sizes[#stack.sizes + 1] = facts.sizes[i]!
    stack.roots[#stack.roots + 1] = facts.roots[i]!
  end
  push(stack, { [key] = fact }, 1, { [Flow.root(key)] = true })
  return { levels = stack.levels, sizes = stack.sizes, roots = stack.roots,
    count = facts.count + (if held then 0 else 1 end) }
end

--- Returns how many places from `doomed` are in `level`.
local function held_of(level: {string: Flow.Fact}, doomed: {string}): integer
  local n = 0
  for _, k in ipairs(doomed) do
    if level[k] ~= nil then
      n = n + 1
    end
  end
  visited = visited + #doomed
  return n
end

--- `level` without the places of `doomed`, in a new table.
local function less(level: {string: Flow.Fact}, doomed: {string}): {string: Flow.Fact}
  local out: mut {string: Flow.Fact} = {}
  local n = 0
  for k, v in pairs(level) do
    out[k] = v
    n = n + 1
  end
  visited = visited + n
  for _, k in ipairs(doomed) do
    out[k] = nil
  end
  return out
end

--- Returns `facts` without the places in `doomed`. Each place in `doomed` must be present in `facts` and listed once.
local function drop(facts: Flow.Facts, doomed: {string}): Flow.Facts
  local count = facts.count - #doomed
  if count == 0 then
    return NONE
  elseif #doomed * #facts.levels >= facts.count then
    -- Checking each level for each place costs more than flattening into one level.
    return one_level(less(flat(facts), doomed), count)
  end
  local stack: Stack = { levels = {}, sizes = {}, roots = {} }
  for i, level in ipairs(facts.levels) do
    local held = held_of(level, doomed)
    local size = facts.sizes[i]! - held
    if held == 0 then
      push(stack, level, size, facts.roots[i]!)
    elseif size > 0 then
      local rest = less(level, doomed)
      push(stack, rest, size, roots_of(rest))
    end
  end
  return { levels = stack.levels, sizes = stack.sizes, roots = stack.roots, count = count }
end

local function copy_gone(gone: {string: Scopes.Place}): mut {string: Scopes.Place}
  local out: mut {string: Scopes.Place} = {}
  local n = 0
  for k, v in pairs(gone) do
    out[k] = v
    n = n + 1
  end
  visited = visited + n
  return out
end

function Flow.narrow(f: Flow.State, key: string, narrowed: Type, declared: Type): Flow.State
  local held = lookup(f.facts, key)
  if narrowed == declared then
    if held == nil then
      return f
    end
    return made(f.live, drop(f.facts, { key }), f.paths - (if is_path(key) then 1 else 0 end), f.lens, f.unset, f.unsets,
      f.gone)
  end
  if held ~= nil and held.type == narrowed and held.declared == declared then
    return f
  end
  local facts = put(f.facts, key, { type = narrowed, declared = declared }, held ~= nil)
  local gone = f.gone
  if gone[key] ~= nil then
    local rest = copy_gone(gone)
    rest[key] = nil
    gone = rest
  end
  local paths = f.paths
  if held == nil and is_path(key) then
    paths = paths + 1
  end
  return made(f.live, facts, paths, f.lens, f.unset, f.unsets, gone)
end

--- Returns a mutable copy of the length facts `lens`.
local function copy_lens(lens: {string: Flow.Fact}): mut {string: Flow.Fact}
  local out: mut {string: Flow.Fact} = {}
  local n = 0
  for k, fact in pairs(lens) do
    out[k] = fact
    n = n + 1
  end
  visited = visited + n
  return out
end

function Flow.know_length(f: Flow.State, key: string, n: integer, marker: Type, declared: Type): Flow.State
  local wanted: mut {string} = {}
  for i = 1, math.min(n, MOST) do
    local at = key .. LENGTH .. tostring(i)
    if f.lens[at] == nil then
      wanted[#wanted + 1] = at
    end
  end
  if #wanted == 0 then
    return f
  end
  local lens = copy_lens(f.lens)
  for _, at in ipairs(wanted) do
    lens[at] = { type = marker, declared = declared }
  end
  return made(f.live, f.facts, f.paths, lens, f.unset, f.unsets, f.gone)
end

function Flow.know_key(f: Flow.State, key: string, id: integer, marker: Type, declared: Type): Flow.State
  local at = key_fact(key, id)
  if f.lens[at] ~= nil then
    return f
  end
  local lens = copy_lens(f.lens)
  lens[at] = { type = marker, declared = declared }
  return made(f.live, f.facts, f.paths, lens, f.unset, f.unsets, f.gone)
end

function Flow.dead(f: Flow.State): Flow.State
  if not f.live then
    return f
  end
  return made(false, f.facts, f.paths, f.lens, f.unset, f.unsets, f.gone)
end

--- Whether `key` is the place `id` or a path from it.
local function is_rooted(key: string, id: integer): boolean
  local own = tostring(id)
  return key == own or key:sub(1, #own + 1) == own .. "."
end

--- Returns whether `key` is a length fact for the key held in local `id` ([`Flow.know_key`]).
local function keyed_by(key: string, id: integer): boolean
  local own = ".@" .. tostring(id)
  return key:sub(-#own) == own and key:find(LENGTH, 1, true) ~= nil
end

--- Returns `f` without facts rooted in `id`, facts for keys held in `id`, or tombstones for `id`'s places. If `why`
--- is given, places that held a fact keep a tombstone for `why`.
local function without(f: Flow.State, id: integer, why: Scopes.Place?): Flow.State
  if f.facts.count == 0 and next(f.lens) == nil and next(f.gone) == nil then
    return f
  end
  local doomed: mut {string} = {}
  -- A level whose roots do not include `id` has nothing to remove, so most removals read only the roots. Two levels
  -- may hold a fact for the same place.
  local once: mut {string: boolean} = {}
  local walked = #f.facts.roots
  for i, r in ipairs(f.facts.roots) do
    if r[id] == true then
      for k in pairs(f.facts.levels[i]!) do
        if is_rooted(k, id) and once[k] ~= true then
          once[k] = true
          doomed[#doomed + 1] = k
        end
      end
      walked = walked + f.facts.sizes[i]!
    end
  end
  local doomed_lens: mut {string} = {}
  for k in pairs(f.lens) do
    walked = walked + 1
    if is_rooted(k, id) or keyed_by(k, id) then
      doomed_lens[#doomed_lens + 1] = k
    end
  end
  local old: mut {string} = {}
  for k in pairs(f.gone) do
    walked = walked + 1
    if is_rooted(k, id) then
      old[#old + 1] = k
    end
  end
  visited = visited + walked
  if #doomed == 0 and #doomed_lens == 0 and (why ~= nil or #old == 0) then
    return f
  end
  local facts = f.facts
  local paths = f.paths
  if #doomed > 0 then
    facts = drop(facts, doomed)
    for _, k in ipairs(doomed) do
      if is_path(k) then
        paths = paths - 1
      end
    end
  end
  local lens = f.lens
  if #doomed_lens > 0 then
    local rest: mut {string: Flow.Fact} = {}
    for k, fact in pairs(lens) do
      if not (is_rooted(k, id) or keyed_by(k, id)) then
        rest[k] = fact
      end
    end
    lens = rest
  end
  local gone = f.gone
  if why == nil and #old > 0 then
    local rest = copy_gone(gone)
    for _, k in ipairs(old) do
      rest[k] = nil
    end
    gone = rest
  elseif why ~= nil then
    local more = copy_gone(gone)
    local marked: mut {string} = {}
    for _, k in ipairs(doomed) do
      marked[#marked + 1] = k
    end
    for _, k in ipairs(doomed_lens) do
      marked[#marked + 1] = k
    end
    for _, k in ipairs(marked) do
      more[k] = why
    end
    gone = more
  end
  return made(f.live, facts, paths, if next(lens) == nil then NO_LENS else lens end, f.unset, f.unsets, gone)
end

function Flow.assign(f: Flow.State, id: integer, why: Scopes.Place?): Flow.State
  local g = without(f, id, why)
  if g.unset[id] == true then
    local unset = copy_unset(g.unset)
    unset[id] = nil
    return made(g.live, g.facts, g.paths, g.lens, unset, g.unsets - 1, g.gone)
  end
  return g
end

function Flow.declare(f: Flow.State, id: integer, unset: boolean): Flow.State
  local g = without(f, id, nil)
  local was = g.unset[id] == true
  if was == unset then
    return g
  end
  local out = copy_unset(g.unset)
  if unset then out[id] = true else out[id] = nil end
  return made(g.live, g.facts, g.paths, g.lens, out, g.unsets + (if unset then 1 else -1 end), g.gone)
end

function Flow.assigned(f: Flow.State, id: integer): Flow.State
  if f.unset[id] ~= true then
    return f
  end
  local unset = copy_unset(f.unset)
  unset[id] = nil
  return made(f.live, f.facts, f.paths, f.lens, unset, f.unsets - 1, f.gone)
end

function Flow.enter(f: Flow.State, unfixed: {integer: boolean}?): Flow.State
  local facts = f.facts
  local paths = f.paths
  if unfixed ~= nil and facts.count > 0 then
    local doomed: mut {string} = {}
    for k in pairs(flat(facts)) do
      if unfixed[Flow.root(k)] == true then
        doomed[#doomed + 1] = k
      end
    end
    visited = visited + facts.count
    if #doomed > 0 then
      facts = drop(facts, doomed)
      for _, k in ipairs(doomed) do
        if is_path(k) then
          paths = paths - 1
        end
      end
    end
  end
  -- Surrounding arrays may have different lengths when the function runs, so it starts with no length facts.
  return made(true, facts, paths, NO_LENS, NO_UNSET, 0, NO_GONE)
end

function Flow.forget_lengths(f: Flow.State): Flow.State
  if next(f.lens) == nil then
    return f
  end
  return made(f.live, f.facts, f.paths, NO_LENS, f.unset, f.unsets, f.gone)
end

function Flow.forget(f: Flow.State): Flow.State
  if f.facts.count == 0 and next(f.lens) == nil then
    return f
  end
  return made(f.live, NONE, 0, NO_LENS, f.unset, f.unsets, f.gone)
end

--- The earlier of two places.
local function earlier(a: Scopes.Place, b: Scopes.Place): Scopes.Place
  return if b.offset < a.offset then b else a end
end

--- Returns the combined fact [`Flow.join`] keeps from `fa` and `fb` (a key's facts on the two edges), or nil.
local function met(fa: Flow.Fact, fb: Flow.Fact, unite: function(Type, Type): Type,
                   covers: function(Type, Type): boolean): Flow.Fact?
  local t = fa.type
  if fb.type ~= t then
    t = unite(t, fb.type)
  end
  if t == fa.type and fa.declared == fb.declared then
    return fa
  elseif not covers(fa.declared, t) then
    return { type = t, declared = fa.declared }
  end
  return nil
end

--- Returns the facts held in both `a` and `b` as [`Flow.join`] keeps them, the total count, and the path count. Walks
--- the smaller state, so joining a large state with a small one costs only the smaller size.
local function meet_facts(a: Flow.Facts, b: Flow.Facts, unite: function(Type, Type): Type,
                          covers: function(Type, Type): boolean): {string: Flow.Fact}, integer, integer
  local out: mut {string: Flow.Fact} = {}
  local count = 0
  local paths = 0
  local fewer = if a.count <= b.count then a else b end
  visited = visited + fewer.count
  for key in pairs(flat(fewer)) do
    local fa = lookup(a, key)
    local fb = lookup(b, key)
    if fa ~= nil and fb ~= nil then
      local fact = met(fa, fb, unite, covers)
      if fact ~= nil then
        out[key] = fact
        count = count + 1
        if is_path(key) then
          paths = paths + 1
        end
      end
    end
  end
  return out, count, paths
end

local function meet(a: {string: Flow.Fact}, b: {string: Flow.Fact}, unite: function(Type, Type): Type,
                    covers: function(Type, Type): boolean): {string: Flow.Fact}, integer
  local out: mut {string: Flow.Fact} = {}
  local paths = 0
  local walked = 0
  for key, fa in pairs(a) do
    walked = walked + 1
    local fb = b[key]
    if fb ~= nil then
      local fact = met(fa, fb, unite, covers)
      if fact ~= nil then
        out[key] = fact
        if is_path(key) then
          paths = paths + 1
        end
      end
    end
  end
  visited = visited + walked
  return out, paths
end

function Flow.join(a: Flow.State, b: Flow.State, unite: function(Type, Type): Type,
                   covers: function(Type, Type): boolean): Flow.State
  if a == b then
    return a
  elseif not a.live and b.live then
    return b
  elseif a.live and not b.live then
    return a
  end
  local facts = a.facts
  local paths = a.paths
  if a.facts ~= b.facts then
    local kept, count, kept_paths = meet_facts(a.facts, b.facts, unite, covers)
    facts = one_level(kept, count)
    paths = kept_paths
  end
  local lens = meet(a.lens, b.lens, unite, covers)
  local unset = a.unset
  local unsets = a.unsets
  if b.unsets > 0 then
    -- A copy, made when `b` first adds to what `a` holds.
    local both: mut {integer: boolean}? = nil
    for id in pairs(b.unset) do
      if a.unset[id] ~= true then
        local grown: mut {integer: boolean} = both or copy_unset(a.unset)
        grown[id] = true
        both = grown
        unsets = unsets + 1
      end
    end
    unset = both or unset
  end
  local gone: mut {string: Scopes.Place} = {}
  local function note(key: string, place: Scopes.Place)
    if lookup(facts, key) == nil and lens[key] == nil then
      local held = gone[key]
      gone[key] = if held ~= nil then earlier(held, place) else place end
    end
  end
  local noted = 0
  for key, place in pairs(a.gone) do
    note(key, place)
    noted = noted + 1
  end
  for key, place in pairs(b.gone) do
    note(key, place)
    noted = noted + 1
  end
  visited = visited + noted
  return made(a.live, facts, paths, if next(lens) == nil then NO_LENS else lens end,
    unset, unsets, if next(gone) == nil then NO_GONE else gone end)
end

--- Whether `a` and `b` hold the same places, narrowed to the same types.
local function same_facts(a: {string: Flow.Fact}, b: {string: Flow.Fact}): boolean
  local count = 0
  for key, fa in pairs(a) do
    local fb = b[key]
    if fb == nil or fb.type ~= fa.type then
      return false
    end
    count = count + 1
  end
  for _ in pairs(b) do
    count = count - 1
  end
  return count == 0
end

function Flow.same(a: Flow.State, b: Flow.State): boolean
  if a == b then
    return true
  elseif a.live ~= b.live or a.unsets ~= b.unsets then
    return false
  end
  -- Charged up front so early exits do not make the count depend on `pairs` iteration order.
  visited = visited + a.facts.count + b.facts.count
  if a.facts.count ~= b.facts.count or not same_facts(flat(a.facts), flat(b.facts)) or not same_facts(a.lens, b.lens) then
    return false
  end
  for id in pairs(a.unset) do
    if b.unset[id] ~= true then
      return false
    end
  end
  return true
end

return Flow
