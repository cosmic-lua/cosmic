local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Net = require("cosmic.net")
local Server = require("cosmic.http.server")
local Signer = require("eval.signer")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" }, profiles = { "system" } }

local function test_a_request_is_signed_with_the_token_of_its_moment(tmp: string)
  local file = tmp .. "/token"
  local env: {string: string} = { ANTHROPIC_AUTH_TOKEN_FILE = file }
  local seen: mut {Server.Request} = {}
  local bodies: mut {string} = {}
  local base = ""
  -- One server is both: the API's paths start with /api.
  local spec: Server.ServeSpec = { handle = function(request: Server.Request): Server.Reply
    if request.path:match("^/api/") == nil then return Signer.handle(request, base, "word", env) end
    seen[#seen + 1] = request
    local body = assert(Stream.read_all(request.body))
    bodies[#bodies + 1] = body
    return { status = 529, headers = { ["Retry-After"] = "7", ["Content-Type"] = "text/event-stream" }, body = "data: 1\n\n" }
  end }
  assert(Server.serving(spec, function(at: Net.Address)
    local url = "http://127.0.0.1:" .. tostring(assert(at.port))
    base = url .. "/api"
    local function ask(path: string, headers: {string: string}): Http.Reply
      return assert(Http.request("POST", url .. path, { headers = headers, body = "{}", timeout_ns = Clock.seconds(10) }))
    end
    for _, token in ipairs({ "one", "two" }) do
      assert(Fs.write(file, token))
      local got = ask("/v1/messages?beta=true", { ["x-api-key"] = "word", ["anthropic-beta"] = "b" })
      assert(got.status == 529 and got.body == "data: 1\n\n" and got.headers["retry-after"] == "7")
    end
    assert(ask("/v1/messages", { ["x-api-key"] = "other" }).status == 401)
    assert(ask("/v1/messages", { authorization = "Bearer word" }).status == 401)
    assert(ask("/other", { ["x-api-key"] = "word" }).status == 404)
  end))
  assert(#seen == 2, "the refused requests reached the API")
  for i, token in ipairs({ "one", "two" }) do
    local request = seen[i]!
    assert(request.target == "/api/v1/messages?beta=true" and bodies[i] == "{}")
    assert(request.headers["authorization"] == "Bearer " .. token and request.headers["x-api-key"] == nil)
    assert(request.headers["anthropic-beta"] == "b,oauth-2025-04-20")
  end
end

local function test_a_command_gets_the_address_and_no_credential(tmp: string)
  local out = tmp .. "/env"
  local env = { ANTHROPIC_AUTH_TOKEN_FILE = "/none", ANTHROPIC_FEDERATION_RULE_ID = "r", OUT = out, PATH = "/bin" }
  local status = assert(Signer.run({ "/bin/sh", "-c",
    "echo \"$ANTHROPIC_BASE_URL ${#ANTHROPIC_API_KEY} [$ANTHROPIC_AUTH_TOKEN_FILE$ANTHROPIC_FEDERATION_RULE_ID]\" > \"$OUT\"; exit 3" },
    env, "http://127.0.0.1:1"))
  assert(status == 3)
  local said = assert(Fs.read(out))
  assert(said:match("^http://127%.0%.0%.1:%d+ 43 %[%]\n$") ~= nil, said)
end
