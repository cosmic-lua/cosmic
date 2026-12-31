--- The tool `run` for the conversations of [`cosmic.agent.files`], in a real worker: for an agent that answers outside of this
--- program ([`cosmic.agent.tools_server`]), and for the API of a model.

local type Agent = require("cosmic.agent")
local agent_fixture = require("internal.build.agent_fixture")
local AgentService = require("cosmic.agent.service")
local AgentWorkerFixture = require("internal.build.agent_worker_fixture")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Files = require("cosmic.agent.files")
local Fs = require("cosmic.fs")
local type Http = require("cosmic.http")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Sessions = require("cosmic.agent.sessions")
local Test = require("cosmic.test")
local unix_socket = require("internal.build.unix_socket")
--- What `cosmic agent worker` loads, which the store of this module's run must hold.
local type _ = require("cmd.cosmic.agent")
local type _ = require("cmd.cosmic.verb_list")

Test.policy{ profiles = { "cosmic" }, loopback = { "127.0.0.1" }, timeout = 30 }

local function test_an_agent_outside_runs_a_snippet(tmp: string)
  unix_socket.skip_if_refused(tmp)
  Poll.run(function()
    local talks = assert(AgentService.new({ tools = { "machine" }, answers = function(turn: AgentService.Turn): (true) | (nil, Failure)
      local got, why = turn:mcp({ jsonrpc = "2.0", id = "c", method = "tools/call", params = { name = "run", arguments = { code = turn.text } } })
      if got == nil then return nil, why end
      return turn:reply(assert(Json.encode(got["result"]!)))
    end }, tmp .. "/kept.db"))
    local service <close> = assert(Directory.serve(tmp .. "/n", talks.at))
    local agents = assert(Files.open({ db = assert(Sessions.open(tmp .. "/agents.db")), cwd = tmp, worker = AgentWorkerFixture.set,
      service = function(_: string): string return tmp .. "/n" end }))
    local served <close> = assert(Directory.serve(tmp .. "/agent", agents.at))
    local talk = tmp .. "/agent/" .. assert(Fs.read(tmp .. "/agent/new/ctl")):match("^id (%w+)")!
    assert(Fs.write(talk .. "/ctl", "model echo\ntools machine\n"))
    assert(Fs.write(talk .. "/cons", 'local Fs = require("cosmic.fs") assert(Fs.write("here", "x")) print(1 + 1)'))
    local said = assert(Fs.read(talk .. "/cons"))
    assert(said == '{"content":[{"text":"2\\n","type":"text"}],"isError":false}', said)
    assert(Fs.read(tmp .. "/here") == "x")
    -- The whole of a long output is there for the next snippet.
    assert(Fs.write(talk .. "/cons", "print(('x'):rep(9000))"))
    local output = assert(Fs.read(talk .. "/cons")):match("kept as output (%w+)")!
    assert(Fs.write(talk .. "/cons", 'print(#Host.output("' .. output .. '"))'))
    said = assert(Fs.read(talk .. "/cons"))
    assert(said:find('"900[01]\\n"') ~= nil, said)
    assert(not served.closed and not service.closed)
    agents:close()
    talks.close()
  end)
end

local function test_the_api_of_a_model_runs_a_snippet(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local api = agent_fixture.api({
    { content = { { type = "tool_use", id = "t1", name = "run", input = { code = "print(1 + 1)" } } }, stop_reason = "tool_use" }, agent_fixture.text_reply("Two."),
  })
  Poll.run(function()
    local agents <close> = assert(Files.open({ db = assert(Sessions.open(tmp .. "/agents.db")), cwd = tmp, worker = AgentWorkerFixture.set,
      api = function(_: string, model: string): (Agent.Options) | (nil, Failure)
        return { model = model, sign = agent_fixture.keyed("k"), base_url = "https://api.test", system = "", where = "", cwd = tmp, send = api.send }
      end,
      service = function(name: string): (string) | (nil, Failure) return nil, Failure.new(name) end }))
    local served <close> = assert(Directory.serve(tmp .. "/agent", agents.at))
    local talk = tmp .. "/agent/" .. assert(Fs.read(tmp .. "/agent/new/ctl")):match("^id (%w+)")!
    assert(Fs.write(talk .. "/ctl", "model opus\ntools machine\n"))
    assert(Fs.write(talk .. "/cons", "add"))
    assert(Fs.read(talk .. "/cons") == "Two.")
    assert(assert(Fs.read(talk .. "/log")):find('"kind":"result","id":"t1","text":"2\\n","is_error":false', 1, true) ~= nil, assert(Fs.read(talk .. "/log")))
    assert(not served.closed)
  end)
end

local function test_a_text_that_comes_while_the_worker_ends(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local api = agent_fixture.api({
    { content = { { type = "tool_use", id = "t1", name = "run", input = { code = "print(1 + 1)" } } }, stop_reason = "tool_use" }, agent_fixture.text_reply("Two."), agent_fixture.text_reply("Three."),
  })
  local talk = ""
  Poll.run(function()
    local agents <close> = assert(Files.open({ db = assert(Sessions.open(tmp .. "/agents.db")), cwd = tmp, worker = AgentWorkerFixture.set,
      api = function(_: string, model: string): (Agent.Options) | (nil, Failure)
        return { model = model, sign = agent_fixture.keyed("k"), base_url = "https://api.test", system = "", where = "", cwd = tmp, send = function(url: string, o: Http.OpenOptions): (Agent.Reply) | (nil, Failure)
          if #api.sent == 1 then assert(Fs.write(talk .. "/ctl", "tools none\n")) end
          return api.send(url, o)
        end }
      end,
      service = function(name: string): (string) | (nil, Failure) return nil, Failure.new(name) end }))
    local served <close> = assert(Directory.serve(tmp .. "/agent", agents.at))
    talk = tmp .. "/agent/" .. assert(Fs.read(tmp .. "/agent/new/ctl")):match("^id (%w+)")!
    assert(Fs.write(talk .. "/ctl", "model opus\ntools machine\n"))
    assert(Fs.write(talk .. "/cons", "add"))
    assert(assert(Fs.read(talk .. "/cons")) == "Two.")
    assert(Fs.write(talk .. "/cons", "again"))
    assert(assert(Fs.read(talk .. "/cons")) == "Three.")
    assert(not served.closed)
  end)
end
