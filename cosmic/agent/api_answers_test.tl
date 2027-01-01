--- Conversations as files that the API of a model answers.

local type Agent = require("cosmic.agent")
local agent_fixture = require("internal.build.agent_fixture")
local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Files = require("cosmic.agent.srv")
local Fs = require("cosmic.fs")
local type Http = require("cosmic.http")
local Image = require("cosmic.image")
local Attachment = require("cosmic.agent.attachment")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Sessions = require("cosmic.agent.sessions")
local String = require("cosmic.string")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Tools = require("cosmic.agent.tools")

Test.policy{ env = { "TMPDIR" }, loopback = { "127.0.0.1" } }

local NOTHING <const>: {string: Json.Value} = {}
local text_reply = agent_fixture.text_reply
local say_call = agent_fixture.say_call

--- What a test has.
local record Machine
  --- Where the conversations are.
  at: string
  api: agent_fixture.Api
  --- The models that were asked for, in order.
  asked: mut {string}
  --- Closes the conversations, and opens them again.
  again: function()
end

--- Runs `body` with conversations that an API answers with `replies`. `before` runs before each request.
local function machine(tmp: string, replies: {Json.Value}, body: function(Machine), before?: function(n: integer), tools?: {Tools.Tool})
  local api = agent_fixture.api(replies)
  local asked: mut {string} = {}
  Poll.run(function()
    local function start(): Files.Set, Directory.Served
      local agents = assert(Files.open({ db = assert(Sessions.open(tmp .. "/agents.db")), cwd = "/", tools = tools or { agent_fixture.SAY },
        api = function(id: string, model: string, dir: string): (Agent.Options) | (nil, Failure)
          asked[#asked + 1] = model
          if model == "haiku" then return nil, Failure.new("no key") end
          return { model = model, sign = agent_fixture.keyed("k"), base_url = "https://api.test", system = "Be brief.", where = "You are " .. id .. " in " .. dir, cwd = "/",
            send = function(url: string, options: Http.OpenOptions): (Agent.Reply) | (nil, Failure)
              if before ~= nil then before(#api.sent + 1) end
              return api.send(url, options)
            end }
        end,
        service = function(name: string): (string) | (nil, Failure)
          return nil, Failure.new("no service " .. name)
        end }))
      return agents, assert(Directory.serve(tmp .. "/agent", agents.at))
    end
    local agents, served = start()
    body({ at = tmp .. "/agent", api = api, asked = asked, again = function()
      served:close()
      agents:close()
      agents, served = start()
    end })
    served:close()
    agents:close()
  end)
end

--- Begins a conversation with the lines `settings`, and returns its directory.
local function begin(at: string, settings: string): string
  local ctl = assert(sys.open(at .. "/clone", sys.O_RDWR))
  assert(sys.write(ctl, settings))
  local said = assert(sys.read(ctl, 100))
  assert(sys.close(ctl))
  return at .. "/" .. assert(said:match("^id (%w+)\n"))
end

--- Returns the kinds of the lines in the log of `talk`, each with its `text`, `name` or `why`. Checks the numbers of the lines.
local function log_of(talk: string): string
  local out: mut {string} = {}
  local turn = 0
  for text in assert(Fs.read(talk .. "/log")):gmatch("([^\n]*)\n") do
    local line = assert(Json.decode_object(text))
    if line["kind"] == "ask" then turn = turn + 1 end
    assert(line["line"] == #out + 1 and line["turn"] == turn, text)
    local says = Json.string_of(line["text"]) or Json.string_of(line["name"]) or Json.string_of(line["why"]) or ""
    if line["kind"] == "usage" then
      says = tostring(line["input"]) .. " " .. tostring(line["output"]) .. " " .. tostring(line["held"])
    end
    out[#out + 1] = (Json.string_of(line["kind"])! .. " " .. says):gsub(" $", "")
  end
  return table.concat(out, "\n")
end

local function waits(is: function(): boolean)
  while not is() do
    assert(Clock.sleep(Clock.ms(1)))
  end
end

local function idle(talk: string)
  waits(function(): boolean
    return assert(Fs.read(talk .. "/status")):find('"idle"', 1, true) ~= nil
  end)
end

local function body_of(talk: string): string
  return (assert(Fs.read(talk .. "/body")):gsub("%d+%-%d%d%-%d%dT%d%d:%d%d:%d%dZ\n\n", ""))
end

local function same(said: string, want: string) assert(said == want, said) end

local function test_an_api_answers_with_the_tools_of_the_machine(tmp: string)
  machine(tmp, { { content = { { type = "text", text = "Let me see." }, say_call("t1", "two files") }, stop_reason = "tool_use", usage = { input_tokens = 10, output_tokens = 5 } },
    { content = { { type = "text", text = "Two." } }, stop_reason = "end_turn", usage = { input_tokens = 20, output_tokens = 1 } }, text_reply("Again.") }, function(m: Machine)
      local talk = begin(m.at, "model opus\ntools machine\neffort high\n")
      assert(Fs.write(talk .. "/cons", "how many?"))
      same(assert(Fs.read(talk .. "/cons")), "Let me see.\n\nTwo.")
      same(log_of(talk), 'ask how many?\nreply Le\nreply t me see.\ncall say\nresult two files\nreply \n\n\nreply Tw\nreply o.\nusage 30 6 21\nend')
      same(body_of(talk), "> how many?\n\nLet me see.\n\n```call\nsay {\"text\":\"two files\",\"wait\":false}\n```\n\n```result\ntwo files\n```\n\nTwo.\n")
      local sent = agent_fixture.sent(m.api, 1)
      assert(sent["model"] == "opus" and m.asked[1] == "opus")
      assert(agent_fixture.said_whole(m.api, 1):find('"effort":"high"', 1, true) ~= nil)
      assert(#Json.array_of(sent["tools"])! == 1)
      -- After a new start of the program, the model has all that was said, and the log goes on.
      m.again()
      assert(Fs.write(talk .. "/ctl", "model sonnet\ntools none\n"))
      assert(Fs.write(talk .. "/cons", "and now?"))
      same(assert(Fs.read(talk .. "/cons")), "Again.")
      assert(String.ends_with(log_of(talk), "ask and now?\nreply Ag\nreply ain.\nusage 0 0 nil\nend"), log_of(talk))
      local again = agent_fixture.sent(m.api, 3)
      assert(again["model"] == "sonnet" and #Json.array_of(again["messages"])! == 5 and #Json.array_of(again["tools"])! == 0)
    end)
end

local function test_settings_and_keys_that_do_not_fit(tmp: string)
  machine(tmp, { text_reply("ok") }, function(m: Machine)
    local talk = begin(m.at, "model opus\ntools own\n")
    local done, why = Fs.write(talk .. "/cons", "hi")
    assert(done == nil and tostring(why):find("no tools 'own'", 1, true) ~= nil, tostring(why))
    -- A key can come later.
    assert(Fs.write(talk .. "/ctl", "tools none\nmodel haiku\n"))
    assert(Fs.write(talk .. "/cons", "hi"))
    local none, unanswered = Fs.read(talk .. "/cons")
    assert(none == nil and tostring(unanswered):find("no key", 1, true) ~= nil, tostring(unanswered))
    assert(Fs.write(talk .. "/ctl", "model opus\n"))
    assert(Fs.write(talk .. "/cons", "hi"))
    same(assert(Fs.read(talk .. "/cons")), "ok")
    for line, says in pairs({ ["model claude/opus"] = "begin a new one", ["dir here"] = "absolute", ["tools own"] = "no tools" }) do
      done, why = Fs.write(talk .. "/ctl", line .. "\n")
      assert(done == nil and tostring(why):find(says, 1, true) ~= nil, tostring(why))
    end
    -- A model of OpenRouter has a slash of its own.
    assert(Fs.write(talk .. "/ctl", "model openrouter/meta/llama\n"))
    assert(Fs.write(talk .. "/cons", "hi"))
    idle(talk)
    assert(m.asked[#m.asked] == "meta/llama")
    assert(log_of(talk):find("end no more replies$") ~= nil, log_of(talk))
    same(assert(Fs.read(talk .. "/status")), '{"state":"idle","waiting":0,"why":"no more replies"}\n')
  end)
end

local function test_a_stop_ends_the_call_and_what_waits(tmp: string)
  machine(tmp, { { content = { say_call("t1", "", true) }, stop_reason = "tool_use" }, text_reply("Yes.") }, function(m: Machine)
    local talk = begin(m.at, "model opus\ntools machine\n")
    assert(Fs.write(talk .. "/cons", "wait"))
    waits(function(): boolean return log_of(talk):find("call say", 1, true) ~= nil end)
    assert(Fs.write(talk .. "/cons", "never"))
    assert(Fs.write(talk .. "/ctl", "clear\n"))
    idle(talk)
    same(log_of(talk):gsub("\nusage[^\n]*", ""), "ask wait\ncall say\nresult Stopped\nend stopped\nask never\nend stopped")
    -- The model does not have what was said before `clear`.
    assert(Fs.write(talk .. "/cons", "there?"))
    same(assert(Fs.read(talk .. "/cons")), "Yes.")
    assert(not agent_fixture.said(m.api, 2):find("wait", 1, true), agent_fixture.said(m.api, 2))
  end)
end

local function test_a_text_that_comes_while_the_agent_works(tmp: string)
  local talk = ""
  machine(tmp, { { content = { { type = "text", text = "One." }, say_call("t1", "done") }, stop_reason = "tool_use" }, text_reply("Both.") }, function(m: Machine)
    talk = begin(m.at, "model opus\ntools machine\n")
    assert(Fs.write(talk .. "/cons", "first"))
    waits(function(): boolean return #m.api.sent == 2 end)
    idle(talk)
    same(assert(Fs.read(talk .. "/cons")), "Both.")
    same(log_of(talk):gsub("\nusage[^\n]*", ""), "ask first\nreply On\nreply e.\nend\nask second\nreply Bo\nreply th.\nend")
    -- As in any chat of cosmic, the calls that did not begin are left out.
    assert(agent_fixture.said(m.api, 2):find("Skipped.*second") ~= nil)
  end, function(n: integer)
    if n == 1 then assert(Fs.write(talk .. "/cons", "second")) end
  end)
end

local function test_a_clear_holds_if_the_machine_stops(tmp: string)
  machine(tmp, { { content = { say_call("t1", "", true) }, stop_reason = "tool_use" }, text_reply("Yes.") }, function(m: Machine)
    local talk = begin(m.at, "model opus\ntools machine\n")
    assert(Fs.write(talk .. "/cons", "wait"))
    waits(function(): boolean return log_of(talk):find("call say", 1, true) ~= nil end)
    assert(Fs.write(talk .. "/ctl", "clear\n"))
    m.again()
    assert(Fs.write(talk .. "/cons", "there?"))
    same(assert(Fs.read(talk .. "/cons")), "Yes.")
    assert(not agent_fixture.said(m.api, 2):find("wait", 1, true), agent_fixture.said(m.api, 2))
  end)
end

local function test_a_tool_that_gives_the_answer(tmp: string)
  local given: Tools.Tool = { name = "given", snippet = "", guidelines = {}, description = "", schema = { type = "object" },
    run = function(_: Tools.Object, _: Tools.Context): Tools.Result
      return { text = "", is_error = false, answer = "Given." }
    end }
  machine(tmp, { { content = { { type = "tool_use", id = "t1", name = "given", input = NOTHING }, { type = "text", text = "After." } }, stop_reason = "tool_use" } }, function(m: Machine)
    local talk = begin(m.at, "model opus\ntools machine\n")
    assert(Fs.write(talk .. "/cons", "x"))
    same(assert(Fs.read(talk .. "/cons")), "After.\n\nGiven.")
  end, nil, { given })
end

local function test_an_answer_ends_with_the_machine(tmp: string)
  machine(tmp, { { content = { { type = "text", text = "One." }, say_call("t1", "", true) }, stop_reason = "tool_use" }, text_reply("Yes.") }, function(m: Machine)
    local talk = begin(m.at, "model opus\ntools machine\n")
    assert(Fs.write(talk .. "/cons", "first"))
    waits(function(): boolean return log_of(talk):find("call say", 1, true) ~= nil end)
    assert(Fs.write(talk .. "/cons", "second ![](files/no.png)"))
    m.again()
    local ENDED <const> = "end the machine stopped before the end of the answer"
    local said = log_of(talk)
    assert(String.ends_with(said, ENDED .. "\nask second ![](files/no.png)\n" .. ENDED), said)
    assert(assert(Fs.read(talk .. "/status")):find('"idle"', 1, true) ~= nil)
    -- The API refuses a call without a result.
    assert(Fs.write(talk .. "/cons", "third"))
    same(assert(Fs.read(talk .. "/cons")), "Yes.")
    assert(agent_fixture.said(m.api, 2):find('"tool_use_id":"t1"', 1, true) ~= nil)
  end)
end

local function test_images_go_both_ways_with_an_api(tmp: string)
  local png = assert(Image.encode({ width = 1, height = 1, rgba = "\1\2\3\255" }))
  local shot: Tools.Tool = { name = "shot", snippet = "", guidelines = {}, description = "", schema = { type = "object" },
    run = function(_: Tools.Object, _: Tools.Context): Tools.Result
      return { text = "a shot", is_error = false, images = { assert(Attachment.new(png, "image")) } }
    end }
  machine(tmp, { { content = { { type = "tool_use", id = "t1", name = "shot", input = NOTHING } }, stop_reason = "tool_use" }, text_reply("Red.") }, function(m: Machine)
    local talk = begin(m.at, "model opus\ntools machine\n")
    assert(Fs.write(talk .. "/files/a.png", png))
    assert(Fs.write(talk .. "/cons", "what is ![](files/a.png)?"))
    same(assert(Fs.read(talk .. "/cons")), "Red.")
    assert(agent_fixture.said(m.api, 1):find('"media_type":"image/png"', 1, true) ~= nil)
    local name = assert(log_of(talk):match("result a shot\n!%[%]%(files/(%w+%.png)%)"), log_of(talk))
    assert(assert(Fs.read(talk .. "/files/" .. name)) == assert(Fs.read(talk .. "/files/a.png")))
    assert(body_of(talk):find("```\n\n![](files/" .. name .. ")\n\nRed.", 1, true) ~= nil, body_of(talk))
  end, nil, { shot })
end

local function test_a_conversation_is_deleted_while_the_api_answers(tmp: string)
  machine(tmp, { { content = { say_call("t1", "", true) }, stop_reason = "tool_use" } }, function(m: Machine)
    local talk = begin(m.at, "model opus\ntools machine\n")
    assert(Fs.write(talk .. "/cons", "wait"))
    waits(function(): boolean return log_of(talk):find("call say", 1, true) ~= nil end)
    assert(Fs.write(talk .. "/ctl", "delete\n"))
    assert(Fs.stat(talk .. "/ctl") == nil and assert(Fs.read(m.at .. "/index")) == "")
    m.again()
    assert(Fs.stat(talk .. "/ctl") == nil)
  end)
end
