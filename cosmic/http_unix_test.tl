--- [`Http.Options.via`] against [`Server.serve`] on a socket file: the
--- client holds its thread while it waits, so it runs in a child of this
--- program against a server here, as cosmic/http/server_tool_test.tl's do.

local Array = require("cosmic.array")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local _ = require("internal.build.standalone")

--- The program itself, started to run a script `--standalone`
--- ([`internal.build.standalone`]), and a socket file in the test's directory.
Test.policy{ profiles = { "cosmic" }, loopback = { "127.0.0.1" }, requires = { "unix_socket" } }

--- What the client's run came to, once it has.
local record Ran
  mut value: Child.Result?
end

--- The requests a server saw, as "target @host" joined by "|".
local record Seen
  mut text: string
end

--- Serves on a socket file in `tmp` while the program runs `client` as a
--- script, given the socket's path as its argument, and returns what the
--- client printed and the requests the server saw, each target with its Host.
local function across(tmp: string, client: string): string, string
  local script = tmp .. "/client.tl"
  assert(Fs.write(script, client))
  local seen: Seen = { text = "" }
  local ran: Ran = { value = nil }
  assert(Server.serve{
    listeners = { Net.unix(tmp .. "/s.sock") },
    on_stop = function(_: Net.Server) end,
    -- A body past its limit is answered unread, by a 413.
    body_limit = function(req: Server.Request): integer?
      return if req.path == "/refused" then 100 else 64 << 20 end
    end,
    handle = function(req: Server.Request): Server.Reply
      seen.text = seen.text .. (if seen.text == "" then "" else "|" end) .. req.target .. " @" .. (req.headers["host"] or "")
      if req.path == "/moved" then
        return { status = 302, headers = { Location = "/final" } }
      end
      -- Back as it comes: neither end holds it all.
      if req.path == "/echo" then return { status = 200, body = req.body } end
      if req.path == "/count" then
        return { status = 200, body = tostring(#assert(Stream.read_all(req.body))) }
      end
      return { status = 200, body = "body of " .. req.path }
    end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local started = Test.cosmic({ "--standalone", script, assert(Array.at(addresses, 1).path) },
        { stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
      ran.value = assert(Child.run(started.argv, started.options))
      server:stop()
    end,
  })
  local result_value = ran.value
  assert(result_value ~= nil, "the server never became ready")
  assert(result_value.code == 0, tostring(result_value.code) .. " " .. tostring(result_value.stderr))
  return assert(result_value.stdout), seen.text
end

--- The URL gives the request line and the Host; the socket file is where
--- the bytes go, so a host that names nothing is never looked up.
local function test_a_request_goes_over_the_socket_with_the_urls_host(tmp: string)
  local said, seen = across(tmp, [[
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
return function(argv: {string}): integer
  local versions: {Http.Version} = { "1.1", "2" }
  for _, version in ipairs(versions) do
    local got = assert(Http.get("http://files.test:8080/hello?x=" .. version, { timeout_ns = Clock.seconds(60),
      via = Net.unix((argv[1] or "")), version = version }))
    local _, _ = Fs.put(Fs.stdout, tostring(got.status) .. " " .. got.body .. "\n")
  end
  return 0
end
]])
  assert(said == ("200 body of /hello\n"):rep(2), said)
  assert(seen == "/hello?x=1.1 @files.test:8080|/hello?x=2 @files.test:8080", seen)
end

--- A caller that is no task sends a body larger than the socket holds
--- while it reads the response: the server takes no more of an echo until
--- its answer is read, and a 413 that leaves the body unread is heard.
local function test_a_large_body_goes_while_the_response_is_read(tmp: string)
  local said, seen = across(tmp, [[
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
local Stream = require("cosmic.stream")
return function(argv: {string}): integer
  local via = Net.unix((argv[1] or ""))
  local body = ("0123456789abcdef"):rep(512 * 1024)
  local counted = assert(Http.request("POST", "http://files.test/count", { timeout_ns = Clock.seconds(30), via = via, body = body }))
  local echoed <close>: Http.Response = assert(Http.open("http://files.test/echo",
    { timeout_ns = Clock.seconds(30), via = via, method = "POST", body = body }))
  local back = assert(Stream.read_all(echoed))
  local refused = assert(Http.request("POST", "http://files.test/refused", { timeout_ns = Clock.seconds(30), via = via, body = body }))
  local _, _ = Fs.put(Fs.stdout, table.concat({ counted.body, tostring(back == body), tostring(refused.status) }, " "))
  return 0
end
]])
  assert(said == "8388608 true 413", said)
  assert(seen == "/count @files.test|/echo @files.test", seen)
end

--- A connection to the socket is kept for the next request over it, not
--- for one over another socket, and is made again once the server closed it.
local function test_a_connection_to_the_socket_is_kept(tmp: string)
  local accepted: mut {string: integer} = { a = 0, b = 0 }
  Poll.within(function()
    local serving: mut {Poll.Task} = {}
    for _, name in ipairs({ "a", "b" }) do
      local listener = assert(Net.listen(Net.unix(tmp .. "/" .. name .. ".sock")))
      serving[#serving + 1] = Poll.spawn(function()
        local held <close>: Net.Listener = listener
        while true do
          local conn = held:accept()
          if conn == nil then return end
          local n = accepted[name]! + 1
          accepted[name] = n
          local open <close>: Net.Conn = conn
          -- Two requests a connection, then it closes.
          for _ = 1, 2 do
            local head = open:read()
            if head == nil or head == false then break end
            assert(open:write("HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n" .. name))
          end
        end
      end)
    end
    local function ask(name: string)
      local got = assert(Http.get("http://files.test/", { timeout_ns = Clock.seconds(10), via = Net.unix(tmp .. "/" .. name .. ".sock") }))
      assert(got.body == name, got.body)
    end
    ask("a")
    ask("b")
    ask("a")
    assert(accepted["a"] == 1 and accepted["b"] == 1, tostring(accepted["a"]) .. " " .. tostring(accepted["b"]))
    ask("a")
    assert(accepted["a"] == 2, tostring(accepted["a"]))
    for _, task in ipairs(serving) do
      task:cancel()
    end
  end)
end

--- A redirect would lead anywhere the socket's server does not serve, so
--- `via` returns it instead of following it, until `follow = true` asks;
--- then it goes through the same socket.
local function test_a_redirect_is_not_followed_over_the_socket_unless_asked(tmp: string)
  local said, seen = across(tmp, [[
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
return function(argv: {string}): integer
  local via = Net.unix((argv[1] or ""))
  local moved = assert(Http.get("http://files.test/moved", { timeout_ns = Clock.seconds(60), via = via }))
  local followed = assert(Http.get("http://files.test/moved", { timeout_ns = Clock.seconds(60), via = via, follow = true }))
  local _, _ = Fs.put(Fs.stdout, table.concat({
    tostring(moved.status) .. " " .. (moved.headers["location"] or "") .. " " .. moved.body,
    tostring(followed.status) .. " " .. followed.body,
  }, "\n"))
  return 0
end
]])
  assert(said == "302 /final \n200 body of /final", said)
  assert(seen == "/moved @files.test|/moved @files.test|/final @files.test",
    seen)
end

--- A client script's lines: a download's destination is `out` beside the
--- socket, and what a download wrote there is read back and printed.
local download_prelude = [[
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
local function destination(sock: string): string
  return (sock:gsub("/s%.sock$", "/out"))
end
]]

--- `open` takes the same `via`: the URL gives the request line and the
--- Host, and the body streams from the socket's server.
local function test_open_streams_a_body_over_the_socket(tmp: string)
  local said, seen = across(tmp, [[
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
local Stream = require("cosmic.stream")
return function(argv: {string}): integer
  local response = assert(Http.open("http://files.test:8080/streamed?y=2", { timeout_ns = Clock.seconds(60), via = Net.unix((argv[1] or "")) }))
  local body = assert(Stream.read_all(response))
  local _, _ = response:close()
  local _, _ = Fs.put(Fs.stdout, tostring(response.status) .. " " .. body)
  return 0
end
]])
  assert(said == "200 body of /streamed", said)
  assert(seen == "/streamed?y=2 @files.test:8080", seen)
end

--- `open`, like `get`, returns a redirect rather than following it.
local function test_open_does_not_follow_a_redirect_over_the_socket(tmp: string)
  local said, seen = across(tmp, [[
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
return function(argv: {string}): integer
  local response = assert(Http.open("http://files.test/moved", { timeout_ns = Clock.seconds(60), via = Net.unix((argv[1] or "")) }))
  local _, _ = response:close()
  local _, _ = Fs.put(Fs.stdout, tostring(response.status) .. " " .. (response.headers["location"] or ""))
  return 0
end
]])
  assert(said == "302 /final", said)
  assert(seen == "/moved @files.test", seen)
end

--- `download` writes the served body to its file, asking the socket's
--- server for the URL's path with the URL's host.
local function test_download_writes_the_body_it_fetched_over_the_socket(tmp: string)
  local said, seen = across(tmp, download_prelude .. [[
return function(argv: {string}): integer
  local dest = destination((argv[1] or ""))
  local ok, why = Http.download("http://files.test:8080/pkg.tar?z=3", dest, { timeout_ns = Clock.seconds(60), via = Net.unix((argv[1] or "")) })
  assert(ok, why)
  local _, _ = Fs.put(Fs.stdout, (assert(Fs.read(dest))))
  return 0
end
]])
  assert(said == "body of /pkg.tar", said)
  assert(seen == "/pkg.tar?z=3 @files.test:8080", seen)
end

--- A download is of the first response: over `via` a 3xx is not followed,
--- so it is not a 2xx and fails with its status, leaving no file; with
--- `follow = true` the redirect goes through the same socket and the
--- final body is written.
local function test_a_download_over_the_socket_fails_on_a_redirect_unless_asked_to_follow(tmp: string)
  local said, seen = across(tmp, download_prelude .. [[
return function(argv: {string}): integer
  local via = Net.unix((argv[1] or ""))
  local dest = destination((argv[1] or ""))
  local ok, why = Http.download("http://files.test/moved", dest, { timeout_ns = Clock.seconds(60), via = via })
  local lines = {
    tostring(ok) .. " " .. tostring(why) .. " " .. (if ok then "" else why.kind .. " " .. tostring(why.code) end),
    "exists " .. tostring(assert(Fs.status(dest)).exists),
  }
  local followed, followed_why = Http.download("http://files.test/moved", dest, { timeout_ns = Clock.seconds(60), via = via, follow = true })
  assert(followed, tostring(followed_why))
  lines[#lines + 1] = (assert(Fs.read(dest)))
  local _, _ = Fs.put(Fs.stdout, table.concat(lines, "\n"))
  return 0
end
]])
  assert(said == "nil http://files.test/moved: HTTP 302 library 302\nexists false\nbody of /final", said)
  assert(seen == "/moved @files.test|/moved @files.test|/final @files.test", seen)
end

--- A request over a socket that cannot be connected to names the socket
--- path and why, as [`Net.connect`] says it, and no `host:port` of the
--- URL, which a reader would take for a TCP port the request never uses.
local function test_a_connect_failure_names_the_socket_and_the_reason(tmp: string)
  local missing = tmp .. "/none.sock"
  local _, why = Http.get("http://authd.local/", { timeout_ns = Clock.seconds(60), via = Net.unix(missing) })
  assert(tostring(why) == "http: cannot connect to unix socket: " .. missing .. ": No such file or directory", tostring(why))
  assert(not tostring(why):find(":80", 1, true), why)

  local plain = tmp .. "/plain"
  assert(Fs.write(plain, "not a socket"))
  local _, refused = Http.request("POST", "http://authd.local:8080/", { timeout_ns = Clock.seconds(60), via = Net.unix(plain), body = "x" })
  -- The errno for connecting to a file that is no socket differs by host.
  assert(tostring(refused):find("http: cannot connect to unix socket: " .. plain .. ": ", 1, true) == 1, tostring(refused))
  assert(not tostring(refused):find(":8080", 1, true), refused)
  assert(Fs.remove(plain))
end

--- Has `serve` answer each connection to a socket file, by its number,
--- while the program runs `client` as a script that is no task, and
--- returns what the client printed.
local function against(tmp: string, serve: function(conn: Net.Conn, n: integer), client: string): string
  local script = tmp .. "/client.tl"
  assert(Fs.write(script, client))
  local said = ""
  Poll.within(function()
    local listener <close>: Net.Listener = assert(Net.listen(Net.unix(tmp .. "/s.sock")))
    local tasks: mut {Poll.Task} = {}
    tasks[1] = Poll.spawn(function()
      local n = 0
      while true do
        local conn = listener:accept()
        if conn == nil then return end
        n = n + 1
        local number = n
        local task = Poll.spawn(function()
          local open <close>: Net.Conn = conn
          open:set_timeout(Clock.seconds(20))
          serve(open, number)
        end)
        tasks[#tasks + 1] = task
      end
    end)
    local started = Test.cosmic({ "--standalone", script, tmp .. "/s.sock" },
      { stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
    local ran = assert(Child.run(started.argv, started.options))
    assert(ran.code == 0, tostring(ran.stderr))
    said = assert(ran.stdout)
    for _, task in ipairs(tasks) do
      task:cancel()
    end
  end)
  return said
end

--- Reads `conn` to the end of a request's head, and returns how many
--- bytes of its body came with it.
local function past_head(conn: Net.Conn): integer
  local text = ""
  while true do
    local _, last = text:find("\r\n\r\n", 1, true)
    if last ~= nil then return #text - last end
    local chunk = conn:read()
    if chunk == nil or chunk == false then return 0 end
    text = text .. chunk
  end
end

--- Reads `conn` until its peer ends it.
local function ended(conn: Net.Conn)
  while true do
    local chunk = conn:read()
    if chunk == nil or chunk == false then return end
  end
end

--- A server that takes a request before it has read all of it gets the
--- rest, in a task or outside one; one that takes only part of it before
--- it closes did not take the request.
local function test_a_body_goes_whole_though_the_answer_came_first(tmp: string)
  local got: mut {integer} = {}
  local said = against(tmp, function(conn: Net.Conn, n: integer)
    local count = past_head(conn)
    assert(conn:write("HTTP/1.1 202 Accepted\r\nConnection: close\r\nContent-Length: 2\r\n\r\nok"))
    if n == 3 then
      local _, _ = Clock.sleep(Clock.ms(100))
      return
    end
    while count < (4 << 20) do
      local chunk = conn:read()
      if chunk == nil or chunk == false then break end
      count = count + #chunk
    end
    got[#got + 1] = count
  end, [[
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
return function(argv: {string}): integer
  local body = ("x"):rep(4 << 20)
  local lines: mut {string} = {}
  local function post()
    local got, why = Http.request("POST", "http://files.test/", { timeout_ns = Clock.seconds(20), via = Net.unix((argv[1] or "")), body = body })
    local line = if got ~= nil then tostring(got.status) .. " " .. got.body else why.message end
    lines[#lines + 1] = line
  end
  post()
  Poll.run(post)
  post()
  local _, _ = Fs.put(Fs.stdout, table.concat(lines, "|"))
  return 0
end
]])
  assert(#got == 2 and got[1] == (4 << 20) and got[2] == (4 << 20), tostring(got[1]) .. " " .. tostring(got[2]))
  assert(said:find("^202 ok|202 ok|http: the connection to files.test port 80 failed: the server answered, and took only part") ~= nil, said)
end

--- A refusal with no length, from a server that closes with the body
--- unread, is heard: the reset that follows is its end.
local function test_a_refusal_that_ends_in_a_reset_is_heard(tmp: string)
  local said = against(tmp, function(conn: Net.Conn, _: integer)
    local _ = past_head(conn)
    assert(conn:write("HTTP/1.1 413 Content Too Large\r\nConnection: close\r\n\r\nno"))
  end, [[
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
return function(argv: {string}): integer
  local got = assert(Http.request("POST", "http://files.test/",
    { timeout_ns = Clock.seconds(20), via = Net.unix((argv[1] or "")), body = ("x"):rep(3 << 20) }))
  local _, _ = Fs.put(Fs.stdout, tostring(got.status) .. " " .. got.body)
  return 0
end
]])
  assert(said == "413 no", said)
end

--- A signal the caller's guard caught ends a read that waits, and leaves
--- the response to read on; one caught already keeps a request from being
--- sent, over a kept connection too.
local function test_a_caught_signal_ends_a_call_and_not_the_response(tmp: string)
  local heads = 0
  local said = against(tmp, function(conn: Net.Conn, _: integer)
    local head = conn:read()
    assert(head ~= nil and head ~= false)
    local pid = assert(math.tointeger(tonumber(head:match("^GET /(%d+) "))))
    heads = heads + 1
    assert(conn:write("HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nab"))
    -- Once the client waits in its second read.
    assert(Clock.sleep(Clock.ms(300)))
    assert(sys.kill(pid, sys.SIGINT))
    assert(Clock.sleep(Clock.ms(300)))
    assert(conn:write("cd"))
    local more = conn:read()
    if more ~= nil and more ~= false then heads = heads + 1 end
  end, [[
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
local Signal = require("cosmic.signal")
local sys = require("cosmic.sys")
return function(argv: {string}): integer
  local via = Net.unix((argv[1] or ""))
  local got <close>: Http.Response = assert(Http.open("http://files.test/" .. tostring(sys.getpid()), { timeout_ns = Clock.seconds(20), via = via }))
  local guard = assert(Signal.guard())
  local first = got:read()
  local none, why = got:read()
  assert(guard:release())
  local rest = got:read()
  local over = got:read()
  local second = assert(Signal.guard())
  assert(sys.kill(sys.getpid(), sys.SIGINT))
  local unsent, refused = Http.request("POST", "http://files.test/", { timeout_ns = Clock.seconds(20), via = via, body = "x" })
  assert(second:release())
  local _, _ = Fs.put(Fs.stdout, table.concat({ tostring(first), tostring(none), tostring(why), tostring(rest), tostring(over),
    tostring(unsent), tostring(refused) }, " "))
  return 0
end
]])
  assert(said == "ab nil interrupted cd false nil interrupted", said)
  assert(heads == 1, tostring(heads))
end

--- A body whose Reader failed fails the request, though the server
--- answered with a refusal or a redirect; and a small body the server never took is no
--- success, as a large one is not.
local function test_an_answer_does_not_hide_a_body_that_did_not_go(tmp: string)
  local said = against(tmp, function(conn: Net.Conn, n: integer)
    if n < 3 then
      local _ = past_head(conn)
      assert(conn:write(if n == 1 then "HTTP/1.1 413 No\r\n\r\npart"
        else "HTTP/1.1 303 See Other\r\nLocation: /ok\r\nContent-Length: 4\r\n\r\nhi" end))
      -- Until the client ends it.
      ended(conn)
      return
    end
    assert(conn:write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"))
    local _, _ = conn:close()
    assert(Fs.write(tmp .. "/closed", ""))
  end, [[
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local class Broken is Stream.Reader
  mut n: integer
  skip?: function(Broken, n: integer): (true) | (nil, Failure)
  function read(self, _?: integer): (string | false) | (nil, Failure)
    self.n = self.n + 1
    if self.n == 1 then return "abc" end
    local _, _ = Clock.sleep(Clock.ms(200))
    return nil, Failure.new("disk broke")
  end
  function close(self): (true) | (nil, Failure) return true end
end
return function(argv: {string}): integer
  local via = Net.unix((argv[1] or ""))
  Poll.run(function()
    local lines: mut {string} = {}
    for _ = 1, 2 do
      local body: Broken = { n = 0, skip = nil }
      local got, broke = Http.request("POST", "http://files.test/",
        { timeout_ns = Clock.seconds(20), via = via, body = body, follow = true })
      lines[#lines + 1] = tostring(got)
      lines[#lines + 1] = tostring(broke)
    end
    local b, untaken = Http.request("POST", "http://files.test/", { timeout_ns = Clock.seconds(20), body = ("x"):rep(60000),
      dial = function(_: string, _: integer): (Net.Conn) | (nil, Failure)
        local conn, why = Net.connect(via)
        if conn == nil then return nil, why end
        -- The server closes first.
        while not assert(Fs.status(((argv[1] or ""):gsub("s%.sock$", "closed")))).exists do
          local _, _ = Clock.sleep(Clock.ms(10))
        end
        return conn
      end })
    local _, _ = Fs.put(Fs.stdout, table.concat(lines, "|") .. "|" .. tostring(b) .. "|" .. tostring(untaken))
  end)
  return 0
end
]])
  local broke = "nil|http: cannot read the request's body: disk broke|"
  assert(said == broke .. broke .. "nil|" ..
      "http: the connection to files.test port 80 failed: the server answered, and took only part of the request's body", said)
end

--- A signal that comes as the rest of a body goes leaves the response to
--- read on; and a response opened in a run is read outside it as any
--- other: a signal caught already refuses the read, and spoils nothing.
local function test_a_signal_is_the_readers_wherever_the_request_was_sent(tmp: string)
  local said = against(tmp, function(conn: Net.Conn, n: integer)
    if n == 1 then
      local head = conn:read()
      assert(conn:write("HTTP/1.1 202 Accepted\r\nConnection: close\r\nContent-Length: 2\r\n\r\nok"))
      local pid = assert(math.tointeger(tonumber((tostring(head):match("^POST /(%d+) ")))))
      while not assert(Fs.status(tmp .. "/guarded")).exists do assert(Clock.sleep(Clock.ms(10))) end
      -- Once the client waits in its second read.
      assert(Clock.sleep(Clock.ms(200)))
      assert(sys.kill(pid, sys.SIGINT))
      while not assert(Fs.status(tmp .. "/heard")).exists do assert(Clock.sleep(Clock.ms(10))) end
      ended(conn)
      return
    end
    local _ = past_head(conn)
    assert(conn:write("HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nabcd"))
    local _, _ = conn:read()
  end, [[
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Signal = require("cosmic.signal")
local sys = require("cosmic.sys")
return function(argv: {string}): integer
  local via = Net.unix((argv[1] or ""))
  local got <close>: Http.Response = assert(Http.open("http://files.test/" .. tostring(sys.getpid()),
    { timeout_ns = Clock.seconds(20), via = via, method = "POST", body = ("x"):rep(4 << 20) }))
  local guard = assert(Signal.guard())
  local dir = (argv[1] or ""):gsub("s%.sock$", "")
  assert(Fs.write(dir .. "guarded", ""))
  local first = got:read()
  local none, why = got:read()
  assert(Fs.write(dir .. "heard", ""))
  assert(guard:release())
  local over = got:read()
  local opened: Http.Response? = nil
  Poll.run(function() opened = assert(Http.open("http://files.test/", { timeout_ns = Clock.seconds(20), via = via })) end)
  local kept = assert(opened)
  local second = assert(Signal.guard())
  assert(sys.kill(sys.getpid(), sys.SIGINT))
  local unread, refused = kept:read()
  assert(second:release())
  local text = kept:read()
  local _, _ = kept:close()
  local _, _ = Fs.put(Fs.stdout, table.concat({ tostring(first), tostring(none), tostring(why), tostring(over),
    tostring(unread), tostring(refused), tostring(text) }, " "))
  return 0
end
]])
  assert(said == "ok nil interrupted false nil interrupted abcd", said)
end
