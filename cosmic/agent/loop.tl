--- @public
--- What a conversation of [`cosmic.agent.files`] needs a program for: the loop that asks the API of a model, and the tools of this
--- machine, also for an agent that answers elsewhere. A window that shows a conversation can run it, so that the programs of
--- the agent have the variables, the folders and the mounts of that window:
---
---     assert(Loop.hold("/mnt/agent", { id = "k3f9a2xq", db = db, cwd = "/home" }))
---
--- [`Loop.hold`] opens the file `loop` of the conversation, and goes on until the file or the conversation is closed. One program has
--- the file at a time. If none has it when a text comes, the conversations start one ([`Files.Options.loop`]). If the
--- program ends, so does the answer that it was at.
---
--- The file has a JSON object on each line. The program reads:
---
---     {"answer":{"text":T,"model":M,"dir":D,"effort":E,"machine":B}}   what an API is to answer
---     {"steer":[TEXT, …]}     the texts that came meanwhile, after `steers`
---     {"stop":true}           end the answer
---     {"mcp":LINE}            a message of MCP, of an agent elsewhere for the tools
---     {"mcp_end":true}        that agent is gone
---
--- It writes:
---
---     {"leaves":true}         at the start: this program ends when no answer is to come ([`Loop.Options.leaves`])
---     {"log":KIND,"fields":[[NAME, VALUE], …]}   a line for `log`
---     {"stored":true}         a message is in the database
---     {"steers":true}         asks which texts came meanwhile
---     {"ended":true,"why":W}  the answer is over. `why` is "" if it did not fail
---     {"mcp":LINE,"id":ID}    the answer to the request ID

local type Agent = require("cosmic.agent")
local ApiAnswers = require("cosmic.agent.api_answers")
local Channel = require("cosmic.channel")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local type Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local Tools = require("cosmic.agent.tools")
local ToolsServer = require("cosmic.agent.tools_server")
local Worker = require("cosmic.agent.worker")

local type Object = {string: Json.Value}

local record Loop
  --- What a loop needs.
  record Options
    --- The id of the conversation.
    id: string
    --- The database that has its messages ([`Sessions.open`]).
    db: Sqlite.Handle
    --- The folder of a conversation with no setting `dir`, and of the calls of an agent that answers elsewhere.
    cwd: string
    --- Whether [`Loop.hold`] returns when no answer is to come, so that a window can have the loop then. [`Files.Options.loop`]
    --- wants such a program.
    leaves?: boolean
    --- Returns what [`Agent.new`] takes for the model `model` of the conversation `id`, which works in the folder `dir`: the
    --- key and the instructions, say. This is asked for each text, and a Failure ends the answer. Its `tools` are what
    --- `tools machine` gives this agent, in place of [`Loop.Options.tools`]. If nil, the key is that of the environment
    --- ([`Choice.backend`]).
    api?: function(id: string, model: string, dir: string): (Agent.Options) | (nil, Failure)
    --- What an agent with `tools machine` can use here: [`Tools.all`] if nil. They can do all that this program can.
    tools?: {Tools.Tool}
    --- Returns a new worker that runs the snippets of the conversation, which the loop closes: [`Worker.new`] if nil.
    worker?: function(): Worker.Set
    --- What the snippets of an agent that answers elsewhere can load code from ([`Worker.Options`] `modules`). `api` returns
    --- its own.
    modules?: {string}
    --- Returns what an agent that answers elsewhere is told when it starts, as the `instructions` of MCP
    --- ([`ToolsServer.Options`]). Give it the same text as the `system` that `api` returns. Claude Code cuts
    --- it, with what the server says before it, after 4,096 characters.
    instructions?: function(): string
  end

  --- The two ways of the messages, each as the text of a JSON object.
  record Link
    --- Returns the next message, or nil at the end.
    receive: function(): string?
    --- Sends a message. If the other end is gone, `receive` says so.
    send: function(text: string)
  end

  --- The files of a conversation.
  record FilesOf
    --- Returns the bytes of a file, or false if there is none with that name.
    read: function(name: string): (string | false) | (nil, Failure)
    --- Keeps a file.
    write: function(name: string, bytes: string): (true) | (nil, Failure)
  end
end

--- Runs the loop over `link` until its end, in a task of [`Poll.run`].
function Loop.serve(link: Loop.Link, files: Loop.FilesOf, options: Loop.Options)
  local tasks: mut {Poll.Task: boolean} = {}
  local learned: ApiAnswers.Learned = {}
  local steered: Channel.Queue<{string}> = Channel.new()
  local mcp: Channel.Queue<string>? = nil
  local worker: Worker.Set? = nil
  local stopped, over = false, false
  local function makes(): Worker.Set
    local given = options.worker
    return if given ~= nil then given() else Worker.new() end
  end

  local function spawn(does: function())
    local mine: Poll.Task? = nil
    local task = Poll.spawn(function()
      does()
      local ended = mine
      if ended ~= nil then tasks[ended] = nil end
    end)
    mine = task
    tasks[task] = true
  end
  local _ended <close> = Defer.new(function()
    over = true
    steered:close()
    local lines, runs = mcp, worker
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
      if runs ~= nil then Worker.close(runs) end
    end)
  end)
  local function send(message: Object) link.send(assert(Json.encode(message))) end

  --- Has the API answer what `asked` describes.
  local function answer(asked: Object): (true) | (nil, Failure)
    local name = ApiAnswers.model(Json.string_of(asked["model"]) or "") or ""
    local dir = Json.string_of(asked["dir"]) or options.cwd
    local api = options.api
    local made, why: Agent.Options?, Failure? = nil, nil
    if api ~= nil then
      made, why = api(options.id, name, dir)
    else
      made, why = ApiAnswers.options(name, dir)
    end
    if made == nil then return nil, why! end
    local tools: {Tools.Tool} = {}
    if asked["machine"] == true then
      tools = made.tools or options.tools or Tools.all()
      if worker == nil then worker = makes() end
    end
    return ApiAnswers.answer({
      text = Json.string_of(asked["text"]) or "", db = options.db, id = options.id, learned = learned,
      options = { ...made, cwd = dir, effort = Json.string_of(asked["effort"]) or made.effort, tools = tools, worker = worker },
      says = function(kind: string, fields: {{Json.Value}})
        local list: mut {Json.Value} = {}
        for i, field in ipairs(fields) do
          list[i] = Json.array(field)
        end
        send({ log = kind, fields = Json.array(list) })
      end,
      stored = function() send({ stored = true }) end,
      steers = function(): {string}
        send({ steers = true })
        local texts, _ = steered:receive()
        return if texts == nil or texts == false then {} else texts end
      end,
      stopped = function(): boolean return stopped or over end,
      read = files.read, write = files.write,
    })
  end

  while true do
    local text = link.receive()
    if text == nil then return end
    local message, garbled = Json.decode_object(text, { null_value = Json.null })
    if message == nil then error(tostring(garbled)) end
    local asked, steer, line = Json.object_of(message["answer"]), Json.array_of(message["steer"]), Json.string_of(message["mcp"])
    if asked ~= nil then
      stopped = false
      spawn(function()
        local why = ""
        local ran, raised = pcall(function()
          local done, failed = answer(asked)
          if done == nil then why = tostring(failed) end
        end)
        if not ran then why = tostring(raised) end
        -- An answer that ends with this loop has no end from here.
        if not over then send({ ended = true, why = why }) end
      end)
    elseif steer ~= nil then
      local texts: mut {string} = {}
      for i, one in ipairs(steer) do
        texts[i] = Json.string_of(one) or ""
      end
      local _, _ = steered:try_send(texts)
    elseif message["stop"] == true then
      stopped = true
    elseif message["mcp_end"] == true then
      if mcp ~= nil then mcp:close() end
      mcp = nil
    elseif line ~= nil then
      if mcp == nil then
        local lines: Channel.Queue<string> = Channel.new()
        mcp = lines
        spawn(function()
          ToolsServer.serve({
            receive = function(): string?
              local one, _ = lines:receive()
              return if one is string then one else nil end
            end,
            send = function(said: string, number: Json.Value) send({ mcp = said, id = number }) end,
          }, { tools = options.tools or Tools.all(), worker = makes(), cwd = options.cwd, db = options.db, session = options.id,
            modules = options.modules, instructions = options.instructions })
        end)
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

--- Has the loop of the conversation `options.id` in the folder `at` ([`cosmic.agent.files`]). Returns true when the conversation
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
  Loop.serve(link, {
    read = function(name: string): (string | false) | (nil, Failure)
      local bytes, unread = Fs.read(talk .. "/files/" .. name)
      if bytes ~= nil then return bytes end
      if unread.errno == sys.ENOENT then return false end
      return nil, unread
    end,
    write = function(name: string, bytes: string): (true) | (nil, Failure)
      return Fs.write(talk .. "/files/" .. name, bytes)
    end,
  }, options)
  return true
end

return Loop
