--- @public
--- Conversations with agents as files. A program serves them, at `/mnt/agent` say, for windows, programs and other
--- agents:
---
---     local db = assert(Sessions.open("/home/agents.db"))
---     local agents <close> = assert(Files.open({ db = db, cwd = "/home", service = function(name: string): string
---       return "/n/" .. name
---     end }))
---     local served <close> = assert(Directory.serve("/mnt/agent", agents.at))
---
--- `README` there says what each file is, and which models can answer ([`Service.readme`]). The files are those of an agent
--- service ([`cosmic.agent.service`]), and mean the same. Who has `confirm` can say yes to its own calls. An agent that must
--- not gets the folder of its conversation alone.
---
--- With `tools machine`, the agent gets the tools of this machine ([`Loop.Options.tools`]), which the program with the loop of the
--- conversation runs. This program asks a model with an API itself ([`Files.Options.api`]). An agent service can run on another
--- computer: this program opens `ID/mcp` at the service, and passes the calls on. They work in [`Loop.Options.cwd`]. While this
--- program or that of the loop is gone, the calls fail.
---
--- An agent service works on while this program is gone. The transcript is here:
--- each message goes to the database ([`cosmic.agent.sessions`]) once it is whole, with how far the service's log was
--- read. When this program starts again, it reads the log from there, so it has what the service did meanwhile. While the
--- service cannot be reached, its log is asked for again each second, and a new text fails at once. A service that has the
--- conversation no more fails the answer.
---
--- `log` has the lines of the service's log, byte for byte, and keeps them while the service is gone. A line is in
--- the database before anyone reads it, so an offset has the same bytes after this program starts again. All programs that
--- show a conversation by `log` agree. Where no line of the service ends the
--- answers, because it has the conversation no more, there is an `end` {at, kind, why} from this module, with no `line`
--- and no `turn`. A text that the service never took is not there.
---
--- A module of this program ([`cosmic.agent.runner`]) answers for a model with an API, and for each agent of
--- [`Files.Options.runners`], such as Claude Code. This program then writes the log itself, with the same kinds of lines. The answer
--- ends with this program: the next start puts its `end` in the log, and that of each text that waited.

local type Agent = require("cosmic.agent")
local AgentService = require("cosmic.agent.service")
local ApiAnswers = require("cosmic.agent.api_answers")
local Channel = require("cosmic.channel")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local type Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Linked = require("cosmic.agent.linked")
local Loop = require("cosmic.agent.loop")
local Poll = require("cosmic.poll")
local Rand = require("cosmic.rand")
local Readmes = require("cosmic.agent.readmes")
local type Runner = require("cosmic.agent.runner")
local Sessions = require("cosmic.agent.sessions")
local Service = require("cosmic.service")
local String = require("cosmic.string")
local type Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local Time = require("cosmic.time")
local Tools = require("cosmic.agent.tools")
local ToolsClient = require("cosmic.agent.tools_client")
local Worker = require("cosmic.agent.worker")

--- The conversations of a program, as [`Files.open`] gives them.
local class Set
  --- What is at a path, for [`Directory.serve`].
  at: Service.At
  --- Ends the tasks that read the logs, and waits for them.
  ends: function()

  --- Reads no log any more. The agents work on, and the next [`Files.open`] has what they did.
  function close(self)
    self.ends()
  end

  function __close(self)
    self:close()
  end
end

local record Files
  --- What [`Files.open`] takes.
  record Options
    --- Where the conversations are kept ([`Sessions.open`]).
    db: Sqlite.Handle
    --- The directory that the database has for a conversation with no setting `dir`. The service is not told of it.
    cwd: string
    --- Returns the directory with the files of an agent service, such as `/n/claude` for `claude`.
    service: function(name: string): (string) | (nil, Failure)
    --- The agents that run in this program, by the word before the slash in the name of a model: `claude` answers for `claude/opus`.
    --- No agent service with one of these names gets a new conversation.
    runners?: {string: Runner}
    --- Runs a program that has the loop of the conversation `id` ([`Loop.hold`]), and returns when it has ended. This is called if
    --- an agent needs the tools of `machine` and no other program has the file `loop`. If nil, this program gives an agent service
    --- its tools, and a model with an API has those of `own`.
    loop?: function(id: string): (true) | (nil, Failure)
    --- Returns what [`Agent.new`] takes for the model `model` of the conversation `id`, which works in the folder `dir`: the
    --- key, the sandbox and the instructions, say. This is asked for each text, and a Failure ends the answer. Its `tools` are
    --- those of `own`, in place of [`Files.Options.tools`]. If nil, the key is that of the environment ([`Choice.backend`]).
    api?: function(id: string, model: string, dir: string): (Agent.Options) | (nil, Failure)
    --- Takes the session `id` before a module answers in it, or it is cleared or deleted, and returns what gives it back. Another
    --- program can use the sessions of `db` too ([`cosmic.agent`]). Returns nil and a Failure if one has this session. If nil, no
    --- other program does.
    hold?: function(id: string): (function()) | (nil, Failure)
    --- What an agent can use in this program: [`Tools.all`] if nil. They can do all that this program can.
    tools?: {Tools.Tool}
    --- Returns a new worker that runs the snippets of these tools, which this program closes: [`Worker.new`] if nil.
    worker?: function(): Worker.Set
  end

  type Set = Set
end

--- How long until a service that is not there is asked again.
local AGAIN <const> = Clock.seconds(1)

--- The commands of `ctl`, which take no words, and its settings.
local COMMANDS <const>: {string} = { "stop", "clear", "archive" }
local SETTINGS <const>: {string} = { "model", "effort", "tools", "dir" }

--- Why an answer ended that `stop` ended, as the service's log has it.
local STOPPED <const> = "stopped"
--- How often a wait for a program looks whether the person stopped the answer.
local LOOKS <const> = Clock.ms(50)
local DELETED <const> = "the conversation was deleted"
--- How long the program with the loop has to answer a `ping`. One that says nothing is a computer that sleeps.
local LONGEST_PING <const> = Clock.seconds(5)
--- Why an answer of a module ended that this program did not end.
local ENDED <const> = "the machine stopped before the end of the answer"

--- A text for the service that its log has not shown yet.
local record Asked
  text: string
  --- Who asks, "" if nobody said.
  by: string
  answer: Service.Log
  --- Whether the service has it, or can have it.
  mut sent: boolean
  --- Whether an earlier run of this program sent it, if it came that far.
  recalled: boolean
  --- Why it gets no answer, if a module was to answer it and it was stopped before its turn.
  mut dropped?: string
end

--- The service of `model`, and the model's name there; "" for none.
local function parts_of(model: string): string, string
  local service, rest = model:match("^([^/]+)/?(.*)$")
  return service or "", rest or ""
end

--- Returns true if the setting `tools` has the word `name`.
local function has_word(tools: string?, name: string): boolean
  return (" " .. (tools or "") .. " "):find(" " .. name .. " ", 1, true) ~= nil
end
local function has_machine(tools?: string): boolean return has_word(tools, "machine") end

local function copy<V is Some>(of: {string: V}): mut {string: V}
  local out: mut {string: V} = {}
  for name, value in pairs(of) do
    out[name] = value
  end
  return out
end

--- The words of the answer to the last text in `messages`.
local function last_answer(messages: {Json.Value}): string
  local out: mut {string} = {}
  for _, message in ipairs(Sessions.messages(messages)) do
    for _, part in ipairs(message.parts) do
      if part.kind == "text" then
        if message.role == "user" then out = {} else out[#out + 1] = part.text end
      end
    end
  end
  return table.concat(out)
end

--- `text` as a block of code that is `kind`, between marks that it does not hold.
local function fenced(kind: string, text: string): string
  local marks = "```"
  while text:find(marks, 1, true) ~= nil do
    marks = marks .. "`"
  end
  return marks .. kind .. "\n" .. text .. (if text:sub(-1) == "\n" or text == "" then "" else "\n" end) .. marks
end

--- The messages of `kept`, without when they came.
local function messages_of(kept: {Sessions.Kept}): {Json.Value}
  local out: mut {Json.Value} = {}
  for i, one in ipairs(kept) do
    out[i] = one.message
  end
  return out
end

--- The transcript `kept` as Markdown: what the person said is quoted, and the time is before that and before each answer.
--- `files` has the names of the images that are there.
local function markdown(kept: {Sessions.Kept}, files: {string: boolean}): string
  local out: mut {string} = {}
  -- Whether the next words of the agent begin its answer.
  local begins = false
  for i, message in ipairs(Sessions.messages(messages_of(kept))) do
    for _, part in ipairs(message.parts) do
      local asks = part.kind == "text" and message.role == "user"
      if asks or (begins and message.role == "assistant" and (part.kind == "text" or part.kind == "tool_use")) then
        out[#out + 1] = Time.format_rfc3339((kept[i]!.at // Clock.seconds(1)) * Clock.seconds(1))
        begins = asks
      end
      if part.kind == "text" and message.role == "user" then
        out[#out + 1] = "> " .. part.text:gsub("\n", "\n> ")
      elseif part.kind == "text" then
        out[#out + 1] = part.text
      elseif part.kind == "tool_use" then
        out[#out + 1] = fenced("call", (part.name or "") .. " " .. (part.input or ""))
      elseif part.kind == "tool_result" then
        out[#out + 1] = fenced(if part.is_error == true then "error" else "result" end, part.text)
        -- A block of code shows no image.
        for _, name in ipairs(Linked.names(part.text)) do
          if files[name] ~= nil then
            local link = Linked.link(name)
            out[#out + 1] = link
          end
        end
      end
    end
  end
  return if #out == 0 then "" else table.concat(out, "\n\n") .. "\n" end
end

--- The start of a program that is to have the loop.
local record Coming
  --- Whether the program has ended, and why if it failed.
  mut over: boolean
  mut why?: Failure
end

--- A program that has the loop of a conversation.
local record Held
  link: Loop.Link
  close: function()
  --- Whether it is there only while an answer is to come.
  mut started: boolean
  --- The requests of an agent that answers elsewhere that it has not answered, by their ids.
  calls: mut {string: boolean}
  --- What asks for its tools, for a model with an API.
  client: ToolsClient.Client
end

--- Returns the end of a link that reads from `from` and writes to `to`.
local function ends_of(from: Channel.Queue<string>, to: Channel.Queue<string>): Loop.Link
  return {
    receive = function(): string?
      local text, _ = from:receive()
      return if text is string then text else nil end
    end,
    send = function(text: string) local _, _ = to:send(text) end,
  }
end

--- What a reader of `event` knows.
local record Seen
  --- The size of the log.
  mut logged: integer
  --- [`Talk.touches`].
  mut touches: integer
end

local class Talk
  id: string
  options: Files.Options
  settings: mut {string: string}
  --- What the database has of it; nil before the first text.
  mut kept?: Sessions.Served
  --- One task writes to the service at a time.
  turn: Poll.Lock
  --- The texts that wait, in the order in which the service has them.
  mut asked: mut {Asked}
  --- The answer to the last text of each name, with "" for `cons`, and that of the text that the service answers now.
  last: mut {string: Service.Log}
  mut current?: Service.Log
  --- Who sent the last text that an answer began for, "" if nobody said.
  mut by: string
  --- Whether `asked`, `last` and `current` have what the database has ([`Talk.recall`]).
  mut recalled: boolean
  --- The calls that wait for `allow` or `deny`: the `id`, `name` and `input` of each.
  mut questions: mut {{string: Json.Value}}
  --- The questions of all conversations, for `confirm`, and those of this one by the ids of their calls.
  confirms: AgentService.Confirms
  confirming: mut {string: AgentService.Question}
  --- How much of the log was taken, in bytes. It ends with a line.
  mut at: integer
  --- What of that is in no message of the database yet: the blocks of the agent's message, and the words after them.
  mut blocks: mut {Json.Value}
  mut words: mut {string}
  --- The file `mcp` at the service while a task takes the calls there, and the last such task.
  mut tools?: integer
  mut server?: Poll.Task
  opening: Poll.Lock
  --- What [`first`] found.
  mut first_text?: AgentService.First
  --- When the first of these came.
  mut began?: Time.Instant
  --- The size of its own log in bytes, and how much of that was taken.
  mut logged: integer
  mut taken: integer
  --- Wakes the readers of `event`, and how many wait there.
  grown: Poll.Notifier
  mut readers: integer
  --- The text of `status`, and the state in it, as the readers of `event` were told.
  mut told: string
  mut told_state: string
  --- How many changes `status` and the files in `files/` had, and for each of these files which change was its last one.
  mut touches: integer
  touched: mut {string: integer}
  --- Is told what happens to the conversation.
  changes: Service.Changes
  --- The files that came before the first text, which the database has no session for yet.
  mut drafts: mut {string: string}
  --- Whether a task reads the log, and whether none may any more.
  mut following: boolean
  mut closed: boolean
  mut deleted: boolean
  --- Whether it is left out of the listing.
  mut archived: boolean
  --- When the last text came, or when the conversation began, in nanoseconds since 1970.
  mut used: integer
  --- For an answer of a module: whether a task gives the answers, why the present one must end, whether the agent is to forget
  --- the conversation after it.
  mut answering: boolean
  mut halted?: string
  mut clears: boolean
  --- Whether one answer ends now, and the next one begins without an end of the loop.
  mut steering: boolean
  --- The modules that can answer, by their names. That of the APIs is "".
  runners: {string: Runner}
  --- Returns what the module gets for `text`.
  turn_of: function(talk: Talk, text: string, settings: {string: string}): Runner.Turn
  --- The task in which a module answers now.
  mut task?: Poll.Task
  --- How often the conversation was cleared. An answer that began before the last time keeps nothing.
  mut cleared: integer
  --- The questions of a module, by the ids of their calls, until the module has the answer.
  mut deciding: mut {string: AgentService.Question}
  --- One line of a module goes into the log, and is taken, at a time.
  putting: Poll.Lock
  --- Why the last answer has no normal end.
  mut ending?: string
  --- The lock of the writes to the database.
  writing: Poll.Lock
  --- The program that has the loop, what tells that one came, and the lock of the task that starts one.
  mut held?: Held
  --- The start of such a program that has not come yet.
  mut coming?: Coming
  came: Poll.Notifier
  starting: Poll.Lock
  --- The number of the last line in the log that this program wrote for a module, and of its last text.
  mut lines: integer
  mut turns: integer
  tasks: mut {Poll.Task: boolean}

  function spawn(self, does: function()): Poll.Task
    local mine: Poll.Task? = nil
    local task = Poll.spawn(function()
      local _ <close> = Defer.new(function()
        local ended = mine
        if ended ~= nil then self.tasks[ended] = nil end
      end)
      does()
    end)
    mine = task
    self.tasks[task] = true
    return task
  end

  --- Ends the tasks, and waits for them. No other begins.
  function close(self)
    self.closed = true
    local tasks: mut {Poll.Task} = {}
    for task in pairs(self.tasks) do
      tasks[#tasks + 1] = task
    end
    -- First: the task that gives the answers waits for this one.
    local answers = self.task
    if answers ~= nil then answers:cancel() end
    for _, task in ipairs(tasks) do
      task:cancel()
      local _, _ = task:join()
    end
    self:close_tools()
    self:drop_loop()
  end

  --- How it is, and why the last answer has no normal end, as `status` and `index` have it.
  function status(self): string, string?
    local kept = self.kept
    if #self.questions > 0 then return "waits", nil end
    if #self.asked > 0 or self.current ~= nil or (not self.recalled and kept ~= nil and (kept.open or #kept.asked > 0)) then
      return "works", nil
    end
    local why = self.ending
    return "idle", if why ~= nil then String.as_utf8(why) else nil end
  end

  --- Returns the text of `status`, and the state in it.
  function status_text(self): string, string
    local state, why = self:status()
    local said: mut {string: Json.Value} = { state = state, waiting = #self.asked }
    -- The log of an agent service has the turns of that service.
    if self.kept == nil or self:is_here() then said["turn"] = self.turns end
    if self.held ~= nil then said["loop"] = true end
    if why ~= nil then said["why"] = why end
    return assert(Json.encode(said)) .. "\n", state
  end

  --- Tells the readers of `event`, and of the one beside the conversations, if `status` says something new. Call it after
  --- each change of what [`Talk.status_text`] reads. [`Talk.writes`] does so itself.
  function changed(self)
    if self.deleted then return end
    local text, state = self:status_text()
    if text == self.told then return end
    self.told = text
    self:touch("status")
    if state == self.told_state then return end
    self.told_state = state
    self.changes:tell(self.id, "state", { state = state })
  end

  --- Tells the readers of `event` that the file `name` of the conversation has changed.
  function touch(self, name: string)
    self.touches = self.touches + 1
    self.touched[name] = self.touches
    self.grown:notify_all()
  end

  --- Has `question` wait for a yes, in `confirm` too.
  function asks(self, question: {string: Json.Value})
    local id = Json.string_of(question["id"]) or ""
    self:answered(id)
    self.questions[#self.questions + 1] = question
    local line = copy(question)
    line["talk"] = self.id
    local asked = self.confirms:add(assert(Json.encode(line)) .. "\n")
    self.confirming[id] = asked
    if self:is_here() then self.deciding[id] = asked end
    self.confirms.grown:notify_all()
  end

  --- Takes the call `id` from the questions.
  function answered(self, id: string)
    local confirming = self.confirming[id]
    if confirming ~= nil then
      self.confirms:remove(confirming)
      self.confirming[id] = nil
    end
    for i, one in ipairs(self.questions) do
      if one["id"] == id then
        table.remove(self.questions, i)
        return
      end
    end
  end

  --- Takes all calls from the questions.
  function asks_no_more(self)
    for _, one in ipairs({ table.unpack(self.questions) }) do
      self:answered(Json.string_of(one["id"]) or "")
    end
    self.deciding = {}
  end

  --- What the database is to have: `kept`, and how the conversation is now.
  function row(self, kept: Sessions.Served): Sessions.Served
    local asked: mut {Sessions.Waiting} = {}
    for _, one in ipairs(self.asked) do
      if one.sent then asked[#asked + 1] = { text = one.text, by = one.by } end
    end
    return { ...kept, asked = asked, by = self.by, used = self.used, open = self.current ~= nil, archived = self.archived, settings = copy(self.settings), ending = self.ending,
      questions = { table.unpack(self.questions) }, machine = has_machine(self.settings["tools"]) or (kept.machine and self:owed()) }
  end

  --- Has `does` write in one step, with the row of the conversation as it is then. One at a time: a write can wait for another
  --- program that has the database, and a later one must not pass it.
  function writes(self, does: function(row: Sessions.Served): (Sessions.Served) | (nil, Failure)): (true) | (nil, Failure)
    local locked, cancelled = self.writing:acquire()
    if locked == nil then return nil, cancelled end
    local _released <close> = Defer.new(function()
      self.writing:release()
      self:changed()
    end)
    local kept, why = does(self:row(self.kept!))
    if kept == nil then return nil, why end
    self.kept = kept
    return true
  end

  --- Keeps how the conversation is now.
  function keep(self): (true) | (nil, Failure)
    return self:writes(function(row: Sessions.Served): (Sessions.Served) | (nil, Failure)
      local done, why = Sessions.serve(self.options.db, row)
      if done == nil then return nil, why end
      return row
    end)
  end

  --- Returns an answer with the words that the agent said so far to the last text. Those of a module are in the log: the transcript
  --- of an API lacks a text that the model never got, and ends with the answer to the one before.
  function said_last(self): Service.Log
    local answer = Service.log()
    if not self:is_here() then
      local loaded, _ = Sessions.load(self.options.db, self.id)
      if loaded ~= nil then answer:append(last_answer(loaded.messages)) end
      return answer
    end
    local words: mut {string} = {}
    local _, _ = Sessions.log_back(self.options.db, self.id, function(bytes: string): boolean
      -- Each piece of this log is a line.
      local line = assert(Json.decode_object(bytes))
      if line["kind"] == "reply" then
        local said = Json.string_of(line["text"]) or ""
        words[#words + 1] = said
      end
      return line["kind"] ~= "ask"
    end)
    for i = #words, 1, -1 do
      answer:append(words[i]!)
    end
    return answer
  end

  --- Reads the state of the conversation from the database, for the first program that asks for it.
  function recall(self)
    local kept = self.kept
    if self.recalled or kept == nil then return end
    self.recalled = true
    local answer = self:said_last()
    self.last[self.by] = answer
    if kept.open then
      self.current = answer
    else
      answer:finish(if self.ending ~= nil then Failure.new(self.ending!) else nil end)
    end
    for _, one in ipairs(kept.asked) do
      local asked: Asked = { text = one.text, by = one.by, answer = Service.log(), sent = true, recalled = true, dropped = nil }
      self.asked[#self.asked + 1] = asked
      self.last[asked.by] = asked.answer
    end
    for _, question in ipairs(kept.questions) do
      self:asks(question)
    end
    self:changed()
  end

  --- The directory of the conversation at its service.
  function there(self, kept: Sessions.Served): (string) | (nil, Failure)
    local directory, why = self.options.service(kept.service)
    if directory == nil then return nil, why end
    return directory .. "/" .. kept.talk
  end

  --- Begins the conversation at the service that the settings name.
  function begin(self): (Sessions.Served) | (nil, Failure)
    local model = self.settings["model"]
    if model == nil then
      return nil, Failure.new("nobody answers yet: write `model NAME` to ctl, such as `model opus` or `model claude/opus`")
    end
    local module = self:module_of(model)
    if module ~= nil then
      for name, value in pairs(self.settings) do
        local fits, unfit = self:fits(module, name, value)
        if fits == nil then return nil, unfit end
      end
      return self:start(model, module, "")
    end
    local service, its_model = parts_of(model)
    local directory, unknown = self.options.service(service)
    if directory == nil then return nil, unknown end
    local ctl, unread = Fs.read(directory .. "/clone")
    if ctl == nil then return nil, Failure.within(unread, "the agent service " .. service) end
    local talk = ctl:match("^(%S+)\n")
    if talk == nil then
      return nil, Failure.new("the agent service " .. service .. " gave the new conversation no id")
    end
    -- A conversation that did not begin here must not stay there.
    local begun = false
    local _ <close> = Defer.new(function()
      if not begun then local _, _ = sys.rmdir(directory .. "/" .. talk) end
    end)
    local lines: mut {string} = {}
    for name, value in pairs(self.settings) do
      if name ~= "model" then lines[#lines + 1] = name .. " " .. value .. "\n" end
    end
    if its_model ~= "" then lines[#lines + 1] = "model " .. its_model .. "\n" end
    if #lines > 0 then
      local set, unset = Fs.write(directory .. "/" .. talk .. "/ctl", table.concat(lines))
      if set == nil then return nil, unset end
    end
    local made, why = self:start(model, service, talk)
    if made == nil then return nil, why end
    begun = true
    return made
  end

  --- Keeps the new conversation in the database. `talk` is its id at `service`, or "" if `service` is a module of this program.
  function start(self, model: string, service: string, talk: string): (Sessions.Served) | (nil, Failure)
    local made: Sessions.Served = { id = self.id, service = service, talk = talk, read = 0, settled = 0, open = false, asked = {}, questions = {}, ending = nil, archived = false, settings = {}, machine = false, memory = "", used = self.used, by = self.by }
    local db = self.options.db
    local started, why = db:transact(function(): (true) | (nil, Failure)
      local id, unmade = Sessions.start(db, self.settings["dir"] or self.options.cwd, model, Clock.now_ns() // Clock.seconds(1), self.id)
      if id == nil then return nil, unmade end
      for name, bytes in pairs(self.drafts) do
        local put, unput = Sessions.write_file(db, self.id, name, bytes)
        if put == nil then return nil, unput end
      end
      self.kept = made
      return self:keep()
    end)
    if not started then
      -- The end of the transaction itself can have failed, after `keep`.
      self.kept = nil
      return nil, why
    end
    self.drafts = {}
    return made
  end

  --- Returns the bytes of the file `name`, or false if there is none. A file that only the service has is then kept
  --- here too.
  function read_file(self, name: string): (string | false) | (nil, Failure)
    local kept = self.kept
    if kept == nil then
      local draft = self.drafts[name]
      if draft == nil then return false end
      return draft
    end
    local db = self.options.db
    local mine, unread = Sessions.read_file(db, self.id, name)
    if mine == nil then return nil, unread end
    if mine ~= false or kept.talk == "" then return mine end
    local there, unknown = self:there(kept)
    if there == nil then return nil, unknown end
    local theirs, why = Fs.read(there .. "/files/" .. name)
    if theirs == nil then
      if why.errno == sys.ENOENT then return false end
      return nil, why
    end
    if self.deleted then return false end
    -- A program can have written the file meanwhile.
    local newer, newer_unread = Sessions.read_file(db, self.id, name)
    if newer == nil then return nil, newer_unread end
    if newer ~= false then return newer end
    local put, unput = Sessions.write_file(db, self.id, name, theirs)
    if put == nil then return nil, unput end
    self:touch("files/" .. name)
    return theirs
  end

  --- Keeps `bytes` as the file `name`. Before the first text, only this program has it.
  function write_file(self, name: string, bytes: string): (true) | (nil, Failure)
    if self.deleted then return nil, Failure.new(DELETED) end
    if self.kept == nil then
      self.drafts[name] = bytes
    else
      local written, why = Sessions.write_file(self.options.db, self.id, name, bytes)
      if written == nil then return nil, why end
    end
    self:touch("files/" .. name)
    return true
  end

  --- Copies the images that `contents` link from the service, because the service can lose the conversation. Fails only if
  --- the task is cancelled. A file that cannot be read now is copied once the log of the service is open again.
  function take_files(self, contents: {Json.Value}): (true) | (nil, Failure)
    local names: mut {string} = {}
    local function walk(content?: Json.Value)
      if content is string then
        for _, name in ipairs(Linked.names(content)) do
          names[#names + 1] = name
        end
        return
      end
      for _, value in ipairs(Json.array_of(content) or {}) do
        local block = Json.object_of(value) or {}
        walk(block["text"])
        walk(block["content"])
      end
    end
    for _, content in ipairs(contents) do
      walk(content)
    end
    if #names == 0 then return true end
    local listed, unlisted = Sessions.files(self.options.db, self.id)
    if listed == nil then return nil, unlisted end
    local known: mut {string: boolean} = {}
    for _, name in ipairs(listed) do
      known[name] = true
    end
    for _, name in ipairs(names) do
      if known[name] == nil then
        known[name] = true
        local got, why = self:read_file(name)
        if got == nil and (why.kind == "cancelled" or why.errno == sys.EINTR) then
          return nil, Failure.cancelled()
        end
      end
    end
    return true
  end

  --- Copies the images that the transcript links and that are not here ([`Talk.take_files`]).
  function take_missing(self): (true) | (nil, Failure)
    local kept, why = Sessions.since(self.options.db, self.id, 0)
    if kept == nil then return nil, why end
    local contents: mut {Json.Value} = {}
    for _, one in ipairs(kept) do
      local content = (Json.object_of(one.message) or {})["content"]
      if content ~= nil then contents[#contents + 1] = content end
    end
    return self:take_files(contents)
  end

  --- Gives the service, whose folder of the conversation is `there`, the images that `text` links.
  function give_files(self, there: string, text: string): (true) | (nil, Failure)
    for _, name in ipairs(Linked.names(text)) do
      local bytes, unread = Sessions.read_file(self.options.db, self.id, name)
      if bytes == nil then return nil, unread end
      if bytes ~= false then
        local given, ungiven = Fs.write(there .. "/files/" .. name, bytes)
        if given == nil then return nil, ungiven end
      end
    end
    return true
  end

  --- Sends a text to the service, and has a task follow its log.
  function send(self, asked: Asked): (true) | (nil, Failure)
    local kept = self.kept
    if kept == nil then
      local begun, why = self:begin()
      if begun == nil then return nil, why end
      kept = begun
    end
    if kept.talk == "" then return self:queue(asked) end
    local there, unknown = self:there(kept)
    if there == nil then return nil, unknown end
    local given, ungiven = self:give_files(there, asked.text)
    if given == nil then return nil, ungiven end
    if has_machine(self.settings["tools"]) then
      local opened, unopened = self:open_tools()
      if opened == nil then return nil, unopened end
    end
    -- Before the text goes: if this program ends now, the next one looks for the answer.
    asked.sent = true
    self:put_away(false)
    local noted, unnoted = self:keep()
    if noted == nil then return nil, unnoted end
    local sent, unsent = Fs.write(there .. (if asked.by == "" then "/cons" else "/as/" .. asked.by end), asked.text)
    if sent == nil then return nil, unsent end
    self:follow()
    return true
  end

  --- Has the service answer the text `text` of `by`. When it returns, the service has the text.
  function ask(self, text: string, by: string): (Service.Log) | (nil, Failure)
    if self.closed then
      return nil, Failure.new(if self.deleted then DELETED else "the conversations are closed" end)
    end
    self:recall()
    self.recalled, self.used = true, Clock.now_ns()
    -- As the service's log will have it.
    local asked: Asked = { text = String.as_utf8(text), by = by, answer = Service.log(), sent = false, recalled = false, dropped = nil }
    self.last[by] = asked.answer
    self.asked[#self.asked + 1] = asked
    self:changed()
    local failed: Failure? = nil
    local sending = self:spawn(function()
      local turn, why = self.turn:acquire()
      if turn ~= nil then
        -- Shielded: a text that is half sent when this program ends is neither the service's nor failed.
        Poll.shielded(function()
          local _, unsent = self:send(asked)
          why = unsent
        end)
        self.turn:release()
      end
      if why == nil then return end
      local words = if self.deleted then DELETED else tostring(why) end
      for i, one in ipairs(self.asked) do
        if one == asked then
          table.remove(self.asked, i)
          break
        end
      end
      self.ending = words
      if self.kept ~= nil then local _, _ = self:keep() end
      failed = Failure.new(words)
      asked.answer:finish(failed)
      self:changed()
    end)
    local joined, cancelled = sending:join()
    if joined == nil then return nil, cancelled end
    local trouble = failed
    if trouble ~= nil then return nil, trouble end
    return asked.answer
  end

  --- Ends the first `count` texts that wait: the service has dropped them.
  function drop(self, count: integer, why?: Failure)
    for _ = 1, count do
      local one = table.remove(self.asked, 1)
      if one ~= nil then one.answer:finish(why) end
    end
  end

  --- Puts the words so far with the blocks of the agent's message.
  function settle(self)
    local words = table.concat(self.words)
    self.words = {}
    if words ~= "" then self.blocks[#self.blocks + 1] = { type = "text", text = words } end
  end

  --- Adds whole lines to the log, before they are taken. The readers of `event` do not wait for the rest of the answer.
  function log(self, lines: string): (true) | (nil, Failure)
    local added, why = Sessions.log(self.options.db, self.id, self.logged, lines)
    if added == nil then return nil, why end
    self.logged = self.logged + #lines
    self.grown:notify_all()
    return true
  end

  --- Returns at most `count` bytes of the log from the offset `at`, "" at the end.
  function part(self, at: integer, count: integer): (string) | (nil, Failure)
    if at >= self.logged then return "" end
    return Sessions.log_part(self.options.db, self.id, at, count)
  end

  --- Returns the first text, or nil before there is one.
  function first(self): AgentService.First?
    local first = self.first_text or AgentService.first(function(at: integer, count: integer): (string) | (nil, Failure)
      return self:part(at, count)
    end)
    self.first_text = first
    return first
  end

  --- Returns what a program that opens `event` now knows.
  function seen(self): Seen
    return { logged = self.logged, touches = self.touches }
  end

  --- Waits for a change that is not in `seen`, also by what other programs send to the service, and returns the line of
  --- `event` for it. Returns "" once the conversation is deleted.
  function next_change(self, seen: Seen): (string) | (nil, Failure)
    self:recall()
    self.readers = self.readers + 1
    local _ <close> = Defer.new(function() self.readers = self.readers - 1 end)
    while true do
      if self.logged > seen.logged then
        seen.logged = self.logged
        return assert(Json.encode({ file = "log", size = self.logged })) .. "\n"
      end
      if self.deleted then return "" end
      -- The first change that the reader does not know.
      local first: string? = nil
      for name, number in pairs(self.touched) do
        if number > seen.touches and (first == nil or number < self.touched[first]!) then
          first = name
        end
      end
      if first ~= nil then
        seen.touches = self.touched[first]!
        return assert(Json.encode({ file = first })) .. "\n"
      end
      if self.kept ~= nil then self:follow() end
      local woken, why = self.grown:wait()
      if woken == nil then return nil, why end
    end
  end

  --- Keeps the agent's message so far, then `message`, and how far the log was read, all or nothing. `line` is one that no
  --- service wrote, and goes at the end of the log.
  function commit(self, at: integer, message?: Json.Value, output?: Sessions.Output, line?: string): (true) | (nil, Failure)
    self:settle()
    local new: mut {Json.Value} = { Json.array(self.blocks) }
    if message ~= nil then
      local list = Json.array({ message })
      new[#new + 1] = list
    end
    local taken, untaken = self:take_files(new)
    if taken == nil then return nil, untaken end
    local last = if line ~= nil then line .. "\n" else "" end
    local blocks = self.blocks
    local db = self.options.db
    local done, undone = self:writes(function(now: Sessions.Served): (Sessions.Served) | (nil, Failure)
      local row: Sessions.Served = { ...now, read = self.at, settled = self.taken + #last }
      local model = row.settings["model"] or row.service
      local kept, why = db:transact(function(): (true) | (nil, Failure)
        if #blocks > 0 then
          local added, unadded = Sessions.add(db, self.id, { role = "assistant", content = Json.array(blocks) }, model, self.began or at)
          if added == nil then return nil, unadded end
        end
        if message ~= nil then
          local added, unadded = Sessions.add(db, self.id, message, model, at)
          if added == nil then return nil, unadded end
        end
        local known = false
        -- The tools of this machine store the whole of an output that they cut.
        if output ~= nil then
          local found, unread = Sessions.points(db, self.id, output.text)
          if found == nil then return nil, unread end
          known = found
        end
        if output ~= nil and not known then
          local stored, unstored = Sessions.output(db, self.id, output)
          if stored == nil then return nil, unstored end
        end
        if last ~= "" then
          local added, unadded = Sessions.log(db, self.id, self.logged, last)
          if added == nil then return nil, unadded end
        end
        return Sessions.serve(db, row)
      end)
      if not kept then return nil, why end
      return row
    end)
    if done == nil then return nil, undone end
    self.logged, self.taken = self.logged + #last, self.taken + #last
    self.blocks, self.began = {}, nil
    if last ~= "" then self.grown:notify_all() end
    return true
  end

  --- `messages`, then the agent's message so far.
  function with_blocks(self, messages: {Sessions.Kept}): {Sessions.Kept}
    local all: mut {Sessions.Kept} = { table.unpack(messages) }
    local blocks: mut {Json.Value} = { table.unpack(self.blocks) }
    local words = table.concat(self.words)
    if words ~= "" then blocks[#blocks + 1] = { type = "text", text = words } end
    if #blocks == 0 then return all end
    local last: Sessions.Kept = { seq = #all + 1, message = { role = "assistant", content = Json.array(blocks) }, at = self.began or Clock.now_ns() }
    all[#all + 1] = last
    return all
  end

  --- The call `id` of the agent's messages, for what it gave.
  function called(self, id: string): Sessions.Part?
    local kept, _ = Sessions.since(self.options.db, self.id, 0)
    for _, message in ipairs(Sessions.messages(messages_of(self:with_blocks(kept or {})))) do
      for _, part in ipairs(message.parts) do
        if part.kind == "tool_use" and part.call == id then return part end
      end
    end
    return nil
  end

  --- Takes a line of the log, which ends at `self.at`.
  function take(self, text: string): (true) | (nil, Failure)
    local line, _ = Json.decode_object(text, { null_value = Json.null })
    -- The service closes with a newline what it wrote in part before it ended.
    if line == nil then return true end
    local kind, words = Json.string_of(line["kind"]) or "", Json.string_of(line["text"]) or ""
    local said, _ = Time.parse_rfc3339(Json.string_of(line["at"]) or "")
    local at = said or Clock.now_ns()
    local id = Json.string_of(line["id"]) or ""
    local input: Json.Value = Json.null
    if line["input"] ~= nil then input = line["input"]! end
    if (kind == "reply" or kind == "call") and self.began == nil then self.began = at end
    local by = Json.string_of(line["by"]) or ""
    if kind == "ask" then self.by = by end
    if kind == "ask" and self:is_here() then
      return self:commit(at, { role = "user", content = words })
    elseif kind == "ask" then
      local before = self.current
      local found: integer? = nil
      if before ~= nil then before:finish() end
      for i, one in ipairs(self.asked) do
        if one.sent and one.text == words and one.by == by then
          found = i
          break
        end
      end
      if found ~= nil then
        -- The service answers in order, so it dropped the texts before this one.
        self:drop(found - 1, Failure.new("the agent service did not get the text"))
        self.current = table.remove(self.asked, 1)!.answer
      else
        -- Another program sent it.
        self.used = math.max(self.used, at)
        local answer = Service.log()
        self.current = answer
        if not self:awaits(by) then self.last[by] = answer end
      end
      return self:commit(at, { role = "user", content = words })
    elseif kind == "reply" then
      self.words[#self.words + 1] = words
      local current = self.current
      if current ~= nil then current:append(words) end
    elseif kind == "call" then
      self:settle()
      local block: Json.Value = { type = "tool_use", id = id, name = Json.string_of(line["name"]) or "", input = input }
      self.blocks[#self.blocks + 1] = block
    elseif kind == "question" then
      self:asks({ id = id, name = Json.string_of(line["name"]) or "", input = input })
      return self:commit(at)
    elseif kind == "decision" then
      self:answered(id)
      return self:commit(at)
    elseif kind == "result" then
      self:answered(id)
      local is_error = line["is_error"] == true
      local call = self:called(id)
      return self:commit(at, { role = "user", content = Json.array({ { type = "tool_result", tool_use_id = id, content = words, is_error = is_error } }) },
        { tool = if call ~= nil then call.name or "" else "" end, input = if call ~= nil then call.input or "{}" else "{}" end, text = words, is_error = is_error,
          call = id })
    elseif kind == "end" then
      local why = Json.string_of(line["why"])
      local current = self.current
      self.current = nil
      self:asks_no_more()
      local failure = if why ~= nil then Failure.new(why) else nil end
      self.ending = why
      if current ~= nil then current:finish(failure) end
      self:rest_tools()
      -- The commit can wait for an image, or fail.
      self:changed()
      return self:commit(at)
    elseif kind ~= "" then
      self:settle()
      local block = copy(line)
      block["type"] = kind
      self.blocks[#self.blocks + 1] = block
    end
    return true
  end

  --- Opens the file `mcp` at the service if it is not open, and has a task answer the agent's calls there.
  function open_tools(self): (true) | (nil, Failure)
    -- One at a time: a second open would take the file from the first.
    local held, unheld = self.opening:acquire()
    if held == nil then return nil, unheld end
    local _released <close> = Defer.new(function() self.opening:release() end)
    if self.tools ~= nil then return true end
    local there, unknown = self:there(self.kept!)
    if there == nil then return nil, unknown end
    local fd, why = sys.open(there .. "/mcp", sys.O_RDWR)
    if fd == nil then return nil, Failure.new("the tools of this machine: " .. why) end
    if self.closed then
      local _, _ = sys.close(fd)
      return nil, Failure.cancelled()
    end
    self.tools = fd
    self.server = self:spawn(function() self:serve_tools(fd) end)
    return true
  end

  --- Gives the calls at `fd`, the file `mcp`, to the loop, until the service or the conversation is gone or another program has
  --- the file.
  function serve_tools(self, fd: integer)
    local link = Loop.link(fd)
    while true do
      local line = link.receive()
      if line == nil then break end
      local held, _ = self:loop()
      -- Without a loop, the service is told that the tools are gone.
      if held == nil then break end
      local message, _ = Json.decode_object(line)
      if message ~= nil and message["id"] ~= nil then
        held.calls[tostring(message["id"])] = true
      elseif message ~= nil and message["method"] == "notifications/cancelled" then
        held.calls[tostring((Json.object_of(message["params"]) or {})["requestId"])] = nil
      end
      held.link.send(assert(Json.encode({ mcp = line })))
    end
    local cancelled = Clock.sleep(0) == nil
    local held = self.held
    -- Also if this task is cancelled.
    if held ~= nil then
      Poll.shielded(function() held.link.send(assert(Json.encode({ mcp_end = true }))) end)
    end
    if self.tools == fd then self.tools = nil end
    local _, _ = sys.close(fd)
    if not cancelled then self:reopen_tools() end
  end

  --- Opens the file `mcp` once the service is there again, while an answer that can have the tools is still to come.
  function reopen_tools(self)
    while self.tools == nil and self:owed() and self.kept!.machine do
      local opened, _ = self:open_tools()
      if opened ~= nil then
        -- The answer can have ended meanwhile.
        self:rest_tools()
        return
      end
      if self:reached() then
        local there, _ = self:there(self.kept!)
        -- The service has no such file, or the conversation no more.
        if there == nil or Fs.stat(there .. "/mcp") == nil then return end
      end
      if Clock.sleep(AGAIN) == nil then return end
    end
  end

  --- Closes the file `mcp`, and ends the loop that this program started, if the agent has no use for them any more.
  function rest_tools(self)
    local function needed(): boolean
      return self.closed or self:owed() or (has_machine(self.settings["tools"]) and not self.archived)
    end
    local runs = self.held
    if runs ~= nil and not self:owed() then
      -- No answer waits for a call any more. A loop that ends late must not close the file, which the next answer uses.
      for id in pairs(runs.calls) do
        runs.calls[id] = nil
      end
      if runs.started then self:drop_loop() end
    end
    if self.tools == nil or needed() then return end
    self:spawn(function()
      local held, _ = self.opening:acquire()
      if held == nil then return end
      local _released <close> = Defer.new(function() self.opening:release() end)
      local server = self.server
      if server == nil or self.tools == nil or needed() then return end
      server:cancel()
      local joined, _ = server:join()
      if joined ~= nil then self:close_tools() end
    end)
  end

  --- Closes the file `mcp` if the task that was to serve it did not begin.
  function close_tools(self)
    local fd = self.tools
    self.tools = nil
    if fd ~= nil then local _, _ = sys.close(fd) end
  end

  --- Takes the loop from the program that has it.
  function drop_loop(self)
    local held = self.held
    self.held = nil
    if held == nil then return end
    held.close()
    self:changed()
  end

  --- Returns the loop. Starts one if no program has it. `stopped` is asked while that one comes.
  function loop(self, stopped?: function(): boolean): (Held) | (nil, Failure)
    local locked, cancelled = self.starting:acquire()
    if locked == nil then return nil, cancelled end
    local _released <close> = Defer.new(function() self.starting:release() end)
    if self.held ~= nil then return self.held! end
    if self.closed then return nil, Failure.cancelled() end
    local options = self.options
    local starts = options.loop
    if starts == nil then
      local there: Channel.Queue<string> = Channel.new()
      local back: Channel.Queue<string> = Channel.new()
      self:spawn(function()
        Loop.serve(ends_of(there, back), { id = self.id, db = options.db, cwd = options.cwd, tools = options.tools, worker = options.worker })
        back:close()
      end)
      return self:holds(ends_of(back, there), function() there:close() end, true)
    end
    -- After a stop, the program of before can still come.
    local coming: Coming = self.coming or { over = false, why = nil }
    if self.coming == nil then
      self.coming = coming
      self:spawn(function()
        local ran, failed = starts(self.id)
        if ran == nil then coming.why = failed end
        coming.over = true
        if self.coming == coming then self.coming = nil end
        self.came:notify_all()
      end)
    end
    while self.held == nil and not coming.over do
      local woken, unwoken = self.came:wait(if stopped ~= nil then LOOKS else nil end)
      if woken == nil and unwoken.kind ~= "timeout" then return nil, unwoken end
      if stopped ~= nil and stopped() then return nil, Failure.new(STOPPED) end
    end
    if self.held ~= nil then return self.held! end
    local why = coming.why
    return nil, Failure.new("the program of the agent ended" .. (if why ~= nil then ": " .. tostring(why) else "" end))
  end

  --- Has the program at `link` run the loop. `close` ends the link.
  function holds(self, link: Loop.Link, close: function(), started: boolean): Held
    local held: Held = { link = link, close = close, started = started, calls = {}, client = ToolsClient.new(function(line: string)
      link.send(assert(Json.encode({ mcp = line })))
    end) }
    self.held, self.coming = held, nil
    self:changed()
    self.came:notify_all()
    self:spawn(function()
      while true do
        local text = link.receive()
        if text == nil then break end
        -- What is no message ends the loop.
        local message, _ = Json.decode_object(text, { null_value = Json.null })
        if message == nil then break end
        self:hears(held, message)
      end
      held.client:close()
      if self.held == held then
        self.held = nil
        self:changed()
      end
      -- The calls that it was at have no answer. The service is told so by the end of the file.
      local server = self.server
      if next(held.calls) ~= nil and server ~= nil then
        server:cancel()
        local _, _ = server:join()
        self:reopen_tools()
      end
    end)
    return held
  end

  --- Opens the file `loop` for a program. One that has it already keeps it.
  function open_loop(self, how: Directory.How): (Directory.Open) | (nil, Failure)
    if not (how.reads and how.writes) then
      return nil, Failure.new("loop is for a program that runs the agent, which opens it to read and to write")
    elseif self.held ~= nil then
      return nil, Failure.new("another program has the loop of this conversation")
    elseif self.closed then
      return nil, Failure.new("the conversations are closed")
    end
    local there: Channel.Queue<string> = Channel.new()
    local back: Channel.Queue<string> = Channel.new()
    local held = self:holds(ends_of(back, there), function() there:close() end, false)
    local unread, from = "", 1
    local splits = Loop.splitter()
    return {
      read = function(_: integer, count: integer): (string) | (nil, Failure)
        if from > #unread then
          local text, why = there:receive()
          if text == nil then return nil, why end
          if text == false then return "" end
          unread, from = text .. "\n", 1
        end
        local part = unread:sub(from, from + count - 1)
        from = from + #part
        return part
      end,
      write = function(data: string): (true) | (nil, Failure)
        if self.held ~= held then
          return nil, Failure.new("this conversation needs the loop no more")
        end
        for _, line in ipairs(splits(data)) do
          local sent, why = back:send(line)
          if sent == nil then return nil, why end
        end
        return true
      end,
      close = function(_: boolean): true
        back:close()
        return true
      end,
    }
  end

  --- Takes a message of the loop.
  function hears(self, held: Held, message: {string: Json.Value})
    local line = Json.string_of(message["mcp"])
    if line ~= nil and self:is_here() then
      held.client:hears(line)
    elseif line ~= nil then
      held.calls[tostring(message["id"])] = nil
      local fd = self.tools
      if fd ~= nil then Loop.link(fd).send(line) end
    elseif message["leaves"] == true then
      held.started = true
      self:rest_tools()
    end
  end

  --- Whether a module of this program answers it, and no agent service.
  function is_here(self): boolean
    return self.kept ~= nil and self.kept!.talk == ""
  end

  --- Whether the API of a model answers it. That module puts the messages in the database itself.
  function is_api(self): boolean
    return self:is_here() and self.kept!.service == ""
  end

  --- Returns the name of the module of this program that answers for `model`, or nil if an agent service does.
  function module_of(self, model: string): string?
    if ApiAnswers.model(model) ~= nil then return "" end
    local name, _ = parts_of(model)
    return if name ~= "" and self.runners[name] ~= nil then name else nil end
  end

  --- Whether the service itself is there, and not only the directory where it is mounted at other times.
  function reached(self): boolean
    local directory, _ = self.options.service(self.kept!.service)
    return directory ~= nil and Fs.stat(directory .. "/clone") ~= nil
  end

  --- Whether an answer is still to come.
  function owed(self): boolean
    return self.current ~= nil or #self.asked > 0
  end

  --- Whether a text of `by` waits for its turn.
  function awaits(self, by: string): boolean
    for _, one in ipairs(self.asked) do
      if one.by == by then return true end
    end
    return false
  end

  --- Takes the whole lines of `text`, which is in the log already, and returns what is after them.
  function take_all(self, text: string): (string) | (nil, Failure)
    local from = 1
    while true do
      local ends = text:find("\n", from, true)
      if ends == nil then return text:sub(from) end
      local size = ends - from + 1
      self.at, self.taken = self.at + size, self.taken + size
      local taken, untaken = self:take(text:sub(from, ends - 1))
      if taken == nil then return nil, untaken end
      from = ends + 1
    end
  end

  --- Takes the lines that the log has and the messages do not, as after this program was killed.
  function catch_up(self): (true) | (nil, Failure)
    local rest = ""
    while self.taken + #rest < self.logged do
      local more, unread = self:part(self.taken + #rest, 65536)
      if more == nil then return nil, unread end
      local after, untaken = self:take_all(rest .. more)
      if after == nil then return nil, untaken end
      rest = after
    end
    return true
  end

  --- Reads the log until the service is gone, no text waits for its answer and nobody reads `event`. Returns nil and why if
  --- an answer cannot come any more.
  function read_log(self): (true) | (nil, Failure)
    local caught, uncaught = self:catch_up()
    if caught == nil then return nil, uncaught end
    while true do
      local there, _ = self:there(self.kept!)
      local event, trouble, errno: integer?, string?, integer? = nil, nil, 0
      -- `event` first: it then tells of all that comes after the log was read.
      if there ~= nil then event, trouble, errno = sys.open(there .. "/event", sys.O_RDONLY) end
      if event ~= nil then
        local _ <close> = Defer.new(function() local _, _ = sys.close(event) end)
        local log, unopened, log_errno = sys.open(there! .. "/log", sys.O_RDONLY)
        trouble, errno = unopened, log_errno
        if log ~= nil then
          local _ <close> = Defer.new(function() local _, _ = sys.close(log) end)
          local copied, uncopied = self:take_missing()
          if copied == nil then return nil, uncopied end
          -- What was read after the last whole line.
          local rest = ""
          while true do
            local more, unread, read_errno = sys.pread(log, 65536, self.at + #rest)
            if more == "" then
              local grown, unheard, event_errno = sys.read(event, 4096)
              if grown == "" then
                return nil, Failure.new("the agent service deleted the conversation")
              end
              if grown ~= nil then continue end
              more, unread, read_errno = nil, unheard, event_errno
            end
            if more == nil then
              trouble, errno = unread, read_errno
              break
            end
            local text = rest .. more
            local lines = text:match("^.*\n")
            if lines ~= nil then
              local logged, unlogged = self:log(lines)
              if logged == nil then return nil, unlogged end
            end
            local after, untaken = self:take_all(text)
            if after == nil then return nil, untaken end
            rest = after
          end
        end
      end
      if errno == sys.EINTR then return nil, Failure.cancelled() end
      if not self:owed() and self.readers == 0 then return true end
      -- With an errno of a file, the service answered: it has the conversation no more. With none, or with one of a lost
      -- connection, it is not there now.
      if errno ~= 0 and errno ~= sys.ECONNREFUSED and errno ~= sys.ECONNRESET and self:reached() then
        -- In words alone: with its errno, a reader of cons would lose what it is about.
        return nil, Failure.new(("the conversation at %s: %s"):format(self.kept!.service, trouble!))
      end
      local slept, cancelled = Clock.sleep(AGAIN)
      if slept == nil then return nil, cancelled end
    end
  end

  --- Has the module answer `asked` once its turn comes.
  function queue(self, asked: Asked): (true) | (nil, Failure)
    asked.sent = true
    self:put_away(false)
    local noted, unnoted = self:keep()
    if noted == nil then return nil, unnoted end
    if self.answering then return true end
    self.answering = true
    self:spawn(function()
      do
        -- Before the loop ends: a text that comes then begins another task.
        local _ <close> = Defer.new(function() self.answering = false end)
        while not self.closed and #self.asked > 0 and self.asked[1]!.sent do
          self:answer()
        end
      end
      self:rest_tools()
    end)
    return true
  end

  --- Adds a line to the log of a module's answer, and returns it. Keeps how the conversation is in the same step, where an answer
  --- begins or ends.
  function put_line(self, kind: string, fields: {{Json.Value}}): (string) | (nil, Failure)
    local line = ""
    local put, unput = self:writes(function(row: Sessions.Served): (Sessions.Served) | (nil, Failure)
      local turn = if kind == "ask" then self.turns + 1 else self.turns end
      local text, unsaid = AgentService.line(self.lines + 1, turn, kind, fields)
      if text == nil then return nil, unsaid end
      local db = self.options.db
      local done, undone = db:transact(function(): (true) | (nil, Failure)
        local added, why = Sessions.log(db, self.id, self.logged, text)
        if added == nil then return nil, why end
        -- The other lines change nothing of it.
        if kind ~= "ask" and kind ~= "end" then return true end
        return Sessions.serve(db, row)
      end)
      if not done then return nil, undone end
      self.lines, self.turns, self.logged = self.lines + 1, turn, self.logged + #text
      self.grown:notify_all()
      line = text
      return if kind == "ask" or kind == "end" then row else self.kept! end
    end)
    if put == nil then return nil, unput end
    return line
  end

  --- Adds a line to the log of a module's answer. Unless the module has put the messages in the database itself, they get what the
  --- line says.
  function put(self, kind: string, fields: {{Json.Value}}): (true) | (nil, Failure)
    if self:is_api() then
      local line, why = self:put_line(kind, fields)
      if line == nil then return nil, why end
      return true
    end
    local trouble: Failure? = nil
    -- Shielded: `stop` must not come between the line and the message.
    Poll.shielded(function()
      local held, unheld = self.putting:acquire()
      if held == nil then
        trouble = unheld
        return
      end
      local _released <close> = Defer.new(function() self.putting:release() end)
      local line, unput = self:put_line(kind, fields)
      if line == nil then
        trouble = unput
        return
      end
      local _, untaken = self:take_all(line)
      trouble = untaken
    end)
    local why = trouble
    if why ~= nil then return nil, why end
    return true
  end

  --- Keeps `memory` for the next turn, unless the conversation was cleared after `cleared` times.
  function remember(self, memory: string, cleared: integer): (true) | (nil, Failure)
    return self:writes(function(row: Sessions.Served): (Sessions.Served) | (nil, Failure)
      if cleared ~= self.cleared then return self.kept! end
      local new: Sessions.Served = { ...row, memory = memory }
      local done, why = Sessions.serve(self.options.db, new)
      if done == nil then return nil, why end
      return new
    end)
  end

  --- Has the agent forget the conversation.
  function forget(self): (true) | (nil, Failure)
    self.cleared = self.cleared + 1
    local forgot, why = self:remember("", self.cleared)
    if forgot == nil then return nil, why end
    return self:clear_module()
  end

  --- Has the module forget what it keeps of the conversation elsewhere.
  function clear_module(self): (true) | (nil, Failure)
    local runner = self.runners[self.kept!.service]
    local clear = if runner ~= nil then runner.clear else nil end
    if clear == nil then return true end
    return clear(self.id)
  end

  --- Begins the answer to the first text that waits.
  function begin_answer(self): (true) | (nil, Failure)
    local one = table.remove(self.asked, 1)!
    self.current, self.by = one.answer, one.by
    return self:put("ask", AgentService.ask_fields(one.text, one.by))
  end

  --- Ends the answer of a module. `why` is nil if the agent ended it.
  function end_answer(self, why?: string): (true) | (nil, Failure)
    local current = self.current
    self.current = nil
    if self:is_api() then self:stored() end
    if current ~= nil then current:finish(if why ~= nil then Failure.new(why) else nil end) end
    -- Also if the line cannot be written: the answer is over.
    self.ending = why
    return self:put("end", if why ~= nil then { { "why", String.as_utf8(why) } } else {} end)
  end

  --- Takes away the words that the database has a message for.
  function stored(self)
    self.words, self.began = {}, nil
  end

  --- Takes the session from other programs ([`Files.Options.hold`]), and returns what gives it back.
  function take_session(self): (function()) | (nil, Failure)
    local hold = self.options.hold
    if hold == nil then return function() end end
    return hold(self.id)
  end

  --- Has the module answer the first text that waits, unless it was stopped.
  function answer(self)
    local one = self.asked[1]!
    self.halted = one.dropped
    local free, taken = self:take_session()
    local _frees <close> = Defer.new(function()
      if free ~= nil then free() end
    end)
    local begun, unbegun = self:begin_answer()
    local why: string? = if begun == nil then tostring(unbegun) else self.halted end
    if free == nil then why = why or tostring(taken) end
    -- The next start of this program ends the answer in the log.
    if self.closed then return end
    local runner = self.runners[self.kept!.service]
    if runner == nil then
      why = why or ("this program does not run the agent " .. self.kept!.service)
    end
    if why == nil and runner ~= nil then
      local settings = copy(runner.settings or {})
      for name, value in pairs(self.settings) do
        settings[name] = value
      end
      if not self:is_api() then
        local _, its_model = parts_of(settings["model"] or "")
        settings["model"] = its_model
      end
      local turn = self:turn_of(one.text, settings)
      local task = self:spawn(function()
        local ran, raised = pcall(function()
          local done, failed = runner.answers(turn)
          if done == nil then why = tostring(failed) end
        end)
        if not ran then why = tostring(raised) end
      end)
      self.task = task
      -- [`Talk.close`] cancels that task too.
      Poll.shielded(function() local _, _ = task:join() end)
      self.task = nil
    end
    if self.clears then
      self.clears = false
      if free ~= nil then local _, _ = self:clear_module() end
    end
    if self.closed then return end
    -- The disk can be full. Then the log has no end of this answer, and those who read it from `cons` have one.
    local _, _ = self:end_answer(self.halted or why)
  end

  --- Returns the other program that has the loop, for a model with an API. Returns false if none has it and this program cannot
  --- start one: the tools in this program are those of `own`, with what [`Files.Options.api`] says of them.
  function window(self, stopped: function(): boolean): (Held | false) | (nil, Failure)
    if self.options.loop ~= nil then return self:loop(stopped) end
    local held = self.held
    if held == nil or held.started then return false end
    return held
  end

  --- As [`window`], once that program has said what tools it has.
  function ready(self, stopped: function(): boolean): (Held | false) | (nil, Failure)
    local tries = 0
    while true do
      tries = tries + 1
      local held, unready = self:window(stopped)
      if held == false then return false end
      if held == nil then return nil, unready end
      local found, unfound = held.client:start(stopped)
      if found ~= nil then return held end
      if unfound.kind ~= "timeout" and not held.client.closed then return nil, unfound end
      -- One that is gone or does not answer has the loop no more.
      if self.held == held then self:drop_loop() end
      if tries == 3 or stopped() then return nil, unfound end
    end
  end

  --- Returns true if the answer of a module must end.
  function is_stopped(self): boolean
    return self.halted ~= nil or self.closed
  end

  --- See [`Runner.Turn.machine`].
  function machine_tools(self): (Runner.Machine | false) | (nil, Failure)
    local function stopped(): boolean return self:is_stopped() end
    local held, unready = self:ready(stopped)
    if held == false then return false end
    if held == nil then return nil, unready end
    local out: mut {Tools.Tool} = {}
    for i, tool in ipairs(held.client.found or {}) do
      -- Another program can have the loop by the time of a call.
      out[i] = { ...tool, run = function(input: Tools.Object, context: Tools.Context): Tools.Result
        local now, lost = self:ready(context.stopped or stopped)
        if now == false then
          return { text = tool.name .. ": no window shows this conversation now, and its tools are gone", is_error = true }
        end
        if now == nil then
          return { text = tool.name .. ": " .. tostring(lost), is_error = true }
        end
        return now.client:call(tool.name, input, context)
      end }
    end
    return { tools = out, cwd = held.client.cwd, told = held.client.told }
  end

  --- Puts what the agent does in the log, and gives its words to those who read the answer.
  function says(self, kind: string, fields: {{Json.Value}}): (true) | (nil, Failure)
    -- For another module, [`Talk.take`] does so.
    local words = if kind == "reply" and self:is_api() then Json.string_of(fields[1]![2]) else nil end
    if words ~= nil then
      self.words[#self.words + 1] = words
      self.began = self.began or Clock.now_ns()
      local current = self.current
      if current ~= nil then current:append(words) end
    end
    local put, unput = self:put(kind, fields)
    if put == nil then
      self.halted = self.halted or tostring(unput)
      return nil, unput
    end
    return true
  end

  --- Begins the answers to the texts that came meanwhile, and returns them.
  function steers(self): {string}
    local out: mut {string} = {}
    self.steering = true
    local _ <close> = Defer.new(function() self.steering = false end)
    while self.halted == nil do
      local next_one = self.asked[1]
      -- One with an image waits: the model gets images only with a text of their own.
      if next_one == nil or not next_one.sent or next_one.dropped ~= nil or not next_one.text:find("%S") or #Linked.names(next_one.text) > 0 then
        break
      end
      local done, why = self:end_answer()
      if done ~= nil then done, why = self:begin_answer() end
      if done == nil then self.halted = tostring(why) end
      -- A stop can come while the lines are written.
      if self.halted == nil then out[#out + 1] = next_one.text end
    end
    return out
  end

  --- Ends the answer of a module, and has the texts that wait get none. With `clears`, the agent forgets the conversation.
  function halt(self, clears: boolean): (true) | (nil, Failure)
    for _, one in ipairs(self.asked) do
      one.dropped = one.dropped or STOPPED
    end
    local answers = self.current ~= nil or self.steering
    if answers then
      self.halted = self.halted or STOPPED
      local runner, task = self.runners[self.kept!.service], self.task
      if task ~= nil and runner ~= nil and runner.stops ~= true then task:cancel() end
    end
    if not clears then return true end
    -- The answer that runs can still add a message, and is cleared again at its end. This program can end before that.
    self.clears = answers
    return self:forget()
  end

  --- Makes the last answer again: [`Talk.take`] has added words to it that it had since [`Talk.recall`].
  function answer_again(self)
    local answer = self:said_last()
    if not self:awaits(self.by) then self.last[self.by] = answer end
    if self.current ~= nil then
      self.current = answer
    else
      answer:finish(if self.ending ~= nil then Failure.new(self.ending!) else nil end)
    end
  end

  --- Ends in the log what a module did not end, because this program stopped.
  function recover(self): (true) | (nil, Failure)
    local last, unread = Sessions.log_last(self.options.db, self.id)
    if last == nil then return nil, unread end
    if last ~= "" then
      -- Each piece of this log is a line.
      local line = assert(Json.decode_object(last))
      self.lines, self.turns = Json.integer_of(line["line"]) or 0, Json.integer_of(line["turn"]) or 0
      self.told = (self:status_text())
    end
    local untold = not self:is_api() and self.logged > self.taken
    if not self.kept!.open and #self.kept!.asked == 0 and not untold then return true end
    self:recall()
    if untold then
      local caught, uncaught = self:catch_up()
      if caught == nil then return nil, uncaught end
      self:answer_again()
    end
    if self.current ~= nil then
      local ended, why = self:end_answer(ENDED)
      if ended == nil then return nil, why end
    end
    while #self.asked > 0 do
      local begun, unbegun = self:begin_answer()
      if begun == nil then return nil, unbegun end
      local ended, why = self:end_answer(ENDED)
      if ended == nil then return nil, why end
    end
    return true
  end

  --- Has a task read the log.
  function follow(self)
    if self.following or self.closed or self:is_here() then return end
    self.following = true
    self:spawn(function()
      local done, why = self:read_log()
      self.following = false
      if done ~= nil or why.kind == "cancelled" or not self:owed() then return end
      local words = tostring(why)
      self.ending = words
      self:fail(words)
      self:rest_tools()
      self:changed()
      local now = Clock.now_ns()
      -- What the log has and a failure kept from the messages is not read again.
      self.at, self.taken = self.at + self.logged - self.taken, self.logged
      local _, _ = self:commit(now, nil, nil, assert(Json.encode({ at = Time.format_rfc3339(now), kind = "end", why = String.as_utf8(words) })))
    end)
  end

  --- Puts the conversation in the archive, or takes it out.
  function put_away(self, archived: boolean)
    if self.archived == archived then return end
    self.archived = archived
    self.changes:tell(self.id, if archived then "closed" else "open" end)
  end

  --- Has the service do the command `name` of `ctl`, or the deletion of the conversation if it is `delete`. What becomes of it is in the log.
  function command(self, name: string): (true) | (nil, Failure)
    self:recall()
    local turn, cancelled = self.turn:acquire()
    if turn == nil then return nil, cancelled end
    local _ <close> = Defer.new(function() self.turn:release() end)
    -- Another program can have deleted it meanwhile.
    if self.deleted then
      return nil, if name == "delete" then Failure.system(sys.ENOENT, self.id) else Failure.new(DELETED) end
    end
    local kept = self.kept
    if kept == nil then
      if name == "delete" then self:gone() end
      if name == "archive" then self:put_away(true) end
      return true
    end
    local here = kept.talk == ""
    local done, undone: true?, Failure? = true, nil
    -- The answer that runs has the session already.
    local free: (function())? = nil
    local _frees <close> = Defer.new(function()
      local frees = free
      if frees ~= nil then frees() end
    end)
    if here and not self.answering and (name == "clear" or name == "delete") then
      local mine, taken = self:take_session()
      if mine == nil then return nil, taken end
      free = mine
    end
    if here then
      if name == "stop" or name == "clear" then done, undone = self:halt(name == "clear") end
    else
      local there, why = self:there(kept)
      if there == nil then return nil, why end
      if name == "delete" then
        local _, words, errno = sys.rmdir(there)
        if errno ~= nil then done, undone = nil, Failure.of_errno(errno, words, there) end
      else
        done, undone = Fs.write(there .. "/ctl", name .. "\n")
      end
    end
    if name == "delete" then
      -- The service can have deleted it before.
      if done == nil and not (undone!.errno == sys.ENOENT and self:reached()) then
        return nil, undone!
      end
      -- Before the database: the task that reads the log writes there.
      self.deleted = true
      Poll.shielded(function() self:close() end)
      local deleted, undeleted: true?, Failure? = nil, nil
      if here and free == nil then free, undeleted = self:take_session() end
      if undeleted == nil then deleted, undeleted = Sessions.delete(self.options.db, self.id) end
      if deleted == nil then
        self.closed, self.deleted = false, false
        self:changed()
        if here then local _, _ = self:recover() elseif self:owed() then self:follow() end
        return nil, undeleted!
      end
      self:gone()
      return true
    end
    if done == nil then return nil, undone! end
    if name == "archive" then
      self:put_away(true)
    elseif not here and (name == "stop" or name == "clear") then
      -- An earlier run can have ended before the service had its text, and then no line of the log ends that one.
      while #self.asked > 0 and self.asked[1]!.recalled do
        table.remove(self.asked, 1)!.answer:finish(Failure.new(STOPPED))
      end
    end
    self:rest_tools()
    return self:keep()
  end

  --- Ends all that goes on in it, once it is deleted. Those who read an answer are told.
  function gone(self)
    self.deleted = true
    self.changes:tell(self.id, "del")
    self.drafts = {}
    Poll.shielded(function() self:close() end)
    self:fail(DELETED)
    self.grown:notify_all()
  end

  --- Fails the answers that are still to come.
  function fail(self, why: string)
    local current = self.current
    self.current = nil
    self:asks_no_more()
    if current ~= nil then current:finish(Failure.new(why)) end
    self:drop(#self.asked, Failure.new(why))
  end

  --- Sends `verdict`, which is `allow` or `deny`, for the call `id` to the service, with the words after it.
  function decide(self, verdict: string, id: string, words: string): (true) | (nil, Failure)
    local turn, cancelled = self.turn:acquire()
    if turn == nil then return nil, cancelled end
    local _ <close> = Defer.new(function() self.turn:release() end)
    local kept = self.kept
    local question = self.confirming[id]
    if kept == nil or question == nil then
      return nil, Failure.new(verdict .. ": no call waits at '" .. self.id .. " " .. id .. "'")
    end
    if kept.talk == "" then
      question.allowed, question.words = verdict == "allow", words
      self:answered(id)
      self:changed()
      question.answered:notify_all()
      return true
    end
    local directory, unknown = self.options.service(kept.service)
    if directory == nil then return nil, unknown end
    local told, untold = Fs.write(directory .. "/confirm", ("%s %s %s %s\n"):format(verdict, kept.talk, id, words))
    if told == nil then return nil, untold end
    -- The agent can have asked again with the same id by now.
    if self.confirming[id] == question then
      self:answered(id)
      local noted, unnoted = self:keep()
      if noted == nil then return nil, unnoted end
    end
    return true
  end

  --- Returns nil and a Failure if the setting `name` cannot have `value` with the module `module`.
  function fits(self, module: string, name: string, value: string): (true) | (nil, Failure)
    if name == "model" and self:module_of(value) ~= module then
      return nil, Failure.new((if module == "" then "the API of a model" else module end) .. " answers this conversation: begin a new one for '" .. value .. "'")
    elseif name == "tools" and value ~= "none" then
      local runner = self.runners[module]
      local kinds: {string} = if runner ~= nil and runner.tools ~= nil then runner.tools! else {} end
      for one in value:gmatch("%S+") do
        local known = false
        for _, kind in ipairs(kinds) do
          known = known or kind == one
        end
        if not known then
          return nil, Failure.new("tools: there are no tools '" .. one .. "'. Use none, or one or more of: " .. table.concat(kinds, ", "))
        end
      end
    elseif name == "dir" and value ~= "" and value:sub(1, 1) ~= "/" then
      return nil, Failure.new("dir: '" .. value .. "' is not an absolute path")
    end
    return true
  end

  function set(self, name: string, given: string): (true) | (nil, Failure)
    local value = String.as_utf8(given)
    self:recall()
    local turn, cancelled = self.turn:acquire()
    if turn == nil then return nil, cancelled end
    local _ <close> = Defer.new(function() self.turn:release() end)
    if self.deleted then return nil, Failure.new(DELETED) end
    local kept = self.kept
    if kept ~= nil and kept.talk == "" then
      local fits, unfit = self:fits(kept.service, name, value)
      if fits == nil then return nil, unfit end
    elseif kept ~= nil then
      local theirs = value
      if name == "model" then
        local service, its_model = parts_of(value)
        if service ~= kept.service then
          return nil, Failure.new(("%s answers this conversation: begin a new one for %s"):format(kept.service, value))
        end
        theirs = its_model
      end
      local there, unknown = self:there(kept)
      if there == nil then return nil, unknown end
      -- The texts that wait get the new setting too.
      if name == "tools" and has_machine(value) and self:owed() then
        local opened, unopened = self:open_tools()
        if opened == nil then return nil, unopened end
      end
      local told, untold = Fs.write(there .. "/ctl", name .. " " .. theirs .. "\n")
      if told == nil then return nil, untold end
    end
    if value == "" then self.settings[name] = nil else self.settings[name] = value end
    self:rest_tools()
    if self.kept ~= nil then return self:keep() end
    return true
  end

  function body(self): (string) | (nil, Failure)
    if self.kept == nil then return "" end
    local kept, why = Sessions.since(self.options.db, self.id, 0)
    if kept == nil then return nil, why end
    local names, unlisted = Sessions.files(self.options.db, self.id)
    if names == nil then return nil, unlisted end
    local files: mut {string: boolean} = {}
    for _, name in ipairs(names) do
      files[name] = true
    end
    return markdown(self:with_blocks(kept), files)
  end
end

--- What a module gets for one text: see [`Runner.Turn`].
local class Turn is Runner.Turn
  text: string
  id: string
  settings: {string: string}
  memory: string
  talk: Talk
  --- [`Talk.cleared`] as the turn began.
  cleared: integer

  function remember(self, memory: string): (true) | (nil, Failure)
    local done, why: true?, Failure? = nil, nil
    -- Shielded: without its memory, the agent begins anew after a `stop`.
    Poll.shielded(function() done, why = self.talk:remember(memory, self.cleared) end)
    if done == nil then return nil, why! end
    return true
  end

  function reply(self, text: string): (true) | (nil, Failure)
    if text == "" then return true end
    return self.talk:says("reply", { { "text", String.as_utf8(text) } })
  end

  function call(self, id: string, name: string, input: Json.Value): (true) | (nil, Failure)
    return self.talk:says("call", { { "id", id }, { "name", name }, { "input", input } })
  end

  function result(self, id: string, text: string, is_error: boolean): (true) | (nil, Failure)
    return self.talk:says("result", { { "id", id }, { "text", String.as_utf8(text) }, { "is_error", is_error } })
  end

  function question(self, id: string, name: string, input: Json.Value): (AgentService.Verdict) | (nil, Failure)
    local talk = self.talk
    local put, unput = talk:says("question", { { "id", id }, { "name", name }, { "input", input } })
    if put == nil then return nil, unput end
    local question = talk.deciding[id]
    if question == nil then return nil, Failure.new("the answer ended") end
    local _gone <close> = Defer.new(function()
      if talk.deciding[id] == question then
        talk.deciding[id] = nil
        talk:answered(id)
        talk:changed()
      end
    end)
    while question.allowed == nil do
      local woken, why = question.answered:wait()
      if woken == nil then return nil, why end
    end
    local noted, unnoted = talk:says("decision", { { "id", id }, { "allowed", question.allowed == true } })
    if noted == nil then return nil, unnoted end
    return { allowed = question.allowed == true, words = question.words }
  end

  function mcp(self, message: {string: Json.Value}): ({string: Json.Value}) | (nil, Failure)
    local function stopped(): boolean return self.talk:is_stopped() end
    local held, why = self.talk:loop(stopped)
    if held == nil then return nil, why end
    local got, unanswered = held.client:pass(message, stopped, if message["method"] == "ping" then LONGEST_PING else nil end)
    if got == nil then
      -- It has the loop no more, so the next text can start another one.
      if unanswered.kind == "timeout" and self.talk.held == held then self.talk:drop_loop() end
      return nil, unanswered
    end
    return got
  end

  function content(self): ({Json.Value}) | (nil, Failure)
    return Linked.content(self.text, function(name: string): (string | false) | (nil, Failure)
      return self.talk:read_file(name)
    end)
  end

  function keep_image(self, block: {string: Json.Value}): (string) | (nil, Failure)
    return Linked.keep_image(block, function(name: string, bytes: string): (true) | (nil, Failure)
      return self.talk:write_file(name, bytes)
    end)
  end

  function usage(self, usage: AgentService.Usage): (true) | (nil, Failure)
    return self.talk:says("usage", AgentService.usage_fields(usage))
  end

  function steers(self): {string}
    return self.talk:steers()
  end

  function stopped(self): boolean
    return self.talk:is_stopped()
  end

  function machine(self): (Runner.Machine | false) | (nil, Failure)
    return self.talk:machine_tools()
  end

  function read_file(self, name: string): (string | false) | (nil, Failure)
    return self.talk:read_file(name)
  end

  function stored(self)
    self.talk:stored()
  end
end

--- Returns what the module of `talk` gets for `text`.
local function turn_of(talk: Talk, text: string, settings: {string: string}): Runner.Turn
  local turn: Turn = { text = text, id = talk.id, settings = settings, memory = talk.kept!.memory, talk = talk, cleared = talk.cleared }
  return turn
end

--- The files of `one`.
local function files_of(one: Talk): {string: Service.At}
  local function shows(open: function(): (string) | (nil, Failure)): Service.At
    return Service.file({ read = open })
  end
  local function logged(): integer return one.logged end
  --- The file that takes the texts of `by` and gives their answers.
  local function cons_of(by: string): Service.At
    return Service.exchange(function(text: string): (Service.Log) | (nil, Failure)
      return one:ask(text, by)
    end, function(): Service.Log?
      one:recall()
      return one.last[by]
    end)
  end
  local takes: mut {string: Service.Take} = {}
  for _, name in ipairs(COMMANDS) do
    takes[name] = Service.bare(function(command: string): (true) | (nil, Failure)
      return one:command(command)
    end)
  end
  for _, name in ipairs(SETTINGS) do
    takes[name] = function(value: string, setting: string): (true) | (nil, Failure)
      return one:set(setting, value)
    end
  end
  return {
    ctl = Service.control(function(): string
      local lines: mut {string} = {}
      for name, value in pairs(one.settings) do
        lines[#lines + 1] = name .. " " .. value .. "\n"
      end
      table.sort(lines)
      return one.id .. "\n" .. table.concat(lines)
    end, takes),
    loop = Service.file({ mode = 0x180, open = function(how: Directory.How): (Directory.Open) | (nil, Failure)
      return one:open_loop(how)
    end }),
    cons = cons_of(""),
    as = Service.folder({}, {
      names = function(): {string}
        one:recall()
        local names: mut {string} = {}
        for name in pairs(one.last) do
          if name ~= "" then names[#names + 1] = name end
        end
        table.sort(names)
        return names
      end,
      find = function(name: string): Service.At return cons_of(String.as_utf8(name)) end,
    }),
    files = Service.files({
      names = function(): ({string}) | (nil, Failure)
        if one.kept ~= nil then return Sessions.files(one.options.db, one.id) end
        local names: mut {string} = {}
        for name in pairs(one.drafts) do
          names[#names + 1] = name
        end
        return names
      end,
      read = function(name: string): (string | false) | (nil, Failure)
        return one:read_file(name)
      end,
      write = function(name: string, bytes: string): (true) | (nil, Failure)
        return one:write_file(name, bytes)
      end,
    }),
    body = shows(function(): (string) | (nil, Failure) return one:body() end),
    log = Service.file({ mode = 0x124, size = logged, open = function(_: Directory.How): Directory.Open
      return { read = function(at: integer, count: integer): (string) | (nil, Failure)
        return one:part(at, count)
      end }
    end }),
    event = Service.file(Service.lines(function(): (function(): (string) | (nil, Failure))
      local seen = one:seen()
      return function(): (string) | (nil, Failure) return one:next_change(seen) end
    end)),
    status = shows(function(): string return (one:status_text()) end),
  }
end

--- The folder of `one`. Its time is when the conversation was last used.
local function folder_of(one: Talk): Service.At
  local files = Service.folder(files_of(one))
  return function(path: string, user: string): Directory.File?
    if path ~= "" then return files(path, user) end
    return { ...files("", user)!, modified = function(): integer return one.used end }
  end
end

--- Returns the conversations of `options.db`, in a task of [`Poll.run`], and reads on where an agent still works.
function Files.open(options: Files.Options): (Files.Set) | (nil, Failure)
  local served, why = Sessions.served(options.db)
  if served == nil then return nil, why end
  local talks: mut {string: Talk} = {}
  local ids: mut {string} = {}
  local confirms = AgentService.confirms()
  local changes = Service.changes()
  local runners: mut {string: Runner} = {}
  for name, runner in pairs(options.runners or {}) do
    runners[name] = runner
  end
  runners[""] = ApiAnswers.runner({ db = options.db, cwd = options.cwd, api = options.api, tools = options.tools, worker = options.worker })
  local function add(id: string, kept?: Sessions.Served, logged?: integer): Talk
    local read = if kept ~= nil then kept.read else 0 end
    local made: Talk = {
      id = id, options = options, settings = if kept ~= nil then copy(kept.settings) else {} end, kept = kept,
      turn = Poll.lock("a conversation is used outside a task"), asked = {}, last = {}, current = nil, by = if kept ~= nil then kept.by else "" end, recalled = false, following = false,
      closed = false, deleted = false, archived = kept ~= nil and kept.archived, used = if kept ~= nil then kept.used else Clock.now_ns() end,
      at = read, blocks = {}, words = {}, began = nil, logged = logged or 0, taken = if kept ~= nil then kept.settled else 0 end, grown = Poll.notifier(), told = "", told_state = "", touches = 0, touched = {}, changes = changes, readers = 0, questions = {}, confirms = confirms, confirming = {}, tasks = {},
      drafts = {}, answering = false, halted = nil, clears = false, steering = false, runners = runners, turn_of = turn_of, task = nil, cleared = 0, deciding = {}, putting = Poll.lock("a conversation is used outside a task"), coming = nil, first_text = nil, ending = if kept ~= nil then kept.ending else nil end, writing = Poll.lock("a conversation is used outside a task"), held = nil, came = Poll.notifier(), starting = Poll.lock("a conversation is used outside a task"), lines = 0, turns = 0, tools = nil, server = nil, opening = Poll.lock("a conversation is used outside a task"),
    }
    made.told, made.told_state = made:status_text()
    talks[id] = made
    ids[#ids + 1] = id
    return made
  end
  local function close_all()
    Poll.shielded(function()
      for _, talk in pairs(talks) do
        talk:close()
      end
    end)
  end
  for _, kept in ipairs(served) do
    local logged, unread = Sessions.logged(options.db, kept.id)
    if logged == nil then
      close_all()
      return nil, unread
    end
    local talk = add(kept.id, kept, logged)
    if kept.talk == "" then
      local done, undone = talk:recover()
      if done == nil then
        close_all()
        return nil, undone
      end
    elseif kept.open or #kept.asked > 0 or logged > kept.settled then
      talk:recall()
      talk:follow()
      talk:spawn(function() talk:reopen_tools() end)
    end
  end
  --- The `ctl` of a new conversation, for each open.
  local function fresh(): Service.At
    return Service.file({ mode = 0x180, open = function(how: Directory.How): (Directory.Open) | (nil, Failure)
      local id, dry = Rand.id()
      if id == nil then return nil, dry end
      local made = add(id)
      -- It is in the listing at once, and the next start does not have it if it got no text.
      changes:tell(id, "new")
      return files_of(made)["ctl"]!("", "")!.open!(how)
    end })
  end
  local function decide(value: string, name: string): (true) | (nil, Failure)
    local id, call, words = value:match("^(%S+)%s+(%S+)%s*(.*)$")
    local talk = if id ~= nil then talks[id] else nil end
    if talk == nil or call == nil then
      return nil, Failure.new(name .. ": no call waits at '" .. value .. "'. Use " .. name .. " ID CALL")
    end
    return talk:decide(name, call, words or "")
  end
  local decides = Service.control(function(): string return "" end, { allow = decide, deny = decide })
  local confirm = Service.file({ mode = 0x180, open = function(how: Directory.How): (Directory.Open) | (nil, Failure)
    local ctl, unopened = assert(decides("", "")).open!(how)
    if ctl == nil then return nil, unopened end
    return confirms:open(assert(ctl.write))
  end })
  local function listed(archived: boolean): {string}
    local out: mut {string} = {}
    for _, id in ipairs(ids) do
      local talk = talks[id]!
      if not talk.deleted and talk.archived == archived then out[#out + 1] = id end
    end
    return out
  end
  local function find(id: string): Service.At?
    local talk = talks[id]
    return if talk ~= nil and not talk.deleted then folder_of(talk) else nil end
  end
  local function remove(id: string): (true) | (nil, Failure)
    local talk = talks[id]
    if talk == nil or talk.deleted then return nil, Failure.system(sys.ENOENT, id) end
    return talk:command("delete")
  end
  local at = Service.folder({
    README = Service.readme(Readmes.CONVERSATIONS),
    index = Service.file({ read = function(): string
      local lines: mut {string} = {}
      for i, id in ipairs(listed(false)) do
        local talk = talks[id]!
        local state, reason = talk:status()
        local line: mut {string: Json.Value} = { id = id, model = talk.settings["model"] or "", dir = talk.settings["dir"] or "", state = state }
        if reason ~= nil then line["why"] = reason end
        local first = talk:first()
        if first ~= nil then line["began"], line["text"] = first.at, first.text end
        lines[i] = assert(Json.encode(line)) .. "\n"
      end
      return table.concat(lines)
    end }),
    event = Service.file(changes:event()),
    clone = fresh(),
    confirm = confirm,
    archive = Service.folder({}, {
      names = function(): {string} return listed(true) end,
      find = function(id: string): Service.At?
        local talk = talks[id]
        return if talk ~= nil and talk.archived then find(id) else nil end
      end,
      remove = function(id: string): (true) | (nil, Failure)
        local talk = talks[id]
        if talk ~= nil and not talk.archived then return nil, Failure.system(sys.ENOENT, id) end
        return remove(id)
      end,
    }),
  }, { names = function(): {string} return listed(false) end, find = find, remove = remove })
  return { at = at, ends = close_all }
end

return Files
