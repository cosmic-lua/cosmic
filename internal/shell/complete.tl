--- How the word before the cursor may go on: the shell's commands, its variables, and the files.

local Applets = require("internal.shell.applets")
local Fs = require("cosmic.fs")
local type Shells = require("internal.shell.shell")
local Machine = require("internal.shell.machine")
local Syntax = require("internal.shell.syntax")
local Prompt = require("cosmic.prompt")

local record Complete
  record Answer
    --- How many bytes of the line stay.
    kept: integer
    words: {string}
  end
  --- What a shell other than `cosmic sh` has in place of these.
  record Names
    commands: {string: boolean}
    variables: {string: boolean}
    quote: function(string): string
  end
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

--- The same of a line for [`internal.shell.inferno.syntax`], where only `'` quotes, and a command may follow a `{`.
local function last_word_of_inferno(line: string): integer, boolean
  local start, first, fresh, quoted = 1, true, true, false
  for at = 1, #line do
    local ch = line:sub(at, at)
    if ch == "'" then
      quoted = not quoted
      fresh = false
    elseif quoted then
      fresh = false
    elseif ch == " " or ch == "\t" then
      if not fresh then first = false end
      start, fresh = at + 1, true
    elseif ch:find("[|&;<>(){}`\"=^]") ~= nil then
      first = ch:find("[|&;{]") ~= nil
      start, fresh = at + 1, true
    else
      fresh = false
    end
  end
  return start, first
end

--- The programs of `PATH`.
function Complete.programs(shell: Shells.Shell): {string: boolean}
  local names: mut {string: boolean} = {}
  for dir in (shell:get("PATH") or ""):gmatch("[^:]+") do
    local found, _ = Fs.list(shell:place(dir))
    for _, name in ipairs(found or {}) do
      names[name] = true
    end
  end
  return names
end

--- The names that `shell` runs something by, with those of `PATH` where `programs`.
function Complete.commands(shell: Shells.Shell, programs: boolean): mut {string: boolean}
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
    for name in pairs(Complete.programs(shell)) do
      names[name] = true
    end
  end
  return names
end

--- The words that begin more than one command.
local RESERVED <const> = "if then else elif fi for while until do done case esac select function time in"

--- What says whether a line typed at the prompt of `shell` is words for an agent; `replies` where one spoke last, and
--- `programs` those of `PATH` where they are known.
function Complete.whose(shell: Shells.Shell, replies: boolean, programs?: {string: boolean}): function(line: string): boolean
  local names: mut {string: boolean} = {}
  for _, some in ipairs({ Complete.commands(shell, false), programs or Complete.programs(shell) }) do
    for name in pairs(some) do
      names[name] = true
    end
  end
  local own: mut {string: boolean} = {}
  for name in pairs(shell.functions) do
    own[name] = true
  end
  for name in pairs(shell.aliases) do
    own[name] = true
  end
  for name in RESERVED:gmatch("%a+") do
    names[name] = true
  end
  local place: Prompt.Place = {
    names = names, own = own, replies = replies,
    file = function(name: string): boolean
      local at, _ = Fs.stat(shell:place(name))
      return at ~= nil
    end,
  }
  return function(line: string): boolean return Prompt.for_agent(line, place) end
end

--- How the last word of `line` may go on. `names` are those of the shell of Inferno, where the line is for it.
function Complete.words(shell: Shells.Shell, line: string, names?: Complete.Names): Complete.Answer
  local start: integer
  local first: boolean
  if names ~= nil then
    start, first = last_word_of_inferno(line)
  else
    start, first = last_word(line)
  end
  local quote = if names ~= nil then names.quote else Syntax.quote end
  local typed = line:sub(start)
  local found: mut {string: boolean} = {}
  local variable = typed:match("%$([%a_]?[%w_]*)$")
  if variable ~= nil then
    local before = typed:sub(1, #typed - #variable)
    local variables: mut {string: boolean} = {}
    for name in pairs(shell.vars) do
      variables[name] = true
    end
    for name in pairs(if names ~= nil then names.variables else variables end) do
      if name:sub(1, #variable) == variable then found[before .. name] = true end
    end
  else
    local bare = if names ~= nil then (typed:gsub("'", "")) else (typed:gsub("\\(.)", "%1"):gsub("['\"]", "")) end
    if first and bare:find("/", 1, true) == nil then
      local commands: mut {string: boolean} = Complete.commands(shell, bare ~= "")
      if names ~= nil then
        for name in pairs(names.commands) do
          commands[name] = true
        end
      end
      for name in pairs(commands) do
        -- A program may have any name. `[` stands for itself.
        if name:sub(1, #bare) == bare then
          found[(if name == "[" then name else quote(name) end) .. " "] = true
        end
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
          found[head .. quote(rest) .. (if dirs then "/" else " " end)] = true
        end
      end
    end
  end
  local words: mut {string} = {}
  for word in pairs(found) do
    words[#words + 1] = word
  end
  table.sort(words)
  return { kept = start - 1, words = words }
end

return Complete
