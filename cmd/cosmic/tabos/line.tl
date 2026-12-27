--- A line for the shell from words that a person selected in a window, wherever they stand: a guide, an answer of the agent, a terminal.

local Complete = require("internal.shell.complete")
local Syntax = require("internal.shell.syntax")
local Whose = require("internal.shell.whose")

--- The most bytes that make a line.
local MOST <const> = 2000

local record Line
  text: string
  --- whether it is one line that was seen whole, which a press on Run enters. Any other stands at the prompt, to be read first.
  runs: boolean

  --- One command of a row, or words for the agent.
  record Piece
    line: string
    words: boolean
  end
end

--- The most bytes of a line that a press enters: all of it is seen before.
local WHOLE_MOST <const> = 200

--- The most bytes of all commands of a row, which would take the place of the window's text.
local ROW_MOST <const> = 600

--- What a font shows as a blank, or as nothing.
local BLANKS <const> = {
  "\194\160", "\226\128[\128-\138\168\169\175]", "\226\129\159", "\226\160\128", "\227\128\128", "\227\133\164", "\225\133[\159\160]", "\239\190\160",
}

--- `text` as it is seen: each blank a space, and without the marks that take no room, or turn the direction of what follows.
local function seen(text: string): string
  for _, blank in ipairs(BLANKS) do
    text = text:gsub(blank, " ")
  end
  text = text:gsub("\194\173", ""):gsub("\226\128[\139-\143\170-\174]", ""):gsub("\226\129[\160-\175]", "")
  return (text:gsub("\239\187\191", ""):gsub("\243\160[\128-\135][\128-\191]", ""))
end

--- Whether all of `line` is in sight where it stands: it is not long, and no wide gap pushes its end away.
local function in_sight(line: string): boolean
  return #line <= WHOLE_MOST and line:find("%s%s%s") == nil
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
  if line:find("[|&({;]$") ~= nil or word == "do" or word == "then" or word == "else" then
    return line, " "
  end
  return line, "; "
end

--- The line that `words` are, to be run in `folder` at a prompt that stands in `at`; both are `~` or `~/sub`, or empty where that is not known. The prompt that a terminal
--- shows before a line is no part of it, and neither is what no window shows. Nil where there is none, or a text too long to be one.
function Line.of(words: string, folder: string, at: string): Line?
  if #words > MOST then return nil end
  local whole = seen(words):gsub("\r\n?", "\n")
  local lines: mut {string} = {}
  for one in whole:gmatch("[^\n]+") do
    local line = one:gsub("%c", " "):gsub("^%s*~[^$\n]- %$ ", "", 1):match("^%s*(.-)%s*$") or ""
    if line ~= "" and line:find("^#") == nil then lines[#lines + 1] = line end
  end
  -- What a comment or a text of several lines would be on one line is another command.
  if #lines > 1 then
    for _, line in ipairs(lines) do
      if line:find("<<", 1, true) ~= nil or line:find("%s#") ~= nil then return nil end
    end
  end
  if #lines == 0 then return nil end
  local text = ""
  for i, line in ipairs(lines) do
    local bare, between = joint(line)
    text = text .. (if i < #lines then bare .. between else line end)
  end
  -- The shell would wait for more of a line that ends so.
  local runs = #lines == 1 and in_sight(text) and text:find("<<", 1, true) == nil and text:find("\\$") == nil
  if folder ~= at then
    if text:find("%f[^%s;&|(]#") ~= nil then
      -- What a comment ends in would take the bracket with it: the person sees that the line leads elsewhere.
      text, runs = "cd " .. leads(folder) .. "; " .. text, false
    else
      local more = text:find("[;&]") ~= nil or text:find("||", 1, true) ~= nil
      text = "(cd " .. leads(folder) .. (if more then " || exit; " else " && " end) .. text .. ")"
    end
  end
  return { text = text, runs = runs }
end

--- The commands of the row under the title of a window, from its setting `tag`, which has a `;` between two. `$file` is the name of its file, and `$selection`
--- the file of what is selected in the window `window`. A command is left out where there is no such file, where quotes around `$file` would undo those of the name, and where it is not seen whole.
function Line.row(tag: string, file?: string, window?: string): {string}
  local all: mut {string} = {}
  local name = if file ~= nil and seen(file) == file and file:find("%c") == nil then Syntax.quote(if file:sub(1, 1) == "-" then "./" .. file else file end) else nil end
  local command, quote, fits, at, room = "", "", true, 1, ROW_MOST
  local text = seen(tag):gsub("%c", " "):gsub('"%$file"', "$file"):gsub('"%$selection"', "$selection") .. ";"
  local selection = if window ~= nil then "/dev/windows/" .. window .. "/selection" else nil end
  while at <= #text do
    local sign = text:sub(at, at)
    if sign == ";" and quote == "" then
      command = command:match("^%s*(.-)%s*$") or ""
      room = room - #command
      if fits and command ~= "" and in_sight(command) and room >= 0 then all[#all + 1] = command end
      command, fits = "", true
    elseif text:find("^%$file%f[^%w_]", at) ~= nil or text:find("^%$selection%f[^%w_]", at) ~= nil then
      local of_file = text:sub(at + 1, at + 1) == "f"
      local path = if of_file then name else selection end
      -- Within `$(…)` and `${…}` quotes begin anew, which nothing here follows.
      if path == nil or quote ~= "" or command:find("%$$") ~= nil or command:find("`") ~= nil or command:find("%$[({']") ~= nil then
        fits = false
      else
        command = command .. path
      end
      at = at + #(if of_file then "$file" else "$selection" end) - 1
    elseif sign == "\\" and quote ~= "'" then
      command = command .. text:sub(at, at + 1)
      at = at + 1
    else
      if quote == sign then
        quote = ""
      elseif quote == "" and sign:find("['\"`]") ~= nil then
        quote = sign
      end
      command = command .. sign
    end
    at = at + 1
  end
  return all
end

--- What each command of a row is, as the prompt of a shell in `folder` takes it, in a page that runs `programs` and has the files `paths`: words for
--- the agent, or a command. One that begins with a star is words, without the star. What the person's own shell adds, an alias or a function, does not count.
function Line.pieces(commands: {string}, programs: string, folder: string, paths: {string}): {Line.Piece}
  local pieces: mut {Line.Piece} = {}
  if #commands == 0 then return pieces end
  local there: mut {string: boolean} = {}
  for _, path in ipairs(paths) do
    local part: string? = path
    while part ~= nil and there[part] == nil do
      there[part] = true
      part = part:match("^(.+)/[^/]*$")
    end
  end
  local at = folder:match("^~/(.+)$")
  local function file(name: string): boolean
    local home = name:match("^~/(.+)$")
    local path = if home ~= nil then home elseif at ~= nil then at .. "/" .. name else name end
    return there[path:gsub("^%./", ""):gsub("/%./", "/"):gsub("/$", "")] == true
  end
  local place: Whose.Place = { names = Complete.everywhere(programs), own = {}, file = file, replies = false }
  for i, line in ipairs(commands) do
    local starred = line:match("^✦%s*(.+)$")
    pieces[i] = if starred ~= nil then { line = starred, words = true } else { line = line, words = Whose.agents(line, place) } end
  end
  return pieces
end

return Line
