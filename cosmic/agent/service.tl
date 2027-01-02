--- @public
--- Serves an agent as files: the program that answers says how it answers one text, and this module has the
--- conversations, their files and their history. [`cosmic.agent.claude_code.srv`] is such a service.
---
---     assert(AgentService.run("echo", { answers = function(turn: AgentService.Turn): (true) | (nil, Failure)
---       return turn:reply("You said: " .. turn.text)
---     end }))
---
--- `README`, in the folder where the service is mounted, says what each file is, what `ctl` takes and what the log has
--- ([`Service.readme`]). [`cosmic.agent.srv`] is a program that gives the tools of its machine by `ID/mcp`.
---
--- Who has `confirm` can say yes to its own calls. Give a program that must not a mount of its conversation alone
--- ([`Directory.MountOptions`]). This limits what it sees. A program that can connect to the socket
--- can still have the rest.
---
--- A conversation has one answer at a time, and more texts wait for their turn. It goes on when nobody reads. All are
--- kept in the database `agent/NAME.db` of the folder `cosmic` of [`Fs.state_dir`], so they are there when the service
--- starts again ([`cosmic.service.collection`]).

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Collection = require("cosmic.service.collection")
local Defer = require("cosmic.defer")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Linked = require("cosmic.agent.linked")
local Poll = require("cosmic.poll")
local Rand = require("cosmic.rand")
local Readmes = require("cosmic.agent.readmes")
local Service = require("cosmic.service")
local Sqlite = require("cosmic.sqlite")
local String = require("cosmic.string")
local Time = require("cosmic.time")
local ToolsFile = require("cosmic.agent.tools_file")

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
local DELETED <const> = "the conversation was deleted"

--- A question that waits for its answer.
local record Question
  --- Its place among all that were asked.
  number: integer
  --- The line that `confirm` has for it.
  line: string
  --- What was decided, nil before that.
  mut allowed?: boolean
  --- The words after `deny`.
  mut words: string
  --- Wakes the task that asked.
  answered: Poll.Notifier
end

--- The questions of all conversations.
local class Confirms
  --- Those that wait, in the order in which they came.
  mut waiting: mut {Question}
  --- The number of the last one.
  mut last: integer
  --- Wakes those who read `confirm`.
  grown: Poll.Notifier

  --- Returns a new question with the line `line`, which waits from now on. Wake the readers once the log has it.
  function add(self, line: string): Question
    self.last = self.last + 1
    local question: Question = { number = self.last, line = line, allowed = nil, words = "", answered = Poll.notifier() }
    self.waiting[#self.waiting + 1] = question
    return question
  end

  --- Takes `question` away, if it is there.
  function remove(self, question: Question)
    for i, one in ipairs(self.waiting) do
      if one == question then
        table.remove(self.waiting, i)
        return
      end
    end
  end

  --- Opens `confirm` for one program. It gives the questions that wait, and then each new one. A read at the offset of
  --- the last one gives the same again. After a write it starts again with those that still wait. `takes` takes what is written.
  function open(self, takes: function(data: string): (true) | (nil, Failure)): Directory.Open
    local seen = 0
    -- What is still to be given, and what the last read gave, at which offset.
    local left, gave = "", ""
    local gave_at = -1
    return {
      read = function(at: integer, count: integer): (string) | (nil, Failure)
        -- A read that was cancelled as the reply came did not get it, and its offset did not move.
        if at == gave_at then left = gave .. left end
        gave, gave_at = "", -1
        while left == "" do
          for _, question in ipairs(self.waiting) do
            if question.number > seen then
              seen = question.number
              left = left .. question.line
            end
          end
          if left == "" then
            local woken, why = self.grown:wait()
            if woken == nil then return nil, why end
          end
        end
        gave, gave_at = left:sub(1, count), at
        left = left:sub(count + 1)
        return gave
      end,
      write = function(data: string): (true) | (nil, Failure)
        seen, left, gave, gave_at = 0, "", "", -1
        return takes(data)
      end,
    }
  end
end

--- A text that waits for its turn.
local record Waiting
  --- The text, as valid UTF-8.
  text: string
  --- Who asks, "" if nobody said.
  from: string
  --- What `cons` reads: the answer alone.
  answer: Service.Log
  --- Why it gets no answer, if it was stopped before its turn.
  mut dropped?: string
end

--- Returns the line `number` of the log, about the text `turn`. `fields` has a name and a value in turn, in the order
--- that the line has them.
local function line_of(number: integer, turn: integer, kind: string, fields: {{Json.Value}}): (string) | (nil, Failure)
  -- Milliseconds are enough, and each line has all three digits of them.
  local now = Clock.now_ns()
  local at = Time.format_rfc3339((now // 1000000000) * 1000000000):gsub("Z$", (".%03dZ"):format((now // 1000000) % 1000))
  local parts: mut {string} = { ('{"line":%d,"turn":%d,"at":"%s","kind":"%s"'):format(number, turn, at, kind) }
  for _, field in ipairs(fields) do
    local name, why = Json.encode(field[1]!)
    if name == nil then return nil, why end
    local value, unsaid = Json.encode(field[2]!)
    if value == nil then return nil, unsaid end
    parts[#parts + 1] = name .. ":" .. value
  end
  return table.concat(parts, ",") .. "}\n"
end

--- The first text of a conversation.
local record First
  --- When it came.
  at: string
  --- Its first 200 characters.
  text: string
end

--- Returns the first text of the log that `part` reads ([`AgentService.first`]).
local function first_of(part: function(at: integer, count: integer): (string) | (nil, Failure)): First?
  local start, _ = part(0, 65536)
  while start ~= nil and start:find("\n", 1, true) == nil do
    local more, _ = part(#start, 1048576)
    if more == nil or more == "" then return nil end
    start = start .. more
  end
  local line = if start ~= nil then Json.decode_object(start:match("^[^\n]*")!) else nil end
  if line == nil then return nil end
  local at, text = Json.string_of(line["at"]), Json.string_of(line["text"]) or ""
  if at == nil then return nil end
  local ends = utf8.offset(text, 201)
  return { at = at, text = if ends ~= nil then text:sub(1, ends - 1) else text end }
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
  --- The number of the last text in the log.
  mut turn: integer
  --- The texts that wait for the answer before them.
  mut waiting: mut {Waiting}
  --- The task that goes through the texts, if there are any.
  mut worker?: Poll.Task
  --- The task that answers now.
  mut task?: Poll.Task
  --- Why the answer was ended from outside.
  mut halted?: string
  --- The answer to the last text of each name, with "" for `cons`.
  last: mut {string: Service.Log}
  --- How often the memory was cleared. An answer that began before the last time keeps nothing.
  mut clears: integer
  --- The questions that wait, by the ids of their calls.
  questions: mut {string: Question}
  --- The questions of all conversations.
  confirms: Confirms
  --- The messages between the agent and the tools of a machine.
  tools: ToolsFile.Pipe
  --- Whether it is being deleted, and takes no text.
  mut closing: boolean
  --- Why the last answer has no normal end.
  mut ending?: string
  --- The first text, once it was asked for.
  mut first?: First

  --- Adds a line to the log ([`line_of`]). With `saves`, it keeps the state in the same step.
  function put(self, kind: string, fields: {{Json.Value}}, saves?: boolean): (true) | (nil, Failure)
    local turn = if kind == "ask" then self.turn + 1 else self.turn end
    local line, unmade = line_of(self.lines + 1, turn, kind, fields)
    if line == nil then return nil, unmade end
    local state: string? = nil
    if saves == true then
      local text, unsaid = self:state()
      if text == nil then return nil, unsaid end
      state = text
    end
    local added, unadded = self.entry:append(line, state)
    if added == nil then return nil, unadded end
    self.lines, self.turn = self.lines + 1, turn
    return true
  end

  --- Ends what a service that was killed left: the answer in the middle, and the texts `waited`. All of it is in the log
  --- then, or nothing is and the next use of the conversation does it.
  function recover(self, ended: boolean, waited: {Json.Value}): (true) | (nil, Failure)
    if ended and #waited == 0 then return true end
    local lines: mut {string} = {}
    local turn = self.turn
    local function add(kind: string, fields: {{Json.Value}}): (true) | (nil, Failure)
      local line, why = line_of(self.lines + #lines + 1, turn, kind, fields)
      if line == nil then return nil, why end
      lines[#lines + 1] = line
      return true
    end
    if not ended then
      local put, unput = add("end", { { "why", ENDED } })
      if put == nil then return nil, unput end
    end
    for _, value in ipairs(waited) do
      local one = object(value)
      local from = Json.string_of(one["from"]) or ""
      local fields: mut {{Json.Value}} = { { "text", Json.string_of(one["text"]) or "" } }
      if from ~= "" then fields[#fields + 1] = { "by", from } end
      turn = turn + 1
      local put, unput = add("ask", fields)
      if put ~= nil then put, unput = add("end", { { "why", ENDED } }) end
      if put == nil then return nil, unput end
    end
    local state, unsaid = self:state()
    if state == nil then return nil, unsaid end
    local added, unadded = self.entry:extend(lines, state)
    if added == nil then return nil, unadded end
    self.lines, self.turn, self.ending = self.lines + #lines, turn, ENDED
    return true
  end

  --- Puts the text `text` of `from` in the log.
  function put_ask(self, text: string, from: string, saves: boolean): (true) | (nil, Failure)
    local fields: mut {{Json.Value}} = { { "text", text } }
    if from ~= "" then fields[#fields + 1] = { "by", from } end
    return self:put("ask", fields, saves)
  end

  --- Returns what is kept beside the log: the settings, the memory and the texts that wait.
  function state(self): (string) | (nil, Failure)
    local waiting: mut {Json.Value} = {}
    for _, one in ipairs(self.waiting) do
      waiting[#waiting + 1] = { text = one.text, from = one.from }
    end
    local settings: mut {string: Json.Value} = {}
    for name, value in pairs(self.settings) do
      settings[name] = value
    end
    local text, why = Json.encode({ settings = settings, memory = self.memory, waiting = Json.array(waiting) })
    if text == nil then return nil, why end
    return text
  end

  --- Returns what goes on, as `status` and `index` have it.
  function doing(self): string
    return if self.worker == nil then "idle" elseif next(self.questions) ~= nil then "waits" else "works" end
  end

  --- Returns its line of `index`.
  function summary(self): string
    local state = self:doing()
    local line: mut {string: Json.Value} = { id = self.entry.id, model = self.settings["model"] or "", dir = self.settings["dir"] or "", state = state }
    if state == "idle" and self.ending ~= nil then line["why"] = self.ending! end
    local first = self.first or first_of(function(at: integer, count: integer): (string) | (nil, Failure)
      return self.entry:part(at, count)
    end)
    self.first = first
    if first ~= nil then line["began"], line["text"] = first.at, first.text end
    return assert(Json.encode(line)) .. "\n"
  end

  --- Keeps what [`Talk.state`] returns.
  function save(self): (true) | (nil, Failure)
    local text, why = self:state()
    if text == nil then return nil, why end
    return self.entry:save(text)
  end
end

local record AgentService
  --- The questions that a `confirm` has. [`cosmic.agent.srv`] has one of its own.
  type Confirms = Confirms
  --- One of them.
  type Question = Question
  --- The first text of a conversation, as `index` has it.
  type First = First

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
    --- How many tokens the conversation has after the last request of the answer: what that request read and wrote. The
    --- other counts are sums over all requests, so they do not tell this. Only the model of that request has it.
    held?: integer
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
    --- Asks if the call `id` may go on, and waits for `allow` or `deny`. Returns nil and a Failure if the turn ends first.
    question: function(self: Turn, id: string, name: string, input: Json.Value): (Verdict) | (nil, Failure)
    --- Sends a message of MCP to the program that has the tools of the machine (`ID/mcp`), and waits for its answer. A
    --- message with no `id` gets an empty object. Returns nil and a Failure if no program has them, or if it goes away
    --- first.
    mcp: function(self: Turn, message: {string: Json.Value}): ({string: Json.Value}) | (nil, Failure)
    --- Returns the text as content blocks of the Messages API, with each image of `ID/files/` right after its link. Returns
    --- nil and a Failure if a file that the text links as an image is not one that a model takes ([`Attachment.new`]).
    content: function(self: Turn): ({Json.Value}) | (nil, Failure)
    --- Keeps an image that the agent has, such as one that a tool gave, in `ID/files/`. `block` is that image as
    --- a content block of the Messages API. Returns the Markdown link to it, for [`result`] or [`reply`].
    keep_image: function(self: Turn, block: {string: Json.Value}): (string) | (nil, Failure)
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

  --- Puts a question in the log, and waits for its answer.
  function question(self, id: string, name: string, input: Json.Value): (AgentService.Verdict) | (nil, Failure)
    local parts: mut {string} = {}
    local fields: {{Json.Value}} = { { "talk", self.id }, { "id", id }, { "name", name }, { "input", input } }
    for _, field in ipairs(fields) do
      local value, unsaid = Json.encode(field[2]!)
      if value == nil then return nil, unsaid end
      parts[#parts + 1] = '"' .. tostring(field[1]) .. '":' .. value
    end
    local confirms, questions = self.talk.confirms, self.talk.questions
    local question = confirms:add("{" .. table.concat(parts, ",") .. "}\n")
    questions[id] = question
    local _gone <close> = Defer.new(function()
      confirms:remove(question)
      if questions[id] == question then questions[id] = nil end
    end)
    local put, unput = self.talk:put("question", { { "id", id }, { "name", name }, { "input", input } })
    if put == nil then return nil, unput end
    confirms.grown:notify_all()
    while question.allowed == nil do
      local woken, why = question.answered:wait()
      if woken == nil then return nil, why end
    end
    local noted, unnoted = self.talk:put("decision", { { "id", id }, { "allowed", question.allowed == true } })
    if noted == nil then return nil, unnoted end
    return { allowed = question.allowed == true, words = question.words }
  end

  --- Sends a message to the tools of the machine.
  function mcp(self, message: Object): (Object) | (nil, Failure)
    return self.talk.tools:send(message)
  end

  --- Returns the text with its images.
  function content(self): ({Json.Value}) | (nil, Failure)
    return Linked.content(self.text, function(name: string): (string | false) | (nil, Failure)
      return self.talk.entry:read_file(name)
    end)
  end

  --- Keeps an image, and returns the link to it.
  function keep_image(self, block: Object): (string) | (nil, Failure)
    local source = object(block["source"])
    local bytes, garbled = Codec.unbase64(Json.string_of(source["data"]) or "")
    if bytes == nil then return nil, garbled end
    local id, undrawn = Rand.id()
    if id == nil then return nil, undrawn end
    local kind = (Json.string_of(source["media_type"]) or ""):match("^image/(%w+)$")
    if kind == nil then return nil, Failure.new("the block has no image") end
    local name = id .. "." .. kind
    local kept, unkept = self.talk.entry:write_file(name, bytes)
    if kept == nil then return nil, unkept end
    return Linked.link(name)
  end

  --- Puts what the answer used in the log.
  function usage(self, usage: AgentService.Usage): (true) | (nil, Failure)
    return self.talk:put("usage", AgentService.usage_fields(usage))
  end
end

--- Returns the line `number` of a log, as this module writes it. `fields` has the name and the value of each field after `kind`.
function AgentService.line(number: integer, turn: integer, kind: string, fields: {{Json.Value}}): (string) | (nil, Failure)
  return line_of(number, turn, kind, fields)
end

--- Returns the first text of a log, or nil if it has none. `part` returns at most `count` bytes of the log from the offset
--- `at`, "" at the end.
function AgentService.first(part: function(at: integer, count: integer): (string) | (nil, Failure)): AgentService.First?
  return first_of(part)
end

--- Returns the fields of a line `usage` of the log.
function AgentService.usage_fields(usage: AgentService.Usage): {{Json.Value}}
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
  add("held", usage.held)
  return fields
end

--- Returns the questions of a new `confirm`, with none in them.
function AgentService.confirms(): AgentService.Confirms
  local confirms: Confirms = { waiting = {}, last = 0, grown = Poll.notifier() }
  return confirms
end

--- Refuses a text that comes while the service ends.
local function refused_at_end(): (nil, Failure)
  return nil, Failure.new("the service ended")
end

--- Deletes the conversations in the database file `path` that never had a setting, a file, a text or a command that is kept.
--- `clone` made them, and nobody used them. No other program may have the database: [`AgentService.run`] takes the socket first.
local function sweep(path: string): (true) | (nil, Failure)
  local opened, why = Sqlite.open(path, { writable = true })
  if opened == nil then return nil, why end
  local db <close> = opened
  return db:run([[DELETE FROM entries WHERE state = '' AND archived = 0 AND NOT EXISTS (SELECT 1 FROM pieces WHERE entry = id)
    AND NOT EXISTS (SELECT 1 FROM files WHERE entry = id)]])
end

--- Returns the conversations of `agent`, which are kept in the database file `path`. Call it in [`Poll.run`]. Returns nil
--- and a Failure if the database cannot be opened.
function AgentService.new(agent: AgentService.Agent, path: string): (AgentService.Conversations) | (nil, Failure)
  --- The conversations that were used since the service began.
  local talks: mut {string: Talk} = {}
  local closed = false
  local confirms = AgentService.confirms()

  local function answered(talk: Talk, one: Waiting)
    talk.halted = nil
    local why: string? = nil
    -- The text leaves those that wait in the same step.
    local put, unput = talk:put_ask(one.text, one.from, true)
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
    talk.ending = if reason ~= nil then String.as_utf8(reason) else nil end
    if reason == nil then
      local _, _ = talk:put("end", {})
      one.answer:finish()
      return
    end
    local _, _ = talk:put("end", { { "why", String.as_utf8(reason) } })
    one.answer:finish(Failure.new(reason))
  end

  local function ask(talk: Talk, text: string, from: string): (Service.Log) | (nil, Failure)
    if closed then return refused_at_end() end
    if talk.closing then return nil, Failure.new(DELETED) end
    local used, unused = talk.entry:use()
    if used == nil then return nil, unused end
    local answer = Service.log()
    local one: Waiting = { text = String.as_utf8(text), from = from, answer = answer, dropped = nil }
    talk.waiting[#talk.waiting + 1] = one
    local saved, unsaved = talk:save()
    if saved == nil then
      table.remove(talk.waiting)
      return nil, unsaved
    end
    talk.last[from] = answer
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

  --- Takes `allow ID CALL` or `deny ID CALL WORDS`.
  local function decide(value: string, name: string): (true) | (nil, Failure)
    local at, id, words = value:match("^(%S+)%s+(%S+)%s*(.*)$")
    local talk = if at ~= nil then talks[at] else nil end
    local question = if talk ~= nil and id ~= nil then talk.questions[id] else nil end
    if talk == nil or id == nil or question == nil then
      return nil, Failure.new(name .. ": no call waits at '" .. value .. "'. Use " .. name .. " ID CALL")
    end
    talk.questions[id] = nil
    confirms:remove(question)
    question.allowed, question.words = name == "allow", words or ""
    question.answered:notify_all()
    return true
  end

  --- Ends what `talk` does, and deletes it.
  local function delete(talk: Talk): (true) | (nil, Failure)
    talk.closing = true
    halt(talk, DELETED)
    -- The worker still writes in the log.
    Poll.shielded(function()
      local worker = talk.worker
      if worker ~= nil then local _, _ = worker:join() end
    end)
    local gone, why = talk.entry:delete()
    if gone == nil then
      talk.closing = false
      return nil, why
    end
    talks[talk.entry.id] = nil
    talk.tools:drop(DELETED)
    return true
  end

  --- Changes the setting `name` of `talk`.
  local function set(talk: Talk, name: string, value: string): (true) | (nil, Failure)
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
    local before = talk.settings[name] or ""
    talk.settings[name] = String.as_utf8(setting)
    local saved, unsaved = talk:save()
    if saved == nil then
      talk.settings[name] = before
      return nil, unsaved
    end
    return true
  end

  --- Returns what `ctl` of `talk` takes.
  local function takes(talk: Talk): {string: Service.Take}
    local out: mut {string: Service.Take} = {
      stop = Service.bare(function(_: string): true
        halt(talk, STOPPED)
        return true
      end),
      clear = Service.bare(function(_: string): (true) | (nil, Failure)
        -- The answer that ends now can still try to remember something.
        local memory = talk.memory
        talk.clears, talk.memory = talk.clears + 1, ""
        local saved, unsaved = talk:save()
        if saved == nil then
          talk.clears, talk.memory = talk.clears - 1, memory
          return nil, unsaved
        end
        halt(talk, STOPPED)
        return true
      end),
      archive = Service.bare(function(_: string): (true) | (nil, Failure)
        return talk.entry:archive()
      end),
    }
    for _, setting in ipairs(SETTINGS) do
      out[setting] = function(value: string, name: string): (true) | (nil, Failure)
        return set(talk, name, value)
      end
    end
    return out
  end

  local function says(talk: Talk): string
    local out = talk.entry.id .. "\n"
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
    local talk: Talk = { entry = entry, settings = settings, memory = Json.string_of(kept["memory"]) or "", lines = Json.integer_of(last["line"]) or 0, turn = Json.integer_of(last["turn"]) or 0,
      waiting = {}, worker = nil, task = nil, halted = nil, last = {}, clears = 0, questions = {}, confirms = confirms, tools = ToolsFile.new(), closing = false,
      ending = Json.string_of(last["why"]), first = nil }
    assert(talk:recover(talk.lines == 0 or last["kind"] == "end", Json.array_of(kept["waiting"]) or {}))
    talks[entry.id] = talk
    -- `clone` made it just now. So it is in the listing at once, and the next start deletes it if it is still blank.
    if not entry.kept then assert(entry:keep()) end
    return talk
  end

  --- Returns the file that takes the texts of `from` and gives their answers.
  local function cons_of(talk: Talk, from: string): Service.At
    return Service.exchange(function(text: string): (Service.Log) | (nil, Failure)
      return ask(talk, text, from)
    end, function(): Service.Log? return talk.last[from] end)
  end

  local function files_of(talk: Talk): {string: Service.At}
    return {
      ctl = Service.control(function(): string return says(talk) end, takes(talk)),
      status = Service.file({ read = function(): string
        local status: Object = { state = talk:doing(), turn = talk.turn, waiting = #talk.waiting }
        return assert(Json.encode(status)) .. "\n"
      end }),
      cons = cons_of(talk, ""),
      as = Service.folder({}, {
        names = function(): {string}
          local names: mut {string} = {}
          for name in pairs(talk.last) do
            if name ~= "" then names[#names + 1] = name end
          end
          table.sort(names)
          return names
        end,
        find = function(name: string): Service.At return cons_of(talk, String.as_utf8(name)) end,
      }),
      mcp = Service.file({ mode = 0x180, open = function(how: Directory.How): (Directory.Open) | (nil, Failure)
        return talk.tools:open(how)
      end }),
      files = talk.entry:files(),
      log = Service.file(talk.entry:file()),
      event = Service.file(talk.entry:event("log")),
    }
  end

  --- The folder of the conversations, once it is open.
  local all: Service.At? = nil

  --- Returns the text of `index`.
  local function index(): (string) | (nil, Failure)
    local at = all!
    local names, unlisted = assert(at("", "")).names!()
    if names == nil then return nil, unlisted end
    local lines: mut {string} = {}
    for _, name in ipairs(names) do
      -- Only an id has a digit.
      if name:find("%d") == nil then continue end
      local line = ""
      local read, raised = pcall(function()
        -- This path loads it, if it was not deleted meanwhile.
        local _ = at(name .. "/ctl", "")
        local talk = talks[name]
        if talk == nil then return end
        local text = talk:summary()
        if not talk.closing then line = text end
      end)
      -- One that cannot be read does not hide the others.
      if not read then
        line = assert(Json.encode({ id = name, model = "", dir = "", state = "idle", why = String.as_utf8(tostring(raised)) })) .. "\n"
      end
      lines[#lines + 1] = line
    end
    return table.concat(lines)
  end

  local kept, why = Collection.open(path, function(entry: Collection.Entry): {string: Service.At}
    return files_of(talk_of(entry))
  end, { README = Service.readme(Readmes.SERVICE), index = Service.file({ read = index }), confirm = Service.file({ mode = 0x180, open = function(how: Directory.How): (Directory.Open) | (nil, Failure)
    local ctl, why = assert(Service.control(function(): string return "" end, { allow = decide, deny = decide })("", "")).open!(how)
    if ctl == nil then return nil, why end
    return confirms:open(assert(ctl.write))
  end }) }, function(entry: Collection.Entry): (true) | (nil, Failure)
    return delete(talk_of(entry))
  end)
  if kept == nil then return nil, why end
  all = kept.at
  -- If this fails, the next start does it.
  local _, _ = sweep(path)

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
