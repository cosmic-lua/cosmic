--- Workload Identity Federation: the identity token exchanged for an
--- access token, kept, and exchanged again before it ends.

local agent_fixture = require("internal.build.agent_fixture")
local Auth = require("cosmic.agent.auth")
local Env = require("cosmic.env")
local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")

Test.policy{ env = { "TMPDIR" } }

local scratch = agent_fixture.scratch

local function test_federation_exchanges_the_identity_token()
  local dir = scratch()
  assert(Fs.write(dir .. "/jwt", "eyJ.file.jwt\n"))
  local env: mut {string: string} = { ANTHROPIC_FEDERATION_RULE_ID = "fdrl_1", ANTHROPIC_ORGANIZATION_ID = "org",
    ANTHROPIC_IDENTITY_TOKEN_FILE = dir .. "/jwt", ANTHROPIC_WORKSPACE_ID = "wrkspc_1" }
  local function get(name: string): string? return env[name] end
  local bodies: mut {{string: Json.Value}} = {}
  local status = 200
  local send = function(method: string, url: string, opts: Http.RequestOptions): (Http.Reply) | (nil, Failure)
    assert(method == "POST" and url == "https://api.test/v1/oauth/token", url)
    local given = opts.body
    local decoded = assert(Json.decode_object(if given is string then given else "" end))
    bodies[#bodies + 1] = decoded
    local reply = assert(Json.encode({ access_token = "sk-ant-oat01-" .. tostring(#bodies), expires_in = 600 }))
    return { status = status, headers = {}, body = reply }
  end
  local now = 0
  Auth.now_ns = function(): integer return now end
  local sign = assert(Auth.from(get, "https://api.test", send))
  local h = assert(sign())
  assert(h["authorization"] == "Bearer sk-ant-oat01-1", h["authorization"])
  local b = assert(bodies[1])
  assert(b["grant_type"] == "urn:ietf:params:oauth:grant-type:jwt-bearer" and b["assertion"] == "eyJ.file.jwt")
  assert(b["federation_rule_id"] == "fdrl_1" and b["organization_id"] == "org" and b["workspace_id"] == "wrkspc_1")
  assert(b["service_account_id"] == nil)
  -- The token is kept until it is near its end, then exchanged again.
  assert(assert(sign())["authorization"] == "Bearer sk-ant-oat01-1" and #bodies == 1)
  now = 590 * 1000000000
  assert(assert(sign())["authorization"] == "Bearer sk-ant-oat01-2" and #bodies == 2)
  now = 2000 * 1000000000
  status = 401
  local refused, why = sign()
  assert(refused == nil and tostring(why):find("federation: HTTP 401") ~= nil, why)
  env["ANTHROPIC_IDENTITY_TOKEN_FILE"] = dir .. "/none"
  local missing, missing_why = sign()
  assert(missing == nil and tostring(missing_why):find("ANTHROPIC_IDENTITY_TOKEN_FILE") ~= nil, missing_why)
  Auth.now_ns = function(): integer return 0 end
  local partial, partial_why = Auth.from(function(name: string): string?
    if name == "ANTHROPIC_FEDERATION_RULE_ID" then return "fdrl_1" end
    return nil
  end, "https://api.test")
  assert(partial == nil and tostring(partial_why):find("no credential") ~= nil)
end

--- A secret is handed on byte for byte, one that is not UTF-8 too, and one that is not set stays so; the variables a
--- child is handed hold none.
local function test_secrets_are_handed_on_as_they_are()
  local odd = "a=b\255\n"
  assert(Env.with("OPENROUTER_API_KEY", odd, function()
    assert(Env.with("ANTHROPIC_AUTH_TOKEN", nil, function()
      local handed = assert(Auth.hand())
      assert(handed.env["OPENROUTER_API_KEY"] == nil and handed.env[Auth.KEYS_VARIABLE] == tostring(Auth.KEYS_FD))
      -- take closes the descriptor it reads, so release has nothing to close here.
      local fd = assert(handed.fds[Auth.KEYS_FD])
      assert(Env.set("OPENROUTER_API_KEY", nil))
      assert(Env.set(Auth.KEYS_VARIABLE, tostring(fd)))
      assert(Auth.take())
      local left, _, errno = sys.read(fd, 1)
      assert(left == nil and errno == sys.EBADF, "take closes the descriptor of the keys")
      assert(Env.get("OPENROUTER_API_KEY") == odd and Env.get("ANTHROPIC_AUTH_TOKEN") == nil)
      assert(Env.get(Auth.KEYS_VARIABLE) == nil)
    end))
  end))
end
