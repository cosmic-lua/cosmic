--- What a snippet of `cosmic agent` asks to have opened to the sandbox ([`Host.request_access`]): a file or directory
--- outside the working directory. The session is held in a sandbox of its own, which nothing in it can widen, so its
--- starter decides, outside of it: the judge of auto mode ([`cmd.cosmic.agent_auto`]) or the person. After a yes the
--- session ends between two requests to the model, and its starter starts it again with one more `--grant`; it then goes
--- on with the same turn. The grant ends with the run.
---
--- The judge decides alone on reading, and running programs of, what lies beneath the home and has no hidden name on its
--- way (one below it opens with it). The rest is the person's to answer, each path to be written too: what is written
--- there (a script, a git hook) may run outside the sandbox later. What a `--grant` may not reach (the agent's own files,
--- its keys and MCP config) is refused as ever.

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local TerminalText = require("cosmic.terminal_text")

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
  --- Why the judge may not open a path that it may open to read.
  WRITTEN: string
end

AgentGrant.WRITTEN = "it grants write access"

--- What each letter lets the tools do.
local WORDS <const>: {{string}} = { { "r", "read" }, { "w", "write" }, { "x", "run programs of" }, { "c", "create and remove files in" } }

--- The longest path that is shown to someone who decides, in bytes.
local MOST_PATH <const> = 500

--- Why the judge may not open `path` with `letters`; nil where it may.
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

--- What a request for `path` with `letters` in the working directory `cwd` asks for. Nil and why where
--- nobody is asked.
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
  -- A start refuses these, so they are refused with what to ask for.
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
