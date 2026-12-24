--- [`Child.start`]'s `policy` with a `credential` grant, on a live child: the
--- program holds a placeholder and sends `https://`, and the test's own TLS
--- server gets the secret from the relay the start runs. The start is made by a process of
--- its own, since the secret is read from its environment. What a program can try against the
--- relay is internal/cosmic/relay_credential_test.tl's. It runs on Linux and
--- on macOS, and skips itself where the host gives no sandbox.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local Test = require("cosmic.test")
local Database = require("internal.build.child_policy_database_fixture")
local ChildPolicy = require("internal.build.child_policy_fixture")
local TlsFixture = require("internal.build.tls_fixture")

--- As cosmic/child_relay_test.tl's and cosmic/child_relay_seatbelt_test.tl's:
--- the store to seal the two programs from, and this program's core.
Test.policy{
  profiles = { "cosmic", "system" },
  loopback = { "127.0.0.1" },
  env = { "TMPDIR" },
  grants = {
    { path = "o/bin", letters = "rx" }, { path = "o/cosmic.db", letters = "r" },
    { path = "testdata/tls", letters = "r" }, { calls = "nest" },
  },
}

--- The program: says what it is given for TOKEN, and GETs a URL of the
--- credential's host with that as its Authorization.
local CLIENT <const> = [==[
local Clock = require("cosmic.clock")
local Http = require("cosmic.http")
local sys = require("cosmic.sys")
return function()
  local held = sys.getenv("TOKEN")
  print("held\t" .. tostring(held))
  local got, why = Http.get("https://api.a.test/v1", { headers = { Authorization = "Bearer " .. tostring(held) }, timeout_ns = Clock.seconds(20) })
  print("trust\t" .. tostring(sys.getenv("SSL_CERT_FILE")))
  print("status\t" .. tostring(got ~= nil and got.status or why))
  print("body\t" .. (got ~= nil and got.body or ""))
  return 0
end
]==]

--- Starts the program with TOKEN held back for api.a.test, and
--- hands on what it says, or why the start was refused.
local CREDENTIAL <const> = [==[
local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
return function(argv: {string}): integer
  local given: {string: string} = if argv[2] == "both" then { TOKEN = "theirs" } else {} end
  local result, why = Child.run({ assert(Proc.executable()) }, { timeout_ns = Child.FOREVER,
    policy = { setup = { database = { path = (argv[1] or ""), sha256 = nil }, set_env = given }, grants = { { profile = "system" }, { credential = "TOKEN", host = "api.a.test" } } },
    stdout = "capture", stderr = "capture", relay_log = "inherit" })
  local _, _ = Fs.stdout:write(if result ~= nil then assert(result.stdout) .. (result.stderr or "") else "refused\t" .. tostring(why) .. "\n" end)
  return 0
end
]==]

--- Copies what `from` sends to `to` until it ends.
local function carried(from: Net.Conn, to: Net.Conn)
  while true do
    local data, _ = from:read()
    if data == nil or data == false or to:write(data) == nil then break end
  end
  local _, _ = to:shutdown("write")
end

--- A start with a `credential` grant: the server is sent the secret, and
--- neither the program's environment, its reply nor the log holds it. An
--- upstream proxy of the test's leads api.a.test:443 to the test's server.
local function test_a_credential_reaches_its_server_and_not_the_program(tmp: string)
  local secret = "sk-R3al+Secret/0123456789"
  local script = tmp .. "/credential.tl"
  assert(Fs.write(script, CREDENTIAL))
  local database = Database.seal_client(tmp, "credential_client", CLIENT, { "cosmic.clock", "cosmic.http" })
  local sent: mut {string} = {}
  local asked: mut {string} = {}
  local function start(token: string, mode: string, proxy: integer): string
    local env = Test.environment()
    env["https_proxy"] = "http://127.0.0.1:" .. tostring(proxy)
    env["SSL_CERT_FILE"] = Fs.absolute("testdata/tls/ca.pem")!
    env["TOKEN"] = token
    local started = Test.cosmic({ "--standalone", script, database, mode },
      { env = env, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
    local result = assert(Child.run(started.argv, started.options))
    assert(result.ok, "exit " .. tostring(result.code) .. ": " .. tostring(result.stderr))
    local all = assert(result.stdout) .. assert(result.stderr)
    assert(all:find(secret, 1, true) == nil, "the secret came out: " .. all)
    return all
  end
  local refusal: string? = nil
  local troubles = assert(Server.serving({ tls = TlsFixture.certs(), handle = function(req: Server.Request): Server.Reply
    sent[#sent + 1] = req.target .. " " .. tostring(req.headers["authorization"])
    return { status = 200, body = "you sent " .. tostring(req.headers["authorization"]) }
  end }, function(address: Net.Address)
    local proxy = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local taking = Poll.spawn(function()
      while true do
        local conn, _ = proxy:accept()
        if conn == nil then return end
        Poll.spawn(function()
          local head = ""
          while head:find("\r\n\r\n", 1, true) == nil do
            local byte, _ = conn:read(1)
            if byte == nil or byte == false then return end
            head = head .. byte
          end
          asked[#asked + 1] = head:match("^[^\r]*") or ""
          local far = assert(Net.connect(address))
          assert(conn:write("HTTP/1.1 200 OK\r\n\r\n"))
          local back = Poll.spawn(function() carried(far, conn) end)
          carried(conn, far)
          back:join()!
          local _, _ = far:close()
          local _, _ = conn:close()
        end)
      end
    end)
    local port = assert(proxy.address.port)
    local said = start(secret, "one", port)
    if ChildPolicy.unsandboxable(said) then
      refusal = said
    else
      local held = said:match("held\t(%x+)\n")
      assert(held ~= nil and #held == #secret, said)
      assert(said:find("status\t200\n", 1, true) ~= nil and said:find("body\tyou sent Bearer " .. held .. "\n", 1, true) ~= nil, said)
      local trust = assert(said:match("trust\t([^\n]+)\n"))
      assert(trust:find("cosmic-trust-", 1, true) ~= nil and Fs.stat(trust) == nil, "the child's certificates are removed with it: " .. trust)
      assert(#sent == 1 and sent[1] == "/v1 Bearer " .. secret, table.concat(sent, "\n"))
      assert(#asked == 1 and asked[1] == "CONNECT api.a.test:443 HTTP/1.1", table.concat(asked, "\n"))
      assert(said:find("connect api.a.test:443: allowed GET over TLS, credential TOKEN put in: status 200", 1, true) ~= nil, said)
      assert(start(secret, "one", port):find("held\t" .. held, 1, true) == nil, "each start has a placeholder of its own")
      assert(start("", "one", port):find("TOKEN is not set", 1, true) ~= nil)
      assert(start("short", "one", port):find("visible ASCII", 1, true) ~= nil)
      assert(start("with a space 0123456789", "one", port):find("visible ASCII", 1, true) ~= nil)
      assert(start(secret, "both", port):find("refused\t", 1, true) ~= nil)
      assert(#sent == 2)
    end
    taking:cancel()
    local _, _ = proxy:close()
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
  local refusal_value = refusal
  if refusal_value ~= nil then Test.skip(refusal_value, ChildPolicy.need(refusal_value)) end
end
