--- A line for the shell from words that a person selected in a window, wherever they stand: a guide, an answer of the agent, a terminal.

local Syntax = require("internal.shell.syntax")

--- The most bytes that make a line.
local MOST <const> = 2000

local record Line
  text: string
  --- whether it is one line as it was selected, which a press on Run enters. Several stand at the prompt, to be read first.
  runs: boolean
end

--- `text` without the marks that take no room, or turn the direction of what follows: nobody sees them in what a button shows.
local function seen(text: string): string
  return (text:gsub("\226\128[\139-\143\168-\174]", ""):gsub("\226\129[\160-\175]", ""):gsub("\239\187\191", ""))
end

--- `folder`, `~` or `~/sub`, as a word that leads there.
local function leads(folder: string): string
  local rest = folder:match("^~/(.+)$")
  return if rest ~= nil then "~/" .. Syntax.quote(rest) else "~" end
end

--- What may stand between `line` and the one that follows it, and `line` without what it ended in.
local function joint(line: string): (string, string)
  local bare = line:match("^(.-)%s*\\$")
  if bare ~= nil then return bare, " " end
  local word = line:match("([%a]+)$")
  if line:find("[|&({;]$") ~= nil or word == "do" or word == "then" or word == "else" then return line, " " end
  return line, "; "
end

--- The line that `words` are, to be run in `folder` at a prompt that stands in `at`; both are `~` or `~/sub`. The prompt that a terminal
--- shows before a line is no part of it, and neither is what no window shows. Nil where there is none, or a text too long to be one.
function Line.of(words: string, folder: string, at: string): Line?
  if #words > MOST then return nil end
  local whole = seen(words):gsub("\r\n?", "\n")
  local lines: mut {string} = {}
  for one in whole:gmatch("[^\n]+") do
    local line = one:gsub("%c", " "):gsub("^%s*~[^$\n]- %$ ", "", 1):match("^%s*(.-)%s*$") or ""
    if line ~= "" and line:find("^#") == nil then lines[#lines + 1] = line end
  end
  if #lines == 0 then return nil end
  local text = ""
  for i, line in ipairs(lines) do
    local bare, between = joint(line)
    text = text .. (if i < #lines then bare .. between else line end)
  end
  local runs = #lines == 1
  if folder ~= at then
    -- What a comment ends in would take the bracket with it.
    if text:find("%f[^%s]#") ~= nil then runs = false else text = "(cd " .. leads(folder) .. " && " .. text .. ")" end
  end
  return { text = text, runs = runs }
end

--- The commands of the row under the title of a window, from its setting `tag`, which has a `;` between two. `$file` is the name of its file, and
--- a command with that is left out where the window has none; so is one whose end a wide gap would push out of sight.
function Line.row(tag: string, file?: string): {string}
  local all: mut {string} = {}
  local name = if file ~= nil then Syntax.quote(if file:sub(1, 1) == "-" then "./" .. file else file end) else nil end
  local from, quote = 1, ""
  local text = seen(tag):gsub("%c", " ") .. ";"
  for at = 1, #text do
    local sign = text:sub(at, at)
    if quote ~= "" then
      if sign == quote and at < #text then quote = "" end
    elseif (sign == "'" or sign == '"') and text:find(sign, at + 1, true) ~= nil then
      quote = sign
    end
    if at == #text or (sign == ";" and quote == "") then
      local command = text:sub(from, at - 1):match("^%s*(.-)%s*$") or ""
      from = at + 1
      local asks = command:find("%$file%f[^%w_]") ~= nil
      if name ~= nil then
        command = command:gsub('"%$file"', "$file"):gsub("%$file%f[^%w_]", (name:gsub("%%", "%%%%")))
      end
      if command ~= "" and command:find("%s%s%s") == nil and (name ~= nil or not asks) then all[#all + 1] = command end
    end
  end
  return all
end

return Line
