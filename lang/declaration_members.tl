--- Lowers the members of a declaration, for [`lang.declarations`]: its fields, methods, metamethods, the interfaces
--- it lists and the schema of a class of handles.

local Ast = require("lang.ast")
local Relation = require("lang.relation")
local Types = require("lang.types")
local type Type = Types.Type
local type Decl = Types.Decl
local base_of <const> = Ast.base
local Declared = require("lang.declared")
local DeclarationState = require("lang.declaration_state")
local Lower = require("lang.declaration_lower")
local DeclarationChecks = require("lang.declaration_checks")
local type Build = DeclarationState.Build
local type Ctx = DeclarationState.Ctx

local KIND_WORDS <const>: {Types.DeclKind: string} = {
  record = "record", class = "class", interface = "interface", enum = "enum", integer_enum = "integer enum",
  userdata = "userdata record",
}
local type Entry = Declared.Entry

local record DeclarationMembers
end

-- Declarations' bodies ----------------------------------------------------------------------

--- Lowers the types of a function's parameters and returns, and records its type when every parameter has one.
function DeclarationMembers.lower_fn(ctx: Ctx, fn: Ast.Fn, tparams: {Types.TParam}, typeparams: {Ast.TypeParam})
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
    alts = Lower.lower_rets(ctx, declared)
  end
  if typed then
    local made = DeclarationState.attempt(ctx, fn, function(): Type
      return store:fn({ tparams = tparams, params = params, rest = rest, rets = alts })
    end)
    ctx.types[fn.id] = made
    Lower.unused_parameters(ctx, typeparams, made, before)
    Lower.name_parameters(ctx, typeparams, made)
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
  DeclarationState.report_at(ctx, "repeated_field", binding, DeclarationState.quoted(name) .. " is declared twice in " .. DeclarationState.quoted(build.decl.name) .. what,
    "rename or remove one of them" .. (if ctx.decl_file then ", or write both as fixed function-typed fields" else
      ": the fields and methods of a record or class share one namespace" end), nil,
    if first ~= nil then DeclarationState.place_of(ctx, first) else nil end)
  return false
end

--- Returns whether `name` begins with two underscores, indicating a metamethod name.
function DeclarationMembers.metamethod_name(name: string): boolean
  return name:sub(1, 2) == "__"
end

--- The names Lua reads as metamethods.
local METAMETHODS <const>: {string: boolean} = {
  __add = true, __sub = true, __mul = true, __div = true, __mod = true, __pow = true, __unm = true, __idiv = true,
  __band = true, __bor = true, __bxor = true, __bnot = true, __shl = true, __shr = true, __concat = true, __len = true,
  __eq = true, __lt = true, __le = true, __index = true, __newindex = true, __call = true, __close = true, __gc = true,
  __mode = true, __tostring = true, __name = true, __metatable = true, __pairs = true,
}

--- Checks that class method `m` (of function type `made`) matches the required signature for its metamethod name, and
--- refuses all other metamethod names:
--- - `__close`: takes the value, optionally the error object, and returns nothing.
--- - `__tostring`: takes the value alone and returns `string`.
--- - `__lt` and `__le`: take the value and another of the class and return `boolean` (for `<`, `>`, `<=` and `>=`).
--- - `__gc`: takes the value alone and returns nothing.
local function check_metamethod(ctx: Ctx, build: Build, m: Ast.Method, made: Type)
  local name = m.name.name
  local class = DeclarationState.quoted(build.decl.name)
  local compares = name == "__lt" or name == "__le"
  if name ~= "__close" and name ~= "__tostring" and name ~= "__gc" and not compares then
    if DeclarationMembers.metamethod_name(name) then
      DeclarationState.report_at(ctx, "class_metamethod", m.name, "the method " .. DeclarationState.quoted(name) .. " of " .. class .. " would be read " ..
          "by Lua as a metamethod of its values, and a class has `__close`, `__gc`, `__tostring`, `__lt` and `__le` and " ..
          "no other",
        "rename " .. DeclarationState.quoted(name) .. " and call it as a method (`v:" .. name:gsub("^_+", "") .. "(...)`)")
    end
    return
  end
  if #m.typeparams > 0 then
    -- Lua calls a metamethod with the values alone, so nothing would give its type parameters.
    DeclarationState.report_at(ctx, "metamethod_signature", m.name, "the method " .. DeclarationState.quoted(name) .. " of " .. class .. " takes type " ..
        "parameters, which Lua never gives a metamethod: it is called with the values alone",
      "drop `<...>` from " .. DeclarationState.quoted(name))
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
      local shown = Types.display(build.self_type, { Declared.parameter_names(DeclarationState.typeparams_of(build.node)) })
      DeclarationState.report_at(ctx, "metamethod_signature", m.name, "the method " .. DeclarationState.quoted(name) .. " of " .. class .. " is not " ..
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
      DeclarationState.report_at(ctx, "metamethod_signature", m.name, "the method `__gc` of " .. class .. " takes more than the value " ..
          "or returns a value: Lua calls it with the value alone and drops what it returns",
        "write `function __gc(self)`, and return nothing")
    end
  elseif name == "__close" then
    if not Declared.close_is_callable(made) then
      DeclarationState.report_at(ctx, "metamethod_signature", m.name, "the method `__close` of " .. class .. " takes more than the value " ..
          "and the error object (`err: any`) Lua passes it, or returns a value, which Lua drops",
        "write `function __close(self)` or `function __close(self, err: any)`, and return nothing")
    end
  elseif #made.params ~= 1 or made.rest ~= nil then
    DeclarationState.report_at(ctx, "metamethod_signature", m.name, "the method `__tostring` of " .. class .. " takes more than " ..
        "the value, and Lua calls it with the value alone",
      "write `function __tostring(self): string`")
  else
    local alt = made.rets[1]
    if alt == nil or #made.rets ~= 1 or alt.tail ~= nil or #alt.items ~= 1 or alt.items[1] ~= ctx.store.string then
      DeclarationState.report_at(ctx, "metamethod_signature", m.name, "the method `__tostring` of " .. class .. " does not return a " ..
          "`string`, which `tostring` needs",
        "write `function __tostring(self): string`")
    end
  end
end

--- Lowers class method `m` to its function type, with the class as its first parameter.
function DeclarationMembers.lower_method(ctx: Ctx, build: Build, m: Ast.Method)
  local before = #ctx.errors
  local store = ctx.store
  -- A generic method's type parameters are a binder of its own, inside the class's.
  DeclarationState.push_frame(ctx, false, m.typeparams)
  local tparams = Lower.lower_bounds(ctx, m.typeparams)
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
        DeclarationState.report_at(ctx, "param_untyped", p, "the parameter " .. DeclarationState.quoted(pname) .. " of the method " .. DeclarationState.quoted(m.name.name) ..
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
    alts = Lower.lower_rets(ctx, declared)
  end
  local made = DeclarationState.attempt(ctx, m, function(): Type
    return store:fn({ tparams = tparams, params = params, rest = rest, rets = alts })
  end)
  DeclarationState.pop_frame(ctx)
  ctx.types[m.id] = made
  Lower.unused_parameters(ctx, m.typeparams, made, before)
  Lower.name_parameters(ctx, m.typeparams, made)
  check_metamethod(ctx, build, m, made)
  if claim(ctx, build, m, m.name, false) then
    build.methods[#build.methods + 1] = { name = m.name.name, type = made, params = names }
  end
end

--- Returns the parameter names written in `t` for [`Types.Field.params`] and a global's `value_params`, with "" for
--- unnamed parameters. Returns nil unless `t` is a function type (possibly optional) that names at least one
--- parameter.
function DeclarationMembers.type_param_names(t: Ast.Type): {string}?
  if t.kind == "TypeOptional" then return DeclarationMembers.type_param_names(t.inner) end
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
function DeclarationMembers.fn_param_names(fn: Ast.Fn): {string}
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
function DeclarationMembers.lower_field(ctx: Ctx, build: Build, m: Ast.FieldDecl)
  local ft = Lower.lower_type(ctx, m.type)
  -- A field that may be nil (`name?: T`, or a type that has `nil` in it) is never a metamethod.
  if m.omittable or Declared.nilable(ft) then
    -- A class refuses every such name already (`class_metamethod`), and one mistake is one error. The global `metatable` is
    -- the type of a metatable, and not of a value that has one: `getmetatable` returns it, with the fields it was given.
    local node = build.node
    local is_metatable = node.kind == "Record" and node.scope == "global" and build.decl.name == "metatable"
    if build.decl.kind ~= "class" and not is_metatable and DeclarationMembers.metamethod_name(m.name.name) then
      DeclarationState.report_at(ctx, "optional_metamethod", m.name, "the field " .. DeclarationState.quoted(m.name.name) .. " of " ..
          DeclarationState.quoted(build.decl.name) .. " is named for a metamethod and may be nil, so Lua may find it missing where it " ..
          "calls it",
        "make " .. DeclarationState.quoted(m.name.name) .. " a field the literal always gives, or rename it")
    end
  end
  if build.decl.kind ~= "class" and DeclarationMembers.metamethod_name(m.name.name) and METAMETHODS[m.name.name] ~= true then
    DeclarationState.report_at(ctx, "metamethod_unknown", m.name, "the field " .. DeclarationState.quoted(m.name.name) .. " of " .. DeclarationState.quoted(build.decl.name) ..
        " begins with two underscores, which Lua reads as a metamethod, and Lua has no metamethod of that name",
      "rename " .. DeclarationState.quoted(m.name.name) .. " without the leading underscores, or write the name of the metamethod you mean " ..
        "(`__index`, `__call`, `__close`, `__tostring`, ...)")
  end
  -- A value reads the table of its class for a field it lacks, and that table holds the metamethods.
  if build.decl.kind == "class" and DeclarationMembers.metamethod_name(m.name.name) then
    DeclarationState.report_at(ctx, "class_metamethod", m.name, "the field " .. DeclarationState.quoted(m.name.name) .. " of " .. DeclarationState.quoted(build.decl.name) ..
        " is a name Lua reads as a metamethod, and a value that lacks it would read the class's table for it",
      "rename " .. DeclarationState.quoted(m.name.name) .. ": a class has no name that begins with two underscores")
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
    local params = DeclarationMembers.type_param_names(m.type)
    build.methods[#build.methods + 1] = { name = m.name.name, type = ft, params = params }
    return
  end
  local params = DeclarationMembers.type_param_names(m.type)
  build.fields[#build.fields + 1] = { name = m.name.name, type = ft, mut = m.mut, omittable = m.omittable, params = params }
end

--- Returns the binding of the required module that `s` names, and what that module returns, when `s` stands after
--- `is` in a record that extends it: a record without type parameters at the top level of a module, `s` is the name of
--- a `require` above it, and the module returns a record without type parameters.
local function extended_by(ctx: Ctx, node: Ast.Node, s: Ast.TypeName): integer?, Entry?
  if node.kind ~= "Record" or #s.path ~= 1 or #DeclarationState.typeparams_of(node) > 0 then
    return nil, nil
  end
  local vid = ctx.scoped.resolved[s.id]
  local v = if vid ~= nil then ctx.scoped.vars[vid] else nil end
  local entry = ctx.entry_of[base_of(node).id]
  if vid == nil or v == nil or v.module == "" or v.module == ctx.module or v.from > base_of(node).first or entry == nil or entry.module ~= ctx.module or
      #entry.names ~= 1 then
    return nil, nil
  end
  local info = Lower.known_module(ctx, v.module)
  local export = if info ~= nil then info.export else nil end
  local decl = if export ~= nil then export.decl else nil end
  if decl == nil or decl.kind ~= "record" or (decl.arity or 0) ~= 0 then
    return nil, nil
  end
  return vid, export
end

--- Gives each record of the module that extends a required one the types declared inside that one: `Win.Window` is
--- `Came.Window`, unless `Win` declares a `Window` itself.
function DeclarationMembers.extend_types(ctx: Ctx)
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
        for _, m in ipairs(DeclarationState.members_of(node)) do
          local binding = DeclarationState.name_of(m)
          if binding ~= nil then
            own[binding.name] = true
          end
        end
        local from, to = DeclarationState.entry_key(came.module, came.names) .. ".", DeclarationState.entry_key(entry.module, entry.names) .. "."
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
function DeclarationMembers.extend(ctx: Ctx, build: Build, came: Entry, written_params: mut {string: {string}})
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
function DeclarationMembers.lower_supers(ctx: Ctx, build: Build, supers: {Ast.TypeName}): Entry?
  local extended: Entry? = nil
  for _, s in ipairs(supers) do
    local t = Lower.lower_name(ctx, s)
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
        DeclarationState.report_at(ctx, "super_cycle", s, DeclarationState.quoted(build.decl.name) .. " lists itself",
          "remove " .. DeclarationState.quoted(DeclarationState.show(ctx, t)) .. " from what " .. DeclarationState.quoted(build.decl.name) ..
            " lists: a declaration lists the interfaces it implements or extends, never itself")
      else
        local via = if through == t.decl then "" else " through " .. DeclarationState.quoted(through.name) end
        DeclarationState.report_at(ctx, "super_cycle", s, DeclarationState.quoted(build.decl.name) .. " lists " .. DeclarationState.quoted(DeclarationState.show(ctx, t)) ..
            ", which lists " .. DeclarationState.quoted(build.decl.name) .. via,
          "remove " .. DeclarationState.quoted(DeclarationState.show(ctx, t)) .. " from what " .. DeclarationState.quoted(build.decl.name) .. " lists, or remove " ..
            DeclarationState.quoted(build.decl.name) .. " from what " .. DeclarationState.quoted(through.name) .. " lists")
      end
    elseif t.tag ~= "invalid" then
      local what = if t.tag == "named" then KIND_WORDS[t.decl.kind] or "type" else "type" end
      DeclarationState.report_at(ctx, "super_not_interface", s, DeclarationState.quoted(build.decl.name) .. " lists " .. DeclarationState.quoted(DeclarationState.show(ctx, t)) ..
          ", which is " .. (if what == "interface" then "an " else "a " end) .. what .. ", and only an interface can follow `is`",
        "list an interface here" .. (if (t.tag == "named") then ", or declare " .. DeclarationState.quoted(t.decl.name) .. " as an interface" else "" end) ..
          ". A record at the top level of a module can also extend one module that is required above it and returns a record: " ..
          "`local Came = require(...)`, then `local record " .. build.decl.name .. " is Came`",
        { DeclarationState.show(ctx, t) })
    end
  end
  return extended
end

--- Gives the declaration its body, and queues the checks that read other bodies.
function DeclarationMembers.finish_build(ctx: Ctx, build: Build, frames_names: {{string}})
  local store = ctx.store
  local body: Types.Body = {
    tparams = build.tparams, supers = build.supers, fields = build.fields, array = build.array,
    array_mut = build.array_mut, methods = build.methods, values = {}, schema = build.schema,
  }
  local ok, why = pcall(function()
    store:define(build.decl, body)
  end)
  if not ok then
    DeclarationState.report_at(ctx, "store_refused", build.node, "the type store refused the declaration " .. DeclarationState.quoted(build.decl.name) .. ": " ..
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
  DeclarationChecks.queue_checks(ctx, build, frames_names)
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
      local info = Lower.known_module(ctx, v.module)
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
      DeclarationState.report_at(ctx, "schema_unknown", place, "the schema " .. DeclarationState.quoted(node.name.name) .. " joins the `ddl` " ..
          "of a name that is no schema whose DDL the checker knows",
        "join the `ddl` of a `local schema` declared above it, or of one a required module's record names " ..
          "(`module.Other.ddl`, of `type Other = Other`)")
    end
    return ""
  end))
end

--- The class of `local schema Name [[DDL]]`. It lists the class of [`cosmic.sqlite`]'s handles and holds its fields
--- and methods, so a handle of the schema works like any handle.
function DeclarationMembers.schema_body(ctx: Ctx, build: Build, node: Ast.Class)
  build.schema = schema_ddl(ctx, node)
  local _ = Lower.known_module(ctx, "cosmic.sqlite")
  local entry = ctx.program.entries[DeclarationState.entry_key("cosmic.sqlite", { "Handle" })]
  local handle = if entry ~= nil then entry.decl else nil end
  local body = if handle ~= nil then handle.body else nil end
  if handle == nil or body == nil then
    DeclarationState.report_at(ctx, "member_missing", node.name, "the module \"cosmic.sqlite\" declares no class Handle, which a schema's " ..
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

return DeclarationMembers
