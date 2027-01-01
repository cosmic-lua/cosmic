--- cosmic.agent.github_sign_in against a fake transport that answers as GitHub does. No network.

local ClockTesting = require("cosmic.clock.testing")
local Failure = require("cosmic.failure")
local GithubDevice = require("cosmic.github_device")
local GithubFixture = require("internal.build.github_fixture")
local GithubSignIn = require("cosmic.agent.github_sign_in")
local type Http = require("cosmic.http")
local Json = require("cosmic.json")

local type Sent = GithubFixture.Sent

local CLIENT <const> = "Iv23liExample"

local function fake(replies: {GithubFixture.Reply}, sent: mut {Sent}): GithubDevice.Options
  local f = GithubFixture.fake(replies, sent)
  return { timeout_ns = f.timeout_ns, request = f.request }
end

local START <const> = '{"device_code":"dc1","user_code":"WDJB-MJHT","verification_uri":"https://github.com/login/device",' ..
  '"expires_in":900,"interval":5}'
local TOKEN <const> = '{"access_token":"ghu_one","expires_in":28800,"refresh_token":"ghr_one",' ..
  '"refresh_token_expires_in":15897600,"token_type":"bearer","scope":""}'

--- What is kept of a token that ends at `ends`, with what makes the next.
local function kept(ends: integer): string
  return assert(Json.encode({ client = CLIENT,
    token = GithubDevice.encode({ token = "ghu_one", refresh = "ghr_one", expires_at = ends }) }))
end

local function test_ask_shows_the_code_and_waits_for_the_person()
  local sent: mut {Sent} = {}
  local shown: mut {string} = {}
  local opts = fake({ { status = 200, body = START }, { status = 502, body = "" }, { status = 200, body = '{"error":"authorization_pending"}' },
    { status = 200, body = TOKEN } }, sent)
  local _held <close> = ClockTesting.hold()
  local text = assert(GithubSignIn.ask(CLIENT, opts, function(code: string, url: string)
    shown[#shown + 1] = code .. " " .. url
  end))
  assert(#shown == 1 and shown[1] == "WDJB-MJHT https://github.com/login/device")
  assert(#sent == 4 and sent[4]!.body["device_code"] == "dc1")
  assert(assert(Json.decode_object(text))["client"] == CLIENT)
  assert(assert(GithubSignIn.fresh(text, fake({}, {}))).token == "ghu_one")
end

local function test_ask_goes_on_where_a_request_is_lost()
  local tries = 0
  local busy: GithubFixture.Reply = { status = 429, body = '{"error":"too many requests: wait a minute"}' }
  local answered = fake({ { status = 200, body = START }, busy, { status = 200, body = TOKEN } }, {})
  local function lossy(most: integer): GithubDevice.Options
    return { timeout_ns = 1, request = function(method: string, url: string, how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
      tries = tries + 1
      if tries > 1 and tries <= most then return nil, Failure.new("no route") end
      return answered.request!(method, url, how)
    end }
  end
  local _held <close> = ClockTesting.hold()
  local function show(_: string, _: string) end
  assert(GithubSignIn.ask(CLIENT, lossy(3), show))
  assert(tries == 5)
  tries = 0
  answered = fake({ { status = 200, body = START } }, {})
  local got, why = GithubSignIn.ask(CLIENT, lossy(100000), show)
  assert(got == nil and tostring(why):find("expired", 1, true) ~= nil and tostring(why):find("no route", 1, true) ~= nil, tostring(why))
end

local function test_ask_ends_where_the_person_refuses()
  local opts = fake({ { status = 200, body = START }, { status = 200, body = '{"error":"access_denied"}' } }, {})
  local _held <close> = ClockTesting.hold()
  local got, why = GithubSignIn.ask(CLIENT, opts, function(_: string, _: string) end)
  assert(got == nil and tostring(why):find("cancelled", 1, true) ~= nil, tostring(why))
end

local function test_ask_ends_where_it_is_given_up()
  local sent: mut {Sent} = {}
  local opts = fake({ { status = 200, body = START }, { status = 200, body = '{"error":"authorization_pending"}' }, { status = 200, body = TOKEN } }, sent)
  local looks = 0
  local _held <close> = ClockTesting.hold()
  local got, why = GithubSignIn.ask(CLIENT, opts, function(_: string, _: string) end, function(): (true) | (nil, Failure)
    looks = looks + 1
    if looks > 2 then return nil, Failure.new("given up") end
    return true
  end)
  assert(got == nil and why.message == "given up" and #sent == 2, "a token that came later is not fetched")
  -- Nor kept, where it came as they gave up.
  looks = 0
  got, why = GithubSignIn.ask(CLIENT, fake({ { status = 200, body = START }, { status = 200, body = TOKEN } }, {}), function(_: string, _: string)
  end, function(): (true) | (nil, Failure)
    looks = looks + 1
    if looks > 1 then return nil, Failure.new("given up") end
    return true
  end)
  assert(got == nil and why.message == "given up" and looks == 2)
end

local function test_cosmics_own_app_has_a_client_id()
  assert(GithubSignIn.is_client(GithubSignIn.CLIENT) and GithubSignIn.INSTALL:find("^https://github%.com/apps/[%w-]+/installations/new$") ~= nil)
end

local function test_fresh_makes_a_new_token_where_the_old_ends_soon()
  local sent: mut {Sent} = {}
  local text = kept(100000)
  local same = assert(GithubSignIn.fresh(text, fake({}, sent), 100000 - 7200))
  assert(GithubSignIn.lasting(text, 100000 - 7200) == "ghu_one" and GithubSignIn.lasting(text, 100000 - 300) == nil)
  assert(same.token == "ghu_one" and same.kept == text and #sent == 0)
  local new = assert(GithubSignIn.fresh(text, fake({ { status = 200, body = (TOKEN:gsub("one", "two")) } }, sent), 100000 - 300))
  assert(new.token == "ghu_two" and new.kept ~= text and assert(Json.decode_object(new.kept))["client"] == CLIENT)
  assert(sent[1]!.body["refresh_token"] == "ghr_one")
end

local function test_fresh_uses_what_is_left_where_github_refuses()
  local text = kept(100000)
  local refusal: GithubFixture.Reply = { status = 200, body = '{"error":"bad_refresh_token"}' }
  assert(assert(GithubSignIn.fresh(text, fake({ refusal }, {}), 100000 - 300)).token == "ghu_one")
  local got, why = GithubSignIn.fresh(text, fake({ refusal }, {}), 100001)
  assert(got == nil and tostring(why):find("ghr_one", 1, true) == nil and tostring(why):find("ghu_one", 1, true) == nil, tostring(why))
  local none, bad = GithubSignIn.fresh("ghp_plain", fake({}, {}))
  assert(none == nil and tostring(bad):find("no sign-in", 1, true) ~= nil)
end

local function test_a_client_id_is_told_from_other_words()
  assert(GithubSignIn.is_client(CLIENT) and GithubSignIn.is_client("Iv1.0123456789abcdef"))
  assert(not GithubSignIn.is_client("") and not GithubSignIn.is_client("my app") and not GithubSignIn.is_client("https://x.test"))
end
