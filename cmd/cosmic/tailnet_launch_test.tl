--- `cosmic tailscale run`'s program and the proxy it is given
--- ([`cmd/cosmic/tailnet_run.tl`]), over a stand-in for the tailnet.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local NetProxy = require("cosmic.net.proxy")
local type Tailscale = require("cosmic.tailscale")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")
local shared = require("cmd.cosmic.tailnet_run")
local pipe = require("internal.build.sandbox_connect")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" }, profiles = { "system" } }

--- How long a test waits for what never fails to come.
local WAIT <const> = Clock.seconds(8)

local function greet(conn: Net.Conn)
  local _, _ = conn:write("hello\n")
end

--- `path`'s text once it is there.
local function written(path: string): string
  local deadline = Clock.monotonic_ns() + WAIT
  while Fs.stat(path) == nil do
    assert(Clock.monotonic_ns() < deadline, path .. " was not written")
    assert(Clock.sleep(Clock.ms(10)))
  end
  return assert(Fs.read(path, 1 << 20))
end

--- The first bytes of a tunnel to `target` through the proxy at `port`:
--- its answer's status, then what the far side sent.
local function tunnel(port: integer, target: string, password: string): string, string
  local conn <close> = assert(Net.connect(Net.tcp("127.0.0.1", port), { timeout_ns = WAIT }))
  assert(conn:write(("CONNECT %s HTTP/1.1\r\nProxy-Authorization: Basic %s\r\n\r\n"):format(target,
    Codec.base64("cosmic:" .. password))))
  local seen = ""
  while true do
    local data, _ = conn:read(4096)
    if data == nil or data == false then break end
    seen = seen .. data
    if seen:find("hello\n", 1, true) ~= nil then break end
  end
  return seen:match("^HTTP/1.1 (%d+)") or "", seen:match("\r\n\r\n(.*)$") or ""
end

local function test_run_gives_the_program_a_proxy_of_its_own(tmp: string)
  Net.with_loopback(greet, function(far: integer)
    local dialed: mut {string} = {}
    local dial = function(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
      if host ~= "hub.example.ts.net" then
        return nil, NetProxy.outside(host .. " is no name of the tailnet, and nothing else is reached here")
      end
      local asked = tostring(port)
      dialed[#dialed + 1] = asked
      return Net.connect(Net.tcp("127.0.0.1", far), { timeout_ns = timeout_ns })
    end
    local said: mut {string} = {}
    local out = tmp .. "/out"
    local status = -1
    local script = "env > '" .. out .. ".new'; mv '" .. out .. ".new' '" .. out .. "'; while [ ! -e '" .. out ..
      ".done' ]; do sleep 0.05; done; exit 9"
    local running = Poll.spawn(function()
      assert(Env.with("TS_AUTHKEY", "tskey-secret", function()
        assert(Env.with("TS_AUTH_KEY", "tskey-secret", function()
          status = shared.launch(dial, { "/bin/sh", "-c", script }, function(line: string)
            said[#said + 1] = line
          end)
        end))
      end))
    end)
    local env = written(out)
    assert(not env:find("TS_AUTH", 1, true), "the node's key is not the program's")
    local password, port_text = env:match("\nHTTPS_PROXY=http://cosmic:(%x+)@127%.0%.0%.1:(%d+)\n")
    if password == nil then
      password, port_text = env:match("^HTTPS_PROXY=http://cosmic:(%x+)@127%.0%.0%.1:(%d+)\n")
    end
    local port = math.tointeger(tonumber(port_text!))!
    local code, first = tunnel(port, "hub.example.ts.net:443", password!)
    assert(code == "200" and first == "hello\n" and dialed[1] == "443", code .. " " .. first)
    -- No name of the tailnet: the machine's own network.
    local code2, first2 = tunnel(port, "127.0.0.1:" .. tostring(far), password!)
    assert(code2 == "200" and first2 == "hello\n" and #dialed == 1, code2 .. " " .. first2)
    assert((tunnel(port, "hub.example.ts.net:443", "wrong")) == "407")
    assert(Fs.write(out .. ".done", ""))
    assert(running:join(WAIT))
    assert(status == 9, tostring(status) .. ": " .. table.concat(said, "; "))
    local gone, _ = Net.connect(Net.tcp("127.0.0.1", port), { timeout_ns = WAIT })
    assert(gone == nil, "the proxy ends with the program")
  end)
end

--- `connect` in a `run` goes through the run's proxy, and ssh is given a
--- configuration that has it do so; git and rsync by their variables.
local function test_run_gives_ssh_a_way_in(tmp: string)
  Net.with_loopback(greet, function(far: integer)
    local dial = function(host: string, _: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
      if host ~= "hub" then return nil, Failure.new("refused") end
      return Net.connect(Net.tcp("127.0.0.1", far), { timeout_ns = timeout_ns })
    end
    local out = tmp .. "/out"
    -- A stand-in for ssh: it tells what it was given.
    assert(Fs.write(tmp .. "/ssh", "#!/bin/sh\nprintf '%s\\n' \"$@\" > '" .. out .. ".args'; cat \"$2\" > '" .. out ..
        ".config'; env > '" .. out .. ".new'; mv '" .. out .. ".new' '" .. out .. "'; while [ ! -e '" .. out ..
        ".done' ]; do sleep 0.05; done\n", 448))
    local said: mut {string} = {}
    local err = function(line: string) said[#said + 1] = line end
    local running = Poll.spawn(function()
      local _ = shared.launch(dial, { tmp .. "/ssh", "-v", "hub" }, err)
    end)
    local env = written(out)
    local config, rest = assert(Fs.read(out .. ".args", 4096)):match("^%-F\n([^\n]*)\n(.*)$")
    assert(rest == "-v\nhub\n", rest)
    assert(env:find("GIT_SSH_COMMAND=ssh -F " .. config! .. "\n", 1, true) ~= nil, env)
    assert(env:find("RSYNC_RSH=ssh -F " .. config! .. "\n", 1, true) ~= nil, env)
    local text = assert(Fs.read(out .. ".config", 4096))
    assert(text:find("^Include ~/.ssh/config\nInclude /etc/ssh/ssh_config\nMatch all\n  ProxyCommand /.* tailscale connect %%h %%p\n$") ~= nil, text)
    local inside = env:match("COSMIC_TAILSCALE_RUN=([^\n]*)")!
    local got = ""
    assert(Env.with("COSMIC_TAILSCALE_RUN", inside, function()
      assert(shared.inside())
      local io: pipe.Io = {
        getenv = function(_: string): string? return nil end,
        err = function(_: string) end,
        finish = function(): boolean, string return true, "" end,
        read = function(): string?, string return "", "" end,
        write = function(data: string): boolean, string
          got = got .. data
          return true, ""
        end,
      }
      local status = shared.connect(nil, "hub", 22, err, io)
      assert(status == 0 and got == "hello\n", tostring(status) .. got .. table.concat(said, "; "))
      assert(shared.connect(nil, "nowhere", 22, err, io) == 5)
    end))
    assert(Fs.write(out .. ".done", ""))
    assert(running:join(WAIT))
    assert(Fs.stat(config!) == nil, "the configuration ends with the program")
  end)
end

--- What the user set for ssh is left alone.
local function test_ssh_the_user_named()
  local env: mut {string: string} = { GIT_SSH_COMMAND = "mine", RSYNC_RSH = "mine" }
  local argv = shared.with_ssh({ "/usr/bin/git", "fetch" }, env, "/c")
  assert(table.concat(argv, " ") == "/usr/bin/git fetch")
  assert(env["GIT_SSH_COMMAND"] == "mine" and env["RSYNC_RSH"] == "mine")
  local other: mut {string: string} = { GIT_SSH = "/mine" }
  local scp = shared.with_ssh({ "/usr/bin/scp", "-F", "/own", "a", "hub:" }, other, "/c")
  assert(table.concat(scp, " ") == "/usr/bin/scp -F /c -F /own a hub:", "ssh takes the last")
  assert(other["GIT_SSH_COMMAND"] == nil and other["RSYNC_RSH"] == "ssh -F /c")
  local spaced: mut {string: string} = {}
  local _ = shared.with_ssh({ "/usr/bin/git" }, spaced, "/a b")
  assert(spaced["GIT_SSH_COMMAND"] == "ssh -F '/a b'")
  assert(shared.ssh_config("/a b/50%/it's"):find("ProxyCommand '/a b/50%%/it'\\''s' tailscale connect %h %p\n", 1, true) ~= nil)
end

--- A stand-in for a node, which joins at once, or where `slow` never.
local record Joined is shared.Joining
end

local function maker(slow: boolean): shared.Make
  return function(_: shared.Node, _: function(line: string)): shared.Joining
    local node: Joined = {
      lookup = function(_: Joined, _: string): string? return nil end,
      dial = function(_: Joined, _: string, _: integer): (Net.Conn) | (nil, Failure)
        return nil, Failure.new("stub")
      end,
      up = function(_: Joined): (true) | (nil, Failure)
        while slow do
          local slept, why = Clock.sleep(Clock.seconds(1))
          if not slept then return nil, why end
        end
        return true
      end,
      close = function(_: Joined) end,
      suffix = function(_: Joined): string return "example.ts.net" end,
      whois = function(_: Joined, _: string, _at?: string): (Tailscale.WhoIs | false) | (nil, Failure)
        return false
      end,
    }
    return node
  end
end

--- Runs `script` as `cosmic tailscale run` does, its first argument a file
--- it makes once it runs, whereupon `then_do` is called: the status and
--- what was said.
local function run_script(tmp: string, script: string, then_do: function(), slow?: boolean): integer, string
  local said: mut {string} = {}
  local status = -1
  local started = tmp .. "/started"
  Poll.run(function()
    local running = Poll.spawn(function()
      status = shared.run({ hostname = "laptop", ephemeral = true }, { "/bin/sh", "-c", script, "sh", started },
        function(line: string) said[#said + 1] = line end, maker(slow == true))
    end)
    if slow == true then
      assert(Clock.sleep(Clock.ms(50)))
    else
      local _ = written(started)
    end
    then_do()
    assert(running:join(WAIT))
  end)
  return status, table.concat(said, "; ")
end

--- Sends this process `signal`, as another would.
local function send(signal: integer): function()
  return function() assert(sys.kill(sys.getpid(), signal)) end
end

--- What a script does once it has set its traps: says that it runs, then
--- goes on until a signal.
local LOOP <const> = "; : > \"$1\"; while :; do sleep 0.05; done"

local function test_a_sigterm_is_the_programs(tmp: string)
  local status, said = run_script(tmp, "trap 'exit 4' TERM" .. LOOP, send(15))
  assert(status == 4 and said == "", tostring(status) .. said)
end

local function test_a_sighup_is_the_programs(tmp: string)
  local status = run_script(tmp, "trap 'exit 5' HUP" .. LOOP, send(1))
  assert(status == 5, tostring(status))
end

local function test_a_program_a_signal_ends_is_128_and_the_signal(tmp: string)
  local status = run_script(tmp, ":" .. LOOP, send(15))
  assert(status == 128 + 15, tostring(status))
end

--- A terminal's Ctrl-C reaches the program without this process.
local function test_a_sigint_is_not_passed_on(tmp: string)
  local status = run_script(tmp, "trap 'exit 4' INT; : > \"$1\"; sleep 0.3; exit 9", send(2))
  assert(status == 9, tostring(status))
end

local function test_a_signal_while_the_node_joins_ends_the_run(tmp: string)
  local status, said = run_script(tmp, "exit 0", send(2), true)
  assert(status == 128 + 2 and said == "", tostring(status) .. said)
end

local function test_a_file_that_is_no_program(tmp: string)
  assert(Fs.write(tmp .. "/plain", "text"))
  local said: mut {string} = {}
  local status = shared.run({ hostname = "laptop", ephemeral = true }, { tmp .. "/plain" }, function(line: string)
    said[#said + 1] = line
  end, maker(false))
  assert(status == 126 and #said == 1, tostring(status))
end

--- A port of the loopback reaches the tailnet's, refusals are told, and a
--- signal ends it with status 0.
local function test_forward_joins_ports()
  Net.with_loopback(greet, function(far: integer)
    local said: mut {string} = {}
    local err = function(line: string) said[#said + 1] = line end
    local make: shared.Make = function(_: shared.Node, _: function(line: string)): shared.Joining
      local node: Joined = {
        lookup = function(_: Joined, name: string): string?
          return if name == "hub" then "100.64.0.1" else nil end
        end,
        dial = function(_: Joined, _: string, _: integer): (Net.Conn) | (nil, Failure)
          return Net.connect(Net.tcp("127.0.0.1", far), { timeout_ns = WAIT })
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
    local of: shared.Node = { hostname = "laptop", ephemeral = true }
    local ports: {integer} = {}
    local status = -1
    local running = Poll.spawn(function()
      status = shared.forward(of, { { at = 0, host = "hub", port = 22 }, { at = 0, host = "nowhere", port = 1 } }, err,
        make, function(at: {Net.Address})
          for _, place in ipairs(at) do
            assert(place.host == "127.0.0.1", "other machines do not reach it")
          end
          ports = { at[1]!.port!, at[2]!.port! }
        end)
    end)
    local deadline = Clock.monotonic_ns() + WAIT
    while #ports == 0 do
      assert(Clock.monotonic_ns() < deadline, table.concat(said, "; "))
      assert(Clock.sleep(Clock.ms(5)))
    end
    local conn <close> = assert(Net.connect(Net.tcp("127.0.0.1", ports[1]!), { timeout_ns = WAIT }))
    assert(conn:read(6) == "hello\n")
    local none <close> = assert(Net.connect(Net.tcp("127.0.0.1", ports[2]!), { timeout_ns = WAIT }))
    local ended, _ = none:read(6)
    assert(not ended is string)
    assert(said[#said]!:find("nowhere:1: nowhere is no name of the tailnet", 1, true) ~= nil, said[#said])
    local taken = -1
    local refused = Poll.spawn(function()
      taken = shared.forward(of, { { at = ports[1]!, host = "hub", port = 22 } }, err, make)
    end)
    assert(refused:join(WAIT))
    assert(taken == 5 and said[#said]!:find("in use", 1, true) ~= nil, said[#said])
    assert(sys.kill(sys.getpid(), 15))
    assert(running:join(WAIT))
    assert(status == 0, tostring(status))
    local gone, _ = Net.connect(Net.tcp("127.0.0.1", ports[1]!), { timeout_ns = WAIT })
    assert(gone == nil)
  end)
end

--- A node that cannot join is told and is a failure; a signal while one
--- joins is a stop.
local function test_forward_with_no_node()
  local of: shared.Node = { hostname = "laptop", ephemeral = true }
  local routes: {shared.Route} = { { at = 0, host = "hub", port = 22 } }
  local said: mut {string} = {}
  local err = function(line: string) said[#said + 1] = line end
  local make: shared.Make = function(_: shared.Node, _: function(line: string)): shared.Joining
    local node: Joined = {
      lookup = function(_: Joined, _: string): string? return nil end,
      dial = function(_: Joined, _: string, _: integer): (Net.Conn) | (nil, Failure)
        return nil, Failure.new("stub")
      end,
      up = function(_: Joined): (true) | (nil, Failure) return nil, Failure.new("no such key") end,
      close = function(_: Joined) end,
      suffix = function(_: Joined): string return "example.ts.net" end,
      whois = function(_: Joined, _: string, _at?: string): (Tailscale.WhoIs | false) | (nil, Failure)
        return false
      end,
    }
    return node
  end
  assert(shared.forward(of, routes, err, make) == 5)
  assert(#said == 1 and said[1]!:find("no such key", 1, true) ~= nil, table.concat(said, "; "))
  local status = -1
  Poll.run(function()
    local running = Poll.spawn(function() status = shared.forward(of, routes, err, maker(true)) end)
    assert(Clock.sleep(Clock.ms(50)))
    assert(sys.kill(sys.getpid(), 15))
    assert(running:join(WAIT))
  end)
  assert(status == 0 and #said == 1, tostring(status) .. ": " .. table.concat(said, "; "))
end
