--- How the word before the cursor may go on: the shell's commands, its variables, and the files.

local Applets = require("internal.shell.applets")
local Fs = require("cosmic.fs")
local type Shells = require("internal.shell.shell")
local Machine = require("internal.shell.machine")
local Syntax = require("internal.shell.syntax")
local Whose = require("internal.shell.whose")

local record Complete
  record Answer
    --- How much of the line stays, in UTF-16 units, as a page counts them.
    from: integer
    words: {string}
  end
end

local function units(text: string): integer
  local count = 0
  for ch in text:gmatch("[^\x80-\xbf]") do
    count = count + (if ch:byte()! >= 0xf0 then 2 else 1 end)
  end
  return count
end

--- Where the last word of `line` begins, and whether it stands where a command does.
local function last_word(line: string): integer, boolean
  local at, start = 1, 1
  local first, fresh = true, true
  local quote = ""
  while at <= #line do
    local ch = line:sub(at, at)
    if quote ~= "" then
      if ch == "\\" and quote == "\"" then at = at + 1 end
      if ch == quote then quote = "" end
    elseif ch == "\\" then
      at = at + 1
      fresh = false
    elseif ch == "'" or ch == "\"" then
      quote = ch
      fresh = false
    elseif ch == " " or ch == "\t" then
      if not fresh and line:sub(start, at - 1):find("^[%a_][%w_]*=") == nil then first = false end
      start = at + 1
      fresh = true
    elseif ch:find("[|&;(<>]") ~= nil then
      first = ch ~= "<" and ch ~= ">"
      start = at + 1
      fresh = true
    else
      fresh = false
    end
    at = at + 1
  end
  return start, first
end

--- The names that `shell` runs something by, with those of `PATH` where `programs`.
function Complete.commands(shell: Shells.Shell, programs: boolean): {string: boolean}
  local names: mut {string: boolean} = {}
  for name in pairs(shell.builtins) do
    names[name] = true
  end
  for name in pairs(shell.functions) do
    names[name] = true
  end
  for name in pairs(shell.aliases) do
    names[name] = true
  end
  for name in pairs(Applets.table) do
    names[name] = true
  end
  for name in Machine.page_programs():gmatch("%S+") do
    names[name] = true
  end
  if programs then
    for dir in (shell:get("PATH") or ""):gmatch("[^:]+") do
      local found, _ = Fs.list(dir)
      for _, name in ipairs(found or {}) do
        names[name] = true
      end
    end
  end
  return names
end

--- Whether `line`, typed at the prompt of `shell`, is words for an agent; `replies` where one spoke last.
function Complete.agents(shell: Shells.Shell, line: string, replies: boolean): boolean
  local names: mut {string: boolean} = {}
  for name in pairs(Complete.commands(shell, true)) do
    names[name] = true
  end
  for name in ("if then else elif fi for while until do done case esac select function time in"):gmatch("%a+") do
    names[name] = true
  end
  return Whose.agents(line, {
    names = names, replies = replies,
    file = function(name: string): boolean
      local at, _ = Fs.stat(shell:place(name))
      return at ~= nil
    end,
  })
end

function Complete.words(shell: Shells.Shell, line: string): Complete.Answer
  local start, first = last_word(line)
  local typed = line:sub(start)
  local found: mut {string: boolean} = {}
  local variable = typed:match("%$([%a_]?[%w_]*)$")
  if variable ~= nil then
    local before = typed:sub(1, #typed - #variable)
    for name in pairs(shell.vars) do
      if name:sub(1, #variable) == variable then found[before .. name] = true end
    end
  else
    local bare = typed:gsub("\\(.)", "%1"):gsub("['\"]", "")
    if first and bare:find("/", 1, true) == nil then
      local function offer(name: string)
        if name:sub(1, #bare) == bare then found[name .. " "] = true end
      end
      for name in pairs(Complete.commands(shell, bare ~= "")) do
        offer(name)
      end
    end
    if not first or next(found) == nil then
      local dir, part = bare:match("^(.*/)([^/]*)$")
      local shown = dir or ""
      local name = part or bare
      local place = if shown:sub(1, 2) == "~/" then (shell:get("HOME") or "") .. shown:sub(2) else shell:place(if shown == "" then "." else shown end) end
      local listed, _ = Fs.list(place)
      for _, one in ipairs(listed or {}) do
        if one:sub(1, #name) == name and (one:sub(1, 1) ~= "." or name:sub(1, 1) == ".") then
          local at, _ = Fs.stat(place .. "/" .. one)
          local dirs = at ~= nil and at.kind == "dir"
          local head = if shown:sub(1, 2) == "~/" then "~/" else "" end
          local rest = shown:sub(#head + 1) .. one
          found[head .. Syntax.quote(rest) .. (if dirs then "/" else " " end)] = true
        end
      end
    end
  end
  local words: mut {string} = {}
  for word in pairs(found) do
    words[#words + 1] = word
  end
  table.sort(words)
  return { from = units(line:sub(1, start - 1)), words = words }
end

return Complete
