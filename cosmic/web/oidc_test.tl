--- The OpenID Connect login of cosmic.web, against a stand-in provider:
--- a whole login, and each message of the provider or the browser that
--- must not log anyone in.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Jose = require("cosmic.jose")
local Json = require("cosmic.json")
local Key = require("cosmic.key")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Secret = require("cosmic.web.secret")
local Session = require("cosmic.web.session")
local SessionCookie = require("cosmic.web.session.cookie")
local Input = require("cosmic.web.input")
local SessionSqlite = require("cosmic.web.session.sqlite")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local Url = require("cosmic.url")
local Web = require("cosmic.web")
local await = require("internal.build.await_fixture").await

local ISSUER <const> = "https://id.example.com"
local CLIENT <const> = "my-app"
local REDIRECT <const> = "https://app.example.com/auth/callback"

--- A key a provider signs with, and the id it publishes it by.
local record Signer
  key: Key.Secret
  kid: string
end

--- A new P-256 key of the id `kid`.
local function signer_of(kid: string): Signer
  return { key = Key.generate("p256"), kid = kid }
end

--- A stand-in provider: what it was asked, and what its fetch ([`fetch_of`]) returns.
local record Provider
  --- The key its ID tokens are signed with now.
  mut signer: Signer
  --- The keys its `jwks_uri` publishes.
  mut published: {Signer}
  --- The claims of the next ID token, laid over the usual ones.
  mut claims: {string: Json.Value}
  --- The nonce the last authorization request asked for.
  mut nonce: string
  --- The PKCE challenge it asked for.
  mut challenge: string
  --- The last token request's form, by name, and its Authorization.
  mut form: {string: string}
  mut authorization?: string
  --- How many times each URL was fetched.
  fetched: mut {string: integer}
  --- The token endpoint's status (200).
  mut token_status: integer
  --- The issuer its discovery document names.
  mut discovered_issuer: string
  --- The scheme of the token endpoint its discovery document names.
  mut token_scheme: string
  mut authorize_fragment: string
  --- Whether it says it names itself in a response (RFC 9207).
  mut iss_supported: boolean
  --- Whether its discovery document, and its keys, cannot be reached.
  mut discovery_down: boolean
  mut keys_down: boolean
  --- The body its token endpoint answers 200 with, in place of a grant, where given.
  mut token_body?: string
  --- What its token endpoint waits on before it returns, where given.
  mut hold?: Poll.Notifier
  --- What its discovery document and its keys wait on, where given.
  mut discovery_hold?: Poll.Notifier
  mut keys_hold?: Poll.Notifier
  --- The time, in seconds since the epoch.
  mut now: integer
  --- The lines the app's sink took.
  lines: mut {string}
end

--- A client acting as a browser on an https page, which sends the Secure
--- session cookie back.
local function browser(app: Web.App): Web.TestClient
  local client = Web.test_client(app)
  client.scheme = "https"
  return client
end

local function provider_new(): Provider
  local signer = signer_of("k1")
  return {
    signer = signer, published = { signer }, claims = {}, nonce = "", challenge = "", form = {},
    fetched = {}, token_status = 200, discovered_issuer = ISSUER, token_scheme = "https", authorize_fragment = "", iss_supported = false,
    discovery_down = false, keys_down = false, now = 1700000000, lines = {},
  }
end

local function json_body(value: Json.Value): Http.Reply
  return { status = 200, body = assert(Json.encode(value)), headers = { ["content-type"] = "application/json" } }
end

--- The provider's fetch.
local function fetch_of(p: Provider): Web.OidcFetch
  return function(method: string, url: string, opts: Http.RequestOptions): (Http.Reply) | (nil, Failure)
    p.fetched[url] = (p.fetched[url] or 0) + 1
    -- A redirect would take the fetch to a URL no check has seen.
    if opts.follow ~= false then error("a fetch of " .. url .. " follows redirects") end
    -- A provider's reply is small: a fetch that takes Http.request's default would hold up to 16 MiB of it.
    if opts.max_bytes == nil or opts.max_bytes > 64 * 1024 then
      error("a fetch of " .. url .. " takes past 64 KiB")
    end
    if url == ISSUER .. "/.well-known/openid-configuration" then
      local held = p.discovery_hold
      if held ~= nil then
        -- A fetch whose request is cancelled fails so.
        local ok, why = held:wait()
        if not ok then return nil, why end
      end
      if p.discovery_down then return nil, Failure.timeout("timed out") end
      return json_body({
        issuer = p.discovered_issuer,
        authorization_endpoint = ISSUER .. "/authorize" .. p.authorize_fragment,
        token_endpoint = (ISSUER .. "/token"):gsub("^https", p.token_scheme),
        authorization_response_iss_parameter_supported = p.iss_supported,
        jwks_uri = ISSUER .. "/jwks",
        end_session_endpoint = ISSUER .. "/logout",
      })
    end
    if url == ISSUER .. "/jwks" then
      local held = p.keys_hold
      if held ~= nil then
        -- A fetch whose request is cancelled fails so.
        local ok, why = held:wait()
        if not ok then return nil, why end
      end
      if p.keys_down then return nil, Failure.timeout("timed out") end
      local jwks: mut {Json.Value} = {}
      for i, s in ipairs(p.published) do
        jwks[i] = Jose.jwk(s.key.public, s.kid)
      end
      return json_body({ keys = Json.array(jwks) })
    end
    if url == ISSUER .. "/token" and method == "POST" then
      local hold = p.hold
      if hold ~= nil then local _, _ = hold:wait() end
      local given = opts.body
      local form = assert(Url.decode_query(if given is string then given else "" end))
      local seen: mut {string: string} = {}
      for _, pair in ipairs(form.pairs) do
        seen[pair.name] = pair.value
      end
      p.form = seen
      p.authorization = (opts.headers or {})["Authorization"]
      if p.token_status ~= 200 then
        return { status = p.token_status, body = "{}", headers = {} }
      end
      local token_body = p.token_body
      if token_body ~= nil then return { status = 200, body = token_body, headers = {} } end
      local claims: mut {string: Json.Value} = {
        iss = ISSUER, sub = "user-1", aud = CLIENT, exp = p.now + 300, iat = p.now, nonce = p.nonce,
        email = "ada@example.com", email_verified = true, name = "Ada", groups = Json.array({ "admins" }),
      }
      for name, value in pairs(p.claims) do
        claims[name] = value
      end
      return json_body({ id_token = Jose.sign(p.signer.key, claims, { kid = p.signer.kid }), token_type = "Bearer", access_token = "a" })
    end
    return nil, Failure.new("no such URL: " .. url)
  end
end

--- The options of [`Web.oidc`] a test changes.
local record Extra
  client_id?: string
  client_secret?: string
  scopes?: {string}
  params?: {string: string}
  keep_claims?: {string}
  provider_logout?: string
  max_age_ns?: integer
  algs?: {Jose.Algorithm}
  store?: Session.Store
end

--- An app logging in at `p`, with the options `extra` names.
--- `/` says who is logged in; `/admin` needs a login.
local function app_of(p: Provider, extra?: Extra): Web.App
  local e: Extra = extra or {}
  local opts: Web.OidcOptions = {
    issuer = ISSUER, client_id = e.client_id or CLIENT, redirect_uri = REDIRECT,
    client_secret = e.client_secret, scopes = e.scopes, params = e.params, keep_claims = e.keep_claims,
    provider_logout = e.provider_logout, max_age_ns = e.max_age_ns, algs = e.algs,
    fetch = fetch_of(p), now = function(): integer return p.now end,
  }
  return Web.app{
    routes = {
      Web.get("/", function(req: Web.Request): Web.Response
        local who = Web.who(req).oidc
        if who == nil then return Web.text("nobody") end
        local groups = who.claims["groups"]
        local shown = if groups ~= nil then " " .. assert(Json.encode(groups)) else "" end
        return Web.text(who.subject .. " " .. (who.email or "") .. " " .. (who.name or "") .. shown)
      end),
      -- What a login with a passkey leaves in the session, beside the app's own.
      Web.post("/passkey", function(req: Web.Request): Web.Response
        local session = Session.of(req)
        session:set("_passkey", { user = "YQ", credential = "YQ", verified = true, at = p.now })
        session:set("theme", "kept")
        return Web.empty()
      end),
      Web.post("/bind", function(req: Web.Request): Web.Response
        Session.of(req):bind_subject("account-1")
        return Web.empty()
      end),
      Web.get("/passkey", function(req: Web.Request): Web.Response
        local session = Session.of(req)
        return Web.text(tostring(session:get("_passkey") ~= nil) .. " " .. (session:get_string("theme") or "-"))
      end),
      Web.post("/kept", function(req: Web.Request): Web.Response
        Session.of(req):set("_oidc", Input.json(req).value)
        return Web.empty()
      end),
      Web.get("/kept", function(req: Web.Request): Web.Response
        return Web.text(assert(Json.encode(Session.of(req):get("_oidc")!)))
      end),
      Web.get("/admin", function(_: Web.Request): Web.Response
        return Web.text("the switches")
      end, { middleware = { Web.require_login() } }),
    },
    middleware = {
      Session.middleware{ store = e.store or SessionCookie.store{ keys = { Secret.generate() } } },
      Web.oidc(opts),
    },
    sink = { line = function(_: Web.Sink, line: string) p.lines[#p.lines + 1] = line end },
  }
end

--- The query of the URL `location`.
local function query_of(location: string): Url.Query
  local parts = assert(Url.parse(location))
  return (assert(Url.decode_query(parts.query or "")))
end

--- Starts a login at `client`, notes what the provider was asked, and
--- returns the state.
local function start(client: Web.TestClient, p: Provider, next_path?: string): string
  local res = client:get("/auth/login" .. (if next_path ~= nil then "?next=" .. Url.escape(next_path) else "" end))
  assert(res.status == 302, res.status)
  local location = assert(res.redirect_location)
  assert(location:sub(1, #ISSUER + 10) == ISSUER .. "/authorize", location)
  local query = query_of(location)
  p.nonce = assert(Url.query_first(query, "nonce"))
  p.challenge = assert(Url.query_first(query, "code_challenge"))
  return assert(Url.query_first(query, "state"))
end

local function callback(client: Web.TestClient, state: string, code?: string): Web.TestResponse
  return client:get("/auth/callback", { query = { state = state, code = code or "the-code" } })
end

local function test_a_whole_login()
  local p = provider_new()
  local client = browser(app_of(p))
  assert(client:get("/"):text() == "nobody")
  local state = start(client, p, "/admin")
  local res = callback(client, state)
  assert(res.status == 303 and res.redirect_location == "/admin", res.status)
  assert(client:get("/"):text() == 'user-1 ada@example.com Ada')
  assert(client:get("/admin"):text() == "the switches")
  -- The token request proves the login with the verifier of its challenge.
  assert(p.form["grant_type"] == "authorization_code" and p.form["code"] == "the-code")
  assert(p.form["redirect_uri"] == REDIRECT and p.form["client_id"] == CLIENT)
  assert(Codec.base64url(Hash.sha256(assert(p.form["code_verifier"]))) == p.challenge)
  assert(p.authorization == nil)
end

local function test_the_authorization_request()
  local p = provider_new()
  local client = browser(app_of(p, {
    scopes = { "email" },
    params = { prompt = "select_account" },
  }))
  local query = query_of(assert(client:get("/auth/login").redirect_location))
  assert(Url.query_first(query, "response_type") == "code")
  assert(Url.query_first(query, "client_id") == CLIENT)
  assert(Url.query_first(query, "redirect_uri") == REDIRECT)
  assert(Url.query_first(query, "scope") == "openid email")
  assert(Url.query_first(query, "code_challenge_method") == "S256")
  assert(Url.query_first(query, "prompt") == "select_account")
  assert(#assert(Url.query_first(query, "state")) == 43 and #assert(Url.query_first(query, "nonce")) == 43)
end

local function test_a_confidential_client_authenticates_with_basic()
  local p = provider_new()
  local client = browser(app_of(p, {
    client_id = "id:x", client_secret = "s e+cret",
  }))
  p.claims = { aud = "id:x" }
  local res = callback(client, start(client, p))
  assert(res.status == 303, res.status)
  assert(p.authorization == "Basic " .. Codec.base64("id%3Ax:s+e%2Bcret"), p.authorization)
  assert(p.form["client_id"] == nil)
end

local function test_kept_claims()
  local p = provider_new()
  local client = browser(app_of(p, {
    keep_claims = { "groups" },
  }))
  callback(client, start(client, p))
  assert(client:get("/"):text() == 'user-1 ada@example.com Ada ["admins"]')
end

--- A callback with a state no login of this browser made is refused: it
--- is how a login planted from another browser, or a response replayed,
--- is told apart.
local function test_a_state_of_no_login_is_refused()
  local p = provider_new()
  local client = browser(app_of(p))
  local state = start(client, p)
  assert(callback(client, "forged").status == 400)
  local other = browser(app_of(p))
  assert(callback(other, state).status == 400)
  assert(callback(client, state).status == 303)
  -- A state is used once.
  assert(callback(client, state).status == 400)
end

local function test_a_login_under_way_lapses()
  local p = provider_new()
  local client = browser(app_of(p))
  local state = start(client, p)
  p.now = p.now + 600
  assert(callback(client, state).status == 400)
end

local function test_tabs_each_log_in()
  local p = provider_new()
  local client = browser(app_of(p))
  local first = start(client, p)
  local first_nonce = p.nonce
  start(client, p)
  p.nonce = first_nonce
  assert(callback(client, first).status == 303)
end

local function test_id_tokens_that_are_refused()
  local function refused(claims: {string: Json.Value}, says: string)
    local p = provider_new()
    local client = browser(app_of(p))
    local state = start(client, p)
    p.claims = claims
    local res = callback(client, state)
    assert(res.status == 401 and res.body:find(says, 1, true) ~= nil, res.body)
    assert(client:get("/"):text() == "nobody")
  end
  refused({ nonce = "another" }, "not of this login")
  refused({ aud = "another-app" }, "audience")
  refused({ iss = "https://evil.example.com" }, "issuer")
  refused({ exp = 1600000000 }, "expired")
  refused({ aud = Json.array({ CLIENT, "other" }) }, "another party")
  refused({ azp = "other" }, "another party")
end

local function test_a_token_from_a_key_the_provider_does_not_publish_is_refused()
  local p = provider_new()
  local client = browser(app_of(p))
  local state = start(client, p)
  p.signer = signer_of("k1")
  local res = callback(client, state)
  assert(res.status == 401 and res.body:find("the signature is not valid", 1, true) ~= nil, res.body)
end

--- A provider that rolls its key signs with one the app has not fetched:
--- the keys are fetched again, once, and the login goes on.
local function test_a_rolled_key_is_fetched()
  local p = provider_new()
  local client = browser(app_of(p))
  callback(client, start(client, p))
  assert(p.fetched[ISSUER .. "/jwks"] == 1)
  local rolled = signer_of("k2")
  p.signer, p.published = rolled, { rolled }
  p.now = p.now + 61
  local res = callback(client, start(client, p))
  assert(res.status == 303, res.body)
  assert(p.fetched[ISSUER .. "/jwks"] == 2)
  assert(p.fetched[ISSUER .. "/.well-known/openid-configuration"] == 1)
end

--- Tokens under a key nobody publishes fetch the keys at most once a
--- minute.
local function test_unknown_keys_fetch_at_most_once_a_minute()
  local p = provider_new()
  local client = browser(app_of(p))
  callback(client, start(client, p))
  p.signer = signer_of("nobody's")
  for _ = 1, 3 do
    assert(callback(client, start(client, p)).status == 401)
  end
  assert(p.fetched[ISSUER .. "/jwks"] == 1)
end

local function test_the_provider_refusing_the_login()
  local p = provider_new()
  local client = browser(app_of(p))
  local state = start(client, p)
  local res = client:get("/auth/callback", { query = { state = state, error = "access_denied" } })
  assert(res.status == 401 and res.body:find("access_denied", 1, true) ~= nil, res.body)
  local again = start(client, p)
  p.token_status = 400
  assert(callback(client, again).status == 401)
end

--- A 200 that grants no token is a refusal too: an error, no access_token, a token_type not Bearer, or no JSON.
local function test_a_reply_that_grants_no_token_is_refused()
  local p = provider_new()
  local client = browser(app_of(p))
  for _, body in ipairs({ '{"error":"invalid_grant"}', '{"id_token":"x","token_type":"Bearer"}',
      '{"id_token":"x","access_token":"a","token_type":"N_A"}', "not json" }) do
    p.token_body = body
    local res = callback(client, start(client, p))
    assert(res.status == 401, body .. ": " .. tostring(res.status))
  end
end

local function test_an_answer_from_another_issuer_is_refused()
  local p = provider_new()
  local client = browser(app_of(p))
  local state = start(client, p)
  local res = client:get("/auth/callback", { query = { state = state, code = "c", iss = "https://evil.example.com" } })
  assert(res.status == 400, res.status)
end

local function test_discovery_of_another_issuer_is_a_503()
  local p = provider_new()
  p.discovered_issuer = "https://evil.example.com"
  local client = browser(app_of(p))
  local res = client:get("/auth/login")
  assert(res.status == 503, res.status)
  assert(#p.lines == 1 and p.lines[1]:find("another issuer", 1, true) ~= nil)
end

--- A query added to a URL with a fragment would be part of the fragment, so a
--- provider with such an endpoint is refused at discovery.
local function test_discovery_of_an_endpoint_with_a_fragment_is_a_503()
  local p = provider_new()
  p.authorize_fragment = "#top"
  local client = browser(app_of(p))
  local res = client:get("/auth/login")
  assert(res.status == 503, res.status)
  assert(#p.lines == 1 and p.lines[1]:find("authorization_endpoint has a fragment", 1, true) ~= nil, p.lines[1])
end

local function test_next_is_a_local_path()
  local p = provider_new()
  local client = browser(app_of(p))
  local res = callback(client, start(client, p, "//evil.example.com/"))
  assert(res.redirect_location == "/", res.redirect_location)
end

local function test_require_login()
  local p = provider_new()
  local client = browser(app_of(p))
  local page = client:get("/admin?x=1", { headers = { Accept = "text/html" } })
  assert(page.status == 303 and page.redirect_location == "/auth/login?next=%2Fadmin%3Fx%3D1", page.redirect_location)
  assert(client:get("/admin", { headers = { Accept = "application/json" } }).status == 401)
end

local function test_logout()
  local p = provider_new()
  local client = browser(app_of(p))
  callback(client, start(client, p))
  assert(client:get("/auth/logout").status == 405)
  assert(client:get("/"):text() ~= "nobody")
  local res = client:request("POST", "/auth/logout")
  assert(res.status == 303 and res.redirect_location == "/", res.redirect_location)
  assert(client:get("/"):text() == "nobody")
end

local function test_logout_through_the_provider()
  local p = provider_new()
  local client = browser(app_of(p, {
    provider_logout = "https://app.example.com/",
  }))
  callback(client, start(client, p))
  local res = client:request("POST", "/auth/logout")
  local location = assert(res.redirect_location)
  assert(location:sub(1, #ISSUER + 7) == ISSUER .. "/logout", location)
  assert(Url.query_first(query_of(location), "post_logout_redirect_uri") == "https://app.example.com/")
end

local HOME <const> = "https://app.example.com/"

--- The `id_token_hint` of the logout of `client`.
local function hint_of(client: Web.TestClient): string?
  local location = assert(client:request("POST", "/auth/logout").redirect_location)
  return Url.query_first(query_of(location), "id_token_hint")
end

--- A logout at the provider names the login's ID token where the session is on the server.
local function test_logout_through_the_provider_names_the_id_token()
  local p = provider_new()
  local store = assert(SessionSqlite.store((assert(Sqlite.memory()))))
  local client = browser(app_of(p, { store = store, provider_logout = HOME }))
  assert(hint_of(client) == nil, "nobody is logged in")
  assert(callback(client, start(client, p)).status == 303)
  local hint = assert(hint_of(client))
  local _, dots = hint:gsub("%.", "")
  assert(dots == 2 and #hint > 100, hint)
  assert(hint_of(client) == nil, "logged out")
  p.claims = { groups = ("g"):rep(2048) }
  assert(callback(client, start(client, p)).status == 303)
  assert(hint_of(client) == nil, "too long for a header")
end

--- No ID token is kept in a cookie, though its store may revoke, nor where no logout at the provider would send it.
local function test_an_id_token_is_kept_only_for_a_logout_and_on_the_server()
  local cookie = SessionCookie.store{ keys = { Secret.generate() } }
  local revoking: Session.Store = { load = cookie.load, save = cookie.save, destroy = cookie.destroy, revocable = true }
  local extras: {Extra} = { { provider_logout = HOME }, { provider_logout = HOME, store = revoking },
    { store = assert(SessionSqlite.store((assert(Sqlite.memory())))) } }
  for _, extra in ipairs(extras) do
    local p = provider_new()
    local client = browser(app_of(p, extra))
    assert(callback(client, start(client, p)).status == 303)
    local kept = client:get("/kept"):text()
    assert(kept:find('"claims"', 1, true) ~= nil and kept:find("id_token", 1, true) == nil, kept)
  end
end

--- A login at another issuer or by another client, in a store that apps share, is not named to this one's provider.
local function test_a_logout_names_no_id_token_of_another_login()
  local p = provider_new()
  local store = assert(SessionSqlite.store((assert(Sqlite.memory()))))
  local client = browser(app_of(p, { store = store, provider_logout = HOME }))
  local function named(issuer: string, client_id: string): string?
    assert(client:post("/kept", { json = { claims = { iss = issuer, sub = "user-1" }, at = p.now, id_token = "a.b.c",
      client = client_id } }).status == 204)
    return hint_of(client)
  end
  assert(named(ISSUER, CLIENT) == "a.b.c")
  assert(named("https://other.example.com", CLIENT) == nil and named(ISSUER, "another") == nil)
  -- Nor one that something put in a cookie.
  client = browser(app_of(p, { provider_logout = HOME }))
  assert(named(ISSUER, CLIENT) == nil)
end

--- A provider given in the options has https endpoints, as a discovered one has.
local function test_a_given_provider_is_checked()
  -- Made with `plain` over http, and every other endpoint over https.
  local function made(plain: string, no_logout?: boolean): string
    local function at(name: string): string
      return (if name == plain then "http" else "https" end) .. "://id.example.com/" .. name
    end
    local ending: string? = at("end_session_endpoint")
    if no_logout == true then ending = nil end
    local ok, why = pcall(Web.oidc, { issuer = ISSUER, client_id = CLIENT, redirect_uri = REDIRECT, provider = {
      issuer = ISSUER, authorization_endpoint = at("authorization_endpoint"), token_endpoint = at("token_endpoint"),
      jwks_uri = at("jwks_uri"), end_session_endpoint = ending } })
    return if ok then "" else tostring(why) end
  end
  assert(made("") == "" and made("", true) == "")
  for _, name in ipairs({ "authorization_endpoint", "token_endpoint", "jwks_uri" }) do
    local why = made(name)
    assert(why:find("token_endpoint and jwks_uri must be https", 1, true) ~= nil, name .. ": " .. why)
  end
  local why = made("end_session_endpoint")
  assert(why:find("end_session_endpoint must be an https", 1, true) ~= nil, why)
  for _, endpoint in ipairs({ "authorization_endpoint#", "token_endpoint#x" }) do
    local function at(name: string): string
      return "https://id.example.com/" .. (if endpoint:find(name, 1, true) == 1 then endpoint else name end)
    end
    local ok, said = pcall(Web.oidc, { issuer = ISSUER, client_id = CLIENT, redirect_uri = REDIRECT, provider = {
      issuer = ISSUER, authorization_endpoint = at("authorization_endpoint"), token_endpoint = at("token_endpoint"),
      jwks_uri = at("jwks_uri") } })
    assert(not ok and tostring(said):find("must not have a fragment", 1, true) ~= nil, tostring(said))
  end
end

local function test_max_age()
  local p = provider_new()
  local client = browser(app_of(p, { max_age_ns = Clock.seconds(100) }))
  callback(client, start(client, p))
  assert(client:get("/"):text() ~= "nobody")
  p.now = p.now + 100
  assert(client:get("/"):text() == "nobody")
end

local function test_options_that_cannot_work_raise()
  local function raises(opts: Web.OidcOptions, says: string)
    Test.raises(function() Web.oidc(opts) end, says)
  end
  raises({ issuer = "http://id.example.com", client_id = CLIENT, redirect_uri = REDIRECT }, "issuer")
  raises({ issuer = ISSUER, client_id = CLIENT, redirect_uri = "http://app.example.com/cb" }, "redirect_uri")
  raises({ issuer = ISSUER, client_id = "", redirect_uri = REDIRECT }, "client_id")
  raises({ issuer = ISSUER, client_id = CLIENT, redirect_uri = REDIRECT, params = { state = "x" } }, "state")
  raises({ issuer = ISSUER, client_id = CLIENT, redirect_uri = REDIRECT, login_path = "//x" }, "login_path")
  raises({ issuer = ISSUER, client_id = CLIENT, redirect_uri = REDIRECT, max_age_ns = Clock.seconds(0) }, "max_age_ns")
  -- This program fetches the issuer, and a name such as localhost may resolve anywhere; a browser goes to the
  -- redirect, and it keeps localhost on this machine.
  raises({ issuer = "http://localhost:8080", client_id = CLIENT, redirect_uri = REDIRECT }, "issuer")
  -- The loopback may be served over http, as a test's provider is.
  local made = Web.oidc({ issuer = "http://127.0.0.1:8080", client_id = CLIENT, redirect_uri = "http://localhost:3000/cb" })
  assert(type(made) == "function")
end

--- A login gives the session a new id, so a session cookie planted
--- before it (fixation) does not carry the login.
local function test_a_login_regenerates_the_session()
  local p = provider_new()
  local store = assert(SessionSqlite.store((assert(Sqlite.memory()))))
  local app = app_of(p, { store = store })
  local client = browser(app)
  local state = start(client, p)
  local before = assert(client.jar["__Host-session"])
  assert(callback(client, state).status == 303)
  local after = assert(client.jar["__Host-session"])
  assert(after ~= before)
  assert(client:get("/"):text() == "user-1 ada@example.com Ada")
  local planted = browser(app)
  assert(planted:get("/", { cookies = { ["__Host-session"] = before } }):text() == "nobody")
end

--- Who a passkey logged in may be another person, so the login forgets
--- them; what else the session holds stays.
local function test_a_login_takes_the_place_of_a_passkey_s()
  local p = provider_new()
  local client = browser(app_of(p))
  assert(client:post("/passkey").status == 204)
  assert(client:get("/passkey"):text() == "true kept")
  assert(callback(client, start(client, p)).status == 303)
  assert(client:get("/"):text() == "user-1 ada@example.com Ada")
  assert(client:get("/passkey"):text() == "false kept")
end

--- The session is the provider's user's, and no longer the passkey's, whose login is gone; the app's own binding stays.
local function test_a_login_s_session_ends_by_the_provider_s_user()
  for _, case in ipairs({ { "YQ", "0" }, { "user-1", "1" }, { "account-1", "1" } }) do
    local user, ended = assert(case[1]), assert(case[2])
    local p = provider_new()
    local store = assert(SessionSqlite.store((assert(Sqlite.memory()))))
    local client = browser(app_of(p, { store = store }))
    assert(client:post("/passkey").status == 204)
    assert(client:post("/bind").status == 204)
    assert(callback(client, start(client, p)).status == 303)
    assert(tostring(assert(SessionSqlite.destroy_subject(store, user))) == ended, user)
    assert(client:get("/"):text() == (if ended == "1" then "nobody" else "user-1 ada@example.com Ada" end))
  end
end

local function test_a_fifth_login_drops_the_oldest()
  local p = provider_new()
  local client = browser(app_of(p))
  local first = start(client, p)
  p.now = p.now + 1
  local second = start(client, p)
  local second_nonce = p.nonce
  for _ = 1, 3 do
    p.now = p.now + 1
    start(client, p)
  end
  assert(callback(client, first).status == 400)
  p.nonce = second_nonce
  assert(callback(client, second).status == 303)
end

--- However long the pages that logins go back to, the session's cookie holds the newest: the oldest go for them.
local function test_logins_with_a_long_next_fit_the_cookie()
  for _, char in ipairs({ "a", '"' }) do
    -- 1023 bytes as JSON are past what a login keeps.
    local goes_to = if char == '"' then "/" else "/" .. char:rep(511) end
    local p = provider_new()
    local client = browser(app_of(p))
    local first, last = "", ""
    local page = "/" .. char:rep(511)
    for i = 1, 6 do
      last = start(client, p, page)
      if i == 1 then first = last end
      p.now = p.now + 1
    end
    assert(callback(client, first).status == 400)
    local res = callback(client, last)
    assert(res.status == 303 and Url.unescape(res.redirect_location or "") == goes_to, res.redirect_location)
  end
end

local function test_a_long_next_goes_home()
  local p = provider_new()
  local client = browser(app_of(p))
  local res = callback(client, start(client, p, "/" .. ("a"):rep(600)))
  assert(res.redirect_location == "/", res.redirect_location)
end

local function test_an_endpoint_that_is_not_https_is_refused()
  local p = provider_new()
  p.token_scheme = "http"
  local client = browser(app_of(p))
  assert(client:get("/auth/login").status == 503)
  assert(#p.lines == 1 and p.lines[1]:find("not https", 1, true) ~= nil, p.lines[1])
end

--- A provider that says it names itself must: a response without `iss`
--- may be another provider's (a mix-up).
local function test_iss_is_required_where_the_provider_sends_it()
  local p = provider_new()
  p.iss_supported = true
  local client = browser(app_of(p))
  local state = start(client, p)
  assert(callback(client, state).status == 400)
  local again = start(client, p)
  assert(client:get("/auth/callback", { query = { state = again, code = "c", iss = ISSUER } }).status == 303)
end

local function test_head_uses_no_state()
  local p = provider_new()
  local client = browser(app_of(p))
  local state = start(client, p)
  client:head("/auth/callback?state=" .. Url.escape(state) .. "&code=c")
  assert(p.fetched[ISSUER .. "/token"] == nil)
  assert(callback(client, state).status == 303)
end

local function test_logout_answers_405_with_allow()
  local p = provider_new()
  local client = browser(app_of(p))
  local res = client:get("/auth/logout")
  assert(res.status == 405 and res.headers["allow"] == "POST")
end

--- An app that has served no login yet still ends the provider's.
local function test_logout_through_the_provider_discovers_it()
  local p = provider_new()
  local client = browser(app_of(p, { provider_logout = "https://app.example.com/" }))
  local res = client:request("POST", "/auth/logout")
  local location = assert(res.redirect_location)
  assert(location:sub(1, #ISSUER + 7) == ISSUER .. "/logout", location)
end

local function test_algs_limits_the_id_token()
  local p = provider_new()
  local client = browser(app_of(p, { algs = { "RS256" } }))
  local res = callback(client, start(client, p))
  assert(res.status == 401 and res.body:find("not allowed", 1, true) ~= nil, res.body)
end

local DISCOVERY <const> = ISSUER .. "/.well-known/openid-configuration"
local TOKEN <const> = ISSUER .. "/token"

--- While the provider cannot be reached, logins do not each ask it
--- again: every one would wait on it.
local function test_a_failed_discovery_is_not_tried_again_at_once()
  local p = provider_new()
  p.discovery_down = true
  local client = browser(app_of(p))
  assert(client:get("/auth/login").status == 503)
  assert(client:get("/auth/login").status == 503)
  assert(p.fetched[DISCOVERY] == 1, p.fetched[DISCOVERY])
  p.discovery_down = false
  p.now = p.now + 10
  start(client, p)
  assert(p.fetched[DISCOVERY] == 2, p.fetched[DISCOVERY])
end

local function test_a_failed_fetch_of_the_keys_is_not_tried_again_at_once()
  local p = provider_new()
  p.keys_down = true
  local client = browser(app_of(p))
  assert(callback(client, start(client, p)).status == 503)
  assert(callback(client, start(client, p)).status == 503)
  assert(p.fetched[ISSUER .. "/jwks"] == 1, p.fetched[ISSUER .. "/jwks"])
  p.keys_down = false
  p.now = p.now + 10
  assert(callback(client, start(client, p)).status == 303)
  assert(p.fetched[ISSUER .. "/jwks"] == 2)
end

--- Waits until a fetch waits on `hold`.
local function wait_for(hold: Poll.Notifier)
  await("a fetch to wait on the provider", function(): boolean return hold:waiting() >= 1 end, nil, Clock.ms(1))
end

--- Runs `each` in `n` tasks while `hold` is held, once one of them waits on it, then lets it go; returns
--- what each returned.
local function held_while(n: integer, set_hold: function(Poll.Notifier?), each: function(i: integer): integer):
    {integer: integer}
  local got: mut {integer: integer} = {}
  Poll.run(function()
    local hold = Poll.notifier()
    set_hold(hold)
    local tasks: mut {Poll.Task} = {}
    for i = 1, n do
      tasks[#tasks + 1] = Poll.spawn(function() got[i] = each(i) end)
    end
    wait_for(hold)
    -- The others have run up to their wait on the one fetch.
    assert(Clock.sleep(5000000))
    set_hold(nil)
    hold:notify_all()
    for _, task in ipairs(tasks) do
      assert(task:join())
    end
  end)
  return got
end

--- Logins that come while the provider's document is being fetched wait for that fetch rather than each ask
--- again: a provider that hangs is asked once.
local function test_logins_share_a_discovery_under_way()
  local p = provider_new()
  local app = app_of(p)
  local statuses = held_while(5, function(hold: Poll.Notifier?) p.discovery_hold = hold end, function(_: integer): integer
    return browser(app):get("/auth/login").status
  end)
  for i = 1, 5 do
    assert(statuses[i] == 302, statuses[i])
  end
  assert(p.fetched[DISCOVERY] == 1, p.fetched[DISCOVERY])
end

--- A login answered in a coroutine of a task's own cannot wait for the fetch under way, and makes one of its own.
local function test_a_login_that_cannot_wait_fetches_for_itself()
  local p = provider_new()
  local app = app_of(p)
  Poll.run(function()
    local hold = Poll.notifier()
    p.discovery_hold = hold
    local first = Poll.spawn(function() assert(browser(app):get("/auth/login").status == 302) end)
    wait_for(hold)
    p.discovery_hold = nil
    coroutine.wrap(function() assert(browser(app):get("/auth/login").status == 302) end)()
    hold:notify_all()
    assert(first:join())
  end)
  assert(p.fetched[DISCOVERY] == 2, p.fetched[DISCOVERY])
end

--- So do callbacks that come while the keys are being fetched, and they share its failure as well.
local function test_callbacks_share_a_fetch_of_the_keys_under_way()
  local p = provider_new()
  local app = app_of(p)
  local browsers: mut {Web.TestClient} = {}
  local states: mut {string} = {}
  for _ = 1, 5 do
    local b = browser(app)
    browsers[#browsers + 1] = b
    local state = start(b, p)
    states[#states + 1] = state
  end
  p.keys_down = true
  local statuses = held_while(5, function(hold: Poll.Notifier?) p.keys_hold = hold end, function(i: integer): integer
    return callback(assert(browsers[i]), assert(states[i])).status
  end)
  for i = 1, 5 do
    assert(statuses[i] == 503, statuses[i])
  end
  assert(p.fetched[ISSUER .. "/jwks"] == 1, p.fetched[ISSUER .. "/jwks"])
end

--- Where the request that fetches is ended before the answer, one that waited on it fetches in its place.
local function test_a_wait_on_a_fetch_whose_request_ended_fetches_again()
  local p = provider_new()
  local app = app_of(p)
  local status = 0
  Poll.run(function()
    local hold = Poll.notifier()
    p.discovery_hold = hold
    local first = Poll.spawn(function() local _ = browser(app):get("/auth/login") end)
    wait_for(hold)
    local second = Poll.spawn(function() status = browser(app):get("/auth/login").status end)
    assert(Clock.sleep(5000000))
    assert(p.fetched[DISCOVERY] == 1, "the second waits on the first's fetch")
    first:kill()
    wait_for(hold)
    p.discovery_hold = nil
    hold:notify_all()
    assert(second:join())
  end)
  assert(status == 302, status)
  assert(p.fetched[DISCOVERY] == 2, p.fetched[DISCOVERY])
end

--- A login whose wait on the fetch is cancelled says nothing of the provider: where the fetch it waited on is cut
--- short too, the next login asks again at once, with no wait before trying again.
local function test_a_cancelled_wait_is_no_failure_of_the_provider()
  local p = provider_new()
  local app = app_of(p)
  Poll.run(function()
    local hold = Poll.notifier()
    p.discovery_hold = hold
    local first = Poll.spawn(function() local _ = browser(app):get("/auth/login") end)
    wait_for(hold)
    local second = Poll.spawn(function() local _ = browser(app):get("/auth/login") end)
    assert(Clock.sleep(5000000))
    second:cancel()
    local _, _ = second:join()
    first:kill()
    p.discovery_hold = nil
  end)
  assert(p.fetched[DISCOVERY] == 1, p.fetched[DISCOVERY])
  assert(browser(app):get("/auth/login").status == 302)
  assert(p.fetched[DISCOVERY] == 2, p.fetched[DISCOVERY])
end

--- A fetch cut short by its own request's cancel says nothing of the provider either: a login that waited on it
--- fetches in its place, at once.
local function test_a_cancelled_fetch_is_no_failure_of_the_provider()
  local p = provider_new()
  local app = app_of(p)
  local status = 0
  Poll.run(function()
    local hold = Poll.notifier()
    p.discovery_hold = hold
    local first = Poll.spawn(function() local _ = browser(app):get("/auth/login") end)
    wait_for(hold)
    local second = Poll.spawn(function() status = browser(app):get("/auth/login").status end)
    assert(Clock.sleep(5000000))
    first:cancel()
    local _, _ = first:join()
    wait_for(hold)
    p.discovery_hold = nil
    hold:notify_all()
    assert(second:join())
  end)
  assert(status == 302, status)
  assert(p.fetched[DISCOVERY] == 2, p.fetched[DISCOVERY])
end

--- A stranger mints a state with a login and trades it with a made-up
--- code: each pair of requests would be a request to the provider.
local function test_trades_of_a_code_are_limited()
  local p = provider_new()
  p.token_status = 400
  local app = app_of(p)
  local client = browser(app)
  assert(callback(client, "forged").status == 400)
  assert(p.fetched[TOKEN] == nil)
  for _ = 1, 10 do
    assert(callback(client, start(client, p), "x").status == 401)
  end
  local res = callback(client, start(client, p), "x")
  assert(res.status == 429 and res.headers["retry-after"] ~= nil, res.status)
  assert(p.fetched[TOKEN] == 10, p.fetched[TOKEN])
  -- Another address is not held back by this one.
  local other = browser(app)
  local away = Net.tcp("192.0.2.1", 50000)
  local location = assert(other:get("/auth/login", { peer = away }).redirect_location)
  local state = assert(Url.query_first(query_of(location), "state"))
  assert(other:get("/auth/callback", { query = { state = state, code = "x" }, peer = away }).status == 401)
  assert(p.fetched[TOKEN] == 11)
  p.now = p.now + 60
  assert(callback(client, start(client, p), "x").status == 401)
end

local function test_logins_from_one_address_are_not_limited()
  local p = provider_new()
  local client = browser(app_of(p))
  for _ = 1, 15 do
    assert(callback(client, start(client, p)).status == 303)
  end
end

--- A refused trade leaves the login under way, to come back to.
local function test_a_limited_trade_keeps_its_state()
  local p = provider_new()
  p.token_status = 400
  local client = browser(app_of(p))
  for _ = 1, 10 do
    assert(callback(client, start(client, p), "x").status == 401)
  end
  local state = start(client, p)
  assert(callback(client, state).status == 429)
  p.token_status = 200
  p.now = p.now + 60
  assert(callback(client, state).status == 303)
end

--- One address that logs in again and again is held back, the login
--- under way kept to come back to.
local function test_trades_from_one_address_are_limited()
  local p = provider_new()
  local client = browser(app_of(p))
  for _ = 1, 30 do
    assert(callback(client, start(client, p)).status == 303)
  end
  local state = start(client, p)
  assert(callback(client, state).status == 429)
  p.now = p.now + 60
  assert(callback(client, state).status == 303)
end

--- One host commonly holds a whole IPv6 /64: its addresses are one client, which cannot use up the limit of all.
local function test_trades_from_one_ipv6_network_are_limited_as_one()
  local p = provider_new()
  p.token_status = 400
  local app = app_of(p)
  local function trade(host: string): integer
    local client, peer = browser(app), Net.tcp(host, 50000)
    local location = assert(client:get("/auth/login", { peer = peer }).redirect_location)
    local state = assert(Url.query_first(query_of(location), "state"))
    return client:get("/auth/callback", { query = { state = state, code = "x" }, peer = peer }).status
  end
  for i = 1, 10 do
    assert(trade(("2001:db8:1:2::%x"):format(i)) == 401)
  end
  assert(trade("2001:db8:1:2:ffff::1") == 429)
  assert(trade("2001:db8:1:3::1") == 401, "another network is another client")
  assert(p.fetched[TOKEN] == 11, p.fetched[TOKEN])
end

--- Logins that succeed count for their address alone: many addresses
--- logging in leave the limit of all trades to the ones that fail.
local function test_logins_leave_the_limit_of_all_alone()
  local p = provider_new()
  local client = browser(app_of(p))
  local function trade(host: string): integer
    local peer = Net.tcp(host, 50000)
    local location = assert(client:get("/auth/login", { peer = peer }).redirect_location)
    local query = query_of(location)
    p.nonce = assert(Url.query_first(query, "nonce"))
    local state = assert(Url.query_first(query, "state"))
    return client:get("/auth/callback", { query = { state = state, code = "x" }, peer = peer }).status
  end
  for i = 1, 610 do
    assert(trade(("198.51.%d.%d"):format(i // 200, i % 200)) == 303)
  end
  p.token_status = 400
  assert(trade("203.0.113.1") == 401)
end

--- Trades from one address that all wait on the provider count while
--- they wait: the eleventh is refused, and the count falls once they end.
local function test_trades_under_way_from_one_address_are_limited()
  local p = provider_new()
  local app = app_of(p)
  local browsers: mut {Web.TestClient} = {}
  local states: mut {string} = {}
  for _ = 1, 11 do
    local b = browser(app)
    browsers[#browsers + 1] = b
    local state = start(b, p)
    states[#states + 1] = state
  end
  p.token_status = 400
  local statuses: mut {integer: integer} = {}
  Poll.run(function()
    local hold = Poll.notifier()
    p.hold = hold
    local tasks: mut {Poll.Task} = {}
    for i = 1, 10 do
      local b, state = assert(browsers[i]), assert(states[i])
      tasks[#tasks + 1] = Poll.spawn(function() statuses[i] = callback(b, state).status end)
    end
    while hold:waiting() < 10 do assert(Clock.sleep(1000000)) end
    statuses[11] = callback(assert(browsers[11]), assert(states[11])).status
    p.hold = nil
    hold:notify_all()
    for _, task in ipairs(tasks) do
      assert(task:join())
    end
  end)
  for i = 1, 10 do
    assert(statuses[i] == 401, statuses[i])
  end
  assert(statuses[11] == 429, statuses[11])
  assert(p.fetched[TOKEN] == 10, p.fetched[TOKEN])
  -- Once the ten failures age out, the refused login goes on: none is
  -- left counted as under way. The last login started was its, so the
  -- provider returns its nonce.
  p.now = p.now + 60
  p.token_status = 200
  assert(callback(assert(browsers[11]), assert(states[11])).status == 303)
end

local function test_trades_of_a_code_are_limited_in_all()
  local p = provider_new()
  p.token_status = 400
  local app = app_of(p)
  local client = browser(app)
  local function trade(host: string): integer
    local peer = Net.tcp(host, 50000)
    local location = assert(client:get("/auth/login", { peer = peer }).redirect_location)
    local state = assert(Url.query_first(query_of(location), "state"))
    return client:get("/auth/callback", { query = { state = state, code = "x" }, peer = peer }).status
  end
  for i = 1, 600 do
    assert(trade(("198.51.%d.%d"):format(i // 200, i % 200)) == 401)
  end
  assert(trade("203.0.113.1") == 429)
  assert(p.fetched[TOKEN] == 600, p.fetched[TOKEN])
end

--- Four images on another site's page would push a login under way out
--- of the session; a link followed from there still starts one.
local function test_a_login_is_not_started_by_another_site_s_subresource()
  local p = provider_new()
  local client = browser(app_of(p))
  local state = start(client, p)
  local nonce = p.nonce
  local function from(site: string, mode: string, dest: string): integer
    return client:get("/auth/login", { headers = {
      ["Sec-Fetch-Site"] = site, ["Sec-Fetch-Mode"] = mode, ["Sec-Fetch-Dest"] = dest,
    } }).status
  end
  for _ = 1, 4 do
    assert(from("cross-site", "no-cors", "image") == 403)
  end
  assert(from("cross-site", "navigate", "iframe") == 403)
  assert(from("same-site", "cors", "empty") == 403)
  assert(from("same-origin", "cors", "empty") == 302)
  p.nonce = nonce
  assert(callback(client, state).status == 303)
  assert(from("cross-site", "navigate", "document") == 302)
  assert(from("none", "navigate", "document") == 302)
end

local function test_logout_from_another_site_is_refused()
  local p = provider_new()
  local client = browser(app_of(p, { provider_logout = "https://app.example.com/" }))
  callback(client, start(client, p))
  local function logout(headers: {string: string}): Web.TestResponse
    return client:request("POST", "/auth/logout", { headers = headers })
  end
  assert(logout({ Origin = "https://evil.example.com" }).status == 403)
  assert(logout({ ["Sec-Fetch-Site"] = "cross-site" }).status == 403)
  assert(logout({ ["Sec-Fetch-Site"] = "same-site" }).status == 403)
  assert(logout({ Origin = "null" }).status == 403)
  assert(client:get("/"):text() ~= "nobody")
  assert(assert(p.lines[1]):find("csrf: refused POST /auth/logout", 1, true) ~= nil, p.lines[1])
  local res = logout({ ["Sec-Fetch-Site"] = "same-origin" })
  assert(res.status == 303 and assert(res.redirect_location):find(ISSUER .. "/logout", 1, true) == 1)
  assert(client:get("/"):text() == "nobody")
end

--- A browser sends its own origin with a POST of a form on the app's
--- page; a client that is no browser sends neither it nor Sec-Fetch.
local function test_logout_from_the_app_s_own_page()
  local p = provider_new()
  local client = browser(app_of(p))
  callback(client, start(client, p))
  local res = client:request("POST", "/auth/logout", { headers = {
    Origin = "http://testserver", ["Sec-Fetch-Site"] = "same-origin",
  } })
  assert(res.status == 303 and res.redirect_location == "/", res.status)
  assert(client:get("/"):text() == "nobody")
  callback(client, start(client, p))
  assert(client:request("POST", "/auth/logout").status == 303)
  assert(client:get("/"):text() == "nobody")
end

--- The provider's words come through the browser, which may send any
--- text: the response passes on the printable ASCII RFC 6749 allows, and
--- not much of it.
local function test_a_refusal_is_passed_on_as_printable_ascii()
  local p = provider_new()
  local client = browser(app_of(p))
  local state = start(client, p)
  local res = client:get("/auth/callback", { query = {
    state = state, error = "access_denied\n", error_description = "\u{e9}" .. ("x"):rep(300),
  } })
  assert(res.status == 401, res.body)
  local detail = assert(Json.decode_object(res.body))["detail"]
  assert(detail is string and detail:find("access_denied? (??xxx", 1, true) ~= nil, detail)
  assert(#detail < 260, #detail)
end
