--- Requests from a `cosmic agent` snippet to open a file or directory outside the working directory to the sandbox
--- ([`Host.request_access`]). Because nothing inside the session's sandbox can widen it, the starter decides outside
--- it, using the auto-mode judge ([`cmd.cosmic.agent_auto`]) or asking the person. After approval, the session exits
--- between two model requests, and the starter restarts it with one more `--grant` to continue the same turn. The
--- grant lasts only for that run.
---
--- The judge decides alone on reading or running programs under the home directory when no path component leading to
--- the target is hidden. Hidden entries beneath the granted path open with it. Everything else goes to the person,
--- including any write request: a file written there (a script, a git hook) may run outside the sandbox later. Paths
--- that `--grant` cannot reach (the agent's own files, its keys, and MCP config) are always refused.

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local TerminalText = require("cosmic.terminal_text")

local record AgentGrant
  --- One such request.
  record Wanted
    --- The real path, no link in it.
    path: string
    --- Access letters from `rwxc`, in that order.
    letters: string
    --- The act in words, for the judge and the person: `read, write the directory "/home/ada/data" and all in it`.
    does: string
    --- Why the judge cannot approve the request and must ask the person. Nil if the judge may approve it.
    left?: string
  end
  --- Why the judge cannot approve write access to a path it may approve to read.
  WRITTEN: string
end

AgentGrant.WRITTEN = "it grants write access"

--- What each letter lets the tools do.
local WORDS <const>: {{string}} = { { "r", "read" }, { "w", "write" }, { "x", "run programs of" }, { "c", "create and remove files in" } }

--- The longest path that is shown to someone who decides, in bytes.
local MOST_PATH <const> = 500

--- Returns why the judge cannot open `path` with `letters`, or nil if the judge may.
local function left_of(path: string, letters: string, home?: string): string?
  if home == nil or path == home or not Fs.within(path, home) then
    return "it is outside your home directory"
  end
  local under = path:sub(#home + 1)
  if under:find("/.", 1, true) ~= nil then return "it is hidden" end
  -- macOS keeps in ~/Library what other systems keep in hidden directories.
  if (under .. "/"):find("^/*Library/") ~= nil then return "it is in ~/Library" end
  if letters:find("[wc]") ~= nil then return AgentGrant.WRITTEN end
  return nil
end

--- Returns what a request for `path` with `letters` in the working directory `cwd` asks for. Returns nil and a
--- failure if the request is refused without asking anyone.
function AgentGrant.wanted(path: string, letters: string, cwd: string, home?: string): (AgentGrant.Wanted) | (nil, Failure)
  local real, why = Fs.absolute(path)
  if real == nil then return nil, why end
  if #real > MOST_PATH or real:find("%c") ~= nil or utf8.len(real) == nil then
    return nil, Failure.new("cannot open a path longer than " .. tostring(MOST_PATH) .. " bytes, containing control characters, or not valid UTF-8")
  end
  if letters == "" or letters:find("[^rwxc]") ~= nil then
    return nil, Failure.new("letters must be from rwxc")
  end
  local work, work_why = Fs.absolute(cwd)
  if work == nil then return nil, work_why end
  if Fs.within(real, work) then
    return nil, Failure.new("cannot grant a path in the working directory, where closed paths stay closed")
  end
  if Fs.within(work, real) then
    return nil, Failure.new("path contains the working directory; ask for a narrower path")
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
  -- A start refuses these combinations, so refuse them here and say what to ask for.
  local function has(letter: string): boolean return kept:find(letter, 1, true) ~= nil end
  if has("x") and not has("r") then return nil, Failure.new("x needs r too") end
  if has("c") and not has("w") then return nil, Failure.new("c needs w too") end
  if status.is_dir and has("w") and not has("c") then
    return nil, Failure.new("writing to a directory needs c too: ask for rwc")
  end
  local home_real: string? = if home ~= nil then Fs.absolute(home) else nil end
  local kind = if status.is_dir then "the directory " else "the file " end
  return { path = real, letters = kept, left = left_of(real, kept, home_real),
    does = table.concat(does, ", ") .. " " .. kind .. Json.quote(TerminalText.escape(real, { strict_utf8 = true })) ..
      (if status.is_dir then " and all in it" else "" end) }
end

return AgentGrant
