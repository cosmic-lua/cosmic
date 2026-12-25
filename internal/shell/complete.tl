--- How the word before the cursor may go on: the shell's commands, its variables, and the files.

local Applets = require("internal.shell.applets")
local Fs = require("cosmic.fs")
local type Shells = require("internal.shell.shell")
local Machine = require("internal.shell.machine")
local Syntax = require("internal.shell.syntax")

local record Complete
  record Answer
    --- How many bytes of the line stay.
    kept: integer
    words: {string}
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
      for name in pairs(shell.builtins) do
        offer(name)
      end
      for name in pairs(shell.functions) do
        offer(name)
      end
      for name in pairs(shell.aliases) do
        offer(name)
      end
      for name in pairs(Applets.table) do
        offer(name)
      end
      for name in Machine.page_programs():gmatch("%S+") do
        offer(name)
      end
      if bare ~= "" then
        for dir in (shell:get("PATH") or ""):gmatch("[^:]+") do
          local names, _ = Fs.list(dir)
          for _, name in ipairs(names or {}) do
            -- `[` is the shell's too, and stays as it is.
            if found[name .. " "] == nil and name:sub(1, #bare) == bare then
              found[Syntax.quote(name) .. " "] = true
            end
          end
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
  return { kept = start - 1, words = words }
end

return Complete
