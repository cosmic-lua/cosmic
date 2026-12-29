--- `cosmic machine --page` run as a program, with a page and a Unix socket that this test plays.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local WebSocket = require("cosmic.http.websocket")
local sys = require("cosmic.sys")
local unix_socket = require("internal.build.unix_socket")

Test.policy{ profiles = { "cosmic", "system" }, grants = { { path = "o/bin", letters = "rx" } }, loopback = { "127.0.0.1" } }

--- A page with a home folder of its own.
local record Page
  home: string
  port: integer
  process: Child.Handle
  --- The three lines that it printed.
  said: {string}
  code: string
end

--- Sends a request to `page`, and returns the reply.
local function ask(page: Page, method: string, path: string, headers: {string: string}, body?: string): Http.Reply
  local all: mut {string: string} = { host = "localhost:" .. tostring(page.port) }
  for name, value in pairs(headers) do
    all[name] = value
  end
  return assert(Http.request(method, "http://127.0.0.1:" .. tostring(page.port) .. path, {
    headers = all, body = body, follow = false, timeout_ns = Clock.seconds(30),
  }))
end

--- Starts a page in `tmp` with the options `more` and runs `does` with it.
local function with(tmp: string, more: {string}, does: function(page: Page))
  local env = Test.environment()
  env["HOME"], env["XDG_CONFIG_HOME"], env["PATH"] = tmp, nil, "/usr/bin:/bin"
  local taken = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local port = assert(taken.address.port)
  assert(taken:close())
  local started = Test.cosmic({ "machine", "--page", tostring(port), table.unpack(more) }, {
    env = env, cwd = tmp, stdout = "stream", ends_with_parent = true, timeout_ns = Clock.seconds(60),
  })
  local process = assert(Child.start(started.argv, started.options))
  local lines = Stream.lines(assert(process.stdout_stream))
  local said: mut {string} = {}
  for n = 1, 3 do
    local line = lines:next()
    said[n] = assert(if line is string then line else nil end, "the page ended")
  end
  does({ home = tmp, port = port, process = process, said = said, code = assert(said[3]!:match("#(.+)$")) })
  local _, _ = process:stop()
end

--- Signs in with a new key, and returns the cookie.
local function sign_in(page: Page): {string: string}
  local signed = ask(page, "POST", "/sign-in", {}, assert(Json.encode({ key = "mine", code = page.code })))
  assert(signed.status == 204)
  return { cookie = assert(assert(signed.headers["set-cookie"]):match("^[^;]+")) }
end

--- Opens the socket `name` as the page does.
local function open(page: Page, name: string, headers: {string: string}, origin?: string): (WebSocket.Socket) | (nil, Failure)
  local own = "localhost:" .. tostring(page.port)
  local conn = assert(Net.connect(Net.tcp("127.0.0.1", page.port)))
  return WebSocket.client(conn, own, "/sockets/" .. name, { headers = headers, origin = origin or ("http://" .. own) })
end

--- Reads messages until the empty one.
local function heard(socket: WebSocket.Socket): string
  local all = ""
  while true do
    local got = assert(socket:receive(Clock.seconds(30)))
    assert(got.kind == "binary", got.kind)
    if got.data == "" then return all end
    all = all .. got.data
  end
end

--- A key signs in with the code first, and then without it. Only a page that is signed in has the sockets.
local function test_signs_in(tmp: string)
  with(tmp, {}, function(page)
    local origin = "http://localhost:" .. tostring(page.port)
    assert(page.said[1] == origin .. "/sign-in#" .. page.code and page.said[2] == "For a new app: " .. page.code, page.said[1])
    local refused = ask(page, "GET", "/sockets", {})
    assert(refused.status == 401 and refused.body == "Sign in at " .. origin .. "/sign-in", refused.body)
    assert(ask(page, "POST", "/sign-in", {}, '{"key":"mine","code":"wrong"}').status == 403)
    for _, key in ipairs({ "", '"key":"",' }) do
      assert(ask(page, "POST", "/sign-in", {}, "{" .. key .. '"code":"' .. page.code .. '"}').status == 400)
    end
    local headers = sign_in(page)
    assert(ask(page, "POST", "/sign-in", {}, '{"key":"mine"}').status == 204, "a known key needs no code")
    assert(assert(Fs.read(page.home .. "/.config/cosmic/page-keys")):find("^%x+$") ~= nil, "it keeps a hash")
    assert(ask(page, "GET", "/sockets", headers).body == '{"sockets":["computer"]}')
    Poll.run(function()
      assert(open(page, "computer", {}) == nil, "no cookie")
      assert(open(page, "computer", headers, "http://localhost:1") == nil, "a page at another port")
      assert(open(page, "none", headers) == nil)
    end)
    assert(ask(page, "GET", "/", { host = "127.0.0.1:" .. tostring(page.port) }).headers["location"] == origin .. "/")
  end)
end

--- The socket `computer` is a machine that runs programs of this computer.
local function test_serves_a_machine(tmp: string)
  with(tmp, {}, function(page)
    local headers = sign_in(page)
    Poll.run(function()
      local socket = assert(open(page, "computer", headers))
      assert(socket:send('{"id":"1","start":{"words":["sh","-c","echo here"]}}\n', "binary"))
      local all = ""
      while all:find('"exit"', 1, true) == nil do
        all = all .. assert(socket:receive(Clock.seconds(30))).data
      end
      assert(all:find("aGVyZQo=", 1, true) ~= nil, all) -- "here" and a line end
      assert(socket:send("", "binary"))
      assert(heard(socket) == "")
      assert(socket:close())
    end)
  end)
end

--- The bytes of a Unix socket reach the page, and the end of each direction does too.
local function test_carries_a_socket(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/echo.sock"
  local listener = assert(Net.listen(Net.unix(path)))
  with(tmp, { "--socket", path }, function(page)
    local headers = sign_in(page)
    assert(ask(page, "GET", "/sockets", headers).body == '{"sockets":["computer","echo"]}')
    Poll.run(function()
      Poll.spawn(function()
        local conn = assert(listener:accept())
        local all = assert(Stream.read_all(conn))
        assert(conn:write("heard " .. tostring(#all)))
        assert(conn:close())
      end)
      local socket = assert(open(page, "echo", headers))
      local big = ("x"):rep(300000)
      assert(socket:send(big, "binary"))
      assert(socket:send(big, "binary"))
      assert(socket:send("", "binary"))
      assert(heard(socket) == "heard 600000")
      assert(socket:close())
    end)
  end)
  assert(listener:close())
end

--- A page that goes away ends the connection of its socket, also if the other end is silent or takes no bytes. A reply
--- arrives whole from one that takes no more bytes.
local function test_either_end_goes_away(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/my end.sock"
  local listener = assert(Net.listen(Net.unix(path)))
  with(tmp, { "--socket", path }, function(page)
    local headers = sign_in(page)
    Poll.run(function()
      local half = assert(open(page, "my%20end", headers))
      local silent = assert(listener:accept())
      assert(half:send("", "binary"))
      assert(silent:read() == false)
      assert(half:close())
      -- The other end has nothing more to write to.
      assert(silent:read() == false)
      local gone = false
      for _ = 1, 100 do
        gone = gone or silent:write("x") == nil
        if not gone then assert(Clock.sleep(Clock.ms(20))) end
      end
      assert(gone, "the connection is open yet")
      assert(silent:close())

      local full = assert(open(page, "my%20end", headers))
      local busy = assert(listener:accept())
      assert(full:send(("x"):rep(3000000), "binary"))
      assert(full:close())
      -- Longer than the page waits for an end that takes nothing.
      assert(Clock.sleep(Clock.seconds(6)))
      local all = 0
      while true do
        local got = busy:read()
        if got == nil or got == false then break end
        all = all + #got
      end
      assert(all < 3000000, "it was held for all bytes")
      assert(busy:close())

      local quick = assert(open(page, "my%20end", headers))
      local slow = assert(listener:accept())
      assert(quick:send(("z"):rep(3000000), "binary"))
      Poll.spawn(function() local _, _ = quick:close() end)
      assert(Clock.sleep(Clock.ms(200)))
      assert(#assert(Stream.read_all(slow)) == 3000000, "it gets what the page said before its end")
      assert(slow:close())

      local last = assert(open(page, "my%20end", headers))
      local short = assert(listener:accept())
      -- As much as the buffers on the way hold, so that it has closed before the page says more. An end that closes with
      -- bytes unread breaks the connection off.
      assert(short:write(("y"):rep(100000)))
      assert(short:close())
      assert(last:send("late", "binary"))
      assert(Clock.sleep(Clock.ms(200)))
      assert(#heard(last) == 100000)
      assert(assert(last:receive(Clock.seconds(30))).kind == "close")
    end)
  end)
  assert(listener:close())
end

--- A signal ends the command while the page has a socket open.
local function test_ends_with_an_open_socket(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/echo.sock"
  local listener = assert(Net.listen(Net.unix(path)))
  with(tmp, { "--socket", path }, function(page)
    local headers = sign_in(page)
    Poll.run(function()
      local _ <const> = assert(open(page, "echo", headers))
      local _ <close> = assert(listener:accept())
      -- Nobody reads it, so the page does not answer that it closes.
      assert(page.process:stop(sys.SIGTERM))
      assert(assert(page.process:wait()).code == 0)
    end)
  end)
  assert(listener:close())
end

--- Any other path is a file of the site.
local function test_gives_the_site(tmp: string)
  local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local site = "http://127.0.0.1:" .. tostring(listener.address.port)
  local _, _ = Server.serve({ listening = { listener }, handle = function(request: Server.Request): Server.Reply
    return { status = 200, body = "file " .. request.target, headers = { ["Content-Type"] = "text/css" } }
  end, on_ready = function(_: {Net.Address}, server: Net.Server)
    Poll.spawn(function()
      local _ <close> = Defer.new(function() server:stop() end)
      with(tmp, { "--site", site .. "/" }, function(page)
        local got = ask(page, "GET", "/a/b.css?x=1", {})
        assert(got.status == 200 and got.body == "file /a/b.css?x=1" and got.headers["content-type"] == "text/css", got.body)
      end)
    end)
  end })
end
