--- How `cosmic agent chat` begins again after the programs ended, as when a page loads anew: it writes that to
--- /prog/self/resume ([`cosmic.proc.srv`]) once its session has an id, if its starter gave it a label.
---
--- A held session has no /prog. It tells its starter the id at a pipe, and the starter writes.

local Choice = require("cosmic.agent.choice")
local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Programs = require("cosmic.proc.srv")
local Sessions = require("cosmic.agent.sessions")
local sys = require("cosmic.sys")

--- The variable that says to a held session that its starter waits for the id, and the descriptor of that pipe in the
--- session. It is beside those of [`cmd.cosmic.agent_auto`].
local TELLS <const> = "COSMIC_AGENT_TELLS"
local TELLS_FD <const> = 203

--- What of a command line only says which session it begins with, or which model. A session keeps its model.
local LEFT_OUT <const>: {string: boolean} = {
  ["--session"] = true, ["--continue"] = true, ["--new"] = true, ["--fork"] = true, ["--model"] = true,
}

local record Resume
  --- The pipe at which a held session tells its id.
  record Pipe
    --- The descriptors for the session, by their numbers there.
    fds: {integer: integer}
    --- Waits for the id, and calls `keep` with it, in a task of its own.
    watch: function(keep: function(id: string)): Poll.Task
    --- Closes the pipe.
    release: function()
  end
  LABEL: string
  TELLS: string
end

Resume.LABEL = Programs.LABEL
Resume.TELLS = TELLS

--- Returns whether a run of `cosmic agent` writes how it begins again. `first` is whether it is a chat, and not a held one
--- that is started again.
function Resume.wanted(env: function(string): string?, first: boolean): boolean
  return first and env("COSMIC_AGENT_HELD") ~= "1" and (env(Resume.LABEL) or "") ~= ""
end

--- Returns the words that go on with the session `id` as `got`, the command line of a chat, has it.
function Resume.words(got: Flags.Parsed, env: function(string): string?, id: string): {string}
  local out: mut {string} = { "cosmic", "agent", "chat" }
  local seen: mut {string: integer} = {}
  local model = got.values["--model"]
  for _, name in ipairs(got.given) do
    seen[name] = (seen[name] or 0) + 1
    if LEFT_OUT[name] == true then continue end
    -- The name of the session's model tells its provider, which `/model` can change, but not at each root and for each name.
    if name == "--provider" and not (got.values[name] == "openai" and (env("OPENAI_BASE_URL") or "") ~= "") and
        (model == nil or Choice.provider(model) ~= nil) then
      continue
    end
    local value = (got.all[name] or {})[seen[name]!]
    out[#out + 1] = if value == nil then name else name .. "=" .. value end
  end
  out[#out + 1] = "--session=" .. id
  return out
end

--- Writes how the chat in `dir` with the command line `got` and the session `id` begins again. If it cannot, it says so to
--- `complain`.
function Resume.keep(got: Flags.Parsed, env: function(string): string?, dir: string, id: string, complain: function(line: string))
  local text, why = Json.encode({ dir = dir, argv = Resume.words(got, env, id) })
  if text ~= nil then
    local kept, unkept = Fs.write("/prog/self/resume", text .. "\n")
    -- A chat that ends at once cancels this.
    if kept ~= nil or unkept.errno == sys.EINTR then return end
    why = unkept
  end
  complain("chat: it cannot begin again by itself: " .. tostring(why))
end

--- Makes the pipe for a held session.
function Resume.pipe(): (Resume.Pipe) | (nil, Failure)
  local ends, why, errno = sys.pipe()
  if ends == nil then return nil, Failure.of_errno(errno, why) end
  return {
    fds = { [TELLS_FD] = ends.writer },
    watch = function(keep: function(id: string)): Poll.Task
      return Poll.spawn(function()
        if Poll.readable(ends.reader) == nil then return end
        local line, _ = sys.read(ends.reader, 256)
        local id = (line or ""):match("^(%S+)\n$")
        if id ~= nil and Sessions.is_id(id) then keep(id) end
      end)
    end,
    release = function()
      local _, _ = sys.close(ends.reader)
      local _, _ = sys.close(ends.writer)
    end,
  }
end

--- Tells the starter of this held session its id.
function Resume.tell(id: string)
  local _, _ = sys.write(TELLS_FD, id .. "\n")
  local _, _ = sys.close(TELLS_FD)
  local _, _ = sys.unsetenv(TELLS)
end

return Resume
