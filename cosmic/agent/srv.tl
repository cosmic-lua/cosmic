--- @public
--- Conversations with agents as files. A program serves them, at `/mnt/agent` say, for windows, programs and other
--- agents:
---
---     local db = assert(Sessions.open("/home/agents.db"))
---     local agents <close> = assert(Files.open({ db = db, cwd = "/home", runners = { claude = ClaudeAnswers.runner(ClaudeCode.start()) } }))
---     local served <close> = assert(Directory.serve("/mnt/agent", agents.at))
---
--- `README` there says what each file is, and which models can answer ([`Service.readme`]). Who has `confirm` can say yes to
--- its own calls. An agent that must not gets the folder of its conversation alone.
---
--- A module of this program answers each text ([`cosmic.agent.runner`]): one for the models with an API, and one for each agent of
--- [`Files.Options.runners`], such as Claude Code ([`cosmic.agent.claude_answers`]). The conversations of all agents have the same files,
--- and the same place in the database ([`cosmic.agent.sessions`]). To use an agent of another computer, mount the files that it serves.
---
--- With `tools machine`, the agent gets the tools of the program with the loop of the conversation ([`Loop.Options.tools`]). They work in
--- [`Loop.Options.cwd`]. While that program is gone, the calls fail.
---
--- A line of `log` is in the database before anyone reads it, so an offset has the same bytes after this program starts again. All
--- programs that show a conversation by `log` agree. The answer ends with this program: the next start puts its `end` in the log, and
--- that of each text that waited.
---
--- Several programs can have the conversations of one database, and [`cosmic.agent`] can use its sessions. One of them has a
--- conversation at a time ([`Sessions.hold`]), while it answers there or changes it. All can read it meanwhile, and a text or a
--- command from another one fails.

local type Agent = require("cosmic.agent")
local ApiAnswers = require("cosmic.agent.api_answers")
local Channel = require("cosmic.channel")
local Clock = require("cosmic.clock")
local Confirms = require("cosmic.agent.confirms")
local Defer = require("cosmic.defer")
local Map = require("cosmic.map")
local type Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Linked = require("cosmic.agent.linked")
local LogLine = require("cosmic.agent.log_line")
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
    --- The folder of a conversation with no setting `dir`.
    cwd: string
    --- The agents, by the word before the slash in the name of a model: `claude` answers for `claude/opus`.
    runners?: {string: Runner}
    --- Runs a program that has the loop of the conversation `id` ([`Loop.hold`]), and returns when it has ended. This is called if
    --- an agent needs the tools of `machine` and no other program has the file `loop`. If nil, this program gives an agent of
    --- `runners` its tools, and a model with an API has those of `own`.
    loop?: function(id: string): (true) | (nil, Failure)
    --- Returns what [`Agent.new`] takes for the model `model` of the conversation `id`, which works in the folder `dir`: the
    --- key, the sandbox and the instructions, say. This is asked for each text, or with
    --- [`Files.Options.keeps`] for each new model and folder, and a Failure ends the answer. Its `tools` are
    --- those of `own`, in place of [`Files.Options.tools`]. Its `judge` decides while the setting `auto` is on. If nil, the key is that of the environment ([`Choice.backend`]).
    api?: function(id: string, model: string, dir: string): (Agent.Options) | (nil, Failure)
    --- What an agent can use in this program: [`Tools.all`] if nil. They can do all that this program can.
    tools?: {Tools.Tool}
    --- Returns a new worker that runs the snippets of these tools, which this program closes: [`Worker.new`] if nil.
    worker?: function(): Worker.Set
    --- Whether that worker and what [`Files.Options.api`] returned stay until the conversation closes or changes its model or folder.
    --- The next snippet then finds what the one before left. If not true, each answer begins with new ones.
    keeps?: boolean
  end

  type Set = Set
end

--- The commands of `ctl`, which take no words, and its settings.
local COMMANDS <const>: {string} = { "stop", "clear", "resume", "archive" }
--- Those of each agent. See [`Runner.takes`] for others.
local SETTINGS <const>: {string} = { "model", "effort", "tools", "dir" }

--- Why an answer ended that `stop` ended.
local STOPPED <const> = "stopped"
--- How often a wait for a program looks whether the person stopped the answer.
local LOOKS <const> = Clock.ms(50)
local DELETED <const> = "the conversation was deleted"
--- How long the program with the loop has to answer a `ping`. One that says nothing is a computer that sleeps.
local LONGEST_PING <const> = Clock.seconds(5)
--- What a reader of an answer gets, after its words, if this program does not give that answer.
local ELSEWHERE <const> = "another program gives this answer, or it was cut off: read on in log"
--- What a reader of an answer gets, after its words, that waits for `resume`.
local PAUSED <const> = "the answer is paused: write `resume` to ctl, and it goes on"
--- Why an answer of a module ended that this program did not end.
local ENDED <const> = "the machine stopped before the end of the answer"

--- A text that waits for its turn.
local record Asked
  text: string
  --- Who asks, "" if nobody said.
  by: string
  answer: Service.Log
  --- Whether it waits for the end of the answer that runs, also if the model could take it before.
  later: boolean
end

--- The agent of `model`, and the model's name there; "" for none.
local function parts_of(model: string): string, string
  local agent, rest = model:match("^([^/]+)/?(.*)$")
  return agent or "", rest or ""
end

--- Returns why a conversation of the module `module` has no answers here.
local function not_here(module: string): Failure
  return Failure.new("the agent of this conversation is not here: " .. module .. ". Begin a new conversation")
end

--- Returns when `line` of the log was written, or nil if it does not say so.
local function time_of(line: {string: Json.Value}): integer?
  local at, _ = Time.parse_rfc3339(Json.string_of(line["at"]) or "")
  return at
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
  --- What asks for its tools.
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
  mut settings: mut {string: string}
  --- What the database has of it.
  mut kept: Sessions.Served
  --- One text, command or setting is taken at a time.
  turn: Poll.Lock
  --- How many parts of this program need the session now, what gives it back after the last one, and the lock of who takes it.
  mut holders: integer
  mut frees?: function()
  taking: Poll.Lock
  --- The texts that wait, in their order.
  mut asked: mut {Asked}
  --- The answer to the last text of each name, with "" for `cons`, and that of the text that is answered now.
  mut last: mut {string: Service.Log}
  mut current?: Service.Log
  --- Who sent the last text that an answer began for, "" if nobody said.
  mut by: string
  --- Whether `asked`, `last` and `current` have what the database has ([`Talk.recall`]).
  mut recalled: boolean
  --- The calls that wait for `allow` or `deny`: the `id`, `name` and `input` of each.
  mut questions: mut {{string: Json.Value}}
  --- The questions of all conversations, for `confirm`, and those of this one by the ids of their calls.
  confirms: Confirms.Set
  confirming: mut {string: Confirms.Question}
  --- What of the log is in no message of the database yet: the blocks of the agent's message, and the words after them.
  mut blocks: mut {Json.Value}
  mut words: mut {string}
  --- What [`first`] found.
  mut first_text?: LogLine.First
  --- When the first of these came.
  mut began?: Time.Instant
  --- The size of the log in bytes, when its last line came, and how much of it was taken for the messages.
  mut logged: integer
  mut logged_at: Time.Instant
  mut taken: integer
  --- Wakes the readers of `event`.
  grown: Poll.Notifier
  --- The text of `status`, and the state in it, as the readers of `event` were told.
  mut told: string
  mut told_state: string
  --- How many changes `status` and the files in `files/` had, and for each of these files which change was its last one.
  mut touches: integer
  touched: mut {string: integer}
  --- Is told what happens to the conversation.
  changes: Service.Changes
  --- Whether no task may begin any more.
  mut closed: boolean
  mut deleted: boolean
  --- Whether it is left out of the listing.
  mut archived: boolean
  --- When the last text came, or when the conversation began, in nanoseconds since 1970.
  mut used: integer
  --- Whether a task gives the answers, why the present one must end, and whether the agent is to forget the conversation after it.
  mut answering: boolean
  mut halted?: string
  mut clears: boolean
  --- Whether the last answer waits for `resume`, and whether the task is to go on with it now.
  mut paused: boolean
  mut resuming: boolean
  --- Whether the module has left the present answer to a `resume`, so that its end is not the end of the answer.
  mut left: boolean
  --- The modules that can answer, by their names. That of the APIs is "".
  runners: {string: Runner}
  --- Returns what the module gets for `text`.
  turn_of: function(talk: Talk, text: string, settings: {string: string}, resumes: boolean): Runner.Turn
  --- The task in which a module answers now.
  mut task?: Poll.Task
  --- How often the conversation was cleared. An answer that began before the last time keeps nothing.
  mut cleared: integer
  --- The questions of a module, by the ids of their calls, until the module has the answer.
  mut deciding: mut {string: Confirms.Question}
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
  --- The number of the last line in the log, and of its last text.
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
    self:rest_module()
    self:drop_loop()
  end

  --- How it is, and why the last answer has no normal end, as `status` and `index` have it.
  function status(self): string, string?
    if #self.questions > 0 then return "waits", nil end
    if self.paused then return "paused", nil end
    if self:owed() then return "works", nil end
    local why = self.ending
    return "idle", if why ~= nil then String.as_utf8(why) else nil end
  end

  --- Returns the text of `status`, and the state in it.
  function status_text(self): string, string
    local state, why = self:status()
    local said: mut {string: Json.Value} = { state = state, turn = self.turns, waiting = #self.asked }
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
    local line = Map.copy(question)
    line["talk"] = self.id
    local asked = self.confirms:add(assert(Json.encode(line)) .. "\n")
    self.confirming[id] = asked
    self.deciding[id] = asked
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
      asked[#asked + 1] = { text = one.text, by = one.by, later = one.later }
    end
    return { ...kept, asked = asked, by = self.by, used = self.used, open = self.current ~= nil, archived = self.archived, settings = Map.copy(self.settings), ending = self.ending }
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
    local kept, why = does(self:row(self.kept))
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

  --- Returns an answer with the words that the agent said so far to the last text. They are from the log: the transcript of an API
  --- lacks a text that the model never got, and ends with the answer to the one before.
  function said_last(self): Service.Log
    local words: mut {string} = {}
    local _, _ = Sessions.log_back(self.options.db, self.id, function(bytes: string): boolean
      -- A piece of an older cosmic can have more lines than one.
      local lines: mut {string} = {}
      for text in bytes:gmatch("([^\n]*)\n") do
        lines[#lines + 1] = text
      end
      for i = #lines, 1, -1 do
        local found, _ = Json.decode_object(lines[i]!)
        local line = found or {}
        if line["kind"] == "ask" then return false end
        if line["kind"] == "reply" then
          local said = Json.string_of(line["text"]) or ""
          words[#words + 1] = said
        end
      end
      return true
    end)
    local answer = Service.log()
    for i = #words, 1, -1 do
      answer:append(words[i]!)
    end
    return answer
  end

  --- Reads the state of the conversation from the database, for the first program that asks for it.
  function recall(self)
    if self.recalled then return end
    self.recalled = true
    local kept = self.kept
    local answer = self:said_last()
    self.last[self.by] = answer
    if kept.open then
      self.current = answer
      if self.paused then
        answer:finish(Failure.new(PAUSED))
      elseif self.holders == 0 then
        answer:finish(Failure.new(ELSEWHERE))
      end
    else
      answer:finish(if self.ending ~= nil then Failure.new(self.ending!) else nil end)
    end
    for _, one in ipairs(kept.asked) do
      local asked: Asked = { text = one.text, by = one.by, answer = Service.log(), later = one.later }
      self.asked[#self.asked + 1] = asked
      self.last[asked.by] = asked.answer
      if self.holders == 0 and not self.paused then asked.answer:finish(Failure.new(ELSEWHERE)) end
    end
    self:changed()
  end

  --- Takes from the database what `kept` and a log of `logged` bytes say, if another program has changed the conversation.
  --- `anew` is for one that can be as before, but whose answers this program is to end.
  function renew(self, kept: Sessions.Served, logged: integer, anew?: boolean): (true) | (nil, Failure)
    if anew ~= true and logged == self.logged and Json.encode_any(kept) == Json.encode_any(self.kept) then
      return true
    end
    -- Those that waited for the end of a pause, which came in another program.
    for _, one in ipairs(self.asked) do
      one.answer:finish(Failure.new(ELSEWHERE))
    end
    self.kept, self.settings, self.by, self.used, self.ending = kept, Map.copy(kept.settings), kept.by, kept.used, kept.ending
    self.taken, self.recalled, self.current, self.asked, self.last = kept.settled, false, nil, {}, {}
    self.blocks, self.words, self.began = {}, {}, nil
    self:put_away(kept.archived)
    if kept.archived then self:rest_module() end
    if logged ~= self.logged then
      self.logged = logged
      self.grown:notify_all()
    end
    local read, why = self:read_end()
    if read == nil then return nil, why end
    self:recall()
    return true
  end

  --- Takes the session from other programs until [`gives`], and ends what one of them left without an end. `free` gives the session
  --- back if this program took it already.
  function takes(self, free?: function()): (true) | (nil, Failure)
    local locked, cancelled = self.taking:acquire()
    if locked == nil then return nil, cancelled end
    local _released <close> = Defer.new(function() self.taking:release() end)
    if self.deleted then return nil, Failure.new(DELETED) end
    if self.holders > 0 then
      self.holders = self.holders + 1
      return true
    end
    local db = self.options.db
    local frees: (function())? = free
    local taken: Failure? = nil
    if frees == nil then frees, taken = Sessions.hold(db, self.id) end
    if frees == nil then return nil, taken! end
    self.holders, self.frees = 1, frees
    local rows, why = Sessions.served(db, self.id)
    local row = if rows ~= nil then rows[1] else nil end
    if rows ~= nil and row == nil then
      self:gone()
      why = Failure.new(DELETED)
    elseif row ~= nil then
      local logged, unread = Sessions.logged(db, self.id)
      why = unread
      if logged ~= nil then
        local _, unrenewed = self:renew(row, logged, not self.paused and (row.open or #row.asked > 0))
        why = unrenewed
      end
      if why == nil then
        local _, unrecovered = self:recover()
        why = unrecovered
      end
    end
    if why ~= nil then
      self:gives()
      return nil, why
    end
    return true
  end

  --- Gives the session back, if no other part of this program needs it.
  function gives(self)
    self.holders = self.holders - 1
    if self.holders > 0 then return end
    self:lets_go()
  end

  --- Gives the session back.
  function lets_go(self)
    local frees = self.frees
    self.holders, self.frees = 0, nil
    if frees ~= nil then frees() end
  end

  --- Has the agent that the settings name answer the conversation from now on.
  function begin(self): (true) | (nil, Failure)
    local model = self.settings["model"]
    if model == nil then
      return nil, Failure.new("nobody answers yet: write `model NAME` to ctl, such as `model opus` or `model claude/opus`")
    end
    local module = self:module_of(model)
    if module == nil then
      local names: mut {string} = {}
      for name in pairs(self.runners) do
        if name ~= "" then names[#names + 1] = name .. "/MODEL" end
      end
      table.sort(names)
      return nil, Failure.new("no agent here answers for the model " .. model .. ". Use a model with an API, such as opus" ..
          (if #names > 0 then ", or " .. table.concat(names, " or ") else ". `cosmic serve agent` of a computer has claude/opus too" end))
    end
    for name, value in pairs(self.settings) do
      local fits, unfit = self:fits(module, name, value)
      if fits == nil then return nil, unfit end
    end
    local db = self.options.db
    return self:writes(function(row: Sessions.Served): (Sessions.Served) | (nil, Failure)
      local new: Sessions.Served = { ...row, module = module }
      local done, why = db:transact(function(): (true) | (nil, Failure)
        local placed, unplaced = Sessions.place(db, self.id, self.settings["dir"] or self.options.cwd, model)
        if placed == nil then return nil, unplaced end
        return Sessions.serve(db, new)
      end)
      if not done then return nil, why end
      return new
    end)
  end

  --- Keeps `bytes` as the file `name`.
  function write_file(self, name: string, bytes: string): (true) | (nil, Failure)
    if self.deleted then return nil, Failure.new(DELETED) end
    local written, why = Sessions.write_file(self.options.db, self.id, name, bytes)
    if written == nil then return nil, why end
    self:touch("files/" .. name)
    return true
  end

  --- Takes `asked` from the texts that wait.
  function withdraw(self, asked: Asked)
    for i, one in ipairs(self.asked) do
      if one == asked then
        table.remove(self.asked, i)
        return
      end
    end
  end

  --- Has the module answer `asked` once its turn comes.
  function send(self, asked: Asked): (true) | (nil, Failure)
    local module = self.kept.module
    if module == nil then
      local begun, why = self:begin()
      if begun == nil then return nil, why end
    elseif self.runners[module] == nil then
      return nil, not_here(module)
    end
    self.asked[#self.asked + 1] = asked
    self:put_away(false)
    local noted, unnoted = self:keep()
    if noted == nil then
      self:withdraw(asked)
      return nil, unnoted
    end
    local dropped, undropped = self:drop_paused("the answer was paused, and another text came")
    if dropped == nil then
      self:withdraw(asked)
      local _, _ = self:keep()
      return nil, undropped
    end
    self:works()
    return true
  end

  --- Has a task give the answers to the texts that wait, if none does so already.
  function works(self)
    if self.answering then return end
    self.answering, self.halted, self.clears, self.holders = true, nil, false, self.holders + 1
    self:spawn(function()
      do
        -- Before the loop ends: a text that comes then begins another task.
        local _ <close> = Defer.new(function()
          self.answering = false
          self:gives()
        end)
        while not self.closed and not self.paused do
          if self.resuming then
            self.resuming = false
            self:answer()
            continue
          end
          local at = self:next_at()
          if at == nil then break end
          self:answer(at)
        end
        if self.archived and not self.closed then self:rest_module() end
      end
      self:rest_tools()
    end)
  end

  --- Ends an answer that waits for `resume`.
  function drop_paused(self, why: string): (true) | (nil, Failure)
    if not self.paused then return true end
    local marked, unmarked = self:over()
    if marked == nil then return nil, unmarked end
    self.paused = false
    return self:end_answer(why)
  end

  --- Has no `resume` go on with the last answer. Of the modules here, only that of the APIs can.
  function over(self): (true) | (nil, Failure)
    if not self:is_api() then return true end
    return Sessions.mark(self.options.db, self.id, 0, true)
  end

  --- Goes on with the last answer, which was paused or cut off.
  function go_on(self): (true) | (nil, Failure)
    if self.answering and not self.paused then
      return nil, Failure.new("resume: an answer runs already")
    end
    local module = self.kept.module
    local runner = if module ~= nil then self.runners[module] else nil end
    local unfinished = if runner ~= nil then runner.unfinished else nil end
    if unfinished == nil or not unfinished(self.id) then
      return nil, Failure.new("resume: there is no answer that can go on")
    end
    local answer, before = self:said_last(), { current = self.current, ending = self.ending, paused = self.paused }
    self.current, self.ending, self.paused = answer, nil, false
    if not self:awaits(self.by) then self.last[self.by] = answer end
    self:put_away(false)
    local put, unput = self:put("resume", {})
    if put == nil then
      self.current, self.ending, self.paused = before.current, before.ending, before.paused
      answer:finish(unput)
      return nil, unput
    end
    self.resuming = true
    self:works()
    return true
  end

  --- Has the agent answer the text `text` of `by`, and `later` only after the answer that runs. When it returns, the text is kept.
  function ask(self, text: string, by: string, later: boolean): (Service.Log) | (nil, Failure)
    if self.closed then
      return nil, Failure.new(if self.deleted then DELETED else "the conversations are closed" end)
    end
    local asked: Asked = { text = String.as_utf8(text), by = by, answer = Service.log(), later = later }
    local failed: Failure? = nil
    local sending = self:spawn(function()
      local turn, why = self.turn:acquire()
      if turn ~= nil then
        -- Shielded: the text is then kept, or it has failed.
        Poll.shielded(function()
          local taken, untaken = self:takes()
          why = untaken
          if taken == nil then return end
          self:recall()
          self.used, self.last[by] = Clock.now_ns(), asked.answer
          local _, unsent = self:send(asked)
          why = unsent
          if unsent ~= nil then
            self.ending = tostring(unsent)
            local _, _ = self:keep()
          end
          self:gives()
        end)
        self.turn:release()
      end
      if why == nil then return end
      failed = Failure.new(if self.deleted then DELETED else tostring(why) end)
      asked.answer:finish(failed)
      self:changed()
    end)
    local joined, cancelled = sending:join()
    if joined == nil then return nil, cancelled end
    local trouble = failed
    if trouble ~= nil then return nil, trouble end
    return asked.answer
  end

  --- Puts the words so far with the blocks of the agent's message.
  function settle(self)
    local words = table.concat(self.words)
    self.words = {}
    if words ~= "" then self.blocks[#self.blocks + 1] = { type = "text", text = words } end
  end

  --- Returns at most `count` bytes of the log from the offset `at`, "" at the end.
  function part(self, at: integer, count: integer): (string) | (nil, Failure)
    if at >= self.logged then return "" end
    return Sessions.log_part(self.options.db, self.id, at, count)
  end

  --- Returns the first text, or nil before there is one.
  function first(self): LogLine.First?
    local first = self.first_text or LogLine.first(function(at: integer, count: integer): (string) | (nil, Failure)
      return self:part(at, count)
    end)
    self.first_text = first
    return first
  end

  --- Returns what a program that opens `event` now knows.
  function seen(self): Seen
    return { logged = self.logged, touches = self.touches }
  end

  --- Waits for a change that is not in `seen`, and returns the line of `event` for it. Returns "" once the conversation is deleted.
  function next_change(self, seen: Seen): (string) | (nil, Failure)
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
      local woken, why = self.grown:wait()
      if woken == nil then return nil, why end
    end
  end

  --- Keeps the agent's message so far, then `message`, and how much of the log was taken, all or nothing.
  function commit(self, at: integer, message?: Json.Value, output?: Sessions.Output): (true) | (nil, Failure)
    self:settle()
    local blocks = self.blocks
    local db = self.options.db
    local done, undone = self:writes(function(now: Sessions.Served): (Sessions.Served) | (nil, Failure)
      local row: Sessions.Served = { ...now, settled = self.taken }
      local model = row.settings["model"] or ""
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
        return Sessions.serve(db, row)
      end)
      if not kept then return nil, why end
      return row
    end)
    if done == nil then return nil, undone end
    self.blocks, self.began = {}, nil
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

  --- Takes a line of the log for the messages.
  function take(self, text: string): (true) | (nil, Failure)
    local line, _ = Json.decode_object(text, { null_value = Json.null })
    -- The log of an older cosmic can have a line that was cut.
    if line == nil then return true end
    local kind, words = Json.string_of(line["kind"]) or "", Json.string_of(line["text"]) or ""
    local at = time_of(line) or Clock.now_ns()
    local id = Json.string_of(line["id"]) or ""
    local input: Json.Value = Json.null
    if line["input"] ~= nil then input = line["input"]! end
    if (kind == "reply" or kind == "call") and self.began == nil then self.began = at end
    if kind == "ask" then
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
      self:asks_no_more()
      return self:commit(at)
    elseif kind == "pause" then
      return self:commit(at)
    elseif kind == "resume" then
      return true
    elseif kind ~= "" then
      self:settle()
      local block = Map.copy(line)
      block["type"] = kind
      self.blocks[#self.blocks + 1] = block
    end
    return true
  end

  --- Ends what the module keeps between the answers.
  function rest_module(self)
    local runner = self.runners[self.kept.module or ""]
    if runner ~= nil and runner.ends ~= nil then runner.ends!(self.id) end
  end

  --- Ends the loop that this program started, if no answer is to come.
  function rest_tools(self)
    local runs = self.held
    if runs ~= nil and runs.started and not self:owed() then self:drop_loop() end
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
    local held: Held = { link = link, close = close, started = started, client = ToolsClient.new(function(line: string)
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
    local splits = Loop.splitter()
    return {
      next = function(_: integer): (string) | (nil, Failure)
        local text, why = there:receive()
        if text == nil then return nil, why end
        return if text == false then "" else text .. "\n" end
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
    if line ~= nil then
      held.client:hears(line)
    elseif message["leaves"] == true then
      held.started = true
      self:rest_tools()
    end
  end

  --- Whether the API of a model answers it. That module puts the messages in the database itself.
  function is_api(self): boolean
    return self.kept.module == ""
  end

  --- Returns the name of the module that answers for `model`, or nil if none does.
  function module_of(self, model: string): string?
    if ApiAnswers.model(model) ~= nil then return "" end
    local name, _ = parts_of(model)
    return if name ~= "" and self.runners[name] ~= nil then name else nil end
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
      self.taken = self.taken + ends - from + 1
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

  --- Adds a line to the log of a module's answer, and returns it. Keeps how the conversation is in the same step, where an answer
  --- begins or ends.
  function put_line(self, kind: string, fields: {{Json.Value}}): (string) | (nil, Failure)
    local line = ""
    local put, unput = self:writes(function(row: Sessions.Served): (Sessions.Served) | (nil, Failure)
      local turn = if kind == "ask" then self.turns + 1 else self.turns end
      local now = Clock.now_ns()
      local text, unsaid = LogLine.line(now, self.lines + 1, turn, kind, fields)
      if text == nil then return nil, unsaid end
      local db = self.options.db
      local done, undone = db:transact(function(): (true) | (nil, Failure)
        local added, why = Sessions.log(db, self.id, self.logged, text)
        if added == nil then return nil, why end
        -- The other lines change nothing of it.
        if kind ~= "ask" and kind ~= "end" and kind ~= "resume" then return true end
        return Sessions.serve(db, row)
      end)
      if not done then return nil, undone end
      self.lines, self.turns, self.logged = self.lines + 1, turn, self.logged + #text
      self.logged_at = now
      self.grown:notify_all()
      line = text
      return if kind == "ask" or kind == "end" or kind == "resume" then row else self.kept end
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
      if cleared ~= self.cleared then return self.kept end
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
    local runner = self.runners[self.kept.module or ""]
    local clear = if runner ~= nil then runner.clear else nil end
    if clear == nil then return true end
    return clear(self.id)
  end

  --- Returns which of the texts that wait is the next one, or nil if none waits. One that came too late for the model goes before
  --- each of `later`.
  function next_at(self): integer?
    for at, one in ipairs(self.asked) do
      if not one.later then return at end
    end
    return if #self.asked > 0 then 1 else nil end
  end

  --- Begins the answer to the text `at` of those that wait.
  function begin_answer(self, at: integer): (true) | (nil, Failure)
    local one = table.remove(self.asked, at)!
    self.current, self.by = one.answer, one.by
    return self:put("ask", LogLine.ask_fields(one.text, one.by))
  end

  --- Ends the answer of a module. `why` is nil if the agent ended it.
  function end_answer(self, why?: string): (true) | (nil, Failure)
    local current = self.current
    self.current = nil
    if self:is_api() then self:stored() end
    self.ending = why
    local put, unput = self:put("end", if why ~= nil then { { "why", String.as_utf8(why) } } else {} end)
    -- After the line, so that who read the answer finds its end in the log. Also if the line cannot be written: the answer is over.
    if current ~= nil then current:finish(if why ~= nil then Failure.new(why) else nil end) end
    if put == nil then return nil, unput end
    return true
  end

  --- Takes away the words that the database has a message for.
  function stored(self)
    self.words, self.began = {}, nil
  end

  --- Has the module answer the text `at` of those that wait, or go on with the last answer if `at` is nil, unless a stop came before.
  function answer(self, at?: integer)
    local text = ""
    local begun, unbegun: true?, Failure? = true, nil
    self.left = false
    if at ~= nil then
      text = self.asked[at]!.text
      -- First: the agent can fail before it has the text, and could then go on only with the answer before.
      local marked, unmarked = self:over()
      begun, unbegun = self:begin_answer(at)
      if marked == nil then begun, unbegun = nil, unmarked end
    end
    local why: string? = if begun == nil then tostring(unbegun) else self.halted end
    -- The next start of this program ends the answer in the log.
    if self.closed then return end
    -- [`Talk.send`] takes no text if it is not here.
    local runner = assert(self.runners[self.kept.module!])
    if why == nil then
      local settings = Map.copy(runner.settings or {})
      for name, value in pairs(self.settings) do
        settings[name] = value
      end
      if not self:is_api() then
        local _, its_model = parts_of(settings["model"] or "")
        settings["model"] = its_model
      end
      local turn = self:turn_of(text, settings, at == nil)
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
    if self.clears then local _, _ = self:clear_module() end
    if self.left then return end
    if self.halted ~= nil and not self.deleted then local _, _ = self:over() end
    if self.closed then return end
    -- The disk can be full. Then the log has no end of this answer, and those who read it from `cons` have one.
    local _, _ = self:end_answer(self.halted or why)
    -- After the end: a stop that came while it was written is not for the next answer.
    self.halted, self.clears = nil, false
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
    while self.halted == nil do
      local at = self:next_at()
      if at == nil then break end
      local next_one = self.asked[at]!
      -- One with an image waits: the model gets images only with a text of their own.
      if next_one.later or not next_one.text:find("%S") or #Linked.names(next_one.text) > 0 then
        break
      end
      local done, why = self:end_answer()
      if done ~= nil then done, why = self:begin_answer(at) end
      if done == nil then self.halted = tostring(why) end
      -- A stop can come while the lines are written.
      if self.halted == nil then out[#out + 1] = next_one.text end
    end
    return out
  end

  --- Ends the answer that runs, or the one that is to begin now. The texts behind it keep their turn. With `clears`, the agent
  --- forgets the conversation.
  function halt(self, clears: boolean): (true) | (nil, Failure)
    local answers = self.answering and not self.paused
    local dropped, undropped = self:drop_paused(STOPPED)
    if dropped == nil then return nil, undropped end
    if answers then
      self.halted = self.halted or STOPPED
      local runner, task = self.runners[self.kept.module or ""], self.task
      if task ~= nil and runner ~= nil and runner.stops ~= true then task:cancel() end
    end
    if clears then
      -- The answer that runs can still add a message, and is cleared again at its end. This program can end before that.
      self.clears = answers
      local forgot, why = self:forget()
      if forgot == nil then return nil, why end
    end
    -- The texts behind a paused answer.
    if #self.asked > 0 then self:works() end
    return true
  end

  --- Makes the last answer again: [`Talk.take`] has added words to it that it had since [`Talk.recall`].
  function answer_again(self)
    local answer = self:said_last()
    if not self:awaits(self.by) then self.last[self.by] = answer end
    if self.current ~= nil then
      self.current = answer
      if self.paused then answer:finish(Failure.new(PAUSED)) end
    else
      answer:finish(if self.ending ~= nil then Failure.new(self.ending!) else nil end)
    end
  end

  --- Reads the last line of the log.
  function read_end(self): (true) | (nil, Failure)
    local last, unread = Sessions.log_last(self.options.db, self.id)
    if last == nil then return nil, unread end
    if last ~= "" then
      -- A piece of an older cosmic can have more lines than one, and some of them cut.
      local found, _ = Json.decode_object(last:match("([^\n]*)\n$") or "")
      local line = found or {}
      self.logged_at = time_of(line) or self.logged_at
      self.lines, self.turns = Json.integer_of(line["line"]) or 0, Json.integer_of(line["turn"]) or 0
      self.paused = line["kind"] == "pause"
    end
    return true
  end

  --- Whether an answer has no end, or the messages lack a line of the log.
  function is_cut(self): boolean
    if self.paused then return self:is_untold() end
    return self.kept.open or #self.kept.asked > 0 or self:is_untold()
  end

  --- Whether the messages lack a line of the log. An API puts them in the database itself.
  function is_untold(self): boolean
    return not self:is_api() and self.logged > self.taken
  end

  --- Ends in the log what an agent did not end, because its program stopped.
  function recover(self): (true) | (nil, Failure)
    if not self:is_cut() then return true end
    local untold = self:is_untold()
    self:recall()
    if untold then
      local caught, uncaught = self:catch_up()
      if caught == nil then return nil, uncaught end
      self:answer_again()
    end
    if self.paused then return true end
    if self.current ~= nil then
      local ended, why = self:end_answer(ENDED)
      if ended == nil then return nil, why end
    end
    if #self.asked > 0 then
      -- The agent never got these, so it could go on only with the answer to another text.
      local marked, unmarked = self:over()
      if marked == nil then return nil, unmarked end
    end
    while true do
      local at = self:next_at()
      if at == nil then break end
      local begun, unbegun = self:begin_answer(at)
      if begun == nil then return nil, unbegun end
      local ended, why = self:end_answer(ENDED)
      if ended == nil then return nil, why end
    end
    return true
  end

  --- Puts the conversation in the archive, or takes it out.
  function put_away(self, archived: boolean)
    if self.archived == archived then return end
    self.archived = archived
    self.changes:tell(self.id, if archived then "closed" else "open" end)
  end

  --- Does the command `name` of `ctl`, or the deletion of the conversation if it is `delete`. What becomes of it is in the log.
  function command(self, name: string): (true) | (nil, Failure)
    self:recall()
    local turn, cancelled = self.turn:acquire()
    if turn == nil then return nil, cancelled end
    local _ <close> = Defer.new(function() self.turn:release() end)
    -- Another program can have deleted it meanwhile.
    if self.deleted then
      return nil, if name == "delete" then Failure.system(sys.ENOENT, self.id) else Failure.new(DELETED) end
    end
    local taken, untaken = self:takes()
    if taken == nil then return nil, untaken end
    local _gives <close> = Defer.new(function() self:gives() end)
    if name == "delete" then
      -- Before the database: the answer that runs writes there.
      self.deleted = true
      Poll.shielded(function() self:close() end)
      local deleted, undeleted = Sessions.delete(self.options.db, self.id)
      if deleted == nil then
        self.closed, self.deleted = false, false
        self:changed()
        local _, _ = self:recover()
        return nil, undeleted
      end
      self:gone()
      return true
    end
    if name == "resume" then return self:go_on() end
    if name == "archive" then
      self:put_away(true)
      if not self.answering then self:rest_module() end
    else
      local done, undone = self:halt(name == "clear")
      if done == nil then return nil, undone end
    end
    self:rest_tools()
    return self:keep()
  end

  --- Tells those who read an answer or `event` that the conversation is deleted.
  function gone(self)
    self.closed, self.deleted = true, true
    self.changes:tell(self.id, "del")
    self:asks_no_more()
    local why = Failure.new(DELETED)
    local current = self.current
    self.current = nil
    if current ~= nil then current:finish(why) end
    for _, one in ipairs(self.asked) do
      one.answer:finish(why)
    end
    self.asked = {}
    self.grown:notify_all()
    self:rest_module()
    self:drop_loop()
  end

  --- Gives the agent `verdict`, which is `allow` or `deny`, for the call `id`, with the words after it.
  function decide(self, verdict: string, id: string, words: string): (true) | (nil, Failure)
    local question = self.confirming[id]
    if question == nil then
      return nil, Failure.new(verdict .. ": no call waits at '" .. self.id .. " " .. id .. "'")
    end
    question.allowed, question.words = verdict == "allow", words
    self:answered(id)
    self:changed()
    question.answered:notify_all()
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
    elseif name ~= "model" and name ~= "effort" and name ~= "tools" and name ~= "dir" and value ~= "" then
      local runner = self.runners[module]
      local takes = if runner ~= nil and runner.takes ~= nil then runner.takes![name] else nil end
      if takes == nil then
        return nil, Failure.new(name .. ": the agent of this conversation has no such setting")
      end
      return takes(value)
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
    local taken, untaken = self:takes()
    if taken == nil then return nil, untaken end
    local _gives <close> = Defer.new(function() self:gives() end)
    local module = self.kept.module
    if module ~= nil then
      if self.runners[module] == nil then return nil, not_here(module) end
      local fits, unfit = self:fits(module, name, value)
      if fits == nil then return nil, unfit end
    end
    local function put(text: string)
      if text == "" then self.settings[name] = nil else self.settings[name] = text end
    end
    local before = self.settings[name] or ""
    put(value)
    local done, undone = self:keep()
    if done == nil then
      put(before)
      return nil, undone
    end
    return true
  end

  function body(self): (string) | (nil, Failure)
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
  resumes: boolean
  id: string
  settings: {string: string}
  memory: string
  talk: Talk
  --- [`Talk.cleared`] as the turn began.
  cleared: integer

  function setting(self, name: string): string?
    return self.talk.settings[name]
  end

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

  function question(self, id: string, name: string, input: Json.Value): (Runner.Verdict) | (nil, Failure)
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
      return Sessions.read_file(self.talk.options.db, self.talk.id, name)
    end)
  end

  function keep_image(self, block: {string: Json.Value}): (string) | (nil, Failure)
    return Linked.keep_image(block, function(name: string, bytes: string): (true) | (nil, Failure)
      return self.talk:write_file(name, bytes)
    end)
  end

  function usage(self, usage: Runner.Usage): (true) | (nil, Failure)
    return self.talk:says("usage", LogLine.usage_fields(usage))
  end

  function steers(self): {string}
    return self.talk:steers()
  end

  function pauses(self)
    local talk = self.talk
    if talk:is_stopped() then return end
    local put, _ = talk:says("pause", {})
    if put == nil or talk:is_stopped() then return end
    talk.paused, talk.left = true, true
    local current = talk.current
    if current ~= nil then current:finish(Failure.new(PAUSED)) end
    talk:changed()
  end

  function closing(self): boolean
    return self.talk.closed and not self.talk.deleted and self.talk.halted == nil
  end

  function stopped(self): boolean
    return self.talk:is_stopped()
  end

  function machine(self): (Runner.Machine | false) | (nil, Failure)
    return self.talk:machine_tools()
  end

  function read_file(self, name: string): (string | false) | (nil, Failure)
    return Sessions.read_file(self.talk.options.db, self.talk.id, name)
  end

  function stored(self)
    self.talk:stored()
  end
end

--- Returns what the module of `talk` gets for `text`.
local function turn_of(talk: Talk, text: string, settings: {string: string}, resumes: boolean): Runner.Turn
  local turn: Turn = { text = text, resumes = resumes, id = talk.id, settings = settings, cwd = talk.options.cwd, memory = talk.kept.memory, talk = talk, cleared = talk.cleared }
  return turn
end

--- The files of `one`.
local function files_of(one: Talk): {string: Service.At}
  local function shows(open: function(): (string) | (nil, Failure)): Service.At
    return Service.file({ read = open })
  end
  local function logged(): integer return one.logged end
  --- The file that takes the texts of `by` and gives their answers.
  local function cons_of(by: string, later?: boolean): Service.At
    return Service.exchange(function(text: string): (Service.Log) | (nil, Failure)
      return one:ask(text, by, later == true)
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
  local settings: mut {string: boolean} = {}
  for _, name in ipairs(SETTINGS) do
    settings[name] = true
  end
  for _, runner in pairs(one.runners) do
    for name in pairs(runner.takes or {}) do
      settings[name] = true
    end
  end
  for name in pairs(settings) do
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
    later = cons_of("", true),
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
        return Sessions.files(one.options.db, one.id)
      end,
      read = function(name: string): (string | false) | (nil, Failure)
        return Sessions.read_file(one.options.db, one.id, name)
      end,
      write = function(name: string, bytes: string): (true) | (nil, Failure)
        return one:write_file(name, bytes)
      end,
    }),
    body = shows(function(): (string) | (nil, Failure) return one:body() end),
    log = Service.file({ mode = 0x124, size = logged, modified = function(): integer
      return one.logged_at
    end, open = function(_: Directory.How): Directory.Open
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
  local db = options.db
  local swept, unswept = Sessions.sweep(db)
  if swept == nil then return nil, unswept end
  -- Before the conversations: what comes later is then another version.
  local version, unversioned = Sessions.version(db)
  if version == nil then return nil, unversioned end
  local served, why = Sessions.served(db)
  if served == nil then return nil, why end
  local talks: mut {string: Talk} = {}
  local ids: mut {string} = {}
  local confirms = Confirms.new()
  local changes = Service.changes()
  local runners = Map.copy(options.runners or {})
  runners[""] = ApiAnswers.runner({ db = options.db, cwd = options.cwd, api = options.api, tools = options.tools, worker = options.worker, keeps = options.keeps })
  local function add(kept: Sessions.Served, logged: integer): Talk
    local function lock(): Poll.Lock return Poll.lock("a conversation is used outside a task") end
    local id = kept.id
    local made: Talk = {
      holders = 0, frees = nil, taking = lock(), id = id, options = options, settings = Map.copy(kept.settings), kept = kept, turn = lock(), asked = {}, last = {}, current = nil, by = kept.by, recalled = false,
      closed = false, deleted = false, archived = kept.archived, used = kept.used, blocks = {}, words = {}, began = nil, logged = logged, logged_at = kept.used, taken = kept.settled,
      grown = Poll.notifier(), told = "", told_state = "", touches = 0, touched = {}, changes = changes, questions = {}, confirms = confirms, confirming = {}, tasks = {},
      answering = false, halted = nil, clears = false, paused = false, resuming = false, left = false, runners = runners, turn_of = turn_of, task = nil, cleared = 0, deciding = {}, putting = lock(), coming = nil,
      first_text = nil, ending = kept.ending, writing = lock(), held = nil, came = Poll.notifier(), starting = lock(), lines = 0, turns = 0,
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
        -- A task that never began gives nothing back.
        talk:lets_go()
      end
    end)
  end
  for _, kept in ipairs(served) do
    local logged, unread = Sessions.logged(db, kept.id)
    local done, undone: true?, Failure? = nil, unread
    if logged ~= nil then
      local talk = add(kept, logged)
      done, undone = talk:read_end()
      talk.told, talk.told_state = talk:status_text()
      -- A program that works on an answer has its session, and ends it itself.
      local free: (function())? = if done ~= nil and talk:is_cut() then (Sessions.hold(db, kept.id)) else nil end
      if free ~= nil then
        done, undone = talk:takes(free)
        if done ~= nil then talk:gives() end
      elseif done ~= nil and (talk.paused or talk:is_cut()) then
        talk:recall()
      end
    end
    if done == nil then
      close_all()
      return nil, undone!
    end
  end
  --- Takes what other programs did with the conversations since the last time.
  local looked = version
  local function look()
    local now, _ = Sessions.version(db)
    if now == nil or now == looked then return end
    local rows, _ = Sessions.served(db)
    if rows == nil then return end
    looked = now
    local there: mut {string: boolean} = {}
    for _, row in ipairs(rows) do
      there[row.id] = true
      local talk = talks[row.id]
      if talk ~= nil and (talk.holders > 0 or talk.deleted) then continue end
      local logged, _ = Sessions.logged(db, row.id)
      if logged == nil then continue end
      if talk == nil then
        local new = add(row, logged)
        local _, _ = new:read_end()
        new:recall()
        changes:tell(row.id, "new")
      else
        local _, _ = talk:renew(row, logged)
      end
    end
    for id, talk in pairs(Map.copy(talks)) do
      if not (there[id] == true) and talk.holders == 0 and not talk.deleted then talk:gone() end
    end
  end
  --- The `ctl` of a new conversation, for each open.
  local function fresh(): Service.At
    return Service.file({ mode = 0x180, open = function(how: Directory.How): (Directory.Open) | (nil, Failure)
      local id, dry = Rand.id()
      if id == nil then return nil, dry end
      local now = Clock.now_ns()
      local new: Sessions.Served = { id = id, module = nil, settled = 0, open = false, asked = {}, ending = nil, archived = false, settings = {}, memory = "", used = now, by = "" }
      local kept, unkept = db:transact(function(): (true) | (nil, Failure)
        local started, unstarted = Sessions.start(db, options.cwd, "", now // Clock.seconds(1), id)
        if started == nil then return nil, unstarted end
        return Sessions.serve(db, new)
      end)
      if not kept then return nil, unkept end
      local made = talks[id] or add(new, 0)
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
  return { at = function(path: string, user: string): Directory.File?
    look()
    return at(path, user)
  end, ends = close_all }
end

return Files
