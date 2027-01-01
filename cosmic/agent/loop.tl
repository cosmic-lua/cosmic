--- @public
--- The tools of this machine for the agent of a conversation of [`cosmic.agent.srv`], whichever model answers and wherever that runs.
--- A window that shows a conversation can have them, so that the programs of the agent have the variables, the folders and the
--- mounts of that window:
---
---     assert(Loop.hold("/mnt/agent", { id = "k3f9a2xq", db = db, cwd = "/home" }))
---
--- [`Loop.hold`] opens the file `loop` of the conversation, and goes on until the file or the conversation is closed. One program has
--- the file at a time. If none has it when the agent needs its tools, the conversations start one ([`Files.Options.loop`]). If the
--- program ends, the call that it was at fails, and the agent goes on.
---
--- The file has a JSON object on each line. The program reads:
---
---     {"mcp":LINE}            a message of MCP, of the agent for the tools
---     {"mcp_end":true}        that agent is gone
---
--- It writes:
---
---     {"leaves":true}         at the start: this program ends when no answer is to come ([`Loop.Options.leaves`])
---     {"mcp":LINE,"id":ID}    the answer to the request ID

local Channel = require("cosmic.channel")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local type Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local Tools = require("cosmic.agent.tools")
local ToolsServer = require("cosmic.agent.tools_server")
local Worker = require("cosmic.agent.worker")

local record Loop
  --- What a loop needs.
  record Options
    --- The id of the conversation.
    id: string
    --- The database that keeps the whole of a long output ([`Sessions.open`]).
    db: Sqlite.Handle
    --- The folder of the calls.
    cwd: string
    --- Whether [`Loop.hold`] returns when no answer is to come, so that a window can have the loop then. [`Files.Options.loop`]
    --- wants such a program.
    leaves?: boolean
    --- What an agent with `tools machine` can use here: [`Tools.all`] if nil. They can do all that this program can.
    tools?: {Tools.Tool}
    --- Returns a new worker that runs the snippets of the conversation, which the loop closes: [`Worker.new`] if nil.
    worker?: function(): Worker.Set
    --- What the snippets can load code from ([`Worker.Options`] `modules`).
    modules?: {string}
    --- Returns what the agent is told before its first text. For an agent of a service, these are the `instructions` of MCP
    --- ([`ToolsServer.Options`]), which Claude Code cuts after 4,096 characters, with what the server says before them. For a
    --- model with an API, they are its system prompt.
    instructions?: function(): string
  end

  --- The two ways of the messages, each as the text of a JSON object.
  record Link
    --- Returns the next message, or nil at the end.
    receive: function(): string?
    --- Sends a message. If the other end is gone, `receive` says so.
    send: function(text: string)
  end
end

--- Gives the tools over `link` until its end, in a task of [`Poll.run`].
function Loop.serve(link: Loop.Link, options: Loop.Options)
  local mcp: Channel.Queue<string>? = nil
  local tasks: mut {Poll.Task: boolean} = {}
  local _ended <close> = Defer.new(function()
    local lines = mcp
    if lines ~= nil then lines:close() end
    Poll.shielded(function()
      local all: mut {Poll.Task} = {}
      for task in pairs(tasks) do
        all[#all + 1] = task
      end
      for _, task in ipairs(all) do
        task:cancel()
        local _, _ = task:join()
      end
    end)
  end)

  --- Serves one agent, which sends what `lines` gives.
  local function serve(lines: Channel.Queue<string>)
    local worker = options.worker
    ToolsServer.serve({
      receive = function(): string?
        local one, _ = lines:receive()
        return if one is string then one else nil end
      end,
      send = function(said: string, number: Json.Value)
        link.send(assert(Json.encode({ mcp = said, id = number })))
      end,
    }, { tools = options.tools or Tools.all(), worker = if worker ~= nil then worker() else Worker.new() end, cwd = options.cwd, db = options.db, session = options.id,
      modules = options.modules, instructions = options.instructions })
  end

  while true do
    local text = link.receive()
    if text == nil then return end
    local message, garbled = Json.decode_object(text, { null_value = Json.null })
    if message == nil then error(tostring(garbled)) end
    local line = Json.string_of(message["mcp"])
    if message["mcp_end"] == true then
      if mcp ~= nil then mcp:close() end
      mcp = nil
    elseif line ~= nil then
      if mcp == nil then
        local lines: Channel.Queue<string> = Channel.new()
        mcp = lines
        local mine: Poll.Task? = nil
        local task = Poll.spawn(function()
          serve(lines)
          local ended = mine
          if ended ~= nil then tasks[ended] = nil end
        end)
        mine = task
        tasks[task] = true
      end
      local _, _ = mcp!:send(line)
    end
  end
end

--- Returns a function that takes the pieces of a text, and returns the whole lines that each one ends.
function Loop.splitter(): function(piece: string): {string}
  local rest: mut {string} = {}
  return function(piece: string): {string}
    local lines: mut {string} = {}
    local from = 1
    while true do
      local ends = piece:find("\n", from, true)
      if ends == nil then break end
      rest[#rest + 1] = piece:sub(from, ends - 1)
      lines[#lines + 1] = table.concat(rest)
      rest, from = {}, ends + 1
    end
    if from <= #piece then rest[#rest + 1] = piece:sub(from) end
    return lines
  end
end

--- Returns the messages at `fd`, a file that is open to read and to write.
function Loop.link(fd: integer): Loop.Link
  local writing = Poll.lock("loop: a message outside a task")
  local splits = Loop.splitter()
  local lines: {string} = {}
  local taken = 0
  return {
    receive = function(): string?
      while lines[taken + 1] == nil do
        local more, _ = sys.read(fd, 65536)
        if more == nil or more == "" then return nil end
        lines, taken = splits(more), 0
      end
      taken = taken + 1
      return lines[taken]
    end,
    send = function(said: string)
      local held, _ = writing:acquire()
      if held == nil then return end
      local _released <close> = Defer.new(function() writing:release() end)
      -- A line that is cut off would spoil the next one.
      Poll.shielded(function()
        local text = said .. "\n"
        while text ~= "" do
          local wrote, _ = sys.write(fd, text)
          if wrote == nil then return end
          text = text:sub(wrote + 1)
        end
      end)
    end,
  }
end

--- Gives the tools to the conversation `options.id` in the folder `at` ([`cosmic.agent.srv`]). Returns true when the conversation
--- needs it no more. Returns nil and a Failure if the file `loop` cannot be opened, as when another
--- program has it. `ready` is called once this program has it.
function Loop.hold(at: string, options: Loop.Options, ready?: function()): (true) | (nil, Failure)
  local talk <const> = at .. "/" .. options.id
  local fd, why, errno = sys.open(talk .. "/loop", sys.O_RDWR)
  if fd == nil then return nil, Failure.of_errno(errno, why, talk .. "/loop") end
  local _closed <close> = Defer.new(function() local _, _ = sys.close(fd) end)
  if ready ~= nil then ready() end
  local link = Loop.link(fd)
  if options.leaves == true then link.send(assert(Json.encode({ leaves = true }))) end
  Loop.serve(link, options)
  return true
end

return Loop
