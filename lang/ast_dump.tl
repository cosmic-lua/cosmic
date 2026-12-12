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

local record Dump
  --- `node` as one line.
  dump: function(node: Ast.Node): string
end

local function quoted(text: string): string
  return (string.format("%q", text):gsub("\\\n", "\\n"))
end

local write: function(value: any, name: string, out: {string})

--- Whether `field` is an empty list or a list of no `true` (flags all false), which writes as `_` like a field that is
--- not there.
local function is_blank(field: any, name: string): boolean
  if field == nil or (field == false and name ~= "value") then
    return true
  end
  if not (field is {string: any}) or field.kind ~= nil then -- checked: is_on_record, map_field
    return false
  end
  for _, item in pairs(field) do
    if item ~= false or name == "value" then
      return false
    end
  end
  return true
end

local function write_list(list: any, name: string, out: mut {string}) -- checked: not_assigned
  out[#out + 1] = "["
  if list is {any} then -- checked: is_on_record
    for i, item in ipairs(list) do
      if i > 1 then out[#out + 1] = " " end
      write(item, name, out)
    end
  end
  out[#out + 1] = "]"
end

local function write_node(node: {string: any}, kind: string, out: mut {string})
  out[#out + 1] = "(" .. kind
  local names = assert(Ast.fields[kind], "every node the parser makes has a kind that Ast.fields lists")
  local used = #out
  for _, name in ipairs(names) do
    local field = node[name]
    out[#out + 1] = " "
    if is_blank(field, name) then
      out[#out + 1] = "_"
    else
      write(field, name, out)
      used = #out
    end
  end
  for _ = #out, used + 1, -1 do
    out[#out] = nil
  end
  out[#out + 1] = ")"
end

write = function(value: any, name: string, out: mut {string}) -- checked: view_as_mut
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
  elseif value is {string: any} then -- checked: is_on_record
    local kind = value.kind -- checked: map_field
    if kind is string then
      write_node(value, kind, out)
    else
      write_list(value, name, out)
    end
  end
end

function Dump.dump(node: Ast.Node): string
  local out: {string} = {}
  write(node, "", out)
  return table.concat(out)
end

return Dump
