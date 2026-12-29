--- Auto mode for `cosmic agent` (`--auto`): the judge ([`cosmic.agent.judge`]) decides whether a session command may
--- connect to an ungranted host. The person is asked ([`cmd.cosmic.agent_ask`]) only when the judge is not sure. If
--- nobody can be asked, the connection is refused.
---
--- The judge also checks actions that the session's own process performs for a snippet that change external state: a
--- push, a pull request, or an MCP tool call ([`Judged.refusal`]). None of these prompt the person without auto mode,
--- so here the judge only holds the agent back. Because the session's own process holds the credentials, it asks the
--- judge.
---
--- A yes from the judge holds for that host and port only while the tool calls running when it was asked finish.
--- Later calls are judged again, even for the same code. Two limits apply: a program left running by an earlier call
--- can use a later call's yes for the same host, and an open connection stays open. A connection attempted while no
--- call is running goes to the person, whose answer holds until the session ends, as without the judge.
---
--- The process nearest the terminal asks the judge, as with prompts to the person. On Linux, that is the session's
--- starter outside the session's sandbox, so no command can answer for itself. Once the session identifies its
--- conversation ([`Auto.pipes`]), the starter reads it from the sessions database, which no command can write. It
--- trusts the session's own process for what the person said, because that process maintains the conversation. The
--- decision goes back to the session, which displays it and tells the model what was refused.
---
--- In a desktop browser tab, the page refuses a host and asks the person. The session's own program, where no snippet
--- runs, is the judge and replies to the page over a socket ([`Auto.serve`]).
---
--- A snippet's request to open a path to the sandbox goes out over the same pipes ([`cmd.cosmic.agent_grant`]), and
--- the reply comes back over them.

local Ask = require("cmd.cosmic.agent_ask")
local type Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Ip = require("cosmic.net.ip")
local Json = require("cosmic.json")
local Judge = require("cosmic.agent.judge")
local Poll = require("cosmic.poll")
local Sessions = require("cosmic.agent.sessions")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")
local sys = require("cosmic.sys")

--- Maximum consecutive and total refusals from the judge since the person's last message. After either limit, the
--- judge is not asked: the person decides, or if nobody is present, every host is refused. An agent refused that
--- often is acting on its own. When nobody is present, an unsure answer counts toward the total.
local REFUSED_IN_A_ROW <const> = 3
local REFUSED_IN_ALL <const> = 20

--- Maximum times the judge is asked while the same tool calls run.
local ASKED_AT_ONCE <const> = 64

--- Maximum distinct acts allowed in one session, because the judge reads them all, and maximum bytes of each act's
--- input it reads.
local MOST_DONE <const> = 200
local MOST_DONE_GIVEN <const> = 500

--- Maximum length in bytes of a line from a desktop, whether a request or the person's words.
local MOST_ASKED <const> = 4 << 20

--- Maximum bytes kept from the judge's reason.
local MOST_WHY <const> = 500

--- The judge's verdict for one act while the same tool calls run. `answer` is nil until the judge replies.
local record Kept
  mut answer?: Judge.Answer
  mut why: string
  --- Wakes connections waiting for the answer.
  told: Poll.Notifier
end

--- One answer, as it is shown and as the model reads it.
local record Note
  --- What was asked: "connect to pypi.org:443".
  does: string
  --- Whether the act was allowed.
  allowed: boolean
  why: string
end

--- The conversation and options for the judge.
local record Talk
  messages: {Json.Value}
  judge: Judge.Options
  --- Which of the person's words `messages` omits ([`Judge.Act`]).
  left_out?: string
  --- Records a judge request alongside the session's requests.
  keep?: function(request: Sessions.Request)
end

--- The judge of one session.
local class Judged
  --- Returns the current conversation, or nil and a failure if it cannot be read.
  mut talk: function(): (Talk) | (nil, Failure)
  --- Asks the person, or nil if nobody is present.
  person?: Ask.Asker
  --- Whether another program asks the person when the judge is unsure. When true, an unsure answer does not count as
  --- a refusal.
  asks_elsewhere: boolean
  --- Prefix for a note when the judge is unsure and `person` is nil.
  unsure_said: string
  --- Receives each answer from the judge once.
  mut note: function(note: Note)
  --- Cached answers at the current point in the conversation, keyed by act.
  mut kept: mut {string: Kept}
  --- Current point in the conversation, counted in messages. A running tool call adds none.
  mut place: integer
  --- Last reason reported at the current point in the conversation, keyed by act.
  mut noted: mut {string: string}
  --- Number of times the judge was asked at the current point in the conversation.
  mut asked: integer
  --- Count of the person's messages, and consecutive and total refusals since the last one.
  mut said: integer
  mut in_a_row: integer
  mut in_all: integer
  --- Asks the person at the terminal about an act the session itself does. Returns true for yes, false for no, or nil
  --- if the wait was cancelled.
  confirm?: function(does: string, given: string, why: string): boolean?
  --- Acts that [`Judged:refusal`] allowed in this session, including earlier runs.
  mut done: mut {Sessions.Allowed}
  --- Number of session messages from conversations the person had cleared ([`Judge.over`]).
  mut over: integer
  --- Records one more allowed act for a later run.
  keep: function(does: string, given: string): (true) | (nil, Failure)
  --- Held while [`Judged:refusal`] judges one act, so the next act sees its result.
  one: Poll.Lock

  --- Continues with a restarted session, keeping the refusal counts.
  function moves(self, talk: function(): (Talk) | (nil, Failure), note: function(note: Note))
    self.talk, self.note, self.place = talk, note, -1
  end

  --- Returns the judge's verdict for `does` with `given` ([`Judge.Act`]) for the running tool calls, or nil if the
  --- calling task was cancelled. When `each` is true, a yes applies only once and the next request is judged again.
  --- `unread` explains why only the person can judge the act.
  function judge(self, does: string, given?: string, each?: boolean, unread?: string): Kept?
    local key = does .. "\0" .. (given or "")
    local talk, talk_why = self.talk()
    local code = if talk ~= nil then Judge.running(talk.messages) else nil end
    local place = if talk ~= nil then #talk.messages else 0 end
    if place ~= self.place then
      self.place, self.kept, self.noted, self.asked = place, {}, {}, 0
      local said = if talk ~= nil then Judge.said(talk.messages) else self.said end
      if said ~= self.said then
        self.said, self.in_a_row, self.in_all = said, 0, 0
      end
    end
    local kept = self.kept
    local found = kept[key]
    if each == true and found ~= nil and found.answer == "yes" then
      found = nil
    end
    if found ~= nil and found.answer == nil then
      local woken, _ = found.told:wait()
      if not woken then return nil end
      -- If the earlier connection ended before the judge answered, ask again.
      if found.answer == nil then return self:judge(does, given, each, unread) end
    end
    if found == nil then
      local fresh: Kept = { why = "", told = Poll.notifier() }
      kept[key] = fresh
      local _settled <close> = Defer.new(function()
        if fresh.answer == nil then kept[key] = nil end
        fresh.told:notify_all()
      end)
      local act: Judge.Act = { does = does, given = given, done = self.done, code = code,
        left_out = if talk ~= nil then talk.left_out else nil end }
      local verdict: Judge.Verdict
      if talk == nil then
        verdict = { answer = "ask", why = "the conversation cannot be read: " .. tostring(talk_why), ns = 0 }
      elseif unread ~= nil then
        verdict = { answer = "ask", why = unread, ns = 0 }
      elseif self.in_a_row >= REFUSED_IN_A_ROW or self.in_all >= REFUSED_IN_ALL then
        verdict = { answer = "ask", why = "the judge refused too many times without a new user message", ns = 0 }
      elseif code == nil then
        verdict = { answer = "ask", why = "no tool call is running, so nothing shows what triggered this", ns = 0 }
      elseif self.asked >= ASKED_AT_ONCE then
        verdict = { answer = "ask", why = "these tool calls asked for too much at once", ns = 0 }
      else
        self.asked = self.asked + 1
        verdict = Judge.ask(talk.judge, talk.messages, act)
        local request, keep_request = verdict.request, talk.keep
        if request ~= nil and keep_request ~= nil then keep_request(request) end
        -- The connection ended and cancelled this task; discard the judge's answer.
        local here, _ = Clock.sleep(0)
        if here == nil then return nil end
        -- The conversation moved on meanwhile (a program left running by an earlier call can connect at any time), so
        -- the judge did not see all of it.
        local now, _ = self.talk()
        if now == nil or #now.messages ~= place then
          return self:judge(does, given, each, unread)
        end
      end
      if verdict.answer == "yes" then
        self.in_a_row = 0
      elseif verdict.answer == "no" then
        self.in_a_row = self.in_a_row + 1
        self.in_all = self.in_all + 1
      elseif self.person == nil and not self.asks_elsewhere and verdict.usage ~= nil then
        self.in_all = self.in_all + 1
      end
      fresh.why, fresh.answer = String.as_utf8(String.cut(verdict.why, MOST_WHY)), verdict.answer
      -- Do not cache an answer left open by a fault, so the next call can try again.
      if verdict.answer == "ask" and verdict.usage == nil then kept[key] = nil end
      -- Report each reason once, no matter how often a program retries.
      if (verdict.answer ~= "ask" or (self.person == nil and self.confirm == nil and not self.asks_elsewhere)) and self.noted[key] ~= fresh.why then
        self.noted[key] = fresh.why
        self.note({ does = act.does, allowed = verdict.answer == "yes",
          why = (if verdict.answer == "ask" then self.unsure_said else "" end) .. fresh.why })
      end
      found = fresh
    end
    return found
  end

  --- Returns whether a program may connect to `host` at `port`, for [`Child.Options.ask_connect`].
  function decide(self, host: string, port: integer): Child.Approval?
    local target = Ip.authority(host, port)
    local person = self.person
    if person ~= nil and person.answers[target] ~= nil then
      return if person.answers[target] == true then "once" else nil end
    end
    local found = self:judge("connect to " .. target)
    if found == nil or found.answer == "no" then return nil end
    if found.answer == "yes" then return "once" end
    if person == nil then return nil end
    local said = person:decide(host, port, found.why)
    if said ~= nil then self.in_a_row = 0 end
    return if said ~= nil then "once" else nil end
  end

  --- Returns why the running calls may not do `does` with `given`, for the model to read, or nil if they may do it
  --- once. When the judge is unsure, the model is told to ask the person, and the judge later reads the person's
  --- answer with the question. When `unread` explains why the judge cannot know what the act does, the judge is not
  --- asked.
  function refusal(self, does: string, given?: string, unread?: string): string?
    local taken, _ = self.one:acquire()
    if taken == nil then return "stopped" end
    local _ <close> = Defer.new(function() self.one:release() end)
    local talk, _ = self.talk()
    local over = if talk ~= nil then Judge.over(talk.messages) else self.over end
    -- Reset the list of allowed acts when the session is cleared.
    if over ~= self.over then self.done = {} end
    self.over = over
    if #self.done >= MOST_DONE then
      unread = "this session reached the limit of allowed actions"
    end
    local found = self:judge(does, given, true, unread)
    if found == nil then return "stopped" end
    local confirm = self.confirm
    local said: boolean? = nil
    if found.answer == "ask" and confirm ~= nil then
      said = confirm(does, given or "", found.why)
      if said == nil then return "stopped" end
      if said == false then return "the user did not allow you to " .. does end
      self.in_a_row = 0
    end
    if found.answer == "yes" or said == true then
      -- Record the act before it runs: if this run ends before recording it, the next run would assume it never
      -- happened.
      local kept = String.as_utf8(String.cut(given or "", MOST_DONE_GIVEN))
      if #(given or "") > MOST_DONE_GIVEN then kept = kept .. " (cut)" end
      local written, why = self.keep(does, kept)
      if written == nil then return "auto mode cannot record what it allowed: " .. tostring(why) end
      for _, each in ipairs(self.done) do
        if each.does == does and each.given == kept then
          each.times = each.times + 1
          return nil
        end
      end
      self.done[#self.done + 1] = { does = does, given = kept, times = 1 }
      return nil
    end
    if found.answer == "no" then
      return "auto mode refused to " .. does .. ": " .. found.why .. " Do it another way within what the user asked for, or " ..
        "tell them what you need."
    end
    if unread ~= nil then
      return "auto mode cannot judge whether you may " .. does .. ": " .. unread .. ". Do not try it again: tell the user, who can " ..
        "do it themselves, or let you do it without auto mode."
    end
    return "auto mode is not sure whether the user wants you to " .. does .. ": " .. found.why .. " Do not try again now. " ..
      "End your turn and ask the user, including the target and what you would send. Auto mode reads " ..
      "their answer with your question."
  end
end

--- Returns the person's `text` without the window name attached to quoted lines, which an agent may have chosen
--- (`quoted` in comment.js).
local function own_words(text: string): string
  return (("\n" .. text):gsub("(\n> [^\n]*)\n%([^\n]*%)", "%1"):sub(2))
end

--- Those of `said` that stand in `text`, one after the other, from the one with number `from` on, and the number after the last of
--- them. One that comes after another which `text` has is in no later text.
local function found_in(text: string, said: {string}, from: integer): ({string}, integer)
  local out: mut {string} = {}
  local place = 1
  for i = from, #said do
    local one = said[i] or ""
    local _, last = text:find(one, place, true)
    if one ~= "" and last ~= nil then
      out[#out + 1] = one
      place, from = last + 1, i + 1
    end
  end
  return out, from
end

--- Returns `messages` with only the person's words (preserving the message count) and whether some words may be
--- missing. When `said` is given by the page, it supplies the person's words and `messages` only gives their
--- positions; an entry in `said` that appears in no message did not reach the agent. Otherwise, the words come from
--- what `messages` attributes to the person. Words from the first `kept_before` messages, and what the agent says in
--- them, are dropped because they were read from the sessions database, which any program in the tab can write.
local function persons(messages: {Json.Value}, kept_before: integer, said?: {string}): ({Json.Value}, boolean)
  local out: mut {Json.Value} = {}
  local missing = false
  for _, one in ipairs(said or {}) do
    missing = missing or one == ""
  end
  local told = 1
  for at, item in ipairs(messages) do
    local message = Json.object_of(item) or {}
    local content = message["content"]
    if message["role"] ~= "user" then
      if at > kept_before then
        out[#out + 1] = item
        continue
      end
      local calls: mut {Json.Value} = {}
      for _, each in ipairs(Json.array_of(content) or {}) do
        if (Json.object_of(each) or {})["type"] ~= "text" then calls[#calls + 1] = each end
      end
      out[#out + 1] = { role = "assistant", content = Json.array(calls) }
      continue
    end
    local texts: mut {string} = {}
    if content is string then texts[1] = content end
    for _, each in ipairs(Json.array_of(content) or {}) do
      local text = Json.string_of((Json.object_of(each) or {})["text"])
      if text ~= nil then texts[#texts + 1] = text end
    end
    local blocks: mut {Json.Value} = {}
    for _, text in ipairs(texts) do
      if at <= kept_before then
        missing = true
        break
      end
      local words: {string} = { text }
      if said ~= nil then words, told = found_in(text, said, told) end
      for _, one in ipairs(words) do
        blocks[#blocks + 1] = { type = "text", text = own_words(one) }
      end
    end
    -- What somebody else wrote may have answered the agent.
    if #blocks == 0 and #texts > 0 then blocks[1] = { type = "text", text = "" } end
    out[#out + 1] = { role = "user", content = Json.array(blocks) }
  end
  return out, missing
end

local record Auto
  type Judged = Judged
  type Note = Note
  type Talk = Talk

  --- A request from a held session to its starter, which owns the terminal.
  record Request
    --- Request id referenced by the answer.
    n: integer
    --- Path and letters to open to the sandbox; empty for a question.
    path: string
    letters: string
    --- Question for the person and why the judge is unsure; empty for a path request.
    question: string
    why: string
  end

  --- State reported by a held session.
  record Said
    --- The session's id, once reported.
    mut id?: string
    --- Whether auto mode is on.
    mut auto: boolean
    --- Unanswered requests from the session, oldest first.
    requests: mut {Auto.Request}
    --- Ids of cancelled requests.
    cancelled: mut {integer}
  end

  --- Acts a session allowed, for its judge to weigh the next act.
  record Own
    --- Acts allowed so far ([`Sessions.allowed`]).
    done: mut {Sessions.Allowed}
    --- Records one more allowed act ([`Sessions.keep_allowed`]).
    keep: function(does: string, given: string): (true) | (nil, Failure)
    --- Asks the person ([`Judged.confirm`]), or nil if there is no terminal.
    confirm?: function(does: string, given: string, why: string): boolean?
  end

  --- The two pipes between a held session and its starter.
  record Pipes
    --- File descriptors passed to the session, keyed by their fd numbers in the session.
    fds: {integer: integer}
    --- Returns what the session has reported so far.
    said: function(): Said
    --- Sends the session a note.
    note: function(note: Note)
    --- Replies to request `n`. `refused` gives the reason it was denied, or nil if granted; `already` is true if it
    --- was granted earlier.
    answer: function(n: integer, refused?: string, already?: boolean)
    --- Waits until the session may have sent data. Returns false if the wait was cancelled.
    wait: function(): boolean
    --- Closes both pipes after the session ends or fails to start.
    release: function()
  end

  --- A held session's side of the pipes.
  record Held
    --- Reports this session's `id` to the starter.
    say: function(id: string)
    --- Reports whether auto mode is on or off.
    auto: function(on: boolean)
    --- Returns notes received since the last call.
    notes: function(): {Note}
    --- Asks to open `path` with `letters` and waits for the reply. Returns the refusal reason, or nil if it will be
    --- opened when the session restarts.
    request: function(path: string, letters: string): string?
    --- Asks the person `question` on the starter's terminal with reason `why`. Returns nil if the wait was cancelled.
    confirm: function(question: string, why: string): boolean?
    --- Returns whether a path was opened, meaning the session must end so the starter can restart it.
    opened: function(): boolean
  end
end

--- File descriptor numbers in a held session for the pipe that reports its id and auto-mode state, and the pipe that
--- delivers notes. Chosen beside [`Auth.KEYS_FD`], above what a run opens itself.
local ID_FD <const> = 201
local NOTES_FD <const> = 202

--- Returns a judge for the conversation from `talk`. `note` receives its answers, and `person` is asked when the
--- judge is unsure. Pass `own` to judge acts the session itself does ([`Judged:refusal`]), and `asks_elsewhere` for a
--- judge used by [`Auto.serve`].
function Auto.new(talk: function(): (Talk) | (nil, Failure), note: function(note: Note), person?: Ask.Asker, own?: Auto.Own, asks_elsewhere?: boolean): Judged
  local now: Talk? = nil
  if own ~= nil then now = (talk()) end
  return { talk = talk, note = note, person = person, asks_elsewhere = asks_elsewhere == true, kept = {}, noted = {}, place = 0, asked = 0, said = 0, in_a_row = 0, in_all = 0,
    confirm = if own ~= nil then own.confirm else nil end,
    unsure_said = if own ~= nil then "not sure; the agent will ask you: " else "not sure, and nobody to ask: " end,
    done = if own ~= nil then own.done else {} end, over = if now ~= nil then Judge.over(now.messages) else 0 end, one = Poll.lock("auto mode judges in a task"),
    keep = if own ~= nil then own.keep else function(_: string, _: string): (true) | (nil, Failure) return true end end }
end

--- Creates the pipes for a held session about to start, with auto mode set to `auto`.
function Auto.pipes(auto: boolean): (Auto.Pipes) | (nil, Failure)
  local up, up_why = sys.pipe()
  if up == nil then return nil, Failure.new("auto mode: " .. tostring(up_why)) end
  local down, down_why = sys.pipe()
  if down == nil then
    local _, _ = sys.close(up.reader)
    local _, _ = sys.close(up.writer)
    return nil, Failure.new("auto mode: " .. tostring(down_why))
  end
  -- Neither process ever waits for the other.
  for _, fd in ipairs({ up.reader, down.writer, down.reader }) do
    local set, why = sys.set_nonblocking(fd, true)
    if not set then return nil, Failure.new("auto mode: " .. tostring(why)) end
  end
  local rest = ""
  local said: Auto.Said = { auto = auto, requests = {}, cancelled = {} }
  return {
    fds = { [ID_FD] = up.writer, [NOTES_FD] = down.reader },
    said = function(): Auto.Said
      while true do
        local chunk, _ = sys.read(up.reader, 4096)
        if chunk == nil or chunk == "" then break end
        rest = rest .. chunk
      end
      for line in rest:gmatch("([^\n]*)\n") do
        if line == "on" or line == "off" then
          said.auto = line == "on"
        elseif said.id == nil and line:sub(1, 8) == "session " and Sessions.is_id(line:sub(9)) then
          said.id = line:sub(9)
        else
          local read, _ = Json.decode_object(line)
          local fields = read or {}
          local n = fields["n"]
          if n is integer and fields["cancelled"] == true then
            said.cancelled[#said.cancelled + 1] = n
          elseif n is integer then
            local request: Auto.Request = { n = n, path = Json.string_of(fields["path"]) or "",
              letters = Json.string_of(fields["letters"]) or "", question = Json.string_of(fields["question"]) or "",
              why = Json.string_of(fields["why"]) or "" }
            said.requests[#said.requests + 1] = request
          end
        end
      end
      rest = rest:match("[^\n]*$") or ""
      return said
    end,
    note = function(note: Note)
      local text = assert(Json.encode({ does = note.does, allowed = note.allowed, why = note.why }))
      local _, _ = sys.write(down.writer, text .. "\n")
    end,
    answer = function(n: integer, refused?: string, already?: boolean)
      local fields: mut {string: Json.Value} = { n = n }
      if refused ~= nil then fields["refused"] = String.as_utf8(refused) end
      if already == true then fields["already"] = true end
      local _, _ = sys.write(down.writer, assert(Json.encode(fields)) .. "\n")
    end,
    wait = function(): boolean
      -- A host question may have already read incoming data, so recheck every second.
      local _, _ = Poll.readable(up.reader, Clock.seconds(1))
      local here, _ = Clock.sleep(0)
      return here ~= nil
    end,
    release = function()
      for _, fd in ipairs({ up.reader, up.writer, down.reader, down.writer }) do
        local _, _ = sys.close(fd)
      end
    end,
  }
end

--- Returns the pipe handles for this process when started as a held session with [`Auto.pipes`].
function Auto.held(): Auto.Held
  local rest = ""
  local came: mut {Note} = {}
  local asked = 0
  local answers: mut {integer: string} = {}
  local opened = false
  local paths: mut {integer: boolean} = {}
  local function take()
    while true do
      local chunk, _ = sys.read(NOTES_FD, 65536)
      if chunk == nil or chunk == "" then break end
      rest = rest .. chunk
    end
    for line in rest:gmatch("([^\n]*)\n") do
      local read, _ = Json.decode_object(line)
      local fields = read or {}
      local n = fields["n"]
      if n is integer then
        answers[n] = Json.string_of(fields["refused"]) or ""
        if fields["refused"] == nil and fields["already"] == nil and paths[n] == true then
          opened = true
        end
      else
        local note: Note = { does = Json.string_of(fields["does"]) or "", allowed = fields["allowed"] == true,
          why = Json.string_of(fields["why"]) or "" }
        came[#came + 1] = note
      end
    end
    rest = rest:match("[^\n]*$") or ""
  end
  --- Sends one question and waits for the reply. Returns "" for yes, the refusal reason otherwise, or nil if the wait
  --- was cancelled.
  local function ask(fields: mut {string: Json.Value}, opens: boolean): string?
    asked = asked + 1
    local n = asked
    if opens then paths[n] = true end
    fields["n"] = n
    local text, bad = Json.encode(fields)
    if text == nil then return "the request could not be sent: " .. tostring(bad) end
    -- Notify the starter on cancel so its terminal does not show an abandoned question.
    local function gone(): string?
      local _, _ = sys.write(ID_FD, assert(Json.encode({ n = n, cancelled = true })) .. "\n")
      return nil
    end
    local sent, why = sys.write(ID_FD, text .. "\n")
    if sent ~= #text + 1 then return "the request could not be sent: " .. tostring(why) end
    while answers[n] == nil do
      -- Another request's wait may have read this one's answer.
      local ready, wait_why = Poll.readable(NOTES_FD, Clock.ms(200))
      if ready == nil and wait_why.kind ~= "timeout" then return gone() end
      local here, _ = Clock.sleep(0)
      if here == nil then return gone() end
      take()
    end
    return answers[n]
  end
  return {
    request = function(path: string, letters: string): string?
      local said = ask({ path = path, letters = letters }, true)
      return if said == nil then "stopped" elseif said == "" then nil else said end
    end,
    confirm = function(question: string, why: string): boolean?
      local said = ask({ question = question, why = why }, false)
      return if said == nil then nil else said == "" end
    end,
    opened = function(): boolean
      take()
      return opened
    end,
    say = function(id: string)
      local _, _ = sys.write(ID_FD, "session " .. id .. "\n")
    end,
    auto = function(on: boolean)
      local _, _ = sys.write(ID_FD, (if on then "on" else "off" end) .. "\n")
    end,
    notes = function(): {Note}
      take()
      local out = came
      came = {}
      return out
    end,
  }
end

--- Serves requests from a desktop page on `conn` until it closes. Replies to each line
--- `{"n": 1, "does": "connect to a.example:443"}` with `{"n": 1, "answer": "yes", "why": "..."}`, handling multiple
--- requests concurrently. `talk` supplies the session's conversation.
---
--- After a line `{"tells": true}`, the page sends what the person wrote as `{"said": "..."}` before the agent
--- receives it, and only those strings count as the person's words regardless of the messages. An empty string marks
--- input that cannot be read without the agent's words. A line `{"n": 1, "gone": true}` cancels that request. The
--- judge is not asked when none of the person's words are available. The first `kept_before` messages come from an
--- earlier run and do not count either. `note` receives each yes and no once.
function Auto.serve(conn: Stream.Duplex, kept_before: integer, talk: function(): (Talk) | (nil, Failure), note: function(note: Note))
  local said: mut {string} = {}
  local tells = false
  local judged = Auto.new(function(): (Talk) | (nil, Failure)
    local now, why = talk()
    if now == nil then return nil, why end
    local messages, missing = persons(now.messages, kept_before, if tells then said else nil end)
    return { ...now, messages = messages, left_out = if missing then "user messages from before this session resumed or in reply to the agent's questions" else nil end }
  end, note, nil, nil, true)
  local writing = Poll.lock("auto mode answers in a task")
  local running: mut {integer: Poll.Task} = {}
  local _ <close> = Defer.new(function()
    for _, task in pairs(running) do
      -- Not killed: the task that runs this may be cancelled itself.
      task:cancel()
    end
  end)
  local lines = Stream.lines(conn, MOST_ASKED)
  while true do
    local line = lines:next()
    if not (line is string) then return end
    local asked, _ = Json.decode_object(line)
    if asked == nil then return end
    local n, does, words = asked["n"], asked["does"], asked["said"]
    if asked["tells"] == true then
      tells = true
      continue
    end
    if words is string then
      said[#said + 1] = words
      continue
    end
    if not (n is integer) then return end
    if asked["gone"] == true then
      local task = running[n]
      if task ~= nil then task:cancel() end
      continue
    end
    if not (does is string) then return end
    running[n] = Poll.spawn(function()
      local now, _ = judged.talk()
      local found: Kept? = if now ~= nil and Judge.said(now.messages) == 0 then
        { answer = "ask", why = "it has no messages from you to judge by", told = Poll.notifier() }
        else judged:judge(does) end
      if found ~= nil then
        local taken = writing:acquire()
        if taken ~= nil then
          local _, _ = conn:write(assert(Json.encode({ n = n, answer = found.answer or "ask", why = found.why })) .. "\n")
          writing:release()
        end
      end
      running[n] = nil
    end)
  end
end

return Auto
