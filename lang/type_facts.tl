--- Answers about one type that need no store: its parts, whether it may be nil or false, whether it keys a map, and the
--- names of literal types and of records written in braces. [`lang.types`] offers them.

local type TypeForms = require("lang.type_forms")
local type Var = TypeForms.Var
local type Fn = TypeForms.Fn
local type Type = TypeForms.Type
local type Decl = TypeForms.Decl

local record TypeFacts
  LITERALS: string
  SHAPES: string
end

--- Adds the parameter and return types of `f` to `parts`, in order.
local function add_signature(parts: mut {Type}, f: Fn)
  for _, p in ipairs(f.params) do
    parts[#parts + 1] = p.type
  end
  local rest = f.rest
  if rest ~= nil then
    parts[#parts + 1] = rest
  end
  for _, alt in ipairs(f.rets) do
    for _, item in ipairs(alt.items) do
      parts[#parts + 1] = item
    end
    local tail = alt.tail
    if tail ~= nil then
      parts[#parts + 1] = tail
    end
  end
end

function TypeFacts.signature(f: Fn): {Type}
  local parts: mut {Type} = {}
  add_signature(parts, f)
  return parts
end

function TypeFacts.parts_of(t: Type): {Type}
  local parts: mut {Type} = {}
  if (t.tag == "named") then
    return t.args
  elseif (t.tag == "array") then
    parts = { t.element }
  elseif (t.tag == "map") then
    parts = { t.key, t.value }
  elseif (t.tag == "union") then
    return t.members
  elseif (t.tag == "fn") then
    for _, tp in ipairs(t.tparams) do
      local bound = tp.bound
      if bound ~= nil then
        parts[#parts + 1] = bound
      end
    end
    add_signature(parts, t)
  end
  return parts
end

function TypeFacts.kept_names(held: {string}?, names: {string}): {string}
  if held == nil then
    return names
  end
  if #held ~= #names then
    return held
  end
  for i, n in ipairs(names) do
    if held[i] ~= n then
      return {}
    end
  end
  return held
end

function TypeFacts.builtin_bound(t: Type): boolean
  return t.tag == "Ordered" or t.tag == "Numeric" or t.tag == "Key" or t.tag == "Some"
end

function TypeFacts.keys_a_map(t: Type): boolean
  if t.tag == "integer" or t.tag == "string" or t.tag == "boolean" then
    return true
  elseif (t.tag == "named") then
    local kind = t.decl.kind
    return kind == "record" or kind == "class" or kind == "interface" or kind == "userdata" or kind == "enum" or
      kind == "integer_enum"
  end
  return false
end

function TypeFacts.any_table(t: Type): boolean
  return t.tag == "map" and t.key.tag == "any" and t.value.tag == "any" and not t.mut
end

function TypeFacts.inferred_record(decl: Decl): boolean
  return decl.inferred == true
end

--- The module that holds the single-value enums used for string literal types.
TypeFacts.LITERALS = "@"
--- The module that holds the records written in braces.
TypeFacts.SHAPES = "{}"

local HEX_DIGITS = "0123456789abcdef"

--- Returns the declaration name for the literal type of `value`: `__` followed by its bytes in hexadecimal, which
--- works for any string and is always a valid name.
function TypeFacts.literal_name(value: string): string
  local hex = value:gsub(".", function(c: string): string
    return string.format("%02x", (assert(c:byte(), "a character has a byte")))
  end)
  return "__" .. hex
end

--- Returns the declaration name for a shape spelling `text`: `__` followed by letters and digits as they are and each
--- other byte as `_` and two hexadecimal digits, so a shape whose fields reference another shape grows only by what
--- it adds, not twofold.
function TypeFacts.shape_name(text: string): string
  local escaped = text:gsub("[^%w]", function(c: string): string
    return string.format("_%02x", (assert(c:byte(), "a character has a byte")))
  end)
  return "__" .. escaped
end

--- Returns the text a shape's declaration name spells, or nil if `name` is not a shape declaration name.
function TypeFacts.shape_of_name(name: string): string?
  local escaped = name:match("^__([%w_]*)$")
  if escaped == nil or escaped:gsub("_[0-9a-f][0-9a-f]", ""):find("_", 1, true) ~= nil then
    return nil
  end
  local out = escaped:gsub("_([0-9a-f][0-9a-f])", function(pair: string): string
    local high = assert(HEX_DIGITS:find(pair:sub(1, 1), 1, true), "a hexadecimal digit")
    local low = assert(HEX_DIGITS:find(pair:sub(2, 2), 1, true), "a hexadecimal digit")
    return string.char((high - 1) * 16 + low - 1)
  end)
  -- One text has one name: a letter written as `_xx` names no shape.
  return if TypeFacts.shape_name(out) == name then out else nil end
end

--- Returns the value a literal's declaration name spells, or nil if `name` is not a literal declaration name.
function TypeFacts.literal_of_name(name: string): string?
  local hex = name:match("^__([0-9a-f]*)$")
  if hex == nil or #hex % 2 ~= 0 then
    return nil
  end
  local out = hex:gsub("..", function(pair: string): string
    local high = assert(HEX_DIGITS:find(pair:sub(1, 1), 1, true), "a hexadecimal digit")
    local low = assert(HEX_DIGITS:find(pair:sub(2, 2), 1, true), "a hexadecimal digit")
    return string.char((high - 1) * 16 + low - 1)
  end)
  return out
end

function TypeFacts.literal_value(t: Type): string?
  if not ((t.tag == "named")) or t.value or t.decl.module ~= TypeFacts.LITERALS or t.decl.kind ~= "enum" then
    return nil
  end
  return TypeFacts.literal_of_name(t.decl.name)
end

function TypeFacts.shape_record(decl: Decl): boolean
  return decl.module == TypeFacts.SHAPES
end

function TypeFacts.declares_method(t: Type, name: string): boolean
  if not ((t.tag == "named")) or t.decl.kind ~= "class" or t.value then
    return false
  end
  local body = t.decl.body
  if body == nil then
    return false
  end
  for _, m in ipairs(body.methods) do
    if m.name == name then
      return true
    end
  end
  return false
end

function TypeFacts.bound_fix(name: string, wanted: string, own: string?): string
  return if own ~= nil then "a type parameter has one bound: bound `" .. name .. "` by `" .. wanted .. "` in place of `" .. own ..
      "` (`<" .. name .. " is " .. wanted .. ">`), or, where both are interfaces, by one that has the fields of both" else
    "bound `" .. name .. "` by `" .. wanted .. "` where it is declared (`<" .. name .. " is " .. wanted .. ">`)" end
end

function TypeFacts.bound_meets(tag: string): string
  if tag == "Numeric" then
    return "`integer` or `number`"
  elseif tag == "Key" then
    return "`integer`, `string`, `boolean`, an enum, or a record, class, interface or userdata"
  elseif tag == "Some" then
    return "a type that is never nil"
  end
  return "a number type, a string type, or a class that declares `__lt` and `__le`"
end

function TypeFacts.unfold(t: Type): Type
  if (t.tag == "named") and t.decl.kind == "alias" then
    local body = t.decl.body
    local named: Type? = nil
    if body ~= nil then
      named = body.alias
    end
    if named ~= nil then
      return named
    end
  end
  return t
end

--- Returns true if `test` is false for the tag of every member of `t` (unfolding each alias and treating the nil flag
--- as `nil`). Returns false for a type it cannot read: an alias with no body, or one met more than `MEMBER_DEPTH`
--- aliases deep. An alias names itself only inside an array or a map, so the walk ends.
local MEMBER_DEPTH <const> = 32
local function no_member(t: Type, test: function(string): boolean, depth: integer): boolean
  local whole = TypeFacts.unfold(t)
  if (whole.tag == "named") and whole.decl.kind == "alias" then
    return false
  elseif depth > MEMBER_DEPTH then
    return false
  elseif (whole.tag == "union") then
    if whole.nilable and test("nil") then
      return false
    end
    for _, m in ipairs(whole.members) do
      if not no_member(m, test, depth + 1) then
        return false
      end
    end
    return true
  end
  return not test(whole.tag)
end

function TypeFacts.present(t: Type): boolean
  return no_member(t, function(tag: string): boolean
    return tag == "nil" or tag == "any" or tag == "var" or tag == "never" or tag == "invalid"
  end, 0)
end

local function present_within(t: Type, bounded: function(v: Var): boolean, depth: integer): boolean
  local whole = TypeFacts.unfold(t)
  if (whole.tag == "named") and whole.decl.kind == "alias" then
    return false
  elseif depth > MEMBER_DEPTH then
    return false
  elseif (whole.tag == "union") then
    if whole.nilable then
      return false
    end
    for _, m in ipairs(whole.members) do
      if not present_within(m, bounded, depth + 1) then
        return false
      end
    end
    return true
  elseif (whole.tag == "var") then
    return bounded(whole)
  end
  return TypeFacts.present(whole)
end

function TypeFacts.present_where(t: Type, bounded: function(v: Var): boolean): boolean
  return present_within(t, bounded, 0)
end

function TypeFacts.may_be_false(t: Type): boolean
  return not no_member(t, function(tag: string): boolean
    return tag == "boolean" or tag == "false" or tag == "any" or tag == "var" or tag == "invalid"
  end, 0)
end

function TypeFacts.listing_cycle(decl: Decl, supers: {Type}): Decl?
  local seen: mut {Decl: boolean} = {}
  local stack: mut {Decl} = {}
  for _, super in ipairs(supers) do
    if (super.tag == "named") then
      stack[#stack + 1] = super.decl
    end
  end
  while #stack > 0 do
    local d = stack[#stack]
    stack[#stack] = nil
    if d == decl then
      return decl
    end
    local body = d.body
    if seen[d] ~= true and body ~= nil then
      seen[d] = true
      for _, super in ipairs(body.supers) do
        if (super.tag == "named") then
          if super.decl == decl then
            return d
          end
          stack[#stack + 1] = super.decl
        end
      end
    end
  end
  return nil
end

return TypeFacts
