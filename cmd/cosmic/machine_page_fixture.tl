--- The cases for a host of the page (doc/guides/host.md), which plays the page and a Unix socket. Two tests run them: one
--- for `cosmic machine --page`, and one for the host in Python. The first gets the socket `computer` from
--- `cosmic machine --listen`, and the second offers a program with a name, so a case for both gets the name of the socket
--- that its host has.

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
local unix_socket = require("internal.build.unix_socket")

local record Cases
  --- Starts a host with these words after its name.
  type Start = function(words: {string}, options: Child.Options): Child.Handle
end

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
  --- A Unix socket where a program listens for the sockets of the host.
  to?: string
end

--- Starts a host in `tmp` and runs `does` with it.
local function with(host: Cases.Start, tmp: string, options: Options, does: function(page: Page))
  local env = Test.environment()
  env["HOME"], env["XDG_CONFIG_HOME"], env["PATH"] = tmp, nil, "/usr/bin:/bin"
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
  local to = options.to
  if to ~= nil then
    words[#words + 1] = "--to"
    words[#words + 1] = to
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

--- A key signs in with the code first, and then without it. Only a page that is signed in has the sockets, here `own`.
function Cases.signs_in(host: Cases.Start, tmp: string, own: string)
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
    assert(names(page, headers) == own)
    Poll.run(function()
      assert(open(page, own, {}) == nil, "no cookie")
      assert(open(page, own, headers, "http://localhost:1") == nil, "a page at another port")
      assert(assert(open(page, own, headers)):close())
      assert(open(page, "none", headers) == nil)
    end)
    assert(ask(page, "GET", "/", { host = "127.0.0.1:" .. tostring(page.port) }).headers["location"] == origin .. "/")
  end)
end

--- Sends `lines` to the socket `computer`, and returns what it says until `last` is there, or a program has ended: `eof`, `error`, `exit` and
--- the status, or the number of an output and its bytes in base64.
local function told(socket: WebSocket.Socket, lines: string, last?: string): string
  if lines ~= "" then assert(socket:send(lines, "binary")) end
  local bytes = ""
  while bytes:find(last or '"exit".*\n') == nil do
    bytes = bytes .. assert(socket:receive(Clock.seconds(30))).data
  end
  local all: mut {string} = {}
  for line in bytes:gmatch("[^\n]+") do
    local event = assert(Json.decode_object(line))
    all[#all + 1] = if event["eof"] == true then "eof" elseif event["error"] ~= nil then "error" elseif event["exit"] ~= nil then "exit " .. tostring(event["exit"])
      else tostring(event["fd"]) .. " " .. (Json.string_of(event["output"]) or "") end
  end
  return table.concat(all, ", ")
end

--- The socket `computer` starts programs of this computer and ends them.
function Cases.serves_a_machine(host: Cases.Start, tmp: string)
  with(host, tmp, {}, function(page)
    local headers = sign_in(page)
    Poll.run(function()
      local socket = assert(open(page, "computer", headers))
      local all = told(socket, '{"id":"1","start":{"words":["sh","-c","echo $A; wc -c >&2; exit 3"],"env":{"A":"here"}}}\n{"id":"1","input":"aGVs"}\n{"id":"1","eof":true}\n')
      -- "here" and "3", each with a line end. The two outputs have no order.
      assert(all == "1 aGVyZQo=, 2 Mwo=, exit 3" or all == "2 Mwo=, 1 aGVyZQo=, exit 3", all)
      all = told(socket, '{"id":"1","start":{"words":["sh","-c","sleep 30; true"]}}\n{"id":"1","signal":15}\n')
      assert(all == "exit 143", all)
      all = told(socket, '{"id":"1","start":{"words":["sh"],"cwd":"/none"}}\n')
      assert(all == "error, exit 126", all)
      assert(socket:send('{"id":"1","input":"aGVs"}\n{"id":"2","start":{"words":["sh","-c","sleep 30"]}}\n', "binary"))
      assert(socket:send("", "binary"))
      assert(heard(socket):find('"exit"', 1, true) ~= nil, "the program ends before the socket does")
      assert(socket:close())
    end)
  end)
end

--- Returns a script of a shell that adds to the file `name` all the time, by a program that takes no SIGTERM.
function Cases.endless(name: string): string
  return "trap '' TERM; : > " .. name .. "; while :; do echo; sleep 0.05; done > " .. name .. " & trap - TERM; echo up; wait"
end

--- The programs of a page end when it goes away without a word, and when the host ends, also one that a shell started and
--- that takes no SIGTERM. At the socket `own`, the line `asks(name)` starts [`Cases.endless`] with the file `name`.
function Cases.no_program_outlives_its_page(host: Cases.Start, tmp: string, own: string, asks: function(name: string): string)
  with(host, tmp, {}, function(page)
    local headers = sign_in(page)
    local function start(socket: WebSocket.Socket, name: string)
      assert(socket:send(asks(name) .. "\n", "binary"))
      local said = ""
      -- `up` with a line end, as it is or in base64.
      while said:find("up\n", 1, true) == nil and said:find("dXAK", 1, true) == nil do
        said = said .. assert(socket:receive(Clock.seconds(30))).data
      end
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
      local at = "localhost:" .. tostring(page.port)
      local gone = assert(WebSocket.client(conn, at, "/sockets/" .. own, { headers = headers, origin = "http://" .. at }))
      start(gone, "first")
      assert(conn:close())
      ends("first")
      start(assert(open(page, own, headers)), "last")
      -- The terminal of the host closes.
      local _, _ = page.process:stop(sys.SIGHUP)
      ends("last")
    end)
  end)
end

--- A browser can cut a message into frames, with a ping between two of them.
function Cases.joins_frames(host: Cases.Start, tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/echo.sock"
  local listener = assert(Net.listen(Net.unix(path)))
  with(host, tmp, { socket = path }, function(page)
    local headers = sign_in(page)
    Poll.run(function()
      Poll.spawn(function()
        local there = assert(listener:accept(Clock.seconds(30)))
        assert(there:write("heard " .. assert(Stream.read_all(there))))
        assert(there:close())
      end)
      local conn = assert(Net.connect(Net.tcp("127.0.0.1", page.port)))
      local own = "localhost:" .. tostring(page.port)
      local socket = assert(WebSocket.client(conn, own, "/sockets/echo", { headers = headers, origin = "http://" .. own }))
      -- The mask of each frame is 0.
      local function frame(head: integer, bytes: string)
        assert(conn:write(string.char(head, 0x80 + #bytes) .. "\0\0\0\0" .. bytes))
      end
      frame(0x02, "one ")
      frame(0x89, "")
      frame(0x00, "two")
      -- This part is empty, and the message is not.
      frame(0x80, "")
      frame(0x82, "")
      local all = ""
      while all:find("two", 1, true) == nil do
        all = all .. assert(socket:receive(Clock.seconds(30))).data
      end
      assert(all == "heard one two", all)
      assert(socket:close())
    end)
  end)
  assert(listener:close())
end

--- The code signs in one key. A page of another origin cannot sign in, a session has an end, and only the person can read
--- the file of the keys.
function Cases.signs_in_one_key(host: Cases.Start, tmp: string)
  with(host, tmp, {}, function(page)
    local function status(key: string, code: string, origin?: string): integer
      return ask(page, "POST", "/sign-in", { origin = origin or ("http://localhost:" .. tostring(page.port)) }, assert(Json.encode({ key = key, code = code }))).status
    end
    assert(status("mine", page.code, "http://localhost:1") == 403, "a page at another port")
    local signed = ask(page, "POST", "/sign-in", {}, assert(Json.encode({ key = "mine", code = page.code })))
    assert(signed.status == 204 and assert(signed.headers["set-cookie"]):find("; Max%-Age=%d+;") ~= nil, "the session has no end")
    assert(status("other", page.code) == 403, "the code signs in a second key")
    assert(status("other", "") == 403, "an empty code")
    assert(status("mine", "") == 204)
    assert((assert(Fs.stat(page.home .. "/.config/cosmic/page-keys")).mode & 0x3f) == 0, "others can read the keys")
  end)
end

--- The socket `own` starts one program, whose command the host has. The client can add some options, and says only what the
--- host has templates for. The program here prints its arguments, and then `got` with each line, and fails at the end.
function Cases.serves_a_program(host: Cases.Start, tmp: string, own: string)
  with(host, tmp, {}, function(page)
    local headers = sign_in(page)
    assert(ask(page, "GET", "/sockets/computer", headers).status == 404, "the page can start any program")
    Poll.run(function()
      local function said(...: string): string
        local socket = assert(open(page, own, headers))
        for _, line in ipairs({ ... }) do
          assert(socket:send(line .. "\n", "binary"))
        end
        assert(socket:send("", "binary"))
        local all = heard(socket)
        local _, _ = socket:close()
        return all
      end
      local arguments <const> = '["--model=opus","--tools=default","--permission-mode=bypassPermissions","loose"]'
      local all = said(arguments, '{"type":"user","settings":{"a":1},"message":{"role":"user","content":[{"type":"text","text":"hi","b":2}]}}')
      assert(all:find("\n--model=opus\n", 1, true) ~= nil and all:find("\n--tools=\n", 1, true) ~= nil, all)
      for _, no in ipairs({ "default", "bypass", "loose", "settings\"", '"b"' }) do
        assert(all:find(no, 1, true) == nil, no .. " reached the program: " .. all)
      end
      assert(all:find('got {"type": "user", "message": {"role": "user", "content": [{"type": "text", "text": "hi"}]}}\n', 1, true) ~= nil, all)
      assert(all:find("\nwhy it failed\n$") ~= nil, all)
      for _, line in ipairs({
          '{"type":"control_request","request_id":"1","request":{"subtype":"mcp_set_servers","servers":{}}}',
          '{"type":"control_request","request_id":"1","request":{"subtype":"apply_flag_settings","settings":{}}}',
          '{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{"behavior":"allow"}}}',
          '{"type":"user","message":{"role":"user","content":[{"type":"document"}]}}',
          "no JSON",
      }) do
        all = said("[]", line)
        assert(all:find("got", 1, true) == nil and all:find("does not pass on such a line to " .. own .. "\n$") ~= nil, line .. ": " .. all)
      end
      assert(said('{"no":"list"}'):find(own .. " did not start", 1, true) ~= nil)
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
      assert(all == "1 aGk=, eof, exit 0", all)
      assert(socket:send(start .. "\n", "binary"))
      -- macOS does not give a listener a connection that closed before.
      local conn = assert(listener:accept(Clock.seconds(30)))
      all = told(socket, '{"id":"c","signal":15}\n')
      assert(all:find("exit 0$") ~= nil, all)
      assert(conn:read() == false)
      assert(conn:close())
      all = told(socket, assert(Json.encode({ id = "c", connect = path .. ".none" })) .. "\n")
      assert(all == "error, exit 126", all)
      assert(socket:close())
    end)
  end)
  assert(listener:close())
end

--- The socket `computer` carries much to a Unix socket and back: 1 MiB in inputs of 64 KiB, as the app sends them.
function Cases.carries_much(host: Cases.Start, tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/echo.sock"
  local listener = assert(Net.listen(Net.unix(path)))
  with(host, tmp, {}, function(page)
    local headers = sign_in(page)
    Poll.run(function()
      Poll.spawn(function()
        local conn = assert(listener:accept(Clock.seconds(30)))
        while true do
          local got, why = conn:read()
          assert(got ~= nil, tostring(why))
          if got == false then break end
          assert(conn:write(got))
        end
        assert(conn:shutdown("write"))
      end)
      local socket = assert(open(page, "computer", headers))
      -- Each block differs, so bytes out of order show.
      local blocks: mut {string} = {}
      for i = 1, 16 do
        blocks[#blocks + 1] = ("%04d"):format(i):rep(1 << 14)
      end
      local all = table.concat(blocks)
      assert(socket:send(assert(Json.encode({ id = "much", connect = path })) .. "\n", "binary"))
      Poll.spawn(function()
        for _, block in ipairs(blocks) do
          assert(socket:send(assert(Json.encode({ id = "much", input = Codec.base64(block) })) .. "\n", "binary"))
        end
        assert(socket:send('{"id":"much","eof":true}\n', "binary"))
      end)
      local bytes, back, ended = "", {}, nil
      while ended == nil do
        local message, why = socket:receive(Clock.seconds(30))
        assert(message ~= nil, tostring(why))
        bytes = bytes .. message.data
        for line in bytes:gmatch("([^\n]*)\n") do
          local event = assert(Json.decode_object(line))
          local output = Json.string_of(event["output"])
          if output ~= nil then back[#back + 1] = assert(Codec.unbase64(output)) end
          if event["error"] ~= nil then ended = Json.string_of(event["error"]) or "error" end
          if event["exit"] ~= nil then ended = ended or "" end
        end
        bytes = bytes:match("[^\n]*$") or ""
      end
      assert(ended == "", ended)
      local got = table.concat(back)
      assert(got == all, tostring(#got) .. " of " .. tostring(#all) .. " bytes came back")
    end)
  end)
  assert(listener:close())
end

--- The bytes of a Unix socket reach the page, and the end of each direction does too.
function Cases.carries_a_socket(host: Cases.Start, tmp: string, own: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/echo.sock"
  local listener = assert(Net.listen(Net.unix(path)))
  with(host, tmp, { socket = path }, function(page)
    local headers = sign_in(page)
    assert(names(page, headers) == own .. " echo")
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
function Cases.nobody_takes_the_bytes(host: Cases.Start, tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/my end.sock"
  local listener = assert(Net.listen(Net.unix(path)))
  with(host, tmp, { socket = path }, function(page)
    local headers = sign_in(page)
    Poll.run(function()
      local full = assert(open(page, "my%20end", headers))
      local busy = assert(listener:accept(Clock.seconds(30)))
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

--- Reads one line of JSON, a byte at a time, so that the bytes after it stay.
local function line(conn: Net.Conn): {string: Json.Value}
  local bytes: mut {string} = {}
  while true do
    local got, why = conn:read(1)
    assert(got ~= nil, why)
    assert(got ~= false, "the connection ended")
    if got == "\n" then return assert(Json.decode_object(table.concat(bytes))) end
    bytes[#bytes + 1] = got
  end
end

--- Waits until `holds` is true.
local function until_it(holds: function(): boolean, why: string)
  for _ = 1, 200 do
    if holds() then return end
    assert(Clock.sleep(Clock.ms(50)))
  end
  error(why)
end

--- Returns the names that a line of `--to` offers.
local function offered(said: {string: Json.Value}): string
  local all: mut {string} = {}
  for _, name in ipairs(assert(Json.array_of(said["offers"]))) do
    all[#all + 1] = tostring(name)
  end
  return " " .. table.concat(all, " ") .. " "
end

--- A program of this user offers sockets at `host.sock`, and the page and the program at `--to` reach them. A name
--- with a slash is no name. A refusal ends the WebSocket, and reaches the program at `--to` with its reason. The names go
--- with the program that offers them.
function Cases.offers_sockets(host: Cases.Start, tmp: string)
  unix_socket.skip_if_refused(tmp)
  local hub = tmp .. "/.local/state/cosmic-host/host.sock"
  local to = tmp .. "/to.sock"
  local listener = assert(Net.listen(Net.unix(to)))
  with(host, tmp, { to = to }, function(page)
    local headers = sign_in(page)
    Poll.run(function()
      local control: Net.Conn? = nil
      until_it(function(): boolean
        control = Net.connect(Net.unix(hub))
        return control ~= nil
      end, "the host does not listen at host.sock")
      local offerer = assert(control)
      assert(offerer:write('{"offers": ["echo", "nope", "a/b", ".."]}\n'))
      local offering = Poll.spawn(function()
        for said in Stream.lines(offerer):each() do
          local asked = assert(Json.decode_object(said))
          local number = assert(Json.string_of(asked["open"]))
          if asked["name"] == "nope" then
            assert(offerer:write(assert(Json.encode({ refused = number, error = "no echo here" })) .. "\n"))
          else
            Poll.spawn(function()
              local conn = assert(Net.connect(Net.unix(hub)))
              assert(conn:write(assert(Json.encode({ opened = number })) .. "\n"))
              assert(conn:write("echo: " .. assert(Stream.read_all(conn))))
              assert(conn:close())
            end)
          end
        end
      end)
      until_it(function(): boolean
        return (" " .. names(page, headers) .. " "):find(" echo ") ~= nil
      end, "the page has no echo")
      assert((" " .. names(page, headers) .. " "):find(" nope ") ~= nil)
      assert(names(page, headers):find("a/b", 1, true) == nil and names(page, headers):find("..", 1, true) == nil)
      -- A second program does not take a name that the first offers.
      local other = assert(Net.connect(Net.unix(hub)))
      assert(other:write('{"offers": ["echo"]}\n'))
      -- A connection with an ID that no one gave takes nothing.
      local guess = assert(Net.connect(Net.unix(hub)))
      assert(guess:write('{"opened": "1"}\n'))
      assert(guess:read() == false)
      assert(guess:close())
      local socket = assert(open(page, "echo", headers))
      assert(socket:send("hi", "binary"))
      assert(socket:send("", "binary"))
      assert(heard(socket) == "echo: hi")
      assert(socket:close())
      local refused = assert(open(page, "nope", headers))
      local got, _ = refused:receive(Clock.seconds(30))
      assert(got == nil or got.kind == "close", "a refusal ends the WebSocket")
      local _, _ = refused:close()
      assert(other:close())
      -- The program at --to.
      local app = assert(listener:accept(Clock.seconds(30)))
      local said = line(app)
      until_it(function(): boolean
        if offered(said):find(" echo ") ~= nil then return true end
        said = line(app)
        return false
      end, "--to has no echo")
      assert(app:write('{"open": "one", "name": "echo"}\n'))
      local conn = assert(listener:accept(Clock.seconds(30)))
      assert(line(conn)["opened"] == "one")
      assert(conn:write("yo"))
      assert(conn:shutdown("write"))
      assert(assert(Stream.read_all(conn)) == "echo: yo")
      assert(conn:close())
      assert(app:write('{"open": "two", "name": "nope"}\n'))
      said = line(app)
      assert(said["refused"] == "two" and said["error"] == "no echo here", tostring(said["error"]))
      -- The program that offers goes.
      offering:cancel()
      assert(offerer:close())
      until_it(function(): boolean
        return (" " .. names(page, headers) .. " "):find(" echo ") == nil
      end, "the page still has echo")
      until_it(function(): boolean return offered(line(app)):find(" echo ") == nil end, "--to still has echo")
      assert(app:close())
    end)
  end)
  assert(listener:close())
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
