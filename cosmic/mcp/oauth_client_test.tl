--- [`cosmic.mcp.oauth`] through [`McpClient.http`]: a client signs in to a resource server at a fake authorization
--- server on the worker's loopback, with PKCE and a redirect to its own listener; it refreshes a refused token, steps
--- up for a tool that needs more scopes, and refuses a redirect whose state is not its own.

local Client = require("cosmic.mcp.client")
local Clock = require("cosmic.clock")
local Testing = require("cosmic.clock.testing")
local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local HttpServer = require("cosmic.http.server")
local Jose = require("cosmic.jose")
local Json = require("cosmic.json")
local Key = require("cosmic.key")
local Mcp = require("cosmic.mcp")
local McpOAuth = require("cosmic.mcp.oauth")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Server = require("cosmic.mcp.server")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Url = require("cosmic.url")

Test.policy{ loopback = { "127.0.0.1" } }

local WAIT <const> = Clock.seconds(20)

local signer = Key.generate("p256")
local published = assert(Jose.key(Jose.jwk(signer.public, "k")))

local function instance(): Server.Instance
  return Server.new{ info = { name = "guarded", version = "1" }, tools = {
    {
      tool = { name = "read", inputSchema = Mcp.object_schema({}) },
      scopes = { "files:read" },
      call = function(_: {string: Json.Value}, call: Server.Call): (Mcp.ToolResult) | (nil, Failure)
        return Mcp.result({ "read for " .. assert(call.grant).subject })
      end,
    },
    {
      tool = { name = "write", inputSchema = Mcp.object_schema({}) },
      scopes = { "files:write" },
      call = function(_: {string: Json.Value}, _: Server.Call): (Mcp.ToolResult) | (nil, Failure)
        return Mcp.result({ "written" })
      end,
    },
  } }
end

--- A code the fake authorization server gave, and what it was given for.
local record Grant
  challenge: string
  scope: string
  redirect: string
  resource: string
end

--- What the fake authorization server saw.
local record Seen
  mut signins: integer
  mut refreshes: integer
  mut last_scope: string
  revoked: mut {string: boolean}
  --- Every access token issued, in order.
  issued: mut {string}
  --- Whether the metadata leaves out PKCE's S256.
  mut no_s256: boolean
  --- Whether a token a refresh gives is refused too.
  mut refuse_refreshed: boolean
  --- Fields the authorization server metadata says in place of its own.
  mut metadata?: {string: Json.Value}
  --- Whether the MCP endpoint refuses every request 403 with an error other than insufficient_scope.
  mut forbid?: boolean
  --- The status the authorization server metadata comes with in place of 200.
  mut metadata_status?: integer
  --- The `resource` of protected resource metadata served at the origin's well-known URL alone, in place of the
  --- endpoint's own; a challenge then names no metadata, and the client is to ask for tokens for this resource.
  mut root_resource?: string
  --- Whether the endpoint's own well-known URL serves the root metadata too.
  mut root_at_path?: boolean
  --- The path a 401 names as `resource_metadata` in root mode (none where nil); the root metadata is served there.
  mut named?: string
  --- The client secret the token endpoint asks for, and whether it takes it in the form alone.
  mut secret?: string
  mut secret_in_form?: boolean
  --- Whether the root metadata names no authorization server.
  mut no_servers?: boolean
end

local function json_reply(status: integer, value: {string: Json.Value}): HttpServer.Reply
  return { status = status, headers = { ["Content-Type"] = "application/json" }, body = assert(Json.encode(value)) }
end

--- A fake authorization server at `base` beside an MCP endpoint at `base .. "/mcp"`.
local function serving(base: string, seen: Seen): function(HttpServer.Request): HttpServer.Reply
  local resource = base .. "/mcp"
  local codes: mut {string: Grant} = {}
  local issued = 0
  local refresh_scopes: mut {string: string} = {}
  local from_refresh: mut {string: boolean} = {}
  local jwt = Server.jwt{ issuer = base, keys = { published } }
  local mcp = instance():handler{ oauth = { resource = resource, authorization_servers = { base }, scopes = { "files:read" },
    verify = function(token: string, aimed: string): (Server.Grant) | (nil, Failure)
      if seen.revoked[token] == true then return nil, Failure.new("revoked") end
      if seen.refuse_refreshed and from_refresh[token] == true then
        return nil, Failure.new("refused")
      end
      return jwt(token, aimed)
    end } }
  local function issue(scope: string, refreshing?: boolean): {string: Json.Value}
    local now = Clock.now_ns() // 1000000000
    issued = issued + 1
    -- A `jti` of its own, so a token issued again within the second is not the one refused.
    local token = Jose.sign(signer, { iss = base, sub = "ada", aud = resource, scope = scope, exp = now + 300, iat = now,
      jti = tostring(issued) }, { typ = "at+jwt", kid = "k" })
    local refresh = "refresh-" .. tostring(issued)
    refresh_scopes[refresh] = scope
    seen.issued[#seen.issued + 1] = token
    if refreshing == true then from_refresh[token] = true end
    return { access_token = token, token_type = "Bearer", expires_in = 300, refresh_token = refresh, scope = scope }
  end
  return function(req: HttpServer.Request): HttpServer.Reply
    if req.path == "/.well-known/oauth-authorization-server" then
      local status = seen.metadata_status
      if status ~= nil then return json_reply(status, { error = "down" }) end
      local doc: mut {string: Json.Value} = { issuer = base, authorization_endpoint = base .. "/authorize",
        token_endpoint = base .. "/token", authorization_response_iss_parameter_supported = true,
        code_challenge_methods_supported = Json.array(if seen.no_s256 then { "plain" } else { "S256" } end) }
      if seen.secret ~= nil then
        doc["token_endpoint_auth_methods_supported"] =
          Json.array({ if seen.secret_in_form == true then "client_secret_post" else "client_secret_basic" end })
      end
      for name, value in pairs(seen.metadata or {}) do
        doc[name] = value
      end
      return json_reply(200, doc)
    end
    local root = seen.root_resource
    local named_servers: {Json.Value} = if seen.no_servers == true then {} else { base } end
    local servers = Json.array(named_servers)
    if root ~= nil and req.path == "/.well-known/oauth-protected-resource" then
      return json_reply(200, { resource = root, authorization_servers = servers })
    end
    if root ~= nil and req.path == seen.named then
      return json_reply(200, { resource = root, authorization_servers = servers })
    end
    if root ~= nil and req.path == "/.well-known/oauth-protected-resource/mcp" then
      if seen.root_at_path == true then
        return json_reply(200, { resource = root, authorization_servers = servers })
      end
      return json_reply(404, { error = "none" })
    end
    if root ~= nil and req.path == "/mcp" then
      local reply = mcp(req)
      local headers = reply.headers
      local said = if headers ~= nil then headers["WWW-Authenticate"] else nil end
      if reply.status == 401 and said is string then
        local named = seen.named
        local bare = if named ~= nil then said:gsub('resource_metadata="[^"]*"', 'resource_metadata="' .. base .. named .. '"')
          else said:gsub('resource_metadata="[^"]*",?%s*', "") end
        return { status = 401, headers = { ["WWW-Authenticate"] = bare }, body = "" }
      end
      return reply
    end
    if req.path == "/mcp" and seen.forbid == true then
      return { status = 403, headers = { ["WWW-Authenticate"] = 'Bearer error="invalid_token"' }, body = "" }
    end
    if req.path == "/authorize" then
      local q = assert(Url.decode_query(req.query))
      assert(Url.query_first(q, "code_challenge_method") == "S256" and Url.query_first(q, "client_id") == "test-client")
      assert(Url.query_first(q, "resource") == (seen.root_resource or resource), "the client asks for this endpoint's tokens")
      local redirect = assert(Url.query_first(q, "redirect_uri"))
      assert(redirect:find("^http://127%.0%.0%.1:%d+/callback$") ~= nil, redirect)
      local code = "code-" .. tostring(seen.signins)
      seen.signins = seen.signins + 1
      seen.last_scope = Url.query_first(q, "scope") or ""
      codes[code] = { challenge = assert(Url.query_first(q, "code_challenge")), scope = seen.last_scope, redirect = redirect,
        resource = resource }
      local back = Url.encode_query({ { name = "code", value = code }, { name = "state", value = Url.query_first(q, "state") or "" },
        { name = "iss", value = base } })
      return { status = 302, headers = { Location = redirect .. "?" .. back } }
    end
    if req.path == "/token" then
      local body = assert(Stream.read_up_to(req.body, 65536))
      local form = assert(Url.decode_query(body))
      local kind = Url.query_first(form, "grant_type")
      local secret = seen.secret
      local basic = if secret ~= nil then "Basic " .. Codec.base64("test-client:" .. secret) else nil end
      if seen.secret_in_form == true then
        if Url.query_first(form, "client_secret") ~= secret or req.headers["authorization"] ~= nil then
          return json_reply(401, { error = "invalid_client" })
        end
      elseif req.headers["authorization"] ~= basic or Url.query_first(form, "client_secret") ~= nil then
        return json_reply(401, { error = "invalid_client" })
      end
      assert(Url.query_first(form, "resource") == (seen.root_resource or resource))
      if kind == "authorization_code" then
        local grant = codes[Url.query_first(form, "code") or ""]
        if grant == nil then return json_reply(400, { error = "invalid_grant" }) end
        codes[Url.query_first(form, "code") or ""] = nil
        local verifier = Url.query_first(form, "code_verifier") or ""
        if Codec.base64url(Hash.sha256(verifier)) ~= grant.challenge or Url.query_first(form, "redirect_uri") ~= grant.redirect then
          return json_reply(400, { error = "invalid_grant" })
        end
        return json_reply(200, issue(grant.scope))
      elseif kind == "refresh_token" then
        local scope = refresh_scopes[Url.query_first(form, "refresh_token") or ""]
        if scope == nil then return json_reply(400, { error = "invalid_grant" }) end
        seen.refreshes = seen.refreshes + 1
        return json_reply(200, issue(scope, true))
      end
      return json_reply(400, { error = "unsupported_grant_type" })
    end
    return mcp(req)
  end
end

--- A client of `resource` whose `open` follows the authorization URL to its redirect, as a browser would, with
--- `tamper` changing the redirect first where given; `opened` counts the sign-ins shown. With `disturbed`, requests that
--- are not the redirect come before the first one.
local function client(resource: string, opened: mut {integer}, tamper?: function(string): string,
                      disturbed?: boolean, secret?: string, issuer?: string): Client.Session
  return Client.http(resource, { timeout_ns = WAIT, oauth = { client_id = "test-client", client_secret = secret,
    issuer = issuer, timeout_ns = WAIT, wait_ns = WAIT,
    open = function(url: string): (true) | (nil, Failure)
      opened[1] = (opened[1] or 0) + 1
      Poll.spawn(function()
        local got = assert(Http.request("GET", url, { timeout_ns = WAIT, follow = false }))
        local location = assert(got.headers["location"], got.body)
        if tamper ~= nil then location = tamper(location) end
        -- Before the first redirect: a connection that sends nothing, a request at another path, and one with a forged
        -- state; the listener responds to each and keeps waiting for the real one.
        if disturbed ~= true or opened[1] ~= 1 then
          local _, _ = Http.request("GET", location, { timeout_ns = WAIT })
          return
        end
        local port = assert(tonumber(location:match("^http://127%.0%.0%.1:(%d+)/")))
        local idle = assert(Net.connect(Net.tcp("127.0.0.1", math.tointeger(port) or 0)))
        local stray = assert(Http.request("GET", "http://127.0.0.1:" .. tostring(port) .. "/favicon.ico", { timeout_ns = WAIT }))
        assert(stray.status == 404)
        local forged = assert(Http.request("GET", (location:gsub("state=[^&]*", "state=forged")), { timeout_ns = WAIT }))
        assert(forged.status == 400)
        -- The silent connection held neither back: its 5 s are not up, so the listener has not closed it.
        idle:set_timeout(0)
        local _, open_why = idle:read(1)
        assert(open_why ~= nil and open_why.kind == "timeout", tostring(open_why))
        local _, _ = Http.request("GET", location, { timeout_ns = WAIT })
        local _, _ = idle:close()
      end)
      return true
    end } })
end

--- A redirect that came is read though more silent connections than the listener reads at once came just behind it,
--- while `open` ran; and of two redirects read at once, one alone is told it signed in.
--- Past the most it reads at once, the oldest is ended.
local function test_a_redirect_is_read_among_many_connections()
  local handle: (function(HttpServer.Request): HttpServer.Reply)? = nil
  local seen: Seen = { signins = 0, refreshes = 0, last_scope = "", revoked = {}, issued = {},
    no_s256 = false, refuse_refreshed = false }
  local troubles = assert(HttpServer.serving({
    handle = function(req: HttpServer.Request): HttpServer.Reply return assert(handle)(req) end,
  }, function(address: Net.Address)
    local base = "http://127.0.0.1:" .. tostring(address.port)
    handle = serving(base, seen)
    local conns: mut {Net.Conn} = {}
    local function connect(port: integer): Net.Conn
      local conn = assert(Net.connect(Net.tcp("127.0.0.1", port)))
      conns[#conns + 1] = conn
      return conn
    end
    local function signs_in(redirected: function(port: integer, target: string))
      local session = Client.http(base .. "/mcp", { timeout_ns = WAIT, oauth = { client_id = "test-client",
        timeout_ns = WAIT, wait_ns = WAIT, open = function(url: string): (true) | (nil, Failure)
          local got = assert(Http.request("GET", url, { timeout_ns = WAIT, follow = false }))
          local port, target = assert(got.headers["location"]):match("^http://127%.0%.0%.1:(%d+)(/.*)$")
          redirected(assert(math.tointeger(tonumber(port))), assert(target))
          return true
        end } })
      local said = assert(session:call("read", {}))
      assert(assert(said.content[1]).text == "read for ada")
    end
    local rest = " HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
    signs_in(function(port: integer, target: string)
      assert(connect(port):write("GET " .. target .. rest))
      for _ = 1, 40 do
        local _ = connect(port)
      end
    end)
    signs_in(function(port: integer, target: string)
      Poll.spawn(function()
        local oldest = connect(port)
        for _ = 1, 40 do
          local _ = connect(port)
        end
        -- Ended for a newer one, well before its 5 s are up.
        oldest:set_timeout(Clock.seconds(3))
        local ended, kept = oldest:read(1)
        assert(ended ~= nil, "the oldest connection was kept: " .. tostring(kept))
        assert(connect(port):write("GET " .. target .. rest))
      end)
    end)
    local settled = 0
    local redirecting: Poll.Task? = nil
    signs_in(function(port: integer, target: string)
      redirecting = Poll.spawn(function()
        local first, second = connect(port), connect(port)
        assert(first:write("GET "))
        assert(second:write("GET "))
        -- Its response says that both were accepted before it.
        local stray = assert(Http.request("GET", "http://127.0.0.1:" .. tostring(port) .. "/", { timeout_ns = WAIT }))
        assert(stray.status == 404)
        assert(first:write(target .. rest))
        assert(second:write(target .. rest))
        for _, conn in ipairs({ first, second }) do
          conn:set_timeout(WAIT)
          local said, _ = Stream.read_up_to(conn, 65536)
          if (said or ""):find("Signed in", 1, true) ~= nil then settled = settled + 1 end
        end
      end)
    end)
    assert(assert(redirecting):join(WAIT))
    assert(settled == 1, tostring(settled))
    for _, conn in ipairs(conns) do
      local _, _ = conn:close()
    end
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

local function test_a_client_signs_in_refreshes_and_steps_up()
  local time <close> = Testing.hold()
  local handle: (function(HttpServer.Request): HttpServer.Reply)? = nil
  local seen: Seen = { signins = 0, refreshes = 0, last_scope = "", revoked = {}, issued = {},
    no_s256 = false, refuse_refreshed = false }
  local troubles = assert(HttpServer.serving({
    handle = function(req: HttpServer.Request): HttpServer.Reply return assert(handle)(req) end,
  }, function(address: Net.Address)
    local base = "http://127.0.0.1:" .. tostring(address.port)
    handle = serving(base, seen)
    local resource = base .. "/mcp"
    local opened: mut {integer} = { 0 }
    local session = client(resource, opened, nil, true)
    -- The first call is refused 401; the client signs in for the scope the challenge names, and calls again.
    local said = assert(session:call("read", {}))
    assert(assert(said.content[1]).text == "read for ada")
    -- The connection that sends nothing holds nothing up.
    assert(time:passed() < Clock.seconds(1), tostring(time:passed()))
    assert(opened[1] == 1 and seen.signins == 1)
    -- A tool that needs more: 403, and a sign-in for what the token held and what the tool needs.
    local wrote = assert(session:call("write", {}))
    assert(assert(wrote.content[1]).text == "written")
    assert(opened[1] == 2 and seen.last_scope == "files:read files:write", seen.last_scope)
    -- Every token refused: the client refreshes, with no sign-in shown.
    for _, token in ipairs(seen.issued) do
      seen.revoked[token] = true
    end
    local again = assert(session:call("read", {}))
    assert(assert(again.content[1]).text == "read for ada")
    assert(seen.refreshes == 1 and opened[1] == 2, tostring(seen.refreshes))
    -- Every token refused, and the one the refresh gives too: the client signs in after the refresh.
    seen.refuse_refreshed = true
    for _, token in ipairs(seen.issued) do
      seen.revoked[token] = true
    end
    local signed = assert(session:call("read", {}))
    assert(assert(signed.content[1]).text == "read for ada")
    assert(seen.refreshes == 2 and opened[1] == 3, tostring(seen.refreshes) .. " " .. tostring(opened[1]))
    seen.refuse_refreshed = false
    -- A redirect from another issuer than the one asked is refused, and no token is asked for.
    local mixed: mut {integer} = { 0 }
    local other = client(resource, mixed, function(location: string): string
      return (location:gsub("iss=[^&]*", "iss=https%%3A%%2F%%2Fevil.example.com"))
    end)
    local none, why = other:call("read", {})
    assert(none == nil and why.message:find("iss", 1, true) ~= nil, tostring(why))
    -- An authorization server that does not say it takes S256 is refused before the person is shown anything.
    seen.no_s256 = true
    local plain: mut {integer} = { 0 }
    local _, pwhy = client(resource, plain):call("read", {})
    assert(pwhy ~= nil and pwhy.message:find("S256", 1, true) ~= nil and plain[1] == 0, tostring(pwhy))
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

--- A client with a secret sends it as the token endpoint takes it, at the sign-in and at a refresh, and to the issuer the
--- options name alone: an endpoint that names another shows the person nothing.
local function test_a_client_secret_goes_to_its_issuer_as_that_takes_it()
  local handle: (function(HttpServer.Request): HttpServer.Reply)? = nil
  for _, form in ipairs({ false, true }) do
    local seen: Seen = { signins = 0, refreshes = 0, last_scope = "", revoked = {}, issued = {},
      no_s256 = false, refuse_refreshed = false, secret = "s3cret", secret_in_form = form }
    local troubles = assert(HttpServer.serving({
      handle = function(req: HttpServer.Request): HttpServer.Reply return assert(handle)(req) end,
    }, function(address: Net.Address)
      local base = "http://127.0.0.1:" .. tostring(address.port)
      handle = serving(base, seen)
      local resource = base .. "/mcp"
      local opened: mut {integer} = { 0 }
      local session = client(resource, opened, nil, nil, "s3cret", base)
      assert(session:call("read", {}))
      seen.revoked[seen.issued[1]!] = true
      assert(session:call("read", {}))
      assert(seen.refreshes == 1 and opened[1] == 1, tostring(seen.refreshes))
      -- With no secret, or for another issuer, there is no token.
      local none, why = client(resource, opened):call("read", {})
      assert(none == nil and why.message:find("invalid_client", 1, true) ~= nil, tostring(why))
      assert(opened[1] == 2)
      local refused, other = client(resource, opened, nil, nil, "s3cret", "https://auth.example.com"):call("read", {})
      assert(refused == nil and other.message:find("does not name the authorization server", 1, true) ~= nil, tostring(other))
      seen.metadata = { token_endpoint_auth_methods_supported = Json.array({ "private_key_jwt" }) }
      local unmet, taken = client(resource, opened, nil, nil, "s3cret", base):call("read", {})
      assert(unmet == nil and taken.message:find("takes no client secret", 1, true) ~= nil, tostring(taken))
      assert(opened[1] == 2)
    end))
    assert(#troubles == 0, table.concat(troubles, "\n"))
  end
end

--- A client ID that is a metadata document's URL goes only to a server that says it takes one.
local function test_a_metadata_document_needs_a_server_that_takes_it()
  local handle: (function(HttpServer.Request): HttpServer.Reply)? = nil
  local seen: Seen = { signins = 0, refreshes = 0, last_scope = "", revoked = {}, issued = {},
    no_s256 = false, refuse_refreshed = false }
  local troubles = assert(HttpServer.serving({
    handle = function(req: HttpServer.Request): HttpServer.Reply return assert(handle)(req) end,
  }, function(address: Net.Address)
    local base = "http://127.0.0.1:" .. tostring(address.port)
    handle = serving(base, seen)
    local shown = 0
    local auth = McpOAuth.new(base .. "/mcp", { client_id = "https://client.example.com/id", timeout_ns = WAIT,
      open = function(_: string): (true) | (nil, Failure)
        shown = shown + 1
        return nil, Failure.new("not shown")
      end })
    local challenge = 'Bearer resource_metadata="' .. base .. '/.well-known/oauth-protected-resource/mcp"'
    local none, why = auth.challenged(401, challenge)
    assert(none == nil and why.message:find("client ID metadata document", 1, true) ~= nil and shown == 0, tostring(why))
    seen.metadata = { client_id_metadata_document_supported = true }
    local _, _ = auth.challenged(401, challenge)
    assert(shown == 1)
    -- One with a secret is registered, whatever its ID looks like. What another issuer granted is not asked of this one.
    seen.metadata = nil
    local url = ""
    local kept: McpOAuth.Tokens = { access_token = "a", scopes = { "a:admin" }, issuer = "https://old.example.com",
      token_endpoint = "https://old.example.com/token" }
    local moved = McpOAuth.new(base .. "/mcp", { client_id = "https://client.example.com/id", client_secret = "s", issuer = base,
      timeout_ns = WAIT,
      open = function(at: string): (true) | (nil, Failure)
        url = at
        return nil, Failure.new("not shown")
      end,
      store = {
        load = function(_: string): McpOAuth.Tokens? return kept end,
        save = function(_: string, _: McpOAuth.Tokens) end,
      } })
    local _, _ = moved.challenged(401, challenge)
    assert(url:find("files", 1, true) ~= nil and url:find("admin", 1, true) == nil, url)
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

--- A secret with no issuer to send it to is refused where the auth is made.
local function test_a_client_secret_without_an_issuer_raises()
  local ok, why = pcall(McpOAuth.new, "https://mcp.example.com/mcp", { client_id = "a", client_secret = "b",
    open = function(_: string): (true) | (nil, Failure) return nil, Failure.new("not shown") end })
  assert(not ok and tostring(why):find("client_secret needs opts.issuer", 1, true) ~= nil, tostring(why))
end

--- An empty client_id is refused where the auth is made: no sign-in could name the client.
local function test_an_empty_client_id_raises()
  local ok, why = pcall(McpOAuth.new, "https://mcp.example.com/mcp", { client_id = "",
    open = function(_: string): (true) | (nil, Failure) return nil, Failure.new("not shown") end })
  assert(not ok and tostring(why):find("opts.client_id is empty", 1, true) ~= nil, tostring(why))
end

--- A sign-in shown to no one never comes back: the call fails once wait_ns passes, saying so.
local function test_a_sign_in_that_never_comes_back_times_out()
  local _time <close> = Testing.hold()
  local handle: (function(HttpServer.Request): HttpServer.Reply)? = nil
  local seen: Seen = { signins = 0, refreshes = 0, last_scope = "", revoked = {}, issued = {},
    no_s256 = false, refuse_refreshed = false }
  local troubles = assert(HttpServer.serving({
    handle = function(req: HttpServer.Request): HttpServer.Reply return assert(handle)(req) end,
  }, function(address: Net.Address)
    local base = "http://127.0.0.1:" .. tostring(address.port)
    handle = serving(base, seen)
    local session = Client.http(base .. "/mcp", { timeout_ns = WAIT, oauth = { client_id = "test-client",
      timeout_ns = WAIT, wait_ns = Clock.ms(200),
      open = function(_: string): (true) | (nil, Failure) return true end } })
    local none, why = session:call("read", {})
    assert(none == nil and why.message:find("no sign-in came back in time", 1, true) ~= nil, tostring(why))
    assert(why.message:find("waiting for the sign-in", 1, true) == nil, tostring(why))
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

--- A sign-in wait ends at its time even where a connection that sends nothing was accepted just before it, and a
--- call whose task is cancelled while it waits fails saying so.
local function test_a_sign_in_wait_ends_at_its_time_or_its_cancel()
  local _time <close> = Testing.hold()
  local handle: (function(HttpServer.Request): HttpServer.Reply)? = nil
  local seen: Seen = { signins = 0, refreshes = 0, last_scope = "", revoked = {}, issued = {},
    no_s256 = false, refuse_refreshed = false }
  local troubles = assert(HttpServer.serving({
    handle = function(req: HttpServer.Request): HttpServer.Reply return assert(handle)(req) end,
  }, function(address: Net.Address)
    local base = "http://127.0.0.1:" .. tostring(address.port)
    handle = serving(base, seen)
    local idle: mut {Net.Conn} = {}
    local held = Client.http(base .. "/mcp", { timeout_ns = WAIT, oauth = { client_id = "test-client",
      timeout_ns = WAIT, wait_ns = Clock.ms(300),
      open = function(url: string): (true) | (nil, Failure)
        local redirect = assert(Url.query_first(assert(Url.decode_query(url:match("%?(.*)$") or "")), "redirect_uri"))
        local port = assert(math.tointeger(tonumber(redirect:match("^http://127%.0%.0%.1:(%d+)/"))))
        local conn = assert(Net.connect(Net.tcp("127.0.0.1", port)))
        idle[#idle + 1] = conn
        return true
      end } })
    local started_ns = Clock.monotonic_ns()
    local none, why = held:call("read", {})
    assert(none == nil and why.message:find("no sign-in came back in time", 1, true) ~= nil, tostring(why))
    assert(Clock.monotonic_ns() - started_ns == Clock.ms(300), "the wait ended at another time")
    assert(assert(idle[1]):close())
    -- open is called just before the wait, with no yield between.
    local shown = false
    local cancelled = Client.http(base .. "/mcp", { timeout_ns = WAIT, oauth = { client_id = "test-client",
      timeout_ns = WAIT, wait_ns = WAIT, open = function(_: string): (true) | (nil, Failure)
        shown = true
        return true
      end } })
    local ended: mut {Failure} = {}
    local caller = Poll.spawn(function()
      local _, call_why = cancelled:call("read", {})
      if call_why ~= nil then ended[#ended + 1] = call_why end
    end)
    while not shown and #ended == 0 do
      assert(Clock.sleep(0))
    end
    caller:cancel()
    local _, _ = caller:join(WAIT)
    local said = assert(ended[1], "the cancelled call did not end")
    assert(said.message:find("the sign-in was cancelled", 1, true) ~= nil, tostring(said))
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

--- An endpoint that is not https off this machine, or that names a user or a fragment, is refused where the client is
--- made.
local function test_a_client_of_an_endpoint_that_is_not_secure_raises()
  for url, said in pairs({ ["http://mcp.example.com/mcp"] = "is not https",
      ["https://u@mcp.example.com/mcp"] = "has a user or a fragment",
      ["https://mcp.example.com/mcp#f"] = "has a user or a fragment" }) do
    local ok, why = pcall(McpOAuth.new, url, { client_id = "test-client",
      open = function(_: string): (true) | (nil, Failure) return nil, Failure.new("not shown") end })
    assert(not ok and tostring(why):find(said, 1, true) ~= nil, url .. ": " .. tostring(why))
  end
end

--- Metadata at the origin's well-known URL names the origin: the client signs in and refreshes for that resource,
--- as the metadata names it. A resource that is neither the endpoint nor its origin is refused, and so is the origin
--- named by metadata at the endpoint's own well-known URL or at a URL a challenge names.
local function test_a_client_takes_the_origin_as_the_resource_of_root_metadata()
  local handle: (function(HttpServer.Request): HttpServer.Reply)? = nil
  local seen: Seen = { signins = 0, refreshes = 0, last_scope = "", revoked = {}, issued = {},
    no_s256 = false, refuse_refreshed = false }
  local troubles = assert(HttpServer.serving({
    handle = function(req: HttpServer.Request): HttpServer.Reply return assert(handle)(req) end,
  }, function(address: Net.Address)
    local base = "http://127.0.0.1:" .. tostring(address.port)
    seen.root_resource = base
    handle = serving(base, seen)
    local opened: mut {integer} = { 0 }
    local session = client(base .. "/mcp", opened)
    local said = assert(session:call("read", {}))
    assert(assert(said.content[1]).text == "read for ada")
    assert(opened[1] == 1 and seen.signins == 1)
    for _, token in ipairs(seen.issued) do
      seen.revoked[token] = true
    end
    local _ = assert(session:call("read", {}))
    assert(seen.refreshes == 1 and opened[1] == 1, "the refresh asks for the metadata's resource too")
    for _, token in ipairs(seen.issued) do
      seen.revoked[token] = true
    end
    local _ = assert(session:call("read", {}))
    assert(seen.refreshes == 2 and opened[1] == 1, "refreshed tokens keep the metadata's resource")
    local other_port = "http://127.0.0.1:" .. tostring(address.port! + 1)
    for _, other in ipairs({ base .. "/m", base .. "/mcp/x", other_port, base .. "/mc", "http:", "http://",
        "http://127.0.0.1", "https://127.0.0.1:" .. tostring(address.port), base .. "/?x", base .. "#" }) do
      seen.root_resource = other
      local none, why = client(base .. "/mcp", { 0 }):call("read", {})
      assert(none == nil and why.message:find("is for", 1, true) ~= nil, other .. ": " .. tostring(why))
    end
    seen.root_resource = base
    seen.root_at_path = true
    local none, why = client(base .. "/mcp", { 0 }):call("read", {})
    assert(none == nil and why.message:find("is for", 1, true) ~= nil, "the endpoint's own metadata names the origin: " ..
        tostring(why))
    seen.named = "/custom/metadata.json"
    local named_none, named_why = client(base .. "/mcp", { 0 }):call("read", {})
    assert(named_none == nil and named_why.message:find("is for", 1, true) ~= nil,
      "metadata a challenge names elsewhere names the origin: " .. tostring(named_why))
    seen.root_at_path, seen.named, seen.no_servers = false, nil, true
    local serverless, serverless_why = client(base .. "/mcp", { 0 }):call("read", {})
    assert(serverless == nil and serverless_why.message:find("names no authorization server", 1, true) ~= nil,
      tostring(serverless_why))
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

--- Metadata at the origin's well-known URL may name the origin with a trailing `/`, and a challenge may name that
--- URL.
local function test_a_client_takes_the_origin_with_a_slash_as_the_resource()
  local handle: (function(HttpServer.Request): HttpServer.Reply)? = nil
  local seen: Seen = { signins = 0, refreshes = 0, last_scope = "", revoked = {}, issued = {},
    no_s256 = false, refuse_refreshed = false }
  local troubles = assert(HttpServer.serving({
    handle = function(req: HttpServer.Request): HttpServer.Reply return assert(handle)(req) end,
  }, function(address: Net.Address)
    local base = "http://127.0.0.1:" .. tostring(address.port)
    seen.root_resource = base .. "/"
    seen.named = "/.well-known/oauth-protected-resource"
    handle = serving(base, seen)
    local said = assert(client(base .. "/mcp", { 0 }):call("read", {}))
    assert(assert(said.content[1]).text == "read for ada" and seen.signins == 1)
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

--- Metadata that sends the client to an endpoint that is not https off this machine, or to one with a user or a
--- fragment, is refused before the person is shown anything; so is a 403 that does not ask for more scope, where a
--- sign-in would not help.
local function test_a_client_refuses_unsafe_endpoints_and_a_plain_403()
  local handle: (function(HttpServer.Request): HttpServer.Reply)? = nil
  local seen: Seen = { signins = 0, refreshes = 0, last_scope = "", revoked = {}, issued = {},
    no_s256 = false, refuse_refreshed = false }
  local troubles = assert(HttpServer.serving({
    handle = function(req: HttpServer.Request): HttpServer.Reply return assert(handle)(req) end,
  }, function(address: Net.Address)
    local base = "http://127.0.0.1:" .. tostring(address.port)
    handle = serving(base, seen)
    local resource = base .. "/mcp"
    local record Case
      metadata: {string: Json.Value}
      said: string
    end
    local cases: {Case} = {
      { metadata = { token_endpoint = "http://auth.example.com/token" }, said = "is not https" },
      { metadata = { authorization_endpoint = "http://u@127.0.0.1/authorize" }, said = "has a user or a fragment" },
      { metadata = { authorization_endpoint = "https://127.1/authorize" }, said = "neither a name nor a full address" },
      { metadata = { token_endpoint = base .. "/token#f" }, said = "has a user or a fragment" },
      { metadata = { token_endpoint = 5 }, said = "names no authorization or token endpoint" },
    }
    for _, case in ipairs(cases) do
      seen.metadata = case.metadata
      local opened: mut {integer} = { 0 }
      local none, why = client(resource, opened):call("read", {})
      assert(none == nil and why.message:find(case.said, 1, true) ~= nil, tostring(why))
      assert(opened[1] == 0 and seen.signins == 0, case.said)
    end
    seen.metadata = nil
    -- Metadata that fails with neither 200 nor a 4xx (taken for none) is no metadata to sign in by.
    seen.metadata_status = 503
    local down: mut {integer} = { 0 }
    local none, down_why = client(resource, down):call("read", {})
    assert(none == nil and down_why.message:find("HTTP 503", 1, true) ~= nil, tostring(down_why))
    assert(down[1] == 0 and seen.signins == 0)
    seen.metadata_status = nil
    seen.forbid = true
    local forbidden: mut {integer} = { 0 }
    local refused, why = client(resource, forbidden):call("read", {})
    assert(refused == nil and why.message:find("refused the token (HTTP 403)", 1, true) ~= nil, tostring(why))
    assert(forbidden[1] == 0 and seen.signins == 0, tostring(forbidden[1]))
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

--- A challenge from an endpoint off this machine that names resource metadata on it, or at http off it, is refused
--- before anything is fetched; a refresh token kept for a token endpoint on this machine is not sent there for an
--- endpoint off it.
local function test_a_remote_endpoint_cannot_aim_the_client_at_this_machine()
  local function never(_: string): (true) | (nil, Failure) return nil, Failure.new("not shown") end
  local auth = McpOAuth.new("https://mcp.example.com/mcp", { client_id = "test-client", open = never })
  local here = "is on this machine, and the endpoint is not"
  local short = "has a host that is neither a name"
  for named, said in pairs({ ["http://127.0.0.1:1/x"] = here, ["https://localhost:1/x"] = here,
      ["https://LOCALHOST.:1/x"] = here, ["https://app.localhost:1/x"] = here, ["https://0.0.0.0:1/x"] = here,
      ["https://[::]:1/x"] = here, ["https://[::1]:1/x"] = here, ["https://[::ffff:0.0.0.0]:1/x"] = here,
      ["https://127.1/x"] = short, ["https://2130706433/x"] = short, ["https://0x7f000001/x"] = short,
      ["https://127.0.0.1./x"] = short, ["https://0/x"] = short,
      ["http://localhost:1/x"] = "is not https", ["http://auth.example.com/x"] = "is not https" }) do
    local remedy, why = auth.challenged(401, 'Bearer resource_metadata="' .. named .. '"')
    assert(remedy == nil and why.message:find(said, 1, true) ~= nil, named .. ": " .. tostring(why))
  end
  -- What a name resolves to is seen by the request: a URL off this machine's names goes to a public address, or to a
  -- host listed. The endpoint's own may be anywhere.
  local barred = "10.0.0.1 is a private address"
  local bearer = 'Bearer resource_metadata="https://10.0.0.1:1/x"'
  local remedy, why = auth.challenged(401, bearer)
  assert(remedy == nil and why.message:find("^mcp: oauth: protected resource metadata: ") ~= nil and
      why.message:find(barred, 1, true) ~= nil, tostring(why))
  for resource, hosts in pairs({ ["https://mcp.example.com/mcp"] = { "10.0.0.1" }, ["https://10.0.0.1/mcp"] = { "other" } }) do
    local listed = McpOAuth.new(resource, { client_id = "test-client", open = never, private_hosts = hosts, timeout_ns = Clock.ms(1) })
    local none, past = listed.challenged(401, bearer)
    assert(none == nil and past.message:find("private", 1, true) == nil, tostring(past))
  end
  for _, resource in ipairs({ "https://mcp.example.com/mcp", "http://127.0.0.1:1/mcp" }) do
    for _, host in ipairs({ "auth.internal:8443", "https://auth.internal:8443", "auth.internal/x", "[::1]:80", "" }) do
      Test.raises(function()
        local _ = McpOAuth.new(resource, { client_id = "test-client", open = never, private_hosts = { host } })
      end, "without a port")
    end
    assert(McpOAuth.new(resource, { client_id = "test-client", open = never, private_hosts = { "a", "::1", "[::1]", "10.0.0.1" } }))
  end
  -- An endpoint named so is on this machine too, and may name it.
  assert(McpOAuth.new("https://localhost:1/mcp", { client_id = "test-client", open = never }))
  local asked = 0
  local troubles = assert(HttpServer.serving({
    handle = function(_: HttpServer.Request): HttpServer.Reply
      asked = asked + 1
      return json_reply(400, { error = "invalid_grant" })
    end,
  }, function(address: Net.Address)
    local token_endpoint = "http://127.0.0.1:" .. tostring(address.port) .. "/token"
    local kept: McpOAuth.Tokens = { access_token = "a", refresh_token = "r", expires = 0, scopes = {},
      issuer = "https://auth.example.com", token_endpoint = token_endpoint }
    local held = McpOAuth.new("https://mcp.example.com/mcp", { client_id = "test-client", open = never, store = {
      load = function(_: string): McpOAuth.Tokens? return kept end,
      save = function(_: string, _: McpOAuth.Tokens) end,
    } })
    assert(held.authorization() == nil and asked == 0, tostring(asked))
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

--- Stored tokens for another resource are neither refreshed nor sent: this endpoint could replay them there.
local function test_stored_tokens_for_another_resource_are_neither_sent_nor_refreshed()
  local function never(_: string): (true) | (nil, Failure) return nil, Failure.new("not shown") end
  local asked = 0
  local troubles = assert(HttpServer.serving({
    handle = function(_: HttpServer.Request): HttpServer.Reply
      asked = asked + 1
      return json_reply(400, { error = "invalid_grant" })
    end,
  }, function(address: Net.Address)
    local base = "http://127.0.0.1:" .. tostring(address.port)
    for resource, refreshes in pairs({ ["https://other.example.com"] = 0, [base .. "/"] = 1, [base .. "/mcp"] = 1 }) do
      local kept: McpOAuth.Tokens = { access_token = "a", refresh_token = "r", expires = 0, scopes = {},
        issuer = base, token_endpoint = base .. "/token", resource = resource }
      asked = 0
      local held = McpOAuth.new(base .. "/mcp", { client_id = "test-client", open = never, store = {
        load = function(_: string): McpOAuth.Tokens? return kept end,
        save = function(_: string, _: McpOAuth.Tokens) end,
      } })
      assert(held.authorization() == nil and asked == refreshes, resource .. ": " .. tostring(asked))
      local fresh: McpOAuth.Tokens = { access_token = "a", refresh_token = "r", expires = 4000000000, scopes = {},
        issuer = base, token_endpoint = base .. "/token", resource = resource }
      local live = McpOAuth.new(base .. "/mcp", { client_id = "test-client", open = never, store = {
        load = function(_: string): McpOAuth.Tokens? return fresh end,
        save = function(_: string, _: McpOAuth.Tokens) end,
      } })
      assert(live.authorization() == (if refreshes == 0 then nil else "Bearer a" end), resource)
    end
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

--- Requests that find the token expired at once spend the refresh token once and send the same new one. Where the
--- refresh is refused, one that waited with a challenge goes on to its own answer to it.
local function test_requests_that_find_the_token_expired_refresh_it_once()
  local asked, refused = 0, false
  local troubles = assert(HttpServer.serving({
    handle = function(_: HttpServer.Request): HttpServer.Reply
      asked = asked + 1
      -- The others come while this one is unanswered.
      local _, _ = Poll.notifier():wait(Clock.ms(50))
      if refused or asked > 1 then return json_reply(400, { error = "invalid_grant" }) end
      return json_reply(200, { access_token = "new", token_type = "Bearer", expires_in = 5, refresh_token = "r2" })
    end,
  }, function(address: Net.Address)
    local base = "http://127.0.0.1:" .. tostring(address.port)
    local function expired(): McpOAuth.Auth
      local kept: McpOAuth.Tokens = { access_token = "old", refresh_token = "r1", expires = 0, scopes = {},
        issuer = base, token_endpoint = base .. "/token", resource = base .. "/mcp" }
      return McpOAuth.new(base .. "/mcp", { client_id = "test-client", timeout_ns = WAIT,
        open = function(_: string): (true) | (nil, Failure) return nil, Failure.new("not shown") end,
        store = { load = function(_: string): McpOAuth.Tokens? return kept end,
          save = function(_: string, _: McpOAuth.Tokens) end } })
    end
    local held = expired()
    local sent: mut {string} = {}
    local tasks: mut {Poll.Task} = {}
    for i = 1, 3 do
      local task = Poll.spawn(function()
        local got = tostring(held.authorization())
        sent[#sent + 1] = got
      end)
      tasks[i] = task
    end
    for _, task in ipairs(tasks) do
      assert(task:join())
    end
    assert(asked == 1 and table.concat(sent, "|") == "Bearer new|Bearer new|Bearer new",
      tostring(asked) .. ": " .. table.concat(sent, "|"))
    refused, asked = true, 0
    held = expired()
    local bearer, answered = "", ""
    local first = Poll.spawn(function() bearer = tostring(held.authorization()) end)
    local second = Poll.spawn(function()
      local remedy, why = held.challenged(403, 'Bearer error="invalid_token"')
      answered = tostring(remedy) .. ": " .. tostring(why)
    end)
    assert(first:join())
    assert(second:join())
    assert(asked == 1 and bearer == "nil" and answered:find("nil: .*refused the token") ~= nil,
      tostring(asked) .. ": " .. bearer .. " " .. answered)
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

--- However the refresh under way ends, none of the requests waiting on it is left waiting: refused with several of them
--- waiting, its request cancelled (which spends no refresh token for nothing) or its task killed.
local function test_a_refresh_that_ends_early_leaves_no_request_waiting()
  local _time <close> = Testing.hold()
  local asked, refused = 0, false
  local troubles = assert(HttpServer.serving({
    handle = function(_: HttpServer.Request): HttpServer.Reply
      asked = asked + 1
      -- The others come, or this one's request is ended, while it is unanswered.
      local _, _ = Poll.notifier():wait(Clock.ms(100))
      if refused then return json_reply(400, { error = "invalid_grant" }) end
      return json_reply(200, { access_token = "new", token_type = "Bearer", expires_in = 5, refresh_token = "r2" })
    end,
  }, function(address: Net.Address)
    local base = "http://127.0.0.1:" .. tostring(address.port)
    local function expired(): McpOAuth.Auth
      local kept: McpOAuth.Tokens = { access_token = "old", refresh_token = "r1", expires = 0, scopes = {},
        issuer = base, token_endpoint = base .. "/token", resource = base .. "/mcp" }
      return McpOAuth.new(base .. "/mcp", { client_id = "test-client", timeout_ns = WAIT,
        open = function(_: string): (true) | (nil, Failure) return nil, Failure.new("not shown") end,
        store = { load = function(_: string): McpOAuth.Tokens? return kept end,
          save = function(_: string, _: McpOAuth.Tokens) end } })
    end
    local function begun(held: McpOAuth.Auth): Poll.Task
      local task = Poll.spawn(function() local _ = held.authorization() end)
      local _, _ = Poll.notifier():wait(Clock.ms(20))
      return task
    end
    refused = true
    local held = expired()
    local tasks: mut {Poll.Task} = { begun(held) }
    for _ = 1, 3 do
      local task = Poll.spawn(function()
        local _, _ = held.challenged(403, 'Bearer error="invalid_token"')
      end)
      tasks[#tasks + 1] = task
    end
    local last = Poll.spawn(function() assert(held.authorization() == nil) end)
    tasks[#tasks + 1] = last
    for _, task in ipairs(tasks) do
      assert(task:join(WAIT))
    end
    refused = false
    for _, end_it in ipairs({ function(task: Poll.Task) task:cancel() end, function(task: Poll.Task)
      task:kill()
    end }) do
      held, asked = expired(), 0
      local first = begun(held)
      local got = ""
      local second = Poll.spawn(function() got = tostring(held.authorization()) end)
      local _, _ = Poll.notifier():wait(Clock.ms(20))
      end_it(first)
      assert(second:join(WAIT))
      assert(got == "Bearer new" and held.authorization() == "Bearer new", got .. " after " .. tostring(asked))
    end
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end
