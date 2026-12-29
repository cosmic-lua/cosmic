--- [`Provider.at`]: a provider whose API is at a Unix socket.

local Anthropic = require("cosmic.agent.anthropic")
local Agent = require("cosmic.agent")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Provider = require("cosmic.agent.provider")
local Server = require("cosmic.http.server")
local Test = require("cosmic.test")

--- A network namespace of the test's own, which a unix socket needs.
Test.policy{ loopback = { "127.0.0.1" } }

--- What listens at the socket gets the request of the API over plain HTTP, and its reply is the model's.
local function test_an_api_at_a_socket(tmp: string)
  local path = tmp .. "/anthropic.sock"
  local asked: mut {string} = {}
  assert(Server.serve{ listeners = { Net.unix(path) },
    handle = function(request: Server.Request): Server.Reply
      asked[#asked + 1] = request.path .. " " .. (request.headers["host"] or "") .. " " .. (request.headers["x-api-key"] or "no key")
      local events: {{string: Json.Value}} = { { type = "message_start", message = { role = "assistant" } },
        { type = "content_block_start", index = 0, content_block = { type = "text", text = "" } },
        { type = "content_block_delta", index = 0, delta = { type = "text_delta", text = "by socket" } },
        { type = "content_block_stop", index = 0 }, { type = "message_delta", delta = { stop_reason = "end_turn" } }, { type = "message_stop" } }
      local body = ""
      for _, event in ipairs(events) do
        body = body .. "data: " .. assert(Json.encode(event)) .. "\n\n"
      end
      return { status = 200, headers = { ["Content-Type"] = "text/event-stream" }, body = body }
    end,
    on_ready = function(_: {Net.Address}, server: Net.Server)
      Poll.spawn(function()
        local s = Agent.new({ provider = Provider.at(Anthropic.provider, path), sign = function(): {string: string}
          return {}
        end, cwd = tmp, system = "S", tools = {} })
        assert(s:prompt("hello"))
        local last = Json.object_of(s.messages[#s.messages]) or {}
        assert(Json.encode(last["content"]!) == '[{"text":"by socket","type":"text"}]')
        server:stop()
      end)
    end })
  assert(asked[1] == "/v1/messages api.anthropic.com no key", asked[1])
end
