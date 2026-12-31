--- The module `string` of Inferno's shell: substitutions that cut and change a word. They count characters, not bytes. A
--- class is a set of characters such as `a-z0-9`, or `^a-z` for all others.
--- @computes

local String = require("cosmic.string")

--- The characters of `text`.
local function characters(text: string): {string}
  local out: mut {string} = {}
  for ch in text:gmatch("[%z\1-\x7f\xc2-\xf4][\x80-\xbf]*") do
    out[#out + 1] = ch
  end
  -- Text that is not UTF-8 is counted by its bytes.
  if utf8.len(text) == nil then
    out = {}
    for ch in text:gmatch(".") do
      out[#out + 1] = ch
    end
  end
  return out
end

--- Whether the character `ch` is in `class`.
local function within(ch: string, class: string): boolean
  local set = characters(class)
  local from = 1
  local inverted = set[1] == "^"
  if inverted then from = 2 end
  local found = false
  while from <= #set do
    local low, high = set[from] or "", set[from] or ""
    if set[from + 1] == "-" and set[from + 2] ~= nil then
      high = set[from + 2] or ""
      from = from + 2
    end
    -- UTF-8 sorts as its characters do.
    if low <= ch and ch <= high then found = true end
    from = from + 1
  end
  return found ~= inverted
end

--- How many bytes at the start of `text` hold characters that are `inside` the class or not.
local function run_of(text: string, class: string, inside: boolean): integer
  local size = 0
  for _, ch in ipairs(characters(text)) do
    if within(ch, class) ~= inside then break end
    size = size + #ch
  end
  return size
end

--- How many bytes come before the last characters of `text` that are not in the class.
local function until_last(text: string, class: string): integer
  local all = characters(text)
  local size = #text
  for i = #all, 1, -1 do
    local ch = all[i] or ""
    if within(ch, class) then return size end
    size = size - #ch
  end
  return 0
end

local function two(text: string, size: integer): {string}
  return { text:sub(1, size), text:sub(size + 1) }
end

local record Strings
  --- A substitution with the usage of its words, and how many of them it takes; nil for any number.
  record Giver
    usage: string
    count?: integer
    --- Gives nil where the words are not what it takes.
    give: function({string}): {string}?
  end
  type Test = function(string, string): boolean
  givers: {string: Giver}
  tests: {string: Test}
end

--- Fills `words` with spaces to `count` characters, before them where `before` is true.
local function padded(words: {string}, before: boolean): {string}?
  local count = math.tointeger(tonumber((words[1] or ""):match("^%d+$") or ""))
  if count == nil then return nil end
  local text = table.concat(words, " ", 2)
  local space = (" "):rep(count - #characters(text))
  return { if before then space .. text else text .. space end }
end

Strings.givers = {
  splitl = { usage = "splitl word class", count = 2, give = function(words: {string}): {string}?
    local text, class = words[1] or "", words[2] or ""
    return two(text, run_of(text, class, false))
  end },
  splitr = { usage = "splitr word class", count = 2, give = function(words: {string}): {string}?
    local text, class = words[1] or "", words[2] or ""
    return two(text, until_last(text, class))
  end },
  drop = { usage = "drop word class", count = 2, give = function(words: {string}): {string}?
    local text = words[1] or ""
    return { text:sub(run_of(text, words[2] or "", true) + 1) }
  end },
  take = { usage = "take word class", count = 2, give = function(words: {string}): {string}?
    local text = words[1] or ""
    return { text:sub(1, run_of(text, words[2] or "", true)) }
  end },
  splitstrl = { usage = "splitstrl word text", count = 2, give = function(words: {string}): {string}?
    local text, mark = words[1] or "", words[2] or ""
    local at = text:find(mark, 1, true)
    return two(text, if at ~= nil then at - 1 else #text end)
  end },
  splitstrr = { usage = "splitstrr word text", count = 2, give = function(words: {string}): {string}?
    local text, mark = words[1] or "", words[2] or ""
    local size = 0
    for i = 1, #text - #mark + 1 do
      if text:sub(i, i + #mark - 1) == mark then size = i + #mark - 1 end
    end
    return two(text, size)
  end },
  tolower = { usage = "tolower word", count = 1, give = function(words: {string}): {string}?
    return { (words[1] or ""):lower() }
  end },
  toupper = { usage = "toupper word", count = 1, give = function(words: {string}): {string}?
    return { (words[1] or ""):upper() }
  end },
  len = { usage = "len word", count = 1, give = function(words: {string}): {string}?
    return { tostring(#characters(words[1] or "")) }
  end },
  alen = { usage = "alen word", count = 1, give = function(words: {string}): {string}?
    return { tostring(#(words[1] or "")) }
  end },
  slice = { usage = "slice start end word", count = 3, give = function(words: {string}): {string}?
    local all = characters(words[3] or "")
    local from = math.tointeger(tonumber((words[1] or ""):match("^%d+$") or ""))
    local to = if words[2] == "end" then #all else math.tointeger(tonumber((words[2] or ""):match("^%d+$") or "")) end
    if from == nil or to == nil then return nil end
    to = math.min(to, #all)
    return { if from < to then table.concat(all, "", from + 1, to) else "" end }
  end },
  fields = { usage = "fields class word", count = 2, give = function(words: {string}): {string}?
    local out: mut {string} = {}
    local field = ""
    for _, ch in ipairs(characters(words[2] or "")) do
      if within(ch, words[1] or "") then
        out[#out + 1] = field
        field = ""
      else
        field = field .. ch
      end
    end
    out[#out + 1] = field
    return out
  end },
  padl = { usage = "padl count [word...]", give = function(words: {string}): {string}?
    return padded(words, false)
  end },
  padr = { usage = "padr count [word...]", give = function(words: {string}): {string}?
    return padded(words, true)
  end },
}

--- `prefix start word` and `in character class`.
Strings.tests = {
  prefix = function(start: string, text: string): boolean return String.starts_with(text, start) end,
  ["in"] = function(ch: string, class: string): boolean
    local first = characters(ch)[1]
    return first ~= nil and within(first, class)
  end,
}

return Strings
