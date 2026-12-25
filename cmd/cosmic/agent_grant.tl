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
local Policy = require("cosmic.agent.policy")
local TerminalText = require("internal.build.terminal_text")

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
  local held = Policy.git_dirs(path)
  return #held.found > 0 or #held.unlisted > 0 or #held.out > 0
end

--- Whether `path` holds a directory of `programs`, a PATH, or lies in one.
local function holds_programs(path: string, programs: string): boolean
  for entry in programs:gmatch("[^:]+") do
    local real, _ = Fs.absolute(entry)
    if real ~= nil and (Fs.within(real, path) or Fs.within(path, real)) then return true end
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
  local home_real: string? = if home ~= nil then Fs.absolute(home) else nil end
  local kind = if status.is_dir then "the directory " else "the file " end
  return { path = real, letters = kept, left = left_of(real, kept, home_real, programs),
    does = table.concat(does, ", ") .. " " .. kind .. Json.quote(TerminalText.escape(real, { strict_utf8 = true })) ..
      (if status.is_dir then " and all in it" else "" end) }
end

return AgentGrant
