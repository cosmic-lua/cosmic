--- The line of `sh`: its options, and what they say it runs. `cosmic sh` and the shell's own `sh` read it alike.
--- @computes

local record Line
  --- Letters of `set` that are on, and "pipefail" and "nowords".
  options: mut {string: boolean}
  --- The commands of `-c`.
  mut text?: string
  --- The file of commands; nil with `-c`, or where they come from the input.
  mut file?: string
  mut name: string
  mut args: {string}
  mut interactive: boolean
  --- The place of the first word that is the script's and no option: its file, or with `-c` its name.
  mut slot?: integer
end

local LETTERS <const>: {string: boolean} = { a = true, e = true, f = true, n = true, u = true, x = true, C = true }

--- The options of `set -o`, each with its letter.
local NAMES <const>: {string: string} = {
  allexport = "a", errexit = "e", noglob = "f", noexec = "n", nounset = "u", xtrace = "x", noclobber = "C", pipefail = "pipefail", nowords = "nowords",
}

local record Lines
  type Line = Line
  letters: {string: boolean}
  names: {string: string}
end

Lines.letters = LETTERS
Lines.names = NAMES

--- Reads the words after `sh`; nil and why they are refused.
function Lines.read(words: {string}): (Lines.Line) | (nil, string)
  local line: Line = { options = {}, name = "sh", args = {}, interactive = false }
  local commands, input = false, false
  local at = 1
  while true do
    local word = words[at]
    if word == nil or word == "-" or word:find("^[-+].") == nil then break end
    at = at + 1
    if word == "--" then break end
    if word == "--inferno" then
      return nil, "--inferno stands first, as in `sh --inferno -e file`"
    end
    local on = word:sub(1, 1) == "-"
    for letter in word:sub(2):gmatch(".") do
      if letter == "c" then
        commands = true
      elseif letter == "s" then
        input = true
      elseif letter == "i" then
        line.interactive = true
      elseif letter == "l" then
        -- A login shell reads files of its own first, and this one has none.
      elseif letter == "o" then
        local name = words[at]
        at = at + 1
        local option = if name ~= nil then NAMES[name] else nil end
        if option == nil then return nil, "unknown option -o " .. (name or "") end
        line.options[option] = on
      elseif LETTERS[letter] == true then
        line.options[letter] = on
      else
        return nil, "no option " .. word:sub(1, 1) .. letter
      end
    end
  end
  if commands then
    local text = words[at]
    if text == nil then return nil, "-c takes commands" end
    line.text = text
    at = at + 1
    line.name = words[at] or "sh"
  elseif not input and words[at] ~= nil and words[at] ~= "-" then
    line.file = words[at]
    line.name = words[at]
  elseif input then
    at = at - 1
  end
  if words[at] ~= nil and not input then line.slot = at end
  if input and words[at + 1] ~= nil then line.slot = at + 1 end
  local args: mut {string} = {}
  for i = at + 1, #words do
    local word = words[i]
    if word ~= nil then args[#args + 1] = word end
  end
  line.args = args
  return line
end

return Lines
