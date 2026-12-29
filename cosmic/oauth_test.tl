--- cosmic.oauth against a fake transport. No network.

local Clock = require("cosmic.clock")
local ClockTesting = require("cosmic.clock.testing")
local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Http = require("cosmic.http")
local Oauth = require("cosmic.oauth")
local Url = require("cosmic.url")

local function reply(status: integer, body: string): Http.Reply
  local headers: {string: string} = {}
  return { status = status, body = body, headers = headers }
end

local function test_the_challenge_is_the_verifiers_sha256()
  -- As openssl computes it: base64url(sha256(verifier)), unpadded.
  local verifier = "dBjftJeZ4CVP-mJ92K9GZXMsWxLuiR7dlyRWeOkYjJk"
  assert(Oauth.challenge(verifier) == "54BdtHlZBsIFiTT5jO-OLf1DmZ9wVN7yapOmXWCGN_g")
  local pkce = assert(Oauth.pkce())
  assert(#pkce.verifier == 43 and pkce.verifier:find("^[%w_-]+$") ~= nil, pkce.verifier)
  assert(pkce.challenge == Oauth.challenge(pkce.verifier))
  assert(assert(Oauth.pkce()).verifier ~= pkce.verifier)
  assert(#assert(Oauth.random(16)) == 22)
end

--- What a fake transport saw: the request's body and headers.
local record Seen
  url: string
  form: {string: string}
  headers: {string: string}
end

local function sender(seen: mut {Seen}, answer: Http.Reply): Oauth.Request
  return function(method: string, url: string, how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
    assert(method == "POST" and how.follow == false)
    local form: mut {string: string} = {}
    local given = how.body
    for _, pair in ipairs(assert(Url.decode_query(if given is string then given else "" end)).pairs) do
      form[pair.name] = pair.value
    end
    seen[#seen + 1] = { url = url, form = form, headers = how.headers or {} }
    return answer
  end
end

local function test_post_sends_a_public_clients_id_in_the_form()
  local seen: mut {Seen} = {}
  local got = assert(Oauth.post("https://as.example/token", { { name = "grant_type", value = "authorization_code" } },
    { client_id = "app", timeout_ns = Clock.seconds(1), request = sender(seen, reply(200, "{}")) }))
  assert(got.status == 200)
  local one = assert(seen[1])
  assert(one.url == "https://as.example/token" and one.form["grant_type"] == "authorization_code")
  assert(one.form["client_id"] == "app" and one.headers["Authorization"] == nil)
  assert(one.headers["Content-Type"] == "application/x-www-form-urlencoded")
end

local function test_post_sends_a_secret_as_basic_credentials()
  local seen: mut {Seen} = {}
  assert(Oauth.post("https://as.example/token", {}, { client_id = "id:x", client_secret = "s e+cret",
    timeout_ns = Clock.seconds(1), request = sender(seen, reply(200, "{}")) }))
  local one = assert(seen[1])
  -- RFC 6749 section 2.3.1: each half form-encoded, then joined.
  assert(one.headers["Authorization"] == "Basic " .. Codec.base64("id%3Ax:s+e%2Bcret"), one.headers["Authorization"])
  assert(one.form["client_id"] == nil)
  assert(Oauth.post("https://auth.example/token", {}, { client_id = "id:x", client_secret = "s e+cret", secret_in_form = true,
    timeout_ns = Clock.seconds(1), request = sender(seen, reply(200, "{}")) }))
  local two = assert(seen[2])
  assert(two.headers["Authorization"] == nil and two.form["client_id"] == "id:x" and two.form["client_secret"] == "s e+cret")
end

local function test_document_reads_an_object_and_leaves_a_status_to_the_caller()
  local asked = 0
  local function ask(status: integer, body: string): (Oauth.Document) | (nil, Failure)
    return Oauth.document("https://auth.example/doc", { timeout_ns = Clock.seconds(1),
      request = function(method: string, url: string, opts: Http.RequestOptions): (Http.Reply) | (nil, Failure)
        asked = asked + 1
        assert(method == "GET" and url == "https://auth.example/doc" and opts.follow == false and opts.max_bytes == 65536)
        return reply(status, body)
      end })
  end
  local got = assert(ask(200, '{"issuer":"a"}'))
  assert(got.status == 200 and assert(got.object)["issuer"] == "a")
  local none = assert(ask(404, "not found"))
  assert(none.status == 404 and none.object == nil)
  for _, body in ipairs({ "[1]", "nope", "" }) do
    local refused, why = ask(200, body)
    assert(refused == nil and why.message ~= "", body)
  end
  assert(asked == 5)
end

local function test_tokens_reads_a_grant()
  local got = assert(Oauth.tokens(reply(200, '{"access_token":"at","token_type":"bearer","expires_in":3600.0,' ..
      '"refresh_token":"rt","refresh_token_expires_in":60,"scope":"a  b","id_token":"jwt"}')))
  assert(got.access_token == "at" and got.token_type == "bearer" and got.expires_in_seconds == 3600)
  assert(got.refresh_token == "rt" and got.refresh_expires_in_seconds == 60 and got.id_token == "jwt")
  assert(got.scopes ~= nil and #got.scopes == 2 and got.scopes[1] == "a" and got.scopes[2] == "b")
  local bare = assert(Oauth.tokens(reply(200, '{"access_token":"at","expires_in":-5}')))
  assert(bare.expires_in_seconds == nil and bare.scopes == nil and bare.refresh_token == nil)
  local endless = assert(Oauth.tokens(reply(200, '{"access_token":"at","expires_in":9223372036854775807}')))
  assert(endless.expires_in_seconds == (1 << 32))
end

local function test_tokens_refuses_what_grants_nothing()
  local function refused(status: integer, body: string, says: string)
    local got, why = Oauth.tokens(reply(status, body))
    assert(got == nil and why.message:find(says, 1, true) ~= nil and why.message:find("^oauth: ") ~= nil,
      tostring(why))
  end
  refused(400, '{"error":"invalid_grant","error_description":"the code is used"}', 'refused: "invalid_grant" ("the code is used")')
  refused(200, '{"error":"authorization_pending"}', '"authorization_pending"')
  refused(500, '{}', "HTTP 500")
  refused(200, 'not json', "no JSON object")
  refused(200, '{"access_token":""}', "no access_token")
  refused(200, '{"access_token":"at","token_type":"mac"}', "not Bearer")
  refused(200, '{"access_token":"at","token_type":5}', "not Bearer")
  local long = string.rep("x", 500)
  local _, why = Oauth.tokens(reply(400, '{"error":"' .. long .. '"}'))
  assert(#why!.message < 200, why!.message)
end

local function test_error_of_reads_the_code()
  assert(Oauth.error_of(reply(200, '{"error":"slow_down","interval":10}')) == "slow_down")
  assert(Oauth.error_of(reply(200, '{"access_token":"at"}')) == nil)
  assert(Oauth.error_of(reply(200, 'nope')) == nil)
end

local DEVICE <const>: Oauth.DeviceCode = { device_code = "dc-secret", user_code = "AB-1", verification_uri = "https://as.example/device",
  expires_at = 1000, interval_seconds = 5 }

--- Waits for the tokens of [`DEVICE`] from 100 s after 1970, with `answers` in order and then the last again. Returns what came
--- and, for each request, its time and its device code. An empty body stands for no reply.
local function waited(answers: {Http.Reply}, goes_on?: function(): (true) | (nil, Failure)): Oauth.Tokens?, Failure?, {string}
  local asked: mut {string} = {}
  local _held <close> = ClockTesting.hold({ wall_ns = Clock.seconds(100) })
  local got, why = Oauth.device_tokens("https://as.example/token", DEVICE, { client_id = "app", timeout_ns = 1,
    request = function(_: string, _: string, how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
      local form = how.body
      local pairs_ = assert(Url.decode_query(if form is string then form else "" end)).pairs
      local line = tostring(Clock.now_ns() // Clock.seconds(1)) .. " " .. pairs_[2]!.value .. " " .. pairs_[3]!.value
      asked[#asked + 1] = line
      local answer = answers[math.min(#asked, #answers)]!
      if answer.body == "" then return nil, Failure.new("no route") end
      return answer
    end }, goes_on)
  if got == nil then return nil, why, asked end
  return got, nil, asked
end

local function test_a_device_flow_starts()
  local seen: mut {Seen} = {}
  local _held <close> = ClockTesting.hold({ wall_ns = Clock.seconds(100) })
  local function start(status: integer, body: string): (Oauth.DeviceCode) | (nil, Failure)
    return Oauth.device_code("https://as.example/device", { { name = "scope", value = "read" } },
      { client_id = "app", timeout_ns = 1, request = sender(seen, reply(status, body)) })
  end
  local code = assert(start(200, '{"device_code":"dc","user_code":"AB-1","verification_uri":"https://as.example/d","expires_in":60,"interval":7}'))
  assert(code.device_code == "dc" and code.user_code == "AB-1" and code.verification_uri == "https://as.example/d")
  assert(code.expires_at == 160 and code.interval_seconds == 7)
  assert(seen[1]!.form["scope"] == "read" and seen[1]!.form["client_id"] == "app")
  local bare = assert(start(200, '{"device_code":"dc","user_code":"AB-1","verification_uri":"u","interval":-1}'))
  assert(bare.expires_at == 1000 and bare.interval_seconds == 5)
  local none, why = start(400, '{"error":"invalid_scope","error_description":"no read"}')
  assert(none == nil and tostring(why):find('refused: "invalid_scope" ("no read")', 1, true) ~= nil, tostring(why))
  local page, bad = start(404, "<html>")
  assert(page == nil and tostring(bad):find("HTTP 404 with no device code", 1, true) ~= nil, tostring(bad))
end

local function test_a_device_flow_waits_slows_down_and_goes_on_after_a_lost_request()
  local pending = reply(400, '{"error":"authorization_pending"}')
  local got, why, asked = waited({ pending, reply(400, '{"error":"slow_down"}'), reply(400, '{"error":"slow_down","interval":30}'), reply(200, ""),
    reply(502, '{"error":"bad"}'), reply(429, '{"error":"busy"}'), reply(200, "<html>"), pending, reply(200, '{"access_token":"at"}') })
  assert(got ~= nil and got.access_token == "at", tostring(why))
  assert(table.concat(asked, ",") == "105 dc-secret app,110 dc-secret app,120 dc-secret app,150 dc-secret app,180 dc-secret app," ..
      "210 dc-secret app,240 dc-secret app,270 dc-secret app,300 dc-secret app", table.concat(asked, ","))
end

local function test_a_device_flow_ends()
  for _, case in ipairs({
      { '{"error":"access_denied"}', "other", "the sign-in was cancelled" },
      { '{"error":"expired_token"}', "timeout", "the code expired: start again" },
      { '{"error":"invalid_grant","error_description":"dc-secret"}', "other", 'refused: "invalid_grant"' },
      { '{"token":1}', "other", "no access_token" },
  }) do
    local got, why, asked = waited({ reply(200, case[1]!) })
    assert(got == nil and why ~= nil and #asked == 1)
    assert(why.kind == case[2] and why.message:find(case[3]!, 1, true) ~= nil and why.message:find("dc-secret", 1, true) == nil, why.message)
  end
  local none, missing, once = waited({ reply(404, "<html>") })
  assert(none == nil and #once == 1 and tostring(missing):find("returned HTTP 404", 1, true) ~= nil, tostring(missing))
  local got, why, asked = waited({ reply(200, "") })
  assert(got == nil and why ~= nil and why.kind == "timeout" and #asked == 180, tostring(#asked))
  assert(why.message:find("start again; the last request failed: oauth: the token endpoint: no route", 1, true) ~= nil, why.message)
end

--- A caller that gives up gets no token, also one that came at that moment.
local function test_a_device_flow_is_given_up()
  local looks = 0
  local got, why, asked = waited({ reply(200, '{"access_token":"at"}') }, function(): (true) | (nil, Failure)
    looks = looks + 1
    if looks > 1 then return nil, Failure.new("given up") end
    return true
  end)
  assert(got == nil and why ~= nil and why.message == "given up" and #asked == 1)
end
