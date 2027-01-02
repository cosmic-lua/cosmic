--- The state of one lowering of [`lang.declarations`]: the module, the type parameters in scope, its errors, and the
--- uses whose checks wait.

local Ast = require("lang.ast")
local Lexer = require("lang.lexer")
local Scopes = require("lang.scopes")
local Types = require("lang.types")
local type Type = Types.Type
local type Store = Types.Store
local type Decl = Types.Decl
local base_of <const> = Ast.base
local MAX_DEPTH <const> = Types.max_depth
local Declared = require("lang.declared")

local type AliasInfo = Declared.AliasInfo
local type Entry = Declared.Entry
local type Error = Declared.Error
local type Program = Declared.Program
local type Module = Declared.Module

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

--- What one `lower` or `declare` holds.
local record Ctx
  program: Program
  store: Store
  input: Declared.Input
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

local record DeclarationState
  type Build = Build
  type UnionSite = UnionSite
  type Use = Use
  type Ctx = Ctx
end

function DeclarationState.quoted(name: string): string
  return "`" .. name .. "`"
end

--- The key of a declaration in the program's tables.
function DeclarationState.entry_key(module: string, names: {string}): string
  return module .. "\0" .. table.concat(names, ".")
end

--- Reports an error placed on the tokens `first` to `last`.
function DeclarationState.report(ctx: Ctx, code: Declared.Code, first: integer, last: integer, msg: string, fix: string,
                                 shown?: {string}, other?: Scopes.Place)
  local at = Lexer.span(ctx.tokens, first, last)
  table.insert(ctx.errors, {
    filename = ctx.filename, code = code, msg = msg, fix = fix, y = at.y, x = at.x, offset = at.offset, length = at.length,
    other = other, types = shown or {},
  })
end

function DeclarationState.report_at(ctx: Ctx, code: Declared.Code, node: Ast.Node, msg: string, fix: string,
                                    shown?: {string}, other?: Scopes.Place)
  local b = base_of(node)
  DeclarationState.report(ctx, code, b.first, b.last, msg, fix, shown, other)
end

function DeclarationState.place_of(ctx: Ctx, node: Ast.Node): Scopes.Place
  return Lexer.place(ctx.tokens, base_of(node).first)
end

--- The names of the type parameters of the binders in `frames`, outermost first, for [`Types.display`].
function DeclarationState.binder_names(frames: {Frame}): {{string}}
  local out: mut {{string}} = {}
  for _, f in ipairs(frames) do
    if f.count > 0 then
      out[#out + 1] = f.names
    end
  end
  return out
end

function DeclarationState.show(ctx: Ctx, t: Type): string
  return Types.display(t, DeclarationState.binder_names(ctx.frames))
end

function DeclarationState.push_frame(ctx: Ctx, barrier: boolean, params: {Ast.TypeParam})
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
    barrier = barrier, count = #params, ids = ids, names = Declared.parameter_names(params), bounds = bounds,
  })
end

function DeclarationState.pop_frame(ctx: Ctx)
  ctx.frames[#ctx.frames] = nil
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
function DeclarationState.variable_bound(ctx: Ctx, v: Types.Var): Type?
  local f = frame_of(ctx, v)
  return if f ~= nil then f.bounds[v.index] else nil end
end

--- Whether the bound of the type variable `v` of a binder in `ctx.frames` was refused.
function DeclarationState.bound_refused(ctx: Ctx, v: Types.Var): boolean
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
function DeclarationState.held_bounds(ctx: Ctx, args: {Type}): {integer: Type}
  local out: mut {integer: Type} = {}
  for i, a in ipairs(args) do
    local bound = if (a.tag == "var") then DeclarationState.variable_bound(ctx, a) else nil end
    if bound ~= nil then
      out[i] = bound
    end
  end
  return out
end

--- The tallest of `list`.
function DeclarationState.tallest(list: {Type}): integer
  local h = 0
  for _, t in ipairs(list) do
    if t.height > h then
      h = t.height
    end
  end
  return h
end

--- Whether `t` mentions `invalid`, which stands for a mistake already reported.
function DeclarationState.tainted(ctx: Ctx, t: Type): boolean
  local held = ctx.tainted[t.id]
  if held ~= nil then
    return held
  end
  local found = t.tag == "invalid"
  if not found then
    for _, part in ipairs(Types.parts(t)) do
      if DeclarationState.tainted(ctx, part) then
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
function DeclarationState.attempt(ctx: Ctx, node: Ast.Node, build: function(): Type): Type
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
    DeclarationState.report_at(ctx, "type_too_deep", node, "this type nests more than " .. tostring(MAX_DEPTH) .. " types deep, through the aliases it names",
      "name a part of it with a record or an interface, which a type does not unfold")
  else
    DeclarationState.report_at(ctx, "store_refused", node, "the type store refused this type: " .. text, "report the program")
  end
  return ctx.store.invalid
end

--- Returns nil if `k` can key a map, or the code that refuses it. Checks a type variable using its `bound`, which
--- must be `Key` or an interface to key a map.
function DeclarationState.key_refusal(k: Type, bound?: Type): Declared.Code?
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
function DeclarationState.key_word(k: Type, names: {{string}}): string
  if (k.tag == "union") and k.nilable then
    return "an optional"
  elseif (k.tag == "union") then
    return "a union"
  elseif (k.tag == "array") or (k.tag == "map") then
    return "a collection, which has no identity the language can name"
  elseif (k.tag == "fn") then
    return "a function"
  elseif (k.tag == "var") then
    return "the type parameter " .. DeclarationState.quoted(Types.display(k, names)) .. ", which `Key` does not bound"
  end
  return DeclarationState.quoted(Types.display(k, names))
end

--- The count of type arguments of a use, said as the declaration takes them.
function DeclarationState.argument_count(n: integer): string
  return if n == 1 then "1 type argument" else tostring(n) .. " type arguments" end
end

function DeclarationState.members_of(node: Ast.Node): {Ast.Member}
  if (node.kind == "Record") or (node.kind == "Interface") or (node.kind == "Class") then
    return node.members
  end
  return {}
end

function DeclarationState.name_of(node: Ast.Node): Ast.Binding?
  if (node.kind == "Record") or (node.kind == "Interface") or (node.kind == "Class") or (node.kind == "Enum") or
      (node.kind == "Alias") or (node.kind == "Import") then
    return node.name
  end
  return nil
end

function DeclarationState.scope_of(node: Ast.Node): Ast.Scope?
  if (node.kind == "Record") or (node.kind == "Interface") or (node.kind == "Class") or (node.kind == "Enum") or
      (node.kind == "Alias") or (node.kind == "Import") then
    return node.scope
  end
  return nil
end

function DeclarationState.typeparams_of(node: Ast.Node): {Ast.TypeParam}
  if (node.kind == "Record") or (node.kind == "Interface") or (node.kind == "Class") or (node.kind == "Alias") then
    return node.typeparams
  end
  return {}
end

return DeclarationState
