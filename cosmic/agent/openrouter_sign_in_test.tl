--- [`cosmic.agent.openrouter_sign_in`] against a stand-in for OpenRouter. No network.

local Clock = require("cosmic.clock")
local type Failure = require("cosmic.failure")
local type Http = require("cosmic.http")
local Json = require("cosmic.json")
local OpenRouterSignIn = require("cosmic.agent.openrouter_sign_in")
local Url = require("cosmic.url")

local function test_the_page_is_asked_with_the_challenge_and_no_callback()
  local base, query = OpenRouterSignIn.url("the-challenge", "a b"):match("^([^?]+)%?(.*)$")
  assert(base == "https://openrouter.ai/auth")
  local got = assert(Url.decode_query(assert(query)))
  assert(Url.query_first(got, "code_challenge") == "the-challenge" and Url.query_first(got, "code_challenge_method") == "S256")
  assert(Url.query_first(got, "key_label") == "a b" and Url.query_first(got, "callback_url") == nil)
end

--- A code is traded for a key; a refusal says what OpenRouter said, and neither the code nor the verifier.
local function test_a_code_is_traded_for_a_key()
  local sent = ""
  local function trade(status: integer, body: string): (string) | (nil, Failure)
    return OpenRouterSignIn.key("the-code", "the-verifier", { timeout_ns = Clock.seconds(1),
      request = function(method: string, url: string, how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
        assert(method == "POST" and url == "https://openrouter.ai/api/v1/auth/keys" and how.follow == false)
        local given = how.body
        if given is string then sent = given end
        return { status = status, headers = {}, body = body }
      end })
  end
  assert(assert(trade(200, '{"key":"sk-or-v1-abc","user_id":"u"}')) == "sk-or-v1-abc")
  local body = assert(Json.decode_object(sent))
  assert(body["code"] == "the-code" and body["code_verifier"] == "the-verifier" and body["code_challenge_method"] == "S256")
  local function refused(status: integer, reply: string, says: string)
    local key, why = trade(status, reply)
    local text = tostring(why)
    assert(key == nil and text:find(says, 1, true) ~= nil and text:find("the-", 1, true) == nil, text)
  end
  refused(400, '{"error":{"message":"Invalid code","code":400}}', "status 400: Invalid code")
  refused(502, "<html>", "status 502")
  refused(200, '{"user_id":"u"}', "holds no key")
  refused(400, '{"error":{"message":"no code the-code"}}', "status 400")
  refused(400, '{"error":{"message":"bad the-verifier"}}', "status 400")
end

--- A key that is pasted in place of a code is itself, and what is neither is refused; neither goes to OpenRouter.
local function test_only_a_code_is_sent()
  local function pasted(text: string): (string) | (nil, Failure)
    return OpenRouterSignIn.key(text, "the-verifier", { timeout_ns = Clock.seconds(1),
      request = function(_: string, _: string, _: Http.RequestOptions): (Http.Reply) | (nil, Failure)
        error("sent")
      end })
  end
  assert(assert(pasted(" sk-or-v1-abc\n")) == "sk-or-v1-abc")
  for _, text in ipairs({ "", " ", "OPENROUTER_API_KEY=sk-or-v1-abc", "OTHER_KEY=AIzaabc", "'sk-or-v1-abc'", '"quoted"', "two words" }) do
    local key, why = pasted(text)
    assert(key == nil and tostring(why):find("neither a code nor a key", 1, true) ~= nil, tostring(why))
  end
end
