--- The canonical text of a type and of a declaration, and the digest and the key in the store that are made of it
--- ("Text" in [`lang.types`]).

local Digests = require("internal.cosmic.digests")
local type TypeForms = require("lang.type_forms")
local type Fn = TypeForms.Fn
local type Type = TypeForms.Type
local type Decl = TypeForms.Decl
local type Alt = TypeForms.Alt
local type Body = TypeForms.Body
local TypeShow = require("lang.type_show")

local record TypeText
end

--- The maximum number of types [`Types.encode`] writes.
local TEXT_LIMIT <const> = 100000

--- The number of hex digits kept for a digest.
local DIGEST_LENGTH <const> = 32

-- Text -----------------------------------------------------------------------

--- Returns `s` in quotes, escaping with a backslash and three digits every byte that could end the string or is not
--- printable ASCII, so that the result is always ASCII.
function TypeText.quote(s: string): string
  local escaped = s:gsub('[%c"\\\127-\255]', function(c: string): string
    local code = assert(c:byte(), "the pattern matches one byte")
    return string.format("\\%03d", code)
  end)
  return '"' .. escaped .. '"'
end

--- Returns the text of `alt`, with its parts written by `sub`.
function TypeText.render_alt(alt: Alt, sub: function(Type): string): string
  local parts: mut {string} = {}
  for _, item in ipairs(alt.items) do
    parts[#parts + 1] = sub(item)
  end
  local tail = alt.tail
  if tail ~= nil then
    parts[#parts + 1] = "(... " .. sub(tail) .. ")"
  end
  return "(" .. table.concat(parts, " ") .. ")"
end

--- Returns the text of `t` with each part written by `sub`: the canonical text when `sub` returns the part's text,
--- the store's table key when `sub` returns the part's id, and the input to the digest hash when `sub` returns the
--- part's digest.
function TypeText.render(t: Type, sub: function(Type): string): string
  if (t.atom == true) then
    return t.tag
  elseif (t.tag == "named") then
    local parts: mut {string} = { if t.value then "(val " else "(ref " end, t.decl.text }
    for _, a in ipairs(t.args) do
      parts[#parts + 1] = " " .. sub(a)
    end
    parts[#parts + 1] = ")"
    return table.concat(parts)
  elseif (t.tag == "array") then
    return "(" .. (if t.mut then "marray " else "array " end) .. sub(t.element) .. ")"
  elseif (t.tag == "map") then
    return "(" .. (if t.mut then "mmap " else "map " end) .. sub(t.key) .. " " .. sub(t.value) .. ")"
  elseif (t.tag == "union") then
    local parts: mut {string} = { "(union" }
    for _, m in ipairs(t.members) do
      parts[#parts + 1] = " " .. sub(m)
    end
    if t.nilable then
      parts[#parts + 1] = " nil"
    end
    parts[#parts + 1] = ")"
    return table.concat(parts)
  elseif (t.tag == "var") then
    return "(var " .. tostring(t.depth) .. " " .. tostring(t.index) .. ")"
  elseif not ((t.tag == "fn")) then
    return ""
  end
  local f: Fn = t
  local parts: mut {string} = { "(fn (tp" }
  for _, tp in ipairs(f.tparams) do
    local bound = tp.bound
    parts[#parts + 1] = if bound ~= nil then " " .. sub(bound) else " _" end
  end
  parts[#parts + 1] = ") ("
  local params: mut {string} = {}
  for _, p in ipairs(f.params) do
    params[#params + 1] = if p.omittable == true then "(opt " .. sub(p.type) .. ")" else sub(p.type) end
  end
  local rest = f.rest
  if rest ~= nil then
    params[#params + 1] = "(rest " .. sub(rest) .. ")"
  end
  parts[#parts + 1] = table.concat(params, " ")
  parts[#parts + 1] = ") (rets"
  for _, alt in ipairs(f.rets) do
    parts[#parts + 1] = " " .. TypeText.render_alt(alt, sub)
  end
  parts[#parts + 1] = "))"
  return table.concat(parts)
end

function TypeText.id_text(t: Type): string
  return tostring(t.id)
end

function TypeText.digest_text(t: Type): string
  local cached = t.digest
  if cached ~= "" then
    return cached
  end
  local d = Digests.hex_sha256(TypeText.render(t, TypeText.digest_text)):sub(1, DIGEST_LENGTH)
  t.digest = d
  return d
end

local function encode_text(t: Type): string
  return TypeText.render(t, encode_text)
end

--- Returns the text of `t`, or raises if it would be too large.
function TypeText.written(t: Type): string
  -- TODO: write a part that a type holds many times once, with a name, so that the text of a
  -- type that shares its parts is as large as the type, once a declaration in the tree has text
  -- past the limit: until then the limit stands in.
  if t.weight > TEXT_LIMIT then
    error("types: the text of " .. TypeShow.display(t) .. " is too large, " .. tostring(t.weight) .. " types", 3)
  end
  return TypeText.render(t, encode_text)
end

-- Declaration text -----------------------------------------------------------------

--- Returns ` (params "a" "b")` for the names a function field's parameters were declared with, or "" if `params` is
--- nil.
local function params_text(params?: {string}): string
  if params == nil then return "" end
  local quoted_names: mut {string} = {}
  for _, name in ipairs(params) do
    quoted_names[#quoted_names + 1] = TypeText.quote(name)
  end
  return " (params " .. table.concat(quoted_names, " ") .. ")"
end

--- Returns `(opt T)` for an omittable slot (a parameter or a field), or `T`.

local function slot_text(type_: Type, omittable: boolean?): string
  if omittable == true then
    return "(opt " .. TypeText.written(type_) .. ")"
  end
  return TypeText.written(type_)
end

--- Returns the text of `decl` with `body`.
function TypeText.declaration_text(decl: Decl, body: Body): string
  local parts: mut {string} = { "(decl ", decl.kind, " ", decl.text }
  parts[#parts + 1] = " (tparams"
  for _, tp in ipairs(body.tparams) do
    parts[#parts + 1] = " (tparam " .. TypeText.quote(tp.name)
    local bound = tp.bound
    if bound ~= nil then
      parts[#parts + 1] = " " .. TypeText.written(bound)
    end
    parts[#parts + 1] = ")"
  end
  parts[#parts + 1] = ") (supers"
  for _, super in ipairs(body.supers) do
    parts[#parts + 1] = " " .. TypeText.written(super)
  end
  parts[#parts + 1] = ") (fields"
  for _, field in ipairs(body.fields) do
    parts[#parts + 1] = " (field " .. TypeText.quote(field.name) .. (if field.mut == true then " mut " else " " end) ..
      slot_text(field.type, field.omittable) .. params_text(field.params) .. ")"
  end
  parts[#parts + 1] = ") (elements"
  local array = body.array
  if array ~= nil then
    parts[#parts + 1] = (if body.array_mut == true then " mut " else " " end) .. TypeText.written(array)
  end
  parts[#parts + 1] = ") (methods"
  for _, method in ipairs(body.methods) do
    parts[#parts + 1] = " (method " .. TypeText.quote(method.name) .. " " .. TypeText.written(method.type) .. params_text(method.params) .. ")"
  end
  parts[#parts + 1] = ") (values"
  for _, v in ipairs(body.values) do
    parts[#parts + 1] = " " .. TypeText.quote(v)
  end
  parts[#parts + 1] = ")"
  local numbers = body.numbers
  if numbers ~= nil then
    parts[#parts + 1] = " (numbers"
    for _, n in ipairs(numbers) do
      parts[#parts + 1] = " " .. TypeText.quote(tostring(n))
    end
    parts[#parts + 1] = ")"
  end
  local named = body.alias
  if named ~= nil then
    parts[#parts + 1] = " (alias " .. TypeText.written(named) .. ")"
  end
  local ddl = body.schema
  if ddl ~= nil then
    parts[#parts + 1] = " (schema " .. TypeText.quote(ddl) .. ")"
  end
  parts[#parts + 1] = ")"
  return table.concat(parts)
end

--- Returns the text spelled by a shape declaration's name: its fields as a declaration writes them.
function TypeText.shape_fields_text(fields: {TypeForms.Field}): string
  local parts: mut {string} = {}
  for _, field in ipairs(fields) do
    parts[#parts + 1] = " (field " .. TypeText.quote(field.name) .. " " .. slot_text(field.type, field.omittable) .. ")"
  end
  return table.concat(parts)
end

function TypeText.encode_declaration(decl: Decl): string
  local body = decl.body
  if body == nil then
    error("types: " .. decl.name .. " has no body", 2)
  end
  return TypeText.declaration_text(decl, body)
end

return TypeText
