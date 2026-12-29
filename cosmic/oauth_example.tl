--- Worked examples for [`cosmic.oauth`], shown by `cosmic docs` under the symbol each one demonstrates and run by
--- `cosmic test` like any other test. See doc/design.md's `examples` table. Tests have no network, so each request
--- uses [`Oauth.PostOptions.request`] as a stand-in for the token endpoint. A real call omits `request`.

local Clock = require("cosmic.clock")
local ClockTesting = require("cosmic.clock.testing")
local Failure = require("cosmic.failure")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Oauth = require("cosmic.oauth")
local Url = require("cosmic.url")

local record Example
end

--- The URL that sends a browser to sign in. The client keeps `state`, to
--- compare with the one the browser comes back with ([`Example.tokens`]), and
--- the verifier, to send with the code.
function Example.pkce()
  local pkce = assert(Oauth.pkce())
  local state = assert(Oauth.random(16))
  local url = "https://as.example.test/authorize?" .. Url.encode_query({
    { name = "response_type", value = "code" },
    { name = "client_id", value = "my-app" },
    { name = "redirect_uri", value = "http://127.0.0.1:8400/callback" },
    { name = "state", value = state },
    { name = "code_challenge", value = pkce.challenge },
    { name = "code_challenge_method", value = "S256" },
  })
  assert(pkce.challenge == Oauth.challenge(pkce.verifier))
  assert(url:find("code_challenge=" .. pkce.challenge, 1, true) ~= nil)
  assert(url:find(pkce.verifier, 1, true) == nil)
end

--- Trades the code returned by the browser for tokens. If `state` does not match what the client sent, refuse the
--- callback before trading the code, because someone else may have started the sign-in.
function Example.tokens()
  local pkce = assert(Oauth.pkce())
  local state = assert(Oauth.random(16))
  local sent = ""
  local function endpoint(_method: string, _url: string, how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
    local body = how.body
    if body is string then sent = body end
    return { status = 200, headers = {},
      body = '{"access_token":"at-1","token_type":"Bearer","expires_in":3600,"refresh_token":"rt-1","scope":"read write"}' }
  end
  local function trade(callback: string): (Oauth.Tokens) | (nil, Failure)
    local query, bad = Url.decode_query(callback)
    if query == nil then return nil, bad end
    local given: mut {string: string} = {}
    for name, values in pairs(query.by_name) do
      if #values ~= 1 then return nil, Failure.new("the callback repeats a parameter") end
      given[name] = values[1]
    end
    if not Hash.equal(given["state"] or "", state) then
      return nil, Failure.new("this sign-in was not begun here")
    end
    local refused = given["error"]
    if refused ~= nil then
      return nil, Failure.new("the server refused: " .. Oauth.refusal(refused, given["error_description"]))
    end
    local code = given["code"] or ""
    if code == "" then return nil, Failure.new("the sign-in gave no code") end
    local got, why = Oauth.post("https://as.example.test/token", {
      { name = "grant_type", value = "authorization_code" },
      { name = "code", value = code },
      { name = "redirect_uri", value = "http://127.0.0.1:8400/callback" },
      { name = "code_verifier", value = pkce.verifier },
    }, { client_id = "my-app", timeout_ns = Clock.seconds(30), request = endpoint })
    if got == nil then return nil, why end
    return Oauth.tokens(got)
  end
  local forged, why = trade("code=another&state=guessed")
  print(why) -- this sign-in was not begun here
  assert(forged == nil and why.message == "this sign-in was not begun here")
  local denied, denied_why = trade("error=access_denied&state=" .. state)
  print(denied_why) -- the server refused: "access_denied"
  assert(denied == nil and denied_why.message == 'the server refused: "access_denied"')
  for _, bad in ipairs({ "%zz", "state=" .. state, "code=a&code=b&state=" .. state }) do
    assert(trade(bad) == nil)
  end
  assert(sent == "")
  local tokens = assert(trade("code=the-code&state=" .. state))
  assert(sent:find("code=the-code", 1, true) ~= nil and sent:find("client_id=my-app", 1, true) ~= nil)
  assert(sent:find("code_verifier=" .. pkce.verifier, 1, true) ~= nil)
  local scopes = tokens.scopes or {}
  print(tokens.expires_in_seconds, table.concat(scopes, ", ")) -- 3600  read, write
  assert(tokens.access_token == "at-1" and tokens.refresh_token == "rt-1" and #scopes == 2)
end

--- A refresh the server refuses. [`Oauth.post`] returns the reply regardless of status. [`Oauth.error_of`] reads the
--- error code for a program to act on (here, to sign in again), and [`Oauth.tokens`] fails with a message for a
--- person.
function Example.error_of()
  local function endpoint(_method: string, _url: string, _how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
    return { status = 400, headers = {}, body = '{"error":"invalid_grant","error_description":"the token was revoked"}' }
  end
  local got = assert(Oauth.post("https://as.example.test/token", {
    { name = "grant_type", value = "refresh_token" },
    { name = "refresh_token", value = "rt-1" },
  }, { client_id = "my-app", timeout_ns = Clock.seconds(30), request = endpoint }))
  local sign_in_again = Oauth.error_of(got) == "invalid_grant"
  local tokens, why = Oauth.tokens(got)
  print(sign_in_again, why) -- true  oauth: the token endpoint refused: "invalid_grant" ("the token was revoked")
  assert(sign_in_again and tokens == nil and why.message:find("the token was revoked", 1, true) ~= nil)
end

--- Signs a person in with no browser of the program's own. The server says that it waits, and then gives the tokens. A
--- held clock ([`cosmic.clock.testing`]) takes the time out of the wait.
function Example.device_tokens()
  local _held <close> = ClockTesting.hold()
  local asked = 0
  local how: Oauth.PostOptions = { client_id = "my-app", timeout_ns = Clock.seconds(30),
    request = function(_method: string, url: string, _how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
      if url == "https://as.example.test/device" then
        return { status = 200, headers = {},
          body = '{"device_code":"dc-1","user_code":"WDJB-MJHT","verification_uri":"https://as.example.test/enter"}' }
      end
      asked = asked + 1
      if asked == 1 then
        return { status = 400, headers = {}, body = '{"error":"authorization_pending"}' }
      end
      return { status = 200, headers = {}, body = '{"access_token":"at-1"}' }
    end }
  local code = assert(Oauth.device_code("https://as.example.test/device", { { name = "scope", value = "read" } }, how))
  assert("Enter " .. code.user_code .. " at " .. code.verification_uri == "Enter WDJB-MJHT at https://as.example.test/enter")
  local tokens = assert(Oauth.device_tokens("https://as.example.test/token", code, how))
  assert(tokens.access_token == "at-1" and asked == 2)
end

return Example
