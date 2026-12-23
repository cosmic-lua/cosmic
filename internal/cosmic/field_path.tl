--- How a message names a place in a value, from the root `$`: `$.rows[1].id`
--- for a list element's field, `$["a b"]` for a key that is not an
--- identifier. [`cosmic.shape`] names a failing value so, and
--- [`cosmic.sandbox`] a policy field that is wrong. It holds no JSON
--- reader, so a program that only checks a policy does not load one.
---
---     local FieldPath = require("internal.cosmic.field_path")
---     local rows = FieldPath.field(FieldPath.root, "rows")
---     print(FieldPath.field(FieldPath.index(rows, 2), "id")) -- $.rows[1].id
--- @computes

local record FieldPath
  --- The path of the value itself.
  mut root: string
end

FieldPath.root = "$"

--- The `\u` escape of `c`, one character below U+10000.
local function escaped(c: string): string
  return ("\\u%04x"):format((assert(utf8.codepoint(c), "a whole character has a code point")))
end

--- `s` as a JSON string literal, for a message: `"` and `\\` escaped, and
--- as a `\u` escape every control character, U+0080 to U+009F, the line
--- separators and the marks that turn the direction of text, as
--- [`quoted.line`] has them. It is what [`Json.quote`] writes.
--- @param s string The text to quote
--- @return string The literal
function FieldPath.quote(s: string): string
  local out = s:gsub('[%c"\\]', function(c: string): string
    return if c == '"' or c == "\\" then "\\" .. c else escaped(c) end
  end)
  if out:find("[\194\216\226]") ~= nil then
    out = out:gsub("\194[\128-\159]", escaped):gsub("\216\156", escaped):gsub("\226\128[\142\143\168-\174]", escaped)
      :gsub("\226\129[\166-\169]", escaped)
  end
  return '"' .. out .. '"'
end

--- The path `path` extended by the member `name`: `.name` for an
--- identifier, else `["name"]` quoted as JSON quotes a string.
--- @param path string The path of the containing value
--- @param name string The member's key
--- @return string The member's path
function FieldPath.field(path: string, name: string): string
  if name:find("^[%a_][%w_]*$") then return path .. "." .. name end
  return path .. "[" .. FieldPath.quote(name) .. "]"
end

--- The path `path` extended by the list element at `index`, counted from
--- 1 as Lua counts it and from 0 as the JSON document does.
--- @param path string The path of the containing list
--- @param index integer The element's Lua index
--- @return string The element's path
function FieldPath.index(path: string, index: integer): string
  return path .. "[" .. tostring(index - 1) .. "]"
end

return FieldPath
