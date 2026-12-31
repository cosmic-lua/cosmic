--- The tools of this machine for an agent that runs elsewhere. An agent service has the file `ID/mcp` for them
--- ([`cosmic.agent.service`]): the program that opens it to read and to write is an MCP server for that conversation,
--- with a JSON object on each line. [`cosmic.agent.files`] does this with the tools of [`cosmic.agent.tools`].
---
--- It speaks the revisions of MCP that begin with `initialize`, which the agents that run on a computer still use.
--- [`cosmic.mcp.server`] refuses these. An agent asks for its tools here only by `tools/list` and `tools/call`.

local Attachment = require("cosmic.agent.attachment")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Retold = require("cosmic.agent.retold")
local Sessions = require("cosmic.agent.sessions")
local String = require("cosmic.string")
local type Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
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
    --- Called when the other end is gone, before the calls that still run are stopped.
    gone: function()
  end
end

--- Returns `result` as MCP has it.
local function given(text: string, result: Tools.Result): Object
  local content: mut {Json.Value} = { { type = "text", text = String.as_utf8(text) } }
  for _, image in ipairs(result.images or {}) do
    content[#content + 1] = Attachment.block(image)
  end
  return Retold.result_of({ type = "tool_result", content = Json.array(content), is_error = result.is_error })
end

--- Serves MCP at `fd`, a file that is open to read and to write, until the other end is gone. Returns true at the end of
--- the file, and nil and a Failure if it fails or the task is cancelled. Calls run one after another, and those that
--- still run at the end are stopped. Leaves `fd` open.
function ToolsServer.serve(fd: integer, options: ToolsServer.Options): (true) | (nil, Failure)
  local running: mut {Poll.Task: boolean} = {}
  --- The functions that stop the calls, by the ids of their requests.
  local stops: mut {string: function()} = {}
  local over = false
  local _ended <close> = Defer.new(function()
    over = true
    options.gone()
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
  local writing, calling = Poll.lock("tools_server: a write outside a task"), Poll.lock("tools_server: a call outside a task")

  local function answer(id: Json.Value, field: string, value: Json.Value)
    local text = assert(Json.encode({ jsonrpc = "2.0", id = id, [field] = value })) .. "\n"
    local held, _ = writing:acquire()
    if held == nil then return end
    local _released <close> = Defer.new(function() writing:release() end)
    -- If the other end is gone, the next read says so. A line that is cut off would spoil the next one.
    Poll.shielded(function()
      while text ~= "" do
        local wrote, _ = sys.write(fd, text)
        if wrote == nil then return end
        text = text:sub(wrote + 1)
      end
    end)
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
      worker = options.worker, stopped = stopped, tools = options.tools, commands = true })
    local text = result.text
    local raw = result.raw
    if raw ~= nil then
      local asked, _ = Json.encode(input)
      local output, _ = Sessions.output(options.db, options.session, { tool = name, input = asked or "{}", text = raw, is_error = result.is_error, call = id })
      if output ~= nil then text = Sessions.pointer(output) .. text end
    end
    -- [`Host.reply`] ends the turn of an agent that runs here. This one goes on.
    if result.answer ~= nil then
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
      answer(id, "result", { protocolVersion = Json.string_of(params["protocolVersion"]) or "", capabilities = { tools = NONE },
        serverInfo = { name = "machine", version = "1" }, instructions = WHERE })
    elseif method == "ping" then
      answer(id, "result", NONE)
    elseif method == "tools/list" then
      local list: mut {Json.Value} = {}
      for _, tool in ipairs(options.tools) do
        if Tools.for_model(tool) then
          list[#list + 1] = { name = tool.name, description = Tools.described(tool, true), inputSchema = tool.schema,
            _meta = { ["anthropic/maxResultSizeChars"] = MOST_RESULT,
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

  local rest = ""
  while true do
    local more, why, errno = sys.read(fd, 65536)
    if more == nil then
      return nil, if errno == sys.EINTR then Failure.cancelled() else Failure.new(why) end
    end
    if more == "" then return true end
    local text = rest .. more
    local from = 1
    while true do
      local ends = text:find("\n", from, true)
      if ends == nil then break end
      local message = Json.decode_object(text:sub(from, ends - 1), { null_value = Json.null })
      from = ends + 1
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
    rest = text:sub(from)
  end
end

return ToolsServer
