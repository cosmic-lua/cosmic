--- What the modules of the library declare, as JavaScript is to see it: the functions of each, and the types that they take
--- and give, read from the syntax trees of the sources.
---
--- The checker erases an alias, and here the name counts: [`Codec.Bytes`] is a `Uint8Array` in JavaScript and `string` a
--- string. So the names are resolved here, through the aliases and imports of each module, to the declaration that they
--- name. What JavaScript cannot have (a type parameter, `any`) is refused with a reason, and with it the
--- function that needs it.

local Ast = require("lang.ast")
local Fs = require("cosmic.fs")
local Lexer = require("lang.lexer")
local Parser = require("lang.parser")

--- How a value of a type crosses. `held` is an object that stays in cosmic, and of which JavaScript holds a number.
local enum TypeKind
  "text"
  "bytes"
  "integer"
  --- An integer that is a bigint in JavaScript.
  "wide"
  "number"
  "boolean"
  "json"
  "param"
  "row"
  "enum"
  "list"
  "map"
  "record"
  "held"
  "optional"
  "union"
  "function"
end

local record Type
  kind: TypeKind
  --- Its number, which names the functions that read and write it.
  id: integer
  --- How the glue spells it.
  teal: string
  --- How TypeScript spells it, but for a function, whose values are other ones from cosmic than from a page: [`js.page`] does so.
  ts: string
  --- The module that declares it and its name there, for a type that has a name of its own in JavaScript.
  mut module?: string
  mut name?: string
  mut doc?: string
  --- What a list, a map or an optional holds.
  of?: Type
  key?: Type
  --- For an optional that says `false` where others say nil.
  falsy?: boolean
  mut values?: {string}
  mut members?: {Type}
  mut fields?: {Field}
  mut methods?: {Function}
  --- The types that an object is too, as its declaration says.
  mut supers?: {Type}
  --- What a function takes and gives.
  calls?: Function
  --- Whether it is an interface: a value of it is of a type that lists it, so none is made from what a page gives.
  interface?: boolean
  --- For an interface, a record of the same fields, as which a value of it is made.
  maker?: string
  --- Whether a form of it is left out, so that it crosses into cosmic alone.
  partial?: boolean
  --- Whether it has a `__tostring`.
  mut spells?: boolean
  --- Why it cannot cross, found once its parts were read.
  mut refused?: string
end

local record Field
  name: string
  type: Type
  doc: string
end

local record Parameter
  name: string
  type: Type
  --- Whether it is the last, a list of all the values that a caller gives from there on.
  rest?: boolean
end

local record Function
  name: string
  doc: string
  params: {Parameter}
  --- What it gives, more than one where it returns several.
  results: {Type}
  --- Whether it returns nil and a Failure.
  fails: boolean
  --- Whether it is a value of the module, or a field of an object, and no function.
  value: boolean
  --- Whether it sets the field of its name.
  sets?: boolean
end

--- A module as JavaScript sees it.
local record Module
  --- [`cosmic.key`].
  path: string
  --- `key`: what its file in JavaScript is called.
  file: string
  --- `Key`: what the module calls itself.
  name: string
  doc: string
  --- Whether a function of it may wait, so that it gives a promise in JavaScript.
  waits: boolean
  functions: {Function}
  --- The types that have a name here, in the order they were met.
  types: {Type}
end

--- A module and why something of it is left out.
local record Left
  name: string
  why: string
end

local record Library
  modules: {Module}
  --- Every type that was met, by its number.
  types: {Type}
  left: {Left}
end

local record types
  type TypeKind = TypeKind
  type Type = Type
  type Field = Field
  type Parameter = Parameter
  type Function = Function
  type Module = Module
  type Left = Left
  type Library = Library

  --- The modules that a page gets.
  MODULES: {string}
  --- Those of which it gets the types alone.
  TYPES: {string}
  walks: function(one: Function): boolean
  kinds: function(one: Type): {Type}
  says: function(one: Type): string?
end

--- The modules that work in a page: they compute, their files may as well be in memory, or they reach the network by what a browser has. What needs a process or a
--- terminal has no place there, and the helpers for Lua's own tables and strings nothing to add.
types.MODULES = {
  "cosmic.agent", "cosmic.agent.sessions", "cosmic.agent.openrouter", "cosmic.agent.openai", "cosmic.agent.gemini", "cosmic.agent.anthropic", "cosmic.agent.attachment",
  "cosmic.bigint", "cosmic.cbor", "cosmic.cipher", "cosmic.codec", "cosmic.compress", "cosmic.csv", "cosmic.diff", "cosmic.dns", "cosmic.hash", "cosmic.highlight",
  "cosmic.html", "cosmic.http", "cosmic.image", "cosmic.jose", "cosmic.json", "cosmic.jsonschema", "cosmic.key", "cosmic.markdown", "cosmic.mime", "cosmic.net", "cosmic.password", "cosmic.plist",
  "cosmic.protobuf", "cosmic.qr", "cosmic.rand", "cosmic.regex", "cosmic.sqlite", "cosmic.srp", "cosmic.stream", "cosmic.svg", "cosmic.tailnet", "cosmic.tar", "cosmic.time", "cosmic.url", "cosmic.vector",
  "cosmic.webauthn", "cosmic.x509", "cosmic.xml", "cosmic.yaml", "cosmic.zip",
}

--- The modules whose types the ones above take or give, and whose functions a page has no use for.
types.TYPES = { "cosmic.agent.auth", "cosmic.agent.provider", "cosmic.agent.tools", "cosmic.netstack", "cosmic.tailnet.control_map", "cosmic.tailscale", "cosmic.tailscale.node" }

--- The modules whose functions may wait, as for the network: all of them, so that nobody has to know which.
local WAITS <const>: {string: boolean} = {
  ["cosmic.agent"] = true, ["cosmic.agent.anthropic"] = true, ["cosmic.agent.attachment"] = true, ["cosmic.agent.auth"] = true, ["cosmic.agent.gemini"] = true, ["cosmic.agent.openai"] = true, ["cosmic.agent.openrouter"] = true,
  ["cosmic.agent.provider"] = true, ["cosmic.agent.sessions"] = true, ["cosmic.agent.tools"] = true, ["cosmic.http"] = true, ["cosmic.net"] = true, ["cosmic.netstack"] = true, ["cosmic.tailnet"] = true }

--- A declaration of a module: `path` is its name there, with those around it.
local record Declared
  source: Source
  path: string
  node: Ast.Node
  --- The declaration it lies in.
  within?: Declared
  members: mut {string: Declared}
end

local record Source
  path: string
  root: mut {string: Declared}
  chunk: Ast.Chunk
  text: string
  --- The record that the module returns.
  mut returned?: Declared
end

local record Reader
  sources: mut {string: Source}
  --- The name that a public module gives a declaration, by the declaration.
  spelled: mut {Declared: Spelled}
  known: mut {string: Type}
  types: mut {Type}
  left: mut {Left}
end

--- Where JavaScript finds a declaration.
local record Spelled
  module: string
  table: string
  name: string
  --- Whether it is the record that the module returns, which is a type too.
  whole?: boolean
end

--- How Teal spells what is spelled as `one`.
local function teal_of(one: Spelled): string
  return if one.whole == true then one.table else one.table .. "." .. one.name end
end

--- The aliases that cross in a way of their own, by the module that declares them.
local SPECIAL <const>: {string: TypeKind} = {
  ["cosmic.codec Codec.Bytes"] = "bytes",
  ["cosmic.json Json.Value"] = "json",
  ["internal.cosmic.json json.Value"] = "json",
  ["internal.cosmic.sqlite sqlite.Param"] = "param",
  ["cosmic.sqlite Row"] = "row",
  ["cosmic.time Time.Instant"] = "wide",
}
local SPECIAL_TEAL <const>: {TypeKind: string} = { bytes = "string", json = "Json.Value", param = "Sqlite.Param", row = "Sqlite.Row", wide = "integer" }
local SPECIAL_TS <const>: {TypeKind: string} = { bytes = "Uint8Array", json = "JsonValue", param = "SqlValue", row = "SqlValue[]", wide = "bigint" }
--- The records that cosmic knows again by the table itself, so that one made from what a page gives is refused: they stay in cosmic.
local OBJECTS <const>: {string: boolean} = { ["cosmic.agent.provider Provider"] = true, ["cosmic.http Http.Pacer"] = true, ["cosmic.time Time.Zone"] = true }
local PRIMITIVE <const>: {string: TypeKind} = { string = "text", integer = "integer", number = "number", boolean = "boolean" }

--- Why a type of a function does not cross.
local A_FUNCTION <const> = "it gives a function or another value"

local NULLS <const> = "it leaves out each null, and `JSON.parse` does not"

--- What crosses and yet is of no use in JavaScript, or a trap.
local WITHOUT <const>: {string: string} = {
  ["Stream.Lines:each"] = "it ends in the same way after the last line and at a failure: `next` raises",
  ["Agent.counted"] = "it changes the record that it is given",
  ["Net.listener_from"] = "a page has no descriptors", ["Net.receive_listeners"] = "a page has no descriptors",
  ["Tailnet.Node:dial_duplex"] = "its reads wait, and those of `cosmic.stream` give no promise: `dial` does the same",
  ["Tailnet.Options.sock"] = "a page can make none",
  ["Stream.from_fd"] = "a page has no descriptors", ["Stream.to_fd"] = "a page has no descriptors",
  ["Sqlite.Query:each"] = "it ends in the same way after the last row and at a failure: `next` raises",
  ["Json.decode"] = NULLS, ["Json.decode_object"] = NULLS, ["Json.decode_array"] = NULLS, ["Json.decode_lines"] = NULLS, ["Json.line_reader"] = NULLS,
}

--- The words of a doc comment, without its dashes.
local function words(comments: {Lexer.Comment}?): string
  local out: mut {string} = {}
  for _, comment in ipairs(comments or {}) do
    local text = comment.text:match("^%-%-%- ?(.*)$")
    if text ~= nil then out[#out + 1] = text end
  end
  return table.concat(out, "\n")
end

local function members_of(node: Ast.Node): {Ast.Member}
  if node.kind == "Record" or node.kind == "Interface" or node.kind == "Class" then
    return node.members
  end
  return {}
end

--- The name that a declaration of a type binds, or nil for any other node.
local function binding_of(node: Ast.Node): Ast.Binding?
  if node.kind == "Record" or node.kind == "Interface" or node.kind == "Class" or node.kind == "Enum" or node.kind == "Alias" or
      node.kind == "Import" then
    return node.name
  end
  return nil
end

local function typed(node: Ast.Node): {Ast.TypeParam}
  if node.kind == "Record" or node.kind == "Interface" or node.kind == "Class" or node.kind == "Alias" then
    return node.typeparams
  end
  return {}
end

--- The interfaces that a declaration says it is.
local function supers_of(node: Ast.Node): {Ast.Type}
  if node.kind == "Record" or node.kind == "Interface" or node.kind == "Class" then
    return node.supers
  end
  return {}
end

local function has_field(node: Ast.Node, name: string): boolean
  for _, member in ipairs(members_of(node)) do
    if (member.kind == "FieldDecl" or member.kind == "Method") and member.name.name == name then
      return true
    end
  end
  return false
end

--- Notes the declaration `node`, and those in it.
local function declare(source: Source, into: mut {string: Declared}, node: Ast.Node, within?: Declared)
  local binding = binding_of(node)
  if binding == nil then return end
  local path = if within ~= nil then within.path .. "." .. binding.name else binding.name end
  local made: Declared = { source = source, path = path, node = node, within = within, members = {} }
  into[binding.name] = made
  for _, member in ipairs(members_of(node)) do
    declare(source, made.members, member, made)
  end
end

--- The declarations of the module `path`, or nil where the tree has none of that name.
local function source_of(reader: Reader, path: string): Source?
  local had = reader.sources[path]
  if had ~= nil then return had end
  local base = path:gsub("%.", "/")
  for _, file in ipairs({ base .. ".tl", base .. "/init.tl", base .. ".d.tl" }) do
    local text, _ = Fs.read(file)
    if text ~= nil then
      local parsed = Parser.parse(Lexer.lex(text, file), file, if file:sub(-5) == ".d.tl" then "decl" else "tl" end)
      local source: Source = { path = path, root = {}, chunk = parsed.chunk, text = text }
      reader.sources[path] = source
      for _, stat in ipairs(parsed.chunk.body.stats) do
        declare(source, source.root, stat)
        if stat.kind == "Local" then
          -- `local Codec = require("cosmic.codec")` names the types of the module as an import does.
          for i, value in ipairs(stat.values) do
            local binding = stat.bindings[i]
            if binding ~= nil and value.kind == "Call" and value.callee.kind == "Name" and value.callee.text == "require" then
              local named = value.args[1]
              if named ~= nil and named.kind == "String" and source.root[binding.name] == nil then
                local import: Ast.Import = { kind = "Import", first = stat.first, last = stat.last, id = 0, name = binding, module = named.value }
                source.root[binding.name] = { source = source, path = binding.name, node = import, members = {} }
              end
            end
          end
        elseif stat.kind == "Return" then
          local value = stat.values[1]
          if value ~= nil and value.kind == "Name" then
            source.returned = source.root[value.text]
          end
        end
      end
      return source
    end
  end
  return nil
end

--- What `path` names in `from`: a name of the declarations around, of the module, or of one that it imports. `not_here` is an alias
--- whose own name is no answer (`type Row = Row`).
local function find(reader: Reader, source: Source, within: Declared?, path: {string}, not_here?: Declared): Declared?
  local first = path[1]
  if first == nil then return nil end
  local found: Declared? = nil
  local around = within
  while around ~= nil and found == nil do
    local one = around.members[first]
    if one ~= nil and one ~= not_here then found = one end
    if found == nil and around.within == nil and around.path == first then found = around end
    around = around.within
  end
  if found == nil then
    local one = source.root[first]
    if one ~= not_here then found = one end
  end
  for at = 2, #path + 1 do
    if found == nil then return nil end
    -- An import, or an alias of a record, stands for what it names.
    local node = found.node
    if node.kind == "Import" then
      local other = source_of(reader, node.module)
      found = if other ~= nil then other.returned else nil end
    elseif node.kind == "Alias" and at <= #path and node.type.kind == "TypeName" then
      found = find(reader, found.source, found.within, node.type.path, found)
    end
    local name = path[at]
    if found == nil or name == nil then return found end
    found = found.members[name]
  end
  return found
end

--- The declaration at the end of the aliases that begin at `declared`: an alias itself where it names a type that no declaration makes.
local function followed(reader: Reader, declared: Declared): Declared
  local at = declared
  for _ = 1, 20 do
    local node = at.node
    if SPECIAL[at.source.path .. " " .. at.path] ~= nil or node.kind ~= "Alias" or node.type.kind ~= "TypeName" or #node.type.args > 0 then
      return at
    end
    local to = find(reader, at.source, at.within, node.type.path, at)
    if to == nil then return at end
    at = to
  end
  return at
end

--- Gives each declaration that a public module names its name there: the module that declares it first, then any other.
local function spell(reader: Reader, paths: {string})
  for _, own in ipairs({ true, false }) do
    for _, path in ipairs(paths) do
      local source = source_of(reader, path)
      local top = if source ~= nil then source.returned else nil end
      if source ~= nil and top ~= nil then
        local function visit(declared: Declared, name: string)
          for _, member in ipairs(members_of(declared.node)) do
            local binding = binding_of(member)
            local one = if binding ~= nil then declared.members[binding.name] else nil end
            if binding ~= nil and one ~= nil then
              local to = followed(reader, one)
              local full = if name == "" then binding.name else name .. "." .. binding.name end
              if reader.spelled[to] == nil and (not own or to.source == source or to.source.path:sub(1, 9) == "internal.") then
                reader.spelled[to] = { module = path, table = top.path, name = full }
              end
              if one == to then visit(one, full) end
            end
          end
        end
        visit(top, "")
        if own and reader.spelled[top] == nil then
          reader.spelled[top] = { module = path, table = top.path, name = top.path, whole = true }
        end
      end
    end
  end
end

local function made(reader: Reader, key: string, one: Type): Type
  reader.known[key] = one
  reader.types[#reader.types + 1] = one
  return one
end

local function next_id(reader: Reader): integer
  return #reader.types + 1
end

--- `ts` as one word where another follows it.
local function in_brackets(ts: string): string
  return if ts:find(" ", 1, true) ~= nil then "(" .. ts .. ")" else ts end
end

local function optional(reader: Reader, of: Type, falsy: boolean): Type
  if of.kind == "optional" then return of end
  local key = ("%s %d"):format(if falsy then "or false" else "optional" end, of.id)
  local teal = if falsy then of.teal .. " | false" elseif of.kind == "function" or (of.kind == "union" and of.name == nil) then "(" .. of.teal .. ")?" else of.teal .. "?" end
  return reader.known[key] or
    made(reader, key, { kind = "optional", id = next_id(reader), teal = teal, ts = in_brackets(of.ts) .. " | null", of = of, falsy = falsy })
end

local function list_of(reader: Reader, of: Type): Type
  local teal = "{" .. of.teal .. "}"
  local key = ("list %d"):format(of.id)
  return reader.known[key] or made(reader, key, { kind = "list", id = next_id(reader), teal = teal, ts = in_brackets(of.ts) .. "[]", of = of })
end

--- Whether `t`, by its name, is the declaration `owner` itself.
local function receives(reader: Reader, t: Ast.Type?, owner: Declared): boolean
  if t == nil or t.kind ~= "TypeName" then return false end
  local found = find(reader, owner.source, owner, t.path)
  return found ~= nil and followed(reader, found) == owner
end

--- The functions that call each other here.
local record Forms
end

--- `t` as the function `name` of `owner`, whose object it takes first where `method`.
local function signature(reader: Reader, name: string, doc: string, params: {Ast.PType}, rets: Ast.Rets?, source: Source,
                         within: Declared?): (Function) | (nil, string)
  local taken: mut {Parameter} = {}
  for i, param in ipairs(params) do
    if param.type.kind == "TypeMut" then return nil, "it changes what it is given" end
    local got, why = Forms.resolve(reader, param.type, source, within)
    if got == nil then return nil, why end
    taken[i] = if param.variadic then { name = param.name or "more", type = list_of(reader, got), rest = true } else {
      name = param.name or ("value" .. tostring(i)), type = if param.optional then optional(reader, got, false) else got end } end
  end
  local results: mut {Type} = {}
  local fails, maybe = false, false
  if rets ~= nil then
    for _, variadic in ipairs(rets.variadic) do
      if variadic then return nil, "it returns any number of values" end
    end
    local first, second = rets.lists[1], rets.lists[2]
    if #rets.lists > 2 then return nil, "it returns in more than two ways" end
    if second ~= nil then
      local absent, why = second[1], second[2]
      if why ~= nil and why.kind == "TypeOptional" then
        why = why.inner
        maybe = true
      end
      if absent == nil or absent.kind ~= "TypeNil" or why == nil or why.kind ~= "TypeName" or why.path[#why.path] ~= "Failure" then
        return nil, "it returns in two ways, the second no Failure"
      end
      fails = true
    end
    for i, t in ipairs(first or {}) do
      if not (i == 1 and fails and t.kind == "TypeBool") then
        local got, why = Forms.resolve(reader, t, source, within)
        if got == nil then return nil, why end
        -- With `(nil, Failure?)` the end is nil and no Failure.
        results[#results + 1] = if maybe and i == 1 then optional(reader, got, false) else got end
      end
    end
  end
  return { name = name, doc = doc, params = taken, results = results, fails = fails, value = false }
end

--- Whether `one` gives the values of a loop one by one, until it gives none: a page walks it.
local function walks(one: Function): boolean
  local first = one.results[1]
  return #one.params == 0 and not one.fails and first ~= nil and first.kind == "optional"
end

--- The type of a function that takes and gives what `calls` does.
local function function_type(reader: Reader, calls: Function): (Type) | (nil, string)
  local key = "function"
  local takes: mut {string} = {}
  for i, param in ipairs(calls.params) do
    if param.rest == true then return nil, "a function that takes any number of values" end
    key = key .. " " .. param.name .. " " .. tostring(param.type.id)
    takes[i] = param.type.teal
  end
  key = key .. " gives"
  local gives: mut {string} = {}
  for i, result in ipairs(calls.results) do
    key = key .. " " .. tostring(result.id)
    gives[i] = result.teal
  end
  local out = table.concat(gives, ", ")
  if calls.fails then
    key = key .. " or fails"
    out = "(" .. (if out == "" then "true" else out end) .. ") | (nil, Failure)"
  elseif #gives > 1 then
    out = "(" .. out .. ")"
  end
  return reader.known[key] or made(reader, key, {
    kind = "function", id = next_id(reader), teal = "function(" .. table.concat(takes, ", ") .. ")" .. (if out == "" then "" else ": " .. out end), ts = "(...given: never[]) => unknown", calls = calls,
  })
end

--- The parameters of a function or a method that is written out, as those of a type of one.
local function as_types(params: {Ast.Param}): {Ast.PType}?
  local out: mut {Ast.PType} = {}
  for i, param in ipairs(params) do
    local t = param.type
    if t == nil then return nil end
    local name = param.name
    out[i] = { kind = "PType", first = param.first, last = param.last, id = 0, name = if name ~= nil then name.name else nil end, optional = param.optional, variadic = param.variadic, type = t }
  end
  return out
end

local function rest(params: {Ast.PType}): {Ast.PType}
  local out: mut {Ast.PType} = {}
  for i, param in ipairs(params) do
    if i > 1 then out[#out + 1] = param end
  end
  return out
end

--- Whether the doc says that a member is not for callers.
local function hidden(doc: string): boolean
  return doc:find("^Internal[:.]") ~= nil
end

--- Fills `one`, an object that stays in cosmic, with the methods and fields of `declared`.
local function hold(reader: Reader, one: Type, declared: Declared, full: string)
  local methods: mut {Function} = {}
  one.methods = methods
  local supers: mut {Type} = {}
  one.supers = supers
  for _, super in ipairs(supers_of(declared.node)) do
    local of, _ = Forms.resolve(reader, super, declared.source, declared.within)
    if of ~= nil and of.kind == "held" then
      supers[#supers + 1] = of
      for _, method in ipairs(of.methods or {}) do
        local had = has_field(declared.node, method.name)
        for _, other in ipairs(methods) do
          had = had or (other.name == method.name and other.sets == method.sets)
        end
        if not had then methods[#methods + 1] = method end
      end
    end
  end
  for _, member in ipairs(members_of(declared.node)) do
    local got: Function? = nil
    local why: string? = nil
    local name = ""
    if member.kind == "Method" then
      name = member.name.name
      if name == "__tostring" then one.spells = true end
      local first = member.params[1]
      local receiver = if first ~= nil then first.name else nil end
      if name:sub(1, 2) == "__" or hidden(words(member.doc)) or receiver == nil or receiver.name ~= "self" then
        name = ""
      elseif #member.typeparams > 0 then
        why = "it is generic"
      else
        local own: mut {Ast.Param} = {}
        for i, param in ipairs(member.params) do
          if i > 1 then own[#own + 1] = param end
        end
        local params = as_types(own)
        if params == nil then
          why = "a parameter has no type"
        else
          got, why = signature(reader, name, words(member.doc), params, member.rets, declared.source, declared)
        end
      end
    elseif member.kind == "FieldDecl" then
      name = member.name.name
      local t = member.type
      local sets = false
      -- A function that takes the object is a method, and no page's to change.
      local method = t.kind == "TypeFunction" and receives(reader, if t.params[1] ~= nil then t.params[1].type else nil end, declared)
      if member.mut and not method and not hidden(words(member.doc)) then
        local of, _ = Forms.resolve(reader, t, declared.source, declared)
        if of ~= nil then
          local value: Parameter = { name = "value", type = if member.omittable then optional(reader, of, false) else of end }
          local set: Function = { name = name, doc = words(member.doc), params = { value }, results = {}, fails = false, value = false, sets = true }
          methods[#methods + 1] = set
          sets = true
        end
      end
      if t.kind == "TypeFunction" then
        local first = t.params[1]
        if name == "__tostring" then one.spells = true end
        if name:sub(1, 2) == "__" or hidden(words(member.doc)) then
          name = ""
        elseif first == nil or not (first.name == "self" or receives(reader, first.type, declared)) then
          local of, no = Forms.resolve(reader, t, declared.source, declared)
          why = no
          if of ~= nil and sets then
            got = { name = name, doc = words(member.doc), params = {}, results = { if member.omittable then optional(reader, of, false) else of end }, fails = false, value = true }
          elseif of ~= nil then
            why = "it is a function that takes no object"
          end
        elseif member.omittable or #t.typeparams > 0 then
          why = "it may be absent, or is generic"
        else
          got, why = signature(reader, name, words(member.doc), rest(t.params), t.rets, declared.source, declared)
        end
      elseif hidden(words(member.doc)) then
        name = ""
      else
        local of, no = Forms.resolve(reader, t, declared.source, declared)
        why = no
        if of ~= nil then
          got = { name = name, doc = words(member.doc), params = {}, results = { if member.omittable then optional(reader, of, false) else of end }, fails = false, value = true }
        end
      end
    end
    if got ~= nil then
      methods[#methods + 1] = got
    elseif name ~= "" then
      reader.left[#reader.left + 1] = { name = full .. ":" .. name, why = why or "" }
    end
  end
end

--- Whether a value of `declared` stays in cosmic: a class, a userdata, or a record with functions of its own.
local function stays(reader: Reader, declared: Declared): boolean
  if declared.node.kind == "Class" or OBJECTS[declared.source.path .. " " .. declared.path] == true then
    return true
  end
  for _, member in ipairs(members_of(declared.node)) do
    if member.kind == "Userdata" then return true end
    if member.kind == "FieldDecl" and member.type.kind == "TypeFunction" and not member.omittable then
      local first = member.type.params[1]
      if first ~= nil and (first.name == "self" or receives(reader, first.type, declared)) then
        return true
      end
    end
  end
  for _, super in ipairs(supers_of(declared.node)) do
    local of = if super.kind == "TypeName" then find(reader, declared.source, declared.within, super.path) else nil end
    if of ~= nil and stays(reader, followed(reader, of)) then return true end
  end
  return false
end

--- The name of a record beside the interface `declared` that is one and has no field of its own, or nil.
local function maker_of(reader: Reader, declared: Declared): string?
  local around = declared.within
  if around == nil or declared.node.kind ~= "Interface" then return nil end
  for _, member in ipairs(members_of(around.node)) do
    local super = if member.kind == "Record" then member.supers[1] else nil end
    if member.kind == "Record" and #member.supers == 1 and receives(reader, super, declared) then
      local own = false
      for _, field in ipairs(member.members) do
        if field.kind ~= "FieldDecl" or not has_field(declared.node, field.name.name) then
          own = true
        end
      end
      local beside = around.members[member.name.name]
      local spelled = if beside ~= nil then reader.spelled[beside] else nil end
      if not own and spelled ~= nil then return spelled.table .. "." .. spelled.name end
    end
  end
  return nil
end

--- The type that the declaration `declared` makes.
local function resolve_declared(reader: Reader, declared: Declared): (Type) | (nil, string)
  local key = "declared " .. declared.source.path .. " " .. declared.path
  local had = reader.known[key]
  if had ~= nil then return had end
  local node = declared.node
  local special = SPECIAL[declared.source.path .. " " .. declared.path]
  if special ~= nil then
    return made(reader, key, { kind = special, id = next_id(reader), teal = SPECIAL_TEAL[special] or "", ts = SPECIAL_TS[special] or "" })
  end
  if #typed(node) > 0 then return nil, ("`%s` is generic"):format(declared.path) end
  local spelled = reader.spelled[declared]
  if node.kind == "Alias" then
    if node.type.kind == "TypeUnion" and spelled ~= nil then
      -- A union with a name may hold itself, so the name is known before its members are.
      local full = spelled.table .. "." .. spelled.name
      local one = made(reader, key, { kind = "union", id = next_id(reader), teal = full, ts = full, module = spelled.module, name = spelled.name, doc = words(node.name.doc) })
      local plain, why = Forms.resolve(reader, node.type, declared.source, declared.within)
      if plain == nil then
        one.refused = why
        return nil, why
      end
      if plain.kind == "union" then
        one.members = plain.members
      else
        one.members = { plain }
      end
      return one
    end
    return Forms.resolve(reader, node.type, declared.source, declared.within)
  end
  if spelled == nil then
    return nil, ("no module here has the type `%s` of %s"):format(declared.path, declared.source.path)
  end
  local full = spelled.table .. "." .. spelled.name
  if full == "Failure" or spelled.table == "Failure" then
    return nil, "a Failure is a value of it"
  end
  local binding = binding_of(node)
  local doc = words(if binding ~= nil then binding.doc else nil end)
  if node.kind == "Enum" then
    if node.numeric == true then return nil, ("`%s` is an enum of numbers"):format(full) end
    local values: mut {string} = {}
    for i, value in ipairs(node.values) do
      values[i] = value.value
    end
    return made(reader, key, { kind = "enum", id = next_id(reader), teal = full, ts = full, module = spelled.module, name = spelled.name, doc = doc, values = values })
  end
  if node.kind ~= "Record" and node.kind ~= "Class" and node.kind ~= "Interface" then
    return nil, ("`%s` is no type of a value"):format(full)
  end
  if stays(reader, declared) then
    local one = made(reader, key, { kind = "held", id = next_id(reader), teal = teal_of(spelled), ts = full, module = spelled.module, name = spelled.name, doc = doc })
    hold(reader, one, declared, full)
    return one
  end
  if node.kind == "Record" and node.array ~= nil then
    return nil, ("`%s` is a list with fields"):format(full)
  end
  local fields: mut {Field} = {}
  for _, super in ipairs(node.supers) do
    local from, why = Forms.resolve(reader, super, declared.source, declared.within)
    if from == nil then return nil, why end
    for _, field in ipairs(from.fields or fields) do
      if not has_field(node, field.name) then fields[#fields + 1] = field end
    end
  end
  local one = made(reader, key, { kind = "record", id = next_id(reader), teal = full, ts = full, module = spelled.module, name = spelled.name, doc = doc, fields = fields, interface = node.kind == "Interface", maker = maker_of(reader, declared) })
  for _, member in ipairs(node.members) do
    if member.kind == "FieldDecl" then
      local of, why = Forms.resolve(reader, member.type, declared.source, declared)
      local without = WITHOUT[full .. "." .. member.name.name]
      if without ~= nil then
        reader.left[#reader.left + 1] = { name = full .. "." .. member.name.name, why = without }
      elseif of ~= nil then
        local field: Field = { name = member.name.name, type = if member.omittable then optional(reader, of, false) else of end, doc = words(member.doc) }
        fields[#fields + 1] = field
      elseif member.omittable then
        reader.left[#reader.left + 1] = { name = full .. "." .. member.name.name, why = why }
      else
        local refused = ("`%s` has `%s`: %s"):format(full, member.name.name, why)
        one.refused = refused
        return nil, refused
      end
    end
  end
  return one
end

--- The word that the field `kind` of a record always holds, which tells it from others of a union, or nil.
local function says(one: Type): string?
  for _, field in ipairs(one.fields or {}) do
    local values = field.type.values or {}
    if field.name == "kind" and #values == 1 then return values[1] end
  end
  return nil
end

--- A union: of words an enum, of a type and nil or false an optional, and of any others what JavaScript can tell apart.
local function resolve_union(reader: Reader, node: Ast.TypeUnion, source: Source, within: Declared?): (Type) | (nil, string)
  local members: mut {Type} = {}
  local values: mut {string} = {}
  local absent, falsy, partial = false, false, false
  for _, t in ipairs(node.members) do
    if t.kind == "TypeString" then
      values[#values + 1] = t.value
    elseif t.kind == "TypeNil" then
      absent = true
    elseif t.kind == "TypeBool" and not t.value then
      falsy = true
    else
      local got, why = Forms.resolve(reader, t, source, within)
      if got == nil then return nil, why end
      if got.kind == "function" then
        -- Any other form of it still crosses, into cosmic.
        partial = true
      elseif got.kind == "union" then
        for _, one in ipairs(got.members or {}) do
          members[#members + 1] = one
        end
      else
        members[#members + 1] = got
      end
    end
  end
  if #values > 0 then
    local spelled: mut {string} = {}
    for i, value in ipairs(values) do
      spelled[i] = ("%q"):format(value)
    end
    local text = table.concat(spelled, " | ")
    members[#members + 1] = reader.known["enum " .. text] or made(reader, "enum " .. text, { kind = "enum", id = next_id(reader), teal = text, ts = text, values = values })
  end
  local first = members[1]
  if first == nil then return nil, if partial then A_FUNCTION else "a union of nothing" end end
  if partial then
    return made(reader, "partial " .. tostring(next_id(reader)), {
      kind = "union", id = next_id(reader), teal = first.teal, ts = first.ts, members = { first }, partial = true,
    })
  end
  if #members == 1 then
    return if absent or falsy then optional(reader, first, falsy) else first end
  end
  if falsy then return nil, "a union of several types and false" end
  local teal: mut {string} = {}
  local ts: mut {string} = {}
  local key = "union"
  local tables, held = 0, 0
  for i, one in ipairs(members) do
    teal[i], ts[i] = one.teal, one.ts
    -- Not by how it is spelled: [`Codec.Bytes`] and `string` are one word in Teal.
    key = key .. " " .. tostring(one.id)
    if one.kind == "list" or one.kind == "map" or one.kind == "record" then tables = tables + 1 end
    if one.kind == "held" then held = held + 1 end
    if one.kind == "json" or one.kind == "param" or one.kind == "row" or one.kind == "optional" then
      return nil, "a union with a type of many forms"
    end
  end
  local told: mut {string: boolean} = {}
  for _, one in ipairs(members) do
    local word = says(one)
    if word ~= nil and told[word] ~= true then
      told[word] = true
      tables = tables - 1
    end
  end
  if tables > 1 or (tables == 1 and next(told) ~= nil) then
    return nil, "a union with two kinds of table"
  end
  if tables == 1 and held > 0 then return nil, "a union of a table and an object" end
  local text = table.concat(teal, " | ")
  local one = reader.known[key] or
    made(reader, key, { kind = "union", id = next_id(reader), teal = text, ts = table.concat(ts, " | "), members = members })
  return if absent then optional(reader, one, false) else one end
end

function Forms.resolve(reader: Reader, t: Ast.Type, source: Source, within: Declared?): (Type) | (nil, string)
  if t.kind == "TypeMut" then
    local of, why = Forms.resolve(reader, t.inner, source, within)
    if of == nil then return nil, why end
    if of.kind ~= "list" and of.kind ~= "map" then return of end
    local key = "mut " .. tostring(of.id)
    return reader.known[key] or made(reader, key, { kind = of.kind, id = next_id(reader), teal = "mut " .. of.teal, ts = of.ts, key = of.key, of = of.of })
  end
  if t.kind == "TypeOptional" then
    local of, why = Forms.resolve(reader, t.inner, source, within)
    if of == nil then return nil, why end
    return optional(reader, of, false)
  end
  if t.kind == "TypeUnion" then return resolve_union(reader, t, source, within) end
  if t.kind == "TypeArray" then
    local of, why = Forms.resolve(reader, t.element, source, within)
    if of == nil then return nil, why end
    return list_of(reader, of)
  end
  if t.kind == "TypeMap" then
    local by, why = Forms.resolve(reader, t.key, source, within)
    if by == nil then return nil, why end
    local of, why2 = Forms.resolve(reader, t.value, source, within)
    if of == nil then return nil, why2 end
    if by.kind ~= "text" and by.kind ~= "integer" and by.kind ~= "enum" and by.kind ~= "bytes" then
      return nil, "a map by `" .. by.teal .. "`"
    end
    local teal = "{" .. by.teal .. ": " .. of.teal .. "}"
    local key = ("map %d %d"):format(by.id, of.id)
    local ts = if by.kind == "text" then ("{[key: string]: %s}"):format(of.ts) elseif by.kind == "enum" then ("{[key in %s]?: %s}"):format(by.ts, of.ts)
      else ("Map<%s, %s>"):format(by.ts, of.ts) end
    return reader.known[key] or made(reader, key, { kind = "map", id = next_id(reader), teal = teal, ts = ts, key = by, of = of })
  end
  if t.kind == "TypeFunction" then
    if #t.typeparams > 0 then return nil, "a generic function" end
    local calls, why = signature(reader, "", "", t.params, t.rets, source, within)
    if calls == nil then return nil, why end
    return function_type(reader, calls)
  end
  -- A field that says one thing or is absent.
  if t.kind == "TypeBool" and t.value then
    return reader.known["true"] or made(reader, "true", { kind = "boolean", id = next_id(reader), teal = "true", ts = "true" })
  end
  if t.kind ~= "TypeName" then return nil, "a type that JavaScript has no form for" end
  local name = table.concat(t.path, ".")
  local primitive = PRIMITIVE[name]
  if primitive ~= nil then
    local ts = if primitive == "text" then "string" elseif primitive == "integer" then "number" else name end
    return reader.known[name] or made(reader, name, { kind = primitive, id = next_id(reader), teal = name, ts = ts })
  end
  if #t.args > 0 then return nil, "a generic type" end
  local found = find(reader, source, within, t.path)
  if found == nil then return nil, ("the type `%s`"):format(name) end
  local got, why = resolve_declared(reader, followed(reader, found))
  if got == nil then return nil, why end
  local refused = got.refused
  if refused ~= nil then return nil, refused end
  return got
end

--- Whether `one` holds, somewhere, a type that was refused after another took it (a type that holds itself), or one that cannot cross in the
--- direction `into` cosmic. `seen` is what was looked at in that direction, and `other` in the other one.
local function broken(one: Type, into: boolean, seen: mut {Type: boolean}, other: mut {Type: boolean}): string?
  if one.refused ~= nil then return one.refused end
  if seen[one] == true then return nil end
  seen[one] = true
  if one.interface == true and one.maker == nil and into then
    return ("`%s` is an interface"):format(one.teal)
  end
  if one.partial == true and not into then return A_FUNCTION end
  if one.kind == "row" and into then return "it takes a row" end
  if one.kind == "param" and not into then return "it gives a parameter of SQL" end
  local of, key = one.of, one.key
  local held = if of ~= nil then broken(of, into, seen, other) else nil end
  if held ~= nil then return held end
  local by = if key ~= nil then broken(key, into, seen, other) else nil end
  if by ~= nil then return by end
  for _, member in ipairs(one.members or {}) do
    local why = broken(member, into, seen, other)
    if why ~= nil then return why end
  end
  for _, field in ipairs(one.fields or {}) do
    local why = broken(field.type, into, seen, other)
    if why ~= nil then return why end
  end
  local calls = one.calls
  if calls ~= nil then
    -- What a function of JavaScript takes comes from cosmic, and what it gives goes there.
    for _, param in ipairs(calls.params) do
      local why = broken(param.type, not into, other, seen)
      if why ~= nil then return why end
    end
    for _, result in ipairs(calls.results) do
      local why = broken(result, into, seen, other)
      if why ~= nil then return why end
    end
  end
  return nil
end

--- `all` without the functions that cannot cross, which are noted under `prefix`.
local function crossing(reader: Reader, all: {Function}, prefix: string): {Function}
  local out: mut {Function} = {}
  for _, one in ipairs(all) do
    local why: string? = WITHOUT[prefix .. one.name]
    for _, param in ipairs(one.params) do
      why = why or broken(param.type, true, {}, {})
    end
    for _, result in ipairs(one.results) do
      why = why or broken(result, false, {}, {})
    end
    if why == nil then
      out[#out + 1] = one
    else
      reader.left[#reader.left + 1] = { name = prefix .. one.name, why = why }
    end
  end
  return out
end

--- The module `path`, with its functions and values unless a page gets its `types_alone`.
local function read_module(reader: Reader, path: string, types_alone: boolean): Module?
  local source = source_of(reader, path)
  local top = if source ~= nil then source.returned else nil end
  if source == nil or top == nil then
    reader.left[#reader.left + 1] = { name = path, why = "it returns no record of its own" }
    return nil
  end
  local functions: mut {Function} = {}
  local docs: mut {string: string} = {}
  local seen: mut {string: boolean} = {}
  local function add(name: string, got: Function?, why: string?)
    if got ~= nil then
      functions[#functions + 1] = got
    else
      reader.left[#reader.left + 1] = { name = top.path .. "." .. name, why = why or "" }
    end
  end
  local members: {Ast.Member} = if types_alone then {} else members_of(top.node) end
  local stats: {Ast.Node} = if types_alone then {} else source.chunk.body.stats end
  for _, member in ipairs(members) do
    if member.kind == "FieldDecl" then docs[member.name.name] = words(member.doc) end
  end
  for _, stat in ipairs(stats) do
    local of, called = if stat.kind == "Function" then stat.path[1] else nil end, if stat.kind == "Function" then stat.path[2] else nil end
    if stat.kind == "Function" and #stat.path == 2 and of ~= nil and called ~= nil and of.text == top.path then
      local name = called.text
      local own = words(stat.doc)
      local doc = if own ~= "" then own else docs[name] or "" end
      seen[name] = true
      if not hidden(doc) then
        local params = as_types(stat.fn.params)
        if #stat.typeparams > 0 then
          add(name, nil, "it is generic")
        elseif params == nil then
          add(name, nil, "a parameter has no type")
        else
          local got, why = signature(reader, name, doc, params, stat.fn.rets, source, top)
          add(name, got, why)
        end
      end
    end
  end
  for _, member in ipairs(members) do
    if member.kind == "FieldDecl" and seen[member.name.name] ~= true then
      local name, t, doc = member.name.name, member.type, words(member.doc)
      if hidden(doc) then
        seen[name] = true
      elseif t.kind == "TypeFunction" then
        if #t.typeparams > 0 or member.omittable then
          add(name, nil, "it is generic, or may be absent")
        else
          local got, why = signature(reader, name, doc, t.params, t.rets, source, top)
          add(name, got, why)
        end
      else
        local of, why = Forms.resolve(reader, t, source, top)
        add(name, if of ~= nil then { name = name, doc = doc, params = {}, results = { if member.omittable then optional(reader, of, false) else of end }, fails = false, value = true } else nil end, why)
      end
    end
  end
  local lead: mut {string} = {}
  for line in source.text:gmatch("([^\n]*)\n") do
    local text = line:match("^%-%-%- ?(.*)$")
    if text == nil or text == "" then break end
    lead[#lead + 1] = text
  end
  return { path = path, file = (path:gsub("^cosmic%.", ""):gsub("%.", "_")), name = top.path, doc = table.concat(lead, "\n"), waits = WAITS[path] == true, functions = functions, types = {} }
end

--- `one`, an object, and each type that it is too.
local function kinds(one: Type): {Type}
  local all: mut {Type} = { one }
  local seen: mut {Type: boolean} = { [one] = true }
  local at = 1
  while true do
    local next_one = all[at]
    if next_one == nil then return all end
    for _, super in ipairs(next_one.supers or {}) do
      if seen[super] ~= true then
        seen[super] = true
        all[#all + 1] = super
      end
    end
    at = at + 1
  end
end

--- Notes `one`, and all that a value of it leads to.
local function reach(one: Type, reached: mut {Type: boolean})
  if reached[one] == true then return end
  reached[one] = true
  local of, key = one.of, one.key
  if of ~= nil then reach(of, reached) end
  if key ~= nil then reach(key, reached) end
  for _, member in ipairs(one.members or {}) do
    reach(member, reached)
  end
  for _, field in ipairs(one.fields or {}) do
    reach(field.type, reached)
  end
  Forms.reach_all(one.methods or {}, reached)
  for _, super in ipairs(one.supers or {}) do
    reach(super, reached)
  end
  local calls = one.calls
  if calls ~= nil then Forms.reach_all({ calls }, reached) end
end

function Forms.reach_all(functions: {Function}, reached: mut {Type: boolean})
  for _, one in ipairs(functions) do
    for _, param in ipairs(one.params) do
      reach(param.type, reached)
    end
    for _, result in ipairs(one.results) do
      reach(result, reached)
    end
  end
end

--- What JavaScript can have of the modules `paths`, and of the types of those in `only_types`, read from the tree in the working directory.
function types.read(paths: {string}, only_types?: {string}): types.Library
  local reader: Reader = { sources = {}, spelled = {}, known = {}, types = {}, left = {} }
  local all: mut {string} = {}
  for _, some in ipairs({ paths, only_types or {} }) do
    for _, path in ipairs(some) do
      all[#all + 1] = path
    end
  end
  spell(reader, all)
  local modules: mut {Module} = {}
  for i, path in ipairs(all) do
    local module = read_module(reader, path, i > #paths)
    if module ~= nil then modules[#modules + 1] = module end
  end
  -- A type may be refused after a function took it, so what crosses is known only now.
  for _, one in ipairs(reader.types) do
    local methods = one.methods
    if methods ~= nil then one.methods = crossing(reader, methods, one.teal .. ":") end
  end
  local crossed: mut {{Function}} = {}
  local reached: mut {Type: boolean} = {}
  for i, module in ipairs(modules) do
    local functions = crossing(reader, module.functions, module.name .. ".")
    crossed[i] = functions
    Forms.reach_all(functions, reached)
  end
  local out: mut {Module} = {}
  for i, module in ipairs(modules) do
    local named: mut {Type} = {}
    for _, one in ipairs(reader.types) do
      if one.module == module.path and one.refused == nil and reached[one] == true then
        named[#named + 1] = one
      end
    end
    out[i] = { path = module.path, file = module.file, name = module.name, doc = module.doc, waits = module.waits, functions = crossed[i] or {}, types = named }
  end
  return { modules = out, types = reader.types, left = reader.left }
end

types.walks = walks
types.kinds = kinds
types.says = says

return types
