--- A tree as text, one S-expression: the form tests assert and a person
--- reads. `(Binary "+" (Name "a") (Integer 1))` is `a + 1`.
---
--- A node is its kind and then its fields in the order [`lang.ast`]'s
--- `fields` lists them. A string is quoted, a number written as it is, a
--- list is `[a b]` (a list of lists `[[a b] [c]]`) and a `true` is written as
--- the field's name (`mut`), except in a `value`, which is `true` or `false`.
--- A field that is nil, false, an empty list or a list of no `true` is `_`,
--- a `false` in a list of flags is `_` (`[_ variadic]`), and the `_`s that
--- end a node are left out.
local Ast = require("lang.ast")
local Lexer = require("lang.lexer")

local record Dump
  --- `node` as one line.
  dump: function(node: Ast.Node): string
end

--- What writes the value of a field, which a list or a node in it calls again.
local record Values
end

local quoted = Lexer.lua_string

--- Whether `field` is an empty list or a list of no `true` (flags all false), which writes as `_` like a field that is
--- not there.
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
