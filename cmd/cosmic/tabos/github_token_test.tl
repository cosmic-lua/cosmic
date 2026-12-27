--- Tests of [`cmd.cosmic.tabos.github_token`].

local type GithubDevice = require("cosmic.github_device")
local GithubSignIn = require("cosmic.agent.github_sign_in")
local GithubToken = require("cmd.cosmic.tabos.github_token")
local Home = require("cmd.cosmic.tabos.home")
local type Http = require("cosmic.http")
local ClockTesting = require("cosmic.clock.testing")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local GithubFixture = require("internal.build.github_fixture")
local Poll = require("cosmic.poll")

local NAME <const> = "secret.github"

--- What a sign-in keeps whose token is `one`, and ends in `seconds`.
local function signed(one: string, seconds: integer): string
  local fake = GithubFixture.fake({ { status = 200, body = '{"device_code":"dc1","user_code":"A","verification_uri":"https://github.com/login/device","interval":5}' },
    { status = 200, body = ('{"access_token":"ghu_%s","refresh_token":"ghr_%s","expires_in":%d}'):format(one, one, seconds) } }, {})
  return assert(GithubSignIn.ask(GithubSignIn.CLIENT, { timeout_ns = fake.timeout_ns, request = fake.request }, function(_: string, _: string)
  end))
end

--- GitHub, which takes a while, does `meanwhile`, and then answers with `body`; and how often it was asked.
local function slow(body: string, meanwhile?: function()): GithubDevice.Options, function(): integer
  local times = 0
  return { timeout_ns = Clock.seconds(30), request = function(_: string, _: string, _: Http.RequestOptions): (Http.Reply) | (nil, Failure)
    times = times + 1
    assert(Clock.sleep(Clock.seconds(1)))
    if meanwhile ~= nil then meanwhile() end
    return { status = 200, headers = {}, body = body }
  end }, function(): integer return times end
end

local TWO <const> = '{"access_token":"ghu_two","refresh_token":"ghr_two","expires_in":28800}'

local function test_all_that_ask_at_once_get_the_one_new_token(tmp: string)
  local _held <close> = ClockTesting.hold()
  local keys = assert(Home.open(tmp))
  assert(keys:write(NAME, signed("one", 60)))
  local token, opts, times = GithubToken.new(keys), slow(TWO)
  local got: mut {string} = {}
  Poll.run(function()
    for _ = 1, 3 do
      Poll.spawn(function()
        local one = assert(token:now(opts))
        got[#got + 1] = one
      end)
    end
  end)
  assert(table.concat(got, " ") == "ghu_two ghu_two ghu_two" and times() == 1, table.concat(got, " "))
  assert(GithubSignIn.lasting(keys:kept(NAME)) == "ghu_two")
end

local function test_a_sign_out_or_in_meanwhile_stays(tmp: string)
  local _held <close> = ClockTesting.hold()
  local keys = assert(Home.open(tmp))
  for _, now in ipairs({ "", signed("other", 28800) }) do
    assert(keys:write(NAME, signed("one", 60)))
    local opts = slow(TWO, function() assert(keys:write(NAME, now)) end)
    assert(GithubToken.new(keys):now(opts) == "ghu_two")
    assert(keys:kept(NAME) == now)
  end
end

local function test_a_renewal_that_fails_keeps_what_there_was(tmp: string)
  local _held <close> = ClockTesting.hold()
  local keys = assert(Home.open(tmp))
  local before = signed("one", 30)
  assert(keys:write(NAME, before))
  local token = GithubToken.new(keys)
  local got, why = token:now((slow('{"error":"too many requests"}')))
  assert(got == nil and why.message:find("try again, or sign in again with `cosmic agent key github`", 1, true) ~= nil and why.message:find("gh[ur]_") == nil, tostring(why))
  assert(keys:kept(NAME) == before and token:now((slow(TWO))) == "ghu_two")
end

local function test_a_token_that_lasts_yet_serves_where_it_is_not_renewed(tmp: string)
  local _held <close> = ClockTesting.hold()
  local keys = assert(Home.open(tmp))
  assert(keys:write(NAME, signed("one", 1800)))
  local token, down, times = GithubToken.new(keys), slow('{"error":"too many requests"}')
  assert(token:now(down) == "ghu_one" and token:now(down) == "ghu_one" and times() == 1, "asked once in a minute")
  assert(Clock.sleep(Clock.minutes(1)))
  assert(token:now((slow(TWO))) == "ghu_two" and token:now(down) == "ghu_two")
end
