--- The names a wrong name may have meant, for a refusal that says what to write instead: [`lang.check`]'s of a field a
--- record does not have, and the driver's of a module there is none of ([`lang.standard_meant`]).

local record NearNames
  --- A refusal shows at most this many members with their types, and this many more by name.
  TYPED: integer
  NAMED: integer
end

NearNames.TYPED = 4
NearNames.NAMED = 40

--- Returns the edit distance between `a` and `b` up to `limit`, or `limit + 1` if it is greater. Stops at the first
--- row past `limit`.
---
---     print(NearNames.distance("fz", "fs", 2)) -- 1
function NearNames.distance(a: string, b: string, limit: integer): integer
  local la, lb = #a, #b
  if math.abs(la - lb) > limit then return limit + 1 end
  local previous: mut {integer} = {}
  for j = 0, lb do
    previous[#previous + 1] = j
  end
  for i = 1, la do
    local row: mut {integer} = { i }
    local least = i
    local ca = a:byte(i)
    for j = 1, lb do
      local cost = if ca == b:byte(j) then 0 else 1 end
      local best = (previous[j] or 0) + cost
      local up = (previous[j + 1] or 0) + 1
      if up < best then best = up end
      local left = (row[j] or 0) + 1
      if left < best then best = left end
      row[#row + 1] = best
      if best < least then least = best end
    end
    if least > limit then return limit + 1 end
    previous = row
  end
  return previous[lb + 1] or (limit + 1)
end

--- Returns how many edits another name may be from `name` and still be taken for what was meant. The limit is none
--- for two letters or fewer, one up to five, and two otherwise.
---
---     print(NearNames.allowed("read_file")) -- 2
function NearNames.allowed(name: string): integer
  local n = #name
  if n <= 2 then
    return 0
  elseif n <= 5 then
    return 1
  end
  return 2
end

--- Returns the entries of `names` that the unknown `name` may mean, beyond the nearest match, in the order of
--- `names`. An entry matches if `name` begins with it or it begins with `name` (`read_file` with `read`, `parse` with
--- `parse_date`). An entry also matches if it shares a part of four or more letters with `name`, with parts split at
--- `_`.
---
---     print(table.concat(NearNames.related("read_file", { "open", "read", "write" }), " ")) -- read
function NearNames.related(name: string, names: {string}): {string}
  local function parts(s: string): {string: boolean}
    local out: mut {string: boolean} = {}
    for part in s:lower():gmatch("[^_]+") do
      if #part >= 4 then out[part] = true end
    end
    return out
  end
  local mine = parts(name)
  local out: mut {string} = {}
  for _, other in ipairs(names) do
    local shared = false
    for part in pairs(parts(other)) do
      if mine[part] == true then shared = true end
    end
    local begins = (#other >= 3 and name:sub(1, #other) == other) or (#name >= 3 and other:sub(1, #name) == name)
    if other ~= name and (begins or shared) then out[#out + 1] = other end
  end
  return out
end

--- Returns `text` cut to at most `most` bytes at a whole character, with `...` at the end if `text` was longer.
---
---     print(NearNames.cut("abcdef", 5)) -- ab...
function NearNames.cut(text: string, most: integer): string
  if #text <= most then return text end
  if most < 3 then return "" end
  local at = most - 3
  -- A byte 10xxxxxx continues a character: back up to the start of one.
  while at > 0 and ((text:byte(at + 1) or 0) & 0xC0) == 0x80 do at = at - 1 end
  return text:sub(1, at) .. "..."
end

--- Returns the type `text` cut to at most `most` bytes if it is longer, keeping its returns. A function type keeps
--- its first parameters whole and writes `...` for the rest. Any other type is cut at its end, as [`NearNames.cut`]
--- does.
---
---     print(NearNames.cut_signature("function(path: string, mode: integer): string", 35)) -- function(path: string, ...): string
function NearNames.cut_signature(text: string, most: integer): string
  if #text <= most then return text end
  if text:sub(1, 1) == "(" and text:sub(-2) == ")?" and most > 3 then
    return "(" .. NearNames.cut_signature(text:sub(2, -3), most - 3) .. ")?"
  end
  local open = text:find("(", 1, true)
  if text:sub(1, 8) ~= "function" or open == nil then return NearNames.cut(text, most) end
  -- The ends of the parameters at depth 0 of the list `open` begins, before each `,`; `close` is the list's `)`.
  local ends: mut {integer} = {}
  local close: integer? = nil
  local depth = 0
  for i = open + 1, #text do
    local c = text:sub(i, i)
    if c == "(" or c == "{" or c == "<" then
      depth = depth + 1
    elseif depth > 0 and (c == ")" or c == "}" or c == ">") then
      depth = depth - 1
    elseif depth == 0 and c == "," then
      ends[#ends + 1] = i - 1
    elseif depth == 0 and c == ")" then
      close = i
      break
    end
  end
  if close == nil then return NearNames.cut(text, most) end
  local tail = text:sub(close)
  local kept = open
  for _, e in ipairs(ends) do
    if e + #", ..." + #tail <= most then kept = e end
  end
  local head = text:sub(1, kept) .. (if kept > open then ", ..." else "..." end)
  if #head + #tail > most then return NearNames.cut(text, most) end
  return head .. tail
end

return NearNames
