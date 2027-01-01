--- [`Server.serve`] on the worker's own loopback: a
--- client here writes a request's bytes as given and reads the reply as
--- sent, so what the server does on the wire is what is checked.

local Bench = require("cosmic.bench")
local HeldClock = require("cosmic.clock.testing")
local Clock = require("cosmic.clock")
local Compress = require("cosmic.compress")
local Failure = require("cosmic.failure")
local Http = require("cosmic.http")
local Server = require("cosmic.http.server")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local Connection = require("internal.cosmic.connection")

Test.policy{ loopback = { "127.0.0.1" } }

--- A reply as a client read it.
local record Got
  status: integer
  --- By lowercased name.
  headers: {string:string}
  body: string
end

--- A client of the server: its connection, and what it has read and
--- not yet taken.
local class Peer
  conn: Net.Conn
  mut buf: string

  function __close(self)
    local _, _ = self.conn:close()
  end
end

local function peer(address: Net.Address): Peer
  local conn = assert(Net.connect(address, { timeout_ns = Clock.seconds(5) }))
  local made: Peer = { conn = conn, buf = "" }
  return made
end

--- Reads more into `p.buf`: false at the connection's end.
local function more(p: Peer): boolean
  local piece, why = p.conn:read()
  assert(piece ~= nil, "reading: " .. tostring(why))
  if piece == false then
    return false
  end
  p.buf = p.buf .. piece
  return true
end

--- The next `n` bytes.
local function bytes(p: Peer, n: integer): string
  while #p.buf < n do assert(more(p), "the connection ended within a body") end
  local out = p.buf:sub(1, n)
  p.buf = p.buf:sub(n + 1)
  return out
end

--- The next line, without its CRLF.
local function line(p: Peer): string
  while not p.buf:find("\r\n", 1, true) do assert(more(p), "the connection ended within a line") end
  local at = assert(p.buf:find("\r\n", 1, true))
  local out = p.buf:sub(1, at - 1)
  p.buf = p.buf:sub(at + 2)
  return out
end

--- The next reply, to a request of `method` ("GET" when nil).
local function reply(p: Peer, method?: string): Got
  local status_line = line(p)
  local status = math.tointeger(tonumber(status_line:match("^HTTP/1%.1 (%d%d%d) ")))
  assert(status ~= nil, "status line: " .. status_line)
  local headers: mut {string:string} = {}
  while true do
    local text = line(p)
    if text == "" then break end
    local name, value = text:match("^([^:]+): (.*)$")
    assert(name ~= nil and value ~= nil, "header line: " .. text)
    assert(headers[name:lower()] == nil, "repeated header " .. name)
    headers[name:lower()] = value
  end
  local body = ""
  if method == "HEAD" or status < 200 or status == 204 or status == 304 then
    body = ""
  elseif headers["content-length"] ~= nil then
    body = bytes(p, assert(math.tointeger(tonumber(headers["content-length"]))))
  elseif headers["transfer-encoding"] == "chunked" then
    local parts: mut {string} = {}
    while true do
      local size = assert(math.tointeger(tonumber(line(p), 16)))
      if size == 0 then break end
      parts[#parts + 1] = bytes(p, size)
      assert(line(p) == "")
    end
    assert(line(p) == "")
    body = table.concat(parts)
  else
    while more(p) do end
    body, p.buf = p.buf, ""
  end
  return { status = status, headers = headers, body = body }
end

--- Whether the server has closed the connection, all it sent read.
local function ended(p: Peer): boolean
  if p.buf ~= "" then return false end
  local piece, _ = p.conn:read()
  return piece == false
end

--- Whether the connection has ended with nothing more sent to read,
--- by an end of stream or a reset: a server closing with part of a body
--- unread may do either.
local function vanished(p: Peer): boolean
  if p.buf ~= "" then return false end
  local piece, _ = p.conn:read()
  return piece == nil or piece == false
end

local function send(p: Peer, data: string)
  assert(p.conn:write(data))
end

--- The fields of a [`Server.ServeSpec`] that a test changes: `serving` supplies the rest.
local record Tuning
  limits?: Server.Limits
  timeout_ns?: integer
  grace_ns?: integer
  idle_ns?: integer
  head_ns?: integer
  body_ns?: integer
  compress?: boolean | Server.Compression
  on_stop?: function(server: Net.Server)
  body_limit?: function(req: Server.Request): integer?
  refuse?: function(req: Server.Request): Server.Reply
  on_start?: function(): (true) | (nil, Failure)
end

--- Runs a server of `handle` (and `tuning`'s fields) on the loopback
--- at a port the kernel chooses, running `client` with its address once it listens,
--- and stops it once `client` returns. Returns what went to on_error.
local function troubles_of(handle: function(Server.Request): Server.Reply,
                           client: function(Net.Address), tuning?: Tuning): {string}
  local chosen: Tuning = tuning or {}
  return assert(Server.serving({
    handle = handle,
    limits = chosen.limits,
    timeout_ns = chosen.timeout_ns,
    grace_ns = chosen.grace_ns,
    idle_ns = chosen.idle_ns,
    head_ns = chosen.head_ns,
    body_ns = chosen.body_ns,
    compress = chosen.compress,
    on_stop = chosen.on_stop,
    body_limit = chosen.body_limit, refuse = chosen.refuse,
    on_start = chosen.on_start,
  }, function(address: Net.Address) client(address) end))
end

--- Serves as [`troubles_of`] does, and fails the test where anything went to on_error: a raise after a correct reply
--- shows nowhere else.
local function serving(handle: function(Server.Request): Server.Reply,
                       client: function(Net.Address), tuning?: Tuning)
  local troubles = troubles_of(handle, client, tuning)
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

--- Returns, for each request, its method, path and query.
local function echo(req: Server.Request): Server.Reply
  local body = assert(Stream.read_all(req.body))
  return { status = 200, headers = { ["Content-Type"] = "text/plain" },
    body = req.method .. " " .. req.path .. " " .. req.query .. " " .. body }
end

--- The `i`th trouble the server reported.
local function trouble_at(troubles: {string}, i: integer): string
  local found = troubles[i]
  assert(found, "expected trouble " .. tostring(i))
  return found
end

local function get(path: string, extra?: string): string
  return "GET " .. path .. " HTTP/1.1\r\nHost: test\r\n" .. (extra or "") .. "\r\n"
end

--- What the client raises ends the server at once, a request still in flight with it, and is raised again with the
--- errors the server had, here the handler's own; a client that returns gets those errors back.
local function test_serving_raises_what_its_client_raised_with_the_servers_errors()
  local spec: Server.ServeSpec = { handle = function(req: Server.Request): Server.Reply
    if req.path == "/slow" then
      local _, _ = Clock.sleep(Clock.seconds(30))
      return { status = 204 }
    end
    error("the handler's own cause")
  end }
  local started = Clock.monotonic_ns()
  local ok, why: boolean, any = pcall(function()
    local _, _ = Server.serving(spec, function(address: Net.Address)
      local base = "http://127.0.0.1:" .. tostring(assert(address.port))
      local _, _ = Http.request("GET", base .. "/slow", { timeout_ns = Clock.ms(100) })
      local got = assert(Http.request("GET", base .. "/", { timeout_ns = Clock.seconds(5) }))
      assert(got.status == 200, "the client failed")
    end)
  end)
  local said = tostring(why)
  assert(not ok and said:find("the client failed", 1, true) ~= nil and said:find("traceback", 1, true) ~= nil, said)
  assert(said:find("the handler's own cause", 1, true) ~= nil, said)
  assert(Clock.monotonic_ns() - started < Clock.seconds(20), "the server waited for the request in flight")
  local raised = { "a table" }
  local _, same = pcall(function()
    local _, _ = Server.serving(spec, function(_: Net.Address) error(raised) end)
  end)
  assert(rawequal(same, raised), "a value raised that is not a string is raised again as it is")
  local troubles = assert(Server.serving(spec, function(address: Net.Address)
    local got = assert(Http.request("GET", "http://127.0.0.1:" .. tostring(assert(address.port)) .. "/",
      { timeout_ns = Clock.seconds(5) }))
    assert(got.status == 500)
  end))
  assert(#troubles == 1 and troubles[1]:find("the handler's own cause", 1, true) ~= nil, table.concat(troubles, "|"))
end

--- Requests pipelined in one write get their replies in order on one
--- connection, which stays open for another after them; each reply
--- carries a Date and its Content-Length, and no Connection header.
local function test_pipelined_requests_are_answered_in_order_on_one_connection()
  serving(echo, function(address: Net.Address)
    local p <close> = peer(address)
    send(p, get("/a?x=1") .. get("/b") ..
        "PUT /c HTTP/1.1\r\nHost: test\r\nContent-Length: 3\r\n\r\nabc")
    local first, second, third = reply(p), reply(p), reply(p)
    assert(first.status == 200 and first.body == "GET /a x=1 ", first.body)
    assert(second.body == "GET /b  ", second.body)
    assert(third.body == "PUT /c  abc", third.body)
    assert(first.headers["content-length"] == tostring(#first.body))
    local date = assert(first.headers["date"], "expected a Date header")
    assert(date:find(" GMT$") ~= nil, date)
    assert(first.headers["connection"] == nil)
    assert(first.headers["content-type"] == "text/plain")
    send(p, get("/d"))
    assert(reply(p).body == "GET /d  ")
  end)
end

--- `Connection: close` from the client, `close` in a reply, and an
--- HTTP/1.0 request each end the connection after their reply, which
--- says so.
local function test_a_connection_closes_where_either_side_asks()
  serving(function(req: Server.Request): Server.Reply
    return { status = 200, body = "ok", close = req.path == "/bye" }
  end, function(address: Net.Address)
    for _, request in ipairs({ get("/", "Connection: close\r\n"), get("/bye"),
        "GET / HTTP/1.0\r\n\r\n" }) do
      local p <close> = peer(address)
      send(p, request .. get("/never"))
      local got = reply(p)
      assert(got.status == 200 and got.body == "ok")
      assert(got.headers["connection"] == "close", request)
      assert(ended(p), request)
    end
  end)
end

--- A body that notes whether it was read and closed.
local class Watched is Stream.Reader
  mut read_from: boolean
  mut closed: boolean

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    self.read_from = true
    return false
  end

  function close(self): (true) | (nil, Failure)
    self.closed = true
    return true
  end
end

--- A HEAD gets the head a GET would have, its
--- Content-Length included, and no body: the next reply on the
--- connection follows at once. A Reader body is closed unread.
local function test_head_is_answered_with_no_body()
  local watched: Watched = { read_from = false, closed = false, skip = nil }
  serving(function(req: Server.Request): Server.Reply
    if req.path == "/reader" then return { status = 200, body = watched, length = 42 } end
    return { status = 200, body = "hello" }
  end, function(address: Net.Address)
    local p <close> = peer(address)
    send(p, "HEAD / HTTP/1.1\r\nHost: test\r\n\r\n" .. "HEAD /reader HTTP/1.1\r\nHost: test\r\n\r\n" ..
        get("/"))
    local head = reply(p, "HEAD")
    assert(head.status == 200 and head.headers["content-length"] == "5")
    local of_reader = reply(p, "HEAD")
    assert(of_reader.headers["content-length"] == "42")
    local after = reply(p)
    assert(after.body == "hello", after.body)
  end)
  assert(watched.closed and not watched.read_from)
end

--- A chunked request body is decoded, its extensions and trailers
--- dropped; a Reader reply without a length goes chunked to HTTP/1.1,
--- and to HTTP/1.0 until the connection closes.
local function test_chunked_bodies_both_ways()
  serving(function(req: Server.Request): Server.Reply
    if req.path == "/stream" then
      return { status = 200, body = Stream.from_string(string.rep("z", 70000)) }
    end
    local body = assert(Stream.read_all(req.body))
    assert(req.length == nil)
    return { status = 200, body = body }
  end, function(address: Net.Address)
    local p <close> = peer(address)
    send(p, "POST / HTTP/1.1\r\nHost: test\r\nTransfer-Encoding: chunked\r\n\r\n" ..
        "5;name=value\r\nhello\r\n1\r\n \r\n5\r\nworld\r\n0\r\nTrailer: x\r\n\r\n")
    local echoed = reply(p)
    assert(echoed.body == "hello world", echoed.body)
    send(p, get("/stream"))
    local streamed = reply(p)
    assert(streamed.headers["transfer-encoding"] == "chunked")
    assert(streamed.headers["content-length"] == nil)
    assert(streamed.body == string.rep("z", 70000))
    local old <close> = peer(address)
    send(old, "GET /stream HTTP/1.0\r\n\r\n")
    local whole = reply(old)
    assert(whole.headers["transfer-encoding"] == nil and whole.headers["connection"] == "close")
    assert(whole.body == string.rep("z", 70000), tostring(#whole.body))
  end)
end

--- A streamed reply goes out as it is written: ten chunked replies one
--- after another on one connection take a few milliseconds. With Nagle's
--- algorithm on, each reply's body would wait for the client's delayed
--- ACK, about 40 ms on Linux, and ten would take some 400 ms.
local function test_streamed_replies_on_one_connection_are_not_held_back()
  serving(function(_: Server.Request): Server.Reply
    return { status = 200, headers = { ["Content-Type"] = "text/plain" }, body = Stream.from_string("streamed\n") }
  end, function(address: Net.Address)
    local p <close> = peer(address)
    local began = Clock.monotonic_ns()
    for _ = 1, 10 do
      send(p, get("/s"))
      local got = reply(p)
      assert(got.headers["transfer-encoding"] == "chunked" and got.body == "streamed\n", got.body)
    end
    local took = Clock.monotonic_ns() - began
    assert(took < Clock.ms(300), ("ten streamed replies took %d ms"):format(took // Clock.ms(1)))
  end)
end

--- `Expect: 100-continue` gets `100 Continue` when the handler
--- first reads the body, and only then; a declared body past the
--- limit is refused at once, with no 100; and a handler that never
--- reads it closes the connection after its reply, since the client
--- may never send it.
local function test_100_continue()
  serving(function(req: Server.Request): Server.Reply
    if req.path == "/ignore" then return { status = 200, body = "ignored" } end
    return { status = 200, body = assert(Stream.read_all(req.body)) }
  end, function(address: Net.Address)
    local p <close> = peer(address)
    send(p, "PUT / HTTP/1.1\r\nHost: test\r\nExpect: 100-continue\r\nContent-Length: 4\r\n\r\n")
    assert(line(p) == "HTTP/1.1 100 Continue")
    assert(line(p) == "")
    send(p, "data")
    assert(reply(p).body == "data")
    local big <close> = peer(address)
    send(big, "PUT / HTTP/1.1\r\nHost: test\r\nExpect: 100-continue\r\nContent-Length: 2000000\r\n\r\n")
    local refused = reply(big)
    assert(refused.status == 413 and refused.headers["connection"] == "close")
    local ignored <close> = peer(address)
    send(ignored, "PUT /ignore HTTP/1.1\r\nHost: test\r\nExpect: 100-continue\r\nContent-Length: 4\r\n\r\n")
    local got = reply(ignored)
    assert(got.status == 200 and got.body == "ignored")
    assert(got.headers["connection"] == "close")
  end)
end

--- Each limit is held: a head past head_bytes is 431, a Content-Length
--- past body_bytes 413 before the handler runs, a chunked body past it
--- 413 once read -- the handler's assert on the read reported nowhere
--- -- and a connection past `connections` waits until one closes.
local function test_each_limit_is_answered()
  local _time <close> = HeldClock.hold()
  local handled: integer = 0
  serving(function(req: Server.Request): Server.Reply
    handled = handled + 1
    return { status = 200, body = assert(Stream.read_all(req.body)) }
  end, function(address: Net.Address)
    local long <close> = peer(address)
    send(long, get("/", "X-Long: " .. string.rep("a", 2000) .. "\r\n"))
    local got = reply(long)
    assert(got.status == 431 and got.headers["connection"] == "close", tostring(got.status))
    assert(ended(long))
    local big <close> = peer(address)
    send(big, "PUT / HTTP/1.1\r\nHost: test\r\nContent-Length: 101\r\n\r\n")
    assert(reply(big).status == 413)
    local chunked <close> = peer(address)
    send(chunked, "PUT / HTTP/1.1\r\nHost: test\r\nTransfer-Encoding: chunked\r\n\r\n" ..
        "50\r\n" .. string.rep("x", 80) .. "\r\n50\r\n" .. string.rep("y", 80) .. "\r\n0\r\n\r\n")
    local over = reply(chunked)
    assert(over.status == 413, tostring(over.status))
    assert(handled == 1, tostring(handled))
    -- One connection at a time: a second waits, with no reply, while the
    -- first is busy (see the test of a full server for one idle).
    local first <close> = peer(address)
    send(first, "PUT / HTTP/1.1\r\nHost: test\r\nContent-Length: 2\r\n\r\n")
    local second <close> = peer(address)
    send(second, get("/"))
    second.conn:set_timeout(Clock.ms(100))
    local nothing, why = second.conn:read()
    assert(nothing == nil and why.kind == "timeout", why)
    second.conn:set_timeout(Clock.seconds(5))
    send(first, "ok")
    assert(reply(first).body == "ok")
    local _, _ = first.conn:close()
    assert(reply(second).status == 200)
  end, { limits = { head_bytes = 1024, body_bytes = 100, connections = 1 } })
end

--- [`body_limit`] sets each route's own limit in place of body_bytes: an
--- upload route takes past it, a form route less, at once by the
--- Content-Length (before 100 Continue) and once past it for a chunked
--- body; a route it gives nil keeps body_bytes. It sees the head (a
--- host it does not raise the limit for keeps body_bytes), and a read of
--- the body there fails.
local function test_body_limit_is_each_routes_own()
  local peeked: mut {string} = {}
  serving(function(req: Server.Request): Server.Reply
    return { status = 200, body = tostring(#assert(Stream.read_all(req.body))) }
  end, function(address: Net.Address)
    local function put(path: string, size: integer, extra?: string): Got
      local p <close> = peer(address)
      send(p, "PUT " .. path .. " HTTP/1.1\r\nHost: test\r\nContent-Length: " .. tostring(size) .. "\r\n" ..
          (extra or "") .. "\r\n")
      if extra == nil then send(p, string.rep("x", size)) end
      return reply(p)
    end
    local up = put("/upload", 500)
    assert(up.status == 200 and up.body == "500", up.body)
    assert(put("/upload", 1001).status == 413)
    assert(put("/form", 11).status == 413)
    assert(put("/form", 10).body == "10")
    assert(put("/other", 101).status == 413)
    assert(put("/other", 100).body == "100")
    -- Refused before the client waiting for 100 Continue sends it.
    local waiting = put("/form", 11, "Expect: 100-continue\r\n")
    assert(waiting.status == 413 and waiting.headers["connection"] == "close")
    local chunked <close> = peer(address)
    send(chunked, "PUT /form HTTP/1.1\r\nHost: test\r\nTransfer-Encoding: chunked\r\n\r\n" ..
        "8\r\n" .. string.rep("x", 8) .. "\r\n8\r\n" .. string.rep("y", 8) .. "\r\n0\r\n\r\n")
    assert(reply(chunked).status == 413)
    local big <close> = peer(address)
    send(big, "PUT /upload HTTP/1.1\r\nHost: test\r\nTransfer-Encoding: chunked\r\n\r\n" ..
        "200\r\n" .. string.rep("x", 512) .. "\r\n0\r\n\r\n")
    assert(reply(big).body == "512")
    -- The head is read with no cap of its own: a Content-Length past any
    -- integer is still held to the route's limit, or body_bytes.
    for _, path in ipairs({ "/upload", "/other" }) do
      local p <close> = peer(address)
      send(p, "PUT " .. path .. " HTTP/1.1\r\nHost: test\r\nContent-Length: 99999999999999999999\r\n\r\n")
      local huge = reply(p)
      assert(huge.status == 413, tostring(huge.status))
    end
    assert(put("/none", 1).status == 413)
    assert(put("/none", 0).body == "0")
    local stranger <close> = peer(address)
    send(stranger, "PUT /upload HTTP/1.1\r\nHost: elsewhere\r\nContent-Length: 101\r\n\r\n")
    assert(reply(stranger).status == 413)
    assert(put("/peek", 50).body == "50")
  end, { limits = { body_bytes = 100 }, body_limit = function(req: Server.Request): integer?
    local path = req.path
    if path == "/peek" then
      local got, why = req.body:read()
      local said = tostring(got) .. " " .. tostring(why)
      peeked[#peeked + 1] = said
      return nil
    end
    if path == "/upload" and req.headers["host"] == "test" then return 1000 end
    if path == "/none" then return 0 end
    if path == "/form" then return 10 end
    return nil
  end })
  assert(#peeked == 1, tostring(#peeked))
  assert(assert(peeked[1]):find("^nil http: body_limit reads no body") ~= nil, peeked[1])
end

--- [`refuse`] answers a Content-Length past the limit, whatever status it gives and with or without a [`body_limit`]; the
--- handler does not run, and the connection closes. One that raises gets 500.
local function test_refuse_answers_a_content_length_past_the_limit()
  local handled = 0
  local watched: Watched = { read_from = false, closed = false, skip = nil }
  local troubles = troubles_of(function(_: Server.Request): Server.Reply
    handled = handled + 1
    return { status = 200 }
  end, function(address: Net.Address)
    local function post(path: string, length: integer): Got
      local p <close> = peer(address)
      send(p, "POST " .. path .. " HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Length: " .. tostring(length) .. "\r\n\r\n")
      return reply(p)
    end
    local said = post("/words", 11)
    assert(said.status == 413 and said.body == "nil http: the body is longer than 10 bytes", said.body)
    assert(said.headers["x-from"] == "app" and said.headers["connection"] == "close")
    assert(post("/elsewhere", 11).status == 308)
    local streamed = post("/reader", 11)
    assert(streamed.status == 413 and watched.read_from)
    assert(post("/raise", 11).status == 500)
    assert(post("/none", 11).status == 500)
    assert(post("/words", 10).status == 200)
  end, { limits = { body_bytes = 10 }, refuse = function(req: Server.Request): Server.Reply
    if req.path == "/raise" then error("no words") end
    if req.path == "/elsewhere" then return { status = 308, headers = { ["Location"] = "/" } } end
    if req.path == "/none" then return { status = 20 } end
    if req.path == "/reader" then
      return { status = 413, body = watched }
    end
    local got, why = req.body:read()
    assert(why == req.body_refused and why ~= nil and why.code == 413)
    return { status = 413, headers = { ["X-From"] = "app" }, body = tostring(got) .. " " .. tostring(why) }
  end })
  -- Asked once the server has stopped: a client has the reply before the server closes what it read it from.
  assert(watched.closed)
  assert(handled == 1, tostring(handled))
  assert(#troubles == 2 and trouble_at(troubles, 1):find("POST /raise: .*no words") ~= nil, table.concat(troubles, "\n"))
end

--- A handler whose read of the body failed words the refusal itself with a reply of the same status; one of another
--- status is replaced by the server's own.
local function test_a_handlers_own_reply_to_a_refused_body_is_sent()
  serving(function(req: Server.Request): Server.Reply
    local _, why = Stream.read_all(req.body)
    assert(why ~= nil)
    return { status = if req.path == "/own" then why.code or 0 else 200 end, body = "handler" }
  end, function(address: Net.Address)
    for path, want in pairs({ ["/own"] = "^handler$", ["/other"] = "^413 Content Too Large: " }) do
      local p <close> = peer(address)
      send(p, "POST " .. path .. " HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n8\r\n12345678\r\n8\r\n")
      send(p, "12345678\r\n0\r\n\r\n")
      local got = reply(p)
      assert(got.status == 413 and got.body:find(want) ~= nil, path .. ": " .. got.body)
      assert(got.headers["connection"] == "close")
    end
    local bad <close> = peer(address)
    send(bad, "POST /own HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n")
    local got = reply(bad)
    assert(got.status == 400 and got.body == "handler", got.body)
  end, { limits = { body_bytes = 10 } })
end

--- A [`body_limit`] that raises, or gives what is no limit, gets 500 and
--- goes to on_error; the handler never runs. A request with no body has
--- nothing to limit, and asks for none.
local function test_body_limit_that_fails_gets_500()
  local handled = 0
  local troubles = troubles_of(function(_req: Server.Request): Server.Reply
    handled = handled + 1
    return { status = 200 }
  end, function(address: Net.Address)
    for _, path in ipairs({ "/raise", "/negative" }) do
      local p <close> = peer(address)
      send(p, "POST " .. path .. " HTTP/1.1\r\nHost: x\r\nContent-Length: 1\r\n\r\nx")
      local got = reply(p)
      assert(got.status == 500 and got.headers["connection"] == "close", tostring(got.status))
    end
    local p <close> = peer(address)
    send(p, get("/raise"))
    assert(reply(p).status == 200)
  end, { body_limit = function(req: Server.Request): integer?
    if req.path == "/raise" then error("no limit here") end
    return -1
  end })
  assert(handled == 1, tostring(handled))
  assert(#troubles == 2, tostring(#troubles))
  assert(trouble_at(troubles, 1):find("POST /raise: body_limit raised: .*no limit here"), troubles[1])
  assert(trouble_at(troubles, 2):find("body_limit returned %-1, not nil or an integer from 0"), troubles[2])
end

--- [`on_start`] runs in a task of the run before the server listens, and
--- may wait there; a Failure it returns stops serve, which returns it,
--- having listened nowhere.
local function test_on_start_runs_before_listening()
  local order: mut {string} = {}
  serving(echo, function(_address: Net.Address)
    order[#order + 1] = "ready"
  end, { on_start = function(): (true) | (nil, Failure)
    assert(Poll.in_task(), "on_start runs in a task")
    assert(Clock.sleep(Clock.ms(10)))
    order[#order + 1] = "start"
    return true
  end })
  assert(table.concat(order, ",") == "start,ready", table.concat(order, ","))
  local listened = false
  local ok, why = Server.serve{
    listeners = { Net.tcp("127.0.0.1", 0) },
    handle = echo,
    on_start = function(): (true) | (nil, Failure) return nil, Failure.new("not ready") end,
    on_listen = function() listened = true end,
  }
  assert(ok == nil and tostring(why) == "not ready", tostring(why))
  assert(not listened)
end

--- `v` as untrusted data: a value reaches `any` as an argument to a parameter declared `any`.
local function untyped(v: any): any
  return v
end

--- A 500 goes out for a handler that raises, or returns what is no reply
--- the server can send, the connection is closed, and the trouble goes
--- to on_error: a raise with its stack.
local function test_a_failing_handler_is_answered_500()
  local bad: {string: any} = {
    ["/nil"] = nil, -- checked: any_use
    ["/owned"] = untyped({ status = 200, headers = { Date = "Thu, 01 Jan 1970 00:00:00 GMT" } }),
    ["/unsent"] = untyped({ status = 200, headers = { ["Content-Length"] = "3" } }),
    ["/mismatch"] = untyped({ status = 200, headers = { ["content-length"] = "4" }, body = "hello" }),
    ["/cr"] = untyped({ status = 200, headers = { ["X-Bad"] = "a\r\nb" } }),
    ["/nocontent"] = untyped({ status = 204, body = "not empty" }),
    ["/interim"] = untyped({ status = 101 }),
    ["/typo"] = { status = 200, header = {} }, -- checked: literal_needs_type
    ["/crlist"] = untyped({ status = 200, headers = { ["Set-Cookie"] = { "a=1", "b=2\r\nX: y" } } }),
    ["/lenlist"] = untyped({ status = 200, headers = { ["Content-Length"] = { "0" } } }),
    ["/datelist"] = untyped({ status = 200, headers = { Date = { "x" } } }),
    ["/numlist"] = untyped({ status = 200, headers = { ["Set-Cookie"] = { 1 } } }),
    ["/numname"] = untyped({ status = 200, headers = { [7] = "x" } }),
    ["/holelist"] = untyped({ status = 200, headers = { ["Set-Cookie"] = { [1] = "a=1", [3] = "b=2" } } }),
    ["/length"] = untyped({ status = 200, length = "3" }),
    ["/close"] = untyped({ status = 200, close = "yes" }),
  }
  local paths = { "/raise", "/nil", "/owned", "/cr", "/nocontent", "/interim", "/typo", "/unsent",
    "/mismatch", "/crlist", "/lenlist", "/datelist", "/numlist", "/numname", "/holelist", "/length", "/close" }
  local troubles = troubles_of(function(req: Server.Request): Server.Reply
    if req.path == "/raise" then error("the handler failed") end
    local answer: any = bad[req.path]
    return answer as Server.Reply -- checked: cast_refused
  end, function(address: Net.Address)
    for _, path in ipairs(paths) do
      local p <close> = peer(address)
      send(p, get(path))
      local got = reply(p)
      assert(got.status == 500, path .. ": " .. tostring(got.status))
      assert(got.headers["connection"] == "close", path)
      assert(ended(p), path)
    end
  end)
  assert(#troubles == #paths, tostring(#troubles))
  assert(trouble_at(troubles, 1):find("http: GET /raise: .*the handler failed") ~= nil, troubles[1])
  assert(trouble_at(troubles, 1):find("stack traceback", 1, true) ~= nil, troubles[1])
  assert(trouble_at(troubles, 2):find("not a Server.Reply", 1, true) ~= nil, troubles[2])
  assert(trouble_at(troubles, 3):find("Date: the server writes it itself", 1, true) ~= nil, troubles[3])
  assert(trouble_at(troubles, 4):find("holds a control byte", 1, true) ~= nil, troubles[4])
  assert(trouble_at(troubles, 5):find("no body goes with status 204", 1, true) ~= nil, troubles[5])
  assert(trouble_at(troubles, 6):find("from 200 to 999", 1, true) ~= nil, troubles[6])
  assert(trouble_at(troubles, 7):find("no field header", 1, true) ~= nil, troubles[7])
  assert(trouble_at(troubles, 8):find("Content-Length is 3, but the reply has no body", 1, true) ~= nil, troubles[8])
  assert(trouble_at(troubles, 9):find("Content-Length is 4, but the body is 5 bytes", 1, true) ~= nil, troubles[9])
  assert(trouble_at(troubles, 10):find("holds a control byte", 1, true) ~= nil, troubles[10])
  assert(trouble_at(troubles, 11):find("one value, not a list", 1, true) ~= nil, troubles[11])
  assert(trouble_at(troubles, 12):find("Date: the server writes it itself", 1, true) ~= nil, troubles[12])
  assert(trouble_at(troubles, 13):find("strings or lists of them", 1, true) ~= nil, troubles[13])
  assert(trouble_at(troubles, 14):find("must map names to strings", 1, true) ~= nil, troubles[14])
  assert(trouble_at(troubles, 14):find("or lists", 1, true) == nil, troubles[14])
  assert(trouble_at(troubles, 15):find("strings or lists of them", 1, true) ~= nil, troubles[15])
  assert(trouble_at(troubles, 16):find("the reply's length must be an integer", 1, true) ~= nil, troubles[16])
  assert(trouble_at(troubles, 17):find("the reply's close must be a boolean", 1, true) ~= nil, troubles[17])
end

--- A handler may give a reply's Content-Length, under any case of its
--- name, as the body's size: it is sent once, the body framed by it. A
--- handler may give a HEAD the size alone, as a Content-Length or a
--- `length` and no body: the size is sent, and no bytes, so the next
--- reply on the connection follows at once.
local function test_a_handler_may_give_the_content_length()
  serving(function(req: Server.Request): Server.Reply
    if req.path == "/match" then
      return { status = 200, headers = { ["content-length"] = "5" }, body = "hello" }
    elseif req.path == "/reader" then
      return { status = 200, headers = { ["CONTENT-LENGTH"] = "3" }, body = Stream.from_string("abc") }
    elseif req.path == "/length" then
      return { status = 200, length = 99 }
    end
    return { status = 200, headers = { ["Content-Type"] = "text/plain", ["Content-Length"] = "1234" } }
  end, function(address: Net.Address)
    local p <close> = peer(address)
    send(p, "HEAD /size HTTP/1.1\r\nHost: test\r\n\r\n" .. "HEAD /length HTTP/1.1\r\nHost: test\r\n\r\n" ..
        "HEAD /match HTTP/1.1\r\nHost: test\r\n\r\n" .. get("/match") .. get("/reader"))
    local size = reply(p, "HEAD")
    assert(size.status == 200 and size.headers["content-length"] == "1234", size.headers["content-length"])
    assert(size.headers["content-type"] == "text/plain")
    local length = reply(p, "HEAD")
    assert(length.status == 200 and length.headers["content-length"] == "99", length.headers["content-length"])
    local head = reply(p, "HEAD")
    assert(head.status == 200 and head.headers["content-length"] == "5", head.headers["content-length"])
    local matched = reply(p)
    assert(matched.status == 200 and matched.body == "hello", matched.body)
    local reader = reply(p)
    assert(reader.status == 200 and reader.body == "abc" and reader.headers["content-length"] == "3")
    assert(reader.headers["transfer-encoding"] == nil)
    assert(p.buf == "", p.buf)
  end)
end

--- A reply's list header reaches the wire as one line per element, in
--- order: two cookies are two Set-Cookie lines, never one joined.
local function test_a_list_header_is_sent_as_one_line_per_element()
  serving(function(_req: Server.Request): Server.Reply
    return { status = 200, headers = { ["Set-Cookie"] = { "a=1", "b=2" } }, body = "ok" }
  end, function(address: Net.Address)
    local p <close> = peer(address)
    send(p, "GET / HTTP/1.1\r\nHost: test\r\nConnection: close\r\n\r\n")
    while more(p) do end
    local first = p.buf:find("\r\nSet-Cookie: a=1\r\n", 1, true)
    local second = p.buf:find("\r\nSet-Cookie: b=2\r\n", 1, true)
    assert(first ~= nil and second ~= nil and first < second, p.buf)
    local _, lines = p.buf:gsub("\r\nSet%-Cookie:", "")
    assert(lines == 2, p.buf)
  end)
end

--- A head sent slower than head_ns gets 408 and its connection closed,
--- however steadily its bytes come, and so does a body that stalls past
--- timeout_ns; a connection idle past idle_ns is closed.
local function test_a_slow_head_and_an_idle_connection_are_closed()
  local _time <close> = HeldClock.hold()
  serving(echo, function(address: Net.Address)
    local slow <close> = peer(address)
    local started = Clock.monotonic_ns()
    local request = get("/")
    for i = 1, #request do
      local wrote, _ = slow.conn:write(request:sub(i, i))
      if not wrote then break end
      local _, _ = Clock.sleep(Clock.ms(20))
      if Clock.monotonic_ns() - started > Clock.seconds(2) then break end
    end
    local got = reply(slow)
    assert(got.status == 408, tostring(got.status))
    assert(Clock.monotonic_ns() - started < Clock.seconds(2))
    local stalled <close> = peer(address)
    send(stalled, "PUT / HTTP/1.1\r\nHost: test\r\nContent-Length: 10\r\n\r\nabc")
    local timed_out = reply(stalled)
    assert(timed_out.status == 408 and timed_out.headers["connection"] == "close", tostring(timed_out.status))
    local idle <close> = peer(address)
    local waited_from = Clock.monotonic_ns()
    assert(ended(idle))
    assert(Clock.monotonic_ns() - waited_from == Clock.ms(200))
  end, { head_ns = Clock.ms(200), idle_ns = Clock.ms(200), timeout_ns = Clock.ms(300) })
end

--- Serving in a task of another run is refused, saying how to send the server requests from one program,
--- at the caller of [`Server.serve`] and of [`Server.serving`] alike.
local function test_serving_in_a_task_says_how_to_reach_the_server_from_one_program()
  Poll.run(function()
    local of_serve = Test.raises(function()
      local _, _ = Server.serve{ listeners = { Net.tcp("127.0.0.1", 0) }, handle = function(_: Server.Request): Server.Reply
        return { status = 200, body = "ok" }
      end }
    end, "send them in a task that `spec.on_ready` spawns (`Poll.spawn`), ending with `server:stop()`")
    local of_serving = Test.raises(function()
      local _, _ = Server.serving({ handle = echo }, function(_: Net.Address) end)
    end, "send them in the function you pass it")
    for _, why in ipairs({ of_serve, of_serving }) do
      assert(why:find("^cosmic%.http%.server_test:") ~= nil, why)
    end
  end)
end

--- [`Server.serving`] refuses the fields it sets itself, and serves by every other: a bad `listen` reaches
--- [`Net.serve`], which refuses it.
local function test_serving_refuses_the_fields_it_sets_and_takes_the_rest()
  local function run(spec: Server.ServeSpec)
    local _, _ = Server.serving(spec, function(_: Net.Address) end)
  end
  Test.raises(function() run({ handle = echo, listeners = { Net.tcp("127.0.0.1", 0) } }) end,
    "serving sets spec.listeners itself")
  Test.raises(function()
    run({ handle = echo, on_ready = function(_: {Net.Address}, _: Net.Server) end })
  end,
    "serving sets spec.on_ready itself")
  Test.raises(function() run({ handle = echo, on_error = function(_: string) end }) end,
    "serving sets spec.on_error itself")
  Test.raises(function() run({ handle = echo, listen = { backlog = -1 } }) end, "backlog")
end

--- Stopping closes a kept-alive connection idle at once, rather than
--- waiting out idle_ns, and a request in flight finishes with
--- `Connection: close`.
local function test_stopping_closes_idle_connections_at_once()
  local started = Clock.monotonic_ns()
  local idle_ended: boolean = false
  local in_flight: Got? = nil
  local release: boolean = false
  serving(function(req: Server.Request): Server.Reply
    if req.path == "/slow" then
      while not release do assert(Clock.sleep(Clock.ms(5))) end
    end
    return { status = 200, body = "ok" }
  end, function(address: Net.Address)
    local idle = peer(address)
    send(idle, get("/"))
    assert(reply(idle).status == 200)
    local busy = peer(address)
    send(busy, get("/slow"))
    assert(Clock.sleep(Clock.ms(20)))
    -- Read once the server stops, as it does when this returns.
    Poll.spawn(function()
      idle_ended = ended(idle)
      release = true
      in_flight = reply(busy)
      assert(ended(busy))
    end)
  end, { idle_ns = Clock.seconds(60) })
  assert(idle_ended)
  local in_flight_value = in_flight
  assert(in_flight_value ~= nil, "the reply in flight never came")
  assert(in_flight_value.status == 200 and in_flight_value.headers["connection"] == "close")
  assert(Clock.monotonic_ns() - started < Clock.seconds(10))
end

--- A string body longer than a write's timeout lets go out at once is
--- sent whole to a client that reads it slowly but steadily: the
--- timeout bounds each 64 KiB of it, not all of it.
local function test_a_large_string_body_reaches_a_slow_reader()
  local _time <close> = HeldClock.hold()
  local size = 32 * 1024 * 1024
  serving(function(_: Server.Request): Server.Reply
    return { status = 200, body = string.rep("x", size) }
  end, function(address: Net.Address)
    local slow <close> = peer(address)
    send(slow, get("/", "Connection: close\r\n"))
    local got = 0
    while true do
      local piece, _ = slow.conn:read(128 * 1024)
      if piece == nil or piece == false then break end
      got = got + #piece
      assert(Clock.sleep(Clock.ms(5)))
    end
    -- At 26 MB a second the body takes about 1.3 s, past the 500 ms.
    assert(got > size, ("read %d bytes of a %d byte body"):format(got, size))
  end, { timeout_ns = Clock.ms(500) })
end

--- At the connection limit, a client that comes is served in the place
--- of a connection idle between requests, which closes; where none is
--- idle, the next reply says it closes. Neither waits out `idle_ns`.
local function test_a_full_server_closes_an_idle_connection_for_a_client_waiting()
  local _time <close> = HeldClock.hold()
  local started = Clock.monotonic_ns()
  local release: boolean = false
  serving(function(req: Server.Request): Server.Reply
    if req.path == "/slow" then
      while not release do assert(Clock.sleep(Clock.ms(5))) end
    end
    return { status = 200, body = req.path }
  end, function(address: Net.Address)
    local idle <close> = peer(address)
    send(idle, get("/first"))
    assert(reply(idle).body == "/first")
    local waiting <close> = peer(address)
    send(waiting, get("/second"))
    assert(reply(waiting).body == "/second")
    assert(ended(idle), "the idle connection stayed open")
    -- Now `waiting` is the one open, and busy.
    send(waiting, get("/slow"))
    assert(Clock.sleep(Clock.ms(20)))
    local third <close> = peer(address)
    send(third, get("/third"))
    -- Time for the server to see `third` waiting while `waiting` is busy.
    assert(Clock.sleep(Clock.ms(100)))
    release = true
    local slow = reply(waiting)
    assert(slow.body == "/slow" and slow.headers["connection"] == "close", slow.headers["connection"])
    assert(ended(waiting), "the connection that made room stayed open")
    assert(reply(third).body == "/third")
  end, { limits = { connections = 1 }, idle_ns = Clock.seconds(60) })
  assert(Clock.monotonic_ns() - started < Clock.seconds(10))
end

--- On a full server, a new connection has 250 ms to send its first byte, and then makes room as any idle one.
local function test_a_full_server_gives_a_new_connection_time_to_ask()
  local _time <close> = HeldClock.hold()
  serving(echo, function(address: Net.Address)
    local slow <close> = peer(address)
    local waiting <close> = peer(address)
    send(waiting, get("/waiting"))
    assert(Clock.sleep(Clock.ms(200)))
    send(slow, get("/slow"))
    assert(reply(slow).status == 200)
    assert(ended(slow), "the connection that was answered stayed open")
    assert(reply(waiting).status == 200)
    local silent <close> = peer(address)
    local last <close> = peer(address)
    local since = Clock.monotonic_ns()
    send(last, get("/last"))
    assert(reply(last).status == 200)
    assert(ended(silent), "the connection that sent nothing stayed open")
    assert(Clock.monotonic_ns() - since < Clock.seconds(1))
  end, { limits = { connections = 1 }, idle_ns = Clock.seconds(60) })
end

--- A body the handler reads in part, or not at all, is dropped before
--- the next request, which is read from where the body ends.
local function test_a_body_left_unread_is_dropped_before_the_next_request()
  serving(function(req: Server.Request): Server.Reply
    if req.path == "/part" then
      local piece = Test.chunk(req.body, 3)
      return { status = 200, body = piece }
    end
    if req.path == "/none" then return { status = 200, body = "none" } end
    return { status = 200, body = req.path }
  end, function(address: Net.Address)
    local p <close> = peer(address)
    send(p, "PUT /part HTTP/1.1\r\nHost: test\r\nContent-Length: 10\r\n\r\n0123456789" ..
        "PUT /none HTTP/1.1\r\nHost: test\r\nTransfer-Encoding: chunked\r\n\r\n" ..
        "4\r\nGET \r\n0\r\n\r\n" .. get("/after"))
    assert(reply(p).body == "012")
    assert(reply(p).body == "none")
    assert(reply(p).body == "/after")
  end)
end

--- A malformed request gets 400 and the connection is closed.
local function test_a_malformed_request_is_answered_400()
  serving(echo, function(address: Net.Address)
    for _, request in ipairs({
        "GET / HTTP/1.1\r\n\r\n",
        "POST / HTTP/1.1\r\nHost: t\r\nContent-Length: 1\r\nTransfer-Encoding: chunked\r\n\r\n",
        "GET / HTTP/1.1\r\nHost : t\r\n\r\n",
    }) do
      local p <close> = peer(address)
      send(p, request)
      local got = reply(p)
      assert(got.status == 400, request)
      assert(got.headers["connection"] == "close")
      assert(ended(p))
    end
    local newer <close> = peer(address)
    send(newer, "GET / HTTP/2.0\r\nHost: t\r\n\r\n")
    assert(reply(newer).status == 505)
  end)
end

--- A Reader body that ends short of its length cuts the reply short:
--- the connection closes, and why goes to on_error.
local function test_a_reader_body_short_of_its_length_closes_the_connection()
  local troubles = troubles_of(function(_req: Server.Request): Server.Reply
    return { status = 200, body = Stream.from_string("abc"), length = 10 }
  end, function(address: Net.Address)
    local p <close> = peer(address)
    send(p, get("/"))
    assert(line(p) == "HTTP/1.1 200 OK")
    while more(p) do end
    assert(p.buf:find("\r\n\r\nabc$") ~= nil, p.buf)
  end)
  assert(#troubles == 1 and trouble_at(troubles, 1):find("ended 7 bytes short", 1, true) ~= nil, troubles[1])
end

--- A 304 carries no body, and a Content-Length only where the handler
--- gives one, the size of a 200's body, which is passed on.
local function test_a_304_carries_no_length_but_one_given()
  serving(function(req: Server.Request): Server.Reply
    if req.path == "/sized" then
      return { status = 304, headers = { ["Content-Length"] = "10" } }
    end
    return { status = 304, headers = { ETag = '"v1"' } }
  end, function(address: Net.Address)
    local p <close> = peer(address)
    send(p, get("/") .. get("/sized") .. get("/"))
    local first = reply(p)
    assert(first.status == 304 and first.headers["content-length"] == nil)
    assert(first.headers["etag"] == '"v1"')
    local sized = reply(p)
    assert(sized.status == 304 and sized.headers["content-length"] == "10")
    assert(reply(p).status == 304)
  end)
end

--- A reply whose Reader body reads the request's own, to a client
--- waiting for `100 Continue`, tells it to go on before the reply's
--- head, never after, where it would be read as the body.
local function test_a_reply_reading_the_request_body_sends_100_first()
  serving(function(req: Server.Request): Server.Reply
    return { status = 200, body = req.body }
  end, function(address: Net.Address)
    local p <close> = peer(address)
    send(p, "PUT / HTTP/1.1\r\nHost: test\r\nExpect: 100-continue\r\nContent-Length: 4\r\n\r\n")
    assert(line(p) == "HTTP/1.1 100 Continue")
    assert(line(p) == "")
    send(p, "echo")
    local got = reply(p)
    assert(got.status == 200 and got.body == "echo", got.body)
    send(p, get("/"))
    assert(reply(p).status == 200)
  end)
end

--- A body whose read raises, which notes whether it was closed.
local class Raising is Stream.Reader
  mut closed: boolean

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    error("the body broke")
  end

  function close(self): (true) | (nil, Failure)
    self.closed = true
    return true
  end
end

--- A Reader body that raises cuts the reply short: the connection
--- closes, the Reader is closed, and what it raised, with its stack,
--- goes to on_error.
local function test_a_reply_body_that_raises_closes_the_connection()
  local raising: Raising = { closed = false, skip = nil }
  local troubles = troubles_of(function(_req: Server.Request): Server.Reply
    return { status = 200, body = raising, length = 5 }
  end, function(address: Net.Address)
    local p <close> = peer(address)
    send(p, get("/"))
    assert(line(p) == "HTTP/1.1 200 OK")
    while more(p) do end
  end)
  assert(raising.closed)
  assert(#troubles == 1 and trouble_at(troubles, 1):find("the body broke", 1, true) ~= nil, troubles[1])
  assert(trouble_at(troubles, 1):find("stack traceback", 1, true) ~= nil, troubles[1])
end

--- A body that reads every failure of its source as the end.
local class Lenient is Stream.Reader
  source: Stream.Reader

  --- Reads every failure as the end.
  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    local piece, _ = self.source:read(max_bytes)
    if piece == nil then return false end
    return piece
  end

  function close(self): (true) | (nil, Failure)
    return true
  end
end

--- A request body that fails while a reply's Reader reads it closes the
--- connection after the reply, however cleanly that Reader ends: the
--- bytes after it are no request to serve.
local function test_a_body_failing_under_the_reply_closes_the_connection()
  local paths: mut {string} = {}
  serving(function(req: Server.Request): Server.Reply
    paths[#paths + 1] = req.path
    local lenient: Lenient = { source = req.body, skip = nil }
    return { status = 200, body = lenient }
  end, function(address: Net.Address)
    local p <close> = peer(address)
    send(p, "POST /up HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabcX\r\n" ..
        get("/smuggled"))
    local got = reply(p)
    assert(got.status == 200 and got.body == "abc", got.body)
    while more(p) do end
  end)
  assert(#paths == 1 and paths[1] == "/up", table.concat(paths, " "))
end

--- A request carries the connection's far end: the loopback address and
--- the client's own port, which is not the server's.
local function test_a_request_carries_its_peer_address()
  local seen: Net.Address? = nil
  local server_port: integer = 0
  serving(function(req: Server.Request): Server.Reply
    seen = req.peer
    return { status = 200, body = "ok" }
  end, function(address: Net.Address)
    server_port = assert(address.port, "the server reported no port")
    local p <close> = peer(address)
    send(p, get("/"))
    assert(reply(p).status == 200)
  end)
  local seen_value = seen
  assert(seen_value ~= nil and seen_value.kind == "tcp" and seen_value.host == "127.0.0.1", "no peer")
  assert(assert(seen_value.port) > 0 and seen_value.port ~= server_port)
end

--- A caller's on_stop runs once, as the server stops, with the server;
--- the connection idle then is already closed by the server's own, and
--- what it raises reaches on_error without keeping the server from
--- stopping.
local function test_a_callers_on_stop_runs_once_and_its_raise_is_reported()
  local calls: integer = 0
  local given: Net.Server? = nil
  local idle_ended: boolean = false
  local idle_peer: Peer? = nil
  local troubles = troubles_of(echo, function(address: Net.Address)
    local idle = peer(address)
    idle_peer = idle
    send(idle, get("/"))
    assert(reply(idle).status == 200)
    Poll.spawn(function() idle_ended = ended(idle) end)
  end, { on_stop = function(server: Net.Server)
    calls = calls + 1
    given = server
    error("stopping badly")
  end })
  local _, _ = assert(idle_peer).conn:close()
  assert(calls == 1, tostring(calls))
  local given_value = given
  assert(given_value ~= nil and type(given_value.stop) == "function")
  assert(idle_ended, "the idle connection was left open")
  assert(#troubles == 1 and trouble_at(troubles, 1):find("stopping badly", 1, true) ~= nil, tostring(troubles[1]))
end

--- A handler's 4xx (a 404, a 400, a 401 to a request with a body) keeps the
--- connection for the next request; so does a 5xx it chose, and a
--- `close` it asked for still closes.
local function test_a_handlers_error_reply_keeps_the_connection()
  serving(function(req: Server.Request): Server.Reply
    if req.path == "/missing" then return { status = 404, body = "no" } end
    if req.path == "/bad" then return { status = 400 } end
    if req.path == "/busy" then return { status = 503, body = "later" } end
    if req.path == "/gone" then return { status = 410, close = true } end
    return { status = 200, body = req.path }
  end, function(address: Net.Address)
    local p <close> = peer(address)
    send(p, get("/missing") .. get("/bad") .. get("/busy") .. get("/after"))
    for _, want in ipairs({ 404, 400, 503, 200 }) do
      local got = reply(p)
      assert(got.status == want, tostring(got.status))
      assert(got.headers["connection"] == nil, tostring(want))
    end
    send(p, get("/missing"))
    assert(reply(p).status == 404)
    send(p, get("/gone"))
    local gone = reply(p)
    assert(gone.status == 410 and gone.headers["connection"] == "close")
    assert(ended(p))
  end)
end

--- An error reply to a request whose body the handler never read still
--- frames: the body, whole or chunked, is dropped, and the request
--- pipelined behind it gets its reply.
local function test_an_unread_body_with_a_4xx_reply_still_frames()
  serving(function(req: Server.Request): Server.Reply
    if req.path:find("^/refuse") then return { status = 401, body = "who" } end
    return { status = 200, body = req.path }
  end, function(address: Net.Address)
    local p <close> = peer(address)
    send(p, "POST /refuse HTTP/1.1\r\nHost: test\r\nContent-Length: 11\r\n\r\nGET /evil H" ..
        "POST /refuse2 HTTP/1.1\r\nHost: test\r\nTransfer-Encoding: chunked\r\n\r\n" ..
        "b\r\nGET /evil H\r\n0\r\n\r\n" .. get("/after"))
    local first, second, third = reply(p), reply(p), reply(p)
    assert(first.status == 401 and first.headers["connection"] == nil)
    assert(second.status == 401 and second.headers["connection"] == nil)
    assert(third.status == 200 and third.body == "/after", third.body)
  end)
end

--- A 4xx to a body that cannot be dropped (past body_bytes) closes the
--- connection, as before: what follows on it is no request.
local function test_a_4xx_to_an_undroppable_body_closes()
  serving(function(_req: Server.Request): Server.Reply
    return { status = 400 }
  end, function(address: Net.Address)
    local p <close> = peer(address)
    send(p, "POST / HTTP/1.1\r\nHost: test\r\nTransfer-Encoding: chunked\r\n\r\n" ..
        "20\r\n" .. ("x"):rep(32) .. "\r\n0\r\n\r\n" .. get("/never"))
    local got = reply(p)
    assert(got.status == 400, tostring(got.status))
    assert(ended(p))
  end, { limits = { body_bytes = 8 } })
end

--- A server that refuses a body it has more of than it drops holds the connection a moment before its close, which
--- resets it: a client that reads as it sends hears the refusal while the connection still stands.
local function test_a_refusal_is_heard_before_the_reset_of_what_was_not_read()
  serving(function(_req: Server.Request): Server.Reply
    -- Time for the client to fill the sockets.
    assert(Clock.sleep(Clock.ms(50)))
    return { status = 403, body = "no" }
  end, function(address: Net.Address)
    local p <close> = peer(address)
    send(p, "PUT / HTTP/1.1\r\nHost: test\r\nConnection: close\r\nContent-Length: 33554432\r\n\r\n")
    local sending = Poll.spawn(function() local _, _ = p.conn:write(("x"):rep(32 << 20)) end)
    local head, why = p.conn:read()
    local events = assert(sys.poll({ p.conn.fd }, { 0 }, 0))
    assert(head is string and head:find("^HTTP/1.1 403 ") ~= nil, tostring(head) .. " " .. tostring(why))
    assert((assert(events[1]) & (sys.POLLERR | sys.POLLHUP)) == 0, "the connection was reset before the reply was read")
    sending:cancel()
    assert(sending:join())
  end, { limits = { body_bytes = 64 << 20 } })
end

--- A body sent a byte at a time fails past body_ns, however steadily it
--- comes and however short each wait: the handler's read fails and the
--- server sends 408 in place of its reply and closes.
local function test_a_body_slower_than_body_ns_is_answered_408()
  local read_failed: boolean = false
  serving(function(req: Server.Request): Server.Reply
    local _, why = Stream.read_all(req.body)
    read_failed = why ~= nil
    return { status = 200, body = "never" }
  end, function(address: Net.Address)
    local p <close> = peer(address)
    send(p, "PUT / HTTP/1.1\r\nHost: test\r\nContent-Length: 40\r\n\r\n")
    local started = Clock.monotonic_ns()
    -- Each byte is followed by a short wait for the reply, and the client
    -- stops sending once it comes: bytes sent after the server's linger
    -- ends meet a closed socket, whose reset discards the unread 408 on
    -- BSD, so how late the 408 is read must not set whether it arrives.
    p.conn:set_timeout(Clock.ms(30))
    for _ = 1, 40 do
      local wrote, _ = p.conn:write("x")
      if not wrote then break end
      local piece, why = p.conn:read()
      if piece is string then
        p.buf = p.buf .. piece
        break
      end
      assert(piece == nil and why.kind == "timeout", "reading: " .. tostring(why))
      if Clock.monotonic_ns() - started > Clock.seconds(3) then break end
    end
    p.conn:set_timeout(Clock.seconds(5))
    local got = reply(p)
    assert(got.status == 408 and got.headers["connection"] == "close", tostring(got.status))
    assert(Clock.monotonic_ns() - started < Clock.seconds(3))
    assert(ended(p))
  end, { body_ns = Clock.ms(200), timeout_ns = Clock.seconds(2) })
  assert(read_failed, "the handler's read did not fail")
end

--- A connection that reads `text`, then times out in words of its own, and keeps what is written.
local class Tunnel is Connection.Carrier
  mut text: string
  mut written: string
  skip?: function(Tunnel, n: integer): (true) | (nil, Failure)

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    local text = self.text
    if text == "" then return nil, Failure.timeout("the tunnel gave nothing in time") end
    self.text = ""
    return text
  end

  function write(self, data: string): (true) | (nil, Failure)
    self.written = self.written .. data
    return true
  end

  function close(self): (true) | (nil, Failure)
    return true
  end

  function abort(self): (true) | (nil, Failure)
    return true
  end

  function shutdown(self, _: Stream.Shutdown): (true) | (nil, Failure)
    return true
  end

  function set_timeout(self, _: integer?)
  end

  function peer(self): (Net.Address) | (nil, Failure)
    return nil, Failure.new("a tunnel has no peer")
  end

  function address(self): (Net.Address) | (nil, Failure)
    return nil, Failure.new("a tunnel has no address")
  end

  function peer_user(self): (integer) | (nil, Failure)
    return nil, Failure.new("a tunnel has no peer")
  end

  function peer_process(self): (integer) | (nil, Failure)
    return nil, Failure.new("a tunnel has no peer")
  end

  function gone(self): boolean
    return false
  end

  function wait_gone(self, _?: integer): (true) | (nil, Failure)
    return nil, Failure.new("a tunnel has no peer to wait for")
  end
end

--- An acceptor of one connection, which then waits for another until its task is cancelled.
local class Once is Net.Acceptor
  address: Net.Address
  mut conn?: Net.Conn

  function accept(self, _wait_ns?: integer): (Net.Conn) | (nil, Failure)
    local conn = self.conn
    self.conn = nil
    while conn == nil do
      if not Clock.sleep(Clock.seconds(1)) then return nil, Failure.cancelled() end
    end
    return conn
  end

  function close(self): (true) | (nil, Failure)
    return true
  end
end

--- A read that timed out gets 408 whatever its failure says: a connection that is no socket has words of its own.
local function test_a_timeout_in_other_words_is_answered_408()
  for _, text in ipairs({ "PUT / HTTP/1.1\r\nHost: test\r\nContent-Length: 4\r\n\r\nab", "PUT / HTTP/1.1\r\nHo" }) do
    local tunnel: Tunnel = { text = text, written = "", skip = nil }
    local once: Once = { address = Net.tcp("127.0.0.1", 1), conn = Connection.over(tunnel) }
    local troubles = assert(Server.serving({ handle = echo, listening = { once } }, function(_: Net.Address)
      local until_ns = Clock.monotonic_ns() + Clock.seconds(5)
      while tunnel.written == "" and Clock.monotonic_ns() < until_ns do
        assert(Clock.sleep(Clock.ms(1)))
      end
    end))
    assert(#troubles == 0, troubles[1])
    assert(tunnel.written:find("^HTTP/1%.1 408 ") ~= nil, tunnel.written)
  end
end

--- A handler that reads its body again after body_ns has passed gets a
--- timeout at once, not a wait or a raise.
local function test_a_body_read_after_body_ns_has_passed_times_out()
  local _time <close> = HeldClock.hold()
  local first: string = ""
  local late: Failure? = nil
  serving(function(req: Server.Request): Server.Reply
    local piece, _ = req.body:read()
    if piece is string then first = piece end
    assert(Clock.sleep(Clock.ms(300)))
    local again, why = req.body:read()
    assert(again == nil, "a read past body_ns gives nothing")
    late = why
    return { status = 200, body = "late" }
  end, function(address: Net.Address)
    local p <close> = peer(address)
    send(p, "PUT / HTTP/1.1\r\nHost: test\r\nContent-Length: 4\r\n\r\nab")
    local got = reply(p)
    assert(got.status == 408, tostring(got.status))
  end, { body_ns = Clock.ms(100), timeout_ns = Clock.seconds(2) })
  assert(first == "ab", first)
  local why = assert(late, "the late read failed")
  assert(why.kind == "timeout", tostring(why))
end

--- A reply whose send is killed, as a stop past its grace kills it for a
--- client that reads nothing, has its Reader body closed all the same:
--- what that close releases (an upload's files) does not leak.
local function test_a_send_killed_past_the_grace_closes_the_reader_body()
  local source = Stream.from_string(("x"):rep(32 * 1024 * 1024))
  local held: Peer? = nil
  serving(function(_req: Server.Request): Server.Reply
    return { status = 200, headers = { ["Content-Type"] = "text/plain" }, body = source }
  end, function(address: Net.Address)
    local p = peer(address)
    held = p
    send(p, get("/"))
    assert(line(p) == "HTTP/1.1 200 OK")
    -- The client reads no more and stays connected, so the send blocks
    -- once the socket's buffers are full, and the stop kills it.
  end, { grace_ns = Clock.ms(100) })
  local p = assert(held)
  local _, _ = p.conn:close()
  local piece, _ = source:read()
  assert(piece == nil, "the Reader body was closed")
end

--- A body the handler leaves unread, trickled past body_ns, is dropped
--- no further: the reply already sent stands and the connection closes
--- (no second reply follows); a body in time on the same server is
--- served, and a request with no body has no deadline to meet.
local function test_body_ns_bounds_the_drop_and_spares_what_is_in_time()
  local _time <close> = HeldClock.hold()
  serving(function(req: Server.Request): Server.Reply
    if req.path == "/read" then
      return { status = 200, body = assert(Stream.read_all(req.body)) }
    end
    -- The drop has a time of its own where the handler began the body.
    if req.path == "/part" then
      local _, _ = req.body:read()
    end
    return { status = 200, body = "ok" }
  end, function(address: Net.Address)
    local fast <close> = peer(address)
    send(fast, "PUT /read HTTP/1.1\r\nHost: test\r\nContent-Length: 3\r\n\r\nabc")
    assert(reply(fast).body == "abc")
    local _, _ = Clock.sleep(Clock.ms(300))
    send(fast, get("/nobody"))
    assert(reply(fast).body == "ok")
    for _, path in ipairs({ "/skip", "/part" }) do
      local slow <close> = peer(address)
      send(slow, "PUT " .. path .. " HTTP/1.1\r\nHost: test\r\nContent-Length: 1000\r\n\r\nx")
      assert(reply(slow).body == "ok")
      local started = Clock.monotonic_ns()
      while Clock.monotonic_ns() - started < Clock.seconds(3) do
        local wrote, _ = slow.conn:write("x")
        if not wrote then break end
        local _, _ = Clock.sleep(Clock.ms(30))
      end
      -- body_ns, and the second the server reads on before it closes.
      assert(Clock.monotonic_ns() - started < Clock.seconds(2), "the drop outlasted body_ns")
      assert(vanished(slow), "something followed the reply")
    end
  end, { body_ns = Clock.ms(200), timeout_ns = Clock.seconds(2) })
end

--- A body_ns that is no duration raises, naming the field.
local function test_a_degenerate_body_ns_is_refused()
  local ok, err = pcall(function()
    local _, _ = Server.serve({ -- checked: cast_refused
      listeners = { Net.tcp("127.0.0.1", 0) }, handle = echo, body_ns = -1,
    } as Server.ServeSpec)
  end)
  assert(not ok and tostring(err):find("body_ns", 1, true) ~= nil, tostring(err))
end

--- A handler that works past body_ns before it reads a body the client
--- sent in good time gets the body: the time runs from its first read.
local function test_a_slow_handler_reading_a_prompt_body_gets_it()
  local _time <close> = HeldClock.hold()
  local read: string? = nil
  serving(function(req: Server.Request): Server.Reply
    assert(Clock.sleep(Clock.ms(500)))
    read = assert(Stream.read_all(req.body))
    return { status = 200, body = read }
  end, function(address: Net.Address)
    local p <close> = peer(address)
    send(p, "PUT / HTTP/1.1\r\nHost: test\r\nContent-Length: 3\r\n\r\n")
    local _, _ = Clock.sleep(Clock.ms(50))
    send(p, "abc")
    local got = reply(p)
    assert(got.status == 200 and got.body == "abc", tostring(got.status))
  end, { body_ns = Clock.ms(200), timeout_ns = Clock.seconds(2) })
  assert(read == "abc")
end

--- A handler that works past body_ns and ignores the body, sent in good
--- time, is handled as any other: the connection stays open, and the
--- body is dropped in a window of its own before the next request.
local function test_a_slow_handler_ignoring_a_prompt_body_keeps_the_connection()
  local _time <close> = HeldClock.hold()
  serving(function(req: Server.Request): Server.Reply
    if req.path == "/slow" then assert(Clock.sleep(Clock.ms(500))) end
    return { status = 200, body = req.path }
  end, function(address: Net.Address)
    local p <close> = peer(address)
    send(p, "PUT /slow HTTP/1.1\r\nHost: test\r\nContent-Length: 3\r\n\r\n")
    local _, _ = Clock.sleep(Clock.ms(50))
    send(p, "abc")
    local first = reply(p)
    assert(first.status == 200 and first.body == "/slow", tostring(first.status))
    assert(first.headers["connection"] == nil, "the reply closed the connection")
    send(p, get("/next"))
    local second = reply(p)
    assert(second.status == 200 and second.body == "/next", tostring(second.status))
  end, { body_ns = Clock.ms(200), timeout_ns = Clock.seconds(2) })
end

--- A client waiting on `Expect: 100-continue` whose request is refused
--- with a string reply gets that reply and is closed, not left to wait
--- for a body it never sends.
local function test_a_refused_100_continue_closes_without_waiting()
  local started = Clock.monotonic_ns()
  serving(function(_req: Server.Request): Server.Reply
    return { status = 401, body = "who" }
  end, function(address: Net.Address)
    local p <close> = peer(address)
    send(p, "POST / HTTP/1.1\r\nHost: test\r\nContent-Length: 10\r\nExpect: 100-continue\r\n\r\n")
    local got = reply(p)
    assert(got.status == 401 and got.headers["connection"] == "close", tostring(got.status))
    assert(ended(p))
  end)
  assert(Clock.monotonic_ns() - started < Clock.seconds(3))
end

--- A 404 to a HEAD request that carries a body sends no body and drops
--- the request's, so the next request on the connection gets its reply.
local function test_a_head_with_a_body_and_a_404_keeps_the_connection()
  serving(function(req: Server.Request): Server.Reply
    if req.method == "HEAD" then return { status = 404, body = "no" } end
    return { status = 200, body = "after" }
  end, function(address: Net.Address)
    local p <close> = peer(address)
    send(p, "HEAD /missing HTTP/1.1\r\nHost: test\r\nContent-Length: 3\r\n\r\nabc" .. get("/after"))
    local head = reply(p, "HEAD")
    assert(head.status == 404 and head.body == "" and head.headers["connection"] == nil)
    local next_reply = reply(p)
    assert(next_reply.status == 200 and next_reply.body == "after", tostring(next_reply.status))
  end)
end

--- The caller's on_stop runs after the server has marked itself stopping
--- and closed its idle connections: the connection idle is ended by
--- then, and a reply still in flight, finished once on_stop lets it go,
--- carries `Connection: close`.
local function test_on_stop_runs_after_the_server_has_stopped_taking_work()
  local idle_peer: Peer? = nil
  local busy_peer: Peer? = nil
  local idle_ended_at_stop: boolean = false
  local release: boolean = false
  local in_flight: Got? = nil
  serving(function(req: Server.Request): Server.Reply
    if req.path == "/slow" then
      while not release do assert(Clock.sleep(Clock.ms(5))) end
    end
    return { status = 200, body = "ok" }
  end, function(address: Net.Address)
    local idle = peer(address)
    idle_peer = idle
    send(idle, get("/"))
    assert(reply(idle).status == 200)
    local busy = peer(address)
    busy_peer = busy
    send(busy, get("/slow"))
    assert(Clock.sleep(Clock.ms(20)))
    Poll.spawn(function() in_flight = reply(busy) end)
  end, { on_stop = function(_server: Net.Server)
    idle_ended_at_stop = vanished(assert(idle_peer))
    release = true
  end })
  local _, _ = assert(idle_peer).conn:close()
  local _, _ = assert(busy_peer).conn:close()
  assert(idle_ended_at_stop, "the idle connection was open when on_stop ran")
  local in_flight_value = in_flight
  assert(in_flight_value ~= nil and in_flight_value.status == 200 and in_flight_value.headers["connection"] == "close",
    "the reply in flight did not close")
end

--- A body worth compressing, and the type that goes with it.
local TEXT <const> = ("hello, compressible world\n"):rep(100)
local TEXT_TYPE <const> = { ["Content-Type"] = "text/plain" }

--- `body` expanded from `coding`, as a client would.
local function expanded(coding: string, body: string): string
  if coding == "zstd" then
    local out = assert(Stream.run(assert(Compress.decoder("zstd")), body))
    return out
  end
  local out = assert(Compress.decode("gzip", body))
  return out
end

--- A reply with a body big enough and a type fit to compress is sent
--- in the coding the request prefers: zstd or gzip, by the client's
--- weights, with its own length, the coding named and `Vary`; it
--- expands to the handler's bytes. Without the option, or for a request
--- that sends no Accept-Encoding, it is sent as given.
local function test_a_reply_is_compressed_for_the_accept_encoding()
  serving(function(_req: Server.Request): Server.Reply
    return { status = 200, headers = TEXT_TYPE, body = TEXT }
  end, function(address: Net.Address)
    local p = peer(address)
    local cases: {string: string} = {
      ["zstd, gzip"] = "zstd", ["gzip, zstd"] = "zstd", ["GZIP"] = "gzip",
      ["gzip;q=0.8, zstd;q=0.2"] = "gzip", ["zstd;q=0, gzip"] = "gzip",
      ["*"] = "zstd", ["*;q=0.1, gzip"] = "gzip", ["x-gzip"] = "gzip",
      ["br, deflate"] = "", ["identity"] = "", [""] = "",
    }
    for accept, want in pairs(cases) do
      send(p, get("/", "Accept-Encoding: " .. accept .. "\r\n"))
      local got = reply(p)
      local coding: string? = if want == "" then nil else want end
      assert(got.headers["content-encoding"] == coding, accept)
      assert(got.headers["vary"] == "Accept-Encoding", accept)
      assert(got.headers["content-length"] == tostring(#got.body), accept)
      if coding ~= nil then
        assert(#got.body < #TEXT)
        assert(expanded(coding, got.body) == TEXT, accept)
      else
        assert(got.body == TEXT, accept)
      end
    end
    send(p, get("/"))
    local bare = reply(p)
    assert(bare.body == TEXT and bare.headers["content-encoding"] == nil)
    assert(bare.headers["vary"] == "Accept-Encoding")
  end, { compress = true })
  serving(function(_req: Server.Request): Server.Reply
    return { status = 200, headers = TEXT_TYPE, body = TEXT }
  end, function(address: Net.Address)
    local p = peer(address)
    send(p, get("/", "Accept-Encoding: gzip\r\n"))
    local got = reply(p)
    assert(got.body == TEXT and got.headers["content-encoding"] == nil and got.headers["vary"] == nil)
  end)
end

--- What the server leaves alone, with no `Content-Encoding` added and no
--- `Vary`: a coding the handler set, a range, a body below the
--- threshold or none, a type that is not text, no-transform, an event
--- stream, and the statuses without a body.
local function test_a_reply_that_is_not_to_be_compressed_is_sent_as_given()
  local small = "tiny"
  local png = { ["Content-Type"] = "image/png" }
  serving(function(req: Server.Request): Server.Reply
    local path = req.path
    if path == "/encoded" then
      return { status = 200, headers = { ["Content-Type"] = "text/plain", ["content-encoding"] = "identity" },
        body = TEXT }
    elseif path == "/range" then
      local r = Server.range(req.headers["range"], #TEXT)
      assert(r.kind == "span")
      local first, last = assert(r.first), assert(r.last)
      return { status = 206, headers = { ["Content-Type"] = "text/plain",
        ["Content-Range"] = ("bytes %d-%d/%d"):format(first, last, #TEXT) },
        body = TEXT:sub(first + 1, last + 1) .. TEXT:sub(1, 1500) }
    elseif path == "/small" then
      return { status = 200, headers = TEXT_TYPE, body = small }
    elseif path == "/small-reader" then
      return { status = 200, headers = TEXT_TYPE, body = Stream.from_string(small), length = #small }
    elseif path == "/image" then
      return { status = 200, headers = png, body = TEXT }
    elseif path == "/untyped" then
      return { status = 200, body = TEXT }
    elseif path == "/notransform" then
      return { status = 200, headers = { ["Content-Type"] = "text/plain", ["Cache-Control"] = "No-Transform" },
        body = TEXT }
    elseif path == "/events" then
      return { status = 200, headers = { ["Content-Type"] = "text/event-stream" }, body = TEXT }
    elseif path == "/empty" then
      return { status = 200, headers = TEXT_TYPE }
    elseif path == "/204" then
      return { status = 204 }
    end
    return { status = 404, headers = TEXT_TYPE, body = TEXT }
  end, function(address: Net.Address)
    local p = peer(address)
    local function once(path: string, extra?: string, method?: string): Got
      send(p, (method or "GET") .. " " .. path .. " HTTP/1.1\r\nHost: test\r\nAccept-Encoding: zstd, gzip\r\n" ..
          (extra or "") .. "\r\n")
      return reply(p, method)
    end
    for _, path in ipairs({ "/encoded", "/small", "/small-reader", "/image", "/untyped", "/notransform",
        "/events", "/empty", "/204" }) do
      local got = once(path)
      assert(got.headers["vary"] == nil, path)
      assert(got.headers["content-encoding"] == (if path == "/encoded" then "identity" else nil end), path)
      local want = TEXT
      if path == "/small" or path == "/small-reader" then
        want = small
      elseif path == "/empty" or path == "/204" then
        want = ""
      end
      assert(got.body == want, path)
    end
    local ranged = once("/range", "Range: bytes=0-9\r\n")
    assert(ranged.status == 206 and ranged.headers["content-encoding"] == nil)
    assert(ranged.headers["content-range"] == ("bytes 0-9/%d"):format(#TEXT))
    assert(ranged.headers["vary"] == nil and ranged.body:sub(1, 10) == TEXT:sub(1, 10))
    -- A 404 is a reply like any other.
    local missing = once("/other")
    assert(missing.status == 404 and missing.headers["content-encoding"] == "zstd")
  end, { compress = true })
end

--- A 304 carries the `Vary` and the weak `ETag` of the 200 it stands
--- for (RFC 9110 15.4.5) where that 200 would be compressed: a coding is
--- chosen for the request. It is left as it is for a request that takes
--- identity, a type that is not compressed, a coding of the handler's
--- and no-transform.
local function test_a_304_has_the_vary_and_etag_of_the_compressed_200()
  serving(function(req: Server.Request): Server.Reply
    local headers: mut {string:string} = { ETag = '"v1"', ["Content-Type"] = "text/plain" }
    if req.path == "/image" then
      headers["Content-Type"] = "image/png"
    elseif req.path == "/notransform" then
      headers["Cache-Control"] = "no-transform"
    elseif req.path == "/encoded" then
      headers["Content-Encoding"] = "gzip"
    elseif req.path == "/typeless" then
      headers["Content-Type"] = nil
    elseif req.path == "/weak" then
      headers["ETag"] = 'W/"v1"'
    end
    return { status = 304, headers = headers }
  end, function(address: Net.Address)
    local p = peer(address)
    local function once(path: string, accept: string): Got
      send(p, get(path, "Accept-Encoding: " .. accept .. "\r\n"))
      return reply(p)
    end
    for _, accept in ipairs({ "gzip", "zstd, gzip", "*" }) do
      local got = once("/", accept)
      assert(got.status == 304 and got.body == "", accept)
      assert(got.headers["vary"] == "Accept-Encoding" and got.headers["etag"] == 'W/"v1"', accept)
      assert(got.headers["content-encoding"] == nil and got.headers["content-length"] == nil, accept)
    end
    local typeless = once("/typeless", "gzip")
    assert(typeless.headers["vary"] == "Accept-Encoding" and typeless.headers["etag"] == 'W/"v1"')
    local weak = once("/weak", "gzip")
    assert(weak.headers["vary"] == "Accept-Encoding" and weak.headers["etag"] == 'W/"v1"')
    for _, path in ipairs({ "/image", "/notransform", "/encoded" }) do
      local got = once(path, "gzip")
      assert(got.status == 304 and got.headers["vary"] == nil and got.headers["etag"] == '"v1"', path)
    end
    for _, accept in ipairs({ "identity", "br", "" }) do
      local got = once("/", accept)
      assert(got.headers["vary"] == nil and got.headers["etag"] == '"v1"', accept)
    end
  end, { compress = true })
end

--- `min_bytes` moves the threshold: a body at it is compressed, one
--- below it is not.
local function test_the_threshold_is_min_bytes()
  local body = ("a"):rep(200)
  serving(function(req: Server.Request): Server.Reply
    return { status = 200, headers = TEXT_TYPE, body = body:sub(1, if req.path == "/at" then 200 else 199 end) }
  end, function(address: Net.Address)
    local p = peer(address)
    send(p, get("/at", "Accept-Encoding: gzip\r\n") .. get("/below", "Accept-Encoding: gzip\r\n"))
    local at, below = reply(p), reply(p)
    assert(at.headers["content-encoding"] == "gzip" and expanded("gzip", at.body) == body)
    assert(below.headers["content-encoding"] == nil and below.body == body:sub(1, 199))
  end, { compress = { min_bytes = 200 } })
end

--- A HEAD whose reply has a body gets the head its GET gets, with the
--- compressed length and no bytes; one with a size alone is as given.
local function test_head_has_the_compressed_head_of_a_get()
  serving(function(req: Server.Request): Server.Reply
    if req.path == "/sized" then
      return { status = 200, headers = { ["Content-Type"] = "text/plain", ["Content-Length"] = "4000" } }
    end
    return { status = 200, headers = TEXT_TYPE, body = TEXT }
  end, function(address: Net.Address)
    local p = peer(address)
    local accept = "Accept-Encoding: gzip\r\n"
    send(p, get("/", accept) .. "HEAD / HTTP/1.1\r\nHost: test\r\n" .. accept .. "\r\n" ..
        "HEAD /sized HTTP/1.1\r\nHost: test\r\n" .. accept .. "\r\n" .. get("/", accept))
    local full = reply(p)
    local head = reply(p, "HEAD")
    assert(head.body == "" and head.headers["content-length"] == full.headers["content-length"])
    assert(head.headers["content-encoding"] == "gzip" and head.headers["vary"] == "Accept-Encoding")
    local sized = reply(p, "HEAD")
    assert(sized.headers["content-length"] == "4000" and sized.headers["content-encoding"] == nil)
    assert(sized.headers["vary"] == nil)
    assert(reply(p).body == full.body)
  end, { compress = true })
end

--- The handler's own Vary is kept and Accept-Encoding joins it, once:
--- on a string, on a list's own line, and not at all where it is named
--- or `*`.
local function test_vary_is_merged_with_the_handlers()
  serving(function(req: Server.Request): Server.Reply
    local vary: string | {string}
    if req.path == "/string" then
      vary = "Cookie"
    elseif req.path == "/list" then
      vary = { "Cookie", "Origin" }
    elseif req.path == "/named" then
      vary = "Cookie, accept-ENCODING"
    elseif req.path == "/star" then
      vary = "*"
    else
      vary = ""
    end
    return { status = 200, headers = { ["Content-Type"] = "text/plain", vary = vary }, body = TEXT }
  end, function(address: Net.Address)
    local p = peer(address)
    local accept = "Accept-Encoding: gzip\r\n"
    local function lines(path: string): {string}
      send(p, get(path, accept))
      local head: mut {string} = {}
      local status_line = line(p)
      assert(status_line == "HTTP/1.1 200 OK", status_line)
      local length = 0
      while true do
        local text = line(p)
        if text == "" then break end
        if text:lower():find("^vary: ") then head[#head + 1] = text end
        local n = text:lower():match("^content%-length: (%d+)$")
        if n ~= nil then length = assert(math.tointeger(tonumber(n))) end
      end
      bytes(p, length)
      return head
    end
    assert(table.concat(lines("/string"), "|") == "vary: Cookie, Accept-Encoding")
    assert(table.concat(lines("/list"), "|") == "vary: Cookie, Origin, Accept-Encoding")
    assert(table.concat(lines("/named"), "|") == "vary: Cookie, accept-ENCODING")
    assert(table.concat(lines("/star"), "|") == "vary: *")
    assert(table.concat(lines("/other"), "|") == "vary: Accept-Encoding")
  end, { compress = true })
end

--- A strong ETag is weakened on a compressed body, which is another
--- representation than the one it names; a weak one is kept.
local function test_a_compressed_reply_has_a_weak_etag()
  serving(function(req: Server.Request): Server.Reply
    return { status = 200, headers = { ["Content-Type"] = "text/plain",
      ETag = if req.path == "/weak" then 'W/"v1"' else '"v1"' end }, body = TEXT }
  end, function(address: Net.Address)
    local p = peer(address)
    send(p, get("/", "Accept-Encoding: gzip\r\n") .. get("/weak", "Accept-Encoding: gzip\r\n") ..
        get("/", "Accept-Encoding: identity\r\n"))
    assert(reply(p).headers["etag"] == 'W/"v1"')
    assert(reply(p).headers["etag"] == 'W/"v1"')
    assert(reply(p).headers["etag"] == '"v1"')
  end, { compress = true })
end

--- A client that refuses identity and every coding the server writes
--- gets 406, the Reader body closed; one that refuses identity but
--- takes a coding gets that coding. A reply not eligible is not
--- refused.
local function test_a_client_refusing_identity_is_answered_406()
  local refused_body = Stream.from_string(TEXT)
  serving(function(req: Server.Request): Server.Reply
    if req.path == "/stream" then
      return { status = 200, headers = TEXT_TYPE, body = refused_body }
    elseif req.path == "/small" then
      return { status = 200, headers = TEXT_TYPE, body = "tiny" }
    end
    return { status = 200, headers = TEXT_TYPE, body = TEXT }
  end, function(address: Net.Address)
    local p = peer(address)
    for _, refusal in ipairs({ "identity;q=0", "*;q=0", "gzip;q=0, identity;q=0", "br, *;q=0" }) do
      send(p, get("/", "Accept-Encoding: " .. refusal .. "\r\n"))
      local got = reply(p)
      assert(got.status == 406 and got.headers["vary"] == "Accept-Encoding", refusal)
      assert(got.headers["content-encoding"] == nil and got.body:find("^406 Not Acceptable") ~= nil, refusal)
    end
    send(p, get("/stream", "Accept-Encoding: identity;q=0\r\n"))
    assert(reply(p).status == 406)
    send(p, get("/", "Accept-Encoding: identity;q=0, gzip\r\n"))
    local taken = reply(p)
    assert(taken.status == 200 and expanded("gzip", taken.body) == TEXT)
    send(p, get("/", "Accept-Encoding: *;q=0, identity\r\n"))
    assert(reply(p).body == TEXT)
    send(p, get("/small", "Accept-Encoding: identity;q=0\r\n"))
    assert(reply(p).body == "tiny")
  end, { compress = true })
  local piece, _ = refused_body:read()
  assert(piece == nil, "the refused Reader was closed")
end

--- A Reader body is compressed as it is read, and goes chunked whether
--- or not the handler gave its length (which is the identity size);
--- an HTTP/1.0 client has it until the connection closes.
local function test_a_reader_body_is_compressed_and_goes_chunked()
  serving(function(req: Server.Request): Server.Reply
    local reader = Stream.from_string(TEXT .. TEXT)
    if req.path == "/sized" then
      return { status = 200, headers = TEXT_TYPE, body = reader, length = 2 * #TEXT }
    end
    return { status = 200, headers = TEXT_TYPE, body = reader }
  end, function(address: Net.Address)
    local p = peer(address)
    for _, path in ipairs({ "/", "/sized" }) do
      send(p, get(path, "Accept-Encoding: zstd\r\n"))
      local got = reply(p)
      assert(got.headers["transfer-encoding"] == "chunked" and got.headers["content-length"] == nil, path)
      assert(got.headers["content-encoding"] == "zstd" and got.headers["vary"] == "Accept-Encoding")
      assert(expanded("zstd", got.body) == TEXT .. TEXT, path)
    end
    local old = peer(address)
    send(old, "GET / HTTP/1.0\r\nAccept-Encoding: gzip\r\n\r\n")
    local got = reply(old)
    assert(got.headers["content-encoding"] == "gzip" and got.headers["connection"] == "close")
    assert(expanded("gzip", got.body) == TEXT .. TEXT)
  end, { compress = true })
end

--- A body that does not shrink is sent as it was, and a spec that
--- gives compress a negative threshold is refused.
local function test_incompressible_bytes_stay_and_a_bad_spec_is_refused()
  local noise: mut {string} = {}
  local state = 12345
  for i = 1, 2000 do
    state = (state * 1103515245 + 12345) % 2147483648
    noise[i] = string.char((state // 65536) % 256)
  end
  local random = table.concat(noise)
  serving(function(_req: Server.Request): Server.Reply
    return { status = 200, headers = { ["Content-Type"] = "application/json" }, body = random }
  end, function(address: Net.Address)
    local p = peer(address)
    send(p, get("/", "Accept-Encoding: gzip\r\n"))
    local got = reply(p)
    assert(got.body == random and got.headers["content-encoding"] == nil)
    assert(got.headers["vary"] == "Accept-Encoding")
  end, { compress = true })
  local spec: Server.ServeSpec = {
    handle = function(_req: Server.Request): Server.Reply return { status = 200 } end,
    listeners = { Net.tcp("127.0.0.1", 0) }, compress = { min_bytes = -1 },
  }
  local ok, err = pcall(function() local _, _ = Server.serve(spec) end)
  assert(not ok and tostring(err):find("spec.compress.min_bytes", 1, true) ~= nil, tostring(err))
end

--- A spec, or its limits, with a field it has none of raises, naming it:
--- a misspelled limit would leave the server with none.
local function test_a_spec_or_limits_field_it_has_none_of_is_refused()
  -- A server whose spec is let through stops once it listens, so a
  -- missing refusal fails the test rather than serve forever.
  local function refused(fields: string): string
    local chunk = assert(load("local Server, Net, handle = ...\n" ..
        "return pcall(Server.serve, { listeners = { Net.tcp('127.0.0.1', 0) }, handle = handle," ..
        " on_ready = function(_, server) server:stop() end, " .. fields .. " })"))
    local ok, err = chunk(Server, Net, echo)
    assert(ok == false)
    return tostring(err)
  end
  assert(refused("timeout = 5"):find("spec has no field timeout", 1, true) ~= nil)
  assert(refused("limits = { body = 10 }"):find("spec.limits has no field body", 1, true) ~= nil)
  assert(refused("limits = { [1] = 10 }"):find("spec.limits has no field 1", 1, true) ~= nil)
end

--- A compress table with a field it has none of raises, naming it, as
--- limits does.
local function test_a_compress_table_with_an_unknown_field_is_refused()
  -- A chunk loaded from text, since the checker refuses a table of the
  -- wrong shape where a spec is written.
  local function refused(compress: string): string
    local chunk = assert(load("local Server, Net, handle = ...\n" ..
        "return pcall(Server.serve, { listeners = { Net.tcp('127.0.0.1', 0) }, handle = handle," ..
        " compress = " .. compress .. " })"))
    local ok, err = chunk(Server, Net, echo)
    assert(ok == false)
    return tostring(err)
  end
  assert(refused("{ min_byte = 10 }"):find("spec.compress has no field min_byte", 1, true) ~= nil)
  assert(refused("{ min_bytes = 1.5 }"):find("spec.compress.min_bytes", 1, true) ~= nil)
  assert(refused("{ min_bytes = -1 }"):find("spec.compress.min_bytes", 1, true) ~= nil)
  assert(refused("'yes'"):find("spec.compress must be", 1, true) ~= nil)
end

--- A reply the handler marks `Cache-Control: no-transform` is sent as it
--- is, the opt-out for a reply that mixes a secret with the client's input.
local function test_no_transform_opts_a_reply_out()
  serving(function(_req: Server.Request): Server.Reply
    return { status = 200, headers = { ["Content-Type"] = "text/html", ["Cache-Control"] = "private, no-transform" },
      body = TEXT }
  end, function(address: Net.Address)
    local p = peer(address)
    send(p, get("/", "Accept-Encoding: gzip, zstd\r\n"))
    local got = reply(p)
    assert(got.body == TEXT and got.headers["content-encoding"] == nil and got.headers["vary"] == nil)
  end, { compress = true })
end

--- A Reader body that fails after the head has gone is cut short with
--- its compressor between it and the wire: the connection ends, the
--- Reader under the compressor is closed, and the failure goes to
--- on_error. The failing Reader is a gzip decoder over bytes that are
--- no gzip, since a Reader of the test's own would add to the errors
--- the checker pins for this file; the peer is closed by hand for the
--- same reason.
local function test_a_compressed_reader_that_fails_midway_is_closed_and_reported()
  local source = Stream.from_string(("not gzip at all, but long enough to read\n"):rep(60))
  local troubles = troubles_of(function(_req: Server.Request): Server.Reply
    local decoder = assert(Compress.decoder("gzip"))
    return { status = 200, headers = TEXT_TYPE, body = Stream.transform(source, decoder) }
  end, function(address: Net.Address)
    local p = peer(address)
    send(p, get("/", "Accept-Encoding: gzip\r\n"))
    assert(line(p) == "HTTP/1.1 200 OK")
    while more(p) do end
    local _, _ = p.conn:close()
  end, { compress = true })
  local piece, _ = source:read()
  assert(piece == nil, "the Reader under the compressor was closed")
  assert(#troubles == 1 and trouble_at(troubles, 1):find("the reply's body", 1, true) ~= nil, troubles[1])
end

--- A HEAD whose reply has a compressible Reader body has it closed
--- unread, and the head of the GET is sent.
local function test_a_compressed_reader_on_a_head_is_closed()
  local source = Stream.from_string(TEXT)
  serving(function(_req: Server.Request): Server.Reply
    return { status = 200, headers = TEXT_TYPE, body = source }
  end, function(address: Net.Address)
    local p = peer(address)
    send(p, "HEAD / HTTP/1.1\r\nHost: test\r\nAccept-Encoding: gzip\r\n\r\n")
    local got = reply(p, "HEAD")
    assert(got.status == 200 and got.body == "" and got.headers["content-encoding"] == "gzip")
    assert(got.headers["transfer-encoding"] == "chunked")
    local _, _ = p.conn:close()
  end, { compress = true })
  local piece, _ = source:read()
  assert(piece == nil, "the Reader was closed unread")
end

--- A streamed body that says "start", then asks `req.gone` every 20 ms for
--- up to 3 s, noting how long after `left_ns` it saw the client gone, and
--- ends.
local class Watching is Stream.Reader
  req: Server.Request
  mut started: boolean
  mut seen_ns?: integer
  mut asked: integer

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    if not self.started then
      self.started = true
      return "data: start\n\n"
    end
    local until_ns = Clock.monotonic_ns() + Clock.seconds(3)
    while Clock.monotonic_ns() < until_ns do
      self.asked = self.asked + 1
      if self.req.gone() then
        self.seen_ns = Clock.monotonic_ns()
        return false
      end
      assert(Clock.sleep(Clock.ms(20)))
    end
    return false
  end

  function close(self): (true) | (nil, Failure)
    return true
  end
end

local EVENTS <const>: {string: string} = { ["Content-Type"] = "text/event-stream" }

--- A streamed body that says "start", then waits on `req.wait_gone` for
--- up to 3 s, noting when it saw the client gone, and ends.
local class Waiting is Stream.Reader
  req: Server.Request
  mut started: boolean
  mut seen_ns?: integer

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    if not self.started then
      self.started = true
      return "data: start\n\n"
    end
    if self.req.wait_gone(Clock.seconds(3)) then self.seen_ns = Clock.monotonic_ns() end
    return false
  end

  function close(self): (true) | (nil, Failure)
    return true
  end
end

--- A streamed body that asks `req.gone` sees the client close within a
--- second, rather than at its next write.
local function test_a_streamed_body_sees_the_client_go_at_once()
  local watching: Watching? = nil
  local closed_ns = 0
  serving(function(req: Server.Request): Server.Reply
    local made: Watching = { req = req, started = false, seen_ns = nil, asked = 0, skip = nil }
    watching = made
    return { status = 200, headers = EVENTS, body = made }
  end, function(address: Net.Address)
    local p = peer(address)
    send(p, get("/events"))
    assert(line(p) == "HTTP/1.1 200 OK")
    while not p.buf:find("data: start", 1, true) do assert(more(p)) end
    -- The body asks while the client is still there, and is told no.
    assert(Clock.sleep(Clock.ms(100)))
    assert(not assert(watching).req.gone())
    closed_ns = Clock.monotonic_ns()
    local _, _ = p.conn:close()
    local until_ns = closed_ns + Clock.seconds(2)
    while assert(watching).seen_ns == nil and Clock.monotonic_ns() < until_ns do
      assert(Clock.sleep(Clock.ms(10)))
    end
  end)
  local seen = assert(watching)
  assert(seen.asked > 1, "the body asked before the client went")
  local seen_ns = assert(seen.seen_ns, "the body never saw the client go")
  assert(seen_ns - closed_ns < Clock.seconds(1), tostring(seen_ns - closed_ns))
end

--- A streamed body that says "start", then waits for a notice that
--- never comes but its close, which returns the end: a stream of events
--- that knows nothing of its client.
local class Quiet is Stream.Reader
  notifier: Poll.Notifier
  mut started: boolean
  mut closed_ns?: integer

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    if not self.started then
      self.started = true
      return "data: start\n\n"
    end
    while self.closed_ns == nil do
      local ok, why = self.notifier:wait(Clock.seconds(5))
      if not ok then return nil, Failure.of_words(why.message) end
    end
    return false
  end

  function close(self): (true) | (nil, Failure)
    if self.closed_ns == nil then self.closed_ns = Clock.monotonic_ns() end
    self.notifier:notify_all()
    return true
  end
end

--- The server closes a quiet Reader reply that lasts as long as its
--- client (`until_gone`) as the client leaves, under compression too,
--- where the Reader is wrapped, and says no trouble.
local function test_the_server_closes_a_quiet_reply_as_its_client_leaves()
  for _, compress in ipairs({ false, true }) do
    local quiet: Quiet? = nil
    local left_ns = 0
    local troubles = troubles_of(function(_req: Server.Request): Server.Reply
      local made: Quiet = { notifier = Poll.notifier(), started = false, closed_ns = nil, skip = nil }
      quiet = made
      return { status = 200, headers = TEXT_TYPE, body = made, until_gone = true }
    end, function(address: Net.Address)
      local p = peer(address)
      send(p, get("/events", "Accept-Encoding: gzip\r\n"))
      assert(line(p) == "HTTP/1.1 200 OK")
      local until_ns = Clock.monotonic_ns() + Clock.seconds(2)
      while (quiet == nil or not assert(quiet).started) and Clock.monotonic_ns() < until_ns do
        assert(Clock.sleep(Clock.ms(5)))
      end
      assert(Clock.sleep(Clock.ms(100)))
      assert(assert(quiet).closed_ns == nil, "closed while its client was there")
      left_ns = Clock.monotonic_ns()
      local _, _ = p.conn:close()
      until_ns = left_ns + Clock.seconds(2)
      while assert(quiet).closed_ns == nil and Clock.monotonic_ns() < until_ns do
        assert(Clock.sleep(Clock.ms(5)))
      end
    end, { compress = compress })
    local closed_ns = assert(assert(quiet).closed_ns, "the server never closed the Reader")
    -- At once on Linux; macOS asks each 250 ms.
    assert(closed_ns - left_ns < Clock.ms(500), tostring(closed_ns - left_ns))
    assert(#troubles == 0, troubles[1])
  end
end

--- The server compresses at most 32 Reader replies at once. The next
--- goes as the handler gave it, its `Vary` still said, while a whole body
--- is compressed as before; and a reply that ends, by its HEAD, its last byte
--- or its client's leaving, makes room for another.
local function test_a_bound_holds_the_reader_replies_compressed_at_once()
  local quiets: mut {Quiet} = {}
  local troubles = troubles_of(function(req: Server.Request): Server.Reply
    if req.path == "/whole" then return { status = 200, headers = TEXT_TYPE, body = TEXT } end
    if req.path == "/short" then
      return { status = 200, headers = TEXT_TYPE, body = Stream.from_string(TEXT) }
    end
    local made: Quiet = { notifier = Poll.notifier(), started = false, closed_ns = nil, skip = nil }
    quiets[#quiets + 1] = made
    return { status = 200, headers = TEXT_TYPE, body = made, until_gone = true }
  end, function(address: Net.Address)
    local open: mut {Peer} = {}
    --- The Content-Encoding of a new reply that stays open, "" for none.
    local function streamed(): string
      local p = peer(address)
      open[#open + 1] = p
      send(p, get("/", "Accept-Encoding: gzip\r\n"))
      assert(line(p) == "HTTP/1.1 200 OK")
      local coding, varies = "", false
      while true do
        local said = line(p):lower()
        if said == "" then break end
        coding = said:match("^content%-encoding: (.*)$") or coding
        varies = varies or said == "vary: accept-encoding"
      end
      assert(varies)
      return coding
    end
    local p = peer(address)
    for _ = 1, 33 do
      send(p, "HEAD /short HTTP/1.1\r\nHost: h\r\nAccept-Encoding: gzip\r\n\r\n")
      assert(reply(p, "HEAD").headers["content-encoding"] == "gzip")
      send(p, get("/short", "Accept-Encoding: gzip\r\n"))
      assert(reply(p).headers["content-encoding"] == "gzip")
    end
    for i = 1, 32 do
      assert(streamed() == "gzip", tostring(i))
    end
    assert(streamed() == "")
    send(p, get("/whole", "Accept-Encoding: gzip\r\n"))
    assert(reply(p).headers["content-encoding"] == "gzip")
    local _, _ = open[1]!.conn:close()
    local until_ns = Clock.monotonic_ns() + Clock.seconds(5)
    while quiets[1]!.closed_ns == nil and Clock.monotonic_ns() < until_ns do
      assert(Clock.sleep(Clock.ms(5)))
    end
    -- The reply ends a moment after its Reader is closed.
    local coding = streamed()
    while coding == "" and Clock.monotonic_ns() < until_ns do
      assert(Clock.sleep(Clock.ms(5)))
      coding = streamed()
    end
    assert(coding == "gzip")
    for _, each in ipairs(open) do
      local _, _ = each.conn:close()
    end
  end, { compress = true })
  assert(#troubles == 0, troubles[1])
end

--- A Reader of "one two three" in three pieces, 30 ms apart.
local class Slow is Stream.Reader
  mut at: integer

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    self.at = self.at + 1
    if self.at > 3 then return false end
    if self.at > 1 then assert(Clock.sleep(Clock.ms(30))) end
    local piece = ({ "one ", "two ", "three" })[self.at]
    if piece == nil then return false end
    return piece
  end

  function close(self): (true) | (nil, Failure)
    return true
  end
end

--- A Reader that waits between its pieces, sent to an HTTP/1.0 client
--- that half-closes after its request and still reads, arrives whole:
--- only a reply marked `until_gone` ends with its client.
local function test_a_client_that_half_closes_still_gets_a_slow_reply_whole()
  serving(function(_req: Server.Request): Server.Reply
    local slow: Slow = { at = 0, skip = nil }
    return { status = 200, headers = TEXT_TYPE, body = slow }
  end, function(address: Net.Address)
    local p = peer(address)
    send(p, "GET / HTTP/1.0\r\nHost: test\r\n\r\n")
    assert(p.conn:shutdown("write"))
    while more(p) do end
    assert(p.buf:sub(-#"one two three") == "one two three", p.buf)
  end)
end

--- A streamed body waiting on `req.wait_gone` is not woken by a request
--- the client pipelines, and wakes as the client closes.
local function test_a_streamed_body_waiting_for_the_client_wakes_as_it_goes()
  local waiting: Waiting? = nil
  local closed_ns = 0
  serving(function(req: Server.Request): Server.Reply
    if req.path == "/next" then return echo(req) end
    local made: Waiting = { req = req, started = false, seen_ns = nil, skip = nil }
    waiting = made
    return { status = 200, headers = EVENTS, body = made }
  end, function(address: Net.Address)
    local p = peer(address)
    send(p, get("/events"))
    assert(line(p) == "HTTP/1.1 200 OK")
    while not p.buf:find("data: start", 1, true) do assert(more(p)) end
    send(p, get("/next"))
    assert(Clock.sleep(Clock.ms(200)))
    assert(assert(waiting).seen_ns == nil, "the pipelined request read as the client gone")
    closed_ns = Clock.monotonic_ns()
    local _, _ = p.conn:close()
    local until_ns = closed_ns + Clock.seconds(2)
    while assert(waiting).seen_ns == nil and Clock.monotonic_ns() < until_ns do
      assert(Clock.sleep(Clock.ms(5)))
    end
  end)
  local seen_ns = assert(assert(waiting).seen_ns, "the body never saw the client go")
  -- At once on Linux; macOS asks each 250 ms.
  assert(seen_ns - closed_ns < Clock.ms(500), tostring(seen_ns - closed_ns))
end

--- A request the client pipelines while a reply streams leaves `gone`
--- false and is read and replied to once the stream ends.
local function test_a_request_pipelined_during_a_stream_gets_its_reply()
  local _time <close> = HeldClock.hold()
  local watching: Watching? = nil
  serving(function(req: Server.Request): Server.Reply
    if req.path == "/next" then return echo(req) end
    local made: Watching = { req = req, started = false, seen_ns = nil, asked = 0, skip = nil }
    watching = made
    return { status = 200, headers = EVENTS, body = made }
  end, function(address: Net.Address)
    local p <close> = peer(address)
    send(p, get("/events"))
    assert(line(p) == "HTTP/1.1 200 OK")
    while not p.buf:find("data: start", 1, true) do assert(more(p)) end
    send(p, get("/next"))
    -- The stream runs its 3 s out, asking all the while, and ends.
    while not p.buf:find("\r\n0\r\n\r\n", 1, true) do assert(more(p)) end
    p.buf = p.buf:sub(assert(p.buf:find("\r\n0\r\n\r\n", 1, true)) + 7)
    local got = reply(p)
    assert(got.status == 200 and got.body == "GET /next  ", got.body)
  end, { timeout_ns = Clock.seconds(10) })
  local seen = assert(watching)
  assert(seen.seen_ns == nil, "the pipelined request read as the client gone")
  assert(seen.asked > 10, tostring(seen.asked))
end

--- A client that pipelines faster than it is answered leaves the server
--- no wait between requests: another client is served meanwhile, not
--- after the last of them.
local function test_a_client_that_pipelines_without_pause_does_not_hold_the_others()
  local most = 1000
  local flooded = 0
  local flooded_when_other_served: integer? = nil
  local said = assert(Server.serving({ handle = function(req: Server.Request): Server.Reply
    if req.path == "/other" then
      flooded_when_other_served = flooded
    elseif req.path == "/flood" then
      flooded = flooded + 1
    end
    return { status = 200 }
  end }, function(address: Net.Address)
    local flooding <close> = peer(address)
    local other <close> = peer(address)
    -- Both wait for a request, the flooding one first in turn.
    for _, p in ipairs({ flooding, other }) do
      assert(p.conn:write("GET / HTTP/1.1\r\nHost: a\r\n\r\n"))
      assert(reply(p).status == 200)
    end
    assert(flooding.conn:write(("GET /flood HTTP/1.1\r\nHost: a\r\n\r\n"):rep(most)))
    assert(other.conn:write("GET /other HTTP/1.1\r\nHost: a\r\n\r\n"))
    assert(reply(other).status == 200)
    for _ = 1, most do
      assert(reply(flooding).status == 200)
    end
  end))
  assert(#said == 0, table.concat(said, "\n"))
  assert(flooded == most, tostring(flooded))
  assert(assert(flooded_when_other_served) < most, "the other client was served after every pipelined request")
end

--- The collector is generational while a server runs, and back in the mode it had once the server ends.
local function test_the_collectors_mode_is_generational_while_serving()
  local before = collectgarbage("incremental")
  for _, mode in ipairs({ "incremental", "generational" }) do
    if mode == "generational" then collectgarbage("generational") end
    local during = ""
    serving(function(_: Server.Request): Server.Reply
      during = collectgarbage("incremental")
      return { status = 200 }
    end, function(address: Net.Address)
      local p <close> = peer(address)
      send(p, get("/"))
      assert(reply(p).status == 200)
    end)
    local after = collectgarbage("incremental")
    assert(during == "generational" and after == mode, during .. " then " .. after .. ", not " .. mode)
  end
  if before == "generational" then collectgarbage("generational") end
end

--- Small requests one after another on a kept connection, the client in the server's own process: the server's cost and
--- a small client's.
local function bench_a_request_on_a_kept_connection(b: Bench.B)
  local request = get("/")
  local n = b.n
  serving(function(_: Server.Request): Server.Reply
    return { status = 200, headers = { ["Content-Type"] = "text/plain" }, body = "hello\n" }
  end, function(address: Net.Address)
    local p <close> = peer(address)
    send(p, request)
    assert(more(p))
    local size = #p.buf
    for _ = 2, n do
      p.buf = ""
      send(p, request)
      assert(more(p) and #p.buf == size)
    end
  end)
end

--- A reply of about 6 KiB of JSON, compressed as the client asks, on a kept connection.
local function bench_a_reply_compressed_as_zstd(b: Bench.B)
  local lines: mut {string} = {}
  for i = 1, 100 do
    lines[i] = ('{"id":%d,"name":"thing %x","tags":["a","b%d"],"score":%g}'):format(i, i * 7919, i % 17, i / 7)
  end
  local body = table.concat(lines, "\n")
  local request = get("/", "Accept-Encoding: zstd\r\n")
  local n = b.n
  b.bytes = #body
  assert(Server.serving({ compress = true, handle = function(_: Server.Request): Server.Reply
    return { status = 200, headers = TEXT_TYPE, body = body }
  end }, function(address: Net.Address)
    local p <close> = peer(address)
    for _ = 1, n do
      send(p, request)
      assert(reply(p).headers["content-encoding"] == "zstd")
    end
  end))
end

--- A server that is suspended refuses its clients and closes those it had, and one that resumes serves at the same port.
local function test_a_server_is_suspended_and_resumes()
  local served = 0
  local said = assert(Server.serving({ handle = function(_: Server.Request): Server.Reply
    served = served + 1
    return { status = 200, body = "hi" }
  end }, function(address: Net.Address, server: Net.Server)
    local url = "http://127.0.0.1:" .. tostring(address.port) .. "/"
    local kept <close> = assert(Net.connect(address))
    for round = 1, 3 do
      assert(assert(Http.get(url, { timeout_ns = Clock.seconds(5) })).body == "hi")
      assert(served == round)
      server:suspend()
      server:suspend()
      local refused, why = Net.connect(address)
      assert(refused == nil and why.errno == sys.ECONNREFUSED, tostring(why))
      assert(server:resume())
      assert(server:resume())
    end
    assert(kept:read() == false, "a connection from before is closed")
    -- One task may do so as another one brings it back, and nothing goes on accepting that cannot wait.
    local tasks = {
      Poll.spawn(function()
        server:suspend()
        assert(server:resume())
        server:suspend()
      end),
      Poll.spawn(function() assert(server:resume()) end),
    }
    for _, task in ipairs(tasks) do
      assert(task:join())
    end
    assert(server:resume())
    local spent = Clock.cpu_ns()
    assert(Clock.sleep(Clock.ms(200)))
    assert(Clock.cpu_ns() - spent < Clock.ms(150))
    assert(assert(Http.get(url, { timeout_ns = Clock.seconds(5) })).body == "hi")
    server:suspend()
    local _taken <close> = assert(Net.listen(address))
    local again, busy = server:resume()
    assert(again == nil and tostring(busy):find("Address in use", 1, true) ~= nil, tostring(busy))
  end))
  assert(#said == 0, said[1])
end
