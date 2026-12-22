--- `cosmic tailscale run`'s program and the proxy it is given
--- ([`cmd/cosmic/tailnet_run.tl`]), over a stand-in for the tailnet.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")
local shared = require("cmd.cosmic.tailnet_run")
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
        return nil, Failure.new(host .. " is no name of the tailnet (the proxy reaches the tailnet alone)")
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

--- A stand-in for a node, which joins at once, or where `slow` never.
local record Joined is shared.Joining
end

local function maker(slow: boolean): shared.Make
  return function(_: shared.Node, _: function(line: string)): shared.Joining, (function(): string)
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
    }
    return node, function(): string return "example.ts.net" end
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

local function test_signals_and_the_status(tmp: string)
  local me = sys.getpid()
  local function send(signal: integer): function()
    return function() assert(sys.kill(me, signal)) end
  end
  local loop <const> = "; : > \"$1\"; while :; do sleep 0.05; done"
  local passed, said = run_script(tmp, "trap 'exit 4' TERM" .. loop, send(15))
  assert(passed == 4 and said == "", said)
  assert(Fs.remove(tmp .. "/started"))
  local hung = run_script(tmp, "trap 'exit 5' HUP" .. loop, send(1))
  assert(hung == 5, tostring(hung))
  assert(Fs.remove(tmp .. "/started"))
  local killed = run_script(tmp, ":" .. loop, send(15))
  assert(killed == 128 + 15, tostring(killed))
  assert(Fs.remove(tmp .. "/started"))
  -- A terminal's Ctrl-C reaches the program without this process.
  local kept = run_script(tmp, "trap 'exit 4' INT; : > \"$1\"; sleep 0.3; exit 9", send(2))
  assert(kept == 9, tostring(kept))
  local before, said2 = run_script(tmp, "exit 0", send(2), true)
  assert(before == 128 + 2 and said2 == "", tostring(before) .. said2)
end

local function test_a_file_that_is_no_program(tmp: string)
  assert(Fs.write(tmp .. "/plain", "text"))
  local said: mut {string} = {}
  local status = shared.run({ hostname = "laptop", ephemeral = true }, { tmp .. "/plain" }, function(line: string)
    said[#said + 1] = line
  end, maker(false))
  assert(status == 126 and #said == 1, tostring(status))
end
