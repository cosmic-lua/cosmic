--- Sign-ins whose wait holds the thread or has a run of its own, each in a process apart from the server's: apart from
--- cosmic/mcp/oauth_client_test.tl's tests, which start no program, so those stand while the tree moves.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local HttpServer = require("cosmic.http.server")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local _ = require("internal.build.standalone")
--- What the script the tests run standalone requires, which a child is typed and run against only where the closure
--- holds it (`lua`).
local type _ = require("cosmic.mcp.oauth")

--- The program itself, which a test starts only to run a script standalone (`lua`, [`internal.build.standalone`]).
Test.policy{ profiles = { "cosmic" }, loopback = { "127.0.0.1" } }

--- Signs in at the server `argv[1]`, called as `argv[2]` says, and prints how it went, the signal caught, and whether
--- it took under 4 s, less than a silent connection is given. With "signal" it says so to the server, which signals
--- it a little later, and holds a silent connection open; else it sends the redirect.
local CLIENT <const> = [[
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local McpOAuth = require("cosmic.mcp.oauth")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Signal = require("cosmic.signal")
return function(argv: {string}): integer
  local base, how = argv[1] or "", argv[2] or ""
  local guard = assert(Signal.guard())
  local held: Net.Conn? = nil
  local began = 0
  local auth = McpOAuth.new(base .. "/mcp", { client_id = "test-client", wait_ns = Clock.seconds(20),
    open = function(url: string): (true) | (nil, Failure)
      local port = assert(math.tointeger(tonumber(url:match("127%.0%.0%.1%%3A(%d+)%%2Fcallback"))), url)
      local conn = assert(Net.connect(Net.tcp("127.0.0.1", port)))
      held = conn
      began = Clock.monotonic_ns()
      if how == "signal" then
        assert(Http.get(base .. "/waits", { timeout_ns = Clock.seconds(20) }))
      else
        assert(conn:write("GET /callback?code=c&state=" .. assert(url:match("[?&]state=([^&]+)")) ..
          " HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"))
      end
      return true
    end })
  local said = ""
  local function sign_in()
    local got, why = auth.challenged(401, "Bearer")
    said = tostring(got) .. " " .. tostring(why)
  end
  if how == "coroutine" then
    Poll.run(function() assert(coroutine.resume(coroutine.create(sign_in))) end)
  elseif how == "callback" then
    Poll.run(function()
      local _ = ("x"):gsub("x", function(_: string): string
        sign_in()
        return ""
      end)
    end)
  else
    sign_in()
  end
  local fast = Clock.monotonic_ns() - began < Clock.seconds(4)
  local caught = guard:release() or 0
  local _, _ = Fs.put(Fs.stdout, said .. " " .. tostring(caught) .. " " .. tostring(fast) .. " " .. tostring(held ~= nil))
  return 0
end
]]

--- What [`CLIENT`] prints, called as `how` says, against a server of the tokens it asks for.
local function client_says(tmp: string, how: string): string
  local script = tmp .. "/client.tl"
  assert(Fs.write(script, CLIENT))
  local ended: mut {Child.Result} = {}
  local waits = false
  local base = ""
  local function reply(value: {string: Json.Value}): HttpServer.Reply
    return { status = 200, headers = { ["Content-Type"] = "application/json" }, body = assert(Json.encode(value)) }
  end
  local troubles = assert(HttpServer.serving({
    handle = function(req: HttpServer.Request): HttpServer.Reply
      if req.path == "/.well-known/oauth-authorization-server" then
        return reply({ issuer = base, authorization_endpoint = base .. "/authorize", token_endpoint = base .. "/token",
          code_challenge_methods_supported = Json.array({ "S256" }) })
      end
      if req.path == "/waits" then
        waits = true
        return reply({})
      end
      if req.path == "/token" then return reply({ access_token = "a", token_type = "Bearer" }) end
      return reply({ resource = base .. "/mcp", authorization_servers = Json.array({ base }) })
    end,
  }, function(address: Net.Address)
    base = "http://127.0.0.1:" .. tostring(address.port)
    local started = Test.cosmic({ "--standalone", script, base, how },
      { timeout_ns = Clock.seconds(60), stdout = "capture", stderr = "capture" })
    local child = assert(Child.start(started.argv, started.options))
    if how == "signal" then
      while not waits and not assert(child:try_wait()).finished do
        assert(Clock.sleep(Clock.ms(10)))
      end
      -- Into its wait: one sent before it began would end it too, and check less.
      assert(Clock.sleep(Clock.ms(300)))
      assert(child:stop(sys.SIGINT))
    end
    ended[1] = assert(child:wait(Clock.seconds(60)))
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
  local result = assert(ended[1])
  assert(result.code == 0, tostring(result.code) .. " " .. tostring(result.stderr))
  return result.stdout or ""
end

--- A sign-in made in no run waits in one of its own, where no signal ends a wait: it asks for one itself as it waits, and a silent
--- connection does not hold its end back.
local function test_a_caught_signal_ends_a_sign_in_outside_a_run(tmp: string)
  local said = client_says(tmp, "signal")
  assert(said == "nil mcp: oauth: the sign-in was cancelled " .. tostring(sys.SIGINT) .. " true true", said)
end

--- Where the caller is in a run and no task it spawned could go on while it waits, it reads the redirect itself.
local function test_a_sign_in_that_holds_the_thread_reads_its_redirect(tmp: string)
  for _, how in ipairs({ "coroutine", "callback" }) do
    local said = client_says(tmp, how)
    assert(said == "signed_in nil 0 true true", how .. ": " .. said)
  end
end
