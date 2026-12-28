--- Login with an OpenID Connect provider for an app served to the internet. It uses the authorization code flow with
--- PKCE (RFC 7636), checks the ID token against the provider's published keys, and keeps the identity in the app's
--- session.
---
---     local Html = require("cosmic.html")
---     local Session = require("cosmic.web.session")
---     local SessionCookie = require("cosmic.web.session.cookie")
---     local Web = require("cosmic.web")
---
---     local app = Web.app{
---       routes = {
---         Web.get("/", function(req: Web.Request): Web.Response
---           local who = Web.who(req).oidc
---           if who == nil then return Web.html(Html.trust('<a href="/auth/login">log in</a>')) end
---           return Web.text("hello " .. (who.name or who.subject))
---         end),
---         Web.get("/admin", function(_: Web.Request): Web.Response
---           return Web.text("the switches")
---         end, { middleware = { Web.require_login() } }),
---       },
---       middleware = {
---         Session.middleware{ store = SessionCookie.store{ keys = keys } },
---         Web.oidc{
---           issuer = "https://accounts.example.com",
---           client_id = "my-app",
---           client_secret = secret,
---           redirect_uri = "https://app.example.com/auth/callback",
---         },
---       },
---     }
---
--- The middleware handles three paths itself, before the routes:
---
--- - `GET /auth/login?next=/admin` sends the browser to the provider and keeps a new `state`, `nonce` and PKCE
---   challenge in the session. A cross-site request that is not a navigation of the browser's window (an image, a
---   frame, a script or a fetch) is refused with 403, so another page cannot push logins under way out of the
---   session.
--- - The path of `redirect_uri` takes the provider's response, trades the code for tokens at the token endpoint, and
---   checks the ID token. It regenerates the session, keeps the identity there (replacing any earlier passkey login),
---   and sends the browser to `next`.
--- - `POST /auth/logout` ends the session, and ends the login at the provider too when `provider_logout` is given. A
---   POST from another site is refused with 403, as [`cosmic.web.csrf`]'s Origin layer refuses one, and
---   `Sec-Fetch-Site: same-site` is refused too. Behind a proxy that ends TLS, set `trusted_proxy`, or every logout
---   from a browser is refused.
---
--- Every other request goes on to the app with the identity from the session. [`Web.who`] reads it and
--- [`Web.require_login`] requires it (use `Web.require_login("oidc")` beside [`Web.passkeys`] when a passkey must not
--- suffice). [`cosmic.web.session`]'s middleware must run outside this one, because the session keeps the login.
---
--- On the first login or logout, the middleware discovers the provider from `issuer` with OpenID Connect Discovery
--- and fetches its signing keys from `jwks_uri`. Discovery results are kept while the process runs. Keys are kept for
--- an hour, and fetched again at most once a minute when a token fails verification (such as after the provider rolls
--- to a new key). Each fetch follows no redirects, reads at most 64 KiB, and waits at most 5 seconds through the
--- server's run, so other requests are served meanwhile.
---
--- The token endpoint's reply must be at most 64 KiB and grant a Bearer `access_token` with the `id_token`, as OpenID
--- Connect Core (3.1.3.3) requires ([`Oauth.tokens`]). Otherwise, the login is refused with 401. If the provider
--- cannot be reached, the request gets 503 and the reason is written to the app's sink. A failed discovery or key
--- fetch is not retried for 10 seconds. Requests during that window get 503 right away.
---
--- Because any caller can start a code-for-token trade with two requests, trades are rate-limited:
---
--- - One client address may start 30 trades per minute, have 10 fail or be refused per minute, and have 10 under way
---   at once.
--- - All clients together may have 600 fail or be refused per minute.
---
--- Past these limits, the callback responds with 429, and the login under way can retry it. An IPv6 client counts by
--- its /64, which one host commonly holds whole. Someone with 60 of those prefixes, or 60 IPv4 addresses, can still
--- use up the shared limit. Behind a proxy, every client has the proxy's address unless the app sets `trusted_proxy`.
---
--- A login under way is also kept in the session: its `state`, `nonce` and PKCE verifier. The signed cookie store
--- ([`cosmic.web.session.cookie`]) signs its data without hiding it, so the browser can read those values. The code
--- flow allows this because only the provider issues the code and it is used once. The cookie store cannot revoke a
--- cookie, so logout ends the session in the browser alone. The SQLite store ([`cosmic.web.session.sqlite`]) ends it
--- on the server.
---
--- A token is accepted only if [`Jose.verify_jwt`] checks it, from the configured issuer, for this client, with the
--- `nonce` of the login that asked for it. `redirect_uri`, `issuer` and the provider's endpoints must use https, or
--- http to a loopback address for tests ([`Url.secure`]). `localhost` is allowed only for URLs the browser visits:
--- `redirect_uri`, `provider_logout` and the provider's `end_session_endpoint`. This program fetches the other URLs
--- itself, and a hostname could resolve anywhere.
--- @public

local Attempts = require("cosmic.web.attempts")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Csrf = require("cosmic.web.csrf")
local Http = require("cosmic.http")
local Jose = require("cosmic.jose")
local Json = require("cosmic.json")
local Oauth = require("cosmic.oauth")
local Poll = require("cosmic.poll")
local Identities = require("cosmic.web.identity")
local Login = require("cosmic.web.login")
local Response = require("cosmic.web.response")
local Session = require("cosmic.web.session")
local Types = require("cosmic.web.types")
local Url = require("cosmic.url")

local record Oidc
  --- Who logged in: see [`cosmic.web.identity.Oidc`].
  type Identity = Identities.Oidc

  --- What discovery finds of a provider (OpenID Connect Discovery 1.0
  --- section 3), or what an app gives where its provider has none.
  record Provider
    --- The issuer, exactly as its tokens name it.
    issuer: string
    --- Where the browser is sent to log in.
    authorization_endpoint: string
    --- Where a code is traded for tokens.
    token_endpoint: string
    --- Where the provider's signing keys are.
    jwks_uri: string
    --- Where a login at the provider is ended, when it has one.
    end_session_endpoint?: string
    --- Whether the provider includes `iss` in its login response (RFC 9207). When true, a response without `iss` is
    --- refused.
    iss_in_answer?: boolean
  end

  --- Sends a request: [`Http.request`] by default. A test stands in for
  --- the provider with one of its own.
  type Fetch = Oauth.Request

  --- What [`Web.oidc`] takes.
  record Options
    --- The provider's issuer URL, as its tokens name it.
    issuer: string
    --- The app's client id at the provider.
    client_id: string
    --- The app's client secret, sent with HTTP basic authentication
    --- (`client_secret_basic`). Nil for a public client, which proves
    --- itself with PKCE alone.
    client_secret?: string
    --- The absolute URL the provider sends the browser back to, as it
    --- is registered there. The middleware handles its path.
    redirect_uri: string
    --- The scopes asked for: `openid email profile` by default.
    --- `openid` is always asked for.
    scopes?: {string}
    --- The path that starts a login ("/auth/login").
    login_path?: string
    --- The path that ends one ("/auth/logout"), for a POST.
    logout_path?: string
    --- Where logout sends the browser after ("/").
    after_logout?: string
    --- The absolute URL the provider sends the browser to after ending its own login, registered there as a
    --- post-logout redirect URI. When given and the provider has an `end_session_endpoint`, logout goes through the
    --- provider. Otherwise, logout ends the app's session alone. Some providers also expect the login's ID token
    --- (`id_token_hint`). It is sent when the session uses a server-side store ([`cosmic.web.session.sqlite`]), which
    --- keeps the token with all of its claims unless it is over 2 KiB.
    provider_logout?: string
    --- ID token claims to keep in [`cosmic.web.identity.Oidc.claims`] beside the standard ones (for example,
    --- `groups`). Each claim is stored in the session. Under the signed cookie store, the whole session must fit in
    --- its cookie, or the login fails with 500.
    keep_claims?: {string}
    --- How long a login lasts, in nanoseconds (at least one second), or nil to last as long as the session. Fractions
    --- of a second are dropped. This does not bound passkey logins. [`Web.passkeys`] has its own.
    max_age_ns?: integer
    --- More parameters of the authorization request (`prompt`,
    --- `login_hint`, `hd`, ...). Those the flow sets itself are refused.
    params?: {string: string}
    --- The algorithms the ID token may be signed with: all of
    --- [`Jose.Algorithm`]'s by default.
    algs?: {Jose.Algorithm}
    --- The provider's metadata, for a provider without discovery. When set, discovery is skipped.
    provider?: Provider
    --- Sends a request: see [`Oidc.Fetch`].
    fetch?: Fetch
    --- The time in seconds since the epoch, for a test.
    now?: function(): integer
  end
end

--- What a check of an ID token found.
local record Verdict
  --- The token's claims, if the token is valid.
  claims?: {string: Json.Value}
  --- Why it is not.
  reason: string
  --- Whether that is because the provider could not be reached.
  down: boolean
end

--- The key a request's identity is kept under.
local IDENTITY: Types.Key<Oidc.Identity> = Identities.OIDC

--- The session key of who logged in.
local KEPT <const> = Login.OIDC
--- The longest ID token a session keeps, in bytes, for provider logout. The token goes in a header, and some proxies
--- limit headers to 4 KiB in all.
local MAX_HINT <const> = 2048
--- The logins under way, by state: each may take ten minutes.
local PENDING: Login.Pending = Login.pending("_oidc_pending", 600)
--- How long a request to the provider may take.
local REQUEST_TIMEOUT <const> = 5 * 1000000000
--- How long a failed discovery or key fetch is cached, in seconds. While the provider is down or slow, a stream of
--- requests costs one fetch per period.
local RETRY_SECONDS <const> = 10
--- The trades of a code for tokens one client address may start in
--- `EXCHANGE_WINDOW`.
local EXCHANGES_PER_ADDRESS <const> = 30
--- The trades one client address may have fail or be refused in
--- `EXCHANGE_WINDOW`, and may have under way at once.
local FAILURES_PER_ADDRESS <const> = 10
--- The trades all clients together may have fail or be refused in
--- `EXCHANGE_WINDOW`. A success counts only for its address, so that one
--- address cannot use up what every other has.
local FAILURES <const> = 600
local EXCHANGE_WINDOW <const> = Clock.minutes(1)
--- How long the provider's keys are kept before they are fetched again.
local KEYS_SECONDS <const> = 3600
--- Minimum seconds between key refetches triggered by an unknown key. A stream of forged tokens costs one fetch per
--- period.
local REFETCH_SECONDS <const> = 60

--- The claims an identity always keeps.
local STANDARD: {string} = {
  "iss", "sub", "email", "email_verified", "name", "preferred_username", "picture", "auth_time",
}

--- The parameters of the authorization request the flow sets itself.
local OWN_PARAMS: {string: boolean} = {
  response_type = true, client_id = true, redirect_uri = true, scope = true, state = true,
  nonce = true, code_challenge = true, code_challenge_method = true,
}

--- Whether `url` is https, or http to this machine ([`Login.secure`]). When `browser` is true, a browser visits the
--- URL and `localhost` is allowed. Otherwise, this program fetches it and only a loopback address is allowed.
local function secure_url(url: string, browser?: boolean): boolean
  return Login.secure(url, browser == true) ~= nil
end

--- Sanitizes `said` (a provider string passed through the browser) for a problem's detail. RFC 6749 allows only
--- printable ASCII in `error` and `error_description`, so any other byte becomes "?". Keeps at most 200 bytes.
local function plain(said: string): string
  return (said:sub(1, 200):gsub("[^ -~]", "?"))
end

--- Whether `req` is a cross-site request that is not a navigation of the browser's window, such as an image, frame,
--- script or fetch made by a page without the user. A link followed from another site is a document navigation. A
--- browser that sends no `Sec-Fetch-Site` is allowed. One that sends a cross-site `Sec-Fetch-Site` without
--- `Sec-Fetch-Mode` and `Sec-Fetch-Dest` is refused.
local function cross_site_subresource(req: Types.Request): boolean
  local site = req.headers["sec-fetch-site"]
  if site == nil then return false end
  site = site:lower()
  if site == "same-origin" or site == "none" then return false end
  local mode = (req.headers["sec-fetch-mode"] or ""):lower()
  local dest = (req.headers["sec-fetch-dest"] or ""):lower()
  return mode ~= "navigate" or dest ~= "document"
end

--- 32 random bytes, base64url: a state or a nonce.
local function random_token(): string
  return (assert(Oauth.random(32)))
end

--- Returns whether `url` has a fragment. An authorization or token endpoint must not have one (RFC 6749 sections 3.1
--- and 3.2). A query added to a URL with a fragment would become part of the fragment.
local function has_fragment(url: string): boolean
  return url:find("#", 1, true) ~= nil
end

--- Parses the provider from discovery document `doc` and checks it against `issuer`. Returns nil and a reason if
--- `doc` names another issuer (Discovery section 4.3), lacks an endpoint, or has an endpoint that is not https.
local function read_provider(doc: {string: Json.Value}, issuer: string): Oidc.Provider?, string
  if Json.string_of(doc["issuer"]) ~= issuer then
    return nil, "the discovery document names another issuer"
  end
  local found: mut {string: string} = {}
  for _, name in ipairs({ "authorization_endpoint", "token_endpoint", "jwks_uri" }) do
    local url = Json.string_of(doc[name])
    if url == nil then return nil, "the discovery document has no " .. name end
    if not secure_url(url) then return nil, ("the provider's %s is not https"):format(name) end
    if name ~= "jwks_uri" and has_fragment(url) then
      return nil, ("the provider's %s has a fragment (#)"):format(name)
    end
    found[name] = url
  end
  local ending = Json.string_of(doc["end_session_endpoint"])
  if ending ~= nil and (has_fragment(ending) or not secure_url(ending, true)) then ending = nil end
  return {
    issuer = issuer,
    authorization_endpoint = assert(found["authorization_endpoint"]),
    token_endpoint = assert(found["token_endpoint"]),
    jwks_uri = assert(found["jwks_uri"]),
    end_session_endpoint = ending,
    iss_in_answer = doc["authorization_response_iss_parameter_supported"] == true,
  }, ""
end

--- Returns the identity stored in a session, or nil if none is present or it is incomplete.
local function kept_identity(value: Json.Value?): Oidc.Identity?
  if value == nil then return nil end
  local object, _ = Json.to_object(value)
  if object == nil then return nil end
  local claims_value = object["claims"]
  local at = object["at"]
  if claims_value == nil or not at is integer then return nil end
  local claims, _ = Json.to_object(claims_value)
  if claims == nil then return nil end
  local iss, sub = Json.string_of(claims["iss"]), Json.string_of(claims["sub"])
  if iss == nil or sub == nil then return nil end
  return {
    issuer = iss,
    subject = sub,
    email = Json.string_of(claims["email"]),
    email_verified = claims["email_verified"] == true,
    name = Json.string_of(claims["name"]),
    preferred_username = Json.string_of(claims["preferred_username"]),
    picture_url = Json.string_of(claims["picture"]),
    logged_in_at = at,
    claims = claims,
  }
end

--- Returns the ID token stored with login `value` if `issuer` issued it to `client_id`. A store may hold logins for
--- more than one provider or client, and each token belongs only to its own provider.
local function hint_of(value: Json.Value?, issuer: string, client_id: string): string?
  local identity = kept_identity(value)
  if value == nil or identity == nil or identity.issuer ~= issuer then return nil end
  local held, _ = Json.to_object(value)
  if held == nil or held["client"] ~= client_id then return nil end
  return Json.string_of(held["id_token"])
end

--- The result of a token exchange with the provider.
local record Granted
  claims: {string: Json.Value}
  id_token: string
end

--- Returns middleware for logging in with an OpenID Connect provider (see the module description). Raises with the
--- option name if any option is invalid, before the app serves.
---
---     local auth = Web.oidc{ issuer = issuer, client_id = id, redirect_uri = uri }
function Oidc.middleware(opts: Oidc.Options): Types.Middleware
  if not secure_url(opts.issuer) then error("web: oidc: issuer must be an https URL", 2) end
  if opts.client_id == "" then error("web: oidc: client_id must not be empty", 2) end
  if not secure_url(opts.redirect_uri, true) then
    error("web: oidc: redirect_uri must be an https URL", 2)
  end
  local redirect = assert(Url.parse(opts.redirect_uri))
  local callback_path = if redirect.path == "" then "/" else redirect.path end
  local login_path = Login.path(opts.login_path, "/auth/login", "web: oidc: login_path")
  local logout_path = Login.path(opts.logout_path, "/auth/logout", "web: oidc: logout_path")
  local after_logout = opts.after_logout or "/"
  if not Response.local_path(after_logout) then
    error("web: oidc: after_logout must be a local path", 2)
  end
  local provider_logout = opts.provider_logout
  if provider_logout ~= nil and not secure_url(provider_logout, true) then
    error("web: oidc: provider_logout must be an https URL", 2)
  end
  local max_age_ns = opts.max_age_ns
  if max_age_ns ~= nil and (math.type(max_age_ns) ~= "integer" or max_age_ns < Clock.seconds(1)) then
    error("web: oidc: max_age_ns is a number of nanoseconds, at least a second", 2)
  end
  local max_age = if max_age_ns ~= nil then max_age_ns // Clock.seconds(1) else nil end
  for name in pairs(opts.params or {}) do
    if OWN_PARAMS[name] == true then
      error(("web: oidc: params must not set %s, which the flow sets"):format(name), 2)
    end
  end
  local scopes: mut {string} = { "openid" }
  for _, scope in ipairs(opts.scopes or { "email", "profile" }) do
    if scope ~= "openid" then scopes[#scopes + 1] = scope end
  end
  local scope = table.concat(scopes, " ")
  local keep: mut {string} = {}
  for _, name in ipairs(STANDARD) do
    keep[#keep + 1] = name
  end
  for _, name in ipairs(opts.keep_claims or {}) do
    keep[#keep + 1] = name
  end
  local fetch: Oidc.Fetch = opts.fetch or Http.request
  local now = Login.clock(opts.now)
  -- A test's clock moves the limits too.
  local now_ns: (function(): integer)? = nil
  if opts.now ~= nil then now_ns = function(): integer return now() * 1000000000 end end
  local by_address = Attempts.limiter{ limit = EXCHANGES_PER_ADDRESS, window_ns = EXCHANGE_WINDOW, now_ns = now_ns }
  local failed_by_address = Attempts.limiter{ limit = FAILURES_PER_ADDRESS, window_ns = EXCHANGE_WINDOW, now_ns = now_ns }
  local everyone = Attempts.limiter{ limit = FAILURES, window_ns = EXCHANGE_WINDOW, now_ns = now_ns }
  -- The trades under way, by client address.
  local trading: mut {string: integer} = {}

  local given = opts.provider
  if given ~= nil and given.issuer ~= opts.issuer then
    error("web: oidc: provider.issuer must be the issuer", 2)
  end
  if given ~= nil then
    -- Applies the same checks as for a discovered provider.
    if not (secure_url(given.authorization_endpoint) and secure_url(given.token_endpoint) and
        secure_url(given.jwks_uri)) then
      error("web: oidc: provider's authorization_endpoint, token_endpoint and jwks_uri must be https URLs", 2)
    end
    local ending = given.end_session_endpoint
    for _, url in ipairs({ given.authorization_endpoint, given.token_endpoint, ending or "" }) do
      if has_fragment(url) then
        error("web: oidc: a provider's endpoint must not have a fragment (#): " .. url, 2)
      end
    end
    if ending ~= nil and not secure_url(ending, true) then
      error("web: oidc: provider's end_session_endpoint must be an https URL", 2)
    end
  end
  local provider: Oidc.Provider? = given
  local keys: {Jose.Jwk}? = nil
  local keys_at = 0
  local discovery_failure: string? = nil
  local discovery_failed_at = 0
  local keys_failure: string? = nil
  local keys_failed_at = 0

  --- Returns `failure` if it occurred less than `RETRY_SECONDS` before `t`, or nil.
  local function recent(failure: string?, at: integer, t: integer): string?
    if failure ~= nil and t >= at and t - at < RETRY_SECONDS then return failure end
    return nil
  end

  --- Fetches the JSON document at `url`, labelling any failure with `what`.
  local function document(what: string, url: string): ({string: Json.Value}) | (nil, Failure)
    local got, why = Oauth.document(url, { timeout_ns = REQUEST_TIMEOUT, request = fetch })
    if got == nil then return nil, Failure.within(why, what) end
    local object = got.object
    if object == nil then
      return nil, Failure.new(("%s: %s answered %d"):format(what, url, got.status))
    end
    return object
  end

  --- Fetches and parses the provider's discovery document.
  local function discover(): (Oidc.Provider) | (nil, Failure)
    local doc, why = document("discovery", (opts.issuer:gsub("/$", "")) .. "/.well-known/openid-configuration")
    if doc == nil then return nil, why end
    local found, trouble = read_provider(doc, opts.issuer)
    if found == nil then return nil, Failure.new("discovery: " .. trouble) end
    return found
  end

  -- The discovery document and keys are each fetched one at a time. While a fetch is in flight, other requests wait
  -- for it, check its result, and fetch only if it left nothing.
  local discovery_flight = Poll.flight("a fetch of it is under way")

  --- Returns the provider, discovering and caching it on the first call that succeeds.
  local function discovered(): Oidc.Provider?, string
    while true do
      local have = provider
      if have ~= nil then return have, "" end
      local failed = recent(discovery_failure, discovery_failed_at, now())
      if failed ~= nil then return nil, failed end
      if not discovery_flight:under_way() or not Poll.in_task() then break end
      local waited, cut = discovery_flight:wait_out()
      if not waited then return nil, "discovery: " .. cut.message end
    end
    local _ <close> = discovery_flight:begin()
    local t = now()
    local found, why = discover()
    if found == nil then
      -- A cancel is this request's, not the provider's: no reason to wait before asking again.
      if why.kind ~= "cancelled" then discovery_failure, discovery_failed_at = why.message, t end
      return nil, why.message
    end
    provider = found
    return found, ""
  end

  --- Fetches the provider's keys.
  local function fetch_keys(p: Oidc.Provider): ({Jose.Jwk}) | (nil, Failure)
    local set, why = document("keys", p.jwks_uri)
    if set == nil then return nil, why end
    local got, trouble = Jose.keys(set)
    if got == nil then return nil, Failure.new("keys: " .. tostring(trouble)) end
    return got
  end

  local keys_flight = Poll.flight("a fetch of them is under way")

  --- Returns the provider's keys. Fetches them if none are cached, the cached keys are stale, or `fresh` is true and
  --- the last fetch is not too recent.
  local function provider_keys(p: Oidc.Provider, fresh: boolean): {Jose.Jwk}?, string
    while true do
      local t = now()
      local have = keys
      if have ~= nil and t - keys_at < KEYS_SECONDS and not (fresh and t - keys_at >= REFETCH_SECONDS) then
        return have, ""
      end
      local failed = recent(keys_failure, keys_failed_at, t)
      if failed ~= nil then return nil, failed end
      if not keys_flight:under_way() or not Poll.in_task() then break end
      -- A fresh request may reuse a fetch that started just before it; a key rotated during that window waits
      -- REFETCH_SECONDS.
      local waited, cut = keys_flight:wait_out()
      if not waited then return nil, "keys: " .. cut.message end
    end
    local _ <close> = keys_flight:begin()
    local t = now()
    local got, why = fetch_keys(p)
    if got == nil then
      if why.kind ~= "cancelled" then keys_failure, keys_failed_at = why.message, t end
      return nil, why.message
    end
    keys, keys_at = got, t
    return got, ""
  end

  --- Verifies `token` and returns its claims, or a verdict explaining why it failed.
  local function checked(p: Oidc.Provider, token: string, nonce: string): Verdict
    local jwt_opts: Jose.JwtOptions = {
      issuer = p.issuer, audience = opts.client_id, algs = opts.algs, now = now(),
    }
    local have, why = provider_keys(p, false)
    if have == nil then return { reason = why, down = true } end
    local claims, refused = Jose.verify_jwt(token, have, jwt_opts)
    if claims == nil then
      -- A provider that rolls its keys signs with one not yet fetched.
      local again, trouble = provider_keys(p, true)
      if again == nil then return { reason = trouble, down = true } end
      if again ~= have then claims, refused = Jose.verify_jwt(token, again, jwt_opts) end
    end
    if claims == nil then
      return { reason = "the ID token: " .. tostring(refused), down = false }
    end
    if Json.string_of(claims.claims["nonce"]) ~= nonce then
      return { reason = "the ID token is not of this login", down = false }
    end
    -- OpenID Connect Core section 3.1.3.7, items 4 and 5.
    local azp = claims.claims["azp"]
    if (#claims.aud > 1 or azp ~= nil) and azp ~= opts.client_id then
      return { reason = "the ID token is for another party", down = false }
    end
    if claims.sub == "" then return { reason = "the ID token names no subject", down = false } end
    return { claims = claims.claims, reason = "", down = false }
  end

  local function unreachable(req: Types.Request, why: string): Types.Response
    local sink = req.app.spec.sink
    if sink ~= nil then sink:line("oidc: " .. why) end
    return Response.problem(503, "the login provider cannot be reached")
  end

  local function login(req: Types.Request): Types.Response
    if cross_site_subresource(req) then
      return Response.problem(403, "a login starts from a link, not from a request another site makes")
    end
    local next_path = Login.next_of(req)
    local p, why = discovered()
    if p == nil then return unreachable(req, why) end
    local state, nonce, pkce = random_token(), random_token(), assert(Oauth.pkce())
    PENDING:begin(Session.of(req), state, { nonce = nonce, verifier = pkce.verifier, next = next_path }, now())
    local params: mut {Url.Pair} = {
      { name = "response_type", value = "code" },
      { name = "client_id", value = opts.client_id },
      { name = "redirect_uri", value = opts.redirect_uri },
      { name = "scope", value = scope },
      { name = "state", value = state },
      { name = "nonce", value = nonce },
      { name = "code_challenge", value = pkce.challenge },
      { name = "code_challenge_method", value = "S256" },
    }
    local extra: mut {string} = {}
    for name in pairs(opts.params or {}) do
      extra[#extra + 1] = name
    end
    table.sort(extra)
    for _, name in ipairs(extra) do
      params[#params + 1] = { name = name, value = assert((opts.params or {})[name]) }
    end
    return Response.redirect_external(Url.with_query(p.authorization_endpoint, Url.encode_query(params)), { status = 302 })
  end

  --- Exchanges `code` for tokens at `p` using the pending login `entry`. Returns the verified claims and ID token, or
  --- nil and the error response refusing the login.
  local function exchange(req: Types.Request, p: Oidc.Provider, entry: {string: Json.Value},
                          code: string): Granted?, Types.Response?
    local body, trouble = Oauth.post(p.token_endpoint, {
      { name = "grant_type", value = "authorization_code" },
      { name = "code", value = code },
      { name = "redirect_uri", value = opts.redirect_uri },
      { name = "code_verifier", value = assert(Json.string_of(entry["verifier"])) },
    }, { client_id = opts.client_id, client_secret = opts.client_secret, timeout_ns = REQUEST_TIMEOUT, request = fetch })
    if body == nil then return nil, unreachable(req, "token: " .. trouble.message) end
    local tokens, refused = Oauth.tokens(body)
    if tokens == nil then
      local sink = req.app.spec.sink
      if sink ~= nil then
        sink:line(("oidc: token: %s: %s"):format(p.token_endpoint, refused.message))
      end
      return nil, Response.problem(401, "the provider did not take the login's code")
    end
    local id_token = tokens.id_token
    if id_token == nil then
      return nil, Response.problem(401, "the provider returned no ID token")
    end
    local verdict = checked(p, id_token, assert(Json.string_of(entry["nonce"])))
    local claims = verdict.claims
    if claims == nil then
      if verdict.down then return nil, unreachable(req, verdict.reason) end
      return nil, Response.problem(401, verdict.reason)
    end
    local kept: mut {string: Json.Value} = {}
    for _, name in ipairs(keep) do
      local value = claims[name]
      if value ~= nil then kept[name] = value end
    end
    return { claims = kept, id_token = id_token }, nil
  end

  local function callback(req: Types.Request): Types.Response
    local query, bad = req:query()
    if query == nil then return Response.problem(400, tostring(bad)) end
    local state = Url.query_first(query, "state")
    if state == nil then return Response.problem(400, "the provider's answer has no state") end
    local session = Session.of(req)
    local entry = PENDING:find(session, state, now())
    if entry == nil then
      return Response.problem(400, "no login of this browser is under way with this state")
    end
    -- Each response that refuses the login uses up its state.
    local function spend()
      PENDING:spend(session, state, now())
    end
    local failed = Url.query_first(query, "error")
    if failed ~= nil then
      spend()
      local said = Url.query_first(query, "error_description")
      return Response.problem(401, "the provider refused the login: " .. plain(failed) ..
          (if said ~= nil and said ~= "" then " (" .. plain(said) .. ")" else "" end))
    end
    local code = Url.query_first(query, "code")
    if code == nil or code == "" then
      spend()
      return Response.problem(400, "the provider's answer has no code")
    end
    local p, why = discovered()
    if p == nil then return unreachable(req, why) end
    -- Refuse before spending the state so the browser can retry. Nothing waits between checking and counting, and
    -- each address counts its in-flight exchanges so exchanges waiting on the provider count too. An IPv6 client
    -- counts by its /64; otherwise one host would have a fresh address for each exchange.
    local address = Attempts.client_key(req)
    local wait_ns = math.max(by_address:wait_ns(address), failed_by_address:wait_ns(address),
      everyone:wait_ns(""))
    if wait_ns == 0 and (trading[address] or 0) >= FAILURES_PER_ADDRESS then
      wait_ns = Clock.seconds(1)
    end
    if wait_ns > 0 then return Attempts.too_many(wait_ns, "too many logins; try again later") end
    spend()
    -- RFC 9207: a provider that names itself must name the issuer asked.
    local iss = Url.query_first(query, "iss")
    if (iss == nil and p.iss_in_answer == true) or (iss ~= nil and iss ~= p.issuer) then
      return Response.problem(400, "the answer is not from the issuer")
    end
    by_address:failed(address)
    trading[address] = (trading[address] or 0) + 1
    -- Decrement the in-flight count even if the exchange raises.
    local called, granted, refusal = pcall(exchange, req, p, entry, assert(code))
    local left = (trading[address] or 1) - 1
    if left > 0 then trading[address] = left else trading[address] = nil end
    if not called then error(granted, 0) end
    if granted == nil then
      failed_by_address:failed(address)
      everyone:failed("")
      return assert(refusal)
    end
    session:regenerate()
    Login.forget(session)
    -- Kept only for provider logout, and never stored in a cookie.
    local held: mut {string: Json.Value} = { claims = granted.claims, at = now() }
    if provider_logout ~= nil and p.end_session_endpoint ~= nil and session:on_server() and
        #granted.id_token <= MAX_HINT then
      held["id_token"], held["client"] = granted.id_token, opts.client_id
    end
    session:set(KEPT, held)
    return Response.redirect(Response.safe_next(Json.string_of(entry["next"]), "/"))
  end

  local function logout(req: Types.Request): Types.Response
    if req.method ~= "POST" then
      local res = Response.problem(405, "log out with a POST")
      Response.add_header(res, "Allow", "POST")
      return res
    end
    local session = Session.of(req)
    local hint = if session:on_server() then hint_of(session:get(KEPT), opts.issuer, opts.client_id) else nil end
    session:invalidate()
    if provider_logout == nil then return Response.redirect(after_logout) end
    local p, why = discovered()
    if p == nil then
      -- The app's session is over; the provider's is the provider's to end.
      local sink = req.app.spec.sink
      if sink ~= nil then sink:line("oidc: logout: " .. why) end
      return Response.redirect(after_logout)
    end
    local ending = p.end_session_endpoint
    if ending ~= nil then
      local params: mut {Url.Pair} = {
        { name = "client_id", value = opts.client_id },
        { name = "post_logout_redirect_uri", value = provider_logout },
      }
      if hint ~= nil then params[#params + 1] = { name = "id_token_hint", value = hint } end
      return Response.redirect_external(Url.with_query(ending, Url.encode_query(params)))
    end
    return Response.redirect(after_logout)
  end
  -- The middleware handles logout before any CSRF middleware inside it.
  local guarded_logout = Csrf.middleware{ token = false, strict_same_site = true }(logout)

  return function(inner: Types.Handler): Types.Handler
    return function(req: Types.Request): Types.Response
      req:set(Login.PATH, login_path)
      local outcome = req.outcome
      local routed = outcome == nil or (outcome.kind ~= "bad_host" and outcome.kind ~= "bad_path" and
        outcome.kind ~= "redirect")
      if routed then
        local path = req.path
        -- GET only: a HEAD request would spend a state or code just like GET.
        if path == callback_path and req.method == "GET" then return callback(req) end
        if path == login_path and req.method == "GET" then return login(req) end
        if path == logout_path then return guarded_logout(req) end
      end
      local session = req:get(Session.KEY)
      if session ~= nil then
        local identity = kept_identity(session:get(KEPT))
        if identity ~= nil and identity.issuer == opts.issuer then
          if max_age == nil or now() - identity.logged_in_at < max_age then
            req:set(IDENTITY, identity)
          end
        end
      end
      return inner(req)
    end
  end
end

return Oidc
