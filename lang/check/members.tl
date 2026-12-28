--- The members of a type the checker reads: the methods a receiver takes and the members a record or a module has.

local Declarations = require("lang.declarations")
local Relation = require("lang.relation")
local Types = require("lang.types")
local Context = require("lang.check.context")
local type Type = Types.Type
local type Named = Types.Named
local type Decl = Types.Decl
local type Ctx = Context.Ctx
local type Members = Context.Members
local type Member = Context.Member

local record Lookup
  KIND_WORDS: {Types.DeclKind: string}
end

--- Whether the function type `given` (or the function inside it when optional) takes a value of `decl` as its first
--- parameter, which is the shape of a method of `decl`. An optional method (`cb?: function(P): string`) is the
--- function or nil, so the receiver is the function's.
function Lookup.takes_receiver(ctx: Ctx, decl: Decl, given: Type): boolean
  local ft = ctx.store:non_nil(given)
  if not ((ft.tag == "fn")) then
    return false
  end
  local first = ft.params[1]
  local receiver: Type? = nil
  if first ~= nil then
    receiver = first.type
  end
  return receiver ~= nil and (receiver.tag == "named") and receiver.decl == decl
end
local takes_receiver = Lookup.takes_receiver

--- Returns the members of `decl` by name, or nil if `decl` has no body to read. When `value` is true, returns the
--- members of `decl` used as a value: it includes the statics its `function R.m(...)` statements gave it, and has no
--- array part. The table of a class holds its methods and statics and none of the fields of its values, so a class's
--- value has no fields. A record's value keeps the fields it declares, since a module record declares its functions
--- and constants as fields.
function Lookup.members_index(ctx: Ctx, decl: Decl, value: boolean): Members?
  local cache = if value then ctx.value_members else ctx.members end
  local held = cache[decl]
  if held ~= nil then
    return held
  end
  local body = decl.body
  if body == nil then
    return nil
  end
  local schema = if value and body.schema ~= nil then ctx.store:find("cosmic.sqlite", "Schema") else nil end
  if schema ~= nil then
    -- A `local schema` used as a value is [`Sqlite.schema`] of its DDL.
    local of_schema = Lookup.members_index(ctx, schema, false)
    if of_schema ~= nil then
      cache[decl] = of_schema
    end
    return of_schema
  end
  local index: Members = { by_name = {}, array = if not value then body.array else nil end, selfish = {}, receiving = {},
    array_mut = not value and body.array_mut == true }
  local absent = ctx.program.absent[decl] or {}
  for _, f in ipairs(body.fields) do
    -- A function field that every value holds, and that no statement gives to the table of functions, is not in that
    -- table.
    if not (value and (decl.kind == "class" or (absent[f.name] == true and takes_receiver(ctx, decl, f.type)))) then
      local list: mut {Member} = index.by_name[f.name] or {}
      list[#list + 1] = { type = f.type, mut = f.mut == true, method = false, params = f.params }
      index.by_name[f.name] = list
    end
  end
  for _, m in ipairs(body.methods) do
    local list: mut {Member} = index.by_name[m.name] or {}
    list[#list + 1] = { type = m.type, mut = false, method = true, params = m.params }
    index.by_name[m.name] = list
  end
  if not value then
    -- A declaration inherits any field declared by a listed interface that the declaration leaves out.
    for _, f in ipairs(Declarations.inherited(ctx.store, ctx.judge, decl)) do
      index.by_name[f.name] = { { type = f.type, mut = f.mut == true, method = false, params = f.params } }
    end
  end
  if value then
    -- The table of an integer enum holds its members and the functions `of` and `name` ([`lang.declarations`]).
    for _, f in ipairs(Declarations.integer_enum_table(ctx.store, decl)) do
      index.by_name[f.name] = { { type = f.type, mut = false, method = false, params = f.params } }
    end
  end
  if value then
    for name, f in pairs(ctx.program.statics[decl] or {}) do
      local list: mut {Member} = index.by_name[name] or {}
      list[#list + 1] = { type = f.type, mut = false, method = false, params = f.params }
      index.by_name[name] = list
    end
  else
    -- A function whose first parameter is a value of the declaration (`function R.m(self: R, ...)`) has the shape of
    -- a method. A class table is the metatable of its values, so `v:m(...)` reaches the function at run time just
    -- like a method inside the class. A record value has no metatable and holds no such function. Instead, the name
    -- goes in `receiving`, which only a method call reads ([`Fields.member_read`]). The code generator then writes
    -- the call as a call to the function on the declaration ([`Check.Checked`]'s `receivers`). Each such name also
    -- goes in `selfish` so [`Fields.field_unknown`] can explain a field read of it. The name cannot be one the
    -- declaration already declares. A class holds all its members in one namespace, and a record's function statement
    -- for a declared field is not a static.
    --
    -- A function of a generic declaration (`function Box.size<T>(self: Box<T>)`) has its own type parameters. A call
    -- solves them from the value it is called on ([`Calls.solve`]), so its type is kept as written.
    for name, f in pairs(ctx.program.statics[decl] or {}) do
      if takes_receiver(ctx, decl, f.type) then
        index.selfish[name] = true
        if decl.kind == "class" then
          index.by_name[name] = { { type = f.type, mut = false, method = true } }
        elseif decl.kind == "record" and index.by_name[name] == nil then
          index.receiving[name] = { type = f.type, mut = false, method = true }
        end
      end
    end
  end
  cache[decl] = index
  return index
end
local members_index = Lookup.members_index

--- `t`, a type written in the declaration of `n`, with the type arguments of `n` put in.
function Lookup.put_in(ctx: Ctx, n: Named, t: Type): Type
  if #n.args == 0 or t.open == 0 then
    return t
  end
  local made = Relation.instantiate(ctx.store, t, n.args)
  if made == nil then
    return ctx.invalid
  end
  return made
end

--- Returns the member names of `n`, used to find the nearest match for an unknown name.
function Lookup.names_of(ctx: Ctx, n: Named): {string}
  local out: mut {string} = {}
  local index = members_index(ctx, n.decl, n.value)
  if index ~= nil then
    for name in pairs(index.by_name) do
      out[#out + 1] = name
    end
    table.sort(out)
  end
  return out
end

--- What a program writes for a declaration kind.
local KIND_WORDS <const>: {Types.DeclKind: string} = {
  record = "record", class = "class", interface = "interface", enum = "enum", integer_enum = "integer enum",
  userdata = "userdata record",
}
Lookup.KIND_WORDS = KIND_WORDS

return Lookup
