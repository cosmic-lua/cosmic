--- The contract of a module that runs an agent ([`cosmic.agent.runner`]): each test here runs with each module, and wants the same
--- files. The API of a model and the process of Claude Code are stand-ins that follow one script.

local type Agent = require("cosmic.agent")
local Anthropic = require("cosmic.agent.anthropic")
local agent_fixture = require("internal.build.agent_fixture")
local ClaudeAnswers = require("cosmic.agent.claude_answers")
local Client = require("cosmic.agent.client")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Files = require("cosmic.agent.srv")
local Fs = require("cosmic.fs")
local type Http = require("cosmic.http")
local Image = require("cosmic.image")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local type Program = require("cosmic.agent.program")
local type Runner = require("cosmic.agent.runner")
local Sessions = require("cosmic.agent.sessions")
local type Stream = require("cosmic.stream")
local String = require("cosmic.string")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Time = require("cosmic.time")
local Worker = require("cosmic.agent.worker")

Test.policy{ env = { "TMPDIR" }, loopback = { "127.0.0.1" } }

--- What the agent does with one text. It says `words`. With `calls`, it then uses the tool `say` of the machine, which gives that text,
--- or which waits for its end if `waits` is true, and says `last`.
local record Step
  words?: string
  calls?: string
  waits?: boolean
  last?: string
  --- Has nothing after the call, so that the next step is what the model says then.
  only?: boolean
  --- Why the agent fails, in place of all that.
  fails?: string
  --- Has Claude Code ask before its own tool Bash.
  asks?: boolean
end

--- A module with its stand-in.
local record Kind
  --- A model of the module, another one, and one that the module does not have.
  model: string
  other: string
  foreign: string
  --- What [`Files.open`] gets.
  api?: function(id: string, model: string, dir: string): (Agent.Options) | (nil, Failure)
  runners?: {string: Runner}
  worker?: function(): Worker.Set
  keeps?: boolean
  --- Returns all that the agent was given for the text `n`, and with what it knows of the texts before.
  given: function(n: integer): string
end

local function encoded(value: Json.Value): string return assert(Json.encode(value)) end

--- Returns a line of Claude Code with words.
local function words_line(text: string): string
  return encoded({ type = "stream_event", event = { type = "content_block_start", index = 0, content_block = { type = "text", text = "" } } }) .. "\n" ..
    encoded({ type = "stream_event", event = { type = "content_block_delta", index = 0, delta = { type = "text_delta", text = text } } }) .. "\n"
end

--- Returns the line of Claude Code with the call `id`.
local function call_line(id: string, name: string, input: Json.Value): string
  return encoded({ type = "assistant", session_id = "s1", message = { model = "claude-x", content = Json.array({ { type = "tool_use", id = id, name = name, input = input } }) } }) .. "\n"
end

--- A process of Claude Code that does one step.
local class Claude is Program.Running
  step: Step
  words: {string}
  mut wrote: string
  mut out: string

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    while self.out == "" do
      local slept, why = Clock.sleep(Clock.ms(1))
      if slept == nil then return nil, why end
    end
    local out = self.out
    self.out = ""
    return out
  end

  --- Says what comes last.
  function ends(self)
    local last = self.step.last
    if last ~= nil then self.out = self.out .. words_line(last) end
    self.out = self.out .. '{"type":"result","is_error":false,"result":"","modelUsage":{"claude-x":{"inputTokens":4,"outputTokens":2}}}\n'
  end

  function write(self, bytes: string): (true) | (nil, Failure)
    self.wrote = self.wrote .. bytes
    local line = assert(Json.decode_object(bytes))
    local step = self.step
    if line["type"] == "user" then
      if step.fails ~= nil then
        self.out = encoded({ type = "result", is_error = true, result = step.fails! }) .. "\n"
        return true
      end
      self.out = '{"type":"assistant","session_id":"s1","message":{"model":"claude-x","content":[]}}\n'
      if step.words ~= nil then self.out = self.out .. words_line(step.words!) end
      if step.asks == true then
        self.out = self.out .. call_line("t1", "Bash", { command = "ls" }) ..
          '{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"ls"},"tool_use_id":"t1"}}\n'
      elseif step.calls ~= nil then
        local input: Json.Value = { text = step.calls!, wait = step.waits == true }
        self.out = self.out .. call_line("t1", "mcp__machine__say", input) ..
          encoded({ type = "control_request", request_id = "r1", request = { subtype = "mcp_message", server_name = "machine",
            message = { jsonrpc = "2.0", id = 7, method = "tools/call", params = { name = "say", arguments = input } } } }) .. "\n"
      else
        self:ends()
      end
    elseif line["type"] == "control_response" then
      local response = assert(Json.object_of(assert(Json.object_of(line["response"]))["response"]))
      local content: Json.Value = Json.string_of(response["behavior"]) or ""
      local passed = Json.object_of(response["mcp_response"])
      if passed ~= nil then
        assert(passed["id"] == 7, bytes)
        content = assert(Json.object_of(passed["result"]))["content"]!
      end
      self.out = self.out .. encoded({ type = "user", message = { role = "user", content = Json.array({ { type = "tool_result", tool_use_id = "t1", content = content, is_error = false } }) } }) .. "\n"
      self:ends()
    end
    return true
  end

  function last_words(self): string return "" end
  function close(self): (true) | (nil, Failure) return true end
end

--- Returns the module of Claude Code, whose process does the steps of `script` in turn.
local function claude(script: {Step}): Kind
  local began: mut {Claude} = {}
  return { model = "claude/opus", other = "claude/haiku", foreign = "opus",
    runners = { claude = ClaudeAnswers.runner(function(words: {string}): (Program.Running) | (nil, Failure)
      local one: Claude = { step = assert(script[#began + 1], "no more steps"), words = words, wrote = "", out = "", skip = nil }
      began[#began + 1] = one
      return one
    end) },
    given = function(n: integer): string
      local one = assert(began[n])
      -- Claude Code has the texts of a conversation that it resumes.
      for _, word in ipairs(one.words) do
        if word == "--resume=s1" then return began[n - 1]!.wrote .. one.wrote end
      end
      return one.wrote
    end }
end

--- Returns the module of the APIs, whose API does the steps of `script` in turn.
local function api(script: {Step}): Kind
  local replies: mut {Json.Value} = {}
  -- The first request of each step.
  local first: mut {integer} = {}
  for _, step in ipairs(script) do
    first[#first + 1] = #replies + 1
    if step.fails ~= nil then
      replies[#replies + 1] = "400 " .. step.fails!
      continue
    end
    local content: mut {Json.Value} = {}
    if step.words ~= nil then content[#content + 1] = { type = "text", text = step.words! } end
    if step.calls ~= nil then
      local call = agent_fixture.say_call("t1", step.calls!, step.waits)
      content[#content + 1] = call
      replies[#replies + 1] = { content = Json.array(content), stop_reason = "tool_use" }
      if step.waits ~= true and step.only ~= true then
        replies[#replies + 1] = agent_fixture.text_reply(step.last or "")
      end
    else
      if step.last ~= nil then content[#content + 1] = { type = "text", text = step.last! } end
      replies[#replies + 1] = { content = Json.array(content), stop_reason = "end_turn" }
    end
  end
  local made = agent_fixture.api(replies)
  return { model = "opus", other = "sonnet", foreign = "claude/opus",
    api = function(_: string, model: string, _: string): (Agent.Options) | (nil, Failure)
      return { model = model, sign = agent_fixture.keyed("k"), base_url = "https://api.test", system = "Be brief.", cwd = "/", send = made.send }
    end,
    given = function(n: integer): string return agent_fixture.said(made, first[n]!) end }
end

--- What a test has.
local record Machine
  --- Where the conversations are.
  at: string
  kind: Kind
  --- Closes the conversations, and opens them again.
  again: function()
end

--- Runs `body` with the conversations of `kind`.
local function with(tmp: string, kind: Kind, body: function(Machine))
  Poll.run(function()
    local function start(): Files.Set, Directory.Served
      local agents = assert(Files.open({ db = assert(Sessions.open(tmp .. "/agents.db")), cwd = "/", tools = { agent_fixture.SAY }, api = kind.api, runners = kind.runners, worker = kind.worker, keeps = kind.keeps }))
      return agents, assert(Directory.serve(tmp .. "/agent", agents.at))
    end
    local agents, served = start()
    body({ at = tmp .. "/agent", kind = kind, again = function()
      served:close()
      agents:close()
      agents, served = start()
    end })
    served:close()
    agents:close()
  end)
end

--- Runs `body` once for each module.
local function each(tmp: string, script: {Step}, body: function(Machine))
  for name, kind in pairs({ api = api(script), claude = claude(script) }) do
    assert(Fs.mkdirs(tmp .. "/" .. name))
    with(tmp .. "/" .. name, kind, body)
  end
end

--- Begins a conversation with `model` and the lines `settings`, and returns its directory.
local function begin(at: string, model: string, settings: string): string
  local ctl = assert(sys.open(at .. "/clone", sys.O_RDWR))
  assert(sys.write(ctl, "model " .. model .. "\n" .. settings))
  local said = assert(sys.read(ctl, 100))
  assert(sys.close(ctl))
  return at .. "/" .. assert(said:match("^(%w+)\n"))
end

--- Returns the kinds of the lines in the log of `talk`, each with its `text`, `name` or `why`. The pieces of an answer are one line here,
--- and `usage` is left out. Checks the numbers of the lines.
local function log_of(talk: string): string
  local out: mut {string} = {}
  local count, turn = 0, 0
  local words = ""
  local function settle()
    local said = "reply " .. String.trim(words)
    if words ~= "" then out[#out + 1] = said end
    words = ""
  end
  for text in assert(Fs.read(talk .. "/log")):gmatch("([^\n]*)\n") do
    local line = assert(Json.decode_object(text))
    local kind = Json.string_of(line["kind"]) or ""
    if kind == "ask" then turn = turn + 1 end
    count = count + 1
    assert(line["line"] == count and line["turn"] == turn, text)
    if kind == "usage" then continue end
    local says = Json.string_of(line["text"]) or Json.string_of(line["name"]) or Json.string_of(line["why"]) or ""
    if kind == "reply" then
      words = words .. says
    else
      settle()
      local whole = String.trim(kind .. " " .. says)
      out[#out + 1] = whole
    end
  end
  settle()
  return table.concat(out, "\n")
end

local waits = agent_fixture.waits

local function has(path: string, want: string): boolean
  return assert(Fs.read(path)):find(want, 1, true) ~= nil
end

--- Returns the transcript of `talk` without its times.
local function body_of(talk: string): string
  return (assert(Fs.read(talk .. "/body")):gsub("%d+%-%d%d%-%d%dT%d%d:%d%d:%d%dZ\n\n", ""))
end

local function same(said: string, want: string) assert(said == want, said) end

local ask = agent_fixture.ask

local function test_an_answer_with_a_call(tmp: string)
  each(tmp, { { words = "Let me see.", calls = "two files", last = "Two." }, { words = "Again." } }, function(m: Machine)
    local talk = begin(m.at, m.kind.model, "tools machine\n")
    same(ask(talk, "how many?"), "Let me see.\n\nTwo.")
    local body = '> how many?\n\nLet me see.\n\n```call\nsay {"text":"two files","wait":false}\n```\n\n```result\ntwo files\n```\n\nTwo.\n'
    for _ = 1, 2 do
      waits(function(): boolean return has(talk .. "/log", '"kind":"end"') end)
      same(log_of(talk), "ask how many?\nreply Let me see.\ncall say\nresult two files\nreply Two.\nend")
      assert(has(talk .. "/log", '"kind":"usage"'))
      same(assert(Fs.read(talk .. "/cons")), "Let me see.\n\nTwo.")
      same((body_of(talk):gsub("\n\n\n+", "\n\n")), body)
      same(assert(Fs.read(talk .. "/status")), '{"state":"idle","turn":1,"waiting":0}\n')
      assert(has(m.at .. "/index", '"text":"how many?"') and has(m.at .. "/index", '"model":"' .. m.kind.model .. '"'))
      -- After a new start, all is there.
      m.again()
    end
    same(ask(talk, "and now?"), "Again.")
    local given = m.kind.given(2)
    assert(given:find("how many?", 1, true) ~= nil and given:find("and now?", 1, true) ~= nil, given)
    assert(String.ends_with(log_of(talk), "\nend\nask and now?\nreply Again.\nend"), log_of(talk))
  end)
end

--- The texts that wait then get their answers: those of `later` after the others.
local function test_a_stop_ends_only_the_answer_that_runs(tmp: string)
  each(tmp, { { calls = "", waits = true }, { words = "Two." }, { words = "Three." } }, function(m: Machine)
    local talk = begin(m.at, m.kind.model, "tools machine\n")
    assert(Fs.write(talk .. "/cons", "first"))
    waits(function(): boolean return has(talk .. "/log", '"kind":"call"') end)
    assert(Fs.write(talk .. "/later", "third"))
    assert(Fs.write(talk .. "/cons", "second"))
    assert(has(talk .. "/status", '"state":"works","turn":1,"waiting":2'))
    assert(Fs.write(talk .. "/ctl", "stop\n"))
    waits(function(): boolean return has(talk .. "/status", '"idle"') end)
    local log = log_of(talk):gsub("\nresult[^\n]*", "")
    same(log, "ask first\ncall say\nend stopped\nask second\nreply Two.\nend\nask third\nreply Three.\nend")
    same(assert(Fs.read(talk .. "/status")), '{"state":"idle","turn":3,"waiting":0}\n')
    assert(m.kind.given(2):find("first", 1, true) ~= nil)
    -- No answer runs, so there is none to end.
    assert(Fs.write(talk .. "/ctl", "stop\n"))
    same(assert(Fs.read(talk .. "/status")), '{"state":"idle","turn":3,"waiting":0}\n')
  end)
end

local function test_a_text_that_waits_begins_anew_after_a_clear(tmp: string)
  each(tmp, { { words = "One." }, { calls = "", waits = true }, { words = "Who?" } }, function(m: Machine)
    local talk = begin(m.at, m.kind.model, "tools machine\n")
    same(ask(talk, "my name is Ann"), "One.")
    assert(Fs.write(talk .. "/cons", "wait"))
    waits(function(): boolean return has(talk .. "/log", '"kind":"call"') end)
    assert(Fs.write(talk .. "/later", "who am I?"))
    assert(Fs.write(talk .. "/ctl", "clear\n"))
    same(assert(Fs.read(talk .. "/later")), "Who?")
    assert(m.kind.given(3):find("Ann", 1, true) == nil, m.kind.given(3))
  end)
end

local function test_a_clear_has_the_agent_forget(tmp: string)
  each(tmp, { { words = "One." }, { calls = "", waits = true }, { words = "Who?" } }, function(m: Machine)
    local talk = begin(m.at, m.kind.model, "tools machine\n")
    same(ask(talk, "my name is Ann"), "One.")
    assert(Fs.write(talk .. "/cons", "wait"))
    waits(function(): boolean return has(talk .. "/log", '"kind":"call"') end)
    assert(Fs.write(talk .. "/ctl", "clear\n"))
    m.again()
    same(ask(talk, "who am I?"), "Who?")
    assert(m.kind.given(3):find("Ann", 1, true) == nil, m.kind.given(3))
    assert(has(talk .. "/body", "my name is Ann"))
  end)
end

--- Writes `line` to the `ctl` of `talk`, which refuses it with `words`.
local function refuses(talk: string, line: string, words: string)
  local done, why = Fs.write(talk .. "/ctl", line .. "\n")
  assert(done == nil and tostring(why):find(words, 1, true) ~= nil, tostring(why))
end

local function test_a_judge_decides_while_auto_mode_is_on(tmp: string)
  local kind = api({ { words = "Hi." }, { calls = "one", last = "Well." }, { calls = "two", last = "Good." } })
  local judged: mut {string} = {}
  local judges = false
  local plain = assert(kind.api)
  with(tmp, { ...kind, api = function(id: string, model: string, dir: string): (Agent.Options) | (nil, Failure)
    local made, why = plain(id, model, dir)
    if made == nil then return nil, why end
    return { ...made, judge = if judges then function(call: Agent.Call, session: Agent.Session): string?
      judged[#judged + 1] = call.name .. " " .. tostring(#session.messages)
      return "not that"
    end else nil end }
  end }, function(m: Machine)
    local talk = begin(m.at, "opus", "tools machine\nauto on\n")
    assert(Fs.write(talk .. "/cons", "hi"))
    local none, why = Fs.read(talk .. "/cons")
    assert(none == nil and tostring(why):find("no judge is here", 1, true) ~= nil, tostring(why))
    judges = true
    same(ask(talk, "hi"), "Hi.")
    refuses(talk, "auto maybe", "auto takes on or off")
    assert(ask(talk, "first"):find("Well.", 1, true) ~= nil)
    assert(has(talk .. "/log", "Blocked: not that"))
    assert(Fs.write(talk .. "/ctl", "auto off\n"))
    assert(ask(talk, "second"):find("Good.", 1, true) ~= nil)
    same(table.concat(judged, ", "), "say 4")
  end)
end

--- Runs `body` with the API that does the steps of `script` in turn, and that pauses after a call while `paused` returns true.
local function with_pauses(tmp: string, script: {Step}, paused: function(): boolean, body: function(Machine))
  local kind = api(script)
  local plain = assert(kind.api)
  with(tmp, { ...kind, api = function(id: string, model: string, dir: string): (Agent.Options) | (nil, Failure)
    local made, why = plain(id, model, dir)
    if made == nil then return nil, why end
    return { ...made, pausing = paused }
  end }, body)
end

local function test_a_paused_answer_goes_on_after_a_new_start(tmp: string)
  local pauses, status = true, ""
  with_pauses(tmp, { { calls = "one", only = true }, { calls = "two", last = "Done." }, { words = "Then." } }, function(): boolean
    -- Until the second text waits.
    while pauses and not has(status, '"waiting":1') do
      assert(Clock.sleep(Clock.ms(1)))
    end
    return pauses
  end, function(m: Machine)
    local talk = begin(m.at, "opus", "tools machine\n")
    status = talk .. "/status"
    assert(Fs.write(talk .. "/cons", "first"))
    assert(Fs.write(talk .. "/later", "second"))
    for _ = 1, 2 do
      waits(function(): boolean return has(status, '{"state":"paused","turn":1,"waiting":1}') end)
      same(log_of(talk), "ask first\ncall say\nresult one\npause")
      m.again()
    end
    -- The client does not wait for the answer to the second text.
    local client = assert(Client.open(m.at, talk:match("[^/]+$")!))
    local _client <close> = Defer.new(function() client:close() end)
    local done, why = client:resume()
    assert(done == nil and tostring(why):find("the answer is paused again", 1, true) ~= nil, tostring(why))
    pauses = false
    assert(client:resume())
    same(assert(Fs.read(talk .. "/later")), "Then.")
    same(log_of(talk), "ask first\ncall say\nresult one\npause\nresume\ncall say\nresult two\npause\nresume\nreply Done.\nend\nask second\nreply Then.\nend")
    waits(function(): boolean return has(status, '"idle"') end)
    refuses(talk, "resume", "there is no answer that can go on")
  end)
end

--- A stop can come when the agent has looked for one already.
local function test_a_stop_while_the_answer_pauses(tmp: string)
  local ctl = ""
  with_pauses(tmp, { { calls = "one" } }, function(): boolean
    assert(Fs.write(ctl, "stop\n"))
    return true
  end, function(m: Machine)
    local talk = begin(m.at, "opus", "tools machine\n")
    ctl = talk .. "/ctl"
    assert(Fs.write(talk .. "/cons", "first"))
    waits(function(): boolean return has(talk .. "/status", '"why":"stopped"') end)
    refuses(talk, "resume", "there is no answer that can go on")
  end)
end

--- The text that failed is the last one in the log, and the agent knows only the one before.
local function test_no_resume_goes_on_with_an_older_answer(tmp: string)
  with(tmp, api({ { calls = "", waits = true }, { words = "Never." } }), function(m: Machine)
    local talk = begin(m.at, "opus", "tools machine\n")
    assert(Fs.write(talk .. "/cons", "first"))
    waits(function(): boolean return has(talk .. "/log", '"kind":"call"') end)
    m.again()
    assert(Fs.write(talk .. "/ctl", "auto on\n"))
    assert(Fs.write(talk .. "/cons", "second"))
    waits(function(): boolean return has(talk .. "/status", "no judge is here") end)
    refuses(talk, "resume", "there is no answer that can go on")
  end)
end

--- A reply of the API that stops after the word "Half".
local class Halves is Stream.Reader
  mut gave: boolean

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    if not self.gave then
      self.gave = true
      return 'data: {"type":"message_start","message":{"role":"assistant"}}\n\n' ..
        'data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\n' ..
        'data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Half"}}\n\n'
    end
    local slept, why = Clock.sleep(Clock.minutes(10))
    if slept == nil then return nil, why end
    return false
  end

  function close(self): (true) | (nil, Failure)
    self.gave = true
    return true
  end
end

--- The words that the model had said are in the log, and the model begins that reply again.
local function test_a_reply_that_was_cut_off_is_made_again(tmp: string)
  local kind = api({ { words = "Whole." } })
  local plain = assert(kind.api)
  local hangs = true
  with(tmp, { ...kind, api = function(id: string, model: string, dir: string): (Agent.Options) | (nil, Failure)
    local made, why = plain(id, model, dir)
    if made == nil then return nil, why end
    if not hangs then return made end
    return { ...made, send = function(_: string, _: Http.OpenOptions): (Agent.Reply) | (nil, Failure)
      local body: Halves = { gave = false, skip = nil }
      return { status = 200, headers = {}, body = body }
    end }
  end }, function(m: Machine)
    local talk = begin(m.at, "opus", "")
    assert(Fs.write(talk .. "/cons", "go"))
    waits(function(): boolean return has(talk .. "/log", "Half") end)
    hangs = false
    m.again()
    assert(Fs.write(talk .. "/ctl", "resume\n"))
    same(assert(Fs.read(talk .. "/cons")), "HalfWhole.")
  end)
end

local function test_the_words_before_a_pause_stay_after_a_new_start(tmp: string)
  local halves: Runner = { answers = function(turn: Runner.Turn): (true) | (nil, Failure)
    if turn.resumes then return turn:reply("to the end") end
    assert(turn:reply("half, "))
    turn:pauses()
    return true
  end, unfinished = function(_: string): boolean return true end }
  local kind: Kind = { model = "halves", other = "halves", foreign = "opus", runners = { halves = halves }, given = function(_: integer): string
    return ""
  end }
  with(tmp, kind, function(m: Machine)
    local talk = begin(m.at, "halves", "")
    assert(Fs.write(talk .. "/cons", "go"))
    waits(function(): boolean return has(talk .. "/status", '"paused"') end)
    m.again()
    assert(Fs.write(talk .. "/ctl", "resume\n"))
    same(assert(Fs.read(talk .. "/cons")), "half, to the end")
    waits(function(): boolean return has(talk .. "/status", '"idle"') end)
    same(body_of(talk), "> go\n\nhalf, \n\nto the end\n")
  end)
end

local function test_what_ends_a_paused_answer(tmp: string)
  local pauses = true
  with_pauses(tmp, { { calls = "one", last = "Other." }, { calls = "two" } }, function(): boolean
    return pauses
  end, function(m: Machine)
    local talk = begin(m.at, "opus", "tools machine\n")
    assert(Fs.write(talk .. "/cons", "first"))
    waits(function(): boolean return has(talk .. "/status", '"paused"') end)
    local none, why = Fs.read(talk .. "/cons")
    assert(none == nil and tostring(why):find("the answer is paused", 1, true) ~= nil, tostring(why))
    same(ask(talk, "other"), "Other.")
    local log = "ask first\ncall say\nresult one\npause\nend the answer was paused, and another text came\nask other\nreply Other.\nend"
    same(log_of(talk), log)
    assert(Fs.write(talk .. "/cons", "third"))
    waits(function(): boolean return has(talk .. "/status", '"paused"') end)
    assert(Fs.write(talk .. "/ctl", "stop\n"))
    same(log_of(talk), log .. "\nask third\ncall say\nresult two\npause\nend stopped")
    assert(has(talk .. "/status", '"idle"'))
    refuses(talk, "resume", "there is no answer that can go on")
  end)
end

local function test_an_answer_that_was_cut_off_goes_on(tmp: string)
  each(tmp, { { words = "Look.", calls = "", waits = true }, { words = "Seen." } }, function(m: Machine)
    local talk = begin(m.at, m.kind.model, "tools machine\n")
    assert(Fs.write(talk .. "/cons", "first"))
    waits(function(): boolean return has(talk .. "/log", '"kind":"call"') end)
    refuses(talk, "resume", "an answer runs already")
    m.again()
    if m.kind.api == nil then
      refuses(talk, "resume", "there is no answer that can go on")
      return
    end
    assert(Fs.write(talk .. "/ctl", "resume\n"))
    same(assert(Fs.read(talk .. "/cons")), "Look.Seen.")
    same((log_of(talk):gsub("\nresult[^\n]*", "")), "ask first\nreply Look.\ncall say\nend the machine stopped before the end of the answer\nresume\nreply Seen.\nend")
  end)
end

--- The worker and what `api` gave are there for more than one answer only with `keeps`.
local function test_what_an_agent_keeps(tmp: string)
  for _, keeps in ipairs({ false, true }) do
    local folder = tmp .. "/" .. tostring(keeps)
    assert(Fs.mkdirs(folder))
    local happened: mut {string} = {}
    local function happens(what: string) happened[#happened + 1] = what end
    local kind = api({ { words = "1" }, { words = "2" }, { words = "3" }, { words = "4" } })
    local plain = assert(kind.api)
    with(folder, { ...kind, keeps = keeps, worker = function(): Worker.Set
      happens("worker")
      return Worker.new()
    end, api = function(id: string, model: string, dir: string): (Agent.Options) | (nil, Failure)
      local made, why = plain(id, model, dir)
      if made == nil then return nil, why end
      happens(model)
      return { ...made, provider = { ...Anthropic.provider, close = function()
        happens("end of " .. model)
      end } }
    end }, function(m: Machine)
      local talk = begin(m.at, "opus", "tools own\n")
      for i, line in ipairs({ "effort low", "effort high", "model sonnet", "dir /tmp" }) do
        assert(Fs.write(talk .. "/ctl", line .. "\n"))
        same(ask(talk, "go"), tostring(i))
      end
      -- Another program deletes the conversation.
      local db <close> = assert(Sessions.open(folder .. "/agents.db"))
      assert(Sessions.delete(db, talk:match("[^/]+$")!))
      same(assert(Fs.read(m.at .. "/index")), "")
      if keeps then happens("closed") end
    end)
    same(table.concat(happened, ", "), if keeps then "opus, worker, sonnet, end of opus, sonnet, end of sonnet, worker, end of sonnet, closed"
      else "opus, worker, end of opus, opus, worker, end of opus, sonnet, worker, end of sonnet, sonnet, worker, end of sonnet" end)
  end
end

local function test_a_budget_ends_an_answer(tmp: string)
  for _, name in ipairs({ "api", "claude" }) do
    assert(Fs.mkdirs(tmp .. "/" .. name))
  end
  with(tmp .. "/api", api({ { calls = "one", last = "never" }, { words = "Yes." } }), function(m: Machine)
    local talk = begin(m.at, "opus", "tools machine\nbudget turns=1\n")
    assert(Fs.write(talk .. "/cons", "first"))
    local none, why = Fs.read(talk .. "/cons")
    assert(none == nil and tostring(why):find("budget is spent", 1, true) ~= nil, tostring(why))
    refuses(talk, "budget turns=few", "budget turns takes a positive whole number: few")
    assert(has(talk .. "/ctl", "\nbudget turns=1\n"))
  end)
  with(tmp .. "/claude", claude({ { words = "Yes." } }), function(m: Machine)
    local talk = begin(m.at, "claude/opus", "")
    same(ask(talk, "hi"), "Yes.")
    refuses(talk, "budget turns=1", "the agent of this conversation has no such setting")
  end)
end

--- This program can be killed when the log has the end and the transcript does not have the last words.
local function test_an_answer_whose_end_is_only_in_the_log(tmp: string)
  with(tmp, claude({ { words = "One." }, { words = "Two." } }), function(m: Machine)
    local talk = begin(m.at, m.kind.model, "")
    same(ask(talk, "first"), "One.")
    same(ask(talk, "second"), "Two.")
    waits(function(): boolean
      return has(talk .. "/body", "Two.") and log_of(talk):find("Two.\nend$") ~= nil
    end)
    local body = body_of(talk)
    do
      local db <close> = assert(Sessions.open(tmp .. "/agents.db"))
      local kept = assert(Sessions.served(db))[1]!
      assert(kept.settled == #assert(Fs.read(talk .. "/log")))
      assert(db:run("DELETE FROM messages WHERE seq = (SELECT max(seq) FROM messages)"))
      -- The line `ask` of the second text was the last one that the transcript had.
      local _, asked = assert(Fs.read(talk .. "/log")):find('"text":"second"}\n', 1, true)
      assert(Sessions.serve(db, { ...kept, settled = asked! }))
    end
    m.again()
    same(assert(Fs.read(talk .. "/cons")), "Two.")
    same(body_of(talk), body)
  end)
end

--- An agent that was cleared while it answered can still try to keep something.
local function test_an_answer_keeps_nothing_after_a_clear(tmp: string)
  local seen: mut {string} = {}
  local late: Runner = { stops = true, answers = function(turn: Runner.Turn): (true) | (nil, Failure)
    seen[#seen + 1] = turn.memory
    assert(turn:remember("early"))
    while turn.text == "wait" and not turn:stopped() do
      assert(Clock.sleep(Clock.ms(1)))
    end
    if turn.text == "wait" then assert(turn:remember("late")) end
    return turn:reply("ok")
  end }
  local kind: Kind = { model = "late", other = "late", foreign = "opus", runners = { late = late }, given = function(_: integer): string
    return ""
  end }
  with(tmp, kind, function(m: Machine)
    local talk = begin(m.at, "late", "")
    same(ask(talk, "one"), "ok")
    assert(Fs.write(talk .. "/cons", "wait"))
    waits(function(): boolean return #seen == 2 end)
    assert(Fs.write(talk .. "/ctl", "clear\n"))
    same(ask(talk, "two"), "ok")
    same(table.concat(seen, ","), ",early,")
  end)
end

local function test_a_failure_has_its_reason(tmp: string)
  each(tmp, { { fails = "no credit" }, { words = "Yes." } }, function(m: Machine)
    local talk = begin(m.at, m.kind.model, "")
    assert(Fs.write(talk .. "/cons", "hi"))
    local none, why = Fs.read(talk .. "/cons")
    assert(none == nil and tostring(why):find("no credit", 1, true) ~= nil, tostring(why))
    waits(function(): boolean return has(talk .. "/log", '"kind":"end"') end)
    assert(has(talk .. "/status", "no credit") and has(talk .. "/status", '"idle"'))
    assert(log_of(talk):find("^ask hi\nend [^\n]*no credit") ~= nil, log_of(talk))
    same(ask(talk, "again"), "Yes.")
  end)
end

local function test_an_answer_ends_with_this_program(tmp: string)
  each(tmp, { { words = "One.", calls = "", waits = true }, { words = "Yes." } }, function(m: Machine)
    local talk = begin(m.at, m.kind.model, "tools machine\n")
    assert(Fs.write(talk .. "/cons", "first"))
    waits(function(): boolean return has(talk .. "/log", '"kind":"call"') end)
    assert(Fs.write(talk .. "/cons", "second ![](files/no.png)"))
    m.again()
    local ENDED <const> = "end the machine stopped before the end of the answer"
    same((log_of(talk):gsub("\nresult[^\n]*", "")), "ask first\nreply One.\ncall say\n" .. ENDED .. "\nask second ![](files/no.png)\n" .. ENDED)
    assert(has(talk .. "/status", '"idle"') and has(talk .. "/body", "One."))
    same(ask(talk, "third"), "Yes.")
    assert(m.kind.given(2):find("first", 1, true) ~= nil)
  end)
end

--- This program can be killed after a line is in the log and before the transcript has it.
local function test_the_transcript_gets_the_last_lines_of_the_log(tmp: string)
  with(tmp, claude({ { words = "One.", calls = "", waits = true } }), function(m: Machine)
    local talk = begin(m.at, m.kind.model, "tools machine\n")
    assert(Fs.write(talk .. "/cons", "first"))
    waits(function(): boolean return has(talk .. "/log", '"kind":"call"') end)
    local db <close> = assert(Sessions.open(tmp .. "/agents.db"))
    local kept = assert(Sessions.served(db))[1]!
    -- The words and the call are in no message yet.
    assert(kept.open and kept.settled < #assert(Fs.read(talk .. "/log")))
    m.again()
    local none, _ = Fs.read(talk .. "/cons")
    assert(none == nil)
    same(body_of(talk), '> first\n\nOne.\n\n```call\nsay {"text":"","wait":true}\n```\n')
  end)
end

local function test_settings_that_do_not_fit(tmp: string)
  each(tmp, { { words = "One." }, { words = "Two." } }, function(m: Machine)
    local talk = begin(m.at, m.kind.model, "tools mine\n")
    local done, why = Fs.write(talk .. "/cons", "hi")
    assert(done == nil and tostring(why):find("no tools 'mine'", 1, true) ~= nil, tostring(why))
    assert(Fs.write(talk .. "/ctl", "tools none\n"))
    same(ask(talk, "hi"), "One.")
    for line, says in pairs({ ["model " .. m.kind.foreign] = "begin a new one", ["dir here"] = "absolute", ["tools mine"] = "no tools" }) do
      done, why = Fs.write(talk .. "/ctl", line .. "\n")
      assert(done == nil and tostring(why):find(says, 1, true) ~= nil, tostring(why))
    end
    assert(Fs.write(talk .. "/ctl", "model " .. m.kind.other .. "\ntools own machine\ndir /\n"))
    same(ask(talk, "hi"), "Two.")
  end)
end

local function test_a_text_with_an_image(tmp: string)
  each(tmp, { { words = "Red." } }, function(m: Machine)
    local talk = begin(m.at, m.kind.model, "")
    assert(Fs.write(talk .. "/files/a.png", assert(Image.encode({ width = 1, height = 1, rgba = "\1\2\3\255" }))))
    same(ask(talk, "what is ![](files/a.png)?"), "Red.")
    assert(m.kind.given(1):find('"media_type":"image/png"', 1, true) ~= nil)
  end)
end

local function test_a_conversation_is_deleted_in_an_answer(tmp: string)
  each(tmp, { { calls = "", waits = true } }, function(m: Machine)
    local talk = begin(m.at, m.kind.model, "tools machine\n")
    assert(Fs.write(talk .. "/cons", "wait"))
    waits(function(): boolean return has(talk .. "/log", '"kind":"call"') end)
    assert(Fs.remove_tree(talk))
    assert(Fs.stat(talk .. "/ctl") == nil and assert(Fs.read(m.at .. "/index")) == "")
    m.again()
    assert(Fs.stat(talk .. "/ctl") == nil)
  end)
end

--- Only an agent with tools of its own asks.
local function test_a_call_waits_for_a_yes(tmp: string)
  with(tmp, claude({ { asks = true, last = "Done." }, { asks = true, last = "Then not." }, { asks = true } }), function(m: Machine)
    local talk = begin(m.at, m.kind.model, "")
    local id = talk:match("[^/]+$")!
    for _, verdict in ipairs({ "allow", "deny" }) do
      assert(Fs.write(talk .. "/cons", verdict))
      waits(function(): boolean return has(talk .. "/status", '"waits"') end)
      assert(Fs.write(m.at .. "/confirm", verdict .. " " .. id .. " t1 no\n"))
      same(assert(Fs.read(talk .. "/cons")), if verdict == "allow" then "Done." else "Then not." end)
      local again, _ = Fs.write(m.at .. "/confirm", "allow " .. id .. " t1\n")
      assert(again == nil)
    end
    same(log_of(talk), "ask allow\ncall Bash\nquestion Bash\ndecision\nresult allow\nreply Done.\nend\n" ..
        "ask deny\ncall Bash\nquestion Bash\ndecision\nresult deny\nreply Then not.\nend")
    assert(Fs.write(talk .. "/cons", "stop"))
    waits(function(): boolean return has(talk .. "/status", '"waits"') end)
    assert(Fs.write(talk .. "/ctl", "stop\n"))
    waits(function(): boolean return has(talk .. "/status", '"idle"') end)
    local late, _ = Fs.write(m.at .. "/confirm", "allow " .. id .. " t1\n")
    assert(late == nil)
  end)
end

--- Writers that share a conversation get their own answers.
local function test_each_name_has_its_own_answer(tmp: string)
  each(tmp, { { words = "To Ann." }, { words = "To all." }, { words = "To Bob." } }, function(m: Machine)
    local talk = begin(m.at, m.kind.model, "")
    assert(has(talk .. "/status", '"turn":0'))
    for i, one in ipairs({ { "as/ann", "To Ann." }, { "cons", "To all." }, { "as/bob", "To Bob." } }) do
      assert(Fs.write(talk .. "/" .. one[1]!, "from " .. one[1]!))
      same(assert(Fs.read(talk .. "/" .. one[1]!)), one[2]!)
      waits(function(): boolean return has(talk .. "/status", ('"idle","turn":%d,'):format(i)) end)
    end
    same(assert(Fs.read(talk .. "/as/ann")), "To Ann.")
    same(assert(Fs.read(talk .. "/cons")), "To all.")
    same(assert(Fs.read(talk .. "/as/eve")), "")
    same(table.concat(assert(Fs.list(talk .. "/as")), " "), "ann bob")
    local log = assert(Fs.read(talk .. "/log"))
    assert(log:find('"text":"from as/ann","by":"ann"}\n', 1, true) ~= nil and log:find('"text":"from cons"}\n', 1, true) ~= nil, log)
    m.again()
    assert(has(talk .. "/status", '"turn":3'))
    -- Only the last answer is still there.
    same(assert(Fs.read(talk .. "/as/bob")), "To Bob.")
    same(assert(Fs.read(talk .. "/cons")), "")
    same(table.concat(assert(Fs.list(talk .. "/as")), " "), "bob")
  end)
end

--- A text that the agent cannot take has none of the words before it, also after a new start.
local function test_a_refused_text_has_no_words_of_another(tmp: string)
  each(tmp, { { words = "To Ann.", calls = "", waits = true } }, function(m: Machine)
    local talk = begin(m.at, m.kind.model, "tools machine\n")
    assert(Fs.write(talk .. "/as/ann", "first"))
    waits(function(): boolean return has(talk .. "/log", '"kind":"call"') end)
    assert(Fs.write(talk .. "/as/bob", "second ![](files/no.png)"))
    assert(Fs.write(talk .. "/ctl", "stop\n"))
    waits(function(): boolean return has(talk .. "/status", '"idle","turn":2,') end)
    for _ = 1, 2 do
      local fd = assert(sys.open(talk .. "/as/bob", sys.O_RDONLY))
      local got, why = sys.read(fd, 100)
      assert(got == nil and tostring(why) ~= "", tostring(got))
      assert(sys.close(fd))
      m.again()
    end
  end)
end

--- The folder of a conversation has the time of its last text.
local function test_the_folder_has_the_time_of_the_last_text(tmp: string)
  local second = Clock.seconds(1)
  with(tmp, claude({ { words = "One." }, { words = "Two." } }), function(m: Machine)
    local before = Clock.now_ns() // second
    local talk = begin(m.at, m.kind.model, "")
    assert(assert(Fs.stat(talk)).mtime >= before)
    same(ask(talk, "first"), "One.")
    waits(function(): boolean return has(talk .. "/status", '"idle"') end)
    do
      local db <close> = assert(Sessions.open(m.at:match("^(.*)/")! .. "/agents.db"))
      local kept = assert(Sessions.served(db))[1]!
      assert(kept.used // second >= before)
      assert(Sessions.serve(db, { ...kept, used = 1000 * second }))
    end
    m.again()
    assert(assert(Fs.stat(talk)).mtime == 1000)
    assert(Fs.write(talk .. "/ctl", "effort low\n"))
    assert(assert(Fs.stat(talk)).mtime == 1000)
    same(ask(talk, "second"), "Two.")
    assert(assert(Fs.stat(talk)).mtime >= before)
  end)
end

--- The next start of this program puts the texts that waited in the log, with the names of those who sent them.
local function test_a_text_that_waits_keeps_its_name(tmp: string)
  each(tmp, { { calls = "", waits = true } }, function(m: Machine)
    local talk = begin(m.at, m.kind.model, "tools machine\n")
    assert(Fs.write(talk .. "/as/ann", "first"))
    waits(function(): boolean return has(talk .. "/log", '"kind":"call"') end)
    -- The image has it wait for its turn with each module.
    assert(Fs.write(talk .. "/as/bob", "second ![](files/no.png)"))
    m.again()
    assert(has(talk .. "/log", '"text":"first","by":"ann"}') and has(talk .. "/log", '"text":"second ![](files/no.png)","by":"bob"}'))
    same(table.concat(assert(Fs.list(talk .. "/as")), " "), "ann bob")
    for _, name in ipairs({ "ann", "bob" }) do
      local none, why = Fs.read(talk .. "/as/" .. name)
      assert(none == nil and tostring(why):find("the machine stopped", 1, true) ~= nil, tostring(why))
    end
    same(assert(Fs.read(talk .. "/cons")), "")
  end)
end

--- A conversation is kept over a new start as soon as anyone used it.
local function test_what_has_no_text_yet_is_kept(tmp: string)
  each(tmp, { { words = "Yes." } }, function(m: Machine)
    local talk = begin(m.at, m.kind.model, "effort low\ndir /\n")
    local function unset(): string
      return m.at .. "/" .. assert(assert(Fs.read(m.at .. "/clone")):match("^(%w+)\n"))
    end
    local filed, away, unused = unset(), unset(), unset()
    assert(Fs.write(filed .. "/files/a.txt", "a"))
    assert(Fs.write(away .. "/ctl", "archive\n"))
    for _ = 1, 2 do
      m.again()
      assert(Fs.stat(unused) == nil, "nothing is left of one that nobody used")
      same(assert(Fs.read(talk .. "/ctl")), talk:match("[^/]+$")! .. "\ndir /\neffort low\nmodel " .. m.kind.model .. "\n")
      same(assert(Fs.read(filed .. "/files/a.txt")), "a")
      assert(Fs.stat(m.at .. "/archive/" .. away:match("[^/]+$")!) ~= nil)
      same(assert(Fs.read(talk .. "/status")), '{"state":"idle","turn":0,"waiting":0}\n')
    end
    same(ask(talk, "hi"), "Yes.")
  end)
end

--- The file `log` has the time of its last line.
local function test_the_log_has_its_own_time(tmp: string)
  each(tmp, { { words = "One." } }, function(m: Machine)
    local talk = begin(m.at, m.kind.model, "")
    assert(Clock.sleep(Clock.ms(1100)))
    same(ask(talk, "hi"), "One.")
    waits(function(): boolean return has(talk .. "/status", '"idle"') end)
    local last = assert(Fs.read(talk .. "/log")):match('"at":"([^"]*)"[^\n]*\n$')!
    local want = assert(Time.parse_rfc3339(last)) // Clock.seconds(1)
    for _ = 1, 2 do
      assert(assert(Fs.stat(talk .. "/log")).mtime == want)
      -- A setting is no line.
      assert(Clock.sleep(Clock.ms(1100)))
      assert(Fs.write(talk .. "/ctl", "effort low\n"))
      m.again()
    end
  end)
end
