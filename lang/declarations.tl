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
local Array = require("cosmic.array")
local Map = require("cosmic.map")
local Ast = require("lang.ast")
local Relation = require("lang.relation")
local Scopes = require("lang.scopes")
local Types = require("lang.types")

local type Type = Types.Type
local type Named = Types.Named
local type Store = Types.Store
local type Decl = Types.Decl
local Declared = require("lang.declared")
local DeclarationState = require("lang.declaration_state")
local Lower = require("lang.declaration_lower")
local DeclarationChecks = require("lang.declaration_checks")
local DeclarationMembers = require("lang.declaration_members")
local type Build = DeclarationState.Build
local type Ctx = DeclarationState.Ctx

local record Declarations
  --- What an error is, so that a reader does not parse its `msg`.
  type Code = Declared.Code
  --- An error: the scope builder's, with the types it is about.
  type Error = Declared.Error
  --- The rule behind a code.
  type Row = Declared.Row
  --- A declaration as the program knows it.
  type Entry = Declared.Entry
  --- An alias, and the type it names once lowered.
  type AliasInfo = Declared.AliasInfo
  --- What a declaration asks of the arguments of its instances.
  type Requires = Declared.Requires
  --- A module to lower.
  type Input = Declared.Input
  --- What lowering a module made.
  type Lowered = Declared.Lowered
  --- A module as the program knows it.
  type Module = Declared.Module
  --- A check that waits for the declarations it reads.
  type Waiting = Declared.Waiting
  --- Declares a module the program lacks, and returns whether it did.
  type Provider = Declared.Provider
  --- The store and what every module lowered into it.
  type Program = Declared.Program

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

  --- Returns whether a value may be the table of `decl`, a declaration.
  reaches_table: function(program: Program, module: string, decl: Types.Decl): boolean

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

local base_of <const> = Ast.base

local DECL_KINDS <const>: {string: Types.DeclKind} = {
  Record = "record", Interface = "interface", Class = "class", Enum = "enum",
}

local type AliasInfo = Declared.AliasInfo
local type Entry = Declared.Entry
local type Error = Declared.Error
local type Program = Declared.Program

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

--- The kind of declaration a node makes: a record with a `userdata` member is a userdata record.
local function decl_kind(node: Ast.Node): Types.DeclKind?
  if node.kind == "Record" then
    for _, m in ipairs(DeclarationState.members_of(node)) do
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
  local binding = DeclarationState.name_of(node)
  if binding == nil or binding.name == "" then
    return nil
  end
  local name = binding.name
  local module = place.module
  local names = Array.copy(place.names)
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
    elseif seen[DeclarationState.entry_key(module, names)] == true then
      module = ctx.module .. "@" .. tostring(base_of(node).id)
      top = false
    end
  end
  local key = DeclarationState.entry_key(module, names)
  seen[key] = true
  local entry: Entry = { module = module, names = names }
  local kind = decl_kind(node)
  if kind ~= nil then
    local arity = #DeclarationState.typeparams_of(node)
    local made: mut {Decl} = {}
    local ok, _ = pcall(function()
      made[1] = ctx.store:declare(kind, module, names, arity)
    end)
    if not ok then
      -- The scope builder has said that a primitive's name is no name for a type.
      if ctx.lowering and Scopes.primitives[name] ~= true then
        DeclarationState.report_at(ctx, "store_refused", node, "the type store refused the declaration " .. DeclarationState.quoted(name), "report the program")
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
        Lower.lower_alias(ctx, alias, node)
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
  if DeclarationState.scope_of(node) == "global" and place.top and #place.names == 0 and top then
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
        local members = DeclarationState.members_of(node)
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
          local imported = Lower.known_module(ctx, v.module)
          base = if imported ~= nil then imported.export else nil end
        end
        if base ~= nil then
          local names = Array.copy(base.names)
          for i = 2, #annotation.path do
            names[#names + 1] = assert(annotation.path[i])
          end
          local entry = ctx.program.entries[DeclarationState.entry_key(base.module, names)]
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

--- Lowers the signature of `function R.m(...)`, which stands outside the declaration `R`. Its type parameters are the
--- only binder, and no enclosing type parameter is in scope. Returns its function type, or `invalid` if a parameter
--- has no type.
local function lower_static(ctx: Ctx, f: Ast.Function): Type
  local saved = ctx.frames
  ctx.frames = {}
  DeclarationState.push_frame(ctx, false, f.typeparams)
  local tparams = Lower.lower_bounds(ctx, f.typeparams)
  DeclarationMembers.lower_fn(ctx, f.fn, tparams, f.typeparams)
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
        if known ~= true and f.omittable ~= true and not Declared.nilable(f.type) then
          local names: mut {string: boolean} = ctx.program.absent[decl] or {}
          names[f.name] = known == nil
          ctx.program.absent[decl] = names
        end
      end
    end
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
  local params = DeclarationState.typeparams_of(node)
  DeclarationState.push_frame(ctx, true, params)
  local build: Build = {
    node = node, decl = decl, self_type = store:named(decl, Declared.identity(store, #params)), tparams = {},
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
  local extended = DeclarationMembers.lower_supers(ctx, build, supers)
  if (node.kind == "Class") and node.schema ~= nil then
    DeclarationMembers.schema_body(ctx, build, node)
  end
  if (node.kind == "Record") then
    local array = node.array
    if array ~= nil then
      local part = Lower.lower_type(ctx, array)
      if (part.tag == "array") then
        build.array = part.element
        build.array_mut = part.mut
      elseif (part.tag == "map") then
        DeclarationState.report_at(ctx, "array_part_map", array, DeclarationState.quoted(build.decl.name) .. " is declared `is " .. Types.display(part) ..
            "`, which makes it a map, and the array part of a record is a `{T}`",
          "write `is {T}` for an array part, or declare the fields of " .. DeclarationState.quoted(build.decl.name) .. " and a field of type " ..
            DeclarationState.quoted(Types.display(part)) .. " for the keyed data")
      end
    end
  end
  local kids: mut {Ast.Node} = {}
  local written_params: mut {string: {string}} = {}
  for _, m in ipairs(DeclarationState.members_of(node)) do
    if (m.kind == "FieldDecl") then
      DeclarationMembers.lower_field(ctx, build, m)
      local written = m.type
      if (written.kind == "TypeFunction") and written_params[m.name.name] == nil then
        local names: mut {string} = {}
        for _, p in ipairs(written.params) do
          if not p.variadic then names[#names + 1] = p.name or "" end
        end
        written_params[m.name.name] = names
      end
    elseif (m.kind == "Method") then
      DeclarationMembers.lower_method(ctx, build, m)
      kids[#kids + 1] = m
    elseif DECLARATIONS[m.kind] == true then
      kids[#kids + 1] = m
    end
  end
  if extended ~= nil then
    DeclarationMembers.extend(ctx, build, extended, written_params)
  end
  -- A `function R.m(...)` statement adds the fixed field `m` to `R` when used as a value. If `R` already declares
  -- `m`, the statement implements that field. An instance of `R` has no such field.
  for _, f in ipairs(ctx.statics[decl] or {}) do
    local name = assert(f.path[2], "`collect_statics` keeps the functions whose path has two names").text
    if build.schema ~= nil then
      DeclarationState.report_at(ctx, "schema_member", f, "the function " .. DeclarationState.quoted(decl.name .. "." .. name) .. " is written into the " ..
          "schema " .. DeclarationState.quoted(decl.name) .. ", whose handles have the methods of `cosmic.sqlite`'s Handle alone and " ..
          "whose value is `Sqlite.schema` of its DDL, so neither reaches it",
        "write a function that takes the handle: `local function " .. name .. "(db: " .. decl.name .. ", ...)`")
    elseif decl.kind == "class" and DeclarationMembers.metamethod_name(name) then
      DeclarationState.report_at(ctx, "class_metamethod", f, "the function " .. DeclarationState.quoted(decl.name .. "." .. name) .. " is a name Lua reads as a " ..
          "metamethod of the values of " .. DeclarationState.quoted(decl.name) .. ", and `__close`, `__gc`, `__tostring`, `__lt` and `__le` are written as methods",
        "rename " .. DeclarationState.quoted(name) .. ", or write it as a method inside the class")
    elseif decl.kind == "class" and build.overloads[name] ~= nil then
      local first = build.first_of[name]
      assert(first, "`overloads` and `first_of` are written together, so `first_of` holds every name `overloads` does")
      DeclarationState.report_at(ctx, "repeated_field", f, DeclarationState.quoted(name) .. " is declared twice in " .. DeclarationState.quoted(decl.name) .. ": a function " ..
          DeclarationState.quoted(decl.name .. "." .. name) .. " and a field or method of its values",
        "rename the function or the member: a class's fields, methods and functions share one namespace, since the " ..
          "table of its methods holds them all", nil, DeclarationState.place_of(ctx, first))
    elseif build.overloads[name] == nil then
      build.overloads[name] = false
      build.first_of[name] = f
      local named: mut {string: Types.Field} = ctx.program.statics[decl] or {}
      named[name] = { name = name, type = lower_static(ctx, f), mut = false, omittable = false,
        params = DeclarationMembers.fn_param_names(f.fn) }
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
        local named = Lower.resolve_entry(ctx, m.type)
        local held = if named ~= nil then named.decl else nil end
        local held_body = if held ~= nil then held.body else nil end
        -- A record declared inside a function is in a module of its own (`name@id`), in the file of the schema.
        local file = false
        if held ~= nil then
          file = Declared.module_of_file(held.module) == Declared.module_of_file(decl.module)
        end
        local given = ctx.program.statics[decl] or {}
        if held ~= nil and held_body ~= nil and held_body.schema ~= nil and file and given[m.name.name] ~= nil then
          DeclarationState.report_at(ctx, "repeated_field", m, DeclarationState.quoted(m.name.name) .. " is declared twice in " .. DeclarationState.quoted(decl.name) ..
              ": a function " .. DeclarationState.quoted(decl.name .. "." .. m.name.name) .. " and the schema the record names",
            "rename the function or the type: the table of " .. DeclarationState.quoted(decl.name) .. " holds the schema's value under " ..
              "the type's name")
        elseif held ~= nil and held_body ~= nil and held_body.schema ~= nil and file then
          local statics = Map.copy(given)
          statics[m.name.name] = { name = m.name.name, type = store:named(held, {}, true), mut = false, omittable = false }
          ctx.program.statics[decl] = statics
        end
      end
    end
  end
  if node.kind == "Interface" or node.kind == "Record" or node.kind == "Class" then
    DeclarationMembers.finish_build(ctx, build, DeclarationState.binder_names(ctx.frames))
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
      DeclarationState.report_at(ctx, "repeated_value", v, "the member " .. DeclarationState.quoted(v.value) .. " of the integer enum " .. DeclarationState.quoted(decl.name) ..
          " has the name of a function of its table", "rename the member: the table's " .. DeclarationState.quoted("of") .. " and " ..
          DeclarationState.quoted("name") .. " are its functions", nil)
    elseif held ~= nil and n ~= nil then
      DeclarationState.report_at(ctx, "repeated_value", v, "the member " .. DeclarationState.quoted(v.value) .. " is written twice in the integer enum " ..
          DeclarationState.quoted(decl.name), "remove the second " .. DeclarationState.quoted(v.value) .. ", or give it a name of its own", nil,
        DeclarationState.place_of(ctx, held))
    elseif held ~= nil then
      DeclarationState.report_at(ctx, "repeated_value", v, "the value " .. DeclarationState.quoted(v.value) .. " is written twice in the enum " .. DeclarationState.quoted(decl.name),
        "remove the second " .. DeclarationState.quoted(v.value) .. ": an enum is the set of its values", nil, DeclarationState.place_of(ctx, held))
    elseif same ~= nil and n ~= nil then
      DeclarationState.report_at(ctx, "repeated_value", v, "the members " .. DeclarationState.quoted(same.value) .. " and " .. DeclarationState.quoted(v.value) ..
          " of the integer enum " .. DeclarationState.quoted(decl.name) .. " are both " .. tostring(n),
        "give " .. DeclarationState.quoted(v.value) .. " an integer of its own: a value of the enum names one member", nil, DeclarationState.place_of(ctx, same))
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
    DeclarationState.report_at(ctx, "store_refused", node, "the type store refused the enum " .. DeclarationState.quoted(decl.name) .. ": " .. tostring(why),
      "report the program")
  end
end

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
      named = DeclarationMembers.type_param_names(annotation)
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
    DeclarationState.push_frame(ctx, false, params)
    if ctx.static_done[node.id] ~= true then
      local tparams = Lower.lower_bounds(ctx, params)
      DeclarationMembers.lower_fn(ctx, node.fn, tparams, params)
    end
    return { node.fn.body }, true
  elseif (node.kind == "FunctionLit") then
    DeclarationMembers.lower_fn(ctx, node.fn, {}, {})
    return { node.fn.body }, false
  elseif (node.kind == "Method") then
    -- Its signature was lowered with its class; its body names its own type parameters.
    DeclarationState.push_frame(ctx, false, node.typeparams)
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
      Lower.ensure_alias(ctx, alias)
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
      DeclarationState.pop_frame(ctx)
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

local function new_ctx(program: Program, input: Declared.Input, lowering: boolean): Ctx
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
  local out = Array.copy(errors)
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
    local kept: mut {Declared.Waiting} = {}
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
  local kept: mut {Declared.Waiting} = {}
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
local function lower_declared(ctx: Ctx): Declared.Lowered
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
      return DeclarationChecks.check_union(ctx, site)
    end
  end
  for _, use in ipairs(ctx.uses) do
    ctx.checks[#ctx.checks + 1] = function(): boolean
      return DeclarationChecks.check_use(ctx, use)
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
local class Made is Declared.Program
  function declare(self, input: Declared.Input)
    local ctx = new_ctx(self, input, false)
    declare_all(ctx)
    local info = ctx.info
    info.export = find_export(ctx)
    ctx.kids = {}
  end

  function lower(self, input: Declared.Input): Declared.Lowered
    return assert(self:lower_circle({ input })[1])
  end

  function lower_circle(self, inputs: {Declared.Input}): {Declared.Lowered}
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
      DeclarationMembers.extend_types(ctx)
    end
    local out: mut {Declared.Lowered} = {}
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
  local modules = Map.copy(base.modules)
  local entries = Map.copy(base.entries)
  local globals = Map.copy(base.globals)
  local requires = Map.copy(base.requires)
  local values = Map.copy(base.values)
  local statics = Map.copy(base.statics)
  local absent = Map.copy(base.absent)
  local params = Map.copy(base.params)
  local value_params = Map.copy(base.value_params)
  local program: Made = {
    store = s, judge = Relation.new(s), modules = modules, entries = entries, globals = globals, waiting = {},
    requires = requires, library = base.library, values = values, statics = statics,
    absent = absent, params = params, value_params = value_params, provider = nil,
  }
  return program
end

Declarations.codes = Declared.codes
Declarations.catalog = Declared.catalog
Declarations.module_of_file = Declared.module_of_file
Declarations.module_of = Declared.module_of
Declarations.parameter_names = Declared.parameter_names
Declarations.told_apart = Declared.told_apart
Declarations.close_is_callable = Declared.close_is_callable
Declarations.integer_enum_table = Declared.integer_enum_table
Declarations.reaches_table = Declared.reaches_table
Declarations.inherited = Declared.inherited
Declarations.fields_of = Declared.fields_of
Declarations.names_held = Declared.names_held
Declarations.presence_field = Declared.presence_field

return Declarations
