--- The client side of MCP authorization (revision 2026-07-28): how
--- [`McpClient.http`] signs in to a server that is an OAuth 2.1
--- resource server, as [`McpClient.HttpOptions.oauth`] asks.
---
--- A 401 from the server starts a sign-in:
---
--- 1. The server's protected resource metadata (RFC 9728), from the
---    `resource_metadata` its challenge names, or its well-known URL.
---    Its `resource` must be the endpoint's URL, as the client uses it,
---    or the endpoint's origin where the metadata is at the origin's
---    own well-known URL.
--- 2. The metadata of its first authorization server (RFC 8414, or
---    OpenID Connect discovery), whose `issuer` must be the one named,
---    and which must take PKCE's S256: a server that does not say so is
---    refused.
--- 3. An authorization code, with PKCE and a `state`, at a redirect
---    to a listener of this client on 127.0.0.1: [`Options.open`] shows
---    the person the authorization URL. The redirect's `state` must be
---    the one sent, and its `iss` (RFC 9207) the issuer's.
--- 4. Tokens for that code, asked for with that `resource`, exactly as
---    the metadata names it (RFC 8707), so they are good at this server
---    and no other.
---
--- A 401 that says the token is refused (`invalid_token`) refreshes it
--- first, where there is a refresh token; a refresh that fails drops
--- the refresh token, and signs in. A token the refresh gave that is
--- refused too signs in. A sign-in asks for the scopes its issuer
--- already granted with those the challenge names, so a 403 of
--- `insufficient_scope` steps up. A request is sent again once after a refresh, once after a
--- 401's sign-in and once after a 403's, so a server that takes no
--- token ends it.
--- Requests of a session in flight at once sign in once: the others
--- wait for that sign-in, and use what it got.
---
--- The client has a `client_id` already: one the authorization server
--- registered, with a `client_secret` where it gave one, or the https URL
--- of a client ID metadata document. It neither registers itself (dynamic
--- client registration, which the specification deprecates) nor serves the
--- document, and a server that does not say it takes such a document is
--- refused where the ID is a URL. The redirect URI is
--- `http://127.0.0.1:<port>/callback`, on a port the kernel chooses, so
--- the authorization server must take any port for a loopback redirect,
--- as RFC 8252 says. The authorization server used is
--- [`McpOAuth.Options.issuer`], which the metadata must then name, or the
--- first the metadata names.
---
--- Security: every URL of the flow must be https, or http to a loopback
--- address; one on this machine (a loopback or unspecified address,
--- `localhost` or a name under it) only where the endpoint is on it too.
--- For an endpoint elsewhere, each request goes to a public address or
--- fails, as [`Http.Options.public_only`] says: the server chooses the
--- URLs, and may name a host that resolves into this machine's network. The
--- endpoint's own host may be at any address and port, and so may those of
--- [`McpOAuth.Options.private_hosts`]: list the authorization server there
--- where it is on a private network, or reached through a proxy that the
--- environment names. The authorization URL is the browser's to open, and
--- is not looked up.
--- The access token is sent only to the endpoint, and the refresh token
--- only to the token endpoint of the issuer that gave it; a client secret
--- goes only to that of the issuer the options name, as an endpoint may name
--- any. No redirect is followed. The listener for the redirect responds to a request at another
--- path, or one with another `state` (a page that guesses the port), and
--- keeps waiting; each connection has 5 seconds to send its request.
--- [`McpOAuth.Options.store`] keeps tokens between runs: what it writes is a
--- secret, to keep where only this user reads it.
--- @public

local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Ip = require("internal.cosmic.ip")
local Json = require("cosmic.json")
local Message = require("cosmic.http.message")
local Net = require("cosmic.net")
local Oauth = require("cosmic.oauth")
local Poll = require("cosmic.poll")
local Url = require("cosmic.url")
local process = require("internal.cosmic.process")
local Waits = require("internal.cosmic.waits")
local wire = require("cosmic.mcp.wire")

local record McpOAuth
  --- What a sign-in got for one endpoint.
  record Tokens
    --- The access token, sent as `Authorization: Bearer`.
    access_token: string
    --- The refresh token, where the authorization server gave one.
    refresh_token?: string
    --- When the access token expires, in seconds since the epoch; nil
    --- where the authorization server did not say.
    expires?: integer
    --- The scopes granted: what the server said, or what was asked for.
    scopes: {string}
    --- The authorization server that issued them.
    issuer: string
    --- The `resource` they were asked for, as the server's metadata
    --- names it; nil for the endpoint's URL.
    resource?: string
    --- Its token endpoint, where `refresh_token` goes.
    token_endpoint: string
    --- Whether that takes a client secret in the form alone, not as Basic
    --- credentials; nil for no.
    secret_in_form?: boolean
  end

  --- Where a client keeps tokens between runs.
  record Store
    --- The tokens kept for the endpoint `resource`, or nil. Tokens whose
    --- `resource` is neither the endpoint nor its origin are not used.
    load: function(resource: string): Tokens?
    --- Keeps `tokens` for the endpoint `resource`, in place of any.
    save: function(resource: string, tokens: Tokens)
  end

  --- How a client signs in ([`McpClient.HttpOptions.oauth`]).
  record Options
    --- The client's ID at the authorization server: one registered
    --- there, or the https URL of its client ID metadata document.
    client_id: string
    --- The secret that authorization server gave with the ID, sent to its
    --- token endpoint as Basic credentials, or in the form where it says it
    --- takes only that; nil for a public client. It needs `issuer`.
    client_secret?: string
    --- The authorization server to sign in at, by its issuer URL: an
    --- endpoint whose metadata does not name it is refused. Nil takes the
    --- first the metadata names.
    issuer?: string
    --- Shows the person `url`, where they sign in and consent: print
    --- it, or open it in a browser. It returns once shown, before the
    --- person is done; the redirect comes to the client.
    open: function(url: string): (true) | (nil, Failure)
    --- The scopes to ask for where neither the challenge nor the
    --- server's metadata names any.
    scopes?: {string}
    --- Keeps tokens between runs; nil keeps them only in this session.
    store?: Store
    --- The hosts besides the endpoint's own that the flow's requests may
    --- reach at any address, each a name or an address with no port: an
    --- authorization server on a private network. An endpoint on this
    --- machine needs none.
    private_hosts?: {string}
    --- How long each request of the flow may take (30 s).
    timeout_ns?: integer
    --- How long to wait for the person to sign in (5 minutes).
    wait_ns?: integer
  end

  --- What [`McpOAuth.new`] makes: the sign-in state of one endpoint.
  record Auth
    --- The `Authorization` header to send, or nil before a sign-in.
    authorization: function(): string?
    --- After a response of `status` (401 or 403) with the challenge
    --- `header`: refreshes (where `may_refresh`), signs in or steps up,
    --- for the request to be sent again; how, or why it cannot be.
    challenged: function(status: integer, header?: string, may_refresh?: boolean): (Remedy) | (nil, Failure)
  end

  --- How a refusal was met: the token refreshed, or a sign-in (this
  --- request's or another's it waited for).
  enum Remedy
    "refreshed"
    "signed_in"
  end
end

local TIMEOUT_NS <const> = Clock.seconds(30)
local WAIT_NS <const> = Clock.minutes(5)
local CALLBACK <const> = "/callback"

local clip <const> = Oauth.clip

--- Whether `host` says that it is this machine: a loopback address, `localhost` or a name under it, or an
--- unspecified address (`0.0.0.0`, `::`).
local function on_this_machine(host: string): boolean
  return Url.loopback(host, true) or Ip.unspecified(host)
end

--- Where the flow's requests may go, and for how long.
local record Reach
  --- Whether the endpoint is on this machine, and what it names may be too.
  local_ok: boolean
  --- For an endpoint elsewhere, the hosts that need not be at a public address.
  private_hosts: {string}
  timeout_ns: integer
end

--- What sends a request of the flow: [`Http.request`], to a public address or a host `reach` lists.
local function sender(reach: Reach): Oauth.Request
  if reach.local_ok then return Http.request end
  return function(method: string, url: string, opts: Http.RequestOptions): (Http.Reply) | (nil, Failure)
    return Http.request(method, url, { ...opts, public_only = true, private_hosts = reach.private_hosts })
  end
end

--- Where the flow's requests may go, and for how long.
local record Reach
  --- Whether the endpoint is on this machine, and what it names may be too.
  local_ok: boolean
  --- For an endpoint elsewhere, the hosts that need not be at a public address.
  private_hosts: {string}
  timeout_ns: integer
end

--- What sends a request of the flow: [`Http.request`], to a public address or a host `reach` lists.
local function sender(reach: Reach): Oauth.Request
  if reach.local_ok then return Http.request end
  return function(method: string, url: string, opts: Http.RequestOptions): (Http.Reply) | (nil, Failure)
    return Http.request(method, url, { ...opts, public_only = true, private_hosts = reach.private_hosts })
  end
end

--- `text`'s parts where it is a URL the flow may use: https, or http to a loopback address; no number that is no
--- address in full, as a browser would read it as one; on this machine only where `local_ok` (the endpoint is too);
--- no user, no fragment.
local function secure(text: string, what: string, local_ok: boolean): (Url.Parts) | (nil, Failure)
  local parts, why = Url.parse(text)
  if parts == nil then return nil, Failure.new("mcp: oauth: " .. what .. ": " .. why.message) end
  if not Url.secure(parts) then
    return nil, Failure.new("mcp: oauth: " .. what .. " " .. clip(text, 200) .. " is not https")
  end
  if Ip.partial(parts.host) then
    return nil, Failure.new("mcp: oauth: " .. what .. " " .. clip(text, 200) ..
        " has a host that is no name, and no address in full, as 127.0.0.1")
  end
  if on_this_machine(parts.host) and not local_ok then
    return nil, Failure.new("mcp: oauth: " .. what .. " " .. clip(text, 200) ..
        " is on this machine, and the endpoint is not")
  end
  if parts.userinfo ~= nil or parts.fragment ~= nil then
    return nil, Failure.new("mcp: oauth: " .. what .. " " .. clip(text, 200) .. " has a user or a fragment")
  end
  return parts
end

--- The metadata document at `url`. Its `object` is nil where there is none: a 4xx, as many servers respond 401 or 403 for a
--- path they do not serve, and the next URL is to be tried.
local function fetch(url: string, reach: Reach, what: string): (Oauth.Document) | (nil, Failure)
  local got, why = Oauth.document(url, { timeout_ns = reach.timeout_ns, request = sender(reach) })
  if got == nil then return nil, Failure.within(why, "mcp: oauth: " .. what) end
  if got.object == nil and got.status // 100 ~= 4 then
    return nil, Failure.new("mcp: oauth: " .. what .. ": HTTP " .. tostring(got.status) .. " from " .. url)
  end
  return got
end

--- The strings of `v`, a JSON array; nil where it is none or holds another value.
local function strings_of(v?: Json.Value): {string}?
  local array = Json.array_of(v)
  if array == nil then return nil end
  local out: mut {string} = {}
  for _, each in ipairs(array) do
    if not each is string then return nil end
    out[#out + 1] = each
  end
  return out
end

--- What the flow needs of a server's protected resource metadata.
local record Resource
  resource: string
  authorization_servers: {string}
  scopes?: {string}
end

--- Whether the protected resource `resource` holds the endpoint `url`: it is `url`, or, where `root`, `url`'s
--- origin, with or without a trailing `/`, as metadata at the origin's own well-known URL names it.
local function holds(resource: string, url: string, root: boolean): boolean
  if resource == url then return true end
  if not root then return false end
  local parts, _ = Url.parse(url)
  if parts == nil then return false end
  local origin = Url.origin(parts.scheme, parts.host, parts.port)
  return resource == origin or resource == origin .. "/"
end

--- The protected resource metadata of the endpoint `url`: at `named`, or at its well-known URLs.
local function resource_of(url: string, named: string?, reach: Reach):
    (Resource) | (nil, Failure)
  local parts, why = secure(url, "the endpoint", reach.local_ok)
  if parts == nil then return nil, why end
  local origin = Url.origin(parts.scheme, parts.host, parts.port)
  local at_root = origin .. "/.well-known/oauth-protected-resource"
  local tries: mut {string} = {}
  if named ~= nil then
    local at, bad = secure(named, "resource_metadata", reach.local_ok)
    if at == nil then return nil, bad end
    tries[1] = named
  else
    local path = if parts.path == "/" then "" else parts.path end
    if path ~= "" then
      tries[#tries + 1] = origin .. "/.well-known/oauth-protected-resource" .. path
    end
    tries[#tries + 1] = at_root
  end
  for _, each in ipairs(tries) do
    local fetched, fwhy = fetch(each, reach, "protected resource metadata")
    if fetched == nil then return nil, fwhy end
    local doc = fetched.object
    if doc ~= nil then
      local resource = doc["resource"]
      if not (resource is string and holds(resource, url, each == at_root)) then
        return nil, Failure.new("mcp: oauth: the protected resource metadata at " .. each .. " is for " ..
            clip(tostring(resource), 200) .. ", not " .. Json.quote(url))
      end
      local servers = strings_of(doc["authorization_servers"])
      if servers == nil or #servers < 1 then
        return nil, Failure.new("mcp: oauth: the protected resource metadata at " .. each .. " names no authorization server")
      end
      return { resource = resource, authorization_servers = servers, scopes = strings_of(doc["scopes_supported"]) }
    end
  end
  return nil, Failure.new("mcp: oauth: no protected resource metadata for " .. url)
end

--- What the flow needs of an authorization server's metadata.
local record Issuer
  issuer: string
  authorization_endpoint: string
  token_endpoint: string
  --- Whether the redirect carries `iss`, which must then be there.
  iss_required: boolean
  --- Whether its token endpoint takes a client secret in the form alone.
  secret_in_form: boolean
end

--- Whether `list` holds `value`.
local function holds_text(list: {string}, value: string): boolean
  for _, each in ipairs(list) do
    if each == value then return true end
  end
  return false
end

--- Whether the token endpoint of the metadata `doc` takes the client secret in the form alone, or why it takes none: RFC
--- 8414 has a server that lists no methods take Basic credentials.
local function in_form(doc: {string: Json.Value}, issuer: string): (boolean) | (nil, Failure)
  local methods = strings_of(doc["token_endpoint_auth_methods_supported"])
  if methods == nil or holds_text(methods, "client_secret_basic") then return false end
  if holds_text(methods, "client_secret_post") then return true end
  return nil, Failure.new("mcp: oauth: the authorization server " .. issuer ..
      " takes no client secret: leave client_secret out of the oauth options, or register a client there that has one")
end

--- The metadata of the authorization server `issuer`, its URLs tried in the order the spec gives, for the client `opts`
--- names.
local function issuer_of(issuer: string, opts: McpOAuth.Options, reach: Reach): (Issuer) | (nil, Failure)
  local parts, why = secure(issuer, "the issuer", reach.local_ok)
  if parts == nil then return nil, why end
  if parts.query ~= nil then
    return nil, Failure.new("mcp: oauth: the issuer " .. Json.quote(issuer) .. " has a query")
  end
  local origin = Url.origin(parts.scheme, parts.host, parts.port)
  local path = if parts.path == "/" then "" else parts.path end
  local tries: {string} = if path ~= "" then {
    origin .. "/.well-known/oauth-authorization-server" .. path,
    origin .. "/.well-known/openid-configuration" .. path,
    origin .. path .. "/.well-known/openid-configuration",
  } else {
    origin .. "/.well-known/oauth-authorization-server",
    origin .. "/.well-known/openid-configuration",
  } end
  for _, each in ipairs(tries) do
    local fetched, fwhy = fetch(each, reach, "authorization server metadata")
    if fetched == nil then return nil, fwhy end
    local doc = fetched.object
    if doc ~= nil then
      if doc["issuer"] ~= issuer then
        return nil, Failure.new("mcp: oauth: the metadata at " .. each .. " is for the issuer " ..
            clip(tostring(doc["issuer"]), 200) .. ", not " .. Json.quote(issuer))
      end
      local methods = strings_of(doc["code_challenge_methods_supported"]) or {}
      if not holds_text(methods, "S256") then
        return nil, Failure.new("mcp: oauth: the authorization server " .. issuer .. " does not say it takes PKCE's S256")
      end
      if opts.client_secret == nil and opts.client_id:find("^https://") ~= nil and
          doc["client_id_metadata_document_supported"] ~= true then
        return nil, Failure.new("mcp: oauth: the authorization server " .. issuer .. " does not say it takes a client ID " ..
            "metadata document (client_id_metadata_document_supported): register a client there, and give its ID as client_id")
      end
      local form = false
      if opts.client_secret ~= nil then
        local taken, mwhy = in_form(doc, issuer)
        if taken == nil then return nil, mwhy end
        form = taken
      end
      local authorize, token = doc["authorization_endpoint"], doc["token_endpoint"]
      if not authorize is string or not token is string then
        return nil, Failure.new("mcp: oauth: the authorization server " .. issuer .. " names no authorization or token endpoint")
      end
      local a, awhy = secure(authorize, "authorization_endpoint", reach.local_ok)
      if a == nil then return nil, awhy end
      local t, twhy = secure(token, "token_endpoint", reach.local_ok)
      if t == nil then return nil, twhy end
      return { issuer = issuer, authorization_endpoint = authorize, token_endpoint = token,
        iss_required = doc["authorization_response_iss_parameter_supported"] == true,
        secret_in_form = form }
    end
  end
  return nil, Failure.new("mcp: oauth: no authorization server metadata for " .. issuer)
end

--- Writes a plain-text reply of `status` with `text` on `conn`, and closes it.
local function reply(conn: Net.Conn, status: integer, text: string)
  local bytes = assert(Message.format_response({ status = status, body = text, headers = {
    ["Content-Type"] = "text/plain; charset=utf-8", ["Cache-Control"] = "no-store", Connection = "close" } }))
  local _, _ = conn:write(bytes)
  local _, _ = conn:close()
end

--- How long one connection to the listener may take to send its request.
local HEAD_NS <const> = Clock.seconds(5)

--- The request one connection `conn` sends, read within `HEAD_NS`; nil where it sends none in time.
local function request_of(conn: Net.Conn): Message.Request?
  local until_ns = Clock.monotonic_ns() + HEAD_NS
  local reader = Message.request_reader({ head_bytes = 16 * 1024, body_bytes = 1 })
  local read = reader:feed("")
  while read.status == "more" and Clock.monotonic_ns() < until_ns do
    local bytes, _ = conn:read(4096)
    if bytes == nil or bytes == false or bytes == "" then break end
    read = reader:feed(bytes)
  end
  return read.request
end

--- What [`callback`] waits for: the code of the redirect, or why there is none.
local record SignIn
  mut code?: string
  mut trouble?: Failure
end

--- Responds to the one request `conn` sends, and puts in `got` what it settles. A request at another path, or with
--- another state (a page that guesses the port), settles nothing; the redirect with this `state` does, its `iss`
--- checked against `server`. Whether it settled it.
local function receive(conn: Net.Conn, state: string, server: Issuer, got: SignIn): boolean
  local request = request_of(conn)
  local target = if request ~= nil then request.target else "" end
  local path, query_text = target:match("^([^?]*)%??(.*)$")
  local query: Url.Query? = nil
  if request ~= nil and request.method == "GET" and path == CALLBACK then
    local decoded, _ = Url.decode_query(query_text or "")
    query = decoded
  end
  if query == nil then
    reply(conn, 404, "Not found.\n")
    return false
  end
  if not Hash.equal(Url.query_first(query, "state") or "", state) then
    reply(conn, 400, "This is not the sign-in this program waits for.\n")
    return false
  end
  -- The first redirect settles it, before its response is written, which lets others run.
  if got.code ~= nil or got.trouble ~= nil then
    reply(conn, 400, "The sign-in has come back already.\n")
    return false
  end
  local iss = Url.query_first(query, "iss")
  if (iss == nil and server.iss_required) or (iss ~= nil and iss ~= server.issuer) then
    got.trouble = Failure.new("mcp: oauth: the redirect's iss is not " .. Json.quote(server.issuer))
    reply(conn, 400, "The sign-in came from another authorization server.\n")
    return true
  end
  local err = Url.query_first(query, "error")
  if err ~= nil then
    local said = Url.query_first(query, "error_description")
    got.trouble = Failure.new("mcp: oauth: the authorization server refused: " .. Oauth.refusal(err, said))
    reply(conn, 400, "The sign-in was refused.\n")
    return true
  end
  local code = Url.query_first(query, "code")
  if code == nil or code == "" then
    got.trouble = Failure.new("mcp: oauth: the redirect has no code")
    reply(conn, 400, "The sign-in came back with no code.\n")
    return true
  end
  got.code = code
  reply(conn, 200, "Signed in. You may close this window.\n")
  return true
end

--- The most connections to the listener read at once: a browser opens a few. One more ends the oldest.
local READ_MOST <const> = 32

--- How long a wait in a run of [`callback`]'s own goes on before it asks whether a [`Signal.guard`] caught a signal.
local SIGNAL_SLICE_NS <const> = Clock.ms(100)

--- The code of the redirect to `listener` that carries `state`, taken before `deadline_ns`. Each connection is read in
--- a task of its own, so that one a browser opens ahead and leaves silent holds no other back; where the caller is in
--- a run but cannot let other tasks go on (under a C call, in a coroutine of its own), one after another. Closes
--- `listener`.
local function callback(listener: Net.Listener, deadline_ns: integer, state: string, server: Issuer):
    (string) | (nil, Failure)
  local _closed <close> = listener
  local got: SignIn = {}
  -- No signal a guard caught ends a wait in a run, where it ends one that holds the thread.
  local own_run = assert(Waits.run)() == 0
  local in_turn = not own_run and not assert(Waits.parks)()
  local why: Failure? = nil
  Poll.within(function()
    local reading: mut {Poll.Task} = {}
    -- However the wait ends: a silent connection would hold the run for its 5 s. Not killed, which a task that is being
    -- killed cannot do.
    local _ended <close> = Defer.new(function()
      for _, task in ipairs(reading) do
        task:cancel()
      end
    end)
    while why == nil do
      local left = deadline_ns - Clock.monotonic_ns()
      if left <= 0 then
        why = Failure.timeout("mcp: oauth: no sign-in came back in time")
        break
      end
      if own_run and process.child_signal_caught() then
        why = Failure.cancelled("mcp: oauth: the sign-in was cancelled")
        break
      end
      -- A connection accepted takes the listener's limit for each of its reads.
      listener:set_timeout(math.min(left, HEAD_NS))
      local conn, refused = listener:accept(if own_run then math.min(left, SIGNAL_SLICE_NS) else left end)
      if conn == nil then
        if refused.kind == "cancelled" then
          why = Failure.cancelled("mcp: oauth: the sign-in was cancelled")
        elseif refused.kind ~= "timeout" then
          why = Failure.new("mcp: oauth: waiting for the sign-in: " .. tostring(refused))
        end
      elseif in_turn then
        local held <close> = conn
        if receive(held, state, server, got) then break end
      else
        local reader = Poll.spawn(function()
          local held <close> = conn
          -- Closing the listener ends the wait above.
          if receive(held, state, server, got) then local _, _ = listener:close() end
        end)
        reading[#reading + 1] = reader
        -- The reader takes what has come before another connection is accepted, so the one ended below has sent no
        -- whole request.
        local waited, _ = Clock.sleep(0)
        if not waited then why = Failure.cancelled("mcp: oauth: the sign-in was cancelled") end
        for i = #reading, 1, -1 do
          if Array.at(reading, i):has_ended() then table.remove(reading, i) end
        end
        if #reading > READ_MOST then table.remove(reading, 1)!:cancel() end
      end
    end
  end)
  if got.code ~= nil then return got.code! end
  return nil, got.trouble or why or Failure.new("mcp: oauth: the sign-in ended with no answer")
end

--- The scopes in `a` and then those in `b`, each once.
local function union(a: {string}, b: {string}): {string}
  local out: mut {string} = {}
  local seen: mut {string: boolean} = {}
  for _, list in ipairs({ a, b }) do
    for _, each in ipairs(list) do
      if seen[each] == nil then
        seen[each] = true
        out[#out + 1] = each
      end
    end
  end
  return out
end

--- The tokens a token endpoint's response `got` holds, asked for with `scopes`: a reply that gives no refresh token
--- keeps `refresh`.
local function tokens_of(got: Http.Reply, scopes: {string}, server: Issuer, resource?: string, refresh?: string):
    (McpOAuth.Tokens) | (nil, Failure)
  local made, why = Oauth.tokens(got)
  if made == nil then return nil, Failure.within(why, "mcp") end
  if made.token_type == nil then
    return nil, Failure.new("mcp: oauth: the token endpoint gave a token_type that is not Bearer")
  end
  local life = made.expires_in
  return { access_token = made.access_token, refresh_token = made.refresh_token or refresh,
    expires = if life ~= nil then Clock.now_ns() // 1000000000 + life else nil end, scopes = made.scopes or scopes,
    issuer = server.issuer, token_endpoint = server.token_endpoint,
    secret_in_form = if server.secret_in_form then true else nil end, resource = resource }
end

--- Posts the form `pairs_` to the token endpoint of `server`, as the client `opts` names.
local function token_request(server: Issuer, pairs_: {Url.Pair}, opts: McpOAuth.Options, reach: Reach):
    (Http.Reply) | (nil, Failure)
  local got, why = Oauth.post(server.token_endpoint, pairs_, { client_id = opts.client_id,
    client_secret = opts.client_secret, secret_in_form = server.secret_in_form, timeout_ns = reach.timeout_ns, request = sender(reach) })
  if got == nil then return nil, Failure.within(why, "mcp") end
  return got
end

--- Signs in at `server` for `resource` with `scopes`: the person consents, and the code is traded for tokens.
--- `endpoint` is the endpoint's URL: tokens whose `resource` is the endpoint itself keep none.
local function sign_in(opts: McpOAuth.Options, endpoint: string, resource: string, server: Issuer, scopes: {string},
                       reach: Reach): (McpOAuth.Tokens) | (nil, Failure)
  local pkce, vwhy = Oauth.pkce()
  if pkce == nil then return nil, Failure.within(vwhy, "mcp") end
  local state, swhy = Oauth.random(16)
  if state == nil then return nil, Failure.within(swhy, "mcp") end
  local listener, lwhy = Net.listen(Net.tcp("127.0.0.1", 0))
  if listener == nil then
    return nil, Failure.new("mcp: oauth: listening for the redirect: " .. lwhy.message)
  end
  local port = assert(listener.address.port)
  local redirect = "http://127.0.0.1:" .. tostring(port) .. CALLBACK
  local query: mut {Url.Pair} = {
    { name = "response_type", value = "code" },
    { name = "client_id", value = opts.client_id },
    { name = "redirect_uri", value = redirect },
    { name = "code_challenge", value = pkce.challenge },
    { name = "code_challenge_method", value = "S256" },
    { name = "state", value = state },
    { name = "resource", value = resource },
  }
  if #scopes > 0 then query[#query + 1] = { name = "scope", value = table.concat(scopes, " ") } end
  local sep = if server.authorization_endpoint:find("?", 1, true) ~= nil then "&" else "?" end
  local shown, owhy = opts.open(server.authorization_endpoint .. sep .. Url.encode_query(query))
  if not shown then
    local _, _ = listener:close()
    return nil, owhy
  end
  local code, cwhy = callback(listener, Clock.monotonic_ns() + (opts.wait_ns or WAIT_NS), state, server)
  if code == nil then return nil, cwhy end
  local got, twhy = token_request(server, {
    { name = "grant_type", value = "authorization_code" },
    { name = "code", value = code },
    { name = "redirect_uri", value = redirect },
    { name = "code_verifier", value = pkce.verifier },
    { name = "resource", value = resource },
  }, opts, reach)
  if got == nil then return nil, twhy end
  return tokens_of(got, scopes, server, if resource ~= endpoint then resource else nil end)
end

--- The sign-in state of the endpoint `resource` (its URL, as the client uses it), signing in as `opts` says.
function McpOAuth.new(resource: string, opts: McpOAuth.Options): McpOAuth.Auth
  if opts.client_id == "" then
    error("mcp: oauth: opts.client_id is empty: give the ID the authorization server registered, or the https URL of a " ..
        "client ID metadata document; this client does not register itself", 2)
  end
  if opts.client_secret ~= nil and opts.issuer == nil then
    error("mcp: oauth: opts.client_secret needs opts.issuer, the authorization server that gave it: the endpoint may name " ..
        "any, and the secret goes to that one alone", 2)
  end
  local endpoint, ewhy = Url.parse(resource)
  if endpoint == nil then error("mcp: oauth: " .. ewhy.message, 2) end
  -- http, and URLs on this machine, only for an endpoint on this machine.
  local local_ok = on_this_machine(endpoint.host)
  local usable, uwhy = secure(resource, "the endpoint", local_ok)
  if usable == nil then error(uwhy.message, 2) end
  local private_hosts: mut {string} = { endpoint.host }
  for _, host in ipairs(opts.private_hosts or {}) do
    -- A colon is an IPv6 address's, or is before a port.
    if not host:find("^[^/%s]+$") or (host:find(":", 1, true) ~= nil and Ip.address(host:match("^%[(.*)%]$") or host) == nil) then
      error("mcp: oauth: opts.private_hosts holds " .. Json.quote(host) .. ", which is no name or address alone, with no port", 2)
    end
    private_hosts[#private_hosts + 1] = host
  end
  local reach: Reach = { local_ok = local_ok, private_hosts = private_hosts, timeout_ns = opts.timeout_ns or TIMEOUT_NS }
  local store = opts.store
  local tokens: McpOAuth.Tokens? = if store ~= nil then store.load(resource) else nil end
  -- Stored tokens for another resource are neither sent nor refreshed: this endpoint could replay them there.
  local stored = tokens
  if stored ~= nil and stored.resource ~= nil and not holds(stored.resource!, resource, true) then
    tokens = nil
  end
  -- A sign-in or refresh, which the requests that come during it wait out.
  local flight = Poll.flight("mcp: oauth: a sign-in is under way")
  -- Whether the one under way is a refresh alone, which signs no one in where it fails.
  local renewing = false
  -- How the last sign-in or refresh went, for the requests that waited on it.
  local last: McpOAuth.Remedy? = nil

  local function keep(got: McpOAuth.Tokens)
    tokens = got
    if store ~= nil then store.save(resource, got) end
  end

  --- Refreshes the tokens: false where there is no refresh token or the server refused it.
  local function refreshed(): boolean
    local held = tokens
    if held == nil then return false end
    local refresh = held.refresh_token
    if refresh == nil then return false end
    -- What the store gave is checked as discovery would have: the refresh token goes nowhere else.
    if opts.issuer ~= nil and held.issuer ~= opts.issuer then return false end
    local at, _ = secure(held.token_endpoint, "token_endpoint", local_ok)
    if at == nil then return false end
    local server: Issuer = { issuer = held.issuer, token_endpoint = held.token_endpoint, authorization_endpoint = "",
      iss_required = false, secret_in_form = held.secret_in_form == true }
    local got: Http.Reply? = nil
    local function ask()
      local body, _ = token_request(server, {
        { name = "grant_type", value = "refresh_token" },
        { name = "refresh_token", value = refresh },
        { name = "resource", value = held.resource or resource },
      }, opts, reach)
      got = body
    end
    -- A request cancelled while it refreshes still takes the answer: the server may have spent the refresh token
    -- already, and the session's other requests need the new one. `timeout_ns` bounds the wait.
    if Poll.in_task() then Poll.shielded(ask) else ask() end
    local fresh: McpOAuth.Tokens? = nil
    local given = got
    if given ~= nil then
      local made, _ = tokens_of(given, held.scopes, server, held.resource, refresh)
      fresh = made
    end
    if fresh == nil then
      -- Not tried again on every request: the next challenge signs in.
      tokens = { access_token = held.access_token, refresh_token = nil, expires = held.expires, scopes = held.scopes,
        issuer = held.issuer, token_endpoint = held.token_endpoint, secret_in_form = held.secret_in_form,
        resource = held.resource }
      return false
    end
    keep(fresh)
    return true
  end

  local function answer(status: integer, header: string?, may_refresh: boolean): (McpOAuth.Remedy) | (nil, Failure)
    local said = if header ~= nil then wire.challenge(header) else nil end
    if said == nil then
      return nil, Failure.new("mcp: oauth: the server answered HTTP " .. tostring(status) .. " with no Bearer challenge")
    end
    if status == 401 and said.error == "invalid_token" and may_refresh and refreshed() then
      return "refreshed"
    end
    if status == 403 and said.error ~= "insufficient_scope" then
      return nil, Failure.new("mcp: oauth: the server refused the token (HTTP 403)")
    end
    local found, why = resource_of(resource, said.resource_metadata, reach)
    if found == nil then return nil, why end
    local issuer = opts.issuer or assert(found.authorization_servers[1])
    if not holds_text(found.authorization_servers, issuer) then
      return nil, Failure.new("mcp: oauth: the endpoint's metadata does not name the authorization server " ..
          Json.quote(issuer) .. " of the oauth options, but " .. clip(found.authorization_servers[1]!, 200))
    end
    local server, swhy = issuer_of(issuer, opts, reach)
    if server == nil then return nil, swhy end
    local none: {string} = {}
    local wanted = said.scope or found.scopes or opts.scopes or none
    -- With the scopes this issuer already granted, so a new token does not lose them.
    local held = tokens
    if held ~= nil and held.issuer == issuer then wanted = union(held.scopes, wanted) end
    local got, gwhy = sign_in(opts, resource, found.resource, server, wanted, reach)
    if got == nil then return nil, gwhy end
    keep(got)
    return "signed_in"
  end

  --- Runs `go` as the one sign-in or refresh under way, a refresh alone where `refresh` says so, and keeps what it
  --- returns in `last`. Where it raises (`open` or the store), or its task is killed, `last` is nil and the requests
  --- waiting are still woken.
  local function alone(refresh: boolean, go: function(): McpOAuth.Remedy?)
    local _ <close> = flight:begin()
    renewing, last = refresh, nil
    last = go()
  end

  local function authorization(): string?
    while true do
      local held = tokens
      if held == nil then return nil end
      local expires = held.expires
      if expires == nil or Clock.now_ns() // 1000000000 < expires - 30 then
        return "Bearer " .. held.access_token
      end
      -- One request alone spends the refresh token: a server that rotates it may revoke every token at its second use.
      -- Only where that request's task is killed, its answer lost, does the next one spend it again.
      local waited = flight:under_way()
      if waited then
        if not flight:wait_out() then return nil end
      else
        alone(true, function(): McpOAuth.Remedy?
          return if refreshed() then "refreshed" else nil end
        end)
      end
      -- A token that was just given is sent however soon it expires.
      if last ~= nil then return "Bearer " .. assert(tokens).access_token end
      -- Where the other's sign-in or refresh failed, this one tries what is left of the tokens itself.
      if not waited then return nil end
    end
  end

  local function challenged(status: integer, header?: string, may_refresh?: boolean): (McpOAuth.Remedy) | (nil, Failure)
    while flight:under_way() do
      -- Another request of the session signs in or refreshes now: wait for it, and send again with what it got.
      local refresh = renewing
      local ok, cut = flight:wait_out()
      if not ok then return nil, cut end
      -- What the other did: a refresh lets this request, too, sign in if the token it gave is refused. One that
      -- failed leaves the sign-in to this request, or to one of those that waited.
      if last ~= nil or not refresh then return last or "signed_in" end
    end
    local why = Failure.new("mcp: oauth: the sign-in failed")
    alone(false, function(): McpOAuth.Remedy?
      local got, failure = answer(status, header, may_refresh ~= false)
      if got == nil then why = failure end
      return got
    end)
    local got = last
    if got == nil then return nil, why end
    return got
  end

  return { authorization = authorization, challenged = challenged }
end

return McpOAuth
