--- @public
--- Serves an agent as files: the program that answers says how it answers one text, and this module has the
--- conversations, their files and their history. [`cosmic.agent.claude_service`] is such a service.
---
---     assert(AgentService.run("echo", { answers = function(turn: AgentService.Turn): (true) | (nil, Failure)
---       return turn:reply("You said: " .. turn.text)
---     end }))
---
--- The files, in the folder where the service is mounted:
---
--- - `new/ctl`, `new/cons` and `new/log` are the files of a new conversation. Each open of one begins another
---   conversation. The first line of `ctl` is `id ID`.
--- - `ID/ctl` has a `name value` on each line: `model`, `effort`, `tools` and `dir`, for the next text. It takes the same
---   lines, and the commands `stop`, `clear`, `archive`, `allow CALL` and `deny CALL WORDS`.
---   `stop` ends the answer, and the texts that wait get none. `clear` does this too, and the agent forgets the
---   conversation. The log keeps it.
--- - `archive/` has the conversations that `archive` took out of the listing. `ID/` still has their files, and the next text
---   brings one back.
--- - `ID/cons` takes a text for the agent, which is whole when the writer closes the file or reads from it. A read gives
---   the answer to it as it comes, then the end. The read fails if the answer did. A program that only reads has the
---   answer to the last text since the service started.
--- - `ID/log` has all that happened, and only grows. A read at the end waits for more.
---
--- A line of the log is a JSON object with `line` (from 1), `at` (the time) and `kind`:
---
--- - `ask` {text}: a text for the agent. It is here once its turn comes. A text that `stop` took away is here too, with an
---   `end` right after it.
--- - `reply` {text}: a piece of the answer.
--- - `call` {id, name, input}: the agent uses a tool.
--- - `question` {id, name, input}: the call `id` waits for `allow` or `deny` in `ctl`.
--- - `result` {id, text, is_error}: what the tool gave.
--- - `usage` {model, input, output, cache_read, cache_write, cost_usd, context}: what the answer used of one model, in tokens
---   and in dollars at the list price, and how many tokens the model can hold. A field that the agent does not know is
---   left out. An answer that used more models has a line for each. One that was stopped can have none.
--- - `end` {why}: the answer is over. `why` is there only if it failed or was stopped.
---
--- A conversation has one answer at a time, and more texts wait for their turn. It goes on when nobody reads. All are
--- kept in the database `agent/NAME.db` of the folder `cosmic` of [`Fs.state_dir`], so they are there when the service
--- starts again ([`cosmic.service.collection`]).

local Clock = require("cosmic.clock")
local Collection = require("cosmic.service.collection")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Service = require("cosmic.service")
local String = require("cosmic.string")
local Time = require("cosmic.time")

local type Object = {string: Json.Value}
local NONE <const>: Object = {}
--- Returns the object that `text` holds, and an empty one for "". Raises if it holds none: this module wrote it.
local function decoded(text: string): Object
  if text == "" then return NONE end
  return assert(Json.decode_object(text))
end
local function object(value?: Json.Value): Object return Json.object_of(value) or NONE end

--- The settings, in the order in which `ctl` has them.
local SETTINGS <const>: {string} = { "model", "effort", "tools", "dir" }
local STOPPED <const> = "stopped"
local ENDED <const> = "the service ended"

--- A question that waits for its answer.
local record Question
  --- What `ctl` said, nil before that.
  mut allowed?: boolean
  --- The words after `deny`.
  mut words: string
  --- Wakes the task that asked.
  answered: Poll.Notifier
end

--- A text that waits for its turn.
local record Waiting
  --- The text, as valid UTF-8.
  text: string
  --- What `cons` reads: the answer alone.
  answer: Service.Log
  --- Why it gets no answer, if it was stopped before its turn.
  mut dropped?: string
end

--- One conversation.
local class Talk
  --- What is kept of it: its id, its log and its state.
  entry: Collection.Entry
  --- The settings for the next text, by their names.
  settings: mut {string: string}
  --- What the agent keeps of it, "" at first.
  mut memory: string
  --- The number of lines in the log.
  mut lines: integer
  --- The texts that wait for the answer before them.
  mut waiting: mut {Waiting}
  --- The task that goes through the texts, if there are any.
  mut worker?: Poll.Task
  --- The task that answers now.
  mut task?: Poll.Task
  --- Why the answer was ended from outside.
  mut halted?: string
  --- The answer to the last text.
  mut last?: Service.Log
  --- How often the memory was cleared. An answer that began before the last time keeps nothing.
  mut clears: integer
  --- The questions that wait, by the ids of their calls.
  questions: mut {string: Question}

  --- Adds a line to the log. `fields` has a name and a value in turn, in the order that the line has them.
  function put(self, kind: string, fields: {{Json.Value}}, saves?: boolean): (true) | (nil, Failure)
    -- Milliseconds are enough, and each line has all three digits of them.
    local now = Clock.now_ns()
    local at = Time.format_rfc3339((now // 1000000000) * 1000000000):gsub("Z$", (".%03dZ"):format((now // 1000000) % 1000))
    local parts: mut {string} = { ('{"line":%d,"at":"%s","kind":"%s"'):format(self.lines + 1, at, kind) }
    for _, field in ipairs(fields) do
      local name, why = Json.encode(field[1]!)
      if name == nil then return nil, why end
      local value, unsaid = Json.encode(field[2]!)
      if value == nil then return nil, unsaid end
      parts[#parts + 1] = name .. ":" .. value
    end
    local state: string? = nil
    if saves == true then
      local text, unsaid = self:state()
      if text == nil then return nil, unsaid end
      state = text
    end
    local added, unadded = self.entry:append(table.concat(parts, ",") .. "}\n", state)
    if added == nil then return nil, unadded end
    self.lines = self.lines + 1
    return true
  end

  --- Returns what is kept beside the log: the settings, the memory and the texts that wait.
  function state(self): (string) | (nil, Failure)
    local waiting: mut {Json.Value} = {}
    for _, one in ipairs(self.waiting) do
      waiting[#waiting + 1] = one.text
    end
    local settings: mut {string: Json.Value} = {}
    for name, value in pairs(self.settings) do
      settings[name] = value
    end
    local text, why = Json.encode({ settings = settings, memory = self.memory, waiting = Json.array(waiting) })
    if text == nil then return nil, why end
    return text
  end

  --- Keeps what [`Talk.state`] returns.
  function save(self): (true) | (nil, Failure)
    local text, why = self:state()
    if text == nil then return nil, why end
    return self.entry:save(text)
  end
end

local record AgentService
  --- The answer to a question about a call.
  record Verdict
    --- Whether the call may go on.
    allowed: boolean
    --- The words after `deny`, or "".
    words: string
  end

  --- What an answer used of one model. Nil is for what the agent does not know.
  record Usage
    --- The name of the model that answered.
    model: string
    --- Tokens that the model read and that no cache had.
    input?: integer
    --- Tokens that the model wrote, with those of its thinking.
    output?: integer
    --- Tokens that came from the cache.
    cache_read?: integer
    --- Tokens that went into the cache.
    cache_write?: integer
    --- The price in dollars, by the price list. A subscription does not pay it.
    cost_usd?: number
    --- How many tokens the model can hold.
    context?: integer
  end

  --- The answer to one text. An error or a Failure ends it, and `end` in the log says why.
  interface Turn
    --- The text, as valid UTF-8.
    text: string
    --- The conversation's id.
    id: string
    --- The settings by their names: `model`, `effort`, `tools` and `dir`. One that nobody set is "" or has the value of
    --- [`Agent.settings`].
    settings: {string: string}
    --- What [`remember`] kept before this turn, "" at first and after `clear`.
    memory: string
    --- Keeps `memory` for the next turn, also over a new start of the service.
    remember: function(self: Turn, memory: string): (true) | (nil, Failure)
    --- Adds a piece of the answer.
    reply: function(self: Turn, text: string): (true) | (nil, Failure)
    --- Says that the agent uses the tool `name`.
    call: function(self: Turn, id: string, name: string, input: Json.Value): (true) | (nil, Failure)
    --- Says what the call `id` gave.
    result: function(self: Turn, id: string, text: string, is_error: boolean): (true) | (nil, Failure)
    --- Asks if the call `id` may go on, and waits for `allow` or `deny` in `ctl`. Returns nil and a Failure if the turn ends first.
    question: function(self: Turn, id: string, name: string, input: Json.Value): (Verdict) | (nil, Failure)
    --- Says what the answer used of one model.
    usage: function(self: Turn, usage: Usage): (true) | (nil, Failure)
  end

  --- A program that answers.
  record Agent
    --- Answers one text, in a task of its own. `stop` cancels that task, so its next wait fails.
    answers: function(turn: Turn): (true) | (nil, Failure)
    --- The values that a new conversation has for its settings.
    settings?: {string: string}
    --- The kinds of tools that it can use: "own", "machine", both or none. None if nil.
    tools?: {string}
  end

  --- The conversations of one service.
  record Conversations
    --- Says what is at a path, for [`Service.run`] and [`Directory.listen`].
    at: Service.At
    --- Ends all answers, and waits until they have ended.
    close: function()
  end
end

--- What a turn has: see [`AgentService.Turn`].
local class Turn is AgentService.Turn
  --- The text, as valid UTF-8.
  text: string
  --- The conversation's id.
  id: string
  --- The settings as the turn began.
  settings: {string: string}
  --- What was kept before this turn.
  memory: string
  --- The conversation.
  talk: Talk
  --- What `cons` reads.
  answer: Service.Log
  --- [`Talk.clears`] as the turn began.
  clears: integer

  --- Keeps `memory` for the next turn.
  function remember(self, memory: string): (true) | (nil, Failure)
    if self.clears ~= self.talk.clears then return true end
    self.talk.memory = memory
    return self.talk:save()
  end

  --- Adds a piece of the answer to `cons` and to the log.
  function reply(self, text: string): (true) | (nil, Failure)
    if text == "" then return true end
    local whole = String.as_utf8(text)
    self.answer:append(whole)
    return self.talk:put("reply", { { "text", whole } })
  end

  --- Puts a call in the log.
  function call(self, id: string, name: string, input: Json.Value): (true) | (nil, Failure)
    return self.talk:put("call", { { "id", id }, { "name", name }, { "input", input } })
  end

  --- Puts what a call gave in the log.
  function result(self, id: string, text: string, is_error: boolean): (true) | (nil, Failure)
    return self.talk:put("result", { { "id", id }, { "text", String.as_utf8(text) }, { "is_error", is_error } })
  end

  --- Puts a question in the log, and waits for its answer from `ctl`.
  function question(self, id: string, name: string, input: Json.Value): (AgentService.Verdict) | (nil, Failure)
    local question: Question = { allowed = nil, words = "", answered = Poll.notifier() }
    local questions = self.talk.questions
    questions[id] = question
    local put, unput = self.talk:put("question", { { "id", id }, { "name", name }, { "input", input } })
    if put == nil then
      questions[id] = nil
      return nil, unput
    end
    while question.allowed == nil do
      local woken, why = question.answered:wait()
      if woken == nil then
        questions[id] = nil
        return nil, why
      end
    end
    return { allowed = question.allowed == true, words = question.words }
  end

  --- Puts what the answer used in the log.
  function usage(self, usage: AgentService.Usage): (true) | (nil, Failure)
    local fields: mut {{Json.Value}} = { { "model", usage.model } }
    local function add(name: string, value?: number)
      if value ~= nil then fields[#fields + 1] = { name, value } end
    end
    add("input", usage.input)
    add("output", usage.output)
    add("cache_read", usage.cache_read)
    add("cache_write", usage.cache_write)
    add("cost_usd", usage.cost_usd)
    add("context", usage.context)
    return self.talk:put("usage", fields)
  end
end

--- Refuses a text that comes while the service ends.
local function refused_at_end(): (nil, Failure)
  return nil, Failure.new("the service ended")
end

--- Returns the conversations of `agent`, which are kept in the database file `path`. Call it in [`Poll.run`]. Returns nil
--- and a Failure if the database cannot be opened.
function AgentService.new(agent: AgentService.Agent, path: string): (AgentService.Conversations) | (nil, Failure)
  --- The conversations that were used since the service began.
  local talks: mut {string: Talk} = {}
  local closed = false

  local function answered(talk: Talk, one: Waiting)
    talk.halted = nil
    local why: string? = nil
    -- The text leaves those that wait in the same step.
    local put, unput = talk:put("ask", { { "text", one.text } }, true)
    if put == nil then
      why = tostring(unput)
    elseif one.dropped == nil then
      local settings: mut {string: string} = {}
      for name, value in pairs(talk.settings) do
        settings[name] = value
      end
      local turn: Turn = { text = one.text, id = talk.entry.id, settings = settings, memory = talk.memory, talk = talk, answer = one.answer, clears = talk.clears }
      local task = Poll.spawn(function()
        local ran, raised = pcall(function()
          local done, failed = agent.answers(turn)
          if done == nil then why = tostring(failed) end
        end)
        if not ran then why = tostring(raised) end
      end)
      talk.task = task
      -- The worker itself is never cancelled.
      local _, _ = task:join()
      talk.task = nil
    end
    local reason = one.dropped or talk.halted or why
    if reason == nil then
      local _, _ = talk:put("end", {})
      one.answer:finish()
      return
    end
    local _, _ = talk:put("end", { { "why", String.as_utf8(reason) } })
    one.answer:finish(Failure.new(reason))
  end

  local function ask(talk: Talk, text: string): (Service.Log) | (nil, Failure)
    if closed then return refused_at_end() end
    local used, unused = talk.entry:use()
    if used == nil then return nil, unused end
    local answer = Service.log()
    local one: Waiting = { text = String.as_utf8(text), answer = answer, dropped = nil }
    talk.waiting[#talk.waiting + 1] = one
    local saved, unsaved = talk:save()
    if saved == nil then
      table.remove(talk.waiting)
      return nil, unsaved
    end
    talk.last = answer
    if talk.worker == nil then
      talk.worker = Poll.spawn(function()
        while #talk.waiting > 0 do
          local first = talk.waiting[1]!
          talk.waiting = table.move(talk.waiting, 2, #talk.waiting, 1, {})
          answered(talk, first)
        end
        talk.worker = nil
      end)
    end
    return answer
  end

  --- Ends the answer of `talk`. The texts that wait get none: the worker puts each in the log with `why`.
  local function halt(talk: Talk, why: string)
    for _, one in ipairs(talk.waiting) do
      one.dropped = one.dropped or why
    end
    local task = talk.task
    if task ~= nil then
      talk.halted = why
      task:cancel()
    end
  end

  local function takes(talk: Talk, name: string, value: string): (true) | (nil, Failure)
    if name == "stop" then
      halt(talk, STOPPED)
      return true
    elseif name == "clear" then
      halt(talk, STOPPED)
      -- The answer that ends now can still try to remember something.
      talk.clears, talk.memory = talk.clears + 1, ""
      return talk:save()
    elseif name == "archive" then
      return talk.entry:archive()
    elseif name == "allow" or name == "deny" then
      local id, words = value:match("^(%S+)%s*(.*)$")
      local question = if id ~= nil then talk.questions[id] else nil end
      if id == nil or question == nil then
        return nil, Failure.new(name .. ": no call waits with the id '" .. value .. "'. The log has the id in its line 'question'")
      end
      talk.questions[id] = nil
      question.allowed, question.words = name == "allow", words or ""
      question.answered:notify_all()
      return true
    elseif name == "id" and value == talk.entry.id then
      return true
    end
    local known = false
    for _, one in ipairs(SETTINGS) do
      known = known or one == name
    end
    if not known then
      return nil, Failure.new("no such command: " .. name .. ". Use model, effort, tools, dir, stop, clear, archive, allow or deny")
    end
    local setting = value
    if name == "tools" and value ~= "none" then
      local words: mut {string: boolean} = {}
      setting = ""
      for word in value:gmatch("%S+") do
        -- Each word counts once.
        if words[word] == nil then setting = String.trim(setting .. " " .. word) end
        words[word] = true
        local has = false
        for _, kind in ipairs(agent.tools or {}) do
          has = has or kind == word
        end
        if not has then
          return nil, Failure.new("tools: this agent has no tools '" .. word .. "'. Use " .. table.concat({ "none", table.unpack(agent.tools or {}) }, " or "))
        end
      end
    elseif name == "dir" and value ~= "" and value:sub(1, 1) ~= "/" then
      return nil, Failure.new("dir: '" .. value .. "' is not an absolute path")
    end
    talk.settings[name] = String.as_utf8(setting)
    return talk:save()
  end

  local function says(talk: Talk): string
    local out = "id " .. talk.entry.id .. "\n"
    for _, name in ipairs(SETTINGS) do
      out = out .. String.trim(name .. " " .. (talk.settings[name] or "")) .. "\n"
    end
    return out
  end

  --- Returns the conversation of `entry`.
  local function talk_of(entry: Collection.Entry): Talk
    local known = talks[entry.id]
    if known ~= nil then return known end
    local kept = decoded(entry.state)
    local settings: mut {string: string} = {}
    for _, name in ipairs(SETTINGS) do
      settings[name] = Json.string_of(object(kept["settings"])[name]) or (agent.settings or {})[name] or ""
    end
    -- Each piece of the log is a line, which has its number.
    local last = decoded(assert(entry:last()))
    local talk: Talk = { entry = entry, settings = settings, memory = Json.string_of(kept["memory"]) or "", lines = Json.integer_of(last["line"]) or 0,
      waiting = {}, worker = nil, task = nil, halted = nil, last = nil, clears = 0, questions = {} }
    talks[entry.id] = talk
    -- The service ended in the middle of an answer.
    if talk.lines > 0 and last["kind"] ~= "end" then
      local _, _ = talk:put("end", { { "why", ENDED } })
    end
    -- These texts were still waiting then.
    local waited = Json.array_of(kept["waiting"]) or {}
    for i, text in ipairs(waited) do
      assert(talk:put("ask", { { "text", text } }))
      assert(talk:put("end", { { "why", ENDED } }, i == #waited))
    end
    return talk
  end

  local function files_of(talk: Talk): {string: Service.At}
    return {
      ctl = Service.control(function(): string return says(talk) end,
        function(name: string, value: string): (true) | (nil, Failure)
          return takes(talk, name, value)
        end),
      cons = Service.exchange(function(text: string): (Service.Log) | (nil, Failure)
        return ask(talk, text)
      end,
        function(): Service.Log? return talk.last end),
      log = Service.file(talk.entry:file()),
    }
  end

  local kept, why = Collection.open(path, { "ctl", "cons", "log" }, function(entry: Collection.Entry): {string: Service.At}
    return files_of(talk_of(entry))
  end)
  if kept == nil then return nil, why end
  return {
    at = kept.at,
    close = function()
      closed = true
      Poll.shielded(function()
        local workers: mut {Poll.Task} = {}
        for _, talk in pairs(talks) do
          halt(talk, ENDED)
          local worker = talk.worker
          if worker ~= nil then workers[#workers + 1] = worker end
        end
        for _, worker in ipairs(workers) do
          local _, _ = worker:join()
        end
      end)
      local _, _ = kept.close()
    end,
  }
end

--- Serves `agent` at the socket of the service `name` until a signal comes ([`Service.run`]).
function AgentService.run(name: string, agent: AgentService.Agent): (true) | (nil, Failure)
  local state, why = Fs.state_dir("cosmic")
  if state == nil then return nil, why end
  local conversations: AgentService.Conversations? = nil
  return Service.run(name, function(): (Service.At) | (nil, Failure)
    local made, unmade = AgentService.new(agent, state .. "/agent/" .. name .. ".db")
    if made == nil then return nil, unmade end
    conversations = made
    return made.at
  end, function()
    local made = conversations
    if made ~= nil then made.close() end
  end)
end

return AgentService
