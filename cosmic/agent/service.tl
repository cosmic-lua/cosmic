--- @public
--- An agent service: a program whose conversations are files, which a cosmic machine mounts. The program says how it
--- answers a text, and this module does the rest. A whole service:
---
---     local Service = require("cosmic.agent.service")
---     assert(Service.run("echo", function(text: string, reply: function(string))
---       reply("You said: " .. text)
---     end))
---
--- It listens at `~/.local/state/cosmic/srv/echo.sock` ([`Service.path`]) and speaks 9P2000.L ([`cosmic.directory`]). A
--- program mounts it and talks to it with the calls for files:
---
---     local echo <close> = assert(Directory.mount("/tmp/echo", Net.unix(assert(Service.path("echo")))))
---     local id = assert(assert(Fs.read("/tmp/echo/new/ctl")):match("^id (%w+)"))
---     assert(Fs.write("/tmp/echo/" .. id .. "/cons", "hello"))
---     print(assert(Fs.read("/tmp/echo/" .. id .. "/cons"))) -- You said: hello
---
--- The files:
---
---     new/       to open a file here begins a conversation, and opens that file of it
---     ID/ctl     `id ID`, then the settings, one `NAME VALUE` on each line. Takes such lines, and `stop`.
---     ID/cons    takes a text for the agent, and gives its answer
---     ID/log     all that happened, one line for each thing
---
--- - An ID is 8 letters and digits.
--- - A text for `cons` is what one program writes until it closes the file or reads from it. A read then gives the answer
---   to that text as it comes, and ends with it. It fails where the answer did. Newlines at the end of a text do not
---   count. A program that wrote nothing reads the answer to the last text.
--- - The texts of a conversation are answered one after another.
--- - A line of `log` is one JSON object ([`Service.Line`]). The log is a file that grows and never changes what it has. A read
---   at its end waits for more. So a reader that knows how many bytes it has goes on from there.
--- - A conversation goes on while nobody reads it. It ends with the program.
---
--- A service can also serve such files itself, in any language, with no part of this module.

local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Signal = require("cosmic.signal")
local TalkFiles = require("internal.cosmic.talk_files")
local Time = require("cosmic.time")

local record Service
  --- What a [`Service.Line`] tells of.
  enum Kind
    --- The agent got `text`, and begins to answer it.
    "ask"
    --- `text` is the next piece of the answer.
    "reply"
    --- The agent called its tool `name` with `input`. `id` names the call.
    "call"
    --- The call `id` gave `text`, an error if `is_error`.
    "result"
    --- The answer is over. `why` says what went wrong, if anything did.
    "end"
  end

  --- A line of `log`.
  record Line
    --- Its number, from 1.
    line: integer
    --- When it was written, in the form of RFC 3339.
    at: string
    --- What it tells of. A reader keeps a line of a kind that it does not know.
    kind: Kind
    --- Of `ask`, `reply` and `result`.
    text?: string
    --- Of `call` and `result`.
    id?: string
    --- Of `call`.
    name?: string
    --- Of `call`.
    input?: Json.Value
    --- Of `result`.
    is_error?: boolean
    --- Of `end`.
    why?: string
  end

  --- A conversation, for the function that answers its texts.
  interface Talk
    --- Its name among the files.
    id: string
    --- What `ctl` holds, such as `model`, by name. The service can set more.
    settings: mut {string: string}
    --- Puts a call of a tool in the log. `id` names it for its result.
    call: function(Talk, id: string, name: string, input: Json.Value)
    --- Puts what the call `id` gave in the log.
    result: function(Talk, id: string, text: string, is_error?: boolean)
  end

  --- Answers `text`: calls `reply` with each piece of the answer. It runs in a task of its own, which `stop` cancels. The
  --- answer ends when it returns, and failed if it raises, as `assert` does with a [`Failure`].
  type Answer = function(text: string, reply: function(piece: string), talk: Talk)
end

--- A text that waits for its answer.
local record Asked
  text: string
  answer: TalkFiles.Growing
end

local class Conversation is Service.Talk
  id: string
  settings: mut {string: string}
  answers: Service.Answer
  log: TalkFiles.Growing
  mut lines: integer
  mut queue: mut {Asked}
  --- Whether a task answers the texts.
  mut working: boolean
  --- The answer to the last text.
  mut last?: TalkFiles.Growing
  --- The task of the answer that is made now, and whether it was stopped.
  mut answering?: Poll.Task
  mut stopped: boolean

  function tell(self, line: Service.Line)
    self.log:add(assert(Json.encode_any(line)) .. "\n")
  end

  --- The number and the time of the next line.
  function next_line(self): integer, string
    self.lines = self.lines + 1
    return self.lines, Time.format_rfc3339(Clock.now_ns())
  end

  function call(self, id: string, name: string, input: Json.Value)
    local line, at = self:next_line()
    self:tell({ line = line, at = at, kind = "call", id = id, name = name, input = input })
  end

  function result(self, id: string, text: string, is_error?: boolean)
    local line, at = self:next_line()
    self:tell({ line = line, at = at, kind = "result", id = id, text = text, is_error = is_error })
  end

  function answer(self, asked: Asked)
    local line, at = self:next_line()
    self:tell({ line = line, at = at, kind = "ask", text = asked.text })
    local function reply(piece: string)
      if piece == "" then return end
      local number, now = self:next_line()
      self:tell({ line = number, at = now, kind = "reply", text = piece })
      asked.answer:add(piece)
    end
    local why: string? = nil
    self.stopped = false
    local task = Poll.spawn(function()
      local ran, raised = pcall(function() self.answers(asked.text, reply, self) end)
      if not ran then why = tostring(raised) end
    end)
    self.answering = task
    local _, _ = task:join()
    self.answering = nil
    if self.stopped then why = "stopped" end
    line, at = self:next_line()
    self:tell({ line = line, at = at, kind = "end", why = why })
    asked.answer:finish(why)
  end

  --- Takes a text, and returns what its answer comes to.
  function ask(self, text: string): TalkFiles.Growing
    local asked: Asked = { text = text, answer = TalkFiles.growing() }
    self.last = asked.answer
    self.queue[#self.queue + 1] = asked
    if not self.working then
      self.working = true
      local _ = Poll.spawn(function()
        while #self.queue > 0 do
          self:answer(table.remove(self.queue, 1)!)
        end
        self.working = false
      end)
    end
    return asked.answer
  end

  function stop(self)
    local answering = self.answering
    if answering == nil then return end
    self.stopped = true
    answering:cancel()
  end
end

local FILES <const>: {string: TalkFiles.Opens<Conversation>} = {
  ctl = function(one: Conversation): Directory.Open
    return TalkFiles.ctl(one.id, one.settings, function(): true
      one:stop()
      return true
    end, function(name: string, value: string): true
      if value == "" then one.settings[name] = nil else one.settings[name] = value end
      return true
    end)
  end,
  cons = function(one: Conversation): Directory.Open
    return TalkFiles.cons(one.last, function(text: string): TalkFiles.Growing
      return one:ask(text)
    end)
  end,
  log = function(one: Conversation): Directory.Open
    return { read = function(at: integer, count: integer): (string) | (nil, Failure)
      return one.log:read(at, count)
    end }
  end,
}

--- The files of the conversations `talks`, which `answer` answers.
local function files_of(talks: mut {string: Conversation}, answer: Service.Answer): function(path: string): Directory.File?
  local spec: TalkFiles.Spec<Conversation> = {
    ids = function(): {string}
      local ids: mut {string} = {}
      for id in pairs(talks) do
        ids[#ids + 1] = id
      end
      return ids
    end,
    find = function(id: string): Conversation? return talks[id] end,
    begin = function(): (Conversation) | (nil, Failure)
      local id, why = TalkFiles.new_id()
      if id == nil then return nil, why end
      local made: Conversation = {
        id = id, settings = {}, answers = answer, log = TalkFiles.growing(), lines = 0, queue = {}, working = false, last = nil,
        answering = nil, stopped = false,
      }
      talks[id] = made
      return made
    end,
    files = FILES,
  }
  return TalkFiles.tree(spec)
end

--- Returns the files of a service that answers with `answer`, for [`Directory.listen`] or [`Directory.serve`].
function Service.files(answer: Service.Answer): function(path: string): Directory.File?
  return files_of({}, answer)
end

--- Returns the path of the socket of the service `name`: `NAME.sock` in `~/.local/state/cosmic/srv`, or in `cosmic/srv` of
--- `$XDG_STATE_HOME`. The directory is made if it is not there.
function Service.path(name: string): (string) | (nil, Failure)
  local state, why = Fs.state_dir("cosmic")
  if state == nil then return nil, why end
  local made, unmade = Fs.mkdirs(state .. "/srv")
  if made == nil then return nil, unmade end
  return state .. "/srv/" .. name .. ".sock"
end

--- Serves the conversations of the service `name` at [`Service.path`] until a signal such as SIGINT, which stops the
--- answers that are not whole. Returns nil and a
--- Failure if it cannot listen there, such as where another service of that name does.
function Service.run(name: string, answer: Service.Answer): (true) | (nil, Failure)
  local path, why = Service.path(name)
  if path == nil then return nil, why end
  local trouble: Failure? = nil
  local talks: mut {string: Conversation} = {}
  Poll.run(function()
    local guard <close> = assert(Signal.guard())
    local served, unserved = Directory.listen(Net.unix(path), files_of(talks, answer), { stale = "replace" })
    if served == nil then
      trouble = unserved
      return
    end
    local _, _ = guard:wait()
    served:close()
    for _, talk in pairs(talks) do
      talk.queue = {}
      talk:stop()
    end
  end)
  local failed = trouble
  if failed ~= nil then return nil, failed end
  return true
end

return Service
