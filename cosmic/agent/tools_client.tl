--- The other end of [`cosmic.agent.tools_server`]: the tools of a program that has the loop of a conversation
--- ([`cosmic.agent.loop`]), for the model that this program asks.

local Attachment = require("cosmic.agent.attachment")
local Channel = require("cosmic.channel")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Retold = require("cosmic.agent.retold")
local Tools = require("cosmic.agent.tools")
local ToolsServer = require("cosmic.agent.tools_server")

--- How often a call looks whether the person stopped it.
local LOOKS <const> = Clock.ms(50)
--- How long a server has to say what tools it has. One that says nothing is a computer that sleeps, or a connection that is gone.
local LONGEST_START <const> = Clock.seconds(5)
local GONE <const> = "the program that has these tools is gone"
--- A call that was cut off.
local CUT <const> = GONE .. ". It can have done a part of this call"

local class Client
  --- Sends a message to the server.
  send: function(line: string)
  --- The answers that are to come, by the ids of their requests.
  waits: mut {string: Channel.Queue<Tools.Object>}
  mut last: integer
  mut closed: boolean
  --- What the server said at the start, once it was asked.
  mut found?: {Tools.Tool}
  mut told: string
  --- The folder of the calls.
  mut cwd: string
  starting: Poll.Lock

  --- Takes a message of the server.
  function hears(self, line: string)
    local message, _ = Json.decode_object(line, { null_value = Json.null })
    local wait = if message ~= nil then self.waits[tostring(message["id"])] else nil end
    if wait ~= nil and message ~= nil then local _, _ = wait:try_send(message) end
  end

  --- Ends the calls that wait, as the server is gone.
  function close(self)
    self.closed = true
    for _, wait in pairs(self.waits) do
      wait:close()
    end
  end

  --- Sends `message`, which has an id of its own only here, and returns the answer of the server, with the id of `message`. An
  --- empty object is the answer to a message with no id. `stopped` is asked meanwhile, and ends the request if it returns true.
  --- Fails with the kind "timeout" after `most` nanoseconds.
  function pass(self, message: Tools.Object, stopped: function(): boolean, most?: integer): (Tools.Object) | (nil, Failure)
    if self.closed then return nil, Failure.new(GONE) end
    local own = message["id"]
    if own == nil then
      -- It names a request by the id that the caller gave it, which the server does not know. The server is told
      -- when the task of the call is cancelled. Otherwise, the call runs to its end.
      if message["method"] == "notifications/cancelled" then return {} end
      self.send(assert(Json.encode(message)))
      return {}
    end
    self.last = self.last + 1
    local id = self.last
    local wait: Channel.Queue<Tools.Object> = Channel.new({ capacity = 1 })
    self.waits[tostring(id)] = wait
    local answered = false
    local _ends <close> = Defer.new(function()
      self.waits[tostring(id)] = nil
      if answered or self.closed then return end
      local cancels: Tools.Object = { jsonrpc = "2.0", method = "notifications/cancelled", params = { requestId = id } }
      Poll.shielded(function() self.send(assert(Json.encode(cancels))) end)
    end)
    self.send(assert(Json.encode({ ...message, id = id })))
    local began = Clock.monotonic_ns()
    while true do
      local answer, why = wait:receive(LOOKS)
      if answer == false then return nil, Failure.new(CUT) end
      if answer == nil then
        if why.kind ~= "timeout" then return nil, why end
        if stopped() then return nil, Failure.new("stopped") end
        if most ~= nil and Clock.monotonic_ns() - began > most then
          return nil, Failure.timeout("the program that has these tools does not answer")
        end
        continue
      end
      answered = true
      return { ...answer, id = own }
    end
  end

  --- Returns the result of a request ([`Client.pass`]).
  function asks(self, method: string, params: Tools.Object, stopped: function(): boolean, most?: integer): (Tools.Object) | (nil, Failure)
    local answer, why = self:pass({ jsonrpc = "2.0", id = 0, method = method, params = params }, stopped, most)
    if answer == nil then return nil, why end
    local result = Json.object_of(answer["result"])
    if result == nil then
      local trouble = Retold.object(answer["error"])
      return nil, Failure.new(Json.string_of(trouble["message"]) or "the tools gave no answer")
    end
    return result
  end

  --- Asks the server once for its tools and for what it tells an agent. Returns the tools. `stopped` is asked meanwhile.
  function start(self, stopped: function(): boolean): ({Tools.Tool}) | (nil, Failure)
    local held, unheld = self.starting:acquire()
    if held == nil then return nil, unheld end
    local _released <close> = Defer.new(function() self.starting:release() end)
    if self.found ~= nil then return self.found! end
    local begun, unbegun = self:asks("initialize", { protocolVersion = "2025-06-18", clientInfo = { name = ToolsServer.OWN, version = "1" } }, stopped, LONGEST_START)
    if begun == nil then return nil, unbegun end
    local listed, unlisted = self:asks("tools/list", {}, stopped, LONGEST_START)
    if listed == nil then return nil, unlisted end
    local out: mut {Tools.Tool} = {}
    for i, one in ipairs(Json.array_of(listed["tools"]) or {}) do
      local tool = Retold.object(one)
      local name = Json.string_of(tool["name"]) or ""
      out[i] = { name = name, snippet = Json.string_of(Retold.object(tool["_meta"])[ToolsServer.SNIPPET]) or "", guidelines = {}, description = Json.string_of(tool["description"]) or "",
        schema = Retold.object(tool["inputSchema"]),
        run = function(input: Tools.Object, context: Tools.Context): Tools.Result
          return self:call(name, input, context)
        end }
    end
    self.cwd = Json.string_of(Retold.object(begun["_meta"])[ToolsServer.CWD]) or ""
    self.told = Json.string_of(begun["instructions"]) or ""
    self.found = out
    return out
  end

  --- Runs the tool `name` there.
  function call(self, name: string, input: Tools.Object, context: Tools.Context): Tools.Result
    local stopped = context.stopped or function(): boolean return false end
    -- The server is told first that this is cosmic.
    local ready, unready = self:start(stopped)
    if ready == nil then return { text = name .. ": " .. tostring(unready), is_error = true } end
    local result, why = self:asks("tools/call", { name = name, arguments = input }, stopped)
    if result == nil then return { text = name .. ": " .. tostring(why), is_error = true } end
    local words: mut {string} = {}
    local images: mut {Attachment.Item} = {}
    for _, item in ipairs(Json.array_of(result["content"]) or {}) do
      local one = Retold.object(item)
      if one["type"] == "image" then
        local bytes, garbled = Codec.unbase64(Json.string_of(one["data"]) or "")
        local image, unfit: Attachment.Item?, Failure? = nil, garbled
        if bytes ~= nil then image, unfit = Attachment.new(bytes, "image") end
        if image ~= nil then
          images[#images + 1] = image
        else
          words[#words + 1] = "[image: " .. tostring(unfit) .. "]"
        end
      else
        words[#words + 1] = Json.string_of(one["text"]) or ""
      end
    end
    if #images > 0 and context.unseen ~= nil then
      local unseen = context.unseen(images)
      if unseen ~= nil then
        words[#words + 1] = unseen
        images = {}
      end
    end
    return { text = table.concat(words, "\n"), is_error = result["isError"] == true, images = if #images > 0 then images else nil end,
      answer = Json.string_of(Retold.object(result["_meta"])[ToolsServer.ANSWER]) }
  end
end

local record ToolsClient
  type Client = Client
end

--- Returns the client of a server that gets what `send` takes. Give what the server says to `hears`.
function ToolsClient.new(send: function(line: string)): ToolsClient.Client
  return { send = send, waits = {}, last = 0, closed = false, found = nil, told = "", cwd = "", starting = Poll.lock("tools_client: a call outside a task") }
end

return ToolsClient
