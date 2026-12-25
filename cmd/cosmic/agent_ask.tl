--- The question of `cosmic agent chat`: a command of the session was refused a connection to a host that no grant
--- names, and the person at the terminal says whether it may be made ([`Child.Options.ask_connect`]). Each host and
--- port is asked about until it is answered: the answer, yes or no, holds until the chat ends. A yes opens that host
--- and port alone, and the relay's address checks hold after it: a name that leads to a private or metadata address is
--- still refused. (Behind an `https_proxy` the proxy resolves the name, and only it can refuse the address.)
---
--- The process that asks is the one nearest the terminal that holds the session. On Linux that is the agent's starter,
--- outside the session's own sandbox, so the session cannot answer for the person: the starter's relay asks, and
--- [`cosmic.sandbox.term_relay`] shows the question and reads the answer. The session's relay for the commands then asks the
--- starter's ([`Ask.through`]). Where the session runs unheld (macOS, an MCP server that runs unsandboxed or at a socket), the chat
--- itself asks, and reads the answer among the lines typed while the model works.

local type Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Ip = require("internal.cosmic.ip")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local String = require("cosmic.string")
local TerminalText = require("internal.build.terminal_text")
local Url = require("cosmic.url")

--- How long a question is open before a line answers it, so that one typed at another question, or at none, does not.
local READ_NS <const> = Clock.seconds(1)

--- How long the starter's relay may take to answer: a little more than a relay lets a question wait.
local ANSWER_NS <const> = Clock.seconds(310)

--- The most bytes of the head of the starter's relay's answer.
local MOST_HEAD <const> = 16 * 1024

--- The most of the judge's reason that a question shows, in bytes: the host stays in sight.
local MOST_WHY <const> = 200

--- A target asked about, or a file or directory, and how many wait for its answer.
local record Question
  target: string
  --- What it asks to do: `a command wants to connect to a.test:443`.
  does: string
  --- What a yes is for: `Allow it in this chat?`.
  ends: string
  --- Why it is the person's to answer: what the judge of auto mode ([`cmd.cosmic.agent_auto`]) said, say.
  why?: string
  mut waiting: integer
  --- Wakes them.
  told: Poll.Notifier
end

--- The questions of one chat, and what was answered.
local class Asker
  --- What each target was answered, by its `host:port`.
  answers: mut {string: boolean}
  --- What waits to be answered, the first of them the one shown.
  queue: mut {Question}
  --- When the open question was shown ([`Clock.monotonic_ns`]).
  mut since: integer
  --- How many questions were for one time alone.
  mut times: integer
  --- Shows a question, where nothing else shows the open one; nil where the terminal's relay does.
  show?: function(text: string)

  --- Whether a program may connect to `host` at `port`, as [`Child.Options.ask_connect`] asks: waits for the answer
  --- where the target was not answered yet. A wait that is cancelled takes its question back. `why` is shown with it.
  function decide(self, host: string, port: integer, why?: string): Child.Approval?
    local target = Ip.authority(host, port)
    local said = self:ask(target, "a command wants to connect to " .. target, "Allow it in this chat?",
      if why ~= nil then "auto mode is not sure: " .. why else nil end)
    return if said == true then "run" else nil end
  end

  --- Whether the agent may do what `does` says, asked for this time alone, `ends` the question itself; nil where the wait
  --- was cancelled.
  function once(self, does: string, ends: string, why?: string): boolean?
    self.times = self.times + 1
    -- No other's answer is this one's.
    local target = "\0" .. tostring(self.times)
    local said = self:ask(target, does, ends, why)
    self.answers[target] = nil
    return said
  end

  --- What the person answers, or did, about `target`: nil where the wait was cancelled.
  function ask(self, target: string, does: string, ends: string, why?: string): boolean?
    if self.answers[target] == nil then
      local found: Question? = nil
      for _, question in ipairs(self.queue) do
        if question.target == target then found = question end
      end
      local question: Question = found or { target = target, does = does, ends = ends, why = why, waiting = 0, told = Poll.notifier() }
      question.waiting = question.waiting + 1
      if found == nil then
        self.queue[#self.queue + 1] = question
        if #self.queue == 1 then self:shown() end
      end
      while self.answers[target] == nil do
        local woken, _ = question.told:wait()
        if not woken then break end
      end
      question.waiting = question.waiting - 1
      if question.waiting == 0 and self.answers[target] == nil then self:drop(question) end
    end
    return self.answers[target]
  end

  --- The open question's text, nil where none is open.
  function open(self): string?
    local first = self.queue[1]
    if first == nil then return nil end
    local why = first.why
    local reason = if why ~= nil then " (" .. TerminalText.escape(String.cut(why, MOST_WHY), { strict_utf8 = true }) .. ")" else "" end
    return "cosmic: agent: " .. first.does .. reason .. ". " .. first.ends .. " [y/n] "
  end

  --- Takes `line` as the answer to the open question: false where none is open, or `line` is neither yes nor no, or
  --- the question was not there long enough to be read.
  function answer(self, line: string): boolean
    local first = self.queue[1]
    if first == nil or Clock.monotonic_ns() - self.since < READ_NS then return false end
    local word = line:lower():match("^%s*(.-)%s*$")
    local yes = word == "y" or word == "yes"
    if not yes and word ~= "n" and word ~= "no" then return false end
    self.answers[first.target] = yes
    self:drop(first)
    first.told:notify_all()
    return true
  end

  --- Takes `question` out of the queue, and shows the next where it was the open one.
  function drop(self, question: Question)
    for at, queued in ipairs(self.queue) do
      if queued == question then
        table.remove(self.queue, at)
        if at == 1 then self:shown() end
        return
      end
    end
  end

  --- Shows the open question, if any.
  function shown(self)
    self.since = Clock.monotonic_ns()
    local show, text = self.show, self:open()
    if show ~= nil and text ~= nil then show(text) end
  end
end

local record Ask
  --- The questions of one chat ([`Ask.new`]).
  type Asker = Asker
end

--- The questions of a chat, none asked yet. `show` prints a question where the caller has no terminal relay to.
function Ask.new(show?: function(text: string)): Asker
  return { answers = {}, queue = {}, since = 0, times = 0, show = show }
end

--- Whether the relay that a held session reaches the network by lets it connect to `host` at `port`, which is asked by
--- a CONNECT made and closed: the relay asks the person, and answers once they did. Nil where it says 403, that the
--- target is not granted or, after a yes, that its name leads to an address no yes opens; "run" for any other answer, so that a target that is down is told as one.
function Ask.through(host: string, port: integer): Child.Approval?
  local proxy, _ = Url.parse(Env.get("https_proxy") or "")
  local at = if proxy ~= nil then proxy.port else nil end
  if proxy == nil or at == nil then return nil end
  local conn, _ = Net.dial(proxy.host, at)
  if conn == nil then return nil end
  local held <close> = conn
  held:set_timeout(ANSWER_NS)
  local target = Ip.authority(host, port)
  local sent, _ = held:write(("CONNECT %s HTTP/1.1\r\nHost: %s\r\n\r\n"):format(target, target))
  if sent == nil then return nil end
  local head = ""
  while head:find("\r\n", 1, true) == nil and #head < MOST_HEAD do
    local data, _ = held:read(4096)
    if data == nil or data == false then return nil end
    head = head .. data
  end
  local code = head:match("^HTTP/1%.[01] (%d%d%d)")
  return if code ~= nil and code ~= "403" then "run" else nil end
end

return Ask
