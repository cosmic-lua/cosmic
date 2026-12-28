--- Formats names for checker errors ([`lang.check`]) and reports them ([`Naming.report`]).

local Ast = require("lang.ast")
local Codes = require("lang.check_codes")
local Declarations = require("lang.declarations")
local Lexer = require("lang.lexer")
local Scopes = require("lang.scopes")
local Types = require("lang.types")
local LibraryNames = require("internal.cosmic.library_names")
local type Alt = Types.Alt
local type Code = Codes.Code
local Context = require("lang.check.context")
local Lookup = require("lang.check.members")
local type Ctx = Context.Ctx
local type Type = Types.Type
local type Decl = Types.Decl
local members_index = Lookup.members_index
local put_in = Lookup.put_in
local peel = Ast.peel
local names_of = Lookup.names_of
local base_of = Context.base_of
local dropped_by = Context.dropped_by
local quoted = Context.quoted
local text_of = Context.text_of

--- How an error names what it shows: the type parameters by their authors' names, and the statement a nil test runs.
local record Naming
  --- The module a call of a global counts as declared by.
  GLOBALS: string
end

Naming.GLOBALS = "lang.stdlib"

--- Returns a copy of the type-parameter names kept by lowering for the generic functions declared in `module`, keyed
--- by each function type's id. The checker adds functions from bodies to this copy.
function Naming.declared(program: Declarations.Program, module: string): mut {integer: {string}}
  local out: mut {integer: {string}} = {}
  local info = program.modules[module]
  local held = if info ~= nil then info.fn_names else nil end
  if held ~= nil then
    for id, names in pairs(held) do
      out[id] = names
    end
  end
  return out
end

--- Whether `names` can name a binder inside `binders`: each distinct, and none the name of a type parameter in scope.
function Naming.free_of(binders: {{string}}, names: {string}): boolean
  local seen: mut {string: boolean} = {}
  for _, b in ipairs(binders) do
    for _, n in ipairs(b) do
      seen[n] = true
    end
  end
  for _, n in ipairs(names) do
    if n == "" or seen[n] == true then
      return false
    end
    seen[n] = true
  end
  return true
end

--- Returns the statement a fix puts in `if <name> == nil then ... end` for the current scope. A function that may
--- return `nil, string` returns nil and an error string. A function that may return nothing or nil returns. The
--- module's chunk, or a function whose results cannot be nil, raises.
function Naming.on_nil(ctx: Ctx, name: string): string
  local missing = string.format("%q", name .. " is missing")
  local frame = ctx.frames[#ctx.frames]
  if frame ~= nil and not frame.chunk then
    local plain: string? = nil
    for _, alt in ipairs(frame.alts) do
      local first = alt.items[1]
      if #alt.items == 0 and alt.tail == nil then
        plain = plain or "return"
      elseif first ~= nil and ctx.judge:subtype(ctx.nil_type, first) then
        local second = alt.items[2]
        if #alt.items == 2 and second ~= nil and ctx.judge:subtype(ctx.store:atom("string"), second) then
          return "return nil, " .. missing
        elseif #alt.items == 1 then
          plain = plain or "return nil"
        end
      end
    end
    if plain ~= nil then
      return plain
    end
  end
  return "error(" .. missing .. ")"
end

--- Returns the `node!` rewrite for a possibly nil `node` used where Lua raises on nil (arithmetic, ordering, `..`,
--- `#`, indexing, or a method call). `node!` raises there too, naming the value. Returns nil if `!` cannot follow
--- `node` (a cast) or its last token (a string or table given to a call).
function Naming.must(ctx: Ctx, node: Ast.Node): Codes.Rewrite?
  -- `!` follows an expression of a name, a call, an index or parentheses; not a cast, which ends in a type.
  local of = node.kind
  if not (of == "Name" or of == "Field" or of == "Index" or of == "Call" or of == "MethodCall" or of == "Paren") then
    return nil
  end
  local kind = Lexer.kind(ctx.tokens, base_of(node).last)
  if kind == "identifier" or kind == ")" or kind == "]" then return { before = "", after = "!" } end
  return nil
end

--- Returns a fix that requires the module of `decl` where it is used. Returns nil if `decl` belongs to this module or
--- is declared in a block (its module name contains `@`), which require cannot reach.
function Naming.require_fix(ctx: Ctx, decl: Types.Decl): string?
  if decl.module == ctx.input.module or decl.module:find("@", 1, true) ~= nil then
    return nil
  end
  return "require the module where you use it (`local " .. decl.name .. " = require(\"" .. decl.module .. "\")`)"
end

--- Reports `code` on the tokens of `node`. When a value may be nil because an assignment dropped a prior narrowing,
--- reports `narrowing_dropped` with the assignment as the second place. `rewrite`, if given, is the rewrite of `node`
--- that fixes the error ([`Codes.Rewrite`]).
function Naming.report(ctx: Ctx, code: Code, node: Ast.Node, msg: string, fix: string, shown?: {string},
                       other?: Scopes.Place, rewrite?: Codes.Rewrite, cause?: string)
  if ctx.quiet > 0 then
    ctx.muted = ctx.muted + 1
    return
  end
  local b = base_of(node)
  local tokens = ctx.tokens
  local first, last = b.first, math.max(b.first, b.last)
  local spill = ctx.spill
  if spill ~= nil then
    fix = fix .. spill
  end
  local why = if code == "nil_not_allowed" then dropped_by(ctx, node) else nil end
  if why ~= nil then
    code = "narrowing_dropped"
    other = why
    local at = tostring(why.y) .. ":" .. tostring(why.x)
    local name = text_of(ctx, node)
    msg = msg .. " (a test showed it was not nil, and the assignment at " .. at .. " dropped that)"
    fix = "test " .. quoted(name) .. " again after the assignment at " .. at .. " (`if " .. name ..
      " == nil then " .. Naming.on_nil(ctx, name) .. " end`), or read the value into a new local that nothing assigns (`local v = " ..
      name .. "`) and test that"
  end
  local place = Lexer.span(tokens, first, last)
  table.insert(ctx.errors, {
    filename = ctx.filename, code = code, msg = msg, fix = fix, y = place.y, x = place.x, offset = place.offset, length = place.length,
    other = other, types = shown or {}, argument = ctx.argument, rewrite = rewrite, cause = cause,
  })
end

--- Returns the variable names a fix uses for a call returning `alts`: at least two, and as many as the longest list.
--- The first name is `ok` if the first value can be `true` or `false`, and `v` otherwise. The second is `why`, and
--- the rest are `v3`, `v4`, ...
function Naming.names_of(alts: {Alt}): {string}
  local width, tagged = 2, false
  for _, alt in ipairs(alts) do
    width = math.max(width, #alt.items)
    local first = alt.items[1]
    tagged = tagged or (first ~= nil and (first.tag == "true" or first.tag == "false"))
  end
  local out: mut {string} = {}
  for i = 1, width do
    local name = "v" .. tostring(i)
    if i == 1 then
      name = if tagged then "ok" else "v" end
    elseif i == 2 then
      name = "why"
    end
    out[i] = name
  end
  return out
end

--- [`Naming.names_of`] as a `local` statement lists them, or `_` in place of each when `discard` is true.
function Naming.bound(alts: {Alt}, discard?: boolean): string
  local names = Naming.names_of(alts)
  return if discard == true then ("_, "):rep(#names - 1) .. "_" else table.concat(names, ", ") end
end

--- Formats the call `node` for a fix message: its full text, or its callee with `(...)` if the text is too long. If
--- the callee is also too long, returns the truncated text.
function Naming.call(ctx: Ctx, node: Ast.Node): string
  local text = text_of(ctx, node)
  if text:sub(-3) == "..." then
    -- The callee may hold calls of its own (`f(1).g(...)`), whose parentheses are not this call's.
    local callee, method = text, ""
    if node.kind == "Call" then
      callee = text_of(ctx, node.callee)
    elseif node.kind == "MethodCall" then
      callee, method = text_of(ctx, node.object), ":" .. node.name
    end
    if callee:sub(-3) ~= "..." then
      return callee .. method .. "(...)"
    end
  end
  return text
end

--- Returns a hint when `call` reads or decodes JSON (`Json.decode(text)`), suggesting an alternative to its result.
--- That result is a [`Json.Value`], which may be false, so `!` does not accept it. Returns an empty string for any
--- other call.
function Naming.json_hint(call: string): string
  if call:find("^Json%.decode%(") == nil and call:find("^Json%.get%(") == nil and call:find("^JsonFile%.read%(") == nil then
    return ""
  end
  return "; a `Json.Value` may be false, so `!` does not take it: read an object with `Json.decode_object(text)!` " ..
    "(`JsonFile.read_object(path)!` of cosmic.json.file for a file), an array with `Json.decode_array(text)!`, one field with `Json.string_of(v)`, `Json.integer_of(v)`, " ..
    "`Json.object_of(v)` or `Json.array_of(v)`, or decode into a record with `Shape.decode_into(text, spec)`"
end

--- The modules that declare the language's own globals and types, each by the name a build and the checker's tests give it.
local LANGUAGE: {string: boolean} = {
  ["lang.stdlib"] = true, ["lang.prelude"] = true, ["checker.stdlib"] = true, ["checker.prelude"] = true,
}

--- Whether `module`, the module of a declaration ([`Types.Decl`]), declares the language's own globals and types.
function Naming.language(module: string): boolean
  -- A declaration that is not at the top level of its module has the place after an `@`.
  return LANGUAGE[module:match("^[^@]*") or module] == true
end

--- Returns whether the module being checked cannot edit what `module` declares. This is true for the language's own
--- modules, and for cosmic's modules when checked from outside cosmic. Fixes do not suggest declaring a member or
--- parameter in such a module.
function Naming.fixed(ctx: Ctx, module: string): boolean
  return Naming.language(module) or (LibraryNames.has(module) and not LibraryNames.has(ctx.input.module))
end

--- Records that the library `module` expects the literal `e`, for errors reported on its items ([`Context.Ctx`]'s
--- `given_by`).
function Naming.wants(ctx: Ctx, module: string, e: Ast.Exp)
  local at = peel(e)
  if at.kind == "Table" and Naming.fixed(ctx, module) then ctx.given_by[at.id] = module end
end

--- The name of `decl` as a program writes it: the library `string` is declared as `std.string`.
function Naming.owner(decl: Decl): string
  local name = Types.decl_name(decl)
  return if Naming.language(decl.module) and name:sub(1, 4) == "std." then name:sub(5) else name end
end

--- The type that the declaration of `owner` gives its member `name`, or nil where it gives none or several.
local function member_type(ctx: Ctx, owner: Type, name: string): Type?
  local held = ctx.store:non_nil(owner)
  if held.tag ~= "named" then return nil end
  local index = members_index(ctx, held.decl, held.value)
  local list = if index ~= nil then index.by_name[name] else nil end
  local member = if list ~= nil and #list == 1 then list[1] else nil end
  return if member ~= nil then put_in(ctx, held, member.type) else nil end
end

--- Returns the type of the first value `f` returns when it succeeds, or nil if `f` is generic or returns values of
--- different types.
local function answered_type(f: Type?): Type?
  if f == nil or f.tag ~= "fn" or #f.tparams > 0 then return nil end
  local found: Type? = nil
  for _, alt in ipairs(f.rets) do
    local first = alt.items[1]
    if first ~= nil and first.tag ~= "nil" then
      if found ~= nil and found ~= first then return nil end
      found = first
    end
  end
  return found
end

--- Returns the declared type of `e`, ignoring any flow narrowing at this point. Applies to a local, a record or class
--- field, a collection element, or the first return value of a call reached from one of these. Returns nil for any
--- other expression, or for a call to a generic or overloaded function.
local function declared_type(ctx: Ctx, e: Ast.Node): Type?
  local at = peel(e)
  if at.kind == "Name" then
    local id = at.binding
    return if id ~= nil then ctx.vars[id] else nil end
  elseif at.kind == "Call" then
    local callee, only = peel(at.callee), at.args[1]
    -- `e!` is `must(e)`: the value of `e`.
    if callee.kind == "Name" and callee.binding == nil then
      return if callee.text == "must" and only ~= nil then declared_type(ctx, only) else nil end
    end
    return answered_type(declared_type(ctx, callee))
  elseif at.kind == "MethodCall" then
    local receiver = declared_type(ctx, at.object)
    return if receiver ~= nil then answered_type(member_type(ctx, receiver, at.name)) else nil end
  elseif at.kind ~= "Field" and at.kind ~= "Index" then
    return nil
  end
  local above = declared_type(ctx, at.object)
  if above == nil then return nil end
  if at.kind == "Field" then return member_type(ctx, above, at.name) end
  local owner = ctx.store:non_nil(above)
  return if owner.tag == "array" then owner.element elseif owner.tag == "map" then owner.value else nil end
end

--- Adds to `out` each declaration that declares field `name` of `decl`, mapped to the type it gives that field.
--- Includes `decl` itself if it declares `name`, and any listed interfaces, which a redeclared field must match.
local function add_writers(decl: Decl, name: string, out: mut {Decl: Type}, order: mut {Decl})
  local body = decl.body
  if body == nil or out[decl] ~= nil then return end
  for _, f in ipairs(body.fields) do
    if f.name == name then
      out[decl] = f.type
      order[#order + 1] = decl
    end
  end
  for _, super in ipairs(body.supers) do
    if super.tag == "named" then add_writers(super.decl, name, out, order) end
  end
end

--- Returns a fix for writing to the view `node`, or passing it where a `mut` collection is expected, suggesting
--- `made` (`mut {T}`). For a field, the fix gives the full field declaration in each type that declares it. A `mut`
--- before the field name (`mut items: {T}`) makes the field assignable while leaving the collection a view. When
--- `sparse` is true, `made` is a map instead of the array the field holds because the write may leave a hole.
function Naming.declare_mut(ctx: Ctx, node: Ast.Node, made: string, sparse?: boolean): string
  local at = peel(node)
  local note = if sparse == true then " (a map: this write may leave a hole in an array)" else "" end
  local plain = "declare " .. Context.subject(ctx, node) .. " `" .. made .. "`" .. note .. " where it is made or received"
  if at.kind ~= "Field" then return plain end
  local above = declared_type(ctx, at.object)
  local owner = if above ~= nil then ctx.store:non_nil(above) else nil end
  if owner == nil or owner.tag ~= "named" or Types.inferred_record(owner.decl) or Types.shape_record(owner.decl) then
    return plain
  end
  local index = members_index(ctx, owner.decl, owner.value)
  local held = if index ~= nil then index.by_name[at.name] else nil end
  local member = if held ~= nil then held[1] else nil end
  local written = if member ~= nil and not member.method then ctx.store:non_nil(member.type) else nil end
  if member == nil or written == nil or not (written.tag == "array" or written.tag == "map") then
    return plain
  end
  local types: mut {Decl: Type} = {}
  local writers: mut {Decl} = {}
  add_writers(owner.decl, at.name, types, writers)
  local names: mut {string} = {}
  local open = false
  for _, decl in ipairs(writers) do
    if Naming.fixed(ctx, decl.module) then
      return "write a copy that you make (`local own: " .. made .. " = {}`): a program does not change what a library holds"
    end
    names[#names + 1] = quoted(Naming.owner(decl))
    local t = types[decl]
    open = open or (t ~= nil and t.open ~= 0)
  end
  if #names == 0 then return plain end
  local field = (if member.mut then "mut " else "" end) .. at.name .. ": "
  local places = " in " .. table.concat(names, " and in ")
  -- A field whose type names a type parameter is not declared with the type it has here.
  if open then
    return "declare the field `" .. at.name .. "`" .. places .. " with `mut` before its type: `" .. field ..
      (if sparse == true then "mut {integer: ...}" .. (if written ~= member.type then "?" else "" end) else "mut ..." end) .. "`" .. note
  end
  return "declare the field `" .. field .. made .. (if written ~= member.type then "?" else "" end) .. "`" .. note .. places
end

--- Returns the module of the first union member in `members` whose declaration the program cannot edit, or nil. A
--- text has the functions of the `string` library.
function Naming.library_member(ctx: Ctx, members: {Type}): string?
  for _, m in ipairs(members) do
    if Context.is_text(m) then
      return Naming.GLOBALS
    elseif (m.tag == "named") and Naming.fixed(ctx, m.decl.module) then
      return m.decl.module
    end
  end
  return nil
end

--- Returns `, or declare <name> in every member` for a fix when some of `members` lack `name`. Returns "" if the
--- program cannot edit the declaration of a member that lacks `name`. No program declares a member of a text: its
--- functions belong to the `string` library, and a field read never finds them.
function Naming.or_declare(ctx: Ctx, members: {Type}, name: string): string
  for _, m in ipairs(members) do
    if Context.is_text(m) or not (m.tag == "named") then
      return ""
    elseif Naming.fixed(ctx, m.decl.module) then
      local index = members_index(ctx, m.decl, m.value)
      if index == nil or index.by_name[name] == nil then
        return ""
      end
    end
  end
  return ", or declare " .. quoted(name) .. " in every member"
end

--- Describes the members of a named type `t` when a read of `name` misses. Lists the members `name` may mean
--- ([`Context.nearest`] `close`, then [`NearNames.related`] matches) with their types, then the names of the other
--- members. Returns nil if `t` is not named or has no members. `may` restricts which member names to list when not
--- all of them apply.
function Naming.members_told(ctx: Ctx, t: Type, name: string, close: string, may?: {string}): string?
  local NearNames = require("lang.near_names")
  if not (t.tag == "named") then return nil end
  local index = members_index(ctx, t.decl, t.value)
  if index == nil then return nil end
  local names = may or names_of(ctx, t)
  if #names == 0 then return nil end
  local picked: mut {string} = {}
  local taken: mut {string: boolean} = {}
  local function pick(n: string)
    if n ~= "" and taken[n] == nil and #picked < NearNames.TYPED then
      picked[#picked + 1] = n
      taken[n] = true
    end
  end
  pick(close)
  for _, n in ipairs(NearNames.related(name, names)) do
    pick(n)
  end
  local typed: mut {string} = {}
  for _, n in ipairs(picked) do
    local list = index.by_name[n]
    local first = if list ~= nil then list[1] else nil end
    local shown = if first ~= nil then
      NearNames.cut_signature(Types.display(first.type, ctx.binders, ctx.fn_names, first.params), 120) else "" end
    -- When a type holds a checker type variable (`?0.0`), show the member's name alone.
    typed[#typed + 1] = if shown ~= "" and shown:find("%?%d") == nil then "`" .. n .. ": " .. shown .. "`" else quoted(n) end
  end
  local rest: mut {string} = {}
  local more = 0
  for _, n in ipairs(names) do
    if taken[n] == nil then
      if #rest < NearNames.NAMED then rest[#rest + 1] = n else more = more + 1 end
    end
  end
  local owner = quoted(Naming.owner(t.decl))
  local told = if #typed > 0 then owner .. " has " .. table.concat(typed, ", ") ..
      (if #rest > 0 then "; its other members: " else "" end) else owner .. " has: " end
  if #rest > 0 then
    told = told .. table.concat(rest, ", ") .. (if more > 0 then ", and " .. tostring(more) .. " more" else "" end)
  end
  return told
end

return Naming
