--- A sign-in outside any run ended by a caught signal, in a process of its own: apart from
--- cosmic/mcp/oauth_client_test.tl's tests, which start no program, so those stand while the tree moves.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local HttpServer = require("cosmic.http.server")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local _ = require("internal.build.standalone")
--- What the script the test runs standalone requires, which a child is typed and run against only where the closure
--- holds it (`lua`).
local type _ = require("cosmic.mcp.oauth")

--- The program itself, which the test starts only to run a script standalone (`lua`, [`internal.build.standalone`]).
Test.policy{ profiles = { "cosmic" }, loopback = { "127.0.0.1" } }

--- A sign-in made in no task waits in a run of its own, which no signal ends: the wait asks for one itself. The script
--- signals itself as it shows the person the URL, just before the wait of 60 s, and holds a connection open, which
--- must not hold the end back either.
local function test_a_caught_signal_ends_a_sign_in_outside_a_run(tmp: string)
  local script = tmp .. "/client.tl"
  assert(Fs.write(script, [[
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local McpOAuth = require("cosmic.mcp.oauth")
local Net = require("cosmic.net")
local Signal = require("cosmic.signal")
local sys = require("cosmic.sys")
return function(argv: {string}): integer
  local guard = assert(Signal.guard())
  local idle: Net.Conn? = nil
  local auth = McpOAuth.new((argv[1] or "") .. "/mcp", { client_id = "test-client", wait_ns = Clock.seconds(60),
    open = function(url: string): (true) | (nil, Failure)
      local port = assert(math.tointeger(tonumber(url:match("127%.0%.0%.1%%3A(%d+)%%2Fcallback"))), url)
      idle = assert(Net.connect(Net.tcp("127.0.0.1", port)))
      assert(sys.kill(sys.getpid(), sys.SIGINT))
      return true
    end })
  local got, why = auth.challenged(401, "Bearer")
  local caught = assert(guard:release())
  local _, _ = Fs.put(Fs.stdout, tostring(got) .. " " .. tostring(why) .. " " .. tostring(caught) .. " " .. tostring(idle ~= nil))
  return 0
end
]]))
  local ended: mut {Child.Result} = {}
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
      return reply({ resource = base .. "/mcp", authorization_servers = Json.array({ base }) })
    end,
  }, function(address: Net.Address)
    base = "http://127.0.0.1:" .. tostring(address.port)
    local started = Test.cosmic({ "--standalone", script, base },
      { timeout_ns = Child.FOREVER, stdout = "capture", stderr = "capture" })
    ended[1] = assert(Child.run(started.argv, started.options))
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
  local result = assert(ended[1])
  assert(result.code == 0, tostring(result.code) .. " " .. tostring(result.stderr))
  local said = result.stdout or ""
  assert(said == "nil mcp: oauth: the sign-in was cancelled " .. tostring(sys.SIGINT) .. " true", said)
end
