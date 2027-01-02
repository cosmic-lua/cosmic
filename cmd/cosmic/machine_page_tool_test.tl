--- `cosmic machine --page` run as a program. The tests play the page and a service.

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
local Directory = require("cosmic.directory")
local ninep = require("internal.cosmic.ninep")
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

--- What a test gives a host.
local record Options
  site?: string
  services?: {string}
end

--- Starts a page in `tmp` and runs `does` with it.
local function with(tmp: string, options: Options, does: function(page: Page))
  local env = Test.environment()
  env["HOME"], env["XDG_CONFIG_HOME"], env["PATH"] = tmp, nil, tmp .. "/bin"
  local taken = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local port = assert(taken.address.port)
  assert(taken:close())
  local how: Child.Options = { env = env, cwd = tmp, stdout = "stream", ends_with_parent = true, timeout_ns = Clock.seconds(60) }
  local words: mut {string} = { "--page", tostring(port), "--site", options.site or "http://localhost:1" }
  for _, service in ipairs(options.services or {}) do
    words[#words + 1] = "--service"
    words[#words + 1] = service
  end
  local started = Test.cosmic({ "machine", table.unpack(words) }, how)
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

--- Returns the names of the services, as the page gets them.
local function names(page: Page, headers: {string: string}): string
  return ask(page, "GET", "/services", headers).body
end

--- Opens the service `name` as the page does.
local function open(page: Page, name: string, headers: {string: string}, origin?: string): (WebSocket.Socket) | (nil, Failure)
  local own = "localhost:" .. tostring(page.port)
  local conn = assert(Net.connect(Net.tcp("127.0.0.1", page.port)))
  return WebSocket.client(conn, own, "/services/" .. name, { headers = headers, origin = origin or ("http://" .. own) })
end

--- A key signs in with the code first, and then without it. Only a page that is signed in has the services.
local function test_signs_in(tmp: string)
  with(tmp, {}, function(page)
    local origin = "http://localhost:" .. tostring(page.port)
    assert(page.said[1] == origin .. "/sign-in#" .. page.code and page.said[2] == "For a new app: " .. page.code, page.said[1])
    local refused = ask(page, "GET", "/services", {})
    assert(refused.status == 401 and refused.body == "Sign in at " .. origin .. "/sign-in", refused.body)
    assert(ask(page, "POST", "/sign-in", {}, '{"key":"mine","code":"wrong"}').status == 403)
    for _, key in ipairs({ "", '"key":"",' }) do
      assert(ask(page, "POST", "/sign-in", {}, "{" .. key .. '"code":"' .. page.code .. '"}').status == 400)
    end
    local headers = sign_in(page)
    assert(ask(page, "POST", "/sign-in", {}, '{"key":"mine"}').status == 204, "a known key needs no code")
    assert(assert(Fs.read(page.home .. "/.config/cosmic/page-keys")):find("^%x+$") ~= nil, "it keeps a hash")
    assert(names(page, headers) == '{"services":[]}', names(page, headers))
    assert(ask(page, "GET", "/", { host = "127.0.0.1:" .. tostring(page.port) }).headers["location"] == origin .. "/")
  end)
end

--- An empty key is refused, because it would then need no code.
local function test_needs_a_key(tmp: string)
  with(tmp, {}, function(page)
    for _, key in ipairs({ "", '"key":"",', '"key":null,' }) do
      assert(ask(page, "POST", "/sign-in", {}, ('{%s"code":"%s"}'):format(key, page.code)).status == 400, key)
    end
    assert(Fs.stat(page.home .. "/.config/cosmic/page-keys") == nil)
  end)
end

--- Returns the head of a write of 9P with `size` bytes in all.
local function long(size: integer): string
  return string.pack("<I4BI2", size, ninep.Twrite, 1)
end

--- A page that goes away ends the connection of its service, which still gets what the page said before. What a service said before
--- its end arrives whole, also if it takes no more bytes.
local function test_either_end_goes_away(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/my end.sock"
  local listener = assert(Net.listen(Net.unix(path)))
  with(tmp, { services = { path } }, function(page)
    local headers = sign_in(page)
    Poll.run(function()
      local quick = assert(open(page, "my%20end", headers))
      local slow = assert(listener:accept(Clock.seconds(30)))
      assert(quick:send(long(3000000) .. ("z"):rep(3000000 - 7), "binary"))
      Poll.spawn(function() local _, _ = quick:close() end)
      assert(Clock.sleep(Clock.ms(200)))
      assert(#assert(Stream.read_all(slow)) == 3000000, "it gets what the page said before its end")
      assert(slow:close())

      local last = assert(open(page, "my%20end", headers))
      local short = assert(listener:accept(Clock.seconds(30)))
      -- As much as the buffers on the way hold, so that it has closed before the page says more. An end that closes with
      -- bytes unread breaks the connection off.
      assert(short:write(("y"):rep(100000)))
      assert(short:close())
      assert(last:send(long(11) .. "late", "binary"))
      assert(Clock.sleep(Clock.ms(200)))
      local all = 0
      while true do
        local got = assert(last:receive(Clock.seconds(30)))
        if got.kind == "close" then break end
        all = all + #got.data
      end
      assert(all == 100000, tostring(all))
    end)
  end)
  assert(listener:close())
end

--- A page that goes away also ends the connection to a service that takes no bytes.
local function test_nobody_takes_the_bytes(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/my end.sock"
  local listener = assert(Net.listen(Net.unix(path)))
  with(tmp, { services = { path } }, function(page)
    local headers = sign_in(page)
    Poll.run(function()
      local full = assert(open(page, "my%20end", headers))
      local busy = assert(listener:accept(Clock.seconds(30)))
      assert(full:send(long(3000000) .. ("x"):rep(3000000 - 7), "binary"))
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
    end)
  end)
  assert(listener:close())
end

--- A signal ends the command while the page has a service open.
local function test_ends_with_an_open_service(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/echo.sock"
  local listener = assert(Net.listen(Net.unix(path)))
  with(tmp, { services = { path } }, function(page)
    local headers = sign_in(page)
    Poll.run(function()
      local _ <const> = assert(open(page, "echo", headers))
      local _ <close> = assert(listener:accept(Clock.seconds(30)))
      -- Nobody reads it, so the page does not answer that it closes.
      assert(page.process:stop(sys.SIGTERM))
      assert(assert(page.process:wait()).code == 0)
    end)
  end)
  assert(listener:close())
end

--- Attaches to the service `name` as the user `root`, and returns what asks it more, and its WebSocket.
local function attached(page: Page, name: string, headers: {string: string}): ((function(frame: string): ninep.Message), WebSocket.Socket)
  local socket = assert(open(page, name, headers))
  local frames = ninep.frames()
  local function says(frame: string): ninep.Message
    assert(socket:send(frame, "binary"))
    while true do
      local message = frames:next(ninep.MSIZE)
      assert(message ~= nil)
      if message ~= false then return message end
      local got = assert(socket:receive(Clock.seconds(30)))
      assert(got.kind == "binary", got.kind)
      frames:feed(got.data)
    end
  end
  assert(says(ninep.encode(ninep.Tversion, ninep.NOTAG, { ninep.MSIZE, ninep.VERSION })).type == ninep.Rversion)
  -- No end of anything.
  assert(socket:send("", "binary"))
  assert(says(ninep.encode(ninep.Tattach, 1, { 1, ninep.NOFID, "root", "", 0 })).type == ninep.Rattach)
  return says, socket
end

--- Reads the file `name` of a service.
local function text_of(says: function(frame: string): ninep.Message, name: string): string
  assert(says(ninep.walk(1, 1, 2, { name })).type == ninep.Rwalk)
  assert(says(ninep.encode(ninep.Tlopen, 1, { 2, 0 })).type == ninep.Rlopen)
  local text = says(ninep.encode(ninep.Tread, 1, { 2, 0, 1000 })):str(1)
  assert(says(ninep.encode(ninep.Tclunk, 1, { 2 })).type == ninep.Rclunk)
  return text
end

--- The commands of a page end when its connection does, and when the host ends by its terminal, also one that takes no SIGTERM.
local function test_no_command_outlives_its_page(tmp: string)
  with(tmp, { services = { "/cmd" } }, function(page)
    local headers = sign_in(page)
    -- Starts a command that adds to the file `name` all the time.
    local function start(name: string): WebSocket.Socket
      local says, socket = attached(page, "cmd", headers)
      assert(says(ninep.walk(1, 1, 2, { "clone" })).type == ninep.Rwalk)
      assert(says(ninep.encode(ninep.Tlopen, 1, { 2, 2 })).type == ninep.Rlopen)
      local words = assert(Json.encode(Json.array({ "cosmic", "sh", "-c", "trap '' TERM; while :; do echo; sleep 0.05; done >> " .. name })))
      assert(says(ninep.encode(ninep.Twrite, 1, { 2, 0, "exec " .. words })).type == ninep.Rwrite)
      for _ = 1, 400 do
        local stat = Fs.stat(page.home .. "/" .. name)
        if stat ~= nil and stat.size > 0 then return socket end
        assert(Clock.sleep(Clock.ms(50)))
      end
      error("the command does not run")
    end
    -- An ended program can keep its number until its parent looks, so its number does not show whether it runs.
    local function ends(name: string)
      local path, before = page.home .. "/" .. name, -1
      for _ = 1, 40 do
        local size = #assert(Fs.read(path))
        if size == before then return end
        before = size
        assert(Clock.sleep(Clock.ms(250)))
      end
      error("the command runs yet")
    end
    Poll.run(function()
      assert(start("first"):close())
      ends("first")
      local _ <const> = start("last")
      local _, _ = page.process:stop(sys.SIGHUP)
      ends("last")
    end)
  end)
end

--- A command of a page starts a machine, which has commands, a disk and services of its own.
local function test_a_command_starts_a_machine(tmp: string)
  unix_socket.skip_if_refused(tmp)
  with(tmp, { services = { "/cmd" } }, function(page)
    local headers = sign_in(page)
    Poll.run(function()
      local says, _ = attached(page, "cmd", headers)
      assert(says(ninep.walk(1, 1, 2, { "clone" })).type == ninep.Rwalk)
      assert(says(ninep.encode(ninep.Tlopen, 1, { 2, 2 })).type == ninep.Rlopen)
      local words = assert(Json.encode(Json.array({ "cosmic", "machine", "in.db", "sh", "-c",
        "{ echo $(ls /dev/machine); ls -d /dev/machine/host/etc; } > /dev/machine/host" .. tmp .. "/part; mv /dev/machine/host" .. tmp .. "/part /dev/machine/host" .. tmp .. "/told" })))
      assert(says(ninep.encode(ninep.Twrite, 1, { 2, 0, "exec " .. words })).type == ninep.Rwrite)
      for _ = 1, 400 do
        if Fs.stat(tmp .. "/told") ~= nil then break end
        assert(Clock.sleep(Clock.ms(50)))
      end
      local told = assert(Fs.read(tmp .. "/told"))
      assert(told == "cmd disk dump factotum host net prog srv tailnet unix\n/dev/machine/host/etc\n", told)
    end)
  end)
end

--- A page that is signed in has the services that the host was started with, and no other. Each learns the session of its
--- caller, whatever name the page gives. One that starts later is there then.
local function test_gives_the_named_services(tmp: string)
  unix_socket.skip_if_refused(tmp)
  with(tmp, {}, function(page)
    local headers = sign_in(page)
    Poll.run(function()
      for _, name in ipairs({ "cmd", "unix", "notes" }) do
        assert(open(page, name, headers) == nil, name)
      end
    end)
  end)
  local path = tmp .. "/my notes.sock"
  with(tmp, { services = { path, "/cmd", "/net/unix" } }, function(page)
    assert(ask(page, "GET", "/services", {}).status == 401)
    local headers, others = sign_in(page), sign_in(page)
    assert(names(page, headers) == '{"services":["cmd","my notes","unix"]}', names(page, headers))
    Poll.run(function()
      for _, name in ipairs({ "cmd", "my%20notes" }) do
        assert(open(page, name, {}) == nil, "no cookie")
        assert(open(page, name, headers, "http://localhost:1") == nil, "a page at another port")
      end
      local early = assert(open(page, "my%20notes", headers))
      assert(assert(early:receive(Clock.seconds(30))).kind == "close", "nobody listens yet")
      local served = assert(Directory.listen(Net.unix(path), function(inner: string, user: string): Directory.File?
        if inner == "" then return { names = function(): {string} return { "user" } end } end
        return { read = function(): string return user end }
      end))
      local one, again = text_of(attached(page, "my%20notes", headers), "user"), text_of(attached(page, "my%20notes", headers), "user")
      local other = text_of(attached(page, "my%20notes", others), "user")
      assert(one:find("^page%-%x%x%x%x%x%x%x%x$") ~= nil and again == one, one)
      assert(other:find("^page%-%x+$") ~= nil and other ~= one, "two sessions have one name")
      served:close()
      -- The page learns that the service is gone.
      local listener = assert(Net.listen(Net.unix(path), { stale = "replace" }))
      local last = assert(open(page, "my%20notes", headers))
      assert(assert(listener:accept(Clock.seconds(30))):close())
      assert(assert(last:receive(Clock.seconds(30))).kind == "close")
      assert(listener:close())
      -- The commands of the host: `clone` gives a new id.
      assert(#text_of(attached(page, "cmd", headers), "clone") > 5)
      -- So do its Unix sockets.
      assert(#text_of(attached(page, "unix", headers), "clone") > 5)
    end)
  end)
end

--- A service that no page can have is refused at the start.
local function test_refuses_a_service()
  for _, case in ipairs({
      { "--service is for a page", "--service", "notes" },
      { "two services with the name cmd", "--page", "1", "--service", "/cmd", "--service", "/tmp/cmd.sock" },
      { "--service needs the name", "--page", "1", "--service", "" },
      { "--service needs the name", "--page", "1", "--service", "/tmp/" },
  }) do
    local started = Test.cosmic({ "machine", table.unpack(case, 2) }, { stderr = "capture", timeout_ns = Clock.seconds(30) })
    local ended = assert(Child.run(started.argv, started.options))
    assert(ended.code ~= 0 and ended.stderr!:find(case[1]!, 1, true) ~= nil, ended.stderr)
  end
end

--- A machine that cannot start ends, and says why, also once some of its files are there.
local function test_a_socket_that_cannot_be_made(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local started = Test.cosmic({ "machine", "--page", "1", "--serve", tmp .. "/none/all.sock" }, { cwd = tmp, stderr = "capture", timeout_ns = Clock.seconds(30) })
  local ended = assert(Child.run(started.argv, started.options))
  assert(ended.code == 5 and ended.stderr!:find("none/all.sock: No such file", 1, true) ~= nil, ended.stderr)
end

--- Any other path is a file of the site.
local function test_gives_the_site(tmp: string)
  local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local site = "http://127.0.0.1:" .. tostring(listener.address.port)
  local _, _ = Server.serve({ listening = { listener }, handle = function(request: Server.Request): Server.Reply
    if request.target == "/old" then
      return { status = 302, headers = { ["Location"] = "/new" } }
    end
    return { status = 200, body = "file " .. request.target, headers = { ["Content-Type"] = "text/css" } }
  end, on_ready = function(_: {Net.Address}, server: Net.Server)
    Poll.spawn(function()
      local _ <close> = Defer.new(function() server:stop() end)
      with(tmp, { site = site .. "/" }, function(page)
        local got = ask(page, "GET", "/a/b.css?x=1", {})
        assert(got.status == 200 and got.body == "file /a/b.css?x=1" and got.headers["content-type"] == "text/css", got.body)
        local moved = ask(page, "GET", "/old", {})
        assert(moved.status == 302 and moved.headers["location"] == "/new", "a redirect is for the page")
      end)
    end)
  end })
end
