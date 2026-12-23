--- Benches of the HTTP modules on ordinary input.
local Bench = require("cosmic.bench")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Message = require("cosmic.http.message")
local Multipart = require("cosmic.http.multipart")
local Net = require("cosmic.net")
local Server = require("cosmic.http.server")
local Sse = require("cosmic.http.sse")
local Stream = require("cosmic.stream")
local Tls = require("cosmic.tls")
local TlsFixture = require("internal.build.tls_fixture")
local Test = require("cosmic.test")
local WebSocket = require("cosmic.http.websocket")

Test.policy{ loopback = { "127.0.0.1" }, grants = { { path = "testdata/tls", letters = "r" } } }

--- One event as a model's API streams it.
local EVENT <const> = "data: {\"id\":\"gen-1766500000-abcdefghij\",\"provider\":\"Anthropic\",\"model\":\"anthropic/claude\"," ..
  "\"object\":\"chat.completion.chunk\",\"created\":1766500000,\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\"," ..
  "\"content\":\" hello\"},\"finish_reason\":null,\"native_finish_reason\":null,\"logprobs\":null}]}\n\n"

--- An event stream read, an event in each chunk.
local function bench_sse_read_an_event_a_chunk(b: Bench.B)
  local left, seen = b.n, 0
  assert(Sse.read(function(): (string | false) | (nil, Failure)
    if left == 0 then return false end
    left = left - 1
    return EVENT
  end, function(_: string): boolean
    seen = seen + 1
    return true
  end))
  assert(seen == b.n)
end

--- An event stream read, 40 events in each chunk.
local function bench_sse_read_40_events_a_chunk(b: Bench.B)
  local chunk = EVENT:rep(40)
  local left, seen = b.n, 0
  b.reset()
  assert(Sse.read(function(): (string | false) | (nil, Failure)
    if left == 0 then return false end
    left = left - 1
    return chunk
  end, function(_: string): boolean
    seen = seen + 1
    return true
  end))
  assert(seen == b.n * 40)
end

local function bench_sse_format(b: Bench.B)
  local data = EVENT:sub(7, -3)
  for i = 1, b.n do
    assert(#Sse.format({ event = "delta", id = tostring(i), data = data }) > 100)
  end
end

local function serving(handle: function(Server.Request): Server.Reply, client: function(string), tls?: Tls.Certs)
  local troubles = assert(Server.serving({ handle = handle, tls = tls }, function(address: Net.Address)
    client((if tls ~= nil then "https://localhost:" else "http://127.0.0.1:" end) .. tostring(assert(address.port)))
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

--- A small GET on a kept connection, client and server in one process.
local function bench_http_get_small(b: Bench.B)
  serving(function(_: Server.Request): Server.Reply
    return { status = 200, headers = { ["Content-Type"] = "text/plain" }, body = "hello\n" }
  end, function(base: string)
    assert(Http.get(base .. "/", { timeout_ns = Clock.seconds(30) }))
    b.reset()
    for _ = 1, b.n do
      assert(assert(Http.get(base .. "/", { timeout_ns = Clock.seconds(30) })).body == "hello\n")
    end
  end)
end

--- A 1 MiB body got on a kept connection.
local function bench_http_get_1_mib(b: Bench.B)
  local big = ("x"):rep(1024 * 1024)
  serving(function(_: Server.Request): Server.Reply
    return { status = 200, headers = { ["Content-Type"] = "text/plain" }, body = big }
  end, function(base: string)
    assert(Http.get(base .. "/", { timeout_ns = Clock.seconds(30) }))
    b.reset()
    for _ = 1, b.n do
      assert(#assert(Http.get(base .. "/", { timeout_ns = Clock.seconds(30) })).body == #big)
    end
  end)
end

--- A 1 MiB body posted on a kept connection and read whole.
local function bench_http_post_1_mib(b: Bench.B)
  local big = ("x"):rep(1024 * 1024)
  serving(function(req: Server.Request): Server.Reply
    return { status = 200, headers = { ["Content-Type"] = "text/plain" }, body = tostring(#assert(Stream.read_all(req.body))) }
  end, function(base: string)
    b.reset()
    for _ = 1, b.n do
      assert(assert(Http.request("POST", base .. "/", { timeout_ns = Clock.seconds(30), body = big })).status == 200)
    end
  end)
end

local class Events is Stream.Reader
  mut left: integer
  function read(self, _max?: integer): (string | false) | (nil, Failure)
    if self.left == 0 then return false end
    self.left = self.left - 1
    return EVENT
  end
  function close(self): (true) | (nil, Failure) return true end
end

--- A chunked body of 200 events of a stream, as a proxy or an API sends it.
local function bench_http_chunked_200(b: Bench.B)
  serving(function(_: Server.Request): Server.Reply
    local body: Events = { left = 200, skip = nil }
    return { status = 200, headers = { ["Content-Type"] = "text/event-stream" }, body = body }
  end, function(base: string)
    b.reset()
    for _ = 1, b.n do
      assert(#assert(Http.get(base .. "/", { timeout_ns = Clock.seconds(30) })).body == 200 * #EVENT)
    end
  end)
end

--- A small GET over TLS on a kept connection.
local function bench_https_get_small(b: Bench.B)
  local pair = TlsFixture.pair("a")
  serving(function(_: Server.Request): Server.Reply
    return { status = 200, headers = { ["Content-Type"] = "text/plain" }, body = "hello\n" }
  end, function(base: string)
    local opts: Http.GetOptions = { timeout_ns = Clock.seconds(30), roots = "none", ca = assert(Fs.read("testdata/tls/ca.pem")) }
    assert(Http.get(base .. "/", opts))
    b.reset()
    for _ = 1, b.n do
      assert(assert(Http.get(base .. "/", opts)).body == "hello\n")
    end
  end, Tls.certs(Tls.static({ pair })))
end

--- A 1 MiB body got over TLS.
local function bench_https_get_1_mib(b: Bench.B)
  local big = ("x"):rep(1024 * 1024)
  local pair = TlsFixture.pair("a")
  serving(function(_: Server.Request): Server.Reply
    return { status = 200, headers = { ["Content-Type"] = "text/plain" }, body = big }
  end, function(base: string)
    local opts: Http.GetOptions = { timeout_ns = Clock.seconds(30), roots = "none", ca = assert(Fs.read("testdata/tls/ca.pem")) }
    assert(Http.get(base .. "/", opts))
    b.reset()
    for _ = 1, b.n do
      assert(#assert(Http.get(base .. "/", opts)).body == #big)
    end
  end, Tls.certs(Tls.static({ pair })))
end

local function echo_bench(b: Bench.B, size: integer, kind: string)
  local data = ("x"):rep(size)
  serving(function(req: Server.Request): Server.Reply
    return WebSocket.accept(req, function(ws: WebSocket.Socket)
      while true do
        local got = ws:receive()
        if got == nil or got.kind == "close" then return end
        assert(ws:send(got.data, got.kind))
      end
    end)
  end, function(base: string)
    local ws = assert(WebSocket.connect((base:gsub("^http", "ws"))))
    b.reset()
    for _ = 1, b.n do
      assert(ws:send(data, kind))
      assert(#assert(ws:receive()).data == size)
    end
    local _, _ = ws:close()
  end)
end

local function bench_websocket_echo_100(b: Bench.B) echo_bench(b, 100, "text") end
local function bench_websocket_echo_64k(b: Bench.B) echo_bench(b, 65000, "binary") end

local function form(files: integer, size: integer): string
  local parts: mut {string} = {}
  for i = 1, files do
    parts[#parts + 1] = "--XXboundary\r\nContent-Disposition: form-data; name=\"f" .. tostring(i) ..
      "\"; filename=\"cat.png\"\r\nContent-Type: image/png\r\n\r\n" .. ("\1\2\3xabyz"):rep(size // 8) .. "\r\n"
  end
  return table.concat(parts) .. "--XXboundary--\r\n"
end

local function read_form(body: string, parts: integer)
  local reader = assert(Multipart.reader(Stream.from_string(body, 16384), { boundary = "XXboundary" }))
  local n = 0
  while true do
    local part, why = reader:next_part()
    if part == nil then error(tostring(why)) end
    if part == false then break end
    n = n + 1
    assert(Stream.read_all(part.body))
  end
  assert(n == parts)
end

local function bench_multipart_20_fields(b: Bench.B)
  local body = form(20, 32)
  b.reset()
  for _ = 1, b.n do
    read_form(body, 20)
  end
end

local function bench_multipart_1_mib(b: Bench.B)
  local body = form(1, 1024 * 1024)
  b.reset()
  for _ = 1, b.n do
    read_form(body, 1)
  end
end

local REQUEST <const> = "GET /static/app.js?v=12 HTTP/1.1\r\nHost: example.com:8080\r\nConnection: keep-alive\r\n" ..
  "User-Agent: Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36\r\n" ..
  "Accept: */*\r\nSec-Fetch-Site: same-origin\r\nSec-Fetch-Mode: no-cors\r\n" ..
  "Sec-Fetch-Dest: script\r\nReferer: http://example.com:8080/\r\nAccept-Encoding: gzip, deflate, br, zstd\r\n" ..
  "Accept-Language: en-US,en;q=0.9\r\nCookie: session=abcdefghijklmnopqrstuvwxyz0123456789; theme=dark\r\n\r\n"

local function bench_message_read_request(b: Bench.B)
  for _ = 1, b.n do
    assert(Message.request_reader():feed(REQUEST).status == "done")
  end
end

local function bench_message_format_request(b: Bench.B)
  local headers: {string: string} = { Host = "example.com", Accept = "*/*", ["User-Agent"] = "cosmic", ["X-Id"] = "123" }
  for _ = 1, b.n do
    assert(Message.format_request({ method = "GET", target = "/a", headers = headers }))
  end
end
