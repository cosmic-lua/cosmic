--- Makes the types and the declarations of a store ([`lang.types`]): one object for equal types, the normal form of a
--- union, and the checks of a declaration's body.

local Lexer = require("lang.lexer")
local type TypeForms = require("lang.type_forms")
local type Union = TypeForms.Union
local type Type = TypeForms.Type
local type Store = TypeForms.Store
local type Decl = TypeForms.Decl
local type Alt = TypeForms.Alt
local type Body = TypeForms.Body
local type Atom_tag = TypeForms.Atom_tag
local TypeFacts = require("lang.type_facts")
local TypeShow = require("lang.type_show")
local TypeText = require("lang.type_text")

local record Gathered
  members: mut {Type}
  seen: mut {integer: boolean}
  mut nilable: boolean
  mut any: boolean
  mut invalid: boolean
end

local record Keyed
  text: string
  alt: Alt
end

local record TypeIntern
  MAX_DEPTH: integer
  type Keyed = Keyed
end

--- The maximum nesting depth of a type, in a store and in text being decoded, with the innermost type counting as
--- one. Bounds every recursion over a type so that no type or text exhausts the stack.
local MAX_DEPTH <const> = 1000
TypeIntern.MAX_DEPTH = MAX_DEPTH

--- The maximum value of a weight.
local WEIGHT_CAP <const> = 1 << 40

--- The names of the primitive types, which no declaration takes.
local PRIMITIVE_NAMES <const>: {string: boolean} = {
  integer = true, number = true, string = true, boolean = true, ["true"] = true, ["false"] = true,
  ["nil"] = true, never = true, any = true, invalid = true, thread = true,
}

-- The store -------------------------------------------------------------------

function TypeIntern.owned(store: Store, t: Type)
  if t.owner ~= store.owner and (t.owner == 0 or t.owner ~= store.base) then
    error("types: a type of another store, or one that a refused decode took back", 3)
  end
end

--- Sets the flags of `t` from the types it is made of: how many binders outside it its variables
--- reach, whether a view of it differs, how many types its text has and how deeply it nests.
local function measure(t: Type)
  local open, changes, weight, height = 0, false, 1, 0
  for _, part in ipairs(TypeFacts.parts_of(t)) do
    open = math.max(open, part.open)
    changes = changes or part.has_mut
    weight = math.min(WEIGHT_CAP, weight + part.weight)
    height = math.max(height, part.height)
  end
  if (t.tag == "var") then
    open = t.depth + 1
  elseif (t.tag == "array") then
    changes = changes or t.mut
  elseif (t.tag == "map") then
    changes = changes or t.mut
  elseif (t.tag == "fn") then
    -- The function's own variables are bound by it.
    open = if #t.tparams > 0 then math.max(0, open - 1) else open end
  end
  -- A view does not reach through a named type or a function.
  t.open = open
  t.has_mut = changes and not ((t.tag == "named") or (t.tag == "fn"))
  t.weight = weight
  t.height = height + 1
end

--- Returns the unique type in `store` with the parts of `candidate`, or numbers and stores `candidate` itself if it
--- is new.
function TypeIntern.intern(store: Store, candidate: Type): Type
  local key = TypeText.render(candidate, TypeText.id_text)
  local found = store.interned[key]
  if found ~= nil then
    return found
  end
  local under = store.under
  if under ~= nil then
    local held = under.interned[key]
    if held ~= nil then
      return held
    end
  end
  measure(candidate)
  if candidate.height > MAX_DEPTH then
    -- [`lang.declarations`] turns a type that would nest this deep into `invalid` before calling here.
    error("types: a type nested deeper than " .. tostring(MAX_DEPTH), 3)
  end
  store.count = store.count + 1
  candidate.id = store.count
  store.types[store.count] = candidate
  store.interned[key] = candidate
  return candidate
end

function TypeIntern.atom_of(store: Store, name: Atom_tag): Type
  local found = store.atoms[name]
  if found == nil then
    error("types: no atom named " .. tostring(name), 2)
  end
  return found
end

--- Adds `m` (or its members if `m` is a union) to `g`.
local function gather(g: Gathered, m: Type)
  if (m.tag == "union") then
    for _, inner in ipairs(m.members) do
      gather(g, inner)
    end
    if m.nilable then
      g.nilable = true
    end
  elseif (m.atom == true) and (m.tag == "nil" or m.tag == "any" or m.tag == "invalid" or m.tag == "never") then
    local tag = m.tag
    if tag == "nil" then
      g.nilable = true
    elseif tag == "any" then
      g.any = true
    elseif tag == "invalid" then
      g.invalid = true
    end
  elseif g.seen[m.id] ~= true then
    g.seen[m.id] = true
    g.members[#g.members + 1] = m
  end
end

local function by_digest(a: Type, b: Type): boolean
  return TypeText.digest_text(a) < TypeText.digest_text(b)
end

function TypeIntern.union_of(store: Store, members: {Type}): Type
  local g: Gathered = { members = {}, seen = {}, nilable = false, any = false, invalid = false }
  for _, m in ipairs(members) do
    TypeIntern.owned(store, m)
    gather(g, m)
  end
  if g.invalid then
    return store.invalid
  end
  if g.any then
    return store.any
  end
  local seen = g.seen
  local yes, no = TypeIntern.atom_of(store, "true"), TypeIntern.atom_of(store, "false")
  if seen[yes.id] == true and seen[no.id] == true and seen[store.boolean.id] ~= true then
    seen[store.boolean.id] = true
    g.members[#g.members + 1] = store.boolean
  end
  local has_number, has_string, has_boolean = seen[store.number.id], seen[store.string.id], seen[store.boolean.id]
  local has_integer = seen[store.integer.id]
  local kept: mut {Type} = {}
  for _, m in ipairs(g.members) do
    local covered = false
    if has_number == true and m.id == store.integer.id then
      covered = true
    elseif has_boolean == true and (m.id == yes.id or m.id == no.id) then
      covered = true
    elseif has_string == true and (m.tag == "named") and m.decl.kind == "enum" then
      covered = true
    elseif (has_number == true or has_integer == true) and (m.tag == "named") then
      covered = m.decl.kind == "integer_enum"
    end
    if not covered then
      kept[#kept + 1] = m
    end
  end
  if #kept == 0 then
    return if g.nilable then store.atoms["nil"] or store.never else store.never end
  end
  if #kept == 1 and not g.nilable then
    return kept[1]
  end
  -- The members often come from a union and are already in order. Checking first avoids sorting them.
  local ordered = true
  local last = ""
  for _, m in ipairs(kept) do
    local d = TypeText.digest_text(m)
    if d < last then
      ordered = false
      break
    end
    last = d
  end
  if not ordered then
    table.sort(kept, by_digest)
  end
  local union: Union = {
    tag = "union", atom = false, id = 0, owner = store.owner, digest = "", open = 0, has_mut = false,
    weight = 1, height = 1,
    members = kept, nilable = g.nilable,
  }
  return TypeIntern.intern(store, union)
end

--- Returns the key for a path in the store's tables. It prefixes `module` with its length so no two module-and-name
--- pairs produce the same key.
function TypeIntern.path_key(module: string, name: string): string
  return tostring(#module) .. ":" .. module .. name
end

--- Checks variables in `t` at `level` binders deep that target the enclosing binder of `count` parameters. Returns a
--- reason if one has no matching parameter, or "" otherwise. `seen` holds what was visited.
function TypeIntern.unbound(t: Type, level: integer, count: integer, seen: mut {string: boolean}): string
  if t.open <= level then
    return ""
  end
  local mark = tostring(t.id) .. ":" .. tostring(level)
  if seen[mark] == true then
    return ""
  end
  seen[mark] = true
  if (t.tag == "var") then
    if t.depth == level and t.index >= count then
      return "the variable " .. tostring(t.depth) .. " " .. tostring(t.index) .. " names a type parameter past its binder's count of " .. tostring(count)
    end
    return ""
  end
  local inside = level + (if ((t.tag == "fn") and #t.tparams > 0) then 1 else 0 end)
  for _, part in ipairs(TypeFacts.parts_of(t)) do
    local why = TypeIntern.unbound(part, inside, count, seen)
    if why ~= "" then
      return why
    end
  end
  return ""
end

--- Raises if `bound` is not a valid type parameter bound: a built-in bound, or a named interface with no
--- arguments.
function TypeIntern.bound_ok(store: Store, bound: Type)
  TypeIntern.owned(store, bound)
  if TypeFacts.builtin_bound(bound) then
    return
  end
  if not ((bound.tag == "named")) or bound.decl.kind ~= "interface" or #bound.args > 0 then
    error("types: a type parameter is bounded by an interface with no arguments, or by `Ordered`, `Numeric`, `Key` or `Some`, not " ..
        TypeShow.display(bound), 3)
  end
end

--- Returns `alt` as `store` keeps it, or nil if it contains `never` and is not a list.
function TypeIntern.normal_alt(store: Store, alt: Alt): Alt?
  local items: mut {Type} = {}
  for i, item in ipairs(alt.items) do
    TypeIntern.owned(store, item)
    if item.tag == "never" then
      return nil
    end
    items[i] = item
  end
  local tail = alt.tail
  if tail ~= nil then
    TypeIntern.owned(store, tail)
    if tail.tag == "never" then
      tail = nil
    end
  end
  return { items = items, tail = tail }
end

-- Declarations ------------------------------------------------------------------

--- Returns true if `s` is a name as the lexer reads one.
local function is_name(s: string): boolean
  return s:match("^[A-Za-z_][A-Za-z0-9_]*$") ~= nil
end

--- Returns true if `s` can name a declaration or a type parameter: a name the lexer does not reserve.
local function is_binding_name(s: string): boolean
  return is_name(s) and Lexer.reserved[s] ~= true
end

function TypeIntern.declaration_name(module: string, names: {string}): string
  if module == "" or utf8.len(module) == nil then
    error("types: a declaration is in a module whose name is UTF-8 and not empty", 3)
  end
  if #names == 0 then
    error("types: a declaration has a name", 3)
  end
  if #names == 1 and PRIMITIVE_NAMES[names[1]] == true then
    error("types: " .. names[1] .. " is a primitive type, which no declaration takes", 3)
  end
  for _, n in ipairs(names) do
    if not is_binding_name(n) then
      error("types: a declaration's name is a name the lexer reads and does not reserve, not " .. string.format("%q", n), 3)
    end
  end
  return table.concat(names, ".")
end

--- Records `decl`'s state before a decode changes it, so a failed decode can restore it.
local function note(store: Store, decl: Decl)
  if store.transactions > 0 then
    store.journal[#store.journal + 1] = { what = "decl", decl = decl, arity = decl.arity }
  end
end

--- Records on `decl` how many type arguments a use takes.
function TypeIntern.set_arity(store: Store, decl: Decl, arity: integer)
  local held = decl.arity
  if held == arity then
    return
  end
  if held ~= nil then
    error("types: " .. decl.name .. " takes " .. tostring(held) .. " type arguments, not " .. tostring(arity), 3)
  end
  if decl.owner ~= store.owner then
    -- A declaration of the store this one is layered on is shared with every other store layered on it.
    error("types: " .. decl.name .. " is declared in the store this one is layered on, and is not changed here", 3)
  end
  for _, use in ipairs(store.pending[TypeIntern.path_key(decl.module, decl.name)] or {}) do
    if #use.args ~= arity then
      error("types: " .. decl.name .. " takes " .. tostring(arity) .. " type arguments, not " .. tostring(#use.args), 3)
    end
  end
  note(store, decl)
  decl.arity = arity
end

function TypeIntern.literal_of(store: Store, value: string): Type
  local name = TypeFacts.literal_name(value)
  local decl = store:declare("enum", TypeFacts.LITERALS, { name }, 0)
  if decl.body == nil then
    store:define(decl, { tparams = {}, supers = {}, fields = {}, methods = {}, values = { value } })
  end
  return store:named(decl)
end

--- Returns `body` as `store` keeps it: copied, with each omittable field typed `T?`. Raises if `body` does not suit
--- `decl`, or if it lists `decl` itself.
function TypeIntern.normal_body(store: Store, decl: Decl, body: Body): Body
  local is_enum = decl.kind == "enum" or decl.kind == "integer_enum"
  local is_alias = decl.kind == "alias"
  if is_enum and (#body.tparams > 0 or #body.supers > 0 or #body.fields > 0 or #body.methods > 0 or
      body.array ~= nil) then
    error("types: an enum holds values and nothing else", 3)
  end
  if is_alias and (#body.tparams > 0 or #body.supers > 0 or #body.fields > 0 or #body.methods > 0 or
      body.array ~= nil or #body.values > 0 or body.alias == nil) then
    error("types: an alias holds the type it names and nothing else", 3)
  end
  if not is_alias and body.alias ~= nil then
    error("types: only an alias names a type", 3)
  end
  if not is_enum and #body.values > 0 then
    error("types: only an enum holds values", 3)
  end
  local numbers = body.numbers
  if numbers ~= nil and (decl.kind ~= "integer_enum" or #numbers ~= #body.values) then
    error("types: only an integer enum holds numbers, one for each of its values", 3)
  end
  local made: Body = { tparams = {}, supers = {}, fields = {}, methods = {}, values = {} }
  local roots: mut {Type} = {}
  for _, tp in ipairs(body.tparams) do
    local bound = tp.bound
    if bound ~= nil then
      TypeIntern.bound_ok(store, bound)
      roots[#roots + 1] = bound
    end
    if not is_binding_name(tp.name) then
      error("types: a type parameter's name is a name the lexer reads and does not reserve, not " ..
          string.format("%q", tp.name), 3)
    end
    made.tparams[#made.tparams + 1] = { name = tp.name, bound = bound }
  end
  for _, super in ipairs(body.supers) do
    TypeIntern.owned(store, super)
    if super.tag ~= "named" then
      error("types: a declaration lists named types after `is`", 3)
    end
    made.supers[#made.supers + 1] = super
    roots[#roots + 1] = super
  end
  local through = TypeFacts.listing_cycle(decl, made.supers)
  if through ~= nil then
    error("types: " .. decl.name .. " lists itself" ..
        (if through ~= decl then ", through " .. through.name else "" end), 3)
  end
  for _, field in ipairs(body.fields) do
    TypeIntern.owned(store, field.type)
    local omittable = field.omittable == true
    local t = if omittable then store:optional(field.type) else field.type end
    made.fields[#made.fields + 1] = { name = field.name, type = t, mut = field.mut == true, omittable = omittable,
      params = field.params }
    roots[#roots + 1] = t
  end
  local array = body.array
  if array ~= nil then
    TypeIntern.owned(store, array)
    made.array = array
    made.array_mut = body.array_mut
    roots[#roots + 1] = array
  end
  for _, method in ipairs(body.methods) do
    TypeIntern.owned(store, method.type)
    if method.type.tag ~= "fn" then
      error("types: a method is a function", 3)
    end
    if not is_name(method.name) then
      error("types: a method's name is a name the lexer reads, not " .. string.format("%q", method.name), 3)
    end
    made.methods[#made.methods + 1] = { name = method.name, type = method.type, params = method.params }
    roots[#roots + 1] = method.type
  end
  local named = body.alias
  if named ~= nil then
    TypeIntern.owned(store, named)
    made.alias = named
    roots[#roots + 1] = named
  end
  local seen: mut {string: boolean} = {}
  for _, v in ipairs(body.values) do
    if seen[v] == true then
      error("types: the enum " .. decl.name .. " lists " .. v .. " twice", 3)
    end
    seen[v] = true
    made.values[#made.values + 1] = v
  end
  if numbers ~= nil then
    local taken: mut {integer: boolean} = {}
    local copied: mut {integer} = {}
    for _, n in ipairs(numbers) do
      if taken[n] == true then
        error("types: the integer enum " .. decl.name .. " stands for " .. tostring(n) .. " twice", 3)
      end
      taken[n] = true
      copied[#copied + 1] = n
    end
    made.numbers = copied
  end
  if body.schema ~= nil then
    if decl.kind ~= "class" then
      error("types: only a class holds a schema", 3)
    end
    made.schema = body.schema
  end
  -- The only binder a variable of the body may name is the declaration's own.
  local checked: mut {string: boolean} = {}
  for _, root in ipairs(roots) do
    if root.open > 1 then
      error("types: " .. TypeShow.display(root) .. " in " .. decl.name .. " names a variable of no binder", 3)
    end
    local why = TypeIntern.unbound(root, 0, #made.tparams, checked)
    if why ~= "" then
      error("types: " .. why .. " in " .. decl.name, 3)
    end
  end
  return made
end

--- Gives `body` to a bodiless `decl`, after checking uses made of `decl` before its parameters were known.
function TypeIntern.give_body(store: Store, decl: Decl, body: Body)
  local held = decl.arity
  if held ~= nil and held ~= #body.tparams then
    error("types: " .. decl.name .. " takes " .. tostring(held) .. " type arguments, not " .. tostring(#body.tparams), 3)
  end
  local key = TypeIntern.path_key(decl.module, decl.name)
  for _, use in ipairs(store.pending[key] or {}) do
    if #use.args ~= #body.tparams then
      error("types: " .. decl.name .. " takes " .. tostring(#body.tparams) .. " type arguments, not " .. tostring(#use.args), 3)
    end
  end
  local settled = store.pending[key]
  if settled ~= nil then
    store.pending[key] = nil
    if store.transactions > 0 then
      store.journal[#store.journal + 1] = { what = "pending", key = key, list = settled }
    end
  end
  note(store, decl)
  decl.arity = #body.tparams
  decl.body = body
end

return TypeIntern
