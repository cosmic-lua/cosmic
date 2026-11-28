--- The page of `cosmic agent serve` ([`build.agent_serve`]): who may open it,
--- what a command must come with, and what a page that loads late is given.

local Json = require("cosmic.json")
local Serve = require("build.agent_serve")
local type Sessions = require("cosmic.agent.sessions")
local Stream = require("cosmic.stream")
local Web = require("cosmic.web")
local Net = require("cosmic.net")
local type Failure = require("cosmic.failure")
local type Tailscale = require("cosmic.tailscale")

local TOKEN <const> = "secret-token"
local ORIGIN <const> = "http://127.0.0.1:8765"

--- A page over a fake session: the lines sent to it are kept in `sent`.
local record Fixture
  built: Serve.Built
  sent: mut {string}
  --- Makes the session refuse every later line.
  hang_up: function()
end

--- Two kept sessions: 4 holds a call and its result, and every other id is missing.
local LIBRARY <const>: Serve.Library = {
  list = function(): {Sessions.Summary}?, string
    return { { id = 4, started = "2026-11-28 18:00:00", model = "m", messages = 3, first = "hi", cost = 0.5, context = 9 },
      { id = 2, started = "2026-11-27 10:00:00", model = "m", messages = 1, first = "<b>x</b>", cost = 0, context = 1 } }, ""
  end,
  load = function(id: integer): Sessions.Loaded?, string
    if id ~= 4 then return nil, "no session " .. tostring(id) end
    return { model = "m", restarts = 0, ended = false, messages = {
      { role = "user", content = "hi" },
      { role = "assistant", content = { { type = "tool_use", id = "t1", name = "run", input = { code = "1" } } } },
      { role = "user", content = { { type = "tool_result", tool_use_id = "t1", content = "1" } } },
    } }, ""
  end,
  settings = function(): {string: boolean}?, string return {}, "" end,
  set = function(_name: string, _value?: string): boolean, string return true, "" end,
}

--- The socket a test's tailnet server is reached at.
local SOCKET <const> = "/run/user/1000/cosmic.sock"

--- This node itself, as whois names it: any process here, the serve proxy too, connects from its address.
local OWN <const>: Tailscale.WhoIs = {
  node = { id = 1, stable_id = "nSELF", name = "box.tail1234.ts.net", host_name = "box", os = "linux",
    user_id = 42, addresses = { "100.64.0.1" }, tags = {} },
  user = { id = 42, login_name = "me@example.com", display_name = "Me" },
  tagged = false,
  caps = {},
  own = true,
}

local function fixture(library?: Serve.Library, origin?: string, changed?: function(), login?: string, sid?: string): Fixture
  local sent: mut {string} = {}
  local open = true
  local built = Serve.build{
    token = TOKEN,
    port = 8765,
    library = library or LIBRARY,
    origin = origin,
    changed = changed,
    login = login,
    sid = sid,
    socket = if login ~= nil then SOCKET else nil end,
    whois = function(address: string): (Tailscale.WhoIs | false) | (nil, Failure)
      if address == "100.64.0.1" then return OWN end
      return false
    end,
    send = function(line: string): boolean, string
      if not open then return false, "gone" end
      sent[#sent + 1] = line
      return true, ""
    end,
  }
  return { built = built, sent = sent, hang_up = function() open = false end }
end

--- Headers as a browser at the page sends them.
local function headers(more?: {string: string}): {string: string}
  local all: mut {string: string} = { host = "127.0.0.1:8765" }
  for name, value in pairs(more or {}) do all[name] = value end
  return all
end

local function get(client: Web.TestClient, path: string, opts?: Web.TestOptions): Web.TestResponse
  local given = opts or {}
  return client:get(path, { query = given.query, stream = given.stream, headers = headers(given.headers) })
end

local function signed_in(client: Web.TestClient)
  local res = get(client, "/login", { query = { token = TOKEN } })
  assert(res.status == 303 and res.headers["location"] == "/", tostring(res.status))
end

local function command(client: Web.TestClient, body: Json.Value, given?: {string: string}): Web.TestResponse
  return client:post("/command", { json = body, headers = headers(given or { ["x-agent-ui"] = "1", origin = ORIGIN }) })
end

local function test_nothing_opens_without_the_token()
  local fx = fixture()
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    for _, path in ipairs({ "/", "/app.js", "/app.css", "/events" }) do
      assert(get(client, path).status == 401, path)
    end
    assert(get(client, "/login").status == 403)
    assert(get(client, "/login", { query = { token = "guess" } }).status == 403)
    assert(command(client, { type = "abort" }).status == 401)
    assert(#fx.sent == 0)
  end)
end

local function test_the_token_gives_a_strict_cookie_and_the_page()
  local fx = fixture()
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    local login = get(client, "/login", { query = { token = TOKEN } })
    local cookie = login.headers["set-cookie"] or ""
    assert(cookie:find("HttpOnly", 1, true) ~= nil and cookie:find("SameSite=Strict", 1, true) ~= nil, cookie)
    local page = get(client, "/")
    assert(page.status == 200 and page.body:find("/app.js", 1, true) ~= nil)
    local policy = page.headers["content-security-policy"] or ""
    assert(policy:find("script-src 'self'", 1, true) ~= nil and policy:find("unsafe", 1, true) == nil, policy)
    assert(get(client, "/app.js").status == 200 and get(client, "/app.css").status == 200)
  end)
end

local function test_a_foreign_host_is_refused()
  local fx = fixture()
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    signed_in(client)
    assert(get(client, "/", { headers = { host = "evil.example" } }).status ~= 200)
  end)
end

local function test_a_command_must_come_from_the_page()
  local fx = fixture()
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    signed_in(client)
    assert(command(client, { type = "abort" }, {}).status == 403)
    assert(command(client, { type = "abort" }, { ["x-agent-ui"] = "1" }).status == 403)
    assert(command(client, { type = "abort" }, { ["x-agent-ui"] = "1", origin = "http://evil.example" }).status == 403)
    assert(#fx.sent == 0)
  end)
end

local function test_a_command_goes_to_the_session_as_one_line()
  local fx = fixture()
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    signed_in(client)
    assert(command(client, { type = "prompt", text = "hi\nthere", extra = 1 }).status == 204)
    assert(command(client, { type = "abort" }).status == 204)
    assert(#fx.sent == 2)
    local first = assert(Json.decode_object(fx.sent[1]))
    assert(first["type"] == "prompt" and first["text"] == "hi\nthere" and first["extra"] == nil)
    assert(not fx.sent[1]!:find("\n", 1, true))
    assert(fx.sent[2] == '{"type":"abort"}')
  end)
end

local function test_a_command_that_is_not_one_is_refused()
  local fx = fixture()
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    signed_in(client)
    assert(command(client, { type = "exec", text = "x" }).status == 400)
    assert(command(client, { type = "prompt" }).status == 400)
    assert(command(client, { type = "prompt", text = "  " }).status == 400)
    assert(command(client, { text = "x" }).status == 400)
    assert(client:post("/command", { body = "[1]", content_type = "application/json",
      headers = headers({ ["x-agent-ui"] = "1", origin = ORIGIN }) }).status == 400)
    assert(#fx.sent == 0)
    fx.hang_up()
    assert(command(client, { type = "abort" }).status == 503)
  end)
end

--- What a stream writes until it has written `count` events, its `retry` line
--- and its comments not counted.
local function wrote(body: Stream.Reader, count: integer): string
  local text = ""
  local function seen(): integer
    local n = 0
    for _ in text:gmatch("event: agent\n") do n = n + 1 end
    return n
  end
  while seen() < count do
    local chunk, why = body:read()
    assert(chunk is string, tostring(why))
    text = text .. chunk
  end
  return text
end

--- Opens `/events` as the page does.
local function events(client: Web.TestClient, more?: {string: string}): Stream.Reader
  local res = get(client, "/events", { stream = true, headers = more })
  assert(res.status == 200 and res.headers["content-type"] == "text/event-stream", tostring(res.status))
  return assert(res.stream)
end

local function test_a_page_that_loads_late_is_given_what_was_kept()
  local fx = fixture()
  fx.built.feed('{"type":"session","id":7}')
  fx.built.feed("   ")
  fx.built.feed('{"type":"end","ok":true}')
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    signed_in(client)
    local body = events(client)
    local first = wrote(body, 2)
    assert(first:find('event: agent\nid: 1\ndata: {"type":"session","id":7}\n\nevent: agent\nid: 2\n' ..
        'data: {"type":"end","ok":true}\n\n', 1, true) ~= nil, first)
    fx.built.feed('{"type":"error","error":"x"}')
    assert(wrote(body, 1) == 'event: agent\nid: 3\ndata: {"type":"error","error":"x"}\n\n')
    assert(body:close())
  end)
end

local function test_a_kept_sid_signs_in_a_page_from_before_the_restart_and_it_is_counted()
  local fx = fixture(nil, nil, nil, nil, "kept-sid")
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    assert(get(client, "/", { headers = { cookie = "agent_serve_8765=other" } }).status == 401)
    assert(fx.built.watchers() == 0)
    local body = events(client, { cookie = "agent_serve_8765=kept-sid" })
    assert(fx.built.watchers() == 1)
    assert(body:close())
  end)
end

local function test_a_page_that_comes_back_is_given_only_what_it_missed()
  local fx = fixture()
  fx.built.feed('{"type":"session","id":7}')
  fx.built.feed('{"type":"end","ok":true}')
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    signed_in(client)
    local body = events(client, { ["Last-Event-ID"] = "1" })
    local got = wrote(body, 1)
    assert(got:find('id: 2\ndata: {"type":"end","ok":true}', 1, true) ~= nil, got)
    assert(got:find('"session"', 1, true) == nil, got)
    assert(body:close())
  end)
end

local function test_a_line_too_long_for_the_page_is_told_as_a_small_one()
  local fx = fixture()
  fx.built.feed('{"type":"message","pad":"' .. ("x"):rep(Serve.MAX_EVENT) .. '"}')
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    signed_in(client)
    local body = events(client)
    local first = wrote(body, 1)
    assert(first:find('"type":"large"', 1, true) ~= nil and first:find('"of":"message"', 1, true) ~= nil, first)
    assert(#first < 200)
    assert(body:close())
  end)
end

local function test_the_end_of_the_session_reaches_the_page_once()
  local fx = fixture()
  fx.built.finish("code 1")
  fx.built.finish("again")
  assert(fx.built.kept() == 1)
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    signed_in(client)
    local body = events(client)
    assert(wrote(body, 1):find('"type":"exit"', 1, true) ~= nil)
    assert(body:close())
  end)
end

local function test_the_cookie_is_named_by_the_port()
  local fx = fixture()
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    local login = get(client, "/login", { query = { token = TOKEN } })
    local cookie = login.headers["set-cookie"] or ""
    assert(cookie:find("^agent_serve_8765=") ~= nil, cookie)
  end)
end

local function test_a_command_from_the_localhost_page_is_taken()
  local fx = fixture()
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    signed_in(client)
    assert(command(client, { type = "abort" }, { ["x-agent-ui"] = "1", origin = "http://localhost:8765" }).status == 204)
    assert(command(client, { type = "abort" }, { ["x-agent-ui"] = "1", origin = "http://localhost:9999" }).status == 403)
    assert(#fx.sent == 1)
  end)
end

local function test_the_oldest_events_go_past_the_most_kept()
  local fx = fixture()
  for i = 1, Serve.KEPT + 5 do fx.built.feed('{"type":"n","i":' .. tostring(i) .. '}') end
  assert(fx.built.kept() == Serve.KEPT)
end

local function test_the_script_writes_no_markup()
  local fx = fixture()
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    signed_in(client)
    local script = get(client, "/app.js").body
    for _, word in ipairs({ "innerHTML", "outerHTML", "insertAdjacentHTML", "document.write", "eval(" }) do
      assert(script:find(word, 1, true) == nil, word)
    end
  end)
end

local function test_the_manifest_and_icon_open_without_the_cookie()
  local fx = fixture()
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    local manifest = get(client, "/manifest.webmanifest")
    assert(manifest.status == 200 and manifest.headers["content-type"] == "application/manifest+json")
    local parsed = assert(Json.decode_object(manifest.body))
    assert(parsed["start_url"] == "/" and parsed["display"] == "standalone")
    local icon = get(client, "/icon.svg")
    assert(icon.status == 200 and icon.headers["content-type"] == "image/svg+xml" and icon.body:find("<svg", 1, true) ~= nil)
    for _, path in ipairs({ "/sw.js", "/sessions", "/sessions/4" }) do
      assert(get(client, path).status == 401, path)
    end
  end)
end

local function test_the_worker_keeps_only_the_shell()
  local fx = fixture()
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    signed_in(client)
    local worker = get(client, "/sw.js")
    assert(worker.status == 200 and worker.headers["content-type"] == "text/javascript; charset=utf-8")
    assert(worker.body:find('"/events"', 1, true) == nil and worker.body:find('"/command"', 1, true) == nil, worker.body)
    assert(worker.body:find('method !== "GET"', 1, true) ~= nil)
    assert(get(client, "/").body:find('rel="manifest"', 1, true) ~= nil)
  end)
end

local function test_the_page_lists_the_kept_sessions()
  local fx = fixture()
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    signed_in(client)
    local res = get(client, "/sessions")
    assert(res.status == 200 and res.headers["cache-control"] == "no-store", tostring(res.status))
    local list = Json.decode_array(res.body)!
    local first, second = Json.object_of(list[1])!, Json.object_of(list[2])!
    assert(#list == 2 and first["id"] == 4 and first["first"] == "hi" and second["first"] == "<b>x</b>")
  end)
end

local function test_the_page_shows_one_kept_session()
  local fx = fixture()
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    signed_in(client)
    local res = get(client, "/sessions/4")
    assert(res.status == 200, tostring(res.status))
    local got = assert(Json.decode_object(res.body))
    assert(got["id"] == 4 and got["ended"] == false and #Json.array_of(got["messages"])! == 3)
    assert(get(client, "/sessions/9").status == 404)
    assert(get(client, "/sessions/x").status == 404)
    assert(get(client, "/sessions/1e3").status == 404)
  end)
end

local function test_sessions_that_cannot_be_read_say_why()
  local fx = fixture({
    list = function(): {Sessions.Summary}?, string return nil, "no data directory" end,
    load = function(_id: integer): Sessions.Loaded?, string return nil, "no data directory" end,
    settings = LIBRARY.settings,
    set = LIBRARY.set,
  })
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    signed_in(client)
    local res = get(client, "/sessions")
    assert(res.status == 500 and res.body:find("no data directory", 1, true) ~= nil, res.body)
  end)
end

local function test_no_sessions_are_an_empty_list()
  local fx = fixture({
    list = function(): {Sessions.Summary}?, string return {}, "" end,
    load = function(_id: integer): Sessions.Loaded?, string
      return { model = "m", restarts = 0, ended = true, messages = {} }, ""
    end,
    settings = LIBRARY.settings,
    set = LIBRARY.set,
  })
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    signed_in(client)
    assert(get(client, "/sessions").body == "[]")
    assert(get(client, "/sessions/1").body:find('"messages":[]', 1, true) ~= nil)
  end)
end

local function test_an_origin_is_a_scheme_a_host_and_a_port()
  assert(Serve.origin("https://Pi.Example.ts.net") == "https://pi.example.ts.net")
  assert(Serve.origin("https://pi.example.ts.net/") == "https://pi.example.ts.net")
  assert(Serve.origin("https://pi:443") == "https://pi")
  assert(Serve.origin("http://pi:8080") == "http://pi:8080")
  for _, bad in ipairs({ "pi", "ftp://pi", "https://pi/x", "https://pi?a=1", "https://pi#x", "https://u@pi" }) do
    local got, why = Serve.origin(bad)
    assert(got == nil and why ~= "", bad)
  end
end

local function test_the_proxied_origin_is_taken_with_a_secure_cookie()
  local public = "https://pi.example.ts.net"
  local fx = fixture(nil, public)
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    -- The browser is on the proxy's https page, so it sends the Secure cookie.
    client.scheme = "https"
    local login = client:get("/login", { query = { token = TOKEN }, headers = { host = "pi.example.ts.net" } })
    assert(login.status == 303, tostring(login.status))
    assert((login.headers["set-cookie"] or ""):find("Secure", 1, true) ~= nil)
    local at: {string: string} = { ["host"] = "pi.example.ts.net", ["x-agent-ui"] = "1", ["origin"] = public }
    assert(client:get("/", { headers = { host = "pi.example.ts.net" } }).status == 200)
    assert(client:post("/command", { json = { type = "abort" }, headers = at }).status == 204)
    -- The loopback page still works, and another site still does not.
    assert(command(client, { type = "abort" }).status == 204)
    assert(command(client, { type = "abort" }, { ["x-agent-ui"] = "1", origin = "https://evil.example" }).status == 403)
    assert(get(client, "/", { headers = { host = "evil.example" } }).status ~= 200)
    assert(#fx.sent == 2)
  end)
end

local function test_a_loopback_cookie_is_not_secure()
  local fx = fixture()
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    local login = get(client, "/login", { query = { token = TOKEN } })
    assert((login.headers["set-cookie"] or ""):find("Secure", 1, true) == nil)
  end)
end

--- A library whose settings are kept in a table, as the file keeps them.
local function keeping(store: mut {string: string}): Serve.Library
  return {
    list = LIBRARY.list,
    load = LIBRARY.load,
    settings = function(): {string: boolean}?, string
      local set: mut {string: boolean} = {}
      for name in pairs(store) do set[name] = true end
      return set, ""
    end,
    set = function(name: string, value?: string): boolean, string
      if value == "" then return false, "a setting is not empty" end
      if value == nil then store[name] = nil else store[name] = value end
      return true, ""
    end,
  }
end

local function setting(client: Web.TestClient, body: Json.Value, given?: {string: string}): Web.TestResponse
  return client:post("/settings", { json = body, headers = headers(given or { ["x-agent-ui"] = "1", origin = ORIGIN }) })
end

local function test_the_page_says_which_settings_are_set_but_not_their_values()
  local store: mut {string: string} = { ANTHROPIC_API_KEY = "sk-secret" }
  local fx = fixture(keeping(store))
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    assert(get(client, "/settings").status ~= 200)
    signed_in(client)
    local res = get(client, "/settings")
    assert(res.status == 200, tostring(res.status))
    assert(res.body:find("sk-secret", 1, true) == nil, res.body)
    assert(res.headers["cache-control"] == "no-store")
    local got = assert(Json.decode_object(res.body))
    local first = assert(Json.object_of(Json.array_of(got["settings"])![1]))
    assert(first["name"] == "ANTHROPIC_API_KEY" and first["set"] == true, res.body)
    assert(got["started"] == true, res.body)
  end)
end

local function test_the_page_sets_and_forgets_a_setting()
  local store: mut {string: string} = {}
  local calls = 0
  local fx = fixture(keeping(store), nil, function() calls = calls + 1 end)
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    signed_in(client)
    local res = setting(client, { name = "ANTHROPIC_API_KEY", value = "sk-1" })
    assert(res.status == 204, res.body)
    assert(store["ANTHROPIC_API_KEY"] == "sk-1" and calls == 1)
    assert(setting(client, { name = "ANTHROPIC_API_KEY", value = Json.null }).status == 204)
    assert(store["ANTHROPIC_API_KEY"] == nil and calls == 2)
  end)
end

local function test_a_setting_that_is_not_from_the_page_or_not_known_is_refused()
  local store: mut {string: string} = {}
  local calls = 0
  local fx = fixture(keeping(store), nil, function() calls = calls + 1 end)
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    signed_in(client)
    local body = { name = "ANTHROPIC_API_KEY", value = "sk-1" }
    assert(setting(client, body, { ["x-agent-ui"] = "1", origin = "https://evil.example" }).status == 403)
    assert(setting(client, body, { origin = ORIGIN }).status == 403)
    assert(setting(client, { name = "PATH", value = "/bin" }).status == 400)
    assert(setting(client, { name = "ANTHROPIC_API_KEY", value = 3 }).status == 400)
    local res = setting(client, { name = "ANTHROPIC_API_KEY", value = "" })
    assert(res.status == 400 and res.body:find("not empty", 1, true) ~= nil, res.body)
    assert(next(store) == nil and calls == 0)
  end)
end

local function test_the_tailnet_login_is_signed_in_with_no_token()
  local public = "https://cosmic.example.ts.net"
  local fx = fixture(nil, public, nil, "me@example.com")
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    client.scheme = "https"
    local at, side = Net.unix(SOCKET), Net.unix("")
    local function from(who?: string, more?: {string: string}): {string: string}
      local all: mut {string: string} = { ["host"] = "cosmic.example.ts.net" }
      if who ~= nil then all["tailscale-user-login"] = who end
      for name, value in pairs(more or {}) do all[name] = value end
      return all
    end
    local function sessions(who?: string, listener?: Net.Address, more?: {string: string}): integer
      return client:get("/sessions", { peer = side, listener = listener or at, headers = from(who, more) }).status
    end
    assert(sessions("me@example.com") == 200)
    assert(sessions("someone@example.com") == 401)
    assert(sessions() == 401)
    -- Only at the socket: the same header over the loopback, or at another socket, is anyone's.
    assert(client:get("/sessions", { headers = from("me@example.com") }).status == 401)
    assert(sessions("me@example.com", Net.unix("/run/other.sock")) == 401)
    -- Through Funnel, or from this node's own address, the header names nobody.
    assert(sessions("me@example.com", nil, { ["tailscale-funnel-request"] = "?1" }) == 401)
    assert(sessions("me@example.com", nil, { ["x-forwarded-for"] = "100.64.0.1" }) == 401)
    local sent = from("me@example.com", { ["x-agent-ui"] = "1", ["origin"] = public })
    local res = client:post("/command", { peer = side, listener = at, json = { type = "prompt", text = "hi" }, headers = sent })
    assert(res.status == 204, res.body)
    local foreign = from("me@example.com", { ["x-agent-ui"] = "1", ["origin"] = "https://evil.example" })
    assert(client:post("/command", { peer = side, listener = at, json = { type = "prompt", text = "hi" }, headers = foreign }).status == 403)
  end)
end

local function test_a_server_with_no_login_takes_no_header()
  local fx = fixture()
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    local res = get(client, "/sessions", { headers = { ["tailscale-user-login"] = "me@example.com" } })
    assert(res.status == 401, tostring(res.status))
  end)
end

--- A drain ends once the turn does, and gives up once its time runs out.
local function test_a_drain_waits_for_the_turn_and_no_longer_than_its_limit()
  assert(Serve.drain(function(): boolean return false end, 0) == true)
  local left = 2
  local function still(): boolean
    left = left - 1
    return left >= 0
  end
  assert(Serve.drain(still, Serve.DRAIN_NS) == true)
  assert(left < 0, tostring(left))
  assert(Serve.drain(function(): boolean return true end, 0) == false)
end
