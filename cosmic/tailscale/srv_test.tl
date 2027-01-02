--- [`cosmic.tailscale.srv`]: the files of a node that a test controls, and those of a stand-in tailscaled.

local Clock = require("cosmic.clock")
local HeldClock = require("cosmic.clock.testing")
local Defer = require("cosmic.defer")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Files = require("cosmic.tailscale.srv")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local Stream = require("cosmic.stream")
local Tailscale = require("cosmic.tailscale")
local Test = require("cosmic.test")
local Types = require("cosmic.tailscale.node")

Test.policy{ profiles = { "cosmic" }, loopback = { "127.0.0.1" }, requires = { "unix_socket" } }

--- What a test says of a machine; the rest is as [`peer`] has it.
local record About
  dns_name?: string
  os?: string
  user_id?: integer
  tags?: {string}
  offline?: boolean
  exit?: boolean
  direct?: string
  last_seen?: string
end

local function peer(name: string, address: string, about: About): Types.Peer
  local exit = about.exit == true
  return {
    id = "n" .. name:sub(1, 4), host_name = name, dns_name = about.dns_name or (name .. ".tail1.ts.net"), os = about.os or "linux", user_id = about.user_id or 1,
    addresses = { address }, tags = about.tags or {}, online = about.offline ~= true, active = false, exit_node = exit, exit_node_option = exit, relay = "",
    direct = about.direct or "", last_seen = about.last_seen,
  }
end

--- A node with no network. It writes down what it is asked for.
local class Node is Files.Control
  mut now?: Types.Status
  asked: mut {string}
  mut looks: integer

  function status(self): (Types.Status) | (nil, Failure)
    self.looks = self.looks + 1
    local now = self.now
    if now == nil then return nil, Failure.new("no node runs") end
    return now
  end

  function up(self, how: Files.Up): (true) | (nil, Failure)
    self.asked[#self.asked + 1] = table.concat({ "up", how.name or "-", how.authkey or "-", how.server or "-", how.serverkey or "-" }, " ")
    return true
  end

  function down(self): (true) | (nil, Failure)
    self.asked[#self.asked + 1] = "down"
    return true
  end

  function logout(self): (true) | (nil, Failure)
    self.asked[#self.asked + 1] = "logout"
    return true
  end

  function exit(self, name: string): (true) | (nil, Failure)
    if name == "none" then return nil, Failure.new("no machine is named none") end
    self.asked[#self.asked + 1] = "exit " .. name
    return true
  end

  function chosen(self, now: Types.Status): string
    for _, one in ipairs(now.peers) do
      if one.exit_node then return "mack" end
    end
    return ""
  end

  function services(self): {Files.Service}
    return { { name = "hub", address = "100.64.0.50" } }
  end
end

local function status_of(state: string, peers: {Types.Peer}, health?: {string}, login?: string): Types.Status
  return {
    version = "1", backend_state = state, self = peer("desk", "100.64.0.1", {}), addresses = { "100.64.0.1", "fd7a::1" },
    health = health or {}, auth_url = login,
    tailnet = "example.com", magic_dns_suffix = "tail1.ts.net", magic_dns = true, cert_domains = {}, peers = peers,
    users = { [1] = { id = 1, login_name = "will@example.com", display_name = "Will" } },
  }
end

local function same(got: string?, wanted: string)
  if got ~= wanted then error("it is:\n" .. (got or "nil") .. "\nwanted:\n" .. wanted, 2) end
end

--- Returns the JSON in the file `path` in one line.
local function compact(path: string): string
  return assert(Json.canonical(assert(Fs.read(path))))
end

--- Serves the files of `node` at a path that `body` gets.
local function served(tmp: string, node: Files.Control, body: function(string))
  Poll.run(function()
    local at = tmp .. "/tailnet"
    local directory <close> = assert(Directory.serve(at, Files.tree(node)))
    assert(not directory.closed)
    body(at)
  end)
end

local function test_the_state_and_the_machines(tmp: string)
  local mack = peer("mack", "100.64.0.2", { exit = true, direct = "192.0.2.1:41641", tags = { "tag:server" } })
  -- A name that only the machine itself chose names no file.
  local own = peer("mack/x\n+ login", "100.64.0.4", { dns_name = "" })
  local far = peer("mack", "100.64.0.3", { dns_name = "mack.other.ts.net", offline = true, user_id = 9, last_seen = "2026-12-01T00:00:00Z" })
  local now = status_of("Running", { mack, far, own }, { "no home DERP region yet" })
  local node: Node = { now = now, asked = {}, looks = 0 }
  served(tmp, node, function(at: string)
    same(table.concat(assert(Fs.list(at)), " "), "README ctl event login peers services status")
    local readme = assert(Fs.read(at .. "/README"))
    for _, name in ipairs({ "ctl", "event", "login", "peers/NAME", "services/NAME", "status" }) do
      assert(readme:find("\n    " .. name .. " ", 1, true) ~= nil, name)
    end
    same(compact(at .. "/status"), '{"addresses":["100.64.0.1","fd7a::1"],"exit":"mack","health":["no home DERP region yet"],' ..
        '"name":"desk.tail1.ts.net","state":"Running","suffix":"tail1.ts.net","tailnet":"example.com"}')
    same(Fs.read(at .. "/login"), "")
    same(table.concat(assert(Fs.list(at .. "/peers")), " "), "mack mack.other.ts.net nmack")
    same(compact(at .. "/peers/mack"), '{"addresses":["100.64.0.2"],"direct":"192.0.2.1:41641","exit":"used","name":"mack.tail1.ts.net",' ..
        '"online":true,"system":"linux","tags":["tag:server"],"user":"will@example.com"}')
    same(compact(at .. "/peers/mack.other.ts.net"), '{"addresses":["100.64.0.3"],"name":"mack.other.ts.net","online":false,' ..
        '"seen":"2026-12-01T00:00:00Z","system":"linux","tags":[]}')
    same(compact(at .. "/services/hub"), '{"address":"100.64.0.50","name":"hub"}')
    assert(Fs.read(at .. "/peers/none") == nil)
    assert(node.looks <= 2, tostring(node.looks) .. " questions to the node")
    assert(Clock.sleep(Clock.ms(250)))
    node.now = nil
    local _, why = Fs.read(at .. "/status")
    assert(tostring(why):find("no node runs", 1, true) ~= nil, tostring(why))
    _, why = Fs.read(at .. "/peers/mack")
    assert(tostring(why):find("no node runs", 1, true) ~= nil, tostring(why))
  end)
end

local function test_commands(tmp: string)
  local node: Node = { now = status_of("Stopped", {}), asked = {}, looks = 0 }
  served(tmp, node, function(at: string)
    assert(Fs.write(at .. "/ctl", "up name=desk authkey=tskey-1 server=http://127.0.0.1:8080 serverkey=mkey:00\n"))
    assert(Fs.append(at .. "/ctl", "exit mack\nexit\n\ndown\nlogout"))
    same(table.concat(node.asked, "\n"), "up desk tskey-1 http://127.0.0.1:8080 mkey:00\nexit mack\nexit \ndown\nlogout")
    for line, wanted in pairs({ ["exit none\ndown"] = "no machine is named none", ["down now"] = "down takes nothing", ["up secret"] = "not a word without =",
        ["up authkye=secret"] = "not authkye", ["join authkey=secret"] = "Use down, exit, logout, serve or up", ["authkey=secret"] = "Use down, exit, logout, serve or up", ["serve notes 5640"] = "services cannot be offered here" }) do
      local done, why = Fs.write(at .. "/ctl", line)
      assert(done == nil and tostring(why):find(wanted, 1, true) ~= nil, tostring(why))
      assert(tostring(why):find("secret", 1, true) == nil)
    end
    assert(#node.asked == 5)
  end)
end

local function test_the_events_tell_what_changed(tmp: string)
  local node: Node = { now = status_of("Running", { peer("mack", "100.64.0.2", {}) }), asked = {}, looks = 0 }
  served(tmp, node, function(at: string)
    local file <close> = assert(Fs.open_read(at .. "/event"))
    local lines = Stream.lines(Stream.from_fd(file.fd))
    local function tells(wanted: string)
      local line, why = lines:next()
      same(if line == nil then tostring(why) elseif line == false then "the end" else line end, wanted)
    end
    node.now = status_of("NeedsLogin", { peer("mack", "100.64.0.2", { offline = true }) }, nil, "https://login.example/a/1")
    for _, wanted in ipairs({
        '{"file":"login","now":"https://login.example/a/1"}',
        '{"file":"peers/mack","now":{"addresses":["100.64.0.2"],"name":"mack.tail1.ts.net","online":false,"system":"linux","tags":[],"user":"will@example.com"}}',
        '{"file":"status","now":{"addresses":["100.64.0.1","fd7a::1"],"health":[],"name":"desk.tail1.ts.net","state":"NeedsLogin","suffix":"tail1.ts.net","tailnet":"example.com"}}',
    }) do
      tells(wanted)
    end
    same(Fs.read(at .. "/login"), "https://login.example/a/1\n")
    node.now = status_of("NeedsLogin", {}, nil, "https://login.example/a/1")
    tells('{"file":"peers/mack","now":null}')
    node.now = nil
    tells('{"file":"status","now":{"health":["no node runs"]}}')
  end)
end

--- The events of a tailscaled that says only `first` until it is `ready`.
local class Later is Stream.Reader
  ready: function(): boolean
  mut first: string
  mut told: boolean

  function read(self, _?: integer): (string | false) | (nil, Failure)
    if self.told then return false end
    if self.first ~= "" then
      local first = self.first
      self.first = ""
      return first
    end
    while not self.ready() do
      local slept, why = Clock.sleep(Clock.ms(5))
      if slept == nil then return nil, why end
    end
    self.told = true
    return '{"Version":"1.106.6"}\n'
  end

  function close(self): (true) | (nil, Failure)
    return true
  end
end

--- What tailscaled starts with for a stored key: all its settings, with the server that the key is for.
local PREFS <const> = '{"ControlURL":"https://controlplane.tailscale.com","CorpDNS":true,"ExitNodeID":"","Hostname":"desk","RouteAll":false,"RunSSH":false,"ShieldsUp":false,"WantRunning":true}'

local function test_the_tailscaled_of_this_computer(tmp: string)
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  local asked: mut {string} = {}
  local state, login, exit, control = "NeedsLogin", "", "", ""
  local trouble = ""
  local kept: string | false = false
  local keyless = false
  local socket, at = tmp .. "/s.sock", tmp .. "/tailnet"
  local function client()
    local directory <close> = assert(Directory.serve(at, Files.tree(Files.daemon(function(): (Tailscale.Client) | (nil, Failure)
      return Tailscale.connect({ socket = socket })
    end, function(server: string): string | false
      return if server == "https://controlplane.tailscale.com" then kept else false end
    end, Clock.seconds(1)))))
    assert(not directory.closed)
    same(table.concat(assert(Fs.list(at)), " "), "README ctl event login peers services status")
    assert(Fs.write(at .. "/ctl", "up name=desk"))
    same(Fs.read(at .. "/login"), "https://login.example/a/2\n")
    state, login = "Running", ""
    assert(Fs.write(at .. "/ctl", "up server=https://controlplane.tailscale.com"))
    control = "https://controlplane.tailscale.com"
    assert(Fs.write(at .. "/ctl", "up server=https://login.tailscale.com/"))
    local moved, unmoved = Fs.write(at .. "/ctl", "up server=http://127.0.0.1:8080")
    assert(moved == nil and tostring(unmoved):find("a machine of https://controlplane.tailscale.com: `logout` first", 1, true) ~= nil, tostring(unmoved))
    -- A key that the server refuses.
    state, trouble = "NeedsLogin", "the key is not valid"
    local joined, unjoined = Fs.write(at .. "/ctl", "up authkey=tskey-1")
    assert(joined == nil and tostring(unjoined):find("tailscaled: the key is not valid", 1, true) ~= nil, tostring(unjoined))
    -- The stored key is refused, and a person signs in.
    kept = "tskey-kept"
    assert(Fs.write(at .. "/ctl", "up"))
    same(Fs.read(at .. "/login"), "https://login.example/a/2\n")
    assert(compact(at .. "/status"):find("the stored auth key is not used: the key is not valid", 1, true) ~= nil)
    -- tailscaled tells of no error if the server refuses by an HTTP status.
    kept, login = "tskey-silent", ""
    assert(Fs.write(at .. "/ctl", "up"))
    same(Fs.read(at .. "/login"), "https://login.example/a/2\n")
    assert(compact(at .. "/status"):find("the server did not take it in time", 1, true) ~= nil)
    -- The server takes the key, and tells of the tailnet only after the limit.
    kept, login = "tskey-taken", ""
    Poll.spawn(function()
      assert(Clock.sleep(Clock.ms(1500)))
      state = "Running"
    end)
    assert(Fs.write(at .. "/ctl", "up"))
    same(Fs.read(at .. "/login"), "")
    assert(compact(at .. "/status"):find("the stored auth key", 1, true) == nil)
    kept, state = false, "NeedsLogin"
    assert(Fs.write(at .. "/ctl", "up authkey="))
    assert(compact(at .. "/status"):find("the stored auth key", 1, true) == nil)
    state = "Running"
    assert(Fs.write(at .. "/ctl", "exit mack\nexit\ndown"))
    -- The chosen machine is shown after it is gone.
    exit = "nGONE"
    assert(Fs.write(at .. "/ctl", "down"))
    assert(compact(at .. "/status"):find('"exit":"nGONE"', 1, true) ~= nil)
    local _, why = Fs.write(at .. "/ctl", "logout")
    assert(tostring(why):find("tailscaled refused (403): access denied", 1, true) ~= nil, tostring(why))
    local _, unnamed = Fs.write(at .. "/ctl", "exit other")
    assert(tostring(unnamed):find("no machine of the tailnet is named other", 1, true) ~= nil, tostring(unnamed))
  end
  assert(Server.serve{
    listeners = { Net.unix(socket) },
    on_ready = function(_: {Net.Address}, server: Net.Server)
      Poll.spawn(function()
        local _ <close> = Defer.new(function() server:stop() end)
        client()
      end)
    end,
    handle = function(request: Server.Request): Server.Reply
      local what = request.path:gsub("^/localapi/v0/", "")
      if what == "status" then
        local mack: Json.Value = { ID = "nMACK", HostName = "mack", DNSName = "mack.tail1.ts.net.", OS = "linux", UserID = 1,
          TailscaleIPs = Json.array({ "100.64.0.2" }), Online = true, Active = false, ExitNode = false, ExitNodeOption = true, Relay = "", CurAddr = "" }
        return { status = 200, body = assert(Json.encode({ Version = "1.106.6", BackendState = state, AuthURL = login, Self = mack, TailscaleIPs = Json.array({}),
          Health = Json.null, MagicDNSSuffix = "tail1.ts.net", Peer = { a = mack } })) }
      end
      if what == "watch-ipn-bus" and kept == "tskey-silent" and login == "" then
        local later: Later = { ready = function(): boolean return login ~= "" end, first = "", told = false, skip = nil }
        return { status = 200, body = later }
      end
      if what == "watch-ipn-bus" and kept == "tskey-taken" then
        local later: Later = { ready = function(): boolean return state == "Running" end, first = '{"LoginFinished":{}}\n', told = false, skip = nil }
        return { status = 200, body = later }
      end
      if what == "watch-ipn-bus" then
        local said = if trouble ~= "" then { ErrMessage = trouble } else { Version = "1.106.6" } end
        return { status = 200, body = assert(Json.encode_any(said)) .. "\n" }
      end
      if request.method == "GET" then
        return { status = 200, body = assert(Json.encode({ ControlURL = control, ExitNodeID = exit, RouteAll = false, CorpDNS = true, RunSSH = false,
          WantRunning = true, ShieldsUp = false, Hostname = "desk" })) }
      end
      local body = assert(Stream.read_all(request.body))
      local line = request.method .. " " .. what .. " " .. (if body == "" then "{}" else assert(Json.canonical(body)) end)
      asked[#asked + 1] = line
      if line == 'POST start {"AuthKey":""}' then trouble = "" end
      if what == "start" then keyless = line == 'POST start {"AuthKey":""}' end
      if what == "login-interactive" and trouble == "" and keyless then
        login = "https://login.example/a/2"
      end
      if what == "logout" then return { status = 403, body = '{"Error":"access denied"}\n' } end
      return { status = 200, body = "{}" }
    end,
  })
  same(table.concat(asked, "\n"), table.concat({
    'PATCH prefs {"Hostname":"desk","HostnameSet":true,"WantRunning":true,"WantRunningSet":true}',
    'POST start {"AuthKey":""}',
    "POST login-interactive {}",
    'PATCH prefs {"ControlURL":"https://controlplane.tailscale.com","ControlURLSet":true,"WantRunning":true,"WantRunningSet":true}',
    'PATCH prefs {"ControlURL":"https://login.tailscale.com/","ControlURLSet":true,"WantRunning":true,"WantRunningSet":true}',
    'PATCH prefs {"WantRunning":true,"WantRunningSet":true}',
    'POST start {"AuthKey":"tskey-1"}',
    "POST login-interactive {}",
    'PATCH prefs {"WantRunning":true,"WantRunningSet":true}',
    'POST start {"AuthKey":"tskey-kept","UpdatePrefs":' .. PREFS .. "}",
    "POST login-interactive {}",
    'POST start {"AuthKey":""}',
    "POST login-interactive {}",
    'PATCH prefs {"WantRunning":true,"WantRunningSet":true}',
    'POST start {"AuthKey":"tskey-silent","UpdatePrefs":' .. PREFS .. "}",
    "POST login-interactive {}",
    'POST start {"AuthKey":""}',
    "POST login-interactive {}",
    'PATCH prefs {"WantRunning":true,"WantRunningSet":true}',
    'POST start {"AuthKey":"tskey-taken","UpdatePrefs":' .. PREFS .. "}",
    "POST login-interactive {}",
    'PATCH prefs {"WantRunning":true,"WantRunningSet":true}',
    'POST start {"AuthKey":""}',
    "POST login-interactive {}",
    'PATCH prefs {"ExitNodeID":"nMACK","ExitNodeIDSet":true,"ExitNodeIP":"","ExitNodeIPSet":true}',
    'PATCH prefs {"ExitNodeID":"","ExitNodeIDSet":true,"ExitNodeIP":"","ExitNodeIPSet":true}',
    'PATCH prefs {"WantRunning":false,"WantRunningSet":true}',
    'PATCH prefs {"WantRunning":false,"WantRunningSet":true}',
    "POST logout {}",
  }, "\n"))
end
