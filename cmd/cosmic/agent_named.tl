--- Finds picture paths in a line typed at `cosmic agent chat`. Handles the forms a terminal inserts when you drop a
--- file on it: plain, quoted, or backslash-escaped for a shell.

--- See the module's comment.
local record Named end

local ENDS <const>: {string: boolean} = { png = true, jpg = true, jpeg = true, gif = true, webp = true }

--- Returns `word` if it has a picture file extension, or nil otherwise.
local function picture(word: string): string?
  local ending = word:match("[^/]%.(%w+)$")
  if ending ~= nil and ENDS[ending:lower()] == true then return word end
  return nil
end

--- Returns the picture names in `line`, each once, in order: plain words and quoted strings ending in .png, .jpg,
--- .jpeg, .gif or .webp. Surrounding punctuation is stripped. The caller checks whether each file exists.
function Named.pictures(line: string): {string}
  local found: mut {string} = {}
  local seen: mut {string: boolean} = {}
  local function add(name?: string)
    if name == nil or seen[name] == true then return end
    seen[name] = true
    found[#found + 1] = name
  end
  local at = 1
  while true do
    local from = line:find("[^%s(%[]", at)
    if from == nil then return found end
    at = from
    local quote = line:sub(at, at)
    if quote == "'" or quote == '"' then
      local close = line:find(quote, at + 1, true)
      local inside = if close ~= nil then picture(line:sub(at + 1, close - 1)) else nil end
      if inside ~= nil and close ~= nil then
        add(inside)
        at = close + 1
      else
        -- An apostrophe, or words that are no name.
        at = at + 1
      end
      continue
    end
    local parts: mut {string} = {}
    while at <= #line do
      local c = line:sub(at, at)
      if c:match("%s") ~= nil then break end
      if c == "\\" and at < #line then
        at = at + 1
        c = line:sub(at, at)
      end
      parts[#parts + 1] = c
      at = at + 1
    end
    add(picture((table.concat(parts):gsub("[%.,;:!%?%)%]'\"]+$", ""))))
  end
end

return Named
