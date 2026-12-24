--- The page of `cosmic agent serve` ([`cmd.cosmic.agent_serve`]): who may open it,
--- what a command must come with, and what a page that loads late is given.

local Auth = require("cosmic.agent.auth")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Serve = require("cmd.cosmic.agent_serve")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Web = require("cosmic.web")
local sys = require("cosmic.sys")
local test_child = require("internal.build.test_child")
local testing = require("internal.cosmic.testing")

--- A session stands in as a shell that ends at once.
Test.policy{ profiles = { "cosmic" }, loopback = { "127.0.0.1" }, grants = { { path = "/bin/sh", letters = "r" }, { path = "/bin/sleep", letters = "r" },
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
    assert(first["type"] == "prompt" and first["text"] == "hi\nthere")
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

--- A command goes on as the page wrote it, but for line breaks between its tokens.
local function test_a_command_s_body_is_passed_on_as_it_came()
  local fx = fixture()
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    signed_in(client)
    local sent = client:post("/command", { body = '{ "type": "prompt",\r\n"text": "a\\nb" }\n',
      content_type = "application/json", headers = headers({ ["x-agent-ui"] = "1", origin = ORIGIN }) })
    assert(sent.status == 204 and fx.sent[1] == '{ "type": "prompt",  "text": "a\\nb" } ', fx.sent[1])
  end)
end

local function test_a_prompt_carries_its_files_to_the_session()
  local fx = fixture()
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    signed_in(client)
    local files = Json.array({ "iVBORw0KGgo=" })
    for _, kind in ipairs({ "prompt", "follow_up" }) do
      assert(command(client, { type = kind, text = "look", attachments = files }).status == 204)
      assert(fx.sent[#fx.sent]!:find('"attachments":["iVBORw0KGgo="]', 1, true) ~= nil, fx.sent[#fx.sent])
    end
    assert(command(client, { type = "steer", text = "x", attachments = files }).status == 400)
    assert(command(client, { type = "abort", attachments = files }).status == 400)
    assert(command(client, { type = "prompt", text = "x", attachments = "iVBORw0KGgo=" }).status == 400)
    assert(command(client, { type = "prompt", text = ("x"):rep(Serve.MAX_COMMAND) }).status == 413)
    assert(#fx.sent == 2)
  end)
end

--- The page is told that a message carries an image or a sound, not its bytes, however long they are.
local function test_a_message_reaches_the_page_without_its_media()
  local fx = fixture()
  for _, size in ipairs({ 10, Serve.MAX_EVENT }) do
    fx.built.feed(assert(Json.encode({ type = "message", message = { role = "user", content = {
      { type = "text", text = "look" },
      { type = "image", source = { type = "base64", media_type = "image/png", data = ("A"):rep(size) } },
      { type = "input_audio", input_audio = { data = ("B"):rep(size), format = "wav" } } } } })))
  end
  Web.with_client(fx.built.app, function(client: Web.TestClient)
    signed_in(client)
    local body = events(client)
    local text = wrote(body, 2)
    local _, whole = text:gsub('{"message":{"content":%[{"text":"look","type":"text"},{"type":"image"},' ..
        '{"type":"input_audio"}%],"role":"user"},"type":"message"}', "")
    assert(whole == 2, text:sub(1, 1000))
    assert(body:close())
  end)
end

local SECRET <const> = "s3cret-value"

--- A session that ends at once, its code saying what it found: 40 where the key is in the environment once taken, and
--- was never in the memory it started with, nor its name.
test_child.register("session", function(_: {string}): integer
  local before = assert(testing.start_memory())
  assert(Auth.take())
  if before:find(SECRET, 1, true) ~= nil or before:find("ANTHROPIC_API_KEY", 1, true) ~= nil then
    return 41
  end
  if Env.get("ANTHROPIC_API_KEY") ~= SECRET or Env.get(Auth.KEYS_VARIABLE) ~= nil then return 42 end
  return if sys.fstat(Auth.KEYS_FD) == nil then 40 else 43 end
end)

local function test_the_session_is_handed_its_keys_by_a_descriptor(tmp: string)
  local started = Test.cosmic(test_child.words(tmp, "cmd.cosmic.agent_serve_test", "session"),
    { env = Test.environment(), timeout_ns = -1 })
  local said: mut {string} = {}
  local code: integer? = nil
  assert(Env.with("ANTHROPIC_API_KEY", SECRET, function()
    code = Serve.main(started.argv, 0, function(line: string) said[#said + 1] = line end)
  end))
  assert(code == 40, tostring(code) .. ": " .. table.concat(said, "\n"))
end

--- A session's standard input that waits at each byte.
local class SlowWriter is Stream.Writer
  mut text: string

  function write(self, data: string): (true) | (nil, Failure)
    for byte in data:gmatch("[%z\1-\255]") do
      local ok, why = Clock.sleep(1000)
      if ok == nil then return nil, why end
      self.text = self.text .. byte
    end
    return true
  end

  function close(self): (true) | (nil, Failure)
    local _ = self.text
    return true
  end

  function abort(self): (true) | (nil, Failure)
    return self:close()
  end
end

--- Commands sent at once each reach the session as one line, in order, though a write waits and the first command's
--- request is cancelled in it; none is written once the session ended.
local function test_commands_sent_at_once_do_not_mix()
  local slow: SlowWriter = { text = "" }
  local over = false
  local went = 0
  Poll.within(function()
    local send = Serve.sender(slow, function(): boolean return over end)
    local first = Poll.spawn(function() local _, _ = send("aaaa") end)
    local rest: mut {Poll.Task} = {}
    for _, line in ipairs({ "bb", "cc" }) do
      local task = Poll.spawn(function()
        if send(line) then went = went + 1 end
      end)
      rest[#rest + 1] = task
    end
    assert(Clock.sleep(1500))
    first:cancel()
    for _, task in ipairs(rest) do
      assert(task:join())
    end
    over = true
    local ok, why = send("dd")
    assert(not ok and why == "its process ended", why)
  end)
  assert(slow.text == "aaaa\nbb\ncc\n" and went == 2, slow.text)
end

--- A session that tells a prompt back as a message, as rpc does, and ends with 40 at a command after it, 41 where the
--- prompt did not come whole.
test_child.register("echo", function(args: {string}): integer
  local lines = Stream.lines(Stream.from_fd(Fs.stdin), 2 * Serve.MAX_COMMAND)
  assert(Fs.put(Fs.stdout, '{"type":"session","id":1}\n'))
  local line = lines:next()
  if not line is string then return 41 end
  local files = Json.array_of(assert(Json.decode_object(line))["attachments"]) or {}
  local file = files[1]
  if not file is string or #file ~= tonumber(args[1]) then return 41 end
  assert(Fs.put(Fs.stdout, '{"type":"message","message":{"role":"user","content":[{"type":"image","source":{"data":"' ..
      file .. '"}}]}}\n'))
  return if lines:next() is string then 40 else 41 end
end)

--- A prompt of megabytes goes through the server to the session, and its message back, with the session still there for
--- the next command.
local function test_a_large_prompt_goes_through_the_server(tmp: string)
  local size = 6 * 1024 * 1024
  local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local port = assert(listener.address.port)
  assert(listener:close())
  local started = Test.cosmic(test_child.words(tmp, "cmd.cosmic.agent_serve_test", "echo", { tostring(size) }),
    { env = Test.environment(), timeout_ns = -1 })
  local said: mut {string} = {}
  local statuses: mut {integer} = {}
  local base = "http://127.0.0.1:" .. tostring(port)
  local function page(token: string)
    local login = assert(Http.request("GET", base .. "/login?token=" .. token, { follow = false, timeout_ns = Clock.seconds(30) }))
    local cookie = assert((login.headers["set-cookie"] or ""):match("^[^;]+"))
    for _, body in ipairs({ '{"type":"prompt","text":"look","attachments":["' .. ("A"):rep(size) .. '"]}',
        '{"type":"abort"}' }) do
      local sent = assert(Http.request("POST", base .. "/command", { body = body, timeout_ns = Clock.seconds(30),
        headers = { cookie = cookie, origin = base, ["x-agent-ui"] = "1", ["content-type"] = "application/json" } }))
      statuses[#statuses + 1] = sent.status
    end
  end
  local code = Serve.main(started.argv, port, function(line: string)
    said[#said + 1] = line
    local token = line:match("token=(.+)$")
    if token ~= nil then local _ = Poll.spawn(function() page(token) end) end
  end)
  assert(code == 40 and #statuses == 2 and statuses[1] == 204 and statuses[2] == 204,
    tostring(code) .. " " .. table.concat(statuses, " ") .. ": " .. table.concat(said, "\n"))
end
