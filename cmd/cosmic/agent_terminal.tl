--- Where `cosmic agent` reads and writes ([`AgentTerminal.Io`]), and the process's own input: a line at a time, with what
--- the person types while the model works kept for the next read.

local Agent = require("cosmic.agent")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Worker = require("cosmic.agent.worker")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local Signal = require("cosmic.signal")
local bare = require("internal.build.bare")
local logger = require("internal.build.logger")

--- Signal hold for one turn.
local record Hold
  --- The signal caught since the hold began, or 0.
  caught: function(): integer
  --- Ends the hold, without acting on what it caught.
  release: function()
end

--- Where `run` reads and writes; replaced in tests.
local record Io is bare.Io
  --- Reads the next line from standard input, showing `prompt` first if standard input is a terminal. Returns nil
  --- at end of input.
  read_line: function(prompt: string): string?
  --- Waits at most `ns` nanoseconds for a whole line or end of input on standard input. Returns whether one arrived
  --- for [`read_line`] to read. When nil, [`read_line`] is used alone without waiting.
  wait?: function(ns: integer): boolean
  --- Returns the current time as [`Clock.now_ns`] does. Defaults to [`Clock.now_ns`] when nil.
  now?: function(): integer
  --- Reads all of standard input ([`Flags.read`] of "-"), or returns nil and an error message if reading fails.
  read_all: function(): string?, string
  --- Returns the next whole line typed while the model works, without waiting, or nil if no whole line is ready
  --- yet.
  typed: function(): string?
  --- Holds SIGHUP, SIGINT and SIGTERM while a turn runs ([`Signal.guard`]).
  hold: function(): Hold
  --- Whether a person types into standard input.
  tty: function(): boolean
  --- The environment variable `name`.
  env: function(name: string): string?
  --- Opens the API's requests. Defaults to [`Http.open`] when nil.
  send?: Agent.Send
  --- Starts the run's worker. When nil, defaults to [`Worker.new`] running `cosmic agent worker` from this
  --- program's own file.
  worker?: function(): Worker.Set
end

local record AgentTerminal
  type Hold = Hold
  type Io = Io
  standard: Io
end

-- Unread bytes from standard input: `pending` followed by the chunks in `unended`. While `unended` is non-empty,
-- neither `pending` nor any chunk in `unended` contains a newline. This joins a multi-megabyte line once
-- instead of on every chunk.
local pending = ""
local unended: mut {string} = {}

--- Joins `unended` to `pending`.
local function join_pending()
  if #unended == 0 then return end
  pending = pending .. table.concat(unended)
  unended = {}
end

--- Waits for and reads the next chunk from standard input. Returns false at end of input.
local function take_chunk(): boolean
  local chunk, _ = Fs.stdin:read(64 * 1024)
  if chunk == nil or chunk == false then return false end
  unended[#unended + 1] = chunk
  if chunk:find("\n", 1, true) ~= nil then join_pending() end
  return true
end

--- Removes and returns the leading whole line from `pending`, or returns nil if `pending` has no newline.
local function take_line(): string?
  local nl = pending:find("\n", 1, true)
  if nl == nil then return nil end
  local line = pending:sub(1, nl - 1)
  pending = pending:sub(nl + 1)
  return line
end

local function read_line(prompt: string): string?
  if Proc.tty(Fs.stdin.fd) then local _, _ = Fs.stdout:write(prompt) end
  while true do
    local line = take_line()
    if line ~= nil then return line end
    -- Lets other tasks in a chat that asks continue while waiting.
    if Poll.in_task() then local _, _ = Poll.readable(Fs.stdin.fd) end
    if not take_chunk() then
      join_pending()
      if pending == "" then return nil end
      local last = pending
      pending = ""
      return last
    end
  end
end

local function wait(ns: integer): boolean
  local deadline = Clock.now_ns() + ns
  while pending:find("\n", 1, true) == nil do
    local left = deadline - Clock.now_ns()
    if left <= 0 then return false end
    local ready, _ = Poll.readable(Fs.stdin.fd, left)
    if not ready then return false end
    -- Return true at end of input so read_line sees it.
    if not take_chunk() then return true end
  end
  return true
end

--- Returns the next whole line that a terminal holds, or nil if there is none. It does not yield to other tasks: tool
--- calls also call this, and if one chunk woke two tasks, the second would block in its read.
local function typed(): string?
  while true do
    local line = take_line()
    if line ~= nil then return line end
    local ready, _ = sys.poll({ Fs.stdin.fd }, { sys.POLLIN }, 0)
    if ready == nil or (ready[1] or 0) == 0 or not take_chunk() then return nil end
  end
end

local function hold(): Hold
  local guard, _ = Signal.guard()
  return {
    caught = function(): integer return if guard ~= nil then guard:cancelled() else 0 end end,
    release = function()
      if guard == nil then return end
      -- Ctrl-C stops only the current turn. SIGTERM is re-delivered when the guard closes, ending the run once the
      -- turn is kept.
      if guard:cancelled() == 2 then
        local _, _ = guard:release()
      else
        local _, _ = guard:close()
      end
    end,
  }
end

local function read_all(): string?, string
  local text, why = Flags.read("-")
  if text == nil then return nil, tostring(why) end
  return text, ""
end

local standard: Io = {
  out = logger.out,
  err = bare.err,
  read_line = read_line,
  wait = wait,
  read_all = read_all,
  typed = typed,
  hold = hold,
  tty = function(): boolean return Proc.tty(Fs.stdin.fd) end,
  env = Env.get,
}
AgentTerminal.standard = standard

return AgentTerminal
