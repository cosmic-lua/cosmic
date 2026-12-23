--- The question of `cosmic agent chat`: a command of the session was refused a connection to a host that no grant
--- names, and the person at the terminal says whether it may be made ([`Child.Options.ask_connect`]). Each host and
--- port is asked about once: the answer, yes or no, holds until the chat ends. A yes opens that host and port alone,
--- and the relay's address checks hold after it: a name that leads to a private or metadata address is still refused.
---
--- The process that asks is the one nearest the terminal that holds the session. On Linux that is the agent's starter,
--- outside the session's own sandbox, so the session cannot answer for the person: the starter's relay asks, and
--- [`cosmic.sandbox.term_relay`] shows the question and reads the answer. The session's relay for the commands then asks the
--- starter's ([`Ask.through`]). Where the session runs unheld (macOS, an MCP server that runs unsandboxed), the chat
--- itself asks, and reads the answer among the lines typed while the model works.

local type Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Net = require("cosmic.net")
local Url = require("cosmic.url")

--- How often a connection that waits for an answer looks for it.
local LOOK_NS <const> = Clock.ms(50)

--- How long the starter's relay may take to answer: a little more than a relay lets a question wait.
local ANSWER_NS <const> = Clock.seconds(310)

--- The most bytes of the head of the starter's relay's answer.
local MOST_HEAD <const> = 16 * 1024

--- A target asked about, and how many connections wait for its answer.
local record Question
  target: string
  mut waiting: integer
end

--- The questions of one chat, and what was answered.
local class Asker
  --- What each target was answered, by its `host:port`.
  answers: mut {string: boolean}
  --- What waits to be answered, the first of them the one shown.
  queue: mut {Question}
  --- Shows a question, where nothing else shows the open one; nil where the terminal's relay does.
  show?: function(text: string)

  --- Whether a program may connect to `host` at `port`, as [`Child.Options.ask_connect`] asks: waits for the answer
  --- where the target was not answered yet. A wait that is cancelled takes its question back.
  function decide(self, host: string, port: integer): Child.Approval?
    local target = (if host:find(":", 1, true) ~= nil then "[" .. host .. "]" else host end) .. ":" .. tostring(port)
    if self.answers[target] == nil then
      local found: Question? = nil
      for _, question in ipairs(self.queue) do
        if question.target == target then found = question end
      end
      local question: Question = found or { target = target, waiting = 0 }
      question.waiting = question.waiting + 1
      if found == nil then
        self.queue[#self.queue + 1] = question
        if #self.queue == 1 then self:shown() end
      end
      while self.answers[target] == nil do
        local slept, _ = Clock.sleep(LOOK_NS)
        if not slept then break end
      end
      question.waiting = question.waiting - 1
      if question.waiting == 0 and self.answers[target] == nil then self:drop(question) end
    end
    return if self.answers[target] == true then "run" else nil end
  end

  --- The open question's text, nil where none is open.
  function open(self): string?
    local first = self.queue[1]
    if first == nil then return nil end
    return "cosmic: agent: a command wants to connect to " .. first.target .. ". Allow it in this chat? [y/n] "
  end

  --- Takes `line` as the answer to the open question: false where none is open, or `line` is neither yes nor no.
  function answer(self, line: string): boolean
    local first = self.queue[1]
    if first == nil then return false end
    local word = line:lower():match("^%s*(.-)%s*$")
    local yes = word == "y" or word == "yes"
    if not yes and word ~= "n" and word ~= "no" then return false end
    self.answers[first.target] = yes
    self:drop(first)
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
  return { answers = {}, queue = {}, show = show }
end

--- Whether the relay that a held session reaches the network by lets it connect to `host` at `port`, which is asked by
--- a CONNECT made and closed: the relay asks the person, and answers once they did. "run" for a yes.
function Ask.through(host: string, port: integer): Child.Approval?
  local proxy, _ = Url.parse(Env.get("https_proxy") or "")
  local at = if proxy ~= nil then proxy.port else nil end
  if proxy == nil or at == nil then return nil end
  local conn, _ = Net.dial(proxy.host, at)
  if conn == nil then return nil end
  local held <close> = conn
  held:set_timeout(ANSWER_NS)
  local target = (if host:find(":", 1, true) ~= nil then "[" .. host .. "]" else host end) .. ":" .. tostring(port)
  local sent, _ = held:write(("CONNECT %s HTTP/1.1\r\nHost: %s\r\n\r\n"):format(target, target))
  if sent == nil then return nil end
  local head = ""
  while head:find("\r\n", 1, true) == nil and #head < MOST_HEAD do
    local data, _ = held:read(4096)
    if data == nil or data == false then return nil end
    head = head .. data
  end
  return if head:find("^HTTP/1%.[01] 200[ \r]") ~= nil then "run" else nil end
end

return Ask
