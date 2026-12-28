--- The keys that a client gives `cosmic machine`: its programs send a name, and the host gets the key. The machine reaches
--- the test's own server through a proxy of the test, which its environment names. They declare `tool`, as the programs that a
--- machine runs are cosmic.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Machine = require("cosmic.machine")
local Net = require("cosmic.net")
local Proxy = require("cosmic.net.proxy")
local Server = require("cosmic.http.server")
local Shape = require("cosmic.shape")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local TlsFixture = require("internal.build.tls_fixture")

Test.policy{ profiles = { "cosmic" }, loopback = { "127.0.0.1" }, grants = { { path = "o/bin", letters = "rx" }, { path = "testdata/tls", letters = "r" } } }

local EVENT <const> = Shape.record_of("cosmic.machine.Event")
local KEY <const> = "sk-of-the-person-0123456789"

--- Sends each of its words, a URL and a header with its value, and prints what came.
local PROGRAM <const> = [==[
local Clock = require("cosmic.clock")
local Http = require("cosmic.http")
local sys = require("cosmic.sys")
return function(args: {string}): integer
  if args[1] == "input" then
    local fd, _, errno = sys.open(("/proc/%d/fd/0"):format(sys.getppid()), sys.O_RDONLY)
    print(if fd == nil and errno == sys.EACCES then "closed to me" else "open" end)
    return 0
  end
  local got, why = Http.get(args[1]!, { headers = { [args[2]!] = args[3]! }, timeout_ns = Clock.seconds(20) })
  print(if got ~= nil then tostring(got.status) .. " " .. got.body else tostring(why) end)
  return 0
end
]==]

--- Runs `body` with a machine, and what asks it: a function that sends requests and gives all that came until a program or a refusal ended.
local function with_machine(tmp: string, body: function(ask: function(...: Machine.Request): string, seen: {string}))
  local seen: mut {string} = {}
  local troubles = assert(Server.serving({
    tls = TlsFixture.certs(),
    handle = function(req: Server.Request): Server.Reply
      local sent = req.headers["authorization"] or req.headers["x-goog-api-key"] or req.headers["x-other"] or "none"
      seen[#seen + 1] = sent
      return { status = 200, body = (req.headers["host"] or "") .. " " .. sent }
    end,
  }, function(server: Net.Address)
    Net.with_loopback(function(conn: Net.Conn)
      Proxy.serve(conn, { dial = function(_: string, _: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
        return Net.connect(server, { timeout_ns = timeout_ns })
      end })
    end, function(port: integer)
      assert(Fs.write(tmp .. "/get.tl", PROGRAM))
      assert(Fs.write(tmp .. "/ca.pem", TlsFixture.read("ca.pem")))
      local started = Test.cosmic({ "machine" }, { cwd = tmp, stdin = "stream", stdout = "stream", timeout_ns = Clock.seconds(60),
        env = { https_proxy = "http://127.0.0.1:" .. tostring(port), SSL_CERT_FILE = tmp .. "/ca.pem", XDG_CACHE_HOME = tmp .. "/cache" } })
      local child <close> = assert(Child.start(started.argv, started.options))
      local lines = Stream.lines(assert(child.stdout_stream), 1 << 24)
      body(function(...: Machine.Request): string
        for _, request in ipairs({ ... }) do
          assert(assert(child.stdin_stream):write(assert(Json.encode_any(request)) .. "\n"))
        end
        local said = ""
        while true do
          local line, why = lines:next()
          if line == nil then error(why) end
          assert(line ~= false, "the machine ended")
          local event = assert(Shape.decode_into(line, EVENT.spec))
          if event.output ~= nil then said = said .. assert(Codec.unbase64(event.output)) end
          if event.error ~= nil then return "refused: " .. event.error end
          if event.exit ~= nil then return said end
        end
      end, seen)
      assert(assert(child.stdin_stream):close())
      assert(assert(child:wait()).code == 0)
    end)
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

local function get(host: string, header: string, value: string): Machine.Request
  return { id = "get", start = { words = { "get.tl", "https://" .. host .. "/", header, value } } }
end

--- Which requests get the key: those of its host that have its name as the whole credential. The reply that shows it has stars.
local function test_a_key_is_put_in_and_not_told(tmp: string)
  local trusted = ""
  with_machine(tmp, function(ask: function(...: Machine.Request): string, seen: {string})
    local name = "key:api.a.test"
    local before = ask(get("api.a.test", "Authorization", "Bearer " .. name))
    assert(before == "200 api.a.test Bearer " .. name .. "\n", before)
    local key: Machine.Request = { id = "", key = { host = "API.a.test", value = KEY } }
    local stars = ("*"):rep(#KEY)
    local put = ask(key, get("api.a.test", "Authorization", "Bearer " .. name))
    assert(put == "200 api.a.test Bearer " .. stars .. "\n" and seen[#seen] == "Bearer " .. KEY, put)
    for _, case in ipairs({
        { "api.a.test", "X-Goog-Api-Key", name, stars },
        { "api.a.test", "Authorization", "Basic " .. Codec.base64("me:" .. name), "Basic " .. Codec.base64("me:" .. stars) },
        { "api.a.test", "Authorization", "Basic " .. Codec.base64("KEY:api.a.test:"), "Basic " .. Codec.base64(stars .. ":") },
        { "api.a.test", "Authorization", "Bearer Key:API.a.test", "Bearer " .. stars },
        { "api.a.test", "X-Other", name, name },
        { "other.a.test", "Authorization", "Bearer " .. name, "Bearer " .. name },
    }) do
      local said = ask(get(case[1]!, case[2]!, case[3]!))
      assert(said == ("200 %s %s\n"):format(case[1]!, case[4]!), said)
    end
    local told = ask({ id = "sh", start = { words = { "sh", "-c", "env" } } })
    trusted = assert(told:match("SSL_CERT_FILE=([^\n]+)"))
    assert(Fs.stat(trusted) ~= nil)
    assert(told:find(KEY, 1, true) == nil, told)
    local gone = ask({ id = "", key = { host = "api.a.test" } }, get("api.a.test", "Authorization", "Bearer " .. name))
    assert(gone == "200 api.a.test Bearer " .. name .. "\n", gone)
  end)
  assert(Fs.stat(trusted) == nil, "the certificates outlived the machine")
end

--- A program cannot open the input of the machine, where the client's keys come.
local function test_a_program_cannot_take_the_input_of_the_machine(tmp: string)
  if not assert(Fs.status("/proc/self/fd")).exists then Test.skip("this system has no /proc") end
  if sys.geteuid() == 0 then Test.skip("root reads the files of every process") end
  with_machine(tmp, function(ask: function(...: Machine.Request): string)
    local said = ask({ id = "sh", start = { words = { "get.tl", "input" } } })
    assert(said:find("closed to me", 1, true) ~= nil, said)
  end)
end

--- What is no host or no key is refused, and the refusal does not tell it.
local function test_a_key_that_no_header_carries_is_refused(tmp: string)
  with_machine(tmp, function(ask: function(...: Machine.Request): string)
    local short = ask({ id = "", key = { host = "api.a.test", value = "short" } })
    assert(short:find("^refused: the key for api.a.test is not 16 to") ~= nil and short:find("short", 1, true) == nil, short)
    local address = ask({ id = "", key = { host = "127.0.0.1", value = KEY } })
    assert(address == "refused: a key is for the name of a host, such as api.example.com", address)
  end)
end
