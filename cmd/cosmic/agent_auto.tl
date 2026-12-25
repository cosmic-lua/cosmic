--- Auto mode of `cosmic agent` (`--auto`): the judge ([`cosmic.agent.judge`]) says whether a command of the session may
--- connect to a host that no grant names, and the person is asked ([`cmd.cosmic.agent_ask`]) only where it is not sure.
--- Where nobody can be asked, such a connection is refused.
---
--- The judge's yes holds for that host and port in the code that ran as it was asked: another snippet is judged anew. (A
--- connection that is open stays open, and what a program left running does through it is not judged.) The person's
--- answer holds until the session ends, as without the judge.
---
--- The process that asks is the one nearest the terminal, as for the person: on Linux the session's starter, outside
--- the session's sandbox, so the session cannot answer for itself. It reads the conversation in the sessions database,
--- which no command can write, once the session said which one is its own ([`Auto.pipes`]). What was answered goes back to
--- the session, which shows it and tells the model what was refused.

local Ask = require("cmd.cosmic.agent_ask")
local type Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Ip = require("internal.cosmic.ip")
local Json = require("cosmic.json")
local Judge = require("cosmic.agent.judge")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")

--- How many times in a row, and in all, the judge may refuse before the person decides instead: an agent that is refused
--- so often is on a way of its own.
local REFUSED_IN_A_ROW <const> = 3
local REFUSED_IN_ALL <const> = 20

--- What the judge says of one target in one piece of code; nil until it has answered.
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
end

--- The judge of one session.
local class Judged
  --- The conversation as it stands, nil and why where it cannot be read.
  talk: function(): (Talk) | (nil, Failure)
  --- Asks the person; nil where nobody is there.
  person?: Ask.Asker
  --- Hears each answer of the judge once.
  note: function(note: Note)
  --- What was answered, by the target and the code.
  kept: mut {string: Kept}
  mut in_a_row: integer
  mut in_all: integer

  --- Whether a program may connect to `host` at `port`, as [`Child.Options.ask_connect`] asks.
  function decide(self, host: string, port: integer): Child.Approval?
    local target = Ip.authority(host, port)
    local person = self.person
    if person ~= nil and person.answers[target] ~= nil then
      return if person.answers[target] == true then "once" else nil end
    end
    local talk, talk_why = self.talk()
    local code = if talk ~= nil then Judge.running(talk.messages) else nil end
    local key = target .. "\0" .. (code or "")
    local found = self.kept[key]
    while found ~= nil and found.answer == nil do
      local woken, _ = found.told:wait()
      if not woken then return nil end
      -- One whose connection ended before the judge answered is asked anew.
      if found.answer == nil then found = self.kept[key] end
    end
    if found == nil then
      local fresh: Kept = { why = "", told = Poll.notifier() }
      self.kept[key] = fresh
      local _settled <close> = Defer.new(function()
        if fresh.answer == nil then self.kept[key] = nil end
        fresh.told:notify_all()
      end)
      local act: Judge.Act = { does = "connect to " .. target, code = code }
      local verdict: Judge.Verdict
      if talk == nil then
        verdict = { answer = "ask", why = "the conversation cannot be read: " .. tostring(talk_why), ns = 0 }
      elseif self.in_a_row >= REFUSED_IN_A_ROW or self.in_all >= REFUSED_IN_ALL then
        verdict = { answer = "ask", why = "the judge refused too often to be asked again", ns = 0 }
      else
        verdict = Judge.ask(talk.judge, talk.messages, act)
        -- Cancelled, as the connection ended: what the judge said then is no answer.
        local here, _ = Clock.sleep(0)
        if here == nil then return nil end
      end
      if verdict.answer == "yes" then
        self.in_a_row = 0
      elseif verdict.answer == "no" then
        self.in_a_row = self.in_a_row + 1
        self.in_all = self.in_all + 1
      end
      fresh.why, fresh.answer = verdict.why, verdict.answer
      -- What a fault left open may be answered the next time.
      if verdict.answer == "ask" and verdict.usage == nil then self.kept[key] = nil end
      if verdict.answer ~= "ask" or person == nil then
        self.note({ does = act.does, allowed = verdict.answer == "yes",
          why = (if verdict.answer == "ask" then "not sure, and nobody to ask: " else "" end) .. verdict.why })
      end
      found = fresh
    end
    if found.answer == "yes" then return "once" end
    if found.answer == "no" or person == nil then return nil end
    local said = person:decide(host, port, found.why)
    if said ~= nil then self.in_a_row = 0 end
    return if said ~= nil then "once" else nil end
  end
end

local record Auto
  type Judged = Judged
  type Note = Note
  type Talk = Talk

  --- The two pipes between a held session and its starter.
  record Pipes
    --- The descriptors the session is started with, by their numbers there.
    fds: {integer: integer}
    --- The id of the session, once it said it: nil until then.
    session: function(): integer?
    --- Sends the session a note.
    note: function(note: Note)
    --- Closes both pipes, once the session has ended or could not start.
    release: function()
  end

  --- What a held session does with them.
  record Held
    --- Says which session this is.
    say: function(id: integer)
    --- The notes since the last call.
    notes: function(): {Note}
  end
end

--- The numbers in a held session of the pipe it says its id by, and of the one its notes come by: beside
--- [`Auth.KEYS_FD`], above what a run opens itself.
local ID_FD <const> = 201
local NOTES_FD <const> = 202

--- The judge of a session whose conversation is `talk`'s: `note` hears its answers, `person` is asked where it is not sure.
function Auto.new(talk: function(): (Talk) | (nil, Failure), note: function(note: Note), person?: Ask.Asker): Judged
  return { talk = talk, note = note, person = person, kept = {}, in_a_row = 0, in_all = 0 }
end

--- Makes the pipes for a session about to be started held.
function Auto.pipes(): (Auto.Pipes) | (nil, Failure)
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
  local said = ""
  local id: integer? = nil
  return {
    fds = { [ID_FD] = up.writer, [NOTES_FD] = down.reader },
    session = function(): integer?
      if id == nil then
        local chunk, _, _ = sys.read(up.reader, 64)
        said = said .. (chunk or "")
        id = math.tointeger(tonumber(said:match("^(%d+)\n") or ""))
      end
      return id
    end,
    note = function(note: Note)
      local text = assert(Json.encode({ does = note.does, allowed = note.allowed, why = note.why:sub(1, 1000) }))
      local _, _ = sys.write(down.writer, text .. "\n")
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
  return {
    say = function(id: integer)
      local _, _ = sys.write(ID_FD, tostring(id) .. "\n")
      local _, _ = sys.close(ID_FD)
    end,
    notes = function(): {Note}
      while true do
        local chunk, _ = sys.read(NOTES_FD, 65536)
        if chunk == nil or chunk == "" then break end
        rest = rest .. chunk
      end
      local out: mut {Note} = {}
      for line in rest:gmatch("([^\n]*)\n") do
        local read, _ = Json.decode_object(line)
        local fields = read or {}
        out[#out + 1] = { does = Json.string_of(fields["does"]) or "", allowed = fields["allowed"] == true,
          why = Json.string_of(fields["why"]) or "" }
      end
      rest = rest:match("[^\n]*$") or ""
      return out
    end,
  }
end

return Auto
