--- The forms of a type in the checker's store ([`lang.types`]): each form's record, the parts they hold, a declaration
--- and its body, and the interface of the store. Types only: this module has no code.

local record TypeForms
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

  --- A type variable ([`lang.types`] has the numbering).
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
end

return TypeForms
