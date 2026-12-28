--- The type store of the checker. It defines the forms a type takes, a [`Store`] that interns them so equal types are
--- one object and equality is `==`, the normal form of a union, the spelling of a type in the grammar's own words
--- (what an error prints), and the canonical text a type uses across processes.
---
--- **Forms.** An [`Atom`] is `integer`, `number`, `string`, `boolean`, `true`, `false`, `nil`, `never`, `any` or
--- `invalid`. The other forms are a [`Named`] type (a declaration and its arguments), an [`Array`] `{T}` or
--- `mut {T}`, a [`Map`] `{K: V}` or `mut {K: V}`, a [`Union`] (which also holds `T?`), a function ([`Fn`]) and a type
--- variable ([`Var`]). A type is immutable to a reader. The fields absent at construction are `mut`, and only this
--- module writes them: `digest`, which [`Types.digest`] fills once, and `id`, `owner` and the measures a store sets
--- when it interns the type. Each form is identified by its `tag`.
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

local Digests = require("internal.cosmic.digests")
local Lexer = require("lang.lexer")

local record Types
  --- The kind of a declaration. An `alias` names a recursive type alias: `type Json = string | {Json}` reaches itself
  --- through an array element, which a type cannot hold without a name. The store represents it as a [`Named`] of
  --- kind `alias` whose body is the aliased type. Only the relation and reading a value ([`Types.unfold`]) look
  --- through it.
  enum DeclKind
    "record"
    "class"
    "interface"
    "enum"
    "integer_enum"
    "userdata"
    "alias"
  end

  --- Fields shared by every type besides its tag. Each form declares its own `tag`, which distinguishes the forms of
  --- [`Type`]. No two forms share a tag (`untagged_union` otherwise), and a tag is never `mut`.
  interface Base
    --- Whether it is an atom, for the code that treats the fourteen atoms alike without listing their tags.
    atom: boolean
    --- Its position among the types of its store, from 1, in the order they were made.
    --- Store-local: nothing outside the store keeps one.
    mut id: integer
    --- The store it belongs to.
    mut owner: integer
    --- Filled by [`Types.digest`]; "" until then.
    mut digest: string
    --- How many binders outside this type its variables reach; 0 if it is closed.
    mut open: integer
    --- True if a view of this type differs from it: the type holds a `mut` collection reachable through collections
    --- and unions, not through a named type or a function.
    mut has_mut: boolean
    --- The number of types in this type's text, counting shared types each time they appear, saturating at 2^40. A
    --- type that shares parts has far more text than it has types.
    mut weight: integer
    --- How deeply it nests, 1 for an atom. A store refuses a type that nests past 1000.
    mut height: integer
  end

  --- The tag of an [`Atom`]: its name. Thirteen values in one member, which no other member shares.
  enum Atom_tag
    "integer"
    "number"
    "string"
    "boolean"
    "true"
    "false"
    "nil"
    "never"
    "any"
    "invalid"
    "Ordered"
    "Numeric"
    "Key"
    "Some"
  end

  --- One of `integer`, `number`, `string`, `boolean`, `true`, `false`, `nil`, `never`, `any`, `invalid` (what a type
  --- that failed to lower becomes), or one of the four built-in bounds of a type parameter:
  ---
  --- - `Ordered`: types that `<` takes two values of (a number type, a string type) are below it
  --- - `Numeric`: types that arithmetic gives its own type for (`integer`, `number`) are below it
  --- - `Key`: types that can key a map ([`Types.keys_a_map`]) are below it
  --- - `Some`: types that are never nil ([`Types.present`]) are below it
  ---
  --- The tag is the name. A bound is not the type of any value.
  record Atom is Base
    tag: Atom_tag
  end

  --- A use of a declaration and its type arguments, or the declaration itself as a value.
  record Named is Base
    tag: "named"
    decl: Decl
    args: {Type}
    --- True if this is the declaration used as a value (`Circle` in `Circle.make()`): the table of its functions,
    --- which is not an instance of the declaration and lists no interfaces. A declaration and its value are two
    --- types.
    value: boolean
  end

  --- `{T}`, or `mut {T}` when `mut` is true.
  record Array is Base
    tag: "array"
    element: Type
    mut: boolean
  end

  --- `{K: V}`, or `mut {K: V}` when `mut` is true.
  record Map is Base
    tag: "map"
    key: Type
    value: Type
    mut: boolean
  end

  --- Two or more types, or one type and `nil`. `members` holds at least one type in digest order and never contains
  --- `nil`, `never`, `any` or a union. `nilable` records whether `nil` is part of the union.
  record Union is Base
    tag: "union"
    members: {Type}
    nilable: boolean
  end

  --- A type variable ([`Types`] has the numbering).
  record Var is Base
    tag: "var"
    depth: integer
    index: integer
  end

  --- A type parameter of a function type or declaration and the bound that a type argument meets. `bound` is nil if
  --- unbounded; otherwise it is an interface used with no arguments or a built-in bound.
  record TParam
    bound?: Type
  end

  --- A parameter. `type` is the type as the checker reads it inside the function: if `omittable` is true
  --- (`name?: T`), `type` is `T?`.
  record Param
    type: Type
    omittable?: boolean
  end

  --- One value list a function may return: `items`, then any number of `tail`.
  record Alt
    items: {Type}
    tail?: Type
  end

  --- The parts [`Store.fn`] builds a function type from.
  record FnSpec
    tparams?: {TParam}
    params?: {Param}
    --- The type of the rest parameter `...: T`.
    rest?: Type
    --- The return alternatives. If nil, the function returns nothing (one empty alternative). If empty, the function
    --- never returns (`function(): never`).
    rets?: {Alt}
  end

  --- A function type. `rets` is a set of alternatives: no repeats, in digest order, none with a
  --- `never` in it.
  record Fn is Base
    tag: "fn"
    tparams: {TParam}
    params: {Param}
    rest?: Type
    rets: {Alt}
  end

  type Type = Atom | Named | Array | Map | Union | Var | Fn

  --- A field of a declaration; `omittable` is `name?: T`, whose `type` is `T?`.
  record Field
    name: string
    type: Type
    mut?: boolean
    omittable?: boolean
    --- The parameter names of a function field as declared ("" for a parameter written with only its type), kept for
    --- messages that show the field. They are not part of its type.
    params?: {string}
  end

  --- A method of a class or a userdata record: a function whose first parameter is the
  --- declaring type.
  record Method
    name: string
    type: Type
    --- Same as [`Field.params`].
    params?: {string}
  end

  --- A type parameter of a declaration.
  record DeclParam
    name: string
    --- Same as [`TParam.bound`].
    mut bound?: Type
  end

  --- The contents of a declaration besides its path: type parameters, named types listed after `is`, ordered fields,
  --- the array part of `record Node is {Node}`, methods, or an enum's values. An alias's body is the type it names
  --- (`alias`), which is not a `nil`-able type and mentions the alias only inside an array or a map.
  record Body
    tparams: mut {DeclParam}
    mut supers: mut {Type}
    fields: mut {Field}
    mut array?: Type
    --- True if the array part is `mut` (`record R is mut {T}`): written as a `mut {T}` is, whereas `array` is a view.
    mut array_mut?: boolean
    methods: mut {Method}
    values: mut {string}
    --- The integer each member of an integer enum stands for, in the order of `values`. Nil for any other
    --- declaration, and for an integer enum whose maker gave no integers.
    mut numbers?: mut {integer}
    mut alias?: Type
    --- The DDL of a `local schema` class whose handles hold its tables. The class lists the class of
    --- [`cosmic.sqlite`]'s handles and is below it.
    mut schema?: string
  end

  --- A declaration: a path and, once defined, a body. Its identity is the path.
  record Decl
    kind: DeclKind
    --- The module's name.
    module: string
    --- The names the declaration is nested under, then its own.
    names: {string}
    --- `names` joined by ".".
    name: string
    mut owner: integer
    --- The path as the text spells it.
    text: string
    --- The number of type arguments a use takes, once known from the declaration or its maker.
    mut arity?: integer
    mut body?: Body
    --- True if the checker created this declaration as a record for a table literal of named items
    --- ([`Types.inferred_record`]).
    mut inferred?: boolean
  end

  --- Returns the text of the declaration at a path ([`Types.encode_declaration`]), or nil if no declaration exists
  --- there. Anything a loader creates in the store during a refused decode is discarded with it: any type or
  --- declaration the loader kept is dead, and the store refuses it.
  type Loader = function(module: string, name: string): string?

  --- A store change made by a decode, apart from creating types and declarations, to undo if the decode fails. A
  --- decode either gave `decl` a body and an `arity`, added a use to `pending` at `key`, or took `list` from
  --- `pending` at `key`.
  enum UndoKind
    "decl"
    "use"
    "pending"
  end

  record Undo
    what: UndoKind
    decl?: Decl
    arity?: integer
    key?: string
    list?: mut {Named}
  end

  --- The types of one check. It is not re-entrant, and its types are valid in it alone.
  interface Store
    -- The fields down to `depth` are the store's own.
    owner: integer
    --- The owner of the store this store is layered on ([`Types.layer`]), whose types and declarations it holds as
    --- its own, or 0 if it is not layered on another.
    base: integer
    --- The store this store is layered on, whose `interned` and `declared` a lookup here falls through to, or nil if
    --- it is not layered on another.
    under: Store?
    mut count: integer
    --- Every type something else still holds, by id. The store holds its types weakly here and in `interned`. A type
    --- nothing holds is collected, and creating it again makes a new type with a new id. A long build therefore keeps
    --- only the types of the modules it still has, not every type it ever made.
    types: mut {integer: Type}
    interned: mut {string: Type}
    declared: mut {string: Decl}
    list: mut {Decl}
    atoms: {string: Type}
    loader: Loader?
    --- The uses of a declaration whose type parameters are not known yet, by its path, which
    --- `define` checks.
    pending: mut {string: mut {Named}}
    --- What a decode has given a declaration, to take back if it fails.
    mut journal: mut {Undo}
    --- The declarations being decoded, by path, and in order.
    building: mut {string: boolean}
    building_order: mut {string}
    --- The nesting depth of decoding across declarations returned by a loader, and the number of open decodes.
    mut depth: integer
    mut transactions: integer

    integer: Type
    number: Type
    string: Type
    boolean: Type
    never: Type
    any: Type
    invalid: Type

    --- Returns the atom type for `name`: `integer`, `number`, `string`, `boolean`, `true`, `false`, `nil`, `never`,
    --- `any` or `invalid`.
    atom: function(Store, name: Atom_tag): Type
    --- Returns `{T}`, or `mut {T}` if `mut` is true.
    array: function(Store, element: Type, mutable?: boolean): Type
    --- Returns `{K: V}`, or `mut {K: V}` if `mut` is true.
    map: function(Store, key: Type, value: Type, mutable?: boolean): Type
    --- Returns the union of `members` in normal form.
    union: function(Store, members: {Type}): Type
    --- `t | nil`.
    optional: function(Store, t: Type): Type
    --- Returns `t` without `nil`: returns `never` for `nil`, and the other members for a union that includes `nil`.
    non_nil: function(Store, t: Type): Type
    --- Returns the type variable at `depth` and `index`. It is checked against its binder when a function type or a
    --- declaration holds it. A variable outside any binder has no binder to check against.
    var: function(Store, depth: integer, index: integer): Type
    --- Returns a use of `decl` with `args`, or the declaration itself as a value if `value` is true.
    named: function(Store, decl: Decl, args?: {Type}, value?: boolean): Type
    --- Returns the function type for `spec`.
    fn: function(Store, spec: FnSpec): Type
    --- Returns the declaration at a path, creating it if it is new. A use of the declaration takes `arity` type
    --- arguments once that is known, from here or from `define`. Raises if the path has another kind or arity, if the
    --- module or a name is not UTF-8, or if the name is a primitive type's.
    declare: function(Store, kind: DeclKind, module: string, names: {string}, arity?: integer): Decl
    --- Gives `decl` its `body` and returns `decl`. Raises if:
    ---
    --- - `decl` already has a body,
    --- - `body` does not suit `decl`'s kind,
    --- - `body` holds a variable that no binder binds,
    --- - `body` has a bound that is not an interface,
    --- - a use of `decl` has a different number of arguments than its parameters, or
    --- - `body` lists `decl` itself, directly or through the declarations it lists.
    define: function(Store, decl: Decl, body: Body): Decl
    --- Returns the declaration at a path, or nil if none exists.
    find: function(Store, module: string, name: string): Decl?
    --- Returns every declaration in the order it was declared.
    declarations: function(Store): {Decl}
    --- Returns the number of ids the store has assigned to types, including types it has let go of.
    size: function(Store): integer
    --- Decodes and returns the type spelled by canonical text `text`, in normal form regardless of how `text` was
    --- written. Returns nil and an error message beginning with `types:` if decoding fails. A refusal leaves the
    --- store unchanged.
    decode: function(Store, text: string): Type?, string
    --- Decodes, declares, and defines the declaration spelled by `text`, and returns it. Returns nil and an error
    --- message if decoding fails. If the store already holds the declaration, returns it when `text` matches its body
    --- and refuses otherwise. A refusal leaves the store unchanged.
    decode_declaration: function(Store, text: string): Decl?, string
  end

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

local type Atom = Types.Atom
local type Named = Types.Named
local type Array = Types.Array
local type Map = Types.Map
local type Union = Types.Union
local type Var = Types.Var
local type Fn = Types.Fn
local type Type = Types.Type
local type Store = Types.Store
local type Decl = Types.Decl
local type Alt = Types.Alt
local type Param = Types.Param
local type TParam = Types.TParam
local type Body = Types.Body
local type DeclParam = Types.DeclParam
local type Atom_tag = Types.Atom_tag
local type FnSpec = Types.FnSpec
local type Loader = Types.Loader

local ATOMS <const>: {Atom_tag} = {
  "integer", "number", "string", "boolean", "true", "false", "nil", "never", "any", "invalid", "Ordered", "Numeric", "Key", "Some",
}

local DECL_KINDS <const>: {string: Types.DeclKind} = {
  record = "record", class = "class", interface = "interface", enum = "enum", integer_enum = "integer_enum",
  userdata = "userdata", alias = "alias",
}

--- The maximum nesting depth of a type, in a store and in text being decoded, with the innermost type counting as
--- one. Bounds every recursion over a type so that no type or text exhausts the stack.
local MAX_DEPTH <const> = 1000

Types.max_depth = MAX_DEPTH

--- The maximum number of types [`Types.encode`] writes.
local TEXT_LIMIT <const> = 100000

--- The maximum value of a weight.
local WEIGHT_CAP <const> = 1 << 40

--- The maximum number of types display writes before ending the rest with `...`.
local DISPLAY_BUDGET <const> = 5000

--- The names of the primitive types, which no declaration takes.
local PRIMITIVE_NAMES <const>: {string: boolean} = {
  integer = true, number = true, string = true, boolean = true, ["true"] = true, ["false"] = true,
  ["nil"] = true, never = true, any = true, invalid = true, thread = true,
}

--- The number of hex digits kept for a digest.
local DIGEST_LENGTH <const> = 32

local counter = { stores = 0, taken_back = 0 }
--- Maps each layered store's owner to the owner of its base store ([`Types.layer`]).
local bases: mut {integer: integer} = {}

function Types.holds(owner: integer, held: integer): boolean
  return held == owner or (held ~= 0 and bases[owner] == held)
end

function Types.taken_back(): integer
  return counter.taken_back
end

-- Text -----------------------------------------------------------------------

--- Returns `s` in quotes, escaping with a backslash and three digits every byte that could end the string or is not
--- printable ASCII, so that the result is always ASCII.
local function quote(s: string): string
  local escaped = s:gsub('[%c"\\\127-\255]', function(c: string): string
    local code = assert(c:byte(), "the pattern matches one byte")
    return string.format("\\%03d", code)
  end)
  return '"' .. escaped .. '"'
end

--- Returns the text of `alt`, with its parts written by `sub`.
local function render_alt(alt: Alt, sub: function(Type): string): string
  local parts: mut {string} = {}
  for _, item in ipairs(alt.items) do
    parts[#parts + 1] = sub(item)
  end
  local tail = alt.tail
  if tail ~= nil then
    parts[#parts + 1] = "(... " .. sub(tail) .. ")"
  end
  return "(" .. table.concat(parts, " ") .. ")"
end

--- Returns the text of `t` with each part written by `sub`: the canonical text when `sub` returns the part's text,
--- the store's table key when `sub` returns the part's id, and the input to the digest hash when `sub` returns the
--- part's digest.
local function render(t: Type, sub: function(Type): string): string
  if (t.atom == true) then
    return t.tag
  elseif (t.tag == "named") then
    local parts: mut {string} = { if t.value then "(val " else "(ref " end, t.decl.text }
    for _, a in ipairs(t.args) do
      parts[#parts + 1] = " " .. sub(a)
    end
    parts[#parts + 1] = ")"
    return table.concat(parts)
  elseif (t.tag == "array") then
    return "(" .. (if t.mut then "marray " else "array " end) .. sub(t.element) .. ")"
  elseif (t.tag == "map") then
    return "(" .. (if t.mut then "mmap " else "map " end) .. sub(t.key) .. " " .. sub(t.value) .. ")"
  elseif (t.tag == "union") then
    local parts: mut {string} = { "(union" }
    for _, m in ipairs(t.members) do
      parts[#parts + 1] = " " .. sub(m)
    end
    if t.nilable then
      parts[#parts + 1] = " nil"
    end
    parts[#parts + 1] = ")"
    return table.concat(parts)
  elseif (t.tag == "var") then
    return "(var " .. tostring(t.depth) .. " " .. tostring(t.index) .. ")"
  elseif not ((t.tag == "fn")) then
    return ""
  end
  local f: Fn = t
  local parts: mut {string} = { "(fn (tp" }
  for _, tp in ipairs(f.tparams) do
    local bound = tp.bound
    parts[#parts + 1] = if bound ~= nil then " " .. sub(bound) else " _" end
  end
  parts[#parts + 1] = ") ("
  local params: mut {string} = {}
  for _, p in ipairs(f.params) do
    params[#params + 1] = if p.omittable == true then "(opt " .. sub(p.type) .. ")" else sub(p.type) end
  end
  local rest = f.rest
  if rest ~= nil then
    params[#params + 1] = "(rest " .. sub(rest) .. ")"
  end
  parts[#parts + 1] = table.concat(params, " ")
  parts[#parts + 1] = ") (rets"
  for _, alt in ipairs(f.rets) do
    parts[#parts + 1] = " " .. render_alt(alt, sub)
  end
  parts[#parts + 1] = "))"
  return table.concat(parts)
end

--- Adds the parameter and return types of `f` to `parts`, in order.
local function add_signature(parts: mut {Type}, f: Fn)
  for _, p in ipairs(f.params) do
    parts[#parts + 1] = p.type
  end
  local rest = f.rest
  if rest ~= nil then
    parts[#parts + 1] = rest
  end
  for _, alt in ipairs(f.rets) do
    for _, item in ipairs(alt.items) do
      parts[#parts + 1] = item
    end
    local tail = alt.tail
    if tail ~= nil then
      parts[#parts + 1] = tail
    end
  end
end

function Types.signature(f: Fn): {Type}
  local parts: mut {Type} = {}
  add_signature(parts, f)
  return parts
end

function Types.parts(t: Type): {Type}
  local parts: mut {Type} = {}
  if (t.tag == "named") then
    return t.args
  elseif (t.tag == "array") then
    parts = { t.element }
  elseif (t.tag == "map") then
    parts = { t.key, t.value }
  elseif (t.tag == "union") then
    return t.members
  elseif (t.tag == "fn") then
    for _, tp in ipairs(t.tparams) do
      local bound = tp.bound
      if bound ~= nil then
        parts[#parts + 1] = bound
      end
    end
    add_signature(parts, t)
  end
  return parts
end

local function id_text(t: Type): string
  return tostring(t.id)
end

local function digest_text(t: Type): string
  local cached = t.digest
  if cached ~= "" then
    return cached
  end
  local d = Digests.hex_sha256(render(t, digest_text)):sub(1, DIGEST_LENGTH)
  t.digest = d
  return d
end

local function encode_text(t: Type): string
  return render(t, encode_text)
end

--- Returns the text of `t`, or raises if it would be too large.
local function written(t: Type): string
  -- TODO: write a part that a type holds many times once, with a name, so that the text of a
  -- type that shares its parts is as large as the type, once a declaration in the tree has text
  -- past the limit: until then the limit stands in.
  if t.weight > TEXT_LIMIT then
    error("types: the text of " .. Types.display(t) .. " is too large, " .. tostring(t.weight) .. " types", 3)
  end
  return render(t, encode_text)
end

Types.digest = digest_text
Types.encode = written

-- Display ----------------------------------------------------------------------

--- What display carries down a type: the names of the type parameters in scope, outermost
--- binder first.
local record Names
  binders: mut {{string}}
  --- Remaining number of types display writes before replacing the rest with `...`.
  mut budget: integer
  --- The root of the display, and the names of the declarations in it, which a type parameter
  --- does not take. Found when the first type parameter is named.
  root: Type
  mut taken?: {string: boolean}
  --- Maps a generic function's type id to the names it was declared with, which are shown if they do not clash with a
  --- name already in use.
  fns?: {integer: {string}}
  --- The names of the parameters of `root`, a function type, as its declaration wrote them.
  params?: {string}
  --- The names that two declarations of the text share ([`Types.clashing`]), written with their modules before them.
  qualify?: {string: boolean}
end

local NAME_LETTERS <const> = "TUVWXYZABCDEFGHIJKLMNOPQRS"

--- Returns the names of the declarations in `root`.
local function declared_names(root: Type): {string: boolean}
  local taken: mut {string: boolean} = {}
  local seen: mut {integer: boolean} = {}
  local stack: mut {Type} = { root }
  while #stack > 0 do
    local t = stack[#stack]
    stack[#stack] = nil
    if seen[t.id] ~= true then
      seen[t.id] = true
      if (t.tag == "named") then
        -- The first segment of a dotted name is what the text writes first.
        local first = t.decl.names[1]
        if first ~= nil then
          taken[first] = true
        end
      end
      for _, part in ipairs(Types.parts(t)) do
        stack[#stack + 1] = part
      end
    end
  end
  return taken
end

--- Returns the name display gives the type parameter at `index` of the binder with `level` outer binders: a letter,
--- followed by `_` and `level` from the second binder on. Appends `_` while a declaration in the type uses that name
--- (or its first name), so a type variable is never taken for a type. The letters have no `_`, so no two variables
--- get the same name.
local function parameter_name(names: Names, level: integer, index: integer): string
  local name = "P" .. tostring(index) .. (if level == 0 then "" else "_" .. tostring(level) end)
  if index < #NAME_LETTERS then
    local letter = NAME_LETTERS:sub(index + 1, index + 1)
    name = if level == 0 then letter else (letter .. "_" .. tostring(level)) end
  end
  local taken: {string: boolean} = names.taken or declared_names(names.root)
  names.taken = taken
  while taken[name] == true do
    name = name .. "_"
  end
  return name
end

function Types.kept_names(held: {string}?, names: {string}): {string}
  if held == nil then
    return names
  end
  if #held ~= #names then
    return held
  end
  for i, n in ipairs(names) do
    if held[i] ~= n then
      return {}
    end
  end
  return held
end

function Types.builtin_bound(t: Type): boolean
  return t.tag == "Ordered" or t.tag == "Numeric" or t.tag == "Key" or t.tag == "Some"
end

function Types.keys_a_map(t: Type): boolean
  if t.tag == "integer" or t.tag == "string" or t.tag == "boolean" then
    return true
  elseif (t.tag == "named") then
    local kind = t.decl.kind
    return kind == "record" or kind == "class" or kind == "interface" or kind == "userdata" or kind == "enum" or
      kind == "integer_enum"
  end
  return false
end

function Types.any_table(t: Type): boolean
  return t.tag == "map" and t.key.tag == "any" and t.value.tag == "any" and not t.mut
end

function Types.inferred_record(decl: Decl): boolean
  return decl.inferred == true
end

Types.LITERALS = "@"
Types.SHAPES = "{}"

local HEX_DIGITS = "0123456789abcdef"

--- Returns the declaration name for the literal type of `value`: `__` followed by its bytes in hexadecimal, which
--- works for any string and is always a valid name.
local function literal_name(value: string): string
  local hex = value:gsub(".", function(c: string): string
    return string.format("%02x", (assert(c:byte(), "a character has a byte")))
  end)
  return "__" .. hex
end

--- Returns the declaration name for a shape spelling `text`: `__` followed by letters and digits as they are and each
--- other byte as `_` and two hexadecimal digits, so a shape whose fields reference another shape grows only by what
--- it adds, not twofold.
local function shape_name(text: string): string
  local escaped = text:gsub("[^%w]", function(c: string): string
    return string.format("_%02x", (assert(c:byte(), "a character has a byte")))
  end)
  return "__" .. escaped
end

--- Returns the text a shape's declaration name spells, or nil if `name` is not a shape declaration name.
local function shape_of_name(name: string): string?
  local escaped = name:match("^__([%w_]*)$")
  if escaped == nil or escaped:gsub("_[0-9a-f][0-9a-f]", ""):find("_", 1, true) ~= nil then
    return nil
  end
  local out = escaped:gsub("_([0-9a-f][0-9a-f])", function(pair: string): string
    local high = assert(HEX_DIGITS:find(pair:sub(1, 1), 1, true), "a hexadecimal digit")
    local low = assert(HEX_DIGITS:find(pair:sub(2, 2), 1, true), "a hexadecimal digit")
    return string.char((high - 1) * 16 + low - 1)
  end)
  -- One text has one name: a letter written as `_xx` names no shape.
  return if shape_name(out) == name then out else nil end
end

--- Returns the value a literal's declaration name spells, or nil if `name` is not a literal declaration name.
local function literal_of_name(name: string): string?
  local hex = name:match("^__([0-9a-f]*)$")
  if hex == nil or #hex % 2 ~= 0 then
    return nil
  end
  local out = hex:gsub("..", function(pair: string): string
    local high = assert(HEX_DIGITS:find(pair:sub(1, 1), 1, true), "a hexadecimal digit")
    local low = assert(HEX_DIGITS:find(pair:sub(2, 2), 1, true), "a hexadecimal digit")
    return string.char((high - 1) * 16 + low - 1)
  end)
  return out
end

function Types.literal_value(t: Type): string?
  if not ((t.tag == "named")) or t.value or t.decl.module ~= Types.LITERALS or t.decl.kind ~= "enum" then
    return nil
  end
  return literal_of_name(t.decl.name)
end

function Types.declares_method(t: Type, name: string): boolean
  if not ((t.tag == "named")) or t.decl.kind ~= "class" or t.value then
    return false
  end
  local body = t.decl.body
  if body == nil then
    return false
  end
  for _, m in ipairs(body.methods) do
    if m.name == name then
      return true
    end
  end
  return false
end

function Types.bound_fix(name: string, wanted: string, own: string?): string
  return if own ~= nil then "a type parameter has one bound: bound `" .. name .. "` by `" .. wanted .. "` in place of `" .. own ..
      "` (`<" .. name .. " is " .. wanted .. ">`), or, where both are interfaces, by one that has the fields of both" else
    "bound `" .. name .. "` by `" .. wanted .. "` where it is declared (`<" .. name .. " is " .. wanted .. ">`)" end
end

function Types.bound_meets(tag: string): string
  if tag == "Numeric" then
    return "`integer` or `number`"
  elseif tag == "Key" then
    return "`integer`, `string`, `boolean`, an enum, or a record, class, interface or userdata"
  elseif tag == "Some" then
    return "a type that is never nil"
  end
  return "a number type, a string type, or a class that declares `__lt` and `__le`"
end

function Types.letter(index: integer): string
  if index < #NAME_LETTERS then
    return NAME_LETTERS:sub(index + 1, index + 1)
  end
  return "P" .. tostring(index)
end

--- Sort order for union members when written: atoms in the order of this table, then named types, collections,
--- variables and functions.
local ATOM_RANK <const>: {string: integer} = {
  integer = 1, number = 2, string = 3, boolean = 4, ["true"] = 5, ["false"] = 6, ["nil"] = 7,
  never = 8, any = 9, invalid = 10, Ordered = 11, Numeric = 12, Key = 13,
}

local function rank(t: Type): integer
  if (t.atom == true) then
    local atom_rank = assert(ATOM_RANK[t.tag], "every atom has a rank")
    return atom_rank
  elseif (t.tag == "named") then
    return 20
  elseif (t.tag == "array") or (t.tag == "map") then
    return 30
  elseif (t.tag == "var") then
    return 40
  end
  return 50
end

--- Forward declaration for the type writer, called by the part writers defined before it.
local record Show
end

--- Returns `t` formatted as a list element. A function type is parenthesized unless `last` is true, so following
--- types are not taken for its returns.
local function show_element(t: Type, names: Names, last: boolean): string
  return Show.show(t, names, not last and (t.tag == "fn"))
end

--- Returns `types` written in order, as `show` writes them in a list of type arguments.
local function show_list(types: {Type}, names: Names): {string}
  local out: mut {string} = {}
  for i, t in ipairs(types) do
    out[i] = show_element(t, names, i == #types)
  end
  return out
end

local record Ranked
  rank: integer
  text: string
end

--- Returns the members of `u` formatted as a union without `nil`, in the order that reads best and depends on the
--- types alone.
local function show_members(u: Union, names: Names): string
  local items: mut {Ranked} = {}
  for i, m in ipairs(u.members) do
    items[i] = { rank = rank(m), text = Show.show(m, names, true) }
  end
  table.sort(items, function(a: Ranked, b: Ranked): boolean
    if a.rank ~= b.rank then
      return a.rank < b.rank
    end
    return a.text < b.text
  end)
  local out: mut {string} = {}
  for i, item in ipairs(items) do
    out[i] = item.text
  end
  return table.concat(out, " | ")
end

--- Returns `t` formatted without `nil`, as `T` is written in an optional parameter `name?: T`.
local function show_without_nil(t: Type, names: Names, last: boolean): string
  if (t.tag == "union") then
    local u: Union = t
    if u.nilable then
      if #u.members == 1 then
        return show_element(u.members[1], names, last)
      end
      return show_members(u, names)
    end
  end
  return show_element(t, names, last)
end

--- Returns `t` formatted as a return item, parenthesizing a function type so it does not take the rest of the list as
--- its own returns.
local function show_item(t: Type, names: Names): string
  if (t.tag == "fn") then
    return "(" .. Show.show(t, names, false) .. ")"
  end
  return Show.show(t, names, false)
end

local function show_alt(alt: Alt, names: Names): string
  local parts: mut {string} = {}
  for _, item in ipairs(alt.items) do
    parts[#parts + 1] = show_item(item, names)
  end
  local tail = alt.tail
  if tail ~= nil then
    parts[#parts + 1] = show_item(tail, names) .. "..."
  end
  return table.concat(parts, ", ")
end

--- Returns the sort key for a function's return alternatives: ordered by item ranks, so that `(true, R)` comes before
--- `(false, E)`, and then by `text`.
local function alt_order(alt: Alt, text: string): string
  local ranks: mut {string} = {}
  for i, item in ipairs(alt.items) do
    ranks[i] = string.format("%02d", rank(item))
  end
  return table.concat(ranks) .. "|" .. text
end

local record SortedAlt
  text: string
  order: string
end

--- Returns the formatted return types of `f` prefixed with `: `, or "" if `f` returns nothing.
local function show_rets(f: Fn, names: Names): string
  local alts: mut {SortedAlt} = {}
  for _, alt in ipairs(f.rets) do
    local text = show_alt(alt, names)
    alts[#alts + 1] = { text = text, order = alt_order(alt, text) }
  end
  if #alts == 0 then
    return ": never"
  end
  if #alts == 1 then
    local text = alts[1].text
    -- A list that begins with a parenthesis and goes on would be read as a parenthesized list
    -- that has ended. So would a union of function types, whose members would be read as
    -- parenthesized lists joined by `|`.
    local alt = f.rets[1]
    assert(alt ~= nil, "one alternative was shown, so the function has one")
    local only = alt.items[1]
    local union_of_functions = only ~= nil and (only.tag == "union") and not only.nilable
    if text:sub(1, 1) == "(" and (#alt.items > 1 or alt.tail ~= nil or union_of_functions) then
      text = "(" .. text .. ")"
    end
    return if text == "" then "" else ": " .. text end
  end
  table.sort(alts, function(a: SortedAlt, b: SortedAlt): boolean
    return a.order < b.order
  end)
  -- Wrap each alternative in parentheses (an empty alternative as `()`, and one with a tail as `(A, T...)`), matching
  -- how the grammar reads them back.
  local out: mut {string} = {}
  for i, alt in ipairs(alts) do
    out[i] = "(" .. alt.text .. ")"
  end
  return ": " .. table.concat(out, " | ")
end

--- Returns true if `given` can be used to show a function's own type parameters: each name is distinct, and none is
--- the name of a type parameter in scope or of a declaration in the type shown, so no name is read as another.
local function free_names(names: Names, given: {string}): boolean
  local taken: {string: boolean} = names.taken or declared_names(names.root)
  names.taken = taken
  local seen: mut {string: boolean} = {}
  for _, b in ipairs(names.binders) do
    for _, n in ipairs(b) do
      seen[n] = true
    end
  end
  for _, n in ipairs(given) do
    if n == "" or seen[n] == true or taken[n] == true then
      return false
    end
    seen[n] = true
  end
  return true
end

local function show_fn(f: Fn, names: Names): string
  local generic = #f.tparams > 0
  local header = "function"
  if generic then
    local letters: mut {string} = {}
    for i = 1, #f.tparams do
      letters[i] = parameter_name(names, #names.binders, i - 1)
    end
    local own: {string} = letters
    local fns = names.fns
    local declared_as = if fns ~= nil then fns[f.id] else nil end
    if declared_as ~= nil and #declared_as == #f.tparams and free_names(names, declared_as) then
      own = declared_as
    end
    names.binders[#names.binders + 1] = own
    local declared: mut {string} = {}
    for i, tp in ipairs(f.tparams) do
      local bound = tp.bound
      declared[i] = assert(own[i]) .. (if bound ~= nil then " is " .. Show.show(bound, names, false) else "" end)
    end
    header = header .. "<" .. table.concat(declared, ", ") .. ">"
  end
  -- An optional parameter, which the type must name, is written `p<position>`.
  local params: mut {string} = {}
  local rest = f.rest
  local given_names = if f == names.root then names.params else nil end
  for i, p in ipairs(f.params) do
    local last = rest == nil and i == #f.params
    local given = if given_names ~= nil then given_names[i] or "" else "" end
    local name = if given ~= "" then given else "p" .. tostring(i) end
    if p.omittable == true then
      params[#params + 1] = name .. "?: " .. show_without_nil(p.type, names, last)
    elseif given ~= "" then
      params[#params + 1] = name .. ": " .. show_element(p.type, names, last)
    else
      params[#params + 1] = show_element(p.type, names, last)
    end
  end
  if rest ~= nil then
    params[#params + 1] = "...: " .. Show.show(rest, names, false)
  end
  local text = header .. "(" .. table.concat(params, ", ") .. ")" .. show_rets(f, names)
  if generic then
    names.binders[#names.binders] = nil
  end
  return text
end

--- Returns `t` in the grammar's spelling. `parenthesized` is true when a union or a function type would take the text
--- beside it for its own: as a member of a union and under `?`.
function Show.show(t: Type, names: Names, parenthesized: boolean): string
  names.budget = names.budget - 1
  if names.budget < 0 then
    return "..."
  end
  if (t.atom == true) then
    return t.tag
  elseif (t.tag == "named") then
    -- When two declarations in one text share a name, each is written with its module before it.
    local text = Types.spelled(t.decl, names.qualify)
    local body = t.decl.body
    local literal = Types.literal_value(t)
    if literal ~= nil then
      text = Lexer.lua_string(literal)
      if utf8.len(literal) == nil then
        -- Bytes that are not UTF-8 are written as Lua escapes, so a message is text.
        text = text:gsub("[\128-\255]", function(c: string): string
          return "\\" .. tostring(c:byte())
        end)
      end
    elseif body ~= nil and (Types.inferred_record(t.decl) or Types.shape_record(t.decl)) then
      local fields: mut {string} = {}
      for _, f in ipairs(body.fields) do
        local shown_type = Show.show(f.type, names, false)
        if f.omittable == true and shown_type:sub(-1) == "?" then
          -- An omittable field may be nil, which the `?` after its name already shows.
          shown_type = shown_type:sub(1, -2)
        end
        fields[#fields + 1] = (if f.mut == true then "mut " else "" end) .. f.name ..
          (if f.omittable == true then "?" else "" end) .. ": " .. shown_type
      end
      text = "{ " .. table.concat(fields, ", ") .. " }"
    end
    if #t.args > 0 then
      text = text .. "<" .. table.concat(show_list(t.args, names), ", ") .. ">"
    end
    if t.value then
      text = text .. " (declaration)"
    end
    return text
  elseif (t.tag == "array") then
    return (if t.mut then "mut " else "" end) .. "{" .. Show.show(t.element, names, false) .. "}"
  elseif (t.tag == "map") then
    -- A function type as a key is parenthesized: its returns would take the `:` for their own.
    local key = t.key
    return (if t.mut then "mut " else "" end) .. "{" .. Show.show(key, names, (key.tag == "fn")) .. ": " .. Show.show(t.value, names, false) .. "}"
  elseif (t.tag == "union") then
    local u: Union = t
    if u.nilable then
      if #u.members == 1 then
        return Show.show(u.members[1], names, true) .. "?"
      end
      return "(" .. show_members(u, names) .. ")?"
    end
    local text = show_members(u, names)
    return if parenthesized then "(" .. text .. ")" else text end
  elseif (t.tag == "var") then
    local binder = names.binders[#names.binders - t.depth]
    local name = if binder ~= nil then binder[t.index + 1] else nil end
    return name or ("?" .. tostring(t.depth) .. "." .. tostring(t.index))
  elseif (t.tag == "fn") then
    local text = show_fn(t, names)
    return if parenthesized then "(" .. text .. ")" else text end
  end
  return ""
end

--- Returns the module containing a block declaration (`m@12`), or `module` itself.
local function base_module(module: string): string
  local at = module:find("@", 1, true)
  return if at ~= nil then module:sub(1, at - 1) else module end
end

--- Returns the name of `decl`, prefixed with its module if `qualify` holds the name ([`Types.clashing`]). A
--- declaration in a block is written with the module it is in.
function Types.spelled(decl: Decl, qualify?: {string: boolean}): string
  if qualify == nil or qualify[decl.name] ~= true then
    return decl.name
  end
  return base_module(decl.module) .. "." .. decl.name
end

--- Returns the names shared by two declarations from different modules in `types` (such as `Request` from two
--- modules), or nil if none clash. A single text that shows all of `types` writes those names with their modules
--- ([`Types.display`]'s `qualify`). Literal types and records shown by their fields are not names, though the fields
--- of those records are inspected.
function Types.clashing(types: {Type}): {string: boolean}?
  local seen: mut {string: Decl} = {}
  local visited: mut {integer: boolean} = {}
  local out: mut {string: boolean} = {}
  local any = false
  local function walk(t: Type)
    if visited[t.id] == true then
      return
    end
    visited[t.id] = true
    if (t.tag == "named") then
      local decl = t.decl
      local body = decl.body
      if body ~= nil and (Types.inferred_record(decl) or Types.shape_record(decl)) then
        for _, f in ipairs(body.fields) do
          walk(f.type)
        end
      elseif Types.literal_value(t) == nil then
        local held = seen[decl.name]
        if held == nil then
          seen[decl.name] = decl
        elseif base_module(held.module) ~= base_module(decl.module) then
          -- Two declarations in one module (a block's own beside the top level's) would read alike even with the
          -- module prefix.
          out[decl.name] = true
          any = true
        end
      end
    end
    for _, part in ipairs(Types.parts(t)) do
      walk(part)
    end
  end
  for _, t in ipairs(types) do
    walk(t)
  end
  return if any then out else nil end
end

function Types.display(t: Type, binders?: {{string}}, fns?: {integer: {string}}, params?: {string},
                       qualify?: {string: boolean}): string
  -- The names belong to the function an optional type holds.
  local root = t
  if t.tag == "union" and t.nilable and #t.members == 1 then
    root = t.members[1]
  end
  local names: Names = { binders = {}, budget = DISPLAY_BUDGET, root = root, fns = fns, params = params, qualify = qualify }
  for _, b in ipairs(binders or {}) do
    names.binders[#names.binders + 1] = b
  end
  return Show.show(t, names, false)
end

-- The store -------------------------------------------------------------------

local function owned(store: Store, t: Type)
  if t.owner ~= store.owner and (t.owner == 0 or t.owner ~= store.base) then
    error("types: a type of another store, or one that a refused decode took back", 3)
  end
end

--- Sets the flags of `t` from the types it is made of: how many binders outside it its variables
--- reach, whether a view of it differs, how many types its text has and how deeply it nests.
local function measure(t: Type)
  local open, changes, weight, height = 0, false, 1, 0
  for _, part in ipairs(Types.parts(t)) do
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
local function intern(store: Store, candidate: Type): Type
  local key = render(candidate, id_text)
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

local function atom_of(store: Store, name: Atom_tag): Type
  local found = store.atoms[name]
  if found == nil then
    error("types: no atom named " .. tostring(name), 2)
  end
  return found
end

local record Gathered
  members: mut {Type}
  seen: mut {integer: boolean}
  mut nilable: boolean
  mut any: boolean
  mut invalid: boolean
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
  return digest_text(a) < digest_text(b)
end

local function union_of(store: Store, members: {Type}): Type
  local g: Gathered = { members = {}, seen = {}, nilable = false, any = false, invalid = false }
  for _, m in ipairs(members) do
    owned(store, m)
    gather(g, m)
  end
  if g.invalid then
    return store.invalid
  end
  if g.any then
    return store.any
  end
  local seen = g.seen
  local yes, no = atom_of(store, "true"), atom_of(store, "false")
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
    local d = digest_text(m)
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
  return intern(store, union)
end

--- Returns the key for a path in the store's tables. It prefixes `module` with its length so no two module-and-name
--- pairs produce the same key.
local function path_key(module: string, name: string): string
  return tostring(#module) .. ":" .. module .. name
end

--- Checks variables in `t` at `level` binders deep that target the enclosing binder of `count` parameters. Returns a
--- reason if one has no matching parameter, or "" otherwise. `seen` holds what was visited.
local function unbound(t: Type, level: integer, count: integer, seen: mut {string: boolean}): string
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
  for _, part in ipairs(Types.parts(t)) do
    local why = unbound(part, inside, count, seen)
    if why ~= "" then
      return why
    end
  end
  return ""
end

--- Raises if `bound` is not a valid type parameter bound: a built-in bound, or a named interface with no
--- arguments.
local function bound_ok(store: Store, bound: Type)
  owned(store, bound)
  if Types.builtin_bound(bound) then
    return
  end
  if not ((bound.tag == "named")) or bound.decl.kind ~= "interface" or #bound.args > 0 then
    error("types: a type parameter is bounded by an interface with no arguments, or by `Ordered`, `Numeric`, `Key` or `Some`, not " ..
        Types.display(bound), 3)
  end
end

--- Returns `alt` as `store` keeps it, or nil if it contains `never` and is not a list.
local function normal_alt(store: Store, alt: Alt): Alt?
  local items: mut {Type} = {}
  for i, item in ipairs(alt.items) do
    owned(store, item)
    if item.tag == "never" then
      return nil
    end
    items[i] = item
  end
  local tail = alt.tail
  if tail ~= nil then
    owned(store, tail)
    if tail.tag == "never" then
      tail = nil
    end
  end
  return { items = items, tail = tail }
end

local record Keyed
  text: string
  alt: Alt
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

local function declaration_name(module: string, names: {string}): string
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
local function set_arity(store: Store, decl: Decl, arity: integer)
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
  for _, use in ipairs(store.pending[path_key(decl.module, decl.name)] or {}) do
    if #use.args ~= arity then
      error("types: " .. decl.name .. " takes " .. tostring(arity) .. " type arguments, not " .. tostring(#use.args), 3)
    end
  end
  note(store, decl)
  decl.arity = arity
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
    for _, part in ipairs(Types.parts(t)) do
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
      if dead[decl] ~= true and Types.shape_record(decl) and body ~= nil then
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
        for _, part in ipairs(Types.parts(t)) do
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
    self.interned[render(t, id_text)] = nil
    t.owner = 0
  end
  local kept: mut {Decl} = {}
  for _, decl in ipairs(self.list) do
    if dead[decl] == true then
      local key = path_key(decl.module, decl.name)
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

function Types.literal(store: Store, value: string): Type
  local name = literal_name(value)
  local decl = store:declare("enum", Types.LITERALS, { name }, 0)
  if decl.body == nil then
    store:define(decl, { tparams = {}, supers = {}, fields = {}, methods = {}, values = { value } })
  end
  return store:named(decl)
end

function Types.unfold(t: Type): Type
  if (t.tag == "named") and t.decl.kind == "alias" then
    local body = t.decl.body
    local named: Type? = nil
    if body ~= nil then
      named = body.alias
    end
    if named ~= nil then
      return named
    end
  end
  return t
end

--- Returns true if `test` is false for the tag of every member of `t` (unfolding each alias and treating the nil flag
--- as `nil`). Returns false for a type it cannot read: an alias with no body, or one met more than `MEMBER_DEPTH`
--- aliases deep. An alias names itself only inside an array or a map, so the walk ends.
local MEMBER_DEPTH <const> = 32
local function no_member(t: Type, test: function(string): boolean, depth: integer): boolean
  local whole = Types.unfold(t)
  if (whole.tag == "named") and whole.decl.kind == "alias" then
    return false
  elseif depth > MEMBER_DEPTH then
    return false
  elseif (whole.tag == "union") then
    if whole.nilable and test("nil") then
      return false
    end
    for _, m in ipairs(whole.members) do
      if not no_member(m, test, depth + 1) then
        return false
      end
    end
    return true
  end
  return not test(whole.tag)
end

function Types.present(t: Type): boolean
  return no_member(t, function(tag: string): boolean
    return tag == "nil" or tag == "any" or tag == "var" or tag == "never" or tag == "invalid"
  end, 0)
end

local function present_within(t: Type, bounded: function(v: Var): boolean, depth: integer): boolean
  local whole = Types.unfold(t)
  if (whole.tag == "named") and whole.decl.kind == "alias" then
    return false
  elseif depth > MEMBER_DEPTH then
    return false
  elseif (whole.tag == "union") then
    if whole.nilable then
      return false
    end
    for _, m in ipairs(whole.members) do
      if not present_within(m, bounded, depth + 1) then
        return false
      end
    end
    return true
  elseif (whole.tag == "var") then
    return bounded(whole)
  end
  return Types.present(whole)
end

function Types.present_where(t: Type, bounded: function(v: Var): boolean): boolean
  return present_within(t, bounded, 0)
end

function Types.may_be_false(t: Type): boolean
  return not no_member(t, function(tag: string): boolean
    return tag == "boolean" or tag == "false" or tag == "any" or tag == "var" or tag == "invalid"
  end, 0)
end

function Types.listing_cycle(decl: Decl, supers: {Type}): Decl?
  local seen: mut {Decl: boolean} = {}
  local stack: mut {Decl} = {}
  for _, super in ipairs(supers) do
    if (super.tag == "named") then
      stack[#stack + 1] = super.decl
    end
  end
  while #stack > 0 do
    local d = stack[#stack]
    stack[#stack] = nil
    if d == decl then
      return decl
    end
    local body = d.body
    if seen[d] ~= true and body ~= nil then
      seen[d] = true
      for _, super in ipairs(body.supers) do
        if (super.tag == "named") then
          if super.decl == decl then
            return d
          end
          stack[#stack + 1] = super.decl
        end
      end
    end
  end
  return nil
end

--- Returns `body` as `store` keeps it: copied, with each omittable field typed `T?`. Raises if `body` does not suit
--- `decl`, or if it lists `decl` itself.
local function normal_body(store: Store, decl: Decl, body: Body): Body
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
      bound_ok(store, bound)
      roots[#roots + 1] = bound
    end
    if not is_binding_name(tp.name) then
      error("types: a type parameter's name is a name the lexer reads and does not reserve, not " ..
          string.format("%q", tp.name), 3)
    end
    made.tparams[#made.tparams + 1] = { name = tp.name, bound = bound }
  end
  for _, super in ipairs(body.supers) do
    owned(store, super)
    if super.tag ~= "named" then
      error("types: a declaration lists named types after `is`", 3)
    end
    made.supers[#made.supers + 1] = super
    roots[#roots + 1] = super
  end
  local through = Types.listing_cycle(decl, made.supers)
  if through ~= nil then
    error("types: " .. decl.name .. " lists itself" ..
        (if through ~= decl then ", through " .. through.name else "" end), 3)
  end
  for _, field in ipairs(body.fields) do
    owned(store, field.type)
    local omittable = field.omittable == true
    local t = if omittable then store:optional(field.type) else field.type end
    made.fields[#made.fields + 1] = { name = field.name, type = t, mut = field.mut == true, omittable = omittable,
      params = field.params }
    roots[#roots + 1] = t
  end
  local array = body.array
  if array ~= nil then
    owned(store, array)
    made.array = array
    made.array_mut = body.array_mut
    roots[#roots + 1] = array
  end
  for _, method in ipairs(body.methods) do
    owned(store, method.type)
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
    owned(store, named)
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
      error("types: " .. Types.display(root) .. " in " .. decl.name .. " names a variable of no binder", 3)
    end
    local why = unbound(root, 0, #made.tparams, checked)
    if why ~= "" then
      error("types: " .. why .. " in " .. decl.name, 3)
    end
  end
  return made
end

--- Gives `body` to a bodiless `decl`, after checking uses made of `decl` before its parameters were known.
local function give_body(store: Store, decl: Decl, body: Body)
  local held = decl.arity
  if held ~= nil and held ~= #body.tparams then
    error("types: " .. decl.name .. " takes " .. tostring(held) .. " type arguments, not " .. tostring(#body.tparams), 3)
  end
  local key = path_key(decl.module, decl.name)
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

-- Declaration text -----------------------------------------------------------------

--- Returns ` (params "a" "b")` for the names a function field's parameters were declared with, or "" if `params` is
--- nil.
local function params_text(params?: {string}): string
  if params == nil then return "" end
  local quoted_names: mut {string} = {}
  for _, name in ipairs(params) do
    quoted_names[#quoted_names + 1] = quote(name)
  end
  return " (params " .. table.concat(quoted_names, " ") .. ")"
end

--- Returns `(opt T)` for an omittable slot (a parameter or a field), or `T`.

local function slot_text(type_: Type, omittable: boolean?): string
  if omittable == true then
    return "(opt " .. written(type_) .. ")"
  end
  return written(type_)
end

--- Returns the text of `decl` with `body`.
local function declaration_text(decl: Decl, body: Body): string
  local parts: mut {string} = { "(decl ", decl.kind, " ", decl.text }
  parts[#parts + 1] = " (tparams"
  for _, tp in ipairs(body.tparams) do
    parts[#parts + 1] = " (tparam " .. quote(tp.name)
    local bound = tp.bound
    if bound ~= nil then
      parts[#parts + 1] = " " .. written(bound)
    end
    parts[#parts + 1] = ")"
  end
  parts[#parts + 1] = ") (supers"
  for _, super in ipairs(body.supers) do
    parts[#parts + 1] = " " .. written(super)
  end
  parts[#parts + 1] = ") (fields"
  for _, field in ipairs(body.fields) do
    parts[#parts + 1] = " (field " .. quote(field.name) .. (if field.mut == true then " mut " else " " end) ..
      slot_text(field.type, field.omittable) .. params_text(field.params) .. ")"
  end
  parts[#parts + 1] = ") (elements"
  local array = body.array
  if array ~= nil then
    parts[#parts + 1] = (if body.array_mut == true then " mut " else " " end) .. written(array)
  end
  parts[#parts + 1] = ") (methods"
  for _, method in ipairs(body.methods) do
    parts[#parts + 1] = " (method " .. quote(method.name) .. " " .. written(method.type) .. params_text(method.params) .. ")"
  end
  parts[#parts + 1] = ") (values"
  for _, v in ipairs(body.values) do
    parts[#parts + 1] = " " .. quote(v)
  end
  parts[#parts + 1] = ")"
  local numbers = body.numbers
  if numbers ~= nil then
    parts[#parts + 1] = " (numbers"
    for _, n in ipairs(numbers) do
      parts[#parts + 1] = " " .. quote(tostring(n))
    end
    parts[#parts + 1] = ")"
  end
  local named = body.alias
  if named ~= nil then
    parts[#parts + 1] = " (alias " .. written(named) .. ")"
  end
  local ddl = body.schema
  if ddl ~= nil then
    parts[#parts + 1] = " (schema " .. quote(ddl) .. ")"
  end
  parts[#parts + 1] = ")"
  return table.concat(parts)
end

--- Returns the text spelled by a shape declaration's name: its fields as a declaration writes them.
local function shape_fields_text(fields: {Types.Field}): string
  local parts: mut {string} = {}
  for _, field in ipairs(fields) do
    parts[#parts + 1] = " (field " .. quote(field.name) .. " " .. slot_text(field.type, field.omittable) .. ")"
  end
  return table.concat(parts)
end

function Types.shape_record(decl: Decl): boolean
  return decl.module == Types.SHAPES
end

function Types.decl_name(decl: Decl): string
  local body = decl.body
  if body == nil or not Types.shape_record(decl) then
    return decl.name
  end
  local fields: mut {string} = {}
  for _, f in ipairs(body.fields) do
    local shown_type = Types.display(f.type)
    if f.omittable == true and shown_type:sub(-1) == "?" then
      shown_type = shown_type:sub(1, -2)
    end
    fields[#fields + 1] = f.name .. (if f.omittable == true then "?" else "" end) .. ": " .. shown_type
  end
  return "{ " .. table.concat(fields, ", ") .. " }"
end

function Types.shape(store: Store, fields: {Types.Field}): Type
  local sorted: mut {Types.Field} = {}
  for _, f in ipairs(fields) do
    -- `a?: T?` is `a?: T`: a field that may be left out may be nil, and both are named the same.
    local t = if f.omittable == true and (f.type.tag == "union") and f.type.nilable then store:non_nil(f.type) else f.type end
    sorted[#sorted + 1] = { name = f.name, type = t, omittable = if f.omittable == true then true else nil end }
  end
  table.sort(sorted, function(a: Types.Field, b: Types.Field): boolean return a.name < b.name end)
  local decl = store:declare("record", Types.SHAPES, { shape_name(shape_fields_text(sorted)) }, 0)
  if decl.body == nil then
    store:define(decl, { tparams = {}, supers = {}, fields = sorted, methods = {}, values = {} })
  end
  return store:named(decl)
end

function Types.encode_declaration(decl: Decl): string
  local body = decl.body
  if body == nil then
    error("types: " .. decl.name .. " has no body", 2)
  end
  return declaration_text(decl, body)
end

-- Decoding ---------------------------------------------------------------------------

local record Reader
  text: string
  mut at: integer
  store: Store
end

local function fail(r: Reader, message: string): never
  error("types: " .. message .. " (at byte " .. tostring(r.at) .. ")", 0)
end

local function skip(r: Reader)
  r.at = r.text:find("%S", r.at) or (#r.text + 1)
end

--- Returns what comes next: "(", ")", a quote, "a" for an atom, or "" at the end.
local function peek(r: Reader): string
  skip(r)
  local c = r.text:sub(r.at, r.at)
  if c == "(" or c == ")" or c == '"' or c == "" then
    return c
  end
  return "a"
end

local function open(r: Reader)
  if peek(r) ~= "(" then
    fail(r, "expected (")
  end
  r.at = r.at + 1
end

local function close(r: Reader)
  if peek(r) ~= ")" then
    fail(r, "expected )")
  end
  r.at = r.at + 1
end

local function atom(r: Reader): string
  skip(r)
  local word = r.text:match("^[%w_%.]+", r.at)
  if word == nil then
    fail(r, "expected a word")
  end
  r.at = r.at + #word
  return word
end

local function integer(r: Reader): integer
  local word = atom(r)
  local n = if word:match("^%d+$") ~= nil and #word < 10 then math.tointeger(tonumber(word)) else nil end
  if n == nil then
    fail(r, "expected a number, not " .. word)
  end
  return n
end

local function string_of(r: Reader): string
  if peek(r) ~= '"' then
    fail(r, "expected a string")
  end
  local text = r.text
  local out: mut {string} = {}
  local from = r.at + 1
  while true do
    local stop = text:find('["\\]', from)
    if stop == nil then
      fail(r, "unclosed string")
    end
    out[#out + 1] = text:sub(from, stop - 1)
    if text:sub(stop, stop) == '"' then
      r.at = stop + 1
      return table.concat(out)
    end
    local digits = text:match("^%d%d%d", stop + 1)
    local byte = if digits ~= nil then math.tointeger(tonumber(digits)) else nil end
    if byte == nil or byte > 255 then
      fail(r, "a string has a bad escape")
    end
    out[#out + 1] = string.char(byte)
    from = stop + 4
  end
end

--- Returns the word after the next `(` without reading it, or "" if the next token is not `(`.
local function head(r: Reader): string
  skip(r)
  return r.text:match("^%(%s*([%w_%.]+)", r.at) or ""
end

local function expect(r: Reader, word: string)
  open(r)
  local found = atom(r)
  if found ~= word then
    fail(r, "(" .. word .. " expected, not (" .. found)
  end
end

--- Readers called before they are defined.
local record Read
end

--- Enters one more level of nesting, failing if depth exceeds `MAX_DEPTH`.
local function descend(r: Reader)
  local store = r.store
  store.depth = store.depth + 1
  if store.depth > MAX_DEPTH then
    fail(r, "text nests deeper than " .. tostring(MAX_DEPTH))
  end
end

--- Returns the declaration at `module` and `name`, from the store or the loader.
local function resolve(r: Reader, module: string, name: string): Decl
  local store = r.store
  local found = store:find(module, name)
  if found ~= nil then
    -- A declaration that is not being read must have a body. A declaration with no body was declared and never
    -- defined.
    if found.body == nil and store.building[path_key(module, name)] ~= true then
      fail(r, "the declaration " .. module .. " " .. name .. " has no body")
    end
    return found
  end
  local fields = if module == Types.SHAPES then shape_of_name(name) else nil end
  if fields ~= nil then
    -- A shape's declaration is read from its name, in any store.
    return Read.read_declaration(store, "(decl record " .. quote(module) .. " " .. quote(name) .. " (tparams) (supers) (fields" ..
        fields .. ") (elements) (methods) (values))", module, name)
  end
  local literal = if module == Types.LITERALS then literal_of_name(name) else nil end
  if literal ~= nil then
    -- A literal type's declaration is made from its name, in any store.
    local t = Types.literal(store, literal)
    return if (t.tag == "named") then t.decl else fail(r, "a literal type is an enum") end
  end
  local loader = store.loader
  if loader ~= nil then
    local text = loader(module, name)
    if text ~= nil then
      return Read.read_declaration(store, text, module, name)
    end
  end
  return fail(r, "there is no declaration " .. module .. " " .. name)
end

--- Reads a parameter or field type and whether `(opt T)` marks it omittable.
local function read_slot(r: Reader): Type, boolean
  if head(r) == "opt" then
    expect(r, "opt")
    local t = Read.read_type(r)
    close(r)
    return t, true
  end
  return Read.read_type(r), false
end

--- Reads the names inside ` (params ...)` if `r` is at one, or returns nil otherwise.
local function read_params(r: Reader): {string}?
  if peek(r) ~= "(" or head(r) ~= "params" then return nil end
  expect(r, "params")
  local names: mut {string} = {}
  while peek(r) ~= ")" do names[#names + 1] = string_of(r) end
  close(r)
  return names
end

local function read_types(r: Reader): mut {Type}
  local out: mut {Type} = {}
  while peek(r) ~= ")" do
    out[#out + 1] = Read.read_type(r)
  end
  return out
end

local function read_alt(r: Reader): Alt
  open(r)
  local items: mut {Type} = {}
  local tail: Type?
  while peek(r) ~= ")" do
    local word = head(r)
    if word == "..." then
      expect(r, "...")
      tail = Read.read_type(r)
      close(r)
    else
      items[#items + 1] = Read.read_type(r)
    end
  end
  close(r)
  return { items = items, tail = tail }
end

local function read_fn(r: Reader): Type
  expect(r, "tp")
  local tparams: mut {TParam} = {}
  while peek(r) ~= ")" do
    skip(r)
    if r.text:match("^_%f[^%w_%.]", r.at) ~= nil then
      atom(r)
      tparams[#tparams + 1] = {}
    else
      tparams[#tparams + 1] = { bound = Read.read_type(r) }
    end
  end
  close(r)
  open(r)
  local params: mut {Param} = {}
  local rest: Type?
  while peek(r) ~= ")" do
    if head(r) == "rest" then
      expect(r, "rest")
      rest = Read.read_type(r)
      close(r)
    else
      local t, omittable = read_slot(r)
      params[#params + 1] = { type = t, omittable = omittable }
    end
  end
  close(r)
  expect(r, "rets")
  local rets: mut {Alt} = {}
  while peek(r) ~= ")" do
    rets[#rets + 1] = read_alt(r)
  end
  close(r)
  return r.store:fn({ tparams = tparams, params = params, rest = rest, rets = rets })
end

function Read.read_type(r: Reader): Type
  descend(r)
  local store = r.store
  local result: Type = store.invalid
  local c = peek(r)
  if c == "a" then
    local word = atom(r)
    local found = store.atoms[word]
    if found == nil then
      fail(r, "there is no type " .. word)
    end
    result = found
  elseif c == "(" then
    open(r)
    local word = atom(r)
    if word == "array" or word == "marray" then
      result = store:array(Read.read_type(r), word == "marray")
    elseif word == "map" or word == "mmap" then
      local key = Read.read_type(r)
      result = store:map(key, Read.read_type(r), word == "mmap")
    elseif word == "union" then
      result = store:union(read_types(r))
    elseif word == "ref" or word == "val" then
      local module = string_of(r)
      local name = string_of(r)
      local decl = resolve(r, module, name)
      result = store:named(decl, read_types(r), word == "val")
    elseif word == "var" then
      local depth = integer(r)
      result = store:var(depth, integer(r))
    elseif word == "fn" then
      result = read_fn(r)
    else
      fail(r, "there is no form " .. word)
    end
    close(r)
  else
    fail(r, "expected a type")
  end
  store.depth = store.depth - 1
  return result
end

local function read_field_names(name: string): {string}
  local names: mut {string} = {}
  for part in (name .. "."):gmatch("([^.]*)%.") do
    names[#names + 1] = part
  end
  return names
end

--- Fails unless `r`'s text is UTF-8, which the text of every module and name is.
local function check_utf8(r: Reader)
  if utf8.len(r.text) == nil then
    fail(r, "text is not UTF-8")
  end
end

--- Reads the body of `decl` from `r`, after `(decl`, the kind, the path, and `(tparams` have been read.
local function read_body(r: Reader, decl: Decl): Body
  local store = r.store
  local body: Body = { tparams = {}, supers = {}, fields = {}, methods = {}, values = {} }
  while peek(r) ~= ")" do
    expect(r, "tparam")
    local param: DeclParam = { name = string_of(r) }
    if peek(r) ~= ")" then
      param.bound = Read.read_type(r)
    end
    close(r)
    body.tparams[#body.tparams + 1] = param
  end
  close(r)
  -- Declare the arity before reading the rest of the body, which may use `decl`.
  store:declare(decl.kind, decl.module, decl.names, #body.tparams)
  expect(r, "supers")
  body.supers = read_types(r)
  close(r)
  expect(r, "fields")
  while peek(r) ~= ")" do
    expect(r, "field")
    local field_name = string_of(r)
    local mutable = false
    skip(r)
    if r.text:match("^mut%f[^%w_%.]", r.at) ~= nil then
      atom(r)
      mutable = true
    end
    local t, omittable = read_slot(r)
    local params = read_params(r)
    close(r)
    body.fields[#body.fields + 1] = { name = field_name, type = t, mut = mutable, omittable = omittable, params = params }
  end
  close(r)
  expect(r, "elements")
  skip(r)
  local array_mut = r.text:match("^mut%f[^%w_%.]", r.at) ~= nil
  if array_mut then
    atom(r)
  end
  if peek(r) ~= ")" then
    body.array = Read.read_type(r)
    body.array_mut = array_mut
  elseif array_mut then
    fail(r, "`mut` with no array part")
  end
  close(r)
  expect(r, "methods")
  while peek(r) ~= ")" do
    expect(r, "method")
    local method_name = string_of(r)
    local method_type = Read.read_type(r)
    table.insert(body.methods, { name = method_name, type = method_type, params = read_params(r) })
    close(r)
  end
  close(r)
  expect(r, "values")
  while peek(r) ~= ")" do
    table.insert(body.values, string_of(r))
  end
  close(r)
  if head(r) == "numbers" then
    expect(r, "numbers")
    local numbers: mut {integer} = {}
    while peek(r) ~= ")" do
      local text = string_of(r)
      local n = if text:match("^%-?%d+$") ~= nil and #text < 21 then math.tointeger(tonumber(text)) else nil end
      if n == nil then
        fail(r, "expected an integer, not " .. text)
      end
      numbers[#numbers + 1] = n
    end
    close(r)
    body.numbers = numbers
  end
  skip(r)
  if r.text:match("^%(alias%f[^%w_]", r.at) ~= nil then
    expect(r, "alias")
    body.alias = Read.read_type(r)
    close(r)
  end
  if peek(r) == "(" then
    expect(r, "schema")
    body.schema = string_of(r)
    close(r)
  end
  return body
end

--- Reads the declaration that `text` spells, with path `module` and `name` if given. Defines it in `store`, or checks
--- that `store` already defines it the same way.
function Read.read_declaration(store: Store, text: string, module: string?, name: string?): Decl
  local r: Reader = { text = text, at = 1, store = store }
  check_utf8(r)
  descend(r)
  expect(r, "decl")
  local kind = atom(r)
  local decl_kind = DECL_KINDS[kind]
  if decl_kind == nil then
    fail(r, "there is no declaration kind " .. kind)
  end
  local path_module = string_of(r)
  local path_name = string_of(r)
  if (module ~= nil and module ~= path_module) or (name ~= nil and name ~= path_name) then
    fail(r, "the declaration " .. path_module .. " " .. path_name .. " answers for " .. tostring(module) .. " " .. tostring(name))
  end
  local decl = store:declare(decl_kind, path_module, read_field_names(path_name))
  local key = path_key(path_module, path_name)
  local first = store.building[key] ~= true
  if first then
    store.building[key] = true
    store.building_order[#store.building_order + 1] = key
  end
  expect(r, "tparams")
  local body = read_body(r, decl)
  close(r)
  skip(r)
  if r.at <= #text then
    fail(r, "text follows the declaration")
  end
  local made = normal_body(store, decl, body)
  local held = decl.body
  if held ~= nil then
    if declaration_text(decl, made) ~= declaration_text(decl, held) then
      fail(r, "the text differs from the declaration " .. decl.name .. " the store holds")
    end
  else
    give_body(store, decl, made)
  end
  if first then
    store.building[key] = nil
    store.building_order[#store.building_order] = nil
  end
  store.depth = store.depth - 1
  return decl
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
    store.declared[path_key(decl.module, decl.name)] = nil
    decl.owner = 0
    store.list[#store.list] = nil
  end
  for id = store.count, mark.count + 1, -1 do
    local t = store.types[id]
    if t ~= nil then
      store.interned[render(t, id_text)] = nil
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
local class Made is Types.Store
  function atom(self, name: Atom_tag): Type
    return atom_of(self, name)
  end

  function array(self, element: Type, mutable?: boolean): Type
    owned(self, element)
    local array: Array = {
      tag = "array", atom = false, id = 0, owner = self.owner, digest = "", open = 0, has_mut = false,
      weight = 1, height = 1,
      element = element, mut = mutable == true,
    }
    return intern(self, array)
  end

  function map(self, key: Type, value: Type, mutable?: boolean): Type
    owned(self, key)
    owned(self, value)
    local map: Map = {
      tag = "map", atom = false, id = 0, owner = self.owner, digest = "", open = 0, has_mut = false,
      weight = 1, height = 1,
      key = key, value = value, mut = mutable == true,
    }
    return intern(self, map)
  end

  function union(self, members: {Type}): Type
    return union_of(self, members)
  end

  function optional(self, t: Type): Type
    owned(self, t)
    if (t.tag == "union") and t.nilable then
      return t
    end
    return union_of(self, { t, atom_of(self, "nil") })
  end

  function non_nil(self, t: Type): Type
    owned(self, t)
    if (t.atom == true) and t.tag == "nil" then
      return self.never
    elseif (t.tag == "union") and t.nilable then
      return union_of(self, t.members)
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
    return intern(self, var)
  end

  function named(self, decl: Decl, args?: {Type}, value?: boolean): Type
    if decl.owner ~= self.owner and (decl.owner == 0 or decl.owner ~= self.base) then
      error("types: a declaration of another store", 2)
    end
    local copied: mut {Type} = {}
    for i, a in ipairs(args or {}) do
      owned(self, a)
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
    local made = intern(self, named)
    if arity == nil and made == named then
      -- Checked when the declaration says how many it takes.
      local key = path_key(decl.module, decl.name)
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
        bound_ok(self, bound)
      end
      tparams[i] = { bound = bound }
    end
    local params: mut {Param} = {}
    for i, p in ipairs(spec.params or {}) do
      owned(self, p.type)
      local omittable = p.omittable == true
      params[i] = { type = if omittable then self:optional(p.type) else p.type end, omittable = omittable }
    end
    local rest = spec.rest
    if rest ~= nil then
      owned(self, rest)
    end
    local keyed: mut {Keyed} = {}
    local given: {Alt} = spec.rets or { { items = {} } }
    for _, alt in ipairs(given) do
      local normal = normal_alt(self, alt)
      if normal ~= nil then
        keyed[#keyed + 1] = { text = render_alt(normal, digest_text), alt = normal }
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
      for _, part in ipairs(Types.parts(f)) do
        local why = unbound(part, 0, #tparams, seen)
        if why ~= "" then
          error("types: " .. why, 2)
        end
      end
    end
    return intern(self, f)
  end

  function size(self): integer
    return self.count
  end

  function declare(self, kind: Types.DeclKind, module: string, names: {string}, arity?: integer): Decl
    if arity ~= nil and (math.type(arity) ~= "integer" or arity < 0) then
      error("types: a declaration takes 0 or more type arguments", 2)
    end
    local name = declaration_name(module, names)
    local key = path_key(module, name)
    local under = self.under
    local found = self.declared[key] or (if under ~= nil then under.declared[key] else nil end)
    if found ~= nil then
      if found.kind ~= kind then
        error("types: " .. module .. " " .. name .. " is declared as a " .. found.kind .. ", not a " .. kind, 2)
      end
      if arity ~= nil then
        set_arity(self, found, arity)
      end
      return found
    end
    local copied: mut {string} = {}
    for i, n in ipairs(names) do
      copied[i] = n
    end
    local decl: Decl = {
      kind = kind, module = module, names = copied, name = name, owner = self.owner,
      text = quote(module) .. " " .. quote(name), arity = arity,
    }
    self.declared[key] = decl
    self.list[#self.list + 1] = decl
    return decl
  end

  function find(self, module: string, name: string): Decl?
    local key = path_key(module, name)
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
    give_body(self, decl, normal_body(self, decl, body))
    return decl
  end

  function decode(self, text: string): Type?, string
    local r: Reader = { text = text, at = 1, store = self }
    local read: mut {Type} = {}
    local why = attempt(self, function()
      check_utf8(r)
      read[1] = Read.read_type(r)
      skip(r)
      if r.at <= #text then
        fail(r, "text follows the type")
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
      read[1] = Read.read_declaration(self, text, nil, nil)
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

return Types
