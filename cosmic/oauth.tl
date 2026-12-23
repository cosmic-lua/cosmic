--- What every OAuth 2.0 client of cosmic does the same way: random
--- state, PKCE (RFC 7636), the GET of a metadata document, the POST of
--- a form to a token endpoint, and the read of its reply (RFC 6749
--- section 5). The grant itself (an
--- authorization code, a device code, a refresh token, a JWT) stays
--- with the client that asks for it: [`cosmic.mcp.oauth`],
--- [`Web.oidc`], [`cosmic.github_device`] and
--- [`cosmic.agent.auth`].
---
---     local pkce = assert(Oauth.pkce())
---     local state = assert(Oauth.random(16))
---     -- send the browser to the authorization endpoint with
---     -- code_challenge = pkce.challenge, code_challenge_method = S256
---     -- and state; it comes back with ?code=...&state=...
---     local got = assert(Oauth.post(token_endpoint, {
---       { name = "grant_type", value = "authorization_code" },
---       { name = "code", value = code },
---       { name = "redirect_uri", value = redirect },
---       { name = "code_verifier", value = pkce.verifier },
---     }, { client_id = client_id, timeout_ns = Clock.seconds(30) }))
---     local tokens = assert(Oauth.tokens(got))
---
--- No failure names a secret, a code or a verifier; what a token
--- endpoint says of itself is quoted and cut short.
--- @public

local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Rand = require("cosmic.rand")
local Url = require("cosmic.url")

local record Oauth
  --- A PKCE pair: the verifier the client keeps until it trades the
  --- code, and the S256 challenge it sends first.
  record Pkce
    --- 32 random bytes, base64url (43 characters).
    verifier: string
    --- base64url of the verifier's SHA-256: `code_challenge`, with
    --- `code_challenge_method=S256`.
    challenge: string
  end

  --- What sends a request: [`Http.request`] is one. A test hands its own.
  type Request = function(method: string, url: string, opts: Http.RequestOptions): (Http.Reply) | (nil, Failure)

  --- How [`Oauth.document`] asks.
  record GetOptions
    --- How long the request may take.
    timeout_ns: integer
    --- Sends the request: [`Http.request`] when nil.
    request?: Request
  end

  --- What [`Oauth.document`] found.
  record Document
    --- The status of the reply.
    status: integer
    --- The JSON object it holds: nil for a status that is not 200.
    object?: {string: Json.Value}
  end

  --- How [`Oauth.post`] sends the form.
  record PostOptions
    --- How long the request may take.
    timeout_ns: integer
    --- The client's ID: in the form, or in the Basic credentials where
    --- `client_secret` is set. Nil sends neither.
    client_id?: string
    --- The client's secret, sent with `client_id` as HTTP Basic
    --- credentials (RFC 6749 section 2.3.1). Nil for a public client.
    client_secret?: string
    --- Sends `client_id` and `client_secret` in the form instead
    --- (`client_secret_post`), for a server that takes no Basic ones.
    --- False by default.
    secret_in_form?: boolean
    --- The most bytes of the reply taken (64 KiB).
    max_bytes?: integer
    --- Sends the request: [`Http.request`] when nil.
    request?: Request
    --- Whether to take a TLS key exchange with no hybrid ML-KEM, as
    --- [`Http.Options.classical`] says. False by default.
    classical?: boolean
  end

  --- A token endpoint's reply that granted a token (RFC 6749 section
  --- 5.1).
  record Tokens
    --- The access token: never empty.
    access_token: string
    --- `Bearer`, where the reply says; a reply that names another
    --- type is refused.
    token_type?: string
    --- Seconds the access token lasts, from the reply: nil where it
    --- does not say, or says a number that is not a whole one above 0,
    --- and 2^32 (136 years) where it says more.
    expires_in?: integer
    --- The refresh token, where the reply gave one.
    refresh_token?: string
    --- Seconds the refresh token lasts, where the reply says
    --- (`refresh_token_expires_in`, as GitHub sends).
    refresh_expires_in?: integer
    --- The scopes granted, where the reply names them.
    scopes?: {string}
    --- The ID token of an OpenID Connect reply.
    id_token?: string
  end
end

--- The most bytes of a document [`Oauth.document`] takes, and of a token
--- endpoint's reply [`Oauth.post`] takes by default.
local MAX_BYTES <const> = 64 * 1024
--- The longest life of a token, in seconds: a time now and this one, in
--- nanoseconds, add up to an integer.
local LONGEST_LIFE <const> = 1 << 32

local refuse <const> = Failure.refuser("oauth")

--- `text`, a value a server sent, as words in a message: quoted, and at most `n` bytes, cut where a
--- character starts.
---
---     assert(Oauth.clip("abc", 2) == '"ab"...')
function Oauth.clip(text: string, n: integer): string
  if #text <= n then return Json.quote(text) end
  local at = n
  while at > 0 do
    local b = assert(text:byte(at + 1))
    if b < 0x80 or b >= 0xC0 then break end
    at = at - 1
  end
  return Json.quote(text:sub(1, at)) .. "..."
end

--- `count` random bytes as base64url: a `state`, a `nonce`, a verifier.
function Oauth.random(count: integer): (string) | (nil, Failure)
  local bytes, why = Rand.entropy(count)
  if bytes == nil then return nil, Failure.within(why, "oauth") end
  return Codec.base64url(bytes)
end

--- The S256 challenge of `verifier`: base64url of its SHA-256.
function Oauth.challenge(verifier: string): string
  return Codec.base64url(Hash.sha256(verifier))
end

--- A new PKCE pair.
function Oauth.pkce(): (Oauth.Pkce) | (nil, Failure)
  local verifier, why = Oauth.random(32)
  if verifier == nil then return nil, why end
  return { verifier = verifier, challenge = Oauth.challenge(verifier) }
end

--- How an OAuth error (RFC 6749 sections 4.1.2.1 and 5.2) reads in a
--- message: the code `error`, then `description` in brackets, each
--- quoted and cut short, as a server wrote them.
function Oauth.refusal(error_code: string, description?: string): string
  return Oauth.clip(error_code, 100) .. (if description ~= nil then " (" .. Oauth.clip(description, 200) .. ")" else "" end)
end

--- The JSON document at `url`, such as an authorization server's
--- metadata (RFC 8414) or its keys: at most 64 KiB, and no redirect is
--- followed. Nil and why where there is no reply, or one of status 200
--- holds no JSON object; what another status means is the caller's to say.
function Oauth.document(url: string, opts: Oauth.GetOptions): (Oauth.Document) | (nil, Failure)
  local send: Oauth.Request = opts.request or Http.request
  local got, why = send("GET", url, { timeout_ns = opts.timeout_ns, follow = false, max_bytes = MAX_BYTES,
    headers = { Accept = "application/json" } })
  if got == nil then return nil, why end
  if got.status ~= 200 then return { status = got.status } end
  local object, bad = Json.decode_object(got.body)
  if object == nil then return nil, bad end
  return { status = 200, object = object }
end

--- Posts `form` to the token endpoint `url`, form-encoded, with the
--- client's credentials as `opts` says: the reply, whatever its
--- status, or why there is none. No redirect is followed.
function Oauth.post(url: string, form: {Url.Pair}, opts: Oauth.PostOptions): (Http.Reply) | (nil, Failure)
  local pairs_: mut {Url.Pair} = {}
  for _, pair in ipairs(form) do
    pairs_[#pairs_ + 1] = pair
  end
  local headers: mut {string: string} = {
    ["Content-Type"] = "application/x-www-form-urlencoded",
    Accept = "application/json",
  }
  local id, secret = opts.client_id, opts.client_secret
  if secret ~= nil then
    if id == nil then error("oauth: client_secret needs a client_id", 2) end
  end
  if secret ~= nil and id ~= nil and opts.secret_in_form ~= true then
    -- RFC 6749 section 2.3.1: each half form-encoded before it is joined.
    local function enc(s: string): string return (Url.escape(s):gsub("%%20", "+")) end
    headers["Authorization"] = "Basic " .. Codec.base64(enc(id) .. ":" .. enc(secret))
  elseif id ~= nil then
    pairs_[#pairs_ + 1] = { name = "client_id", value = id }
    if secret ~= nil then pairs_[#pairs_ + 1] = { name = "client_secret", value = secret } end
  end
  local send: Oauth.Request = opts.request or Http.request
  local got, why = send("POST", url, { timeout_ns = opts.timeout_ns, follow = false,
    max_bytes = opts.max_bytes or MAX_BYTES, body = Url.encode_query(pairs_), headers = headers,
    classical = opts.classical })
  if got == nil then return nil, Failure.within(why, "oauth: the token endpoint") end
  return got
end

--- The `error` code of a token endpoint's reply `got`, where it holds
--- one (RFC 6749 section 5.2): GitHub's device flow answers 200 with
--- `authorization_pending` while it waits.
function Oauth.error_of(got: Http.Reply): string?
  local object = Json.decode_object(got.body)
  if object == nil then return nil end
  return Json.string_of(object["error"])
end

--- The tokens a token endpoint's reply `got` grants, or why it grants
--- none: a status that is not 200, an `error`, a body that is not a
--- JSON object, no `access_token`, or a `token_type` that is not
--- Bearer.
function Oauth.tokens(got: Http.Reply): (Oauth.Tokens) | (nil, Failure)
  local object, bad = Json.decode_object(got.body)
  local err = if object ~= nil then Json.string_of(object["error"]) else nil end
  if object ~= nil and (got.status ~= 200 or err ~= nil) then
    if err == nil then
      return refuse("the token endpoint answered HTTP " .. tostring(got.status))
    end
    return refuse("the token endpoint refused: " .. Oauth.refusal(err, Json.string_of(object["error_description"])))
  end
  if object == nil then
    return refuse("the token endpoint answered HTTP " .. tostring(got.status) .. " with no JSON object: " ..
        bad.message)
  end
  local access = Json.string_of(object["access_token"])
  if access == nil or access == "" then return refuse("the token endpoint gave no access_token") end
  local kind = Json.string_of(object["token_type"])
  if object["token_type"] ~= nil and (kind == nil or kind:lower() ~= "bearer") then
    return refuse("the token endpoint gave a token_type that is not Bearer")
  end
  local function positive(name: string): integer?
    local n = Json.integer_of(object[name])
    if n ~= nil and n > 0 then return math.min(n, LONGEST_LIFE) end
    return nil
  end
  local scopes: {string}? = nil
  local scope = Json.string_of(object["scope"])
  if scope ~= nil then
    local list: mut {string} = {}
    for each in scope:gmatch("%S+") do
      list[#list + 1] = each
    end
    scopes = list
  end
  return { access_token = access, token_type = kind, expires_in = positive("expires_in"),
    refresh_token = Json.string_of(object["refresh_token"]), refresh_expires_in = positive("refresh_token_expires_in"),
    scopes = scopes, id_token = Json.string_of(object["id_token"]) }
end

return Oauth
