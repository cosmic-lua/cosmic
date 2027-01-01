--- Lowers the checker's declarations and annotations into a [`lang.types`] store after [`lang.scopes`] resolves
--- names. Every type declaration in a module (record, class, interface, enum, userdata and alias) and every written
--- type (`local x: T`, parameter, return, `is` test or field) becomes a type in the store.
---
--- A [`Declarations.Program`] holds the store, the [`lang.relation`] judge and everything lowered from each module.
--- [`Declarations.Program.lower`] lowers one module: first it declares each type with its syntactic arity
--- ([`Types.Store.declare`]) so uses may precede declarations. Next it walks the tree to lower each annotation with
--- the type parameters in scope, defines each declaration's body ([`Types.Store.define`]), and runs the checks that
--- need every body. A module that imports types (`local type Stream = require("cosmic.stream")`) finds them in the
--- program. Lower the declaring module first, or give the program a `provider` that declares modules on demand
--- ([`Declarations.Program.provider`]).
---
--- **What it refuses.** Each error includes a code, location, problem and fix in the program's own names
--- ([`Declarations.catalog`] holds the rule behind each code):
---
--- - agreement: a type that lists an interface must have every field of that interface and of every interface it
---   extends. Each field must match the interface's exact type (with the receiver, the first parameter typed as the
---   interface itself, replaced by the implementing type) and be `mut` and omittable where the interface is. A type
---   inherits fields it leaves out from the interface, except a class must write a method for each function field
---   that is neither `mut` nor omittable (`interface_disagrees`). Each listed type must be an interface, and no
---   declaration may list itself directly or through another listed declaration (`super_not_interface`,
---   `super_cycle`, `listing_too_large`).
--- - tags: a union of two or more records is legal only if either each record has a shared fixed field typed by a
---   string literal or an enum with no value in two members, or each record requires a fixed, non-nil field that no
---   other member declares (`untagged_union`).
--- - dense arrays: `{T?}`, `{K: V?}` and an instance that makes one (`List<string?>` for `record List<T>` that holds
---   a `{T}`): `array_of_optional`.
--- - keys: a map's key must be `integer`, `string`, `boolean`, an enum, a record, a class, an interface or userdata.
---   It is never `number` (`float_key`), an optional or a union (`key_type`). `any` keys `{any: any}` alone (the type
---   of a table nothing is known of), and it is never `mut`. A type parameter keys a map only when bounded by `Key`
---   or an interface (`key_type`).
--- - distinct names: duplicate field or method names (apart from overloads in a declaration file) and duplicate enum
---   values (`repeated_field`, `repeated_value`). A class holds its fields, methods and functions
---   (`function C.m(...)`) in one namespace, because its method table is the metatable of its values.
--- - optional fields: a field that may be nil is never a metamethod (`optional_metamethod`).
--- - classes: a method named for a metamethod other than `__close`, `__gc`, `__tostring`, `__lt` or `__le`, or any
---   class function with a metamethod name (`class_metamethod`). `__close` takes the value, optionally an error
---   object as `any`, and returns nothing. `__gc` takes the value alone and returns nothing. `__tostring` takes the
---   value and returns a `string`. `__lt` and `__le` take the value and another value of the class and return a
---   `boolean` (`metamethod_signature`).
--- - the form of a type: wrong count of type arguments (`type_arguments`), nesting deeper than the store allows
---   (`type_too_deep`), a bound that is not an interface (`bound_not_interface`), and `thread` (`thread_type`). An
---   alias cannot reach itself (`alias_cycle`), except inside an array element or map value, where the alias is named
---   (a declaration of kind `alias`) and may be recursive (`type Json = string | {Json}`). Also refused: return lists
---   that no position of `true` and `false` distinguishes (`lists_overlap`), a type argument that neither lists nor
---   has the fields of its parameter's interface bound (`bound_not_met`), a declaration that names a type parameter
---   of an enclosing declaration (`outer_type_parameter`), a name that a module or record does not declare
---   (`member_missing`), and a method parameter with no type (`param_untyped`).
---
--- A type that fails to lower is `invalid`, which relates to everything, so a mistake is reported once where it is
--- made. The lowering never raises. A store refusal that no rule catches becomes `store_refused`, and a property test
--- checks that this never happens.
---
--- **Statics.** A module gives functions to a record, class or userdata record with `function R.m(...)`
--- ([`Declarations.Program.statics`]). Those functions are members of the declaration used as a value (a type of its
--- own, [`Types.Named`]'s `value`), not of values of the declaration.
---
--- **Declarations** are paths in the store: the module's name and the names the declaration is nested under. A
--- declaration not at the top of its module (in a function's body) is placed in module `<name>@<id>`, using its node
--- id. That keeps two declarations of the same name apart, and no other module can name it. A repeated top-level name
--- after the first is placed in such a module too.
---
--- **Aliases** create no type. A use is the type the alias names, with its arguments substituted. An alias is lowered
--- where first used, so it may be declared after its use. A use from another module needs that module to be lowered.
---
--- **Checks** that read the bodies of other declarations (agreement, tags, instances) wait until every declaration
--- they read is defined. A module whose imports cycle is checked once the last of them is lowered.
local Ast = require("lang.ast")
local Generics = require("lang.generics")
local Lexer = require("lang.lexer")
local Relation = require("lang.relation")
local Scopes = require("lang.scopes")
local Types = require("lang.types")

local type Type = Types.Type
local type Named = Types.Named
local type Store = Types.Store
local type Decl = Types.Decl

local record Declarations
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

  --- Returns a program for `store` (or a new store) that knows the language's own modules listed in `library`.
  new: function(store?: Store, library?: {string: boolean}): Program
  --- Returns a program that knows what `base` lowered, in a store layered on `base`'s ([`Types.layer`]). What the new
  --- program lowers is its own, and `base` is not written again. `base` has no checks waiting and lowers nothing more
  --- once a program is layered on it.
  layer: function(base: Program): Program

  --- Removes `modules` from `program` as if they had never been declared. This drops their declarations, aliases,
  --- checks waiting for them, what the program derived from them, and store types that name their declarations.
  --- Returns false and changes nothing if one of `modules` declares a global, which a module that does not require it
  --- may name. The caller must also include every module that requires one of `modules`, directly or through others
  --- ([`Declarations.Program.lower`] then takes them again). A type in a remaining module that names a forgotten
  --- declaration is dead, and the store refuses it.
  forget: function(program: Program, modules: {string}): boolean

  --- Returns the module name for `path`: strips `.tl`, `.d.tl` or a trailing `/init`, and replaces slashes with dots.
  module_of: function(path: string): string
  --- Returns the file's module name for a declaration's `module`: `name` from `name@id`.
  module_of_file: function(module: string): string

  --- Returns the names of the type parameters in `list`.
  parameter_names: function(list: {Ast.TypeParam}): {string}
  --- Returns whether `a` and `b` can be told apart at some position. That holds when one has `true` and the other
  --- `false`, or when one has `nil` and the other has a value that is never nil according to `present`.
  told_apart: function(a: Types.Alt, b: Types.Alt, present: function(Type): boolean): boolean

  --- Returns the fields `decl` inherits from the interfaces it lists: those `decl` does not declare
  --- ([`Declarations.inherited`]).
  inherited: function(store: Store, judge: Relation.Judge, decl: Types.Decl): {Types.Field}

  --- Returns the fields of a value of `decl`, including its own and those inherited from the interfaces it lists
  --- ([`Declarations.fields_of`]).
  fields_of: function(store: Store, judge: Relation.Judge, decl: Types.Decl): {Types.Field}

  --- Returns the fields that an integer enum's table holds ([`Declarations.integer_enum_table`]).
  integer_enum_table: function(store: Store, decl: Types.Decl): {Types.Field}

  --- Returns the names a value of the record or class `decl` may hold: its own fields, fields from the interfaces it
  --- lists, and its methods.
  names_held: function(store: Store, judge: Relation.Judge, decl: Types.Decl): {string: boolean}

  --- Returns the field whose presence tells `r` apart from the other records in `records`, or nil.
  presence_field: function(store: Store, judge: Relation.Judge, records: {Named}, r: Named): string?

  --- Returns whether `made`, the type of a `__close` method, matches what Lua calls at the end of a `<close>` local's
  --- block. It must be a function that takes the value (and may take the error object Lua passes, declared `any`) and
  --- returns nothing.
  close_is_callable: function(made: Type): boolean

  --- Every [`Code`], in the order the enum lists them: the codes of `catalog`.
  codes: {Code}

  --- The rule behind each code, in the order the enum lists them.
  catalog: {Row}
end

Declarations.catalog = {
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

local codes: mut {Declarations.Code} = {}
for i, r in ipairs(Declarations.catalog) do
  codes[i] = r.code
end
Declarations.codes = codes

-- Helpers -----------------------------------------------------------------------------

local base_of <const> = Ast.base

local function quoted(name: string): string
  return "`" .. name .. "`"
end

--- Whether `t` is `nil` or has the nil flag.
local function nilable(t: Type): boolean
  return t.tag == "nil" or ((t.tag == "union") and t.nilable)
end

local MAX_DEPTH <const> = Types.max_depth

--- How deeply alias lowering nests before it is called too deep.
local MAX_ALIAS_NESTING <const> = 200

local PRIMITIVES <const>: {string: Types.Atom_tag} = {
  integer = "integer", number = "number", string = "string", boolean = "boolean", any = "any", never = "never",
  Ordered = "Ordered", Numeric = "Numeric", Key = "Key", Some = "Some",
}

local DECL_KINDS <const>: {string: Types.DeclKind} = {
  Record = "record", Interface = "interface", Class = "class", Enum = "enum",
}

local KIND_WORDS <const>: {Types.DeclKind: string} = {
  record = "record", class = "class", interface = "interface", enum = "enum", integer_enum = "integer enum",
  userdata = "userdata record",
}

--- The key of a declaration in the program's tables.
local function entry_key(module: string, names: {string}): string
  return module .. "\0" .. table.concat(names, ".")
end

--- Returns the file's module name for a declaration's `module`: `name` from `name@id`, which a declaration inside a
--- function has.
function Declarations.module_of_file(module: string): string
  return (module:gsub("@.*$", ""))
end

function Declarations.module_of(path: string): string
  local stem = path:gsub("%.d%.tl$", ""):gsub("%.tl$", ""):gsub("/init$", "")
  return (stem:gsub("/+", "."))
end

function Declarations.parameter_names(list: {Ast.TypeParam}): {string}
  local out: mut {string} = {}
  for i, p in ipairs(list) do
    out[i] = p.name.name
  end
  return out
end

-- The state of one run -------------------------------------------------------------------

--- The type parameters in scope at one point: one binder, or the start of a declaration.
local record Frame
  --- Whether a declaration's body starts here: a variable of a binder outside it cannot be named.
  barrier: boolean
  count: integer
  --- The index from 0 of each type parameter, by the id of its binding.
  ids: {integer: integer}
  names: {string}
  --- The bound of each type parameter that has one, by its index from 0, once it is lowered.
  bounds: mut {integer: Type}
end

--- A declaration whose body is being gathered.
local record Build
  node: Ast.Node
  decl: Decl
  self_type: Type
  tparams: mut {Types.DeclParam}
  supers: mut {Type}
  fields: mut {Types.Field}
  methods: mut {Types.Method}
  mut array?: Type
  mut array_mut?: boolean
  --- The DDL of a class of `local schema`.
  mut schema?: string
  --- The node that first gave each name, and whether every one that gave it may be repeated as an
  --- overload of a declaration file.
  first_of: mut {string: Ast.Node}
  overloads: mut {string: boolean}
end

--- A union written in the module, to check once every record it holds is defined.
local record UnionSite
  node: Ast.Node
  type: Types.Union
  names: {{string}}
end

--- A use of a declaration or alias with type arguments.
local record Use
  node: Ast.Node
  decl?: Decl
  alias?: AliasInfo
  args: {Type}
  names: {{string}}
  --- The bound of each argument that is a type parameter of the code around, by the argument's index from 1.
  held: {integer: Type}
end

local type AliasInfo = Declarations.AliasInfo
local type Entry = Declarations.Entry
local type Requires = Declarations.Requires
local type Error = Declarations.Error
local type Program = Declarations.Program
local type Module = Declarations.Module

--- What one `lower` or `declare` holds.
local record Ctx
  program: Program
  store: Store
  input: Declarations.Input
  module: string
  filename: string
  tokens: Lexer.Tokens
  scoped: Scopes.Scoped
  decl_file: boolean
  info: Module
  mut frames: mut {Frame}
  --- The entry of each declaration node, and of each binding that names one.
  entry_of: mut {integer: Entry}
  by_binding: mut {integer: Entry}
  types: mut {integer: Type}
  decls: mut {integer: Decl}
  aliases: mut {integer: Type}
  errors: mut {Error}
  unions: mut {UnionSite}
  uses: mut {Use}
  tainted: mut {integer: boolean}
  mut alias_depth: integer
  --- How many arrays and maps the type being lowered is inside.
  mut collections: integer
  mut kids: mut {integer: Ast.Node}
  lowering: boolean
  --- The checks that wait for every declaration of the module to be defined.
  mut checks: mut {function(): boolean}
  --- The bound of each type parameter that has one, and the parameters whose bound was refused, by the id of the
  --- binding.
  bounds: mut {integer: Type}
  unbounded: mut {integer: boolean}
  --- The `function R.m` statements of the module's top level, by the declaration `R` names, and the ids of
  --- those whose signature was lowered with the declaration.
  statics: mut {Decl: mut {Ast.Function}}
  static_done: mut {integer: boolean}
  --- The binding of the module that a record extends, by the id of the record's node.
  extended: mut {integer: integer}
  --- The fields that a record takes in from the module it extends, and that the module's table has.
  taken: mut {Decl: {string: boolean}}
end

--- The steps that others call before they are written.
local record Lower
end

-- Errors ---------------------------------------------------------------------------------

--- Reports an error placed on the tokens `first` to `last`.
local function report(ctx: Ctx, code: Declarations.Code, first: integer, last: integer, msg: string, fix: string,
                      shown?: {string}, other?: Scopes.Place)
  local at = Lexer.span(ctx.tokens, first, last)
  table.insert(ctx.errors, {
    filename = ctx.filename, code = code, msg = msg, fix = fix, y = at.y, x = at.x, offset = at.offset, length = at.length,
    other = other, types = shown or {},
  })
end

local function report_at(ctx: Ctx, code: Declarations.Code, node: Ast.Node, msg: string, fix: string,
                         shown?: {string}, other?: Scopes.Place)
  local b = base_of(node)
  report(ctx, code, b.first, b.last, msg, fix, shown, other)
end

local function place_of(ctx: Ctx, node: Ast.Node): Scopes.Place
  return Lexer.place(ctx.tokens, base_of(node).first)
end

-- Binders -------------------------------------------------------------------------------

--- The names of the type parameters of the binders in `frames`, outermost first, for [`Types.display`].
local function binder_names(frames: {Frame}): {{string}}
  local out: mut {{string}} = {}
  for _, f in ipairs(frames) do
    if f.count > 0 then
      out[#out + 1] = f.names
    end
  end
  return out
end

local function show(ctx: Ctx, t: Type): string
  return Types.display(t, binder_names(ctx.frames))
end

local function push_frame(ctx: Ctx, barrier: boolean, params: {Ast.TypeParam})
  local ids: mut {integer: integer} = {}
  -- A signature may be lowered before the body, each in a frame of its own: the body's takes the bounds the signature gave.
  local bounds: mut {integer: Type} = {}
  for i, p in ipairs(params) do
    ids[p.name.id] = i - 1
    local known = ctx.bounds[p.name.id]
    if known ~= nil then
      bounds[i - 1] = known
    end
  end
  table.insert(ctx.frames, {
    barrier = barrier, count = #params, ids = ids, names = Declarations.parameter_names(params), bounds = bounds,
  })
end

local function pop_frame(ctx: Ctx)
  ctx.frames[#ctx.frames] = nil
end

--- Returns the type variable for the type parameter bound at `id`, and whether it is out of reach because its binder
--- is outside the declaration being lowered.
local function parameter_type(ctx: Ctx, id: integer): Type?, boolean
  local depth = 0
  local blocked = false
  for i = #ctx.frames, 1, -1 do
    local f = ctx.frames[i]
    assert(f, "`i` runs over the indexes of `ctx.frames`")
    local index = f.ids[id]
    if index ~= nil then
      if blocked then
        return nil, true
      end
      return ctx.store:var(depth, index), false
    end
    if f.count > 0 then
      depth = depth + 1
    end
    if f.barrier then
      blocked = true
    end
  end
  return nil, false
end

--- Returns the binder in `ctx.frames` that owns type variable `v`, or nil if none does.
local function frame_of(ctx: Ctx, v: Types.Var): Frame?
  local depth = 0
  for i = #ctx.frames, 1, -1 do
    local f = ctx.frames[i]
    assert(f, "`i` runs over the indexes of `ctx.frames`")
    if f.count > 0 then
      if depth == v.depth then
        return f
      end
      depth = depth + 1
    end
  end
  return nil
end

--- The bound of the type variable `v` of a binder in `ctx.frames`, or nil where it has none.
local function variable_bound(ctx: Ctx, v: Types.Var): Type?
  local f = frame_of(ctx, v)
  return if f ~= nil then f.bounds[v.index] else nil end
end

--- Whether the bound of the type variable `v` of a binder in `ctx.frames` was refused.
local function bound_refused(ctx: Ctx, v: Types.Var): boolean
  local f = frame_of(ctx, v)
  if f ~= nil then
    for id, index in pairs(f.ids) do
      if index == v.index then
        return ctx.unbounded[id] == true
      end
    end
  end
  return false
end

--- The bound of each of `args` that is a type variable of a binder in `ctx.frames`, by its index from 1.
local function held_bounds(ctx: Ctx, args: {Type}): {integer: Type}
  local out: mut {integer: Type} = {}
  for i, a in ipairs(args) do
    local bound = if (a.tag == "var") then variable_bound(ctx, a) else nil end
    if bound ~= nil then
      out[i] = bound
    end
  end
  return out
end

--- The variables of the binder of `count` parameters at depth 0, as the arguments of a use of
--- the declaration inside its own body.
local function identity(store: Store, count: integer): {Type}
  local out: mut {Type} = {}
  for i = 1, count do
    out[i] = store:var(0, i - 1)
  end
  return out
end

-- The shape of a type ------------------------------------------------------------------

--- The tallest of `list`.
local function tallest(list: {Type}): integer
  local h = 0
  for _, t in ipairs(list) do
    if t.height > h then
      h = t.height
    end
  end
  return h
end

--- Whether `t` mentions `invalid`, which stands for a mistake already reported.
local function tainted(ctx: Ctx, t: Type): boolean
  local held = ctx.tainted[t.id]
  if held ~= nil then
    return held
  end
  local found = t.tag == "invalid"
  if not found then
    for _, part in ipairs(Types.parts(t)) do
      if tainted(ctx, part) then
        found = true
        break
      end
    end
  end
  ctx.tainted[t.id] = found
  return found
end

--- Runs `build`, which makes a type, and returns `invalid` and an error for the refusal of a store:
--- a type that nests too deep, or another.
local function attempt(ctx: Ctx, node: Ast.Node, build: function(): Type): Type
  local box: mut {Type} = {}
  local ok, why = pcall(function()
    box[1] = build()
  end)
  if ok then
    local built = box[1]
    assert(built, "`build` returned a type, since it did not raise")
    return built
  end
  local text = tostring(why)
  if text:find("nested deeper than", 1, true) ~= nil then
    report_at(ctx, "type_too_deep", node, "this type nests more than " .. tostring(MAX_DEPTH) .. " types deep, through the aliases it names",
      "name a part of it with a record or an interface, which a type does not unfold")
  else
    report_at(ctx, "store_refused", node, "the type store refused this type: " .. text, "report the program")
  end
  return ctx.store.invalid
end

--- Returns nil if `k` can key a map, or the code that refuses it. Checks a type variable using its `bound`, which
--- must be `Key` or an interface to key a map.
local function key_refusal(k: Type, bound?: Type): Declarations.Code?
  if k.tag == "invalid" or Types.keys_a_map(k) then
    return nil
  elseif (k.tag == "var") then
    return if bound ~= nil and (bound.tag == "Key" or bound.tag == "named") then nil else "key_type" end
  elseif k.tag == "number" then
    return "float_key"
  end
  return "key_type"
end

--- What a key is, for a message.
local function key_word(k: Type, names: {{string}}): string
  if (k.tag == "union") and k.nilable then
    return "an optional"
  elseif (k.tag == "union") then
    return "a union"
  elseif (k.tag == "array") or (k.tag == "map") then
    return "a collection, which has no identity the language can name"
  elseif (k.tag == "fn") then
    return "a function"
  elseif (k.tag == "var") then
    return "the type parameter " .. quoted(Types.display(k, names)) .. ", which `Key` does not bound"
  end
  return quoted(Types.display(k, names))
end

--- The count of type arguments of a use, said as the declaration takes them.
local function argument_count(n: integer): string
  return if n == 1 then "1 type argument" else tostring(n) .. " type arguments" end
end

-- Names ---------------------------------------------------------------------------------

--- The type parameters of an entry's declaration or alias, as `<A, B>`, or "" for none.
local function parameter_list(e: Entry, count: integer): string
  if count == 0 then
    return ""
  end
  local names: mut {string} = {}
  local decl = e.decl
  local body = if decl ~= nil then decl.body else nil end
  local alias = e.alias
  for i = 1, count do
    local held = (if body ~= nil then body.tparams[i] else nil end) or (if alias ~= nil then alias.tparams[i] else nil end)
    names[#names + 1] = if held ~= nil then held.name elseif count == 1 then "T" else "T" .. tostring(i) end
  end
  return "<" .. table.concat(names, ", ") .. ">"
end

local function dotted(e: Entry): string
  return table.concat(e.names, ".")
end

local function rest_of(path: {string}): {string}
  local out: mut {string} = {}
  for i = 2, #path do
    out[#out + 1] = path[i]
  end
  return out
end

--- What to write for a type the library no longer declares, by `<module> <name>`.
local MOVED_TYPES <const>: {string:string} = {
  ["cosmic.http Body"] = "write `Http.Reply`",
}

--- Returns the entry that `rest` names under `base`. Reports the module or record that does not declare it.
local function follow(ctx: Ctx, t: Ast.TypeName, base: Entry, rest: {string}): Entry?
  if #rest == 0 then
    return base
  end
  local names: mut {string} = {}
  for i, n in ipairs(base.names) do
    names[i] = n
  end
  for _, n in ipairs(rest) do
    names[#names + 1] = n
  end
  local found = ctx.program.entries[entry_key(base.module, names)]
  if found == nil then
    local what = table.concat(rest, ".")
    local owner = dotted(base)
    local owner_decl = base.decl
    local body = if owner_decl ~= nil then owner_decl.body else nil end
    local field = false
    if body ~= nil and #rest == 1 then
      for _, f in ipairs(body.fields) do
        field = field or f.name == what
      end
    end
    local fix = if field then "write `type " .. what .. " = ...` inside " .. quoted(owner) .. ": a field is not a type" else
      "declare " .. quoted(what) .. " inside " .. quoted(owner) .. ", or name a type it does declare" end
    report_at(ctx, "member_missing", t, quoted(owner) .. " declares no type " .. quoted(what) ..
        (if field then ", only a field of that name" else "" end), MOVED_TYPES[base.module .. " " .. what] or fix)
  end
  return found
end

--- Returns `module` from the program, asking the provider if needed.
local function known_module(ctx: Ctx, module: string): Module?
  local program = ctx.program
  local info = program.modules[module]
  if info == nil then
    local provider = program.provider
    if provider ~= nil and provider(module) then
      info = program.modules[module]
    end
  end
  return info
end

--- Returns the entry that `t` refers to: a declaration of this module, an imported module, or a declared global.
--- Returns nil with an error if the module or record has no such type. Returns nil with no error if the scope builder
--- already reported that the name is not a type.
local function resolve_entry(ctx: Ctx, t: Ast.TypeName): Entry?
  local path = t.path
  local head = path[1]
  local rest = rest_of(path)
  local vid = ctx.scoped.resolved[t.id]
  if vid ~= nil then
    local v = ctx.scoped.vars[vid]
    if v == nil then
      return nil
    end
    local base = ctx.by_binding[v.id]
    if base ~= nil then
      return follow(ctx, t, base, rest)
    end
    if v.module ~= "" then
      local info = known_module(ctx, v.module)
      if info == nil then
        assert(head, "the scope builder resolves a type name by its first name, so one it resolved has one")
        report_at(ctx, "member_missing", t, "the module " .. quoted(v.module) .. " that " .. quoted(head) ..
            " imports is not known to the checker",
          "import a module of the project: its declarations are what a type of it names")
        return nil
      end
      local export = info.export
      if export == nil then
        report_at(ctx, "member_missing", t, "the module " .. quoted(v.module) .. " returns no declaration, so " ..
            quoted(table.concat(path, ".")) .. " names no type",
          "return a record, class, interface or enum from " .. quoted(v.module) .. " (`return Name`), or import a module that does")
        return nil
      end
      return follow(ctx, t, export, rest)
    end
    return nil
  end
  if head == nil then
    return nil
  end
  local declared = ctx.program.globals[head]
  if declared ~= nil then
    return follow(ctx, t, declared, rest)
  end
  if ctx.scoped.globals[head] ~= nil then
    report_at(ctx, "member_missing", t, "no declaration file declares the type " .. quoted(head),
      "declare " .. quoted(head) .. " with `global` in a declaration file")
  end
  return nil
end

-- Aliases -----------------------------------------------------------------------------------

--- Lowers `alias`, using only its own type parameters as the binder.
local function lower_alias(ctx: Ctx, alias: AliasInfo, node: Ast.TypeAlias)
  alias.state = "lowering"
  alias.collections = ctx.collections
  local saved = ctx.frames
  ctx.frames = {}
  push_frame(ctx, true, node.typeparams)
  ctx.alias_depth = ctx.alias_depth + 1
  local params: mut {Types.DeclParam} = {}
  for i, p in ipairs(node.typeparams) do
    params[i] = { name = p.name.name, bound = Lower.lower_bound(ctx, p) }
  end
  local body: Type
  if ctx.alias_depth > MAX_ALIAS_NESTING then
    report_at(ctx, "type_too_deep", node, "the alias " .. quoted(alias.name) .. " names a chain of more than " ..
        tostring(MAX_ALIAS_NESTING) .. " aliases", "name a part of the chain with a record, which a type does not unfold")
    body = ctx.store.invalid
  else
    body = Lower.lower_type(ctx, node.type)
  end
  ctx.alias_depth = ctx.alias_depth - 1
  ctx.frames = saved
  local named = alias.decl
  if named ~= nil then
    -- A use inside the body, in an array or a map, needed a name. The alias becomes that declaration with the lowered
    -- body.
    local store = ctx.store
    if nilable(body) then
      report_at(ctx, "alias_cycle", node.type, "the alias " .. quoted(alias.name) .. " names itself and may be nil, " ..
          "which a name that is no optional type cannot",
        "write " .. quoted(alias.name) .. "? where nil is wanted, and leave nil out of the alias")
      body = store.invalid
    end
    local whole, name = body, named
    body = attempt(ctx, node, function(): Type
      store:define(name, { tparams = {}, supers = {}, fields = {}, methods = {}, values = {}, alias = whole })
      return store:named(name, {})
    end)
    if name.body == nil then
      store:define(name, { tparams = {}, supers = {}, fields = {}, methods = {}, values = {}, alias = store.invalid })
    end
  end
  alias.type = body
  alias.tparams = params
  alias.state = "done"
  ctx.aliases[node.id] = body
end

--- Lowers the body of `alias` in its declaring module if that module is being lowered. Leaves any other state as it
--- is.
local function ensure_alias(ctx: Ctx, alias: AliasInfo)
  local lower = alias.lower
  if lower ~= nil then
    -- Dropped first: it holds the syntax of the module.
    alias.lower = nil
    lower(ctx.alias_depth, ctx.collections)
  end
end

-- Uses ---------------------------------------------------------------------------------------

--- The `T` of a declaration that [`lower_name`] found, with its arguments lowered.
local function lower_arguments(ctx: Ctx, t: Ast.TypeName): {Type}
  local args: mut {Type} = {}
  for i, a in ipairs(t.args) do
    args[i] = Lower.lower_type(ctx, a)
  end
  return args
end

local function wrong_count(ctx: Ctx, t: Ast.TypeName, e: Entry, expected: integer)
  local name = quoted(table.concat(t.path, "."))
  local given = #t.args
  local fix: string
  if expected == 0 then
    fix = "remove the type arguments: " .. name .. " takes none"
  else
    fix = "write " .. quoted(table.concat(t.path, ".") .. parameter_list(e, expected)) .. ", with a type for each parameter"
  end
  report_at(ctx, "type_arguments", t, name .. " takes " .. (if expected == 0 then "no type arguments" else argument_count(expected) end) ..
      ", not " .. tostring(given), fix)
end

--- Returns the type for `t`, using its resolved entry `e` and its type arguments.
local function use_entry(ctx: Ctx, t: Ast.TypeName, e: Entry): Type
  local store = ctx.store
  local decl = e.decl
  if decl ~= nil then
    local arity = decl.arity
    if arity ~= nil and arity ~= #t.args then
      wrong_count(ctx, t, e, arity)
      return store.invalid
    end
    local args = lower_arguments(ctx, t)
    local made: Type
    if tallest(args) >= MAX_DEPTH - 1 then
      made = attempt(ctx, t, function(): Type
        return store:named(decl, args)
      end)
    else
      made = store:named(decl, args)
    end
    if #args > 0 and made.tag ~= "invalid" then
      table.insert(ctx.uses, {
        node = t, decl = decl, args = args, names = binder_names(ctx.frames), held = held_bounds(ctx, args),
      })
    end
    return made
  end
  local alias = e.alias
  if alias == nil then
    return store.invalid
  end
  ensure_alias(ctx, alias)
  local state = alias.state
  if state == "lowering" then
    if alias.count == 0 and ctx.collections > (alias.collections or 0) then
      -- The use is in an array or a map of the alias's own body (`type Json = string | {Json}`): the alias
      -- is named, so that a type does not have to hold itself.
      local named = alias.decl or store:declare("alias", alias.module, alias.names, 0)
      alias.decl = named
      return store:named(named, {})
    end
    report_at(ctx, "alias_cycle", t, "the alias " .. quoted(alias.name) .. " names itself, with no declaration between",
      "declare a record for the part of " .. quoted(alias.name) .. " that reaches itself: a record is a name, not an expansion" ..
        (if alias.count == 0 then ", or reach it through the elements of an array or the values of a map" else "" end))
    return store.invalid
  elseif state ~= "done" then
    report_at(ctx, "member_missing", t, "the alias " .. quoted(alias.name) .. " of the module " .. quoted(alias.module) ..
        " is not lowered yet, so it names no type here",
      "lower " .. quoted(alias.module) .. " before this module, or declare " .. quoted(alias.name) .. " as a record")
    return store.invalid
  end
  local body = alias.type
  if body == nil then
    return store.invalid
  end
  if alias.count ~= #t.args then
    wrong_count(ctx, t, e, alias.count)
    return store.invalid
  end
  if alias.count == 0 then
    return body
  end
  local args = lower_arguments(ctx, t)
  local made = Relation.instantiate(store, body, args)
  if made == nil then
    report_at(ctx, "type_too_deep", t, quoted(table.concat(t.path, ".")) .. " with these arguments nests more than " ..
        tostring(MAX_DEPTH) .. " types deep", "name a part of the arguments with a record, which a type does not unfold")
    return store.invalid
  end
  table.insert(ctx.uses, {
    node = t, alias = alias, args = args, names = binder_names(ctx.frames), held = held_bounds(ctx, args),
  })
  return made
end

--- Returns the type that `t` names.
local function lower_name(ctx: Ctx, t: Ast.TypeName): Type
  local store = ctx.store
  local path = t.path
  local head = path[1]
  if head == nil then
    return store.invalid
  end
  local primitive = if #path == 1 then PRIMITIVES[head] else nil end
  -- A declaration in scope takes the name of a bound.
  if primitive ~= nil and Scopes.bounds[head] == true and ctx.scoped.resolved[t.id] ~= nil then
    primitive = nil
  end
  if primitive ~= nil then
    if #t.args > 0 then
      report_at(ctx, "type_arguments", t, quoted(head) .. " takes no type arguments, not " .. tostring(#t.args),
        "remove the type arguments: " .. quoted(head) .. " is a primitive type")
      return store.invalid
    end
    if Types.builtin_bound(store:atom(primitive)) then
      report_at(ctx, "bound_as_type", t, quoted(head) .. " is a bound of a type parameter, which no value has as its type",
        "bound a type parameter by it (`<T is " .. head .. ">`) and declare the value `T`" ..
          (if head == "Numeric" then ", or declare it `number`" else "" end))
      return store.invalid
    end
    return store:atom(primitive)
  end
  -- Named here for the fix alone: Lua's name for the type, which a program may well write.
  if #path == 1 and head == "thread" then
    report_at(ctx, "thread_type", t, "`thread` is no type: a coroutine is a `Coroutine`",
      "write `Coroutine`")
    return store.invalid
  end
  local vid = ctx.scoped.resolved[t.id]
  local v = if vid ~= nil then ctx.scoped.vars[vid] else nil end
  if v ~= nil and v.kind == "typeparam" then
    if #path > 1 or #t.args > 0 then
      report_at(ctx, "type_arguments", t, "the type parameter " .. quoted(head) .. " takes no type arguments and has no members",
        "write " .. quoted(head) .. " alone")
      return store.invalid
    end
    local var, blocked = parameter_type(ctx, v.id)
    if blocked then
      report_at(ctx, "outer_type_parameter", t, quoted(head) .. " is a type parameter of the code around this declaration, " ..
          "which a declaration cannot name",
        "give the declaration a type parameter of its own and pass " .. quoted(head) .. " to it")
      return store.invalid
    end
    if var == nil then
      -- The binder is not among the frames: an alias is lowered on its own, with its own parameters only.
      report_at(ctx, "outer_type_parameter", t, quoted(head) .. " is a type parameter of the code around this declaration, " ..
          "which a declaration cannot name",
        "give the declaration a type parameter of its own and pass " .. quoted(head) .. " to it")
      return store.invalid
    end
    return var
  end
  local e = resolve_entry(ctx, t)
  if e == nil then
    return store.invalid
  end
  return use_entry(ctx, t, e)
end

--- Returns the bound of `p` (an interface with no arguments or a built-in bound), or nil if it has none.
function Lower.lower_bound(ctx: Ctx, p: Ast.TypeParam): Type?
  local written = p.bound
  if written == nil then
    return nil
  end
  -- `Ordered`, `Numeric`, `Key` and `Some` are bounds only where written as the bound itself: through an alias they would be
  -- lowered as a type, and refused there.
  local head = written.path[1]
  local builtin: Type? = nil
  if #written.path == 1 and head ~= nil then
    local primitive = PRIMITIVES[head]
    if primitive ~= nil and Types.builtin_bound(ctx.store:atom(primitive)) then
      builtin = ctx.store:atom(primitive)
    end
  end
  local taken = ctx.scoped.resolved[written.id]
  local t = if builtin ~= nil and taken == nil then builtin else lower_name(ctx, written) end
  ctx.types[written.id] = t
  if not Types.builtin_bound(t) and not (t.tag == "named" and t.decl.kind == "interface" and #t.args == 0) then
    ctx.unbounded[p.name.id] = true
    local hides = if builtin ~= nil and taken ~= nil then ctx.scoped.vars[taken] else nil end
    if t.tag ~= "invalid" then
      local by, why, instead = quoted(show(ctx, t)), "", ""
      if hides ~= nil then
        by = "the " .. quoted(hides.name) .. " declared on line " .. tostring(Lexer.y(ctx.input.chunk.tokens, hides.declared))
        why = " and hides the built-in bound " .. quoted(hides.name)
        instead = "rename that " .. quoted(hides.name) .. " to bound " .. quoted(p.name.name) .. " by the built-in bound, or "
      end
      report_at(ctx, "bound_not_interface", written, quoted(p.name.name) .. " is bounded by " .. by ..
          ", which is not an interface used with no type arguments" .. why,
        instead .. "bound " .. quoted(p.name.name) .. " by an interface that takes no type parameters, or write no bound")
    end
    return nil
  end
  ctx.bounds[p.name.id] = t
  for i = #ctx.frames, 1, -1 do
    local f = assert(ctx.frames[i], "`i` runs over the indexes of `ctx.frames`")
    local index = f.ids[p.name.id]
    if index ~= nil then
      f.bounds[index] = t
      break
    end
  end
  return t
end

-- Types -------------------------------------------------------------------------------------

function Declarations.told_apart(a: Types.Alt, b: Types.Alt, present: function(Type): boolean): boolean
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

--- Returns the first unbounded type parameter in one list's first value when the other list's first value is `nil`.
--- Adding a `Some` bound to that parameter would tell the two lists apart.
local function unbounded_at_head(a: Types.Alt, b: Types.Alt, bounded: function(Types.Var): boolean): Types.Var?
  local left, right = a.items[1], b.items[1]
  if left == nil or right == nil then
    return nil
  end
  local held = if right.tag == "nil" then left elseif left.tag == "nil" then right else nil end
  if held == nil then
    return nil
  end
  local whole = Types.unfold(held)
  if (whole.tag == "var") then
    return if bounded(whole) then nil else whole end
  elseif (whole.tag == "union") then
    for _, m in ipairs(whole.members) do
      local inner = Types.unfold(m)
      if (inner.tag == "var") and not bounded(inner) then
        return inner
      end
    end
  end
  return nil
end

--- Formats the return list `each` for display.
local function spell_alt(ctx: Ctx, each: Types.Alt): string
  local items: mut {string} = {}
  for k, t in ipairs(each.items) do
    items[k] = show(ctx, t)
  end
  local tail = each.tail
  if tail ~= nil then
    items[#items + 1] = show(ctx, tail) .. "..."
  end
  return "(" .. table.concat(items, ", ") .. ")"
end

--- The alternatives of a return list.
local function lower_rets(ctx: Ctx, rets: Ast.Rets): {Types.Alt}
  local alts: mut {Types.Alt} = {}
  for l, list in ipairs(rets.lists) do
    local items: mut {Type} = {}
    local tail: Type? = nil
    local variadic = rets.variadic[l] == true
    for i, item in ipairs(list) do
      if variadic and i == #list then
        tail = Lower.lower_type(ctx, item)
      else
        local lowered = Lower.lower_type(ctx, item)
        items[#items + 1] = lowered
      end
    end
    alts[#alts + 1] = { items = items, tail = tail }
  end
  -- A type parameter with a bound is never nil: no bound holds `nil`.
  local function bounded(v: Types.Var): boolean
    return variable_bound(ctx, v) ~= nil
  end
  local function present(t: Type): boolean
    return Types.present_where(t, bounded)
  end
  for i, first in ipairs(alts) do
    for j, second in ipairs(alts) do
      if j > i and not Declarations.told_apart(first, second, present) then
        local one, other = spell_alt(ctx, first), spell_alt(ctx, second)
        local open = unbounded_at_head(first, second, bounded)
        report_at(ctx, "lists_overlap", rets, "the return lists " .. quoted(one) .. " and " .. quoted(other) ..
            " are told apart by no position that is `true` in one and `false` in the other, or `nil` in one and " ..
            "never nil in the other",
          "make one position `true` in one list and `false` in the other (`(true, R) | (false, E)`), or `nil` in one and " ..
            "a value that is never nil in the other (`(R) | (nil, E)`), so that a test can tell which list a " ..
            "call answered" .. (if open ~= nil then "; a type parameter may be nil: bound it by `Some` where it is " ..
                "declared (`<" .. show(ctx, open) .. " is Some>`) to say it never is" else "" end), { one, other })
        break
      end
    end
  end
  return alts
end

--- Keeps the names `typeparams` gives the generic function type `made`, for display.
local function name_parameters(ctx: Ctx, typeparams: {Ast.TypeParam}, made: Type)
  if #typeparams == 0 or not ((made.tag == "fn")) then
    return
  end
  local held = ctx.info.fn_names or {}
  ctx.info.fn_names = held
  local names: mut {string} = {}
  for i, p in ipairs(typeparams) do
    names[i] = p.name.name
  end
  if held[made.id] == nil then
    local named = ctx.info.fn_named or {}
    ctx.info.fn_named = named
    named[#named + 1] = made
  end
  held[made.id] = Types.kept_names(held[made.id], names)
end

--- Reports the type parameters in `typeparams` that `made` does not use. Does nothing if errors were reported since
--- `before`, leaving the signature to that error.
local function unused_parameters(ctx: Ctx, typeparams: {Ast.TypeParam}, made: Type, before: integer)
  if #typeparams == 0 or not ((made.tag == "fn")) or #ctx.errors > before then
    return
  end
  for _, index in ipairs(Generics.unused(made)) do
    local p = typeparams[index]
    if p ~= nil then
      local name = p.name.name
      report_at(ctx, "unused_type_parameter", p.name, "the type parameter " .. quoted(name) .. " is named by no parameter " ..
          "and no result, so no call can fix it",
        "remove " .. quoted(name) .. " from the type parameters, or use it in a parameter or a result (`x: " .. name .. "`)")
    end
  end
end

--- The type parameters `params` of a function, each with its bound.
local function lower_bounds(ctx: Ctx, params: {Ast.TypeParam}): {Types.TParam}
  local out: mut {Types.TParam} = {}
  for i, p in ipairs(params) do
    out[i] = { bound = Lower.lower_bound(ctx, p) }
  end
  return out
end

--- A function type written `function<T>(a: A, ...: R): X`.
local function lower_function(ctx: Ctx, t: Ast.TypeFunction): Type
  local before = #ctx.errors
  push_frame(ctx, false, t.typeparams)
  local tparams = lower_bounds(ctx, t.typeparams)
  local params: mut {Types.Param} = {}
  local rest: Type?
  for _, p in ipairs(t.params) do
    local lowered = Lower.lower_type(ctx, p.type)
    if p.variadic then
      rest = lowered
    else
      params[#params + 1] = { type = lowered, omittable = p.optional }
    end
  end
  local alts: {Types.Alt}?
  local declared = t.rets
  if declared ~= nil then
    alts = lower_rets(ctx, declared)
  end
  pop_frame(ctx)
  local store = ctx.store
  local made = attempt(ctx, t, function(): Type
    return store:fn({ tparams = tparams, params = params, rest = rest, rets = alts })
  end)
  unused_parameters(ctx, t.typeparams, made, before)
  name_parameters(ctx, t.typeparams, made)
  return made
end

--- Lowers a collection `{T}` or `{K: V}`, marked `mut` when `mutable` is true. Refuses the collection if the elements
--- are optional or the key is not a valid key.
local function lower_collection_parts(ctx: Ctx, t: Ast.Type, mutable: boolean): Type
  local store = ctx.store
  if (t.kind == "TypeArray") then
    local element = Lower.lower_type(ctx, t.element)
    if nilable(element) then
      report_at(ctx, "array_of_optional", t, "the elements of " .. quoted(Types.display(store:array(element, mutable), binder_names(ctx.frames))) ..
          " may be nil, and an array is dense",
        "use a map `{integer: " .. show(ctx, store:non_nil(element)) .. "}` for sparse data, or write `{" ..
          show(ctx, store:non_nil(element)) .. "}` and keep the missing elements out", { show(ctx, element) })
      return store.invalid
    end
    if element.height >= MAX_DEPTH then
      return attempt(ctx, t, function(): Type
        return store:array(element, mutable)
      end)
    end
    return store:array(element, mutable)
  elseif (t.kind == "TypeMap") then
    local key = Lower.lower_type(ctx, t.key)
    local value = Lower.lower_type(ctx, t.value)
    local refusal = key_refusal(key, if (key.tag == "var") then variable_bound(ctx, key) else nil end)
    if refusal == "float_key" then
      report_at(ctx, "float_key", t.key, "a map is keyed by `integer`, not `number`: a float key faults on NaN and `1.0` is the key `1`",
        "key by `integer`, and convert a float with `math.tointeger(n)` or `math.floor(n)`", { show(ctx, key) })
      return store.invalid
    elseif refusal ~= nil and (key.tag == "var") and bound_refused(ctx, key) then
      local name = show(ctx, key)
      report_at(ctx, "key_type", t.key, "a map is not keyed by the type parameter " .. quoted(name) .. ", whose bound is refused",
        "correct the bound of " .. quoted(name) .. ": `Key` or an interface lets it key a map", { name })
      return store.invalid
    elseif refusal ~= nil and (key.tag == "var") then
      local name = show(ctx, key)
      report_at(ctx, "key_type", t.key, "a map is not keyed by " .. key_word(key, binder_names(ctx.frames)) ..
          ": it may be `number`, a union or a function, which no key is",
        "bound " .. quoted(name) .. " by `Key` where it is declared (`<" .. name .. " is Key>`): " ..
          Types.bound_meets("Key") .. " meets it. A call that would infer " .. quoted(name) .. " from this map is refused too " ..
          "(`cannot_infer`) until then", { name })
      return store.invalid
    elseif refusal ~= nil and not (key.tag == "any" and value.tag == "any" and not mutable) then
      report_at(ctx, "key_type", t.key, "a map is not keyed by " .. key_word(key, binder_names(ctx.frames)),
        "key by `integer`, `string`, `boolean`, an enum, or a record, class, interface or userdata; to key by several types, " ..
          "declare an enum or a record; a table nothing is known of is `{any: any}`, which is read alone", { show(ctx, key) })
      return store.invalid
    end
    if nilable(value) then
      report_at(ctx, "array_of_optional", t.value, "the values of " .. quoted(Types.display(store:map(key, value, mutable), binder_names(ctx.frames))) ..
          " may be nil, and `m[k] = nil` deletes the key",
        "write `{" .. show(ctx, key) .. ": " .. show(ctx, store:non_nil(value)) ..
          "}`: reading a missing key already returns nil", { show(ctx, value) })
      return store.invalid
    end
    if math.max(key.height, value.height) >= MAX_DEPTH then
      return attempt(ctx, t, function(): Type
        return store:map(key, value, mutable)
      end)
    end
    return store:map(key, value, mutable)
  end
  return store.invalid
end

--- Calls [`lower_collection_parts`] while counting the lowered type as inside a collection.
local function lower_collection(ctx: Ctx, t: Ast.Type, mutable: boolean): Type
  ctx.collections = ctx.collections + 1
  local made = lower_collection_parts(ctx, t, mutable)
  ctx.collections = ctx.collections - 1
  return made
end

function Lower.lower_type(ctx: Ctx, t: Ast.Type): Type
  local store = ctx.store
  local out: Type
  if (t.kind == "TypeName") then
    out = lower_name(ctx, t)
  elseif (t.kind == "TypeBool") then
    out = store:atom(if t.value then "true" else "false" end)
  elseif t.kind == "TypeNil" then
    out = store:atom("nil")
  elseif t.kind == "TypeString" then
    out = Types.literal(store, t.value)
  elseif t.kind == "TypeArray" or t.kind == "TypeMap" then
    out = lower_collection(ctx, t, false)
  elseif t.kind == "TypeRecord" then
    local fields: mut {Types.Field} = {}
    local open = false
    for _, f in ipairs(t.fields) do
      local lowered = Lower.lower_type(ctx, f.type)
      ctx.types[f.id] = lowered
      open = open or lowered.open > 0
      fields[#fields + 1] = { name = assert(f.name), type = lowered, omittable = f.optional }
    end
    if open then
      report_at(ctx, "shape_generic", t, "a record type in braces cannot hold a type parameter: it is one type wherever it " ..
          "is written", "declare a generic record (`local record R<T> ... end`) and name it here with its arguments")
      out = store.invalid
    else
      out = Types.shape(store, fields)
    end
  elseif (t.kind == "TypeMut") then
    out = lower_collection(ctx, t.inner, true)
    ctx.types[t.inner.id] = out
  elseif (t.kind == "TypeUnion") then
    local members: mut {Type} = {}
    for _, m in ipairs(t.members) do
      local lowered = Lower.lower_type(ctx, m)
      members[#members + 1] = lowered
    end
    if tallest(members) >= MAX_DEPTH then
      out = attempt(ctx, t, function(): Type
        return store:union(members)
      end)
    else
      out = store:union(members)
    end
    if (out.tag == "union") then
      table.insert(ctx.unions, { node = t, type = out, names = binder_names(ctx.frames) })
    end
  elseif (t.kind == "TypeOptional") then
    local inner = Lower.lower_type(ctx, t.inner)
    if inner.height >= MAX_DEPTH then
      out = attempt(ctx, t, function(): Type
        return store:optional(inner)
      end)
    else
      out = store:optional(inner)
    end
  elseif (t.kind == "TypeFunction") then
    out = lower_function(ctx, t)
  else
    out = store.invalid
  end
  ctx.types[t.id] = out
  return out
end

-- Declaring ----------------------------------------------------------------------------------

--- Where a declaration stands while walking the tree for declarations.
local record Place
  --- The enclosing declaration names and the module they are in.
  names: {string}
  module: string
  --- Whether a declaration here is one of the module's own (not in the body of a function).
  top: boolean
end

local TRANSPARENT <const>: {string: boolean} = { Chunk = true, Block = true }

--- Kinds the walks do not enter: the types (lowered where they are written) and the parts of them.
local SKIP <const>: {string: boolean} = {
  TypeName = true, TypeBool = true, TypeString = true, TypeNil = true, TypeError = true, TypeArray = true, TypeMap = true, TypeRecord = true,
  TypeUnion = true, TypeOptional = true, TypeMut = true, TypeFunction = true, PType = true,
  TypeParam = true, Rets = true, Binding = true, EnumValue = true, Param = true,
}

local DECLARATIONS <const>: {string: boolean} = {
  Record = true, Interface = true, Class = true, Enum = true, Alias = true, Import = true,
}

local function members_of(node: Ast.Node): {Ast.Member}
  if (node.kind == "Record") or (node.kind == "Interface") or (node.kind == "Class") then
    return node.members
  end
  return {}
end

local function name_of(node: Ast.Node): Ast.Binding?
  if (node.kind == "Record") or (node.kind == "Interface") or (node.kind == "Class") or (node.kind == "Enum") or
      (node.kind == "Alias") or (node.kind == "Import") then
    return node.name
  end
  return nil
end

local function scope_of(node: Ast.Node): Ast.Scope?
  if (node.kind == "Record") or (node.kind == "Interface") or (node.kind == "Class") or (node.kind == "Enum") or
      (node.kind == "Alias") or (node.kind == "Import") then
    return node.scope
  end
  return nil
end

local function typeparams_of(node: Ast.Node): {Ast.TypeParam}
  if (node.kind == "Record") or (node.kind == "Interface") or (node.kind == "Class") or (node.kind == "Alias") then
    return node.typeparams
  end
  return {}
end

--- The kind of declaration a node makes: a record with a `userdata` member is a userdata record.
local function decl_kind(node: Ast.Node): Types.DeclKind?
  if node.kind == "Record" then
    for _, m in ipairs(members_of(node)) do
      if m.kind == "Userdata" then
        return "userdata"
      end
    end
    return "record"
  elseif (node.kind == "Enum") and node.numeric == true then
    return "integer_enum"
  end
  return DECL_KINDS[node.kind]
end

--- Creates the entry for `node` at `place` and declares it in the store. Returns the place for its members, or nil if
--- it could not be declared.
local function declare_one(ctx: Ctx, node: Ast.Node, place: Place, seen: mut {string: boolean}): Place?
  local program = ctx.program
  local binding = name_of(node)
  if binding == nil or binding.name == "" then
    return nil
  end
  local name = binding.name
  local module = place.module
  local names: mut {string} = {}
  for _, n in ipairs(place.names) do
    names[#names + 1] = n
  end
  names[#names + 1] = name
  -- The library record of a primitive (`global record string`) is a value only, for `string.format` and `s:upper()`:
  -- the type `string` stays the primitive, so the record is declared as `std.string`.
  if ctx.decl_file and #place.names == 0 and Scopes.primitives[name] == true then
    names = { "std", name }
  end
  local top = place.top
  if #place.names == 0 then
    module = ctx.module
    if not place.top then
      module = ctx.module .. "@" .. tostring(base_of(node).id)
    elseif seen[entry_key(module, names)] == true then
      module = ctx.module .. "@" .. tostring(base_of(node).id)
      top = false
    end
  end
  local key = entry_key(module, names)
  seen[key] = true
  local entry: Entry = { module = module, names = names }
  local kind = decl_kind(node)
  if kind ~= nil then
    local arity = #typeparams_of(node)
    local made: mut {Decl} = {}
    local ok, _ = pcall(function()
      made[1] = ctx.store:declare(kind, module, names, arity)
    end)
    if not ok then
      -- The scope builder has said that a primitive's name is no name for a type.
      if ctx.lowering and Scopes.primitives[name] ~= true then
        report_at(ctx, "store_refused", node, "the type store refused the declaration " .. quoted(name), "report the program")
      end
      return nil
    end
    local declared = made[1]
    assert(declared, "`declare` returned a declaration, since it did not raise")
    entry.decl = declared
    ctx.decls[base_of(node).id] = declared
  elseif (node.kind == "Alias") then
    local count = #node.typeparams
    local alias: AliasInfo = {
      name = name, module = module, names = names, count = count, tparams = {},
      state = if ctx.lowering then "declared" else "unavailable" end,
    }
    if ctx.lowering then
      alias.lower = function(depth: integer, collections: integer)
        local own_depth, own_collections = ctx.alias_depth, ctx.collections
        ctx.alias_depth, ctx.collections = depth, collections
        lower_alias(ctx, alias, node)
        ctx.alias_depth, ctx.collections = own_depth, own_collections
      end
    end
    entry.alias = alias
  else
    -- An import is read through the variable that holds the module.
    return nil
  end
  program.entries[key] = entry
  ctx.entry_of[base_of(node).id] = entry
  ctx.by_binding[binding.id] = entry
  if scope_of(node) == "global" and place.top and #place.names == 0 and top then
    program.globals[name] = entry
    ctx.info.globals = true
  end
  return { names = names, module = module, top = top }
end

--- Declares every declaration of the module: at the top, in members, and in function bodies.
local function declare_all(ctx: Ctx)
  local seen: mut {string: boolean} = {}
  local nodes: mut {Ast.Node} = { ctx.input.chunk }
  local places: mut {Place} = { { names = {}, module = ctx.module, top = true } }
  local kids = ctx.kids
  local held = 0
  local function collect(child: Ast.Node)
    held = held + 1
    kids[held] = child
  end
  while #nodes > 0 do
    local node, place = assert(nodes[#nodes]), assert(places[#places])
    nodes[#nodes] = nil
    places[#places] = nil
    if DECLARATIONS[node.kind] == true then
      local inside = declare_one(ctx, node, place, seen)
      if inside ~= nil then
        local members = members_of(node)
        for i = #members, 1, -1 do
          local m = assert(members[i])
          if DECLARATIONS[m.kind] == true then
            nodes[#nodes + 1], places[#places + 1] = m, inside
          elseif (m.kind == "Method") then
            nodes[#nodes + 1], places[#places + 1] = m.body, { names = {}, module = "", top = false }
          end
        end
      end
    elseif SKIP[node.kind] ~= true then
      local transparent = TRANSPARENT[node.kind] == true or (node.kind == "Do" and ctx.decl_file)
      local below: Place = place
      if not transparent then
        below = { names = {}, module = "", top = false }
      end
      held = 0
      Ast.children(node, collect)
      for i = held, 1, -1 do
        local kid = assert(kids[i])
        nodes[#nodes + 1], places[#places + 1] = kid, below
      end
    end
  end
end

--- Returns the declaration that the module exports: a final `return Name`, where `Name` is a declaration or a
--- top-level `local Name: Declaration = ...`.
local function find_export(ctx: Ctx): Entry?
  local stats = ctx.input.chunk.body.stats
  local last = stats[#stats]
  if last == nil or not ((last.kind == "Return")) or #last.values ~= 1 then
    return nil
  end
  local value = assert(last.values[1])
  if not ((value.kind == "Name")) then
    return nil
  end
  local bound = value.binding
  if bound == nil then
    return nil
  end
  local held = ctx.by_binding[bound]
  if held ~= nil then
    -- A declaration file's record is the module's table, with only the fields it declares and no functions added by
    -- statements. When it takes no type arguments, it is exported as a value of the record.
    local decl = held.decl
    if ctx.decl_file and decl ~= nil and decl.kind == "record" and (decl.arity or 0) == 0 then
      return { decl = decl, module = held.module, names = held.names, instance = true }
    end
    return held
  end
  for _, stat in ipairs(stats) do
    if (stat.kind == "Local") and #stat.bindings == 1 and assert(stat.bindings[1]).id == value.binding then
      local annotation = stat.types[1]
      if annotation ~= nil and (annotation.kind == "TypeName") then
        local vid = ctx.scoped.resolved[annotation.id]
        local v = if vid ~= nil then ctx.scoped.vars[vid] else nil end
        local base = if v ~= nil then ctx.by_binding[v.id] else nil end
        if base == nil and v ~= nil and v.module ~= "" then
          -- A type of an imported module: `local x: Mod.Type = ... return x`.
          local imported = known_module(ctx, v.module)
          base = if imported ~= nil then imported.export else nil end
        end
        if base ~= nil then
          local names: mut {string} = {}
          for _, n in ipairs(base.names) do
            names[#names + 1] = n
          end
          for i = 2, #annotation.path do
            names[#names + 1] = assert(annotation.path[i])
          end
          local entry = ctx.program.entries[entry_key(base.module, names)]
          if entry == nil or entry.decl == nil then
            return entry
          end
          return { decl = entry.decl, module = entry.module, names = entry.names, instance = true }
        end
      end
    end
  end
  return nil
end

--- Returns the written type of the module's return value when no declaration describes it: a returned function's
--- signature or a returned local's annotation. Call after lowering the tree.
local function find_value(ctx: Ctx): Type?
  local stats = ctx.input.chunk.body.stats
  local last = stats[#stats]
  if last == nil or not ((last.kind == "Return")) or #last.values ~= 1 then
    return nil
  end
  local value = assert(last.values[1])
  if (value.kind == "FunctionLit") then
    return ctx.types[value.fn.id]
  elseif not ((value.kind == "Name")) or value.binding == nil then
    return nil
  end
  for _, stat in ipairs(stats) do
    if (stat.kind == "LocalFunction") and stat.name.id == value.binding then
      return ctx.types[stat.fn.id]
    elseif (stat.kind == "Local") and #stat.bindings == 1 and assert(stat.bindings[1]).id == value.binding then
      local annotation = stat.types[1]
      return if annotation ~= nil then ctx.types[annotation.id] else nil end
    end
  end
  return nil
end

-- Declarations' bodies ----------------------------------------------------------------------

--- Lowers the types of a function's parameters and returns, and records its type when every parameter has one.
local function lower_fn(ctx: Ctx, fn: Ast.Fn, tparams: {Types.TParam}, typeparams: {Ast.TypeParam})
  local before = #ctx.errors
  local store = ctx.store
  local params: mut {Types.Param} = {}
  local rest: Type?
  local typed = true
  for _, p in ipairs(fn.params) do
    local given = p.type
    local lowered: Type = store.invalid
    if given ~= nil then
      lowered = Lower.lower_type(ctx, given)
    else
      typed = false
    end
    if p.variadic then
      rest = lowered
    else
      params[#params + 1] = { type = lowered, omittable = p.optional }
    end
  end
  local alts: {Types.Alt}?
  local declared = fn.rets
  if declared ~= nil then
    alts = lower_rets(ctx, declared)
  end
  if typed then
    local made = attempt(ctx, fn, function(): Type
      return store:fn({ tparams = tparams, params = params, rest = rest, rets = alts })
    end)
    ctx.types[fn.id] = made
    unused_parameters(ctx, typeparams, made, before)
    name_parameters(ctx, typeparams, made)
  end
end

--- Claims `name` for member `node` of the declaration being built. Returns true if `name` is new or an overload in a
--- declaration file. Otherwise reports a duplicate and returns false.
local function claim(ctx: Ctx, build: Build, node: Ast.Node, binding: Ast.Binding, overload: boolean): boolean
  local name = binding.name
  local held = build.overloads[name]
  if held == nil then
    build.overloads[name] = overload
    build.first_of[name] = node
    return true
  end
  if held and overload then
    return true
  end
  local first = build.first_of[name]
  local what = if ctx.decl_file then "; only a function-typed field of a declaration file may be repeated, as an overload" else "" end
  report_at(ctx, "repeated_field", binding, quoted(name) .. " is declared twice in " .. quoted(build.decl.name) .. what,
    "rename or remove one of them" .. (if ctx.decl_file then ", or write both as fixed function-typed fields" else
      ": the fields and methods of a record or class share one namespace" end), nil,
    if first ~= nil then place_of(ctx, first) else nil end)
  return false
end

--- Returns whether `name` begins with two underscores, indicating a metamethod name.
local function metamethod_name(name: string): boolean
  return name:sub(1, 2) == "__"
end

--- The names Lua reads as metamethods.
local METAMETHODS <const>: {string: boolean} = {
  __add = true, __sub = true, __mul = true, __div = true, __mod = true, __pow = true, __unm = true, __idiv = true,
  __band = true, __bor = true, __bxor = true, __bnot = true, __shl = true, __shr = true, __concat = true, __len = true,
  __eq = true, __lt = true, __le = true, __index = true, __newindex = true, __call = true, __close = true, __gc = true,
  __mode = true, __tostring = true, __name = true, __metatable = true, __pairs = true,
}

--- Returns whether `made` is a valid `__close` method type. Lua calls `__close` at the end of a `<close>` block and
--- drops the result. It must take the value, optionally a second `any` error argument, and return nothing. Both
--- classes and userdata records use this rule.
function Declarations.close_is_callable(made: Type): boolean
  if made.tag ~= "fn" then
    return false
  end
  local alt = made.rets[1]
  local second = made.params[2]
  local arity = #made.params == 1 or (#made.params == 2 and second ~= nil and second.type.tag == "any")
  return arity and made.rest == nil and #made.rets == 1 and alt ~= nil and #alt.items == 0 and alt.tail == nil
end

--- Checks that class method `m` (of function type `made`) matches the required signature for its metamethod name, and
--- refuses all other metamethod names:
--- - `__close`: takes the value, optionally the error object, and returns nothing.
--- - `__tostring`: takes the value alone and returns `string`.
--- - `__lt` and `__le`: take the value and another of the class and return `boolean` (for `<`, `>`, `<=` and `>=`).
--- - `__gc`: takes the value alone and returns nothing.
local function check_metamethod(ctx: Ctx, build: Build, m: Ast.Method, made: Type)
  local name = m.name.name
  local class = quoted(build.decl.name)
  local compares = name == "__lt" or name == "__le"
  if name ~= "__close" and name ~= "__tostring" and name ~= "__gc" and not compares then
    if metamethod_name(name) then
      report_at(ctx, "class_metamethod", m.name, "the method " .. quoted(name) .. " of " .. class .. " would be read " ..
          "by Lua as a metamethod of its values, and a class has `__close`, `__gc`, `__tostring`, `__lt` and `__le` and " ..
          "no other",
        "rename " .. quoted(name) .. " and call it as a method (`v:" .. name:gsub("^_+", "") .. "(...)`)")
    end
    return
  end
  if #m.typeparams > 0 then
    -- Lua calls a metamethod with the values alone, so nothing would give its type parameters.
    report_at(ctx, "metamethod_signature", m.name, "the method " .. quoted(name) .. " of " .. class .. " takes type " ..
        "parameters, which Lua never gives a metamethod: it is called with the values alone",
      "drop `<...>` from " .. quoted(name))
    return
  end
  if not ((made.tag == "fn")) then
    return
  end
  if compares then
    local other = made.params[2]
    local alt = made.rets[1]
    local answers = alt ~= nil and #made.rets == 1 and alt.tail == nil and #alt.items == 1 and
      alt.items[1] == ctx.store.boolean
    if #made.params ~= 2 or made.rest ~= nil or other == nil or other.omittable == true or other.type ~= build.self_type or
        not answers then
      local shown = Types.display(build.self_type, { Declarations.parameter_names(typeparams_of(build.node)) })
      report_at(ctx, "metamethod_signature", m.name, "the method " .. quoted(name) .. " of " .. class .. " is not " ..
          "what `" .. (if name == "__lt" then "<" else "<=" end) .. "` calls: Lua passes the two values compared, both of " ..
          class .. ", and takes a `boolean`",
        "write `function " .. name .. "(self, other: " .. shown .. "): boolean`")
    end
    return
  end
  if name == "__gc" then
    -- Lua calls a finalizer with the value alone and drops what it returns. It runs only at a call the checker does
    -- not count as inert (patch/lua/19-finalizers-at-calls-gc.txt), so no fact about lengths spans one.
    local alt = made.rets[1]
    if #made.params ~= 1 or made.rest ~= nil or #made.rets ~= 1 or alt == nil or #alt.items ~= 0 or alt.tail ~= nil then
      report_at(ctx, "metamethod_signature", m.name, "the method `__gc` of " .. class .. " takes more than the value " ..
          "or returns a value: Lua calls it with the value alone and drops what it returns",
        "write `function __gc(self)`, and return nothing")
    end
  elseif name == "__close" then
    if not Declarations.close_is_callable(made) then
      report_at(ctx, "metamethod_signature", m.name, "the method `__close` of " .. class .. " takes more than the value " ..
          "and the error object (`err: any`) Lua passes it, or returns a value, which Lua drops",
        "write `function __close(self)` or `function __close(self, err: any)`, and return nothing")
    end
  elseif #made.params ~= 1 or made.rest ~= nil then
    report_at(ctx, "metamethod_signature", m.name, "the method `__tostring` of " .. class .. " takes more than " ..
        "the value, and Lua calls it with the value alone",
      "write `function __tostring(self): string`")
  else
    local alt = made.rets[1]
    if alt == nil or #made.rets ~= 1 or alt.tail ~= nil or #alt.items ~= 1 or alt.items[1] ~= ctx.store.string then
      report_at(ctx, "metamethod_signature", m.name, "the method `__tostring` of " .. class .. " does not return a " ..
          "`string`, which `tostring` needs",
        "write `function __tostring(self): string`")
    end
  end
end

--- Lowers class method `m` to its function type, with the class as its first parameter.
local function lower_method(ctx: Ctx, build: Build, m: Ast.Method)
  local before = #ctx.errors
  local store = ctx.store
  -- A generic method's type parameters are a binder of its own, inside the class's.
  push_frame(ctx, false, m.typeparams)
  local tparams = lower_bounds(ctx, m.typeparams)
  local params: mut {Types.Param} = {}
  local names: mut {string} = {}
  local rest: Type?
  for i, p in ipairs(m.params) do
    local binding = p.name
    local pname = if binding ~= nil then binding.name else "" end
    if i == 1 then
      -- Under a generic method's own binder, the class's parameters are one binder further out.
      params[1] = { type = Relation.shifted(store, build.self_type, if #m.typeparams > 0 then 1 else 0 end) }
      names[#names + 1] = pname
    else
      local given = p.type
      local lowered: Type = store.invalid
      if given ~= nil then
        lowered = Lower.lower_type(ctx, given)
      else
        report_at(ctx, "param_untyped", p, "the parameter " .. quoted(pname) .. " of the method " .. quoted(m.name.name) ..
            " has no type, and a method's signature is part of its class",
          "write the type: `" .. pname .. ": T`")
      end
      if p.variadic then
        rest = lowered
      else
        params[#params + 1] = { type = lowered, omittable = p.optional }
        names[#names + 1] = pname
      end
    end
  end
  local alts: {Types.Alt}?
  local declared = m.rets
  if declared ~= nil then
    alts = lower_rets(ctx, declared)
  end
  local made = attempt(ctx, m, function(): Type
    return store:fn({ tparams = tparams, params = params, rest = rest, rets = alts })
  end)
  pop_frame(ctx)
  ctx.types[m.id] = made
  unused_parameters(ctx, m.typeparams, made, before)
  name_parameters(ctx, m.typeparams, made)
  check_metamethod(ctx, build, m, made)
  if claim(ctx, build, m, m.name, false) then
    build.methods[#build.methods + 1] = { name = m.name.name, type = made, params = names }
  end
end

--- Returns the parameter names written in `t` for [`Types.Field.params`] and a global's `value_params`, with "" for
--- unnamed parameters. Returns nil unless `t` is a function type (possibly optional) that names at least one
--- parameter.
local function type_param_names(t: Ast.Type): {string}?
  if t.kind == "TypeOptional" then return type_param_names(t.inner) end
  if not (t.kind == "TypeFunction") then return nil end
  local names: mut {string} = {}
  local any = false
  for _, p in ipairs(t.params) do
    if not p.variadic then
      names[#names + 1] = p.name or ""
      any = any or p.name ~= nil
    end
  end
  return if any then names else nil end
end

--- The names of the parameters of the function `fn`, for [`Types.Field.params`].
local function fn_param_names(fn: Ast.Fn): {string}
  local names: mut {string} = {}
  for _, p in ipairs(fn.params) do
    if not p.variadic then
      local binding = p.name
      names[#names + 1] = if binding ~= nil then binding.name else "" end
    end
  end
  return names
end

--- The field `m` of a record, interface or class.
local function lower_field(ctx: Ctx, build: Build, m: Ast.FieldDecl)
  local ft = Lower.lower_type(ctx, m.type)
  -- A field that may be nil (`name?: T`, or a type that has `nil` in it) is never a metamethod.
  if m.omittable or nilable(ft) then
    -- A class refuses every such name already (`class_metamethod`), and one mistake is one error. The global `metatable` is
    -- the type of a metatable, and not of a value that has one: `getmetatable` returns it, with the fields it was given.
    local node = build.node
    local is_metatable = node.kind == "Record" and node.scope == "global" and build.decl.name == "metatable"
    if build.decl.kind ~= "class" and not is_metatable and metamethod_name(m.name.name) then
      report_at(ctx, "optional_metamethod", m.name, "the field " .. quoted(m.name.name) .. " of " ..
          quoted(build.decl.name) .. " is named for a metamethod and may be nil, so Lua may find it missing where it " ..
          "calls it",
        "make " .. quoted(m.name.name) .. " a field the literal always gives, or rename it")
    end
  end
  if build.decl.kind ~= "class" and metamethod_name(m.name.name) and METAMETHODS[m.name.name] ~= true then
    report_at(ctx, "metamethod_unknown", m.name, "the field " .. quoted(m.name.name) .. " of " .. quoted(build.decl.name) ..
        " begins with two underscores, which Lua reads as a metamethod, and Lua has no metamethod of that name",
      "rename " .. quoted(m.name.name) .. " without the leading underscores, or write the name of the metamethod you mean " ..
        "(`__index`, `__call`, `__close`, `__tostring`, ...)")
  end
  -- A value reads the table of its class for a field it lacks, and that table holds the metamethods.
  if build.decl.kind == "class" and metamethod_name(m.name.name) then
    report_at(ctx, "class_metamethod", m.name, "the field " .. quoted(m.name.name) .. " of " .. quoted(build.decl.name) ..
        " is a name Lua reads as a metamethod, and a value that lacks it would read the class's table for it",
      "rename " .. quoted(m.name.name) .. ": a class has no name that begins with two underscores")
  end
  local overload = ctx.decl_file and (ft.tag == "fn") and not m.mut and not m.omittable
  if not claim(ctx, build, m, m.name, overload) then
    return
  end
  -- A function of a userdata record that names the record first is a method of it.
  local receiver: Types.Param? = nil
  if ft.tag == "fn" then
    receiver = ft.params[1]
  end
  if build.decl.kind == "userdata" and (ft.tag == "fn") and not m.mut and not m.omittable and
      receiver ~= nil and receiver.type == build.self_type then
    local params = type_param_names(m.type)
    build.methods[#build.methods + 1] = { name = m.name.name, type = ft, params = params }
    return
  end
  local params = type_param_names(m.type)
  build.fields[#build.fields + 1] = { name = m.name.name, type = ft, mut = m.mut, omittable = m.omittable, params = params }
end

-- Static functions ---------------------------------------------------------------------

--- Lowers the signature of `function R.m(...)`, which stands outside the declaration `R`. Its type parameters are the
--- only binder, and no enclosing type parameter is in scope. Returns its function type, or `invalid` if a parameter
--- has no type.
local function lower_static(ctx: Ctx, f: Ast.Function): Type
  local saved = ctx.frames
  ctx.frames = {}
  push_frame(ctx, false, f.typeparams)
  local tparams = lower_bounds(ctx, f.typeparams)
  lower_fn(ctx, f.fn, tparams, f.typeparams)
  ctx.frames = saved
  ctx.static_done[f.id] = true
  return ctx.types[f.fn.id] or ctx.store.invalid
end

--- Finds top-level `function R.m(...)` statements where `R` is a record, class or userdata record of the module, so
--- [`enter_declaration`] can add field `m` to `R`.
local function collect_statics(ctx: Ctx)
  for _, stat in ipairs(ctx.input.chunk.body.stats) do
    if (stat.kind == "Function") and #stat.path == 2 then
      local binding = assert(stat.path[1]).binding
      local entry = if binding ~= nil then ctx.by_binding[binding] else nil end
      local decl = if entry ~= nil then entry.decl else nil end
      if decl ~= nil and (decl.kind == "record" or decl.kind == "class" or decl.kind == "userdata") then
        local list: mut {Ast.Function} = ctx.statics[decl] or {}
        list[#list + 1] = stat
        ctx.statics[decl] = list
      end
    end
  end
end

--- Notes non-nil fields of the module's records that no statement assigns to the record table
--- ([`Declarations.Program.absent`]). Checks top-level statements for top-level records, and any statement for
--- records in a block or function.
local function note_absent(ctx: Ctx)
  local given: mut {Decl: mut {string: boolean}} = {}
  local function declared_by(head: Ast.Exp?): Decl?
    local binding = if head ~= nil and (head.kind == "Name") then head.binding else nil end
    local entry = if binding ~= nil then ctx.by_binding[binding] else nil end
    return if entry ~= nil then entry.decl else nil end
  end
  local stats = ctx.input.chunk.body.stats
  local last = stats[#stats]
  -- The module's table, and whether an earlier `return` may have handed it out. If so, `require` returns it without
  -- fields added by later statements. `M` may be returned under another name, so any non-nil value counts.
  local exported = if last ~= nil and (last.kind == "Return") then declared_by(last.values[1]) else nil end
  local handed = false
  local function note(head: Ast.Exp, field: string)
    local decl = declared_by(head)
    if decl ~= nil then
      local names: mut {string: boolean} = given[decl] or {}
      names[field] = names[field] == true or not (handed and decl == exported)
      given[decl] = names
    end
  end
  local function note_statement(stat: Ast.Node)
    if (stat.kind == "Function") and #stat.path == 2 then
      note(assert(stat.path[1]), assert(stat.path[2]).text)
    elseif (stat.kind == "Assign") then
      for _, target in ipairs(stat.targets) do
        if (target.kind == "Field") then
          note(target.object, target.name)
        elseif (target.kind == "Index") and target.key.kind == "String" then
          note(target.object, target.key.value)
        end
      end
    end
  end
  for _, stat in ipairs(stats) do
    if (stat.kind == "Function") or (stat.kind == "Assign") then
      note_statement(stat)
    elseif exported ~= nil and not handed and ((stat.kind == "If") or (stat.kind == "Do") or
        (stat.kind == "ForIn") or (stat.kind == "ForNum") or (stat.kind == "While") or (stat.kind == "Repeat")) then
      Ast.walk(stat, function(node: Ast.Node): boolean
        if (node.kind == "Return") then
          local value = node.values[1]
          handed = handed or (value ~= nil and value.kind ~= "Nil")
        end
        return node.kind ~= "FunctionLit" and node.kind ~= "LocalFunction"
      end)
    end
  end
  local walked = false
  for _, entry in pairs(ctx.by_binding) do
    -- A record declared in a block or function has its location appended after `@`.
    local nested = entry.module:sub(1, #ctx.module + 1) == ctx.module .. "@"
    local decl = if nested or entry.module == ctx.module then entry.decl else nil end
    local body = if decl ~= nil and decl.kind == "record" then decl.body else nil end
    if decl ~= nil and body ~= nil then
      if nested and not walked then
        walked = true
        Ast.walk(ctx.input.chunk.body, function(node: Ast.Node): boolean
          note_statement(node)
          return true
        end)
      end
      for _, f in ipairs(body.fields) do
        local known = (given[decl] or {})[f.name]
        if (ctx.taken[decl] or {})[f.name] == true then known = true end
        if known ~= true and f.omittable ~= true and not nilable(f.type) then
          local names: mut {string: boolean} = ctx.program.absent[decl] or {}
          names[f.name] = known == nil
          ctx.program.absent[decl] = names
        end
      end
    end
  end
end

--- Returns the binding of the required module that `s` names, and what that module returns, when `s` stands after
--- `is` in a record that extends it: a record without type parameters at the top level of a module, `s` is the name of
--- a `require` above it, and the module returns a record without type parameters.
local function extended_by(ctx: Ctx, node: Ast.Node, s: Ast.TypeName): integer?, Entry?
  if node.kind ~= "Record" or #s.path ~= 1 or #typeparams_of(node) > 0 then
    return nil, nil
  end
  local vid = ctx.scoped.resolved[s.id]
  local v = if vid ~= nil then ctx.scoped.vars[vid] else nil end
  local entry = ctx.entry_of[base_of(node).id]
  if vid == nil or v == nil or v.module == "" or v.module == ctx.module or v.from > base_of(node).first or entry == nil or entry.module ~= ctx.module or
      #entry.names ~= 1 then
    return nil, nil
  end
  local info = known_module(ctx, v.module)
  local export = if info ~= nil then info.export else nil end
  local decl = if export ~= nil then export.decl else nil end
  if decl == nil or decl.kind ~= "record" or (decl.arity or 0) ~= 0 then
    return nil, nil
  end
  return vid, export
end

--- Gives each record of the module that extends a required one the types declared inside that one: `Win.Window` is
--- `Came.Window`, unless `Win` declares a `Window` itself.
local function extend_types(ctx: Ctx)
  local entries = ctx.program.entries
  for _, node in ipairs(ctx.input.chunk.body.stats) do
    local supers: {Ast.TypeName} = {}
    if (node.kind == "Record") then
      supers = node.supers
    end
    for _, s in ipairs(supers) do
      local _, came = extended_by(ctx, node, s)
      local entry = ctx.entry_of[base_of(node).id]
      if came ~= nil and entry ~= nil then
        local own: mut {string: boolean} = {}
        for _, m in ipairs(members_of(node)) do
          local binding = name_of(m)
          if binding ~= nil then
            own[binding.name] = true
          end
        end
        local from, to = entry_key(came.module, came.names) .. ".", entry_key(entry.module, entry.names) .. "."
        local found: mut {string: Entry} = {}
        for key, held in pairs(entries) do
          if key:sub(1, #from) == from and own[key:match("^[^.]*", #from + 1) or ""] ~= true then
            found[to .. key:sub(#from + 1)] = held
          end
        end
        for key, held in pairs(found) do
          entries[key] = held
        end
      end
    end
  end
end

--- Adds to `build` what the record that it extends has and it does not declare itself: fields, and the functions that
--- statements add to the table.
local function extend(ctx: Ctx, build: Build, came: Entry, written_params: mut {string: {string}})
  local program, decl = ctx.program, build.decl
  local other = assert(came.decl, "`extended_by` gives an entry with a declaration")
  local body = other.body
  if body == nil then
    return
  end
  local absent: {string: boolean} = if came.instance == true then {} else program.absent[other] or {} end
  local taken: mut {string: boolean} = {}
  for name, params in pairs(program.params[other] or {}) do
    if build.overloads[name] == nil then
      written_params[name] = params
    end
  end
  for _, f in ipairs(body.fields) do
    if build.overloads[f.name] == nil then
      build.overloads[f.name] = false
      build.first_of[f.name] = build.node
      build.fields[#build.fields + 1] = f
      taken[f.name] = absent[f.name] == nil
    end
  end
  if build.array == nil then
    build.array, build.array_mut = body.array, body.array_mut
  end
  if came.instance ~= true then
    local statics: mut {string: Types.Field} = {}
    for name, f in pairs(program.statics[other] or {}) do
      if build.overloads[name] == nil then
        statics[name] = f
      end
    end
    program.statics[decl] = statics
  end
  ctx.taken[decl] = taken
end

--- Lowers the supers of a declaration: interfaces, none of which lists the declaration. Returns the module that a
--- record extends.
local function lower_supers(ctx: Ctx, build: Build, supers: {Ast.TypeName}): Entry?
  local extended: Entry? = nil
  for _, s in ipairs(supers) do
    local t = lower_name(ctx, s)
    ctx.types[s.id] = t
    local binding, came = extended_by(ctx, build.node, s)
    if binding ~= nil and came ~= nil and extended == nil then
      extended = came
      ctx.extended[base_of(build.node).id] = binding
    elseif (t.tag == "named") and t.decl.kind == "interface" then
      local through = Types.listing_cycle(build.decl, { t })
      if through == nil then
        build.supers[#build.supers + 1] = t
      elseif through == build.decl then
        report_at(ctx, "super_cycle", s, quoted(build.decl.name) .. " lists itself",
          "remove " .. quoted(show(ctx, t)) .. " from what " .. quoted(build.decl.name) ..
            " lists: a declaration lists the interfaces it implements or extends, never itself")
      else
        local via = if through == t.decl then "" else " through " .. quoted(through.name) end
        report_at(ctx, "super_cycle", s, quoted(build.decl.name) .. " lists " .. quoted(show(ctx, t)) ..
            ", which lists " .. quoted(build.decl.name) .. via,
          "remove " .. quoted(show(ctx, t)) .. " from what " .. quoted(build.decl.name) .. " lists, or remove " ..
            quoted(build.decl.name) .. " from what " .. quoted(through.name) .. " lists")
      end
    elseif t.tag ~= "invalid" then
      local what = if t.tag == "named" then KIND_WORDS[t.decl.kind] or "type" else "type" end
      report_at(ctx, "super_not_interface", s, quoted(build.decl.name) .. " lists " .. quoted(show(ctx, t)) ..
          ", which is " .. (if what == "interface" then "an " else "a " end) .. what .. ", and only an interface can follow `is`",
        "list an interface here" .. (if (t.tag == "named") then ", or declare " .. quoted(t.decl.name) .. " as an interface" else "" end) ..
          ". A record at the top level of a module can also extend one module that is required above it and returns a record: " ..
          "`local Came = require(...)`, then `local record " .. build.decl.name .. " is Came`",
        { show(ctx, t) })
    end
  end
  return extended
end

--- Gives the declaration its body, and queues the checks that read other bodies.
local function finish_build(ctx: Ctx, build: Build, frames_names: {{string}})
  local store = ctx.store
  local body: Types.Body = {
    tparams = build.tparams, supers = build.supers, fields = build.fields, array = build.array,
    array_mut = build.array_mut, methods = build.methods, values = {}, schema = build.schema,
  }
  local ok, why = pcall(function()
    store:define(build.decl, body)
  end)
  if not ok then
    report_at(ctx, "store_refused", build.node, "the type store refused the declaration " .. quoted(build.decl.name) .. ": " ..
        tostring(why), "report the program")
    local bare: Types.Body = { tparams = {}, supers = {}, fields = {}, methods = {}, values = {} }
    for _, p in ipairs(build.tparams) do
      bare.tparams[#bare.tparams + 1] = { name = p.name }
    end
    local _, _ = pcall(function()
      store:define(build.decl, bare)
    end)
    return
  end
  Lower.queue_checks(ctx, build, frames_names)
end

--- Returns the DDL of the schema that `e` names: an earlier `local schema` in this module, or one on a record
--- (`Store.Other` or `module.Other`, of `type Other = Other`). Returns nil if `e` names no schema, or false if its
--- first name is unbound (already reported by the scope builder).
local function named_schema(ctx: Ctx, e: Ast.Exp): string | boolean
  local head = if (e.kind == "Field") then e.object else e end
  local binding = if (head.kind == "Name") then head.binding else nil end
  local v = if binding ~= nil then ctx.scoped.vars[binding] else nil end
  if v == nil then
    return false
  end
  local held: Decl? = nil
  local entry = ctx.by_binding[v.id]
  if (e.kind == "Name") then
    held = if entry ~= nil then entry.decl else nil end
  elseif (e.kind == "Field") then
    local record: Decl? = nil
    if v.module ~= "" then
      local info = known_module(ctx, v.module)
      local export = if info ~= nil then info.export else nil end
      record = if export ~= nil then export.decl else nil end
    else
      record = if entry ~= nil then entry.decl else nil end
    end
    local statics = if record ~= nil then ctx.program.statics[record] else nil end
    local field = if statics ~= nil then statics[e.name] else nil end
    local t = if field ~= nil then field.type else nil end
    held = if t ~= nil and (t.tag == "named") and t.value then t.decl else nil end
  end
  local body = if held ~= nil then held.body else nil end
  local ddl = if body ~= nil then body.schema else nil end
  if ddl == nil then
    return true
  end
  return ddl
end

--- The operands `Other.ddl` of the DDL `e` of a `local schema`, in the order the parser folded them.
local function joined_schemas(e: Ast.Exp, out: mut {Ast.Exp})
  if (e.kind == "Paren") then
    joined_schemas(e.inner, out)
  elseif (e.kind == "Binary") and e.op == ".." then
    joined_schemas(e.left, out)
    joined_schemas(e.right, out)
  elseif (e.kind == "Field") and e.name == "ddl" then
    out[#out + 1] = e.object
  end
end

--- Returns the DDL of `node`: the parser's folded text, with each marker for another schema's `ddl` replaced by that
--- schema's DDL.
local function schema_ddl(ctx: Ctx, node: Ast.Class): string
  local text = node.schema or ""
  local value = node.schema_value
  if value == nil or not text:find("\0", 1, true) then
    return text
  end
  local joined: mut {Ast.Exp} = {}
  joined_schemas(value, joined)
  local k = 0
  return (text:gsub("\0", function(): string
    k = k + 1
    local other = joined[k]
    local ddl: string | boolean = true
    if other ~= nil then ddl = named_schema(ctx, other) end
    if ddl is string then
      return ddl
    elseif ddl == true then
      local place: Ast.Node = node.name
      if other ~= nil then place = other end
      report_at(ctx, "schema_unknown", place, "the schema " .. quoted(node.name.name) .. " joins the `ddl` " ..
          "of a name that is no schema whose DDL the checker knows",
        "join the `ddl` of a `local schema` declared above it, or of one a required module's record names " ..
          "(`module.Other.ddl`, of `type Other = Other`)")
    end
    return ""
  end))
end

--- The class of `local schema Name [[DDL]]`. It lists the class of [`cosmic.sqlite`]'s handles and holds its fields
--- and methods, so a handle of the schema works like any handle.
local function schema_body(ctx: Ctx, build: Build, node: Ast.Class)
  build.schema = schema_ddl(ctx, node)
  local _ = known_module(ctx, "cosmic.sqlite")
  local entry = ctx.program.entries[entry_key("cosmic.sqlite", { "Handle" })]
  local handle = if entry ~= nil then entry.decl else nil end
  local body = if handle ~= nil then handle.body else nil end
  if handle == nil or body == nil then
    report_at(ctx, "member_missing", node.name, "the module \"cosmic.sqlite\" declares no class Handle, which a schema's " ..
        "handles are", "write `local schema` in a program that the checker finds `cosmic.sqlite` for")
    return
  end
  local listed = ctx.store:named(handle, {})
  build.supers[#build.supers + 1] = listed
  for _, f in ipairs(body.fields) do
    build.fields[#build.fields + 1] = f
  end
  for _, m in ipairs(body.methods) do
    build.methods[#build.methods + 1] = m
  end
end

--- Lowers a record, interface or class: its type parameters, what it lists, its fields and methods. Returns
--- the nodes to walk next: the declarations nested in it and the bodies of its methods.
local function enter_declaration(ctx: Ctx, node: Ast.Node): {Ast.Node}
  local entry = ctx.entry_of[base_of(node).id]
  local decl = if entry ~= nil then entry.decl else nil end
  if decl == nil then
    return {}
  end
  local store = ctx.store
  local params = typeparams_of(node)
  push_frame(ctx, true, params)
  local build: Build = {
    node = node, decl = decl, self_type = store:named(decl, identity(store, #params)), tparams = {},
    supers = {}, fields = {}, methods = {}, first_of = {}, overloads = {},
  }
  for _, p in ipairs(params) do
    local bound = Lower.lower_bound(ctx, p)
    build.tparams[#build.tparams + 1] = { name = p.name.name, bound = bound }
  end
  local supers: {Ast.TypeName} = {}
  if (node.kind == "Record") or (node.kind == "Interface") or (node.kind == "Class") then
    supers = node.supers
  end
  local extended = lower_supers(ctx, build, supers)
  if (node.kind == "Class") and node.schema ~= nil then
    schema_body(ctx, build, node)
  end
  if (node.kind == "Record") then
    local array = node.array
    if array ~= nil then
      local part = Lower.lower_type(ctx, array)
      if (part.tag == "array") then
        build.array = part.element
        build.array_mut = part.mut
      elseif (part.tag == "map") then
        report_at(ctx, "array_part_map", array, quoted(build.decl.name) .. " is declared `is " .. Types.display(part) ..
            "`, which makes it a map, and the array part of a record is a `{T}`",
          "write `is {T}` for an array part, or declare the fields of " .. quoted(build.decl.name) .. " and a field of type " ..
            quoted(Types.display(part)) .. " for the keyed data")
      end
    end
  end
  local kids: mut {Ast.Node} = {}
  local written_params: mut {string: {string}} = {}
  for _, m in ipairs(members_of(node)) do
    if (m.kind == "FieldDecl") then
      lower_field(ctx, build, m)
      local written = m.type
      if (written.kind == "TypeFunction") and written_params[m.name.name] == nil then
        local names: mut {string} = {}
        for _, p in ipairs(written.params) do
          if not p.variadic then names[#names + 1] = p.name or "" end
        end
        written_params[m.name.name] = names
      end
    elseif (m.kind == "Method") then
      lower_method(ctx, build, m)
      kids[#kids + 1] = m
    elseif DECLARATIONS[m.kind] == true then
      kids[#kids + 1] = m
    end
  end
  if extended ~= nil then
    extend(ctx, build, extended, written_params)
  end
  -- A `function R.m(...)` statement adds the fixed field `m` to `R` when used as a value. If `R` already declares
  -- `m`, the statement implements that field. An instance of `R` has no such field.
  for _, f in ipairs(ctx.statics[decl] or {}) do
    local name = assert(f.path[2], "`collect_statics` keeps the functions whose path has two names").text
    if build.schema ~= nil then
      report_at(ctx, "schema_member", f, "the function " .. quoted(decl.name .. "." .. name) .. " is written into the " ..
          "schema " .. quoted(decl.name) .. ", whose handles have the methods of `cosmic.sqlite`'s Handle alone and " ..
          "whose value is `Sqlite.schema` of its DDL, so neither reaches it",
        "write a function that takes the handle: `local function " .. name .. "(db: " .. decl.name .. ", ...)`")
    elseif decl.kind == "class" and metamethod_name(name) then
      report_at(ctx, "class_metamethod", f, "the function " .. quoted(decl.name .. "." .. name) .. " is a name Lua reads as a " ..
          "metamethod of the values of " .. quoted(decl.name) .. ", and `__close`, `__gc`, `__tostring`, `__lt` and `__le` are written as methods",
        "rename " .. quoted(name) .. ", or write it as a method inside the class")
    elseif decl.kind == "class" and build.overloads[name] ~= nil then
      local first = build.first_of[name]
      assert(first, "`overloads` and `first_of` are written together, so `first_of` holds every name `overloads` does")
      report_at(ctx, "repeated_field", f, quoted(name) .. " is declared twice in " .. quoted(decl.name) .. ": a function " ..
          quoted(decl.name .. "." .. name) .. " and a field or method of its values",
        "rename the function or the member: a class's fields, methods and functions share one namespace, since the " ..
          "table of its methods holds them all", nil, place_of(ctx, first))
    elseif build.overloads[name] == nil then
      build.overloads[name] = false
      build.first_of[name] = f
      local named: mut {string: Types.Field} = ctx.program.statics[decl] or {}
      named[name] = { name = name, type = lower_static(ctx, f), mut = false, omittable = false,
        params = fn_param_names(f.fn) }
      ctx.program.statics[decl] = named
    end
  end
  ctx.program.params[decl] = written_params
  -- When a record writes `type Notes = Notes` for a `local schema` in the module, the record's table holds the
  -- schema's value under that name ([`lang.codegen`]'s `record_table`). The declaration used as a value then has it,
  -- just as the schema's own name does.
  if (node.kind == "Record") and #node.typeparams == 0 then
    for _, m in ipairs(node.members) do
      if (m.kind == "Alias") and (m.type.kind == "TypeName") and #m.type.path == 1 and #m.type.args == 0 then
        local named = resolve_entry(ctx, m.type)
        local held = if named ~= nil then named.decl else nil end
        local held_body = if held ~= nil then held.body else nil end
        -- A record declared inside a function is in a module of its own (`name@id`), in the file of the schema.
        local file = false
        if held ~= nil then
          file = Declarations.module_of_file(held.module) == Declarations.module_of_file(decl.module)
        end
        local given = ctx.program.statics[decl] or {}
        if held ~= nil and held_body ~= nil and held_body.schema ~= nil and file and given[m.name.name] ~= nil then
          report_at(ctx, "repeated_field", m, quoted(m.name.name) .. " is declared twice in " .. quoted(decl.name) ..
              ": a function " .. quoted(decl.name .. "." .. m.name.name) .. " and the schema the record names",
            "rename the function or the type: the table of " .. quoted(decl.name) .. " holds the schema's value under " ..
              "the type's name")
        elseif held ~= nil and held_body ~= nil and held_body.schema ~= nil and file then
          local statics: mut {string: Types.Field} = {}
          for name, f in pairs(given) do
            statics[name] = f
          end
          statics[m.name.name] = { name = m.name.name, type = store:named(held, {}, true), mut = false, omittable = false }
          ctx.program.statics[decl] = statics
        end
      end
    end
  end
  if node.kind == "Interface" or node.kind == "Record" or node.kind == "Class" then
    finish_build(ctx, build, binder_names(ctx.frames))
  end
  return kids
end

--- Lowers an enum.
local function enter_enum(ctx: Ctx, node: Ast.Enum)
  local entry = ctx.entry_of[node.id]
  local decl = if entry ~= nil then entry.decl else nil end
  if decl == nil then
    return
  end
  local values: mut {string} = {}
  -- The integer of each kept member, for an integer enum.
  local numbers: mut {integer} = {}
  local first: mut {string: Ast.Node} = {}
  local numbered: mut {integer: Ast.EnumValue} = {}
  for _, v in ipairs(node.values) do
    local held = first[v.value]
    local n = v.number
    local same = if n ~= nil then numbered[n] else nil end
    if n ~= nil and (v.value == "of" or v.value == "name") then
      report_at(ctx, "repeated_value", v, "the member " .. quoted(v.value) .. " of the integer enum " .. quoted(decl.name) ..
          " has the name of a function of its table", "rename the member: the table's " .. quoted("of") .. " and " ..
          quoted("name") .. " are its functions", nil)
    elseif held ~= nil and n ~= nil then
      report_at(ctx, "repeated_value", v, "the member " .. quoted(v.value) .. " is written twice in the integer enum " ..
          quoted(decl.name), "remove the second " .. quoted(v.value) .. ", or give it a name of its own", nil,
        place_of(ctx, held))
    elseif held ~= nil then
      report_at(ctx, "repeated_value", v, "the value " .. quoted(v.value) .. " is written twice in the enum " .. quoted(decl.name),
        "remove the second " .. quoted(v.value) .. ": an enum is the set of its values", nil, place_of(ctx, held))
    elseif same ~= nil and n ~= nil then
      report_at(ctx, "repeated_value", v, "the members " .. quoted(same.value) .. " and " .. quoted(v.value) ..
          " of the integer enum " .. quoted(decl.name) .. " are both " .. tostring(n),
        "give " .. quoted(v.value) .. " an integer of its own: a value of the enum names one member", nil, place_of(ctx, same))
    else
      if n ~= nil then
        numbered[n] = v
        numbers[#numbers + 1] = n
      end
      first[v.value] = v
      values[#values + 1] = v.value
    end
  end
  local body: Types.Body = { tparams = {}, supers = {}, fields = {}, methods = {}, values = values,
    numbers = if decl.kind == "integer_enum" and #numbers == #values then numbers else nil end }
  local ok, why = pcall(function()
    ctx.store:define(decl, body)
  end)
  if not ok then
    report_at(ctx, "store_refused", node, "the type store refused the enum " .. quoted(decl.name) .. ": " .. tostring(why),
      "report the program")
  end
end

-- Checks that read other bodies -----------------------------------------------------------

--- A field or method of a body that supplies what an interface declares under `name`.
local record Supply
  type: Type
  mut: boolean
  omittable: boolean
  method: boolean
end

local function supplies(body: Types.Body, name: string): {Supply}
  local out: mut {Supply} = {}
  for _, f in ipairs(body.fields) do
    if f.name == name then
      out[#out + 1] = { type = f.type, mut = f.mut == true, omittable = f.omittable == true, method = false }
    end
  end
  for _, m in ipairs(body.methods) do
    if m.name == name then
      out[#out + 1] = { type = m.type, mut = false, omittable = false, method = true }
    end
  end
  return out
end

--- A field an interface inherits from an interface it lists.
local record Inherited
  from: Named
  type: Type
  mut: boolean
  omittable: boolean
end

--- Formats `held` as text, to show how two declarations of the same name differ.
local function inherited_text(display: function(Type): string, held: Inherited): string
  return (if held.mut then "mut " else "" end) .. display(held.type) .. (if held.omittable then " (omittable)" else "" end)
end

--- Whether the program's judge raised because a declaration it reads has no body yet.
local function undefined_message(why: any): boolean
  return tostring(why):find("relation: .* is not defined") ~= nil
end

--- Checks that a declaration agrees with the interfaces it lists. Returns false if a declaration it reads is not
--- defined yet.
local function check_listing(ctx: Ctx, build: Build, names: {{string}}): boolean
  local program = ctx.program
  local store = ctx.store
  local decl = build.decl
  local defined = decl.body
  if defined == nil then
    return true
  end
  local body: Types.Body = defined
  local self_type = build.self_type
  if not ((self_type.tag == "named")) then
    return true
  end
  local box: mut {Relation.Listing} = {}
  local ok, why = pcall(function()
    box[1] = program.judge:listed(self_type)
  end)
  if not ok then
    if undefined_message(why) then
      return false
    end
    error(why, 0)
  end
  local listing = box[1]
  assert(listing, "`listed` returned a listing, since it did not raise")
  local node = build.node
  local binding = name_of(node)
  local first = if binding ~= nil then base_of(binding).first else base_of(node).first end
  local last = if binding ~= nil then base_of(binding).last else first end
  if not listing.complete then
    report(ctx, "listing_too_large", first, last, quoted(decl.name) .. " lists more interfaces, through the ones it lists, " ..
        "than the checker follows, or one that would nest more than " .. tostring(MAX_DEPTH) .. " types deep",
      "list fewer interfaces, or interfaces whose own listings are the same for every argument")
  end
  local is_class = decl.kind == "class"
  local function display(t: Type): string
    return Types.display(t, names)
  end
  -- `inherited` maps each field name to its declaration from the first listed interface that declares it.
  -- `conflicted` marks names that listed interfaces declare differently.
  local inherited: mut {string: Inherited} = {}
  local conflicted: mut {string: boolean} = {}
  for _, x in ipairs(listing.types) do
    local xbody: Types.Body? = nil
    if x.tag == "named" then
      xbody = x.decl.body
    end
    if (x.tag == "named") and xbody ~= nil then
      for _, f in ipairs(xbody.fields) do
        local instance = Relation.as_listed(store, x, f.type, self_type)
        if instance ~= nil then
          local expected: Type = instance
          local found = supplies(body, f.name)
          local at = build.first_of[f.name]
          local where = if at ~= nil then at else node end
          local satisfied = false
          for _, s in ipairs(found) do
            local same = s.type == expected or tainted(ctx, s.type) or tainted(ctx, expected)
            if same and s.mut == (f.mut == true) and s.omittable == (f.omittable == true) then
              satisfied = true
              break
            end
            -- A fixed field is only read, so a subtype of the interface's field gives a reader of the interface what
            -- it expects.
            if f.mut ~= true and not s.mut and (f.omittable == true or not s.omittable) then
              local below: mut {boolean} = {}
              local judged, trouble = pcall(function()
                below[1] = program.judge:subtype(s.type, expected)
              end)
              if not judged then
                if undefined_message(trouble) then return false end
                error(trouble, 0)
              end
              if below[1] == true then
                satisfied = true
                break
              end
            end
          end
          if not satisfied then
            local xname = quoted(display(x))
            local mine = quoted(decl.name .. "." .. f.name)
            local s = found[1]
            if s == nil then
              if not Relation.brought_in(store, decl, f, instance, self_type) then
                local shown_type: Type = expected
                if f.omittable == true then
                  shown_type = store:non_nil(expected)
                end
                report(ctx, "interface_disagrees", first, last, quoted(decl.name) .. " lists " .. xname ..
                    " but has no " .. (if is_class then "field or method " else "field " end) .. quoted(f.name),
                  "declare " .. (if f.mut == true then "`mut " else "`" end) .. f.name .. (if f.omittable == true then "?" else "" end) ..
                    (if tainted(ctx, shown_type) then "" else ": " .. display(shown_type) end) .. "` in " .. quoted(decl.name) ..
                    ", as " .. xname .. " declares it" ..
                    (if is_class and (expected.tag == "fn") and f.mut ~= true then " (or write the method `function " .. f.name .. "(self, ...)` of that type)" else "" end),
                  if tainted(ctx, expected) then {} else { display(expected) } end)
              else
                -- A declaration that omits a field inherits it from the interfaces it lists, so those interfaces must
                -- declare it the same way.
                local held = inherited[f.name]
                if held == nil then
                  inherited[f.name] = { from = x, type = expected, mut = f.mut == true, omittable = f.omittable == true }
                elseif not (held.type == expected or tainted(ctx, held.type) or tainted(ctx, expected)) or
                    held.mut ~= (f.mut == true) or held.omittable ~= (f.omittable == true) then
                  -- If one interface lists the other, their agreement is already checked where it declares the field.
                  local chained = false
                  for _, above in ipairs(program.judge:listed(x).types) do
                    chained = chained or above == held.from
                  end
                  for _, above in ipairs(program.judge:listed(held.from).types) do
                    chained = chained or above == x
                  end
                  if conflicted[f.name] ~= true and not chained then
                    conflicted[f.name] = true
                    local one = quoted(display(held.from) .. "." .. f.name)
                    local other = quoted(display(x) .. "." .. f.name)
                    report(ctx, "interface_disagrees", first, last, quoted(decl.name) .. " lists " ..
                        quoted(display(held.from)) .. " and " .. xname .. ", which declare " .. quoted(f.name) ..
                        " differently, as " .. quoted(inherited_text(display, held)) .. " and " ..
                        quoted(inherited_text(display, { from = x, type = expected, mut = f.mut == true,
                          omittable = f.omittable == true })) .. ", so " .. quoted(decl.name .. "." .. f.name) .. " has no single type",
                      "change " .. other .. " to " .. quoted(inherited_text(display, held)) .. " to match " .. one ..
                        ", or change " .. one .. " to match it, or list only one of the two in " .. quoted(decl.name),
                      if tainted(ctx, held.type) then {} else { display(held.type), display(expected) } end)
                  end
                end
              end
            elseif not (s.type == expected or tainted(ctx, s.type) or tainted(ctx, expected)) then
              report_at(ctx, "interface_disagrees", where, mine .. " is " .. quoted(display(s.type)) .. ", but " ..
                  xname .. " declares it as " .. quoted(display(expected)),
                "change " .. mine .. " to " .. quoted(display(expected)) ..
                  (if f.mut == true then ": a type that lists an interface declares a `mut` field with exactly the interface's type" else
                    ": a type that lists an interface declares a fixed field with the interface's type or one below it" end),
                { display(s.type), display(expected) })
            elseif s.mut ~= (f.mut == true) then
              report_at(ctx, "interface_disagrees", where, mine .. " is " .. (if s.mut then "mut" else "fixed" end) .. ", but " ..
                  xname .. " declares it " .. (if f.mut == true then "`mut`" else "fixed" end),
                if f.mut == true then "declare `mut " .. f.name .. "` in " .. quoted(decl.name) .. ", as " .. xname .. " does" else
                  "remove `mut` from " .. mine .. ", as " .. xname .. " declares it fixed" end)
            else
              report_at(ctx, "interface_disagrees", where, mine .. " is " .. (if s.omittable then "omittable" else "required" end) ..
                  ", but " .. xname .. " declares it " .. (if f.omittable == true then "omittable (`" .. f.name .. "?:`)" else "required" end),
                if f.omittable == true then "write `" .. f.name .. "?:` in " .. quoted(decl.name) .. ", as " .. xname .. " does" else
                  "remove the `?` after " .. quoted(f.name) .. " in " .. quoted(decl.name) .. ", as " .. xname .. " declares it required" end)
            end
          end
        end
      end
    end
  end
  return true
end

function Lower.queue_checks(ctx: Ctx, build: Build, names: {{string}})
  -- A schema's class holds the members of the class it lists as they are.
  if #build.supers == 0 or build.schema ~= nil then
    return
  end
  ctx.checks[#ctx.checks + 1] = function(): boolean
    return check_listing(ctx, build, names)
  end
end

-- Tags --------------------------------------------------------------------------------------

--- Returns the enum values of a tag `field`, or nil and a boolean indicating whether the enum is not defined yet. A
--- tag may have several values: testing for any of them selects its member, as long as no other member has that value
--- ([`check_union`]).
local function tag_values(field: Types.Field): {string}?, boolean
  local t = field.type
  if field.mut == true or field.omittable == true or not ((t.tag == "named")) or t.decl.kind ~= "enum" then
    return nil, false
  end
  local body = t.decl.body
  if body == nil then
    return nil, true
  end
  if #body.values == 0 then
    return nil, false
  end
  return body.values, false
end

--- Returns the first field of `body` with this name.
local function field_named(fields: {Types.Field}, name: string): Types.Field?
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
function Declarations.integer_enum_table(store: Store, decl: Types.Decl): {Types.Field}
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
function Declarations.reaches_table(program: Declarations.Program, module: string, decl: Types.Decl): boolean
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
function Declarations.inherited(store: Store, judge: Relation.Judge, decl: Types.Decl): {Types.Field}
  local out: mut {Types.Field} = {}
  local body = decl.body
  local kind = decl.kind
  if (kind ~= "interface" and kind ~= "record" and kind ~= "class") or body == nil or #body.supers == 0 then
    return out
  end
  local self_type = store:named(decl, identity(store, #body.tparams))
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
function Declarations.fields_of(store: Store, judge: Relation.Judge, decl: Types.Decl): {Types.Field}
  local out: mut {Types.Field} = {}
  local body = decl.body
  if body ~= nil then
    table.move(body.fields, 1, #body.fields, 1, out)
    local inherited = Declarations.inherited(store, judge, decl)
    table.move(inherited, 1, #inherited, #out + 1, out)
  end
  return out
end

--- Returns the names a value of record or class `decl` may hold: its own fields, fields inherited from listed
--- interfaces, and its methods (which class values hold, not record values).
function Declarations.names_held(store: Store, judge: Relation.Judge, decl: Types.Decl): {string: boolean}
  local out: mut {string: boolean} = {}
  for _, f in ipairs(Declarations.fields_of(store, judge, decl)) do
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
function Declarations.presence_field(store: Store, judge: Relation.Judge, records: {Named}, r: Named): string?
  local fields = Declarations.fields_of(store, judge, r.decl)
  local others: mut {{string: boolean}} = {}
  local fields_of_others: mut {{Types.Field}} = {}
  for _, m in ipairs(records) do
    if m ~= r then
      others[#others + 1] = Declarations.names_held(store, judge, m.decl)
      fields_of_others[#fields_of_others + 1] = Declarations.fields_of(store, judge, m.decl)
    end
  end
  local function enum_typed(t?: Type): boolean
    return t ~= nil and (t.tag == "named") and t.decl.kind == "enum"
  end
  for _, f in ipairs(fields) do
    local everywhere = f.name ~= "" and enum_typed(f.type)
    for _, of_m in ipairs(fields_of_others) do
      local g = field_named(of_m, f.name)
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
    if f.name ~= "" and f.mut ~= true and f.omittable ~= true and not nilable(t) and t.tag ~= "any" and t.tag ~= "var" and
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

--- Checks that the records of a union have a tag. Returns false where a body is not defined yet.
local function check_union(ctx: Ctx, site: UnionSite): boolean
  local records: mut {Named} = {}
  for _, m in ipairs(site.type.members) do
    if (m.tag == "named") and m.decl.kind == "record" then
      records[#records + 1] = m
    end
  end
  if #records < 2 then
    return true
  end
  -- The fields of each record, including those inherited from listed interfaces ([`Declarations.inherited`]).
  local fields_of: mut {Decl: {Types.Field}} = {}
  for _, r in ipairs(records) do
    if r.decl.body == nil then
      return false
    end
    local ok, why = pcall(function()
      fields_of[r.decl] = Declarations.fields_of(ctx.store, ctx.program.judge, r.decl)
    end)
    if not ok then
      if undefined_message(why) then
        return false
      end
      error(why, 0)
    end
  end
  -- The members are told in the order their declarations were made, which is the order they are written in a module.
  local position: mut {Decl: integer} = {}
  for i, d in ipairs(ctx.store.list) do
    position[d] = i
  end
  table.sort(records, function(a: Named, b: Named): boolean
    local pa, pb = position[a.decl] or 0, position[b.decl] or 0
    if pa ~= pb then
      return pa < pb
    end
    return Types.display(a, site.names) < Types.display(b, site.names)
  end)
  local function own_names(r: Named): {string}
    local out: mut {string} = {}
    local body = r.decl.body
    if body ~= nil then
      for _, tp in ipairs(body.tparams) do
        out[#out + 1] = tp.name
      end
    end
    return out
  end
  local function shown_of(r: Named): string
    return quoted(Types.display(r, site.names))
  end
  local first_record = records[1]
  assert(first_record, "`records` holds at least two records here")
  local first_fields = fields_of[first_record.decl] or {}
  -- A name every record has as a tag, and the way the best one fails.
  local failure = ""
  local blamed = ""
  local shared = false
  for _, candidate in ipairs(first_fields) do
    -- An empty name is not a tag ([`Declarations.presence_field`]).
    if candidate.name == "" then
      continue
    end
    local values: mut {string: Named} = {}
    local good = true
    local why = ""
    local everywhere = true
    for _, r in ipairs(records) do
      if field_named(fields_of[r.decl] or {}, candidate.name) == nil then
        everywhere = false
      end
    end
    shared = shared or everywhere
    for _, r in ipairs(records) do
      local f = field_named(fields_of[r.decl] or {}, candidate.name)
      if f == nil then
        good = false
        why = shown_of(r) .. " has no field " .. quoted(candidate.name)
        break
      end
      local own, waiting = tag_values(f)
      if waiting then
        return false
      end
      if own == nil then
        good = false
        why = "the field " .. quoted(candidate.name) .. " of " .. shown_of(r) .. " is " ..
          (if f.mut == true then "`mut`" elseif f.omittable == true then "omittable" else "typed " .. quoted(Types.display(f.type, { own_names(r) })) end) ..
          ", and a tag is a fixed field typed by a string literal or one enum"
        break
      end
      for _, value in ipairs(own) do
        local other = values[value]
        if other ~= nil and other ~= r then
          good = false
          why = "both " .. shown_of(other) .. " and " .. shown_of(r) .. " have " ..
            quoted(candidate.name) .. " = " .. string.format("%q", value)
          break
        end
        values[value] = r
      end
      if not good then
        break
      end
    end
    if good then
      return true
    end
    if failure == "" or candidate.name == "kind" or candidate.name == "type" or candidate.name == "tag" then
      failure = why
      blamed = candidate.name
    end
  end
  -- Otherwise, each record may be identified by a presence field ([`Declarations.presence_field`]), as long as no
  -- other member is a table.
  local present = true
  for _, m in ipairs(site.type.members) do
    if m.tag == "array" or m.tag == "map" or m.tag == "any" or m.tag == "var" or
        ((m.tag == "named") and (m.value or (m.decl.kind ~= "record" and m.decl.kind ~= "enum" and
            m.decl.kind ~= "integer_enum" and m.decl.kind ~= "userdata"))) then
      present = false
    end
  end
  -- Beside another table, a record's own field cannot identify it.
  local alone = present
  local unmarked: Named? = nil
  for _, r in ipairs(records) do
    if Declarations.presence_field(ctx.store, ctx.program.judge, records, r) == nil then
      present = false
      unmarked = unmarked or r
    end
  end
  if present then
    return true
  end
  for _, r in ipairs(records) do
    if tainted(ctx, r) then
      return true
    end
  end
  local listed: mut {string} = {}
  for i, r in ipairs(records) do
    listed[i] = shown_of(r)
  end
  local shown = Types.display(site.type, site.names)
  local reason = if failure ~= "" and shared then "; the closest, " .. quoted(blamed) .. ", fails because " .. failure else
    "; they share no field" end
  report_at(ctx, "untagged_union", site.node, "the union " .. quoted(shown) .. " holds " .. tostring(#records) ..
      " records that have no tag" .. reason,
    "give " .. table.concat(listed, ", ") .. " a fixed field of the same name, typed by a string literal of its own in each " ..
      "(`kind: \"a\"`) or by an enum with values different in each, so that `x.kind == \"...\"` tells them apart" .. (if alone then
        "; or give each a required field no other declares" .. (if unmarked ~= nil then " (" .. shown_of(unmarked) ..
            " has none)" else "" end) .. ", so that `x.<field> ~= nil` does" else "" end),
    { shown })
  return true
end

-- Instances ---------------------------------------------------------------------------------

--- Collects the requirements on a declaration's or alias's type parameters: every place a type parameter is an array
--- element, a map value, or an argument to another declaration that may have its own requirements.
local function scan_requires(roots: {Type}): Requires
  local req: Requires = { dense = {}, flows = {} }
  local seen: mut {string: boolean} = {}
  local function walk(t: Type, level: integer)
    if t.open <= level then
      return
    end
    local mark = tostring(t.id) .. ":" .. tostring(level)
    if seen[mark] == true then
      return
    end
    seen[mark] = true
    if (t.tag == "array") then
      local e = t.element
      if (e.tag == "var") and e.depth == level then
        req.dense[e.index + 1] = true
      end
      walk(e, level)
    elseif (t.tag == "map") then
      local k, v = t.key, t.value
      if (v.tag == "var") and v.depth == level then
        req.dense[v.index + 1] = true
      end
      walk(k, level)
      walk(v, level)
    elseif (t.tag == "named") then
      for i, a in ipairs(t.args) do
        if (a.tag == "var") and a.depth == level then
          req.flows[#req.flows + 1] = { to = t.decl, from = a.index, into = i - 1 }
        end
        walk(a, level)
      end
    elseif (t.tag == "union") then
      for _, m in ipairs(t.members) do
        walk(m, level)
      end
    elseif (t.tag == "fn") then
      local inner = level + (if #t.tparams > 0 then 1 else 0 end)
      for _, part in ipairs(Types.parts(t)) do
        walk(part, inner)
      end
    end
  end
  for _, root in ipairs(roots) do
    walk(root, 0)
  end
  return req
end

--- Returns the requirements on `decl`'s type parameters, or nil if `decl` has no body yet.
local function requires_of(program: Program, decl: Decl): Requires?
  local held = program.requires[decl]
  if held ~= nil then
    return held
  end
  local body = decl.body
  if body == nil then
    return nil
  end
  local roots: mut {Type} = {}
  for _, f in ipairs(body.fields) do
    roots[#roots + 1] = f.type
  end
  for _, m in ipairs(body.methods) do
    roots[#roots + 1] = m.type
  end
  for _, s in ipairs(body.supers) do
    roots[#roots + 1] = s
  end
  local made = scan_requires(roots)
  local part = body.array
  if part ~= nil and (part.tag == "var") and part.depth == 0 then
    made.dense[part.index + 1] = true
  end
  if part ~= nil then
    local extra = scan_requires({ part })
    for i, flow in ipairs(extra.flows) do
      made.flows[#made.flows + 1] = flow
      local _ = i
    end
  end
  program.requires[decl] = made
  return made
end

--- Whether 0-based parameter `index` in `req` must be dense, or nil if a declaration it passes the parameter to has
--- no body yet. A key is a `Key` bound.
local function must_be_dense(program: Program, req: Requires, index: integer,
                             seen: mut {Decl: mut {string: boolean}}): boolean?
  if req.dense[index + 1] == true then
    return true
  end
  for _, flow in ipairs(req.flows) do
    if flow.from == index then
      local marks: mut {string: boolean} = seen[flow.to] or {}
      seen[flow.to] = marks
      local mark = tostring(flow.into)
      if marks[mark] ~= true then
        marks[mark] = true
        local theirs = requires_of(program, flow.to)
        if theirs == nil then
          return nil
        end
        local r = must_be_dense(program, theirs, flow.into, seen)
        if r == nil or r then
          return r
        end
      end
    end
  end
  return false
end

--- Returns whether `argument` is a subtype of the interface `bound`, or nil if a declaration named by either has no
--- body yet.
local function bound_met(ctx: Ctx, argument: Type, bound: Type): boolean?
  local answer: mut {boolean} = {}
  local ok, why = pcall(function()
    answer[1] = ctx.program.judge:subtype(argument, bound)
  end)
  if ok then
    return answer[1]
  end
  if tostring(why):find("is not defined", 1, true) == nil then
    error(why, 0)
  end
  return nil
end

--- Checks the arguments of a use against what the parameters must be.
local function check_use(ctx: Ctx, use: Use): boolean
  local program = ctx.program
  local req: Requires?
  local name = ""
  local alias = use.alias
  local decl = use.decl
  if alias ~= nil then
    local body = alias.type
    if body == nil then
      return true
    end
    req = alias.requires
    if req == nil then
      req = scan_requires({ body })
      alias.requires = req
    end
    name = alias.name
  elseif decl ~= nil then
    req = requires_of(program, decl)
    name = decl.name
  end
  if req == nil then
    return false
  end
  local params: {Types.DeclParam} = {}
  local decl_body = if decl ~= nil then decl.body else nil end
  if alias ~= nil then
    params = alias.tparams
  elseif decl_body ~= nil then
    params = decl_body.tparams
  end
  for i, argument in ipairs(use.args) do
    if not tainted(ctx, argument) then
      local param = params[i]
      local bound = if param ~= nil then param.bound else nil end
      if bound ~= nil then
        if (argument.tag == "var") then
          -- A type parameter from the enclosing scope meets the bound through its own bound.
          local held = use.held[i]
          local met = if held ~= nil then bound_met(ctx, held, bound) else false end
          if met == nil then
            return false
          elseif not met then
            local shown = Types.display(argument, use.names)
            local wanted = Types.display(bound, use.names)
            report_at(ctx, "bound_not_met", use.node, quoted(name) .. " bounds its type parameter " .. tostring(i) .. " by " ..
                quoted(wanted) .. ", and " .. quoted(shown) .. " is a type parameter " ..
                (if held ~= nil then "bounded by " .. quoted(Types.display(held, use.names)) .. ", which is not below it" else
                  "with no bound" end),
              Types.bound_fix(shown, wanted, if held ~= nil then Types.display(held, use.names) else nil end), { shown })
          end
        end
        -- A built-in bound holds atoms, named types and type parameters. A union, optional, collection or function
        -- containing enclosing type variables meets no built-in bound, whatever those variables are.
        if Types.builtin_bound(bound) and argument.open > 0 and not (argument.tag == "var") and
            not (bound.tag == "Key" and Types.keys_a_map(argument)) and
            not (bound.tag == "Some" and Types.present(argument)) then
          local shown = Types.display(argument, use.names)
          report_at(ctx, if bound.tag == "Key" then "key_type" else "bound_not_met" end, use.node, quoted(name) ..
              " bounds its type parameter " .. tostring(i) .. " by " .. quoted(bound.tag) .. ", and " .. quoted(shown) ..
              " is not " .. Types.bound_meets(bound.tag) .. ", whatever its type parameters are",
            "pass " .. Types.bound_meets(bound.tag), { shown })
        end
        -- A type containing enclosing type variables stays unchecked until it is instantiated.
        if argument.open == 0 then
          local met = bound_met(ctx, argument, bound)
          if met == nil then
            return false
          elseif not met then
            local shown = Types.display(argument, use.names)
            if bound.tag == "Key" then
              local refused = key_refusal(argument)
              local code: Declarations.Code = if refused ~= nil then refused else "key_type" end
              report_at(ctx, code, use.node, quoted(name) .. " bounds its type parameter " .. tostring(i) .. " by `Key`, so " ..
                  quoted(shown) .. " would key a map by " .. (if code == "float_key" then "a float" else
                    key_word(argument, use.names) end),
                if code == "float_key" then "pass `integer`, and convert a float with `math.tointeger(n)` or `math.floor(n)`" else
                  "pass " .. Types.bound_meets("Key") end, { shown })
            elseif Types.builtin_bound(bound) then
              report_at(ctx, "bound_not_met", use.node, quoted(name) .. " bounds its type parameter " .. tostring(i) .. " by " ..
                  quoted(bound.tag) .. ", and " .. quoted(shown) .. (if bound.tag == "Numeric" then " is not `integer` or " ..
                      "`number`" elseif bound.tag == "Some" then " may be nil" else " is not a type whose values are all " ..
                      "numbers or all strings, nor a class that declares `__lt` and `__le`" end),
                "pass " .. Types.bound_meets(bound.tag), { shown })
            else
              local r = ctx.program.judge:refuse(argument, bound)
              local field = if r ~= nil then r.field else nil end
              local lacking = if field ~= nil then (if field.mut == true then "mut " else "" end) .. field.name ..
                  (if field.omittable == true then "?" else "" end) .. ": " .. Types.display(if field.omittable == true then
                    ctx.store:non_nil(field.type) else field.type end, use.names) else nil end
              report_at(ctx, "bound_not_met", use.node, quoted(name) .. " bounds its type parameter " .. tostring(i) .. " by " ..
                  quoted(Types.display(bound, use.names)) .. ", and " .. quoted(shown) ..
                  (if lacking ~= nil then " has no field " .. quoted(lacking) .. " as it declares" else
                    " neither lists it nor has its fields" end),
                (if lacking ~= nil then "declare `" .. lacking .. "` in " .. quoted(shown) .. ", as the interface does" else
                  "declare the fields of " .. quoted(Types.display(bound, use.names)) .. " in " .. quoted(shown) end) ..
                  ", or pass a type that has them", { shown })
            end
          end
        end
      end
      local dense = must_be_dense(program, req, i - 1, {})
      if dense == nil then
        return false
      end
      if dense and nilable(argument) then
        local shown = Types.display(argument, use.names)
        report_at(ctx, "array_of_optional", use.node, quoted(name) .. " holds its type parameter " .. tostring(i) ..
            " in an array or as the value of a map, so " .. quoted(shown) .. " would make elements that may be nil",
          "pass " .. quoted(Types.display(ctx.store:non_nil(argument), use.names)) .. ", which is not optional; an array is dense, " ..
            "and a map's missing key already returns nil", { shown })
      end
    end
  end
  return true
end

-- The walk ------------------------------------------------------------------------------------

--- Returns the parameter names written on the field that `value` names (`StandardLibrary.tostring`), if its record is
--- declared in the program. Returns nil for any other value.
local function bound_params(ctx: Ctx, value: Ast.Field): {string}?
  local head = value.object
  if not (head.kind == "Name") then return nil end
  local binding = head.binding
  if binding == nil then return nil end
  local entry = ctx.by_binding[binding]
  if entry == nil then return nil end
  local decl = entry.decl
  if decl == nil then return nil end
  local written = ctx.program.params[decl]
  if written == nil then return nil end
  return written[value.name]
end

--- Records the types of the globals declared by a `global` statement in a declaration file, along with the parameter
--- names written on each annotation or field. Each type comes from the binding's annotation, or from the record
--- fields named by its value (`global print <const> = Lib.print`), one per overload.
local function declare_values(ctx: Ctx, node: Ast.Local)
  for i, b in ipairs(node.bindings) do
    local annotation = node.types[i]
    local value = node.values[i]
    local found: mut {Type} = {}
    local named: {string}? = nil
    if annotation ~= nil then
      found[1] = ctx.types[annotation.id] or ctx.store.invalid
      named = type_param_names(annotation)
    elseif value ~= nil and (value.kind == "Field") then
      named = bound_params(ctx, value)
      local head = value.object
      local binding: integer? = nil
      if (head.kind == "Name") then
        binding = head.binding
      end
      local entry = if binding ~= nil then ctx.by_binding[binding] else nil end
      local decl = if entry ~= nil then entry.decl else nil end
      local body = if decl ~= nil then decl.body else nil end
      if body ~= nil then
        for _, f in ipairs(body.fields) do
          if f.name == value.name then
            found[#found + 1] = f.type
          end
        end
      end
    end
    if #found > 0 then
      ctx.program.values[b.name] = found
      -- Rebinding a name clears the parameter names from the previous binding.
      if named ~= nil then
        ctx.program.value_params[b.name] = named
      else
        ctx.program.value_params[b.name] = nil
      end
      ctx.info.globals = true
    end
  end
end

--- Handles `node` when the walk reaches it. Returns the nodes to walk next (or nil for all children) and whether to
--- pop a type parameter frame when leaving `node`.
local function enter(ctx: Ctx, node: Ast.Node): {Ast.Node}?, boolean
  if SKIP[node.kind] == true then
    return {}, false
  end
  if (node.kind == "Local") then
    for _, t in ipairs(node.types) do
      local _ = Lower.lower_type(ctx, t)
    end
    if ctx.decl_file and node.scope == "global" then
      declare_values(ctx, node)
    end
    return nil, false
  elseif (node.kind == "IsTest") or (node.kind == "Cast") then
    local _ = Lower.lower_type(ctx, node.type)
    return nil, false
  elseif (node.kind == "LocalFunction") or (node.kind == "Function") then
    local params = node.typeparams
    push_frame(ctx, false, params)
    if ctx.static_done[node.id] ~= true then
      local tparams = lower_bounds(ctx, params)
      lower_fn(ctx, node.fn, tparams, params)
    end
    return { node.fn.body }, true
  elseif (node.kind == "FunctionLit") then
    lower_fn(ctx, node.fn, {}, {})
    return { node.fn.body }, false
  elseif (node.kind == "Method") then
    -- Its signature was lowered with its class; its body names its own type parameters.
    push_frame(ctx, false, node.typeparams)
    return { node.body }, true
  elseif node.kind == "Record" or node.kind == "Interface" or node.kind == "Class" then
    return enter_declaration(ctx, node), true
  elseif (node.kind == "Enum") then
    enter_enum(ctx, node)
    return {}, false
  elseif (node.kind == "Alias") then
    local entry = ctx.entry_of[node.id]
    local alias = if entry ~= nil then entry.alias else nil end
    if alias ~= nil then
      ensure_alias(ctx, alias)
    end
    return {}, false
  elseif node.kind == "Import" then
    return {}, false
  end
  return nil, false
end

--- Lowers every annotation and declaration of the module.
local function walk(ctx: Ctx)
  local nodes: mut {Ast.Node} = { ctx.input.chunk }
  local leaves: mut {boolean} = { false }
  local kids = ctx.kids
  local held = 0
  local function collect(child: Ast.Node)
    held = held + 1
    kids[held] = child
  end
  while #nodes > 0 do
    local node, leaving = nodes[#nodes], leaves[#leaves]
    nodes[#nodes] = nil
    leaves[#leaves] = nil
    if leaving == true then
      pop_frame(ctx)
    else
      local given, framed = enter(ctx, node)
      if framed then
        nodes[#nodes + 1], leaves[#leaves + 1] = node, true
      end
      if given ~= nil then
        for i = #given, 1, -1 do
          local kid = assert(given[i], "`i` runs over the indexes of `given`")
          nodes[#nodes + 1], leaves[#leaves + 1] = kid, false
        end
      else
        held = 0
        Ast.children(node, collect)
        for i = held, 1, -1 do
          local kid = assert(kids[i])
          nodes[#nodes + 1], leaves[#leaves + 1] = kid, false
        end
      end
    end
  end
  ctx.kids = {}
end

-- The program ---------------------------------------------------------------------------------

local function new_ctx(program: Program, input: Declarations.Input, lowering: boolean): Ctx
  local info = program.modules[input.module]
  if info == nil then
    info = { name = input.module, lowered = false, globals = false, errors = {} }
    program.modules[input.module] = info
  end
  return {
    program = program, store = program.store, input = input, module = input.module, filename = input.filename,
    tokens = input.chunk.tokens, scoped = input.scoped, decl_file = input.dialect == "decl", info = info,
    frames = {}, entry_of = {}, by_binding = {}, types = {}, decls = {}, aliases = {}, errors = info.errors,
    unions = {}, uses = {}, tainted = {}, alias_depth = 0, collections = 0, kids = {}, lowering = lowering, checks = {},
    bounds = {}, unbounded = {}, statics = {}, static_done = {}, extended = {}, taken = {},
  }
end

--- Returns a copy of `errors` sorted in source order.
local function in_order(errors: {Error}): {Error}
  local keyed: {{Error | integer}} = {}
  local out: mut {Error} = {}
  for i, e in ipairs(errors) do
    out[i] = e
  end
  local position: mut {Error: integer} = {}
  for i, e in ipairs(out) do
    position[e] = i
  end
  table.sort(out, function(a: Error, b: Error): boolean
    if a.offset ~= b.offset then
      return a.offset < b.offset
    end
    local pa, pb = position[a], position[b]
    assert(pa ~= nil and pb ~= nil, "`position` holds every error of `out`, which `sort` compares")
    return pa < pb
  end)
  local _ = keyed
  return out
end

--- Runs checks waiting on a declaration until no more can run.
local function retry_waiting(program: Program)
  local progress = true
  while progress do
    progress = false
    local kept: mut {Declarations.Waiting} = {}
    for _, w in ipairs(program.waiting) do
      if w.run() then
        progress = true
      else
        kept[#kept + 1] = w
      end
    end
    program.waiting = kept
  end
end

--- Returns whether `module` (or an enclosing module before `@`, which marks a declaration inside a body) is in
--- `held`.
local function owner_in(held: {string: boolean}, module: string): boolean
  if held[module] == true then
    return true
  end
  local at = module:find("@", 1, true)
  while at ~= nil do
    if held[module:sub(1, at - 1)] == true then
      return true
    end
    at = module:find("@", at + 1, true)
  end
  return false
end

function Declarations.forget(self: Program, modules: {string}): boolean
  local held: mut {string: boolean} = {}
  for _, name in ipairs(modules) do
    held[name] = true
    local info = self.modules[name]
    if info ~= nil then
      if info.globals then
        return false
      end
      held[info.name] = true
    end
  end
  for name, info in pairs(self.modules) do
    if held[info.name] == true then
      if info.globals then
        return false
      end
      held[name] = true
    end
  end
  local dead: mut {Decl} = {}
  local gone: mut {Decl: boolean} = {}
  for _, decl in ipairs(self.store:declarations()) do
    if owner_in(held, decl.module) then
      dead[#dead + 1] = decl
      gone[decl] = true
    end
  end
  for name in pairs(held) do
    self.modules[name] = nil
  end
  for key, entry in pairs(self.entries) do
    -- The entry of a type taken in from an extended module has the name of this one in its key alone.
    if owner_in(held, entry.module) or owner_in(held, key:match("^[^\0]*") or "") then
      self.entries[key] = nil
    end
  end
  for decl in pairs(gone) do
    self.requires[decl] = nil
    self.statics[decl] = nil
    self.absent[decl] = nil
    self.params[decl] = nil
  end
  local kept: mut {Declarations.Waiting} = {}
  for _, w in ipairs(self.waiting) do
    if not owner_in(held, w.module) then
      kept[#kept + 1] = w
    end
  end
  self.waiting = kept
  Types.forget(self.store, dead)
  return true
end

--- Lowers `ctx`'s module, which is already declared with its export found.
local function lower_declared(ctx: Ctx): Declarations.Lowered
  local program = ctx.program
  collect_statics(ctx)
  walk(ctx)
  if not ctx.decl_file then
    note_absent(ctx)
  end
  local export = ctx.info.export
  if export == nil or export.instance == true then
    ctx.info.value = find_value(ctx)
  end
  for _, site in ipairs(ctx.unions) do
    ctx.checks[#ctx.checks + 1] = function(): boolean
      return check_union(ctx, site)
    end
  end
  for _, use in ipairs(ctx.uses) do
    ctx.checks[#ctx.checks + 1] = function(): boolean
      return check_use(ctx, use)
    end
  end
  ctx.info.lowered = true
  for _, check in ipairs(ctx.checks) do
    if not check() then
      program.waiting[#program.waiting + 1] = { module = ctx.module, run = check }
    end
  end
  ctx.checks = {}
  retry_waiting(program)
  return {
    module = ctx.module, errors = in_order(ctx.errors), decls = ctx.decls, types = ctx.types, aliases = ctx.aliases,
    export = ctx.info.export, entries = ctx.by_binding, extended = ctx.extended,
  }
end

--- The program [`Declarations.new`] makes.
local class Made is Declarations.Program
  function declare(self, input: Declarations.Input)
    local ctx = new_ctx(self, input, false)
    declare_all(ctx)
    local info = ctx.info
    info.export = find_export(ctx)
    ctx.kids = {}
  end

  function lower(self, input: Declarations.Input): Declarations.Lowered
    return assert(self:lower_circle({ input })[1])
  end

  function lower_circle(self, inputs: {Declarations.Input}): {Declarations.Lowered}
    local ctxs: mut {Ctx} = {}
    for _, input in ipairs(inputs) do
      local existing = self.modules[input.module]
      if existing ~= nil and existing.lowered then
        error("declarations: the module " .. input.module .. " was lowered already", 2)
      end
    end
    for _, input in ipairs(inputs) do
      local ctx = new_ctx(self, input, true)
      declare_all(ctx)
      ctxs[#ctxs + 1] = ctx
    end
    -- A module's export may be a value of a type another module exports (`local x: Mod.Type = ...`), which must be
    -- found first. Each pass resolves one more link in such a chain until a pass finds none.
    local found: boolean
    repeat
      found = false
      for _, ctx in ipairs(ctxs) do
        if ctx.info.export == nil then
          local export = find_export(ctx)
          ctx.info.export = export
          found = found or export ~= nil
        end
      end
    until not found or #ctxs == 1
    for _, ctx in ipairs(ctxs) do
      extend_types(ctx)
    end
    local out: mut {Declarations.Lowered} = {}
    for i, ctx in ipairs(ctxs) do
      out[i] = lower_declared(ctx)
    end
    return out
  end

  function alias(self, name: string, module: string)
    local info = self.modules[module]
    if info ~= nil and self.modules[name] == nil then
      self.modules[name] = info
    end
  end

  function errors(self, module: string): {Error}
    local info = self.modules[module]
    if info == nil then
      return {}
    end
    return in_order(info.errors)
  end

  function unsettled(self): integer
    return #self.waiting
  end

  function scope_globals(self): {string: Scopes.Global}
    local out: mut {string: Scopes.Global} = {}
    for name, entry in pairs(self.globals) do
      local decl = entry.decl
      local both = decl ~= nil and (decl.kind == "record" or decl.kind == "class" or decl.kind == "userdata")
      out[name] = { space = if both then "both" else "type" end, const = false }
    end
    return out
  end
end

function Declarations.new(store?: Store, library?: {string: boolean}): Program
  local s = store or Types.new()
  local program: Made = {
    store = s, judge = Relation.new(s), modules = {}, entries = {}, globals = {}, waiting = {}, requires = {}, library = library or {}, values = {}, statics = {}, absent = {}, params = {}, value_params = {}, provider = nil,
  }
  return program
end

function Declarations.layer(base: Program): Program
  if #base.waiting > 0 then
    error("declarations: a program with checks waiting is not layered on", 2)
  end
  local s = Types.layer(base.store)
  -- Copies of `base`'s maps for the layered program to write to, leaving `base` unchanged.
  local modules: mut {string: Module} = {}
  for k, v in pairs(base.modules) do
    modules[k] = v
  end
  local entries: mut {string: Entry} = {}
  for k, v in pairs(base.entries) do
    entries[k] = v
  end
  local globals: mut {string: Entry} = {}
  for k, v in pairs(base.globals) do
    globals[k] = v
  end
  local requires: mut {Decl: Requires} = {}
  for k, v in pairs(base.requires) do
    requires[k] = v
  end
  local values: mut {string: {Type}} = {}
  for k, v in pairs(base.values) do
    values[k] = v
  end
  local statics: mut {Decl: mut {string: Types.Field}} = {}
  for k, v in pairs(base.statics) do
    statics[k] = v
  end
  local absent: mut {Decl: mut {string: boolean}} = {}
  for k, v in pairs(base.absent) do
    absent[k] = v
  end
  local params: mut {Decl: {string: {string}}} = {}
  for k, v in pairs(base.params) do
    params[k] = v
  end
  local value_params: mut {string: {string}} = {}
  for k, v in pairs(base.value_params) do
    value_params[k] = v
  end
  local program: Made = {
    store = s, judge = Relation.new(s), modules = modules, entries = entries, globals = globals, waiting = {},
    requires = requires, library = base.library, values = values, statics = statics,
    absent = absent, params = params, value_params = value_params, provider = nil,
  }
  return program
end

return Declarations
