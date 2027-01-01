--- The tools of this machine for an agent that runs elsewhere. An agent service has the file `ID/mcp` for them
--- ([`cosmic.agent.service`]): the program that opens it to read and to write is an MCP server for that conversation,
--- with a JSON object on each line. [`cosmic.agent.loop`] does this with the tools of [`cosmic.agent.tools`].
---
--- It speaks the revisions of MCP that begin with `initialize`, which the agents that run on a computer still use.
--- [`cosmic.mcp.server`] refuses these. An agent asks for its tools here only by `tools/list` and `tools/call`.

local Attachment = require("cosmic.agent.attachment")
local Defer = require("cosmic.defer")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Retold = require("cosmic.agent.retold")
local Sessions = require("cosmic.agent.sessions")
local String = require("cosmic.string")
local type Sqlite = require("cosmic.sqlite")
local Tools = require("cosmic.agent.tools")
local Worker = require("cosmic.agent.worker")

local type Object = {string: Json.Value}
local object = Retold.object
local NONE <const>: Object = {}

--- What the agent is told of its tools.
local WHERE <const> = "The tools of the server `machine` run on another computer than you do: a cosmic machine, where the person works. " ..
  "Its files, programs and folders are not those of the computer that you run on, which other messages can describe. " ..
  "They have no sandbox there: a snippet can use the network and start programs. Host.reply does not end your turn."
--- The most characters of a result that Claude Code gives the model, and not a file with it.
local MOST_RESULT <const> = 500000

local record ToolsServer
  --- The name of a client that is cosmic itself ([`cosmic.agent.tools_client`]). It says where the tools are in its own words, and
  --- takes more from `_meta`: the answer of [`Host.reply`], the folder of the calls, and the `snippet` of a tool.
  OWN: string
  ANSWER: string
  CWD: string
  SNIPPET: string
  --- What [`ToolsServer.serve`] takes.
  record Options
    --- The tools ([`Tools.all`]). Those for code alone are left out.
    tools: {Tools.Tool}
    --- What runs the snippets of the tool `run`. The server closes it.
    worker: Worker.Set
    --- The folder that they work in.
    cwd: string
    --- The database and the id of the conversation. The whole output of a call is kept there.
    db: Sqlite.Handle
    session: string
    --- What a snippet can load code from ([`Worker.Options`] `modules`).
    modules?: {string}
    --- Returns what the agent is told when it starts, after what this server says of its tools. Claude Code cuts the two
    --- together after 4,096 characters, unless its settings say otherwise.
    instructions?: function(): string
  end

  --- The two ways of the messages, each as the text of a JSON object.
  record Link
    --- Returns the next message, or nil at the end or if the task is cancelled.
    receive: function(): string?
    --- Sends the answer to the request `id`.
    send: function(text: string, id: Json.Value)
  end
end

ToolsServer.OWN = "cosmic"
ToolsServer.ANSWER = "cosmic/answer"
ToolsServer.CWD = "cosmic/cwd"
ToolsServer.SNIPPET = "cosmic/snippet"

--- Returns `result` as MCP has it.
local function given(text: string, result: Tools.Result): Object
  local content: mut {Json.Value} = { { type = "text", text = String.as_utf8(text) } }
  for _, image in ipairs(result.images or {}) do
    content[#content + 1] = Attachment.block(image)
  end
  return Retold.result_of({ type = "tool_result", content = Json.array(content), is_error = result.is_error })
end

--- Serves MCP over `link` until its end. Calls run one after another, and those that still run at the end are stopped.
function ToolsServer.serve(link: ToolsServer.Link, options: ToolsServer.Options)
  local running: mut {Poll.Task: boolean} = {}
  --- The functions that stop the calls, by the ids of their requests.
  local stops: mut {string: function()} = {}
  local over = false
  local _ended <close> = Defer.new(function()
    over = true
    Poll.shielded(function()
      local tasks: mut {Poll.Task} = {}
      for task in pairs(running) do
        tasks[#tasks + 1] = task
      end
      for _, task in ipairs(tasks) do
        task:cancel()
        local _, _ = task:join()
      end
      Worker.close(options.worker)
    end)
  end)
  -- Whether the client is [`ToolsServer.OWN`].
  local is_own = false
  local calling = Poll.lock("tools_server: a call outside a task")

  local function answer(id: Json.Value, field: string, value: Json.Value)
    link.send(assert(Json.encode({ jsonrpc = "2.0", id = id, [field] = value })), id)
  end

  --- Runs the call that `params` describe.
  local function call(params: Object, stopped: function(): boolean): Object
    local name, input = Json.string_of(params["name"]) or "", object(params["arguments"])
    local id = Json.string_of(object(params["_meta"])["claudecode/toolUseId"])
    local held, cancelled = calling:acquire()
    if held == nil then return given(tostring(cancelled), { text = "", is_error = true }) end
    local _released <close> = Defer.new(function() calling:release() end)
    if stopped() then return given("", { text = "", is_error = true }) end
    local result = Tools.dispatch(options.tools, name, input, { cwd = options.cwd, db = options.db, session = options.session,
      worker = options.worker, stopped = stopped, tools = options.tools, commands = true,
      modules = options.modules })
    local text = result.text
    local raw = result.raw
    if raw ~= nil then
      local asked, _ = Json.encode(input)
      local output, _ = Sessions.output(options.db, options.session, { tool = name, input = asked or "{}", text = raw, is_error = result.is_error, call = id })
      if output ~= nil then text = Sessions.pointer(output) .. text end
    end
    -- [`Host.reply`] ends the turn of an agent of cosmic. Another one goes on.
    if result.answer ~= nil and is_own then
      local said = given(text, result)
      return { content = said["content"]!, isError = said["isError"]!, _meta = { [ToolsServer.ANSWER] = result.answer! } }
    elseif result.answer ~= nil then
      text = text .. "\n[Host.reply does not reach the person from here. Say this yourself:]\n" .. result.answer!
    end
    return given(text, result)
  end

  local function take(message: Object)
    local method, params = message["method"], object(message["params"])
    if method == "notifications/cancelled" then
      local stop = stops[tostring(params["requestId"])]
      if stop ~= nil then stop() end
      return
    end
    local id = message["id"]
    if id == nil then return end
    if method == "initialize" then
      local told = if options.instructions ~= nil then options.instructions!() else nil end
      is_own = object(params["clientInfo"])["name"] == ToolsServer.OWN
      answer(id, "result", { protocolVersion = Json.string_of(params["protocolVersion"]) or "", capabilities = { tools = NONE },
        serverInfo = { name = "machine", version = "1" }, instructions = if is_own then told or "" else WHERE .. (if told ~= nil then "\n\n" .. told else "" end) end,
        _meta = { [ToolsServer.CWD] = options.cwd } })
    elseif method == "ping" then
      answer(id, "result", NONE)
    elseif method == "tools/list" then
      local list: mut {Json.Value} = {}
      for _, tool in ipairs(options.tools) do
        if Tools.for_model(tool) then
          list[#list + 1] = { name = tool.name, description = Tools.described(tool, true), inputSchema = tool.schema,
            _meta = { ["anthropic/maxResultSizeChars"] = MOST_RESULT, [ToolsServer.SNIPPET] = tool.snippet,
              -- Claude Code with its own tools too shows the model only the names of others, unless a tool says so.
              ["anthropic/alwaysLoad"] = true } }
        end
      end
      answer(id, "result", { tools = Json.array(list) })
    elseif method == "tools/call" then
      local stopped = false
      stops[tostring(id)] = function() stopped = true end
      local result = call(params, function(): boolean return stopped or over end)
      stops[tostring(id)] = nil
      -- Nobody waits for a call that was stopped, and one that ends with this server has no result.
      if not (stopped or over) then answer(id, "result", result) end
    else
      answer(id, "error", { code = -32601, message = "no such method: " .. tostring(method) })
    end
  end

  while true do
    local text = link.receive()
    if text == nil then return end
    local message = Json.decode_object(text, { null_value = Json.null })
    if message == nil then continue end
    -- In a task of its own: a call can take long, and others come meanwhile.
    local mine: Poll.Task? = nil
    local task = Poll.spawn(function()
      take(message)
      local ended = mine
      if ended ~= nil then running[ended] = nil end
    end)
    mine = task
    running[task] = true
  end
end

return ToolsServer
