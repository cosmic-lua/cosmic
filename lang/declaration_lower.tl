--- Lowers a written type to a type of the store, for [`lang.declarations`]: names and their arguments, aliases,
--- functions, arrays, maps and unions.

local Array = require("cosmic.array")
local Ast = require("lang.ast")
local Generics = require("lang.generics")
local Lexer = require("lang.lexer")
local Relation = require("lang.relation")
local Scopes = require("lang.scopes")
local Types = require("lang.types")
local type Type = Types.Type
local MAX_DEPTH <const> = Types.max_depth
local Declared = require("lang.declared")
local DeclarationState = require("lang.declaration_state")
local type Ctx = DeclarationState.Ctx

--- How deeply alias lowering nests before it is called too deep.
local MAX_ALIAS_NESTING <const> = 200

local PRIMITIVES <const>: {string: Types.Atom_tag} = {
  integer = "integer", number = "number", string = "string", boolean = "boolean", any = "any", never = "never",
  Ordered = "Ordered", Numeric = "Numeric", Key = "Key", Some = "Some",
}

local type AliasInfo = Declared.AliasInfo
local type Entry = Declared.Entry
local type Module = Declared.Module

--- The steps that others call before they are written.
local record Lower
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
  local names = Array.copy(base.names)
  for _, n in ipairs(rest) do
    names[#names + 1] = n
  end
  local found = ctx.program.entries[DeclarationState.entry_key(base.module, names)]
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
    local fix = if field then "write `type " .. what .. " = ...` inside " .. DeclarationState.quoted(owner) .. ": a field is not a type" else
      "declare " .. DeclarationState.quoted(what) .. " inside " .. DeclarationState.quoted(owner) .. ", or name a type it does declare" end
    DeclarationState.report_at(ctx, "member_missing", t, DeclarationState.quoted(owner) .. " declares no type " .. DeclarationState.quoted(what) ..
        (if field then ", only a field of that name" else "" end), MOVED_TYPES[base.module .. " " .. what] or fix)
  end
  return found
end

--- Returns `module` from the program, asking the provider if needed.
function Lower.known_module(ctx: Ctx, module: string): Module?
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
function Lower.resolve_entry(ctx: Ctx, t: Ast.TypeName): Entry?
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
      local info = Lower.known_module(ctx, v.module)
      if info == nil then
        assert(head, "the scope builder resolves a type name by its first name, so one it resolved has one")
        DeclarationState.report_at(ctx, "member_missing", t, "the module " .. DeclarationState.quoted(v.module) .. " that " .. DeclarationState.quoted(head) ..
            " imports is not known to the checker",
          "import a module of the project: its declarations are what a type of it names")
        return nil
      end
      local export = info.export
      if export == nil then
        DeclarationState.report_at(ctx, "member_missing", t, "the module " .. DeclarationState.quoted(v.module) .. " returns no declaration, so " ..
            DeclarationState.quoted(table.concat(path, ".")) .. " names no type",
          "return a record, class, interface or enum from " .. DeclarationState.quoted(v.module) .. " (`return Name`), or import a module that does")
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
    DeclarationState.report_at(ctx, "member_missing", t, "no declaration file declares the type " .. DeclarationState.quoted(head),
      "declare " .. DeclarationState.quoted(head) .. " with `global` in a declaration file")
  end
  return nil
end

--- Lowers `alias`, using only its own type parameters as the binder.
function Lower.lower_alias(ctx: Ctx, alias: AliasInfo, node: Ast.TypeAlias)
  alias.state = "lowering"
  alias.collections = ctx.collections
  local saved = ctx.frames
  ctx.frames = {}
  DeclarationState.push_frame(ctx, true, node.typeparams)
  ctx.alias_depth = ctx.alias_depth + 1
  local params: mut {Types.DeclParam} = {}
  for i, p in ipairs(node.typeparams) do
    params[i] = { name = p.name.name, bound = Lower.lower_bound(ctx, p) }
  end
  local body: Type
  if ctx.alias_depth > MAX_ALIAS_NESTING then
    DeclarationState.report_at(ctx, "type_too_deep", node, "the alias " .. DeclarationState.quoted(alias.name) .. " names a chain of more than " ..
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
    if Declared.nilable(body) then
      DeclarationState.report_at(ctx, "alias_cycle", node.type, "the alias " .. DeclarationState.quoted(alias.name) .. " names itself and may be nil, " ..
          "which a name that is no optional type cannot",
        "write " .. DeclarationState.quoted(alias.name) .. "? where nil is wanted, and leave nil out of the alias")
      body = store.invalid
    end
    local whole, name = body, named
    body = DeclarationState.attempt(ctx, node, function(): Type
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
function Lower.ensure_alias(ctx: Ctx, alias: AliasInfo)
  local lower = alias.lower
  if lower ~= nil then
    -- Dropped first: it holds the syntax of the module.
    alias.lower = nil
    lower(ctx.alias_depth, ctx.collections)
  end
end

--- The `T` of a declaration that [`lower_name`] found, with its arguments lowered.
local function lower_arguments(ctx: Ctx, t: Ast.TypeName): {Type}
  local args: mut {Type} = {}
  for i, a in ipairs(t.args) do
    args[i] = Lower.lower_type(ctx, a)
  end
  return args
end

local function wrong_count(ctx: Ctx, t: Ast.TypeName, e: Entry, expected: integer)
  local name = DeclarationState.quoted(table.concat(t.path, "."))
  local given = #t.args
  local fix: string
  if expected == 0 then
    fix = "remove the type arguments: " .. name .. " takes none"
  else
    fix = "write " .. DeclarationState.quoted(table.concat(t.path, ".") .. parameter_list(e, expected)) .. ", with a type for each parameter"
  end
  DeclarationState.report_at(ctx, "type_arguments", t, name .. " takes " .. (if expected == 0 then "no type arguments" else DeclarationState.argument_count(expected) end) ..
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
    if DeclarationState.tallest(args) >= MAX_DEPTH - 1 then
      made = DeclarationState.attempt(ctx, t, function(): Type
        return store:named(decl, args)
      end)
    else
      made = store:named(decl, args)
    end
    if #args > 0 and made.tag ~= "invalid" then
      table.insert(ctx.uses, {
        node = t, decl = decl, args = args, names = DeclarationState.binder_names(ctx.frames), held = DeclarationState.held_bounds(ctx, args),
      })
    end
    return made
  end
  local alias = e.alias
  if alias == nil then
    return store.invalid
  end
  Lower.ensure_alias(ctx, alias)
  local state = alias.state
  if state == "lowering" then
    if alias.count == 0 and ctx.collections > (alias.collections or 0) then
      -- The use is in an array or a map of the alias's own body (`type Json = string | {Json}`): the alias
      -- is named, so that a type does not have to hold itself.
      local named = alias.decl or store:declare("alias", alias.module, alias.names, 0)
      alias.decl = named
      return store:named(named, {})
    end
    DeclarationState.report_at(ctx, "alias_cycle", t, "the alias " .. DeclarationState.quoted(alias.name) .. " names itself, with no declaration between",
      "declare a record for the part of " .. DeclarationState.quoted(alias.name) .. " that reaches itself: a record is a name, not an expansion" ..
        (if alias.count == 0 then ", or reach it through the elements of an array or the values of a map" else "" end))
    return store.invalid
  elseif state ~= "done" then
    DeclarationState.report_at(ctx, "member_missing", t, "the alias " .. DeclarationState.quoted(alias.name) .. " of the module " .. DeclarationState.quoted(alias.module) ..
        " is not lowered yet, so it names no type here",
      "lower " .. DeclarationState.quoted(alias.module) .. " before this module, or declare " .. DeclarationState.quoted(alias.name) .. " as a record")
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
    DeclarationState.report_at(ctx, "type_too_deep", t, DeclarationState.quoted(table.concat(t.path, ".")) .. " with these arguments nests more than " ..
        tostring(MAX_DEPTH) .. " types deep", "name a part of the arguments with a record, which a type does not unfold")
    return store.invalid
  end
  table.insert(ctx.uses, {
    node = t, alias = alias, args = args, names = DeclarationState.binder_names(ctx.frames), held = DeclarationState.held_bounds(ctx, args),
  })
  return made
end

--- Returns the type that `t` names.
function Lower.lower_name(ctx: Ctx, t: Ast.TypeName): Type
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
      DeclarationState.report_at(ctx, "type_arguments", t, DeclarationState.quoted(head) .. " takes no type arguments, not " .. tostring(#t.args),
        "remove the type arguments: " .. DeclarationState.quoted(head) .. " is a primitive type")
      return store.invalid
    end
    if Types.builtin_bound(store:atom(primitive)) then
      DeclarationState.report_at(ctx, "bound_as_type", t, DeclarationState.quoted(head) .. " is a bound of a type parameter, which no value has as its type",
        "bound a type parameter by it (`<T is " .. head .. ">`) and declare the value `T`" ..
          (if head == "Numeric" then ", or declare it `number`" else "" end))
      return store.invalid
    end
    return store:atom(primitive)
  end
  -- Named here for the fix alone: Lua's name for the type, which a program may well write.
  if #path == 1 and head == "thread" then
    DeclarationState.report_at(ctx, "thread_type", t, "`thread` is no type: a coroutine is a `Coroutine`",
      "write `Coroutine`")
    return store.invalid
  end
  local vid = ctx.scoped.resolved[t.id]
  local v = if vid ~= nil then ctx.scoped.vars[vid] else nil end
  if v ~= nil and v.kind == "typeparam" then
    if #path > 1 or #t.args > 0 then
      DeclarationState.report_at(ctx, "type_arguments", t, "the type parameter " .. DeclarationState.quoted(head) .. " takes no type arguments and has no members",
        "write " .. DeclarationState.quoted(head) .. " alone")
      return store.invalid
    end
    local var, blocked = parameter_type(ctx, v.id)
    if blocked then
      DeclarationState.report_at(ctx, "outer_type_parameter", t, DeclarationState.quoted(head) .. " is a type parameter of the code around this declaration, " ..
          "which a declaration cannot name",
        "give the declaration a type parameter of its own and pass " .. DeclarationState.quoted(head) .. " to it")
      return store.invalid
    end
    if var == nil then
      -- The binder is not among the frames: an alias is lowered on its own, with its own parameters only.
      DeclarationState.report_at(ctx, "outer_type_parameter", t, DeclarationState.quoted(head) .. " is a type parameter of the code around this declaration, " ..
          "which a declaration cannot name",
        "give the declaration a type parameter of its own and pass " .. DeclarationState.quoted(head) .. " to it")
      return store.invalid
    end
    return var
  end
  local e = Lower.resolve_entry(ctx, t)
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
  local t = if builtin ~= nil and taken == nil then builtin else Lower.lower_name(ctx, written) end
  ctx.types[written.id] = t
  if not Types.builtin_bound(t) and not (t.tag == "named" and t.decl.kind == "interface" and #t.args == 0) then
    ctx.unbounded[p.name.id] = true
    local hides = if builtin ~= nil and taken ~= nil then ctx.scoped.vars[taken] else nil end
    if t.tag ~= "invalid" then
      local by, why, instead = DeclarationState.quoted(DeclarationState.show(ctx, t)), "", ""
      if hides ~= nil then
        by = "the " .. DeclarationState.quoted(hides.name) .. " declared on line " .. tostring(Lexer.y(ctx.input.chunk.tokens, hides.declared))
        why = " and hides the built-in bound " .. DeclarationState.quoted(hides.name)
        instead = "rename that " .. DeclarationState.quoted(hides.name) .. " to bound " .. DeclarationState.quoted(p.name.name) .. " by the built-in bound, or "
      end
      DeclarationState.report_at(ctx, "bound_not_interface", written, DeclarationState.quoted(p.name.name) .. " is bounded by " .. by ..
          ", which is not an interface used with no type arguments" .. why,
        instead .. "bound " .. DeclarationState.quoted(p.name.name) .. " by an interface that takes no type parameters, or write no bound")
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
    items[k] = DeclarationState.show(ctx, t)
  end
  local tail = each.tail
  if tail ~= nil then
    items[#items + 1] = DeclarationState.show(ctx, tail) .. "..."
  end
  return "(" .. table.concat(items, ", ") .. ")"
end

--- The alternatives of a return list.
function Lower.lower_rets(ctx: Ctx, rets: Ast.Rets): {Types.Alt}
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
    return DeclarationState.variable_bound(ctx, v) ~= nil
  end
  local function present(t: Type): boolean
    return Types.present_where(t, bounded)
  end
  for i, first in ipairs(alts) do
    for j, second in ipairs(alts) do
      if j > i and not Declared.told_apart(first, second, present) then
        local one, other = spell_alt(ctx, first), spell_alt(ctx, second)
        local open = unbounded_at_head(first, second, bounded)
        DeclarationState.report_at(ctx, "lists_overlap", rets, "the return lists " .. DeclarationState.quoted(one) .. " and " .. DeclarationState.quoted(other) ..
            " are told apart by no position that is `true` in one and `false` in the other, or `nil` in one and " ..
            "never nil in the other",
          "make one position `true` in one list and `false` in the other (`(true, R) | (false, E)`), or `nil` in one and " ..
            "a value that is never nil in the other (`(R) | (nil, E)`), so that a test can tell which list a " ..
            "call answered" .. (if open ~= nil then "; a type parameter may be nil: bound it by `Some` where it is " ..
                "declared (`<" .. DeclarationState.show(ctx, open) .. " is Some>`) to say it never is" else "" end), { one, other })
        break
      end
    end
  end
  return alts
end

--- Keeps the names `typeparams` gives the generic function type `made`, for display.
function Lower.name_parameters(ctx: Ctx, typeparams: {Ast.TypeParam}, made: Type)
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
function Lower.unused_parameters(ctx: Ctx, typeparams: {Ast.TypeParam}, made: Type, before: integer)
  if #typeparams == 0 or not ((made.tag == "fn")) or #ctx.errors > before then
    return
  end
  for _, index in ipairs(Generics.unused(made)) do
    local p = typeparams[index]
    if p ~= nil then
      local name = p.name.name
      DeclarationState.report_at(ctx, "unused_type_parameter", p.name, "the type parameter " .. DeclarationState.quoted(name) .. " is named by no parameter " ..
          "and no result, so no call can fix it",
        "remove " .. DeclarationState.quoted(name) .. " from the type parameters, or use it in a parameter or a result (`x: " .. name .. "`)")
    end
  end
end

--- The type parameters `params` of a function, each with its bound.
function Lower.lower_bounds(ctx: Ctx, params: {Ast.TypeParam}): {Types.TParam}
  local out: mut {Types.TParam} = {}
  for i, p in ipairs(params) do
    out[i] = { bound = Lower.lower_bound(ctx, p) }
  end
  return out
end

--- A function type written `function<T>(a: A, ...: R): X`.
local function lower_function(ctx: Ctx, t: Ast.TypeFunction): Type
  local before = #ctx.errors
  DeclarationState.push_frame(ctx, false, t.typeparams)
  local tparams = Lower.lower_bounds(ctx, t.typeparams)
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
    alts = Lower.lower_rets(ctx, declared)
  end
  DeclarationState.pop_frame(ctx)
  local store = ctx.store
  local made = DeclarationState.attempt(ctx, t, function(): Type
    return store:fn({ tparams = tparams, params = params, rest = rest, rets = alts })
  end)
  Lower.unused_parameters(ctx, t.typeparams, made, before)
  Lower.name_parameters(ctx, t.typeparams, made)
  return made
end

--- Lowers a collection `{T}` or `{K: V}`, marked `mut` when `mutable` is true. Refuses the collection if the elements
--- are optional or the key is not a valid key.
local function lower_collection_parts(ctx: Ctx, t: Ast.Type, mutable: boolean): Type
  local store = ctx.store
  if (t.kind == "TypeArray") then
    local element = Lower.lower_type(ctx, t.element)
    if Declared.nilable(element) then
      DeclarationState.report_at(ctx, "array_of_optional", t, "the elements of " .. DeclarationState.quoted(Types.display(store:array(element, mutable), DeclarationState.binder_names(ctx.frames))) ..
          " may be nil, and an array is dense",
        "use a map `{integer: " .. DeclarationState.show(ctx, store:non_nil(element)) .. "}` for sparse data, or write `{" ..
          DeclarationState.show(ctx, store:non_nil(element)) .. "}` and keep the missing elements out", { DeclarationState.show(ctx, element) })
      return store.invalid
    end
    if element.height >= MAX_DEPTH then
      return DeclarationState.attempt(ctx, t, function(): Type
        return store:array(element, mutable)
      end)
    end
    return store:array(element, mutable)
  elseif (t.kind == "TypeMap") then
    local key = Lower.lower_type(ctx, t.key)
    local value = Lower.lower_type(ctx, t.value)
    local refusal = DeclarationState.key_refusal(key, if (key.tag == "var") then DeclarationState.variable_bound(ctx, key) else nil end)
    if refusal == "float_key" then
      DeclarationState.report_at(ctx, "float_key", t.key, "a map is keyed by `integer`, not `number`: a float key faults on NaN and `1.0` is the key `1`",
        "key by `integer`, and convert a float with `math.tointeger(n)` or `math.floor(n)`", { DeclarationState.show(ctx, key) })
      return store.invalid
    elseif refusal ~= nil and (key.tag == "var") and DeclarationState.bound_refused(ctx, key) then
      local name = DeclarationState.show(ctx, key)
      DeclarationState.report_at(ctx, "key_type", t.key, "a map is not keyed by the type parameter " .. DeclarationState.quoted(name) .. ", whose bound is refused",
        "correct the bound of " .. DeclarationState.quoted(name) .. ": `Key` or an interface lets it key a map", { name })
      return store.invalid
    elseif refusal ~= nil and (key.tag == "var") then
      local name = DeclarationState.show(ctx, key)
      DeclarationState.report_at(ctx, "key_type", t.key, "a map is not keyed by " .. DeclarationState.key_word(key, DeclarationState.binder_names(ctx.frames)) ..
          ": it may be `number`, a union or a function, which no key is",
        "bound " .. DeclarationState.quoted(name) .. " by `Key` where it is declared (`<" .. name .. " is Key>`): " ..
          Types.bound_meets("Key") .. " meets it. A call that would infer " .. DeclarationState.quoted(name) .. " from this map is refused too " ..
          "(`cannot_infer`) until then", { name })
      return store.invalid
    elseif refusal ~= nil and not (key.tag == "any" and value.tag == "any" and not mutable) then
      DeclarationState.report_at(ctx, "key_type", t.key, "a map is not keyed by " .. DeclarationState.key_word(key, DeclarationState.binder_names(ctx.frames)),
        "key by `integer`, `string`, `boolean`, an enum, or a record, class, interface or userdata; to key by several types, " ..
          "declare an enum or a record; a table nothing is known of is `{any: any}`, which is read alone", { DeclarationState.show(ctx, key) })
      return store.invalid
    end
    if Declared.nilable(value) then
      DeclarationState.report_at(ctx, "array_of_optional", t.value, "the values of " .. DeclarationState.quoted(Types.display(store:map(key, value, mutable), DeclarationState.binder_names(ctx.frames))) ..
          " may be nil, and `m[k] = nil` deletes the key",
        "write `{" .. DeclarationState.show(ctx, key) .. ": " .. DeclarationState.show(ctx, store:non_nil(value)) ..
          "}`: reading a missing key already returns nil", { DeclarationState.show(ctx, value) })
      return store.invalid
    end
    if math.max(key.height, value.height) >= MAX_DEPTH then
      return DeclarationState.attempt(ctx, t, function(): Type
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
    out = Lower.lower_name(ctx, t)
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
      DeclarationState.report_at(ctx, "shape_generic", t, "a record type in braces cannot hold a type parameter: it is one type wherever it " ..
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
    if DeclarationState.tallest(members) >= MAX_DEPTH then
      out = DeclarationState.attempt(ctx, t, function(): Type
        return store:union(members)
      end)
    else
      out = store:union(members)
    end
    if (out.tag == "union") then
      table.insert(ctx.unions, { node = t, type = out, names = DeclarationState.binder_names(ctx.frames) })
    end
  elseif (t.kind == "TypeOptional") then
    local inner = Lower.lower_type(ctx, t.inner)
    if inner.height >= MAX_DEPTH then
      out = DeclarationState.attempt(ctx, t, function(): Type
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

return Lower
