--- cosmic.oauth against a fake transport. No network.

local Clock = require("cosmic.clock")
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
