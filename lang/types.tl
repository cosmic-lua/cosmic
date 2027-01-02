--- The type store of the checker. It defines the forms a type takes, a [`Store`] that interns them so equal types are
--- one object and equality is `==`, the normal form of a union, the spelling of a type in the grammar's own words
--- (what an error prints), and the canonical text a type uses across processes.
---
--- **Forms.** An [`Atom`] is `integer`, `number`, `string`, `boolean`, `true`, `false`, `nil`, `never`, `any` or
--- `invalid`. The other forms are a [`Named`] type (a declaration and its arguments), an [`Array`] `{T}` or `mut
--- {T}`, a [`Map`] `{K: V}` or `mut {K: V}`, a [`Union`] (which also holds `T?`), a function ([`Fn`]) and a type
--- variable ([`Var`]). A type is immutable to a reader. The fields absent at construction are `mut`, and only this
--- module and its parts write them: `digest`, which [`Types.digest`] fills once, and `id`, `owner` and the measures a
--- store sets when it interns the type. Each form is identified by its `tag`.
---
--- **Parts.** The forms are declared in [`lang.type_forms`]. [`lang.type_facts`] answers what one type is,
--- [`lang.type_show`] spells it, [`lang.type_text`] writes its canonical text and [`lang.type_reader`] reads that text,
--- and [`lang.type_intern`] makes the types of a store. Another module uses them through this one.
---
--- **Identity.** A structural form is interned by its parts, so a store holds one `{integer}`. A named type is its
--- declaration's path and its arguments. [`Store.declare`] creates a [`Decl`] and [`Store.define`] gives it a body. A
--- type never unfolds that body, so a record that mentions itself is a type like any other. A type belongs to the
--- store that made it, and a constructor refuses a part from another store.
---
--- **Checks.** The store raises when a type violates a check it can enforce at construction:
---
--- - a named type whose argument count does not match its declaration (a use created before the count is known is
---   checked when [`Store.define`] sets it)
--- - a variable that refers to a type parameter its binder lacks (checked when a function type or declaration holds
---   it)
--- - a bound that is not an interface used with no arguments
--- - a declaration that lists itself directly or through the declarations it lists
--- - a type that nests past [`Types.max_depth`]
---
--- The remaining checks in "declarations" in the plan (agreement, tags, keys, dense arrays, distinct names) belong to
--- [`lang.declarations`]. That module lowers the syntax tree's declarations, refuses with an error instead of
--- raising, and turns a type that nests too deep into `invalid`.
---
--- **Union normal form.** [`Store.union`] flattens nested unions, drops `never` and duplicates, keeps `nil` as a flag
--- beside the other members, and lets `any` absorb the rest (`invalid` absorbs `any`). These collapse: `integer` into
--- `number`, an enum into `string`, an integer enum into `integer` or `number`, and `true` with `false` into
--- `boolean`. A union of one member is that member, and a union of no members and a nil flag is `nil`. The members
--- are in the order of their [`Types.digest`], which depends on structure alone, so the order is the same in every
--- store. No other subsumption is searched for.
---
--- **A declaration as a value.** The name of a record, class or userdata record used as a value (`Circle.make()`,
--- `require("m")`) is the table of its functions, not an instance of it. It is a [`Named`] with `value` set, written
--- `(val ...)` in the text. It is a type of its own, below only itself, so `local c: Circle = Circle` is refused.
---
--- **Type variables.** A variable is `(depth, index)`: `index` is the position in a binder's list of type parameters,
--- and `depth` counts the binders between the variable and its own, 0 for the nearest. Only a function type with type
--- parameters or a declaration with them is a binder. Two spellings of one generic signature are one type, and a
--- closed type is the same wherever it stands. `open` counts how many binders outside a type its variables reach.
---
--- **Functions.** A function type holds no parameter names. Those stay in the syntax tree, so a signature is the same
--- type regardless of its parameter names. A field or method stores its declared parameter names beside its type
--- ([`Field.params`]) for messages to show. A function's returns are a set of alternatives, kept without repeats and
--- in digest order. Display names an omittable parameter `p<position>` if it was given no name.
---
--- **Text.** [`Types.encode`] writes a type as canonical text, an S-expression that names a declaration by its path.
--- [`Store.decode`] reads that text into any store in normal form, regardless of how the text was written. Equal
--- types have equal text, so the text can be hashed or compared:
---
---     (array (ref "cosmic.stream" "Stream.Reader"))   {Stream.Reader}
---     (val "cosmic.stream" "Stream")                  the declaration Stream used as a value
---     (mmap string (union (ref "sys" "Fd") nil))      mut {string: Fd?}
---     (fn (tp Ordered) ((var 0 0)) (rets ((var 0 0))))
---                                                     function<T is Ordered>(T): T
---     (fn (tp) () (rets (true string) (false any)))
---                                         function(): (true, string) | (false, any)
---
--- A declaration has text of its own ([`Types.encode_declaration`]). When a decoder meets a path its store lacks, it
--- asks the store's [`Loader`] for that declaration and accepts the result only if it matches that path. Text is
--- UTF-8. A decoder refuses non-UTF-8 text, text that nests past 1000 types (across the declarations a loader
--- returns), and any declaration without a body. A refused decode leaves the store unchanged and gives the reason in
--- a message that begins `types:`.

local type TypeForms = require("lang.type_forms")
local TypeFacts = require("lang.type_facts")
local TypeShow = require("lang.type_show")
local TypeText = require("lang.type_text")
local TypeIntern = require("lang.type_intern")
local TypeReader = require("lang.type_reader")

local record Types
  --- The kind of a declaration.
  type DeclKind = TypeForms.DeclKind
  --- Fields shared by every type besides its tag.
  type Base = TypeForms.Base
  --- The tag of an [`Atom`].
  type Atom_tag = TypeForms.Atom_tag
  --- A type with no parts, such as `integer` or `nil`, or a built-in bound of a type parameter.
  type Atom = TypeForms.Atom
  --- A use of a declaration and its type arguments, or the declaration itself as a value.
  type Named = TypeForms.Named
  --- `{T}`, or `mut {T}` when `mut` is true.
  type Array = TypeForms.Array
  --- `{K: V}`, or `mut {K: V}` when `mut` is true.
  type Map = TypeForms.Map
  --- Two or more types, or one type and `nil`.
  type Union = TypeForms.Union
  --- A type variable ([`Types`] has the numbering).
  type Var = TypeForms.Var
  --- A type parameter of a function type, with its bound.
  type TParam = TypeForms.TParam
  --- A parameter.
  type Param = TypeForms.Param
  --- One value list a function may return.
  type Alt = TypeForms.Alt
  --- The parts [`Store.fn`] builds a function type from.
  type FnSpec = TypeForms.FnSpec
  --- A function type.
  type Fn = TypeForms.Fn
  --- A type: one of the forms.
  type Type = TypeForms.Type
  --- A field of a declaration.
  type Field = TypeForms.Field
  --- A method of a class or a userdata record.
  type Method = TypeForms.Method
  --- A type parameter of a declaration.
  type DeclParam = TypeForms.DeclParam
  --- The contents of a declaration besides its path.
  type Body = TypeForms.Body
  --- A declaration.
  type Decl = TypeForms.Decl
  --- Returns the text of the declaration at a path ([`Types.encode_declaration`]), or nil if no declaration exists there.
  type Loader = TypeForms.Loader
  --- What a store change made by a decode was.
  type UndoKind = TypeForms.UndoKind
  --- A store change made by a decode, to undo if the decode fails.
  type Undo = TypeForms.Undo
  --- The types of one check.
  type Store = TypeForms.Store

  --- Returns a new store for a check. `loader` is called for any declaration that decoding encounters and the store
  --- lacks.
  new: function(loader?: Loader): Store
  --- Returns a store layered on `base`. The new store holds the types and declarations of `base` as its own and
  --- creates new ones itself, so `base` is not written to again. `base` takes no new types after it is layered on and
  --- is not layered on another store itself. Lowered once, the declarations of the globals serve every build that
  --- layers a store on them.
  layer: function(base: Store): Store
  --- Returns true if a store with owner `owner` holds a type or declaration owned by `held` (either its own or that
  --- of the store it is layered on).
  holds: function(owner: integer, held: integer): boolean
  --- Returns the number of times any store has taken back types or declarations through a refused decode or a forget.
  --- A memo of what a type reads as records this count when created and is dropped once the count changes, because an
  --- id, type, or body it read may then be gone.
  taken_back: function(): integer

  --- The maximum nesting depth of a type in a store and in text being decoded. The innermost type counts as one. A
  --- constructor raises for a type that would nest deeper.
  max_depth: integer

  --- Removes `decls` from `store`, along with every type that names any of them (such as an array of a declaration in
  --- `decls` or a function that takes one). A later [`Store.declare`] at the same path creates a new declaration and
  --- finds no type from the old declaration. The caller also forgets every declaration whose body names one of
  --- `decls`. Any type held by a kept declaration that names a forgotten declaration is dead, and a constructor
  --- refuses it as a type from another store. The ids of forgotten types are not reused, so a judge's memory of them
  --- is unreachable and nothing more. Raises if a decode is open.
  forget: function(store: Store, decls: {Decl})

  --- What [`Types.held`] counts.
  record Held
    live: integer
    dead: integer
  end

  --- Returns the number of types `store` still holds: types it owns (`live`), and types removed by [`Types.forget`]
  --- that something else still references or that the collector has not yet swept (`dead`). Because `store` holds its
  --- types weakly, an unreferenced type is in neither count once collected. A store layered on another counts only
  --- its own types. Reads each held type, as [`Types.forget`] does.
  held: function(store: Store): Held

  --- Returns the component types of `t`, in the order its text writes them: the arguments of a named type; the
  --- element, key, and value of a collection; the members of a union; and for a function, the bounds, parameters,
  --- rest, and each alternative's items and tail. A variable and an atom have no parts. The returned list may be the
  --- type's own and is not modified.
  parts: function(t: Type): {Type}

  --- Returns the types named by the parameters and results of `f`: [`Types.parts`] of `f` without the bounds.
  signature: function(f: Fn): {Type}

  --- Returns the declaration that lists `decl` among `supers` and the declarations they list, or nil if none does.
  --- Returns `decl` itself if one of `supers` is `decl`. A declaration with no body lists nothing, so a cycle appears
  --- when its last declaration is defined. [`Store.define`] raises for a body whose `supers` have a cycle.
  listing_cycle: function(decl: Decl, supers: {Type}): Decl?

  --- Unfolds one level of a recursive alias. For a [`Named`] of kind `alias`, returns the type its declaration names
  --- (which mentions the alias again only inside an array or a map). For any other type, or an alias with no body
  --- yet, returns `t` itself. A walk over a type does not call `unfold`, so the walk terminates without unfolding. A
  --- reader of a value calls `unfold` once when inspecting the value's form.
  unfold: function(t: Type): Type

  --- Returns true if no value of `t` is nil: each member, with each alias unfolded, is not `nil`, `any`, a type
  --- variable, `never`, `invalid`, or an alias whose body is not known yet. This distinguishes one list of a call
  --- from another that has `nil` at a position ([`lang.declarations`], [`lang.check`]).
  present: function(t: Type): boolean

  --- Returns the same result as [`present`], except a type variable for which `bounded` returns true is also treated
  --- as never nil. A type parameter with a bound takes only types that are never nil, because no bound holds `nil`.
  present_where: function(t: Type, bounded: function(v: Var): boolean): boolean

  --- Returns true if a value of `t` may be `false`: some member, with each alias unfolded, is `boolean`, `false`,
  --- `any`, a type variable, `invalid`, or an alias whose body is not known yet.
  may_be_false: function(t: Type): boolean

  --- Returns `t` in the grammar's own spelling, as an error prints it. `binders` lists the type parameters a free
  --- variable stands for, outermost first. `fns` maps a generic function's type id to the names it was declared with;
  --- it is shown with those names instead of letters if they are free. `params` lists the parameters of `t`, a
  --- function type, as a declaration wrote them ([`Field.params`]). `qualify` holds the names written with their
  --- modules before them ([`Types.clashing`]).
  display: function(t: Type, binders?: {{string}}, fns?: {integer: {string}}, params?: {string},
    qualify?: {string: boolean}): string

  --- Returns the names shared by declarations from different modules in `types`, or nil if no declarations share a
  --- name.
  clashing: function(types: {Type}): {string: boolean}?

  --- Returns the name of `decl`, with its module before it if `qualify` holds the name.
  spelled: function(decl: Decl, qualify?: {string: boolean}): string

  --- Returns the name display gives the type parameter at `index` (from 0) of a function type with no surrounding
  --- binder: a letter, or `P` followed by the index from the 27th.
  letter: function(index: integer): string

  --- Returns true if `t` is `Ordered`, `Numeric`, `Key` or `Some`, the bounds the language declares.
  builtin_bound: function(t: Type): boolean

  --- Returns true if a map may be keyed by `t`: `integer`, `string`, `boolean`, an enum, or a record, class,
  --- interface or userdata. Each is equal to a key by one rule only (the value, or the identity of the table or
  --- userdata). A type parameter is read by its bound, so it is not a map key here.
  keys_a_map: function(t: Type): boolean

  --- Returns true if `t` is `{any: any}`, the type of a table nothing is known about. It is read-only, never `mut`,
  --- and every table is an `{any: any}`.
  any_table: function(t: Type): boolean

  --- Returns true if `t` is a class that declares the method `name`, such as a metamethod (`__lt`, `__le`).
  declares_method: function(t: Type, name: string): boolean

  --- Returns true if `decl` is a record the checker inferred for a table literal of named items. Such a record is
  --- shown by its fields (`{ x: integer }`) and named `__literal` followed by a number.
  inferred_record: function(decl: Decl): boolean

  --- Returns the type of the single string `value`, written `"circle"`: an enum of that value alone, declared in
  --- [`Types.LITERALS`], and the same declaration in every store.
  literal: function(store: Store, value: string): Type

  --- Returns the string value of `t` if `t` is a string literal type (`"circle"`, [`Types.literal`]), or nil.
  literal_value: function(t: Type): string?

  --- The module that holds the single-value enums used for string literal types.
  LITERALS: string

  --- Returns the record written in braces with `fields` (`{a: A, b?: B}`). It is declared in [`Types.SHAPES`] under a
  --- name spelled from its fields, so any shape written with the same fields in any module and any store is the same
  --- declaration. The fields' types are closed (no type variables) and the fields are fixed.
  shape: function(store: Store, fields: {Field}): Type

  --- Returns true if `decl` is a record written in braces ([`Types.shape`]), which is shown by its fields.
  shape_record: function(decl: Decl): boolean

  --- The module that holds the records written in braces.
  SHAPES: string

  --- Returns the name of `decl` as a message writes it: its name, or the fields of a record written in braces
  --- (`{ n: integer, name: string }`).
  decl_name: function(decl: Decl): string

  --- Returns a phrase describing what meets the built-in bound `tag`, for a message: for example, "a number type, a
  --- string type, or a class that declares `__lt` and `__le`" for `Ordered`.
  bound_meets: function(tag: string): string

  --- Returns a suggested fix for a type parameter shown as `name` that must meet the bound `wanted`. A parameter that
  --- already has the bound `own` has no place for a second bound.
  bound_fix: function(name: string, wanted: string, own: string?): string

  --- Returns the type parameter names to keep for a generic function type when `held` has names from another
  --- declaration and a declaration gives `names`: `held` if the two agree, or `{}` (so display writes letters) if two
  --- declarations of one type differ, because a type does not say which declaration a value came from. TODO: name a
  --- value by its own declaration (the binding an expression reads), so that two functions of one type each keep
  --- their names; and keep the names of another module's generics, which this module's table lacks.
  kept_names: function(held: {string}?, names: {string}): {string}

  --- Returns the canonical text of `t`. Raises if the text contains more than 100,000 types: a type that shares its
  --- parts has the text of the tree it unfolds to.
  encode: function(t: Type): string

  --- Returns the canonical text of a defined declaration. Raises as [`Types.encode`] does.
  encode_declaration: function(decl: Decl): string

  --- Returns a hex string that depends on the structure of `t` alone, in every store: the first 32 hex digits of the
  --- SHA-256 of its canonical text with each part written as its own digest (a Merkle hash, so a shared part is
  --- hashed once). Union members are in the order of their digests.
  digest: function(t: Type): string
end

local type Atom = TypeForms.Atom
local type Named = TypeForms.Named
local type Array = TypeForms.Array
local type Map = TypeForms.Map
local type Var = TypeForms.Var
local type Fn = TypeForms.Fn
local type Type = TypeForms.Type
local type Store = TypeForms.Store
local type Decl = TypeForms.Decl
local type Alt = TypeForms.Alt
local type Param = TypeForms.Param
local type TParam = TypeForms.TParam
local type Body = TypeForms.Body
local type Atom_tag = TypeForms.Atom_tag
local type FnSpec = TypeForms.FnSpec
local type Loader = TypeForms.Loader
local type Keyed = TypeIntern.Keyed
local type Reader = TypeReader.Reader

local ATOMS <const>: {Atom_tag} = {
  "integer", "number", "string", "boolean", "true", "false", "nil", "never", "any", "invalid", "Ordered", "Numeric", "Key", "Some",
}

local counter = { stores = 0, taken_back = 0 }
--- Maps each layered store's owner to the owner of its base store ([`Types.layer`]).
local bases: mut {integer: integer} = {}

function Types.holds(owner: integer, held: integer): boolean
  return held == owner or (held ~= 0 and bases[owner] == held)
end

function Types.taken_back(): integer
  return counter.taken_back
end

function Types.held(self: Store): Types.Held
  local live, dead = 0, 0
  for id, t in pairs(self.types) do
    if id > #ATOMS then
      if t.owner == self.owner then
        live = live + 1
      else
        dead = dead + 1
      end
    end
  end
  return { live = live, dead = dead }
end

function Types.forget(self: Store, decls: {Decl})
  if self.transactions > 0 then
    error("types: a decode is open", 2)
  end
  local dead: mut {Decl: boolean} = {}
  for _, decl in ipairs(decls) do
    if decl.owner ~= self.owner then
      error("types: a declaration of another store", 2)
    end
    dead[decl] = true
  end
  if next(dead) == nil then
    return
  end
  -- A shape's declaration belongs to no module: it goes with each declaration its fields name, and with each shape
  -- that names it in turn.
  local function names_dead(t: Type): boolean
    if t.tag == "named" and dead[t.decl] == true then
      return true
    end
    for _, part in ipairs(TypeFacts.parts_of(t)) do
      if names_dead(part) then
        return true
      end
    end
    return false
  end
  local more = true
  while more do
    more = false
    for _, decl in ipairs(self.list) do
      local body = decl.body
      if dead[decl] ~= true and TypeFacts.shape_record(decl) and body ~= nil then
        for _, field in ipairs(body.fields) do
          if names_dead(field.type) then
            dead[decl] = true
            more = true
            break
          end
        end
      end
    end
  end
  -- A type is made after its parts, so one pass in the order of the ids finds every type that names a declaration. The
  -- store holds its types weakly: the pass reads the ids held, not every id ever given, so an edit's cost follows what
  -- is live.
  local ids: mut {integer} = {}
  for id, t in pairs(self.types) do
    if id > #ATOMS and t.owner == self.owner then
      ids[#ids + 1] = id
    end
  end
  table.sort(ids)
  local gone: mut {integer: boolean} = {}
  local forgotten: mut {Type} = {}
  for _, id in ipairs(ids) do
    local t = self.types[id]
    if t ~= nil then
      local names = t.tag == "named" and dead[t.decl] == true
      if not names then
        for _, part in ipairs(TypeFacts.parts_of(t)) do
          if gone[part.id] == true then
            names = true
            break
          end
        end
      end
      if names then
        gone[id] = true
        forgotten[#forgotten + 1] = t
      end
    end
  end
  counter.taken_back = counter.taken_back + 1
  for _, t in ipairs(forgotten) do
    self.interned[TypeText.render(t, TypeText.id_text)] = nil
    t.owner = 0
  end
  local kept: mut {Decl} = {}
  for _, decl in ipairs(self.list) do
    if dead[decl] == true then
      local key = TypeIntern.path_key(decl.module, decl.name)
      self.declared[key] = nil
      self.pending[key] = nil
      decl.owner = 0
    else
      kept[#kept + 1] = decl
    end
  end
  while #self.list > 0 do
    table.remove(self.list)
  end
  for _, decl in ipairs(kept) do
    self.list[#self.list + 1] = decl
  end
end

local function shape(store: Store, fields: {TypeForms.Field}): Type
  local sorted: mut {TypeForms.Field} = {}
  for _, f in ipairs(fields) do
    -- `a?: T?` is `a?: T`: a field that may be left out may be nil, and both are named the same.
    local t = if f.omittable == true and (f.type.tag == "union") and f.type.nilable then store:non_nil(f.type) else f.type end
    sorted[#sorted + 1] = { name = f.name, type = t, omittable = if f.omittable == true then true else nil end }
  end
  table.sort(sorted, function(a: TypeForms.Field, b: TypeForms.Field): boolean
    return a.name < b.name
  end)
  local decl = store:declare("record", TypeFacts.SHAPES, { TypeFacts.shape_name(TypeText.shape_fields_text(sorted)) }, 0)
  if decl.body == nil then
    store:define(decl, { tparams = {}, supers = {}, fields = sorted, methods = {}, values = {} })
  end
  return store:named(decl)
end

--- What a decode starts from, to return to if it fails.
local record Mark
  count: integer
  decls: integer
  journal: integer
  building: integer
  depth: integer
end

--- Reverts what the decode that began at `mark` added to `store`.
local function roll_back(store: Store, mark: Mark)
  for i = #store.journal, mark.journal + 1, -1 do
    local undo = store.journal[i]
    assert(undo ~= nil, "the journal holds an entry at each index to its length")
    local decl = undo.decl
    local key = undo.key
    local list = undo.list
    if undo.what == "decl" and decl ~= nil then
      decl.body = nil
      decl.arity = undo.arity
    elseif undo.what == "use" and key ~= nil then
      local uses = store.pending[key]
      if uses ~= nil then
        table.remove(uses)
        if #uses == 0 then
          store.pending[key] = nil
        end
      end
    elseif undo.what == "pending" and key ~= nil and list ~= nil then
      store.pending[key] = list
    end
    store.journal[#store.journal] = nil
  end
  -- Reverted items are marked dead. If a loader kept a type or declaration from a refused decode, the store refuses
  -- it instead of returning the next type that reuses its id.
  for i = #store.list, mark.decls + 1, -1 do
    local decl = store.list[i]
    assert(decl ~= nil, "the list holds a declaration at each index to its length")
    store.declared[TypeIntern.path_key(decl.module, decl.name)] = nil
    decl.owner = 0
    store.list[#store.list] = nil
  end
  for id = store.count, mark.count + 1, -1 do
    local t = store.types[id]
    if t ~= nil then
      store.interned[TypeText.render(t, TypeText.id_text)] = nil
      t.owner = 0
    end
    store.types[id] = nil
  end
  store.count = mark.count
  for i = #store.building_order, mark.building + 1, -1 do
    local path = store.building_order[i]
    assert(path ~= nil, "the order holds a path at each index to its length")
    store.building[path] = nil
    store.building_order[#store.building_order] = nil
  end
  store.depth = mark.depth
  counter.taken_back = counter.taken_back + 1
end

--- Runs `work`, which raises on refusal, and returns "" or the refusal message (beginning with `types:`). A refusal
--- leaves `store` as it was.
local function attempt(store: Store, work: function()): string
  local mark: Mark = {
    count = store.count, decls = #store.list, journal = #store.journal, building = #store.building_order,
    depth = store.depth,
  }
  store.transactions = store.transactions + 1
  local ok, why = pcall(function()
    work()
  end)
  store.transactions = store.transactions - 1
  if ok then
    if store.transactions == 0 then
      store.journal = {}
    end
    return ""
  end
  roll_back(store, mark)
  local message = tostring(why)
  local at = message:find("types: ", 1, true)
  if at == nil then
    return "types: " .. message
  end
  return message:sub(at)
end

-- The store ---------------------------------------------------------------------------

--- The Store that [`Types.new`] makes.
local class Made is TypeForms.Store
  function atom(self, name: Atom_tag): Type
    return TypeIntern.atom_of(self, name)
  end

  function array(self, element: Type, mutable?: boolean): Type
    TypeIntern.owned(self, element)
    local array: Array = {
      tag = "array", atom = false, id = 0, owner = self.owner, digest = "", open = 0, has_mut = false,
      weight = 1, height = 1,
      element = element, mut = mutable == true,
    }
    return TypeIntern.intern(self, array)
  end

  function map(self, key: Type, value: Type, mutable?: boolean): Type
    TypeIntern.owned(self, key)
    TypeIntern.owned(self, value)
    local map: Map = {
      tag = "map", atom = false, id = 0, owner = self.owner, digest = "", open = 0, has_mut = false,
      weight = 1, height = 1,
      key = key, value = value, mut = mutable == true,
    }
    return TypeIntern.intern(self, map)
  end

  function union(self, members: {Type}): Type
    return TypeIntern.union_of(self, members)
  end

  function optional(self, t: Type): Type
    TypeIntern.owned(self, t)
    if (t.tag == "union") and t.nilable then
      return t
    end
    return TypeIntern.union_of(self, { t, TypeIntern.atom_of(self, "nil") })
  end

  function non_nil(self, t: Type): Type
    TypeIntern.owned(self, t)
    if (t.atom == true) and t.tag == "nil" then
      return self.never
    elseif (t.tag == "union") and t.nilable then
      return TypeIntern.union_of(self, t.members)
    end
    return t
  end

  function var(self, depth: integer, index: integer): Type
    if math.type(depth) ~= "integer" or math.type(index) ~= "integer" or depth < 0 or index < 0 then
      error("types: a variable has a depth and an index of 0 or more", 2)
    end
    local var: Var = {
      tag = "var", atom = false, id = 0, owner = self.owner, digest = "", open = 0, has_mut = false,
      weight = 1, height = 1,
      depth = depth, index = index,
    }
    return TypeIntern.intern(self, var)
  end

  function named(self, decl: Decl, args?: {Type}, value?: boolean): Type
    if decl.owner ~= self.owner and (decl.owner == 0 or decl.owner ~= self.base) then
      error("types: a declaration of another store", 2)
    end
    local copied: mut {Type} = {}
    for i, a in ipairs(args or {}) do
      TypeIntern.owned(self, a)
      copied[i] = a
    end
    local arity = decl.arity
    if arity ~= nil and arity ~= #copied then
      error("types: " .. decl.name .. " takes " .. tostring(arity) .. " type arguments, not " .. tostring(#copied), 2)
    end
    local named: Named = {
      tag = "named", atom = false, id = 0, owner = self.owner, digest = "", open = 0, has_mut = false,
      weight = 1, height = 1,
      decl = decl, args = copied, value = value == true,
    }
    local made = TypeIntern.intern(self, named)
    if arity == nil and made == named then
      -- Checked when the declaration says how many it takes.
      local key = TypeIntern.path_key(decl.module, decl.name)
      local uses = self.pending[key] or {}
      uses[#uses + 1] = named
      self.pending[key] = uses
      if self.transactions > 0 then
        self.journal[#self.journal + 1] = { what = "use", key = key }
      end
    end
    return made
  end

  function fn(self, spec: FnSpec): Type
    local tparams: mut {TParam} = {}
    for i, tp in ipairs(spec.tparams or {}) do
      local bound = tp.bound
      if bound ~= nil then
        TypeIntern.bound_ok(self, bound)
      end
      tparams[i] = { bound = bound }
    end
    local params: mut {Param} = {}
    for i, p in ipairs(spec.params or {}) do
      TypeIntern.owned(self, p.type)
      local omittable = p.omittable == true
      params[i] = { type = if omittable then self:optional(p.type) else p.type end, omittable = omittable }
    end
    local rest = spec.rest
    if rest ~= nil then
      TypeIntern.owned(self, rest)
    end
    local keyed: mut {Keyed} = {}
    local given: {Alt} = spec.rets or { { items = {} } }
    for _, alt in ipairs(given) do
      local normal = TypeIntern.normal_alt(self, alt)
      if normal ~= nil then
        keyed[#keyed + 1] = { text = TypeText.render_alt(normal, TypeText.digest_text), alt = normal }
      end
    end
    table.sort(keyed, function(a: Keyed, b: Keyed): boolean
      return a.text < b.text
    end)
    local rets: mut {Alt} = {}
    local previous = ""
    for _, entry in ipairs(keyed) do
      if #rets == 0 or entry.text ~= previous then
        rets[#rets + 1] = entry.alt
        previous = entry.text
      end
    end
    local f: Fn = {
      tag = "fn", atom = false, id = 0, owner = self.owner, digest = "", open = 0, has_mut = false,
      weight = 1, height = 1,
      tparams = tparams, params = params, rest = rest, rets = rets,
    }
    if #tparams > 0 then
      -- Check that every variable bound by `f`, anywhere in `f`, names one of its type parameters.
      local seen: mut {string: boolean} = {}
      for _, part in ipairs(TypeFacts.parts_of(f)) do
        local why = TypeIntern.unbound(part, 0, #tparams, seen)
        if why ~= "" then
          error("types: " .. why, 2)
        end
      end
    end
    return TypeIntern.intern(self, f)
  end

  function size(self): integer
    return self.count
  end

  function declare(self, kind: TypeForms.DeclKind, module: string, names: {string}, arity?: integer): Decl
    if arity ~= nil and (math.type(arity) ~= "integer" or arity < 0) then
      error("types: a declaration takes 0 or more type arguments", 2)
    end
    local name = TypeIntern.declaration_name(module, names)
    local key = TypeIntern.path_key(module, name)
    local under = self.under
    local found = self.declared[key] or (if under ~= nil then under.declared[key] else nil end)
    if found ~= nil then
      if found.kind ~= kind then
        error("types: " .. module .. " " .. name .. " is declared as a " .. found.kind .. ", not a " .. kind, 2)
      end
      if arity ~= nil then
        TypeIntern.set_arity(self, found, arity)
      end
      return found
    end
    local copied: mut {string} = {}
    for i, n in ipairs(names) do
      copied[i] = n
    end
    local decl: Decl = {
      kind = kind, module = module, names = copied, name = name, owner = self.owner,
      text = TypeText.quote(module) .. " " .. TypeText.quote(name), arity = arity,
    }
    self.declared[key] = decl
    self.list[#self.list + 1] = decl
    return decl
  end

  function find(self, module: string, name: string): Decl?
    local key = TypeIntern.path_key(module, name)
    local under = self.under
    return self.declared[key] or (if under ~= nil then under.declared[key] else nil end)
  end

  function declarations(self): {Decl}
    local out: mut {Decl} = {}
    for i, d in ipairs(self.list) do
      out[i] = d
    end
    return out
  end

  function define(self, decl: Decl, body: Body): Decl
    if decl.owner ~= self.owner then
      error("types: a declaration of another store", 2)
    end
    if decl.body ~= nil then
      error("types: " .. decl.name .. " has a body already", 2)
    end
    TypeIntern.give_body(self, decl, TypeIntern.normal_body(self, decl, body))
    return decl
  end

  function decode(self, text: string): Type?, string
    local r: Reader = { text = text, at = 1, store = self }
    local read: mut {Type} = {}
    local why = attempt(self, function()
      TypeReader.check_utf8(r)
      read[1] = TypeReader.read_type(r)
      TypeReader.skip(r)
      if r.at <= #text then
        TypeReader.fail(r, "text follows the type")
      end
    end)
    if why == "" then
      return read[1], ""
    end
    return nil, why
  end

  function decode_declaration(self, text: string): Decl?, string
    local read: mut {Decl} = {}
    local why = attempt(self, function()
      read[1] = TypeReader.read_declaration(self, text, nil, nil)
    end)
    if why == "" then
      return read[1], ""
    end
    return nil, why
  end
end

function Types.new(loader?: Loader): Store
  counter.stores = counter.stores + 1
  local atoms: mut {string: Type} = {}
  local interned: mut {string: Type} = setmetatable({}, { __mode = "v" })
  local types: mut {integer: Type} = setmetatable({}, { __mode = "v" })
  for i, name in ipairs(ATOMS) do
    local made: Atom = {
      tag = name, atom = true, id = i, owner = counter.stores, digest = "", open = 0, has_mut = false,
      weight = 1, height = 1,
    }
    atoms[name] = made
    interned[name] = made
    types[i] = made
  end
  local store: Made = {
    owner = counter.stores, base = 0, under = nil, count = #ATOMS, types = types, interned = interned, declared = {}, list = {},
    atoms = atoms, loader = loader, pending = {}, journal = {}, building = {}, building_order = {}, depth = 0,
    transactions = 0,
    integer = assert(atoms["integer"]), number = assert(atoms["number"]), string = assert(atoms["string"]),
    boolean = assert(atoms["boolean"]),
    never = assert(atoms["never"]), any = assert(atoms["any"]), invalid = assert(atoms["invalid"]),
  }
  return store
end

function Types.layer(base: Store): Store
  if base.base ~= 0 then
    error("types: cannot layer a store on a layered store", 2)
  end
  if base.transactions > 0 or next(base.pending) ~= nil then
    error("types: cannot layer a store with an open decode or a waiting use", 2)
  end
  counter.stores = counter.stores + 1
  bases[counter.stores] = base.owner
  -- Reads fall through to `base`, and writes stay here: a type or declaration in `base` is found there, and any new
  -- one stays in this store.
  local interned: mut {string: Type} = setmetatable({}, { __mode = "v" })
  local types: mut {integer: Type} = setmetatable({}, { __mode = "v" })
  local declared: mut {string: Decl} = {}
  local store: Made = {
    owner = counter.stores, base = base.owner, under = base, count = base.count, types = types, interned = interned,
    declared = declared, list = {}, atoms = base.atoms, loader = base.loader, pending = {}, journal = {}, building = {},
    building_order = {}, depth = 0, transactions = 0,
    integer = base.integer, number = base.number, string = base.string, boolean = base.boolean, never = base.never,
    any = base.any, invalid = base.invalid,
  }
  return store
end

Types.LITERALS = TypeFacts.LITERALS
Types.SHAPES = TypeFacts.SHAPES
Types.max_depth = TypeIntern.MAX_DEPTH
Types.digest = TypeText.digest_text
Types.encode = TypeText.written
Types.signature = TypeFacts.signature
Types.parts = TypeFacts.parts_of
Types.kept_names = TypeFacts.kept_names
Types.builtin_bound = TypeFacts.builtin_bound
Types.keys_a_map = TypeFacts.keys_a_map
Types.any_table = TypeFacts.any_table
Types.inferred_record = TypeFacts.inferred_record
Types.literal_value = TypeFacts.literal_value
Types.declares_method = TypeFacts.declares_method
Types.bound_fix = TypeFacts.bound_fix
Types.bound_meets = TypeFacts.bound_meets
Types.letter = TypeShow.letter_of
Types.spelled = TypeShow.spelled
Types.clashing = TypeShow.clashing
Types.display = TypeShow.display
Types.literal = TypeIntern.literal_of
Types.unfold = TypeFacts.unfold
Types.present = TypeFacts.present
Types.present_where = TypeFacts.present_where
Types.may_be_false = TypeFacts.may_be_false
Types.listing_cycle = TypeFacts.listing_cycle
Types.shape_record = TypeFacts.shape_record
Types.decl_name = TypeShow.decl_name
Types.shape = shape
Types.encode_declaration = TypeText.encode_declaration

return Types
