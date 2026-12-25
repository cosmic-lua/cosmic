--- What a snippet of `cosmic agent` asks to have opened to the sandbox ([`Host.request_access`]): a file or directory
--- outside the working directory. The session is held in a sandbox of its own, which nothing in it can widen, so its
--- starter decides, outside of it: the judge of auto mode ([`cmd.cosmic.agent_auto`]) or the person. After a yes the
--- session ends between two requests to the model, and its starter starts it again with one more `--grant`; it then goes
--- on with the same turn. The grant ends with the run.
---
--- The judge decides alone on what lies beneath the home, has no hidden name on its way, and, where it would be written,
--- is no part of a git repository, whose hooks run outside the sandbox. The rest is the person's to answer. What a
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
    --- The act in words, for the judge and the person: `read and write the directory "/home/ada/data"`.
    does: string
    --- Whether the judge may say yes.
    judged: boolean
  end
end

--- What each letter lets the tools do.
local WORDS <const>: {{string}} = { { "r", "read" }, { "w", "write" }, { "x", "run programs of" }, { "c", "create and remove files in" } }

--- The longest path that is shown to someone who decides, in bytes.
local MOST_PATH <const> = 500

--- Whether `path` is in a git repository, itself one, or holds one: `home` is as far up as is looked.
local function in_repository(path: string, home: string): boolean
  local at = path
  while Fs.within(at, home) do
    local there, _ = Fs.status(at .. "/.git")
    if there == nil or there.exists then return true end
    if at == home then break end
    at = Fs.dirname(at)
  end
  local found, _ = Fs.status(path)
  if found == nil or not found.is_dir then return found == nil end
  local held = Policy.git_dirs(path)
  return #held.found > 0 or #held.unlisted > 0 or #held.out > 0
end

--- What a request for `path` with `letters` in the working directory `cwd` asks for. Nil and why where nobody is asked.
function AgentGrant.wanted(path: string, letters: string, cwd: string, home?: string): (AgentGrant.Wanted) | (nil, Failure)
  local real, why = Fs.absolute(path)
  if real == nil then return nil, why end
  if #real > MOST_PATH or real:find("%c") ~= nil then
    return nil, Failure.new("a path of more than " .. tostring(MOST_PATH) .. " bytes, or with a control character, is not opened")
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
  local judged = false
  if home_real ~= nil and real ~= home_real and Fs.within(real, home_real) then
    local under = real:sub(#home_real + 1)
    -- macOS keeps in ~/Library what other systems keep in hidden directories.
    judged = under:find("/.", 1, true) == nil and under:match("^/*Library/") == nil and under:match("^/*Library$") == nil
    if judged and kept:find("[wc]") ~= nil then judged = not in_repository(real, home_real) end
  end
  local kind = if status.is_dir then "the directory " else "the file " end
  return { path = real, letters = kept, judged = judged,
    does = table.concat(does, ", ") .. " " .. kind .. Json.quote(TerminalText.escape(real, { strict_utf8 = true })) }
end

return AgentGrant
