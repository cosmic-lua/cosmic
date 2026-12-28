--- Formats a syntax tree as one S-expression for tests and human readers. `(Binary "+" (Name "a") (Integer 1))` is
--- `a + 1`.
---
--- A node is its kind followed by its fields in the order [`lang.ast`]'s `fields` lists them. A string is quoted, a
--- number is written as is, and a list is `[a b]` (a list of lists is `[[a b] [c]]`). A `true` is written as the
--- field's name (`mut`), except in `value`, which is `true` or `false`. A field that is nil, false, an empty list or
--- a list with no `true` is `_`. A `false` in a list of flags is `_` (`[_ variadic]`). Trailing `_` fields are
--- omitted.
local Ast = require("lang.ast")
local Lexer = require("lang.lexer")

local record Dump
  --- Returns `node` formatted on one line.
  dump: function(node: Ast.Node): string
end

--- Holds the field writer, which a list or a node inside it calls recursively.
local record Values
end

local quoted = Lexer.lua_string

--- Returns true if `field` is absent, an empty list, or a list with no `true` (flags all false), which writes as `_`.
local function is_blank(field: any, name: string): boolean
  if field == nil or (field == false and name ~= "value") then
    return true
  end
  if not field is {any: any} or field["kind"] ~= nil then
    return false
  end
  for _, item in pairs(field) do
    if item ~= false or name == "value" then
      return false
    end
  end
  return true
end

local function write_list(list: any, name: string, out: mut {string})
  out[#out + 1] = "["
  if list is {any} then
    for i, item in ipairs(list) do
      if i > 1 then out[#out + 1] = " " end
      Values.write(item, name, out)
    end
  end
  out[#out + 1] = "]"
end

local function write_node(node: {any: any}, kind: string, out: mut {string})
  out[#out + 1] = "(" .. kind
  local names = assert(Ast.fields[kind], "every node the parser makes has a kind that Ast.fields lists")
  local used = #out
  for _, name in ipairs(names) do
    local field = node[name]
    out[#out + 1] = " "
    if is_blank(field, name) then
      out[#out + 1] = "_"
    else
      Values.write(field, name, out)
      used = #out
    end
  end
  for _ = #out, used + 1, -1 do
    out[#out] = nil
  end
  out[#out + 1] = ")"
end

--- Writes `value`, the field `name` of a node, at the end of `out`.
function Values.write(value: any, name: string, out: mut {string})
  if value is string then
    table.insert(out, quoted(value))
  elseif value is boolean then
    if name == "value" then
      table.insert(out, tostring(value))
    else
      table.insert(out, if value then name else "_" end)
    end
  elseif value is number then
    table.insert(out, tostring(value))
  elseif value is {any: any} then
    local kind = value["kind"]
    if kind is string then
      write_node(value, kind, out)
    else
      write_list(value, name, out)
    end
  end
end

function Dump.dump(node: Ast.Node): string
  local out: mut {string} = {}
  Values.write(node, "", out)
  return table.concat(out)
end

return Dump
