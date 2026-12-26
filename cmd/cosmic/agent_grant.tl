--- What a snippet of `cosmic agent` asks to have opened to the sandbox ([`Host.request_access`]): a file or directory
--- outside the working directory. The session is held in a sandbox of its own, which nothing in it can widen, so its
--- starter decides, outside of it: the judge of auto mode ([`cmd.cosmic.agent_auto`]) or the person. After a yes the
--- session ends between two requests to the model, and its starter starts it again with one more `--grant`; it then goes
--- on with the same turn. The grant ends with the run.
---
--- The judge decides alone on what lies beneath the home, has no hidden name on its way (one below it opens with it), and,
--- where it would be written, is no part of a git repository, whose hooks run outside the sandbox, nor of a directory
--- that holds the person's programs. The rest is the person's to answer. What a
--- `--grant` may not reach (the agent's own files, its keys and MCP config) is refused as ever.

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local TerminalText = require("internal.build.terminal_text")
local sys = require("cosmic.sys")

local record AgentGrant
  --- One such request.
  record Wanted
    --- The real path, no link in it.
    path: string
    --- What to do there: of `rwxc`, in this order.
    letters: string
    --- The act in words, for the judge and the person: `read, write the directory "/home/ada/data" and all in it`.
    does: string
    --- Why the judge may not say yes, so that the person is asked; nil where it may.
    left?: string
  end
end

--- What each letter lets the tools do.
local WORDS <const>: {{string}} = { { "r", "read" }, { "w", "write" }, { "x", "run programs of" }, { "c", "create and remove files in" } }

--- The longest path that is shown to someone who decides, in bytes.
local MOST_PATH <const> = 500

--- Whether a git repository, a bare one too, may lie below the directory `path`: also where one of its directories
--- cannot be listed, or a link in it leads out of it.
local function holds_repository(path: string): boolean
  local real, _ = sys.realpath(path)
  if real == nil then return true end
  local left: mut {string} = { real }
  while #left > 0 do
    local dir = table.remove(left)!
    local names, _ = sys.readdir(dir)
    if names == nil then return true end
    for name, kind in pairs(names) do
      local at = dir .. "/" .. name
      -- In any letters, as a file system that tells them not apart takes them.
      if name:lower() == ".git" or name:lower() == "head" then return true end
      if kind == "link" then
        local to, _ = sys.realpath(at)
        if to == nil then return true end
        if not Fs.within(to, real) then
          local there, _ = sys.lstat(to)
          if there == nil or there.kind == "dir" then return true end
        end
      elseif kind ~= "file" then
        local there, _ = sys.lstat(at)
        if there == nil or there.kind == "dir" then left[#left + 1] = at end
      end
    end
  end
  return false
end

--- Whether `path` is in a git repository, a bare one too, itself one, or holds one.
local function in_repository(path: string): boolean
  local at = path
  while true do
    -- HEAD is in each directory that git takes for a repository, whatever else is.
    for _, name in ipairs({ "/.git", "/HEAD" }) do
      local there, _ = Fs.status(at .. name)
      if there == nil or there.exists then return true end
    end
    local up = Fs.dirname(at)
    if up == at then break end
    at = up
  end
  local found, _ = Fs.status(path)
  if found == nil or not found.is_dir then return found == nil end
  return holds_repository(path)
end

--- How many links on the way to a place are followed.
local MOST_LINKS <const> = 40

--- Each place that `path`, an absolute one, leads by: every link on its way, and last where it ends, there or not.
local function places_of(path: string): {string}
  local out: mut {string} = {}
  local at = ""
  local left: mut {string} = {}
  local function push(text: string)
    local parts: mut {string} = {}
    for part in text:gmatch("[^/]+") do
      parts[#parts + 1] = part
    end
    -- The next one is the last of `left`.
    for n = #parts, 1, -1 do
      local part = parts[n]!
      left[#left + 1] = part
    end
  end
  push(path)
  while #left > 0 and #out < MOST_LINKS do
    local part = table.remove(left)!
    if part == ".." then
      at = if at == "" then "" else Fs.dirname(at) end
      if at == "/" then at = "" end
    elseif part ~= "." then
      local here = at .. "/" .. part
      local target, _ = sys.readlink(here)
      if target == nil then
        at = here
      else
        out[#out + 1] = here
        if target:sub(1, 1) == "/" then at = "" end
        push(target)
      end
    end
  end
  out[#out + 1] = if at == "" then "/" else at end
  return out
end

--- Whether who may write in `path` may change what `programs`, a PATH, runs: a directory of it, or a link in one, lies there
--- or leads by there, also where it is not there yet.
local function holds_programs(path: string, programs: string): boolean
  local function leads_by(place: string): boolean
    for _, each in ipairs(places_of(place)) do
      if Fs.within(each, path) then return true end
    end
    return false
  end
  for entry in programs:gmatch("[^:]+") do
    if entry:sub(1, 1) == "/" then
      if leads_by(entry) then return true end
      local places = places_of(entry)
      local real = places[#places] or entry
      if Fs.within(path, real) then return true end
      local names, _ = sys.readdir(real)
      if names == nil then
        local there, _ = Fs.status(real)
        if there == nil or there.exists then return true end
      end
      for name, kind in pairs(names or {}) do
        if kind ~= "dir" and kind ~= "file" and leads_by(real .. "/" .. name) then return true end
      end
    end
  end
  return false
end

--- Why the judge may not open `path` with `letters`; nil where it may.
local function left_of(path: string, letters: string, home?: string, programs?: string): string?
  if home == nil or path == home or not Fs.within(path, home) then
    return "it is not in your home"
  end
  local under = path:sub(#home + 1)
  if under:find("/.", 1, true) ~= nil then return "it is hidden" end
  -- macOS keeps in ~/Library what other systems keep in hidden directories.
  if (under .. "/"):find("^/*Library/") ~= nil then return "it is in ~/Library" end
  if letters:find("[wc]") == nil then return nil end
  if holds_programs(path, programs or "") then
    return "it is where programs lie that you run outside the sandbox"
  end
  if in_repository(path) then
    return "it has to do with a git repository, whose hooks run outside the sandbox"
  end
  return nil
end

--- What a request for `path` with `letters` in the working directory `cwd` asks for. `programs`
--- is the PATH of the person. Nil and why where nobody is asked.
function AgentGrant.wanted(path: string, letters: string, cwd: string, home?: string, programs?: string): (AgentGrant.Wanted) | (nil, Failure)
  local real, why = Fs.absolute(path)
  if real == nil then return nil, why end
  if #real > MOST_PATH or real:find("%c") ~= nil or utf8.len(real) == nil then
    return nil, Failure.new("a path of more than " .. tostring(MOST_PATH) .. " bytes, with a control character or not in UTF-8, is not opened")
  end
  if letters == "" or letters:find("[^rwxc]") ~= nil then
    return nil, Failure.new("the letters are of rwxc")
  end
  local work, work_why = Fs.absolute(cwd)
  if work == nil then return nil, work_why end
  if Fs.within(real, work) then
    return nil, Failure.new("it is in the working directory, where what is closed stays closed")
  end
  if Fs.within(work, real) then
    return nil, Failure.new("it holds the working directory: ask for less")
  end
  local status, status_why = Fs.status(real)
  if status == nil then return nil, status_why end
  local kept = ""
  local does: mut {string} = {}
  for _, each in ipairs(WORDS) do
    local letter, word = each[1] or "", each[2] or ""
    if letters:find(letter, 1, true) ~= nil then
      kept = kept .. letter
      does[#does + 1] = word
    end
  end
  -- A start refuses these, so they are refused with what to ask for.
  local function has(letter: string): boolean return kept:find(letter, 1, true) ~= nil end
  if has("x") and not has("r") then return nil, Failure.new("x needs r too") end
  if has("c") and not has("w") then return nil, Failure.new("c needs w too") end
  if status.is_dir and has("w") and not has("c") then
    return nil, Failure.new("a directory that is written needs c too: ask for rwc")
  end
  local home_real: string? = if home ~= nil then Fs.absolute(home) else nil end
  local kind = if status.is_dir then "the directory " else "the file " end
  return { path = real, letters = kept, left = left_of(real, kept, home_real, programs),
    does = table.concat(does, ", ") .. " " .. kind .. Json.quote(TerminalText.escape(real, { strict_utf8 = true })) ..
      (if status.is_dir then " and all in it" else "" end) }
end

return AgentGrant
