--- The cases for a host of the page (doc/guides/host.md), which plays the page and a Unix socket. Two tests run them: one
--- for `cosmic machine --page`, and one for the host in Python.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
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

local record Cases
  --- Starts a host with these words after its name.
  type Start = function(words: {string}, options: Child.Options): Child.Handle
  --- The file of what a page says to the socket `computer`, and of the answers.
  GOLDEN: string
end

Cases.GOLDEN = "testdata/machine_page/computer.txt"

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
  socket?: string
  services?: {string}
end

--- Starts a host in `tmp` and runs `does` with it. The `sh` of a page is `cosmic sh`, and a script uses only the
--- commands that `cosmic sh` has: programs of the system differ, as `wc` does on macOS. So PATH is `tmp`/bin alone.
local function with(host: Cases.Start, tmp: string, options: Options, does: function(page: Page))
  local env = Test.environment()
  env["HOME"], env["XDG_CONFIG_HOME"], env["PATH"] = tmp, nil, tmp .. "/bin"
  local taken = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local port = assert(taken.address.port)
  assert(taken:close())
  local how: Child.Options = { env = env, cwd = tmp, stdout = "stream", ends_with_parent = true, timeout_ns = Clock.seconds(60) }
  local words: mut {string} = { "--page", tostring(port), "--site", options.site or "http://localhost:1" }
  local socket = options.socket
  if socket ~= nil then
    words[#words + 1] = "--socket"
    words[#words + 1] = socket
  end
  for _, service in ipairs(options.services or {}) do
    words[#words + 1] = "--service"
    words[#words + 1] = service
  end
  local process = host(words, how)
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

--- Returns the names of the sockets.
local function names(page: Page, headers: {string: string}): string
  local got = assert(Json.decode_object(ask(page, "GET", "/sockets", headers).body))
  local all: mut {string} = {}
  for _, name in ipairs(assert(Json.array_of(got["sockets"]))) do
    all[#all + 1] = tostring(name)
  end
  return table.concat(all, " ")
end

--- Opens the socket `name` as the page does.
local function open(page: Page, name: string, headers: {string: string}, origin?: string, kind?: string): (WebSocket.Socket) | (nil, Failure)
  local own = "localhost:" .. tostring(page.port)
  local conn = assert(Net.connect(Net.tcp("127.0.0.1", page.port)))
  return WebSocket.client(conn, own, "/" .. (kind or "sockets") .. "/" .. name, { headers = headers, origin = origin or ("http://" .. own) })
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
function Cases.signs_in(host: Cases.Start, tmp: string)
  with(host, tmp, {}, function(page)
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
    assert(names(page, headers) == "computer")
    Poll.run(function()
      assert(open(page, "computer", {}) == nil, "no cookie")
      assert(open(page, "computer", headers, "http://localhost:1") == nil, "a page at another port")
      assert(open(page, "none", headers) == nil)
    end)
    assert(ask(page, "GET", "/", { host = "127.0.0.1:" .. tostring(page.port) }).headers["location"] == origin .. "/")
  end)
end

--- Sends `lines` to the socket `computer`, and returns what it says until `last` is there, or a program has ended. Each
--- line is `eof`, `error`, `exit` and the status, or the number of an output and its bytes. The outputs have no order
--- between them, so they come by number, each whole.
local function told(socket: WebSocket.Socket, lines: string, last?: string): string
  if lines ~= "" then assert(socket:send(lines, "binary")) end
  local bytes = ""
  while bytes:find(last or '"exit".*\n') == nil do
    bytes = bytes .. assert(socket:receive(Clock.seconds(30))).data
  end
  local all: mut {string} = {}
  local outputs: mut {integer: string} = {}
  local function flush()
    for fd = 1, 2 do
      local output = outputs[fd]
      if output ~= nil then
        local line = tostring(fd) .. " " .. assert(Json.encode(output))
        all[#all + 1] = line
      end
      outputs[fd] = nil
    end
  end
  for line in bytes:gmatch("[^\n]+") do
    local event = assert(Json.decode_object(line))
    local output = Json.string_of(event["output"])
    if output ~= nil then
      local fd = assert(Json.integer_of(event["fd"]))
      assert(fd == 1 or fd == 2, line)
      outputs[fd] = (outputs[fd] or "") .. assert(Codec.unbase64(output))
    else
      flush()
      local said = if event["eof"] == true then "eof" elseif event["error"] ~= nil then "error" else "exit " .. tostring(event["exit"]) end
      all[#all + 1] = said
    end
  end
  flush()
  return table.concat(all, "\n")
end

--- Returns `golden` with the answers that `host` gives now. Lines that begin with `> ` go to the socket together, and
--- the answers stand under them. Lines that begin with `#` say what follows. A signal waits until the program has said
--- something: before that, it can end a program that only starts cosmic, and `/bin/sh` tells of it.
function Cases.answers(host: Cases.Start, tmp: string, golden: string): string
  local out: mut {string} = {}
  with(host, tmp, {}, function(page)
    local headers = sign_in(page)
    Poll.run(function()
      local socket = assert(open(page, "computer", headers))
      local sent = ""
      local function finish(last?: string)
        if sent == "" then return end
        local answers = told(socket, sent, last)
        out[#out + 1] = answers
        sent = ""
      end
      for line in golden:gmatch("([^\n]*)\n") do
        local words = line:match("^> (.*)$")
        if words ~= nil then
          if words:find('"signal"', 1, true) ~= nil then finish('"output"') end
          sent = sent .. words .. "\n"
          out[#out + 1] = line
        elseif line == "" or line:sub(1, 1) == "#" then
          finish()
          out[#out + 1] = line
        end
      end
      finish()
      assert(socket:close())
    end)
  end)
  return table.concat(out, "\n") .. "\n"
end

--- The socket `computer` starts programs of this computer and ends them, with the answers of the golden file.
function Cases.serves_a_machine(host: Cases.Start, tmp: string)
  local golden = assert(Fs.read(Cases.GOLDEN))
  assert(golden:find("\nexit 3\n", 1, true) ~= nil, "the golden file has no answers")
  local now = Cases.answers(host, tmp, golden)
  assert(now == golden, "the answers are not those of " .. Cases.GOLDEN ..
      ". Write them again with `bin/cosmic cmd/cosmic/machine_page_golden.tl`, and read the diff. Now:\n" .. now)
end

--- A program ends before the socket that started it.
function Cases.ends_its_program_first(host: Cases.Start, tmp: string)
  with(host, tmp, {}, function(page)
    local headers = sign_in(page)
    Poll.run(function()
      local socket = assert(open(page, "computer", headers))
      local start = assert(Json.encode({ id = "2", start = { words = { "sh", "-c", "sleep 30" } } }))
      assert(socket:send('{"id":"1","input":"aGVs"}\n' .. start .. "\n", "binary"))
      assert(socket:send("", "binary"))
      assert(heard(socket):find('"exit"', 1, true) ~= nil, "the program ends before the socket does")
      assert(socket:close())
    end)
  end)
end

--- The programs of a page end when it goes away without a word, and when the host ends, also one that a shell started and
--- that takes no SIGTERM.
function Cases.no_program_outlives_its_page(host: Cases.Start, tmp: string)
  with(host, tmp, {}, function(page)
    local headers = sign_in(page)
    -- Starts a program that adds to the file `name` all the time.
    local function start(socket: WebSocket.Socket, name: string)
      local script = "trap '' TERM; echo > " .. name .. "; echo up; while :; do echo; sleep 0.05; done >> " .. name
      local line = assert(Json.encode({ id = "1", start = { words = { "sh", "-c", script } } }))
      assert(told(socket, line .. "\n", '"output".*\n') == '1 "up\\n"')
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
      error("the program runs yet")
    end
    Poll.run(function()
      local conn: Net.Conn = assert(Net.connect(Net.tcp("127.0.0.1", page.port)))
      local own = "localhost:" .. tostring(page.port)
      local gone = assert(WebSocket.client(conn, own, "/sockets/computer", { headers = headers, origin = "http://" .. own }))
      start(gone, "first")
      assert(conn:close())
      ends("first")
      start(assert(open(page, "computer", headers)), "last")
      -- The terminal of the host closes.
      local _, _ = page.process:stop(sys.SIGHUP)
      ends("last")
    end)
  end)
end

--- A browser can cut a message into frames, with a ping between two of them.
function Cases.joins_frames(host: Cases.Start, tmp: string)
  with(host, tmp, {}, function(page)
    local headers = sign_in(page)
    Poll.run(function()
      local conn = assert(Net.connect(Net.tcp("127.0.0.1", page.port)))
      local own = "localhost:" .. tostring(page.port)
      local socket = assert(WebSocket.client(conn, own, "/sockets/computer", { headers = headers, origin = "http://" .. own }))
      -- The mask of each frame is 0.
      local function frame(head: integer, bytes: string)
        assert(conn:write(string.char(head, 0x80 + #bytes) .. "\0\0\0\0" .. bytes))
      end
      frame(0x02, '{"id":"1","start":')
      frame(0x89, "")
      frame(0x00, '{"words":["sh","-c","exit 5"]}}\n')
      -- This part is empty, and the message is not.
      frame(0x80, "")
      assert(told(socket, "") == "exit 5")
      assert(socket:close())
    end)
  end)
end

--- An empty key is refused, because it would then need no code.
function Cases.needs_a_key(host: Cases.Start, tmp: string)
  with(host, tmp, {}, function(page)
    for _, key in ipairs({ "", '"key":"",', '"key":null,' }) do
      assert(ask(page, "POST", "/sign-in", {}, ('{%s"code":"%s"}'):format(key, page.code)).status == 400, key)
    end
    assert(Fs.stat(page.home .. "/.config/cosmic/page-keys") == nil)
  end)
end

--- The page connects to a Unix socket by its path.
function Cases.connects(host: Cases.Start, tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/build.sock"
  local listener = assert(Net.listen(Net.unix(path)))
  with(host, tmp, {}, function(page)
    local headers = sign_in(page)
    Poll.run(function()
      local socket = assert(open(page, "computer", headers))
      Poll.spawn(function()
        local conn = assert(listener:accept(Clock.seconds(30)))
        assert(conn:write("hi"))
        assert(conn:shutdown("write"))
        assert(assert(Stream.read_all(conn)) == "hel")
        assert(conn:close())
      end)
      local start = assert(Json.encode({ id = "c", connect = path }))
      local all = told(socket, start .. '\n{"id":"c","input":"aGVs"}\n{"id":"c","eof":true}\n')
      assert(all == '1 "hi"\neof\nexit 0', all)
      assert(socket:send(start .. "\n", "binary"))
      -- macOS does not give a listener a connection that closed before.
      local conn = assert(listener:accept(Clock.seconds(30)))
      all = told(socket, '{"id":"c","signal":15}\n')
      assert(all:find("exit 0$") ~= nil, all)
      assert(conn:read() == false)
      assert(conn:close())
      all = told(socket, assert(Json.encode({ id = "c", connect = path .. ".none" })) .. "\n")
      assert(all == "error\nexit 126", all)
      assert(socket:close())
    end)
  end)
  assert(listener:close())
end

--- The bytes of a Unix socket reach the page, and the end of each direction does too.
function Cases.carries_a_socket(host: Cases.Start, tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/echo.sock"
  local listener = assert(Net.listen(Net.unix(path)))
  with(host, tmp, { socket = path }, function(page)
    local headers = sign_in(page)
    assert(names(page, headers) == "computer echo")
    Poll.run(function()
      Poll.spawn(function()
        local conn = assert(listener:accept(Clock.seconds(30)))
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

--- A page that goes away ends the connection of its socket, also if the other end is silent. A reply
--- arrives whole from one that takes no more bytes.
function Cases.either_end_goes_away(host: Cases.Start, tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/my end.sock"
  local listener = assert(Net.listen(Net.unix(path)))
  with(host, tmp, { socket = path }, function(page)
    local headers = sign_in(page)
    Poll.run(function()
      local half = assert(open(page, "my%20end", headers))
      local silent = assert(listener:accept(Clock.seconds(30)))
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

      local quick = assert(open(page, "my%20end", headers))
      local slow = assert(listener:accept(Clock.seconds(30)))
      assert(quick:send(("z"):rep(3000000), "binary"))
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
      assert(last:send("late", "binary"))
      assert(Clock.sleep(Clock.ms(200)))
      assert(#heard(last) == 100000)
      assert(assert(last:receive(Clock.seconds(30))).kind == "close")
    end)
  end)
  assert(listener:close())
end

--- A page that goes away also ends the connection to a program that takes no bytes.
function Cases.nobody_takes_the_bytes(host: Cases.Start, tmp: string, kind?: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/my end.sock"
  local listener = assert(Net.listen(Net.unix(path)))
  with(host, tmp, if kind == "services" then { services = { path } } else { socket = path } end, function(page)
    local headers = sign_in(page)
    Poll.run(function()
      local full = assert(open(page, "my%20end", headers, nil, kind))
      local busy = assert(listener:accept(Clock.seconds(30)))
      -- The head of a long write, for a service.
      assert(full:send(string.pack("<I4BI2", 3000000, ninep.Twrite, 1) .. ("x"):rep(3000000 - 7), "binary"))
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

--- A signal ends the command while the page has a socket open.
function Cases.ends_with_an_open_socket(host: Cases.Start, tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/echo.sock"
  local listener = assert(Net.listen(Net.unix(path)))
  with(host, tmp, { socket = path }, function(page)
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

--- Attaches to the service `name` as the user `root`, and returns what asks it more.
local function attached(page: Page, name: string, headers: {string: string}): function(frame: string): ninep.Message
  local socket = assert(open(page, name, headers, nil, "services"))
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
  return says
end

--- Reads the file `name` of a service.
local function text_of(says: function(frame: string): ninep.Message, name: string): string
  assert(says(ninep.walk(1, 1, 2, { name })).type == ninep.Rwalk)
  assert(says(ninep.encode(ninep.Tlopen, 1, { 2, 0 })).type == ninep.Rlopen)
  local text = says(ninep.encode(ninep.Tread, 1, { 2, 0, 1000 })):str(1)
  assert(says(ninep.encode(ninep.Tclunk, 1, { 2 })).type == ninep.Rclunk)
  return text
end

--- A page that is signed in has the services that the host was started with, and no other. Each learns the session of its
--- caller, whatever name the page gives. One that starts later is there then.
function Cases.gives_the_named_services(host: Cases.Start, tmp: string)
  unix_socket.skip_if_refused(tmp)
  local function names_of(page: Page, headers: {string: string}): string
    return ask(page, "GET", "/services", headers).body
  end
  with(host, tmp, {}, function(page)
    local headers = sign_in(page)
    assert(names_of(page, headers) == '{"services":[]}', names_of(page, headers))
    Poll.run(function()
      for _, name in ipairs({ "cmd", "unix", "notes", "computer" }) do
        assert(open(page, name, headers, nil, "services") == nil, name)
      end
    end)
  end)
  local path = tmp .. "/my notes.sock"
  with(host, tmp, { services = { path, "/cmd", "/net/unix" } }, function(page)
    assert(ask(page, "GET", "/services", {}).status == 401)
    local headers, others = sign_in(page), sign_in(page)
    assert(names_of(page, headers) == '{"services":["cmd","my notes","unix"]}', names_of(page, headers))
    Poll.run(function()
      for _, name in ipairs({ "cmd", "my%20notes" }) do
        assert(open(page, name, {}, nil, "services") == nil, "no cookie")
        assert(open(page, name, headers, "http://localhost:1", "services") == nil, "a page at another port")
      end
      local early = assert(open(page, "my%20notes", headers, nil, "services"))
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
      local last = assert(open(page, "my%20notes", headers, nil, "services"))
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

--- Any other path is a file of the site.
function Cases.gives_the_site(host: Cases.Start, tmp: string)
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
      with(host, tmp, { site = site .. "/" }, function(page)
        local got = ask(page, "GET", "/a/b.css?x=1", {})
        assert(got.status == 200 and got.body == "file /a/b.css?x=1" and got.headers["content-type"] == "text/css", got.body)
        local moved = ask(page, "GET", "/old", {})
        assert(moved.status == 302 and moved.headers["location"] == "/new", "a redirect is for the page")
      end)
    end)
  end })
end

return Cases
