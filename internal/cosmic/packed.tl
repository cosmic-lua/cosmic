--- Internal: several texts of any bytes as one, for another process to take apart.

local record Packed
end

--- `fields` as one text, each after its length and a colon.
function Packed.pack(fields: {string}): string
  local parts: mut {string} = {}
  for _, field in ipairs(fields) do
    parts[#parts + 1] = tostring(#field) .. ":" .. field
  end
  return table.concat(parts)
end

--- The fields of a text that [`Packed.pack`] made; as many as it holds whole.
function Packed.unpack(text: string): {string}
  local fields: mut {string} = {}
  local at = 1
  while true do
    local length = text:match("^(%d+):", at)
    local size = if length ~= nil then math.tointeger(tonumber(length)) else nil end
    if length == nil or size == nil then return fields end
    local start = at + #length + 1
    if start + size - 1 > #text then return fields end
    fields[#fields + 1] = text:sub(start, start + size - 1)
    at = start + size
  end
end

return Packed
