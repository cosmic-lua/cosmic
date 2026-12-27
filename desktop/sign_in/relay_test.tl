--- Holds [`desktop.sign_in.relay`], with a GitHub of the test's own.
local type Failure = require("cosmic.failure")
local GithubDevice = require("cosmic.github_device")
local GithubSignIn = require("cosmic.agent.github_sign_in")
local GithubFixture = require("internal.build.github_fixture")
local type Http = require("cosmic.http")
local Json = require("cosmic.json")
local Relay = require("desktop.sign_in.relay")
local Web = require("cosmic.web")

local DEVICE <const>, TOKEN <const> = "/login/device/code", "/login/oauth/access_token"
local JSON <const>: {string: string} = { ["Content-Type"] = "application/json", ["Origin"] = "https://use.cosmic.as" }

local function relay(replies: {GithubFixture.Reply}, sent: mut {GithubFixture.Sent}, minute?: integer): Web.TestClient
  return Web.test_client(Relay.app{ request = GithubFixture.fake(replies, sent).request, minute = minute })
end

local function test_a_sign_in_goes_through()
  local sent: mut {GithubFixture.Sent} = {}
  local client = relay({ { status = 200, body = '{"device_code":"dc1","user_code":"WDJB-MJHT","verification_uri":"https://github.com/login/device"}' },
    { status = 200, body = '{"error":"authorization_pending"}' }, { status = 200, body = '{"access_token":"ghu_1","refresh_token":"ghr_1","expires_in":28800}' },
    { status = 200, body = '{"access_token":"ghu_2","refresh_token":"ghr_2","expires_in":28800}' } }, sent)
  local opts: GithubDevice.Options = { timeout_ns = 1, web = "https://relay.example", request = function(method: string, url: string, how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
    local body = how.body
    local got = client:request(method, (url:gsub("^https://relay%.example", "")), { body = if body is string then body else "" end, headers = JSON })
    assert(got.headers["access-control-allow-origin"] == "*" and got.headers["cache-control"] == "no-store")
    return { status = got.status, headers = {}, body = got.body }
  end }
  local code = assert(GithubDevice.start(GithubSignIn.CLIENT, opts))
  assert(code.user_code == "WDJB-MJHT")
  assert(assert(GithubDevice.poll(GithubSignIn.CLIENT, code.device_code, opts)).token == nil)
  assert(assert(GithubDevice.poll(GithubSignIn.CLIENT, code.device_code, opts)).token!.token == "ghu_1")
  assert(assert(GithubDevice.refresh(GithubSignIn.CLIENT, "ghr_1", opts)).token == "ghu_2")
  assert(sent[1]!.url == "https://github.com" .. DEVICE and sent[4]!.url == "https://github.com" .. TOKEN)
  assert(sent[2]!.body["device_code"] == "dc1" and sent[4]!.body["refresh_token"] == "ghr_1")
end

local function test_nothing_else_goes_through()
  local sent: mut {GithubFixture.Sent} = {}
  local client = relay({}, sent)
  local function status(path: string, body: {string: Json.Value} | string): integer
    return client:request("POST", path, { headers = JSON, body = if body is string then body else assert(Json.encode(body)) end }).status
  end
  assert(status(DEVICE, { client_id = "Iv23liOfAnother" }) == 400)
  assert(status(DEVICE, "no JSON") == 400)
  assert(status(DEVICE, ("x"):rep(20000)) == 400, "more than a sign-in asks")
  assert(status(TOKEN, { client_id = GithubSignIn.CLIENT, grant_type = "authorization_code", code = "x" }) == 400)
  assert(status("/login/oauth/authorize", {}) == 404)
  local read = client:request("GET", DEVICE, {}).status
  assert(read == 405, tostring(read))
  assert(#sent == 0)
end

local function test_what_a_request_adds_stays_behind()
  local sent: mut {GithubFixture.Sent} = {}
  local client = relay({ { status = 200, body = "{}" } }, sent)
  client:request("POST", DEVICE, { headers = JSON, body = assert(Json.encode({ client_id = GithubSignIn.CLIENT, scope = "repo", client_secret = "s" })) })
  assert(sent[1]!.body["scope"] == nil and sent[1]!.body["client_secret"] == nil)
end

local function test_a_network_asks_so_many_times_a_minute()
  local client = relay({}, {}, 1)
  local function status(): integer
    return client:request("POST", DEVICE, { headers = JSON, body = "{}" }).status
  end
  assert(status() == 400 and status() == 429)
end
