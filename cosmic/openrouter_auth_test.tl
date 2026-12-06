--- cosmic.openrouter_auth against a fake transport. No network.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local OpenrouterAuth = require("cosmic.openrouter_auth")
local Url = require("cosmic.url")

local function test_the_challenge_is_the_verifiers_sha256()
  -- As Python computes it: base64url(sha256(verifier)), unpadded.
  local verifier = "dBjftJeZ4CVP-mJ92K9GZXMsWxLuiR7dlyRWeOkYjJk"
  assert(OpenrouterAuth.challenge(verifier) == "54BdtHlZBsIFiTT5jO-OLf1DmZ9wVN7yapOmXWCGN_g")
  local made = assert(OpenrouterAuth.verifier())
  assert(#made == 43 and made:find("^[%w_-]+$") ~= nil, made)
  assert(Codec.base64url(Hash.sha256(made)) == OpenrouterAuth.challenge(made))
end

local function test_the_url_asks_with_the_callback_and_challenge()
  local url = OpenrouterAuth.url("http://localhost:8080/openrouter/callback", "v")
  local base, query = url:match("^([^?]+)%?(.*)$")
  assert(base == "https://openrouter.ai/auth", url)
  local got = assert(Url.decode_query(assert(query)))
  assert(Url.query_first(got, "callback_url") == "http://localhost:8080/openrouter/callback")
  assert(Url.query_first(got, "code_challenge") == OpenrouterAuth.challenge("v"))
  assert(Url.query_first(got, "code_challenge_method") == "S256")
end

local function test_exchange_trades_the_code_for_a_key()
  local seen: mut {string} = {}
  local statuses: {integer} = { 200, 403 }
  local bodies: {string} = { '{"key":"sk-or-v1-abc","user_id":"u1"}', '{"error":{"message":"Invalid code"}}' }
  local opts: OpenrouterAuth.Options = { timeout_ns = Clock.seconds(1),
    request = function(method: string, url: string, how: Http.RequestOptions): (Http.Body) | (nil, Failure)
      seen[#seen + 1] = method .. " " .. url .. " " .. (how.body or "")
      local headers: {string: string} = {}
      return { status = statuses[#seen]!, body = bodies[#seen]!, headers = headers }
    end }
  assert(assert(OpenrouterAuth.exchange("c1", "verif-xyz", opts)) == "sk-or-v1-abc")
  local sent = seen[1]!
  assert(sent:find("^POST https://openrouter.ai/api/v1/auth/keys ") ~= nil, sent)
  local body = assert(Json.decode_object(sent:match(" ({.*)$") or ""))
  assert(body["code"] == "c1" and body["code_verifier"] == "verif-xyz" and body["code_challenge_method"] == "S256")
  local got, why = OpenrouterAuth.exchange("c2", "verif-xyz", opts)
  assert(got == nil and tostring(why):find("Invalid code", 1, true) ~= nil and tostring(why):find("verif-xyz", 1, true) == nil,
    tostring(why))
end
