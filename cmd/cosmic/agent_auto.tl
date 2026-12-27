--- Auto mode of `cosmic agent` (`--auto`): the judge ([`cosmic.agent.judge`]) says whether a command of the session may
--- connect to a host that no grant names, and the person is asked ([`cmd.cosmic.agent_ask`]) only where it is not sure.
--- Where nobody can be asked, such a connection is refused.
---
--- It also judges what the session's own process does for a snippet that changes something elsewhere: a push, a pull
--- request, a call of an MCP tool ([`Judged.refusal`]). None of these asks the person without auto mode, so here the
--- judge only holds the agent back. That process holds the credentials, so it is the one that asks.
---
--- The judge's yes holds for that host and port while the tool calls run that were running as it was asked: the next
--- ones are judged anew, the same code too. What it does not cover: a program that an earlier call left running may use
--- the yes of a later one for the same host, and a connection that is open stays open. A connection that comes while no
--- call runs is the person's to answer. The person's answer holds until the session ends, as without the judge.
---
--- The process that asks is the one nearest the terminal, as for the person: on Linux the session's starter, outside
--- the session's sandbox, so no command can answer for itself. It reads the conversation in the sessions database, which
--- no command can write, once the session said which one is its own ([`Auto.pipes`]): it trusts the session's own process
--- for what the person said, as that process keeps the conversation. What was answered goes back to the session, which
--- shows it and tells the model what was refused.
---
--- On a desktop in a browser tab the page is what refuses a host and asks the person, and the session's own program, which no
--- snippet runs in, is the judge: it answers the page at a socket ([`Auto.serve`]).
---
--- By the same pipes a snippet's request to open a path to the sandbox goes out ([`cmd.cosmic.agent_grant`]), and its
--- answer comes back.

local Ask = require("cmd.cosmic.agent_ask")
local type Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Ip = require("internal.cosmic.ip")
local Json = require("cosmic.json")
local Judge = require("cosmic.agent.judge")
local Poll = require("cosmic.poll")
local type Sessions = require("cosmic.agent.sessions")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")
local sys = require("cosmic.sys")

--- How many times in a row, and in all, the judge may refuse since the person last wrote. After that it is not asked:
--- the person decides, and where nobody is there every host is refused. An agent that is refused so often is on a way of
--- its own. Where nobody is there, an answer that is not sure counts among all.
local REFUSED_IN_A_ROW <const> = 3
local REFUSED_IN_ALL <const> = 20

--- How many times the judge is asked while the same tool calls run.
local ASKED_AT_ONCE <const> = 64

--- How many different acts are allowed in one session, as the judge reads them all, and how many bytes of what each was
--- given it reads.
local MOST_DONE <const> = 200
local MOST_DONE_GIVEN <const> = 500

--- The most bytes of a line that a desktop asks by, or tells the person's words by.
local MOST_ASKED <const> = 4 << 20

--- The most of the judge's reason that is kept, in bytes.
local MOST_WHY <const> = 500

--- What the judge says of one act while the same tool calls run; nil until it has answered.
local record Kept
  mut answer?: Judge.Answer
  mut why: string
  --- Wakes the connections that wait for it.
  told: Poll.Notifier
end

--- One answer, as it is shown and as the model reads it.
local record Note
  --- What was asked: "connect to pypi.org:443".
  does: string
  --- Whether it was let by.
  allowed: boolean
  why: string
end

--- The conversation, and what the judge asks with.
local record Talk
  messages: {Json.Value}
  judge: Judge.Options
  --- What of the person's words the messages lack ([`Judge.Act`]).
  left_out?: string
  --- Keeps a request of the judge's with those of the session.
  keep?: function(request: Sessions.Request)
end

--- The judge of one session.
local class Judged
  --- The conversation as it stands, nil and why where it cannot be read.
  mut talk: function(): (Talk) | (nil, Failure)
  --- Asks the person; nil where nobody is there.
  person?: Ask.Asker
  --- Whether another program asks the person where the judge is not sure, which counts as no refusal then.
  asks_elsewhere: boolean
  --- What a note begins with where the judge is not sure and `person` is nil.
  unsure_said: string
  --- Hears each answer of the judge once.
  mut note: function(note: Note)
  --- What was answered at this place of the conversation, by the act.
  mut kept: mut {string: Kept}
  --- That place: how many messages there are. A tool call that runs adds none.
  mut place: integer
  --- The reason that was last told there, by the act.
  mut noted: mut {string: string}
  --- How often the judge was asked there.
  mut asked: integer
  --- How many messages the person had written, and what was refused since.
  mut said: integer
  mut in_a_row: integer
  mut in_all: integer
  --- Asks the person about an act the session itself does, where they are at its terminal: true for yes, false for no,
  --- nil where the wait was cancelled.
  confirm?: function(does: string, given: string, why: string): boolean?
  --- What [`Judged:refusal`] let by in the session, also in an earlier run of it.
  mut done: mut {Sessions.Allowed}
  --- How many messages of the session were of talks that the person had cleared then ([`Judge.over`]).
  mut over: integer
  --- Keeps one more of it for a later run.
  keep: function(does: string, given: string): (true) | (nil, Failure)
  --- Held while one act is judged by [`Judged:refusal`], so that the next is judged with it.
  one: Poll.Lock

  --- Goes on with a session that was started again: what was refused still counts.
  function moves(self, talk: function(): (Talk) | (nil, Failure), note: function(note: Note))
    self.talk, self.note, self.place = talk, note, -1
  end

  --- What the judge says of `does` with `given` ([`Judge.Act`]), which the calls that run now would do: nil where the
  --- task that asks was cancelled. Where `each`, a yes is for this one time alone, and the next is judged anew. `unread`
  --- says why nobody can judge it but the person.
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
      -- One whose connection ended before the judge answered is asked anew.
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
        verdict = { answer = "ask", why = "the judge refused too often to be asked again before the user writes", ns = 0 }
      elseif code == nil then
        verdict = { answer = "ask", why = "no tool call runs, so nothing shows what does it", ns = 0 }
      elseif self.asked >= ASKED_AT_ONCE then
        verdict = { answer = "ask", why = "these tool calls asked for too much at once", ns = 0 }
      else
        self.asked = self.asked + 1
        verdict = Judge.ask(talk.judge, talk.messages, act)
        local request, keep_request = verdict.request, talk.keep
        if request ~= nil and keep_request ~= nil then keep_request(request) end
        -- Cancelled, as the connection ended: what the judge said then is no answer.
        local here, _ = Clock.sleep(0)
        if here == nil then return nil end
        -- The conversation went on meanwhile, as a program that an earlier call left running may connect at any time: the
        -- judge did not see all of it.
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
      -- What a fault left open may be answered the next time.
      if verdict.answer == "ask" and verdict.usage == nil then kept[key] = nil end
      -- Each is told once, however often a program tries again.
      if (verdict.answer ~= "ask" or (self.person == nil and self.confirm == nil and not self.asks_elsewhere)) and self.noted[key] ~= fresh.why then
        self.noted[key] = fresh.why
        self.note({ does = act.does, allowed = verdict.answer == "yes",
          why = (if verdict.answer == "ask" then self.unsure_said else "" end) .. fresh.why })
      end
      found = fresh
    end
    return found
  end

  --- Whether a program may connect to `host` at `port`, as [`Child.Options.ask_connect`] asks.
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

  --- Why the calls that run may not do `does` with `given`, for the model to read; nil where they may, this once. Where
  --- the judge is not sure, the model is told to ask the person, whose answer the judge then reads with the question. Where `unread` says why the
  --- judge cannot know what it does, it is not asked.
  function refusal(self, does: string, given?: string, unread?: string): string?
    local taken, _ = self.one:acquire()
    if taken == nil then return "stopped" end
    local _ <close> = Defer.new(function() self.one:release() end)
    local talk, _ = self.talk()
    local over = if talk ~= nil then Judge.over(talk.messages) else self.over end
    -- The session forgot what it let by as it was cleared.
    if over ~= self.over then self.done = {} end
    self.over = over
    if #self.done >= MOST_DONE then
      unread = "it allowed too much in this session to weigh one act more"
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
      -- Kept before it is made: what a run that ends here made unkept, the next would take for not made.
      local kept = String.as_utf8(String.cut(given or "", MOST_DONE_GIVEN))
      if #(given or "") > MOST_DONE_GIVEN then kept = kept .. " (cut)" end
      local written, why = self.keep(does, kept)
      if written == nil then return "auto mode cannot keep what it allowed: " .. tostring(why) end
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
    return "auto mode is not sure whether the user wants you to " .. does .. ": " .. found.why .. " Do not try it again now: " ..
      "end your turn, and ask the user whether you may, with the target and what you would send in the question: auto mode reads " ..
      "their answer together with it."
  end
end

--- `text`, the person's, without the name of the window that words they quote come from, which an agent may have chosen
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

--- `messages` with the person's words alone, as many as before, and whether some may be missing. Where the page tells them, these are `said`, of
--- which the messages show the place alone: one that no message has did not go to the agent. Else they are what the messages say in the
--- person's name. What the first `kept_before` say so goes, and what the agent says in them, as they were read from the sessions database, which each program in the tab can write.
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

  --- What a held session asks its starter, which the terminal belongs to.
  record Request
    --- What its answer names.
    n: integer
    --- A path to open to its sandbox, and the letters; empty for a question.
    path: string
    letters: string
    --- What it asks the person, and why the judge is not sure; empty for a path.
    question: string
    why: string
  end

  --- What a held session said of itself.
  record Said
    --- Its id, once it said it.
    mut id?: integer
    --- Whether auto mode is on.
    mut auto: boolean
    --- What it asked to have opened and got no answer about, the first of it first.
    requests: mut {Auto.Request}
    --- The numbers of those it waits for no more.
    cancelled: mut {integer}
  end

  --- What a session let by, for its judge to weigh the next act with.
  record Own
    --- All of it so far ([`Sessions.allowed`]).
    done: mut {Sessions.Allowed}
    --- Keeps one more ([`Sessions.keep_allowed`]).
    keep: function(does: string, given: string): (true) | (nil, Failure)
    --- Asks the person ([`Judged.confirm`]); nil where they are at no terminal.
    confirm?: function(does: string, given: string, why: string): boolean?
  end

  --- The two pipes between a held session and its starter.
  record Pipes
    --- The descriptors the session is started with, by their numbers there.
    fds: {integer: integer}
    --- What the session said up to now.
    said: function(): Said
    --- Sends the session a note.
    note: function(note: Note)
    --- Answers its request `n`: `refused` says why it is not opened, nil that it is, and `already` that it was before.
    answer: function(n: integer, refused?: string, already?: boolean)
    --- Waits until it may have said something; false where the wait was cancelled.
    wait: function(): boolean
    --- Closes both pipes, once the session has ended or could not start.
    release: function()
  end

  --- What a held session does with them.
  record Held
    --- Says which session this is.
    say: function(id: integer)
    --- Says that auto mode is on or off.
    auto: function(on: boolean)
    --- The notes since the last call.
    notes: function(): {Note}
    --- Asks to have `path` opened, and waits for the answer: why it is not; nil where it is, once the session starts
    --- again.
    request: function(path: string, letters: string): string?
    --- Asks the person `question` by the starter's terminal, and says why: nil where the wait was cancelled.
    confirm: function(question: string, why: string): boolean?
    --- Whether something was opened: the session is to end, and is started again.
    opened: function(): boolean
  end
end

--- The numbers in a held session of the pipe it says its id by, and whether auto mode is on, and of the one its notes come by: beside
--- [`Auth.KEYS_FD`], above what a run opens itself.
local ID_FD <const> = 201
local NOTES_FD <const> = 202

--- The judge of a session whose conversation is `talk`'s: `note` hears its answers, `person` is asked where it is not
--- sure. `own` is for a judge of what the session itself does ([`Judged:refusal`]), and `asks_elsewhere` for one that
--- [`Auto.serve`] answers with.
function Auto.new(talk: function(): (Talk) | (nil, Failure), note: function(note: Note), person?: Ask.Asker, own?: Auto.Own, asks_elsewhere?: boolean): Judged
  local now: Talk? = nil
  if own ~= nil then now = (talk()) end
  return { talk = talk, note = note, person = person, asks_elsewhere = asks_elsewhere == true, kept = {}, noted = {}, place = 0, asked = 0, said = 0, in_a_row = 0, in_all = 0,
    confirm = if own ~= nil then own.confirm else nil end,
    unsure_said = if own ~= nil then "not sure, so the agent is to ask you: " else "not sure, and nobody to ask: " end,
    done = if own ~= nil then own.done else {} end, over = if now ~= nil then Judge.over(now.messages) else 0 end, one = Poll.lock("auto mode judges in a task"),
    keep = if own ~= nil then own.keep else function(_: string, _: string): (true) | (nil, Failure) return true end end }
end

--- Makes the pipes for a session about to be started held, auto mode on or not.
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
        elseif said.id == nil and line:find("^%d+$") ~= nil then
          said.id = math.tointeger(tonumber(line))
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
      -- A question about a host may have read what came: looked at again each second.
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

--- The pipes of this process, a session started held with [`Auto.pipes`].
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
  --- Sends one question, and waits for its answer: "" for yes, else why not; nil where the wait was cancelled.
  local function ask(fields: mut {string: Json.Value}, opens: boolean): string?
    asked = asked + 1
    local n = asked
    if opens then paths[n] = true end
    fields["n"] = n
    local text, bad = Json.encode(fields)
    if text == nil then return "the request could not be sent: " .. tostring(bad) end
    -- The starter's terminal shows no question that nobody waits for.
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
    say = function(id: integer)
      local _, _ = sys.write(ID_FD, tostring(id) .. "\n")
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

--- Answers what the page of a desktop asks at `conn`, until it ends: each line `{"n": 1, "does": "connect to a.example:443"}`
--- with `{"n": 1, "answer": "yes", "why": "..."}`, and more than one at a time. `talk` is the session's. After a line
--- `{"tells": true}` the page says what the person wrote, `{"said": "..."}`, before the agent gets it, and that alone is their word, whatever
--- the messages say. It is empty where they said what is not to be had without the agent's words. A line `{"n": 1, "gone": true}` says that nobody waits for that any more. The judge is not
--- asked where no word of the person's is at hand. The first `kept_before` messages come from an earlier run, and count for nothing too; `note` hears each yes and no once.
function Auto.serve(conn: Stream.Duplex, kept_before: integer, talk: function(): (Talk) | (nil, Failure), note: function(note: Note))
  local said: mut {string} = {}
  local tells = false
  local judged = Auto.new(function(): (Talk) | (nil, Failure)
    local now, why = talk()
    if now == nil then return nil, why end
    local messages, missing = persons(now.messages, kept_before, if tells then said else nil end)
    return { ...now, messages = messages, left_out = if missing then "words of the person, from before this session was taken up again or in an answer to a question of the agent" else nil end }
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
        { answer = "ask", why = "it has no words of yours at hand that it can go by", told = Poll.notifier() }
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
