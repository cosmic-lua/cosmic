--- The keys of a US keyboard, as a page hears of them: what [`cosmic.browser`] presses.
--- @computes

--- One key: the `key`, `code` and `keyCode` of its events, and the text that it types, "" for none.
local record Key
  key: string
  code: string
  number: integer
  text: string
end

local record browser_keys
  type Key = Key
  --- The bits of the modifiers in an event of the DevTools protocol, by the names of their keys.
  modifiers: {string: integer}
end

browser_keys.modifiers = { Alt = 1, Control = 2, Meta = 4, Shift = 8 }

--- By what each types or, for one that types nothing, by its name.
local keys: mut {string: Key} = {}
--- What a key types with Shift, by what it types without.
local shifted: mut {string: string} = {}

local function add(plain: string, upper: string, code: string, number: integer)
  keys[plain] = { key = plain, code = code, number = number, text = plain }
  keys[upper] = { key = upper, code = code, number = number, text = upper }
  shifted[plain] = upper
end

for byte = 97, 122 do
  local letter = string.char(byte)
  add(letter, letter:upper(), "Key" .. letter:upper(), byte - 32)
end
for digit, upper in (")!@#$%^&*("):gmatch("()(.)") do
  local at = assert(math.tointeger(digit)) - 1
  add(tostring(at), upper, "Digit" .. tostring(at), 48 + at)
end
add("`", "~", "Backquote", 192)
add("-", "_", "Minus", 189)
add("=", "+", "Equal", 187)
add("[", "{", "BracketLeft", 219)
add("]", "}", "BracketRight", 221)
add("\\", "|", "Backslash", 220)
add(";", ":", "Semicolon", 186)
add("'", "\"", "Quote", 222)
add(",", "<", "Comma", 188)
add(".", ">", "Period", 190)
add("/", "?", "Slash", 191)

for _, one in ipairs({
    { key = "Enter", code = "Enter", number = 13, text = "\r" },
    { key = "Tab", code = "Tab", number = 9, text = "" },
    { key = "Escape", code = "Escape", number = 27, text = "" },
    { key = "Backspace", code = "Backspace", number = 8, text = "" },
    { key = "Delete", code = "Delete", number = 46, text = "" },
    { key = "Insert", code = "Insert", number = 45, text = "" },
    { key = " ", code = "Space", number = 32, text = " " },
    { key = "ArrowLeft", code = "ArrowLeft", number = 37, text = "" },
    { key = "ArrowUp", code = "ArrowUp", number = 38, text = "" },
    { key = "ArrowRight", code = "ArrowRight", number = 39, text = "" },
    { key = "ArrowDown", code = "ArrowDown", number = 40, text = "" },
    { key = "Home", code = "Home", number = 36, text = "" },
    { key = "End", code = "End", number = 35, text = "" },
    { key = "PageUp", code = "PageUp", number = 33, text = "" },
    { key = "PageDown", code = "PageDown", number = 34, text = "" },
    { key = "Shift", code = "ShiftLeft", number = 16, text = "" },
    { key = "Control", code = "ControlLeft", number = 17, text = "" },
    { key = "Alt", code = "AltLeft", number = 18, text = "" },
    { key = "Meta", code = "MetaLeft", number = 91, text = "" },
}) do
  keys[one.key] = one
end
for n = 1, 12 do
  local name = "F" .. tostring(n)
  keys[name] = { key = name, code = name, number = 111 + n, text = "" }
end
keys["Space"] = keys[" "]!
keys["\n"] = keys["Enter"]!

--- The key that types the character `name`, or that has the name `name`, such as "Enter"; nil where the keyboard has
--- none. With `shift`, that which it types while Shift is down.
function browser_keys.find(name: string, shift: boolean): Key?
  local upper = shifted[name]
  if shift and upper ~= nil then return keys[upper] end
  return keys[name]
end

--- The names in a chord such as "Control+Shift+a", whose last may be "+" itself.
function browser_keys.chord(text: string): {string}
  local names: mut {string} = {}
  local rest = text
  while true do
    local name, more = rest:match("^([^+]+)%+(.+)$")
    if name == nil or more == nil then break end
    names[#names + 1] = name
    rest = more
  end
  names[#names + 1] = rest
  return names
end

return browser_keys
