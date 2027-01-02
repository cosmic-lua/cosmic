--- Handles interactive connection prompts for `cosmic agent chat`. When a session command tries to connect to an
--- ungranted host, the person at the terminal decides whether to allow it (`ask_connect` of [`Child.Options`]). Each
--- host and port is prompted until answered, and the yes or no answer holds until the chat ends. Allowing a connection
--- opens only that host and port, and the relay's address checks still apply: a name resolving to a private or
--- metadata address is still refused. (Behind an `https_proxy`, the proxy resolves the name and only the proxy can
--- refuse the address.)
---
--- The process nearest the terminal that holds the session asks the question. On Linux, that is the agent's starter
--- outside the session's sandbox, so the session cannot answer on the person's behalf. The starter's relay asks,
--- [`cosmic.sandbox.term_relay`] displays the prompt and reads the answer, and the session's command relay queries
--- the starter's relay ([`Ask.through`]). When the session runs unheld (on macOS, or with an MCP server running
--- unsandboxed or on a socket), the chat itself asks and reads the answer from lines typed while the model works.

local type Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Ip = require("cosmic.net.ip")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local String = require("cosmic.string")
local TerminalText = require("cosmic.terminal_text")
local Url = require("cosmic.url")

--- Minimum time a question must be open before a typed line can answer it, so input meant for an earlier question or
--- no question is ignored.
local READ_NS <const> = Clock.seconds(1)

--- Timeout for the starter's relay to respond: slightly longer than a relay lets a question wait.
local ANSWER_NS <const> = Clock.seconds(310)

--- Maximum size in bytes of the starter relay's response header.
local MOST_HEAD <const> = 16 * 1024

--- Maximum bytes of the judge's reason shown in a question, keeping the host visible.
local MOST_WHY <const> = 200

--- A pending question for a target, file, or directory, and how many callers wait for its answer.
local record Question
  target: string
  --- The requested action, such as `a command wants to connect to a.test:443`.
  does: string
  --- The prompt asking for approval and its scope, such as `Allow it in this chat?`.
  ends: string
  --- Why the person is being asked, such as what the auto mode judge ([`cmd.cosmic.agent_auto`]) said.
  why?: string
  mut waiting: integer
  --- Wakes them.
  told: Poll.Notifier
end

--- Pending questions and recorded answers for one chat.
local class Asker
  --- Recorded yes or no answers, keyed by `host:port`.
  answers: mut {string: boolean}
  --- Questions waiting for an answer; the first item is the one currently shown.
  queue: mut {Question}
  --- When the open question was shown ([`Clock.monotonic_ns`]).
  mut since: integer
  --- Count of one-time questions asked so far.
  mut times: integer
  --- Displays a question when nothing else does; nil when the terminal relay handles display.
  show?: function(text: string)

  --- Returns whether a program may connect to `host` on `port`, matching `ask_connect` of [`Child.Options`]. Waits for
  --- an answer if the target has not been answered yet, showing `why` if given. Cancelling the wait withdraws the
  --- question.
  function decide(self, host: string, port: integer, why?: string): Child.Approval?
    local target = Ip.authority(host, port)
    local said = self:ask(target, "a command wants to connect to " .. target, "Allow it in this chat?",
      if why ~= nil then "auto mode is not sure: " .. why else nil end)
    return if said == true then "run" else nil end
  end

  --- Asks once whether the agent may perform `does`, using `ends` as the prompt question. Returns the answer, or nil
  --- if the wait is cancelled.
  function once(self, does: string, ends: string, why?: string): boolean?
    self.times = self.times + 1
    -- Use a unique key so this question never shares an answer with another.
    local target = "\0" .. tostring(self.times)
    local said = self:ask(target, does, ends, why)
    self.answers[target] = nil
    return said
  end

  --- Returns the recorded or newly prompted answer for `target`, or nil if the wait is cancelled.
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

  --- Returns the text of the currently open question, or nil if none is open.
  function open(self): string?
    local first = self.queue[1]
    if first == nil then return nil end
    local why = first.why
    local reason = if why ~= nil then " (" .. TerminalText.escape(String.cut(why, MOST_WHY), { strict_utf8 = true }) .. ")" else "" end
    return "cosmic: agent: " .. first.does .. reason .. ". " .. first.ends .. " [y/n] "
  end

  --- Applies `line` as the answer to the open question and returns true if accepted. Returns false if no question is
  --- open, `line` is neither yes nor no, or the question has not been shown long enough to be read.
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

  --- Removes `question` from the queue, and shows the next one if it was the open question.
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

--- Creates an empty [`Asker`] for a chat. `show` displays questions when the caller has no terminal relay.
function Ask.new(show?: function(text: string)): Asker
  return { answers = {}, queue = {}, since = 0, times = 0, show = show }
end

--- Checks whether a held session's network relay allows connecting to `host` on `port` by opening and closing a
--- CONNECT request. The relay prompts the person and responds once they answer. Returns nil on 403 (the target is not
--- granted, or after a yes its name resolves to an address no yes opens), and "run" for any other response so a
--- target that is down is reported as down.
function Ask.through(host: string, port: integer): Child.Approval?
  local proxy, _ = Url.parse(Env.get("https_proxy") or "")
  local at = if proxy ~= nil then proxy.port else nil end
  if proxy == nil or at == nil then return nil end
  local conn, _ = Net.dial(proxy.host, at, { proxy = false })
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
