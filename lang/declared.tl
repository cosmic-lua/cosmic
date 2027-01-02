--- What [`lang.declarations`] knows of each module's declarations, the codes of its errors, and what is asked of a
--- declaration once it is lowered. Use [`lang.declarations`]; this module is separate only to keep it smaller.

local Ast = require("lang.ast")
local Relation = require("lang.relation")
local Scopes = require("lang.scopes")
local Types = require("lang.types")
local type Type = Types.Type
local type Named = Types.Named
local type Store = Types.Store
local type Decl = Types.Decl

--- What the program knows of each module's declarations, and what is asked of a declaration once it is lowered.
local record Declared
  --- What an error is, so that a reader does not parse its `msg`.
  enum Code
    -- a type that lists an interface and declares one of its fields differently, or a class that lacks one of its
    -- methods
    "interface_disagrees"
    -- a type after `is` that is not an interface
    "super_not_interface"
    -- a declaration that lists itself, directly or through what it lists
    "super_cycle"
    -- a declaration whose listings are more than the judge follows, or nest too deep
    "listing_too_large"
    -- a union of records without a shared fixed enum field whose values are in one member each
    "untagged_union"
    -- `{T?}`, `{K: V?}` or an instance that makes one
    "array_of_optional"
    -- a map keyed by `number`
    "float_key"
    -- a map keyed by a type that is not a key
    "key_type"
    -- a record type in braces that holds a type parameter
    "shape_generic"
    -- a field or method named twice
    "repeated_field"
    -- an enum value written twice
    "repeated_value"
    -- a count of type arguments that the declaration does not take
    "type_arguments"
    -- a type that nests deeper than a store allows
    "type_too_deep"
    -- an alias that names itself
    "alias_cycle"
    -- a type parameter with a bound that is not an interface
    "bound_not_interface"
    -- `Ordered`, `Numeric`, `Key` or `Some`, a bound, written as the type of a value
    "bound_as_type"
    -- two return lists that no position of `true` and `false` tells apart
    "lists_overlap"
    -- a type argument that neither lists nor has the fields of the interface its parameter is bounded by
    "bound_not_met"
    -- a declaration that names a type parameter of the code around it
    "outer_type_parameter"
    -- a type that a module, a record or the declared globals do not have
    "member_missing"
    -- a parameter of a method with no type
    "param_untyped"
    -- a metamethod with the wrong signature: `__close` taking more than the value and error object or returning a
    -- value, `__gc` taking more than the value or returning a value, `__tostring` not returning a string, or `__lt`
    -- or `__le` not taking two values of the class or not returning a boolean
    "metamethod_signature"
    -- a method or function of a class named for a metamethod other than `__close`, `__gc`, `__tostring`, `__lt` and `__le`
    "class_metamethod"
    -- a field named for a metamethod that may be nil
    "optional_metamethod"
    -- `thread`
    "thread_type"
    -- a type parameter that no parameter and no result of its function names
    "unused_type_parameter"
    -- a function statement of a `local schema`, whose handles never reach the table of the schema
    "schema_member"
    -- a `local schema` that joins the `ddl` of a name that is not a schema whose DDL the checker knows
    "schema_unknown"
    -- a field named with two underscores that is not a metamethod name
    "metamethod_unknown"
    -- `is {K: V}` on a record, which declares a map where the array part is a `{T}`
    "array_part_map"
    -- a refusal of the store that no rule above foresaw
    "store_refused"
  end

  --- An error: the scope builder's, with the types it is about.
  record Error
    filename: string
    code: Code
    --- What is wrong, in one line.
    msg: string
    --- How to put it right, written against the program's own names.
    fix: string
    y: integer
    x: integer
    offset: integer
    length: integer
    --- The second place the error involves, such as the first of two names or the declaration of an alias that names
    --- itself.
    other?: Scopes.Place
    --- The types it is about, as the program spells them (`string?`, never `string | nil`).
    types: {string}
  end

  --- The rule behind a code, which `cosmic docs <code>` and the error read alike.
  record Row
    code: Code
    --- The rule, named as the language names it.
    rule: string
    --- Why the language holds it.
    why: string
    --- What the fix says, with the placeholders `<...>` the error fills from the program.
    fix: string
  end

  --- What a name of a declaration stands for.
  record Entry
    --- The store's declaration, for a record, class, interface, enum or userdata.
    mut decl?: Decl
    --- An alias, which makes no declaration.
    mut alias?: AliasInfo
    --- The module the declaration is in, and the names it is nested under, then its own.
    module: string
    names: {string}
    --- On a module's export only: true when the module returns a value of the declaration rather than the table of
    --- its functions. That value is a local declared with the type (`local x: T = ... return x`), or the record of a
    --- declaration file, whose table has exactly the fields the record declares. A declaration file must not name its
    --- module record as the type of an instance (such as a field `update: function(hy, string)` of `record hy`), or
    --- the module's table would be taken to have it.
    instance?: boolean
  end

  --- An alias `type K<T> = ...`.
  record AliasInfo
    name: string
    module: string
    names: {string}
    --- How many type parameters it takes.
    count: integer
    --- Once lowered, the type the alias names, with its parameters as the variables of one binder.
    mut type?: Type
    mut tparams: {Types.DeclParam}
    --- The lowering state: "declared" (not yet lowered), "lowering" (in progress), "done", or "unavailable" (declared
    --- by a module not yet lowered).
    mut state: string
    --- Lowers the alias in the module that declares it, for a use `depth` aliases and `collections` arrays and maps
    --- deep in the lowering in progress. That lowering may belong to another module in the same circle
    --- ([`Declarations.Program.lower_circle`]). This function is nil unless the alias is "declared".
    mut lower?: function(depth: integer, collections: integer)
    --- What its uses must meet ([`Declarations.Program.lower`] computes it when asked).
    mut requires?: Requires
    --- How many arrays and maps the lowering in progress was inside when this alias began, so that a use of
    --- the alias inside itself tells whether an array or a map lies between.
    mut collections?: integer
    --- The declaration of kind `alias` that stands for the alias once a use inside its own body needs a name to hold.
    --- The alias is then recursive, and its uses become uses of that declaration.
    mut decl?: Decl
  end

  --- Which type parameters of a declaration or alias have to be dense (not optional) or keys, and which pass
  --- themselves on to the parameter of another declaration.
  record Requires
    dense: mut {integer: boolean}
    flows: mut {Flow}
  end

  record Flow
    --- The declaration that gets the variable `from` of this one as its argument `into`.
    to: Decl
    from: integer
    into: integer
  end

  --- A module to lower.
  record Input
    --- The module's name: the path without `.tl`, `.d.tl` or `/init`, its slashes as dots.
    module: string
    filename: string
    chunk: Ast.Chunk
    scoped: Scopes.Scoped
    dialect: Ast.Dialect
    --- Whether the module is an entry point. Its return value (a function, or a record with a `main` function) is
    --- called with the command-line words `{string}` (cmd/cosmic/dispatch.tl's `run`). A built program's main module
    --- must be a function (core/main.c). Its returns are held to that ([`lang.check`]'s `entry_signature`).
    entry?: boolean
    --- The lines where a marker (`-- checked: map_field`) holds what the checker finds, as cosmic's own tree may.
    --- What is refused there keeps its type, so a wrong use of it later is found too ([`lang.check.context`]'s
    --- `kept`).
    held?: {integer: boolean}
  end

  --- What lowering a module made.
  record Lowered
    module: string
    --- The errors of the module, in source order. Checks that waited for another module are added
    --- by [`Declarations.Program.errors`] when they run.
    errors: {Error}
    --- The declaration of each record, class, interface and enum, by the id of its node.
    decls: {integer: Decl}
    --- The type of each type node, of each parameter's type node, and of each method (its
    --- function type), by id. A node that failed to lower is `invalid`.
    types: {integer: Type}
    --- The type of each alias's name, by the id of its node: what the alias names with its own
    --- variables.
    aliases: {integer: Type}
    --- What the module returns, if it returns a declaration.
    export?: Entry
    --- The declaration or alias each binding that names one stands for, by the id of the binding
    --- ([`Scopes.Var.id`]): what a name used as a value ([`Fs.read`]) stands for.
    entries: {integer: Entry}
    --- The binding of the module that each record `local record Win is Came` extends, by the id of the record's node.
    extended: {integer: integer}
  end

  --- A module as the program knows it.
  record Module
    name: string
    mut export?: Entry
    --- The type of what the module returns when it is not a declaration, provided its type is written. This covers a
    --- function with written parameters (a `local function` or a literal) and a local declared with a type.
    mut value?: Type
    --- Whether [`Declarations.Program.lower`] ran for it.
    mut lowered: boolean
    --- Whether it declares a global (a type or a value): a module that every other can name with no `require`.
    mut globals: boolean
    errors: mut {Error}
    --- The type parameter names of the generic functions the module declares, keyed by each function type's id.
    --- Errors use these to show a function with the names its author wrote ([`Types.kept_names`]).
    mut fn_names?: mut {integer: {string}}
    --- The types `fn_names` names, held so that the store, which holds its types weakly, keeps each with its id.
    mut fn_named?: mut {Type}
  end

  --- A check that waits for the declarations it reads: it returns whether it ran.
  record Waiting
    module: string
    run: function(): boolean
  end

  --- Declares a module the program lacks, with [`Declarations.Program.declare`], and returns whether it did.
  type Provider = function(module: string): boolean

  --- The store and what every module lowered into it.
  interface Program
    store: Store
    judge: Relation.Judge
    modules: mut {string: Module}
    --- The entries of declarations by module and names, and the declared globals by name.
    entries: mut {string: Entry}
    globals: mut {string: Entry}
    mut waiting: mut {Waiting}
    --- The names of the language's own modules. A `require` of one resolves to the binary's own module, which no
    --- module of the program can replace. A `require` of one the program lacks is a global to use directly.
    library: {string: boolean}
    --- Asked for a module that a type name imports and the program lacks.
    mut provider?: Provider
    requires: mut {Decl: Requires}
    --- The types of the values a declaration file declares as globals (`global print <const> = Lib.print`,
    --- `global arg: {string}`), by name. Each entry holds one type, or a function's overloads in declaration order.
    values: mut {string: {Type}}
    --- The parameter names, by name, for each global a declaration file binds to a record's function field
    --- (`global tostring <const> = StandardLibrary.tostring`). They match what the field writes, as `params` keeps
    --- them. A function type holds no names, so a tool that names call arguments (completion) reads them here. None
    --- for a global with a written type.
    value_params: mut {string: {string}}
    --- The functions given to a declaration by `function R.m(...)` statements, by name. They are members of the
    --- declaration used as a value (`R.m(...)`, the table of its functions), not of its instances ([`Types.Named`]'s
    --- `value`).
    --
    -- TODO: write the statics into the declaration's row once the checker's rows are written. Until then, a module
    -- that imports the declaration reads them from the program.
    statics: mut {Decl: mut {string: Types.Field}}
    --- The fields, by name, of a record in a module in cosmic's grammar that are never nil and never assigned to its
    --- function table by a top-level statement (`function R.m(...)` or `R.m = ...`). The table holds nil for each. A
    --- value of the record holds them: `size: integer`, or `m: function(self: R, ...)` that the constructor fills.
    --- False when a statement assigns the field below a `return` that may hand the table out. In that case, only a
    --- module that requires this one may find nil.
    absent: mut {Decl: mut {string: boolean}}
    --- The parameter names written on each function field of a declaration, by field name and in order, from its
    --- first declaration (`find: function(s: string, pattern: string)` gives `{ "s", "pattern" }`). Uses "" where
    --- only a type is written, and includes no name for `...`. A function type holds no names ([`Types`]), so a tool
    --- that names call arguments (completion) reads them here.
    params: mut {Decl: {string: {string}}}

    --- Makes `name` another name of the module `module`, which the program knows.
    alias: function(Program, name: string, module: string)
    --- Declares the declarations of `input` without lowering their bodies, so a module that imports them can name
    --- them. Declaring the same `input` again keeps the same declarations.
    declare: function(Program, input: Input)
    --- Lowers `input`, declaring it first. Pass modules that require one another together to [`lower_circle`].
    lower: function(Program, input: Input): Lowered
    --- Lowers modules that require one another in the order given, declaring all of them before lowering any. An
    --- alias in one module is lowered where another module first names it, so none finds a type of the circle
    --- missing.
    lower_circle: function(Program, inputs: {Input}): {Lowered}
    --- Returns the errors of `module` so far, including those from checks that waited.
    errors: function(Program, module: string): {Error}
    --- Returns how many checks still wait for a declaration that no module has defined.
    unsettled: function(Program): integer
    --- Returns the names this program's declaration files declare as globals, in the form the scope builder expects.
    scope_globals: function(Program): {string: Scopes.Global}
  end

  --- Every [`Code`], in the order the enum lists them: the codes of `catalog`.
  codes: {Code}

  --- The rule behind each code, in the order the enum lists them.
  catalog: {Row}
end

Declared.catalog = {
  {
    code = "interface_disagrees", rule = "interface agreement",
    why = "a type conforms to an interface by having its fields, and one that lists it with `is` is checked once, where " ..
      "the type is declared: so each field it declares has exactly the interface's type " ..
      "(the receiver of a function field is the implementing type) and is `mut` exactly where the interface is, " ..
      "or a value of the type could not stand for the interface. A field it leaves out comes from the interfaces it lists, which must declare it alike. " ..
      "A class still writes a method for each function field that is neither `mut` nor omittable",
    fix = "declare <field> in <type> as <interface> declares it: <type of the field>",
  },
  {
    code = "super_not_interface", rule = "only an interface is listed",
    why = "the relation takes a type below a named type of another declaration only if that is an interface it " ..
      "lists, so a record, class or enum after `is` could never be used as what it names. The one record that can stand " ..
      "there is what a required module returns: a record at the top level of a module extends it",
    fix = "list an interface here, declare <name> as an interface, or extend a module: `local Came = require(...)`, then " ..
      "`local record Win is Came`",
  },
  {
    code = "super_cycle", rule = "a declaration does not list itself",
    why = "the interfaces a type lists are the ones its listings list in turn, so a declaration that lists itself, " ..
      "even through others, has no end to its list",
    fix = "remove <name> from what <declaration> lists",
  },
  {
    code = "listing_too_large", rule = "the listings of a declaration are bounded",
    why = "the interfaces a declaration lists are found by following each listing with its arguments put in, and " ..
      "a ladder of listings with different arguments grows without a limit the judge could follow",
    fix = "list fewer interfaces, or interfaces whose own listings take the same arguments",
  },
  {
    code = "untagged_union", rule = "tagged unions",
    why = "a record is erased, so a union of records is told apart by a field of a type each member has to " ..
      "itself: a fixed field of a string literal type or an enum, none of whose values another member's has, or " ..
      "a required field, never nil, that no other member declares",
    fix = "give <members> a fixed field of the same name, typed by a string literal of its own in each (`kind: \"a\"`) " ..
      "or by an enum with values different in each, or give each a required field no other declares",
  },
  {
    code = "array_of_optional", rule = "arrays are dense",
    why = "`#`, `ipairs` and `table.insert` are defined on a sequence, and a hole makes each unreliable; a map " ..
      "does not name nil as a value either, since `m[k] = nil` deletes the key",
    fix = "use `{integer: T}` for sparse data, or remove the `?` and keep the missing element out of the array",
  },
  {
    code = "float_key", rule = "numeric keys are integers",
    why = "a float key faults on NaN and `1.0` folds to `1`, so a key read back is not the key written",
    fix = "key by `integer`, and convert a float with `math.tointeger` or `math.floor`",
  },
  {
    code = "key_type", rule = "what a map is keyed by",
    why = "a key is an `integer`, `string`, `boolean`, enum, or a record, class, interface or userdata by " ..
      "identity. A union or optional has more than one way to be equal, and `any` or a function has none the " ..
      "program can name. A type parameter is a valid key only where `Key` or an interface bounds it",
    fix = "key by one of those types, or by an enum that names the keys; bound a type parameter by `Key` (`<K is Key>`)",
  },
  {
    code = "shape_generic", rule = "records are not maps",
    why = "a record type in braces is one type wherever it is written, so its fields cannot name a type parameter of " ..
      "the function or declaration around it",
    fix = "declare a generic record (`local record R<T> ... end`) and name it with its arguments",
  },
  {
    code = "repeated_field", rule = "distinct names",
    why = "a record's fields and a class's fields and methods are one namespace, since an absent field would read " ..
      "as the method of its name; only a declaration file repeats a function-typed field, as an overload",
    fix = "rename or remove one of them",
  },
  {
    code = "repeated_value", rule = "distinct names",
    why = "an enum is the set of its values, so a value written twice is one value; an integer enum's members are " ..
      "told apart by their names and by their integers, so neither is written twice, and no member takes the name of " ..
      "the table's functions `of` and `name`",
    fix = "remove the second <value>, or give it a name or an integer of its own",
  },
  {
    code = "type_arguments", rule = "type arguments",
    why = "a declaration takes the type parameters it declares, no more and no fewer, and a type with no " ..
      "parameters, a primitive and a type parameter take none",
    fix = "write <name> with <count> type arguments",
  },
  {
    code = "type_too_deep", rule = "types are bounded",
    why = "every recursion over a type is bounded by how deeply a type nests, so a type that nests deeper than " ..
      "1000 types, through the aliases it names, is refused",
    fix = "name a part of the type with a record, so that it does not nest",
  },
  {
    code = "alias_cycle", rule = "an alias names a type",
    why = "an alias creates no type, its use is what it names, so one that reaches itself with no declaration " ..
      "between names nothing; one that reaches itself in the elements of an array or the values of a map is given a " ..
      "name instead, and is refused only where it may be nil, has type parameters, or reaches itself elsewhere",
    fix = "declare a record for the part that reaches itself, or reach it through an array or a map",
  },
  {
    code = "bound_not_interface", rule = "a type parameter has one bound, an interface or a built-in one",
    why = "a type parameter ranges over all types unless it has a bound, an interface used with no arguments, or " ..
      "`Ordered`, `Numeric`, `Key` or `Some`, which the operations of the body are checked against",
    fix = "bound <parameter> by an interface with no type parameters, by `Ordered`, `Numeric`, `Key` or `Some`, or leave it " ..
      "unbounded",
  },
  {
    code = "bound_as_type", rule = "a type parameter has one bound, an interface or a built-in one",
    why = "`Ordered`, `Numeric`, `Key` and `Some` say what a type parameter's values take part in; a value of `Ordered` could be " ..
      "a number or a string, and `<` of the two raises, so none is the type of a value",
    fix = "bound a type parameter by it (`<T is Ordered>`) and declare the value `T`",
  },
  {
    code = "lists_overlap", rule = "multiple returns are bound and tested",
    why = "a call that returns one of several lists of values is told apart by " ..
      "a position that is `true` in one and `false` in the other, or `nil` in one and " ..
      "never nil in the other; lists that no position tells apart would be told apart by nothing",
    fix = "make a position `true` in one list and `false` in the other, as `(true, R) | (false, E)` does, or `nil` in " ..
      "one and never nil in the other, as `(R) | (nil, E)` does",
  },
  {
    code = "bound_not_met", rule = "a type parameter has one bound, an interface or a built-in one",
    why = "a type argument takes the place of a type parameter that the body treats as the interface it is bounded by, " ..
      "and a type conforms to an interface by listing it or by having each of its fields as it declares them, so an " ..
      "argument that does neither breaks the body",
    fix = "declare the interface's fields in <type>, or pass a type that has them",
  },
  {
    code = "outer_type_parameter", rule = "a declaration is closed over its own parameters",
    why = "a record, class, interface or alias is one declaration of a module whatever code it stands in, so its " ..
      "body can name its own type parameters and no other",
    fix = "give <declaration> a type parameter of its own and pass <parameter> to it",
  },
  {
    code = "member_missing", rule = "a type is declared",
    why = "a name that a module, a record or the declared globals do not declare names no type",
    fix = "declare <name> in <where>, or import the module that does",
  },
  {
    code = "param_untyped", rule = "annotated parameters",
    why = "the signature of a method is part of its class and crosses modules as a row, so it never depends " ..
      "on a body",
    fix = "write the type: <parameter>: <type>",
  },
  {
    code = "metamethod_signature", rule = "compiler-written classes",
    why = "Lua runs `__close` with the value at the end of its block, `tostring` calls `__tostring` with the " ..
      "value and takes a string, and `<` and `<=` call `__lt` and `__le` with two values and take a boolean, so a class " ..
      "that writes one with other parameters, or returning another type, breaks at the call",
    fix = "write `function __close(self)` (or `function __close(self, err: any)`), `function __tostring(self): string`, " ..
      "or `function __lt(self, other: C): boolean` and `__le` alike",
  },
  {
    code = "class_metamethod", rule = "dispatch only through declared types",
    why = "the table of a class's methods is the metatable of its values, so a method or function of a name that " ..
      "begins with two underscores is read by Lua as a metamethod: a class has `__close`, `__gc`, `__tostring`, `__lt` and `__le` " ..
      "and no other, since no other runs code the program can see; a field of such a name is refused too, since a value " ..
      "that lacks it reads the table for it",
    fix = "rename <name>, and call it as a method (`v:name(...)`)",
  },
  {
    code = "optional_metamethod", rule = "an optional field is a plain value",
    why = "Lua reads a metamethod from the table that has it, so a field named for one that may be nil is a function " ..
      "that may be missing where Lua calls it",
    fix = "make <field> a field the literal always gives, or rename it: a name that begins with two underscores is " ..
      "a metamethod's",
  },
  {
    code = "thread_type", rule = "one name for each type",
    why = "the standard library names the type of a coroutine `Coroutine`, and one type has one name",
    fix = "write `Coroutine`",
  },
  {
    code = "unused_type_parameter", rule = "generic inference is local to the call",
    why = "a type parameter is fixed by the arguments of a call or by the type the call is expected to return, so one that no " ..
      "parameter and no result names can never be fixed: every call of the function is `cannot_infer`",
    fix = "remove <name> from the type parameters, or use it in a parameter or a result (`x: <name>`)",
  },
  {
    code = "schema_member", rule = "dispatch only through declared types",
    why = "the handles of a `local schema` are handles of `cosmic.sqlite`, whose metatable is its `Handle` class, and the " ..
      "schema's value is `Sqlite.schema` of the DDL: a function written into the schema is reached by neither, so " ..
      "`db:f()` or `Schema.f()` would call nil",
    fix = "write a function that takes the handle (`local function <name>(db: <schema>, ...)`), or a record of them",
  },
  {
    code = "schema_unknown", rule = "every fact has one source of truth",
    why = "the checker reads the SQL sent to a handle of a schema against its DDL, so the DDL of a schema that joins " ..
      "another's is the other's DDL as its module declares it: a name that is no `local schema` of this module, nor one " ..
      "a required module's record names (`type Other = Other`), has no DDL to read",
    fix = "join the `ddl` of a `local schema` declared above it, or of one a required module exports (`module.Other.ddl`)",
  },
  {
    code = "metamethod_unknown", rule = "dispatch only through declared types",
    why = "a name that begins with two underscores is read by Lua as a metamethod of the table that holds it, and the field " ..
      "of a record or interface with such a name stands for one, so a name that is " ..
      "no metamethod's is a mistake that no call finds: Lua never reads it",
    fix = "rename <field> without the leading underscores, or write the name of the metamethod you mean: __add, __sub, " ..
      "__mul, __div, __mod, __pow, __unm, __idiv, __band, __bor, __bxor, __bnot, __shl, __shr, __concat, __len, __eq, " ..
      "__lt, __le, __index, __newindex, __call, __close, __gc, __mode, __tostring, __name, __metatable, __pairs",
  },
  {
    code = "array_part_map", rule = "records are not maps",
    why = "the array part of a record is a `{T}` read by position, and `is {K: V}` would make the record a map, which a record " ..
      "is not: its fields have types of their own and `r[k]` is legal only where `k` names them",
    fix = "write `is {T}` for an array part, or declare the record's fields and a field `{K: V}` for the keyed data",
  },
  {
    code = "store_refused", rule = "the store's own checks",
    why = "the store checks what it can tell where a type or a declaration is made, and the lowering " ..
      "foresees each; an error of this code is a mistake of the lowering",
    fix = "none in the program: report the declaration that shows it as a bug of cosmic's lowering, and write the declaration another way meanwhile",
  },
}

local codes: mut {Declared.Code} = {}
for i, r in ipairs(Declared.catalog) do
  codes[i] = r.code
end
Declared.codes = codes

--- Whether `t` is `nil` or has the nil flag.
function Declared.nilable(t: Type): boolean
  return t.tag == "nil" or ((t.tag == "union") and t.nilable)
end

--- Returns the file's module name for a declaration's `module`: `name` from `name@id`, which a declaration inside a
--- function has.
function Declared.module_of_file(module: string): string
  return (module:gsub("@.*$", ""))
end

function Declared.module_of(path: string): string
  local stem = path:gsub("%.d%.tl$", ""):gsub("%.tl$", ""):gsub("/init$", "")
  return (stem:gsub("/+", "."))
end

function Declared.parameter_names(list: {Ast.TypeParam}): {string}
  local out: mut {string} = {}
  for i, p in ipairs(list) do
    out[i] = p.name.name
  end
  return out
end

--- The variables of the binder of `count` parameters at depth 0, as the arguments of a use of
--- the declaration inside its own body.
function Declared.identity(store: Store, count: integer): {Type}
  local out: mut {Type} = {}
  for i = 1, count do
    out[i] = store:var(0, i - 1)
  end
  return out
end

function Declared.told_apart(a: Types.Alt, b: Types.Alt, present: function(Type): boolean): boolean
  for i, left in ipairs(a.items) do
    local right = b.items[i]
    if right == nil then
      break
    end
    local x, y = left.tag, right.tag
    if (x == "true" and y == "false") or (x == "false" and y == "true") then
      return true
    elseif (x == "nil" and present(right)) or (y == "nil" and present(left)) then
      return true
    end
  end
  return false
end

--- Returns whether `made` is a valid `__close` method type. Lua calls `__close` at the end of a `<close>` block and
--- drops the result. It must take the value, optionally a second `any` error argument, and return nothing. Both
--- classes and userdata records use this rule.
function Declared.close_is_callable(made: Type): boolean
  if made.tag ~= "fn" then
    return false
  end
  local alt = made.rets[1]
  local second = made.params[2]
  local arity = #made.params == 1 or (#made.params == 2 and second ~= nil and second.type.tag == "any")
  return arity and made.rest == nil and #made.rets == 1 and alt ~= nil and #alt.items == 0 and alt.tail == nil
end

--- Returns the first field of `body` with this name.
function Declared.field_named(fields: {Types.Field}, name: string): Types.Field?
  for _, f in ipairs(fields) do
    if f.name == name then
      return f
    end
  end
  return nil
end

--- Returns the fields on the table of an integer enum `decl`: its members (each a value of the enum), followed by two
--- functions. `of` returns the member an integer is, or nil if it is none, and `name` returns a member's name. No
--- member takes either name. Returns an empty list for any other kind of `decl`.
function Declared.integer_enum_table(store: Store, decl: Types.Decl): {Types.Field}
  local out: mut {Types.Field} = {}
  local body = decl.body
  if decl.kind ~= "integer_enum" or body == nil then
    return out
  end
  local member = store:named(decl, {}, false)
  for _, v in ipairs(body.values) do
    out[#out + 1] = { name = v, type = member }
  end
  out[#out + 1] = { name = "of", type = store:fn({ params = { { type = store.integer } },
    rets = { { items = { store:optional(member) } } } }), params = { "n" } }
  out[#out + 1] = { name = "name", type = store:fn({ params = { { type = member } },
    rets = { { items = { store.string } } } }), params = { "member" } }
  return out
end

--- Whether Lua code in `module` can reach the table of record `decl`. This holds for a top-level record declared in
--- `module`, or a record returned by another module (or nested in it), which `require` gives.
function Declared.reaches_table(program: Declared.Program, module: string, decl: Types.Decl): boolean
  if decl.module == module then
    return #decl.names == 1
  end
  local m = program.modules[decl.module]
  local export = if m ~= nil then m.export else nil end
  local top = if export ~= nil and export.instance ~= true then export.decl else nil end
  if top == nil or #top.names > #decl.names then
    return false
  end
  for i, n in ipairs(top.names) do
    if decl.names[i] ~= n then
      return false
    end
  end
  return true
end

--- Returns the fields that `decl` (an interface, record or class) inherits from the interfaces it lists and the ones
--- they list, omitting fields `decl` declares itself (interface agreement). Each field comes from the first interface
--- in the closure that declares it, with that interface's arguments substituted and the receiver of a function field
--- replaced by `decl`. If those interfaces declare a field differently, `interface_disagrees` reports it at the
--- declaration and the first is used. A class has no fixed function field that takes the interface first; it meets
--- each with a method ([`Relation.brought_in`]).
function Declared.inherited(store: Store, judge: Relation.Judge, decl: Types.Decl): {Types.Field}
  local out: mut {Types.Field} = {}
  local body = decl.body
  local kind = decl.kind
  if (kind ~= "interface" and kind ~= "record" and kind ~= "class") or body == nil or #body.supers == 0 then
    return out
  end
  local self_type = store:named(decl, Declared.identity(store, #body.tparams))
  if not ((self_type.tag == "named")) then
    return out
  end
  local held: mut {string: boolean} = {}
  for _, f in ipairs(body.fields) do
    held[f.name] = true
  end
  for _, m in ipairs(body.methods) do
    held[m.name] = true
  end
  for _, x in ipairs(judge:listed(self_type).types) do
    local xbody: Types.Body? = nil
    if x.tag == "named" then
      xbody = x.decl.body
    end
    if (x.tag == "named") and xbody ~= nil then
      for _, f in ipairs(xbody.fields) do
        if held[f.name] ~= true then
          local made = Relation.as_listed(store, x, f.type, self_type)
          if made ~= nil and Relation.brought_in(store, decl, f, made, self_type) then
            held[f.name] = true
            out[#out + 1] = { name = f.name, type = made, mut = f.mut, omittable = f.omittable, params = f.params }
          end
        end
      end
    end
  end
  return out
end

--- Returns the fields of a value of `decl`: those it declares, followed by those it inherits from the interfaces it
--- lists ([`Declarations.inherited`]).
function Declared.fields_of(store: Store, judge: Relation.Judge, decl: Types.Decl): {Types.Field}
  local out: mut {Types.Field} = {}
  local body = decl.body
  if body ~= nil then
    table.move(body.fields, 1, #body.fields, 1, out)
    local inherited = Declared.inherited(store, judge, decl)
    table.move(inherited, 1, #inherited, #out + 1, out)
  end
  return out
end

--- Returns the names a value of record or class `decl` may hold: its own fields, fields inherited from listed
--- interfaces, and its methods (which class values hold, not record values).
function Declared.names_held(store: Store, judge: Relation.Judge, decl: Types.Decl): {string: boolean}
  local out: mut {string: boolean} = {}
  for _, f in ipairs(Declared.fields_of(store, judge, decl)) do
    out[f.name] = true
  end
  local body = decl.body
  if body ~= nil then
    for _, m in ipairs(body.methods) do
      out[m.name] = true
    end
  end
  return out
end

--- Returns the name of the field that identifies record `r` among `records` by its presence. It is the first
--- required, fixed, non-nilable field of `r` that no other record declares, so `x.name ~= nil` identifies `r`.
--- Returns nil if `r` has no such field, or if every record has an enum-typed field that serves as a tag (which alone
--- distinguishes them).
function Declared.presence_field(store: Store, judge: Relation.Judge, records: {Named}, r: Named): string?
  local fields = Declared.fields_of(store, judge, r.decl)
  local others: mut {{string: boolean}} = {}
  local fields_of_others: mut {{Types.Field}} = {}
  for _, m in ipairs(records) do
    if m ~= r then
      others[#others + 1] = Declared.names_held(store, judge, m.decl)
      fields_of_others[#fields_of_others + 1] = Declared.fields_of(store, judge, m.decl)
    end
  end
  local function enum_typed(t?: Type): boolean
    return t ~= nil and (t.tag == "named") and t.decl.kind == "enum"
  end
  for _, f in ipairs(fields) do
    local everywhere = f.name ~= "" and enum_typed(f.type)
    for _, of_m in ipairs(fields_of_others) do
      local g = Declared.field_named(of_m, f.name)
      everywhere = everywhere and g ~= nil and enum_typed(g.type)
    end
    if everywhere then
      return nil
    end
  end
  for _, f in ipairs(fields) do
    local t = f.type
    -- A field with an empty name cannot identify a record: [`Check.Checked`]'s `tags` uses the empty name to identify
    -- the one table a value may be.
    if f.name ~= "" and f.mut ~= true and f.omittable ~= true and not Declared.nilable(t) and t.tag ~= "any" and t.tag ~= "var" and
        t.tag ~= "invalid" then
      local alone = true
      for _, held in ipairs(others) do
        alone = alone and held[f.name] ~= true
      end
      if alone then
        return f.name
      end
    end
  end
  return nil
end

return Declared
