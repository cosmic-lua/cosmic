--- `cosmic wireguard proxy` (cmd/cosmic/wireguard.tl): what its command line asks for and refuses, and a page fetched
--- through the proxy from the other end of a tunnel.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local Fs = require("cosmic.fs")
local Key = require("cosmic.key")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local ProxyLine = require("cmd.cosmic.proxy_line")
local Test = require("cosmic.test")
local Wireguard = require("cosmic.wireguard")
local type WireguardRelay = require("cmd.cosmic.wireguard_relay")
local bare = require("internal.build.bare")
local verb = require("cmd.cosmic.wireguard")

Test.policy{ loopback = { "127.0.0.1" } }

local SECRET <const> = Codec.base64(("s"):rep(32))

--- A config whose one peer is `public`, with `more` lines of that peer.
local function config_text(secret: string, public: string, more: string): string
  return "[Interface]\nPrivateKey = " .. secret .. "\nAddress = 10.0.0.2/24\n[Peer]\nPublicKey = " .. public ..
    "\nAllowedIPs = 10.0.0.0/24\n" .. more
end

--- A run of `argv` with `files` to read: its exit code, the plan it served (nil where it served none) and its
--- complaints.
local function run(argv: {string}, files: {string: string}): integer, verb.Plan?, string
  local said: mut {string} = {}
  local served: verb.Plan? = nil
  local code = verb.run({ "wireguard", table.unpack(argv) }, {
    out = function(_: string): boolean, string return true, "" end,
    err = function(line: string) said[#said + 1] = line end,
    read = function(path: string): string?, string
      local text = files[path]
      if text == nil then return nil, path .. ": No such file or directory" end
      return text, ""
    end,
    serve = function(plan: verb.Plan, _: function(line: string)): integer
      served = plan
      return bare.ok
    end,
    relay = function(_: WireguardRelay.Plan, _: function(line: string)): integer
      return bare.failed
    end,
  })
  return code, served, table.concat(said, "\n")
end

local function test_a_line_says_what_to_serve()
  local files: {string: string} = {
    ["home.conf"] = config_text(SECRET, Codec.base64(("p"):rep(32)), "Endpoint = 192.0.2.1:51820\n"),
    ["pw"] = "sesame\nmore\n",
  }
  local code, plan, said = run({ "proxy", "home.conf" }, files)
  assert(code == bare.ok and said == "", said)
  assert(plan!.at.shown == "127.0.0.1:1080" and plan!.password == nil)
  assert(plan!.config.addresses[1] == "10.0.0.2")
  local open, wide = run({ "proxy", "--listen", "[::]:8080", "--password-file=pw", "home.conf" }, files)
  assert(open == bare.ok and wide!.at.shown == "[::]:8080" and wide!.password == "sesame")
end

local function test_a_line_it_refuses_starts_nothing()
  local good = config_text(SECRET, Codec.base64(("p"):rep(32)), "")
  local files: {string: string} = { ["home.conf"] = good, ["up.conf"] = good .. "PostUp = iptables -A x\n",
    ["key.conf"] = good:gsub(SECRET, SECRET:sub(2), 1), ["empty"] = "\n" }
  local cases: {{string}} = {
    { "2", "proxy takes one config file; usage: cosmic wireguard proxy", "proxy" },
    { "2", "proxy takes one config file", "proxy", "home.conf", "other.conf" },
    { "2", "--listen takes a numeric host:port", "proxy", "--listen", "localhost:1080", "home.conf" },
    { "2", "--listen takes a numeric host:port", "proxy", "--listen", "127.0.0.1:0", "home.conf" },
    { "2", "a proxy off the loopback (--listen 0.0.0.0:1080)", "proxy", "--listen", "0.0.0.0:1080", "home.conf" },
    { "2", "--password-file: an empty file name", "proxy", "--password-file=", "home.conf" },
    { "5", "none.conf: No such file or directory", "proxy", "none.conf" },
    { "5", "up.conf: PostUp runs a command: remove the line at line 7", "proxy", "up.conf" },
    { "5", "PrivateKey takes 32 bytes in base64", "proxy", "key.conf" },
    { "5", "--password-file: empty: its first line is the password, 1 to 255 bytes", "proxy", "--password-file=empty",
      "home.conf" },
  }
  for _, case in ipairs(cases) do
    local code, plan, said = run({ table.unpack(case, 3) }, files)
    assert(tostring(code) == case[1] and plan == nil, said)
    assert(said:find(case[2]!, 1, true) ~= nil, said)
    assert(said:find("cosmic: wireguard: ", 1, true) == 1, said)
    assert(said:find(SECRET:sub(2, 20), 1, true) == nil, "a complaint shows a key")
  end
end

local function test_a_secret_others_may_read_is_refused(tmp: string)
  local path = tmp .. "/home.conf"
  assert(Fs.write(path, "secret", 384))
  assert(ProxyLine.secret(path) == "secret")
  assert(Fs.chmod(path, 416))
  local text, why = ProxyLine.secret(path)
  assert(text == nil and why == path .. ": its group or others may read it (chmod 600 it)", why)
end

--- A UDP port of the loopback that nothing holds.
local function free_port(): integer
  local port = 0
  Poll.run(function()
    local held <close> = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
    port = held.address.port!
  end)
  return port
end

--- The first line and the body of what the proxy at `port` answers to a request for `host`.
local function ask(port: integer, host: string): string
  local conn <close> = assert(Net.dial("127.0.0.1", port, { timeout_ns = Clock.seconds(10) }))
  assert(conn:write("GET http://" .. host .. "/ HTTP/1.1\r\nHost: " .. host .. "\r\n\r\n"))
  local got = ""
  while true do
    local chunk = conn:read()
    if not chunk is string then return got end
    got = got .. chunk
  end
end

local function test_the_proxy_reaches_the_other_end_of_the_tunnel()
  local a, b = Key.generate("x25519"), Key.generate("x25519")
  local port = tostring(free_port())
  local far_config = assert(Wireguard.decode("[Interface]\nPrivateKey = " .. Codec.base64(b.secret) ..
      "\nAddress = 10.0.0.1\nListenPort = " .. port .. "\n[Peer]\nPublicKey = " .. Codec.base64(a.public.bytes) ..
      "\nAllowedIPs = 10.0.0.2\n"))
  local config = assert(Wireguard.decode(config_text(Codec.base64(a.secret), Codec.base64(b.public.bytes),
    "Endpoint = 127.0.0.1:" .. port .. "\n")))
  local said: mut {string} = {}
  local answers: mut {string} = {}
  local code = verb.serve({ config = config, at = { address = Net.tcp("127.0.0.1", 0), shown = "here" } },
    function(line: string) said[#said + 1] = line end,
    function(at: Net.Address, server: Net.Server)
      local _ = Poll.spawn(function()
        local _ <close> = Defer.new(function() server:stop() end)
        local far <close> = assert(Wireguard.start(far_config, { host = "127.0.0.1" }))
        local page = assert(far:listen(80))
        local _ = Poll.spawn(function()
          local conn <close> = assert(page:accept())
          local _, _ = conn:read()
          assert(conn:write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nhi"))
        end)
        for _, host in ipairs({ "10.0.0.1", "192.0.2.1" }) do
          local answer = ask(at.port!, host)
          answers[#answers + 1] = answer
        end
      end)
    end)
  assert(code == bare.ok and #answers == 2, table.concat(said, "\n"))
  assert(answers[1]!:find("^HTTP/1.1 200 ") ~= nil and answers[1]!:find("hi$") ~= nil, answers[1])
  assert(answers[2]!:find("no peer's AllowedIPs holds 192.0.2.1", 1, true) ~= nil, answers[2])
  assert(said[1] == "cosmic: wireguard: the tunnel is up as 10.0.0.2; proxy (HTTP CONNECT, SOCKS5) at here; " ..
      "any program on this machine may use it", said[1])
  assert(#said == 2 and said[2]!:find("AllowedIPs holds 192.0.2.1", 1, true) ~= nil, table.concat(said, "\n"))
end
