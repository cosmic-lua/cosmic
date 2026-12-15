--- The page of `cosmic agent serve` ([`cmd.cosmic.agent_serve`]): who may open it,
--- what a command must come with, and what a page that loads late is given.

local Json = require("cosmic.json")
local Serve = require("cmd.cosmic.agent_serve")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Web = require("cosmic.web")

--- A session stands in as a shell that ends at once.
Test.policy{ grants = { { path = "/bin/sh", letters = "r" }, { path = "/bin/sleep", letters = "r" },
  { path = "/usr/bin/sleep", letters = "r" } } }

local TOKEN <const> = "secret-token"
local ORIGIN <const> = "http://127.0.0.1:8765"

--- A page over a fake session: the lines sent to it are kept in `sent`.
local record Fixture
  built: Serve.Built
  sent: mut {string}
  --- Makes the session refuse every later line.
  hang_up: function()
end

local function fixture(): Fixture
  local sent: mut {string} = {}
  local open = true
  local built = Serve.build{
    token = TOKEN,
    port = 8765,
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
  for name, value in pairs(more or {}) do
    all[name] = value
  end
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
    -- The page's Origin alone is not enough: a form another page posts
    -- can come with it, where it cannot set a header of its own.
    assert(command(client, { type = "abort" }, { origin = ORIGIN }).status == 403)
    assert(command(client, { type = "abort" }, { ["x-agent-ui"] = "0", origin = ORIGIN }).status == 403)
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
    for _ in text:gmatch("event: agent\n") do
      n = n + 1
    end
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
  for i = 1, Serve.KEPT + 5 do
    fx.built.feed('{"type":"n","i":' .. tostring(i) .. '}')
  end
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

--- A session that ends before its first line (a kernel with no Landlock refuses its sandbox) is refused before the URL:
--- serve prints no login URL and exits with the session's code.
local function test_a_session_that_does_not_start_is_refused_before_the_url()
  local said: mut {string} = {}
  local code = Serve.main({ "/bin/sh", "-c", "echo 'cosmic: agent: the session sandbox: no' >&2; exit 2" }, 0,
    function(line: string) said[#said + 1] = line end)
  local text = table.concat(said, "\n")
  assert(code == 2 and text:find("/login", 1, true) == nil, text)
  assert(text:find("serve: the session did not start: the rpc process ended, code 2; no page is served", 1, true) ~= nil,
    text)
end

--- An address that is not the loopback is said before anything starts: any machine that reaches it may try the token.
--- Another loopback address is not.
local function test_an_address_past_the_loopback_is_said()
  local said: mut {string} = {}
  local function say(line: string) said[#said + 1] = line end
  local refused = { "/bin/sh", "-c", "exit 2" }
  assert(Serve.main(refused, 8765, say, nil, "0.0.0.0") == 2)
  local text = table.concat(said, "\n")
  assert(text:find("serve: listening at 0.0.0.0, not the loopback: any machine that reaches this address", 1, true) ~=
      nil and text:find("(container run -p 127.0.0.1:8765:8765)", 1, true) ~= nil, text)
  said = {}
  assert(Serve.main(refused, 8765, say, nil, "::") == 2)
  assert(table.concat(said, "\n"):find("listening at ::, not the loopback", 1, true) ~= nil, table.concat(said, "\n"))
  said = {}
  assert(Serve.main(refused, 8765, say, nil, "127.0.0.2") == 2)
  text = table.concat(said, "\n")
  assert(text:find("not the loopback", 1, true) == nil, text)
end

--- A session that writes no first line in time is ended, and no URL is printed.
local function test_a_session_silent_past_its_start_is_ended_before_the_url()
  local said: mut {string} = {}
  local code = Serve.main({ "/bin/sh", "-c", "sleep 30" }, 0, function(line: string)
    said[#said + 1] = line
  end, 1000 * 1000 * 1000)
  local text = table.concat(said, "\n")
  assert(code ~= 0 and text:find("/login", 1, true) == nil, text)
  assert(text:find("serve: the session did not start: it wrote no line in 1 second; ", 1, true) ~= nil, text)
end

local function test_a_prompt_carries_its_files_to_the_session()
  local fx = fixture()
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    signed_in(client)
    local files = Json.array({ "iVBORw0KGgo=" })
    assert(command(client, { type = "prompt", text = "look", attachments = files }).status == 204)
    local first = assert(Json.decode_object(fx.sent[1]!))
    assert(assert(Json.encode(first["attachments"]!)) == '["iVBORw0KGgo="]', fx.sent[1])
    -- steer takes none, and a list it must be.
    assert(command(client, { type = "steer", text = "x", attachments = files }).status == 400)
    assert(command(client, { type = "prompt", text = "x", attachments = "iVBORw0KGgo=" }).status == 400)
    assert(command(client, { type = "abort", attachments = files }).status == 400)
    assert(command(client, { type = "follow_up", text = "more", attachments = files }).status == 204)
    -- A command past the most is refused before it is read as JSON.
    local big = command(client, { type = "prompt", text = string.rep("x", Serve.MAX_COMMAND) })
    assert(big.status == 413, tostring(big.status))
    assert(#fx.sent == 2)
  end)
end
