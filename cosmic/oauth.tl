--- Shared OAuth 2.0 client operations: random state, PKCE (RFC 7636), fetching a metadata document, posting a form to
--- a token endpoint, and reading its reply (RFC 6749 section 5). The device flow (RFC 8628) is here whole. Any other
--- grant (authorization code, refresh token, or JWT) stays with the caller: [`cosmic.mcp.oauth`], [`Web.oidc`],
--- [`cosmic.github_device`] and [`cosmic.agent.auth`].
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
--- The device flow is for a program that no browser can come back to. The person enters a code at the server:
---
---     local how: Oauth.PostOptions = { client_id = client_id, timeout_ns = Clock.seconds(30) }
---     local code = assert(Oauth.device_code(device_endpoint, {}, how))
---     print("Enter " .. code.user_code .. " at " .. code.verification_uri)
---     local signed_in = assert(Oauth.device_tokens(token_endpoint, code, how))
---
--- No failure names a secret, a code or a verifier; what a token
--- endpoint says of itself is quoted and cut short.
--- @public

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local clip <const> = require("internal.cosmic.clip").quoted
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

  --- Function that sends a request, such as [`Http.request`]. Tests can supply their own.
  type Request = function(method: string, url: string, opts: Http.RequestOptions): (Http.Reply) | (nil, Failure)

  --- Options for [`Oauth.document`].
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

  --- Options for [`Oauth.post`].
  record PostOptions
    --- How long the request may take.
    timeout_ns: integer
    --- The client's ID, sent in the form, or in the Basic credentials if `client_secret` is set. Nil sends neither.
    client_id?: string
    --- The client's secret, sent with `client_id` as HTTP Basic
    --- credentials (RFC 6749 section 2.3.1). Nil for a public client.
    client_secret?: string
    --- Sends `client_id` and `client_secret` in the form instead (`client_secret_post`), for servers that do not
    --- accept Basic credentials. False by default.
    secret_in_form?: boolean
    --- Maximum reply size in bytes (default 64 KiB).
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
    --- Seconds the access token lasts. Nil if the reply omits it or gives a value that is not a whole number above 0,
    --- and capped at 2^32 (136 years).
    expires_in_seconds?: integer
    --- The refresh token, where the reply gave one.
    refresh_token?: string
    --- Seconds the refresh token lasts, where the reply says
    --- (`refresh_token_expires_in`, as GitHub sends).
    refresh_expires_in_seconds?: integer
    --- The scopes granted, where the reply lists them.
    scopes?: {string}
    --- The ID token of an OpenID Connect reply.
    id_token?: string
  end

  --- The codes that start a device flow, from [`Oauth.device_code`]. A program can store them and call
  --- [`Oauth.device_tokens`] after a restart.
  record DeviceCode
    --- The code that gets the token. It is a secret, so do not show it.
    device_code: string
    --- The code that the person enters, such as `WDJB-MJHT`.
    user_code: string
    --- The address where the person enters the code.
    verification_uri: string
    --- When both codes stop working, in Unix seconds.
    expires_at: integer
    --- The minimum time between two requests for the token, in seconds.
    interval_seconds: integer
  end
end

--- Maximum bytes [`Oauth.document`] reads, and the default limit for [`Oauth.post`] replies.
local MAX_BYTES <const> = 64 * 1024
--- Maximum token lifetime, in seconds: current time plus this duration, in nanoseconds, still fits in an integer.
local LONGEST_LIFE <const> = 1 << 32

local refuse <const> = Failure.refuser("oauth")

--- Returns `count` random bytes encoded as base64url, for a `state`, `nonce`, or verifier.
function Oauth.random(count: integer): (string) | (nil, Failure)
  local bytes, why = Rand.entropy(count)
  if bytes == nil then return nil, Failure.within(why, "oauth") end
  return Codec.base64url(bytes)
end

--- Returns the S256 challenge of `verifier`: base64url of its SHA-256.
function Oauth.challenge(verifier: string): string
  return Codec.base64url(Hash.sha256(verifier))
end

--- Returns a new PKCE pair.
function Oauth.pkce(): (Oauth.Pkce) | (nil, Failure)
  local verifier, why = Oauth.random(32)
  if verifier == nil then return nil, why end
  return { verifier = verifier, challenge = Oauth.challenge(verifier) }
end

--- Formats an OAuth error (RFC 6749 sections 4.1.2.1 and 5.2) for a message: the `error` code, then `description` in
--- parentheses, each quoted and cut short as sent by the server.
function Oauth.refusal(error_code: string, description?: string): string
  return clip(error_code, 100) .. (if description ~= nil then " (" .. clip(description, 200) .. ")" else "" end)
end

--- Fetches the JSON document at `url`, such as an authorization server's metadata (RFC 8414) or its keys. Reads at
--- most 64 KiB and does not follow redirects. Returns nil and a failure if there is no reply or a 200 reply holds no
--- JSON object. Other statuses are returned for the caller to interpret.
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

--- Posts `form` as [`Oauth.post`] does. A failure names `endpoint`.
local function send_form(endpoint: string, url: string, form: {Url.Pair}, opts: Oauth.PostOptions): (Http.Reply) | (nil, Failure)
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
    if id == nil then error("oauth: client_secret requires client_id", 3) end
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
  if got == nil then return nil, Failure.within(why, "oauth: " .. endpoint) end
  return got
end

--- Posts `form` (form-encoded) to the token endpoint `url` with the client credentials from `opts`, without following
--- redirects. Returns the reply regardless of status, or nil and a failure if no reply arrives.
function Oauth.post(url: string, form: {Url.Pair}, opts: Oauth.PostOptions): (Http.Reply) | (nil, Failure)
  local got, why = send_form("the token endpoint", url, form, opts)
  if got == nil then return nil, why end
  return got
end

--- Returns the `error` code from a token endpoint reply `got`, if present (RFC 6749 section 5.2). For example,
--- GitHub's device flow replies 200 with `authorization_pending` while waiting.
function Oauth.error_of(got: Http.Reply): string?
  local object = Json.decode_object(got.body)
  if object == nil then return nil end
  return Json.string_of(object["error"])
end

--- Returns the member `name` of `object` if it is a whole number above 0, at most 2^32, or nil.
local function positive(object: {string: Json.Value}, name: string): integer?
  local n = Json.integer_of(object[name])
  if n ~= nil and n > 0 then return math.min(n, LONGEST_LIFE) end
  return nil
end

--- Returns the tokens granted by a token endpoint reply `got`. Fails if the status is not 200, the body is not a JSON
--- object, `error` is present, `access_token` is missing, or `token_type` is not Bearer.
function Oauth.tokens(got: Http.Reply): (Oauth.Tokens) | (nil, Failure)
  local object, bad = Json.decode_object(got.body)
  local err = if object ~= nil then Json.string_of(object["error"]) else nil end
  if object ~= nil and (got.status ~= 200 or err ~= nil) then
    if err == nil then
      return refuse("the token endpoint returned HTTP " .. tostring(got.status))
    end
    return refuse("the token endpoint refused: " .. Oauth.refusal(err, Json.string_of(object["error_description"])))
  end
  if object == nil then
    return refuse("the token endpoint returned HTTP " .. tostring(got.status) .. " with no JSON object: " ..
        bad.message)
  end
  local access = Json.string_of(object["access_token"])
  if access == nil or access == "" then
    return refuse("the token endpoint returned no access_token")
  end
  local kind = Json.string_of(object["token_type"])
  if object["token_type"] ~= nil and (kind == nil or kind:lower() ~= "bearer") then
    return refuse("the token endpoint returned a token_type that is not Bearer")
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
  return { access_token = access, token_type = kind, expires_in_seconds = positive(object, "expires_in"),
    refresh_token = Json.string_of(object["refresh_token"]), refresh_expires_in_seconds = positive(object, "refresh_token_expires_in"),
    scopes = scopes, id_token = Json.string_of(object["id_token"]) }
end

local function now_s(): integer
  return Clock.now_ns() // Clock.seconds(1)
end

--- Starts a device flow (RFC 8628) at the device authorization endpoint `url`, and returns the codes. `form` has the
--- fields beside the client ID, such as `scope`. Show the person `user_code` and `verification_uri`, then call
--- [`Oauth.device_tokens`]. If the reply does not say how long the codes last, they last 15 minutes.
function Oauth.device_code(url: string, form: {Url.Pair}, opts: Oauth.PostOptions): (Oauth.DeviceCode) | (nil, Failure)
  local got, why = send_form("the device endpoint", url, form, opts)
  if got == nil then return nil, why end
  local said, _ = Json.decode_object(got.body)
  local object = said or {}
  local device, user = Json.string_of(object["device_code"]), Json.string_of(object["user_code"])
  local uri = Json.string_of(object["verification_uri"])
  if device == nil or user == nil or uri == nil then
    local err = Json.string_of(object["error"])
    if err == nil then
      return refuse("the device endpoint returned HTTP " .. tostring(got.status) .. " with no device code")
    end
    return refuse("the device endpoint refused: " .. Oauth.refusal(err, Json.string_of(object["error_description"])))
  end
  return { device_code = device, user_code = user, verification_uri = uri,
    expires_at = now_s() + (positive(object, "expires_in") or 900), interval_seconds = positive(object, "interval") or 5 }
end

--- Waits until the person has entered `code`, and returns the tokens from the token endpoint `url`. Asks again if a
--- request fails or the server is busy, because the person may already be at the server.
---
--- Returns nil and a failure if the person or the server refuses. The failure's kind is "timeout" if the code expired,
--- and "cancelled" if the wait was cancelled; the code still works after a cancelled wait. Calls `goes_on` before and
--- after each request. If it fails, the wait ends with its failure.
function Oauth.device_tokens(url: string, code: Oauth.DeviceCode, opts: Oauth.PostOptions,
                             goes_on?: function(): (true) | (nil, Failure)): (Oauth.Tokens) | (nil, Failure)
  local form: {Url.Pair} = { { name = "grant_type", value = "urn:ietf:params:oauth:grant-type:device_code" },
    { name = "device_code", value = code.device_code } }
  local every = math.max(1, code.interval_seconds)
  local lost: Failure? = nil
  while now_s() < code.expires_at do
    local slept, cancelled = Clock.sleep(Clock.seconds(every))
    if slept == nil then return nil, cancelled end
    if goes_on ~= nil then
      local on, given_up = goes_on()
      if on == nil then return nil, given_up end
    end
    local got, unsent = Oauth.post(url, form, opts)
    if goes_on ~= nil then
      local on, given_up = goes_on()
      if on == nil then return nil, given_up end
    end
    if got == nil then
      lost = unsent
      continue
    end
    local object = Json.decode_object(got.body)
    local busy = got.status >= 500 or got.status == 429 or got.status == 408
    if object == nil and not busy and got.status >= 300 then
      return refuse("the token endpoint returned HTTP " .. tostring(got.status))
    end
    -- A server between may answer with a page of its own.
    if object == nil or busy then
      lost = Failure.new("oauth: the token endpoint returned HTTP " .. tostring(got.status))
      continue
    end
    lost = nil
    local err = Json.string_of(object["error"])
    if err == nil then return Oauth.tokens(got) end
    if err == "slow_down" then
      every = math.max(every + 5, positive(object, "interval") or 0)
    elseif err == "access_denied" then
      return refuse("the sign-in was cancelled")
    elseif err == "expired_token" then
      break
    elseif err ~= "authorization_pending" then
      -- The code alone: a description may quote the device code.
      return refuse("the token endpoint refused: " .. Oauth.refusal(err))
    end
  end
  return nil, Failure.timeout("oauth: the code expired: start again" ..
      (if lost ~= nil then "; the last request failed: " .. tostring(lost) else "" end))
end

return Oauth
