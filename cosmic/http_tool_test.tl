--- cosmic.http's tests that need the program itself, apart from
--- cosmic/http_test.tl's so those stand while the tree moves:
--- $SSL_CERT_FILE, which only a fresh process started from the program
--- reads, and a client in a process of its own beside a local
--- server that sees the request as sent. The CA roots the binary's own
--- database carries are read in cosmic/http_store_test.tl.

local Child = require("cosmic.child")
local Compress = require("cosmic.compress")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local _ = require("internal.build.standalone")
--- What the scripts its tests run standalone require, which a child
--- is typed and run against only where the closure holds it (`lua`).
local type _ = require("cosmic.http")
local Clock = require("cosmic.clock")

--- Requests to a local port, closed or one a test serves, which a
--- loopback alone reaches: the worker runs offline, and is keyed. And
--- the program itself, which its tests start only to run a script
--- standalone (`lua`, [`internal.build.standalone`]).
Test.policy{ profiles = { "cosmic" }, loopback = { "127.0.0.1" },
  grants = { { path = "testdata/tls", letters = "r" } } }

--- What a fresh process, $SSL_CERT_FILE naming `cert_file`, is told
--- when it opens a closed local port: the roots, that file's included,
--- are loaded once per process, at its first request over https.
local function refused_with_cert_file(tmp: string, cert_file: string): string
  local script = tmp .. "/open.tl"
  assert(Fs.write(script, [[
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local _, trouble = Http.open("https://127.0.0.1:1/", { timeout_ns = Clock.seconds(60), connect_timeout_ns = Clock.seconds(2) })
local _, _ = Fs.stdout:write(tostring(trouble))
]]))
  local started = Test.cosmic({ "--standalone", script },
    { env = { SSL_CERT_FILE = cert_file, XDG_CACHE_HOME = tmp .. "/cache" },
      stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.code == 0, tostring(result.stderr))
  return result.stdout or ""
end

--- $SSL_CERT_FILE naming what holds no certificates -- a directory, a
--- named pipe, or a file of anything else -- adds none and refuses
--- nothing: a request fails as it would without it. Reading a directory
--- by the size that seeking to its end gives would ask for more memory
--- than there is, and opening a pipe without O_NONBLOCK would wait for a
--- writer forever.
local function test_a_cert_file_holding_no_certificates_is_passed_over(tmp: string)
  local junk = tmp .. "/junk.pem"
  assert(Fs.write(junk, "no certificate here\n"))
  local pipe = tmp .. "/pipe.pem"
  assert(sys.mkfifo(pipe))
  for _, cert_file in ipairs({ tmp, junk, pipe, tmp .. "/missing.pem" }) do
    local trouble = refused_with_cert_file(tmp, cert_file)
    assert(not trouble:find("SSL_CERT_FILE", 1, true), cert_file .. ": " .. trouble)
    assert(trouble:lower():find("connect", 1, true) ~= nil, cert_file .. ": " .. trouble)
  end
end

--- A caught signal ending a wait on a stalled connection is tested here,
--- not in cosmic/http_test.tl: the scripted transport closes after its
--- reply, and a server that stalls runs beside a blocking client only in
--- a process of its own.
---
--- A client of this program running `body`, a standalone script's
--- function of its arguments, against a local server that stalls: once
--- the client has written `marker`, which it does just before the call
--- that is to wait, it is sent SIGINT, and what it printed is returned.
--- `serve` is the server's side: it gets the accepted connection and
--- the request's head, and writes what it will, then stalls.
local function interrupted(tmp: string, body: string,
                           serve: function(Net.Conn, string)): string
  local script = tmp .. "/client.tl"
  assert(Fs.write(script, [[
local Fs = require("cosmic.fs")
local Clock = require("cosmic.clock")
local Http = require("cosmic.http")
local Signal = require("cosmic.signal")
return function(argv: {string}): integer
  local url, marker = (argv[1] or ""), (argv[2] or "")
  local guard = assert(Signal.guard())
]] .. body .. [[
  local caught = assert(guard:release())
  local _, _ = Fs.stdout:write(" " .. tostring(caught))
  return 0
end
]]))
  local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(20) }))
  local url = "http://127.0.0.1:" .. tostring(assert(server.address.port)) .. "/"
  local marker = tmp .. "/marker"
  local started = Test.cosmic({ "--standalone", script, url, marker },
    { timeout_ns = Child.FOREVER, stdout = "capture", stderr = "capture" })
  local child <close> = assert(Child.start(started.argv, started.options))
  local conn <close> = assert(server:accept())
  local head = ""
  while not head:find("\r\n\r\n", 1, true) do head = head .. Test.chunk(conn) end
  serve(conn, head)
  for _ = 1, 2000 do
    if assert(Fs.status(marker)).exists then break end
    assert(sys.nanosleep(Clock.ms(10)))
  end
  assert(assert(Fs.status(marker)).exists, "the client never reached its wait")
  assert(child:stop(sys.SIGINT))
  local result = assert(child:wait(Clock.seconds(20)))
  assert(result.code == 0, tostring(result.code) .. " " .. tostring(result.stderr))
  return result.stdout or ""
end

--- A body `read` that waits on a server that sent part of the body and
--- stalls ends when a guard catches a signal.
local function test_a_caught_signal_ends_a_read_that_waits(tmp: string)
  local said = interrupted(tmp, [[
  local response = assert(Http.open(url, { timeout_ns = Clock.seconds(60) }))
  local first, _ = response:read()
  assert(first == "part")
  assert(Fs.write(marker, ""))
  local data, why = response:read()
  local _, _ = Fs.stdout:write(tostring(data) .. " " .. tostring(why))
]], function(conn: Net.Conn, _head: string)
  assert(conn:write("HTTP/1.1 200 OK\r\nContent-Length: 100000\r\n\r\npart"))
end)
  assert(said == "nil interrupted " .. tostring(sys.SIGINT), said)
end

--- The same of a body that is decoded, whose next read goes on: it waits
--- until its task is cancelled.
local function test_a_caught_signal_ends_only_the_read_of_a_decoded_body(tmp: string)
  local packed = assert(Compress.encode("gzip", "part"))
  local said = interrupted(tmp, [[
  local response = assert(Http.open(url, { timeout_ns = Clock.seconds(60), decompress = true }))
  assert(Fs.write(marker, ""))
  local data, why = response:read()
  local _ = guard:take()
  local Poll = require("cosmic.poll")
  local next_why = ""
  Poll.run(function()
    local task = Poll.spawn(function()
      local _, later = response:read()
      next_why = tostring(later)
    end)
    local _, _ = Clock.sleep(Clock.ms(1))
    task:cancel()
  end)
  local _, _ = Fs.stdout:write(tostring(data) .. " " .. tostring(why) .. ", " .. next_why)
]], function(conn: Net.Conn, _head: string)
  assert(conn:write(("HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: %d\r\n\r\n%s"):format(#packed, packed:sub(1, 4))))
end)
  assert(said:find("nil interrupted, cancelled ", 1, true) == 1, said)
end

--- A download that waits on a server that sent part of the body and
--- stalls fails "interrupted" when a guard catches a signal, and leaves
--- nothing at its path or beside it. The marker goes down once some of
--- the part is in the download's staged file, so the signal comes mid-body.
local function test_a_caught_signal_ends_a_download_that_waits(tmp: string)
  local said = interrupted(tmp, [[
  local target = marker .. ".target"
  local ok, why = Http.download(url, target, { timeout_ns = Clock.seconds(60) })
  local _, _ = Fs.stdout:write(tostring(ok) .. " " .. tostring(why))
]], function(conn: Net.Conn, _head: string)
  assert(conn:write("HTTP/1.1 200 OK\r\nContent-Length: 10000000\r\n\r\n" .. ("part"):rep(500000)))
  for _ = 1, 2000 do
    for _, name in ipairs((assert(Fs.list(tmp)))) do
      local st, _ = Fs.stat(tmp .. "/" .. name)
      if name:find(".target", 1, true) ~= nil and st ~= nil and st.size > 0 then
        assert(Fs.write(tmp .. "/marker", ""))
        return
      end
    end
    assert(sys.nanosleep(Clock.ms(10)))
  end
  error("the part never reached the staged file")
end)
  assert(said == "nil interrupted " .. tostring(sys.SIGINT), said)
  for _, name in ipairs((assert(Fs.list(tmp)))) do
    assert(not name:find(".target", 1, true), "left behind: " .. name)
  end
end

--- A request [`Http.request`] sends to a local server, as the server
--- read it, and what the client then printed: the status and body of
--- the server's "done", or why it failed. The client runs in a process
--- of its own, since a server in this one could not respond while the
--- request blocks. Only a server sees what [`Http.request`] sends:
--- the scripted transport's `sent` is a Response's, and the whole body
--- it returns has none.
local function served(tmp: string, method: string, body?: string): string, string
  local script = tmp .. "/request.tl"
  assert(Fs.write(script, [[
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
return function(argv: {string}): integer
  local body = argv[3]
  local got, trouble = Http.request((argv[1] or ""), (argv[2] or ""), if body ~= nil then { timeout_ns = 60000000000, body = body } else { timeout_ns = 60000000000 } end)
  local _, _ = Fs.stdout:write(if got ~= nil then tostring(got.status) .. " " .. got.body else tostring(trouble) end)
  return 0
end
]]))
  local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(20) }))
  local url = "http://127.0.0.1:" .. tostring(assert(server.address.port)) .. "/items/1"
  local args = { "--standalone", script, method, url }
  if body ~= nil then args[#args + 1] = body end
  local started = Test.cosmic(args, { timeout_ns = Child.FOREVER, stdout = "capture", stderr = "capture" })
  local child <close> = assert(Child.start(started.argv, started.options))
  local accepted, refused = server:accept()
  if accepted == nil then
    local died, _ = child:wait(Clock.seconds(5))
    error(tostring(refused) .. ": " .. (if died ~= nil then tostring(died.stderr) else "still running" end))
  end
  local conn <close> = accepted
  local request = ""
  local head_start = request:find("\r\n\r\n", 1, true)
  while head_start == nil do
    request = request .. Test.chunk(conn)
    head_start = request:find("\r\n\r\n", 1, true)
  end
  local head_end = head_start + 3
  -- The pattern takes digits only, and "0" is the default.
  local length = assert(tonumber(request:sub(1, head_end):lower():match("\r\ncontent%-length: *(%d+)") or "0"),
    "a Content-Length of digits")
  while #request < head_end + length do request = request .. Test.chunk(conn) end
  assert(conn:write("HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\ndone"))
  local _, _ = conn:close()
  local result = assert(child:wait(Clock.seconds(20)))
  assert(result.code == 0, tostring(result.code) .. " " .. tostring(result.stderr))
  return request, result.stdout or ""
end

--- A PUT reaches the server as a PUT carrying its body, and its response
--- comes back whole.
local function test_request_sends_a_put_with_its_body(tmp: string)
  local request, said = served(tmp, "PUT", "new item")
  assert(request:find("PUT /items/1 HTTP/1.1\r\n", 1, true) == 1, request)
  assert(request:sub(-#"\r\n\r\nnew item") == "\r\n\r\nnew item", request)
  assert(said == "200 done", said)
end

--- A DELETE reaches the server as a DELETE with no body.
local function test_request_sends_a_delete(tmp: string)
  local request, said = served(tmp, "DELETE")
  assert(request:find("DELETE /items/1 HTTP/1.1\r\n", 1, true) == 1, request)
  assert(request:sub(-4) == "\r\n\r\n", request)
  assert(not request:lower():find("content-length", 1, true), request)
  assert(said == "200 done", said)
end

--- The bytes of a TLS record from `conn`: its 5-byte header, then as
--- many bytes as the header says, with whatever `pending` already holds.
local function tls_record(conn: Net.Conn, pending: string): string
  local got = pending
  while #got < 5 do got = got .. Test.chunk(conn) end
  local length = string.unpack(">I2", got, 4)
  while #got < 5 + length do got = got .. Test.chunk(conn) end
  return got:sub(1, 5 + length)
end

--- A TLS 1.2 ServerHello for `hello`, a ClientHello record,
--- with `version` as its legacy_version: the ClientHello's session id,
--- the first ECDHE suite it offers, or `suite` where it is given, no
--- compression and no extensions.
local function server_hello(hello: string, version: integer, forced?: integer): string
  -- The record header is 5 bytes and the handshake header 4, then the
  -- client's version (2) and random (32): the session id's length is at 44.
  local at = 44
  local id_length = assert(hello:byte(at), "a ClientHello cut short")
  local session_id = hello:sub(at + 1, at + id_length)
  at = at + 1 + id_length
  local suites_length = string.unpack(">I2", hello, at)
  local offered: mut {integer: boolean} = {}
  for i = at + 2, at + 1 + suites_length, 2 do
    offered[string.unpack(">I2", hello, i)] = true
  end
  local suite = forced or 0
  for _, ecdhe in ipairs({ 0xC02C, 0xC030, 0xCCA9, 0xCCA8 }) do
    if suite == 0 and offered[ecdhe] == true then suite = ecdhe end
  end
  assert(suite ~= 0, "the client offers no ECDHE suite")
  local body = string.pack(">I2", version) .. string.rep("\1", 32) .. string.char(id_length) .. session_id ..
    string.pack(">I2", suite) .. "\0"
  local handshake = "\2" .. string.pack(">I3", #body) .. body
  return "\x16\x03\x03" .. string.pack(">I2", #handshake) .. handshake
end

--- A TLS 1.2 ServerHello whose legacy_version is TLS 1.3's (0x0304) is
--- refused at once, by a client that takes TLS 1.2 (`classical`),
--- with a fatal alert: AWS-LC sends decode_error (50). mbedtls 4.1.1
--- took the version (CVE-2026-115490), so a server that replied to fit
--- could finish a handshake with no ephemeral secret in its keys.
local function test_a_tls_1_2_server_hello_naming_tls_1_3_is_refused(tmp: string)
  local script = tmp .. "/hello.tl"
  assert(Fs.write(script, [[
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")

return function(argv: {string}): integer
  local _, trouble = Http.open((argv[1] or ""), { timeout_ns = Clock.seconds(10), classical = true })
  local _, _ = Fs.stdout:write(tostring(trouble))
  return 0
end
]]))
  local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(20) }))
  local url = "https://127.0.0.1:" .. tostring(assert(server.address.port)) .. "/"
  local started = Test.cosmic({ "--standalone", script, url }, { timeout_ns = Child.FOREVER, stdout = "capture", stderr = "capture" })
  local child <close> = assert(Child.start(started.argv, started.options))
  local conn <close> = assert(server:accept())
  local hello = tls_record(conn, "")
  assert(hello:byte(1) == 0x16 and hello:byte(6) == 1, "not a ClientHello")
  assert(conn:write(server_hello(hello, 0x0304)))
  conn:set_timeout(Clock.seconds(5))
  -- AWS-LC sends TLS 1.3's middlebox-compatibility ChangeCipherSpec
  -- record (type 20, a 1-byte body) before its alert: passed over.
  local ccs <const> = "\x14\x03\x03\x00\x01\x01"
  local answer = ""
  while #answer < 7 + #ccs do
    local more, _ = conn:read()
    if more == nil or more == false or more == "" then break end
    answer = answer .. more
  end
  if answer:sub(1, #ccs) == ccs then answer = answer:sub(#ccs + 1) end
  local _, _ = conn:close()
  local result = assert(child:wait(Clock.seconds(20)))
  assert(result.code == 0, tostring(result.stderr))
  local shown = answer:gsub(".", function(c: string): string
    return ("%02x"):format(assert(c:byte()))
  end)
  -- An alert record: type 21, a 2-byte body, level fatal (2), decode_error (50).
  assert(answer:byte(1) == 0x15 and answer:sub(4, 5) == "\0\2" and answer:byte(6) == 2 and answer:byte(7) == 50,
    "answered " .. shown .. "; the client said: " .. tostring(result.stdout))
end

--- A client takes TLS 1.3 only, unless it is classical: a server that
--- answers with TLS 1.2 is refused, and the error names the opt-in.
local function test_a_tls_1_2_server_is_refused_and_named(tmp: string)
  local script = tmp .. "/strict.tl"
  assert(Fs.write(script, [[
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")

return function(argv: {string}): integer
  local _, trouble = Http.open((argv[1] or ""), { timeout_ns = Clock.seconds(10) })
  local _, _ = Fs.stdout:write(tostring(trouble))
  return 0
end
]]))
  local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(20) }))
  local url = "https://127.0.0.1:" .. tostring(assert(server.address.port)) .. "/"
  local started = Test.cosmic({ "--standalone", script, url }, { timeout_ns = Child.FOREVER, stdout = "capture", stderr = "capture" })
  local child <close> = assert(Child.start(started.argv, started.options))
  local conn <close> = assert(server:accept())
  local hello = tls_record(conn, "")
  assert(hello:byte(1) == 0x16 and hello:byte(6) == 1, "not a ClientHello")
  assert(conn:write(server_hello(hello, 0x0303, 0xC02C)))
  conn:set_timeout(Clock.seconds(5))
  local _, _ = conn:read()
  local _, _ = conn:close()
  local result = assert(child:wait(Clock.seconds(20)))
  assert(result.code == 0, tostring(result.stderr))
  local said = tostring(result.stdout)
  assert(said:find("classical = true", 1, true) ~= nil, said)
end

--- Some servers drop a ClientHello they cannot answer with no alert: a
--- strict client's handshake that the server ends so names the opt-in
--- too, and a classical client's names none.
local function test_a_server_that_closes_after_the_hello_is_named(tmp: string)
  local script = tmp .. "/closed.tl"
  assert(Fs.write(script, [[
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")

return function(argv: {string}): integer
  local _, trouble = Http.open((argv[1] or ""), { timeout_ns = Clock.seconds(10), classical = argv[2] == "classical" })
  local _, _ = Fs.stdout:write(tostring(trouble))
  return 0
end
]]))
  local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(20) }))
  local url = "https://127.0.0.1:" .. tostring(assert(server.address.port)) .. "/"
  for _, mode in ipairs({ "strict", "classical" }) do
    local started = Test.cosmic({ "--standalone", script, url, mode }, { timeout_ns = Child.FOREVER, stdout = "capture", stderr = "capture" })
    local child <close> = assert(Child.start(started.argv, started.options))
    local conn = assert(server:accept())
    local hello = tls_record(conn, "")
    assert(hello:byte(1) == 0x16 and hello:byte(6) == 1, "not a ClientHello")
    local _, _ = conn:close()
    local result = assert(child:wait(Clock.seconds(20)))
    assert(result.code == 0, tostring(result.stderr))
    local said = tostring(result.stdout)
    assert(said ~= "nil", "the handshake did not fail")
    local named = said:find("classical = true", 1, true) ~= nil
    assert(named == (mode == "strict"), mode .. ": " .. said)
  end
end

--- $SSLKEYLOGFILE in the environment logs no session secret: a TLS
--- library that wrote every connection's keys to the file it names would
--- leak the traffic of a program that inherits it. A fresh process,
--- which has the variable from its start; a full handshake with a server
--- of the same process, since keys are logged only once the handshake
--- makes them. The request trusts the server by $SSL_CERT_FILE alone,
--- whose certificates are roots.
local function test_sslkeylogfile_logs_no_secrets(tmp: string)
  for _, name in ipairs({ "b.pem", "b.key", "ca.pem" }) do
    assert(Fs.write(tmp .. "/" .. name, (assert(Fs.read("testdata/tls/" .. name)))))
  end
  local script = tmp .. "/keylog.tl"
  assert(Fs.write(script, [[
local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Net = require("cosmic.net")
local Tls = require("cosmic.tls")

return function(argv: {string}): integer
  local dir = argv[1] or ""
  local function read(name: string): string return (assert(Fs.read(dir .. "/" .. name))) end
  assert(Net.serve{
    listeners = { Net.tcp("127.0.0.1", 0) },
    tls = Tls.certs(Tls.static({ { cert = read("b.pem"), key = read("b.key") } })),
    on_error = function(_: string) end,
    serve = function(conn: Net.Conn)
      if not conn:handshake() then return end
      local seen = ""
      while not seen:find("\r\n\r\n", 1, true) do
        local chunk, _ = conn:read()
        if chunk == nil or chunk == false then return end
        seen = seen .. chunk
      end
      local _, _ = conn:write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
    end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local port = assert(Array.at(addresses, 1).port)
      local got, why = Http.get("https://127.0.0.1:" .. tostring(port) .. "/",
        { timeout_ns = Clock.seconds(20) })
      server:stop()
      local _, _ = Fs.stdout:write(if got ~= nil then tostring(got.status) else tostring(why) end)
    end,
  })
  return 0
end
]]))
  local keylog = tmp .. "/keys.log"
  local started = Test.cosmic({ "--standalone", script, tmp },
    { env = { SSLKEYLOGFILE = keylog, SSL_CERT_FILE = tmp .. "/ca.pem", XDG_CACHE_HOME = tmp .. "/cache" },
      stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.code == 0, tostring(result.stderr))
  assert(result.stdout == "200", "the request: " .. tostring(result.stdout) .. " " .. tostring(result.stderr))
  local logged = Fs.read(keylog)
  assert(logged == nil, "secrets were logged to $SSLKEYLOGFILE: " .. tostring(logged and #logged) .. " bytes")
end
