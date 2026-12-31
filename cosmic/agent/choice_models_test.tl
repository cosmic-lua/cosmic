--- [`Choice.models`]: the models that a socket agent-NAME lists.

local Choice = require("cosmic.agent.choice")
local Env = require("cosmic.env")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local Test = require("cosmic.test")

--- A network namespace of the test's own, which a unix socket needs.
Test.policy{ loopback = { "127.0.0.1" } }

--- What listens at agent-NAME lists its models at /v1/models, and each is NAME/MODEL.
local function test_a_socket_agent_lists_its_models(tmp: string)
  local path = tmp .. "/agent-team.sock"
  local asked: mut {string} = {}
  local got: {string}? = nil
  assert(Env.with("COSMIC_SOCKETS", path, function()
    assert(Server.serve{ listeners = { Net.unix(path) },
      handle = function(request: Server.Request): Server.Reply
        asked[#asked + 1] = request.method .. " " .. request.path
        local list: {string: Json.Value} = { data = { { type = "model", id = "default" }, { type = "model", id = "fast" },
          { type = "model" } }, has_more = false }
        return { status = 200, headers = { ["Content-Type"] = "application/json" }, body = assert(Json.encode(list)) }
      end,
      on_ready = function(_: {Net.Address}, server: Net.Server)
        Poll.spawn(function()
          got = assert(Choice.models("team"))
          server:stop()
        end)
      end })
  end))
  assert(asked[1] == "GET /v1/models", asked[1])
  local names = assert(got)
  assert(#names == 2 and names[1] == "team/default" and names[2] == "team/fast", table.concat(names, " "))
end

--- A name with no socket, or a socket that gives no list, has no models.
local function test_no_list_is_a_failure(tmp: string)
  local none, why = Choice.models("nobody")
  assert(none == nil and tostring(why):find("agent-nobody", 1, true) ~= nil, tostring(why))
  local path = tmp .. "/agent-quiet.sock"
  local failed: string? = nil
  assert(Env.with("COSMIC_SOCKETS", path, function()
    assert(Server.serve{ listeners = { Net.unix(path) },
      handle = function(_: Server.Request): Server.Reply
        return { status = 404, body = "{}" }
      end,
      on_ready = function(_: {Net.Address}, server: Net.Server)
        Poll.spawn(function()
          local list, trouble = Choice.models("quiet")
          failed = if list == nil then tostring(trouble) else "a list" end
          server:stop()
        end)
      end })
  end))
  local said = assert(failed)
  assert(said:find("404", 1, true) ~= nil, said)
end
