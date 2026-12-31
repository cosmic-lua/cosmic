--- The file `ID/mcp` of an agent service ([`cosmic.agent.service`]), as the service has it. The program that opens it is
--- the MCP server with the tools of a machine ([`cosmic.agent.tools_server`]), and the agent is the client. Each message
--- is a JSON object on a line. The file only carries them: what the methods mean is up to the two ends.
---
--- One program has the file at a time. A later one takes its place, so a machine that starts again does not wait until
--- the service has seen that its old connection is gone.

local type Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Retold = require("cosmic.agent.retold")

local type Object = {string: Json.Value}

--- A request that waits for its answer.
local record Pending
  mut answer?: Object
  mut why?: Failure
  answered: Poll.Notifier
end

--- Returns a copy of `message` that has the id `id`.
local function with_id(message: Object, id: Json.Value): Object
  local out = Retold.copy(message)
  out["id"] = id
  return out
end

--- The two ends of the messages of one conversation.
local class Pipe
  --- The number of the open that has the file, nil if none has it, and the number of the last one.
  mut holder?: integer
  mut opens: integer
  --- The lines that the holder has not read yet.
  mut lines: string
  --- The requests that wait, by the id that they have in the file. The agent's own ids can come again in its next turn.
  pending: mut {integer: Pending}
  mut requests: integer
  --- Wakes the read of the holder.
  grown: Poll.Notifier

  --- Takes the file from the program that has it. The requests that wait fail with `why`.
  function drop(self, why: string)
    self.holder, self.lines = nil, ""
    for id, one in pairs(self.pending) do
      self.pending[id] = nil
      one.why = Failure.new(why)
      one.answered:notify_all()
    end
    self.grown:notify_all()
  end

  function put(self, message: Object): (true) | (nil, Failure)
    local line, why = Json.encode(message)
    if line == nil then return nil, why end
    self.lines = self.lines .. line .. "\n"
    self.grown:notify_all()
    return true
  end

  --- Sends `message` to the program that has the file. Returns its answer, or an empty object if `message` has no `id`
  --- and so gets none. If the wait is cancelled, the program is told that nobody waits any more.
  function send(self, message: Object): (Object) | (nil, Failure)
    if self.holder == nil then
      return nil, Failure.new("no machine has the tools of this conversation open (mcp): open the conversation on the machine, and send the text again")
    end
    local id = message["id"]
    if id == nil then
      local put, unput = self:put(message)
      if put == nil then return nil, unput end
      return {}
    end
    self.requests = self.requests + 1
    local number = self.requests
    local pending: Pending = { answer = nil, why = nil, answered = Poll.notifier() }
    local put, unput = self:put(with_id(message, number))
    if put == nil then return nil, unput end
    self.pending[number] = pending
    while true do
      local answer, why = pending.answer, pending.why
      if answer ~= nil then return with_id(answer, id) end
      if why ~= nil then return nil, why end
      local woken, cancelled = pending.answered:wait()
      if woken == nil then
        if self.pending[number] ~= nil then
          self.pending[number] = nil
          local _, _ = self:put({ jsonrpc = "2.0", method = "notifications/cancelled", params = { requestId = number } })
        end
        return nil, cancelled
      end
    end
  end

  --- Takes a line of the program that has the file.
  function take(self, line: string): (true) | (nil, Failure)
    local message, why = Json.decode_object(line, { null_value = Json.null })
    if message == nil then return nil, Failure.within(why, "mcp") end
    local id = Json.integer_of(message["id"])
    local pending = if id ~= nil and message["method"] == nil then self.pending[id] else nil end
    -- An answer that nobody waits for, or a notification.
    if id == nil or pending == nil then return true end
    self.pending[id] = nil
    pending.answer = message
    pending.answered:notify_all()
    return true
  end

  --- Opens the file for one program.
  function open(self, how: Directory.How): (Directory.Open) | (nil, Failure)
    if not (how.reads and how.writes) then
      return nil, Failure.new("mcp is for an MCP server, which opens it to read and to write")
    end
    self:drop("another program opened mcp")
    self.opens = self.opens + 1
    local mine = self.opens
    self.holder = mine
    local rest: mut {string} = {}
    return {
      read = function(_: integer, count: integer): (string) | (nil, Failure)
        while self.holder == mine and self.lines == "" do
          local woken, why = self.grown:wait()
          if woken == nil then return nil, why end
        end
        if self.holder ~= mine then return "" end
        local part = self.lines:sub(1, count)
        self.lines = self.lines:sub(count + 1)
        return part
      end,
      write = function(data: string): (true) | (nil, Failure)
        if self.holder ~= mine then return nil, Failure.new("another program opened mcp") end
        local from = 1
        while true do
          local ends = data:find("\n", from, true)
          if ends == nil then break end
          rest[#rest + 1] = data:sub(from, ends - 1)
          local line = table.concat(rest)
          rest, from = {}, ends + 1
          local taken, why = self:take(line)
          if taken == nil then return nil, why end
        end
        rest[#rest + 1] = data:sub(from)
        return true
      end,
      close = function(_: boolean): true
        if self.holder == mine then self:drop("the machine with the tools is gone") end
        return true
      end,
    }
  end
end

local record ToolsFile
  --- The messages of one conversation.
  type Pipe = Pipe
  --- A request that waits for its answer.
  type Pending = Pending
  --- A JSON object.
  type Object = Object
end

--- Returns the messages of a new conversation, in a task of [`Poll.run`].
function ToolsFile.new(): ToolsFile.Pipe
  local pipe: Pipe = { holder = nil, opens = 0, lines = "", pending = {}, requests = 0, grown = Poll.notifier() }
  return pipe
end

return ToolsFile
