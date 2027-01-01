--- `cosmic tailscale proxy --wireguard` run as this program: a node that
--- cannot start ends it, tunnel and all. `exec`, over a stand-in for the tailnet:
--- a machine on the loopback.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Commands = require("cosmic.child.srv")
local Directory = require("cosmic.directory")
local Codec = require("cosmic.codec")
local Env = require("cosmic.env")
local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Key = require("cosmic.key")
local type Json = require("cosmic.json")
local Net = require("cosmic.net")
local NetProxy = require("cosmic.net.proxy")
local Poll = require("cosmic.poll")
local Router = require("cosmic.net.router")
local Stream = require("cosmic.stream")
local type Tailscale = require("cosmic.tailscale")
local type pipe = require("internal.build.sandbox_connect")
local shared = require("cmd.cosmic.tailnet_run")
local tailnet = require("cmd.cosmic.tailnet")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

--- The program itself, which its tests start.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } }, loopback = { "127.0.0.1" } }

--- How long a test waits for what never fails to come.
local WAIT <const> = Clock.seconds(20)

local function test_a_tunnel_ends_with_a_node_that_cannot_start(tmp: string)
  assert(Fs.write_new(tmp .. "/home.conf", "[Interface]\nPrivateKey = " .. Codec.base64(Key.generate("x25519").secret) ..
      "\nAddress = 10.77.0.2\n\n[Peer]\nPublicKey = " .. Codec.base64(Key.generate("x25519").public.bytes) ..
      "\nEndpoint = 127.0.0.1:9\nAllowedIPs = 10.77.0.0/16\n", 384))
  -- A file where the state's directory is to be.
  assert(Fs.write(tmp .. "/state", ""))
  local held = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local at = "127.0.0.1:" .. tostring(held.address.port)
  assert(held:close())
  local started = Test.cosmic({ "tailscale", "proxy", "--listen", at, "--state", "state", "--wireguard", "home.conf" },
    { cwd = tmp, env = Test.environment(), stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(20) })
  local ran = assert(Child.run(started.argv, started.options))
  assert(ran.code == 5 and (ran.stderr or ""):find("the state's directory", 1, true) ~= nil, tostring(ran.code) .. " " .. (ran.stderr or ""))
end

--- A node that finds `mack` alone, at `far` of the loopback.
local record Joined is shared.Joining
end

local function maker(far: integer): shared.Make
  return function(_: shared.Node, _: function(line: string)): shared.Joining
    local node: Joined = {
      lookup = function(_: Joined, name: string): string?
        return if name == "mack" then "100.64.0.1" else nil end
      end,
      dial = function(_: Joined, _: string, _: integer): (Net.Conn) | (nil, Failure)
        local conn, why = Net.connect(Net.tcp("127.0.0.1", far), { timeout_ns = WAIT })
        if conn == nil then return nil, why end
        -- As a node's dial leaves its own limit.
        conn:set_timeout(Clock.ms(50))
        return conn
      end,
      up = function(_: Joined): (true) | (nil, Failure) return true end,
      close = function(_: Joined) end,
      suffix = function(_: Joined): string return "example.ts.net" end,
      whois = function(_: Joined, _: string, _at?: string): (Tailscale.WhoIs | false) | (nil, Failure)
        return false
      end,
    }
    return node
  end
end

--- Standard input that holds `typed`, and what is written to an output.
local function ends(typed: string, said: mut {string}): pipe.Io
  local left = typed
  return {
    getenv = function(_: string): string? return nil end, err = function(_: string) end,
    read = function(): string?, string
      local bytes = left
      left = ""
      return bytes, ""
    end,
    write = function(data: string): boolean, string
      said[#said + 1] = data
      return true, ""
    end,
    finish = function(): boolean, string return true, "" end,
  }
end

--- `exec` reaches the machine through the node, or through the proxy of this machine that the environment names, and has
--- the program's input, outputs and status.
local function test_exec_runs_a_command_there()
  Net.with_loopback(function(conn: Net.Conn) Directory.answer(conn, Commands.open()) end, function(far: integer)
    local out, err, said: mut {string}, mut {string}, mut {string} = {}, {}, {}
    local function complain(line: string) said[#said + 1] = line end
    local words = { "sh", "-c", "wc -c; sleep 0.3; echo err >&2; exit 3" }
    local of: shared.Node = { hostname = "laptop", ephemeral = true }
    local big = string.rep("x", 200000)
    assert(shared.exec(of, "mack", 2676, words, complain, maker(far), ends(big, out), ends("", err)) == 3, table.concat(said, "; "))
    assert(table.concat(out):find("200000", 1, true) ~= nil and table.concat(err) == "err\n" and #said == 0)
    assert(shared.exec(of, "nowhere", 2676, words, complain, maker(far), ends("", out), ends("", err)) == 5)
    assert(#said == 1 and said[1]!:find("nowhere:2676: nowhere is no name of the tailnet", 1, true) ~= nil, said[1])

    local dial = Router.new({ Router.tailnet{ node = maker(far)(of, complain) } }):dialer()
    local proxy <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local serving = Poll.spawn(function()
      local conn <close> = assert(proxy:accept())
      NetProxy.serve(conn, { dial = dial, password = "sesame" })
    end)
    assert(not shared.proxied("mack"))
    assert(Env.with("http_proxy", "http://proxy.example:3128", function()
      assert(not shared.proxied("mack"))
    end))
    assert(Env.with("http_proxy", "http://cosmic:sesame@127.0.0.1:" .. tostring(proxy.address.port), function()
      assert(shared.proxied("mack"))
      assert(shared.exec(nil, "mack", 2676, { "sh", "-c", "exit 4" }, complain, nil, ends("", out), ends("", err)) == 4, table.concat(said, "; "))
    end))
    assert(serving:join(WAIT))
  end)
end

--- A signal is the program's, and input that cannot be read is told, not taken for its end.
local function test_exec_passes_a_signal_and_tells_of_lost_input(tmp: string)
  if sys.disposition(sys.SIGINT) == "ignore" then Test.skip("SIGINT is ignored here") end
  -- In a process of its own, as this one gets the signal too.
  assert(Fs.write(tmp .. "/far.tl", [[
local Commands = require("cosmic.child.srv")
local Directory = require("cosmic.directory")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
Poll.run(function()
  local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local _ <close> = Directory.serve_connections(listener, function(_: Net.Conn): Directory.At? return Commands.open() end)
  print(tostring(listener.address.port))
  assert(Poll.readable(0))
end)
]]))
  local started = Test.cosmic({ "far.tl" }, { cwd = tmp, stdin = "stream", stdout = "stream", timeout_ns = Clock.seconds(60) })
  local there <close> = assert(Child.start(started.argv, started.options))
  local port = Stream.lines(assert(there.stdout_stream)):next()
  assert(port is string, "it ended before it listened")
  local far = assert(math.tointeger(tonumber(port)))
  Poll.run(function()
    local out, err, said: mut {string}, mut {string}, mut {string} = {}, {}, {}
    local function complain(line: string) said[#said + 1] = line end
    local of: shared.Node = { hostname = "laptop", ephemeral = true }
    local io = ends("", out)
    local typed: pipe.Io = {
      getenv = io.getenv, err = io.err, read = io.read, finish = io.finish,
      write = function(data: string): boolean, string
        assert(sys.kill(sys.getpid(), sys.SIGINT))
        return io.write(data)
      end,
    }
    assert(shared.exec(of, "mack", 2676, { "sh", "-c", "echo on; sleep 1000" }, complain, maker(far), typed, ends("", err)) == 130, table.concat(said, "; "))
    assert(#said == 0 and table.concat(out) == "on\n")
    local broken: pipe.Io = {
      getenv = io.getenv, err = io.err, write = io.write, finish = io.finish,
      read = function(): string?, string return nil, "Is a directory" end,
    }
    assert(shared.exec(of, "mack", 2676, { "sh", "-c", "cat; exit 0" }, complain, maker(far), broken, ends("", err)) == 5)
    assert(#said == 1 and said[1]!:find("the command's input: Is a directory", 1, true) ~= nil, said[1])
  end)
end

--- A signal ends `exec` where the other end never answers.
local function test_a_signal_ends_a_call_that_has_no_answer()
  if sys.disposition(sys.SIGINT) == "ignore" then Test.skip("SIGINT is ignored here") end
  Net.with_loopback(function(conn: Net.Conn)
    local _, _ = conn:read()
    assert(sys.kill(sys.getpid(), sys.SIGINT))
    local _, _ = conn:read()
  end, function(far: integer)
    local said: mut {string} = {}
    local of: shared.Node = { hostname = "laptop", ephemeral = true }
    local status = shared.exec(of, "mack", 2676, { "true" }, function(line: string)
      said[#said + 1] = line
    end, maker(far), ends("", {}), ends("", {}))
    assert(status == 130 and #said == 0, table.concat(said, "; "))
  end)
end

--- A machine takes a peer that the policy grants it, and tells one it does not, and one that no node has, why.
local function test_a_machine_takes_whom_the_policy_grants()
  local caps: {string: {Json.Value}} = {}
  local known = true
  local node: Joined = {
    lookup = function(_: Joined, _: string): string? return nil end,
    dial = function(_: Joined, _: string, _: integer): (Net.Conn) | (nil, Failure)
      return nil, Failure.new("stub")
    end,
    up = function(_: Joined): (true) | (nil, Failure) return true end,
    close = function(_: Joined) end,
    suffix = function(_: Joined): string return "example.ts.net" end,
    whois = function(_: Joined, address: string, at?: string): (Tailscale.WhoIs | false) | (nil, Failure)
      assert(address == "127.0.0.1" and at == "127.0.0.1", "asked of the peer, at the address it reached")
      if not known then return false end
      return {
        node = { id = 1, stable_id = "n1", name = "laptop.example.ts.net", host_name = "laptop", os = "", user_id = 2, addresses = {}, tags = {} },
        user = { id = 2, login_name = "will@example.com", display_name = "" }, tagged = false, caps = caps, own = false,
      }
    end,
  }
  local logged: mut {string} = {}
  Net.with_loopback(function(conn: Net.Conn)
    tailnet.admit(node, conn, Commands.open(), function(line: string) logged[#logged + 1] = line end)
  end, function(far: integer)
    local out, err, said: mut {string}, mut {string}, mut {string} = {}, {}, {}
    local of: shared.Node = { hostname = "laptop", ephemeral = true }
    local function exec(): integer
      return shared.exec(of, "mack", 2676, { "sh", "-c", "echo ran; exit 3" }, function(line: string)
        said[#said + 1] = line
      end,
        maker(far), ends("typed", out), ends("", err))
    end
    caps = { ["example.com/cap/other"] = {} }
    assert(exec() == 5 and #out == 0)
    local why = "the tailnet's policy does not grant cosmic.as/cap/machine to laptop.example.ts.net (will@example.com) here"
    assert(said[1]!:find(why, 1, true) ~= nil, said[1])
    assert(logged[1] == "refused: " .. why, logged[1])
    known = false
    assert(exec() == 5 and #out == 0 and said[2]!:find("no node of the tailnet has the address 127.0.0.1", 1, true) ~= nil, said[2])
    known, caps = true, { ["cosmic.as/cap/machine"] = {} }
    assert(exec() == 3 and table.concat(out) == "ran\n")
  end)
end
